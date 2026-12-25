// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Unit test of usb_ehci_portsc (run.sh): what software reads and what the port is told, after
// writes and changes of the port's state, one after the other and in the same cycle. The second
// instance has RootPortTt off. Prints PASS or FAIL.

module usb_ehci_portsc_tb;
  import usb_ehci_pkg::*;
  import usb_ehci_reg_pkg::*;

  // The bits of PORTSC
  localparam logic [31:0] Ccs    = 32'h1;
  localparam logic [31:0] Csc    = 32'h2;
  localparam logic [31:0] Ped    = 32'h4;
  localparam logic [31:0] Pedc   = 32'h8;
  localparam logic [31:0] Oca    = 32'h10;
  localparam logic [31:0] Occ    = 32'h20;
  localparam logic [31:0] Fpr    = 32'h40;
  localparam logic [31:0] Susp   = 32'h80;
  localparam logic [31:0] Pr     = 32'h100;
  localparam logic [31:0] LsK    = 32'h400;
  localparam logic [31:0] LsJ    = 32'h800;
  localparam logic [31:0] Pp     = 32'h1000;
  localparam logic [31:0] PsLow  = 32'h400_0000;
  localparam logic [31:0] PsHigh = 32'h800_0000;

  int unsigned errors = 0;
  logic        clk;
  logic        rst_n = 1'b0;

  initial begin
    clk = 1'b0;
    forever #5 clk = !clk;
  end

  logic                         hc_reset = 1'b0;
  logic                         overcurrent = 1'b0;
  logic                         conn_change = 1'b0;
  logic                         enable_change = 1'b0;
  port_state_t                  state = '0;
  logic                         we = 1'b0;
  logic [31:0]                  wdata = '0;
  usb_ehci_reg2hw_portsc_mreg_t reg2hw;
  usb_ehci_hw2reg_portsc_mreg_t hw2reg [2];
  port_ctrl_t                   ctrl [2];
  logic [1:0]                   change, disable_port;
  int unsigned                  changes, changes_seen;

  always_comb begin
    reg2hw               = '0;
    reg2hw.ccs.q         = wdata[0];
    reg2hw.csc.q         = wdata[1];
    reg2hw.ped.q         = wdata[2];
    reg2hw.pedc.q        = wdata[3];
    reg2hw.oca.q         = wdata[4];
    reg2hw.occ.q         = wdata[5];
    reg2hw.fpr.q         = wdata[6];
    reg2hw.suspend.q     = wdata[7];
    reg2hw.pr.q          = wdata[8];
    reg2hw.ls.q          = wdata[11:10];
    reg2hw.pp.q          = wdata[12];
    reg2hw.po.q          = wdata[13];
    reg2hw.pic.q         = wdata[15:14];
    reg2hw.ptc.q         = wdata[19:16];
    reg2hw.wkcnnt_e.q    = wdata[20];
    reg2hw.wkdscnnt_e.q  = wdata[21];
    reg2hw.wkoc_e.q      = wdata[22];
    reg2hw.pspd.q        = wdata[27:26];
    reg2hw.pp.qe         = we;
  end

  for (genvar i = 0; i < 2; i++) begin : gen_dut
    usb_ehci_portsc #(
      .RootPortTt(i == 0)
    ) u_dut (
      .clk_i          (clk),
      .rst_ni         (rst_n),
      .hc_reset_i     (hc_reset),
      .reg2hw_i       (reg2hw),
      .hw2reg_o       (hw2reg[i]),
      .port_change_o  (change[i]),
      .overcurrent_i  (overcurrent),
      .port_ctrl_o    (ctrl[i]),
      .port_disable_o (disable_port[i]),
      .port_state_i   (state),
      .conn_change_i  (conn_change),
      .enable_change_i(enable_change)
    );
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) changes <= 0;
    else changes <= changes + 32'(change[0]);
  end

  logic unused_wdata;
  assign unused_wdata = ^wdata;

  function automatic logic [31:0] value(usb_ehci_hw2reg_portsc_mreg_t r);
    return {4'h0, r.pspd.d, 3'h0, r.wkoc_e.d, r.wkdscnnt_e.d, r.wkcnnt_e.d, r.ptc.d, r.pic.d,
            r.po.d, r.pp.d, r.ls.d, 1'b0, r.pr.d, r.suspend.d, r.fpr.d, r.occ.d, r.oca.d,
            r.pedc.d, r.ped.d, r.csc.d, r.ccs.d};
  endfunction

  // Checks both instances, and the port changes since the last call.
  task automatic expect_value(logic [31:0] want, int unsigned want_changes, string what);
    logic ok;
    @(negedge clk);
    ok = (value(hw2reg[0]) == want) && (value(hw2reg[1]) == (want & ~(PsLow | PsHigh))) &&
         (changes - changes_seen == want_changes) && (change[0] == change[1]) &&
         (ctrl[0] == ctrl[1]) && (ctrl[0].power == want[12]) && !disable_port[0];
    if (!ok) begin
      errors++;
      $display("ERROR at %0t: %s: 0x%x and 0x%x, not 0x%x; %0d changes, not %0d", $time, what,
               value(hw2reg[0]), value(hw2reg[1]), want, changes - changes_seen, want_changes);
    end
    changes_seen = changes;
  endtask

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      $display("ERROR at %0t: %s", $time, what);
    end
  endtask

  // A write, with what the port sees in its cycle and after it
  task automatic write(logic [31:0] data, logic want_reset);
    we    = 1'b1;
    wdata = data;
    #1;
    check(disable_port == {2{!data[2]}}, "the port is disabled");
    @(negedge clk);
    we    = 1'b0;
    wdata = '1;
    check(ctrl[0].reset == want_reset, "the port's reset");
  endtask

  // The port reports a new state.
  task automatic report(port_state_t next, logic pulse);
    state       = next;
    conn_change = pulse;
    @(negedge clk);
    conn_change = 1'b0;
  endtask

  localparam port_state_t Gone = '0;
  localparam port_state_t Full = '{
    connected: 1'b1, enabled: 1'b0, reset_busy: 1'b0, speed: SpeedFull, line_status: 2'b10,
    default: '0};
  localparam port_state_t Low = '{
    connected: 1'b1, enabled: 1'b0, reset_busy: 1'b0, speed: SpeedLow, line_status: 2'b01,
    default: '0};
  localparam port_state_t Busy = '{
    connected: 1'b1, enabled: 1'b0, reset_busy: 1'b1, speed: SpeedFull, line_status: 2'b00,
    default: '0};
  localparam port_state_t High = '{
    connected: 1'b1, enabled: 1'b1, reset_busy: 1'b0, speed: SpeedHigh, line_status: 2'b00,
    default: '0};

  localparam port_state_t Suspended = '{connected: 1'b1, enabled: 1'b1, speed: SpeedHigh,
                                        suspended: 1'b1, default: '0};
  localparam port_state_t Woken = '{connected: 1'b1, enabled: 1'b1, speed: SpeedHigh,
                                    suspended: 1'b1, wake: 1'b1, default: '0};
  localparam port_state_t Resuming = '{connected: 1'b1, enabled: 1'b1, speed: SpeedHigh,
                                       suspended: 1'b1, resuming: 1'b1, default: '0};
  localparam logic [31:0] On = Pp | Ccs | Ped | PsHigh;  // as an enabled port reads

  task automatic check_ctrl(logic suspend, logic resume, string what);
    check(ctrl[0] == ctrl[1] && ctrl[0].suspend == suspend && ctrl[0].resume == resume,
          $sformatf("%s: suspend %b, resume %b", what, ctrl[0].suspend, ctrl[0].resume));
  endtask

  // The port is powered and enabled, and all its change bits are 0.
  task automatic test_suspend();
    report(High, 1'b0);
    expect_value(On, 0, "before the suspend");
    write(Pp | Ped | Fpr, 1'b0);
    check_ctrl(1'b0, 1'b0, "FPR of a port that is not suspended");

    // A resume from software
    write(Pp | Ped | Susp, 1'b0);
    check_ctrl(1'b1, 1'b0, "SUSPEND");
    expect_value(On, 0, "SUSPEND before the port is suspended");
    write(Pp | Ped, 1'b0);
    write(Pp | Ped | Fpr, 1'b0);
    check_ctrl(1'b1, 1'b0, "a write of 0 to SUSPEND, and of FPR too early");
    report(Suspended, 1'b0);
    expect_value(On | Susp, 0, "suspended");
    write(Pp | Ped, 1'b0);
    check_ctrl(1'b1, 1'b0, "a write of 0 to SUSPEND");
    write(Pp | Ped | Susp | Fpr, 1'b0);
    check_ctrl(1'b1, 1'b1, "FPR");
    expect_value(On | Susp | Fpr, 0, "FPR is no port change");
    // Its end, before the port has seen the beginning
    write(Pp | Ped | Susp, 1'b0);
    check_ctrl(1'b1, 1'b1, "the end of FPR too early");
    expect_value(On | Susp | Fpr, 0, "FPR stays");
    report(Resuming, 1'b0);
    check_ctrl(1'b0, 1'b0, "the end of FPR");
    expect_value(On | Susp | Fpr, 0, "until the port has ended it");
    write(Pp | Ped | Susp | Fpr, 1'b0);
    check_ctrl(1'b0, 1'b0, "FPR at its end");
    write(Pp | Ped | Susp, 1'b0);
    check_ctrl(1'b0, 1'b0, "SUSPEND at its end");
    report(High, 1'b0);
    expect_value(On, 0, "the resume has ended");

    // A resume from the device
    write(Pp | Ped | Susp, 1'b0);
    report(Suspended, 1'b0);
    report(Woken, 1'b0);
    check_ctrl(1'b1, 1'b1, "wake");
    expect_value(On | Susp | Fpr, 1, "a wake is a port change");
    report(Resuming, 1'b0);
    expect_value(On | Susp | Fpr, 0, "one port change");
    write(Pp | Ped | Susp | Fpr, 1'b0);
    check_ctrl(1'b1, 1'b1, "a write of 1 to FPR");
    write(Pp | Ped, 1'b0);
    @(negedge clk);
    check_ctrl(1'b0, 1'b0, "the end of a wake");
    report(High, 1'b0);
    expect_value(On, 0, "the wake has ended");

    // A wake in the cycle of a write of 0 to FPR is not lost, nor one after software's resume a
    // second change.
    write(Pp | Ped | Susp, 1'b0);
    report(Suspended, 1'b0);
    we    = 1'b1;
    wdata = Pp | Ped | Susp;
    report(Woken, 1'b0);
    we = 1'b0;
    check_ctrl(1'b1, 1'b1, "a wake in the cycle of a write");
    expect_value(On | Susp | Fpr, 1, "its port change");
    report(Resuming, 1'b0);
    write(Pp | Ped, 1'b0);
    @(negedge clk);
    report(High, 1'b0);
    write(Pp | Ped | Susp, 1'b0);
    report(Suspended, 1'b0);
    write(Pp | Ped | Susp | Fpr, 1'b0);
    report(Woken, 1'b0);
    expect_value(On | Susp | Fpr, 0, "a wake after software's resume");
    report(Resuming, 1'b0);

    // A reset, a disabled port and the end of the power end all of it.
    write(Pp | Ped | Pr, 1'b1);
    check_ctrl(1'b0, 1'b0, "a reset");
    expect_value(Pp | Ccs | Pr | PsHigh, 0, "a reset when suspended");
    report(Busy, 1'b0);
    write(Pp | Ped, 1'b0);
    report(High, 1'b0);
    write(Pp | Ped | Susp, 1'b0);
    report(Suspended, 1'b0);
    write(Pp | Ped | Susp | Fpr, 1'b0);
    report(Full, 1'b0);
    check_ctrl(1'b0, 1'b0, "disabled");
    expect_value(Pp | Ccs | LsJ, 0, "disabled when suspended");
    write(Pp | Ped | Susp, 1'b0);
    @(negedge clk);
    check_ctrl(1'b0, 1'b0, "SUSPEND of a disabled port");
    report(High, 1'b0);

    // The wake enables
    write(Pp | Ped | 32'h10_0000, 1'b0);
    expect_value(On | 32'h10_0000, 0, "WKCNNT_E");
    write(Pp | Ped | 32'h20_0000, 1'b0);
    expect_value(On | 32'h20_0000, 0, "WKDSCNNT_E");
    write(Pp | Ped | 32'h40_0000, 1'b0);
    expect_value(On | 32'h40_0000, 0, "WKOC_E");
    write(Ped, 1'b0);
    write(Pp | Ped, 1'b0);
    expect_value(On | Csc, 1, "the wake enables after the power was off");
    write(Pp | Ped | Csc, 1'b0);
  endtask

  initial begin
    changes_seen = 0;
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    expect_value('0, 0, "after the reset");

    // Without power only overcurrent shows.
    report(High, 1'b1);
    expect_value('0, 0, "no power");
    write(Pr, 1'b0);
    expect_value('0, 0, "a reset without power");
    report(Gone, 1'b1);

    // Every bit that software can't set, and those that do nothing yet
    write(32'hffff_feff, 1'b0);
    expect_value(Pp | 32'h7f_0000, 0, "power, the wake enables and PTC");
    for (int unsigned i = 0; i < 16; i++) begin
      write(Pp | (i << 16), 1'b0);
      check(ctrl[0].test == ((i <= 5) ? port_test_e'(i) : TestNone), "the test mode");
      expect_value(Pp | (i << 16), 0, "PTC");
    end
    write(Pp, 1'b0);

    // Connect, and the change bit
    report(Full, 1'b1);
    expect_value(Pp | Ccs | Csc | LsJ, 1, "connect");
    write(Pp, 1'b0);
    expect_value(Pp | Ccs | Csc | LsJ, 0, "a write of 0 to CSC");
    write(Pp | Csc | Occ, 1'b0);
    expect_value(Pp | Ccs | LsJ, 0, "a write of 1 to CSC");

    // A connection that ended and began again between two reports, and a second one unseen
    report(Full, 1'b1);
    expect_value(Pp | Ccs | Csc | LsJ, 1, "a short break");
    report(Full, 1'b1);
    expect_value(Pp | Ccs | Csc | LsJ, 0, "no second port change");
    write(Pp | Csc, 1'b0);

    // The end without a pulse, as when the PHY is lost
    report(Gone, 1'b0);
    expect_value(Pp | Csc, 1, "the PHY is lost");
    write(Pp | Csc, 1'b0);
    expect_value(Pp, 0, "CSC cleared");

    // A change in the cycle of the write that clears the bit
    report(Low, 1'b1);
    expect_value(Pp | Ccs | Csc | LsK | PsLow, 1, "a low-speed device");
    we          = 1'b1;
    wdata       = Pp | Csc | Ped;
    state       = Gone;
    conn_change = 1'b1;
    @(negedge clk);
    we          = 1'b0;
    conn_change = 1'b0;
    expect_value(Pp | Csc, 0, "a change is kept");
    write(Pp | Csc, 1'b0);

    // Reset, where PR stays until the port is done
    report(Full, 1'b1);
    write(Pp | Csc | Pr, 1'b1);
    expect_value(Pp | Ccs | Pr | LsJ, 1, "PR before the port has seen it");
    report(Busy, 1'b0);
    expect_value(Pp | Ccs | Pr, 0, "PR in the reset");
    write(Pp, 1'b0);
    expect_value(Pp | Ccs | Pr, 0, "PR after software's write");
    report(High, 1'b0);
    expect_value(Pp | Ccs | Ped | PsHigh, 0, "enabled");
    write(Pp | Ped, 1'b0);
    expect_value(Pp | Ccs | Ped | PsHigh, 0, "a write of 1 to PED");
    write(Pp, 1'b0);
    expect_value(Pp | Ccs | Ped | PsHigh, 0, "PED until the port is disabled");
    write(Pp | Pr, 1'b1);
    expect_value(Pp | Ccs | Pr | PsHigh, 0, "PED in a new reset");

    // Babble, and its change bit
    write(Pp, 1'b0);
    enable_change = 1'b1;
    report(Full, 1'b0);
    enable_change = 1'b0;
    expect_value(Pp | Ccs | Pedc | LsJ, 1, "disabled by babble");
    write(Pp | Csc | Occ, 1'b0);
    expect_value(Pp | Ccs | Pedc | LsJ, 0, "a write of 0 to PEDC");
    we            = 1'b1;
    wdata         = Pp | Pedc | Ped;
    enable_change = 1'b1;
    @(negedge clk);
    we            = 1'b0;
    enable_change = 1'b0;
    expect_value(Pp | Ccs | Pedc | LsJ, 0, "a new one is kept");
    write(Pp | Pedc, 1'b0);
    expect_value(Pp | Ccs | LsJ, 0, "a write of 1 to PEDC");
    enable_change = 1'b1;
    report(High, 1'b0);
    enable_change = 1'b0;
    expect_value(Pp | Ccs | Pedc | Ped | PsHigh, 1, "babble before the power goes off");

    // Overcurrent turns the power off and ends the reset.
    write(Pp | Pr, 1'b1);
    overcurrent = 1'b1;
    expect_value(Oca | Occ, 1, "overcurrent");
    check(ctrl[0].reset == 1'b0, "no reset without power");
    write(Pp | Occ, 1'b0);
    expect_value(Oca, 0, "no power while it lasts");
    overcurrent = 1'b0;
    expect_value(Occ, 1, "its end is a change");
    write(Pp, 1'b0);
    expect_value(Pp | Ccs | Csc | Ped | Occ | PsHigh, 1, "power again, with a device");
    write(Occ | Ped, 1'b0);
    expect_value('0, 0, "power off");

    // Suspend, which starts and ends with the port enabled
    write(Pp | Ped, 1'b0);
    expect_value(On | Csc, 1, "power for the suspend");
    write(Pp | Ped | Csc, 1'b0);
    test_suspend();
    write(Occ | Ped, 1'b0);
    expect_value('0, 0, "power off again");

    // HCRESET
    write(Pp | Pr, 1'b1);
    overcurrent = 1'b1;
    @(negedge clk);
    overcurrent = 1'b0;
    write(Pp | Pr, 1'b1);
    enable_change = 1'b1;
    @(negedge clk);
    enable_change = 1'b0;
    expect_value(Pp | Ccs | Csc | Pedc | Pr | Occ | PsHigh, 3, "before HCRESET");
    hc_reset = 1'b1;
    expect_value('0, 0, "in HCRESET");
    hc_reset = 1'b0;
    expect_value('0, 0, "after HCRESET");

    if (errors == 0) $display("PASS usb_ehci_portsc_tb");
    else $display("FAIL usb_ehci_portsc_tb: %0d errors", errors);
    $finish;
  end

endmodule
