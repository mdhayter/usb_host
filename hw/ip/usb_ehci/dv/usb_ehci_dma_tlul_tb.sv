// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Unit test of usb_ehci_dma_tlul (run.sh): random bursts to a memory on TL-UL, fast and slow, with
// requests held up, error responses and wrong integrity, for three values of MaxReqs. The number
// of requests in flight must reach MaxReqs and not pass it. Prints PASS or FAIL.

module usb_ehci_dma_tlul_tb;
  import usb_ehci_pkg::*;

  localparam int unsigned NumDuts = 3;
  localparam int unsigned DutMaxReqs [NumDuts] = '{1, 4, 13};
  localparam int unsigned Words = 4096;

  logic clk;
  logic rst_n = 1'b0;
  initial begin
    clk = 1'b0;
    forever #5 clk = !clk;
  end

  logic [NumDuts-1:0] done = '0;
  int unsigned        dut_errors [NumDuts];

  for (genvar g = 0; g < NumDuts; g++) begin : gen_dut
    logic              req_valid, req_ready, wvalid, wready, rsp_valid, idle, err, intg_err;
    dma_req_t          req;
    dma_rsp_t          rsp;
    logic [31:0]       wdata, err_addr;
    logic [3:0]        wstrb;
    tlul_pkg::tl_h2d_t tl_h2d;
    tlul_pkg::tl_d2h_t tl_d2h;
    int unsigned       min_latency, max_latency, reads, writes, most, mem_errors;
    logic              stall, err_en, break_rsp, break_data;
    logic [31:2]       fail_addr;

    usb_ehci_dma_tlul #(
      .MaxReqs(DutMaxReqs[g])
    ) u_dut (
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
      .break_rsp_i  (break_rsp),
      .break_data_i (break_data),
      .reads_o      (reads),
      .writes_o     (writes),
      .most_o       (most),
      .errors_o     (mem_errors)
    );

    usb_ehci_dma_test #(
      .Words(Words)
    ) u_test (
      .clk_i      (clk),
      .req_valid_o(req_valid),
      .req_ready_i(req_ready),
      .req_o      (req),
      .wvalid_o   (wvalid),
      .wready_i   (wready),
      .wdata_o    (wdata),
      .wstrb_o    (wstrb),
      .rsp_valid_i(rsp_valid),
      .rsp_i      (rsp),
      .idle_i     (idle),
      .err_i      (err),
      .err_addr_i (err_addr)
    );

    initial begin
      int unsigned start;
      min_latency = 1;
      max_latency = 1;
      stall       = 1'b0;
      err_en      = 1'b0;
      break_rsp   = 1'b0;
      break_data  = 1'b0;
      fail_addr   = '0;
      for (int unsigned i = 0; i < Words; i++) begin
        u_mem.mem[i]   = $urandom;
        u_test.copy[i] = u_mem.mem[i];
      end
      while (!rst_n) @(negedge clk);
      u_test.run(300, 50);
      // Reads one after another. With enough of them in flight there is a word in every cycle.
      start = u_mem.now;
      for (int unsigned i = 0; i < 20; i++) u_test.send(1'b0, 12'(16 * i), 16);
      u_test.finish();
      u_test.check(DutMaxReqs[g] < 4 || u_mem.now - start < 330,
                   $sformatf("320 words in %0d cycles", u_mem.now - start));
      // With a long latency MaxReqs of them share it.
      min_latency = 20;
      max_latency = 20;
      start       = u_mem.now;
      for (int unsigned i = 0; i < 20; i++) u_test.send(1'b0, 12'(16 * i), 16);
      u_test.finish();
      // 1 cycle more, in which the memory gives its answer
      u_test.check((u_mem.now - start) * DutMaxReqs[g] < 320 * 22 + 200 * DutMaxReqs[g],
                   $sformatf("320 words in %0d cycles", u_mem.now - start));
      u_test.check(most == DutMaxReqs[g], $sformatf("%0d requests in flight", most));
      max_latency = 60;
      stall       = 1'b1;
      u_test.run(300, 50);
      // Errors: the word that fails keeps its value.
      min_latency = 1;
      max_latency = 10;
      for (int unsigned i = 0; i < 20; i++) begin
        u_test.fail_index = 12'($urandom_range(1008, 16));
        u_test.fail_en    = 1'b1;
        fail_addr         = 30'h400_0000 + 30'(u_test.fail_index);
        err_en            = 1'b1;
        u_test.failures   = 0;
        u_test.send(1'b0, u_test.fail_index - 12'($urandom_range(15)), 16);
        u_test.send(1'b0, u_test.fail_index + 12'd1, 4);
        u_test.send(1'b1, u_test.fail_index - 12'($urandom_range(15)), 16);
        u_test.send(1'b1, u_test.fail_index + 12'd1, 4);
        u_test.finish();
        u_test.check(u_test.failures == 2, "each failure once");
        u_test.fail_en = 1'b0;
        err_en         = 1'b0;
      end
      for (int unsigned i = 0; i < Words; i++) begin
        u_test.check(u_mem.mem[i] == u_test.copy[i], $sformatf("word %0d of the memory", i));
      end
      u_test.check(mem_errors == 0 && !intg_err, "integrity");
      u_test.check(most == DutMaxReqs[g] && reads > 1000 && writes > 1000, "enough of each");
      // A response with wrong integrity, or data with it, fails and is reported for ever after.
      u_test.fail_index = 12'd100;
      u_test.fail_en    = 1'b1;
      break_rsp         = (g != 0);
      break_data        = (g == 0);
      u_test.send(1'b0, 12'd100, 1);
      u_test.finish();
      break_rsp  = 1'b0;
      break_data = 1'b0;
      repeat (5) @(negedge clk);
      u_test.check(intg_err, "wrong integrity");
      dut_errors[g] = u_test.errors;
      done[g]       = 1'b1;
    end
  end

  initial begin
    int unsigned errors;
    repeat (5) @(negedge clk);
    rst_n = 1'b1;
    while (done != '1) @(negedge clk);
    errors = 0;
    foreach (dut_errors[i]) errors += dut_errors[i];
    if (errors == 0) $display("PASS usb_ehci_dma_tlul_tb");
    else $display("FAIL usb_ehci_dma_tlul_tb: %0d errors", errors);
    $finish;
  end

  // A test that never ends
  initial begin
    #5ms;
    $display("FAIL usb_ehci_dma_tlul_tb: timeout");
    $finish;
  end

endmodule
