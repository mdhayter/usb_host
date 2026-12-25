// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// What the result of a transaction changes in the overlay of a queue head (EHCI 1.0 sections
// 4.10.3, 4.10.4 and 4.15.1), and which interrupts it causes. Combinational.

module usb_ehci_qtd
  import usb_ehci_pkg::*;
(
  input  qtd_token_t  token_i,
  input  logic [11:0] offset_i,      // in the page that c_page points to
  input  logic [10:0] max_packet_i,
  input  xact_rsp_t   rsp_i,

  output logic [10:0] len_o,         // payload expected: the rest, or a whole packet
  output qtd_token_t  token_o,
  output logic [11:0] offset_o,
  output logic        moved_o,       // the transfer has gone on, if only by an empty packet
  output logic        retired_o,     // the qTD is complete, or the queue halted
  output logic        usbint_o,      // for USBSTS
  output logic        usberrint_o
);

  logic        is_in, clean;
  logic        repeated, nak, stall, babble, error;
  logic [10:0] moved_len;
  logic [12:0] offset_sum;

  assign is_in = (token_i.pid == QtdPidIn);
  assign len_o = (token_i.total < 15'(max_packet_i)) ? token_i.total[10:0] : max_packet_i;
  assign clean = (rsp_i.flags == '0);

  // Exactly one of these is what happened.
  always_comb begin
    moved_o  = 1'b0;
    repeated = 1'b0;
    nak      = 1'b0;
    stall    = 1'b0;
    babble   = 1'b0;
    error    = 1'b0;
    if (is_in && rsp_i.flags.overflow) begin
      babble = 1'b1;
    end else if (!clean) begin
      error = 1'b1;
    end else begin
      unique case (rsp_i.pid)
        PidAck: begin
          moved_o = !is_in;
          error   = is_in;
        end
        PidNyet: begin
          moved_o = (token_i.pid == QtdPidOut);
          error   = !moved_o;
        end
        PidNak: begin
          nak   = (token_i.pid != QtdPidSetup);
          error = !nak;
        end
        PidStall: stall = 1'b1;
        PidData0, PidData1: begin
          if (!is_in) begin
            error = 1'b1;
          end else if (rsp_i.pid != (token_i.data1 ? PidData1 : PidData0)) begin
            // A packet that we have already: the device didn't get our ACK.
            repeated = 1'b1;
          end else begin
            babble  = (rsp_i.len > len_o);
            moved_o = !babble;
          end
        end
        default: error = 1'b1;
      endcase
    end
  end

  logic unused_events;
  assign unused_events = ^{repeated, nak};  // they change nothing

  assign moved_len  = is_in ? rsp_i.len : len_o;
  assign offset_sum = 13'(offset_i) + 13'(moved_len);

  always_comb begin
    token_o   = token_i;
    offset_o  = offset_i;
    retired_o = 1'b0;
    if (moved_o) begin
      token_o.data1  = !token_i.data1;
      token_o.total  = token_i.total - 15'(moved_len);
      token_o.c_page = token_i.c_page + 3'(offset_sum[12]);
      offset_o       = offset_sum[11:0];
      retired_o      = (token_o.total == '0) || (is_in && moved_len < max_packet_i);
      // Errors count only when they come one after another.
      if (token_i.cerr != '0) begin
        token_o.cerr = 2'd3;
      end
    end
    if (error) begin
      token_o.xact_err = 1'b1;
      if (token_i.cerr != '0) begin
        token_o.cerr   = token_i.cerr - 2'd1;
        token_o.halted = (token_i.cerr == 2'd1);
      end
    end
    if (stall || babble) begin
      token_o.halted = 1'b1;
      token_o.babble = token_i.babble || babble;
    end
    if (token_o.halted) begin
      retired_o = 1'b1;
    end
    token_o.active = token_i.active && !retired_o;
  end

  // A short packet is one that ends the qTD with bytes left.
  assign usbint_o    = retired_o && (token_i.ioc || (moved_o && token_o.total != '0));
  assign usberrint_o = token_o.halted;

endmodule
