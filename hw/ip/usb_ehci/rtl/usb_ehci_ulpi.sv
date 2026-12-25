// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Masahiro (https://github.com/masahiro-999).
//
// UTMI+ to ULPI adapter: connects a port's UTMI+ interface to an external ULPI 1.1 PHY. For the
// chip level, next to the pads. Everything here runs on the 60 MHz ULPI clock from the PHY.
//
// The control signals: the adapter owns the PHY's Function Control, Interface Control, OTG Control
// and interrupt enable registers. It keeps a copy of what it has written, and writes a register
// whose value should be another. It writes them all once after a reset, and relies on no default.
// - A change takes a few cycles, or longer while the PHY has the bus. It is always written before a
//   packet that starts in the same cycle or later, so the client can change XcvrSelect, for
//   example, and send at once.
// - rst_ni must be low while the PHY is in reset or without power, as it forgets the registers
//   then.
//
// Packets: in OpModeRaw a packet has no identifier, and every byte is sent as it is. Otherwise the
// first byte is the identifier, and goes in the TXCMD.
// - tx_ready is high in the cycle whose rising edge takes the byte. The byte is then in the output
//   register, not yet in the PHY.
// - If the PHY interrupts the TXCMD, the adapter sends it again, and the client sees only a wait. A
//   packet interrupted later can't be saved: the adapter takes the rest of it, drops it, and tells
//   with a pulse on tx_lost_o. The device gets a broken packet, as after an error on the line.
// - The client keeps the gaps between packets. Only the one between two packets of its own at high
//   speed is kept here too: it counts from STP, and the client can't see when that is. A packet of
//   one byte is taken before the PHY has its TXCMD.
//
// Not here yet: the exit from low power mode (suspend_n) and the serial mode (serial_*).
//
// Timing at the pads, all from the rising edge (USB3300: input setup 5.0 ns and hold 0 ns, output
// delay 2.0 to 5.0 ns):
// - DATA in, DIR and NXT are registered once at the pads. The three registers belong to the same
//   bus cycle. The receive side and the register read use them.
// - DATA out and STP come from registers, which can be packed into the pads.
// - The advance to the next transmit byte uses NXT as it comes from the pad. When the PHY shows NXT
//   at an edge, it takes the byte on the bus, and the next byte must be there right after that edge
//   (ULPI 1.1 section 3.8.2). So the input of the DATA out register depends on ulpi_nxt_i directly.
// - The output enable depends on DIR as it comes from the pad, to release the bus in the same cycle
//   as the PHY takes it, and on the registered DIR, to leave the turnaround cycle undriven when the
//   PHY gives the bus back.
//
// Derived from gateware/rtl/usb/ulpi_link.v in github.com/elixir-hls/atomvm-tang25k-usb-host at
// ed95c0125da7 (hw/vendor/elixir_hls_usb_host/rtl/ulpi_link.v), restyled and changed for usb_ehci.

module usb_ehci_ulpi
  import usb_ehci_pkg::*;
#(
  // Whether an external supply, and not the PHY's own charge pump, drives VBUS (DrvVbusExternal)
  parameter bit ExternalVbus = 1'b1
) (
  input  logic        clk_i,
  input  logic        rst_ni,

  input  utmi_req_t   utmi_req_i,
  output utmi_rsp_t   utmi_rsp_o,
  output logic        tx_lost_o,

  // Access to the PHY's other registers: a pulse on reg_req_i, answered by a pulse on reg_done_o.
  // An access that the PHY interrupts is tried again. Writes to the registers above are not
  // allowed.
  input  logic        reg_req_i,
  input  logic        reg_we_i,
  input  logic [5:0]  reg_addr_i,
  input  logic [7:0]  reg_wdata_i,
  output logic        reg_done_o,
  output logic [7:0]  reg_rdata_o,

  // Pads. The bidirectional buffers are outside; ulpi_data_oe_o is their output enable.
  input  logic        ulpi_dir_i,
  input  logic        ulpi_nxt_i,
  input  logic [7:0]  ulpi_data_i,
  output logic [7:0]  ulpi_data_o,
  output logic        ulpi_data_oe_o,
  output logic        ulpi_stp_o
);

  typedef enum logic [3:0] {
    StIdle,
    StRegCmd,
    StRegData,
    StReadWait,
    StPhyReset,
    StTxCmd,
    StPacket,
    StDrop,
    StStp
  } state_e;

  // Cycles in StStp. The PHY can still show the last byte's NXT right after STP, and a TXCMD
  // started there would take that NXT as its own (found on hardware in the original project).
  localparam logic [1:0] StpCycles = 2'd3;
  // Cycles from STP to the next TXCMD at high speed. ULPI 1.1 allows 15 to 24 (table 10). After an
  // SOF, whose EOP can end 9 cycles after STP (table 9), 19 leave the 88 bit times of USB 2.0
  // section 7.1.18.2.
  localparam logic [4:0] HighTxGap = 5'd19;
  // The PHY has stopped accepting a packet after this many cycles without NXT. The longest wait of
  // a working PHY is before a low-speed packet's second byte: the preamble, SYNC and identifier
  // take about 750 cycles.
  localparam logic [10:0] MaxPacketWait = '1;
  // The PHY has not taken a register read if DIR stays low for this long.
  localparam logic [4:0] MaxReadWait = 5'd15;
  // From the write of the Reset bit until DIR low means that the PHY's reset is over. The PHY
  // raises DIR for the reset (ULPI 1.1 section 3.5), and the specification does not say how soon.
  localparam logic [5:0] PhyResetWait = '1;

  /////////////////////////
  // Pad input registers //
  /////////////////////////

  logic [7:0] data_in_q;
  logic       dir_q, nxt_q;
  logic       dir_q2;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      data_in_q <= '0;
      dir_q     <= 1'b1;
      nxt_q     <= 1'b0;
      dir_q2    <= 1'b1;
    end else begin
      data_in_q <= ulpi_data_i;
      dir_q     <= ulpi_dir_i;
      nxt_q     <= ulpi_nxt_i;
      dir_q2    <= dir_q;
    end
  end

  ///////////////////////
  // Control registers //
  ///////////////////////

  localparam int unsigned NumCtrl = 5;
  localparam logic [NumCtrl-1:0][5:0] CtrlAddr = {
    UlpiRegIntEnFall, UlpiRegIntEnRise, UlpiRegOtgCtrl, UlpiRegIfcCtrl, UlpiRegFuncCtrl
  };
  // RX CMDs for a change of VbusValid and HostDisconnect
  localparam logic [7:0] IntEnable = 8'h03;

  logic [NumCtrl-1:0][7:0] ctrl_want, ctrl_q, ctrl_d;  // the values wanted, and those in the PHY
  logic [NumCtrl-1:0]      ctrl_valid_q, ctrl_valid_d;
  logic                    ctrl_pend;
  logic [2:0]              ctrl_pick;  // the first register to write
  logic                    phy_ok_q, phy_ok_d;  // the PHY's own reset at the start is done

  assign ctrl_want = {
    IntEnable,
    IntEnable,
    // UseExternalVbusIndicator, DrvVbusExternal, DrvVbus, ChrgVbus, DischrgVbus, DmPulldown,
    // DpPulldown, IdPullup
    {1'b0, utmi_req_i.drv_vbus && ExternalVbus, utmi_req_i.drv_vbus, 2'b00,
     utmi_req_i.dm_pulldown, utmi_req_i.dp_pulldown, 1'b0},
    // ClockSuspendM, to keep the clock in the serial mode, and nothing else
    8'h08,
    // SuspendM, Reset, OpMode, TermSelect, XcvrSelect
    {1'b0, utmi_req_i.suspend_n, 1'b0, utmi_req_i.op_mode, utmi_req_i.term_select,
     utmi_req_i.xcvr_select}
  };

  always_comb begin
    ctrl_pend = 1'b0;
    ctrl_pick = '0;
    for (int i = NumCtrl - 1; i >= 0; i--) begin
      if (!ctrl_valid_q[i] || ctrl_q[i] != ctrl_want[i]) begin
        ctrl_pend = 1'b1;
        ctrl_pick = 3'(i);
      end
    end
  end

  //////////////
  // Transmit //
  //////////////

  state_e      state_q, state_d;
  logic        drive_en_q, drive_en_d;
  logic [7:0]  data_out_q, data_out_d;
  logic        stp_q, stp_d;
  // The register access in progress
  logic        acc_ctrl_q, acc_ctrl_d;    // for a control register, not for reg_req_i
  logic [2:0]  acc_idx_q, acc_idx_d;      // which control register
  logic        acc_we_q, acc_we_d;
  logic [5:0]  acc_addr_q, acc_addr_d;
  logic [7:0]  acc_wdata_q, acc_wdata_d;
  // The access asked for by reg_req_i, kept until it is done so that it can be tried again
  logic        reg_pend_q, reg_pend_d;
  logic        reg_we_q, reg_we_d;
  logic [5:0]  reg_addr_q, reg_addr_d;
  logic [7:0]  reg_wdata_q, reg_wdata_d;
  logic [7:0]  reg_rdata_q, reg_rdata_d;
  logic        reg_done_q, reg_done_d;
  logic        tx_lost_q, tx_lost_d;
  logic [4:0]  tx_gap_q, tx_gap_d;        // cycles until a packet may start
  logic        resend_q, resend_d;        // the TXCMD in txcmd_q was interrupted
  logic [7:0]  txcmd_q, txcmd_d;
  logic        one_byte_q, one_byte_d;    // that packet has only its identifier
  logic [10:0] pkt_wait_q, pkt_wait_d;    // StTxCmd, StPacket: cycles without NXT
  logic        rd_turn_q, rd_turn_d;      // StReadWait: the turnaround is seen, the data comes next
  logic [5:0]  wait_cnt_q, wait_cnt_d;

  // The adapter may start only when it owns the bus and no turnaround is pending.
  logic bus_free, raw, tx_start;
  assign bus_free = !ulpi_dir_i && !dir_q;
  assign raw      = (utmi_req_i.op_mode == OpModeRaw);
  // A new packet waits for everything else.
  assign tx_start = (state_q == StIdle) && bus_free && phy_ok_q && !resend_q && !ctrl_pend &&
                    (tx_gap_q == '0) && !reg_pend_q;

  assign ulpi_data_o    = data_out_q;
  assign ulpi_data_oe_o = drive_en_q && !ulpi_dir_i && !dir_q;
  assign ulpi_stp_o     = stp_q;

  // An assign and not an always_comb with a default, for Icarus Verilog: with a client whose
  // always_comb has tx_ready as an input and drives tx_valid, the two would wake each other for
  // ever.
  logic tx_ready, tx_taken;
  assign tx_ready = (state_q == StIdle)                         ? tx_start && !raw :
                    (state_q == StTxCmd || state_q == StPacket) ? tx_taken && !one_byte_q :
                                                                  (state_q == StDrop);
  // The PHY takes the byte or TXCMD on the bus.
  assign tx_taken = !ulpi_dir_i && ulpi_nxt_i;

  always_comb begin
    state_d      = state_q;
    drive_en_d   = drive_en_q;
    data_out_d   = data_out_q;
    stp_d        = 1'b0;
    ctrl_d       = ctrl_q;
    ctrl_valid_d = ctrl_valid_q;
    phy_ok_d     = phy_ok_q;
    acc_ctrl_d   = acc_ctrl_q;
    acc_idx_d    = acc_idx_q;
    acc_we_d     = acc_we_q;
    acc_addr_d   = acc_addr_q;
    acc_wdata_d  = acc_wdata_q;
    reg_pend_d   = reg_pend_q;
    reg_we_d     = reg_we_q;
    reg_addr_d   = reg_addr_q;
    reg_wdata_d  = reg_wdata_q;
    reg_rdata_d  = reg_rdata_q;
    reg_done_d   = 1'b0;
    tx_lost_d    = 1'b0;
    tx_gap_d     = (tx_gap_q == '0) ? '0 : tx_gap_q - 5'd1;
    resend_d     = resend_q;
    txcmd_d      = txcmd_q;
    // The client may offer its next packet before the PHY has taken this TXCMD.
    one_byte_d   = one_byte_q || (state_q == StTxCmd && !utmi_req_i.tx_valid);
    pkt_wait_d   = pkt_wait_q;
    rd_turn_d    = rd_turn_q;
    wait_cnt_d   = wait_cnt_q;

    if (reg_req_i && !reg_pend_q) begin
      reg_pend_d  = 1'b1;
      reg_we_d    = reg_we_i;
      reg_addr_d  = reg_addr_i;
      reg_wdata_d = reg_wdata_i;
    end

    unique case (state_q)
      // Ready, in this order, for an interrupted packet, a control register, another register and a
      // new packet
      StIdle: begin
        data_out_d = TxCmdNoop;  // while the adapter owns the bus
        drive_en_d = 1'b1;
        pkt_wait_d = '0;
        if (bus_free) begin
          if (resend_q) begin
            data_out_d = txcmd_q;
            state_d    = StTxCmd;
          end else if (!phy_ok_q || ctrl_pend) begin
            acc_ctrl_d = 1'b1;
            acc_we_d   = 1'b1;
            // Before anything else the PHY must be reset through Function Control (ULPI 1.1 section
            // 3.5).
            acc_idx_d   = phy_ok_q ? ctrl_pick : '0;
            acc_addr_d  = CtrlAddr[acc_idx_d];
            acc_wdata_d = ctrl_want[acc_idx_d] | (phy_ok_q ? 8'h00 : 8'h20);
            data_out_d  = {TxCmdRegWrite, acc_addr_d};
            state_d     = StRegCmd;
          end else if (reg_pend_q) begin
            acc_ctrl_d  = 1'b0;
            acc_we_d    = reg_we_q;
            acc_addr_d  = reg_addr_q;
            acc_wdata_d = reg_wdata_q;
            data_out_d  = {reg_we_q ? TxCmdRegWrite : TxCmdRegRead, reg_addr_q};
            state_d     = StRegCmd;
          end else if (tx_start && utmi_req_i.tx_valid) begin
            txcmd_d    = raw ? TxCmdNoPid : txcmd_packet(pid_e'(utmi_req_i.tx_data[3:0]));
            one_byte_d = 1'b0;
            data_out_d = txcmd_d;
            state_d    = StTxCmd;
          end
        end
      end

      // The register command is on the bus until the PHY takes it
      StRegCmd: begin
        if (ulpi_dir_i) begin
          state_d = StIdle;  // the PHY took the bus: try again
        end else if (ulpi_nxt_i) begin
          if (acc_we_q) begin
            data_out_d = acc_wdata_q;
            state_d    = StRegData;
          end else begin
            // NOOP until the PHY turns the bus around, when the output enable falls with DIR. Never
            // float the bus here: a PHY that did not take the read would decode the floating bus as
            // a command (found on hardware in the original project).
            data_out_d = TxCmdNoop;
            rd_turn_d  = 1'b0;
            wait_cnt_d = '0;
            state_d    = StReadWait;
          end
        end
      end

      // The data of a register write is on the bus until the PHY takes it
      StRegData: begin
        if (ulpi_dir_i) begin
          state_d = StIdle;
        end else if (ulpi_nxt_i) begin
          data_out_d = TxCmdNoop;
          stp_d      = 1'b1;
          wait_cnt_d = '0;
          state_d    = StStp;
          if (!acc_ctrl_q) begin
            reg_pend_d = 1'b0;
            reg_done_d = 1'b1;
          end else if (!phy_ok_q) begin
            state_d = StPhyReset;
          end else begin
            ctrl_d[acc_idx_q]       = acc_wdata_q;
            ctrl_valid_d[acc_idx_q] = 1'b1;
          end
        end
      end

      // Waiting for the PHY to turn the bus around and give a register's contents
      StReadWait: begin
        // From the registered signals: the cycle in which dir_q rises is the turnaround. NXT there
        // means that a packet from the bus came instead; the read is aborted and tried again.
        if (!rd_turn_q && !ulpi_dir_i && !dir_q) begin
          wait_cnt_d = wait_cnt_q + 6'd1;
          if (wait_cnt_q == {1'b0, MaxReadWait}) begin
            state_d = StIdle;  // never turned around: try again
          end
        end
        if (dir_q && !dir_q2) begin
          if (nxt_q) begin
            state_d = StIdle;
          end else begin
            rd_turn_d = 1'b1;
          end
        end else if (rd_turn_q && dir_q && dir_q2) begin
          reg_rdata_d = data_in_q;
          reg_pend_d  = 1'b0;
          reg_done_d  = 1'b1;
          state_d     = StIdle;
        end else if (!dir_q && !ulpi_dir_i && rd_turn_q) begin
          state_d = StIdle;  // the bus came back without data: try again
        end
      end

      // The PHY resets itself. What it sends meanwhile means nothing (ULPI 1.1 section 3.5).
      StPhyReset: begin
        if (wait_cnt_q != PhyResetWait) begin
          wait_cnt_d = wait_cnt_q + 6'd1;
        end else if (bus_free) begin
          phy_ok_d = 1'b1;
          state_d  = StIdle;
        end
      end

      // The TXCMD is on the bus until the PHY takes it
      StTxCmd: begin
        pkt_wait_d = pkt_wait_q + 11'd1;
        resend_d   = 1'b0;
        if (ulpi_dir_i) begin
          resend_d = 1'b1;
          state_d  = StIdle;
        end else if (ulpi_nxt_i) begin
          pkt_wait_d = '0;
          data_out_d = utmi_req_i.tx_data;
          state_d    = StPacket;
        end
      end

      // Sending the bytes after the TXCMD
      StPacket: begin
        pkt_wait_d = pkt_wait_q + 11'd1;
        if (ulpi_dir_i) begin
          tx_lost_d = 1'b1;
          state_d   = StDrop;
        end else if (ulpi_nxt_i) begin
          pkt_wait_d = '0;
          data_out_d = utmi_req_i.tx_data;
        end
      end

      // Taking what is left of a packet that can't be sent
      StDrop: begin
        data_out_d = TxCmdNoop;
        if (!utmi_req_i.tx_valid) begin
          state_d = StIdle;
        end
      end

      // STP is on the bus in the first cycle, and NOOP after it
      StStp: begin
        wait_cnt_d = wait_cnt_q + 6'd1;
        if (wait_cnt_q == 6'(StpCycles) - 6'd1) begin
          state_d = StIdle;
        end
      end

      default: state_d = StIdle;
    endcase

    if (state_q == StTxCmd || state_q == StPacket) begin
      if (tx_taken && (one_byte_q || !utmi_req_i.tx_valid)) begin
        // The PHY has taken the last byte. The TXCMD comes a cycle after tx_start.
        if (utmi_req_i.xcvr_select == XcvrHigh && !raw) begin
          tx_gap_d = HighTxGap - 5'd1;
        end
        data_out_d = TxCmdNoop;
        stp_d      = 1'b1;
        wait_cnt_d = '0;
        state_d    = StStp;
      end else if (!ulpi_dir_i && !ulpi_nxt_i && pkt_wait_q == MaxPacketWait) begin
        // A packet that the PHY never accepts, with neither NXT nor DIR, is given up with STP.
        // Without this the adapter would stay here for good, and every transaction and SOF with it.
        // Seen in the original project with a PHY that glitches on its RESET pin had knocked out:
        // it answers nothing until a proper reset.
        data_out_d = TxCmdNoop;
        stp_d      = 1'b1;
        tx_lost_d  = 1'b1;
        state_d    = StDrop;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q      <= StIdle;
      drive_en_q   <= 1'b0;
      data_out_q   <= TxCmdNoop;
      stp_q        <= 1'b0;
      ctrl_q       <= '0;
      ctrl_valid_q <= '0;
      phy_ok_q     <= 1'b0;
      acc_ctrl_q   <= 1'b0;
      acc_idx_q    <= '0;
      acc_we_q     <= 1'b0;
      acc_addr_q   <= '0;
      acc_wdata_q  <= '0;
      reg_pend_q   <= 1'b0;
      reg_we_q     <= 1'b0;
      reg_addr_q   <= '0;
      reg_wdata_q  <= '0;
      reg_rdata_q  <= '0;
      reg_done_q   <= 1'b0;
      tx_lost_q    <= 1'b0;
      tx_gap_q     <= '0;
      resend_q     <= 1'b0;
      txcmd_q      <= '0;
      one_byte_q   <= 1'b0;
      pkt_wait_q   <= '0;
      rd_turn_q    <= 1'b0;
      wait_cnt_q   <= '0;
    end else begin
      state_q      <= state_d;
      drive_en_q   <= drive_en_d;
      data_out_q   <= data_out_d;
      stp_q        <= stp_d;
      ctrl_q       <= ctrl_d;
      ctrl_valid_q <= ctrl_valid_d;
      phy_ok_q     <= phy_ok_d;
      acc_ctrl_q   <= acc_ctrl_d;
      acc_idx_q    <= acc_idx_d;
      acc_we_q     <= acc_we_d;
      acc_addr_q   <= acc_addr_d;
      acc_wdata_q  <= acc_wdata_d;
      reg_pend_q   <= reg_pend_d;
      reg_we_q     <= reg_we_d;
      reg_addr_q   <= reg_addr_d;
      reg_wdata_q  <= reg_wdata_d;
      reg_rdata_q  <= reg_rdata_d;
      reg_done_q   <= reg_done_d;
      tx_lost_q    <= tx_lost_d;
      tx_gap_q     <= tx_gap_d;
      resend_q     <= resend_d;
      txcmd_q      <= txcmd_d;
      one_byte_q   <= one_byte_d;
      pkt_wait_q   <= pkt_wait_d;
      rd_turn_q    <= rd_turn_d;
      wait_cnt_q   <= wait_cnt_d;
    end
  end

  assign tx_lost_o   = tx_lost_q;
  assign reg_done_o  = reg_done_q;
  assign reg_rdata_o = reg_rdata_q;

  /////////////
  // Receive //
  /////////////

  // The PHY drives a byte in a cycle with dir_q and dir_q2: a packet's if nxt_q, or else an RX
  // CMD. The byte that a register read returns is neither.
  logic       phy_byte, read_byte;
  logic [5:0] rx_cmd_q, rx_cmd_d;  // without ID and alt_int
  logic [5:0] rx_cmd;              // the same, once the PHY's reset is done
  logic       rx_active_q, rx_active_d;
  logic [7:0] rx_data_q, rx_data_d;
  logic       rx_valid_q, rx_valid_d;
  logic       rx_err_q, rx_err_d;

  assign phy_byte  = dir_q && dir_q2;
  assign read_byte = (state_q == StReadWait) && rd_turn_q;

  always_comb begin
    rx_cmd_d    = rx_cmd_q;
    rx_active_d = rx_active_q;
    rx_data_d   = rx_data_q;
    rx_valid_d  = 1'b0;
    rx_err_d    = rx_err_q;

    if (dir_q && !dir_q2 && nxt_q && phy_ok_q) begin
      rx_active_d = 1'b1;  // NXT in the turnaround: a packet starts
      rx_err_d    = 1'b0;
    end
    if (phy_byte && !read_byte) begin
      if (nxt_q) begin
        rx_data_d  = data_in_q;
        rx_valid_d = phy_ok_q;
      end else begin
        // During the PHY's reset too, though it is not used then: the last one is the RX CMD that
        // the PHY sends right after its reset, and it is not repeated.
        rx_cmd_d    = data_in_q[5:0];
        rx_active_d = data_in_q[4] && phy_ok_q;  // in RxEventError too
        if (data_in_q[5:4] == RxEventError) begin
          rx_err_d = 1'b1;
        end else if (!rx_active_q) begin
          rx_err_d = 1'b0;
        end
      end
    end
    if (!dir_q) begin
      rx_active_d = 1'b0;  // the PHY released the bus: the packet is over
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rx_cmd_q    <= '0;
      rx_active_q <= 1'b0;
      rx_data_q   <= '0;
      rx_valid_q  <= 1'b0;
      rx_err_q    <= 1'b0;
    end else begin
      rx_cmd_q    <= rx_cmd_d;
      rx_active_q <= rx_active_d;
      rx_data_q   <= rx_data_d;
      rx_valid_q  <= rx_valid_d;
      rx_err_q    <= rx_err_d;
    end
  end

  assign rx_cmd = phy_ok_q ? rx_cmd_q : '0;

  always_comb begin
    utmi_rsp_o                 = '0;
    utmi_rsp_o.tx_ready        = tx_ready;
    utmi_rsp_o.rx_data         = rx_data_q;
    utmi_rsp_o.rx_valid        = rx_valid_q;
    utmi_rsp_o.rx_active       = rx_active_q;
    utmi_rsp_o.rx_error        = rx_active_q && rx_err_q;
    utmi_rsp_o.line_state      = rx_cmd[1:0];
    utmi_rsp_o.vbus_valid      = (rx_cmd[3:2] == VbusStateValid);
    utmi_rsp_o.host_disconnect = (rx_cmd[5:4] == RxEventDisconnect);
  end

  logic unused_req;
  assign unused_req = ^{utmi_req_i.phy_reset, utmi_req_i.serial_en, utmi_req_i.serial_tx_oe,
                        utmi_req_i.serial_tx_d, utmi_req_i.serial_tx_se0};

endmodule
