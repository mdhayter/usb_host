// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// The periodic part of the root-port transaction translator: the interrupt transactions that wait
// for the port, and their results (USB 2.0 section 11.18). The payload is in usb_ehci_tt.
// Isochronous transactions wait here too, for their order, but the rest of them is in
// usb_ehci_tt_iso.
//
// A transaction that came with a start-split in microframe X may run from X+1 on, and must have
// ended when X+4 begins, or else it is dropped. Its result waits for a complete-split, which comes
// in X+4 at the latest. Transactions run in the order in which they came.

`include "prim_assert.sv"

module usb_ehci_tt_periodic
  import usb_ehci_pkg::*;
#(
  parameter int unsigned NumEntries = 16,
  parameter int unsigned NumIso = 4,
  parameter int unsigned NumPorts = 1,
  localparam int unsigned IdxWidth = $clog2(NumEntries),
  localparam int unsigned IsoWidth = $clog2(NumIso),
  localparam int unsigned PortWidth = prim_util_pkg::vbits(NumPorts)
) (
  input  logic                clk_i,
  input  logic                rst_ni,

  input  logic [NumPorts-1:0] clear_i,       // drop everything for these ports
  input  logic                uframe_i,      // a microframe begins

  // The split that is looked at: its endpoint, and the entry for that
  input  xact_req_t           req_i,
  input  logic [PortWidth-1:0] port_i,
  output logic                match_done_o,  // it has a result, which is
  output logic [IdxWidth-1:0] match_idx_o,
  output logic [3:0]          match_pid_o,
  output logic [6:0]          match_len_o,
  input  logic                take_i,        // the result has been given

  // A new transaction, in place of one of the same endpoint
  output logic                full_o,
  output logic [IdxWidth-1:0] add_idx_o,
  input  logic                add_i,
  input  logic                add_iso_i,     // it is number add_iso_idx_i in usb_ehci_tt_iso
  input  logic [IsoWidth-1:0] add_iso_idx_i,

  // The next one for the port, or that it is still looked for
  output logic                run_look_o,
  output logic                run_valid_o,
  output logic [IdxWidth-1:0] run_idx_o,
  output xact_req_t           run_req_o,
  output logic [PortWidth-1:0] run_port_o,
  output logic [IsoWidth-1:0] run_iso_idx_o,
  output logic [NumIso-1:0]   iso_held_o,    // these wait here, or are on the port
  output logic [15:0]         run_time_o,    // cycles until it must have ended
  input  logic                run_start_i,
  input  logic                run_again_i,   // it did not fit before the SOF
  input  logic                run_done_i,    // it has this result
  input  logic [3:0]          run_pid_i,
  input  logic [6:0]          run_len_i
);

  `ASSERT_INIT(NumEntriesPow2_A, NumEntries >= 2 && NumEntries == 2 ** IdxWidth)

  localparam logic [12:0] UframeCycles = 13'd7500;
  localparam logic [2:0]  DropAge = 3'd4;    // microframes from X on until it must have run
  localparam logic [2:0]  ResultAge = 3'd5;  // and until the result is no longer kept

  typedef enum logic [1:0] {
    EntFree,
    EntWaiting,
    EntRunning,
    EntDone
  } state_e;

  typedef struct packed {
    state_e              state;
    xact_kind_e          kind;
    logic [6:0]          addr;
    logic [3:0]          endp;
    logic [PortWidth-1:0] port;
    logic                iso;
    logic [IsoWidth-1:0] iso_idx;
    logic                low;
    logic                data1;
    logic [6:0]          len;  // of the payload to send or, with the result, received
    logic [3:0]          pid;  // the result
    logic [2:0]          age;  // microframes since X
  } entry_t;

  entry_t [NumEntries-1:0] entries_q, entries_d;
  // Where the next one goes, and the oldest that has not run. They are the same entry if there is
  // none or if all are waiting, and differ in the highest bit then.
  logic [IdxWidth:0]       add_q, add_d;
  logic [IdxWidth:0]       run_q, run_d;
  logic [12:0]             cnt_q, cnt_d;      // cycles of this microframe

  logic [15:0]             run_time_q, run_time_d;

  entry_t              run_entry;
  logic [IdxWidth-1:0] add_idx, run_idx;
  assign add_idx   = add_q[IdxWidth-1:0];
  assign run_idx   = run_q[IdxWidth-1:0];
  assign run_entry = entries_q[run_idx];

  logic unused_req;
  assign unused_req = ^{req_i.iso, req_i.low_on_full, req_i.slot, req_i.periodic, req_i.uframe,
                        req_i.len[10:7], req_i.split.en, req_i.split.complete, req_i.split.hub_addr,
                        req_i.split.port, req_i.split.ep_type, run_entry.pid};

  ////////////
  // Splits //
  ////////////

  // An endpoint has an entry for each direction, as it is two endpoints.
  logic [NumEntries-1:0] match;
  always_comb begin
    match_idx_o = '0;
    for (int unsigned i = 0; i < NumEntries; i++) begin
      match[i] = (entries_q[i].state != EntFree) && (entries_q[i].addr == req_i.addr) &&
                 (entries_q[i].endp == req_i.endp) && (entries_q[i].kind == req_i.kind);
      if (match[i]) begin
        match_idx_o = IdxWidth'(i);
      end
    end
  end
  assign match_done_o = (|match) && (entries_q[match_idx_o].state == EntDone);
  assign match_pid_o  = entries_q[match_idx_o].pid;
  assign match_len_o  = entries_q[match_idx_o].len;
  assign full_o       = (entries_q[add_idx].state != EntFree);
  assign add_idx_o    = add_idx;

  //////////////
  // The port //
  //////////////

  // Past those that have run or were dropped, and not past the newest
  assign run_look_o  = (run_q != add_q) &&
                       (run_entry.state == EntFree || run_entry.state == EntDone);
  assign run_valid_o = (run_entry.state == EntWaiting) && (run_entry.age != '0);
  assign run_idx_o   = run_idx;

  always_comb begin
    run_req_o             = '0;
    run_req_o.kind        = run_entry.kind;
    run_req_o.addr        = run_entry.addr;
    run_req_o.endp        = run_entry.endp;
    run_req_o.data1       = run_entry.data1;
    run_req_o.len         = 11'(run_entry.len);
    run_req_o.iso         = run_entry.iso;
    run_req_o.low_on_full = run_entry.low;  // unless the port is at low speed too
  end

  assign run_port_o    = run_entry.port;
  assign run_iso_idx_o = run_entry.iso_idx;
  always_comb begin
    iso_held_o = '0;
    for (int unsigned i = 0; i < NumEntries; i++) begin
      if (entries_q[i].iso && (entries_q[i].state == EntWaiting ||
                               entries_q[i].state == EntRunning)) begin
        iso_held_o[entries_q[i].iso_idx] = 1'b1;
      end
    end
  end

  // The deadline is a whole number of microframes after the beginning of this one. An isochronous
  // transaction only has to begin in time. The register holds what is right in its own cycle, the
  // next one, for an entry that is there a cycle before it starts. Without the register the way
  // from here to the transmitted byte is too long for 60 MHz.
  always_comb begin
    run_time_d = '0;
    if (run_entry.iso) begin
      run_time_d = '1;
    end else if (run_entry.age < DropAge - 3'd1 ||
                 (run_entry.age == DropAge - 3'd1 && cnt_q != UframeCycles)) begin
      run_time_d = 16'(DropAge - run_entry.age) * 16'(UframeCycles) - 16'(cnt_q) - 16'd1;
    end
  end
  assign run_time_o = run_time_q;

  always_comb begin
    entries_d = entries_q;
    add_d     = add_q;
    run_d     = run_q;
    cnt_d     = cnt_q;
    if (uframe_i) begin
      cnt_d = 13'd1;
    end else if (cnt_q != UframeCycles) begin
      cnt_d = cnt_q + 13'd1;
    end

    for (int unsigned i = 0; i < NumEntries; i++) begin
      if (uframe_i && entries_q[i].state != EntFree) begin
        entries_d[i].age = entries_q[i].age + 3'd1;
        if ((entries_q[i].state == EntWaiting && entries_d[i].age == DropAge) ||
            (entries_q[i].state == EntDone && entries_d[i].age == ResultAge)) begin
          entries_d[i].state = EntFree;
        end
      end
    end

    if (run_start_i) begin
      entries_d[run_idx].state = EntRunning;
    end
    if (run_again_i) begin
      entries_d[run_idx].state = (entries_d[run_idx].age >= DropAge) ? EntFree : EntWaiting;
    end
    if (run_done_i) begin
      entries_d[run_idx].state = run_entry.iso ? EntFree : EntDone;
      entries_d[run_idx].pid   = run_pid_i;
      entries_d[run_idx].len   = run_len_i;
    end
    if (run_look_o) begin
      run_d = run_q + (IdxWidth+1)'(1);
    end

    if (take_i) begin
      entries_d[match_idx_o].state = EntFree;
    end
    if (add_i) begin
      // One on the port has to stay. The engine's start-splits are too far apart for that.
      if ((|match) && entries_q[match_idx_o].state != EntRunning) begin
        entries_d[match_idx_o].state = EntFree;
      end
      entries_d[add_idx] = '{state:   EntWaiting,
                             kind:    req_i.kind,
                             addr:    req_i.addr,
                             endp:    req_i.endp,
                             port:    port_i,
                             iso:     add_iso_i,
                             iso_idx: add_iso_idx_i,
                             low:     req_i.split.s && !add_iso_i,
                             data1:   req_i.data1,
                             len:     req_i.len[6:0],
                             pid:     '0,
                             age:     '0};
      add_d              = add_q + (IdxWidth+1)'(1);
    end

    for (int unsigned i = 0; i < NumEntries; i++) begin
      if (clear_i[entries_d[i].port]) begin
        entries_d[i].state = EntFree;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      entries_q  <= '0;
      add_q      <= '0;
      run_q      <= '0;
      cnt_q      <= '0;
      run_time_q <= '0;
    end else begin
      entries_q  <= entries_d;
      add_q      <= add_d;
      run_q      <= run_d;
      cnt_q      <= cnt_d;
      run_time_q <= run_time_d;
    end
  end

  `ASSERT(AddFree_A, add_i |-> !full_o)
  `ASSERT(RunTime_A, run_entry.state == EntRunning |-> run_time_q ==
          (run_entry.iso ? 16'hffff : (run_entry.age >= DropAge) ? 16'h0 :
           16'(DropAge - run_entry.age) * 16'(UframeCycles) - 16'(cnt_q)))

endmodule
