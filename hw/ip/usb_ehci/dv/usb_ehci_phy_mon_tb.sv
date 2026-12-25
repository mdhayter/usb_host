// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Test of usb_ehci_phy_mon (run.sh runs it): the PHY's clock starts, stops with and without a
// reason, and comes back, at several bus clock rates.

module usb_ehci_phy_mon_tb;

  logic        clk = 1'b0;
  logic        clk_usb = 1'b0;
  logic        rst_n, rst_chip_usb_n, usb_on, phy_reset, low_power;
  logic        running, lost, rst_usb_n, phy_rst_n;
  int unsigned bus_half;  // half a period of the bus clock in units of 0.5 ns
  int unsigned lost_cnt;
  int unsigned resets_cnt;  // falls of rst_usb_n
  int unsigned failures;

  usb_ehci_phy_mon dut (
    .clk_i        (clk),
    .rst_ni       (rst_n),
    .clk_usb_i    (clk_usb),
    .rst_usb_ni   (rst_chip_usb_n),
    .scan_rst_ni  (1'b1),
    .scanmode_i   (prim_mubi_pkg::MuBi4False),
    .phy_reset_i  (phy_reset),
    .clk_running_o(running),
    .lost_o       (lost),
    .low_power_i  (low_power),
    .rst_usb_no   (rst_usb_n),
    .phy_rst_no   (phy_rst_n)
  );

  initial begin
    bus_half = 20;
    forever begin
      repeat (bus_half) #500ps;
      clk = !clk;
    end
  end

  initial begin
    forever begin
      #8333ps clk_usb = usb_on && !clk_usb;
    end
  end

  always @(posedge clk) begin
    if (lost) begin
      lost_cnt <= lost_cnt + 1;
    end
  end

  // The reset ends at an edge of the PHY's clock.
  realtime usb_edge;
  always @(posedge clk_usb) begin
    usb_edge <= $realtime;
  end
  always @(posedge rst_usb_n) begin
    #1ps check($realtime - usb_edge < 10ps, "the reset ends with the PHY's clock");
  end
  always @(negedge rst_usb_n) begin
    resets_cnt <= resets_cnt + 1;
  end

  function automatic void check(logic ok, string what);
    if (!ok) begin
      $display("ERROR: %s (bus clock period %0d ns)", what, bus_half);
      failures++;
    end
  endfunction

  task automatic expect_state(logic run, logic rst, int unsigned losses, string what);
    check(running == run, $sformatf("%s: clock running is %b", what, running));
    check(rst_usb_n == rst, $sformatf("%s: reset is %b", what, rst_usb_n));
    check(lost_cnt == losses, $sformatf("%s: lost %0d times", what, lost_cnt));
  endtask

  // Long enough for the monitor to see a change at this bus clock.
  task automatic settle();
    #2us;
    repeat (150) @(posedge clk);
    #1us;
  endtask

  task automatic run_rate(int unsigned half);
    int unsigned resets;
    bus_half       = half;
    rst_n          = 1'b0;
    rst_chip_usb_n = 1'b1;
    usb_on         = 1'b0;
    phy_reset      = 1'b0;
    low_power      = 1'b0;
    #100ns;
    check(!phy_rst_n && !rst_usb_n, "everything in reset");
    lost_cnt = 0;
    rst_n    = 1'b1;
    settle();
    check(phy_rst_n, "the PHY out of reset");
    expect_state(1'b0, 1'b0, 0, "no clock yet");
    usb_on = 1'b1;
    settle();
    expect_state(1'b1, 1'b1, 0, "clock started");
    resets = resets_cnt;
    #20us;
    expect_state(1'b1, 1'b1, 0, "clock stays");
    check(resets_cnt == resets, "no reset while the clock runs");

    // The chip's reset of this domain is not a loss of the PHY.
    rst_chip_usb_n = 1'b0;
    settle();
    expect_state(1'b1, 1'b0, 0, "the chip's reset");
    rst_chip_usb_n = 1'b1;
    settle();
    expect_state(1'b1, 1'b1, 0, "after the chip's reset");
    resets = resets_cnt;

    // Low power mode, which keeps the logic's state
    low_power = 1'b1;
    #300ns usb_on = 1'b0;
    settle();
    expect_state(1'b0, 1'b1, 0, "low power mode");
    low_power = 1'b0;
    settle();
    expect_state(1'b0, 1'b1, 0, "leaving low power mode, no clock yet");
    usb_on = 1'b1;
    settle();
    expect_state(1'b1, 1'b1, 0, "clock back after low power mode");
    check(resets_cnt == resets, "no reset in low power mode");

    // Software holds the PHY in reset, and its clock stops.
    @(negedge clk);
    phy_reset = 1'b1;
    repeat (2) @(negedge clk);
    check(!phy_rst_n && !rst_usb_n, "software's reset reaches the PHY and the logic");
    usb_on = 1'b0;
    settle();
    expect_state(1'b0, 1'b0, 0, "PHY in reset");
    phy_reset = 1'b0;
    settle();
    check(phy_rst_n, "the PHY out of software's reset");
    expect_state(1'b0, 1'b0, 0, "out of reset, no clock yet");
    usb_on = 1'b1;
    settle();
    expect_state(1'b1, 1'b1, 0, "clock back after a reset");

    // A reset that ends before the monitor could see the clock stop
    @(negedge clk);
    phy_reset = 1'b1;
    #300ns usb_on = 1'b0;
    #1us;
    @(negedge clk);
    phy_reset = 1'b0;
    repeat (2) @(negedge clk);
    check(!running, "no clock right after a short reset");
    settle();
    expect_state(1'b0, 1'b0, 0, "after a short reset, no clock yet");
    usb_on = 1'b1;
    settle();
    expect_state(1'b1, 1'b1, 0, "clock back after a short reset");

    // The clock stops for no reason.
    usb_on = 1'b0;
    settle();
    expect_state(1'b0, 1'b0, 1, "clock lost");
    usb_on = 1'b1;
    settle();
    expect_state(1'b1, 1'b1, 1, "clock back after the loss");

    // A few edges of a clock that is not there yet
    usb_on = 1'b0;
    settle();
    usb_on = 1'b1;
    #300ns usb_on = 1'b0;
    settle();
    expect_state(1'b0, 1'b0, 2, "a clock of 300 ns");
    usb_on = 1'b1;
    settle();
    expect_state(1'b1, 1'b1, 2, "clock back at last");
  endtask

  initial begin
    failures   = 0;
    lost_cnt   = 0;
    resets_cnt = 0;
    run_rate(20);  // 50 MHz
    run_rate(100);  // 10 MHz
    run_rate(41);  // 24 MHz
    run_rate(16);  // 62.5 MHz
    run_rate(10);  // 100 MHz
    run_rate(5);  // 200 MHz
    if (failures == 0) begin
      $display("PASS usb_ehci_phy_mon_tb");
    end else begin
      $display("FAIL usb_ehci_phy_mon_tb: %0d failures", failures);
    end
    $finish;
  end

endmodule
