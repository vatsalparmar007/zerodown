#!/usr/bin/env bash
# Terminates (permanently deletes) the Jenkins controller and build agent, including their disks.
# Use stop-all.sh instead if you only want to pause them.
source "$(dirname "$0")/config.sh"

ids=""
for name in "${PROJECT}-jenkins" "${PROJECT}-agent"; do
  id=$(instance_id "$name")
  if [[ -n "$id" ]]; then ids="$ids $id"; fi
done
ids="${ids# }"
[[ -n "$ids" ]] || { log "No Jenkins instances found."; exit 0; }

read -rp "Permanently delete $ids and their disks (Jenkins jobs and settings are lost)? Type 'yes': " answer
[[ "$answer" == "yes" ]] || die "Aborted."
# shellcheck disable=SC2086  # one argument per instance ID
aws ec2 terminate-instances --instance-ids $ids >/dev/null
# shellcheck disable=SC2086
aws ec2 wait instance-terminated --instance-ids $ids
log "Terminated: $ids"
