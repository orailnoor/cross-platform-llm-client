#!/usr/bin/env bash
# Überträgt die lokal eingetragenen Provider-Keys sicher in den LXC und
# startet den LiteLLM-Router neu. Keys werden nie ausgegeben.
set -euo pipefail
umask 077
TMP_DIR="$(mktemp -d /tmp/jarvis-providers.XXXXXX)"
REMOTE_TMP=""
cleanup() {
  rm -rf "$TMP_DIR"
  if [[ -n "$REMOTE_TMP" ]]; then
    ssh pve "rm -f -- '$REMOTE_TMP'" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT
DIR="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$DIR/.secrets/providers.local.env"
[[ -f "$SRC" ]] || { echo "fehlt: $SRC"; exit 1; }

# bestehende Server-Datei als Basis, damit nicht eingetragene Keys erhalten bleiben
ssh pve 'pct exec 102 -- sh -c "if test -f /opt/jarvis/secrets/providers.env; then cat /opt/jarvis/secrets/providers.env; fi"' > "$TMP_DIR/base.env"

python3 - "$SRC" "$TMP_DIR/base.env" "$TMP_DIR/merged.env" <<'PY'
import sys
local, base, merged_path = sys.argv[1:]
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
with open(merged_path, "w", encoding="utf-8") as f:
    for k, v in merged.items():
        f.write(f"{k}={v}\n")
print(f"{len([v for v in merged.values() if v])} gesetzte Keys")
PY

REMOTE_TMP="$(ssh pve 'umask 077; mktemp /root/jarvis-providers.XXXXXX')"
[[ "$REMOTE_TMP" =~ ^/root/jarvis-providers\.[[:alnum:]]+$ ]] || { REMOTE_TMP=""; exit 1; }
scp -q "$TMP_DIR/merged.env" "pve:$REMOTE_TMP"
ssh pve "pct push 102 '$REMOTE_TMP' /opt/jarvis/secrets/providers.env.new --perms 0600 && pct exec 102 -- bash -c 'chown jarvis:jarvis /opt/jarvis/secrets/providers.env.new && mv /opt/jarvis/secrets/providers.env.new /opt/jarvis/secrets/providers.env && systemctl restart jarvis-litellm && sleep 4 && systemctl is-active jarvis-litellm'"
echo "Keys angewendet, LiteLLM neu gestartet."
