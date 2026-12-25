// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Shares the DMA back-end between the descriptors and the payload, one burst at a time. The
// descriptors go first, since the engine waits for them. The back-end takes the words of a write
// before the next burst, and answers in order, so the owner of each burst is all there is to keep.

`include "prim_assert.sv"

module usb_ehci_dma_arb
  import usb_ehci_pkg::*;
#(
  parameter int unsigned Depth = 8  // bursts that wait for their answer
) (
  input  logic              clk_i,
  input  logic              rst_ni,

  // 0 for descriptors, 1 for payload. Each with a write waiting may show its words before its
  // burst is taken.
  input  logic [1:0]        req_valid_i,
  output logic [1:0]        req_ready_o,
  input  dma_req_t [1:0]    req_i,
  input  logic [1:0]        wvalid_i,
  output logic [1:0]        wready_o,
  input  logic [1:0][31:0]  wdata_i,
  input  logic [1:0][3:0]   wstrb_i,
  output logic [1:0]        rsp_valid_o,

  // The back-end, whose answers go to both with their own rsp_valid_o
  input  logic              stop_i,       // no new burst may begin
  output logic              req_valid_o,
  input  logic              req_ready_i,
  output dma_req_t          req_o,
  output logic              wvalid_o,
  input  logic              wready_i,
  output logic [31:0]       wdata_o,
  output logic [3:0]        wstrb_o,
  input  logic              rsp_valid_i,
  input  logic              rsp_last_i
);

  logic room, accept, winner;
  logic writer_q;      // whose burst was taken last
  logic answered, pending;

  assign winner      = !req_valid_i[0];
  assign req_valid_o = |req_valid_i && room && !stop_i;
  assign req_o       = req_i[winner];
  assign accept      = req_valid_o && req_ready_i;
  assign req_ready_o = {accept && winner, accept && !winner};

  prim_fifo_sync #(
    .Width(1),
    .Pass (1'b0),
    .Depth(Depth)
  ) u_owners (
    .clk_i,
    .rst_ni,
    .clr_i   (1'b0),
    .wvalid_i(accept),
    .wready_o(room),
    .wdata_i (winner),
    .rvalid_o(pending),
    .rready_i(rsp_valid_i && rsp_last_i),
    .rdata_o (answered),
    .full_o  (),
    .depth_o (),
    .err_o   ()
  );

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      writer_q <= 1'b0;
    end else if (accept) begin
      writer_q <= winner;
    end
  end

  assign wvalid_o = wvalid_i[writer_q];
  assign wdata_o  = wdata_i[writer_q];
  assign wstrb_o  = wstrb_i[writer_q];
  assign wready_o = {wready_i && writer_q, wready_i && !writer_q};

  assign rsp_valid_o = {rsp_valid_i && answered, rsp_valid_i && !answered};

  `ASSERT_INIT(DepthMin_A, Depth >= 1)
  `ASSERT(RspExpected_A, rsp_valid_i |-> pending)

  logic unused_pending;
  assign unused_pending = pending;

endmodule
