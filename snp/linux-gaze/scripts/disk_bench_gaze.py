#!/usr/bin/env python3
"""
disk_bench_gaze.py - Run a single disk I/O workload on a given file.

Inspired by the AWS FaaS disk benchmark (dd / sequential_disk_io /
random_disk_io / gzip_compression).  All workloads here are read-biased
because IMA integrity checks fire on file open / page-in, so reading the
prepared file is the operation whose overhead we want to measure.

Output format: one KEY=VALUE per line (like mmlu_bench_gaze.py), so that
the wrapping shell script can extract numbers reliably.

Workloads:
  dd_read           - cat-style sequential read in 1 MB chunks, file -> /dev/null
  sequential_read   - sequential read using a configurable buffer size
  random_read       - random-seek reads of fixed-size blocks
  gzip_compress     - read the file, gzip-compress it to an output path

Example:
  python3 disk_bench_gaze.py --workload sequential_read \
      --file /data/gaze/test_256m.bin --buffer-size 65536
"""

import argparse
import gzip
import os
import random
import sys
import time


def _bw_mbps(nbytes: int, seconds: float) -> float:
    if seconds <= 0:
        return 0.0
    return (nbytes / (1024.0 * 1024.0)) / seconds


def workload_dd_read(file_path: str, bs: int = 1 << 20) -> dict:
    """Sequential read of the whole file, mimicking `dd if=<file> of=/dev/null bs=1M`."""
    total = 0
    start = time.time()
    with open(file_path, 'rb', buffering=0) as f:
        while True:
            chunk = f.read(bs)
            if not chunk:
                break
            total += len(chunk)
    elapsed = time.time() - start
    return {
        "TOTAL_MS": round(elapsed * 1000.0, 3),
        "BYTES_READ": total,
        "THROUGHPUT_MBPS": round(_bw_mbps(total, elapsed), 3),
    }


def workload_sequential_read(file_path: str, buffer_size: int) -> dict:
    """Sequential read using a user-provided buffer size."""
    total = 0
    start = time.time()
    with open(file_path, 'rb', buffering=buffer_size) as f:
        while True:
            chunk = f.read(buffer_size)
            if not chunk:
                break
            total += len(chunk)
    elapsed = time.time() - start
    return {
        "TOTAL_MS": round(elapsed * 1000.0, 3),
        "BYTES_READ": total,
        "THROUGHPUT_MBPS": round(_bw_mbps(total, elapsed), 3),
    }


def workload_random_read(file_path: str, buffer_size: int,
                         num_ops: int, seed: int) -> dict:
    """Random-seek reads of `num_ops` blocks of `buffer_size` bytes."""
    size = os.path.getsize(file_path)
    if size < buffer_size:
        raise ValueError(
            f"file too small ({size}B) for buffer_size={buffer_size}B")

    rng = random.Random(seed)
    max_off = size - buffer_size
    offsets = [rng.randrange(0, max_off + 1) for _ in range(num_ops)]

    total = 0
    start = time.time()
    with open(file_path, 'rb', buffering=0) as f:
        for off in offsets:
            f.seek(off)
            data = f.read(buffer_size)
            total += len(data)
    elapsed = time.time() - start
    return {
        "TOTAL_MS": round(elapsed * 1000.0, 3),
        "BYTES_READ": total,
        "NUM_OPS": num_ops,
        "THROUGHPUT_MBPS": round(_bw_mbps(total, elapsed), 3),
    }


def workload_gzip_compress(file_path: str, out_path: str,
                           buffer_size: int = 1 << 20) -> dict:
    """Read the file and gzip-compress it to `out_path`."""
    total_in = 0
    start = time.time()
    with open(file_path, 'rb') as f_in, gzip.open(out_path, 'wb') as f_out:
        while True:
            chunk = f_in.read(buffer_size)
            if not chunk:
                break
            f_out.write(chunk)
            total_in += len(chunk)
    elapsed = time.time() - start
    total_out = os.path.getsize(out_path)
    try:
        os.remove(out_path)
    except OSError:
        pass
    ratio = (total_out / total_in) if total_in else 0.0
    return {
        "TOTAL_MS": round(elapsed * 1000.0, 3),
        "BYTES_READ": total_in,
        "BYTES_OUT": total_out,
        "RATIO": round(ratio, 6),
        "THROUGHPUT_MBPS": round(_bw_mbps(total_in, elapsed), 3),
    }


def main():
    parser = argparse.ArgumentParser(
        description='Run a single disk I/O workload and print KEY=VALUE metrics')
    parser.add_argument('--workload', required=True,
                        choices=['dd_read', 'sequential_read',
                                 'random_read', 'gzip_compress'])
    parser.add_argument('--file', required=True,
                        help='Input file path (must already exist)')
    parser.add_argument('--buffer-size', type=int, default=65536,
                        help='Buffer size in bytes (default: 65536)')
    parser.add_argument('--num-ops', type=int, default=4096,
                        help='Number of ops for random_read (default: 4096)')
    parser.add_argument('--seed', type=int, default=0xCAFE,
                        help='RNG seed for random_read (default: 0xCAFE)')
    parser.add_argument('--gzip-out', default=None,
                        help='Output path for gzip_compress '
                             '(default: /tmp/<file>.gz)')
    args = parser.parse_args()

    if not os.path.isfile(args.file):
        print(f"Error: file not found: {args.file}", file=sys.stderr)
        return 2

    if args.workload == 'dd_read':
        result = workload_dd_read(args.file)
    elif args.workload == 'sequential_read':
        result = workload_sequential_read(args.file, args.buffer_size)
    elif args.workload == 'random_read':
        result = workload_random_read(
            args.file, args.buffer_size, args.num_ops, args.seed)
    elif args.workload == 'gzip_compress':
        out = args.gzip_out or os.path.join(
            '/tmp', os.path.basename(args.file) + '.gz')
        result = workload_gzip_compress(args.file, out)
    else:
        print(f"Unknown workload: {args.workload}", file=sys.stderr)
        return 2

    result["WORKLOAD"] = args.workload
    result["FILE"] = args.file
    result["FILE_BYTES"] = os.path.getsize(args.file)

    for k, v in result.items():
        print(f"{k}={v}")

    return 0


if __name__ == '__main__':
    sys.exit(main())
