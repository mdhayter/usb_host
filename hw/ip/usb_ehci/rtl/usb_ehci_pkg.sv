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

  // LineState of an RX CMD (ULPI 1.1).
  parameter logic [1:0] LineStateK = 2'b10;

  // ULPI's transmit command that starts a packet without identifier, for a chirp (ULPI 1.1).
  parameter logic [7:0] TxCmdNoPid = 8'h40;

  // ULPI's transmit command that starts a packet with this identifier (ULPI 1.1).
  function automatic logic [7:0] txcmd_packet(pid_e pid);
    return {4'b0100, pid};
  endfunction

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

endpackage
