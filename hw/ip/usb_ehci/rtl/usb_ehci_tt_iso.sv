// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// The isochronous part of the root-port transaction translator (USB 2.0 sections 11.18 and 11.21):
// the transactions between their first split and their last. Their order on the port is kept in
// usb_ehci_tt_periodic, and their payload, up to 1023 bytes each, in the memory of usb_ehci_tt.
//
// The packet of an OUT comes with one start-split in each microframe, and can go to the port when
// the first one is there. If a part is missing, the packet never gets complete and runs dry, which
// makes the device drop it.
//
// The packet of an IN goes to the complete-splits in parts while it is received, without the last
// two bytes, as they may be the CRC16. The part with its end has a DATA0, and the others MDATA.

`include "prim_assert.sv"

module usb_ehci_tt_iso
  import usb_ehci_pkg::*;
#(
  parameter int unsigned NumEntries = 4,
  parameter int unsigned NumPorts = 1,
  localparam int unsigned IdxWidth = $clog2(NumEntries),
  localparam int unsigned PortWidth = prim_util_pkg::vbits(NumPorts)
) (
  input  logic                  clk_i,
  input  logic                  rst_ni,

  input  logic [NumPorts-1:0]   clear_i,       // drop everything for these ports
  input  logic                  uframe_i,      // a microframe begins

  // The split that is looked at, and the entry for it
  input  xact_req_t             req_i,
  input  logic [PortWidth-1:0]  port_i,
  // A start-split: it can be taken, and begins a transaction
  output logic                  start_ok_o,
  output logic                  start_new_o,
  output logic [IdxWidth-1:0]   start_idx_o,
  output logic [9:0]            start_place_o,  // of the payload in the packet
  input  logic                  start_i,        // it is taken
  input  logic                  filled_i,       // and its payload is in the memory
  // A complete-split: its answer
  output logic [IdxWidth-1:0]   match_idx_o,
  output logic [9:0]            match_place_o,
  output xact_rsp_t             match_rsp_o,
  input  logic                  take_i,

  // The port: which entries still wait for it or are on it, and the one that is or goes next
  input  logic [NumEntries-1:0] held_i,
  input  logic [IdxWidth-1:0]   run_idx_i,
  output logic [10:0]           run_len_o,      // payload that is there, or the most to receive
  output logic                  run_open_o,     // more is to come
  input  logic                  run_start_i,
  input  logic                  run_again_i,    // it was not attempted
  input  logic                  run_rx_i,       // a byte of an IN is received,
  input  logic [9:0]            run_rx_place_i, // with this place in the packet
  input  logic                  run_done_i,
  input  logic                  run_ok_i,
  input  logic [10:0]           run_rx_len_i
);

  `ASSERT_INIT(NumEntriesPow2_A, NumEntries >= 2 && NumEntries == 2 ** IdxWidth)

  // The most payload in one split, and in a packet
  localparam logic [10:0] SplitMax = 11'd188;
  localparam logic [10:0] PacketMax = 11'd1023;
  // Microframes without a complete-split until a result is dropped
  localparam logic [2:0]  ResultAge = 3'd4;

  typedef enum logic [1:0] {
    IsoFree,
    IsoWaiting,
    IsoRunning,  // on the port
    IsoDone      // an IN, not all of which has been collected
  } state_e;

  typedef struct packed {
    state_e      state;
    logic        is_in;
    logic [6:0]  addr;
    logic [3:0]  endp;
    logic [PortWidth-1:0] port;
    logic        open;   // OUT: the last part has not come yet. IN: nothing is received yet
    logic [10:0] len;    // payload that is there; for an open IN, the most to receive
    logic [10:0] given;  // IN: payload that has been collected
    logic        good;   // IN: it has ended without an error
    logic [2:0]  since;  // microframes since the last start-split, or complete-split or end
  } entry_t;

  entry_t [NumEntries-1:0] entries_q, entries_d;

  logic unused_req;
  assign unused_req = ^{req_i.periodic, req_i.uframe, req_i.data1, req_i.slot, req_i.iso,
                        req_i.low_on_full, req_i.split.en, req_i.split.complete,
                        req_i.split.hub_addr, req_i.split.port, req_i.split.ep_type};

  // An endpoint has an entry for each direction, as it is two endpoints.
  logic                is_in, match, any_free;
  logic [IdxWidth-1:0] match_idx, free_idx;
  entry_t              entry;
  assign is_in = (req_i.kind == XactIn);
  always_comb begin
    match     = 1'b0;
    match_idx = '0;
    any_free  = 1'b0;
    free_idx  = '0;
    for (int unsigned i = 0; i < NumEntries; i++) begin
      if (entries_q[i].state == IsoFree) begin
        any_free = 1'b1;
        free_idx = IdxWidth'(i);
      end else if (entries_q[i].addr == req_i.addr && entries_q[i].endp == req_i.endp &&
                   entries_q[i].is_in == is_in) begin
        match     = 1'b1;
        match_idx = IdxWidth'(i);
      end
    end
  end
  assign entry = entries_q[match_idx];

  logic unused_entry;
  assign unused_entry = ^{entry.is_in, entry.addr, entry.endp, entry.port};

  //////////////////
  // Start-splits //
  //////////////////

  // S is for the first part of an OUT, and E for the last. A new transaction takes the place of one
  // of the same endpoint, unless that is on the port.
  logic next_part;
  assign start_new_o   = is_in || req_i.split.s;
  assign next_part     = match && entry.open && entry.since == 3'd1 &&
                         (entry.len + req_i.len <= PacketMax);
  assign start_ok_o    = !start_new_o ? next_part && (req_i.len <= SplitMax) :
                         (match ? entry.state != IsoRunning : any_free) &&
                         (req_i.len <= (is_in ? PacketMax : SplitMax));
  assign start_idx_o   = match ? match_idx : free_idx;
  assign start_place_o = start_new_o ? '0 : entry.len[9:0];

  /////////////////////
  // Complete-splits //
  /////////////////////

  logic [10:0] there, part;
  logic [10:0] given_next;  // the same as entry.given + match_rsp_o.len, but sooner
  logic        ended, last;
  assign match_idx_o   = match_idx;
  assign match_place_o = entry.given[9:0];
  assign ended         = (entry.state == IsoDone);

  always_comb begin
    there = '0;
    if (ended) begin
      there = entry.len - entry.given;
    end else if (entry.state == IsoRunning && !entry.open && entry.len > entry.given + 11'd2) begin
      there = entry.len - entry.given - 11'd2;
    end
    last        = ended && (!entry.good || there <= SplitMax);
    part        = (there < SplitMax) ? there : SplitMax;
    given_next  = entry.given;
    match_rsp_o = '0;
    if (!match || (!ended && part == '0)) begin
      match_rsp_o.pid = PidNyet;
    end else if (ended && !entry.good) begin
      match_rsp_o.pid = PidPreErr;
    end else if (part > req_i.len) begin
      match_rsp_o.flags.overflow = 1'b1;
    end else begin
      match_rsp_o.pid = last ? PidData0 : PidMData;
      match_rsp_o.len = part;
      if (there >= SplitMax) begin
        given_next = entry.given + SplitMax;
      end else begin
        given_next = ended ? entry.len : entry.len - 11'd2;
      end
    end
  end

  //////////////
  // The port //
  //////////////

  assign run_len_o  = entries_q[run_idx_i].len;
  assign run_open_o = entries_q[run_idx_i].open;

  always_comb begin
    entries_d = entries_q;

    for (int unsigned i = 0; i < NumEntries; i++) begin
      if (uframe_i) begin
        if (entries_q[i].since != '1) begin
          entries_d[i].since = entries_q[i].since + 3'd1;
        end
        if (entries_q[i].state == IsoDone && entries_d[i].since == ResultAge) begin
          entries_d[i].state = IsoFree;
        end
      end
      // It was dropped, as it could not run in time.
      if (entries_q[i].state == IsoWaiting && !held_i[i]) begin
        entries_d[i].state = IsoFree;
      end
    end

    if (run_start_i) begin
      entries_d[run_idx_i].state = IsoRunning;
    end
    if (run_again_i) begin
      entries_d[run_idx_i].state = IsoWaiting;
    end
    if (run_rx_i && entries_q[run_idx_i].is_in) begin
      entries_d[run_idx_i].open = 1'b0;
      entries_d[run_idx_i].len  = 11'(run_rx_place_i) + 11'd1;
    end
    if (run_done_i) begin
      entries_d[run_idx_i].state = entries_q[run_idx_i].is_in ? IsoDone : IsoFree;
      entries_d[run_idx_i].good  = run_ok_i;
      entries_d[run_idx_i].len   = run_rx_len_i;
      entries_d[run_idx_i].since = '0;
    end

    if (take_i && match) begin
      entries_d[match_idx].since = '0;
      entries_d[match_idx].given = given_next;
      if (last) begin
        entries_d[match_idx].state = IsoFree;
      end
    end
    if (start_i) begin
      entries_d[start_idx_o].since = '0;
      if (start_new_o) begin
        entries_d[start_idx_o] = '{state: IsoWaiting,
                                   is_in: is_in,
                                   addr:  req_i.addr,
                                   endp:  req_i.endp,
                                   port:  port_i,
                                   open:  1'b1,
                                   len:   is_in ? req_i.len : '0,
                                   given: '0,
                                   good:  1'b0,
                                   since: '0};
      end
    end
    if (filled_i && match) begin
      entries_d[match_idx].len  = entry.len + req_i.len;
      entries_d[match_idx].open = !req_i.split.e;
    end

    for (int unsigned i = 0; i < NumEntries; i++) begin
      if (clear_i[entries_d[i].port]) begin
        entries_d[i].state = IsoFree;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      entries_q <= '0;
    end else begin
      entries_q <= entries_d;
    end
  end

  `ASSERT(StartOk_A, start_i |-> start_ok_o)
  `ASSERT(GivenNext_A, take_i && match |-> given_next == entry.given + match_rsp_o.len)

endmodule
