#!/bin/bash
# Licensed under the Apache-2.0 license
#
# Runs the axi_fixed_burst_split testbenches with Verilator 5.
#   run.sh split      testbench manager and subordinate
#   run.sh dma-split  the AXI manager of the Caliptra DMA (needs the hw/2.1/caliptra-ss submodule)
set -euo pipefail
cd "$(dirname "$0")"
out=${OUT:-build}/${1:-}
flags="--binary --timing -j 8 --assert -Wno-fatal -Wno-WIDTH -Wno-UNOPTFLAT -Wno-CASEINCOMPLETE -Wno-UNUSED -Wno-TIMESCALEMOD"
rtl=../../../caliptra-ss/third_party/caliptra-rtl/src
case ${1:-} in
  split)
    top=axi_fixed_burst_split_tb
    srcs="../src/axi_fixed_burst_split.sv axi_tb_mgr.sv axi_tb_sub.sv $top.sv"
    ;;
  dma-split)
    top=axi_dma_split_tb
    srcs="+incdir+$rtl/caliptra_prim/rtl +incdir+$rtl/libs/rtl $rtl/axi/rtl/axi_pkg.sv $rtl/axi/rtl/axi_if.sv
      $rtl/axi/rtl/axi_dma_req_if.sv $rtl/libs/rtl/skidbuffer.v $rtl/axi/rtl/axi_mgr_rd.sv $rtl/axi/rtl/axi_mgr_wr.sv
      ../src/axi_fixed_burst_split.sv axi_tb_dma.sv axi_tb_sub.sv $top.sv"
    ;;
  *)
    echo "usage: run.sh split|dma-split" >&2
    exit 1
    ;;
esac
mkdir -p "$out"
verilator $flags --top "$top" -Mdir "$out" $srcs > "$out/build.log" 2>&1 || { tail -20 "$out/build.log" >&2; exit 1; }
"$out/V$top" | tee "$out/run.log"
grep -q '^PASS$' "$out/run.log"
