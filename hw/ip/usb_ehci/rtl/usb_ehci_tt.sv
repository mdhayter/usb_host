// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Root-port transaction translator: between the schedule engine's requests and usb_ehci_xact. While
// pass_i is high, as for one port at high speed, everything passes through. Otherwise it answers
// split transactions as the translator of a hub does (USB 2.0 sections 11.14 to 11.18), and runs
// the transactions in them on the port. doc/root_port_tt.md has the reasons for what differs from a
// hub.
//
// Control and bulk: there are two buffers. A start-split gets an ACK if it has one, a
// complete-split a NYET until the transaction has a result. An error on the port is tried up to
// three times, and then a STALL. A result that nobody collects is dropped after 8 frames.
//
// Interrupt: a start-split has no answer. The transaction runs on the port in the next microframes,
// before any control and bulk one, and its result is for a complete-split later (see
// usb_ehci_tt_periodic). Without a result that gets a NYET. An error is reported as one, with ERR.
//
// With two ports a split has the number of its port, from 1 on, and one transaction at a time runs
// on either of them.
//
// Isochronous: the same, but the packet can be on the port while its parts still come, or go to
// complete-splits (see usb_ehci_tt_iso).

`include "prim_assert.sv"

module usb_ehci_tt
  import usb_ehci_pkg::*;
#(
  parameter  int unsigned NumPorts  = 1,
  localparam int unsigned PortWidth = prim_util_pkg::vbits(NumPorts)
) (
  input  logic        clk_i,
  input  logic        rst_ni,

  // The schedule engine's transactions, one at a time, as for usb_ehci_xact
  input  logic        req_valid_i,
  output logic        req_ready_o,
  input  xact_req_t   req_i,
  output logic        rsp_valid_o,
  input  logic        rsp_ready_i,
  output xact_rsp_t   rsp_o,
  // The packet buffer
  output logic [12:0] buf_raddr_o,
  input  logic [7:0]  buf_rdata_i,
  output logic        buf_we_o,
  output logic [12:0] buf_waddr_o,
  output logic [7:0]  buf_wdata_o,

  // The ports. When one isn't enabled everything that is held for it is dropped.
  input  logic                      pass_i,   // may change only while no port is enabled
  input  logic       [NumPorts-1:0] enabled_i,
  input  usb_speed_e [NumPorts-1:0] speed_i,
  input  logic        uframe_i,      // pulse: a microframe starts
  input  logic [2:0]  uframe_num_i,  // the end of its number
  input  logic [NumPorts-1:0][15:0] time_left_i,  // cycles until the port's next SOF
  output logic        result_o,      // pulse: control or bulk complete-splits have an answer now

  // usb_ehci_xact, with the port of its transaction and the time that this may take
  output logic [PortWidth-1:0] xport_o,
  output logic [15:0] xtime_left_o,
  output logic        xreq_valid_o,
  input  logic        xreq_ready_i,
  output xact_req_t   xreq_o,
  input  logic        xrsp_valid_i,
  output logic        xrsp_ready_o,
  input  xact_rsp_t   xrsp_i,
  output logic        xstream_o,       // an OUT whose payload still comes
  output logic        xstream_open_o,
  output logic [10:0] xstream_len_o,
  input  logic [12:0] xbuf_raddr_i,
  output logic [7:0]  xbuf_rdata_o,
  input  logic        xbuf_we_i,
  input  logic [12:0] xbuf_waddr_i,
  input  logic [7:0]  xbuf_wdata_i
);

  // The largest packet of an endpoint at full speed that isn't isochronous
  localparam logic [10:0] MaxLen = 11'd64;
  localparam logic [1:0]  MaxTries = 2'd3;
  // Microframes until a result is dropped: 8 frames
  localparam logic [6:0]  MaxAge = 7'd64;
  localparam int unsigned NumIso = 4;
  localparam int unsigned IsoWidth = $clog2(NumIso);

  typedef enum logic [2:0] {
    BufFree,
    BufFilling,  // its payload is still copied
    BufWaiting,
    BufRunning,  // on the port
    BufDone      // with a result
  } buf_state_e;

  typedef struct packed {
    buf_state_e state;
    xact_kind_e kind;
    logic [6:0] addr;
    logic [3:0] endp;
    logic       control;
    logic       low;
    logic [PortWidth-1:0] port;
    logic       data1;
    logic [6:0] len;    // of the payload to send or, with the result, received
    logic [1:0] tries;  // that failed
    logic [3:0] pid;    // the result
    logic [6:0] age;    // of the result, in microframes
  } tt_buf_t;

  typedef enum logic [2:0] {
    StIdle,
    StWire,     // passed through to usb_ehci_xact
    StCheck,    // a split: is there a buffer for it?
    StFill,     // the payload of a start-split goes to the buffer
    StDeliver,  // that of a result goes to the packet buffer
    StAnswer
  } state_e;

  state_e        state_q, state_d;
  xact_req_t     req_q, req_d;
  xact_rsp_t     rsp_q, rsp_d;
  logic          idx_q, idx_d;        // the buffer of the split
  logic [7:0]    cnt_q, cnt_d;        // bytes read, of which one is on its way
  tt_buf_t [1:0] bufs_q, bufs_d;
  logic          newest_q, newest_d;  // the buffer that was taken last
  logic          run_q, run_d;        // usb_ehci_xact works for us
  logic          run_idx_q, run_idx_d;
  logic          run_per_q, run_per_d;    // on an interrupt transaction
  logic          run_drop_q, run_drop_d;  // but the port was disabled since
  logic          hold_q, hold_d;      // what is next doesn't fit into the frame
  logic          per_hold_q, per_hold_d;  // nor does the next interrupt transaction
  logic [3:0]    per_idx_q, per_idx_d;    // the entry of an interrupt split
  logic [IsoWidth-1:0] iso_idx_q, iso_idx_d;  // or of an isochronous one,
  logic [9:0]    iso_place_q, iso_place_d;    // and where its payload is in the packet

  logic [PortWidth-1:0] run_port_q, run_port_d;  // of the transaction in usb_ehci_xact
  logic [PortWidth-1:0] per_port;                // and of the next periodic one

  // The port of the split. One port takes them all, whatever number they have.
  logic [PortWidth-1:0] req_port;
  logic                 port_ok;
  if (NumPorts == 1) begin : gen_one_port
    assign req_port = '0;
    assign port_ok  = enabled_i[0];
  end else begin : gen_ports
    assign req_port = PortWidth'(req_q.split.port - 7'd1);
    assign port_ok  = (req_q.split.port != '0) && (req_q.split.port <= 7'(NumPorts)) &&
                      enabled_i[req_port] && (speed_i[req_port] != SpeedHigh);
  end

  // Which buffer has the endpoint? A bulk endpoint is one for each direction.
  logic [1:0] match;
  always_comb begin
    for (int unsigned i = 0; i < 2; i++) begin
      match[i] = (bufs_q[i].state != BufFree) && (bufs_q[i].addr == req_q.addr) &&
                 (bufs_q[i].endp == req_q.endp) &&
                 (bufs_q[i].control || bufs_q[i].kind == req_q.kind);
    end
  end

  logic refuse, late, interrupt, iso, send_data;
  assign refuse    = !port_ok || !req_q.split.en || (req_q.len > MaxLen && !iso);
  assign late      = req_q.periodic && (req_q.uframe != uframe_num_i);
  assign interrupt = (req_q.split.ep_type == 2'd3);
  assign iso       = (req_q.split.ep_type == 2'd1);
  assign send_data = (req_q.kind != XactIn);

  ////////////////////////////
  // Interrupt transactions //
  ////////////////////////////

  logic        per_match_done, per_take, per_full, per_add;
  logic        per_look, per_valid, per_start, per_again, per_done;
  logic [3:0]  per_match_idx, per_match_pid, per_add_idx, per_run_idx;
  logic [6:0]  per_match_len;
  xact_req_t   per_req;
  logic [15:0] per_time;

  // Is the answer on the port one that belongs to the token?
  logic       run_ok;
  xact_kind_e run_kind;
  assign run_kind = run_per_q ? per_req.kind : bufs_q[run_idx_q].kind;
  always_comb begin
    unique case (xrsp_i.pid)
      PidNak, PidStall:   run_ok = 1'b1;
      PidAck:             run_ok = (run_kind != XactIn);
      PidData0, PidData1: run_ok = (run_kind == XactIn);
      default:            run_ok = 1'b0;
    endcase
    if (xrsp_i.flags != '0) begin
      run_ok = 1'b0;
    end
  end

  logic                iso_start_ok, iso_start_new, iso_start, iso_filled, iso_take;
  logic [IsoWidth-1:0] iso_start_idx, iso_match_idx, iso_run_idx;
  logic [9:0]          iso_start_place, iso_match_place;
  xact_rsp_t           iso_rsp;
  logic [NumIso-1:0]   iso_held;
  logic [10:0]         iso_run_len;
  logic                iso_run_open;

  usb_ehci_tt_periodic #(
    .NumEntries(16),
    .NumIso    (NumIso),
    .NumPorts  (NumPorts)
  ) u_periodic (
    .clk_i,
    .rst_ni,
    .clear_i     (~enabled_i),
    .uframe_i,
    .port_i      (req_port),
    .req_i       (req_q),
    .match_done_o(per_match_done),
    .match_idx_o (per_match_idx),
    .match_pid_o (per_match_pid),
    .match_len_o (per_match_len),
    .take_i      (per_take),
    .full_o      (per_full),
    .add_idx_o   (per_add_idx),
    .add_i       (per_add),
    .add_iso_i   (iso),
    .add_iso_idx_i(iso_start_idx),
    .run_look_o  (per_look),
    .run_valid_o (per_valid),
    .run_idx_o   (per_run_idx),
    .run_req_o   (per_req),
    .run_port_o  (per_port),
    .run_iso_idx_o(iso_run_idx),
    .iso_held_o  (iso_held),
    .run_time_o  (per_time),
    .run_start_i (per_start),
    .run_again_i (per_again),
    .run_done_i  (per_done),
    .run_pid_i   (run_ok ? xrsp_i.pid : PidPreErr),
    .run_len_i   (run_ok ? xrsp_i.len[6:0] : '0)
  );

  // Only data counts from an isochronous endpoint.
  usb_ehci_tt_iso #(
    .NumEntries(NumIso),
    .NumPorts  (NumPorts)
  ) u_iso (
    .clk_i,
    .rst_ni,
    .clear_i       (~enabled_i),
    .uframe_i,
    .port_i        (req_port),
    .req_i         (req_q),
    .start_ok_o    (iso_start_ok),
    .start_new_o   (iso_start_new),
    .start_idx_o   (iso_start_idx),
    .start_place_o (iso_start_place),
    .start_i       (iso_start),
    .filled_i      (iso_filled),
    .match_idx_o   (iso_match_idx),
    .match_place_o (iso_match_place),
    .match_rsp_o   (iso_rsp),
    .take_i        (iso_take),
    .held_i        (iso_held),
    .run_idx_i     (iso_run_idx),
    .run_len_o     (iso_run_len),
    .run_open_o    (iso_run_open),
    .run_start_i   (per_start && per_req.iso),
    .run_again_i   (per_again && per_req.iso),
    .run_rx_i      (run_q && run_per_q && per_req.iso && xbuf_we_i && !run_drop_q),
    .run_rx_place_i(xbuf_waddr_i[9:0]),
    .run_done_i    (per_done && per_req.iso),
    .run_ok_i      (run_ok && xrsp_i.pid[1:0] == 2'b11),
    .run_rx_len_i  (xrsp_i.len)
  );

  logic per_next;  // the next one for the port is an interrupt or isochronous transaction
  assign per_next = per_valid && !per_hold_q;

  assign xstream_o      = per_next && per_req.iso && (per_req.kind == XactOut) && !pass_i;
  assign xstream_open_o = iso_run_open;
  assign xstream_len_o  = iso_run_len;

  // usb_ehci_xact starts nothing that does not fit into this time.
  logic [15:0] time_left;
  assign time_left    = time_left_i[xport_o];
  assign xtime_left_o = (run_q && run_per_q && per_time < time_left) ? per_time : time_left;

  // What runs on the port next: the buffer that was taken first
  logic run_next, run_start;
  logic [PortWidth-1:0] next_port;
  assign run_next  = (bufs_q[!newest_q].state == BufWaiting) ? !newest_q : newest_q;
  assign next_port = per_next ? per_port : bufs_q[run_next].port;
  assign xport_o   = run_q ? run_port_q : next_port;
  assign run_start = !run_q && enabled_i[next_port] && (state_q != StCheck) &&
                     !(state_q == StFill && iso) &&
                     (per_next || (bufs_q[run_next].state == BufWaiting && !hold_q && !per_look));

  always_comb begin
    state_d      = state_q;
    req_d        = req_q;
    rsp_d        = rsp_q;
    idx_d        = idx_q;
    cnt_d        = '0;
    bufs_d       = bufs_q;
    newest_d     = newest_q;
    run_d        = run_q;
    run_idx_d    = run_idx_q;
    run_per_d    = run_per_q;
    run_port_d   = run_port_q;
    run_drop_d   = run_drop_q || !enabled_i[run_port_q];
    hold_d       = hold_q && !uframe_i;
    per_hold_d   = per_hold_q && !uframe_i;
    per_idx_d    = per_idx_q;
    result_o     = 1'b0;
    req_ready_o  = 1'b0;
    rsp_valid_o  = 1'b0;
    xreq_valid_o = 1'b0;
    xrsp_ready_o = 1'b0;

    per_take     = 1'b0;
    per_add      = 1'b0;
    per_start    = 1'b0;
    per_again    = 1'b0;
    per_done     = 1'b0;
    iso_idx_d    = iso_idx_q;
    iso_place_d  = iso_place_q;
    iso_start    = 1'b0;
    iso_filled   = 1'b0;
    iso_take     = 1'b0;

    for (int unsigned i = 0; i < 2; i++) begin
      if (bufs_q[i].state == BufDone && uframe_i) begin
        bufs_d[i].age = bufs_q[i].age + 7'd1;
        if (bufs_q[i].age == MaxAge) begin
          bufs_d[i].state = BufFree;
        end
      end
    end

    /////////////////
    // On the port //
    /////////////////

    if (run_start) begin
      xreq_valid_o = 1'b1;
      if (xreq_ready_i) begin
        run_d      = 1'b1;
        run_per_d  = per_next;
        run_idx_d  = run_next;
        run_port_d = next_port;
        run_drop_d = 1'b0;
        if (per_next) begin
          per_start = 1'b1;
        end else begin
          bufs_d[run_next].state = BufRunning;
        end
      end
    end
    if (run_q) begin
      xrsp_ready_o = 1'b1;
      if (xrsp_valid_i) begin
        run_d = 1'b0;
        if (!run_drop_q && enabled_i[run_port_q]) begin
          if (run_per_q) begin
            per_hold_d = xrsp_i.flags.not_attempted;
            per_again  = xrsp_i.flags.not_attempted;
            per_done   = !xrsp_i.flags.not_attempted;
          end else if (xrsp_i.flags.not_attempted) begin
            hold_d                  = 1'b1;
            bufs_d[run_idx_q].state = BufWaiting;
          end else if (!run_ok && bufs_q[run_idx_q].tries != MaxTries - 2'd1) begin
            bufs_d[run_idx_q].tries = bufs_q[run_idx_q].tries + 2'd1;
            bufs_d[run_idx_q].state = BufWaiting;
          end else begin
            result_o                = 1'b1;
            bufs_d[run_idx_q].state = BufDone;
            bufs_d[run_idx_q].pid   = run_ok ? xrsp_i.pid : PidStall;
            bufs_d[run_idx_q].len   = run_ok ? xrsp_i.len[6:0] : '0;
          end
        end
      end
    end

    ////////////
    // Splits //
    ////////////

    unique case (state_q)
      StIdle: begin
        req_d = req_i;
        if (pass_i) begin
          xreq_valid_o = req_valid_i;
          req_ready_o  = xreq_ready_i;
          if (req_valid_i && xreq_ready_i) begin
            state_d = StWire;
          end
        end else begin
          req_ready_o = 1'b1;
          if (req_valid_i) begin
            state_d = StCheck;
          end
        end
      end

      StWire: begin
        rsp_valid_o  = xrsp_valid_i;
        xrsp_ready_o = rsp_ready_i;
        if (xrsp_valid_i && rsp_ready_i) begin
          state_d = StIdle;
        end
      end

      StCheck: begin
        rsp_d   = '0;
        state_d = StAnswer;
        if (refuse) begin
          rsp_d.flags.aborted = 1'b1;
        end else if (late) begin
          rsp_d.flags.not_attempted = 1'b1;
        end else if (iso && req_q.split.complete) begin
          iso_idx_d   = iso_match_idx;
          iso_place_d = iso_match_place;
          rsp_d       = iso_rsp;
          iso_take    = 1'b1;
          if (iso_rsp.len != '0) begin
            state_d = StDeliver;
          end
        end else if (iso) begin
          // As for an interrupt endpoint, one without an entry is lost.
          iso_idx_d   = iso_start_idx;
          iso_place_d = iso_start_place;
          iso_start   = iso_start_ok && !(iso_start_new && per_full);
          per_add     = iso_start && iso_start_new;
          if (iso_start && send_data) begin
            state_d = StFill;
          end
        end else if (interrupt && req_q.split.complete) begin
          per_idx_d = per_match_idx;
          rsp_d.pid = PidNyet;
          if (per_match_done) begin
            rsp_d.pid = per_match_pid;
            rsp_d.len = 11'(per_match_len);
            per_take  = 1'b1;
            if (per_match_len != '0) begin
              state_d = StDeliver;
            end
          end
        end else if (interrupt) begin
          // Without a free entry it is lost, and the complete-splits get a NYET.
          per_idx_d = per_add_idx;
          per_add   = !per_full;
          if (!per_full && send_data && req_q.len != '0) begin
            state_d = StFill;
          end
        end else if (req_q.split.complete) begin
          idx_d = match[1];
          if (match == '0) begin
            rsp_d.pid = PidStall;
          end else if (bufs_q[idx_d].state != BufDone) begin
            rsp_d.pid = PidNyet;
          end else begin
            rsp_d.pid           = bufs_q[idx_d].pid;
            rsp_d.len           = 11'(bufs_q[idx_d].len);
            bufs_d[idx_d].state = BufFree;
            if (bufs_q[idx_d].len != '0) begin
              state_d = StDeliver;
            end
          end
        end else begin
          // The endpoint's buffer, also if software has given up what is in it, or else a free one
          idx_d = (match != '0) ? match[1] : (bufs_q[0].state != BufFree);
          if (bufs_q[idx_d].state == BufRunning || (match == '0 && bufs_q[idx_d].state != BufFree))
          begin
            rsp_d.pid = PidNak;
          end else begin
            rsp_d.pid     = PidAck;
            newest_d      = idx_d;
            bufs_d[idx_d] = '{state:   BufWaiting,
                              kind:    req_q.kind,
                              addr:    req_q.addr,
                              endp:    req_q.endp,
                              control: (req_q.split.ep_type == 2'd0),
                              low:     req_q.split.s,
                              port:    req_port,
                              data1:   req_q.data1,
                              len:     req_q.len[6:0],
                              tries:   '0,
                              pid:     '0,
                              age:     '0};
            if (send_data && req_q.len != '0) begin
              bufs_d[idx_d].state = BufFilling;
              state_d             = StFill;
            end
          end
        end
      end

      // The memory gives the byte in the cycle after its address.
      StFill: begin
        cnt_d = cnt_q + 8'd1;
        if (cnt_q == req_q.len[7:0]) begin
          state_d    = StAnswer;
          iso_filled = iso;
          // An interrupt transaction may start before this. The port is slower than the copy.
          if (!interrupt && !iso) begin
            bufs_d[idx_q].state = BufWaiting;
          end
        end
      end

      StDeliver: begin
        cnt_d = cnt_q + 8'd1;
        if (cnt_q == rsp_q.len[7:0]) begin
          state_d = StAnswer;
        end
      end

      StAnswer: begin
        rsp_valid_o = 1'b1;
        if (rsp_ready_i) begin
          state_d = StIdle;
        end
      end

      default: state_d = StIdle;
    endcase

    for (int unsigned i = 0; i < 2; i++) begin
      if (!enabled_i[bufs_d[i].port]) begin
        bufs_d[i].state = BufFree;
      end
    end
  end

  assign rsp_o = (state_q == StWire) ? xrsp_i : rsp_q;

  always_comb begin
    xreq_o = req_i;
    if (!pass_i && per_next) begin
      xreq_o             = per_req;
      xreq_o.low_on_full = per_req.low_on_full && (speed_i[per_port] == SpeedFull);
      if (per_req.iso) begin
        xreq_o.data1 = 1'b0;
        xreq_o.len   = iso_run_len;
      end
    end else if (!pass_i) begin
      xreq_o             = '0;
      xreq_o.kind        = bufs_q[run_next].kind;
      xreq_o.addr        = bufs_q[run_next].addr;
      xreq_o.endp        = bufs_q[run_next].endp;
      xreq_o.data1       = bufs_q[run_next].data1;
      xreq_o.len         = 11'(bufs_q[run_next].len);
      xreq_o.low_on_full = bufs_q[run_next].low &&
                           (speed_i[bufs_q[run_next].port] == SpeedFull);
    end
  end

  ////////////
  // Memory //
  ////////////

  // Port a is for usb_ehci_xact, and port b for the copies from and to the packet buffer. What a
  // transaction from before the port was disabled still receives may have a new owner's place.
  // The first 128 bytes are for control and bulk, and the second KiB is for the interrupt entries.
  // From there on each isochronous transaction has 1 KiB, for the whole packet.
  logic        copy_we;
  logic [12:0] copy_addr, xact_addr;
  logic [9:0]  iso_copy_place;
  logic [7:0]  copy_rdata, xact_rdata;
  logic [7:0]  cnt_before;  // the byte that the memory gives now
  logic [4:0]  copy_place, xact_place;

  assign cnt_before = cnt_q - 8'd1;
  assign copy_we    = (state_q == StFill) && (cnt_q != '0);
  assign copy_place = interrupt ? {1'b1, per_idx_q} : {4'd0, idx_q};
  assign xact_place = run_per_q ? {1'b1, per_run_idx} : {4'd0, run_idx_q};
  assign iso_copy_place = iso_place_q + 10'(copy_we ? cnt_before : cnt_q);
  assign copy_addr  = iso ? {3'd2 + 3'(iso_idx_q), iso_copy_place} :
                            {2'd0, copy_place, copy_we ? cnt_before[5:0] : cnt_q[5:0]};
  assign xact_addr  = (run_per_q && per_req.iso) ?
                      {3'd2 + 3'(iso_run_idx), xbuf_we_i ? xbuf_waddr_i[9:0] : xbuf_raddr_i[9:0]} :
                      {2'd0, xact_place, xbuf_we_i ? xbuf_waddr_i[5:0] : xbuf_raddr_i[5:0]};

  prim_ram_2p #(
    .Width          (8),
    .Depth          (2048 + 1024 * NumIso),
    .DataBitsPerMask(8)
  ) u_ram (
    .clk_a_i  (clk_i),
    .clk_b_i  (clk_i),
    .a_req_i  (1'b1),
    .a_write_i(xbuf_we_i && !run_drop_q),
    .a_addr_i (xact_addr),
    .a_wdata_i(xbuf_wdata_i),
    .a_wmask_i('1),
    .a_rdata_o(xact_rdata),
    .b_req_i  (1'b1),
    .b_write_i(copy_we),
    .b_addr_i (copy_addr),
    .b_wdata_i(buf_rdata_i),
    .b_wmask_i('1),
    .b_rdata_o(copy_rdata),
    .cfg_i    (prim_ram_2p_pkg::RAM_2P_CFG_DEFAULT),
    .cfg_rsp_o()
  );

  assign xbuf_rdata_o = run_q ? xact_rdata : buf_rdata_i;

  always_comb begin
    if (state_q == StWire) begin
      buf_raddr_o = xbuf_raddr_i;
      buf_we_o    = xbuf_we_i;
      buf_waddr_o = xbuf_waddr_i;
      buf_wdata_o = xbuf_wdata_i;
    end else begin
      buf_raddr_o = {req_q.slot, 2'd0, cnt_q};
      buf_we_o    = (state_q == StDeliver) && (cnt_q != '0);
      buf_waddr_o = {req_q.slot, 2'd0, cnt_before};
      buf_wdata_o = copy_rdata;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q    <= StIdle;
      req_q      <= '0;
      rsp_q      <= '0;
      idx_q      <= 1'b0;
      cnt_q      <= '0;
      bufs_q     <= '0;
      newest_q   <= 1'b0;
      run_q      <= 1'b0;
      run_idx_q  <= 1'b0;
      run_per_q  <= 1'b0;
      run_port_q <= '0;
      run_drop_q <= 1'b0;
      hold_q     <= 1'b0;
      per_hold_q <= 1'b0;
      per_idx_q  <= '0;
      iso_idx_q  <= '0;
      iso_place_q <= '0;
    end else begin
      state_q    <= state_d;
      req_q      <= req_d;
      rsp_q      <= rsp_d;
      idx_q      <= idx_d;
      cnt_q      <= cnt_d;
      bufs_q     <= bufs_d;
      newest_q   <= newest_d;
      run_q      <= run_d;
      run_idx_q  <= run_idx_d;
      run_per_q  <= run_per_d;
      run_port_q <= run_port_d;
      run_drop_q <= run_drop_d;
      hold_q     <= hold_d;
      per_hold_q <= per_hold_d;
      per_idx_q  <= per_idx_d;
      iso_idx_q  <= iso_idx_d;
      iso_place_q <= iso_place_d;
    end
  end

  `ASSERT(OneMatch_A, state_q == StCheck |-> $onehot0(match))

endmodule
