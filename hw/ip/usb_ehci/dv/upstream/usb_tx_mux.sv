// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Masahiro (https://github.com/masahiro-999).
//
// usb_ehci_tx_arb with the module name and ports of the imported usb_tx_mux.v, for
// upstream_bench.sh.
//
// Ports from gateware/rtl/usb/usb_tx_mux.v in github.com/elixir-hls/atomvm-tang25k-usb-host at
// ed95c0125da7 (hw/vendor/elixir_hls_usb_host/rtl/usb_tx_mux.v).

module usb_tx_mux (
  input  logic        clk,
  input  logic        rst,
  input  logic [2:0]  s_valid,
  input  logic [23:0] s_data,
  input  logic [2:0]  s_last,
  output logic [2:0]  s_ack,
  output logic [2:0]  s_done,
  output logic [2:0]  s_abort,

  output logic        tx_valid,
  output logic [7:0]  tx_data,
  output logic        tx_last,
  input  logic        tx_ack,
  input  logic        tx_done,
  input  logic        tx_abort
);

  usb_ehci_tx_arb u_tx_arb (
    .clk_i      (clk),
    .rst_ni     (!rst),
    .src_valid_i(s_valid),
    .src_data_i (s_data),
    .src_last_i (s_last),
    .src_ack_o  (s_ack),
    .src_done_o (s_done),
    .src_abort_o(s_abort),
    .tx_valid_o (tx_valid),
    .tx_data_o  (tx_data),
    .tx_last_o  (tx_last),
    .tx_ack_i   (tx_ack),
    .tx_done_i  (tx_done),
    .tx_abort_i (tx_abort)
  );

endmodule
