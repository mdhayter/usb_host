// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Test of the UTMI+ device model that the other unit tests use (run.sh). At each speed: attach, bus
// reset with the chirps at high speed, packets of random lengths in both directions, the keep-alive
// at low speed, and detach. Then a host that breaks the rules, which the model must report.
// Prints PASS or FAIL.

module usb_ehci_utmi_device_tb;
  import usb_ehci_pkg::*;

  localparam int unsigned NumPackets = 40;

  logic        clk;
  logic        rst_n = 1'b0;
  utmi_req_t   req;
  utmi_rsp_t   rsp;
  logic        attach = 1'b0;
  usb_speed_e  speed = SpeedFull;
  logic        stall = 1'b0;
  logic        host_busy, host_pkt, dev_busy, high_speed;
  logic        dev_send = 1'b0;
  logic        dev_err = 1'b0;
  int unsigned host_len, host_gap, resets, keep_alives, broken_rules;
  int unsigned dev_len = 0;
  int unsigned errors = 0;

  initial begin
    clk = 1'b0;
    forever #5 clk = !clk;
  end

  usb_ehci_utmi_device u_device (
    .clk_i        (clk),
    .rst_ni       (rst_n),
    .utmi_req_i   (req),
    .utmi_rsp_o   (rsp),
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

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      $display("ERROR: %s (%s)", what, speed.name());
    end
  endtask

  // Sends n random bytes after the identifier pid.
  task automatic host_send(pid_e pid, int unsigned n);
    logic [7:0] bytes [1100];
    logic       taken;
    logic       seen;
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
    if (req.xcvr_select == XcvrLow && pid == PidSof) return;
    check(host_busy, "the host's packet is on the line");
    seen = 1'b0;
    for (int unsigned i = 0; i < 1000 && !seen; i++) begin
      @(negedge clk);
      seen = host_pkt;
    end
    check(seen && host_len == n + 1, $sformatf("host packet of %0d bytes arrives", n + 1));
    for (int unsigned i = 0; i <= n; i++) begin
      if (u_device.host_data[i] != bytes[i]) begin
        check(1'b0, $sformatf("byte %0d of the host's packet", i));
        break;
      end
    end
  endtask

  // The device sends n random bytes, with or without a receive error.
  task automatic device_send(int unsigned n, logic err);
    int unsigned got;
    logic        saw_err;
    got = 0;
    saw_err = 1'b0;
    for (int unsigned i = 0; i < n; i++) u_device.dev_data[i] = 8'($urandom);
    dev_len  = n;
    dev_err  = err;
    dev_send = 1'b1;
    @(negedge clk);
    dev_send = 1'b0;
    while (dev_busy) begin
      if (rsp.rx_valid) begin
        check(rsp.rx_active && rsp.rx_data == u_device.dev_data[got], "byte received");
        got++;
      end
      saw_err |= rsp.rx_error;
      @(negedge clk);
    end
    check(got == n && saw_err == err, $sformatf("device packet of %0d bytes, error %0d", n, err));
  endtask

  // A bus reset. A device that chirps gets four pairs of K and J.
  task automatic bus_reset();
    int unsigned resets_before;
    resets_before   = resets;
    req.xcvr_select = XcvrHigh;
    req.term_select = 1'b0;
    req.op_mode     = OpModeRaw;
    repeat (200) @(negedge clk);
    check(resets == resets_before + 1, "the device sees the reset");
    if (speed == SpeedHigh) begin
      check(rsp.line_state == LineStateK, "the device chirps");
      while (rsp.line_state == LineStateK) @(negedge clk);
      req.tx_valid = 1'b1;
      for (int unsigned i = 0; i < 8; i++) begin
        req.tx_data = i[0] ? 8'hff : 8'h00;
        #1;
        check(rsp.line_state == (i[0] ? LineStateJ : LineStateK) || i == 0, "the host's chirp");
        repeat (3000) @(negedge clk);
      end
      req.tx_valid = 1'b0;
    end else begin
      repeat (1000) @(negedge clk);
      check(rsp.line_state == LineStateSe0, "no chirp");
    end
    repeat (100) @(negedge clk);
    req.op_mode = OpModeNormal;
    if (speed != SpeedHigh) begin
      req.xcvr_select = (speed == SpeedLow) ? XcvrLow : XcvrFull;
      req.term_select = 1'b1;
    end
    repeat (10) @(negedge clk);
    check(high_speed == (speed == SpeedHigh), "speed after the reset");
  endtask

  logic unused_bits;
  assign unused_bits = ^{rsp.serial_rx_dp, rsp.serial_rx_dm, rsp.serial_rx_d, rsp.tx_lost};

  initial begin
    int unsigned ka_before;
    usb_speed_e  speeds [3];
    int unsigned max_len [3];
    speeds  = '{SpeedFull, SpeedLow, SpeedHigh};
    max_len = '{66, 10, 1026};  // after the identifier
    req             = '0;
    req.xcvr_select = XcvrFull;
    req.term_select = 1'b1;
    req.drv_vbus    = 1'b1;
    repeat (5) @(negedge clk);
    rst_n = 1'b1;
    repeat (200) @(negedge clk);
    check(rsp.vbus_valid && rsp.line_state == LineStateSe0, "nothing attached");

    foreach (speeds[s]) begin
      speed           = speeds[s];
      req.xcvr_select = XcvrFull;
      req.term_select = 1'b1;
      attach          = 1'b1;
      repeat (5) @(negedge clk);
      check(rsp.line_state == (speed == SpeedLow ? LineStateK : LineStateJ), "pull-up");
      bus_reset();
      for (int unsigned i = 0; i < NumPackets; i++) begin
        stall = (i >= NumPackets / 2);
        host_send(PidData0, $urandom_range(max_len[s]));
        repeat (speed == SpeedLow ? 100 : 20) @(negedge clk);
        device_send($urandom_range(speed == SpeedLow ? 11 : 67, 1), i % 8 == 7);
        repeat (speed == SpeedLow ? 100 : 20) @(negedge clk);
      end
      stall = 1'b0;
      if (speed == SpeedLow) begin
        ka_before = keep_alives;
        host_send(PidSof, 0);
        repeat (200) @(negedge clk);
        check(keep_alives == ka_before + 1, "keep-alive");
      end
      check(broken_rules == 0, "a correct host breaks no rule");
      attach = 1'b0;
      repeat (20) @(negedge clk);
      if (speed == SpeedHigh) begin
        check(!rsp.host_disconnect, "no disconnect before an SOF");
        host_send(PidSof, 2);
        repeat (20) @(negedge clk);
        check(rsp.host_disconnect, "disconnect in the SOF");
      end
      check(rsp.line_state == LineStateSe0, "detached");
    end

    // A device at high speed that sees nothing goes back to full speed.
    speed           = SpeedHigh;
    req.xcvr_select = XcvrFull;
    req.term_select = 1'b1;
    attach          = 1'b1;
    repeat (200) @(negedge clk);
    bus_reset();
    repeat (181_000) @(negedge clk);
    check(!high_speed, "back to full speed after 3 ms");
    // At full speed: a gap that is too short, and the wrong transceiver.
    req.xcvr_select = XcvrFull;
    req.term_select = 1'b1;
    repeat (100) @(negedge clk);
    host_send(PidData0, 2);
    check(host_gap >= 100, "gap before the packet");
    host_send(PidData0, 2);
    check(broken_rules == 1, "a short gap is reported");
    repeat (100) @(negedge clk);
    req.xcvr_select = XcvrLow;
    host_send(PidData0, 2);
    check(broken_rules == 2, "the wrong speed is reported");

    // Suspended with the full-speed pull-up, and a K that ends with the high-speed terminations
    req.xcvr_select = XcvrFull;
    repeat (181_000) @(negedge clk);
    check(u_device.suspended && rsp.line_state == LineStateJ, "suspended after 3 ms");
    u_device.wake = 1'b1;
    repeat (2) @(negedge clk);
    check(rsp.line_state == LineStateK, "the device's resume");
    u_device.wake = 1'b0;
    req.op_mode  = OpModeRaw;
    req.tx_data  = 8'h00;
    req.tx_valid = 1'b1;
    repeat (1000) @(negedge clk);
    check(rsp.line_state == LineStateK && !high_speed, "the host's resume");
    req.tx_valid    = 1'b0;
    req.op_mode     = OpModeNormal;
    req.xcvr_select = XcvrHigh;
    req.term_select = 1'b0;
    repeat (5) @(negedge clk);
    check(high_speed && !u_device.suspended && u_device.resumes == 1, "high speed again");
    check(broken_rules == 2, "nothing wrong with it");

    if (errors == 0) $display("PASS usb_ehci_utmi_device_tb");
    else $display("FAIL usb_ehci_utmi_device_tb: %0d errors", errors);
    $finish;
  end

endmodule
