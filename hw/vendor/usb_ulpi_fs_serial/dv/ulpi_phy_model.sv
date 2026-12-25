// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Behavioural model of a ULPI PHY (TI TUSB1210) for testing usb_ulpi_fs_serial.
//
// Modelled, from the TUSB1210 datasheet (SLLSE09J) and ULPI 1.1:
// - Output clock mode power-up (TUSB1210 Table 7-1): bus undriven while RESETB is low (DIR
//   pulled up); after RESETB, DIR high and DATA driven low with no clock until the PLL locks;
//   then the clock runs and DIR falls.
// - Immediate registers 0x00-0x18 with their reset values and SET/CLR aliases, register writes
//   and reads with the NXT/DIR timing of ULPI Figures 21 and 22, and a TX CMD aborted by an RX
//   CMD (ULPI 3.8.3) when the test asks for one.
// - RX CMDs (ULPI 3.8.1.3) on every LineState change and on VBUS events enabled in
//   USB_INT_EN_RISE/FALL, always with the current values, back to back while changes keep
//   coming, and ahead of register accesses.
// - USB_INT_STS, USB_INT_LATCH (cleared when read and on serial-mode entry; an event in the
//   cycle the latch is read goes in the read data instead).
// - 6-pin FS/LS serial mode (TUSB1210 Table 7-3), entered by writing IFC_CTRL bit 0 and left on
//   STP with the clock running (ULPI Figures 52 and 54); INT on an enabled event in serial mode.
// - A simple USB line: the link's transmitter, the other end driving the line (a host, or for
//   a link in the host role a device, idle J from its pull-up on D+ for full speed or D- for
//   low speed), and the PHY's own pull-up as ULPI Table 41 sets it: TermSelect with the
//   pulldowns off, on D+ (XcvrSelect FS) or D- (LS). The line is SE0 when nothing drives it or
//   pulls it up (the host's pulldowns). XcvrSelect is shown on xcvr_ls_o; edge rates aren't
//   modelled.
// - CPEN, high with OTG_CTRL DrvVbus and DrvVbusExternal both set (TUSB1210 7.5.11).
// Not modelled: USB packets in synchronous mode (the PHY's receiver passing host packets to the
// link), the FUNC_CTRL Reset bit, low power mode, extended registers, ID and carkit. VBUS has a
// single threshold: SessValid and VbusValid change together, SessEnd is their inverse.
// Assumed (the datasheet gives no figure): DIR falls StartCycles clock cycles after the clock
// starts, and a LineState change while in serial mode is reported by an RX CMD after the exit.

`timescale 1ns / 1ps

module ulpi_phy_model
  import usb_ulpi_pkg::*;
  import ulpi_tusb1210_model_pkg::*;
#(
  parameter int unsigned LockCycles  = 100, // RESETB high to PLL locked, in clock periods
  parameter int unsigned StartCycles = 4,   // clock cycles from the clock starting to DIR low
  parameter realtime     ClkPeriod   = 16.667ns,
  parameter int unsigned RxDelay     = 0    // serial-mode RX_DP/RX_DM/RX_RCV lag, in clock periods
) (
  input  logic       resetb_i,
  output logic       clk_o,
  input  logic [7:0] data_i,      // the resolved bus
  output logic [7:0] data_o,
  output logic [7:0] data_oe_o,
  output logic       dir_o,
  output logic       nxt_o,
  input  logic       stp_i,

  // Test controls
  input  logic       sess_valid_i,     // VBUS above the session-valid threshold
  input  logic       host_en_i,        // the host drives the line
  input  logic       host_dp_i,
  input  logic       host_dm_i,
  input  logic       dev_attach_i,     // a full-speed device's pull-up: the idle line is J
  input  logic       dev_ls_attach_i,  // a low-speed device's pull-up, on D-
  input  logic       suppress_rxcmd_i, // drop all RX CMDs (to test polling)
  input  logic       no_clock_i,       // the PLL never locks: no clock after RESETB
  input  logic       clock_stop_i,     // the clock stops (while high)
  input  logic       force_int_i,      // raise INT in serial mode
  input  int         abort_req_i,      // total TX CMDs to abort with an RX CMD so far

  output logic       line_dp_o,
  output logic       line_dm_o,
  output logic       serial_o,
  output logic       cpen_o,           // the external VBUS supply's enable
  output logic       xcvr_ls_o,        // FUNC_CTRL XcvrSelect is LS
  output int         aborts_o,         // TX CMDs aborted as the test asked
  output int         rx_aborts_o,      // TX CMDs aborted by a real RX CMD
  output int         rxcmds_o,         // RX CMDs sent
  output int         errors_o,
  output int         entries_o         // times serial mode was entered
);

  // Clock: off until the PLL locks after RESETB rises; never, if the test says it doesn't lock.
  logic clk_en;
  initial clk_en = 1'b0;
  always begin
    wait (resetb_i);
    #(LockCycles * ClkPeriod);
    if (resetb_i && !no_clock_i) clk_en = 1'b1;
    wait (!resetb_i);
    clk_en = 1'b0;
  end

  initial clk_o = 1'b0;
  always begin
    if (clk_en && !clock_stop_i) begin
      #(ClkPeriod / 2) clk_o = 1'b1;
      #(ClkPeriod / 2) clk_o = 1'b0;
    end else begin
      @(clk_en or clock_stop_i);
    end
  end

  typedef enum logic [3:0] {
    MStart, MIdle, MWrNxt, MWrData, MWrStp, MRdTurn, MRdData, MRdEnd, MRxTurn, MRxData,
    MSerEnter, MSer, MSerExit
  } m_state_e;

  m_state_e   state_q, state_d;
  // Indexed by address over the whole immediate space; only the RW registers are used.
  logic [7:0] regs_q [64];
  logic [7:0] regs_d [64];
  logic [7:0] latch_q, latch_d;
  logic [5:0] addr_q, addr_d, base;
  logic [7:0] wdata_q, wdata_d;
  logic [7:0] data_q, data_d, oe_q, oe_d;
  logic       dir_q, dir_d, nxt_q, nxt_d;
  logic       int_q, int_d, serial_q, serial_d;
  logic [4:0] vbus_sig_q, vbus_sig_d;   // the USB_INT_STS signals last cycle
  logic       vbus_evt_q, vbus_evt_d;   // an enabled VBUS event waiting for an RX CMD
  logic [1:0] ls_sent_q, ls_sent_d;     // LineState as last sent in an RX CMD
  int         start_cnt_q, start_cnt_d;
  int         aborts_q = 0, aborts_d, rx_aborts_q = 0, rx_aborts_d;
  int         entries_q = 0, entries_d, rxcmds_q = 0, rxcmds_d, errors_q = 0;
  logic       err_not_idle, err_no_stp, err_line;

  // The line, and the serial-mode outputs (asynchronous, as in the PHY).
  logic pullup_on, pullup_dp, pullup_dm, tx_en, tx_dat, tx_se0;
  logic [1:0] linestate;
  assign xcvr_ls_o = regs_q[FUNC_CTRL][FUNC_CTRL_XCVRSELECT +: 2] == XCVRSELECT_LS;
  assign pullup_on = regs_q[FUNC_CTRL][FUNC_CTRL_TERMSELECT] &&
                     !regs_q[OTG_CTRL][OTG_CTRL_DPPULLDOWN];
  assign pullup_dp = pullup_on && !xcvr_ls_o;
  assign pullup_dm = pullup_on && xcvr_ls_o;
  assign tx_en     = serial_q && data_i[0];
  assign tx_dat    = data_i[1];
  assign tx_se0    = data_i[2];
  assign line_dp_o = tx_en ? (!tx_se0 && tx_dat)  :
                     (host_en_i ? host_dp_i : (pullup_dp || dev_attach_i));
  assign line_dm_o = tx_en ? (!tx_se0 && !tx_dat) :
                     (host_en_i ? host_dm_i : (pullup_dm || dev_ls_attach_i));
  assign linestate = {line_dm_o, line_dp_o};

  // The receivers see the line, the link's transmit included, RxDelay clock periods late (the
  // pads and the PHY on the board).
  logic [1:0] rx_line;
  if (RxDelay == 0) begin : gen_rx_now
    assign rx_line = {line_dp_o, line_dm_o};
  end else begin : gen_rx_delay
    logic [1:0] rx_pipe [RxDelay];
    always_ff @(posedge clk_o) begin
      rx_pipe[0] <= {line_dp_o, line_dm_o};
      for (int i = 1; i < RxDelay; i++) rx_pipe[i] <= rx_pipe[i-1];
    end
    assign rx_line = rx_pipe[RxDelay-1];
  end

  // Serial mode: DATA3 INT, DATA4 RX_DP, DATA5 RX_DM, DATA6 RX_RCV, DATA7 low. While RESETB is
  // low the PHY doesn't drive the bus.
  assign data_o    = serial_q ? {1'b0, rx_line[1], rx_line[0], rx_line[1], int_q || force_int_i,
                                 3'b000}
                              : data_q;
  assign data_oe_o = !resetb_i ? 8'h00 : (serial_q ? 8'hF8 : oe_q);
  assign dir_o     = dir_q;
  assign nxt_o     = nxt_q;
  assign serial_o  = serial_q;
  assign cpen_o    = regs_q[OTG_CTRL][OTG_CTRL_DRVVBUS] &&
                     regs_q[OTG_CTRL][OTG_CTRL_DRVVBUSEXTERNAL];
  assign aborts_o    = aborts_q;
  assign rx_aborts_o = rx_aborts_q;
  assign rxcmds_o    = rxcmds_q;
  assign errors_o  = errors_q;
  assign entries_o = entries_q;

  // USB_INT_STS signals: IdGnd 0, SessEnd, SessValid, VbusValid (one VBUS threshold),
  // HostDisconnect 0 (device mode).
  logic [4:0] vbus_sig;
  assign vbus_sig = {1'b0, !sess_valid_i, sess_valid_i, sess_valid_i, 1'b0};

  function automatic logic [7:0] rxcmd(logic [1:0] ls);
    // alt_int 0, ID 0, RxEvent 00, VbusState (11 VbusValid, 00 below SessEnd), LineState
    return {4'b0000, sess_valid_i ? 2'b11 : 2'b00, ls};
  endfunction

  function automatic logic [7:0] reg_read(logic [5:0] addr, logic [7:0] latch);
    unique case (addr)
      VENDOR_ID_LO:  return TUSB1210_VENDOR_ID[7:0];
      VENDOR_ID_HI:  return TUSB1210_VENDOR_ID[15:8];
      PRODUCT_ID_LO: return TUSB1210_PRODUCT_ID[7:0];
      PRODUCT_ID_HI: return TUSB1210_PRODUCT_ID[15:8];
      FUNC_CTRL, FUNC_CTRL_SET, FUNC_CTRL_CLR:                   return regs_q[FUNC_CTRL];
      IFC_CTRL, IFC_CTRL_SET, IFC_CTRL_CLR:                      return regs_q[IFC_CTRL];
      OTG_CTRL, OTG_CTRL_SET, OTG_CTRL_CLR:                      return regs_q[OTG_CTRL];
      USB_INT_EN_RISE, USB_INT_EN_RISE_SET, USB_INT_EN_RISE_CLR: return regs_q[USB_INT_EN_RISE];
      USB_INT_EN_FALL, USB_INT_EN_FALL_SET, USB_INT_EN_FALL_CLR: return regs_q[USB_INT_EN_FALL];
      USB_INT_STS:   return {3'b000, vbus_sig};
      USB_INT_LATCH: return latch;
      DEBUG:         return {6'b0, linestate};
      SCRATCH_REG, SCRATCH_REG_SET, SCRATCH_REG_CLR:             return regs_q[SCRATCH_REG];
      default:       return 8'h00;
    endcase
  endfunction

  // The register a write goes to (the alias's base), or NO_REG for a read-only address.
  localparam logic [5:0] NO_REG = 6'h3F;
  function automatic logic [5:0] write_base(logic [5:0] addr);
    unique case (addr)
      FUNC_CTRL, OTG_CTRL, IFC_CTRL, USB_INT_EN_RISE, USB_INT_EN_FALL, SCRATCH_REG: begin
        return addr;
      end
      FUNC_CTRL_SET, OTG_CTRL_SET, IFC_CTRL_SET, USB_INT_EN_RISE_SET, USB_INT_EN_FALL_SET,
      SCRATCH_REG_SET: begin
        return addr - 6'd1;
      end
      FUNC_CTRL_CLR, OTG_CTRL_CLR, IFC_CTRL_CLR, USB_INT_EN_RISE_CLR, USB_INT_EN_FALL_CLR,
      SCRATCH_REG_CLR: begin
        return addr - 6'd2;
      end
      default: return NO_REG;
    endcase
  endfunction

  // Events: enabled edges of the USB_INT_STS signals.
  logic [4:0] vbus_evt;
  logic       latch_read, rx_pending;
  assign vbus_evt = (state_q == MStart) ? 5'b0 :
                    (( vbus_sig & ~vbus_sig_q & regs_q[USB_INT_EN_RISE][4:0]) |
                     (~vbus_sig &  vbus_sig_q & regs_q[USB_INT_EN_FALL][4:0]));
  assign rx_pending = !suppress_rxcmd_i && (vbus_evt_q || linestate != ls_sent_q);

  always_comb begin
    state_d      = state_q;
    regs_d       = regs_q;
    latch_d      = latch_q;
    addr_d       = addr_q;
    wdata_d      = wdata_q;
    base         = NO_REG;
    data_d       = data_q;
    oe_d         = oe_q;
    dir_d        = dir_q;
    nxt_d        = nxt_q;
    int_d        = int_q;
    serial_d     = serial_q;
    vbus_evt_d   = vbus_evt_q;
    ls_sent_d    = ls_sent_q;
    start_cnt_d  = start_cnt_q;
    aborts_d     = aborts_q;
    rx_aborts_d  = rx_aborts_q;
    rxcmds_d     = rxcmds_q;
    entries_d    = entries_q;
    latch_read   = 1'b0;
    err_not_idle = 1'b0;
    err_no_stp   = 1'b0;

    unique case (state_q)
      // PLL locked, clock running: DIR still high and the bus driven low for StartCycles.
      MStart: begin
        ls_sent_d   = linestate;
        start_cnt_d = start_cnt_q + 1;
        if (start_cnt_q == StartCycles - 1) begin
          dir_d   = 1'b0;
          oe_d    = 8'h00;
          state_d = MIdle;
        end
      end
      // Bus idle. An RX CMD goes first, aborting a TX CMD the link drives in the same cycle.
      MIdle: begin
        if (rx_pending) begin
          if (!stp_i && data_i[7:6] inside {2'b10, 2'b11}) rx_aborts_d = rx_aborts_q + 1;
          dir_d   = 1'b1;
          state_d = MRxTurn;
        end else if (!stp_i && data_i[7:6] inside {2'b10, 2'b11}) begin
          if (aborts_q < abort_req_i) begin
            aborts_d = aborts_q + 1;
            dir_d    = 1'b1;
            state_d  = MRxTurn;
          end else begin
            addr_d  = data_i[5:0];
            nxt_d   = 1'b1;
            state_d = data_i[6] ? MRdTurn : MWrNxt;
          end
        end else if (!stp_i && data_i != 8'h00) begin
          err_not_idle = 1'b1;
        end
      end
      // Register write (ULPI Figure 21): NXT for the TX CMD and the data, then STP.
      MWrNxt: begin
        state_d = MWrData;
      end
      MWrData: begin
        wdata_d = data_i;
        nxt_d   = 1'b0;
        state_d = MWrStp;
      end
      MWrStp: begin
        state_d = MIdle;
        if (!stp_i) begin
          err_no_stp = 1'b1;
        end else begin
          // A write to a SET alias ORs the data in, to a CLR alias clears those bits.
          base = write_base(addr_q);
          if (base != NO_REG) begin
            unique case (addr_q - base)
              6'd0:    regs_d[base] = wdata_q;
              6'd1:    regs_d[base] = regs_q[base] | wdata_q;
              default: regs_d[base] = regs_q[base] & ~wdata_q;
            endcase
          end
          if (regs_d[IFC_CTRL][IFC_CTRL_FSLSSERIALMODE_6PIN]) begin
            dir_d   = 1'b1;
            state_d = MSerEnter;
          end
        end
      end
      // Register read (ULPI Figure 22): NXT for the TX CMD, turnaround, data, turnaround.
      MRdTurn: begin
        nxt_d   = 1'b0;
        dir_d   = 1'b1;
        state_d = MRdData;
      end
      MRdData: begin
        oe_d    = 8'hFF;
        data_d  = reg_read(addr_q, latch_q | {3'b000, vbus_evt});
        if (addr_q == USB_INT_LATCH) latch_read = 1'b1;
        state_d = MRdEnd;
      end
      MRdEnd: begin
        oe_d    = 8'h00;
        data_d  = 8'h00;
        dir_d   = 1'b0;
        state_d = MIdle;
      end
      // RX CMD: turnaround, then one byte per cycle while there are changes to send.
      MRxTurn: begin
        oe_d       = 8'hFF;
        rxcmds_d   = rxcmds_q + 1;
        data_d     = rxcmd(linestate);
        ls_sent_d  = linestate;
        vbus_evt_d = 1'b0;
        state_d    = MRxData;
      end
      MRxData: begin
        if (rx_pending) begin
          rxcmds_d   = rxcmds_q + 1;
          data_d     = rxcmd(linestate);
          ls_sent_d  = linestate;
          vbus_evt_d = 1'b0;
        end else begin
          oe_d    = 8'h00;
          data_d  = 8'h00;
          dir_d   = 1'b0;
          state_d = MIdle;
        end
      end
      // Serial mode: turnaround, then the serial signals until STP. The latch is cleared on
      // entry (TUSB1210 7.5.21).
      MSerEnter: begin
        latch_d   = 8'h00;
        int_d     = 1'b0;
        serial_d  = 1'b1;
        entries_d = entries_q + 1;
        state_d   = MSer;
      end
      MSer: begin
        if (stp_i) state_d = MSerExit;
      end
      MSerExit: begin
        dir_d    = 1'b0;
        serial_d = 1'b0;
        regs_d[IFC_CTRL][IFC_CTRL_FSLSSERIALMODE_6PIN] = 1'b0;
        state_d  = MIdle;
      end
      default: state_d = MIdle;
    endcase

    // LineState goes by RX CMD only in synchronous mode (see the assumption above).
    if (serial_q || state_q == MSerEnter) ls_sent_d = ls_sent_q;

    // VBUS events: latched, then INT in serial mode or an RX CMD in synchronous mode.
    if (latch_read) begin
      latch_d = 8'h00;
    end else begin
      latch_d = latch_d | {3'b000, vbus_evt};
    end
    if (vbus_evt != 5'b0) begin
      if (serial_q || state_q == MSerEnter) begin
        int_d = 1'b1;
      end else begin
        vbus_evt_d = 1'b1;
      end
    end
    if (suppress_rxcmd_i) begin
      vbus_evt_d = 1'b0;
      ls_sent_d  = linestate;
    end
    vbus_sig_d = vbus_sig;
  end

  always_ff @(posedge clk_o or negedge resetb_i) begin
    if (!resetb_i) begin
      state_q     <= MStart;
      for (int i = 0; i < 64; i++) regs_q[i] <= 8'h00;
      regs_q[FUNC_CTRL]       <= FUNC_CTRL_RESET_VAL;
      regs_q[IFC_CTRL]        <= IFC_CTRL_RESET_VAL;
      regs_q[OTG_CTRL]        <= OTG_CTRL_RESET_VAL;
      regs_q[USB_INT_EN_RISE] <= USB_INT_EN_RESET_VAL;
      regs_q[USB_INT_EN_FALL] <= USB_INT_EN_RESET_VAL;
      latch_q     <= 8'h00;
      addr_q      <= 6'h00;
      wdata_q     <= 8'h00;
      // Until the PLL locks: DIR high and the bus driven low (TUSB1210 Table 7-1).
      data_q      <= 8'h00;
      oe_q        <= 8'hFF;
      dir_q       <= 1'b1;
      nxt_q       <= 1'b0;
      int_q       <= 1'b0;
      serial_q    <= 1'b0;
      vbus_sig_q  <= 5'b0;
      vbus_evt_q  <= 1'b0;
      ls_sent_q   <= 2'b00;
      start_cnt_q <= 0;
    end else begin
      state_q     <= state_d;
      regs_q      <= regs_d;
      latch_q     <= latch_d;
      addr_q      <= addr_d;
      wdata_q     <= wdata_d;
      data_q      <= data_d;
      oe_q        <= oe_d;
      dir_q       <= dir_d;
      nxt_q       <= nxt_d;
      int_q       <= int_d;
      serial_q    <= serial_d;
      vbus_sig_q  <= vbus_sig_d;
      vbus_evt_q  <= vbus_evt_d;
      ls_sent_q   <= ls_sent_d;
      start_cnt_q <= start_cnt_d;
    end
  end

  // Counts kept across PHY resets.
  always_ff @(posedge clk_o) begin
    aborts_q    <= aborts_d;
    rx_aborts_q <= rx_aborts_d;
    rxcmds_q    <= rxcmds_d;
    entries_q <= entries_d;
  end

  assign err_line = tx_en && host_en_i;
  always_ff @(posedge clk_o) begin
    if (err_not_idle) $display("%t ERROR: phy: bus not idle: 0x%0h", $time, data_i);
    if (err_no_stp)   $display("%t ERROR: phy: no STP after register write data", $time);
    if (err_line)     $display("%t ERROR: phy: device and host drive the line together", $time);
    errors_q <= errors_q + int'(err_not_idle) + int'(err_no_stp) + int'(err_line);
  end

endmodule : ulpi_phy_model
