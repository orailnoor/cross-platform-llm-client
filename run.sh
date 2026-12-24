#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# Flutter version pin for PrivateLM (Linux).
#
# Flutter 3.50.0 (released 2026-11-11) contains a Linux-embedder regression:
# the app frame is presented offset by half the window size (content center
# lands on the window's bottom-left corner), leaving most of the window black.
# Affects X11 (XWayland) and native Wayland, all renderer backends.
# Verified with a minimal `flutter create -e` app: broken on 3.50.0, correct
# on 3.47.9. Flutter's Dart-side rendering is unaffected — only the surface
# presentation is wrong.
#
# This script therefore runs the project with the last known-good stable,
# 3.47.9 (installed at ~/.local/share/flutter-3.47.9).
# Once the regression is fixed upstream, this pin can be lifted.
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail

FLUTTER_HOME="$HOME/.local/share/flutter-3.47.9"
if [ ! -x "$FLUTTER_HOME/bin/flutter" ]; then
  echo "error: pinned Flutter not found at $FLUTTER_HOME" >&2
  exit 1
fi

export PATH="$FLUTTER_HOME/bin:$PATH"

cd "$(dirname "$0")"

exec flutter run -d linux "$@"
