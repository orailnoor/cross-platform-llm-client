#!/usr/bin/env bash
# Sync the redacted T3 corpus and update memories by stable thread identity.
set -euo pipefail
umask 077

LAPTOP="${JARVIS_LAPTOP:-jonas@192.168.1.109}"
IMPORT_SCRIPT="${JARVIS_T3_IMPORT:-/home/jonas/free_localai/jarvis/scripts/import_t3_chats.py}"
CORPUS="${JARVIS_WORKSPACE:-/opt/jarvis/workspace}/t3-chats"
DB="${JARVIS_DB:-${JARVIS_DATA:-/opt/jarvis/data}/jarvis.db}"
PYTHON="${JARVIS_PYTHON:-/opt/jarvis/core/venv/bin/python}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d /tmp/t3-sync.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

# Bash's quoting protects the operator-configured path passed to the remote shell.
printf -v IMPORT_QUOTED '%q' "$IMPORT_SCRIPT"
ssh -o BatchMode=yes -o ConnectTimeout=8 "$LAPTOP" \
  "set -eu; umask 077; tmp=\$(mktemp -d /tmp/t3-sync.XXXXXX); trap 'rm -rf \"\$tmp\"' EXIT; \
   python3 $IMPORT_QUOTED \"\$tmp\" >/dev/null; tar czf - -C \"\$tmp\" ." \
  > "$TMP/export.tgz"

mkdir -m 700 "$TMP/export"
tar xzf "$TMP/export.tgz" -C "$TMP/export" --no-same-owner --no-same-permissions
# The new exporter redacts BEFORE transport; refuse a legacy manifest rather
# than writing unredacted data using the old importer.
"$PYTHON" "$SCRIPT_DIR/sync_t3_memories.py" "$DB" "$TMP/export/memories.json"

mkdir -p "$CORPUS"
chmod 700 "$CORPUS"
shopt -s nullglob
for f in "$TMP/export"/thread-*.md; do
    # Second pass also redacts locally configured secrets.
    "$PYTHON" - "$SCRIPT_DIR" "$f" "$CORPUS" <<'PY'
import os, pathlib, sys, tempfile
sys.path.insert(0, sys.argv[1])
from import_t3_chats import redact
source, directory = pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])
with tempfile.NamedTemporaryFile(mode="w", dir=directory, encoding="utf-8", delete=False) as handle:
    handle.write(redact(source.read_text(encoding="utf-8")))
    tmp = pathlib.Path(handle.name)
tmp.replace(directory / source.name)
PY
done
echo "[t3-sync] Korpus und Memory aktualisiert"
