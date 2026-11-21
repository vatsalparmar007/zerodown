#!/usr/bin/env bash
# Stops every ZeroDown EC2 instance (tag Project=zerodown) so compute stops costing money.
# Run this whenever you finish working. Start again with infra/start-all.sh.
# Still charged while stopped: the instances' disks (EBS) and any Elastic IP.
source "$(dirname "$0")/config.sh"

ids=$(aws ec2 describe-instances \
  --filters "Name=tag:Project,Values=$PROJECT" "Name=instance-state-name,Values=pending,running" \
  --query 'Reservations[].Instances[].InstanceId' --output text | clean)
if [[ -z "$ids" ]]; then
  log "No running ZeroDown instances."
  exit 0
fi

# shellcheck disable=SC2086  # word-splitting wanted: one arg per instance ID
aws ec2 stop-instances --instance-ids $ids >/dev/null
log "Stopping: $ids"
# shellcheck disable=SC2086
aws ec2 wait instance-stopped --instance-ids $ids
log "All ZeroDown instances stopped."
