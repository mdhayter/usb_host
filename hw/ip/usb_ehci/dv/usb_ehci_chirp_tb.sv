// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Compares usb_ehci_chirp with the module it was rewritten from, the imported usb_hs_chirp
// (run.sh). Both get the same random inputs, and every output must be equal in every cycle outside
// reset. Two pairs of modules run side by side: one that takes a short K for a device's chirp, to
// see many chirps, and one with the default length. The reset of the original leaves some registers
// as they are, where ours clears all of them: at the end of each reset the test gives the originals
// their power-up values.
// Prints PASS or FAIL.

module usb_ehci_chirp_tb;

  localparam int unsigned NumCycles = 4_000_000;
  localparam int unsigned NumPairs = 2;

  logic        clk;
  // verilator lint_off SYNCASYNCNET
  logic        rst_n = 1'b0;  // asynchronous in ours, synchronous in the reference
  // verilator lint_on SYNCASYNCNET
  logic        arm = 1'b0;
  logic [1:0]  line_state = '0;
  logic [15:0] segment_cycles = 16'd4;
  logic [2:0]  min_pairs = 3'd3;
  logic        tx_ack = 1'b0;
  logic        tx_done = 1'b0;
  logic        tx_abort = 1'b0;

  typedef struct packed {
    logic       tx_valid;
    logic [7:0] tx_data;
    logic       tx_last;
    logic [7:0] fires;
    logic       k_seen;
    logic       aborted;
    logic       busy;
  } outputs_t;

  outputs_t [NumPairs-1:0] ours, reference;

  logic power_up = 1'b0;  // rises at the end of a reset

  initial begin
    clk = 1'b0;
    forever #5 clk = !clk;
  end

  for (genvar i = 0; i < NumPairs; i++) begin : gen_pairs
    localparam logic [15:0] MinKCycles = (i == 0) ? 16'd12 : 16'd1860;

    usb_ehci_chirp #(
      .MinKCycles(MinKCycles)
    ) u_dut (
      .clk_i           (clk),
      .rst_ni          (rst_n),
      .arm_i           (arm),
      .line_state_i    (line_state),
      .segment_cycles_i(segment_cycles),
      .min_pairs_i     (min_pairs),
      .tx_valid_o      (ours[i].tx_valid),
      .tx_data_o       (ours[i].tx_data),
      .tx_last_o       (ours[i].tx_last),
      .tx_ack_i        (tx_ack),
      .tx_done_i       (tx_done),
      .tx_abort_i      (tx_abort),
      .fires_o         (ours[i].fires),
      .k_seen_o        (ours[i].k_seen),
      .aborted_o       (ours[i].aborted),
      .busy_o          (ours[i].busy)
    );

    usb_hs_chirp #(
      .K_MIN(MinKCycles)
    ) u_reference (
      .clk      (clk),
      .rst      (!rst_n),
      .arm      (arm),
      .linestate(line_state),
      .seg_len  (segment_cycles),
      .min_pairs(min_pairs),
      .tx_valid (reference[i].tx_valid),
      .tx_data  (reference[i].tx_data),
      .tx_last  (reference[i].tx_last),
      .tx_ack   (tx_ack),
      .tx_done  (tx_done),
      .tx_abort (tx_abort),
      .fires    (reference[i].fires),
      .k_seen   (reference[i].k_seen),
      .aborted  (reference[i].aborted),
      .busy     (reference[i].busy)
    );

    // The registers that the original's reset leaves as they are, at their power-up values.
    always @(posedge power_up) begin
      u_reference.seg_cnt <= '0;
      u_reference.phase_j <= 1'b0;
      u_reference.pairs   <= '0;
      u_reference.arm_d   <= 1'b0;
      u_reference.fires   <= '0;
      u_reference.aborted <= 1'b0;
    end
  end

  // True once in n calls on average.
  function automatic logic one_in(int unsigned n);
    return $urandom_range(n - 1) == 0;
  endfunction

  initial begin
    int unsigned errors, compared, resets;
    int unsigned fired[NumPairs], ended[NumPairs], aborts[NumPairs];
    int unsigned long_chirps;    // of 8 pairs and more
    int unsigned wraps;          // K of more than 65536 cycles
    int unsigned line_left;      // cycles until the line state changes
    int unsigned abort_in;       // mean cycles between aborts
    int unsigned done_in;        // mean cycles until the end of a packet
    int unsigned late_aborts;    // aborts after the last byte
    logic very_long;
    outputs_t [NumPairs-1:0] last;

    abort_in = 100;
    done_in = 8;
    for (int unsigned cycle = 0; cycle < NumCycles; cycle++) begin
      @(negedge clk);
      // Every 10,000 cycles another kind of traffic: segments from 1 cycle, and aborts from often
      // to hardly ever, and packets that end at once or late.
      if (cycle % 10_000 == 0) begin
        segment_cycles = one_in(4) ? 16'($urandom_range(400, 1)) : 16'($urandom_range(8, 1));
        min_pairs = 3'($urandom);
        abort_in = 1 << $urandom_range(16, 4);
        done_in = 1 << $urandom_range(8, 1);
      end
      power_up = (cycle >= 4) && !rst_n && one_in(2);
      // No reset in a very long K, which would hardly ever reach its end.
      rst_n = power_up || (rst_n && (very_long || !one_in(20_000)));

      if (line_left == 0) begin
        line_state = one_in(2) ? 2'b10 : 2'($urandom);
        very_long  = 1'b0;
        case ($urandom_range(3))
          0:       line_left = $urandom_range(3);
          1:       line_left = $urandom_range(14, 10);      // around the short K
          2:       line_left = $urandom_range(1865, 1855);  // around the default
          default: line_left = $urandom_range(100);
        endcase
        // A K so long that a counter of 16 bits would wrap to a short one.
        if (one_in(400)) begin
          line_state = 2'b10;
          line_left  = 66_000;
          very_long  = 1'b1;
          wraps++;
        end
      end else begin
        line_left--;
      end
      arm      = arm ? !one_in(1000) : one_in(50);
      tx_ack   = !one_in(4);
      tx_done  = one_in(done_in);
      tx_abort = one_in(abort_in) || (gen_pairs[0].u_reference.st == 2'd3 && one_in(50));

      // Let the outputs follow the inputs, and compare before the rising edge.
      #4;
      if (!rst_n) begin
        resets++;
      end else begin
        compared++;
        if (ours != reference) begin
          errors++;
          if (errors <= 10) begin
            // The digits are the outputs in the order of outputs_t, the default length's first.
            $display("ERROR: cycle %0d: outputs 0x%h, expected 0x%h", cycle, ours, reference);
          end
        end
        for (int unsigned i = 0; i < NumPairs; i++) begin
          if (reference[i].fires != last[i].fires) fired[i]++;
          if (reference[i].tx_last && tx_ack && !tx_abort) ended[i]++;
          if (reference[i].aborted && !last[i].aborted) aborts[i]++;
        end
        if (gen_pairs[0].u_reference.st == 2'd3 && tx_abort && !tx_done) late_aborts++;
        if (reference[0].tx_last && tx_ack && gen_pairs[0].u_reference.pairs == 3'd7) long_chirps++;
      end
      last = reference;
    end

    $display("%0d cycles compared, %0d in reset; %0d chirps of 8 pairs and more, %0d very long K",
             compared, resets, long_chirps, wraps);
    // The comparison is worth something only if all of this happened, many times.
    for (int unsigned i = 0; i < NumPairs; i++) begin
      $display("pair %0d: %0d chirps, %0d ended, %0d aborted", i, fired[i], ended[i], aborts[i]);
      if (fired[i] < 200 || ended[i] < 50 || aborts[i] < 50) begin
        $display("ERROR: the inputs did not exercise the module");
        errors++;
      end
    end
    if (resets < 100 || long_chirps < 50 || wraps < 5 || late_aborts < 10) begin
      $display("ERROR: the inputs did not exercise the module");
      errors++;
    end
    if (errors == 0) $display("PASS usb_ehci_chirp_tb");
    else $display("FAIL usb_ehci_chirp_tb: %0d errors", errors);
    $finish;
  end

endmodule
