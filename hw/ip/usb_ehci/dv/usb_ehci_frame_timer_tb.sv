// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Test of usb_ehci_frame_timer (run.sh), with the link and the UTMI+ device model behind it. A
// reference model of FRINDEX and the SOF's number runs next to it. Checks at each speed: when SOFs
// arrive at the device and with which number, time_left_o in every cycle, a start from random
// values of FRINDEX, the halt at the end of a microframe, and SOFs that can't be sent.
// Prints PASS or FAIL.

module usb_ehci_frame_timer_tb;
  import usb_ehci_pkg::*;

  localparam int unsigned UframeCycles = 7500;

  logic        clk;
  logic        rst_n = 1'b0;
  logic        run = 1'b0;
  logic        frindex_we = 1'b0;
  logic [13:0] frindex_wdata = '0;
  logic        sof_en = 1'b0;
  usb_speed_e  speed = SpeedHigh;
  logic        halted, uframe_start, eof2;
  logic [13:0] frindex;
  logic [15:0] time_left, missed;
  logic        tx_valid, tx_last;
  logic [7:0]  tx_data;
  logic [2:0]  src_ack, src_done, src_abort;
  utmi_req_t   ctrl, req;
  utmi_rsp_t   rsp;
  logic        attach = 1'b0;
  logic        block = 1'b0;  // the link takes nothing
  logic        host_pkt;
  int unsigned host_len, keep_alives;
  int unsigned errors = 0;

  initial begin
    clk = 1'b0;
    forever #5 clk = !clk;
  end

  usb_ehci_frame_timer dut (
    .clk_i         (clk),
    .rst_ni        (rst_n),
    .run_i         (run),
    .halted_o      (halted),
    .frindex_we_i  (frindex_we),
    .frindex_i     (frindex_wdata),
    .frindex_o     (frindex),
    .uframe_start_o(uframe_start),
    .sof_en_i      (sof_en),
    .speed_i       (speed),
    .time_left_o   (time_left),
    .eof2_o        (eof2),
    .missed_o      (missed),
    .tx_valid_o    (tx_valid),
    .tx_data_o     (tx_data),
    .tx_last_o     (tx_last),
    .tx_ack_i      (src_ack[1]),
    .tx_done_i     (src_done[1]),
    .tx_abort_i    (src_abort[1])
  );

  logic       rx_active, rx_valid, rx_end, rx_err, rx_busy;
  logic [7:0] rx_data;
  logic link_busy, unused_busy;
  assign unused_busy = link_busy;
  logic unused_ready;
  usb_ehci_link u_link (
    .clk_i      (clk),
    .rst_ni     (rst_n),
    .src_valid_i({1'b0, tx_valid && !block, 1'b0}),
    .src_data_i ({8'h00, tx_data, 8'h00}),
    .src_last_i ({1'b0, tx_last, 1'b0}),
    .src_ack_o  (src_ack),
    .src_done_o (src_done),
    .src_abort_o(src_abort),
    .busy_o     (link_busy),
    .ready_o      (unused_ready),
    .hold_i       (1'b0),
    .low_on_full_i(1'b0),
    .rx_active_o(rx_active),
    .rx_valid_o (rx_valid),
    .rx_data_o  (rx_data),
    .rx_end_o   (rx_end),
    .rx_err_o   (rx_err),
    .rx_busy_o  (rx_busy),
    .utmi_ctrl_i(ctrl),
    .utmi_req_o (req),
    .utmi_rsp_i (rsp)
  );

  always_comb begin
    ctrl             = '0;
    ctrl.drv_vbus    = 1'b1;
    ctrl.xcvr_select = (speed == SpeedHigh) ? XcvrHigh : (speed == SpeedLow) ? XcvrLow : XcvrFull;
    ctrl.term_select = (speed != SpeedHigh);
  end

  logic        host_busy, dev_busy, high_speed;
  int unsigned host_gap, resets, broken_rules;
  usb_ehci_utmi_device u_device (
    .clk_i        (clk),
    .rst_ni       (rst_n),
    .utmi_req_i   (req),
    .utmi_rsp_o   (rsp),
    .attach_i     (attach),
    .speed_i      (speed),
    .stall_i      (1'b0),
    .host_busy_o  (host_busy),
    .host_pkt_o   (host_pkt),
    .host_len_o   (host_len),
    .host_gap_o   (host_gap),
    .dev_send_i   (1'b0),
    .dev_len_i    (0),
    .dev_err_i    (1'b0),
    .dev_busy_o   (dev_busy),
    .high_speed_o (high_speed),
    .resets_o     (resets),
    .keep_alives_o(keep_alives),
    .errors_o     (broken_rules)
  );

  logic unused_bits;
  assign unused_bits = ^{src_ack[2], src_ack[0], src_done[2], src_done[0], src_abort[2],
                         src_abort[0], rx_active, rx_valid, rx_data, rx_end, rx_err, rx_busy,
                         host_busy, dev_busy, high_speed, host_gap, resets};

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      if (errors < 20) $display("ERROR: %s (%s, FRINDEX 0x%04x)", what, speed.name(), frindex);
    end
  endtask

  /////////////////////
  // Reference model //
  /////////////////////

  logic        ref_run = 1'b0;
  logic [13:0] ref_index = '0;
  logic [10:0] ref_num = '0;
  int unsigned ref_cycle = 0;    // in the microframe
  int unsigned since_sof = 0;    // cycles since the last SOF was due
  logic        expect_sof = 1'b0;
  int unsigned sofs = 0;
  int unsigned sofs_due = 0;

  // Cycles from now to the next microframe, or at full and low speed to the next microframe 1
  function automatic int unsigned ref_left();
    int unsigned left;
    left = UframeCycles - 1 - ref_cycle;
    if (speed != SpeedHigh && run) left += ((8 - 32'(ref_index[2:0])) % 8) * UframeCycles;
    return left;
  endfunction

  // Between the clock's edges the outputs are settled.
  initial forever begin
    @(negedge clk);
    if (rst_n) begin
      if (ref_run) begin
        ref_cycle++;
        if (ref_cycle == UframeCycles) begin
          ref_cycle = 0;
          ref_run   = run;
          if (ref_index[2:0] == 3'd0) ref_num = ref_index[13:3];
          ref_index++;
        end
      end
      since_sof++;
      check(uframe_start == (ref_run && ref_cycle == 0), "start of a microframe");
      check(halted == !ref_run, "halted");
      check(frindex == ref_index, "FRINDEX");
      check(eof2 == (ref_run && ref_cycle == UframeCycles - (speed == SpeedHigh ? 8 : 50) &&
                     (speed == SpeedHigh || ref_index[2:0] == 3'd0)), "EOF2");
      check(time_left == (ref_run ? 16'(ref_left()) : '0), $sformatf("time left %0d", time_left));
      if (uframe_start && sof_en && (speed == SpeedHigh || ref_index[2:0] == 3'd1)) begin
        sofs_due++;
        since_sof  = 0;
        expect_sof = 1'b1;
      end
      if (host_pkt) begin
        check(expect_sof && !block, "an SOF only when one is due");
        check(since_sof < (speed == SpeedHigh ? 30 : 250), "an SOF at once");
        check(host_len == 3 && u_device.host_data[0] == 8'ha5, "an SOF");
        check({u_device.host_data[2][2:0], u_device.host_data[1]} == ref_num,
              $sformatf("SOF number 0x%03x, not 0x%03x",
                        {u_device.host_data[2][2:0], u_device.host_data[1]}, ref_num));
        check(u_device.host_data[2][7:3] == crc5_token(ref_num), "CRC5");
        expect_sof = 1'b0;
        sofs++;
      end
      // The start of a run is seen here in the next cycle.
      if (!ref_run && run) begin
        ref_run   = 1'b1;
        ref_cycle = '1;  // to 0 in the next cycle
      end
    end
  end

  //////////
  // Test //
  //////////

  task automatic start_at(logic [13:0] index);
    @(negedge clk);
    #1;
    check(halted, "halted before a write");
    frindex_we    = 1'b1;
    frindex_wdata = index;
    ref_index     = index;
    ref_num       = index[13:3];
    // The write takes effect at the next edge.
    @(posedge clk);
    #1;
    frindex_we = 1'b0;
    run        = 1'b1;
  endtask

  task automatic stop();
    repeat ($urandom_range(UframeCycles - 1)) @(negedge clk);
    #1;
    run = 1'b0;
    repeat (UframeCycles + 5) @(negedge clk);
    check(halted, "halted after a stop");
  endtask

  task automatic run_uframes(int unsigned n);
    repeat (n * UframeCycles) @(negedge clk);
    #1;
  endtask

  initial begin
    int unsigned sofs_before, missed_before, ka_before;
    u_device.dev_data[0] = '0;  // the device sends nothing
    repeat (5) @(negedge clk);
    check(halted && !tx_valid && time_left == '0, "the state after reset");
    rst_n = 1'b1;
    repeat (200) @(negedge clk);
    // Without an enabled port
    start_at(14'h0007);
    run_uframes(3);
    stop();
    check(sofs == 0, "no SOF without an enabled port");

    // High speed: every microframe
    sof_en = 1'b1;
    for (int unsigned i = 0; i < 6; i++) begin
      start_at(i == 0 ? 14'h3ffb : i == 1 ? 14'h1ff9 : 14'($urandom));
      run_uframes(i < 2 ? 20 : 10);
      stop();
    end
    check(sofs == sofs_due && missed == '0, "every SOF at high speed");

    // The link takes nothing for a while.
    start_at(14'h0100);
    run_uframes(2);
    missed_before = 32'(missed);
    @(posedge uframe_start);
    #1 block = 1'b1;
    run_uframes(3);
    repeat (10) @(negedge clk);
    expect_sof = 1'b0;
    check(32'(missed) - missed_before == 3, "SOFs missed while the last is not sent");
    block       = 1'b0;
    sofs_before = sofs;
    expect_sof  = 1'b1;
    since_sof   = 0;
    run_uframes(2);
    repeat (50) @(negedge clk);
    check(sofs - sofs_before == 3, "SOFs again");
    stop();

    // A write while it runs is not taken.
    start_at(14'h0200);
    run_uframes(1);
    repeat (100) @(negedge clk);
    #1 frindex_we = 1'b1;
    frindex_wdata = 14'h1234;
    @(negedge clk);
    #1 frindex_we = 1'b0;
    run_uframes(1);
    stop();

    // Full speed: in microframe 1
    speed  = SpeedFull;
    attach = 1'b1;
    repeat (300) @(negedge clk);
    missed_before = 32'(missed);
    sofs          = 0;
    sofs_due      = 0;
    start_at(14'h3ffa);
    run_uframes(20);
    stop();
    start_at(14'h0141);
    run_uframes(17);
    stop();
    check(sofs == sofs_due && sofs == 5 && 32'(missed) == missed_before, "every SOF at full speed");
    // Nothing to end the SOF: it is aborted.
    attach = 1'b0;
    start_at(14'h0141);
    run_uframes(7);
    check(32'(missed) == missed_before + 1, "an SOF without a device is missed");
    stop();
    expect_sof = 1'b0;

    // Low speed: a keep-alive in microframe 1
    speed    = SpeedLow;
    attach   = 1'b1;
    sofs     = 0;
    sofs_due = 0;
    repeat (300) @(negedge clk);
    ka_before = keep_alives;
    start_at(14'h0040);
    run_uframes(20);
    stop();
    check(sofs == 0 && sofs_due == 3 && keep_alives - ka_before == 3, "every keep-alive");
    check(broken_rules == 0, "no broken rules");

    if (errors == 0) begin
      $display("PASS usb_ehci_frame_timer_tb");
    end else begin
      $display("FAIL usb_ehci_frame_timer_tb: %0d errors", errors);
    end
    $finish;
  end

  initial begin
    #50ms;
    $display("FAIL usb_ehci_frame_timer_tb: timeout");
    $finish;
  end

endmodule
