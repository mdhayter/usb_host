// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// The USB side of the controller, all on one clock: for each port a frame timer, port control and
// the link, and for all of them the transaction engine and the root ports' translator.
//
// With one port the engine works for the translator while the port is not at high speed. With two
// ports it sends each packet to all ports at high speed, and the translator, which takes the split
// transactions for hub address 0, has an engine of its own.

`include "prim_assert.sv"

module usb_ehci_usb
  import usb_ehci_pkg::*;
#(
  parameter int unsigned NumPorts   = 1,
  parameter bit          RootPortTt = 1'b1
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

  // Ports: see usb_ehci_port_ctrl
  input  logic        [NumPorts-1:0] port_rst_ni,  // the port alone; in step with clk_i
  input  port_ctrl_t  [NumPorts-1:0] port_ctrl_i,
  input  logic        [NumPorts-1:0] port_disable_i,
  output port_state_t [NumPorts-1:0] port_state_o,
  output logic        [NumPorts-1:0] conn_change_o,
  output logic        [NumPorts-1:0] enable_change_o,

  output utmi_req_t   [NumPorts-1:0] utmi_req_o,  // phy_reset is 0
  input  utmi_rsp_t   [NumPorts-1:0] utmi_rsp_i
);

  // The answer of a device behind a second port's clock crossing comes later: up to 8 cycles for
  // the way out, and 5 back.
  localparam logic [10:0] CdcCycles = (NumPorts == 1) ? 11'd0 : 11'd14;

  ///////////
  // Ports //
  ///////////

  logic       [NumPorts-1:0]       active, high;       // traffic, and at high speed
  usb_speed_e [NumPorts-1:0]       speed;
  logic       [NumPorts-1:0][15:0] time_left;
  logic       [NumPorts-1:0]       xact_idle;          // no transaction for the port is under way
  // Transactions, to and from the links
  logic       [NumPorts-1:0]       tx_valid, tx_last, tx_ack, tx_done, tx_abort, tx_ready, tx_hold;
  logic       [NumPorts-1:0][7:0]  tx_data, rx_data;
  logic       [NumPorts-1:0]       rx_active, rx_valid, rx_end, rx_err, rx_busy;
  logic       [NumPorts-1:0]       low_on_full;
  // The timers all count the same.
  logic       [NumPorts-1:0]       halted, uframe;
  logic       [NumPorts-1:0][13:0] frindex;

  assign halted_o  = halted[0];
  assign uframe_o  = uframe[0];
  assign frindex_o = frindex[0];

  logic unused_counts;
  assign unused_counts = ^{halted, uframe, frindex};

  for (genvar p = 0; p < NumPorts; p++) begin : gen_ports
    // The link's sources: 0 is port control, 1 the SOFs and 2 the transactions.
    logic [2:0]      src_valid, src_last, src_ack, src_done, src_abort, link_abort;
    logic [2:0][7:0] src_data;
    logic            eof2, link_busy;
    utmi_req_t       utmi_ctrl;

    assign src_valid[2] = tx_valid[p];
    assign src_data[2]  = tx_data[p];
    assign src_last[2]  = tx_last[p];
    assign tx_ack[p]    = src_ack[2];
    assign tx_done[p]   = src_done[2];
    assign tx_abort[p]  = src_abort[2];
    // In reset the link doesn't answer, and whoever waits for it isn't in reset.
    assign src_abort    = link_abort | {3{!port_rst_ni[p]}};

    assign speed[p] = port_state_o[p].speed;
    assign high[p]  = active[p] && (speed[p] == SpeedHigh);

    usb_ehci_frame_timer u_frame_timer (
      .clk_i,
      .rst_ni,
      .run_i,
      .halted_o      (halted[p]),
      .frindex_we_i,
      .frindex_i,
      .frindex_o     (frindex[p]),
      .uframe_start_o(uframe[p]),
      .sof_en_i      (active[p]),
      .speed_i       (speed[p]),
      .time_left_o   (time_left[p]),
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
      .rst_ni           (port_rst_ni[p]),
      .power_i          (port_ctrl_i[p].power),
      .reset_i          (port_ctrl_i[p].reset),
      .suspend_i        (port_ctrl_i[p].suspend),
      .resume_i         (port_ctrl_i[p].resume),
      .test_i           (port_ctrl_i[p].test),
      .idle_i           (xact_idle[p] && !src_valid[1] && !link_busy),
      .disable_i        (port_disable_i[p]),
      // Also what began while we sent, which the link hides
      .babble_i         (eof2 && utmi_rsp_i[p].rx_active),
      .connected_o      (port_state_o[p].connected),
      .conn_change_o    (conn_change_o[p]),
      .enabled_o        (port_state_o[p].enabled),
      .active_o         (active[p]),
      .suspended_o      (port_state_o[p].suspended),
      .wake_o           (port_state_o[p].wake),
      .resuming_o       (port_state_o[p].resuming),
      .enable_change_o  (enable_change_o[p]),
      .reset_busy_o     (port_state_o[p].reset_busy),
      .speed_o          (port_state_o[p].speed),
      .line_status_o    (port_state_o[p].line_status),
      .tx_valid_o       (src_valid[0]),
      .tx_data_o        (src_data[0]),
      .tx_last_o        (src_last[0]),
      .tx_ack_i         (src_ack[0]),
      .tx_done_i        (src_done[0]),
      .tx_abort_i       (src_abort[0]),
      .utmi_ctrl_o      (utmi_ctrl),
      .line_state_i     (utmi_rsp_i[p].line_state),
      .host_disconnect_i(utmi_rsp_i[p].host_disconnect)
    );

    usb_ehci_link u_link (
      .clk_i,
      .rst_ni       (port_rst_ni[p]),
      .src_valid_i  (src_valid),
      .src_data_i   (src_data),
      .src_last_i   (src_last),
      .src_ack_o    (src_ack),
      .src_done_o   (src_done),
      .src_abort_o  (link_abort),
      .busy_o       (link_busy),
      .ready_o      (tx_ready[p]),
      .hold_i       (tx_hold[p]),
      .low_on_full_i(low_on_full[p]),
      .rx_active_o  (rx_active[p]),
      .rx_valid_o   (rx_valid[p]),
      .rx_data_o    (rx_data[p]),
      .rx_end_o     (rx_end[p]),
      .rx_err_o     (rx_err[p]),
      .rx_busy_o    (rx_busy[p]),
      .utmi_ctrl_i  (utmi_ctrl),
      .utmi_req_o   (utmi_req_o[p]),
      .utmi_rsp_i   (utmi_rsp_i[p])
    );
  end

  ////////////////
  // Translator //
  ////////////////

  localparam int unsigned PortWidth = prim_util_pkg::vbits(NumPorts);

  // The requests for the translator. With one port they are all of them.
  logic                 tt_req_valid, tt_req_ready, tt_rsp_valid, tt_rsp_ready;
  xact_rsp_t            tt_rsp;
  logic [12:0]          tt_raddr, tt_waddr;
  logic [7:0]           tt_wdata;
  logic                 tt_we;
  // Its transactions
  logic [PortWidth-1:0] xport;
  logic                 xreq_valid, xreq_ready, xrsp_valid, xrsp_ready, xbuf_we;
  xact_req_t            xreq;
  xact_rsp_t            xrsp;
  logic                 xstream, xstream_open;
  logic [10:0]          xstream_len;
  logic [12:0]          xbuf_raddr, xbuf_waddr;
  logic [7:0]           xbuf_rdata, xbuf_wdata;
  logic [15:0]          xtime_left;

  if (RootPortTt) begin : gen_tt
    usb_ehci_tt #(
      .NumPorts(NumPorts)
    ) u_tt (
      .clk_i,
      .rst_ni,
      .req_valid_i   (tt_req_valid),
      .req_ready_o   (tt_req_ready),
      .req_i,
      .rsp_valid_o   (tt_rsp_valid),
      .rsp_ready_i   (tt_rsp_ready),
      .rsp_o         (tt_rsp),
      .buf_raddr_o   (tt_raddr),
      .buf_rdata_i,
      .buf_we_o      (tt_we),
      .buf_waddr_o   (tt_waddr),
      .buf_wdata_o   (tt_wdata),
      .pass_i        ((NumPorts == 1) && (speed[0] == SpeedHigh)),
      .enabled_i     (active),
      .speed_i       (speed),
      .uframe_i      (uframe_o),
      .uframe_num_i  (frindex_o[2:0]),
      .time_left_i   (time_left),
      .result_o      (tt_result_o),
      .xport_o       (xport),
      .xtime_left_o  (xtime_left),
      .xreq_valid_o  (xreq_valid),
      .xreq_ready_i  (xreq_ready),
      .xreq_o        (xreq),
      .xrsp_valid_i  (xrsp_valid),
      .xrsp_ready_o  (xrsp_ready),
      .xrsp_i        (xrsp),
      .xstream_o     (xstream),
      .xstream_open_o(xstream_open),
      .xstream_len_o (xstream_len),
      .xbuf_raddr_i  (xbuf_raddr),
      .xbuf_rdata_o  (xbuf_rdata),
      .xbuf_we_i     (xbuf_we),
      .xbuf_waddr_i  (xbuf_waddr),
      .xbuf_wdata_i  (xbuf_wdata)
    );
  end else begin : gen_no_tt
    // Only high speed: port control enables a port at no other.
    assign tt_result_o  = 1'b0;
    assign xport        = '0;
    assign xtime_left   = time_left[0];
    assign xstream      = 1'b0;
    assign xstream_open = 1'b0;
    assign xstream_len  = '0;
    assign xreq_valid   = tt_req_valid;
    assign tt_req_ready = xreq_ready;
    assign xreq         = req_i;
    assign tt_rsp_valid = xrsp_valid;
    assign xrsp_ready   = tt_rsp_ready;
    assign tt_rsp       = xrsp;
    assign tt_raddr     = xbuf_raddr;
    assign xbuf_rdata   = buf_rdata_i;
    assign tt_we        = xbuf_we;
    assign tt_waddr     = xbuf_waddr;
    assign tt_wdata     = xbuf_wdata;
  end

  // The engine for the transactions above, on port xport
  logic       xtx_valid, xtx_last, xtx_ack, xtx_done, xtx_abort, xlow_on_full;
  logic [7:0] xtx_data;

  usb_ehci_xact #(
    .FullTimeout(11'd88 + CdcCycles),
    .LowTimeout (11'd718 + CdcCycles),
    // The crossing holds 8 bytes more, each up to 47 cycles with bit stuffing.
    .CutTime    ((NumPorts == 1) ? 16'd500 : 16'd900)
  ) u_xact (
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
    .enabled_i    (active[xport]),
    .speed_i      (speed[xport]),
    .time_left_i  (xtime_left),
    .uframe_i     (frindex_o[2:0]),
    .low_on_full_o(xlow_on_full),
    .tx_valid_o   (xtx_valid),
    .tx_data_o    (xtx_data),
    .tx_last_o    (xtx_last),
    .tx_ack_i     (xtx_ack),
    .tx_done_i    (xtx_done),
    .tx_abort_i   (xtx_abort),
    .rx_active_i  (rx_active[xport]),
    .rx_valid_i   (rx_valid[xport]),
    .rx_data_i    (rx_data[xport]),
    .rx_end_i     (rx_end[xport]),
    .rx_err_i     (rx_err[xport]),
    .rx_busy_i    (rx_busy[xport]),
    .buf_raddr_o  (xbuf_raddr),
    .buf_rdata_i  (xbuf_rdata),
    .buf_we_o     (xbuf_we),
    .buf_waddr_o  (xbuf_waddr),
    .buf_wdata_o  (xbuf_wdata)
  );

  if (NumPorts == 1) begin : gen_one_port
    assign tt_req_valid = req_valid_i;
    assign req_ready_o  = tt_req_ready;
    assign rsp_valid_o  = tt_rsp_valid;
    assign tt_rsp_ready = rsp_ready_i;
    assign rsp_o        = tt_rsp;
    assign buf_raddr_o  = tt_raddr;
    assign buf_we_o     = tt_we;
    assign buf_waddr_o  = tt_waddr;
    assign buf_wdata_o  = tt_wdata;

    assign tx_valid[0]    = xtx_valid;
    assign tx_data[0]     = xtx_data;
    assign tx_last[0]     = xtx_last;
    assign tx_hold[0]     = 1'b0;
    assign xtx_ack        = tx_ack[0];
    assign xtx_done       = tx_done[0];
    assign xtx_abort      = tx_abort[0];
    assign low_on_full[0] = xlow_on_full;
    assign xact_idle[0]   = xreq_ready;

    logic unused_ports;
    assign unused_ports = ^{tx_ready, high};
  end else begin : gen_more_ports
    // The engine for all ports at high speed
    logic                     hreq_valid, hreq_ready, hrsp_valid, hbuf_we;
    xact_rsp_t                hrsp;
    logic [12:0]              hbuf_raddr, hbuf_waddr;
    logic [7:0]               hbuf_wdata;
    logic [15:0]              htime_left;
    logic                     htx_valid, htx_last, htx_ack, htx_done, htx_abort;
    logic [7:0]               htx_data;
    logic                     hrx_active, hrx_valid, hrx_end, hrx_err, hrx_busy;
    logic [7:0]               hrx_data;
    logic [NumPorts-1:0]      fan_valid, fan_last;
    logic [NumPorts-1:0][7:0] fan_data;
    logic                     fan_hold;

    // One request at a time, for the engine or for the translator
    logic to_tt, busy_q, busy_d, tt_q, tt_d;
    assign to_tt        = RootPortTt && req_i.split.en && (req_i.split.hub_addr == '0);
    assign hreq_valid   = req_valid_i && !busy_q && !to_tt;
    assign tt_req_valid = req_valid_i && !busy_q && to_tt;
    assign req_ready_o  = !busy_q && (to_tt ? tt_req_ready : hreq_ready);
    assign rsp_valid_o  = busy_q && (tt_q ? tt_rsp_valid : hrsp_valid);
    assign rsp_o        = tt_q ? tt_rsp : hrsp;
    assign tt_rsp_ready = busy_q && tt_q && rsp_ready_i;
    assign buf_raddr_o  = tt_q ? tt_raddr : hbuf_raddr;
    assign buf_we_o     = tt_q ? tt_we : hbuf_we;
    assign buf_waddr_o  = tt_q ? tt_waddr : hbuf_waddr;
    assign buf_wdata_o  = tt_q ? tt_wdata : hbuf_wdata;

    always_comb begin
      busy_d = busy_q;
      tt_d   = tt_q;
      if (req_valid_i && req_ready_o) begin
        busy_d = 1'b1;
        tt_d   = to_tt;
      end else if (rsp_valid_o && rsp_ready_i) begin
        busy_d = 1'b0;
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        busy_q <= 1'b0;
        tt_q   <= 1'b0;
      end else begin
        busy_q <= busy_d;
        tt_q   <= tt_d;
      end
    end

    always_comb begin
      htime_left = '0;
      for (int unsigned p = 0; p < NumPorts; p++) begin
        if (high[p]) begin
          htime_left = time_left[p];
        end
      end
    end

    usb_ehci_xact #(
      .HighTimeout (11'd110 + CdcCycles),
      .HighOverhead(19'd300 + 19'(4 * CdcCycles))
    ) u_high_xact (
      .clk_i,
      .rst_ni,
      .req_valid_i  (hreq_valid),
      .req_ready_o  (hreq_ready),
      .req_i,
      .rsp_valid_o  (hrsp_valid),
      .rsp_ready_i  (busy_q && !tt_q && rsp_ready_i),
      .rsp_o        (hrsp),
      .stream_i     (1'b0),
      .stream_open_i(1'b0),
      .stream_len_i ('0),
      .enabled_i    (|high),
      .speed_i      (SpeedHigh),
      .time_left_i  (htime_left),
      .uframe_i     (frindex_o[2:0]),
      .low_on_full_o(),
      .tx_valid_o   (htx_valid),
      .tx_data_o    (htx_data),
      .tx_last_o    (htx_last),
      .tx_ack_i     (htx_ack),
      .tx_done_i    (htx_done),
      .tx_abort_i   (htx_abort),
      .rx_active_i  (hrx_active),
      .rx_valid_i   (hrx_valid),
      .rx_data_i    (hrx_data),
      .rx_end_i     (hrx_end),
      .rx_err_i     (hrx_err),
      .rx_busy_i    (hrx_busy),
      .buf_raddr_o  (hbuf_raddr),
      .buf_rdata_i,
      .buf_we_o     (hbuf_we),
      .buf_waddr_o  (hbuf_waddr),
      .buf_wdata_o  (hbuf_wdata)
    );

    usb_ehci_fanout #(
      .NumPorts(NumPorts)
    ) u_fanout (
      .clk_i,
      .rst_ni,
      .tx_valid_i      (htx_valid),
      .tx_data_i       (htx_data),
      .tx_last_i       (htx_last),
      .tx_ack_o        (htx_ack),
      .tx_done_o       (htx_done),
      .tx_abort_o      (htx_abort),
      .rx_active_o     (hrx_active),
      .rx_valid_o      (hrx_valid),
      .rx_data_o       (hrx_data),
      .rx_end_o        (hrx_end),
      .rx_err_o        (hrx_err),
      .rx_busy_o       (hrx_busy),
      .live_i          (high),
      .port_valid_o    (fan_valid),
      .port_data_o     (fan_data),
      .port_last_o     (fan_last),
      .port_ready_i    (tx_ready),
      .port_hold_o     (fan_hold),
      .port_ack_i      (tx_ack & high),
      .port_done_i     (tx_done & high),
      .port_abort_i    (tx_abort & high),
      .port_rx_active_i(rx_active),
      .port_rx_valid_i (rx_valid),
      .port_rx_data_i  (rx_data),
      .port_rx_end_i   (rx_end),
      .port_rx_err_i   (rx_err),
      .port_rx_busy_i  (rx_busy)
    );

    // A port at high speed belongs to that engine, and any other to the translator's.
    always_comb begin
      for (int unsigned p = 0; p < NumPorts; p++) begin
        tx_valid[p]    = fan_valid[p];
        tx_data[p]     = fan_data[p];
        tx_last[p]     = fan_last[p];
        tx_hold[p]     = fan_hold;
        low_on_full[p] = 1'b0;
        xact_idle[p]   = hreq_ready;
        if (speed[p] != SpeedHigh) begin
          tx_valid[p]    = xtx_valid && (xport == PortWidth'(p));
          tx_data[p]     = xtx_data;
          tx_last[p]     = xtx_last;
          tx_hold[p]     = 1'b0;
          low_on_full[p] = xlow_on_full && (xport == PortWidth'(p));
          xact_idle[p]   = xreq_ready || (xport != PortWidth'(p));
        end
      end
    end
    assign xtx_ack   = tx_ack[xport];
    assign xtx_done  = tx_done[xport];
    assign xtx_abort = tx_abort[xport];
  end

  `ASSERT_INIT(NumPortsValid_A, NumPorts >= 1 && NumPorts <= 2)

endmodule
