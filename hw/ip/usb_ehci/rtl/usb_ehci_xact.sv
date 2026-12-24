// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Masahiro (https://github.com/masahiro-999).
//
// Runs one high-speed USB transaction, on the ULPI clock:
// - SETUP: the token, DATA0 with the payload, then wait for the handshake;
// - OUT: the token, DATA0 or DATA1 with the payload, then wait for the handshake;
// - IN: the token, then receive the data packet; an ACK if its CRC16 is right;
// - PING: the token, then wait for the handshake.
//
// For a full- or low-speed device behind a high-speed hub, a SPLIT token goes first (USB 2.0
// sections 8.4.2.2 and 11.17 to 11.21):
// - Start-split: SETUP and OUT send their data, IN sends only the token. The hub answers ACK or
//   NAK, or nothing for an isochronous OUT, which is done after its data (no_handshake).
// - Complete-split: SETUP and OUT send no data. IN takes the data packet without an ACK, as the hub
//   has already sent the device one. The handshakes are NYET, NAK, STALL and ERR.
//
// The requester decides the order of transactions: the stages of a control transfer, retries after
// a NAK, and data toggles. Everything with a deadline is here: the CRCs, the handshake within the
// bus turnaround, the response timeout, and keeping the transaction inside one microframe. It
// starts only from GuardLo to GuardHi cycles after the SOF, so it never meets the next SOF in the
// transmit arbiter.
//
// Packets on ULPI are a TXCMD, from which the PHY makes the identifier's byte, then the bytes. A
// token is {endp[0], addr}, {crc5, endp[3:1]}, and a data packet is the payload and its CRC16, low
// byte first.
//
// Derived from gateware/rtl/usb/usb_xact.v in github.com/elixir-hls/atomvm-tang25k-usb-host at
// ed95c0125da7 (hw/vendor/elixir_hls_usb_host/rtl/usb_xact.v), restyled and changed for usb_ehci.

`include "prim_assert.sv"

module usb_ehci_xact
  import usb_ehci_pkg::*;
#(
  // Cycles from the end of our packet to the start of the answer
  parameter logic [11:0] TimeoutCycles = 12'd400,
  // Earliest start after the SOF, which is then on the wire
  parameter logic [15:0] GuardLo = 16'd64,
  // Latest start: a microframe is 7500 cycles, less an IN of 512 bytes and a margin
  parameter logic [15:0] GuardHi = 16'd6000
) (
  input  logic         clk_i,
  input  logic         rst_ni,

  // The transaction, taken at start_i when not busy
  input  logic         start_i,
  input  xact_kind_e   kind_i,
  input  logic [6:0]   addr_i,
  input  logic [3:0]   endp_i,
  input  logic         data1_i,  // SETUP and OUT: send DATA1, not DATA0
  input  logic [9:0]   len_i,    // SETUP and OUT: bytes of payload, up to 512
  input  xact_split_t  split_i,

  // From the frame timer
  input  logic         sof_en_i,
  input  logic [15:0]  uf_timer_i,

  // To the transmit arbiter
  output logic         tx_valid_o,
  output logic [7:0]   tx_data_o,
  output logic         tx_last_o,
  input  logic         tx_ack_i,
  input  logic         tx_done_i,
  input  logic         tx_abort_i,

  // Received packets, from the link
  input  logic         rx_active_i,
  input  logic         rx_valid_i,
  input  logic [7:0]   rx_data_i,
  input  logic         rx_end_i,
  input  logic         rx_err_i,

  // Packet buffers. The byte at buf_tx_raddr_o arrives in the next cycle.
  output logic [8:0]   buf_tx_raddr_o,
  input  logic [7:0]   buf_tx_rdata_i,
  output logic         buf_rx_we_o,
  output logic [8:0]   buf_rx_waddr_o,
  output logic [7:0]   buf_rx_wdata_o,

  // The result, valid from done_o to the next start_i
  output logic         busy_o,
  output logic         done_o,
  output logic [7:0]   pid_o,     // first byte received: a handshake or DATAx, 0 after a timeout
  output logic [9:0]   rx_len_o,  // IN: bytes of payload received
  output xact_flags_t  flags_o,
  output logic [15:0]  count_o    // transactions completed (rolling)
);

  localparam logic [9:0] MaxLen = 10'd512;

  typedef enum logic [2:0] {
    StIdle,
    StWaitSlot,
    StToken,
    StData,
    StWaitRx,
    StAck,
    StFinish,
    StSplit
  } state_e;

  state_e      state_q, state_d;

  // The transaction
  xact_kind_e  kind_q, kind_d;
  logic [6:0]  addr_q, addr_d;
  logic [3:0]  endp_q, endp_d;
  logic        data1_q, data1_d;
  logic [9:0]  len_q, len_d;
  xact_split_t split_q, split_d;

  // Transmit
  logic [1:0]  tok_idx_q, tok_idx_d;      // byte of the token
  logic [9:0]  data_idx_q, data_idx_d;    // byte of the data packet; 0 is the TXCMD
  logic [15:0] tx_crc_q, tx_crc_d;
  logic        sent_last_q, sent_last_d;  // the packet's last byte has been taken

  // Receive
  logic [11:0] timeout_q, timeout_d;
  logic        rx_seen_q, rx_seen_d;
  logic [10:0] rx_cnt_q, rx_cnt_d;        // bytes received, with the identifier
  logic [15:0] rx_crc_q, rx_crc_d;

  // Results
  logic        done_q, done_d;
  logic [7:0]  pid_q, pid_d;
  logic [9:0]  rx_len_q, rx_len_d;
  xact_flags_t flags_q, flags_d;
  logic [15:0] count_q, count_d;
  logic        buf_rx_we_q, buf_rx_we_d;
  logic [8:0]  buf_rx_waddr_q, buf_rx_waddr_d;
  logic [7:0]  buf_rx_wdata_q, buf_rx_wdata_d;

  logic complete_split;
  assign complete_split = split_q.en && split_q.complete;

  //////////////
  // Transmit //
  //////////////

  logic        in_split, in_token, in_data, in_ack;
  pid_e        token_pid;
  logic [18:0] split_bits;
  logic [9:0]  data_idx_next;

  assign in_split = (state_q == StSplit) && !sent_last_q;
  assign in_token = (state_q == StToken) && !sent_last_q;
  assign in_data  = (state_q == StData)  && !sent_last_q;
  assign in_ack   = (state_q == StAck)   && !sent_last_q;

  assign tx_valid_o = in_split || in_token || in_data || in_ack;

  always_comb begin
    unique case (kind_q)
      XactSetup: token_pid = PidSetup;
      XactOut:   token_pid = PidOut;
      XactIn:    token_pid = PidIn;
      default:   token_pid = PidPing;
    endcase
  end

  assign split_bits = {split_q.ep_type, split_q.e, split_q.s, split_q.port, split_q.complete,
                       split_q.hub_addr};

  always_comb begin
    tx_data_o = '0;
    tx_last_o = 1'b0;
    if (in_split) begin
      tx_last_o = (tok_idx_q == 2'd3);
      unique case (tok_idx_q)
        2'd0:    tx_data_o = txcmd_packet(PidSplit);
        2'd1:    tx_data_o = split_bits[7:0];
        2'd2:    tx_data_o = split_bits[15:8];
        default: tx_data_o = {crc5_split(split_bits), split_bits[18:16]};
      endcase
    end else if (in_token) begin
      tx_last_o = (tok_idx_q == 2'd2);
      unique case (tok_idx_q)
        2'd0:    tx_data_o = txcmd_packet(token_pid);
        2'd1:    tx_data_o = {endp_q[0], addr_q};
        default: tx_data_o = {crc5_token({endp_q, addr_q}), endp_q[3:1]};
      endcase
    end else if (in_data) begin
      tx_last_o = (data_idx_q == len_q + 10'd2);
      if (data_idx_q == '0) begin
        tx_data_o = data1_q ? txcmd_packet(PidData1) : txcmd_packet(PidData0);
      end else if (data_idx_q <= len_q) begin
        tx_data_o = buf_tx_rdata_i;
      end else if (data_idx_q == len_q + 10'd1) begin
        tx_data_o = ~tx_crc_q[7:0];
      end else begin
        tx_data_o = ~tx_crc_q[15:8];
      end
    end else if (in_ack) begin
      tx_last_o = 1'b1;
      tx_data_o = txcmd_packet(PidAck);
    end
  end

  // The address is a cycle ahead, for a byte in every cycle from a synchronous memory.
  assign data_idx_next  = (in_data && tx_ack_i) ? data_idx_q + 10'd1 : data_idx_q;
  assign buf_tx_raddr_o = data_idx_next[8:0] - 9'd1;

  /////////////
  // Control //
  /////////////

  logic slot_ok, rx_pid_ok, rx_is_data;

  assign slot_ok    = !sof_en_i || (uf_timer_i >= GuardLo && uf_timer_i < GuardHi);
  assign rx_pid_ok  = (rx_cnt_q != '0) && pid_byte_ok(pid_q);
  assign rx_is_data = (pid_q == pid_byte(PidData0)) || (pid_q == pid_byte(PidData1)) ||
                      (pid_q == pid_byte(PidData2)) || (pid_q == pid_byte(PidMData));

  always_comb begin
    state_d        = state_q;
    kind_d         = kind_q;
    addr_d         = addr_q;
    endp_d         = endp_q;
    data1_d        = data1_q;
    len_d          = len_q;
    split_d        = split_q;
    tok_idx_d      = tok_idx_q;
    data_idx_d     = data_idx_q;
    tx_crc_d       = tx_crc_q;
    sent_last_d    = sent_last_q;
    timeout_d      = timeout_q;
    rx_seen_d      = rx_seen_q;
    rx_cnt_d       = rx_cnt_q;
    rx_crc_d       = rx_crc_q;
    done_d         = 1'b0;
    pid_d          = pid_q;
    rx_len_d       = rx_len_q;
    flags_d        = flags_q;
    count_d        = count_q;
    buf_rx_we_d    = 1'b0;
    buf_rx_waddr_d = buf_rx_waddr_q;
    buf_rx_wdata_d = buf_rx_wdata_q;

    unique case (state_q)
      // Waiting for start_i, which takes the transaction
      StIdle: begin
        if (start_i) begin
          kind_d   = kind_i;
          addr_d   = addr_i;
          endp_d   = endp_i;
          data1_d  = data1_i;
          len_d    = (len_i > MaxLen) ? MaxLen : len_i;
          split_d  = split_i;
          flags_d  = '0;
          pid_d    = '0;
          rx_len_d = '0;
          state_d  = StWaitSlot;
        end
      end

      // Waiting for the part of the microframe between the guards
      StWaitSlot: begin
        if (slot_ok) begin
          tok_idx_d   = '0;
          sent_last_d = 1'b0;
          if (split_q.en) begin
            state_d = StSplit;
          end else begin
            state_d = StToken;
          end
        end
      end

      // Sending the SPLIT token
      StSplit: begin
        if (tx_ack_i) begin
          if (tok_idx_q == 2'd3) begin
            sent_last_d = 1'b1;
          end
          tok_idx_d = tok_idx_q + 2'd1;
        end
        if (tx_abort_i) begin
          flags_d.aborted = 1'b1;
          state_d         = StFinish;
        end else if (tx_done_i) begin
          tok_idx_d   = '0;
          sent_last_d = 1'b0;
          state_d     = StToken;
        end
      end

      // Sending the token
      StToken: begin
        if (tx_ack_i) begin
          if (tok_idx_q == 2'd2) begin
            sent_last_d = 1'b1;
          end
          tok_idx_d = tok_idx_q + 2'd1;
        end
        if (tx_abort_i) begin
          flags_d.aborted = 1'b1;
          state_d         = StFinish;
        end else if (tx_done_i) begin
          sent_last_d = 1'b0;
          if ((kind_q == XactSetup || kind_q == XactOut) && !complete_split) begin
            data_idx_d = '0;
            tx_crc_d   = '1;
            state_d    = StData;
          end else begin
            timeout_d = '0;
            rx_seen_d = 1'b0;
            rx_cnt_d  = '0;
            rx_crc_d  = '1;
            state_d   = StWaitRx;
          end
        end
      end

      // Sending the data packet of a SETUP or OUT
      StData: begin
        if (tx_ack_i) begin
          if (data_idx_q >= 10'd1 && data_idx_q <= len_q) begin
            tx_crc_d = crc16_byte(tx_crc_q, buf_tx_rdata_i);
          end
          if (data_idx_q == len_q + 10'd2) begin
            sent_last_d = 1'b1;
          end
          data_idx_d = data_idx_q + 10'd1;
        end
        if (tx_abort_i) begin
          flags_d.aborted = 1'b1;
          state_d         = StFinish;
        end else if (tx_done_i) begin
          sent_last_d = 1'b0;
          timeout_d   = '0;
          rx_seen_d   = 1'b0;
          rx_cnt_d    = '0;
          rx_crc_d    = '1;
          if (split_q.en && split_q.no_handshake) begin
            state_d = StFinish;
          end else begin
            state_d = StWaitRx;
          end
        end
      end

      // Waiting for a handshake or a data packet, and receiving it
      StWaitRx: begin
        if (rx_active_i || rx_valid_i) begin
          rx_seen_d = 1'b1;
        end else if (!rx_seen_q) begin
          timeout_d = timeout_q + 12'd1;
          if (timeout_q == TimeoutCycles) begin
            flags_d.timeout = 1'b1;
            state_d         = StFinish;
          end
        end

        if (rx_valid_i) begin
          rx_cnt_d = rx_cnt_q + 11'd1;
          if (rx_cnt_q == '0) begin
            pid_d = rx_data_i;
          end else begin
            rx_crc_d = crc16_byte(rx_crc_q, rx_data_i);
            // The CRC16 is written after the payload, except after one of 512 bytes.
            if (rx_cnt_q <= {1'b0, MaxLen}) begin
              buf_rx_we_d    = 1'b1;
              buf_rx_waddr_d = rx_cnt_q[8:0] - 9'd1;
              buf_rx_wdata_d = rx_data_i;
            end else if (rx_cnt_q > {1'b0, MaxLen} + 11'd2) begin
              flags_d.overflow = 1'b1;
            end
          end
        end

        if (rx_end_i) begin
          if (rx_err_i) begin
            flags_d.rx_err = 1'b1;
          end
          state_d = StFinish;
          if (kind_q == XactIn) begin
            rx_len_d = (rx_cnt_q >= 11'd3) ? rx_cnt_q[9:0] - 10'd3 : '0;
            if (!rx_pid_ok) begin
              flags_d.pid_err = 1'b1;
            end else if (rx_is_data) begin
              if (rx_cnt_q < 11'd3 || rx_crc_q != Crc16Residual || rx_err_i) begin
                flags_d.crc_err = 1'b1;  // no ACK: the device will send it again
              end else if (!complete_split) begin
                sent_last_d = 1'b0;
                state_d     = StAck;
              end
            end
          end else if (!rx_pid_ok || rx_cnt_q != 11'd1) begin
            flags_d.pid_err = 1'b1;
          end
        end
      end

      // Sending the ACK for an IN's data
      StAck: begin
        if (tx_ack_i) begin
          sent_last_d = 1'b1;
        end
        if (tx_abort_i) begin
          flags_d.aborted = 1'b1;
          state_d         = StFinish;
        end else if (tx_done_i) begin
          state_d = StFinish;
        end
      end

      // Giving the result, with done_o in the next cycle
      StFinish: begin
        done_d  = 1'b1;
        count_d = count_q + 16'd1;
        state_d = StIdle;
      end

      default: state_d = StIdle;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q        <= StIdle;
      kind_q         <= XactSetup;
      addr_q         <= '0;
      endp_q         <= '0;
      data1_q        <= 1'b0;
      len_q          <= '0;
      split_q        <= '0;
      tok_idx_q      <= '0;
      data_idx_q     <= '0;
      tx_crc_q       <= '1;
      sent_last_q    <= 1'b0;
      timeout_q      <= '0;
      rx_seen_q      <= 1'b0;
      rx_cnt_q       <= '0;
      rx_crc_q       <= '1;
      done_q         <= 1'b0;
      pid_q          <= '0;
      rx_len_q       <= '0;
      flags_q        <= '0;
      count_q        <= '0;
      buf_rx_we_q    <= 1'b0;
      buf_rx_waddr_q <= '0;
      buf_rx_wdata_q <= '0;
    end else begin
      state_q        <= state_d;
      kind_q         <= kind_d;
      addr_q         <= addr_d;
      endp_q         <= endp_d;
      data1_q        <= data1_d;
      len_q          <= len_d;
      split_q        <= split_d;
      tok_idx_q      <= tok_idx_d;
      data_idx_q     <= data_idx_d;
      tx_crc_q       <= tx_crc_d;
      sent_last_q    <= sent_last_d;
      timeout_q      <= timeout_d;
      rx_seen_q      <= rx_seen_d;
      rx_cnt_q       <= rx_cnt_d;
      rx_crc_q       <= rx_crc_d;
      done_q         <= done_d;
      pid_q          <= pid_d;
      rx_len_q       <= rx_len_d;
      flags_q        <= flags_d;
      count_q        <= count_d;
      buf_rx_we_q    <= buf_rx_we_d;
      buf_rx_waddr_q <= buf_rx_waddr_d;
      buf_rx_wdata_q <= buf_rx_wdata_d;
    end
  end

  assign busy_o         = (state_q != StIdle);
  assign done_o         = done_q;
  assign pid_o          = pid_q;
  assign rx_len_o       = rx_len_q;
  assign flags_o        = flags_q;
  assign count_o        = count_q;
  assign buf_rx_we_o    = buf_rx_we_q;
  assign buf_rx_waddr_o = buf_rx_waddr_q;
  assign buf_rx_wdata_o = buf_rx_wdata_q;

  // Otherwise no transaction could start while the SOFs are on.
  `ASSERT_INIT(GuardOrder_A, GuardLo < GuardHi)

  logic unused_bits;
  assign unused_bits = ^{split_q.reserved, data_idx_next[9]};

endmodule
