#!/bin/bash
# Run as root on the Proxmox host from the repo's factory/ directory.
set -euo pipefail
cd "$(dirname "$0")"

install -o root -g root -m 0755 p2p-gpu-test /usr/local/sbin/p2p-gpu-test
install -o root -g root -m 0755 -d /usr/local/lib/p2p-test
install -o root -g root -m 0644 p2p_check.py /usr/local/lib/p2p-test/p2p_check.py
install -o root -g root -m 0755 p2p-wake-time /usr/local/sbin/p2p-wake-time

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

setup_autosuspend() {
    local conf=/etc/autosuspend.conf activity=/usr/local/sbin/ai-activity
    [ -f "$conf" ] || return 0

    # Never power off while the test runs.
    if [ -f "$activity" ] && ! grep -q p2p-gpu-test "$activity"; then
        cp -a "$activity" "$activity.bak-p2p"
        sed -i '/^\[ -e \/run\/ai-keep-awake \]/a systemctl is-active -q p2p-gpu-test.service \&\& { say "p2p test"; exit 0; }' "$activity"
        grep -q p2p-gpu-test "$activity" || { echo "could not patch $activity" >&2; exit 1; }
    fi

    # Set the RTC alarm so the host wakes 10 min before a staged test.
    if ! grep -q 'wakeup.P2PTest' "$conf"; then
        cp -a "$conf" "$conf.bak-p2p"
        sed -i \
            -e 's|^wakeup_cmd = .*|wakeup_cmd = /bin/sh -c "echo 0 > /sys/class/rtc/rtc0/wakealarm \&\& echo {timestamp:.0f} > /sys/class/rtc/rtc0/wakealarm"|' \
            -e '/^wakeup_cmd = /a wakeup_delta = 600' \
            "$conf"
        cat >> "$conf" <<'EOF'

# Wake for the nightly P2P driver test, only when p2p-factory staged one
[wakeup.P2PTest]
class = Command
enabled = true
command = /usr/local/sbin/p2p-wake-time
EOF
        systemctl restart autosuspend.service
    fi
}

setup_autosuspend
systemctl daemon-reload
systemctl enable --now p2p-gpu-test.timer
systemctl list-timers p2p-gpu-test.timer --no-pager
