#!/usr/bin/env bash
# Licensed under the Apache-2.0 license

set -euo pipefail

if [[ $# -ne 2 ]]; then
    echo "Usage: $0 <caliptra-ss directory> <new output directory>" >&2
    exit 1
fi

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
ss_dir=$(cd -- "$1" && pwd)
output_dir=$(realpath -m -- "$2")

mkdir -- "$output_dir"
for file in \
    src/fuse_ctrl/rtl/otp_ctrl_part_pkg.sv \
    src/fuse_ctrl/rtl/otp_ctrl_reg_pkg.sv \
    src/fuse_ctrl/rtl/otp_ctrl_core_reg_top.sv \
    src/fuse_ctrl/rtl/otp_ctrl_prim_reg_top.sv \
    src/fuse_ctrl/rtl/otp_ctrl.rdl \
    src/fuse_ctrl/data/otp_ctrl_mmap.hjson \
    src/integration/rtl/fuse_ctrl_mmap.h; do
    mkdir -p -- "$output_dir/$(dirname -- "$file")"
    cp -- "$ss_dir/$file" "$output_dir/$file"
done
cp -- "$script_dir/rom_patch_fuses.yml" "$output_dir/"
patch --batch --forward --fuzz=0 -p1 -d "$output_dir" < "$script_dir/rom_patch_fuses.patch"
