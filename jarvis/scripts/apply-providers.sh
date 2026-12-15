#!/usr/bin/env bash
# Überträgt die lokal eingetragenen Provider-Keys sicher in den LXC und
# startet den LiteLLM-Router neu. Keys werden nie ausgegeben.
set -euo pipefail
DIR="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$DIR/.secrets/providers.local.env"
[[ -f "$SRC" ]] || { echo "fehlt: $SRC"; exit 1; }

# bestehende Server-Datei als Basis, damit nicht eingetragene Keys erhalten bleiben
ssh pve 'pct exec 102 -- cat /opt/jarvis/secrets/providers.env 2>/dev/null' > /tmp/providers.base.env || true

python3 - "$SRC" /tmp/providers.base.env <<'PY'
import sys
local, base = sys.argv[1], sys.argv[2]
def parse(p):
    d = {}
    try:
        for line in open(p, encoding="utf-8"):
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            d[k.strip()] = v.strip()
    except FileNotFoundError:
        pass
    return d
merged = parse(base)
for k, v in parse(local).items():
    if v:
        merged[k] = v
with open("/tmp/providers.merged.env", "w", encoding="utf-8") as f:
    for k, v in merged.items():
        f.write(f"{k}={v}\n")
print(f"{len([v for v in merged.values() if v])} gesetzte Keys")
PY

scp -q /tmp/providers.merged.env pve:/root/providers.merged.env
ssh pve 'pct push 102 /root/providers.merged.env /opt/jarvis/secrets/providers.env && pct exec 102 -- bash -c "chown jarvis:jarvis /opt/jarvis/secrets/providers.env && chmod 600 /opt/jarvis/secrets/providers.env && systemctl restart jarvis-litellm && sleep 4 && systemctl is-active jarvis-litellm"'
rm -f /tmp/providers.base.env /tmp/providers.merged.env
echo "Keys angewendet, LiteLLM neu gestartet."
