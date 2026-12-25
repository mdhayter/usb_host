// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Unit test of usb_ehci_cdc (run.sh), with a bus clock from 30 to 250 MHz: transactions and results
// with both ends held up at random, the frame timer started, stopped and set through it, the state
// and events of a port, and a reset of the USB side alone. The timer is the real one, with short
// microframes. Prints PASS or FAIL.

module usb_ehci_cdc_tb;
  import usb_ehci_pkg::*;

  localparam int unsigned NumDuts = 4;
  localparam realtime BusPeriod [NumDuts] = '{33.3ns, 20.0ns, 10.1ns, 4.0ns};
  localparam realtime UsbPeriod = 16.666ns;
  localparam int unsigned UframeCycles = 1000;

  logic [NumDuts-1:0] done = '0;
  int unsigned        dut_errors [NumDuts];

  for (genvar g = 0; g < NumDuts; g++) begin : gen_dut
    logic        clk, clk_usb, rst_n, rst_usb_n, usb_active;
    int unsigned errors;

    initial begin
      clk = 1'b0;
      forever #(BusPeriod[g] / 2) clk = !clk;
    end
    initial begin
      clk_usb = 1'b0;
      forever #(UsbPeriod / 2) clk_usb = !clk_usb;
    end

    logic        xreq_valid, xreq_ready, xrsp_valid, xrsp_ready;
    xact_req_t   xreq, usb_xreq;
    xact_rsp_t   xrsp, usb_xrsp;
    logic        run, halted, frindex_we, uframe, rollover, tt_result;
    logic [13:0] frindex_w, frindex;
    port_ctrl_t  port_ctrl, usb_port_ctrl;
    logic        port_disable, conn_change, enable_change;
    port_state_t port_state, usb_port_state;
    logic        usb_xreq_valid, usb_xreq_ready, usb_xrsp_valid, usb_xrsp_ready;
    logic        usb_run, usb_halted, usb_frindex_we, usb_uframe, usb_port_disable;
    logic        usb_tt_result;
    logic        usb_conn_change, usb_enable_change;
    logic [13:0] usb_frindex_w, usb_frindex;

    usb_ehci_cdc u_dut (
      .clk_i              (clk),
      .rst_ni             (rst_n),
      .usb_active_i       (usb_active),
      .xreq_valid_i       (xreq_valid),
      .xreq_ready_o       (xreq_ready),
      .xreq_i             (xreq),
      .xrsp_valid_o       (xrsp_valid),
      .xrsp_ready_i       (xrsp_ready),
      .xrsp_o             (xrsp),
      .run_i              (run),
      .halted_o           (halted),
      .frindex_we_i       (frindex_we),
      .frindex_i          (frindex_w),
      .frindex_o          (frindex),
      .uframe_o           (uframe),
      .rollover_o         (rollover),
      .tt_result_o        (tt_result),
      .port_ctrl_i        (port_ctrl),
      .port_disable_i     (port_disable),
      .port_state_o       (port_state),
      .conn_change_o      (conn_change),
      .enable_change_o    (enable_change),
      .clk_usb_i          (clk_usb),
      .rst_usb_ni         (rst_usb_n),
      .usb_xreq_valid_o   (usb_xreq_valid),
      .usb_xreq_ready_i   (usb_xreq_ready),
      .usb_xreq_o         (usb_xreq),
      .usb_xrsp_valid_i   (usb_xrsp_valid),
      .usb_xrsp_ready_o   (usb_xrsp_ready),
      .usb_xrsp_i         (usb_xrsp),
      .usb_run_o          (usb_run),
      .usb_halted_i       (usb_halted),
      .usb_frindex_we_o   (usb_frindex_we),
      .usb_frindex_o      (usb_frindex_w),
      .usb_frindex_i      (usb_frindex),
      .usb_uframe_i       (usb_uframe),
      .usb_tt_result_i    (usb_tt_result),
      .usb_port_ctrl_o    (usb_port_ctrl),
      .usb_port_disable_o (usb_port_disable),
      .usb_port_state_i   (usb_port_state),
      .usb_conn_change_i  (usb_conn_change),
      .usb_enable_change_i(usb_enable_change)
    );

    logic [15:0] time_left, missed;
    logic        eof2;
    logic        sof_valid, sof_last;
    logic [7:0]  sof_data;
    usb_ehci_frame_timer #(
      .UframeCycles(13'(UframeCycles))
    ) u_timer (
      .clk_i         (clk_usb),
      .rst_ni        (rst_usb_n),
      .run_i         (usb_run),
      .halted_o      (usb_halted),
      .frindex_we_i  (usb_frindex_we),
      .frindex_i     (usb_frindex_w),
      .frindex_o     (usb_frindex),
      .uframe_start_o(usb_uframe),
      .sof_en_i      (1'b0),
      .speed_i       (SpeedHigh),
      .time_left_o   (time_left),
      .eof2_o        (eof2),
      .missed_o      (missed),
      .tx_valid_o    (sof_valid),
      .tx_data_o     (sof_data),
      .tx_last_o     (sof_last),
      .tx_ack_i      (1'b0),
      .tx_done_i     (1'b0),
      .tx_abort_i    (1'b0)
    );
    logic unused_timer;
    assign unused_timer = ^{time_left, eof2, missed, sof_valid, sof_data, sof_last};

    // As usb_ehci_reset makes it
    logic       active_usb, active_sync;
    logic [1:0] active_late;
    prim_flop_2sync #(
      .Width(1)
    ) u_active_usb (
      .clk_i (clk_usb),
      .rst_ni(rst_usb_n),
      .d_i   (1'b1),
      .q_o   (active_usb)
    );
    prim_flop_2sync #(
      .Width(1)
    ) u_active (
      .clk_i (clk),
      .rst_ni(rst_n),
      .d_i   (active_usb),
      .q_o   (active_sync)
    );
    // It falls two cycles late, for the skew that two synchronisers can have and more.
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) active_late <= '0;
      else active_late <= {active_late[0], active_sync};
    end
    assign usb_active = active_sync || (active_late != '0);

    task automatic check(logic ok, string what);
      if (!ok) begin
        errors = errors + 1;
        if (errors < 10) $display("ERROR at %0t: %m: %s", $time, what);
      end
    endtask

    //////////////////
    // Transactions //
    //////////////////

    xact_req_t   req_queue [$];
    xact_rsp_t   rsp_queue [$];
    logic        usb_answers;
    int unsigned sent, results;

    // The USB side answers each request with something made from it.
    initial begin
      xact_req_t got;
      usb_xreq_ready = 1'b0;
      usb_xrsp_valid = 1'b0;
      usb_xrsp       = '0;
      usb_answers    = 1'b1;
      forever begin
        @(negedge clk_usb);
        if (usb_answers && usb_xreq_valid && $urandom_range(2) == 0) begin
          got = usb_xreq;
          check(req_queue.size() != 0 && got == req_queue[0], "a request");
          void'(req_queue.pop_front());
          usb_xreq_ready = 1'b1;
          @(negedge clk_usb);
          usb_xreq_ready = 1'b0;
          repeat ($urandom_range(5)) @(negedge clk_usb);
          usb_xrsp = $bits(xact_rsp_t)'({$urandom, got.addr});
          rsp_queue.push_back(usb_xrsp);
          usb_xrsp_valid = 1'b1;
          while (!usb_xrsp_ready) @(negedge clk_usb);
          @(negedge clk_usb);
          usb_xrsp_valid = 1'b0;
        end
      end
    end

    // The bus side takes the results.
    logic take_results;
    initial begin
      xrsp_ready   = 1'b0;
      take_results = 1'b1;
      results      = 0;
      forever begin
        @(negedge clk);
        if (take_results && xrsp_valid && $urandom_range(3) == 0) begin
          check(rsp_queue.size() != 0 && xrsp == rsp_queue[0], "a result");
          void'(rsp_queue.pop_front());
          results    = results + 1;
          xrsp_ready = 1'b1;
          @(negedge clk);
          xrsp_ready = 1'b0;
        end
      end
    end

    task automatic send(int unsigned count);
      repeat (count) begin
        xreq       = $bits(xact_req_t)'({$urandom, $urandom});
        xreq_valid = 1'b1;
        req_queue.push_back(xreq);
        sent = sent + 1;
        while (!xreq_ready) @(negedge clk);
        @(negedge clk);
        xreq_valid = 1'b0;
        if ($urandom_range(3) == 0) repeat ($urandom_range(60)) @(negedge clk);
      end
    endtask

    ///////////////////////
    // Timer and FRINDEX //
    ///////////////////////

    int unsigned uframes, rollovers;
    logic [13:0] last_frindex;
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        uframes      <= 0;
        rollovers    <= 0;
        last_frindex <= '0;
      end else begin
        uframes      <= uframes + 32'(uframe);
        rollovers    <= rollovers + 32'(rollover);
        last_frindex <= frindex;
      end
    end

    task automatic write_frindex(logic [13:0] value);
      frindex_w  = value;
      frindex_we = 1'b1;
      @(negedge clk);
      frindex_we = 1'b0;
      frindex_w  = '1;
    endtask

    // Sets FRINDEX, starts at once, and runs for some microframes.
    task automatic run_timer(logic [13:0] from, int unsigned count);
      int unsigned uframes_before, rollovers_before;
      logic [13:0] to;
      check(halted, "halted before");
      uframes_before   = uframes;
      rollovers_before = rollovers;
      // An older value must not come back.
      if (count > 1) write_frindex(~from);
      write_frindex(from);
      run              = 1'b1;
      while (halted) begin
        check(frindex == from, "FRINDEX after a write");
        @(negedge clk);
      end
      while (uframes - uframes_before < count) begin
        check(frindex - from < 14'(count + 1), "FRINDEX while running");
        check(frindex - last_frindex <= 14'd1, "FRINDEX counts by one");
        @(negedge clk);
      end
      check(frindex == from + 14'(count - 1), "FRINDEX at the last microframe");
      write_frindex(14'h1234);
      run = 1'b0;
      while (!halted) @(negedge clk);
      to = from + 14'(count);
      check(frindex == to && usb_frindex == to, $sformatf("FRINDEX 0x%x halted at 0x%x", frindex,
                                                          to));
      repeat (20) @(negedge clk);
      check(rollovers - rollovers_before == 32'(from[13] != to[13]), "rollovers");
      check(uframes - uframes_before == count, "microframes");
      check(frindex == to && halted, "it stays there");
    endtask

    ////////////
    // A port //
    ////////////

    int unsigned disables, changes, enable_changes, tt_results;
    always_ff @(posedge clk_usb or negedge rst_usb_n) begin
      if (!rst_usb_n) disables <= 0;
      else disables <= disables + 32'(usb_port_disable);
    end
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        changes        <= 0;
        enable_changes <= 0;
        tt_results     <= 0;
      end else begin
        changes        <= changes + 32'(conn_change);
        enable_changes <= enable_changes + 32'(enable_change);
        tt_results     <= tt_results + 32'(tt_result);
      end
    end

    task automatic test_port();
      int unsigned before_disables, before_changes, before_enables, before_results;
      for (int unsigned i = 0; i < 50; i++) begin
        before_disables = disables;
        before_changes  = changes;
        before_enables  = enable_changes;
        before_results  = tt_results;
        // Many changes: the last one must arrive.
        repeat ($urandom_range(12, 1)) begin
          @(negedge clk);
          port_ctrl = $bits(port_ctrl_t)'($urandom);
        end
        port_disable = i[0];
        @(negedge clk);
        port_disable = 1'b0;
        repeat ($urandom_range(12, 1)) begin
          @(negedge clk_usb);
          usb_port_state = $bits(port_state_t)'($urandom);
        end
        // The event comes with the state of its cycle.
        usb_conn_change          = i[1];
        usb_enable_change        = i[3];
        usb_tt_result            = i[4];
        usb_port_state.connected = i[2];
        @(negedge clk_usb);
        usb_conn_change   = 1'b0;
        usb_enable_change = 1'b0;
        usb_tt_result     = 1'b0;
        if (i[1]) begin
          while (!conn_change) @(negedge clk);
          check(port_state.connected == i[2], "the state with an event");
        end
        repeat (20) @(negedge clk_usb);
        repeat (20) @(negedge clk);
        check(usb_port_ctrl == port_ctrl, "port control");
        check(port_state == usb_port_state, "port state");
        check(disables - before_disables == 32'(i[0]), "disable pulses");
        check(changes - before_changes == 32'(i[1]), "connect change pulses");
        check(enable_changes - before_enables == 32'(i[3]), "enable change pulses");
        check(tt_results - before_results == 32'(i[4]), "pulses for a result");
      end
    endtask

    ////////////////////////////////
    // Reset of the USB side only //
    ////////////////////////////////

    task automatic test_usb_reset();
      for (int unsigned i = 0; i < 40; i++) begin
        // Results that have been taken leave the FIFO's pointers anywhere.
        send($urandom_range(7, 1));
        while (results != sent) @(negedge clk);
        repeat (10) @(negedge clk_usb);
        usb_answers = 1'b0;
        repeat ($urandom_range(40)) #1ns;
        rst_usb_n = 1'b0;
        repeat (40) begin
          @(negedge clk);
          check(!xrsp_valid, "a result out of nothing");
        end
        rst_n = 1'b0;
        repeat (5) @(negedge clk);
        rst_usb_n = 1'b1;
        while (!active_usb) @(negedge clk);
        repeat (3) @(negedge clk);
        rst_n       = 1'b1;
        usb_answers = 1'b1;
        repeat (5) @(negedge clk);
      end
    endtask

    initial begin
      errors          = 0;
      sent            = 0;
      rst_n           = 1'b0;
      rst_usb_n       = 1'b0;
      xreq_valid      = 1'b0;
      xreq            = '0;
      run             = 1'b0;
      frindex_we      = 1'b0;
      frindex_w       = '0;
      port_ctrl       = '0;
      port_disable    = 1'b0;
      usb_port_state  = '0;
      usb_conn_change = 1'b0;
      usb_enable_change = 1'b0;
      usb_tt_result     = 1'b0;
      repeat (5) @(negedge clk);
      rst_usb_n = 1'b1;
      rst_n     = 1'b1;
      repeat (10) @(negedge clk);
      send(300);
      // Hold up the results until nothing moves any more: none may be lost.
      take_results = 1'b0;
      fork
        send(12);
        begin
          repeat (500) @(negedge clk);
          check(!xreq_ready, "both FIFOs are full");
          take_results = 1'b1;
        end
      join
      while (results != sent) @(negedge clk);
      check(results == 312, $sformatf("%0d results", results));
      run_timer(14'h0123, 5);
      run_timer(14'h0ffe, 4);
      run_timer(14'h1ffd, 4);
      run_timer(14'h3ffe, 4);
      run_timer(14'h1fff, 1);
      test_port();
      port_ctrl      = '0;
      usb_port_state = '0;
      test_usb_reset();
      dut_errors[g] = errors;
      done[g]       = 1'b1;
    end
  end

  initial begin
    int unsigned errors;
    wait (done == '1);
    errors = 0;
    foreach (dut_errors[i]) errors += dut_errors[i];
    if (errors == 0) $display("PASS usb_ehci_cdc_tb");
    else $display("FAIL usb_ehci_cdc_tb: %0d errors", errors);
    $finish;
  end

  // A test that never ends
  initial begin
    #5ms;
    $display("FAIL usb_ehci_cdc_tb: timeout");
    $finish;
  end

endmodule
