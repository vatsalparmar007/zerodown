#!/usr/bin/env bash
# Phase 5: the app server, where FinImperium runs (production on port 80, staging on 8080).
#   zerodown-app (t3a.small, 8 GB) Docker + Nginx on the host; blue-green deploys by deploy/deploy.sh
# Uses zerodown-app-role: pull from ECR, read its secrets from SSM Parameter Store, read the deploy
# files from S3, Session Manager. No SSH key and no SSH port (decision #39).
#
# This script also uploads deploy/ to S3 and creates or updates the "zerodown-deploy" SSM document,
# so re-run it after changing anything in deploy/. Existing instances are left alone.
# Usage (CloudShell): bash infra/08-app.sh
# Delete the server: bash infra/app-down.sh
source "$(dirname "$0")/config.sh"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

APP_TYPE="${APP_TYPE:-t3a.small}"
APP_DISK_GB="${APP_DISK_GB:-8}"
APP_NAME="${PROJECT}-app"
DOC_NAME="${PROJECT}-deploy"
REGISTRY="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com"

SUBNET=$(subnet_id public)
APP_SG=$(sg_id app)
[[ -n "$SUBNET" && -n "$APP_SG" ]] || die "Network or security groups missing. Run infra/up.sh first."

# --- 1. deploy files to S3 (only admins can write here; the CI role cannot) ---
aws s3 cp "$ROOT/deploy/deploy.sh" "s3://$BUCKET/deploy/deploy.sh" --quiet
aws s3 sync "$ROOT/deploy/nginx/" "s3://$BUCKET/deploy/nginx/" --delete --quiet
log "Uploaded deploy files to s3://$BUCKET/deploy/"

# --- 2. SSM document: the only command the CI role may run on the server (decision #40) ---
if aws ssm describe-document --name "$DOC_NAME" >/dev/null 2>&1; then
  out=$(aws ssm update-document --name "$DOC_NAME" --document-version '$LATEST' \
    --content "file://$ROOT/deploy/ssm-deploy-document.json" --document-format JSON \
    --query 'DocumentDescription.DocumentVersion' --output text 2>&1) || {
      grep -q DuplicateDocumentContent <<<"$out" || die "$out"
      out=""
    }
  if [[ -n "$out" ]]; then
    aws ssm update-document-default-version --name "$DOC_NAME" --document-version "$out" >/dev/null
    log "Updated SSM document $DOC_NAME (version $out)"
  else
    log "SSM document $DOC_NAME unchanged"
  fi
else
  aws ssm create-document --name "$DOC_NAME" --document-type Command --document-format JSON \
    --content "file://$ROOT/deploy/ssm-deploy-document.json" \
    --tags "Key=Project,Value=$PROJECT" >/dev/null
  log "Created SSM document $DOC_NAME"
fi

# --- 3. the server ---
ID=$(instance_id "$APP_NAME")
if [[ -n "$ID" ]]; then
  log "$APP_NAME exists: $ID (not changed)"
  exit 0
fi

AMI=$(aws ssm get-parameter --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
  --query Parameter.Value --output text)
log "Amazon Linux 2023 AMI: $AMI"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/app.sh" <<USERDATA
#!/bin/bash
set -euxo pipefail
dnf install -y docker nginx jq
# 1 GB swap: headroom while two app versions run side by side during a deploy (decision #54).
if [ ! -f /swapfile ]; then
  fallocate -l 1G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi
systemctl enable --now docker
install -d -m 700 /opt/zerodown /opt/zerodown/bin /opt/zerodown/prod /opt/zerodown/staging
install -d -m 755 /etc/nginx/zerodown
cat > /opt/zerodown/config <<CONFIG
REGION=${REGION}
REGISTRY=${REGISTRY}
REPO=${ECR_REPO}
BUCKET=${BUCKET}
CONFIG
aws s3 cp s3://${BUCKET}/deploy/ /opt/zerodown/bin/ --recursive --region ${REGION}
chmod 700 /opt/zerodown/bin/deploy.sh
install -m 644 /opt/zerodown/bin/nginx/nginx.conf /etc/nginx/nginx.conf
install -m 644 /opt/zerodown/bin/nginx/zerodown.conf /etc/nginx/conf.d/zerodown.conf
install -d -m 755 /etc/nginx/snippets
install -m 644 /opt/zerodown/bin/nginx/*.snippet /etc/nginx/snippets/
# Until the first deploy, Nginx points at the blue port (it answers 502 until an app runs there).
[ -f /etc/nginx/zerodown/prod.upstream ] || echo 'server 127.0.0.1:3001;  # no deploy yet' > /etc/nginx/zerodown/prod.upstream
[ -f /etc/nginx/zerodown/staging.upstream ] || echo 'server 127.0.0.1:3011;  # no deploy yet' > /etc/nginx/zerodown/staging.upstream
nginx -t
systemctl enable --now nginx
echo "ZERODOWN app server ready"
USERDATA

ID=$(aws ec2 run-instances --image-id "$AMI" --instance-type "$APP_TYPE" \
  --subnet-id "$SUBNET" --security-group-ids "$APP_SG" \
  --iam-instance-profile "Name=${PROJECT}-app-role" \
  --metadata-options "HttpTokens=required,HttpEndpoint=enabled,HttpPutResponseHopLimit=1" \
  --credit-specification "CpuCredits=standard" \
  --block-device-mappings "DeviceName=/dev/xvda,Ebs={VolumeSize=$APP_DISK_GB,VolumeType=gp3,Encrypted=true,DeleteOnTermination=true}" \
  --user-data "file://$TMP/app.sh" \
  --tag-specifications \
    "ResourceType=instance,Tags=[{Key=Name,Value=$APP_NAME},{Key=Project,Value=$PROJECT}]" \
    "ResourceType=volume,Tags=[{Key=Name,Value=$APP_NAME},{Key=Project,Value=$PROJECT}]" \
  --query 'Instances[0].InstanceId' --output text)
log "Launched $APP_NAME: $ID ($APP_TYPE, $APP_DISK_GB GB encrypted disk)"
aws ec2 wait instance-running --instance-ids "$ID"
IP=$(aws ec2 describe-instances --instance-ids "$ID" --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
log "Setup takes about 2 minutes after boot. Then:"
log "  bash infra/deploy-remote.sh staging <image-tag>"
log "  Production: http://$IP   Staging (admin IPs only): http://$IP:8080"
log "Stop everything when you finish working: bash infra/stop-all.sh"
