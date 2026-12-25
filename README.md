# usb_host

USB host controllers for Pavona and Mocha, developed in their own repository and laid out so that they can go upstream to Pavona (or OpenTitan) unchanged: `usb_ehci`, a USB 2.0 EHCI host controller with an integrated transaction translator for full- and low-speed devices, and later, optionally, `usb_ohci`, a full- and low-speed companion built around SpinalHDL's UsbOhci.

The repository follows Pavona's [directory structure][], [style guides][] and [comportability specification][]: the block is `hw/ip/usb_ehci`, with its description in `data/`, its documentation in `doc/`, its RTL in `rtl/` and its tests in `dv/`.
Relative links in the documentation that point into Pavona's own `doc/` and `util/` directories resolve once the files are in Pavona's tree.

[directory structure]: https://docs.pavona.org/book/doc/contributing/directory_structure.html
[style guides]: https://docs.pavona.org/book/doc/contributing/style_guides/index.html
[comportability specification]: https://docs.pavona.org/book/doc/contributing/hw/comportability/index.html

## Status

Under construction, and tested only in simulation so far.
`usb_ehci` runs control and bulk transfers on its one root port through a ULPI PHY, with devices of every speed on the port and behind hubs, and interrupt transfers with the same devices, and isochronous ones at high speed and behind hubs; `hw/ip/usb_ehci/doc/architecture.md` lists what is still to come.
The starting point for the link and transaction layers was imported (`hw/vendor/elixir_hls_usb_host`), unchanged except for SPDX headers.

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
│     ├──rtl
│     ├──dv                            => Verilator unit tests, run.sh and lint.sh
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

## Tests and lint

The tests and lint use Pavona's primitives, rules and tools, from a Pavona checkout next to this repository or wherever `PAVONA` says:

```sh
export PAVONA=$HOME/pavona/pavona
hw/ip/usb_ehci/dv/lint.sh   # Verible and Verilator, with Pavona's rules
hw/ip/usb_ehci/dv/run.sh    # every unit test, or those named
```

They need Pavona's Python environment in `.venv`, and the Verilator that its Bazel build makes, which any Verilator simulation in Pavona builds.
`lint.sh` also needs `verible-verilog-lint`, from `PATH` or named by `VERIBLE_LINT`.
A test is a `<name>_tb.core` with a `<name>_tb.sv` in `dv/` that prints `PASS <name>_tb`; the scripts find it by its name.
The output goes to `build/`.

`hw/ip/usb_ehci/dv/upstream_bench.sh` runs the testbench of the project the link layer was imported from, on the imported files and on the rewritten ones that replace them.
It needs Icarus Verilog (`iverilog` and `vvp` in `PATH`; tested with 14.0 devel, upstream uses 12), the Pavona checkout for its assertion macros, and network access the first time, to fetch the testbench and LiteX at fixed commits into `build/`.
It takes about 20 seconds.
See [what it shows](hw/ip/usb_ehci/doc/architecture.md#steps) and what it doesn't.

## Generated files

The register block and its documentation are generated with Pavona's `regtool` from a Pavona checkout, whose Python environment provides its dependencies:

```sh
PAVONA=$HOME/pavona/pavona
$PAVONA/.venv/bin/python $PAVONA/util/regtool.py -r -t hw/ip/usb_ehci/rtl hw/ip/usb_ehci/data/usb_ehci.hjson
$PAVONA/.venv/bin/python $PAVONA/util/regtool.py -d hw/ip/usb_ehci/data/usb_ehci.hjson
$PAVONA/.venv/bin/python $PAVONA/util/regtool.py --interfaces hw/ip/usb_ehci/data/usb_ehci.hjson
```

The first makes `rtl/usb_ehci_reg_pkg.sv` and `rtl/usb_ehci_reg_top.sv`.
The output of the others goes between the `BEGIN CMDGEN` and `END CMDGEN` markers in `doc/registers.md` and `doc/interfaces.md`.

The imported RTL is refreshed with Pavona's `vendor.py`, which also applies the patches:

```sh
$PAVONA/.venv/bin/python $PAVONA/util/vendor.py hw/vendor/elixir_hls_usb_host.vendor.hjson
```

## Licence

Apache-2.0 (see [LICENSE](LICENSE)).
The imported files in `hw/vendor/elixir_hls_usb_host` are Apache-2.0 from their own author; see [hw/vendor/README.md](hw/vendor/README.md).
