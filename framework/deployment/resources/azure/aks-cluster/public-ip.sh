#!/usr/bin/env bash
# Version: 2026.12.18
# LICENSEURI https://yuruna.link/license
# Copyright (c) 2019-2026 by Alisson Sol et al.
# GUID: 4262556e-d102-4fd8-9486-e85c4bde8f3e
#
# --- REGION: https://yuruna.link/42fa6f45-000f
# tofu data "external" hook: emit the original public-IP address for the AKS frontend as {"ip_address":"..."}.
set -euo pipefail

# If `query` is empty, OpenTofu also sends a JSON object.
# Read all standard input before the response, as in localhost-registry-check.sh.
cat >/dev/null

az network public-ip list -g "$1" --query "{ip_address : [0].ipAddress}" --output json
