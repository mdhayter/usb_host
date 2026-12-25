// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// The part of the tests of the DMA back-ends that doesn't depend on the bus: it sends random bursts
// one after another, without waiting for their answers, and checks each answer against its own copy
// of the memory. The test sets the bus's behaviour, calls run() and reads the results by
// hierarchical reference.

module usb_ehci_dma_test
  import usb_ehci_pkg::*;
#(
  parameter int unsigned Words = 16384,
  parameter logic [31:0] Base  = 32'h1000_0000,
  // Words that fail together, a power of two
  parameter int unsigned BeatWords = 1
) (
  input  logic        clk_i,

  output logic        req_valid_o,
  input  logic        req_ready_i,
  output dma_req_t    req_o,
  output logic        wvalid_o,
  input  logic        wready_i,
  output logic [31:0] wdata_o,
  output logic [3:0]  wstrb_o,
  input  logic        rsp_valid_i,
  input  dma_rsp_t    rsp_i,
  input  logic        idle_i,
  input  logic        err_i,
  input  logic [31:0] err_addr_i
);

  localparam int unsigned AddrWidth = $clog2(Words);

  logic [31:0] copy [Words];  // what the memory should have
  int unsigned errors;

  // The word that fails, if fail_en, with the others of its beat
  logic                 fail_en;
  logic [AddrWidth-1:0] fail_index;

  // Bursts that wait for their answer
  dma_req_t    waiting [$];
  // What a read should find, for each of its words
  logic [31:0] expected [$];
  int unsigned accepted;      // bursts that the DUT has and hasn't answered
  // Words of the writes that are not sent yet
  logic [35:0] wwords [$];
  int unsigned word_pos;
  int unsigned failures;      // that err_i reported

  function automatic logic same_beat(logic [AddrWidth-1:0] a, logic [AddrWidth-1:0] b);
    return 32'(a) / BeatWords == 32'(b) / BeatWords;
  endfunction

  function automatic logic word_fails(logic [AddrWidth-1:0] index);
    return fail_en && same_beat(index, fail_index);
  endfunction

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors = errors + 1;
      if (errors < 20) $display("ERROR at %0t: %m: %s", $time, what);
    end
  endtask

  initial begin
    req_valid_o   = 1'b0;
    req_o         = '0;
    errors        = 0;
    fail_en       = 1'b0;
    fail_index    = '0;
    word_pos      = 0;
    accepted      = 0;
    failures      = 0;
  end

  // Write data, with a wait now and then. A word stays until it is taken.
  initial begin
    logic taken;
    wvalid_o = 1'b0;
    wdata_o  = '0;
    wstrb_o  = '0;
    forever begin
      @(posedge clk_i);
      taken = wvalid_o && wready_i;
      @(negedge clk_i);
      if (taken) wvalid_o = 1'b0;
      if (!wvalid_o && wwords.size() != 0 && $urandom_range(7) != 0) begin
        {wstrb_o, wdata_o} = wwords.pop_front();
        wvalid_o           = 1'b1;
      end
    end
  end

  // Answers
  initial begin
    dma_req_t             burst;
    logic [AddrWidth-1:0] index;
    logic                 fails;
    logic [31:0]          want;
    forever begin
      @(posedge clk_i);
      check(idle_i == (accepted == 0), "idle");
      if (req_valid_o && req_ready_i) accepted = accepted + 1;
      if (rsp_valid_i && rsp_i.last) accepted = accepted - 1;
      if (err_i) begin
        failures = failures + 1;
        // The address of the beat; for a write it may also be where the burst starts.
        index = err_addr_i[2+:AddrWidth];
        check((err_addr_i & ~32'(4 * Words - 4)) == Base && waiting.size() != 0 &&
              (word_fails(index) || (waiting[0].we && index < fail_index &&
                                     32'(index) + BeatWords > 32'(AddrWidth'(waiting[0].addr)))),
              "the failed address");
      end
      if (rsp_valid_i && waiting.size() == 0) begin
        check(1'b0, "an answer to nothing");
      end else if (rsp_valid_i) begin
        burst = waiting[0];
        index = AddrWidth'(burst.addr) + AddrWidth'(word_pos);
        if (burst.we) begin
          fails = 1'b0;
          for (int unsigned i = 0; i <= 32'(burst.len); i++) begin
            if (word_fails(index + AddrWidth'(i))) fails = 1'b1;
          end
          check(rsp_i.last && rsp_i.err == fails, "the answer to a write");
          void'(waiting.pop_front());
        end else begin
          fails = word_fails(index);
          check(rsp_i.last == (word_pos == 32'(burst.len)), "the last word of a read");
          check(rsp_i.err == fails, "the error of a read");
          want  = expected.pop_front();
          check(fails || rsp_i.data == want,
                $sformatf("word %0d of a read at 0x%x: 0x%x, not 0x%x", word_pos,
                          {burst.addr, 2'b00}, rsp_i.data, want));
          word_pos = word_pos + 1;
          if (rsp_i.last) begin
            word_pos = 0;
            void'(waiting.pop_front());
          end
        end
      end
    end
  end

  // One burst: its words are in copy at once, since the bus keeps the order.
  task automatic send(logic we, logic [AddrWidth-1:0] index, int unsigned words);
    logic [31:0] data;
    logic [3:0]  strb;
    @(negedge clk_i);
    req_o       = '{we: we, addr: Base[31:2] + 30'(index), len: 4'(words - 1)};
    req_valid_o = 1'b1;
    if (!we) begin
      for (int unsigned i = 0; i < words; i++) expected.push_back(copy[index + AddrWidth'(i)]);
    end
    waiting.push_back(req_o);
    if (we) begin
      for (int unsigned i = 0; i < words; i++) begin
        data = $urandom;
        strb = ($urandom_range(3) == 0) ? 4'($urandom) : '1;
        wwords.push_back({strb, data});
        for (int unsigned b = 0; b < 4; b++) begin
          if (strb[b] && !word_fails(index + AddrWidth'(i))) begin
            copy[index + AddrWidth'(i)][8*b+:8] = data[8*b+:8];
          end
        end
      end
    end
    do begin
      @(posedge clk_i);
    end while (!req_ready_i);
    @(negedge clk_i);
    req_valid_o = 1'b0;
  endtask

  // Waits for the answers.
  task automatic finish();
    int unsigned waited;
    waited = 0;
    while (!(idle_i && waiting.size() == 0) && waited < 20_000) begin
      @(negedge clk_i);
      waited = waited + 1;
    end
    check(idle_i && waiting.size() == 0 && wwords.size() == 0, "idle in the end");
  endtask

  // Bursts anywhere in the memory, also across a page of 4 KiB
  task automatic run(int unsigned bursts, int unsigned percent_writes);
    int unsigned          words;
    logic [AddrWidth-1:0] index;
    for (int unsigned i = 0; i < bursts; i++) begin
      words = $urandom_range(16, 1);
      index = AddrWidth'($urandom);
      if ($urandom_range(3) == 0) index[9:0] = 10'(1024 - $urandom_range(words, 1));
      if (32'(index) + words > Words) index = AddrWidth'(Words - words);
      send($urandom_range(99) < percent_writes, index, words);
      if ($urandom_range(3) == 0) repeat ($urandom_range(20)) @(negedge clk_i);
    end
    finish();
  endtask

endmodule
