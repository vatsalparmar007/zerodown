#!/usr/bin/env bash
# Shared settings and helpers. Every infra script sources this file first.
set -euo pipefail

PROJECT="zerodown"
REGION="${ZD_REGION:-ap-south-1}"
AZ="${REGION}a"

VPC_CIDR="10.0.0.0/16"
PUBLIC_SUBNET_CIDR="10.0.1.0/24"
PRIVATE_SUBNET_CIDR="10.0.2.0/24"

ECR_REPO="finimperium"
BUDGET_NAME="${PROJECT}-monthly"
BUDGET_USD="${BUDGET_USD:-5}"
DAILY_BUDGET_NAME="${PROJECT}-daily"
DAILY_BUDGET_USD="${DAILY_BUDGET_USD:-0.60}"

# CloudShell sets AWS_REGION to whatever region the console is showing. Force ours.
export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"
# Stop the CLI from opening output in a pager, which would pause the script.
export AWS_PAGER=""

# Running from Git Bash on Windows (decisions.md #17):
# - Windows aws.exe ends lines with \r\n. The stray \r would end up inside IDs
#   ("vpc-123\r") and break every comparison, so strip it. pipefail keeps aws's exit code.
# - Stop Git Bash from rewriting arguments that look like Unix paths.
export MSYS_NO_PATHCONV=1
aws() { command aws "$@" | tr -d '\r'; }

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
# Bucket names are global across all AWS accounts, so include the account ID.
BUCKET="${PROJECT}-backups-${ACCOUNT_ID}-${REGION}"

# Logs go to stderr so functions can still "return" values on stdout.
log() { echo "[$(date +%H:%M:%S)] $*" >&2; }
die() { echo "ERROR: $*" >&2; exit 1; }

# The CLI prints "None" when a --query matches nothing. Turn that into "".
clean() {
  local v
  v="$(cat)"
  if [[ "$v" == "None" ]]; then v=""; fi
  echo "$v"
}

# Value for --tag-specifications. The Name tag is how scripts find resources again.
tags() { echo "ResourceType=$1,Tags=[{Key=Name,Value=$2},{Key=Project,Value=$PROJECT}]"; }

vpc_id() {
  aws ec2 describe-vpcs --filters "Name=tag:Name,Values=${PROJECT}-vpc" \
    --query 'Vpcs[0].VpcId' --output text | clean
}

subnet_id() { # $1 = public | private
  aws ec2 describe-subnets --filters "Name=tag:Name,Values=${PROJECT}-$1-subnet" \
    --query 'Subnets[0].SubnetId' --output text | clean
}

rtb_id() { # $1 = public | private
  aws ec2 describe-route-tables --filters "Name=tag:Name,Values=${PROJECT}-$1-rt" \
    --query 'RouteTables[0].RouteTableId' --output text | clean
}

igw_id() {
  aws ec2 describe-internet-gateways --filters "Name=tag:Name,Values=${PROJECT}-igw" \
    --query 'InternetGateways[0].InternetGatewayId' --output text | clean
}

s3_endpoint_id() { # deleted/deleting endpoints are ignored
  aws ec2 describe-vpc-endpoints \
    --filters "Name=tag:Name,Values=${PROJECT}-s3-endpoint" "Name=vpc-endpoint-state,Values=pending,available" \
    --query 'VpcEndpoints[0].VpcEndpointId' --output text | clean
}

instance_id() { # $1 = Name tag. Ignores terminated instances.
  aws ec2 describe-instances \
    --filters "Name=tag:Name,Values=$1" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query 'Reservations[0].Instances[0].InstanceId' --output text | clean
}

sg_id() { # $1 = jenkins | agent | app
  aws ec2 describe-security-groups --filters "Name=tag:Name,Values=${PROJECT}-$1-sg" \
    --query 'SecurityGroups[0].GroupId' --output text | clean
}
