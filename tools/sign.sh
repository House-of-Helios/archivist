#!/bin/bash
set -e
APP="$1"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
K="$ROOT/_devdata/signing/archivist.keychain-db"
if [ -f "$K" ] && [ -f "$ROOT/_devdata/signing/keychain-password" ]; then
  printf 'unlock-keychain -p "%s" "%s"\n' "$(cat "$ROOT/_devdata/signing/keychain-password")" "$K" | security -i
  trap 'security lock-keychain "$K" 2>/dev/null' EXIT
  RUNTIME="--options runtime"; ls "$APP"/Contents/MacOS/*.debug.dylib >/dev/null 2>&1 && RUNTIME=""
  codesign --force --deep $RUNTIME --keychain "$K" -s Archivist "$APP"
else
  echo "warning: no Archivist signing keychain; signing ad hoc (macOS will re-ask permissions after each build)"
  codesign --force --deep --options runtime -s - "$APP"
fi
