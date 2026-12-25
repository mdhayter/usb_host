// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// For the unit tests: a memory on AXI4 without IDs, which takes one read and one write at a time
// and answers after a random time. While stall_i is high it holds up each channel at random, and
// takes a write's address sometimes only after its first data, which AXI4 allows. A beat outside
// it, or with the word at err_addr_i while err_en_i is high, gets an error response and changes
// nothing.
//
// The test reads and writes mem by hierarchical reference. It must check errors_o, which counts
// what the manager does against the rules of AXI4 or outside the memory.

module usb_ehci_axi_mem #(
  parameter  int unsigned Words     = 16384,
  parameter  logic [31:0] Base      = 32'h1000_0000,  // a multiple of its size
  parameter  int unsigned DataWidth = 64,
  localparam int unsigned StrbWidth = DataWidth / 8
) (
  input  logic                 clk_i,
  input  logic                 rst_ni,

  input  logic                 axi_awvalid_i,
  output logic                 axi_awready_o,
  input  logic [31:0]          axi_awaddr_i,
  input  logic [7:0]           axi_awlen_i,
  input  logic [2:0]           axi_awsize_i,
  input  logic [1:0]           axi_awburst_i,
  input  logic [3:0]           axi_awcache_i,
  input  logic [2:0]           axi_awprot_i,
  input  logic                 axi_wvalid_i,
  output logic                 axi_wready_o,
  input  logic [DataWidth-1:0] axi_wdata_i,
  input  logic [StrbWidth-1:0] axi_wstrb_i,
  input  logic                 axi_wlast_i,
  output logic                 axi_bvalid_o,
  input  logic                 axi_bready_i,
  output logic [1:0]           axi_bresp_o,
  input  logic                 axi_arvalid_i,
  output logic                 axi_arready_o,
  input  logic [31:0]          axi_araddr_i,
  input  logic [7:0]           axi_arlen_i,
  input  logic [2:0]           axi_arsize_i,
  input  logic [1:0]           axi_arburst_i,
  input  logic [3:0]           axi_arcache_i,
  input  logic [2:0]           axi_arprot_i,
  output logic                 axi_rvalid_o,
  input  logic                 axi_rready_i,
  output logic [DataWidth-1:0] axi_rdata_o,
  output logic [1:0]           axi_rresp_o,
  output logic                 axi_rlast_o,

  input  int unsigned          min_latency_i,  // cycles from the address to the first answer
  input  int unsigned          max_latency_i,
  input  logic                 stall_i,
  input  logic                 err_en_i,
  input  logic [31:2]          err_addr_i,

  output int unsigned          reads_o,        // bursts
  output int unsigned          writes_o,
  output int unsigned          errors_o
);

  localparam int unsigned BeatWords = DataWidth / 32;
  localparam logic [1:0]  RespOkay = 2'b00;
  localparam logic [1:0]  RespSlvErr = 2'b10;

  logic [31:0] mem [Words];
  int unsigned now;
  int unsigned rule_errors_w, rule_errors_r;
  assign errors_o = rule_errors_w + rule_errors_r;

  function automatic logic inside_mem(logic [31:0] addr);
    return (addr & ~32'(4 * Words - 1)) == Base;
  endfunction

  function automatic logic beat_fails(logic [31:0] addr);
    return !inside_mem(addr) ||
           (err_en_i && (addr / StrbWidth) == ({err_addr_i, 2'b00} / StrbWidth));
  endfunction

  // Whether an address channel follows the rules, for bursts of whole beats
  function automatic logic address_ok(logic [31:0] addr, logic [7:0] len, logic [2:0] size,
                                      logic [1:0] burst);
    return size == 3'($clog2(StrbWidth)) && burst == 2'b01 && (addr % StrbWidth) == 0 &&
           (addr[31:12] == 20'((addr + (32'(len) + 1) * StrbWidth - 1) >> 12));
  endfunction

  function automatic logic go();
    return !stall_i || ($urandom_range(2) == 0);
  endfunction

  ////////////
  // Writes //
  ////////////

  logic        aw_have, w_done, w_fail, w_first_seen;
  logic [31:0] aw_addr;
  logic [7:0]  aw_len;
  int unsigned w_beats, b_due;
  // The data before its address
  logic [DataWidth-1:0] w_data [256];
  logic [StrbWidth-1:0] w_strb [256];

  always_comb begin
    w_fail = 1'b0;
    for (int unsigned i = 0; i < w_beats; i++) begin
      if (beat_fails(aw_addr + i * StrbWidth)) w_fail = 1'b1;
    end
  end

  logic                 aw_held, w_held;  // valid and not taken in the last cycle
  logic [31:0]          aw_addr_seen;
  logic [7:0]           aw_len_seen;
  logic [DataWidth-1:0] w_data_seen;
  logic [StrbWidth-1:0] w_strb_seen;
  logic                 w_last_seen;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      axi_awready_o <= 1'b0;
      axi_wready_o  <= 1'b0;
      axi_bvalid_o  <= 1'b0;
      axi_bresp_o   <= RespOkay;
      aw_have       <= 1'b0;
      w_done        <= 1'b0;
      w_first_seen  <= 1'b0;
      w_beats       <= 0;
      b_due         <= 0;
      now           <= 0;
      writes_o      <= 0;
      rule_errors_w <= 0;
      aw_held       <= 1'b0;
      w_held        <= 1'b0;
    end else begin
      now     <= now + 1;
      aw_held <= axi_awvalid_i && !axi_awready_o;
      w_held  <= axi_wvalid_i && !axi_wready_o;
      aw_addr_seen <= axi_awaddr_i;
      aw_len_seen  <= axi_awlen_i;
      w_data_seen  <= axi_wdata_i;
      w_strb_seen  <= axi_wstrb_i;
      w_last_seen  <= axi_wlast_i;
      if ((aw_held && !(axi_awvalid_i && axi_awaddr_i == aw_addr_seen &&
                        axi_awlen_i == aw_len_seen)) ||
          (w_held && !(axi_wvalid_i && axi_wdata_i == w_data_seen && axi_wstrb_i == w_strb_seen &&
                       axi_wlast_i == w_last_seen))) begin
        $display("%m: a write changed while it waited");
        rule_errors_w <= rule_errors_w + 1;
      end

      // While stalled the address is taken only after data has been seen, every second time.
      axi_awready_o <= go() && !aw_have && !(axi_awvalid_i && axi_awready_o) &&
                       (!stall_i || writes_o[0] || w_first_seen || axi_wvalid_i);
      axi_wready_o  <= go() && !w_done && !(axi_wvalid_i && axi_wready_o && axi_wlast_i);
      if (axi_awvalid_i && axi_awready_o) begin
        aw_have <= 1'b1;
        aw_addr <= axi_awaddr_i;
        aw_len  <= axi_awlen_i;
        b_due   <= now + $urandom_range(max_latency_i, min_latency_i);
        if (!address_ok(axi_awaddr_i, axi_awlen_i, axi_awsize_i, axi_awburst_i) ||
            !inside_mem(axi_awaddr_i) || axi_awcache_i != 4'b0010 || axi_awprot_i != '0) begin
          $display("%m: write address 0x%x, %0d beats", axi_awaddr_i, 32'(axi_awlen_i) + 1);
          rule_errors_w <= rule_errors_w + 1;
        end
      end
      if (axi_wvalid_i && axi_wready_o) begin
        w_first_seen    <= 1'b1;
        w_data[w_beats] <= axi_wdata_i;
        w_strb[w_beats] <= axi_wstrb_i;
        w_beats         <= w_beats + 1;
        w_done          <= axi_wlast_i;
      end
      if (aw_have && w_done && !axi_bvalid_o && b_due <= now) begin
        axi_bvalid_o <= 1'b1;
        for (int unsigned i = 0; i < w_beats; i++) begin
          if (!beat_fails(aw_addr + i * StrbWidth)) begin
            for (int unsigned b = 0; b < StrbWidth; b++) begin
              if (w_strb[i][b]) begin
                mem[((aw_addr - Base) / 4 + (i * StrbWidth + b) / 4) % Words][8*(b%4)+:8] <=
                    w_data[i][8*b+:8];
              end
            end
          end
        end
        axi_bresp_o <= w_fail ? RespSlvErr : RespOkay;
        writes_o    <= writes_o + 1;
        if (w_beats != 32'(aw_len) + 1) begin
          $display("%m: %0d beats written, not %0d", w_beats, 32'(aw_len) + 1);
          rule_errors_w <= rule_errors_w + 1;
        end
      end
      if (axi_bvalid_o && axi_bready_i) begin
        axi_bvalid_o <= 1'b0;
        aw_have      <= 1'b0;
        w_done       <= 1'b0;
        w_first_seen <= 1'b0;
        w_beats      <= 0;
      end
    end
  end

  ///////////
  // Reads //
  ///////////

  logic        ar_have, ar_held;
  logic [31:0] ar_addr, ar_addr_seen;
  logic [7:0]  ar_len, ar_len_seen;
  int unsigned r_beat, r_due;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      axi_arready_o <= 1'b0;
      axi_rvalid_o  <= 1'b0;
      axi_rdata_o   <= '0;
      axi_rresp_o   <= RespOkay;
      axi_rlast_o   <= 1'b0;
      ar_have       <= 1'b0;
      ar_held       <= 1'b0;
      r_beat        <= 0;
      r_due         <= 0;
      reads_o       <= 0;
      rule_errors_r <= 0;
    end else begin
      ar_held      <= axi_arvalid_i && !axi_arready_o;
      ar_addr_seen <= axi_araddr_i;
      ar_len_seen  <= axi_arlen_i;
      if (ar_held && !(axi_arvalid_i && axi_araddr_i == ar_addr_seen &&
                       axi_arlen_i == ar_len_seen)) begin
        $display("%m: a read changed while it waited");
        rule_errors_r <= rule_errors_r + 1;
      end
      axi_arready_o <= go() && !ar_have && !(axi_arvalid_i && axi_arready_o);
      if (axi_arvalid_i && axi_arready_o) begin
        ar_have <= 1'b1;
        ar_addr <= axi_araddr_i;
        ar_len  <= axi_arlen_i;
        r_beat  <= 0;
        r_due   <= now + $urandom_range(max_latency_i, min_latency_i);
        reads_o <= reads_o + 1;
        if (!address_ok(axi_araddr_i, axi_arlen_i, axi_arsize_i, axi_arburst_i) ||
            !inside_mem(axi_araddr_i) || axi_arcache_i != 4'b0010 || axi_arprot_i != '0) begin
          $display("%m: read address 0x%x, %0d beats", axi_araddr_i, 32'(axi_arlen_i) + 1);
          rule_errors_r <= rule_errors_r + 1;
        end
      end
      if (!axi_rvalid_o || axi_rready_i) begin
        axi_rvalid_o <= 1'b0;
        // What is not valid is not to be used.
        axi_rdata_o  <= '1;
        axi_rresp_o  <= RespSlvErr;
        if (ar_have && r_due <= now && r_beat <= 32'(ar_len) && go()) begin
          axi_rvalid_o <= 1'b1;
          axi_rlast_o  <= (r_beat == 32'(ar_len));
          axi_rresp_o  <= beat_fails(ar_addr + r_beat * StrbWidth) ? RespSlvErr : RespOkay;
          for (int unsigned i = 0; i < BeatWords; i++) begin
            axi_rdata_o[32*i+:32] <= mem[((ar_addr - Base) / 4 + r_beat * BeatWords + i) % Words];
          end
          r_beat <= r_beat + 1;
        end
      end
      if (axi_rvalid_o && axi_rready_i && axi_rlast_o) begin
        ar_have <= 1'b0;
      end
    end
  end

endmodule
