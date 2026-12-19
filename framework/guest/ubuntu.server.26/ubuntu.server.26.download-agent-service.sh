#!/bin/bash
# Version: 2026.12.18
# LICENSEURI https://yuruna.link/license
# Copyright (c) 2019-2026 by Alisson Sol et al.
# GUID: 42ef384e-ac45-406f-811f-b88d5290b043
# See https://yuruna.link/42e220c4-000f
# See https://yuruna.link/4268e4cb
# --- REGION: Initialize environment
set -euo pipefail

# Export HOME for Go module-cache discovery under cloud-init.
export HOME="${HOME:-/root}"

export DEBIAN_FRONTEND=noninteractive
export NONINTERACTIVE=1

# --- REGION: Detect architecture
ARCH=$(uname -m)
echo "Detected architecture: $ARCH"
case "$ARCH" in
  x86_64|aarch64) ;;
  *)
    echo "WARNING: Unsupported architecture: $ARCH (need x86_64 or aarch64)." >&2
    exit 1
    ;;
esac

# --- REGION: Load retry helpers
# Optional on service guests before the update workload has run.
if [ -r /usr/local/lib/yuruna/yuruna-retry.sh ]; then
  # See https://yuruna.link/4220a755-0003
  . /usr/local/lib/yuruna/yuruna-retry.sh
  # --- REGION: https://yuruna.link/4220a755-0005
  # Re-asserted here because a baked retry lib may still carry a wall-clock bound.
  export YURUNA_APT_STALL_TIMEOUT_SECONDS=0
fi

# --- REGION: Service user
# Prefer cloud-init's account; otherwise use an explicit override or the current caller.
# The CIFS mount maps every file to this user's uid/gid.
if id -u download-agent-service-admin >/dev/null 2>&1; then
  SERVICE_USER=download-agent-service-admin
else
  SERVICE_USER="${SERVICE_USER:-$(id -un)}"
fi
echo "Service user: $SERVICE_USER"

# --- REGION: Load service helpers
# Load from the framework checkout even when this entry script was fetched to /tmp.
SERVICE_LIB=''
for candidate in "$HOME/yuruna" "/home/$SERVICE_USER/yuruna" /home/*/yuruna; do
  if [ -r "$candidate/framework/automation/yuruna-service-bringup.sh" ]; then
    SERVICE_LIB="$candidate/framework/automation/yuruna-service-bringup.sh"; break
  fi
done
[ -n "$SERVICE_LIB" ] || { echo "Missing framework/automation/yuruna-service-bringup.sh" >&2; exit 1; }
# shellcheck source=../../automation/yuruna-service-bringup.sh
. "$SERVICE_LIB"

# --- REGION: Service locale
# See https://yuruna.link/42fffc2c-000d
# Use the canonical seeded locale; pseudo locales require explicit opt-in.
SERVICE_LANGUAGE="$(sed -n 's/^YURUNA_LANGUAGE=//p' /etc/yuruna/globalization.env 2>/dev/null | head -1 || true)"
[ -n "$SERVICE_LANGUAGE" ] || SERVICE_LANGUAGE=auto
SERVICE_ALLOW_PSEUDO_LOCALE="$(sed -n 's/^YURUNA_ALLOW_PSEUDO_LOCALE=//p' /etc/yuruna/globalization.env 2>/dev/null | head -1 || true)"
[ "$SERVICE_ALLOW_PSEUDO_LOCALE" = true ] || SERVICE_ALLOW_PSEUDO_LOCALE=false

# --- REGION: Service tunables
# See https://yuruna.link/42fffc2c-000d
HTTP_ADDR="${DOWNLOAD_AGENT_HTTP_ADDR:-0.0.0.0:80}"
PRESENCE_INTERVAL="${DOWNLOAD_AGENT_PRESENCE_INTERVAL:-2m}"
AUTH_TOKEN_FILE="${DOWNLOAD_AGENT_AUTH_TOKEN_FILE:-/etc/yuruna/internal-auth.key}"

# --- REGION: Service coordinates
# Aggregator URL and host ID come from the seeded environment files.
AGGREGATOR_URL="$(sed -n 's/^YURUNA_AGGREGATOR_URL=//p' /etc/yuruna/pool.env 2>/dev/null | head -1 || true)"
HOST_ID="$(sed -n 's/^YURUNA_HOST_ID=//p' /etc/yuruna/host.env 2>/dev/null | head -1 || true)"

# --- REGION: Service hostnames
# See https://yuruna.link/42b11c32-0015
# Read the configured aliases with sed. Never source this file.
ALLOWED_HOST_NAMES="$(sed -nE "s/^YURUNA_SERVICE_HOST_NAMES='(.*)'\$/\1/p" /etc/yuruna/service-host-names.env 2>/dev/null | head -1 || true)"

# --- REGION: read_agent_env
# See https://yuruna.link/4268e4cb-0005
# Read the root-only agent tunables through sudo for interactive admin launches.
read_agent_env() {
  sudo sed -n "s/^$1=//p" /etc/yuruna/download-agent.env 2>/dev/null | head -1 || true
}
SCAN_INTERVAL="$(read_agent_env DOWNLOAD_AGENT_SCAN_INTERVAL)"
FRESHNESS="$(read_agent_env DOWNLOAD_AGENT_FRESHNESS)"
PREFETCH_LEAD="$(read_agent_env DOWNLOAD_AGENT_PREFETCH_LEAD)"
AUTO_SEED="$(read_agent_env DOWNLOAD_AGENT_AUTO_SEED)"
CACHE_PROXY_IP="$(read_agent_env YURUNA_CACHE_PROXY_IP)"
# Same frozen defaults the daemon's own config package carries, so a seed that
# omitted a tunable and a bare daemon behave identically.
SCAN_INTERVAL="${SCAN_INTERVAL:-15m}"
FRESHNESS="${FRESHNESS:-24h}"
PREFETCH_LEAD="${PREFETCH_LEAD:-2h}"
AUTO_SEED="${AUTO_SEED:-true}"

# --- REGION: Storage paths
# See https://yuruna.link/42e220c4-000f
# The pool share holds lab state. All image data goes through its own mount.
POOL_NAS_UNC="$(sed -n 's/^YURUNA_POOL_NETWORK_PATH=//p' /etc/yuruna/pool.env 2>/dev/null | head -1 || true)"
POOL_NAS_IP="$(sed -n 's/^YURUNA_POOL_NETWORK_IP=//p' /etc/yuruna/pool.env 2>/dev/null | head -1 || true)"
POOL_NAS_USER="$(sed -n 's/^YURUNA_POOL_NETWORK_USER=//p' /etc/yuruna/pool.env 2>/dev/null | head -1 || true)"
POOL_DIR=/mnt/yuruna-pool
STATE_DIR="$POOL_DIR/download-agent-service"
IMAGES_DIR=/mnt/yuruna-images
IMAGES_NAS_UNC="$(sed -n 's/^YURUNA_IMAGES_NETWORK_PATH=//p' /etc/yuruna/images.env 2>/dev/null | head -1 || true)"
IMAGES_NAS_IP="$(sed -n 's/^YURUNA_IMAGES_NETWORK_IP=//p' /etc/yuruna/images.env 2>/dev/null | head -1 || true)"
IMAGES_MODE="$(sed -n 's/^YURUNA_IMAGES_STORAGE_MODE=//p' /etc/yuruna/images.env 2>/dev/null | head -1 || true)"
SINGLE_DOWNLOAD_LIMIT="$(sed -n 's/^YURUNA_IMAGES_SINGLE_DOWNLOAD_LIMIT=//p' /etc/yuruna/images.env 2>/dev/null | head -1 || true)"
IMAGES_MODE="${IMAGES_MODE:-local}"
SINGLE_DOWNLOAD_LIMIT="${SINGLE_DOWNLOAD_LIMIT:-10800}"
echo "Pool NAS user: ${POOL_NAS_USER:-(none configured)}"

# --- REGION: Package dependencies
echo ""
echo -e "\e[1;36m==== Package dependencies ====\e[0m"
# Direct launches use setcap from libcap2-bin. The unit grants AmbientCapabilities.
yuruna_service_packages golang-go git cifs-utils wget curl ca-certificates libcap2-bin
go version

# --- REGION: Locate the daemon source
REPO_DIR="$(yuruna_service_find_repo framework/runner/extension/download-agent-service/server)" || {
  echo "download-agent-service: could not locate framework/runner/extension/download-agent-service/server/go.mod under any /home/*/yuruna." >&2
  echo "Ensure the yuruna framework is cloned on this VM before running this script." >&2
  exit 1
}
SERVER_DIR="$REPO_DIR/framework/runner/extension/download-agent-service/server"
VERSION_STR=$(cat "$REPO_DIR/VERSION" 2>/dev/null | head -n1 | tr -d '[:space:]' || true)
[ -n "$VERSION_STR" ] || VERSION_STR=dev

# --- REGION: Build
# See https://yuruna.link/42e220c4-000f
echo ""
echo -e "\e[1;36m==== Building download-agent-service ($VERSION_STR) from $SERVER_DIR ====\e[0m"
BUILD="$(yuruna_service_stage "$SERVER_DIR" 'download-agent-service')"
trap 'rm -rf -- "$BUILD"' EXIT
yuruna_service_build "$BUILD" 'download-agent-service' "$VERSION_STR"

# --- REGION: Install the binary
echo ""
echo -e "\e[1;36m==== /usr/local/bin/download-agent-service ====\e[0m"
yuruna_service_install "$BUILD/server/download-agent-service" /usr/local/bin/download-agent-service

# --- REGION: configure_storage_mount
configure_storage_mount() {
  local tier="$1" path="$2" network_path="$3" network_ip="$4"
  local options source fstype
  source="$(findmnt --nocanonicalize --mountpoint "$path" --noheadings --nofsroot --output SOURCE 2>/dev/null || true)"
  if [[ -z "$source" ]]; then
    # The daemon cannot write into the underlying directory if SMB disconnects.
    if [[ -L "$path" ]] || ! sudo install -d -o root -g root -m 0755 "$path"; then
      echo "download-agent-service: could not secure the bare $tier mountpoint $path." >&2
      return 1
    fi
  fi
  if [[ -z "$network_path" ]]; then
    echo "download-agent-service: no ${tier%s} storage configured for $path." >&2
    return 1
  fi
  # See https://yuruna.link/428405a0-000b
  options="credentials=/etc/yuruna/$tier-nas.cifs.cred,vers=3.0,uid=$(id -u "$SERVICE_USER"),gid=$(id -g "$SERVICE_USER"),file_mode=0666,dir_mode=0777,noperm,nofail,_netdev"
  if [[ -n "$network_ip" ]]; then options+=",ip=$network_ip"; fi
  if [[ "$tier" = images && "$IMAGES_MODE" = nas ]]; then
    # Revalidate reservation metadata against SMB, with server-side locking.
    options+=',cache=none,actimeo=0'
  fi
  if ! grep -q " $path cifs " /etc/fstab 2>/dev/null; then
    printf '%s %s cifs %s 0 0\n' "${network_path// /\\040}" "$path" "$options" |
      sudo tee -a /etc/fstab >/dev/null || return 1
    sudo systemctl daemon-reload || return 1
  fi
  if [[ -z "$source" ]]; then
    sudo timeout 60 mount "$path" || return 1
    source="$(findmnt --nocanonicalize --mountpoint "$path" --noheadings --nofsroot --output SOURCE 2>/dev/null || true)"
  fi
  fstype="$(findmnt --nocanonicalize --mountpoint "$path" --noheadings --output FSTYPE 2>/dev/null || true)"
  if [[ ( "$fstype" != cifs && "$fstype" != smb3 ) || "${source,,}" != "${network_path,,}" ]]; then
    echo "download-agent-service: $path is not mounted from the configured ${tier%s} storage $network_path." >&2
    return 1
  fi
  timeout 15 stat -f "$path" >/dev/null
}

# --- REGION: Storage directories
if configure_storage_mount pool "$POOL_DIR" "$POOL_NAS_UNC" "$POOL_NAS_IP"; then
  sudo -u "$SERVICE_USER" mkdir -p "$STATE_DIR" || STATE_DIR=''
else
  echo "download-agent-service: pool mount $POOL_DIR unavailable; audit state persistence is off." >&2
  STATE_DIR=''
fi
configure_storage_mount images "$IMAGES_DIR" "$IMAGES_NAS_UNC" "$IMAGES_NAS_IP" ||
  echo "download-agent-service: images mount $IMAGES_DIR unavailable; image requests cannot be served." >&2

# --- REGION: Caching proxy routing for byte downloads
# See https://yuruna.link/4268e4cb-0005
PROXY_HTTP=''
PROXY_HTTPS=''
PROXY_CA=''
if [[ -n "$CACHE_PROXY_IP" ]]; then
  PROXY_HTTP="http://$CACHE_PROXY_IP:3128"
  PROXY_HTTPS="http://$CACHE_PROXY_IP:3129"
  # See https://yuruna.link/4268e4cb-0005
  # Pin bumped HTTPS to the seeded cache CA; absent CA selects direct HTTPS.
  if [ -s /etc/yuruna/yuruna-squid-ca.crt ]; then
    PROXY_CA=/etc/yuruna/yuruna-squid-ca.crt
  else
    echo "download-agent-service: cache at $CACHE_PROXY_IP but no CA at /etc/yuruna/yuruna-squid-ca.crt; HTTPS byte downloads fall back to direct." >&2
    PROXY_HTTPS=''
  fi
fi

# --- REGION: Environment file
echo ""
echo -e "\e[1;36m==== /etc/yuruna/download-agent-service.env ====\e[0m"
sudo mkdir -p /etc/yuruna
sudo tee /etc/yuruna/download-agent-service.env >/dev/null <<EOF
YURUNA_LANGUAGE=$SERVICE_LANGUAGE
YURUNA_ALLOW_PSEUDO_LOCALE=$SERVICE_ALLOW_PSEUDO_LOCALE
DOWNLOAD_AGENT_HTTP_ADDR=$HTTP_ADDR
DOWNLOAD_AGENT_AGGREGATOR_URL=$AGGREGATOR_URL
DOWNLOAD_AGENT_HOST_ID=$HOST_ID
DOWNLOAD_AGENT_PRESENCE_INTERVAL=$PRESENCE_INTERVAL
DOWNLOAD_AGENT_AUTH_TOKEN_FILE=$AUTH_TOKEN_FILE
DOWNLOAD_AGENT_POOL_DIR=$POOL_DIR
DOWNLOAD_AGENT_POOL_NETWORK_PATH=$POOL_NAS_UNC
DOWNLOAD_AGENT_STATE_DIR=$STATE_DIR
DOWNLOAD_AGENT_IMAGES_DIR=$IMAGES_DIR
DOWNLOAD_AGENT_IMAGES_NETWORK_PATH=$IMAGES_NAS_UNC
DOWNLOAD_AGENT_IMAGES_MODE=$IMAGES_MODE
DOWNLOAD_AGENT_SINGLE_DOWNLOAD_LIMIT=$SINGLE_DOWNLOAD_LIMIT
DOWNLOAD_AGENT_SCAN_INTERVAL=$SCAN_INTERVAL
DOWNLOAD_AGENT_FRESHNESS=$FRESHNESS
DOWNLOAD_AGENT_PREFETCH_LEAD=$PREFETCH_LEAD
DOWNLOAD_AGENT_AUTO_SEED=$AUTO_SEED
DOWNLOAD_AGENT_PROXY_HTTP=$PROXY_HTTP
DOWNLOAD_AGENT_PROXY_HTTPS=$PROXY_HTTPS
DOWNLOAD_AGENT_PROXY_CA=$PROXY_CA
DOWNLOAD_AGENT_ALLOWED_HOST_NAMES=$ALLOWED_HOST_NAMES
EOF
# See https://yuruna.link/4268e4cb-0005
# systemd reads this root-only environment before dropping to the service user.
sudo chmod 0600 /etc/yuruna/download-agent-service.env

# --- REGION: systemd unit
echo ""
echo -e "\e[1;36m==== /etc/systemd/system/download-agent-service.service ====\e[0m"
sudo tee /etc/systemd/system/download-agent-service.service >/dev/null <<EOF
# --- REGION: [Unit]
[Unit]
Description=Yuruna download agent
Documentation=https://yuruna.link/4268e4cb
# See https://yuruna.link/42e220c4-000f
# Order startup after network mounts without requiring them for offline operation.
After=network-online.target mnt-yuruna\x2dpool.mount mnt-yuruna\x2dimages.mount
Wants=network-online.target

# --- REGION: [Service]
[Service]
Type=simple
User=$SERVICE_USER
EnvironmentFile=/etc/yuruna/download-agent-service.env
ExecStart=/usr/local/bin/download-agent-service --http-addr=\${DOWNLOAD_AGENT_HTTP_ADDR} --aggregator-url=\${DOWNLOAD_AGENT_AGGREGATOR_URL} --host-id=\${DOWNLOAD_AGENT_HOST_ID} --presence-interval=\${DOWNLOAD_AGENT_PRESENCE_INTERVAL} --auth-token-file=\${DOWNLOAD_AGENT_AUTH_TOKEN_FILE} --pool-dir=\${DOWNLOAD_AGENT_POOL_DIR} --pool-network-path=\${DOWNLOAD_AGENT_POOL_NETWORK_PATH} --state-dir=\${DOWNLOAD_AGENT_STATE_DIR} --images-dir=\${DOWNLOAD_AGENT_IMAGES_DIR} --images-network-path=\${DOWNLOAD_AGENT_IMAGES_NETWORK_PATH} --images-mode=\${DOWNLOAD_AGENT_IMAGES_MODE} --single-download-limit=\${DOWNLOAD_AGENT_SINGLE_DOWNLOAD_LIMIT} --scan-interval=\${DOWNLOAD_AGENT_SCAN_INTERVAL} --freshness=\${DOWNLOAD_AGENT_FRESHNESS} --prefetch-lead=\${DOWNLOAD_AGENT_PREFETCH_LEAD} --auto-seed=\${DOWNLOAD_AGENT_AUTO_SEED} --proxy-http=\${DOWNLOAD_AGENT_PROXY_HTTP} --proxy-https=\${DOWNLOAD_AGENT_PROXY_HTTPS} --proxy-ca=\${DOWNLOAD_AGENT_PROXY_CA} --allowed-host-names=\${DOWNLOAD_AGENT_ALLOWED_HOST_NAMES} --language=\${YURUNA_LANGUAGE} --allow-pseudo-locale=\${YURUNA_ALLOW_PSEUDO_LOCALE}
Restart=on-failure
RestartSec=5
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true

# --- REGION: [Install]
[Install]
WantedBy=multi-user.target
EOF

# --- REGION: Start the service and wait for readiness
echo ""
echo -e "\e[1;36m==== download-agent-service.service start and enable ====\e[0m"
sudo systemctl daemon-reload
# Restart to pick up new storage paths after a late share mount.
sudo systemctl enable download-agent-service.service
sudo systemctl restart download-agent-service.service

if ! yuruna_service_wait_active download-agent-service.service 30 "http://127.0.0.1:${HTTP_ADDR##*:}/healthz"; then
  echo "download-agent-service.service failed to start:" >&2
  sudo journalctl -u download-agent-service.service --no-pager -n 40 >&2 || true
  exit 1
fi
ss -ltnp '( sport = :80 )' 2>/dev/null | sed -n '1,4p' || true

# --- REGION: Installation summary
echo "download-agent-service.service ready on $HTTP_ADDR (images=$IMAGES_DIR state=${STATE_DIR:-off})"
