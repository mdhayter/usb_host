// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Masahiro (https://github.com/masahiro-999).
//
// Runs one USB transaction at a time, at any speed:
// - SETUP: the token, DATA0 with the payload, then wait for the handshake;
// - OUT: the token, DATA0 or DATA1 with the payload, then wait for the handshake;
// - IN: the token, then receive the data packet; an ACK if its CRC16 is right;
// - PING: the token, then wait for the handshake.
// An isochronous transaction has no handshake.
//
// For a full- or low-speed device behind a high-speed hub, a SPLIT token goes first (USB 2.0
// sections 8.4.2.2 and 11.17 to 11.21):
// - Start-split: SETUP and OUT send their data, IN sends only the token. The hub answers a control
//   or bulk one with ACK or NAK, and a periodic one not at all.
// - Complete-split: SETUP and OUT send no data. IN takes the data packet without an ACK, as the hub
//   has already sent the device one. The handshakes are NYET, NAK, STALL and ERR.
//
// The requester decides the order of transactions: the stages of a control transfer, retries after
// a NAK, and data toggles. Everything with a deadline is here: the CRCs, the handshake within the
// bus turnaround, the response timeout, and the end before the port's next SOF. A transaction that
// might not fit before the SOF is given back at once.
//
// The payload of an OUT can still be coming while it is sent, for the root port's translator. If
// it doesn't come in time, or the frame ends, the packet ends there with a wrong CRC, which makes
// the device drop it.
//
// A token is the identifier, {endp[0], addr} and {crc5, endp[3:1]}, and a data packet is the
// identifier, the payload and its CRC16, low byte first.
//
// Derived from gateware/rtl/usb/usb_xact.v in github.com/elixir-hls/atomvm-tang25k-usb-host at
// ed95c0125da7 (hw/vendor/elixir_hls_usb_host/rtl/usb_xact.v), restyled and changed for usb_ehci.

`include "prim_assert.sv"

module usb_ehci_xact
  import usb_ehci_pkg::*;
#(
  // Cycles from the end of our packet, as the link reports it, to the start of an answer. USB 2.0
  // has 736 to 816 bit times at high speed, to which the PHY's delays both ways are added, and 16
  // to 18 at the others (sections 7.1.19.2 and 7.1.19.1; ULPI 1.1 tables 9 and 10).
  parameter logic [10:0] HighTimeout = 11'd110,
  parameter logic [10:0] FullTimeout = 11'd88,
  parameter logic [10:0] LowTimeout  = 11'd718,
  // The longest time a transaction takes without its payload, with all its packets, gaps, bit
  // stuffing and the wait for an answer, and with an SOF that is still on the line when it starts
  parameter logic [18:0] HighOverhead = 19'd300,
  parameter logic [18:0] FullOverhead = 19'd1000,
  parameter logic [18:0] LowOverhead  = 19'd8000,
  // An OUT with a stream of payload must end with this time left, for what the link and the PHY
  // still hold, the CRC16 and the end of the packet, at full speed
  parameter logic [15:0] CutTime = 16'd500
) (
  input  logic         clk_i,
  input  logic         rst_ni,

  input  logic         req_valid_i,
  output logic         req_ready_o,
  input  xact_req_t    req_i,
  output logic         rsp_valid_o,
  input  logic         rsp_ready_i,
  output xact_rsp_t    rsp_o,
  // An OUT whose payload comes in parts: taken with the request, whose len is for the first part
  input  logic         stream_i,
  input  logic         stream_open_i,  // there is more to come than stream_len_i
  input  logic [10:0]  stream_len_i,   // bytes that are there

  // The port, and the cycles left until its next SOF, from the frame timer
  input  logic         enabled_i,
  input  usb_speed_e   speed_i,
  input  logic [15:0]  time_left_i,
  input  logic [2:0]   uframe_i,       // of the frame, as in FRINDEX
  output logic         low_on_full_o,  // to the link, for the whole transaction

  // To the link
  output logic         tx_valid_o,
  output logic [7:0]   tx_data_o,
  output logic         tx_last_o,
  input  logic         tx_ack_i,
  input  logic         tx_done_i,
  input  logic         tx_abort_i,
  // From the link
  input  logic         rx_active_i,
  input  logic         rx_valid_i,
  input  logic [7:0]   rx_data_i,
  input  logic         rx_end_i,
  input  logic         rx_err_i,
  input  logic         rx_busy_i,

  // Packet buffer, addressed by slot and byte. The byte at buf_raddr_o arrives in the next cycle.
  output logic [12:0]  buf_raddr_o,
  input  logic [7:0]   buf_rdata_i,
  output logic         buf_we_o,
  output logic [12:0]  buf_waddr_o,
  output logic [7:0]   buf_wdata_o
);

  // From the first change on the line to rx_active: a SYNC and the PHY's delay
  localparam logic [10:0] FullSyncCycles = 11'd100;
  localparam logic [10:0] LowSyncCycles  = 11'd500;
  // An answer has stopped if no byte comes for this long, with the wait for its start before the
  // first. A byte at low speed takes 374 cycles with bit stuffing.
  localparam logic [10:0] MaxByteCycles = '1;

  typedef enum logic [2:0] {
    StIdle,
    StFit,
    StSplit,
    StToken,
    StData,
    StWaitRx,
    StAck,
    StResult
  } state_e;

  state_e      state_q, state_d;
  xact_req_t   req_q, req_d;
  xact_flags_t flags_q, flags_d;

  // Transmit
  logic [10:0] idx_q, idx_d;              // byte of the packet; 0 is the identifier
  logic [15:0] tx_crc_q, tx_crc_d;
  logic        sent_last_q, sent_last_d;  // the packet's last byte has been taken
  logic        stream_q, stream_d;
  logic        cut_q, cut_d;              // the payload ends early,
  logic [10:0] cut_len_q, cut_len_d;      // after this many bytes

  // Receive
  logic [10:0] wait_q, wait_d;            // cycles without an answer, or without its next byte
  logic        rx_seen_q, rx_seen_d;      // the line has left its idle state
  logic [10:0] rx_cnt_q, rx_cnt_d;        // bytes received, with the identifier
  logic [7:0]  rx_pid_q, rx_pid_d;
  logic [15:0] rx_crc_q, rx_crc_d;
  logic        buf_we_q, buf_we_d;
  logic [9:0]  buf_waddr_q, buf_waddr_d;
  logic [7:0]  buf_wdata_q, buf_wdata_d;

  // The packets of this transaction
  logic start_split, complete_split, send_data, expect_data, expect_none, send_ack;
  assign start_split    = req_q.split.en && !req_q.split.complete;
  assign complete_split = req_q.split.en && req_q.split.complete;
  assign send_data      = (req_q.kind == XactSetup || req_q.kind == XactOut) && !complete_split;
  assign expect_data    = (req_q.kind == XactIn) && !start_split;
  // Periodic endpoint types have bit 0 set.
  assign expect_none    = start_split ? req_q.split.ep_type[0] :
                                        (req_q.iso && req_q.kind == XactOut);
  assign send_ack       = !req_q.split.en && !req_q.iso;

  ///////////////////////
  // Time for the port //
  ///////////////////////

  // A payload byte takes 1, 40 or 320 cycles, and up to 7/6 of that with bit stuffing. The factors
  // here are 19/16 and 6/5.
  logic        low_speed;
  logic [18:0] payload, time_needed;
  assign low_speed = (speed_i == SpeedLow) || req_q.low_on_full;
  assign payload   = (send_data || expect_data) ? 19'(req_q.len) : '0;

  always_comb begin
    if (low_speed) begin
      time_needed = LowOverhead + (payload << 8) + (payload << 7);
    end else if (speed_i == SpeedHigh) begin
      time_needed = HighOverhead + payload + (payload >> 3) + (payload >> 4);
    end else begin
      time_needed = FullOverhead + (payload << 5) + (payload << 4);
    end
  end

  //////////////
  // Transmit //
  //////////////

  pid_e        token_pid;
  logic [18:0] split_bits;
  logic [10:0] idx_next;
  logic [7:0]  split_byte, token_byte, data_byte;

  assign tx_valid_o = (state_q == StSplit || state_q == StToken || state_q == StData ||
                       state_q == StAck) && !sent_last_q;

  always_comb begin
    unique case (req_q.kind)
      XactSetup: token_pid = PidSetup;
      XactOut:   token_pid = PidOut;
      XactIn:    token_pid = PidIn;
      default:   token_pid = PidPing;
    endcase
  end

  assign split_bits = {req_q.split.ep_type, req_q.split.e, req_q.split.s, req_q.split.port,
                       req_q.split.complete, req_q.split.hub_addr};

  always_comb begin
    unique case (idx_q[1:0])
      2'd0:    split_byte = pid_byte(PidSplit);
      2'd1:    split_byte = split_bits[7:0];
      2'd2:    split_byte = split_bits[15:8];
      default: split_byte = {crc5_split(split_bits), split_bits[18:16]};
    endcase
  end

  always_comb begin
    unique case (idx_q[1:0])
      2'd0:    token_byte = pid_byte(token_pid);
      2'd1:    token_byte = {req_q.endp[0], req_q.addr};
      default: token_byte = {crc5_token({req_q.endp, req_q.addr}), req_q.endp[3:1]};
    endcase
  end

  // Payload in the data packet, as far as is known
  logic        cut_now;
  logic        cut_time_q;  // in a register, for the way from the port's timer to the PHY
  logic [10:0] data_len;
  assign cut_now  = stream_q && !cut_q && (state_q == StData) && (idx_q != '0) &&
                    ((idx_q > stream_len_i) ? stream_open_i : cut_time_q);
  assign data_len = cut_q    ? cut_len_q :
                    cut_now  ? idx_q - 11'd1 :
                    stream_q ? stream_len_i : req_q.len;

  always_comb begin
    if (idx_q == '0) begin
      data_byte = req_q.data1 ? pid_byte(PidData1) : pid_byte(PidData0);
    end else if (idx_q <= data_len) begin
      data_byte = buf_rdata_i;
    end else if (idx_q == data_len + 11'd1) begin
      data_byte = (cut_q || cut_now) ? tx_crc_q[7:0] : ~tx_crc_q[7:0];
    end else begin
      data_byte = cut_q ? tx_crc_q[15:8] : ~tx_crc_q[15:8];
    end
  end

  always_comb begin
    unique case (state_q)
      StSplit: begin
        tx_data_o = split_byte;
        tx_last_o = (idx_q == 11'd3);
      end
      StToken: begin
        tx_data_o = token_byte;
        tx_last_o = (idx_q == 11'd2);
      end
      StData: begin
        tx_data_o = data_byte;
        tx_last_o = (idx_q == data_len + 11'd2);
      end
      default: begin
        tx_data_o = pid_byte(PidAck);
        tx_last_o = 1'b1;
      end
    endcase
  end

  // The address is a cycle ahead, for a byte in every cycle from a synchronous memory.
  assign idx_next    = tx_ack_i ? idx_q + 11'd1 : idx_q;
  assign buf_raddr_o = {req_q.slot, idx_next[9:0] - 10'd1};

  /////////////
  // Control //
  /////////////

  logic        rx_is_data, too_long;
  logic [10:0] timeout, sync_cycles;

  assign rx_is_data = (rx_pid_q[1:0] == 2'b11);
  // The identifier, a CRC16, and the payload if there can be one
  assign too_long   = rx_cnt_q > (expect_data ? req_q.len : '0) + 11'd3;

  always_comb begin
    if (low_speed) begin
      timeout     = LowTimeout;
      sync_cycles = LowSyncCycles;
    end else if (speed_i == SpeedHigh) begin
      timeout     = HighTimeout;
      sync_cycles = '0;
    end else begin
      timeout     = FullTimeout;
      sync_cycles = FullSyncCycles;
    end
  end

  always_comb begin
    state_d     = state_q;
    req_d       = req_q;
    flags_d     = flags_q;
    idx_d       = idx_q;
    tx_crc_d    = tx_crc_q;
    sent_last_d = sent_last_q;
    wait_d      = wait_q;
    rx_seen_d   = rx_seen_q;
    rx_cnt_d    = rx_cnt_q;
    rx_pid_d    = rx_pid_q;
    rx_crc_d    = rx_crc_q;
    buf_we_d    = 1'b0;
    buf_waddr_d = buf_waddr_q;
    buf_wdata_d = buf_wdata_q;
    stream_d    = stream_q;
    cut_d       = cut_q || cut_now;
    cut_len_d   = data_len;

    if (tx_valid_o && tx_ack_i) begin
      idx_d       = idx_next;
      sent_last_d = tx_last_o;
      if (state_q == StData && idx_q != '0 && idx_q <= data_len) begin
        tx_crc_d = crc16_byte(tx_crc_q, buf_rdata_i);
      end
    end

    unique case (state_q)
      // Waiting for a request
      StIdle: begin
        req_d       = req_i;
        flags_d     = '0;
        idx_d       = '0;
        tx_crc_d    = '1;
        sent_last_d = 1'b0;
        wait_d      = '0;
        rx_seen_d   = 1'b0;
        rx_cnt_d    = '0;
        rx_pid_d    = '0;
        rx_crc_d    = '1;
        stream_d    = stream_i;
        cut_d       = 1'b0;
        if (req_valid_i) begin
          state_d = StFit;
        end
      end

      // Whether it can be sent now
      StFit: begin
        if (!enabled_i) begin
          flags_d.aborted = 1'b1;
          state_d         = StResult;
        end else if (19'(time_left_i) < time_needed ||
                     (req_q.periodic && req_q.uframe != uframe_i)) begin
          flags_d.not_attempted = 1'b1;
          state_d               = StResult;
        end else begin
          state_d = req_q.split.en ? StSplit : StToken;
        end
      end

      // Sending the SPLIT token
      StSplit: begin
        if (tx_done_i) begin
          state_d = StToken;
        end
      end

      // Sending the token
      StToken: begin
        if (tx_done_i) begin
          if (send_data) begin
            state_d = StData;
          end else begin
            state_d = expect_none ? StResult : StWaitRx;
          end
        end
      end

      // Sending the data packet of a SETUP or OUT
      StData: begin
        if (tx_done_i) begin
          state_d         = expect_none ? StResult : StWaitRx;
          flags_d.aborted = cut_q;
        end else if (rx_end_i && idx_q == '0) begin
          // The device answered the token, so it took it for a data packet. It would drop the data.
          flags_d.pid_err = 1'b1;
          state_d         = StResult;
        end
      end

      // Waiting for a handshake or a data packet, and receiving it
      StWaitRx: begin
        wait_d    = wait_q + 11'd1;
        rx_seen_d = rx_seen_q || rx_busy_i;
        if (rx_active_i) begin
          if (rx_valid_i) begin
            wait_d = '0;
          end else if (wait_q == MaxByteCycles) begin
            flags_d.timeout = 1'b1;
            state_d         = StResult;
          end
        end else if (!rx_end_i && wait_q >= (rx_seen_q ? timeout + sync_cycles : timeout)) begin
          flags_d.timeout = 1'b1;
          state_d         = StResult;
        end

        if (rx_valid_i) begin
          rx_cnt_d = rx_cnt_q + 11'd1;
          if (rx_cnt_q == '0) begin
            rx_pid_d = rx_data_i;
          end else begin
            rx_crc_d = crc16_byte(rx_crc_q, rx_data_i);
            // A short packet's CRC16 is written after its payload, but nothing beyond len.
            if (expect_data && rx_cnt_q <= req_q.len) begin
              buf_we_d    = 1'b1;
              buf_waddr_d = rx_cnt_q[9:0] - 10'd1;
              buf_wdata_d = rx_data_i;
            end
          end
        end

        if (too_long) begin
          flags_d.overflow = 1'b1;
          state_d          = StResult;
        end else if (rx_end_i) begin
          state_d        = StResult;
          flags_d.rx_err = rx_err_i;
          if (rx_cnt_q == '0 || !pid_byte_ok(rx_pid_q) || (rx_is_data && !expect_data) ||
              (!rx_is_data && rx_cnt_q != 11'd1)) begin
            flags_d.pid_err = 1'b1;
          end else if (rx_is_data) begin
            if (rx_cnt_q < 11'd3 || rx_crc_q != Crc16Residual) begin
              flags_d.crc_err = 1'b1;
            end else if (send_ack && !rx_err_i) begin
              // Without an ACK, after an error, the device will send the packet again.
              state_d = StAck;
            end
          end
        end
      end

      // Sending the ACK for an IN's data
      StAck: begin
        if (tx_done_i) begin
          state_d = StResult;
        end
      end

      // Giving the result
      StResult: begin
        if (rsp_ready_i) begin
          state_d = StIdle;
        end
      end

      default: state_d = StIdle;
    endcase

    // The end of one of our packets
    if (tx_done_i) begin
      idx_d       = '0;
      sent_last_d = 1'b0;
    end
    if (tx_abort_i && state_q != StIdle && state_q != StResult) begin
      flags_d.aborted = 1'b1;
      state_d         = StResult;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q     <= StIdle;
      req_q       <= '0;
      flags_q     <= '0;
      idx_q       <= '0;
      tx_crc_q    <= '1;
      sent_last_q <= 1'b0;
      stream_q    <= 1'b0;
      cut_q       <= 1'b0;
      cut_time_q  <= 1'b0;
      cut_len_q   <= '0;
      wait_q      <= '0;
      rx_seen_q   <= 1'b0;
      rx_cnt_q    <= '0;
      rx_pid_q    <= '0;
      rx_crc_q    <= '1;
      buf_we_q    <= 1'b0;
      buf_waddr_q <= '0;
      buf_wdata_q <= '0;
    end else begin
      state_q     <= state_d;
      req_q       <= req_d;
      flags_q     <= flags_d;
      idx_q       <= idx_d;
      tx_crc_q    <= tx_crc_d;
      sent_last_q <= sent_last_d;
      stream_q    <= stream_d;
      cut_q       <= cut_d;
      cut_time_q  <= (time_left_i < CutTime);
      cut_len_q   <= cut_len_d;
      wait_q      <= wait_d;
      rx_seen_q   <= rx_seen_d;
      rx_cnt_q    <= rx_cnt_d;
      rx_pid_q    <= rx_pid_d;
      rx_crc_q    <= rx_crc_d;
      buf_we_q    <= buf_we_d;
      buf_waddr_q <= buf_waddr_d;
      buf_wdata_q <= buf_wdata_d;
    end
  end

  assign req_ready_o   = (state_q == StIdle);
  assign rsp_valid_o   = (state_q == StResult);
  assign low_on_full_o = req_q.low_on_full && (state_q != StIdle) && (state_q != StResult);
  assign buf_we_o      = buf_we_q;
  assign buf_waddr_o   = {req_q.slot, buf_waddr_q};
  assign buf_wdata_o   = buf_wdata_q;

  always_comb begin
    rsp_o.flags = flags_q;
    rsp_o.pid   = rx_pid_q[3:0];
    rsp_o.len   = '0;
    if (rx_is_data && rx_cnt_q >= 11'd3) begin
      rsp_o.len = rx_cnt_q - 11'd3;
    end
  end

  // The wait for an answer must not run past the counter.
  `ASSERT_INIT(LowTimeoutMax_A, LowTimeout <= 11'd1500)

endmodule
