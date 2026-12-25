// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// What the result of a transaction changes in the overlay of a queue head (EHCI 1.0 sections 4.9,
// 4.10.3, 4.10.4, 4.11, 4.12.1, 4.12.2 and 4.15.1), and which interrupts it causes. Combinational.
//
// A transfer through a hub's translator goes on only with the answer to a complete-split. Until
// then only the state changes that says which of the two splits is next. An interrupt IN's data may
// come in parts, with one complete-split after another.

module usb_ehci_qtd
  import usb_ehci_pkg::*;
(
  input  qtd_token_t  token_i,
  input  logic        split_i,       // through a hub's translator
  input  logic        interrupt_i,   // an interrupt endpoint, which has no PING
  input  logic [6:0]  got_i,         // bytes received with the complete-splits before
  input  logic        last_i,        // no other complete-split is to come
  input  logic [11:0] offset_i,      // in the page that c_page points to
  input  logic [10:0] max_packet_i,
  input  logic [3:0]  nak_reload_i,  // RL, 0 for no limit
  input  logic [3:0]  nak_cnt_i,
  input  xact_rsp_t   rsp_i,         // of a PING if ping_o is high

  output logic [10:0] len_o,         // payload expected: the rest, or a whole packet
  output logic        ping_o,        // the next transaction is a PING, not an OUT
  output qtd_token_t  token_o,
  output logic [11:0] offset_o,
  output logic [3:0]  nak_cnt_o,
  output logic        moved_o,       // the transfer has gone on, if only by an empty packet
  output logic        part_o,        // this is not all of the packet
  output logic        again_o,       // send the same complete-split again at once
  output logic        retired_o,     // the qTD is complete, or the queue halted
  output logic        usbint_o,      // for USBSTS
  output logic        usberrint_o
);

  logic        is_in, clean;
  logic        start, complete;  // the kind of split, if any
  logic        repeated, nak, stall, babble, error;
  logic        accepted, waiting;  // by the translator, and it has no result yet
  logic [10:0] in_len, moved_len;
  logic [12:0] offset_sum;

  assign start    = split_i && !token_i.split;
  assign complete = split_i && token_i.split;

  assign is_in  = (token_i.pid == QtdPidIn);
  assign in_len = 11'(got_i) + rsp_i.len;
  assign len_o  = (token_i.total < 15'(max_packet_i)) ? token_i.total[10:0] : max_packet_i;
  assign clean  = (rsp_i.flags == '0);
  assign ping_o = (token_i.pid == QtdPidOut) && token_i.ping && !split_i &&
                  !interrupt_i;

  // Exactly one of these is what happened.
  always_comb begin
    moved_o  = 1'b0;
    part_o   = 1'b0;
    repeated = 1'b0;
    nak      = 1'b0;
    stall    = 1'b0;
    babble   = 1'b0;
    error    = 1'b0;
    accepted = 1'b0;
    waiting  = 1'b0;
    if (start && interrupt_i) begin
      // It has no answer. If it went wrong the complete-splits show it.
      accepted = 1'b1;
    end else if (is_in && rsp_i.flags.overflow) begin
      babble = 1'b1;
    end else if (!clean) begin
      error = 1'b1;
    end else if (start) begin
      unique case (rsp_i.pid)
        PidAck:  accepted = 1'b1;
        PidNak:  nak = 1'b1;
        default: error = 1'b1;
      endcase
    end else begin
      unique case (rsp_i.pid)
        PidAck: begin
          moved_o = !is_in && !ping_o;
          error   = is_in;
        end
        PidNyet: begin
          waiting = complete && !(interrupt_i && last_i);
          moved_o = (token_i.pid == QtdPidOut) && !ping_o && !complete;
          error   = !moved_o && !waiting;
        end
        PidNak: begin
          nak   = (token_i.pid != QtdPidSetup);
          error = !nak;
        end
        PidStall: stall = 1'b1;
        PidMData: begin
          part_o = complete && interrupt_i && is_in && in_len <= len_o;
          babble = complete && interrupt_i && is_in && in_len > len_o;
          error  = !part_o && !babble;
        end
        PidData0, PidData1: begin
          if (!is_in) begin
            error = 1'b1;
          end else if (rsp_i.pid != (token_i.data1 ? PidData1 : PidData0)) begin
            // A packet that we have already: the device didn't get our ACK.
            repeated = 1'b1;
          end else begin
            babble  = (in_len > len_o);
            moved_o = !babble;
          end
        end
        default: error = 1'b1;
      endcase
    end
  end

  logic retry;  // the same complete-split again
  logic unused_repeated;
  assign unused_repeated = repeated;  // it changes nothing

  assign moved_len  = is_in ? in_len : len_o;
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
    end
    // Errors count only when they come one after another, and those of a SETUP through both splits.
    if (token_i.cerr != '0 &&
        (moved_o || (split_i && interrupt_i && nak) ||
         (!interrupt_i && (accepted || waiting) && token_i.pid != QtdPidSetup))) begin
      token_o.cerr = 2'd3;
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

    // After an error the translator still has the result, and only this queue head may ask for it
    // before it does something else. A NAK is an answer, also where it is wrong.
    // An interrupt transaction is over with any answer.
    // Without a limit on errors the others in the asynchronous list must have their turn.
    retry   = complete && error && !(clean && (rsp_i.pid == PidNak || interrupt_i)) &&
              !token_o.halted;
    again_o = retry && (interrupt_i || token_i.cerr != '0);
    if (split_i) begin
      token_o.split = accepted || waiting || part_o || retry;
    end

    // After an OUT that the device didn't take, or won't take another after, ask first.
    if (token_i.pid == QtdPidOut && !stall && !split_i && !interrupt_i) begin
      token_o.ping = !(clean && rsp_i.pid == PidAck);
    end
  end

  // While the transfer goes on NAKs count anew. EHCI asks for it only after a NYET.
  always_comb begin
    nak_cnt_o = nak_cnt_i;
    if (nak_reload_i != '0) begin
      if (moved_o) begin
        nak_cnt_o = nak_reload_i;
      end else if ((nak && !complete) || waiting) begin
        nak_cnt_o = nak_cnt_i - 4'd1;
      end
    end
  end

  // A short packet is one that ends the qTD with bytes left.
  assign usbint_o    = retired_o && (token_i.ioc || (moved_o && token_o.total != '0));
  assign usberrint_o = token_o.halted;

endmodule
