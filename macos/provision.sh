#!/bin/bash
# provision.sh — wait for the cloud-init boot to finish, then run the
# provisioning steps over ssh, unattended and re-runnable.
#
#   ./provision.sh                 run every provision.d/*.sh in order
#   ./provision.sh 20-plugins.sh   run just one step
#
# Requires key auth once:  ssh-copy-id debian@192.168.64.3
# Overrides: KEY=~/.ssh/id_ed25519  VM_USER=debian  LEASES=/var/db/dhcpd_leases
set -euo pipefail
cd "$(dirname "$0")"

KEY="${KEY:-$HOME/.ssh/id_ed25519}"
VM_USER="${VM_USER:-debian}"
LEASES="${LEASES:-/var/db/dhcpd_leases}"
IPFILE="${IPFILE:-./ip.txt}"
LOG="${LOG:-./provision.log}"
SSH_OPTS=(-i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=no
          -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5)

log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$LOG"; }

# --- 1. find the guest: any leased IP where our key is accepted --------------
# (port-22 probing alone picks the stale lease of an older VM)
try_ssh() {
  ssh "${SSH_OPTS[@]}" "$VM_USER@$1" true 2>/dev/null
}
find_ip() {
  awk '/ip_address=/{sub(/.*=/,""); print}' "$LEASES" 2>/dev/null | sort -u | while read -r ip; do
    if try_ssh "$ip"; then echo "$ip"; return; fi
  done
}

log "waiting for guest ssh (key auth)…"
IP=""
for _ in $(seq 1 150); do          # up to 5 minutes for boot
  IP=$(find_ip | head -1)
  [ -n "$IP" ] && break
  sleep 2
done
[ -n "$IP" ] || { log "no guest accepted key $KEY"; exit 1; }
echo "$IP" > "$IPFILE"
log "guest at $IP"
SSH=(ssh "${SSH_OPTS[@]}" "$VM_USER@$IP")
SCP=(scp "${SSH_OPTS[@]}")

# --- 2. wait for cloud-init to finish ----------------------------------------

log "waiting for cloud-init…"
"${SSH[@]}" 'cloud-init status --wait >/dev/null 2>&1 || true'
log "cloud-init done"

# --- 3. run the steps --------------------------------------------------------
STEPS=()
if [ $# -gt 0 ]; then
  STEPS=("$@")
else
  for f in provision.d/*.sh; do [ -e "$f" ] && STEPS+=("$f"); done
fi
[ ${#STEPS[@]} -gt 0 ] || { log "nothing to do (no provision.d/*.sh)"; exit 0; }

for f in "${STEPS[@]}"; do
  name=$(basename "$f")
  log "==> $name"
  if "${SSH[@]}" "test -f /var/lib/devstia/$name.done"; then
    log "    already done, skipping"
    continue
  fi
  "${SCP[@]}" "$f" "$VM_USER@$IP:/tmp/$name"
  if "${SSH[@]}" "sudo -n bash /tmp/$name" 2>&1 | tee -a "$LOG"; then
    "${SSH[@]}" "sudo -n mkdir -p /var/lib/devstia && sudo -n touch /var/lib/devstia/$name.done"
    log "    ok"
  else
    log "    FAILED — stopping"
    exit 1
  fi
done
log "all done"
