# Copyright Mark Hayter.
# Licensed under the Apache License, Version 2.0, see LICENSE for details.
# SPDX-License-Identifier: Apache-2.0
#
# shellcheck shell=bash
# shellcheck disable=SC2034 # the variables are used by the scripts that source this file
#
# Common part of run.sh and lint.sh, sourced by them: finds the Pavona checkout and its tools.
# Sets repo, ip, pavona, build and PATH, and defines setup_core.
#   PAVONA              the Pavona checkout (default: ../pavona, next to this repository)
#   PAVONA_OUTPUT_BASE  its Bazel output base, to skip asking Bazel (which waits while another
#                       Bazel command runs)

die() {
  echo "$(basename "$0"): $*" >&2
  exit 1
}

ip=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
repo=$(cd "$ip/../../.." && pwd)
build=$repo/build/usb_ehci

pavona=${PAVONA:-$repo/../pavona}
[[ -f $pavona/hw/lint/common.core ]] || die "no Pavona checkout at $pavona: set PAVONA"
pavona=$(cd "$pavona" && pwd)
[[ -f $pavona/.venv/bin/activate ]] || die "no Python environment at $pavona/.venv"
# shellcheck source=/dev/null
source "$pavona/.venv/bin/activate"

# The Verilator that Pavona's Bazel build makes.
output_base=${PAVONA_OUTPUT_BASE:-$(cd "$pavona" && ./bazelisk.sh info output_base 2>/dev/null)} ||
  die "Bazel does not run in $pavona"
verilator_dirs=("$output_base"/execroot/_main/bazel-out/k8-opt-exec-*/bin/third_party/verilator/copy_build_verilator/build_verilator)
[[ -x ${verilator_dirs[0]}/bin/verilator ]] ||
  die "no Verilator in $output_base: run any Verilator simulation in Pavona once"
export VERILATOR_ROOT=${verilator_dirs[0]}/share/verilator
export PATH=${verilator_dirs[0]}/bin:$PATH
# That Verilator names Bazel's compiler wrapper by a path relative to Bazel's execroot; run.sh uses
# the same toolchain's compiler directly.
llvm=$output_base/external/+pavona_llvm+llvm_toolchain_llvm/bin

# setup_core CORE DIR: resolves a core's files with FuseSoC. Sets vc to the Verilator file list.
setup_core() {
  local core=$1 dir=$2
  rm -rf "$dir"
  mkdir -p "$dir"
  (cd "$pavona" && fusesoc --cores-root hw --cores-root "$repo/hw" run \
    --mapping=lowrisc:prim_generic:all:0.1 --build-root "$dir/fusesoc" \
    --setup --target=sim "$core") > "$dir/setup.log" 2>&1 || {
    tail -20 "$dir/setup.log" >&2
    die "FuseSoC failed for $core"
  }
  local lists=("$dir"/fusesoc/*/sim-verilator/*.vc)
  [[ -f ${lists[0]} ]] || die "FuseSoC wrote no file list for $core"
  vc=${lists[0]}
}
