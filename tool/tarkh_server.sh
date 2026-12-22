#!/usr/bin/env bash
# Start a Tarkh (quanta_core) OpenAI-compatible server.
#
# The model stays on this device. iPad, Android and other devices use it
# through PrivateLM → Settings → Tarkh server with this machine's LAN URL,
# without downloading the model again.
#
# Usage:
#   tool/tarkh_server.sh <model.tarkh|model.gguf> [extra quanta_core args...]
#
# Env:
#   TARKH_CORE   Path to the quanta_core binary (default: release build)
#   TARKH_HOST   Bind address (default: 0.0.0.0 so other devices can connect)
#   TARKH_PORT   Port (default: 8080)
#   TARKH_API_KEY  Optional bearer token (exported as LLAMA_API_KEY)
set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
core=${TARKH_CORE:-}
if [[ -z "$core" ]]; then
  for candidate in \
    "$repo/../tarkh/releases/quanta_core-linux-x86_64" \
    "/home/jonas/tarkh/releases/quanta_core-linux-x86_64" \
    "$(command -v quanta_core || true)"; do
    if [[ -n "$candidate" && -x "$candidate" ]]; then
      core=$candidate
      break
    fi
  done
fi
if [[ -z "$core" || ! -x "$core" ]]; then
  echo "quanta_core not found. Set TARKH_CORE=/path/to/quanta_core." >&2
  exit 1
fi

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <model.tarkh|model.gguf> [extra quanta_core args...]" >&2
  exit 2
fi

model=$1
shift
if [[ ! -f "$model" ]]; then
  echo "Model not found: $model" >&2
  exit 1
fi

host=${TARKH_HOST:-0.0.0.0}
port=${TARKH_PORT:-8080}
if [[ -n "${TARKH_API_KEY:-}" ]]; then
  export LLAMA_API_KEY="$TARKH_API_KEY"
fi

echo "Tarkh server: $host:$port · model=$model · core=$core"
exec "$core" --model "$model" --server --host "$host" --port "$port" "$@"
