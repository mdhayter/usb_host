// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Unit test of usb_ehci_tt for interrupt endpoints (run.sh), in microframes of their real length.
// Random splits for many endpoints, with bulk ones between them, and a model of usb_ehci_xact that
// takes the time of a transaction. A reference has each transaction's microframe, and from that
// when it may run, when it is dropped, and what a complete-split must get.
// Prints PASS or FAIL.

module usb_ehci_tt_int_tb;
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
  logic        xreq_ready = 1'b0;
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
  logic [13:0] frindex = 14'd5;
  logic [15:0] time_left, xtime_left;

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
    .uframe_num_i(frindex[2:0]),
    .time_left_i (time_left),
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

  ////////////
  // Frames //
  ////////////

  localparam int unsigned UframeCycles = 7500;
  int unsigned cnt = 0;             // cycles of this microframe
  int unsigned uframes = 0;         // all of them
  int unsigned to_sof;              // whole microframes until the SOF, at the start of microframe 1
  assign to_sof    = 32'(3'(3'd0 - frindex[2:0])) + 1;
  assign time_left = 16'(to_sof * UframeCycles - cnt - 1);

  ///////////////////
  // The reference //
  ///////////////////

  localparam int unsigned NumEndps = 24;
  localparam int unsigned NumEntries = 16;
  localparam logic [6:0]  BulkAddr = 7'd5;
  typedef enum int unsigned {RefNone, RefWaiting, RefRunning, RefDone} ref_state_e;
  typedef struct {
    ref_state_e  state;
    int unsigned uframe;       // of its start-split
    int unsigned order;
    logic        data1;
    logic [10:0] len;
    logic [7:0]  bytes [64];
    logic [3:0]  pid;
    int unsigned place;        // in the ring of entries
  } ref_t;
  ref_t        held [NumEndps];
  logic        used [NumEntries];
  int unsigned next_place = 0;
  int unsigned order = 0;
  logic        per_hold = 1'b0;     // one didn't fit in this microframe
  int unsigned too_old = 0;
  int unsigned too_late = 0;
  int unsigned uncollected = 0;

  // Endpoints in pairs, OUT and IN with the same number, those of one device at low speed
  typedef struct {
    logic [6:0] addr;
    logic [3:0] endp;
    logic       low;
  } endp_t;
  endp_t endps [NumEndps];
  initial begin
    foreach (endps[i]) endps[i] = '{addr: 7'(10 + i / 8), endp: 4'(1 + (i % 8) / 2),
                                    low: (i / 8 == 1)};
  end

  function automatic logic ep_low(logic [4:0] e);
    return (speed == SpeedLow) || endps[e].low;
  endfunction

  function automatic int unsigned age(logic [4:0] e);
    return uframes - held[e].uframe;
  endfunction

  task automatic drop(logic [4:0] e);
    held[e].state        = RefNone;
    used[held[e].place]  = 1'b0;
  endtask

  // The oldest one that may run, or NumEndps
  function automatic int unsigned next_run();
    next_run = NumEndps;
    foreach (held[e]) begin
      if (held[e].state == RefWaiting && (next_run == NumEndps ||
                                          held[e].order < held[next_run].order)) next_run = e;
    end
    if (next_run != NumEndps && age(5'(next_run)) == 0) next_run = NumEndps;
  endfunction

  initial begin
    forever begin
      @(negedge clk);
      uframe = 1'b0;
      cnt++;
      if (cnt == UframeCycles) begin
        cnt    = 0;
        uframe = 1'b1;
        uframes++;
        frindex++;
        per_hold = 1'b0;
        foreach (held[e]) begin
          if (held[e].state == RefWaiting && age(5'(e)) == 4) begin
            drop(5'(e));
            too_old++;
          end
          if (held[e].state == RefDone && age(5'(e)) == 5) begin
            drop(5'(e));
            uncollected++;
          end
        end
      end
    end
  end

  //////////////
  // The port //
  //////////////

  int unsigned runs = 0;
  int unsigned bulk_runs = 0;
  int unsigned not_fitting = 0;
  int unsigned not_before_drop = 0;
  int unsigned run_errors = 0;
  logic        lost = 1'b0;       // the port was disabled in it

  task automatic run_one(xact_req_t r);
    int unsigned e, needed, limit, taken, len;
    xact_rsp_t   a;
    logic        bad, low;
    logic [7:0]  bytes [64];
    e    = next_run();
    lost = 1'b0;
    if (r.addr == BulkAddr) begin
      check(e == NumEndps || per_hold, "interrupt transactions go first");
      bulk_runs++;
      limit  = 32'(time_left) - 1;
      needed = 1000 + 48 * 64;
    end else begin
      check(e != NumEndps && !per_hold && r.addr == endps[e].addr && r.endp == endps[e].endp &&
            r.kind == (e[0] ? XactIn : XactOut) && r.data1 == held[e].data1 &&
            r.len == held[e].len && !r.iso && r.uframe == '0 && !r.split.en && !r.periodic &&
            r.low_on_full == (ep_low(5'(e)) && speed == SpeedFull), "the interrupt transaction");
      if (e == NumEndps) return;
      runs++;
      held[e].state = RefRunning;
      limit  = (4 - age(5'(e))) * UframeCycles - cnt - 1;
      needed = ep_low(5'(e)) ? 8000 + 384 * 32'(r.len) : 1000 + 48 * 32'(r.len);
      if (32'(time_left) - 1 < limit) limit = 32'(time_left) - 1;
    end
    @(negedge clk);
    #1;
    check(32'(xtime_left) <= limit + 1 && 32'(xtime_left) + 3 >= limit,
          $sformatf("the time for it is %0d and not %0d", xtime_left, limit));
    a   = '0;
    low = (speed == SpeedLow) || r.low_on_full;
    bad = 1'b0;
    len = 0;
    if (32'(xtime_left) < needed) begin
      a.flags.not_attempted = 1'b1;
      not_fitting++;
      if (32'(time_left) > needed) not_before_drop++;
      repeat (3) @(negedge clk);
    end else begin
      // The token goes first.
      repeat (100) @(negedge clk);
      for (int unsigned i = 0; r.kind != XactIn && i < 32'(r.len); i++) begin
        xbuf_raddr = {r.slot, 10'(i)};
        @(negedge clk);
        if (r.addr != BulkAddr) check(lost || xbuf_rdata == held[e].bytes[i], "a byte to send");
      end
      unique case ($urandom_range(7))
        0:       a.flags = 7'(1 << $urandom_range(5));
        1:       a.pid = PidNak;
        2:       a.pid = PidStall;
        3:       a.pid = (r.kind == XactIn) ? PidAck : PidNyet;
        default: a.pid = (r.kind != XactIn) ? PidAck : 1'($urandom) ? PidData0 : PidData1;
      endcase
      bad = (a.flags != '0) || a.pid == PidNyet || (r.kind == XactIn && a.pid == PidAck);
      if (r.kind == XactIn && (bad || a.pid == PidData0 || a.pid == PidData1)) begin
        len = $urandom_range(32'(r.len));
        for (int unsigned i = 0; i < len; i++) begin
          xbuf_we    = 1'b1;
          xbuf_waddr = {r.slot, 10'(i)};
          xbuf_wdata = 8'($urandom);
          bytes[i]   = xbuf_wdata;
          @(negedge clk);
        end
        xbuf_we = 1'b0;
      end
      a.len = 11'(len);
      taken = $urandom_range(needed - 200, needed / 4);
      if (low && 1'($urandom)) taken = needed - 200;
      if (taken > 32'(r.len) + 100) repeat (taken - 32'(r.len) - 100) @(negedge clk);
    end
    // Not in the cycle in which a split is looked at or a microframe begins
    while (cnt < 5 || cnt > UframeCycles - 5) @(negedge clk);
    xrsp       = a;
    xrsp_valid = 1'b1;
    #1;
    check(xrsp_ready, "the result is taken");
    @(posedge clk);
    if (r.addr == BulkAddr || lost || !enabled) begin
      // Only the interrupt side is checked here.
    end else if (a.flags.not_attempted) begin
      held[e].state = RefWaiting;
      per_hold      = 1'b1;
      if (age(5'(e)) >= 4) begin
        drop(5'(e));
        too_late++;
      end
    end else begin
      check(age(5'(e)) < 4, "it has ended in time");
      run_errors   += 32'(bad);
      held[e].state = RefDone;
      held[e].pid   = bad ? PidPreErr : a.pid;
      held[e].len   = bad ? '0 : a.len;
      held[e].bytes = bytes;
    end
    @(negedge clk);
    xrsp_valid = 1'b0;
    xrsp       = '1;
  endtask

  logic on_port = 1'b0;
  initial begin
    xact_req_t r;
    @(negedge clk);
    forever begin
      #1;
      if (xreq_valid && cnt > 3) begin
        // Some start just before the next microframe.
        if ($urandom_range(15) == 0) begin
          while (cnt < UframeCycles - 8) @(negedge clk);
          #1;
          if (!xreq_valid) continue;
        end
        xreq_ready = 1'b1;
        #1;
        r = xreq;
        @(posedge clk);
        #1;
        xreq_ready = 1'b0;
        on_port    = 1'b1;
        run_one(r);
        on_port = 1'b0;
      end else begin
        @(negedge clk);
      end
    end
  end
  initial begin
    forever begin
      @(negedge clk);
      if (!enabled) lost = 1'b1;
    end
  end

  ////////////
  // Splits //
  ////////////

  int unsigned starts = 0;
  int unsigned full = 0;
  int unsigned replaced = 0;
  int unsigned late = 0;
  int unsigned nyets = 0;
  int unsigned collected = 0;
  int unsigned bulks = 0;

  // Until the split has been taken, not next to the beginning of a microframe
  task automatic send();
    while (cnt < 5 || cnt > UframeCycles - 10) @(negedge clk);
    req.uframe = req.periodic ? frindex[2:0] : 3'($urandom);
    req_valid  = 1'b1;
    #1;
    while (!req_ready) @(negedge clk) #1;
    @(negedge clk);
    req_valid = 1'b0;
  endtask

  task automatic get(output xact_rsp_t a);
    #1;
    while (!rsp_valid) @(negedge clk) #1;
    a         = rsp;
    rsp_ready = 1'b1;
    @(negedge clk);
    rsp_ready = 1'b0;
  endtask

  task automatic set_req(logic [4:0] e, logic complete);
    req                = '0;
    req.periodic       = 1'b1;
    req.kind           = e[0] ? XactIn : XactOut;
    req.addr           = endps[e].addr;
    req.endp           = endps[e].endp;
    req.data1          = 1'($urandom);
    req.slot           = 3'($urandom);
    req.len            = 11'($urandom_range(ep_low(5'(e)) ? 8 : 64));
    req.split.en       = 1'b1;
    req.split.complete = complete;
    req.split.hub_addr = 7'($urandom);
    req.split.port     = 7'($urandom);
    req.split.s        = ep_low(5'(e));
    req.split.ep_type  = 2'd3;
  endtask

  task automatic start_split(logic [4:0] e);
    xact_rsp_t  a;
    logic [7:0] bytes [64];
    set_req(5'(e), 1'b0);
    foreach (bytes[i]) begin
      bytes[i]                  = 8'($urandom);
      slots[{req.slot, 10'(i)}] = bytes[i];
    end
    send();
    if (enabled) begin
      starts++;
      if (held[e].state == RefRunning) begin
        check(1'b0, "the test must not start an endpoint that is on the port");
      end else if (used[next_place]) begin
        full++;
      end else begin
        if (held[e].state != RefNone) begin
          replaced++;
          drop(5'(e));
        end
        order++;
        held[e] = '{state: RefWaiting, uframe: uframes, order: order, data1: req.data1,
                    len: req.len, bytes: bytes, pid: '0, place: next_place};
        used[next_place] = 1'b1;
        next_place       = (next_place + 1) % NumEntries;
      end
    end
    get(a);
    check(enabled ? a == '0 : a.flags.aborted, "a start-split has no answer");
  endtask

  task automatic complete_split(logic [4:0] e);
    xact_rsp_t a;
    ref_t      earlier;
    set_req(5'(e), 1'b1);
    send();
    earlier = held[e];
    if (earlier.state == RefDone) drop(5'(e));
    get(a);
    if (earlier.state == RefDone) begin
      collected++;
      check(a.flags == '0 && a.pid == earlier.pid && a.len == earlier.len,
            $sformatf("the result: PID 0x%x and %0d bytes, not 0x%x and %0d", a.pid, a.len,
                      earlier.pid, earlier.len));
      for (int unsigned i = 0; i < 32'(earlier.len); i++) begin
        if (slots[{req.slot, 10'(i)}] != earlier.bytes[i]) begin
          check(1'b0, $sformatf("byte %0d of %0d received", i, earlier.len));
          break;
        end
      end
    end else begin
      nyets++;
      check(a.flags == '0 && a.pid == PidNyet && a.len == '0, "a complete-split without a result");
    end
  endtask

  // One for another microframe changes nothing.
  task automatic late_split();
    xact_rsp_t a;
    set_req(5'($urandom_range(NumEndps - 1)), 1'($urandom));
    while (cnt < 5 || cnt > UframeCycles - 10) @(negedge clk);
    req.uframe = frindex[2:0] - 3'($urandom_range(7, 1));
    req_valid  = 1'b1;
    @(negedge clk);
    req_valid = 1'b0;
    get(a);
    late++;
    check(a.flags.not_attempted && a.pid == '0 && a.len == '0, "a split that comes too late");
  endtask

  task automatic bulk_split();
    xact_rsp_t a;
    set_req(1, 1'($urandom));
    req.periodic      = 1'b0;
    req.addr          = BulkAddr;
    req.len           = 11'd64;
    req.split.ep_type = 2'd2;
    req.split.s       = 1'b0;
    send();
    get(a);
    bulks++;
    check(a.flags == '0 && (a.len == '0 || a.pid == PidData0 || a.pid == PidData1),
          "a bulk split");
  endtask

  initial begin
    int unsigned burst;
    logic [4:0]  e;
    foreach (held[i]) held[i].state = RefNone;
    foreach (used[i]) used[i] = 1'b0;
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    for (int unsigned round = 0; round < 8; round++) begin
      speed   = round[1] ? SpeedLow : SpeedFull;
      enabled = 1'b1;
      for (int unsigned i = 0; i < 160; i++) begin
        // Some microframes have many, others few.
        burst = ($urandom_range(5) == 0) ? 24 : $urandom_range(8);
        if (round[0]) burst = $urandom_range(2);
        for (int unsigned k = 0; k < burst; k++) begin
          e = 5'($urandom_range(NumEndps - 1));
          // Often one with a result
          if ($urandom_range(2) == 0) begin
            foreach (held[i]) if (held[i].state == RefDone) e = 5'(i);
          end
          if (held[e].state == RefNone) begin
            if ($urandom_range(7) != 0) start_split(e);
            else complete_split(e);
          end else if (held[e].state != RefRunning && $urandom_range(15) == 0) begin
            start_split(e);
          end else if (age(e) != 0) begin
            complete_split(e);
          end
          if ($urandom_range(3) == 0) bulk_split();
          if ($urandom_range(15) == 0) late_split();
          repeat ($urandom_range(300)) @(negedge clk);
        end
        while (cnt > 100) @(negedge clk);
        while (cnt <= 100) @(negedge clk);
      end
      enabled = 1'b0;
      @(posedge clk);
      foreach (held[i]) held[i].state = RefNone;
      foreach (used[i]) used[i] = 1'b0;
      @(negedge clk);
      start_split(0);
      // It may be enabled again while the lost transaction is still on the port.
      while (on_port && round[2]) @(negedge clk);
      foreach (held[i]) held[i].state = RefNone;
      foreach (used[i]) used[i] = 1'b0;
    end
    $display("%0d started, %0d without an entry, %0d replaced; %0d collected, %0d NYETs", starts,
             full, replaced, collected, nyets);
    $display("%0d on the port, %0d errors, %0d and %0d bulk; %0d did not fit, %0d of them to X+4",
             runs, run_errors, bulks, bulk_runs, not_fitting, not_before_drop);
    $display("%0d dropped before they ran, %0d after a try, %0d uncollected, %0d late", too_old,
             too_late, uncollected, late);
    check(starts > 1000 && full > 10 && replaced > 30 && collected > 300 && nyets > 300 &&
          run_errors > 50 && bulk_runs > 100 && not_fitting > 50 && not_before_drop > 10 &&
          too_old > 50 && uncollected > 50 && too_late > 0 && late > 50 && results <= bulk_runs,
          "enough of each");
    if (errors == 0) $display("PASS usb_ehci_tt_int_tb");
    else $display("FAIL usb_ehci_tt_int_tb: %0d errors", errors);
    $finish;
  end

  int unsigned results = 0;  // that are reported: only of bulk
  initial begin
    forever begin
      @(posedge clk);
      results += 32'(result);
    end
  end

  initial begin
    #400us;
    $display("FAIL usb_ehci_tt_int_tb: timeout");
    $finish;
  end

endmodule
