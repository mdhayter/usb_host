// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Model for the unit tests: a UTMI+ level 3 PHY in a host's port (8 bits, 60 MHz) and the device
// behind it, at high, full or low speed.
//
// Modelled, with the times of USB 2.0:
// - The line: the device's pull-up while it has VBUS and is not at high speed, SE0 with the host's
//   high-speed terminations, and J and K changing with every bit of a full- or low-speed packet.
// - A bus reset, the device's chirp, and its change to high speed after three pairs of K and J. A
//   high-speed device that sees nothing for 3 ms goes back to full speed, for a reset or suspend.
// - Packets in both directions, a byte per cycle at high speed and per 8 bit times otherwise. The
//   low-speed packets of XcvrSelect 3 have the time of their preamble in front.
// - The keep-alive: with the low-speed transceiver an SOF is sent as an EOP only (as the USB3300).
// - HostDisconnect at high speed, in the EOP of an SOF.
// - Suspend after 3 ms without a packet, the host's resume and its end, and the device's own.
// Not modelled: bits and their stuffing, except as tx_ready going low at random, OpMode 1 and 3,
// and the serial mode.
//
// The test reads host_data, the bytes of the host's last packet, and writes dev_data, those of the
// device's next one, and wake, for the K of a remote wake, by hierarchical reference. It decides
// what the device answers. It must check errors_o: the model reports what the host does against
// the rules, and doesn't fail the test.

module usb_ehci_utmi_device
  import usb_ehci_pkg::*;
#(
  parameter int unsigned ChirpKCycles  = 72_000,   // the device's chirp: 1.2 ms
  parameter int unsigned QuietCycles   = 180_000,  // from high to full speed: 3 ms
  parameter int unsigned VbusCycles    = 100       // from drv_vbus to vbus_valid
) (
  input  logic        clk_i,
  input  logic        rst_ni,

  input  utmi_req_t   utmi_req_i,
  output utmi_rsp_t   utmi_rsp_o,

  input  logic        attach_i,
  input  usb_speed_e  speed_i,      // the highest speed of the device
  input  logic        stall_i,      // hold tx_ready low at random

  // The host's packets: a pulse when one has ended, the length then kept until the next one
  output logic        host_busy_o,  // one is on the line, with its EOP
  output logic        host_pkt_o,
  output int unsigned host_len_o,
  output int unsigned host_gap_o,   // cycles that the line was idle before it
  // The device's packets: a pulse sends dev_len_i bytes, with a receive error if dev_err_i
  input  logic        dev_send_i,
  input  int unsigned dev_len_i,
  input  logic        dev_err_i,
  output logic        dev_busy_o,

  output logic        high_speed_o,  // the device is at high speed
  output int unsigned resets_o,
  output int unsigned keep_alives_o,
  output int unsigned errors_o       // what the host did against the rules
);

  localparam int unsigned MaxPacket = 1100;
  localparam int unsigned FilterCycles = 150;        // 2.5 us
  localparam int unsigned RevertCycles = 6_000;      // 100 us
  localparam int unsigned KjWaitCycles = 150_000;    // 2.5 ms
  localparam int unsigned HighGapCycles = 11;        // 88 bit times

  typedef enum logic [2:0] {TxIdle, TxSync, TxTake, TxShift, TxSe0, TxJ, TxRaw} tx_state_e;
  typedef enum logic [2:0] {DvIdle, DvSync, DvData, DvSe0, DvTail} dv_state_e;
  typedef enum logic [2:0] {DsFull, DsChirp, DsWaitKj, DsHigh, DsRevert, DsInReset} ds_state_e;

  logic [7:0] host_data [MaxPacket];
  logic [7:0] dev_data [MaxPacket];

  tx_state_e   tx_state;
  dv_state_e   dv_state;
  ds_state_e   ds_state;
  int unsigned tx_cnt, dv_cnt, ds_cnt, vbus_cnt;
  int unsigned tx_len, dv_pos, dv_len;
  int unsigned idle_cnt;    // cycles that the line has been idle
  int unsigned last_bit;    // bit_cycles of the last packet
  int unsigned bit_cnt;     // cycles in this bit of a full- or low-speed packet
  logic        bit_j;       // and its level
  logic        keep_alive, dv_err, after_dev, stall, disconnect;
  // The host's chirps, for the test
  int unsigned kj_pairs, kj_seg, kj_min, kj_max, kj_delay, kj_tail;
  logic        kj_level;    // J
  // Suspend and resume
  logic        wake = 1'b0;
  logic        suspended, was_high, resume_high;
  int unsigned resumes, k_cnt, se0_cnt;
  int unsigned quiet_cnt;      // since a packet, or the reset
  int unsigned resume_cycles;  // of the last resume

  utmi_req_t  req;
  logic       hs_xcvr, low_bits, raw, hs_line, present;
  logic       tx_on, dv_on;
  int unsigned bit_cycles;
  assign req        = utmi_req_i;
  assign hs_xcvr    = (req.xcvr_select == XcvrHigh);
  assign low_bits   = (req.xcvr_select == XcvrLow) || (req.xcvr_select == XcvrLowOnFull);
  assign raw        = (req.op_mode == OpModeRaw);
  assign hs_line    = hs_xcvr && !req.term_select;
  assign present    = attach_i && utmi_rsp_o.vbus_valid;
  assign bit_cycles = low_bits ? 40 : 5;
  assign tx_on      = (tx_state != TxIdle);
  assign dv_on      = (dv_state != DvIdle);

  logic unused_resume, unused_req;
  assign unused_resume = ^{resumes, resume_cycles};
  assign unused_req = ^{req.dp_pulldown, req.dm_pulldown, req.suspend_n, req.phy_reset,
                        req.serial_en, req.serial_tx_oe, req.serial_tx_d, req.serial_tx_se0};

  // Line state
  logic [1:0] line, active_line, pull_up;
  always_comb begin
    // A low-speed bus has J and K the other way round.
    active_line = (bit_j != (req.xcvr_select == XcvrLow)) ? LineStateJ : LineStateK;
    pull_up     = (speed_i == SpeedLow) ? LineStateK : LineStateJ;
    line        = LineStateSe0;
    if (hs_line) begin
      if (tx_state == TxRaw) begin
        line = req.tx_data[0] ? LineStateJ : LineStateK;
      end else if (ds_state == DsChirp) begin
        line = LineStateK;
      end else if (tx_on || dv_on) begin
        line = LineStateJ;
      end
    end else if (tx_state == TxRaw) begin
      line = (req.tx_data[0] != (req.xcvr_select == XcvrLow)) ? LineStateJ : LineStateK;
    end else if (tx_state inside {TxSync, TxTake, TxShift} ||
                 dv_state inside {DvSync, DvData}) begin
      line = keep_alive ? LineStateSe0 : active_line;
    end else if (tx_state == TxSe0 || dv_state == DvSe0) begin
      line = LineStateSe0;
    end else if (present && ds_state != DsHigh) begin
      line = wake ? ~pull_up : pull_up;
    end
  end

  always_comb begin
    utmi_rsp_o                 = '0;
    utmi_rsp_o.tx_ready        = (tx_state == TxTake || tx_state == TxRaw) && !stall;
    // From the end of the SYNC, before the first byte
    utmi_rsp_o.rx_active       = dv_state inside {DvData, DvSe0, DvTail} ||
                                 (dv_state == DvSync && dv_cnt == 0);
    utmi_rsp_o.rx_valid        = (dv_state == DvData) && (dv_cnt == 0) && !stall;
    utmi_rsp_o.rx_data         = dev_data[dv_pos];
    utmi_rsp_o.rx_error        = utmi_rsp_o.rx_active && dv_err && (dv_pos == dv_len);
    utmi_rsp_o.line_state      = line;
    utmi_rsp_o.host_disconnect = disconnect;
    utmi_rsp_o.vbus_valid      = (vbus_cnt == VbusCycles);
  end

  assign host_busy_o  = tx_on;
  assign dev_busy_o   = dv_on;
  assign high_speed_o = (ds_state == DsHigh);

  // The speed that the host sends at is that of the device.
  function automatic logic speed_ok();
    unique case (req.xcvr_select)
      XcvrHigh: return ds_state == DsHigh && !req.term_select;
      XcvrLow:  return speed_i == SpeedLow && req.term_select;
      default:  return speed_i != SpeedLow && ds_state == DsFull && req.term_select;
    endcase
  endfunction

  task automatic report_error(string what);
    $display("%m: broken rule: %s", what);
    errors_o <= errors_o + 1;
  endtask

  // Packets of the host
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      tx_state      <= TxIdle;
      tx_cnt        <= 0;
      tx_len        <= 0;
      idle_cnt      <= 0;
      last_bit      <= 0;
      keep_alive    <= 1'b0;
      after_dev     <= 1'b0;
      disconnect    <= 1'b0;
      stall         <= 1'b0;
      host_pkt_o    <= 1'b0;
      host_len_o    <= 0;
      host_gap_o    <= 0;
      keep_alives_o <= 0;
      errors_o      <= 0;
      suspended     <= 1'b0;
      was_high      <= 1'b0;
      resume_high   <= 1'b0;
      resumes       <= 0;
      k_cnt         <= 0;
      se0_cnt       <= 0;
      resume_cycles <= 0;
      quiet_cnt     <= 0;
    end else begin
      host_pkt_o <= 1'b0;
      stall      <= stall_i && ($urandom_range(7) == 0);
      if (!hs_xcvr || attach_i) begin
        disconnect <= 1'b0;
      end
      // A full- or low-speed bus is idle from the J after the SE0.
      if ((tx_on && tx_state != TxJ) || (dv_on && (hs_xcvr || dv_state != DvTail)) ||
          (dv_state == DvTail && dv_cnt < 2 * bit_cycles)) begin
        idle_cnt  <= 0;
        last_bit  <= bit_cycles;
        after_dev <= dv_on;
      end else begin
        idle_cnt <= idle_cnt + 1;
      end

      // A resume at high speed ends with the high-speed terminations, and at the other speeds with
      // a low-speed EOP.
      resume_high <= 1'b0;
      quiet_cnt   <= (tx_on || dv_on || hs_line) ? 0 : quiet_cnt + 1;
      if (!present || start_chirp) begin
        suspended <= 1'b0;
        was_high  <= 1'b0;
        k_cnt     <= 0;
        se0_cnt   <= 0;
      end else if (ds_state == DsHigh) begin
        was_high <= 1'b1;
      end else if (suspended && tx_state == TxRaw && !hs_line) begin
        k_cnt <= k_cnt + 1;
        if (line != ~pull_up) begin
          report_error("a resume that is not K");
        end
      end else if (k_cnt != 0) begin
        if (hs_line) begin
          se0_cnt <= se0_cnt + 1;
        end
        if (hs_line ? was_high : (se0_cnt != 0)) begin
          if (!was_high && !(se0_cnt inside {[75:90]})) begin
            report_error($sformatf("SE0 for %0d cycles after a resume", se0_cnt));
          end
          resume_high   <= was_high;
          resume_cycles <= k_cnt;
          resumes       <= resumes + 1;
          suspended     <= 1'b0;
          k_cnt         <= 0;
          se0_cnt       <= 0;
        end
      end else if (ds_state == DsFull && quiet_cnt >= QuietCycles) begin
        suspended <= 1'b1;
      end

      unique case (tx_state)
        TxIdle: begin
          tx_len     <= 0;
          keep_alive <= 1'b0;
          if (req.tx_valid) begin
            host_gap_o <= idle_cnt;
            if (dv_on) begin
              report_error("the host sends while the device does");
            end
            if (suspended && !raw) begin
              report_error("a packet for a suspended device");
            end
            if (raw) begin
              tx_state <= TxRaw;
            end else begin
              if (attach_i && !speed_ok()) begin
                report_error($sformatf("packet with XcvrSelect %0d, TermSelect %0d",
                                       req.xcvr_select, req.term_select));
              end
              if (idle_cnt < (!hs_xcvr ? 2 * last_bit : after_dev ? 1 : HighGapCycles)) begin
                report_error($sformatf("packet %0d cycles after the last", idle_cnt));
              end
              tx_state <= TxSync;
              tx_cnt   <= hs_xcvr ? 3 : 8 * bit_cycles - 1;
              if (req.xcvr_select == XcvrLowOnFull) begin
                tx_cnt <= 8 * bit_cycles - 1 + 100;
              end
              if (req.xcvr_select == XcvrLow && req.tx_data == pid_byte(PidSof)) begin
                keep_alive <= 1'b1;
                tx_cnt     <= 1;
              end
            end
          end
        end

        TxSync: begin
          tx_cnt <= tx_cnt - 1;
          if (tx_cnt == 0) begin
            tx_state <= TxTake;
          end
        end

        // tx_ready is high, unless stalled
        TxTake: begin
          if (!req.tx_valid) begin
            tx_state <= TxSe0;
            tx_cnt   <= !hs_xcvr ? 2 * bit_cycles - 1 : host_data[0] == pid_byte(PidSof) ? 4 : 0;
          end else if (!stall) begin
            if (tx_len < MaxPacket) begin
              host_data[tx_len] <= req.tx_data;
            end
            tx_len <= tx_len + 1;
            if (!hs_xcvr && !keep_alive) begin
              tx_state <= TxShift;
              tx_cnt   <= 8 * bit_cycles - 2;
            end
          end
        end

        // The rest of a byte at full or low speed
        TxShift: begin
          tx_cnt <= tx_cnt - 1;
          if (tx_cnt == 0) begin
            tx_state <= TxTake;
          end
        end

        // The EOP
        TxSe0: begin
          tx_cnt <= tx_cnt - 1;
          if (tx_cnt == 0) begin
            tx_state <= hs_xcvr ? TxIdle : TxJ;
            tx_cnt   <= bit_cycles - 1;
            if (hs_xcvr && host_data[0] == pid_byte(PidSof) && !attach_i) begin
              disconnect <= 1'b1;
            end
            if (keep_alive) begin
              keep_alives_o <= keep_alives_o + 1;
              if (tx_len != 1) begin
                report_error("a keep-alive of more than the identifier");
              end
            end else begin
              host_pkt_o <= 1'b1;
              host_len_o <= tx_len;
            end
          end
        end

        // The J that ends the EOP
        TxJ: begin
          tx_cnt <= tx_cnt - 1;
          if (tx_cnt == 0) begin
            tx_state <= TxIdle;
          end
        end

        // A chirp or a resume
        TxRaw: begin
          if (!req.tx_valid) begin
            tx_state <= TxIdle;
          end
        end

        default: tx_state <= TxIdle;
      endcase
    end
  end

  // Packets of the device
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      dv_state <= DvIdle;
      dv_cnt   <= 0;
      dv_pos   <= 0;
      dv_len   <= 0;
      dv_err   <= 1'b0;
      bit_cnt  <= 0;
      bit_j    <= 1'b0;
    end else begin
      if (!(tx_on || dv_on)) begin
        bit_cnt <= 0;
        bit_j   <= 1'b0;  // a SYNC starts with K
      end else if (bit_cnt == bit_cycles - 1) begin
        bit_cnt <= 0;
        bit_j   <= !bit_j;
      end else begin
        bit_cnt <= bit_cnt + 1;
      end

      unique case (dv_state)
        DvIdle: begin
          if (dev_send_i) begin
            dv_state <= DvSync;
            dv_cnt   <= hs_xcvr ? 3 : 8 * bit_cycles - 1;
            dv_pos   <= 0;
            dv_len   <= dev_len_i;
            dv_err   <= dev_err_i;
          end
        end

        DvSync: begin
          dv_cnt <= dv_cnt - 1;
          if (dv_cnt == 0) begin
            dv_state <= DvData;
            dv_cnt   <= hs_xcvr ? 0 : 8 * bit_cycles - 1;
          end
        end

        // rx_valid is high when dv_cnt is 0, unless stalled
        DvData: begin
          if (dv_cnt != 0) begin
            dv_cnt <= dv_cnt - 1;
          end else if (!stall) begin
            dv_pos <= dv_pos + 1;
            dv_cnt <= hs_xcvr ? 0 : 8 * bit_cycles - 1;
            if (dv_pos == dv_len - 1) begin
              dv_state <= hs_xcvr ? DvTail : DvSe0;
              dv_cnt   <= hs_xcvr ? 0 : 2 * bit_cycles - 1;
            end
          end
        end

        DvSe0: begin
          dv_cnt <= dv_cnt - 1;
          if (dv_cnt == 0) begin
            dv_state <= DvTail;
            dv_cnt   <= bit_cycles;
          end
        end

        // rx_active falls a bit time or so after the SE0 (ULPI 1.1 table 9, RX End Delay)
        DvTail: begin
          dv_cnt <= dv_cnt - 1;
          if (dv_cnt == 0) begin
            dv_state <= DvIdle;
          end
        end

        default: dv_state <= DvIdle;
      endcase
    end
  end

  // VBUS, resets and the change of speed
  logic quiet, start_chirp;
  assign quiet = hs_line && !tx_on && !dv_on;
  // The device takes an SE0 for a reset.
  assign start_chirp = quiet && ((ds_state == DsFull && ds_cnt == FilterCycles) ||
                                 (ds_state == DsRevert && ds_cnt == RevertCycles));

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      vbus_cnt <= 0;
      ds_state <= DsFull;
      ds_cnt   <= 0;
      resets_o <= 0;
      kj_pairs <= 0;
      kj_seg   <= 0;
      kj_min   <= 0;
      kj_max   <= 0;
      kj_delay <= 0;
      kj_tail  <= 0;
      kj_level <= 1'b0;
    end else begin
      if (!req.drv_vbus) begin
        vbus_cnt <= 0;
      end else if (vbus_cnt != VbusCycles) begin
        vbus_cnt <= vbus_cnt + 1;
      end

      // The host's chirps: their number, and the shortest and longest one, in cycles
      if (tx_state == TxRaw && req.tx_valid) begin
        kj_tail <= 0;
        if (kj_seg != 0 && req.tx_data[0] == kj_level) begin
          kj_seg <= kj_seg + 1;
        end else begin
          kj_level <= req.tx_data[0];
          kj_seg   <= 1;
          if (kj_seg != 0) begin
            kj_min <= (kj_seg < kj_min) ? kj_seg : kj_min;
            kj_max <= (kj_seg > kj_max) ? kj_seg : kj_max;
          end
          if (kj_level && kj_seg >= FilterCycles) begin
            kj_pairs <= kj_pairs + 1;
          end
        end
      end else begin
        if (kj_seg != 0) begin
          kj_min   <= (kj_seg < kj_min) ? kj_seg : kj_min;
          kj_max   <= (kj_seg > kj_max) ? kj_seg : kj_max;
          kj_pairs <= kj_pairs + int'(kj_level);
        end
        kj_seg <= 0;
        if (raw) begin
          kj_tail <= kj_tail + 1;  // SE0 after the chirps, until the end of the reset
        end
      end

      ds_cnt <= ds_cnt + 1;
      if (!present) begin
        ds_state <= DsFull;
        ds_cnt   <= 0;
      end else if (start_chirp) begin
        resets_o <= resets_o + 1;
        ds_state <= (speed_i == SpeedHigh) ? DsChirp : DsInReset;
        ds_cnt   <= 0;
        kj_pairs <= 0;
        kj_min   <= '1;
        kj_max   <= 0;
        kj_delay <= 0;
      end else begin
        unique case (ds_state)
          DsFull: begin
            if (!quiet) begin
              ds_cnt <= 0;
            end
            if (resume_high) begin
              ds_state <= DsHigh;
              ds_cnt   <= 0;
            end
          end
          DsChirp: begin
            if (ds_cnt == ChirpKCycles) begin
              ds_state <= DsWaitKj;
              ds_cnt   <= 0;
            end
          end
          DsWaitKj: begin
            if (tx_state != TxRaw && kj_pairs == 0) begin
              kj_delay <= kj_delay + 1;
            end
            if (kj_pairs >= 3) begin
              ds_state <= DsHigh;
              ds_cnt   <= 0;
            end else if (ds_cnt == KjWaitCycles || !hs_line) begin
              ds_state <= DsInReset;
            end
          end
          DsHigh: begin
            if (tx_on || dv_on) begin
              ds_cnt <= 0;
            end else if (ds_cnt == QuietCycles) begin
              ds_state <= DsRevert;
              ds_cnt   <= 0;
            end
          end
          DsRevert, DsInReset: begin
            if (!hs_line) begin
              ds_state <= DsFull;
              ds_cnt   <= 0;
            end
          end
          default: ds_state <= DsFull;
        endcase
      end
    end
  end

endmodule
