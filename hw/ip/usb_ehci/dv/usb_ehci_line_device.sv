// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// For the unit tests: a USB device on D+ and D-, made from the protocol engine of Pavona's usbdev
// (usb_fs_nb_pe), so that a line code and packet checks that are not ours stand against the
// controller's. The engine is for full speed. At an eighth of its clock and with its D+ and D-
// exchanged it is a low-speed device.
//
// - Endpoint 0 answers a control read with bytes made from its SETUP: see control_byte.
// - Endpoint 1 returns on IN the packets that it got on OUT, one for one. (A low-speed device has
//   no bulk endpoints, but here it does.)
//
// With chirp_i a reset begins with the K of a high-speed device. The pull-up is the test's.

module usb_ehci_line_device #(
  localparam int unsigned MaxPacket = 64
) (
  input  logic        rst_ni,
  input  logic        attach_i,
  input  logic        low_i,         // may change only without attach_i
  input  logic        chirp_i,
  input  logic        nak_i,         // for all INs, and OUTs of endpoint 1
  input  logic [6:0]  addr_i,

  input  logic        dp_i,
  input  logic        dn_i,
  output logic        oe_o,
  output logic        dp_o,
  output logic        dn_o,

  output int unsigned resets_o,
  output int unsigned sofs_o,
  output int unsigned naks_o,        // and OUTs sent again
  output int unsigned errors_o       // broken packets, missing handshakes and wrong SOFs
);

  localparam int unsigned NumEps = 2;
  localparam int unsigned ChirpCycles = 48_000;  // 1 ms

  // With 600 units in a ns: 48 MHz and 0.2% more, and 6 MHz less 1.2%, near the ends of what USB
  // allows
  logic clk_full, clk_low, clk;
  initial begin
    clk_full = 1'b0;
    forever #6238 clk_full = !clk_full;
  end
  initial begin
    clk_low = 1'b0;
    forever #50600 clk_low = !clk_low;
  end
  assign clk = low_i ? clk_low : clk_full;

  logic rst_n;
  assign rst_n = rst_ni && attach_i;

  logic dp, dn;
  prim_flop_2sync #(
    .Width(2)
  ) u_sync (
    .clk_i (clk),
    .rst_ni(rst_n),
    .d_i   ({dn_i, dp_i}),
    .q_o   ({dn, dp})
  );

  ////////////////
  // The engine //
  ////////////////

  logic              link_reset;
  logic [3:0]        out_ep, in_ep;
  logic              out_put, out_newpkt, out_acked, out_rollback;
  logic [5:0]        unused_put_addr;
  logic [5:0]        in_addr;
  logic [7:0]        out_data, in_data;
  logic [NumEps-1:0] out_setup, out_full, in_has_data, in_done;
  logic              in_end;
  logic              sof_valid, crc5_err, crc16_err, pid_err, stuff_err, no_ack, no_data;
  logic [10:0]       frame;
  logic              eng_oe, eng_dp, eng_dn;
  logic              chirping;
  logic              unused_engine;

  usb_fs_nb_pe #(
    .NumOutEps     (NumEps),
    .NumInEps      (NumEps),
    .MaxPktSizeByte(MaxPacket)
  ) u_engine (
    .clk_48mhz_i         (clk),
    .rst_ni              (rst_n),
    .link_reset_i        (link_reset),
    .link_active_i       (1'b1),
    .dev_addr_i          (addr_i),
    .cfg_eop_single_bit_i(1'b0),
    .cfg_use_diff_rcvr_i (1'b0),
    .cfg_pinflip_i       (low_i),
    .tx_osc_test_mode_i  (1'b0),
    .out_data_toggle_o   (),
    .out_datatog_we_i    (1'b0),
    .out_datatog_status_i('0),
    .out_datatog_mask_i  ('0),
    .in_data_toggle_o    (),
    .in_datatog_we_i     (1'b0),
    .in_datatog_status_i ('0),
    .in_datatog_mask_i   ('0),
    .diff_rx_ok_i        (1'b1),
    .out_ep_current_o    (out_ep),
    .out_ep_data_put_o   (out_put),
    .out_ep_put_addr_o   (unused_put_addr),
    .out_ep_data_o       (out_data),
    .out_ep_newpkt_o     (out_newpkt),
    .out_ep_acked_o      (out_acked),
    .out_ep_rollback_o   (out_rollback),
    .out_ep_setup_o      (out_setup),
    .out_ep_enabled_i    ('1),
    .out_ep_control_i    (NumEps'(1)),
    .out_ep_full_i       (out_full),
    .out_ep_stall_i      ('0),
    .out_ep_iso_i        ('0),
    .in_xact_starting_o  (),
    .in_xact_start_ep_o  (),
    .in_ep_current_o     (in_ep),
    .in_ep_rollback_o    (),
    .in_ep_xact_end_o    (in_end),
    .in_ep_get_addr_o    (in_addr),
    .in_ep_data_get_o    (),
    .in_ep_newpkt_o      (),
    .in_ep_enabled_i     ('1),
    .in_ep_stall_i       ('0),
    .in_ep_has_data_i    (in_has_data),
    .in_ep_data_i        (in_data),
    .in_ep_data_done_i   (in_done),
    .in_ep_iso_i         ('0),
    .sof_detected_o      (),
    .sof_valid_o         (sof_valid),
    .frame_index_o       (frame),
    .rx_idle_det_o       (),
    .rx_j_det_o          (),
    .rx_crc5_err_o       (crc5_err),
    .rx_crc16_err_o      (crc16_err),
    .rx_pid_err_o        (pid_err),
    .rx_bitstuff_err_o   (stuff_err),
    .usb_d_i             (dp),
    .usb_dp_i            (dp),
    .usb_dn_i            (dn),
    .usb_d_o             (),
    .usb_se0_o           (),
    .usb_dp_o            (eng_dp),
    .usb_dn_o            (eng_dn),
    .usb_oe_o            (eng_oe),
    .event_datatog_out_o (),
    .event_timeout_in_o  (no_ack),
    .event_nak_in_o      (),
    .event_nodata_in_o   (no_data)
  );
  assign unused_engine = out_setup[1];

  // K is D- at full speed.
  assign oe_o = attach_i && (eng_oe || chirping);
  assign dp_o = eng_dp && !chirping;
  assign dn_o = eng_dn || chirping;

  ///////////////////
  // The endpoints //
  ///////////////////

  logic [7:0] setup [8];

  // Byte i of the answer to a control read with this SETUP
  function automatic logic [7:0] control_byte(logic [7:0] from_setup [8], int unsigned i);
    return from_setup[i % 8] ^ 8'(i);
  endfunction

  // Outputs of the engine are taken, and its inputs changed, at the falling edge.
  initial begin
    logic [7:0]  packet [$];
    logic [7:0]  held [$];
    int unsigned lens [$];
    int unsigned se0, done, want, len, sof_age;
    logic        in_setup, sof_seen;
    logic [10:0] last_frame;
    int unsigned chirp_left;
    link_reset  = 1'b0;
    chirping    = 1'b0;
    out_full    = '0;
    in_has_data = '0;
    in_done     = '0;
    in_data     = '0;
    resets_o    = 0;
    sofs_o      = 0;
    naks_o      = 0;
    errors_o    = 0;
    se0         = 0;
    done        = 0;
    want        = 0;
    in_setup    = 1'b0;
    sof_seen    = 1'b0;
    sof_age     = 0;
    last_frame  = '0;
    chirp_left  = 0;
    forever begin
      @(negedge clk);

      // A reset is an SE0 of 2.5 us or more.
      se0 = (dp || dn || !rst_n) ? 0 : se0 + 1;
      if (se0 == 0) link_reset = 1'b0;
      if (se0 == (low_i ? 20 : 160)) begin
        link_reset = 1'b1;
        resets_o++;
        held     = {};
        lens     = {};
        done     = 0;
        want     = 0;
        sof_seen = 1'b0;
        if (chirp_i && !low_i) chirp_left = ChirpCycles;
      end
      if (!rst_n) chirp_left = 0;
      chirping = (chirp_left != 0);
      if (chirping) chirp_left--;

      if (rst_n && !link_reset) begin
        // OUT and SETUP. The CRC16 comes with the payload.
        if (out_newpkt) begin
          packet      = {};
          in_setup    = 1'b0;
          // Not in the middle of a packet, whose ACK would become a NAK
          out_full[1] = nak_i;
        end
        if (out_put) packet.push_back(out_data);
        if (out_setup[0]) in_setup = 1'b1;
        if (out_acked) begin
          if (packet.size() < 2) begin
            errors_o++;
          end else begin
            repeat (2) void'(packet.pop_back());
            if (out_ep == 4'd1) begin
              lens.push_back(packet.size());
              foreach (packet[i]) held.push_back(packet[i]);
            end else if (in_setup) begin
              if (packet.size() != 8) errors_o++;
              else foreach (setup[i]) setup[i] = packet[i];
              done = 0;
              want = int'({setup[7], setup[6]});
            end else if (packet.size() != 0 || done != want) begin
              errors_o++;  // not the status stage of a read
            end
          end
        end

        // IN
        if (in_end) begin
          if (in_ep == 4'd1) begin
            len = lens.pop_front();
            repeat (len) void'(held.pop_front());
          end else begin
            done += (want - done > (low_i ? 8 : MaxPacket)) ? (low_i ? 8 : MaxPacket) : want - done;
          end
        end

        // SOFs, only at full speed, each with the number after the one before. They begin again
        // after a suspend.
        sof_age++;
        if (sof_age > 3 * 48_000) sof_seen = 1'b0;
        if (sof_valid) begin
          if (sof_seen && frame != last_frame + 11'd1) errors_o++;
          sofs_o++;
          last_frame = frame;
          sof_seen   = 1'b1;
          sof_age    = 0;
        end
        if (no_data || out_rollback) naks_o++;
        if (crc5_err || crc16_err || pid_err || stuff_err || no_ack) errors_o++;
      end

      in_has_data = nak_i ? '0 : {lens.size() != 0, done != want};
      if (in_ep == 4'd1) begin
        len     = (lens.size() == 0) ? 0 : lens[0];
        in_data = (32'(in_addr) < len) ? held[in_addr] : 8'h00;
      end else begin
        len     = (want - done > (low_i ? 8 : MaxPacket)) ? (low_i ? 8 : MaxPacket) : want - done;
        in_data = control_byte(setup, done + 32'(in_addr));
      end
      in_done           = '0;
      in_done[in_ep[0]] = (32'(in_addr) == len);
    end
  end

endmodule
