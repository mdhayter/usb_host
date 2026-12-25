// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Masahiro (https://github.com/masahiro-999).
//
// Port control: the state of a root-hub port from power to enabled, with the bus reset, the
// high-speed detection handshake, and connects and disconnects. It owns the UTMI+ control signals.
//
// The host's part of the handshake (USB 2.0 section 7.1.7.5) starts when the device's chirp, a long
// K, has ended, and is pairs of K and J until the reset ends. Suspend, resume, test modes and the
// companion are not there yet.
//
// The chirp is derived from gateware/rtl/usb/usb_hs_chirp.v in
// github.com/elixir-hls/atomvm-tang25k-usb-host at ed95c0125da7
// (hw/vendor/elixir_hls_usb_host/rtl/usb_hs_chirp.v), restyled and changed for usb_ehci.

module usb_ehci_port_ctrl
  import usb_ehci_pkg::*;
#(
  // With the root-port transaction translator a reset can end enabled at full and low speed.
  // Without it the port is then disabled, for the companion.
  parameter bit RootPortTt = 1'b1
) (
  input  logic         clk_i,
  input  logic         rst_ni,

  // PORTSC
  input  logic         power_i,         // PP
  input  logic         reset_i,         // PR as software wrote it
  input  logic         disable_i,       // pulse: software cleared PED
  input  logic         babble_i,        // pulse: the device sends at the end of a (micro)frame
  output logic         connected_o,     // CCS
  output logic         conn_change_o,   // pulse for CSC
  output logic         enabled_o,       // PED, and SOFs are sent
  output logic         enable_change_o, // pulse for PEDC: babble_i disabled the port
  output logic         reset_busy_o,    // PR as software reads it, until the reset has ended
  output usb_speed_e   speed_o,         // PSPD
  output logic [1:0]   line_status_o,   // LS: {D+, D-}, 0 while enabled

  // To the link: the host's chirp
  output logic         tx_valid_o,
  output logic [7:0]   tx_data_o,
  output logic         tx_last_o,
  input  logic         tx_ack_i,

  // UTMI+
  output utmi_req_t    utmi_ctrl_o,
  input  logic [1:0]   line_state_i,
  input  logic         host_disconnect_i
);

  // Times in cycles of 60 MHz, with the sections and names of USB 2.0
  // J or K before a device is connected, and the end of a reset is seen: 2.5 us (7.1.7.3, TDCNN)
  localparam logic [18:0] ConnectCycles = 19'd150;
  // SE0 at full and low speed before the device has gone: 2 to 2.5 us (7.1.7.3, TDDIS). The longest
  // SE0 in a packet is 80 cycles.
  localparam logic [18:0] DisconnectCycles = 19'd135;
  // HostDisconnect at high speed before the device has gone: 2 microframes. The PHY samples it once
  // in a microframe, and one bad RX CMD must not end a connection.
  localparam logic [18:0] HighDisconnectCycles = 19'd15_000;
  // From the disabling of a high-speed port until SE0 means a disconnect again: 4 ms (11.5.2). The
  // device needs 3 ms to go back to its full-speed pull-up.
  localparam logic [18:0] RevertCycles = 19'd240_000;
  // The shortest K for a device's chirp: 31 us. The line state in an RX CMD is wrong about once in
  // 1449 samples (measured on the USB3300 in the original project).
  localparam logic [18:0] MinKCycles = 19'd1860;
  // No K for this long is the end of the device's chirp. The host's must start within 100 us
  // (7.1.7.5, TWTDCH).
  localparam logic [18:0] KEndCycles = 19'd150;
  // A device's chirp ends at most 7 ms after the start of the reset (7.1.7.5, TUCHEND).
  localparam logic [18:0] MaxChirpCycles = 19'd420_000;
  // Length of the host's K and J: 50 us (7.1.7.5, TDCHBIT: 40 to 60 us)
  localparam logic [18:0] KjCycles = 19'd3000;
  // SE0 from the host's last J to the end of the reset: 200 us (7.1.7.5, TDCHSE0: 100 to 500 us)
  localparam logic [18:0] ChirpSe0Cycles = 19'd12_000;
  // The longest wait for a device's J or K when a reset ends at full or low speed: 500 us. EHCI
  // gives a reset 2 ms to end (2.3.9).
  localparam logic [18:0] ResetEndCycles = 19'd30_000;

  typedef enum logic [2:0] {
    StOff,
    StDisconnected,
    StDisabled,
    StReset,
    StChirp,
    StChirpEnd,
    StResetEnd,
    StEnabled
  } state_e;

  state_e      state_q, state_d;
  logic [18:0] timer_q, timer_d;    // cycles in this state, or in this K or J (saturating)
  logic [18:0] filter_q, filter_d;  // cycles that the line has been in the state looked for
  logic        filter_on;
  logic [1:0]  line_q;
  logic        connected_q, connected_d;
  usb_speed_e  speed_q, speed_d;
  logic        low_q, low_d;        // the device has a low-speed pull-up
  logic        revert_q, revert_d;  // it may still be at high speed, on a disabled port
  logic        k_seen_q, k_seen_d;  // its chirp was long enough
  logic        phase_j_q, phase_j_d;
  logic [1:0]  pairs_q, pairs_d;    // pairs of K and J sent (saturating)

  logic [1:0]  idle_line;
  logic        last_kj;
  // J of a low-speed bus is K in LineState.
  assign idle_line = low_q ? LineStateK : LineStateJ;

  // The host's K and J: three pairs or more, until software ends the reset
  assign last_kj    = phase_j_q && (pairs_q >= 2'd2) && !reset_i;
  assign tx_valid_o = (state_q == StChirp);
  assign tx_data_o  = phase_j_q ? 8'hff : 8'h00;
  assign tx_last_o  = last_kj && (timer_q >= KjCycles - 19'd1);

  // What the filter counts
  always_comb begin
    unique case (state_q)
      StDisconnected: filter_on = (line_state_i == LineStateJ || line_state_i == LineStateK) &&
                                  (line_state_i == line_q);
      StDisabled:     filter_on = (line_state_i == LineStateSe0) && !revert_q;
      StReset:        filter_on = (line_state_i == LineStateK) != k_seen_q;
      StResetEnd:     filter_on = (line_state_i == idle_line);
      StEnabled: begin
        filter_on = (speed_q == SpeedHigh) ? host_disconnect_i : (line_state_i == LineStateSe0);
      end
      default:        filter_on = 1'b0;
    endcase
  end

  always_comb begin
    state_d     = state_q;
    connected_d = connected_q;
    speed_d     = speed_q;
    low_d       = low_q;
    revert_d    = revert_q;
    k_seen_d    = k_seen_q;
    phase_j_d   = phase_j_q;
    pairs_d     = pairs_q;
    timer_d     = (timer_q == '1) ? timer_q : timer_q + 19'd1;
    filter_d    = '0;
    if (filter_on) begin
      filter_d = (filter_q == '1) ? filter_q : filter_q + 19'd1;
    end

    unique case (state_q)
      // No power, and no device
      StOff: begin
        state_d = StDisconnected;
      end

      // Waiting for a device's pull-up
      StDisconnected: begin
        connected_d = 1'b0;
        speed_d     = SpeedFull;
        low_d       = 1'b0;
        revert_d    = 1'b0;
        if (filter_q == ConnectCycles) begin
          connected_d = 1'b1;
          low_d       = (line_q == LineStateK);
          speed_d     = low_d ? SpeedLow : SpeedFull;
          state_d     = StDisabled;
        end else if (reset_i) begin
          state_d = StReset;
        end
      end

      // A device, but no traffic
      StDisabled: begin
        if (timer_q == RevertCycles) begin
          revert_d = 1'b0;
        end
        if (reset_i) begin
          state_d = StReset;
        end else if (filter_q == DisconnectCycles) begin
          state_d = StDisconnected;
        end
      end

      // SE0, and the wait for the device's chirp and then for its end
      StReset: begin
        revert_d  = 1'b0;
        phase_j_d = 1'b0;
        pairs_d   = '0;
        if (!k_seen_q) begin
          if (filter_q == MinKCycles && !low_q) begin
            k_seen_d = 1'b1;
            filter_d = '0;
          end else if (!reset_i) begin
            state_d = StResetEnd;
          end
        end else if (filter_q == KEndCycles) begin
          state_d = StChirp;
        end else if (timer_q >= MaxChirpCycles && !reset_i) begin
          state_d = StResetEnd;
        end
      end

      // Sending K and J. A packet that the PHY breaks off is started again by the link, as
      // tx_valid_o stays high.
      StChirp: begin
        if (last_kj) begin
          if (tx_last_o && tx_ack_i) begin
            state_d = StChirpEnd;
          end
        end else if (timer_q >= KjCycles - 19'd1) begin
          timer_d   = '0;
          phase_j_d = !phase_j_q;
          if (phase_j_q && pairs_q != '1) begin
            pairs_d = pairs_q + 2'd1;
          end
        end
      end

      // SE0 after the chirps
      StChirpEnd: begin
        if (timer_q == ChirpSe0Cycles) begin
          connected_d = 1'b1;
          speed_d     = SpeedHigh;
          state_d     = StEnabled;
        end
      end

      // The end of a reset without chirps: the device's pull-up must show again
      StResetEnd: begin
        speed_d = low_q ? SpeedLow : SpeedFull;
        if (filter_q == ConnectCycles) begin
          if (!connected_q) begin
            state_d = StDisconnected;
          end else begin
            state_d = RootPortTt ? StEnabled : StDisabled;
          end
        end else if (timer_q == ResetEndCycles) begin
          state_d = StDisconnected;
        end
      end

      StEnabled: begin
        if (reset_i) begin
          state_d = StReset;
        end else if (filter_q == ((speed_q == SpeedHigh) ? HighDisconnectCycles :
                                                           DisconnectCycles)) begin
          state_d = StDisconnected;
        end else if (disable_i || babble_i) begin
          revert_d = (speed_q == SpeedHigh);
          speed_d  = low_q ? SpeedLow : SpeedFull;
          state_d  = StDisabled;
        end
      end

      default: state_d = StOff;
    endcase

    if (!power_i) begin
      connected_d = 1'b0;
      speed_d     = SpeedFull;
      low_d       = 1'b0;
      revert_d    = 1'b0;
      state_d     = StOff;
    end
    if (state_d != state_q) begin
      timer_d  = '0;
      filter_d = '0;
      k_seen_d = 1'b0;
      if (state_d == StDisconnected) begin
        connected_d = 1'b0;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q     <= StOff;
      timer_q     <= '0;
      filter_q    <= '0;
      line_q      <= LineStateSe0;
      connected_q <= 1'b0;
      speed_q     <= SpeedFull;
      low_q       <= 1'b0;
      revert_q    <= 1'b0;
      k_seen_q    <= 1'b0;
      phase_j_q   <= 1'b0;
      pairs_q     <= '0;
    end else begin
      state_q     <= state_d;
      timer_q     <= timer_d;
      filter_q    <= filter_d;
      line_q      <= line_state_i;
      connected_q <= connected_d;
      speed_q     <= speed_d;
      low_q       <= low_d;
      revert_q    <= revert_d;
      k_seen_q    <= k_seen_d;
      phase_j_q   <= phase_j_d;
      pairs_q     <= pairs_d;
    end
  end

  assign connected_o   = connected_q;
  assign conn_change_o = (connected_q != connected_d);
  assign enabled_o     = (state_q == StEnabled);
  assign reset_busy_o  = (state_q == StReset) || (state_q == StChirp) || (state_q == StChirpEnd) ||
                         (state_q == StResetEnd);
  assign speed_o       = speed_q;
  assign line_status_o = enabled_o ? 2'b00 : {line_state_i[0], line_state_i[1]};
  // Not if a reset, the disconnect or the end of the power came in the same cycle
  assign enable_change_o = enabled_o && babble_i && (state_d == StDisabled);

  ///////////////////////////
  // UTMI+ control signals //
  ///////////////////////////

  always_comb begin
    utmi_ctrl_o             = '0;
    utmi_ctrl_o.xcvr_select = XcvrFull;
    utmi_ctrl_o.term_select = 1'b1;
    utmi_ctrl_o.op_mode     = OpModeNormal;
    utmi_ctrl_o.dp_pulldown = 1'b1;
    utmi_ctrl_o.dm_pulldown = 1'b1;
    utmi_ctrl_o.suspend_n   = 1'b1;
    utmi_ctrl_o.drv_vbus    = (state_q != StOff);
    unique case (state_q)
      // The high-speed terminations are the SE0, and bits are sent as they are.
      StReset, StChirp, StChirpEnd: begin
        utmi_ctrl_o.xcvr_select = XcvrHigh;
        utmi_ctrl_o.term_select = 1'b0;
        utmi_ctrl_o.op_mode     = OpModeRaw;
      end
      StResetEnd, StEnabled: begin
        if (speed_q == SpeedHigh && state_q == StEnabled) begin
          utmi_ctrl_o.xcvr_select = XcvrHigh;
          utmi_ctrl_o.term_select = 1'b0;
        end else if (low_q) begin
          utmi_ctrl_o.xcvr_select = XcvrLow;
        end
      end
      default: ;
    endcase
  end

endmodule
