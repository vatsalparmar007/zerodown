#!/usr/bin/env bash
# Deletes everything up.sh created, in reverse dependency order. Safe to re-run.
# The billing budget is kept (it's free and protects you) unless you pass --all.
# Usage: bash infra/teardown.sh [--all]
source "$(dirname "$0")/config.sh"

DELETE_BUDGET=false
if [[ "${1:-}" == "--all" ]]; then DELETE_BUDGET=true; fi

read -rp "Delete all ZeroDown resources in $REGION (account $ACCOUNT_ID)? Type 'yes': " answer
[[ "$answer" == "yes" ]] || die "Aborted."

VPC=$(vpc_id)

# Instances from later phases depend on the subnets and security groups. Refuse to continue
# rather than leave a half-deleted VPC.
if [[ -n "$VPC" ]]; then
  running=$(aws ec2 describe-instances \
    --filters "Name=vpc-id,Values=$VPC" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query 'Reservations[].Instances[].InstanceId' --output text | clean)
  [[ -z "$running" ]] || die "Terminate these EC2 instances first: $running"
fi

# --- S3: --force deletes all objects first (a bucket must be empty to delete) ---
if aws s3api head-bucket --bucket "$BUCKET" >/dev/null 2>&1; then
  aws s3 rb "s3://$BUCKET" --force >/dev/null
  log "Deleted bucket $BUCKET"
fi

# --- ECR: --force deletes the images too ---
if aws ecr describe-repositories --repository-names "$ECR_REPO" >/dev/null 2>&1; then
  aws ecr delete-repository --repository-name "$ECR_REPO" --force >/dev/null
  log "Deleted ECR repository $ECR_REPO"
fi

# --- Operations (Phase 6): schedules, alarms, functions, alert topic ---
for n in db-backup uptime autostop; do
  aws scheduler delete-schedule --name "${PROJECT}-$n" 2>/dev/null && log "Deleted schedule ${PROJECT}-$n" || true
  if aws lambda get-function --function-name "${PROJECT}-$n" >/dev/null 2>&1; then
    aws lambda delete-function --function-name "${PROJECT}-$n"
    log "Deleted Lambda function ${PROJECT}-$n"
  fi
  aws logs delete-log-group --log-group-name "/aws/lambda/${PROJECT}-$n" 2>/dev/null || true
done
alarms=$(aws cloudwatch describe-alarms --alarm-name-prefix "${PROJECT}-" --query 'MetricAlarms[].AlarmName' --output text | clean)
if [[ -n "$alarms" ]]; then
  # shellcheck disable=SC2086  # one argument per alarm name
  aws cloudwatch delete-alarms --alarm-names $alarms
  log "Deleted alarms: $alarms"
fi
TOPIC_ARN="arn:aws:sns:${REGION}:${ACCOUNT_ID}:${PROJECT}-alerts"
aws sns delete-topic --topic-arn "$TOPIC_ARN" 2>/dev/null && log "Deleted SNS topic ${PROJECT}-alerts" || true

# --- Lambda live link (Phase 5) ---
if aws lambda get-function --function-name "${PROJECT}-web" >/dev/null 2>&1; then
  aws lambda delete-function --function-name "${PROJECT}-web"
  log "Deleted Lambda function ${PROJECT}-web"
fi
aws logs delete-log-group --log-group-name "/aws/lambda/${PROJECT}-web" 2>/dev/null || true
if aws ecr describe-repositories --repository-names "${PROJECT}-lambda-test" >/dev/null 2>&1; then
  aws ecr delete-repository --repository-name "${PROJECT}-lambda-test" --force >/dev/null
  log "Deleted ECR repository ${PROJECT}-lambda-test"
fi

# --- SSM: deploy document and app secrets (Phase 5) ---
if aws ssm describe-document --name "${PROJECT}-deploy" >/dev/null 2>&1; then
  aws ssm delete-document --name "${PROJECT}-deploy"
  log "Deleted SSM document ${PROJECT}-deploy"
fi
for p in $(aws ssm get-parameters-by-path --path "/${PROJECT}/" --recursive \
             --query 'Parameters[].Name' --output text | clean); do
  aws ssm delete-parameter --name "$p"
  log "Deleted parameter $p"
done

# --- IAM: a role can't be deleted while it's in a profile or still has policies ---
delete_role() { # $1 = role name (instance profile has the same name)
  local in_profile policy
  if aws iam get-instance-profile --instance-profile-name "$1" >/dev/null 2>&1; then
    in_profile=$(aws iam get-instance-profile --instance-profile-name "$1" \
      --query "InstanceProfile.Roles[?RoleName=='$1'].RoleName" --output text | clean)
    if [[ -n "$in_profile" ]]; then
      aws iam remove-role-from-instance-profile --instance-profile-name "$1" --role-name "$1"
    fi
    aws iam delete-instance-profile --instance-profile-name "$1"
    log "Deleted instance profile $1"
  fi
  if aws iam get-role --role-name "$1" >/dev/null 2>&1; then
    for policy in $(aws iam list-role-policies --role-name "$1" --query 'PolicyNames' --output text); do
      aws iam delete-role-policy --role-name "$1" --policy-name "$policy"
    done
    for arn in $(aws iam list-attached-role-policies --role-name "$1" --query 'AttachedPolicies[].PolicyArn' --output text); do
      aws iam detach-role-policy --role-name "$1" --policy-arn "$arn"
    done
    aws iam delete-role --role-name "$1"
    log "Deleted role $1"
  fi
}
delete_role "${PROJECT}-ci-role"
delete_role "${PROJECT}-app-role"
delete_role "${PROJECT}-lambda-role"
for r in backup uptime autostop scheduler; do delete_role "${PROJECT}-$r-role"; done

# --- Security groups: app refers to agent, agent refers to jenkins, so delete in that order ---
for name in app agent jenkins; do
  sg=$(sg_id "$name")
  if [[ -n "$sg" ]]; then
    aws ec2 delete-security-group --group-id "$sg"
    log "Deleted $name security group $sg"
  fi
done

# --- Network ---
# The S3 endpoint adds routes to both route tables, so remove it first and wait until it's gone.
S3_EP=$(s3_endpoint_id)
if [[ -n "$S3_EP" ]]; then
  aws ec2 delete-vpc-endpoints --vpc-endpoint-ids "$S3_EP" >/dev/null
  for _ in {1..20}; do
    state=$(aws ec2 describe-vpc-endpoints --vpc-endpoint-ids "$S3_EP" \
      --query 'VpcEndpoints[0].State' --output text 2>/dev/null | clean || true)
    case "${state,,}" in available|pending|deleting) sleep 3 ;; *) break ;; esac
  done
  log "Deleted S3 gateway endpoint $S3_EP"
fi
for name in public private; do
  subnet=$(subnet_id "$name")
  if [[ -n "$subnet" ]]; then
    aws ec2 delete-subnet --subnet-id "$subnet"
    log "Deleted $name subnet $subnet"
  fi
done
for name in public private; do
  rtb=$(rtb_id "$name")
  if [[ -n "$rtb" ]]; then
    aws ec2 delete-route-table --route-table-id "$rtb"
    log "Deleted $name route table $rtb"
  fi
done
IGW=$(igw_id)
if [[ -n "$IGW" ]]; then
  if [[ -n "$VPC" ]]; then
    aws ec2 detach-internet-gateway --internet-gateway-id "$IGW" --vpc-id "$VPC" 2>/dev/null || true
  fi
  aws ec2 delete-internet-gateway --internet-gateway-id "$IGW"
  log "Deleted internet gateway $IGW"
fi
if [[ -n "$VPC" ]]; then
  aws ec2 delete-vpc --vpc-id "$VPC"
  log "Deleted VPC $VPC"
fi

# --- Budget ---
for b in "$BUDGET_NAME" "$DAILY_BUDGET_NAME"; do
  if $DELETE_BUDGET && aws budgets describe-budget --account-id "$ACCOUNT_ID" --budget-name "$b" >/dev/null 2>&1; then
    aws budgets delete-budget --account-id "$ACCOUNT_ID" --budget-name "$b"
    log "Deleted budget $b"
  fi
done

log "Teardown complete."
