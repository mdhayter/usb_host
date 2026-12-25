# Hardware Interfaces

<!-- BEGIN CMDGEN util/regtool.py --interfaces ./hw/ip/usb_ehci/data/usb_ehci.hjson -->
Referring to the [Comportable guideline for peripheral device functionality](../../../../doc/contributing/hw/comportability), the module **`usb_ehci`** has the following hardware interfaces defined
- Primary Clock: **`clk_i`**
- Other Clocks: **`clk_usb_i`**, **`clk_usb1_i`**
- Bus Device Interfaces (TL-UL): **`tl_d`**
- Bus Host Interfaces (TL-UL): **`dma_tl_h`**
- Peripheral Pins for Chip IO: *none*

## [Inter-Module Signals](../../../../doc/contributing/hw/comportability#inter-signal-handling)

| Port Name             | Package::Struct           | Type    | Act   | Width    | Description                                                                                                                                                                                                                                                                                                                |
|:----------------------|:--------------------------|:--------|:------|:---------|:---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| utmi_req              | usb_ehci_pkg::utmi_req    | uni     | req   | NumPorts | UTMI+ Level 3 signals from the controller to each port's PHY: transmit data and valid, XcvrSelect, TermSelect, OpMode, the D+ and D- pull-downs, SuspendM, the PHY reset, DrvVbus, and the full- and low-speed serial-mode signals (transmit enable, data and SE0) that carry a companion controller's traffic.            |
| utmi_rsp              | usb_ehci_pkg::utmi_rsp    | uni     | rcv   | NumPorts | UTMI+ Level 3 signals from each port's PHY: TxReady, receive data, RxValid, RxActive, RxError, LineState, HostDisconnect, VbusValid and the serial-mode receive signals (D+, D- and the differential receiver). One is not of UTMI+: tx_lost, a pulse when a ULPI PHY breaks off the packet that is sent, and otherwise 0. |
| utmi_rst_n            | logic                     | uni     | req   | NumPorts | Reset of the logic on each port's PHY clock, active low, for the PHY adapter: active while the PHY is in reset or its clock has stopped, or with rst_usb_ni. USBCMD.HCRESET does not activate it.                                                                                                                          |
| phy_reg_req           | usb_ehci_pkg::phy_reg_req | uni     | req   | NumPorts | PHY_ACC_<n>'s accesses to each port's PHY registers, through the PHY adapter: a pulse with the direction, address and write data.                                                                                                                                                                                          |
| phy_reg_rsp           | usb_ehci_pkg::phy_reg_rsp | uni     | rcv   | NumPorts | The end of each access, a pulse, with the read data. Tie it to 0 if there is no register access: PHY_ACC_<n> then ends with ERR = TIMEOUT.                                                                                                                                                                                 |
| usb_overcurrent       | logic                     | uni     | rcv   | NumPorts | Port overcurrent, active high, asynchronous (synchronised inside).                                                                                                                                                                                                                                                         |
| companion_tx_d        | logic                     | uni     | rcv   | NumPorts | From the companion: the data to transmit, as ULPI's TX_DAT: 1 drives D+ high and D- low, 0 the reverse.                                                                                                                                                                                                                    |
| companion_tx_se0      | logic                     | uni     | rcv   | NumPorts | From the companion: transmit SE0 (both lines low) instead of companion_tx_d, as ULPI's TX_SE0.                                                                                                                                                                                                                             |
| companion_tx_oe       | logic                     | uni     | rcv   | NumPorts | From the companion: transmitting, as ULPI's TX_ENABLE.                                                                                                                                                                                                                                                                     |
| companion_rx_dp       | logic                     | uni     | req   | NumPorts | To the companion: D+ received, while the companion owns the port (else idle, J).                                                                                                                                                                                                                                           |
| companion_rx_dn       | logic                     | uni     | req   | NumPorts | To the companion: D- received, while the companion owns the port (else idle, J).                                                                                                                                                                                                                                           |
| companion_rx_d        | logic                     | uni     | req   | NumPorts | To the companion: the differential receiver's output (ULPI's RX_RCV), while the companion owns the port (else 1, as D+ in the full-speed idle state, J). A companion that reads only D+ and D- leaves it open.                                                                                                             |
| companion_power       | logic                     | uni     | rcv   | NumPorts | From the companion: its port power switch, which drives VBUS while it owns the port.                                                                                                                                                                                                                                       |
| companion_overcurrent | logic                     | uni     | req   | NumPorts | To the companion: the port's overcurrent input.                                                                                                                                                                                                                                                                            |
| dma_tl_h              | tlul_pkg::tl              | req_rsp | req   | 1        |                                                                                                                                                                                                                                                                                                                            |
| tl_d                  | tlul_pkg::tl              | req_rsp | rsp   | 1        |                                                                                                                                                                                                                                                                                                                            |

## Interrupts

| Interrupt Name   | Type   | Description                                                                                                                                         |
|:-----------------|:-------|:----------------------------------------------------------------------------------------------------------------------------------------------------|
| ehci             | Status | The controller's interrupt: any USBSTS interrupt bit (USBINT, USBERRINT, PCD, FLR, HSE, IAA) that is set and enabled in USBINTR. Cleared in USBSTS. |
| phy_lost         | Status | A port's PHY lost its power or reset itself: any PHY_STATUS.LOST bit is set. Cleared in PHY_STATUS.                                                 |

## Security Alerts

| Alert Name   | Description                                                                                    |
|:-------------|:-----------------------------------------------------------------------------------------------|
| fatal_fault  | A TL-UL integrity error: in a command to this block, or in a response to the controller's DMA. |

## Security Countermeasures

| Countermeasure ID      | Description                                                                |
|:-----------------------|:---------------------------------------------------------------------------|
| USB_EHCI.BUS.INTEGRITY | End-to-end bus integrity scheme, on the device port and the DMA host port. |

<!-- END CMDGEN -->
