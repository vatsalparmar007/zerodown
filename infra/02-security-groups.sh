#!/usr/bin/env bash
# Security groups (instance firewalls) for the Jenkins controller, build agent and app server.
# Needs MY_IP = your laptop's public IPv4. Re-run with a new MY_IP when your home IP changes:
# old "admin-ip" rules are removed and replaced (shortcut: infra/update-my-ip.sh).
# Also opens Jenkins port 8080 to GitHub's webhook IP ranges so a push can trigger a build.
# Set GITHUB_HOOKS=0 to skip that (then use "Poll SCM" in Jenkins instead).
source "$(dirname "$0")/config.sh"

[[ -n "${MY_IP:-}" ]] || die "Set MY_IP to your laptop's public IP (open https://checkip.amazonaws.com on the laptop)."
[[ "$MY_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "MY_IP must look like 49.36.12.34"
VPC=$(vpc_id)
[[ -n "$VPC" ]] || die "VPC not found. Run 01-network.sh first."
ADMIN="${MY_IP}/32"

ensure_sg() { # $1 = jenkins | agent | app, $2 = description. Prints the group ID.
  local id
  id=$(sg_id "$1")
  if [[ -z "$id" ]]; then
    id=$(aws ec2 create-security-group --vpc-id "$VPC" \
      --group-name "${PROJECT}-$1-sg" --description "$2" \
      --tag-specifications "$(tags security-group "${PROJECT}-$1-sg")" \
      --query 'GroupId' --output text)
    log "Created $1 security group $id"
  else
    log "$1 security group exists: $id"
  fi
  echo "$id"
}

# allow <sg> <port> <source: CIDR or sg-id> <description without spaces>
allow() {
  local perm out
  if [[ "$3" == sg-* ]]; then
    perm="IpProtocol=tcp,FromPort=$2,ToPort=$2,UserIdGroupPairs=[{GroupId=$3,Description=$4}]"
  else
    perm="IpProtocol=tcp,FromPort=$2,ToPort=$2,IpRanges=[{CidrIp=$3,Description=$4}]"
  fi
  if ! out=$(aws ec2 authorize-security-group-ingress --group-id "$1" --ip-permissions "$perm" 2>&1); then
    # Rule already there = fine (that's what makes re-runs safe). Any other error is real.
    grep -q 'InvalidPermission.Duplicate' <<<"$out" || die "$out"
  else
    log "  $1: allow tcp/$2 from $3 ($4)"
  fi
}

# Remove "admin-ip" rules that point at an old IP.
drop_stale_admin_rules() { # $1 = sg
  local stale
  stale=$(aws ec2 describe-security-group-rules --filters "Name=group-id,Values=$1" \
    --query "SecurityGroupRules[?IsEgress==\`false\` && Description=='admin-ip' && CidrIpv4!='$ADMIN'].SecurityGroupRuleId" \
    --output text | clean)
  if [[ -n "$stale" ]]; then
    # shellcheck disable=SC2086  # word-splitting wanted: one arg per rule ID
    aws ec2 revoke-security-group-ingress --group-id "$1" --security-group-rule-ids $stale >/dev/null
    log "  $1: removed old admin-ip rules"
  fi
}

JENKINS_SG=$(ensure_sg jenkins "Jenkins controller: UI and SSH from admin IP")
AGENT_SG=$(ensure_sg agent "Jenkins build agent: SSH from controller only")
APP_SG=$(ensure_sg app "App server: web from anywhere, SSH from admin and agent")

for sg in "$JENKINS_SG" "$APP_SG"; do drop_stale_admin_rules "$sg"; done

# Jenkins controller: only you can reach SSH and the web UI.
allow "$JENKINS_SG" 22   "$ADMIN" admin-ip
allow "$JENKINS_SG" 8080 "$ADMIN" admin-ip

# GitHub webhooks: GitHub publishes the IP ranges its webhooks come from at api.github.com/meta.
# Only those ranges (IPv4; the VPC has no IPv6) may reach 8080, and ranges GitHub has dropped
# since the last run are removed. Re-run this script now and then to stay in sync.
if [[ "${GITHUB_HOOKS:-1}" == "1" ]]; then
  HOOK_CIDRS=$(curl -fsS https://api.github.com/meta | jq -r '.hooks[] | select(contains(":") | not)' | tr -d '\r') \
    || die "Could not download GitHub's IP ranges from api.github.com/meta"
  [[ -n "$HOOK_CIDRS" ]] || die "GitHub returned no webhook IP ranges"
  existing=$(aws ec2 describe-security-group-rules --filters "Name=group-id,Values=$JENKINS_SG" \
    --query "SecurityGroupRules[?IsEgress==\`false\` && Description=='github-hooks'].[SecurityGroupRuleId,CidrIpv4]" \
    --output text | clean)
  while read -r rule cidr; do
    if [[ -n "$rule" ]] && ! grep -qxF "$cidr" <<<"$HOOK_CIDRS"; then
      aws ec2 revoke-security-group-ingress --group-id "$JENKINS_SG" --security-group-rule-ids "$rule" >/dev/null
      log "  $JENKINS_SG: removed old github-hooks rule $cidr"
    fi
  done <<<"$existing"
  for cidr in $HOOK_CIDRS; do allow "$JENKINS_SG" 8080 "$cidr" github-hooks; done
fi

# Build agent: nothing from the internet. Only the controller may SSH in (to launch builds).
allow "$AGENT_SG" 22 "$JENKINS_SG" from-jenkins-controller

# App server: public website, SSH for you, and SSH from the agent for deployments.
allow "$APP_SG" 80  0.0.0.0/0     http
allow "$APP_SG" 443 0.0.0.0/0     https
allow "$APP_SG" 22  "$ADMIN"      admin-ip
allow "$APP_SG" 22  "$AGENT_SG"   deploy-from-agent

log "Security groups ready: jenkins=$JENKINS_SG agent=$AGENT_SG app=$APP_SG"
