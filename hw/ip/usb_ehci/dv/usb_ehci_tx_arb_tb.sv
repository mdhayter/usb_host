// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Compares usb_ehci_tx_arb with the module it was rewritten from, the imported usb_tx_mux
// (run.sh). Both get the same random inputs, and every output must be equal in every cycle, except
// during a reset, which is asynchronous in one and synchronous in the other. The inputs don't keep
// to the link's protocol, so the comparison also covers what the link never does.
// Prints PASS or FAIL.

module usb_ehci_tx_arb_tb;

  localparam int unsigned NumCycles = 200_000;

  logic            clk;
  // verilator lint_off SYNCASYNCNET
  logic            rst_n = 1'b0;  // asynchronous in ours, synchronous in the reference
  // verilator lint_on SYNCASYNCNET
  logic [2:0]      src_valid = '0;
  logic [2:0][7:0] src_data = '0;
  logic [2:0]      src_last = '0;
  logic            tx_ack = 1'b0;
  logic            tx_done = 1'b0;
  logic            tx_abort = 1'b0;

  typedef struct packed {
    logic [2:0] src_ack;
    logic [2:0] src_done;
    logic [2:0] src_abort;
    logic       tx_valid;
    logic [7:0] tx_data;
    logic       tx_last;
  } outputs_t;

  outputs_t ours, reference;

  initial begin
    clk = 1'b0;
    forever #5 clk = !clk;
  end

  usb_ehci_tx_arb u_dut (
    .clk_i      (clk),
    .rst_ni     (rst_n),
    .src_valid_i(src_valid),
    .src_data_i (src_data),
    .src_last_i (src_last),
    .src_ack_o  (ours.src_ack),
    .src_done_o (ours.src_done),
    .src_abort_o(ours.src_abort),
    .tx_valid_o (ours.tx_valid),
    .tx_data_o  (ours.tx_data),
    .tx_last_o  (ours.tx_last),
    .tx_ack_i   (tx_ack),
    .tx_done_i  (tx_done),
    .tx_abort_i (tx_abort)
  );

  usb_tx_mux u_reference (
    .clk     (clk),
    .rst     (!rst_n),
    .s_valid (src_valid),
    .s_data  (src_data),
    .s_last  (src_last),
    .s_ack   (reference.src_ack),
    .s_done  (reference.src_done),
    .s_abort (reference.src_abort),
    .tx_valid(reference.tx_valid),
    .tx_data (reference.tx_data),
    .tx_last (reference.tx_last),
    .tx_ack  (tx_ack),
    .tx_done (tx_done),
    .tx_abort(tx_abort)
  );

  // True once in n calls on average.
  function automatic logic one_in(int unsigned n);
    return $urandom_range(n - 1) == 0;
  endfunction

  initial begin
    int unsigned errors, compared, resets;
    int unsigned done_seen[3], abort_seen[3];

    for (int unsigned cycle = 0; cycle < NumCycles; cycle++) begin
      @(negedge clk);
      rst_n = (cycle >= 4) && !one_in(200);
      for (int unsigned i = 0; i < 3; i++) begin
        src_valid[i] = one_in(3);
        src_data[i]  = 8'($urandom);
        src_last[i]  = one_in(2);
      end
      tx_ack   = one_in(2);
      tx_done  = one_in(8);
      tx_abort = one_in(16);

      // Let the outputs follow the inputs, and compare before the rising edge.
      #4;
      if (!rst_n) begin
        resets++;
      end else begin
        compared++;
        if (ours != reference) begin
          errors++;
          if (errors <= 10) begin
            // The bits are in the order of outputs_t.
            $display("ERROR: cycle %0d: outputs 0b%b, expected 0b%b", cycle, ours, reference);
          end
        end
        for (int unsigned i = 0; i < 3; i++) begin
          if (reference.src_done[i]) done_seen[i]++;
          if (reference.src_abort[i]) abort_seen[i]++;
        end
      end
    end

    // The comparison is worth something only if every source has owned the port, many times.
    for (int unsigned i = 0; i < 3; i++) begin
      if (done_seen[i] < 100 || abort_seen[i] < 100) begin
        $display("ERROR: source %0d: only %0d packets done and %0d aborted", i, done_seen[i],
                 abort_seen[i]);
        errors++;
      end
    end
    if (resets < 100) begin
      $display("ERROR: only %0d cycles in reset", resets);
      errors++;
    end

    $display("%0d cycles compared, %0d in reset", compared, resets);
    if (errors == 0) $display("PASS usb_ehci_tx_arb_tb");
    else $display("FAIL usb_ehci_tx_arb_tb: %0d errors", errors);
    $finish;
  end

endmodule
