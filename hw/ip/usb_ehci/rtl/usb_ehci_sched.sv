// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// The schedule engine: the walk of the asynchronous schedule, with the descriptor access and the
// data mover that it uses for memory.

module usb_ehci_sched
  import usb_ehci_pkg::*;
#(
  parameter int unsigned AsyncSleepCycles = 500
) (
  input  logic         clk_i,
  input  logic         rst_ni,

  // See usb_ehci_async
  input  logic         async_enable_i,
  output logic         async_active_o,
  output logic         reclamation_o,
  input  logic         doorbell_i,
  output logic         async_advance_o,
  input  logic         uframe_i,
  input  logic [31:5]  async_addr_i,
  output logic         async_addr_we_o,
  output logic [31:5]  async_addr_o,
  output logic         usbint_o,
  output logic         usberrint_o,

  // Packet buffer: see usb_ehci_pktbuf
  input  logic         slot_valid_i,
  input  logic [2:0]   slot_i,
  output logic         slot_take_o,
  output logic         slot_free_o,
  output logic [2:0]   slot_free_idx_o,
  output logic         buf_we_o,
  output logic [10:0]  buf_addr_o,
  output logic [31:0]  buf_wdata_o,
  input  logic [31:0]  buf_rdata_i,

  // Transactions
  output logic         xreq_valid_o,
  input  logic         xreq_ready_i,
  output xact_req_t    xreq_o,
  input  logic         xrsp_valid_i,
  output logic         xrsp_ready_o,
  input  xact_rsp_t    xrsp_i,

  // To the DMA back-end
  input  logic         dma_stop_i,        // no new burst may begin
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

  logic         desc_valid, desc_done, desc_err, desc_rword_we;
  dma_req_t     desc_req;
  logic [3:0]   desc_rword_idx, desc_wword_idx;
  logic [31:0]  desc_rword, desc_wword;
  logic         move_valid, move_to_mem, move_done, move_err;
  logic [31:12] move_page, move_next_page;
  logic [11:0]  move_offset;
  logic [10:0]  move_len;

  usb_ehci_async #(
    .SleepCycles(AsyncSleepCycles)
  ) u_async (
    .clk_i,
    .rst_ni,
    .enable_i        (async_enable_i),
    .active_o        (async_active_o),
    .reclamation_o,
    .doorbell_i,
    .async_advance_o,
    .uframe_i,
    .addr_i          (async_addr_i),
    .addr_we_o       (async_addr_we_o),
    .addr_o          (async_addr_o),
    .usbint_o,
    .usberrint_o,
    .desc_valid_o    (desc_valid),
    .desc_req_o      (desc_req),
    .desc_done_i     (desc_done),
    .desc_err_i      (desc_err),
    .desc_rword_we_i (desc_rword_we),
    .desc_rword_idx_i(desc_rword_idx),
    .desc_rword_i    (desc_rword),
    .desc_wword_idx_i(desc_wword_idx),
    .desc_wword_o    (desc_wword),
    .move_valid_o    (move_valid),
    .move_to_mem_o   (move_to_mem),
    .move_page_o     (move_page),
    .move_next_page_o(move_next_page),
    .move_offset_o   (move_offset),
    .move_len_o      (move_len),
    .move_done_i     (move_done),
    .move_err_i      (move_err),
    .slot_valid_i,
    .slot_i,
    .slot_take_o,
    .slot_free_o,
    .slot_o          (slot_free_idx_o),
    .xreq_valid_o,
    .xreq_ready_i,
    .xreq_o,
    .xrsp_valid_i,
    .xrsp_ready_o,
    .xrsp_i
  );

  // One of these two is at work at a time, so the DMA back-end's answers are for that one.
  logic        desc_dma_valid, desc_dma_wvalid, move_dma_valid, move_dma_wvalid;
  dma_req_t    desc_dma_req, move_dma_req;
  logic [31:0] desc_dma_wdata, move_dma_wdata;
  logic [3:0]  move_dma_wstrb;
  logic        dma_req_ready;

  usb_ehci_desc u_desc (
    .clk_i,
    .rst_ni,
    .req_valid_i    (desc_valid),
    .req_i          (desc_req),
    .done_o         (desc_done),
    .err_o          (desc_err),
    .rword_we_o     (desc_rword_we),
    .rword_idx_o    (desc_rword_idx),
    .rword_o        (desc_rword),
    .wword_idx_o    (desc_wword_idx),
    .wword_i        (desc_wword),
    .dma_req_valid_o(desc_dma_valid),
    .dma_req_ready_i(dma_req_ready),
    .dma_req_o      (desc_dma_req),
    .dma_wvalid_o   (desc_dma_wvalid),
    .dma_wready_i,
    .dma_wdata_o    (desc_dma_wdata),
    .dma_rsp_valid_i,
    .dma_rsp_i
  );

  usb_ehci_mover u_mover (
    .clk_i,
    .rst_ni,
    .req_valid_i    (move_valid),
    .to_mem_i       (move_to_mem),
    .slot_i         (slot_free_idx_o),
    .page_i         (move_page),
    .next_page_i    (move_next_page),
    .offset_i       (move_offset),
    .len_i          (move_len),
    .done_o         (move_done),
    .err_o          (move_err),
    .buf_we_o,
    .buf_addr_o,
    .buf_wdata_o,
    .buf_rdata_i,
    .dma_req_valid_o(move_dma_valid),
    .dma_req_ready_i(dma_req_ready),
    .dma_req_o      (move_dma_req),
    .dma_wvalid_o   (move_dma_wvalid),
    .dma_wready_i,
    .dma_wdata_o    (move_dma_wdata),
    .dma_wstrb_o    (move_dma_wstrb),
    .dma_rsp_valid_i,
    .dma_rsp_i
  );

  assign dma_req_ready   = dma_req_ready_i && !dma_stop_i;
  assign dma_req_valid_o = (desc_dma_valid || move_dma_valid) && !dma_stop_i;
  assign dma_req_o       = desc_valid ? desc_dma_req : move_dma_req;
  assign dma_wvalid_o    = desc_dma_wvalid || move_dma_wvalid;
  assign dma_wdata_o     = desc_valid ? desc_dma_wdata : move_dma_wdata;
  assign dma_wstrb_o     = desc_valid ? '1 : move_dma_wstrb;

endmodule
