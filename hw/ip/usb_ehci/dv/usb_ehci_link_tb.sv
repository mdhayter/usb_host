// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Test of usb_ehci_link (run.sh) with the UTMI+ device model, at each speed and with low-speed
// packets on a full-speed bus. Three sources offer packets at random, and the device answers some
// of the third one's, which acknowledges the answer. The test checks each packet at the device, the
// order of the sources, both ends of the time from an answer to its acknowledgement, and what the
// link receives. The model checks the shortest gaps. Also: packets that the PHY loses, an echo of
// our own packets, a line that never becomes idle, and the chirp.
// Prints PASS or FAIL.

module usb_ehci_link_tb;
  import usb_ehci_pkg::*;

  localparam int unsigned NumPackets = 60;  // of each source at each speed

  logic            clk;
  logic            rst_n = 1'b0;
  logic [2:0]      src_valid = '0;
  logic [2:0][7:0] src_data = '0;
  logic [2:0]      src_last = '0;
  logic [2:0]      src_ack, src_done, src_abort;
  logic            rx_active, rx_valid, rx_end, rx_err, rx_busy;
  logic [7:0]      rx_data;
  utmi_req_t       ctrl, req;
  utmi_rsp_t       phy_rsp, rsp;
  logic            tx_lost = 1'b0;
  logic            low_on_full = 1'b0;

  logic        attach = 1'b0;
  usb_speed_e  speed = SpeedFull;
  logic        stall = 1'b0;
  logic        host_busy, host_pkt, dev_busy, high_speed;
  logic        dev_send = 1'b0;
  logic        dev_err = 1'b0;
  int unsigned host_len, host_gap, resets, keep_alives, broken_rules;
  int unsigned dev_len = 0;
  int unsigned errors = 0;

  initial begin
    clk = 1'b0;
    forever #5 clk = !clk;
  end

  logic link_busy, unused_busy;
  assign unused_busy = link_busy;
  logic unused_ready;
  usb_ehci_link dut (
    .clk_i      (clk),
    .rst_ni     (rst_n),
    .src_valid_i(src_valid),
    .src_data_i (src_data),
    .src_last_i (src_last),
    .src_ack_o  (src_ack),
    .src_done_o (src_done),
    .src_abort_o(src_abort),
    .busy_o     (link_busy),
    .ready_o      (unused_ready),
    .hold_i       (1'b0),
    .low_on_full_i(low_on_full),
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

  usb_ehci_utmi_device u_device (
    .clk_i        (clk),
    .rst_ni       (rst_n),
    .utmi_req_i   (req),
    .utmi_rsp_o   (phy_rsp),
    .attach_i     (attach),
    .speed_i      (speed),
    .stall_i      (stall),
    .host_busy_o  (host_busy),
    .host_pkt_o   (host_pkt),
    .host_len_o   (host_len),
    .host_gap_o   (host_gap),
    .dev_send_i   (dev_send),
    .dev_len_i    (dev_len),
    .dev_err_i    (dev_err),
    .dev_busy_o   (dev_busy),
    .high_speed_o (high_speed),
    .resets_o     (resets),
    .keep_alives_o(keep_alives),
    .errors_o     (broken_rules)
  );

  // A PHY that also receives what we send, and a little longer. Its rx_error lasts for one cycle.
  logic       echo_en = 1'b0;
  logic [3:0] echo_tail;
  logic       rx_error_q;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      echo_tail  <= '0;
      rx_error_q <= 1'b0;
    end else begin
      echo_tail  <= {echo_tail[2:0], host_busy};
      rx_error_q <= phy_rsp.rx_error;
    end
  end
  always_comb begin
    rsp          = phy_rsp;
    rsp.rx_error = phy_rsp.rx_error && !rx_error_q;
    rsp.tx_lost  = tx_lost;
    if (echo_en && echo_tail != '0) begin
      rsp.rx_active = 1'b1;
      rsp.rx_valid  = 1'b1;
      rsp.rx_error  = 1'b1;
    end
  end

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      $display("ERROR: %s (%s, XcvrSelect %0d)", what, speed.name(), ctrl.xcvr_select);
    end
  endtask

  ////////////////////////
  // Checks of a packet //
  ////////////////////////

  logic [7:0]  sent [1100];     // the bytes that the link has taken of the current packet
  int unsigned sent_len = 0;
  logic        whole = 1'b0;    // the last one was taken
  int          order = -1;      // the source of the current packet
  int          want_order = 0;  // the source whose turn it was
  logic        tx_valid_q = 1'b0;
  logic [2:0]  src_valid_q = '0;
  int unsigned packets = 0;
  int unsigned lost = 0;

  initial forever begin
    @(posedge clk);
    check($onehot0(src_ack) && $onehot0({src_done, src_abort}), "one source at a time");
    if (req.tx_valid && !tx_valid_q) begin
      want_order = src_valid_q[0] ? 0 : src_valid_q[1] ? 1 : 2;
      order      = -1;
      sent_len   = 0;
      whole      = 1'b0;
    end
    for (int i = 0; i < 3; i++) begin
      if (src_ack[i]) begin
        check(order == -1 ? i == want_order : i == order, "the source whose turn it is");
        order = i;
        if (sent_len < 1100) sent[sent_len] = src_data[i];
        sent_len++;
        whole = src_last[i];
      end
      if (src_ack[i]) begin
        check((req.xcvr_select == XcvrLowOnFull) == (low_on_full && i == 2), "XcvrSelect 3");
      end
      if (src_done[i]) begin
        check(i == order && whole, "a packet that is done was sent");
        packets++;
      end
      if (src_abort[i]) lost++;
    end
    if (host_pkt) begin
      check(!whole || host_len == sent_len, $sformatf("a packet of %0d bytes", sent_len));
      for (int unsigned i = 0; i < host_len; i++) begin
        if (u_device.host_data[i] != sent[i]) begin
          check(1'b0, $sformatf("byte %0d of a packet", i));
          break;
        end
      end
    end
    tx_valid_q  = req.tx_valid;
    src_valid_q = src_valid;
  end

  /////////////
  // Sources //
  /////////////

  // The third source waits for an answer. The others offer nothing new until it has begun.
  logic answering = 1'b0;

  // Offers a packet of n random bytes after the identifier, until it is done.
  task automatic offer(int s, pid_e pid, int unsigned n, output logic ok);
    logic taken, ended;
    src_valid[s] = 1'b1;
    src_data[s]  = pid_byte(pid);
    src_last[s]  = (n == 0);
    ended        = 1'b0;
    ok           = 1'b0;
    for (int unsigned i = 0; !ended; ) begin
      #1;
      taken = src_ack[s];
      ok    = src_done[s];
      ended = src_done[s] || src_abort[s];
      @(negedge clk);
      if (taken) begin
        i++;
        src_data[s] = 8'($urandom);
        src_last[s] = (i == n);
        if (i > n) src_valid[s] = 1'b0;
      end
    end
    src_valid[s] = 1'b0;
  endtask

  task automatic source(int s, int unsigned max_len, int unsigned max_wait);
    logic ok;
    for (int unsigned i = 0; i < NumPackets; i++) begin
      repeat ($urandom_range(max_wait)) @(negedge clk);
      while (answering && !rx_active) @(negedge clk);
      if (s == 1) begin
        offer(s, PidSof, speed == SpeedLow ? 0 : 2, ok);
      end else begin
        offer(s, PidData0, $urandom_range(max_len), ok);
      end
      check(ok, "a packet is done");
    end
  endtask

  // The device's answer, after a delay in cycles
  task automatic answer(int unsigned n, logic err, int unsigned delay);
    int unsigned got, waited;
    got    = 0;
    waited = 0;
    repeat (delay) @(negedge clk);
    for (int unsigned i = 0; i < n; i++) u_device.dev_data[i] = 8'($urandom);
    dev_len  = n;
    dev_err  = err;
    dev_send = 1'b1;
    @(negedge clk);
    dev_send = 1'b0;
    while (!rx_end && waited < 50_000) begin
      waited++;
      if (rx_valid) begin
        check(rx_active && rx_data == u_device.dev_data[got], "byte received");
        got++;
      end
      if (rx_active) check(rx_busy, "busy while receiving");
      @(negedge clk);
    end
    check(got == n, $sformatf("%0d of %0d bytes received", got, n));
    check(rx_err == err, "receive error");
  endtask

  task automatic transactions(int unsigned max_len, int unsigned bits);
    logic        ok;
    int unsigned gap_max;
    gap_max = (speed == SpeedHigh) ? 24 : 7 * bits;
    for (int unsigned i = 0; i < NumPackets; i++) begin
      repeat ($urandom_range(100)) @(negedge clk);
      while (src_valid[1:0] != '0) @(negedge clk);
      answering = 1'b1;
      offer(2, PidIn, 2, ok);
      check(ok, "a token is done");
      if (i % 4 != 0) begin
        answer($urandom_range(max_len, 1), i % 8 == 7,
               speed == SpeedHigh ? $urandom_range(40, 8) : $urandom_range(7 * bits, 2 * bits));
        if (src_valid[1:0] == '0) begin
          offer(2, PidAck, 0, ok);
          check(ok, "an acknowledgement is done");
          check(order != 2 || host_gap <= gap_max,
                $sformatf("acknowledgement %0d cycles after the answer", host_gap));
        end
      end
      answering = 1'b0;
    end
  endtask

  // The chirps come from the first source.
  task automatic bus_reset();
    logic taken;
    ctrl.xcvr_select = XcvrHigh;
    ctrl.term_select = 1'b0;
    ctrl.op_mode     = OpModeRaw;
    repeat (200) @(negedge clk);
    if (speed == SpeedHigh) begin
      while (rsp.line_state == LineStateK) @(negedge clk);
      src_valid[0] = 1'b1;
      for (int unsigned i = 0; i < 6 * 3000; ) begin
        src_data[0] = ((i / 3000) % 2 == 1) ? 8'hff : 8'h00;
        src_last[0] = (i == 6 * 3000 - 1);
        #1;
        taken = src_ack[0];
        @(negedge clk);
        if (taken) i++;
      end
      src_valid[0] = 1'b0;
      repeat (2) @(negedge clk);
      #1;
      check(src_done[0], "the chirp is done");
      check(u_device.kj_delay < 10, "the chirp starts at once");
    end
    repeat (100) @(negedge clk);
    ctrl.op_mode = OpModeNormal;
    if (speed != SpeedHigh) begin
      ctrl.xcvr_select = (speed == SpeedLow) ? XcvrLow : XcvrFull;
      ctrl.term_select = 1'b1;
    end
    repeat (300) @(negedge clk);
    check(high_speed == (speed == SpeedHigh), "speed after the reset");
  endtask

  // Nothing is received while echo_en or with no answer.
  logic no_rx = 1'b0;
  always @(posedge clk) begin
    if (no_rx) check(!rx_active && !rx_valid && !rx_end, "nothing received");
  end

  task automatic traffic(int unsigned max_len, int unsigned bits);
    int unsigned before_packets;
    logic        ok;
    logic        sending;
    before_packets = packets;
    fork
      source(0, max_len, 1000 + 40 * bits);
      source(1, 0, 1000 + 40 * bits);
      transactions(max_len, bits);
    join
    check(packets - before_packets >= 3 * NumPackets, "all packets sent");

    // An echo
    repeat (400) @(negedge clk);
    no_rx   = 1'b1;
    echo_en = 1'b1;
    repeat (5) begin
      offer(2, PidData1, $urandom_range(max_len), ok);
      check(ok, "a packet with an echo is done");
    end
    repeat (400) @(negedge clk);
    echo_en = 1'b0;
    no_rx   = 1'b0;

    // Lost packets, some in the cycle that would have been the end, and some just after it
    for (int unsigned i = 0; i < 40; i++) begin
      fork
        offer(2, PidData1, 40, ok);
        begin
          while (!req.tx_valid) @(negedge clk);
          if (i % 8 == 0) begin
            while (!src_done[2]) @(negedge clk);
          end else if (i % 8 == 4 && speed == SpeedHigh) begin
            // The last byte has left the link, and the PHY breaks it off.
            #1;
            while (!(src_ack[2] && src_last[2])) begin
              @(negedge clk);
              #1;
            end
            repeat ($urandom_range(3, 2)) @(negedge clk);
            check(dut.state_q != dut.StIdle, "the last byte can still be lost");
          end else begin
            repeat ($urandom_range(speed == SpeedHigh ? 43 : 400 * bits)) @(negedge clk);
          end
          sending = (dut.state_q != dut.StIdle);
          tx_lost = 1'b1;
          #1;
          check(src_abort[2] == sending && src_done == '0, "a lost packet is aborted");
          @(negedge clk);
          tx_lost = 1'b0;
          check(!req.tx_valid || !sending, "a lost packet ends");
        end
      join
      while (host_busy) @(negedge clk);
      repeat (200) @(negedge clk);
    end
  endtask

  logic unused_bits;
  assign unused_bits = ^{dev_busy, resets, src_valid_q[2]};

  initial begin
    logic        ok, sof_ok;
    int unsigned start;
    ctrl             = '0;
    ctrl.xcvr_select = XcvrFull;
    ctrl.term_select = 1'b1;
    ctrl.drv_vbus    = 1'b1;
    repeat (5) @(negedge clk);
    rst_n = 1'b1;
    repeat (200) @(negedge clk);

    // Nothing attached: the line is never idle.
    start = 32'($time / 10);
    offer(1, PidSof, 2, ok);
    check(!ok, "a packet without a device is aborted");
    check(32'($time / 10) - start inside {[4096:4200]}, "after 4096 cycles");

    speed  = SpeedFull;
    attach = 1'b1;
    repeat (20) @(negedge clk);
    bus_reset();
    stall = 1'b0;
    traffic(66, 5);

    // The raw OpMode at full speed, as for a resume: no gap before it, and no EOP after it
    offer(1, PidSof, 2, ok);
    ctrl.op_mode = OpModeRaw;
    start        = 32'($time / 10);
    offer(0, PidReserved, 50, ok);
    check(ok && 32'($time / 10) - start < 60, "raw bytes at once");
    // A source that gives up in the middle, as port control does when the power goes off
    src_valid[0] = 1'b1;
    src_last[0]  = 1'b0;
    repeat (50) @(negedge clk);
    src_valid[0] = 1'b0;
    #1;
    check(src_abort == 3'b001, "a source that gives up is aborted");
    @(negedge clk);
    ctrl.op_mode = OpModeNormal;
    repeat (200) @(negedge clk);
    offer(1, PidSof, 2, ok);
    check(ok, "a packet after a source that gave up");

    // Unplugged in a packet: its end never comes.
    fork
      offer(1, PidSof, 2, ok);
      begin
        repeat (100) @(negedge clk);
        attach = 1'b0;
      end
    join
    check(!ok, "a packet of a device that has gone is aborted");
    attach = 1'b1;
    repeat (20) @(negedge clk);
    bus_reset();

    // Low-speed packets on the full-speed bus, and a full-speed SOF right after or before them
    for (int unsigned i = 0; i < 20; i++) begin
      low_on_full = 1'b1;
      fork
        offer(2, PidIn, 2, ok);
        begin
          if (i % 2 == 0) offer(1, PidSof, 2, sof_ok);
        end
      join
      check(ok, "a low-speed token is done");
      answer($urandom_range(10, 1), 1'b0, 120);
      check(req.xcvr_select == XcvrLowOnFull, "the answer at low speed");
      offer(2, PidAck, 0, ok);
      check(ok && host_gap <= 300, "a low-speed acknowledgement is in time");
      low_on_full = 1'b0;
      if (i % 2 == 1) offer(1, PidSof, 2, sof_ok);
      check(sof_ok, "a full-speed SOF is done");
    end
    check(broken_rules == 0, "no broken rules at full speed");
    attach = 1'b0;
    repeat (200) @(negedge clk);

    speed  = SpeedLow;
    attach = 1'b1;
    repeat (20) @(negedge clk);
    bus_reset();
    traffic(10, 40);
    check(keep_alives == NumPackets, "keep-alives");
    check(broken_rules == 0, "no broken rules at low speed");
    attach           = 1'b0;
    ctrl.xcvr_select = XcvrFull;
    repeat (200) @(negedge clk);

    speed  = SpeedHigh;
    attach = 1'b1;
    repeat (20) @(negedge clk);
    bus_reset();
    stall = 1'b1;
    traffic(1026, 1);
    check(broken_rules == 0, "no broken rules at high speed");

    $display("%0d packets, %0d aborted", packets, lost);
    if (errors == 0) begin
      $display("PASS usb_ehci_link_tb");
    end else begin
      $display("FAIL usb_ehci_link_tb: %0d errors", errors);
    end
    $finish;
  end

  initial begin
    #50ms;
    $display("FAIL usb_ehci_link_tb: timeout");
    $finish;
  end

endmodule
