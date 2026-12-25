#!/usr/bin/env bash
# Copyright Mark Hayter.
# Licensed under the Apache License, Version 2.0, see LICENSE for details.
# SPDX-License-Identifier: Apache-2.0
#
# Build and run usb_ehci's unit tests with Verilator.
#   hw/ip/usb_ehci/dv/run.sh [test...]     default: every *_tb.core in this directory
# See env.sh for the settings. Fails unless every test prints PASS and exits normally.
# shellcheck disable=SC2154 # ip, pavona, build, llvm and vc are set by env.sh
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh"

tests=("$@")
if [[ ${#tests[@]} -eq 0 ]]; then
  for core in "$ip"/dv/*_tb.core; do
    tests+=("$(basename "$core" .core)")
  done
fi
for tb in "${tests[@]}"; do
  [[ -f $ip/dv/$tb.core ]] || die "no test $tb"
done
[[ -x $llvm/clang++ ]] || die "no compiler in $llvm"

failed=()
for tb in "${tests[@]}"; do
  dir=$build/$tb
  setup_core "lowrisc:dv:$tb" "$dir"
  # prim_assert.sv leaves the assertions out for Verilator, but this Verilator can run them. This
  # changes the build's own copy.
  asserts=("$dir"/fusesoc/*/sim-verilator/src/lowrisc_prim_assert_*/rtl/prim_assert.sv)
  if [[ -f ${asserts[0]} ]]; then
    sed -i 's/^`ifdef VERILATOR$/`ifdef NO_ASSERTIONS/' "${asserts[0]}"
    grep -q '^`ifdef NO_ASSERTIONS$' "${asserts[0]}" || die "can't turn the assertions on for $tb"
  elif grep -rqs '`include "prim_assert' "$dir/fusesoc"; then
    die "no prim_assert.sv for $tb"
  fi
  # -Wno-lint: Pavona's assertions have warnings, and lint.sh is the check of ours.
  if ! (cd "$(dirname "$vc")" && verilator --binary --timing --assert -Wno-lint -j 0 -f "$vc" \
    --top-module "$tb" --Mdir "$dir/obj" \
    -MAKEFLAGS "CXX=$llvm/clang++ LINK=$llvm/clang++ AR=$llvm/llvm-ar") > "$dir/build.log" 2>&1; then
    tail -40 "$dir/build.log"
    failed+=("$tb (build)")
    continue
  fi
  status=0
  "$dir/obj/V$tb" > "$dir/run.log" 2>&1 || status=$?
  cat "$dir/run.log"
  if [[ $status -ne 0 ]] || ! grep -q "^PASS $tb$" "$dir/run.log" ||
    grep -qE '^(FAIL|ERROR)' "$dir/run.log"; then
    failed+=("$tb")
  fi
done
[[ ${#failed[@]} -eq 0 ]] || die "failed: ${failed[*]}"
echo "${#tests[@]} tests passed"
