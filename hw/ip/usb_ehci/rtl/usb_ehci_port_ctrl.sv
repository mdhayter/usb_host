// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Masahiro (https://github.com/masahiro-999).
//
// Port control: the state of a root-hub port from power to enabled, with the bus reset, the
// high-speed detection handshake, and connects and disconnects. It owns the UTMI+ control signals.
//
// The host's part of the handshake (USB 2.0 section 7.1.7.5) starts when the device's chirp, a long
// K, has ended, and is pairs of K and J until the reset ends.
//
// On a suspended port nothing is sent, and the PHY is at full or low speed, as a high-speed device
// goes back to its full-speed pull-up (sections 7.1.7.6 and 7.1.7.7). The PHY's clock goes on, so
// that the device's resume and disconnect are seen. A resume is a K that the port drives until
// software ends it, also when the device has begun it.
//
// The test modes and the companion are not there yet.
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
  input  logic         suspend_i,       // see port_ctrl_t
  input  logic         resume_i,
  input  logic         idle_i,          // no transaction and no packet is under way
  input  logic         disable_i,       // pulse: software cleared PED
  input  logic         babble_i,        // pulse: the device sends at the end of a (micro)frame
  output logic         connected_o,     // CCS
  output logic         conn_change_o,   // pulse for CSC
  output logic         enabled_o,       // PED
  output logic         active_o,        // there can be traffic: enabled and not suspended
  output logic         suspended_o,     // see port_state_t
  output logic         wake_o,
  output logic         resuming_o,
  output logic         enable_change_o, // pulse for PEDC: babble_i disabled the port
  output logic         reset_busy_o,    // PR as software reads it, until the reset has ended
  output usb_speed_e   speed_o,         // PSPD
  output logic [1:0]   line_status_o,   // LS: {D+, D-}, 0 while enabled

  // To the link: the host's chirp, and the K of a resume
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
  // A device's K for a resume is as long as this too, and is answered within 100 us (EHCI 4.3.1).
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
  // The low-speed EOP that ends a resume: SE0 for 1.25 to 1.5 us, which is 75 to 90 cycles (7.1.7.7
  // and table 7-10, TLEOPT). Through ULPI it is about 8 cycles shorter, as the PHY takes the end of
  // the K before it changes to SE0.
  localparam logic [18:0] ResumeSe0Cycles = 19'd87;

  typedef enum logic [3:0] {
    StOff,
    StDisconnected,
    StDisabled,
    StReset,
    StChirp,
    StChirpEnd,
    StResetEnd,
    StEnabled,
    StSuspended,
    StWake,
    StResume,
    StResumeEnd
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

  logic [1:0]  idle_line, resume_line;
  logic        last_kj;
  // J of a low-speed bus is K in LineState.
  assign idle_line   = low_q ? LineStateK : LineStateJ;
  assign resume_line = low_q ? LineStateJ : LineStateK;

  // The host's K and J: three pairs or more, until software ends the reset
  assign last_kj    = phase_j_q && (pairs_q >= 2'd2) && !reset_i;
  // K for a resume, in the bus's own speed. The device's own K is taken over at once.
  logic resume_k;
  assign resume_k   = (state_q == StWake) || (state_q == StResume);
  assign tx_valid_o = (state_q == StChirp) || resume_k;
  assign tx_data_o  = (phase_j_q && !resume_k) ? 8'hff : 8'h00;
  assign tx_last_o  = resume_k ? (state_q == StResume) && !resume_i :
                                 last_kj && (timer_q >= KjCycles - 19'd1);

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
      StSuspended: begin
        filter_on = (line_state_i == line_q) &&
                    ((line_state_i == LineStateSe0 && !revert_q) || line_state_i == resume_line);
      end
      StResumeEnd:    filter_on = (line_state_i == idle_line) && (timer_q >= ResumeSe0Cycles);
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
        end else if (suspend_i && idle_i) begin
          revert_d = (speed_q == SpeedHigh);
          state_d  = StSuspended;
        end
      end

      // No traffic, until software or the device begins a resume
      StSuspended: begin
        if (timer_q == RevertCycles) begin
          revert_d = 1'b0;
        end
        if (resume_i) begin
          state_d = StResume;
        end else if (filter_q == ConnectCycles && line_q == resume_line) begin
          state_d = StWake;
        end else if (filter_q == DisconnectCycles && line_q == LineStateSe0) begin
          state_d = StDisconnected;
        end
      end

      // K, for a device that has begun a resume, until software is told
      StWake: begin
        if (resume_i) begin
          state_d = StResume;
        end
      end

      // K, until software ends it
      StResume: begin
        if (tx_last_o && tx_ack_i) begin
          state_d = StResumeEnd;
        end
      end

      // SE0, which at high speed is the idle bus. At the other speeds the device's pull-up must
      // show again.
      StResumeEnd: begin
        if (speed_q == SpeedHigh) begin
          if (timer_q == ResumeSe0Cycles) begin
            state_d = StEnabled;
          end
        end else if (filter_q == ConnectCycles) begin
          state_d = StEnabled;
        end else if (timer_q == ResetEndCycles) begin
          state_d = StDisconnected;
        end
      end

      default: state_d = StOff;
    endcase

    if (suspended_o) begin
      if (reset_i) begin
        state_d = StReset;
      end else if (disable_i) begin
        speed_d = low_q ? SpeedLow : SpeedFull;
        state_d = StDisabled;
      end
    end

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
  assign active_o      = (state_q == StEnabled);
  assign suspended_o   = (state_q == StSuspended) || (state_q == StWake) || (state_q == StResume) ||
                         (state_q == StResumeEnd);
  assign wake_o        = (state_q == StWake);
  assign resuming_o    = (state_q == StResume) || (state_q == StResumeEnd);
  assign enabled_o     = active_o || suspended_o;
  assign reset_busy_o  = (state_q == StReset) || (state_q == StChirp) || (state_q == StChirpEnd) ||
                         (state_q == StResetEnd);
  assign speed_o       = speed_q;
  assign line_status_o = enabled_o ? 2'b00 : {line_state_i[0], line_state_i[1]};
  // Not if a reset, the disconnect or the end of the power came in the same cycle
  assign enable_change_o = active_o && babble_i && (state_d == StDisabled);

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
      StSuspended, StWake, StResume: begin
        utmi_ctrl_o.xcvr_select = low_q ? XcvrLow : XcvrFull;
        if (state_q != StSuspended) begin
          utmi_ctrl_o.op_mode = OpModeRaw;
        end
      end
      StResumeEnd: begin
        if (speed_q == SpeedHigh || timer_q < ResumeSe0Cycles) begin
          utmi_ctrl_o.xcvr_select = XcvrHigh;
          utmi_ctrl_o.term_select = 1'b0;
          utmi_ctrl_o.op_mode     = (speed_q == SpeedHigh) ? OpModeNormal : OpModeRaw;
        end else if (low_q) begin
          utmi_ctrl_o.xcvr_select = XcvrLow;
        end
      end
      default: ;
    endcase
  end

endmodule
