// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Compares usb_ehci_ulpi with the module it was rewritten from, the imported ulpi_link (run.sh).
// Both get the same random requests and a PHY that takes and gives back the bus, accepts and stalls
// at random: from one that hardly ever interrupts to one that always does, and one that stops
// answering. Every output must be equal in every cycle outside reset. The reset of the original
// leaves some registers as they are, where ours clears all of them: at the end of each reset the
// test gives the original its power-up values.
// Prints PASS or FAIL.

module usb_ehci_ulpi_tb;

  localparam int unsigned NumCycles = 4_000_000;

  // A state of the original
  localparam logic [2:0] RefReadWait = 3'd5;

  logic       clk;
  // verilator lint_off SYNCASYNCNET
  logic       rst_n = 1'b0;  // asynchronous in ours, synchronous in the reference
  // verilator lint_on SYNCASYNCNET
  logic       ulpi_dir = 1'b0;
  logic       ulpi_nxt = 1'b0;
  logic [7:0] ulpi_data = '0;
  logic       reg_req = 1'b0;
  logic       reg_we = 1'b0;
  logic [5:0] reg_addr = '0;
  logic [7:0] reg_wdata = '0;
  logic       tx_valid = 1'b0;
  logic [7:0] tx_data = '0;
  logic       tx_last = 1'b0;

  typedef struct packed {
    logic [7:0]  ulpi_data;
    logic        ulpi_data_oe;
    logic        ulpi_stp;
    logic        reg_done;
    logic [7:0]  reg_rdata;
    logic        tx_ack;
    logic        tx_done;
    logic        tx_abort;
    logic [7:0]  rx_cmd;
    logic        rx_cmd_valid;
    logic        rx_active;
    logic [7:0]  rx_data;
    logic        rx_valid;
    logic        rx_end;
    logic        rx_err;
    logic        busy;
    logic [15:0] dbg;
  } outputs_t;

  outputs_t ours, reference;

  initial begin
    clk = 1'b0;
    forever #5 clk = !clk;
  end

  usb_ehci_ulpi u_dut (
    .clk_i         (clk),
    .rst_ni        (rst_n),
    .ulpi_dir_i    (ulpi_dir),
    .ulpi_nxt_i    (ulpi_nxt),
    .ulpi_data_i   (ulpi_data),
    .ulpi_data_o   (ours.ulpi_data),
    .ulpi_data_oe_o(ours.ulpi_data_oe),
    .ulpi_stp_o    (ours.ulpi_stp),
    .reg_req_i     (reg_req),
    .reg_we_i      (reg_we),
    .reg_addr_i    (reg_addr),
    .reg_wdata_i   (reg_wdata),
    .reg_done_o    (ours.reg_done),
    .reg_rdata_o   (ours.reg_rdata),
    .tx_valid_i    (tx_valid),
    .tx_data_i     (tx_data),
    .tx_last_i     (tx_last),
    .tx_ack_o      (ours.tx_ack),
    .tx_done_o     (ours.tx_done),
    .tx_abort_o    (ours.tx_abort),
    .rx_cmd_o      (ours.rx_cmd),
    .rx_cmd_valid_o(ours.rx_cmd_valid),
    .rx_active_o   (ours.rx_active),
    .rx_data_o     (ours.rx_data),
    .rx_valid_o    (ours.rx_valid),
    .rx_end_o      (ours.rx_end),
    .rx_err_o      (ours.rx_err),
    .busy_o        (ours.busy),
    .dbg_o         (ours.dbg)
  );

  ulpi_link u_reference (
    .clk        (clk),
    .rst        (!rst_n),
    .dir_i      (ulpi_dir),
    .nxt_i      (ulpi_nxt),
    .data_i     (ulpi_data),
    .data_o     (reference.ulpi_data),
    .data_oe    (reference.ulpi_data_oe),
    .stp_o      (reference.ulpi_stp),
    .reg_req    (reg_req),
    .reg_we     (reg_we),
    .reg_addr   (reg_addr),
    .reg_wdata  (reg_wdata),
    .reg_done   (reference.reg_done),
    .reg_rdata  (reference.reg_rdata),
    .tx_valid   (tx_valid),
    .tx_data    (tx_data),
    .tx_last    (tx_last),
    .tx_ack     (reference.tx_ack),
    .tx_done    (reference.tx_done),
    .tx_abort   (reference.tx_abort),
    .rxcmd      (reference.rx_cmd),
    .rxcmd_valid(reference.rx_cmd_valid),
    .rx_active  (reference.rx_active),
    .rx_data    (reference.rx_data),
    .rx_valid   (reference.rx_valid),
    .rx_end     (reference.rx_end),
    .rx_err     (reference.rx_err),
    .busy       (reference.busy),
    .dbg        (reference.dbg)
  );

  // The registers that the original's reset leaves as they are and that can be seen before they are
  // next set, at their power-up values.
  task automatic power_up_reference();
    u_reference.data_q      <= '0;
    u_reference.dir_q       <= 1'b1;
    u_reference.nxt_q       <= 1'b0;
    u_reference.dir_qq      <= 1'b1;
    u_reference.reg_rdata   <= '0;
    u_reference.rxcmd       <= '0;
    u_reference.rx_data     <= '0;
    u_reference.wr_nxt2     <= 1'b0;
    u_reference.rx_pkts     <= '0;
    u_reference.rx_active_d <= 1'b0;
  endtask

  // True once in n calls on average.
  function automatic logic one_in(int unsigned n);
    return $urandom_range(n - 1) == 0;
  endfunction

  initial begin
    int unsigned errors, compared, resets;
    int unsigned reads, writes, packets, interrupted, given_up, received, rx_errors, read_retries;
    int unsigned take_in, give_in;  // mean cycles until the PHY takes the bus, and gives it back
    int unsigned stall_in;          // NXT is low once in this many cycles
    int unsigned last_in;           // mean length of a packet
    int unsigned dead_left;         // cycles that the PHY still answers nothing
    logic was_rst_n;
    logic [2:0] last_state;

    for (int unsigned cycle = 0; cycle < NumCycles; cycle++) begin
      @(negedge clk);
      // Every 2000 cycles another kind of traffic
      if (cycle % 2000 == 0) begin
        take_in   = 1 << $urandom_range(9, 1);
        give_in   = 1 << $urandom_range(5, 0);
        stall_in  = $urandom_range(6, 2);
        last_in   = 1 << $urandom_range(6, 0);
        dead_left = one_in(8) ? 2000 : 0;
      end
      was_rst_n = rst_n;
      rst_n = (cycle >= 4) && !(rst_n ? one_in(10_000) : one_in(2));
      if (rst_n && !was_rst_n) power_up_reference();

      reg_req   = one_in(40);
      reg_we    = one_in(2);
      reg_addr  = 6'($urandom);
      reg_wdata = 8'($urandom);
      tx_valid  = one_in(3);
      tx_data   = 8'($urandom);
      tx_last   = one_in(last_in);

      if (dead_left != 0) begin
        dead_left--;
        ulpi_dir = 1'b0;
        ulpi_nxt = one_in(300);
      end else begin
        if (ulpi_dir) begin
          ulpi_dir = !one_in(give_in);
        end else if (u_reference.st == RefReadWait) begin
          ulpi_dir = one_in(8);  // the answer to a read
        end else begin
          ulpi_dir = one_in(take_in);
        end
        ulpi_nxt = !one_in(stall_in);
        if (u_reference.st == RefReadWait) ulpi_nxt = one_in(6);
      end
      ulpi_data = 8'($urandom);

      // Let the outputs follow the inputs, and compare before the rising edge.
      #4;
      if (!rst_n) begin
        resets++;
      end else begin
        compared++;
        if (ours != reference) begin
          errors++;
          if (errors <= 10) begin
            $display("ERROR: cycle %0d: outputs %p", cycle, ours);
            $display("  expected %p", reference);
          end
        end
        if (reference.reg_done && u_reference.reg_pend_we) writes++;
        if (reference.reg_done && !u_reference.reg_pend_we) reads++;
        if (reference.tx_done) packets++;
        if (reference.tx_abort && reference.ulpi_stp) given_up++;
        if (reference.tx_abort && !reference.ulpi_stp) interrupted++;
        if (reference.rx_end) received++;
        if (reference.rx_end && reference.rx_err) rx_errors++;
        if (last_state == RefReadWait && u_reference.st == 3'd0 && !reference.reg_done) begin
          read_retries++;
        end
      end
      last_state = u_reference.st;
    end

    $display("%0d cycles compared, %0d in reset", compared, resets);
    $display("registers: %0d reads, %0d writes, %0d reads tried again", reads, writes,
             read_retries);
    $display("packets: %0d sent, %0d interrupted, %0d given up; %0d received, %0d with an error",
             packets, interrupted, given_up, received, rx_errors);
    // The comparison is worth something only if all of this happened, many times.
    if (resets < 100 || reads < 100 || writes < 100 || read_retries < 100 || packets < 100 ||
        interrupted < 100 || given_up < 100 || received < 100 || rx_errors < 100) begin
      $display("ERROR: the inputs did not exercise the module");
      errors++;
    end
    if (errors == 0) $display("PASS usb_ehci_ulpi_tb");
    else $display("FAIL usb_ehci_ulpi_tb: %0d errors", errors);
    $finish;
  end

endmodule
