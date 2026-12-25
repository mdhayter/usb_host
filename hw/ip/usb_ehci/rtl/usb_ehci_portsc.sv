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
// SUSPEND and FPR read as the port reports them, as it can take some time until it is suspended, or
// a resume has ended. Until then software can't begin the next one.
//
// The wake enables are only stored. They choose the events that a system in a low-power state is
// woken for (EHCI table 4-4), and in the running state each of them is a port change anyway.
//
// PO is 0 without a companion.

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
  logic suspend_q, suspend_d;
  logic resume_q, resume_d;
  logic resume_end_q, resume_end_d;  // software has ended the resume
  logic [2:0] wake_en_q, wake_en_d;  // WKOC_E, WKDSCNNT_E, WKCNNT_E: written again with PP
  logic [3:0] ptc_q, ptc_d;          // written again with PP too
  logic fpr, wake;
  logic connected, connected_q;
  logic overcurrent_q;

  // One write enable will do, since the register block refuses a write of only some of the bytes.
  logic we;
  assign we = reg2hw_i.pp.qe;

  assign connected = power_q && port_state_i.connected;

  assign fpr  = resume_q || port_state_i.resuming;
  assign wake = port_state_i.wake && !resume_q;

  always_comb begin
    suspend_d    = suspend_q;
    resume_d     = resume_q;
    resume_end_d = resume_end_q;
    wake_en_d    = wake_en_q;
    ptc_d        = ptc_q;
    if (we) begin
      ptc_d     = reg2hw_i.ptc.q;
      wake_en_d = {reg2hw_i.wkoc_e.q, reg2hw_i.wkdscnnt_e.q, reg2hw_i.wkcnnt_e.q};
      if (!port_state_i.suspended) begin
        suspend_d = suspend_q || reg2hw_i.suspend.q;
      end else if (!fpr) begin
        resume_d = reg2hw_i.fpr.q;
      end else if (resume_q && !reg2hw_i.fpr.q) begin
        resume_end_d = 1'b1;
      end
    end
    if (wake) begin
      resume_d = 1'b1;
    end
    // The port must have seen the resume before its end.
    if (resume_end_q && port_state_i.resuming) begin
      suspend_d    = 1'b0;
      resume_d     = 1'b0;
      resume_end_d = 1'b0;
    end
    if (!port_state_i.enabled || reset_d || !power_d) begin
      suspend_d    = 1'b0;
      resume_d     = 1'b0;
      resume_end_d = 1'b0;
    end
  end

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

  assign port_change_o = (csc_d && !csc_q) || (pedc_d && !pedc_q) || (occ_d && !occ_q) ||
                         (wake && resume_d);

  // The other values are reserved, and do nothing.
  port_test_e test;
  assign test = (ptc_q <= 4'(TestForceEnable)) ? port_test_e'(ptc_q[2:0]) : TestNone;

  assign port_ctrl_o = '{power:   power_q,
                         reset:   reset_q,
                         suspend: suspend_q,
                         resume:  resume_q,
                         test:    test};
  assign port_disable_o = we && !reg2hw_i.ped.q;

  always_comb begin
    hw2reg_o       = '0;
    hw2reg_o.oca.d = overcurrent_i;
    hw2reg_o.occ.d = occ_q;
    hw2reg_o.pp.d  = power_q;
    if (power_q) begin
      hw2reg_o.ccs.d        = port_state_i.connected;
      hw2reg_o.csc.d        = csc_q;
      hw2reg_o.pedc.d       = pedc_q;
      // The port may not have seen the reset yet.
      hw2reg_o.ped.d        = port_state_i.enabled && !reset_q;
      hw2reg_o.suspend.d    = port_state_i.suspended && !reset_q;
      hw2reg_o.fpr.d        = fpr && !reset_q;
      hw2reg_o.ptc.d        = ptc_q;
      hw2reg_o.wkoc_e.d     = wake_en_q[2];
      hw2reg_o.wkdscnnt_e.d = wake_en_q[1];
      hw2reg_o.wkcnnt_e.d   = wake_en_q[0];
      hw2reg_o.pr.d         = reset_q || port_state_i.reset_busy;
      hw2reg_o.ls.d         = port_state_i.line_status;
      hw2reg_o.pspd.d       = RootPortTt ? port_state_i.speed : SpeedFull;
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
      suspend_q     <= 1'b0;
      resume_q      <= 1'b0;
      resume_end_q  <= 1'b0;
      wake_en_q     <= '0;
      ptc_q         <= '0;
    end else begin
      power_q       <= power_d;
      reset_q       <= reset_d;
      csc_q         <= csc_d;
      pedc_q        <= pedc_d;
      occ_q         <= occ_d;
      connected_q   <= connected;
      overcurrent_q <= overcurrent_i;
      suspend_q     <= suspend_d;
      resume_q      <= resume_d;
      resume_end_q  <= resume_end_d;
      wake_en_q     <= wake_en_d;
      ptc_q         <= ptc_d;
    end
  end

  // Bits that do nothing here
  logic unused_reg2hw;
  assign unused_reg2hw = ^reg2hw_i;

endmodule
