#!/usr/bin/env bash
# Copyright Mark Hayter.
# Licensed under the Apache License, Version 2.0, see LICENSE for details.
# SPDX-License-Identifier: Apache-2.0
#
# Run the elixir-hls testbench (test/bench in the repository the RTL was imported from), which
# drives the whole link layer on a ULPI PHY model and compares every step with a log:
#   hw/ip/usb_ehci/dv/upstream_bench.sh
# - vendored: on the imported files in hw/vendor/elixir_hls_usb_host.
# - rewritten: the same with each file that has a wrapper in dv/upstream replaced by it. A wrapper
#   is <file>.sv, named after the imported <file>.v, with that file's module name and ports around
#   the rewritten module in rtl/. Run only if there are wrappers.
# Fetches the testbench at the imported commit, and LiteX, into build/. Needs git, Python with venv,
# Icarus Verilog (iverilog and vvp in PATH), and a Pavona checkout for its assertion macros: PAVONA
# names it (default: ../pavona, next to this repository). A failed assertion fails the run. The unit
# tests can't check them, since Pavona's macros are empty in Verilator. Icarus Verilog has no
# concurrent assertions, so those of the initial values are the ones checked.
set -euo pipefail

die() {
  echo "$(basename "$0"): $*" >&2
  exit 1
}

url=https://github.com/elixir-hls/atomvm-tang25k-usb-host
ip=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
repo=$(cd "$ip/../../.." && pwd)
build=$repo/build/upstream_bench
vendored=$repo/hw/vendor/elixir_hls_usb_host/rtl
pavona=${PAVONA:-$repo/../pavona}
prim_rtl=$pavona/hw/ip/prim/rtl
[[ -f $prim_rtl/prim_assert.sv ]] || die "no Pavona checkout at $pavona: set PAVONA"
prim_rtl=$(cd "$prim_rtl" && pwd)
generic_rtl=$prim_rtl/../../prim_generic/rtl
for tool in git python3 iverilog vvp; do
  command -v "$tool" > /dev/null || die "no $tool in PATH"
done

# The testbench, at the commit the RTL was imported from.
rev=$(sed -n 's/^ *rev: *\([0-9a-f]\{40\}\).*/\1/p' "$repo/hw/vendor/elixir_hls_usb_host.lock.hjson")
[[ ${#rev} -eq 40 ]] || die "no commit in elixir_hls_usb_host.lock.hjson"
src=$build/src
if [[ $(git -C "$src" rev-parse --verify -q HEAD 2>/dev/null || true) != "$rev" || ! -d $src/.git ]]; then
  rm -rf "$src"
  git init -q "$src"
  git -C "$src" fetch -q --depth 1 "$url" "$rev"
  git -C "$src" checkout -q FETCH_HEAD
fi
[[ -z $(git -C "$src" status --porcelain) ]] || die "$src has local changes: delete it"
bench=$src/test/bench

# LiteX, which generates the logic around the link layer.
requirements=$ip/dv/upstream/requirements.txt
if ! cmp -s "$requirements" "$build/venv/requirements.txt"; then
  rm -rf "$build/venv"
  python3 -m venv "$build/venv"
  "$build/venv/bin/pip" install -q --disable-pip-version-check -r "$requirements"
  cp "$requirements" "$build/venv/requirements.txt"
fi

soc=$build/soc
rm -rf "$soc" "$build"/run-*
mkdir -p "$soc"
PYTHONDONTWRITEBYTECODE=1 "$build/venv/bin/python" "$bench/gen_bench.py" ref "$soc" \
  > "$soc/gen.log" 2>&1 || {
  tail -20 "$soc/gen.log" >&2
  die "gen_bench.py failed"
}
mapfile -t names < <(sed 's#.*/##; s#\.v$##' "$soc/sources.txt")
[[ ${#names[@]} -gt 0 ]] || die "gen_bench.py names no sources"

startup='^reg write (04 (61|41)|07 08|0a 06|0d 03|10 03)$'

# simulate VARIANT FILE...: runs the testbench on these files, and compares its log.
simulate() {
  local dir=$build/run-$1
  shift
  # The testbench reads the memories' contents from its directory.
  cp -r "$soc" "$dir"
  cd "$dir"
  # -gsupported-assertions: skip the concurrent ones. -s: without it, the modules in rtl/ that the
  # bench doesn't use would be tops too.
  iverilog -g2012 -gsupported-assertions -s tb_host_bench -I . -I "$prim_rtl" -o bench.vvp "$bench/tb_host_bench.v" \
    "$bench/ulpi_phy_model.v" top.v "$@" > build.log 2>&1 || {
    cat build.log
    return 1
  }
  # It takes about 15 seconds. The limit is for a simulation that never ends.
  timeout 300 vvp -n bench.vvp +log=bench.log > run.log 2>&1 || {
    tail -20 run.log
    echo "the simulation failed or took more than 300 seconds"
    return 1
  }
  if grep "ASSERT FAILED" run.log; then
    return 1
  fi
  # The adapter writes the PHY's control registers by itself after a reset, and the original does
  # not. Its writes there have values that the software never writes.
  diff <(grep -vE "$startup" "$bench/expected.log") <(grep -vE "$startup" bench.log)
}

files=()
rewritten=()
wrapped=()
for name in "${names[@]}"; do
  [[ -f $vendored/$name.v ]] || die "$name.v is not vendored"
  files+=("$vendored/$name.v")
  if [[ -f $ip/dv/upstream/$name.sv ]]; then
    rewritten+=("$ip/dv/upstream/$name.sv")
    wrapped+=("$name")
  else
    rewritten+=("$vendored/$name.v")
  fi
done
wrappers=("$ip"/dv/upstream/*.sv)
[[ -e ${wrappers[0]} ]] || wrappers=()
[[ ${#wrappers[@]} -eq ${#wrapped[@]} ]] ||
  die "a wrapper in dv/upstream is not named after a file the testbench uses: ${names[*]}"

declare -A pids
simulate vendored "${files[@]}" > "$build/vendored.log" 2>&1 &
pids[vendored]=$!
if [[ ${#wrapped[@]} -gt 0 ]]; then
  rtl=("$generic_rtl"/prim_flop.sv "$generic_rtl"/prim_flop_2sync.sv "$ip"/rtl/*_pkg.sv)
  for f in "$ip"/rtl/*.sv; do
    [[ $f == *_pkg.sv ]] || rtl+=("$f")
  done
  simulate rewritten "${rtl[@]}" "${rewritten[@]}" > "$build/rewritten.log" 2>&1 &
  pids[rewritten]=$!
fi
failed=0
for variant in "${!pids[@]}"; do
  if wait "${pids[$variant]}"; then
    echo "PASS $variant"
  else
    echo "FAIL $variant:"
    head -40 "$build/$variant.log"
    failed=1
  fi
done
echo "rewritten: ${#wrapped[@]} of ${#names[@]} files (${wrapped[*]:-none})"
exit $failed
