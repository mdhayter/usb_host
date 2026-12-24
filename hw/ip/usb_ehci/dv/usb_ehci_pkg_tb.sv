// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Unit test of usb_ehci_pkg (run.sh): pid_byte() against the bytes the USB 2.0 packets start with,
// pid_byte_ok() for all 256 bytes, txcmd_packet(), crc5_token() and crc5_split() for every token,
// and crc16_byte() on random packets. Prints PASS or FAIL.

module usb_ehci_pkg_tb;
  import usb_ehci_pkg::*;

  int unsigned errors = 0;

  task automatic check_pid(pid_e pid, logic [7:0] expected);
    if (pid_byte(pid) != expected) begin
      $display("ERROR: %s is 0x%02x, expected 0x%02x", pid.name(), pid_byte(pid), expected);
      errors++;
    end
  endtask

  // The receiver's side: over a good token with its CRC5, bit 0 first, the remainder of the
  // division by x^5 + x^2 + 1 is 01100 (USB 2.0 section 8.3.5.1).
  task automatic check_crc5_residual(logic [23:0] token, int unsigned bits);
    logic [5:0] remainder;
    remainder = 6'b011111;
    for (int unsigned i = 0; i < bits; i++) begin
      remainder = {remainder[4:0], 1'b0};
      remainder[5] ^= token[i];
      if (remainder[5]) remainder ^= 6'b100101;
    end
    if (remainder[4:0] != 5'b01100) begin
      $display("ERROR: token 0x%06x leaves 0b%05b", token, remainder[4:0]);
      errors++;
    end
  endtask

  // The same for CRC16: x^16 + x^15 + x^2 + 1, which leaves 1000000000001101 (section 8.3.5.2).
  task automatic check_crc16_residual(int unsigned len);
    logic [15:0] crc;
    logic [16:0] remainder;
    logic [7:0]  data;
    crc       = '1;
    remainder = 17'h0ffff;
    for (int unsigned i = 0; i < len + 2; i++) begin
      if (i < len) begin
        data = 8'($urandom);
        crc  = crc16_byte(crc, data);
      end else begin
        data = (i == len) ? ~crc[7:0] : ~crc[15:8];
      end
      for (int j = 0; j < 8; j++) begin
        remainder = {remainder[15:0], 1'b0};
        remainder[16] ^= data[j];
        if (remainder[16]) remainder ^= 17'h18005;
      end
    end
    if (remainder[15:0] != 16'b1000_0000_0000_1101) begin
      $display("ERROR: %0d bytes leave 0x%04x", len, remainder[15:0]);
      errors++;
    end
  endtask

  initial begin
    int unsigned accepted;

    check_pid(PidOut,      8'he1);
    check_pid(PidIn,       8'h69);
    check_pid(PidSof,      8'ha5);
    check_pid(PidSetup,    8'h2d);
    check_pid(PidData0,    8'hc3);
    check_pid(PidData1,    8'h4b);
    check_pid(PidData2,    8'h87);
    check_pid(PidMData,    8'h0f);
    check_pid(PidAck,      8'hd2);
    check_pid(PidNak,      8'h5a);
    check_pid(PidStall,    8'h1e);
    check_pid(PidNyet,     8'h96);
    check_pid(PidPreErr,   8'h3c);
    check_pid(PidSplit,    8'h78);
    check_pid(PidPing,     8'hb4);
    check_pid(PidReserved, 8'hf0);

    // Of the 256 bytes, only the 16 whose halves are complements may pass.
    accepted = 0;
    for (int unsigned i = 0; i < 256; i++) begin
      if (pid_byte_ok(8'(i))) begin
        accepted++;
        if ((i >> 4) + (i & 15) != 15) begin
          $display("ERROR: 0x%02x accepted", i);
          errors++;
        end
      end
    end
    if (accepted != 16) begin
      $display("ERROR: %0d bytes accepted, expected 16", accepted);
      errors++;
    end

    if (txcmd_packet(PidSof) != 8'h45 || txcmd_packet(PidData1) != 8'h4b) begin
      $display("ERROR: txcmd_packet: 0x%02x 0x%02x", txcmd_packet(PidSof), txcmd_packet(PidData1));
      errors++;
    end

    // A SETUP to address 0 endpoint 0 is 2d 00 10 on the bus, and the SOF of frame 1 is a5 01 e8.
    if (crc5_token(11'h000) != 5'h02 || crc5_token(11'h001) != 5'h1d) begin
      $display("ERROR: crc5_token: 0x%02x 0x%02x", crc5_token(11'h000), crc5_token(11'h001));
      errors++;
    end
    for (int unsigned i = 0; i < 2048; i++) begin
      check_crc5_residual(24'({crc5_token(11'(i)), 11'(i)}), 16);
    end
    for (int unsigned i = 0; i < 1 << 19; i++) begin
      check_crc5_residual({crc5_split(19'(i)), 19'(i)}, 24);
    end

    for (int unsigned i = 0; i < 1000; i++) begin
      check_crc16_residual($urandom_range(64));
    end

    if (errors == 0) $display("PASS usb_ehci_pkg_tb");
    else $display("FAIL usb_ehci_pkg_tb: %0d errors", errors);
    $finish;
  end

endmodule
