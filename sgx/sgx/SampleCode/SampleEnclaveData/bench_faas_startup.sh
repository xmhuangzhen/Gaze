#!/usr/bin/env bash
# Interleaved pure-SGX startup timeline: eager SGX versus GAZE, before data access.
set -Eeuo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SGX_ROOT="$(cd "$HERE/../.." && pwd)"
SGX_SDK="${SGX_SDK:-$SGX_ROOT/sgxsdk}"
OUT="${OUT:-$HERE/results/faas_startup_$(date +%Y%m%d_%H%M%S)}"
REGION_MIB="${REGION_MIB:-16}"
N="${N:-100}"
K="${K:-12}"
PREPARE_SDK="${PREPARE_SDK:-1}"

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

SGX_SDK="$(cd "$SGX_SDK" && pwd)"
# shellcheck disable=SC1090
set +u
source "$SGX_SDK/environment"
set -u

if [[ "$PREPARE_SDK" == 1 ]]; then
    SGX_SDK="$SGX_SDK" "$HERE/prepare_bench_sdk.sh"
fi

mkdir -p "$OUT/build-logs" "$OUT/run-logs" "$OUT/staged"
OUT="$(cd "$OUT" && pwd)"
CSV="$OUT/results.csv"
RUN_LIBRARY_PATH="$SGX_SDK/sdk_libs:$SGX_SDK/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

echo "repetition,mode,region_mib,k,creation_us,handler_registration_us,before_read_us,enclave_alloc_us,measured_pages_us,lazy_region_setup_us,runtime_contexts_us,einit_us,image_total_us" >"$CSV"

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
    env LD_LIBRARY_PATH="$RUN_LIBRARY_PATH" ldd "$stage/app" >"$stage/ldd.log"
    awk '/not found/ { missing=1 } END { exit missing }' "$stage/ldd.log" ||
        die "unresolved runtime library for $mode"
}

extract_value() {
    local line="$1"
    local key="$2"
    awk -v key="$key" '{
        for (i = 1; i <= NF; ++i) {
            split($i, pair, "=")
            if (pair[1] == key) {
                print pair[2]
                exit
            }
        }
    }' <<<"$line"
}

run_one() {
    local repetition="$1"
    local mode="$2"
    local stage="$OUT/staged/$mode"
    local tag="${mode}_${REGION_MIB}m_k${K}_r${repetition}"
    local stdout_log="$OUT/run-logs/$tag.out"
    local stderr_log="$OUT/run-logs/$tag.err"
    local app_line loader_line

    echo "running repetition=$repetition mode=$mode"
    (
        cd "$stage"
        env LD_LIBRARY_PATH="$RUN_LIBRARY_PATH" SGX_STARTUP_TIMELINE=1 \
            ./app 0 sequential "$repetition" startup
    ) >"$stdout_log" 2>"$stderr_log" ||
        die "run failed: $tag"

    app_line="$(awk '/^SGX_APP_STARTUP / { print; exit }' "$stdout_log")"
    loader_line="$(awk '/^SGX_LOADER_STARTUP / { print; exit }' "$stderr_log")"
    [[ -n "$app_line" ]] || die "missing SGX_APP_STARTUP in $stdout_log"
    [[ -n "$loader_line" ]] || die "missing SGX_LOADER_STARTUP in $stderr_log"

    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
        "$repetition" "$mode" "$REGION_MIB" "$K" \
        "$(extract_value "$app_line" creation_us)" \
        "$(extract_value "$app_line" handler_registration_us)" \
        "$(extract_value "$app_line" before_read_us)" \
        "$(extract_value "$loader_line" enclave_alloc_us)" \
        "$(extract_value "$loader_line" measured_pages_us)" \
        "$(extract_value "$loader_line" lazy_region_setup_us)" \
        "$(extract_value "$loader_line" runtime_contexts_us)" \
        "$(extract_value "$loader_line" einit_us)" \
        "$(extract_value "$loader_line" image_total_us)" >>"$CSV"
}

build_one eager
build_one gaze

for repetition in $(seq 1 "$N"); do
    if (( repetition % 2 == 1 )); then
        run_one "$repetition" eager
        run_one "$repetition" gaze
    else
        run_one "$repetition" gaze
        run_one "$repetition" eager
    fi
done

echo "results: $CSV"
