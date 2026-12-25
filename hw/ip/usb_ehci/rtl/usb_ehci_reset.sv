// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// The resets of what USBCMD.HCRESET resets: the engines on the bus side, and everything on the USB
// side. The two are always reset together, because they share FIFOs and handshakes. That is also
// done when the USB side is reset from outside, as when the PHY is lost.
//
// A DMA burst that has begun is finished first. HCRESET ends even if clk_usb_i stands still.

module usb_ehci_reset (
  input  logic                  clk_i,
  input  logic                  rst_ni,
  input  logic                  clk_usb_i,         // may stop
  input  logic                  rst_usb_ni,        // must be active for 4 cycles of clk_i
  // Scan
  input  logic                  scan_rst_ni,
  input  prim_mubi_pkg::mubi4_t scanmode_i,

  input  logic                  hc_reset_i,        // USBCMD.HCRESET, until hc_reset_done_o
  output logic                  hc_reset_done_o,   // pulse
  output logic                  usb_active_o,      // rst_usb_ni is not active, and clk_usb_i runs
  output logic                  dma_stop_o,        // no new DMA burst may begin
  input  logic                  dma_idle_i,

  output logic                  rst_bus_no,        // for clk_i
  output logic                  rst_usb_no         // for clk_usb_i
);

  // How long the resets are active, and how long the USB side then has to leave its reset, before
  // the bus side does
  localparam logic [3:0] LastCycle = 4'd15;

  typedef enum logic [1:0] {
    StRun,
    StStop,    // wait for the DMA
    StReset,
    StRelease  // the USB side leaves its reset
  } state_e;

  state_e     state_q, state_d;
  logic [3:0] cnt_q, cnt_d;
  logic       rst_bus_q, rst_usb_q;  // active low

  // Rises only when clk_usb_i runs, and falls at once with rst_usb_ni.
  logic usb_active_usb;
  prim_flop_2sync #(
    .Width(1)
  ) u_usb_active_usb (
    .clk_i (clk_usb_i),
    .rst_ni(rst_usb_ni),
    .d_i   (1'b1),
    .q_o   (usb_active_usb)
  );
  prim_flop_2sync #(
    .Width(1)
  ) u_usb_active (
    .clk_i,
    .rst_ni,
    .d_i   (usb_active_usb),
    .q_o   (usb_active_o)
  );

  always_comb begin
    state_d         = state_q;
    cnt_d           = '0;
    hc_reset_done_o = 1'b0;

    unique case (state_q)
      StRun: begin
        if (hc_reset_i || !usb_active_o) begin
          state_d = StStop;
        end
      end

      StStop: begin
        if (dma_idle_i) begin
          state_d = StReset;
        end
      end

      StReset: begin
        cnt_d = cnt_q + 4'd1;
        if (cnt_q == LastCycle) begin
          state_d = StRelease;
        end
      end

      // Without the USB side it stays here, where nothing is left to reset for HCRESET.
      StRelease: begin
        cnt_d = (cnt_q == LastCycle) ? cnt_q : cnt_q + 4'd1;
        if (cnt_q == LastCycle) begin
          hc_reset_done_o = hc_reset_i;
          if (usb_active_o) begin
            state_d = StRun;
          end
        end
      end

      default: state_d = StReset;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q   <= StReset;
      cnt_q     <= '0;
      rst_bus_q <= 1'b0;
      rst_usb_q <= 1'b0;
    end else begin
      state_q   <= state_d;
      cnt_q     <= cnt_d;
      rst_bus_q <= (state_d == StRun) || (state_d == StStop);
      rst_usb_q <= (state_d != StReset);
    end
  end

  assign dma_stop_o = (state_q != StRun);

  prim_rst_sync u_rst_bus (
    .clk_i,
    .d_i (rst_bus_q),
    .q_o (rst_bus_no),
    .scan_rst_ni,
    .scanmode_i
  );

  prim_rst_sync u_rst_usb (
    .clk_i(clk_usb_i),
    .d_i  (rst_usb_q && rst_usb_ni),
    .q_o  (rst_usb_no),
    .scan_rst_ni,
    .scanmode_i
  );

endmodule
