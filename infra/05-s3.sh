#!/usr/bin/env bash
# Private, encrypted S3 bucket for database and Jenkins backups. Old backups expire automatically.
source "$(dirname "$0")/config.sh"

if ! aws s3api head-bucket --bucket "$BUCKET" >/dev/null 2>&1; then
  # Outside us-east-1 the region must be given as a LocationConstraint.
  aws s3api create-bucket --bucket "$BUCKET" \
    --create-bucket-configuration "LocationConstraint=$REGION" >/dev/null
  log "Created bucket $BUCKET"
else
  log "Bucket exists: $BUCKET"
fi

# Backups contain user data: never allow public access, whatever a future policy says.
aws s3api put-public-access-block --bucket "$BUCKET" --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

# Encrypt every object at rest with S3-managed keys (free).
aws s3api put-bucket-encryption --bucket "$BUCKET" --server-side-encryption-configuration \
  '{"Rules": [{"ApplyServerSideEncryptionByDefault": {"SSEAlgorithm": "AES256"}}]}'

aws s3api put-bucket-lifecycle-configuration --bucket "$BUCKET" --lifecycle-configuration '{
  "Rules": [
    {"ID": "expire-db-backups", "Status": "Enabled",
     "Filter": {"Prefix": "db-backups/"}, "Expiration": {"Days": 30}},
    {"ID": "expire-jenkins-backups", "Status": "Enabled",
     "Filter": {"Prefix": "jenkins-backups/"}, "Expiration": {"Days": 14}},
    {"ID": "abort-incomplete-uploads", "Status": "Enabled",
     "Filter": {"Prefix": ""}, "AbortIncompleteMultipartUpload": {"DaysAfterInitiation": 1}}
  ]
}' >/dev/null

aws s3api put-bucket-tagging --bucket "$BUCKET" --tagging "TagSet=[{Key=Project,Value=$PROJECT}]"
log "Bucket ready: public access blocked, encrypted, db-backups kept 30 days, jenkins-backups 14 days"
