#!/bin/bash
#
# bio_bench_gaze.sh — BWA alignment cold-start benchmark
#
# Measures `bwa mem` wall-clock time with and without IMA lazy per-page
# hashing on the reference genome, index, and FASTQ input files (~16 GB).
#
# Uses two separate data directories with identical copies of input files:
#   baseline_dir — kept clean (whole-file IMA), used for baseline runs
#   gaze_dir     — gets ima_lazy_prepare.py applied, used for lazy runs
#
# Flow:
#   Phase 0  List & verify all input files in both directories
#   Phase 1  Clean baseline_dir → baseline runs (whole-file IMA)
#   Phase 2  Apply ima_lazy_prepare.py on gaze_dir
#   Phase 3  Lazy runs from gaze_dir (per-page IMA)
#   Phase 4  Print comparison & write TSV
#
# Input files (must exist in BOTH directories):
#   hg38.fa  hg38.fa.bwt  hg38.fa.pac  hg38.fa.sa  hg38.fa.ann  hg38.fa.amb
#   <accession>_1.fastq  <accession>_2.fastq  for each benchmark dataset
#
# Usage (requires root for drop_caches and xattr ops):
#   sudo bash bio_bench_gaze.sh <baseline_dir> <gaze_dir> [threads] [iterations] [output_file]
#
# Example:
#   sudo bash bio_bench_gaze.sh /data/dataset/bio-baseline /data/dataset/bio-gaze 4 3 bio_overhead.tsv
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAZY_PREPARE="${SCRIPT_DIR}/../test/ima_lazy_prepare.py"

BASELINE_DIR="${1:?Usage: $0 <baseline_dir> <gaze_dir> [threads] [iterations] [output_file]}"
GAZE_DIR="${2:?Usage: $0 <baseline_dir> <gaze_dir> [threads] [iterations] [output_file]}"
THREADS="${3:-1}"
ITERATIONS="${4:-3}"
OUTPUT_FILE="${5:-${SCRIPT_DIR}/bio_overhead_results.tsv}"

BWA_CMD="${BWA_CMD:-bwa}"

ACCESSIONS=(
    SRR062634
    ERR018421
)
    # ERR018557
    # ERR018428
    # ERR022472
    # ERR018403

INPUT_FILES=(
    hg38.fa
    hg38.fa.bwt
    hg38.fa.pac
    hg38.fa.sa
    hg38.fa.ann
    hg38.fa.amb
)

for accession in "${ACCESSIONS[@]}"; do
    INPUT_FILES+=("${accession}_1.fastq" "${accession}_2.fastq")
done

# ── Preflight checks ─────────────────────────────────────────────────

MINICONDA_DIR="$(realpath ../miniconda3)"
if [ ! -d "$MINICONDA_DIR" ]; then
    echo "Error: miniconda3 directory not found: $MINICONDA_DIR" >&2
    exit 1
fi

source "$MINICONDA_DIR/etc/profile.d/conda.sh"

conda activate bio-bench

if [ "$(id -u)" -ne 0 ]; then
    echo "Error: must run as root (sudo) for drop_caches and xattr ops" >&2
    exit 1
fi

BASELINE_DIR="$(realpath "$BASELINE_DIR")"
GAZE_DIR="$(realpath "$GAZE_DIR")"

if [ ! -d "$BASELINE_DIR" ]; then
    echo "Error: baseline directory not found: $BASELINE_DIR" >&2
    exit 1
fi
if [ ! -d "$GAZE_DIR" ]; then
    echo "Error: gaze directory not found: $GAZE_DIR" >&2
    exit 1
fi

if [ ! -f "$LAZY_PREPARE" ]; then
    echo "Error: ima_lazy_prepare.py not found: $LAZY_PREPARE" >&2
    exit 1
fi

if ! command -v "$BWA_CMD" &>/dev/null; then
    echo "Error: '$BWA_CMD' not found in PATH. Install via: conda install -c bioconda bwa" >&2
    exit 1
fi

MISSING=0
for f in "${INPUT_FILES[@]}"; do
    if [ ! -f "$BASELINE_DIR/$f" ]; then
        echo "Error: missing input file: $BASELINE_DIR/$f" >&2
        MISSING=1
    fi
    if [ ! -f "$GAZE_DIR/$f" ]; then
        echo "Error: missing input file: $GAZE_DIR/$f" >&2
        MISSING=1
    fi
done
[ "$MISSING" -eq 1 ] && exit 1

TOTAL_BYTES=0
for f in "${INPUT_FILES[@]}"; do
    SZ=$(stat -c%s "$BASELINE_DIR/$f")
    TOTAL_BYTES=$((TOTAL_BYTES + SZ))
done
TOTAL_MB=$(echo "scale=1; $TOTAL_BYTES / 1024 / 1024" | bc)

# ── Helpers ───────────────────────────────────────────────────────────

clean_lazy_metadata() {
    local dir="$1"
    for f in "${INPUT_FILES[@]}"; do
        setfattr -x security.ima.lazy "$dir/$f" 2>/dev/null || true
    done
    find "$dir" -maxdepth 1 -name '.ima.lazy.*' -delete 2>/dev/null || true
}

drop_caches() {
    sync
    echo 3 > /proc/sys/vm/drop_caches
    sleep 0.5
}

run_bwa() {
    local dir="$1"
    local accession="$2"
    (
        cd "$dir"
        "$BWA_CMD" mem -t "$THREADS" hg38.fa "${accession}_1.fastq" "${accession}_2.fastq" > "${accession}.sam"
    ) 2>/dev/null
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
echo "  BWA Alignment Cold-Start — IMA Lazy Hashing Benchmark"
echo "======================================================================"
echo ""
echo "  Baseline dir    : $BASELINE_DIR"
echo "  Gaze dir        : $GAZE_DIR"
echo "  Datasets        : ${ACCESSIONS[*]}"
echo "  Input size      : ${TOTAL_MB} MB  (${#INPUT_FILES[@]} files per dir)"
echo "  BWA command     : $BWA_CMD mem -t $THREADS hg38.fa <accession>_1.fastq <accession>_2.fastq > <accession>.sam"
echo "  Iterations      : $ITERATIONS"
echo "  Output file     : $OUTPUT_FILE"

IMA_STATUS="disabled"
[ -d /sys/kernel/security/ima ] && IMA_STATUS="enabled"
echo "  IMA             : $IMA_STATUS"

echo ""
echo "  Input files (baseline dir):"
for f in "${INPUT_FILES[@]}"; do
    SZ=$(du -h "$BASELINE_DIR/$f" | cut -f1)
    printf "    %-25s %8s\n" "$f" "$SZ"
done
echo ""

# ── Phase 1: Clean & Baseline ────────────────────────────────────────

# echo "[Phase 1] Baseline — clean lazy metadata, drop caches → bwa mem per dataset  (×${ITERATIONS})"
# echo "  Using: $BASELINE_DIR"
# clean_lazy_metadata "$BASELINE_DIR"

# declare -A BASELINE_MS LAZY_MS
# declare -A B_AVG B_STD L_AVG L_STD DIFF PCT

# for accession in "${ACCESSIONS[@]}"; do
#     echo "  Dataset: ${accession}"
#     baseline_runs=()

#     for i in $(seq 1 "$ITERATIONS"); do
#         drop_caches
#         T0=$(date +%s%N)
#         run_bwa "$BASELINE_DIR" "$accession"
#         T1=$(date +%s%N)
#         MS=$(echo "scale=1; ($T1 - $T0) / 1000000" | bc)
#         BASELINE_MS["$accession,$i"]="$MS"
#         baseline_runs+=("$MS")
#         echo "    run ${i}: ${MS} ms"
#     done

#     B_AVG["$accession"]="$(avg "${baseline_runs[@]}")"
#     B_STD["$accession"]="$(stdev "${B_AVG[$accession]}" "${baseline_runs[@]}")"
#     echo "    → Avg: ${B_AVG[$accession]} ms  (σ = ${B_STD[$accession]} ms)"
#     echo ""
# done

# ── Phase 2: Apply lazy metadata ─────────────────────────────────────

echo "[Phase 2] Running ima_lazy_prepare.py on gaze input files"
echo "  Using: $GAZE_DIR"
PREP_T0=$(date +%s%N)

PREP_TARGETS=()
for f in "${INPUT_FILES[@]}"; do
    PREP_TARGETS+=("$GAZE_DIR/$f")
done

python3 "$LAZY_PREPARE" --verbose "${PREP_TARGETS[@]}"

PREP_T1=$(date +%s%N)
PREP_MS=$(echo "scale=1; ($PREP_T1 - $PREP_T0) / 1000000" | bc)
echo "  Lazy prepare completed in ${PREP_MS} ms"

COMPANION_BYTES=$(find "$GAZE_DIR" -maxdepth 1 -name '.ima.lazy.*' -printf '%s\n' 2>/dev/null | paste -sd+ | bc 2>/dev/null || echo 0)
COMPANION_MB=$(echo "scale=2; $COMPANION_BYTES / 1024 / 1024" | bc)
echo "  Companion files total: ${COMPANION_MB} MB"
echo ""

# ── Phase 3: Lazy runs ───────────────────────────────────────────────

echo "[Phase 3] Lazy — drop caches → bwa mem per dataset  (×${ITERATIONS})"
echo "  Using: $GAZE_DIR"

for accession in "${ACCESSIONS[@]}"; do
    echo "  Dataset: ${accession}"
    lazy_runs=()

    for i in $(seq 1 "$ITERATIONS"); do
        drop_caches
        T0=$(date +%s%N)
        run_bwa "$GAZE_DIR" "$accession"
        T1=$(date +%s%N)
        MS=$(echo "scale=1; ($T1 - $T0) / 1000000" | bc)
        LAZY_MS["$accession,$i"]="$MS"
        lazy_runs+=("$MS")
        echo "    run ${i}: ${MS} ms"
    done

    L_AVG["$accession"]="$(avg "${lazy_runs[@]}")"
    L_STD["$accession"]="$(stdev "${L_AVG[$accession]}" "${lazy_runs[@]}")"
    DIFF["$accession"]="$(echo "scale=1; ${L_AVG[$accession]} - ${B_AVG[$accession]}" | bc)"

    if [ "$(echo "${B_AVG[$accession]} > 0" | bc)" -eq 1 ]; then
        PCT["$accession"]="$(echo "scale=3; (${L_AVG[$accession]} - ${B_AVG[$accession]}) * 100 / ${B_AVG[$accession]}" | bc)"
    else
        PCT["$accession"]="N/A"
    fi

    echo "    → Avg: ${L_AVG[$accession]} ms  (σ = ${L_STD[$accession]} ms)"
    echo "    → Overhead vs baseline: ${DIFF[$accession]} ms (${PCT[$accession]}%)"
    echo ""
done

# ── Phase 4: Cleanup ─────────────────────────────────────────────────

echo "[Phase 4] Cleaning lazy metadata"
clean_lazy_metadata "$BASELINE_DIR"
clean_lazy_metadata "$GAZE_DIR"
echo "  Done"
echo ""

# ── Summary ───────────────────────────────────────────────────────────

# Write TSV
printf "accession\tmetric\tbaseline_ms\tlazy_ms\tdiff_ms\tdiff_pct\n" > "$OUTPUT_FILE"
for accession in "${ACCESSIONS[@]}"; do
    printf "%s\tavg\t%s\t%s\t%s\t%s\n" \
        "$accession" "${B_AVG[$accession]}" "${L_AVG[$accession]}" "${DIFF[$accession]}" "${PCT[$accession]}" >> "$OUTPUT_FILE"
    printf "%s\tstdev\t%s\t%s\t-\t-\n" \
        "$accession" "${B_STD[$accession]}" "${L_STD[$accession]}" >> "$OUTPUT_FILE"

    for i in $(seq 1 "$ITERATIONS"); do
        printf "%s\trun_%d\t%s\t%s\t-\t-\n" \
            "$accession" "$i" "${BASELINE_MS[$accession,$i]}" "${LAZY_MS[$accession,$i]}" >> "$OUTPUT_FILE"
    done
done

echo "======================================================================"
echo "  BWA IMA Lazy Hashing — Summary"
echo "======================================================================"
echo ""
echo "  Baseline dir        : ${BASELINE_DIR}"
echo "  Gaze dir            : ${GAZE_DIR}"
echo "  Input size          : ${TOTAL_MB} MB per dir"
echo "  BWA threads         : ${THREADS}"
echo "  Iterations          : ${ITERATIONS}"
echo "  Lazy prepare time   : ${PREP_MS} ms"
echo "  Companion file size : ${COMPANION_MB} MB"
echo ""
echo "  Per-accession results:"
echo ""

for accession in "${ACCESSIONS[@]}"; do
    echo "  ${accession}"
    printf "    %-18s %11s ms %11s ms %11s ms (%s%%)\n" \
        "Wall-clock avg" "${B_AVG[$accession]}" "${L_AVG[$accession]}" "${DIFF[$accession]}" "${PCT[$accession]}"
    printf "    %-18s %11s ms %11s ms\n" \
        "Wall-clock σ" "${B_STD[$accession]}" "${L_STD[$accession]}"

    for i in $(seq 1 "$ITERATIONS"); do
        printf "    %-18s %11s ms %11s ms\n" \
            "run ${i}" "${BASELINE_MS[$accession,$i]}" "${LAZY_MS[$accession,$i]}"
    done

    if [ "$(echo "${DIFF[$accession]} < 0" | bc)" -eq 1 ]; then
        SAVED=$(echo "scale=1; 0 - ${DIFF[$accession]}" | bc)
        SAVED_PCT=$(echo "scale=1; 0 - ${PCT[$accession]}" | bc)
        echo "    → Lazy IMA saved ${SAVED} ms (${SAVED_PCT}%) for ${accession}"
    elif [ "$(echo "${DIFF[$accession]} > 0" | bc)" -eq 1 ]; then
        echo "    → Lazy IMA added ${DIFF[$accession]} ms (${PCT[$accession]}%) overhead for ${accession}"
    else
        echo "    → No measurable difference for ${accession}"
    fi

    echo ""
done

echo "  Results saved to: $OUTPUT_FILE"
echo ""
