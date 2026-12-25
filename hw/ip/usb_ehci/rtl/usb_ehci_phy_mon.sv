// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Watches one port's PHY clock from the bus clock: reports whether it runs and whether the PHY was
// lost, drives the PHY's reset pin, and makes the reset of the logic in the PHY's clock domain.
//
// A counter in the PHY's domain changes a bit every 8 cycles, which is synchronised to clk_i. The
// clock runs after four changes and has stopped when none comes for StopCycles.

`include "prim_assert.sv"

module usb_ehci_phy_mon #(
  // clk_i cycles without a change after which the PHY's clock has stopped. Must be longer than
  // 8 cycles of clk_usb_i and the synchroniser.
  parameter int unsigned StopCycles = 128
) (
  input  logic                   clk_i,
  input  logic                   rst_ni,
  input  logic                   clk_usb_i,   // the PHY's clock, which may stop
  input  logic                   rst_usb_ni,  // the chip's reset of that domain
  // Scan
  input  logic                   scan_rst_ni,
  input  prim_mubi_pkg::mubi4_t  scanmode_i,

  // clk_i domain
  input  logic                   phy_reset_i,    // PHY_CTRL.RESET: hold the PHY in reset
  output logic                   clk_running_o,  // PHY_STATUS.CLK_RUNNING
  output logic                   lost_o,         // pulse: the clock stopped, and nobody asked it to

  // clk_usb_i domain
  input  logic                   low_power_i,  // the PHY is in low power mode, or on its way there
  output logic                   rst_usb_no,   // reset of that domain

  // The PHY's reset pin, active low
  output logic                   phy_rst_no
);

  localparam int unsigned StopWidth = $clog2(StopCycles + 1);
  localparam logic [1:0]  StartChanges = 2'd3;

  // PHY's clock domain. This reset does not depend on the clock's state, or it would never start.
  logic       rst_cnt_n;
  logic [3:0] usb_cnt_q;

  prim_rst_sync u_rst_cnt (
    .clk_i      (clk_usb_i),
    .d_i        (rst_ni),
    .q_o        (rst_cnt_n),
    .scan_rst_ni,
    .scanmode_i
  );

  always_ff @(posedge clk_usb_i or negedge rst_cnt_n) begin
    if (!rst_cnt_n) begin
      usb_cnt_q <= '0;
    end else begin
      usb_cnt_q <= usb_cnt_q + 4'd1;
    end
  end

  // Bus clock domain
  logic                 beat, beat_q, change;
  logic                 low_power;
  logic [StopWidth-1:0] stop_cnt_q, stop_cnt_d;
  logic [1:0]           change_cnt_q, change_cnt_d;
  logic                 running_q, running_d;
  logic                 usb_on_q, usb_on_d;
  logic                 rst_usb_n_q;  // a copy, since it is used as an asynchronous reset
  logic                 phy_rst_n_q;
  logic                 stopped;

  prim_flop_2sync #(
    .Width(2)
  ) u_sync (
    .clk_i,
    .rst_ni,
    .d_i   ({low_power_i, usb_cnt_q[3]}),
    .q_o   ({low_power, beat})
  );

  assign change  = beat != beat_q;
  assign stopped = stop_cnt_q == StopWidth'(StopCycles);

  always_comb begin
    stop_cnt_d   = stop_cnt_q;
    change_cnt_d = change_cnt_q;
    running_d    = running_q;
    if (phy_reset_i) begin
      // The PHY stops its clock in reset. The clock must be seen again after it, however short.
      stop_cnt_d   = '0;
      change_cnt_d = '0;
      running_d    = 1'b0;
    end else if (change) begin
      stop_cnt_d = '0;
      if (change_cnt_q == StartChanges) begin
        running_d = 1'b1;
      end else begin
        change_cnt_d = change_cnt_q + 2'd1;
      end
    end else if (stopped) begin
      change_cnt_d = '0;
      running_d    = 1'b0;
    end else begin
      stop_cnt_d = stop_cnt_q + StopWidth'(1);
    end
  end

  assign clk_running_o = running_q;
  assign lost_o        = running_q && !running_d && !phy_reset_i && !low_power;

  // The logic on the PHY's clock keeps its state in low power mode. It is in reset while the PHY
  // is, and from the loss of the PHY until the clock is back, or while the chip says so.
  always_comb begin
    usb_on_d = usb_on_q;
    if (phy_reset_i || lost_o) begin
      usb_on_d = 1'b0;
    end else if (running_q) begin
      usb_on_d = 1'b1;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      beat_q       <= 1'b0;
      stop_cnt_q   <= '0;
      change_cnt_q <= '0;
      running_q    <= 1'b0;
      usb_on_q     <= 1'b0;
      rst_usb_n_q  <= 1'b0;
      phy_rst_n_q  <= 1'b0;
    end else begin
      beat_q       <= beat;
      stop_cnt_q   <= stop_cnt_d;
      change_cnt_q <= change_cnt_d;
      running_q    <= running_d;
      usb_on_q     <= usb_on_d;
      rst_usb_n_q  <= usb_on_q;
      phy_rst_n_q  <= !phy_reset_i;
    end
  end

  assign phy_rst_no = phy_rst_n_q;

  prim_rst_sync u_rst_usb (
    .clk_i      (clk_usb_i),
    .d_i        (rst_usb_n_q && rst_usb_ni),
    .q_o        (rst_usb_no),
    .scan_rst_ni,
    .scanmode_i
  );

  `ASSERT_INIT(StopCyclesMin_A, StopCycles >= 16)

endmodule
