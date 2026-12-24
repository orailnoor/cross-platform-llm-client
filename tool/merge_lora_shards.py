#!/usr/bin/env python3
"""Merge LoRA adapters into a Hugging Face base model, shard by shard.

Streams one safetensors shard at a time, so peak RAM stays at roughly
1x shard (float32 working copy) instead of the whole model. Uses torch
for tensor IO because the base weights are bfloat16 (numpy can't read bf16).

Usage:
  merge_lora_shards.py --base DIR --out DIR \
      --adapter NAME:PATH:WEIGHT [--adapter ...]

Every adapter must target the same base model. Deltas are summed linearly
(weight * alpha/r * B @ A), which is exact for adapters that target
disjoint modules and a sane default for overlapping ones.
"""
import argparse
import json
import os
import shutil
import sys

import torch
from safetensors import safe_open
from safetensors.torch import save_file


def load_adapter(path, weight):
    """Return {base_tensor_key: delta torch.FloatTensor} for one adapter."""
    cfg_path = os.path.join(path, "adapter_config.json")
    with open(cfg_path) as f:
        cfg = json.load(f)
    r = cfg.get("r", 8)
    alpha = cfg.get("lora_alpha", r)
    rank_pattern = cfg.get("rank_pattern") or {}
    alpha_pattern = cfg.get("alpha_pattern") or {}

    st_path = os.path.join(path, "adapter_model.safetensors")
    tensors = {}
    with safe_open(st_path, framework="pt") as f:
        for key in f.keys():
            tensors[key] = f.get_tensor(key)

    # Group lora_A / lora_B by module path.
    modules = {}
    for key, val in tensors.items():
        if ".lora_A.weight" not in key and ".lora_B.weight" not in key:
            continue
        mod, kind = key.rsplit(".lora_", 1)
        kind = kind.split(".")[0]  # A or B
        modules.setdefault(mod, {})[kind] = val

    deltas = {}
    for mod, ab in modules.items():
        if "A" not in ab or "B" not in ab:
            continue
        a = ab["A"].float()
        b = ab["B"].float()
        mod_r = rank_pattern.get(mod, r)
        mod_alpha = alpha_pattern.get(mod, alpha)
        scaling = mod_alpha / mod_r
        delta = (b @ a) * (scaling * weight)
        base_key = mod + ".weight"
        if base_key.startswith("base_model.model."):
            base_key = base_key[len("base_model.model."):]
        if base_key in deltas:
            deltas[base_key] += delta
        else:
            deltas[base_key] = delta
    print(f"  {path}: {len(deltas)} tensors, r={r}, alpha={alpha}, weight={weight}")
    return deltas


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--adapter", action="append", default=[],
                    help="NAME:PATH:WEIGHT")
    args = ap.parse_args()

    deltas = {}
    for spec in args.adapter:
        name, path, weight = spec.rsplit(":", 2)
        print(f"adapter {name}")
        for k, v in load_adapter(path, float(weight)).items():
            if k in deltas:
                deltas[k] += v
            else:
                deltas[k] = v
    print(f"total merged tensors: {len(deltas)}")

    os.makedirs(args.out, exist_ok=True)

    index_path = os.path.join(args.base, "model.safetensors.index.json")
    base_keys = set()
    if os.path.exists(index_path):
        with open(index_path) as f:
            shard_map = json.load(f)["weight_map"]
        base_keys = set(shard_map)
        shutil.copy2(index_path, os.path.join(args.out, "model.safetensors.index.json"))

    # Resolve adapter keys to base keys: exact, then naming variants, then a
    # unique suffix match (adapters are often saved with a different wrapper).
    resolved = {}
    for key, delta in deltas.items():
        cand = key
        if cand not in base_keys and base_keys:
            variants = []
            if cand.startswith("model.") and not cand.startswith("model.language_model."):
                variants.append("model.language_model." + cand[len("model."):])
            if cand.startswith("model.language_model."):
                variants.append("model." + cand[len("model.language_model."):])
            for v in variants:
                if v in base_keys:
                    cand = v
                    break
            else:
                suffix = ".".join(cand.split(".")[-4:])
                matches = [k for k in base_keys if k.endswith(suffix)]
                if len(matches) == 1:
                    cand = matches[0]
        resolved[cand] = resolved.get(cand, 0) + delta
    deltas = resolved

    # Copy every non-weight file and directory (config, tokenizer, tokenizer-compat/, ...).
    for fname in os.listdir(args.base):
        src = os.path.join(args.base, fname)
        if fname.endswith(".safetensors") or fname.endswith(".safetensors.index.json"):
            continue
        if os.path.isdir(src):
            if fname in (".cache",):
                continue
            shutil.copytree(src, os.path.join(args.out, fname), dirs_exist_ok=True)
        elif os.path.isfile(src):
            shutil.copy2(src, os.path.join(args.out, fname))

    applied = set()
    shards = sorted(f for f in os.listdir(args.base) if f.endswith(".safetensors"))
    for n, shard in enumerate(shards, 1):
        src = os.path.join(args.base, shard)
        dst = os.path.join(args.out, shard)
        with safe_open(src, framework="pt") as f:
            meta = f.metadata()
            out = {}
            for key in f.keys():
                arr = f.get_tensor(key)
                if key in deltas:
                    delta = deltas[key]
                    if arr.shape != delta.shape:
                        # e.g. stacked experts [E, out, in] + [out, in]
                        if arr.dim() > delta.dim() and tuple(arr.shape[-delta.dim():]) == tuple(delta.shape):
                            print(f"  note: broadcasting {key} {tuple(delta.shape)} over {tuple(arr.shape)}")
                        else:
                            raise SystemExit(
                                f"shape mismatch for {key}: base {tuple(arr.shape)} vs delta {tuple(delta.shape)}")
                    work = arr.float() + delta.to(arr.device)
                    out[key] = work.to(arr.dtype)
                    applied.add(key)
                else:
                    out[key] = arr
        save_file(out, dst, metadata=meta or {"format": "pt"})
        del out
        print(f"[{n}/{len(shards)}] {shard} written", flush=True)

    missing = sorted(set(deltas) - applied)
    if missing:
        print(f"WARNING: {len(missing)} adapter tensors had no base match, e.g. {missing[:5]}",
              file=sys.stderr)

    print("done ->", args.out)


if __name__ == "__main__":
    main()
