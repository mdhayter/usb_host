// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// PHY_ACC of one port: software's accesses to the PHY's registers, through the PHY adapter.
//
// A write to a register that the adapter owns is refused here. Any other access goes to the PHY's
// clock domain with a request that stays high until it is answered. It ends without an answer when
// the PHY's clock stops, or after TimeoutCycles. The adapter may still answer after that, so the
// next access waits for the old one to end first, within its own time.

`include "prim_assert.sv"

module usb_ehci_phy_acc
  import usb_ehci_pkg::*;
  import usb_ehci_reg_pkg::*;
#(
  // Of clk_i. The adapter answers when its packet is over, at low speed in less than 100 us.
  parameter int unsigned TimeoutCycles = 50_000
) (
  input  logic                          clk_i,
  input  logic                          rst_ni,
  input  usb_ehci_reg2hw_phy_acc_mreg_t reg2hw_i,
  output usb_ehci_hw2reg_phy_acc_mreg_t hw2reg_o,
  input  logic                          usb_active_i,  // rst_usb_ni is not active

  // The adapter
  input  logic                          clk_usb_i,
  input  logic                          rst_usb_ni,
  output phy_reg_req_t                  phy_reg_req_o,
  input  phy_reg_rsp_t                  phy_reg_rsp_i
);

  localparam int unsigned TimerWidth = $clog2(TimeoutCycles + 1);

  // PHY_ACC.ERR
  typedef enum logic [1:0] {
    ErrOk      = 2'd0,
    ErrRefused = 2'd1,
    ErrNoClock = 2'd2,
    ErrTimeout = 2'd3
  } phy_acc_err_e;

  // The scratch register, the vendor's registers and the extended ones
  function automatic logic may_write(logic [7:0] addr);
    return (addr >= 8'h16 && addr <= 8'h18) || (addr >= 8'h30);
  endfunction

  ////////////////////
  // Bus clock side //
  ////////////////////

  logic [7:0]            data_q, data_d;
  logic [7:0]            addr_q, addr_d;
  logic                  write_q, write_d;
  logic                  busy_q, busy_d;
  logic                  done_q, done_d;
  phy_acc_err_e          err_q, err_d;
  logic [TimerWidth-1:0] timer_q, timer_d;
  logic                  req_q, req_d;    // to the PHY's clock domain
  logic                  sent_q, sent_d;  // req_q is for the access in progress
  logic                  ack;             // its answer, high until req_q is low
  logic                  ack_usb_q, ack_usb_d;
  logic [7:0]            rdata_q, rdata_d;  // stable while ack is high

  // One write enable will do, since the register block refuses a write of only some of the bytes.
  logic we;
  assign we = reg2hw_i.go.qe && !busy_q;

  always_comb begin
    data_d  = data_q;
    addr_d  = addr_q;
    write_d = write_q;
    busy_d  = busy_q;
    done_d  = done_q;
    err_d   = err_q;
    timer_d = busy_q ? timer_q + TimerWidth'(1) : '0;
    req_d   = req_q;
    sent_d  = sent_q;

    if (we) begin
      data_d  = reg2hw_i.data.q;
      addr_d  = reg2hw_i.addr.q;
      write_d = reg2hw_i.write.q;
      if (reg2hw_i.go.q) begin
        busy_d = 1'b1;
        done_d = 1'b0;
        err_d  = ErrOk;
        if (reg2hw_i.write.q && !may_write(reg2hw_i.addr.q)) begin
          busy_d = 1'b0;
          done_d = 1'b1;
          err_d  = ErrRefused;
        end
      end
    end

    if (busy_q && !sent_q && !req_q && !ack) begin
      req_d  = 1'b1;
      sent_d = 1'b1;
    end
    if (req_q && ack) begin
      req_d  = 1'b0;
      sent_d = 1'b0;
      if (sent_q) begin
        busy_d = 1'b0;
        done_d = 1'b1;
        if (!write_q) begin
          data_d = rdata_q;
        end
      end
    end else if (busy_q && timer_q == TimerWidth'(TimeoutCycles)) begin
      busy_d = 1'b0;
      done_d = 1'b1;
      err_d  = ErrTimeout;
      sent_d = 1'b0;
    end
    // The other side is in reset, and has forgotten the request.
    if (!usb_active_i) begin
      req_d  = 1'b0;
      sent_d = 1'b0;
      if (busy_q) begin
        busy_d = 1'b0;
        done_d = 1'b1;
        err_d  = ErrNoClock;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      data_q  <= '0;
      addr_q  <= '0;
      write_q <= 1'b0;
      busy_q  <= 1'b0;
      done_q  <= 1'b0;
      err_q   <= ErrOk;
      timer_q <= '0;
      req_q   <= 1'b0;
      sent_q  <= 1'b0;
    end else begin
      data_q  <= data_d;
      addr_q  <= addr_d;
      write_q <= write_d;
      busy_q  <= busy_d;
      done_q  <= done_d;
      err_q   <= err_d;
      timer_q <= timer_d;
      req_q   <= req_d;
      sent_q  <= sent_d;
    end
  end

  always_comb begin
    hw2reg_o         = '0;
    hw2reg_o.data.d  = data_q;
    hw2reg_o.addr.d  = addr_q;
    hw2reg_o.write.d = write_q;
    hw2reg_o.busy.d  = busy_q;
    hw2reg_o.done.d  = done_q;
    hw2reg_o.err.d   = err_q;
  end

  //////////////////////
  // PHY's clock side //
  //////////////////////

  logic         req_usb;
  logic         waiting_q, waiting_d;  // for the adapter
  phy_reg_req_t phy_req_q, phy_req_d;

  prim_flop_2sync #(
    .Width(1)
  ) u_req_sync (
    .clk_i (clk_usb_i),
    .rst_ni(rst_usb_ni),
    .d_i   (req_q),
    .q_o   (req_usb)
  );
  prim_flop_2sync #(
    .Width(1)
  ) u_ack_sync (
    .clk_i,
    .rst_ni,
    .d_i   (ack_usb_q),
    .q_o   (ack)
  );

  always_comb begin
    waiting_d       = waiting_q;
    ack_usb_d       = ack_usb_q && req_usb;
    rdata_d         = rdata_q;
    phy_req_d       = phy_req_q;
    phy_req_d.valid = 1'b0;
    if (waiting_q) begin
      if (phy_reg_rsp_i.done) begin
        waiting_d = 1'b0;
        ack_usb_d = 1'b1;
        rdata_d   = phy_reg_rsp_i.rdata;
      end
    end else if (req_usb && !ack_usb_q) begin
      // The access is stable while the request is high.
      waiting_d = 1'b1;
      phy_req_d = '{valid: 1'b1, we: write_q, addr: addr_q, wdata: data_q};
    end
  end

  always_ff @(posedge clk_usb_i or negedge rst_usb_ni) begin
    if (!rst_usb_ni) begin
      waiting_q <= 1'b0;
      ack_usb_q <= 1'b0;
      rdata_q   <= '0;
      phy_req_q <= '0;
    end else begin
      waiting_q <= waiting_d;
      ack_usb_q <= ack_usb_d;
      rdata_q   <= rdata_d;
      phy_req_q <= phy_req_d;
    end
  end

  assign phy_reg_req_o = phy_req_q;

  // Bits that do nothing here
  logic unused_reg2hw;
  assign unused_reg2hw = ^reg2hw_i;

  `ASSERT_INIT(TimeoutCyclesMin_A, TimeoutCycles >= 1)

endmodule
