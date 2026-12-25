# USB_EHCI HWIP Technical Specification

# Overview

This document specifies USB_EHCI hardware IP functionality.
As an IP integrated within the broader Pavona ecosystem, this module conforms to [Pavona's Comportability Specification](../../../doc/contributing/hw/comportability/README.md).

The block is at design stage D0: this specification, the register description and the testplan exist, and of the RTL the link layer of one port and the registers.
The [architecture](doc/architecture.md) describes how it is to be built.

## Features

- USB 2.0 high-speed (480 Mbit/s) host controller.
- Enhanced Host Controller Interface (EHCI) 1.0 registers and data structures, for standard EHCI drivers.
- Asynchronous schedule (control and bulk) and periodic schedule (interrupt and isochronous), walked in memory through a TL-UL host port, or an AXI4 manager port for systems with memory on AXI (Mocha).
- Split transactions to full- and low-speed devices behind high-speed hubs.
- 1 or 2 root-hub ports (parameter `NumPorts`; the registers have room for 8), each with port power control and overcurrent input, sharing one transaction engine.
- Full- and low-speed devices on a root port served by an integrated root-port transaction translator (parameter `RootPortTt`, on by default).
- Optionally, those devices handed to a companion OHCI controller (`usb_ohci`) by EHCI port routing instead (parameter `Companion`).
- UTMI+ Level 3 PHY interface per port, with a ULPI adapter for an external PHY; with `Companion`, the PHY must have the full- and low-speed serial mode.
- A packet buffer of 1024-byte slots shared by the ports and both directions (parameter `NumSlots`, default 4).
- No high-bandwidth isochronous or interrupt endpoints (one packet per microframe).
- Software access to each port's PHY registers (`PHY_ACC_<n>`, after DWC3's `GUSB2PHYACC`, with one 8-bit address), for PHY tuning by firmware or Linux's ULPI bus; writes only to the scratch and vendor-specific registers.
- Two status interrupts, for the EHCI interrupt sources and for a PHY that lost its power, and a fatal alert for bus integrity errors.

## Description

The USB_EHCI block is a USB host controller for high-speed devices.
Software builds lists of transfer descriptors in memory, in the formats the EHCI specification defines, and the controller works through them on its own: it fetches each descriptor, runs the USB transactions it describes on the root-hub port, moves the data between memory and the device, and writes the results back to the descriptor.
Software is interrupted when a transfer completes, a port changes or an error occurs.

The controller keeps USB time from the PHY's 60 MHz clock: it sends a start-of-frame packet every 125 us microframe, runs periodic transactions in the microframes their descriptors ask for, and uses the rest of each microframe for control and bulk transfers.
Each root-hub port detects device connection, runs the bus reset with the high-speed detection handshake, and supports suspend, resume and the USB 2.0 test modes.

A full- or low-speed device on a root port does not talk high speed.
An integrated transaction translator on the root port serves those devices, as in many embedded EHCI controllers.
As a build option, USB_EHCI instead hands such a port to a companion controller, as the EHCI specification describes: Pavona's OHCI host controller, with the port's PHY switched into its full-speed serial mode.

## Compatibility

The register interface and data structures follow the Enhanced Host Controller Interface Specification for Universal Serial Bus, revision 1.0, so the standard drivers apply: Linux's `ehci-platform` (`generic-ehci`), U-Boot's `ehci-generic`, TinyUSB's EHCI host and CherryUSB's EHCI port.
The EHCI registers are at offset 0x1000 of the block, which is the controller's base address for these drivers.
With the companion, the device tree links USB_EHCI to the `usb_ohci` instance (`companion`).
With the root-port transaction translator, the controller follows the register extension that Linux supports for ARC- and ChipIdea-derived controllers (`has-transaction-translator`), described in [root_port_tt.md](doc/root_port_tt.md).

The controller does not implement the optional EHCI features listed in the [architecture's non-goals](doc/architecture.md#non-goals), and says so in its capability registers.
