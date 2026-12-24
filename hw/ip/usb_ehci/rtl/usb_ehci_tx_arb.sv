// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Masahiro (https://github.com/masahiro-999).
//
// Shares the link's transmit port between the three packet sources: the reset chirp, the frame
// timer's SOFs and the transactions, in that order of priority. The choice is made only at packet
// boundaries: once a source's first byte (its TXCMD) is taken, the source owns the port until
// tx_done_i or tx_abort_i. Until then a source of higher priority can still take its place.
//
// Derived from gateware/rtl/usb/usb_tx_mux.v in github.com/elixir-hls/atomvm-tang25k-usb-host at
// ed95c0125da7 (hw/vendor/elixir_hls_usb_host/rtl/usb_tx_mux.v), restyled and changed for usb_ehci.

module usb_ehci_tx_arb (
  input  logic            clk_i,
  input  logic            rst_ni,

  // Sources: 0 is the chirp, 1 the SOFs and 2 the transactions.
  input  logic [2:0]      src_valid_i,
  input  logic [2:0][7:0] src_data_i,
  input  logic [2:0]      src_last_i,
  output logic [2:0]      src_ack_o,
  output logic [2:0]      src_done_o,
  output logic [2:0]      src_abort_o,

  // Link
  output logic            tx_valid_o,
  output logic [7:0]      tx_data_o,
  output logic            tx_last_o,
  input  logic            tx_ack_i,
  input  logic            tx_done_i,
  input  logic            tx_abort_i
);

  typedef enum logic [1:0] {
    SrcChirp = 2'd0,
    SrcSof   = 2'd1,
    SrcXact  = 2'd2,
    SrcNone  = 2'd3
  } src_e;

  src_e owner_q, owner_d;  // the source whose packet is on the link
  src_e pick;              // the source to go next
  src_e sel;               // the source connected to the link

  always_comb begin
    if (src_valid_i[SrcChirp]) begin
      pick = SrcChirp;
    end else if (src_valid_i[SrcSof]) begin
      pick = SrcSof;
    end else if (src_valid_i[SrcXact]) begin
      pick = SrcXact;
    end else begin
      pick = SrcNone;
    end
  end

  always_comb begin
    sel = owner_q;
    if (owner_q == SrcNone) begin
      sel = pick;
    end
  end

  always_comb begin
    tx_valid_o = 1'b0;
    tx_data_o  = '0;
    tx_last_o  = 1'b0;
    src_ack_o  = '0;
    if (sel != SrcNone) begin
      tx_valid_o     = src_valid_i[sel];
      tx_data_o      = src_data_i[sel];
      tx_last_o      = src_last_i[sel];
      src_ack_o[sel] = tx_ack_i;
    end
  end

  // Only an owner has a packet that can end.
  always_comb begin
    src_done_o  = '0;
    src_abort_o = '0;
    if (owner_q != SrcNone) begin
      src_done_o[owner_q]  = tx_done_i;
      src_abort_o[owner_q] = tx_abort_i;
    end
  end

  always_comb begin
    owner_d = owner_q;
    if (tx_done_i || tx_abort_i) begin
      owner_d = SrcNone;
    end else if (tx_ack_i && owner_q == SrcNone) begin
      owner_d = pick;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      owner_q <= SrcNone;
    end else begin
      owner_q <= owner_d;
    end
  end

endmodule
