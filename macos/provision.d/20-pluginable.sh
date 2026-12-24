#!/bin/bash
# 20-pluginable.sh — install hestiacp-pluginable hooks. Runs as root, after
# the reboot HestiaCP's installer asks for.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

if [ ! -d /etc/hestiacp/hooks/.git ]; then
  cd /etc/hestiacp
  git clone --depth 1 --branch "v2.0.8" https://github.com/virtuosoft-dev/hestiacp-pluginable.git ./hooks
fi

cd /etc/hestiacp/hooks
bash ./post_install.sh
echo "pluginable ok"
