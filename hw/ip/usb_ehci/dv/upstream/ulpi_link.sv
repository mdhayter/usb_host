// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Masahiro (https://github.com/masahiro-999).
//
// usb_ehci_ulpi with the module name and ports of the imported ulpi_link.v, for upstream_bench.sh.
//
// The original has its client's packets start with a TXCMD, keeps the gap after them, and leaves
// the PHY's control registers to software. The adapter has a UTMI+ client, which does these things.
// This wrapper is that client: it also turns the software's writes of Function Control and OTG
// Control into UTMI+ control signals.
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

  import usb_ehci_pkg::*;

  // Cycles from STP to the client's next packet, as in the original
  localparam logic [4:0] GapCycles = 5'd18;

  utmi_req_t  utmi_req;
  utmi_rsp_t  utmi_rsp;
  logic [7:0] func_q, otg_q, ulpi_oe;
  logic       ctrl_write, ctrl_wait_q, ctrl_done;
  logic       adapter_done, tx_lost;
  logic       first_q, sending_q, last_q;  // last_q: the last byte is taken, and STP follows
  logic       offered, nopid;
  logic [4:0] gap_q;
  logic       rx_active_q;

  usb_ehci_ulpi #(
    .PhyCfg(UlpiPhyUsb3300)
  ) u_ulpi (
    .rst_ni        (!rst),
    .clk_i         (clk),
    .utmi_req_i    (utmi_req),
    .utmi_rsp_o    (utmi_rsp),
    .tx_lost_o     (tx_lost),
    .reg_req_i     (reg_req && !ctrl_write),
    .reg_we_i      (reg_we),
    .reg_addr_i    (reg_addr),
    .reg_wdata_i   (reg_wdata),
    .reg_done_o    (adapter_done),
    .reg_rdata_o   (reg_rdata),
    .ulpi_dir_i    (dir_i),
    .ulpi_nxt_i    (nxt_i),
    .ulpi_data_i   (data_i),
    .ulpi_data_o   (data_o),
    .ulpi_data_oe_o(ulpi_oe),
    .ulpi_stp_o    (stp_o)
  );

  assign data_oe = ulpi_oe[7];  // all bits are the same outside the serial mode

  // Software's writes of the control registers. One is done when the adapter has no more to write.
  assign ctrl_write = reg_we && (reg_addr == UlpiRegFuncCtrl || reg_addr == UlpiRegOtgCtrl);
  assign ctrl_done  = ctrl_wait_q && u_ulpi.phy_ok_q && !u_ulpi.ctrl_pend;
  assign reg_done   = adapter_done || ctrl_done;

  // Packets: the TXCMD becomes the identifier's byte, or nothing if it is the one without.
  assign offered  = tx_valid && (gap_q == '0) && !last_q;
  assign nopid    = first_q && (tx_data == TxCmdNoPid);
  assign tx_ack   = offered && (nopid || utmi_rsp.tx_ready);
  assign tx_done  = sending_q && stp_o && !tx_lost;
  assign tx_abort = tx_lost;

  always_comb begin
    utmi_req             = '0;
    utmi_req.tx_valid    = offered && !nopid;
    utmi_req.tx_data     = first_q ? pid_byte(pid_e'(tx_data[3:0])) : tx_data;
    utmi_req.xcvr_select = xcvr_select_e'(func_q[1:0]);
    utmi_req.term_select = func_q[2];
    utmi_req.op_mode     = op_mode_e'(func_q[4:3]);
    utmi_req.suspend_n   = func_q[6];
    utmi_req.dp_pulldown = otg_q[1];
    utmi_req.dm_pulldown = otg_q[2];
    utmi_req.drv_vbus    = otg_q[5];
  end

  // Received packets
  assign rx_active = utmi_rsp.rx_active;
  assign rx_data   = utmi_rsp.rx_data;
  assign rx_valid  = utmi_rsp.rx_valid;
  assign rx_err    = utmi_rsp.rx_error;
  assign rx_end    = rx_active_q && !utmi_rsp.rx_active;
  assign rxcmd     = {4'h0, {2{utmi_rsp.vbus_valid}}, utmi_rsp.line_state};

  always_ff @(posedge clk) begin
    if (rst) begin
      func_q      <= 8'h41;
      otg_q       <= 8'h06;
      ctrl_wait_q <= 1'b0;
      first_q     <= 1'b1;
      sending_q   <= 1'b0;
      last_q      <= 1'b0;
      gap_q       <= '0;
      rx_active_q <= 1'b0;
    end else begin
      if (reg_req && ctrl_write) begin
        ctrl_wait_q <= 1'b1;
        if (reg_addr == UlpiRegFuncCtrl) begin
          func_q <= reg_wdata;
        end else begin
          otg_q <= reg_wdata;
        end
      end else if (ctrl_done) begin
        ctrl_wait_q <= 1'b0;
      end
      if (tx_ack) begin
        first_q   <= tx_last;
        sending_q <= 1'b1;
        last_q    <= tx_last;
      end
      if (tx_done || tx_abort) begin
        sending_q <= 1'b0;
        last_q    <= 1'b0;
        gap_q     <= GapCycles;
      end else if (gap_q != '0) begin
        gap_q <= gap_q - 5'd1;
      end
      rx_active_q <= utmi_rsp.rx_active;
    end
  end

  assign rxcmd_valid = 1'b0;
  assign busy        = sending_q || ctrl_wait_q;
  assign dbg         = '0;

endmodule
