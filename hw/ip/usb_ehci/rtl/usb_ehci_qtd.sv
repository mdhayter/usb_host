// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// What the result of a transaction changes in the overlay of a queue head (EHCI 1.0 section 4.10.3
// and 4.10.4). Combinational.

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
  output logic        retired_o      // the qTD is complete
);

  logic        is_in, clean;
  logic [10:0] moved_len;
  logic [12:0] offset_sum;

  assign is_in = (token_i.pid == QtdPidIn);
  assign len_o = (token_i.total < 15'(max_packet_i)) ? token_i.total[10:0] : max_packet_i;
  assign clean = (rsp_i.flags == '0);

  // An IN with the wrong toggle is a packet that we have already: the device didn't get our ACK.
  always_comb begin
    if (is_in) begin
      moved_o = clean && rsp_i.pid == (token_i.data1 ? PidData1 : PidData0) && rsp_i.len <= len_o;
    end else begin
      moved_o = clean && rsp_i.pid inside {PidAck, PidNyet};
    end
  end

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
    end
    token_o.active = token_i.active && !retired_o;
  end

endmodule
