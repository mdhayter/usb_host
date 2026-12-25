# Architecture

This document describes how `usb_ehci` is built: its layers, clock domains, data paths, the choices behind them and the plan for building it.
The [theory of operation](theory_of_operation.md) describes the block's behaviour as software and the rest of the chip see it; this document is for the people who write and review the RTL.
The integrated root-port transaction translator has [a document of its own](root_port_tt.md).

The block is not complete: `rtl/` runs control and bulk transfers on one port, with devices of every speed on the port and behind hubs, and interrupt transfers with the same devices.
The USB 2.0 test modes and the companion are still to come.
Its [starting point](#starting-point-the-imported-link-layer) was an imported link layer.
Where this document gives a size, a depth or a latency, it is an estimate to be confirmed by the design.

## Goals

- A USB 2.0 high-speed (480 Mbit/s) host controller that a standard EHCI 1.0 driver runs unchanged: Linux's `ehci-platform` (`generic-ehci`), TinyUSB's EHCI host and U-Boot's `ehci-generic`.
- Full- and low-speed devices on a root port served by an integrated root-port transaction translator, so that one controller serves every speed (see [root_port_tt.md](root_port_tt.md)).
- Full- and low-speed devices behind a high-speed hub served by split transactions, which every EHCI controller must support.
- As a build option for later, a companion controller, Pavona's OHCI host (`usb_ohci`), in place of the translator, through EHCI port routing.
- A comportable Pavona block: TL-UL device and host ports, the standard interrupt and alert registers, bus integrity, and documentation, testplan and checklist in Pavona's form, so that it can go upstream.
- A first target of the Digilent Genesys 2 FPGA board, with its TUSB1210 ULPI PHY, in two systems: Wren (a Pavona top with an Ibex) and Mocha (a CHERI CVA6 system).
- Other boards with other ULPI PHYs, the USB3300 first: the TUSB1210 is the target, not an assumption (see [other ULPI PHYs](#other-ulpi-phys)).
- An ASIC later: the PHY interface is UTMI+, which both a classic USB 2.0 PHY macro and an eUSB2 PHY macro present, so the choice of PHY waits for the process.

## Non-goals

These are left out of the first version; each is a field in the capability registers that says so.

- 64-bit addressing (`HCCPARAMS.ADDR64` is 0): data structures and buffers must be in the low 4 GiB.
- A programmable frame list size (`HCCPARAMS.PROG_FRAME_LIST` is 0): the frame list is always 1024 entries.
- Asynchronous schedule park mode (`HCCPARAMS.ASYNC_PARK` is 0).
- EHCI optional features: port indicators (control of amber/green LED on each port), the debug port (USB 2.0 debug device for PCs in PCI capability) and extended capabilities (only used for legacy BIOS hand-off).
- The EHCI 1.1 addendum features: link power management (LPM), per-port change events, and the prefetch hints.
- USB 3: a later generation would use xHCI.
  The layers below the front end are meant to carry over (see [layers](#layers)).

These are also left out of the first version, with no capability field to say so:

- High-bandwidth isochronous and interrupt endpoints (`Mult` 2 or 3, up to three packets in one microframe): the controller runs one packet per microframe for each iTD transaction or periodic QH (see [packet buffers](#packet-buffers-and-turnaround)).
  An iTD transaction or periodic QH with `Mult` above 1 gets that one packet and its Transaction Error status bit (`XactErr`) set, so the driver sees the shortfall; the queue is not halted.
- With `Companion`, PHYs without the full- and low-speed serial mode (see [routing to the companion](#port-control-and-routing)).
- More than two ports: `NumPorts` is 1 or 2, though the registers have room for eight (`MaxPorts`).

## Layers

The controller is a stack of layers, each with a narrow interface to the next.
The bottom four do not depend on EHCI, so that a later xHCI front end can reuse them, and so do their testbenches and device models.

```mermaid
flowchart TD
  regs["Register block (reggen: comportable registers and EHCI registers)"]
  sched["Schedule engine (periodic and asynchronous walkers, qTD overlay, iTD and siTD)"]
  dma["DMA engine (TL-UL host, or AXI4 for Mocha)"]
  xact["Transaction engine (tokens, data, handshakes, splits, CRC, timeouts)"]
  tt["Root-port transaction translator (splits to the root hub, run at full or low speed)"]
  buf["Packet buffers (dual-clock)"]
  port["Port control (connect, reset and chirp, suspend, resume, routing)"]
  link["Link (UTMI+ client, transmit arbiter, frame timer)"]
  phy["PHY adapter (ULPI, at the chip level; or a UTMI+ macro)"]
  regs --> sched
  sched --> dma
  sched --> tt
  tt --> xact
  dma <--> buf
  xact <--> buf
  regs --> port
  xact --> link
  port --> link
  link --> phy
```

| Layer | Clock | What it does | EHCI-specific |
|-------|-------|--------------|---------------|
| Register block | `clk_i` | The registers in `usb_ehci.hjson`, generated by reggen; `USBCMD`, `FRINDEX` and `PORTSC` are `hwext` so the layers below implement them | Yes |
| Schedule engine | `clk_i` | Walks the periodic frame list and the asynchronous list, reads and writes back QHs, qTDs, iTDs and siTDs, and turns each into transaction requests | Yes |
| DMA engine | `clk_i` | Reads and writes memory in bursts of up to 64 bytes, through the TL-UL host port or an AXI4 back-end: descriptors for the schedule engine, packet data to and from the packet buffers | No |
| Transaction engine | `clk_usb_i` | Runs one transaction: token, optional data, handshake, with start- and complete-split, PING, CRC5 and CRC16 and the turnaround timeout | No |
| Root-port transaction translator | `clk_usb_i` | Runs the split transactions addressed to the root hub as full- or low-speed transactions on the root port (see [root_port_tt.md](root_port_tt.md)) | No |
| Packet buffers | both | Hold OUT data before it is sent and IN data before it is written to memory | No |
| Port control | `clk_usb_i` | Per port: power, connect and disconnect, reset with the high-speed detection handshake, suspend and resume, test modes, the speed of the device, and with `Companion` routing to the companion | Partly (`PORTSC`) |
| Link | `clk_usb_i` | The UTMI+ client: sends and receives packets, shares the transmit side between SOF, chirp and transactions, and keeps the frame and microframe timer | No |
| PHY adapter | `clk_usb_i` | Converts UTMI+ to ULPI for an external PHY (`usb_ehci_ulpi`, instantiated at the chip level), or nothing with a UTMI+ PHY macro | No |

## Clock domains

There are two clocks, and each port's PHY has its own clock.

- `clk_i`, the bus clock (50 MHz in Wren and Mocha today): the register block, the schedule engine and the DMA engine.
  The schedule engine works at the speed of memory, so it belongs with the bus.
- `clk_usb_i`, 60 MHz from the PHY: everything that keeps USB time.
  UTMI+ in 8-bit mode and ULPI both run at 60 MHz, one byte per cycle, which is exactly 480 Mbit/s.
  The PHY may stop this clock while it is in reset or suspended, so the bus side must not wait on it: `STATUS.USB_ACTIVE` tells software when it runs.
  To the block it is only an input with asynchronous crossings to `clk_i`, so where it comes from (a ULPI PHY on a board, or a PHY macro on an ASIC) is the chip level's concern.

**Port clocks.**
Each port's PHY drives its own 60 MHz clock, and the ports' UTMI+ interfaces are each in their own PHY's clock.
In this version `clk_usb_i` is the first port's PHY clock (port 1, index 0), and the controller's USB side (transaction engine, frame timer, packet buffer's USB port) runs on it.
A second port's UTMI+ interface crosses from its own PHY clock to `clk_usb_i` through a small asynchronous FIFO in each direction at the port's boundary.
The two clocks are both 60 MHz within the PHYs' tolerance, so a few entries absorb the drift over a maximum-size packet, and UTMI+'s `TxReady` handshake paces transmit.
The second port's clock input is added with the second port.
While the first port's PHY clock is stopped (in reset, suspended or unpowered), no port can run; a later version could take `clk_usb_i` from a local 60 MHz source instead.

The crossings are:

| Crossing | Direction | How |
|----------|-----------|-----|
| Transaction requests | `clk_i` to `clk_usb_i` | An asynchronous FIFO (`prim_fifo_async`) of request descriptors: kind, address, endpoint, length, toggle, split fields, buffer slot and the microframe it is for |
| Transaction results | `clk_usb_i` to `clk_i` | An asynchronous FIFO of results: handshake or data PID, bytes received, error flags, split state |
| Packet data | both | Dual-clock RAM (`prim_ram_2p_async_adv`): the bus side writes OUT data and reads IN data, the USB side the reverse |
| Timer and port state | `clk_usb_i` to `clk_i` | One handshake (`usb_ehci_state_sync`, on `prim_sync_reqack_data`) whenever something changes: `FRINDEX`, whether the timer runs, each port's status, and the pulses for a new microframe and a connect change, so that what changed together arrives together |
| Commands | `clk_i` to `clk_usb_i` | The same in the other direction: `USBCMD.RS`, a write of `FRINDEX` (before the timer starts), port power and port reset |
| Resets | both | `usb_ehci_reset`, see below |

**Resets.**
`USBCMD.HCRESET` resets the bus side's engines and the whole USB side, always together, since the two share FIFOs and handshakes.
`usb_ehci_reset` first lets a DMA burst that has begun finish, then holds both in reset for 16 cycles of `clk_i`, and releases the USB side 16 cycles before the bus side.
It does the same when `rst_usb_ni` resets the USB side from outside, as when the PHY is lost, and then keeps the bus side in reset until `clk_usb_i` is back.
`HCRESET` ends even if that clock stands still.
Software sees the loss of the PHY as `HCHALTED` with `RS` still 1.

Ratios: the bus side must move a high-speed packet's data within its microframe budget, so `clk_i` must be at least 30 MHz with a 32-bit TL-UL bus (twice the 60 Mbyte/s of high speed, to leave room for descriptors).
The design does not depend on the ratio otherwise.

## Register block

The registers are described in [`usb_ehci.hjson`](../data/usb_ehci.hjson) and documented in [registers.md](registers.md).
There is one TL-UL device port with two regions:

- At 0x0, Pavona's standard registers (`INTR_STATE`, `INTR_ENABLE`, `INTR_TEST`, `ALERT_TEST`) and the block's own (`STATUS`, `BUILD_CONFIG`, `DMA_ERR_ADDR`, and the PHY registers `PHY_STATUS`, `PHY_CTRL` and `PHY_ACC_<n>`).
- At 0x1000, the EHCI registers at their EHCI offsets: the capability registers, then the operational registers at `CAPLENGTH` = 0x20.
  An EHCI driver is given the block's base + 0x1000 as the controller's base.

The EHCI registers are generated by reggen like any other, rather than placed in a window as `usb_ohci` does for its external controller, because this controller is ours: the generated registers get Pavona's documentation, C headers and DV CSR tests for free.
Registers whose fields the controller changes in ways reggen cannot express are `hwext` with write strobes (`hwqe`): `USBCMD` (`HCRESET` and `IAAD` clear themselves), `FRINDEX` (counts in `clk_usb_i`) and `PORTSC` (most fields follow the port's state machine).
`USBSTS` is an ordinary `rw1c` register with hardware set.

The EHCI interrupt is a Pavona status interrupt: `INTR_STATE.EHCI` follows (`USBSTS` and `USBINTR`) after the interrupt threshold, and is cleared by clearing the `USBSTS` bits.
EHCI's interrupt threshold (`USBCMD.ITC`) delays `USBINT`, `USBERRINT` and `IAA` to the end of a microframe count (EHCI sections 4.15.1 and 4.15.2.3); the other interrupts are immediate.
The `USBSTS` bits themselves are set only then, so software that polls sees them when the interrupt would come.
When the controller halts, no microframe ends any more, and what waits is shown at once.

Two modules hold what the generated registers don't do: `usb_ehci_regs` has the behaviour of the operational registers, and `usb_ehci_core` joins the registers to the rest of the controller.
`usb_ehci` is the core with its DMA on TL-UL, and `usb_ehci_axi` the one with it on AXI4.

`PORTSC` has room for eight ports (`MaxPorts`), because the root-port transaction translator puts `USBMODE` where the ninth `PORTSC` would be, as the controllers that introduced it do.

## EHCI concepts

This section explains the EHCI terms the rest of this document uses.
The section numbers are those of the [Enhanced Host Controller Interface Specification for Universal Serial Bus, revision 1.0](https://www.intel.com/content/dam/www/public/us/en/documents/technical-specifications/ehci-specification-for-usb.pdf) (Intel, 2002).
Terms that come from USB itself cite the [Universal Serial Bus Specification, revision 2.0](https://www.usb.org/document-library/usb-20-specification) as "USB 2.0".

### Time

- **Frame (USB 2.0 sections 5.3.3 and 8.4.3):** 1 ms, the unit of time of full- and low-speed USB.
  A full-speed bus carries a start-of-frame (SOF) packet with an 11-bit frame number every frame.
  Periodic transfers may use at most 90% of a full-speed frame (USB 2.0 section 5.6.4).
- **Microframe (USB 2.0 section 5.3.3, EHCI section 4.5):** 125 µs, one eighth of a frame, the unit of time of high-speed USB.
  A high-speed bus carries an SOF every microframe; the eight SOFs of a frame have the same frame number.
  USB 2.0 lets periodic (isochronous and interrupt) transfers use at most 80% of a microframe, so the rest is always left for control and bulk (USB 2.0 section 5.6.4).
- **`FRINDEX` (section 2.3.4):** the controller's microframe counter.
  Bits [2:0] are the microframe within the frame, bits [13:3] the frame number, which SOFs carry from one microframe later, and bits [12:3] index the periodic frame list (bits [11:3] or [10:3] for the smaller lists).

### Schedules

- **Periodic frame list (sections 3.1 and 2.3.6):** an array in memory of 1024 link pointers (or 512 or 256, by `USBCMD` Frame List Size), one per frame, at `PERIODICLISTBASE`.
  Each entry points to the first element of that frame's periodic schedule.
- **Periodic schedule (sections 4.6 and 4.10.7):** the lists of iTDs, siTDs, QHs and FSTNs reached from the frame list, for isochronous and interrupt transfers.
  The lists of different frames join into a tree: an interrupt QH polled every eighth frame is in every eighth entry's list, QHs with shorter intervals sit further down where those lists merge, and each QH is in memory once.
  The engine walks the current frame's list once per microframe.
- **Asynchronous schedule (section 4.8):** a circular list of QHs at `ASYNCLISTADDR`, for control and bulk transfers.
  The engine walks it round-robin in whatever time the periodic schedule leaves in each microframe.
- **Link pointer (sections 3.1 and 3.3.1):** the 32-bit pointer that chains elements.
  It holds a 32-byte-aligned address, a type field (`Typ`: iTD, QH, siTD or FSTN) so the engine knows what it will read, and a terminate bit (`T`) that ends the list.
- **Reclamation (sections 4.8.3 and 4.8.6):** the rule that stops the asynchronous walk when it has nothing to do.
  One QH in the ring has its head-of-reclamation-list bit (`H`) set; if the engine comes back to it with no transaction done since it last passed it (`USBSTS.Reclamation` still 0), it stops until the next microframe instead of spinning on the ring.

### Elements

- **Queue head, QH (section 3.6):** the controller's view of one endpoint, used in both schedules.
  It holds the endpoint's address, number, speed and maximum packet size, the hub address and port for split transactions, the microframe masks, the pointer to the current qTD, and the overlay.
  Each QH carries a queue of qTDs: software appends transfers to it while the controller works through them in order.
- **Queue element transfer descriptor, qTD (section 3.5):** one piece of a transfer on a QH: a direction (`PID`), a byte count of up to 20 KiB in five buffer page pointers, and a status.
  A control transfer is three qTDs (setup, data, status); a large bulk transfer is a chain of them.
  Its interrupt-on-complete bit (`IOC`) asks for `USBSTS.USBINT` when it finishes.
- **Overlay (sections 3.6.3 and 4.10.2):** the copy of the current qTD's working fields kept in the QH.
  The engine works on the overlay and writes it back, and copies the status, bytes left and data toggle into the qTD when the qTD completes, so software sees progress in both places.
- **Isochronous transfer descriptor, iTD (section 3.3):** one frame of a high-speed isochronous endpoint.
  It has eight transaction records, one per microframe, each with its own length, buffer offset, status and `IOC`, and seven buffer page pointers shared by the eight.
  iTDs are not queued: each frame list entry links that frame's iTDs directly.
- **Split-transaction isochronous transfer descriptor, siTD (section 3.4):** one frame of a full-speed isochronous endpoint behind a high-speed hub.
  It carries the hub address and port, the start and complete masks for its splits, a byte count and status, and a back pointer for transfers whose complete-splits run into the next frame.
- **Frame span traversal node, FSTN (sections 3.7 and 4.12.2.2):** a pair of links (normal and back) placed in the periodic list.
  A split interrupt transaction started late in a frame has complete-splits in microframes 0 and 1 of the next frame.
  In those microframes a "save place" FSTN sends the engine back into the previous frame's list to run only those complete-splits, and a "restore" FSTN (back pointer terminated) returns it to the current frame's list.

### Transactions

- **Transaction translator, TT (USB 2.0 sections 5.10 and 11.14):** the part of a high-speed hub that runs full- and low-speed transactions on its downstream ports for a high-speed host.
  The host talks to it only in high-speed split transactions.
  The root-port TT puts one in this controller's own ports (see [Root-port transaction translator](#root-port-transaction-translator)).
- **Split transaction (sections 4.12.1 to 4.12.3):** a full- or low-speed transaction sent through a TT in two halves.
  The start-split (`SSPLIT`) hands the TT the token and any OUT data; the complete-split (`CSPLIT`) collects the result, IN data or handshake, one or more microframes later.
  Control and bulk splits are in the asynchronous schedule and retry the complete-split until the TT has an answer; periodic splits are timed by the masks.
- **S-mask and C-mask (section 3.6.2):** two 8-bit fields of a QH or siTD, one bit per microframe of a frame.
  A QH in the periodic schedule runs its transaction in the microframes set in the start mask (`S-mask`); a split one sends its complete-splits in the microframes set in the complete mask (`C-mask`).
  A QH with `S-mask` 0 is an asynchronous QH.
- **High-bandwidth, `Mult` (sections 3.3 and 3.6.2):** a high-speed periodic endpoint may move up to three packets in one microframe.
  `Mult` in the iTD or QH gives the number.
- **Data toggle (sections 3.5.3, 3.6.2 and 4.10.2):** USB's one-bit sequence number for data packets (`DATA0`, `DATA1`), which lets the receiver drop a repeated packet after a lost handshake.
  The QH's data toggle control bit (`DTC`) says whether the toggle comes from each qTD (control transfers) or is kept in the QH across qTDs (bulk and interrupt).
- **Short packet and alternate next qTD (sections 3.5.2, 4.10.3 and 4.15.1.3):** an IN packet shorter than the maximum packet size ends a transfer early.
  The engine then follows the qTD's alternate next qTD pointer instead of its next qTD pointer, so software can send a short read straight to the transfer's status stage or to the next transfer.
- **NAK counter (section 4.9):** an asynchronous QH's NAK (not ready) handshakes, and NYETs to complete-splits, count down its `NakCnt` from the QH's reload value (`RL`); `RL` = 0 turns the counter off.
  At zero, the engine skips the QH, so a device that keeps saying NAK does not take all the bandwidth.
  The counters reload on the first pass round the list after an asynchronous start event: the move from the periodic to the asynchronous schedule in each microframe, or a restart after the walk has slept (sections 4.8.4 and 4.8.5).
- **PING and NYET (section 4.11):** high-speed flow control for control and bulk OUT endpoints, not used for split transactions.
  NYET means the device took the packet but may not have room for the next; NAK means it took nothing.
  After either, or a missed handshake, the engine sends PING tokens, which carry no data, until the device answers ACK, and only then sends the next data packet.
  The ping state bit in the QH's status keeps this between microframes.
- **Error counter, `CERR` (sections 3.5.3, 4.10.3 and 4.15.1.1):** a 2-bit count of retries left, normally 3.
  Each transaction error (timeout, CRC, bad PID) counts it down and the transaction is retried; at zero the qTD gets the error status and the QH halts (`Halted`), stopping the queue until software clears it.
  A STALL handshake halts the queue at once.

### Software interaction

- **Async advance doorbell (sections 4.8.2 and 4.15.2.3):** software that removes a QH from the asynchronous list cannot free it while the engine may still hold its address.
  It sets `USBCMD.IAAD` and waits for `USBSTS.IAA`, which the engine sets when no pointer read before the doorbell is still in use.
- **Interrupt threshold (sections 2.3.1 and 4.15):** `USBCMD.ITC` delays completion and error interrupts to a microframe count, from 1 to 64, so a burst of completions makes one interrupt.
- **Companion controllers and port routing (section 4.2):** EHCI handles only high-speed devices.
  At reset of a port, if the device is not high-speed, software sets `PORTSC.PO` (port owner) and the port is handed to a companion full-speed controller, here `usb_ohci`.
  `CONFIGFLAG` set to 0 gives every port to the companions, as before an EHCI driver loads.

## Schedule engine

The schedule engine implements EHCI 1.0 chapter 4.
It runs only while `USBCMD.RS` is 1.

### Microframe structure

At the start of each microframe (signalled from the frame timer in `clk_usb_i`), the engine:

1. Reads the frame list entry at `PERIODICLISTBASE` + 4 × `FRINDEX[12:3]` (in every microframe, as software may have changed it).
2. Walks the periodic list from it: iTDs, siTDs, QHs and FSTNs, in list order, and for each element active in this microframe (by its microframe masks) runs its transaction.
3. After the periodic list ends, walks the asynchronous list from `ASYNCLISTADDR` round-robin, until the next microframe begins or the list has been walked once with nothing to do (the reclamation rule, EHCI section 4.8.3).

A periodic transaction runs in its own microframe or not at all.
Its request has the microframe's number, and the USB side refuses it in another one, because it knows the time exactly and the engine only after a few cycles.
A walk that the next microframe overtakes ends there, so a list that never ends can't stop the controller, and the asynchronous schedule can still be turned off beside it.
For interrupt transfers the walk of a microframe can be in that microframe itself, as they may come anywhere in it.
The engine reads an iTD or siTD in its own microframe.
How far ahead a later version may fetch them is the parameter `IsoLead` (1 to 7 microframes, default 1), which `HCCPARAMS.IST` reports: software must not change an isochronous descriptor for a microframe less than `IsoLead` microframes ahead.
A system whose memory is slow to answer the descriptor reads sets it higher; it is a parameter, not a fixed value, because the right lead depends on the system's memory, not on this block.

### Elements

- **Queue heads and qTDs (section 4.10):** the engine fetches the QH, works on its overlay, and advances to the next qTD when one completes, writing back the overlay and the completed qTD's status, bytes left and data toggle.
  Short packets follow the alternate next qTD pointer.
  NAKs count down the NAK counter (`NakCnt`, reloaded from `RL`); high-speed OUT endpoints use PING after NYET or NAK.
  The error counter (`CERR`) counts down on transaction errors and halts the queue at zero.
- **Interrupt QHs (section 4.12):** QHs in the periodic list run in the microframes of their start mask (`S-mask`); split ones run their complete-splits in the microframes of their complete mask (`C-mask`).
- **iTDs (section 4.7):** high-speed isochronous, up to eight transactions per frame, each of one packet in its microframe (high-bandwidth, `Mult` above 1, is not supported), with per-transaction length and status written back.
  The status is written after the data is in memory.
  A transaction that didn't get its time keeps its Active bit, by which the driver sees it.
  A failed one is not tried again; it has `XactErr` or Babble set, sets `USBERRINT`, and for an IN has a length of 0.
- **siTDs (section 4.12.3):** full-speed isochronous through a hub's transaction translator, with start- and complete-splits by microframe mask.
  - An OUT is sent in start-splits of up to 188 bytes, marked from `TP` and `T-count`.
    An IN's parts go to memory as they come, and the last one ends the siTD.
  - A complete-split without a valid answer is sent again at once, up to two times and only in its microframe.
    `XactErr` is written only if all of them failed, as Linux takes the data for lost with it.
  - A complete-split that was left out is seen at the next one, and ends the siTD with the Missed Micro-frame bit.
  - **Back pointer:** in microframes 0 and 1 the engine runs the complete-split of the siTD before.
    If that one lacks a complete-split of microframe 7 or 0, it ends with the Missed Micro-frame bit even when it has none in this microframe.
    By the letter of EHCI section 4.12.3.3.2.1 it would stay active then, and the siTD in the list would never send its start-split.
    If that one has ended, the engine reads the siTD in the list again rather than keep it, as nothing has changed it, and gives it back its first state.
- **FSTNs (section 4.12.2.2):** used only to save the place in a frame's periodic list for split interrupt transactions that span a frame boundary.
  Linux's EHCI driver does not create them.
- **The async advance doorbell (section 4.8.2):** `USBCMD.IAAD` asks the engine to tell software when it no longer holds a pointer to any QH it read before the doorbell.
  The engine answers, and `USBSTS.IAA` follows, when it has read the head of the list (the queue head with `H` set) after the doorbell: the head stays in the list, so no pointer to a removed queue head is left.

### The engine

`usb_ehci_walk` is one engine for both schedules, because they have the same queue heads, and never run at the same time.
It works on one queue head at a time: it reads the queue head, loads the next qTD if the last one is complete, runs one transaction, writes back the overlay, and follows the pointer to the next queue head.

- **One transaction for each queue head in each pass,** as EHCI section 4.10.3.2 asks of a controller without park mode.
- **Periodic first:** when a microframe begins, the engine ends the transaction that it has begun, walks the periodic list, and then goes on with the asynchronous queue head where it was.
- **Interrupt queue heads** have no PING and no NAK counter, and move on to the next qTD only in a microframe of their S-mask.
- **Memory changes only after a transaction.**
  The overlay is written first and the completed qTD's token last, so software that sees the token finds everything else in place.
- **A transaction that doesn't fit before the next SOF** is offered again in the next microframe, with its payload still in the slot.
- **Errors (EHCI section 4.15.1):** no answer, a broken one, or one that doesn't belong to the token is a transaction error.
  It counts down `CERR`, and the queue halts when that reaches 0; a `CERR` of 0 from the start means no limit, and a success sets the count back to 3.
  A STALL halts the queue at once, and so does babble, which is a packet longer than the endpoint's packet size or than the bytes left.
  An IN with the wrong data toggle is one that the controller has already, so it is dropped.
- **Interrupts** are reported after the write-backs they are about.
- **Reclamation (section 4.8.3):** a pass from the head of the list to the head again without any transaction ends the walk.
  The engine then sleeps for `AsyncSleepCycles` cycles, 10 us by default, or until the next microframe, whichever comes first, and starts again.
- **NAKs (section 4.9):** each NAK counts down `NakCnt`, and at 0 the queue head is passed over until the counters are loaded from `RL` again, in the first full pass after a microframe or a sleep.
  They also start from `RL` again whenever the transfer goes on, which EHCI recommends only for a NYET.
- **PING (section 4.11):** after a NAK, a NYET or an error for an OUT, the engine asks with a PING, for which it fetches no payload, before it sends the next one.
- **Split transactions (section 4.12.1):** a full- or low-speed queue head is behind a hub, and has a start-split and then complete-splits until the hub's translator has the result, each as a transaction of its own.
  `usb_ehci_qtd` keeps the state between them in the overlay.
  A complete-split that fails is sent again at once, because the translator may drop the result when it gets another start-split.
  Only the periodic schedule goes before that, and without a limit on errors (`CERR` = 0) the other queue heads too, so that a device that is gone can't hold up the list.
- **Interrupt split transactions (section 4.12.2):** the start-split runs in the microframe of the S-mask, and the complete-splits in those of the C-mask until one has the last data or an answer.
  - The overlay has the complete-splits that ran (`C-prog-mask`), the frame of the next (`FrameTag`) and the bytes so far (`S-bytes`).
  - A complete-split that was left out, because the controller was late, halts an IN, whose data may be lost, and starts an OUT again, both with the Missed Micro-frame bit set.
  - A failed complete-split is sent again at once. If the microframe has no time for it, an IN halts and an OUT starts again.
  - `I` in the queue head stops it before its next start-split, so that software can change the masks.
- **FSTNs (section 4.12.2.2):** in microframes 0 and 1 the engine follows the back pointer of the first FSTN that has one, and keeps the normal pointer.
  On that way it runs only complete-splits, and none in a microframe of the queue head's S-mask.
  The next FSTN without a back pointer brings it back to the pointer it kept; one with a back pointer is passed.
- **Payload moves beside the transactions.**
  An IN's packet goes to memory while the engine writes back the overlay and runs the next transaction, and while an OUT's packet is on the wire the engine fetches the next one of its qTD.
  - A qTD is written back as complete, or halted, only after all its data is in memory, and a doorbell is answered only then too.
  - A packet fetched ahead is dropped when its qTD ends, when a doorbell is answered and when the schedule stops, because software may change the data after that.
  - Descriptors go before payload on the DMA port, burst by burst (`usb_ehci_dma_arb`).
- **Throughput:** `dv/usb_ehci_tb.sv` measures about 37 Mbyte/s for bulk OUT and 32 Mbyte/s for bulk IN, with three queue heads in the list and a 50 MHz TL-UL memory that answers after 5 to 10 cycles.
  High speed allows about 53 Mbyte/s; what is left is mostly the reads of the queue heads between two transactions, which nothing overlaps.
- **Isochronous packets in a microframe:** nothing overlaps a transaction of an iTD either: its descriptor, payload and status take their time before and after it.
  Measured in the same test, against what Linux would put into the 100 us of a microframe that it uses for periodic transfers:

  | bytes in a packet | the engine | Linux at most |
  |---|---|---|
  | 1024 | 4 | 4 |
  | 512 | 7 | 9 |
  | 256 | 12 | 17 |
  | 128 | 20 | 31 |
  | 64 | 29 | 52 |

  Only many isochronous endpoints with small packets reach this limit; what doesn't fit is left out, and stays Active.

### Caching

The engine keeps only the current QH and qTD of each queue it is working on, and no state across microframes beyond what EHCI allows (the overlay is written back).
This keeps it small and makes software's changes take effect in the time EHCI requires.
If profiling shows the descriptor reads limit throughput, a small cache of the next qTD of the current QH is the first improvement.

## DMA engine

- **Requests:** descriptor reads and write-backs from the schedule engine (16 to 64 bytes each), and data between memory and the packet buffers, split at 4 KiB page boundaries as EHCI's buffer pointers require.
  Inside the block they are bursts of 1 to 16 words: an address, a length, and a stream of words in each direction, with responses in order.
  Each word of a read is answered, and a write as a whole.
- **A burst that is accepted is finished,** whatever happens to the controller, so that a reset by `USBCMD.HCRESET` can't break off an access on the bus: the back-end is not part of what it resets, and reports when it has nothing left.
- **Data** (`usb_ehci_mover`): a packet's payload may start at any byte of memory, and starts at byte 0 of its slot, so the mover shifts it on the way.
  Its bursts end at multiples of 64 bytes, and it sends the next one without waiting for the answer to the last.
- **Descriptors** (`usb_ehci_desc`): one burst for each, or for the part of it that is written back.
- **Two bus back-ends,** chosen by the design, behind the same burst interface:
  - **TL-UL host port `dma`** (the comportable `usb_ehci`, for Pavona tops), `usb_ehci_dma_tlul`: through `tlul_adapter_host`, with bus integrity on requests and checked on responses, 32 bits wide as Pavona's crossbar is.
    TL-UL has no bursts, so each burst becomes single 32-bit accesses, also from more than one burst at a time, and throughput is about outstanding requests × 4 bytes ÷ memory latency: keeping up with back-to-back bulk (about 53 Mbyte/s) needs about 13 outstanding reads at 1 us latency, and 4 at 300 ns.
    The depth is the parameter `DmaMaxReqs` (default 4), set by each top for its memory's latency.
  - **AXI4 manager** (`usb_ehci_dma_axi`, for Mocha, whose memory is on AXI): plain AXI4 ports with width parameters, as SpinalHDL's AXI4 OHCI netlist has, so a chip level adapts them to its own AXI types.
    A burst is one AXI4 burst, so one outstanding 64-byte burst at 1 us latency already moves about 64 Mbyte/s.
    It is 64 bits wide by default, the width of Mocha's OHCI netlist, so the two can share a port without a width converter (see [Mocha](#mocha)).
    It has one AXI4 burst in flight, since AXI4 keeps no order between a write and the read after it, and splits a burst that crosses a page of 4 KiB, which AXI4 forbids.
    It is tested in this repository with an AXI4 memory model that checks these rules.
  The block's top level for the AXI4 case is `usb_ehci_axi`, a variant of `usb_ehci` with the AXI4 manager in place of the TL-UL host port; its register port is TL-UL in both.
- **Errors:** an error response (TL-UL `d_error`, AXI4 `SLVERR` or `DECERR`) sets `USBSTS.HSE`, records the address in `DMA_ERR_ADDR` and halts the controller, as EHCI section 4.15.2.4 asks.
  A TL-UL integrity error on a response also raises the fatal alert.
- **Memory the controller may reach:** only what holds EHCI data structures and buffers.
  In a Pavona top, the crossbar should connect the `dma` port only to the memories software uses for them, as Wren does for `usb_ohci`.
- **CHERI (Mocha):** DMA has no capabilities.
  Its writes clear the tags of the words they write, through Mocha's tag controller, so the controller cannot forge a capability.
  A capability-checked DMA path is a possible later research item and does not change the layers above.

## Packet buffers and turnaround

A high-speed host cannot wait for memory in the middle of a transaction:

- An OUT data packet must be sent byte after byte once it starts, so the whole packet (up to 512 bytes for bulk, 1024 for isochronous and interrupt) is in the buffer before the token is sent.
- An IN data packet arrives at 60 Mbyte/s and must be acknowledged within the bus turnaround time (at most 192 bit times, USB 2.0 section 7.1.18.2), so it goes into the buffer and the ACK is sent from the USB side; the data is written to memory afterwards.

The packet buffer is one dual-clock RAM shared by all the ports, since the one transaction engine runs one transaction at a time and USB 2.0 is half-duplex.
One RAM port is in `clk_usb_i`, for the wire; the other is in `clk_i`, for DMA.

- **Slots:** `NumSlots` slots of 1024 bytes each, enough for any packet the controller sends or receives (64 bytes for control, 512 for high-speed bulk, up to 1024 for high-speed interrupt and isochronous).
  The default is 4 slots, 4 KiB: one RAMB36 on the Genesys 2.
  `NumSlots` may be 2 to 8: the asynchronous schedule never holds more than 3: the one of the transaction, one on its way to memory, and one fetched ahead.
- **A shared pool:** any slot serves either direction, taken from a free list when the schedule engine queues a transaction and returned when its data has gone to memory (IN) or on the wire (OUT).
  A disk read can then use all the slots for IN data, and a write all of them for OUT, where a fixed split would leave half of them idle.
- **Double buffering:** with two or more slots in use in one direction, one packet is on the wire while the next moves between the buffer and memory.
  Back-to-back 512-byte bulk packets take about 9.6 us each (13 per microframe), so DMA must sustain about 53 Mbyte/s to keep the wire busy.
- **Never a correctness problem:** the scheduler starts a transaction only when its slot is ready (OUT data in the buffer, or a free slot for IN data), so too few slots, or slow memory, cost throughput but never a protocol error.

Slots of 512 bytes, with a larger packet taking two adjacent slots, or a variable-size ring per direction would use the RAM better for small packets.
They need a more complex allocator, and small packets are limited by descriptor fetches rather than by buffer space, so fixed 1024-byte slots are used.

## Transaction engine

The transaction engine (`usb_ehci_xact`) runs one transaction at a time, at any speed: SETUP, OUT, IN or PING, optionally preceded by a start- or complete-split token (`SSPLIT`, `CSPLIT`).
It does not need the high-bandwidth PID sequences (DATA2, DATA1, MDATA), since high-bandwidth endpoints are not supported.
It generates CRC5 and CRC16, checks received CRC16, applies the turnaround timeout of the port's speed and reports the handshake or data PID.

- **Request:** the kind, address, endpoint, data toggle, length, packet buffer slot and split token (`xact_req_t`), with a valid and ready handshake.
- **Result:** the device's PID, the bytes received, and flags for what went wrong (`xact_rsp_t`).
  What it means for the schedule is for the engine that asked.
- **Fit before the SOF:** a transaction starts only if it must end before the port's next SOF, from its length, the bit-stuffing worst case (USB 2.0 section 5.11.3), the latest answer, and `time_left` of the frame timer.
  One that does not fit is returned at once as not attempted, and the schedule engine tries it again in a later microframe (asynchronous) or reports it as missed (periodic, per EHCI's rules for each element).
- **Payload that is still coming:** an isochronous OUT at full speed can start with the first part of its payload, for the root-port translator.
  If the next part is late, or the frame ends, the packet ends there with a wrong CRC, and the device drops it.
- **Low-speed device behind a full-speed hub:** the request says so, and the link then uses the PHY's `XcvrSelect` 3 for the transaction, but not for the SOFs.

The order within a microframe is the schedule engine's, which asks for one transaction at a time.
A periodic request says which microframe it is for, and is returned as not attempted in any other.

## Link and frame timer

The link (`usb_ehci_link`) is the client side of UTMI+ for one port: it sends a packet as a sequence of bytes with the PID first, and receives packets with their status.
It shares the transmitter between the chirp, the SOF generator and the transaction engine, at packet boundaries only, in that order of priority.

- **Gaps:** the link keeps the time between packets that USB 2.0 asks for (section 7.1.18), from what it sees on the line: high speed after its own packet and after a received one, full speed, and low speed, also for low-speed packets on a full-speed bus.
- **The end of a packet** at full and low speed is the SE0 and the idle state after it, on `LineState`; at high speed it is a fixed time after the last byte.
  A line that doesn't get there within 4096 cycles, or is not idle when a packet should start, aborts the packet, so a device that is unplugged can't hold up its source.
- **Received while sending:** a PHY may return the packet that it sends; the link drops what comes in then.

The frame timer counts microframes (7500 `clk_usb_i` cycles each), generates the SOF token at the start of each one, and gives the scheduler the time left before the port's next SOF.
The frame number in the SOF is not `FRINDEX[13:3]`: it follows it one microframe later, when `FRINDEX[2:0]` goes from 0 to 1 (EHCI sections 2.3.4 and 4.5), so a frame on the bus starts at `FRINDEX` microframe 1.
It runs whenever the controller runs, so `FRINDEX` advances only then, as EHCI requires.
On a port with a full-speed device it sends a full-speed SOF once per frame, where the frame number changes, and with a low-speed device the keep-alive (an EOP), in place of the microframe SOFs.

The first version supports one or two ports (`NumPorts`); the registers have room for eight (`MaxPorts`), so more ports need no change to the register map.
With two ports, each has its own link, PHY interface and frame timer phase, and they share one transaction engine and one packet buffer.
EHCI's descriptors do not say which port a device is on, so each transaction goes out on every enabled high-speed port at the same time (EHCI section 1.2.3), and the device addressed answers on its own port.
The ports therefore share the bandwidth of one bus.
The root-port transaction translator then has a second instance of the transaction engine (see [root_port_tt.md](root_port_tt.md#transaction-engine-and-link)).

## Port control and routing

Each port has a state machine following EHCI section 4.2 and USB 2.0 section 11.5: powered off, disconnected, disabled, resetting, enabled, suspended, resuming.

`usb_ehci_port_ctrl` has these states; the test modes and the companion are still to come.
It drives all of the port's UTMI+ control signals.
`usb_ehci_portsc`, on the bus clock, is the register in front of it: the change bits, port power and overcurrent.
Bits of `PORTSC` for what is still to come read 0.

- **Connect:** J or K on `LineState` for 2.5 us while the port is powered; `PORTSC.LS` shows the line so that software can recognise a low-speed device (K) before reset.
- **Babble at the end of a frame:** a device that still sends 64 bit times before the end of a microframe, or at full and low speed 10 bit times before that of a frame, would disturb the SOF.
  At this point (EOF2 of USB 2.0 section 11.2.5) the port is disabled and `PORTSC.PEDC` set.
  No transaction starts that could still have an answer on the line then.
- **Reset:** `PORTSC.PR` drives SE0.
  A K of more than 31 us is the device's chirp, and when it has ended the port sends pairs of K and J, 50 us each, until software clears `PR`; at least three pairs are sent.
  SE0 for 200 us then ends the reset with the port enabled at high speed.
  `PR` reads 1 until then, less than 1 ms after software's write (EHCI section 2.3.9 allows 2 ms, and Linux waits 1 ms).
- **Reset without a chirp:** when software clears `PR`, the port waits for the device's pull-up and is enabled at full or low speed for the root-port transaction translator, or, with `Companion`, disabled, and software hands it to the companion.
- **Disconnect at high speed:** UTMI+ `HostDisconnect`, which the PHY takes from its envelope detector during SOF EOPs, for two microframes: a single wrong RX CMD, which the imported project saw on the USB3300, must not end a connection.
- **Disconnect at full and low speed:** SE0 for 2.25 us (USB 2.0 asks for 2 to 2.5 us).
  When software disables a high-speed port, SE0 counts only after 4 ms, since the device needs 3 ms to go back to its full-speed pull-up.
- **Loss of the PHY:** when its clock stops or the USB side is reset, the device's connection ends with `CSC`, and `PP` stays 1, so that the port starts again with the PHY.
- **Overcurrent:** `usb_overcurrent_i` turns `PP` off, as EHCI section 4.2.5 allows, and `PP` can't be set while it lasts.
  A short pulse is enough, so the power switch must filter out the inrush current of a device, as the usual ones do.
- **Suspend:** the port is suspended between two packets, when no transaction is under way, and from then on nothing is sent.
  `PORTSC.SUSPEND` reads 1 when that has happened.
  The PHY changes to full speed at once, since a high-speed device goes back to its full-speed pull-up after 3 ms.
  A transaction for a suspended port ends with an error, as for a disabled one, so software must stop the device's transfers first.
- **The PHY's clock goes on** while the port is suspended: the controller doesn't use the PHY's low power mode, so that it sees a resume and a disconnect without the PHY's help.
- **Resume:** a K that the port drives from software's write of 1 to `PORTSC.FPR` until its write of 0.
  A device's own K of 2.5 us (remote wake) is taken over at once, and sets `FPR` and `USBSTS.PCD`.
  The resume ends with the high-speed terminations, or at the other speeds with SE0 for 1.25 to 1.5 us and the device's pull-up.
  `SUSPEND` and `FPR` read 1 until then.
- **The wake enables** of `PORTSC` are stored and do nothing: they choose what wakes a system from a low-power state (EHCI table 4-4), and the controller has no such state.
- **Test modes:** `PORTSC.PTC` drives the USB 2.0 test patterns.

**Routing to the companion.**
With `Companion`, each port belongs to either this controller or the companion, by `CONFIGFLAG` and `PORTSC.PO` (EHCI section 4.2.2).
While the companion owns a port, the port's UTMI+ interface is switched to the full- and low-speed serial mode (UTMI+ `FsLsSerialMode`; ULPI's 6-pin serial mode), with the pull-downs on and the companion's `tx_d`, `tx_se0` and `tx_oe` driving the line; its received D+ and D- go back on `companion_rx_dp` and `companion_rx_dn`, and the PHY's differential receiver on `companion_rx_d`.
The companion signals take the form of ULPI's 6-pin serial mode (TX_DAT, TX_SE0, TX_ENABLE; RX_DP, RX_DM, RX_RCV), which is also the form of SpinalHDL's full-speed PHY inside `usb_ohci` and of usbdev's `usb_tx_d`, `usb_tx_se0` and `usb_rx_d`, so no conversion is needed on either side.
A companion that reads only D+ and D-, as `usb_ohci` does, leaves `companion_rx_d` open.
This is what the ULPI serial-mode bridge in front of `usb_ohci` does today in Wren and Mocha; with `usb_ehci` it moves into the port and the ULPI adapter.
The port power switch follows the owner: `PORTSC.PP` while this controller owns the port, `companion_power` while the companion does.

A disconnect while the companion owns a port returns the port to this controller (`PO` clears), so that the next device is checked for high speed first.

**`Companion` needs a PHY with the serial mode.**
A UTMI+ PHY macro may not offer the serial mode (it is optional in UTMI+, and eUSB2 PHYs leave it out).
On such a PHY the companion would need the PHY's full-speed parallel mode instead, which `usb_ohci` does not have.
The root-port transaction translator uses the parallel modes only, so it has no such limit.

## PHY adapter

`usb_ehci_ulpi` converts one port's UTMI+ interface to ULPI 1.1 for an external PHY such as the TUSB1210 or USB3300.
It is instantiated at the chip level, next to the pads, because ULPI's output timing (data changes on the clock edge after `NXT`) is a pad-level concern.
It keeps the PHY's registers in step with the UTMI+ control signals (`XcvrSelect`, `TermSelect`, `OpMode`, the pull-downs, `DrvVbus`) by ULPI register writes, and reports `LineState`, `HostDisconnect` and `VbusValid` from RX CMDs.
Its starting point is the imported `ulpi_link.v`, which already handles register access, TXCMD transmission and RX CMDs for the USB3300.
It has all three speeds, the low-speed packets on a full-speed bus (`XcvrSelect` 3) and, for a companion, the serial mode; the exit from low power mode is not there yet.

- **Order:** a change of a control signal is written before any packet that starts in the same cycle or later.
  The controller can change `XcvrSelect` and send at once, and needs no report that the write is done; with a native UTMI+ PHY the same sequence works too.
- **Start:** after its reset the adapter resets the PHY through Function Control, as ULPI 1.1 section 3.5 asks, and then writes every register it owns once.
  The RX CMD that the PHY sends right after that reset is its only report of a device and a VBUS that were there before, so the adapter takes it.
  Its own reset must be active while the PHY is in reset or without power, because the PHY then forgets its registers.
  In its reset it drives only `STP`, high, which tells the PHY to ignore the other lines (ULPI 1.1 section 3.12).
- **Packets that the PHY interrupts:** a TXCMD that loses against an RX CMD is sent again, and the controller sees only a wait.
  A packet that the PHY breaks off later, or never takes, cannot be saved, and UTMI+ has no signal for it: the adapter drops the rest and pulses `tx_lost`, which `utmi_rsp_t` has besides the signals of UTMI+.
  To the device it is a broken packet, and the transaction ends in a timeout like any other error on the wire.
- **Serial mode:** while `serial_en` is high the PHY is in its 6-pin serial mode, and the adapter passes the companion's signals on, with a register in each direction and a synchronizer for what comes from the PHY.
  It leaves the mode for about half a microsecond to write a control register, to access another one, or when the PHY's interrupt reports a change of VBUS, and it waits for the end of the companion's packet first.
  The PHY promises no RX CMD for what changed meanwhile, so the adapter then reads VBUS and the line state from its registers.
  The companion sees the line as it was during such a break.
- **Gaps between packets** are the link's: it knows the speed, and a UTMI+ PHY needs them too.
  The adapter adds one rule of ULPI: at high speed at least 19 cycles from `STP` to the next TXCMD, because the client can't see when a packet of one byte has really been sent.

Timing on the Genesys 2's TUSB1210 pins was checked with a place-and-route of `usb_ehci_ulpi` (Vivado 2026.2, xc7k325t, the PHY's data-mode timing: outputs 1.2–5 ns after its clock, inputs 6 ns setup and 0 ns hold).
It meets timing, as the imported link did, and the check fixes three things for the chip-level constraints:

- **Clock:** deskew the PHY's 60 MHz clock with an MMCM.
  The output paths then have 8–9.5 ns to spare, against 1.2–2.9 ns through a plain BUFG.
- **Output registers:** `DATA` and `STP` come from registers with no other fanout, placed in the I/O blocks (`IOB TRUE`).
  The one combinational input path, `NXT` to the next transmit byte, has 6 ns or more to spare.
- **Bus release:** the adapter releases `DATA` combinationally from the raw `DIR`, which avoids a bus fight in the turnaround cycle.
  This pad-to-pad path is constrained by what the bus needs: released before the PHY drives `DATA`, one clock after `DIR` rises and at least 1.2 ns after that edge.
  That budget is 12.867 ns, and the path takes 4.9–5.4 ns.
  The generic output delay would report a false failure.

With a UTMI+ PHY macro on an ASIC there is no adapter: the macro connects to `utmi_req` and `utmi_rsp` directly.

### Other ULPI PHYs

The Genesys 2's TUSB1210 is the first target, but `usb_ehci_ulpi` must keep working with other ULPI PHYs, so that the controller can move to boards with them.
The USB3300 is the second PHY to keep working: the imported link was written and board-tested on it, and the upstream testbench models it.

- **Standard ULPI 1.1 only, by default.**
  The adapter uses the ULPI 1.1 register set (Function Control, Interface Control, OTG Control and the interrupt registers) and the standard TXCMD and RX CMD encodings.
  It does not depend on vendor-specific registers, the vendor and product ID, or a PHY's default register values: it writes every setting it relies on.
- **PHY differences are parameters, named for the behaviour, not the part.**
  The serial-mode bridge in front of `usb_ohci` already does this: its `DropTxEcho` parameter hides the TUSB1210's echo of the controller's own transmit in serial mode, without naming the TUSB1210.
  `usb_ehci_ulpi` has the parameter `PhyCfg`, of type `ulpi_phy_cfg_t`, with a field for each difference found: whether a supply outside the PHY drives VBUS (`external_vbus`), and whether the PHY has the 6-pin serial mode (`serial_mode`).
  `usb_ehci_pkg` holds a value for each PHY tested (`UlpiPhyTusb1210`, `UlpiPhyUsb3300`), and the default relies on ULPI 1.1 only.
  For the parallel modes the echo needs no parameter, since the link drops what it receives while it sends.
  In the serial mode the adapter passes the echo on; `usb_ohci` needs it hidden, so that comes with the companion.
- **Board-level differences stay at the chip level.**
  The reset pin's polarity and timing, the PHY's reference clock, and the pin timing constraints belong to each board's chip level and constraint files.
  The adapter has no part in the PHY's reset pin and clock: `usb_ehci_phy_mon` drives the pin and watches the clock (see [PHY register access](#phy-register-access)).
- **One set of constraints covers both PHYs tested.**
  The TUSB1210 needs 6 ns of input setup, against the USB3300's 5 ns; its outputs change 1.2–5 ns after the clock, against the USB3300's 2–5 ns (USB3300 data sheet, table 6.2, as quoted in the imported `ulpi_link.v`).
  The TUSB1210's numbers are the stricter on every path, including the bus release after `DIR`, so a design that meets them meets the USB3300's.
- **Both PHYs stay in the tests.**
  The upstream testbench's USB3300 model keeps running against the rewritten adapter, with the USB3300 values, and `usb_ehci_ulpi_serial_tb` runs the adapter with a model of the TUSB1210, which has that PHY's start-up, `CPEN` pin and serial mode.

### UTMI+ inside, ULPI outside

UTMI+ and ULPI carry the same interface: ULPI is a 12-pin wrapper for UTMI+ between chips, with the control signals turned into PHY register writes and the status signals into RX CMD bytes.
The controller uses UTMI+ because its logic only sets wires and reads `LineState`, because an ASIC PHY macro (classic USB 2.0 or eUSB2) presents UTMI+, and because a UTMI+ PHY model is simpler to verify against.
Boards use ULPI because the PHYs on them (TUSB1210, USB3300, USB3320) are all ULPI, and the wider interface would gain nothing there: both run 480 Mbit/s, and ULPI meets timing on the Genesys 2.

Through the adapter, a change of a UTMI+ control signal takes effect a few cycles later than with a native UTMI+ PHY, and later still if the PHY is busy receiving.
The controller therefore waits for the effect it needs (a line state, or the adapter reporting a write done), and never assumes that a setting applies in the next cycle, except to a packet sent after it (see [PHY adapter](#phy-adapter)).
The controller uses the 8-bit, 60 MHz form of UTMI+; a PHY macro offering only the 16-bit, 30 MHz form would need a width converter in front of it.

### PHY register access

The adapter owns the PHY's standard registers (Function Control, Interface Control, OTG Control): it changes them continually for reset, chirp, suspend, test modes and companion handover, so software must not write them.

PHY tuning (high-speed drive strength and eye shape, in vendor-specific registers) depends on the PHY and the board, and may differ from port to port.
It is not built into the hardware: firmware provides it.
`usb_ehci` therefore has a PHY register access path in its own register space at 0x0 (not the EHCI space), one register per port, to the PHY adapter by a sideband outside UTMI+:

- **`PHY_ACC_<n>`:** one access at a time per port, with the bit positions of Synopsys DWC3's `GUSB2PHYACC` but one 8-bit address: `DATA` [7:0], `ADDR` [15:8], `WRITE` [22], `BUSY` [23], `DONE` [24], `GO` [25], and our own `ERR` [27:26].
  Software writes the address, data, `WRITE` and `GO` in one write and polls `BUSY`.
- **Reads** of any register, for example the vendor and product ID during bring-up.
- **Writes** only to the scratch register (0x16 to 0x18) and to addresses 0x30 and above: the vendor-specific registers (0x30 to 0x3F, and extended 0x80 to 0xFF) and ULPI's reserved extended addresses 0x40 to 0x7F, which no PHY is known to use and no ULPI revision defines.
  The filter applies to the register reached: in ULPI's extended space 0x00 to 0x3F are the immediate registers, so an extended write to 0x04 is still a write to Function Control and is refused.
  The block refuses a write to any other register, which the adapter owns, and reports `ERR` = `REFUSED`.
  The scratch register is allowed because Linux's ULPI bus checks the interface by writing and reading it before it binds a PHY driver.
- **One address, 0x00 to 0xFF:** ULPI's command byte has a 6-bit address, and 0x2F in it is an escape to an extended access whose 8-bit address follows.
  DWC3 makes software choose (`ADDR` = 0x2F with the address in a second field); here the adapter chooses: immediate access for 0x00 to 0x3F, extended for 0x40 to 0xFF.
  Extended 0x00 to 0x3F are the same registers as immediate ones, so nothing is lost, and a PHY without extended registers still works for the immediate range.
  The exception is address 0x2F, which the adapter reaches with an extended access, because as an immediate address it is the escape itself.
  The TUSB1210's tuning is at 0x80.
- **When:** the adapter serves an access only while its port is idle between transactions, as it does its own register writes.
  With the PHY's clock stopped (reset, low power mode or no power) the access ends at once with `ERR` = `NO_CLOCK`: it does not wake the PHY as ChipIdea's ULPI viewport can, since tuning is written while the port is powered and awake, and an access the PHY does not complete ends with `ERR` = `TIMEOUT`, so software never waits for ever.
  The limit is 50,000 cycles of `clk_i` (1 ms at 50 MHz), and only a port reset keeps the adapter busy for longer.
  After a timeout the next access waits until the adapter has answered the old one.
- **`PHY_CTRL.RESET`:** holds a port's PHY in reset, through the chip level's reset pin.
- **`PHY_STATUS`:** each PHY's clock running (`CLK_RUNNING`), and the sticky `LOST` bit, with the `phy_lost` interrupt, for a PHY whose clock stopped when the controller had neither reset it nor put it in low power mode.
  `usb_ehci_phy_mon` makes both from a divided copy of the PHY's clock, synchronised to the bus clock.
  It also drives the PHY's reset (`phy_reset` of `utmi_req_o`), and holds the logic on the PHY's clock in reset while the PHY is in reset and from its loss until the clock is back; in low power mode that logic keeps its state.
  The adapter shares that reset, which leaves the block as `utmi_rst_n_o`: the chip level connects it to the adapter's `rst_ni`.
- **After a PHY reset** the tuning is lost, and firmware writes it again (see [What resets the PHY](#what-resets-the-phy)).
- **On an ASIC** the chip-level glue maps the same requests to the PHY macro's own tuning inputs or control port.

**Software.**
Boot firmware, TinyUSB and U-Boot write `PHY_ACC_<n>` directly.
For Linux, a small platform driver registers each port with Linux's ULPI bus (`ulpi_register_interface`), with read and write functions copied from `drivers/usb/dwc3/ulpi.c` and the address put straight in `ADDR`.
The ULPI bus reads the PHY's IDs and binds its driver: for the TUSB1210, `phy-tusb1210`, which writes `VENDOR_SPECIFIC2` from the device-tree properties `ihstx`, `zhsdrv` and `datapolarity`.
So the tuning for each board and port lives in the device tree.

Charger detection (USB Battery Charging 1.2) also uses vendor-specific PHY registers.
It matters for a USB-C port that powers or charges the system, not for the host ports on the current FPGA boards, and would use the same access path.

#### What resets the PHY

Only firmware writes the tuning; there is no copy in hardware to replay.
That works because every PHY reset either follows something software did, or is a power event that software must handle anyway.
The TUSB1210's registers, the vendor ones included, return to their defaults when its `RESETB` pin is low, when a supply is missing or when `CS` is low (TUSB1210 data sheet, section 7.3.1.1.5).

- **A USB port reset does not reset the PHY.**
  A port reset (`PORTSC.PR`) is bus signalling: the adapter drives SE0 and, for a high-speed device, the chirp handshake, through the registers it owns (`OpMode`, `XcvrSelect`, `TermSelect`).
  The PHY's registers are untouched, and so are attach and detach, suspend and resume (`SuspendM` keeps the registers), and the handover of a port to the companion.
- **The Function Control `Reset` bit does not clear the registers either.**
  It resets the PHY's transceiver core but "does not reset the ULPI interface or ULPI register set" (TUSB1210 data sheet, `FUNC_CTRL`), so the adapter may use it at start-up or on request without losing the tuning.
- **The PHY's reset pin:** driven by `usb_ehci_phy_mon`, from the block's reset and `PHY_CTRL.RESET`.
  Software causes both: a chip reset restarts the firmware, and a block reset (for example through the reset manager) is followed by the driver's start-up, which writes the tuning before the port is powered (`PORTSC.PP`) and handed to this controller (`CONFIGFLAG`).
- **`USBCMD.HCRESET` does not reset the PHY** (see the theory of operation), so the EHCI driver's resets, which Linux does at start-up and after errors, keep the tuning without a PHY driver.
- **The hardware never uses the reset pin on its own.**
  If the PHY stops, `PHY_STATUS` shows it and software decides what to do.
- **Loss of the PHY's power** is the one reset software does not cause: a supply glitch, or a PHY powered separately from the chip.
  `usb_ehci_phy_mon` sees the PHY's clock stop and restart.
  It sets `PHY_STATUS.LOST` and raises the `phy_lost` interrupt; the port's state is lost anyway, and firmware writes the tuning again before it powers the port.
  On the current boards the PHY shares the board's supply, so this means the whole board browned out.

The TUSB1210's tuning (`ZHSDRV`, high-speed output impedance, and `IHSTX`, drive strength, in `VENDOR_SPECIFIC2`) is at address 0x80, beyond ULPI's 6-bit immediate addresses, so the access path must use ULPI's extended register addressing.

The USB3300 has nothing to tune (data sheet DS00001783C, sections 6.1.4.14 to 6.1.4.16): it has no extended registers, and its carkit, extended and vendor-specific registers (0x30 to 0x3F) are "reserved for Microchip testing and should not be written to or read by the Link".
Its register map ends at the scratch register (0x16 to 0x18), and its IDs read 0x0424 (vendor) and 0x0004 (product).
The adapter cannot tell which PHY it has, so on a USB3300 firmware keeps to reads of 0x00 to 0x18 and to the scratch register; the write filter does not stop an access the data sheet forbids.

Its successor, the USB3320 (data sheet DS00001792E, section 7.1.3), does have board settings, as immediate vendor-specific registers that the write filter allows:
- **HS TX Boost** at 0x31: `Boost` [6:5] raises the high-speed transmit amplitude by 3.7, 7.4 or 11.1% to make up for lossy board traces.
- **USB IO & Power Management** at 0x39 (set 0x3A, clear 0x3B): `SwapDP/DM` [1] swaps D+ and D- so a board need not cross its traces. That is a board fix that must be set before the port is used, as tuning is.
It also supports extended access (0x00 to 0x3F through the 0x2F escape), and reads 0x0424 and 0x0007 as its IDs.

## Root-port transaction translator

With `RootPortTt`, the default, the companion port interface is not built, and full- and low-speed devices on a root port are served by a transaction translator inside the controller.
Linux supports this form of controller, which is common in embedded SoCs, with the device-tree property `has-transaction-translator`.
It adds `PORTSC.PSPD` and `USBMODE` to the registers.
See [root_port_tt.md](root_port_tt.md).

## Integration

### Pavona tops (Wren)

- The block goes in the top's description with `attr: "reggen_top"` while it lives in a top's `ip/` directory, or in Pavona's `hw/ip/` once upstream.
- Its device port and its `dma` host port go in the crossbar description, with `dma` connected only to the memories that hold EHCI data structures and buffers.
- `clk_usb_i` is an unmanaged clock from the PHY, with its reset, supplied by the chip level.
- `utmi_req` and `utmi_rsp` go to the chip level, where `usb_ehci_ulpi` connects them to the ULPI pins.
- With `Companion`, `usb_ohci`'s port signals connect to the `companion_*` signals instead of a PHY bridge.

### Mocha

Mocha's peripherals are on TL-UL behind an AXI-to-TL-UL bridge, and its memory is on AXI.

- **Registers:** the device port goes on Mocha's peripheral crossbar like the other TL-UL peripherals.
- **DMA:** the AXI4 back-end (see [DMA engine](#dma-engine)), straight to memory, as Mocha's OHCI (SpinalHDL's AXI4 variant) does today; not the TL-UL port through a TL-UL-to-AXI bridge, which would add latency and turn every word into a single-beat AXI transaction.
- **One USB manager on the crossbar:** with the root-port transaction translator, `usb_ehci` replaces the OHCI and takes over its manager port.
  With `Companion`, Mocha's chip-level USB wrapper (today `usb_ohci_wrapper.sv`) merges the OHCI's and `usb_ehci`'s AXI4 ports into one with the PULP `axi_mux` Mocha already vendors, which adds an ID bit to route responses back.
  The crossbar keeps the one USB manager port it has for the OHCI, which matters on the nearly full Genesys 2.
  Bandwidth is not a concern: a port belongs to one controller at a time, and the OHCI's full-speed traffic is at most about 1.5 Mbyte/s next to EHCI's 53.
  Two separate manager ports would also work, if the crossbar has a spare slot and the area allows; that is Mocha's choice and changes nothing here.
- **Blocks stay separate:** each controller keeps its own bus port, as Pavona's blocks do, because each must also work alone (`usb_ehci` without a companion, or with the root-port transaction translator).
  In a Pavona top (Wren) both TL-UL host ports go on the crossbar, as for any two blocks.
Mocha's DRAM is behind bridges and its read latency is not yet measured; the measurement sets Mocha's `DmaMaxReqs` and `IsoLead`.

### Device tree and drivers

Linux, with the root-port transaction translator:

```dts
usb_ehci: usb@<base + 0x1000> {
    compatible = "generic-ehci";
    reg = <...>;          /* the block's base + 0x1000, length 0x1000 */
    interrupts = <...>;
    has-transaction-translator;
};
```

The kernel must be built with `CONFIG_USB_EHCI_ROOT_HUB_TT`.
With the companion, `companion = <&usb_ohci>;` in place of `has-transaction-translator;`.

Bare metal: TinyUSB's EHCI host driver (`src/portable/ehci`) or CherryUSB's `port/ehci`, brought in the way Wren brings in TinyUSB for `usb_ohci`: a pinned external repository with small patches, a DIF, and OTTF tests (a CSR test, a smoke test and driver tests).

## Starting point: the imported link layer

`hw/vendor/elixir_hls_usb_host` holds a high-speed host link and transaction layer imported from elixir-hls (see [its README](../../../vendor/README.md#elixir_hls_usb_host)).
It was written for a USB3300 ULPI PHY and runs on an FPGA board.
The plan for each file:

| Imported file | Becomes | Changes beyond restyling |
|---------------|---------|--------------------------|
| `ulpi_link.v` | `usb_ehci_ulpi`, the PHY adapter | UTMI+ on its client side instead of the packet ports; the full- and low-speed parallel modes; the serial mode for a companion; what differs between PHYs as a parameter |
| `utmi_host_link.v` | Reference for the link's UTMI+ side | Its USB3300 register emulation is not needed |
| `usb_hs_chirp.v` | Part of `usb_ehci_port_ctrl` | Started by `PORTSC.PR` and timed in hardware, not armed by software; its times are in cycles, since a PHY can let `NXT` toggle during a chirp (TUSB1210 errata) |
| `usb_sof.v` | `usb_ehci_frame_timer` | `FRINDEX` and the run and halt of `USBCMD`; the SOF's number one microframe behind it; full-speed SOFs and keep-alives; the time left for the scheduler; an aborted SOF is not sent again |
| `usb_xact.v` | `usb_ehci_xact`, the transaction engine | Requests and results as structures; packets up to 1024 bytes in packet buffer slots; full and low speed; isochronous transactions; a check that the transaction fits before the SOF instead of a fixed guard window |
| `usb_tx_mux.v` | Part of `usb_ehci_link` | The link chooses the next source itself, as the choice must not change once the PHY has the first byte |
| `usb_xact_arb.v`, `usb_bufs.v`, `usb_bulk_in.v` | Not used | Reference only |

### Where the code lives

The files used become `usb_ehci`'s own RTL in `hw/ip/usb_ehci/rtl`, written from the imported ones.
They are not patches in the vendor area.
`hw/vendor/elixir_hls_usb_host` stays unchanged as the reference that the rewrite is checked against.

This is what usbdev did with the code it started from.
Its protocol engine (`usb_fs_nb_pe.sv` and five other files in `hw/ip/usbdev/rtl`) began as the TinyFPGA bootloader's USB core.
It was rewritten in place, with no vendored copy.
Each file keeps the original author's copyright line under lowRISC's and says which file it is based on.

Each file derived from the import starts the same way:

```systemverilog
// Copyright Mark Hayter.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Masahiro (https://github.com/masahiro-999).
//
// <what the module does>
//
// Derived from gateware/rtl/usb/<file>.v in github.com/elixir-hls/atomvm-tang25k-usb-host at
// ed95c0125da7 (hw/vendor/elixir_hls_usb_host/rtl/<file>.v), restyled and changed for usb_ehci.
```

The derived-from line is the notice of changes that the Apache License asks for, and the second copyright line keeps the author's notice.

### Why not patches in the vendor area

Pavona's vendoring keeps third-party code with local patches, which suits code whose upstream we keep following.
None of that applies here:

- **The changes are a rewrite, not a fix.**
  Besides the restyle, `ulpi_link.v` gains a UTMI+ client side, full and low speed and parameters for the TUSB1210's differences, and the transaction engine gains split transactions and `PING`.
  A patch series that rewrites most lines cannot be reviewed as patches, and would need rebasing by hand at every re-vendor.
- **There is no upstream to follow.**
  The hand-written Verilog has been frozen since 2026-11-03.
  Its author now maintains a version generated from Migen (`*_ehls.v`, not imported), and the hand-written files are kept as its cycle-by-cycle reference.
  Patches are worth their cost when upstream fixes keep coming; these will not.
- **Vendored code is reviewed and checked differently.**
  Pavona's style checks skip `hw/vendor`, lint waivers are expected there, and reviewers do not review it line by line.
  The controller's own logic should have the full lint, style and review of `hw/ip`.
- **The files do not map one to one.**
  `ulpi_link.v` becomes the chip-level `usb_ehci_ulpi`, `usb_xact.v` grows into the transaction engine, and three files are not used at all (see the table above).
  Patched vendor files would keep the upstream's file split, not the controller's.

### Steps

The import has three steps, each a separate, reviewable change:

1. **Import verbatim** with `util/vendor.py`, with SPDX headers added by a patch (done).
2. **Rewrite** the files used as new files in `hw/ip/usb_ehci/rtl`, in Pavona's Verilog style, without changing behaviour (done):
   - `_i` and `_o` suffixes on every port;
   - `clk_i` and an active-low asynchronous `rst_ni` in place of the active-high synchronous `rst`, with `always_ff` and `always_comb`;
   - SystemVerilog types, and a package for the PID and TXCMD constants;
   - every register reset, where the imported files leave some at their last values;
   - the comments kept, since they carry measured findings (USB3300 timing, the chirp K filter, CRC details);
   - the header above.
3. **Change behaviour** as in the table above, with the controller's own tests.
   The TUSB1210's differences come in as parameters with the USB3300's behaviour kept, so the upstream testbench still applies (see [other ULPI PHYs](#other-ulpi-phys)).

Two tests together show that step 2 leaves the behaviour unchanged:

- **The upstream testbench** (`test/bench` in the upstream repository, with its ULPI PHY model), run by `dv/upstream_bench.sh` on both the imported and the rewritten files.
  It shows that the modules work together through register accesses, a bus reset with chirp, and control, bulk and PING transactions.
  It does not see much else: of twelve deliberate bugs in `usb_sof.v` and `usb_xact.v` it caught three: the SOF's identifier, the ACK's identifier and the CRC16 of the data sent.
  It missed errors in the SOF's CRC5 and period, the split token and its CRC5, the ACK after a complete-split, the response timeout, the guard window and the check of a received CRC16.
- **A comparison with the imported module** for each rewritten module: a Verilator test that gives both the same random inputs and checks that their outputs are equal in every cycle.

Step 2 is the only step where a diff against `hw/vendor/elixir_hls_usb_host` is meaningful.
After step 3 the vendored copy is history, not a reference.

### The vendored copy

`hw/vendor/elixir_hls_usb_host` is kept, with the provenance of the rewritten files.
Whether Pavona keeps it is for upstream to decide when `usb_ehci` is offered: keeping it costs a directory of unused code in Pavona's tree; dropping it leaves the provenance in the file headers and in `hw/vendor/README.md`'s history (usbdev kept no copy).

## Verification

- **Block DV:** a UVM environment as Pavona's IP blocks have, following [the testplan](../data/usb_ehci_testplan.hjson): TL-UL agents on the device and DMA ports, a memory model holding the EHCI data structures, and USB device and hub models on each port's UTMI+ interface.
  The device and hub models are protocol-level, not electrical, and are reusable for an xHCI front end.
- **Verilator unit tests:** as `usb_ohci` has, for quick checks of the register interface, DMA and the interrupt on each configuration.
  Those of the link layer (step 3) use one model of a UTMI+ PHY with a high-, full- or low-speed device behind it, `dv/usb_ehci_utmi_device.sv`.
  `dv/usb_ehci_ulpi_phy.sv` puts a ULPI bus in front of it for the adapter.
  `dv/usb_ehci_port_tb.sv` runs all of these modules together, down to the ULPI bus.
  `dv/usb_ehci_tb.sv` runs the whole controller as a driver would, through its registers and memory, with a device behind the ULPI PHY.
- **FPGA:** Wren and Mocha on the Genesys 2, with high-speed flash drives, hubs, and full- and low-speed keyboards and drives, driven by TinyUSB tests (Wren) and Linux (Mocha).

## Build plan

Each phase ends with something that works on the board.

- **a. High-speed link and asynchronous schedule:** control and bulk transfers; a high-speed flash drive on a root port under Linux's `ehci-platform`.
  Measure throughput against the OHCI's 1 Mbyte/s.
- **b. Control and bulk at full and low speed:** split transactions on the asynchronous schedule, and the root-port transaction translator for them; a full-speed flash drive on a root port.
- **c. Periodic schedule with interrupt QHs:** high-speed hubs (their status endpoint is interrupt), interrupt split transactions and the translator's interrupt side; a keyboard on a root port and behind a hub; FSTNs.
- **d. Isochronous:** iTDs, siTDs and the translator's isochronous side, for cameras and audio, one packet per microframe (no high-bandwidth endpoints).
- **e. Companion (optional):** port routing to `usb_ohci`, if a system needs it.

The link layer supports full and low speed from the start, before phase a's board test, so that the translator needs no second change to it.

The ULPI timing check on the Genesys 2 is done with the adapter as it is now (see [PHY adapter](#phy-adapter)); repeat it when the adapter changes.

## Area

Measured for comparison, on the Genesys 2 (Kintex-7 XC7K325T, 203,800 LUTs) with Vivado 2026.1:

- `usb_ohci` (the companion, not needed with the root-port transaction translator): about 2,100 LUTs.
- The Mocha system with the tag controller from its `timing-area` branch: 164,616 LUTs, leaving about 39,000.

No estimate is given yet for `usb_ehci` itself; the first will come from synthesising the restyled link layer, and the schedule engine is expected to be the largest part.

## Open questions

- With two ports, how the first port's link and the second port's, in its own PHY clock, send the same packet together; to be settled with the second port.
- The open questions of the root-port transaction translator are in [root_port_tt.md](root_port_tt.md#open-questions).

## References

- [Enhanced Host Controller Interface Specification for Universal Serial Bus, revision 1.0](https://www.intel.com/content/dam/www/public/us/en/documents/technical-specifications/ehci-specification-for-usb.pdf) (Intel, 2002).
- [Universal Serial Bus Specification, revision 2.0](https://www.usb.org/document-library/usb-20-specification), with its ECNs (USB-IF).
- UTMI+ Specification, revision 1.0 (USB-IF, 2004), and UTMI Specification 1.05 (Intel).
- UTMI+ Low Pin Interface (ULPI) Specification, revision 1.1 (2004).
- Embedded USB2 (eUSB2) Physical Layer Supplement to the USB Revision 2.0 Specification, revision 1.2 (USB-IF, 2021).
- Linux: `drivers/usb/host/ehci-*.c`, `include/linux/usb/ehci_def.h`, `Documentation/devicetree/bindings/usb/generic-ehci.yaml`.
