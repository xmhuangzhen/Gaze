#!/usr/bin/env python3
"""
Run MMLU inference on a configurable fraction of the dataset, report timing.

Outputs machine-readable key=value lines for the shell driver to parse:
  TOTAL_MS=<float>
  LOAD_MS=<float>
  INFER_MS=<float>
  NUM_QUESTIONS=<int>

Usage:
  python3 mmlu_bench_gaze.py --model-dir /path/to/model --data-dir /path/to/mmlu --ratio 0.5
"""

import argparse
import glob
import os
import sys
import time

import pandas as pd


CHOICE_LABELS = ["A", "B", "C", "D"]

PROMPT_TEMPLATE = (
    "The following is a multiple choice question. "
    "Answer with the letter of the correct choice.\n\n"
    "{question}\n"
    "A. {A}\nB. {B}\nC. {C}\nD. {D}\n"
    "Answer:"
)


def load_mmlu_questions(data_dir, split="test"):
    """Load MMLU questions from parquet files under *data_dir*.

    Directory layout: data_dir/<subject>/{test,dev,validation}-*.parquet
    Each parquet has columns: question, subject, choices (list), answer (int 0-3).
    """
    questions = []
    pattern = os.path.join(data_dir, "**", f"{split}-*.parquet")
    parquet_files = sorted(glob.glob(pattern, recursive=True))
    if not parquet_files:
        parquet_files = sorted(glob.glob(
            os.path.join(data_dir, "**", "*.parquet"), recursive=True))

    for pq_path in parquet_files:
        df = pd.read_parquet(pq_path)
        for _, row in df.iterrows():
            choices = row["choices"]
            if len(choices) < 4:
                continue
            questions.append({
                "question": row["question"],
                "A": str(choices[0]),
                "B": str(choices[1]),
                "C": str(choices[2]),
                "D": str(choices[3]),
                "answer": CHOICE_LABELS[int(row["answer"])],
                "subject": row.get("subject", os.path.basename(os.path.dirname(pq_path))),
            })
    return questions


def select_questions(questions, ratio):
    n = max(1, int(len(questions) * ratio))
    return questions[:n]


def format_prompt(q):
    return PROMPT_TEMPLATE.format(
        question=q["question"], A=q["A"], B=q["B"], C=q["C"], D=q["D"]
    )


def main():
    ap = argparse.ArgumentParser(description="MMLU inference with timing")
    ap.add_argument("--model-dir", required=True,
                    help="Path to HuggingFace model directory")
    ap.add_argument("--data-dir", required=True,
                    help="Path to MMLU dataset directory (contains per-subject parquet dirs)")
    ap.add_argument("--split", default="test",
                    help="Dataset split to use: test, dev, validation (default: test)")
    ap.add_argument("--ratio", type=float, default=1.0,
                    help="Fraction of questions to evaluate (0.0-1.0, default 1.0)")
    ap.add_argument("--max-tokens", type=int, default=1,
                    help="Max new tokens per question (default: 1, enough for A/B/C/D)")
    ap.add_argument("--device", default="cpu",
                    help="Device: cpu, cuda, auto (default: cpu)")
    ap.add_argument("--batch-size", type=int, default=8,
                    help="Batch size for inference (default: 8)")
    args = ap.parse_args()

    ratio = max(0.0, min(1.0, args.ratio))

    t_start = time.perf_counter()

    print("[mmlu_bench] importing transformers ...", file=sys.stderr, flush=True)
    from transformers import AutoModelForCausalLM, AutoTokenizer

    print(f"[mmlu_bench] loading model from {args.model_dir} ...",
          file=sys.stderr, flush=True)
    tokenizer = AutoTokenizer.from_pretrained(
        args.model_dir, local_files_only=True, trust_remote_code=True)
    tokenizer.padding_side = "left"
    if tokenizer.pad_token is None:
        tokenizer.pad_token = tokenizer.eos_token

    load_kwargs = dict(local_files_only=True, trust_remote_code=True)
    if args.device == "auto":
        load_kwargs["device_map"] = "auto"
    model = AutoModelForCausalLM.from_pretrained(args.model_dir, **load_kwargs)
    if args.device != "auto":
        model = model.to(args.device)
    model.eval()
    t_load = time.perf_counter()

    print(f"[mmlu_bench] loading MMLU from {args.data_dir} ...",
          file=sys.stderr, flush=True)
    all_questions = load_mmlu_questions(args.data_dir, split=args.split)
    if not all_questions:
        print("Error: no MMLU questions found", file=sys.stderr)
        sys.exit(1)

    questions = select_questions(all_questions, ratio)
    print(f"[mmlu_bench] evaluating {len(questions)}/{len(all_questions)} questions "
          f"(ratio={ratio:.0%}) ...", file=sys.stderr, flush=True)

    prompts = [format_prompt(q) for q in questions]

    t_infer_start = time.perf_counter()
    bs = args.batch_size
    total_batches = (len(prompts) + bs - 1) // bs
    correct = 0
    total = 0
    for batch_idx, i in enumerate(range(0, len(prompts), bs)):
        batch = prompts[i:i + bs]
        batch_questions = questions[i:i + bs]
        inputs = tokenizer(batch, return_tensors="pt", padding=True,
                           truncation=True).to(model.device)
        outputs = model.generate(**inputs, max_new_tokens=args.max_tokens)

        for j, (out_ids, q) in enumerate(zip(outputs, batch_questions)):
            new_tokens = out_ids[inputs["input_ids"].shape[1]:]
            predicted = tokenizer.decode(new_tokens, skip_special_tokens=True).strip()
            is_correct = predicted.upper().startswith(q["answer"])
            if is_correct:
                correct += 1
            total += 1
            print(f"[Q{total}] subject={q['subject']} | "
                  f"predicted={predicted} | answer={q['answer']} | "
                  f"{'CORRECT' if is_correct else 'WRONG'}",
                  file=sys.stderr, flush=True)

        done = min(i + bs, len(prompts))
        elapsed = time.perf_counter() - t_infer_start
        avg_per_q = elapsed / done
        eta = avg_per_q * (len(prompts) - done)
        print(f"\r[mmlu_bench] {done}/{len(prompts)} questions | "
              f"elapsed {elapsed:.1f}s | ETA {eta:.1f}s | "
              f"batch {batch_idx + 1}/{total_batches} | "
              f"acc {correct}/{total} ({correct/total*100:.1f}%)",
              end="", file=sys.stderr, flush=True)
    print(file=sys.stderr)
    t_infer = time.perf_counter()

    accuracy = correct / total * 100 if total > 0 else 0.0
    total_ms = (t_infer - t_start) * 1000
    load_ms = (t_load - t_start) * 1000
    infer_ms = (t_infer - t_infer_start) * 1000

    print(f"[mmlu_bench] done: total={total_ms:.1f}ms load={load_ms:.1f}ms "
          f"infer={infer_ms:.1f}ms ({len(questions)} questions) "
          f"accuracy={accuracy:.1f}%",
          file=sys.stderr, flush=True)

    print(f"TOTAL_MS={total_ms:.1f}")
    print(f"LOAD_MS={load_ms:.1f}")
    print(f"INFER_MS={infer_ms:.1f}")
    print(f"NUM_QUESTIONS={len(questions)}")
    print(f"ACCURACY={accuracy:.1f}")


if __name__ == "__main__":
    main()
