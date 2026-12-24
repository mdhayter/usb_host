// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Masahiro (https://github.com/masahiro-999).
//
// Link layer for a ULPI PHY, written for the USB3300. Everything here runs on the 60 MHz ULPI clock
// from the PHY.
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

`include "prim_assert.sv"

module usb_ehci_ulpi
  import usb_ehci_pkg::*;
#(
  // Cycles in StStp: the next TXCMD is on the bus PostStpCycles + 1 clocks after STP. See StStp.
  parameter logic [4:0] PostStpCycles = 5'd18
) (
  input  logic        clk_i,
  input  logic        rst_ni,

  // Pads. The bidirectional buffers are outside; ulpi_data_oe_o is their output enable.
  input  logic        ulpi_dir_i,
  input  logic        ulpi_nxt_i,
  input  logic [7:0]  ulpi_data_i,
  output logic [7:0]  ulpi_data_o,
  output logic        ulpi_data_oe_o,
  output logic        ulpi_stp_o,

  // Register access: a pulse on reg_req_i, answered by a pulse on reg_done_o. An access that the
  // PHY interrupts is tried again.
  input  logic        reg_req_i,
  input  logic        reg_we_i,
  input  logic [5:0]  reg_addr_i,
  input  logic [7:0]  reg_wdata_i,
  output logic        reg_done_o,
  output logic [7:0]  reg_rdata_o,

  // Transmit. The first byte of a packet is its TXCMD. tx_ack_o is combinational: it is high in the
  // cycle whose rising edge takes tx_data_i, and the source goes to the next byte at that edge. At
  // the end comes a pulse on tx_done_o, or on tx_abort_o if the PHY took the bus first.
  input  logic        tx_valid_i,
  input  logic [7:0]  tx_data_i,
  input  logic        tx_last_i,
  output logic        tx_ack_o,
  output logic        tx_done_o,
  output logic        tx_abort_o,

  // Receive
  output logic [7:0]  rx_cmd_o,        // the last RX CMD
  output logic        rx_cmd_valid_o,  // a pulse for each RX CMD
  output logic        rx_active_o,
  output logic [7:0]  rx_data_o,
  output logic        rx_valid_o,      // a pulse for each byte of a packet
  output logic        rx_end_o,        // a pulse at the end of a packet
  output logic        rx_err_o,        // the PHY has reported an error in this packet

  output logic        busy_o,
  // For bring-up: the state, reg_pend_q, drive_en_q, dir_q, nxt_q, rx_active_o, whether NXT was
  // high in the data cycle of a register write, and the number of packets received (rolling)
  output logic [15:0] dbg_o
);

  typedef enum logic [2:0] {
    StIdle,
    StRegCmd,
    StRegData,
    StPacket,
    StStp,
    StReadWait
  } state_e;

  // The PHY has stopped accepting a packet after this many cycles without NXT.
  localparam logic [7:0] MaxPacketWait = 8'd255;
  // The PHY has not taken a register read if DIR stays low for this long.
  localparam logic [4:0] MaxReadWait = 5'd15;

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

  //////////////
  // Transmit //
  //////////////

  state_e     state_q, state_d;
  logic       drive_en_q, drive_en_d;
  logic [7:0] data_out_q, data_out_d;
  logic       stp_q, stp_d;
  // The register access in progress, kept until it is done so that it can be tried again
  logic       reg_pend_q, reg_pend_d;
  logic       reg_we_q, reg_we_d;
  logic [5:0] reg_addr_q, reg_addr_d;
  logic [7:0] reg_wdata_q, reg_wdata_d;
  logic [7:0] reg_rdata_q, reg_rdata_d;
  logic       reg_done_q, reg_done_d;
  logic       tx_done_q, tx_done_d;
  logic       tx_abort_q, tx_abort_d;
  logic       pkt_last_q, pkt_last_d;    // the byte in data_out_q is the packet's last
  logic [7:0] pkt_wait_q, pkt_wait_d;    // StPacket: cycles without NXT
  logic       rd_turn_q, rd_turn_d;      // StReadWait: the turnaround is seen, the data comes next
  logic [4:0] wait_cnt_q, wait_cnt_d;    // StStp: the gap; StReadWait: until the turnaround
  logic       write_nxt_q, write_nxt_d;  // for dbg_o

  // The link may start only when it owns the bus and no turnaround is pending.
  logic bus_free;
  assign bus_free = !ulpi_dir_i && !dir_q;

  assign ulpi_data_o    = data_out_q;
  assign ulpi_data_oe_o = drive_en_q && !ulpi_dir_i && !dir_q;
  assign ulpi_stp_o     = stp_q;

  // An assign and not an always_comb with a default: with the arbiter's always_comb, which has
  // tx_ack_o as an input and drives tx_valid_i, two defaults would wake each other for ever in
  // Icarus Verilog.
  assign tx_ack_o = (state_q == StIdle)   ? bus_free && !reg_pend_q && tx_valid_i :
                    (state_q == StPacket) ? !ulpi_dir_i && ulpi_nxt_i && !pkt_last_q :
                                            1'b0;

  always_comb begin
    state_d     = state_q;
    drive_en_d  = drive_en_q;
    data_out_d  = data_out_q;
    stp_d       = 1'b0;
    reg_pend_d  = reg_pend_q;
    reg_we_d    = reg_we_q;
    reg_addr_d  = reg_addr_q;
    reg_wdata_d = reg_wdata_q;
    reg_rdata_d = reg_rdata_q;
    reg_done_d  = 1'b0;
    tx_done_d   = 1'b0;
    tx_abort_d  = 1'b0;
    pkt_last_d  = pkt_last_q;
    pkt_wait_d  = pkt_wait_q;
    rd_turn_d   = rd_turn_q;
    wait_cnt_d  = wait_cnt_q;
    write_nxt_d = write_nxt_q;

    if (reg_req_i && !reg_pend_q) begin
      reg_pend_d  = 1'b1;
      reg_we_d    = reg_we_i;
      reg_addr_d  = reg_addr_i;
      reg_wdata_d = reg_wdata_i;
    end

    unique case (state_q)
      // Ready for a register access, or else a packet
      StIdle: begin
        data_out_d = TxCmdNoop;  // while the link owns the bus
        drive_en_d = 1'b1;
        if (bus_free) begin
          if (reg_pend_q) begin
            data_out_d = {reg_we_q ? TxCmdRegWrite : TxCmdRegRead, reg_addr_q};
            state_d    = StRegCmd;
          end else if (tx_valid_i) begin
            data_out_d = tx_data_i;  // the TXCMD
            pkt_last_d = tx_last_i;
            pkt_wait_d = '0;
            state_d    = StPacket;
          end
        end
      end

      // The register command is on the bus until the PHY takes it
      StRegCmd: begin
        if (ulpi_dir_i) begin
          state_d = StIdle;  // the PHY took the bus: try again
        end else if (ulpi_nxt_i) begin
          if (reg_we_q) begin
            data_out_d = reg_wdata_q;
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
          write_nxt_d = 1'b1;
          data_out_d  = TxCmdNoop;
          stp_d       = 1'b1;
          reg_pend_d  = 1'b0;
          reg_done_d  = 1'b1;
          wait_cnt_d  = '0;
          state_d     = StStp;
        end
      end

      // Sending a packet
      StPacket: begin
        // A packet that the PHY never accepts, with neither NXT nor DIR, is given up with STP and
        // tx_abort_o, and its owner sends it again. Without this the link would stay here for good,
        // and every transaction and SOF with it. Seen in the original project with a PHY that
        // glitches on its RESET pin had knocked out: it answers nothing until a proper reset.
        if (ulpi_nxt_i) begin
          pkt_wait_d = '0;
        end else begin
          pkt_wait_d = pkt_wait_q + 8'd1;
        end
        if (ulpi_dir_i) begin
          tx_abort_d = 1'b1;
          state_d    = StIdle;
        end else if (!ulpi_nxt_i && pkt_wait_q == MaxPacketWait) begin
          data_out_d = TxCmdNoop;
          stp_d      = 1'b1;
          tx_abort_d = 1'b1;
          wait_cnt_d = '0;
          state_d    = StStp;
        end else if (ulpi_nxt_i) begin
          if (pkt_last_q) begin
            data_out_d = TxCmdNoop;
            stp_d      = 1'b1;
            tx_done_d  = 1'b1;
            wait_cnt_d = '0;
            state_d    = StStp;
          end else begin
            data_out_d = tx_data_i;
            pkt_last_d = tx_last_i;
          end
        end
      end

      // STP, and the gap after it
      StStp: begin
        // STP is on the bus in the first cycle, and NOOP after it. Nothing new starts for
        // PostStpCycles, for two reasons, both found on hardware in the original project:
        // - The PHY can still show the last byte's NXT right after STP. A TXCMD started there would
        //   take that NXT as its own.
        // - A high-speed host's packet after its own packet, such as the DATA after a token: the
        //   second TXCMD goes out 15 to 24 clocks after the first packet's STP (ULPI 1.1 table 10),
        //   which gives the 88 to 192 bit times between the packets on the wire (USB 2.0 section
        //   7.1.18.2). With a gap of 5 clocks the device never answered the SETUP. 18 puts the
        //   TXCMD at 19 clocks, in the middle.
        // DIR doesn't cut the gap short: an RX CMD in it only delays the start in StIdle.
        wait_cnt_d = wait_cnt_q + 5'd1;
        if (wait_cnt_q == PostStpCycles - 5'd1) begin
          state_d = StIdle;
        end
      end

      // Waiting for the PHY to turn the bus around and give a register's contents
      StReadWait: begin
        // From the registered signals: the cycle in which dir_q rises is the turnaround. NXT there
        // means that a packet from the bus came instead; the read is aborted and tried again.
        if (!rd_turn_q && !ulpi_dir_i && !dir_q) begin
          wait_cnt_d = wait_cnt_q + 5'd1;
          if (wait_cnt_q == MaxReadWait) begin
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

      default: state_d = StIdle;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q     <= StIdle;
      drive_en_q  <= 1'b0;
      data_out_q  <= TxCmdNoop;
      stp_q       <= 1'b0;
      reg_pend_q  <= 1'b0;
      reg_we_q    <= 1'b0;
      reg_addr_q  <= '0;
      reg_wdata_q <= '0;
      reg_rdata_q <= '0;
      reg_done_q  <= 1'b0;
      tx_done_q   <= 1'b0;
      tx_abort_q  <= 1'b0;
      pkt_last_q  <= 1'b0;
      pkt_wait_q  <= '0;
      rd_turn_q   <= 1'b0;
      wait_cnt_q  <= '0;
      write_nxt_q <= 1'b0;
    end else begin
      state_q     <= state_d;
      drive_en_q  <= drive_en_d;
      data_out_q  <= data_out_d;
      stp_q       <= stp_d;
      reg_pend_q  <= reg_pend_d;
      reg_we_q    <= reg_we_d;
      reg_addr_q  <= reg_addr_d;
      reg_wdata_q <= reg_wdata_d;
      reg_rdata_q <= reg_rdata_d;
      reg_done_q  <= reg_done_d;
      tx_done_q   <= tx_done_d;
      tx_abort_q  <= tx_abort_d;
      pkt_last_q  <= pkt_last_d;
      pkt_wait_q  <= pkt_wait_d;
      rd_turn_q   <= rd_turn_d;
      wait_cnt_q  <= wait_cnt_d;
      write_nxt_q <= write_nxt_d;
    end
  end

  assign reg_done_o  = reg_done_q;
  assign reg_rdata_o = reg_rdata_q;
  assign tx_done_o   = tx_done_q;
  assign tx_abort_o  = tx_abort_q;
  assign busy_o      = (state_q != StIdle) || reg_pend_q;

  /////////////
  // Receive //
  /////////////

  // The PHY drives a byte in a cycle with dir_q and dir_q2: a packet's if nxt_q, or else an RX
  // CMD. The byte that a register read returns is neither.
  logic       phy_byte, read_byte;
  logic [7:0] rx_cmd_q, rx_cmd_d;
  logic       rx_cmd_valid_q, rx_cmd_valid_d;
  logic       rx_active_q, rx_active_d;
  logic       rx_active_q2;
  logic [7:0] rx_data_q, rx_data_d;
  logic       rx_valid_q, rx_valid_d;
  logic       rx_end_q, rx_end_d;
  logic       rx_err_q, rx_err_d;
  logic [6:0] rx_pkts_q, rx_pkts_d;  // for dbg_o

  assign phy_byte  = dir_q && dir_q2;
  assign read_byte = (state_q == StReadWait) && rd_turn_q;

  always_comb begin
    rx_cmd_d       = rx_cmd_q;
    rx_cmd_valid_d = 1'b0;
    rx_active_d    = rx_active_q;
    rx_data_d      = rx_data_q;
    rx_valid_d     = 1'b0;
    rx_end_d       = 1'b0;
    rx_err_d       = rx_err_q;

    if (dir_q && !dir_q2 && nxt_q) begin
      rx_active_d = 1'b1;  // NXT in the turnaround: a packet starts
      rx_err_d    = 1'b0;
    end
    if (phy_byte && !read_byte) begin
      if (nxt_q) begin
        rx_data_d  = data_in_q;
        rx_valid_d = 1'b1;
      end else begin
        rx_cmd_d       = data_in_q;
        rx_cmd_valid_d = 1'b1;
        if (data_in_q[5:4] == RxEventError) begin
          rx_err_d = 1'b1;
        end
        // Bit 4 is RxActive, in RxEventError too.
        if (rx_active_q && !data_in_q[4]) begin
          rx_active_d = 1'b0;
          rx_end_d    = 1'b1;
        end else if (!rx_active_q && data_in_q[4]) begin
          rx_active_d = 1'b1;
          rx_err_d    = 1'b0;
        end
      end
    end
    if (rx_active_q && !dir_q && dir_q2) begin
      rx_active_d = 1'b0;  // the PHY released the bus: the packet is over
      rx_end_d    = 1'b1;
    end

    rx_pkts_d = rx_pkts_q;
    if (rx_active_q && !rx_active_q2) begin
      rx_pkts_d = rx_pkts_q + 7'd1;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rx_cmd_q       <= '0;
      rx_cmd_valid_q <= 1'b0;
      rx_active_q    <= 1'b0;
      rx_active_q2   <= 1'b0;
      rx_data_q      <= '0;
      rx_valid_q     <= 1'b0;
      rx_end_q       <= 1'b0;
      rx_err_q       <= 1'b0;
      rx_pkts_q      <= '0;
    end else begin
      rx_cmd_q       <= rx_cmd_d;
      rx_cmd_valid_q <= rx_cmd_valid_d;
      rx_active_q    <= rx_active_d;
      rx_active_q2   <= rx_active_q;
      rx_data_q      <= rx_data_d;
      rx_valid_q     <= rx_valid_d;
      rx_end_q       <= rx_end_d;
      rx_err_q       <= rx_err_d;
      rx_pkts_q      <= rx_pkts_d;
    end
  end

  assign rx_cmd_o       = rx_cmd_q;
  assign rx_cmd_valid_o = rx_cmd_valid_q;
  assign rx_active_o    = rx_active_q;
  assign rx_data_o      = rx_data_q;
  assign rx_valid_o     = rx_valid_q;
  assign rx_end_o       = rx_end_q;
  assign rx_err_o       = rx_err_q;

  // With 0, StStp would last 32 cycles.
  `ASSERT_INIT(PostStpCyclesNotZero_A, PostStpCycles != '0)

  assign dbg_o = {state_q, reg_pend_q, drive_en_q, dir_q, nxt_q, rx_active_q, write_nxt_q,
                  rx_pkts_q};

endmodule
