// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Masahiro (https://github.com/masahiro-999).
//
// usb_ehci_chirp with the module name and ports of the imported usb_hs_chirp.v, for
// upstream_bench.sh.
//
// Ports from gateware/rtl/usb/usb_hs_chirp.v in github.com/elixir-hls/atomvm-tang25k-usb-host at
// ed95c0125da7 (hw/vendor/elixir_hls_usb_host/rtl/usb_hs_chirp.v).

module usb_hs_chirp (
  input  logic        clk,
  input  logic        rst,
  input  logic        arm,
  input  logic [1:0]  linestate,
  input  logic [15:0] seg_len,
  input  logic [2:0]  min_pairs,

  output logic        tx_valid,
  output logic [7:0]  tx_data,
  output logic        tx_last,
  input  logic        tx_ack,
  input  logic        tx_done,
  input  logic        tx_abort,

  output logic [7:0]  fires,
  output logic        k_seen,
  output logic        aborted,
  output logic        busy
);

  usb_ehci_chirp u_chirp (
    .clk_i           (clk),
    .rst_ni          (!rst),
    .arm_i           (arm),
    .line_state_i    (linestate),
    .segment_cycles_i(seg_len),
    .min_pairs_i     (min_pairs),
    .tx_valid_o      (tx_valid),
    .tx_data_o       (tx_data),
    .tx_last_o       (tx_last),
    .tx_ack_i        (tx_ack),
    .tx_done_i       (tx_done),
    .tx_abort_i      (tx_abort),
    .fires_o         (fires),
    .k_seen_o        (k_seen),
    .aborted_o       (aborted),
    .busy_o          (busy)
  );

endmodule
