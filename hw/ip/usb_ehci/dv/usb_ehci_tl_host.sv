// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// For the unit tests: a TL-UL host that makes register accesses, one at a time, with bus integrity
// on the command and checked on the response. The test calls its tasks by hierarchical reference.

module usb_ehci_tl_host (
  input  logic              clk_i,
  input  logic              rst_ni,
  output tlul_pkg::tl_h2d_t tl_o,
  input  tlul_pkg::tl_d2h_t tl_i
);

  logic              req, we, gnt, valid, err, intg_err;
  logic              break_intg;  // spoil the command's integrity
  logic [3:0]        be;
  logic [31:0]       addr, wdata, rdata;
  tlul_pkg::tl_h2d_t tl_host;

  initial begin
    req        = 1'b0;
    we         = 1'b0;
    break_intg = 1'b0;
    be         = '1;
    addr       = '0;
    wdata      = '0;
  end

  tlul_adapter_host #(
    .MAX_REQS              (1),
    .EnableDataIntgGen     (1),
    .EnableRspDataIntgCheck(1)
  ) u_adapter (
    .clk_i,
    .rst_ni,
    .req_i       (req),
    .gnt_o       (gnt),
    .addr_i      (addr),
    .we_i        (we),
    .wdata_i     (wdata),
    .wdata_intg_i('0),
    .be_i        (be),
    .instr_type_i(prim_mubi_pkg::MuBi4False),
    .user_rsvd_i ('0),
    .valid_o     (valid),
    .rdata_o     (rdata),
    .rdata_intg_o(),
    .err_o       (err),
    .intg_err_o  (intg_err),
    .tl_o        (tl_host),
    .tl_i
  );

  always_comb begin
    tl_o                 = tl_host;
    tl_o.a_user.cmd_intg = tl_host.a_user.cmd_intg ^ 7'(break_intg);
  end

  // One access. bus_err: the response was an error, or its integrity was wrong.
  task automatic access(input logic write, input logic [31:0] address, input logic [31:0] data,
                        input logic [3:0] enables, output logic [31:0] result,
                        output logic bus_err);
    @(negedge clk_i);
    req   = 1'b1;
    we    = write;
    addr  = address;
    wdata = data;
    be    = enables;
    do begin
      @(posedge clk_i);
    end while (!gnt);
    @(negedge clk_i);
    req = 1'b0;
    while (!valid) @(negedge clk_i);
    result  = rdata;
    bus_err = err || intg_err;
  endtask

  // Accesses that must succeed
  task automatic write(input logic [31:0] address, input logic [31:0] data);
    logic [31:0] unused_data;
    logic        bus_err;
    access(1'b1, address, data, 4'hf, unused_data, bus_err);
    if (bus_err) $display("ERROR at %0t: %m: write of 0x%x", $time, address);
  endtask

  task automatic read(input logic [31:0] address, output logic [31:0] data);
    logic bus_err;
    access(1'b0, address, '0, 4'hf, data, bus_err);
    if (bus_err) $display("ERROR at %0t: %m: read of 0x%x", $time, address);
  endtask

endmodule
