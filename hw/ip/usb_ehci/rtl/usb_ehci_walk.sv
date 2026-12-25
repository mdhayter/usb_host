// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Walks the schedules (EHCI 1.0 sections 4.4 to 4.11). For each queue head it reads the head, loads
// the next qTD if the last one is complete, runs one transaction, and writes back what has changed,
// before it follows the pointer to the next head. So it has only one queue head at a time, and
// changes nothing in memory for a transaction that was not run.
//
// An iTD of the periodic schedule has a transaction for each microframe of its frame (section 4.7).
// The one for this microframe takes the place of a queue head's fields here. Its status is written
// after its data.
//
// An siTD is a full-speed packet of an isochronous endpoint behind a hub (section 4.12.3). Its
// splits have their microframes as those of an interrupt endpoint do, and its fields too take the
// places of a queue head's. Complete-splits in microframes 0 and 1 can belong to the packet of the
// siTD before, to which there is a back pointer. The engine then reads that one, runs its
// complete-split, and reads the first one again if the one before has ended.
//
// When a microframe begins, the periodic schedule goes first, from the frame's entry in the frame
// list. A queue head there runs in the microframes of its S-mask only. What was not reached before
// the next microframe is left out. The rest of the time is for the asynchronous schedule.
//
// The payload moves beside that. A packet received is stored while the engine goes on, but a qTD
// is written back as complete only after its data. While a packet is sent, the next one of its qTD
// is fetched already. That one is used when the queue head comes to it, and dropped when its qTD or
// the schedule ends, or when a doorbell is answered.
//
// After a pass over the whole asynchronous list without a transaction it sleeps, for SleepCycles or
// until the next microframe.
//
// The root port's translator answers at once, while its transaction takes 50 us or more. After a
// pass in which it had nothing for any queue head the engine sleeps too, until it has a result.
//
// A full- or low-speed endpoint is behind a hub, whose translator takes a transaction with a
// start-split and gives its result to a complete-split (EHCI 1.0 section 4.12.1). Each of the two
// is a transaction here, and the queue head's SplitXState says which is next. A complete-split that
// fails is sent again at once.
//
// For an interrupt endpoint each split has its microframes, in the S-mask and the C-mask (section
// 4.12.2). A complete-split that was left out may have lost data. Then the transfer halts if it is
// an IN, and an OUT starts again at its next S-mask microframe.
//
// The complete-splits of a transaction that began late in a frame can be in microframes 0 and 1 of
// the next one, whose list may not have the queue head. Software then puts an FSTN there, with a
// pointer into the list of the frame before (section 4.12.2.2). In these two microframes the engine
// goes that way for the complete-splits, and at the next FSTN without such a pointer it comes back.

`include "prim_assert.sv"

module usb_ehci_walk
  import usb_ehci_pkg::*;
#(
  parameter int unsigned SleepCycles = 500
) (
  input  logic               clk_i,
  input  logic               rst_ni,

  // The periodic schedule: it should run, and it does, or hasn't stopped yet
  input  logic               periodic_enable_i,
  output logic               periodic_active_o,
  input  logic [31:12]       list_base_i,     // PERIODICLISTBASE
  input  logic [12:0]        frindex_i,       // new with uframe_i
  // The asynchronous one
  input  logic               enable_i,
  output logic               active_o,
  output logic               reclamation_o,   // USBSTS.RECLAMATION
  // USBCMD.IAAD, and the answer: nothing is held of a queue head that has left the list before it
  input  logic               doorbell_i,
  output logic               async_advance_o,  // pulse
  input  logic               uframe_i,        // a microframe begins
  input  logic               root_tt_i,       // splits are for the root ports' translator,
  input  logic               root_hub0_i,     // but only those for hub address 0
  input  logic               tt_result_i,     // pulse: it has a result
  // ASYNCLISTADDR: the queue head to read, which this engine moves on
  input  logic [31:5]        addr_i,
  output logic               addr_we_o,
  output logic [31:5]        addr_o,
  // For USBSTS: pulses, after memory has been written
  output logic               usbint_o,
  output logic               usberrint_o,

  // Descriptors: see usb_ehci_desc
  output logic               desc_valid_o,
  output dma_req_t           desc_req_o,
  input  logic               desc_done_i,
  input  logic               desc_err_i,
  input  logic               desc_rword_we_i,
  input  logic [3:0]         desc_rword_idx_i,
  input  logic [31:0]        desc_rword_i,
  input  logic [3:0]         desc_wword_idx_i,
  output logic [31:0]        desc_wword_o,

  // Payload: see usb_ehci_mover
  output logic               move_valid_o,
  output logic               move_to_mem_o,
  output logic [2:0]         move_slot_o,
  output logic [31:12]       move_page_o,
  output logic [31:12]       move_next_page_o,
  output logic [11:0]        move_offset_o,
  output logic [10:0]        move_len_o,
  input  logic               move_done_i,
  input  logic               move_err_i,

  // The packet buffer's slots: see usb_ehci_pktbuf
  input  logic               slot_valid_i,
  input  logic [2:0]         slot_i,
  output logic               slot_take_o,
  output logic               slot_free_o,
  output logic [2:0]         slot_free_idx_o,

  // Transactions
  output logic               xreq_valid_o,
  input  logic               xreq_ready_i,
  output xact_req_t          xreq_o,
  input  logic               xrsp_valid_i,
  output logic               xrsp_ready_o,
  input  xact_rsp_t          xrsp_i
);

  // The packet buffer's slots have room for no more.
  localparam logic [10:0] MaxPacketLimit = 11'd1024;

  // Words of a queue head. From WordNext on they are the overlay, laid out as a qTD.
  localparam logic [3:0] WordLink    = 4'd0;
  localparam logic [3:0] WordEp      = 4'd1;
  localparam logic [3:0] WordHub     = 4'd2;
  localparam logic [3:0] WordCurrent = 4'd3;
  localparam logic [3:0] WordNext    = 4'd4;
  localparam logic [3:0] WordAlt     = 4'd5;
  localparam logic [3:0] WordToken   = 4'd6;
  localparam logic [3:0] WordBuf     = 4'd7;
  localparam logic [3:0] WordProg    = 4'd8;   // C-prog-mask
  localparam logic [3:0] WordTag     = 4'd9;   // S-bytes and FrameTag
  localparam logic [3:0] QhWords     = 4'd12;
  // Of a qTD
  localparam logic [3:0] QtdWordToken = 4'd2;
  localparam logic [3:0] QtdWords     = 4'd8;
  // Of an iTD: the transactions from ItdXact on, then seven pages, with other fields in the first
  // three
  localparam logic [3:0] ItdXact    = 4'd1;
  localparam logic [3:0] ItdPage    = 4'd9;
  localparam logic [3:0] ItdLast    = 4'd15;
  // Of an siTD
  localparam logic [3:0] SitdEp     = 4'd1;
  localparam logic [3:0] SitdMasks  = 4'd2;
  localparam logic [3:0] SitdState  = 4'd3;
  localparam logic [3:0] SitdPage0  = 4'd4;
  localparam logic [3:0] SitdPage1  = 4'd5;
  localparam logic [3:0] SitdBack   = 4'd6;

  // The most payload in a split of an isochronous endpoint (USB 2.0 section 11.18.1, and EHCI 1.0
  // section 4.12.3.3.2)
  localparam logic [10:0] IsoStartMax    = 11'd188;
  localparam logic [10:0] IsoCompleteMax = 11'd192;

  `ASSERT_INIT(SleepCyclesMin_A, SleepCycles >= 1)

  localparam int unsigned SleepWidth = $clog2(SleepCycles + 1);

  // When the NAK counters are loaded again (EHCI 1.0 section 4.9.1)
  typedef enum logic [1:0] {
    NakWaitHead,   // from the next queue head with H on
    NakReload,     // in each queue head, for one pass
    NakWaitStart   // not before the next start event
  } nak_state_e;

  typedef enum logic [4:0] {
    StOff,       // the asynchronous schedule is off
    StSleep,
    StReadList,  // the periodic schedule: the entry in the frame list
    StReadLink,  // the pointers of an element that isn't a queue head
    StFollow,    // which of them is the way?
    StLink,      // where the pointer leads
    StReadItd,
    StReadSitd,
    StCheckSitd,
    StReadQh,
    StCheckQh,   // is there something to do for it?
    StReadQtd,
    StStart,     // get a slot of the packet buffer
    StFill,      // OUT: have the payload fetched
    StFilled,    // OUT: wait for it
    StSend,
    StWait,
    StRetry,     // asynchronous: it didn't fit before the SOF
    StResult,
    StIsoResult,
    StLost,      // a periodic complete-split was left out
    StStore,     // a qTD ends: wait for its payload to be in memory
    StWriteQh,
    StWriteQtd,
    StWriteItd,
    StWriteSitd,
    StNext,
    StError      // a DMA access failed, which stops the controller
  } state_e;

  // Which siTD is it?
  typedef enum logic [1:0] {
    BackNone,   // the one in the list
    BackThere,  // the one before
    BackDone    // the one in the list again, after the one before has ended
  } back_e;

  // Types of element, in the pointers of the periodic schedule
  localparam logic [1:0] TypeItd  = 2'd0;
  localparam logic [1:0] TypeQh   = 2'd1;
  localparam logic [1:0] TypeSitd = 2'd2;
  localparam logic [1:0] TypeFstn = 2'd3;
  // The words of an FSTN
  localparam logic [3:0] FstnNormal = 4'd0;
  localparam logic [3:0] FstnBack   = 4'd1;

  state_e            state_q, state_d;
  logic              due_q, due_d;            // periodic work of a new microframe
  logic              per_q, per_d;            // in the periodic schedule
  logic              per_on_q, per_on_d;
  logic              async_on_q, async_on_d;
  logic [12:0]       frindex_q, frindex_d;    // of the periodic walk
  logic [31:0]       link_q, link_d;          // to the element of it that is read
  logic              recovery_q, recovery_d;  // in the list of the frame before,
  logic [31:0]       saved_q, saved_d;        // and this is the way back
  logic [11:0][31:0] qh_q, qh_d;
  logic              itd_q, itd_d;          // an iTD's transaction, in the places of a queue head's
  logic              sitd_q, sitd_d;        // or an siTD
  back_e             back_q, back_d;
  logic [31:5]       before_q, before_d;    // its address, if back_q is BackThere
  logic [1:0]        tries_q, tries_d;      // a complete-split of an siTD was sent again
  logic              new_q, new_d;          // the overlay has a qTD that the one in memory hasn't
  logic              reloaded_q, reloaded_d;  // it has another NAK counter than the one in memory
  logic              retired_q, retired_d;
  logic              again_q, again_d;    // this queue head goes on, not the next one
  logic              usbint_q, usbint_d;
  logic              usberrint_q, usberrint_d;
  logic              slot_used_q, slot_used_d;
  logic [2:0]        slot_q, slot_d;
  logic [7:0]        release_q, release_d;    // slots to give back, one in each cycle
  logic              reclamation_q, reclamation_d;
  nak_state_e        nak_state_q, nak_state_d;
  logic              doorbell_q, doorbell_d;  // it was there before this queue head was read
  logic [SleepWidth-1:0] sleep_q, sleep_d;    // cycles left
  logic              seen_q, seen_d;          // the head, if it is read again, has counted
  logic              blocked_q, blocked_d;    // the translator had nothing in this pass
  logic              result_q, result_d;      // but it has a result since the pass began
  xact_rsp_t         rsp_q, rsp_d;

  // The queue head's fields
  qtd_token_t  token;
  logic [10:0] max_packet;
  logic        head;                // H: the head of the asynchronous list
  logic        first;               // and a new pass begins with it
  logic [3:0]  nak_reload;          // RL
  logic [3:0]  nak_cnt;             // loaded again if this is the time for it
  logic        dtc;                 // the toggle comes from the qTD, not from the queue head
  logic [1:0]  eps;                 // endpoint speed, as usb_speed_e
  logic        split;               // through a hub's translator
  logic [31:5] qh_addr;
  logic [7:0]  s_mask, c_mask, c_prog;
  logic [2:0]  uframe;
  logic [4:0]  frame, frame_tag;
  logic [6:0]  s_bytes;             // of an IN, received with complete-splits so far
  logic        inactivate;          // I: software wants to change the masks
  logic        enable;              // of the schedule that it is in
  logic        complete;            // and the next one is a complete-split
  logic        use_alt;
  logic [31:5] next_qtd;
  logic        next_end;            // T: there is no next qTD
  assign token      = qh_q[WordToken];
  assign max_packet = (qh_q[WordEp][26:16] > MaxPacketLimit) ? MaxPacketLimit : qh_q[WordEp][26:16];
  assign head       = qh_q[WordEp][15] && !per_q;
  assign first      = head && !seen_q;
  assign nak_reload = per_q ? '0 : qh_q[WordEp][31:28];
  assign dtc        = qh_q[WordEp][14];
  assign eps        = qh_q[WordEp][13:12];
  assign split      = (eps != SpeedHigh);
  assign complete   = split && token.split && !(sitd_q && token.pid != QtdPidIn);
  assign qh_addr    = per_q ? link_q[31:5] : addr_i;
  assign s_mask     = qh_q[WordHub][7:0];
  assign c_mask     = qh_q[WordHub][15:8];
  assign c_prog     = qh_q[WordProg][7:0];
  assign frame_tag  = qh_q[WordTag][4:0];
  assign s_bytes    = (per_q && complete) ? qh_q[WordTag][11:5] : '0;
  assign uframe     = frindex_q[2:0];
  assign frame      = frindex_q[7:3];
  assign inactivate = per_q && split && qh_q[WordEp][7];
  assign enable     = per_q ? periodic_enable_i : enable_i;
  assign use_alt    = (token.total != '0) && !qh_q[WordAlt][0];
  assign next_qtd   = use_alt ? qh_q[WordAlt][31:5] : qh_q[WordNext][31:5];
  assign next_end   = !use_alt && qh_q[WordNext][0];

  /////////////////////////
  // Result, and payload //
  /////////////////////////

  logic [10:0] len;
  qtd_token_t  token_next;
  logic [11:0] offset_next;
  logic [3:0]  nak_cnt_next;
  logic        ping, moved, again, retired, usbint, usberrint;
  logic        part;
  logic        store;  // an IN's payload goes to memory
  logic [7:0]  uframe_bit, c_prog_next;  // the latter with this complete-split

  assign uframe_bit  = 8'd1 << uframe;
  assign c_prog_next = c_prog | uframe_bit;

  usb_ehci_qtd u_qtd (
    .token_i     (token),
    .split_i     (split),
    .interrupt_i (per_q),
    .got_i       (s_bytes),
    .last_i      ((c_mask & ~c_prog_next) == '0),
    .offset_i    (qh_q[WordBuf][11:0]),
    .max_packet_i(max_packet),
    .nak_reload_i(nak_reload),
    .nak_cnt_i   (qh_q[WordAlt][4:1]),
    .rsp_i       (rsp_q),
    .len_o       (len),
    .ping_o      (ping),
    .token_o     (token_next),
    .offset_o    (offset_next),
    .nak_cnt_o   (nak_cnt_next),
    .moved_o     (moved),
    .part_o      (part),
    .again_o     (again),
    .retired_o   (retired),
    .usbint_o    (usbint),
    .usberrint_o (usberrint)
  );

  // A periodic queue head has one packet in a microframe. If it should have more, its driver sees a
  // transaction error, and the queue goes on.
  qtd_token_t token_new;
  always_comb begin
    token_new = token_next;
    if (per_q && !split && moved && qh_q[WordHub][31]) begin
      token_new.xact_err = 1'b1;
    end
  end

  qtd_token_t iso_token;
  logic        iso_store, iso_again, iso_usbint, iso_usberrint;
  logic [11:0] iso_offset;
  logic [4:0]  iso_position;
  usb_ehci_iso u_iso (
    .token_i    (token),
    .high_bw_i  (qh_q[WordHub][31]),
    .split_i    (sitd_q),
    .offset_i   (qh_q[WordBuf][11:0]),
    .position_i (qh_q[WordTag][4:0]),
    .sent_i     (len),
    .last_i     ((c_mask & ~c_prog_next) == '0),
    .last_try_i (tries_q == 2'd2 || rsp_q.flags.not_attempted),
    .rsp_i      (rsp_q),
    .token_o    (iso_token),
    .offset_o   (iso_offset),
    .position_o (iso_position),
    .store_o    (iso_store),
    .again_o    (iso_again),
    .usbint_o   (iso_usbint),
    .usberrint_o(iso_usberrint)
  );

  assign store = (moved || part) && token.pid == QtdPidIn && rsp_q.len != '0;

  // There are five pages. More would be an error of software's; then the last one is used. Of an
  // iTD's pages the two that its transaction can use are the first two here. An siTD has only two,
  // and the second is here once more as the third.
  function automatic logic [31:12] page_ptr(logic [11:0][31:0] qh, logic [3:0] index);
    return qh[WordBuf + ((index > 4'd4) ? 4'd4 : index)][31:12];
  endfunction

  logic [2:0] page;
  assign page = itd_q ? '0 : token.c_page;

  // Where the next packet, or the next part of one, goes
  logic [12:0] in_offset;
  logic [3:0]  in_page;
  assign in_offset = 13'(qh_q[WordBuf][11:0]) + 13'(s_bytes);
  assign in_page   = 4'(page) + 4'(in_offset[12]);

  // What the mover does, until its answer
  typedef struct packed {
    logic         to_mem;     // an IN's, whose slot is free after it
    logic [2:0]   slot;
    logic [31:12] page;
    logic [31:12] next_page;
    logic [11:0]  offset;
    logic [10:0]  len;
  } move_t;
  move_t       move_q, move_d;
  move_t       in_move;             // of the packet received
  assign in_move = '{to_mem:    1'b1,
                     slot:      slot_q,
                     page:      page_ptr(qh_q, in_page),
                     next_page: page_ptr(qh_q, in_page + 4'd1),
                     offset:    in_offset[11:0],
                     len:       rsp_q.len};
  logic        moving_q, moving_d;
  logic        failed_q, failed_d;  // an access of its failed, which stops the controller

  // The packet after this one, if this one is an OUT that goes well. Not through a translator,
  // which is slower than the memory.
  logic [14:0] ahead_total;
  logic [10:0] ahead_len;
  logic [12:0] ahead_offset;
  logic [3:0]  ahead_page;
  assign ahead_total  = token.total - 15'(len);
  assign ahead_len    = (ahead_total < 15'(max_packet)) ? ahead_total[10:0] : max_packet;
  assign ahead_offset = 13'(qh_q[WordBuf][11:0]) + 13'(len);
  assign ahead_page   = 4'(token.c_page) + 4'(ahead_offset[12]);

  // A packet that was fetched ahead, or is being fetched: its qTD, and where it is in that
  typedef struct packed {
    logic [31:5] qtd;
    logic [2:0]  page;
    logic [11:0] offset;
  } place_t;
  logic        ahead_valid_q, ahead_valid_d;
  logic        ahead_drop;     // give it back unused; only while nothing moves
  logic [2:0]  ahead_slot_q, ahead_slot_d;
  place_t      ahead_place_q, ahead_place_d;
  logic        ahead_hit;
  assign ahead_hit = ahead_valid_q && !per_q && token.pid == QtdPidOut && !ping && !split &&
                     ahead_place_q == {qh_q[WordCurrent][31:5], token.c_page, qh_q[WordBuf][11:0]};

  assign move_valid_o     = moving_q;
  assign move_to_mem_o    = move_q.to_mem;
  assign move_slot_o      = move_q.slot;
  assign move_page_o      = move_q.page;
  assign move_next_page_o = move_q.next_page;
  assign move_offset_o    = move_q.offset;
  assign move_len_o       = move_q.len;

  always_comb begin
    xreq_o          = '0;
    xreq_o.periodic = per_q;
    xreq_o.uframe   = uframe;
    xreq_o.addr  = qh_q[WordEp][6:0];
    xreq_o.endp  = qh_q[WordEp][11:8];
    xreq_o.data1 = token.data1;
    xreq_o.slot  = slot_q;
    xreq_o.len   = len;
    xreq_o.iso   = itd_q || sitd_q;
    unique case (token.pid)
      QtdPidOut:   xreq_o.kind = ping ? XactPing : XactOut;
      QtdPidSetup: xreq_o.kind = XactSetup;
      default: begin
        xreq_o.kind = XactIn;
        xreq_o.len  = (itd_q || sitd_q) ? len : max_packet - 11'(s_bytes);
        // The root port's translator needs to know how much the whole packet can have.
        if (sitd_q && !complete) begin
          xreq_o.len = token.total[10:0];
        end
      end
    endcase
    if (split) begin
      xreq_o.split = '{en:       1'b1,
                       complete: complete,
                       hub_addr: qh_q[WordHub][22:16],
                       port:     qh_q[WordHub][29:23],
                       s:        (eps == SpeedLow),
                       e:        1'b0,
                       // C: a control endpoint
                       ep_type:  sitd_q ? 2'd1 : per_q ? 2'd3 : qh_q[WordEp][27] ? 2'd0 : 2'd2};
      // Which part of the packet this is, from TP (USB 2.0 section 8.4.2.2)
      if (sitd_q && token.pid != QtdPidIn) begin
        xreq_o.split.s = !qh_q[WordTag][4];
        xreq_o.split.e = (qh_q[WordTag][4] == qh_q[WordTag][3]);
      end
    end
  end

  /////////////////
  // Descriptors //
  /////////////////

  logic [3:0] write_first, write_last;  // words of the queue head that are written
  assign write_first = new_q ? WordCurrent : WordAlt;
  assign write_last  = new_q ? QhWords - 4'd1 : (per_q && split) ? WordTag : WordBuf;

  always_comb begin
    desc_valid_o = 1'b1;
    desc_req_o   = '0;
    desc_wword_o = qh_q[write_first + desc_wword_idx_i];
    unique case (state_q)
      StReadList: desc_req_o.addr = {list_base_i, frindex_q[12:3]};
      StReadLink: begin
        desc_req_o.addr = {link_q[31:5], 3'd0};
        desc_req_o.len  = (link_q[2:1] == TypeFstn) ? FstnBack : FstnNormal;
      end
      StReadItd: begin
        desc_req_o.addr = {link_q[31:5], 3'd0};
        desc_req_o.len  = ItdLast;
      end
      StReadSitd: begin
        desc_req_o.addr = {sitd_addr, 3'd0};
        desc_req_o.len  = SitdBack;
      end
      StReadQh: begin
        desc_req_o.addr = {qh_addr, 3'd0};
        desc_req_o.len  = QhWords - 4'd1;
      end
      StReadQtd: begin
        desc_req_o.addr = {qh_q[WordCurrent][31:5], 3'd0};
        desc_req_o.len  = QtdWords - 4'd1;
      end
      // What a transaction changes is in three words, from the NAK counter to the first pointer,
      // and for periodic splits in two more.
      StWriteQh: begin
        desc_req_o.we   = 1'b1;
        desc_req_o.addr = {qh_addr, 3'd0} + 30'(write_first);
        desc_req_o.len  = write_last - write_first;
      end
      StWriteQtd: begin
        desc_req_o.we   = 1'b1;
        desc_req_o.addr = {qh_q[WordCurrent][31:5], 3'(QtdWordToken)};
        desc_wword_o    = qh_q[WordToken];
      end
      StWriteItd: begin
        desc_req_o.we   = 1'b1;
        desc_req_o.addr = {link_q[31:5], 3'd0} + 30'(itd_xact);
        desc_wword_o    = {token.active, token.buf_err, token.babble, token.xact_err,
                           token.total[11:0], token.ioc, token.c_page, qh_q[WordBuf][11:0]};
      end
      StWriteSitd: begin
        desc_req_o.we   = 1'b1;
        desc_req_o.addr = {sitd_addr, 3'd0} + 30'(SitdState);
        desc_req_o.len  = SitdPage1 - SitdState;
        unique case (desc_wword_idx_i)
          4'd0:    desc_wword_o = {token.ioc, token.c_page[0], 4'd0, token.total[9:0], c_prog,
                                   qh_q[WordToken][7:0]};
          4'd1:    desc_wword_o = qh_q[WordBuf];
          default: desc_wword_o = {qh_q[WordTag][31:12], 7'd0, qh_q[WordTag][4:0]};
        endcase
      end
      default: desc_valid_o = 1'b0;
    endcase
  end

  //////////
  // Walk //
  //////////

  assign active_o          = async_on_q;
  assign periodic_active_o = per_on_q;
  assign addr_o            = qh_q[WordLink][31:5];

  // The lowest slot of those to give back
  always_comb begin
    slot_free_idx_o = '0;
    for (int unsigned i = 8; i > 0; i--) begin
      if (release_q[i-1]) begin
        slot_free_idx_o = 3'(i - 1);
      end
    end
  end
  assign slot_free_o = |release_q;
  assign reclamation_o = reclamation_q;

  // EHCI 1.0 section 4.8.5
  logic due, start, start_event;
  assign due         = periodic_enable_i && (uframe_i || due_q);
  assign start       = (state_q == StOff) && enable_i && !due && !moving_q;
  assign start_event = start ||
                       (state_q == StSleep && (sleep_q == '0 || tt_result_i)) ||
                       (async_on_q && uframe_i);

  // An iTD has the transaction for this microframe here, and it uses this page and the next one.
  // There is no page 7, nor one after page 6.
  logic [3:0] itd_xact, itd_page;
  assign itd_xact = ItdXact + 4'(uframe);
  assign itd_page = (token.c_page == 3'd7) ? ItdLast : ItdPage + 4'(token.c_page);

  // An siTD has a complete-split for each microframe in its C-mask, in their order.
  logic [31:5] sitd_addr;
  logic        sitd_is_in, sitd_start, sitd_in_order, sitd_other;
  assign sitd_addr     = (back_q == BackThere) ? before_q : link_q[31:5];
  assign sitd_is_in    = (token.pid == QtdPidIn);
  assign sitd_start    = s_mask[uframe];
  assign sitd_in_order = (c_mask & uframe_before & ~c_prog) == '0;
  // Of the siTD before: one of the last microframe of its frame, or of the one after that, is
  // missing. That ends it even if it has none in this microframe, as nothing would later.
  logic sitd_missed;
  assign sitd_missed   = (c_mask & ~c_prog & {1'b1, 6'd0, (uframe != 3'd0)}) != '0;
  // This microframe belongs to the packet of the one before (section 4.12.3.3.2.1).
  assign sitd_other    = sitd_is_in && token.split && !qh_q[WordAlt][0] &&
                         (uframe == 3'd0 || (uframe == 3'd1 && !s_mask[0]));

  // What to do with a periodic queue head in this microframe. It moves on to the next qTD only if
  // it is to have a transaction (EHCI 1.0 sections 4.12.2.4 and 4.12.2.5).
  logic runs, lost, in_order, skip;
  logic [7:0] uframe_before;
  assign uframe_before = {uframe_bit[0], uframe_bit[7:1]};
  assign in_order      = (frame_tag == frame) && (c_prog & uframe_bit) == '0 &&
                         (c_mask & uframe_before & ~c_prog) == '0;
  // In the list of the frame before only complete-splits run. What is wrong in a microframe that
  // is for a start-split too is seen on the normal way.
  assign skip = recovery_q && !(token.active && complete && !s_mask[uframe]);
  always_comb begin
    runs = 1'b1;
    lost = 1'b0;
    if (per_q) begin
      runs = s_mask[uframe];
      if (token.active && complete) begin
        runs = c_mask[uframe] && in_order;
        lost = s_mask[uframe] || (c_mask[uframe] && !in_order);
      end
    end
  end

  // It has no buffer, or no result.
  logic no_answer, pause;
  assign no_answer = split && (rsp_q.flags == '0) && (rsp_q.pid == (complete ? PidNyet : PidNak));
  assign pause     = root_tt_i && blocked_q && !result_q && !tt_result_i;

  // What comes after an asynchronous queue head, or after the periodic list. The asynchronous
  // schedule starts and ends in StOff.

  state_e state_next;
  assign state_next = due ? StReadList : (async_on_q && enable_i) ? StReadQh : StOff;

  always_comb begin
    state_d         = state_q;
    per_d           = per_q;
    per_on_d        = periodic_enable_i || (per_on_q && (per_q || moving_q));
    async_on_d      = async_on_q;
    frindex_d       = frindex_q;
    link_d          = link_q;
    recovery_d      = recovery_q;
    saved_d         = saved_q;
    qh_d            = qh_q;
    itd_d           = itd_q;
    sitd_d          = sitd_q;
    back_d          = back_q;
    before_d        = before_q;
    tries_d         = tries_q;
    new_d           = new_q;
    reloaded_d      = reloaded_q;
    retired_d       = retired_q;
    again_d         = again_q;
    usbint_d        = usbint_q;
    usberrint_d     = usberrint_q;
    slot_used_d     = slot_used_q;
    slot_d          = slot_q;
    release_d       = release_q & ~(8'(slot_free_o) << slot_free_idx_o);
    moving_d        = moving_q && !move_done_i;
    move_d          = move_q;
    failed_d        = failed_q || (move_done_i && move_err_i);
    ahead_valid_d   = ahead_valid_q;
    ahead_slot_d    = ahead_slot_q;
    ahead_drop      = 1'b0;
    ahead_place_d   = ahead_place_q;
    rsp_d           = rsp_q;
    addr_we_o       = 1'b0;
    reclamation_d   = reclamation_q || start_event;
    nak_state_d     = nak_state_q;
    doorbell_d      = doorbell_q;
    sleep_d         = sleep_q;
    seen_d          = seen_q;
    blocked_d       = blocked_q;
    result_d        = result_q || tt_result_i;
    async_advance_o = 1'b0;
    nak_cnt         = qh_q[WordAlt][4:1];
    if (start_event && (nak_state_q == NakWaitStart || start)) begin
      nak_state_d = NakWaitHead;
    end
    usbint_o     = 1'b0;
    usberrint_o  = 1'b0;
    slot_take_o  = 1'b0;
    xreq_valid_o = 1'b0;
    xrsp_ready_o = 1'b0;

    if (move_done_i && move_q.to_mem) begin
      release_d[move_q.slot] = 1'b1;
    end

    unique case (state_q)
      StOff: begin
        doorbell_d = 1'b0;
        if (due) begin
          state_d = StReadList;
        end else if (!moving_q) begin
          // The schedule ends only when no payload is on its way.
          async_on_d      = enable_i;
          async_advance_o = doorbell_i;
          failed_d        = 1'b0;
          seen_d          = 1'b0;
          blocked_d       = 1'b0;
          ahead_drop      = ahead_valid_q;
          if (enable_i) begin
            state_d = StReadQh;
          end
        end
      end

      // With the head of the list next
      StSleep: begin
        sleep_d    = sleep_q - SleepWidth'(1);
        doorbell_d = doorbell_i;
        if (!enable_i || start_event) begin
          state_d = state_next;
        end
      end

      StReadList: begin
        recovery_d = 1'b0;
        // The periodic schedule may take all the time. The asynchronous one can end here too.
        if (!enable_i && !moving_q) begin
          async_on_d      = 1'b0;
          async_advance_o = doorbell_i;
          seen_d          = 1'b0;
          blocked_d       = 1'b0;
          ahead_drop      = ahead_valid_q;
        end
        if (desc_rword_we_i) begin
          link_d = desc_rword_i;
        end
        if (desc_done_i) begin
          state_d = desc_err_i ? StError : StLink;
        end
      end

      StReadLink: begin
        if (desc_rword_we_i) begin
          qh_d[desc_rword_idx_i] = desc_rword_i;
        end
        if (desc_done_i) begin
          state_d = desc_err_i ? StError : StFollow;
        end
      end

      StFollow: begin
        link_d  = qh_q[FstnNormal];
        state_d = StLink;
        if (link_q[2:1] == TypeFstn && uframe <= 3'd1) begin
          if (qh_q[FstnBack][0]) begin
            recovery_d = 1'b0;
            link_d     = recovery_q ? saved_q : qh_q[FstnNormal];
          end else if (!recovery_q) begin
            recovery_d = 1'b1;
            saved_d    = qh_q[FstnNormal];
            link_d     = qh_q[FstnBack];
          end
        end
      end

      // With a list that never ends, the next microframe ends the walk.
      StLink: begin
        if (link_q[0] || due_q || !periodic_enable_i) begin
          per_d      = 1'b0;
          doorbell_d = doorbell_i;
          state_d    = state_next;
        end else begin
          // In the list of the frame before nothing but queue heads counts.
          unique case (link_q[2:1])
            TypeQh:   state_d = StReadQh;
            TypeItd:  state_d = recovery_q ? StReadLink : StReadItd;
            TypeSitd: state_d = recovery_q ? StReadLink : StReadSitd;
            default:  state_d = StReadLink;
          endcase
          back_d      = BackNone;
          again_d     = 1'b0;
          usbint_d    = 1'b0;
          usberrint_d = 1'b0;
        end
      end

      StReadItd: begin
        itd_d  = 1'b1;
        sitd_d = 1'b0;
        if (desc_rword_we_i) begin
          if (desc_rword_idx_i == '0) begin
            qh_d[WordLink] = desc_rword_i;
          end
          if (desc_rword_idx_i == itd_xact) begin
            qh_d[WordToken]     = {1'b0, 3'd0, desc_rword_i[27:16], desc_rword_i[15:12], 4'd0,
                                   desc_rword_i[31], 1'b0, desc_rword_i[30:28], 3'd0};
            qh_d[WordBuf][11:0] = desc_rword_i[11:0];
          end
          if (desc_rword_idx_i >= ItdPage) begin
            unique case (desc_rword_idx_i)
              ItdPage: qh_d[WordEp] = {18'd0, SpeedHigh, desc_rword_i[11:8], 1'b0,
                                       desc_rword_i[6:0]};
              ItdPage + 4'd1: begin
                qh_d[WordEp][26:16]  = desc_rword_i[10:0];
                qh_d[WordToken][9:8] = desc_rword_i[11] ? QtdPidIn : QtdPidOut;
              end
              ItdPage + 4'd2: qh_d[WordHub] = {desc_rword_i[1:0], 30'd0};
              default: ;
            endcase
            if (desc_rword_idx_i == itd_page) begin
              qh_d[WordBuf][31:12] = desc_rword_i[31:12];
            end
            if (desc_rword_idx_i == itd_page || desc_rword_idx_i == itd_page + 4'd1) begin
              qh_d[WordBuf + 4'd1][31:12] = desc_rword_i[31:12];
            end
          end
        end
        if (desc_done_i) begin
          state_d = desc_err_i ? StError : token.active ? StStart : StNext;
        end
      end

      StReadSitd: begin
        itd_d   = 1'b0;
        sitd_d  = 1'b1;
        tries_d = '0;
        if (desc_rword_we_i) begin
          unique case (desc_rword_idx_i)
            4'd0: begin
              // The way on is always from the one in the list.
              if (back_q != BackThere) begin
                qh_d[WordLink] = desc_rword_i;
              end
            end
            SitdEp: begin
              qh_d[WordEp]         = {5'd0, desc_rword_i[31] ? IsoCompleteMax : IsoStartMax, 2'd0,
                                      SpeedFull, desc_rword_i[11:8], 1'b0, desc_rword_i[6:0]};
              qh_d[WordHub][31:16] = {2'd1, desc_rword_i[30:24], desc_rword_i[22:16]};
              qh_d[WordToken][9:8] = desc_rword_i[31] ? QtdPidIn : QtdPidOut;
            end
            SitdMasks: qh_d[WordHub][15:0] = desc_rword_i[15:0];
            SitdState: begin
              qh_d[WordToken]     = {6'd0, desc_rword_i[25:16], desc_rword_i[31], 2'd0,
                                     desc_rword_i[30], 2'd0, qh_q[WordToken][9:8],
                                     desc_rword_i[7:0]};
              qh_d[WordProg][7:0] = desc_rword_i[15:8];
            end
            SitdPage0: qh_d[WordBuf] = desc_rword_i;
            SitdPage1: begin
              qh_d[WordProg][31:12] = desc_rword_i[31:12];
              qh_d[WordTag]         = {desc_rword_i[31:12], 7'd0, desc_rword_i[4:0]};
            end
            default: qh_d[WordAlt] = desc_rword_i;
          endcase
        end
        if (desc_done_i) begin
          state_d = desc_err_i ? StError : StCheckSitd;
        end
      end

      StCheckSitd: begin
        state_d = StNext;
        if (!token.active) begin
          if (back_q == BackThere) begin
            back_d  = BackDone;
            state_d = StReadSitd;
          end
        end else if (back_q == BackDone) begin
          // Its own packet begins here.
          qh_d[WordToken][1] = 1'b0;  // SplitXState
          state_d            = StWriteSitd;
        end else if (back_q == BackNone && sitd_other) begin
          back_d   = BackThere;
          before_d = qh_q[WordAlt][31:5];
          state_d  = StReadSitd;
        end else if ((back_q == BackThere && (!complete || sitd_missed)) ||
                     (complete && c_mask[uframe] && !sitd_in_order)) begin
          // Complete-splits were left out, or the start-split.
          qh_d[WordToken][7] = 1'b0;
          qh_d[WordToken][2] = 1'b1;
          usbint_d           = token.ioc;
          usberrint_d        = 1'b1;
          state_d            = StWriteSitd;
        end else if (complete ? c_mask[uframe] : sitd_start) begin
          state_d = StStart;
        end
      end

      StReadQh: begin
        itd_d       = 1'b0;
        sitd_d      = 1'b0;
        new_d       = 1'b0;
        retired_d   = 1'b0;
        again_d     = 1'b0;
        usbint_d    = 1'b0;
        usberrint_d = 1'b0;
        if (desc_rword_we_i) begin
          qh_d[desc_rword_idx_i] = desc_rword_i;
        end
        if (desc_done_i) begin
          state_d = desc_err_i ? StError : StCheckQh;
        end
      end

      // For the answer to a doorbell, first wait for what is still going to memory. If a microframe
      // has begun, an asynchronous queue head comes again after the periodic work.
      StCheckQh: begin
        if (due && !per_q) begin
          again_d = 1'b1;
          state_d = StNext;
        end else if (!(head && doorbell_q && moving_q)) begin
          seen_d = per_q ? seen_q : head;
          if (first) begin
            blocked_d = 1'b1;
            result_d  = 1'b0;
            if (!pause) begin
              reclamation_d = start_event;
            end
            unique case (nak_state_q)
              NakWaitHead: nak_state_d = NakReload;
              NakReload:   nak_state_d = NakWaitStart;
              default: ;
            endcase
          end
          // The head stays in the list, so what follows it does too.
          if (head) begin
            async_advance_o = doorbell_q;
            ahead_drop      = doorbell_q && ahead_valid_q;
          end
          if (nak_state_d == NakReload && nak_reload != '0) begin
            nak_cnt = nak_reload;
          end
          qh_d[WordAlt][4:1] = nak_cnt;
          reloaded_d         = (nak_cnt != qh_q[WordAlt][4:1]);

          if (first && ((!reclamation_q && !start_event) || pause)) begin
            seen_d      = 1'b0;
            blocked_d   = 1'b0;
            nak_state_d = NakWaitStart;
            sleep_d     = SleepWidth'(SleepCycles);
            doorbell_d  = 1'b0;
            state_d     = StSleep;
          end else if (eps == 2'd3 || token.halted || (per_q && skip)) begin
            state_d = StNext;
          end else if (inactivate && !(token.active && complete)) begin
            qh_d[WordToken][7] = 1'b0;
            state_d            = token.active ? StWriteQh : StNext;
          end else if (lost) begin
            state_d = StLost;
          end else if (!runs) begin
            state_d = StNext;
          end else if (token.active) begin
            state_d = (nak_reload != '0 && nak_cnt == '0) ? StNext : StStart;
          end else if (next_end) begin
            state_d = StNext;
          end else begin
            qh_d[WordCurrent] = {next_qtd, 5'd0};
            state_d           = StReadQtd;
          end
        end
      end

      // The qTD becomes the overlay. Only with DTC does its toggle count, and the PING state is the
      // endpoint's, at high speed.
      StReadQtd: begin
        if (desc_rword_we_i) begin
          qh_d[WordNext + desc_rword_idx_i] = desc_rword_i;
          if (desc_rword_idx_i == QtdWordToken) begin
            if (!split) begin
              qh_d[WordToken][0] = token.ping;
            end
            if (!dtc) begin
              qh_d[WordToken][31] = token.data1;
            end
          end
          if (WordNext + desc_rword_idx_i == WordAlt) begin
            qh_d[WordAlt][4:1] = nak_reload;
          end
          // Here the overlay has fields for splits, which start at 0.
          if (WordNext + desc_rword_idx_i > WordBuf) begin
            qh_d[WordNext + desc_rword_idx_i][11:0] = '0;
          end
        end
        if (desc_done_i) begin
          new_d   = 1'b1;
          state_d = desc_err_i ? StError : token.active ? StStart : StNext;
        end
      end

      // There are two slots or more, and only a packet fetched ahead keeps one for long. An
      // asynchronous queue head comes again after periodic work.
      StStart: begin
        if (!enable || (due_q && !per_q)) begin
          again_d = enable;
          state_d = StNext;
        end else if (ahead_hit) begin
          ahead_valid_d = 1'b0;
          slot_used_d   = 1'b1;
          slot_d        = ahead_slot_q;
          state_d       = StFilled;
        end else if (slot_valid_i) begin
          slot_take_o = 1'b1;
          slot_used_d = 1'b1;
          slot_d      = slot_i;
          state_d     = (token.pid == QtdPidIn || ping || complete) ? StSend : StFill;
        end
      end

      StFill: begin
        if (!moving_q) begin
          moving_d = 1'b1;
          move_d   = '{to_mem:    1'b0,
                       slot:      slot_q,
                       page:      page_ptr(qh_q, 4'(page)),
                       next_page: page_ptr(qh_q, 4'(page) + 4'd1),
                       offset:    qh_q[WordBuf][11:0],
                       len:       len};
          state_d  = StFilled;
        end
      end

      // If the fetch has failed the schedule is off by now.
      StFilled: begin
        if (!moving_q) begin
          state_d = enable ? StSend : StNext;
        end
      end

      StSend: begin
        xreq_valid_o = 1'b1;
        if (xreq_ready_i) begin
          state_d = StWait;
        end
      end

      StWait: begin
        if (token.pid == QtdPidOut && !ping && !split && !per_q && ahead_total != '0 &&
            !ahead_valid_q && !moving_q && slot_valid_i && enable_i) begin
          slot_take_o   = 1'b1;
          ahead_valid_d = 1'b1;
          ahead_slot_d  = slot_i;
          ahead_place_d = '{qtd:    qh_q[WordCurrent][31:5],
                            page:   ahead_page[2:0],
                            offset: ahead_offset[11:0]};
          moving_d      = 1'b1;
          move_d        = '{to_mem:    1'b0,
                            slot:      slot_i,
                            page:      page_ptr(qh_q, ahead_page),
                            next_page: page_ptr(qh_q, ahead_page + 4'd1),
                            offset:    ahead_offset[11:0],
                            len:       ahead_len};
        end
        xrsp_ready_o = 1'b1;
        rsp_d        = xrsp_i;
        if (xrsp_valid_i) begin
          // Without the time to send a complete-split again, what it was for is lost.
          // Without the time to send that of an siTD again, the last error counts.
          state_d = (sitd_q && tries_q != '0)   ? StIsoResult :
                    !xrsp_i.flags.not_attempted ? ((itd_q || sitd_q) ? StIsoResult : StResult) :
                    !per_q ? StRetry : again_q ? StLost : StNext;
        end
      end

      StRetry: begin
        if (!enable_i) begin
          state_d = StNext;
        end else if (due) begin
          again_d = 1'b1;
          state_d = StNext;
        end else if (uframe_i) begin
          state_d = StSend;
        end
      end

      // The payload of an IN waits for the mover.
      StResult: begin
        if (!(store && moving_q)) begin
          retired_d   = retired;
          again_d     = again;
          usbint_d    = usbint;
          usberrint_d = usberrint;
          // Now it has run.
          if (!per_q) begin
            reclamation_d = 1'b1;
            blocked_d     = blocked_q && no_answer &&
                            (!root_hub0_i || qh_q[WordHub][22:16] == '0);
          end
          state_d       = (new_q || reloaded_q || again || (per_q && split) || token_new != token ||
                           nak_cnt_next != qh_q[WordAlt][4:1]) ?
                          StWriteQh : StNext;
          qh_d[WordAlt][4:1]  = nak_cnt_next;
          qh_d[WordToken]     = token_new;
          qh_d[WordBuf][11:0] = offset_next;
          if (per_q && split) begin
            // The complete-splits may go on in the next frame. The first is two microframes after
            // the start-split or later.
            qh_d[WordProg][7:0] = complete ? c_prog_next : '0;
            qh_d[WordTag][11:0] = {part ? s_bytes + rsp_q.len[6:0] : s_bytes,
                                   frame + 5'(uframe == 3'd7 || (!complete && uframe == 3'd6))};
          end
          if (store) begin
            moving_d    = 1'b1;
            move_d      = in_move;
            slot_used_d = 1'b0;
            state_d     = StWriteQh;
          end
          // Also the data of the packet before must be there first.
          if (retired) begin
            state_d = StStore;
          end
        end
      end

      StIsoResult: begin
        if (iso_again) begin
          tries_d = tries_q + 2'd1;
          state_d = StSend;
        end else if (!(iso_store && moving_q)) begin
          usbint_d        = usbint_q || iso_usbint;
          usberrint_d     = usberrint_q || iso_usberrint;
          qh_d[WordToken] = iso_token;
          if (sitd_q) begin
            qh_d[WordBuf][11:0] = iso_offset;
            qh_d[WordTag][4:0]  = iso_position;
            if (complete) begin
              qh_d[WordProg][7:0] = c_prog_next;
            end
          end
          state_d = StStore;
          if (iso_store) begin
            moving_d    = 1'b1;
            move_d      = in_move;
            slot_used_d = 1'b0;
          end
        end
      end

      // The queue halts, or it goes back to the start-split.
      StLost: begin
        again_d               = 1'b0;
        qh_d[WordToken][1]    = 1'b0;  // SplitXState
        qh_d[WordToken][2]    = token.missed || !again_q;
        state_d               = StWriteQh;
        if (token.pid == QtdPidIn) begin
          qh_d[WordToken][7:6] = 2'b01;  // halted
          retired_d            = 1'b1;
          usbint_d             = token.ioc;
          usberrint_d          = 1'b1;
          state_d              = StStore;
        end
      end

      StStore: begin
        if (!moving_q) begin
          // Software may use the qTD again, for something else.
          ahead_drop = ahead_valid_q && !itd_q && !sitd_q &&
                       ahead_place_q.qtd == qh_q[WordCurrent][31:5];
          state_d    = failed_q ? StError :
                       itd_q    ? StWriteItd :
                       sitd_q   ? StWriteSitd : StWriteQh;
        end
      end

      StWriteQh: begin
        if (desc_done_i) begin
          state_d = desc_err_i ? StError : retired_q ? StWriteQtd :
                    !(again_q && enable) ? StNext :
                    !due ? StSend : per_q ? StLost : StNext;
        end
      end

      StWriteQtd, StWriteItd: begin
        if (desc_done_i) begin
          state_d = desc_err_i ? StError : StNext;
        end
      end

      // If the siTD before has ended, the one in the list goes on, and its packet can begin in this
      // microframe too.
      StWriteSitd: begin
        if (desc_done_i) begin
          state_d = StNext;
          if (desc_err_i) begin
            state_d = StError;
          end else if (back_q == BackThere && !token.active) begin
            back_d            = BackDone;
            release_d[slot_q] = release_d[slot_q] || slot_used_q;
            slot_used_d       = 1'b0;
            state_d           = StReadSitd;
          end else if (back_q == BackDone && uframe == 3'd0 && sitd_start && token.active) begin
            // It must not come here again after its start-split.
            back_d  = BackNone;
            state_d = StStart;
          end
        end
      end

      // A complete-split that is still to be sent again is the first when the schedule goes on.
      StNext: begin
        release_d[slot_q] = release_d[slot_q] || slot_used_q;
        slot_used_d       = 1'b0;
        addr_we_o         = !again_q && !per_q;
        usbint_o          = usbint_q;
        usberrint_o       = usberrint_q;
        doorbell_d        = doorbell_i;
        link_d            = qh_q[WordLink];
        seen_d            = seen_q && (again_q || per_q);
        state_d           = per_q ? StLink : state_next;
      end

      // Until USBCMD.RS has gone
      StError: begin
        release_d[slot_q] = release_d[slot_q] || slot_used_q;
        slot_used_d       = 1'b0;
        if (!enable_i && !periodic_enable_i && !moving_q) begin
          per_d   = 1'b0;
          state_d = StOff;
        end
      end

      default: state_d = StError;
    endcase

    // Another microframe may begin before this one's first pointer is there.
    due_d = due;
    if (state_d == StReadList && state_q != StReadList) begin
      due_d     = 1'b0;
      per_d     = 1'b1;
      frindex_d = frindex_i;
    end

    if (ahead_drop) begin
      ahead_valid_d           = 1'b0;
      release_d[ahead_slot_q] = 1'b1;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q       <= StOff;
      due_q         <= 1'b0;
      per_q         <= 1'b0;
      per_on_q      <= 1'b0;
      async_on_q    <= 1'b0;
      frindex_q     <= '0;
      link_q        <= '0;
      recovery_q    <= 1'b0;
      saved_q       <= '0;
      qh_q          <= '0;
      itd_q         <= 1'b0;
      sitd_q        <= 1'b0;
      back_q        <= BackNone;
      before_q      <= '0;
      tries_q       <= '0;
      new_q         <= 1'b0;
      reloaded_q    <= 1'b0;
      retired_q     <= 1'b0;
      again_q       <= 1'b0;
      usbint_q      <= 1'b0;
      usberrint_q   <= 1'b0;
      slot_used_q   <= 1'b0;
      slot_q        <= '0;
      release_q     <= '0;
      moving_q      <= 1'b0;
      move_q        <= '0;
      failed_q      <= 1'b0;
      ahead_valid_q <= 1'b0;
      ahead_slot_q  <= '0;
      ahead_place_q <= '0;
      reclamation_q <= 1'b0;
      nak_state_q   <= NakWaitHead;
      doorbell_q    <= 1'b0;
      sleep_q       <= '0;
      seen_q        <= 1'b0;
      blocked_q     <= 1'b0;
      result_q      <= 1'b0;
      rsp_q         <= '0;
    end else begin
      state_q       <= state_d;
      due_q         <= due_d;
      per_q         <= per_d;
      per_on_q      <= per_on_d;
      async_on_q    <= async_on_d;
      frindex_q     <= frindex_d;
      link_q        <= link_d;
      recovery_q    <= recovery_d;
      saved_q       <= saved_d;
      qh_q          <= qh_d;
      itd_q         <= itd_d;
      sitd_q        <= sitd_d;
      back_q        <= back_d;
      before_q      <= before_d;
      tries_q       <= tries_d;
      new_q         <= new_d;
      reloaded_q    <= reloaded_d;
      retired_q     <= retired_d;
      again_q       <= again_d;
      usbint_q      <= usbint_d;
      usberrint_q   <= usberrint_d;
      slot_used_q   <= slot_used_d;
      slot_q        <= slot_d;
      release_q     <= release_d;
      moving_q      <= moving_d;
      move_q        <= move_d;
      failed_q      <= failed_d;
      ahead_valid_q <= ahead_valid_d;
      ahead_slot_q  <= ahead_slot_d;
      ahead_place_q <= ahead_place_d;
      reclamation_q <= reclamation_d;
      nak_state_q   <= nak_state_d;
      doorbell_q    <= doorbell_d;
      sleep_q       <= sleep_d;
      seen_q        <= seen_d;
      blocked_q     <= blocked_d;
      result_q      <= result_d;
      rsp_q         <= rsp_d;
    end
  end

endmodule
