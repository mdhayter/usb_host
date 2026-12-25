# Root-Port Transaction Translator

This document describes the integrated root-port transaction translator, the parameter `RootPortTt`, on by default.
It is how `usb_ehci` serves full- and low-speed devices on its root ports, and it is part of the design from the start: the link, port control and transaction engine are built with it in mind.
The companion controller (`Companion`) is the alternative, and is later work.

## Why

An EHCI controller handles only high-speed traffic on its root ports.
EHCI's own answer for a full- or low-speed device plugged straight into a root port is a companion controller (UHCI or OHCI) that takes the port over; `usb_ehci` supports that with `Companion` and Pavona's `usb_ohci`.

A transaction translator (TT) is the part of a high-speed hub that converts between high speed and full or low speed (USB 2.0 chapter 11, sections 11.14 to 11.22).
The host sends it a start-split at high speed; the TT runs the full- or low-speed transaction on its downstream port and holds the result; the host collects the result with a complete-split.
Every EHCI controller already does this for devices behind a high-speed hub.

A root-port TT puts one TT inside the controller, on its root ports.
A full- or low-speed device on a root port is then reached by split transactions to the root hub, as if the root hub were a high-speed hub with a single TT.
There is no companion controller, no port hand-over and no switching of the PHY between controllers.

| | Companion (`Companion`) | Root-port TT (`RootPortTt`) |
|---|---|---|
| Controllers | `usb_ehci` and `usb_ohci` | `usb_ehci` only |
| DMA masters | 2 | 1 |
| Standard | EHCI 1.0 and OHCI 1.0a | EHCI 1.0 with the root-hub TT extension (not in the EHCI specification) |
| Linux | `generic-ehci` with `companion`, and `generic-ohci` | `generic-ehci` with `has-transaction-translator`, and `CONFIG_USB_EHCI_ROOT_HUB_TT` |
| Split scheduling | Linux, for devices behind hubs | Linux, for devices behind hubs and on root ports |
| PHY use | High-speed data mode, and full-speed serial mode while the companion owns the port | Data mode at every speed |
| PHYs | Needs the full- and low-speed serial mode | Any UTMI+ or ULPI PHY, with or without serial mode |
| Full- and low-speed on a root port | `usb_ohci` works today; the port routing is new RTL | New RTL |

The root-port TT is not in the EHCI specification.
It was introduced by ARC's controller and continued in the ChipIdea controller family (later TDI, then Synopsys), and is in many embedded SoCs (NXP i.MX and i.MX RT, Xilinx Zynq-7000 and others).
`usb_ehci` follows the register interface that Linux expects of those controllers, and nothing else of their design.

## The register interface

The translator changes three things that software sees, all at the positions the ARC-derived controllers use:

- **`HCSPARAMS.N_CC` and `N_PCC` are 0:** there is no companion.
- **`PORTSC.PSPD` (bits 27:26):** the speed of the device on the port, 0 full, 1 low, 2 high.
  Linux reads it in `ehci_port_speed()` when the controller has a TT.
  `PORTSC.PO` reads 0 and ignores writes.
- **`USBMODE` at operational base + 0x68 (block offset 0x1088):** the controller mode field `CM`.
  Linux writes `CM` = 3 (host) in `tdi_reset()` after each controller reset, and `ehci_halt()` checks it reads back 3 (`tdi_in_host_mode()`).
  The controller is always a host, so the field is stored and read back and has no other effect.
  Because `USBMODE` takes the place of the ninth `PORTSC`, the controller has at most eight ports.

`BUILD_CONFIG.ROOT_PORT_TT` tells software that the translator is built.

## How Linux uses it

From the Linux sources (`drivers/usb/host/ehci-*.c`, `drivers/usb/core/hcd.c`):

- The device tree property `has-transaction-translator` sets `hcd->has_tt` in `ehci-platform.c`.
  The kernel must be built with `CONFIG_USB_EHCI_ROOT_HUB_TT`; without it, `ehci_is_TDI()` is always 0 and the property has no effect.
- The root hub reports itself as a single-TT hub, so the USB core gives a full- or low-speed device on a root port the root hub's TT, with the root port as its TT port, exactly as for a device behind an external hub.
- Linux still does all the split scheduling: `ehci-q.c` and `ehci-sched.c` fill in the split fields of QHs and siTDs (hub address, port, start and complete masks), with hub address 0 for the root hub, and the TT bandwidth budget is the same code as for external hubs.
  The controller does not need a scheduler of its own for splits.
- `ehci-hub.c` does not hand a low-speed device to a companion ("with integrated TT, there's nobody to hand it to"); it resets it like any other.
- Linux does not send Clear-TT-Buffer to a root-hub TT after an error (a comment in `ehci-q.c` notes that ARC-derived controllers do not clear their TT buffer that way).
  The translator must therefore drop the buffered state of an endpoint by itself when a transaction to it ends in an error.

## How TinyUSB uses it

From TinyUSB's EHCI driver (`src/portable/ehci/ehci.c` at 2d09fd9), which is mostly used on NXP parts that have this TT:

- **Speed:** `hcd_port_speed_get()` reads bits 27:26 of `PORTSC`, which are `PSPD`, on every controller.
  The driver therefore needs a controller with these bits, even for a high-speed device.
- **Control and bulk:** the queue head has the device's speed and the address and port of the hub it is on, both 0 for a device on the root port.
- **Interrupt:** every full- and low-speed queue head has S-mask 0x01 and C-mask 0x1C, with no bandwidth budget.
  All the start-splits of a frame arrive in microframe 0.
- **Behind a full-speed hub:** the queue head has that hub's own address and port, not 0, although the hub has no translator.
  The translator must accept this (see [which transactions it takes](#which-transactions-it-takes)).
- **Isochronous:** only built for ChipIdea controllers, and there with both masks 0 on a full-speed root port, which is not EHCI's rule.
  It is not supported here; Linux's siTDs, which follow the rule, are.

## Speed of the device

Port control finds the speed of a device on a root port: high speed by its chirp during reset, full and low speed by the line state before reset.
It reports the speed in `PORTSC.PSPD`, sets the port's `XcvrSelect` and `TermSelect` to match, and ends the reset with the port enabled at any speed.

## The translator

### What it does

A split transaction for the translator does not go on the wire as `SSPLIT` and `CSPLIT` tokens:

- **Start-split:** the translator takes the transaction (and for OUT and SETUP, its data), and answers as a hub's TT would: for control and bulk, ACK if it has a free buffer and NAK if not.
  Periodic start-splits have no handshake, as with a hub.
- **On the port:** the translator runs the full- or low-speed transaction on the root port at that speed, with the device's handshake or data.
- **Complete-split:** the translator answers from its buffered result: the data or handshake when the transaction has finished, NYET while it has not, and STALL or ERR if it failed (see [errors](#errors); USB 2.0 sections 11.17 to 11.21).

The schedule engine sees the same results as from an external hub, so EHCI's split transaction state machines (EHCI section 4.12) do not change.

### Which transactions it takes

- **One port:** the port's speed decides.
  With a full- or low-speed device on the port, every transaction goes to the translator, whatever hub address its descriptor has; there is no high-speed device it could be for.
  With a high-speed device, every transaction goes on the wire.
- **Two ports:** a split transaction with hub address 0 goes to the translator, for the root port in its port number field; everything else goes on the wire.
  A driver that gives a full-speed hub's own address (TinyUSB) does not work with a full-speed hub on a two-port controller; Linux does.

The hub address alone would be enough for Linux, but not for TinyUSB with a full-speed hub on the root port.

### Hubs on the root port

A full-speed hub can be plugged into the root port, so the translator can have many devices to serve, not one.
A low-speed device behind that hub needs a preamble at full speed before each low-speed packet (USB 2.0 section 8.6.5).
UTMI+ and ULPI have a transceiver setting for this (`XcvrSelect` = 3, low-speed packets on a full-speed bus), in which the PHY sends the preamble.
The endpoint speed in the queue head (`EPS`) against the port's speed tells the translator when to use it, per transaction.
ULPI needs a Function Control write before and after each such transaction, which costs time but only for these devices.
How the TUSB1210 behaves in this setting is to be checked when the adapter is built.

### Transaction engine and link

The translator runs its transactions through the same request and result interface that the schedule engine uses, so what is behind that interface can differ:

- **One port:** the controller's own transaction engine and link, at the port's speed.
  They are free: with a full- or low-speed device on the only port, there is no high-speed traffic.
- **Two ports:** a second instance of the same transaction engine, for the translator.
  A 1023-byte full-speed isochronous packet can take 0.8 ms and an 8-byte low-speed one about 0.1 ms; on a shared engine they would stop the high-speed port, for more than six microframes in the first case.
  One translator serves both ports, one transaction at a time, because Linux budgets the root hub as a single TT.

So the transaction engine takes the speed as an input, and is not tied to one port.
Alternatives considered:

- **An engine of its own in every build** costs its logic in a one-port controller, where it would never run at the same time as the main one.
- **One shared engine in every build** fails with two ports, as above.

The speed changes these things in the engine and link:

| | High speed | Full speed | Low speed |
|---|---|---|---|
| Response timeout (USB 2.0 sections 7.1.18 and 7.1.19) | 736 to 816 bit times | 16 to 18 bit times: up to 90 cycles of `clk_usb_i` | 16 to 18 bit times: up to 720 cycles |
| Start of frame | SOF every 125 us | SOF every 1 ms | Keep-alive (EOP) every 1 ms |
| PING, NYET | Yes | No | No |
| Largest packet | 1024 bytes | 1023 bytes | 8 bytes |

The PHY's own delays are added to the timeouts.
The packet layer (PIDs, CRC5, CRC16) is the same at every speed.
UTMI+ and ULPI pace the bytes at full and low speed with the same handshake as at high speed, in the parallel modes; the serial mode is not used.

### Order on the port

The translator uses USB 2.0's order (section 11.14.2.3): the next pending periodic transaction first, and a control or bulk one if there is none and it fits in what is left of the 1 ms frame.

- **Think time:** the next transaction must start within 8 full-speed bit times (40 cycles of `clk_usb_i`), the value Linux assumes for the root hub when it budgets the frame.
- **Frame start:** the full-speed SOF goes out where the SOF's number changes, at the start of `FRINDEX` microframe 1, from the same frame timer (see [Link and frame timer](architecture.md#link-and-frame-timer)).
- **Suspend:** SOFs and keep-alives stop when the port is suspended.

### The periodic pipeline

Periodic transactions follow the microframe pipeline of USB 2.0 section 11.18:

- A start-split received in microframe X becomes pending at the start of X+1, and is dropped at the start of X+4 if it has not run.
  An interrupt transaction may not run into X+4 or past the end of the frame.
  A hub aborts one that does; here one that could is not started, and is tried again in the next microframe until it is dropped.
- The result of an interrupt transaction answers the first complete-split after its end, and is dropped at the start of X+5 if none came.
  A hub returns an IN packet that is still arriving at the end of a microframe in part (`MDATA`).
  Here the complete-split gets NYET and the next one all of it, which the schedule engine takes in the same way.
- An isochronous IN packet can be longer than a microframe, and is returned in parts of up to 188 bytes while it arrives, without the last two bytes that are there, which may be the CRC (`MDATA`).
  The part with the end of the packet has a `DATA0`.
- Isochronous OUT data comes in pieces of up to 188 bytes, one per microframe, while the packet is already on the wire.
  If a piece is missing, the packet ends there (see [errors](#errors)).
- An isochronous transaction must start before X+4, but may run longer.
  An IN starts only if the most that it can receive fits before the end of the frame, and an OUT if its first piece does.
  An OUT that is still running at the end of the frame is ended there.

Being inside the controller removes some of a hub's work: a split is never lost or corrupted on the way, so there are no retried start- or complete-splits to recognise and no search against a deadline.
A complete-split can still find no entry, and is then answered with NYET.

### Buffers

USB 2.0 section 11.19 gives these buffers for a hub's TT:

| Buffer | Data | State |
|---|---|---|
| Periodic start-splits (4 microframes of 16) | 752 bytes | 64 entries of 4 bytes |
| Periodic results (2 microframes of 16) | 376 bytes | 32 entries of 4 bytes |
| Control and bulk (2 transactions) | 128 bytes | 2 entries of 4 bytes |
| Total | 1256 bytes | 392 bytes |

The total is 1648 bytes.
`usb_ehci_tt` has a RAM of 6 KiB instead (three RAMB18 on the Genesys 2), in which each transaction has a fixed place:

- **Control and bulk:** 2 buffers of 64 bytes.
- **Interrupt:** 16 buffers of 64 bytes, each for one transaction from its start-split until its result is collected.
  Their state is in registers.
- **Isochronous:** 4 buffers of 1 KiB, each for the whole packet, which is there until its last piece is collected.
  If nobody collects it, the endpoint keeps its buffer for 4 microframes after the end of the packet or the last complete-split, and a fifth endpoint at the same time gets none.

The RAM is in `clk_usb_i`, apart from the packet buffer: a split's data is copied between a packet buffer slot and the translator, at most 188 bytes or 3.2 us.

Linux budgets the time of a frame, and spreads the start-splits over its microframes.
TinyUSB does neither, so more than 16 full- and low-speed interrupt endpoints due in one frame would overflow.
A start-split without room is dropped, and its complete-split answered with NYET, which the driver sees as an error.

### Polling for results

On a real bus, a complete-split takes wire time, which paces the asynchronous schedule while a hub's TT is busy.
Here the answer is immediate, so the schedule engine would read the same queue heads from memory without pause for the 50 us or more that a transaction takes.
After a walk of the whole asynchronous list in which every transaction got a NAK for want of a buffer or a NYET, the schedule engine therefore sleeps, as it does when the list is empty.
A result of the translator ends the sleep, and so do the next microframe and the end of `AsyncSleepCycles`.
`USBSTS.RECLAMATION` stays 1 in this sleep, as the list isn't empty.

### Errors

- **Control and bulk:** the translator runs a transaction that ends in a timeout, a CRC error or babble again, up to three times in all, and then reports STALL, as USB 2.0 section 11.17.1 asks of a hub's TT.
  A NAK or STALL from the device is reported as it is, without a retry.
- **Periodic:** no retry; an error in an interrupt or isochronous IN packet is reported as ERR.
  The error counter in the queue head does the rest for an interrupt endpoint, and an siTD ends with it.
- **An OUT packet that has to end early** ends with a wrong CRC.
  USB 2.0 section 11.18.6.1 asks for a bit-stuffing error, but the PHY does the bit stuffing itself, and a device drops the packet for either.
- **Clearing buffers:** a control or bulk buffer is freed when its result has been given to a complete-split.
  A driver can also abandon a transaction between its start- and complete-split (Linux when it unlinks a transfer), and will not send Clear-TT-Buffer to the root hub.
  A start-split therefore replaces a waiting transaction or a finished result for the same device address and endpoint (and direction, for bulk), and gets NAK while one is on the wire.
  A hub's TT must instead take such a start-split for a repeat whose ACK was lost, which cannot happen here.
  A finished result that no complete-split has collected within 8 frames is dropped.
- **Port events:** a disconnect, a port reset, disabling the port and `USBCMD.HCRESET` drop everything the translator holds for the port.
  Stopping the controller does not, so that a transfer goes on when software starts it again: a result waits, and does not age while no microframes are counted.
- **A complete-split without a start-split,** or whose result was dropped, gets a STALL for control and bulk, as from a hub (USB 2.0 section 11.17.2).

The 8 frames are a first choice, to be checked against how long a slow memory can hold up the asynchronous schedule: the limit must be longer than any delay of a live queue.

## Plan

The translator is built in steps, alongside the parts of the controller it depends on (see the [build plan](architecture.md#build-plan)):

1. **Design:** this document.
2. **Link layer:** full- and low-speed operation in the PHY adapter, the link, the frame timer, port control and the transaction engine, tested with full- and low-speed device models.
3. **Control and bulk:** with split transactions on the asynchronous schedule.
4. **Interrupt:** with split transactions on the periodic schedule.
5. **Isochronous:** with siTDs.

All of them are done, and tested only in simulation so far.

## Open questions

- The TUSB1210's behaviour with low-speed packets on a full-speed bus (`XcvrSelect` = 3), to be checked with the adapter.
- Whether the 8-frame limit on uncollected results suits Mocha's memory latency.
