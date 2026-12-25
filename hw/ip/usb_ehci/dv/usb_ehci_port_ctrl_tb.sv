// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Test of usb_ehci_port_ctrl (run.sh), with the link, the frame timer and the UTMI+ device model.
// Devices of each speed are attached, reset, disabled and unplugged at different moments, also with
// bounce, noise and without RootPortTt, and are suspended and resumed from both sides. The test
// checks the port's status, the times of USB 2.0 for the chirps and the end of a reset or resume,
// and that SOFs reach an enabled device.
// Prints PASS or FAIL.

module usb_ehci_port_ctrl_tb;
  import usb_ehci_pkg::*;

  localparam int unsigned CyclesPerUs = 60;

  logic        clk;
  logic        rst_n = 1'b0;
  logic        power = 1'b0;
  logic        port_reset = 1'b0;
  logic        disable_port = 1'b0;
  logic        suspend = 1'b0;
  logic        resume = 1'b0;
  port_test_e  test_mode = TestNone;
  logic        idle = 1'b1;
  logic        dev_wake = 1'b0;
  logic        babble = 1'b0;
  logic        attach = 1'b0;
  usb_speed_e  speed = SpeedFull;
  logic        stall = 1'b0;
  logic        run = 1'b0;
  int unsigned errors = 0;

  initial begin
    clk = 1'b0;
    forever #5 clk = !clk;
  end

  // Port 0 has the translator, port 1 does not. They have a device model each.
  logic       [1:0]      active, suspended, wake, resuming, link_busy, dev_suspended;
  int unsigned           resumes [2];
  int unsigned           host_len [2];
  int unsigned           host_gap [2];
  logic       [7:0]      last_packet [2][56];
  int unsigned           resume_cycles [2];
  logic       [1:0]      connected, conn_change, enabled, enable_change, reset_busy;
  usb_speed_e [1:0]      port_speed;
  logic       [1:0][1:0] line_status;
  logic       [1:0]      chirp_valid, chirp_last;
  logic       [1:0][7:0] chirp_data;
  logic       [1:0]      sof_valid, sof_last;
  logic       [1:0][7:0] sof_data;
  logic       [1:0][2:0] src_ack, src_done, src_abort;
  utmi_req_t  [1:0]      ctrl, req;
  utmi_rsp_t  [1:0]      phy_rsp, rsp;
  logic       [1:0]      high_speed, host_pkt;
  logic       [1:0]      tx_lost = '0;
  int unsigned           resets [2];
  int unsigned           keep_alives [2];
  int unsigned           broken_rules [2];
  int unsigned           kj_pairs [2];
  int unsigned           kj_min [2];
  int unsigned           kj_max [2];
  int unsigned           kj_delay [2];
  int unsigned           kj_tail [2];
  logic       [1:0]      dev_chirp;
  logic       [1:0]      unused_bits;

  // Wrong samples of the line state, as from the USB3300, and a line that stays K or SE0
  logic       noise = 1'b0;
  logic       stuck_k = 1'b0;
  logic       stuck_se0 = 1'b0;
  logic [1:0] flip;
  always @(posedge clk) begin
    flip <= (noise && $urandom_range(700) == 0) ? 2'($urandom_range(3, 1)) : 2'b00;
  end

  for (genvar p = 0; p < 2; p++) begin : gen_ports
    usb_ehci_port_ctrl #(
      .RootPortTt(p == 0)
    ) u_port (
      .clk_i            (clk),
      .rst_ni           (rst_n),
      .power_i          (power),
      .reset_i          (port_reset),
      .suspend_i        (suspend),
      .resume_i         (resume),
      .test_i           (test_mode),
      .idle_i           (idle && !sof_valid[p] && !link_busy[p]),
      .disable_i        (disable_port),
      .babble_i         (babble),
      .connected_o      (connected[p]),
      .conn_change_o    (conn_change[p]),
      .enabled_o        (enabled[p]),
      .active_o         (active[p]),
      .suspended_o      (suspended[p]),
      .wake_o           (wake[p]),
      .resuming_o       (resuming[p]),
      .enable_change_o  (enable_change[p]),
      .reset_busy_o     (reset_busy[p]),
      .speed_o          (port_speed[p]),
      .line_status_o    (line_status[p]),
      .tx_valid_o       (chirp_valid[p]),
      .tx_data_o        (chirp_data[p]),
      .tx_last_o        (chirp_last[p]),
      .tx_ack_i         (src_ack[p][0]),
      .tx_done_i        (src_done[p][0]),
      .tx_abort_i       (src_abort[p][0]),
      .utmi_ctrl_o      (ctrl[p]),
      .line_state_i     (rsp[p].line_state),
      .host_disconnect_i(rsp[p].host_disconnect)
    );

    logic        halted, uframe_start, eof2;
    logic [13:0] frindex;
    logic [15:0] time_left, missed;
    usb_ehci_frame_timer u_timer (
      .clk_i         (clk),
      .rst_ni        (rst_n),
      .run_i         (run),
      .halted_o      (halted),
      .frindex_we_i  (1'b0),
      .frindex_i     ('0),
      .frindex_o     (frindex),
      .uframe_start_o(uframe_start),
      .sof_en_i      (active[p]),
      .speed_i       (port_speed[p]),
      .time_left_o   (time_left),
      .eof2_o        (eof2),
      .missed_o      (missed),
      .tx_valid_o    (sof_valid[p]),
      .tx_data_o     (sof_data[p]),
      .tx_last_o     (sof_last[p]),
      .tx_ack_i      (src_ack[p][1]),
      .tx_done_i     (src_done[p][1]),
      .tx_abort_i    (src_abort[p][1])
    );

    logic       rx_active, rx_valid, rx_end, rx_err, rx_busy;
    logic [7:0] rx_data;
    logic unused_ready;
    usb_ehci_link u_link (
      .clk_i      (clk),
      .rst_ni     (rst_n),
      .src_valid_i({1'b0, sof_valid[p], chirp_valid[p]}),
      .src_data_i ({8'h00, sof_data[p], chirp_data[p]}),
      .src_last_i ({1'b0, sof_last[p], chirp_last[p]}),
      .src_ack_o  (src_ack[p]),
      .src_done_o (src_done[p]),
      .src_abort_o(src_abort[p]),
      .busy_o     (link_busy[p]),
      .ready_o      (unused_ready),
      .hold_i       (1'b0),
      .low_on_full_i(1'b0),
      .rx_active_o(rx_active),
      .rx_valid_o (rx_valid),
      .rx_data_o  (rx_data),
      .rx_end_o   (rx_end),
      .rx_err_o   (rx_err),
      .rx_busy_o  (rx_busy),
      .utmi_ctrl_i(ctrl[p]),
      .utmi_req_o (req[p]),
      .utmi_rsp_i (rsp[p])
    );

    logic        host_busy, dev_busy;
    usb_ehci_utmi_device u_device (
      .clk_i        (clk),
      .rst_ni       (rst_n),
      .utmi_req_i   (req[p]),
      .utmi_rsp_o   (phy_rsp[p]),
      .attach_i     (attach),
      .speed_i      (speed),
      .stall_i      (stall),
      .host_busy_o  (host_busy),
      .host_pkt_o   (host_pkt[p]),
      .host_len_o   (host_len[p]),
      .host_gap_o   (host_gap[p]),
      .dev_send_i   (1'b0),
      .dev_len_i    (0),
      .dev_err_i    (1'b0),
      .dev_busy_o   (dev_busy),
      .high_speed_o (high_speed[p]),
      .resets_o     (resets[p]),
      .keep_alives_o(keep_alives[p]),
      .errors_o     (broken_rules[p])
    );
    initial begin
      u_device.dev_data[0] = '0;  // the device sends nothing
      forever @(negedge clk) u_device.wake = dev_wake;
    end
    // The last packet
    initial forever begin
      @(negedge clk);
      if (host_pkt[p]) begin
        for (int unsigned i = 0; i < 56; i++) last_packet[p][i] = u_device.host_data[i];
      end
    end
    assign dev_suspended[p] = u_device.suspended;
    assign resumes[p]       = u_device.resumes;
    assign resume_cycles[p] = u_device.resume_cycles;
    assign kj_pairs[p]  = u_device.kj_pairs;
    assign kj_min[p]    = u_device.kj_min;
    assign kj_max[p]    = u_device.kj_max;
    assign kj_delay[p]  = u_device.kj_delay;
    assign kj_tail[p]   = u_device.kj_tail;
    assign dev_chirp[p] = (u_device.ds_state == u_device.DsChirp);

    always_comb begin
      rsp[p]                 = phy_rsp[p];
      rsp[p].tx_lost         = tx_lost[p];
      rsp[p].line_state      = stuck_se0 ? LineStateSe0 :
                               stuck_k   ? LineStateK : phy_rsp[p].line_state ^ flip;
      rsp[p].host_disconnect = phy_rsp[p].host_disconnect ^ flip[0];
    end
    assign unused_bits[p] = ^{halted, uframe_start, frindex, time_left, eof2, missed, src_ack[p][2],
                              src_done[p][2], src_abort[p][2],
                              rx_active, rx_valid, rx_data, rx_end, rx_err, rx_busy, host_busy,
                              dev_busy};
  end

  int unsigned sofs [2];
  int unsigned changes [2];
  initial begin
    changes = '{0, 0};
    forever begin
      @(posedge clk);
      for (int p = 0; p < 2; p++) changes[p] += 32'(conn_change[p]);
    end
  end
  initial begin
    sofs    = '{0, 0};
    forever begin
      @(negedge clk);
      for (int p = 0; p < 2; p++) begin
        sofs[p]    += 32'(host_pkt[p]);
        check(!(dev_chirp[p] && chirp_valid[p] && test_mode == TestNone),
              "no host chirp before the end of the device's");
      end
    end
  end

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      if (errors < 30) $display("ERROR at %0d us: %s (%s)", $time / 600, what,
                                speed.name());
    end
  endtask

  task automatic wait_us(int unsigned us);
    repeat (us * CyclesPerUs) @(negedge clk);
  endtask

  // Both ports: connected and enabled are those of port 0, and the speed.
  task automatic check_ports(logic conn, logic en, usb_speed_e spd, string what);
    logic en1;
    en1 = en && (spd == SpeedHigh);  // the port without the translator
    check(connected == {2{conn}}, $sformatf("%s: connected %b", what, connected));
    check(enabled == {en1, en}, $sformatf("%s: enabled %b", what, enabled));
    check(reset_busy == '0, $sformatf("%s: reset ended", what));
    check(port_speed[0] == spd && port_speed[1] == spd,
          $sformatf("%s: speeds %s and %s", what, port_speed[0].name(), port_speed[1].name()));
    check(!en || line_status[0] == 2'b00, $sformatf("%s: no line status while enabled", what));
  endtask

  task automatic plug(usb_speed_e spd);
    int unsigned before_changes;
    speed          = spd;
    before_changes = changes[0];
    // Bounce, shorter than a connect
    repeat (5) begin
      attach = 1'b1;
      repeat ($urandom_range(140, 1)) @(negedge clk);
      attach = 1'b0;
      repeat ($urandom_range(140, 1)) @(negedge clk);
    end
    // The line of the other speed first
    speed  = (spd == SpeedLow) ? SpeedFull : SpeedLow;
    attach = 1'b1;
    repeat (100) @(negedge clk);
    speed = spd;
    repeat (100) @(negedge clk);
    check(connected == '0, "bounce is no connect");
    attach = 1'b1;
    wait_us(4);
    check_ports(1'b1, 1'b0, spd == SpeedLow ? SpeedLow : SpeedFull, "plugged in");
    check(line_status == {2{spd == SpeedLow ? 2'b01 : 2'b10}}, "line status {D+, D-}");
    check(changes[0] == before_changes + 1, "one connect change");
  endtask

  task automatic unplug();
    int unsigned before_changes, limit;
    logic        high;
    before_changes = changes[0];
    high           = enabled[1];
    attach         = 1'b0;
    if (high) begin
      wait_us(200);
      check(connected == '1, "two microframes before a disconnect at high speed");
      limit = 300;
    end else begin
      repeat (118) @(negedge clk);
      check(connected == '1, "2 us before a disconnect");
      limit = 1;
    end
    wait_us(limit);
    check_ports(1'b0, 1'b0, SpeedFull, "unplugged");
    check(changes[0] == before_changes + 1, "one disconnect change");
    wait_us(10);
    check(ctrl[0].xcvr_select == XcvrFull && ctrl[0].term_select, "ready for the next device");
  endtask

  // Holds the reset for a time, and then waits for the end. The result is for the caller to check.
  task automatic reset_port(int unsigned us);
    int unsigned waited;
    port_reset = 1'b1;
    repeat (3) @(negedge clk);
    check(reset_busy == '1 && enabled == '0, "reset under way");
    wait_us(us);
    check(reset_busy == '1, "reset until software ends it");
    port_reset = 1'b0;
    waited     = 0;
    while (reset_busy != '0 && waited < 1000 * CyclesPerUs) begin
      waited++;
      @(negedge clk);
    end
    check(reset_busy == '0, "the end within 1 ms of software's");
  endtask

  task automatic check_chirps(int unsigned us);
    for (int p = 0; p < 2; p++) begin
      // The first K starts after the device has seen the reset and has chirped for 1.2 ms.
      check(kj_delay[p] < 100 * CyclesPerUs, $sformatf("host chirps %0d cycles late", kj_delay[p]));
      check(kj_min[p] >= 40 * CyclesPerUs && kj_max[p] <= 60 * CyclesPerUs,
            $sformatf("host chirps of %0d to %0d cycles", kj_min[p], kj_max[p]));
      check(kj_tail[p] >= 100 * CyclesPerUs && kj_tail[p] <= 500 * CyclesPerUs,
            $sformatf("%0d cycles from the chirps to the end", kj_tail[p]));
      // A device at high speed takes 3.1 ms to start its chirp.
      check(kj_pairs[p] >= 3 && 100 * kj_pairs[p] + 4600 > us,
            $sformatf("%0d pairs of K and J", kj_pairs[p]));
      check(high_speed[p], "the device is at high speed");
    end
  endtask

  task automatic check_traffic(string what);
    int unsigned before_sofs;
    int unsigned before_keep;
    before_sofs = sofs[0];
    before_keep = keep_alives[0];
    wait_us(3000);
    if (speed == SpeedLow) begin
      check(keep_alives[0] - before_keep inside {[2:4]}, $sformatf("%s: keep-alives", what));
    end else begin
      check((sofs[0] - before_sofs) / (speed == SpeedHigh ? 8 : 1) inside {[2:4]},
            $sformatf("%s: %0d SOFs", what, sofs[0] - before_sofs));
    end
  endtask

  // Port 1 has a suspended device only at high speed.
  logic unused_suspended;
  assign unused_suspended = dev_suspended[1];

  // The status of both ports: a port that is not enabled does nothing.
  task automatic check_suspend(logic susp, logic wk, logic res, string what);
    logic [1:0] en;
    en = {speed == SpeedHigh, 1'b1};
    check(enabled == en && connected == '1 && suspended == (susp ? en : '0) &&
          active == (susp ? '0 : en) && wake == (wk ? en : '0) && resuming == (res ? en : '0),
          $sformatf("%s: suspended %b, wake %b, resuming %b, enabled %b", what, suspended, wake,
                    resuming, enabled));
    check(port_speed[0] == speed && line_status[0] == 2'b00, $sformatf("%s: speed", what));
  endtask

  // A suspend, not before the end of what is under way
  task automatic suspend_port();
    int unsigned waited;
    idle    = 1'b0;
    suspend = 1'b1;
    wait_us(1200);
    check_suspend(1'b0, 1'b0, 1'b0, "a transaction is under way");
    // In a SOF, for which the port waits too
    waited = 0;
    while (!sof_valid[0] && waited < 100_000) begin
      waited++;
      @(negedge clk);
    end
    idle   = 1'b1;
    waited = 0;
    while (!suspended[0] && waited < 1000) begin
      waited++;
      @(negedge clk);
    end
    check(waited > 3 && waited < 1000, "suspended after the SOF");
    check_suspend(1'b1, 1'b0, 1'b0, "suspended");
    wait_us(5000);
    check_suspend(1'b1, 1'b0, 1'b0, "suspended for 5 ms");
    check(dev_suspended[0], "the device is suspended");
  endtask

  // Ends a resume, after which the device has to be at its speed and get SOFs again
  task automatic end_resume(int unsigned before_resumes, int unsigned min_us, string what);
    int unsigned waited;
    resume  = 1'b0;
    suspend = 1'b0;
    waited  = 0;
    @(negedge clk);
    while (suspended != '0 && waited < 600 * CyclesPerUs) begin
      check(resuming == suspended, "a resume until its end");
      waited++;
      @(negedge clk);
    end
    check(waited < 10 * CyclesPerUs, $sformatf("%s: %0d cycles to its end", what, waited));
    check_suspend(1'b0, 1'b0, 1'b0, $sformatf("%s: ended", what));
    check(resumes[0] == before_resumes + 1 && !dev_suspended[0] &&
          resume_cycles[0] >= min_us * CyclesPerUs, $sformatf("%s: the device sees it", what));
    check(high_speed[0] == (speed == SpeedHigh), $sformatf("%s: the device's speed", what));
    check_traffic(what);
    check_ports(1'b1, 1'b1, speed, what);
  endtask

  task automatic test_suspend();
    int unsigned count, changes_before, waited;
    noise          = 1'b0;
    changes_before = changes[0];
    // From software
    count = resumes[0];
    suspend_port();
    resume = 1'b1;
    wait_us(2);
    check_suspend(1'b1, 1'b0, 1'b1, "resume");
    wait_us(3000);
    check_suspend(1'b1, 1'b0, 1'b1, "resume for 3 ms");
    end_resume(count, 3000, "a resume");

    // From the device. The port has to answer within 100 us, and holds the K when the device ends
    // its own. A K that is too short is noise.
    count = resumes[0];
    suspend_port();
    dev_wake = 1'b1;
    repeat (100) @(negedge clk);
    dev_wake = 1'b0;
    wait_us(100);
    // SE0 before it doesn't count for it.
    stuck_se0 = 1'b1;
    repeat (97) @(negedge clk);
    dev_wake = 1'b1;
    repeat (3) @(negedge clk);
    stuck_se0 = 1'b0;
    repeat (80) @(negedge clk);
    dev_wake = 1'b0;
    wait_us(5000);
    check_suspend(1'b1, 1'b0, 1'b0, "a short K");
    dev_wake = 1'b1;
    waited   = 0;
    while (!req[0].tx_valid && waited < 100 * CyclesPerUs) begin
      waited++;
      @(negedge clk);
    end
    check(waited > 100 && waited < 100 * CyclesPerUs, "K within 100 us");
    wait_us(1000);
    dev_wake = 1'b0;
    wait_us(50);
    check_suspend(1'b1, 1'b1, 1'b0, "the device's resume");
    resume = 1'b1;
    repeat (2) @(negedge clk);
    check_suspend(1'b1, 1'b0, 1'b1, "software knows of it");
    wait_us(1000);
    end_resume(count, 2000, "a remote wake");
    check(changes[0] == changes_before, "no connect change with a suspend");

    // Other ends of a suspend: disabled, a reset, the end of the power (see below) and unplugged
    suspend_port();
    suspend      = 1'b0;
    disable_port = 1'b1;
    @(negedge clk);
    disable_port = 1'b0;
    @(negedge clk);
    check(suspended == '0, "disabled when suspended");
    check_ports(1'b1, 1'b0, speed == SpeedLow ? SpeedLow : SpeedFull, "disabled when suspended");
    reset_port(5000);
    wait_us(2);
    suspend_port();
    suspend = 1'b0;
    reset_port(5000);
    wait_us(2);
    check(suspended == '0, "a reset ends the suspend");
    check_ports(1'b1, 1'b1, speed, "a reset when suspended");
    check_traffic("a reset when suspended");
    suspend_port();
    attach = 1'b0;
    wait_us(4);
    suspend = 1'b0;
    check(suspended == '0, "unplugged when suspended");
    check_ports(1'b0, 1'b0, SpeedFull, "unplugged when suspended");

    // It goes in the first milliseconds, when the line of a high-speed device is SE0 anyway, and in
    // a resume, at whose end nothing is there.
    plug(speed);
    reset_port(5000);
    wait_us(1000);
    suspend = 1'b1;
    wait_us(1000);
    attach = 1'b0;
    wait_us(5000);
    suspend = 1'b0;
    check_ports(1'b0, 1'b0, SpeedFull, "unplugged at once");
    plug(speed);
    reset_port(5000);
    suspend_port();
    resume = 1'b1;
    wait_us(100);
    attach = 1'b0;
    wait_us(100);
    resume  = 1'b0;
    suspend = 1'b0;
    repeat (1000 * CyclesPerUs) begin
      @(negedge clk);
      check(speed == SpeedHigh || !active[0], "no traffic without a pull-up");
    end
    check(suspended == '0, "unplugged in a resume");
    check_ports(1'b0, 1'b0, SpeedFull, "unplugged in a resume");
  endtask

  // The test modes, on a port in any state. The port without the translator does the same.
  task automatic check_test_packet();
    logic [7:0]  want [$];
    logic [15:0] crc;
    // USB 2.0 section 7.1.20, without the stuffed bits. The first bit on the line is bit 0.
    want = {8'hc3};
    repeat (9) want.push_back(8'h00);
    repeat (8) want.push_back(8'haa);
    repeat (8) want.push_back(8'hee);
    want.push_back(8'hfe);
    repeat (11) want.push_back(8'hff);
    // 0111111 8 times, after the ones before it, and 00111111, 0111111 9 times and a 0
    for (int unsigned i = 0; i < 7; i++) want.push_back(~(8'h80 >> i));
    want.push_back(8'hfc);
    want.push_back(8'h7e);
    for (int unsigned i = 1; i < 7; i++) want.push_back(~(8'h80 >> i));
    want.push_back(8'h7e);
    crc = '1;
    for (int unsigned i = 1; i < 32'(want.size()); i++) crc = crc16_byte(crc, want[i]);
    want.push_back(~crc[7:0]);
    want.push_back(~crc[15:8]);
    check(want.size() == 56, "the length of the test packet");
    // The CRC16 of the specification: 0110110101110011
    check(want[54] == 8'hb6 && want[55] == 8'hce, "the CRC of the test packet");
    for (int p = 0; p < 2; p++) begin
      check(host_len[p] == 56, $sformatf("a test packet of %0d bytes", host_len[p]));
      foreach (want[i]) begin
        check(last_packet[p][i] == want[i],
              $sformatf("byte %0d of the test packet is 0x%x", i, last_packet[p][i]));
      end
    end
  endtask

  // Their packets go to a device at any speed, which the model reports.
  int unsigned known_broken [2] = '{0, 0};
  task automatic test_modes(string what);
    int unsigned broken_before [2];
    int unsigned count, changes_before;
    logic [1:0]  want;
    broken_before  = broken_rules;
    changes_before = changes[0];
    // J and K, without a break
    for (int unsigned i = 0; i < 2; i++) begin
      test_mode = (i == 0) ? TestJ : TestK;
      want      = (i == 0) ? LineStateJ : LineStateK;
      wait_us(2);
      repeat (20_000) begin
        @(negedge clk);
        for (int p = 0; p < 2; p++) begin
          check(phy_rsp[p].line_state == want && req[p].tx_valid &&
                req[p].xcvr_select == XcvrHigh && !req[p].term_select &&
                req[p].op_mode == OpModeRaw, $sformatf("%s: %s", what, test_mode.name()));
        end
      end
      check(active == '0 && suspended == '0, "no traffic in a test mode");
    end

    // Nothing but the high-speed terminations
    test_mode = TestSe0Nak;
    wait_us(2);
    repeat (20_000) begin
      @(negedge clk);
      check(!req[0].tx_valid && !req[1].tx_valid && req[0].xcvr_select == XcvrHigh &&
            !req[0].term_select && req[0].op_mode == OpModeNormal, "SE0_NAK");
    end

    // The packet, again and again. One that the PHY breaks off begins again.
    test_mode = TestPacket;
    wait_us(2);
    count = 0;
    repeat (20_000) begin
      @(negedge clk);
      stall = 1'($urandom);
      if (host_pkt[0]) begin
        count++;
        check(count < 3 || (host_gap[0] >= 11 && host_gap[0] < 200), "the gap of test packets");
        check_test_packet();
      end
      tx_lost = ($urandom_range(1500) == 0) ? '1 : '0;
      if (tx_lost != '0) begin
        @(negedge clk);
        tx_lost = '0;
        repeat (100) @(negedge clk);
      end
    end
    stall = 1'b0;
    check(count > 100, $sformatf("%0d test packets", count));
    check(changes[0] == changes_before, "no connect change in these modes");

    // It ends in a packet, and the first one of the next time is whole.
    while (!(req[0].tx_valid && req[1].tx_valid)) @(negedge clk);
    repeat (20) @(negedge clk);
    test_mode = TestNone;
    repeat (50) @(negedge clk);
    test_mode = TestPacket;
    while (!req[0].tx_valid) @(negedge clk);
    check(req[0].tx_data == 8'hc3, "the first byte of a test packet");
    while (!host_pkt[0]) @(negedge clk);
    repeat (2) @(negedge clk);
    check_test_packet();

    // SOFs without a device, and the disconnect while they are sent
    test_mode      = TestNone;
    attach         = 1'b0;
    wait_us(5);
    check(connected == '0 && enabled == '0 && req[0].xcvr_select == XcvrFull,
          "the end of a test mode");
    changes_before = changes[0];
    test_mode      = TestForceEnable;
    wait_us(100);
    check(connected == '1 && active == '1 && enabled == '1 && port_speed[0] == SpeedHigh,
          "FORCE_ENABLE");
    count = sofs[0];
    wait_us(1000);
    check(sofs[0] - count inside {[7:9]}, "SOFs with FORCE_ENABLE");
    check(connected == '0 && enabled == '1, "a disconnect with FORCE_ENABLE");
    attach = 1'b1;
    wait_us(1000);
    check(connected == '1 && enabled == '1, "a connect with FORCE_ENABLE");
    check(changes[0] == changes_before + 3,
          $sformatf("%0d changes of the connection", changes[0] - changes_before));
    attach    = 1'b0;
    test_mode = TestNone;
    wait_us(10);
    check_ports(1'b0, 1'b0, SpeedFull, "after FORCE_ENABLE");
    foreach (known_broken[p]) known_broken[p] += broken_rules[p] - broken_before[p];
  endtask

  initial begin
    usb_speed_e  speeds [3];
    int unsigned changes_before;
    speeds = '{SpeedFull, SpeedHigh, SpeedLow};
    repeat (5) @(negedge clk);
    rst_n = 1'b1;
    attach = 1'b1;
    wait_us(20);
    check(!req[0].drv_vbus && connected == '0, "no power, no device");
    attach = 1'b0;
    power  = 1'b1;
    run    = 1'b1;
    wait_us(20);
    check(req[0].drv_vbus, "VBUS is on");

    // A reset without a device
    reset_port(2000);
    check_ports(1'b0, 1'b0, SpeedFull, "empty port after a reset");
    // The device comes during the reset.
    changes_before = changes[0];
    port_reset     = 1'b1;
    wait_us(1000);
    attach     = 1'b1;
    port_reset = 1'b0;
    wait_us(20);
    check_ports(1'b1, 1'b0, SpeedFull, "plugged in during a reset");
    check(changes[0] == changes_before + 1, "one connect change after the reset");
    unplug();

    foreach (speeds[s]) begin
      plug(speeds[s]);
      for (int unsigned i = 0; i < 3; i++) begin
        int unsigned us;
        us    = (i == 0) ? 5000 : (i == 1) ? 1600 : 15_000;
        stall = (i == 2);
        noise = (i == 2);
        // A device at high speed needs 3.1 ms, and then chirps for 1.2 ms. This reset ends in
        // between.
        if (speed == SpeedHigh && i == 1) us = 4200;
        reset_port(us);
        stall = 1'b0;
        noise = 1'b0;
        wait_us(2);
        if (speed == SpeedHigh) check_chirps(us);
        check_ports(1'b1, 1'b1, speed, "after a reset");
        check(resets[0] > i, "the device sees the reset");
        check_traffic("after a reset");
      end

      // Software disables the port. The device goes back to its pull-up, and is still there.
      changes_before = changes[0];
      disable_port   = 1'b1;
      @(negedge clk);
      disable_port = 1'b0;
      @(negedge clk);
      check_ports(1'b1, 1'b0, speed == SpeedLow ? SpeedLow : SpeedFull, "disabled");
      wait_us(5000);
      check_ports(1'b1, 1'b0, speed == SpeedLow ? SpeedLow : SpeedFull, "disabled for 5 ms");
      check(line_status[0] == (speed == SpeedLow ? 2'b01 : 2'b10), "line status when disabled");
      check(changes[0] == changes_before, "no connect change when disabled");
      if (speed == SpeedHigh) begin
        unplug();
        plug(speeds[s]);
      end
      reset_port(5000);
      wait_us(2);
      check_ports(1'b1, 1'b1, speed, "enabled again");
      if (speed == SpeedHigh) begin
        noise = 1'b1;
        wait_us(3000);
        noise = 1'b0;
        check_ports(1'b1, 1'b1, speed, "noise is no disconnect");
      end
      unplug();

      plug(speeds[s]);
      reset_port(5000);
      wait_us(2);
      test_suspend();

      // Unplugged on a disabled port, and during a reset
      plug(speeds[s]);
      unplug();
      plug(speeds[s]);
      port_reset = 1'b1;
      wait_us(speed == SpeedHigh ? 500 : 2000);
      attach = 1'b0;
      wait_us(8000);
      port_reset = 1'b0;
      wait_us(1000);
      check_ports(1'b0, 1'b0, SpeedFull, "unplugged in a reset");

      // Power off
      plug(speeds[s]);
      power = 1'b0;
      repeat (2) @(negedge clk);
      check(!req[0].drv_vbus, "VBUS is off");
      check_ports(1'b0, 1'b0, SpeedFull, "power off");
      attach = 1'b0;
      power  = 1'b1;
      wait_us(20);
    end

    // The PHY breaks off a chirp: it goes on.
    plug(SpeedHigh);
    fork
      reset_port(5000);
      begin
        while (!req[0].tx_valid) @(negedge clk);
        repeat (4) begin
          repeat ($urandom_range(4000, 100)) @(negedge clk);
          tx_lost = '1;
          @(negedge clk);
          tx_lost = '0;
        end
      end
    join
    wait_us(2);
    check_ports(1'b1, 1'b1, SpeedHigh, "after a broken chirp");

    // The power goes off in the host's chirp. A device that doesn't chirp must work after it.
    port_reset = 1'b1;
    while (!req[0].tx_valid) @(negedge clk);
    repeat ($urandom_range(4000, 100)) @(negedge clk);
    power = 1'b0;
    repeat (2) @(negedge clk);
    port_reset = 1'b0;
    attach     = 1'b0;
    power      = 1'b1;
    wait_us(1000);
    plug(SpeedFull);
    reset_port(5000);
    wait_us(2);
    check_ports(1'b1, 1'b1, SpeedFull, "after the power went off in a chirp");
    check_traffic("after the power went off in a chirp");
    unplug();
    plug(SpeedHigh);

    // A line that stays K for longer than a chirp, and the K of a low-speed device
    port_reset = 1'b1;
    wait_us(10);
    stuck_k = 1'b1;
    wait_us(9000);
    port_reset = 1'b0;
    wait_us(1000);
    check(reset_busy == '0 && enabled == '0, "a reset ends although the line is K");
    stuck_k = 1'b0;
    attach  = 1'b0;
    wait_us(1000);
    plug(SpeedLow);
    port_reset = 1'b1;
    wait_us(10);
    stuck_k = 1'b1;
    wait_us(100);
    stuck_k = 1'b0;
    reset_port(3000);
    wait_us(2);
    check_ports(1'b1, 1'b1, SpeedLow, "a low-speed device does not chirp");

    // The test modes: without a device, on an enabled port and on a suspended one
    attach = 1'b0;
    wait_us(10);
    test_modes("no device");
    plug(SpeedFull);
    reset_port(3000);
    test_modes("enabled");
    plug(SpeedHigh);
    reset_port(5000);
    suspend_port();
    suspend = 1'b0;
    test_modes("suspended");
    // The power goes before them.
    test_mode = TestPacket;
    wait_us(10);
    while (req[0].tx_valid) @(negedge clk);
    while (!req[0].tx_valid) @(negedge clk);
    repeat (20) @(negedge clk);
    power = 1'b0;
    repeat (2) @(negedge clk);
    check(!req[0].drv_vbus && !req[0].tx_valid, "no power in a test mode");
    // The packet that the loss of power cut off begins again.
    power = 1'b1;
    while (!req[0].tx_valid) @(negedge clk);
    check(req[0].tx_data == 8'hc3, "the first byte of a test packet after a loss of power");
    test_mode = TestNone;
    wait_us(20);
    plug(SpeedLow);
    reset_port(3000);
    wait_us(2);

    // Babble disables the port, and says so only then.
    babble = 1'b1;
    #1;
    check(enable_change == 2'b01, "babble, on the port that is enabled");
    @(negedge clk);
    check(enable_change == 2'b00, "no change on a disabled port");
    babble = 1'b0;
    check_ports(1'b1, 1'b0, SpeedLow, "disabled by babble");
    reset_port(3000);
    wait_us(2);
    check_ports(1'b1, 1'b1, SpeedLow, "enabled after babble");
    disable_port = 1'b1;
    #1;
    check(enable_change == 2'b00, "no change when software disables the port");
    disable_port = 1'b0;
    babble       = 1'b1;
    port_reset   = 1'b1;
    #1;
    check(enable_change == 2'b00, "a reset goes before babble");
    port_reset = 1'b0;
    power      = 1'b0;
    #1;
    check(enable_change == 2'b00, "the end of the power goes before babble");
    @(negedge clk);
    babble = 1'b0;

    for (int p = 0; p < 2; p++) begin
      check(broken_rules[p] == known_broken[p], "no broken rules");
    end
    if (errors == 0) begin
      $display("PASS usb_ehci_port_ctrl_tb");
    end else begin
      $display("FAIL usb_ehci_port_ctrl_tb: %0d errors", errors);
    end
    $finish;
  end

endmodule
