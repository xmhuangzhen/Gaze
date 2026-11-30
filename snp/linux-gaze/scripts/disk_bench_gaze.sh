#!/bin/bash
#
# disk_bench_gaze.sh — Disk I/O cold-start benchmark
#
# Measures the overhead of IMA lazy per-page hashing on a handful of
# disk I/O workloads borrowed from the AWS FaaS disk benchmark:
#   - dd_read          : dd-style sequential read of the whole file
#   - sequential_read  : buffered sequential read
#   - random_read      : random-seek reads of fixed-size blocks
#   - gzip_compress    : read + gzip-compress the file
#
# Uses two separate data directories with IDENTICAL test files:
#   baseline_dir — kept clean (whole-file IMA),   used for baseline runs
#   gaze_dir     — gets ima_lazy_prepare.py applied, used for lazy runs
#
# Flow:
#   Phase 0  List / generate test files in both directories
#   Phase 1  Clean lazy metadata on baseline_dir → baseline runs
#   Phase 2  Apply ima_lazy_prepare.py on gaze_dir
#   Phase 3  Lazy runs from gaze_dir
#   Phase 4  Cleanup + TSV + summary
#
# Usage (requires root for drop_caches and xattr ops):
#   sudo bash disk_bench_gaze.sh <baseline_dir> <gaze_dir> \
#        [file_size_mb] [iterations] [output_file]
#
# Example:
#   sudo bash disk_bench_gaze.sh /data/disk-baseline /data/disk-gaze 256 3 \
#        disk_overhead.tsv
# Set LAZY_FORMAT=v2 or v3 to compare eager and shallow metadata loading.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BENCH_PY="${SCRIPT_DIR}/disk_bench_gaze.py"
LAZY_PREPARE="${SCRIPT_DIR}/ima_lazy_prepare.py"

BASELINE_DIR="${1:?Usage: $0 <baseline_dir> <gaze_dir> [file_size_mb] [iterations] [output_file]}"
GAZE_DIR="${2:?Usage: $0 <baseline_dir> <gaze_dir> [file_size_mb] [iterations] [output_file]}"
FILE_SIZE_MB="${3:-256}"
ITERATIONS="${4:-3}"
OUTPUT_FILE="${5:-${SCRIPT_DIR}/disk_overhead_results.tsv}"

# ── Per-workload tunables (can be overridden via env) ────────────────
SEQ_BUFFER_SIZE="${SEQ_BUFFER_SIZE:-65536}"
RAND_BUFFER_SIZE="${RAND_BUFFER_SIZE:-4096}"
RAND_NUM_OPS="${RAND_NUM_OPS:-4096}"
LAZY_BLOCK_PAGES="${LAZY_BLOCK_PAGES:-1}"
LAZY_FORMAT="${LAZY_FORMAT:-v3}"

case "$LAZY_BLOCK_PAGES" in
    1|2|4|8|16|32|64|128|256|512) ;;
    *)
        echo "Error: LAZY_BLOCK_PAGES must be a power of two from 1 through 512" >&2
        exit 1
        ;;
esac
case "$LAZY_FORMAT" in
    v2|v3) ;;
    *)
        echo "Error: LAZY_FORMAT must be v2 or v3" >&2
        exit 1
        ;;
esac

TEST_FILE_NAME="disk_bench_${FILE_SIZE_MB}m.bin"

WORKLOADS=(dd_read sequential_read random_read gzip_compress)

# ── Preflight checks ─────────────────────────────────────────────────

if [ "$(id -u)" -ne 0 ]; then
    echo "Error: must run as root (sudo) for drop_caches and xattr ops" >&2
    exit 1
fi

for f in "$BENCH_PY" "$LAZY_PREPARE"; do
    if [ ! -f "$f" ]; then
        echo "Error: script not found: $f" >&2
        exit 1
    fi
done

mkdir -p "$BASELINE_DIR" "$GAZE_DIR"
BASELINE_DIR="$(realpath "$BASELINE_DIR")"
GAZE_DIR="$(realpath "$GAZE_DIR")"

if [ "$BASELINE_DIR" = "$GAZE_DIR" ]; then
    echo "Error: baseline_dir and gaze_dir must differ (got: $BASELINE_DIR)" >&2
    exit 1
fi

MINICONDA_DIR="$(realpath "${SCRIPT_DIR}/../miniconda3" 2>/dev/null || echo "")"
if [ -n "$MINICONDA_DIR" ] && [ -d "$MINICONDA_DIR" ]; then
    source "$MINICONDA_DIR/etc/profile.d/conda.sh"
    conda activate base 2>/dev/null || true
fi

# ── Helpers ───────────────────────────────────────────────────────────

clean_lazy_metadata() {
    local dir="$1"
    for f in "$dir"/*; do
        [ -f "$f" ] || continue
        setfattr -x security.ima.lazy "$f" 2>/dev/null || true
    done
    find "$dir" -maxdepth 1 -name '.ima.lazy.*' -delete 2>/dev/null || true
}

drop_caches() {
    sync
    echo 3 > /proc/sys/vm/drop_caches
    sleep 0.2
}

ensure_test_file() {
    # Generate the test file once, then hard-link-or-copy into both dirs
    # so that the contents are byte-identical (required for IMA comparison).
    local target="$1"
    if [ -f "$target" ]; then
        local sz
        sz=$(stat -c%s "$target")
        local want=$((FILE_SIZE_MB * 1024 * 1024))
        if [ "$sz" -eq "$want" ]; then
            return 0
        fi
        echo "  Removing stale test file (size mismatch): $target"
        rm -f "$target"
    fi
    echo "  Generating ${FILE_SIZE_MB} MB test file: $target"
    dd if=/dev/urandom of="$target" bs=1M count="$FILE_SIZE_MB" \
        status=none conv=fdatasync
}

extract() {
    local key="$1" output="$2"
    echo "$output" | grep "^${key}=" | head -1 | cut -d= -f2
}

run_workload() {
    local dir="$1"
    local workload="$2"
    local file_path="$dir/$TEST_FILE_NAME"

    local args=(--workload "$workload" --file "$file_path")
    case "$workload" in
        sequential_read) args+=(--buffer-size "$SEQ_BUFFER_SIZE") ;;
        random_read)     args+=(--buffer-size "$RAND_BUFFER_SIZE"
                                --num-ops    "$RAND_NUM_OPS") ;;
    esac

    python3 "$BENCH_PY" "${args[@]}"
}

avg() {
    local sum=0 n=0
    for v in "$@"; do
        sum=$(echo "$sum + $v" | bc)
        n=$((n + 1))
    done
    echo "scale=1; $sum / $n" | bc
}

stdev() {
    local avg_val="$1"; shift
    local sumsq=0 n=0
    for v in "$@"; do
        diff=$(echo "$v - $avg_val" | bc)
        sumsq=$(echo "$sumsq + $diff * $diff" | bc)
        n=$((n + 1))
    done
    if [ "$n" -le 1 ]; then
        echo "0.0"
    else
        echo "scale=1; sqrt($sumsq / ($n - 1))" | bc -l
    fi
}

# ── Banner ────────────────────────────────────────────────────────────

echo ""
echo "======================================================================"
echo "  Disk I/O Cold-Start — IMA Lazy Hashing Benchmark"
echo "======================================================================"
echo ""
echo "  Baseline dir    : $BASELINE_DIR"
echo "  Gaze dir        : $GAZE_DIR"
echo "  Test file       : $TEST_FILE_NAME  (${FILE_SIZE_MB} MB)"
echo "  Workloads       : ${WORKLOADS[*]}"
echo "  Seq buf size    : ${SEQ_BUFFER_SIZE} B"
echo "  Rand buf size   : ${RAND_BUFFER_SIZE} B  x ${RAND_NUM_OPS} ops"
echo "  Iterations      : $ITERATIONS"
echo "  Output file     : $OUTPUT_FILE"
IMA_STATUS="disabled"
[ -d /sys/kernel/security/ima ] && IMA_STATUS="enabled"
echo "  IMA             : $IMA_STATUS"
echo ""

# ── Phase 0: Ensure identical test files in both dirs ────────────────

echo "[Phase 0] Preparing identical test files"

BASELINE_FILE="$BASELINE_DIR/$TEST_FILE_NAME"
GAZE_FILE="$GAZE_DIR/$TEST_FILE_NAME"

ensure_test_file "$BASELINE_FILE"
if [ ! -f "$GAZE_FILE" ] || \
   [ "$(stat -c%s "$GAZE_FILE" 2>/dev/null || echo 0)" \
     -ne "$((FILE_SIZE_MB * 1024 * 1024))" ]; then
    echo "  Copying baseline file into gaze dir (byte-identical content)"
    rm -f "$GAZE_FILE"
    cp "$BASELINE_FILE" "$GAZE_FILE"
fi

# Sanity: sizes match
B_SZ=$(stat -c%s "$BASELINE_FILE")
G_SZ=$(stat -c%s "$GAZE_FILE")
if [ "$B_SZ" -ne "$G_SZ" ]; then
    echo "Error: test file sizes differ: $B_SZ vs $G_SZ" >&2
    exit 1
fi
TOTAL_MB=$(echo "scale=1; $B_SZ / 1024 / 1024" | bc)
echo "  Test file size  : ${TOTAL_MB} MB (baseline) / ${TOTAL_MB} MB (gaze)"
echo ""

# ── Phase 1: Baseline runs ───────────────────────────────────────────

echo "[Phase 1] Baseline — clean lazy metadata, drop caches → workloads  (×${ITERATIONS})"
echo "  Using: $BASELINE_DIR"
clean_lazy_metadata "$BASELINE_DIR"

declare -A BASELINE_MS LAZY_MS
declare -A BASELINE_BW LAZY_BW
declare -A B_AVG B_STD L_AVG L_STD DIFF PCT

for workload in "${WORKLOADS[@]}"; do
    echo "  Workload: ${workload}"
    baseline_runs=()

    for i in $(seq 1 "$ITERATIONS"); do
        echo -n "    run ${i}: " >&2
        drop_caches
        TMPOUT=$(mktemp)
        RC=0
        run_workload "$BASELINE_DIR" "$workload" > "$TMPOUT" 2>&1 || RC=$?
        OUT=$(cat "$TMPOUT")
        rm -f "$TMPOUT"
        if [ $RC -ne 0 ]; then
            echo "FAILED (rc=$RC)" >&2
            echo "$OUT" >&2
            exit 1
        fi
        MS=$(extract TOTAL_MS "$OUT")
        BW=$(extract THROUGHPUT_MBPS "$OUT")
        if [ -z "$MS" ]; then
            echo "FAILED (no TOTAL_MS in output)" >&2
            echo "$OUT" >&2
            exit 1
        fi
        BASELINE_MS["$workload,$i"]="$MS"
        BASELINE_BW["$workload,$i"]="$BW"
        baseline_runs+=("$MS")
        echo "total=${MS} ms  (${BW} MB/s)"
    done

    B_AVG["$workload"]="$(avg "${baseline_runs[@]}")"
    B_STD["$workload"]="$(stdev "${B_AVG[$workload]}" "${baseline_runs[@]}")"
    echo "    → Avg: ${B_AVG[$workload]} ms  (σ = ${B_STD[$workload]} ms)"
    echo ""
done

# ── Phase 2: Apply lazy metadata ─────────────────────────────────────

echo "[Phase 2] Running ima_lazy_prepare.py on gaze test file"
echo "  Using: $GAZE_DIR"
echo "  Lazy block: ${LAZY_BLOCK_PAGES} page(s)"
echo "  Lazy format: ${LAZY_FORMAT}"
PREP_T0=$(date +%s%N)

python3 "$LAZY_PREPARE" --format "$LAZY_FORMAT" \
    --block-pages "$LAZY_BLOCK_PAGES" --verbose "$GAZE_FILE"

PREP_T1=$(date +%s%N)
PREP_MS=$(echo "scale=1; ($PREP_T1 - $PREP_T0) / 1000000" | bc)
echo "  Lazy prepare completed in ${PREP_MS} ms"

COMPANION_BYTES=$(find "$GAZE_DIR" -maxdepth 1 -name '.ima.lazy.*' -printf '%s\n' \
    2>/dev/null | paste -sd+ | bc 2>/dev/null || echo 0)
COMPANION_MB=$(echo "scale=2; $COMPANION_BYTES / 1024 / 1024" | bc)
echo "  Companion files total: ${COMPANION_MB} MB"
echo ""

# ── Phase 3: Lazy runs ───────────────────────────────────────────────

echo "[Phase 3] Lazy — drop caches → workloads  (×${ITERATIONS})"
echo "  Using: $GAZE_DIR"

for workload in "${WORKLOADS[@]}"; do
    echo "  Workload: ${workload}"
    lazy_runs=()

    for i in $(seq 1 "$ITERATIONS"); do
        echo -n "    run ${i}: " >&2
        drop_caches
        TMPOUT=$(mktemp)
        RC=0
        run_workload "$GAZE_DIR" "$workload" > "$TMPOUT" 2>&1 || RC=$?
        OUT=$(cat "$TMPOUT")
        rm -f "$TMPOUT"
        if [ $RC -ne 0 ]; then
            echo "FAILED (rc=$RC)" >&2
            echo "$OUT" >&2
            exit 1
        fi
        MS=$(extract TOTAL_MS "$OUT")
        BW=$(extract THROUGHPUT_MBPS "$OUT")
        if [ -z "$MS" ]; then
            echo "FAILED (no TOTAL_MS in output)" >&2
            echo "$OUT" >&2
            exit 1
        fi
        LAZY_MS["$workload,$i"]="$MS"
        LAZY_BW["$workload,$i"]="$BW"
        lazy_runs+=("$MS")
        echo "total=${MS} ms  (${BW} MB/s)"
    done

    L_AVG["$workload"]="$(avg "${lazy_runs[@]}")"
    L_STD["$workload"]="$(stdev "${L_AVG[$workload]}" "${lazy_runs[@]}")"
    DIFF["$workload"]="$(echo "scale=1; ${L_AVG[$workload]} - ${B_AVG[$workload]}" | bc)"

    if [ "$(echo "${B_AVG[$workload]} > 0" | bc)" -eq 1 ]; then
        PCT["$workload"]="$(echo "scale=3; (${L_AVG[$workload]} - ${B_AVG[$workload]}) * 100 / ${B_AVG[$workload]}" | bc)"
    else
        PCT["$workload"]="N/A"
    fi

    echo "    → Avg: ${L_AVG[$workload]} ms  (σ = ${L_STD[$workload]} ms)"
    echo "    → Overhead vs baseline: ${DIFF[$workload]} ms (${PCT[$workload]}%)"
    echo ""
done

# ── Phase 4: Cleanup + TSV ───────────────────────────────────────────

echo "[Phase 4] Cleaning lazy metadata"
clean_lazy_metadata "$BASELINE_DIR"
clean_lazy_metadata "$GAZE_DIR"
echo "  Done"
echo ""

# Write TSV
printf "workload\tmetric\tbaseline_ms\tlazy_ms\tdiff_ms\tdiff_pct\n" > "$OUTPUT_FILE"
for workload in "${WORKLOADS[@]}"; do
    printf "%s\tavg\t%s\t%s\t%s\t%s\n" \
        "$workload" "${B_AVG[$workload]}" "${L_AVG[$workload]}" \
        "${DIFF[$workload]}" "${PCT[$workload]}" >> "$OUTPUT_FILE"
    printf "%s\tstdev\t%s\t%s\t-\t-\n" \
        "$workload" "${B_STD[$workload]}" "${L_STD[$workload]}" >> "$OUTPUT_FILE"

    for i in $(seq 1 "$ITERATIONS"); do
        printf "%s\trun_%d\t%s\t%s\t-\t-\n" \
            "$workload" "$i" \
            "${BASELINE_MS[$workload,$i]}" "${LAZY_MS[$workload,$i]}" \
            >> "$OUTPUT_FILE"
    done
done

# ── Summary ───────────────────────────────────────────────────────────

echo "======================================================================"
echo "  Disk IMA Lazy Hashing — Summary"
echo "======================================================================"
echo ""
echo "  Baseline dir        : ${BASELINE_DIR}"
echo "  Gaze dir            : ${GAZE_DIR}"
echo "  Test file           : ${TEST_FILE_NAME}  (${TOTAL_MB} MB)"
echo "  Iterations          : ${ITERATIONS}"
echo "  Lazy prepare time   : ${PREP_MS} ms"
echo "  Companion file size : ${COMPANION_MB} MB"
echo ""

printf "  %-18s %14s %14s %14s %12s\n" \
    "Workload" "Baseline(ms)" "Lazy(ms)" "Diff(ms)" "Diff(%)"
printf "  %-18s %14s %14s %14s %12s\n" \
    "------------------" "--------------" "--------------" "--------------" "------------"

for workload in "${WORKLOADS[@]}"; do
    printf "  %-18s %14s %14s %14s %12s\n" \
        "$workload" "${B_AVG[$workload]}" "${L_AVG[$workload]}" \
        "${DIFF[$workload]}" "${PCT[$workload]}%"
done

echo ""
echo "  Per-run detail:"
for workload in "${WORKLOADS[@]}"; do
    echo "    ${workload}"
    for i in $(seq 1 "$ITERATIONS"); do
        printf "      run %d: baseline=%8s ms   lazy=%8s ms\n" \
            "$i" \
            "${BASELINE_MS[$workload,$i]}" "${LAZY_MS[$workload,$i]}"
    done
done

echo ""
echo "  Results saved to: $OUTPUT_FILE"
echo ""
