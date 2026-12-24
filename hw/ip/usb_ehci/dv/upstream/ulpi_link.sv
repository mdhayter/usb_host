// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Masahiro (https://github.com/masahiro-999).
//
// usb_ehci_ulpi with the module name and ports of the imported ulpi_link.v, for upstream_bench.sh.
//
// Ports from gateware/rtl/usb/ulpi_link.v in github.com/elixir-hls/atomvm-tang25k-usb-host at
// ed95c0125da7 (hw/vendor/elixir_hls_usb_host/rtl/ulpi_link.v).

module ulpi_link (
  input  logic        clk,
  input  logic        rst,

  input  logic        dir_i,
  input  logic        nxt_i,
  input  logic [7:0]  data_i,
  output logic [7:0]  data_o,
  output logic        data_oe,
  output logic        stp_o,

  input  logic        reg_req,
  input  logic        reg_we,
  input  logic [5:0]  reg_addr,
  input  logic [7:0]  reg_wdata,
  output logic        reg_done,
  output logic [7:0]  reg_rdata,

  input  logic        tx_valid,
  input  logic [7:0]  tx_data,
  input  logic        tx_last,
  output logic        tx_ack,
  output logic        tx_done,
  output logic        tx_abort,

  output logic [7:0]  rxcmd,
  output logic        rxcmd_valid,
  output logic        rx_active,
  output logic [7:0]  rx_data,
  output logic        rx_valid,
  output logic        rx_end,
  output logic        rx_err,

  output logic        busy,
  output logic [15:0] dbg
);

  usb_ehci_ulpi u_ulpi (
    .rst_ni        (!rst),
    .clk_i         (clk),
    .ulpi_dir_i    (dir_i),
    .ulpi_nxt_i    (nxt_i),
    .ulpi_data_i   (data_i),
    .ulpi_data_o   (data_o),
    .ulpi_data_oe_o(data_oe),
    .ulpi_stp_o    (stp_o),
    .reg_req_i     (reg_req),
    .reg_we_i      (reg_we),
    .reg_addr_i    (reg_addr),
    .reg_wdata_i   (reg_wdata),
    .reg_done_o    (reg_done),
    .reg_rdata_o   (reg_rdata),
    .tx_valid_i    (tx_valid),
    .tx_data_i     (tx_data),
    .tx_last_i     (tx_last),
    .tx_ack_o      (tx_ack),
    .tx_done_o     (tx_done),
    .tx_abort_o    (tx_abort),
    .rx_cmd_o      (rxcmd),
    .rx_cmd_valid_o(rxcmd_valid),
    .rx_active_o   (rx_active),
    .rx_data_o     (rx_data),
    .rx_valid_o    (rx_valid),
    .rx_end_o      (rx_end),
    .rx_err_o      (rx_err),
    .busy_o        (busy),
    .dbg_o         (dbg)
  );

endmodule
