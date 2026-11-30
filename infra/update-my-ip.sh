#!/usr/bin/env bash
# Run this when your public IP changed and you can't reach SSH or the Jenkins UI any more.
# Find your IP by opening https://checkip.amazonaws.com in a browser on the laptop.
#
#   MY_IP=<new IP> bash infra/update-my-ip.sh --add   # add it, keep the IPs already allowed (max 5)
#   MY_IP=<ip1>,<ip2> bash infra/update-my-ip.sh      # replace the whole list
set -euo pipefail
DIR="$(dirname "$0")"
[[ -n "${MY_IP:-}" ]] || { echo "ERROR: Set MY_IP to your new public IP." >&2; exit 1; }

if [[ "${1:-}" == "--add" ]]; then
  source "$DIR/config.sh"
  sg=$(sg_id jenkins)
  [[ -n "$sg" ]] || die "Jenkins security group not found. Run infra/up.sh first."
  current=$(aws ec2 describe-security-group-rules --filters "Name=group-id,Values=$sg" \
    --query "SecurityGroupRules[?IsEgress==\`false\` && Description=='admin-ip' && FromPort==\`8080\`].CidrIpv4" \
    --output text | clean | tr '\t' '\n' | sed 's#/32$##' | grep -v '^$' || true)
  merged=$(printf '%s\n%s\n' "$current" "${MY_IP//,/$'\n'}" | grep -v '^$' | sort -u | paste -sd, -)
  log "Allowed IPs after adding: $merged"
  MY_IP="$merged" exec bash "$DIR/02-security-groups.sh"
fi
exec bash "$DIR/02-security-groups.sh"
