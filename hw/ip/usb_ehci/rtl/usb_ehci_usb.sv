// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// The USB side of a controller with one port, all on the PHY's clock: the transaction engine, the
// frame timer, port control and the link.

module usb_ehci_usb
  import usb_ehci_pkg::*;
#(
  parameter bit RootPortTt = 1'b1
) (
  input  logic        clk_i,
  input  logic        rst_ni,

  // Transactions: see usb_ehci_xact
  input  logic        req_valid_i,
  output logic        req_ready_o,
  input  xact_req_t   req_i,
  output logic        rsp_valid_o,
  input  logic        rsp_ready_i,
  output xact_rsp_t   rsp_o,
  output logic [12:0] buf_raddr_o,
  input  logic [7:0]  buf_rdata_i,
  output logic        buf_we_o,
  output logic [12:0] buf_waddr_o,
  output logic [7:0]  buf_wdata_o,

  // Frame timer: see usb_ehci_frame_timer
  input  logic        run_i,
  output logic        halted_o,
  input  logic        frindex_we_i,
  input  logic [13:0] frindex_i,
  output logic [13:0] frindex_o,
  output logic        uframe_o,

  // Port: see usb_ehci_port_ctrl
  input  port_ctrl_t  port_ctrl_i,
  input  logic        port_disable_i,
  output port_state_t port_state_o,
  output logic        conn_change_o,
  output logic        enable_change_o,

  output utmi_req_t   utmi_req_o,  // phy_reset is 0
  input  utmi_rsp_t   utmi_rsp_i
);

  // The link's sources: 0 is port control, 1 the SOFs and 2 the transactions.
  logic [2:0]      src_valid, src_last, src_ack, src_done, src_abort;
  logic [2:0][7:0] src_data;

  logic            low_on_full;
  logic            rx_active, rx_valid, rx_end, rx_err, rx_busy;
  logic [7:0]      rx_data;
  logic [15:0]     time_left;
  logic            eof2;
  utmi_req_t       utmi_ctrl;

  usb_ehci_xact u_xact (
    .clk_i,
    .rst_ni,
    .req_valid_i,
    .req_ready_o,
    .req_i,
    .rsp_valid_o,
    .rsp_ready_i,
    .rsp_o,
    .enabled_i    (port_state_o.enabled),
    .speed_i      (port_state_o.speed),
    .time_left_i  (time_left),
    .low_on_full_o(low_on_full),
    .tx_valid_o   (src_valid[2]),
    .tx_data_o    (src_data[2]),
    .tx_last_o    (src_last[2]),
    .tx_ack_i     (src_ack[2]),
    .tx_done_i    (src_done[2]),
    .tx_abort_i   (src_abort[2]),
    .rx_active_i  (rx_active),
    .rx_valid_i   (rx_valid),
    .rx_data_i    (rx_data),
    .rx_end_i     (rx_end),
    .rx_err_i     (rx_err),
    .rx_busy_i    (rx_busy),
    .buf_raddr_o,
    .buf_rdata_i,
    .buf_we_o,
    .buf_waddr_o,
    .buf_wdata_o
  );

  usb_ehci_frame_timer u_frame_timer (
    .clk_i,
    .rst_ni,
    .run_i,
    .halted_o,
    .frindex_we_i,
    .frindex_i,
    .frindex_o,
    .uframe_start_o(uframe_o),
    .sof_en_i      (port_state_o.enabled),
    .speed_i       (port_state_o.speed),
    .time_left_o   (time_left),
    .eof2_o        (eof2),
    .missed_o      (),
    .tx_valid_o    (src_valid[1]),
    .tx_data_o     (src_data[1]),
    .tx_last_o     (src_last[1]),
    .tx_ack_i      (src_ack[1]),
    .tx_done_i     (src_done[1]),
    .tx_abort_i    (src_abort[1])
  );

  usb_ehci_port_ctrl #(
    .RootPortTt(RootPortTt)
  ) u_port_ctrl (
    .clk_i,
    .rst_ni,
    .power_i          (port_ctrl_i.power),
    .reset_i          (port_ctrl_i.reset),
    .disable_i        (port_disable_i),
    // Also what began while we sent, which the link hides
    .babble_i         (eof2 && utmi_rsp_i.rx_active),
    .connected_o      (port_state_o.connected),
    .conn_change_o,
    .enabled_o        (port_state_o.enabled),
    .enable_change_o,
    .reset_busy_o     (port_state_o.reset_busy),
    .speed_o          (port_state_o.speed),
    .line_status_o    (port_state_o.line_status),
    .tx_valid_o       (src_valid[0]),
    .tx_data_o        (src_data[0]),
    .tx_last_o        (src_last[0]),
    .tx_ack_i         (src_ack[0]),
    .utmi_ctrl_o      (utmi_ctrl),
    .line_state_i     (utmi_rsp_i.line_state),
    .host_disconnect_i(utmi_rsp_i.host_disconnect)
  );

  usb_ehci_link u_link (
    .clk_i,
    .rst_ni,
    .src_valid_i  (src_valid),
    .src_data_i   (src_data),
    .src_last_i   (src_last),
    .src_ack_o    (src_ack),
    .src_done_o   (src_done),
    .src_abort_o  (src_abort),
    .low_on_full_i(low_on_full),
    .rx_active_o  (rx_active),
    .rx_valid_o   (rx_valid),
    .rx_data_o    (rx_data),
    .rx_end_o     (rx_end),
    .rx_err_o     (rx_err),
    .rx_busy_o    (rx_busy),
    .utmi_ctrl_i  (utmi_ctrl),
    .utmi_req_o,
    .utmi_rsp_i
  );

  // The chirp is over when port control stops it.
  logic unused_src;
  assign unused_src = ^{src_done[0], src_abort[0]};

endmodule
