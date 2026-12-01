#!/usr/bin/env bash
# Security groups (instance firewalls) for the Jenkins controller, build agent and app server.
# Needs MY_IP = the public IPv4 address(es) you work from, comma-separated, up to 5
# (for example home Wi-Fi, office and phone hotspot): MY_IP=49.36.12.34,103.251.1.2
# Re-running replaces the "admin-ip" rules with exactly this list.
# To add one new IP and keep the others: MY_IP=<new IP> bash infra/update-my-ip.sh --add
# Also opens the Jenkins web port (8080, or 443 once HTTPS is set up) to GitHub's webhook IP ranges
# so a push can trigger a build.
# Set GITHUB_HOOKS=0 to skip that (then use "Poll SCM" in Jenkins instead).
source "$(dirname "$0")/config.sh"

[[ -n "${MY_IP:-}" ]] || die "Set MY_IP to your public IP(s) (open https://checkip.amazonaws.com on the laptop)."
ADMINS=()
IFS=',' read -ra _ips <<<"${MY_IP// /}"
for ip in "${_ips[@]}"; do
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "MY_IP entries must look like 49.36.12.34 (got '$ip')"
  ADMINS+=("${ip}/32")
done
(( ${#ADMINS[@]} >= 1 && ${#ADMINS[@]} <= 5 )) || die "MY_IP must list 1 to 5 addresses"
VPC=$(vpc_id)
[[ -n "$VPC" ]] || die "VPC not found. Run 01-network.sh first."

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

# Remove "admin-ip" rules whose address is no longer in MY_IP.
drop_stale_admin_rules() { # $1 = sg
  local rule cidr
  while read -r rule cidr; do
    [[ -n "$rule" ]] || continue
    if ! printf '%s\n' "${ADMINS[@]}" | grep -qxF "$cidr"; then
      aws ec2 revoke-security-group-ingress --group-id "$1" --security-group-rule-ids "$rule" >/dev/null
      log "  $1: removed old admin-ip rule $cidr"
    fi
  done <<<"$(aws ec2 describe-security-group-rules --filters "Name=group-id,Values=$1" \
    --query "SecurityGroupRules[?IsEgress==\`false\` && Description=='admin-ip'].[SecurityGroupRuleId,CidrIpv4]" \
    --output text | clean)"
}

JENKINS_SG=$(ensure_sg jenkins "Jenkins controller: UI and SSH from admin IP")
AGENT_SG=$(ensure_sg agent "Jenkins build agent: SSH from controller only")
# (The app group's description still mentions SSH: AWS cannot edit a description, and SSH is gone.)
APP_SG=$(ensure_sg app "App server: web from anywhere, SSH from admin and agent")

for sg in "$JENKINS_SG" "$APP_SG"; do drop_stale_admin_rules "$sg"; done

# Jenkins web port: 8080 until Jenkins has a DuckDNS name; then 443 (HTTPS through Nginx), and
# Jenkins itself only listens on 127.0.0.1 (decision #73). The SSM parameter marks the switch.
if aws ssm get-parameter --name "/${PROJECT}/duckdns/ci" >/dev/null 2>&1; then
  WEB_PORT=443; OLD_PORT=8080
else
  WEB_PORT=8080; OLD_PORT=443
fi
for rule in $(aws ec2 describe-security-group-rules --filters "Name=group-id,Values=$JENKINS_SG" \
    --query "SecurityGroupRules[?IsEgress==\`false\` && FromPort==\`$OLD_PORT\`].SecurityGroupRuleId" \
    --output text | clean); do
  aws ec2 revoke-security-group-ingress --group-id "$JENKINS_SG" --security-group-rule-ids "$rule" >/dev/null
  log "  $JENKINS_SG: removed old port $OLD_PORT rule $rule"
done

# Jenkins controller: only you can reach SSH and the web UI.
for a in "${ADMINS[@]}"; do
  allow "$JENKINS_SG" 22          "$a" admin-ip
  allow "$JENKINS_SG" "$WEB_PORT" "$a" admin-ip
done

# GitHub webhooks: GitHub publishes the IP ranges its webhooks come from at api.github.com/meta.
# Only those ranges (IPv4; the VPC has no IPv6) may reach the web port, and ranges GitHub has dropped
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
  for cidr in $HOOK_CIDRS; do allow "$JENKINS_SG" "$WEB_PORT" "$cidr" github-hooks; done
fi

# Build agent: nothing from the internet. Only the controller may SSH in (to launch builds).
allow "$AGENT_SG" 22 "$JENKINS_SG" from-jenkins-controller

# App server: the public website on 80/443. Staging (8080) only for you and the build agent,
# which runs the staging tests. No SSH at all: deploys use SSM Run Command and admin shells use
# Session Manager (decisions #39, #40, #50).
allow "$APP_SG" 80   0.0.0.0/0   http
allow "$APP_SG" 443  0.0.0.0/0   https
for a in "${ADMINS[@]}"; do allow "$APP_SG" 8080 "$a" admin-ip; done
allow "$APP_SG" 8080 "$AGENT_SG" staging-tests-from-agent

# Remove the SSH rules earlier versions of this script created on the app server.
ssh_rules=$(aws ec2 describe-security-group-rules --filters "Name=group-id,Values=$APP_SG" \
  --query "SecurityGroupRules[?IsEgress==\`false\` && FromPort==\`22\`].SecurityGroupRuleId" \
  --output text | clean)
for rule in $ssh_rules; do
  aws ec2 revoke-security-group-ingress --group-id "$APP_SG" --security-group-rule-ids "$rule" >/dev/null
  log "  $APP_SG: removed SSH rule $rule"
done

log "Security groups ready: jenkins=$JENKINS_SG agent=$AGENT_SG app=$APP_SG"
