#!/usr/bin/env bash
# Register the locally running Flint server on THIS laptop for the PrivateLM app.
# - verifies the server is up + OpenAI-compatible
# - prints the base URL / model id to enter in the app (or use for CI notes)
# - optionally advertises it via mDNS/Bonjour (_flint._tcp) with avahi-publish
set -u

PORT="${FLINT_ROUTER_PORT:-8090}"          # router; use 8081 for a bare node
IP="${FLINT_HOST_OVERRIDE:-$(ip -4 -brief addr 2>/dev/null | awk '$1!="lo" && $3!=""{split($3,a,"/"); print a[1]; exit}')}"
IP="${IP:-127.0.0.1}"
BASE="http://${IP}:${PORT}"

echo "== Flint server check =="
echo "base: $BASE"
if curl -fsS -m 4 "$BASE/health" >/dev/null 2>&1; then
  echo "health: OK"
else
  echo "health: FAIL — start the server first:"
  echo "  LD_LIBRARY_PATH=<libdir> FLINT_MODEL=<...gguf> FLINT_HOST=0.0.0.0 FLINT_PORT=8081 dart run flint_server.dart"
  echo "  FLINT_NODES=http://127.0.0.1:8081 FLINT_ROUTER_PORT=$PORT dart run flint_router.dart"
fi
echo
echo "OpenAI-compatible API : ${BASE}/v1"
echo "chat/completions      : ${BASE}/v1/chat/completions"
echo "models                : ${BASE}/v1/models"
MODEL="$(curl -fsS -m 4 "${BASE}/v1/models" 2>/dev/null | sed -n 's/.*"id":"\([^"]*\)".*/\1/p' | head -1)"
echo "model id              : ${MODEL:-Flint-40B-A2.5B-8GB-REAP50-UD-IQ2_XXS}"
echo
echo "App registration: add server base ${BASE}  (+ /v1). iPhone/iPad same LAN; iOS Local Network permission; http allowed."

if [ "${FLINT_MDNS:-1}" = "1" ] && command -v avahi-publish >/dev/null 2>&1; then
  echo
  echo "== mDNS: advertising _flint._tcp 'flint' + flint.local on :${PORT} (Ctrl-C to stop) =="
  command -v avahi-publish-address >/dev/null 2>&1 && avahi-publish-address flint.local "${IP}" &
  exec avahi-publish -s flint _flint._tcp "${PORT}" "base=${BASE}"
else
  echo "(mDNS off; use ${BASE} or http://$(hostname).local:${PORT})"
fi
