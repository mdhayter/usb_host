// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Between the high-speed transaction engine and the links of several ports: each packet goes out on
// every port with a high-speed device at the same time (EHCI 1.0 section 1.2.3), and what is
// received on any of them goes to the engine.
//
// A FIFO for each port has room for the different times at which the PHYs take their bytes. All
// links start a packet together, when the last of them is ready, so that no FIFO runs dry. For the
// engine a packet has been sent when the first link has sent it: a device there may answer at once.
// It is aborted when no link could send it. If only some could not, a device on such a port doesn't
// answer, which the engine finds out by itself.
//
// The others don't wait long for a link that isn't ready, as when its device doesn't stop sending.
// That port is left out, also for receiving, until nothing is received there and the packet has
// ended.

`include "prim_assert.sv"

module usb_ehci_fanout #(
  parameter int unsigned NumPorts = 2,
  parameter int unsigned Depth    = 16
) (
  input  logic                     clk_i,
  input  logic                     rst_ni,

  // The engine
  input  logic                     tx_valid_i,
  input  logic [7:0]               tx_data_i,
  input  logic                     tx_last_i,
  output logic                     tx_ack_o,
  output logic                     tx_done_o,
  output logic                     tx_abort_o,
  output logic                     rx_active_o,
  output logic                     rx_valid_o,
  output logic [7:0]               rx_data_o,
  output logic                     rx_end_o,
  output logic                     rx_err_o,
  output logic                     rx_busy_o,

  // The ports: whether they take part, and their links
  input  logic [NumPorts-1:0]      live_i,
  output logic [NumPorts-1:0]      port_valid_o,
  output logic [NumPorts-1:0][7:0] port_data_o,
  output logic [NumPorts-1:0]      port_last_o,
  input  logic [NumPorts-1:0]      port_ready_i,  // could start the packet
  output logic                     port_hold_o,   // but must wait
  input  logic [NumPorts-1:0]      port_ack_i,
  input  logic [NumPorts-1:0]      port_done_i,
  input  logic [NumPorts-1:0]      port_abort_i,
  input  logic [NumPorts-1:0]      port_rx_active_i,
  input  logic [NumPorts-1:0]      port_rx_valid_i,
  input  logic [NumPorts-1:0][7:0] port_rx_data_i,
  input  logic [NumPorts-1:0]      port_rx_end_i,
  input  logic [NumPorts-1:0]      port_rx_err_i,
  input  logic [NumPorts-1:0]      port_rx_busy_i
);

  localparam int unsigned IdxWidth = prim_util_pkg::vbits(NumPorts);
  // The longest wait for a link that isn't ready, when another one is: over 4 us
  localparam logic [7:0] MaxHold = '1;

  //////////////
  // Transmit //
  //////////////

  // The engine offers a packet when the first link has sent the one before, which others may still
  // be sending. So a port can have two packets.
  logic                     open_q, open_d;    // the engine's packet, from its first byte on
  logic [NumPorts-1:0]      write_q, write_d;  // ports that get its bytes
  logic [NumPorts-1:0][1:0] count_q, count_d;  // packets that have not ended
  logic [NumPorts-1:0]      read_q, read_d;    // the last byte of the oldest is out of the FIFO
  logic [NumPorts-1:0]      drop_q, drop_d;    // the rest of an aborted packet is still to come
  logic [NumPorts-1:0]      write, room, pending, ended;
  logic                     flush;

  logic [NumPorts-1:0]      unready;
  logic [NumPorts-1:0]      out_q, out_d, live;  // left out, and the ports that take part
  logic [7:0]               hold_q, hold_d;

  assign live     = live_i & ~out_q;
  assign write    = open_q ? write_q & live : live;
  assign tx_ack_o = tx_valid_i && (write != '0) && ((room | ~write) == '1);
  assign ended    = port_done_i | port_abort_i;

  for (genvar p = 0; p < NumPorts; p++) begin : gen_ports
    logic       fifo_valid, fifo_read;
    logic       unused_err;

    prim_fifo_sync #(
      .Width(9),
      .Pass (1'b0),
      .Depth(Depth)
    ) u_fifo (
      .clk_i,
      .rst_ni,
      .clr_i   (flush || !live[p]),
      .wvalid_i(tx_ack_o && write[p]),
      .wready_o(room[p]),
      .wdata_i ({tx_last_i, tx_data_i}),
      .rvalid_o(fifo_valid),
      .rready_i(fifo_read),
      .rdata_o ({port_last_o[p], port_data_o[p]}),
      .full_o  (),
      .depth_o (),
      .err_o   (unused_err)
    );

    assign port_valid_o[p] = fifo_valid && !drop_q[p];
    assign fifo_read       = port_ack_i[p] || (drop_q[p] && fifo_valid);

    always_comb begin
      write_d[p] = write[p];
      count_d[p] = count_q[p];
      read_d[p]  = read_q[p];
      drop_d[p]  = drop_q[p];
      if (tx_ack_o && !open_q && write[p]) begin
        count_d[p] = count_d[p] + 2'd1;
      end
      if (port_ack_i[p] && port_last_o[p]) begin
        read_d[p] = 1'b1;
      end
      if (drop_q[p] && fifo_valid && port_last_o[p]) begin
        drop_d[p] = 1'b0;
      end
      if (ended[p] && count_q[p] != '0) begin
        count_d[p] = count_d[p] - 2'd1;
        read_d[p]  = 1'b0;
        drop_d[p]  = port_abort_i[p] && !read_q[p];
      end
      if (flush || !live[p]) begin
        count_d[p] = '0;
        read_d[p]  = 1'b0;
        drop_d[p]  = 1'b0;
      end
      // It still has the engine's packet.
      pending[p] = open_q && live[p] && (count_q[p] != '0) && !(ended[p] && count_q[p] == 2'd1);
    end
  end

  always_comb begin
    tx_done_o = 1'b0;
    for (int unsigned p = 0; p < NumPorts; p++) begin
      if (open_q && live[p] && port_done_i[p] && count_q[p] == 2'd1) begin
        tx_done_o = 1'b1;
      end
    end
  end
  assign tx_abort_o = !tx_done_o && (open_q ? (pending == '0) : (tx_valid_i && write == '0));
  // The engine doesn't offer the rest.
  assign flush      = tx_abort_o;

  always_comb begin
    open_d = open_q;
    if (tx_done_o || tx_abort_o) begin
      open_d = 1'b0;
    end else if (tx_ack_o) begin
      open_d = 1'b1;
    end
  end

  // A port that still has the packet before isn't ready, and one that has aborted this one doesn't
  // matter.
  always_comb begin
    for (int unsigned p = 0; p < NumPorts; p++) begin
      unready[p] = (count_q[p] != '0) && !port_ready_i[p];
    end
  end
  assign port_hold_o = (unready != '0);

  always_comb begin
    hold_d = (port_hold_o && (port_ready_i & live) != '0) ? hold_q + 8'd1 : '0;
    out_d  = out_q;
    if (!open_q) begin
      out_d = out_q & (port_rx_active_i | port_rx_busy_i);
    end
    if (hold_q == MaxHold) begin
      out_d  = out_d | unready;
      hold_d = '0;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      open_q  <= 1'b0;
      write_q <= '0;
      count_q <= '0;
      read_q  <= '0;
      drop_q  <= '0;
      out_q   <= '0;
      hold_q  <= '0;
    end else begin
      open_q  <= open_d;
      write_q <= write_d;
      count_q <= count_d;
      read_q  <= read_d;
      drop_q  <= drop_d;
      out_q   <= out_d;
      hold_q  <= hold_d;
    end
  end

  /////////////
  // Receive //
  /////////////

  // Only the device that is addressed answers, so the first port with a packet has it, to its end.
  logic                lock_q, lock_d;
  logic [IdxWidth-1:0] sel_q, sel;
  logic [NumPorts-1:0] rx_active;
  assign rx_active = port_rx_active_i & live;

  always_comb begin
    sel = sel_q;
    if (!lock_q) begin
      for (int unsigned p = 0; p < NumPorts; p++) begin
        if (rx_active[p]) begin
          sel = IdxWidth'(p);
        end
      end
    end
  end

  // The link gives rx_end in the cycle after rx_active.
  assign lock_d      = rx_active[sel];
  assign rx_active_o = rx_active[sel];
  assign rx_valid_o  = rx_active[sel] && port_rx_valid_i[sel];
  assign rx_data_o   = port_rx_data_i[sel];
  assign rx_end_o    = lock_q && port_rx_end_i[sel];
  assign rx_err_o    = port_rx_err_i[sel];
  assign rx_busy_o   = |(port_rx_busy_i & live);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      lock_q <= 1'b0;
      sel_q  <= '0;
    end else begin
      lock_q <= lock_d;
      sel_q  <= sel;
    end
  end

  `ASSERT_INIT(NumPortsValid_A, NumPorts >= 2)
  // A third packet would need the engine to go on before any link has sent the one before.
  for (genvar p = 0; p < NumPorts; p++) begin : gen_asserts
    `ASSERT(TwoPackets_A, count_q[p] != 2'd3)
  end

endmodule
