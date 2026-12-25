// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// The variant of usb_ehci with its DMA on AXI4, for a system whose memory is there. Its registers
// are on TL-UL.

`include "prim_assert.sv"

module usb_ehci_axi
  import usb_ehci_pkg::*;
  import usb_ehci_reg_pkg::*;
#(
  parameter int unsigned NumPorts         = 1,
  parameter int unsigned NumSlots         = 4,     // 1024-byte packet buffer slots
  parameter int unsigned IsoLead          = 1,     // microframes
  parameter int unsigned AsyncSleepCycles = 500,   // 10 us at 50 MHz
  parameter bit          Companion        = 1'b0,
  parameter bit          RootPortTt       = 1'b1,
  parameter logic [NumAlerts-1:0] AlertAsyncOn = {NumAlerts{1'b1}},
  // Number of cycles a differential skew is tolerated on the alert signal
  parameter int unsigned AlertSkewCycles  = 1,
  parameter int unsigned AxiDataWidth     = 64,
  localparam int unsigned AxiStrbWidth = AxiDataWidth / 8
) (
  input  logic                                      clk_i,
  input  logic                                      rst_ni,
  input  logic                                      clk_usb_i,   // the first port's PHY; may stop
  input  logic                                      rst_usb_ni,
  input  logic                                      clk_usb1_i,  // the second port's PHY
  input  logic                                      rst_usb1_ni,
  // Scan
  input  logic                                      scan_rst_ni,
  input  prim_mubi_pkg::mubi4_t                     scanmode_i,

  // Registers (named tl_d_*, as in any block that also has a host port)
  input  tlul_pkg::tl_h2d_t                         tl_d_i,
  output tlul_pkg::tl_d2h_t                         tl_d_o,

  // DMA
  output logic                                      axi_awvalid_o,
  input  logic                                      axi_awready_i,
  output logic [31:0]                               axi_awaddr_o,
  output logic [7:0]                                axi_awlen_o,
  output logic [2:0]                                axi_awsize_o,
  output logic [1:0]                                axi_awburst_o,
  output logic [3:0]                                axi_awcache_o,
  output logic [2:0]                                axi_awprot_o,
  output logic                                      axi_wvalid_o,
  input  logic                                      axi_wready_i,
  output logic [AxiDataWidth-1:0]                   axi_wdata_o,
  output logic [AxiStrbWidth-1:0]                   axi_wstrb_o,
  output logic                                      axi_wlast_o,
  input  logic                                      axi_bvalid_i,
  output logic                                      axi_bready_o,
  input  logic [1:0]                                axi_bresp_i,
  output logic                                      axi_arvalid_o,
  input  logic                                      axi_arready_i,
  output logic [31:0]                               axi_araddr_o,
  output logic [7:0]                                axi_arlen_o,
  output logic [2:0]                                axi_arsize_o,
  output logic [1:0]                                axi_arburst_o,
  output logic [3:0]                                axi_arcache_o,
  output logic [2:0]                                axi_arprot_o,
  input  logic                                      axi_rvalid_i,
  output logic                                      axi_rready_o,
  input  logic [AxiDataWidth-1:0]                   axi_rdata_i,
  input  logic [1:0]                                axi_rresp_i,
  input  logic                                      axi_rlast_i,

  // Alerts and interrupts
  input  prim_alert_pkg::alert_rx_t [NumAlerts-1:0] alert_rx_i,
  output prim_alert_pkg::alert_tx_t [NumAlerts-1:0] alert_tx_o,
  output logic                                      intr_ehci_o,
  output logic                                      intr_phy_lost_o,

  // Root-hub ports, each in its PHY's clock domain (usb_overcurrent_i is asynchronous)
  output utmi_req_t [NumPorts-1:0]                  utmi_req_o,
  input  utmi_rsp_t [NumPorts-1:0]                  utmi_rsp_i,
  output logic [NumPorts-1:0]                       utmi_rst_n_o,  // for the PHY adapter
  output phy_reg_req_t [NumPorts-1:0]               phy_reg_req_o,
  input  phy_reg_rsp_t [NumPorts-1:0]               phy_reg_rsp_i,
  input  logic [NumPorts-1:0]                       usb_overcurrent_i,

  // The companion controller's ports, in the clk_usb_i domain
  input  logic [NumPorts-1:0]                       companion_tx_d_i,
  input  logic [NumPorts-1:0]                       companion_tx_se0_i,
  input  logic [NumPorts-1:0]                       companion_tx_oe_i,
  output logic [NumPorts-1:0]                       companion_rx_dp_o,
  output logic [NumPorts-1:0]                       companion_rx_dn_o,
  output logic [NumPorts-1:0]                       companion_rx_d_o,
  input  logic [NumPorts-1:0]                       companion_power_i,
  output logic [NumPorts-1:0]                       companion_overcurrent_o
);

  if (Companion) begin : gen_no_companion
    $error("usb_ehci_axi: there is no companion interface yet");
  end

  logic        dma_req_valid, dma_req_ready;
  dma_req_t    dma_req;
  logic        dma_wvalid, dma_wready;
  logic [31:0] dma_wdata;
  logic [3:0]  dma_wstrb;
  logic        dma_rsp_valid;
  dma_rsp_t    dma_rsp;
  logic        dma_idle, dma_err;
  logic [31:0] dma_err_addr;

  usb_ehci_core #(
    .NumPorts        (NumPorts),
    .NumSlots        (NumSlots),
    .IsoLead         (IsoLead),
    .AsyncSleepCycles(AsyncSleepCycles),
    .RootPortTt      (RootPortTt),
    .AlertAsyncOn    (AlertAsyncOn),
    .AlertSkewCycles (AlertSkewCycles)
  ) u_core (
    .clk_i,
    .rst_ni,
    .clk_usb_i,
    .rst_usb_ni,
    .clk_usb1_i,
    .rst_usb1_ni,
    .scan_rst_ni,
    .scanmode_i,
    .tl_d_i,
    .tl_d_o,
    .dma_req_valid_o(dma_req_valid),
    .dma_req_ready_i(dma_req_ready),
    .dma_req_o      (dma_req),
    .dma_wvalid_o   (dma_wvalid),
    .dma_wready_i   (dma_wready),
    .dma_wdata_o    (dma_wdata),
    .dma_wstrb_o    (dma_wstrb),
    .dma_rsp_valid_i(dma_rsp_valid),
    .dma_rsp_i      (dma_rsp),
    .dma_idle_i     (dma_idle),
    .dma_err_i      (dma_err),
    .dma_err_addr_i (dma_err_addr),
    .dma_intg_err_i (1'b0),
    .alert_rx_i,
    .alert_tx_o,
    .intr_ehci_o,
    .intr_phy_lost_o,
    .utmi_req_o,
    .utmi_rsp_i,
    .utmi_rst_n_o,
    .phy_reg_req_o,
    .phy_reg_rsp_i,
    .usb_overcurrent_i
  );

  usb_ehci_dma_axi #(
    .DataWidth(AxiDataWidth)
  ) u_dma (
    .clk_i,
    .rst_ni,
    .req_valid_i(dma_req_valid),
    .req_ready_o(dma_req_ready),
    .req_i      (dma_req),
    .wvalid_i   (dma_wvalid),
    .wready_o   (dma_wready),
    .wdata_i    (dma_wdata),
    .wstrb_i    (dma_wstrb),
    .rsp_valid_o(dma_rsp_valid),
    .rsp_o      (dma_rsp),
    .idle_o     (dma_idle),
    .err_o      (dma_err),
    .err_addr_o (dma_err_addr),
    .axi_awvalid_o,
    .axi_awready_i,
    .axi_awaddr_o,
    .axi_awlen_o,
    .axi_awsize_o,
    .axi_awburst_o,
    .axi_awcache_o,
    .axi_awprot_o,
    .axi_wvalid_o,
    .axi_wready_i,
    .axi_wdata_o,
    .axi_wstrb_o,
    .axi_wlast_o,
    .axi_bvalid_i,
    .axi_bready_o,
    .axi_bresp_i,
    .axi_arvalid_o,
    .axi_arready_i,
    .axi_araddr_o,
    .axi_arlen_o,
    .axi_arsize_o,
    .axi_arburst_o,
    .axi_arcache_o,
    .axi_arprot_o,
    .axi_rvalid_i,
    .axi_rready_o,
    .axi_rdata_i,
    .axi_rresp_i,
    .axi_rlast_i
  );

  // Without a companion its line stays idle (J).
  assign companion_rx_dp_o       = '1;
  assign companion_rx_dn_o       = '0;
  assign companion_rx_d_o        = '1;
  assign companion_overcurrent_o = '0;

  logic unused_inputs;
  assign unused_inputs = ^{companion_tx_d_i, companion_tx_se0_i, companion_tx_oe_i,
                           companion_power_i};

  ////////////////
  // Assertions //
  ////////////////

  `ASSERT_KNOWN(TlDValidKnown_A, tl_d_o.d_valid)
  `ASSERT_KNOWN(TlAReadyKnown_A, tl_d_o.a_ready)
  `ASSERT_KNOWN(AxiAwValidKnown_A, axi_awvalid_o)
  `ASSERT_KNOWN(AxiWValidKnown_A, axi_wvalid_o)
  `ASSERT_KNOWN(AxiBReadyKnown_A, axi_bready_o)
  `ASSERT_KNOWN(AxiArValidKnown_A, axi_arvalid_o)
  `ASSERT_KNOWN(AxiRReadyKnown_A, axi_rready_o)
  `ASSERT_KNOWN(AlertTxKnown_A, alert_tx_o)
  `ASSERT_KNOWN(IntrEhciKnown_A, intr_ehci_o)
  `ASSERT_KNOWN(IntrPhyLostKnown_A, intr_phy_lost_o)
  `ASSERT_KNOWN(UtmiReqKnown_A, utmi_req_o[0], clk_usb_i, !rst_usb_ni)
  if (NumPorts > 1) begin : gen_port1_asserts
    `ASSERT_KNOWN(UtmiReq1Known_A, utmi_req_o[1], clk_usb1_i, !rst_usb1_ni)
  end

endmodule
