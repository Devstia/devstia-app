#!/bin/bash
# 10-hestia.sh — install HestiaCP with the Devstia options. Runs as root.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
export TERM="${TERM:-xterm}"      # non-tty ssh: keep tput happy

cd /tmp
curl -fsSL -o hst-install.sh https://raw.githubusercontent.com/hestiacp/hestiacp/release/install/hst-install-debian.sh
chmod +x hst-install.sh

bash hst-install.sh \
  --hostname 'cp.dev.pw' \
  --username 'devstia' \
  --email 'devstia@dev.pw' \
  --password 'devstia' \
  --multiphp '8.2,8.3,8.4,8.5' \
  --named no \
  --postgresql yes \
  --exim no \
  --dovecot no \
  --clamav no \
  --spamassassin no \
  --fail2ban no \
  --webterminal yes \
  --interactive no \
  --force

rm -f /tmp/hst-install.sh
echo "hestia ok"
