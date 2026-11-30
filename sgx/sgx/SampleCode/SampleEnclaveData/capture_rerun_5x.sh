#!/usr/bin/env bash
# Compatibility entry point for the former debug-log capture script.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
export N="${N:-5}"
export SIZES_MIB="${SIZES_MIB:-1}"
export KS="${KS:-12}"
export ACCESS_PCTS="${ACCESS_PCTS:-100}"
export PATTERNS="${PATTERNS:-sequential}"
export MODES="${MODES:-gaze}"
exec "$HERE/bench_matrix.sh"
