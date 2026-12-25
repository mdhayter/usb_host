// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Test of usb_ehci_fsls_phy (run.sh) between a UTMI+ client and a model of the line, at full and
// low speed and with low-speed packets on a full-speed bus.
// - What the PHY sends is taken from the times of the edges on the line: each must be a whole
//   number of bits after the one before, and SYNC, stuffed bits, the preamble and the end of the
//   packet are checked.
// - What the device sends has the rate error, the jitter and the skew between D+ and D- that USB
//   allows. Some of its packets are broken, and the client must then see an error.
// - A device that began to send while the PHY did, and goes on, is seen as sending.
// - The bus reset with a device that chirps, resume, the serial mode, power off, and the PHY
//   registers.
// The bits are made and checked here without the code of the PHY. Prints PASS or FAIL.

module usb_ehci_fsls_phy_tb;
  import usb_ehci_pkg::*;

  localparam int unsigned NumPackets = 150;  // each way, in each mode

  // The times, with 600 units in a ns
  localparam int unsigned Half = 5000;           // of the 60 MHz clock
  localparam int unsigned FullBit = 50_000;
  localparam int unsigned LowBit = 400_000;
  localparam int unsigned FullSkew = 8400;       // 14 ns
  localparam int unsigned LowSkew = 126_000;     // 210 ns

  int unsigned  errors = 0;
  logic         clk;
  logic         rst_n = 1'b1;
  utmi_req_t    req;
  utmi_rsp_t    rsp;
  phy_reg_req_t reg_req = '0;
  phy_reg_rsp_t reg_rsp;
  logic         tx_oe, tx_dp, tx_dn;
  logic         rx_dp, rx_dn;

  initial begin
    clk = 1'b0;
    forever #(Half) clk = !clk;
  end

  usb_ehci_fsls_phy dut (
    .clk_i        (clk),
    .rst_ni       (rst_n),
    .utmi_req_i   (req),
    .utmi_rsp_o   (rsp),
    .phy_reg_req_i(reg_req),
    .phy_reg_rsp_o(reg_rsp),
    .usb_tx_oe_o  (tx_oe),
    .usb_tx_dp_o  (tx_dp),
    .usb_tx_dn_o  (tx_dn),
    .usb_rx_dp_i  (rx_dp),
    .usb_rx_dn_i  (rx_dn)
  );

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      if (errors < 30) begin
        $display("ERROR at %0d ns: %s (XcvrSelect %0d)", $time / 600, what, req.xcvr_select);
      end
    end
  endtask

  // Waits until this time, to within 100 units.
  task automatic wait_until(longint unsigned at);
    while ($time + 10_000 <= at) #10_000;
    while ($time + 1000 <= at) #1000;
    while ($time + 100 <= at) #100;
  endtask

  //////////////
  // The line //
  //////////////

  logic attach = 1'b0;
  logic low_device = 1'b0;    // the pull-up is on D-
  logic dev_oe = 1'b0;
  logic dev_dp = 1'b0;
  logic dev_dn = 1'b0;
  logic may_fight = 1'b0;     // the device may drive against the host, as in its chirp
  logic line_dp, line_dn;

  always_comb begin
    line_dp = attach && !low_device;
    line_dn = attach && low_device;
    if (dev_oe) begin
      {line_dp, line_dn} = {dev_dp, dev_dn};
    end
    if (tx_oe) begin
      {line_dp, line_dn} = {tx_dp, tx_dn};
    end
  end

  // The pads, whose delays differ
  initial rx_dp = 1'b0;
  initial rx_dn = 1'b0;
  always @(line_dp) rx_dp <= #(1800) line_dp;
  always @(line_dn) rx_dn <= #(4800) line_dn;

  always @(posedge clk) begin
    if (!may_fight && tx_oe && dev_oe) check(1'b0, "both drive the line");
  end

  // SE0s in LineState: one for each packet, and none from an edge between J and K
  int unsigned se0s = 0;
  initial begin
    logic [1:0] last;
    last = LineStateSe0;
    forever begin
      @(posedge clk);
      if (rsp.line_state == LineStateSe0 && last != LineStateSe0) se0s++;
      last = rsp.line_state;
    end
  end

  /////////////////////////
  // What the PHY drives //
  /////////////////////////

  // The states of the line with their lengths, from tx_oe's rise to its fall: {dp, dn}
  logic [1:0]      levels [$];
  longint unsigned lengths [$];
  longint unsigned since;
  event            released;

  initial begin
    logic [2:0] seen;
    seen  = '0;
    since = 0;
    forever begin
      @(tx_oe or tx_dp or tx_dn);
      // Registers change together, but not always in the same step of the simulator.
      #1;
      if ({tx_oe, tx_dp, tx_dn} == seen) continue;
      if (seen[2]) begin
        levels.push_back(seen[1:0]);
        lengths.push_back($time - since);
      end
      since = $time;
      if (seen[2] && !tx_oe) ->released;
      seen = {tx_oe, tx_dp, tx_dn};
    end
  end

  // The next bit of what was recorded, as a level. gone: there is none.
  task automatic take_bit(int unsigned bit_time, output logic [1:0] level, output logic gone);
    gone  = (levels.size() == 0);
    level = 2'b11;
    if (!gone) begin
      level = levels[0];
      if (lengths[0] < 64'(bit_time)) begin
        check(1'b0, $sformatf("a level of %0d units", lengths[0]));
        lengths[0] = 64'(bit_time);
      end
      lengths[0] -= 64'(bit_time);
      if (lengths[0] == 0) begin
        void'(levels.pop_front());
        void'(lengths.pop_front());
      end
    end
  endtask

  // One packet up to its SE0, or its first max_bytes bytes. j is the level of the idle bus.
  task automatic take_bytes(int unsigned bit_time, logic [1:0] j, int unsigned max_bytes,
                            output logic [7:0] data [$]);
    logic [1:0]  level, last;
    logic        gone;
    logic [7:0]  value;
    int unsigned ones, bits;
    data = {};
    last = j;
    ones = 0;
    bits = 0;
    while (max_bytes == 0 || data.size() < max_bytes) begin
      if (levels.size() == 0 || levels[0] == 2'b00) break;
      take_bit(bit_time, level, gone);
      check(!gone && (level == j || level == ~j), "J or K in a packet");
      if (ones == 6) begin
        check(level != last, "a stuffed bit");
        ones = 0;
      end else begin
        value = {level == last, value[7:1]};
        ones  = (level == last) ? ones + 1 : 0;
        bits++;
        if (bits == 8) begin
          data.push_back(value);
          bits = 0;
        end
      end
      last = level;
    end
    check(bits == 0, "whole bytes");
    check(ones != 6 || max_bytes != 0, "a stuffed bit before the end");
    check(data.size() != 0 && data[0] == 8'h80, "a SYNC");
    if (data.size() != 0) void'(data.pop_front());
  endtask

  task automatic take_level(int unsigned bit_time, logic [1:0] want, int unsigned bits,
                            string what);
    logic [1:0] level;
    logic       gone;
    repeat (bits) begin
      take_bit(bit_time, level, gone);
      check(!gone && level == want, what);
    end
  endtask

  // Checks what was recorded against the bytes that the client has sent.
  task automatic check_sent(logic [7:0] want [$]);
    logic [1:0]  j;
    logic [7:0]  got [$];
    int unsigned bit_time;
    j        = (req.xcvr_select == XcvrLow) ? 2'b01 : 2'b10;
    bit_time = (req.xcvr_select == XcvrFull) ? FullBit : LowBit;
    if (req.xcvr_select == XcvrLow && want[0] == pid_byte(PidSof)) begin
      take_level(bit_time, 2'b00, 2, "SE0 of a keep-alive");
    end else begin
      take_level(FullBit, j, 1, "J before a packet");
      if (req.xcvr_select == XcvrLowOnFull) begin
        take_bytes(FullBit, j, 2, got);
        check(got.size() == 1 && got[0] == 8'h3c, "the preamble");
        take_level(FullBit, j, 5, "J after the preamble");
      end
      take_bytes(bit_time, j, 0, got);
      check(got == want, $sformatf("a packet of %0d bytes, sent as %0d", want.size(), got.size()));
      take_level(bit_time, 2'b00, 2, "SE0 at the end of a packet");
    end
    take_level(bit_time, j, 1, "J at the end of a packet");
    check(levels.size() == 0, "nothing after the end of a packet");
    levels  = {};
    lengths = {};
  endtask

  ////////////////
  // The client //
  ////////////////

  // Changes its signals at the falling edge.
  task automatic send(logic [7:0] data [$]);
    int unsigned waited, first, se0s_before, pkts_before;
    logic        taken;
    se0s_before = se0s;
    pkts_before = got_packets;
    first       = 0;
    fork
      begin
        foreach (data[i]) begin
          req.tx_valid = 1'b1;
          req.tx_data  = data[i];
          waited       = 0;
          do begin
            @(posedge clk);
            taken = rsp.tx_ready;
            @(negedge clk);
            waited++;
          end while (!taken && waited < 2000);
          check(taken, "tx_ready");
          if (i == 0) first = waited;
        end
        req.tx_valid = 1'b0;
        req.tx_data  = 8'($urandom);
      end
      @(released);
    join
    check(first < ((req.xcvr_select == XcvrFull) ? 60 : 500), "the first byte is taken soon");
    check_sent(data);
    // As LineState shows it to the client
    repeat (30) @(negedge clk);
    check(got_packets == pkts_before, "our own packet is not received");
    check(se0s == se0s_before + 1, "one SE0 in LineState for a packet of ours");
    check(rsp.line_state == (low_device ? LineStateK : LineStateJ), "idle after a packet of ours");
  endtask

  logic [7:0]  got_bytes [$];
  logic        got_error = 1'b0;
  int unsigned got_packets = 0;
  initial begin
    logic rx_active_before;
    rx_active_before = 1'b0;
    forever begin
      @(posedge clk);
      if (rsp.rx_active && !rx_active_before) begin
        got_bytes = {};
        got_error = 1'b0;
        got_packets++;
      end
      if (rsp.rx_valid) begin
        check(rsp.rx_active, "RXValid in a packet");
        got_bytes.push_back(rsp.rx_data);
      end
      if (rsp.rx_error) begin
        check(rsp.rx_active, "RXError in a packet");
        got_error = 1'b1;
      end
      rx_active_before = rsp.rx_active;
    end
  end

  ////////////////
  // The device //
  ////////////////

  typedef enum logic [3:0] {
    BrokenNot,
    BrokenShortSync,  // a hub has lost the first bits: no fault
    BrokenDribble,    // and it has added a bit: no fault
    BrokenShortEnd,   // an SE0 of one bit: no fault
    BrokenStuff,      // a stuffed bit is missing
    BrokenCut,        // it ends within a byte
    BrokenNoEnd,      // the device stops driving
    BrokenSe1,
    BrokenNoSync      // neither SYNC nor end
  } broken_e;

  // To a level {dp, dn}, one line after the other
  task automatic dev_drive(logic [1:0] level, int unsigned max_skew);
    int unsigned skew;
    skew = $urandom_range(max_skew);
    if ($urandom_range(1) == 0) begin
      dev_dp = level[1];
      wait_until($time + 64'(skew));
      dev_dn = level[0];
    end else begin
      dev_dn = level[0];
      wait_until($time + 64'(skew));
      dev_dp = level[1];
    end
  endtask

  task automatic dev_send(logic [7:0] data [$], broken_e broken);
    logic [1:0]      j, level;
    logic            bits [$];
    logic            stuffed [$];
    int unsigned     bit_time, jitter, max_skew, ones, start, end_bits;
    longint unsigned at;
    logic            low;
    low      = (req.xcvr_select != XcvrFull);
    j        = low_device ? 2'b01 : 2'b10;
    // The rate: within 0.25% at full and 1.5% at low speed
    bit_time = low ? LowBit - 6000 + $urandom_range(12_000) : FullBit - 125 + $urandom_range(250);
    jitter   = low ? 12_000 : 1800;
    // Behind a hub the low-speed packets have full-speed edges.
    max_skew = low_device ? LowSkew : FullSkew;

    ones = 0;
    for (int unsigned i = 0; i < 8; i++) bits.push_back(i == 7);
    ones = 1;
    foreach (data[i]) begin
      for (int unsigned b = 0; b < 8; b++) begin
        if (broken == BrokenCut && i == data.size() - 1 && b == 5) break;
        bits.push_back(data[i][b]);
        ones = data[i][b] ? ones + 1 : 0;
        if (ones == 6) begin
          bits.push_back(broken == BrokenStuff);
          ones = 0;
        end
      end
    end
    if (broken == BrokenDribble) bits.push_back(1'b0);

    start = (broken == BrokenShortSync) ? 2 : (broken == BrokenNoSync) ? 8 : 0;
    level = j;
    at    = $time;
    foreach (bits[i]) begin
      if (!bits[i]) level = ~level;
      if (i >= start) begin
        if (i == start) begin
          {dev_dp, dev_dn} = j;
          dev_oe           = 1'b1;
        end
        if (broken == BrokenSe1 && i == 20) dev_drive(2'b11, 0);
        else if ({dev_dp, dev_dn} != level) dev_drive(level, max_skew);
        at += 64'(bit_time);
        wait_until(at + 64'($urandom_range(jitter)));
      end
    end
    if (!(broken inside {BrokenNoEnd, BrokenNoSync})) begin
      end_bits = (broken == BrokenShortEnd) ? 1 : 2;
      dev_drive(2'b00, max_skew);
      at += 64'(end_bits * bit_time);
      wait_until(at);
      dev_drive(j, max_skew);
      at += 64'(bit_time);
      wait_until(at);
    end
    dev_oe = 1'b0;
  endtask

  // A packet from the device, and what the client gets of it
  task automatic receive(logic [7:0] data [$], broken_e broken);
    int unsigned pkts_before, se0s_before, waited, bit_cycles;
    pkts_before      = got_packets;
    se0s_before = se0s;
    bit_cycles  = (req.xcvr_select == XcvrFull) ? 5 : 40;
    wait_until($time + 64'($urandom_range(2 * Half)));
    dev_send(data, broken);
    waited = 0;
    // Without an end: 8 bits to the error, and 8 more
    while (rsp.rx_active && waited < 18 * bit_cycles) begin
      @(negedge clk);
      waited++;
    end
    check(!rsp.rx_active, "the end of a received packet");
    check(waited == 0 || broken == BrokenNoEnd, "RXActive falls at the end");
    // The skew before or after an SE1 can look like an end. The rest is then a packet of its own.
    check(got_packets == pkts_before + 1 ||
          (broken == BrokenSe1 && got_packets == pkts_before + 2), "a packet is received");
    if (broken inside {BrokenStuff, BrokenCut, BrokenNoEnd, BrokenSe1}) begin
      check(got_error, $sformatf("an error in a broken packet: %s", broken.name()));
    end else begin
      check(!got_error, $sformatf("no error: %s", broken.name()));
      check(got_bytes == data,
            $sformatf("%0d bytes received of %0d", got_bytes.size(), data.size()));
    end
    repeat (30) @(negedge clk);
    if (broken != BrokenSe1) begin
      check(se0s == se0s_before + ((broken == BrokenNoEnd) ? 0 : 1),
            "one SE0 in LineState for a received packet");
    end
  endtask

  function automatic void make_packet(int unsigned len, output logic [7:0] data [$]);
    data = {};
    data.push_back(pid_byte(PidData1));
    while (data.size() < len) begin
      // Many ones, for the stuffed bits
      data.push_back(($urandom_range(2) == 0) ? 8'($urandom) : 8'hff << $urandom_range(3));
    end
  endfunction

  task automatic test_packets();
    logic [7:0] data [$];
    broken_e    broken;
    for (int unsigned i = 0; i < NumPackets; i++) begin
      int unsigned len;
      len = (i % 4 == 0) ? 1 : (i % 4 == 1) ? 3 : $urandom_range((i < 10) ? 70 : 12, 2);
      make_packet(len, data);
      if (i % 4 == 0) data[0] = pid_byte(PidAck);
      if (i % 16 == 1) data = '{pid_byte(PidSof), 8'h01, 8'he8};
      // The end is after six ones too.
      if (i % 16 == 2) data.push_back(8'hfc);
      send(data);
      // The device answers, or does not.
      if ($urandom_range(3) != 0) begin
        make_packet(len, data);
        if (i % 16 == 2) data.push_back(8'hfc);
        broken = BrokenNot;
        if (i % 3 == 0) broken = broken_e'($urandom_range(32'(BrokenSe1), 32'(BrokenShortSync)));
        // These need some bytes to break.
        if (broken inside {BrokenStuff, BrokenCut, BrokenNoEnd, BrokenSe1}) begin
          data = '{pid_byte(PidData0), 8'h15, 8'hff, 8'hff, 8'h2a, 8'h33};
          if (broken == BrokenNoEnd) void'(data.pop_back());
        end
        receive(data, broken);
      end
    end
  endtask

  task automatic set_mode(xcvr_select_e xcvr, logic low);
    attach          = 1'b0;
    req.xcvr_select = xcvr;
    low_device      = low;
    repeat (50) @(negedge clk);
    check(rsp.line_state == LineStateSe0, "LineState without a device");
    attach = 1'b1;
    repeat (50) @(negedge clk);
    check(rsp.line_state == (low ? LineStateK : LineStateJ), "LineState with a device");
    check(!tx_oe, "the idle line is not driven");
  endtask

  // As port control does it, also with the K of a high-speed device's chirp
  task automatic test_reset(xcvr_select_e xcvr);
    may_fight       = 1'b1;
    req.xcvr_select = XcvrHigh;
    req.term_select = 1'b0;
    req.op_mode     = OpModeRaw;
    repeat (4) @(negedge clk);
    check({tx_oe, tx_dp, tx_dn} == 3'b100, "SE0 in a reset");
    for (int unsigned i = 0; i < 400; i++) begin
      if (i == 50) {dev_oe, dev_dp, dev_dn} = 3'b101;
      if (i == 300) dev_oe = 1'b0;
      @(negedge clk);
      check({tx_oe, tx_dp, tx_dn} == 3'b100, "SE0 in a reset");
      check(rsp.line_state == LineStateSe0, "no chirp is seen");
      check(rsp.tx_ready, "bytes at high speed are taken");
    end
    req.xcvr_select = xcvr;
    req.term_select = 1'b1;
    req.op_mode     = OpModeNormal;
    repeat (4) @(negedge clk);
    check(!tx_oe, "the line after a reset");
    repeat (40) @(negedge clk);
    check(rsp.line_state == (low_device ? LineStateK : LineStateJ), "LineState after a reset");
    may_fight = 1'b0;
    levels    = {};
    lengths   = {};
  endtask

  // A resume that the device has begun: K without a break, then SE0 from the reset's setting
  task automatic test_resume(xcvr_select_e xcvr);
    logic [1:0] k;
    k                        = low_device ? 2'b10 : 2'b01;
    may_fight                = 1'b1;
    {dev_oe, dev_dp, dev_dn} = {1'b1, k};
    repeat (100) @(negedge clk);
    check(rsp.line_state == (low_device ? LineStateJ : LineStateK), "K of a remote wake");
    req.op_mode  = OpModeRaw;
    req.tx_valid = 1'b1;
    req.tx_data  = 8'h00;
    repeat (3) @(negedge clk);
    check({tx_oe, tx_dp, tx_dn} == {1'b1, k}, "K of a resume");
    dev_oe = 1'b0;
    repeat (2000) begin
      @(negedge clk);
      check({tx_oe, tx_dp, tx_dn} == {1'b1, k}, "K of a resume");
    end
    check(!rsp.rx_active, "nothing is received in a resume");
    req.tx_valid    = 1'b0;
    req.xcvr_select = XcvrHigh;
    repeat (3) @(negedge clk);
    repeat (80) begin
      @(negedge clk);
      check({tx_oe, tx_dp, tx_dn} == 3'b100, "SE0 after a resume");
    end
    req.xcvr_select = xcvr;
    req.op_mode     = OpModeNormal;
    repeat (3) @(negedge clk);
    repeat (500) begin
      @(negedge clk);
      check(!tx_oe, "the line after a resume");
    end
    may_fight = 1'b0;
    levels    = {};
    lengths   = {};

    // Bits other than those of a resume, and an end by itself
    req.op_mode  = OpModeRaw;
    req.tx_valid = 1'b1;
    req.tx_data  = 8'h35;
    @(posedge clk);
    check(rsp.tx_ready, "the first raw byte is taken at once");
    @(negedge clk);
    req.tx_valid = 1'b0;
    @(released);
    for (int unsigned i = 0; i < 8; i++) begin
      take_level(low_device ? LowBit : FullBit, (8'h35 >> i) % 2 == 1 ? ~k : k, 1, "a raw bit");
    end
    check(levels.size() == 0, "only the raw bits");
    levels      = {};
    lengths     = {};
    @(negedge clk);
    req.op_mode = OpModeNormal;
  endtask

  // What takes the line away in the middle of a packet
  task automatic test_stop();
    logic [7:0] data [$];
    for (int unsigned i = 0; i < 4; i++) begin
      req.tx_valid = 1'b1;
      req.tx_data  = pid_byte(PidData0);
      repeat (100) @(negedge clk);
      check(tx_oe, "a packet has begun");
      unique case (i)
        0:       req.drv_vbus = 1'b0;
        1:       req.op_mode = OpModeNonDriving;
        2:       req.serial_en = 1'b1;
        default: rst_n = 1'b0;
      endcase
      @(negedge clk);
      check(!tx_oe, "the line is free");
      check(rsp.tx_ready == (i != 3), "the rest of the packet is taken");
      check(rsp.vbus_valid == (i != 0), "VBUS");
      req.tx_valid = 1'b0;
      repeat (200) @(negedge clk);
      req.drv_vbus  = 1'b1;
      req.op_mode   = OpModeNormal;
      req.serial_en = 1'b0;
      rst_n         = 1'b1;
      repeat (100) @(negedge clk);
      check(!tx_oe, "the line stays free");
      levels  = {};
      lengths = {};
      make_packet(8, data);
      send(data);
      make_packet(8, data);
      receive(data, BrokenNot);
    end
    req.drv_vbus    = 1'b0;
    req.xcvr_select = XcvrHigh;
    repeat (4) @(negedge clk);
    check(!tx_oe, "no SE0 without power");
    req.drv_vbus    = 1'b1;
    req.xcvr_select = XcvrFull;
    repeat (50) @(negedge clk);
  endtask

  task automatic test_serial();
    logic        d, se0;
    int unsigned pkts_before;
    logic [7:0]  data [$];
    req.serial_en = 1'b1;
    for (int unsigned i = 0; i < 200; i++) begin
      d                 = 1'($urandom);
      se0               = 1'($urandom);
      req.serial_tx_d   = d;
      req.serial_tx_se0 = se0;
      req.serial_tx_oe  = (i % 8 != 0);
      // The transmitter and the reset's SE0 have no say.
      req.xcvr_select   = (i % 16 < 8) ? XcvrHigh : XcvrFull;
      repeat (2) @(negedge clk);
      check(tx_oe == req.serial_tx_oe && (!tx_oe || {tx_dp, tx_dn} == {d && !se0, !d && !se0}),
            "the serial mode's outputs");
      repeat (6) @(negedge clk);
      check(rsp.line_state == {line_dn, line_dp}, "LineState in the serial mode");
      check({rsp.serial_rx_dp, rsp.serial_rx_dm} == {line_dp, line_dn} &&
            rsp.serial_rx_d == line_dp, "the serial mode's inputs");
    end
    // The packets are the companion's.
    req.serial_tx_oe = 1'b0;
    req.xcvr_select  = XcvrFull;
    pkts_before      = got_packets;
    repeat (50) @(negedge clk);
    make_packet(8, data);
    dev_send(data, BrokenNot);
    check(got_packets == pkts_before, "nothing is received in the serial mode");
    req.serial_en = 1'b0;
    repeat (50) @(negedge clk);
    levels  = {};
    lengths = {};
  endtask

  // A device that begins while we send, and goes on
  task automatic test_collision();
    logic [7:0] data [$], babble [$];
    for (int unsigned i = 0; i < 10; i++) begin
      make_packet(8, data);
      send(data);
      // The line after our packet, in the middle of the device's
      babble = {};
      repeat (30) babble.push_back((i == 0) ? 8'hff : (i == 1) ? 8'h00 : 8'($urandom));
      dev_send(babble, BrokenNoSync);
      check(rsp.rx_active, "a device that goes on without a SYNC");
      dev_oe = 1'b0;
      repeat ((req.xcvr_select == XcvrFull) ? 100 : 800) @(negedge clk);
      check(!rsp.rx_active && got_error, "the end of what had no SYNC");
      make_packet(8, data);
      receive(data, BrokenNot);
    end
  endtask

  task automatic test_registers();
    for (int unsigned i = 0; i < 20; i++) begin
      reg_req = '{valid: 1'b1, we: 1'($urandom), addr: 8'($urandom), wdata: 8'($urandom)};
      @(negedge clk);
      reg_req.valid = 1'b0;
      check(reg_rsp.done && reg_rsp.rdata == 8'h00, "the answer of a PHY register");
      @(negedge clk);
      check(!reg_rsp.done, "one answer of a PHY register");
    end
  endtask

  initial begin
    req             = '0;
    req.xcvr_select = XcvrFull;
    req.term_select = 1'b1;
    req.dp_pulldown = 1'b1;
    req.dm_pulldown = 1'b1;
    req.suspend_n   = 1'b1;
    @(negedge clk);
    rst_n = 1'b0;
    repeat (3) @(negedge clk);
    check(!tx_oe, "the line in reset");
    rst_n = 1'b1;
    repeat (3) @(negedge clk);
    check(!rsp.vbus_valid && !rsp.host_disconnect && !rsp.tx_lost, "no power");
    req.drv_vbus = 1'b1;

    for (int unsigned i = 0; i < 3; i++) begin
      xcvr_select_e xcvr;
      xcvr = (i == 0) ? XcvrFull : (i == 1) ? XcvrLow : XcvrLowOnFull;
      set_mode(xcvr, xcvr == XcvrLow);
      test_packets();
      test_collision();
      if (xcvr != XcvrLowOnFull) begin
        test_reset(xcvr);
        test_resume(xcvr);
        test_packets();
      end
    end
    // A full-speed bus with low-speed packets among the others
    for (int unsigned i = 0; i < 20; i++) begin
      logic [7:0] data [$];
      req.xcvr_select = ($urandom_range(1) == 0) ? XcvrFull : XcvrLowOnFull;
      make_packet(6, data);
      send(data);
      make_packet(6, data);
      receive(data, BrokenNot);
    end
    req.xcvr_select = XcvrFull;
    repeat (50) @(negedge clk);
    test_stop();
    test_serial();
    test_registers();
    test_packets();

    if (errors == 0) $display("PASS usb_ehci_fsls_phy_tb");
    else $display("FAIL usb_ehci_fsls_phy_tb: %0d errors", errors);
    $finish;
  end

endmodule
