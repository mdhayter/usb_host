// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Compares usb_ehci_xact with the module it was rewritten from, the imported usb_xact (run.sh).
// Both get the same random transactions, and answers from a device that sends good and bad packets,
// too short and too long ones, and at times none. Every output must be equal in every cycle outside
// reset. The reset of the original leaves most registers as they are, where ours clears all of
// them: at the end of each reset the test gives the original its power-up values.
// Prints PASS or FAIL.

module usb_ehci_xact_tb;
  import usb_ehci_pkg::*;

  localparam int unsigned NumCycles = 5_000_000;

  // States of the original
  localparam logic [2:0] RefWaitSlot = 3'd1;
  localparam logic [2:0] RefWaitRx = 3'd4;

  logic        clk;
  // verilator lint_off SYNCASYNCNET
  logic        rst_n = 1'b0;  // asynchronous in ours, synchronous in the reference
  // verilator lint_on SYNCASYNCNET
  logic        start = 1'b0;
  xact_kind_e  kind = XactSetup;
  logic [6:0]  addr = '0;
  logic [3:0]  endp = '0;
  logic        data1 = 1'b0;
  logic [9:0]  len = '0;
  xact_split_t split = '0;
  logic        sof_en = 1'b1;
  logic [15:0] uf_timer = '0;
  logic        tx_ack = 1'b0;
  logic        tx_done = 1'b0;
  logic        tx_abort = 1'b0;
  logic        rx_active = 1'b0;
  logic        rx_valid = 1'b0;
  logic [7:0]  rx_data = '0;
  logic        rx_end = 1'b0;
  logic        rx_err = 1'b0;
  logic [7:0]  buf_tx_rdata = '0;

  typedef struct packed {
    logic        tx_valid;
    logic [7:0]  tx_data;
    logic        tx_last;
    logic [8:0]  buf_tx_raddr;
    logic        buf_rx_we;
    logic [8:0]  buf_rx_waddr;
    logic [7:0]  buf_rx_wdata;
    logic        busy;
    logic        done;
    logic [7:0]  pid;
    logic [9:0]  rx_len;
    xact_flags_t flags;
    logic [15:0] count;
  } outputs_t;

  outputs_t ours, reference;

  initial begin
    clk = 1'b0;
    forever #5 clk = !clk;
  end

  usb_ehci_xact u_dut (
    .clk_i         (clk),
    .rst_ni        (rst_n),
    .start_i       (start),
    .kind_i        (kind),
    .addr_i        (addr),
    .endp_i        (endp),
    .data1_i       (data1),
    .len_i         (len),
    .split_i       (split),
    .sof_en_i      (sof_en),
    .uf_timer_i    (uf_timer),
    .tx_valid_o    (ours.tx_valid),
    .tx_data_o     (ours.tx_data),
    .tx_last_o     (ours.tx_last),
    .tx_ack_i      (tx_ack),
    .tx_done_i     (tx_done),
    .tx_abort_i    (tx_abort),
    .rx_active_i   (rx_active),
    .rx_valid_i    (rx_valid),
    .rx_data_i     (rx_data),
    .rx_end_i      (rx_end),
    .rx_err_i      (rx_err),
    .buf_tx_raddr_o(ours.buf_tx_raddr),
    .buf_tx_rdata_i(buf_tx_rdata),
    .buf_rx_we_o   (ours.buf_rx_we),
    .buf_rx_waddr_o(ours.buf_rx_waddr),
    .buf_rx_wdata_o(ours.buf_rx_wdata),
    .busy_o        (ours.busy),
    .done_o        (ours.done),
    .pid_o         (ours.pid),
    .rx_len_o      (ours.rx_len),
    .flags_o       (ours.flags),
    .count_o       (ours.count)
  );

  usb_xact u_reference (
    .clk         (clk),
    .rst         (!rst_n),
    .start       (start),
    .kind        (kind),
    .addr        (addr),
    .endp        (endp),
    .data1       (data1),
    .len         (len),
    .split       (split),
    .sof_en      (sof_en),
    .uf_timer    (uf_timer),
    .tx_valid    (reference.tx_valid),
    .tx_data     (reference.tx_data),
    .tx_last     (reference.tx_last),
    .tx_ack      (tx_ack),
    .tx_done     (tx_done),
    .tx_abort    (tx_abort),
    .rx_active   (rx_active),
    .rx_valid    (rx_valid),
    .rx_data     (rx_data),
    .rx_end      (rx_end),
    .rx_err      (rx_err),
    .buf_tx_raddr(reference.buf_tx_raddr),
    .buf_tx_rbyte(buf_tx_rdata),
    .buf_rx_we   (reference.buf_rx_we),
    .buf_rx_waddr(reference.buf_rx_waddr),
    .buf_rx_wbyte(reference.buf_rx_wdata),
    .busy        (reference.busy),
    .done        (reference.done),
    .pid         (reference.pid),
    .rx_len      (reference.rx_len),
    .flags       (reference.flags),
    .count       (reference.count)
  );

  // The registers that the original's reset leaves as they are and that can be seen before the next
  // transaction sets them, at their power-up values.
  task automatic power_up_reference();
    u_reference.didx         <= '0;
    u_reference.pid          <= '0;
    u_reference.rx_len       <= '0;
    u_reference.flags        <= '0;
    u_reference.count        <= '0;
    u_reference.buf_rx_waddr <= '0;
    u_reference.buf_rx_wbyte <= '0;
  endtask

  // True once in n calls on average.
  function automatic logic one_in(int unsigned n);
    return $urandom_range(n - 1) == 0;
  endfunction

  // A length: often one at a limit
  function automatic int unsigned random_len();
    case ($urandom_range(7))
      0:       return 0;
      1:       return 512;
      2:       return $urandom_range(520, 505);
      3:       return $urandom_range(1023);
      default: return $urandom_range(70);
    endcase
  endfunction

  // The device's answer, byte by byte
  logic [7:0] answer[$];

  function automatic void make_answer(logic want_data);
    logic [15:0] crc;
    int unsigned bytes;
    answer.delete();
    // The other kind of answer than expected, once in a while
    if (want_data ^ one_in(8)) begin
      case ($urandom_range(3))
        0:       answer.push_back(pid_byte(PidData0));
        1:       answer.push_back(pid_byte(PidData1));
        2:       answer.push_back(pid_byte(PidData2));
        default: answer.push_back(pid_byte(PidMData));
      endcase
      crc   = '1;
      bytes = random_len();
      for (int unsigned i = 0; i < bytes; i++) begin
        answer.push_back(8'($urandom));
        crc = crc16_byte(crc, answer[$]);
      end
      answer.push_back(~crc[7:0]);
      answer.push_back(~crc[15:8]);
      if (one_in(6)) answer[$urandom_range(answer.size() - 1)] ^= 8'(1 << $urandom_range(7));
      if (one_in(10)) void'(answer.pop_back());
      if (one_in(20)) answer = answer[0:$urandom_range(2)];
    end else begin
      answer.push_back(pid_byte(pid_e'($urandom)));
      if (one_in(10)) answer[0] ^= 8'(1 << $urandom_range(7));
      if (one_in(10)) answer.push_back(8'($urandom));
    end
    if (one_in(50)) answer.delete();  // a packet of no bytes
  endfunction

  initial begin
    int unsigned errors, compared, resets;
    int unsigned kinds[4], starts_split, completes_split, no_handshakes, flags[6], acks, full_ins;
    int unsigned glitch;    // one in this many cycles has an input out of order
    int unsigned abort_in;  // mean cycles between aborts
    int unsigned rx_gap;    // mean cycles between received bytes
    int unsigned rx_delay;
    logic was_rst_n, answering, silent;

    glitch   = 1000;
    abort_in = 1000;
    rx_gap   = 1;
    for (int unsigned cycle = 0; cycle < NumCycles; cycle++) begin
      @(negedge clk);
      // Every 10,000 cycles another kind of traffic
      if (cycle % 10_000 == 0) begin
        glitch   = one_in(4) ? 20 : 1 << $urandom_range(20, 10);
        abort_in = 1 << $urandom_range(14, 6);
        rx_gap   = $urandom_range(3, 1);
      end
      was_rst_n = rst_n;
      rst_n = (cycle >= 4) && !(rst_n ? one_in(20_000) : one_in(2));
      if (rst_n && !was_rst_n) power_up_reference();

      // Transactions. The inputs change all the time, so a value taken late is seen.
      start = one_in(4);
      kind  = xact_kind_e'($urandom);
      addr  = 7'($urandom);
      endp  = 4'($urandom);
      data1 = one_in(2);
      len   = 10'(random_len());
      split = 23'($urandom);

      // Microframe timer, with jumps to the guards so as not to wait long for them
      if (one_in(2000)) sof_en = !sof_en;
      uf_timer = uf_timer + 16'd1;
      if (u_reference.st == RefWaitSlot && one_in(4)) begin
        case ($urandom_range(3))
          0:       uf_timer = 16'($urandom_range(66, 60));
          1:       uf_timer = 16'($urandom_range(6002, 5996));
          default: uf_timer = 16'($urandom_range(7499));
        endcase
      end

      // Link
      tx_ack       = (reference.tx_valid && !one_in(4)) || one_in(glitch);
      tx_done      = (u_reference.sent_last && one_in(4)) || one_in(glitch);
      tx_abort     = one_in(abort_in);
      buf_tx_rdata = 8'($urandom);

      // Device
      rx_active = one_in(glitch);
      rx_valid  = one_in(glitch);
      rx_end    = one_in(glitch);
      rx_err    = one_in(30);
      rx_data   = 8'($urandom);
      if (u_reference.st != RefWaitRx) begin
        answering = 1'b0;
      end else if (!answering) begin
        answering = 1'b1;
        silent    = one_in(12);
        rx_delay  = one_in(12) ? $urandom_range(402, 394) : $urandom_range(20);
        make_answer(u_reference.k == XactIn);
      end else if (rx_delay != 0) begin
        rx_delay--;
      end else if (!silent) begin
        if (answer.size() != 0) begin
          rx_active = 1'b1;
          if (one_in(rx_gap)) begin
            rx_valid = 1'b1;
            rx_data  = answer.pop_front();
          end
        end else begin
          rx_end = 1'b1;
        end
      end

      // Let the outputs follow the inputs, and compare before the rising edge.
      #4;
      if (!rst_n) begin
        resets++;
      end else begin
        compared++;
        if (ours != reference) begin
          errors++;
          if (errors <= 10) begin
            $display("ERROR: cycle %0d: outputs %p", cycle, ours);
            $display("  expected %p", reference);
          end
        end
        if (reference.done) begin
          kinds[u_reference.k]++;
          if (u_reference.sp[1:0] == 2'b01) starts_split++;
          if (u_reference.sp[1:0] == 2'b11) completes_split++;
          if (u_reference.sp[0] && u_reference.sp[22]) no_handshakes++;
          for (int unsigned i = 0; i < 6; i++) begin
            if (reference.flags[i]) flags[i]++;
          end
          if (u_reference.k == XactIn && reference.flags == '0 && reference.rx_len == 10'd512) begin
            full_ins++;
          end
        end
        if (reference.tx_valid && reference.tx_last && tx_ack && u_reference.st == 3'd5) acks++;
      end
    end

    $display("%0d cycles compared, %0d in reset", compared, resets);
    $display("%0d SETUP, %0d OUT, %0d IN, %0d PING", kinds[0], kinds[1], kinds[2], kinds[3]);
    $display("%0d start-splits, %0d complete-splits, %0d without handshake", starts_split,
             completes_split, no_handshakes);
    $display("%0d timeouts, %0d aborts, %0d CRC, %0d receive, %0d overflow and %0d PID errors",
             flags[0], flags[1], flags[2], flags[3], flags[4], flags[5]);
    $display("%0d ACKs sent, %0d good IN of 512 bytes", acks, full_ins);
    // The comparison is worth something only if all of this happened, many times.
    if (resets < 100 || starts_split < 100 || completes_split < 100 || no_handshakes < 100 ||
        acks < 100 || full_ins < 50) begin
      $display("ERROR: the inputs did not exercise the module");
      errors++;
    end
    for (int unsigned i = 0; i < 4; i++) begin
      if (kinds[i] < 100) begin
        $display("ERROR: only %0d transactions of kind %0d", kinds[i], i);
        errors++;
      end
    end
    for (int unsigned i = 0; i < 6; i++) begin
      if (flags[i] < 100) begin
        $display("ERROR: only %0d transactions with flag %0d", flags[i], i);
        errors++;
      end
    end
    if (errors == 0) $display("PASS usb_ehci_xact_tb");
    else $display("FAIL usb_ehci_xact_tb: %0d errors", errors);
    $finish;
  end

endmodule
