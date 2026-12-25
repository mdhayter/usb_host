// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Unit test of the periodic schedule (run.sh): usb_ehci_sched with the real packet buffer and TL-UL
// back-end, a frame list with a random tree of interrupt queue heads behind it, and an asynchronous
// schedule that never has nothing to do. In place of the USB side there is a model of the devices
// with random answers. It follows the same lists in its own copy of the memory: it checks that each
// transaction comes in its microframe and in the lists' order, and in the end the memory must be
// the same.
// Prints PASS or FAIL.

module usb_ehci_periodic_tb;
  import usb_ehci_pkg::*;

  localparam int unsigned Words = 65536;
  localparam logic [31:0] Base = 32'h1000_0000;
  localparam int unsigned MaxQhs = 12;
  localparam int unsigned NumQtds = 4;    // for each queue head
  localparam int unsigned NumLevels = 4;  // of the tree: every 8, 4, 2 frames, and every frame
  localparam int unsigned NumOthers = 8;  // elements that are not queue heads

  logic        clk;
  logic        rst_n = 1'b0;
  int unsigned errors = 0;

  initial begin
    clk = 1'b0;
    forever #5 clk = !clk;
  end

  logic         enable = 1'b0;
  logic         async_enable = 1'b0;
  logic         root_tt = 1'b0;
  logic         uframe = 1'b0;
  logic [12:0]  frindex = '0;
  logic         active, async_active, usbint, usberrint;
  logic         slot_valid, slot_take, slot_free, buf_we;
  logic [2:0]   slot, slot_free_idx;
  logic [10:0]  buf_addr;
  logic [31:0]  buf_wdata, buf_rdata;
  logic         xreq_valid, xrsp_ready;
  logic         xreq_ready = 1'b0;
  logic         xrsp_valid = 1'b0;
  xact_req_t    xreq;
  xact_rsp_t    xrsp = '0;
  logic         req_valid, req_ready, wvalid, wready, rsp_valid, idle, err, intg_err;
  dma_req_t     req;
  logic [31:0]  wdata, err_addr;
  logic [3:0]   wstrb;
  dma_rsp_t     rsp;
  logic         async_addr_we;
  logic [31:5]  async_addr, async_addr_q;
  logic         addr_set = 1'b0;

  localparam logic [31:0] AsyncQhs = Base + 32'h1800;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) async_addr_q <= '0;
    else if (addr_set) async_addr_q <= AsyncQhs[31:5];
    else if (async_addr_we) async_addr_q <= async_addr;
  end

  usb_ehci_sched #(
    .AsyncSleepCycles(300)
  ) u_dut (
    .clk_i          (clk),
    .rst_ni         (rst_n),
    .periodic_enable_i(enable),
    .periodic_active_o(active),
    .list_base_i    (Base[31:12]),
    .frindex_i      (frindex),
    .async_enable_i (async_enable),
    .async_active_o (async_active),
    .reclamation_o  (),
    .doorbell_i     (1'b0),
    .async_advance_o(),
    .uframe_i       (uframe),
    .root_tt_i      (root_tt),
    .tt_result_i    (1'b0),
    .async_addr_i   (async_addr_q),
    .async_addr_we_o(async_addr_we),
    .async_addr_o   (async_addr),
    .usbint_o       (usbint),
    .usberrint_o    (usberrint),
    .slot_valid_i   (slot_valid),
    .slot_i         (slot),
    .slot_take_o    (slot_take),
    .slot_free_o    (slot_free),
    .slot_free_idx_o(slot_free_idx),
    .buf_we_o       (buf_we),
    .buf_addr_o     (buf_addr),
    .buf_wdata_o    (buf_wdata),
    .buf_rdata_i    (buf_rdata),
    .xreq_valid_o   (xreq_valid),
    .xreq_ready_i   (xreq_ready),
    .xreq_o         (xreq),
    .xrsp_valid_i   (xrsp_valid),
    .xrsp_ready_o   (xrsp_ready),
    .xrsp_i         (xrsp),
    .dma_stop_i     (1'b0),
    .dma_req_valid_o(req_valid),
    .dma_req_ready_i(req_ready),
    .dma_req_o      (req),
    .dma_wvalid_o   (wvalid),
    .dma_wready_i   (wready),
    .dma_wdata_o    (wdata),
    .dma_wstrb_o    (wstrb),
    .dma_rsp_valid_i(rsp_valid),
    .dma_rsp_i      (rsp)
  );

  tlul_pkg::tl_h2d_t tl_h2d;
  tlul_pkg::tl_d2h_t tl_d2h;
  int unsigned max_latency = 1;
  int unsigned reads, writes, most, mem_errors;
  logic        stall = 1'b0;

  usb_ehci_dma_tlul #(
    .MaxReqs(4)
  ) u_dma (
    .clk_i      (clk),
    .rst_ni     (rst_n),
    .req_valid_i(req_valid),
    .req_ready_o(req_ready),
    .req_i      (req),
    .wvalid_i   (wvalid),
    .wready_o   (wready),
    .wdata_i    (wdata),
    .wstrb_i    (wstrb),
    .rsp_valid_o(rsp_valid),
    .rsp_o      (rsp),
    .idle_o     (idle),
    .err_o      (err),
    .err_addr_o (err_addr),
    .intg_err_o (intg_err),
    .tl_h_o     (tl_h2d),
    .tl_h_i     (tl_d2h)
  );

  usb_ehci_tl_mem #(
    .Words(Words)
  ) u_mem (
    .clk_i        (clk),
    .rst_ni       (rst_n),
    .tl_i         (tl_h2d),
    .tl_o         (tl_d2h),
    .min_latency_i(1),
    .max_latency_i(max_latency),
    .stall_i      (stall),
    .err_en_i     (1'b0),
    .err_addr_i   ('0),
    .break_rsp_i  (1'b0),
    .break_data_i (1'b0),
    .reads_o      (reads),
    .writes_o     (writes),
    .most_o       (most),
    .errors_o     (mem_errors)
  );

  logic        usb_we = 1'b0;
  logic [12:0] usb_waddr = '0;
  logic [12:0] usb_raddr = '0;
  logic [7:0]  usb_wdata = '0;
  logic [7:0]  usb_rdata;
  usb_ehci_pktbuf #(
    .NumSlots(2)
  ) u_pktbuf (
    .clk_i          (clk),
    .rst_ni         (rst_n),
    .slot_valid_o   (slot_valid),
    .slot_o         (slot),
    .slot_take_i    (slot_take),
    .slot_free_i    (slot_free),
    .slot_free_idx_i(slot_free_idx),
    .we_i           (buf_we),
    .addr_i         (buf_addr),
    .wdata_i        (buf_wdata),
    .wstrb_i        ('1),
    .rdata_o        (buf_rdata),
    .clk_usb_i      (clk),
    .rst_usb_ni     (rst_n),
    .usb_raddr_i    (usb_raddr),
    .usb_rdata_o    (usb_rdata),
    .usb_we_i       (usb_we),
    .usb_waddr_i    (usb_waddr),
    .usb_wdata_i    (usb_wdata)
  );

  logic unused_bits;
  assign unused_bits = ^{err, err_addr, intg_err, reads, writes, most};

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      if (errors < 20) $display("ERROR at %0t: %s", $time, what);
    end
  endtask

  ///////////////////////
  // Memory, and lists //
  ///////////////////////

  // What the memory should have. The model of the devices works on this. Page 0 is the frame list,
  // page 1 has the queue heads, 64 bytes each, page 2 the qTDs and other elements, and what follows
  // is for payload.
  logic [31:0] want [Words];

  function automatic logic [15:0] widx(logic [31:0] a);
    return 16'((a - Base) >> 2);
  endfunction
  function automatic logic [31:0] qh_addr(int unsigned q);
    return Base + 32'h1000 + 32'(q * 64);
  endfunction
  function automatic logic [31:0] qtd_addr(int unsigned q, int unsigned i);
    return Base + 32'h2000 + 32'((q * NumQtds + i) * 32);
  endfunction
  function automatic logic [31:0] other_addr(int unsigned i);
    return Base + 32'h2c00 + 32'(i * 64);
  endfunction

  int unsigned num_qhs;
  int unsigned next_byte;  // of the payload area

  task automatic build_qtd(int unsigned q, int unsigned i, int unsigned count, qtd_pid_e pid,
                           int unsigned max_packet);
    logic [15:0] o;
    qtd_token_t  t;
    int unsigned total;
    o     = widx(qtd_addr(q, i));
    total = ($urandom_range(3) == 0) ? $urandom_range(3 * max_packet) : $urandom_range(max_packet);
    t        = '0;
    t.data1  = 1'($urandom);
    t.total  = 15'(total);
    t.ioc    = 1'($urandom);
    t.cerr   = 2'($urandom);
    t.pid    = pid;
    t.active = (i < count);
    t.ping   = 1'($urandom);  // which must not count
    want[o]     = qtd_addr(q, i + 1);
    want[o + 1] = 1'($urandom) ? 32'h1 : qtd_addr(q, count);
    want[o + 2] = t;
    next_byte += $urandom_range(100);
    want[o + 3] = Base + 32'(next_byte);
    for (int unsigned b = 1; b < 5; b++) begin
      want[o + 3 + 16'(b)] = {want[o + 3][31:12] + 20'(b), 12'h0};
    end
    next_byte += total;
  endtask

  // The pointer to the element with each number: first the queue heads, then the others
  function automatic logic [31:0] element(int unsigned e);
    logic [1:0] kind;
    if (e < MaxQhs) return qh_addr(e) | 32'h2;
    kind = 2'(e % 3);
    if (kind == 2'd1) kind = 2'd3;
    return other_addr(e - MaxQhs) | {29'd0, kind, 1'b0};
  endfunction

  // Elements are in the tree by their level, and there in one of its branches, by their order.
  int unsigned level [MaxQhs + NumOthers];
  int unsigned branch [MaxQhs + NumOthers];
  logic        in_tree [MaxQhs + NumOthers];

  // The one after element from in frame, or the first with MaxQhs + NumOthers. The same number
  // means none.
  function automatic int unsigned next_element(int unsigned from, int unsigned frame);
    int unsigned l, i;
    l = 0;
    i = 0;
    if (from != MaxQhs + NumOthers) begin
      l = level[from];
      i = from + 1;
    end
    while (l < NumLevels) begin
      while (i < MaxQhs + NumOthers) begin
        if (in_tree[i] && level[i] == l && branch[i] == frame % (8 >> l)) return i;
        i++;
      end
      i = 0;
      l++;
    end
    return MaxQhs + NumOthers;
  endfunction

  function automatic logic [31:0] pointer(int unsigned e);
    return (e == MaxQhs + NumOthers) ? ($urandom | 32'h1) : element(e);
  endfunction

  task automatic build();
    int unsigned count, max_packet;
    logic [31:0] ep;
    logic [15:0] o;
    qtd_pid_e    pid;
    for (int unsigned i = 0; i < Words; i++) want[i] = $urandom;
    num_qhs   = ($urandom_range(3) == 0) ? $urandom_range(3, 1) : MaxQhs;
    next_byte = 32'h3000;
    for (int unsigned e = 0; e < MaxQhs + NumOthers; e++) begin
      level[e]   = $urandom_range(NumLevels - 1);
      branch[e]  = $urandom_range((8 >> level[e]) - 1);
      in_tree[e] = (e < num_qhs) || (e >= MaxQhs && 1'($urandom));
    end
    for (int unsigned f = 0; f < 1024; f++) begin
      want[f] = pointer(next_element(MaxQhs + NumOthers, f));
    end
    for (int unsigned e = MaxQhs; e < MaxQhs + NumOthers; e++) begin
      want[widx(other_addr(e - MaxQhs))]     = pointer(next_element(e, branch[e]));
      want[widx(other_addr(e - MaxQhs)) + 1] = 32'h1;  // an FSTN's other pointer
    end
    for (int unsigned q = 0; q < num_qhs; q++) begin
      o          = widx(qh_addr(q));
      count      = $urandom_range(NumQtds - 1);
      max_packet = ($urandom_range(2) == 0) ? $urandom_range(1024, 1) : $urandom_range(64, 1);
      pid        = 1'($urandom) ? QtdPidIn : QtdPidOut;
      ep         = $urandom;
      ep[6:0]    = 7'(q + 1);
      ep[7]      = 1'b0;                   // I
      ep[11:8]   = 4'(q + 3);
      ep[13:12]  = ($urandom_range(15) == 0) ? 2'd3 : SpeedHigh;
      ep[26:16]  = 11'(max_packet);
      want[o]     = pointer(next_element(q, branch[q]));
      want[o + 1] = ep;
      want[o + 2] = $urandom;
      want[o + 2][31:30] = 2'($urandom_range(3, 1));  // Mult
      want[o + 2][7:0]   = 8'h01 << $urandom_range(7);
      if ($urandom_range(1) == 0) want[o + 2][7:0] = 8'($urandom);
      want[o + 3] = '0;
      want[o + 4] = qtd_addr(q, 0);
      want[o + 5] = 32'h1;
      want[o + 6] = {1'($urandom), ($urandom_range(15) == 0) ? 31'h40 : 31'h0} |
                    32'($urandom_range(1));
      for (int unsigned i = 0; i <= count; i++) build_qtd(q, i, count, pid, max_packet);
    end
    check(next_byte < 4 * Words, "enough memory for the payload");
    // Two asynchronous queue heads that always get a NAK, so nothing of them changes. If they are
    // for the root port's translator the engine sleeps between its passes, and else it never does.
    for (int unsigned q = 0; q < 2; q++) begin
      o           = widx(AsyncQhs) + 16'(16 * q);
      want[o]     = (AsyncQhs + 32'(64 * (1 - q))) | 32'h2;
      want[o + 1] = {4'd0, 1'b0, 11'd512, (q == 0), 1'b0, root_tt ? SpeedFull : SpeedHigh, 4'd1,
                     1'b0, 7'(100 + q)};
      want[o + 2] = 32'h4000_0000;
      want[o + 6] = {1'b0, 15'd512, 1'b0, 3'd0, 2'd0, QtdPidIn, 8'h80};
    end
    for (int unsigned i = 0; i < Words; i++) u_mem.mem[i] = want[i];
  endtask

  ///////////////////
  // The reference //
  ///////////////////

  int unsigned place = MaxQhs + NumOthers;  // the last element of this microframe's walk
  int unsigned place_before = 0;            // and the one that it had before next_due
  logic        walking = 1'b0;
  logic [31:0] ov [12];                     // the queue head with what the engine loads into it
  int unsigned completed = 0;
  int unsigned halts = 0;
  int unsigned transactions = 0;
  int unsigned overruns = 0;
  int unsigned not_attempted = 0;
  int unsigned usbints, usberrints;
  int unsigned want_usbints = 0;
  int unsigned want_usberrints = 0;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      usbints    <= 0;
      usberrints <= 0;
    end else begin
      usbints    <= usbints + 32'(usbint);
      usberrints <= usberrints + 32'(usberrint);
    end
  end

  // The next queue head with a transaction in this microframe. Then ov is what the engine has.
  task automatic next_due(output logic found);
    logic [15:0] o, d;
    logic [31:0] ptr;
    found        = 1'b0;
    place_before = place;
    while (walking && !found) begin
      place = next_element(place, 32'(frindex[12:3]));
      if (place == MaxQhs + NumOthers) begin
        walking = 1'b0;
        break;
      end
      if (place >= MaxQhs) continue;
      o = widx(qh_addr(place));
      for (int unsigned i = 0; i < 12; i++) ov[i] = want[o + 16'(i)];
      if (ov[1][13:12] == 2'd3 || ov[6][6]) continue;
      if (!ov[2][5'(frindex[2:0])]) continue;
      if (!ov[6][7]) begin
        ptr = (ov[6][30:16] != '0 && !ov[5][0]) ? ov[5] : ov[4];
        if (ptr[0]) continue;
        ptr[4:0] = '0;
        d        = widx(ptr);
        if (!want[d + 2][7]) continue;
        ov[3] = ptr;
        for (int unsigned i = 0; i < 8; i++) begin
          ov[4 + i] = want[d + 16'(i)];
          if (i > 3) ov[4 + i][11:0] = '0;
        end
        ov[5][4:1] = '0;
        ov[6][0]   = want[o + 6][0];
        if (!ov[1][14]) ov[6][31] = want[o + 6][31];
      end
      found = 1'b1;
    end
  endtask

  // Of the payload's byte i
  function automatic logic [31:0] payload_addr(int unsigned i);
    int unsigned pos;
    pos = 32'(ov[7][11:0]) + i;
    return {ov[4'd7 + 4'(ov[6][14:12]) + 4'(pos / 4096)][31:12], 12'(pos)};
  endfunction

  // The transfer ends or goes on with n bytes, and the queue head must be written.
  task automatic result(qtd_token_t t, int unsigned n, logic retired);
    logic [15:0] o;
    int unsigned pos;
    o         = widx(qh_addr(place));
    pos       = 32'(ov[7][11:0]) + n;
    t.c_page  = t.c_page + 3'(pos / 4096);
    ov[7][11:0] = 12'(pos);
    if (retired) begin
      t.active                 = 1'b0;
      want[widx(ov[3]) + 2]    = t;
      if (t.halted) begin
        halts++;
        want_usberrints++;
      end else begin
        completed++;
      end
      if (t.ioc || (!t.halted && t.total != '0)) want_usbints++;
    end
    ov[6] = t;
    for (int unsigned i = 0; i < 12; i++) want[o + 16'(i)] = ov[i];
  endtask

  /////////////
  // Devices //
  /////////////

  logic serving = 1'b0;            // no microframe begins in a transaction
  logic refusing = 1'b0;           // but one may when this one is not attempted
  int unsigned asyncs = 0;
  logic        async_waits = 1'b0; // one didn't fit, and must be tried again before any sleep
  int unsigned asyncs_first = 0;   // before the periodic ones of this microframe
  int unsigned high_bandwidth = 0;

  task automatic answer(xact_flags_t flags, logic [3:0] pid, logic [10:0] len);
    repeat ($urandom_range(200)) @(negedge clk);
    xrsp.flags = flags;
    xrsp.pid   = pid;
    xrsp.len   = len;
    xrsp_valid = 1'b1;
    while (!xrsp_ready) @(negedge clk);
    @(negedge clk);
    xrsp_valid = 1'b0;
    xrsp       = '1;
  endtask

  task automatic serve(xact_req_t r);
    logic        found;
    logic [31:0] a;
    qtd_token_t  t;
    xact_flags_t flags;
    logic [3:0]  pid;
    logic [7:0]  value;
    int unsigned max_packet, expect_len, n;
    flags = '0;
    if (!r.periodic) begin
      check(r.addr >= 7'd100, "an asynchronous transaction");
      asyncs++;
      next_due(found);
      if (found) begin
        // One may have begun before the engine could look at the periodic schedule.
        asyncs_first++;
        check(!enable || asyncs_first < 2, "the periodic schedule goes first");
        place = place_before;
      end
      async_waits         = ($urandom_range(7) == 0);
      flags.not_attempted = async_waits;
      // The microframe may begin before that is known.
      serving  = !async_waits;
      refusing = async_waits;
      answer(flags, async_waits ? '0 : PidNak, 0);
      refusing = 1'b0;
      return;
    end
    if (r.uframe != frindex[2:0]) begin
      // It comes too late, and the USB side refuses it.
      not_attempted++;
      flags.not_attempted = 1'b1;
      answer(flags, '0, 0);
      return;
    end
    next_due(found);
    check(found && r.addr == 7'(place + 1), $sformatf("device %0d after %0d", r.addr, place + 1));
    if (!found || r.addr != 7'(place + 1)) begin
      answer(flags, PidNak, 0);
      return;
    end
    t          = ov[6];
    max_packet = 32'(ov[1][26:16]);
    expect_len = (32'(t.total) < max_packet) ? 32'(t.total) : max_packet;
    check(r.kind == ((t.pid == QtdPidIn) ? XactIn : XactOut) && r.endp == ov[1][11:8] &&
          r.data1 == t.data1 && 32'(r.len) == ((t.pid == QtdPidIn) ? max_packet : expect_len) &&
          !r.iso && !r.low_on_full && r.split == '0, "the request");
    if (t.pid == QtdPidOut) begin
      for (int unsigned i = 0; i < expect_len; i++) begin
        usb_raddr = {r.slot, 10'(i)};
        @(negedge clk);
        a = payload_addr(i);
        check(usb_rdata == want[widx(a)][8*a[1:0]+:8], "a payload byte to send");
      end
    end
    transactions++;
    unique case ($urandom_range(9))
      0: begin
        // It didn't fit, so what the engine has loaded is gone again.
        not_attempted++;
        flags.not_attempted = 1'b1;
        answer(flags, '0, 0);
      end
      1, 2: begin
        result(t, 0, 1'b0);
        answer(flags, PidNak, 0);
      end
      3, 4: begin
        flags      = 7'(1 << $urandom_range(5, 1));
        t.xact_err = 1'b1;
        t.halted   = (t.cerr == 2'd1);
        if (t.cerr != '0) t.cerr--;
        result(t, 0, t.halted);
        answer(flags, '0, 0);
      end
      5: begin
        t.halted = ($urandom_range(3) == 0);
        result(t, 0, t.halted);
        answer(flags, t.halted ? PidStall : PidNak, 0);
      end
      default: begin
        n   = expect_len;
        pid = PidAck;
        if (t.pid == QtdPidIn) begin
          pid = t.data1 ? PidData1 : PidData0;
          if ($urandom_range(3) == 0) n = $urandom_range(expect_len);
          for (int unsigned i = 0; i < n; i++) begin
            value     = 8'($urandom);
            a         = payload_addr(i);
            usb_we    = 1'b1;
            usb_waddr = {r.slot, 10'(i)};
            usb_wdata = value;
            want[widx(a)][8*a[1:0]+:8] = value;
            @(negedge clk);
          end
          usb_we = 1'b0;
        end
        t.data1 = !t.data1;
        t.total = t.total - 15'(n);
        if (t.cerr != '0) t.cerr = 2'd3;
        if (ov[2][31]) begin
          t.xact_err = 1'b1;
          high_bandwidth++;
        end
        result(t, n, t.total == '0 || (t.pid == QtdPidIn && n < max_packet));
        answer(flags, pid, 11'(n));
      end
    endcase
  endtask

  initial begin
    xact_req_t r;
    forever begin
      @(negedge clk);
      if (xreq_valid) begin
        serving    = 1'b1;
        r          = xreq;
        xreq_ready = 1'b1;
        @(negedge clk);
        xreq_ready = 1'b0;
        serve(r);
        serving = 1'b0;
      end
    end
  end

  //////////////
  // The test //
  //////////////

  int unsigned quiet = 0;
  int unsigned sleeps = 0;  // cycles
  initial begin
    forever begin
      @(negedge clk);
      check(active || async_active || idle, "no payload is on its way when both have ended");
      if (!async_enable) async_waits = 1'b0;
      if (u_dut.u_walk.state_q == u_dut.u_walk.StSleep) begin
        sleeps++;
        check(root_tt, "no sleep while an asynchronous queue head has something to do");
        check(!u_dut.u_walk.due_q, "no sleep with periodic work");
        check(!async_waits, "no sleep before what didn't fit is tried again");
      end
      quiet = (idle && !req_valid && !xreq_valid && !serving && !refusing) ? quiet + 1 : 0;
    end
  end

  task automatic new_uframe();
    logic found;
    int unsigned asyncs_before;
    asyncs_before = asyncs;
    // Mostly there is time for all of it.
    if ($urandom_range(3) != 0) begin
      for (int unsigned i = 0; i < 30000; i++) begin
        if (quiet > 100 || asyncs > asyncs_before + 3) break;
        @(negedge clk);
      end
      while (serving) @(negedge clk);
      next_due(found);
      check(!found, $sformatf("microframe %0d: nothing for device %0d", frindex, place + 1));
    end else begin
      repeat ($urandom_range(1000)) @(negedge clk);
      while (serving) @(negedge clk);
      next_due(found);
      if (found) overruns++;
    end
    frindex++;
    uframe       = 1'b1;
    asyncs_first = 0;
    quiet        = 0;
    walking      = enable;
    place        = MaxQhs + NumOthers;
    @(negedge clk);
    uframe = 1'b0;
  endtask

  task automatic compare(string what);
    for (int unsigned i = 0; i < Words; i++) begin
      if (u_mem.mem[i] != want[i]) begin
        check(1'b0, $sformatf("%s: 0x%x has 0x%x, not 0x%x", what, Base + 32'(4 * i),
                              u_mem.mem[i], want[i]));
      end
    end
  endtask

  task automatic stop();
    enable = 1'b0;
    for (int unsigned i = 0; i < 20000 && active; i++) @(negedge clk);
    check(!active, "it stops");
    while (serving) @(negedge clk);
    walking = 1'b0;
  endtask

  // An element outside the tree that points to itself must not hold up the next microframes.
  task automatic test_endless();
    logic        found;
    logic [15:0] o;
    int unsigned waited;
    do build(); while (num_qhs < 2 || in_tree[MaxQhs]);
    o = widx(other_addr(0));
    want[o]      = element(MaxQhs);
    u_mem.mem[o] = want[o];
    for (int unsigned f = 0; f < 1024; f++) begin
      want[f]      = f[0] ? pointer(next_element(MaxQhs + NumOthers, f)) : element(MaxQhs);
      u_mem.mem[f] = want[f];
    end
    // The last microframe of a frame with such a list, and the first of one without
    do frindex = 13'($urandom | 32'd7); while (frindex[3]);
    for (int unsigned q = 0; q < num_qhs; q++) begin
      want[widx(qh_addr(q)) + 2][0]      = 1'b1;
      u_mem.mem[widx(qh_addr(q)) + 2][0] = 1'b1;
    end
    enable  = 1'b1;
    uframe  = 1'b1;
    walking = 1'b0;
    @(negedge clk);
    uframe = 1'b0;
    repeat (3000) @(negedge clk);
    check(!xreq_valid && !serving, "nothing to do there");
    frindex++;
    uframe  = 1'b1;
    walking = 1'b1;
    place   = MaxQhs + NumOthers;
    @(negedge clk);
    uframe = 1'b0;
    waited = 0;
    while (!(quiet > 300) && waited < 100_000) begin
      @(negedge clk);
      waited++;
    end
    next_due(found);
    check(!found, "the microframe after an endless list");
    stop();
    repeat (300) @(negedge clk);
    compare("an endless list");
  endtask

  // Such lists in every frame, and the asynchronous schedule can still end.
  task automatic test_endless_all();
    logic [15:0] o;
    build();
    o            = widx(other_addr(0));
    want[o]      = element(MaxQhs);
    u_mem.mem[o] = want[o];
    for (int unsigned f = 0; f < 1024; f++) u_mem.mem[f] = element(MaxQhs);
    addr_set     = 1'b1;
    async_enable = 1'b1;
    @(negedge clk);
    addr_set = 1'b0;
    repeat (1000) @(negedge clk);
    check(async_active, "the asynchronous schedule is on");
    enable = 1'b1;
    for (int unsigned i = 0; i < 4; i++) begin
      uframe = 1'b1;
      @(negedge clk);
      uframe = 1'b0;
      repeat (1500) @(negedge clk);
      if (i == 1) async_enable = 1'b0;
    end
    check(!async_active, "it ends beside a periodic list without an end");
    stop();
    repeat (300) @(negedge clk);
  endtask

  int unsigned lists = 0;
  initial begin
    repeat (5) @(negedge clk);
    rst_n = 1'b1;
    repeat (5) @(negedge clk);
    for (int unsigned i = 0; i < 120; i++) begin
      lists++;
      if (i == 60) begin
        max_latency = 30;
        stall       = 1'b1;
      end
      root_tt = (i % 4 == 1);
      build();
      frindex      = 13'($urandom);
      addr_set     = 1'b1;
      async_enable = (i % 3 != 0);
      enable       = 1'b1;
      @(negedge clk);
      addr_set = 1'b0;
      for (int unsigned u = 0; u < 200; u++) begin
        new_uframe();
        if ($urandom_range(40) == 0) begin
          repeat ($urandom_range(300)) @(negedge clk);
          stop();
          repeat ($urandom_range(300)) @(negedge clk);
          check(!xreq_valid || !xreq.periodic, "nothing goes on");
          enable = 1'b1;
        end
        if ($urandom_range(20) == 0) begin
          repeat ($urandom_range(300)) @(negedge clk);
          async_enable = !async_enable;
        end
      end
      async_enable = 1'b0;
      stop();
      while (async_active) @(negedge clk);
      repeat (10) @(negedge clk);
      check(&u_pktbuf.free_q, "every slot is free again");
      check(usbints == want_usbints && usberrints == want_usberrints,
            $sformatf("%0d and %0d interrupts, not %0d and %0d", usbints, usberrints, want_usbints,
                      want_usberrints));
      compare($sformatf("list %0d", i));
    end
    root_tt = 1'b0;
    for (int unsigned i = 0; i < 10; i++) test_endless();
    test_endless_all();
    check(sleeps > 1000, "enough sleep");
    check(mem_errors == 0, "no rule of TL-UL broken");
    $display("%0d transactions, %0d not attempted, %0d of the asynchronous schedule", transactions,
             not_attempted, asyncs);
    $display("%0d qTDs, %0d halts, %0d overruns, %0d with Mult above 1", completed, halts, overruns,
             high_bandwidth);
    check(transactions > 1000 && completed > 300 && halts > 50 && overruns > 100 &&
          not_attempted > 100 && high_bandwidth > 100, "enough of each");
    if (errors == 0) $display("PASS usb_ehci_periodic_tb");
    else $display("FAIL usb_ehci_periodic_tb: %0d errors", errors);
    $finish;
  end

  // A test that never ends
  initial begin
    int unsigned lists_before;
    do begin
      lists_before = lists;
      #20us;
    end while (lists != lists_before);
    $display("FAIL usb_ehci_periodic_tb: timeout in list %0d", lists);
    $finish;
  end

endmodule
