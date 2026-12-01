#!/usr/bin/env bash
# Phase 5, step 3: fixed names and HTTPS for the app server and Jenkins (decisions #69-#74).
# Needs the DuckDNS names and token in SSM (bash infra/duckdns.sh) and the servers running.
#   1. updates IAM (servers may read their DuckDNS name/token) and the security groups
#      (Jenkins moves from port 8080 to 443)
#   2. runs deploy/https-setup.sh on each running server through SSM Run Command
# Usage (CloudShell): MY_IP=<your IP(s)> bash infra/10-https.sh      (MY_IP as for 02-security-groups.sh)
DIR="$(dirname "$0")"
source "$DIR/config.sh"
ROOT="$(cd "$DIR/.." && pwd)"

[[ -n "${MY_IP:-}" ]] || die "Set MY_IP (see infra/02-security-groups.sh); open https://checkip.amazonaws.com"
for p in app ci token; do
  aws ssm get-parameter --name "/${PROJECT}/duckdns/$p" >/dev/null 2>&1 || die "Run infra/duckdns.sh first."
done
bash "$DIR/03-iam.sh"
bash "$DIR/02-security-groups.sh"
sleep 10   # IAM changes take a few seconds to reach the instances

SCRIPT_B64=$(base64 -w0 "$ROOT/deploy/https-setup.sh")
run_on() { # $1 instance Name tag, $2 role (app|ci)
  local id cmd params status
  id=$(aws ec2 describe-instances --filters "Name=tag:Name,Values=$1" "Name=instance-state-name,Values=running" \
    --query 'Reservations[0].Instances[0].InstanceId' --output text | clean)
  if [[ -z "$id" ]]; then log "$1 is not running, skipped"; return 0; fi
  params=$(jq -nc --arg s "$SCRIPT_B64" --arg r "$2" \
    '{commands: ["set -e", ("echo " + $s + " | base64 -d > /root/https-setup.sh"), ("bash /root/https-setup.sh " + $r)],
      executionTimeout: ["900"]}')
  cmd=$(aws ssm send-command --instance-ids "$id" --document-name AWS-RunShellScript \
    --parameters "$params" --comment "zerodown https $2" --query Command.CommandId --output text)
  log "$1 ($id): HTTPS setup started"
  status=Pending
  for _ in $(seq 1 180); do
    sleep 5
    status=$(aws ssm get-command-invocation --command-id "$cmd" --instance-id "$id" \
      --query Status --output text 2>/dev/null | clean || echo Pending)
    case "$status" in Pending|InProgress|Delayed|"") ;; *) break ;; esac
  done
  aws ssm get-command-invocation --command-id "$cmd" --instance-id "$id" \
    --query '[StandardOutputContent, StandardErrorContent]' --output text | grep -v '^\s*$' | tail -15
  log "$1: $status"
  [[ "$status" == Success ]]
}

run_on "${PROJECT}-app" app
run_on "${PROJECT}-jenkins" ci
APP=$(aws ssm get-parameter --name "/${PROJECT}/duckdns/app" --query Parameter.Value --output text)
CI=$(aws ssm get-parameter --name "/${PROJECT}/duckdns/ci" --query Parameter.Value --output text)
log "App:     https://$APP.duckdns.org/"
log "Jenkins: https://$CI.duckdns.org/   (GitHub webhook: https://$CI.duckdns.org/github-webhook/)"
