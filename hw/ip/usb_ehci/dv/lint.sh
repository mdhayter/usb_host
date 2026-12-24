#!/usr/bin/env bash
# Copyright Mark Hayter.
# Licensed under the Apache License, Version 2.0, see LICENSE for details.
# SPDX-License-Identifier: Apache-2.0
#
# Lint usb_ehci: Verible's style rules on every SystemVerilog file, and Verilator's warnings on
# every *_tb.core in dv, which between them take in all the RTL. Both with Pavona's rules.
#   hw/ip/usb_ehci/dv/lint.sh
# See env.sh for the settings. VERIBLE_LINT names verible-verilog-lint if it is not in PATH.
# shellcheck disable=SC2154 # ip, pavona, build, llvm and vc are set by env.sh
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/env.sh"

verible=${VERIBLE_LINT:-verible-verilog-lint}
command -v "$verible" > /dev/null || die "no verible-verilog-lint: set VERIBLE_LINT"

failed=0
mapfile -t files < <(find "$ip" -name '*.sv' -o -name '*.svh' | sort)
[[ ${#files[@]} -gt 0 ]] || die "no SystemVerilog files in $ip"
rules=$pavona/hw/lint/tools/veriblelint
"$verible" --rules_config "$rules/lowrisc-styleguide.rules.verible_lint" \
  --waiver_files "$rules/common.vbl" "${files[@]}" || failed=1

linted=$build/lint/files
rm -rf "$build/lint"
mkdir -p "$build/lint"
for core in "$ip"/dv/*_tb.core; do
  tb=$(basename "$core" .core)
  setup_core "lowrisc:dv:$tb" "$build/lint/$tb"
  (cd "$(dirname "$vc")" && verilator --lint-only --timing -Wall -f "$vc" --top-module "$tb") ||
    failed=1
  grep -oE '[^/ ]+\.svh?$' "$vc" >> "$linted" || true
done

# RTL that no test takes in would not be linted by Verilator.
for f in "$ip"/rtl/*.sv; do
  grep -qx "$(basename "$f")" "$linted" || {
    echo "$f: not in any test's file list, so Verilator does not see it"
    failed=1
  }
done
[[ $failed -eq 0 ]] || die "lint failed"
echo "lint clean: ${#files[@]} files"
