// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// The client side of UTMI+ for one port: shares the transmitter between the port's sources of
// packets, keeps the gaps between packets, and finds the end of each packet on the line.
//
// A source offers a packet a byte at a time with the identifier first, holds src_valid_i from the
// first byte to the last, and gets src_done_o when the packet is off the line, or src_abort_o if
// it was not sent whole. The next source is chosen between packets. In the raw OpMode, for the
// chirp, there are no gaps and no end of packet.
//
// The end of a packet is known from the line at full and low speed, where it takes long and the
// PHY gives SE0 and then the idle state. At high speed it is a fixed time after the last byte.

`include "prim_assert.sv"

module usb_ehci_link
  import usb_ehci_pkg::*;
#(
  // Cycles from the end of a packet, as seen here, to the start of the next. The packet reaches the
  // PHY 2 cycles later, and the ULPI bus one more.
  // High speed after our own packet: USB 2.0 asks for 88 to 192 bit times on the line, for which
  // ULPI 1.1 table 10 has 15 to 24 cycles between STP and the next TXCMD.
  parameter logic [7:0] HighTxGap = 8'd16,
  // High speed after a received packet: 8 to 192 bit times, in the same table 1 to 14 cycles.
  parameter logic [7:0] HighRxGap = 8'd4,
  // Full and low speed: 2 to 6.5 bit times, of 5 and 40 cycles (USB 2.0 section 7.1.18.1)
  parameter logic [7:0] FullGap   = 8'd10,
  // Low speed is 5 bit times: if a device takes a token for a data packet, its ACK must start
  // before our data, or the two collide. A V-USB device's started up to 2.64 us (158 cycles) later.
  parameter logic [7:0] LowGap    = 8'd200,
  // The longest wait for the line, for the start of a packet or for its end. Then it is aborted.
  parameter logic [12:0] MaxLineWait = 13'd4096
) (
  input  logic            clk_i,
  input  logic            rst_ni,

  // Sources: 0 is port control (the chirp), 1 the SOFs and 2 the transactions.
  input  logic [2:0]      src_valid_i,
  input  logic [2:0][7:0] src_data_i,
  input  logic [2:0]      src_last_i,
  output logic [2:0]      src_ack_o,
  output logic [2:0]      src_done_o,
  output logic [2:0]      src_abort_o,
  output logic            busy_o,        // a packet is on its way
  // For transactions that several ports send together: a packet of source 2 could start, and it
  // must still wait
  output logic            ready_o,
  input  logic            hold_i,
  // The transaction is one for a low-speed device behind a full-speed hub. High from before its
  // first packet until its answer has come.
  input  logic            low_on_full_i,

  // Received packets, without what comes in while we send
  output logic            rx_active_o,
  output logic            rx_valid_o,
  output logic [7:0]      rx_data_o,
  output logic            rx_end_o,   // pulse after rx_active_o falls
  output logic            rx_err_o,   // with rx_end_o: the PHY reported an error in the packet
  output logic            rx_busy_o,  // something is on the line that we didn't send

  // UTMI+: the control signals from port control, which pass through, and the PHY
  input  utmi_req_t       utmi_ctrl_i,
  output utmi_req_t       utmi_req_o,
  input  utmi_rsp_t       utmi_rsp_i
);

  // Cycles after a high-speed packet in which tx_lost may still come for its last byte: the byte
  // is on the ULPI bus a cycle after it was taken, for two cycles if the PHY stuffs a bit, and
  // tx_lost is a register.
  localparam logic [12:0] HighEndWait = 13'd2;

  typedef enum logic [2:0] {
    StIdle,
    StSend,
    StHighEnd,
    StWaitSe0,
    StWaitIdle
  } state_e;

  state_e      state_q, state_d;
  logic [1:0]  owner_q, owner_d;    // the source whose packet is being sent
  logic [1:0]  pick;                // the source to go next
  logic [7:0]  gap_q, gap_d;        // cycles since the last packet (saturating)
  logic        gap_tx_q, gap_tx_d;  // and whether it was ours
  logic        gap_low_q, gap_low_d;  // and at low speed
  logic [12:0] wait_q, wait_d;      // cycles waiting for the line
  logic        rx_drop_q, rx_drop_d;
  logic        rx_active_q;
  logic        rx_err_q, rx_err_d;

  xcvr_select_e xcvr_select;
  logic raw, high, low, line_idle, last_taken, wait_end, gap_ok;
  logic src_done, src_abort;

  // The SOFs stay at full speed, also while a transaction waits for one.
  always_comb begin
    xcvr_select = utmi_ctrl_i.xcvr_select;
    if (low_on_full_i && xcvr_select == XcvrFull &&
        ((state_q == StIdle) ? !src_valid_i[1] : (owner_q == 2'd2))) begin
      xcvr_select = XcvrLowOnFull;
    end
  end

  assign raw  = (utmi_ctrl_i.op_mode == OpModeRaw);
  assign high = (xcvr_select == XcvrHigh);
  assign low  = (xcvr_select == XcvrLow) || (xcvr_select == XcvrLowOnFull);
  // J of a low-speed bus is K in LineState.
  assign line_idle = (utmi_rsp_i.line_state ==
                      ((xcvr_select == XcvrLow) ? LineStateK : LineStateJ));

  //////////
  // Gaps //
  //////////

  logic       bus_event;
  logic [7:0] gap_min;

  // A full- or low-speed bus is idle from the J after the SE0.
  assign bus_event = (state_q != StIdle && state_q != StHighEnd) || utmi_rsp_i.rx_active ||
                     (!high && !line_idle);

  always_comb begin
    gap_d     = gap_q;
    gap_tx_d  = gap_tx_q;
    gap_low_d = gap_low_q;
    if (bus_event) begin
      gap_d     = '0;
      gap_tx_d  = (state_q != StIdle) || rx_drop_d;
      gap_low_d = low;
    end else if (gap_q != '1) begin
      gap_d = gap_q + 8'd1;
    end
  end

  always_comb begin
    if (low || gap_low_q) begin
      gap_min = LowGap;
    end else if (!high) begin
      gap_min = FullGap;
    end else begin
      gap_min = gap_tx_q ? HighTxGap : HighRxGap;
    end
  end

  assign gap_ok = raw || (!bus_event && gap_q >= gap_min);

  //////////////
  // Transmit //
  //////////////

  always_comb begin
    pick = 2'd2;
    if (src_valid_i[0]) begin
      pick = 2'd0;
    end else if (src_valid_i[1]) begin
      pick = 2'd1;
    end
  end

  always_comb begin
    utmi_req_o             = utmi_ctrl_i;
    utmi_req_o.xcvr_select = xcvr_select;
    utmi_req_o.tx_valid    = (state_q == StSend) && src_valid_i[owner_q];
    utmi_req_o.tx_data     = src_data_i[owner_q];
  end

  always_comb begin
    src_ack_o            = '0;
    src_done_o           = '0;
    src_abort_o          = '0;
    src_ack_o[owner_q]   = utmi_req_o.tx_valid && utmi_rsp_i.tx_ready;
    src_done_o[owner_q]  = src_done;
    src_abort_o[owner_q] = src_abort;
  end

  assign last_taken = src_ack_o[owner_q] && src_last_i[owner_q];
  assign wait_end   = (wait_q == MaxLineWait);
  assign busy_o     = (state_q != StIdle);
  assign ready_o    = (state_q == StIdle) && src_valid_i[2] && (pick == 2'd2) && gap_ok;

  always_comb begin
    state_d   = state_q;
    owner_d   = owner_q;
    wait_d    = '0;
    src_done  = 1'b0;
    src_abort = 1'b0;

    unique case (state_q)
      // No packet of ours: one that is offered waits for the gap
      StIdle: begin
        if (src_valid_i != '0) begin
          owner_d = pick;
          wait_d  = wait_q + 13'd1;
          if (gap_ok && !(hold_i && pick == 2'd2)) begin
            wait_d  = '0;
            state_d = StSend;
          end else if (wait_end) begin
            src_abort = 1'b1;
            wait_d    = '0;
          end
        end
      end

      // Sending the bytes
      StSend: begin
        if (!src_valid_i[owner_q]) begin
          // The source gives up, as port control does when the port's power goes off.
          src_abort = 1'b1;
          state_d   = StIdle;
        end else if (last_taken) begin
          state_d = (high || raw) ? StHighEnd : StWaitSe0;
        end
      end

      // The end of a packet at high speed, or of a chirp. The adapter has the last byte, but the
      // PHY can still break it off.
      StHighEnd: begin
        wait_d = wait_q + 13'd1;
        if (wait_q == HighEndWait) begin
          src_done = 1'b1;
          wait_d   = '0;
          state_d  = StIdle;
        end
      end

      // The end of a packet at full or low speed: SE0 for two bit times, when the PHY has sent the
      // bytes that it still has, and then the idle state
      StWaitSe0: begin
        wait_d = wait_q + 13'd1;
        if (utmi_rsp_i.line_state == LineStateSe0) begin
          state_d = StWaitIdle;
        end
      end

      StWaitIdle: begin
        wait_d = wait_q + 13'd1;
        if (line_idle) begin
          src_done = 1'b1;
          wait_d   = '0;
          state_d  = StIdle;
        end
      end

      default: state_d = StIdle;
    endcase

    if (state_q != StIdle && (utmi_rsp_i.tx_lost || wait_end)) begin
      src_done  = 1'b0;
      src_abort = 1'b1;
      wait_d    = '0;
      state_d   = StIdle;
    end
  end

  /////////////
  // Receive //
  /////////////

  // What the PHY receives while we send is our own packet or a collision. It is dropped to its end.
  assign rx_drop_d   = utmi_rsp_i.rx_active && (rx_drop_q || state_q != StIdle);
  assign rx_active_o = utmi_rsp_i.rx_active && !rx_drop_d;
  assign rx_valid_o  = utmi_rsp_i.rx_valid && rx_active_o;
  assign rx_data_o   = utmi_rsp_i.rx_data;
  assign rx_end_o    = rx_active_q && !rx_active_o;
  assign rx_err_o    = rx_err_q;
  assign rx_err_d    = rx_active_o && ((rx_active_q && rx_err_q) || utmi_rsp_i.rx_error);
  assign rx_busy_o   = (state_q == StIdle) && (rx_active_o || (!high && !line_idle));

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q     <= StIdle;
      owner_q     <= '0;
      gap_q       <= '0;
      gap_tx_q    <= 1'b0;
      gap_low_q   <= 1'b0;
      wait_q      <= '0;
      rx_drop_q   <= 1'b0;
      rx_active_q <= 1'b0;
      rx_err_q    <= 1'b0;
    end else begin
      state_q     <= state_d;
      owner_q     <= owner_d;
      gap_q       <= gap_d;
      gap_tx_q    <= gap_tx_d;
      gap_low_q   <= gap_low_d;
      wait_q      <= wait_d;
      rx_drop_q   <= rx_drop_d;
      rx_active_q <= rx_active_o;
      rx_err_q    <= rx_err_d;
    end
  end

  // A longer gap would never be reached.
  `ASSERT_INIT(GapsFit_A, HighTxGap != '1 && HighRxGap != '1 && FullGap != '1 && LowGap != '1)
  // With a shorter wait, a packet would be aborted in its gap, or in the bytes that the PHY still
  // has at low speed.
  `ASSERT_INIT(MaxLineWaitMin_A, MaxLineWait > 13'd1000)

  logic unused_bits;
  assign unused_bits = ^{utmi_ctrl_i.tx_valid, utmi_ctrl_i.tx_data, utmi_rsp_i.host_disconnect,
                         utmi_rsp_i.vbus_valid, utmi_rsp_i.serial_rx_dp, utmi_rsp_i.serial_rx_dm,
                         utmi_rsp_i.serial_rx_d};

endmodule
