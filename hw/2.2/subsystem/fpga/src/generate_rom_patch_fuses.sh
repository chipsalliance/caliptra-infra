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
template=src/fuse_ctrl/templates/otp_ctrl_mmap.hjson.tpl
rdl_template=src/fuse_ctrl/templates/otp_ctrl.rdl.tpl
generator="$ss_dir/tools/scripts/fuse_ctrl_script/gen_fuse_ctrl_partitions.py"

if [[ $(grep -c '^[[:space:]]*depth: "2048"$' "$ss_dir/$template") -ne 1 ]]; then
    echo "Expected the reference 2048-word OTP template; review the 2.2 override." >&2
    exit 1
fi
if [[ $(grep -c '^[[:space:]]*} ADDRESS \[11:0\];$' "$ss_dir/$rdl_template") -ne 1 ]]; then
    echo "Expected the reference 12-bit DIRECT_ACCESS_ADDRESS RDL template; review the 2.2 override." >&2
    exit 1
fi

mkdir -- "$output_dir"
mkdir -p -- "$output_dir/src/fuse_ctrl/"{data,doc,rtl} "$output_dir/src/integration/rtl"
cp -R -- "$ss_dir/src/fuse_ctrl/templates" "$output_dir/src/fuse_ctrl/"
cp -- "$script_dir/rom_patch_fuses.yml" "$output_dir/"

# Match the existing FPGA's 16 KiB OTP backing RAM (8192 native 16-bit words).
sed -i 's/depth: "2048"/depth: "8192"/' "$output_dir/$template"
# Match the widened 14-bit OtpByteAddrWidth in the generated RTL.
sed -i 's/} ADDRESS \[11:0\];/} ADDRESS [13:0];/' "$output_dir/$rdl_template"

cd -- "$output_dir"
PYTHONDONTWRITEBYTECODE=1 "${ROM_PATCH_FUSES_PYTHON:-python3}" "$generator" \
    -f "$output_dir/rom_patch_fuses.yml"
