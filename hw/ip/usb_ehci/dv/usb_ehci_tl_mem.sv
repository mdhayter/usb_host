// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// For the unit tests: a memory on TL-UL that answers in order after a random time, with bus
// integrity checked on requests and added to responses. An access outside it, or to the word at
// err_addr_i while err_en_i is high, gets an error response and changes nothing.
//
// The test reads and writes mem by hierarchical reference. It must check errors_o.

module usb_ehci_tl_mem #(
  parameter int unsigned Words = 16384,
  parameter logic [31:0] Base  = 32'h1000_0000  // a multiple of its size
) (
  input  logic              clk_i,
  input  logic              rst_ni,
  input  tlul_pkg::tl_h2d_t tl_i,
  output tlul_pkg::tl_d2h_t tl_o,

  input  int unsigned       min_latency_i,  // cycles, 1 or more
  input  int unsigned       max_latency_i,
  input  logic              stall_i,        // take requests only now and then
  input  logic              err_en_i,
  input  logic [31:2]       err_addr_i,
  input  logic              break_rsp_i,    // spoil the integrity of the responses
  input  logic              break_data_i,   // and of their data

  output int unsigned       reads_o,
  output int unsigned       writes_o,
  output int unsigned       most_o,         // the most requests in flight so far
  output int unsigned       errors_o        // requests with wrong integrity or source, or outside
);

  import tlul_pkg::*;

  localparam int unsigned AddrWidth = $clog2(Words);
  localparam int unsigned Depth = 64;

  typedef struct packed {
    logic                       we;
    logic [31:0]                data;
    logic                       error;
    logic [top_pkg::TL_AIW-1:0] source;
  } entry_t;

  logic [31:0]          mem [Words];
  entry_t               entries [Depth];
  int unsigned          due [Depth];
  int unsigned          wptr, rptr, now;
  logic                 ready, valid;
  entry_t               out;
  logic [AddrWidth-1:0] index;
  logic                 inside_mem, fail, intg_err;

  tlul_cmd_intg_chk u_chk (
    .tl_i,
    .err_o(intg_err)
  );

  // Two requests in flight can't have the same source.
  logic source_busy;
  always_comb begin
    source_busy = valid && out.source == tl_i.a_source && !tl_i.d_ready;
    for (int unsigned i = rptr; i != wptr; i++) begin
      if (entries[i % Depth].source == tl_i.a_source) source_busy = 1'b1;
    end
  end

  assign index      = tl_i.a_address[2+:AddrWidth];
  assign inside_mem = tl_i.a_address[31:AddrWidth+2] == Base[31:AddrWidth+2];
  assign fail       = !inside_mem || (err_en_i && tl_i.a_address[31:2] == err_addr_i);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      wptr     <= 0;
      rptr     <= 0;
      now      <= 0;
      ready    <= 1'b0;
      valid    <= 1'b0;
      out      <= '0;
      reads_o  <= 0;
      writes_o <= 0;
      most_o   <= 0;
      errors_o <= 0;
    end else begin
      now   <= now + 1;
      ready <= !stall_i || ($urandom_range(3) == 0);
      if (tl_i.a_valid && ready) begin
        wptr <= wptr + 1;
        entries[wptr % Depth] <= '{we:     tl_i.a_opcode != Get,
                                   data:   mem[index],
                                   error:  fail,
                                   source: tl_i.a_source};
        due[wptr % Depth] <= now + $urandom_range(max_latency_i, min_latency_i) - 1;
        if (intg_err || !inside_mem || source_busy) begin
          $display("%m: a request for 0x%x: %s", tl_i.a_address, intg_err ? "wrong integrity" :
                   source_busy ? "its source has one in flight" : "outside");
          errors_o <= errors_o + 1;
        end
        if (tl_i.a_opcode == Get) begin
          reads_o <= reads_o + 1;
        end else begin
          writes_o <= writes_o + 1;
          if (!fail) begin
            for (int unsigned i = 0; i < 4; i++) begin
              if (tl_i.a_mask[i]) mem[index][8*i+:8] <= tl_i.a_data[8*i+:8];
            end
          end
        end
      end
      if (!valid || tl_i.d_ready) begin
        valid <= 1'b0;
        if (rptr != wptr && due[rptr % Depth] <= now) begin
          valid <= 1'b1;
          out   <= entries[rptr % Depth];
          rptr  <= rptr + 1;
        end
      end
      if (wptr - rptr + 32'(valid) > most_o) begin
        most_o <= wptr - rptr + 32'(valid);
      end
    end
  end

  tl_d2h_t tl_plain, tl_intg;
  always_comb begin
    tl_plain          = TL_D2H_DEFAULT;
    tl_plain.a_ready  = ready;
    tl_plain.d_valid  = valid;
    tl_plain.d_opcode = out.we ? AccessAck : AccessAckData;
    tl_plain.d_size   = top_pkg::TL_SZW'(2);
    tl_plain.d_source = out.source;
    tl_plain.d_data   = out.we ? '0 : out.data;
    tl_plain.d_error  = out.error;
  end

  tlul_rsp_intg_gen u_gen (
    .tl_i(tl_plain),
    .tl_o(tl_intg)
  );

  always_comb begin
    tl_o                  = tl_intg;
    tl_o.d_user.rsp_intg  = tl_intg.d_user.rsp_intg ^ 7'(break_rsp_i);
    tl_o.d_user.data_intg = tl_intg.d_user.data_intg ^ 7'(break_data_i);
  end

endmodule
