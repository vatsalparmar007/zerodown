#!/usr/bin/env bash
# Run this when your home IP changes and you can't reach SSH or the Jenkins UI any more.
# It re-applies the security group rules: your old IP is removed and the new one is added.
# Usage (in CloudShell): MY_IP=<new laptop IP> bash infra/update-my-ip.sh
# Find your IP by opening https://checkip.amazonaws.com in a browser on the laptop.
set -euo pipefail
[[ -n "${MY_IP:-}" ]] || { echo "ERROR: Set MY_IP to your laptop's new public IP." >&2; exit 1; }
exec bash "$(dirname "$0")/02-security-groups.sh"
