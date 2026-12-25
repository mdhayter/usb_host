// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Unit test of the asynchronous schedule (run.sh): usb_ehci_sched with the real packet buffer and
// TL-UL back-end, random lists of queue heads and qTDs in memory, and in place of the USB side a
// model of the devices. That model gives random answers, and follows EHCI's rules in its own copy
// of the memory: it checks each request against it, and in the end the memory must be the same.
// Prints PASS or FAIL.

module usb_ehci_async_tb;
  import usb_ehci_pkg::*;

  localparam int unsigned Words = 65536;  // 64 pages
  localparam logic [31:0] Base = 32'h1000_0000;
  localparam int unsigned SleepCycles = 300;
  localparam int unsigned MaxQhs = 6;
  localparam int unsigned MaxQtds = 6;    // for each queue head

  logic        clk;
  logic        rst_n = 1'b0;
  int unsigned errors = 0;

  initial begin
    clk = 1'b0;
    forever #5 clk = !clk;
  end

  logic         enable = 1'b0;
  logic         uframe = 1'b0;
  logic         root_tt = 1'b0;
  logic         root_hub0 = 1'b0;
  logic         tt_result = 1'b0;
  logic         active, reclamation, async_advance, addr_we, usbint, usberrint;
  logic         doorbell;
  logic [31:5]  addr_q, addr;
  logic         slot_valid, slot_take, slot_free, buf_we;
  logic [2:0]   slot, slot_free_idx;
  logic [10:0]  buf_addr;
  logic [31:0]  buf_wdata, buf_rdata;
  logic         xreq_valid, xrsp_ready;
  logic         xreq_ready = 1'b0;
  logic         xrsp_valid = 1'b0;
  xact_req_t    xreq;
  xact_rsp_t    xrsp = '0;
  logic         dma_stop = 1'b0;
  logic         req_valid, req_ready, wvalid, wready, rsp_valid, idle, err, intg_err;
  dma_req_t     req;
  logic [31:0]  wdata, err_addr;
  logic [3:0]   wstrb;
  dma_rsp_t     rsp;

  // As USBCMD.RS and ASYNCLISTADDR do
  logic        stopped;
  logic        addr_set = 1'b0;
  logic        ring = 1'b0;
  logic [31:5] addr_first = '0;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      addr_q  <= '0;
      stopped <= 1'b0;
      doorbell <= 1'b0;
    end else begin
      stopped <= enable && (stopped || err);
      doorbell <= ring || (doorbell && !async_advance);
      if (addr_set) addr_q <= addr_first;
      else if (addr_we) addr_q <= addr;
    end
  end

  usb_ehci_sched #(
    .AsyncSleepCycles(SleepCycles)
  ) u_dut (
    .clk_i          (clk),
    .rst_ni         (rst_n),
    .periodic_enable_i(1'b0),
    .periodic_active_o(),
    .list_base_i    ('0),
    .frindex_i      ('0),
    .async_enable_i (enable && !stopped),
    .async_active_o (active),
    .reclamation_o  (reclamation),
    .doorbell_i     (doorbell),
    .async_advance_o(async_advance),
    .uframe_i       (uframe),
    .root_tt_i      (root_tt),
    .root_hub0_i    (root_hub0),
    .tt_result_i    (tt_result),
    .async_addr_i   (addr_q),
    .async_addr_we_o(addr_we),
    .async_addr_o   (addr),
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
    .dma_stop_i     (dma_stop),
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
  logic        err_en = 1'b0;
  logic [31:2] fail_addr = '0;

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
    .err_en_i     (err_en),
    .err_addr_i   (fail_addr),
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
  assign unused_bits = ^{idle, err_addr, intg_err, reads, writes, most};

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      if (errors < 20) $display("ERROR at %0t: %s", $time, what);
    end
  endtask

  ///////////////////////
  // Memory, and lists //
  ///////////////////////

  // What the memory should have. The model of the devices works on this.
  logic [31:0] want [Words];

  function automatic logic [15:0] widx(logic [31:0] a);
    return 16'((a - Base) >> 2);
  endfunction

  // Page 0 has the queue heads, 64 bytes each, page 1 the qTDs. The others are for payload.
  function automatic logic [31:0] qh_addr(int unsigned q);
    return Base + 32'(q * 64);
  endfunction
  function automatic logic [31:0] qtd_addr(int unsigned q, int unsigned i);
    return Base + 32'h1000 + 32'((q * MaxQtds + i) * 32);
  endfunction

  // An active qTD that no queue has
  localparam logic [31:0] Decoy = Base + 32'h1f00;

  int unsigned num_qhs;
  logic        high [MaxQhs];             // or else through a hub, with split transactions
  logic        served [MaxQhs];           // its speed is one that there is
  logic        linked [MaxQhs];
  int unsigned bytes [MaxQhs * MaxQtds];  // of each qTD's data

  task automatic build_qtd(int unsigned q, int unsigned i, int unsigned count, qtd_pid_e pid,
                           int unsigned max_packet, ref int unsigned next_page);
    logic [31:0] a;
    qtd_token_t  t;
    int unsigned offset, total;
    a      = qtd_addr(q, i);
    offset = $urandom_range(4095);
    unique case ($urandom_range(4))
      0:       total = 0;
      1:       total = $urandom_range(max_packet);
      2:       total = max_packet * $urandom_range(4, 1);
      3:       total = $urandom_range(6000);
      default: total = $urandom_range(300);
    endcase
    if (pid == QtdPidSetup) total = 8;
    t        = '0;
    t.data1  = 1'($urandom);
    t.total  = 15'(total);
    t.ioc    = 1'($urandom);
    t.cerr   = 2'($urandom);
    t.pid    = pid;
    t.active = (i < count);
    t.ping   = 1'($urandom);  // which must not count
    // The last one is not active. Or the pointer to it says that there is none, and is wrong.
    want[widx(a)] = qtd_addr(q, i + 1);
    if (i + 1 == count && 1'($urandom)) want[widx(a)] = Decoy | 32'h1;
    // After a short packet it may go on at the last one.
    want[widx(a) + 1] = ($urandom_range(2) == 0) ? qtd_addr(q, count) : (Decoy | 32'h1);
    want[widx(a) + 2] = t;
    bytes[q * MaxQtds + i] = total;
    for (int unsigned b = 0; b < 5; b++) begin
      want[widx(a) + 3 + 16'(b)] = Base + 32'(4096 * (2 + (next_page * 7) % 62)) +
          (b == 0 ? 32'(offset) : 32'($urandom_range(4095)));
      if (i < count && 4096 * b < offset + total) next_page++;
    end
  endtask

  // A ring of queue heads with their qTDs. Each device is an endpoint of address q + 1.
  task automatic build();
    int unsigned count, max_packet, next_page;
    logic [31:0] a, ep;
    logic        dtc;
    qtd_pid_e    pid;
    next_page = 0;
    num_qhs   = $urandom_range(MaxQhs, 1);
    root_tt   = ($urandom_range(4) == 0);
    root_hub0 = 1'($urandom);
    foreach (last_in[i]) last_in[i].len = 0;
    for (int unsigned i = 0; i < 2048; i++) want[i] = $urandom;
    want[widx(Decoy)]     = Decoy;
    want[widx(Decoy) + 1] = Decoy;
    want[widx(Decoy) + 2] = 32'h0008_0c80;
    for (int unsigned q = 0; q < num_qhs; q++) begin
      a          = qh_addr(q);
      count      = $urandom_range(MaxQtds - 1);
      dtc        = 1'($urandom);
      high[q]    = !root_tt && ($urandom_range(2) != 0);
      served[q]  = ($urandom_range(15) != 0);
      pid        = qtd_pid_e'($urandom_range(2));
      max_packet = $urandom_range(3) == 0 ? $urandom_range(1024, 8) : 512;
      if ($urandom_range(15) == 0) max_packet = 2047;  // of which 1024 count
      ep         = '0;
      ep[6:0]    = 7'(q + 1);
      ep[11:8]   = 4'(q + 3);
      ep[13:12]  = !served[q] ? 2'd3 : high[q] ? SpeedHigh : 2'($urandom_range(1));
      ep[14]     = dtc;
      ep[15]     = (q == 0);
      ep[26:16]  = 11'(max_packet);
      ep[27]     = 1'($urandom);           // C
      ep[31:28]  = 4'($urandom_range(3));  // RL
      linked[q]  = 1'b1;
      want[widx(a)]     = qh_addr((q + 1) % num_qhs) | 32'h2;
      want[widx(a) + 1] = ep;
      // The hub's port and address
      want[widx(a) + 2] = {2'd1, 7'($urandom), 7'($urandom_range(3) == 0 ? $urandom : 0), 16'h0};
      want[widx(a) + 3] = '0;
      want[widx(a) + 4] = qtd_addr(q, 0);
      want[widx(a) + 5] = 32'h1;
      // A halted one has work left, which must stay.
      want[widx(a) + 6] = {1'($urandom), ($urandom_range(7) == 0) ? 31'h40 : 31'h0} |
                          32'($urandom_range(1));
      for (int unsigned i = 0; i <= count; i++) begin
        if (dtc) pid = qtd_pid_e'($urandom_range(2));
        build_qtd(q, i, count, pid, max_packet, next_page);
      end
      check(next_page < 62, "enough pages");
    end
    for (int unsigned i = 0; i < Words; i++) u_mem.mem[i] = want[i];
  endtask

  /////////////
  // Devices //
  /////////////

  // The qTD that queue head q goes on with when its overlay is not active, 0 for none
  function automatic logic [31:0] next_qtd(int unsigned q);
    logic [15:0] o;
    logic [31:0] ptr;
    o   = widx(qh_addr(q));
    ptr = want[o + 4];
    if (want[o + 6][30:16] != '0 && !want[o + 5][0]) ptr = want[o + 5];
    if (ptr[0]) return '0;
    ptr[4:0] = '0;
    return want[widx(ptr) + 2][7] ? ptr : '0;
  endfunction

  function automatic logic has_work(int unsigned q);
    logic [15:0] o;
    o = widx(qh_addr(q));
    if (!linked[q] || !served[q]) return 1'b0;
    return want[o + 6][7] || (!want[o + 6][6] && next_qtd(q) != '0);
  endfunction

  // Loads that qTD. The NAK counter starts from RL.
  task automatic load_qtd(int unsigned q);
    logic [15:0] o, d;
    logic [31:0] ptr;
    logic        data1, ping;
    o     = widx(qh_addr(q));
    ptr   = next_qtd(q);
    d     = widx(ptr);
    data1 = want[o + 6][31];
    ping  = want[o + 6][0];
    want[o + 3]      = ptr;
    want[o + 4]      = want[d];
    want[o + 5]      = want[d + 1];
    want[o + 5][4:1] = want[o + 1][31:28];
    want[o + 6]      = want[d + 2];
    if (high[q]) want[o + 6][0] = ping;
    if (!want[o + 1][14]) want[o + 6][31] = data1;
    want[o + 7] = want[d + 3];
    for (int unsigned b = 1; b < 5; b++) begin
      want[o + 7 + 16'(b)] = want[d + 3 + 16'(b)] & 32'hffff_f000;
    end
  endtask

  // The address of the payload's byte i, from the overlay
  function automatic logic [31:0] payload_addr(int unsigned q, int unsigned i);
    logic [15:0] o;
    int unsigned pos;
    o   = widx(qh_addr(q));
    pos = 32'(want[o + 7][11:0]) + i;
    return {want[o + 7 + 16'(want[o + 6][14:12]) + 16'(pos / 4096)][31:12], 12'(pos)};
  endfunction

  // Interrupts that there were, and that there should be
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

  // The counter goes to memory with the rest of the overlay.
  function automatic void write_nak(int unsigned q);
    want[widx(qh_addr(q)) + 5][4:1] = nak_cnt;
  endfunction

  // Something that halts the queue, or an error that counts
  task automatic fail(int unsigned q, logic is_stall, logic is_babble);
    logic [15:0] o;
    qtd_token_t  t;
    o = widx(qh_addr(q));
    t = want[o + 6];
    if (is_stall || is_babble) begin
      t.halted = 1'b1;
      t.babble = is_babble;
      if (!high[q]) t.split = 1'b0;
    end else begin
      t.xact_err = 1'b1;
      if (t.cerr == 2'd1) t.halted = 1'b1;
      if (t.cerr != '0) t.cerr--;
      if (t.pid == QtdPidOut && high[q]) t.ping = 1'b1;
      if (t.halted && !high[q]) t.split = 1'b0;
    end
    write_nak(q);
    if (t.halted) begin
      t.active                    = 1'b0;
      want[widx(want[o + 3]) + 2] = t;
      want_usberrints++;
      halts++;
      if (t.ioc) want_usbints++;
    end
    want[o + 6] = t;
  endtask

  // Where the last payload received went, for each queue head
  typedef struct {
    logic [31:0] addr;
    int unsigned len;
    int unsigned left;  // in its page
    logic [31:0] next;  // the start of the next page
  } last_in_t;
  last_in_t last_in [MaxQhs];

  task automatic check_stored(logic [2:0] q, string what);
    logic [31:0] a;
    begin
      for (int unsigned i = 0; i < last_in[q].len; i++) begin
        a = (i < last_in[q].left) ? last_in[q].addr + 32'(i) :
                                    last_in[q].next + 32'(i - last_in[q].left);
        if (u_mem.mem[widx(a)][8*a[1:0]+:8] != want[widx(a)][8*a[1:0]+:8]) begin
          check(1'b0, $sformatf("%s: byte %0d of %0d is not in memory", what, i, last_in[q].len));
          break;
        end
      end
    end
  endtask

  // A qTD is written back only after its data.
  always @(negedge clk) begin
    if (req_valid && req_ready && req.we && req.addr[31:12] == Base[31:12] + 20'd1) begin
      check_stored(3'(32'(req.addr[11:5]) / MaxQtds), "a qTD complete");
    end
  end

  // The transfer goes on by n bytes.
  task automatic progress(int unsigned q, int unsigned n, logic short_packet);
    logic [15:0] o;
    qtd_token_t  t;
    int unsigned pos;
    o        = widx(qh_addr(q));
    t        = want[o + 6];
    pos      = 32'(want[o + 7][11:0]) + n;
    t.data1  = !t.data1;
    t.total  = t.total - 15'(n);
    t.c_page = t.c_page + 3'(pos / 4096);
    if (t.cerr != '0) t.cerr = 2'd3;
    if (want[o + 1][31:28] != '0) nak_cnt = want[o + 1][31:28];
    write_nak(q);
    want[o + 7][11:0] = 12'(pos);
    if (t.total == '0 || short_packet) begin
      t.active                  = 1'b0;
      want[widx(want[o + 3]) + 2] = t;
      completed++;
      if (t.ioc || t.total != '0) want_usbints++;
    end
    want[o + 6] = t;
  endtask

  // The walk, as the model follows it from the reads of queue heads
  logic        model_reclamation = 1'b0;
  // The NAK counters: 0 for wait for the head, 1 for load again, 2 for wait for a start event
  int unsigned model_nak = 0;
  logic        model_sleeps = 1'b0;
  // The root port's translator had nothing in this pass, and has no result since it began.
  logic        model_blocked = 1'b0;
  logic        model_result = 1'b0;
  logic        still_blocked = 1'b0;  // if this answer is nothing too
  int unsigned pauses = 0;
  int unsigned wake_left = 0;        // cycles until it must read a queue head, 0 for any number
  logic        want_xact = 1'b0;     // the last one read must have a transaction
  logic [3:0]  nak_cnt = '0;         // its NAK counter in the engine
  int unsigned fetched_q = 0;
  logic [31:0] next_link = '0;       // which must be read next
  logic [31:0] old_link = '0;        // or this one, if software has just changed the pointer
  int unsigned sleep_cycles = 0;     // with the DMA idle
  int unsigned sleep_busy = 0;       // without: the head is still read, or a payload stored
  int unsigned sleeps = 0;
  int unsigned head_reads = 0;
  int unsigned pings = 0;
  logic        paused = 1'b0;        // the time of a sleep is not to be checked

  task automatic start_event();
    model_reclamation = 1'b1;
    if (model_nak == 2 || model_sleeps) model_nak = 0;
    model_sleeps = 1'b0;
  endtask

  task automatic pulse_uframe();
    uframe = 1'b1;
    start_event();
    @(negedge clk);
    uframe = 1'b0;
  endtask

  task automatic pulse_result();
    tt_result    = 1'b1;
    model_result = 1'b1;
    if (model_sleeps) begin
      start_event();
      wake_left = 100;
    end
    @(negedge clk);
    tt_result = 1'b0;
  endtask

  task automatic fetched(logic [31:0] a);
    int unsigned q;
    logic        pause;
    logic [15:0] o;
    logic [3:0]  rl;
    q = (a - Base) / 64;
    o = widx(a);
    check(q < num_qhs && linked[q] && (a == next_link || a == old_link), "the next queue head");
    check(!want_xact, "a transaction for the one before");
    if (model_sleeps) begin
      check(sleep_cycles + sleep_busy + 20 >= SleepCycles &&
            (paused || sleep_cycles < SleepCycles + 20),
            $sformatf("it slept for %0d cycles", sleep_cycles));
      start_event();
    end
    paused    = 1'b0;
    fetched_q = q;
    want_xact = 1'b0;
    next_link = {want[o][31:5], 5'd0};
    old_link  = next_link;
    if (q == 0) begin
      head_reads++;
      pause         = root_tt && model_blocked && !model_result;
      model_blocked = !pause && model_reclamation;
      model_result  = 1'b0;
      if (!model_reclamation || pause) begin
        pauses      += 32'(model_reclamation);
        model_sleeps = 1'b1;
        sleep_cycles = 0;
        sleep_busy   = 0;
        next_link    = a;
        old_link     = a;
        sleeps++;
        return;
      end
      model_reclamation = 1'b0;
      if (model_nak < 2) model_nak++;
    end
    if (!has_work(q)) return;
    rl      = want[o + 1][31:28];
    nak_cnt = (model_nak == 1 && rl != '0) ? rl : want[o + 5][4:1];
    if (!want[o + 6][7]) begin
      load_qtd(q);
      nak_cnt = rl;
    end
    want_xact = (rl == '0 || nak_cnt != '0);
  endtask

  // The last cycle's burst, if it reads a queue head
  logic        qh_read;
  logic [31:0] qh_read_addr;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      qh_read      <= 1'b0;
      qh_read_addr <= '0;
    end else begin
      qh_read      <= req_valid && req_ready && !req.we && req.addr[31:12] == Base[31:12];
      qh_read_addr <= {req.addr, 2'b00};
    end
  end

  // Follows the reads, and ends some sleeps with a microframe.
  int unsigned quiet_cycles = 0;
  initial begin
    forever begin
      @(negedge clk);
      quiet_cycles = (idle && !req_valid) ? quiet_cycles + 1 : 0;
      // Not at its very end, where the engine is a little ahead of what shows here
      if (model_sleeps && quiet_cycles > 5 && sleep_cycles + 20 < SleepCycles && !paused &&
          enable) begin
        check(reclamation == model_reclamation, "RECLAMATION in a sleep");
        if ($urandom_range(3000) == 0) pulse_uframe();
        else if ($urandom_range(3000) == 0) pulse_result();
      end
      if (model_sleeps && quiet_cycles != 0) sleep_cycles++;
      if (model_sleeps && quiet_cycles == 0) sleep_busy++;
      if (dma_stop) paused = 1'b1;
      if (qh_read || dma_stop || !enable) wake_left = 0;
      if (wake_left != 0) begin
        wake_left--;
        check(wake_left != 0, "a result ends the sleep");
      end
      check(active || idle, "no payload is on its way when the schedule has ended");
      if (qh_read) fetched(qh_read_addr);
    end
  end

  logic        fail_accesses = 1'b0;  // the test makes accesses to memory fail
  int unsigned completed = 0;
  int unsigned halts = 0;
  int unsigned starts = 0;
  int unsigned transactions = 0;

  task automatic answer(xact_flags_t flags, logic [3:0] pid, logic [10:0] len);
    repeat ($urandom_range(20)) @(negedge clk);
    xrsp.flags = flags;
    xrsp.pid   = pid;
    xrsp.len   = len;
    xrsp_valid = 1'b1;
    while (!xrsp_ready) @(negedge clk);
    @(negedge clk);
    xrsp_valid = 1'b0;
    xrsp       = '1;
  endtask

  logic        only_good = 1'b0;      // the devices take and send everything,
  logic        stall_next = 1'b0;     // except for this

  // How often each token has had each identifier as its answer, among the failures
  int unsigned answers [4][16];

  task automatic serve_nak(int unsigned q);
    logic [15:0] o;
    o = widx(qh_addr(q));
    if (want[o + 1][31:28] != '0) nak_cnt--;
    write_nak(q);
    if (want[o + 6][9:8] == QtdPidOut) want[o + 6][0] = 1'b1;
  endtask

  // All the ways not to succeed
  task automatic serve_error(int unsigned q, qtd_token_t t, int unsigned expect_len,
                             int unsigned max_packet);
    xact_flags_t flags;
    logic        is_in;
    logic [3:0]  pid;
    logic [10:0] len;
    logic        unused_t;
    unused_t = ^t;
    is_in    = (t.pid == QtdPidIn);
    flags    = '0;
    pid      = t.data1 ? PidData1 : PidData0;
    len      = is_in ? 11'(expect_len) : '0;
    unique case ($urandom_range(8))
      0: begin
        pid = PidStall;
        fail(q, 1'b1, 1'b0);
      end
      // One bit, and any answer with it
      1, 2, 3: begin
        flags = 7'(1 << $urandom_range(5, 1));
        if (!is_in) pid = PidAck;
        fail(q, 1'b0, 1'b0);
      end
      // An answer that doesn't belong here
      4, 7, 8: begin
        if (is_in) pid = 1'($urandom) ? PidAck : PidNyet;
        else if (t.pid == QtdPidSetup && $urandom_range(4) != 0) begin
          pid = 1'($urandom) ? PidNak : PidNyet;
        end else if (1'($urandom)) pid = ((t.pid == QtdPidOut) && t.ping) ? PidNyet : PidMData;
        fail(q, 1'b0, 1'b0);
      end
      5: begin
        if (is_in) begin
          // More than the packet size, with whatever other flags, or more than is left
          if (expect_len == max_packet || 1'($urandom)) begin
            flags.overflow = 1'b1;
            flags.crc_err  = 1'($urandom);
            len            = 11'(max_packet);
          end else begin
            len = 11'(expect_len + 1);
          end
          fail(q, 1'b0, 1'b1);
        end else begin
          flags.timeout = 1'b1;
          pid           = '0;
          fail(q, 1'b0, 1'b0);
        end
      end
      default: begin
        if (t.pid == QtdPidSetup) begin
          pid = 1'($urandom) ? PidNak : PidNyet;
          fail(q, 1'b0, 1'b0);
        end else begin
          pid = PidNak;
          serve_nak(q);
        end
      end
    endcase
    answer(flags, pid, len);
    answers[t.pid][pid]++;
  endtask

  // The payload that the engine sends
  task automatic check_payload(int unsigned q, logic [2:0] from_slot, int unsigned len);
    logic [31:0] a;
    for (int unsigned i = 0; i < len; i++) begin
      usb_raddr = {from_slot, 10'(i)};
      @(negedge clk);
      a = payload_addr(q, i);
      if (usb_rdata != want[widx(a)][8*a[1:0]+:8]) begin
        check(1'b0, $sformatf("payload byte %0d", i));
      end
    end
  endtask

  // The translator's answers. Each of the lists is for one of the two splits.
  int unsigned start_splits = 0;
  int unsigned complete_splits = 0;
  int unsigned split_errors = 0;
  int unsigned repeats = 0;
  logic        want_repeat = 1'b0;  // the engine must send the last complete-split again
  int unsigned stops_in_repeat = 0;

  task automatic serve_start(int unsigned q, qtd_token_t t, logic [2:0] from_slot,
                             int unsigned expect_len);
    logic [15:0] o;
    xact_flags_t flags;
    logic [3:0]  pid;
    logic        unused_t;
    unused_t = ^t;
    o        = widx(qh_addr(q));
    flags    = '0;
    start_splits++;
    if (t.pid != QtdPidIn) check_payload(q, from_slot, expect_len);
    unique case ($urandom_range(7))
      0: begin
        pid           = PidNak;
        model_blocked = still_blocked;
        if (want[o + 1][31:28] != '0) nak_cnt--;
        write_nak(q);
      end
      1: begin
        unique case ($urandom_range(5))
          0:       pid = PidNyet;
          1:       pid = PidStall;
          2:       pid = PidData0;
          3:       pid = PidPreErr;
          default: begin
            pid   = PidAck;
            flags = 7'(1 << $urandom_range(5, 1));
          end
        endcase
        split_errors++;
        fail(q, 1'b0, 1'b0);
      end
      default: begin
        pid            = PidAck;
        want[o + 6][1] = 1'b1;
        if (t.cerr != '0 && t.pid != QtdPidSetup) want[o + 6][11:10] = 2'd3;
        write_nak(q);
      end
    endcase
    answer(flags, pid, 0);
  endtask

  // All but a good result
  task automatic serve_complete(int unsigned q, qtd_token_t t, logic [10:0] expect_len,
                                logic [10:0] max_packet);
    logic [15:0] o;
    xact_flags_t flags;
    logic [3:0]  pid;
    logic [10:0] len;
    logic        again, unused_t;
    unused_t = ^t;
    o        = widx(qh_addr(q));
    flags    = '0;
    len      = '0;
    again    = 1'b0;
    complete_splits++;
    unique case ($urandom_range(9))
      // The device's NAK, which a SETUP must not have
      0: begin
        pid = PidNak;
        if (t.pid == QtdPidSetup) fail(q, 1'b0, 1'b0);
        else write_nak(q);
        want[o + 6][1] = 1'b0;
        if (want[o + 6][6]) want[widx(want[o + 3]) + 2] = want[o + 6];
      end
      1: begin
        pid = PidStall;
        fail(q, 1'b1, 1'b0);
      end
      2, 3, 4: begin
        unique case ($urandom_range(3))
          0:       pid = PidPreErr;
          1:       pid = (t.pid == QtdPidIn) ? PidAck : PidData1;
          default: begin
            pid   = (t.pid == QtdPidIn) ? (t.data1 ? PidData1 : PidData0) : PidAck;
            len   = expect_len;
            flags = 7'(1 << $urandom_range(5, 1));
          end
        endcase
        split_errors++;
        fail(q, 1'b0, 1'b0);
        // Without a limit on errors the next queue head comes first.
        again = !want[o + 6][6] && t.cerr != '0;
      end
      5: begin
        if (t.pid == QtdPidIn) begin
          pid            = PidData0;
          len            = max_packet;
          flags.overflow = 1'b1;
          fail(q, 1'b0, 1'b1);
        end else begin
          pid = PidStall;
          fail(q, 1'b1, 1'b0);
        end
      end
      default: begin
        pid           = PidNyet;
        model_blocked = still_blocked;
        if (t.cerr != '0 && t.pid != QtdPidSetup) want[o + 6][11:10] = 2'd3;
        if (want[o + 1][31:28] != '0) nak_cnt--;
        write_nak(q);
      end
    endcase
    if (again) begin
      // The next transaction is the same one.
      repeats++;
      want_xact   = 1'b1;
      want_repeat = 1'b1;
    end
    answer(flags, pid, len);
  endtask

  task automatic serve(xact_req_t r);
    int unsigned q, max_packet, expect_len, n;
    logic [31:0] a;
    logic [15:0] o;
    qtd_token_t  t;
    xact_flags_t flags;
    logic        ping, nyet, unused_t;
    xact_split_t split;
    xact_kind_e  kind;
    int unsigned starts_seen;
    starts_seen = starts;
    q = 32'(r.addr) - 1;
    check(q < num_qhs && r.endp == 4'(q + 3), "address and endpoint");
    check(q == fetched_q && want_xact, "a transaction for the queue head just read");
    want_xact   = 1'b0;
    want_repeat = 1'b0;
    o           = widx(qh_addr(q));
    t           = want[o + 6];
    unused_t    = ^t;
    max_packet  = 32'(want[o + 1][26:16]);
    if (max_packet > 1024) max_packet = 1024;
    expect_len = 32'(t.total) < max_packet ? 32'(t.total) : max_packet;
    ping       = (t.pid == QtdPidOut) && t.ping && high[q];
    split      = '0;
    if (!high[q]) begin
      split = '{en:       1'b1,
                complete: t.split,
                hub_addr: want[o + 2][22:16],
                port:     want[o + 2][29:23],
                s:        want[o + 1][12],
                e:        1'b0,
                ep_type:  want[o + 1][27] ? 2'd0 : 2'd2};
    end
    unique case (t.pid)
      QtdPidOut: kind = ping ? XactPing : XactOut;
      QtdPidIn:  kind = XactIn;
      default:   kind = XactSetup;
    endcase
    check(r.kind == kind && r.data1 == t.data1 &&
          32'(r.len) == (t.pid == QtdPidIn ? max_packet : expect_len) &&
          !r.iso && !r.low_on_full && !r.periodic && r.split == split, "the request");
    flags = '0;
    // Now and then it doesn't fit into the microframe, and the same request must come in the next.
    if (!only_good && $urandom_range(9) == 0) begin
      flags.not_attempted = 1'b1;
      answer(flags, '0, 0);
      repeat ($urandom_range(100)) begin
        @(negedge clk);
        check(!xreq_valid || starts != starts_seen, "it waits for the next microframe");
      end
      if (starts == starts_seen) want_xact = 1'b1;
      pulse_uframe();
      while (!xreq_valid) @(negedge clk);
      check(xreq == r || starts != starts_seen, "the same request again");
      return;
    end
    transactions++;
    if ($urandom_range(3) == 0) pulse_uframe();
    if ($urandom_range(7) == 0) pulse_result();
    model_reclamation = 1'b1;
    still_blocked     = model_blocked && (!root_hub0 || want[o + 2][22:16] == '0);
    model_blocked     = 1'b0;
    if (stall_next) begin
      stall_next = 1'b0;
      fail(q, 1'b1, 1'b0);
      answer(flags, PidStall, 0);
      return;
    end
    if (root_tt && $urandom_range(3) != 0) begin
      // The translator has no buffer, or no result.
      model_blocked = still_blocked;
      if (want[o + 1][31:28] != '0) nak_cnt--;
      if (t.split && t.cerr != '0 && t.pid != QtdPidSetup) want[o + 6][11:10] = 2'd3;
      write_nak(q);
      answer(flags, t.split ? PidNyet : PidNak, 0);
      return;
    end
    if (!high[q]) begin
      if (!t.split) begin
        serve_start(q, t, r.slot, expect_len);
        return;
      end
      if ($urandom_range(1) == 0) begin
        serve_complete(q, t, 11'(expect_len), 11'(max_packet));
        return;
      end
      // It has the result, and the transfer goes on like one at high speed.
      want[o + 6][1] = 1'b0;
      if (t.pid != QtdPidIn) begin
        progress(q, expect_len, 1'b0);
        answer(flags, PidAck, 0);
        return;
      end
    end else if (!only_good && $urandom_range(4) == 0 && t.pid != QtdPidSetup) begin
      serve_nak(q);
      answer(flags, PidNak, 0);
      return;
    end
    if (high[q] && !only_good && $urandom_range(5) == 0) begin
      serve_error(q, t, expect_len, max_packet);
      return;
    end
    if (ping) begin
      pings++;
      want[o + 6][0] = 1'b0;
      write_nak(q);
      answer(flags, PidAck, 0);
    end else if (t.pid == QtdPidIn) begin
      for (int unsigned i = 0; i < 1024; i++) begin
        // Also where the packet doesn't reach
        usb_we    = 1'b1;
        usb_waddr = {r.slot, 10'(i)};
        usb_wdata = 8'($urandom);
        sent[i]   = usb_wdata;
        if (i >= max_packet) usb_we = 1'b0;
        @(negedge clk);
      end
      usb_we = 1'b0;
      if ($urandom_range(9) == 0) begin
        // The one before again: our ACK was lost.
        write_nak(q);
        answer(flags, t.data1 ? PidData0 : PidData1, 11'($urandom_range(expect_len)));
        // The overlay is written all the same if its qTD or its NAK counter is new.
        for (int unsigned i = 0; i < 3000 && u_mem.mem[o + 6] != want[o + 6]; i++) @(negedge clk);
        check(fail_accesses || (u_mem.mem[o + 3] == want[o + 3] && u_mem.mem[o + 6] == want[o + 6]),
              "what is new in the overlay");
      end else begin
        n = ($urandom_range(7) == 0) ? $urandom_range(expect_len) : expect_len;
        for (int unsigned i = 0; i < n; i++) begin
          a = payload_addr(q, i);
          want[widx(a)][8*a[1:0]+:8] = sent[i];
        end
        last_in[q].addr = payload_addr(q, 0);
        last_in[q].len  = n;
        last_in[q].left = 4096 - 32'(want[o + 7][11:0]);
        last_in[q].next = payload_addr(q, last_in[q].left);
        progress(q, n, n < max_packet);
        answer(flags, t.data1 ? PidData1 : PidData0, 11'(n));
      end
    end else begin
      check_payload(q, r.slot, expect_len);
      progress(q, expect_len, 1'b0);
      nyet = (t.pid == QtdPidOut) && !only_good && 1'($urandom);
      if (nyet) want[o + 6][0] = 1'b1;
      if (nyet && !want[o + 6][7]) want[widx(want[o + 3]) + 2][0] = 1'b1;
      answer(flags, nyet ? PidNyet : PidAck, 0);
    end
  endtask

  logic [7:0] sent [1024];

  initial begin
    xact_req_t r;
    forever begin
      @(negedge clk);
      if (xreq_valid) begin
        r          = xreq;
        xreq_ready = 1'b1;
        @(negedge clk);
        xreq_ready = 1'b0;
        serve(r);
      end
    end
  end

  //////////////
  // The test //
  //////////////

  task automatic start();
    int unsigned q;
    do q = $urandom_range(num_qhs - 1); while (!linked[q]);
    addr_first = 27'(qh_addr(q) >> 5);
    addr_set   = 1'b1;
    @(negedge clk);
    addr_set = 1'b0;
    enable   = 1'b1;
    starts++;
    next_link    = {addr_first, 5'd0};
    old_link     = next_link;
    want_xact    = 1'b0;
    model_sleeps  = 1'b1;
    model_blocked = 1'b0;
    start_event();
  endtask

  function automatic logic all_done();
    for (int unsigned i = 0; i < num_qhs; i++) begin
      if (has_work(i)) return 1'b0;
    end
    return 1'b1;
  endfunction

  task automatic wait_done();
    int unsigned quiet, last_transactions;
    quiet             = 0;
    last_transactions = transactions;
    // Quiet for longer than any transaction takes with its memory accesses
    while (!all_done() || quiet < 3000) begin
      @(negedge clk);
      quiet++;
      if (transactions != last_transactions) quiet = 0;
      last_transactions = transactions;
      check(quiet < 100000, "it goes on");
      if (quiet >= 100000) break;
    end
  endtask

  task automatic stop();
    enable = 1'b0;
    for (int unsigned i = 0; i < 5000 && active; i++) @(negedge clk);
    check(!active, "it stops");
    if (want_repeat) begin
      stops_in_repeat++;
      check(addr_q == 27'(qh_addr(fetched_q) >> 5), "the queue head that must come first again");
      want_repeat = 1'b0;
    end
    repeat (10) @(negedge clk);
    check(&u_pktbuf.free_q, "every slot is free again");
  endtask

  // Stops the schedule after a complete-split that failed.
  task automatic test_stop_in_repeat();
    int unsigned repeats_before;
    repeats_before = repeats;
    for (int unsigned i = 0; i < 20000 && repeats == repeats_before; i++) @(negedge clk);
    repeat ($urandom_range(30)) @(negedge clk);
    stop();
    start();
  endtask

  task automatic compare(string what);
    for (int unsigned i = 0; i < Words; i++) begin
      if (u_mem.mem[i] != want[i]) begin
        check(1'b0, $sformatf("%s: 0x%x has 0x%x, not 0x%x", what, Base + 32'(4 * i),
                              u_mem.mem[i], want[i]));
      end
    end
  endtask

  // Takes a queue head out of the list, as software does it: after the answer to the doorbell its
  // memory is used for something else.
  int unsigned doorbells = 0;
  task automatic test_unlink();
    int unsigned q, before_q, reads_then, reads_soon;
    logic [31:0] link;
    // Half of the time while the head is being read, with a pointer that may be old
    if (1'($urandom)) begin
      reads_then = head_reads;
      while (head_reads == reads_then) @(negedge clk);
      repeat ($urandom_range(20)) @(negedge clk);
    end
    q = $urandom_range(num_qhs - 1);
    if (q != 0 && linked[q]) begin
      before_q = q - 1;
      while (!linked[before_q]) before_q--;
      link = want[widx(qh_addr(q))];
      want[widx(qh_addr(before_q))]      = link;
      u_mem.mem[widx(qh_addr(before_q))] = link;
      if (fetched_q == before_q && !model_sleeps) next_link = {link[31:5], 5'd0};
    end else begin
      q = MaxQhs;
    end
    reads_then = head_reads;
    ring       = 1'b1;
    @(negedge clk);
    ring = 1'b0;
    // The engine may have looked for it just before it reads the head, and that read may still wait
    // for the payload's bursts.
    repeat (4) @(negedge clk);
    reads_soon = head_reads;
    while (doorbell && head_reads - reads_soon < 3) @(negedge clk);
    check(!doorbell && (!active || head_reads != reads_then), "after the head was read again");
    doorbells++;
    if (q != MaxQhs) begin
      check_stored(3'(q), "after the doorbell");
      last_in[q].len = 0;
      linked[q] = 1'b0;
      for (int unsigned i = 0; i < 12; i++) begin
        want[widx(qh_addr(q)) + 16'(i)]      = $urandom;
        u_mem.mem[widx(qh_addr(q)) + 16'(i)] = want[widx(qh_addr(q)) + 16'(i)];
      end
    end
  endtask

  // In a sleep, software puts a halted qTD back to work, with other data. It has the same address,
  // so nothing of it may be left in the engine.
  int unsigned revivals = 0;
  task automatic test_revive();
    logic [15:0] o, d;
    logic [31:0] a;
    qtd_token_t  t;
    int unsigned total, pos;
    for (int unsigned i = 0; i < 2000; i++) begin
      @(negedge clk);
      if (model_sleeps && quiet_cycles > 5 && sleep_cycles + 100 < SleepCycles && !dma_stop) break;
    end
    if (!model_sleeps || quiet_cycles <= 5 || sleep_cycles + 100 >= SleepCycles) return;
    for (int unsigned q = 0; q < num_qhs; q++) begin
      o = widx(qh_addr(q));
      t = want[o + 6];
      if (linked[q] && served[q] && t.halted && !t.active && want[o + 3] != '0) begin
        d = widx(want[o + 3]);
        // Only its own data: the pages may have some of another one too.
        total = bytes[32'(want[o + 3][11:5])];
        for (int unsigned i = 0; i < total && t.pid != QtdPidIn; i++) begin
          pos = 32'(want[d + 3][11:0]) + i;
          a   = {want[d + 3 + 16'(pos / 4096)][31:12], 12'(pos)};
          want[widx(a)][8*a[1:0]+:8]      = 8'($urandom);
          u_mem.mem[widx(a)][8*a[1:0]+:8] = want[widx(a)][8*a[1:0]+:8];
        end
        t.halted       = 1'b0;
        t.babble       = 1'b0;
        t.xact_err     = 1'b0;
        t.active       = 1'b1;
        t.cerr         = '0;
        t.total        = 15'(total);
        t.c_page       = '0;
        want[d + 2]    = t;
        t.active       = 1'b0;
        t.total        = '0;
        want[o + 6]    = t;
        want[o + 4]    = want[o + 3];
        last_in[q].len = 0;
        for (int unsigned i = 0; i < 2048; i++) u_mem.mem[i] = want[i];
        revivals++;
      end
    end
  endtask

  // Without new bursts, as before a reset, the DMA comes to an end. Then it goes on.
  task automatic test_pause();
    dma_stop = 1'b1;
    for (int unsigned i = 0; i < 1000 && !idle; i++) @(negedge clk);
    repeat (100) begin
      check(idle, "the DMA is idle");
      @(negedge clk);
    end
    dma_stop = 1'b0;
  endtask

  // A packet fetched ahead must not be used when software has changed the data since: after a halt,
  // with the schedule off, and with the queue head out of the list. Nor may the fetch go beyond
  // the end of the data.
  logic        watch_reads = 1'b0;
  logic [31:0] data_start, data_end;
  always @(negedge clk) begin
    if (watch_reads && req_valid && req_ready && !req.we && req.addr[31:12] != Base[31:12] &&
        req.addr[31:12] != Base[31:12] + 20'd1) begin
      check({req.addr, 2'b00} + 32'd3 >= data_start &&
            {req.addr, 2'b00} + 32'(req.len) * 4 < data_end, "a read beside the data");
    end
  end

  task automatic new_data();
    for (logic [31:0] a = data_start & ~32'd3; a < data_end; a += 4) begin
      want[widx(a)]      = $urandom;
      u_mem.mem[widx(a)] = want[widx(a)];
    end
  endtask

  task automatic test_ahead(int unsigned kind);
    logic [15:0] o, d;
    qtd_token_t  t;
    int unsigned transactions_before, count;
    lists++;
    // The head has nothing to do, and the next queue head one OUT.
    do build(); while (num_qhs != 2);
    root_tt = 1'b0;
    o       = widx(qh_addr(1));
    d       = widx(qtd_addr(1, 0));
    high[0]   = 1'b1;
    high[1]   = 1'b1;
    served[0] = 1'b1;
    served[1] = 1'b1;
    want[widx(qh_addr(0)) + 1][13:12] = SpeedHigh;
    want[widx(qh_addr(0)) + 4]        = 32'h1;
    want[widx(qh_addr(0)) + 6]        = '0;
    want[o + 1][13:12]                = SpeedHigh;
    want[o + 1][26:16]                = 11'd512;
    want[o + 1][31:28]                = '0;
    want[o + 6]                       = '0;
    t        = '0;
    t.pid    = QtdPidOut;
    t.active = 1'b1;
    t.total  = 15'($urandom_range(6000, 3500));
    data_start  = Base + 32'h2000 + 32'($urandom_range(4095));
    data_end    = data_start + 32'(t.total);
    want[d]     = Decoy | 32'h1;
    want[d + 1] = Decoy | 32'h1;
    want[d + 2] = t;
    for (int unsigned b = 0; b < 5; b++) want[d + 3 + 16'(b)] = Base + 32'h2000 + 32'(4096 * b);
    want[d + 3] = data_start;
    for (int unsigned i = 0; i < Words; i++) u_mem.mem[i] = want[i];
    only_good           = 1'b1;
    watch_reads         = 1'b1;
    transactions_before = transactions;
    count               = $urandom_range(4, 1);
    start();
    while (transactions - transactions_before < count) @(negedge clk);
    unique case (kind)
      0: begin
        // The halted qTD starts again from its beginning.
        stall_next = 1'b1;
        while (!want[o + 6][6]) @(negedge clk);
        while (!(model_sleeps && quiet_cycles > 5 && sleep_cycles + 100 < SleepCycles)) begin
          @(negedge clk);
        end
        want[d + 2]             = t;
        want[o + 4]             = qtd_addr(1, 0);
        want[o + 5]             = 32'h1;
        want[o + 6]             = '0;
        new_data();
      end
      1: begin
        repeat ($urandom_range(700)) @(negedge clk);
        stop();
        new_data();
        start();
      end
      default: begin
        // Out of the list, and in again
        want[widx(qh_addr(0))] = qh_addr(0) | 32'h2;
        u_mem.mem[widx(qh_addr(0))] = want[widx(qh_addr(0))];
        if (fetched_q == 0 && !model_sleeps) next_link = qh_addr(0);
        ring = 1'b1;
        @(negedge clk);
        ring = 1'b0;
        while (doorbell) @(negedge clk);
        new_data();
        while (!(model_sleeps && quiet_cycles > 5 && sleep_cycles + 100 < SleepCycles)) begin
          @(negedge clk);
        end
        want[widx(qh_addr(0))] = qh_addr(1) | 32'h2;
      end
    endcase
    for (int unsigned i = 0; i < 2048; i++) u_mem.mem[i] = want[i];
    wait_done();
    stop();
    compare($sformatf("a packet ahead, case %0d", kind));
    only_good   = 1'b0;
    watch_reads = 1'b0;
  endtask

  // A failed access starts it, wherever it is.
  task automatic test_dma_error(logic only_writes);
    int unsigned count;
    logic        xreq_before;
    lists++;
    // One with enough to do
    do build(); while (num_qhs < 4 || !has_work(0) || !has_work(1));
    start();
    repeat ($urandom_range(only_writes ? 100 : 3000)) @(negedge clk);
    // The next access fails, or the next write.
    for (count = 0; count < 20000 && !err; count++) begin
      fail_addr = tl_h2d.a_address[31:2];
      err_en    = !only_writes || tl_h2d.a_opcode != tlul_pkg::Get;
      @(negedge clk);
    end
    err_en = 1'b0;
    // One may just begin while USBCMD.RS goes off.
    repeat (2) @(negedge clk);
    xreq_before = xreq_valid;
    check(count < 20000, "an access failed");
    // It runs no transaction any more, and writes at most the overlay and qTD of the last one.
    count = 0;
    // A transaction under way ends, and its payload is stored, which a slow memory makes long.
    for (int unsigned i = 0; i < 8000 && active; i++) begin
      @(negedge clk);
      count += 32'(req_valid && req_ready && req.we && req.addr < 30'((Base + 32'h2000) >> 2));
      check(!xreq_valid || xreq_before, "no new transaction");
      xreq_before = xreq_before && xreq_valid;
    end
    check(count <= 2, "no more write-backs");
    check(!active, "it starts after a failed access");
    enable = 1'b0;
    // The device's answer to a transaction under way
    repeat (3000) @(negedge clk);
    check(!xreq_valid && idle, "nothing goes on");
  endtask

  initial begin
    for (int unsigned i = 0; i < Words; i++) want[i] = $urandom;
    repeat (5) @(negedge clk);
    rst_n = 1'b1;
    repeat (5) @(negedge clk);
    for (int unsigned i = 0; i < 300; i++) begin
      if (i == 100) begin
        max_latency = 30;
        stall       = 1'b1;
      end
      build();
      lists++;
      start();
      if (i % 3 == 2) begin
        // Stopped on the way, and started again
        repeat ($urandom_range(20000)) @(negedge clk);
        stop();
        start();
      end
      if (i % 3 == 1) test_stop_in_repeat();
      repeat (5) begin
        repeat ($urandom_range(1000)) @(negedge clk);
        test_pause();
        if ($urandom_range(3) == 0) test_unlink();
        if ($urandom_range(3) == 0) test_revive();
      end
      wait_done();
      stop();
      compare($sformatf("list %0d", i));
      ring = 1'b1;
      @(negedge clk);
      ring = 1'b0;
      repeat (3) @(negedge clk);
      check(!doorbell, "the doorbell without the schedule");
      check(usbints == want_usbints && usberrints == want_usberrints,
            $sformatf("%0d and %0d interrupts, not %0d and %0d", usbints, usberrints, want_usbints,
                      want_usberrints));
    end
    check(completed > 1000 && halts > 100 && transactions > 2500,
          $sformatf("%0d qTDs, %0d halts, %0d transactions", completed, halts, transactions));
    check(answers[QtdPidSetup][PidNak] != 0 && answers[QtdPidSetup][PidNyet] != 0 &&
          answers[QtdPidOut][PidMData] != 0 && answers[QtdPidOut][PidData0] != 0 &&
          answers[QtdPidIn][PidAck] != 0 && answers[QtdPidIn][PidNyet] != 0,
          "each answer that doesn't belong");
    check(sleeps > 200 && pauses > 50 && pings > 100 && doorbells > 100 && revivals > 20,
          $sformatf("%0d sleeps, %0d for the translator, %0d PINGs, %0d doorbells, %0d reused",
                    sleeps, pauses, pings, doorbells, revivals));
    check(start_splits > 500 && complete_splits > 300 && split_errors > 100 && repeats > 30 &&
          stops_in_repeat > 5,
          $sformatf("%0d start- and %0d complete-splits, %0d errors, %0d repeats, %0d stops",
                    start_splits, complete_splits, split_errors, repeats, stops_in_repeat));
    for (int unsigned i = 0; i < 60; i++) test_ahead(i % 3);
    fail_accesses = 1'b1;
    for (int unsigned i = 0; i < 60; i++) test_dma_error(i[0]);
    check(mem_errors == 0, "no rule of TL-UL broken");
    if (errors == 0) $display("PASS usb_ehci_async_tb");
    else $display("FAIL usb_ehci_async_tb: %0d errors", errors);
    $finish;
  end

  // A test that never ends: one list takes less than 1,000,000 cycles.
  int unsigned lists = 0;
  initial begin
    int unsigned lists_before;
    do begin
      lists_before = lists;
      #10us;
    end while (lists != lists_before);
    $display("FAIL usb_ehci_async_tb: timeout in list %0d", lists);
    $finish;
  end

endmodule
