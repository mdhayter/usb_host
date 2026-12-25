// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Unit test of usb_ehci_mover and usb_ehci_desc (run.sh) with the real packet buffer and TL-UL
// back-end: payloads of any length from any byte to any slot and back, over a page's end into a
// page elsewhere, descriptors read and written in between, a slow memory, and accesses that fail.
// All of the memory is compared, so a byte too many shows. Prints PASS or FAIL.

module usb_ehci_mover_tb;
  import usb_ehci_pkg::*;

  localparam int unsigned Words = 8192;  // 8 pages
  localparam logic [31:0] Base = 32'h1000_0000;
  localparam int unsigned Slots = 2;

  logic        clk;
  logic        rst_n = 1'b0;
  int unsigned errors = 0;

  initial begin
    clk = 1'b0;
    forever #5 clk = !clk;
  end

  logic         move_valid = 1'b0;
  logic         to_mem = 1'b0;
  logic [2:0]   slot = '0;
  logic [31:12] page = '0;
  logic [31:12] next_page = '0;
  logic [11:0]  offset = '0;
  logic [10:0]  len = '0;
  logic         move_done, move_err;
  logic         buf_we;
  logic [10:0]  buf_addr;
  logic [31:0]  buf_wdata, buf_rdata;
  logic         desc_valid = 1'b0;
  dma_req_t     desc_req = '0;
  logic         desc_done, desc_err, rword_we;
  logic [3:0]   rword_idx, wword_idx;
  logic [31:0]  rword;
  logic [31:0]  wwords [16];
  logic [31:0]  rwords [16];

  logic         req_valid, req_ready, wvalid, wready, rsp_valid, idle, err, intg_err;
  logic         move_req_valid, move_wvalid, desc_req_valid, desc_wvalid;
  dma_req_t     req, move_req, desc_dma_req;
  logic [31:0]  wdata, move_wdata, desc_wdata, err_addr;
  logic [3:0]   wstrb, move_wstrb;
  dma_rsp_t     rsp;

  usb_ehci_mover u_mover (
    .clk_i          (clk),
    .rst_ni         (rst_n),
    .req_valid_i    (move_valid),
    .to_mem_i       (to_mem),
    .slot_i         (slot),
    .page_i         (page),
    .next_page_i    (next_page),
    .offset_i       (offset),
    .len_i          (len),
    .done_o         (move_done),
    .err_o          (move_err),
    .buf_we_o       (buf_we),
    .buf_addr_o     (buf_addr),
    .buf_wdata_o    (buf_wdata),
    .buf_rdata_i    (buf_rdata),
    .dma_req_valid_o(move_req_valid),
    .dma_req_ready_i(req_ready),
    .dma_req_o      (move_req),
    .dma_wvalid_o   (move_wvalid),
    .dma_wready_i   (wready),
    .dma_wdata_o    (move_wdata),
    .dma_wstrb_o    (move_wstrb),
    .dma_rsp_valid_i(rsp_valid),
    .dma_rsp_i      (rsp)
  );

  usb_ehci_desc u_desc (
    .clk_i          (clk),
    .rst_ni         (rst_n),
    .req_valid_i    (desc_valid),
    .req_i          (desc_req),
    .done_o         (desc_done),
    .err_o          (desc_err),
    .rword_we_o     (rword_we),
    .rword_idx_o    (rword_idx),
    .rword_o        (rword),
    .wword_idx_o    (wword_idx),
    .wword_i        (wwords[wword_idx]),
    .dma_req_valid_o(desc_req_valid),
    .dma_req_ready_i(req_ready),
    .dma_req_o      (desc_dma_req),
    .dma_wvalid_o   (desc_wvalid),
    .dma_wready_i   (wready),
    .dma_wdata_o    (desc_wdata),
    .dma_rsp_valid_i(rsp_valid),
    .dma_rsp_i      (rsp)
  );

  // Only one of the two is used at a time.
  assign req_valid = move_req_valid || desc_req_valid;
  assign req       = desc_valid ? desc_dma_req : move_req;
  assign wvalid    = move_wvalid || desc_wvalid;
  assign wdata     = desc_valid ? desc_wdata : move_wdata;
  assign wstrb     = desc_valid ? '1 : move_wstrb;

  int unsigned rword_count;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rword_count <= 0;
    end else if (rword_we) begin
      rwords[rword_idx] <= rword;
      rword_count       <= rword_count + 1;
    end
  end

  // A descriptor's data stops after its last word.
  int unsigned desc_words;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n || !desc_valid) begin
      desc_words <= 0;
    end else if (desc_wvalid) begin
      check(desc_words <= 32'(desc_req.len), "no more data than the burst has");
      if (wready) desc_words <= desc_words + 1;
    end
  end

  tlul_pkg::tl_h2d_t tl_h2d;
  tlul_pkg::tl_d2h_t tl_d2h;
  int unsigned min_latency = 1;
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
    .min_latency_i(min_latency),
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

  // The test uses the USB side of the buffer, on the same clock.
  logic        usb_we = 1'b0;
  logic [12:0] usb_waddr = '0;
  logic [12:0] usb_raddr = '0;
  logic [7:0]  usb_wdata = '0;
  logic [7:0]  usb_rdata;
  logic        slot_valid;
  logic [2:0]  free_slot;
  usb_ehci_pktbuf #(
    .NumSlots(Slots)
  ) u_pktbuf (
    .clk_i          (clk),
    .rst_ni         (rst_n),
    .slot_valid_o   (slot_valid),
    .slot_o         (free_slot),
    .slot_take_i    (1'b0),
    .slot_free_i    (1'b0),
    .slot_free_idx_i('0),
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
  assign unused_bits = ^{idle, err, err_addr, intg_err, most, slot_valid, free_slot};

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      if (errors < 20) $display("ERROR at %0t: %s", $time, what);
    end
  endtask

  logic [7:0] copy [4 * Words];  // what the memory should have

  // Where a byte of the payload is in the memory
  function automatic int unsigned mem_index(int unsigned i);
    int unsigned pos;
    pos = 32'(offset) + i;
    return (pos < 4096 ? 32'({page, 12'h0}) : 32'({next_page, 12'h0})) + (pos % 4096) - Base;
  endfunction

  // Moves len bytes, and returns when it has finished.
  task automatic move(output int unsigned cycles, output logic failed);
    @(negedge clk);
    move_valid = 1'b1;
    cycles     = 0;
    while (!move_done) begin
      @(negedge clk);
      cycles++;
    end
    failed = move_err;
    @(negedge clk);
    move_valid = 1'b0;
  endtask

  task automatic compare_mem(string what);
    for (int unsigned i = 0; i < Words; i++) begin
      check(u_mem.mem[i] == {copy[4*i+3], copy[4*i+2], copy[4*i+1], copy[4*i]},
            $sformatf("%s: word %0d of the memory", what, i));
    end
  endtask

  logic [7:0] sent [1025];

  // One payload with the settings as they are; want_err: an access fails.
  task automatic test_move(logic want_err);
    int unsigned unused_cycles, accesses;
    logic        failed;
    if (to_mem) begin
      for (int unsigned i = 0; i < 32'(len); i++) begin
        usb_we    = 1'b1;
        usb_waddr = {slot, 10'(i)};
        usb_wdata = 8'($urandom);
        sent[i]   = usb_wdata;
        @(negedge clk);
      end
      usb_we = 1'b0;
    end
    accesses = reads + writes;
    move(unused_cycles, failed);
    check(len != '0 || reads + writes == accesses, "no access without payload");
    check(failed == want_err, "err_o");
    if (to_mem) begin
      for (int unsigned i = 0; i < 32'(len); i++) begin
        if (!want_err || (mem_index(i) >> 2) != (32'({fail_addr, 2'b00}) - Base) >> 2) begin
          copy[mem_index(i)] = sent[i];
        end
      end
    end else if (!want_err) begin
      for (int unsigned i = 0; i < 32'(len); i++) begin
        usb_raddr = {slot, 10'(i)};
        @(negedge clk);
        check(usb_rdata == copy[mem_index(i)], $sformatf("byte %0d of the slot", i));
      end
    end
  endtask

  task automatic pick();
    to_mem = 1'($urandom);
    slot   = 3'($urandom_range(Slots - 1));
    page   = Base[31:12] + 20'($urandom_range(7));
    do next_page = Base[31:12] + 20'($urandom_range(7)); while (next_page == page);
    unique case ($urandom_range(3))
      0:       len = 11'($urandom_range(9));
      1:       len = 11'($urandom_range(80));
      2:       len = 11'($urandom_range(1024, 1015));
      default: len = 11'($urandom_range(1024));
    endcase
    offset = 12'($urandom);
    if ($urandom_range(1) == 0) offset = 12'(4096 - $urandom_range(1100));
  endtask

  task automatic test_desc();
    int unsigned index, count, seen_before;
    logic        fails;
    count          = $urandom_range(16, 1);
    index          = $urandom_range(Words / 16 - 1) * 16;
    desc_req.we    = 1'($urandom);
    desc_req.addr  = 30'(Base >> 2) + 30'(index);
    desc_req.len   = 4'(count - 1);
    fails          = ($urandom_range(5) == 0);
    fail_addr      = desc_req.addr + 30'($urandom_range(count - 1));
    err_en         = fails;
    seen_before    = rword_count;
    foreach (wwords[i]) wwords[i] = $urandom;
    @(negedge clk);
    desc_valid = 1'b1;
    while (!desc_done) @(negedge clk);
    check(desc_err == fails, "err_o of a descriptor");
    @(negedge clk);
    desc_valid = 1'b0;
    err_en     = 1'b0;
    check(rword_count - seen_before == (desc_req.we ? 0 : count), "words read");
    for (int unsigned i = 0; i < count; i++) begin
      if (desc_req.we) begin
        if (!fails || desc_req.addr + 30'(i) != fail_addr) begin
          for (int unsigned b = 0; b < 4; b++) copy[4*(index+i)+b] = wwords[i][8*b+:8];
        end
      end else if (!fails) begin
        check(rwords[i] == u_mem.mem[index + i], "a word of a descriptor");
      end
    end
  endtask

  initial begin
    int unsigned cycles;
    logic        failed;
    for (int unsigned i = 0; i < Words; i++) begin
      u_mem.mem[i] = $urandom;
      for (int unsigned b = 0; b < 4; b++) copy[4*i+b] = u_mem.mem[i][8*b+:8];
    end
    repeat (5) @(negedge clk);
    rst_n = 1'b1;
    repeat (5) @(negedge clk);

    // With a fast memory, a word in nearly every cycle
    for (int unsigned i = 0; i < 2; i++) begin
      pick();
      to_mem = i[0];
      len    = 11'd512;
      move(cycles, failed);
      check(cycles < 160 && !failed, $sformatf("512 bytes in %0d cycles", cycles));
      if (to_mem) begin
        for (int unsigned k = 0; k < 512; k++) begin
          copy[mem_index(k)] = u_mem.mem[mem_index(k) / 4][8*(mem_index(k)%4)+:8];
        end
      end
    end

    for (int unsigned i = 0; i < 600; i++) begin
      if (i == 200) begin
        max_latency = 30;
        stall       = 1'b1;
      end
      pick();
      test_move(1'b0);
      test_desc();
      if (i % 50 == 0) compare_mem("after a move");
    end

    // One word fails, any of them.
    for (int unsigned i = 0; i < 100; i++) begin
      do pick(); while (len == '0);
      fail_addr = 30'((Base + mem_index($urandom_range(32'(len) - 1))) >> 2);
      err_en    = 1'b1;
      test_move(1'b1);
      err_en = 1'b0;
      pick();
      test_move(1'b0);
    end
    compare_mem("at the end");
    check(mem_errors == 0, "no rule of TL-UL broken");
    if (errors == 0) $display("PASS usb_ehci_mover_tb");
    else $display("FAIL usb_ehci_mover_tb: %0d errors", errors);
    $finish;
  end

  // A test that never ends
  initial begin
    #100ms;
    $display("FAIL usb_ehci_mover_tb: timeout");
    $finish;
  end

endmodule
