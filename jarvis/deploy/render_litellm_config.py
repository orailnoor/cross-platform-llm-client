#!/usr/bin/env python3
"""Erzeugt die LiteLLM-Konfiguration aus den vorhandenen Secrets.

Nur Anbieter, deren API-Key gesetzt ist, werden eingetragen. Es gibt immer
einen lokalen Eintrag (eigene KI-Anwendung über den Flint-Router), sodass
JARVIS auch ganz ohne Cloud-Keys funktioniert.
"""
import json
import os
import tempfile
from pathlib import Path

OUT = Path(os.environ.get("LITELLM_CONFIG", "/opt/jarvis/litellm/config.yaml"))
LOCAL_BASE = os.environ.get("JARVIS_LOCAL_BASE", "http://127.0.0.1:8090/v1")
LOCAL_MODEL = os.environ.get("JARVIS_LOCAL_MODEL", "bonsai-27b")


def env(k: str, d: str = "") -> str:
    return os.environ.get(k, "").strip() or d


# Basismodelle: name -> (litellm model string, api_base|None, key env|None, extra)
base: dict[str, tuple[str, str | None, str | None, dict]] = {
    "local-flint": (f"openai/{LOCAL_MODEL}", LOCAL_BASE, None, {"api_key": "local"}),
}
gemini_key_name = "GEMINI_API_KEY" if env("GEMINI_API_KEY") else "GOOGLE_API_KEY"
if env(gemini_key_name):
    base["gemini-flash"] = (f"gemini/{env('GEMINI_FAST_MODEL', 'gemini-2.5-flash')}", None, gemini_key_name, {})
    base["gemini-pro"] = (f"gemini/{env('GEMINI_PRO_MODEL', 'gemini-2.5-pro')}", None, gemini_key_name, {})
if env("OPENROUTER_API_KEY"):
    base["openrouter-auto"] = (f"openrouter/{env('OPENROUTER_MODEL', 'openrouter/free')}", None, "OPENROUTER_API_KEY", {})
if env("NVIDIA_API_KEY"):
    base["nvidia-nim"] = (f"nvidia_nim/{env('NVIDIA_MODEL', 'meta/llama-3.3-70b-instruct')}", None, "NVIDIA_API_KEY", {})
if env("GROQ_API_KEY"):
    base["groq-fast"] = (f"groq/{env('GROQ_MODEL', 'llama-3.3-70b-versatile')}", None, "GROQ_API_KEY", {})
if env("MISTRAL_API_KEY"):
    base["mistral"] = (f"mistral/{env('MISTRAL_MODEL', 'mistral-small-latest')}", None, "MISTRAL_API_KEY", {})
if env("HUGGINGFACE_API_KEY"):
    base["hf"] = (f"huggingface/{env('HUGGINGFACE_MODEL', 'meta-llama/Llama-3.3-70B-Instruct')}", None, "HUGGINGFACE_API_KEY", {})
if env("TOGETHER_API_KEY"):
    base["together"] = (f"together_ai/{env('TOGETHER_MODEL', 'meta-llama/Llama-3.3-70B-Instruct-Turbo')}", None, "TOGETHER_API_KEY", {})
if env("CEREBRAS_API_KEY"):
    base["cerebras"] = (f"cerebras/{env('CEREBRAS_MODEL', 'llama-3.3-70b')}", None, "CEREBRAS_API_KEY", {})


def first(*names: str) -> str:
    for n in names:
        if n in base:
            return n
    return "local-flint"


# Priorities for each class. Include every configured provider (including
# providers that were previously exposed only as manual aliases).
priorities = {
    "jarvis-fast": ("gemini-flash", "groq-fast", "cerebras", "openrouter-auto",
                    "nvidia-nim", "mistral", "together", "hf", "gemini-pro"),
    "jarvis-main": ("gemini-pro", "gemini-flash", "openrouter-auto", "nvidia-nim",
                    "groq-fast", "mistral", "cerebras", "together", "hf"),
    "jarvis-smart": ("openrouter-auto", "nvidia-nim", "gemini-pro", "groq-fast",
                     "gemini-flash", "mistral", "cerebras", "together", "hf"),
}
aliases = {"jarvis-local": "local-flint", **{name: first(*order)
                                           for name, order in priorities.items()}}

# Use concrete model names (not recursive aliases) for fallbacks. Each
# configured model is attempted at most once, then the local model.
fallbacks = []
for alias, order in priorities.items():
    selected = aliases[alias]
    if selected != "local-flint":
        chain = [name for name in order if name in base and name != selected]
        fallbacks.append({alias: [*chain, "jarvis-local"]})

entries: list[tuple[str, str, str | None, str | None, dict]] = []
for name, (model, api_base, keyenv, extra) in base.items():
    entries.append((name, model, api_base, keyenv, extra))
for alias, target in aliases.items():
    if alias == target:
        continue
    model, api_base, keyenv, extra = base[target]
    entries.append((alias, model, api_base, keyenv, extra))

lines = ["model_list:"]
for name, model, api_base, keyenv, extra in entries:
    lines += ["  - model_name: " + name, "    litellm_params:", "      model: " + json.dumps(model)]
    if api_base:
        lines.append("      api_base: " + json.dumps(api_base))
    if keyenv:
        lines.append(f"      api_key: os.environ/{keyenv}")
    for k, v in extra.items():
        lines.append(f"      {k}: " + json.dumps(v))

lines += ["", "router_settings:"]
if fallbacks:
    lines.append("  fallbacks: " + json.dumps(fallbacks))
lines += [
    "  num_retries: 2",
    "  retry_after: 2",
    "  allowed_fails: 2",
    "  cooldown_time: 30",
    "",
    "litellm_settings:",
    "  drop_params: true",
    "  request_timeout: 600",
    "",
    "general_settings:",
    "  master_key: os.environ/LITELLM_MASTER_KEY",
]
if env("LITELLM_DATABASE_URL"):
    lines.append("  database_url: os.environ/LITELLM_DATABASE_URL")

OUT.parent.mkdir(parents=True, exist_ok=True)
# Atomic replacement avoids leaving a partially written config after interruption.
tmp = None
try:
    with tempfile.NamedTemporaryFile(mode="w", dir=OUT.parent, encoding="utf-8", delete=False) as f:
        tmp = Path(f.name)
        f.write("\n".join(lines) + "\n")
    tmp.replace(OUT)
finally:
    if tmp and tmp.exists():
        tmp.unlink()
print(f"geschrieben: {OUT} ({len(entries)} Modelleinträge, {len(fallbacks)} Fallback-Ketten)")
