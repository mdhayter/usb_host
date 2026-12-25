// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Carries state and events from one clock domain to another with one handshake, so that what
// changed together, or in some order, arrives so. When something changes while a transfer is under
// way, the next one takes the state as it is then: the other side may miss a state in between, but
// always gets the last one. No event is lost, though two of the same bit may become one.
//
// Both sides must be in reset at the same time, and the state is 0 after it.

module usb_ehci_state_sync #(
  parameter int unsigned StateWidth = 1,
  parameter int unsigned EventWidth = 1
) (
  input  logic                  clk_src_i,
  input  logic                  rst_src_ni,
  input  logic [StateWidth-1:0] state_i,
  input  logic [EventWidth-1:0] event_i,   // pulses. They arrive with the state of their cycle, or
                                           // with a later one.
  input  logic                  clk_dst_i,
  input  logic                  rst_dst_ni,
  output logic [StateWidth-1:0] state_o,
  output logic [EventWidth-1:0] event_o,   // pulses, in the first cycle of the state
  output logic                  update_o   // pulse: state_o is from a new transfer
);

  // Source
  logic                  busy_q, busy_d;
  logic                  req_q, req_d;          // a cycle after the data, as prim_sync_reqack_data
                                                // wants it
  logic [StateWidth-1:0] state_q, state_d;
  logic [EventWidth-1:0] event_q, event_d;      // in the transfer
  logic [EventWidth-1:0] waiting_q, waiting_d;  // for the next
  logic                  ack;

  always_comb begin
    busy_d    = busy_q && !ack;
    req_d     = busy_q && !ack;
    state_d   = state_q;
    event_d   = event_q;
    waiting_d = waiting_q | event_i;
    if (!busy_q && (state_i != state_q || waiting_d != '0)) begin
      busy_d    = 1'b1;
      state_d   = state_i;
      event_d   = waiting_d;
      waiting_d = '0;
    end
  end

  always_ff @(posedge clk_src_i or negedge rst_src_ni) begin
    if (!rst_src_ni) begin
      busy_q    <= 1'b0;
      req_q     <= 1'b0;
      state_q   <= '0;
      event_q   <= '0;
      waiting_q <= '0;
    end else begin
      busy_q    <= busy_d;
      req_q     <= req_d;
      state_q   <= state_d;
      event_q   <= event_d;
      waiting_q <= waiting_d;
    end
  end

  // Destination
  logic                  arrived;
  logic [StateWidth-1:0] state_arrived, dst_state_q;
  logic [EventWidth-1:0] event_arrived, dst_event_q;
  logic                  update_q;

  prim_sync_reqack_data #(
    .Width(StateWidth + EventWidth)
  ) u_sync (
    .clk_src_i,
    .rst_src_ni,
    .clk_dst_i,
    .rst_dst_ni,
    .req_chk_i(1'b1),
    .src_req_i(req_q),
    .src_ack_o(ack),
    .dst_req_o(arrived),
    .dst_ack_i(arrived),
    .data_i   ({state_q, event_q}),
    .data_o   ({state_arrived, event_arrived})
  );

  always_ff @(posedge clk_dst_i or negedge rst_dst_ni) begin
    if (!rst_dst_ni) begin
      dst_state_q <= '0;
      dst_event_q <= '0;
      update_q    <= 1'b0;
    end else begin
      update_q    <= arrived;
      dst_event_q <= arrived ? event_arrived : '0;
      if (arrived) begin
        dst_state_q <= state_arrived;
      end
    end
  end

  assign state_o  = dst_state_q;
  assign event_o  = dst_event_q;
  assign update_o = update_q;

endmodule
