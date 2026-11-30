#!/bin/bash
#
# Benchmark MMLU inference cold-start with and without IMA lazy per-page hashing.
#
# Sweeps dataset ratio from 10% to 100% (step 10%), measuring overhead at
# each ratio.  Results are written to a TSV file for easy plotting.
#
# Flow:
#   1. Run ima_lazy_prepare.py on model dir (once)
#   2. For each ratio (10%, 20%, …, 100%):
#      a. drop_caches → MMLU inference on MODEL_RAW_DIR  (baseline, no lazy)
#      b. drop_caches → MMLU inference on MODEL_DIR      (IMA lazy)
#      c. compute overhead
#   3. Write results to OUTPUT_FILE
#
# Usage (requires root):
#   sudo bash mmlu_bench_gaze.sh <model_dir> <model_raw_dir> [mmlu_data_dir] \
#        [iterations] [max_tokens] [device] [batch_size] [output_file]
#
# Example:
#   sudo bash mmlu_bench_gaze.sh /data/models/tinyllama /data/models/tinyllama-raw \
#        ../dataset/mmlu 3 1 cpu 8 mmlu_overhead.tsv
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFER_PY="${SCRIPT_DIR}/mmlu_bench_gaze.py"
LAZY_PREPARE="${SCRIPT_DIR}/ima_lazy_prepare.py"

MODEL_DIR="${1:?Usage: $0 <model_dir> <model_raw_dir> [mmlu_data_dir] [iterations] [max_tokens] [device] [batch_size] [output_file]}"
MODEL_RAW_DIR="${2:?Usage: $0 <model_dir> <model_raw_dir> [mmlu_data_dir] [iterations] [max_tokens] [device] [batch_size] [output_file]}"
MMLU_DIR="${3:-${SCRIPT_DIR}/../dataset/mmlu}"
ITERATIONS="${4:-3}"
MAX_TOKENS="${5:-1}"
DEVICE="${6:-cpu}"
BATCH_SIZE="${7:-8}"
OUTPUT_FILE="${8:-${SCRIPT_DIR}/mmlu_overhead_results.tsv}"

RATIOS="0.1 0.2 0.3 0.4 0.5 0.6 0.7 0.8 0.9 1.0"

if [ "$(id -u)" -ne 0 ]; then
    echo "Error: must run as root (sudo)" >&2
    exit 1
fi

for d in "$MODEL_DIR" "$MODEL_RAW_DIR" "$MMLU_DIR"; do
    if [ ! -d "$d" ]; then
        echo "Error: directory not found: $d" >&2
        exit 1
    fi
done

for f in "$INFER_PY" "$LAZY_PREPARE"; do
    if [ ! -f "$f" ]; then
        echo "Error: script not found: $f" >&2
        exit 1
    fi
done

MODEL_DIR="$(realpath "$MODEL_DIR")"
MODEL_RAW_DIR="$(realpath "$MODEL_RAW_DIR")"
MMLU_DIR="$(realpath "$MMLU_DIR")"

MODEL_SIZE_BYTES=$(find "$MODEL_DIR" -type f ! -name '.ima.lazy.*' -printf '%s\n' | paste -sd+ | bc)
MODEL_SIZE_MB=$(echo "scale=1; $MODEL_SIZE_BYTES / 1024 / 1024" | bc)
MODEL_FILE_COUNT=$(find "$MODEL_DIR" -type f ! -name '.ima.lazy.*' | wc -l)

MINICONDA_DIR="$(realpath ../miniconda3)"
if [ ! -d "$MINICONDA_DIR" ]; then
    echo "Error: miniconda3 directory not found: $MINICONDA_DIR" >&2
    exit 1
fi

source "$MINICONDA_DIR/etc/profile.d/conda.sh"

# ── helpers ───────────────────────────────────────────────────────────

run_mmlu() {
    local model_path="$1"
    local ratio="$2"

    sync
    echo 3 > /proc/sys/vm/drop_caches
    sleep 0.2
    conda activate llm
    python3 "$INFER_PY" \
        --model-dir "$model_path" \
        --data-dir "$MMLU_DIR" \
        --ratio "$ratio" \
        --max-tokens "$MAX_TOKENS" \
        --device "$DEVICE" \
        --batch-size "$BATCH_SIZE"
}

extract() {
    local key="$1" output="$2"
    echo "$output" | grep "^${key}=" | head -1 | cut -d= -f2
}

avg() {
    local sum=0 n=0
    for v in "$@"; do
        sum=$(echo "$sum + $v" | bc)
        n=$((n + 1))
    done
    echo "scale=1; $sum / $n" | bc
}

# ── banner ────────────────────────────────────────────────────────────

echo ""
echo "======================================================================"
echo "  MMLU Inference — IMA Lazy Hashing Overhead Sweep"
echo "======================================================================"
echo ""
echo "  Model dir     : $MODEL_DIR"
echo "  Model raw dir : $MODEL_RAW_DIR"
echo "  Model size    : ${MODEL_SIZE_MB} MB  (${MODEL_FILE_COUNT} files)"
echo "  MMLU data     : $MMLU_DIR"
echo "  Device        : $DEVICE"
echo "  Max tokens    : $MAX_TOKENS"
echo "  Batch size    : $BATCH_SIZE"
echo "  Iterations    : $ITERATIONS"
echo "  Ratios        : $RATIOS"
echo "  Output file   : $OUTPUT_FILE"
IMA_STATUS="disabled"
[ -d /sys/kernel/security/ima ] && IMA_STATUS="enabled"
echo "  IMA           : $IMA_STATUS"
echo ""

# ── Phase 1: Lazy prepare (once) ─────────────────────────────────────

echo "[Phase 1] Running ima_lazy_prepare.py on ${MODEL_DIR}"
PREP_T0=$(date +%s%N)
python3 "$LAZY_PREPARE" --recursive --verbose "$MODEL_DIR"
PREP_T1=$(date +%s%N)
PREP_MS=$(echo "scale=1; ($PREP_T1 - $PREP_T0) / 1000000" | bc)
echo "  Lazy prepare completed in ${PREP_MS} ms"
echo ""

# ── Phase 2: Sweep ratios ────────────────────────────────────────────

# TSV header
printf "ratio\tnum_questions\tbaseline_total_ms\tbaseline_load_ms\tbaseline_infer_ms\tlazy_total_ms\tlazy_load_ms\tlazy_infer_ms\toverhead_total_ms\toverhead_total_pct\toverhead_infer_ms\toverhead_infer_pct\n" > "$OUTPUT_FILE"

echo "[Phase 2] Sweeping ratios: $RATIOS  (×${ITERATIONS} per point)"
echo ""

for RATIO in $RATIOS; do
    RATIO_PCT=$(echo "scale=0; $RATIO * 100 / 1" | bc)
    echo "──────────────────────────────────────────────────────────────────"
    echo "  Ratio: ${RATIO_PCT}%"
    echo "──────────────────────────────────────────────────────────────────"

    # ── baseline (raw, no IMA lazy) ───────────────────────────────────
    echo "  [baseline] raw model, drop caches → MMLU (×${ITERATIONS})"
    declare -a B_TOTAL=()
    declare -a B_LOAD=()
    declare -a B_INFER=()
    NUM_Q=""

    for i in $(seq 1 "$ITERATIONS"); do
        echo -n "    run ${i}: " >&2
        TMPOUT=$(mktemp)
        RC=0
        run_mmlu "$MODEL_RAW_DIR" "$RATIO" > "$TMPOUT" 2>&1 || RC=$?
        OUT=$(cat "$TMPOUT")
        rm -f "$TMPOUT"
        if [ $RC -ne 0 ]; then
            echo "FAILED (rc=$RC)" >&2
            echo "$OUT" >&2
            exit 1
        fi
        T=$(extract TOTAL_MS "$OUT")
        L=$(extract LOAD_MS "$OUT")
        I=$(extract INFER_MS "$OUT")
        NQ=$(extract NUM_QUESTIONS "$OUT")
        if [ -z "$T" ]; then
            echo "FAILED (no TOTAL_MS in output)" >&2
            echo "$OUT" >&2
            exit 1
        fi
        B_TOTAL+=("$T")
        B_LOAD+=("$L")
        B_INFER+=("$I")
        [ -z "$NUM_Q" ] && NUM_Q="$NQ"
        echo "total=${T} ms  (load=${L}, infer=${I}, questions=${NQ})"
    done

    B_TOTAL_AVG=$(avg "${B_TOTAL[@]}")
    B_LOAD_AVG=$(avg "${B_LOAD[@]}")
    B_INFER_AVG=$(avg "${B_INFER[@]}")
    echo "    → Avg: total=${B_TOTAL_AVG} ms  (load=${B_LOAD_AVG}, infer=${B_INFER_AVG})"

    # ── lazy (IMA lazy model) ─────────────────────────────────────────
    echo "  [lazy] lazy model, drop caches → MMLU (×${ITERATIONS})"
    declare -a A_TOTAL=()
    declare -a A_LOAD=()
    declare -a A_INFER=()

    for i in $(seq 1 "$ITERATIONS"); do
        echo -n "    run ${i}: " >&2
        TMPOUT=$(mktemp)
        RC=0
        run_mmlu "$MODEL_DIR" "$RATIO" > "$TMPOUT" 2>&1 || RC=$?
        OUT=$(cat "$TMPOUT")
        rm -f "$TMPOUT"
        if [ $RC -ne 0 ]; then
            echo "FAILED (rc=$RC)" >&2
            echo "$OUT" >&2
            exit 1
        fi
        T=$(extract TOTAL_MS "$OUT")
        L=$(extract LOAD_MS "$OUT")
        I=$(extract INFER_MS "$OUT")
        if [ -z "$T" ]; then
            echo "FAILED (no TOTAL_MS in output)" >&2
            echo "$OUT" >&2
            exit 1
        fi
        A_TOTAL+=("$T")
        A_LOAD+=("$L")
        A_INFER+=("$I")
        echo "total=${T} ms  (load=${L}, infer=${I})"
    done

    A_TOTAL_AVG=$(avg "${A_TOTAL[@]}")
    A_LOAD_AVG=$(avg "${A_LOAD[@]}")
    A_INFER_AVG=$(avg "${A_INFER[@]}")
    echo "    → Avg: total=${A_TOTAL_AVG} ms  (load=${A_LOAD_AVG}, infer=${A_INFER_AVG})"

    # ── overhead ──────────────────────────────────────────────────────
    OH_TOTAL=$(echo "scale=1; $A_TOTAL_AVG - $B_TOTAL_AVG" | bc)
    OH_INFER=$(echo "scale=1; $A_INFER_AVG - $B_INFER_AVG" | bc)

    if [ "$(echo "$B_TOTAL_AVG > 0" | bc)" -eq 1 ]; then
        OH_TOTAL_PCT=$(echo "scale=3; ($A_TOTAL_AVG - $B_TOTAL_AVG) * 100 / $B_TOTAL_AVG" | bc)
    else
        OH_TOTAL_PCT="N/A"
    fi

    if [ "$(echo "$B_INFER_AVG > 0" | bc)" -eq 1 ]; then
        OH_INFER_PCT=$(echo "scale=3; ($A_INFER_AVG - $B_INFER_AVG) * 100 / $B_INFER_AVG" | bc)
    else
        OH_INFER_PCT="N/A"
    fi

    echo "    → Overhead: total=${OH_TOTAL} ms (${OH_TOTAL_PCT}%)  infer=${OH_INFER} ms (${OH_INFER_PCT}%)"
    echo ""

    # ── append to TSV ─────────────────────────────────────────────────
    printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" \
        "$RATIO" "$NUM_Q" \
        "$B_TOTAL_AVG" "$B_LOAD_AVG" "$B_INFER_AVG" \
        "$A_TOTAL_AVG" "$A_LOAD_AVG" "$A_INFER_AVG" \
        "$OH_TOTAL" "$OH_TOTAL_PCT" \
        "$OH_INFER" "$OH_INFER_PCT" \
        >> "$OUTPUT_FILE"

    unset B_TOTAL B_LOAD B_INFER A_TOTAL A_LOAD A_INFER
done

# ── Final summary ────────────────────────────────────────────────────

echo "======================================================================"
echo "  MMLU IMA Overhead Sweep — Summary"
echo "======================================================================"
echo ""
echo "  Model               : ${MODEL_DIR}  (${MODEL_SIZE_MB} MB)"
echo "  MMLU data           : ${MMLU_DIR}"
echo "  Lazy prepare time   : ${PREP_MS} ms"
echo "  Iterations per point: ${ITERATIONS}"
echo ""
printf "  %-8s %6s %14s %14s %14s %14s\n" \
    "Ratio" "Qs" "Baseline(ms)" "Lazy(ms)" "OH total(ms)" "OH total(%)"
printf "  %-8s %6s %14s %14s %14s %14s\n" \
    "--------" "------" "--------------" "--------------" "--------------" "--------------"

while IFS=$'\t' read -r r nq bt bl bi at al ai oht ohtp ohi ohip; do
    [ "$r" = "ratio" ] && continue
    R_PCT=$(echo "scale=0; $r * 100 / 1" | bc)
    printf "  %-8s %6s %14s %14s %14s %14s\n" \
        "${R_PCT}%" "$nq" "$bt" "$at" "$oht" "${ohtp}%"
done < "$OUTPUT_FILE"

echo ""
echo "  Results saved to: $OUTPUT_FILE"
echo ""
