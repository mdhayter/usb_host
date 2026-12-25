// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Unit test of usb_ehci_tt for isochronous endpoints (run.sh), in microframes of their real length.
// In each frame random packets go out and come in, in splits as a host schedules them, with bulk
// ones between them. A model of usb_ehci_xact moves each byte at the time it has on the line, and
// so sees if one isn't there yet. Prints PASS or FAIL.

module usb_ehci_tt_iso_tb;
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

  logic        stream, stream_open;
  logic [10:0] stream_len;
  logic        unused_result;
  assign unused_result = result;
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
      end
    end
  end

  ///////////////////
  // The reference //
  ///////////////////

  // Four endpoints for each device: two numbers, and an OUT and an IN for each
  localparam int unsigned NumEndps = 12;
  localparam logic [6:0]  BulkAddr = 7'd5;
  localparam logic [6:0]  IntAddr = 7'd6;
  typedef struct {
    int unsigned len;       // of the packet or, for an IN, the most
    logic [7:0]  bytes [1023];
    int unsigned runs;      // on the port
    logic        cut;       // OUT: the packet ended early
    int unsigned sent;      // OUT: bytes on the line
    int unsigned there;     // IN: bytes received by now
    logic        ended;
    logic        bad;       // IN: with an error
    int unsigned given;     // IN: bytes from the complete-splits
    logic        finished;  // IN: the last part was there
  } ref_t;
  ref_t held [NumEndps];

  //////////////
  // The port //
  //////////////

  int unsigned bulk_runs = 0;
  int unsigned int_runs = 0;
  int unsigned not_fitting = 0;
  int unsigned cuts = 0;
  logic        errors_wanted = 1'b0;
  logic        short_wanted = 1'b0;  // some INs have less than the most

  task automatic run_one(xact_req_t r);
    int unsigned e, len, idx;
    xact_rsp_t   a;
    logic        streamed, is_iso, unused_r;
    a        = '0;
    unused_r = ^r;
    streamed = stream;
    is_iso   = (r.addr != BulkAddr) && (r.addr != IntAddr);
    e        = 4 * (32'(r.addr) - 10) + 2 * (32'(r.endp) - 1) + 32'(r.kind == XactIn);
    @(negedge clk);
    #1;
    check(xtime_left == time_left || r.addr == IntAddr, "all the time to the SOF is for it");
    if (32'(xtime_left) < 1000 + 48 * 32'(r.len)) begin
      a.flags.not_attempted = 1'b1;
      not_fitting++;
      repeat (3) @(negedge clk);
    end else if (r.addr == IntAddr) begin
      int_runs++;
      check(!r.iso && !streamed, "an interrupt transaction");
      a.pid = PidNak;
      repeat (100) @(negedge clk);
    end else if (!is_iso) begin
      bulk_runs++;
      check(!r.iso && !streamed, "a bulk transaction");
      a.pid = (r.kind == XactIn) ? PidNak : PidAck;
      repeat ($urandom_range(3000, 300)) @(negedge clk);
    end else begin
      check(e < NumEndps && r.iso && !r.data1 && !r.split.en &&
            !r.periodic && !r.low_on_full && r.kind == (e[0] ? XactIn : XactOut) &&
            streamed == !e[0], "the isochronous transaction");
      if (e >= NumEndps) return;
      held[e].runs++;
      repeat ($urandom_range(300, 150)) @(negedge clk);
      if (e[0]) begin
        check(32'(r.len) == held[e].len, "the most to receive");
        len = (short_wanted && $urandom_range(3) == 0) ? $urandom_range(32'(r.len)) : 32'(r.len);
        a.pid = PidData0;
        if (errors_wanted && $urandom_range(3) == 0) begin
          held[e].bad = 1'b1;
          if (1'($urandom)) a.flags.crc_err = 1'b1;
          else a.pid = PidNak;
        end
        for (int unsigned i = 0; i < len; i++) begin
          repeat (39) @(negedge clk);
          xbuf_we           = 1'b1;
          xbuf_waddr        = {r.slot, 10'(i)};
          xbuf_wdata        = 8'($urandom);
          held[e].bytes[i]  = xbuf_wdata;
          @(negedge clk);
          xbuf_we       = 1'b0;
          held[e].there = i + 1;
        end
        a.len = 11'(len);
        if (a.pid == PidNak) a.len = '0;
      end else begin
        idx = 0;
        check(32'(r.len) >= ((held[e].len > 188) ? 188 : held[e].len), "the first part is there");
        while (idx < 32'(stream_len) && !held[e].cut) begin
          xbuf_raddr = {r.slot, 10'(idx)};
          @(negedge clk);
          #1;
          check(idx < held[e].len && xbuf_rdata == held[e].bytes[idx],
                $sformatf("byte %0d of %0d to send", idx, held[e].len));
          idx++;
          repeat (39) @(negedge clk);
          #1;
          if (idx == 32'(stream_len) && stream_open) held[e].cut = 1'b1;
        end
        // The empty packet
        if (idx == 0 && stream_open) held[e].cut = 1'b1;
        held[e].sent    = idx;
        a.flags.aborted = held[e].cut;
        cuts           += 32'(held[e].cut);
      end
    end
    // Not in the cycle in which a split is looked at or a microframe begins
    while (cnt < 5 || cnt > UframeCycles - 5) @(negedge clk);
    xrsp       = a;
    xrsp_valid = 1'b1;
    #1;
    check(xrsp_ready, "the result is taken");
    @(negedge clk);
    xrsp_valid = 1'b0;
    xrsp       = '1;
    if (is_iso && !a.flags.not_attempted) begin
      if (!held[e].bad) held[e].there = 32'(a.len);
      held[e].ended = 1'b1;
    end
  endtask

  initial begin
    xact_req_t r;
    @(negedge clk);
    forever begin
      #1;
      if (xreq_valid && cnt > 3) begin
        xreq_ready = 1'b1;
        #1;
        r = xreq;
        fork
          run_one(r);
          begin
            @(posedge clk);
            #1;
            xreq_ready = 1'b0;
          end
        join
      end else begin
        @(negedge clk);
      end
    end
  end

  ////////////
  // Splits //
  ////////////

  int unsigned nyets = 0;
  int unsigned parts = 0;
  int unsigned bulks = 0;

  logic [3:0]  last_e = '0;   // the endpoint of the split,
  int unsigned at_split = 0;  // and what it had received when the split was looked at
  task automatic transact(output xact_rsp_t a);
    while (cnt < 5 || cnt > UframeCycles - 10) @(negedge clk);
    req.periodic = (req.split.ep_type == 2'd1);
    req.uframe   = req.periodic ? frindex[2:0] : 3'($urandom);
    req_valid    = 1'b1;
    #1;
    while (!req_ready) @(negedge clk) #1;
    @(negedge clk);
    req_valid = 1'b0;
    at_split  = held[last_e].there;
    #1;
    while (!rsp_valid) @(negedge clk) #1;
    a         = rsp;
    rsp_ready = 1'b1;
    @(negedge clk);
    rsp_ready = 1'b0;
  endtask

  task automatic set_req(int unsigned e, logic complete, int unsigned len);
    logic unused_arg;
    unused_arg         = ^{e, len};
    req                = '0;
    last_e             = 4'(e);
    req.kind           = e[0] ? XactIn : XactOut;
    req.addr           = 7'(10 + e / 4);
    req.endp           = 4'(1 + (e % 4) / 2);
    req.data1          = 1'($urandom);
    req.slot           = 3'($urandom);
    req.iso            = 1'b1;
    req.len            = 11'(len);
    req.split.en       = 1'b1;
    req.split.complete = complete;
    req.split.hub_addr = 7'($urandom);
    req.split.port     = 7'($urandom);
    req.split.ep_type  = 2'd1;
  endtask

  task automatic new_packet(int unsigned e, int unsigned len);
    logic unused_e;
    unused_e = ^e;
    held[e]  = '{len: len, default: '0};
    foreach (held[e].bytes[i]) held[e].bytes[i] = 8'($urandom);
  endtask

  task automatic start_in(int unsigned e);
    xact_rsp_t a;
    set_req(e, 1'b0, held[e].len);
    transact(a);
    check(a == '0, "the start-split of an IN");
  endtask

  // Part number n of an OUT
  task automatic start_out(logic [3:0] e, int unsigned n);
    xact_rsp_t   a;
    int unsigned len;
    len = held[e].len - 188 * n;
    set_req(32'(e), 1'b0, (len > 188) ? 188 : len);
    req.split.s = (n == 0);
    req.split.e = (len <= 188);
    for (int unsigned i = 0; i < 188; i++) begin
      slots[{req.slot, 10'(i)}] = (i < len) ? held[e].bytes[188 * n + i] : 8'($urandom);
    end
    transact(a);
    check(a == '0, "the start-split of an OUT");
  endtask

  // What had been received when the split began and when it was answered gives the bounds.
  task automatic complete_in(int unsigned e, output logic nyet);
    xact_rsp_t   a;
    int unsigned at_start, at_end, left;
    logic        ended;
    left   = held[e].len - held[e].given;
    set_req(e, 1'b1, (left > 192) ? 192 : left);
    while (cnt < 5 || cnt > UframeCycles - 10) @(negedge clk);
    at_start = held[e].there;
    ended  = held[e].ended;
    transact(a);
    at_end  = held[e].there;
    check(a.flags == '0, "a complete-split without an error");
    nyet = (a.pid == PidNyet);
    if (nyet) begin
      nyets++;
      check(a.len == '0 && (held[e].finished ||
            (!ended && at_start <= held[e].given + 3)), "a NYET");
    end else if (a.pid == PidPreErr) begin
      check(held[e].bad && held[e].ended && a.len == '0, "an ERR");
      held[e].finished = 1'b1;
    end else begin
      parts++;
      check(a.pid == PidData0 || a.pid == PidMData, "data");
      check(a.len <= 11'd188 && held[e].given + 32'(a.len) <= at_end, "a part");
      check(!(ended && held[e].bad), "an ERR and no data");
      check(32'(a.len) == 188 || held[e].given + 32'(a.len) + 3 >= at_start, "all that is there");
      for (int unsigned i = 0; i < 32'(a.len); i++) begin
        if (slots[{req.slot, 10'(i)}] != held[e].bytes[held[e].given + i]) begin
          check(1'b0, $sformatf("byte %0d received", held[e].given + i));
          break;
        end
      end
      held[e].given += 32'(a.len);
      if (a.pid == PidData0) begin
        held[e].finished = 1'b1;
        check(held[e].ended && !held[e].bad && held[e].given == held[e].there, "the last part");
      end else begin
        check(a.len != '0 && (!held[e].ended || held[e].given < held[e].there),
              "a part that is not the last");
        check(held[e].ended || held[e].given + 2 <= at_split + 1, "without what may be the CRC16");
      end
    end
  endtask

  task automatic bulk_split();
    xact_rsp_t a;
    logic      unused_a;
    set_req(0, 1'($urandom), 64);
    req.kind          = XactOut;
    req.iso           = 1'b0;
    req.addr          = BulkAddr;
    req.split.ep_type = 2'd2;
    transact(a);
    unused_a = ^a;
    bulks++;
    check(a.flags == '0 && a.len == '0, "a bulk split");
  endtask

  task automatic next_uframe();
    int unsigned now;
    now = uframes;
    while (uframes == now) @(negedge clk);
  endtask

  task automatic to_uframe(logic [2:0] n);
    do next_uframe(); while (frindex[2:0] != n);
  endtask

  ////////////
  // Frames //
  ////////////

  int unsigned whole = 0;
  int unsigned missing = 0;
  int unsigned ins = 0;
  int unsigned in_errors = 0;

  // A frame with up to three packets one after the other, in the splits that a host has for them
  task automatic frame();
    int unsigned num, left, first, now;
    int unsigned e [3];
    int unsigned len [3];
    int unsigned start [3];
    int unsigned lost [3];    // the part of an OUT that doesn't come
    logic        nyet, again;
    num   = $urandom_range(3, 1);
    left  = 900;
    first = 0;                // bytes before this packet
    for (int unsigned i = 0; i < num; i++) begin
      do begin
        e[i]  = $urandom_range(NumEndps - 1);
        again = 1'b0;
        for (int unsigned k = 0; k < i; k++) again |= (e[k] == e[i]);
      end while (again);
      len[i]   = ($urandom_range(3) == 0) ? $urandom_range(5) : $urandom_range(left);
      if ($urandom_range(5) == 0 && left >= 376) len[i] = 188 * $urandom_range(2, 1);
      if (num == 1 && $urandom_range(3) == 0) len[i] = e[i][0] ? 1000 : 1023;
      start[i] = first / 187;
      left     = (left > len[i] + 60) ? left - len[i] - 60 : 0;
      first   += len[i] + 60;
      lost[i]  = (!e[i][0] && $urandom_range(2) == 0) ? $urandom_range((len[i] + 187) / 188) : 99;
      new_packet(e[i], len[i]);
    end
    for (int unsigned y = 0; y < 8; y++) begin
      now = uframes;
      for (int unsigned i = 0; i < num; i++) begin
        repeat ($urandom_range(400)) @(negedge clk);
        if (!e[i][0]) begin
          if (y >= start[i] && y != start[i] + lost[i] &&
              (y - start[i] == 0 || 188 * (y - start[i]) < len[i])) begin
            start_out(4'(e[i]), y - start[i]);
          end
        end else if (y == start[i]) begin
          start_in(e[i]);
        end else if (y >= start[i] + 2 && !held[e[i]].finished) begin
          complete_in(e[i], nyet);
        end
        if ($urandom_range(2) == 0) bulk_split();
      end
      check(uframes == now, "the test's splits are in their microframe");
      next_uframe();
    end
    // The last ones, as with a back pointer
    for (int unsigned y = 0; y < 2; y++) begin
      for (int unsigned i = 0; i < num; i++) begin
        if (e[i][0] && !held[e[i]].finished) begin
          complete_in(e[i], nyet);
        end else if (e[i][0]) begin
          complete_in(e[i], nyet);
          check(nyet, "nothing after the last part");
        end
      end
      next_uframe();
    end
    for (int unsigned i = 0; i < num; i++) begin
      if (e[i][0]) begin
        check(held[e[i]].runs == 1 && held[e[i]].finished,
              $sformatf("an IN of %0d bytes in time (start %0d)", len[i], start[i]));
        ins++;
        in_errors += 32'(held[e[i]].bad);
      end else if (lost[i] == 0) begin
        check(held[e[i]].runs == 0, "an OUT without its first part");
        missing++;
      end else if (188 * lost[i] < len[i]) begin
        check(held[e[i]].runs == 1 && held[e[i]].cut && held[e[i]].sent == 188 * lost[i],
              "an OUT with a part missing");
        missing++;
      end else begin
        check(held[e[i]].runs == 1 && !held[e[i]].cut && held[e[i]].sent == len[i],
              $sformatf("an OUT of %0d bytes: %0d runs, %0d bytes", len[i], held[e[i]].runs,
                        held[e[i]].sent));
        whole++;
      end
    end
    to_uframe(3'd0);
  endtask

  // More transactions than there are entries: four get one.
  task automatic test_entries();
    logic        nyet;
    int unsigned results, e;
    // Entries whose result nobody collects are free again after some microframes, and those of an
    // OUT at once.
    for (int unsigned round = 0; round < 6; round++) begin
      for (int unsigned i = 0; i < 6; i++) begin
        // The other way round each time, so that not the same ones get one
        e = 2 * (round[0] ? 5 - i : i) + 32'(round < 3);
        new_packet(e, 10);
        if (round < 3) start_in(e);
        else start_out(4'(e), 0);
      end
      repeat (2) next_uframe();
      for (int unsigned i = 0; i < 6; i++) begin
        e = 2 * (round[0] ? 5 - i : i) + 32'(round < 3);
        check(held[e].runs == 32'(i < 4), "the first four run");
      end
      if (round == 0) begin
        repeat (4) next_uframe();
      end else if (round < 3) begin
        results = 0;
        for (int unsigned i = 0; i < 6; i++) begin
          complete_in(2 * i + 1, nyet);
          results += 32'(!nyet);
        end
        check(results == 4, "four results");
        to_uframe(3'd0);
      end
    end
    to_uframe(3'd0);
  endtask

  // Interrupt transactions take their turn with them, and can leave no place in it.
  task automatic test_interrupts();
    xact_rsp_t a;
    logic      nyet;
    for (int unsigned i = 0; i < 4; i++) begin
      new_packet(2 * i, 5);
      start_out(4'(2 * i), 0);
    end
    repeat (2) next_uframe();
    for (int unsigned i = 0; i < 16; i++) begin
      set_req(0, 1'b0, 8);
      req.addr          = IntAddr;
      req.endp          = 4'(i);
      req.iso           = 1'b0;
      req.split.ep_type = 2'd3;
      transact(a);
      check(a == '0, "an interrupt start-split");
    end
    new_packet(1, 10);
    start_in(1);
    repeat (2) next_uframe();
    check(int_runs == 16 && held[1].runs == 0, "sixteen before it, and no place left");
    complete_in(1, nyet);
    check(nyet, "nothing of the seventeenth");
    to_uframe(3'd0);
  endtask

  // The parts of an IN at single bytes, and a slow collection
  task automatic test_parts();
    logic      nyet;
    xact_rsp_t a;
    logic      unused_a;
    new_packet(3, 400);
    start_in(3);
    for (int unsigned i = 1; i < 6; i++) begin
      while (held[3].there != i) @(negedge clk);
      complete_in(3, nyet);
      check(nyet == (i < 3), "a part without what may be the CRC16");
    end
    while (!held[3].finished) begin
      next_uframe();
      complete_in(3, nyet);
    end

    to_uframe(3'd0);
    new_packet(3, 950);
    start_in(3);
    while (!held[3].ended) @(negedge clk);
    for (int unsigned i = 0; i < 6 && !held[3].finished; i++) begin
      next_uframe();
      complete_in(3, nyet);
    end
    check(held[3].finished, "all of it");

    // One that nobody collects doesn't stay (see test_entries, which is next).
    to_uframe(3'd0);
    new_packet(11, 950);
    start_in(11);
    while (!held[11].ended) @(negedge clk);
    repeat (5) next_uframe();

    // One for another microframe changes nothing.
    new_packet(9, 10);
    set_req(9, 1'b0, 10);
    while (cnt < 5 || cnt > UframeCycles - 10) @(negedge clk);
    req.periodic = 1'b1;
    req.uframe   = frindex[2:0] + 3'd3;
    req_valid    = 1'b1;
    @(negedge clk);
    req_valid = 1'b0;
    #1;
    while (!rsp_valid) @(negedge clk) #1;
    a         = rsp;
    rsp_ready = 1'b1;
    @(negedge clk);
    rsp_ready = 1'b0;
    check(a.flags.not_attempted && $onehot(a.flags), "a split that comes too late");
    unused_a = ^a;
    repeat (2) next_uframe();
    check(held[9].runs == 0, "it does nothing");
    to_uframe(3'd0);
  endtask

  // A start-split for an endpoint that waits: only the new one runs.
  task automatic test_again();
    logic      nyet;
    xact_rsp_t a;
    logic      unused_a;
    new_packet(3, 20);
    start_in(3);
    new_packet(3, 30);
    start_in(3);
    new_packet(2, 300);
    start_out(2, 0);
    new_packet(2, 40);
    start_out(2, 0);
    repeat (2) next_uframe();
    check(held[3].runs == 1 && held[2].runs == 1 && !held[2].cut && held[2].sent == 40,
          "the later one runs");
    complete_in(3, nyet);
    check(!nyet, "its result");

    // One on the port stays, and the new one is lost.
    to_uframe(3'd0);
    new_packet(3, 500);
    start_in(3);
    next_uframe();
    while (held[3].there < 20) @(negedge clk);
    start_in(3);
    while (!held[3].ended) @(negedge clk);
    for (int unsigned i = 0; i < 4 && !held[3].finished; i++) begin
      complete_in(3, nyet);
      next_uframe();
    end
    check(held[3].finished && held[3].runs == 1, "a start-split of an endpoint on the port");

    // The first part comes at the end of the microframe, and the port has to wait for it.
    to_uframe(3'd0);
    new_packet(2, 188);
    while (cnt != UframeCycles - 60) @(negedge clk);
    start_out(2, 0);
    repeat (2) next_uframe();
    check(held[2].runs == 1 && !held[2].cut && held[2].sent == 188, "a late first part");

    // More parts than a packet can have
    to_uframe(3'd0);
    new_packet(2, 1023);
    for (int unsigned i = 0; i < 5; i++) begin
      start_out(2, i);
      next_uframe();
    end
    set_req(2, 1'b0, 188);
    transact(a);
    repeat (3) next_uframe();
    check(held[2].runs == 1 && held[2].cut && held[2].sent == 940, "a packet that is too long");

    // Of parts that no packet can have nothing is taken.
    to_uframe(3'd0);
    new_packet(2, 400);
    start_out(2, 1);
    set_req(2, 1'b0, 189);
    req.split.s = 1'b1;
    transact(a);
    set_req(3, 1'b0, 1024);
    transact(a);
    repeat (2) next_uframe();
    check(held[2].runs == 0, "parts without a first one");

    // An answer that has more than the engine expects
    to_uframe(3'd0);
    new_packet(3, 20);
    start_in(3);
    repeat (2) next_uframe();
    set_req(3, 1'b1, 0);
    transact(a);
    check(a.flags.overflow && $onehot(a.flags) && a.len == '0,
          "more than fits");
    unused_a = ^a;
    to_uframe(3'd0);
  endtask

  // An IN that doesn't fit before the SOF waits for the next frame, and one that has waited too
  // long is dropped.
  task automatic test_no_time();
    logic        nyet;
    int unsigned tries;
    to_uframe(3'd6);
    tries  = not_fitting;
    new_packet(5, 700);
    start_in(5);
    repeat (2) next_uframe();
    complete_in(5, nyet);
    check(nyet && held[5].runs == 0 && not_fitting > tries, "no time for it");
    for (int unsigned i = 0; i < 8 && !held[5].finished; i++) begin
      next_uframe();
      complete_in(5, nyet);
    end
    check(held[5].finished && held[5].runs == 1, "in the next frame");

    to_uframe(3'd2);
    new_packet(11, 1023);
    start_in(11);
    repeat (6) next_uframe();
    check(held[11].runs == 0, "too late in this frame, and dropped before the next");
    complete_in(11, nyet);
    check(nyet, "nothing of it");
    to_uframe(3'd0);
  endtask

  // The port is disabled in a transaction, whose end comes when it is enabled again.
  task automatic test_disable();
    xact_rsp_t a;
    logic      nyet, unused_a;
    new_packet(1, 500);
    start_in(1);
    new_packet(7, 50);
    start_in(7);
    repeat (2) next_uframe();
    enabled = 1'b0;
    @(negedge clk);
    set_req(1, 1'b1, 192);
    transact(a);
    check(a.flags.aborted && $onehot(a.flags), "no split on a disabled port");
    enabled = 1'b1;
    // The next ones begin when it is off the port.
    new_packet(9, 100);
    start_in(9);
    new_packet(8, 100);
    start_out(8, 0);
    while (!held[1].ended) next_uframe();
    next_uframe();
    set_req(1, 1'b1, 192);
    transact(a);
    check(a.pid == PidNyet && a.flags == '0, "nothing is left of the one that ran");
    new_packet(7, 50);
    complete_in(7, nyet);
    check(nyet && held[7].runs == 0, "nor of the one that waited");
    next_uframe();
    complete_in(9, nyet);
    next_uframe();
    check(held[9].runs == 1 && !nyet && held[8].runs == 1 && held[8].sent == 100, "the next ones");
    unused_a = ^a;
    to_uframe(3'd0);
  endtask

  initial begin
    foreach (held[i]) held[i] = '{default: '0};
    repeat (3) @(negedge clk);
    rst_n   = 1'b1;
    enabled = 1'b1;
    to_uframe(3'd0);
    test_no_time();
    test_entries();
    test_parts();
    test_entries();
    test_again();
    test_interrupts();
    test_disable();
    short_wanted = 1'b1;
    for (int unsigned i = 0; i < 180; i++) begin
      errors_wanted = (i % 3 != 0);
      frame();
    end
    $display("%0d OUTs whole and %0d not, %0d INs, %0d of them with errors", whole, missing, ins,
             in_errors);
    $display("%0d parts and %0d NYETs, %0d bulk splits, %0d on the port", parts, nyets, bulks,
             bulk_runs);
    check(whole > 50 && missing > 15 && cuts > 5 && ins > 80 && in_errors > 10 && parts > 150 &&
          bulk_runs > 50, "enough of each");
    if (errors == 0) $display("PASS usb_ehci_tt_iso_tb");
    else $display("FAIL usb_ehci_tt_iso_tb: %0d errors", errors);
    $finish;
  end

  initial begin
    #1ms;
    $display("FAIL usb_ehci_tt_iso_tb: timeout");
    $finish;
  end

endmodule
