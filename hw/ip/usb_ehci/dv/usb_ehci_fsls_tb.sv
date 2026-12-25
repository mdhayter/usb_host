// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Test of the whole controller with usb_ehci_fsls_phy on both ports (run.sh), used through its
// registers and memory as a driver would, down to D+ and D-. The devices are made from the protocol
// engine of Pavona's usbdev, on clocks of their own, and count every broken packet and missing
// handshake. The controller's error counters must not move either.
//
// For each pair of speeds: control reads and bulk transfers on both ports at the same time, also
// with NAKs. Then a port is suspended and resumed, and a device is pulled out in its transfers. The
// full-speed devices chirp in their resets as a high-speed device does. Prints PASS or FAIL.

module usb_ehci_fsls_tb;
  import usb_ehci_pkg::*;
  import usb_ehci_reg_pkg::*;

  localparam int unsigned Words = 16384;
  localparam logic [31:0] Base = 32'h1000_0000;
  localparam int unsigned ResetCycles = 100_000;  // of clk: 2 ms

  // USBCMD, with an interrupt threshold of one microframe
  localparam logic [31:0] CmdRun = 32'h1_0001;
  localparam logic [31:0] CmdAsync = 32'h20;
  // PORTSC
  localparam logic [31:0] Ccs = 32'h1;
  localparam logic [31:0] Csc = 32'h2;
  localparam logic [31:0] Ped = 32'h4;
  localparam logic [31:0] Fpr = 32'h40;
  localparam logic [31:0] Susp = 32'h80;
  localparam logic [31:0] Pr = 32'h100;
  localparam logic [31:0] Pp = 32'h1000;

  int unsigned errors = 0;
  logic        clk;
  logic        clk_usb, clk_usb1;
  logic        rst_n = 1'b1;

  // With 600 units in a ns: 50 MHz, and two clocks of 60 MHz that differ by 0.1%
  initial begin
    clk = 1'b0;
    forever #6000 clk = !clk;
  end
  initial begin
    clk_usb = 1'b0;
    forever #5000 clk_usb = !clk_usb;
  end
  initial begin
    clk_usb1 = 1'b0;
    #1234;
    forever #5005 clk_usb1 = !clk_usb1;
  end

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      $display("ERROR at %0d us: %s", $time / 600_000, what);
      // Each may be the end of a long wait.
      if (errors == 10) begin
        $display("FAIL usb_ehci_fsls_tb: gave up after %0d errors", errors);
        $finish;
      end
    end
  endtask

  ////////////////////
  // The controller //
  ////////////////////

  tlul_pkg::tl_h2d_t tl_h2d, dma_h2d;
  tlul_pkg::tl_d2h_t tl_d2h, dma_d2h;
  prim_alert_pkg::alert_tx_t [NumAlerts-1:0] alert_tx;
  logic               intr_ehci, intr_phy_lost;
  logic         [1:0] utmi_rst_n;
  phy_reg_req_t [1:0] phy_reg_req;
  phy_reg_rsp_t [1:0] phy_reg_rsp;
  utmi_req_t    [1:0] utmi_req;
  utmi_rsp_t    [1:0] utmi_rsp;
  logic         [1:0] comp_dp, comp_dn, comp_d, comp_oc;

  usb_ehci #(
    .NumPorts(2)
  ) u_dut (
    .clk_i                  (clk),
    .rst_ni                 (rst_n),
    .clk_usb_i              (clk_usb),
    .rst_usb_ni             (rst_n),
    .clk_usb1_i             (clk_usb1),
    .rst_usb1_ni            (rst_n),
    .scan_rst_ni            (1'b1),
    .scanmode_i             (prim_mubi_pkg::MuBi4False),
    .tl_d_i                 (tl_h2d),
    .tl_d_o                 (tl_d2h),
    .dma_tl_h_o             (dma_h2d),
    .dma_tl_h_i             (dma_d2h),
    .alert_rx_i             ({NumAlerts{prim_alert_pkg::ALERT_RX_DEFAULT}}),
    .alert_tx_o             (alert_tx),
    .intr_ehci_o            (intr_ehci),
    .intr_phy_lost_o        (intr_phy_lost),
    .utmi_req_o             (utmi_req),
    .utmi_rsp_i             (utmi_rsp),
    .utmi_rst_n_o           (utmi_rst_n),
    .phy_reg_req_o          (phy_reg_req),
    .phy_reg_rsp_i          (phy_reg_rsp),
    .usb_overcurrent_i      ('0),
    .companion_tx_d_i       ('0),
    .companion_tx_se0_i     ('0),
    .companion_tx_oe_i      ('0),
    .companion_rx_dp_o      (comp_dp),
    .companion_rx_dn_o      (comp_dn),
    .companion_rx_d_o       (comp_d),
    .companion_power_i      ('0),
    .companion_overcurrent_o(comp_oc)
  );

  usb_ehci_tl_host u_host (
    .clk_i (clk),
    .rst_ni(rst_n),
    .tl_o  (tl_h2d),
    .tl_i  (tl_d2h)
  );

  int unsigned mem_reads, mem_writes, mem_most, mem_errors;
  usb_ehci_tl_mem #(
    .Words(Words),
    .Base (Base)
  ) u_mem (
    .clk_i        (clk),
    .rst_ni       (rst_n),
    .tl_i         (dma_h2d),
    .tl_o         (dma_d2h),
    .min_latency_i(5),
    .max_latency_i(10),
    .stall_i      (1'b0),
    .err_en_i     (1'b0),
    .err_addr_i   ('0),
    .break_rsp_i  (1'b0),
    .break_data_i (1'b0),
    .reads_o      (mem_reads),
    .writes_o     (mem_writes),
    .most_o       (mem_most),
    .errors_o     (mem_errors)
  );

  logic unused_bits;
  assign unused_bits = ^{alert_tx, comp_dp, comp_dn, comp_d, comp_oc, intr_ehci, mem_reads,
                         mem_writes, mem_most};

  //////////////////////////
  // The PHYs and devices //
  //////////////////////////

  localparam logic [6:0] DevAddrs [2] = '{7'h2a, 7'h15};

  logic [1:0]  attach = '0;
  logic [1:0]  low = '0;
  logic [1:0]  dev_nak = '0;
  int unsigned resets [2];
  int unsigned sofs [2];
  int unsigned naks [2];
  int unsigned dev_errors [2];
  int unsigned keep_alives [2] = '{0, 0};

  for (genvar p = 0; p < 2; p++) begin : gen_ports
    logic phy_clk;
    if (p == 0) begin : gen_clk
      assign phy_clk = clk_usb;
    end else begin : gen_clk1
      assign phy_clk = clk_usb1;
    end

    logic tx_oe, tx_dp, tx_dn, dev_oe, dev_dp, dev_dn, line_dp, line_dn;
    logic rx_dp, rx_dn;

    usb_ehci_fsls_phy u_phy (
      .clk_i        (phy_clk),
      .rst_ni       (utmi_rst_n[p]),
      .utmi_req_i   (utmi_req[p]),
      .utmi_rsp_o   (utmi_rsp[p]),
      .phy_reg_req_i(phy_reg_req[p]),
      .phy_reg_rsp_o(phy_reg_rsp[p]),
      .usb_tx_oe_o  (tx_oe),
      .usb_tx_dp_o  (tx_dp),
      .usb_tx_dn_o  (tx_dn),
      .usb_rx_dp_i  (rx_dp),
      .usb_rx_dn_i  (rx_dn)
    );

    // The host is the stronger one: the SE0 of a reset stands against a chirp.
    always_comb begin
      line_dp = attach[p] && !low[p];
      line_dn = attach[p] && low[p];
      if (dev_oe) begin
        {line_dp, line_dn} = {dev_dp, dev_dn};
      end
      if (tx_oe) begin
        {line_dp, line_dn} = {tx_dp, tx_dn};
      end
    end

    // Delays of the pads and the cable, with some skew
    initial rx_dp = 1'b0;
    initial rx_dn = 1'b0;
    always @(line_dp) rx_dp <= #(15_000) line_dp;
    always @(line_dn) rx_dn <= #(18_000) line_dn;

    usb_ehci_line_device u_device (
      .rst_ni  (rst_n),
      .attach_i(attach[p]),
      .low_i   (low[p]),
      .chirp_i (1'b1),
      .nak_i   (dev_nak[p]),
      .addr_i  (DevAddrs[p]),
      .dp_i    (rx_dp),
      .dn_i    (rx_dn),
      .oe_o    (dev_oe),
      .dp_o    (dev_dp),
      .dn_o    (dev_dn),
      .resets_o(resets[p]),
      .sofs_o  (sofs[p]),
      .naks_o  (naks[p]),
      .errors_o(dev_errors[p])
    );

    // Outside of resets, only one drives. And keep-alives: an SE0 of the host that no byte came
    // before.
    initial begin
      int unsigned low_for, driven_for;
      low_for    = 0;
      driven_for = 0;
      forever begin
        @(negedge phy_clk);
        low_for    = (tx_oe && !tx_dp && !tx_dn) ? low_for + 1 : 0;
        driven_for = tx_oe ? driven_for + 1 : 0;
        if (low_for == 80 && driven_for == 80) keep_alives[p]++;
        check(!(tx_oe && dev_oe) || low_for > 200 || driven_for < 4,
              $sformatf("both drive the line of port %0d", p + 1));
      end
    end
  end

  ////////////////
  // The driver //
  ////////////////

  // In memory: a queue head that is always halted, then three for each port, their qTDs and data
  localparam logic [31:0] QhHead = Base;
  localparam logic [31:0] Qhs = Base + 32'h40;
  localparam logic [31:0] Qtds = Base + 32'h400;
  localparam logic [31:0] Data = Base + 32'h4000;
  localparam logic [31:0] Terminate = 32'h1;

  typedef enum logic [1:0] {
    PipeOut,
    PipeIn,
    PipeControl
  } pipe_e;

  function automatic int unsigned index(logic [31:0] a);
    return (a - Base) >> 2;
  endfunction

  function automatic logic [31:0] qh_addr(int unsigned p, pipe_e pipe);
    return Qhs + 32'(256 * p) + 32'(64 * int'(pipe));
  endfunction

  function automatic logic [31:0] data_addr(int unsigned p, pipe_e pipe);
    return Data + 32'(32'h4000 * p) + 32'(32'h1000 * int'(pipe));
  endfunction

  function automatic logic [10:0] max_packet(logic low_speed);
    return low_speed ? 11'd8 : 11'd64;
  endfunction

  task automatic write_qhs(int unsigned p);
    logic [31:0] qh, next;
    pipe_e       pipe;
    for (int unsigned i = 0; i < 3; i++) begin
      pipe = pipe_e'(i);
      qh   = qh_addr(p, pipe);
      next = (i != 2) ? qh_addr(p, pipe_e'(i + 1)) : (p == 0) ? qh_addr(1, PipeOut) : QhHead;
      u_mem.mem[index(qh)]     = next | 32'h2;
      // Control: C, and the data toggles from the qTDs
      u_mem.mem[index(qh) + 1] = {(pipe == PipeControl) ? 5'h01 : 5'h00, max_packet(low[p]),
                                  1'b0, pipe == PipeControl, 1'b0, low[p],
                                  (pipe == PipeControl) ? 4'd0 : 4'd1, 1'b0, DevAddrs[p]};
      // The root hub's address is 0, and the port's number begins with 1.
      u_mem.mem[index(qh) + 2] = {2'b01, 7'(p + 1), 7'd0, 16'h0};
      u_mem.mem[index(qh) + 3] = '0;
      u_mem.mem[index(qh) + 4] = Terminate;
      u_mem.mem[index(qh) + 5] = Terminate;
      for (int unsigned j = 6; j < 12; j++) u_mem.mem[index(qh) + j] = '0;
    end
  endtask

  // qTD i of a pipe, with its data toggle for control. PID code: 0 OUT, 1 IN, 2 SETUP.
  function automatic logic [31:0] qtd_addr(int unsigned p, pipe_e pipe, int unsigned i);
    return Qtds + 32'(32 * (16 * p + 4 * int'(pipe) + i));
  endfunction

  task automatic write_qtd(logic [31:0] qtd, logic [31:0] next, logic toggle, logic [1:0] pid,
                           logic [14:0] len, logic [31:0] data);
    u_mem.mem[index(qtd)]     = next;
    u_mem.mem[index(qtd) + 1] = Terminate;
    u_mem.mem[index(qtd) + 2] = {toggle, len, 4'd0, 2'd3, pid, 8'h80};
    u_mem.mem[index(qtd) + 3] = data;
    for (int unsigned i = 1; i < 5; i++) begin
      u_mem.mem[index(qtd) + 3 + i] = {data[31:12] + 20'(i), 12'h0};
    end
  endtask

  // Waits for a qTD. ok: all of it was moved, and no transaction had an error.
  task automatic wait_qtd(int unsigned p, logic [31:0] qtd, output logic ok);
    int unsigned waited;
    logic [31:0] token;
    waited = 0;
    while (u_mem.mem[index(qtd) + 2][7] && waited < 2_000_000) begin
      @(negedge clk);
      waited++;
    end
    check(waited < 2_000_000, $sformatf("a transfer on port %0d ends", p + 1));
    // The length, CERR, and the status without the bits for splits and PING
    token = u_mem.mem[index(qtd) + 2];
    ok    = ((token & 32'h7fff_0cfc) == 32'h0000_0c00);
  endtask

  // Moves len bytes to port p's device and back, or stops at an error.
  task automatic loop_back(int unsigned p, int unsigned len, output logic ok);
    int unsigned words;
    logic [31:0] qtd;
    pipe_e       pipe;
    logic        same;
    words = (len + 3) / 4;
    for (int unsigned i = 0; i < words; i++) begin
      // Many ones, for the stuffed bits
      u_mem.mem[index(data_addr(p, PipeOut)) + i] = $urandom | (($urandom_range(1) == 0) ?
                                                                32'h0 : $urandom);
      u_mem.mem[index(data_addr(p, PipeIn)) + i]  = '0;
    end
    ok = 1'b1;
    for (int unsigned i = 0; i < 2 && ok; i++) begin
      pipe = (i == 0) ? PipeOut : PipeIn;
      qtd  = qtd_addr(p, pipe, 0);
      write_qtd(qtd, Terminate, 1'b0, 2'(i), 15'(len), data_addr(p, pipe));
      u_mem.mem[index(qh_addr(p, pipe)) + 4] = qtd;
      wait_qtd(p, qtd, ok);
    end
    if (ok) begin
      for (int unsigned i = 0; i < len; i++) begin
        same = u_mem.mem[index(data_addr(p, PipeIn)) + i / 4][8 * (i % 4) +: 8] ==
               u_mem.mem[index(data_addr(p, PipeOut)) + i / 4][8 * (i % 4) +: 8];
        if (!same) begin
          check(1'b0, $sformatf("byte %0d of %0d on port %0d", i, len, p + 1));
          break;
        end
      end
    end
  endtask

  // A control read of len bytes: SETUP, IN and the status stage. Its data must be right.
  task automatic control_read(int unsigned p, int unsigned len, output logic ok);
    logic [31:0] setup [2];
    logic [31:0] qtd [3];
    logic [7:0]  got;
    setup[0] = $urandom;
    setup[1] = {16'(len), 16'($urandom)};
    foreach (setup[i]) u_mem.mem[index(data_addr(p, PipeControl)) + i] = setup[i];
    foreach (qtd[i]) qtd[i] = qtd_addr(p, PipeControl, i);
    write_qtd(qtd[1], qtd[2], 1'b1, 2'd1, 15'(len), data_addr(p, PipeControl) + 32'h40);
    write_qtd(qtd[2], Terminate, 1'b1, 2'd0, 0, '0);
    write_qtd(qtd[0], qtd[1], 1'b0, 2'd2, 8, data_addr(p, PipeControl));
    u_mem.mem[index(qh_addr(p, PipeControl)) + 4] = qtd[0];
    ok = 1'b1;
    for (int unsigned i = 0; i < 3 && ok; i++) wait_qtd(p, qtd[i], ok);
    for (int unsigned i = 0; i < len && ok; i++) begin
      got = u_mem.mem[index(data_addr(p, PipeControl)) + 16 + i / 4][8 * (i % 4) +: 8];
      ok  = (got == (setup[(i % 8) / 4][8 * (i % 4) +: 8] ^ 8'(i)));
    end
  endtask

  task automatic use_port(int unsigned p, int unsigned count);
    logic ok;
    repeat (count) begin
      control_read(p, $urandom_range(low[p] ? 30 : 200, 1), ok);
      check(ok, $sformatf("a control read on port %0d", p + 1));
      loop_back(p, $urandom_range(low[p] ? 32 : 256, 1), ok);
      check(ok, $sformatf("a transfer on port %0d", p + 1));
    end
  endtask

  // The threads for the two ports share the register port.
  semaphore host_free = new(1);

  task automatic read_reg(logic [12:0] offset, output logic [31:0] data);
    host_free.get();
    u_host.read(32'(offset), data);
    host_free.put();
  endtask

  task automatic write_reg(logic [12:0] offset, logic [31:0] data);
    host_free.get();
    u_host.write(32'(offset), data);
    host_free.put();
  endtask

  function automatic logic [12:0] portsc(int unsigned p);
    return (p == 0) ? USB_EHCI_PORTSC_0_OFFSET : USB_EHCI_PORTSC_1_OFFSET;
  endfunction

  // Waits until PORTSC has these bits.
  task automatic wait_port(int unsigned p, logic [31:0] mask, logic [31:0] want, string what);
    logic [31:0] got;
    int unsigned waited;
    waited = 0;
    read_reg(portsc(p), got);
    while ((got & mask) != want && waited < 10_000) begin
      repeat (50) @(negedge clk);
      read_reg(portsc(p), got);
      waited++;
    end
    check((got & mask) == want, $sformatf("%s: PORTSC of port %0d is 0x%x", what, p + 1, got));
  endtask

  // Connect and reset. The speed is that of the device, although it chirps.
  task automatic start_port(int unsigned p);
    logic [31:0] data;
    int unsigned resets_before;
    wait_port(p, Ccs | Csc, Ccs | Csc, "connect");
    write_reg(portsc(p), Pp | Csc);
    resets_before = resets[p];
    write_reg(portsc(p), Pp | Pr);
    repeat (ResetCycles) @(negedge clk);
    write_reg(portsc(p), Pp);
    wait_port(p, Pr, '0, "reset");
    read_reg(portsc(p), data);
    check((data & 32'h0000_11ff) == (Pp | Ccs | Ped), $sformatf("enabled: 0x%x", data));
    check(data[27:26] == (low[p] ? 2'd1 : 2'd0), "the speed in PORTSC");
    check(resets[p] == resets_before + 1, "the device sees one reset");
  endtask

  // Schedule off, new devices on the ports, schedule on
  task automatic plug(logic [1:0] new_low);
    logic [31:0] status;
    logic        unused_status;
    write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun);
    status = 32'h8000;
    while (status[15]) read_reg(USB_EHCI_USBSTS_OFFSET, status);
    unused_status = ^status;
    attach = '0;
    for (int unsigned p = 0; p < 2; p++) begin
      wait_port(p, Ccs, '0, "disconnect");
      write_reg(portsc(p), Pp | Csc);
    end
    low = new_low;
    repeat (100) @(negedge clk);
    attach = '1;
    fork
      start_port(0);
      start_port(1);
    join
    for (int unsigned p = 0; p < 2; p++) write_qhs(p);
    write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun | CmdAsync);
  endtask

  // The start of each frame reaches the device: an SOF, or a keep-alive at low speed.
  task automatic check_frames(int unsigned p);
    int unsigned sofs_before, alive_before, got;
    sofs_before  = sofs[p];
    alive_before = keep_alives[p];
    repeat (600_000) @(negedge clk_usb);  // 10 ms
    got = low[p] ? keep_alives[p] - alive_before : sofs[p] - sofs_before;
    check(got inside {[9:11]}, $sformatf("%0d starts of frame in 10 ms on port %0d", got, p + 1));
  endtask

  task automatic test_suspend(int unsigned p);
    int unsigned sofs_before, alive_before, resets_before;
    write_reg(portsc(p), Pp | Ped | Susp);
    repeat (60_000) @(negedge clk);
    sofs_before   = sofs[p];
    alive_before  = keep_alives[p];
    resets_before = resets[p];
    repeat (150_000) @(negedge clk);
    check(sofs[p] == sofs_before && keep_alives[p] == alive_before, "nothing in a suspend");
    write_reg(portsc(p), Pp | Ped | Susp | Fpr);
    repeat (100_000) @(negedge clk);
    write_reg(portsc(p), Pp | Ped | Susp);
    wait_port(p, Ccs | Ped | Susp | Fpr, Ccs | Ped, "the end of the resume");
    check(resets[p] == resets_before, "the end of a resume is not a reset");
    use_port(p, 2);
  endtask

  // Port p's device goes in the middle of its transfers, those of the other port go on.
  task automatic test_unplug(int unsigned p);
    fork
      begin
        logic ok;
        ok = 1'b1;
        while (ok) loop_back(p, low[p] ? 32 : 256, ok);
      end
      begin
        repeat ($urandom_range(60_000, 30_000)) @(negedge clk);
        attach[p] = 1'b0;
      end
      use_port(1 - p, 4);
    join
    wait_port(p, Ccs | Csc | Ped, Csc, "unplugged");
  endtask

  initial begin
    logic [31:0] data;
    int unsigned naks_before;
    for (int unsigned i = 0; i < Words; i++) u_mem.mem[i] = '0;
    @(negedge clk);
    rst_n = 1'b0;
    repeat (5) @(negedge clk);
    rst_n = 1'b1;
    repeat (100) @(negedge clk);

    u_mem.mem[index(QhHead)]     = qh_addr(0, PipeOut) | 32'h2;
    u_mem.mem[index(QhHead) + 1] = 32'h0040_a000;  // H, high speed
    u_mem.mem[index(QhHead) + 2] = 32'h4000_0000;
    u_mem.mem[index(QhHead) + 4] = Terminate;
    u_mem.mem[index(QhHead) + 5] = Terminate;
    u_mem.mem[index(QhHead) + 6] = 32'h40;         // halted
    write_reg(USB_EHCI_USBCMD_OFFSET, 32'h2);
    data = 32'h2;
    while (data[1]) read_reg(USB_EHCI_USBCMD_OFFSET, data);
    write_reg(USB_EHCI_USBMODE_OFFSET, 32'h3);
    write_reg(USB_EHCI_ASYNCLISTADDR_OFFSET, QhHead);
    write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun);
    write_reg(USB_EHCI_CONFIGFLAG_OFFSET, 32'h1);
    for (int unsigned p = 0; p < 2; p++) write_reg(portsc(p), Pp);

    // A PHY register reads as 0, without an error.
    write_reg(USB_EHCI_PHY_ACC_0_OFFSET, 32'h200_0000);
    data = 32'h80_0000;
    while (data[23]) read_reg(USB_EHCI_PHY_ACC_0_OFFSET, data);
    check(data == 32'h100_0000, $sformatf("a PHY register: 0x%x", data));

    for (int unsigned i = 0; i < 4; i++) begin
      int unsigned p;
      plug(2'(i));
      $display("port 1 %s, port 2 %s", low[0] ? "low" : "full", low[1] ? "low" : "full");
      fork
        use_port(0, 4);
        use_port(1, 4);
      join
      // Both devices send NAKs for a while.
      naks_before = naks[0] + naks[1];
      dev_nak     = '1;
      fork
        use_port(0, 1);
        use_port(1, 1);
        begin
          repeat (50_000) @(negedge clk);
          dev_nak = '0;
        end
      join
      check(naks[0] + naks[1] > naks_before + 4, "NAKs");
      fork
        check_frames(0);
        check_frames(1);
      join
      p = i % 2;
      test_suspend(p);
      foreach (dev_errors[j]) begin
        check(dev_errors[j] == 0, $sformatf("%0d errors at device %0d", dev_errors[j], j + 1));
      end
      test_unplug(p);
      check(dev_errors[1 - p] == 0, "no errors at the device that stays");
    end

    check(mem_errors == 0 && !intr_phy_lost, "nothing broken");
    if (errors == 0) $display("PASS usb_ehci_fsls_tb");
    else $display("FAIL usb_ehci_fsls_tb: %0d errors", errors);
    $finish;
  end

endmodule
