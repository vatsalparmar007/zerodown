#!/usr/bin/env bash
# IAM roles that EC2 instances "wear", so they get AWS permissions without access keys.
#   zerodown-ci-role  -> Jenkins controller + agent: push images to ECR, back up Jenkins to S3,
#                        start deploys on the app server (only through the zerodown-deploy document),
#                        release a new image to the Lambda live link (code and alias only, no secrets)
#   zerodown-app-role -> app server: pull images from ECR, read its secrets and deploy files,
#                        write DB backups to S3
source "$(dirname "$0")/config.sh"

REPO_ARN="arn:aws:ecr:${REGION}:${ACCOUNT_ID}:repository/${ECR_REPO}"
BUCKET_ARN="arn:aws:s3:::${BUCKET}"
DOC_ARN="arn:aws:ssm:${REGION}:${ACCOUNT_ID}:document/${PROJECT}-deploy"
PARAM_ARN="arn:aws:ssm:${REGION}:${ACCOUNT_ID}:parameter/${PROJECT}"
LAMBDA_ARN="arn:aws:lambda:${REGION}:${ACCOUNT_ID}:function:${PROJECT}-web"
TOPIC_ARN="arn:aws:sns:${REGION}:${ACCOUNT_ID}:${PROJECT}-alerts"

# Trust policy: WHO may assume the role. Here: the EC2 service, on behalf of an instance.
TRUST='{
  "Version": "2012-10-17",
  "Statement": [{"Effect": "Allow", "Principal": {"Service": "ec2.amazonaws.com"}, "Action": "sts:AssumeRole"}]
}'

ensure_role() { # $1 = role name. Role and instance profile share the name.
  local in_profile
  if ! aws iam get-role --role-name "$1" >/dev/null 2>&1; then
    aws iam create-role --role-name "$1" --assume-role-policy-document "$TRUST" \
      --tags "Key=Project,Value=$PROJECT" >/dev/null
    log "Created role $1"
  else
    log "Role exists: $1"
  fi
  # An instance profile is the wrapper EC2 needs to attach a role to an instance.
  if ! aws iam get-instance-profile --instance-profile-name "$1" >/dev/null 2>&1; then
    aws iam create-instance-profile --instance-profile-name "$1" \
      --tags "Key=Project,Value=$PROJECT" >/dev/null
    log "Created instance profile $1"
  fi
  in_profile=$(aws iam get-instance-profile --instance-profile-name "$1" \
    --query "InstanceProfile.Roles[?RoleName=='$1'].RoleName" --output text | clean)
  if [[ -z "$in_profile" ]]; then
    aws iam add-role-to-instance-profile --instance-profile-name "$1" --role-name "$1"
    log "Added role $1 to its instance profile"
  fi
}

# --- CI role: what the Jenkins machines may do ---
ensure_role "${PROJECT}-ci-role"
aws iam put-role-policy --role-name "${PROJECT}-ci-role" --policy-name ci-permissions \
  --policy-document "{
  \"Version\": \"2012-10-17\",
  \"Statement\": [
    {\"Sid\": \"EcrLogin\", \"Effect\": \"Allow\", \"Action\": \"ecr:GetAuthorizationToken\", \"Resource\": \"*\"},
    {\"Sid\": \"EcrPush\", \"Effect\": \"Allow\", \"Resource\": \"$REPO_ARN\", \"Action\": [
      \"ecr:BatchCheckLayerAvailability\", \"ecr:InitiateLayerUpload\", \"ecr:UploadLayerPart\",
      \"ecr:CompleteLayerUpload\", \"ecr:PutImage\", \"ecr:BatchGetImage\",
      \"ecr:GetDownloadUrlForLayer\", \"ecr:DescribeImages\"]},
    {\"Sid\": \"JenkinsBackupWrite\", \"Effect\": \"Allow\", \"Action\": [\"s3:PutObject\", \"s3:GetObject\"],
      \"Resource\": \"$BUCKET_ARN/jenkins-backups/*\"},
    {\"Sid\": \"JenkinsBackupList\", \"Effect\": \"Allow\", \"Action\": \"s3:ListBucket\", \"Resource\": \"$BUCKET_ARN\",
      \"Condition\": {\"StringLike\": {\"s3:prefix\": [\"jenkins-backups/*\"]}}},
    {\"Sid\": \"DeployDocumentOnly\", \"Effect\": \"Allow\", \"Action\": \"ssm:SendCommand\", \"Resource\": \"$DOC_ARN\"},
    {\"Sid\": \"DeployToAppServerOnly\", \"Effect\": \"Allow\", \"Action\": \"ssm:SendCommand\",
      \"Resource\": \"arn:aws:ec2:${REGION}:${ACCOUNT_ID}:instance/*\",
      \"Condition\": {\"StringEquals\": {\"ssm:resourceTag/Name\": \"${PROJECT}-app\"}}},
    {\"Sid\": \"DeployStatus\", \"Effect\": \"Allow\", \"Resource\": \"*\", \"Action\": [
      \"ssm:GetCommandInvocation\", \"ssm:ListCommandInvocations\", \"ec2:DescribeInstances\"]},
    {\"Sid\": \"LiveLinkRelease\", \"Effect\": \"Allow\", \"Resource\": [\"$LAMBDA_ARN\", \"$LAMBDA_ARN:*\"],
      \"Action\": [\"lambda:UpdateFunctionCode\", \"lambda:PublishVersion\", \"lambda:GetFunction\",
        \"lambda:GetFunctionConfiguration\", \"lambda:GetAlias\", \"lambda:UpdateAlias\",
        \"lambda:GetFunctionUrlConfig\"]},
    {\"Sid\": \"DuckDnsForJenkinsName\", \"Effect\": \"Allow\", \"Action\": \"ssm:GetParameter\",
      \"Resource\": [\"$PARAM_ARN/duckdns/ci\", \"$PARAM_ARN/duckdns/token\"]},
    {\"Sid\": \"DiskAlerts\", \"Effect\": \"Allow\", \"Action\": \"sns:Publish\", \"Resource\": \"$TOPIC_ARN\"}
  ]
}"
log "Policy set on ${PROJECT}-ci-role"

# --- App role: what the app server may do ---
ensure_role "${PROJECT}-app-role"
aws iam put-role-policy --role-name "${PROJECT}-app-role" --policy-name app-permissions \
  --policy-document "{
  \"Version\": \"2012-10-17\",
  \"Statement\": [
    {\"Sid\": \"EcrLogin\", \"Effect\": \"Allow\", \"Action\": \"ecr:GetAuthorizationToken\", \"Resource\": \"*\"},
    {\"Sid\": \"EcrPull\", \"Effect\": \"Allow\", \"Resource\": \"$REPO_ARN\", \"Action\": [
      \"ecr:BatchCheckLayerAvailability\", \"ecr:BatchGetImage\", \"ecr:GetDownloadUrlForLayer\"]},
    {\"Sid\": \"DbBackupWrite\", \"Effect\": \"Allow\", \"Action\": [\"s3:PutObject\", \"s3:GetObject\"],
      \"Resource\": \"$BUCKET_ARN/db-backups/*\"},
    {\"Sid\": \"DbBackupList\", \"Effect\": \"Allow\", \"Action\": \"s3:ListBucket\", \"Resource\": \"$BUCKET_ARN\",
      \"Condition\": {\"StringLike\": {\"s3:prefix\": [\"db-backups/*\", \"deploy/*\"]}}},
    {\"Sid\": \"DeployFilesRead\", \"Effect\": \"Allow\", \"Action\": \"s3:GetObject\",
      \"Resource\": \"$BUCKET_ARN/deploy/*\"},
    {\"Sid\": \"AppSecretsRead\", \"Effect\": \"Allow\",
      \"Action\": [\"ssm:GetParametersByPath\", \"ssm:GetParameters\", \"ssm:GetParameter\"],
      \"Resource\": [\"$PARAM_ARN/prod\", \"$PARAM_ARN/staging\", \"$PARAM_ARN/prod/*\", \"$PARAM_ARN/staging/*\",
        \"$PARAM_ARN/duckdns/app\", \"$PARAM_ARN/duckdns/token\"]},
    {\"Sid\": \"DiskAlerts\", \"Effect\": \"Allow\", \"Action\": \"sns:Publish\", \"Resource\": \"$TOPIC_ARN\"}
  ]
}"
log "Policy set on ${PROJECT}-app-role"

# Session Manager: open a shell on an instance from the AWS console, with no SSH key and no open
# port. AWS's managed policy gives the instance only what the SSM agent needs.
for role in "${PROJECT}-ci-role" "${PROJECT}-app-role"; do
  aws iam attach-role-policy --role-name "$role" \
    --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
done
log "Session Manager access attached to both roles"
