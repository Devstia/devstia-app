#!/bin/bash
# build-all.sh — the single entry point.
# Builds Devstia.app, builds the VM disk (Debian 13 + cloud-init + HestiaCP),
# then compresses the disk and embeds it in the app bundle.
#   ./build-all.sh
set -euo pipefail
cd "$(dirname "$0")"

APP="$PWD/Devstia.app"
SUPPORT="$HOME/Library/Application Support/Devstia"
DISK="$SUPPORT/disk.img"

# --- prompt: overwrite the app? ---------------------------------------------
if [ -d "$APP" ]; then
  read -r -p "Devstia.app exists. Overwrite it? [y/N] " ans || true
  case "${ans:-}" in
    y|Y|yes|YES) ;;
    *) echo "Aborted — keeping existing Devstia.app."; exit 0 ;;
  esac
fi

# --- prompt: overwrite the VM disk? -----------------------------------------
if [ -f "$DISK" ]; then
  read -r -p "VM disk exists at $DISK. Overwrite it? [y/N] " ans || true
  case "${ans:-}" in
    y|Y|yes|YES) ;;
    *) echo "Aborted — keeping existing VM disk."; exit 0 ;;
  esac
fi

./build-app.sh
./build-vm.sh

echo
echo "Built: $APP"
echo "Run:   open \"$APP\""
