#!/usr/bin/env bash
# Gives a ZeroDown server a fixed DuckDNS name and a free Let's Encrypt HTTPS certificate
# (decisions.md #69-#74). Runs as root on the server, started by infra/10-https.sh through SSM.
#   https-setup.sh app   -> <app name>.duckdns.org serves production over HTTPS (Nginx on the app server)
#   https-setup.sh ci    -> <ci name>.duckdns.org serves Jenkins over HTTPS (Nginx in front of Jenkins)
# Safe to re-run. The DuckDNS names and token come from SSM Parameter Store (infra/duckdns.sh).
# infra/10-https.sh sends this file inline in the SSM command, so the server needs no copy of it.
set -euo pipefail

ROLE="${1:-}"
[[ "$ROLE" == app || "$ROLE" == ci ]] || { echo "Usage: https-setup.sh <app|ci>" >&2; exit 1; }
ACME_VERSION="3.1.6"                     # acme.sh release tag (signed tags since 3.1.6)
REGION="ap-south-1"
log() { echo "[$(date -u +%H:%M:%S)] $*"; }

param() { aws ssm get-parameter --region "$REGION" --name "$1" $2 --query Parameter.Value --output text; }
NAME=$(param "/zerodown/duckdns/$ROLE" "")
FQDN="$NAME.duckdns.org"
log "Setting up $FQDN"

dnf install -y -q git nginx >/dev/null

# --- 1. keep the DuckDNS name pointing at this server's current public IP ---
# The token is read from SSM at every run instead of being stored in the script.
cat > /usr/local/bin/zerodown-duckdns <<SCRIPT
#!/bin/bash
set -euo pipefail
t=\$(curl -fsS -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' http://169.254.169.254/latest/api/token)
ip=\$(curl -fsS -H "X-aws-ec2-metadata-token: \$t" http://169.254.169.254/latest/meta-data/public-ipv4)
token=\$(aws ssm get-parameter --region $REGION --name /zerodown/duckdns/token --with-decryption --query Parameter.Value --output text)
r=\$(curl -fsS --max-time 15 "https://www.duckdns.org/update?domains=$NAME&token=\$token&ip=\$ip")
echo "duckdns $NAME -> \$ip: \$r"
[ "\$r" = OK ]
SCRIPT
chmod 700 /usr/local/bin/zerodown-duckdns
cat > /etc/systemd/system/zerodown-duckdns.service <<'UNIT'
[Unit]
Description=Point the ZeroDown DuckDNS name at this server's public IP
Wants=network-online.target
After=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/bin/zerodown-duckdns
UNIT
cat > /etc/systemd/system/zerodown-duckdns.timer <<'UNIT'
[Unit]
Description=Update DuckDNS at boot and every 5 minutes
[Timer]
OnBootSec=30s
OnUnitActiveSec=5min
[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now zerodown-duckdns.timer >/dev/null
systemctl start zerodown-duckdns.service
log "DuckDNS: $FQDN -> this server"

# --- 2. acme.sh, pinned to a release tag ---
if [[ ! -x /opt/acme/acme.sh ]]; then
  rm -rf /tmp/acme-src
  git clone -q --depth 1 --branch "$ACME_VERSION" https://github.com/acmesh-official/acme.sh /tmp/acme-src
  (cd /tmp/acme-src && ./acme.sh --install --home /opt/acme --config-home /etc/acme --nocron --no-profile >/dev/null)
  rm -rf /tmp/acme-src
  log "Installed acme.sh $ACME_VERSION"
fi
ACME=(/opt/acme/acme.sh --home /opt/acme --config-home /etc/acme)

# --- 3. certificate through a DNS check (DuckDNS TXT record), so no port has to be opened ---
install -d -m 700 /etc/nginx/tls
if [[ ! -s "/etc/nginx/tls/$FQDN.crt" ]]; then
  DuckDNS_Token=$(param /zerodown/duckdns/token --with-decryption) \
    "${ACME[@]}" --issue --server letsencrypt --dns dns_duckdns --dnssleep 60 -d "$FQDN" --keylength ec-256 \
    || { echo "Certificate request failed" >&2; exit 1; }
fi
"${ACME[@]}" --install-cert -d "$FQDN" --ecc \
  --key-file "/etc/nginx/tls/$FQDN.key" --fullchain-file "/etc/nginx/tls/$FQDN.crt" \
  --reloadcmd "systemctl reload nginx || true" >/dev/null
chmod 600 "/etc/nginx/tls/$FQDN.key"
log "Certificate installed for $FQDN"

# Renewal: Let's Encrypt certificates last 90 days; acme.sh renews after 60. Servers are often
# stopped, so the check runs 5 minutes after every boot as well as daily.
cat > /etc/systemd/system/zerodown-acme.service <<UNIT
[Unit]
Description=Renew ZeroDown HTTPS certificates if they are due
Wants=network-online.target
After=network-online.target zerodown-duckdns.service
[Service]
Type=oneshot
ExecStart=/opt/acme/acme.sh --cron --home /opt/acme --config-home /etc/acme
UNIT
cat > /etc/systemd/system/zerodown-acme.timer <<'UNIT'
[Unit]
Description=Check ZeroDown certificates at boot and daily
[Timer]
OnBootSec=5min
OnUnitActiveSec=1d
[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now zerodown-acme.timer >/dev/null

TLS_COMMON="    listen 443 ssl;
    http2 on;
    server_name $FQDN;
    ssl_certificate     /etc/nginx/tls/$FQDN.crt;
    ssl_certificate_key /etc/nginx/tls/$FQDN.key;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:TLS:5m;
    add_header Strict-Transport-Security \"max-age=31536000\" always;"

# --- 4. Nginx ---
if [[ "$ROLE" == app ]]; then
  install -d -m 755 /etc/nginx/zerodown
  cat > /etc/nginx/zerodown/tls-prod.conf <<NGINX
# Written by https-setup.sh: production over HTTPS at $FQDN, and HTTP -> HTTPS for that name.
server {
$TLS_COMMON
    include /etc/nginx/snippets/prod-site.snippet;
}
server {
    listen 80;
    server_name $FQDN;
    location = /nginx-health { access_log off; default_type text/plain; return 200 "ok\n"; }
    location / { return 301 https://\$host\$request_uri; }
}
NGINX
else
  # Jenkins: only Nginx (HTTPS) is reachable from outside; Jenkins itself listens on 127.0.0.1.
  install -d /etc/systemd/system/jenkins.service.d
  cat > /etc/systemd/system/jenkins.service.d/zerodown.conf <<'UNIT'
[Service]
Environment="JENKINS_LISTEN_ADDRESS=127.0.0.1"
UNIT
  cat > /etc/nginx/nginx.conf <<'NGINX'
user nginx;
worker_processes auto;
error_log /var/log/nginx/error.log notice;
pid /run/nginx.pid;
include /usr/share/nginx/modules/*.conf;
events { worker_connections 1024; }
http {
    access_log /var/log/nginx/access.log;
    sendfile on;
    keepalive_timeout 65;
    server_tokens off;
    include /etc/nginx/mime.types;
    default_type application/octet-stream;
    include /etc/nginx/conf.d/*.conf;
}
NGINX
  cat > /etc/nginx/conf.d/jenkins.conf <<NGINX
# Written by https-setup.sh: Jenkins over HTTPS at $FQDN.
server {
$TLS_COMMON
    client_max_body_size 50m;
    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-Port 443;
        proxy_read_timeout 90s;
        proxy_request_buffering off;
    }
}
NGINX
fi
nginx -t -q
systemctl enable nginx >/dev/null 2>&1
systemctl restart nginx
if [[ "$ROLE" == ci ]]; then
  # Tell Jenkins its public address (used in links, GitHub statuses and webhooks).
  cfg=/var/lib/jenkins/jenkins.model.JenkinsLocationConfiguration.xml
  if [[ -f "$cfg" ]]; then
    sed -i "s#<jenkinsUrl>.*</jenkinsUrl>#<jenkinsUrl>https://$FQDN/</jenkinsUrl>#" "$cfg"
  fi
  systemctl daemon-reload
  systemctl restart jenkins
fi
log "HTTPS ready: https://$FQDN/"
