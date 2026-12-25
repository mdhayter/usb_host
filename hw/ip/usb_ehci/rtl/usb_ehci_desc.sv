// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Reads or writes a descriptor, or a part of one, as one DMA burst.

module usb_ehci_desc
  import usb_ehci_pkg::*;
(
  input  logic        clk_i,
  input  logic        rst_ni,

  // The request must stay until the pulse on done_o.
  input  logic        req_valid_i,
  input  dma_req_t    req_i,
  output logic        done_o,
  output logic        err_o,        // with done_o: an access failed

  // The words, counted from the start of the burst
  output logic        rword_we_o,
  output logic [3:0]  rword_idx_o,
  output logic [31:0] rword_o,
  output logic [3:0]  wword_idx_o,
  input  logic [31:0] wword_i,      // for wword_idx_o, in the same cycle

  // To the DMA back-end
  output logic        dma_req_valid_o,
  input  logic        dma_req_ready_i,
  output dma_req_t    dma_req_o,
  output logic        dma_wvalid_o,
  input  logic        dma_wready_i,
  output logic [31:0] dma_wdata_o,
  input  logic        dma_rsp_valid_i,
  input  dma_rsp_t    dma_rsp_i
);

  logic       sent_q, sent_d;    // the burst is accepted
  logic       wdone_q, wdone_d;  // all its data is
  logic [3:0] idx_q, idx_d;      // word read or written
  logic       err_q, err_d;

  assign dma_req_valid_o = req_valid_i && !sent_q;
  assign dma_req_o       = req_i;
  assign dma_wvalid_o    = req_valid_i && req_i.we && !wdone_q;
  assign dma_wdata_o     = wword_i;
  assign wword_idx_o     = idx_q;

  assign rword_we_o  = req_valid_i && !req_i.we && dma_rsp_valid_i;
  assign rword_idx_o = idx_q;
  assign rword_o     = dma_rsp_i.data;

  assign done_o = req_valid_i && dma_rsp_valid_i && dma_rsp_i.last;
  assign err_o  = err_q || dma_rsp_i.err;

  always_comb begin
    sent_d  = sent_q || (dma_req_valid_o && dma_req_ready_i);
    wdone_d = wdone_q;
    idx_d   = idx_q;
    err_d   = err_q || (rword_we_o && dma_rsp_i.err);
    if (dma_wvalid_o && dma_wready_i) begin
      idx_d   = idx_q + 4'd1;
      wdone_d = (idx_q == req_i.len);
    end
    if (rword_we_o) begin
      idx_d = idx_q + 4'd1;
    end
    if (done_o) begin
      sent_d  = 1'b0;
      wdone_d = 1'b0;
      idx_d   = '0;
      err_d   = 1'b0;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      sent_q  <= 1'b0;
      wdone_q <= 1'b0;
      idx_q   <= '0;
      err_q   <= 1'b0;
    end else begin
      sent_q  <= sent_d;
      wdone_q <= wdone_d;
      idx_q   <= idx_d;
      err_q   <= err_d;
    end
  end

endmodule
