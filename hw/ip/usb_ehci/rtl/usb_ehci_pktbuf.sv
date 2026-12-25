// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// The packet buffer: NumSlots slots of 1024 bytes in one dual-clock RAM. The bus side reads and
// writes words, for DMA, and the USB side bytes, for the wire. The bus side also keeps the pool of
// free slots, each of which serves either direction.
//
// Nothing here keeps the two sides from using a slot at once: the side that has a transaction's
// request or result owns its slot.

`include "prim_assert.sv"

module usb_ehci_pktbuf #(
  parameter int unsigned NumSlots = 4
) (
  // Bus side
  input  logic        clk_i,
  input  logic        rst_ni,

  // slot_o is free while slot_valid_o is high; a pulse on slot_take_i takes it.
  output logic        slot_valid_o,
  output logic [2:0]  slot_o,
  input  logic        slot_take_i,
  input  logic        slot_free_i,  // pulse: slot_free_idx_i is free again
  input  logic [2:0]  slot_free_idx_i,

  // Words, addressed by slot and word. The word at addr_i arrives in the next cycle.
  input  logic        we_i,
  input  logic [10:0] addr_i,
  input  logic [31:0] wdata_i,
  input  logic [3:0]  wstrb_i,
  output logic [31:0] rdata_o,

  // USB side: bytes, addressed by slot and byte, for usb_ehci_xact
  input  logic        clk_usb_i,
  input  logic        rst_usb_ni,
  input  logic [12:0] usb_raddr_i,
  output logic [7:0]  usb_rdata_o,
  input  logic        usb_we_i,
  input  logic [12:0] usb_waddr_i,
  input  logic [7:0]  usb_wdata_i
);

  `ASSERT_INIT(NumSlotsValid_A, NumSlots >= 2 && NumSlots <= 8)

  localparam int unsigned Depth = NumSlots * 256;
  localparam int unsigned AddrWidth = prim_util_pkg::vbits(Depth);

  ///////////
  // Slots //
  ///////////

  logic [NumSlots-1:0] free_q, free_d;

  always_comb begin
    slot_o = '0;
    for (int unsigned i = NumSlots; i > 0; i--) begin
      if (free_q[i-1]) begin
        slot_o = 3'(i - 1);
      end
    end
  end
  assign slot_valid_o = |free_q;

  always_comb begin
    free_d = free_q;
    for (int unsigned i = 0; i < NumSlots; i++) begin
      if (slot_take_i && slot_o == 3'(i)) begin
        free_d[i] = 1'b0;
      end
      if (slot_free_i && slot_free_idx_i == 3'(i)) begin
        free_d[i] = 1'b1;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      free_q <= '1;
    end else begin
      free_q <= free_d;
    end
  end

  /////////
  // RAM //
  /////////

  logic [12:0] usb_addr;
  logic [3:0]  usb_wstrb;
  logic [31:0] usb_rdata;
  logic [31:0] mask, usb_mask;
  logic [1:0]  usb_byte_q;

  assign usb_addr  = usb_we_i ? usb_waddr_i : usb_raddr_i;
  assign usb_wstrb = 4'b0001 << usb_waddr_i[1:0];

  always_comb begin
    for (int unsigned i = 0; i < 4; i++) begin
      mask[8*i+:8]     = {8{wstrb_i[i]}};
      usb_mask[8*i+:8] = {8{usb_wstrb[i]}};
    end
  end

  prim_ram_2p_async_adv #(
    .Depth          (Depth),
    .Width          (32),
    .DataBitsPerMask(8)
  ) u_ram (
    .clk_a_i   (clk_i),
    .clk_b_i   (clk_usb_i),
    .rst_a_ni  (rst_ni),
    .rst_b_ni  (rst_usb_ni),
    .a_req_i   (1'b1),
    .a_write_i (we_i),
    .a_addr_i  (addr_i[AddrWidth-1:0]),
    .a_wdata_i (wdata_i),
    .a_wmask_i (mask),
    .a_rdata_o (rdata_o),
    .a_rvalid_o(),
    .a_rerror_o(),
    .b_req_i   (1'b1),
    .b_write_i (usb_we_i),
    .b_addr_i  (usb_addr[2+:AddrWidth]),
    .b_wdata_i ({4{usb_wdata_i}}),
    .b_wmask_i (usb_mask),
    .b_rdata_o (usb_rdata),
    .b_rvalid_o(),
    .b_rerror_o(),
    .cfg_i     (prim_ram_2p_pkg::RAM_2P_CFG_DEFAULT),
    .cfg_rsp_o ()
  );

  always_ff @(posedge clk_usb_i or negedge rst_usb_ni) begin
    if (!rst_usb_ni) begin
      usb_byte_q <= '0;
    end else begin
      usb_byte_q <= usb_raddr_i[1:0];
    end
  end
  assign usb_rdata_o = usb_rdata[8*usb_byte_q+:8];

  // Address bits of slots that this build doesn't have
  logic unused_addr;
  assign unused_addr = ^{addr_i, usb_addr};

  `ASSERT(TakeOnlyFree_A, slot_take_i |-> slot_valid_o)
  `ASSERT(FreeOnlyTaken_A, slot_free_i |-> 32'(slot_free_idx_i) < NumSlots &&
                                           !(|(free_q & (NumSlots'(1) << slot_free_idx_i))))

endmodule
