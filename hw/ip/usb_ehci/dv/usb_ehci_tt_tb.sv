// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Unit test of usb_ehci_tt for control and bulk (run.sh): random splits for a few endpoints, with a
// model of the packet buffer, and one of usb_ehci_xact that gives random results. A reference model
// of the two buffers says what each split must be answered with, and what must run on the port.
// Prints PASS or FAIL.

module usb_ehci_tt_tb;
  import usb_ehci_pkg::*;

  logic        clk;
  logic        rst_n = 1'b0;
  int unsigned errors = 0;

  initial begin
    clk = 1'b0;
    forever #5 clk = !clk;
  end

  logic        req_valid = 1'b0;
  logic        rsp_ready = 1'b0;
  logic        req_ready, rsp_valid, xreq_valid, xrsp_ready, result;
  logic        xreq_ready = 1'b1;
  logic        xrsp_valid = 1'b0;
  xact_req_t   req = '0;
  xact_req_t   xreq;
  xact_rsp_t   rsp;
  xact_rsp_t   xrsp = '0;
  logic [12:0] buf_raddr, buf_waddr;
  logic [7:0]  buf_rdata, buf_wdata, xbuf_rdata;
  logic        buf_we;
  logic [12:0] xbuf_raddr = '0;
  logic [12:0] xbuf_waddr = '0;
  logic [7:0]  xbuf_wdata = '0;
  logic        xbuf_we = 1'b0;
  logic        enabled = 1'b0;
  usb_speed_e  speed = SpeedFull;
  logic        uframe = 1'b0;
  logic [15:0] xtime_left;

  logic        stream, stream_open, unused_stream;
  logic [10:0] stream_len;
  assign unused_stream = ^{stream, stream_open, stream_len};
  logic unused_port;
  usb_ehci_tt u_dut (
    .clk_i       (clk),
    .rst_ni      (rst_n),
    .req_valid_i (req_valid),
    .req_ready_o (req_ready),
    .req_i       (req),
    .rsp_valid_o (rsp_valid),
    .rsp_ready_i (rsp_ready),
    .rsp_o       (rsp),
    .buf_raddr_o (buf_raddr),
    .buf_rdata_i (buf_rdata),
    .buf_we_o    (buf_we),
    .buf_waddr_o (buf_waddr),
    .buf_wdata_o (buf_wdata),
    .pass_i      (speed == SpeedHigh),
    .enabled_i   (enabled),
    .speed_i     (speed),
    .uframe_i    (uframe),
    .uframe_num_i('0),
    .time_left_i ('1),
    .result_o    (result),
    .xport_o     (unused_port),
    .xtime_left_o(xtime_left),
    .xreq_valid_o(xreq_valid),
    .xreq_ready_i(xreq_ready),
    .xreq_o      (xreq),
    .xrsp_valid_i(xrsp_valid),
    .xrsp_ready_o(xrsp_ready),
    .xrsp_i      (xrsp),
    .xstream_o   (stream),
    .xstream_open_o(stream_open),
    .xstream_len_o(stream_len),
    .xbuf_raddr_i(xbuf_raddr),
    .xbuf_rdata_o(xbuf_rdata),
    .xbuf_we_i   (xbuf_we),
    .xbuf_waddr_i(xbuf_waddr),
    .xbuf_wdata_i(xbuf_wdata)
  );

  // The packet buffer
  logic [7:0] slots [8192];
  always_ff @(posedge clk) begin
    buf_rdata <= slots[buf_raddr];
    if (buf_we) slots[buf_waddr] <= buf_wdata;
  end

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      if (errors < 20) $display("ERROR at %0t: %s", $time, what);
    end
  endtask

  ///////////////////
  // The reference //
  ///////////////////

  // Endpoints: control, bulk in both directions with the same number, and others that differ from
  // these in the address or number only
  localparam int unsigned NumEndps = 6;
  typedef struct {
    logic [6:0] addr;
    logic [3:0] endp;
    logic       control;
    logic       is_in;    // of a bulk endpoint
    logic       low;
  } endp_t;
  endp_t endps [NumEndps];
  initial begin
    endps[0] = '{addr: 7'd5, endp: 4'd0, control: 1'b1, is_in: 1'b0, low: 1'b0};
    endps[1] = '{addr: 7'd5, endp: 4'd2, control: 1'b0, is_in: 1'b0, low: 1'b0};
    endps[2] = '{addr: 7'd5, endp: 4'd2, control: 1'b0, is_in: 1'b1, low: 1'b0};
    endps[3] = '{addr: 7'd6, endp: 4'd0, control: 1'b1, is_in: 1'b0, low: 1'b1};
    endps[4] = '{addr: 7'd6, endp: 4'd2, control: 1'b0, is_in: 1'b0, low: 1'b0};
    endps[5] = '{addr: 7'd5, endp: 4'd3, control: 1'b0, is_in: 1'b1, low: 1'b0};
  end

  typedef enum int unsigned {RefNone, RefWaiting, RefRunning, RefDone} ref_state_e;
  typedef struct {
    ref_state_e  state;
    xact_kind_e  kind;
    logic        data1;
    int unsigned len;
    logic [7:0]  bytes [64];
    int unsigned order;      // when it was taken
    int unsigned tries;
    logic [3:0]  pid;
    int unsigned uframes;    // since the result
  } ref_t;
  ref_t        held [NumEndps];
  int unsigned order = 0;

  function automatic int unsigned num_held();
    num_held = 0;
    foreach (held[e]) if (held[e].state != RefNone) num_held++;
  endfunction

  task automatic drop_all();
    foreach (held[e]) held[e].state = RefNone;
  endtask

  // Microframes, with the age of the results
  int unsigned dropped_old = 0;
  logic        quick_uframes = 1'b0;
  initial begin
    forever begin
      repeat ($urandom_range(quick_uframes ? 6 : 400, 2)) @(negedge clk);
      uframe = 1'b1;
      @(posedge clk);
      foreach (held[e]) begin
        if (held[e].state == RefDone) begin
          held[e].uframes++;
          if (held[e].uframes > 64) begin
            held[e].state = RefNone;
            dropped_old++;
          end
        end
      end
      @(negedge clk);
      uframe = 1'b0;
    end
  end

  //////////////
  // The port //
  //////////////

  int unsigned runs = 0;
  int unsigned run_errors = 0;
  int unsigned stalled = 0;
  int unsigned not_fitting = 0;
  int unsigned results = 0;
  int unsigned want_results = 0;
  int unsigned low_on_full = 0;
  logic        on_port = 1'b0;
  logic        lost = 1'b0;       // the port was disabled in it
  initial begin
    forever begin
      @(negedge clk);
      if (!enabled) lost = 1'b1;
    end
  end
  initial begin
    forever begin
      @(posedge clk);
      results += 32'(result);
    end
  end

  task automatic run_one(xact_req_t r);
    int unsigned first, len;
    logic [2:0]  e;
    logic        bad;
    xact_rsp_t   a;
    logic [7:0]  bytes [64];
    // The one that has waited longest
    first = NumEndps;
    foreach (held[i]) begin
      if (held[i].state == RefWaiting && (first == NumEndps || held[i].order < held[first].order))
        first = i;
    end
    check(first != NumEndps, "a transaction that nobody asked for");
    if (first == NumEndps) return;
    e = 3'(first);
    check(r.kind == held[e].kind && r.addr == endps[e].addr && r.endp == endps[e].endp &&
          r.data1 == held[e].data1 && 32'(r.len) == held[e].len && !r.split.en && !r.iso &&
          !r.periodic && r.uframe == '0 &&
          r.low_on_full == (endps[e].low && speed == SpeedFull), "the transaction on the port");
    held[e].state = RefRunning;
    low_on_full  += 32'(r.low_on_full);
    lost          = 1'b0;
    runs++;
    @(negedge clk);
    check(xtime_left == '1, "the whole time that is left");
    // The payload, slower than the copies, so that they overlap
    for (int unsigned i = 0; r.kind != XactIn && i < held[e].len; i++) begin
      xbuf_raddr = {r.slot, 10'(i)};
      repeat ($urandom_range(4, 1)) @(negedge clk);
      check(lost || xbuf_rdata == held[e].bytes[i], $sformatf("payload byte %0d to send", i));
    end
    a = '0;
    unique case ($urandom_range(9))
      0:       a.flags.not_attempted = 1'b1;
      1, 2, 3: a.flags = 7'(1 << $urandom_range(5));
      4:       a.pid = PidNak;
      5:       a.pid = PidStall;
      6:       a.pid = (r.kind == XactIn) ? PidAck : 1'($urandom) ? PidData0 : PidNyet;
      default: a.pid = (r.kind != XactIn) ? PidAck : 1'($urandom) ? PidData0 : PidData1;
    endcase
    bad = (a.flags != '0) || a.pid == PidNyet ||
          ((r.kind == XactIn) ? (a.pid == PidAck) : (a.pid == PidData0));
    len = 0;
    if (r.kind == XactIn && (bad || a.pid == PidData0 || a.pid == PidData1)) begin
      len = $urandom_range(held[e].len);
      if (1'($urandom)) len = held[e].len;
      for (int unsigned i = 0; i < len; i++) begin
        xbuf_we    = 1'b1;
        xbuf_waddr = {r.slot, 10'(i)};
        xbuf_wdata = 8'($urandom);
        bytes[i]   = xbuf_wdata;
        @(negedge clk);
        xbuf_we = 1'b0;
        repeat ($urandom_range(3)) @(negedge clk);
      end
    end
    a.len = 11'(len);
    // Whatever came with an error
    if (a.flags != '0) a.pid = 4'($urandom);
    repeat ($urandom_range(100)) @(negedge clk);
    xrsp       = a;
    xrsp_valid = 1'b1;
    // The answer to a split in this cycle doesn't know it yet.
    #1;
    check(xrsp_ready, "the result is taken");
    @(posedge clk);
    if (lost || !enabled) begin
      // Nothing is kept of it.
    end else if (a.flags.not_attempted) begin
      not_fitting++;
      held[e].state = RefWaiting;
    end else if (bad && held[e].tries < 2) begin
      run_errors++;
      held[e].tries++;
      held[e].state = RefWaiting;
    end else begin
      if (bad) stalled++;
      want_results++;
      held[e].state   = RefDone;
      held[e].uframes = 0;
      held[e].pid     = bad ? PidStall : a.pid;
      held[e].len     = bad ? 0 : len;
      held[e].bytes   = bytes;
    end
    @(negedge clk);
    xrsp_valid = 1'b0;
    xrsp       = '1;
    if (a.flags.not_attempted && !lost) begin
      // Not again before the next microframe
      while (!uframe && enabled) begin
        check(!xreq_valid, "it waits for time in the frame");
        @(negedge clk);
      end
    end
  endtask

  // With the port at high speed the requests must pass through unchanged.
  int unsigned passed = 0;
  xact_rsp_t   passed_rsp;
  task automatic pass_one(xact_req_t r);
    check(req_valid && r == req, "the request that is passed through");
    @(negedge clk);
    for (int unsigned i = 0; i < 20; i++) begin
      xbuf_raddr = 13'($urandom);
      xbuf_waddr = 13'($urandom);
      xbuf_wdata = 8'($urandom);
      xbuf_we    = 1'b1;
      #1;
      check(buf_raddr == xbuf_raddr && buf_we && buf_waddr == xbuf_waddr &&
            buf_wdata == xbuf_wdata, "the packet buffer is passed through");
      @(negedge clk);
      check(xbuf_rdata == buf_rdata, "the data of the packet buffer");
    end
    xbuf_we    = 1'b0;
    passed_rsp = $bits(xact_rsp_t)'($urandom);
    xrsp       = passed_rsp;
    xrsp_valid = 1'b1;
    #1;
    while (!xrsp_ready) @(negedge clk) #1;
    @(negedge clk);
    xrsp_valid = 1'b0;
    passed++;
  endtask

  initial begin
    xact_req_t r;
    @(negedge clk);
    forever begin
      // Each cycle, also the one in which the last transaction ends
      #1;
      if (xreq_valid && xreq_ready) begin
        r = xreq;
        @(posedge clk);
        #1;
        xreq_ready = 1'b0;
        on_port    = 1'b1;
        if (speed == SpeedHigh) begin
          pass_one(r);
        end else begin
          run_one(r);
        end
        xreq_ready = 1'b1;
        on_port    = 1'b0;
      end else begin
        @(negedge clk);
      end
    end
  end

  ////////////
  // Splits //
  ////////////

  // Sends req and waits for the answer.
  task automatic transact(output xact_rsp_t a);
    req_valid = 1'b1;
    #1;
    while (!req_ready) @(negedge clk) #1;
    @(negedge clk);
    req_valid = 1'b0;
    #1;
    while (!rsp_valid) @(negedge clk) #1;
    repeat ($urandom_range(3)) @(negedge clk);
    a         = rsp;
    rsp_ready = 1'b1;
    @(negedge clk);
    rsp_ready = 1'b0;
  endtask

  int unsigned acks = 0;
  int unsigned full = 0;      // NAKs because both buffers were taken
  int unsigned busy = 0;      // and because the endpoint's was on the port
  int unsigned replaced = 0;
  int unsigned nyets = 0;
  int unsigned collected = 0;
  int unsigned unknown = 0;

  function automatic xact_req_t split_req(logic [2:0] e, logic complete, xact_kind_e kind);
    split_req                = '0;
    split_req.kind           = kind;
    split_req.addr           = endps[e].addr;
    split_req.endp           = endps[e].endp;
    split_req.data1          = 1'($urandom);
    split_req.slot           = 3'($urandom);
    split_req.split.en       = 1'b1;
    split_req.split.complete = complete;
    split_req.split.hub_addr = 7'($urandom);
    split_req.split.port     = 7'($urandom);
    split_req.split.s        = endps[e].low;
    split_req.split.ep_type  = endps[e].control ? 2'd0 : 2'd2;
  endfunction

  // What is held when the translator looks at a split, which is in the cycle after it takes it.
  // Afterwards the port may change it.
  task automatic start_split(logic [2:0] e);
    xact_rsp_t   a;
    ref_state_e  before_state;
    int unsigned before_held;
    logic [7:0]  bytes [64];
    logic        taken;
    xact_kind_e  kind;
    kind = endps[e].is_in ? XactIn : XactOut;
    if (endps[e].control) kind = xact_kind_e'($urandom_range(2));
    req     = split_req(e, 1'b0, kind);
    req.len = 11'($urandom_range(3) == 0 ? $urandom_range(64) : 64);
    foreach (bytes[i]) begin
      bytes[i]                    = 8'($urandom);
      slots[{req.slot, 10'(i)}] = bytes[i];
    end
    req_valid = 1'b1;
    #1;
    while (!req_ready) @(negedge clk) #1;
    @(negedge clk);
    req_valid    = 1'b0;
    before_state = held[e].state;
    before_held  = num_held();
    taken        = enabled && before_state != RefRunning &&
                   (before_state != RefNone || before_held < 2);
    if (taken) begin
      order++;
      held[e] = '{state: RefWaiting, kind: kind, data1: req.data1, len: 32'(req.len),
                  bytes: bytes, order: order, tries: 0, pid: '0, uframes: 0};
      if (before_state != RefNone) replaced++;
    end
    #1;
    while (!rsp_valid) @(negedge clk) #1;
    a = rsp;
    if (taken) begin
      check(a.flags == '0 && a.pid == PidAck, "a start-split that is taken");
      acks++;
    end else if (!enabled) begin
      check(a.flags.aborted && a.len == '0, "a start-split without a port");
    end else begin
      check(a.flags == '0 && a.pid == PidNak, "a start-split that must wait");
      if (before_state == RefRunning) busy++;
      else full++;
    end
    rsp_ready = 1'b1;
    @(negedge clk);
    rsp_ready = 1'b0;
  endtask

  task automatic complete_split(logic [2:0] e);
    xact_rsp_t  a;
    ref_t       earlier;
    xact_kind_e kind;
    logic       ok;
    kind = endps[e].is_in ? XactIn : XactOut;
    if (endps[e].control) kind = held[e].kind;
    req       = split_req(e, 1'b1, kind);
    req.len   = 11'd64;
    req_valid = 1'b1;
    #1;
    while (!req_ready) @(negedge clk) #1;
    @(negedge clk);
    req_valid = 1'b0;
    earlier    = held[e];
    if (earlier.state == RefDone) held[e].state = RefNone;
    #1;
    while (!rsp_valid) @(negedge clk) #1;
    a  = rsp;
    ok = (a.flags == '0);
    unique case (earlier.state)
      RefNone: begin
        check(ok && a.pid == PidStall, "a complete-split without a start-split");
        unknown++;
      end
      RefDone: begin
        check(ok && a.pid == earlier.pid && 32'(a.len) == earlier.len,
              $sformatf("the result: PID 0x%x and %0d bytes, not 0x%x and %0d", a.pid, a.len,
                        earlier.pid, earlier.len));
        for (int unsigned i = 0; i < earlier.len; i++) begin
          if (slots[{req.slot, 10'(i)}] != earlier.bytes[i]) begin
            check(1'b0, $sformatf("byte %0d of %0d received", i, earlier.len));
            break;
          end
        end
        collected++;
      end
      default: begin
        check(ok && a.pid == PidNyet, "a complete-split before the result");
        nyets++;
      end
    endcase
    rsp_ready = 1'b1;
    @(negedge clk);
    rsp_ready = 1'b0;
  endtask

  // A result is there for 8 frames, and then no more.
  task automatic test_age(logic in_time);
    drop_all();
    enabled = 1'b0;
    while (on_port) @(negedge clk);
    repeat (2) @(negedge clk);
    enabled = 1'b1;
    start_split(3'd1);
    while (held[1].state != RefDone) @(negedge clk);
    while (held[1].state == RefDone && (!in_time || held[1].uframes != 64)) @(negedge clk);
    check((held[1].state == RefDone) == in_time, "the age of the result");
    complete_split(3'd1);
  endtask

  // What the translator doesn't do
  task automatic test_refused();
    xact_rsp_t a;
    req     = split_req(1, 1'b0, XactOut);
    req.len = 11'd65;
    transact(a);
    check(a.flags.aborted && a.len == '0, "a packet that is too long");
    req.len      = 11'd8;
    req.split.en = 1'b0;
    transact(a);
    check(a.flags.aborted && a.pid == '0, "a transaction without a split");
    check(num_held() < 3, "nothing is held of them");
  endtask

  initial begin
    xact_rsp_t   a;
    logic [2:0]  e;
    foreach (held[i]) held[i].state = RefNone;
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    repeat (3) @(negedge clk);
    start_split(0);
    for (int unsigned round = 0; round < 60; round++) begin
      speed   = usb_speed_e'(round[0] ? SpeedLow : SpeedFull);
      enabled = 1'b1;
      for (int unsigned i = 0; i < 150; i++) begin
        e = 3'($urandom_range(NumEndps - 1));
        if ((held[e].state == RefNone) != ($urandom_range(5) == 0)) start_split(e);
        else complete_split(e);
        if ($urandom_range(1) == 0) repeat ($urandom_range(300)) @(negedge clk);
        if ($urandom_range(30) == 0) test_refused();
        if ($urandom_range(60) == 0) begin
          quick_uframes = 1'b1;
          repeat (600) @(negedge clk);
          quick_uframes = 1'b0;
        end
      end
      if (round < 4) test_age(round[0]);
      // The port is disabled, whatever goes on.
      repeat ($urandom_range(200)) @(negedge clk);
      enabled = 1'b0;
      drop_all();
      @(negedge clk);
      drop_all();
      start_split(3'($urandom_range(NumEndps - 1)));
      if (round[1]) begin
        // At high speed, also while the last transaction is still on the port
        speed = SpeedHigh;
        for (int unsigned i = 0; i < 20; i++) begin
          enabled = 1'($urandom);
          req     = {$bits(xact_req_t){1'b0}} | $bits(xact_req_t)'({$urandom, $urandom});
          transact(a);
          check(a == passed_rsp, "the result that is passed through");
        end
        enabled = 1'b0;
      end else begin
        // Enabled again while the last transaction is still on the port: what it receives must not
        // get into the new ones.
        enabled = 1'b1;
        repeat (3) start_split(3'($urandom_range(NumEndps - 1)));
        repeat (1500) @(negedge clk);
        enabled = 1'b0;
        drop_all();
        @(negedge clk);
        drop_all();
      end
      while (on_port) @(negedge clk);
      repeat (3) @(negedge clk);
    end
    check(results == want_results, $sformatf("%0d results, not %0d", results, want_results));
    $display("%0d taken, %0d replaced, NAKs: %0d full, %0d busy; %0d NYETs, %0d collected", acks,
             replaced, full, busy, nyets, collected);
    $display("%0d on the port, %0d errors, %0d stalled, %0d too late, %0d low-speed, %0d old", runs,
             run_errors, stalled, not_fitting, low_on_full, dropped_old);
    check(replaced > 100 && full > 100 && busy > 50 && nyets > 100 && collected > 500 &&
          unknown > 100 && stalled > 50 && not_fitting > 100 && low_on_full > 100 &&
          dropped_old > 20 && passed == 600, "enough of each");
    if (errors == 0) $display("PASS usb_ehci_tt_tb");
    else $display("FAIL usb_ehci_tt_tb: %0d errors", errors);
    $finish;
  end

  initial begin
    #60us;
    $display("FAIL usb_ehci_tt_tb: timeout");
    $finish;
  end

endmodule
