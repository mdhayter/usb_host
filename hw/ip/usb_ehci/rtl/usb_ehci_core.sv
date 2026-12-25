// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// The controller without its connection to memory: the tops around it, one for each kind of bus,
// add that.

`include "prim_assert.sv"

module usb_ehci_core
  import usb_ehci_pkg::*;
  import usb_ehci_reg_pkg::*;
#(
  parameter int unsigned NumPorts         = 1,
  parameter int unsigned NumSlots         = 4,
  parameter int unsigned IsoLead          = 1,
  parameter int unsigned AsyncSleepCycles = 500,   // 10 us at 50 MHz
  parameter bit          RootPortTt       = 1'b1,
  parameter logic [NumAlerts-1:0] AlertAsyncOn = {NumAlerts{1'b1}},
  // Number of cycles a differential skew is tolerated on the alert signal
  parameter int unsigned AlertSkewCycles  = 1
) (
  input  logic                                      clk_i,
  input  logic                                      rst_ni,
  input  logic                                      clk_usb_i,  // may stop
  input  logic                                      rst_usb_ni,
  input  logic                                      clk_usb1_i,  // the second port's PHY
  input  logic                                      rst_usb1_ni,
  // Scan
  input  logic                                      scan_rst_ni,
  input  prim_mubi_pkg::mubi4_t                     scanmode_i,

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
  output logic [NumPorts-1:0]                       utmi_rst_n_o,  // for the PHY adapter
  output phy_reg_req_t [NumPorts-1:0]               phy_reg_req_o,
  input  phy_reg_rsp_t [NumPorts-1:0]               phy_reg_rsp_i,
  input  logic [NumPorts-1:0]                       usb_overcurrent_i
);

  `ASSERT_INIT(NumPortsValid_A, NumPorts >= 1 && NumPorts <= 2)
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

  logic hc_reset, hc_reset_done, run, periodic_en, async_en, doorbell;
  logic halted, uframe, rollover, tt_result;
  logic periodic_active, async_active, async_addr_we, async_advance, reclamation;
  logic usbint, usberrint, port_change;
  logic [31:5] async_addr;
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
    .hc_reset_done_i   (hc_reset_done),
    .run_o             (run),
    .periodic_en_o     (periodic_en),
    .async_en_o        (async_en),
    .doorbell_o        (doorbell),
    .halted_i          (halted && !periodic_active && !async_active),
    .periodic_active_i (periodic_active),
    .async_active_i    (async_active),
    .reclamation_i     (reclamation),
    .async_addr_we_i   (async_addr_we),
    .async_addr_i      (async_addr),
    .uframe_i          (uframe),
    .usbint_i          (usbint),
    .usberrint_i       (usberrint),
    .port_change_i     (port_change),
    .rollover_i        (rollover),
    .async_advance_i   (async_advance),
    .dma_err_i,
    .dma_err_addr_i,
    .intr_o            (ehci_irq)
  );

  // Capability registers
  always_comb begin
    hw2reg.hcsparams           = '0;
    hw2reg.hcsparams.n_ports.d = 4'(NumPorts);
    hw2reg.hcsparams.ppc.d     = 1'b1;
    hw2reg.hccparams           = '0;
    hw2reg.hccparams.ist.d     = 4'(IsoLead);
  end

  ////////////
  // Resets //
  ////////////

  // The clock and reset of each port's PHY. In low power mode, which is still to come, the clock
  // may stop. The first port's clock is that of the whole USB side.
  logic [NumPorts-1:0] clk_phy, rst_phy_n;
  logic [NumPorts-1:0] phy_running, phy_lost, phy_rst_n, rst_phy_usb_n;
  logic [NumPorts-1:0] phy_active;  // the logic on the PHY's clock has left its reset

  assign clk_phy[0]   = clk_usb_i;
  assign rst_phy_n[0] = rst_usb_ni;

  for (genvar p = 0; p < NumPorts; p++) begin : gen_phy_mon
    usb_ehci_phy_mon u_phy_mon (
      .clk_i,
      .rst_ni,
      .clk_usb_i    (clk_phy[p]),
      .rst_usb_ni   (rst_phy_n[p]),
      .scan_rst_ni,
      .scanmode_i,
      .phy_reset_i  (reg2hw.phy_ctrl.q[p]),
      .clk_running_o(phy_running[p]),
      .lost_o       (phy_lost[p]),
      .low_power_i  (1'b0),
      .rst_usb_no   (rst_phy_usb_n[p]),
      .phy_rst_no   (phy_rst_n[p])
    );
  end

  assign utmi_rst_n_o = rst_phy_usb_n;

  logic rst_bus_n, rst_usb_n, usb_active, dma_stop;

  // The clock counts as running only when the logic on it has left its reset, so that software that
  // has seen it can use PHY_ACC.
  always_comb begin
    hw2reg.phy_status                = '0;
    hw2reg.phy_status.clk_running.d  = MaxPorts'(phy_running & phy_active);
    hw2reg.phy_status.clk_running.de = 1'b1;
    hw2reg.phy_status.lost.d         = reg2hw.phy_status.lost.q | MaxPorts'(phy_lost);
    hw2reg.phy_status.lost.de        = (phy_lost != '0);
  end

  usb_ehci_reset u_reset (
    .clk_i,
    .rst_ni,
    .clk_usb_i,
    .rst_usb_ni     (rst_phy_usb_n[0]),
    .scan_rst_ni,
    .scanmode_i,
    .hc_reset_i     (hc_reset),
    .hc_reset_done_o(hc_reset_done),
    .usb_active_o   (usb_active),
    .dma_stop_o     (dma_stop),
    .dma_idle_i,
    .rst_bus_no     (rst_bus_n),
    .rst_usb_no     (rst_usb_n)
  );

  assign phy_active[0] = usb_active;

  ////////////////////////////////
  // Packet buffer and USB side //
  ////////////////////////////////

  usb_ehci_hw2reg_portsc_mreg_t [NumPorts-1:0] portsc;
  port_ctrl_t                   [NumPorts-1:0] port_ctrl;
  port_state_t                  [NumPorts-1:0] port_state;
  logic [NumPorts-1:0] port_disable, conn_change, enable_change, port_changes, overcurrent;

  for (genvar p = 0; p < NumPorts; p++) begin : gen_portsc
    usb_ehci_portsc #(
      .RootPortTt(RootPortTt)
    ) u_portsc (
      .clk_i,
      .rst_ni,
      .hc_reset_i     (hc_reset),
      .reg2hw_i       (reg2hw.portsc[p]),
      .hw2reg_o       (portsc[p]),
      .port_change_o  (port_changes[p]),
      .overcurrent_i  (overcurrent[p]),
      .port_ctrl_o    (port_ctrl[p]),
      .port_disable_o (port_disable[p]),
      .port_state_i   (port_state[p]),
      .conn_change_i  (conn_change[p]),
      .enable_change_i(enable_change[p])
    );
  end
  assign port_change = (port_changes != '0);

  // The translator has work only from ports that are not at high speed.
  logic any_slow;
  always_comb begin
    hw2reg.portsc = '0;
    any_slow      = 1'b0;
    for (int unsigned p = 0; p < NumPorts; p++) begin
      hw2reg.portsc[p] = portsc[p];
      any_slow         = any_slow || (port_state[p].speed != SpeedHigh);
    end
  end

  logic        xreq_valid, xreq_ready, xrsp_valid, xrsp_ready;
  xact_req_t   xreq;
  xact_rsp_t   xrsp;
  logic        slot_valid, slot_take, slot_free, buf_we;
  logic [2:0]  slot, slot_free_idx;
  logic [10:0] buf_addr;
  logic [31:0] buf_wdata, buf_rdata;

  logic        usb_xreq_valid, usb_xreq_ready, usb_xrsp_valid, usb_xrsp_ready;
  xact_req_t   usb_xreq;
  xact_rsp_t   usb_xrsp;
  logic        usb_run, usb_halted, usb_frindex_we, usb_uframe, usb_tt_result;
  logic [13:0] usb_frindex_w, usb_frindex;
  port_ctrl_t  [NumPorts-1:0] usb_port_ctrl;
  port_state_t [NumPorts-1:0] usb_port_state;
  logic        [NumPorts-1:0] usb_port_disable, usb_conn_change, usb_enable_change;
  logic [12:0] usb_buf_raddr, usb_buf_waddr;
  logic [7:0]  usb_buf_rdata, usb_buf_wdata;
  logic        usb_buf_we;
  logic        [NumPorts-1:0] port_rst_n;  // of the port's logic on clk_usb_i
  utmi_req_t   [NumPorts-1:0] usb_utmi_req, utmi_req;
  utmi_rsp_t   [NumPorts-1:0] usb_utmi_rsp;

  usb_ehci_cdc #(
    .NumPorts(NumPorts)
  ) u_cdc (
    .clk_i,
    .rst_ni             (rst_bus_n),
    .usb_active_i       (usb_active),
    .xreq_valid_i       (xreq_valid),
    .xreq_ready_o       (xreq_ready),
    .xreq_i             (xreq),
    .xrsp_valid_o       (xrsp_valid),
    .xrsp_ready_i       (xrsp_ready),
    .xrsp_o             (xrsp),
    .run_i              (run),
    .halted_o           (halted),
    .frindex_we_i       (reg2hw.frindex.qe),
    .frindex_i          (reg2hw.frindex.q),
    .frindex_o          (hw2reg.frindex.d),
    .uframe_o           (uframe),
    .rollover_o         (rollover),
    .tt_result_o        (tt_result),
    .port_ctrl_i        (port_ctrl),
    .port_disable_i     (port_disable),
    .port_state_o       (port_state),
    .conn_change_o      (conn_change),
    .enable_change_o    (enable_change),
    .clk_usb_i,
    .rst_usb_ni         (rst_usb_n),
    .usb_xreq_valid_o   (usb_xreq_valid),
    .usb_xreq_ready_i   (usb_xreq_ready),
    .usb_xreq_o         (usb_xreq),
    .usb_xrsp_valid_i   (usb_xrsp_valid),
    .usb_xrsp_ready_o   (usb_xrsp_ready),
    .usb_xrsp_i         (usb_xrsp),
    .usb_run_o          (usb_run),
    .usb_halted_i       (usb_halted),
    .usb_frindex_we_o   (usb_frindex_we),
    .usb_frindex_o      (usb_frindex_w),
    .usb_frindex_i      (usb_frindex),
    .usb_uframe_i       (usb_uframe),
    .usb_tt_result_i    (usb_tt_result),
    .usb_port_ctrl_o    (usb_port_ctrl),
    .usb_port_disable_o (usb_port_disable),
    .usb_port_state_i   (usb_port_state),
    .usb_conn_change_i  (usb_conn_change),
    .usb_enable_change_i(usb_enable_change)
  );

  usb_ehci_pktbuf #(
    .NumSlots(NumSlots)
  ) u_pktbuf (
    .clk_i,
    .rst_ni         (rst_bus_n),
    .slot_valid_o   (slot_valid),
    .slot_o         (slot),
    .slot_take_i    (slot_take),
    .slot_free_i    (slot_free),
    .slot_free_idx_i(slot_free_idx),
    .we_i           (buf_we),
    .addr_i         (buf_addr),
    .wdata_i        (buf_wdata),
    .wstrb_i        ('1),
    .rdata_o        (buf_rdata),
    .clk_usb_i,
    .rst_usb_ni     (rst_usb_n),
    .usb_raddr_i    (usb_buf_raddr),
    .usb_rdata_o    (usb_buf_rdata),
    .usb_we_i       (usb_buf_we),
    .usb_waddr_i    (usb_buf_waddr),
    .usb_wdata_i    (usb_buf_wdata)
  );

  usb_ehci_usb #(
    .NumPorts  (NumPorts),
    .RootPortTt(RootPortTt)
  ) u_usb (
    .clk_i          (clk_usb_i),
    .rst_ni         (rst_usb_n),
    .req_valid_i    (usb_xreq_valid),
    .req_ready_o    (usb_xreq_ready),
    .req_i          (usb_xreq),
    .rsp_valid_o    (usb_xrsp_valid),
    .rsp_ready_i    (usb_xrsp_ready),
    .rsp_o          (usb_xrsp),
    .buf_raddr_o    (usb_buf_raddr),
    .buf_rdata_i    (usb_buf_rdata),
    .buf_we_o       (usb_buf_we),
    .buf_waddr_o    (usb_buf_waddr),
    .buf_wdata_o    (usb_buf_wdata),
    .run_i          (usb_run),
    .halted_o       (usb_halted),
    .frindex_we_i   (usb_frindex_we),
    .frindex_i      (usb_frindex_w),
    .frindex_o      (usb_frindex),
    .uframe_o       (usb_uframe),
    .tt_result_o    (usb_tt_result),
    .port_rst_ni    (port_rst_n),
    .port_ctrl_i    (usb_port_ctrl),
    .port_disable_i (usb_port_disable),
    .port_state_o   (usb_port_state),
    .conn_change_o  (usb_conn_change),
    .enable_change_o(usb_enable_change),
    .utmi_req_o     (usb_utmi_req),
    .utmi_rsp_i     (usb_utmi_rsp)
  );

  assign port_rst_n[0]   = rst_usb_n;
  assign utmi_req[0]     = usb_utmi_req[0];
  assign usb_utmi_rsp[0] = utmi_rsp_i[0];

  // The second port has its own PHY clock. Without that, only its own logic is in reset.
  if (NumPorts > 1) begin : gen_port1
    logic rst_cdc_n, up1, active_usb1;

    assign clk_phy[1]   = clk_usb1_i;
    assign rst_phy_n[1] = rst_usb1_ni;

    // On clk_usb_i the reset begins with the clock too, as the logic around the port goes on.
    prim_flop_2sync #(
      .Width(1)
    ) u_up1 (
      .clk_i (clk_usb_i),
      .rst_ni(rst_usb_n),
      .d_i   (active_usb1),
      .q_o   (up1)
    );
    prim_rst_sync u_rst_usb (
      .clk_i(clk_usb_i),
      .d_i  (rst_usb_n && up1),
      .q_o  (port_rst_n[1]),
      .scan_rst_ni,
      .scanmode_i
    );
    prim_rst_sync u_rst_usb1 (
      .clk_i(clk_usb1_i),
      .d_i  (rst_usb_n && rst_phy_usb_n[1]),
      .q_o  (rst_cdc_n),
      .scan_rst_ni,
      .scanmode_i
    );

    usb_ehci_utmi_cdc u_utmi_cdc (
      .clk_i     (clk_usb_i),
      .rst_ni    (port_rst_n[1]),
      .utmi_req_i(usb_utmi_req[1]),
      .utmi_rsp_o(usb_utmi_rsp[1]),
      .clk_phy_i (clk_usb1_i),
      .rst_phy_ni(rst_cdc_n),
      .phy_req_o (utmi_req[1]),
      .phy_rsp_i (utmi_rsp_i[1])
    );

    // As usb_active, which usb_ehci_reset has for the first port
    prim_flop_2sync #(
      .Width(1)
    ) u_active_usb1 (
      .clk_i (clk_usb1_i),
      .rst_ni(rst_phy_usb_n[1]),
      .d_i   (1'b1),
      .q_o   (active_usb1)
    );
    prim_flop_2sync #(
      .Width(1)
    ) u_active (
      .clk_i,
      .rst_ni,
      .d_i   (active_usb1),
      .q_o   (phy_active[1])
    );
  end else begin : gen_no_port1
    logic unused_usb1;
    assign unused_usb1 = clk_usb1_i ^ rst_usb1_ni;
  end

  usb_ehci_hw2reg_phy_acc_mreg_t [NumPorts-1:0] phy_acc;

  for (genvar p = 0; p < NumPorts; p++) begin : gen_phy
    always_comb begin
      utmi_req_o[p]           = utmi_req[p];
      utmi_req_o[p].phy_reset = !phy_rst_n[p];
    end

    // USBCMD.HCRESET doesn't reset this, nor the PHY adapter.
    usb_ehci_phy_acc u_phy_acc (
      .clk_i,
      .rst_ni,
      .reg2hw_i     (reg2hw.phy_acc[p]),
      .hw2reg_o     (phy_acc[p]),
      .usb_active_i (phy_active[p]),
      .clk_usb_i    (clk_phy[p]),
      .rst_usb_ni   (rst_phy_usb_n[p]),
      .phy_reg_req_o(phy_reg_req_o[p]),
      .phy_reg_rsp_i(phy_reg_rsp_i[p])
    );
  end

  always_comb begin
    hw2reg.phy_acc = '0;
    for (int unsigned p = 0; p < NumPorts; p++) begin
      hw2reg.phy_acc[p] = phy_acc[p];
    end
  end

  //////////////////////
  // Schedule and DMA //
  //////////////////////

  usb_ehci_sched #(
    .AsyncSleepCycles(AsyncSleepCycles)
  ) u_sched (
    .clk_i,
    .rst_ni         (rst_bus_n),
    .periodic_enable_i(run && periodic_en),
    .periodic_active_o(periodic_active),
    .list_base_i    (reg2hw.periodiclistbase.q),
    .frindex_i      (hw2reg.frindex.d[12:0]),
    .async_enable_i (run && async_en),
    .async_active_o (async_active),
    .reclamation_o  (reclamation),
    .doorbell_i     (doorbell),
    .async_advance_o(async_advance),
    .uframe_i       (uframe),
    .root_tt_i      (RootPortTt && any_slow),
    .root_hub0_i    (NumPorts > 1),
    .tt_result_i    (tt_result),
    .async_addr_i   (reg2hw.asynclistaddr.q),
    .async_addr_we_o(async_addr_we),
    .async_addr_o   (async_addr),
    .usbint_o       (usbint),
    .usberrint_o    (usberrint),
    .slot_valid_i   (slot_valid),
    .slot_i         (slot),
    .slot_take_o    (slot_take),
    .slot_free_o    (slot_free),
    .slot_free_idx_o(slot_free_idx),
    .buf_we_o       (buf_we),
    .buf_addr_o     (buf_addr),
    .buf_wdata_o    (buf_wdata),
    .buf_rdata_i    (buf_rdata),
    .xreq_valid_o   (xreq_valid),
    .xreq_ready_i   (xreq_ready),
    .xreq_o         (xreq),
    .xrsp_valid_i   (xrsp_valid),
    .xrsp_ready_o   (xrsp_ready),
    .xrsp_i         (xrsp),
    .dma_stop_i     (dma_stop),
    .dma_req_valid_o,
    .dma_req_ready_i,
    .dma_req_o,
    .dma_wvalid_o,
    .dma_wready_i,
    .dma_wdata_o,
    .dma_wstrb_o,
    .dma_rsp_valid_i,
    .dma_rsp_i
  );

  ////////////
  // Status //
  ////////////

  prim_flop_2sync #(
    .Width(NumPorts)
  ) u_overcurrent_sync (
    .clk_i,
    .rst_ni,
    .d_i   (usb_overcurrent_i),
    .q_o   (overcurrent)
  );

  always_comb begin
    hw2reg.status               = '0;
    hw2reg.status.usb_active.d  = usb_active;
    for (int unsigned p = 0; p < NumPorts; p++) begin
      hw2reg.status.power.d[p] = port_ctrl[p].power;
    end
    hw2reg.status.overcurrent.d = MaxPorts'(overcurrent);
  end

  always_comb begin
    hw2reg.build_config                = '0;
    hw2reg.build_config.num_ports.d    = 4'(NumPorts);
    hw2reg.build_config.root_port_tt.d = RootPortTt;
    hw2reg.build_config.num_slots.d    = 4'(NumSlots);
  end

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
