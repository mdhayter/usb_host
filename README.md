# usb_host

USB host controllers for Pavona and Mocha, developed in their own repository and laid out so that they can go upstream to Pavona (or OpenTitan) unchanged: `usb_ehci`, a USB 2.0 EHCI host controller with an integrated transaction translator for full- and low-speed devices, and later, optionally, `usb_ohci`, a full- and low-speed companion built around SpinalHDL's UsbOhci.

The repository follows Pavona's [directory structure][], [style guides][] and [comportability specification][]: the block is `hw/ip/usb_ehci`, with its description in `data/`, its documentation in `doc/` and, later, its RTL in `rtl/` and its testbench in `dv/`.
Relative links in the documentation that point into Pavona's own `doc/` and `util/` directories resolve once the files are in Pavona's tree.

[directory structure]: https://docs.pavona.org/book/doc/contributing/directory_structure.html
[style guides]: https://docs.pavona.org/book/doc/contributing/style_guides/index.html
[comportability specification]: https://docs.pavona.org/book/doc/contributing/hw/comportability/index.html

## Status

Planning.
The specification, register description, testplan and architecture are written; no RTL has been written.
The starting point for the link and transaction layers has been imported (`hw/vendor/elixir_hls_usb_host`), unchanged except for SPDX headers.

## Layout

```
hw
├──ip
│  └──usb_ehci                         => The EHCI host controller block
│     ├──README.md                     => Technical specification: overview and features
│     ├──data
│     │  ├──usb_ehci.hjson             => Registers, interfaces, parameters, interrupt, alert
│     │  ├──usb_ehci_testplan.hjson    => Block-level testplan
│     │  └──usb_ehci_sec_cm_testplan.hjson
│     └──doc
│        ├──theory_of_operation.md     => Behaviour, with the block diagram
│        ├──block_diagram.svg
│        ├──interfaces.md              => Generated from usb_ehci.hjson
│        ├──registers.md               => Generated from usb_ehci.hjson
│        ├──programmers_guide.md
│        ├──checklist.md               => Hardware stage checklist
│        ├──architecture.md            => How the block is built, and the build plan
│        └──root_port_tt.md            => The root-port transaction translator
└──vendor
   ├──README.md                        => What is vendored, its provenance and licence
   ├──elixir_hls_usb_host.vendor.hjson
   ├──elixir_hls_usb_host.lock.hjson
   ├──elixir_hls_usb_host              => Imported high-speed host link layer (Apache-2.0)
   └──patches/elixir_hls_usb_host      => SPDX headers for the imported files
```

## Generated files

The register and interface documentation is generated with Pavona's `regtool` from a Pavona checkout, whose Python environment provides its dependencies:

```sh
PAVONA=$HOME/pavona/pavona
$PAVONA/.venv/bin/python $PAVONA/util/regtool.py -d hw/ip/usb_ehci/data/usb_ehci.hjson
$PAVONA/.venv/bin/python $PAVONA/util/regtool.py --interfaces hw/ip/usb_ehci/data/usb_ehci.hjson
```

The output goes between the `BEGIN CMDGEN` and `END CMDGEN` markers in `doc/registers.md` and `doc/interfaces.md`.

The imported RTL is refreshed with Pavona's `vendor.py`, which also applies the patches:

```sh
$PAVONA/.venv/bin/python $PAVONA/util/vendor.py hw/vendor/elixir_hls_usb_host.vendor.hjson
```

## Licence

Apache-2.0 (see [LICENSE](LICENSE)).
The imported files in `hw/vendor/elixir_hls_usb_host` are Apache-2.0 from their own author; see [hw/vendor/README.md](hw/vendor/README.md).
