#!/bin/bash
# Licensed under the Apache-2.0 license

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CI_TOOLS="${REPO_ROOT}/ci-tools"

# Build from within ci-tools so the pinned rust-toolchain.toml is used
cd "${CI_TOOLS}"
cargo build --quiet --locked -p caliptra-file-header-fix
TARGET_DIR="${CARGO_TARGET_DIR:-${CI_TOOLS}/target}"

# The tool operates on the current working directory
cd "${REPO_ROOT}"
exec "${TARGET_DIR}/debug/caliptra-file-header-fix" "$@"
