// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// What the result of an isochronous transaction changes in its descriptor (EHCI 1.0 sections 4.7.1,
// 4.12.3.3 and 4.15.1), and which interrupts it causes. Combinational.
//
// The transaction of an iTD is over with one try, good or bad. The packet of an IN counts with any
// data PID, as there is no toggle.
//
// An siTD is for a full-speed endpoint behind a hub's translator. An OUT has only start-splits, one
// for each 188 bytes of its packet. An IN has a start-split, and then complete-splits that bring
// the packet in parts, until one brings the last part or none is left. A complete-split without a
// valid answer is sent again at once, up to two times.

module usb_ehci_iso
  import usb_ehci_pkg::*;
(
  input  qtd_token_t  token_i,      // the descriptor's fields, in the places of a qTD's
  input  logic        high_bw_i,    // iTD: it should have more than this one packet
  input  logic        split_i,      // it is an siTD
  input  logic [11:0] offset_i,     // siTD: in the page that c_page points to
  input  logic [4:0]  position_i,   // siTD: TP and T-count
  input  logic [10:0] sent_i,       // siTD, OUT: bytes in this start-split
  input  logic        last_i,       // siTD, IN: no other complete-split is to come
  input  logic        last_try_i,   // siTD, IN: it has been sent again two times
  input  xact_rsp_t   rsp_i,

  output qtd_token_t  token_o,      // for an iTD's IN, total is what was received
  output logic [11:0] offset_o,
  output logic [4:0]  position_o,
  output logic        store_o,      // the payload received goes to memory
  output logic        again_o,      // send the same complete-split again at once
  output logic        usbint_o,     // for USBSTS
  output logic        usberrint_o
);

  // TP (table 3-12)
  localparam logic [1:0] TpAll   = 2'd0;
  localparam logic [1:0] TpBegin = 2'd1;
  localparam logic [1:0] TpMid   = 2'd2;
  localparam logic [1:0] TpEnd   = 2'd3;

  logic is_in, complete, clean, is_data, babble, good;
  assign is_in    = (token_i.pid == QtdPidIn);
  assign complete = split_i && is_in && token_i.split;
  assign clean    = (rsp_i.flags == '0);
  assign is_data  = clean && (rsp_i.pid[1:0] == 2'b11);
  assign babble   = is_in && rsp_i.flags.overflow;
  assign good     = clean && (!is_in || is_data);

  // Bytes by which an siTD goes on
  logic [10:0] moved;
  logic [12:0] offset_sum;
  assign moved      = is_in ? rsp_i.len : sent_i;
  assign offset_sum = 13'(offset_i) + 13'(moved);

  logic part, final_part, nyet, error;
  assign part       = is_data && rsp_i.pid == PidMData;
  assign final_part = is_data && (rsp_i.pid == PidData0 || rsp_i.pid == PidData1);
  assign nyet       = clean && rsp_i.pid == PidNyet;
  assign error      = clean && rsp_i.pid == PidPreErr;  // the translator's

  always_comb begin
    token_o     = token_i;
    offset_o    = offset_i;
    position_o  = position_i;
    store_o     = 1'b0;
    again_o     = 1'b0;
    usberrint_o = 1'b0;
    if (!split_i) begin
      token_o.active = 1'b0;
      if (is_in) begin
        token_o.total = good ? 15'(rsp_i.len) : '0;
      end
      if (babble) begin
        token_o.babble = 1'b1;
      end else if (!good || high_bw_i) begin
        token_o.xact_err = 1'b1;
      end
      store_o     = good && is_in && rsp_i.len != '0;
      usberrint_o = !good || high_bw_i;
    end else if (!clean && !complete) begin
      // It was not sent whole.
      token_o.active   = 1'b0;
      token_o.xact_err = 1'b1;
      usberrint_o      = 1'b1;
    end else if (!complete && is_in) begin
      token_o.split = 1'b1;
    end else if (!complete || part || final_part) begin
      store_o        = is_in && rsp_i.len != '0;
      token_o.total  = token_i.total - 15'(moved);
      token_o.c_page = token_i.c_page | 3'(offset_sum[12]);
      offset_o       = offset_sum[11:0];
      if (!is_in) begin
        token_o.active  = (position_i[2:0] > 3'd1);
        position_o[2:0] = position_i[2:0] - 3'd1;
        // Table 4-15
        if (position_i[4:3] == TpBegin || position_i[4:3] == TpMid) begin
          position_o[4:3] = (position_o[2:0] == 3'd1) ? TpEnd : TpMid;
        end else begin
          position_o[4:3] = TpAll;
        end
      end else if (final_part) begin
        token_o.active = 1'b0;
      end else if (last_i) begin
        token_o.active   = 1'b0;
        token_o.xact_err = 1'b1;
        usberrint_o      = 1'b1;
      end
    end else if (nyet) begin
      // After the last one: the hub has not seen the start-split. No bit says so.
      token_o.active = !last_i;
    end else if (babble || error) begin
      token_o.active = 1'b0;
      token_o.babble = token_i.babble || babble;
      token_o.halted = token_i.halted || error;  // here it is ERR
      usberrint_o    = 1'b1;
    end else if (!last_try_i) begin
      again_o = 1'b1;
    end else begin
      token_o.active   = 1'b0;
      token_o.xact_err = 1'b1;
      usberrint_o      = 1'b1;
    end
  end

  assign usbint_o = token_i.ioc && !token_o.active;

endmodule
