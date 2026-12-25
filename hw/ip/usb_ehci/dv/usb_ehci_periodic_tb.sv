// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Unit test of the periodic schedule (run.sh): usb_ehci_sched with the real packet buffer and TL-UL
// back-end, a frame list with a random tree of interrupt queue heads, iTDs and siTDs behind it, and
// an asynchronous schedule that never has nothing to do. In place of the USB side there is a model
// of the devices with random answers, some of them behind hubs with a transaction translator. It
// follows the engine's reads of these elements in its own copy of the memory: it checks that they
// come in the lists' order, that each transaction is the one that EHCI's rules ask for in this
// microframe, and in the end that the memory is the same.
// Prints PASS or FAIL.

module usb_ehci_periodic_tb;
  import usb_ehci_pkg::*;

  localparam int unsigned Words = 65536;
  localparam logic [31:0] Base = 32'h1000_0000;
  localparam int unsigned MaxQhs = 12;
  localparam int unsigned NumQtds = 6;    // for each queue head
  // Of the tree: every 8, 4 and 2 frames, and every frame. The restore FSTN is a level of its own.
  localparam int unsigned NumLevels = 5;
  localparam int unsigned LevelRestore = 3;
  localparam int unsigned LevelAll = 4;
  localparam int unsigned NumOthers = 16;  // elements that are not queue heads
  localparam int unsigned IsoPages = 8;   // at the memory's end, for the isochronous payload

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
    .root_hub0_i    (1'b0),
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
  // is for payload, with the last pages for that of iTDs and siTDs.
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
    // Some end in the next page.
    if (total > 1 && $urandom_range(3) == 0) begin
      next_byte = (next_byte + total) / 4096 * 4096 + 4096 - $urandom_range(total - 1, 1);
    end
    want[o + 3] = Base + 32'(next_byte);
    for (int unsigned b = 1; b < 5; b++) begin
      want[o + 3 + 16'(b)] = {want[o + 3][31:12] + 20'(b), 12'h0};
    end
    next_byte += total;
  endtask

  // The pointer to the element with each number: first the queue heads, then the others, of which
  // every third is an FSTN
  localparam int unsigned Restore = MaxQhs + 1;
  function automatic logic [31:0] element(int unsigned e);
    logic [1:0] kind;
    if (e < MaxQhs) return qh_addr(e) | 32'h2;
    kind = 2'(e % 3);
    if (kind == 2'd1) kind = 2'd3;
    return other_addr(e - MaxQhs) | {29'd0, kind, 1'b0};
  endfunction

  function automatic logic is_itd(int unsigned e);
    return e >= MaxQhs && e < MaxQhs + NumOthers && e % 3 == 0;
  endfunction

  function automatic logic is_sitd(int unsigned e);
    return e >= MaxQhs && e < MaxQhs + NumOthers && e % 3 == 2;
  endfunction

  function automatic logic [19:0] iso_page();
    return 20'((Base + 32'(4 * Words)) >> 12) - 20'($urandom_range(IsoPages, 1));
  endfunction

  // The siTD's state and payload, as software makes them for one packet
  task automatic build_sitd_state(int unsigned e, logic is_active);
    logic [15:0] o;
    logic [31:0] state, page0, page1;
    int unsigned total, count;
    logic        is_in;
    o     = widx(other_addr(e - MaxQhs));
    is_in = want[o + 1][31];
    total = ($urandom_range(2) == 0) ? $urandom_range(1023) : $urandom_range(200);
    // One start-split for each bit of the S-mask at most
    if (!is_in && total > 188 * $countones(want[o + 2][7:0])) total = $urandom_range(188);
    count = (total + 187) / 188;
    if (count == 0) count = 1;
    state        = $urandom;
    state[25:16] = 10'(total);
    state[15:0]  = '0;
    state[7]     = is_active;
    // An IN's first complete-splits can be for the siTD before. For an OUT the bit must not matter.
    state[1]     = (is_in && !want[o + 6][0]) ? ($urandom_range(3) != 0) : ($urandom_range(7) == 0);
    page0        = {iso_page(), 12'($urandom)};
    page1        = {iso_page(), 12'($urandom)};
    if (total != 0 && 1'($urandom)) page0[11:0] = 12'(4096 - $urandom_range(total, 1));
    if (32'(page0[11:0]) + total > 4096) state[30] = 1'b0;
    page1[4:0] = {1'b0, count != 1, 3'(count)};
    want[o + 3] = state;
    want[o + 4] = page0;
    want[o + 5] = page1;
  endtask

  task automatic build_sitd(int unsigned e);
    logic [15:0] o;
    int unsigned first, count, other;
    o = widx(other_addr(e - MaxQhs));
    want[o + 1]       = {25'($urandom), 7'(e + 1)};
    want[o + 2][15:0] = '0;
    first = $urandom_range(7);
    count = $urandom_range(6, 1);
    if (want[o + 1][31]) begin
      want[o + 2][first[4:0]] = 1'b1;
      for (int unsigned i = 0; i < count; i++) want[o + 2][5'(8 + (first + 2 + i) % 8)] = 1'b1;
      if ($urandom_range(5) == 0) want[o + 2][15:0] = 16'($urandom);
    end else begin
      for (int unsigned i = 0; i < count; i++) want[o + 2][5'((first + i) % 8)] = 1'b1;
    end
    other = MaxQhs + 2 + 3 * $urandom_range((NumOthers - 3) / 3);
    want[o + 6] = 1'($urandom) ? ($urandom | 32'h1) : other_addr(other - MaxQhs);
    build_sitd_state(e, $urandom_range(3) != 0);
  endtask

  // Two siTDs of one IN endpoint that take turns, with complete-splits in the next frame (EHCI 1.0
  // cases 2a and 2b)
  task automatic build_sitd_pair(int unsigned e);
    logic [15:0] o, other;
    o     = widx(other_addr(e - MaxQhs));
    other = widx(other_addr(e + 3 - MaxQhs));
    want[o + 1][31]   = 1'b1;
    want[o + 2][15:0] = 1'($urandom) ? 16'hc310 : 16'h7d01;
    want[other + 2]   = want[o + 2];
    want[other + 1]   = {want[o + 1][31:7], 7'(e + 4)};
    want[o + 6]       = other_addr(e + 3 - MaxQhs);
    want[other + 6]   = other_addr(e - MaxQhs);
    build_sitd_state(e, 1'b1);
    build_sitd_state(e + 3, 1'b1);
  endtask

  // Software gives an iTD a transaction for microframe u.
  task automatic build_itd_xact(int unsigned e, logic [2:0] u, logic is_active);
    logic [15:0] o;
    logic [31:0] t;
    int unsigned max_packet;
    o          = widx(other_addr(e - MaxQhs));
    max_packet = 32'(want[o + 10][10:0]);
    if (max_packet > 1024) max_packet = 1024;
    t        = $urandom;
    t[31]    = is_active;
    t[30:28] = '0;
    t[27:16] = ($urandom_range(3) == 0) ? 12'($urandom_range(3072)) :
                                          12'($urandom_range(max_packet));
    t[14:12] = 3'($urandom_range(5));
    // Many end in the next page.
    if (1'($urandom)) t[11:0] = 12'(4096 - $urandom_range(max_packet, 1));
    want[o + 1 + 16'(u)] = t;
  endtask

  task automatic build_itd(int unsigned e);
    logic [15:0] o;
    o = widx(other_addr(e - MaxQhs));
    for (int unsigned i = 0; i < 7; i++) begin
      want[o + 9 + 16'(i)][31:12] = iso_page();
    end
    want[o + 9][6:0]   = 7'(e + 1);
    want[o + 10][10:0] = 11'(($urandom_range(3) == 0) ? $urandom_range(1100, 1) :
                                                         $urandom_range(200, 1));
    want[o + 11][1:0]  = 2'(($urandom_range(3) == 0) ? $urandom : 1);
    for (int unsigned u = 0; u < 8; u++) build_itd_xact(e, 3'(u), $urandom_range(3) != 0);
  endtask

  // Elements are in the tree by their level, and there in one of its branches, by their order.
  int unsigned level [MaxQhs + NumOthers];
  int unsigned branch [MaxQhs + NumOthers];
  logic        in_tree [MaxQhs + NumOthers];

  function automatic int unsigned period(int unsigned l);
    return (l >= LevelRestore) ? 1 : 8 >> l;
  endfunction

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
        if (in_tree[i] && level[i] == l && branch[i] == frame % period(l)) return i;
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

  // An FSTN with a pointer back to a queue head at full or low speed that is not in every frame, in
  // a list of the frame after it. Without one the FSTN stays where it is, with no such pointer.
  task automatic build_save(int unsigned e);
    int unsigned q;
    for (int unsigned i = 0; i < 40; i++) begin
      q = $urandom_range(num_qhs - 1);
      if (level[q] < LevelRestore && want[widx(qh_addr(q)) + 1][13] == 1'b0) begin
        level[e]  = $urandom_range(level[q]);
        branch[e] = (branch[q] + 1 + period(level[q]) * $urandom_range(7)) % period(level[e]);
        in_tree[e] = 1'b1;
        want[widx(other_addr(e - MaxQhs)) + 1] = qh_addr(q) | 32'h2;
        return;
      end
    end
  endtask

  task automatic build();
    int unsigned count, max_packet, s_uframe;
    logic [31:0] ep;
    logic [15:0] o;
    qtd_pid_e    pid;
    for (int unsigned i = 0; i < Words; i++) want[i] = $urandom;
    num_qhs   = ($urandom_range(3) == 0) ? $urandom_range(3, 1) : MaxQhs;
    next_byte = 32'h3000;
    for (int unsigned e = 0; e < MaxQhs + NumOthers; e++) begin
      level[e]   = $urandom_range(LevelRestore);
      if (level[e] == LevelRestore) level[e] = LevelAll;
      branch[e]  = $urandom_range(period(level[e]) - 1);
      in_tree[e] = (e < num_qhs) || (e >= MaxQhs && 1'($urandom));
    end
    for (int unsigned q = 0; q < num_qhs; q++) begin
      o          = widx(qh_addr(q));
      count      = $urandom_range(NumQtds - 1, 1);
      max_packet = ($urandom_range(2) == 0) ? $urandom_range(1024, 1) : $urandom_range(64, 1);
      pid        = 1'($urandom) ? QtdPidIn : QtdPidOut;
      ep         = $urandom;
      ep[6:0]    = 7'(q + 1);
      ep[7]      = 1'b0;                   // I
      ep[11:8]   = 4'(q + 3);
      ep[13:12]  = ($urandom_range(15) == 0) ? 2'd3 : SpeedHigh;
      if (1'($urandom)) begin
        ep[13:12]  = 2'($urandom_range(1));
        max_packet = $urandom_range(64, 1);
        // Many of them are in every frame, as a transaction may end in the next one.
        if (1'($urandom)) level[q] = LevelAll;
        if (level[q] == LevelAll) branch[q] = 0;
      end
      ep[26:16]  = 11'(max_packet);
      want[o + 1] = ep;
      want[o + 2] = $urandom;
      want[o + 2][31:30] = 2'($urandom_range(3, 1));  // Mult
      want[o + 2][7:0]   = 8'h01 << $urandom_range(7);
      if ($urandom_range(1) == 0 && ep[13:12] == SpeedHigh) want[o + 2][7:0] = 8'($urandom);
      if (ep[13:12] != SpeedHigh) begin
        // The masks as software makes them: a start-split, and from two microframes later on two or
        // three complete-splits. Some are anything.
        s_uframe             = $urandom_range(7);
        want[o + 2][7:0]     = 8'h01 << s_uframe;
        want[o + 2][15:8]    = '0;
        for (int unsigned i = 2; i < 5; i++) begin
          want[o + 2][5'(8 + (s_uframe + i) % 8)] = (i != 4) || (s_uframe != 6);
        end
        if ($urandom_range(5) == 0) want[o + 2][15:0] = 16'($urandom);
      end
      want[o + 3] = '0;
      want[o + 4] = qtd_addr(q, 0);
      want[o + 5] = 32'h1;
      want[o + 6] = {1'($urandom), ($urandom_range(15) == 0) ? 31'h40 : 31'h0} |
                    32'($urandom_range(1));
      for (int unsigned i = 0; i <= count; i++) build_qtd(q, i, count, pid, max_packet);
    end
    check(next_byte < 4 * Words - 4096 * IsoPages, "enough memory for the payload");
    // One FSTN ends the way back, before what is in every frame.
    for (int unsigned e = MaxQhs; e < MaxQhs + NumOthers; e++) begin
      want[widx(other_addr(e - MaxQhs)) + 1] = 32'h1;
      if (is_itd(e)) build_itd(e);
      if (is_sitd(e)) build_sitd(e);
      if (e == Restore) begin
        level[e]   = LevelRestore;
        branch[e]  = 0;
        in_tree[e] = 1'b1;
      end else if (e % 3 == 1) begin
        build_save(e);
      end
    end
    for (int unsigned e = MaxQhs + 2; e < MaxQhs + 2 + 12; e += 6) begin
      if (1'($urandom)) begin
        build_sitd_pair(e);
        for (int unsigned i = 0; i < 2; i++) begin
          level[e + 3 * i]   = 2;
          branch[e + 3 * i]  = i;
          in_tree[e + 3 * i] = 1'b1;
        end
      end
    end
    for (int unsigned f = 0; f < 1024; f++) begin
      want[f] = pointer(next_element(MaxQhs + NumOthers, f));
    end
    for (int unsigned e = MaxQhs; e < MaxQhs + NumOthers; e++) begin
      want[widx(other_addr(e - MaxQhs))] = pointer(next_element(e, branch[e]));
    end
    for (int unsigned q = 0; q < num_qhs; q++) begin
      want[widx(qh_addr(q))] = pointer(next_element(q, branch[q]));
    end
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
  logic        walking = 1'b0;              // its walk has begun
  logic        want_walk = 1'b0;            // it should begin
  logic [12:0] walk_frindex = '0;           // its microframe
  logic        recovery = 1'b0;             // it is in the list of the frame before
  logic [31:0] way_back = '0;
  logic        want_xact = 1'b0;            // the last element read must have a transaction
  logic        want_retry = 1'b0;           // or the same one again
  logic [31:0] ov [12];                     // the queue head with what the engine loads into it
  int unsigned completed = 0;
  int unsigned halts = 0;
  int unsigned transactions = 0;
  int unsigned overruns = 0;
  int unsigned not_attempted = 0;
  int unsigned missed_ins = 0;
  int unsigned missed_outs = 0;
  int unsigned inactivated = 0;
  int unsigned recovered = 0;
  int unsigned not_there = 0;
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

  // The next queue head, iTD or siTD in the walk after place, or the number that means none
  function automatic int unsigned next_visit();
    logic        unused_there;
    logic [31:0] unused_back;
    follow(next_visit, unused_there, unused_back);
  endfunction

  // Follows the pointers as EHCI 1.0 section 4.12.2.2.1 says, to the next queue head, iTD or
  // siTD, and what holds there.
  function automatic void follow(output int unsigned q, output logic there,
                                 output logic [31:0] back);
    logic [31:0] link, normal, other;
    logic        unused_link;
    there = recovery;
    back  = way_back;
    link  = want[(place == MaxQhs + NumOthers) ? 16'(walk_frindex[12:3]) :
                 (place >= MaxQhs) ? widx(other_addr(place - MaxQhs)) : widx(qh_addr(place))];
    q     = MaxQhs + NumOthers;
    // Unless the list never ends
    for (int unsigned i = 0; i < 100; i++) begin
      if (link[0]) return;
      if (link[2:1] == 2'd1) begin
        q = 32'(link[11:6]);
        return;
      end
      if (link[1] == 1'b0 && !there) begin
        q = MaxQhs + ((link & 32'hffff_ffe0) - other_addr(0)) / 64;
        return;
      end
      unused_link = ^link[4:3];
      normal = want[widx({link[31:5], 5'd0})];
      other  = want[widx({link[31:5], 5'd0}) + 1];
      if (link[2:1] == 2'd3 && walk_frindex[2:0] < 3'd2 && !there && !other[0]) begin
        there = 1'b1;
        back  = normal;
        link  = other;
      end else if (link[2:1] == 2'd3 && there && other[0]) begin
        there = 1'b0;
        link  = back;
      end else begin
        link = normal;
      end
    end
  endfunction

  // The queue head as it must be in memory
  task automatic store_ov();
    for (int unsigned i = 0; i < 12; i++) want[widx(qh_addr(place)) + 16'(i)] = ov[i];
  endtask

  // Complete-splits were left out: an IN halts, and an OUT starts again.
  task automatic lose(logic missed);
    qtd_token_t t;
    t        = ov[6];
    t.split  = 1'b0;
    t.missed = t.missed || missed;
    if (t.pid == QtdPidIn) begin
      t.halted              = 1'b1;
      t.active              = 1'b0;
      want[widx(ov[3]) + 2] = t;
      want_usberrints++;
      want_usbints += 32'(t.ioc);
      missed_ins++;
    end else begin
      missed_outs++;
    end
    ov[6] = t;
    store_ov();
  endtask

  // The engine has read queue head q. What must it do with it?
  task automatic visit(int unsigned q);
    logic [15:0] o, d;
    logic [31:0] ptr;
    logic [7:0]  s_mask, c_mask, prog;
    logic [2:0]  u, u_before;
    logic        split, in_order, there;
    int unsigned want_q;
    logic [31:0] back;
    follow(want_q, there, back);
    check(walking && !want_xact && q == want_q, $sformatf("queue head %0d after %0d", q, place));
    recovery   = there;
    way_back   = back;
    want_retry = 1'b0;
    place      = q;
    u          = walk_frindex[2:0];
    u_before   = u - 3'd1;
    o          = widx(qh_addr(q));
    for (int unsigned i = 0; i < 12; i++) ov[i] = want[o + 16'(i)];
    split  = (ov[1][13:12] != SpeedHigh);
    s_mask = ov[2][7:0];
    c_mask = ov[2][15:8];
    prog   = ov[8][7:0];
    if (ov[1][13:12] == 2'd3 || ov[6][6]) return;
    if (recovery) begin
      // Only complete-splits, and not where a start-split should be
      if (!split || !ov[6][7] || !ov[6][1] || s_mask[u]) begin
        not_there++;
        return;
      end
      recovered += 32'(c_mask[u]);
    end
    if (split && ov[1][7] && !(ov[6][7] && ov[6][1])) begin
      if (ov[6][7]) begin
        inactivated++;
        ov[6][7] = 1'b0;
        store_ov();
      end
      return;
    end
    if (ov[6][7] && split && ov[6][1]) begin
      // A complete-split comes next.
      in_order = (ov[9][4:0] == walk_frindex[7:3]) && !prog[u] &&
                 !(c_mask[u_before] && !prog[u_before]);
      if (s_mask[u] || (c_mask[u] && !in_order)) lose(1'b1);
      else want_xact = c_mask[u];
      return;
    end
    if (!s_mask[u]) return;
    if (!ov[6][7]) begin
      ptr = (ov[6][30:16] != '0 && !ov[5][0]) ? ov[5] : ov[4];
      if (ptr[0]) return;
      ptr[4:0] = '0;
      d        = widx(ptr);
      if (!want[d + 2][7]) return;
      ov[3] = ptr;
      for (int unsigned i = 0; i < 8; i++) begin
        ov[4 + i] = want[d + 16'(i)];
        if (i > 3) ov[4 + i][11:0] = '0;
      end
      ov[5][4:1] = '0;
      if (!split) ov[6][0] = want[o + 6][0];
      if (!ov[1][14]) ov[6][31] = want[o + 6][31];
    end
    want_xact = 1'b1;
  endtask

  // The engine has read the iTD with number e.
  task automatic visit_itd(int unsigned e);
    int unsigned want_e;
    logic        there;
    logic [31:0] back;
    follow(want_e, there, back);
    check(walking && !want_xact && !there && e == want_e, $sformatf("iTD %0d after %0d", e, place));
    recovery   = there;
    way_back   = back;
    want_retry = 1'b0;
    place      = e;
    want_xact  = want[widx(other_addr(e - MaxQhs)) + 1 + 16'(walk_frindex[2:0])][31];
  endtask

  // The siTD that the engine works on, which it can come to by a back pointer, and what it must
  // read next, if it isn't the next element
  typedef enum logic [1:0] {
    SitdListed,
    SitdBefore,  // by the back pointer
    SitdAgain    // the one in the list, as the one before has ended
  } sitd_way_e;
  int unsigned sitd = 0;
  sitd_way_e   sitd_way = SitdListed;
  sitd_way_e   sitd_next = SitdListed;
  logic        sitd_usbint = 1'b0;     // in this visit
  logic        sitd_usberrint = 1'b0;
  int unsigned sitd_tries = 0;
  int unsigned sitds_missed = 0;
  int unsigned sitds_before = 0;
  int unsigned sitds_again = 0;
  int unsigned sitd_both = 0;

  // The engine writes the state with zeros in the reserved bits.
  task automatic store_sitd(logic [31:0] state, logic failed);
    logic [15:0] o;
    logic        unused_state;
    unused_state = ^state[29:26];
    o           = widx(other_addr(sitd - MaxQhs));
    want[o + 3] = {state[31:30], 4'd0, state[25:0]};
    want[o + 5] = {want[o + 5][31:12], 7'd0, want[o + 5][4:0]};
    // Two siTDs that end in one visit set USBSTS once.
    want_usbints    += 32'(!state[7] && state[31] && !sitd_usbint);
    want_usberrints += 32'(failed && !sitd_usberrint);
    sitd_usbint      = sitd_usbint || (!state[7] && state[31]);
    sitd_usberrint   = sitd_usberrint || failed;
    if (!state[7] && sitd_way == SitdBefore) sitd_next = SitdAgain;
  endtask

  task automatic visit_sitd(int unsigned e);
    logic [15:0] o;
    logic [31:0] state, back;
    logic [7:0]  s_mask, c_mask;
    logic [2:0]  u, u_before;
    logic        complete, there;
    int unsigned want_e;
    sitd_way = sitd_next;
    unique case (sitd_next)
      SitdBefore: check(other_addr(e - MaxQhs) == want[widx(other_addr(place - MaxQhs)) + 6],
                        "the siTD before");
      SitdAgain:  check(e == place, "the siTD in the list again");
      default: begin
        follow(want_e, there, back);
        check(walking && !want_xact && !there && e == want_e,
              $sformatf("siTD %0d after %0d", e, place));
        recovery       = there;
        way_back       = back;
        want_retry     = 1'b0;
        place          = e;
        sitd_usbint    = 1'b0;
        sitd_usberrint = 1'b0;
      end
    endcase
    sitd_next  = SitdListed;
    sitd       = e;
    sitd_tries = 0;
    u          = walk_frindex[2:0];
    u_before   = u - 3'd1;
    o          = widx(other_addr(e - MaxQhs));
    s_mask     = want[o + 2][7:0];
    c_mask     = want[o + 2][15:8];
    state      = want[o + 3];
    complete   = want[o + 1][31] && state[1];
    if (!state[7]) begin
      if (sitd_way == SitdBefore) sitd_next = SitdAgain;
    end else if (sitd_way == SitdAgain) begin
      sitds_again++;
      state[1]  = 1'b0;
      want_xact = (u == 3'd0) && s_mask[0];
      sitd_both += 32'(want_xact);
      store_sitd(state, 1'b0);
    end else if (sitd_way == SitdListed && complete && !want[o + 6][0] &&
                 (u == 3'd0 || (u == 3'd1 && !s_mask[0]))) begin
      sitd_next = SitdBefore;
    end else if ((sitd_way == SitdBefore &&
                  (!complete || (c_mask[7] && !state[15]) ||
                   (u == 3'd1 && c_mask[0] && !state[8]))) ||
                 (complete && c_mask[u] && c_mask[u_before] && !state[5'(8 + 32'(u_before))])) begin
      sitds_missed++;
      state[7] = 1'b0;
      state[2] = 1'b1;
      store_sitd(state, 1'b1);
    end else begin
      want_xact = complete ? c_mask[u] : s_mask[u];
      sitds_before += 32'(want_xact && sitd_way == SitdBefore);
    end
  endtask

  logic iso_received = 1'b0;  // payload of the element that the engine works on
  // Follows the reads. The engine takes the microframe as it begins the walk.
  initial begin
    forever begin
      @(negedge clk);
      if (req_valid && req_ready && req.we && req.addr >= 30'(other_addr(0) >> 2) &&
          req.addr < 30'(other_addr(NumOthers) >> 2)) begin
        check(!(iso_received && u_dut.u_walk.moving_q),
              "isochronous data is in memory before its status");
        iso_received = 1'b0;
      end
      if (req_valid && req_ready && !req.we) begin
        if (req.addr[31:12] == Base[31:12]) begin
          check(want_walk, "one walk in a microframe");
          // A complete-split that should be sent again has no time any more.
          if (want_retry) begin
            lost_retries++;
            lose(1'b0);
            want_retry = 1'b0;
          end
          walk_frindex = u_dut.u_walk.frindex_q;
          check(req.addr[11:2] == walk_frindex[12:3], "the entry of this frame");
          check(walk_frindex == frindex || since_uframe < 100, "the walk is for this microframe");
          // It may still be behind by a microframe.
          want_walk = (walk_frindex != frindex);
          walking   = 1'b1;
          recovery  = 1'b0;
          want_xact = 1'b0;
          check(sitd_next == SitdListed, "it reads the siTD in the list again");
          place     = MaxQhs + NumOthers;
        end else if (req.addr >= 30'(qh_addr(0) >> 2) && req.addr < 30'(qh_addr(MaxQhs) >> 2)) begin
          visit(32'(req.addr[11:6]));
        end else if (req.addr >= 30'(other_addr(0) >> 2) &&
                     req.addr < 30'(other_addr(NumOthers) >> 2)) begin
          if (req.len == 4'd15) begin
            visit_itd(MaxQhs + (32'({req.addr, 2'd0}) - other_addr(0)) / 64);
          end else if (req.len == 4'd6) begin
            visit_sitd(MaxQhs + (32'({req.addr, 2'd0}) - other_addr(0)) / 64);
          end
        end
      end
    end
  end

  // Of the payload's byte i
  function automatic logic [31:0] payload_addr(int unsigned i);
    int unsigned pos;
    pos = 32'(ov[7][11:0]) + i;
    return {ov[4'd7 + 4'(ov[6][14:12]) + 4'(pos / 4096)][31:12], 12'(pos)};
  endfunction

  // The transfer ends or goes on with n bytes, and the queue head must be written.
  task automatic result(qtd_token_t t, int unsigned n, logic retired);
    int unsigned pos;
    pos         = 32'(ov[7][11:0]) + n;
    t.c_page    = t.c_page + 3'(pos / 4096);
    ov[7][11:0] = 12'(pos);
    if (retired) begin
      t.active              = 1'b0;
      want[widx(ov[3]) + 2] = t;
      if (t.halted) begin
        halts++;
        want_usberrints++;
      end else begin
        completed++;
      end
      if (t.ioc || (!t.halted && t.total != '0)) want_usbints++;
    end
    ov[6] = t;
    store_ov();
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

  // The device's bytes, to where they belong after those that came before
  task automatic receive(logic [2:0] to_slot, int unsigned got, int unsigned n, logic stored);
    logic [31:0] a;
    for (int unsigned i = 0; i < n; i++) begin
      a         = payload_addr(got + i);
      usb_we    = 1'b1;
      usb_waddr = {to_slot, 10'(i)};
      usb_wdata = 8'($urandom);
      if (stored) want[widx(a)][8*a[1:0]+:8] = usb_wdata;
      @(negedge clk);
    end
    usb_we = 1'b0;
  endtask

  // The transfer goes on after n bytes in all.
  task automatic progress(qtd_token_t t, int unsigned n, int unsigned max_packet, logic mult);
    t.data1 = !t.data1;
    t.total = t.total - 15'(n);
    if (t.cerr != '0) t.cerr = 2'd3;
    if (mult) begin
      t.xact_err = 1'b1;
      high_bandwidth++;
    end
    result(t, n, t.total == '0 || (t.pid == QtdPidIn && n < max_packet));
  endtask

  int unsigned start_splits = 0;
  int unsigned parts = 0;
  int unsigned last_nyets = 0;
  int unsigned last_parts = 0;
  int unsigned retries = 0;
  int unsigned lost_retries = 0;
  int unsigned split_babbles = 0;
  int unsigned repeats = 0;

  task automatic serve_start(qtd_token_t t);
    xact_flags_t flags;
    start_splits++;
    flags         = '0;
    flags.aborted = ($urandom_range(15) == 0);
    t.split       = 1'b1;
    ov[8][7:0]    = '0;
    ov[9][11:5]   = '0;
    ov[9][4:0]    = walk_frindex[7:3] + 5'(walk_frindex[2:0] >= 3'd6);
    result(t, 0, 1'b0);
    answer(flags, '0, 0);
  endtask

  task automatic serve_complete(qtd_token_t t, logic [2:0] to_slot, int unsigned expect_len,
                                int unsigned max_packet);
    xact_flags_t flags;
    logic [3:0]  pid, data_pid;
    int unsigned got, n, answer_kind;
    logic        is_in, last;
    flags     = '0;
    is_in     = (t.pid == QtdPidIn);
    got       = 32'(ov[9][11:5]);
    data_pid  = t.data1 ? PidData1 : PidData0;
    n         = 0;
    ov[8][5'(walk_frindex[2:0])] = 1'b1;
    ov[9][4:0] = walk_frindex[7:3] + 5'(walk_frindex[2:0] == 3'd7);
    last        = (ov[2][15:8] & ~ov[8][7:0]) == '0;
    answer_kind = $urandom_range(11);
    // The last one often has nothing, or only a part.
    if (last && 1'($urandom)) answer_kind = 6;
    // After a part of the packet mostly the rest, or more than that
    if (got != 0 && 1'($urandom)) answer_kind = $urandom_range(10, 9);
    unique case (answer_kind)
      0: begin
        // The device's NAK
        pid     = PidNak;
        t.split = 1'b0;
        if (t.cerr != '0) t.cerr = 2'd3;
        result(t, 0, 1'b0);
      end
      1, 2: begin
        // The translator had an error, or gives an answer that doesn't belong.
        pid        = 1'($urandom) ? PidPreErr : is_in ? PidAck : PidMData;
        t.split    = 1'b0;
        t.xact_err = 1'b1;
        t.halted   = (t.cerr == 2'd1);
        if (t.cerr != '0) t.cerr--;
        result(t, 0, t.halted);
      end
      3: begin
        pid      = PidStall;
        t.split  = 1'b0;
        t.halted = 1'b1;
        result(t, 0, 1'b1);
      end
      4, 5: begin
        // Nothing comes, or it's broken: at once again, unless that was the last error allowed.
        flags      = 7'(1 << $urandom_range(5, 1));
        pid        = is_in ? data_pid : PidAck;
        t.xact_err = 1'b1;
        t.halted   = (t.cerr == 2'd1);
        t.split    = !t.halted;
        if (t.cerr != '0) t.cerr--;
        want_xact  = !t.halted;
        want_retry = !t.halted;
        retries++;
        result(t, 0, t.halted);
      end
      6, 7, 8: begin
        pid = PidNyet;
        // Part of the packet with the last one leaves nothing to ask for the rest. That is seen
        // later.
        if (last && !(is_in && 1'($urandom))) begin
          last_nyets++;
          t.split    = 1'b0;
          t.xact_err = 1'b1;
          t.halted   = (t.cerr == 2'd1);
          if (t.cerr != '0) t.cerr--;
          result(t, 0, t.halted);
        end else if (is_in && (last || 1'($urandom))) begin
          // Part of the packet
          parts++;
          last_parts += 32'(last);
          pid = PidMData;
          n   = $urandom_range(expect_len - got);
          receive(to_slot, got, n, 1'b1);
          ov[9][11:5] = 7'(got + n);
          result(t, 0, 1'b0);
        end else begin
          result(t, 0, 1'b0);
        end
      end
      9: begin
        // More than there should be, or the packet before again
        if (is_in && 1'($urandom)) begin
          split_babbles++;
          pid      = 1'($urandom) ? data_pid : PidMData;
          n        = expect_len - got + 1;
          if (got + n > max_packet) begin
            flags.overflow = 1'b1;
            n              = max_packet - got;
          end
          t.split  = 1'b0;
          t.babble = 1'b1;
          t.halted = 1'b1;
          receive(to_slot, got, n, 1'b0);
          result(t, 0, 1'b1);
        end else begin
          pid = is_in ? (t.data1 ? PidData0 : PidData1) : PidNak;
          repeats += 32'(is_in);
          t.split = 1'b0;
          if (!is_in && t.cerr != '0) t.cerr = 2'd3;
          n = is_in ? $urandom_range(expect_len - got) : 0;
          receive(to_slot, got, n, 1'b0);
          result(t, 0, 1'b0);
        end
      end
      default: begin
        t.split = 1'b0;
        pid     = is_in ? data_pid : PidAck;
        n       = is_in ? $urandom_range(expect_len - got) : 0;
        if (is_in && 1'($urandom)) n = expect_len - got;
        receive(to_slot, got, n, 1'b1);
        progress(t, is_in ? got + n : expect_len, max_packet, 1'b0);
      end
    endcase
    answer(flags, pid, 11'(n));
  endtask

  int unsigned iso_ins = 0;
  int unsigned iso_outs = 0;
  int unsigned iso_errors = 0;
  int unsigned iso_babbles = 0;
  int unsigned iso_crossings = 0;
  // The transaction of an iTD. Whatever comes, it is over.
  task automatic serve_itd(xact_req_t r);
    logic [15:0] o, d;
    logic [31:0] t, a;
    logic [3:0]  pid;
    int unsigned max_packet, len, n;
    logic        is_in, error, unused_req;
    xact_flags_t flags;
    unused_req = ^{r.periodic, r.addr};
    o          = widx(other_addr(place - MaxQhs));
    d          = o + 1 + 16'(walk_frindex[2:0]);
    t          = want[d];
    is_in      = want[o + 10][11];
    max_packet = (want[o + 10][10:0] > 11'd1024) ? 1024 : 32'(want[o + 10][10:0]);
    len        = (32'(t[27:16]) < max_packet) ? 32'(t[27:16]) : max_packet;
    check(r.kind == (is_in ? XactIn : XactOut) && r.endp == want[o + 9][11:8] && !r.data1 &&
          32'(r.len) == len && r.iso && !r.low_on_full && r.split == '0 &&
          r.uframe == walk_frindex[2:0], "the request of an iTD");
    if (r.uframe != frindex[2:0] || $urandom_range(9) == 0) begin
      refuse();
      return;
    end
    want_xact = 1'b0;
    iso_crossings += 32'(32'(t[11:0]) + len > 4096);
    flags     = '0;
    pid       = '0;
    n         = 0;
    error     = ($urandom_range(3) == 0);
    if (error) flags = 7'(1 << $urandom_range(5, 1));
    if (is_in) begin
      iso_ins++;
      n   = 1'($urandom) ? len : $urandom_range(len);
      pid = 1'($urandom) ? PidData0 : {2'($urandom), 2'b11};
      if (error && 1'($urandom)) begin
        // Another kind of answer
        flags = '0;
        pid   = 1'($urandom) ? PidNak : PidStall;
        n     = 0;
      end else if (error && 1'($urandom)) begin
        flags          = '0;
        flags.overflow = 1'b1;
        n              = len;
        iso_babbles++;
      end
      for (int unsigned i = 0; i < n; i++) begin
        a         = itd_payload_addr(o, t, i);
        usb_we    = 1'b1;
        usb_waddr = {r.slot, 10'(i)};
        usb_wdata = 8'($urandom);
        if (!error) want[widx(a)][8*a[1:0]+:8] = usb_wdata;
        @(negedge clk);
      end
      usb_we       = 1'b0;
      iso_received = !error && n != 0;
      t[27:16]     = error ? '0 : 12'(n);
    end else begin
      iso_outs++;
      for (int unsigned i = 0; i < len; i++) begin
        usb_raddr = {r.slot, 10'(i)};
        @(negedge clk);
        a = itd_payload_addr(o, t, i);
        check(usb_rdata == want[widx(a)][8*a[1:0]+:8], "a payload byte of an iTD");
      end
    end
    iso_errors += 32'(error);
    t[31]       = 1'b0;
    if (flags.overflow) t[29] = 1'b1;
    else if (error || want[o + 11][1]) t[28] = 1'b1;
    want[d] = t;
    want_usbints    += 32'(t[15]);
    want_usberrints += 32'(error || want[o + 11][1]);
    answer(flags, pid, 11'(n));
  endtask

  int unsigned sitd_outs = 0;
  int unsigned sitd_starts = 0;
  int unsigned sitd_parts = 0;
  int unsigned sitd_lasts = 0;
  int unsigned sitd_nyets = 0;
  int unsigned sitd_retries = 0;
  int unsigned sitd_errors = 0;
  int unsigned sitd_crossings = 0;

  // The packet of siTD number sitd goes on by n bytes.
  function automatic logic [31:0] move_sitd(logic [31:0] state, int unsigned n);
    logic [15:0] o;
    int unsigned pos;
    o                 = widx(other_addr(sitd - MaxQhs));
    pos               = 32'(want[o + 4][11:0]) + n;
    want[o + 4][11:0] = 12'(pos);
    sitd_crossings   += pos / 4096;
    move_sitd         = state;
    move_sitd[30]     = state[30] || (pos >= 4096);
    move_sitd[25:16]  = state[25:16] - 10'(n);
  endfunction

  // Where byte i of the split's payload is
  function automatic logic [31:0] sitd_payload_addr(int unsigned i);
    logic [15:0] o;
    int unsigned pos;
    o   = widx(other_addr(sitd - MaxQhs));
    pos = 32'(want[o + 4][11:0]) + i;
    return {(want[o + 3][30] || pos >= 4096) ? want[o + 5][31:12] : want[o + 4][31:12], 12'(pos)};
  endfunction

  task automatic serve_sitd(xact_req_t r);
    logic [15:0] o;
    logic [31:0] state, a;
    logic [2:0]  u;
    logic [3:0]  pid;
    logic [1:0]  tp;
    logic        is_in, complete, last, failed, unused_req;
    int unsigned len, n;
    xact_split_t split;
    xact_flags_t flags;
    unused_req = ^{r.periodic, r.addr};
    o          = widx(other_addr(sitd - MaxQhs));
    u          = walk_frindex[2:0];
    state      = want[o + 3];
    is_in      = want[o + 1][31];
    complete   = is_in && state[1];
    tp         = want[o + 5][4:3];
    len        = 32'(state[25:16]);
    // A start-split of an IN has the whole length, for the root port's translator.
    if (!is_in && len > 188) len = 188;
    if (complete && len > 192) len = 192;
    split = '{en:       1'b1,
              complete: complete,
              hub_addr: want[o + 1][22:16],
              port:     want[o + 1][30:24],
              s:        !is_in && (tp == 2'd0 || tp == 2'd1),
              e:        !is_in && (tp == 2'd0 || tp == 2'd3),
              ep_type:  2'd1};
    check(r.kind == (is_in ? XactIn : XactOut) && r.endp == want[o + 1][11:8] && !r.data1 &&
          32'(r.len) == len && r.iso && !r.low_on_full && r.split == split && r.uframe == u,
          "the request of an siTD");
    flags  = '0;
    pid    = '0;
    n      = 0;
    failed = 1'b0;
    want_xact = 1'b0;
    if (r.uframe != frindex[2:0] || $urandom_range(9) == 0) begin
      if (sitd_tries != 0) begin
        // No time to send it again
        sitd_errors++;
        state[5'(8 + 32'(u))] = 1'b1;
        state[7] = 1'b0;
        state[3] = 1'b1;
        store_sitd(state, 1'b1);
      end
      refuse();
      return;
    end
    if (!complete) begin
      failed = ($urandom_range(15) == 0);
      flags.aborted = failed;
      if (is_in) begin
        sitd_starts++;
        state[1] = !failed;
      end else begin
        sitd_outs++;
        for (int unsigned i = 0; i < len; i++) begin
          usb_raddr = {r.slot, 10'(i)};
          @(negedge clk);
          a = sitd_payload_addr(i);
          check(usb_rdata == want[widx(a)][8*a[1:0]+:8], "a payload byte of an siTD");
        end
        if (!failed) begin
          state    = move_sitd(state, len);
          state[7] = (want[o + 5][2:0] != 3'd1);
          want[o + 5][2:0] = want[o + 5][2:0] - 3'd1;
          want[o + 5][4:3] = (tp == 2'd0 || tp == 2'd3) ? 2'd0 :
                             (want[o + 5][2:0] == 3'd1) ? 2'd3 : 2'd2;
        end
      end
      if (failed) begin
        state[7] = 1'b0;
        state[3] = 1'b1;
      end
      store_sitd(state, failed);
      answer(flags, pid, 0);
      return;
    end
    last = (want[o + 2][15:8] & ~(state[15:8] | 8'(1 << u))) == '0;
    state[5'(8 + 32'(u))] = 1'b1;
    unique case ($urandom_range(9))
      0: begin
        // The translator's error, or more bytes than there should be
        if (1'($urandom)) begin
          pid      = PidPreErr;
          state[6] = 1'b1;
        end else begin
          pid            = PidMData;
          flags.overflow = 1'b1;
          state[4]       = 1'b1;
          n              = len;
        end
        failed   = 1'b1;
        state[7] = 1'b0;
      end
      1, 2, 3: begin
        if (1'($urandom)) flags = 7'(1 << $urandom_range(5, 1));
        else pid = 1'($urandom) ? PidNak : PidStall;
        if (sitd_tries != 2) begin
          sitd_retries++;
          sitd_tries++;
          want_xact = 1'b1;
          answer(flags, pid, 0);
          return;
        end
        failed   = 1'b1;
        state[7] = 1'b0;
        state[3] = 1'b1;
      end
      4, 5: begin
        pid      = PidNyet;
        state[7] = !last;
        sitd_nyets += 32'(last);
      end
      default: begin
        pid = PidMData;
        n   = $urandom_range(len);
        if ($urandom_range(2) == 0) begin
          pid      = 1'($urandom) ? PidData0 : PidData1;
          state[7] = 1'b0;
          sitd_lasts++;
        end else begin
          sitd_parts++;
          if (last) begin
            failed   = 1'b1;
            state[7] = 1'b0;
            state[3] = 1'b1;
          end
        end
      end
    endcase
    for (int unsigned i = 0; i < n; i++) begin
      a         = sitd_payload_addr(i);
      usb_we    = 1'b1;
      usb_waddr = {r.slot, 10'(i)};
      usb_wdata = 8'($urandom);
      if (!flags.overflow) want[widx(a)][8*a[1:0]+:8] = usb_wdata;
      @(negedge clk);
    end
    usb_we = 1'b0;
    if (!flags.overflow) state = move_sitd(state, n);
    iso_received = !flags.overflow && n != 0;
    sitd_errors += 32'(failed);
    store_sitd(state, failed);
    answer(flags, pid, 11'(n));
  endtask

  function automatic logic [31:0] itd_payload_addr(logic [15:0] o, logic [31:0] t, int unsigned i);
    int unsigned pos;
    logic        unused_t;
    unused_t = ^t[31:15];
    pos      = 32'(t[11:0]) + i;
    return {want[o + 9 + 16'(t[14:12]) + 16'(pos / 4096)][31:12], 12'(pos)};
  endfunction

  // One transaction does not fit, or comes too late.
  task automatic refuse();
    xact_flags_t flags;
    flags               = '0;
    flags.not_attempted = 1'b1;
    not_attempted++;
    want_xact = 1'b0;
    if (want_retry) begin
      lost_retries++;
      lose(1'b0);
    end
    want_retry = 1'b0;
    answer(flags, '0, 0);
  endtask

  task automatic serve(xact_req_t r);
    logic [31:0] a;
    qtd_token_t  t;
    xact_flags_t flags;
    logic [3:0]  pid;
    int unsigned max_packet, expect_len, n, from;
    xact_split_t split;
    flags = '0;
    from  = is_sitd(place) ? sitd : place;
    if (!r.periodic) begin
      check(r.addr >= 7'd100, "an asynchronous transaction");
      asyncs++;
      if (want_walk) begin
        // One may have begun before the engine could look at the periodic schedule.
        asyncs_first++;
        check(!enable || asyncs_first < 2, "the periodic schedule goes first");
      end else if (enable && walking) begin
        check(walk_frindex != frindex || (next_visit() == MaxQhs + NumOthers && !want_xact),
              "the whole periodic schedule");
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
    check(!(want_retry && r.uframe != frindex[2:0] && since_uframe > 10),
          "nothing is sent again in the next microframe");
    check(want_xact && r.addr == 7'(from + 1), $sformatf("a transaction for device %0d", r.addr));
    if (!want_xact || r.addr != 7'(from + 1)) begin
      answer(flags, PidNak, 0);
      return;
    end
    if (place >= MaxQhs) begin
      if (is_sitd(place)) serve_sitd(r);
      else serve_itd(r);
      return;
    end
    t          = ov[6];
    max_packet = 32'(ov[1][26:16]);
    expect_len = (32'(t.total) < max_packet) ? 32'(t.total) : max_packet;
    n          = (t.pid == QtdPidIn) ? max_packet : expect_len;
    split      = '0;
    if (ov[1][13:12] != SpeedHigh) begin
      split = '{en:       1'b1,
                complete: t.split,
                hub_addr: ov[2][22:16],
                port:     ov[2][29:23],
                s:        ov[1][12],
                e:        1'b0,
                ep_type:  2'd3};
      if (t.split && t.pid == QtdPidIn) n -= 32'(ov[9][11:5]);
    end
    check(r.kind == ((t.pid == QtdPidIn) ? XactIn : XactOut) && r.endp == ov[1][11:8] &&
          r.data1 == t.data1 && 32'(r.len) == n && !r.iso && !r.low_on_full && r.split == split &&
          r.uframe == walk_frindex[2:0], "the request");
    if (r.uframe != frindex[2:0] || $urandom_range(9) == 0) begin
      refuse();
      return;
    end
    if (t.pid == QtdPidOut && !split.complete) begin
      for (int unsigned i = 0; i < expect_len; i++) begin
        usb_raddr = {r.slot, 10'(i)};
        @(negedge clk);
        a = payload_addr(i);
        check(usb_rdata == want[widx(a)][8*a[1:0]+:8], "a payload byte to send");
      end
    end
    transactions++;
    want_xact  = 1'b0;
    want_retry = 1'b0;
    if (split.en) begin
      if (split.complete) serve_complete(t, r.slot, expect_len, max_packet);
      else serve_start(t);
      return;
    end
    unique case ($urandom_range(8))
      0, 1: begin
        result(t, 0, 1'b0);
        answer(flags, PidNak, 0);
      end
      2, 3: begin
        flags      = 7'(1 << $urandom_range(5, 1));
        t.xact_err = 1'b1;
        t.halted   = (t.cerr == 2'd1);
        if (t.cerr != '0) t.cerr--;
        result(t, 0, t.halted);
        answer(flags, '0, 0);
      end
      4: begin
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
          receive(r.slot, 0, n, 1'b1);
        end
        progress(t, n, max_packet, ov[2][31]);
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
  int unsigned since_uframe = 0;
  initial begin
    forever begin
      @(negedge clk);
      since_uframe++;
      if (!async_enable) async_waits = 1'b0;
      check(active || async_active || idle, "no payload is on its way when both have ended");
      if (u_dut.u_walk.state_q == u_dut.u_walk.StSleep) begin
        sleeps++;
        check(root_tt, "no sleep while an asynchronous queue head has something to do");
        check(!u_dut.u_walk.due_q, "no sleep with periodic work");
        check(!async_waits, "no sleep before what didn't fit is tried again");
      end
      quiet = (idle && !req_valid && !xreq_valid && !serving && !refusing) ? quiet + 1 : 0;
    end
  end

  task automatic pulse_uframe();
    frindex++;
    uframe       = 1'b1;
    since_uframe = 0;
    asyncs_first = 0;
    want_walk    = enable;
    quiet        = 0;
    @(negedge clk);
    uframe = 1'b0;
  endtask

  task automatic new_uframe();
    int unsigned asyncs_before;
    asyncs_before = asyncs;
    // Mostly there is time for all of it.
    if ($urandom_range(3) != 0) begin
      for (int unsigned i = 0; i < 30000; i++) begin
        if (quiet > 100 || asyncs > asyncs_before + 3) break;
        @(negedge clk);
      end
      while (serving) @(negedge clk);
      check(!want_walk && !want_xact && (!walking || next_visit() == MaxQhs + NumOthers),
            $sformatf("microframe %0d: it ends after queue head %0d", frindex, place));
    end else begin
      repeat ($urandom_range(1000)) @(negedge clk);
      while (serving) @(negedge clk);
      overruns += 32'(want_walk || want_xact || (walking && next_visit() != MaxQhs + NumOthers));
    end
    pulse_uframe();
  endtask

  // Software asks a queue head to stop, so that it can change the masks (EHCI 1.0 section
  // 4.12.2.5).
  task automatic test_inactivate();
    logic [31:0] a;
    while (want_walk || u_dut.u_walk.per_q) @(negedge clk);
    a = qh_addr($urandom_range(num_qhs - 1)) + 32'd4;
    want[widx(a)][7]      = 1'b1;
    u_mem.mem[widx(a)][7] = 1'b1;
  endtask

  // Software arms an iTD or siTD again, in the time after the walk.
  task automatic test_rearm();
    int unsigned e;
    logic [2:0]  u;
    e = MaxQhs + $urandom_range(NumOthers - 1);
    if (!is_itd(e) && !is_sitd(e)) return;
    while (want_walk || u_dut.u_walk.per_q) @(negedge clk);
    if (is_sitd(e)) begin
      if (want[widx(other_addr(e - MaxQhs)) + 3][7]) return;
      build_sitd_state(e, 1'b1);
      for (int unsigned i = 3; i < 6; i++) begin
        u_mem.mem[widx(other_addr(e - MaxQhs)) + 16'(i)] =
          want[widx(other_addr(e - MaxQhs)) + 16'(i)];
      end
      return;
    end
    u = 3'($urandom);
    if (want[widx(other_addr(e - MaxQhs)) + 1 + 16'(u)][31]) return;
    build_itd_xact(e, u, 1'b1);
    u_mem.mem[widx(other_addr(e - MaxQhs)) + 1 + 16'(u)] =
      want[widx(other_addr(e - MaxQhs)) + 1 + 16'(u)];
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
    while (serving || !idle) @(negedge clk);
    // The engine may just have given up what it had to send again.
    if (want_retry && !u_mem.mem[widx(qh_addr(place)) + 6][1]) lose(1'b0);
    walking    = 1'b0;
    want_walk  = 1'b0;
    want_xact  = 1'b0;
    want_retry = 1'b0;
  endtask

  // An element outside the tree that points to itself must not hold up the next microframes.
  task automatic test_endless();
    logic [15:0] o;
    int unsigned waited;
    do build(); while (num_qhs < 2 || in_tree[MaxQhs]);
    o = widx(other_addr(0));
    want[o] = element(MaxQhs);
    for (int unsigned u = 0; u < 8; u++) build_itd_xact(MaxQhs, 3'(u), 1'b0);
    for (int unsigned i = 0; i < 9; i++) u_mem.mem[o + 16'(i)] = want[o + 16'(i)];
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
    frindex--;
    enable = 1'b1;
    pulse_uframe();
    repeat (3000) @(negedge clk);
    check(!xreq_valid && !serving, "nothing to do there");
    pulse_uframe();
    waited = 0;
    while (!(quiet > 300) && waited < 100_000) begin
      @(negedge clk);
      waited++;
    end
    check(!want_walk && next_visit() == MaxQhs + NumOthers, "the microframe after an endless list");
    stop();
    repeat (300) @(negedge clk);
    compare("an endless list");
  endtask

  // Such lists in every frame, and the asynchronous schedule can still end.
  task automatic test_endless_all();
    logic [15:0] o;
    build();
    o = widx(other_addr(0));
    want[o] = element(MaxQhs);
    for (int unsigned u = 0; u < 8; u++) build_itd_xact(MaxQhs, 3'(u), 1'b0);
    for (int unsigned i = 0; i < 9; i++) u_mem.mem[o + 16'(i)] = want[o + 16'(i)];
    for (int unsigned f = 0; f < 1024; f++) begin
      want[f]      = element(MaxQhs);
      u_mem.mem[f] = want[f];
    end
    addr_set     = 1'b1;
    async_enable = 1'b1;
    @(negedge clk);
    addr_set = 1'b0;
    repeat (1000) @(negedge clk);
    check(async_active, "the asynchronous schedule is on");
    enable = 1'b1;
    for (int unsigned i = 0; i < 4; i++) begin
      pulse_uframe();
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
        if (i % 4 == 0 && $urandom_range(10) == 0) test_inactivate();
        if (1'($urandom)) repeat (4) test_rearm();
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
    check(mem_errors == 0, "no rule of TL-UL broken");
    $display("%0d transactions, %0d not attempted, %0d of the asynchronous schedule", transactions,
             not_attempted, asyncs);
    $display("%0d start-splits, %0d parts, %0d last NYETs, %0d retries and %0d lost, %0d babbles",
             start_splits, parts, last_nyets, retries, lost_retries, split_babbles);
    $display("%0d INs and %0d OUTs missed, %0d inactivated, %0d packets again", missed_ins,
             missed_outs, inactivated, repeats);
    check(start_splits > 500 && parts > 20 && last_nyets > 2 && retries > 50 && lost_retries > 2 &&
          split_babbles > 2 && missed_ins > 30 && missed_outs > 50 && inactivated > 2 &&
          repeats > 2, "enough splits of each kind");
    $display("%0d complete-splits in the list of the frame before, %0d other visits there",
             recovered, not_there);
    $display("%0d last parts, %0d cycles asleep", last_parts, sleeps);
    check(sleeps > 1000, "enough sleep");
    check(recovered > 10 && not_there > 50, "enough FSTNs");
    $display("%0d INs and %0d OUTs of iTDs, %0d errors with %0d babbles, %0d page crossings",
             iso_ins, iso_outs, iso_errors, iso_babbles, iso_crossings);
    check(iso_ins > 500 && iso_outs > 500 && iso_errors > 100 && iso_babbles > 20 &&
          iso_crossings > 100, "enough of the iTDs");
    $display("siTDs: %0d OUT and %0d IN start-splits, %0d parts, %0d last parts, %0d last NYETs",
             sitd_outs, sitd_starts, sitd_parts, sitd_lasts, sitd_nyets);
    $display("%0d retries, %0d errors, %0d missed, %0d crossings, %0d by a back pointer",
             sitd_retries, sitd_errors, sitds_missed, sitd_crossings, sitds_before);
    $display("%0d read again, %0d of them with a start-split", sitds_again, sitd_both);
    check(sitd_outs > 300 && sitd_starts > 300 && sitd_parts > 100 && sitd_lasts > 50 &&
          sitd_nyets > 10 && sitd_retries > 50 && sitd_errors > 50 && sitds_missed > 20 &&
          sitd_crossings > 20 && sitds_before > 20 && sitds_again > 100 && sitd_both > 10,
          "enough of the siTDs");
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
