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

  // See usb_ehci_walk
  input  logic         periodic_enable_i,
  output logic         periodic_active_o,
  input  logic [31:12] list_base_i,
  input  logic [12:0]  frindex_i,
  input  logic         async_enable_i,
  output logic         async_active_o,
  output logic         reclamation_o,
  input  logic         doorbell_i,
  output logic         async_advance_o,
  input  logic         uframe_i,
  input  logic         root_tt_i,
  input  logic         root_hub0_i,
  input  logic         tt_result_i,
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
  logic [2:0]   move_slot;
  logic [31:12] move_page, move_next_page;
  logic [11:0]  move_offset;
  logic [10:0]  move_len;

  usb_ehci_walk #(
    .SleepCycles(AsyncSleepCycles)
  ) u_walk (
    .clk_i,
    .rst_ni,
    .periodic_enable_i,
    .periodic_active_o,
    .list_base_i,
    .frindex_i,
    .enable_i        (async_enable_i),
    .active_o        (async_active_o),
    .reclamation_o,
    .doorbell_i,
    .async_advance_o,
    .uframe_i,
    .root_tt_i,
    .root_hub0_i,
    .tt_result_i,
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
    .move_slot_o     (move_slot),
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
    .slot_free_idx_o,
    .xreq_valid_o,
    .xreq_ready_i,
    .xreq_o,
    .xrsp_valid_i,
    .xrsp_ready_o,
    .xrsp_i
  );

  // Both may be at work at once: 0 is the descriptors, 1 the payload.
  logic [1:0]       dma_valid, dma_ready, dma_wvalid, dma_wready, dma_rsp_valid;
  dma_req_t [1:0]   dma_req;
  logic [1:0][31:0] dma_wdata;
  logic [3:0]       move_wstrb;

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
    .dma_req_valid_o(dma_valid[0]),
    .dma_req_ready_i(dma_ready[0]),
    .dma_req_o      (dma_req[0]),
    .dma_wvalid_o   (dma_wvalid[0]),
    .dma_wready_i   (dma_wready[0]),
    .dma_wdata_o    (dma_wdata[0]),
    .dma_rsp_valid_i(dma_rsp_valid[0]),
    .dma_rsp_i
  );

  usb_ehci_mover u_mover (
    .clk_i,
    .rst_ni,
    .req_valid_i    (move_valid),
    .to_mem_i       (move_to_mem),
    .slot_i         (move_slot),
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
    .dma_req_valid_o(dma_valid[1]),
    .dma_req_ready_i(dma_ready[1]),
    .dma_req_o      (dma_req[1]),
    .dma_wvalid_o   (dma_wvalid[1]),
    .dma_wready_i   (dma_wready[1]),
    .dma_wdata_o    (dma_wdata[1]),
    .dma_wstrb_o    (move_wstrb),
    .dma_rsp_valid_i(dma_rsp_valid[1]),
    .dma_rsp_i
  );

  usb_ehci_dma_arb u_arb (
    .clk_i,
    .rst_ni,
    .req_valid_i(dma_valid),
    .req_ready_o(dma_ready),
    .req_i      (dma_req),
    .wvalid_i   (dma_wvalid),
    .wready_o   (dma_wready),
    .wdata_i    (dma_wdata),
    .wstrb_i    ({move_wstrb, 4'b1111}),
    .rsp_valid_o(dma_rsp_valid),
    .stop_i     (dma_stop_i),
    .req_valid_o(dma_req_valid_o),
    .req_ready_i(dma_req_ready_i),
    .req_o      (dma_req_o),
    .wvalid_o   (dma_wvalid_o),
    .wready_i   (dma_wready_i),
    .wdata_o    (dma_wdata_o),
    .wstrb_o    (dma_wstrb_o),
    .rsp_valid_i(dma_rsp_valid_i),
    .rsp_last_i (dma_rsp_i.last)
  );

endmodule
