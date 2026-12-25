// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// PORTSC of one port (EHCI 1.0 section 2.3.9), on the bus clock: what software writes becomes
// levels and pulses for usb_ehci_port_ctrl, and the port's state and its changes become the bits
// that software reads.
//
// Overcurrent turns the port's power off, as EHCI section 4.2.5 allows, and it stays off until
// software writes PP again. While the power is off every bit but OCA and OCC reads 0.
//
// Still to come, and 0 until then: SUSPEND and FPR, the test modes (PTC), and the wake enables. PO
// is 0 without a companion.

module usb_ehci_portsc
  import usb_ehci_pkg::*;
  import usb_ehci_reg_pkg::*;
#(
  parameter bit RootPortTt = 1'b1  // without it PSPD reads 0
) (
  input  logic                         clk_i,
  input  logic                         rst_ni,

  input  logic                         hc_reset_i,     // USBCMD.HCRESET
  input  usb_ehci_reg2hw_portsc_mreg_t reg2hw_i,
  output usb_ehci_hw2reg_portsc_mreg_t hw2reg_o,
  output logic                         port_change_o,  // pulse for USBSTS.PCD

  // The port
  input  logic                         overcurrent_i,
  output port_ctrl_t                   port_ctrl_o,
  output logic                         port_disable_o,  // pulse
  input  port_state_t                  port_state_i,
  input  logic                         conn_change_i,   // pulses, with the new port_state_i
  input  logic                         enable_change_i
);

  logic power_q, power_d;
  logic reset_q, reset_d;
  logic csc_q, csc_d;
  logic pedc_q, pedc_d;
  logic occ_q, occ_d;
  logic connected, connected_q;
  logic overcurrent_q;

  // One write enable will do, since the register block refuses a write of only some of the bytes.
  logic we;
  assign we = reg2hw_i.pp.qe;

  assign connected = power_q && port_state_i.connected;

  always_comb begin
    power_d = power_q;
    reset_d = reset_q;
    csc_d   = csc_q;
    pedc_d  = pedc_q;
    occ_d   = occ_q;
    if (we) begin
      power_d = reg2hw_i.pp.q;
      reset_d = reg2hw_i.pr.q;
      csc_d   = csc_q && !reg2hw_i.csc.q;
      pedc_d  = pedc_q && !reg2hw_i.pedc.q;
      occ_d   = occ_q && !reg2hw_i.occ.q;
    end
    // A change in the cycle of the write is kept. A connection that ended and began again since the
    // last crossing shows only in the pulse, and one that a lost PHY ended only in the level.
    if (connected != connected_q || conn_change_i) begin
      csc_d = 1'b1;
    end
    if (enable_change_i) begin
      pedc_d = 1'b1;
    end
    if (overcurrent_i != overcurrent_q) begin
      occ_d = 1'b1;
    end
    if (overcurrent_i) begin
      power_d = 1'b0;
    end
    if (!power_d) begin
      reset_d = 1'b0;
      csc_d   = 1'b0;
      pedc_d  = 1'b0;
    end
    if (hc_reset_i) begin
      power_d = 1'b0;
      reset_d = 1'b0;
      csc_d   = 1'b0;
      pedc_d  = 1'b0;
      occ_d   = 1'b0;
    end
  end

  assign port_change_o     = (csc_d && !csc_q) || (pedc_d && !pedc_q) || (occ_d && !occ_q);
  assign port_ctrl_o.power = power_q;
  assign port_ctrl_o.reset = reset_q;
  assign port_disable_o    = we && !reg2hw_i.ped.q;

  always_comb begin
    hw2reg_o       = '0;
    hw2reg_o.oca.d = overcurrent_i;
    hw2reg_o.occ.d = occ_q;
    hw2reg_o.pp.d  = power_q;
    if (power_q) begin
      hw2reg_o.ccs.d = port_state_i.connected;
      hw2reg_o.csc.d = csc_q;
      hw2reg_o.pedc.d = pedc_q;
      // The port may not have seen the reset yet.
      hw2reg_o.ped.d  = port_state_i.enabled && !reset_q;
      hw2reg_o.pr.d   = reset_q || port_state_i.reset_busy;
      hw2reg_o.ls.d   = port_state_i.line_status;
      hw2reg_o.pspd.d = RootPortTt ? port_state_i.speed : SpeedFull;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      power_q       <= 1'b0;
      reset_q       <= 1'b0;
      csc_q         <= 1'b0;
      pedc_q        <= 1'b0;
      occ_q         <= 1'b0;
      connected_q   <= 1'b0;
      overcurrent_q <= 1'b0;
    end else begin
      power_q       <= power_d;
      reset_q       <= reset_d;
      csc_q         <= csc_d;
      pedc_q        <= pedc_d;
      occ_q         <= occ_d;
      connected_q   <= connected;
      overcurrent_q <= overcurrent_i;
    end
  end

  // Bits that do nothing here
  logic unused_reg2hw;
  assign unused_reg2hw = ^reg2hw_i;

endmodule
