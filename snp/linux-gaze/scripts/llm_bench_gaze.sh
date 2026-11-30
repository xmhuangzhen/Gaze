#!/bin/bash
#
# Benchmark LLM inference cold-start with and without IMA lazy per-page hashing.
#
# Flow:
#   1. drop_caches → run llm_bench_gaze.py  (baseline, whole-file IMA)
#   2. run ima_lazy_prepare.py -r on model dir
#   3. drop_caches → run llm_bench_gaze.py  (after lazy, per-page IMA)
#   4. print comparison
#
# Usage (requires root):
#   sudo bash llm_bench_gaze.sh <model_dir> [prompt] [iterations] [max_tokens] [device]
#
# Example:
#   sudo bash llm_bench_gaze.sh /data/models/tinyllama "Hello world" 3 32 cpu
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFER_PY="${SCRIPT_DIR}/llm_bench_gaze.py"
LAZY_PREPARE="${SCRIPT_DIR}/ima_lazy_prepare.py"

MODEL_DIR="${1:?Usage: $0 <model_dir> <model_raw_dir> [prompt] [iterations] [max_tokens] [device]}"
MODEL_RAW_DIR="${2:?Usage: $0 <model_dir> <model_raw_dir> [prompt] [iterations] [max_tokens] [device]}"
PROMPT="${3:-Hello, how are you?}"
ITERATIONS="${4:-3}"
MAX_TOKENS="${5:-32}"
DEVICE="${6:-cpu}"

if [ "$(id -u)" -ne 0 ]; then
    echo "Error: must run as root (sudo)" >&2
    exit 1
fi

if [ ! -d "$MODEL_DIR" ]; then
    echo "Error: model directory not found: $MODEL_DIR" >&2
    exit 1
fi

if [ ! -d "$MODEL_RAW_DIR" ]; then
    echo "Error: model raw directory not found: $MODEL_RAW_DIR" >&2
    exit 1
fi

for f in "$INFER_PY" "$LAZY_PREPARE"; do
    if [ ! -f "$f" ]; then
        echo "Error: script not found: $f" >&2
        exit 1
    fi
done

MODEL_DIR="$(realpath "$MODEL_DIR")"
MODEL_SIZE_BYTES=$(find "$MODEL_DIR" -type f ! -name '.ima.lazy.*' -printf '%s\n' | paste -sd+ | bc)
MODEL_SIZE_MB=$(echo "scale=1; $MODEL_SIZE_BYTES / 1024 / 1024" | bc)
MODEL_FILE_COUNT=$(find "$MODEL_DIR" -type f ! -name '.ima.lazy.*' | wc -l)

MODEL_RAW_DIR="$(realpath "$MODEL_RAW_DIR")"

MINICONDA_DIR="$(realpath ../miniconda3)"
if [ ! -d "$MINICONDA_DIR" ]; then
    echo "Error: miniconda3 directory not found: $MINICONDA_DIR" >&2
    exit 1
fi

source "$MINICONDA_DIR/etc/profile.d/conda.sh"

run_infer() {
    sync
    echo 3 > /proc/sys/vm/drop_caches
    sleep 0.2
    conda activate llm
    python3 "$INFER_PY" \
        --model-dir "$MODEL_DIR" \
        --prompt "$PROMPT" \
        --max-tokens "$MAX_TOKENS" \
        --device "$DEVICE"
}

run_infer_raw() {
    sync
    echo 3 > /proc/sys/vm/drop_caches
    sleep 0.2
    conda activate llm
    python3 "$INFER_PY" \
        --model-dir "$MODEL_RAW_DIR" \
        --prompt "$PROMPT" \
        --max-tokens "$MAX_TOKENS" \
        --device "$DEVICE"
}

extract() {
    local key="$1" output="$2"
    echo "$output" | grep "^${key}=" | head -1 | cut -d= -f2
}

echo ""
echo "======================================================================"
echo "  LLM Inference Cold-Start — IMA Lazy Hashing Benchmark"
echo "======================================================================"
echo ""
echo "  Model dir     : $MODEL_DIR"
echo "  Model raw dir : $MODEL_RAW_DIR"
echo "  Model size    : ${MODEL_SIZE_MB} MB  (${MODEL_FILE_COUNT} files)"
echo "  Prompt        : $PROMPT"
echo "  Max tokens    : $MAX_TOKENS"
echo "  Device        : $DEVICE"
echo "  Iterations    : $ITERATIONS"
IMA_STATUS="disabled"
[ -d /sys/kernel/security/ima ] && IMA_STATUS="enabled"
echo "  IMA           : $IMA_STATUS"
echo ""

# ── Phase 1: Baseline (before lazy) ────────────────────────────────────
echo "[Phase 1] Before lazy — drop caches → inference  (×${ITERATIONS})"

declare -a BEFORE_TOTAL=()
declare -a BEFORE_LOAD=()
declare -a BEFORE_INFER=()

for i in $(seq 1 "$ITERATIONS"); do
    echo -n "  run ${i}: " >&2
    TMPOUT=$(mktemp)
    RC=0
    run_infer_raw > "$TMPOUT" 2>&1 || RC=$?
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
    BEFORE_TOTAL+=("$T")
    BEFORE_LOAD+=("$L")
    BEFORE_INFER+=("$I")
    echo "total=${T} ms  (load=${L} ms, infer=${I} ms)"
done

avg() {
    local sum=0 n=0
    for v in "$@"; do
        sum=$(echo "$sum + $v" | bc)
        n=$((n + 1))
    done
    echo "scale=1; $sum / $n" | bc
}

BEFORE_TOTAL_AVG=$(avg "${BEFORE_TOTAL[@]}")
BEFORE_LOAD_AVG=$(avg "${BEFORE_LOAD[@]}")
BEFORE_INFER_AVG=$(avg "${BEFORE_INFER[@]}")
echo "  → Avg: total=${BEFORE_TOTAL_AVG} ms  (load=${BEFORE_LOAD_AVG} ms, infer=${BEFORE_INFER_AVG} ms)"
echo ""

# ── Phase 2: Run lazy prepare ──────────────────────────────────────────
echo "[Phase 2] Running ima_lazy_prepare.py on ${MODEL_DIR}"
PREP_T0=$(date +%s%N)
python3 "$LAZY_PREPARE" --recursive --verbose "$MODEL_DIR"
PREP_T1=$(date +%s%N)
PREP_MS=$(echo "scale=1; ($PREP_T1 - $PREP_T0) / 1000000" | bc)
echo "  Lazy prepare completed in ${PREP_MS} ms"
echo ""

# ── Phase 3: After lazy ───────────────────────────────────────────────
echo "[Phase 3] After lazy — drop caches → inference  (×${ITERATIONS})"

declare -a AFTER_TOTAL=()
declare -a AFTER_LOAD=()
declare -a AFTER_INFER=()

for i in $(seq 1 "$ITERATIONS"); do
    echo -n "  run ${i}: " >&2
    TMPOUT=$(mktemp)
    RC=0
    run_infer > "$TMPOUT" 2>&1 || RC=$?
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
    AFTER_TOTAL+=("$T")
    AFTER_LOAD+=("$L")
    AFTER_INFER+=("$I")
    echo "total=${T} ms  (load=${L} ms, infer=${I} ms)"
done

AFTER_TOTAL_AVG=$(avg "${AFTER_TOTAL[@]}")
AFTER_LOAD_AVG=$(avg "${AFTER_LOAD[@]}")
AFTER_INFER_AVG=$(avg "${AFTER_INFER[@]}")
echo "  → Avg: total=${AFTER_TOTAL_AVG} ms  (load=${AFTER_LOAD_AVG} ms, infer=${AFTER_INFER_AVG} ms)"
echo ""

# ── Summary ────────────────────────────────────────────────────────────
DIFF_TOTAL=$(echo "scale=1; $AFTER_TOTAL_AVG - $BEFORE_TOTAL_AVG" | bc)
DIFF_LOAD=$(echo "scale=1; $AFTER_LOAD_AVG - $BEFORE_LOAD_AVG" | bc)

if [ "$(echo "$BEFORE_TOTAL_AVG > 0" | bc)" -eq 1 ]; then
    PCT_TOTAL=$(echo "scale=3; ($AFTER_TOTAL_AVG - $BEFORE_TOTAL_AVG) * 100 / $BEFORE_TOTAL_AVG" | bc)
else
    PCT_TOTAL="N/A"
fi

if [ "$(echo "$BEFORE_LOAD_AVG > 0" | bc)" -eq 1 ]; then
    PCT_LOAD=$(echo "scale=3; ($AFTER_LOAD_AVG - $BEFORE_LOAD_AVG) * 100 / $BEFORE_LOAD_AVG" | bc)
else
    PCT_LOAD="N/A"
fi

echo "======================================================================"
echo "  Summary"
echo "======================================================================"
echo ""
echo "  Model               : ${MODEL_DIR}  (${MODEL_SIZE_MB} MB)"
echo "  Iterations          : ${ITERATIONS}"
echo "  Lazy prepare time   : ${PREP_MS} ms"
echo ""
printf "  %-30s %12s %12s %14s\n" "" "Before lazy" "After lazy" "Difference"
printf "  %-30s %12s %12s %14s\n" "------------------------------" "------------" "------------" "--------------"
printf "  %-30s %9s ms %9s ms %9s ms (%s%%)\n" \
    "End-to-end (total)" "$BEFORE_TOTAL_AVG" "$AFTER_TOTAL_AVG" "$DIFF_TOTAL" "$PCT_TOTAL"
printf "  %-30s %9s ms %9s ms %9s ms (%s%%)\n" \
    "Model load" "$BEFORE_LOAD_AVG" "$AFTER_LOAD_AVG" "$DIFF_LOAD" "$PCT_LOAD"
echo ""

if [ "$(echo "$DIFF_TOTAL < 0" | bc)" -eq 1 ]; then
    SAVED=$(echo "scale=1; 0 - $DIFF_TOTAL" | bc)
    SAVED_PCT=$(echo "scale=1; 0 - $PCT_TOTAL" | bc)
    echo "  → Lazy IMA saved ${SAVED} ms (${SAVED_PCT}%) per cold-start inference"
elif [ "$(echo "$DIFF_TOTAL > 0" | bc)" -eq 1 ]; then
    echo "  → Lazy IMA added ${DIFF_TOTAL} ms (${PCT_TOTAL}%) overhead"
else
    echo "  → No measurable difference"
fi
echo ""
