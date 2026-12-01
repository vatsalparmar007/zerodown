#!/usr/bin/env bash
# Stores the DuckDNS names and token in SSM Parameter Store (decision #69).
#   /zerodown/duckdns/app    e.g. finimperium-vatsal  -> finimperium-vatsal.duckdns.org (the app)
#   /zerodown/duckdns/ci     e.g. zerodown-ci         -> zerodown-ci.duckdns.org (Jenkins)
#   /zerodown/duckdns/token  your DuckDNS token (encrypted SecureString, typed at a hidden prompt)
# Create the two subdomains first at https://www.duckdns.org (sign in, "add domain").
# Usage (CloudShell): bash infra/duckdns.sh      Then: bash infra/10-https.sh
source "$(dirname "$0")/config.sh"

TMP=$(mktemp -d); chmod 700 "$TMP"
trap 'rm -rf "$TMP"' EXIT
put() { # $1 name, $2 value, $3 type. The value travels in a private temporary file.
  ( umask 077; jq -n --arg n "$1" --arg v "$2" --arg t "$3" \
      '{Name: $n, Value: $v, Type: $t, Overwrite: true}' > "$TMP/p.json" )
  aws ssm put-parameter --cli-input-json "file://$TMP/p.json" >/dev/null
  rm -f "$TMP/p.json"
}

read -rp "App subdomain (without .duckdns.org): " app
read -rp "Jenkins subdomain (without .duckdns.org): " ci
for n in "$app" "$ci"; do
  [[ "$n" =~ ^[a-z0-9-]+$ ]] || die "Subdomains may contain only a-z, 0-9 and '-' (got '$n')"
done
[[ "$app" != "$ci" ]] || die "Use two different subdomains."
read -rsp "DuckDNS token (hidden): " token
echo
[[ "$token" =~ ^[0-9a-f-]{36}$ ]] || die "That does not look like a DuckDNS token (36 characters, from the DuckDNS page)."

put "/${PROJECT}/duckdns/app" "$app" String
put "/${PROJECT}/duckdns/ci" "$ci" String
put "/${PROJECT}/duckdns/token" "$token" SecureString
unset token
log "Saved: app=$app.duckdns.org, Jenkins=$ci.duckdns.org, token (encrypted)"
log "Next: bash infra/10-https.sh"
