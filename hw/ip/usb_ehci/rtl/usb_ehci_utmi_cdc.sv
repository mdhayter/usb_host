// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// UTMI+ between the controller's USB side and a PHY with its own 60 MHz clock. One asynchronous
// FIFO in each direction has the bytes and the changes of the other signals, so that all of them
// stay in order.
//
// The two clocks may differ by the 1000 ppm that two PHYs can have between them, about a byte in
// the longest packet. A packet starts at the PHY when some bytes of it have arrived, and what comes
// from the PHY needs no such margin, as the FIFO is empty when a packet begins. The link's packet
// is taken as fast as there is room, so it ends for the link up to a FIFO's length before it ends
// at the PHY. The gap to the next one is therefore kept here too.
//
// In the raw OpMode there are no packets: the byte is a level, and tx_ready comes from the PHY.
//
// The serial mode does not cross, and phy_reset must be added at the PHY.

`include "prim_assert.sv"

module usb_ehci_utmi_cdc
  import usb_ehci_pkg::*;
(
  // The link's side
  input  logic      clk_i,
  input  logic      rst_ni,
  input  utmi_req_t utmi_req_i,
  output utmi_rsp_t utmi_rsp_o,

  // The PHY's. Both resets must be active at the same time.
  input  logic      clk_phy_i,
  input  logic      rst_phy_ni,
  output utmi_req_t phy_req_o,
  input  utmi_rsp_t phy_rsp_i
);

  localparam int unsigned Depth = 8;
  // From the arrival of a packet's first byte to its start. The next bytes come one a cycle.
  localparam logic [2:0]  StartCycles = 3'd4;
  // Between two of our packets at high speed, from the last byte to the first: the link's HighTxGap
  // and the cycles that it needs before and after it. The link's gaps at the other speeds begin
  // with what it sees on the line.
  localparam logic [4:0]  HighTxGap = 5'd19;

  // As port control has them for a port without power
  localparam utmi_req_t ReqReset = '{xcvr_select: XcvrFull,
                                     term_select: 1'b1,
                                     op_mode:     OpModeNormal,
                                     dp_pulldown: 1'b1,
                                     dm_pulldown: 1'b1,
                                     suspend_n:   1'b1,
                                     default:     '0};

  typedef struct packed {
    logic       rx_active;
    logic       rx_error;
    logic [1:0] line_state;
    logic       host_disconnect;
    logic       vbus_valid;
  } level_t;

  typedef struct packed {
    level_t     level;
    logic       rx_valid;
    logic [7:0] rx_data;
    logic       tx_lost;
    logic       taken;     // the PHY has taken a byte in the raw mode
  } from_phy_t;

  ////////////////
  // To the PHY //
  ////////////////

  utmi_req_t req, sent_q;  // sent_q is the last one that went into the FIFO
  logic      req_packet, req_write, req_ready;

  always_comb begin
    req               = utmi_req_i;
    req.phy_reset     = 1'b0;
    req.serial_en     = 1'b0;
    req.serial_tx_oe  = 1'b0;
    req.serial_tx_d   = 1'b0;
    req.serial_tx_se0 = 1'b0;
    if (!req.tx_valid) begin
      req.tx_data = '0;
    end
  end
  // Every byte of a packet, and everything else when it changes, such as the end of a packet
  assign req_packet = req.tx_valid && (req.op_mode != OpModeRaw);
  assign req_write  = req_packet || (req != sent_q);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      sent_q <= ReqReset;
    end else if (req_write && req_ready) begin
      sent_q <= req;
    end
  end

  utmi_req_t head;
  logic      head_valid, head_take;

  prim_fifo_async #(
    .Width($bits(utmi_req_t)),
    .Depth(Depth)
  ) u_req_fifo (
    .clk_wr_i (clk_i),
    .rst_wr_ni(rst_ni),
    .wvalid_i (req_write),
    .wready_o (req_ready),
    .wdata_i  (req),
    .wdepth_o (),
    .clk_rd_i (clk_phy_i),
    .rst_rd_ni(rst_phy_ni),
    .rvalid_o (head_valid),
    .rready_i (head_take),
    .rdata_o  (head),
    .rdepth_o ()
  );

  typedef enum logic [1:0] {
    StLevel,  // no packet
    StStart,  // its first bytes arrive
    StSend,
    StDrop    // it was broken off
  } state_e;

  state_e     state_q, state_d;
  logic [2:0] cnt_q, cnt_d;
  logic [4:0] gap_q, gap_d;  // cycles since our last packet (saturating)
  utmi_req_t  level_q, level_d;
  logic       head_packet, late;

  assign head_packet = head_valid && head.tx_valid && (head.op_mode != OpModeRaw);

  always_comb begin
    state_d   = state_q;
    cnt_d     = '0;
    level_d   = level_q;
    gap_d     = phy_req_o.tx_valid ? '0 : (gap_q == HighTxGap) ? gap_q : gap_q + 5'd1;
    head_take = 1'b0;
    late      = 1'b0;

    unique case (state_q)
      StLevel: begin
        if (head_packet) begin
          level_d          = head;
          level_d.tx_valid = 1'b0;
          state_d          = StStart;
        end else if (head_valid) begin
          level_d   = head;
          head_take = 1'b1;
        end
      end

      StStart: begin
        cnt_d = cnt_q;
        if (cnt_q != StartCycles - 3'd1) begin
          cnt_d = cnt_q + 3'd1;
        end else if (gap_q >= HighTxGap - 5'd1 || level_q.xcvr_select != XcvrHigh) begin
          state_d = StSend;
        end
      end

      StSend: begin
        head_take = head_packet && phy_rsp_i.tx_ready;
        if (phy_rsp_i.tx_lost) begin
          state_d = StDrop;
        end else if (!head_valid) begin
          late    = 1'b1;
          state_d = StDrop;
        end else if (!head_packet) begin
          state_d = StLevel;
        end
      end

      StDrop: begin
        head_take = head_packet;
        if (head_valid && !head_packet) begin
          state_d = StLevel;
        end
      end

      default: state_d = StLevel;
    endcase
  end

  always_ff @(posedge clk_phy_i or negedge rst_phy_ni) begin
    if (!rst_phy_ni) begin
      state_q <= StLevel;
      cnt_q   <= '0;
      gap_q   <= '0;
      level_q <= ReqReset;
    end else begin
      state_q <= state_d;
      cnt_q   <= cnt_d;
      gap_q   <= gap_d;
      level_q <= level_d;
    end
  end

  always_comb begin
    phy_req_o = level_q;
    if (state_q == StSend && head_packet) begin
      phy_req_o.tx_valid = 1'b1;
      phy_req_o.tx_data  = head.tx_data;
    end
  end

  //////////////////
  // From the PHY //
  //////////////////

  from_phy_t rsp, arrived;
  level_t    phy_level_q, now_q;
  logic      rsp_write, rsp_ready, arrived_valid;

  always_comb begin
    rsp.level = '{rx_active:       phy_rsp_i.rx_active,
                  rx_error:        phy_rsp_i.rx_error,
                  line_state:      phy_rsp_i.line_state,
                  host_disconnect: phy_rsp_i.host_disconnect,
                  vbus_valid:      phy_rsp_i.vbus_valid};
    rsp.rx_valid = phy_rsp_i.rx_valid;
    rsp.rx_data  = phy_rsp_i.rx_data;
    rsp.tx_lost  = phy_rsp_i.tx_lost || late;
    rsp.taken    = phy_rsp_i.tx_ready && level_q.tx_valid;
  end
  assign rsp_write = rsp.rx_valid || rsp.tx_lost || rsp.taken || (rsp.level != phy_level_q);

  always_ff @(posedge clk_phy_i or negedge rst_phy_ni) begin
    if (!rst_phy_ni) begin
      phy_level_q <= '0;
    end else if (rsp_write && rsp_ready) begin
      phy_level_q <= rsp.level;
    end
  end

  prim_fifo_async #(
    .Width($bits(from_phy_t)),
    .Depth(Depth)
  ) u_rsp_fifo (
    .clk_wr_i (clk_phy_i),
    .rst_wr_ni(rst_phy_ni),
    .wvalid_i (rsp_write),
    .wready_o (rsp_ready),
    .wdata_i  (rsp),
    .wdepth_o (),
    .clk_rd_i (clk_i),
    .rst_rd_ni(rst_ni),
    .rvalid_o (arrived_valid),
    .rready_i (1'b1),
    .rdata_o  (arrived),
    .rdepth_o ()
  );

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      now_q <= '0;
    end else if (arrived_valid) begin
      now_q <= arrived.level;
    end
  end

  level_t now;
  assign now = arrived_valid ? arrived.level : now_q;

  always_comb begin
    utmi_rsp_o                 = '0;
    utmi_rsp_o.tx_ready        = (utmi_req_i.op_mode == OpModeRaw) ?
                                 arrived_valid && arrived.taken : req_ready;
    utmi_rsp_o.rx_active       = now.rx_active;
    utmi_rsp_o.rx_error        = now.rx_error;
    utmi_rsp_o.line_state      = now.line_state;
    utmi_rsp_o.host_disconnect = now.host_disconnect;
    utmi_rsp_o.vbus_valid      = now.vbus_valid;
    utmi_rsp_o.rx_valid        = arrived_valid && arrived.rx_valid;
    utmi_rsp_o.rx_data         = arrived.rx_data;
    utmi_rsp_o.tx_lost         = arrived_valid && arrived.tx_lost;
  end

  logic unused_serial;
  assign unused_serial = ^{utmi_req_i.phy_reset, utmi_req_i.serial_en, utmi_req_i.serial_tx_oe,
                           utmi_req_i.serial_tx_d, utmi_req_i.serial_tx_se0,
                           phy_rsp_i.serial_rx_dp, phy_rsp_i.serial_rx_dm, phy_rsp_i.serial_rx_d};

  // A received byte always finds room.
  `ASSERT(RxRoom_A, phy_rsp_i.rx_valid |-> rsp_ready, clk_phy_i, !rst_phy_ni)

endmodule
