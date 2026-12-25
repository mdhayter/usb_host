// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// The crossings between the bus side and the USB side, except the packet buffer: transactions and
// their results in FIFOs, and the state of the frame timer and the ports in one handshake for each
// direction. Also FRINDEX as software sees it.
//
// When the USB side is reset by itself, which usb_active_i shows, the bus side must be too, before
// it is used again.

`include "prim_assert.sv"

module usb_ehci_cdc
  import usb_ehci_pkg::*;
#(
  parameter int unsigned NumPorts  = 1,
  parameter int unsigned FifoDepth = 4   // transactions on the way in each direction
) (
  // Bus side
  input  logic                       clk_i,
  input  logic                       rst_ni,
  input  logic                       usb_active_i,    // the USB side is out of reset, synchronised

  input  logic                       xreq_valid_i,
  output logic                       xreq_ready_o,
  input  xact_req_t                  xreq_i,
  output logic                       xrsp_valid_o,
  input  logic                       xrsp_ready_i,
  output xact_rsp_t                  xrsp_o,

  input  logic                       run_i,           // USBCMD.RS
  output logic                       halted_o,        // the frame timer stands still
  input  logic                       frindex_we_i,    // software writes it; taken only while halted
  input  logic [13:0]                frindex_i,
  output logic [13:0]                frindex_o,
  output logic                       uframe_o,        // pulse: frindex_o is a new microframe
  output logic                       rollover_o,      // pulse: it has passed the end of the list
  output logic                       tt_result_o,     // pulse: the translator has a result
  input  port_ctrl_t [NumPorts-1:0]  port_ctrl_i,
  input  logic [NumPorts-1:0]        port_disable_i,  // pulses
  output port_state_t [NumPorts-1:0] port_state_o,
  output logic [NumPorts-1:0]        conn_change_o,   // pulses
  output logic [NumPorts-1:0]        enable_change_o,

  // USB side: the same signals at the frame timer, the ports and the transaction engine
  input  logic                       clk_usb_i,
  input  logic                       rst_usb_ni,

  output logic                       usb_xreq_valid_o,
  input  logic                       usb_xreq_ready_i,
  output xact_req_t                  usb_xreq_o,
  input  logic                       usb_xrsp_valid_i,
  output logic                       usb_xrsp_ready_o,
  input  xact_rsp_t                  usb_xrsp_i,

  output logic                       usb_run_o,
  input  logic                       usb_halted_i,
  output logic                       usb_frindex_we_o,
  output logic [13:0]                usb_frindex_o,
  input  logic [13:0]                usb_frindex_i,
  input  logic                       usb_uframe_i,
  input  logic                       usb_tt_result_i,
  output port_ctrl_t [NumPorts-1:0]  usb_port_ctrl_o,
  output logic [NumPorts-1:0]        usb_port_disable_o,
  input  port_state_t [NumPorts-1:0] usb_port_state_i,
  input  logic [NumPorts-1:0]        usb_conn_change_i,
  input  logic [NumPorts-1:0]        usb_enable_change_i
);

  //////////////////
  // Transactions //
  //////////////////

  prim_fifo_async #(
    .Width($bits(xact_req_t)),
    .Depth(FifoDepth)
  ) u_xreq_fifo (
    .clk_wr_i (clk_i),
    .rst_wr_ni(rst_ni),
    .wvalid_i (xreq_valid_i),
    .wready_o (xreq_ready_o),
    .wdata_i  (xreq_i),
    .wdepth_o (),
    .clk_rd_i (clk_usb_i),
    .rst_rd_ni(rst_usb_ni),
    .rvalid_o (usb_xreq_valid_o),
    .rready_i (usb_xreq_ready_i),
    .rdata_o  (usb_xreq_o),
    .rdepth_o ()
  );

  logic rsp_valid;
  prim_fifo_async #(
    .Width($bits(xact_rsp_t)),
    .Depth(FifoDepth)
  ) u_xrsp_fifo (
    .clk_wr_i (clk_usb_i),
    .rst_wr_ni(rst_usb_ni),
    .wvalid_i (usb_xrsp_valid_i),
    .wready_o (usb_xrsp_ready_o),
    .wdata_i  (usb_xrsp_i),
    .wdepth_o (),
    .clk_rd_i (clk_i),
    .rst_rd_ni(rst_ni),
    .rvalid_o (rsp_valid),
    .rready_i (xrsp_valid_o && xrsp_ready_i),
    .rdata_o  (xrsp_o),
    .rdepth_o ()
  );

  // A reset of the USB side alone, when the PHY is lost, puts its pointer of the FIFO back to 0,
  // which looks like results. usb_active_i falls at about the same time, so a result counts only
  // when it has been there for some cycles with usb_active_i still high.
  localparam logic [1:0] RspSettleCycles = 2'd3;
  logic [1:0] settle_q, settle_d;

  assign xrsp_valid_o = rsp_valid && usb_active_i && settle_q == RspSettleCycles;
  always_comb begin
    settle_d = settle_q;
    if (!rsp_valid || (xrsp_valid_o && xrsp_ready_i)) begin
      settle_d = '0;
    end else if (settle_q != RspSettleCycles) begin
      settle_d = settle_q + 2'd1;
    end
  end

  ///////////
  // State //
  ///////////

  // RS and a write of FRINDEX share the handshake, so the timer gets the write before it starts.
  logic [13:0] frindex_w_q, frindex_w_d;
  logic        unused_cmd_update;

  usb_ehci_state_sync #(
    .StateWidth(1 + 14 + $bits(port_ctrl_i)),
    .EventWidth(1 + NumPorts)
  ) u_to_usb (
    .clk_src_i (clk_i),
    .rst_src_ni(rst_ni),
    .state_i   ({run_i, frindex_w_d, port_ctrl_i}),
    .event_i   ({frindex_we_i, port_disable_i}),
    .clk_dst_i (clk_usb_i),
    .rst_dst_ni(rst_usb_ni),
    .state_o   ({usb_run_o, usb_frindex_o, usb_port_ctrl_o}),
    .event_o   ({usb_frindex_we_o, usb_port_disable_o}),
    .update_o  (unused_cmd_update)
  );

  logic        running, update, uframe;
  logic [13:0] frindex_arrived;

  usb_ehci_state_sync #(
    .StateWidth(1 + 14 + $bits(usb_port_state_i)),
    .EventWidth(2 + 2 * NumPorts)
  ) u_to_bus (
    .clk_src_i (clk_usb_i),
    .rst_src_ni(rst_usb_ni),
    .state_i   ({!usb_halted_i, usb_frindex_i, usb_port_state_i}),
    .event_i   ({usb_uframe_i, usb_tt_result_i, usb_conn_change_i, usb_enable_change_i}),
    .clk_dst_i (clk_i),
    .rst_dst_ni(rst_ni),
    .state_o   ({running, frindex_arrived, port_state_o}),
    .event_o   ({uframe, tt_result_o, conn_change_o, enable_change_o}),
    .update_o  (update)
  );

  // FRINDEX as software sees it. While the timer stands still only software changes it, and what
  // arrives may be from before a write.
  logic        running_q;
  logic [13:0] frindex_q, frindex_d;

  always_comb begin
    frindex_d   = frindex_q;
    frindex_w_d = frindex_w_q;
    if (update && (running || running_q)) begin
      frindex_d = frindex_arrived;
    end
    if (frindex_we_i) begin
      frindex_w_d = frindex_i;
      if (!running) begin
        frindex_d = frindex_i;
      end
    end
  end

  assign halted_o   = !running;
  assign frindex_o  = frindex_d;
  assign uframe_o   = uframe;
  assign rollover_o = update && (running || running_q) && (frindex_d[13] != frindex_q[13]);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      settle_q    <= '0;
      running_q   <= 1'b0;
      frindex_q   <= '0;
      frindex_w_q <= '0;
    end else begin
      settle_q    <= settle_d;
      running_q   <= running;
      frindex_q   <= frindex_d;
      frindex_w_q <= frindex_w_d;
    end
  end

  `ASSERT_INIT(NumPortsValid_A, NumPorts >= 1)

endmodule
