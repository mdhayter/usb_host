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
  logic         active, addr_we, usbint, usberrint;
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
  logic [31:5] addr_first = '0;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      addr_q  <= '0;
      stopped <= 1'b0;
    end else begin
      stopped <= enable && (stopped || err);
      if (addr_set) addr_q <= addr_first;
      else if (addr_we) addr_q <= addr;
    end
  end

  usb_ehci_sched u_dut (
    .clk_i          (clk),
    .rst_ni         (rst_n),
    .async_enable_i (enable && !stopped),
    .async_active_o (active),
    .uframe_i       (uframe),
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
  logic        high [MaxQhs];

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
    for (int unsigned i = 0; i < 2048; i++) want[i] = $urandom;
    want[widx(Decoy)]     = Decoy;
    want[widx(Decoy) + 1] = Decoy;
    want[widx(Decoy) + 2] = 32'h0008_0c80;
    for (int unsigned q = 0; q < num_qhs; q++) begin
      a          = qh_addr(q);
      count      = $urandom_range(MaxQtds - 1);
      dtc        = 1'($urandom);
      high[q]    = ($urandom_range(7) != 0);
      pid        = qtd_pid_e'($urandom_range(2));
      max_packet = $urandom_range(3) == 0 ? $urandom_range(1024, 8) : 512;
      if ($urandom_range(15) == 0) max_packet = 2047;  // of which 1024 count
      ep         = '0;
      ep[6:0]    = 7'(q + 1);
      ep[11:8]   = 4'(q + 3);
      ep[13:12]  = high[q] ? SpeedHigh : 2'($urandom_range(1));
      ep[14]     = dtc;
      ep[15]     = (q == 0);
      ep[26:16]  = 11'(max_packet);
      want[widx(a)]     = qh_addr((q + 1) % num_qhs) | 32'h2;
      want[widx(a) + 1] = ep;
      want[widx(a) + 2] = 32'h4000_0000;
      want[widx(a) + 3] = '0;
      want[widx(a) + 4] = qtd_addr(q, 0);
      want[widx(a) + 5] = 32'h1;
      // A halted one has work left, which must stay.
      want[widx(a) + 6] = {1'($urandom), ($urandom_range(7) == 0) ? 31'h40 : 31'h0};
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

  // The model's view of a queue head is its overlay in want.

  // Loads the next qTD of queue head q, if it needs one and there is one. Whether it has one now.
  function automatic logic advance(int unsigned q);
    logic [15:0] o, d;
    logic [31:5] ptr;
    qtd_token_t  t, n;
    logic        unused_t;
    o = widx(qh_addr(q));
    t = want[o + 6];
    unused_t = ^t;
    if (t.active) return 1'b1;
    if (t.halted || !high[q]) return 1'b0;
    if (t.total != '0 && !want[o + 5][0]) begin
      ptr = want[o + 5][31:5];
    end else begin
      ptr = want[o + 4][31:5];
      if (want[o + 4][0]) return 1'b0;
    end
    d = widx({ptr, 5'd0});
    n = want[d + 2];
    if (!n.active) return 1'b0;
    n.ping = t.ping;
    if (!want[o + 1][14]) n.data1 = t.data1;
    want[o + 3] = {ptr, 5'd0};
    want[o + 4] = want[d];
    want[o + 5] = want[d + 1];
    want[o + 6] = n;
    want[o + 7] = want[d + 3];
    for (int unsigned b = 1; b < 5; b++) begin
      want[o + 7 + 16'(b)] = want[d + 3 + 16'(b)] & 32'hffff_f000;
    end
    return 1'b1;
  endfunction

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

  // Something that halts the queue, or an error that counts
  task automatic fail(int unsigned q, logic is_stall, logic is_babble);
    logic [15:0] o;
    qtd_token_t  t;
    o = widx(qh_addr(q));
    t = want[o + 6];
    if (is_stall || is_babble) begin
      t.halted = 1'b1;
      t.babble = is_babble;
    end else begin
      t.xact_err = 1'b1;
      if (t.cerr == 2'd1) t.halted = 1'b1;
      if (t.cerr != '0) t.cerr--;
    end
    if (t.halted) begin
      t.active                    = 1'b0;
      want[widx(want[o + 3]) + 2] = t;
      want_usberrints++;
      halts++;
      if (t.ioc) want_usbints++;
    end
    want[o + 6] = t;
  endtask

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
    want[o + 7][11:0] = 12'(pos);
    if (t.total == '0 || short_packet) begin
      t.active                  = 1'b0;
      want[widx(want[o + 3]) + 2] = t;
      completed++;
      if (t.ioc || t.total != '0) want_usbints++;
    end
    want[o + 6] = t;
  endtask

  logic        fail_accesses = 1'b0;  // the test makes accesses to memory fail
  int unsigned completed = 0;
  int unsigned halts = 0;
  int unsigned starts = 0;
  int unsigned transactions = 0;
  int unsigned last_q = 0;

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

  // Whether any other queue head has something to do
  function automatic logic others_wait(int unsigned q);
    for (int unsigned i = 0; i < num_qhs; i++) begin
      if (i != q && advance(i)) return 1'b1;
    end
    return 1'b0;
  endfunction

  // How often each token has had each identifier as its answer, among the failures
  int unsigned answers [4][16];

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
        else if (t.pid == QtdPidSetup && 1'($urandom)) pid = 1'($urandom) ? PidNak : PidNyet;
        else if (1'($urandom)) pid = PidMData;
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
          flags.timeout = 1'b1;
          fail(q, 1'b0, 1'b0);
        end else begin
          pid = PidNak;
        end
      end
    endcase
    answer(flags, pid, len);
    answers[t.pid][pid]++;
  endtask

  task automatic serve(xact_req_t r);
    int unsigned q, max_packet, expect_len, n;
    logic [31:0] a;
    logic [15:0] o;
    qtd_token_t  t;
    xact_flags_t flags;
    logic        has_work, unused_t;
    int unsigned starts_seen;
    starts_seen = starts;
    q = 32'(r.addr) - 1;
    check(q < num_qhs && r.endp == 4'(q + 3), "address and endpoint");
    has_work = advance(q);
    check(has_work, "a transaction for a queue with something to do");
    check(q != last_q || !others_wait(q), "one transaction in each pass");
    last_q     = q;
    o          = widx(qh_addr(q));
    t          = want[o + 6];
    unused_t   = ^t;
    max_packet = 32'(want[o + 1][26:16]);
    if (max_packet > 1024) max_packet = 1024;
    expect_len = 32'(t.total) < max_packet ? 32'(t.total) : max_packet;
    check(r.kind == (t.pid == QtdPidOut ? XactOut : t.pid == QtdPidIn ? XactIn : XactSetup) &&
          r.data1 == t.data1 && 32'(r.len) == (t.pid == QtdPidIn ? max_packet : expect_len) &&
          !r.iso && !r.low_on_full && !r.split.en, "the request");
    flags = '0;
    // Now and then it doesn't fit into the microframe, and the same request must come in the next.
    if ($urandom_range(9) == 0) begin
      flags.not_attempted = 1'b1;
      answer(flags, '0, 0);
      repeat ($urandom_range(100)) begin
        @(negedge clk);
        check(!xreq_valid || starts != starts_seen, "it waits for the next microframe");
      end
      uframe = 1'b1;
      @(negedge clk);
      uframe = 1'b0;
      last_q = MaxQhs;
      while (!xreq_valid) @(negedge clk);
      check(xreq == r || starts != starts_seen, "the same request again");
      return;
    end
    transactions++;
    if ($urandom_range(5) == 0) begin
      serve_error(q, t, expect_len, max_packet);
      return;
    end
    if (t.pid == QtdPidIn) begin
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
        answer(flags, t.data1 ? PidData0 : PidData1, 11'($urandom_range(expect_len)));
        // The overlay is written all the same if its qTD is new.
        for (int unsigned i = 0; i < 3000 && u_mem.mem[o + 6] != want[o + 6]; i++) @(negedge clk);
        check(fail_accesses || (u_mem.mem[o + 3] == want[o + 3] && u_mem.mem[o + 6] == want[o + 6]),
              "a new qTD");
      end else begin
        n = ($urandom_range(7) == 0) ? $urandom_range(expect_len) : expect_len;
        for (int unsigned i = 0; i < n; i++) begin
          a = payload_addr(q, i);
          want[widx(a)][8*a[1:0]+:8] = sent[i];
        end
        progress(q, n, n < max_packet);
        answer(flags, t.data1 ? PidData1 : PidData0, 11'(n));
      end
    end else begin
      for (int unsigned i = 0; i < expect_len; i++) begin
        usb_raddr = {r.slot, 10'(i)};
        @(negedge clk);
        a = payload_addr(q, i);
        check(usb_rdata == want[widx(a)][8*a[1:0]+:8], $sformatf("payload byte %0d", i));
      end
      progress(q, expect_len, 1'b0);
      answer(flags, (t.pid == QtdPidOut && 1'($urandom)) ? PidNyet : PidAck, 0);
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
    addr_first = 27'(Base >> 5) + 27'(2 * $urandom_range(num_qhs - 1));
    addr_set   = 1'b1;
    @(negedge clk);
    addr_set = 1'b0;
    enable   = 1'b1;
    starts++;
    last_q   = MaxQhs;  // none yet
  endtask

  function automatic logic all_done();
    for (int unsigned i = 0; i < num_qhs; i++) begin
      if (advance(i)) return 1'b0;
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
    check(!active, "it starts");
  endtask

  task automatic compare(string what);
    for (int unsigned i = 0; i < Words; i++) begin
      check(u_mem.mem[i] == want[i], $sformatf("%s: 0x%x has 0x%x, not 0x%x", what,
                                               Base + 32'(4 * i), u_mem.mem[i], want[i]));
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

  // A failed access starts it, wherever it is.
  task automatic test_dma_error(logic only_writes);
    int unsigned count;
    // One with enough to do
    do build(); while (num_qhs < 4 || !advance(0) || !advance(1));
    for (int unsigned i = 0; i < Words; i++) want[i] = u_mem.mem[i];
    start();
    repeat ($urandom_range(only_writes ? 100 : 3000)) @(negedge clk);
    // The next access fails, or the next write.
    for (count = 0; count < 20000 && !err; count++) begin
      fail_addr = tl_h2d.a_address[31:2];
      err_en    = !only_writes || tl_h2d.a_opcode != tlul_pkg::Get;
      @(negedge clk);
    end
    err_en = 1'b0;
    check(count < 20000, "an access failed");
    // It writes no descriptor any more, and runs no transaction.
    for (int unsigned i = 0; i < 3000 && active; i++) begin
      @(negedge clk);
      check(!(req_valid && req.we && req.addr < 30'((Base + 32'h2000) >> 2)), "no write-back");
      check(!xreq_valid, "no transaction");
    end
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
      start();
      if (i % 3 == 2) begin
        // Stopped on the way, and started again
        repeat ($urandom_range(20000)) @(negedge clk);
        stop();
        start();
      end
      repeat (5) begin
        repeat ($urandom_range(1000)) @(negedge clk);
        test_pause();
      end
      wait_done();
      stop();
      compare($sformatf("list %0d", i));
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
    fail_accesses = 1'b1;
    for (int unsigned i = 0; i < 60; i++) test_dma_error(i[0]);
    check(mem_errors == 0, "no rule of TL-UL broken");
    if (errors == 0) $display("PASS usb_ehci_async_tb");
    else $display("FAIL usb_ehci_async_tb: %0d errors", errors);
    $finish;
  end

  // A test that never ends
  initial begin
    #1s;
    $display("FAIL usb_ehci_async_tb: timeout");
    $finish;
  end

endmodule
