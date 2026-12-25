# Programmer's Guide

USB_EHCI is driven by a standard EHCI driver; this guide describes what such a driver does with this controller, and what is particular to it.
The EHCI specification (revision 1.0, chapter 4) is the full reference for the data structures and their use.

## Initialization

The EHCI registers are at the block's base + 0x1000; register names below without a block prefix are those.

1. Wait for `STATUS.USB_ACTIVE` (at the block's base) to read 1: the PHY's clock is running and the USB side is out of reset.
   On a board with a ULPI PHY, the PHY must be powered and out of reset first.
2. Read `BUILD_CONFIG` for the number of ports, the packet buffer slots and the options built (`COMPANION`, `ROOT_PORT_TT`).
   `HCSPARAMS` gives the same port count to an EHCI driver.
3. Write each port's PHY tuning, if the board needs any, through `PHY_ACC_<n>` at the block's base (see [PHY registers](#phy-registers)).
   `USBCMD.HCRESET` does not reset the PHY, so the tuning stays through the steps below.
4. Reset the controller: write `USBCMD.HCRESET` = 1 and wait for it to read 0.
   `USBSTS.HCHALTED` is then 1.
5. With `ROOT_PORT_TT`, write `USBMODE.CM` = 3 (host), as Linux does for every controller with a root-port transaction translator.
6. Allocate the periodic frame list (1024 entries of 4 bytes, 4 KiB aligned, in the low 4 GiB), fill it with terminating entries or the interrupt tree, and write its address to `PERIODICLISTBASE`.
7. Allocate the asynchronous list's first queue head (32-byte aligned), make it the head of reclamation (`H` = 1) pointing to itself, and write its address to `ASYNCLISTADDR`.
8. Write `USBINTR` with the interrupts to enable, and set `INTR_ENABLE.EHCI` and `INTR_ENABLE.PHY_LOST` at the block's base.
9. Write `USBCMD`: the interrupt threshold (`ITC`), and `RS` = 1.
   Wait for `USBSTS.HCHALTED` to read 0.
10. Write `CONFIGFLAG.CF` = 1: from now on, ports belong to this controller.
11. For each port, set `PORTSC.PP` and wait at least 20 ms for the device's power to be good before checking `PORTSC.CCS`.

`CTRLDSSEGMENT` is 0 and read-only, since `HCCPARAMS.ADDR64` is 0.

## Port handling

When `USBSTS.PCD` is set, read each `PORTSC` and clear its change bits (`CSC`, `PEDC`, `OCC`) by writing 1 to them.

On a new connection (`CCS` = 1):

1. Wait at least 100 ms for the connection to settle (USB 2.0 section 7.1.7.3).
2. If `PORTSC.LS` shows K (a low-speed device) and the controller has a companion, set `PORTSC.PO` without a reset: the companion's driver takes it from there.
3. Otherwise set `PORTSC.PR`, wait at least 10 ms, clear `PORTSC.PR`, and wait for it to read 0 (the controller finishes the reset within 2 ms).
4. If `PORTSC.PED` is 1 and, with the root-port transaction translator, `PORTSC.PSPD` is 2, the device is high speed: enumerate it with the asynchronous schedule.
5. If `PORTSC.PED` is 0 and the controller has a companion, the device is full speed: set `PORTSC.PO`.
6. With the root-port transaction translator, a full- or low-speed device (`PORTSC.PSPD` 0 or 1) is enumerated through the root hub's transaction translator, with hub address 0 and the port's number in its queue heads.
   See [root_port_tt.md](root_port_tt.md).

## Common Examples

### A control transfer

1. Build a queue head for the device's endpoint 0: device address, endpoint, high speed (or full or low speed with the hub address and port of its transaction translator), maximum packet size, `DTC` = 1 (the toggle from each qTD), and an overlay that points to the first qTD.
2. Build three qTDs: SETUP with the 8-byte request, the data stage (IN or OUT, toggle 1), and the status stage (the opposite direction, toggle 1, zero length, interrupt on complete).
3. Link the queue head into the asynchronous list by writing the horizontal link pointer of a queue head already in the list, after the new queue head is complete in memory.
4. Set `USBCMD.ASE` if the schedule is not running, and wait for `USBSTS.ASS`.
5. On `USBSTS.USBINT`, check the status qTD's `Active` bit and status, and the data qTD's remaining length.

### Bulk transfers

As a control transfer's data stage: a chain of qTDs on the endpoint's queue head, each up to 20 KiB (five 4 KiB pages), with interrupt on complete on the last.
For a high-speed OUT endpoint, the controller uses PING after the device answers NYET; software does not see this.

### Removing a queue head

1. Unlink the queue head from the asynchronous list.
2. Set `USBCMD.IAAD` and wait for `USBSTS.IAA`.
3. Clear `USBSTS.IAA`; the queue head and its qTDs may now be freed.

### Interrupt and isochronous transfers

Link interrupt queue heads into the periodic frame list's tree at the interval the endpoint needs, with the start mask (and for a split transaction the complete mask) selecting microframes.
Link iTDs (high-speed isochronous) and siTDs (full-speed isochronous through a transaction translator) at the frame entries they are for, more than `HCCPARAMS.IST` microframes ahead of `FRINDEX` (the `IsoLead` parameter, 1 by default).

## PHY registers

Each port's PHY registers are reached through `PHY_ACC_<n>` at the block's base, one register per port: `PHY_ACC_0` for port 1, `PHY_ACC_1` for port 2.

1. Wait for `PHY_ACC_<n>.BUSY` to read 0.
2. Write in one write: `ADDR` (0x00 to 0xFF; the controller uses ULPI's extended access above 0x3F), `DATA` and `WRITE` = 1 for a write, and `GO` = 1.
3. Poll until `BUSY` reads 0, with a timeout; the access waits for the port to be idle between transactions, so it takes up to about 100 us.
   In a port reset (`PORTSC.PR`) it can end with `TIMEOUT`.
4. Check `ERR`: `OK`, `REFUSED` (a write to a register the controller owns), `NO_CLOCK` (the PHY is in reset, in low power mode or unpowered) or `TIMEOUT`.
   After a read, `DATA` holds the value.

Writes are allowed to the scratch register (0x16 to 0x18) and to addresses 0x30 and above only; reads are allowed anywhere.
For the TUSB1210, the high-speed drive tuning is `VENDOR_SPECIFIC2` at extended address 0x80 (`IHSTX` [3:0], `ZHSDRV` [5:4], `DATAPOLARITY` [6]).

`PHY_CTRL.RESET` holds a port's PHY in reset; release it after the PHY's minimum reset time and wait for `PHY_STATUS.CLK_RUNNING` before writing the tuning again.
A port reset (`PORTSC.PR`), `USBCMD.HCRESET`, suspend and resume do not reset the PHY, and its tuning stays.

**Linux.**
A small platform driver registers each port with Linux's ULPI bus (`ulpi_register_interface`), with read and write functions copied from `drivers/usb/dwc3/ulpi.c` (the `PHY_ACC_<n>` bits match DWC3's `GUSB2PHYACC`, except that the 8-bit address goes straight in `ADDR` at [15:8]).
The ULPI bus checks the scratch register, reads the PHY's IDs and binds `phy-tusb1210`, which writes the tuning from the device-tree properties `ihstx`, `zhsdrv` and `datapolarity`.

## Interrupt Handling

1. Read `USBSTS` and `USBINTR`; the interrupt sources are the bits set in both.
2. Clear them by writing them back to `USBSTS`.
   `INTR_STATE.EHCI` at the block's base then clears; it is a status interrupt and needs no separate clearing.
3. Handle each source:
   - `USBINT`, `USBERRINT`: scan the active transfers for completed qTDs, iTDs and siTDs.
   - `PCD`: port handling, as above.
   - `FLR`: advance the driver's frame count, if it keeps one beyond `FRINDEX`.
   - `IAA`: free the queue heads unlinked before the doorbell.
   - `HSE`: read `DMA_ERR_ADDR` at the block's base for the failing address; the controller has halted and must be reset (`USBCMD.HCRESET`) and set up again.
4. `INTR_STATE.PHY_LOST`: read `PHY_STATUS.LOST` for the ports whose PHY lost power or reset itself, and clear those bits.
   The ports' devices are gone; once `PHY_STATUS.CLK_RUNNING` is 1 again, write the tuning again before powering the port.

## Device tree

For Linux and U-Boot, describe the controller as `generic-ehci` at the block's base + 0x1000.
With the companion, add `companion = <&usb_ohci>;`, the `usb_ohci` instance whose port signals are connected to this block.
With the root-port transaction translator, add `has-transaction-translator;`, and build Linux with `CONFIG_USB_EHCI_ROOT_HUB_TT`.

## Device Interface Functions (DIFs)

There is no DIF yet.
The planned `dif_usb_ehci` follows `dif_usb_ohci`: the generated interrupt and alert functions, reading `STATUS`, `BUILD_CONFIG` and `DMA_ERR_ADDR`, PHY register read and write through `PHY_ACC_<n>`, and small functions for bring-up (reset, start and port power), with every register named from the generated header rather than by offset.
A bare-metal EHCI driver library (TinyUSB's or CherryUSB's) does the rest.
