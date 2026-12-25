// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// What the result of an isochronous transaction changes in its descriptor (EHCI 1.0 sections 4.7.1
// and 4.15.1), and which interrupts it causes. Combinational.
//
// The transaction of an iTD is over with one try, good or bad. The packet of an IN counts with any
// data PID, as there is no toggle.

module usb_ehci_iso
  import usb_ehci_pkg::*;
(
  input  qtd_token_t  token_i,      // the descriptor's fields, in the places of a qTD's
  input  logic        high_bw_i,    // it should have more than this one packet
  input  xact_rsp_t   rsp_i,

  output qtd_token_t  token_o,      // for an IN, total is what was received
  output logic        store_o,      // the payload received goes to memory
  output logic        usbint_o,     // for USBSTS
  output logic        usberrint_o
);

  logic is_in, babble, good;
  assign is_in  = (token_i.pid == QtdPidIn);
  assign babble = is_in && rsp_i.flags.overflow;
  assign good   = (rsp_i.flags == '0) && (!is_in || rsp_i.pid[1:0] == 2'b11);

  always_comb begin
    token_o        = token_i;
    token_o.active = 1'b0;
    if (is_in) begin
      token_o.total = good ? 15'(rsp_i.len) : '0;
    end
    if (babble) begin
      token_o.babble = 1'b1;
    end else if (!good || high_bw_i) begin
      token_o.xact_err = 1'b1;
    end
  end

  assign store_o     = good && is_in && rsp_i.len != '0;
  assign usbint_o    = token_i.ioc;
  assign usberrint_o = !good || high_bw_i;

endmodule
