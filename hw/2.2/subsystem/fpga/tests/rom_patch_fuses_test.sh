#!/usr/bin/env bash
# Licensed under the Apache-2.0 license

set -euo pipefail

if [[ $# -ne 1 ]]; then
    echo "Usage: $0 <caliptra-ss directory>" >&2
    exit 1
fi

fpga_dir=$(cd -- "$(dirname -- "$0")/.." && pwd)
ss_dir=$(cd -- "$1" && pwd)
test_dir=$(mktemp -d)
trap 'rm -r -- "$test_dir"' EXIT

before=$(sha256sum "$ss_dir"/src/fuse_ctrl/rtl/otp_ctrl*.sv \
    "$ss_dir/src/fuse_ctrl/rtl/otp_ctrl.rdl" \
    "$ss_dir/src/fuse_ctrl/data/otp_ctrl_mmap.hjson")
bash "$fpga_dir/src/apply_rom_patch_fuses.sh" "$ss_dir" "$test_dir/output" \
    >"$test_dir/patch.log" 2>&1 || { cat "$test_dir/patch.log" >&2; exit 1; }
[[ $(sha256sum "$ss_dir"/src/fuse_ctrl/rtl/otp_ctrl*.sv \
    "$ss_dir/src/fuse_ctrl/rtl/otp_ctrl.rdl" \
    "$ss_dir/src/fuse_ctrl/data/otp_ctrl_mmap.hjson") == "$before" ]]

rtl="$test_dir/output/src/fuse_ctrl/rtl"
map="$test_dir/output/src/integration/rtl/fuse_ctrl_mmap.h"
grep -q 'NumVendorNonSecretFuses = 145;' "$rtl/otp_ctrl_part_pkg.sv"
grep -q 'NumVendorSecretFuses = 16;' "$rtl/otp_ctrl_part_pkg.sv"
grep -q 'OtpByteAddrWidth = 14;' "$rtl/otp_ctrl_reg_pkg.sv"
[[ $(grep -Ec 'CPTRA_SS_VENDOR_SPECIFIC_NON_SECRET_FUSE_[0-9]+ =' "$map") -eq 145 ]]

# The appended patch space must not move any of the original 16 entries.
for ((i = 0; i < 145; i++)); do
    printf -v address '0x%04X' "$((0xab8 + i * 32))"
    grep -q "CPTRA_SS_VENDOR_SPECIFIC_NON_SECRET_FUSE_$i = $address," "$map"
done
grep -q 'CPTRA_SS_LOCK_HEK_PROD_0_RATCHET_SEED = 0x1CE0,' "$map"
grep -q '} ADDRESS \[13:0\];' "$rtl/otp_ctrl.rdl"
test -s "$test_dir/output/src/fuse_ctrl/data/otp_ctrl_mmap.hjson"

if bash "$fpga_dir/src/apply_rom_patch_fuses.sh" "$ss_dir" "$test_dir/output" \
    >"$test_dir/repeated.log" 2>&1; then
    echo "Patching unexpectedly overwrote an existing output directory." >&2
    exit 1
fi
grep -q 'File exists' "$test_dir/repeated.log"
echo "PASS: expanded fuse capacity, preserved offsets, RTL widths, and non-destructive patching"
