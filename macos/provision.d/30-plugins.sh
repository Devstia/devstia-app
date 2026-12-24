#!/bin/bash
# 30-plugins.sh — install the HCPP plugins into HestiaCP.
# (replaces 30-nodeapp.sh; delete that file if you added it)
# Runs as root, after 20-pluginable.sh. Edit the NAME:TAG pairs to pin
# different releases.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

PLUGINS=(
  "nodeapp:v2.1.2"
  "vscode:v2.0.0"
  "nodered:v2.2.3"
  "mailcatcher:v3.0.1"
  "vitepress:v2.1.1"
  "mysql8:v1.0.0"          # before ghost: ghost's install needs it
  "ghost:v3.0.0"
  "nodebb:v2.1.0"
)

for entry in "${PLUGINS[@]}"; do
  name="${entry%%:*}"
  tag="${entry##*:}"
  echo "--- plugin: $name $tag"

  cd /usr/local/hestia/plugins
  if [ ! -d "$name/.git" ]; then
    git clone --depth 1 --branch "$tag" \
      "https://github.com/virtuosoft-dev/hcpp-$name.git" "./$name"
  fi

  cd "$name"
  bash ./install

  mkdir -p /usr/local/hestia/data/hcpp/installed
  touch "/usr/local/hestia/data/hcpp/installed/$name"
done

systemctl restart hestia
echo "plugins ok"
