#!/usr/bin/env bash
# Creates (or updates) all ZeroDown base infrastructure. Safe to run any number of times.
# Usage: MY_IP=49.36.12.34[,103.251.1.2,...] ALERT_EMAIL=you@example.com bash infra/up.sh
DIR="$(dirname "$0")"
source "$DIR/config.sh"

# Check inputs before creating anything, so we never stop halfway because of a typo.
[[ -n "${MY_IP:-}" ]] || die "Set MY_IP (your laptop's public IP, from https://checkip.amazonaws.com)."
[[ -n "${ALERT_EMAIL:-}" ]] || die "Set ALERT_EMAIL (where billing alerts go)."

log "Account $ACCOUNT_ID, region $REGION"
for step in 01-network 02-security-groups 03-iam 04-ecr 05-s3 06-billing-alert; do
  log "=== $step ==="
  bash "$DIR/$step.sh"
done
log "All done. To delete everything: bash infra/teardown.sh"
