// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// What the EHCI registers do beyond holding a value: USBCMD's bits that the controller changes, the
// status and interrupt bits of USBSTS, the interrupt threshold, the address of a failed DMA access,
// and the reset values that USBCMD.HCRESET writes back. PORTSC and FRINDEX are not here.

`include "prim_assert.sv"

module usb_ehci_regs
  import usb_ehci_reg_pkg::*;
#(
  parameter bit RootPortTt = 1'b1  // without it USBMODE reads 0
) (
  input  logic                                    clk_i,
  input  logic                                    rst_ni,

  // Register block
  input  usb_ehci_reg2hw_t                        reg2hw_i,
  output usb_ehci_hw2reg_dma_err_addr_reg_t       dma_err_addr_o,
  output usb_ehci_hw2reg_usbcmd_reg_t             usbcmd_o,
  output usb_ehci_hw2reg_usbsts_reg_t             usbsts_o,
  output usb_ehci_hw2reg_usbintr_reg_t            usbintr_o,
  output usb_ehci_hw2reg_periodiclistbase_reg_t   periodiclistbase_o,
  output usb_ehci_hw2reg_asynclistaddr_reg_t      asynclistaddr_o,
  output usb_ehci_hw2reg_configflag_reg_t         configflag_o,
  output usb_ehci_hw2reg_usbmode_reg_t            usbmode_o,

  // Commands to the controller
  output logic                                    hc_reset_o,       // USBCMD.HCRESET
  input  logic                                    hc_reset_done_i,  // pulse: it is complete
  output logic                                    run_o,
  output logic                                    periodic_en_o,
  output logic                                    async_en_o,
  output logic                                    doorbell_o,       // USBCMD.IAAD

  // State of the controller
  input  logic                                    halted_i,
  input  logic                                    periodic_active_i,
  input  logic                                    async_active_i,
  input  logic                                    reclamation_i,
  input  logic                                    async_addr_we_i,  // the next queue head
  input  logic [31:5]                             async_addr_i,

  // Events, one pulse each
  input  logic                                    uframe_i,       // a microframe begins
  input  logic                                    usbint_i,
  input  logic                                    usberrint_i,
  input  logic                                    port_change_i,
  input  logic                                    rollover_i,
  input  logic                                    async_advance_i,  // the answer to doorbell_o
  input  logic                                    dma_err_i,
  input  logic [31:0]                             dma_err_addr_i,

  output logic                                    intr_o
);

  logic       hc_reset_q, hc_reset_d;
  logic       run_q, run_d;
  logic       periodic_en_q, periodic_en_d;
  logic       async_en_q, async_en_d;
  logic       doorbell_q, doorbell_d;
  logic [7:0] itc_q, itc_d;

  ////////////
  // USBCMD //
  ////////////

  // One write enable will do, since the register block refuses a write of only some of the bytes.
  logic cmd_we;
  assign cmd_we = reg2hw_i.usbcmd.rs.qe;

  always_comb begin
    hc_reset_d    = hc_reset_q && !hc_reset_done_i;
    run_d         = run_q;
    periodic_en_d = periodic_en_q;
    async_en_d    = async_en_q;
    doorbell_d    = doorbell_q && !async_advance_i;
    itc_d         = itc_q;
    if (cmd_we) begin
      hc_reset_d    = hc_reset_d || reg2hw_i.usbcmd.hcreset.q;
      run_d         = reg2hw_i.usbcmd.rs.q;
      periodic_en_d = reg2hw_i.usbcmd.pse.q;
      async_en_d    = reg2hw_i.usbcmd.ase.q;
      doorbell_d    = doorbell_d || reg2hw_i.usbcmd.iaad.q;  // only the controller clears it
      itc_d         = reg2hw_i.usbcmd.itc.q;
    end
    // A failed DMA access stops the controller (EHCI section 4.15.2.4).
    if (dma_err_i) begin
      run_d = 1'b0;
    end
    if (hc_reset_q) begin
      run_d         = 1'b0;
      periodic_en_d = 1'b0;
      async_en_d    = 1'b0;
      doorbell_d    = 1'b0;
      itc_d         = USB_EHCI_USBCMD_ITC_RESVAL;
    end
  end

  assign hc_reset_o    = hc_reset_q;
  assign run_o         = run_q;
  assign periodic_en_o = periodic_en_q;
  assign async_en_o    = async_en_q;
  assign doorbell_o    = doorbell_q;

  always_comb begin
    usbcmd_o           = '0;
    usbcmd_o.rs.d      = run_q;
    usbcmd_o.hcreset.d = hc_reset_q;
    usbcmd_o.pse.d     = periodic_en_q;
    usbcmd_o.ase.d     = async_en_q;
    usbcmd_o.iaad.d    = doorbell_q;
    usbcmd_o.itc.d     = itc_q;
  end

  /////////////////////////
  // Interrupt threshold //
  /////////////////////////

  // USBINT, USBERRINT and IAA wait for the end of an interval of ITC microframes (EHCI section
  // 4.15), or for the controller to halt, since there are no more microframes then.
  logic [7:0] uframe_cnt_q, uframe_cnt_d;
  logic       threshold;
  logic       usbint_q, usberrint_q, iaa_q;

  always_comb begin
    uframe_cnt_d = uframe_cnt_q;
    threshold    = halted_i;
    if (uframe_i) begin
      uframe_cnt_d = uframe_cnt_q + 8'd1;
      if (uframe_cnt_d >= itc_q) begin
        uframe_cnt_d = '0;
        threshold    = 1'b1;
      end
    end
  end

  ////////////
  // USBSTS //
  ////////////

  always_comb begin
    usbsts_o                = '0;
    usbsts_o.usbint.d       = 1'b1;
    usbsts_o.usbint.de      = threshold && (usbint_q || usbint_i);
    usbsts_o.usberrint.d    = 1'b1;
    usbsts_o.usberrint.de   = threshold && (usberrint_q || usberrint_i);
    usbsts_o.pcd.d          = 1'b1;
    usbsts_o.pcd.de         = port_change_i;
    usbsts_o.flr.d          = 1'b1;
    usbsts_o.flr.de         = rollover_i;
    usbsts_o.hse.d          = 1'b1;
    usbsts_o.hse.de         = dma_err_i;
    usbsts_o.iaa.d          = 1'b1;
    usbsts_o.iaa.de         = threshold && (iaa_q || async_advance_i);
    usbsts_o.hchalted.d     = halted_i;
    usbsts_o.hchalted.de    = 1'b1;
    usbsts_o.reclamation.d  = reclamation_i;
    usbsts_o.reclamation.de = 1'b1;
    usbsts_o.pss.d          = periodic_active_i;
    usbsts_o.pss.de         = 1'b1;
    usbsts_o.ass.d          = async_active_i;
    usbsts_o.ass.de         = 1'b1;
    if (hc_reset_q) begin
      usbsts_o               = '1;
      usbsts_o.usbint.d      = 1'b0;
      usbsts_o.usberrint.d   = 1'b0;
      usbsts_o.pcd.d         = 1'b0;
      usbsts_o.flr.d         = 1'b0;
      usbsts_o.hse.d         = 1'b0;
      usbsts_o.iaa.d         = 1'b0;
      usbsts_o.reclamation.d = 1'b0;
      usbsts_o.pss.d         = 1'b0;
      usbsts_o.ass.d         = 1'b0;
    end
  end

  assign intr_o = (reg2hw_i.usbsts.usbint.q    && reg2hw_i.usbintr.usbint_en.q) ||
                  (reg2hw_i.usbsts.usberrint.q && reg2hw_i.usbintr.usberrint_en.q) ||
                  (reg2hw_i.usbsts.pcd.q       && reg2hw_i.usbintr.pcd_en.q) ||
                  (reg2hw_i.usbsts.flr.q       && reg2hw_i.usbintr.flr_en.q) ||
                  (reg2hw_i.usbsts.hse.q       && reg2hw_i.usbintr.hse_en.q) ||
                  (reg2hw_i.usbsts.iaa.q       && reg2hw_i.usbintr.iaa_en.q);

  // Only the first failure counts until software has cleared USBSTS.HSE. HCRESET leaves the
  // address: it is not in an EHCI register.
  assign dma_err_addr_o.d  = dma_err_addr_i;
  assign dma_err_addr_o.de = dma_err_i && !reg2hw_i.usbsts.hse.q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      hc_reset_q    <= 1'b0;
      run_q         <= 1'b0;
      periodic_en_q <= 1'b0;
      async_en_q    <= 1'b0;
      doorbell_q    <= 1'b0;
      itc_q         <= USB_EHCI_USBCMD_ITC_RESVAL;
      uframe_cnt_q  <= '0;
      usbint_q      <= 1'b0;
      usberrint_q   <= 1'b0;
      iaa_q         <= 1'b0;
    end else begin
      hc_reset_q    <= hc_reset_d;
      run_q         <= run_d;
      periodic_en_q <= periodic_en_d;
      async_en_q    <= async_en_d;
      doorbell_q    <= doorbell_d;
      itc_q         <= itc_d;
      uframe_cnt_q  <= uframe_cnt_d;
      usbint_q      <= (usbint_q || usbint_i) && !threshold && !hc_reset_q;
      usberrint_q   <= (usberrint_q || usberrint_i) && !threshold && !hc_reset_q;
      iaa_q         <= (iaa_q || async_advance_i) && !threshold && !hc_reset_q;
    end
  end

  /////////////////////
  // Other registers //
  /////////////////////

  always_comb begin
    usbintr_o                 = '0;
    usbintr_o.usbint_en.de    = hc_reset_q;
    usbintr_o.usberrint_en.de = hc_reset_q;
    usbintr_o.pcd_en.de       = hc_reset_q;
    usbintr_o.flr_en.de       = hc_reset_q;
    usbintr_o.hse_en.de       = hc_reset_q;
    usbintr_o.iaa_en.de       = hc_reset_q;
  end

  assign periodiclistbase_o.d  = '0;
  assign periodiclistbase_o.de = hc_reset_q;
  assign configflag_o.d        = 1'b0;
  assign configflag_o.de       = hc_reset_q;
  assign usbmode_o.d           = '0;
  assign usbmode_o.de          = hc_reset_q || !RootPortTt;

  assign asynclistaddr_o.d  = hc_reset_q ? '0 : async_addr_i;
  assign asynclistaddr_o.de = hc_reset_q || async_addr_we_i;

  // Registers that other parts of the block use, and bits that do nothing here
  logic unused_reg2hw;
  assign unused_reg2hw = ^reg2hw_i;

endmodule
