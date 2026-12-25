// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// TUSB1210 values for ulpi_phy_model (datasheet SLLSE09J section 7.5). The ULPI register
// addresses and fields are in usb_ulpi_pkg.

package ulpi_tusb1210_model_pkg;

  // TI vendor ID 0x0451, product ID 0x1507
  parameter logic [15:0] TUSB1210_VENDOR_ID  = 16'h0451;
  parameter logic [15:0] TUSB1210_PRODUCT_ID = 16'h1507;

  // Reset values of the RW registers
  parameter logic [7:0] FUNC_CTRL_RESET_VAL  = 8'h41; // SuspendM, XcvrSelect FS
  parameter logic [7:0] IFC_CTRL_RESET_VAL   = 8'h10; // AutoResume
  parameter logic [7:0] OTG_CTRL_RESET_VAL   = 8'h06; // DmPulldown, DpPulldown
  parameter logic [7:0] USB_INT_EN_RESET_VAL = 8'h1F; // all five events, both edges

endpackage : ulpi_tusb1210_model_pkg
