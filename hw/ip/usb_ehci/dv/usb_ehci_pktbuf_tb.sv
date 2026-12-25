// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Unit test of usb_ehci_pktbuf (run.sh), with 2, 4, 5 and 8 slots, each with another ratio of the
// two clocks: the pool gives out every slot once and takes them back in any order, and packets go
// through every slot in both directions, with bytes enabled one by one. Prints PASS or FAIL.

module usb_ehci_pktbuf_tb;
  localparam int unsigned NumDuts = 4;
  localparam int unsigned DutSlots [NumDuts] = '{2, 4, 5, 8};
  localparam realtime BusPeriod [NumDuts] = '{33.3ns, 20.0ns, 10.0ns, 4.1ns};
  localparam realtime UsbPeriod = 16.666ns;

  logic [NumDuts-1:0] done = '0;
  int unsigned        dut_errors [NumDuts];

  for (genvar g = 0; g < NumDuts; g++) begin : gen_dut
    localparam int unsigned Slots = DutSlots[g];

    logic        clk, clk_usb, rst_n;
    logic        slot_valid, slot_take, slot_free, we, usb_we;
    logic [2:0]  slot, slot_free_idx;
    logic [10:0] addr;
    logic [31:0] wdata, rdata;
    logic [3:0]  wstrb;
    logic [12:0] usb_raddr, usb_waddr;
    logic [7:0]  usb_rdata, usb_wdata;
    int unsigned errors;

    initial begin
      clk = 1'b0;
      forever #(BusPeriod[g] / 2) clk = !clk;
    end
    initial begin
      clk_usb = 1'b0;
      forever #(UsbPeriod / 2) clk_usb = !clk_usb;
    end

    usb_ehci_pktbuf #(
      .NumSlots(Slots)
    ) u_dut (
      .clk_i          (clk),
      .rst_ni         (rst_n),
      .slot_valid_o   (slot_valid),
      .slot_o         (slot),
      .slot_take_i    (slot_take),
      .slot_free_i    (slot_free),
      .slot_free_idx_i(slot_free_idx),
      .we_i           (we),
      .addr_i         (addr),
      .wdata_i        (wdata),
      .wstrb_i        (wstrb),
      .rdata_o        (rdata),
      .clk_usb_i      (clk_usb),
      .rst_usb_ni     (rst_n),
      .usb_raddr_i    (usb_raddr),
      .usb_rdata_o    (usb_rdata),
      .usb_we_i       (usb_we),
      .usb_waddr_i    (usb_waddr),
      .usb_wdata_i    (usb_wdata)
    );

    task automatic check(logic ok, string what);
      if (!ok) begin
        errors = errors + 1;
        if (errors < 10) $display("ERROR at %0t: %m: %s", $time, what);
      end
    endtask

    // Takes every slot, then frees some and takes them again.
    task automatic test_pool();
      logic [7:0] taken;
      taken = '0;
      for (int unsigned i = 0; i < 400; i++) begin
        @(negedge clk);
        slot_take = 1'b0;
        slot_free = 1'b0;
        check(slot_valid == ($countones(taken) != Slots), "a slot is free or not");
        if (slot_valid) begin
          check(32'(slot) < Slots && !taken[slot], "a slot that is free");
        end
        // Taken more often than freed at first, and the other way round later
        slot_free_idx = 3'($urandom_range(Slots - 1));
        if (taken[slot_free_idx] && $urandom_range(9) < (i[6] ? 9 : 4)) slot_free = 1'b1;
        if (slot_valid && $urandom_range(9) < (i[6] ? 4 : 9)) begin
          slot_take   = 1'b1;
          taken[slot] = 1'b1;
        end
        if (slot_free) taken[slot_free_idx] = 1'b0;
      end
      @(negedge clk);
      slot_take = 1'b0;
      slot_free = 1'b0;
    endtask

    logic [7:0] packet [8][1024];

    task automatic test_data();
      logic [7:0] data;
      // OUT: words in, bytes out
      for (int unsigned s = 0; s < Slots; s++) begin
        for (int unsigned i = 0; i < 256; i++) begin
          @(negedge clk);
          we    = 1'b1;
          addr  = {3'(s), 8'(i)};
          wdata = $urandom;
          wstrb = '1;
          for (int unsigned b = 0; b < 4; b++) packet[s][4*i+b] = wdata[8*b+:8];
        end
      end
      // A few bytes again, one by one
      for (int unsigned i = 0; i < 300; i++) begin
        @(negedge clk);
        addr  = {3'($urandom_range(Slots - 1)), 8'($urandom)};
        wdata = $urandom;
        wstrb = 4'($urandom);
        for (int unsigned b = 0; b < 4; b++) begin
          if (wstrb[b]) packet[addr[10:8]][{addr[7:0], 2'(b)}] = wdata[8*b+:8];
        end
      end
      @(negedge clk);
      we = 1'b0;
      repeat (4) @(negedge clk_usb);
      for (int unsigned s = 0; s < Slots; s++) begin
        for (int unsigned i = 0; i < 1024; i++) begin
          // The address changes as soon as the clock edge has taken it.
          usb_raddr = {3'(s), 10'(i)};
          @(posedge clk_usb);
          #1ns;
          usb_raddr = ~usb_raddr;
          @(negedge clk_usb);
          check(usb_rdata == packet[s][i], $sformatf("byte %0d of slot %0d", i, s));
        end
      end
      // IN: bytes in, words out
      for (int unsigned s = 0; s < Slots; s++) begin
        for (int unsigned i = 0; i < 1024; i++) begin
          data = 8'($urandom);
          if ($urandom_range(3) != 0) begin
            usb_we       = 1'b1;
            packet[s][i] = data;
          end
          usb_waddr = {3'(s), 10'(i)};
          usb_wdata = data;
          @(negedge clk_usb);
          usb_we = 1'b0;
        end
      end
      repeat (4) @(negedge clk);
      for (int unsigned s = 0; s < Slots; s++) begin
        for (int unsigned i = 0; i < 256; i++) begin
          addr = {3'(s), 8'(i)};
          @(negedge clk);
          check(rdata == {packet[s][4*i+3], packet[s][4*i+2], packet[s][4*i+1], packet[s][4*i]},
                $sformatf("word %0d of slot %0d", i, s));
        end
      end
    endtask

    initial begin
      errors        = 0;
      rst_n         = 1'b0;
      slot_take     = 1'b0;
      slot_free     = 1'b0;
      slot_free_idx = '0;
      we            = 1'b0;
      addr          = '0;
      wdata         = '0;
      wstrb         = '0;
      usb_raddr     = '0;
      usb_waddr     = '0;
      usb_wdata     = '0;
      usb_we        = 1'b0;
      repeat (5) @(negedge clk);
      rst_n = 1'b1;
      test_pool();
      test_data();
      dut_errors[g] = errors;
      done[g]       = 1'b1;
    end
  end

  initial begin
    int unsigned errors;
    wait (done == '1);
    errors = 0;
    foreach (dut_errors[i]) errors += dut_errors[i];
    if (errors == 0) $display("PASS usb_ehci_pktbuf_tb");
    else $display("FAIL usb_ehci_pktbuf_tb: %0d errors", errors);
    $finish;
  end

  // A test that never ends
  initial begin
    #5ms;
    $display("FAIL usb_ehci_pktbuf_tb: timeout");
    $finish;
  end

endmodule
