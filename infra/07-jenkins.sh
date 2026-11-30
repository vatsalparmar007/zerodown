#!/usr/bin/env bash
# Phase 3: Jenkins controller + SSH build agent on EC2.
#   zerodown-jenkins  (t3a.small, 15 GB)  Jenkins web UI, schedules pipelines, runs no builds itself
#   zerodown-agent    (t3a.medium, 20 GB) runs the builds: Java (for the Jenkins agent), Docker, git
# Both use zerodown-ci-role (push to ECR, Jenkins backups in S3, Session Manager), so no keys on disk.
#
# The controller creates an SSH key pair for logging in to the agent. Its PUBLIC key goes to S3,
# where the agent picks it up at boot. The PRIVATE key never leaves the controller.
#
# Safe to re-run: existing instances are found by their Name tag and left alone.
# Usage (CloudShell): bash infra/07-jenkins.sh
# Delete both instances: bash infra/jenkins-down.sh
source "$(dirname "$0")/config.sh"

CONTROLLER_TYPE="${CONTROLLER_TYPE:-t3a.small}"
AGENT_TYPE="${AGENT_TYPE:-t3a.medium}"
CONTROLLER_DISK_GB="${CONTROLLER_DISK_GB:-15}"
AGENT_DISK_GB="${AGENT_DISK_GB:-20}"
PUBKEY_S3="s3://${BUCKET}/jenkins-backups/agent-ssh-key.pub"

SUBNET=$(subnet_id public)
JENKINS_SG=$(sg_id jenkins)
AGENT_SG=$(sg_id agent)
[[ -n "$SUBNET" && -n "$JENKINS_SG" && -n "$AGENT_SG" ]] || die "Network or security groups missing. Run infra/up.sh first."

# Latest Amazon Linux 2023 image, from AWS's public parameter (no hard-coded AMI IDs).
AMI=$(aws ssm get-parameter --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
  --query Parameter.Value --output text)
log "Amazon Linux 2023 AMI: $AMI"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# ---------- controller boot script ----------
cat > "$TMP/controller.sh" <<USERDATA
#!/bin/bash
set -euxo pipefail
dnf install -y java-21-amazon-corretto-headless fontconfig git
# 1 GB swap: the controller has 2 GB RAM; swap avoids out-of-memory kills during plugin installs.
if [ ! -f /swapfile ]; then
  fallocate -l 1G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi
# Official Jenkins LTS package repository (its signing key is listed in the repo file).
curl -fsSL -o /etc/yum.repos.d/jenkins.repo https://pkg.jenkins.io/rpm-stable/jenkins.repo
dnf install -y jenkins
systemctl daemon-reload
systemctl enable --now jenkins
# SSH key the controller uses to log in to the build agent.
install -d -m 700 -o jenkins -g jenkins /var/lib/jenkins/.ssh
if [ ! -f /var/lib/jenkins/.ssh/agent_ed25519 ]; then
  sudo -u jenkins ssh-keygen -q -t ed25519 -N '' -C jenkins-controller -f /var/lib/jenkins/.ssh/agent_ed25519
fi
aws s3 cp /var/lib/jenkins/.ssh/agent_ed25519.pub ${PUBKEY_S3} --region ${REGION}
echo "ZERODOWN controller ready"
USERDATA

# ---------- agent boot script ----------
cat > "$TMP/agent.sh" <<USERDATA
#!/bin/bash
set -euxo pipefail
dnf install -y java-21-amazon-corretto-headless git docker
systemctl enable --now docker
# The controller logs in as this user. Being in the docker group lets builds run docker commands.
id jenkins >/dev/null 2>&1 || useradd -m -s /bin/bash jenkins
usermod -aG docker jenkins
install -d -m 700 -o jenkins -g jenkins /home/jenkins/.ssh
install -d -m 755 -o jenkins -g jenkins /home/jenkins/agent
# Wait (up to 15 min) for the controller to publish its public key, then trust it.
for i in \$(seq 1 90); do
  aws s3 cp ${PUBKEY_S3} /tmp/controller.pub --region ${REGION} && break
  sleep 10
done
install -m 600 -o jenkins -g jenkins /tmp/controller.pub /home/jenkins/.ssh/authorized_keys
echo "ZERODOWN agent ready"
USERDATA

launch() { # $1 name, $2 type, $3 disk GB, $4 security group, $5 boot script. Prints the instance ID.
  local id
  id=$(instance_id "$1")
  if [[ -n "$id" ]]; then
    log "$1 exists: $id (not changed)"
    echo "$id"
    return
  fi
  id=$(aws ec2 run-instances --image-id "$AMI" --instance-type "$2" \
    --subnet-id "$SUBNET" --security-group-ids "$4" \
    --iam-instance-profile "Name=${PROJECT}-ci-role" \
    --metadata-options "HttpTokens=required,HttpEndpoint=enabled" \
    --block-device-mappings "DeviceName=/dev/xvda,Ebs={VolumeSize=$3,VolumeType=gp3,Encrypted=true,DeleteOnTermination=true}" \
    --user-data "file://$5" \
    --tag-specifications \
      "ResourceType=instance,Tags=[{Key=Name,Value=$1},{Key=Project,Value=$PROJECT}]" \
      "ResourceType=volume,Tags=[{Key=Name,Value=$1},{Key=Project,Value=$PROJECT}]" \
    --query 'Instances[0].InstanceId' --output text)
  log "Launched $1: $id ($2, $3 GB encrypted disk)"
  echo "$id"
}

# A new controller makes a new key, so remove any old public key first; otherwise a new agent
# could pick up the old one before the new controller uploads its own.
if [[ -z "$(instance_id "${PROJECT}-jenkins")" ]]; then
  aws s3 rm "$PUBKEY_S3" >/dev/null 2>&1 || true
fi

CTRL=$(launch "${PROJECT}-jenkins" "$CONTROLLER_TYPE" "$CONTROLLER_DISK_GB" "$JENKINS_SG" "$TMP/controller.sh")
AGENT=$(launch "${PROJECT}-agent" "$AGENT_TYPE" "$AGENT_DISK_GB" "$AGENT_SG" "$TMP/agent.sh")

log "Waiting for both instances to be running..."
aws ec2 wait instance-running --instance-ids "$CTRL" "$AGENT"

CTRL_IP=$(aws ec2 describe-instances --instance-ids "$CTRL" --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
AGENT_PRIV=$(aws ec2 describe-instances --instance-ids "$AGENT" --query 'Reservations[0].Instances[0].PrivateIpAddress' --output text)

log "Jenkins installs in about 3-5 minutes after boot."
log "  Jenkins URL:        http://${CTRL_IP}:8080"
log "  Agent private IP:   ${AGENT_PRIV}   (use this as the SSH host for the agent node)"
log "Stop both when you finish working: bash infra/stop-all.sh"
