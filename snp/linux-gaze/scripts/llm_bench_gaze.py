#!/usr/bin/env python3
"""
Run a single LLM inference and report end-to-end timing.

Outputs machine-readable key=value lines for the shell driver to parse:
  TOTAL_MS=<float>
  LOAD_MS=<float>
  INFER_MS=<float>

Usage:
  python3 llm_bench_gaze.py --model-dir /path/to/model --prompt "Hello"
"""

import argparse
import sys
import time


def main():
    ap = argparse.ArgumentParser(description="Single LLM inference with timing")
    ap.add_argument("--model-dir", required=True,
                    help="Path to HuggingFace model directory")
    ap.add_argument("--prompt", default="Hello, how are you?",
                    help="Prompt text (default: 'Hello, how are you?')")
    ap.add_argument("--max-tokens", type=int, default=32,
                    help="Max new tokens to generate (default: 32)")
    ap.add_argument("--device", default="cpu",
                    help="Device: cpu, cuda, auto (default: cpu)")
    args = ap.parse_args()

    t_start = time.perf_counter()

    print("[llm_bench] importing transformers ...", file=sys.stderr, flush=True)
    from transformers import AutoModelForCausalLM, AutoTokenizer

    print(f"[llm_bench] loading model from {args.model_dir} ...", file=sys.stderr, flush=True)
    tokenizer = AutoTokenizer.from_pretrained(
        args.model_dir, local_files_only=True, trust_remote_code=True)

    load_kwargs = dict(local_files_only=True, trust_remote_code=True)
    if args.device == "auto":
        load_kwargs["device_map"] = "auto"
    model = AutoModelForCausalLM.from_pretrained(args.model_dir, **load_kwargs)
    if args.device != "auto":
        model = model.to(args.device)
    t_load = time.perf_counter()

    print("[llm_bench] running inference ...", file=sys.stderr, flush=True)
    inputs = tokenizer(args.prompt, return_tensors="pt").to(model.device)
    outputs = model.generate(**inputs, max_new_tokens=args.max_tokens)
    result = tokenizer.decode(outputs[0], skip_special_tokens=True)
    t_infer = time.perf_counter()

    total_ms = (t_infer - t_start) * 1000
    load_ms = (t_load - t_start) * 1000
    infer_ms = (t_infer - t_load) * 1000

    print(f"[llm_bench] done: total={total_ms:.1f}ms load={load_ms:.1f}ms infer={infer_ms:.1f}ms",
          file=sys.stderr, flush=True)
    print(f"TOTAL_MS={total_ms:.1f}")
    print(f"LOAD_MS={load_ms:.1f}")
    print(f"INFER_MS={infer_ms:.1f}")


if __name__ == "__main__":
    main()
