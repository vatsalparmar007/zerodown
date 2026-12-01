#!/usr/bin/env bash
# Blue-green deploy of FinImperium on the app server (runs as root, started by the
# "zerodown-deploy" SSM document; see infra/deploy-remote.sh).
#
#   deploy.sh <prod|staging> <image-tag> [--simulate-failure | --allow-missing-secrets]
#   deploy.sh <prod|staging> --rollback      # redeploy the previous good image
#   deploy.sh <prod|staging> --status
#
# How a deploy works (decisions.md #42-#48):
#   1. Pull the image from ECR and build the env file from SSM Parameter Store.
#   2. Start it as the idle colour (blue <-> green) on its own localhost port.
#   3. Wait until /api/health answers with the expected version. If it never does, remove the new
#      container and stop: live traffic was never moved (automatic rollback).
#   4. Point Nginx at the new colour and reload. Reload is graceful: old workers finish their
#      requests, new requests go to the new container. Then check through Nginx; if that fails,
#      point Nginx back and remove the new container.
#   5. After a short drain, stop the old colour.
set -euo pipefail

# Written by the server's boot script (infra/08-app.sh): REGION, REGISTRY, REPO, BUCKET.
source /opt/zerodown/config

ENV_NAME="${1:-}"
ACTION="${2:-}"
OPTION="${3:-none}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-90}"   # seconds the new container gets to become healthy
DRAIN_SECONDS="${DRAIN_SECONDS:-15}"     # time for in-flight requests before the old one stops
REQUIRED_SECRETS=(DATABASE_URL CLERK_SECRET_KEY)

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

case "$ENV_NAME" in
  prod)    NGINX_PORT=80;   BLUE_PORT=3001; GREEN_PORT=3002 ;;
  staging) NGINX_PORT=8080; BLUE_PORT=3011; GREEN_PORT=3012 ;;
  *) die "Usage: deploy.sh <prod|staging> <image-tag|--rollback|--status> [option]" ;;
esac
case "$OPTION" in none|--simulate-failure|--allow-missing-secrets) ;; *) die "Unknown option: $OPTION" ;; esac

STATE="/opt/zerodown/$ENV_NAME"
UPSTREAM="/etc/nginx/zerodown/$ENV_NAME.upstream"
HISTORY="$STATE/history"          # one line per deploy: <UTC time> <tag> <colour> <ok|failed>
install -d -m 700 "$STATE"
touch "$HISTORY"

port_of() { if [[ "$1" == blue ]]; then echo "$BLUE_PORT"; else echo "$GREEN_PORT"; fi; }
other()   { if [[ "$1" == blue ]]; then echo green; else echo blue; fi; }
active_colour() { cat "$STATE/active" 2>/dev/null || echo none; }
container() { echo "fin-$ENV_NAME-$1"; }
record() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $1 $2 $3" >> "$HISTORY"; }

health_version() { # $1 = port. Prints the version the app reports, or nothing.
  curl -fsS --max-time 3 "http://127.0.0.1:$1/api/health" 2>/dev/null | jq -r '.version // empty' 2>/dev/null || true
}

status() {
  local a; a=$(active_colour)
  echo "Environment: $ENV_NAME (Nginx port $NGINX_PORT)"
  echo "Live colour: $a"
  if [[ "$a" != none ]]; then echo "Live version: $(health_version "$(port_of "$a")")"; fi
  docker ps -a --filter "label=zerodown.env=$ENV_NAME" \
    --format 'table {{.Names}}\t{{.Label "zerodown.tag"}}\t{{.Status}}'
  echo "Last deploys:"; tail -n 5 "$HISTORY"
}

if [[ "$ACTION" == --status ]]; then status; exit 0; fi

# Only one deploy per environment at a time (decision #48).
exec 9>"$STATE/.lock"
flock -n 9 || die "Another $ENV_NAME deploy is running on this server."

if [[ "$ACTION" == --rollback ]]; then
  # The good deploy before the current one (decision #47).
  TAG=$(awk '$4=="ok"{print $2}' "$HISTORY" | tail -n 2 | head -n 1)
  current=$(awk '$4=="ok"{print $2}' "$HISTORY" | tail -n 1)
  [[ -n "$TAG" && "$TAG" != "$current" ]] || die "No earlier good deploy to roll back to."
  log "Rolling back $ENV_NAME from $current to $TAG"
else
  TAG="$ACTION"
fi
[[ "$TAG" =~ ^[0-9a-f]{7,40}$ ]] || die "Image tag must be a git commit SHA (got '$TAG')."

IMAGE="$REGISTRY/$REPO:$TAG"
LIVE=$(active_colour)
if [[ "$LIVE" == none ]]; then NEW=blue; else NEW=$(other "$LIVE"); fi
NEW_PORT=$(port_of "$NEW")
log "Deploying $TAG to $ENV_NAME: live=$LIVE, new=$NEW (port $NEW_PORT)"

# --- 1. config sync, image and secrets ---
# Nginx config comes from the same S3 folder as this script, so it travels with every deploy.
sync_nginx() {
  local tmp changed=0
  tmp=$(mktemp -d)
  aws s3 cp "s3://$BUCKET/deploy/nginx/" "$tmp/new/" --recursive --quiet --region "$REGION"
  # Keep the current files, so a config that fails "nginx -t" can be put back (live Nginx keeps
  # running the old config in memory either way).
  install -d -m 755 /etc/nginx/snippets "$tmp/old"
  cp -a /etc/nginx/nginx.conf /etc/nginx/conf.d/zerodown.conf /etc/nginx/snippets "$tmp/old/" 2>/dev/null || true
  cmp -s "$tmp/new/nginx.conf" /etc/nginx/nginx.conf || { install -m 644 "$tmp/new/nginx.conf" /etc/nginx/nginx.conf; changed=1; }
  cmp -s "$tmp/new/zerodown.conf" /etc/nginx/conf.d/zerodown.conf || { install -m 644 "$tmp/new/zerodown.conf" /etc/nginx/conf.d/zerodown.conf; changed=1; }
  for f in "$tmp"/new/*.snippet; do
    cmp -s "$f" "/etc/nginx/snippets/${f##*/}" || { install -m 644 "$f" /etc/nginx/snippets/; changed=1; }
  done
  if (( changed )); then
    if nginx -t -q; then
      systemctl reload nginx
      log "Nginx config updated"
    else
      cp -a "$tmp/old/nginx.conf" /etc/nginx/nginx.conf
      cp -a "$tmp/old/zerodown.conf" /etc/nginx/conf.d/zerodown.conf
      rm -rf /etc/nginx/snippets && cp -a "$tmp/old/snippets" /etc/nginx/snippets
      rm -rf "$tmp"
      die "New Nginx config failed 'nginx -t'; the previous config was restored. Nothing was deployed."
    fi
  fi
  rm -rf "$tmp"
}
sync_nginx

aws ecr get-login-password --region "$REGION" | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null
docker pull -q "$IMAGE" >/dev/null || die "Could not pull $IMAGE (does the tag exist in ECR?)"
docker logout "$REGISTRY" >/dev/null

# Secrets: every parameter under /zerodown/<env>/ becomes NAME=value in a root-only file (#49).
ENV_FILE="$STATE/app.env"
umask 077
aws ssm get-parameters-by-path --path "/zerodown/$ENV_NAME/" --with-decryption --region "$REGION" \
  --output json | jq -r '.Parameters[] | "\(.Name | split("/") | last)=\(.Value)"' > "$ENV_FILE.new"
mv "$ENV_FILE.new" "$ENV_FILE"
missing=()
for s in "${REQUIRED_SECRETS[@]}"; do grep -q "^$s=" "$ENV_FILE" || missing+=("$s"); done
if (( ${#missing[@]} )); then
  if [[ "$OPTION" == --allow-missing-secrets || "$OPTION" == --simulate-failure ]]; then
    # A simulated failure never serves traffic, so it does not need real secrets either.
    log "WARNING: missing secrets (${missing[*]}); allowed for this test only."
    # Clerk refuses to start without a secret key, so a smoke test gets an obviously fake one.
    # Sign-in cannot work with it, which is fine: a smoke test only checks that the app serves.
    if [[ " ${missing[*]} " == *" CLERK_SECRET_KEY "* ]]; then
      echo "CLERK_SECRET_KEY=sk_test_smoke_test_placeholder_not_a_real_key" >> "$ENV_FILE"
    fi
  else
    die "Missing secrets in SSM under /zerodown/$ENV_NAME/: ${missing[*]} (run infra/secrets.sh $ENV_NAME)"
  fi
fi

# --- 2. start the new colour ---
NAME=$(container "$NEW")
docker rm -f "$NAME" >/dev/null 2>&1 || true
run_args=(
  -d --name "$NAME" --restart unless-stopped
  -p "127.0.0.1:$NEW_PORT:3000"            # only Nginx on this host can reach it
  --env-file "$ENV_FILE"
  --cap-drop ALL --security-opt no-new-privileges
  --memory 512m --pids-limit 256
  --log-opt max-size=10m --log-opt max-file=3
  --label "zerodown.env=$ENV_NAME" --label "zerodown.tag=$TAG" --label "zerodown.colour=$NEW"
)
if [[ "$OPTION" == --simulate-failure ]]; then
  # Demo of the safety net (#53): the container starts but never serves, so the health gate fails.
  log "SIMULATED FAILURE: the new container will not start the app"
  docker run "${run_args[@]}" --entrypoint sh "$IMAGE" -c 'sleep 600' >/dev/null
else
  docker run "${run_args[@]}" "$IMAGE" >/dev/null
fi

# --- 3. health gate ---
log "Waiting up to ${HEALTH_TIMEOUT}s for $NAME to report version $TAG"
deadline=$(( SECONDS + HEALTH_TIMEOUT ))
healthy=0
while (( SECONDS < deadline )); do
  if [[ "$(docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null)" != true ]]; then
    log "$NAME exited"; break
  fi
  v=$(health_version "$NEW_PORT")
  if [[ -n "$v" && "${TAG:0:${#v}}" == "$v" ]]; then healthy=1; break; fi
  sleep 2
done
if (( ! healthy )); then
  log "Health check FAILED. Last log lines of $NAME:"
  docker logs --tail 20 "$NAME" 2>&1 | sed 's/^/    /' || true
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  record "$TAG" "$NEW" failed
  log "Automatic rollback: traffic never left $LIVE. Nothing changed for users."
  exit 1
fi
log "$NAME is healthy"

# --- 4. switch traffic ---
point_nginx_to() { # $1 = port
  echo "server 127.0.0.1:$1;  # written by deploy.sh $(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$UPSTREAM.new"
  mv "$UPSTREAM.new" "$UPSTREAM"
  nginx -t -q && systemctl reload nginx
}
point_nginx_to "$NEW_PORT"
ok=0
for _ in $(seq 1 10); do
  v=$(health_version "$NGINX_PORT")
  if [[ -n "$v" && "${TAG:0:${#v}}" == "$v" ]]; then ok=1; break; fi
  sleep 1
done
if (( ! ok )); then
  log "Nginx is not serving $TAG; switching back"
  if [[ "$LIVE" != none ]]; then point_nginx_to "$(port_of "$LIVE")"; fi
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  record "$TAG" "$NEW" failed
  exit 1
fi
echo "$NEW" > "$STATE/active"
record "$TAG" "$NEW" ok
log "Traffic switched: Nginx port $NGINX_PORT -> $NEW ($TAG)"

# --- 5. drain and stop the old colour ---
if [[ "$LIVE" != none ]]; then
  log "Draining $LIVE for ${DRAIN_SECONDS}s"
  sleep "$DRAIN_SECONDS"
  # Stopped, not removed, so its logs stay readable until the next deploy reuses the colour (#46).
  docker stop -t 30 "$(container "$LIVE")" >/dev/null 2>&1 || true
  log "Stopped $(container "$LIVE")"
fi
# Remove images no container uses; a rollback pulls its image again from ECR (#52).
docker image prune -af >/dev/null 2>&1 || true
log "Deploy of $TAG to $ENV_NAME finished"
