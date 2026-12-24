// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Masahiro (https://github.com/masahiro-999).
//
// usb_ehci_xact with the module name and ports of the imported usb_xact.v, for upstream_bench.sh.
//
// Ports from gateware/rtl/usb/usb_xact.v in github.com/elixir-hls/atomvm-tang25k-usb-host at
// ed95c0125da7 (hw/vendor/elixir_hls_usb_host/rtl/usb_xact.v).

module usb_xact (
  input  logic        clk,
  input  logic        rst,

  input  logic        start,
  input  logic [1:0]  kind,
  input  logic [6:0]  addr,
  input  logic [3:0]  endp,
  input  logic        data1,
  input  logic [9:0]  len,
  input  logic [22:0] split,

  input  logic        sof_en,
  input  logic [15:0] uf_timer,

  output logic        tx_valid,
  output logic [7:0]  tx_data,
  output logic        tx_last,
  input  logic        tx_ack,
  input  logic        tx_done,
  input  logic        tx_abort,

  input  logic        rx_active,
  input  logic        rx_valid,
  input  logic [7:0]  rx_data,
  input  logic        rx_end,
  input  logic        rx_err,

  output logic [8:0]  buf_tx_raddr,
  input  logic [7:0]  buf_tx_rbyte,
  output logic        buf_rx_we,
  output logic [8:0]  buf_rx_waddr,
  output logic [7:0]  buf_rx_wbyte,

  output logic        busy,
  output logic        done,
  output logic [7:0]  pid,
  output logic [9:0]  rx_len,
  output logic [5:0]  flags,
  output logic [15:0] count
);

  usb_ehci_xact u_xact (
    .clk_i         (clk),
    .rst_ni        (!rst),
    .start_i       (start),
    .kind_i        (usb_ehci_pkg::xact_kind_e'(kind)),
    .addr_i        (addr),
    .endp_i        (endp),
    .data1_i       (data1),
    .len_i         (len),
    .split_i       (split),
    .sof_en_i      (sof_en),
    .uf_timer_i    (uf_timer),
    .tx_valid_o    (tx_valid),
    .tx_data_o     (tx_data),
    .tx_last_o     (tx_last),
    .tx_ack_i      (tx_ack),
    .tx_done_i     (tx_done),
    .tx_abort_i    (tx_abort),
    .rx_active_i   (rx_active),
    .rx_valid_i    (rx_valid),
    .rx_data_i     (rx_data),
    .rx_end_i      (rx_end),
    .rx_err_i      (rx_err),
    .buf_tx_raddr_o(buf_tx_raddr),
    .buf_tx_rdata_i(buf_tx_rbyte),
    .buf_rx_we_o   (buf_rx_we),
    .buf_rx_waddr_o(buf_rx_waddr),
    .buf_rx_wdata_o(buf_rx_wbyte),
    .busy_o        (busy),
    .done_o        (done),
    .pid_o         (pid),
    .rx_len_o      (rx_len),
    .flags_o       (flags),
    .count_o       (count)
  );

endmodule
