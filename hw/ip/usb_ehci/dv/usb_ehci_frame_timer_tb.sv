// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Compares usb_ehci_frame_timer with the module it was rewritten from, the imported usb_sof
// (run.sh). Both get the same random inputs, and every output must be equal in every cycle outside
// reset. The reset of the original leaves some registers as they are, where ours clears all of
// them: at the end of each reset the test gives the original its power-up values.
// Prints PASS or FAIL.

module usb_ehci_frame_timer_tb;

  localparam int unsigned NumCycles = 3_000_000;

  logic        clk;
  // verilator lint_off SYNCASYNCNET
  logic        rst_n = 1'b0;  // asynchronous in ours, synchronous in the reference
  // verilator lint_on SYNCASYNCNET
  logic        en = 1'b0;
  logic        frame_load = 1'b0;
  logic [10:0] frame_init = '0;
  logic [15:0] uframe_cycles = 16'd20;
  logic        tx_ack = 1'b0;
  logic        tx_done = 1'b0;
  logic        tx_abort = 1'b0;

  typedef struct packed {
    logic        tx_valid;
    logic [7:0]  tx_data;
    logic        tx_last;
    logic [10:0] frame;
    logic [2:0]  uframe;
    logic        sof_pulse;
    logic [15:0] uf_timer;
    logic [15:0] sent;
    logic [15:0] missed;
  } outputs_t;

  outputs_t ours, reference;

  initial begin
    clk = 1'b0;
    forever #5 clk = !clk;
  end

  usb_ehci_frame_timer u_dut (
    .clk_i          (clk),
    .rst_ni         (rst_n),
    .en_i           (en),
    .frame_load_i   (frame_load),
    .frame_init_i   (frame_init),
    .uframe_cycles_i(uframe_cycles),
    .tx_valid_o     (ours.tx_valid),
    .tx_data_o      (ours.tx_data),
    .tx_last_o      (ours.tx_last),
    .tx_ack_i       (tx_ack),
    .tx_done_i      (tx_done),
    .tx_abort_i     (tx_abort),
    .frame_o        (ours.frame),
    .uframe_o       (ours.uframe),
    .sof_pulse_o    (ours.sof_pulse),
    .uf_timer_o     (ours.uf_timer),
    .sent_o         (ours.sent),
    .missed_o       (ours.missed)
  );

  usb_sof u_reference (
    .clk       (clk),
    .rst       (!rst_n),
    .en        (en),
    .frame_load(frame_load),
    .frame_init(frame_init),
    .uframe_cyc(uframe_cycles),
    .tx_valid  (reference.tx_valid),
    .tx_data   (reference.tx_data),
    .tx_last   (reference.tx_last),
    .tx_ack    (tx_ack),
    .tx_done   (tx_done),
    .tx_abort  (tx_abort),
    .frame     (reference.frame),
    .uframe    (reference.uframe),
    .sof_pulse (reference.sof_pulse),
    .uf_timer  (reference.uf_timer),
    .sent      (reference.sent),
    .missed    (reference.missed)
  );

  // The registers that the original's reset leaves as they are, at their power-up values.
  task automatic power_up_reference();
    u_reference.frame  <= '0;
    u_reference.uframe <= '0;
    u_reference.sent   <= '0;
    u_reference.missed <= '0;
    u_reference.en_d   <= 1'b0;
  endtask

  // True once in n calls on average.
  function automatic logic one_in(int unsigned n);
    return $urandom_range(n - 1) == 0;
  endfunction

  initial begin
    int unsigned errors, compared, resets, sofs, resent, missed, frames, full;
    int unsigned glitch;  // one in this many cycles has a link response out of order
    logic was_rst_n;
    logic [10:0] last_frame;
    logic [15:0] last_missed;

    glitch = 4;
    for (int unsigned cycle = 0; cycle < NumCycles; cycle++) begin
      @(negedge clk);
      // Every 10,000 cycles another kind of traffic: from a link that keeps to the protocol to
      // random answers, and microframes from shorter than a packet to the real length.
      if (cycle % 10_000 == 0) begin
        glitch = 1 << $urandom_range(12, 1);
        case ($urandom_range(3))
          0:       uframe_cycles = 16'($urandom_range(20));
          1:       uframe_cycles = 16'($urandom_range(300, 20));
          default: uframe_cycles = 16'd7500;
        endcase
      end
      was_rst_n = rst_n;
      rst_n = (cycle >= 4) && !(rst_n ? one_in(20_000) : one_in(2));
      if (rst_n && !was_rst_n) power_up_reference();

      en         = en ? !one_in(5000) : one_in(20);
      frame_load = one_in(3000);
      frame_init = one_in(4) ? 11'h7ff : 11'($urandom);
      tx_ack     = (reference.tx_valid && one_in(3)) || one_in(glitch);
      tx_done    = one_in(6) && ((u_reference.idx == 2'd3) || one_in(glitch));
      tx_abort   = one_in(40) && ((u_reference.idx != 2'd0) || one_in(glitch));

      // Let the outputs follow the inputs, and compare before the rising edge.
      #4;
      if (!rst_n) begin
        resets++;
      end else begin
        compared++;
        if (ours != reference) begin
          errors++;
          if (errors <= 10) begin
            // The digits are the outputs in the order of outputs_t.
            $display("ERROR: cycle %0d: outputs 0x%h, expected 0x%h", cycle, ours, reference);
          end
        end
        if (reference.sof_pulse) sofs++;
        if (reference.frame != last_frame) frames++;
        if (u_reference.active && tx_abort && !tx_done && en) resent++;
        if (reference.missed != last_missed) missed++;
        if (reference.uf_timer == 16'd7499) full++;
      end
      last_frame = reference.frame;
      last_missed = reference.missed;
    end

    $display("%0d cycles compared, %0d in reset; %0d SOFs, %0d sent again, %0d missed",
             compared, resets, sofs, resent, missed);
    $display("%0d frame numbers, %0d microframes of 7500 cycles", frames, full);
    // The comparison is worth something only if all of this happened, many times.
    if (resets < 100 || sofs < 1000 || resent < 100 || missed < 100 || frames < 1000 ||
        full < 50) begin
      $display("ERROR: the inputs did not exercise the module");
      errors++;
    end
    if (errors == 0) $display("PASS usb_ehci_frame_timer_tb");
    else $display("FAIL usb_ehci_frame_timer_tb: %0d errors", errors);
    $finish;
  end

endmodule
