// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Test of the whole controller (run.sh), used through its registers and memory as a driver would:
// usb_ehci with the ULPI adapter, a ULPI PHY and a device behind it, and a memory on TL-UL. The
// device has a device descriptor, SET_ADDRESS, a bulk OUT endpoint and a bulk IN endpoint that
// returns what the other one got. The bus clock is 50 MHz against the PHY's 60 MHz.
//
// It connects, resets and enables the port, reads the descriptor, moves bulk data and measures its
// rate, and then goes through what ends a connection. Prints PASS or FAIL.

module usb_ehci_tb;
  import usb_ehci_pkg::*;
  import usb_ehci_reg_pkg::*;

  localparam int unsigned Words = 65536;
  localparam logic [31:0] Base = 32'h1000_0000;
  localparam int unsigned BulkBytes = 16384;     // of one qTD
  localparam int unsigned ResetCycles = 300_000;  // of clk: 6 ms
  localparam int unsigned UframeCycles = 6250;    // of clk
  localparam int unsigned UsbUframeCycles = 7500;

  // USBSTS
  localparam logic [31:0] StsInt = 32'h1;
  localparam logic [31:0] StsErr = 32'h2;
  localparam logic [31:0] StsPcd = 32'h4;
  localparam logic [31:0] StsHse = 32'h10;
  localparam logic [31:0] StsIaa = 32'h20;
  // USBCMD, with an interrupt threshold of one microframe
  localparam logic [31:0] CmdRun = 32'h1_0001;
  localparam logic [31:0] CmdAsync = 32'h20;
  localparam logic [31:0] CmdPeriodic = 32'h10;
  localparam logic [31:0] CmdDoorbell = 32'h40;
  // PORTSC
  localparam logic [31:0] Ccs = 32'h1;
  localparam logic [31:0] Csc = 32'h2;
  localparam logic [31:0] Ped = 32'h4;
  localparam logic [31:0] Pedc = 32'h8;
  localparam logic [31:0] Oca = 32'h10;
  localparam logic [31:0] Occ = 32'h20;
  localparam logic [31:0] Fpr = 32'h40;
  localparam logic [31:0] Susp = 32'h80;
  localparam logic [31:0] Pr = 32'h100;
  localparam logic [31:0] LsK = 32'h400;
  localparam logic [31:0] LsJ = 32'h800;
  localparam logic [31:0] Pp = 32'h1000;
  // PHY_ACC
  localparam logic [31:0] PhyBusy = 32'h80_0000;
  localparam logic [31:0] PhyDone = 32'h100_0000;
  localparam logic [31:0] PhyGo = 32'h200_0000;
  localparam logic [31:0] PhyErr = 32'hc00_0000;

  int unsigned errors = 0;
  logic        clk, clk_usb;
  logic        rst_n = 1'b1;     // its fall resets the PHY's side, which has no clock yet
  logic        phy_power = 1'b1;
  logic        phy_rst_n;        // the PHY has power, and is not in reset

  initial begin
    clk = 1'b0;
    forever #6 clk = !clk;
  end
  initial begin
    clk_usb = 1'b0;
    forever #5 clk_usb = !clk_usb && phy_rst_n;
  end

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      if (errors < 30) $display("ERROR at %0t: %s", $time, what);
    end
  endtask

  ////////////////////
  // The controller //
  ////////////////////

  tlul_pkg::tl_h2d_t tl_h2d, dma_h2d;
  tlul_pkg::tl_d2h_t tl_d2h, dma_d2h;
  prim_alert_pkg::alert_tx_t [NumAlerts-1:0] alert_tx;
  logic              intr_ehci, intr_phy_lost;
  logic              overcurrent = 1'b0;
  logic              utmi_rst_n;
  phy_reg_req_t      phy_reg_req;
  phy_reg_rsp_t      phy_reg_rsp;
  utmi_req_t         utmi_req;
  utmi_rsp_t         utmi_rsp;
  logic              comp_dp, comp_dn, comp_d, comp_oc;

  usb_ehci u_dut (
    .clk_i                  (clk),
    .rst_ni                 (rst_n),
    .clk_usb_i              (clk_usb),
    .rst_usb_ni             (rst_n),
    .clk_usb1_i             (1'b0),
    .rst_usb1_ni            (1'b0),
    .scan_rst_ni            (1'b1),
    .scanmode_i             (prim_mubi_pkg::MuBi4False),
    .tl_d_i                 (tl_h2d),
    .tl_d_o                 (tl_d2h),
    .dma_tl_h_o             (dma_h2d),
    .dma_tl_h_i             (dma_d2h),
    .alert_rx_i             ({NumAlerts{prim_alert_pkg::ALERT_RX_DEFAULT}}),
    .alert_tx_o             (alert_tx),
    .intr_ehci_o            (intr_ehci),
    .intr_phy_lost_o        (intr_phy_lost),
    .utmi_req_o             (utmi_req),
    .utmi_rsp_i             (utmi_rsp),
    .utmi_rst_n_o           (utmi_rst_n),
    .phy_reg_req_o          (phy_reg_req),
    .phy_reg_rsp_i          (phy_reg_rsp),
    .usb_overcurrent_i      (overcurrent),
    .companion_tx_d_i       (1'b0),
    .companion_tx_se0_i     (1'b0),
    .companion_tx_oe_i      (1'b0),
    .companion_rx_dp_o      (comp_dp),
    .companion_rx_dn_o      (comp_dn),
    .companion_rx_d_o       (comp_d),
    .companion_power_i      (1'b0),
    .companion_overcurrent_o(comp_oc)
  );

  usb_ehci_tl_host u_host (
    .clk_i (clk),
    .rst_ni(rst_n),
    .tl_o  (tl_h2d),
    .tl_i  (tl_d2h)
  );

  int unsigned mem_reads, mem_writes, mem_most, mem_errors;
  usb_ehci_tl_mem #(
    .Words(Words),
    .Base (Base)
  ) u_mem (
    .clk_i        (clk),
    .rst_ni       (rst_n),
    .tl_i         (dma_h2d),
    .tl_o         (dma_d2h),
    .min_latency_i(5),
    .max_latency_i(10),
    .stall_i      (1'b0),
    .err_en_i     (1'b0),
    .err_addr_i   ('0),
    .break_rsp_i  (1'b0),
    .break_data_i (1'b0),
    .reads_o      (mem_reads),
    .writes_o     (mem_writes),
    .most_o       (mem_most),
    .errors_o     (mem_errors)
  );

  ////////////////////////
  // The PHY and device //
  ////////////////////////

  utmi_req_t   phy_req;
  utmi_rsp_t   phy_rsp;
  logic        dir, nxt, stp;
  logic [7:0]  link_data, link_oe, phy_data;
  logic        phy_dead = 1'b0;
  int unsigned phy_resets, rx_cmds, interrupted, bus_errors;

  assign phy_rst_n = phy_power && rst_n && !utmi_req.phy_reset;

  usb_ehci_ulpi #(
    .PhyCfg(UlpiPhyTusb1210)
  ) u_ulpi (
    .clk_i         (clk_usb),
    .rst_ni        (utmi_rst_n),
    .utmi_req_i    (utmi_req),
    .utmi_rsp_o    (utmi_rsp),
    .reg_req_i     (phy_reg_req.valid),
    .reg_we_i      (phy_reg_req.we),
    .reg_addr_i    (phy_reg_req.addr),
    .reg_wdata_i   (phy_reg_req.wdata),
    .reg_done_o    (phy_reg_rsp.done),
    .reg_rdata_o   (phy_reg_rsp.rdata),
    .ulpi_dir_i    (dir),
    .ulpi_nxt_i    (nxt),
    .ulpi_data_i   (phy_data),
    .ulpi_data_o   (link_data),
    .ulpi_data_oe_o(link_oe),
    .ulpi_stp_o    (stp)
  );

  logic        host_busy, host_pkt, dev_busy, high_speed;
  usb_ehci_ulpi_phy u_phy (
    .clk_i         (clk_usb),
    .rst_ni        (phy_rst_n),
    .ulpi_dir_o    (dir),
    .ulpi_nxt_o    (nxt),
    .ulpi_stp_i    (stp),
    .ulpi_data_i   (link_data),
    .ulpi_data_oe_i(link_oe[7]),
    .ulpi_data_o   (phy_data),
    .utmi_req_o    (phy_req),
    .utmi_rsp_i    (phy_rsp),
    .host_busy_i   (host_busy),
    .noise_i       (1'b0),
    .break_i       (1'b0),
    .dead_i        (phy_dead),
    .resets_o      (phy_resets),
    .rx_cmds_o     (rx_cmds),
    .interrupted_o (interrupted),
    .errors_o      (bus_errors)
  );

  logic        attach = 1'b0;
  usb_speed_e  speed = SpeedHigh;
  logic        dev_send = 1'b0;
  int unsigned dev_len = 0;
  int unsigned host_len, host_gap, resets, keep_alives, broken_rules;
  usb_ehci_utmi_device u_device (
    .clk_i        (clk_usb),
    .rst_ni       (rst_n),
    .utmi_req_i   (phy_req),
    .utmi_rsp_o   (phy_rsp),
    .attach_i     (attach),
    .speed_i      (speed),
    .stall_i      (1'b0),
    .host_busy_o  (host_busy),
    .host_pkt_o   (host_pkt),
    .host_len_o   (host_len),
    .host_gap_o   (host_gap),
    .dev_send_i   (dev_send),
    .dev_len_i    (dev_len),
    .dev_err_i    (1'b0),
    .dev_busy_o   (dev_busy),
    .high_speed_o (high_speed),
    .resets_o     (resets),
    .keep_alives_o(keep_alives),
    .errors_o     (broken_rules)
  );

  logic unused_bits;
  assign unused_bits = ^{alert_tx, comp_dp, comp_dn, comp_d, comp_oc, mem_writes,
                         mem_most, link_oe[6:0], rx_cmds, interrupted,
                         host_gap, resets, keep_alives};

  localparam int unsigned DescLen = 18;
  localparam logic [7:0] DevDesc [DescLen] = '{
    8'd18, 8'd1, 8'h00, 8'h02, 8'h00, 8'h00, 8'h00, 8'd64, 8'h34, 8'h12, 8'h78, 8'h56, 8'h00,
    8'h01, 8'd1, 8'd2, 8'd3, 8'd1};
  localparam logic [3:0] EndpOut = 4'd1;
  localparam logic [3:0] EndpIn = 4'd2;
  localparam logic [3:0] EndpIsoOut = 4'd3;
  localparam logic [3:0] EndpIsoIn = 4'd4;

  logic        dev_nak = 1'b0;         // some NAKs and NYETs
  logic [6:0]  dev_addr = '0;
  logic [6:0]  dev_addr_next = '0;
  logic [7:0]  dev_fifo [$];           // from the OUT endpoint to the IN endpoint
  logic [15:0] dev_toggles = '0;       // the next data PID of each endpoint
  int unsigned out_bytes = 0;
  int unsigned in_bytes = 0;
  int unsigned naks = 0;
  int unsigned nyets = 0;
  int unsigned pings = 0;
  int unsigned not_for_us = 0;

  // Sends the first len bytes of dev_data, after a high-speed device's delay.
  task automatic answer(int unsigned len);
    repeat ($urandom_range(20, 8)) @(negedge clk_usb);
    dev_len  = len;
    dev_send = 1'b1;
    @(negedge clk_usb);
    dev_send = 1'b0;
  endtask

  task automatic handshake(pid_e pid);
    u_device.dev_data[0] = pid_byte(pid);
    if (pid == PidNak) naks++;
    if (pid == PidNyet) nyets++;
    answer(1);
  endtask

  task automatic send_data(logic [7:0] pid, logic [7:0] bytes [$]);
    logic [15:0] crc;
    crc                  = '1;
    u_device.dev_data[0] = pid;
    foreach (bytes[i]) begin
      u_device.dev_data[i + 1] = bytes[i];
      crc                      = crc16_byte(crc, bytes[i]);
    end
    u_device.dev_data[bytes.size() + 1] = ~crc[7:0];
    u_device.dev_data[bytes.size() + 2] = ~crc[15:8];
    answer(bytes.size() + 3);
  endtask

  // Sends bytes as a data packet, and returns if an ACK came for it.
  task automatic data_packet(logic toggle, logic [7:0] bytes [$], output logic acked);
    int unsigned waited;
    send_data(pid_byte(toggle ? PidData1 : PidData0), bytes);
    waited = 0;
    while (!host_pkt && waited < 32'(bytes.size()) + 400) begin
      @(negedge clk_usb);
      waited++;
    end
    acked = host_pkt && host_len == 1 && u_device.host_data[0] == pid_byte(PidAck);
    check(acked, "the host's ACK");
  endtask

  // The other device: at high speed a hub, with a full-speed device on its port 2. The hub itself
  // does nothing but the translator's work, with one buffer, and one for a periodic transaction.
  // The full-speed device has the same endpoints as the high-speed one.
  localparam logic [6:0] HubAddr = 7'd3;
  localparam logic [6:0] HubPort = 7'd2;

  typedef struct {
    logic        used;
    logic [10:0] token;     // endpoint and address, as in the token
    logic [7:0]  pid;       // of the token
    longint      ready_at;  // when its transaction on the port has ended
    logic [7:0]  result;
    logic [7:0]  bytes [$];
  } tt_t;
  tt_t         tt, tt_per;
  logic        dev_is_hub = 1'b0;
  int unsigned start_splits = 0;
  int unsigned complete_splits = 0;
  int unsigned split_nyets = 0;
  int unsigned split_parts = 0;

  // The isochronous endpoints have packets of any length, which begin with their number.
  int unsigned iso_ins = 0;
  int unsigned iso_outs = 0;
  int unsigned iso_len = 1024;        // of an IN packet
  logic [7:0]  iso_received [$][$];

  function automatic logic [7:0] iso_byte(int unsigned packet, int unsigned i);
    return (i == 0) ? 8'(packet) : 8'(packet * 7 + i * 13 + i / 256);
  endfunction

  // The full-speed device's isochronous endpoints, whose packets have iso_len bytes. An OUT comes
  // in start-splits, one in each microframe. The packet of an IN is on the port from the microframe
  // after its start-split on, and each complete-split gets what came until then.
  logic [7:0]  hub_iso [$];
  logic        hub_iso_more = 1'b0;
  int unsigned hub_iso_uframe = 0;   // of the start-split
  int unsigned hub_iso_first = 0;    // the packet begins
  int unsigned hub_iso_sent = 0;
  int unsigned uframes = 0;
  initial begin
    forever begin
      @(negedge clk_usb);
      if (host_pkt && u_device.host_data[0] == pid_byte(PidSof)) uframes++;
    end
  end

  task automatic hub_isochronous(logic complete, logic is_in, logic s, logic e,
                                 logic [7:0] data_pid, logic [7:0] data [$]);
    logic [7:0]  bytes [$];
    int unsigned there;
    if (!is_in) begin
      check(!complete && data_pid == pid_byte(PidData0) && data.size() <= 188 && s != hub_iso_more,
            "the order of an isochronous OUT's parts");
      check(!hub_iso_more || uframes == hub_iso_uframe + 1, "a part in each microframe");
      check(e || data.size() == 188, "188 bytes but for the last part");
      if (s) hub_iso = {};
      foreach (data[i]) hub_iso.push_back(data[i]);
      hub_iso_uframe = uframes;
      hub_iso_more   = !e;
      if (e) begin
        iso_received.push_back(hub_iso);
        iso_outs++;
      end
    end else if (!complete) begin
      check(!s && !e, "the start-split of an isochronous IN");
      hub_iso_first = uframes + 1;
      hub_iso_sent  = 0;
    end else begin
      // 187.5 bytes in a microframe; the last two that came are kept until the end is there.
      check(uframes > hub_iso_first, "a complete-split two microframes later or more");
      there = (uframes - hub_iso_first) * 187;
      there = (there >= iso_len + 8) ? iso_len : there - 10;
      if (there > iso_len) there = iso_len;
      bytes = {};
      while (hub_iso_sent < there) begin
        bytes.push_back(iso_byte(iso_ins, hub_iso_sent));
        hub_iso_sent++;
      end
      if ((uframes - hub_iso_first) * 187 >= iso_len + 8) begin
        send_data(pid_byte(PidData0), bytes);
        iso_ins++;
      end else begin
        send_data(pid_byte(PidMData), bytes);
      end
    end
  endtask

  // A transaction of the full-speed device. The hub takes its data at once, so nothing is lost
  // between them.
  int unsigned fs_left = 0;
  int unsigned fs_max_packet = 64;
  task automatic full_speed_device(logic [7:0] pid, logic [3:0] endp, logic [7:0] data_pid,
                                   logic [7:0] data [$]);
    logic toggle;
    // A status stage is always DATA1.
    toggle    = dev_toggles[endp] || (endp == '0 && pid == pid_byte(PidOut));
    tt.bytes  = {};
    tt.result = pid_byte(PidAck);
    if (pid == pid_byte(PidSetup)) begin
      check(endp == '0 && data.size() == 8 && data_pid == pid_byte(PidData0), "a SETUP");
      dev_toggles[0] = 1'b1;
      fs_left        = 0;
      if (data[1] == 8'd6) fs_left = (data[6] < 8'(DescLen)) ? 32'(data[6]) : DescLen;
    end else if (pid == pid_byte(PidIn)) begin
      check(endp == '0 || endp == EndpIn, "the endpoint of an IN");
      if (endp != '0 && (dev_fifo.size() == 0 || $urandom_range(3) == 0)) begin
        tt.result = pid_byte(PidNak);
      end else begin
        tt.result         = pid_byte(toggle ? PidData1 : PidData0);
        dev_toggles[endp] = !toggle;
        for (int unsigned i = 0; i < fs_max_packet; i++) begin
          if (endp == '0 && fs_left != 0) begin
            tt.bytes.push_back(DevDesc[DescLen - fs_left]);
            fs_left--;
          end else if (endp != '0 && dev_fifo.size() != 0) begin
            tt.bytes.push_back(dev_fifo.pop_front());
          end
        end
        if (endp != '0) in_bytes += 32'(tt.bytes.size());
      end
    end else if (endp != '0 && $urandom_range(3) == 0) begin
      tt.result = pid_byte(PidNak);
    end else begin
      check(pid == pid_byte(PidOut) && data_pid == pid_byte(toggle ? PidData1 : PidData0),
            "an OUT");
      check((endp == EndpOut && data.size() <= 64) || (endp == '0 && data.size() == 0),
            "the endpoint of an OUT");
      dev_toggles[endp] = !toggle;
      foreach (data[i]) dev_fifo.push_back(data[i]);
    end
  endtask

  // The same device on the root port, or at low speed, or a low-speed one behind a full-speed hub
  // there. After its token this is the rest of the transaction.
  logic        dev_on_port = 1'b0;
  logic        dev_silent = 1'b0;  // it doesn't answer
  logic        dev_low = 1'b0;
  int unsigned port_tokens = 0;
  task automatic full_speed_port();
    logic [7:0]  pid, data_pid;
    logic [10:0] token;
    logic [7:0]  data [$];
    logic [15:0] crc;
    int unsigned waited;
    port_tokens++;
    pid      = u_device.host_data[0];
    token    = {u_device.host_data[2][2:0], u_device.host_data[1]};
    data     = {};
    data_pid = '0;
    check(host_len == 3 && u_device.host_data[2][7:3] == crc5_token(token),
          "a token at full or low speed");
    if (pid != pid_byte(PidIn)) begin
      @(negedge clk_usb);
      while (!host_pkt) @(negedge clk_usb);
      data_pid = u_device.host_data[0];
      for (int unsigned i = 1; i + 2 < host_len; i++) data.push_back(u_device.host_data[i]);
    end
    if (dev_silent || token[6:0] != dev_addr) return;
    if (token[10:7] == EndpIsoIn && pid == pid_byte(PidIn)) begin
      for (int unsigned i = 0; i < iso_len; i++) data.push_back(iso_byte(iso_ins, i));
      iso_ins++;
      send_data(pid_byte(PidData0), data);
      return;
    end
    if (token[10:7] == EndpIsoOut && pid == pid_byte(PidOut)) begin
      crc = '1;
      for (int unsigned i = 1; i < host_len; i++) crc = crc16_byte(crc, u_device.host_data[i]);
      check(crc == Crc16Residual && data_pid == pid_byte(PidData0), "an isochronous OUT");
      iso_received.push_back(data);
      iso_outs++;
      return;
    end
    full_speed_device(pid, token[10:7], data_pid, data);
    // At least 2 bit times
    repeat (dev_low ? 80 : 10) @(negedge clk_usb);
    if (tt.result == pid_byte(PidData0) || tt.result == pid_byte(PidData1)) begin
      send_data(tt.result, tt.bytes);
      waited = 0;
      while (!host_pkt && waited < 40_000) begin
        @(negedge clk_usb);
        waited++;
      end
      check(host_pkt && host_len == 1 && u_device.host_data[0] == pid_byte(PidAck),
            "the host's ACK at full or low speed");
    end else begin
      u_device.dev_data[0] = tt.result;
      answer(1);
    end
  endtask

  // After a SPLIT token: the rest of the transaction
  task automatic translator();
    logic [7:0]  hub_byte, port_byte, type_byte, pid, data_pid;
    logic [10:0] token;
    logic [7:0]  data [$];
    logic        complete, is_in, control, periodic, iso;
    int unsigned bytes;
    tt_t         tt_async;
    logic [15:0] crc;
    hub_byte  = u_device.host_data[1];
    port_byte = u_device.host_data[2];
    type_byte = u_device.host_data[3];
    complete  = hub_byte[7];
    check(host_len == 4 && hub_byte[6:0] == HubAddr && port_byte[6:0] == HubPort &&
          type_byte[7:3] == crc5_split({type_byte[2:0], port_byte, hub_byte}), "a SPLIT");
    @(negedge clk_usb);
    while (!host_pkt) @(negedge clk_usb);
    pid      = u_device.host_data[0];
    token    = {u_device.host_data[2][2:0], u_device.host_data[1]};
    is_in    = (pid == pid_byte(PidIn));
    control  = (token[10:7] == '0);
    periodic = (type_byte[2:0] == 3'b110);
    iso      = (type_byte[2:1] == 2'b01);
    check(host_len == 3 && u_device.host_data[2][7:3] == crc5_token(token) &&
          token[6:0] == dev_addr, "the token after a SPLIT");
    check(periodic || iso || type_byte[2:0] == (control ? 3'b000 : 3'b100),
          "the endpoint type in a SPLIT");
    check(iso == (token[10:7] == EndpIsoIn || token[10:7] == EndpIsoOut), "an isochronous split");
    data     = {};
    data_pid = '0;
    if (!complete && !is_in) begin
      @(negedge clk_usb);
      while (!host_pkt) @(negedge clk_usb);
      data_pid = u_device.host_data[0];
      crc      = '1;
      for (int unsigned i = 1; i < host_len; i++) crc = crc16_byte(crc, u_device.host_data[i]);
      check(crc == Crc16Residual, "the data of a start-split");
      for (int unsigned i = 1; i + 2 < host_len; i++) data.push_back(u_device.host_data[i]);
    end
    if (iso) begin
      hub_isochronous(complete, is_in, port_byte[7], type_byte[0], data_pid, data);
    end else if (periodic && !complete) begin
      // Without an answer
      tt_async = tt;
      full_speed_device(pid, token[10:7], data_pid, data);
      tt_per          = tt;
      tt              = tt_async;
      tt_per.used     = 1'b1;
      tt_per.token    = token;
      tt_per.pid      = pid;
      tt_per.ready_at = $time + longint'(2 * 10 * UsbUframeCycles - 1000);
    end else if (periodic) begin
      check(tt_per.used && tt_per.token == token && tt_per.pid == pid,
            "a periodic complete-split without its start-split");
      check($time > tt_per.ready_at, "a complete-split two microframes later or more");
      if (tt_per.result == pid_byte(PidData0) || tt_per.result == pid_byte(PidData1)) begin
        if (tt_per.bytes.size() > 24) begin
          // Part of it now, and the rest with the next two complete-splits
          split_parts++;
          data = {};
          repeat (24) data.push_back(tt_per.bytes.pop_front());
          send_data(pid_byte(PidMData), data);
        end else begin
          send_data(tt_per.result, tt_per.bytes);
          tt_per.used = 1'b0;
        end
      end else begin
        u_device.dev_data[0] = tt_per.result;
        answer(1);
        tt_per.used = 1'b0;
      end
    end else if (!complete) begin
      start_splits++;
      if (tt.used) begin
        handshake(PidNak);
      end else begin
        tt.used     = 1'b1;
        tt.token    = token;
        tt.pid      = pid;
        full_speed_device(pid, token[10:7], data_pid, data);
        // The data and 8 bytes more, each of 40 cycles
        bytes       = 8 + data.size() + tt.bytes.size();
        tt.ready_at = $time + longint'(10 * 40 * bytes);
        handshake(PidAck);
      end
    end else begin
      complete_splits++;
      check(tt.used && tt.token == token && tt.pid == pid,
            "a complete-split without its start-split");
      if ($time < tt.ready_at) begin
        split_nyets++;
        handshake(PidNyet);
      end else begin
        tt.used = 1'b0;
        if (tt.result == pid_byte(PidData0) || tt.result == pid_byte(PidData1)) begin
          send_data(tt.result, tt.bytes);
        end else begin
          u_device.dev_data[0] = tt.result;
          answer(1);
        end
      end
    end
  endtask

  // After the token
  task automatic isochronous(logic is_in);
    logic [7:0]  bytes [$];
    logic [15:0] crc;
    bytes = {};
    if (is_in) begin
      for (int unsigned i = 0; i < iso_len; i++) bytes.push_back(iso_byte(iso_ins, i));
      iso_ins++;
      send_data(pid_byte(PidData0), bytes);
    end else begin
      @(negedge clk_usb);
      while (!host_pkt) @(negedge clk_usb);
      crc = '1;
      for (int unsigned i = 1; i < host_len; i++) crc = crc16_byte(crc, u_device.host_data[i]);
      check(crc == Crc16Residual && u_device.host_data[0] == pid_byte(PidData0),
            "an isochronous OUT");
      for (int unsigned i = 1; i + 2 < host_len; i++) bytes.push_back(u_device.host_data[i]);
      iso_received.push_back(bytes);
      iso_outs++;
    end
  endtask

  // The device. A control transfer's data stage is empty or the device descriptor.
  initial begin
    logic [7:0]  setup [8];
    logic [7:0]  bytes [$];
    logic [7:0]  pid;
    logic [3:0]  endp, bit_idx;
    logic        acked, toggle;
    int unsigned ctrl_left, ctrl_pos;
    ctrl_left = 0;
    ctrl_pos  = 0;
    forever begin
      @(negedge clk_usb);
      if (dev_on_port) begin
        if (host_pkt && u_device.host_data[0] != pid_byte(PidSof)) full_speed_port();
      end else if (!high_speed) begin
        dev_addr      = '0;
        dev_addr_next = '0;
        dev_toggles   = '0;
        dev_fifo      = {};
      end else if (dev_is_hub && host_pkt && u_device.host_data[0] == pid_byte(PidSplit)) begin
        translator();
      end else if (host_pkt && host_len == 3 && u_device.host_data[0] != pid_byte(PidSof) &&
                   u_device.host_data[1][6:0] != dev_addr) begin
        // For another device: a SETUP, with its data packet
        not_for_us++;
        @(negedge clk_usb);
        while (!host_pkt) @(negedge clk_usb);
      end else if (host_pkt && u_device.host_data[0] != pid_byte(PidSof)) begin
        pid  = u_device.host_data[0];
        endp = {u_device.host_data[2][2:0], u_device.host_data[1][7]};
        check(host_len == 3 &&
              u_device.host_data[2][7:3] == crc5_token({endp, dev_addr}), "a token");
        bit_idx = endp;
        toggle  = dev_toggles[bit_idx];
        if (endp == EndpIsoOut || endp == EndpIsoIn) begin
          check(pid == pid_byte((endp == EndpIsoIn) ? PidIn : PidOut), "an isochronous token");
          isochronous(endp == EndpIsoIn);
        end else if (pid == pid_byte(PidPing)) begin
          pings++;
          check(endp == EndpOut, "the endpoint of a PING");
          handshake(dev_nak && ($urandom_range(2) == 0) ? PidNak : PidAck);
        end else if (pid == pid_byte(PidIn)) begin
          bytes = {};
          if (endp == '0) begin
            for (int unsigned i = 0; i < ctrl_left && i < 64; i++) begin
              bytes.push_back(DevDesc[ctrl_pos + i]);
            end
            data_packet(toggle, bytes, acked);
            if (acked) begin
              ctrl_pos       += 32'(bytes.size());
              ctrl_left      -= 32'(bytes.size());
              dev_toggles[0]  = !toggle;
              dev_addr        = dev_addr_next;
            end
          end else if (dev_fifo.size() == 0 || (dev_nak && ($urandom_range(3) == 0))) begin
            check(endp == EndpIn, "the endpoint of an IN");
            handshake(PidNak);
          end else begin
            for (int unsigned i = 0; i < 512 && i < 32'(dev_fifo.size()); i++) begin
              bytes.push_back(dev_fifo[i]);
            end
            data_packet(toggle, bytes, acked);
            if (acked) begin
              foreach (bytes[i]) void'(dev_fifo.pop_front());
              in_bytes             += 32'(bytes.size());
              dev_toggles[bit_idx]  = !toggle;
            end
          end
        end else begin
          check(pid == pid_byte(PidOut) || pid == pid_byte(PidSetup), "a PID");
          @(negedge clk_usb);
          while (!host_pkt) @(negedge clk_usb);
          if (pid == pid_byte(PidSetup)) begin
            check(endp == '0 && host_len == 11 && u_device.host_data[0] == pid_byte(PidData0),
                  "a SETUP");
            foreach (setup[i]) setup[i] = u_device.host_data[i + 1];
            dev_toggles[0] = 1'b1;
            ctrl_pos       = 0;
            ctrl_left      = 0;
            if (setup[1] == 8'd6) begin
              ctrl_left = (setup[6] < 8'(DescLen)) ? 32'(setup[6]) : DescLen;
            end else begin
              check(setup[1] == 8'd5, "a request");
              dev_addr_next = setup[2][6:0];
            end
            handshake(PidAck);
          end else if (endp == '0) begin
            check(host_len == 3 && u_device.host_data[0] == pid_byte(PidData1), "a status stage");
            handshake(PidAck);
          end else if (dev_nak && ($urandom_range(3) == 0)) begin
            handshake(PidNak);
          end else begin
            check(endp == EndpOut && u_device.host_data[0] ==
                  pid_byte(toggle ? PidData1 : PidData0), "a data packet");
            for (int unsigned i = 1; i + 2 < host_len; i++) begin
              dev_fifo.push_back(u_device.host_data[i]);
            end
            out_bytes            += host_len - 3;
            dev_toggles[bit_idx]  = !toggle;
            handshake(dev_nak && ($urandom_range(3) == 0) ? PidNyet : PidAck);
          end
        end
      end
    end
  end

  ////////////////
  // The driver //
  ////////////////

  // In memory: three queue heads in a ring, then the qTDs, a page for requests, and the data
  localparam logic [31:0] QhCtrl = Base;
  localparam logic [31:0] QhOut = Base + 32'h40;
  localparam logic [31:0] QhIn = Base + 32'h80;
  localparam logic [31:0] Qtds = Base + 32'h1000;
  localparam logic [31:0] Requests = Base + 32'h2000;
  localparam logic [31:0] FrameList = Base + 32'h3000;
  localparam logic [31:0] QhInt = Base + 32'hc0;
  localparam logic [31:0] Itds = Base + 32'h200;
  localparam logic [31:0] OutData = Base + 32'h1_0000;
  localparam logic [31:0] InData = Base + 32'h2_0000;
  localparam logic [31:0] Terminate = 32'h1;
  localparam logic [1:0] TokOut = 2'd0;
  localparam logic [1:0] TokIn = 2'd1;
  localparam logic [1:0] TokSetup = 2'd2;

  int unsigned next_qtd = 0;
  int unsigned reads_halted = 0;
  int unsigned stops = 0;            // still to come: test_stop has the register port

  function automatic int unsigned index(logic [31:0] a);
    return (a - Base) >> 2;
  endfunction

  task automatic write_qh(logic [31:0] qh, logic [31:0] next, logic [6:0] addr, logic [3:0] endp,
                          logic head, logic from_qtd, logic [10:0] max_packet);
    u_mem.mem[index(qh)]     = next | 32'h2;
    u_mem.mem[index(qh) + 1] = {4'd4, 1'b0, max_packet, head, from_qtd, 2'd2, endp, 1'b0,
                                addr};
    u_mem.mem[index(qh) + 2] = 32'h4000_0000;
    u_mem.mem[index(qh) + 3] = '0;
    u_mem.mem[index(qh) + 4] = Terminate;
    u_mem.mem[index(qh) + 5] = Terminate;
    for (int unsigned i = 6; i < 12; i++) u_mem.mem[index(qh) + i] = '0;
  endtask

  // For a full- or low-speed endpoint. C is for control.
  task automatic write_split_qh(logic [31:0] qh, logic [31:0] next, logic [3:0] endp, logic head,
                                usb_speed_e eps, logic [13:0] hub);
    write_qh(qh, next, dev_addr, endp, head, head, 11'(fs_max_packet));
    u_mem.mem[index(qh) + 1][13:12] = eps;
    u_mem.mem[index(qh) + 1][27]    = (endp == '0);
    u_mem.mem[index(qh) + 2][29:16] = hub;
  endtask

  // One more qTD: it returns its address, and the caller links it.
  task automatic make_qtd(logic [1:0] pid, logic toggle, logic ioc, logic [31:0] data,
                          logic [14:0] len, output logic [31:0] qtd);
    qtd      = Qtds + 32'(32 * next_qtd);
    next_qtd = (next_qtd + 1) % 128;
    u_mem.mem[index(qtd)]     = Terminate;
    u_mem.mem[index(qtd) + 1] = Terminate;
    u_mem.mem[index(qtd) + 2] = {toggle, len, ioc, 3'd0, 2'd3, pid, 8'h80};
    u_mem.mem[index(qtd) + 3] = data;
    for (int unsigned i = 1; i < 5; i++) begin
      u_mem.mem[index(qtd) + 3 + i] = {data[31:12] + 20'(i), 12'h0};
    end
  endtask

  // For the control endpoint, which must have nothing to do. The controller may be reading the
  // queue head, and must not see the new qTD that comes next with the old address.
  task automatic set_address(logic [6:0] addr);
    u_mem.mem[index(QhCtrl) + 1][6:0] = addr;
    repeat (200) @(negedge clk);
  endtask

  function automatic logic [31:0] status_of(logic [31:0] qtd);
    return u_mem.mem[index(qtd) + 2];
  endfunction

  // The ends of a qTD: nothing left to send, or left bytes, and no error
  task automatic check_done(logic [31:0] qtd, logic [14:0] left, string what);
    check(status_of(qtd)[30:16] == left && (status_of(qtd)[7:0] & 8'hfe) == '0,
          $sformatf("%s: the qTD's token is 0x%x", what, status_of(qtd)));
  endtask

  task automatic read_reg(logic [12:0] offset, output logic [31:0] data);
    u_host.read(32'(offset), data);
  endtask

  task automatic write_reg(logic [12:0] offset, logic [31:0] data);
    u_host.write(32'(offset), data);
  endtask

  // Waits for the interrupt, checks why it came and clears it.
  task automatic wait_irq(logic [31:0] want, int unsigned max_cycles, string what);
    logic [31:0] status;
    int unsigned waited;
    waited = 0;
    while (!intr_ehci && waited < max_cycles) begin
      @(negedge clk);
      waited++;
    end
    read_reg(USB_EHCI_USBSTS_OFFSET, status);
    check(intr_ehci && (status & 32'h37) == want,
          $sformatf("%s: the interrupt is %0d with USBSTS 0x%x", what, intr_ehci, status));
    write_reg(USB_EHCI_USBSTS_OFFSET, status & 32'h3f);
    repeat (3) @(negedge clk);
    check(!intr_ehci, "the interrupt ends");
  endtask

  task automatic check_port(logic [31:0] want, string what);
    logic [31:0] got;
    read_reg(USB_EHCI_PORTSC_0_OFFSET, got);
    check(got == want, $sformatf("%s: PORTSC is 0x%x, not 0x%x", what, got, want));
  endtask

  // A device is attached, and the change acknowledged.
  task automatic connect(usb_speed_e with_speed);
    logic [31:0] lines;
    lines  = (with_speed == SpeedLow) ? (LsK | {4'h0, 2'(SpeedLow), 26'h0}) : LsJ;
    speed  = with_speed;
    attach = 1'b1;
    wait_irq(StsPcd, 20_000, "connect");
    check_port(Pp | Ccs | Csc | lines, "connect");
    write_reg(USB_EHCI_PORTSC_0_OFFSET, Pp | Csc);
    check_port(Pp | Ccs | lines, "CSC cleared");
  endtask

  task automatic reset_port();
    logic [31:0] got;
    logic        unused_got;
    int unsigned waited;
    write_reg(USB_EHCI_PORTSC_0_OFFSET, Pp | Pr);
    repeat (ResetCycles) @(negedge clk);
    check_port(Pp | Ccs | Pr | {4'h0, (speed == SpeedLow) ? 2'(SpeedLow) : 2'(SpeedFull), 26'h0},
               "in reset");
    write_reg(USB_EHCI_PORTSC_0_OFFSET, Pp);
    waited = 0;
    read_reg(USB_EHCI_PORTSC_0_OFFSET, got);
    while (got[8] && waited < 100_000) begin
      repeat (50) @(negedge clk);
      waited += 50;
      read_reg(USB_EHCI_PORTSC_0_OFFSET, got);
    end
    unused_got = ^got;
    check(waited < 100_000, "the reset ends within 2 ms");
    check_port(Pp | Ccs | Ped | {4'h0, 2'(speed), 26'h0}, "enabled");
    check(high_speed == (speed == SpeedHigh), "the device's speed");
  endtask

  // A control transfer with IN data, or without data if len is 0
  task automatic control(logic [63:0] request, logic [14:0] len, logic [14:0] left);
    logic [31:0] qtd [3];
    int unsigned waited;
    u_mem.mem[index(Requests)]     = request[31:0];
    u_mem.mem[index(Requests) + 1] = request[63:32];
    make_qtd(TokSetup, 1'b0, 1'b0, Requests, 8, qtd[0]);
    make_qtd(TokIn, 1'b1, 1'b0, Requests + 32'h100, len, qtd[1]);
    make_qtd(len == 0 ? TokIn : TokOut, 1'b1, 1'b1, Requests + 32'h200, 0, qtd[2]);
    u_mem.mem[index(qtd[0])] = (len == 0) ? qtd[2] : qtd[1];
    // A short packet goes on with the status stage.
    u_mem.mem[index(qtd[1])]      = qtd[2];
    u_mem.mem[index(qtd[1]) + 1]  = qtd[2];
    u_mem.mem[index(QhCtrl) + 4]  = qtd[0];
    // A short packet has an interrupt too. The status bit comes with the next microframe.
    waited = 0;
    while (status_of(qtd[2])[7] && !status_of(qtd[0])[6] && waited < 400_000) begin
      @(negedge clk);
      waited++;
    end
    repeat (UframeCycles + 100) @(negedge clk);
    wait_irq(StsInt, 1, "a control transfer");
    check_done(qtd[0], 0, "SETUP");
    if (len != 0) check_done(qtd[1], left, "the data stage");
    check_done(qtd[2], 0, "the status stage");
  endtask

  // Moves count qTDs of BulkBytes to the device and back at the same time, or one after the other.
  task automatic bulk(int unsigned count, logic together, output int unsigned out_time,
                      output int unsigned in_time);
    logic [31:0] qtd, first_out, first_in, last_out, last_in;
    longint unsigned began;
    int unsigned bytes_before;
    first_out = Terminate;
    first_in  = Terminate;
    last_out  = QhOut + 32'd16;
    last_in   = QhIn + 32'd16;
    for (int unsigned i = 0; i < count * BulkBytes / 4; i++) begin
      u_mem.mem[index(OutData) + i] = $urandom;
      u_mem.mem[index(InData) + i]  = '0;
    end
    for (int unsigned i = 0; i < count; i++) begin
      make_qtd(TokOut, 1'b0, i == count - 1, OutData + 32'(i * BulkBytes), 15'(BulkBytes), qtd);
      if (i == 0) first_out = qtd;
      else u_mem.mem[index(last_out)] = qtd;
      last_out = qtd;
      make_qtd(TokIn, 1'b0, i == count - 1, InData + 32'(i * BulkBytes), 15'(BulkBytes), qtd);
      if (i == 0) first_in = qtd;
      else u_mem.mem[index(last_in)] = qtd;
      last_in = qtd;
    end
    bytes_before = in_bytes;
    began        = $time;
    u_mem.mem[index(QhOut) + 4] = first_out;
    if (together) u_mem.mem[index(QhIn) + 4] = first_in;
    while (status_of(last_out)[7]) @(negedge clk);
    out_time = 32'($time - began);
    began    = $time;
    if (!together) begin
      wait_irq(StsInt, 1000 * 6, "the bulk OUT");
      u_mem.mem[index(QhIn) + 4] = first_in;
    end
    while (status_of(last_in)[7]) @(negedge clk);
    in_time = 32'($time - began);
    while (stops != 0) @(negedge clk);
    repeat (7000) @(negedge clk);
    wait_irq(StsInt, 1, "the bulk data");
    check(in_bytes - bytes_before == count * BulkBytes, "the device's bytes");
    check_done(last_out, 0, "bulk OUT");
    check_done(last_in, 0, "bulk IN");
    for (int unsigned i = 0; i < count * BulkBytes / 4; i++) begin
      if (u_mem.mem[index(InData) + i] != u_mem.mem[index(OutData) + i]) begin
        check(1'b0, $sformatf("word %0d of the bulk data", i));
      end
    end
  endtask

  // One access through PHY_ACC, with the result it must have
  task automatic access_phy(logic we, logic [7:0] addr, logic [7:0] wdata, logic [1:0] want_err,
                            output logic [7:0] rdata);
    logic [31:0] value;
    logic        unused_value;
    write_reg(USB_EHCI_PHY_ACC_0_OFFSET, PhyGo | {9'h0, we, 6'h0, addr, wdata});
    value = PhyBusy;
    while ((value & PhyBusy) != '0) read_reg(USB_EHCI_PHY_ACC_0_OFFSET, value);
    unused_value = ^value;
    check((value & (PhyDone | PhyErr)) == (PhyDone | {4'h0, want_err, 26'h0}),
          $sformatf("PHY register 0x%x: PHY_ACC is 0x%x", addr, value));
    rdata = value[7:0];
  endtask

  task automatic write_phy(logic [7:0] addr, logic [7:0] wdata);
    logic [7:0] unused_rdata;
    access_phy(1'b1, addr, wdata, 2'd0, unused_rdata);
    check(u_phy.regs[addr] == wdata, "a PHY register is written");
  endtask

  task automatic read_phy(logic [7:0] addr, logic [7:0] want);
    logic [7:0] rdata;
    access_phy(1'b0, addr, '0, 2'd0, rdata);
    check(rdata == want, $sformatf("PHY register 0x%x reads 0x%x, not 0x%x", addr, rdata, want));
  endtask

  // What firmware does before it powers the port, and accesses that fail
  task automatic test_phy_registers();
    logic [31:0] data;
    logic [7:0]  unused_rdata;
    read_phy(8'h00, 8'h51);
    read_phy(8'h01, 8'h04);
    read_phy(8'h02, 8'h07);
    read_phy(8'h03, 8'h15);
    write_phy(8'h16, 8'h5a);
    read_phy(8'h16, 8'h5a);
    write_phy(8'h80, 8'h35);
    read_phy(8'h80, 8'h35);
    data = {24'h0, u_phy.regs[8'h04]};
    access_phy(1'b1, 8'h04, 8'hff, 2'd1, unused_rdata);
    check(u_phy.regs[8'h04] == data[7:0], "a refused write changes nothing");

    // A PHY that doesn't answer, and then does
    phy_dead = 1'b1;
    access_phy(1'b0, 8'h00, '0, 2'd3, unused_rdata);
    phy_dead = 1'b0;
    read_phy(8'h80, 8'h35);

    // Software's reset, after which the PHY has forgotten its tuning
    write_reg(USB_EHCI_PHY_CTRL_OFFSET, 32'h1);
    repeat (5) @(negedge clk);
    access_phy(1'b0, 8'h00, '0, 2'd2, unused_rdata);
    read_reg(USB_EHCI_PHY_STATUS_OFFSET, data);
    check(data == '0, "PHY_STATUS in the PHY's reset");
    write_reg(USB_EHCI_PHY_CTRL_OFFSET, 32'h0);
    while (data != 32'h1) read_reg(USB_EHCI_PHY_STATUS_OFFSET, data);
    read_phy(8'h80, 8'h00);
    check(!intr_phy_lost, "software's reset is no loss");
  endtask

  // The doorbell, and a device that doesn't answer
  task automatic test_events();
    logic [31:0] qtd, data;
    write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun | CmdAsync | CmdDoorbell);
    wait_irq(StsIaa, 10_000, "the doorbell");
    read_reg(USB_EHCI_USBCMD_OFFSET, data);
    check(data == (CmdRun | CmdAsync), "IAAD ends");
    set_address(7'd9);
    make_qtd(TokSetup, 1'b0, 1'b0, Requests, 8, qtd);
    u_mem.mem[index(QhCtrl) + 4] = qtd;
    wait_irq(StsErr, 20_000, "no answer");
    check(status_of(qtd)[30:0] == 31'h0008_0248,
          $sformatf("no answer: the qTD's token is 0x%x", status_of(qtd)));
    check(not_for_us == 3, "three attempts");
    u_mem.mem[index(QhCtrl) + 6] = '0;
    set_address(7'd5);
  endtask

  // The same transfers with a full-speed device behind a hub
  task automatic stop_async();
    logic [31:0] status;
    logic        unused_status;
    write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun);
    status = 32'h8000;
    while (status[15]) read_reg(USB_EHCI_USBSTS_OFFSET, status);
    unused_status = ^status;
  endtask

  // Starts the schedule for a full- or low-speed device, and reads its descriptor.
  task automatic start_split_device(usb_speed_e eps, logic [13:0] hub);
    stop_async();
    dev_addr      = 7'd9;
    dev_addr_next = 7'd9;
    dev_toggles   = '0;
    dev_fifo      = {};
    write_split_qh(QhCtrl, QhOut, 4'd0, 1'b1, eps, hub);
    write_split_qh(QhOut, QhIn, EndpOut, 1'b0, eps, hub);
    write_split_qh(QhIn, QhCtrl, EndpIn, 1'b0, eps, hub);
    for (int unsigned i = 0; i < DescLen; i++) u_mem.mem[index(Requests) + 64 + i / 4] = '0;
    write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun | CmdAsync);
    control(64'h0040_0000_0100_0680, 64, 15'(64 - DescLen));
    for (int unsigned i = 0; i < DescLen; i++) begin
      check(u_mem.mem[index(Requests) + 64 + i / 4][8 * (i % 4)+:8] == DevDesc[i],
            "a byte of the full- or low-speed device's descriptor");
    end
  endtask

  logic [7:0] bytes_expected [$];

  // Waits until USBSTS has these bits, the schedules' status, and no other of the two.
  task automatic wait_schedules(logic [1:0] want);
    logic [31:0] status;
    logic        unused_status;
    int unsigned waited;
    waited = 0;
    do begin
      read_reg(USB_EHCI_USBSTS_OFFSET, status);
      waited++;
    end while (status[15:14] != want && waited < 10_000);
    unused_status = ^status;
    check(status[15:14] == want, "the schedules' status");
  endtask

  // Puts one interrupt queue head into every frame.
  task automatic start_periodic(logic [31:0] cmd);
    for (int unsigned i = 0; i < 1024; i++) u_mem.mem[index(FrameList) + i] = QhInt | 32'h2;
    write_reg(USB_EHCI_PERIODICLISTBASE_OFFSET, FrameList);
    write_reg(USB_EHCI_USBCMD_OFFSET, cmd | CmdPeriodic);
    wait_schedules(2'b11);
  endtask

  // An interrupt endpoint at high speed, polled once in each frame, beside control transfers
  task automatic test_interrupt();
    logic [31:0] qtd;
    int unsigned start, frames;
    for (int unsigned i = 0; i < 4 * 512; i++) dev_fifo.push_back(8'($urandom));
    bytes_expected = dev_fifo;
    write_qh(QhInt, Terminate, 7'd0, EndpIn, 1'b0, 1'b0, 512);
    u_mem.mem[index(QhInt) + 2][7:0] = 8'h04;
    make_qtd(TokIn, dev_toggles[EndpIn], 1'b1, InData, 4 * 512, qtd);
    u_mem.mem[index(QhInt) + 4] = qtd;
    start_periodic(CmdRun | CmdAsync);
    start = 0;
    fork
      begin
        while (status_of(qtd)[7] && start < 100 * UframeCycles) begin
          @(negedge clk);
          start++;
        end
      end
      control(64'h0012_0000_0100_0680, 18, 0);
    join
    frames = start / (8 * UframeCycles);
    check(status_of(qtd)[31:0] == {status_of(qtd)[31], 31'h0000_8d00} && frames >= 2 && frames <= 4,
          $sformatf("4 packets in %0d frames, token 0x%x", frames, status_of(qtd)));
    for (int unsigned i = 0; i < 4 * 512; i++) begin
      if (u_mem.mem[index(InData) + i / 4][8*(i%4)+:8] != bytes_expected[i]) begin
        check(1'b0, $sformatf("byte %0d from the interrupt endpoint", i));
        break;
      end
    end
    write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun | CmdAsync);
    wait_schedules(2'b10);
    repeat (UframeCycles + 100) @(negedge clk);
    write_reg(USB_EHCI_USBSTS_OFFSET, StsInt);
  endtask

  // An iTD with eight packets of len bytes in one buffer, and the interrupt with the last
  task automatic write_itd(logic [31:0] itd, logic [31:0] next, logic is_in, logic [31:0] data,
                           int unsigned len);
    logic [14:0] first;
    for (int unsigned i = 0; i < 8; i++) begin
      first = 15'(data[11:0]) + 15'(i * len);
      u_mem.mem[index(itd) + 1 + i] = {4'h8, 12'(len), (i == 7), first[14:12], first[11:0]};
    end
    for (int unsigned i = 0; i < 7; i++) begin
      u_mem.mem[index(itd) + 9 + i] = {data[31:12] + 20'(i), 12'h0};
    end
    u_mem.mem[index(itd) + 9][11:0]  = {is_in ? EndpIsoIn : EndpIsoOut, 1'b0, dev_addr};
    u_mem.mem[index(itd) + 10][11:0] = {is_in, 11'd1024};
    u_mem.mem[index(itd) + 11][1:0]  = 2'd1;
    u_mem.mem[index(itd)]            = next;
  endtask

  // Of the iTD with number i: an OUT's or an IN's buffer
  function automatic logic [31:0] iso_buffer(int unsigned i, int unsigned len);
    return (i == 0) ? OutData + 32'h7e4 : InData + 32'(i * (8 * len + 13));
  endfunction

  // One frame with isochronous transfers: count iTDs, the first an OUT and the others INs, linked
  // two frames ahead, as a driver does. How many of the packets were there?
  task automatic run_itds(int unsigned count, int unsigned len, output int unsigned done);
    logic [31:0] frindex, word, a;
    logic        unused_frindex;
    int unsigned frame, packet;
    iso_received = {};
    iso_ins      = 0;
    iso_len      = len;
    read_reg(USB_EHCI_FRINDEX_OFFSET, frindex);
    unused_frindex = ^frindex;
    frame          = 32'(frindex[12:3]) + 2;
    for (int unsigned i = 0; i < count; i++) begin
      write_itd(Itds + 32'(64 * i), (i + 1 == count) ? Terminate : Itds + 32'(64 * (i + 1)),
                i != 0, iso_buffer(i, len), len);
      for (int unsigned b = 0; b < 8 * len; b++) begin
        a                                     = iso_buffer(i, len) + b;
        u_mem.mem[16'(index(a))][8*a[1:0]+:8] = 8'($urandom);
      end
    end
    u_mem.mem[index(FrameList) + frame % 1024] = Itds;
    repeat (UframeCycles * 24) @(negedge clk);
    u_mem.mem[index(FrameList) + frame % 1024] = Terminate;
    done   = 0;
    packet = 0;
    for (int unsigned u = 0; u < 8; u++) begin
      for (int unsigned i = 0; i < count; i++) begin
        word = u_mem.mem[index(Itds + 32'(64 * i)) + 1 + u];
        if (word[31]) continue;
        done++;
        check(word[31:16] == 16'(len), $sformatf("iTD %0d, microframe %0d: 0x%x", i, u, word));
        for (int unsigned b = 0; b < len; b++) begin
          a = iso_buffer(i, len) + 32'(u * len) + b;
          if (u_mem.mem[16'(index(a))][8*a[1:0]+:8] !=
              ((i == 0) ? iso_received[u][b] : iso_byte(packet, b))) begin
            check(1'b0, $sformatf("iTD %0d, microframe %0d, byte %0d", i, u, b));
            break;
          end
        end
        if (i != 0) packet++;
      end
    end
  endtask

  localparam int unsigned IsoCounts [5] = '{4, 9, 17, 31, 52};
  localparam int unsigned IsoDone [5] = '{32, 52, 90, 144, 208};

  // Isochronous endpoints at high speed, beside bulk and control transfers
  task automatic test_itds();
    int unsigned done;
    for (int unsigned i = 0; i < 1024; i++) u_mem.mem[index(FrameList) + i] = Terminate;
    write_reg(USB_EHCI_PERIODICLISTBASE_OFFSET, FrameList);
    write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun | CmdAsync | CmdPeriodic);
    wait_schedules(2'b11);
    for (int unsigned len = 1; len <= 1024; len = (len < 700) ? 3 * len + 40 : len + 200) begin
      run_itds(3, (len > 1024) ? 1024 : len, done);
      check(done == 24, $sformatf("%0d of 24 packets of %0d bytes", done, len));
    end
    wait_irq(StsInt, 100, "the iTDs' interrupt");
    // As many as Linux would put into 100 us of a microframe
    foreach (IsoCounts[i]) begin
      run_itds(IsoCounts[i], 1024 >> i, done);
      $display("isochronous packets of %0d bytes: %0d of %0d in 8 microframes", 1024 >> i, done,
               8 * IsoCounts[i]);
      check(done >= IsoDone[i], "enough isochronous packets in a microframe");
    end
    write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun | CmdAsync);
    wait_schedules(2'b10);
    write_reg(USB_EHCI_USBSTS_OFFSET, StsInt);
    repeat (10) @(negedge clk);
  endtask

  // An interrupt endpoint of a full- or low-speed device in every frame, beside control transfers:
  // some whole packets and a short one
  task automatic test_split_interrupt(usb_speed_e eps, logic [13:0] hub);
    logic [31:0] qtd;
    int unsigned len, waited;
    len      = fs_max_packet * 3 / 2;
    dev_fifo = {};
    for (int unsigned i = 0; i < len; i++) dev_fifo.push_back(8'($urandom));
    bytes_expected = dev_fifo;
    write_split_qh(QhInt, Terminate, EndpIn, 1'b0, eps, hub);
    u_mem.mem[index(QhInt) + 2][15:0] = 16'h3802;
    make_qtd(TokIn, dev_toggles[EndpIn], 1'b1, InData, 15'(2 * fs_max_packet), qtd);
    u_mem.mem[index(QhInt) + 4] = qtd;
    start_periodic(CmdRun | CmdAsync);
    waited = 0;
    control(64'h0012_0000_0100_0680, 18, 0);
    while (status_of(qtd)[7] && waited < 200 * UframeCycles) begin
      @(negedge clk);
      waited++;
    end
    check(status_of(qtd)[30:0] == {15'(2 * fs_max_packet - len), 16'h8d00},
          $sformatf("the interrupt transfer's token is 0x%x", status_of(qtd)));
    for (int unsigned i = 0; i < len; i++) begin
      if (u_mem.mem[index(InData) + i / 4][8*(i%4)+:8] != bytes_expected[i]) begin
        check(1'b0, $sformatf("byte %0d from the interrupt endpoint", i));
        break;
      end
    end
    write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun | CmdAsync);
    wait_schedules(2'b10);
    repeat (UframeCycles + 100) @(negedge clk);
    write_reg(USB_EHCI_USBSTS_OFFSET, StsInt);
    repeat (10) @(negedge clk);
  endtask

  // One siTD for a packet of len bytes
  task automatic write_sitd(logic [31:0] sitd, logic [31:0] next, logic is_in, logic [31:0] data,
                            int unsigned len, logic [15:0] masks, logic [13:0] hub);
    int unsigned parts;
    parts = (len == 0) ? 1 : (len + 187) / 188;
    u_mem.mem[index(sitd)]     = next;
    u_mem.mem[index(sitd) + 1] = {is_in, hub[13:7], 1'b0, hub[6:0], 4'd0,
                                  is_in ? EndpIsoIn : EndpIsoOut, 1'b0, dev_addr};
    u_mem.mem[index(sitd) + 2] = {16'd0, masks};
    u_mem.mem[index(sitd) + 3] = {1'b1, 1'b0, 4'd0, 10'(len), 8'd0, 8'h80};
    u_mem.mem[index(sitd) + 4] = data;
    u_mem.mem[index(sitd) + 5] = {data[31:12] + 20'd1, 8'd0, parts != 1, 3'(parts)};
    u_mem.mem[index(sitd) + 6] = Terminate;
  endtask

  localparam int unsigned SitdLens [6] = '{0, 1, 188, 189, 500, 900};

  // An OUT and an IN of full-speed isochronous endpoints with len bytes in each of four frames,
  // beside control transfers. Both are within the frame, or in a frame each if not together.
  task automatic test_sitds(int unsigned len, logic [13:0] hub, logic together);
    logic [31:0] frindex, state, a;
    logic [7:0]  start_mask, complete_mask;
    logic        unused_frindex;
    int unsigned frame, first;
    iso_len      = len;
    iso_received = {};
    iso_ins      = 0;
    for (int unsigned i = 0; i < 1024; i++) u_mem.mem[index(FrameList) + i] = Terminate;
    for (int unsigned i = 0; i < 'h1_0000 / 4; i++) begin
      u_mem.mem[index(OutData) + i] = $urandom;
      u_mem.mem[index(InData) + i]  = $urandom;
    end
    write_reg(USB_EHCI_PERIODICLISTBASE_OFFSET, FrameList);
    write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun | CmdAsync | CmdPeriodic);
    wait_schedules(2'b11);
    read_reg(USB_EHCI_FRINDEX_OFFSET, frindex);
    unused_frindex = ^frindex;
    frame          = 32'(frindex[12:3]) + 2;
    start_mask     = 8'((1 << ((len + 187) / 188 + 32'(len == 0))) - 1);
    // Up to the microframe after that in which the packet ends
    first         = (len + 8 + 186) / 187;
    complete_mask = 8'(((1 << first) - 1) << 2);
    // On the root port other transactions can be in the way, and it takes a microframe more.
    if (!together) complete_mask = complete_mask | 8'(complete_mask << 1);
    for (int unsigned i = 0; i < 4; i++) begin
      write_sitd(Itds + 32'(64 * i),
                 together ? (Itds + 32'(64 * (i + 4))) | 32'h4 : Terminate, 1'b0,
                 OutData + 32'(i * 32'h1000) + 32'hf12, len, {8'd0, start_mask}, hub);
      write_sitd(Itds + 32'(64 * (i + 4)), Terminate, 1'b1, InData + 32'(i * 32'h1000) + 32'hf81,
                 len, {complete_mask, 8'h01}, hub);
    end
    for (int unsigned i = 0; i < 4; i++) begin
      u_mem.mem[index(FrameList) + (frame + i) % 1024] = (Itds + 32'(64 * i)) | 32'h4;
      if (!together) begin
        u_mem.mem[index(FrameList) + (frame + 4 + i) % 1024] = (Itds + 32'(64 * (i + 4))) | 32'h4;
      end
    end
    control(64'h0012_0000_0100_0680, 18, 0);
    repeat (UframeCycles * (together ? 50 : 82)) @(negedge clk);
    check(iso_received.size() == 4 && iso_ins == 4,
          $sformatf("%0d OUTs and %0d INs of 4 with %0d bytes", iso_received.size(), iso_ins, len));
    for (int unsigned i = 0; i < 4 && i < 32'(iso_received.size()); i++) begin
      for (int unsigned way = 0; way < 2; way++) begin
        state = u_mem.mem[index(Itds + 32'(64 * (i + 4 * way))) + 3];
        check(state[7:0] == (way == 0 ? 8'h00 : 8'h02) && state[25:16] == '0,
              $sformatf("frame %0d, way %0d: the siTD has 0x%x", i, way, state));
      end
      for (int unsigned b = 0; b < len; b++) begin
        a = OutData + 32'(i * 32'h1000) + 32'hf12 + b;
        if (iso_received[i][b] != u_mem.mem[16'(index(a))][8*a[1:0]+:8]) begin
          check(1'b0, $sformatf("byte %0d of the OUT in frame %0d", b, i));
          break;
        end
        a = InData + 32'(i * 32'h1000) + 32'hf81 + b;
        if (iso_byte(i, b) != u_mem.mem[16'(index(a))][8*a[1:0]+:8]) begin
          check(1'b0, $sformatf("byte %0d of the IN in frame %0d", b, i));
          break;
        end
      end
    end
    write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun | CmdAsync);
    wait_schedules(2'b10);
    repeat (UframeCycles + 100) @(negedge clk);
    write_reg(USB_EHCI_USBSTS_OFFSET, StsInt);
    repeat (10) @(negedge clk);
  endtask

  task automatic test_hub();
    int unsigned out_time, in_time;
    dev_is_hub = 1'b1;
    start_split_device(SpeedFull, {HubPort, HubAddr});
    bulk(1, 1'b1, out_time, in_time);
    $display("%0d start- and %0d complete-splits, %0d NYETs, %.2f Mbyte/s", start_splits,
             complete_splits, split_nyets, 2.0 * mbytes_per_s(BulkBytes, out_time + in_time));
    check(start_splits > 2 * BulkBytes / 64 && split_nyets > 100, "enough splits");
    test_split_interrupt(SpeedFull, {HubPort, HubAddr});
    check(split_parts > 0, "an interrupt packet in parts");
    foreach (SitdLens[i]) test_sitds(SitdLens[i], {HubPort, HubAddr}, 1'b1);
    dev_is_hub = 1'b0;
  endtask

  // A full- or low-speed device on the root port, or a low-speed one behind a
  // full-speed hub there. The hub's address in the queue heads doesn't matter: Linux has 0, and
  // TinyUSB that of the full-speed hub.
  task automatic test_root_port(usb_speed_e eps);
    logic [31:0] qtd;
    int unsigned out_time, in_time, tokens_before;
    fs_max_packet = (eps == SpeedLow) ? 8 : 64;
    dev_low       = (eps == SpeedLow);
    dev_on_port   = 1'b1;
    start_split_device(eps, (eps == SpeedLow) ? 14'($urandom) : 14'h0);
    if (eps == SpeedFull) begin
      bulk(1, 1'b1, out_time, in_time);
      $display("full speed on the root port: %.2f Mbyte/s",
               2.0 * mbytes_per_s(BulkBytes, out_time + in_time));
    end
    test_split_interrupt(eps, 14'h0);
    if (eps == SpeedFull) begin
      foreach (SitdLens[i]) test_sitds(SitdLens[i], 14'h0, 1'b0);
    end
    test_suspend(1'b0);
    test_suspend(1'b1);

    // A device that doesn't answer: the translator tries three times, and then the queue halts.
    dev_silent    = 1'b1;
    tokens_before = port_tokens;
    make_qtd(TokSetup, 1'b0, 1'b0, Requests, 8, qtd);
    u_mem.mem[index(QhCtrl) + 4] = qtd;
    wait_irq(StsErr, 200_000, "no answer through the translator");
    check(status_of(qtd)[30:0] == 31'h0008_0e40,
          $sformatf("no answer: the qTD's token is 0x%x", status_of(qtd)));
    check(port_tokens - tokens_before == 3, "three tries on the port");
    dev_silent = 1'b0;

    // It goes away in a transfer, which then ends with an error, and comes back.
    start_split_device(eps, 14'h0);
    make_qtd(TokIn, 1'b0, 1'b0, InData, 64, qtd);
    u_mem.mem[index(QhIn) + 4] = qtd;
    repeat (20_000) @(negedge clk);
    check(status_of(qtd)[7:0] == 8'h80 || status_of(qtd)[7:0] == 8'h82, "NAKs don't end it");
    attach = 1'b0;
    while (status_of(qtd)[7]) @(negedge clk);
    check(status_of(qtd)[6], "the transfer ends with the connection");
    dev_on_port = 1'b0;
    repeat (UframeCycles + 100) @(negedge clk);
    stop_async();
    wait_irq(StsPcd | StsErr, 50_000, "disconnect in a transfer");
    check_port(Pp | Csc, "disconnect in a transfer");
    write_reg(USB_EHCI_PORTSC_0_OFFSET, Pp | Csc);
  endtask

  // A device that sends near the end of a microframe or frame: the port is disabled only if it
  // still sends at EOF2.
  task automatic test_babble();
    logic [31:0] data;
    int unsigned frame, byte_cycles, len, ends;
    // In cycles of the PHY's clock
    frame       = (speed == SpeedHigh) ? 7500 : 60_000;
    byte_cycles = (speed == SpeedHigh) ? 1 : 40;
    for (int unsigned i = 0; i < 4; i++) begin
      // The end of its packet before the end of the frame, with room for the PHY's delays
      ends = (speed == SpeedHigh) ? 40 : 150;
      len  = $urandom_range(20, 5);
      while (!(host_pkt && u_device.host_data[0] == 8'ha5)) @(negedge clk_usb);
      if (i == 3) ends = 0;
      repeat (frame - ends - len * byte_cycles - ((speed == SpeedHigh) ? 40 : 400)) begin
        @(negedge clk_usb);
      end
      u_device.dev_data[0] = 8'h5a;
      dev_len              = (i == 3) ? 100 : len;
      dev_send             = 1'b1;
      @(negedge clk_usb);
      dev_send = 1'b0;
      if (i < 3) begin
        repeat (1000) @(negedge clk_usb);
        check_port(Pp | Ccs | Ped | {4'h0, 2'(speed), 26'h0}, "a packet that ends in time");
      end
    end
    wait_irq(StsPcd, 2000, "babble");
    read_reg(USB_EHCI_PORTSC_0_OFFSET, data);
    check((data & ~(LsK | LsJ)) == (Pp | Ccs | Pedc), $sformatf("babble: PORTSC is 0x%x", data));
    write_reg(USB_EHCI_PORTSC_0_OFFSET, Pp | Pedc);
    // It ends, and goes back to its pull-up.
    while (dev_busy) @(negedge clk_usb);
    repeat (200_000) @(negedge clk);
    check_port(Pp | Ccs | LsJ, "PEDC cleared");
    reset_port();
  endtask

  // The packets of the test mode: 53 bytes with a DATA0 and the CRC16
  int unsigned test_packets = 0;
  int unsigned known_broken = 0;
  initial begin
    forever begin
      @(negedge clk_usb);
      if (host_pkt && host_len == 56 && u_device.host_data[0] == pid_byte(PidData0) &&
          u_device.host_data[1] == 8'h00 && u_device.host_data[53] == 8'h7e &&
          u_device.host_data[54] == 8'hb6 && u_device.host_data[55] == 8'hce) begin
        test_packets++;
      end
    end
  end

  // Suspends the port, and resumes it from software or from the device. The schedule is empty.
  task automatic test_suspend(logic remote);
    logic [31:0] on, data;
    int unsigned resumes, waited;
    on      = Pp | Ccs | Ped | {4'h0, 2'(speed), 26'h0};
    resumes = u_device.resumes;
    write_reg(USB_EHCI_PORTSC_0_OFFSET, Pp | Ped | Susp);
    data   = '0;
    waited = 0;
    while (!data[7] && waited < 1000) begin
      read_reg(USB_EHCI_PORTSC_0_OFFSET, data);
      waited++;
    end
    check(data == (on | Susp), $sformatf("suspended: PORTSC is 0x%x", data));
    repeat (5000 * 60) @(negedge clk_usb);
    check(u_device.suspended, "the device is suspended");
    if (remote) begin
      u_device.wake = 1'b1;
      wait_irq(StsPcd, 6000, "remote wake");
      repeat (1000 * 60) @(negedge clk_usb);
      u_device.wake = 1'b0;
    end else begin
      write_reg(USB_EHCI_PORTSC_0_OFFSET, Pp | Ped | Susp | Fpr);
    end
    repeat (1000 * 60) @(negedge clk_usb);
    check_port(on | Susp | Fpr, "a resume");
    write_reg(USB_EHCI_PORTSC_0_OFFSET, Pp | Ped);
    repeat (50 * 60) @(negedge clk_usb);
    check_port(on, "after a resume");
    check(u_device.resumes == resumes + 1 && !u_device.suspended &&
          high_speed == (speed == SpeedHigh), "the device after a resume");
    read_reg(USB_EHCI_USBSTS_OFFSET, data);
    check(!data[2], "no other port change");
    control(64'h0012_0000_0100_0680, 18, 0);
  endtask

  // Stops the controller again and again in a transfer, near the end of a microframe, which must
  // not lose or repeat anything.
  task automatic test_stop();
    logic [31:0] status, frindex, frindex_before;
    logic [7:0]  tuning;
    logic        unused_status;
    while (stops != 0) begin
      read_reg(USB_EHCI_FRINDEX_OFFSET, frindex_before);
      frindex = frindex_before;
      while (frindex == frindex_before) read_reg(USB_EHCI_FRINDEX_OFFSET, frindex);
      repeat ($urandom_range(UframeCycles, UframeCycles - 700)) @(negedge clk);
      write_reg(USB_EHCI_USBCMD_OFFSET, (CmdRun & ~32'h1) | CmdAsync);
      status = '0;
      while (!status[12]) read_reg(USB_EHCI_USBSTS_OFFSET, status);
      unused_status = ^status;
      check(!status[15], "halted with the schedule still active");
      reads_halted = mem_reads;
      repeat (1000) @(negedge clk);
      check(mem_reads == reads_halted, "no DMA when halted");
      write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun | CmdAsync);
      // The PHY's registers, while the transfer goes on
      repeat ($urandom_range(3000)) @(negedge clk);
      tuning = 8'($urandom);
      write_phy(8'h80, tuning);
      read_phy(8'h80, tuning);
      stops--;
    end
  endtask

  // The time is in tenths of a cycle of the PHY's clock.
  function automatic real mbytes_per_s(int unsigned bytes, int unsigned ticks);
    return (real'(bytes) * 60.0 * 10.0) / real'(ticks);
  endfunction

  initial begin
    logic [31:0] data;
    int unsigned out_time, in_time, waited;
    real         out_rate, in_rate;
    @(negedge clk);
    rst_n = 1'b0;
    repeat (5) @(negedge clk);
    rst_n = 1'b1;
    repeat (100) @(negedge clk);
    read_reg(USB_EHCI_STATUS_OFFSET, data);
    check(data == 32'h1, "USB_ACTIVE");
    test_phy_registers();

    // The first steps of the programmer's guide
    write_reg(USB_EHCI_USBCMD_OFFSET, 32'h2);
    data = 32'h2;
    while (data[1]) read_reg(USB_EHCI_USBCMD_OFFSET, data);
    write_reg(USB_EHCI_USBMODE_OFFSET, 32'h3);
    write_reg(USB_EHCI_INTR_ENABLE_OFFSET, 32'h3);
    write_reg(USB_EHCI_USBINTR_OFFSET, StsInt | StsErr | StsPcd | StsHse | StsIaa);
    write_reg(USB_EHCI_ASYNCLISTADDR_OFFSET, QhCtrl);
    write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun);
    write_reg(USB_EHCI_CONFIGFLAG_OFFSET, 32'h1);
    attach = 1'b1;
    repeat (2000) @(negedge clk);
    check_port('0, "no power");
    attach = 1'b0;
    write_reg(USB_EHCI_PORTSC_0_OFFSET, Pp);
    repeat (2000) @(negedge clk);
    check_port(Pp, "no device");
    read_reg(USB_EHCI_STATUS_OFFSET, data);
    check(data == 32'h3, "STATUS.POWER");

    connect(SpeedHigh);
    reset_port();

    write_qh(QhCtrl, QhOut, 7'd0, 4'd0, 1'b1, 1'b1, 64);
    write_qh(QhOut, QhIn, 7'd5, EndpOut, 1'b0, 1'b0, 512);
    write_qh(QhIn, QhCtrl, 7'd5, EndpIn, 1'b0, 1'b0, 512);
    write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun | CmdAsync);

    // GET_DESCRIPTOR for more than there is, then SET_ADDRESS
    control(64'h0040_0000_0100_0680, 64, 15'(64 - DescLen));
    for (int unsigned i = 0; i < DescLen; i++) begin
      check(u_mem.mem[index(Requests) + 64 + i / 4][8 * (i % 4)+:8] == DevDesc[i],
            "a byte of the descriptor");
    end
    control(64'h0000_0000_0005_0500, 0, 0);
    check(dev_addr == 7'd5, "SET_ADDRESS");
    set_address(7'd5);

    // Bulk data: one way at a time without NAKs, then with NAKs and NYETs and both directions at
    // once
    bulk(3, 1'b0, out_time, in_time);
    out_rate = mbytes_per_s(3 * BulkBytes, out_time);
    in_rate  = mbytes_per_s(3 * BulkBytes, in_time);
    $display("bulk OUT %.1f Mbyte/s, bulk IN %.1f Mbyte/s", out_rate, in_rate);
    check(out_rate > 34.0 && in_rate > 30.0, "the payload moves beside the transactions");
    check(out_rate > 15.0 && in_rate > 15.0, "the rate of bulk data");
    dev_nak = 1'b1;
    bulk(3, 1'b1, out_time, in_time);
    test_events();
    stops = 30;
    fork
      test_stop();
      bulk(3, 1'b1, out_time, in_time);
    join
    dev_nak = 1'b0;
    $display("%0d NAKs, %0d NYETs, %0d PINGs", naks, nyets, pings);
    check(naks > 20 && nyets > 5 && pings > 10, "enough of each");
    control(64'h0012_0000_0100_0680, 18, 0);

    // Software disables the port, and a new reset enables it.
    write_reg(USB_EHCI_PORTSC_0_OFFSET, Pp);
    repeat (100) @(negedge clk);
    read_reg(USB_EHCI_PORTSC_0_OFFSET, data);
    check((data & ~(LsK | LsJ)) == (Pp | Ccs), $sformatf("disabled: PORTSC is 0x%x", data));
    reset_port();
    set_address(7'd0);
    control(64'h0012_0000_0100_0680, 18, 0);
    test_suspend(1'b0);
    test_suspend(1'b1);

    test_interrupt();
    test_itds();
    test_hub();
    write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun);
    test_babble();

    // The device goes away.
    attach = 1'b0;
    wait_irq(StsPcd, 50_000, "disconnect");
    check_port(Pp | Csc, "disconnect");
    write_reg(USB_EHCI_PORTSC_0_OFFSET, Pp | Csc);
    write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun);

    // The other speeds, for the root-port transaction translator
    connect(SpeedFull);
    reset_port();
    test_babble();
    test_root_port(SpeedFull);
    connect(SpeedFull);
    reset_port();
    test_root_port(SpeedLow);
    connect(SpeedLow);
    reset_port();
    test_root_port(SpeedLow);
    connect(SpeedLow);
    reset_port();

    // Overcurrent
    overcurrent = 1'b1;
    wait_irq(StsPcd, 100, "overcurrent");
    check_port(Oca | Occ, "overcurrent");
    repeat (100) @(negedge clk_usb);
    check(!phy_req.drv_vbus, "the port's power is off");
    overcurrent = 1'b0;
    repeat (10) @(negedge clk);
    write_reg(USB_EHCI_PORTSC_0_OFFSET, Occ);
    check_port('0, "OCC cleared");
    write_reg(USB_EHCI_USBSTS_OFFSET, StsPcd);
    attach = 1'b0;
    write_reg(USB_EHCI_PORTSC_0_OFFSET, Pp);
    repeat (2000) @(negedge clk);

    // The PHY goes away and comes back, with a device all the time.
    connect(SpeedHigh);
    phy_power = 1'b0;
    wait_irq(StsPcd, 200, "the PHY is lost");
    check(intr_phy_lost, "the interrupt for a lost PHY");
    check_port(Pp | Csc, "the PHY is lost");
    write_reg(USB_EHCI_PORTSC_0_OFFSET, Pp | Csc);
    phy_power = 1'b1;
    write_reg(USB_EHCI_PHY_STATUS_OFFSET, 32'h100);
    repeat (3) @(negedge clk);
    check(!intr_phy_lost, "LOST cleared");
    wait_irq(StsPcd, 20_000, "the PHY is back");
    check_port(Pp | Ccs | Csc | LsJ, "the PHY is back");

    // A test mode, as EHCI section 4.14 has it: the controller is halted, and HCRESET ends it. The
    // test packets go through the PHY adapter.
    write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun & ~32'h1);
    repeat (UframeCycles * 2) @(negedge clk);
    test_packets = 0;
    write_reg(USB_EHCI_PORTSC_0_OFFSET, Pp | 32'h4_0000);
    repeat (UframeCycles) @(negedge clk);
    read_reg(USB_EHCI_PORTSC_0_OFFSET, data);
    check(data[19:16] == 4'd4, "PTC");
    check(test_packets > 30, $sformatf("%0d test packets", test_packets));
    known_broken = broken_rules;  // the device is not at high speed

    // HCRESET turns the port off.
    write_reg(USB_EHCI_USBCMD_OFFSET, 32'h2);
    data   = 32'h2;
    waited = 0;
    while (data[1] && waited < 100) begin
      read_reg(USB_EHCI_USBCMD_OFFSET, data);
      waited++;
    end
    check_port('0, "after HCRESET");
    repeat (100) @(negedge clk);
    check(!phy_req.drv_vbus, "no power after HCRESET");

    check(mem_errors == 0 && bus_errors == 0 && broken_rules == known_broken && !intr_phy_lost,
          "no rule broken");
    check(phy_resets == 1, "the PHY's resets");  // since its last one
    if (errors == 0) $display("PASS usb_ehci_tb");
    else $display("FAIL usb_ehci_tb: %0d errors", errors);
    $finish;
  end

  // A test that never ends
  initial begin
    #2s;
    $display("FAIL usb_ehci_tb: timeout");
    $finish;
  end

endmodule
