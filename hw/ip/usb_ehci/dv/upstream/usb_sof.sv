// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Masahiro (https://github.com/masahiro-999).
//
// usb_ehci_frame_timer with the module name and ports of the imported usb_sof.v, for
// upstream_bench.sh.
//
// Ports from gateware/rtl/usb/usb_sof.v in github.com/elixir-hls/atomvm-tang25k-usb-host at
// ed95c0125da7 (hw/vendor/elixir_hls_usb_host/rtl/usb_sof.v).

module usb_sof (
  input  logic        clk,
  input  logic        rst,
  input  logic        en,
  input  logic        frame_load,
  input  logic [10:0] frame_init,
  input  logic [15:0] uframe_cyc,

  output logic        tx_valid,
  output logic [7:0]  tx_data,
  output logic        tx_last,
  input  logic        tx_ack,
  input  logic        tx_done,
  input  logic        tx_abort,

  output logic [10:0] frame,
  output logic [2:0]  uframe,
  output logic        sof_pulse,
  output logic [15:0] uf_timer,
  output logic [15:0] sent,
  output logic [15:0] missed
);

  usb_ehci_frame_timer u_frame_timer (
    .clk_i          (clk),
    .rst_ni         (!rst),
    .en_i           (en),
    .frame_load_i   (frame_load),
    .frame_init_i   (frame_init),
    .uframe_cycles_i(uframe_cyc),
    .tx_valid_o     (tx_valid),
    .tx_data_o      (tx_data),
    .tx_last_o      (tx_last),
    .tx_ack_i       (tx_ack),
    .tx_done_i      (tx_done),
    .tx_abort_i     (tx_abort),
    .frame_o        (frame),
    .uframe_o       (uframe),
    .sof_pulse_o    (sof_pulse),
    .uf_timer_o     (uf_timer),
    .sent_o         (sent),
    .missed_o       (missed)
  );

endmodule
