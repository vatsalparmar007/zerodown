#!/usr/bin/env bash
# Private ECR repository for FinImperium images. Images are tagged with the git commit SHA.
source "$(dirname "$0")/config.sh"

if ! aws ecr describe-repositories --repository-names "$ECR_REPO" >/dev/null 2>&1; then
  # IMMUTABLE: a tag can never be overwritten, so "abc1234" always means the same image.
  aws ecr create-repository --repository-name "$ECR_REPO" \
    --image-tag-mutability IMMUTABLE \
    --tags "Key=Project,Value=$PROJECT" >/dev/null
  log "Created ECR repository $ECR_REPO"
else
  log "ECR repository exists: $ECR_REPO"
fi

# Lifecycle policy keeps storage (and cost) small. Re-applying it is harmless.
aws ecr put-lifecycle-policy --repository-name "$ECR_REPO" --lifecycle-policy-text '{
  "rules": [
    {"rulePriority": 1, "description": "Delete untagged images after 1 day",
     "selection": {"tagStatus": "untagged", "countType": "sinceImagePushed", "countUnit": "days", "countNumber": 1},
     "action": {"type": "expire"}},
    {"rulePriority": 2, "description": "Keep only the 10 newest images",
     "selection": {"tagStatus": "any", "countType": "imageCountMoreThan", "countNumber": 10},
     "action": {"type": "expire"}}
  ]
}' >/dev/null
log "Lifecycle policy set: untagged > 1 day and anything beyond 10 newest images expire"
log "Repository URI: ${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/${ECR_REPO}"
