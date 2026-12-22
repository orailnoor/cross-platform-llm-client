#!/usr/bin/env python3
"""Erzeugt die LiteLLM-Konfiguration aus den vorhandenen Secrets.

Nur Anbieter, deren API-Key gesetzt ist, werden eingetragen. Es gibt immer
einen lokalen Eintrag (eigene KI-Anwendung über den Flint-Router), sodass
JARVIS auch ganz ohne Cloud-Keys funktioniert.
"""
import os
from pathlib import Path

OUT = Path(os.environ.get("LITELLM_CONFIG", "/opt/jarvis/litellm/config.yaml"))
LOCAL_BASE = os.environ.get("JARVIS_LOCAL_BASE", "http://127.0.0.1:8090/v1")
LOCAL_MODEL = os.environ.get("JARVIS_LOCAL_MODEL", "bonsai-27b")


def env(k: str, d: str = "") -> str:
    return os.environ.get(k, d)


# Basismodelle: name -> (litellm model string, api_base|None, key env|None, extra)
base: dict[str, tuple[str, str | None, str | None, dict]] = {
    "local-flint": (f"openai/{LOCAL_MODEL}", LOCAL_BASE, None, {"api_key": "local"}),
}
if env("GEMINI_API_KEY") or env("GOOGLE_API_KEY"):
    base["gemini-flash"] = (f"gemini/{env('GEMINI_FAST_MODEL', 'gemini-2.5-flash')}", None, "GEMINI_API_KEY", {})
    base["gemini-pro"] = (f"gemini/{env('GEMINI_PRO_MODEL', 'gemini-2.5-pro')}", None, "GEMINI_API_KEY", {})
if env("OPENROUTER_API_KEY"):
    base["openrouter-auto"] = (f"openrouter/{env('OPENROUTER_MODEL', 'google/gemini-2.5-flash')}", None, "OPENROUTER_API_KEY", {})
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


# Alias -> zugrundeliegendes Modell (wird als eigener Eintrag dupliziert)
aliases = {
    "jarvis-local": "local-flint",
    "jarvis-fast": first("gemini-flash", "groq-fast", "openrouter-auto", "nvidia-nim"),
    "jarvis-main": first("gemini-pro", "gemini-flash", "openrouter-auto", "nvidia-nim", "groq-fast"),
    "jarvis-smart": first("gemini-pro", "openrouter-auto", "nvidia-nim", "gemini-flash"),
}

fallbacks = []
for alias in ("jarvis-fast", "jarvis-main", "jarvis-smart"):
    chain = []
    for a in ("jarvis-smart", "jarvis-main", "jarvis-fast", "jarvis-local"):
        if a != alias and a not in chain and (a == "jarvis-local" or aliases[a] != "local-flint"):
            chain.append(a)
    # nur sinnvolle Fallbacks: nie auf ein schlechteres Cloud-Alias, immer lokal am Ende
    if aliases[alias] != "local-flint":
        fallbacks.append({alias: [x for x in ("jarvis-fast", "jarvis-local") if x != alias]})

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
    lines += ["  - model_name: " + name, "    litellm_params:", f"      model: \"{model}\""]
    if api_base:
        lines.append(f"      api_base: \"{api_base}\"")
    if keyenv:
        lines.append(f"      api_key: os.environ/{keyenv}")
    for k, v in extra.items():
        lines.append(f"      {k}: \"{v}\"")

lines += ["", "router_settings:"]
if fallbacks:
    lines.append("  fallbacks: " + str(fallbacks).replace("'", '"'))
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
OUT.write_text("\n".join(lines) + "\n")
print(f"geschrieben: {OUT} ({len(entries)} Modelleinträge, {len(fallbacks)} Fallback-Ketten)")
