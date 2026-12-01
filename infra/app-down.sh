#!/usr/bin/env bash
# Terminates (permanently deletes) the app server and its disk. The images stay in ECR and the
# secrets stay in SSM, so infra/08-app.sh + a deploy brings everything back.
# Use stop-all.sh instead if you only want to pause it.
source "$(dirname "$0")/config.sh"

id=$(instance_id "${PROJECT}-app")
[[ -n "$id" ]] || { log "No app server found."; exit 0; }
read -rp "Permanently delete the app server $id and its disk? Type 'yes': " answer
[[ "$answer" == "yes" ]] || die "Aborted."
aws ec2 terminate-instances --instance-ids "$id" >/dev/null
aws ec2 wait instance-terminated --instance-ids "$id"
log "Terminated: $id"
