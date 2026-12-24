#!/usr/bin/env bash
# Supervisor: keep a process running; restart on crash; re-join on recovery.
# Usage: run_with_restart.sh <logfile> <command...>
set -u
LOG="${1:?logfile}"; shift
echo "[supervisor] starting: $* (log=$LOG)"
while true; do
  "$@" >>"$LOG" 2>&1
  rc=$?
  echo "[supervisor] exited rc=$rc at $(date -Is); restarting in 1s" | tee -a "$LOG"
  sleep 1
done
