// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Unit test of usb_ehci_phy_acc (run.sh): reads and writes of every address through a model of the
// PHY adapter that answers after a random time, accesses that take too long and are answered
// later, and resets of the PHY's side, at several clock ratios. Prints PASS or FAIL.

module usb_ehci_phy_acc_tb;
  import usb_ehci_pkg::*;
  import usb_ehci_reg_pkg::*;

  localparam int unsigned TimeoutCycles = 400;

  localparam logic [1:0] Ok = 2'd0;
  localparam logic [1:0] Refused = 2'd1;
  localparam logic [1:0] NoClock = 2'd2;
  localparam logic [1:0] Timeout = 2'd3;

  int unsigned errors = 0;
  int unsigned half = 10;  // of a period of clk
  logic        clk, clk_usb;
  logic        rst_n = 1'b0;
  logic        rst_usb_n = 1'b0;

  initial begin
    clk = 1'b0;
    forever begin
      repeat (half) #1;
      clk = !clk;
    end
  end
  initial begin
    clk_usb = 1'b0;
    forever #8 clk_usb = !clk_usb;
  end

  usb_ehci_reg2hw_phy_acc_mreg_t reg2hw;
  usb_ehci_hw2reg_phy_acc_mreg_t hw2reg;
  phy_reg_req_t                  req;
  phy_reg_rsp_t                  rsp = '0;
  logic                          usb_active;
  logic                          go = 1'b0;
  logic                          we = 1'b0;
  logic                          write = 1'b0;
  logic [7:0]                    addr = '0;
  logic [7:0]                    wdata = '0;

  always_comb begin
    reg2hw         = '0;
    reg2hw.go.q    = go;
    reg2hw.go.qe   = we;
    reg2hw.write.q = write;
    reg2hw.addr.q  = addr;
    reg2hw.data.q  = wdata;
  end

  // As usb_ehci_reset makes it
  logic usb_active_usb;
  prim_flop_2sync #(
    .Width(1)
  ) u_active_usb (
    .clk_i (clk_usb),
    .rst_ni(rst_usb_n),
    .d_i   (1'b1),
    .q_o   (usb_active_usb)
  );
  prim_flop_2sync #(
    .Width(1)
  ) u_active (
    .clk_i (clk),
    .rst_ni(rst_n),
    .d_i   (usb_active_usb),
    .q_o   (usb_active)
  );

  usb_ehci_phy_acc #(
    .TimeoutCycles(TimeoutCycles)
  ) u_dut (
    .clk_i        (clk),
    .rst_ni       (rst_n),
    .reg2hw_i     (reg2hw),
    .hw2reg_o     (hw2reg),
    .usb_active_i (usb_active),
    .clk_usb_i    (clk_usb),
    .rst_usb_ni   (rst_usb_n),
    .phy_reg_req_o(req),
    .phy_reg_rsp_i(rsp)
  );

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      if (errors < 30) $display("ERROR at %0t: %s", $time, what);
    end
  endtask

  // The adapter, with the registers behind it. It answers when hold is low.
  logic [7:0]  regs [256];
  logic        hold = 1'b0;
  int unsigned accesses = 0;
  initial begin
    phy_reg_req_t now;
    logic         unused_valid;
    int unsigned  wait_cycles;
    foreach (regs[i]) regs[i] = 8'($urandom);
    forever begin
      @(negedge clk_usb);
      if (rst_usb_n && req.valid) begin
        now          = req;
        unused_valid = now.valid;
        wait_cycles  = $urandom_range(60);
        accesses++;
        while (rst_usb_n && (wait_cycles != 0 || hold)) begin
          @(negedge clk_usb);
          check(!req.valid || !rst_usb_n, "one request at a time");
          if (wait_cycles != 0) wait_cycles--;
        end
        if (rst_usb_n) begin
          if (now.we) regs[now.addr] = now.wdata;
          rsp = '{done: 1'b1, rdata: now.we ? 8'($urandom) : regs[now.addr]};
          @(negedge clk_usb);
          rsp = '{done: 1'b0, rdata: 8'($urandom)};
        end
      end
    end
  end

  task automatic start(logic is_write, logic [7:0] a, logic [7:0] d);
    we    = 1'b1;
    go    = 1'b1;
    write = is_write;
    addr  = a;
    wdata = d;
    @(negedge clk);
    we    = 1'b0;
    write = 1'($urandom);
    addr  = 8'($urandom);
    wdata = 8'($urandom);
  endtask

  // Waits for the end of the access, and checks how it ended.
  task automatic finish(logic [1:0] want, string what);
    int unsigned waited;
    waited = 0;
    while (hw2reg.busy.d && waited < 2 * TimeoutCycles) begin
      check(!hw2reg.done.d, "DONE while busy");
      @(negedge clk);
      waited++;
    end
    check(!hw2reg.busy.d && hw2reg.done.d && hw2reg.err.d == want && !hw2reg.go.d,
          $sformatf("%s: ERR is %0d, not %0d", what, hw2reg.err.d, want));
  endtask

  task automatic access(logic is_write, logic [7:0] a);
    logic [7:0]  data, before_value;
    logic        allowed;
    int unsigned accesses_before;
    accesses_before = accesses;
    data            = 8'($urandom);
    before_value    = regs[a];
    allowed         = !is_write || (a inside {[8'h16:8'h18]}) || (a >= 8'h30);
    start(is_write, a, data);
    check(hw2reg.busy.d == allowed, "BUSY");
    // A write to the register while it is busy does nothing.
    if (allowed && ($urandom_range(3) == 0)) start(1'b1, 8'h16, 8'hee);
    finish(allowed ? Ok : Refused, $sformatf("access to 0x%x", a));
    check(accesses == accesses_before + 32'(allowed), "the number of accesses");
    check(regs[a] == ((is_write && allowed) ? data : before_value), "the register's value");
    check(hw2reg.data.d == (is_write ? data : before_value) && hw2reg.addr.d == a &&
          hw2reg.write.d == is_write, "PHY_ACC keeps the access, with the data read");
  endtask

  initial begin
    int unsigned halves [4];
    int unsigned accesses_before;
    logic [7:0]  kept;
    halves = '{10, 3, 40, 8};
    repeat (5) @(negedge clk);
    rst_n = 1'b1;
    repeat (5) @(negedge clk);
    check(hw2reg == '0, "after the reset");
    start(1'b0, 8'h00, 8'h00);
    finish(NoClock, "the PHY's side still in reset");
    // Without GO the fields are only stored.
    we    = 1'b1;
    go    = 1'b0;
    write = 1'b1;
    addr  = 8'h52;
    wdata = 8'h34;
    @(negedge clk);
    we = 1'b0;
    check(hw2reg.addr.d == 8'h52 && hw2reg.data.d == 8'h34 && hw2reg.write.d && !hw2reg.busy.d,
          "a write without GO");
    foreach (halves[h]) begin
      half      = halves[h];
      rst_usb_n = 1'b1;
      repeat (20) @(negedge clk);
      for (int unsigned a = 0; a < 256; a++) begin
        access(1'b1, 8'(a));
        access(1'b0, 8'(a));
      end

      // An access that takes too long. It is answered during the next one, which must not take
      // that answer for its own.
      for (int unsigned i = 0; i < 20; i++) begin
        hold = 1'b1;
        start(1'b0, 8'h00, 8'h00);
        finish(Timeout, "no answer");
        if (i % 4 == 0) begin
          start(1'b0, 8'h01, 8'h00);
          finish(Timeout, "still no answer");
        end
        if (1'($urandom)) begin
          hold = 1'b0;
          repeat ($urandom_range(100)) @(negedge clk);
        end
        kept = 8'($urandom);
        start(1'b1, 8'h80, kept);
        repeat ($urandom_range(30)) @(negedge clk);
        hold = 1'b0;
        finish(Ok, "the access after one that took too long");
        check(regs[8'h80] == kept, "its write");
        access(1'b0, 8'h80);
      end

      // The PHY's side is reset in an access, which must not be made after the reset.
      for (int unsigned i = 0; i < 20; i++) begin
        hold = 1'b1;
        start(1'b1, 8'h80, 8'($urandom));
        repeat ($urandom_range(40)) @(negedge clk);
        rst_usb_n = 1'b0;
        finish(NoClock, "a reset in an access");
        hold = 1'b0;
        repeat (10) @(negedge clk);
        accesses_before = accesses;
        rst_usb_n       = 1'b1;
        repeat (100) @(negedge clk);
        check(accesses == accesses_before, "no access after the reset");
        access(1'b0, 8'h80);
      end
    end
    if (errors == 0) $display("PASS usb_ehci_phy_acc_tb");
    else $display("FAIL usb_ehci_phy_acc_tb: %0d errors", errors);
    $finish;
  end

  // A test that never ends
  initial begin
    #1s;
    $display("FAIL usb_ehci_phy_acc_tb: timeout");
    $finish;
  end

endmodule
