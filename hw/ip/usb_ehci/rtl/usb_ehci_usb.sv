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
  output logic        tt_result_o,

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
  logic            port_active, link_busy;
  utmi_req_t       utmi_ctrl;

  // Transactions, behind the translator
  logic            xreq_valid, xreq_ready, xrsp_valid, xrsp_ready, xbuf_we;
  xact_req_t       xreq;
  logic            xstream, xstream_open;
  logic [10:0]     xstream_len;
  xact_rsp_t       xrsp;
  logic [12:0]     xbuf_raddr, xbuf_waddr;
  logic [7:0]      xbuf_rdata, xbuf_wdata;
  logic [15:0]     xtime_left;

  if (RootPortTt) begin : gen_tt
    usb_ehci_tt u_tt (
      .clk_i,
      .rst_ni,
      .req_valid_i,
      .req_ready_o,
      .req_i,
      .rsp_valid_o,
      .rsp_ready_i,
      .rsp_o,
      .buf_raddr_o,
      .buf_rdata_i,
      .buf_we_o,
      .buf_waddr_o,
      .buf_wdata_o,
      .enabled_i   (port_active),
      .speed_i     (port_state_o.speed),
      .uframe_i    (uframe_o),
      .uframe_num_i(frindex_o[2:0]),
      .time_left_i (time_left),
      .result_o    (tt_result_o),
      .xtime_left_o(xtime_left),
      .xreq_valid_o(xreq_valid),
      .xreq_ready_i(xreq_ready),
      .xreq_o      (xreq),
      .xrsp_valid_i(xrsp_valid),
      .xrsp_ready_o(xrsp_ready),
      .xrsp_i      (xrsp),
      .xstream_o   (xstream),
      .xstream_open_o(xstream_open),
      .xstream_len_o(xstream_len),
      .xbuf_raddr_i(xbuf_raddr),
      .xbuf_rdata_o(xbuf_rdata),
      .xbuf_we_i   (xbuf_we),
      .xbuf_waddr_i(xbuf_waddr),
      .xbuf_wdata_i(xbuf_wdata)
    );
  end else begin : gen_no_tt
    // Only high speed: port control enables the port at no other.
    assign tt_result_o = 1'b0;
    assign xtime_left  = time_left;
    assign xstream     = 1'b0;
    assign xstream_open = 1'b0;
    assign xstream_len = '0;
    assign xreq_valid  = req_valid_i;
    assign req_ready_o = xreq_ready;
    assign xreq        = req_i;
    assign rsp_valid_o = xrsp_valid;
    assign xrsp_ready  = rsp_ready_i;
    assign rsp_o       = xrsp;
    assign buf_raddr_o = xbuf_raddr;
    assign xbuf_rdata  = buf_rdata_i;
    assign buf_we_o    = xbuf_we;
    assign buf_waddr_o = xbuf_waddr;
    assign buf_wdata_o = xbuf_wdata;
  end

  usb_ehci_xact u_xact (
    .clk_i,
    .rst_ni,
    .req_valid_i  (xreq_valid),
    .req_ready_o  (xreq_ready),
    .req_i        (xreq),
    .rsp_valid_o  (xrsp_valid),
    .rsp_ready_i  (xrsp_ready),
    .rsp_o        (xrsp),
    .stream_i     (xstream),
    .stream_open_i(xstream_open),
    .stream_len_i (xstream_len),
    .enabled_i    (port_active),
    .speed_i      (port_state_o.speed),
    .time_left_i  (xtime_left),
    .uframe_i     (frindex_o[2:0]),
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
    .buf_raddr_o  (xbuf_raddr),
    .buf_rdata_i  (xbuf_rdata),
    .buf_we_o     (xbuf_we),
    .buf_waddr_o  (xbuf_waddr),
    .buf_wdata_o  (xbuf_wdata)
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
    .sof_en_i      (port_active),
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
    .suspend_i        (port_ctrl_i.suspend),
    .resume_i         (port_ctrl_i.resume),
    // usb_ehci_xact is ready when it has no transaction.
    .idle_i           (xreq_ready && !src_valid[1] && !link_busy),
    .disable_i        (port_disable_i),
    // Also what began while we sent, which the link hides
    .babble_i         (eof2 && utmi_rsp_i.rx_active),
    .connected_o      (port_state_o.connected),
    .conn_change_o,
    .enabled_o        (port_state_o.enabled),
    .active_o         (port_active),
    .suspended_o      (port_state_o.suspended),
    .wake_o           (port_state_o.wake),
    .resuming_o       (port_state_o.resuming),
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
    .busy_o       (link_busy),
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
