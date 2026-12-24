#!/bin/bash
# 05-base.sh — guest-side extras: grow the root filesystem to fill the
# (sparse 1TiB) disk on every boot. Runs as root via provision.sh.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update -q
apt-get install -y -q cloud-guest-utils curl ca-certificates sudo

cat > /usr/local/sbin/devstia-growroot <<'EOF'
#!/bin/sh
set -e
DEV=/dev/vda
PART=1
growpart "$DEV" "$PART" || true
resize2fs "${DEV}${PART}" || true
EOF
chmod +x /usr/local/sbin/devstia-growroot

cat > /etc/systemd/system/devstia-growroot.service <<'EOF'
[Unit]
Description=Grow root filesystem to fill disk
After=local-fs.target
Before=systemd-user-sessions.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/devstia-growroot
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable devstia-growroot.service
echo "base ok"
