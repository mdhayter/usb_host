// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Test of usb_ehci_xact (run.sh), with the rest of a port and the UTMI+ device model. At each
// speed, random transactions of every kind, with split tokens and for low-speed devices behind a
// hub. The device checks each packet, and answers rightly, wrongly, too late or not at all. Many
// are asked for when they only just fit before the next SOF, and answered as late as is allowed:
// none may run into the SOF. Then transactions whose packets are lost, whose port is disabled, and
// whose answer never ends.
// Prints PASS or FAIL.

module usb_ehci_xact_tb;
  import usb_ehci_pkg::*;

  localparam int unsigned NumXacts = 500;  // at each speed
  localparam int unsigned NumStreams = 80;

  logic        clk;
  logic        rst_n = 1'b0;
  logic        port_reset = 1'b0;
  logic        disable_port = 1'b0;
  logic        attach = 1'b0;
  usb_speed_e  speed = SpeedHigh;
  logic        stall = 1'b0;
  logic        tx_lost = 1'b0;
  logic        stuck_rx = 1'b0;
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
  utmi_rsp_t       phy_rsp, rsp;

  logic        stream = 1'b0;
  logic        stream_open = 1'b0;
  logic [10:0] stream_len = '0;
  usb_ehci_xact dut (
    .stream_i     (stream),
    .stream_open_i(stream_open),
    .stream_len_i (stream_len),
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
    .disable_i        (disable_port),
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

  logic        host_busy, host_pkt, dev_busy, high_speed;
  logic        dev_send = 1'b0;
  logic        dev_err = 1'b0;
  int unsigned host_len, host_gap, resets, keep_alives, broken_rules;
  int unsigned dev_len = 0;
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
  always_comb begin
    rsp         = phy_rsp;
    rsp.tx_lost = tx_lost;
    if (stuck_rx) rsp.rx_active = 1'b1;
  end

  logic unused_bits;
  assign unused_bits = ^{halted, frindex, connected, conn_change, line_status, src_done[0],
                         src_abort[0], host_busy, high_speed, resets, keep_alives};

  // The packet buffer: one memory for each direction
  logic [7:0]  tx_mem [8192];
  logic [7:0]  rx_mem [8192];
  int unsigned writes = 0;
  int unsigned write_max = 0;
  always @(posedge clk) begin
    // What is not there yet is wrong.
    buf_rdata <= tx_mem[buf_raddr] ^ {8{stream && 11'(buf_raddr[9:0]) >= stream_len}};
  end
  initial forever begin
    @(posedge clk);
    if (buf_we) begin
      rx_mem[buf_waddr] = buf_wdata;
      writes++;
      if (32'(buf_waddr[9:0]) > write_max) write_max = 32'(buf_waddr[9:0]);
      if (buf_waddr[12:10] != xreq.slot) write_max = 9999;
    end
  end

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      if (errors < 30) begin
        $display("ERROR at %0t: %s (%s, %s, len %0d, split %b%b type %0d, iso %b, low %b)", $time,
                 what, speed.name(), xreq.kind.name(), xreq.len, xreq.split.en,
                 xreq.split.complete, xreq.split.ep_type, xreq.iso, xreq.low_on_full);
      end
    end
  endtask

  // A device that keeps to the rules is never on the line at EOF2.
  always @(negedge clk) begin
    if (enable_change) check(stuck_rx, "a transaction reaches EOF2");
  end

  // SOFs must go out as soon as they are due.
  int unsigned since_sof = 0;
  int unsigned sofs = 0;
  logic        sof_wait = 1'b0;
  logic        lose_sofs = 1'b0;  // the test disturbs them
  initial forever begin
    @(negedge clk);
    since_sof++;
    if (uframe_start && enabled && (speed == SpeedHigh || frindex[2:0] == 3'd1)) begin
      since_sof = 0;
      sof_wait  = 1'b1;
      check(lose_sofs || dut.state_q inside {dut.StIdle, dut.StFit, dut.StResult},
            "no transaction over an SOF");
    end
    if (sof_wait && src_ack[1]) begin
      sof_wait = 1'b0;
      sofs++;
      check(lose_sofs || since_sof < (speed == SpeedHigh ? 40 : speed == SpeedLow ? 10 : 150),
            $sformatf("an SOF %0d cycles late", since_sof));
    end
  end

  ////////////////
  // The device //
  ////////////////

  typedef enum int {
    AnsGood,      // a handshake or a data packet
    AnsNak,       // another handshake
    AnsNone,
    AnsLate,      // after the timeout
    AnsBadPid,
    AnsLongHand,  // a handshake of two bytes
    AnsWrongType,  // data for an OUT
    AnsBadCrc,
    AnsRxErr,
    AnsOverflow,
    AnsShort      // a data packet of the identifier and one byte
  } answer_e;

  // Waits for a packet of the host that is not an SOF, and compares it.
  task automatic expect_packet(int unsigned len, logic [7:0] bytes [1030], string what);
    int unsigned waited;
    logic        seen;
    waited = 0;
    seen   = 1'b0;
    while (!seen && waited < 100_000) begin
      @(negedge clk);
      waited++;
      seen = host_pkt && u_device.host_data[0] != pid_byte(PidSof);
    end
    check(seen && host_len == len, $sformatf("%s of %0d bytes, not %0d", what, host_len, len));
    for (int unsigned i = 0; i < len; i++) begin
      if (u_device.host_data[i] != bytes[i]) begin
        check(1'b0, $sformatf("%s: byte %0d is 0x%02x, not 0x%02x", what, i,
                              u_device.host_data[i], bytes[i]));
        break;
      end
    end
  endtask

  int unsigned acks = 0;
  logic [7:0]  payload [1030];  // of the device's data packet

  // The device's side of one transaction
  task automatic device(answer_e ans, logic [3:0] pid, int unsigned len, int unsigned delay);
    logic [7:0]  bytes [1030];
    logic [18:0] split_bits;
    logic [15:0] crc;
    xact_req_t   r;
    logic        start, complete, unused_r;
    logic [10:0] bad_byte;
    r        = xreq;
    unused_r = ^r;
    start    = r.split.en && !r.split.complete;
    complete = r.split.en && r.split.complete;
    if (r.split.en) begin
      split_bits = {r.split.ep_type, r.split.e, r.split.s, r.split.port, r.split.complete,
                    r.split.hub_addr};
      bytes[0] = 8'h78;
      bytes[1] = {r.split.complete, r.split.hub_addr};
      bytes[2] = {r.split.s, r.split.port};
      bytes[3] = {crc5_split(split_bits), r.split.ep_type, r.split.e};
      expect_packet(4, bytes, "SPLIT");
    end
    unique case (r.kind)
      XactSetup: bytes[0] = 8'h2d;
      XactOut:   bytes[0] = 8'he1;
      XactIn:    bytes[0] = 8'h69;
      default:   bytes[0] = 8'hb4;
    endcase
    bytes[1] = {r.endp[0], r.addr};
    bytes[2] = {crc5_token({r.endp, r.addr}), r.endp[3:1]};
    expect_packet(3, bytes, "token");
    if ((r.kind == XactSetup || r.kind == XactOut) && !complete) begin
      bytes[0] = r.data1 ? 8'h4b : 8'hc3;
      crc      = '1;
      for (int unsigned i = 0; i < 32'(r.len); i++) begin
        bytes[i + 1] = tx_mem[{r.slot, 10'(i)}];
        crc          = crc16_byte(crc, bytes[i + 1]);
      end
      bytes[r.len + 11'd1] = ~crc[7:0];
      bytes[r.len + 11'd2] = ~crc[15:8];
      expect_packet(32'(r.len) + 3, bytes, "data");
    end
    if (ans == AnsNone || (start && r.split.ep_type[0]) ||
        (r.iso && !start && r.kind == XactOut)) return;

    // The answer
    repeat (delay) @(negedge clk);
    u_device.dev_data[0] = {~pid, pid};
    dev_len              = 1;
    dev_err              = (ans == AnsRxErr);
    if (pid[1:0] == 2'b11) begin
      crc = '1;
      for (int unsigned i = 0; i < len; i++) begin
        payload[i]               = 8'($urandom);
        u_device.dev_data[i + 1] = payload[i];
        crc                      = crc16_byte(crc, payload[i]);
      end
      u_device.dev_data[len + 1] = ~crc[7:0];
      u_device.dev_data[len + 2] = ~crc[15:8];
      dev_len = len + 3;
      if (ans == AnsBadCrc) begin
        bad_byte = 11'($urandom_range(len + 2, 1));
        u_device.dev_data[bad_byte] ^= 8'h01 << $urandom_range(7);
      end
      if (ans == AnsShort) dev_len = 2;
    end
    if (ans == AnsBadPid) u_device.dev_data[0] ^= 8'h01 << $urandom_range(7);
    if (ans == AnsLongHand) begin
      u_device.dev_data[1] = 8'h00;
      dev_len              = 2;
    end
    dev_send = 1'b1;
    @(negedge clk);
    dev_send = 1'b0;
    if (r.kind == XactIn && ans == AnsGood && pid[1:0] == 2'b11 && !r.iso && !r.split.en) begin
      bytes[0] = 8'hd2;
      expect_packet(1, bytes, "ACK");
      acks++;
      check(host_gap <= (speed == SpeedHigh ? 24 : (speed == SpeedLow || r.low_on_full) ? 300 : 38),
            $sformatf("an ACK after %0d cycles", host_gap));
    end
  endtask

  //////////////
  // The test //
  //////////////

  int unsigned not_attempted = 0;
  int unsigned timeouts = 0;

  // Sends xreq and waits for the result.
  task automatic request(output xact_rsp_t result);
    int unsigned waited;
    req_valid = 1'b1;
    while (!req_ready) @(negedge clk);
    @(negedge clk);
    req_valid = 1'b0;
    waited    = 0;
    while (!rsp_valid && waited < 200_000) begin
      waited++;
      @(negedge clk);
    end
    check(rsp_valid, "a result");
    result = xrsp;
    repeat ($urandom_range(3)) begin
      @(negedge clk);
      check(rsp_valid && xrsp == result && !req_ready, "the result stays until it is taken");
    end
    rsp_ready = 1'b1;
    @(negedge clk);
    rsp_ready = 1'b0;
    check(!rsp_valid, "the result is taken");
  endtask

  // Upper bounds of the time that a transaction needs
  function automatic int unsigned most_time();
    int unsigned n;
    n = (xreq.kind == XactPing) ? 0 : 32'(xreq.len);
    if (speed == SpeedLow || xreq.low_on_full) return 8000 + 384 * n;
    if (speed == SpeedFull) return 1000 + 48 * n;
    return 300 + n + n / 4;
  endfunction

  task automatic random_request();
    xreq.kind        = xact_kind_e'($urandom_range(3));
    xreq.addr        = 7'($urandom);
    xreq.endp        = 4'($urandom);
    xreq.data1       = 1'($urandom);
    xreq.slot        = 3'($urandom);
    xreq.iso         = ($urandom_range(7) == 0) && (xreq.kind == XactIn || xreq.kind == XactOut);
    xreq.low_on_full = (speed == SpeedFull) && ($urandom_range(3) == 0);
    xreq.split       = '0;
    if (speed == SpeedHigh && $urandom_range(2) == 0) begin
      xreq.split    = $bits(xact_split_t)'($urandom);
      xreq.split.en = 1'b1;
      xreq.iso      = (xreq.split.ep_type == 2'd1);
      if (xreq.kind == XactPing) xreq.kind = XactIn;
    end
    unique case ($urandom_range(7))
      0:       xreq.len = 11'd1024;
      1, 2:    xreq.len = 11'($urandom_range(1024));
      default: xreq.len = 11'($urandom_range(20));
    endcase
    if (speed == SpeedLow || xreq.low_on_full) begin
      xreq.len = 11'($urandom_range(8));
    end else if (speed == SpeedFull && xreq.len > 11'd20) begin
      xreq.len = ($urandom_range(5) == 0) ? 11'd1023 : 11'($urandom_range(64));
    end
  endtask

  task automatic one_xact();
    answer_e     ans;
    logic [3:0]  pid;
    logic        data, silent, wrong_uframe;
    int unsigned len, delay, late, left, writes_before;
    xact_rsp_t   got;
    xact_flags_t want;

    random_request();
    ans = AnsGood;
    if ($urandom_range(1) == 0) ans = answer_e'($urandom_range(10));
    data   = (xreq.kind == XactIn) && !(xreq.split.en && !xreq.split.complete);
    silent = (xreq.split.en && !xreq.split.complete) ? xreq.split.ep_type[0] :
             (xreq.iso && xreq.kind == XactOut);
    if (!data && ans inside {AnsBadCrc, AnsOverflow, AnsShort}) ans = AnsGood;
    if (xreq.len == 11'd1024 && ans == AnsOverflow) ans = AnsGood;
    if (data && ans == AnsWrongType) ans = AnsGood;

    // The answer's identifier and payload
    pid = data ? 4'(($urandom_range(1) << 3) | 3) : 4'b0010;
    if (ans == AnsNak || ans == AnsLongHand) begin
      unique case ($urandom_range(2))
        0:       pid = PidNak;
        1:       pid = PidStall;
        default: pid = PidNyet;
      endcase
    end
    len = ($urandom_range(1) == 0) ? 32'(xreq.len) : $urandom_range(32'(xreq.len));
    if (ans == AnsOverflow) len = 32'(xreq.len) + $urandom_range(3, 1);
    if (ans == AnsWrongType) begin
      pid = PidData0;
      len = 0;
    end

    // The latest legal answer, and one that is too late
    if (speed == SpeedLow || xreq.low_on_full) begin
      delay = $urandom_range(3) == 0 ? 630 : $urandom_range(630, 80);
      late  = 760;
    end else if (speed == SpeedFull) begin
      delay = $urandom_range(3) == 0 ? 80 : $urandom_range(80, 10);
      late  = 100;
    end else begin
      delay = $urandom_range(3) == 0 ? 98 : $urandom_range(98, 2);
      late  = 125;
    end
    if (ans == AnsLate) delay = late;

    // Half of them when they just fit, with the latest answer
    if ($urandom_range(1) == 0) begin
      while (!(32'(time_left) >= most_time() && 32'(time_left) < most_time() + 40)) @(negedge clk);
    end else begin
      repeat ($urandom_range(200)) @(negedge clk);
    end

    // A periodic one is for the microframe with its number, and no other. The next one may begin
    // before the request is looked at.
    xreq.periodic = 1'($urandom);
    wrong_uframe  = xreq.periodic && ($urandom_range(5) == 0);
    xreq.uframe   = frindex[2:0] + (wrong_uframe ? 3'($urandom_range(7, 2)) : 3'd0);
    if (!xreq.periodic) xreq.uframe = 3'($urandom);

    writes_before = writes;
    write_max     = 0;
    left          = 32'(time_left);
    fork
      begin
        request(got);
      end
      begin
        // Nothing comes to the device if it doesn't fit.
        while (!(rsp_valid || src_valid[2])) @(negedge clk);
        if (src_valid[2]) device(ans, pid, len, delay);
      end
    join

    want = '0;
    if (got.flags.not_attempted) begin
      not_attempted++;
      want.not_attempted = 1'b1;
      check(wrong_uframe || (xreq.periodic && xreq.uframe != frindex[2:0]) ||
            left < most_time() + 10,
            $sformatf("not attempted with %0d cycles left", left));
      check(got == {want, 4'h0, 11'd0}, "a result without anything else");
    end else if (wrong_uframe) begin
      check(1'b0, "sent in another microframe");
    end else if (silent) begin
      check(got == '0, "no answer expected");
    end else if (ans == AnsNone || ans == AnsLate) begin
      timeouts++;
      want.timeout = 1'b1;
      check(got == {want, 4'h0, 11'd0}, $sformatf("timeout: %p", got));
    end else begin
      want.pid_err  = (ans inside {AnsBadPid, AnsLongHand, AnsWrongType});
      want.crc_err  = (ans inside {AnsBadCrc, AnsShort});
      want.rx_err   = (ans == AnsRxErr);
      want.overflow = (ans == AnsOverflow);
      check(got.flags == want, $sformatf("answer %s of 0x%01x and %0d bytes: flags %b, not %b",
                                         ans.name(), pid, len, got.flags, want));
      if (ans inside {AnsGood, AnsNak}) begin
        check(got.pid == pid, $sformatf("identifier 0x%01x, not 0x%01x", got.pid, pid));
        check(got.len == (pid[1:0] == 2'b11 ? 11'(len) : '0), "length");
        if (pid[1:0] == 2'b11) begin
          for (int unsigned i = 0; i < len; i++) begin
            if (rx_mem[{xreq.slot, 10'(i)}] != payload[i]) begin
              check(1'b0, $sformatf("byte %0d in the buffer", i));
              break;
            end
          end
        end
      end
      if (ans == AnsShort) check(got.len == '0, "no payload in a short packet");
    end
    check(writes == writes_before || (data && write_max < 32'(xreq.len)),
          "only the payload's place is written");
    while (dev_busy) @(negedge clk);
    repeat (speed == SpeedHigh ? 10 : 200) @(negedge clk);
  endtask

  // An isochronous OUT at full speed whose payload comes in parts, as the root port's translator
  // has it: each part comes in the time that the one before takes, or too late, or the frame ends.
  int unsigned streams = 0;
  int unsigned dry = 0;
  int unsigned ends = 0;
  task automatic stream_xact();
    xact_rsp_t   got;
    logic [15:0] crc;
    int unsigned len, part, waited, delay, lost;
    logic        too_late, frame_ends, good, unused_got;
    lost       = 0;
    xreq       = '{kind: XactOut, addr: 7'($urandom), endp: 4'($urandom), slot: 3'($urandom),
                   iso: 1'b1, default: '0};
    len        = $urandom_range(700);
    part       = (len < 188) ? len : $urandom_range(188, 20);
    if (part > len) part = len;
    too_late   = (part != len) && ($urandom_range(3) == 0);
    frame_ends = (part != len) && !too_late && ($urandom_range(3) == 0);
    xreq.len    = 11'(part);
    stream_len  = 11'(part);
    stream_open = (part != len);
    stream      = 1'b1;
    if (frame_ends) begin
      // It fits as far as it is known.
      while (32'(time_left) < 1000 + 48 * part + 100 ||
             32'(time_left) > 1000 + 48 * part + 1000) @(negedge clk);
      if (len < part + 100) len = part + 100;
    end else begin
      while (32'(time_left) < 3000 + 48 * len) @(negedge clk);
    end
    fork
      begin
        request(got);
        stream = 1'b0;
      end
      begin
        while (stream_open && !rsp_valid) begin
          // What there is takes 40 cycles for each byte, or more, after the token.
          delay = too_late ? 1500 + 48 * part : $urandom_range(40 * part, 1);
          while (delay != 0 && !rsp_valid) begin
            @(negedge clk);
            delay--;
          end
          part        = $urandom_range(188, 20);
          if (32'(stream_len) + part > len) part = len - 32'(stream_len);
          stream_len += 11'(part);
          stream_open = (32'(stream_len) != len);
        end
      end
      begin
        waited = 0;
        while (!(host_pkt && host_len == 3 && u_device.host_data[0] == 8'he1) &&
               waited < 5000) begin
          @(negedge clk);
          waited++;
        end
        do begin
          @(negedge clk);
          waited++;
        end while (!host_pkt && waited < 60_000);
      end
    join
    crc = '1;
    for (int unsigned i = 1; i < host_len; i++) crc = crc16_byte(crc, u_device.host_data[i]);
    good = (crc == Crc16Residual);
    unused_got = ^{got.pid, got.len};
    check(waited < 60_000 && host_len >= 3 && u_device.host_data[0] == 8'hc3, "a data packet");
    for (int unsigned i = 0; i + 3 < host_len; i++) begin
      if (u_device.host_data[i + 1] != tx_mem[{xreq.slot, 10'(i)}]) lost++;
    end
    check(lost == 0, "the payload as far as it was sent");
    if (too_late || frame_ends) begin
      check(!good && host_len < len + 3 && got.flags.aborted && $onehot(got.flags),
            $sformatf("cut after %0d of %0d bytes, CRC %0d, flags %b", host_len - 3, len, good,
                      got.flags));
      dry  += 32'(too_late);
      ends += 32'(frame_ends);
    end else begin
      check(good && host_len == len + 3 && got.flags == '0,
            $sformatf("%0d of %0d bytes, CRC %0d, flags %b", host_len - 3, len, good, got.flags));
      streams++;
    end
    repeat (200) @(negedge clk);
  endtask

  // A device that sends an ACK after the token. Nothing may follow from the host.
  task automatic answer_token(int unsigned delay);
    while (!(host_pkt && host_len == 3 &&
             u_device.host_data[0][3:0] inside {PidOut, PidSetup})) begin
      @(negedge clk);
    end
    repeat (delay) @(negedge clk);
    u_device.dev_data[0] = pid_byte(PidAck);
    dev_len              = 1;
    dev_err              = 1'b0;
    dev_send             = 1'b1;
    @(negedge clk);
    dev_send = 1'b0;
    while (!rsp_valid) begin
      @(negedge clk);
      check(!(host_pkt && host_len == 11), "no data after an answer to the token");
    end
  endtask

  task automatic start_port();
    attach = 1'b1;
    repeat (300) @(negedge clk);
    port_reset = 1'b1;
    repeat (360_000) @(negedge clk);
    port_reset = 1'b0;
    while (reset_busy) @(negedge clk);
    repeat (5) @(negedge clk);
    check(enabled && port_speed == speed, "the port is enabled");
  endtask

  initial begin
    usb_speed_e  speeds [3];
    xact_rsp_t   got;
    int unsigned missed_before;
    speeds = '{SpeedHigh, SpeedFull, SpeedLow};
    foreach (tx_mem[i]) tx_mem[i] = 8'($urandom);
    repeat (5) @(negedge clk);
    rst_n = 1'b1;
    repeat (200) @(negedge clk);
    // A port that is not enabled
    request(got);
    check(got.pid == '0 && got.len == '0, "nothing received");
    check(got.flags.aborted && $onehot(got.flags), "no transaction on a disabled port");

    foreach (speeds[s]) begin
      speed = speeds[s];
      start_port();
      for (int unsigned i = 0; i < NumXacts; i++) begin
        stall = (speed == SpeedHigh) && (i % 4 != 0);
        one_xact();
      end
      stall = 1'b0;
      if (speed == SpeedFull) begin
        repeat (NumStreams) stream_xact();
        $display("%0d streams, %0d that ran dry, %0d at the end of the frame", streams, dry, ends);
        check(streams > 20 && dry > 5 && ends > 5, "enough streams");
      end
      check(broken_rules == 0, "no broken rules");
      check(missed == '0, "no missed SOFs");

      // A low-speed device that answers the token of an OUT or a SETUP, which it took for a data
      // packet: an error, and the data isn't sent.
      if (speed != SpeedHigh) begin
        for (int unsigned i = 0; i < 40; i++) begin
          xreq             = '{kind: (i % 2 == 0) ? XactOut : XactSetup, len: 11'd8, default: '0};
          xreq.low_on_full = (speed == SpeedFull);
          while (32'(time_left) < 20_000) @(negedge clk);
          fork
            request(got);
            answer_token((i < 4) ? 160 : $urandom_range(160, 20));
          join
          check(got.flags.pid_err && $onehot(got.flags), $sformatf("a token answered: %p", got));
          while (dev_busy) @(negedge clk);
          repeat (1000) @(negedge clk);
        end
      end

      // A packet that the PHY loses. Each packet of the transaction in turn
      lose_sofs = 1'b1;
      for (int unsigned i = 0; i < 12; i++) begin
        xreq = '{kind: XactOut, len: 11'd8, default: '0};
        if (speed == SpeedHigh) xreq.split = '{en: 1'b1, default: '0};
        while (32'(time_left) < 20_000 && (speed != SpeedHigh || time_left < 16'd1000)) begin
          @(negedge clk);
        end
        fork
          request(got);
          begin
            repeat (i % 3) begin
              while (!src_done[2] && !rsp_valid) @(negedge clk);
              @(negedge clk);
            end
            while (!src_ack[2] && !rsp_valid) @(negedge clk);
            @(negedge clk);
            tx_lost = 1'b1;
            @(negedge clk);
            tx_lost = 1'b0;
          end
        join
        check(got.flags.aborted || (i % 3 == 2 && speed != SpeedHigh), "a lost packet aborts");
        check($onehot(got.flags), "and nothing else");
        repeat (8000) @(negedge clk);
      end

      // An answer that never ends
      xreq = '{kind: XactIn, len: 11'd8, default: '0};
      while (time_left < 16'd5000) @(negedge clk);
      fork
        request(got);
        begin
          while (!src_done[2]) @(negedge clk);
          repeat (20) @(negedge clk);
          stuck_rx = 1'b1;
          repeat (3000) @(negedge clk);
          stuck_rx = 1'b0;
        end
      join
      check(got.flags.timeout && $onehot(got.flags), "an answer without an end");

      // The port is disabled in a transaction.
      while (time_left < 16'd5000) @(negedge clk);
      xreq = '{kind: XactOut, len: 11'd1000, default: '0};
      if (speed != SpeedHigh) xreq.len = 11'd8;
      fork
        request(got);
        begin
          while (!src_ack[2] && !rsp_valid) @(negedge clk);
          disable_port = 1'b1;
          @(negedge clk);
          disable_port = 1'b0;
        end
      join
      check(got.flags != '0, "a transaction on a port that is disabled ends in an error");
      attach = 1'b0;
      repeat (300_000) @(negedge clk);
      lose_sofs     = 1'b0;
      missed_before = 32'(missed);
      rst_n         = 1'b0;
      repeat (5) @(negedge clk);
      rst_n = 1'b1;
      repeat (200) @(negedge clk);
      check(missed_before < 20, "few SOFs lost");
    end

    $display("%0d SOFs, %0d ACKs, %0d timeouts, %0d not attempted", sofs, acks, timeouts,
             not_attempted);
    check(not_attempted > 20 && timeouts > 20 && acks > 50, "enough of each");
    if (errors == 0) begin
      $display("PASS usb_ehci_xact_tb");
    end else begin
      $display("FAIL usb_ehci_xact_tb: %0d errors", errors);
    end
    $finish;
  end

endmodule
