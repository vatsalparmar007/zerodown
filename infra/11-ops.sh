#!/usr/bin/env bash
# Phase 6: operations (decisions #77-#86).
#   - SNS topic "zerodown-alerts" emailing ALERT_EMAIL (confirm the subscription email once)
#   - Lambda zerodown-db-backup    daily 02:00 IST: MongoDB -> s3://<bucket>/db-backups/<date>/ (30 days)
#   - Lambda zerodown-uptime       every 15 min: the always-on link (and the app server if running)
#   - Lambda zerodown-autostop     daily 01:00 IST: stops ZeroDown servers left running, emails a note
#   - CloudWatch alarms for failed/unsuccessful backups, site down, live-link errors, auto-stop failure
#   - on each running server: cleanup timers, disk alert, Jenkins backups (deploy/ops-setup.sh)
# Each function has its own IAM role with only what it needs. Safe to re-run.
# Usage (CloudShell): ALERT_EMAIL=you@example.com bash infra/11-ops.sh
DIR="$(dirname "$0")"
source "$DIR/config.sh"
ROOT="$(cd "$DIR/.." && pwd)"

[[ -n "${ALERT_EMAIL:-}" ]] || die "Set ALERT_EMAIL (where alerts go)."
TOPIC_NAME="${PROJECT}-alerts"
LIVE_URL=$(aws lambda get-function-url-config --function-name "${PROJECT}-web" --qualifier live \
  --query FunctionUrl --output text 2>/dev/null | clean)
APP_NAME=$(aws ssm get-parameter --name "/${PROJECT}/duckdns/app" --query Parameter.Value --output text 2>/dev/null | clean)
APP_URL=""; [[ -n "$APP_NAME" ]] && APP_URL="https://${APP_NAME}.duckdns.org"
[[ -n "$LIVE_URL" ]] || die "The Lambda live link (infra/09-lambda.sh) must exist first."
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# --- 1. S3 retention (30 days for database backups) ---
bash "$DIR/05-s3.sh"

# --- 2. SNS topic + email subscription ---
TOPIC_ARN=$(aws sns create-topic --name "$TOPIC_NAME" --tags "Key=Project,Value=$PROJECT" \
  --query TopicArn --output text)
subs=$(aws sns list-subscriptions-by-topic --topic-arn "$TOPIC_ARN" \
  --query "Subscriptions[?Endpoint=='$ALERT_EMAIL'].SubscriptionArn" --output text | clean)
if [[ -z "$subs" ]]; then
  aws sns subscribe --topic-arn "$TOPIC_ARN" --protocol email --notification-endpoint "$ALERT_EMAIL" >/dev/null
  log "Subscribed $ALERT_EMAIL to $TOPIC_NAME: click the link in the confirmation email from AWS"
else
  log "Subscription for $ALERT_EMAIL: $subs"
fi

# --- 3. IAM: one role per function, plus one for the scheduler ---
lambda_role() { # $1 role name, $2 function name, $3 extra policy statements (JSON, may be empty)
  local stmts
  if ! aws iam get-role --role-name "$1" >/dev/null 2>&1; then
    aws iam create-role --role-name "$1" --tags "Key=Project,Value=$PROJECT" \
      --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
    log "Created role $1"; NEW_ROLE=1
  fi
  stmts="{\"Effect\":\"Allow\",\"Action\":[\"logs:CreateLogStream\",\"logs:PutLogEvents\"],\"Resource\":\"arn:aws:logs:${REGION}:${ACCOUNT_ID}:log-group:/aws/lambda/$2:*\"}"
  [[ -n "$3" ]] && stmts="$stmts,$3"
  aws iam put-role-policy --role-name "$1" --policy-name permissions \
    --policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[$stmts]}"
}
NEW_ROLE=0
lambda_role "${PROJECT}-backup-role" "${PROJECT}-db-backup" \
  "{\"Effect\":\"Allow\",\"Action\":\"ssm:GetParameter\",\"Resource\":\"arn:aws:ssm:${REGION}:${ACCOUNT_ID}:parameter/${PROJECT}/prod/DATABASE_URL\"},
   {\"Effect\":\"Allow\",\"Action\":\"s3:PutObject\",\"Resource\":\"arn:aws:s3:::${BUCKET}/db-backups/*\"}"
lambda_role "${PROJECT}-uptime-role" "${PROJECT}-uptime" \
  "{\"Effect\":\"Allow\",\"Action\":\"ec2:DescribeInstances\",\"Resource\":\"*\"}"
lambda_role "${PROJECT}-autostop-role" "${PROJECT}-autostop" \
  "{\"Effect\":\"Allow\",\"Action\":\"ec2:DescribeInstances\",\"Resource\":\"*\"},
   {\"Effect\":\"Allow\",\"Action\":\"ec2:StopInstances\",\"Resource\":\"arn:aws:ec2:${REGION}:${ACCOUNT_ID}:instance/*\",
    \"Condition\":{\"StringEquals\":{\"aws:ResourceTag/Project\":\"${PROJECT}\"}}},
   {\"Effect\":\"Allow\",\"Action\":\"sns:Publish\",\"Resource\":\"$TOPIC_ARN\"}"
if ! aws iam get-role --role-name "${PROJECT}-scheduler-role" >/dev/null 2>&1; then
  aws iam create-role --role-name "${PROJECT}-scheduler-role" --tags "Key=Project,Value=$PROJECT" \
    --assume-role-policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Principal\":{\"Service\":\"scheduler.amazonaws.com\"},\"Action\":\"sts:AssumeRole\",\"Condition\":{\"StringEquals\":{\"aws:SourceAccount\":\"${ACCOUNT_ID}\"}}}]}" >/dev/null
  NEW_ROLE=1
fi
aws iam put-role-policy --role-name "${PROJECT}-scheduler-role" --policy-name invoke-ops-functions \
  --policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":\"lambda:InvokeFunction\",\"Resource\":[
    \"arn:aws:lambda:${REGION}:${ACCOUNT_ID}:function:${PROJECT}-db-backup\",
    \"arn:aws:lambda:${REGION}:${ACCOUNT_ID}:function:${PROJECT}-uptime\",
    \"arn:aws:lambda:${REGION}:${ACCOUNT_ID}:function:${PROJECT}-autostop\"]}]}"
# The servers may email disk alerts.
bash "$DIR/03-iam.sh" >/dev/null
(( NEW_ROLE )) && { log "Waiting for new IAM roles to become usable..."; sleep 12; }

# --- 4. package and deploy the functions (Node.js 22, arm64) ---
( cd "$ROOT/ops" && npm ci --omit=dev --ignore-scripts --no-audit --no-fund >/dev/null \
  && zip -qr "$TMP/ops.zip" ./*.mjs package.json node_modules )
log "Packaged ops functions ($(du -h "$TMP/ops.zip" | cut -f1))"

deploy_fn() { # $1 name, $2 handler file, $3 memory MB, $4 timeout s, $5 env JSON
  local fn="${PROJECT}-$1" role="arn:aws:iam::${ACCOUNT_ID}:role/${PROJECT}-$6-role"
  aws logs create-log-group --log-group-name "/aws/lambda/$fn" 2>/dev/null || true
  aws logs put-retention-policy --log-group-name "/aws/lambda/$fn" --retention-in-days 14
  if aws lambda get-function --function-name "$fn" >/dev/null 2>&1; then
    aws lambda update-function-code --function-name "$fn" --zip-file "fileb://$TMP/ops.zip" >/dev/null
    aws lambda wait function-updated-v2 --function-name "$fn"
    aws lambda update-function-configuration --function-name "$fn" --handler "$2.handler" \
      --memory-size "$3" --timeout "$4" --environment "$5" --role "$role" >/dev/null
    aws lambda wait function-updated-v2 --function-name "$fn"
    log "Updated $fn"
  else
    aws lambda create-function --function-name "$fn" --runtime nodejs22.x --architectures arm64 \
      --handler "$2.handler" --role "$role" --zip-file "fileb://$TMP/ops.zip" \
      --memory-size "$3" --timeout "$4" --environment "$5" --tags "Project=$PROJECT" >/dev/null
    aws lambda wait function-active-v2 --function-name "$fn"
    log "Created $fn"
  fi
}
deploy_fn db-backup db-backup 256 300 "Variables={BUCKET=$BUCKET}" backup
deploy_fn uptime uptime 128 60 "Variables={LIVE_URL=$LIVE_URL,APP_URL=$APP_URL}" uptime
deploy_fn autostop autostop 128 60 "Variables={PROJECT=$PROJECT,TOPIC_ARN=$TOPIC_ARN}" autostop

# --- 5. schedules (EventBridge Scheduler, times in India Standard Time) ---
schedule() { # $1 name, $2 expression
  local args=(--name "${PROJECT}-$1" --schedule-expression "$2" --schedule-expression-timezone Asia/Kolkata
    --flexible-time-window Mode=OFF --state ENABLED
    --target "Arn=arn:aws:lambda:${REGION}:${ACCOUNT_ID}:function:${PROJECT}-$1,RoleArn=arn:aws:iam::${ACCOUNT_ID}:role/${PROJECT}-scheduler-role,RetryPolicy={MaximumRetryAttempts=2}")
  if aws scheduler get-schedule --name "${PROJECT}-$1" >/dev/null 2>&1; then
    aws scheduler update-schedule "${args[@]}" >/dev/null
  else
    aws scheduler create-schedule "${args[@]}" >/dev/null
  fi
  log "Schedule ${PROJECT}-$1: $2 (IST)"
}
schedule db-backup "cron(0 2 * * ? *)"
schedule uptime "rate(15 minutes)"
schedule autostop "cron(0 1 * * ? *)"

# --- 6. alarms (CloudWatch -> SNS email, on both ALARM and back to OK) ---
alarm() { # $1 name, $2 function, $3 metric, $4 statistic, $5 period, $6 evaluations, $7 threshold, $8 comparison, $9 missing-data, $10 description
  aws cloudwatch put-metric-alarm --alarm-name "${PROJECT}-$1" --alarm-description "${10}" \
    --namespace AWS/Lambda --metric-name "$3" --dimensions "Name=FunctionName,Value=$2" \
    --statistic "$4" --period "$5" --evaluation-periods "$6" --datapoints-to-alarm "$6" \
    --threshold "$7" --comparison-operator "$8" --treat-missing-data "$9" \
    --alarm-actions "$TOPIC_ARN" --ok-actions "$TOPIC_ARN" --tags "Key=Project,Value=$PROJECT"
  log "Alarm ${PROJECT}-$1"
}
# Backups are daily, so both backup alarms look at a whole day (#87): a failure keeps the alarm in
# ALARM until a day passes without errors, instead of flipping back to OK an hour later.
alarm db-backup-failed  "${PROJECT}-db-backup" Errors Sum 86400 1 1 GreaterThanOrEqualToThreshold notBreaching \
  "The daily MongoDB backup failed in the last 24 hours. Logs: /aws/lambda/${PROJECT}-db-backup"
# "No successful backup in 24 h" = runs minus failed runs < 1. Catches a failing backup AND a schedule
# that stopped firing; it only returns to OK after a backup really succeeds.
aws cloudwatch put-metric-alarm --alarm-name "${PROJECT}-db-backup-not-succeeded" \
  --alarm-description "No successful MongoDB backup in the last 24 hours. Logs: /aws/lambda/${PROJECT}-db-backup" \
  --evaluation-periods 1 --datapoints-to-alarm 1 --threshold 1 --comparison-operator LessThanThreshold \
  --treat-missing-data breaching --alarm-actions "$TOPIC_ARN" --ok-actions "$TOPIC_ARN" \
  --tags "Key=Project,Value=$PROJECT" --metrics "[
    {\"Id\":\"ok\",\"Expression\":\"FILL(runs,0)-FILL(errs,0)\",\"Label\":\"Successful backups\",\"ReturnData\":true},
    {\"Id\":\"runs\",\"ReturnData\":false,\"MetricStat\":{\"Metric\":{\"Namespace\":\"AWS/Lambda\",\"MetricName\":\"Invocations\",\"Dimensions\":[{\"Name\":\"FunctionName\",\"Value\":\"${PROJECT}-db-backup\"}]},\"Period\":86400,\"Stat\":\"Sum\"}},
    {\"Id\":\"errs\",\"ReturnData\":false,\"MetricStat\":{\"Metric\":{\"Namespace\":\"AWS/Lambda\",\"MetricName\":\"Errors\",\"Dimensions\":[{\"Name\":\"FunctionName\",\"Value\":\"${PROJECT}-db-backup\"}]},\"Period\":86400,\"Stat\":\"Sum\"}}]"
log "Alarm ${PROJECT}-db-backup-not-succeeded"
# Replaced by the alarm above (it only counted runs, not successful runs).
aws cloudwatch delete-alarms --alarm-names "${PROJECT}-db-backup-missing" 2>/dev/null || true
alarm site-down         "${PROJECT}-uptime" Errors Sum 900 2 1 GreaterThanOrEqualToThreshold notBreaching \
  "FinImperium failed its health check twice in a row (30 minutes). Logs: /aws/lambda/${PROJECT}-uptime"
alarm uptime-not-running "${PROJECT}-uptime" Invocations Sum 3600 1 1 LessThanThreshold breaching \
  "The uptime check has not run for an hour."
alarm live-link-errors  "${PROJECT}-web" Errors Sum 300 1 5 GreaterThanOrEqualToThreshold notBreaching \
  "The always-on link (Lambda ${PROJECT}-web) failed 5+ times in 5 minutes."
alarm autostop-failed   "${PROJECT}-autostop" Errors Sum 3600 1 1 GreaterThanOrEqualToThreshold notBreaching \
  "The nightly auto-stop failed; servers may still be running. Run infra/stop-all.sh."

# --- 7. housekeeping on the running servers ---
SCRIPT_B64=$(base64 -w0 "$ROOT/deploy/ops-setup.sh")
for pair in app:app agent:agent jenkins:ci; do
  name="${PROJECT}-${pair%%:*}"; role="${pair##*:}"
  id=$(aws ec2 describe-instances --filters "Name=tag:Name,Values=$name" "Name=instance-state-name,Values=running" \
    --query 'Reservations[0].Instances[0].InstanceId' --output text | clean)
  if [[ -z "$id" ]]; then log "$name is not running: re-run this script when it is, to set up its timers"; continue; fi
  params=$(jq -nc --arg s "$SCRIPT_B64" --arg a "$role $TOPIC_ARN $BUCKET" \
    '{commands: ["set -e", ("echo " + $s + " | base64 -d > /root/ops-setup.sh"), ("bash /root/ops-setup.sh " + $a)]}')
  cmd=$(aws ssm send-command --instance-ids "$id" --document-name AWS-RunShellScript --parameters "$params" \
    --comment "zerodown ops $role" --query Command.CommandId --output text)
  status=Pending
  for _ in $(seq 1 36); do
    sleep 5
    status=$(aws ssm get-command-invocation --command-id "$cmd" --instance-id "$id" --query Status --output text 2>/dev/null | clean || echo Pending)
    case "$status" in Pending|InProgress|Delayed|"") ;; *) break ;; esac
  done
  aws ssm get-command-invocation --command-id "$cmd" --instance-id "$id" \
    --query '[StandardOutputContent,StandardErrorContent]' --output text | grep -v '^\s*$' | tail -12
  log "$name housekeeping: $status"
done
log "Phase 6 operations ready. Alerts go to $ALERT_EMAIL once the subscription is confirmed."
