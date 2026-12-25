// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Test of the whole controller with two ports (run.sh), used through its registers and memory as a
// driver would. Each port has the UTMI+ device model on a PHY clock of its own, with a bulk OUT
// endpoint, and a bulk IN endpoint that returns what the other one got. (A low-speed device has no
// bulk endpoints, but here it does.)
//
// Devices of different speeds are used on both ports at the same time. Then one port is
// suspended, loses its power, its device or its PHY's clock while the other one works on. Prints
// PASS or FAIL.

module usb_ehci_second_port_tb;
  import usb_ehci_pkg::*;
  import usb_ehci_reg_pkg::*;

  localparam int unsigned Words = 16384;
  localparam logic [31:0] Base = 32'h1000_0000;
  localparam int unsigned ResetCycles = 300_000;  // of clk: 6 ms

  localparam logic [31:0] StsPcd = 32'h4;
  // USBCMD, with an interrupt threshold of one microframe
  localparam logic [31:0] CmdRun = 32'h1_0001;
  localparam logic [31:0] CmdAsync = 32'h20;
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
  localparam logic [31:0] Pp = 32'h1000;
  // PHY_ACC
  localparam logic [31:0] PhyBusy = 32'h80_0000;
  localparam logic [31:0] PhyDone = 32'h100_0000;
  localparam logic [31:0] PhyGo = 32'h200_0000;
  localparam logic [31:0] PhyErr = 32'hc00_0000;

  int unsigned errors = 0;
  logic        clk;
  logic        clk_usb, clk_usb1;
  logic        rst_n = 1'b1;
  logic [1:0]  phy_power = 2'b11;
  logic [1:0]  phy_rst_n;  // the PHY has power, and is not in reset

  // 50 MHz against the PHYs' 60 MHz, which differ by 0.1%
  initial begin
    clk = 1'b0;
    forever #6000 clk = !clk;
  end
  initial begin
    clk_usb = 1'b0;
    forever #5000 clk_usb = !clk_usb && phy_rst_n[0];
  end
  initial begin
    clk_usb1 = 1'b0;
    #1234;
    forever #5005 clk_usb1 = !clk_usb1 && phy_rst_n[1];
  end

  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      if (errors < 30) $display("ERROR at %0d us: %s", $time / 600_000, what);
    end
  endtask

  ////////////////////
  // The controller //
  ////////////////////

  tlul_pkg::tl_h2d_t tl_h2d, dma_h2d;
  tlul_pkg::tl_d2h_t tl_d2h, dma_d2h;
  prim_alert_pkg::alert_tx_t [NumAlerts-1:0] alert_tx;
  logic               intr_ehci, intr_phy_lost;
  logic         [1:0] overcurrent = '0;
  logic         [1:0] utmi_rst_n;
  phy_reg_req_t [1:0] phy_reg_req;
  phy_reg_rsp_t [1:0] phy_reg_rsp;
  utmi_req_t    [1:0] utmi_req;
  utmi_rsp_t    [1:0] utmi_rsp;
  logic         [1:0] comp_dp, comp_dn, comp_d, comp_oc;

  usb_ehci #(
    .NumPorts(2)
  ) u_dut (
    .clk_i                  (clk),
    .rst_ni                 (rst_n),
    .clk_usb_i              (clk_usb),
    .rst_usb_ni             (rst_n && phy_power[0]),
    .clk_usb1_i             (clk_usb1),
    .rst_usb1_ni            (rst_n && phy_power[1]),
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
    .companion_tx_d_i       ('0),
    .companion_tx_se0_i     ('0),
    .companion_tx_oe_i      ('0),
    .companion_rx_dp_o      (comp_dp),
    .companion_rx_dn_o      (comp_dn),
    .companion_rx_d_o       (comp_d),
    .companion_power_i      ('0),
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

  logic unused_bits;
  assign unused_bits = ^{alert_tx, comp_dp, comp_dn, comp_d, comp_oc, intr_ehci, mem_reads,
                         mem_writes, mem_most};

  //////////////////////////
  // The PHYs and devices //
  //////////////////////////

  localparam int unsigned MaxPacket = 512;
  localparam logic [3:0] EndpOut = 4'd1;
  localparam logic [3:0] EndpIn = 4'd2;
  localparam logic [6:0] DevAddrs [2] = '{7'h2a, 7'h15};

  logic       [1:0] attach = '0;
  usb_speed_e [1:0] speed = {SpeedHigh, SpeedHigh};
  logic       [1:0] dev_nak = '0;       // for all INs
  logic       [1:0] dev_restart = '0;   // both endpoints begin again with DATA0
  int unsigned      in_naks [2] = '{0, 0};
  int unsigned      broken_rules [2];
  logic       [1:0] high_speed;
  logic [7:0]       phy_regs [2][256];

  for (genvar p = 0; p < 2; p++) begin : gen_devices
    logic dev_clk;
    if (p == 0) begin : gen_clk
      assign dev_clk = clk_usb;
    end else begin : gen_clk1
      assign dev_clk = clk_usb1;
    end
    assign phy_rst_n[p] = phy_power[p] && !utmi_req[p].phy_reset;

    initial begin
      phy_reg_rsp[p] = '0;
      forever begin
        @(negedge dev_clk);
        phy_reg_rsp[p] = '0;
        if (phy_reg_req[p].valid) begin
          check(utmi_rst_n[p], "a PHY register in reset");
          repeat (4) @(negedge dev_clk);
          if (phy_reg_req[p].we) phy_regs[p][phy_reg_req[p].addr] = phy_reg_req[p].wdata;
          phy_reg_rsp[p].rdata = phy_regs[p][phy_reg_req[p].addr];
          phy_reg_rsp[p].done  = 1'b1;
        end
      end
    end

    logic        host_busy, host_pkt, dev_busy;
    logic        dev_send = 1'b0;
    int unsigned dev_len = 0;
    int unsigned host_len, host_gap, resets, keep_alives;
    logic        unused_device;
    assign unused_device = ^{host_busy, host_gap, resets, keep_alives};
    usb_ehci_utmi_device u_device (
      .clk_i        (dev_clk),
      .rst_ni       (rst_n && phy_rst_n[p]),
      .utmi_req_i   (utmi_req[p]),
      .utmi_rsp_o   (utmi_rsp[p]),
      .attach_i     (attach[p]),
      .speed_i      (speed[p]),
      .stall_i      (1'b0),
      .host_busy_o  (host_busy),
      .host_pkt_o   (host_pkt),
      .host_len_o   (host_len),
      .host_gap_o   (host_gap),
      .dev_send_i   (dev_send),
      .dev_len_i    (dev_len),
      .dev_err_i    (1'b0),
      .dev_busy_o   (dev_busy),
      .high_speed_o (high_speed[p]),
      .resets_o     (resets),
      .keep_alives_o(keep_alives),
      .errors_o     (broken_rules[p])
    );

    task automatic answer(int unsigned len);
      repeat ((speed[p] == SpeedHigh) ? $urandom_range(40, 8) : (speed[p] == SpeedFull) ?
              $urandom_range(50, 12) : $urandom_range(400, 90)) @(negedge dev_clk);
      dev_len  = len;
      dev_send = attach[p];
      @(negedge dev_clk);
      dev_send = 1'b0;
    endtask

    // Packets wait in a queue between the endpoints; an IN takes one when its ACK has come.
    initial begin
      logic        out_next, out_toggle, in_toggle, in_sent;
      logic [15:0] crc;
      logic [7:0]  fifo [$];
      int unsigned lens [$];
      int unsigned n, waited;
      pid_e        pid;
      out_next   = 1'b0;
      in_sent    = 1'b0;
      out_toggle = 1'b0;
      in_toggle  = 1'b0;
      forever begin
        @(negedge dev_clk);
        if (dev_restart[p]) begin
          out_toggle     = 1'b0;
          in_toggle      = 1'b0;
          in_sent        = 1'b0;
          fifo           = {};
          lens           = {};
          dev_restart[p] = 1'b0;
        end
        if (host_pkt && host_len != 0) begin
          pid = pid_e'(u_device.host_data[0][3:0]);
          crc = '1;
          for (int unsigned i = 1; i < host_len; i++) crc = crc16_byte(crc, u_device.host_data[i]);
          if (pid == PidAck) begin
            if (in_sent) begin
              in_toggle = !in_toggle;
              n         = lens.pop_front();
              repeat (n) void'(fifo.pop_front());
            end
            in_sent = 1'b0;
          end else if (pid inside {PidData0, PidData1}) begin
            if (out_next && crc == Crc16Residual) begin
              n = host_len - 3;
              if ((pid == PidData1) == out_toggle) begin
                for (int unsigned i = 0; i < n; i++) fifo.push_back(u_device.host_data[i + 1]);
                lens.push_back(n);
                out_toggle = !out_toggle;
              end
              u_device.dev_data[0] = pid_byte(PidAck);
              answer(1);
            end
            out_next = 1'b0;
          end else if (host_len == 3 && pid inside {PidOut, PidIn, PidPing} &&
                       u_device.host_data[1][6:0] == DevAddrs[p]) begin
            out_next = 1'b0;
            in_sent  = 1'b0;
            if (pid == PidOut) begin
              out_next = 1'b1;
            end else if (pid == PidPing) begin
              u_device.dev_data[0] = pid_byte(PidAck);
              answer(1);
            end else if (dev_nak[p] || lens.size() == 0) begin
              in_naks[p]++;
              u_device.dev_data[0] = pid_byte(PidNak);
              answer(1);
            end else begin
              n                    = lens[0];
              u_device.dev_data[0] = pid_byte(in_toggle ? PidData1 : PidData0);
              crc                  = '1;
              for (int unsigned i = 0; i < n; i++) begin
                u_device.dev_data[i + 1] = fifo[i];
                crc                      = crc16_byte(crc, fifo[i]);
              end
              u_device.dev_data[n + 1] = ~crc[7:0];
              u_device.dev_data[n + 2] = ~crc[15:8];
              answer(n + 3);
              in_sent = 1'b1;
              waited  = 0;
              while (dev_busy && waited < 100_000) begin
                @(negedge dev_clk);
                waited++;
              end
            end
          end else begin
            out_next = 1'b0;
            in_sent  = 1'b0;
          end
        end
      end
    end
  end

  ////////////////
  // The driver //
  ////////////////

  // In memory: a queue head that is always halted, then two for each port, their qTDs and data
  localparam logic [31:0] QhHead = Base;
  localparam logic [31:0] Qhs = Base + 32'h40;
  localparam logic [31:0] Qtds = Base + 32'h400;
  localparam logic [31:0] Data = Base + 32'h4000;
  localparam logic [31:0] Terminate = 32'h1;

  int unsigned next_qtd [2] = '{0, 0};

  function automatic int unsigned index(logic [31:0] a);
    return (a - Base) >> 2;
  endfunction

  function automatic logic [31:0] qh_addr(int unsigned p, logic in);
    return Qhs + 32'(128 * p) + (in ? 32'h40 : 32'h0);
  endfunction

  function automatic logic [31:0] data_addr(int unsigned p, logic in);
    return Data + 32'(32'h4000 * p) + (in ? 32'h2000 : 32'h0);
  endfunction

  task automatic write_qh(int unsigned p, logic in);
    logic [31:0] qh;
    logic [10:0] max_packet;
    logic [31:0] next;
    qh         = qh_addr(p, in);
    max_packet = (speed[p] == SpeedHigh) ? 11'(MaxPacket) : (speed[p] == SpeedFull) ? 11'd64 :
                 11'd8;
    next       = !in ? qh_addr(p, 1'b1) : (p == 0) ? qh_addr(1, 1'b0) : QhHead;
    u_mem.mem[index(qh)]     = next | 32'h2;
    u_mem.mem[index(qh) + 1] = {4'd4, 1'b0, max_packet, 1'b0, 1'b0, 2'(speed[p]),
                                in ? EndpIn : EndpOut, 1'b0, DevAddrs[p]};
    // The root hub's address is 0, and the port's number begins with 1.
    u_mem.mem[index(qh) + 2] = {2'b01, (speed[p] == SpeedHigh) ? 7'd0 : 7'(p + 1), 7'd0, 16'h0};
    u_mem.mem[index(qh) + 3] = '0;
    u_mem.mem[index(qh) + 4] = Terminate;
    u_mem.mem[index(qh) + 5] = Terminate;
    for (int unsigned i = 6; i < 12; i++) u_mem.mem[index(qh) + i] = '0;
  endtask

  task automatic make_qtd(int unsigned p, logic in, logic [14:0] len, output logic [31:0] qtd);
    logic [31:0] data;
    data        = data_addr(p, in);
    qtd         = Qtds + 32'(32 * (16 * p + next_qtd[p]));
    next_qtd[p] = (next_qtd[p] + 1) % 16;
    u_mem.mem[index(qtd)]     = Terminate;
    u_mem.mem[index(qtd) + 1] = Terminate;
    u_mem.mem[index(qtd) + 2] = {1'b0, len, 4'd0, 2'd3, in ? 2'd1 : 2'd0, 8'h80};
    u_mem.mem[index(qtd) + 3] = data;
    for (int unsigned i = 1; i < 5; i++) begin
      u_mem.mem[index(qtd) + 3 + i] = {data[31:12] + 20'(i), 12'h0};
    end
    u_mem.mem[index(qh_addr(p, in)) + 4] = qtd;
  endtask

  // Moves len bytes to port p's device and back, or stops at an error.
  task automatic loop_back(int unsigned p, int unsigned len, output logic ok);
    logic [31:0] qtd [2];
    int unsigned waited, words;
    words = (len + 3) / 4;
    for (int unsigned i = 0; i < words; i++) begin
      u_mem.mem[index(data_addr(p, 1'b0)) + i] = $urandom;
      u_mem.mem[index(data_addr(p, 1'b1)) + i] = '0;
    end
    ok = 1'b1;
    for (int unsigned i = 0; i < 2 && ok; i++) begin
      make_qtd(p, i == 1, 15'(len), qtd[i]);
      waited = 0;
      while (u_mem.mem[index(qtd[i]) + 2][7] && waited < 2_000_000) begin
        @(negedge clk);
        waited++;
      end
      check(waited < 2_000_000, $sformatf("a transfer on port %0d ends", p + 1));
      ok = (u_mem.mem[index(qtd[i]) + 2][30:16] == '0) && !u_mem.mem[index(qtd[i]) + 2][7] &&
           !u_mem.mem[index(qtd[i]) + 2][6];
    end
    if (ok) begin
      for (int unsigned i = 0; i < words; i++) begin
        if (u_mem.mem[index(data_addr(p, 1'b1)) + i] !=
            u_mem.mem[index(data_addr(p, 1'b0)) + i]) begin
          check(1'b0, $sformatf("word %0d on port %0d", i, p + 1));
          break;
        end
      end
    end
  endtask

  function automatic int unsigned transfer_len(int unsigned p);
    return (speed[p] == SpeedHigh) ? 6144 : (speed[p] == SpeedFull) ? 1024 : 64;
  endfunction

  // Transfers on port p until busy falls, which must all be good
  task automatic keep_busy(int unsigned p, ref logic busy, output int unsigned count);
    logic ok;
    count = 0;
    while (busy) begin
      loop_back(p, transfer_len(p), ok);
      check(ok, $sformatf("a transfer on port %0d, which nothing disturbs", p + 1));
      count++;
    end
  endtask

  // The threads for the two ports share the register port.
  semaphore host_free = new(1);

  task automatic read_reg(logic [12:0] offset, output logic [31:0] data);
    host_free.get();
    u_host.read(32'(offset), data);
    host_free.put();
  endtask

  task automatic write_reg(logic [12:0] offset, logic [31:0] data);
    host_free.get();
    u_host.write(32'(offset), data);
    host_free.put();
  endtask

  function automatic logic [12:0] portsc(int unsigned p);
    return (p == 0) ? USB_EHCI_PORTSC_0_OFFSET : USB_EHCI_PORTSC_1_OFFSET;
  endfunction

  // PORTSC without the state of the lines and the owner
  task automatic check_port(int unsigned p, logic [31:0] want, string what);
    logic [31:0] got;
    read_reg(portsc(p), got);
    check((got & 32'h0000_11ff) == want,
          $sformatf("%s: PORTSC of port %0d is 0x%x, not 0x%x", what, p + 1, got, want));
  endtask

  // Waits until PORTSC has these bits.
  task automatic wait_port(int unsigned p, logic [31:0] mask, logic [31:0] want, string what);
    logic [31:0] got;
    int unsigned waited;
    waited = 0;
    read_reg(portsc(p), got);
    while ((got & mask) != want && waited < 10_000) begin
      repeat (50) @(negedge clk);
      read_reg(portsc(p), got);
      waited++;
    end
    check((got & mask) == want, $sformatf("%s: PORTSC of port %0d is 0x%x", what, p + 1, got));
  endtask

  task automatic start_port(int unsigned p);
    wait_port(p, Ccs | Csc, Ccs | Csc, "connect");
    write_reg(portsc(p), Pp | Csc);
    write_reg(portsc(p), Pp | Pr);
    repeat (ResetCycles) @(negedge clk);
    write_reg(portsc(p), Pp);
    wait_port(p, Pr, '0, "reset");
    check_port(p, Pp | Ccs | Ped, "enabled");
    check(high_speed[p] == (speed[p] == SpeedHigh), $sformatf("the speed on port %0d", p + 1));
  endtask

  // Schedule off, new devices on the ports, schedule on
  task automatic plug(usb_speed_e speed1, usb_speed_e speed0);
    logic [31:0] status;
    logic        unused_status;
    write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun);
    status = 32'h8000;
    while (status[15]) read_reg(USB_EHCI_USBSTS_OFFSET, status);
    unused_status = ^status;
    check(status[12] == 1'b0, "the controller runs");
    attach = '0;
    for (int unsigned p = 0; p < 2; p++) begin
      wait_port(p, Ccs, '0, "disconnect");
      write_reg(portsc(p), Pp | Csc | Pedc | Occ);
    end
    speed       = {speed1, speed0};
    dev_restart = '1;
    repeat (100) @(negedge clk);
    attach = '1;
    fork
      start_port(0);
      start_port(1);
    join
    for (int unsigned p = 0; p < 2; p++) begin
      write_qh(p, 1'b0);
      write_qh(p, 1'b1);
    end
    write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun | CmdAsync);
  endtask

  task automatic access_phy(int unsigned p, logic we, logic [7:0] wdata, output logic [31:0] value);
    logic [12:0] offset;
    offset = (p == 0) ? USB_EHCI_PHY_ACC_0_OFFSET : USB_EHCI_PHY_ACC_1_OFFSET;
    write_reg(offset, PhyGo | {9'h0, we, 6'h0, 8'h16, wdata});
    value = PhyBusy;
    while ((value & PhyBusy) != '0) read_reg(offset, value);
  endtask

  task automatic start_controller();
    logic [31:0] data;
    write_reg(USB_EHCI_USBCMD_OFFSET, 32'h2);
    data = 32'h2;
    while (data[1]) read_reg(USB_EHCI_USBCMD_OFFSET, data);
    write_reg(USB_EHCI_USBMODE_OFFSET, 32'h3);
    write_reg(USB_EHCI_INTR_ENABLE_OFFSET, 32'h3);
    write_reg(USB_EHCI_ASYNCLISTADDR_OFFSET, QhHead);
    write_reg(USB_EHCI_USBCMD_OFFSET, CmdRun);
    write_reg(USB_EHCI_CONFIGFLAG_OFFSET, 32'h1);
    for (int unsigned p = 0; p < 2; p++) begin
      write_reg(portsc(p), Pp);
      read_reg(USB_EHCI_STATUS_OFFSET, data);
      check(data == ((p == 0) ? 32'h3 : 32'h7), $sformatf("STATUS.POWER: 0x%x", data));
    end
  endtask

  typedef enum logic [2:0] {
    EvUnplug,
    EvSuspend,
    EvOvercurrent,
    EvPhyLost,
    EvPhyReset,
    EvDisable
  } event_e;

  // Something happens to port p in its transfers, while those of the other port go on.
  task automatic test_event(int unsigned p, event_e what);
    logic        busy, ok;
    logic [31:0] data;
    int unsigned count;
    busy = 1'b1;
    write_reg(USB_EHCI_USBSTS_OFFSET, StsPcd);
    fork
      keep_busy(1 - p, busy, count);
      begin
        logic going;
        going = 1'b1;
        fork
          begin
            ok = 1'b1;
            while (going && ok) loop_back(p, transfer_len(p), ok);
          end
          begin
            repeat ($urandom_range(20_000, 10_000)) @(negedge clk);
            going = 1'b0;
            unique case (what)
              EvUnplug:      attach[p] = 1'b0;
              EvOvercurrent: overcurrent[p] = 1'b1;
              EvPhyLost:     phy_power[p] = 1'b0;
              EvPhyReset:    write_reg(USB_EHCI_PHY_CTRL_OFFSET, 32'(1 << p));
              EvDisable:     write_reg(portsc(p), Pp);
              default: ;  // Software suspends a port when its transfers have ended.
            endcase
          end
        join
        unique case (what)
          EvSuspend: begin
            check(ok, "the transfers before the suspend");
            write_reg(portsc(p), Pp | Ped | Susp);
            repeat (200_000) @(negedge clk);
            check_port(p, Pp | Ccs | Ped | Susp, "suspended");
            write_reg(portsc(p), Pp | Ped | Susp | Fpr);
            repeat (100_000) @(negedge clk);
            check_port(p, Pp | Ccs | Ped | Susp | Fpr, "resume");
            write_reg(portsc(p), Pp | Ped | Susp);
            wait_port(p, Susp | Fpr, '0, "the end of the resume");
            check_port(p, Pp | Ccs | Ped, "resumed");
            repeat (3) begin
              loop_back(p, transfer_len(p), ok);
              check(ok, "a transfer after the resume");
            end
          end
          EvOvercurrent: begin
            wait_port(p, Oca | Occ | Ped, Oca | Occ, "overcurrent");
            overcurrent[p] = 1'b0;
            wait_port(p, Oca, '0, "the end of the overcurrent");
          end
          EvPhyLost, EvPhyReset: begin
            wait_port(p, Ccs | Csc | Ped, Csc, "no PHY");
            read_reg(USB_EHCI_PHY_STATUS_OFFSET, data);
            check(data == ((what == EvPhyLost) ? 32'(16'h100 << p) : 32'h0) + 32'(2'b11 ^ (1 << p)),
                  $sformatf("PHY_STATUS without the PHY: 0x%x", data));
            check(intr_phy_lost == (what == EvPhyLost), "the interrupt for a lost PHY");
            access_phy(p, 1'b0, 8'h00, data);
            check((data & PhyErr) == 32'h800_0000, "a register of a PHY without a clock");
            check(utmi_req[p].phy_reset == (what == EvPhyReset) && !utmi_req[1 - p].phy_reset,
                  "the reset of one PHY");
            access_phy(1 - p, 1'b0, 8'h00, data);
            check((data & PhyErr) == '0 && data[7:0] == 8'ha0 + 8'(1 - p), "the other PHY");
            phy_power[p] = 1'b1;
            write_reg(USB_EHCI_PHY_CTRL_OFFSET, 32'h0);
            wait_port(p, Ccs, Ccs, "the PHY is back");
            read_reg(USB_EHCI_PHY_STATUS_OFFSET, data);
            check(data[1:0] == 2'b11, "PHY_STATUS with the PHY");
            write_reg(USB_EHCI_PHY_STATUS_OFFSET, 32'hffff_ffff);
            repeat (5) @(negedge clk);
            check(!intr_phy_lost, "the end of the interrupt");
          end
          EvDisable: wait_port(p, Ccs | Csc | Ped | Pedc, Ccs, "disabled");
          default:   wait_port(p, Ccs | Csc | Ped, Csc, "unplugged");
        endcase
        read_reg(USB_EHCI_USBSTS_OFFSET, data);
        check(data[2] == !(what inside {EvSuspend, EvDisable}), "port change detect");
        busy = 1'b0;
      end
    join
    check(count != 0, "the other port's transfers");
    check_port(1 - p, Pp | Ccs | Ped, "the other port");
  endtask

  initial begin
    logic [31:0] data;
    for (int unsigned i = 0; i < Words; i++) u_mem.mem[i] = '0;
    @(negedge clk);
    rst_n = 1'b0;
    repeat (5) @(negedge clk);
    rst_n = 1'b1;
    repeat (100) @(negedge clk);

    read_reg(USB_EHCI_STATUS_OFFSET, data);
    check(data == 32'h1, "USB_ACTIVE");
    read_reg(USB_EHCI_BUILD_CONFIG_OFFSET, data);
    check(data[3:0] == 4'd2, "BUILD_CONFIG.NUM_PORTS");
    read_reg(USB_EHCI_HCSPARAMS_OFFSET, data);
    check(data[3:0] == 4'd2, "HCSPARAMS.N_PORTS");
    read_reg(USB_EHCI_PHY_STATUS_OFFSET, data);
    check(data == 32'h3, "PHY_STATUS");
    for (int unsigned p = 0; p < 2; p++) begin
      access_phy(p, 1'b1, 8'ha0 + 8'(p), data);
      check((data & (PhyDone | PhyErr)) == PhyDone, "a write of a PHY register");
    end
    for (int unsigned p = 0; p < 2; p++) begin
      access_phy(p, 1'b0, 8'h00, data);
      check((data & (PhyDone | PhyErr)) == PhyDone && data[7:0] == 8'ha0 + 8'(p) &&
            phy_regs[p][8'h16] == data[7:0], "each PHY has its registers");
    end

    u_mem.mem[index(QhHead)]     = qh_addr(0, 1'b0) | 32'h2;
    u_mem.mem[index(QhHead) + 1] = 32'h0040_a000;  // H, high speed
    u_mem.mem[index(QhHead) + 2] = 32'h4000_0000;
    u_mem.mem[index(QhHead) + 4] = Terminate;
    u_mem.mem[index(QhHead) + 5] = Terminate;
    u_mem.mem[index(QhHead) + 6] = 32'h40;         // halted
    start_controller();
    write_reg(USB_EHCI_PORTSC_2_OFFSET, Pp);
    read_reg(USB_EHCI_PORTSC_2_OFFSET, data);
    check(data == '0, "PORTSC of a port that isn't there");

    // Each pair of speeds: transfers on both ports at the same time
    for (int unsigned i = 0; i < 6; i++) begin
      int unsigned count, naks_before;
      logic        busy, ok;
      unique case (i)
        0: plug(SpeedHigh, SpeedHigh);
        1: plug(SpeedFull, SpeedHigh);
        2: plug(SpeedHigh, SpeedFull);
        3: plug(SpeedFull, SpeedFull);
        4: plug(SpeedLow, SpeedFull);
        default: plug(SpeedHigh, SpeedLow);
      endcase
      busy = 1'b1;
      fork
        keep_busy(0, busy, count);
        begin
          repeat (4) begin
            loop_back(1, transfer_len(1), ok);
            check(ok, "a transfer on port 2");
          end
          busy = 1'b0;
        end
      join
      $display("speeds %0d and %0d: %0d transfers beside 4", speed[0], speed[1], count);
      if (speed[0] == SpeedHigh && speed[1] != SpeedHigh) check(count > 8, "the faster port");

      // A device that has nothing to send
      naks_before = in_naks[1];
      dev_nak[1]  = 1'b1;
      busy        = 1'b1;
      fork
        loop_back(1, transfer_len(1), ok);
        begin
          keep_busy(0, busy, count);
        end
        begin
          repeat (150_000) @(negedge clk);
          dev_nak[1] = 1'b0;
          busy       = 1'b0;
        end
      join
      check(ok && in_naks[1] > naks_before + 3 && count != 0,
            $sformatf("NAKs on one port: %0d, and %0d transfers", in_naks[1] - naks_before, count));
    end

    for (int unsigned i = 0; i < 12; i++) begin
      int unsigned p;
      event_e      what;
      what = event_e'(i % 6);
      // Without the first port's PHY the controller stops: see below.
      p    = (what inside {EvPhyLost, EvPhyReset} || i < 6) ? 1 : 0;
      plug(($urandom_range(1) == 0) ? SpeedHigh : SpeedFull,
           ($urandom_range(1) == 0) ? SpeedHigh : SpeedFull);
      test_event(p, what);
      if (what == EvOvercurrent) write_reg(portsc(p), Pp | Csc | Pedc | Occ);
    end

    // The only transfer is an IN that gets NAKs for 2 ms.
    for (int unsigned p = 0; p < 2; p++) begin
      logic        ok;
      if (p == 0) plug(SpeedHigh, SpeedFull);
      else plug(SpeedFull, SpeedHigh);
      dev_nak[p] = 1'b1;
      fork
        loop_back(p, 1024, ok);
        begin
          repeat (100_000) @(negedge clk);
          dev_nak[p] = 1'b0;
        end
      join
      check(ok, "a transfer after many NAKs");
    end

    // HCRESET in the middle of the transfers
    plug(SpeedFull, SpeedHigh);
    begin
      logic [1:0] ok;
      logic       unused_ok;
      fork
        loop_back(0, 8000, ok[0]);
        loop_back(1, 4096, ok[1]);
      join_none
      repeat (5000) @(negedge clk);
      write_reg(USB_EHCI_USBCMD_OFFSET, 32'h2);
      for (int unsigned p = 0; p < 2; p++) begin
        wait_port(p, 32'h0000_11ff, '0, "HCRESET");
        for (int unsigned i = 0; i < 16; i++) begin
          u_mem.mem[index(Qtds) + 8 * (16 * p + i) + 2][7] = 1'b0;
        end
      end
      read_reg(USB_EHCI_STATUS_OFFSET, data);
      check(data == 32'h1, "STATUS after HCRESET");
      wait fork;
      unused_ok = ^ok;
    end
    start_controller();
    plug(SpeedHigh, SpeedFull);
    for (int unsigned p = 0; p < 2; p++) begin
      logic ok;
      loop_back(p, transfer_len(p), ok);
      check(ok, "a transfer after HCRESET");
    end

    // The first port's PHY has the clock of all.
    plug(SpeedFull, SpeedHigh);
    phy_power[0] = 1'b0;
    wait_port(0, Ccs, '0, "without the first PHY");
    wait_port(1, Ccs, '0, "without the first PHY");
    read_reg(USB_EHCI_STATUS_OFFSET, data);
    check(data[0] == 1'b0, "USB_ACTIVE without the first PHY");
    phy_power[0] = 1'b1;
    repeat (100) @(negedge clk);
    attach = '0;
    start_controller();
    plug(SpeedHigh, SpeedFull);
    for (int unsigned p = 0; p < 2; p++) begin
      logic ok;
      loop_back(p, transfer_len(p), ok);
      check(ok, "a transfer when the first PHY is back");
    end

    check(broken_rules[0] == 0 && broken_rules[1] == 0 && mem_errors == 0, "nothing broken");
    if (errors == 0) $display("PASS usb_ehci_second_port_tb");
    else $display("FAIL usb_ehci_second_port_tb: %0d errors", errors);
    $finish;
  end
endmodule
