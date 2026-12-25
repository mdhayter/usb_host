// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// The DMA back-end for AXI4, with the same bursts as usb_ehci_dma_tlul. Each becomes one AXI4
// burst, or two if it crosses a page of 4 KiB, which AXI4 does not allow. There is one AXI4 burst
// at a time, since AXI4 keeps no order between reads and writes. So it needs no ID signals.

`include "prim_assert.sv"

module usb_ehci_dma_axi
  import usb_ehci_pkg::*;
#(
  parameter  int unsigned DataWidth = 64,  // 32 or a larger power of two
  localparam int unsigned StrbWidth = DataWidth / 8
) (
  input  logic                 clk_i,
  input  logic                 rst_ni,

  // Bursts: see usb_ehci_dma_tlul
  input  logic                 req_valid_i,
  output logic                 req_ready_o,
  input  dma_req_t             req_i,
  input  logic                 wvalid_i,
  output logic                 wready_o,
  input  logic [31:0]          wdata_i,
  input  logic [3:0]           wstrb_i,
  output logic                 rsp_valid_o,
  output dma_rsp_t             rsp_o,

  output logic                 idle_o,      // nothing accepted that isn't answered
  output logic                 err_o,       // pulse for a failed beat of a read, or a failed write
  output logic [31:0]          err_addr_o,  // where that beat or burst starts

  // AXI4
  output logic                 axi_awvalid_o,
  input  logic                 axi_awready_i,
  output logic [31:0]          axi_awaddr_o,
  output logic [7:0]           axi_awlen_o,
  output logic [2:0]           axi_awsize_o,
  output logic [1:0]           axi_awburst_o,
  output logic [3:0]           axi_awcache_o,
  output logic [2:0]           axi_awprot_o,
  output logic                 axi_wvalid_o,
  input  logic                 axi_wready_i,
  output logic [DataWidth-1:0] axi_wdata_o,
  output logic [StrbWidth-1:0] axi_wstrb_o,
  output logic                 axi_wlast_o,
  input  logic                 axi_bvalid_i,
  output logic                 axi_bready_o,
  input  logic [1:0]           axi_bresp_i,
  output logic                 axi_arvalid_o,
  input  logic                 axi_arready_i,
  output logic [31:0]          axi_araddr_o,
  output logic [7:0]           axi_arlen_o,
  output logic [2:0]           axi_arsize_o,
  output logic [1:0]           axi_arburst_o,
  output logic [3:0]           axi_arcache_o,
  output logic [2:0]           axi_arprot_o,
  input  logic                 axi_rvalid_i,
  output logic                 axi_rready_o,
  input  logic [DataWidth-1:0] axi_rdata_i,
  input  logic [1:0]           axi_rresp_i,
  input  logic                 axi_rlast_i
);

  `ASSERT_INIT(DataWidthValid_A,
               DataWidth >= 32 && DataWidth <= 1024 && DataWidth == 2 ** $clog2(DataWidth))

  localparam int unsigned BeatWords = DataWidth / 32;
  localparam int unsigned SizeWidth = $clog2(StrbWidth);
  localparam logic [31:0] BeatMask  = ~32'(StrbWidth - 1);
  // Bit 1 of AXI4's response is an error: SLVERR or DECERR.
  localparam int unsigned RespErrBit = 1;

  typedef enum logic [2:0] {
    StIdle,
    StStart,  // set up an AXI4 burst
    StRead,
    StWrite,  // take the words of a write
    StResp    // wait for the answer to a write
  } state_e;

  state_e      state_q, state_d;
  // The burst from its next word on
  dma_req_t    burst_q, burst_d;
  // The AXI4 burst: where it starts, its beats - 1, and its words - 1 still to come
  logic [31:0] axi_addr_q, axi_addr_d;
  logic [3:0]  axi_len_q, axi_len_d;
  logic [3:0]  left_q, left_d;
  logic        aw_pending_q, aw_pending_d;
  logic        ar_pending_q, ar_pending_d;
  logic        more_q, more_d;            // another AXI4 burst follows
  logic        write_err_q, write_err_d;
  // The beat to write
  logic        beat_valid_q, beat_valid_d;
  logic        beat_open_q, beat_open_d;  // it has a word, and waits for more
  logic        beat_last_q, beat_last_d;
  logic [BeatWords-1:0][31:0] beat_data_q, beat_data_d;
  logic [BeatWords-1:0][3:0]  beat_strb_q, beat_strb_d;

  // Where the next word is in its beat
  logic [31:0] word_offset;
  logic        beat_end;
  assign word_offset = {burst_q.addr, 2'b00} & ~BeatMask;
  assign beat_end    = (left_q == '0) || (word_offset[31:2] == 30'(BeatWords - 1));

  // The words of the burst up to the end of the page, - 1
  logic [9:0]  to_page_end;
  logic [3:0]  part_len;
  logic [31:0] last_offset;  // of the last word, from the start of the first beat
  assign to_page_end = ~burst_q.addr[11:2];
  assign part_len    = (10'(burst_q.len) > to_page_end) ? to_page_end[3:0] : burst_q.len;
  assign last_offset = word_offset + {26'd0, part_len, 2'b00};

  logic step;  // a word is read or taken

  always_comb begin
    state_d      = state_q;
    burst_d      = burst_q;
    axi_addr_d   = axi_addr_q;
    axi_len_d    = axi_len_q;
    left_d       = left_q;
    aw_pending_d = aw_pending_q && !axi_awready_i;
    ar_pending_d = ar_pending_q && !axi_arready_i;
    more_d       = more_q;
    write_err_d  = write_err_q;
    beat_valid_d = beat_valid_q && !axi_wready_i;
    beat_open_d  = beat_open_q;
    beat_last_d  = beat_last_q;
    beat_data_d  = beat_data_q;
    beat_strb_d  = beat_strb_q;

    req_ready_o  = 1'b0;
    wready_o     = 1'b0;
    axi_rready_o = 1'b0;
    axi_bready_o = 1'b0;
    rsp_valid_o  = 1'b0;
    rsp_o        = '0;
    err_o        = 1'b0;
    err_addr_o   = axi_addr_q;
    step         = 1'b0;

    unique case (state_q)
      StIdle: begin
        req_ready_o = 1'b1;
        write_err_d = 1'b0;
        if (req_valid_i) begin
          burst_d = req_i;
          state_d = StStart;
        end
      end

      StStart: begin
        axi_addr_d   = {burst_q.addr, 2'b00} & BeatMask;
        axi_len_d    = 4'(last_offset >> SizeWidth);
        left_d       = part_len;
        aw_pending_d = burst_q.we;
        ar_pending_d = !burst_q.we;
        state_d      = burst_q.we ? StWrite : StRead;
      end

      StRead: begin
        step         = axi_rvalid_i;
        rsp_valid_o  = axi_rvalid_i;
        rsp_o.data   = 32'(axi_rdata_i >> (8 * word_offset));
        rsp_o.last   = (burst_q.len == '0);
        rsp_o.err    = axi_rresp_i[RespErrBit];
        axi_rready_o = beat_end;
        err_o        = axi_rvalid_i && beat_end && axi_rresp_i[RespErrBit];
        err_addr_o   = {burst_q.addr, 2'b00} & BeatMask;
        if (step && left_q == '0) begin
          state_d = rsp_o.last ? StIdle : StStart;
        end
      end

      // The data doesn't wait for the address: a subordinate may take that only with the data.
      StWrite: begin
        wready_o = !beat_valid_q || axi_wready_i;
        step     = wvalid_i && wready_o;
        if (step) begin
          for (int unsigned i = 0; i < BeatWords; i++) begin
            if (word_offset[31:2] == 30'(i)) begin
              beat_data_d[i] = wdata_i;
              beat_strb_d[i] = wstrb_i;
            end else if (!beat_open_q) begin
              beat_strb_d[i] = '0;  // the first word of a beat
            end
          end
          beat_valid_d = beat_end;
          beat_open_d  = !beat_end;
          beat_last_d  = (left_q == '0);
          if (left_q == '0) begin
            more_d  = (burst_q.len != '0);
            state_d = StResp;
          end
        end
      end

      StResp: begin
        axi_bready_o = 1'b1;
        if (axi_bvalid_i) begin
          err_o       = axi_bresp_i[RespErrBit];
          write_err_d = write_err_q || err_o;
          if (more_q) begin
            state_d = StStart;
          end else begin
            rsp_valid_o = 1'b1;
            rsp_o.last  = 1'b1;
            rsp_o.err   = write_err_q || err_o;
            state_d     = StIdle;
          end
        end
      end

      default: state_d = StIdle;
    endcase

    if (step) begin
      burst_d.addr = burst_q.addr + 30'd1;
      burst_d.len  = burst_q.len - 4'd1;
      left_d       = left_q - 4'd1;
    end
  end

  assign idle_o = (state_q == StIdle);

  assign axi_awvalid_o = aw_pending_q;
  assign axi_awaddr_o  = axi_addr_q;
  assign axi_awlen_o   = 8'(axi_len_q);
  assign axi_awsize_o  = 3'(SizeWidth);
  assign axi_awburst_o = 2'b01;    // INCR
  assign axi_awcache_o = 4'b0010;  // normal memory, not cached; the answer comes from the memory
  assign axi_awprot_o  = 3'b000;   // unprivileged, secure, data
  assign axi_arvalid_o = ar_pending_q;
  assign axi_araddr_o  = axi_addr_q;
  assign axi_arlen_o   = 8'(axi_len_q);
  assign axi_arsize_o  = 3'(SizeWidth);
  assign axi_arburst_o = 2'b01;
  assign axi_arcache_o = 4'b0010;
  assign axi_arprot_o  = 3'b000;
  assign axi_wvalid_o  = beat_valid_q;
  assign axi_wdata_o   = beat_data_q;
  assign axi_wstrb_o   = beat_strb_q;
  assign axi_wlast_o   = beat_last_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q      <= StIdle;
      burst_q      <= '0;
      axi_addr_q   <= '0;
      axi_len_q    <= '0;
      left_q       <= '0;
      aw_pending_q <= 1'b0;
      ar_pending_q <= 1'b0;
      more_q       <= 1'b0;
      write_err_q  <= 1'b0;
      beat_valid_q <= 1'b0;
      beat_open_q  <= 1'b0;
      beat_last_q  <= 1'b0;
      beat_data_q  <= '0;
      beat_strb_q  <= '0;
    end else begin
      state_q      <= state_d;
      burst_q      <= burst_d;
      axi_addr_q   <= axi_addr_d;
      axi_len_q    <= axi_len_d;
      left_q       <= left_d;
      aw_pending_q <= aw_pending_d;
      ar_pending_q <= ar_pending_d;
      more_q       <= more_d;
      write_err_q  <= write_err_d;
      beat_valid_q <= beat_valid_d;
      beat_open_q  <= beat_open_d;
      beat_last_q  <= beat_last_d;
      beat_data_q  <= beat_data_d;
      beat_strb_q  <= beat_strb_d;
    end
  end

  // The words are counted here, so these are not needed.
  logic unused_axi;
  assign unused_axi = ^{axi_rlast_i, axi_rresp_i, axi_bresp_i};

  `ASSERT(RlastMatches_A, state_q == StRead && axi_rvalid_i && axi_rready_o |->
                          axi_rlast_i == (left_q == '0))

endmodule
