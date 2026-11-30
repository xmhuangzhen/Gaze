#!/usr/bin/env bash
# Reproducible SGX1-style eager / EDMM / EACCEPTCOPY / Gaze matrix.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SGX_ROOT="$(cd "$HERE/../.." && pwd)"
SGX_SDK="${SGX_SDK:-$SGX_ROOT/sgxsdk}"
OUT="${OUT:-$HERE/results/sgx_matrix_$(date +%Y%m%d_%H%M%S)}"
SIZES_MIB="${SIZES_MIB:-1 16 64 128}"
KS="${KS:-12 13 14 15 16}"
ACCESS_PCTS="${ACCESS_PCTS:-1 10 50 100}"
PATTERNS="${PATTERNS:-sequential random}"
MODES="${MODES:-eager edmm nohash gaze}"
N="${N:-20}"
SEED="${SEED:-1}"
PREPARE_SDK="${PREPARE_SDK:-0}"

mkdir -p "$OUT/build-logs" "$OUT/run-logs"
CSV="$OUT/results.csv"

[[ -f "$SGX_SDK/environment" ]] || {
    echo "error: set SGX_SDK to the modified SDK installation" >&2
    exit 1
}
# shellcheck disable=SC1090
set +u
source "$SGX_SDK/environment"
set -u

if [[ "$PREPARE_SDK" == 1 ]]; then
    ENABLE_UNSAFE=1 SGX_SDK="$SGX_SDK" "$HERE/prepare_bench_sdk.sh"
fi

cd "$HERE"
header_written=0
for size in $SIZES_MIB; do
    for mode in $MODES; do
        mode_ks="12"
        [[ "$mode" == gaze || "$mode" == nohash ]] && mode_ks="$KS"
        for k in $mode_ks; do
            tag="${mode}_${size}m_k${k}"
            echo "building $tag"
            make -C "$HERE" clean >"$OUT/build-logs/$tag.log" 2>&1
            make -C "$HERE" BENCH=1 BENCH_MODE="$mode" \
                BENCH_REGION_MIB="$size" GENHASH_PAGE_SHIFT="$k" \
                >>"$OUT/build-logs/$tag.log" 2>&1

            run_patterns="$PATTERNS"
            run_pcts="$ACCESS_PCTS"
            if [[ "$k" -gt 12 && ( "$mode" == gaze || "$mode" == nohash ) ]]; then
                run_patterns="sequential"
                run_pcts="0"  # creation-only: Linux EAUG remains 4 KiB fault-granular
            fi
            for pattern in $run_patterns; do
                for pct in $run_pcts; do
                    for rep in $(seq 1 "$N"); do
                        run_tag="${tag}_${pattern}_p${pct}_r${rep}"
                        if ! "$HERE/app" "$pct" "$pattern" "$((SEED + rep - 1))" \
                            >"$OUT/run-logs/$run_tag.out" \
                            2>"$OUT/run-logs/$run_tag.err"; then
                            echo "failed: $run_tag (see run log)" >&2
                            exit 1
                        fi
                        if [[ "$header_written" == 0 ]]; then
                            printf 'repetition,' >"$CSV"
                            awk '/^mode,/ {print; exit}' "$OUT/run-logs/$run_tag.out" >>"$CSV"
                            header_written=1
                        fi
                        printf '%s,' "$rep" >>"$CSV"
                        awk '/^(eager|edmm|nohash|gaze),/ {print; exit}' \
                            "$OUT/run-logs/$run_tag.out" >>"$CSV"
                    done
                done
            done
        done
    done
done

awk -F, '
NR == 1 { next }
$2 == "eager" && ($14 != 0 || $15 != 0 || $16 != 0) { bad=1 }
$2 == "edmm" && ($13 != $12 || $15 != $12 || $16 != 0) { bad=1 }
$2 == "nohash" && $4 == 12 && ($14 != 0 || $13 != $16) { bad=1 }
$2 == "gaze" && $4 == 12 && ($14 != $13 || $13 != $16) { bad=1 }
$4 > 12 && $5 != 0 { bad=1 }
END { exit bad }
' "$CSV" || {
    echo "error: counter invariant failed; inspect $CSV" >&2
    exit 1
}

echo "results: $CSV"
