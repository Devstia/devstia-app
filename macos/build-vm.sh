#!/bin/bash
# build-vm.sh — create the Debian 13 VM disk from scratch, provision it,
# shut it down cleanly, then compress + embed it in Devstia.app.
#
# Build disk is BUILD_SIZE (16G) so compression is fast; the app grows the
# sparse file to 1TiB at first run and the guest grows the partition on boot.
set -euo pipefail
cd "$(dirname "$0")"

SUPPORT="$HOME/Library/Application Support/Devstia"
BUILD="$PWD/build"
APP="$PWD/Devstia.app"
VFKIT="${VF_KIT:-$APP/Contents/Resources/vfkit}"
[ -x "$VFKIT" ] || VFKIT="$PWD/vfkit"
BUILD_SIZE="${BUILD_SIZE:-16G}"
CLOUD_URL="https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-arm64.raw"
KEY="$BUILD/keys/devstia_key"
DISK="$SUPPORT/disk.img"
MAC="52:54:00:12:34:56"

[ -x "$VFKIT" ] || { echo "vfkit missing — run build-app.sh first"; exit 1; }
[ -x ./provision.sh ] || { echo "provision.sh missing"; exit 1; }
mkdir -p "$BUILD" "$SUPPORT"

echo "==> ssh key"
mkdir -p "$BUILD/keys"
[ -f "$KEY" ] || ssh-keygen -q -t ed25519 -f "$KEY" -N "" -C devstia
chmod 600 "$KEY"
PUB="$(cat "$KEY.pub")"

echo "==> cloud image -> sparse $BUILD_SIZE disk"
rm -f "$DISK" "$SUPPORT/efivars.fd" "$BUILD/console.log" "$BUILD/ip.txt"
CACHE="$BUILD/debian-13-genericcloud-arm64.raw"
[ -f "$CACHE" ] || curl -fL -o "$CACHE" "$CLOUD_URL"     # cached across rebuilds
cp "$CACHE" "$DISK"
truncate -s "$BUILD_SIZE" "$DISK"

echo "==> render user-data"
awk -v key="$PUB" '{ gsub(/__SSH_PUBKEY__/, key); print }' user-data.tmpl > "$BUILD/user-data"
cp meta-data "$BUILD/meta-data"

echo "==> first boot (cloud-init)"
"$VFKIT" --cpus 4 --memory 4096 \
  --bootloader "efi,variable-store=$SUPPORT/efivars.fd,create" \
  --device "virtio-blk,path=$DISK" \
  --device "virtio-net,nat,mac=$MAC" \
  --device "virtio-serial,logFilePath=$BUILD/console.log" \
  --device virtio-rng \
  --cloud-init "$BUILD/user-data,$BUILD/meta-data" \
  > "$BUILD/vfkit.log" 2>&1 &
VFPID=$!
cleanup() { kill "$VFPID" 2>/dev/null || true; }
trap cleanup EXIT

echo "==> provisioning (ssh)"
KEY="$KEY" IPFILE="$BUILD/ip.txt" ./provision.sh
IP="$(cat "$BUILD/ip.txt")"
SSH=(ssh -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=no \
     -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "debian@$IP")

echo "==> reboot (HestiaCP requires a restart before plugins)"
"${SSH[@]}" 'sudo -n systemctl reboot' || true
sleep 5
for _ in $(seq 1 120); do
  sleep 2
  "${SSH[@]}" true 2>/dev/null && break
done
"${SSH[@]}" true || { echo "guest did not come back after reboot"; exit 1; }

echo "==> plugins (ssh)"
KEY="$KEY" IPFILE="$BUILD/ip.txt" ./provision.sh
IP="$(cat "$BUILD/ip.txt")"
SSH=(ssh -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=no \
     -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "debian@$IP")

echo "==> verify HestiaCP"
"${SSH[@]}" 'systemctl is-active hestia; curl -sk -o /dev/null -w "panel http %{http_code}\n" https://127.0.0.1:8083/'

echo "==> clean shutdown"
"${SSH[@]}" 'sudo -n systemctl poweroff' || true
for _ in $(seq 1 60); do kill -0 "$VFPID" 2>/dev/null || break; sleep 1; done
if kill -0 "$VFPID" 2>/dev/null; then echo "VM did not power off, killing"; kill "$VFPID" || true; fi
wait "$VFPID" 2>/dev/null || true
trap - EXIT

echo "==> compress and embed"
gzip -9 -c "$DISK" > "$BUILD/disk.img.gz"
ls -lh "$BUILD/disk.img.gz"
cp "$BUILD/disk.img.gz" "$APP/Contents/Resources/disk.img.gz"
stat -f%z "$DISK" > "$APP/Contents/Resources/disk.img.size"
cp "$KEY" "$APP/Contents/Resources/devstia_key"
chmod 600 "$APP/Contents/Resources/devstia_key"

echo "==> re-sign"
codesign --force --sign - "$APP"
codesign --force --entitlements vfkit.entitlements --sign - "$APP/Contents/Resources/vfkit"
echo "==> done: $APP"
