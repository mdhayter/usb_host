// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// The DMA back-end for TL-UL. TL-UL has no bursts, so each one becomes accesses of 32 bits, with
// up to MaxReqs of them in flight, also from one burst to the next.
//
// The responses must come back in order, which the crossbar gives a host whatever it reaches (a
// socket holds a request to another device until the earlier responses are back).

`include "prim_assert.sv"

module usb_ehci_dma_tlul
  import usb_ehci_pkg::*;
#(
  parameter int unsigned MaxReqs = 4
) (
  input  logic              clk_i,
  input  logic              rst_ni,

  // Bursts. The words of a write follow its request, and the ones after the first must be there
  // without waiting for a response. The words of a read can't be held up.
  input  logic              req_valid_i,
  output logic              req_ready_o,
  input  dma_req_t          req_i,
  input  logic              wvalid_i,
  output logic              wready_o,
  input  logic [31:0]       wdata_i,
  input  logic [3:0]        wstrb_i,
  output logic              rsp_valid_o,
  output dma_rsp_t          rsp_o,

  output logic              idle_o,       // nothing accepted that isn't answered
  output logic              err_o,        // pulse for each access that failed
  output logic [31:0]       err_addr_o,
  output logic              intg_err_o,   // stays high

  output tlul_pkg::tl_h2d_t tl_h_o,
  input  tlul_pkg::tl_d2h_t tl_h_i
);

  `ASSERT_INIT(MaxReqsValid_A, MaxReqs >= 1)

  // The burst whose accesses are being sent
  logic        busy_q, busy_d;
  dma_req_t    burst_q, burst_d;

  // What is in flight
  typedef struct packed {
    logic        we;
    logic        last;
    logic [31:2] addr;
  } pending_t;
  pending_t    sent, answered;
  logic        room, pending;

  logic        req, gnt, valid, err;
  logic        last;
  logic [31:0] rdata;
  logic        write_err_q, write_err_d;

  assign last     = (burst_q.len == '0);
  assign req      = busy_q && room && (!burst_q.we || wvalid_i);
  assign wready_o = req && gnt && burst_q.we;
  assign sent     = '{we: burst_q.we, last: last, addr: burst_q.addr};

  assign req_ready_o = !busy_q || (req && gnt && last);
  assign idle_o      = !busy_q && !pending;

  always_comb begin
    busy_d  = busy_q;
    burst_d = burst_q;
    if (req && gnt) begin
      busy_d       = !last;
      burst_d.addr = burst_q.addr + 30'd1;
      burst_d.len  = burst_q.len - 4'd1;
    end
    if (req_valid_i && req_ready_o) begin
      busy_d  = 1'b1;
      burst_d = req_i;
    end
  end

  prim_fifo_sync #(
    .Width($bits(pending_t)),
    .Pass (1'b1),  // an answer may come in the cycle of its request
    .Depth(MaxReqs)
  ) u_pending (
    .clk_i,
    .rst_ni,
    .clr_i   (1'b0),
    .wvalid_i(req && gnt),
    .wready_o(room),
    .wdata_i (sent),
    .rvalid_o(pending),
    .rready_i(valid),
    .rdata_o (answered),
    .full_o  (),
    .depth_o (),
    .err_o   ()
  );

  tlul_adapter_host #(
    .MAX_REQS              (MaxReqs),
    .EnableDataIntgGen     (1),
    .EnableRspDataIntgCheck(1)
  ) u_adapter (
    .clk_i,
    .rst_ni,
    .req_i       (req),
    .gnt_o       (gnt),
    .addr_i      ({burst_q.addr, 2'b00}),
    .we_i        (burst_q.we),
    .wdata_i     (wdata_i),
    .wdata_intg_i('0),
    .be_i        (wstrb_i),
    .instr_type_i(prim_mubi_pkg::MuBi4False),
    .user_rsvd_i ('0),
    .valid_o     (valid),
    .rdata_o     (rdata),
    .rdata_intg_o(),
    .err_o       (err),
    .intg_err_o  (intg_err_o),
    .tl_o        (tl_h_o),
    .tl_i        (tl_h_i)
  );

  // The accesses of a write answer together, with the last one.
  always_comb begin
    write_err_d = write_err_q;
    if (valid && answered.we) begin
      write_err_d = !answered.last && (write_err_q || err);
    end
  end

  assign rsp_valid_o = valid && (!answered.we || answered.last);
  assign rsp_o.data  = rdata;
  assign rsp_o.last  = answered.last;
  assign rsp_o.err   = err || (answered.we && write_err_q);

  assign err_o      = valid && err;
  assign err_addr_o = {answered.addr, 2'b00};

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      busy_q      <= 1'b0;
      burst_q     <= '0;
      write_err_q <= 1'b0;
    end else begin
      busy_q      <= busy_d;
      burst_q     <= burst_d;
      write_err_q <= write_err_d;
    end
  end

  `ASSERT(RspExpected_A, valid |-> pending)
  // TL-UL does not let a request go away again.
  `ASSERT(WvalidStable_A, wvalid_i && !wready_o && busy_q && burst_q.we |=> wvalid_i)

endmodule
