// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Test of usb_ehci_utmi_cdc (run.sh), between port control, the frame timer and the link on one
// clock and the UTMI+ device model on another. The device's clock is slower, faster or nearly the
// same. Devices of each speed are reset, get and send packets of every length up to the longest,
// and are suspended and resumed. The test checks every byte in both directions, and that a packet
// that the PHY breaks off, or a PHY that is reset, spoils nothing after it. The model checks the
// gaps and the end of the resume.
// Prints PASS or FAIL.

module usb_ehci_utmi_cdc_tb;
  import usb_ehci_pkg::*;

  localparam int unsigned NumClocks = 3;
  // Half periods of the device's clock, for one of 10000 on the other side. 60 MHz is 6 per us, so
  // that a cycle here is a cycle there.
  localparam int unsigned HalfPeriods [NumClocks] = '{10_010, 9_990, 10_001};
  localparam int unsigned CyclesPerUs = 60;

  logic                 clk;
  int unsigned          errors = 0;
  logic [NumClocks-1:0] finished = '0;

  initial begin
    clk = 1'b0;
    forever #10000 clk = !clk;
  end

  for (genvar n = 0; n < NumClocks; n++) begin : gen_clocks
    logic clk_phy;
    logic rst_n = 1'b0;
    logic rst_phy_n = 1'b0;
    logic fast = 1'b0;  // the device's clock is so fast that a packet runs dry
    initial begin
      clk_phy = 1'b0;
      #(1000 + 3777 * n);
      forever begin
        #(HalfPeriods[n] / 2);
        if (!fast) #(HalfPeriods[n] - HalfPeriods[n] / 2);
        clk_phy = !clk_phy;
      end
    end

    task automatic check(logic ok, string what);
      if (!ok) begin
        errors++;
        $display("ERROR clock %0d at %0d us: %s", n, $time / 1_200_000, what);
      end
    endtask

    logic            power = 1'b0;
    logic            port_reset = 1'b0;
    logic            suspend = 1'b0;
    logic            resume = 1'b0;
    logic            attach = 1'b0;
    logic            stall = 1'b0;
    logic            lose = 1'b0;
    logic            dev_err = 1'b0;
    usb_speed_e      speed = SpeedHigh;
    logic            connected, enabled, active, reset_busy;
    usb_speed_e      port_speed;
    logic [2:0]      src_valid, src_last, src_ack, src_done, src_abort;
    logic [2:0][7:0] src_data;
    logic            pkt_valid = 1'b0;
    logic            pkt_last = 1'b0;
    logic [7:0]      pkt_data = '0;
    logic            link_busy;
    logic            rx_active, rx_valid, rx_end, rx_err, rx_busy;
    logic [7:0]      rx_data;
    utmi_req_t       ctrl, req, phy_req;
    utmi_rsp_t       rsp, phy_rsp, dev_rsp;
    logic            dev_send = 1'b0;
    int unsigned     dev_len = 0;
    logic            host_busy, host_pkt, dev_busy, high_speed;
    int unsigned     host_len, host_gap, resets, keep_alives, broken_rules;
    logic [15:0]     time_left;

    assign src_valid[2] = pkt_valid;
    assign src_data[2]  = pkt_data;
    assign src_last[2]  = pkt_last;

    logic conn_change, suspended, wake, resuming, enable_change, eof2, halted, uframe;
    logic [1:0]  line_status;
    logic [13:0] frindex;
    logic [15:0] missed;
    logic        unused_bits;
    assign unused_bits = ^{conn_change, wake, resuming, enable_change, eof2, halted, uframe,
                           line_status, frindex, missed, rx_active, rx_busy, host_busy, dev_busy,
                           high_speed, host_gap, resets, src_done[1], src_abort[1]};

    usb_ehci_port_ctrl u_port (
      .clk_i            (clk),
      .rst_ni           (rst_n),
      .power_i          (power),
      .reset_i          (port_reset),
      .suspend_i        (suspend),
      .resume_i         (resume),
      .test_i           (TestNone),
      .idle_i           (!pkt_valid && !src_valid[1] && !link_busy),
      .disable_i        (1'b0),
      .babble_i         (1'b0),
      .connected_o      (connected),
      .conn_change_o    (conn_change),
      .enabled_o        (enabled),
      .active_o         (active),
      .suspended_o      (suspended),
      .wake_o           (wake),
      .resuming_o       (resuming),
      .enable_change_o  (enable_change),
      .reset_busy_o     (reset_busy),
      .speed_o          (port_speed),
      .line_status_o    (line_status),
      .tx_valid_o       (src_valid[0]),
      .tx_data_o        (src_data[0]),
      .tx_last_o        (src_last[0]),
      .tx_ack_i         (src_ack[0]),
      .tx_done_i        (src_done[0]),
      .tx_abort_i       (src_abort[0]),
      .utmi_ctrl_o      (ctrl),
      .line_state_i     (rsp.line_state),
      .host_disconnect_i(rsp.host_disconnect)
    );

    usb_ehci_frame_timer u_timer (
      .clk_i         (clk),
      .rst_ni        (rst_n),
      .run_i         (1'b1),
      .halted_o      (halted),
      .frindex_we_i  (1'b0),
      .frindex_i     ('0),
      .frindex_o     (frindex),
      .uframe_start_o(uframe),
      .sof_en_i      (active),
      .speed_i       (port_speed),
      .time_left_o   (time_left),
      .eof2_o        (eof2),
      .missed_o      (missed),
      .tx_valid_o    (src_valid[1]),
      .tx_data_o     (src_data[1]),
      .tx_last_o     (src_last[1]),
      .tx_ack_i      (src_ack[1]),
      .tx_done_i     (src_done[1]),
      .tx_abort_i    (src_abort[1])
    );

    logic unused_ready;
    usb_ehci_link u_link (
      .clk_i        (clk),
      .rst_ni       (rst_n),
      .src_valid_i  (src_valid),
      .src_data_i   (src_data),
      .src_last_i   (src_last),
      .src_ack_o    (src_ack),
      .src_done_o   (src_done),
      .src_abort_o  (src_abort),
      .busy_o       (link_busy),
      .ready_o      (unused_ready),
      .hold_i       (1'b0),
      .low_on_full_i(1'b0),
      .rx_active_o  (rx_active),
      .rx_valid_o   (rx_valid),
      .rx_data_o    (rx_data),
      .rx_end_o     (rx_end),
      .rx_err_o     (rx_err),
      .rx_busy_o    (rx_busy),
      .utmi_ctrl_i  (ctrl),
      .utmi_req_o   (req),
      .utmi_rsp_i   (rsp)
    );

    usb_ehci_utmi_cdc u_dut (
      .clk_i     (clk),
      .rst_ni    (rst_n),
      .utmi_req_i(req),
      .utmi_rsp_o(rsp),
      .clk_phy_i (clk_phy),
      .rst_phy_ni(rst_phy_n),
      .phy_req_o (phy_req),
      .phy_rsp_i (phy_rsp)
    );

    always_comb begin
      phy_rsp         = dev_rsp;
      phy_rsp.tx_lost = lose;
    end

    usb_ehci_utmi_device u_device (
      .clk_i        (clk_phy),
      .rst_ni       (rst_phy_n),
      .utmi_req_i   (phy_req),
      .utmi_rsp_o   (dev_rsp),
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

    // The host's packets as the device gets them, without the SOFs
    logic [7:0]  got [$];
    int unsigned got_packets = 0;
    int unsigned sofs = 0;
    initial begin
      forever begin
        @(negedge clk_phy);
        if (host_pkt && host_len == 0) begin
          check(breaks, "a packet without a byte");
        end else if (host_pkt && u_device.host_data[0] == pid_byte(PidSof)) begin
          sofs++;
          check(host_len == 3, $sformatf("an SOF of %0d bytes", host_len));
        end else if (host_pkt) begin
          got = {};
          for (int unsigned i = 0; i < host_len; i++) got.push_back(u_device.host_data[i]);
          got_packets++;
        end
      end
    end

    // The device's, as the link gives them
    logic [7:0]  received [$];
    int unsigned received_packets = 0;
    initial begin
      logic [7:0] bytes [$];
      forever begin
        @(negedge clk);
        if (rx_valid) bytes.push_back(rx_data);
        if (rx_end) begin
          received = bytes;
          bytes    = {};
          received_packets++;
          check(rx_err == dev_err, "the receive error");
        end
      end
    end

    task automatic wait_us(int unsigned us);
      repeat (us * CyclesPerUs) @(negedge clk);
    endtask

    // There is time for a packet of this length and an answer.
    task automatic wait_time(int unsigned len);
      int unsigned per_byte;
      per_byte = (speed == SpeedHigh) ? 2 : (speed == SpeedFull) ? 60 : 500;
      while (!(32'(time_left) > 1000 + len * per_byte &&
               time_left < ((speed == SpeedHigh) ? 16'd7200 : 16'd58_000))) @(negedge clk);
    endtask

    // In the raw mode the link's bytes are taken when the PHY has taken one.
    int unsigned raw_taken = 0;
    initial begin
      forever begin
        @(posedge clk_phy);
        if (!phy_req.tx_valid) raw_taken = 0;
        else if (phy_req.op_mode == OpModeRaw && phy_rsp.tx_ready) raw_taken++;
      end
    end
    int unsigned raw_cnt = 0;  // cycles of the link in the raw mode
    initial begin
      forever begin
        @(negedge clk);
        raw_cnt = (req.tx_valid && req.op_mode == OpModeRaw) ? raw_cnt + 1 : 0;
        if (raw_cnt inside {[1:20]}) begin
          check(!rsp.tx_ready || raw_taken != 0, "a raw byte that the PHY has not taken");
        end
      end
    end

    logic breaks = 1'b0;  // the next packet is broken off
    task automatic host_packet(int unsigned len, output logic aborted);
      logic [7:0] want [$];
      int unsigned before_packets;
      want = {pid_byte(PidData0)};
      for (int unsigned i = 1; i < len; i++) want.push_back(8'($urandom));
      before_packets = got_packets;
      pkt_valid      = 1'b1;
      aborted        = 1'b0;
      for (int unsigned i = 0; i < len && !aborted; i++) begin
        pkt_data = want[i];
        pkt_last = (i == len - 1);
        #1;
        while (!src_ack[2] && !src_abort[2]) begin
          @(negedge clk);
          #1;
        end
        aborted = src_abort[2];
        @(negedge clk);
      end
      pkt_valid = 1'b0;
      if (aborted) return;
      #1;
      while (!src_done[2] && !src_abort[2]) begin
        @(negedge clk);
        #1;
      end
      aborted = src_abort[2];
      @(negedge clk);
      if (aborted) return;
      for (int unsigned i = 0; i < 200 && got_packets == before_packets; i++) @(negedge clk);
      check((got_packets == before_packets + 1 && got == want) || breaks,
            $sformatf("a packet of %0d bytes to the device, which got %0d", len, got.size()));
    endtask

    task automatic device_packet(int unsigned len);
      logic [7:0]  want [$];
      int unsigned before_packets;
      want = {};
      for (int unsigned i = 0; i < len; i++) begin
        want.push_back(8'($urandom));
        u_device.dev_data[i] = want[i];
      end
      before_packets = received_packets;
      @(negedge clk_phy);
      dev_len  = len;
      dev_send = 1'b1;
      @(negedge clk_phy);
      dev_send = 1'b0;
      while (received_packets == before_packets) @(negedge clk);
      check(received == want,
            $sformatf("a packet of %0d bytes from the device, received %0d", len, received.size()));
    endtask

    task automatic connect(usb_speed_e with_speed);
      attach = 1'b0;
      wait_us(500);
      check(!connected, "a device that was unplugged");
      speed  = with_speed;
      attach = 1'b1;
      while (!connected) @(negedge clk);
      check(rsp.vbus_valid, "VBUS");
      port_reset = 1'b1;
      wait_us(3000);
      port_reset = 1'b0;
      while (reset_busy) @(negedge clk);
      check(enabled && port_speed == with_speed, "a port that is enabled at the device's speed");
    endtask

    task automatic packets(int unsigned count, int unsigned longest);
      logic aborted;
      repeat (count) begin
        int unsigned len;
        len = ($urandom_range(3) == 0) ? longest : $urandom_range(longest, 1);
        wait_time(2 * len);
        stall = 1'($urandom);
        host_packet(len, aborted);
        check(!aborted, "a packet that was not sent");
        // Its answer, and what we say to that, as close as they may come
        repeat ((speed == SpeedLow) ? 200 : 40) @(negedge clk_phy);
        dev_err = ($urandom_range(7) == 0);
        device_packet($urandom_range(len, 1));
        dev_err = 1'b0;
        host_packet(1, aborted);
        host_packet(3, aborted);
      end
      stall = 1'b0;
    endtask

    task automatic suspend_and_resume();
      int unsigned count;
      count   = u_device.resumes;
      suspend = 1'b1;
      while (!suspended) @(negedge clk);
      wait_us(3200);
      resume = 1'b1;
      wait_us(500);
      resume = 1'b0;
      while (suspended) @(negedge clk);
      suspend = 1'b0;
      check(enabled && u_device.resumes == count + 1, "a resume");
      wait_us(100);
    endtask

    initial begin
      logic        aborted;
      int unsigned count;
      wait_us(1);
      rst_n = 1'b1;
      #(12_345);
      rst_phy_n = 1'b1;
      power     = 1'b1;
      wait_us(100);
      check(!connected, "a port without a device");

      connect(SpeedLow);
      count = keep_alives;
      packets(10, 11);
      wait_us(1500);
      check(keep_alives > count, "keep-alives");
      suspend_and_resume();
      packets(3, 11);
      connect(SpeedFull);
      packets(20, 67);
      packets(1, 400);
      suspend_and_resume();
      packets(3, 67);
      connect(SpeedHigh);
      check(u_device.kj_pairs >= 3, "the host's chirp");
      count = sofs;
      wait_us(1250);
      check(sofs - count inside {[9:11]}, "SOFs");
      packets(60, 1027);
      packets(60, 20);
      suspend_and_resume();
      packets(5, 1027);

      // The PHY breaks a packet off, at the start, in the middle, and in the bytes that the FIFO
      // still has when the link has given its last one. The next packet is whole.
      for (int unsigned i = 0; i < 60; i++) begin
        int unsigned len, lost_after;
        len        = $urandom_range(100, 1);
        lost_after = $urandom_range(len + 4);
        wait_time(300);
        breaks = 1'b1;
        fork
          host_packet(len, aborted);
          begin
            while (!phy_req.tx_valid) @(negedge clk_phy);
            repeat (lost_after) @(negedge clk_phy);
            lose = phy_req.tx_valid;
            @(negedge clk_phy);
            check(!phy_req.tx_valid, "a packet that goes on after it was broken off");
            lose = 1'b0;
          end
        join
        repeat (50) @(negedge clk);
        breaks = 1'b0;
        check(aborted || lost_after + 30 > len, "the link must know of a packet broken off");
        host_packet($urandom_range(20, 1), aborted);
        check(!aborted, "the packet after one that was broken off");
      end

      // A packet that runs dry is given up, and the PHY sees nothing of its rest.
      for (int unsigned i = 0; i < 5; i++) begin
        wait_time(1000);
        breaks = 1'b1;
        count  = got_packets;
        fast   = 1'b1;
        host_packet(300 + i, aborted);
        repeat (100) @(negedge clk);
        fast = 1'b0;
        check(aborted, "a packet that runs dry");
        check(got_packets <= count + 1, "the rest of a packet that ran dry");
        repeat (300) @(negedge clk);
        breaks = 1'b0;
        host_packet($urandom_range(20, 1), aborted);
        check(!aborted, "the packet after one that ran dry");
      end
      connect(SpeedHigh);

      // The PHY is reset with the port, in a packet or not.
      for (int unsigned i = 0; i < 4; i++) begin
        wait_time(300);
        pkt_valid = 1'(i);
        pkt_last  = 1'b0;
        repeat (30) @(negedge clk);
        rst_phy_n = 1'b0;
        rst_n     = 1'b0;
        pkt_valid = 1'b0;
        #1;
        check(!rsp.rx_active && !rsp.vbus_valid && rsp.line_state == LineStateSe0 &&
              !phy_req.tx_valid && !phy_req.drv_vbus &&
              phy_req.xcvr_select == XcvrFull && phy_req.op_mode == OpModeNormal,
              "the signals in reset");
        attach = 1'b0;
        repeat (10) @(negedge clk);
        if (i >= 2) begin
          rst_phy_n = 1'b1;
          repeat (10) @(negedge clk);
          rst_n = 1'b1;
        end else begin
          rst_n = 1'b1;
          repeat (10) @(negedge clk);
          rst_phy_n = 1'b1;
        end
        wait_us(100);
        connect((i == 1) ? SpeedFull : SpeedHigh);
        packets(5, 60);
      end
      check(broken_rules == 0, $sformatf("%0d broken rules", broken_rules));
      finished[n] = 1'b1;
    end
  end

  initial begin
    while (finished != '1) @(negedge clk);
    if (errors == 0) begin
      $display("PASS usb_ehci_utmi_cdc_tb");
    end else begin
      $display("FAIL usb_ehci_utmi_cdc_tb: %0d errors", errors);
    end
    $finish;
  end

  initial begin
    repeat (1_500_000 * 30) @(posedge clk);
    $display("ERROR: the test does not end");
    $display("FAIL usb_ehci_utmi_cdc_tb");
    $finish;
  end
endmodule
