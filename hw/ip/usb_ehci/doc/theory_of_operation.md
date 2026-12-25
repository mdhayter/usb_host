# Theory of Operation

## Block Diagram

![USB_EHCI Block Diagram](block_diagram.svg)

The block has a bus side and a USB side.
On the bus side, in `clk_i`, are the registers, the schedule engine that walks EHCI's data structures in memory, and the DMA engine that reads and writes memory through the TL-UL host port `dma` (or, in the AXI4 variant for systems such as Mocha, an AXI4 manager port).
On the USB side, in `clk_usb_i` from the PHY, are the root-port transaction translator, the transaction engine, the port control and the link to each port's UTMI+ PHY interface.
Asynchronous FIFOs carry transaction requests and results between the two sides, and dual-clock packet buffers carry the data.
The [architecture](architecture.md) describes each part and the reasons for this split.

## Design Details

### Clocks and resets

- `clk_i` and `rst_ni` are the bus side.
- `clk_usb_i` and `rst_usb_ni` are the USB side: 60 MHz from the PHY.
  The PHY may stop this clock while it is in reset or suspended.
  With two ports this is the first port's PHY.
  `STATUS.USB_ACTIVE` reads 1 while the USB side is out of reset and its clock runs.
- `clk_usb1_i` and `rst_usb1_ni` are the second port's PHY, only with two ports.
  While that PHY is in reset or has no clock, only its own port stops.
- `USBCMD.HCRESET` resets the controller's state and registers in both domains, but not the PHY, the companion or the block's own registers at 0x0.

### Address map

The block's registers are in two regions of its TL-UL device port.

- 0x0000: Pavona's standard interrupt and alert registers, then `STATUS`, `BUILD_CONFIG`, `DMA_ERR_ADDR`, and the PHY registers `PHY_STATUS`, `PHY_CTRL` and `PHY_ACC_<n>` (one per port).
- 0x1000: the EHCI capability registers, and the operational registers at 0x1020 (`CAPLENGTH` is 0x20).
  An EHCI driver uses 0x1000 as the controller's base.

### Schedules

The controller runs two schedules that software keeps in memory (EHCI 1.0 chapter 4).

- **The periodic schedule**, for interrupt and isochronous transfers: a frame list of 1024 entries at `PERIODICLISTBASE`, indexed by the frame number in `FRINDEX`, each pointing to a list of isochronous transfer descriptors (iTDs, siTDs) and interrupt queue heads.
  It runs first in every microframe while `USBCMD.PSE` is 1, and each element runs in the microframes its masks select.
- **The asynchronous schedule**, for control and bulk transfers: a circular list of queue heads starting at `ASYNCLISTADDR`, each with a chain of queue element transfer descriptors (qTDs).
  It runs in the time left in each microframe while `USBCMD.ASE` is 1, visiting the queue heads in turn.

`USBSTS.PSS` and `USBSTS.ASS` show whether each schedule is running; they follow the enables after the controller has finished with the current element.
To remove a queue head from the asynchronous list, software unlinks it, sets `USBCMD.IAAD`, and waits for `USBSTS.IAA` before freeing it.

### Transactions

For each element, the controller runs USB transactions: a token packet (SETUP, OUT, IN or PING), a data packet in one direction or the other, and a handshake.

- **OUT and SETUP:** the data is read from memory into a packet buffer before the token is sent, so that the packet is sent without a pause.
- **IN:** the data is received into a packet buffer and acknowledged at once, then written to memory.
- **PING:** a high-speed OUT endpoint that answered NYET is asked with PING whether it has room before the next OUT.
- **Splits:** for a full- or low-speed device behind a high-speed hub, a start-split token goes before the transaction and a complete-split token collects its result later, using the hub address and port in the queue head or siTD.

The controller starts a transaction only if it can finish before the next microframe begins.
Results are written back to the descriptor: bytes transferred, data toggle, the error counter and the status bits.
A transaction that fails repeatedly halts its queue.

### Frames and microframes

While the controller runs (`USBCMD.RS` is 1 and `USBSTS.HCHALTED` is 0), `FRINDEX` advances every 125 us.
At the start of each microframe the controller sends an SOF packet with the frame number on every enabled high-speed port.
`USBSTS.FLR` is set each time `FRINDEX` wraps past the end of the frame list.

### Ports

Each root-hub port is controlled through its `PORTSC` register.

- **Power:** `PORTSC.PP` switches the port's power (`HCSPARAMS.PPC` is 1).
- **Connect and disconnect:** `PORTSC.CCS` shows a device, and `PORTSC.CSC` and `USBSTS.PCD` report a change.
  While the port is not enabled, `PORTSC.LS` shows the line state, so that software can recognise a low-speed device.
- **Reset:** software sets `PORTSC.PR` and clears it after at least 10 ms.
  During the reset, a high-speed device signals its speed with a chirp and the controller answers with its own chirp sequence.
  After the reset, `PORTSC.PED` is 1 and, with `RootPortTt`, `PORTSC.PSPD` gives the device's speed.
  With `Companion`, `PORTSC.PED` is 1 only if the device is high speed; otherwise the port is disabled, and software hands it to the companion by setting `PORTSC.PO`.
- **Suspend and resume:** `PORTSC.SUSPEND` suspends the port, and reads 1 when it is suspended.
  `PORTSC.FPR` drives resume, for 20 ms or more until software clears it, and a device's remote wake sets it and `USBSTS.PCD`.
  Both bits read 0 when the resume has ended.
- **Overcurrent:** the `usb_overcurrent` input sets `PORTSC.OCA` and `PORTSC.OCC`, and turns the port's power off.
- **Test modes:** `PORTSC.PTC` selects the USB 2.0 test modes for electrical compliance testing.

### Full- and low-speed devices on a root port

With `RootPortTt`, the default, there is no companion, and full- and low-speed devices on a root port are reached by split transactions to the root hub.
See [root_port_tt.md](root_port_tt.md).

With `Companion`, each port belongs either to this controller or to the companion OHCI controller.

- While `CONFIGFLAG` is 0 (after reset, before an EHCI driver has started), every port belongs to the companion, so a system without an EHCI driver still works at full speed.
- When software sets `CONFIGFLAG`, every port belongs to this controller.
- Software sets `PORTSC.PO` to give a port to the companion, after a reset that did not enable the port.
- When a device on a companion-owned port disconnects, the port returns to this controller.

While the companion owns a port, its full- and low-speed signals (`companion_tx_d`, `companion_tx_se0`, `companion_tx_oe`) drive the port's PHY in its full-speed serial mode, the received line state goes back to it (`companion_rx_dp`, `companion_rx_dn`, and the differential receiver on `companion_rx_d`), its power switch (`companion_power`) drives the port's power, and the port's overcurrent goes to it (`companion_overcurrent`).
`STATUS.COMPANION` shows which ports the companion owns.

### DMA

The controller reads and writes memory only through its `dma` host port, and only at addresses software has given it in its registers and descriptors.
Data structures and buffers must be in the low 4 GiB (`HCCPARAMS.ADDR64` is 0).
An error response to a DMA access sets `USBSTS.HSE` (Host System Error), records the address in `DMA_ERR_ADDR` and halts the controller; software must reset the controller with `USBCMD.HCRESET` to continue.

### Interrupts

The block has two status interrupts.
`phy_lost` is asserted while any `PHY_STATUS.LOST` bit is set: a port's PHY lost its power or reset itself, so its tuning must be written again; software clears it by clearing those bits.
`ehci` is asserted while any `USBSTS` interrupt bit is set and enabled in `USBINTR`, and software clears it by clearing those bits in `USBSTS`.
The sources of `ehci` are:

#### usbint

A transfer descriptor with its interrupt-on-complete bit set has completed, or a short packet was received.
It is reported at the end of the microframe count set by `USBCMD.ITC`.

#### usberrint

A transaction ended in an error that decremented a queue's error counter.
It is reported like `usbint`.

#### pcd

A port's connect status, enable status or overcurrent status changed, or a device on a suspended port signalled remote wake.

#### flr

`FRINDEX` wrapped past the end of the frame list.

#### hse

A DMA access received an error response; the controller has halted.

#### iaa

The asynchronous schedule has advanced after software rang the doorbell (`USBCMD.IAAD`).
It is reported like `usbint`.

### Alerts

The block has one fatal alert, `fatal_fault`, raised on a TL-UL integrity error in a command to the device port or in a response to the `dma` host port.
`ALERT_TEST` raises it for testing.
