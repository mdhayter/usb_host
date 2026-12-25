// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Unit test of usb_ehci_reset (run.sh), with a bus clock from 30 to 250 MHz: USBCMD.HCRESET with
// the DMA busy or not and with the USB clock running or not, and the loss of the USB side. Prints
// PASS or FAIL.

module usb_ehci_reset_tb;
  localparam int unsigned NumDuts = 3;
  localparam realtime BusPeriod [NumDuts] = '{33.3ns, 10.1ns, 4.0ns};
  localparam realtime UsbPeriod = 16.666ns;

  logic [NumDuts-1:0] done = '0;
  int unsigned        dut_errors [NumDuts];

  for (genvar g = 0; g < NumDuts; g++) begin : gen_dut
    logic        clk, clk_usb, usb_clk_on, rst_n, rst_usb_n;
    logic        hc_reset, hc_reset_done, usb_active, dma_stop, dma_idle, rst_bus_n, usb_side_rst_n;
    int unsigned errors;

    initial begin
      clk = 1'b0;
      forever #(BusPeriod[g] / 2) clk = !clk;
    end
    initial begin
      clk_usb = 1'b0;
      forever #(UsbPeriod / 2) clk_usb = usb_clk_on && !clk_usb;
    end

    usb_ehci_reset u_dut (
      .clk_i          (clk),
      .rst_ni         (rst_n),
      .clk_usb_i      (clk_usb),
      .rst_usb_ni     (rst_usb_n),
      .scan_rst_ni    (1'b1),
      .scanmode_i     (prim_mubi_pkg::MuBi4False),
      .hc_reset_i     (hc_reset),
      .hc_reset_done_o(hc_reset_done),
      .usb_active_o   (usb_active),
      .dma_stop_o     (dma_stop),
      .dma_idle_i     (dma_idle),
      .rst_bus_no     (rst_bus_n),
      .rst_usb_no     (usb_side_rst_n)
    );

    task automatic check(logic ok, string what);
      if (!ok) begin
        errors = errors + 1;
        if (errors < 10) $display("ERROR at %0t: %m: %s", $time, what);
      end
    endtask

    // The bus side runs only when the USB side has run for some cycles of clk_usb and is known to.
    int unsigned usb_cycles, dones;
    logic        rst_bus_seen;
    always_ff @(posedge clk_usb or negedge usb_side_rst_n) begin
      if (!usb_side_rst_n) usb_cycles <= 0;
      else usb_cycles <= usb_cycles + 1;
    end
    always_ff @(negedge clk or negedge rst_n) begin
      if (!rst_n) begin
        rst_bus_seen <= 1'b0;
      end else begin
        rst_bus_seen <= rst_bus_n;
        if (rst_bus_n && !rst_bus_seen) begin
          check(usb_cycles >= 1, "the USB side is out of reset first");
        end
        if (!rst_bus_n && rst_bus_seen) check(dma_idle, "the DMA has finished");
      end
    end

    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) dones <= 0;
      else dones <= dones + 32'(hc_reset_done);
    end

    // HCRESET, with the DMA busy for some cycles first
    task automatic test_hc_reset(int unsigned busy, logic usb_on);
      int unsigned cycles;
      int unsigned dones_before;
      dones_before = dones;
      dma_idle     = (busy == 0);
      hc_reset     = 1'b1;
      #1ns;
      for (int unsigned i = 0; i < busy; i++) begin
        @(negedge clk);
        check(rst_bus_n == usb_on && usb_side_rst_n == usb_on, "nothing before the DMA is idle");
        check(dma_stop, "no new burst");
      end
      dma_idle = 1'b1;
      cycles   = 0;
      while (!hc_reset_done && cycles < 100) begin
        @(negedge clk);
        cycles = cycles + 1;
        if (cycles == 8) check(!rst_bus_n && !usb_side_rst_n, "both in reset");
      end
      check(cycles < 50, "HCRESET ends");
      // As usb_ehci_regs does
      @(posedge clk);
      #1ns;
      hc_reset = 1'b0;
      repeat (10) @(negedge clk);
      check(dones == dones_before + 1, "one pulse");
      check(rst_bus_n == usb_on && usb_side_rst_n == usb_on, "it runs again");
      check(dma_stop == !usb_on, "new bursts");
    endtask

    initial begin
      errors     = 0;
      rst_n      = 1'b0;
      rst_usb_n  = 1'b0;
      usb_clk_on = 1'b1;
      hc_reset   = 1'b0;
      dma_idle   = 1'b0;
      repeat (5) @(negedge clk);
      check(!rst_bus_n && !usb_side_rst_n && !usb_active, "all in reset");
      rst_n = 1'b1;
      repeat (60) @(negedge clk);
      check(!rst_bus_n && !usb_side_rst_n && !usb_active, "waiting for the USB side");
      dma_idle  = 1'b1;
      rst_usb_n = 1'b1;
      repeat (60) @(negedge clk);
      check(rst_bus_n && usb_side_rst_n && usb_active && !dma_stop, "running");
      for (int unsigned i = 0; i < 20; i++) test_hc_reset(i, 1'b1);

      // The USB side is lost during a burst, for a short or a long time.
      for (int unsigned i = 4; i < 100; i += 5) begin
        dma_idle  = 1'b0;
        rst_usb_n = 1'b0;
        #1ns;
        check(!usb_side_rst_n, "the USB side at once");
        repeat (i) @(negedge clk);
        rst_usb_n = 1'b1;
        repeat (20) @(negedge clk);
        check(rst_bus_n && dma_stop, "the bus side waits for the DMA");
        dma_idle = 1'b1;
        repeat (8) @(negedge clk);
        check(!rst_bus_n && !usb_side_rst_n, "both in reset");
        repeat (60) @(negedge clk);
        check(rst_bus_n && usb_side_rst_n && usb_active && !dma_stop, "running again");
      end

      // Without its clock
      usb_clk_on = 1'b0;
      repeat (4) @(negedge clk);
      rst_usb_n = 1'b0;
      repeat (60) @(negedge clk);
      rst_usb_n = 1'b1;
      dma_idle  = 1'b0;
      repeat (60) @(negedge clk);
      check(!rst_bus_n && !usb_side_rst_n && !usb_active, "no clock");
      test_hc_reset(0, 1'b0);
      test_hc_reset(0, 1'b0);
      usb_clk_on = 1'b1;
      repeat (60) @(negedge clk);
      check(rst_bus_n && usb_side_rst_n && usb_active && !dma_stop, "the clock is back");
      check(dones == 22, "no other pulse");
      dut_errors[g] = errors;
      done[g]       = 1'b1;
    end
  end

  initial begin
    int unsigned errors;
    wait (done == '1);
    errors = 0;
    foreach (dut_errors[i]) errors += dut_errors[i];
    if (errors == 0) $display("PASS usb_ehci_reset_tb");
    else $display("FAIL usb_ehci_reset_tb: %0d errors", errors);
    $finish;
  end

  // A test that never ends
  initial begin
    #5ms;
    $display("FAIL usb_ehci_reset_tb: timeout");
    $finish;
  end

endmodule
