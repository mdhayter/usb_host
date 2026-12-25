// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// ULPI 1.1 constants: immediate register addresses and fields (chapter 4, TUSB1210 SLLSE09J
// section 7.5), TX CMD codes, the RX CMD byte (Table 7) and the 6-pin FS/LS serial mode pins
// (section 3.10). Field constants are bit positions.

package usb_ulpi_pkg;

  // Immediate registers 0x00-0x18. Each RW register from FUNC_CTRL to USB_INT_EN_FALL, and
  // SCRATCH_REG, is followed by its SET (a write ORs the data in) and CLR (a write clears those
  // bits) aliases.
  parameter logic [5:0] VENDOR_ID_LO        = 6'h00;
  parameter logic [5:0] VENDOR_ID_HI        = 6'h01;
  parameter logic [5:0] PRODUCT_ID_LO       = 6'h02;
  parameter logic [5:0] PRODUCT_ID_HI       = 6'h03;
  parameter logic [5:0] FUNC_CTRL           = 6'h04;
  parameter logic [5:0] FUNC_CTRL_SET       = 6'h05;
  parameter logic [5:0] FUNC_CTRL_CLR       = 6'h06;
  parameter logic [5:0] IFC_CTRL            = 6'h07;
  parameter logic [5:0] IFC_CTRL_SET        = 6'h08;
  parameter logic [5:0] IFC_CTRL_CLR        = 6'h09;
  parameter logic [5:0] OTG_CTRL            = 6'h0A;
  parameter logic [5:0] OTG_CTRL_SET        = 6'h0B;
  parameter logic [5:0] OTG_CTRL_CLR        = 6'h0C;
  parameter logic [5:0] USB_INT_EN_RISE     = 6'h0D;
  parameter logic [5:0] USB_INT_EN_RISE_SET = 6'h0E;
  parameter logic [5:0] USB_INT_EN_RISE_CLR = 6'h0F;
  parameter logic [5:0] USB_INT_EN_FALL     = 6'h10;
  parameter logic [5:0] USB_INT_EN_FALL_SET = 6'h11;
  parameter logic [5:0] USB_INT_EN_FALL_CLR = 6'h12;
  parameter logic [5:0] USB_INT_STS         = 6'h13;
  parameter logic [5:0] USB_INT_LATCH       = 6'h14;
  parameter logic [5:0] DEBUG               = 6'h15;
  parameter logic [5:0] SCRATCH_REG         = 6'h16;
  parameter logic [5:0] SCRATCH_REG_SET     = 6'h17;
  parameter logic [5:0] SCRATCH_REG_CLR     = 6'h18;

  // FUNC_CTRL
  parameter int unsigned FUNC_CTRL_XCVRSELECT = 0;  // [1:0]
  parameter logic [1:0]  XCVRSELECT_FS        = 2'b01;
  parameter logic [1:0]  XCVRSELECT_LS        = 2'b10;
  parameter int unsigned FUNC_CTRL_TERMSELECT = 2;  // the D+ pull-up for an FS device; a host
                                                    // sets it too (ULPI Table 41)
  parameter int unsigned FUNC_CTRL_OPMODE     = 3;  // [4:3], 0 normal
  parameter int unsigned FUNC_CTRL_RESET      = 5;
  parameter int unsigned FUNC_CTRL_SUSPENDM   = 6;

  // IFC_CTRL
  parameter int unsigned IFC_CTRL_FSLSSERIALMODE_6PIN = 0;
  parameter int unsigned IFC_CTRL_FSLSSERIALMODE_3PIN = 1;
  parameter int unsigned IFC_CTRL_CARKITMODE          = 2;
  parameter int unsigned IFC_CTRL_CLOCKSUSPENDM       = 3;  // keep the clock on in serial mode
  parameter int unsigned IFC_CTRL_AUTORESUME          = 4;

  // OTG_CTRL
  parameter int unsigned OTG_CTRL_IDPULLUP                 = 0;
  parameter int unsigned OTG_CTRL_DPPULLDOWN               = 1;
  parameter int unsigned OTG_CTRL_DMPULLDOWN               = 2;
  parameter int unsigned OTG_CTRL_DISCHRGVBUS              = 3;
  parameter int unsigned OTG_CTRL_CHRGVBUS                 = 4;
  // CPEN (the external 5 V VBUS supply's enable) is high only with both DrvVbus and
  // DrvVbusExternal set (TUSB1210 SLLSE09J section 7.5.11).
  parameter int unsigned OTG_CTRL_DRVVBUS                  = 5;
  parameter int unsigned OTG_CTRL_DRVVBUSEXTERNAL          = 6;
  parameter int unsigned OTG_CTRL_USEEXTERNALVBUSINDICATOR = 7;

  // USB_INT_EN_RISE, USB_INT_EN_FALL, USB_INT_STS and USB_INT_LATCH
  parameter int unsigned USB_INT_HOSTDISCONNECT = 0;
  parameter int unsigned USB_INT_VBUSVALID      = 1;
  parameter int unsigned USB_INT_SESSVALID      = 2;
  parameter int unsigned USB_INT_SESSEND        = 3;
  parameter int unsigned USB_INT_IDGND          = 4;

  // TX CMD byte: code in [7:6], register address in [5:0]
  parameter logic [1:0] TXCMD_REGWRITE = 2'b10;
  parameter logic [1:0] TXCMD_REGREAD  = 2'b11;

  // RX CMD byte: LineState [1:0], VbusState [3:2] (00 below SessEnd, 01 below SessValid,
  // 10 SessValid, 11 VbusValid), so bit 3 is set at or above SessValid.
  parameter int unsigned RXCMD_LINESTATE = 0;
  parameter int unsigned RXCMD_VBUSSTATE = 2;
  parameter int unsigned RXCMD_SESSVALID = 3;

  // 6-pin FS/LS serial mode: DATA0-2 from the link, DATA3-6 from the PHY (DATA7 low)
  parameter int unsigned SERIAL_TX_ENABLE = 0;
  parameter int unsigned SERIAL_TX_DAT    = 1;
  parameter int unsigned SERIAL_TX_SE0    = 2;
  parameter int unsigned SERIAL_INT       = 3;
  parameter int unsigned SERIAL_RX_DP     = 4;
  parameter int unsigned SERIAL_RX_DM     = 5;
  parameter int unsigned SERIAL_RX_RCV    = 6;

endpackage : usb_ulpi_pkg
