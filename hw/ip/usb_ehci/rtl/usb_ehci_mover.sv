// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Moves a packet's payload between memory, where it may start at any byte, and a slot of the packet
// buffer, where it starts at byte 0. It makes bursts that end at multiples of 64 bytes, so none
// crosses a page, and sends the next one without waiting for the answer to the last.

`include "prim_assert.sv"

module usb_ehci_mover
  import usb_ehci_pkg::*;
(
  input  logic         clk_i,
  input  logic         rst_ni,

  // The request must stay until the pulse on done_o.
  input  logic         req_valid_i,
  input  logic         to_mem_i,       // from the buffer to memory, for an IN
  input  logic [2:0]   slot_i,
  input  logic [31:12] page_i,         // the page that offset_i is in
  input  logic [31:12] next_page_i,    // used from that page's end
  input  logic [11:0]  offset_i,
  input  logic [10:0]  len_i,          // bytes, up to 1024
  output logic         done_o,         // all is in the buffer, or in memory
  output logic         err_o,          // with done_o: an access failed

  // Packet buffer: see usb_ehci_pktbuf
  output logic         buf_we_o,
  output logic [10:0]  buf_addr_o,
  output logic [31:0]  buf_wdata_o,
  input  logic [31:0]  buf_rdata_i,

  // To the DMA back-end
  output logic         dma_req_valid_o,
  input  logic         dma_req_ready_i,
  output dma_req_t     dma_req_o,
  output logic         dma_wvalid_o,
  input  logic         dma_wready_i,
  output logic [31:0]  dma_wdata_o,
  output logic [3:0]   dma_wstrb_o,
  input  logic         dma_rsp_valid_i,
  input  dma_rsp_t     dma_rsp_i
);

  // The words in memory and in the buffer
  logic [1:0] shift;       // where the payload starts in the first word of memory
  logic [8:0] mem_words;   // up to 257
  logic [8:0] buf_words;
  logic [1:0] end_shift;   // where it ends in the last one; 0 at the word's end
  assign shift     = offset_i[1:0];
  assign mem_words = (len_i == '0) ? '0 : 9'((12'(len_i) + 12'(shift) + 12'd3) >> 2);
  assign buf_words = 9'((12'(len_i) + 12'd3) >> 2);
  assign end_shift = shift + len_i[1:0];

  logic        active_q, active_d;    // from the second cycle of the request
  logic [8:0]  req_words_q, req_words_d;  // asked for
  logic [4:0]  bursts_q, bursts_d;    // answers to come, up to 17
  logic [8:0]  idx_q, idx_d;          // words of memory that are read or written
  logic        flush_q, flush_d;      // the last word of memory is there
  logic [31:0] hold_q, hold_d;        // the word before the current one, of memory or buffer
  logic        err_q, err_d;

  ////////////
  // Bursts //
  ////////////

  logic [10:0] word_addr;  // from the start of the first page
  logic [4:0]  to_boundary;
  logic [8:0]  words_left;
  logic [4:0]  burst_words;

  assign word_addr   = 11'(offset_i[11:2]) + 11'(req_words_q);
  assign to_boundary = 5'd16 - 5'(word_addr[3:0]);
  assign words_left  = mem_words - req_words_q;
  assign burst_words = (words_left < 9'(to_boundary)) ? words_left[4:0] : to_boundary;

  assign dma_req_valid_o = active_q && words_left != '0;
  assign dma_req_o.we    = to_mem_i;
  assign dma_req_o.addr  = {word_addr[10] ? next_page_i : page_i, word_addr[9:0]};
  assign dma_req_o.len   = 4'(burst_words - 5'd1);

  //////////
  // Data //
  //////////

  logic read_word, write_word;
  assign read_word    = active_q && !to_mem_i && dma_rsp_valid_i;
  assign dma_wvalid_o = active_q && to_mem_i && idx_q != mem_words;
  assign write_word   = dma_wvalid_o && dma_wready_i;

  // To the buffer: a word of memory and the one before it have one of the buffer.
  logic [8:0] buf_windex;
  assign buf_windex  = idx_q - 9'd1;
  assign buf_wdata_o = 32'({dma_rsp_i.data, hold_q} >> {shift, 3'b000});
  assign buf_we_o    = ((read_word && idx_q != '0) || flush_q) && buf_windex < buf_words;

  // To memory: idx_q's word of the buffer is on buf_rdata_i, and the one before it in hold_q.
  assign dma_wdata_o = 32'(({buf_rdata_i, hold_q} << {shift, 3'b000}) >> 32);
  always_comb begin
    dma_wstrb_o = '1;
    if (idx_q == '0) begin
      dma_wstrb_o = 4'b1111 << shift;
    end
    if (idx_q == mem_words - 9'd1 && end_shift != '0) begin
      dma_wstrb_o &= ~(4'b1111 << end_shift);
    end
  end

  assign buf_addr_o = {slot_i, to_mem_i ? idx_d[7:0] : buf_windex[7:0]};

  // The last word for the buffer is written in the same cycle.
  assign done_o = active_q && words_left == '0 && bursts_q == '0;
  assign err_o  = err_q;

  always_comb begin
    active_d    = req_valid_i && !done_o;
    req_words_d = req_words_q;
    bursts_d    = bursts_q;
    idx_d       = idx_q;
    flush_d     = 1'b0;
    hold_d      = hold_q;
    err_d       = err_q;
    if (dma_req_valid_o && dma_req_ready_i) begin
      req_words_d = req_words_q + 9'(burst_words);
      bursts_d    = bursts_d + 5'd1;
    end
    if (active_q && dma_rsp_valid_i) begin
      err_d    = err_q || dma_rsp_i.err;
      bursts_d = bursts_d - 5'(dma_rsp_i.last);
    end
    if (read_word || write_word) begin
      idx_d  = idx_q + 9'd1;
      hold_d = to_mem_i ? buf_rdata_i : dma_rsp_i.data;
    end
    if (read_word) begin
      flush_d = (idx_d == mem_words);
    end
    if (!active_q || done_o) begin
      req_words_d = '0;
      idx_d       = '0;
      err_d       = 1'b0;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      active_q    <= 1'b0;
      req_words_q <= '0;
      bursts_q    <= '0;
      idx_q       <= '0;
      flush_q     <= 1'b0;
      hold_q      <= '0;
      err_q       <= 1'b0;
    end else begin
      active_q    <= active_d;
      req_words_q <= req_words_d;
      bursts_q    <= bursts_d;
      idx_q       <= idx_d;
      flush_q     <= flush_d;
      hold_q      <= hold_d;
      err_q       <= err_d;
    end
  end

  `ASSERT(LenMax_A, req_valid_i |-> len_i <= 11'd1024)

endmodule
