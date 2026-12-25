// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Test of a whole port (run.sh): the transaction engine, frame timer, port control, link and ULPI
// adapter, with a ULPI PHY and a device behind it. At each speed the port is reset and enabled,
// the device has 64 bytes of memory that OUT transactions write and IN transactions read, the PHY
// takes the bus at random, and the device goes away. Each module has its own test for the details.
// Prints PASS or FAIL.

module usb_ehci_port_tb;
  import usb_ehci_pkg::*;

  localparam int unsigned NumXacts = 150;  // at each speed

  logic        clk;
  logic        rst_n = 1'b0;
  logic        port_reset = 1'b0;
  logic        attach = 1'b0;
  usb_speed_e  speed = SpeedHigh;
  logic        stall = 1'b0;
  logic        noise = 1'b0;
  int unsigned errors = 0;

  logic        req_valid = 1'b0;
  logic        rsp_ready = 1'b0;
  logic        req_ready, rsp_valid;
  xact_req_t   xreq = '0;
  xact_rsp_t   xrsp;

  initial begin
    clk = 1'b0;
    forever #5 clk = !clk;
  end

  logic            enabled, low_on_full;
  usb_speed_e      port_speed;
  logic [15:0]     time_left, missed;
  logic            eof2;
  logic            uframe_start;
  logic [13:0]     frindex;
  logic [2:0]      src_valid, src_last, src_ack, src_done, src_abort;
  logic [2:0][7:0] src_data;
  logic            rx_active, rx_valid, rx_end, rx_err, rx_busy;
  logic [7:0]      rx_data;
  logic [12:0]     buf_raddr, buf_waddr;
  logic [7:0]      buf_rdata, buf_wdata;
  logic            buf_we;
  utmi_req_t       ctrl, req;
  utmi_rsp_t       rsp;

  usb_ehci_xact u_xact (
    .stream_i     (1'b0),
    .stream_open_i(1'b0),
    .stream_len_i ('0),
    .clk_i        (clk),
    .rst_ni       (rst_n),
    .req_valid_i  (req_valid),
    .req_ready_o  (req_ready),
    .req_i        (xreq),
    .rsp_valid_o  (rsp_valid),
    .rsp_ready_i  (rsp_ready),
    .rsp_o        (xrsp),
    .enabled_i    (enabled),
    .speed_i      (port_speed),
    .time_left_i  (time_left),
    .uframe_i     (frindex[2:0]),
    .low_on_full_o(low_on_full),
    .tx_valid_o   (src_valid[2]),
    .tx_data_o    (src_data[2]),
    .tx_last_o    (src_last[2]),
    .tx_ack_i     (src_ack[2]),
    .tx_done_i    (src_done[2]),
    .tx_abort_i   (src_abort[2]),
    .rx_active_i  (rx_active),
    .rx_valid_i   (rx_valid),
    .rx_data_i    (rx_data),
    .rx_end_i     (rx_end),
    .rx_err_i     (rx_err),
    .rx_busy_i    (rx_busy),
    .buf_raddr_o  (buf_raddr),
    .buf_rdata_i  (buf_rdata),
    .buf_we_o     (buf_we),
    .buf_waddr_o  (buf_waddr),
    .buf_wdata_o  (buf_wdata)
  );

  logic halted;
  usb_ehci_frame_timer u_timer (
    .clk_i         (clk),
    .rst_ni        (rst_n),
    .run_i         (1'b1),
    .halted_o      (halted),
    .frindex_we_i  (1'b0),
    .frindex_i     ('0),
    .frindex_o     (frindex),
    .uframe_start_o(uframe_start),
    .sof_en_i      (enabled),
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

  logic       connected, conn_change, enable_change, reset_busy;
  logic [1:0] line_status;
  logic port_active, port_suspended, port_wake, port_resuming, unused_port;
  assign unused_port = ^{port_active, port_suspended, port_wake, port_resuming};
  usb_ehci_port_ctrl u_port (
    .clk_i            (clk),
    .rst_ni           (rst_n),
    .power_i          (1'b1),
    .reset_i          (port_reset),
    .suspend_i        (1'b0),
    .resume_i         (1'b0),
    .test_i           (TestNone),
    .idle_i           (!link_busy),
    .disable_i        (1'b0),
    .babble_i         (eof2 && rsp.rx_active),
    .connected_o      (connected),
    .conn_change_o    (conn_change),
    .active_o         (port_active),
    .suspended_o      (port_suspended),
    .wake_o           (port_wake),
    .resuming_o       (port_resuming),
    .enable_change_o  (enable_change),
    .enabled_o        (enabled),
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

  logic link_busy;
  logic unused_ready;
  usb_ehci_link u_link (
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

  // The PHY's side: the ULPI bus, and the UTMI+ signals behind it
  utmi_req_t   phy_req;
  utmi_rsp_t   phy_rsp;
  logic        dir, nxt, stp;
  logic [7:0]  link_data, link_oe, phy_data;
  logic        reg_done;
  logic [7:0]  reg_rdata;
  int unsigned phy_resets, rx_cmds, interrupted, bus_errors;
  usb_ehci_ulpi #(
    .PhyCfg(UlpiPhyTusb1210)
  ) u_ulpi (
    .clk_i         (clk),
    .rst_ni        (rst_n),
    .utmi_req_i    (req),
    .utmi_rsp_o    (rsp),
    .reg_req_i     (1'b0),
    .reg_we_i      (1'b0),
    .reg_addr_i    ('0),
    .reg_wdata_i   ('0),
    .reg_done_o    (reg_done),
    .reg_rdata_o   (reg_rdata),
    .ulpi_dir_i    (dir),
    .ulpi_nxt_i    (nxt),
    .ulpi_data_i   (phy_data),
    .ulpi_data_o   (link_data),
    .ulpi_data_oe_o(link_oe),
    .ulpi_stp_o    (stp)
  );

  usb_ehci_ulpi_phy u_phy (
    .clk_i         (clk),
    .rst_ni        (rst_n),
    .ulpi_dir_o    (dir),
    .ulpi_nxt_o    (nxt),
    .ulpi_stp_i    (stp),
    .ulpi_data_i   (link_data),
    .ulpi_data_oe_i(link_oe[7]),
    .ulpi_data_o   (phy_data),
    .utmi_req_o    (phy_req),
    .utmi_rsp_i    (phy_rsp),
    .host_busy_i   (host_busy),
    .noise_i       (noise),
    .break_i       (1'b0),
    .dead_i        (1'b0),
    .resets_o      (phy_resets),
    .rx_cmds_o     (rx_cmds),
    .interrupted_o (interrupted),
    .errors_o      (bus_errors)
  );

  logic        host_busy, host_pkt, dev_busy, high_speed;
  logic        dev_send = 1'b0;
  logic        dev_err = 1'b0;
  int unsigned host_len, host_gap, resets, keep_alives, broken_rules;
  int unsigned dev_len = 0;
  usb_ehci_utmi_device u_device (
    .clk_i        (clk),
    .rst_ni       (rst_n),
    .utmi_req_i   (phy_req),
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

  logic unused_bits;
  assign unused_bits = ^{halted, frindex, uframe_start, line_status, src_done[0], src_abort[0],
                         resets, reg_done, reg_rdata, link_oe[6:0], host_gap, conn_change,
                         dev_busy};

  // The packet buffer: one memory for each direction
  logic [7:0] tx_mem [8192];
  logic [7:0] rx_mem [8192];
  always @(posedge clk) begin
    buf_rdata <= tx_mem[buf_raddr];
    if (buf_we) rx_mem[buf_waddr] <= buf_wdata;
  end

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      if (errors < 30) $display("ERROR at %0t: %s (%s)", $time, what, speed.name());
    end
  endtask

  // A device that keeps to the rules is never on the line at EOF2.
  always @(negedge clk) begin
    if (enable_change) check(1'b0, "a transaction reaches EOF2");
  end

  ////////////////
  // The device //
  ////////////////

  localparam logic [6:0] DevAddr = 7'h2a;
  localparam logic [3:0] DevEndp = 4'h3;
  logic [7:0]  dev_mem [64];
  int unsigned dev_mem_len = 0;
  logic        dev_nak = 1'b0;
  int unsigned acks = 0;

  task automatic answer(int unsigned len);
    repeat (speed == SpeedHigh ? $urandom_range(60, 2) : speed == SpeedFull ?
            $urandom_range(60, 12) : $urandom_range(500, 90)) @(negedge clk);
    dev_len  = len;
    dev_send = 1'b1;
    @(negedge clk);
    dev_send = 1'b0;
  endtask

  // It keeps the payload of an OUT, returns it to an IN, and answers NAK while dev_nak is high.
  initial begin
    logic        out_next;
    logic [15:0] crc;
    int unsigned n;
    out_next = 1'b0;
    forever begin
      @(negedge clk);
      if (host_pkt && u_device.host_data[0] != pid_byte(PidSof)) begin
        if (out_next) begin
          out_next = 1'b0;
          n        = host_len - 3;
          crc      = '1;
          for (int unsigned i = 1; i < host_len; i++) crc = crc16_byte(crc, u_device.host_data[i]);
          check(crc == Crc16Residual && n <= 64, "the CRC16 of a data packet");
          if (!dev_nak) begin
            for (int unsigned i = 0; i < n; i++) dev_mem[i] = u_device.host_data[i + 1];
            dev_mem_len = n;
          end
          u_device.dev_data[0] = pid_byte(dev_nak ? PidNak : PidAck);
          answer(1);
        end else if (u_device.host_data[0] == pid_byte(PidAck)) begin
          acks++;
        end else begin
          check({u_device.host_data[2], u_device.host_data[1]} ==
                {crc5_token({DevEndp, DevAddr}), DevEndp, DevAddr}, "a token");
          if (u_device.host_data[0] == pid_byte(PidOut)) begin
            out_next = 1'b1;
          end else if (dev_nak) begin
            u_device.dev_data[0] = pid_byte(PidNak);
            answer(1);
          end else begin
            u_device.dev_data[0] = pid_byte(PidData1);
            crc                  = '1;
            for (int unsigned i = 0; i < dev_mem_len; i++) begin
              u_device.dev_data[i + 1] = dev_mem[i];
              crc                      = crc16_byte(crc, dev_mem[i]);
            end
            u_device.dev_data[dev_mem_len + 1] = ~crc[7:0];
            u_device.dev_data[dev_mem_len + 2] = ~crc[15:8];
            answer(dev_mem_len + 3);
          end
        end
      end
    end
  end

  //////////////
  // The test //
  //////////////

  int unsigned not_attempted = 0;
  int unsigned naks = 0;

  // Runs xreq until it is attempted.
  task automatic transact(output xact_rsp_t result);
    result                     = '0;
    result.flags.not_attempted = 1'b1;
    while (result.flags.not_attempted) begin
      req_valid = 1'b1;
      while (!req_ready) @(negedge clk);
      @(negedge clk);
      req_valid = 1'b0;
      while (!rsp_valid) @(negedge clk);
      result    = xrsp;
      rsp_ready = 1'b1;
      @(negedge clk);
      rsp_ready = 1'b0;
      if (result.flags.not_attempted) begin
        not_attempted++;
        repeat (100) @(negedge clk);
      end
    end
  endtask

  // An OUT, with an IN after it that must return the same
  task automatic out_and_in(int unsigned max_len);
    xact_rsp_t got;
    dev_nak   = ($urandom_range(5) == 0);
    xreq      = '0;
    xreq.kind = XactOut;
    xreq.addr = DevAddr;
    xreq.endp = DevEndp;
    xreq.slot = 3'($urandom);
    xreq.len  = 11'($urandom_range(max_len));
    for (int unsigned i = 0; i < 32'(xreq.len); i++) tx_mem[{xreq.slot, 10'(i)}] = 8'($urandom);
    transact(got);
    check(got.flags == '0 && got.pid == (dev_nak ? PidNak : PidAck), $sformatf("OUT: %p", got));
    if (dev_nak) naks++;
    if (dev_nak) return;
    xreq.kind = XactIn;
    transact(got);
    check(got.flags == '0 && got.pid == PidData1 && got.len == xreq.len, $sformatf("IN: %p", got));
    for (int unsigned i = 0; i < 32'(xreq.len); i++) begin
      check(rx_mem[{xreq.slot, 10'(i)}] == tx_mem[{xreq.slot, 10'(i)}], "a byte read back");
    end
  endtask

  initial begin
    usb_speed_e  speeds [3];
    int unsigned waited, acks_before;
    logic [15:0] missed_before;
    speeds = '{SpeedHigh, SpeedFull, SpeedLow};
    repeat (5) @(negedge clk);
    rst_n = 1'b1;
    repeat (500) @(negedge clk);
    foreach (speeds[s]) begin
      speed  = speeds[s];
      attach = 1'b1;
      repeat (500) @(negedge clk);
      check(connected && !enabled, "connected");
      port_reset = 1'b1;
      repeat (360_000) @(negedge clk);
      port_reset = 1'b0;
      while (reset_busy) @(negedge clk);
      repeat (50) @(negedge clk);
      check(enabled && port_speed == speed && high_speed == (speed == SpeedHigh), "enabled");
      acks_before   = acks;
      missed_before = missed;  // the last device may have gone in an SOF
      for (int unsigned i = 0; i < NumXacts; i++) begin
        noise = (i >= NumXacts / 3);
        stall = (speed == SpeedHigh) && i[0];
        out_and_in(speed == SpeedLow ? 8 : 64);
        // Half of them follow at once, right after an ACK.
        if ($urandom_range(1) == 0) repeat ($urandom_range(3000)) @(negedge clk);
      end
      noise = 1'b0;
      stall = 1'b0;
      repeat (1000) @(negedge clk);
      check(acks > acks_before + NumXacts / 2, "the device sees the ACKs");
      check(missed == missed_before, "no missed SOFs");
      attach = 1'b0;
      waited = 0;
      while (connected && waited < 300_000) begin
        @(negedge clk);
        waited++;
      end
      check(!connected && !enabled, "disconnected");
      repeat (1000) @(negedge clk);
    end
    $display("%0d ACKs, %0d NAKs, %0d not attempted, %0d keep-alives, %0d TXCMDs interrupted", acks,
             naks, not_attempted, keep_alives, interrupted);
    check(naks > 20 && not_attempted > 10 && keep_alives > 20 && interrupted > 20 && rx_cmds > 100,
          "enough of each");
    check(phy_resets == 1 && bus_errors == 0 && broken_rules == 0, "no rule broken");
    if (errors == 0) $display("PASS usb_ehci_port_tb");
    else $display("FAIL usb_ehci_port_tb: %0d errors", errors);
    $finish;
  end

  // A test that never ends
  initial begin
    #2s;
    $display("FAIL usb_ehci_port_tb: timeout");
    $finish;
  end

endmodule
