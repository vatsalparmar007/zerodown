#!/usr/bin/env bash
# Runs a deploy on the app server through SSM Run Command (no SSH), using the "zerodown-deploy"
# document, and prints the server's output. The Jenkins pipeline does the same thing.
#   bash infra/deploy-remote.sh <prod|staging> <image-tag> [--simulate-failure|--allow-missing-secrets]
#   bash infra/deploy-remote.sh <prod|staging> --rollback
#   bash infra/deploy-remote.sh <prod|staging> --status
source "$(dirname "$0")/config.sh"

ENV_NAME="${1:-}"
ACTION="${2:-}"
OPTION="${3:-none}"
[[ -n "$ENV_NAME" && -n "$ACTION" ]] || die "Usage: bash infra/deploy-remote.sh <prod|staging> <image-tag|--rollback|--status> [option]"

ID=$(aws ec2 describe-instances \
  --filters "Name=tag:Name,Values=${PROJECT}-app" "Name=instance-state-name,Values=running" \
  --query 'Reservations[0].Instances[0].InstanceId' --output text | clean)
[[ -n "$ID" ]] || die "The app server is not running (start it with infra/start-all.sh)."

params=$(jq -nc --arg e "$ENV_NAME" --arg a "$ACTION" --arg o "$OPTION" \
  '{Environment: [$e], Action: [$a], Option: [$o]}')
CMD_ID=$(aws ssm send-command --instance-ids "$ID" --document-name "${PROJECT}-deploy" \
  --parameters "$params" --comment "$ENV_NAME $ACTION $OPTION" \
  --query 'Command.CommandId' --output text)
log "Sent to $ID (command $CMD_ID), waiting for the result..."

status="Pending"
for _ in $(seq 1 120); do   # up to 10 minutes, like the document's timeout
  sleep 5
  status=$(aws ssm get-command-invocation --command-id "$CMD_ID" --instance-id "$ID" \
    --query Status --output text 2>/dev/null | clean || echo Pending)
  case "$status" in Pending|InProgress|Delayed|"") ;; *) break ;; esac
done
aws ssm get-command-invocation --command-id "$CMD_ID" --instance-id "$ID" \
  --query '[StandardOutputContent, StandardErrorContent]' --output text
log "Result: $status"
[[ "$status" == Success ]]
