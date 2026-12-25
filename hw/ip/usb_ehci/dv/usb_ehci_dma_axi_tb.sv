// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Unit test of usb_ehci_dma_axi (run.sh): random bursts to a memory on AXI4, fast and slow, with
// each channel held up, bursts across a page, and error responses, for three data widths. The
// memory checks the rules of AXI4. Prints PASS or FAIL.

module usb_ehci_dma_axi_tb;
  import usb_ehci_pkg::*;

  localparam int unsigned NumDuts = 3;
  localparam int unsigned DutWidth [NumDuts] = '{32, 64, 128};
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
    localparam int unsigned Width = DutWidth[g];
    localparam int unsigned BeatWords = Width / 32;

    logic               req_valid, req_ready, wvalid, wready, rsp_valid, idle, err;
    dma_req_t           req;
    dma_rsp_t           rsp;
    logic [31:0]        wdata, err_addr;
    logic [3:0]         wstrb;
    logic               axi_awvalid, axi_awready, axi_wvalid, axi_wready, axi_wlast;
    logic               axi_bvalid, axi_bready, axi_arvalid, axi_arready;
    logic               axi_rvalid, axi_rready, axi_rlast;
    logic [31:0]        axi_awaddr, axi_araddr;
    logic [7:0]         axi_awlen, axi_arlen;
    logic [2:0]         axi_awsize, axi_arsize, axi_awprot, axi_arprot;
    logic [1:0]         axi_awburst, axi_arburst, axi_bresp, axi_rresp;
    logic [3:0]         axi_awcache, axi_arcache;
    logic [Width-1:0]   axi_wdata, axi_rdata;
    logic [Width/8-1:0] axi_wstrb;
    int unsigned        min_latency, max_latency, reads, writes, mem_errors;
    logic               stall, err_en;
    logic [31:2]        fail_addr;

    usb_ehci_dma_axi #(
      .DataWidth(Width)
    ) u_dut (
      .clk_i        (clk),
      .rst_ni       (rst_n),
      .req_valid_i  (req_valid),
      .req_ready_o  (req_ready),
      .req_i        (req),
      .wvalid_i     (wvalid),
      .wready_o     (wready),
      .wdata_i      (wdata),
      .wstrb_i      (wstrb),
      .rsp_valid_o  (rsp_valid),
      .rsp_o        (rsp),
      .idle_o       (idle),
      .err_o        (err),
      .err_addr_o   (err_addr),
      .axi_awvalid_o(axi_awvalid),
      .axi_awready_i(axi_awready),
      .axi_awaddr_o (axi_awaddr),
      .axi_awlen_o  (axi_awlen),
      .axi_awsize_o (axi_awsize),
      .axi_awburst_o(axi_awburst),
      .axi_awcache_o(axi_awcache),
      .axi_awprot_o (axi_awprot),
      .axi_wvalid_o (axi_wvalid),
      .axi_wready_i (axi_wready),
      .axi_wdata_o  (axi_wdata),
      .axi_wstrb_o  (axi_wstrb),
      .axi_wlast_o  (axi_wlast),
      .axi_bvalid_i (axi_bvalid),
      .axi_bready_o (axi_bready),
      .axi_bresp_i  (axi_bresp),
      .axi_arvalid_o(axi_arvalid),
      .axi_arready_i(axi_arready),
      .axi_araddr_o (axi_araddr),
      .axi_arlen_o  (axi_arlen),
      .axi_arsize_o (axi_arsize),
      .axi_arburst_o(axi_arburst),
      .axi_arcache_o(axi_arcache),
      .axi_arprot_o (axi_arprot),
      .axi_rvalid_i (axi_rvalid),
      .axi_rready_o (axi_rready),
      .axi_rdata_i  (axi_rdata),
      .axi_rresp_i  (axi_rresp),
      .axi_rlast_i  (axi_rlast)
    );

    usb_ehci_axi_mem #(
      .Words    (Words),
      .DataWidth(Width)
    ) u_mem (
      .clk_i        (clk),
      .rst_ni       (rst_n),
      .axi_awvalid_i(axi_awvalid),
      .axi_awready_o(axi_awready),
      .axi_awaddr_i (axi_awaddr),
      .axi_awlen_i  (axi_awlen),
      .axi_awsize_i (axi_awsize),
      .axi_awburst_i(axi_awburst),
      .axi_awcache_i(axi_awcache),
      .axi_awprot_i (axi_awprot),
      .axi_wvalid_i (axi_wvalid),
      .axi_wready_o (axi_wready),
      .axi_wdata_i  (axi_wdata),
      .axi_wstrb_i  (axi_wstrb),
      .axi_wlast_i  (axi_wlast),
      .axi_bvalid_o (axi_bvalid),
      .axi_bready_i (axi_bready),
      .axi_bresp_o  (axi_bresp),
      .axi_arvalid_i(axi_arvalid),
      .axi_arready_o(axi_arready),
      .axi_araddr_i (axi_araddr),
      .axi_arlen_i  (axi_arlen),
      .axi_arsize_i (axi_arsize),
      .axi_arburst_i(axi_arburst),
      .axi_arcache_i(axi_arcache),
      .axi_arprot_i (axi_arprot),
      .axi_rvalid_o (axi_rvalid),
      .axi_rready_i (axi_rready),
      .axi_rdata_o  (axi_rdata),
      .axi_rresp_o  (axi_rresp),
      .axi_rlast_o  (axi_rlast),
      .min_latency_i(min_latency),
      .max_latency_i(max_latency),
      .stall_i      (stall),
      .err_en_i     (err_en),
      .err_addr_i   (fail_addr),
      .reads_o      (reads),
      .writes_o     (writes),
      .errors_o     (mem_errors)
    );

    usb_ehci_dma_test #(
      .Words    (Words),
      .BeatWords(BeatWords)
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
      fail_addr   = '0;
      for (int unsigned i = 0; i < Words; i++) begin
        u_mem.mem[i]   = $urandom;
        u_test.copy[i] = u_mem.mem[i];
      end
      while (!rst_n) @(negedge clk);
      u_test.run(300, 50);
      // Reads one after another: the latency counts once for each burst.
      min_latency = 50;
      max_latency = 50;
      start       = u_mem.now;
      for (int unsigned i = 0; i < 20; i++) u_test.send(1'b0, 12'(16 * i), 16);
      u_test.finish();
      u_test.check(u_mem.now - start < 20 * (16 + 50 + 6),
                   $sformatf("320 words in %0d cycles", u_mem.now - start));
      min_latency = 1;
      max_latency = 60;
      stall       = 1'b1;
      u_test.run(500, 50);
      // Errors: the beat that fails keeps its value.
      max_latency = 10;
      for (int unsigned i = 0; i < 40; i++) begin
        // Each second one is next to the start of a page.
        u_test.fail_index = i[0] ? 12'(1016 + $urandom_range(15)) : 12'($urandom_range(1000, 16));
        u_test.fail_en    = 1'b1;
        fail_addr         = 30'h400_0000 + 30'(u_test.fail_index);
        err_en            = 1'b1;
        u_test.failures   = 0;
        u_test.send(1'b0, u_test.fail_index - 12'($urandom_range(15)), 16);
        u_test.send(1'b0, u_test.fail_index + 12'(BeatWords), 4);
        u_test.send(1'b1, u_test.fail_index - 12'($urandom_range(15)), 16);
        u_test.send(1'b1, u_test.fail_index + 12'(BeatWords), 4);
        u_test.finish();
        u_test.check(u_test.failures == 2, "each failure once");
        u_test.fail_en = 1'b0;
        err_en         = 1'b0;
      end
      for (int unsigned i = 0; i < Words; i++) begin
        u_test.check(u_mem.mem[i] == u_test.copy[i], $sformatf("word %0d of the memory", i));
      end
      u_test.check(mem_errors == 0, "no rule broken");
      u_test.check(reads > 400 && writes > 400, "enough of each");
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
    if (errors == 0) $display("PASS usb_ehci_dma_axi_tb");
    else $display("FAIL usb_ehci_dma_axi_tb: %0d errors", errors);
    $finish;
  end

  // A test that never ends
  initial begin
    #5ms;
    $display("FAIL usb_ehci_dma_axi_tb: timeout");
    $finish;
  end

endmodule
