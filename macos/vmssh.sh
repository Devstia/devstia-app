#!/bin/bash
# vmssh.sh — ssh into the Devstia VM without the console.
# Resolves the guest IP from the VZ NAT DHCP leases by the pinned MAC,
# then runs ssh (or any command you pass) against it.
#   ./vmssh.sh                      interactive shell as debian
#   ./vmssh.sh 'uname -a'           run a command
#   KEY=~/devstia_deploy_key ./vmssh.sh   use a private key (recommended)
set -euo pipefail

MAC="${VM_MAC:-52:54:0:12:34:56}"      # VZ prints hw_address without leading zeros
LEASES="${LEASES:-/var/db/dhcpd_leases}"

IP=$(awk -v mac="$MAC" '
  /^[[:space:]]*\{/ { ip=""; hw="" }
  /ip_address=/    { sub(/.*=/, ""); ip=$0 }
  /hw_address=/    { sub(/.*=1,/, ""); sub(/.*=/, ""); hw=tolower($0) }
  /^[[:space:]]*\}/ { gsub(/[[:space:]]/,"",hw); if (hw == mac && ip != "") print ip }
' "$LEASES" | tail -1)

[ -n "$IP" ] || { echo "no lease for $MAC in $LEASES (VM not booted yet?)" >&2; exit 1; }

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
if [ -n "${KEY:-}" ]; then
  exec ssh -i "$KEY" "${SSH_OPTS[@]}" "debian@$IP" "$@"
else
  exec ssh "${SSH_OPTS[@]}" "debian@$IP" "$@"
fi
