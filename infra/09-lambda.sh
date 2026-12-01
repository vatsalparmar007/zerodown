#!/usr/bin/env bash
# Phase 5, step 4: the always-on public link. The same FinImperium image that runs on the app
# server also runs on AWS Lambda (through the Lambda Web Adapter baked into the image), behind a
# Lambda function URL. It costs nothing while nobody visits (decisions #57-#61).
#
#   bash infra/09-lambda.sh <image-uri | image-tag>
#     - creates or updates the function "zerodown-web" with that image
#     - copies production's secrets from SSM Parameter Store into the function's (encrypted)
#       environment, so re-run it after changing secrets with infra/secrets.sh prod
#     - points the alias "live" (which the public URL serves) at the new version
# The Jenkins pipeline updates the code on every production release; this script is for the
# first setup and for secret changes.
source "$(dirname "$0")/config.sh"

FN="${PROJECT}-web"
ROLE="${PROJECT}-lambda-role"
ALIAS="live"
REGISTRY="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com"
ARG="${1:-}"
[[ -n "$ARG" ]] || die "Usage: bash infra/09-lambda.sh <image-tag or full image URI>"
if [[ "$ARG" == *"/"* ]]; then IMAGE="$ARG"; else IMAGE="$REGISTRY/$ECR_REPO:$ARG"; fi
FN_ARN="arn:aws:lambda:${REGION}:${ACCOUNT_ID}:function:${FN}"
LOG_GROUP="/aws/lambda/${FN}"

# --- execution role: only writing its own logs ---
if ! aws iam get-role --role-name "$ROLE" >/dev/null 2>&1; then
  aws iam create-role --role-name "$ROLE" --tags "Key=Project,Value=$PROJECT" \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
  log "Created role $ROLE"
  sleep 10   # a new role takes a few seconds before Lambda can use it
fi
aws iam put-role-policy --role-name "$ROLE" --policy-name logs-only --policy-document "{
  \"Version\": \"2012-10-17\",
  \"Statement\": [{\"Effect\": \"Allow\", \"Action\": [\"logs:CreateLogStream\", \"logs:PutLogEvents\"],
    \"Resource\": \"arn:aws:logs:${REGION}:${ACCOUNT_ID}:log-group:${LOG_GROUP}:*\"}]
}"

# Logs are kept 7 days (CloudWatch keeps them forever by default, and storage costs money).
aws logs create-log-group --log-group-name "$LOG_GROUP" 2>/dev/null || true
aws logs put-retention-policy --log-group-name "$LOG_GROUP" --retention-in-days 7

# --- ECR: allow the Lambda service to pull images, for this one function only ---
REPO_NAME="${IMAGE#*/}"; REPO_NAME="${REPO_NAME%%[:@]*}"
aws ecr set-repository-policy --repository-name "$REPO_NAME" \
  --policy-text "{
  \"Version\": \"2012-10-17\",
  \"Statement\": [{\"Sid\": \"LambdaPull\", \"Effect\": \"Allow\", \"Principal\": {\"Service\": \"lambda.amazonaws.com\"},
    \"Action\": [\"ecr:BatchGetImage\", \"ecr:GetDownloadUrlForLayer\"],
    \"Condition\": {\"StringLike\": {\"aws:sourceArn\": \"${FN_ARN}*\"}}}]
}" >/dev/null

# Secrets go to the CLI through a private temporary file (mode 600, deleted on exit), never as
# command-line arguments.
TMP=$(mktemp -d); chmod 700 "$TMP"
trap 'rm -rf "$TMP"' EXIT

# --- environment: production secrets from SSM (never printed) ---
ENV_JSON=$(aws ssm get-parameters-by-path --path "/${PROJECT}/prod/" --with-decryption --output json \
  | jq -c '{Variables: ([.Parameters[] | {key: (.Name | split("/") | last), value: .Value}] | from_entries)}')
if [[ "$(jq '.Variables | length' <<<"$ENV_JSON")" == 0 ]]; then
  log "WARNING: no production secrets in SSM yet; using a placeholder Clerk key (sign-in will not work)."
  ENV_JSON='{"Variables":{"CLERK_SECRET_KEY":"sk_test_smoke_test_placeholder_not_a_real_key"}}'
fi

# --- function ---
if aws lambda get-function --function-name "$FN" >/dev/null 2>&1; then
  aws lambda update-function-code --function-name "$FN" --image-uri "$IMAGE" >/dev/null
  aws lambda wait function-updated-v2 --function-name "$FN"
  printf '%s' "$ENV_JSON" | jq -c --arg fn "$FN" '{FunctionName: $fn, Environment: .}' > "$TMP/config.json"
  aws lambda update-function-configuration --cli-input-json "file://$TMP/config.json" >/dev/null
  aws lambda wait function-updated-v2 --function-name "$FN"
  log "Updated $FN to $IMAGE"
else
  printf '%s' "$ENV_JSON" | jq -c --arg fn "$FN" --arg img "$IMAGE" \
    --arg role "arn:aws:iam::${ACCOUNT_ID}:role/${ROLE}" --arg lg "$LOG_GROUP" \
    '{FunctionName: $fn, PackageType: "Image", Code: {ImageUri: $img}, Role: $role,
      Architectures: ["x86_64"], MemorySize: 1024, Timeout: 30, Environment: .,
      LoggingConfig: {LogGroup: $lg, LogFormat: "Text"},
      Tags: {Project: "zerodown"}}' > "$TMP/create.json"
  aws lambda create-function --cli-input-json "file://$TMP/create.json" >/dev/null
  aws lambda wait function-active-v2 --function-name "$FN"
  log "Created $FN from $IMAGE"
fi

# --- version + alias: the URL serves the alias, so switching versions is one atomic change ---
VERSION=$(aws lambda publish-version --function-name "$FN" --query Version --output text)
if aws lambda get-alias --function-name "$FN" --name "$ALIAS" >/dev/null 2>&1; then
  aws lambda update-alias --function-name "$FN" --name "$ALIAS" --function-version "$VERSION" >/dev/null
else
  aws lambda create-alias --function-name "$FN" --name "$ALIAS" --function-version "$VERSION" >/dev/null
fi
log "Alias $ALIAS -> version $VERSION"

# --- public URL (no AWS sign-in needed to visit, like any website) ---
if ! aws lambda get-function-url-config --function-name "$FN" --qualifier "$ALIAS" >/dev/null 2>&1; then
  aws lambda create-function-url-config --function-name "$FN" --qualifier "$ALIAS" --auth-type NONE >/dev/null
  aws lambda add-permission --function-name "$FN" --qualifier "$ALIAS" --statement-id public-url \
    --action lambda:InvokeFunctionUrl --principal '*' --function-url-auth-type NONE >/dev/null
  aws lambda add-permission --function-name "$FN" --qualifier "$ALIAS" --statement-id public-url-invoke \
    --action lambda:InvokeFunction --principal '*' --invoked-via-function-url >/dev/null 2>&1 || true
  log "Created the public function URL"
fi
URL=$(aws lambda get-function-url-config --function-name "$FN" --qualifier "$ALIAS" --query FunctionUrl --output text)
log "Live link: $URL"
log "Health:    ${URL}api/health"
