#!/usr/bin/env bash
# Stores FinImperium's runtime secrets in SSM Parameter Store as encrypted SecureStrings
# under /zerodown/<env>/<NAME> (decision #49). deploy.sh reads them at every deploy.
# Values are typed at a hidden prompt: they are not echoed, not saved in shell history and not
# passed on the command line (a private temporary file carries them to the AWS CLI). Press Enter to skip a name (its current value, if any, is kept).
# Usage (CloudShell): bash infra/secrets.sh prod      (then again with: staging)
source "$(dirname "$0")/config.sh"

ENV_NAME="${1:-}"
[[ "$ENV_NAME" == prod || "$ENV_NAME" == staging ]] || die "Usage: bash infra/secrets.sh <prod|staging>"

NAMES=(DATABASE_URL CLERK_SECRET_KEY INNGEST_EVENT_KEY INNGEST_SIGNING_KEY ARCJET_KEY GEMINI_API_KEY RESEND_API_KEY)
if [[ "$ENV_NAME" == staging ]]; then
  echo "Tip: give staging its own database, e.g. the same Atlas cluster with /finimperium-staging"
  echo "     as the database name in DATABASE_URL, so tests never touch real data (decision #50)."
fi
# Each value goes to the CLI through a private temporary file (mode 600, deleted right after).
TMP=$(mktemp -d); chmod 700 "$TMP"
trap 'rm -rf "$TMP"' EXIT
existing=$(aws ssm get-parameters-by-path --path "/zerodown/$ENV_NAME/" \
  --query 'Parameters[].Name' --output text | clean)

for name in "${NAMES[@]}"; do
  state="not set"
  if grep -qw "/zerodown/$ENV_NAME/$name" <<<"$existing"; then state="set"; fi
  read -rsp "$name [$state] (Enter = skip): " value
  echo
  [[ -n "$value" ]] || continue
  # The value never appears on a command line (where other processes could see it).
  ( umask 077; jq -n --arg n "/zerodown/$ENV_NAME/$name" --arg v "$value" \
      '{Name: $n, Value: $v, Type: "SecureString", Overwrite: true}' > "$TMP/p.json" )
  aws ssm put-parameter --cli-input-json "file://$TMP/p.json" >/dev/null
  rm -f "$TMP/p.json"
  unset value
  log "  saved $name"
done
log "Done. Names stored for $ENV_NAME:"
aws ssm get-parameters-by-path --path "/zerodown/$ENV_NAME/" --query 'Parameters[].Name' --output text \
  | clean | tr '\t' '\n' | sed 's#^#  #'
