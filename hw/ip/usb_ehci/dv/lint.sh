#!/usr/bin/env bash
# Copyright Mark Hayter.
# Licensed under the Apache License, Version 2.0, see LICENSE for details.
# SPDX-License-Identifier: Apache-2.0
#
# Lint usb_ehci: Verible's style rules on every SystemVerilog file, and Verilator's warnings on
# every *_tb.core in dv and on every module in rtl. Both with Pavona's rules.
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

rm -rf "$build/lint"
mkdir -p "$build/lint"

# Each top is linted in the background, half as many at a time as there are processors. A log file
# that is still there at the end belongs to one that failed.
jobs_max=$((($(nproc) + 1) / 2))
in_background() {
  local log=$build/lint/$1.log
  shift
  while [[ $(jobs -pr | wc -l) -ge $jobs_max ]]; do
    wait -n || true
  done
  ("$@" > "$log" 2>&1 && rm "$log") &
}
lint_top() {
  cd "$(dirname "$vc")" && verilator --lint-only --timing -Wall -f "$vc" --top-module "$1"
}
lint_tb() {
  setup_core "lowrisc:dv:$1" "$build/lint/$1"
  lint_top "$1"
}
for core in "$ip"/dv/*_tb.core; do
  tb=$(basename "$core" .core)
  in_background "$tb" lint_tb "$tb"
done

# Each module by itself, since Verilator says little about a module that its top doesn't use.
setup_core lowrisc:ip:usb_ehci "$build/lint/usb_ehci"
for f in "$ip"/rtl/*.sv; do
  name=$(basename "$f" .sv)
  if ! grep -qE "(^|/)$name\.sv$" "$vc"; then
    echo "$f: not in usb_ehci.core, so Verilator does not see it"
    failed=1
  elif [[ $name != *_pkg ]]; then
    in_background "$name" lint_top "$name"
  fi
done
wait
for log in "$build"/lint/*.log; do
  if [[ -f $log ]]; then
    cat "$log"
    failed=1
  fi
done
[[ $failed -eq 0 ]] || die "lint failed"
echo "lint clean: ${#files[@]} files"
