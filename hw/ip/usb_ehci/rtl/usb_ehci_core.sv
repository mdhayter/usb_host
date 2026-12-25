// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// The controller without its connection to memory: the tops around it, one for each kind of bus,
// add that.
//
// So far it has the registers. Behind PORTSC, FRINDEX and the PHY registers there is nothing yet,
// the ports are off, and nothing asks for DMA.

`include "prim_assert.sv"

module usb_ehci_core
  import usb_ehci_pkg::*;
  import usb_ehci_reg_pkg::*;
#(
  parameter int unsigned NumPorts   = 1,
  parameter int unsigned NumSlots   = 4,
  parameter int unsigned IsoLead    = 1,
  parameter bit          RootPortTt = 1'b1,
  parameter logic [NumAlerts-1:0] AlertAsyncOn = {NumAlerts{1'b1}},
  // Number of cycles a differential skew is tolerated on the alert signal
  parameter int unsigned AlertSkewCycles = 1
) (
  input  logic                                      clk_i,
  input  logic                                      rst_ni,
  input  logic                                      clk_usb_i,  // may stop
  input  logic                                      rst_usb_ni,

  // Registers
  input  tlul_pkg::tl_h2d_t                         tl_d_i,
  output tlul_pkg::tl_d2h_t                         tl_d_o,

  // Bursts to the DMA back-end (see usb_ehci_dma_tlul)
  output logic                                      dma_req_valid_o,
  input  logic                                      dma_req_ready_i,
  output dma_req_t                                  dma_req_o,
  output logic                                      dma_wvalid_o,
  input  logic                                      dma_wready_i,
  output logic [31:0]                               dma_wdata_o,
  output logic [3:0]                                dma_wstrb_o,
  input  logic                                      dma_rsp_valid_i,
  input  dma_rsp_t                                  dma_rsp_i,
  input  logic                                      dma_idle_i,
  input  logic                                      dma_err_i,
  input  logic [31:0]                               dma_err_addr_i,
  input  logic                                      dma_intg_err_i,

  // Alerts and interrupts
  input  prim_alert_pkg::alert_rx_t [NumAlerts-1:0] alert_rx_i,
  output prim_alert_pkg::alert_tx_t [NumAlerts-1:0] alert_tx_o,
  output logic                                      intr_ehci_o,
  output logic                                      intr_phy_lost_o,

  // Ports
  output utmi_req_t [NumPorts-1:0]                  utmi_req_o,
  input  utmi_rsp_t [NumPorts-1:0]                  utmi_rsp_i,
  input  logic [NumPorts-1:0]                       usb_overcurrent_i
);

  `ASSERT_INIT(NumPortsValid_A, NumPorts == 1)
  `ASSERT_INIT(NumSlotsValid_A, NumSlots >= 2 && NumSlots <= 8)
  `ASSERT_INIT(IsoLeadValid_A, IsoLead >= 1 && IsoLead <= 7)

  ///////////////
  // Registers //
  ///////////////

  usb_ehci_reg2hw_t reg2hw;
  usb_ehci_hw2reg_t hw2reg;
  logic             reg_intg_err;

  usb_ehci_reg_top u_reg (
    .clk_i,
    .rst_ni,
    .tl_i      (tl_d_i),
    .tl_o      (tl_d_o),
    .reg2hw,
    .hw2reg,
    .intg_err_o(reg_intg_err)
  );

  logic hc_reset, run, periodic_en, async_en, doorbell;
  logic ehci_irq;

  usb_ehci_regs #(
    .RootPortTt(RootPortTt)
  ) u_regs (
    .clk_i,
    .rst_ni,
    .reg2hw_i          (reg2hw),
    .dma_err_addr_o    (hw2reg.dma_err_addr),
    .usbcmd_o          (hw2reg.usbcmd),
    .usbsts_o          (hw2reg.usbsts),
    .usbintr_o         (hw2reg.usbintr),
    .periodiclistbase_o(hw2reg.periodiclistbase),
    .asynclistaddr_o   (hw2reg.asynclistaddr),
    .configflag_o      (hw2reg.configflag),
    .usbmode_o         (hw2reg.usbmode),
    .hc_reset_o        (hc_reset),
    .hc_reset_done_i   (hc_reset),
    .run_o             (run),
    .periodic_en_o     (periodic_en),
    .async_en_o        (async_en),
    .doorbell_o        (doorbell),
    .halted_i          (!run),
    .periodic_active_i (1'b0),
    .async_active_i    (1'b0),
    .reclamation_i     (1'b0),
    .async_addr_we_i   (1'b0),
    .async_addr_i      ('0),
    .uframe_i          (1'b0),
    .usbint_i          (1'b0),
    .usberrint_i       (1'b0),
    .port_change_i     (1'b0),
    .rollover_i        (1'b0),
    .async_advance_i   (1'b0),
    .dma_err_i,
    .dma_err_addr_i,
    .intr_o            (ehci_irq)
  );

  logic unused_cmd;
  assign unused_cmd = ^{periodic_en, async_en, doorbell};

  // Capability registers
  always_comb begin
    hw2reg.hcsparams           = '0;
    hw2reg.hcsparams.n_ports.d = 4'(NumPorts);
    hw2reg.hcsparams.ppc.d     = 1'b1;
    hw2reg.hccparams           = '0;
    hw2reg.hccparams.ist.d     = 4'(IsoLead);
  end

  // A value to read back until the frame timer is there
  logic [13:0] frindex_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      frindex_q <= '0;
    end else if (hc_reset) begin
      frindex_q <= '0;
    end else if (reg2hw.frindex.qe && !run) begin
      frindex_q <= reg2hw.frindex.q;
    end
  end

  assign hw2reg.frindex.d  = frindex_q;
  assign hw2reg.portsc     = '0;
  assign hw2reg.phy_acc    = '0;
  assign hw2reg.phy_status = '0;

  /////////
  // DMA //
  /////////

  assign dma_req_valid_o = 1'b0;
  assign dma_req_o       = '0;
  assign dma_wvalid_o    = 1'b0;
  assign dma_wdata_o     = '0;
  assign dma_wstrb_o     = '0;

  logic unused_dma;
  assign unused_dma = ^{dma_req_ready_i, dma_wready_i, dma_rsp_valid_i, dma_rsp_i, dma_idle_i};

  ////////////
  // Status //
  ////////////

  // Rises only when clk_usb_i runs, and falls at once with rst_usb_ni.
  logic usb_active_usb, usb_active;

  prim_flop_2sync #(
    .Width(1)
  ) u_usb_active_usb (
    .clk_i (clk_usb_i),
    .rst_ni(rst_usb_ni),
    .d_i   (1'b1),
    .q_o   (usb_active_usb)
  );

  logic [NumPorts-1:0] overcurrent;
  prim_flop_2sync #(
    .Width(1 + NumPorts)
  ) u_status_sync (
    .clk_i,
    .rst_ni,
    .d_i   ({usb_active_usb, usb_overcurrent_i}),
    .q_o   ({usb_active, overcurrent})
  );

  always_comb begin
    hw2reg.status               = '0;
    hw2reg.status.usb_active.d  = usb_active;
    hw2reg.status.overcurrent.d = MaxPorts'(overcurrent);
  end

  always_comb begin
    hw2reg.build_config                = '0;
    hw2reg.build_config.num_ports.d    = 4'(NumPorts);
    hw2reg.build_config.root_port_tt.d = RootPortTt;
    hw2reg.build_config.num_slots.d    = 4'(NumSlots);
  end

  ///////////
  // Ports //
  ///////////

  for (genvar i = 0; i < NumPorts; i++) begin : gen_port_off
    always_comb begin
      utmi_req_o[i]             = '0;
      utmi_req_o[i].xcvr_select = XcvrFull;
      utmi_req_o[i].term_select = 1'b1;
      utmi_req_o[i].dp_pulldown = 1'b1;
      utmi_req_o[i].dm_pulldown = 1'b1;
      utmi_req_o[i].suspend_n   = 1'b1;
      utmi_req_o[i].phy_reset   = reg2hw.phy_ctrl.q[i];
    end
  end

  logic unused_utmi_rsp;
  assign unused_utmi_rsp = ^utmi_rsp_i;

  ////////////////
  // Interrupts //
  ////////////////

  prim_intr_hw #(
    .Width(1),
    .IntrT("Status")
  ) u_intr_ehci (
    .clk_i,
    .rst_ni,
    .event_intr_i          (ehci_irq),
    .reg2hw_intr_enable_q_i(reg2hw.intr_enable.ehci.q),
    .reg2hw_intr_test_q_i  (reg2hw.intr_test.ehci.q),
    .reg2hw_intr_test_qe_i (reg2hw.intr_test.ehci.qe),
    .reg2hw_intr_state_q_i (reg2hw.intr_state.ehci.q),
    .hw2reg_intr_state_de_o(hw2reg.intr_state.ehci.de),
    .hw2reg_intr_state_d_o (hw2reg.intr_state.ehci.d),
    .intr_o                (intr_ehci_o)
  );

  prim_intr_hw #(
    .Width(1),
    .IntrT("Status")
  ) u_intr_phy_lost (
    .clk_i,
    .rst_ni,
    .event_intr_i          (|reg2hw.phy_status.lost.q),
    .reg2hw_intr_enable_q_i(reg2hw.intr_enable.phy_lost.q),
    .reg2hw_intr_test_q_i  (reg2hw.intr_test.phy_lost.q),
    .reg2hw_intr_test_qe_i (reg2hw.intr_test.phy_lost.qe),
    .reg2hw_intr_state_q_i (reg2hw.intr_state.phy_lost.q),
    .hw2reg_intr_state_de_o(hw2reg.intr_state.phy_lost.de),
    .hw2reg_intr_state_d_o (hw2reg.intr_state.phy_lost.d),
    .intr_o                (intr_phy_lost_o)
  );

  ////////////
  // Alerts //
  ////////////

  logic [NumAlerts-1:0] alert_test, alerts;
  assign alert_test = {reg2hw.alert_test.q & reg2hw.alert_test.qe};
  assign alerts     = {reg_intg_err | dma_intg_err_i};

  for (genvar i = 0; i < NumAlerts; i++) begin : gen_alert_tx
    prim_alert_sender #(
      .AsyncOn   (AlertAsyncOn[i]),
      .SkewCycles(AlertSkewCycles),
      .IsFatal   (1'b1)
    ) u_prim_alert_sender (
      .clk_i,
      .rst_ni,
      .alert_test_i (alert_test[i]),
      .alert_req_i  (alerts[i]),
      .alert_ack_o  (),
      .alert_state_o(),
      .alert_rx_i   (alert_rx_i[i]),
      .alert_tx_o   (alert_tx_o[i])
    );
  end

  // The register file's write-enable check raises the fatal alert.
  `ASSERT_PRIM_REG_WE_ONEHOT_ERROR_TRIGGER_ALERT(RegWeOnehotCheck_A, u_reg, alert_tx_o[0])

endmodule
