#!/bin/bash
# Run as root on the Proxmox host from the repo's factory/ directory.
set -euo pipefail
cd "$(dirname "$0")"

install -o root -g root -m 0755 p2p-gpu-test /usr/local/sbin/p2p-gpu-test
install -o root -g root -m 0755 -d /usr/local/lib/p2p-test
install -o root -g root -m 0644 p2p_check.py /usr/local/lib/p2p-test/p2p_check.py

cat > /etc/systemd/system/p2p-gpu-test.service <<'EOF'
[Unit]
Description=Nightly P2P driver test with staged build from p2p-factory

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/p2p-gpu-test
TimeoutStartSec=45min
EOF

cat > /etc/systemd/system/p2p-gpu-test.timer <<'EOF'
[Unit]
Description=Run the P2P driver test in the nightly window

[Timer]
OnCalendar=*-*-* 03:05:00
Persistent=false

[Install]
WantedBy=timers.target
EOF

echo 'claude ALL=(root) NOPASSWD: /usr/local/sbin/p2p-gpu-test "", /usr/local/sbin/p2p-gpu-test --force, /usr/local/sbin/p2p-gpu-test --dry-run' > /etc/sudoers.d/claude-p2p-test
chmod 0440 /etc/sudoers.d/claude-p2p-test
visudo -cf /etc/sudoers.d/claude-p2p-test

systemctl daemon-reload
systemctl enable --now p2p-gpu-test.timer
systemctl list-timers p2p-gpu-test.timer --no-pager
