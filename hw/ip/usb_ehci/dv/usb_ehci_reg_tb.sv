// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Unit test of usb_ehci's registers through TL-UL (run.sh): the reset value of each one, what
// software can and can't write, INTR_TEST, ALERT_TEST, errors, the status inputs and
// USBCMD.HCRESET. A second instance has RootPortTt off and other values of the parameters.
//
// usb_ehci_regs is tested here too, with events of its own: the interrupt threshold, USBSTS, a
// failed DMA access and the doorbell. Prints PASS or FAIL.

module usb_ehci_reg_tb;
  import usb_ehci_pkg::*;
  import usb_ehci_reg_pkg::*;

  localparam int unsigned UframeCycles = 6000;  // of clk

  int unsigned errors = 0;
  logic clk, clk_usb;
  logic rst_n = 1'b0;
  logic rst_usb_n = 1'b0;
  logic usb_clk_on = 1'b1;

  initial begin
    clk = 1'b0;
    forever #10 clk = !clk;
  end
  initial begin
    clk_usb = 1'b0;
    forever begin
      #8 clk_usb = !clk_usb && usb_clk_on;
    end
  end

  tlul_pkg::tl_h2d_t [1:0] tl_h2d, dma_h2d;
  tlul_pkg::tl_d2h_t [1:0] tl_d2h;
  prim_alert_pkg::alert_rx_t [1:0][NumAlerts-1:0] alert_rx;
  prim_alert_pkg::alert_tx_t [1:0][NumAlerts-1:0] alert_tx;
  logic [1:0]      intr_ehci, intr_phy_lost;
  logic            overcurrent = 1'b0;
  utmi_req_t [1:0] utmi_req;
  logic [1:0]      utmi_rst_n;
  phy_reg_req_t [1:0] phy_reg_req;
  logic [1:0]      comp_dp, comp_dn, comp_d, comp_oc;
  int unsigned     alerts [2];
  int unsigned     bad_alerts [2];

  for (genvar i = 0; i < 2; i++) begin : gen_dut
    usb_ehci #(
      .NumSlots  (i == 0 ? 4 : 8),
      .IsoLead   (i == 0 ? 1 : 7),
      .RootPortTt(i == 0)
    ) u_dut (
      .clk_i                  (clk),
      .rst_ni                 (rst_n),
      .clk_usb_i              (clk_usb),
      .rst_usb_ni             (rst_usb_n),
      .clk_usb1_i             (1'b0),
      .rst_usb1_ni            (1'b0),
      .scan_rst_ni            (1'b1),
      .scanmode_i             (prim_mubi_pkg::MuBi4False),
      .tl_d_i                 (tl_h2d[i]),
      .tl_d_o                 (tl_d2h[i]),
      .dma_tl_h_o             (dma_h2d[i]),
      .dma_tl_h_i             (tlul_pkg::TL_D2H_DEFAULT),
      .alert_rx_i             (alert_rx[i]),
      .alert_tx_o             (alert_tx[i]),
      .intr_ehci_o            (intr_ehci[i]),
      .intr_phy_lost_o        (intr_phy_lost[i]),
      .utmi_req_o             (utmi_req[i]),
      .utmi_rsp_i             ('0),
      .utmi_rst_n_o           (utmi_rst_n[i]),
      .phy_reg_req_o          (phy_reg_req[i]),
      .phy_reg_rsp_i          ('0),
      .usb_overcurrent_i      (overcurrent),
      .companion_tx_d_i       (1'b0),
      .companion_tx_se0_i     (1'b0),
      .companion_tx_oe_i      (1'b0),
      .companion_rx_dp_o      (comp_dp[i]),
      .companion_rx_dn_o      (comp_dn[i]),
      .companion_rx_d_o       (comp_d[i]),
      .companion_power_i      (1'b0),
      .companion_overcurrent_o(comp_oc[i])
    );

    usb_ehci_tl_host u_host (
      .clk_i (clk),
      .rst_ni(rst_n),
      .tl_o  (tl_h2d[i]),
      .tl_i  (tl_d2h[i])
    );

    logic alert, integ_fail, ping_ok;
    prim_alert_receiver #(
      .AsyncOn(1'b1)
    ) u_alert_rx (
      .clk_i       (clk),
      .rst_ni      (rst_n),
      .init_trig_i (prim_mubi_pkg::MuBi4False),
      .ping_req_i  (1'b0),
      .ping_ok_o   (ping_ok),
      .integ_fail_o(integ_fail),
      .alert_o     (alert),
      .alert_rx_o  (alert_rx[i][0]),
      .alert_tx_i  (alert_tx[i][0])
    );
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        alerts[i]     <= 0;
        bad_alerts[i] <= 0;
      end else begin
        alerts[i]     <= alerts[i] + 32'(alert);
        bad_alerts[i] <= bad_alerts[i] + 32'(integ_fail);
      end
    end
    logic unused_ping_ok;
    assign unused_ping_ok = ping_ok;
  end

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      $display("ERROR at %0t: %s", $time, what);
    end
  endtask

  ///////////////////
  // usb_ehci_regs //
  ///////////////////

  typedef struct packed {
    logic uframe;
    logic usbint;
    logic usberrint;
    logic port_change;
    logic rollover;
    logic async_advance;
    logic dma_err;
    logic async_addr_we;
  } events_t;

  usb_ehci_reg2hw_t reg2hw;
  usb_ehci_hw2reg_t hw2reg;
  events_t          ev = '0;
  logic             halted = 1'b0;
  logic             reset_done = 1'b0;
  logic             irq, hc_reset, run, periodic_en, async_en, doorbell;
  logic [31:0]      ev_addr = '0;
  tlul_pkg::tl_h2d_t regs_h2d;
  tlul_pkg::tl_d2h_t regs_d2h;
  logic             regs_intg_err;

  usb_ehci_reg_top u_reg_top (
    .clk_i     (clk),
    .rst_ni    (rst_n),
    .tl_i      (regs_h2d),
    .tl_o      (regs_d2h),
    .reg2hw,
    .hw2reg,
    .intg_err_o(regs_intg_err)
  );
`ifdef INC_ASSERT
  // The write enable check wants its error to reach an alert, which is in usb_ehci and not here.
  assign u_reg_top.u_prim_reg_we_check.u_prim_onehot_check.unused_assert_connected = 1'b1;
`endif

  usb_ehci_tl_host u_regs_host (
    .clk_i (clk),
    .rst_ni(rst_n),
    .tl_o  (regs_h2d),
    .tl_i  (regs_d2h)
  );

  usb_ehci_regs u_regs (
    .clk_i             (clk),
    .rst_ni            (rst_n),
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
    .hc_reset_done_i   (reset_done),
    .run_o             (run),
    .periodic_en_o     (periodic_en),
    .async_en_o        (async_en),
    .doorbell_o        (doorbell),
    .halted_i          (halted),
    .periodic_active_i (periodic_en),
    .async_active_i    (async_en),
    .reclamation_i     (run),
    .async_addr_we_i   (ev.async_addr_we),
    .async_addr_i      (ev_addr[31:5]),
    .uframe_i          (ev.uframe),
    .usbint_i          (ev.usbint),
    .usberrint_i       (ev.usberrint),
    .port_change_i     (ev.port_change),
    .rollover_i        (ev.rollover),
    .async_advance_i   (ev.async_advance),
    .dma_err_i         (ev.dma_err),
    .dma_err_addr_i    (ev_addr),
    .intr_o            (irq)
  );

  assign hw2reg.intr_state   = '0;
  assign hw2reg.status       = '0;
  assign hw2reg.build_config = '0;
  assign hw2reg.phy_status   = '0;
  assign hw2reg.phy_acc      = '0;
  assign hw2reg.hcsparams    = '0;
  assign hw2reg.hccparams    = '0;
  assign hw2reg.frindex      = '0;
  assign hw2reg.portsc       = '0;

  task automatic pulse(events_t e);
    @(negedge clk);
    ev = e;
    @(negedge clk);
    ev = '0;
  endtask

  // Compares the bits of mask.
  task automatic expect_reg(logic [12:0] offset, logic [31:0] want, string what,
                            logic [31:0] mask = '1);
    logic [31:0] got;
    u_regs_host.read(32'(offset), got);
    check((got & mask) == want, $sformatf("%s: 0x%x, not 0x%x", what, got & mask, want));
  endtask

  task automatic test_regs();
    localparam logic [31:0] Async = 32'h20;
    localparam logic [31:0] Doorbell = 32'h40;
    int unsigned itc;
    u_regs_host.write(32'(USB_EHCI_USBINTR_OFFSET), 32'h3f);

    // The threshold: the events of an interval show at its end.
    for (int unsigned k = 0; k < 4; k++) begin
      itc = 1 << (2 * k);
      u_regs_host.write(32'(USB_EHCI_USBCMD_OFFSET), (32'(itc) << 16) | Async | 32'h1);
      // The count may be anywhere.
      repeat (300) pulse('{uframe: 1'b1, default: '0});
      do pulse('{uframe: 1'b1, usbint: 1'b1, default: '0});
      while (!reg2hw.usbsts.usbint.q);
      u_regs_host.write(32'(USB_EHCI_USBSTS_OFFSET), 32'h3f);
      pulse('{usbint: 1'b1, default: '0});
      pulse('{usberrint: 1'b1, default: '0});
      pulse('{async_advance: 1'b1, default: '0});
      for (int unsigned i = 1; i < itc; i++) begin
        pulse('{uframe: 1'b1, default: '0});
        expect_reg(USB_EHCI_USBSTS_OFFSET, 32'h0, "USBSTS before the threshold", 32'h3f);
        check(!irq, "no interrupt before the threshold");
      end
      pulse('{uframe: 1'b1, default: '0});
      expect_reg(USB_EHCI_USBSTS_OFFSET, 32'h23, "USBSTS after the threshold", 32'h3f);
      check(irq, "interrupt after the threshold");
      u_regs_host.write(32'(USB_EHCI_USBSTS_OFFSET), 32'h3f);
      expect_reg(USB_EHCI_USBSTS_OFFSET, 32'ha000, "USBSTS cleared");
      check(!irq, "interrupt cleared");
      repeat (itc) pulse('{uframe: 1'b1, default: '0});
      expect_reg(USB_EHCI_USBSTS_OFFSET, 32'h0, "each event shows once", 32'h3f);
    end

    // The others show at once. Each has its own enable.
    for (int unsigned i = 0; i < 6; i++) begin
      u_regs_host.write(32'(USB_EHCI_USBINTR_OFFSET), 32'h3f & ~(32'h1 << i));
      halted = (i inside {0, 1, 5});
      unique case (i)
        0:       pulse('{usbint: 1'b1, default: '0});
        1:       pulse('{usberrint: 1'b1, default: '0});
        2:       pulse('{port_change: 1'b1, default: '0});
        3:       pulse('{rollover: 1'b1, default: '0});
        4:       pulse('{dma_err: 1'b1, default: '0});
        default: pulse('{async_advance: 1'b1, default: '0});
      endcase
      expect_reg(USB_EHCI_USBSTS_OFFSET, 32'h1 << i, "USBSTS bit", 32'h3f);
      check(!irq, $sformatf("USBINTR bit %0d is off", i));
      u_regs_host.write(32'(USB_EHCI_USBINTR_OFFSET), 32'h1 << i);
      @(negedge clk);
      check(irq, $sformatf("USBINTR bit %0d is on", i));
      u_regs_host.write(32'(USB_EHCI_USBSTS_OFFSET), 32'h1 << i);
      @(negedge clk);
      check(!irq, "cleared");
      halted = 1'b0;
    end

    // A failed access stops the controller, and the first address stays until HSE is cleared.
    u_regs_host.write(32'(USB_EHCI_USBCMD_OFFSET), 32'h8_0021);
    check(run && async_en && !periodic_en, "running");
    ev_addr = 32'h1234_5678;
    pulse('{dma_err: 1'b1, default: '0});
    check(!run, "stopped by a failed access");
    ev_addr = 32'h8765_4320;
    pulse('{dma_err: 1'b1, default: '0});
    expect_reg(USB_EHCI_DMA_ERR_ADDR_OFFSET, 32'h1234_5678, "the first address");
    u_regs_host.write(32'(USB_EHCI_USBSTS_OFFSET), 32'h10);
    pulse('{dma_err: 1'b1, default: '0});
    expect_reg(USB_EHCI_DMA_ERR_ADDR_OFFSET, 32'h8765_4320, "the next address");

    // The doorbell: only the controller clears it.
    u_regs_host.write(32'(USB_EHCI_USBCMD_OFFSET), 32'h1_0021 | Doorbell);
    u_regs_host.write(32'(USB_EHCI_USBCMD_OFFSET), 32'h1_0021);
    expect_reg(USB_EHCI_USBCMD_OFFSET, 32'h1_0061, "IAAD stays");
    pulse('{async_advance: 1'b1, default: '0});
    expect_reg(USB_EHCI_USBCMD_OFFSET, 32'h1_0021, "IAAD cleared");

    ev_addr = 32'habcd_ef60;
    pulse('{async_addr_we: 1'b1, default: '0});
    expect_reg(USB_EHCI_ASYNCLISTADDR_OFFSET, 32'habcd_ef60, "ASYNCLISTADDR from the controller");

    // HCRESET while the controller takes its time: events are dropped.
    u_regs_host.write(32'(USB_EHCI_USBINTR_OFFSET), 32'h3f);
    pulse('{usbint: 1'b1, default: '0});
    pulse('{rollover: 1'b1, default: '0});
    u_regs_host.write(32'(USB_EHCI_USBCMD_OFFSET), 32'h1_0063);
    repeat (5) @(negedge clk);
    check(hc_reset && !run && !async_en && !doorbell && !irq, "in HCRESET");
    pulse('{usbint: 1'b1, usberrint: 1'b1, async_advance: 1'b1, rollover: 1'b1, default: '0});
    expect_reg(USB_EHCI_USBCMD_OFFSET, 32'h8_0002, "HCRESET reads 1");
    u_regs_host.write(32'(USB_EHCI_USBCMD_OFFSET), 32'h8_0001);
    check(hc_reset && !run, "software can't end HCRESET");
    reset_done = 1'b1;
    @(negedge clk);
    reset_done = 1'b0;
    @(negedge clk);
    check(!hc_reset, "HCRESET has ended");
    repeat (10) pulse('{uframe: 1'b1, default: '0});
    expect_reg(USB_EHCI_USBSTS_OFFSET, 32'h0, "no event left", 32'h3f);
    expect_reg(USB_EHCI_USBINTR_OFFSET, 32'h0, "USBINTR after HCRESET");
    expect_reg(USB_EHCI_DMA_ERR_ADDR_OFFSET, 32'h8765_4320, "HCRESET leaves DMA_ERR_ADDR");
    check(!regs_intg_err, "no integrity error");
  endtask

  //////////////
  // usb_ehci //
  //////////////

  typedef struct {
    logic [12:0] offset;
    logic [31:0] reset;
    logic [31:0] writable;  // bits that keep what software writes
  } reg_info_t;

  // Every register but those with a side effect of a write, which have bits left out here
  localparam reg_info_t RegInfo [23] = '{
    '{USB_EHCI_INTR_STATE_OFFSET,       32'h0,         32'h0},
    '{USB_EHCI_INTR_ENABLE_OFFSET,      32'h0,         32'h3},
    '{USB_EHCI_INTR_TEST_OFFSET,        32'h0,         32'h0},
    '{USB_EHCI_ALERT_TEST_OFFSET,       32'h0,         32'h0},
    '{USB_EHCI_STATUS_OFFSET,           32'h1,         32'h0},
    '{USB_EHCI_BUILD_CONFIG_OFFSET,     32'h421,       32'h0},
    '{USB_EHCI_DMA_ERR_ADDR_OFFSET,     32'h0,         32'h0},
    '{USB_EHCI_PHY_STATUS_OFFSET,       32'h1,         32'h0},
    '{USB_EHCI_PHY_CTRL_OFFSET,         32'h0,         32'hfe},
    '{USB_EHCI_HCCAPBASE_OFFSET,        32'h0100_0020, 32'h0},
    '{USB_EHCI_HCSPARAMS_OFFSET,        32'h11,        32'h0},
    '{USB_EHCI_HCCPARAMS_OFFSET,        32'h10,        32'h0},
    '{USB_EHCI_USBCMD_OFFSET,           32'h8_0000,    32'hff_0030},
    '{USB_EHCI_USBSTS_OFFSET,           32'h1000,      32'h0},
    '{USB_EHCI_USBINTR_OFFSET,          32'h0,         32'h3f},
    '{USB_EHCI_FRINDEX_OFFSET,          32'h0,         32'h3fff},
    '{USB_EHCI_CTRLDSSEGMENT_OFFSET,    32'h0,         32'h0},
    '{USB_EHCI_PERIODICLISTBASE_OFFSET, 32'h0,         32'hffff_f000},
    '{USB_EHCI_ASYNCLISTADDR_OFFSET,    32'h0,         32'hffff_ffe0},
    '{USB_EHCI_CONFIGFLAG_OFFSET,       32'h0,         32'h1},
    '{USB_EHCI_PORTSC_0_OFFSET,         32'h0,         32'h1000},
    '{USB_EHCI_PORTSC_1_OFFSET,         32'h0,         32'h0},
    '{USB_EHCI_USBMODE_OFFSET,          32'h0,         32'h3}
  };

  // Bits that must not be written in the loops over all registers
  function automatic logic [31:0] safe(logic [12:0] offset, logic [31:0] data);
    unique case (offset)
      USB_EHCI_INTR_TEST_OFFSET,
      USB_EHCI_ALERT_TEST_OFFSET: return '0;
      USB_EHCI_USBCMD_OFFSET:     return data & ~32'h43;
      USB_EHCI_PORTSC_0_OFFSET:   return data & ~32'h7f_0100;
      USB_EHCI_PHY_CTRL_OFFSET:   return data & ~32'h1;
      default:                    return data;
    endcase
  endfunction

  task automatic read_reg(logic [12:0] offset, output logic [31:0] data);
    gen_dut[0].u_host.read(32'(offset), data);
  endtask

  task automatic write_reg(logic [12:0] offset, logic [31:0] data);
    gen_dut[0].u_host.write(32'(offset), data);
  endtask

  task automatic check_reg(logic [12:0] offset, logic [31:0] want, string what);
    logic [31:0] got;
    read_reg(offset, got);
    check(got == want, $sformatf("%s: 0x%x reads 0x%x, not 0x%x", what, offset, got, want));
  endtask

  // Reads until the bits of mask have the value.
  task automatic wait_reg(logic [12:0] offset, logic [31:0] mask, logic [31:0] value,
                          int unsigned max_cycles, string what);
    logic [31:0] got;
    int unsigned cycles;
    cycles = 0;
    read_reg(offset, got);
    while ((got & mask) != value && cycles < max_cycles) begin
      repeat (10) @(negedge clk);
      cycles = cycles + 10;
      read_reg(offset, got);
    end
    check((got & mask) == value, $sformatf("%s: 0x%x reads 0x%x", what, offset, got));
  endtask

  task automatic test_values();
    logic [31:0] data;
    foreach (RegInfo[i]) check_reg(RegInfo[i].offset, RegInfo[i].reset, "reset value");
    foreach (RegInfo[i]) begin
      data = $urandom;
      write_reg(RegInfo[i].offset, safe(RegInfo[i].offset, data));
      check_reg(RegInfo[i].offset,
                (data & RegInfo[i].writable) | (RegInfo[i].reset & ~RegInfo[i].writable),
                "after a write");
      write_reg(RegInfo[i].offset, safe(RegInfo[i].offset, ~data));
      check_reg(RegInfo[i].offset,
                (~data & RegInfo[i].writable) | (RegInfo[i].reset & ~RegInfo[i].writable),
                "after its complement");
      write_reg(RegInfo[i].offset, safe(RegInfo[i].offset, RegInfo[i].reset));
    end
    // PHY_CTRL and the interrupt enables keep their values over HCRESET, the others don't.
    foreach (RegInfo[i]) write_reg(RegInfo[i].offset, safe(RegInfo[i].offset, '1));
    write_reg(USB_EHCI_USBCMD_OFFSET, 32'h2);
    wait_reg(USB_EHCI_USBCMD_OFFSET, 32'h2, 32'h0, 100, "HCRESET");
    foreach (RegInfo[i]) begin
      check_reg(RegInfo[i].offset,
                RegInfo[i].offset < USB_EHCI_HCCAPBASE_OFFSET ?
                RegInfo[i].writable | RegInfo[i].reset : RegInfo[i].reset, "after HCRESET");
    end
    write_reg(USB_EHCI_INTR_ENABLE_OFFSET, '0);
    write_reg(USB_EHCI_PHY_CTRL_OFFSET, '0);
  endtask

  task automatic test_run();
    write_reg(USB_EHCI_FRINDEX_OFFSET, 32'h123);
    write_reg(USB_EHCI_USBCMD_OFFSET, 32'h8_0001);
    check_reg(USB_EHCI_USBCMD_OFFSET, 32'h8_0001, "RS");
    wait_reg(USB_EHCI_USBSTS_OFFSET, 32'h1000, 32'h0, 100, "running");
    write_reg(USB_EHCI_FRINDEX_OFFSET, 32'h456);
    check_reg(USB_EHCI_FRINDEX_OFFSET, 32'h123, "FRINDEX can't be written while running");
    wait_reg(USB_EHCI_FRINDEX_OFFSET, 32'h3fff, 32'h125, 3 * UframeCycles, "FRINDEX counts");
    write_reg(USB_EHCI_USBCMD_OFFSET, 32'h8_0000);
    // It stops at the end of the microframe.
    check_reg(USB_EHCI_USBSTS_OFFSET, 32'h0, "not halted yet");
    wait_reg(USB_EHCI_USBSTS_OFFSET, 32'h1000, 32'h1000, 2 * UframeCycles, "halted");
    check_reg(USB_EHCI_FRINDEX_OFFSET, 32'h126, "FRINDEX when halted");

    // The end of the frame list
    write_reg(USB_EHCI_FRINDEX_OFFSET, 32'h1ffe);
    write_reg(USB_EHCI_USBCMD_OFFSET, 32'h8_0001);
    wait_reg(USB_EHCI_FRINDEX_OFFSET, 32'h3fff, 32'h1fff, 2 * UframeCycles, "the last microframe");
    check_reg(USB_EHCI_USBSTS_OFFSET, 32'h0, "no rollover yet");
    wait_reg(USB_EHCI_FRINDEX_OFFSET, 32'h3fff, 32'h2000, 2 * UframeCycles, "the first microframe");
    check_reg(USB_EHCI_USBSTS_OFFSET, 32'h8, "rollover");
    write_reg(USB_EHCI_USBSTS_OFFSET, 32'h8);

    // HCRESET while running, and the timer starts from 0 again
    write_reg(USB_EHCI_USBCMD_OFFSET, 32'h2);
    check_reg(USB_EHCI_USBCMD_OFFSET, 32'h8_0002, "HCRESET takes some time");
    wait_reg(USB_EHCI_USBCMD_OFFSET, '1, 32'h8_0000, 100, "HCRESET while running");
    check_reg(USB_EHCI_USBSTS_OFFSET, 32'h1000, "halted by HCRESET");
    check_reg(USB_EHCI_FRINDEX_OFFSET, 32'h0, "FRINDEX after HCRESET");
    write_reg(USB_EHCI_USBCMD_OFFSET, 32'h8_0001);
    wait_reg(USB_EHCI_FRINDEX_OFFSET, 32'h3fff, 32'h1, 2 * UframeCycles, "from 0");
  endtask

  task automatic test_interrupts();
    for (int unsigned i = 0; i < 2; i++) begin
      write_reg(USB_EHCI_INTR_TEST_OFFSET, 32'h1 << i);
      check_reg(USB_EHCI_INTR_STATE_OFFSET, 32'h1 << i, "INTR_TEST");
      check(!intr_ehci[0] && !intr_phy_lost[0], "not enabled");
      write_reg(USB_EHCI_INTR_ENABLE_OFFSET, 32'h3 & ~(32'h1 << i));
      repeat (3) @(negedge clk);
      check(!intr_ehci[0] && !intr_phy_lost[0], "the other one enabled");
      write_reg(USB_EHCI_INTR_ENABLE_OFFSET, 32'h1 << i);
      repeat (3) @(negedge clk);
      check(intr_ehci[0] == (i == 0) && intr_phy_lost[0] == (i == 1), "enabled");
      write_reg(USB_EHCI_INTR_TEST_OFFSET, '0);
      repeat (3) @(negedge clk);
      check(!intr_ehci[0] && !intr_phy_lost[0], "INTR_TEST ends");
    end
    write_reg(USB_EHCI_INTR_ENABLE_OFFSET, '0);
  endtask

  task automatic test_status();
    overcurrent = 1'b1;
    repeat (5) @(negedge clk);
    check_reg(USB_EHCI_STATUS_OFFSET, 32'h201, "overcurrent");
    check_reg(USB_EHCI_PORTSC_0_OFFSET, 32'h30, "overcurrent of the port");
    overcurrent = 1'b0;
    repeat (5) @(negedge clk);
    check_reg(USB_EHCI_PORTSC_0_OFFSET, 32'h20, "the end of overcurrent");
    write_reg(USB_EHCI_PORTSC_0_OFFSET, 32'h24);
    check_reg(USB_EHCI_USBSTS_OFFSET, 32'h4, "a port change");
    write_reg(USB_EHCI_USBSTS_OFFSET, 32'h4);
    rst_usb_n   = 1'b0;
    repeat (5) @(negedge clk);
    check_reg(USB_EHCI_STATUS_OFFSET, 32'h0, "the USB side in reset");
    check_reg(USB_EHCI_PHY_STATUS_OFFSET, 32'h0, "its clock can't be used");
    check(!utmi_rst_n[0], "the PHY adapter's reset");
    // The timer ran, and stands still without its clock.
    check_reg(USB_EHCI_USBSTS_OFFSET, 32'h1000, "halted without the USB side");
    usb_clk_on = 1'b0;
    repeat (3) @(negedge clk);
    rst_usb_n = 1'b1;
    repeat (20) @(negedge clk);
    check_reg(USB_EHCI_STATUS_OFFSET, 32'h0, "no USB clock");
    // HCRESET doesn't wait for that clock.
    write_reg(USB_EHCI_USBCMD_OFFSET, 32'h2);
    wait_reg(USB_EHCI_USBCMD_OFFSET, 32'h2, 32'h0, 100, "HCRESET without the USB clock");
    write_reg(USB_EHCI_USBCMD_OFFSET, 32'h8_0001);
    check_reg(USB_EHCI_USBSTS_OFFSET, 32'h1000, "RS without the USB clock");
    // The loss of the clock, and what is left of it when the clock is back
    repeat (150) @(negedge clk);
    check_reg(USB_EHCI_PHY_STATUS_OFFSET, 32'h100, "the PHY is lost");
    check_reg(USB_EHCI_INTR_STATE_OFFSET, 32'h2, "the interrupt for it");
    usb_clk_on = 1'b1;
    repeat (100) @(negedge clk);
    check_reg(USB_EHCI_STATUS_OFFSET, 32'h1, "the USB clock is back");
    check_reg(USB_EHCI_PHY_STATUS_OFFSET, 32'h101, "the PHY's clock is back");
    check(utmi_rst_n[0], "the PHY adapter out of reset");
    write_reg(USB_EHCI_PHY_STATUS_OFFSET, 32'h100);
    check_reg(USB_EHCI_PHY_STATUS_OFFSET, 32'h1, "LOST cleared");
    check_reg(USB_EHCI_INTR_STATE_OFFSET, 32'h0, "the interrupt ends");

    // Software's reset of the PHY
    write_reg(USB_EHCI_PHY_CTRL_OFFSET, 32'h1);
    repeat (3) @(negedge clk);
    check(utmi_req[0].phy_reset && !utmi_req[1].phy_reset && !utmi_rst_n[0], "PHY_CTRL.RESET");
    check_reg(USB_EHCI_PHY_STATUS_OFFSET, 32'h0, "PHY_STATUS in the PHY's reset");
    write_reg(USB_EHCI_PHY_CTRL_OFFSET, 32'hfe);
    repeat (100) @(negedge clk);
    check(!utmi_req[0].phy_reset, "the end of PHY_CTRL.RESET");
    check_reg(USB_EHCI_PHY_STATUS_OFFSET, 32'h1, "PHY_STATUS after the PHY's reset");
    write_reg(USB_EHCI_PHY_CTRL_OFFSET, 32'h0);

    write_reg(USB_EHCI_USBCMD_OFFSET, 32'h8_0001);
    wait_reg(USB_EHCI_FRINDEX_OFFSET, 32'h3fff, 32'h1, 2 * UframeCycles, "the timer runs");
    write_reg(USB_EHCI_USBCMD_OFFSET, 32'h2);
    wait_reg(USB_EHCI_USBCMD_OFFSET, 32'h2, 32'h0, 100, "HCRESET at the end");
  endtask

  task automatic test_other_config();
    logic [31:0] data;
    gen_dut[1].u_host.read(32'(USB_EHCI_BUILD_CONFIG_OFFSET), data);
    check(data == 32'h801, "BUILD_CONFIG of the second instance");
    gen_dut[1].u_host.read(32'(USB_EHCI_HCCPARAMS_OFFSET), data);
    check(data == 32'h70, "HCCPARAMS of the second instance");
    gen_dut[1].u_host.write(32'(USB_EHCI_USBMODE_OFFSET), 32'h3);
    gen_dut[1].u_host.read(32'(USB_EHCI_USBMODE_OFFSET), data);
    check(data == '0, "USBMODE without RootPortTt");
  endtask

  // Last, since a fatal alert stays until the reset
  task automatic test_errors();
    logic [31:0] unused_data;
    logic        bus_err;
    int unsigned alerts_seen;
    gen_dut[0].u_host.access(1'b0, 32'h0800, '0, 4'hf, unused_data, bus_err);
    check(bus_err, "a read of no register");
    gen_dut[0].u_host.access(1'b1, 32'(USB_EHCI_USBCMD_OFFSET), '1, 4'h1, unused_data, bus_err);
    check(bus_err, "a write of a part of USBCMD");
    check_reg(USB_EHCI_USBCMD_OFFSET, 32'h8_0000, "which changes nothing");
    check(alerts[0] == 0, "no alert");
    write_reg(USB_EHCI_ALERT_TEST_OFFSET, 32'h1);
    repeat (50) @(negedge clk);
    check(alerts[0] == 1, "ALERT_TEST");
    gen_dut[0].u_host.break_intg = 1'b1;
    gen_dut[0].u_host.access(1'b1, 32'(USB_EHCI_USBINTR_OFFSET), '1, 4'hf, unused_data, bus_err);
    gen_dut[0].u_host.break_intg = 1'b0;
    check(bus_err, "a command with wrong integrity");
    repeat (50) @(negedge clk);
    alerts_seen = alerts[0];
    check(alerts_seen > 1, "the alert");
    repeat (100) @(negedge clk);
    check(alerts[0] > alerts_seen, "the alert stays");
    check_reg(USB_EHCI_USBINTR_OFFSET, '0, "nothing is written");
  endtask

  logic unused_bits;
  assign unused_bits = ^{utmi_req[1], utmi_rst_n[1], phy_reg_req, intr_ehci[1], intr_phy_lost[1]};

  initial begin
    repeat (5) @(negedge clk);
    rst_n     = 1'b1;
    rst_usb_n = 1'b1;
    repeat (100) @(negedge clk);
    test_values();
    test_run();
    test_interrupts();
    test_status();
    test_other_config();
    test_regs();
    test_errors();
    check(comp_dp == '1 && comp_dn == '0 && comp_d == '1 && comp_oc == '0, "no companion");
    check(alerts[1] == 0 && bad_alerts[0] == 0 && bad_alerts[1] == 0, "no other alert");
    check(!dma_h2d[0].a_valid && !dma_h2d[1].a_valid, "no DMA");
    if (errors == 0) $display("PASS usb_ehci_reg_tb");
    else $display("FAIL usb_ehci_reg_tb: %0d errors", errors);
    $finish;
  end

  // A test that never ends
  initial begin
    #50ms;
    $display("FAIL usb_ehci_reg_tb: timeout");
    $finish;
  end

endmodule
