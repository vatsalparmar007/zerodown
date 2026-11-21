#!/usr/bin/env bash
# Starts every stopped ZeroDown EC2 instance (tag Project=zerodown) and prints their new
# public IPs. Without an Elastic IP, an instance gets a NEW public IP after every stop/start,
# so update DuckDNS (app server) and your Jenkins URL if they changed.
source "$(dirname "$0")/config.sh"

ids=$(aws ec2 describe-instances \
  --filters "Name=tag:Project,Values=$PROJECT" "Name=instance-state-name,Values=stopped" \
  --query 'Reservations[].Instances[].InstanceId' --output text | clean)
if [[ -z "$ids" ]]; then
  log "No stopped ZeroDown instances."
  exit 0
fi

# shellcheck disable=SC2086  # word-splitting wanted: one arg per instance ID
aws ec2 start-instances --instance-ids $ids >/dev/null
log "Starting: $ids"
# shellcheck disable=SC2086
aws ec2 wait instance-running --instance-ids $ids
# shellcheck disable=SC2086
aws ec2 describe-instances --instance-ids $ids --output table \
  --query 'Reservations[].Instances[].{Name: Tags[?Key==`Name`]|[0].Value, PublicIP: PublicIpAddress, PrivateIP: PrivateIpAddress}'
log "Running. If the app server's public IP changed, update DuckDNS."
