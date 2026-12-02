#!/usr/bin/env bash
# Checks the newest Jenkins backup in S3 without touching Jenkins (decision #85): downloads it,
# tests the archive and confirms the files a restore needs are inside.
# Restore (on a new controller, Jenkins stopped):  tar -C /var/lib -xzf <backup> && chown -R jenkins: /var/lib/jenkins
# Usage (CloudShell): bash infra/jenkins-backup-check.sh
source "$(dirname "$0")/config.sh"

key=$(aws s3api list-objects-v2 --bucket "$BUCKET" --prefix jenkins-backups/jenkins- \
  --query 'sort_by(Contents,&LastModified)[-1].Key' --output text | clean)
[[ -n "$key" ]] || die "No Jenkins backups found in s3://$BUCKET/jenkins-backups/"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
aws s3 cp "s3://$BUCKET/$key" "$TMP/b.tar.gz" --only-show-errors
log "Newest backup: $key ($(du -h "$TMP/b.tar.gz" | cut -f1))"
tar -tzf "$TMP/b.tar.gz" > "$TMP/list" || die "Archive is damaged"
ok=1
for f in jenkins/config.xml jenkins/credentials.xml jenkins/secrets/master.key \
         jenkins/secrets/hudson.util.Secret jenkins/jobs/FinImperium/config.xml \
         jenkins/nodes/zerodown-agent/config.xml jenkins/.ssh/agent_ed25519; do
  if grep -qx "$f" "$TMP/list"; then log "  ok       $f"; else log "  MISSING  $f"; ok=0; fi
done
log "Files in archive: $(wc -l < "$TMP/list"), plugins: $(grep -c '^jenkins/plugins/[^/]*\.jpi$' "$TMP/list")"
(( ok )) && log "Jenkins backup check: PASS" || die "Jenkins backup check: FAIL"
