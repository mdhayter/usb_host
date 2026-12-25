// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Test of usb_ehci_fanout (run.sh) with a model of the engine and one of each link. The links are
// ready for a packet at different times, take its bytes with a skew, and abort some packets, and
// ports come and go. The test checks that every link gets the packets whole and starts them
// together with the others, when the engine is told of the end, and what is received.
// Prints PASS or FAIL.

module usb_ehci_fanout_tb;
  localparam int unsigned NumPorts = 3;
  localparam int unsigned Depth = 16;
  localparam int unsigned NumPackets = 20_000;

  logic clk;
  logic rst_n = 1'b0;
  initial begin
    clk = 1'b0;
    forever #5 clk = !clk;
  end

  logic                     tx_valid = 1'b0;
  logic                     tx_last = 1'b0;
  logic [7:0]               tx_data = '0;
  logic                     tx_ack, tx_done, tx_abort;
  logic                     rx_active, rx_valid, rx_end, rx_err, rx_busy;
  logic [7:0]               rx_data;
  logic [NumPorts-1:0]      live = '0;
  logic [NumPorts-1:0]      port_valid, port_last, ready, ack, done, abort;
  logic [NumPorts-1:0][7:0] port_data;
  logic                     hold;
  logic [NumPorts-1:0]      prx_active = '0;
  logic [NumPorts-1:0]      prx_valid = '0;
  logic [NumPorts-1:0]      prx_end = '0;
  logic [NumPorts-1:0]      prx_err = '0;
  logic [NumPorts-1:0]      prx_busy = '0;
  logic [NumPorts-1:0][7:0] prx_data = '0;

  usb_ehci_fanout #(
    .NumPorts(NumPorts),
    .Depth   (Depth)
  ) u_dut (
    .clk_i           (clk),
    .rst_ni          (rst_n),
    .tx_valid_i      (tx_valid),
    .tx_data_i       (tx_data),
    .tx_last_i       (tx_last),
    .tx_ack_o        (tx_ack),
    .tx_done_o       (tx_done),
    .tx_abort_o      (tx_abort),
    .rx_active_o     (rx_active),
    .rx_valid_o      (rx_valid),
    .rx_data_o       (rx_data),
    .rx_end_o        (rx_end),
    .rx_err_o        (rx_err),
    .rx_busy_o       (rx_busy),
    .live_i          (live),
    .port_valid_o    (port_valid),
    .port_data_o     (port_data),
    .port_last_o     (port_last),
    .port_ready_i    (ready),
    .port_hold_o     (hold),
    .port_ack_i      (ack),
    .port_done_i     (done),
    .port_abort_i    (abort),
    .port_rx_active_i(prx_active),
    .port_rx_valid_i (prx_valid),
    .port_rx_data_i  (prx_data),
    .port_rx_end_i   (prx_end),
    .port_rx_err_i   (prx_err),
    .port_rx_busy_i  (prx_busy)
  );

  int unsigned errors = 0;
  task automatic check(logic ok, string what);
    if (!ok) begin
      errors++;
      if (errors < 30) $display("ERROR at %0t: %s", $time, what);
    end
  endtask

  // Packets that the engine has offered, by number, and what became of them at each port
  typedef logic [7:0] bytes_t [$];
  bytes_t      packets [$];
  logic        aborts = 1'b0;       // links abort some packets
  logic        comes_and_goes = 1'b0;
  logic [NumPorts-1:0] stuck = '0;  // this link never becomes ready
  int unsigned sent [NumPorts] = '{default: 0};
  int unsigned aborted [NumPorts] = '{default: 0};
  // The end of packet n at each port: 0 not yet, 1 done, 2 aborted, 3 without this port
  int unsigned result [NumPorts] = '{default: 3};
  int unsigned current = 0;         // the engine's packet

  // A link: ready some cycles after the last packet, then the bytes with a skew, without a pause of
  // its own, as a PHY may only pause for all ports alike
  typedef enum logic [1:0] {LkGap, LkReady, LkSend, LkEnd} link_state_e;
  logic pause = 1'b0;
  initial begin
    forever begin
      @(negedge clk);
      pause = ($urandom_range(6) == 0);
    end
  end

  for (genvar p = 0; p < NumPorts; p++) begin : gen_links
    link_state_e state = LkGap;
    int unsigned cnt = 0;
    int unsigned skew = 0;
    int          abort_at = -1;
    int unsigned abort_wait = 0;
    bytes_t      got;
    int          got_cnt = 0;    // its size, but as a register
    int unsigned number = 0;     // of the packet that it sends
    logic        fresh = 1'b0;   // it has sent nothing since the port came
    logic        ack_now, end_now, abort_now;

    assign ready[p]  = (state == LkReady) && port_valid[p] && !abort_now && !stuck[p];
    assign ack_now   = (state == LkSend) && port_valid[p] && (skew == 0) && !pause;
    assign end_now   = (state == LkEnd) && (cnt == 0);
    assign abort_now = ((state == LkSend) && (!port_valid[p] || got_cnt == abort_at)) ||
                       ((state == LkReady) && port_valid[p] && abort_at == -2 && abort_wait == 0) ||
                       ((state == LkEnd) && abort_at == -3 && cnt == 0);
    assign ack[p]    = ack_now && !abort_now;
    assign done[p]   = end_now && !abort_now;
    assign abort[p]  = abort_now;

    initial begin
      forever begin
        @(posedge clk);
        if (!live[p]) begin
          state <= LkGap;
          cnt   <= $urandom_range(20);
          fresh <= 1'b1;
          got   = {};
          result[p] = 3;
        end else begin
          if (cnt != 0) cnt <= cnt - 1;
          if (skew != 0) skew <= skew - 1;
          if (abort_wait != 0 && port_valid[p]) abort_wait <= abort_wait - 1;
          unique case (state)
            LkGap: begin
              if (cnt == 0 && !stuck[p]) begin
                state    <= LkReady;
                got      = {};
                got_cnt  <= 0;
                abort_at <= !aborts ? -1 : ($urandom_range(5) != 0) ? -1 : $urandom_range(42) - 3;
                abort_wait <= $urandom_range(20);
              end
            end
            LkReady: begin
              if (ready[p] && !hold) begin
                state <= LkSend;
                skew  <= $urandom_range(8);
              end
            end
            LkSend: begin
              if (!abort_now && ack_now) begin
                got.push_back(port_data[p]);
                got_cnt <= got_cnt + 1;
                if (port_last[p]) begin
                  state <= LkEnd;
                  cnt   <= $urandom_range(12);
                end
              end
            end
            default: ;
          endcase
          if (stuck[p]) begin
            fresh <= 1'b1;
          end else if (port_valid[p] && fresh) begin
            // The first packet since the port came is the one that is offered now.
            number = packets.size() - 1;
            fresh  <= 1'b0;
          end
          if (done[p] || abort[p]) begin
            state <= LkGap;
            cnt   <= $urandom_range(20, 1);
            check(number < packets.size(), "a packet that was not offered");
            if (done[p]) begin
              sent[p]++;
              check(got == packets[number], $sformatf("port %0d: the bytes of a packet", p));
            end else begin
              aborted[p]++;
              // Not one that ran dry
              check(aborts, $sformatf("port %0d: an abort after %0d bytes", p, got.size()));
              for (int unsigned i = 0; i < got.size(); i++) begin
                check(got[i] == packets[number][i], "a byte of an aborted packet");
              end
            end
            if (number == current) result[p] = done[p] ? 1 : 2;
            number++;
          end
        end
      end
    end
  end

  // All start together.
  initial begin
    forever begin
      @(negedge clk);
      for (int p = 0; p < NumPorts; p++) begin
        for (int q = 0; q < NumPorts; q++) begin
          check(!(live[p] && live[q] && ready[p] && !ready[q]) || hold || aborts ||
                comes_and_goes || stuck[q],
                "a link that doesn't wait for the others");
        end
      end
    end
  end

  int unsigned dones = 0;
  int unsigned all_aborted = 0;
  int unsigned none = 0;

  // The engine: the bytes, one in each cycle if there is room, then the end
  task automatic send(int unsigned len);
    bytes_t bytes;
    logic   any_done, any_open;
    logic   ended, stopped;
    int unsigned waited;
    bytes = {};
    repeat (len) bytes.push_back(8'($urandom));
    for (int p = 0; p < NumPorts; p++) result[p] = live[p] ? 0 : 3;
    packets.push_back(bytes);
    current = packets.size() - 1;
    ended   = 1'b0;
    stopped = 1'b0;
    waited  = 0;
    for (int unsigned i = 0; !ended;) begin
      tx_valid = (i < len);
      tx_data  = (i < len) ? bytes[i] : 8'h00;
      tx_last  = (i == len - 1);
      #1;
      any_done = 1'b0;
      any_open = 1'b0;
      check(!(tx_done && tx_abort), "both ends");
      if (tx_done || tx_abort) begin
        ended   = 1'b1;
        stopped = tx_abort;
        if (tx_done) check(i == len, "an end before the last byte");
      end
      if (tx_ack) i++;
      @(posedge clk);
      #1;
      for (int p = 0; p < NumPorts; p++) begin
        any_done = any_done || (result[p] == 1);
        any_open = any_open || (result[p] == 0);
      end
      if (!comes_and_goes) begin
        check(ended == (any_done || !any_open), "the cycle of the end");
        if (ended) check(stopped == !any_done, "done or aborted");
      end
      waited++;
      if (waited == 2000) begin
        check(1'b0, "a packet that doesn't end");
        ended = 1'b1;
      end
      @(negedge clk);
    end
    tx_valid = 1'b0;
    if (stopped) all_aborted++;
    else dones++;
    if (live == '0) none++;
  endtask

  // Receiving: one port has a packet, and the others may have noise after it began.
  bytes_t rx_got;
  int unsigned rx_ends = 0;
  int unsigned rx_errs = 0;
  initial begin
    forever begin
      @(negedge clk);
      if (rx_valid) begin
        check(rx_active, "a byte without a packet");
        rx_got.push_back(rx_data);
      end
      if (rx_end) begin
        rx_ends++;
        rx_errs += 32'(rx_err);
      end
    end
  end

  task automatic receive(int unsigned p, int unsigned len, logic err);
    bytes_t      want;
    int unsigned q, before_ends, before_errs;
    logic        noise;
    q           = (p + $urandom_range(NumPorts - 1, 1)) % NumPorts;
    noise       = live[p] && 1'($urandom);
    before_ends = rx_ends;
    before_errs = rx_errs;
    want        = {};
    rx_got      = {};
    @(posedge clk);
    #1;
    prx_active[p] = 1'b1;
    prx_busy[p]   = 1'b1;
    #1;
    check(rx_busy == live[p] && rx_active == live[p], "a packet begins");
    @(posedge clk);
    #1;
    for (int unsigned i = 0; i < len; i++) begin
      prx_active[q] = noise && (i > 0) && (i < len - 1);
      prx_valid[q]  = prx_active[q];
      prx_data[q]   = 8'($urandom);
      prx_end[q]    = noise && (i == len - 1) && (i > 1);
      prx_valid[p]  = 1'b1;
      prx_data[p]   = 8'($urandom);
      want.push_back(prx_data[p]);
      @(posedge clk);
      #1;
      prx_valid[p] = 1'b0;
      repeat ($urandom_range(2)) begin
        @(posedge clk);
        #1;
        prx_valid[q] = 1'b0;
        prx_end[q]   = 1'b0;
      end
    end
    prx_active = '0;
    prx_valid  = '0;
    prx_end    = '0;
    prx_busy   = '0;
    prx_end[p] = 1'b1;
    prx_err[p] = err;
    prx_err[q] = !err;
    // The next packet, on the other port, may begin at once.
    @(posedge clk);
    #1;
    prx_end = '0;
    prx_err = '0;
    if (live[p]) begin
      check(rx_got == want, $sformatf("received %0d of %0d bytes", rx_got.size(), want.size()));
      check(rx_ends == before_ends + 1 && rx_errs == before_errs + 32'(err), "the end of a packet");
    end else begin
      check(rx_got.size() == 0 && rx_ends == before_ends, "a packet of a port that isn't there");
    end
  endtask

  initial begin
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // Without a port
    send(3);
    check(all_aborted == 1, "a packet without a port");

    for (int unsigned round = 0; round < 7; round++) begin
      aborts         = (round >= 2);
      comes_and_goes = (round >= 5);
      live           = (round == 0) ? 3'b111 : 3'(round);
      @(negedge clk);
      for (int unsigned i = 0; i < NumPackets / 7; i++) begin
        send(($urandom_range(3) == 0) ? $urandom_range(300, 1) : $urandom_range(40, 1));
        // An answer, or the next packet at once
        if ($urandom_range(2) == 0) repeat ($urandom_range(60)) @(negedge clk);
        if (!comes_and_goes && $urandom_range(3) == 0) begin
          // The ports have ended the packets.
          repeat (400) @(negedge clk);
          for (int p = 0; p < NumPorts; p++) begin
            check(!live[p] || (result[p] != 0 && !port_valid[p]), "a packet that is left");
          end
        end
      end
    end
    comes_and_goes = 1'b0;
    repeat (1000) @(negedge clk);

    live   = 3'b111;
    aborts = 1'b0;
    repeat (50) @(negedge clk);
    for (int unsigned i = 0; i < 2000; i++) begin
      if (i % 100 == 0) live = 3'(($urandom_range(3) == 0) ? 7 : $urandom_range(7, 1));
      receive($urandom_range(NumPorts - 1), $urandom_range(20, 1), 1'($urandom));
    end
    // A port on which something is received without an end: the others send and receive without it.
    live = 3'b111;
    for (int unsigned i = 0; i < 60; i++) begin
      int unsigned p, dones_before, waited;
      p = i % NumPorts;
      repeat (600) @(negedge clk);
      stuck[p] = 1'b1;
      repeat (3) begin
        prx_active[p] = 1'b1;
        prx_busy[p]   = 1'b1;
        dones_before  = dones;
        waited        = 32'($time);
        send($urandom_range(40, 1));
        waited = (32'($time) - waited) / 10;
        check(dones == dones_before + 1 && waited < 450,
              $sformatf("a packet beside a port that isn't ready: %0d cycles", waited));
        @(negedge clk);
        check(!rx_active && !rx_busy, "a port that is left out");
      end
      prx_active[p] = 1'b0;
      prx_busy[p]   = 1'b0;
      stuck[p]      = 1'b0;
      repeat (3) @(negedge clk);
      send($urandom_range(40, 1));
      repeat (100) @(negedge clk);
      check(result[p] == 1, "a port that is ready again");
      receive(p, 10, 1'b0);
    end
    for (int p = 0; p < NumPorts; p++) begin
      check(sent[p] > 3000 && aborted[p] > 300, "enough packets of each kind");
    end
    check(dones > 5000 && all_aborted > 50 && none > 0, "enough ends of each kind");

    if (errors == 0) begin
      $display("PASS usb_ehci_fanout_tb");
    end else begin
      $display("FAIL usb_ehci_fanout_tb: %0d errors", errors);
    end
    $finish;
  end

  initial begin
    forever begin
      @(negedge clk);
      if (comes_and_goes && $urandom_range(200) == 0) live = 3'($urandom);
    end
  end

  initial begin
    repeat (30_000_000) @(posedge clk);
    $display("ERROR: the test does not end");
    $display("FAIL usb_ehci_fanout_tb");
    $finish;
  end
endmodule
