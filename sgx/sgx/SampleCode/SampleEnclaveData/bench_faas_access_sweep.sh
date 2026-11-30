#!/usr/bin/env bash
# Interleaved 1 MiB pure-SGX access sweep: eager, nohash, and GAZE.
set -Eeuo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SGX_ROOT="$(cd "$HERE/../.." && pwd)"
SGX_SDK="${SGX_SDK:-$SGX_ROOT/sgxsdk}"
OUT="${OUT:-$HERE/results/faas_access_1m_$(date +%Y%m%d_%H%M%S)}"
REGION_MIB="${REGION_MIB:-1}"
ACCESS_PCTS="${ACCESS_PCTS:-10 20 30 40 50 60 70 80 90 100}"
N="${N:-20}"
K="${K:-12}"
PREPARE_SDK="${PREPARE_SDK:-1}"
WARMUP="${WARMUP:-1}"
MODES=(eager nohash gaze)

die() {
    echo "error: $*" >&2
    exit 1
}

[[ -f "$SGX_SDK/environment" ]] ||
    die "set SGX_SDK to the modified SDK installation"
[[ "$REGION_MIB" =~ ^[1-9][0-9]*$ ]] || die "REGION_MIB must be positive"
[[ "$N" =~ ^[1-9][0-9]*$ ]] || die "N must be positive"
[[ "$K" =~ ^[0-9]+$ ]] && (( K >= 12 && K <= 18 )) ||
    die "K must be in 12..18"

read -r -a PCTS <<<"$ACCESS_PCTS"
for pct in "${PCTS[@]}"; do
    [[ "$pct" =~ ^[0-9]+$ ]] && (( pct >= 1 && pct <= 100 )) ||
        die "access percentages must be in 1..100"
done

SGX_SDK="$(cd "$SGX_SDK" && pwd)"
# shellcheck disable=SC1090
set +u
source "$SGX_SDK/environment"
set -u

if [[ "$PREPARE_SDK" == 1 ]]; then
    ENABLE_UNSAFE=1 SGX_SDK="$SGX_SDK" "$HERE/prepare_bench_sdk.sh"
fi

mkdir -p "$OUT/build-logs" "$OUT/run-logs" "$OUT/staged"
OUT="$(cd "$OUT" && pwd)"
CSV="$OUT/results.csv"
RUN_LIBRARY_PATH="$SGX_SDK/sdk_libs:$SGX_SDK/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

echo "repetition,mode,region_mib,k,access_percent,pattern,seed,creation_us,first_touch_us,end_to_end_us,region_pages,requested_pages,accepted_pages,hash_groups,eaccept_count,eacceptcopy_count,checksum" >"$CSV"
printf 'region_mib=%s\nk=%s\nn=%s\naccess_pcts=%s\n' \
    "$REGION_MIB" "$K" "$N" "$ACCESS_PCTS" >"$OUT/config.txt"

build_one() {
    local mode="$1"
    local stage="$OUT/staged/$mode"
    local build_log="$OUT/build-logs/${mode}_${REGION_MIB}m_k${K}.log"

    echo "building mode=$mode region=${REGION_MIB}MiB k=$K"
    mkdir -p "$stage"
    make -C "$HERE" clean >"$build_log" 2>&1
    make -C "$HERE" BENCH=1 BENCH_MODE="$mode" \
        BENCH_REGION_MIB="$REGION_MIB" GENHASH_PAGE_SHIFT="$K" \
        >>"$build_log" 2>&1
    [[ -x "$HERE/app" && -f "$HERE/enclave.signed.so" ]] ||
        die "build did not produce app and enclave.signed.so for $mode"
    cp "$HERE/app" "$stage/app"
    cp "$HERE/enclave.signed.so" "$stage/enclave.signed.so"
    chmod +x "$stage/app"
    stat -c 'signed_enclave_bytes=%s' "$stage/enclave.signed.so" >"$stage/storage.txt"
    env LD_LIBRARY_PATH="$RUN_LIBRARY_PATH" ldd "$stage/app" >"$stage/ldd.log"
    awk '/not found/ { missing=1 } END { exit missing }' "$stage/ldd.log" ||
        die "unresolved runtime library for $mode"
}

run_one() {
    local repetition="$1"
    local pct="$2"
    local mode="$3"
    local record="$4"
    local stage="$OUT/staged/$mode"
    local tag="${mode}_${REGION_MIB}m_k${K}_p${pct}_r${repetition}"
    local stdout_log="$OUT/run-logs/$tag.out"
    local stderr_log="$OUT/run-logs/$tag.err"
    local row

    echo "running repetition=$repetition access=$pct% mode=$mode"
    (
        cd "$stage"
        env LD_LIBRARY_PATH="$RUN_LIBRARY_PATH" ./app "$pct" sequential "$repetition"
    ) >"$stdout_log" 2>"$stderr_log" ||
        die "run failed: $tag"

    row="$(awk -F, '$1 ~ /^(eager|nohash|gaze)$/ && NF == 16 { print; exit }' "$stdout_log")"
    [[ -n "$row" ]] || die "missing benchmark row in $stdout_log"
    if [[ "$record" == 1 ]]; then
        printf '%s,%s\n' "$repetition" "$row" >>"$CSV"
    fi
}

for mode in "${MODES[@]}"; do
    build_one "$mode"
done

if [[ "$WARMUP" == 1 ]]; then
    for mode in "${MODES[@]}"; do
        run_one 0 100 "$mode" 0
    done
fi

for repetition in $(seq 1 "$N"); do
    mode_offset=$(((repetition - 1) % ${#MODES[@]}))
    for pct in "${PCTS[@]}"; do
        for ((offset = 0; offset < ${#MODES[@]}; ++offset)); do
            mode_index=$(((mode_offset + offset) % ${#MODES[@]}))
            run_one "$repetition" "$pct" "${MODES[mode_index]}" 1
        done
    done
done

awk -F, '
NR == 1 { next }
$2 == "eager" && ($13 != 0 || $14 != 0 || $15 != 0 || $16 != 0) { bad=1 }
$2 == "nohash" && ($13 != $12 || $14 != 0 || $15 != 0 || $16 != $12) { bad=1 }
$2 == "gaze" && ($13 != $12 || $14 != $12 || $15 != 0 || $16 != $12) { bad=1 }
END { exit bad }
' "$CSV" || die "counter invariant failed; inspect $CSV"

echo "results: $CSV"
