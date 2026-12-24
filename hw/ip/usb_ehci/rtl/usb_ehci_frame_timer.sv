// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Masahiro (https://github.com/masahiro-999).
//
// High-speed frame timer: counts microframes and sends one SOF in each (every 125 us).
//
// An SOF on ULPI is a TXCMD with the SOF's identifier, then the frame number's low byte, then its
// CRC5 and high bits; the PHY makes the identifier's byte from the TXCMD. The frame number
// counts USB frames: it advances every 8 microframes (USB 2.0 section 8.4.3.1).
//
// Derived from gateware/rtl/usb/usb_sof.v in github.com/elixir-hls/atomvm-tang25k-usb-host at
// ed95c0125da7 (hw/vendor/elixir_hls_usb_host/rtl/usb_sof.v), restyled and changed for usb_ehci.

module usb_ehci_frame_timer (
  input  logic        clk_i,
  input  logic        rst_ni,

  // While high, SOFs are sent. The first goes out right away: after a bus reset the host must start
  // them immediately, or a high-speed device suspends after 3 ms of idle.
  input  logic        en_i,
  // A pulse sets the frame number to frame_init_i, and the microframe to 0.
  input  logic        frame_load_i,
  input  logic [10:0] frame_init_i,
  // Length of a microframe in clock cycles: 7500 is 125 us at 60 MHz.
  input  logic [15:0] uframe_cycles_i,

  // To the transmit arbiter
  output logic        tx_valid_o,
  output logic [7:0]  tx_data_o,
  output logic        tx_last_o,
  input  logic        tx_ack_i,
  input  logic        tx_done_i,
  input  logic        tx_abort_i,

  output logic [10:0] frame_o,
  output logic [2:0]  uframe_o,
  output logic        sof_pulse_o,  // one cycle when an SOF has been requested
  output logic [15:0] uf_timer_o,   // cycles since the start of this microframe
  output logic [15:0] sent_o,       // SOFs sent (rolling)
  output logic [15:0] missed_o      // microframes whose SOF could not be sent in time (rolling)
);
  import usb_ehci_pkg::*;

  logic        en_q;
  logic        pend_q, pend_d;      // an SOF is waiting to be sent
  logic        active_q, active_d;  // our packet is on the link
  logic [1:0]  idx_q, idx_d;        // the byte offered: TXCMD, frame number, CRC5 and frame number
  logic [10:0] frame_q, frame_d;
  logic [2:0]  uframe_q, uframe_d;
  logic        sof_pulse_q, sof_pulse_d;
  logic [15:0] uf_timer_q, uf_timer_d;
  logic [15:0] sent_q, sent_d;
  logic [15:0] missed_q, missed_d;

  assign tx_valid_o = pend_q || active_q;
  assign tx_last_o  = (idx_q == 2'd2);

  always_comb begin
    if (idx_q == 2'd0) begin
      tx_data_o = txcmd_packet(PidSof);
    end else if (idx_q == 2'd1) begin
      tx_data_o = frame_q[7:0];
    end else begin
      tx_data_o = {crc5_token(frame_q), frame_q[10:8]};
    end
  end

  always_comb begin
    pend_d      = pend_q;
    active_d    = active_q;
    idx_d       = idx_q;
    frame_d     = frame_q;
    uframe_d    = uframe_q;
    sof_pulse_d = 1'b0;
    uf_timer_d  = uf_timer_q;
    sent_d      = sent_q;
    missed_d    = missed_q;

    if (!en_i && !pend_q && !active_q) begin
      // Disabled. An SOF that the link has been offered or is sending is finished first: a TXCMD on
      // the bus must end with its packet.
      idx_d      = '0;
      uf_timer_d = '0;
    end else begin
      // Microframe timer, with the first SOF right after the enable.
      if (en_i && (!en_q || uf_timer_q == uframe_cycles_i - 16'd1)) begin
        uf_timer_d = '0;
        if (en_q) begin
          uframe_d = uframe_q + 3'd1;
          if (uframe_q == 3'd7) begin
            frame_d = frame_q + 11'd1;
          end
        end
        if (pend_q || active_q) begin
          missed_d = missed_q + 16'd1;
        end else begin
          pend_d      = 1'b1;
          sof_pulse_d = 1'b1;
        end
      end else begin
        uf_timer_d = uf_timer_q + 16'd1;
      end

      if (tx_ack_i) begin
        pend_d   = 1'b0;
        active_d = 1'b1;
        idx_d    = idx_q + 2'd1;
      end
      if (active_q && (tx_done_i || tx_abort_i)) begin
        active_d = 1'b0;
        idx_d    = '0;
        if (tx_done_i) begin
          sent_d = sent_q + 16'd1;
        end else if (en_i) begin
          pend_d = 1'b1;  // aborted by the PHY: send it again
        end
      end
    end

    // A load wins over the advance in the same cycle.
    if (frame_load_i) begin
      frame_d  = frame_init_i;
      uframe_d = '0;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      en_q        <= 1'b0;
      pend_q      <= 1'b0;
      active_q    <= 1'b0;
      idx_q       <= '0;
      frame_q     <= '0;
      uframe_q    <= '0;
      sof_pulse_q <= 1'b0;
      uf_timer_q  <= '0;
      sent_q      <= '0;
      missed_q    <= '0;
    end else begin
      en_q        <= en_i;
      pend_q      <= pend_d;
      active_q    <= active_d;
      idx_q       <= idx_d;
      frame_q     <= frame_d;
      uframe_q    <= uframe_d;
      sof_pulse_q <= sof_pulse_d;
      uf_timer_q  <= uf_timer_d;
      sent_q      <= sent_d;
      missed_q    <= missed_d;
    end
  end

  assign frame_o     = frame_q;
  assign uframe_o    = uframe_q;
  assign sof_pulse_o = sof_pulse_q;
  assign uf_timer_o  = uf_timer_q;
  assign sent_o      = sent_q;
  assign missed_o    = missed_q;

endmodule
