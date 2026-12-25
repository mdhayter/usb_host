# Vendored Hardware

This directory contains "vendored" code, i.e. code which is copied into this repository from external sources.
Directory names generally follow the scheme `<vendor>_<library>`.
For more information on vendoring in external hardware, see the [repository conventions for vendoring][] and the [documentation on the vendoring tool][].
These and the other relative links into Pavona's `doc/` and `util/` resolve once the files are in Pavona's tree; in this repository, see <https://docs.pavona.org>.

Currently vendored under `hw/vendor/`:
- [`elixir_hls_usb_host`](#elixir_hls_usb_host): the hand-written high-speed USB host link and transaction layer from elixir-hls.
- [`usb_ulpi_fs_serial`](#usb_ulpi_fs_serial): a behavioural model of the TUSB1210 ULPI PHY, for tests.

[repository conventions for vendoring]: ../../doc/contributing/hw/vendor.md
[documentation on the vendoring tool]: ../../util/doc/vendor.md

## `elixir_hls_usb_host`

### What it is

A high-speed (480 Mbit/s) USB host link layer and single-transaction engine in plain Verilog, written for a Tang Primer 25K FPGA board with a USB3300 ULPI PHY to drive an RTL-SDR receiver.
It is the only open-source, permissively licensed high-speed host link layer found in a survey of the available RTL in December 2026 (no open-source EHCI or xHCI host controller was found).
It provides the parts of a host that sit below a host controller interface: the ULPI link, the high-speed detection handshake, SOF generation and one transaction at a time, including PING and split transactions.
It has no DMA, no schedule and no standard software interface; those are what `usb_ehci` adds.

### Where it comes from

- Repository: <https://github.com/elixir-hls/atomvm-tang25k-usb-host>, directory `gateware/rtl/usb/`.
- Revision: `ed95c0125da776d989d1cf8434fe85e8c3a3a459` (2026-12-08), recorded in `elixir_hls_usb_host.lock.hjson`.
- Author: Masahiro (GitHub `masahiro-999`), who made every commit in the repository.
- History: the files came into the repository in its initial commit (2026-11-03), carried over from the author's earlier, non-public projects "usb-rtl-sdr" (an iCE40 board) and "usb-rtl-sdr-tv", as the file comments and `gateware/usbh.py` record.
- Status upstream: since commit 348a3f2 (2026-12-06) the package builds its hardware from Elixir sources (the generated `*_ehls.v`, not imported here) and keeps these hand-written files as the reference model that the generated blocks are checked against cycle by cycle.
  So this is a one-time import, not a dependency that will be re-vendored for new features.

### Licence

- The repository's top-level `LICENSE` is Apache-2.0 and is copied here as `elixir_hls_usb_host/LICENSE`.
- The repository's README states that everything is Apache-2.0 except the files from ciniml/fpga_samples in `gateware/rtl/softphy/`, which are marked as Boost-licensed; none of those are imported.
- The upstream files carry no per-file header.
  The patch `patches/elixir_hls_usb_host/rtl/0001-Add-SPDX-headers-and-provenance.patch` adds `SPDX-FileCopyrightText` and `SPDX-License-Identifier` lines and a note of the file's origin to each file, and says that only those lines were changed, as section 4(b) of the Apache License asks of changed files.
- The author was not asked to confirm the licence of these files; the repository's marking of the Boost-licensed files is taken to mean that its Apache-2.0 licence covers the rest.

### The files

| File | Lines | What it does | Use in `usb_ehci` |
|------|------:|--------------|-------------------|
| `rtl/ulpi_link.v` | 288 | ULPI link: register access, TX packets with TXCMD, RX CMD and received data | Starting point for the ULPI adapter |
| `rtl/utmi_host_link.v` | 211 | The same client ports on a UTMI PHY | Reference for the UTMI+ side of the link |
| `rtl/usb_hs_chirp.v` | 116 | Host side of the high-speed detection handshake (USB 2.0 section 7.1.7.5) | Starting point for the port reset and chirp sequencer |
| `rtl/usb_sof.v` | 108 | SOF every 125 us microframe, frame counter, CRC5 | Starting point for the frame timer (`FRINDEX`) |
| `rtl/usb_xact.v` | 280 | One transaction: SETUP, OUT, IN, PING, start- and complete-split, CRC, handshake timeout | Starting point for the transaction engine |
| `rtl/usb_tx_mux.v` | 38 | Shares the link's transmit port between chirp, SOF and transactions | Starting point for the transmit arbiter |
| `rtl/usb_xact_arb.v` | 102 | Shares the transaction engine between the CPU, an isochronous OUT engine and a bulk IN engine | Reference only: the schedule walkers replace it |
| `rtl/usb_bufs.v` | 53 | 512-byte packet buffers between the CPU and the engine | Reference only: DMA replaces CPU buffers |
| `rtl/usb_bulk_in.v` | 123 | Continuous bulk IN for the RTL-SDR stream | Reference only |

The upstream testbench (`test/bench`, with a ULPI PHY model) is not imported; it is the regression to run before and after restyling the files.

### How it will be used

The files are not used as they are.
They are written in Verilog-2001 with active-high synchronous resets, unsuffixed port names and the ULPI clock everywhere, and they assume software drives each transaction.
The plan in [the `usb_ehci` architecture](../ip/usb_ehci/doc/architecture.md#starting-point-the-imported-link-layer) is to rewrite the ones used as new files in `hw/ip/usb_ehci/rtl`, in Pavona's Verilog style, in a separate, reviewable change.
They are not patched here: the changes are a rewrite, and the hand-written upstream files are no longer developed (see [why not patches](../ip/usb_ehci/doc/architecture.md#why-not-patches-in-the-vendor-area)).
This directory stays unmodified, apart from its SPDX headers, as the reference the rewrite is checked against.
`elixir_hls_usb_host.core` gives the files to the tests that compare a rewritten module with the original.

## `usb_ulpi_fs_serial`

### What it is

A behavioural model of TI's TUSB1210 ULPI PHY, for tests only: its start-up, clock and reset, the immediate registers, RX CMDs, VBUS and `CPEN`, and the 6-pin full- and low-speed serial mode with the USB line behind it.
It does not model packets in synchronous mode; `usb_ehci`'s own model does that (`hw/ip/usb_ehci/dv/usb_ehci_ulpi_phy.sv`).

### Where it comes from

- Repository: <https://github.com/mdhayter/usb-ulpi-fs-serial>, directory `hw/ip/usb_ulpi_fs_serial`, a bridge from full-speed USB controllers to a ULPI PHY. The revision is in `usb_ulpi_fs_serial.lock.hjson`.
- Author: Mark Hayter. Licence: Apache-2.0, with a header in each file.
- Only the PHY model and the package of ULPI registers that it uses are taken, not the bridge.

`usb_ulpi_fs_serial.core` gives the files to `usb_ehci`'s tests.
The files are not patched: changes are made in their own repository.
