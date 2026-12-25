// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Types and constants of usb_ehci.

package usb_ehci_pkg;

  // Packet identifiers (USB 2.0 table 8-1).
  typedef enum logic [3:0] {
    // Token
    PidOut      = 4'b0001,
    PidIn       = 4'b1001,
    PidSof      = 4'b0101,
    PidSetup    = 4'b1101,
    // Data
    PidData0    = 4'b0011,
    PidData1    = 4'b1011,
    PidData2    = 4'b0111,
    PidMData    = 4'b1111,
    // Handshake
    PidAck      = 4'b0010,
    PidNak      = 4'b1010,
    PidStall    = 4'b1110,
    PidNyet     = 4'b0110,
    // Special
    PidPreErr   = 4'b1100,  // PRE as a token at full speed, ERR as a handshake at high speed
    PidSplit    = 4'b1000,
    PidPing     = 4'b0100,
    PidReserved = 4'b0000
  } pid_e;

  // The first byte of a packet: the identifier, and its complement as a check.
  function automatic logic [7:0] pid_byte(pid_e pid);
    return {~pid, pid};
  endfunction

  // Whether a packet's first byte passes the check.
  function automatic logic pid_byte_ok(logic [7:0] data);
    return data[7:4] == ~data[3:0];
  endfunction

  // Speed of a device or port, as PORTSC.PSPD gives it.
  typedef enum logic [1:0] {
    SpeedFull = 2'd0,
    SpeedLow  = 2'd1,
    SpeedHigh = 2'd2
  } usb_speed_e;

  // LineState of UTMI+, which ULPI's RX CMDs carry too: {D-, D+}. J and K are those of full speed
  // and of the chirp; a low-speed bus has them the other way round. At high speed SE0 means that
  // the line is quiet, and J that it is not.
  parameter logic [1:0] LineStateSe0 = 2'b00;
  parameter logic [1:0] LineStateJ   = 2'b01;
  parameter logic [1:0] LineStateK   = 2'b10;

  // UTMI+ XcvrSelect
  typedef enum logic [1:0] {
    XcvrHigh      = 2'b00,
    XcvrFull      = 2'b01,
    XcvrLow       = 2'b10,
    XcvrLowOnFull = 2'b11  // low-speed packets on a full-speed bus: the PHY sends the preamble
  } xcvr_select_e;

  // UTMI+ OpMode
  typedef enum logic [1:0] {
    OpModeNormal     = 2'b00,
    OpModeNonDriving = 2'b01,
    OpModeRaw        = 2'b10,  // no bit stuffing and no NRZI, for chirps and resume
    OpModeNoSyncEop  = 2'b11
  } op_mode_e;

  // A port's UTMI+ level 3 interface (8 bits, 60 MHz) to its PHY. Active high unless the name ends
  // in _n. Everything but phy_reset is in the PHY clock's domain.
  typedef struct packed {
    logic [7:0]   tx_data;         // a packet's first byte is its identifier
    logic         tx_valid;
    xcvr_select_e xcvr_select;
    logic         term_select;     // 0: the high-speed terminations
    op_mode_e     op_mode;
    logic         dp_pulldown;
    logic         dm_pulldown;
    logic         suspend_n;       // SuspendM
    logic         phy_reset;       // from the bus clock's domain: it may stop the PHY's clock
    logic         drv_vbus;
    logic         serial_en;       // the full- and low-speed serial mode, for a companion
    logic         serial_tx_oe;
    logic         serial_tx_d;
    logic         serial_tx_se0;
  } utmi_req_t;

  // The same interface from the PHY.
  typedef struct packed {
    logic         tx_ready;
    logic [7:0]   rx_data;
    logic         rx_valid;
    logic         rx_active;
    logic         rx_error;
    logic [1:0]   line_state;
    logic         host_disconnect;
    logic         vbus_valid;
    logic         serial_rx_dp;
    logic         serial_rx_dm;
    logic         serial_rx_d;     // the differential receiver
  } utmi_rsp_t;

  // RxEvent of an RX CMD, its bits 5:4, when the PHY reports a receive error, and when it reports
  // that the device has gone (ULPI 1.1 table 7). Bit 4 alone is RxActive.
  parameter logic [1:0] RxEventError      = 2'b11;
  parameter logic [1:0] RxEventDisconnect = 2'b10;

  // VbusState of an RX CMD, its bits 3:2, with VBUS valid (ULPI 1.1 table 7).
  parameter logic [1:0] VbusStateValid = 2'b11;

  // ULPI's transmit commands (ULPI 1.1) for nothing to do, and the top bits of those that write and
  // read a PHY register, whose address follows.
  parameter logic [7:0] TxCmdNoop     = 8'h00;
  parameter logic [1:0] TxCmdRegWrite = 2'b10;
  parameter logic [1:0] TxCmdRegRead  = 2'b11;

  // ULPI's transmit command that starts a packet without identifier, for a chirp (ULPI 1.1).
  parameter logic [7:0] TxCmdNoPid = 8'h40;

  // ULPI's transmit command that starts a packet with this identifier (ULPI 1.1).
  function automatic logic [7:0] txcmd_packet(pid_e pid);
    return {4'b0100, pid};
  endfunction

  // The standard ULPI registers that the adapter writes (ULPI 1.1 section 4.2)
  parameter logic [5:0] UlpiRegFuncCtrl  = 6'h04;
  parameter logic [5:0] UlpiRegIfcCtrl   = 6'h07;
  parameter logic [5:0] UlpiRegOtgCtrl   = 6'h0a;
  parameter logic [5:0] UlpiRegIntEnRise = 6'h0d;
  parameter logic [5:0] UlpiRegIntEnFall = 6'h10;

  // CRC5 of a token's 11 bits (address and endpoint, or frame number), as sent in bits 7:3 of the
  // token's last byte: x^5 + x^2 + 1, least significant bit first, from all ones, inverted (USB 2.0
  // section 8.3.5.1).
  function automatic logic [4:0] crc5_token(logic [10:0] data);
    logic [4:0] crc;
    logic       feedback;
    crc = 5'b11111;
    for (int i = 0; i < 11; i++) begin
      feedback = crc[4] ^ data[i];
      crc = {crc[3:0], 1'b0} ^ (feedback ? 5'b00101 : 5'b00000);
    end
    return ~{crc[0], crc[1], crc[2], crc[3], crc[4]};
  endfunction

  // CRC5 of a SPLIT token's 19 bits, as sent in bits 7:3 of its last byte. As crc5_token().
  function automatic logic [4:0] crc5_split(logic [18:0] data);
    logic [4:0] crc;
    logic       feedback;
    crc = 5'b11111;
    for (int i = 0; i < 19; i++) begin
      feedback = crc[4] ^ data[i];
      crc = {crc[3:0], 1'b0} ^ (feedback ? 5'b00101 : 5'b00000);
    end
    return ~{crc[0], crc[1], crc[2], crc[3], crc[4]};
  endfunction

  // CRC16 of a data packet, one byte further: x^16 + x^15 + x^2 + 1, reflected. It starts from all
  // ones, and is sent inverted, low byte first (USB 2.0 section 8.3.5.2).
  function automatic logic [15:0] crc16_byte(logic [15:0] crc, logic [7:0] data);
    logic [15:0] next;
    next = crc ^ {8'h00, data};
    for (int i = 0; i < 8; i++) begin
      next = {1'b0, next[15:1]} ^ (next[0] ? 16'ha001 : 16'h0000);
    end
    return next;
  endfunction

  // What crc16_byte() leaves after a payload and its CRC16, if they are right.
  parameter logic [15:0] Crc16Residual = 16'hb001;

  // Kinds of transaction
  typedef enum logic [1:0] {
    XactSetup = 2'd0,
    XactOut   = 2'd1,
    XactIn    = 2'd2,
    XactPing  = 2'd3
  } xact_kind_e;

  // The SPLIT token that goes before a transaction (USB 2.0 section 8.4.2.2)
  typedef struct packed {
    logic       no_handshake;  // start-split of an isochronous OUT
    logic [1:0] ep_type;
    logic       e;
    logic       s;
    logic [6:0] port;
    logic [6:0] hub_addr;
    logic [1:0] reserved;
    logic       complete;      // complete-split, not start-split
    logic       en;            // without this, no SPLIT token
  } xact_split_t;

  // What went wrong in a transaction
  typedef struct packed {
    logic pid_err;   // the identifier fails its check, or a handshake is not one byte
    logic overflow;  // more than 512 bytes
    logic rx_err;    // the PHY reported an error
    logic crc_err;   // the CRC16 is wrong, or the packet too short to have one
    logic aborted;   // the PHY took the bus while we sent
    logic timeout;   // no answer
  } xact_flags_t;

endpackage
