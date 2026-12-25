// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Transmitter of the full- and low-speed PHY: sends the bytes of a UTMI+ packet as bits on D+ and
// D-, with the SYNC, bit stuffing, NRZI coding and the end of packet.
//
// It has the client's side of UTMI+ as a ULPI PHY does it:
// - tx_ready_o is high in the cycle whose rising edge takes the byte, and the packet ends after the
//   last byte taken before tx_valid_i falls.
// - A start of frame on a low-speed port is sent as the keep-alive, which is only an end of packet.
// - With XcvrLowOnFull each packet has the preamble in front, at full speed, for the hub.
// - In OpModeRaw a bit is a level, 1 for J and 0 for K, and there is nothing else on the line.
//
// The speed and mode are taken at the start of a packet, and hold until its end.

`include "prim_assert.sv"

module usb_ehci_fsls_tx
  import usb_ehci_pkg::*;
#(
  parameter int unsigned FullBitCycles = 5,  // cycles of clk_i in a bit at full speed
  parameter int unsigned LowBitCycles  = 40
) (
  input  logic         clk_i,
  input  logic         rst_ni,

  // Ends a packet at once, and takes the client's bytes without sending them
  input  logic         stop_i,

  // UTMI+
  input  xcvr_select_e xcvr_select_i,
  input  op_mode_e     op_mode_i,
  input  logic         tx_valid_i,
  input  logic [7:0]   tx_data_i,
  output logic         tx_ready_o,

  // The line. These are not free of glitches.
  output logic         busy_o,
  output logic         oe_o,
  output logic         dp_o,
  output logic         dn_o
);

  localparam int unsigned DivWidth = $clog2(LowBitCycles);
  localparam logic [7:0] SyncByte = 8'h80;  // the first bit sent is bit 0
  localparam logic [2:0] StuffAfter = 3'd6;  // ones
  // Bits of J between the preamble and the low-speed packet, in which the hub turns its low-speed
  // ports on: at least 4 (USB 2.0 section 8.6.5).
  localparam logic [2:0] PreambleGap = 3'd5;

  typedef enum logic [3:0] {
    StIdle,
    StTakeLine,  // J for one bit, so that the first edge is one between two driven levels
    StPreSync,
    StPrePid,
    StPreGap,
    StSync,
    StData,
    StSe0,
    StEopJ,
    StDrop,      // the bytes of a start of frame at low speed
    StRaw
  } state_e;

  state_e              state_q, state_d;
  xcvr_select_e        xcvr_q, xcvr_d;
  logic [DivWidth-1:0] div_q, div_d;      // cycles left of the current bit
  logic [2:0]          bits_q, bits_d;    // bits left after the current one
  logic [6:0]          shift_q, shift_d;  // these bits
  logic [2:0]          ones_q, ones_d;    // since the last 0
  logic [1:0]          line_q, line_d;    // LineState, with the J and K of full speed

  logic       bit_end, byte_end, stuff, low_rate;
  logic       send_en, send_bit, load_en, raw_load;
  logic [7:0] load_data;

  assign bit_end  = (div_q == '0);
  assign stuff    = (ones_q == StuffAfter);
  assign byte_end = bit_end && (bits_q == '0) && !stuff;

  // The preamble is at full speed.
  assign low_rate = (xcvr_d == XcvrLow || xcvr_d == XcvrLowOnFull) &&
                    !(state_d inside {StTakeLine, StPreSync, StPrePid, StPreGap});

  always_comb begin
    state_d    = state_q;
    xcvr_d     = xcvr_q;
    bits_d     = bits_q;
    shift_d    = shift_q;
    ones_d     = ones_q;
    line_d     = line_q;
    load_en    = 1'b0;
    load_data  = SyncByte;
    raw_load   = 1'b0;
    send_en    = 1'b0;
    send_bit   = 1'b0;
    tx_ready_o = 1'b0;

    unique case (state_q)
      StIdle: begin
        xcvr_d = xcvr_select_i;
        bits_d = '0;
        ones_d = '0;
        line_d = LineStateJ;
        if (tx_valid_i) begin
          if (op_mode_i == OpModeRaw) begin
            raw_load = 1'b1;
            state_d  = StRaw;
          end else if (xcvr_select_i == XcvrLow && tx_data_i == pid_byte(PidSof)) begin
            state_d = StDrop;
          end else begin
            state_d = StTakeLine;
          end
        end
      end

      StTakeLine: begin
        if (bit_end) begin
          load_en = 1'b1;
          state_d = (xcvr_q == XcvrLowOnFull) ? StPreSync : StSync;
        end
      end

      StPreSync: begin
        if (byte_end) begin
          load_en   = 1'b1;
          load_data = pid_byte(PidPreErr);
          state_d   = StPrePid;
        end
      end

      StPrePid: begin
        if (byte_end) begin
          line_d  = LineStateJ;
          bits_d  = PreambleGap - 3'd1;
          state_d = StPreGap;
        end
      end

      StPreGap: begin
        if (byte_end) begin
          load_en = 1'b1;
          state_d = StSync;
        end else if (bit_end) begin
          bits_d = bits_q - 3'd1;
        end
      end

      // A stuffed bit can also be the last before the end of the packet.
      StSync, StData: begin
        if (byte_end) begin
          tx_ready_o = 1'b1;
          load_en    = tx_valid_i;
          load_data  = tx_data_i;
          state_d    = StData;
          if (!tx_valid_i) begin
            line_d  = LineStateSe0;
            bits_d  = 3'd1;
            state_d = StSe0;
          end
        end
      end

      StSe0: begin
        if (bit_end) begin
          bits_d = bits_q - 3'd1;
          if (bits_q == '0) begin
            line_d  = LineStateJ;
            bits_d  = '0;
            state_d = StEopJ;
          end
        end
      end

      StEopJ: begin
        if (bit_end) begin
          state_d = StIdle;
        end
      end

      StDrop: begin
        tx_ready_o = 1'b1;
        if (!tx_valid_i) begin
          line_d  = LineStateSe0;
          bits_d  = 3'd1;
          state_d = StSe0;
        end
      end

      StRaw: begin
        if (bit_end) begin
          if (bits_q != '0) begin
            line_d  = shift_q[0] ? LineStateJ : LineStateK;
            shift_d = shift_q >> 1;
            bits_d  = bits_q - 3'd1;
          end else if (tx_valid_i) begin
            raw_load = 1'b1;
          end else begin
            state_d = StIdle;
          end
        end
      end

      default: state_d = StIdle;
    endcase

    if (raw_load) begin
      tx_ready_o = 1'b1;
      line_d     = tx_data_i[0] ? LineStateJ : LineStateK;
      shift_d    = tx_data_i[7:1];
      bits_d     = 3'd7;
    end

    // The next bit: of the byte, the first of a new one, or a stuffed 0
    if (load_en) begin
      send_en  = 1'b1;
      send_bit = load_data[0];
      shift_d  = load_data[7:1];
      bits_d   = 3'd7;
    end else if (state_q inside {StPreSync, StPrePid, StSync, StData} && bit_end && !byte_end) begin
      send_en = 1'b1;
      if (!stuff) begin
        send_bit = shift_q[0];
        shift_d  = shift_q >> 1;
        bits_d   = bits_q - 3'd1;
      end
    end
    // NRZI: a 0 is a change
    if (send_en) begin
      ones_d = send_bit ? ones_q + 3'd1 : '0;
      line_d = send_bit ? line_q : ~line_q;
    end

    if (stop_i) begin
      state_d    = StIdle;
      tx_ready_o = 1'b1;
    end
  end

  always_comb begin
    div_d = div_q - DivWidth'(1);
    if (state_q == StIdle || state_q == StDrop || bit_end) begin
      div_d = low_rate ? DivWidth'(LowBitCycles - 1) : DivWidth'(FullBitCycles - 1);
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= StIdle;
      xcvr_q  <= XcvrFull;
      div_q   <= '0;
      bits_q  <= '0;
      shift_q <= '0;
      ones_q  <= '0;
      line_q  <= LineStateJ;
    end else begin
      state_q <= state_d;
      xcvr_q  <= xcvr_d;
      div_q   <= div_d;
      bits_q  <= bits_d;
      shift_q <= shift_d;
      ones_q  <= ones_d;
      line_q  <= line_d;
    end
  end

  // The J and K of a low-speed port are the other way round. LineState is {D-, D+}.
  assign busy_o       = (state_q != StIdle);
  assign oe_o         = busy_o && (state_q != StDrop);
  assign {dn_o, dp_o} = (xcvr_q == XcvrLow) ? {line_q[0], line_q[1]} : line_q;

endmodule
