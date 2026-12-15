#!/usr/bin/env bash
# Erzeugt eine lokale CA + Serverzertifikat für das JARVIS-Webinterface.
# Die CA (ca.crt) wird auf dem Smartphone als Nutzer-Zertifikat installiert,
# damit Chrome der PWA-Origin vertraut (nötig für Service Worker / Installation).
set -euo pipefail

IP="${1:-192.168.1.93}"
DIR=/etc/jarvis/tls
mkdir -p "$DIR"

if [[ -f "$DIR/server.crt" && "${FORCE:-0}" != "1" ]]; then
  echo "Zertifikate existieren bereits: $DIR (FORCE=1 zum Neuerzeugen)"
  exit 0
fi

openssl req -x509 -newkey rsa:4096 -sha256 -days 3650 -nodes \
  -keyout "$DIR/ca.key" -out "$DIR/ca.crt" \
  -subj "/CN=JARVIS Local CA/O=JARVIS"

openssl req -newkey rsa:2048 -sha256 -nodes \
  -keyout "$DIR/server.key" -out "$DIR/server.csr" \
  -subj "/CN=jarvis.local/O=JARVIS"

cat > "$DIR/server.ext" <<EOF
subjectAltName = IP:${IP}, DNS:jarvis.local, DNS:jarvis.lan, DNS:localhost, IP:127.0.0.1
extendedKeyUsage = serverAuth
EOF

openssl x509 -req -in "$DIR/server.csr" -CA "$DIR/ca.crt" -CAkey "$DIR/ca.key" \
  -CAcreateserial -out "$DIR/server.crt" -days 3650 -sha256 -extfile "$DIR/server.ext"

chmod 600 "$DIR/ca.key" "$DIR/server.key"
chown -R root:root "$DIR"
echo "CA:     $DIR/ca.crt"
echo "Server: $DIR/server.crt (SAN: IP $IP, jarvis.local)"
