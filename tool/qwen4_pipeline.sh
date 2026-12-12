#!/bin/bash
# Qwen4-35B-A3B: wait for base download, merge the two LoRAs into the base
# (shard-wise, low RAM), convert to GGUF, quantize Q4_K_M + IQ2_XXS.
# Run on jonaspc as: nohup bash ~/qwen4-merge/pipeline.sh > logs/pipeline.outer.log 2>&1 &
set -e
cd ~/qwen4-merge
V=venv/bin
LOG="$PWD/logs/pipeline.log"
mkdir -p logs
say() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$LOG"; }

# ── 1) wait for the hf download to finish ──────────────────────────────────
say "waiting for base download..."
while pgrep -f "hf download Qwen/Qwen4-35B-A3B" >/dev/null 2>&1; do sleep 60; done
SHARDS=$(ls base/*.safetensors 2>/dev/null | wc -l)
say "download done: $SHARDS shards, $(du -sh base | cut -f1)"
test -f base/model.safetensors.index.json || { say "FATAL: no index.json"; exit 1; }
test "$SHARDS" -ge 30 || { say "FATAL: only $SHARDS shards"; exit 1; }

# ── 2) merge the LoRAs into the base (weights 1.0 / 1.0, linear sum) ────────
say "merging LoRAs (uncensored=1.0, pi=1.0)..."
$V/python merge_lora_shards.py --base base --out merged \
  --adapter uncensored:adapters/uncensored:1.0 \
  --adapter pi:adapters/pi:1.0 >> "$LOG" 2>&1
say "merge done: $(du -sh merged | cut -f1)"

# base no longer needed once merged (re-downloadable); reclaim ~114 GB
rm -rf base
say "reclaimed base; free now: $(df -h /home | tail -1 | awk '{print $4}')"

# ── 3) llama.cpp (convert + quantize) ──────────────────────────────────────
if [ ! -d llama.cpp ]; then
  say "cloning llama.cpp..."
  git clone --depth 1 https://github.com/ggml-org/llama.cpp.git llama.cpp >> "$LOG" 2>&1
fi
# torch (CPU wheel) is required by convert_hf_to_gguf.py
$V/pip install -q torch --index-url https://download.pytorch.org/whl/cpu >> "$LOG" 2>&1
$V/pip install -q gguf tokenizers transformers sentencepiece protobuf huggingface_hub >> "$LOG" 2>&1
say "building llama-quantize..."
cmake -B llama.cpp/build -S llama.cpp -DGGML_NATIVE=ON -DLLAMA_CURL=OFF \
      -DCMAKE_BUILD_TYPE=Release >> "$LOG" 2>&1
cmake --build llama.cpp/build --config Release -j 12 --target llama-quantize >> "$LOG" 2>&1
test -x llama.cpp/build/bin/llama-quantize || { say "FATAL: llama-quantize missing"; exit 1; }

# ── 4) convert merged bf16 -> GGUF f16, then quantize ──────────────────────
say "converting to GGUF f16..."
$V/python llama.cpp/convert_hf_to_gguf.py merged \
  --outfile Qwen4-35B-A3B-Merged-f16.gguf --outtype f16 >> "$LOG" 2>&1
say "f16 done: $(du -sh Qwen4-35B-A3B-Merged-f16.gguf | cut -f1)"

say "quantizing Q4_K_M..."
llama.cpp/build/bin/llama-quantize Qwen4-35B-A3B-Merged-f16.gguf \
  Qwen4-35B-A3B-Merged-Q4_K_M.gguf Q4_K_M >> "$LOG" 2>&1
say "quantizing IQ2_XXS..."
llama.cpp/build/bin/llama-quantize Qwen4-35B-A3B-Merged-f16.gguf \
  Qwen4-35B-A3B-Merged-IQ2_XXS.gguf IQ2_XXS >> "$LOG" 2>&1
say "quants: $(du -sh Qwen4-35B-A3B-Merged-*.gguf | tr '\n' ' ')"

# f16 intermediate no longer needed once quants exist
ls -la Qwen4-35B-A3B-Merged-Q4_K_M.gguf Qwen4-35B-A3B-Merged-IQ2_XXS.gguf >> "$LOG"
say "PIPELINE COMPLETE"
