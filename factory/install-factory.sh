#!/bin/bash
# Run as root inside the p2p-factory container from the repo's factory/ directory.
set -euo pipefail
cd "$(dirname "$0")"

install -o root -g root -m 0755 factory-run.sh /usr/local/bin/p2p-factory-run
install -o factory -g factory -m 0755 -d /srv/p2p-stage
install -o factory -g factory -m 0700 -d /home/factory/.config
env_file=/home/factory/.config/p2p-factory.env
[ -f "$env_file" ] || install -o root -g root -m 0600 /dev/null "$env_file"
chown root:root "$env_file"; chmod 0600 "$env_file"

cat > /etc/systemd/system/p2p-factory.service <<EOF
[Unit]
Description=Port P2P patches to new NVIDIA releases and stage GPU tests
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
User=factory
EnvironmentFile=$env_file
ExecStart=/usr/local/bin/p2p-factory-run
TimeoutStartSec=3h
EOF

cat > /etc/systemd/system/p2p-factory.timer <<'EOF'
[Unit]
Description=Run p2p-factory hourly

[Timer]
OnCalendar=hourly
RandomizedDelaySec=5min

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now p2p-factory.timer
