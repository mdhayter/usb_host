// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Masahiro (https://github.com/masahiro-999).
//
// Host side of the USB 2.0 high-speed detection handshake (section 7.1.7.5).
//
// While the host drives a bus reset (SE0), a high-speed device answers with a chirp K of 1 to 7 ms.
// The host must start its own sequence of K and J chirps within 100 us of the end of the device's,
// and keep alternating them, 40 to 60 us each, until 100 to 500 us before the end of the reset.
// Polling by software is too coarse for the 100 us, so the start is timed here.
//
// The chirp is one packet on the link's transmit port: a TXCMD without identifier, then bytes of 00
// (K) or ff (J), ended by STP. The PHY must be in chirp mode (OpMode 2 in its function control
// register, written before the reset), where it sends the data bits without bit stuffing or NRZI
// (measured on the USB3300 in the original project).
//
// Derived from gateware/rtl/usb/usb_hs_chirp.v in github.com/elixir-hls/atomvm-tang25k-usb-host at
// ed95c0125da7 (hw/vendor/elixir_hls_usb_host/rtl/usb_hs_chirp.v), restyled and changed for
// usb_ehci.

`include "prim_assert.sv"

module usb_ehci_chirp #(
  // Cycles that the line must have been K for a device's chirp: 31 us at 60 MHz. A single K is not
  // trusted: the line state in an RX CMD is wrong about once in 1449 samples (measured on the
  // USB3300 in the original project).
  parameter logic [15:0] MinKCycles = 16'd1860
) (
  input  logic        clk_i,
  input  logic        rst_ni,

  // While high, the end of a device's chirp starts the host's. It must fall about 400 us before the
  // end of the reset; the chirp then stops after the current pair of K and J.
  input  logic        arm_i,
  input  logic [1:0]  line_state_i,  // from the last RX CMD
  // Length of one K or J in bytes, which is in cycles, as the PHY holds NXT during a chirp: 3000 is
  // 50 us at 60 MHz.
  input  logic [15:0] segment_cycles_i,
  // At least this many pairs are sent, even if arm_i falls earlier. USB 2.0 asks for 3 or more.
  input  logic [2:0]  min_pairs_i,

  // To the transmit arbiter
  output logic        tx_valid_o,
  output logic [7:0]  tx_data_o,
  output logic        tx_last_o,
  input  logic        tx_ack_i,
  input  logic        tx_done_i,
  input  logic        tx_abort_i,

  output logic [7:0]  fires_o,    // host chirps started (rolling)
  output logic        k_seen_o,   // a device's chirp was long enough; cleared when arm_i rises
  output logic        aborted_o,  // the PHY took the bus during a chirp; cleared when arm_i rises
  output logic        busy_o
);
  import usb_ehci_pkg::*;

  typedef enum logic [1:0] {
    StIdle,
    StCmd,
    StKj,
    StWait
  } state_e;

  state_e      state_q, state_d;
  logic        arm_q;
  logic [15:0] k_run_q, k_run_d;      // cycles the line has been K (saturating)
  logic [15:0] seg_cnt_q, seg_cnt_d;  // bytes sent of the current K or J
  logic        phase_j_q, phase_j_d;  // sending J, not K
  logic [2:0]  pairs_q, pairs_d;      // pairs completed (saturating)
  logic [7:0]  fires_q, fires_d;
  logic        k_seen_q, k_seen_d;
  logic        aborted_q, aborted_d;

  logic line_is_k, k_long_enough, seg_end, last_pair;

  assign line_is_k     = (line_state_i == LineStateK);
  assign k_long_enough = (k_run_q >= MinKCycles);
  assign seg_end       = (seg_cnt_q == segment_cycles_i - 16'd1);
  // The current pair is the last: enough pairs, and arm_i has fallen. The sum has 4 bits because
  // pairs_q saturates at 7, and 7 + 1 must not wrap to 0. It did on hardware in the original
  // project, where a 15 ms reset gives about 150 pairs, and the chirp never ended.
  assign last_pair     = ({1'b0, pairs_q} + 4'd1 >= {1'b0, min_pairs_i}) && !arm_i;

  assign tx_valid_o = (state_q == StCmd) || (state_q == StKj);
  assign tx_last_o  = (state_q == StKj) && phase_j_q && seg_end && last_pair;
  assign busy_o     = (state_q != StIdle);

  always_comb begin
    if (state_q == StCmd) begin
      tx_data_o = TxCmdNoPid;
    end else begin
      tx_data_o = phase_j_q ? 8'hff : 8'h00;
    end
  end

  always_comb begin
    state_d   = state_q;
    k_run_d   = k_run_q;
    seg_cnt_d = seg_cnt_q;
    phase_j_d = phase_j_q;
    pairs_d   = pairs_q;
    fires_d   = fires_q;
    k_seen_d  = k_seen_q;
    aborted_d = aborted_q;

    if (arm_i && !arm_q) begin
      k_seen_d  = 1'b0;
      aborted_d = 1'b0;
    end

    unique case (state_q)
      // Measuring the device's chirp, whose end starts ours if arm_i is high
      StIdle: begin
        if (line_is_k) begin
          if (k_run_q != 16'hffff) begin
            k_run_d = k_run_q + 16'd1;
          end
          if (k_long_enough) begin
            k_seen_d = 1'b1;
          end
        end else begin
          k_run_d = '0;
          // The device's chirp has ended: start ours.
          if (arm_i && k_long_enough) begin
            state_d   = StCmd;
            fires_d   = fires_q + 8'd1;
            seg_cnt_d = '0;
            phase_j_d = 1'b0;
            pairs_d   = '0;
          end
        end
      end

      // Offering the TXCMD
      StCmd: begin
        if (tx_ack_i) begin
          state_d = StKj;
        end
      end

      // Sending K and J
      StKj: begin
        if (tx_abort_i) begin
          aborted_d = 1'b1;
          state_d   = StIdle;
        end else if (tx_ack_i) begin
          if (seg_end) begin
            seg_cnt_d = '0;
            phase_j_d = !phase_j_q;
            if (phase_j_q) begin
              if (pairs_q != 3'd7) begin
                pairs_d = pairs_q + 3'd1;
              end
              if (last_pair) begin
                state_d = StWait;
              end
            end
          end else begin
            seg_cnt_d = seg_cnt_q + 16'd1;
          end
        end
      end

      // The last byte is taken, and STP follows
      StWait: begin
        if (tx_done_i || tx_abort_i) begin
          state_d = StIdle;
        end
      end

      default: state_d = StIdle;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q   <= StIdle;
      arm_q     <= 1'b0;
      k_run_q   <= '0;
      seg_cnt_q <= '0;
      phase_j_q <= 1'b0;
      pairs_q   <= '0;
      fires_q   <= '0;
      k_seen_q  <= 1'b0;
      aborted_q <= 1'b0;
    end else begin
      state_q   <= state_d;
      arm_q     <= arm_i;
      k_run_q   <= k_run_d;
      seg_cnt_q <= seg_cnt_d;
      phase_j_q <= phase_j_d;
      pairs_q   <= pairs_d;
      fires_q   <= fires_d;
      k_seen_q  <= k_seen_d;
      aborted_q <= aborted_d;
    end
  end

  assign fires_o   = fires_q;
  assign k_seen_o  = k_seen_q;
  assign aborted_o = aborted_q;

  // With 0, any line state would be a device's chirp.
  `ASSERT_INIT(MinKCyclesNotZero_A, MinKCycles != '0)

endmodule
