#!/usr/bin/env bash
# Phase 6 housekeeping on a ZeroDown server (decisions.md #82-#85). Runs as root, sent inline
# through SSM Run Command by infra/11-ops.sh. Safe to re-run.
#   ops-setup.sh <app|agent|ci> <sns-topic-arn> <backup-bucket>
# All servers: journald capped at 200 MB; hourly disk check that emails (SNS) at 80 % full.
# app:   daily cleanup of old stopped containers and unused images.
# agent: daily cleanup of the Docker build cache (keeps 5 GB warm), dangling images and old
#        workspaces of deleted branches.
# ci:    Jenkins home backed up to S3 every 6 hours while running and when the server shuts down.
set -euo pipefail
ROLE="${1:-}"; TOPIC="${2:-}"; BUCKET="${3:-}"
[[ "$ROLE" =~ ^(app|agent|ci)$ && -n "$TOPIC" && -n "$BUCKET" ]] || { echo "Usage: ops-setup.sh <app|agent|ci> <topic-arn> <bucket>" >&2; exit 1; }
REGION="ap-south-1"
log() { echo "[$(date -u +%H:%M:%S)] $*"; }

timer() { # $1 name, $2 description, $3 command, $4 timer settings (lines)
  cat > "/etc/systemd/system/$1.service" <<UNIT
[Unit]
Description=$2
Wants=network-online.target
After=network-online.target
[Service]
Type=oneshot
ExecStart=$3
UNIT
  printf '[Unit]\nDescription=%s (schedule)\n[Timer]\n%b\n[Install]\nWantedBy=timers.target\n' "$2" "$4" \
    > "/etc/systemd/system/$1.timer"
  systemctl daemon-reload
  systemctl enable --now "$1.timer" >/dev/null
}

# --- journald: keep system logs from filling the small disks ---
install -d /etc/systemd/journald.conf.d
printf '[Journal]\nSystemMaxUse=200M\n' > /etc/systemd/journald.conf.d/zerodown.conf
systemctl restart systemd-journald
log "journald capped at 200 MB"

# --- disk check: one email per day per server when / is 80 % full or more ---
cat > /usr/local/bin/zerodown-diskcheck <<SCRIPT
#!/bin/bash
set -euo pipefail
used=\$(df --output=pcent / | tail -1 | tr -dc 0-9)
marker=/var/lib/zerodown/disk-alerted-\$(date -u +%F)
if (( used >= 80 )) && [[ ! -f \$marker ]]; then
  install -d /var/lib/zerodown
  aws sns publish --region $REGION --topic-arn "$TOPIC" \\
    --subject "ZeroDown: disk \${used}% full on $ROLE server" \\
    --message "The root disk of the ZeroDown $ROLE server (\$(hostname)) is \${used}% full. Docker images and caches are cleaned daily; check with: df -h and docker system df." >/dev/null
  touch \$marker
fi
echo "disk \${used}%"
SCRIPT
chmod 755 /usr/local/bin/zerodown-diskcheck
timer zerodown-diskcheck "ZeroDown disk space check" /usr/local/bin/zerodown-diskcheck "OnBootSec=10min\nOnUnitActiveSec=1h"
log "Hourly disk check installed (alerts at 80 %)"

# --- cleanup ---
case "$ROLE" in
  app)
    cat > /usr/local/bin/zerodown-cleanup <<'SCRIPT'
#!/bin/bash
# Stopped containers older than 7 days (the old colour is kept a while for its logs) and images
# no container uses. A rollback pulls its image from ECR again.
docker container prune -f --filter until=168h
docker image prune -af --filter until=168h
SCRIPT
    ;;
  agent)
    cat > /usr/local/bin/zerodown-cleanup <<'SCRIPT'
#!/bin/bash
# Build cache: keep the newest 5 GB so builds stay fast. Dangling images. Workspaces of branches
# and pull requests that have not been built for 14 days.
docker builder prune -af --keep-storage 5GB
docker image prune -f
find /home/jenkins/agent/workspace -mindepth 1 -maxdepth 1 -type d -mtime +14 -exec rm -rf {} +
SCRIPT
    ;;
  ci)
    cat > /usr/local/bin/zerodown-cleanup <<'SCRIPT'
#!/bin/bash
# Old Jenkins backup files left in /tmp by an interrupted upload.
find /tmp -maxdepth 1 -name 'zerodown-jenkins-*' -mtime +1 -exec rm -rf {} +
SCRIPT
    ;;
esac
chmod 755 /usr/local/bin/zerodown-cleanup
timer zerodown-cleanup "ZeroDown daily cleanup" /usr/local/bin/zerodown-cleanup "OnBootSec=20min\nOnUnitActiveSec=1d"
log "Daily cleanup installed ($ROLE)"

# --- Jenkins backup (controller only) ---
if [[ "$ROLE" == ci ]]; then
  cat > /usr/local/bin/zerodown-jenkins-backup <<SCRIPT
#!/bin/bash
# Jenkins configuration, jobs, build history, credentials (encrypted) and the keys needed to read
# them -> s3://$BUCKET/jenkins-backups/ (kept 14 days by the bucket's lifecycle rule).
# Left out: workspaces, caches, logs, the unpacked war and unpacked plugins (Jenkins recreates
# them from the .jpi files on start).
set -euo pipefail
ts=\$(date -u +%Y-%m-%dT%H%M%SZ)
tmp=\$(mktemp -d /tmp/zerodown-jenkins-XXXX)
trap 'rm -rf "\$tmp"' EXIT
set +e
tar -C /var/lib -czf "\$tmp/jenkins.tar.gz" --warning=no-file-changed \\
  --exclude='jenkins/workspace' --exclude='jenkins/caches' --exclude='jenkins/.cache' \\
  --exclude='jenkins/logs' --exclude='jenkins/war' --exclude='jenkins/plugins/*/*' \\
  --exclude='jenkins/fingerprints' --exclude='jenkins/*.log' jenkins
rc=\$?
set -e
(( rc <= 1 )) || { echo "tar failed (\$rc)" >&2; exit 1; }   # 1 = a file changed while reading
aws s3 cp "\$tmp/jenkins.tar.gz" "s3://$BUCKET/jenkins-backups/jenkins-\$ts.tar.gz" \\
  --region $REGION --sse AES256 --only-show-errors
echo "jenkins backup jenkins-\$ts.tar.gz \$(du -h "\$tmp/jenkins.tar.gz" | cut -f1)"
SCRIPT
  chmod 700 /usr/local/bin/zerodown-jenkins-backup
  timer zerodown-jenkins-backup "Back up Jenkins to S3" /usr/local/bin/zerodown-jenkins-backup "OnBootSec=15min\nOnUnitActiveSec=6h"
  # Also back up when the server shuts down (infra/stop-all.sh or the nightly auto-stop):
  # systemd runs ExecStop while the network is still up.
  cat > /etc/systemd/system/zerodown-jenkins-backup-on-stop.service <<'UNIT'
[Unit]
Description=Back up Jenkins to S3 when the server shuts down
Wants=network-online.target
After=network-online.target jenkins.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/true
ExecStop=/usr/local/bin/zerodown-jenkins-backup
TimeoutStopSec=180
[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable --now zerodown-jenkins-backup-on-stop.service >/dev/null
  log "Jenkins backup: every 6 h, 15 min after boot, and at shutdown"
fi
systemctl list-timers 'zerodown-*' --no-pager | head -8
