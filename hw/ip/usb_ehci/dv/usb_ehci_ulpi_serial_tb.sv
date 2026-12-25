// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Test of the UTMI+ to ULPI adapter and the PHY clock monitor with the model of the TUSB1210
// (run.sh). That model has no packets outside the serial mode, which usb_ehci_ulpi_tb tests. This
// test checks that:
// - the PHY starts: its reset, its clock, then the registers, VBUS and its CPEN pin;
// - in the serial mode a companion's signals reach the line, and the line reaches the companion;
// - changes of the controls and of VBUS, and register accesses, get through while the companion has
//   the line. They don't cut its packets, and it doesn't see the line change.
// Prints PASS or FAIL.

module usb_ehci_ulpi_serial_tb;
  import usb_ehci_pkg::*;

  // Cycles from the companion's signals to the line, and from the line to rx
  localparam int unsigned TxDelay = 1;
  localparam int unsigned RxDelay = 3;
  // The longest time that the adapter is out of the serial mode
  localparam int unsigned MaxAway = 60;

  logic        clk_bus, clk;
  logic        rst_n = 1'b0;
  logic        rst_usb_n, phy_rst_n, running, clk_lost;
  utmi_req_t   req = '0;
  utmi_rsp_t   rsp;
  logic        tx_lost;
  logic        reg_req = 1'b0;
  logic        reg_we = 1'b0;
  logic [5:0]  reg_addr = '0;
  logic [7:0]  reg_wdata = '0;
  logic        reg_done;
  logic [7:0]  reg_rdata;
  logic        dir, nxt, stp;
  logic [7:0]  link_data, link_oe, phy_data, phy_oe, bus;
  logic        phy_dir;
  logic        vbus = 1'b0;
  logic        dev_drive = 1'b0;
  logic        dev_dp = 1'b0;
  logic        dev_dm = 1'b0;
  logic        attach = 1'b0;
  logic        low_attach = 1'b0;
  logic        line_dp, line_dm, serial, cpen, low_speed;
  int          tx_aborts, rx_aborts, rx_cmds, phy_errors, entries;
  int          abort_req = 0;
  logic        force_int = 1'b0;
  int unsigned errors = 0;

  initial begin
    clk_bus = 1'b0;
    forever #10ns clk_bus = !clk_bus;
  end

  usb_ehci_phy_mon u_mon (
    .clk_i        (clk_bus),
    .rst_ni       (rst_n),
    .clk_usb_i    (clk),
    .scan_rst_ni  (1'b1),
    .scanmode_i   (prim_mubi_pkg::MuBi4False),
    .phy_reset_i  (req.phy_reset),
    .clk_running_o(running),
    .lost_o       (clk_lost),
    .low_power_i  (1'b0),
    .rst_usb_no   (rst_usb_n),
    .phy_rst_no   (phy_rst_n)
  );

  usb_ehci_ulpi #(
    .PhyCfg(UlpiPhyTusb1210)
  ) u_dut (
    .clk_i         (clk),
    .rst_ni        (rst_usb_n),
    .utmi_req_i    (req),
    .utmi_rsp_o    (rsp),
    .tx_lost_o     (tx_lost),
    .reg_req_i     (reg_req),
    .reg_we_i      (reg_we),
    .reg_addr_i    (reg_addr),
    .reg_wdata_i   (reg_wdata),
    .reg_done_o    (reg_done),
    .reg_rdata_o   (reg_rdata),
    .ulpi_dir_i    (dir),
    .ulpi_nxt_i    (nxt),
    .ulpi_data_i   (rx_cmd_first ? rx_cmd : bus),
    .ulpi_data_o   (link_data),
    .ulpi_data_oe_o(link_oe),
    .ulpi_stp_o    (stp)
  );

  ulpi_phy_model u_phy (
    .resetb_i        (phy_rst_n),
    .clk_o           (clk),
    .data_i          (bus),
    .data_o          (phy_data),
    .data_oe_o       (phy_oe),
    .dir_o           (phy_dir),
    .nxt_o           (nxt),
    .stp_i           (stp),
    .sess_valid_i    (vbus),
    .host_en_i       (dev_drive),
    .host_dp_i       (dev_dp),
    .host_dm_i       (dev_dm),
    .dev_attach_i    (attach),
    .dev_ls_attach_i (low_attach),
    .suppress_rxcmd_i(1'b0),
    .no_clock_i      (1'b0),
    .clock_stop_i    (1'b0),
    .force_int_i     (force_int),
    .abort_req_i     (abort_req),
    .line_dp_o       (line_dp),
    .line_dm_o       (line_dm),
    .serial_o        (serial),
    .cpen_o          (cpen),
    .xcvr_ls_o       (low_speed),
    .aborts_o        (tx_aborts),
    .rx_aborts_o     (rx_aborts),
    .rxcmds_o        (rx_cmds),
    .errors_o        (phy_errors),
    .entries_o       (entries)
  );

  assign bus = (link_data & link_oe) | (phy_data & phy_oe);

  // Once for each request, RX CMDs on the bus between the write that asks for the serial mode and
  // the mode.
  // The model has none there, but ULPI 1.1 does not rule it out.
  int unsigned rx_cmds_wanted = 0;
  logic        rx_cmd_first;
  logic [7:0]  rx_cmd;
  int unsigned enter_cnt;          // cycles since the PHY entered the mode
  int unsigned rx_cmd_len = 1;     // cycles with an RX CMD
  int unsigned rx_cmds_first;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      enter_cnt     <= 0;
      rx_cmds_first <= 0;
    end else if (rx_cmds_first != rx_cmds_wanted && u_phy.state_q == u_phy.MSerEnter) begin
      enter_cnt     <= 1;
      rx_cmds_first <= rx_cmds_first + 1;
    end else if (rx_cmd_first) begin
      enter_cnt <= enter_cnt + 1;
    end else begin
      enter_cnt <= 0;  // a longer rx_cmd_len must not start it again
    end
  end
  assign rx_cmd_first = (enter_cnt != 0) && (enter_cnt <= rx_cmd_len + 3);
  assign rx_cmd       = {4'h0, vbus ? VbusStateValid : 2'b00, line_dm, line_dp};
  // The turnaround, the RX CMDs and three cycles of the adapter's before the mode
  assign dir          = rx_cmd_first ? (enter_cnt <= rx_cmd_len) : phy_dir;

  // The supply: VBUS follows the CPEN pin after a while.
  logic vbus_fault = 1'b0;
  initial forever begin
    @(negedge clk);
    if (vbus != (cpen && !vbus_fault)) begin
      repeat (50) @(negedge clk);
      vbus = cpen && !vbus_fault;
    end
  end

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      if (errors < 30) $display("ERROR at %0t: %s", $time, what);
    end
  endtask

  // Rules of the bus, and how long the adapter is away from the serial mode
  int unsigned away = 0;
  int unsigned max_away = 0;
  logic        serial_expected = 1'b0;
  logic        stp_before = 1'b0;
  initial forever begin
    @(negedge clk);
    check(!(serial && stp_before && !stp), "STP until the PHY leaves the serial mode");
    stp_before = stp;
    // With more than one RX CMD the adapter takes them for the mode, and drives its three pins.
    check(rx_cmd_first ? (link_oe == '0 || !dir || rx_cmd_len > 1) : (link_oe & phy_oe) == '0,
          "both drive the bus");
    check(!tx_lost && !clk_lost && !rsp.rx_active && !rsp.rx_valid, "nothing lost or received");
    away = (serial_expected && !serial) ? away + 1 : 0;
    if (away > max_away) max_away = away;
  end

  // The companion's packets: random bits of five cycles, on the line after TxDelay
  logic        tx_check = 1'b0;
  logic [2:0]  tx_hist [4];
  int unsigned tx_bits = 0;
  initial forever begin
    @(negedge clk);
    if (tx_check && tx_hist[TxDelay - 1][0]) begin
      check(line_dp == (tx_hist[TxDelay - 1][2:1] == 2'b01) &&
            line_dm == (tx_hist[TxDelay - 1][2:1] == 2'b00), "the companion's bit on the line");
      tx_bits++;
    end
    for (int i = 3; i > 0; i--) tx_hist[i] = tx_hist[i - 1];
    #1ns tx_hist[0] = {req.serial_tx_se0, req.serial_tx_d, req.serial_tx_oe};
  end

  // The line at the companion after RxDelay, and D+ on the differential receiver
  logic        rx_check = 1'b0;
  logic [1:0]  rx_hist [8];
  int unsigned rx_changes = 0;
  initial forever begin
    @(negedge clk);
    if (rx_check) begin
      check({rsp.serial_rx_dm, rsp.serial_rx_dp} == rx_hist[RxDelay - 1] &&
            rsp.serial_rx_d == rx_hist[RxDelay - 1][0] &&
            rsp.line_state == rx_hist[RxDelay - 1], "the line at the companion");
      if (rx_hist[RxDelay - 1] != rx_hist[RxDelay]) rx_changes++;
    end
    for (int i = 7; i > 0; i--) rx_hist[i] = rx_hist[i - 1];
    #1ns rx_hist[0] = {line_dm, line_dp};
  end

  // The idle line must not seem to change, whatever the adapter does.
  logic        idle_check = 1'b0;
  logic [1:0]  idle_line = LineStateJ;
  initial forever begin
    @(negedge clk);
    check(!idle_check || (rsp.line_state == idle_line &&
                          {rsp.serial_rx_dm, rsp.serial_rx_dp} == idle_line &&
                          rsp.serial_rx_d == idle_line[0]), "the idle line stays");
  end

  task automatic companion_send(int unsigned bits);
    for (int unsigned i = 0; i < bits; i++) begin
      req.serial_tx_oe  = 1'b1;
      req.serial_tx_d   = 1'($urandom);
      req.serial_tx_se0 = ($urandom_range(7) == 0);
      repeat (5) @(negedge clk);
    end
    // J ends a packet
    req.serial_tx_d   = 1'b1;
    req.serial_tx_se0 = 1'b0;
    repeat (5) @(negedge clk);
    req.serial_tx_oe  = 1'b0;
  endtask

  task automatic device_send(int unsigned bits);
    for (int unsigned i = 0; i < bits; i++) begin
      dev_drive        = 1'b1;
      {dev_dm, dev_dp} = 2'($urandom_range(2));
      repeat (5) @(negedge clk);
    end
    {dev_dm, dev_dp} = LineStateJ;
    repeat (5) @(negedge clk);
    dev_drive = 1'b0;
  endtask

  task automatic access(logic we, logic [5:0] addr, logic [7:0] wdata);
    int unsigned waited;
    waited    = 0;
    reg_we    = we;
    reg_addr  = addr;
    reg_wdata = wdata;
    reg_req   = 1'b1;
    @(negedge clk);
    reg_req   = 1'b0;
    while (!reg_done && waited < 1000) begin
      @(negedge clk);
      waited++;
    end
    check(waited < 1000, "a register access ends");
  endtask

  // Whether the PHY's registers are what the client asks for
  function automatic logic controls_match();
    return u_phy.regs_q[UlpiRegFuncCtrl] == {1'b0, req.suspend_n, 1'b0, req.op_mode,
                                             req.term_select, req.xcvr_select} &&
           u_phy.regs_q[UlpiRegOtgCtrl] == {1'b0, {2{req.drv_vbus}}, 2'b00, req.dm_pulldown,
                                            req.dp_pulldown, 1'b0} &&
           u_phy.regs_q[UlpiRegIfcCtrl] == {7'h04, serial} &&
           u_phy.regs_q[UlpiRegIntEnRise] == {7'h01, !req.serial_en} &&
           u_phy.regs_q[UlpiRegIntEnFall] == {7'h01, !req.serial_en};
  endfunction

  task automatic start();
    repeat (5) @(negedge clk_bus);
    rst_n = 1'b1;
    while (!rst_usb_n) @(negedge clk_bus);
    check(running && phy_rst_n, "the PHY's clock runs");
    repeat (300) @(negedge clk);
    check(controls_match(), "the controls at the start");
  endtask

  task automatic enter();
    req.serial_en = 1'b1;
    repeat (MaxAway) @(negedge clk);
    check(serial && controls_match(), "the serial mode, after the controls");
    serial_expected = 1'b1;
  endtask

  task automatic leave();
    serial_expected = 1'b0;
    req.serial_en   = 1'b0;
    repeat (MaxAway) @(negedge clk);
    check(!serial && controls_match(), "the serial mode ends");
  endtask

  logic unused_bits;
  assign unused_bits = ^{rsp.tx_ready, rsp.rx_data, rsp.rx_error, rsp.host_disconnect, rx_aborts,
                         rx_cmds, low_speed, req.tx_valid};

  initial begin
    logic [7:0] value;
    int         entries_before;
    req.xcvr_select = XcvrFull;
    req.term_select = 1'b1;
    req.suspend_n   = 1'b1;
    req.dp_pulldown = 1'b1;
    req.dm_pulldown = 1'b1;
    start();
    check(!cpen && !rsp.vbus_valid, "VBUS off");
    req.drv_vbus = 1'b1;
    repeat (200) @(negedge clk);
    check(cpen && rsp.vbus_valid, "VBUS on, from the CPEN pin");
    access(1'b0, 6'h00, 8'h00);
    check(reg_rdata == 8'h51, "vendor ID, low");
    access(1'b0, 6'h01, 8'h00);
    check(reg_rdata == 8'h04, "vendor ID, high");
    attach = 1'b1;
    repeat (20) @(negedge clk);
    check(rsp.line_state == LineStateJ, "a device's pull-up");

    // The serial mode, with packets in both directions
    enter();
    repeat (40) begin
      tx_check = 1'b1;
      rx_check = 1'b1;
      companion_send($urandom_range(40, 1));
      repeat ($urandom_range(12, 6)) @(negedge clk);
      device_send($urandom_range(40, 1));
      repeat ($urandom_range(12, 6)) @(negedge clk);
    end
    rx_check = 1'b0;
    check(entries == 1, "one stay in the serial mode");

    // Register accesses while the companion has the line. Its packets are not cut.
    idle_line = LineStateJ;
    repeat (40) begin
      value          = 8'($urandom);
      entries_before = entries;
      fork
        companion_send($urandom_range(40, 1));
        begin
          repeat ($urandom_range(20, 1)) @(negedge clk);
          access(1'b1, 6'h16, value);
        end
      join
      idle_check = (rsp.line_state == LineStateJ);
      repeat (MaxAway) @(negedge clk);
      idle_check = 1'b1;
      if ($urandom_range(1) == 1) abort_req++;
      access(1'b0, 6'h16, 8'h00);
      check(reg_rdata == value, "a register reads back what was written");
      repeat (MaxAway) @(negedge clk);
      idle_check = 1'b0;
      check(serial && entries > entries_before, "back in the serial mode");
    end

    // Other controls: the low-speed transceiver, and a low-speed device
    idle_check      = 1'b1;
    req.xcvr_select = XcvrLow;
    repeat (MaxAway) @(negedge clk);
    check(serial && low_speed && controls_match(), "a control in the serial mode");
    idle_check = 1'b0;
    attach     = 1'b0;
    repeat (10) @(negedge clk);
    check(rsp.line_state == LineStateSe0 && serial, "the device has gone");
    low_attach = 1'b1;
    repeat (10) @(negedge clk);
    check(rsp.line_state == LineStateK && serial, "a low-speed device");
    idle_line  = LineStateK;
    idle_check = 1'b1;

    // VBUS fails and comes back, and is switched off and on.
    repeat (10) begin
      vbus_fault = 1'b1;
      repeat (200) @(negedge clk);
      check(serial && !rsp.vbus_valid && cpen, "a VBUS fault in the serial mode");
      vbus_fault = 1'b0;
      repeat (200) @(negedge clk);
      check(serial && rsp.vbus_valid, "VBUS back in the serial mode");
      req.drv_vbus = 1'b0;
      repeat (200) @(negedge clk);
      check(serial && !rsp.vbus_valid && !cpen, "VBUS off in the serial mode");
      req.drv_vbus = 1'b1;
      repeat (200) @(negedge clk);
      check(serial && rsp.vbus_valid && cpen, "VBUS on in the serial mode");
    end
    // An interrupt that stays must not keep the adapter out of the serial mode.
    entries_before = entries;
    force_int      = 1'b1;
    repeat (500) @(negedge clk);
    check(serial && entries == entries_before + 1, "one exit for an interrupt that stays");
    force_int = 1'b0;
    // VBUS changes just as the PHY enters the serial mode, so that INT is high from the start.
    repeat (10) begin
      fork
        access(1'b1, 6'h16, 8'h00);
        begin
          while (u_phy.state_q != u_phy.MSerEnter) @(negedge clk);
          vbus_fault = !vbus_fault;
          vbus       = !vbus;
        end
      join
      repeat (200) @(negedge clk);
      check(serial && rsp.vbus_valid == vbus, "VBUS changed at the start of a stay");
      // And once more in the entry that follows its report
      vbus_fault = !vbus_fault;
      while (u_phy.state_q != u_phy.MSerEnter) @(negedge clk);
      vbus_fault = !vbus_fault;
      vbus       = !vbus;
      repeat (200) @(negedge clk);
      check(serial && rsp.vbus_valid == vbus, "VBUS changed twice");
    end
    // An RX CMD comes before the mode.
    repeat (20) begin
      repeat ($urandom_range(20, 1)) @(negedge clk);
      // One is what a PHY could send. After more, the adapter must only recover.
      rx_cmd_len = ($urandom_range(1) == 0) ? 1 : $urandom_range(6, 2);
      idle_check = (rx_cmd_len == 1);
      rx_cmds_wanted++;
      fork
        access(1'b1, 6'h16, 8'h00);
        begin
          // VBUS changes too late for the last look at it, and too early for INT.
          while (u_phy.state_d != u_phy.MSerEnter) @(negedge clk);
          vbus_fault = !vbus_fault;
          vbus       = !vbus;
        end
      join
      repeat (3 * MaxAway) @(negedge clk);
      check(serial && dir, "the serial mode after an RX CMD");
      check(rsp.line_state == LineStateK && rsp.vbus_valid == vbus, "the state after that RX CMD");
    end
    check(rx_cmds_first == 20, "RX CMDs before the mode");
    idle_check = 1'b0;
    check(max_away > 5 && max_away <= MaxAway, $sformatf("away for %0d cycles", max_away));

    // Back to the controller, at once, also in a companion's packet
    repeat (10) begin
      fork
        companion_send(4);
        begin
          repeat ($urandom_range(15, 1)) @(negedge clk);
          tx_check = 1'b0;
          leave();
        end
      join
      check(rsp.line_state == LineStateK && rsp.vbus_valid, "the state after the serial mode");
      low_attach = 1'b0;
      repeat (20) @(negedge clk);
      check(rsp.line_state == LineStateSe0, "RX CMDs work again");
      low_attach = 1'b1;
      repeat (20) @(negedge clk);
      enter();
    end

    // The PHY is reset in the serial mode.
    serial_expected = 1'b0;
    req.phy_reset   = 1'b1;
    repeat (20) @(negedge clk_bus);
    check(!phy_rst_n && !rst_usb_n, "the PHY in reset");
    req.phy_reset = 1'b0;
    // VBUS changes just as the PHY enters the mode, here for the first time after a reset.
    while (u_phy.state_q != u_phy.MSerEnter) @(negedge clk);
    vbus_fault = vbus;
    vbus       = !vbus;
    repeat (500) @(negedge clk);
    check(serial && controls_match() && rsp.vbus_valid == vbus, "all back after the PHY's reset");
    vbus_fault = 1'b0;
    repeat (200) @(negedge clk);
    check(serial && rsp.vbus_valid, "VBUS after the PHY's reset");

    $display("%0d bits sent, %0d changes received, %0d stays, %0d cycles away, %0d aborts", tx_bits,
             rx_changes, entries, max_away, tx_aborts);
    check(tx_bits > 1000 && rx_changes > 500 && tx_aborts > 5, "the test exercises the adapter");
    check(phy_errors == 0, "the model finds no error");
    if (errors == 0) $display("PASS usb_ehci_ulpi_serial_tb");
    else $display("FAIL usb_ehci_ulpi_serial_tb: %0d errors", errors);
    $finish;
  end

  // A test that never ends
  initial begin
    #20ms;
    $display("FAIL usb_ehci_ulpi_serial_tb: timeout");
    $finish;
  end

endmodule
