// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Test of the UTMI+ to ULPI adapter with a ULPI PHY and a device behind it (run.sh). The test is
// the UTMI+ client. It checks that:
// - the PHY's registers follow the control signals, from the start and before each packet;
// - packets arrive whole in both directions at every speed, with other registers read and written
//   at the same time and a PHY that takes the bus at random;
// - two packets of the host at high speed have the gap that USB asks for;
// - a packet that the PHY breaks off, or never takes, is reported, and the next one arrives.
// Prints PASS or FAIL.

module usb_ehci_ulpi_tb;
  import usb_ehci_pkg::*;

  localparam int unsigned NumPackets = 60;
  // A register that the adapter leaves alone

  logic        clk;
  logic        rst_n = 1'b0;
  utmi_req_t   req, phy_req;
  utmi_rsp_t   rsp, phy_rsp;
  logic        reg_req = 1'b0;
  logic        reg_we = 1'b0;
  logic [7:0]  reg_addr = '0;
  logic [7:0]  reg_wdata = '0;
  logic        reg_done;
  logic [7:0]  reg_rdata;
  logic        dir, nxt, stp;
  logic [7:0]  link_oe;
  logic [7:0]  link_data, phy_data;
  logic        noise = 1'b0;
  logic        break_packet = 1'b0;
  logic        dead = 1'b0;
  logic        attach = 1'b0;
  logic        stall = 1'b0;
  usb_speed_e  speed = SpeedFull;
  logic        host_busy, host_pkt, dev_busy, high_speed;
  logic        dev_send = 1'b0;
  logic        dev_err = 1'b0;
  int unsigned host_len, host_gap, resets, keep_alives, broken_rules;
  int unsigned phy_resets, rx_cmds, interrupted, bus_errors;
  int unsigned dev_len = 0;
  int unsigned errors = 0;
  int unsigned lost;
  int unsigned lost_before = 0;
  int unsigned accesses = 0;
  logic        access_en = 1'b0;
  logic [7:0]  bytes [1100];  // the last packet given to the adapter

  initial begin
    clk = 1'b0;
    forever #5 clk = !clk;
  end

  usb_ehci_ulpi u_dut (
    .clk_i         (clk),
    .rst_ni        (rst_n),
    .utmi_req_i    (req),
    .utmi_rsp_o    (rsp),
    .reg_req_i     (reg_req),
    .reg_we_i      (reg_we),
    .reg_addr_i    (reg_addr),
    .reg_wdata_i   (reg_wdata),
    .reg_done_o    (reg_done),
    .reg_rdata_o   (reg_rdata),
    .ulpi_dir_i    (dir),
    .ulpi_nxt_i    (nxt),
    .ulpi_data_i   (phy_data),
    .ulpi_data_o   (link_data),
    .ulpi_data_oe_o(link_oe),
    .ulpi_stp_o    (stp)
  );

  usb_ehci_ulpi_phy u_phy (
    .clk_i         (clk),
    .rst_ni        (rst_n),
    .ulpi_dir_o    (dir),
    .ulpi_nxt_o    (nxt),
    .ulpi_stp_i    (stp),
    .ulpi_data_i   (link_data),
    .ulpi_data_oe_i(link_oe[7]),
    .ulpi_data_o   (phy_data),
    .utmi_req_o    (phy_req),
    .utmi_rsp_i    (always_on ? on_rsp : phy_rsp),
    .host_busy_i   (host_busy),
    .noise_i       (noise),
    .break_i       (break_packet),
    .dead_i        (dead),
    .resets_o      (phy_resets),
    .rx_cmds_o     (rx_cmds),
    .interrupted_o (interrupted),
    .errors_o      (bus_errors)
  );

  // The device model has no supply that is always on.
  logic      always_on = 1'b0;
  utmi_rsp_t on_rsp;
  always_comb begin
    on_rsp            = '0;
    on_rsp.vbus_valid = 1'b1;
    on_rsp.line_state = LineStateJ;
  end

  usb_ehci_utmi_device u_device (
    .clk_i        (clk),
    .rst_ni       (rst_n),
    .utmi_req_i   (phy_req),
    .utmi_rsp_o   (phy_rsp),
    .attach_i     (attach),
    .speed_i      (speed),
    .stall_i      (stall),
    .host_busy_o  (host_busy),
    .host_pkt_o   (host_pkt),
    .host_len_o   (host_len),
    .host_gap_o   (host_gap),
    .dev_send_i   (dev_send),
    .dev_len_i    (dev_len),
    .dev_err_i    (dev_err),
    .dev_busy_o   (dev_busy),
    .high_speed_o (high_speed),
    .resets_o     (resets),
    .keep_alives_o(keep_alives),
    .errors_o     (broken_rules)
  );

  always @(negedge clk) check(link_oe == 8'h00 || link_oe == 8'hff, "all of the bus or none");

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) lost <= 0;
    else if (rsp.tx_lost) lost <= lost + 1;
  end

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      $display("ERROR: %s (%s)", what, speed.name());
    end
  endtask

  // Whether the PHY's control signals are those that the client asks for
  function automatic logic controls_match();
    return phy_req.xcvr_select == req.xcvr_select && phy_req.term_select == req.term_select &&
           phy_req.op_mode == req.op_mode && phy_req.dp_pulldown == req.dp_pulldown &&
           phy_req.dm_pulldown == req.dm_pulldown && phy_req.suspend_n == req.suspend_n &&
           phy_req.drv_vbus == req.drv_vbus && u_phy.regs[8'(UlpiRegOtgCtrl)][6] == req.drv_vbus &&
           u_phy.regs[8'(UlpiRegIfcCtrl)] == 8'h08 && u_phy.regs[8'(UlpiRegIntEnRise)] == 8'h03 &&
           u_phy.regs[8'(UlpiRegIntEnFall)] == 8'h03;
  endfunction

  // Gap after the last packet on the line
  task automatic wait_gap();
    while (host_busy || dev_busy) @(negedge clk);
    if (req.xcvr_select == XcvrHigh) repeat (20) @(negedge clk);
    else if (req.xcvr_select == XcvrFull) repeat (15) @(negedge clk);
    else repeat (100) @(negedge clk);
  endtask

  // Gives a packet of n random bytes after the identifier pid to the adapter.
  task automatic give_packet(pid_e pid, int unsigned n);
    logic taken;
    bytes[0] = pid_byte(pid);
    for (int unsigned i = 1; i <= n; i++) bytes[i] = 8'($urandom);
    @(negedge clk);
    req.tx_valid = 1'b1;
    for (int unsigned i = 0; i <= n; ) begin
      req.tx_data = bytes[i];
      #1;
      taken = rsp.tx_ready;
      @(negedge clk);
      if (taken) i++;
    end
    req.tx_valid = 1'b0;
  endtask

  task automatic host_send(pid_e pid, int unsigned n);
    logic       seen, matched, started;
    seen    = 1'b0;
    matched = 1'b0;
    started = 1'b0;
    fork
      give_packet(pid, n);
      while (!seen) begin
        @(negedge clk);
        if (host_busy && !started) begin
          started = 1'b1;
          matched = controls_match();
        end
        seen = host_pkt || (started && !host_busy);
      end
    join
    check(matched, "the controls are written before the packet");
    if (req.xcvr_select == XcvrLow && pid == PidSof) return;
    check(host_len == n + 1, $sformatf("host packet of %0d bytes has %0d", n + 1, host_len));
    for (int unsigned i = 0; i <= n; i++) begin
      if (u_device.host_data[i] != bytes[i]) begin
        check(1'b0, $sformatf("byte %0d of the host's packet", i));
        break;
      end
    end
  endtask

  // An ACK, and after it at once a data packet of n bytes
  task automatic host_send_two(int unsigned n);
    fork
      begin
        give_packet(PidAck, 0);
        give_packet(PidData0, n);
      end
      begin
        while (!host_pkt) @(negedge clk);
        check(host_len == 1 && u_device.host_data[0] == pid_byte(PidAck), "the first of two");
        @(negedge clk);
        while (!host_pkt) @(negedge clk);
        check(host_len == n + 1, $sformatf("the second of two has %0d bytes", host_len));
        for (int unsigned i = 0; i <= n; i++) begin
          check(u_device.host_data[i] == bytes[i], "a byte of the second of two");
        end
      end
    join
    check(host_gap >= 11 && host_gap <= 40, $sformatf("gap of %0d cycles", host_gap));
  endtask

  // The device sends n random bytes, with or without a receive error.
  task automatic device_send(int unsigned n, logic err);
    int unsigned got, idle;
    logic        saw_err, active;
    got     = 0;
    idle    = 0;
    saw_err = 1'b0;
    active  = 1'b0;
    for (int unsigned i = 0; i < n; i++) u_device.dev_data[i] = 8'($urandom);
    dev_len  = n;
    dev_err  = err;
    dev_send = 1'b1;
    @(negedge clk);
    dev_send = 1'b0;
    // Until rx_active has been low for a while after the packet
    while (idle < 8) begin
      idle = (dev_busy || rsp.rx_active) ? 0 : idle + 1;
      if (rsp.rx_active && !active) check(got == 0, "one packet, not two");
      active = rsp.rx_active;
      if (rsp.rx_valid) begin
        check(rsp.rx_active && rsp.rx_data == u_device.dev_data[got],
              $sformatf("byte %0d received: 0x%02x", got, rsp.rx_data));
        got++;
      end
      saw_err |= rsp.rx_error;
      @(negedge clk);
    end
    check(got == n && saw_err == err,
          $sformatf("device packet of %0d bytes, error %0d: %0d, %0d", n, err, got, saw_err));
  endtask

  // A bus reset. A device that chirps gets four pairs of K and J.
  task automatic bus_reset();
    logic        taken;
    int unsigned resets_before;
    resets_before   = resets;
    req.xcvr_select = XcvrHigh;
    req.term_select = 1'b0;
    req.op_mode     = OpModeRaw;
    repeat (300) @(negedge clk);
    if (speed == SpeedHigh) begin
      check(rsp.line_state == LineStateK, "the device's chirp shows");
      while (rsp.line_state == LineStateK) @(negedge clk);
      req.tx_valid = 1'b1;
      for (int unsigned i = 0; i < 24_000; ) begin
        req.tx_data = ((i / 3000) % 2 == 1) ? 8'hff : 8'h00;
        #1;
        taken = rsp.tx_ready;
        @(negedge clk);
        if (taken) i++;
      end
      req.tx_valid = 1'b0;
      repeat (10) @(negedge clk);
      check(u_device.kj_pairs == 4 && u_device.kj_min == 3000 && u_device.kj_max == 3000,
            $sformatf("the host's chirps: %0d pairs, %0d to %0d cycles", u_device.kj_pairs,
                      u_device.kj_min, u_device.kj_max));
    end
    repeat (100) @(negedge clk);
    req.op_mode = OpModeNormal;
    if (speed != SpeedHigh) begin
      req.xcvr_select = (speed == SpeedLow) ? XcvrLow : XcvrFull;
      req.term_select = 1'b1;
    end
    repeat (100) @(negedge clk);
    check(resets == resets_before + 1, "one reset");
    check(controls_match() && high_speed == (speed == SpeedHigh), "speed after the reset");
    check(rsp.line_state == phy_rsp.line_state, "line state after the reset");
  endtask

  // Other register accesses, while the rest goes on: the scratch register, the vendor's registers
  // from 0x30, and the extended ones. The address 0x2f is the command for those.
  initial begin
    logic [7:0] value, addr;
    forever begin
      repeat ($urandom_range(100, 1)) @(negedge clk);
      if (access_en) begin
        value     = 8'($urandom);
        unique case ($urandom_range(3))
          0:       addr = 8'h16;
          1:       addr = 8'($urandom_range(8'h3f, 8'h2f));
          default: addr = 8'($urandom_range(8'hff, 8'h40));
        endcase
        reg_addr  = addr;
        reg_wdata = value;
        for (int unsigned write = 2; write > 0; write--) begin
          reg_we  = (write == 2);
          reg_req = 1'b1;
          @(negedge clk);
          reg_req = 1'b0;
          while (!reg_done) @(negedge clk);
          accesses++;
          check(u_phy.addr == addr && u_phy.ext_last == (addr >= 8'h40 || addr == 8'h2f),
                $sformatf("the register reached: 0x%x, not 0x%x", u_phy.addr, addr));
        end
        check(reg_rdata == value, "a register reads back what was written");
      end
    end
  end

  logic unused_bits;
  assign unused_bits = ^{rsp.serial_rx_dp, rsp.serial_rx_dm, rsp.serial_rx_d};

  initial begin
    usb_speed_e  speeds [3];
    int unsigned max_len [3];
    speeds  = '{SpeedFull, SpeedLow, SpeedHigh};
    max_len = '{66, 10, 1026};  // after the identifier
    req             = '0;
    req.xcvr_select = XcvrFull;
    req.term_select = 1'b1;
    req.suspend_n   = 1'b1;
    req.dp_pulldown = 1'b1;
    req.dm_pulldown = 1'b1;
    // A device that is there from the start, and a supply that is always on: the PHY reports them
    // once, after its reset.
    always_on = 1'b1;
    repeat (5) @(negedge clk);
    rst_n = 1'b1;
    repeat (300) begin
      @(negedge clk);
      check(!rsp.rx_active && !rsp.rx_valid, "nothing received during the PHY's reset");
      check(!rsp.host_disconnect &&
            {rsp.vbus_valid, rsp.line_state} inside {{1'b0, LineStateSe0}, {1'b1, LineStateJ}},
            "the bus during the PHY's reset is not interpreted");
    end
    check(rsp.vbus_valid && rsp.line_state == LineStateJ, "a device from before the PHY's reset");
    always_on = 1'b0;
    repeat (50) @(negedge clk);
    check(phy_resets == 1, "the PHY is reset once");
    check(controls_match(), "the controls at the start");
    // A signal that changes while the last change is being written
    repeat (200) begin
      req.dp_pulldown = !req.dp_pulldown;
      repeat ($urandom_range(4, 1)) @(negedge clk);
      req.dp_pulldown = !req.dp_pulldown;
      repeat (30) @(negedge clk);
      check(controls_match(), "the controls after two quick changes");
    end
    check(!rsp.vbus_valid, "VBUS off");
    req.drv_vbus = 1'b1;
    repeat (200) @(negedge clk);
    check(controls_match() && rsp.vbus_valid, "VBUS on");

    foreach (speeds[s]) begin
      speed           = speeds[s];
      req.xcvr_select = XcvrFull;
      req.term_select = 1'b1;
      stall           = 1'b0;
      attach          = 1'b1;
      repeat (50) @(negedge clk);
      check(rsp.line_state == (speed == SpeedLow ? LineStateK : LineStateJ), "pull-up");
      bus_reset();
      for (int unsigned i = 0; i < NumPackets; i++) begin
        stall     = i[0];
        noise     = (i >= NumPackets / 3);
        access_en = (i >= 2 * NumPackets / 3);
        wait_gap();
        host_send(PidData0, $urandom_range(max_len[s]));
        wait_gap();
        if (speed == SpeedFull && i % 4 == 3) begin
          // A low-speed packet behind a full-speed hub, and back
          req.xcvr_select = XcvrLowOnFull;
          host_send(PidData0, $urandom_range(8));
          wait_gap();
          req.xcvr_select = XcvrFull;
          host_send(PidSof, 2);
          wait_gap();
        end
        device_send($urandom_range(max_len[s] + 1, 1), i % 8 == 7);
      end
      access_en = 1'b0;
      noise     = 1'b0;
      wait_gap();
      if (speed == SpeedLow) begin
        host_send(PidSof, 0);
        check(keep_alives == 1, "keep-alive");
      end
      check(lost == lost_before, "no packet lost");
      if (speed == SpeedHigh) begin
        // The client leaves no gap, and the first packet has one byte: the adapter keeps the gap.
        noise = 1'b1;
        repeat (100) begin
          wait_gap();
          host_send_two($urandom_range(20));
        end
        noise = 1'b0;
      end

      // The PHY breaks off a packet, and then takes none.
      wait_gap();
      fork
        give_packet(PidData0, 8);
        begin
          while (!host_busy) @(negedge clk);
          while (!nxt) @(negedge clk);
          repeat (4) @(negedge clk);
          break_packet = 1'b1;
          @(negedge clk);
          break_packet = 1'b0;
        end
      join
      repeat (10) @(negedge clk);
      check(lost == lost_before + 1, "a broken packet is reported");
      while (host_busy) @(negedge clk);
      wait_gap();
      host_send(PidData0, 8);
      wait_gap();
      dead = 1'b1;
      give_packet(PidData0, 8);
      repeat (10) @(negedge clk);
      check(lost == lost_before + 2, "a packet that is not taken is reported");
      dead = 1'b0;
      repeat (10) @(negedge clk);
      host_send(PidData0, 8);
      wait_gap();
      lost_before = lost;

      attach = 1'b0;
      repeat (50) @(negedge clk);
      if (speed == SpeedHigh) begin
        check(!rsp.host_disconnect, "no disconnect before an SOF");
        host_send(PidSof, 2);
        repeat (20) @(negedge clk);
        check(rsp.host_disconnect, "disconnect in the SOF");
      end
      check(rsp.line_state == LineStateSe0, "detached");
    end

    $display("%0d RX CMDs, %0d TXCMDs interrupted, %0d register accesses", rx_cmds, interrupted,
             accesses);
    check(interrupted > 50 && accesses > 100, "the test exercises the adapter");
    check(broken_rules == 0 && bus_errors == 0, "no rule broken");
    if (errors == 0) $display("PASS usb_ehci_ulpi_tb");
    else $display("FAIL usb_ehci_ulpi_tb: %0d errors", errors);
    $finish;
  end

endmodule
