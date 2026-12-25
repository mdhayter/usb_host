// Copyright lowRISC contributors (OpenTitan project).
// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
// Copyright Luke Valenty (TinyFPGA project, https://github.com/tinyfpga/TinyFPGA-Bootloader).
//
// Receiver of the full- and low-speed PHY: finds the packets on D+ and D- and gives their bytes as
// UTMI+ does, without SYNC, stuffed bits and the end of packet. It also gives LineState.
//
// D+ and D- come without a differential receiver, so around an edge they can both be seen low or
// high for a moment: up to 14 ns at full speed and 210 ns at low speed (USB 2.0 section 7.1.4.1),
// and the pads may add to it. So a new state of the pair counts only when enough samples in a row
// have it: two for J and K and three for the others on a full-speed bus, and LowSettle on a
// low-speed one. This delays the edges, but hardly changes the times between them.
//
// Each edge starts the bit time again, and the bit is sampled in its middle.
//
// A packet with an error, a missing stuffed bit or both lines high, is received to its end, so that
// the client doesn't send into it: rx_error_o is high until then. The end is an SE0, or a J for so
// long that no packet has it. One bit more than whole bytes is allowed, as hubs can add it (section
// 7.1.9.1). More are an error, in the last cycle of rx_active_o.
//
// Bits that go on without a SYNC are received as a packet with an error too: a device that began
// while we sent, and still sends, must be seen as a babbler at the end of the frame.
//
// Copied (and modified) from hw/ip/usbdev/rtl/usb_fs_rx.sv in Pavona: the finding of SYNC, NRZI and
// the bit unstuffing. The rest is new, among it the two speeds.

`include "prim_assert.sv"

module usb_ehci_fsls_rx
  import usb_ehci_pkg::*;
#(
  parameter int unsigned FullBitCycles = 5,   // cycles of clk_i in a bit at full speed
  parameter int unsigned LowBitCycles  = 40,
  parameter int unsigned LowSettle     = 14   // samples
) (
  input  logic         clk_i,
  input  logic         rst_ni,

  input  xcvr_select_e xcvr_select_i,
  input  logic         mute_i,         // receive no packets, for while we send

  // The line, synchronous
  input  logic         dp_i,
  input  logic         dn_i,

  // UTMI+
  output logic [1:0]   line_state_o,
  output logic [7:0]   rx_data_o,
  output logic         rx_valid_o,
  output logic         rx_active_o,
  output logic         rx_error_o
);

  localparam int unsigned DivWidth = $clog2(LowBitCycles);
  localparam int unsigned SettleWidth = $clog2(LowSettle);
  localparam logic [2:0] StuffAfter = 3'd6;  // ones
  localparam logic [2:0] IdleBits = 3'd7;    // a longer level than in any packet, less one
  // Without a SYNC: longer than the first bits of an idle line and a SYNC together, 7 and 8
  localparam logic [4:0] NoSyncBits = 5'd20;

  typedef enum logic [1:0] {
    StIdle,
    StData,
    StError
  } state_e;

  ///////////////////////
  // State of the line //
  ///////////////////////

  logic                   low_rate;
  logic [1:0]             pair_q;             // the last sample
  logic [SettleWidth-1:0] same_q, same_d;     // samples before it that were the same
  logic [SettleWidth-1:0] same_min;
  logic [1:0]             line_q, line_d;     // LineState
  logic                   settled;

  assign low_rate = (xcvr_select_i == XcvrLow) || (xcvr_select_i == XcvrLowOnFull);

  always_comb begin
    if (xcvr_select_i == XcvrLow) begin
      same_min = SettleWidth'(LowSettle - 2);
    end else begin
      same_min = (pair_q inside {LineStateJ, LineStateK}) ? SettleWidth'(0) : SettleWidth'(1);
    end
  end
  assign settled = ({dn_i, dp_i} == pair_q) && (same_q >= same_min);

  always_comb begin
    same_d = '0;
    if ({dn_i, dp_i} == pair_q) begin
      same_d = settled ? same_q : same_q + SettleWidth'(1);
    end
  end

  assign line_d       = settled ? pair_q : line_q;
  assign line_state_o = line_q;

  ////////////////////
  // Clock recovery //
  ////////////////////

  logic [DivWidth-1:0] phase_q, phase_d;  // cycles since the start of the bit
  logic                sample;

  always_comb begin
    phase_d = phase_q + DivWidth'(1);
    if (line_d != line_q ||
        phase_q >= (low_rate ? DivWidth'(LowBitCycles - 1) : DivWidth'(FullBitCycles - 1))) begin
      phase_d = '0;
    end
  end

  assign sample = (phase_q == (low_rate ? DivWidth'(LowBitCycles / 2) :
                                          DivWidth'(FullBitCycles / 2)));

  /////////////
  // Packets //
  /////////////

  state_e           state_q, state_d;
  logic [1:0]       symbol;                  // with the J and K of full speed
  logic [4:0][1:0]  history_q, history_d;    // the last ones, the newest in 0
  logic [2:0]       ones_q, ones_d;
  logic [2:0]       bits_q, bits_d;          // received of the current byte
  logic [4:0]       noise_q, noise_d;        // without a SYNC, since the line was idle or SE0
  logic [7:0]       shift_q, shift_d;
  logic             rx_valid_q, rx_valid_d;
  logic             data_bit, sync_seen;

  // The J and K of a low-speed port are the other way round.
  assign symbol    = (xcvr_select_i == XcvrLow) ? {line_q[0], line_q[1]} : line_q;
  assign data_bit  = (symbol == history_q[0]);  // NRZI
  // The last of the SYNC, as a hub may lose its start
  assign sync_seen = ({history_q, symbol} ==
                      {LineStateK, LineStateJ, LineStateK, LineStateJ, LineStateK, LineStateK});

  always_comb begin
    state_d    = state_q;
    history_d  = history_q;
    ones_d     = ones_q;
    bits_d     = bits_q;
    shift_d    = shift_q;
    noise_d    = noise_q;
    rx_valid_d = 1'b0;
    rx_error_o = (state_q == StError);

    if (sample) begin
      history_d = {history_q[3:0], symbol};

      unique case (state_q)
        // ones_q counts the bits without an edge here
        StIdle: begin
          bits_d = '0;
          ones_d = !data_bit ? '0 : (ones_q == IdleBits) ? IdleBits : ones_q + 3'd1;
          if (symbol == LineStateSe0 || ones_d == IdleBits) begin
            noise_d = '0;
          end else begin
            noise_d = noise_q + 5'd1;
          end
          if (sync_seen) begin
            ones_d  = 3'd1;  // the last bit of the SYNC
            noise_d = '0;
            state_d = StData;
          end else if (noise_q == NoSyncBits) begin
            ones_d  = '0;
            noise_d = '0;
            state_d = StError;
          end
        end

        StData: begin
          ones_d = data_bit ? ones_q + 3'd1 : '0;
          if (symbol == ~LineStateSe0 || (ones_q == StuffAfter && data_bit)) begin
            ones_d  = '0;
            state_d = StError;
          end else if (ones_q != StuffAfter) begin
            shift_d    = {data_bit, shift_q[7:1]};
            bits_d     = bits_q + 3'd1;
            rx_valid_d = (bits_q == 3'd7);
          end
        end

        // ones_q counts the J here. Seven are possible in a packet, eight are not.
        StError: begin
          ones_d = (symbol == LineStateJ) ? ones_q + 3'd1 : '0;
          if (ones_q == IdleBits && symbol == LineStateJ) begin
            state_d = StIdle;
          end
        end

        default: state_d = StIdle;
      endcase
    end

    // The end is taken when it comes, not in the middle of the bit: a hub may have made it short.
    if (symbol == LineStateSe0 && state_q != StIdle) begin
      rx_error_o = (state_q == StError) || (bits_q > 3'd1);
      rx_valid_d = 1'b0;
      state_d    = StIdle;
    end
    if (mute_i) begin
      noise_d = '0;
      state_d = StIdle;
    end
  end

  assign rx_data_o   = shift_q;
  assign rx_valid_o  = rx_valid_q;
  assign rx_active_o = (state_q != StIdle);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      pair_q     <= LineStateSe0;
      same_q     <= '0;
      line_q     <= LineStateSe0;
      phase_q    <= '0;
      state_q    <= StIdle;
      history_q  <= {5{LineStateJ}};
      ones_q     <= '0;
      bits_q     <= '0;
      noise_q    <= '0;
      shift_q    <= '0;
      rx_valid_q <= 1'b0;
    end else begin
      pair_q     <= {dn_i, dp_i};
      same_q     <= same_d;
      line_q     <= line_d;
      phase_q    <= phase_d;
      state_q    <= state_d;
      history_q  <= history_d;
      ones_q     <= ones_d;
      bits_q     <= bits_d;
      noise_q    <= noise_d;
      shift_q    <= shift_d;
      rx_valid_q <= rx_valid_d;
    end
  end

  // The end of a packet at full speed can be as short as one bit.
  `ASSERT_INIT(FullBitCyclesMin_A, FullBitCycles >= 4)
  // A bit must be longer than what is not one.
  `ASSERT_INIT(LowSettleRange_A, LowSettle >= 2 && LowSettle < LowBitCycles / 2)
  `ASSERT(RxValidInPacket_A, rx_valid_o |-> rx_active_o || $past(rx_active_o))

endmodule
