// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Masahiro (https://github.com/masahiro-999).
//
// Frame timer: counts microframes in FRINDEX and sends the port's SOFs.
//
// A high-speed port has an SOF at the start of each microframe, a full-speed one once a frame, and
// a low-speed one a keep-alive then. The SOF's number is not FRINDEX[13:3] but follows it by one
// microframe (EHCI 1.0 sections 2.3.4 and 4.5): it changes when FRINDEX[2:0] goes from 0 to 1, and
// that is where a frame on the bus starts.
//
// Derived from gateware/rtl/usb/usb_sof.v in github.com/elixir-hls/atomvm-tang25k-usb-host at
// ed95c0125da7 (hw/vendor/elixir_hls_usb_host/rtl/usb_sof.v), restyled and changed for usb_ehci.

`include "prim_assert.sv"

module usb_ehci_frame_timer
  import usb_ehci_pkg::*;
#(
  // Length of a microframe: 125 us at 60 MHz
  parameter logic [12:0] UframeCycles = 13'd7500
) (
  input  logic        clk_i,
  input  logic        rst_ni,

  // Microframes are counted while run_i is high, and from its fall to the end of the current one.
  input  logic        run_i,           // USBCMD.RS
  output logic        halted_o,        // the count stands still
  input  logic        frindex_we_i,    // taken only while halted
  input  logic [13:0] frindex_i,
  output logic [13:0] frindex_o,
  output logic        uframe_start_o,  // pulse in the first cycle of a microframe

  // The port
  input  logic        sof_en_i,     // it is enabled and not suspended
  input  usb_speed_e  speed_i,
  // Cycles after this one until the port's next SOF is due, or until the timer halts. 0 while
  // halted
  output logic [15:0] time_left_o,
  output logic        eof2_o,       // pulse: a device that still sends now is a babbler
  output logic [15:0] missed_o,     // SOFs that were due and not sent, or not whole (rolling)

  // To the link
  output logic        tx_valid_o,
  output logic [7:0]  tx_data_o,
  output logic        tx_last_o,
  input  logic        tx_ack_i,
  input  logic        tx_done_i,
  input  logic        tx_abort_i
);

  // EOF2: 64 bit times before the end of a microframe at high speed, and 10 before that of a frame
  // at the others (USB 2.0 table 11-3), which count in bit times of full speed
  localparam logic [12:0] HighEof2 = 13'd8;
  localparam logic [12:0] FullEof2 = 13'd50;

  typedef enum logic [1:0] {
    StIdle,
    StSend,
    StWait
  } state_e;

  state_e      state_q, state_d;
  logic [1:0]  idx_q, idx_d;          // byte of the SOF
  logic        running_q, running_d;
  logic        start_q, start_d;      // first cycle of a microframe
  logic [12:0] cnt_q, cnt_d;          // cycles of this microframe that have passed
  logic [13:0] frindex_q, frindex_d;
  logic [10:0] sof_num_q, sof_num_d;
  logic [15:0] time_left_q, time_left_d;
  logic [15:0] missed_q, missed_d;

  /////////////////
  // Microframes //
  /////////////////

  always_comb begin
    running_d = running_q;
    start_d   = 1'b0;
    cnt_d     = cnt_q;
    frindex_d = frindex_q;
    sof_num_d = sof_num_q;

    if (!running_q) begin
      if (run_i) begin
        running_d = 1'b1;
        start_d   = 1'b1;
        cnt_d     = '0;
      end
      if (frindex_we_i) begin
        frindex_d = frindex_i;
        sof_num_d = frindex_i[13:3];
      end
    end else if (cnt_q == UframeCycles - 13'd1) begin
      running_d = run_i;
      start_d   = run_i;
      cnt_d     = '0;
      frindex_d = frindex_q + 14'd1;
      if (frindex_q[2:0] == 3'd0) begin
        sof_num_d = frindex_q[13:3];
      end
    end else begin
      cnt_d = cnt_q + 13'd1;
    end
  end

  // Whole microframes from the end of this one to the next microframe 1, where a frame starts
  logic [2:0] uframes_left;
  assign uframes_left = -frindex_d[2:0];

  always_comb begin
    time_left_d = '0;
    if (running_d) begin
      time_left_d = 16'(UframeCycles) - 16'd1 - 16'(cnt_d);
      if (speed_i != SpeedHigh && run_i) begin
        time_left_d = time_left_d + 16'(uframes_left) * 16'(UframeCycles);
      end
    end
  end

  // Not at the end of a microframe in which only the timer stops, where a full- or low-speed device
  // may still send.
  assign eof2_o = (speed_i == SpeedHigh) ? (cnt_q == UframeCycles - HighEof2) :
                  (cnt_q == UframeCycles - FullEof2 && frindex_q[2:0] == 3'd0);

  //////////
  // SOFs //
  //////////

  logic sof_due;
  assign sof_due = start_q && sof_en_i && (speed_i == SpeedHigh || frindex_q[2:0] == 3'd1);

  // At low speed the PHY makes the keep-alive, an EOP, from an SOF's identifier.
  assign tx_valid_o = (state_q == StSend);
  assign tx_last_o  = (idx_q == 2'd2) || (speed_i == SpeedLow);

  always_comb begin
    unique case (idx_q)
      2'd0:    tx_data_o = pid_byte(PidSof);
      2'd1:    tx_data_o = sof_num_q[7:0];
      default: tx_data_o = {crc5_token(sof_num_q), sof_num_q[10:8]};
    endcase
  end

  always_comb begin
    state_d  = state_q;
    idx_d    = idx_q;
    missed_d = missed_q;

    unique case (state_q)
      // Between SOFs
      StIdle: begin
        idx_d = '0;
        if (sof_due) begin
          state_d = StSend;
        end
      end

      // Offering the bytes, until the last is taken
      StSend: begin
        if (tx_ack_i) begin
          idx_d = idx_q + 2'd1;
          if (tx_last_o) begin
            state_d = StWait;
          end
        end
      end

      // Waiting until the packet is off the line
      StWait: begin
        if (tx_done_i) begin
          state_d = StIdle;
        end
      end

      default: state_d = StIdle;
    endcase

    // An aborted SOF is not sent again: it would be late, and a device doesn't need every one.
    if (state_q != StIdle) begin
      missed_d = missed_q + 16'(tx_abort_i) + 16'(sof_due);
      if (tx_abort_i) begin
        state_d = StIdle;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q     <= StIdle;
      idx_q       <= '0;
      running_q   <= 1'b0;
      start_q     <= 1'b0;
      cnt_q       <= '0;
      frindex_q   <= '0;
      sof_num_q   <= '0;
      time_left_q <= '0;
      missed_q    <= '0;
    end else begin
      state_q     <= state_d;
      idx_q       <= idx_d;
      running_q   <= running_d;
      start_q     <= start_d;
      cnt_q       <= cnt_d;
      frindex_q   <= frindex_d;
      sof_num_q   <= sof_num_d;
      time_left_q <= time_left_d;
      missed_q    <= missed_d;
    end
  end

  assign halted_o       = !running_q;
  assign frindex_o      = frindex_q;
  assign uframe_start_o = start_q;
  assign time_left_o    = time_left_q;
  assign missed_o       = missed_q;

  // Room for an SOF and the bus' turnarounds at high speed
  `ASSERT_INIT(UframeCyclesMin_A, UframeCycles >= 13'd1000)

endmodule
