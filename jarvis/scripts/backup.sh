#!/usr/bin/env bash
# JARVIS Backup – versionierte Snapshots auf QNAP (RAID5) und Synology (RAID1).
# Läuft als Benutzer jarvis auf dem AI-LXC. Wird täglich 03:30 vom JARVIS-Core-Scheduler gestartet.
set -euo pipefail

STAMP="$(date +%Y%m%d-%H%M%S)"
SRC=/opt/jarvis
TMP="$(mktemp -d /tmp/jarvis-backup.XXXXXX)"
SNAP="jarvis-$STAMP.tar.gz"
QNAP_TARGET=/share/CACHEDEV1_DATA/Backup_JARVIS
SYN_TARGET=/volume1/Jonas/Backup_JARVIS
QNAP="admin@192.168.1.60"
SYN="jonas@192.168.1.9"
KEEP_DAYS="${JARVIS_BACKUP_KEEP_DAYS:-30}"

trap 'rm -rf "$TMP"' EXIT

echo "[backup] $STAMP start"

# Konsistenter SQLite-Dump (WAL-sicher)
# (wird unten in das Staging-Verzeichnis geschrieben)

# Staging: konsistenter DB-Dump + ausgewählte Verzeichnisse, dann ein Archiv
mkdir -p "$TMP/stage"
cp -a "$SRC/data" "$SRC/core" "$SRC/web" "$SRC/workspace" "$SRC/scripts" "$TMP/stage/" 2>/dev/null || true
rm -rf "$TMP/stage/core/venv"
if [[ -f "$SRC/data/jarvis.db" ]]; then
  sqlite3 "$SRC/data/jarvis.db" ".backup '$TMP/stage/data/jarvis.db'"
  rm -f "$TMP/stage/data/jarvis.db-wal" "$TMP/stage/data/jarvis.db-shm"
fi
tar czf "$TMP/$SNAP" -C "$TMP/stage" .

echo "[backup] Archiv: $(du -h "$TMP/$SNAP" | cut -f1)"

# Secrets optional verschlüsselt mitsichern (nie im Klartext)
if [[ -n "${JARVIS_BACKUP_PASSPHRASE:-}" && -d "$SRC/secrets" ]]; then
  tar czf - -C "$SRC" secrets \
    | openssl enc -aes-256-cbc -pbkdf2 -salt -pass env:JARVIS_BACKUP_PASSPHRASE \
      -out "$TMP/secrets-$STAMP.tar.gz.enc"
  echo "[backup] Secrets verschlüsselt gesichert"
fi

for target in "$QNAP:$QNAP_TARGET" "$SYN:$SYN_TARGET"; do
  host="${target%%:*}"
  dir="${target#*:}"
  ssh -o BatchMode=yes -o ConnectTimeout=8 "$host" "mkdir -p '$dir/snapshots'"
  # cat statt scp: funktioniert auch auf alten DSM/QTS-Versionen ohne scp/sftp
  ssh -o BatchMode=yes "$host" "cat > '$dir/snapshots/$SNAP'" < "$TMP/$SNAP"
  if [[ -f "$TMP/secrets-$STAMP.tar.gz.enc" ]]; then
    ssh -o BatchMode=yes "$host" "cat > '$dir/snapshots/secrets-$STAMP.tar.gz.enc'" < "$TMP/secrets-$STAMP.tar.gz.enc"
  fi
  ssh -o BatchMode=yes "$host" "cd '$dir/snapshots' && find . -name 'jarvis-*.tar.gz' -mtime +$KEEP_DAYS -delete; find . -name 'secrets-*.enc' -mtime +$KEEP_DAYS -delete; ls -1t | head -3"
  echo "[backup] ok -> $host:$dir/snapshots"
done

echo "[backup] fertig"
