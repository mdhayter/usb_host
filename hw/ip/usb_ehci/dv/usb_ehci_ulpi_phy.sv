// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Model for the unit tests: the bus side of a ULPI 1.1 PHY. It turns the ULPI bus back into UTMI+,
// for the PHY and device of usb_ehci_utmi_device behind it.
//
// Modelled: the registers with their reset values of ULPI 1.1 (the IDs are the TUSB1210's), reads
// and writes of them with the immediate and the extended address (0x00 to 0x3f are the same
// registers in both), the Reset bit, RX CMDs on every change of the line state and, if enabled, of
// VBUS and HostDisconnect, the TXCMDs with and without identifier, and received packets, with DIR
// taken for them or already high. Not modelled: low power mode and the serial modes.
//
// The test can make the PHY interrupt at random (noise_i), break off a packet (break_i), or answer
// nothing (dead_i). It checks errors_o: what the link did against ULPI's rules.

module usb_ehci_ulpi_phy
  import usb_ehci_pkg::*;
(
  input  logic        clk_i,
  input  logic        rst_ni,

  output logic        ulpi_dir_o,
  output logic        ulpi_nxt_o,
  input  logic        ulpi_stp_i,
  input  logic [7:0]  ulpi_data_i,
  input  logic        ulpi_data_oe_i,  // the link drives ulpi_data_i
  output logic [7:0]  ulpi_data_o,

  output utmi_req_t   utmi_req_o,
  input  utmi_rsp_t   utmi_rsp_i,
  input  logic        host_busy_i,

  input  logic        noise_i,
  input  logic        break_i,
  input  logic        dead_i,

  output int unsigned resets_o,        // through the Reset bit
  output int unsigned rx_cmds_o,
  output int unsigned interrupted_o,   // TXCMDs that lost against the PHY taking the bus
  output int unsigned errors_o
);

  typedef enum logic [3:0] {
    PhIdle, PhNoPid, PhTx, PhExt, PhExtAddr, PhWrite, PhWriteData, PhWriteStp, PhRead, PhReadTurn,
    PhReadData, PhTurn, PhDrive, PhBack, PhReset
  } state_e;

  localparam logic [31:0] UlpiId = 32'h1507_0451;  // product and vendor

  state_e          state;
  logic [7:0]      regs [256];
  logic [7:0]      addr;
  logic            ext_write;
  logic            ext_last;  // the last command had an extended address; for the test to read
  logic [7:0]      wdata;
  logic [5:0]      reset_cnt;
  logic            starting;  // the first byte of a packet, in either direction
  logic            noise;
  logic            sent_valid;
  logic [7:0]      rx_cmd, sent_cmd;
  utmi_rsp_t       rx_q, rx_q2, rx;  // rx: what is on the bus of a received packet
  logic            deep;             // two cycles behind, not one: an RX CMD goes first
  logic [1:0]      late_nxt;         // cycles after STP with NXT still high
  logic            rx_pend, drive_oe_q;
  int unsigned     since_stp;        // cycles since the STP of a packet
  logic [7:0]      func, otg;

  assign func = regs[8'(UlpiRegFuncCtrl)];
  assign otg  = regs[8'(UlpiRegOtgCtrl)];
  always_comb begin
    utmi_req_o             = '0;
    utmi_req_o.xcvr_select = xcvr_select_e'(func[1:0]);
    utmi_req_o.term_select = func[2];
    utmi_req_o.op_mode     = op_mode_e'(func[4:3]);
    utmi_req_o.suspend_n   = func[6];
    utmi_req_o.dp_pulldown = otg[1];
    utmi_req_o.dm_pulldown = otg[2];
    utmi_req_o.drv_vbus    = otg[5];
    // The first byte is the identifier, made from the TXCMD that is still on the bus.
    utmi_req_o.tx_valid    = (state == PhTx) && !ulpi_stp_i;
    utmi_req_o.tx_data     = ulpi_data_i;
    if (starting) begin
      utmi_req_o.tx_data = pid_byte(pid_e'(ulpi_data_i[3:0]));
    end
    if (utmi_req_o.op_mode == OpModeRaw) begin
      utmi_req_o.tx_data = ulpi_data_i;
    end
  end

  // The RX CMD now. The turnaround takes one cycle, so the received packet is that much late.
  logic [1:0] event_now;
  assign rx = deep ? rx_q2 : rx_q;
  always_comb begin
    event_now = {rx.rx_error && rx.rx_active, rx.rx_active};
    if (utmi_rsp_i.host_disconnect) begin
      event_now = RxEventDisconnect;
    end
    rx_cmd = {2'b00, event_now, utmi_rsp_i.vbus_valid ? VbusStateValid : 2'b00,
              utmi_rsp_i.line_state};
  end

  // Whether a change of the RX CMD is one to report
  function automatic logic enabled(logic now, logic last, logic [2:0] bit_idx);
    return (now && !last && regs[8'(UlpiRegIntEnRise)][bit_idx]) ||
           (!now && last && regs[8'(UlpiRegIntEnFall)][bit_idx]);
  endfunction
  assign rx_pend = !sent_valid || rx_cmd[1:0] != sent_cmd[1:0] ||
                   enabled(rx_cmd[3:2] == VbusStateValid, sent_cmd[3:2] == VbusStateValid, 3'd1) ||
                   enabled(event_now == RxEventDisconnect, sent_cmd[5:4] == RxEventDisconnect,
                           3'd0) ||
                   noise;

  always_comb begin
    ulpi_dir_o  = state inside {PhReadTurn, PhReadData, PhTurn, PhDrive} ||
                  (state == PhReset && reset_cnt > 6'd10);
    ulpi_nxt_o  = 1'b0;
    ulpi_data_o = 8'hff;  // what nobody should look at
    unique case (state)
      PhIdle:     ulpi_nxt_o = (late_nxt != '0);
      PhNoPid, PhExt, PhExtAddr, PhWrite, PhWriteData, PhRead: ulpi_nxt_o = 1'b1;
      PhTx:       ulpi_nxt_o = utmi_rsp_i.tx_ready;
      PhTurn:     ulpi_nxt_o = starting;
      PhReadData: ulpi_data_o = regs[addr];
      PhDrive: begin
        ulpi_nxt_o  = rx.rx_valid;
        ulpi_data_o = rx.rx_valid ? rx.rx_data : rx_cmd;
      end
      default: ;
    endcase
  end

  task automatic report_error(string what);
    $display("%m: broken rule: %s", what);
    errors_o <= errors_o + 1;
  endtask

  function automatic logic [7:0] reset_value(logic [7:0] a);
    unique case (a)
      8'h00, 8'h01, 8'h02, 8'h03: return UlpiId[8*a[1:0]+:8];
      8'(UlpiRegFuncCtrl): return 8'h41;
      8'(UlpiRegOtgCtrl): return 8'h06;
      8'(UlpiRegIntEnRise), 8'(UlpiRegIntEnFall): return 8'h1f;
      default: return 8'h00;
    endcase
  endfunction

  // The register that a write to an address changes, and to what
  task automatic write_reg(logic [7:0] a, logic [7:0] value);
    logic [7:0] base;
    logic [7:0] result;
    base   = a;
    result = value;
    if (a >= 8'h04 && a <= 8'h12) begin
      base = a - ((a - 8'h04) % 8'd3);
      if (a - base == 8'd1) result = regs[base] | value;
      if (a - base == 8'd2) result = regs[base] & ~value;
    end
    regs[base] <= result;
    if (base == {2'b00, UlpiRegFuncCtrl} && result[5]) begin
      regs[base][5] <= 1'b0;
      reset_cnt     <= '0;
      state         <= PhReset;
      resets_o      <= resets_o + 1;
    end
  endtask

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state         <= PhIdle;
      foreach (regs[i]) regs[i] <= reset_value(8'(i));
      addr          <= '0;
      wdata         <= '0;
      reset_cnt     <= '0;
      starting      <= 1'b0;
      noise         <= 1'b0;
      sent_valid    <= 1'b0;
      sent_cmd      <= '0;
      rx_q          <= '0;
      rx_q2         <= '0;
      drive_oe_q    <= 1'b0;
      deep          <= 1'b1;
      late_nxt      <= '0;
      since_stp     <= 100;
      resets_o      <= 0;
      rx_cmds_o     <= 0;
      interrupted_o <= 0;
      ext_write     <= 1'b0;
      ext_last      <= 1'b0;
      errors_o      <= 0;
    end else begin
      rx_q  <= utmi_rsp_i;
      rx_q2 <= rx_q;
      noise <= noise_i && ($urandom_range(15) == 0);

      drive_oe_q <= !ulpi_dir_o;
      if (ulpi_dir_o && ulpi_data_oe_i) begin
        report_error("the link drives the PHY's bus");
      end else if (ulpi_data_oe_i && !drive_oe_q) begin
        report_error("the link drives in the turnaround");
      end
      late_nxt  <= (late_nxt == '0) ? '0 : late_nxt - 2'd1;
      since_stp <= (state == PhTx && ulpi_stp_i) ? 1 : since_stp + 1;

      unique case (state)
        PhIdle: begin
          starting <= 1'b0;
          // The PHY ignores the bus while STP is high (ULPI 1.1 section 3.12).
          if (!ulpi_data_oe_i && drive_oe_q && !ulpi_stp_i) begin
            report_error("nobody drives the bus");
          end
          if (dead_i) begin
            state <= PhIdle;
          end else if (utmi_rsp_i.rx_active || (rx_pend && late_nxt == '0)) begin
            state    <= PhTurn;
            starting <= utmi_rsp_i.rx_active;
            deep     <= !utmi_rsp_i.rx_active || $urandom_range(1) == 0;
            if (ulpi_data_oe_i && ulpi_data_i != TxCmdNoop && !ulpi_stp_i) begin
              interrupted_o <= interrupted_o + 1;
            end
          end else if (ulpi_data_oe_i && !ulpi_stp_i && ulpi_data_i != TxCmdNoop) begin
            addr      <= {2'b00, ulpi_data_i[5:0]};
            ext_write <= (ulpi_data_i[7:6] == TxCmdRegWrite);
            ext_last  <= 1'b0;
            if (ulpi_data_i inside {{TxCmdRegWrite, UlpiRegExtended},
                                    {TxCmdRegRead, UlpiRegExtended}}) begin
              state <= PhExt;
            end else if (ulpi_data_i[7:6] == TxCmdRegWrite) begin
              state <= PhWrite;
            end else if (ulpi_data_i[7:6] == TxCmdRegRead) begin
              state <= PhRead;
            end else if (ulpi_data_i[7:4] == 4'b0100) begin
              if (host_busy_i) begin
                report_error("TXCMD before the last packet's end");
              end
              if (func[4:3] == OpModeNormal && func[1:0] == XcvrHigh && since_stp < 15) begin
                report_error($sformatf("TXCMD %0d cycles after STP", since_stp));
              end
              if ((ulpi_data_i == TxCmdNoPid) != (func[4:3] == OpModeRaw)) begin
                report_error("a chirp in the wrong OpMode, or a packet without identifier");
              end
              if (ulpi_data_i == TxCmdNoPid) begin
                state <= PhNoPid;
              end else begin
                state    <= PhTx;
                starting <= 1'b1;
              end
            end else begin
              report_error($sformatf("unknown TXCMD 0x%02x", ulpi_data_i));
            end
          end
        end

        PhNoPid: state <= PhTx;

        PhTx: begin
          if (utmi_rsp_i.tx_ready) begin
            starting <= 1'b0;
          end
          if (ulpi_stp_i) begin
            state    <= PhIdle;
            starting <= 1'b0;
            late_nxt <= 2'($urandom_range(2));
          end else if (break_i) begin
            state    <= PhTurn;
            starting <= 1'b0;
          end
        end

        PhExt: state <= PhExtAddr;
        PhExtAddr: begin
          addr     <= ulpi_data_i;
          ext_last <= 1'b1;
          state    <= ext_write ? PhWriteData : PhReadTurn;
        end

        PhWrite: state <= PhWriteData;
        PhWriteData: begin
          wdata <= ulpi_data_i;
          state <= PhWriteStp;
          // With DIR in the same cycle as STP the write is good (ULPI 1.1 figure 27).
          if (utmi_rsp_i.rx_active) begin
            write_reg(addr, ulpi_data_i);
          end
        end
        PhWriteStp: begin
          state <= PhIdle;
          if (ulpi_stp_i) begin
            write_reg(addr, wdata);
          end else begin
            report_error("no STP after a register write");
          end
        end

        // A packet that starts here overrides the read.
        PhRead: begin
          state    <= utmi_rsp_i.rx_active ? PhTurn : PhReadTurn;
          starting <= utmi_rsp_i.rx_active;
        end
        PhReadTurn: state <= PhReadData;
        PhReadData: begin
          state <= (utmi_rsp_i.rx_active || rx_pend) ? PhDrive : PhBack;
          deep  <= 1'b1;
        end

        PhTurn: begin
          state    <= PhDrive;
          starting <= 1'b0;
        end

        PhDrive: begin
          if (!rx.rx_valid) begin
            rx_cmds_o  <= rx_cmds_o + 1;
            sent_cmd   <= rx_cmd;
            sent_valid <= 1'b1;
          end
          // A packet ends with an RX CMD without RxActive, or with DIR.
          if (!utmi_rsp_i.rx_active && !(deep && rx_q.rx_active) && !rx.rx_valid &&
              (!rx.rx_active || $urandom_range(1) == 0)) begin
            state <= PhBack;
          end
        end

        PhBack: state <= PhIdle;

        // DIR is high for most of the reset, and an RX CMD must follow it.
        PhReset: begin
          reset_cnt  <= reset_cnt + 6'd1;
          sent_valid <= 1'b0;
          if (reset_cnt == 6'd40) begin
            state <= PhBack;
          end
        end

        default: state <= PhIdle;
      endcase

      // A received packet interrupts whatever else goes on, but not one that the link sends.
      if (utmi_rsp_i.rx_active && !dead_i &&
          state inside {PhNoPid, PhExt, PhExtAddr, PhWrite, PhWriteData, PhWriteStp, PhBack}) begin
        state    <= PhTurn;
        starting <= 1'b1;
        deep     <= ($urandom_range(1) == 0);
      end
    end
  end

  logic unused_bits;
  assign unused_bits = ^{ext_last, sent_cmd[7:6], rx.tx_ready, rx.line_state, rx.host_disconnect,
                         rx.vbus_valid, rx.serial_rx_dp, rx.serial_rx_dm, rx.serial_rx_d,
                         rx.tx_lost, func[7], func[5], otg[7:6], otg[4:3], otg[0]};

endmodule
