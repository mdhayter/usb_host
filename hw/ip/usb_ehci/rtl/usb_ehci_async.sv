// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Walks the asynchronous schedule (EHCI 1.0 sections 4.8 to 4.11). For each queue head it reads
// the head, loads the next qTD if the last one is complete, runs one transaction, and writes back
// what has changed, before it follows the pointer to the next head. So it has only one queue head
// at a time, and changes nothing in memory for a transaction that was not run.
//
// After a pass over the whole list without a transaction it sleeps, for SleepCycles or until the
// next microframe.
//
// Queue heads of full- and low-speed endpoints are passed over.

`include "prim_assert.sv"

module usb_ehci_async
  import usb_ehci_pkg::*;
#(
  parameter int unsigned SleepCycles = 500
) (
  input  logic               clk_i,
  input  logic               rst_ni,

  input  logic               enable_i,        // the schedule should run
  output logic               active_o,        // it does, or hasn't stopped yet
  output logic               reclamation_o,   // USBSTS.RECLAMATION
  // USBCMD.IAAD, and the answer: nothing is held of a queue head that has left the list before it
  input  logic               doorbell_i,
  output logic               async_advance_o,  // pulse
  input  logic               uframe_i,        // a microframe begins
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
  output logic [2:0]         slot_o,          // the one in use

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
  localparam logic [3:0] WordCurrent = 4'd3;
  localparam logic [3:0] WordNext    = 4'd4;
  localparam logic [3:0] WordAlt     = 4'd5;
  localparam logic [3:0] WordToken   = 4'd6;
  localparam logic [3:0] WordBuf     = 4'd7;
  localparam logic [3:0] QhWords     = 4'd12;
  // Of a qTD
  localparam logic [3:0] QtdWordToken = 4'd2;
  localparam logic [3:0] QtdWords     = 4'd8;

  `ASSERT_INIT(SleepCyclesMin_A, SleepCycles >= 1)

  localparam int unsigned SleepWidth = $clog2(SleepCycles + 1);

  // When the NAK counters are loaded again (EHCI 1.0 section 4.9.1)
  typedef enum logic [1:0] {
    NakWaitHead,   // from the next queue head with H on
    NakReload,     // in each queue head, for one pass
    NakWaitStart   // not before the next start event
  } nak_state_e;

  typedef enum logic [3:0] {
    StOff,
    StSleep,
    StReadQh,
    StCheckQh,   // is there something to do for it?
    StReadQtd,
    StStart,     // get a slot of the packet buffer
    StFill,      // OUT: payload to the slot
    StSend,
    StWait,
    StRetry,     // it didn't fit before the SOF
    StResult,
    StStore,     // IN: payload to memory
    StWriteQh,
    StWriteQtd,
    StNext,
    StError      // a DMA access failed, which stops the controller
  } state_e;

  state_e            state_q, state_d;
  logic [11:0][31:0] qh_q, qh_d;
  logic              new_q, new_d;          // the overlay has a qTD that the one in memory hasn't
  logic              reloaded_q, reloaded_d;  // it has another NAK counter than the one in memory
  logic              retired_q, retired_d;
  logic              usbint_q, usbint_d;
  logic              usberrint_q, usberrint_d;
  logic              slot_used_q, slot_used_d;
  logic [2:0]        slot_q, slot_d;
  logic              reclamation_q, reclamation_d;
  nak_state_e        nak_state_q, nak_state_d;
  logic              doorbell_q, doorbell_d;  // it was there before this queue head was read
  logic [SleepWidth-1:0] sleep_q, sleep_d;    // cycles left
  xact_rsp_t         rsp_q, rsp_d;

  // The queue head's fields
  qtd_token_t  token;
  logic [10:0] max_packet;
  logic        head;                // H: the head of the list
  logic [3:0]  nak_reload;          // RL
  logic [3:0]  nak_cnt;             // loaded again if this is the time for it
  logic        dtc;                 // the toggle comes from the qTD, not from the queue head
  logic [1:0]  eps;                 // endpoint speed, as usb_speed_e
  logic        use_alt;
  logic [31:5] next_qtd;
  logic        next_end;            // T: there is no next qTD
  assign token      = qh_q[WordToken];
  assign max_packet = (qh_q[WordEp][26:16] > MaxPacketLimit) ? MaxPacketLimit : qh_q[WordEp][26:16];
  assign head       = qh_q[WordEp][15];
  assign nak_reload = qh_q[WordEp][31:28];
  assign dtc        = qh_q[WordEp][14];
  assign eps        = qh_q[WordEp][13:12];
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
  logic        ping, moved, retired, usbint, usberrint;

  usb_ehci_qtd u_qtd (
    .token_i     (token),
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
    .retired_o   (retired),
    .usbint_o    (usbint),
    .usberrint_o (usberrint)
  );

  // There are five pages. More would be an error of software's; then the last one is used.
  function automatic logic [31:12] page_ptr(logic [11:0][31:0] qh, logic [3:0] index);
    return qh[WordBuf + ((index > 4'd4) ? 4'd4 : index)][31:12];
  endfunction

  assign move_valid_o     = (state_q == StFill) || (state_q == StStore);
  assign move_to_mem_o    = (state_q == StStore);
  assign move_page_o      = page_ptr(qh_q, 4'(token.c_page));
  assign move_next_page_o = page_ptr(qh_q, 4'(token.c_page) + 4'd1);
  assign move_offset_o    = qh_q[WordBuf][11:0];
  assign move_len_o       = move_to_mem_o ? rsp_q.len : len;

  always_comb begin
    xreq_o       = '0;
    xreq_o.addr  = qh_q[WordEp][6:0];
    xreq_o.endp  = qh_q[WordEp][11:8];
    xreq_o.data1 = token.data1;
    xreq_o.slot  = slot_q;
    xreq_o.len   = len;
    unique case (token.pid)
      QtdPidOut:   xreq_o.kind = ping ? XactPing : XactOut;
      QtdPidSetup: xreq_o.kind = XactSetup;
      default: begin
        xreq_o.kind = XactIn;
        xreq_o.len  = max_packet;
      end
    endcase
  end

  /////////////////
  // Descriptors //
  /////////////////

  logic [3:0] write_first;  // the first word of the queue head that is written
  assign write_first = new_q ? WordCurrent : WordAlt;

  always_comb begin
    desc_valid_o = 1'b1;
    desc_req_o   = '0;
    desc_wword_o = qh_q[write_first + desc_wword_idx_i];
    unique case (state_q)
      StReadQh: begin
        desc_req_o.addr = {addr_i, 3'd0};
        desc_req_o.len  = QhWords - 4'd1;
      end
      StReadQtd: begin
        desc_req_o.addr = {qh_q[WordCurrent][31:5], 3'd0};
        desc_req_o.len  = QtdWords - 4'd1;
      end
      // What a transaction changes is in three words, from the NAK counter to the first pointer.
      StWriteQh: begin
        desc_req_o.we   = 1'b1;
        desc_req_o.addr = {addr_i, 3'd0} + 30'(write_first);
        desc_req_o.len  = new_q ? QhWords - 4'd1 - WordCurrent : WordBuf - WordAlt;
      end
      StWriteQtd: begin
        desc_req_o.we   = 1'b1;
        desc_req_o.addr = {qh_q[WordCurrent][31:5], 3'(QtdWordToken)};
        desc_wword_o    = qh_q[WordToken];
      end
      default: desc_valid_o = 1'b0;
    endcase
  end

  //////////
  // Walk //
  //////////

  assign active_o  = (state_q != StOff);
  assign addr_o    = qh_q[WordLink][31:5];
  assign slot_o    = slot_q;
  assign reclamation_o = reclamation_q;

  // EHCI 1.0 section 4.8.5
  logic start_event;
  assign start_event = (state_q == StOff && enable_i) ||
                       (state_q == StSleep && sleep_q == '0) || (state_q != StOff && uframe_i);

  always_comb begin
    state_d         = state_q;
    qh_d            = qh_q;
    new_d           = new_q;
    reloaded_d      = reloaded_q;
    retired_d       = retired_q;
    usbint_d        = usbint_q;
    usberrint_d     = usberrint_q;
    slot_used_d     = slot_used_q;
    slot_d          = slot_q;
    rsp_d           = rsp_q;
    addr_we_o       = 1'b0;
    reclamation_d   = reclamation_q || start_event;
    nak_state_d     = nak_state_q;
    doorbell_d      = doorbell_q;
    sleep_d         = sleep_q;
    async_advance_o = 1'b0;
    nak_cnt         = qh_q[WordAlt][4:1];
    // The sleep starts with NakWaitStart too.
    if (start_event && (nak_state_q == NakWaitStart || state_q == StOff)) begin
      nak_state_d = NakWaitHead;
    end
    usbint_o     = 1'b0;
    usberrint_o  = 1'b0;
    slot_take_o  = 1'b0;
    slot_free_o  = 1'b0;
    xreq_valid_o = 1'b0;
    xrsp_ready_o = 1'b0;

    unique case (state_q)
      StOff: begin
        async_advance_o = doorbell_i;
        doorbell_d      = 1'b0;
        if (enable_i) begin
          state_d = StReadQh;
        end
      end

      // With the head of the list next
      StSleep: begin
        sleep_d    = sleep_q - SleepWidth'(1);
        doorbell_d = doorbell_i;
        if (!enable_i) begin
          state_d = StOff;
        end else if (start_event) begin
          state_d = StReadQh;
        end
      end

      StReadQh: begin
        new_d       = 1'b0;
        retired_d   = 1'b0;
        usbint_d    = 1'b0;
        usberrint_d = 1'b0;
        if (desc_rword_we_i) begin
          qh_d[desc_rword_idx_i] = desc_rword_i;
        end
        if (desc_done_i) begin
          state_d = desc_err_i ? StError : StCheckQh;
        end
      end

      StCheckQh: begin
        if (head) begin
          reclamation_d = start_event;
          // The head stays in the list, so what follows it does too.
          async_advance_o = doorbell_q;
          unique case (nak_state_q)
            NakWaitHead: nak_state_d = NakReload;
            NakReload:   nak_state_d = NakWaitStart;
            default: ;
          endcase
        end
        if (nak_state_d == NakReload && nak_reload != '0) begin
          nak_cnt = nak_reload;
        end
        qh_d[WordAlt][4:1] = nak_cnt;
        reloaded_d         = (nak_cnt != qh_q[WordAlt][4:1]);

        if (head && !reclamation_q && !start_event) begin
          sleep_d    = SleepWidth'(SleepCycles);
          doorbell_d = 1'b0;
          state_d    = StSleep;
        end else if (eps != SpeedHigh || token.halted) begin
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

      // The qTD becomes the overlay. Only with DTC does its toggle count, and the PING state is the
      // endpoint's.
      StReadQtd: begin
        if (desc_rword_we_i) begin
          qh_d[WordNext + desc_rword_idx_i] = desc_rword_i;
          if (desc_rword_idx_i == QtdWordToken) begin
            qh_d[WordToken][0] = token.ping;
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

      StStart: begin
        if (slot_valid_i) begin
          slot_take_o = 1'b1;
          slot_used_d = 1'b1;
          slot_d      = slot_i;
          state_d     = (token.pid == QtdPidIn || ping) ? StSend : StFill;
        end
      end

      StFill: begin
        if (move_done_i) begin
          state_d = move_err_i ? StError : StSend;
        end
      end

      StSend: begin
        xreq_valid_o = 1'b1;
        if (xreq_ready_i) begin
          state_d = StWait;
        end
      end

      StWait: begin
        xrsp_ready_o = 1'b1;
        rsp_d        = xrsp_i;
        if (xrsp_valid_i) begin
          state_d = xrsp_i.flags.not_attempted ? StRetry : StResult;
        end
      end

      StRetry: begin
        if (!enable_i) begin
          state_d = StNext;
        end else if (uframe_i) begin
          state_d = StSend;
        end
      end

      StResult: begin
        retired_d   = retired;
        usbint_d    = usbint;
        usberrint_d = usberrint;
        // Now it has run.
        reclamation_d = 1'b1;
        state_d       = (new_q || reloaded_q || token_next != token ||
                         nak_cnt_next != qh_q[WordAlt][4:1]) ?
                        StWriteQh : StNext;
        // The payload is stored with the offset from before.
        qh_d[WordAlt][4:1] = nak_cnt_next;
        if (moved && token.pid == QtdPidIn && rsp_q.len != '0) begin
          state_d = StStore;
        end else begin
          qh_d[WordToken]     = token_next;
          qh_d[WordBuf][11:0] = offset_next;
        end
      end

      StStore: begin
        if (move_done_i) begin
          qh_d[WordToken]     = token_next;
          qh_d[WordBuf][11:0] = offset_next;
          state_d             = move_err_i ? StError : StWriteQh;
        end
      end

      StWriteQh: begin
        if (desc_done_i) begin
          state_d = desc_err_i ? StError : retired_q ? StWriteQtd : StNext;
        end
      end

      StWriteQtd: begin
        if (desc_done_i) begin
          state_d = desc_err_i ? StError : StNext;
        end
      end

      StNext: begin
        slot_free_o = slot_used_q;
        slot_used_d = 1'b0;
        addr_we_o   = 1'b1;
        usbint_o    = usbint_q;
        usberrint_o = usberrint_q;
        doorbell_d  = doorbell_i;
        state_d     = enable_i ? StReadQh : StOff;
      end

      // Until USBCMD.RS has gone
      StError: begin
        slot_free_o = slot_used_q;
        slot_used_d = 1'b0;
        if (!enable_i) begin
          state_d = StOff;
        end
      end

      default: state_d = StError;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q       <= StOff;
      qh_q          <= '0;
      new_q         <= 1'b0;
      reloaded_q    <= 1'b0;
      retired_q     <= 1'b0;
      usbint_q      <= 1'b0;
      usberrint_q   <= 1'b0;
      slot_used_q   <= 1'b0;
      slot_q        <= '0;
      reclamation_q <= 1'b0;
      nak_state_q   <= NakWaitHead;
      doorbell_q    <= 1'b0;
      sleep_q       <= '0;
      rsp_q         <= '0;
    end else begin
      state_q       <= state_d;
      qh_q          <= qh_d;
      new_q         <= new_d;
      reloaded_q    <= reloaded_d;
      retired_q     <= retired_d;
      usbint_q      <= usbint_d;
      usberrint_q   <= usberrint_d;
      slot_used_q   <= slot_used_d;
      slot_q        <= slot_d;
      reclamation_q <= reclamation_d;
      nak_state_q   <= nak_state_d;
      doorbell_q    <= doorbell_d;
      sleep_q       <= sleep_d;
      rsp_q         <= rsp_d;
    end
  end

endmodule
