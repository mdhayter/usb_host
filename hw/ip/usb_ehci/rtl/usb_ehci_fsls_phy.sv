// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// A PHY for full and low speed, for a root port on two ordinary pins: the counterpart of
// usb_ehci_ulpi where a board has a USB connector but no PHY chip. For the chip level, next to the
// pads. It runs on a 60 MHz clock from the chip, which is then also the port's clk_usb_i or
// clk_usb1_i.
//
// The pads are 3.3 V, with pull-downs on D+ and D-: USB asks for 15 kohm on the board, and on a
// short connection the pads' own may do. Their drive strength and a series resistor should give
// about the 28 to 44 ohm of USB 2.0 section 7.1.1.1.
//
// No high speed: where the controller selects the high-speed transceiver, the line is SE0. That is
// the bus reset. LineState is SE0 then too, whatever the device does, so the controller never sees
// a high-speed device's chirp and leaves it at full speed. The high-speed test modes give SE0 as
// well, and the bytes sent at high speed are taken and lost.
//
// Not measured here: VBUS counts as valid while the controller has it on, and HostDisconnect,
// which is only for high speed, stays low. There are no PHY registers: they read as 0, and writes
// are ignored. The clock goes on in suspend.
//
// The serial mode, for a companion, connects its signals to the pads with a register each way (and
// a synchronizer at the input).

`include "prim_assert.sv"

module usb_ehci_fsls_phy
  import usb_ehci_pkg::*;
(
  input  logic         clk_i,   // 60 MHz, within 0.05% for the host's bit rate
  input  logic         rst_ni,

  input  utmi_req_t    utmi_req_i,
  output utmi_rsp_t    utmi_rsp_o,

  input  phy_reg_req_t phy_reg_req_i,
  output phy_reg_rsp_t phy_reg_rsp_o,

  // Pads. The bidirectional buffers are outside.
  output logic         usb_tx_oe_o,
  output logic         usb_tx_dp_o,
  output logic         usb_tx_dn_o,
  input  logic         usb_rx_dp_i,
  input  logic         usb_rx_dn_i
);

  logic drive_se0, stop;
  assign drive_se0 = utmi_req_i.drv_vbus && !utmi_req_i.serial_en &&
                     (utmi_req_i.xcvr_select == XcvrHigh);
  assign stop      = !utmi_req_i.drv_vbus || utmi_req_i.serial_en || drive_se0 ||
                     (utmi_req_i.op_mode == OpModeNonDriving);

  //////////////
  // Transmit //
  //////////////

  logic tx_ready, tx_busy, tx_oe, tx_dp, tx_dn;

  usb_ehci_fsls_tx u_tx (
    .clk_i,
    .rst_ni,
    .stop_i       (stop),
    .xcvr_select_i(utmi_req_i.xcvr_select),
    .op_mode_i    (utmi_req_i.op_mode),
    .tx_valid_i   (utmi_req_i.tx_valid),
    .tx_data_i    (utmi_req_i.tx_data),
    .tx_ready_o   (tx_ready),
    .busy_o       (tx_busy),
    .oe_o         (tx_oe),
    .dp_o         (tx_dp),
    .dn_o         (tx_dn)
  );

  // Registers for the pads
  logic oe_q, oe_d, dp_q, dp_d, dn_q, dn_d;

  always_comb begin
    oe_d = tx_oe && !stop;
    dp_d = tx_dp;
    dn_d = tx_dn;
    if (utmi_req_i.serial_en) begin
      oe_d = utmi_req_i.serial_tx_oe;
      dp_d = utmi_req_i.serial_tx_d && !utmi_req_i.serial_tx_se0;
      dn_d = !utmi_req_i.serial_tx_d && !utmi_req_i.serial_tx_se0;
    end else if (drive_se0) begin
      oe_d = 1'b1;
      dp_d = 1'b0;
      dn_d = 1'b0;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      oe_q <= 1'b0;
      dp_q <= 1'b0;
      dn_q <= 1'b0;
    end else begin
      oe_q <= oe_d;
      dp_q <= dp_d;
      dn_q <= dn_d;
    end
  end

  assign usb_tx_oe_o = oe_q;
  assign usb_tx_dp_o = dp_q;
  assign usb_tx_dn_o = dn_q;

  /////////////
  // Receive //
  /////////////

  logic       rx_dp, rx_dn;
  logic [1:0] line_state;
  logic [7:0] rx_data;
  logic       rx_valid, rx_active, rx_error;

  prim_flop_2sync #(
    .Width(2)
  ) u_sync (
    .clk_i,
    .rst_ni,
    .d_i   ({usb_rx_dn_i, usb_rx_dp_i}),
    .q_o   ({rx_dn, rx_dp})
  );

  usb_ehci_fsls_rx u_rx (
    .clk_i,
    .rst_ni,
    .xcvr_select_i(utmi_req_i.xcvr_select),
    .mute_i       (stop || tx_busy),
    .dp_i         (rx_dp),
    .dn_i         (rx_dn),
    .line_state_o (line_state),
    .rx_data_o    (rx_data),
    .rx_valid_o   (rx_valid),
    .rx_active_o  (rx_active),
    .rx_error_o   (rx_error)
  );

  always_comb begin
    utmi_rsp_o              = '0;
    utmi_rsp_o.tx_ready     = tx_ready;
    utmi_rsp_o.rx_data      = rx_data;
    utmi_rsp_o.rx_valid     = rx_valid;
    utmi_rsp_o.rx_active    = rx_active;
    utmi_rsp_o.rx_error     = rx_error;
    utmi_rsp_o.line_state   = drive_se0 ? LineStateSe0 : line_state;
    utmi_rsp_o.vbus_valid   = utmi_req_i.drv_vbus;
    utmi_rsp_o.serial_rx_dp = rx_dp;
    utmi_rsp_o.serial_rx_dm = rx_dn;
    utmi_rsp_o.serial_rx_d  = rx_dp;
  end

  // PHY registers: an answer, so that software doesn't wait for its timeout
  logic reg_done_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      reg_done_q <= 1'b0;
    end else begin
      reg_done_q <= phy_reg_req_i.valid;
    end
  end
  assign phy_reg_rsp_o = '{done: reg_done_q, rdata: 8'h00};

  // The pull-downs are always there, the reset comes on rst_ni, and term_select has the value for
  // xcvr_select.
  logic unused_req;
  assign unused_req = ^{utmi_req_i.term_select, utmi_req_i.dp_pulldown, utmi_req_i.dm_pulldown,
                        utmi_req_i.suspend_n, utmi_req_i.phy_reset, phy_reg_req_i.we,
                        phy_reg_req_i.addr, phy_reg_req_i.wdata};

  // This OpMode is not supported: the packets would have a SYNC and an end.
  `ASSERT(OpModeSupported_A, utmi_req_i.tx_valid |-> utmi_req_i.op_mode != OpModeNoSyncEop)
  `ASSERT_KNOWN(OeKnown_A, usb_tx_oe_o)

endmodule
