// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Test of usb_ehci_usb with two ports (run.sh), the second one behind usb_ehci_utmi_cdc with a
// clock of its own. Each port has the UTMI+ device model, with 512 bytes of memory that OUT
// transactions write and IN transactions read. Devices of all pairs of speeds are used at the same
// time: at high speed directly, else by split transactions for hub address 0. The test checks what
// each device receives, that the ports don't disturb each other when a device goes away, a packet
// is broken off or a port is reset, and that a slow transaction doesn't stop the fast ones.
// Prints PASS or FAIL.

module usb_ehci_two_ports_tb;
  import usb_ehci_pkg::*;

  localparam int unsigned MaxLen = 512;

  int unsigned errors = 0;
  logic        clk, clk_phy;
  logic        rst_n = 1'b0;
  logic [1:0]  port_rst_n;
  logic        port1_rst_n = 1'b1;
  assign port_rst_n = {rst_n && port1_rst_n, rst_n};

  initial begin
    clk = 1'b0;
    forever #5000 clk = !clk;
  end
  initial begin
    clk_phy = 1'b0;
    #1234;
    forever #5005 clk_phy = !clk_phy;
  end

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      if (errors < 40) $display("ERROR at %0d us: %s", $time / 600_000, what);
    end
  endtask

  logic              req_valid = 1'b0;
  logic              rsp_ready = 1'b0;
  logic              req_ready, rsp_valid;
  xact_req_t         xreq = '0;
  xact_rsp_t         xrsp;
  logic [12:0]       buf_raddr, buf_waddr;
  logic [7:0]        buf_rdata, buf_wdata;
  logic              buf_we, halted, uframe, tt_result;
  logic [13:0]       frindex;
  port_ctrl_t  [1:0] port_ctrl;
  port_state_t [1:0] port_state;
  logic        [1:0] conn_change, enable_change;
  utmi_req_t   [1:0] utmi_req;
  utmi_rsp_t   [1:0] utmi_rsp;
  logic        [1:0] port_reset = '0;
  logic        [1:0] port_suspend = '0;
  logic        [1:0] port_resume = '0;

  always_comb begin
    for (int p = 0; p < 2; p++) begin
      port_ctrl[p]         = '0;
      port_ctrl[p].power   = 1'b1;
      port_ctrl[p].reset   = port_reset[p];
      port_ctrl[p].suspend = port_suspend[p];
      port_ctrl[p].resume  = port_resume[p];
    end
  end

  usb_ehci_usb #(
    .NumPorts(2)
  ) u_dut (
    .clk_i          (clk),
    .rst_ni         (rst_n),
    .req_valid_i    (req_valid),
    .req_ready_o    (req_ready),
    .req_i          (xreq),
    .rsp_valid_o    (rsp_valid),
    .rsp_ready_i    (rsp_ready),
    .rsp_o          (xrsp),
    .buf_raddr_o    (buf_raddr),
    .buf_rdata_i    (buf_rdata),
    .buf_we_o       (buf_we),
    .buf_waddr_o    (buf_waddr),
    .buf_wdata_o    (buf_wdata),
    .run_i          (1'b1),
    .halted_o       (halted),
    .frindex_we_i   (1'b0),
    .frindex_i      ('0),
    .frindex_o      (frindex),
    .uframe_o       (uframe),
    .tt_result_o    (tt_result),
    .port_rst_ni    (port_rst_n),
    .port_ctrl_i    (port_ctrl),
    .port_disable_i ('0),
    .port_state_o   (port_state),
    .conn_change_o  (conn_change),
    .enable_change_o(enable_change),
    .utmi_req_o     (utmi_req),
    .utmi_rsp_i     (utmi_rsp)
  );

  logic unused_bits;
  assign unused_bits = ^{halted, uframe, tt_result, conn_change, frindex[13:3]};

  // The packet buffer: one memory for each direction
  logic [7:0] tx_mem [8192];
  logic [7:0] rx_mem [8192];
  always @(posedge clk) begin
    buf_rdata <= tx_mem[buf_raddr];
    if (buf_we) rx_mem[buf_waddr] <= buf_wdata;
  end

  always @(negedge clk) begin
    if (enable_change != '0) check(1'b0, "a port that was disabled");
  end

  /////////////////
  // The devices //
  /////////////////

  localparam logic [3:0] DevEndp = 4'h3;
  localparam logic [6:0] DevAddrs [2] = '{7'h2a, 7'h15};

  logic       [1:0] attach = '0;
  usb_speed_e [1:0] speed = {SpeedHigh, SpeedHigh};
  logic       [1:0] stall = '0;
  logic       [1:0] lose = '0;       // the PHY breaks the packet off
  logic       [1:0] dev_nak = '0;
  int unsigned      dev_delay = 0;   // before an answer, more than it needs
  int unsigned      broken_rules [2];
  logic       [1:0] line_busy;       // a packet of the host
  int unsigned      host_pkts [2] = '{0, 0};  // without the SOFs
  int unsigned      host_bytes [2] = '{0, 0};
  int unsigned      sofs [2] = '{0, 0};
  int unsigned      outs [2] = '{0, 0};
  int unsigned      acks [2] = '{0, 0};
  logic [7:0]       dev_mem [2][MaxLen];
  int unsigned      dev_mem_len [2] = '{0, 0};

  for (genvar p = 0; p < 2; p++) begin : gen_devices
    logic      dev_clk, dev_rst_n;
    utmi_req_t phy_req;
    utmi_rsp_t phy_rsp, dev_rsp;

    if (p == 0) begin : gen_direct
      assign dev_clk     = clk;
      assign dev_rst_n   = rst_n;
      assign phy_req     = utmi_req[p];
      assign utmi_rsp[p] = phy_rsp;
    end else begin : gen_cdc
      assign dev_clk   = clk_phy;
      assign dev_rst_n = port_rst_n[p];
      usb_ehci_utmi_cdc u_cdc (
        .clk_i     (clk),
        .rst_ni    (port_rst_n[p]),
        .utmi_req_i(utmi_req[p]),
        .utmi_rsp_o(utmi_rsp[p]),
        .clk_phy_i (clk_phy),
        .rst_phy_ni(port_rst_n[p]),
        .phy_req_o (phy_req),
        .phy_rsp_i (phy_rsp)
      );
    end
    always_comb begin
      phy_rsp         = dev_rsp;
      phy_rsp.tx_lost = lose[p];
    end

    logic        host_busy, host_pkt, dev_busy, high_speed;
    assign line_busy[p] = host_busy;
    logic        dev_send = 1'b0;
    int unsigned dev_len = 0;
    int unsigned host_len, host_gap, resets, keep_alives;
    logic        unused_device;
    assign unused_device = ^{host_busy, high_speed, host_gap, resets, keep_alives};
    usb_ehci_utmi_device u_device (
      .clk_i        (dev_clk),
      .rst_ni       (dev_rst_n),
      .utmi_req_i   (phy_req),
      .utmi_rsp_o   (dev_rsp),
      .attach_i     (attach[p]),
      .speed_i      (speed[p]),
      .stall_i      (stall[p]),
      .host_busy_o  (host_busy),
      .host_pkt_o   (host_pkt),
      .host_len_o   (host_len),
      .host_gap_o   (host_gap),
      .dev_send_i   (dev_send),
      .dev_len_i    (dev_len),
      .dev_err_i    (1'b0),
      .dev_busy_o   (dev_busy),
      .high_speed_o (high_speed),
      .resets_o     (resets),
      .keep_alives_o(keep_alives),
      .errors_o     (broken_rules[p])
    );

    task automatic answer(int unsigned len);
      repeat (((speed[p] == SpeedHigh) ? $urandom_range(60, 2) : (speed[p] == SpeedFull) ?
               $urandom_range(50, 12) : $urandom_range(400, 90)) + dev_delay) @(negedge dev_clk);
      dev_len  = len;
      dev_send = attach[p];
      @(negedge dev_clk);
      dev_send = 1'b0;
    endtask

    // It keeps the payload of an OUT and returns it to an IN.
    initial begin
      logic        out_next;
      logic [15:0] crc;
      int unsigned n;
      out_next = 1'b0;
      forever begin
        @(negedge dev_clk);
        if (host_pkt && host_len != 0 && u_device.host_data[0] == pid_byte(PidSof)) begin
          sofs[p]++;
          out_next = 1'b0;
        end else if (host_pkt && host_len != 0) begin
          host_pkts[p]++;
          host_bytes[p] += host_len;
          crc = '1;
          for (int unsigned i = 1; i < host_len; i++) crc = crc16_byte(crc, u_device.host_data[i]);
          if (u_device.host_data[0][1:0] == 2'b11) begin
            if (out_next && crc == Crc16Residual) begin
              n = host_len - 3;
              check(n <= MaxLen, "the length of a data packet");
              outs[p]++;
              if (!dev_nak[p]) begin
                for (int unsigned i = 0; i < n; i++) dev_mem[p][i] = u_device.host_data[i + 1];
                dev_mem_len[p] = n;
              end
              u_device.dev_data[0] = pid_byte(dev_nak[p] ? PidNak : PidAck);
              answer(1);
            end
            out_next = 1'b0;
          end else if (u_device.host_data[0] == pid_byte(PidAck)) begin
            acks[p]++;
          end else if (host_len == 3 && u_device.host_data[1][6:0] == DevAddrs[p]) begin
            check({u_device.host_data[2], u_device.host_data[1]} ==
                  {crc5_token({DevEndp, DevAddrs[p]}), DevEndp, DevAddrs[p]}, "a token");
            if (u_device.host_data[0] == pid_byte(PidOut)) begin
              out_next = 1'b1;
            end else if (dev_nak[p]) begin
              u_device.dev_data[0] = pid_byte(PidNak);
              answer(1);
            end else begin
              n                    = dev_mem_len[p];
              u_device.dev_data[0] = pid_byte(PidData1);
              crc                  = '1;
              for (int unsigned i = 0; i < n; i++) begin
                u_device.dev_data[i + 1] = dev_mem[p][i];
                crc                      = crc16_byte(crc, dev_mem[p][i]);
              end
              u_device.dev_data[n + 1] = ~crc[7:0];
              u_device.dev_data[n + 2] = ~crc[15:8];
              answer(n + 3);
              while (dev_busy) @(negedge dev_clk);
            end
          end else begin
            out_next = 1'b0;
          end
        end
      end
    end
  end

  //////////////
  // Requests //
  //////////////

  int unsigned longest = 0;  // cycles that a request took

  task automatic wait_us(int unsigned us);
    repeat (us * 60) @(negedge clk);
  endtask

  // Runs xreq until it is attempted.
  task automatic transact(output xact_rsp_t result);
    int unsigned cycles;
    result                     = '0;
    result.flags.not_attempted = 1'b1;
    while (result.flags.not_attempted) begin
      cycles    = 0;
      req_valid = 1'b1;
      #1;
      while (!req_ready) begin
        @(negedge clk);
        #1;
        cycles++;
      end
      @(negedge clk);
      req_valid = 1'b0;
      while (!rsp_valid) begin
        @(negedge clk);
        cycles++;
      end
      result    = xrsp;
      rsp_ready = 1'b1;
      @(negedge clk);
      rsp_ready = 1'b0;
      if (cycles > longest) longest = cycles;
      if (result.flags.not_attempted) repeat (100) @(negedge clk);
    end
  endtask

  function automatic logic [10:0] max_len(int unsigned p);
    return (speed[p] == SpeedHigh) ? 11'(MaxLen) : (speed[p] == SpeedFull) ? 11'd64 : 11'd8;
  endfunction

  function automatic xact_req_t request(int unsigned p, xact_kind_e kind, logic [10:0] len);
    request      = '0;
    request.kind = kind;
    request.addr = DevAddrs[p];
    request.endp = DevEndp;
    request.slot = 3'($urandom);
    request.len  = len;
    if (speed[p] != SpeedHigh) begin
      request.split.en      = 1'b1;
      request.split.port    = 7'(p + 1);
      request.split.s       = (speed[p] == SpeedLow);
      request.split.ep_type = 2'd2;
    end
  endfunction

  task automatic fill(int unsigned len);
    for (int unsigned i = 0; i < len; i++) tx_mem[{xreq.slot, 10'(i)}] = 8'($urandom);
  endtask

  // Complete-splits for start, until there is a result
  task automatic complete(input xact_req_t start, output xact_rsp_t got);
    int unsigned tries;
    tries   = 0;
    got.pid = PidNyet;
    while (got.pid == PidNyet && tries < 3000) begin
      tries++;
      xreq                = start;
      xreq.split.complete = 1'b1;
      transact(got);
      if (got.pid == PidNyet) repeat ($urandom_range(300)) @(negedge clk);
    end
  endtask

  // A transaction with the device on port p, as the schedule would have it done
  task automatic device_transaction(int unsigned p, xact_req_t first, output xact_rsp_t got);
    xreq = first;
    transact(got);
    if (speed[p] != SpeedHigh) begin
      check(got.flags == '0 && got.pid == PidAck, $sformatf("a start-split: %p", got));
      complete(first, got);
    end
  endtask

  task automatic check_in(int unsigned p, logic [2:0] slot, xact_rsp_t got);
    int unsigned wrong;
    wrong = 0;
    check(got.flags == '0 && got.pid == PidData1 && 32'(got.len) == dev_mem_len[p],
          $sformatf("IN from port %0d: %p", p, got));
    for (int unsigned i = 0; i < dev_mem_len[p]; i++) begin
      wrong += 32'(rx_mem[{slot, 10'(i)}] != dev_mem[p][i]);
    end
    check(wrong == 0, $sformatf("%0d bytes of an IN", wrong));
  endtask

  task automatic check_out(int unsigned p, logic [2:0] slot, logic [10:0] len, xact_rsp_t got);
    int unsigned wrong;
    check(got.flags == '0 && got.pid == (dev_nak[p] ? PidNak : PidAck),
          $sformatf("OUT to port %0d: %p", p, got));
    if (dev_nak[p]) return;
    check(dev_mem_len[p] == 32'(len), "the length of an OUT");
    wrong = 0;
    for (int unsigned i = 0; i < 32'(len); i++) begin
      wrong += 32'(dev_mem[p][i] != tx_mem[{slot, 10'(i)}]);
    end
    check(wrong == 0, $sformatf("%0d bytes of an OUT", wrong));
  endtask

  task automatic out_and_in(int unsigned p);
    xact_req_t   first;
    xact_rsp_t   got;
    int unsigned other_pkts, other_bytes, this_pkts, this_bytes;
    logic        other;
    repeat (20) @(negedge clk);
    other       = attach[1 - p] && port_state[1 - p].enabled && !port_state[1 - p].suspended;
    other_pkts  = host_pkts[1 - p];
    other_bytes = host_bytes[1 - p];
    this_pkts   = host_pkts[p];
    this_bytes  = host_bytes[p];
    dev_nak[p]  = ($urandom_range(5) == 0);
    // Up to the longest that a device may take, and at high speed the hubs before it
    dev_delay   = (speed[p] != SpeedLow && $urandom_range(3) == 0) ? 28 : 0;
    first       = request(p, XactOut, 11'($urandom_range(32'(max_len(p)))));
    xreq        = first;
    fill(32'(first.len));
    device_transaction(p, first, got);
    check_out(p, first.slot, first.len, got);
    dev_nak[p] = 1'b0;
    first      = request(p, XactIn, max_len(p));
    device_transaction(p, first, got);
    check_in(p, first.slot, got);
    repeat (20) @(negedge clk);
    // All ports at high speed have every packet, and no other port has any.
    if (other && attach[1 - p] && port_state[1 - p].enabled && !port_state[1 - p].suspended) begin
      if (speed == {SpeedHigh, SpeedHigh}) begin
        check(host_pkts[1 - p] - other_pkts == host_pkts[p] - this_pkts &&
              host_bytes[1 - p] - other_bytes == host_bytes[p] - this_bytes,
              "the packets on the other port");
      end else begin
        check(host_pkts[1 - p] == other_pkts, "a packet on the wrong port");
      end
    end
  endtask

  task automatic plug(logic [1:0] ports, usb_speed_e speed1, usb_speed_e speed0);
    for (int p = 0; p < 2; p++) if (ports[p]) attach[p] = 1'b0;
    wait_us(500);
    // From high speed to suspend, SE0 is what a device that is still there has for 3 ms.
    for (int unsigned i = 0; i < 4 && |({port_state[1].suspended, port_state[0].suspended} & ports);
         i++) begin
      wait_us(1000);
    end
    for (int p = 0; p < 2; p++) begin
      if (ports[p]) begin
        check(!port_state[p].connected, "a device that was unplugged");
        speed[p]  = (p == 1) ? speed1 : speed0;
        attach[p] = 1'b1;
        dev_mem_len[p] = 0;
      end
    end
    for (int p = 0; p < 2; p++) begin
      while (!port_state[p].connected) @(negedge clk);
    end
    port_reset = ports;
    wait_us(3000);
    port_reset = '0;
    while (port_state[0].reset_busy || port_state[1].reset_busy) @(negedge clk);
    wait_us(5);
    for (int p = 0; p < 2; p++) begin
      check(port_state[p].enabled && port_state[p].speed == speed[p], "an enabled port");
    end
  endtask

  // With a result waiting in the translator for each port, or while they run, port p goes away.
  task automatic test_drop(int unsigned p, int unsigned delay_us);
    xact_req_t first [2];
    xact_rsp_t got;
    for (int q = 0; q < 2; q++) begin
      first[q] = request(q, XactIn, 64);
      xreq     = first[q];
      transact(got);
      check(got.flags == '0 && got.pid == PidAck, "a start-split for each port");
    end
    wait_us(delay_us);
    attach[p] = 1'b0;
    while (port_state[p].connected) @(negedge clk);
    complete(first[1 - p], got);
    check_in(1 - p, first[1 - p].slot, got);
    xreq                = first[p];
    xreq.split.complete = 1'b1;
    transact(got);
    check(got.flags.aborted, "a split for a port without a device");
    out_and_in(1 - p);
  endtask

  // An interrupt or isochronous IN through the translator: a start-split in one microframe, and
  // complete-splits from the next but one on
  task automatic periodic_in(int unsigned p, logic iso);
    xact_req_t   first;
    xact_rsp_t   got;
    int unsigned len;
    logic [2:0]  start_uframe;
    first               = request(p, XactIn, iso ? 11'd200 : max_len(p));
    first.periodic      = 1'b1;
    first.iso           = iso;
    first.split.ep_type = iso ? 2'd1 : 2'd3;
    while (!(frindex[2:0] inside {[1:3]})) @(negedge clk);
    repeat (20) @(negedge clk);
    start_uframe = frindex[2:0];
    xreq         = first;
    xreq.uframe  = start_uframe;
    transact(got);
    check(got.flags == '0, "a periodic start-split");
    got.pid = PidNyet;
    len     = 0;
    for (int unsigned i = 2; i < 5 && (got.pid inside {PidNyet, PidMData}); i++) begin
      while (frindex[2:0] != start_uframe + 3'(i)) @(negedge clk);
      repeat (20) @(negedge clk);
      xreq                = first;
      xreq.uframe         = start_uframe + 3'(i);
      xreq.split.complete = 1'b1;
      if (iso) xreq.len = 11'd188;
      transact(got);
      len += 32'(got.len);
    end
    check(got.flags == '0 && got.pid == (iso ? PidData0 : PidData1) && len == dev_mem_len[p],
          $sformatf("a periodic IN from port %0d: %p", p, got));
  endtask

  // An isochronous OUT that is still on the line when the frame ends: it is cut before the SOF.
  task automatic test_cut(int unsigned p);
    xact_req_t   first;
    xact_rsp_t   got;
    int unsigned cnt, last_busy;
    first               = request(p, XactOut, 11'd188);
    first.periodic      = 1'b1;
    first.iso           = 1'b1;
    first.split.ep_type = 2'd1;
    // From microframe 4 to the end of the frame, which is that of microframe 0
    for (int unsigned i = 0; i < 5; i++) begin
      while (frindex[2:0] != 3'(4 + i)) @(negedge clk);
      repeat (20) @(negedge clk);
      xreq         = first;
      xreq.uframe  = frindex[2:0];
      xreq.split.s = (i == 0);
      fill(188);
      transact(got);
      check(got.flags == '0, $sformatf("part %0d of an isochronous OUT: %p", i, got));
    end
    cnt       = 0;
    last_busy = 0;
    while (frindex[2:0] == 3'd0) begin
      @(negedge clk);
      cnt++;
      if (line_busy[p]) last_busy = cnt;
    end
    // The model doesn't stuff bits, which can take 7 cycles more for each of the last 11 bytes.
    check(cnt - last_busy > 100 && cnt - last_busy < 1000,
          $sformatf("the packet ended %0d cycles before the SOF", cnt - last_busy));
    wait_us(1000);
    check(port_state[p].enabled, "the port after the packet");
  endtask

  // Interrupt INs for both ports wait in the translator when port p goes away.
  task automatic test_periodic_drop(int unsigned p);
    xact_req_t   first [2];
    xact_rsp_t   got;
    logic [2:0]  start_uframe;
    int unsigned waited;
    while (frindex[2:0] != 3'd1) @(negedge clk);
    while (frindex[2:0] == 3'd1) @(negedge clk);
    repeat (20) @(negedge clk);
    start_uframe = frindex[2:0];
    for (int q = 0; q < 2; q++) begin
      first[q]               = request(q, XactIn, max_len(q));
      first[q].split.ep_type = 2'd3;
      xreq                   = first[q];
      transact(got);
      check(got.flags == '0, "a start-split for each port");
    end
    attach[p] = 1'b0;
    waited    = 0;
    while (port_state[p].connected) begin
      @(negedge clk);
      waited++;
    end
    check(waited < 7000, "the time of the disconnect");
    while (frindex[2:0] != start_uframe + 3'd2) @(negedge clk);
    repeat (20) @(negedge clk);
    complete(first[1 - p], got);
    check_in(1 - p, first[1 - p].slot, got);
  endtask

  // Until port p begins to send a packet with this identifier
  task automatic wait_packet(int unsigned p, pid_e pid);
    logic before_valid;
    before_valid = 1'b1;
    while (before_valid || !utmi_req[p].tx_valid || utmi_req[p].tx_data != pid_byte(pid)) begin
      before_valid = utmi_req[p].tx_valid;
      @(negedge clk);
    end
  endtask

  // A request to suspend port p comes at any time in its transactions, which end as they should.
  task automatic test_suspend_request(int unsigned p);
    logic        stop;
    int unsigned pkts_before;
    stop        = 1'b0;
    pkts_before = host_pkts[p];
    fork
      begin
        wait_us($urandom_range(200, 20));
        if ($urandom_range(2) != 0) begin
          // Between the token and the data
          wait_packet(p, PidOut);
          while (utmi_req[p].tx_valid) @(negedge clk);
          while (speed[p] != SpeedHigh && utmi_rsp[p].line_state != LineStateSe0) @(negedge clk);
          while (speed[p] != SpeedHigh && utmi_rsp[p].line_state == LineStateSe0) @(negedge clk);
        end
        repeat ($urandom_range(12)) @(negedge clk);
        port_suspend[p] = 1'b1;
        while (!port_state[p].suspended) @(negedge clk);
        stop = 1'b1;
      end
      begin
        while (!stop) begin
          xact_req_t   first;
          xact_rsp_t   got;
          int unsigned outs_before;
          first       = request(p, XactOut, 11'($urandom_range(32'(max_len(p)))));
          outs_before = outs[p];
          xreq        = first;
          fill(32'(first.len));
          transact(got);
          if (speed[p] != SpeedHigh && got.flags == '0) complete(first, got);
          // At high speed the other port still sends it. At full speed the port may be suspended
          // between the transaction and its result.
          if (got.flags.aborted || got.flags.timeout) begin
            check(speed[p] != SpeedHigh || outs[p] == outs_before, "an OUT without its answer");
          end else begin
            check(got.flags == '0 && got.pid == PidAck && outs[p] == outs_before + 1,
                  $sformatf("a transaction before the port is suspended: %p", got));
          end
        end
      end
    join
    check((host_pkts[p] - pkts_before) % 2 == 0, "a token without its data");
    port_suspend[p] = 1'b0;
  endtask

  // A transaction for a low-speed device behind a full-speed hub changes only its own port.
  logic other_low = 1'b0;
  logic this_low = 1'b0;
  initial begin
    forever begin
      @(negedge clk);
      if (utmi_req[xreq.split.port[1:0] == 2'd2].xcvr_select == XcvrLowOnFull) this_low = 1'b1;
      if (utmi_req[xreq.split.port[1:0] != 2'd2].xcvr_select == XcvrLowOnFull) other_low = 1'b1;
    end
  end

  initial begin
    xact_rsp_t   got;
    xact_req_t   first;
    int unsigned count [2];
    usb_speed_e  speeds [3];
    speeds = '{SpeedHigh, SpeedFull, SpeedLow};
    repeat (5) @(negedge clk);
    rst_n = 1'b1;
    wait_us(20);

    // Every pair of speeds
    foreach (speeds[i]) begin
      foreach (speeds[j]) begin
        plug(2'b11, speeds[i], speeds[j]);
        for (int unsigned n = 0; n < 25; n++) begin
          // Two PHYs with the same packet hold it up alike, for the bits that they stuff.
          stall = (i == j) ? '0 :
                  2'($urandom) & {speeds[i] == SpeedHigh, speeds[j] == SpeedHigh};
          out_and_in($urandom_range(1));
          if ($urandom_range(1) == 0) repeat ($urandom_range(1500)) @(negedge clk);
        end
        stall = '0;
        for (int unsigned p = 0; p < 2; p++) begin
          if (speed[p] != SpeedHigh) begin
            periodic_in(p, 1'b0);
            if (speed[p] == SpeedFull) periodic_in(p, 1'b1);
            // A split must name a port that has a full- or low-speed device.
            for (int unsigned n = 0; n < 4; n++) begin
              if (n == 0 || n == 3 || speed[2'(n) - 2'd1] == SpeedHigh) begin
                xreq            = request(p, XactIn, 8);
                xreq.split.port = 7'(n);
                transact(got);
                check(got.flags.aborted, "a split for a port that doesn't take it");
              end
            end
          end
        end
        count = sofs;
        wait_us(3000);
        for (int p = 0; p < 2; p++) begin
          check(sofs[p] - count[p] inside {[(speed[p] == SpeedHigh) ? 23 :
                                            (speed[p] == SpeedFull) ? 2 : 0 :
                                            (speed[p] == SpeedHigh) ? 25 :
                                            (speed[p] == SpeedFull) ? 4 : 0]},
                $sformatf("%0d SOFs on port %0d", sofs[p] - count[p], p));
        end
      end
    end

    // A split for a hub goes to all ports at high speed. There is none, and it gets no answer.
    plug(2'b11, SpeedHigh, SpeedHigh);
    first                = request(0, XactIn, 64);
    first.split.en       = 1'b1;
    first.addr           = 7'h33;
    first.split.hub_addr = 7'd9;
    first.split.port     = 7'd1;
    count                = host_pkts;
    xreq                 = first;
    transact(got);
    check(got.flags.timeout, $sformatf("a split for a hub that isn't there: %p", got));
    wait_us(1);
    check(host_pkts[0] == count[0] + 2 && host_pkts[1] == count[1] + 2, "its packets");

    // The packet is broken off on one port. A device on the other one doesn't notice, and one on
    // this port doesn't answer. If both are, the transaction is aborted.
    for (int unsigned i = 0; i < 60; i++) begin
      int unsigned p, outs_before;
      logic [1:0]  which;
      p           = $urandom_range(1);
      which       = 2'(i % 3 + 1);
      first       = request(p, XactOut, 11'($urandom_range(MaxLen, 100)));
      outs_before = outs[p];
      xreq        = first;
      fill(32'(first.len));
      fork
        transact(got);
        begin
          wait_packet(0, PidData0);
          repeat ($urandom_range(80, 12)) @(negedge clk);
          lose = which;
          repeat (2) @(negedge clk);
          lose = '0;
        end
      join
      wait_us(3);
      if (which == 2'b11) begin
        check(got.flags.aborted && outs[p] == outs_before, $sformatf("two aborts: %p", got));
      end else if (which[p]) begin
        check((got.flags.timeout || got.flags.aborted) && outs[p] == outs_before,
              $sformatf("an abort on the device's port: %p", got));
      end else begin
        check_out(p, first.slot, first.len, got);
      end
      out_and_in(p);
    end

    // One port is suspended and resumed while the other goes on.
    for (int unsigned p = 0; p < 2; p++) begin
      port_suspend[p] = 1'b1;
      fork
        begin
          while (!port_state[p].suspended) @(negedge clk);
          wait_us(3300);
          port_resume[p] = 1'b1;
          wait_us(500);
          port_resume[p] = 1'b0;
          while (port_state[p].suspended) @(negedge clk);
          port_suspend[p] = 1'b0;
        end
        begin
          repeat (300) out_and_in(1 - p);
        end
      join
      check(port_state[p].enabled, "a port after its resume");
      repeat (5) begin
        out_and_in(0);
        out_and_in(1);
      end
    end

    // One goes away, in the middle of the other's transactions.
    for (int unsigned p = 0; p < 2; p++) begin
      fork
        begin
          wait_us(50);
          attach[p] = 1'b0;
        end
        begin
          repeat (100) out_and_in(1 - p);
        end
      join
      check(!port_state[p].connected && port_state[1 - p].enabled, "one device is left");
      xreq = request(p, XactIn, 64);
      transact(got);
      check(got.flags.timeout, "a device that has gone");
      plug(2'(1 << p), SpeedHigh, SpeedHigh);
      out_and_in(p);
    end

    // A reset of port 1 alone, as when its PHY is lost
    fork
      begin
        wait_us(50);
        port1_rst_n = 1'b0;
        repeat (2) @(negedge clk);
        check(!port_state[1].connected && !port_state[1].enabled, "a port in reset");
        wait_us(10);
        attach[1] = 1'b0;
        wait_us(10);
        port1_rst_n = 1'b1;
      end
      begin
        repeat (100) out_and_in(0);
      end
    join
    plug(2'b10, SpeedHigh, SpeedHigh);
    out_and_in(1);
    out_and_in(0);

    // The same at any time in a transaction at full speed, which the translator's engine then ends
    for (int unsigned i = 0; i < 16; i++) begin
      plug(2'b11, SpeedFull, SpeedFull);
      fork
        begin
          wait_us($urandom_range(150, 5));
          repeat ($urandom_range(60)) @(negedge clk);
          port1_rst_n = 1'b0;
        end
        begin
          while (port1_rst_n) begin
            xreq = request(1, i[0] ? XactIn : XactOut, 64);
            transact(got);
            if (got.flags == '0) complete(xreq, got);
          end
        end
      join
      attach[1] = 1'b0;
      out_and_in(0);
      port1_rst_n = 1'b1;
    end

    // None at high speed: the engine for that gives up at once.
    plug(2'b11, SpeedLow, SpeedFull);
    xreq = request(0, XactIn, 64);
    xreq.split.en = 1'b0;
    transact(got);
    check(got.flags.aborted, "a high-speed transaction without a high-speed port");

    // What the translator holds for one port goes with that device, and not for the other.
    for (int unsigned i = 0; i < 8; i++) begin
      plug(2'b11, i[1] ? SpeedLow : SpeedFull, SpeedFull);
      out_and_in(0);
      out_and_in(1);
      if (i < 4) begin
        test_periodic_drop(32'(i[0]));
      end else begin
        test_drop(32'(i[0]), i[2] ^ i[1] ? 0 : 1100);
      end
    end

    plug(2'b11, SpeedFull, SpeedFull);
    for (int unsigned p = 0; p < 2; p++) begin
      this_low      = 1'b0;
      other_low     = 1'b0;
      first         = request(p, XactIn, 11'd8);
      first.addr    = 7'h33;
      first.split.s = 1'b1;
      device_transaction(p, first, got);
      check(got.pid == PidStall && this_low && !other_low, "a low-speed device behind a hub");
      out_and_in(p);
    end

    for (int unsigned i = 0; i < 12; i++) begin
      plug(2'b11, i[1] ? SpeedFull : SpeedHigh, i[1] ? SpeedFull : SpeedHigh);
      test_suspend_request(32'(i[0]));
    end

    plug(2'b11, SpeedFull, SpeedFull);
    for (int unsigned i = 0; i < 6; i++) test_cut(32'(i[0]));

    // Transactions at high speed go on while one at low speed runs on the other port.
    for (int unsigned p = 0; p < 2; p++) begin
      plug(2'b11, (p == 1) ? SpeedLow : SpeedHigh, (p == 1) ? SpeedHigh : SpeedLow);
      out_and_in(p);
      out_and_in(1 - p);
      first = request(p, XactIn, 8);
      xreq  = first;
      transact(got);
      longest = 0;
      count   = outs;
      repeat (20) begin
        xreq     = request(1 - p, XactOut, 64);
        fill(64);
        transact(got);
        check(got.flags == '0 && got.pid == PidAck, "an OUT at high speed");
      end
      check(longest < 1500 && outs[1 - p] == count[1 - p] + 20,
            $sformatf("a transaction at high speed took %0d cycles", longest));
      complete(first, got);
      check_in(p, first.slot, got);
    end

    for (int p = 0; p < 2; p++) begin
      check(broken_rules[p] == 0, $sformatf("%0d broken rules on port %0d", broken_rules[p], p));
    end
    if (errors == 0) begin
      $display("PASS usb_ehci_two_ports_tb");
    end else begin
      $display("FAIL usb_ehci_two_ports_tb: %0d errors", errors);
    end
    $finish;
  end

  initial begin
    repeat (2_000) #(600_000_000);
    $display("ERROR: the test does not end");
    $display("FAIL usb_ehci_two_ports_tb");
    $finish;
  end
endmodule
