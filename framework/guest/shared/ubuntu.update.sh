#!/bin/bash
# Version: 2026.12.18
# LICENSEURI https://yuruna.link/license
# Copyright (c) 2019-2026 by Alisson Sol et al.
# GUID: 422627df-cd08-4fa3-84f7-b73848bfdc46
# --- REGION: Initialize environment
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export NONINTERACTIVE=1

# --- REGION: Detect architecture
ARCH=$(uname -m)
echo "Detected architecture: $ARCH"
# See https://yuruna.link/42e220c4-0005
# Detect virtualization independently from CPU architecture.
echo "Detected virtualization: $(systemd-detect-virt 2>/dev/null || echo unknown)"
case "$ARCH" in
  x86_64)
    echo "Environment: x86_64/amd64"
    ;;
  aarch64)
    echo "Environment: aarch64/arm64"
    ;;
  *)
    echo "WARNING: Unsupported architecture: $ARCH"
    echo "This script supports x86_64/amd64 and aarch64/arm64."
    exit 1
    ;;
esac

# --- REGION: Load retry helpers
# See https://yuruna.link/4220a755-0003
. /usr/local/lib/yuruna/yuruna-retry.sh
# --- REGION: https://yuruna.link/4220a755-0005
# Re-asserted here because a baked retry lib may still carry a wall-clock bound.
export YURUNA_APT_STALL_TIMEOUT_SECONDS=0

# --- REGION: Bound package index fetches
# See https://yuruna.link/4220a755-0006
# Written per cycle rather than trusted from the autoinstall seed: 99- sorts
# after curtin's own drop-ins and none of these keys overlap its proxy one.
sudo tee /etc/apt/apt.conf.d/99yuruna-acquire >/dev/null <<'EOF'
Acquire::Retries "2";
Acquire::http::Timeout "30";
Acquire::https::Timeout "30";
Acquire::Languages "none";
EOF

# --- REGION: Re-read host coordinates per use
# See https://yuruna.link/4220a755-004d
if ! command -v yuruna_host_env >/dev/null 2>&1; then
# --- REGION: yuruna_host_env
yuruna_host_env() {
    [ -r /etc/yuruna/host.env ] || return 1
    # shellcheck disable=SC1091
    . /etc/yuruna/host.env
    [ -n "${YURUNA_HOST_SERVICE_IP:-}" ] && [ -n "${YURUNA_HOST_SERVICE_PORT:-}" ]
}

# --- REGION: yuruna_host_relocate
# Force one refresh after a failed fetch instead of retrying stale coordinates.
yuruna_host_relocate() {
    [ -x /usr/local/lib/yuruna/yuruna-host-locate.sh ] || return 1
    # --- REGION: https://yuruna.link/42e220c4-000d
    /usr/local/lib/yuruna/yuruna-host-locate.sh >/dev/null || return 1
    yuruna_host_env
}
fi

if ! command -v yuruna_host_livecheck >/dev/null 2>&1; then
# --- REGION: yuruna_host_livecheck
# Match the retry library's four spaced host probes and bypass proxies on the LAN.
yuruna_host_livecheck() {
    local livecheck_url="http://${YURUNA_HOST_SERVICE_IP:-}:${YURUNA_HOST_SERVICE_PORT:-}/livecheck"
    local rounds=4 gap=3 round=1
    while [ "$round" -le "$rounds" ]; do
        if wget --no-proxy --tries=1 --timeout=2 -qO /dev/null "$livecheck_url" 2>/dev/null; then
            if [ "$round" -gt 1 ]; then
                echo "yuruna: host service answered on probe ${round}/${rounds} at ${YURUNA_HOST_SERVICE_IP:-}:${YURUNA_HOST_SERVICE_PORT:-}"
            fi
            return 0
        fi
        if [ "$round" -lt "$rounds" ]; then sleep "$gap"; fi
        round=$((round + 1))
    done
    return 1
}
fi

if ! command -v yuruna_fetch_archive >/dev/null 2>&1; then
# --- REGION: yuruna_fetch_archive
# Keep archive verification available when the guest's retry library lacks it.
yuruna_fetch_archive() {
    local url="$1" destination="$2" commit="${3:-}" expected="${4:-}" archive actual rc=1
    if [ -z "$commit" ] || [ -z "$expected" ]; then
        if command -v wget >/dev/null 2>&1; then
            wget --no-proxy --timeout=30 --tries=2 -qO- "$url" | tar -xz -C "$destination"
        else
            curl -fsSL --noproxy '*' --connect-timeout 30 --speed-limit 1024 --speed-time 60 "$url" | tar -xz -C "$destination"
        fi
        return
    fi
    archive=$(mktemp) || return 1
    if command -v wget >/dev/null 2>&1; then
        wget --no-proxy --timeout=30 --tries=2 -qO "$archive" "$url?commit=$commit" || { rm -f "$archive"; return 1; }
    else
        curl -fsSL --noproxy '*' --connect-timeout 30 --speed-limit 1024 --speed-time 60 -o "$archive" "$url?commit=$commit" || { rm -f "$archive"; return 1; }
    fi
    if command -v sha256sum >/dev/null 2>&1; then actual=$(sha256sum "$archive"); else actual=$(shasum -a 256 "$archive"); fi
    if [ "${actual%% *}" = "$expected" ]; then
        tar -xzf "$archive" -C "$destination" && rc=0
    else
        echo "yuruna: the archive at $url for commit $commit does not match the digest the host sent; not unpacked."
    fi
    rm -f "$archive"
    return "$rc"
}
fi

# --- REGION: Recover the proxy CA
# See https://yuruna.link/4220a755-0015
yuruna_ca_selfheal || true

# --- REGION: Ensure PowerShell is installed
# See https://yuruna.link/42d69dfa-0036
echo ""
echo -e "\e[1;36m==== Ensure PowerShell is installed ====\e[0m"
if ! command -v pwsh >/dev/null 2>&1; then
  apt_retry sudo apt-get install -y curl tar gzip

  if ! command -v yuruna_install_pwsh_tarball >/dev/null 2>&1; then
    # --- REGION: yuruna_install_pwsh_tarball
    # See https://yuruna.link/42d69dfa-0036
    # Preserve the checksum gate when the baked retry library lacks this helper.
    # The label, name and body match the function in framework/automation/yuruna-retry.sh.
    yuruna_install_pwsh_tarball() (
        local arch="$1" ps_arch tag version package url want got
        case "$arch" in x86_64) ps_arch=x64;; aarch64) ps_arch=arm64;; *) return 1;; esac
        local work
        work="$(mktemp -d /tmp/yuruna-pwsh.XXXXXX)" || return 1
        trap 'rm -rf "$work"' EXIT
        tag="$(curl_retry -fsSLI -o /dev/null -w '%{url_effective}' https://github.com/PowerShell/PowerShell/releases/latest)" || return 1
        tag="${tag##*/}"
        [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Invalid PowerShell release tag" >&2; return 1; }
        version="${tag#v}"; package="powershell-${version}-linux-${ps_arch}.tar.gz"
        url="https://github.com/PowerShell/PowerShell/releases/download/${tag}/${package}${YurunaCacheContent:+?nocache=${YurunaCacheContent}}"
        curl_retry -fsSL -o "$work/package.tar.gz" "$url" || return 1
        curl_retry -fsSL -o "$work/hashes.sha256" "https://github.com/PowerShell/PowerShell/releases/download/${tag}/hashes.sha256" || return 1
        local bom
        bom="$(od -An -tx1 -N2 "$work/hashes.sha256" | tr -d ' \n')"
        if [ "$bom" = fffe ] || [ "$bom" = feff ]; then
            iconv -f UTF-16 -t UTF-8 "$work/hashes.sha256" | tr -d '\r' > "$work/hashes.norm" || return 1
        else tr -d '\r' < "$work/hashes.sha256" > "$work/hashes.norm"; fi
        want="$(LC_ALL=C awk -v p="$package" '$2==p || $2=="*"p {print $1;exit}' "$work/hashes.norm")"
        got="$(sha256sum "$work/package.tar.gz" | awk '{print $1}')"
        [[ "$want" =~ ^[0-9a-fA-F]{64}$ ]] && [ "${want,,}" = "$got" ] || { echo "PowerShell checksum missing or mismatched" >&2; return 1; }
        sudo mkdir -p /opt/microsoft/powershell/7 || return 1
        sudo tar zxf "$work/package.tar.gz" -C /opt/microsoft/powershell/7 || return 1
        sudo chmod +x /opt/microsoft/powershell/7/pwsh || return 1
        sudo ln -sf /opt/microsoft/powershell/7/pwsh /usr/bin/pwsh
    )
  fi
  yuruna_install_pwsh_tarball "$ARCH"
fi
pwsh --version

# --- REGION: Install powershell-yaml module
# See https://yuruna.link/42d69dfa-0038
PWSH_YAML_LOG=/var/log/yuruna/pwsh-yaml-install.log
sudo install -d -m 0755 -o "$USER" -g "$USER" /var/log/yuruna
echo ""
echo -e "\e[1;36m==== Install powershell-yaml module ====\e[0m"

pwsh_retry "$PWSH_YAML_LOG" <<'PSEOF'
$ErrorActionPreference = 'Stop'
# --- REGION: Import-YurunaYamlModule
function Import-YurunaYamlModule {
    <#
    .SYNOPSIS
        Import powershell-yaml and verify that nested workload values retain their types.
    #>
    $module = Import-Module powershell-yaml -Force -PassThru -ErrorAction Stop
    $parsed = ConvertFrom-Yaml @'
service:
  enabled: true
  attempts: 3
  tags:
    - first
    - second
'@
    # A command name alone does not prove the parser preserves workload types.
    if ($parsed -isnot [System.Collections.IDictionary] -or
        $parsed.service -isnot [System.Collections.IDictionary] -or
        $parsed.service.enabled -isnot [bool] -or -not $parsed.service.enabled -or
        ($parsed.service.attempts -isnot [int] -and $parsed.service.attempts -isnot [long]) -or
        $parsed.service.attempts -ne 3 -or
        @($parsed.service.tags).Count -ne 2 -or
        $parsed.service.tags[0] -cne 'first' -or $parsed.service.tags[1] -cne 'second') {
        throw 'powershell-yaml did not preserve nested mappings, booleans, integers and sequences'
    }
    if (-not (Get-Module -ListAvailable -Name powershell-yaml)) {
        throw 'powershell-yaml not available after import'
    }
    return $module
}

try {
    $module = Import-YurunaYamlModule
    "powershell-yaml already functional ($($module.Version))"
    "OK"
    exit 0
} catch {
    "INITIAL SMOKE ERROR: $($_.Exception.Message)"
    Remove-Module powershell-yaml -Force -ErrorAction SilentlyContinue
}

# Repository diagnostics are needed only when the installed parser needs repair.
"===== {0} pre-flight (static) =====" -f ([DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ"))
"PowerShell : $($PSVersionTable.PSVersion)"
""
"--- Get-PSRepository ---"
try { Get-PSRepository -ErrorAction Stop | Format-List Name,SourceLocation,InstallationPolicy,Trusted | Out-String } catch { "ERROR: $($_.Exception.Message)" }
"--- Get-PackageProvider -ListAvailable ---"
try { Get-PackageProvider -ListAvailable -ErrorAction Stop | Select-Object Name,Version | Format-Table -AutoSize | Out-String } catch { "ERROR: $($_.Exception.Message)" }
"--- PowerShellGet + PSResourceGet (available) ---"
try { Get-Module PowerShellGet, Microsoft.PowerShell.PSResourceGet -ListAvailable | Select-Object Name,Version | Format-Table -AutoSize | Out-String } catch { "ERROR: $($_.Exception.Message)" }
"--- per-attempt probe @ {0} ---" -f ([DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ"))
# [System.Net.Dns] rather than Resolve-DnsName: that cmdlet lives in the
# Windows-only DnsClient module, so on Linux it can only ever error.
try { "DNS: {0}" -f (([System.Net.Dns]::GetHostAddresses('www.powershellgallery.com') | Select-Object -First 3 | ForEach-Object { $_.IPAddressToString }) -join ' ') } catch { "DNS ERROR: $($_.Exception.Message)" }
# GET, not HEAD: the gallery answers HEAD with 405 Method Not Allowed, so a
# HEAD probe reads as an outage on every healthy run.
try {
    $probe = Invoke-WebRequest -UseBasicParsing -Method Get -Uri 'https://www.powershellgallery.com/api/v2/' -TimeoutSec 10
    "GET api/v2 status: {0}" -f $probe.StatusCode
} catch { "PROBE ERROR: $($_.Exception.Message)" }

"--- Install-Module powershell-yaml (Verbose) ---"
try {
    Install-Module -Name powershell-yaml -Scope AllUsers -Force -Verbose 4>&1
} catch {
    "INSTALL ERROR: $($_.Exception.Message)"
}

"--- Import + ConvertFrom-Yaml smoke ---"
# --- REGION: https://yuruna.link/42e220c4-000d
try {
    Remove-Module powershell-yaml -Force -ErrorAction SilentlyContinue
    $module = Import-YurunaYamlModule
} catch {
    "SMOKE ERROR: $($_.Exception.Message)"
    exit 1
}
"OK"
PSEOF

# --- REGION: Early yuruna framework extraction
# See https://yuruna.link/42d69dfa-0037
echo ""
echo -e "\e[1;36m==== Early yuruna framework extraction ====\e[0m"
REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)
if [ -r /etc/yuruna/host.env ]; then
  # shellcheck disable=SC1091
  . /etc/yuruna/host.env
fi
if yuruna_host_env && [ ! -d "$REAL_HOME/yuruna" ]; then
  TARBALL_URL="http://${YURUNA_HOST_SERVICE_IP}:${YURUNA_HOST_SERVICE_PORT}/yuruna-archive.tar.gz"
  if yuruna_host_livecheck; then
    mkdir -p "$REAL_HOME/yuruna"
    # --- REGION: https://yuruna.link/42e220c4-000e
    if yuruna_fetch_archive "$TARBALL_URL" "$REAL_HOME/yuruna" "${E_ARCHIVE_COMMIT:-}" "${E_ARCHIVE_SHA:-}" && [ -f "$REAL_HOME/yuruna/VERSION" ] && [ -s "$REAL_HOME/yuruna/VERSION" ]; then
      sudo chown -R "$REAL_USER:$REAL_USER" "$REAL_HOME/yuruna" 2>/dev/null || true
      echo -e "\e[1;32m---- Yuruna framework available at $REAL_HOME/yuruna (early extract). ----\e[0m"
    else
      rm -rf "$REAL_HOME/yuruna"
      echo "yuruna: early tarball fetch failed -- will retry after apt phase."
    fi
  else
    echo "yuruna: host service livecheck failed -- skipping early extract."
  fi
fi

# --- REGION: Disable services that may suspend the machine
echo "TESTHACK: Disabling services that may suspend the machine."
sudo systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target

# --- REGION: Disable update notifier popups
echo "TESTHACK: Disabling update notifier popups that steal focus from the Terminal during tests."
sudo sed -i 's/^Prompt=.*/Prompt=never/' /etc/update-manager/release-upgrades 2>/dev/null || true
sudo tee /etc/apt/apt.conf.d/10periodic >/dev/null <<'EOF'
APT::Periodic::Update-Package-Lists "0";
APT::Periodic::Download-Upgradeable-Packages "0";
APT::Periodic::AutocleanInterval "0";
APT::Periodic::Unattended-Upgrade "0";
EOF

# --- REGION: Update system packages
# See https://yuruna.link/4220a755-0006
echo ""
echo -e "\e[1;36m==== Update system packages ====\e[0m"
# Index fetches can be bounded safely because they do not run dpkg.
export YURUNA_APT_STALL_TIMEOUT_SECONDS="${YURUNA_RETRY_LIB_SAFE_STALL:+300}"
export YURUNA_RETRY_MAX_ATTEMPTS=2
apt_retry sudo apt-get update;
# See https://yuruna.link/4220a755-0005
# Package transactions stay unbounded and use the retry library default attempt count.
export YURUNA_APT_STALL_TIMEOUT_SECONDS=0
unset YURUNA_RETRY_MAX_ATTEMPTS
# dist-upgrade is a superset of upgrade; running both repeats resolver work.
apt_retry sudo apt-get -o APT::Get::Always-Include-Phased-Updates=true dist-upgrade -y;
apt_retry sudo apt-get autoclean -y;
apt_retry sudo apt-get autoremove -y;

# --- REGION: Disable unattended-upgrades' shutdown-time run
# See https://yuruna.link/42e220c4-0018
# Stop the independent shutdown check while package diagnostics remain available.
if systemctl list-unit-files unattended-upgrades.service >/dev/null 2>&1; then
  sudo systemctl disable --now unattended-upgrades.service || true;
fi
# Split the process pattern so a literal bash -c payload cannot match itself.
__ua_pattern_head='unattended-upgrade'
__ua_pattern_tail='-shutdown'
sudo pkill -f "${__ua_pattern_head}${__ua_pattern_tail}" >/dev/null 2>&1 || true;

# --- REGION: Remove orphaned packages
# Resolute has no deborphan candidate; madison distinguishes availability
# because apt-cache show and policy can succeed for un-installable packages.
if [ -n "$(apt-cache madison deborphan 2>/dev/null)" ]; then
  apt_retry sudo apt-get install deborphan -y;
  orphan_output=$(sudo deborphan)
  if [ -n "$orphan_output" ]; then
    mapfile -t orphans <<< "$orphan_output"
    apt_retry sudo apt-get -y remove --purge "${orphans[@]}"
  fi
  orphan_output=$(sudo deborphan --guess-data)
  if [ -n "$orphan_output" ]; then
    mapfile -t orphans <<< "$orphan_output"
    apt_retry sudo apt-get -y remove --purge "${orphans[@]}"
  fi
fi

# --- REGION: Ensure Git is installed
echo ""
echo -e "\e[1;36m==== Ensure Git is installed ====\e[0m"
if ! command -v git >/dev/null 2>&1; then
  apt_retry sudo apt-get install -y git
fi
git --version

# --- REGION: Resolve framework and project URLs
# See https://yuruna.link/42fa6f45-000c
echo -e "\e[1;32m==== Resolve framework and project URLs ====\e[0m"
# --- REGION: yuruna_read_repository_urls
# With a guest-channel key, verify both URLs before setting either one.
# The same function must run under Bash 3.2 on macOS.
yuruna_read_repository_urls() {
    local key_file key='' nonce='' CFG_URL answer verdict program tab=$'\t'
    key_file="${YURUNA_GUEST_CHANNEL_KEY_FILE:-/etc/yuruna/guest-channel.key}"
    if [ -r "$key_file" ]; then
        key="$(head -n 1 "$key_file" 2>/dev/null | tr -d '[:space:]')"
    fi
    CFG_URL="http://${YURUNA_HOST_SERVICE_IP:-}:${YURUNA_HOST_SERVICE_PORT:-}/control/test-config"
    if [[ "$key" =~ ^[0-9a-f]{64}$ ]]; then
        nonce="$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')"
        [[ "$nonce" =~ ^[0-9a-f]{32}$ ]] || return 1
        CFG_URL="${CFG_URL}?nonce=${nonce}"
    else
        key_file=''
    fi
    if command -v wget >/dev/null 2>&1; then
        answer="$(wget --no-proxy --no-cache --tries=1 --timeout=5 -qO- "$CFG_URL" 2>/dev/null)" || return 1
    else
        answer="$(curl -fsS --noproxy '*' --max-time 5 "$CFG_URL" 2>/dev/null)" || return 1
    fi
    # The key is read from its file, never passed on a command line. An answer
    # is printed as "<framework URL><tab><project URL>"; a refusal prints its
    # reason and exits 1.
    IFS= read -r -d '' program <<'YURUNA_TEST_CONFIG' || true
import hashlib, hmac, json, re, sys
key_file, nonce, host_id = sys.argv[1:4]

def refuse(reason):
    print(reason)
    sys.exit(1)

def shown(value):
    return re.sub("[^A-Za-z0-9_-]", "", value)

try:
    answer = json.loads(sys.stdin.buffer.read())
except ValueError:
    answer = None
if not isinstance(answer, dict):
    refuse("answered with no configuration")
repositories = answer.get("repositories")
if not isinstance(repositories, dict):
    repositories = {}
urls = [repositories.get(name) for name in ("frameworkUrl", "projectUrl")]
urls = [url if isinstance(url, str) else "" for url in urls]
if key_file:
    with open(key_file, encoding="ascii") as handle:
        key = handle.readline().strip()
    channel = answer.get("guestChannel")
    if not isinstance(channel, dict):
        channel = {}
    answer_host, proof = channel.get("hostID"), channel.get("proof")
    if not isinstance(answer_host, str) or not isinstance(proof, str) or not re.fullmatch("[0-9a-f]{64}", proof):
        refuse("answered without proving this host's guest-channel key")
    if host_id and answer_host != host_id:
        refuse("speaks for host '%s', not this guest's host '%s'" % (shown(answer_host), shown(host_id)))
    message = "\n".join(["yuruna-test-config/1", answer_host, nonce] + urls)
    expected = hmac.new(key.encode("ascii"), message.encode("utf-8"), hashlib.sha256).hexdigest()
    if not hmac.compare_digest(expected, proof):
        refuse("did not prove this host's guest-channel key")
if any(mark in url for url in urls for mark in "\t\r\n"):
    refuse("answered a clone URL with a tab or line break")
print("\t".join(urls))
YURUNA_TEST_CONFIG
    if ! verdict="$(printf '%s' "$answer" | python3 -c "$program" "$key_file" "$nonce" "${YURUNA_HOST_ID:-}" 2>/dev/null)"; then
        echo "yuruna: /control/test-config at ${YURUNA_HOST_SERVICE_IP:-}:${YURUNA_HOST_SERVICE_PORT:-} ${verdict:-could not be checked}; using the clone URLs seeded in host.env when available."
        return 1
    fi
    FRAMEWORK_URL=${verdict%%"$tab"*}
    PROJECT_URL=${verdict#*"$tab"}
}
FRAMEWORK_URL=""
PROJECT_URL=""
if [ -r /etc/yuruna/host.env ]; then
  # shellcheck disable=SC1091
  . /etc/yuruna/host.env
fi
if yuruna_host_env; then
  yuruna_read_repository_urls || true
fi

# --- REGION: Use seeded repository URLs
# See https://yuruna.link/42e220c4-000d
# Fall back to host.env when the host is unreachable or its answer fails verification.
: "${FRAMEWORK_URL:=${YURUNA_FRAMEWORK_URL:-}}"
: "${PROJECT_URL:=${YURUNA_PROJECT_URL:-}}"

# --- REGION: Keep git non-interactive
# See https://yuruna.link/4220a755-004f
export GIT_TERMINAL_PROMPT=0
if [ -x /usr/local/lib/yuruna/git-askpass.sh ]; then
    export GIT_ASKPASS=/usr/local/lib/yuruna/git-askpass.sh
fi

# --- REGION: Materialize the yuruna framework and project repos
# See https://yuruna.link/4220a755-004d
# See https://yuruna.link/42e220c4-000e
if command -v yuruna_materialize_repositories >/dev/null 2>&1 \
   && command -v yuruna_materialize_framework_pin >/dev/null 2>&1; then
  yuruna_materialize_repositories "$REAL_HOME" "$REAL_USER" "$FRAMEWORK_URL" "$PROJECT_URL"
else
# --- REGION: yuruna_materialize_framework_pin
# See https://yuruna.link/42e220c4-000e
yuruna_materialize_framework_pin() {
    local destination="$1" repository="$2" revision="$3" mirror_ip="${4:-}" mirror_url=''
    [[ "$repository" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] \
        && [[ "$revision" =~ ^[[:xdigit:]]{40}$ ]] || return 1
    command -v python3 >/dev/null 2>&1 || { echo 'yuruna: Python 3 is required for bounded pinned Git materialization' >&2; return 1; }
    if [[ "$mirror_ip" =~ ^[A-Za-z0-9.-]+$ ]]; then
        if command -v wget >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
            if timeout --kill-after=1 2 wget --no-config --no-proxy --max-redirect=0 --tries=1 --timeout=2 -qO /dev/null \
                "http://${mirror_ip}/git-mirror/status.json" 2>/dev/null; then mirror_url="http://${mirror_ip}/git/${repository}.git"; fi
        elif curl -q --noproxy '*' --max-time 2 --max-redirs 0 -fsS -o /dev/null \
            "http://${mirror_ip}/git-mirror/status.json" 2>/dev/null; then mirror_url="http://${mirror_ip}/git/${repository}.git"; fi
    fi
    python3 - "$destination" "$repository" "$revision" "$mirror_url" <<'YURUNA_PINNED_GIT'
import os
import pathlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time

destination, repository, revision, mirror = sys.argv[1:]
revision = revision.lower()
origin = "https://github.com/" + repository + ".git"
if os.path.lexists(destination):
    print("yuruna: pinned materialization refuses to replace existing content", file=sys.stderr)
    sys.exit(1)
sources = ([(mirror, "lan-mirror")] if mirror else []) + [(origin, "github")]

def cancel(signum, _frame):
    raise SystemExit(128 + signum)

signal.signal(signal.SIGTERM, cancel)
signal.signal(signal.SIGINT, cancel)
for url, source in sources:
    stage = tempfile.mkdtemp(prefix=".yuruna-pin.", dir=os.path.dirname(destination))
    deadline = time.monotonic() + 120
    environment = os.environ.copy()
    environment["GIT_TERMINAL_PROMPT"] = "0"
    if source == "lan-mirror":
        # A LAN reader must never receive an inherited GitHub credential, proxy,
        # URL rewrite, extra header, netrc or per-user Git configuration.
        for key in list(environment):
            if key.startswith("GIT_") or key in ("GH_TOKEN", "GITHUB_TOKEN", "SSH_ASKPASS") or key.lower().endswith("_proxy"):
                environment.pop(key)
        private_home = os.path.join(stage, ".empty-home")
        os.mkdir(private_home)
        environment.update(HOME=private_home, XDG_CONFIG_HOME=private_home,
                           GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null",
                           GIT_CONFIG_SYSTEM="/dev/null", GIT_TERMINAL_PROMPT="0")
    options = ["git", "-c", "http.lowSpeedLimit=1024", "-c", "http.lowSpeedTime=60"]
    if source == "lan-mirror":
        options += ["-c", "http.proxy=", "-c", "http.extraHeader=", "-c", "credential.helper=",
                    "-c", "core.askPass=", "-c", "http.followRedirects=false"]

    def run(*arguments, capture=False):
        process = subprocess.Popen(options + list(arguments), env=environment,
                                   stdin=subprocess.DEVNULL, stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
                                   stderr=subprocess.DEVNULL, start_new_session=True)
        try:
            output, _ = process.communicate(timeout=max(0.01, deadline - time.monotonic()))
        except BaseException:
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            try:
                process.communicate(timeout=2)
            except subprocess.TimeoutExpired:
                pass
            # Git can exit on TERM while a credential or transport child
            # ignores it. The group still needs its unconditional backstop.
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.communicate()
            raise
        if process.returncode:
            raise RuntimeError("Git command failed")
        return output.decode("ascii").strip() if capture else ""

    try:
        run("init", "-q", stage)
        run("-C", stage, "fetch", "--no-tags", "--depth=1", url, revision)
        run("-C", stage, "checkout", "--detach", "FETCH_HEAD")
        if run("-C", stage, "rev-parse", "HEAD", capture=True) != revision:
            raise RuntimeError("selected commit did not match HEAD")
        version = pathlib.Path(stage, "VERSION")
        if not version.is_file() or version.stat().st_size == 0:
            raise RuntimeError("framework VERSION is absent or empty")
        for name in (".git", ".empty-home", "dev-only", "docs"):
            path = pathlib.Path(stage, name)
            if path.is_dir() and not path.is_symlink():
                shutil.rmtree(path)
            elif path.exists() or path.is_symlink():
                path.unlink()
        pathlib.Path(stage, ".yuruna-revision").write_text(revision + "\n", encoding="ascii")
        pathlib.Path(stage, ".yuruna-origin").write_text(origin + "\n", encoding="ascii")
        # Another installer winning this destination is never permission to
        # replace it. Rename only after all checks and exclusions have finished.
        if os.path.lexists(destination):
            raise RuntimeError("destination appeared during materialization")
        os.rename(stage, destination)
        print("yuruna: framework source=" + source + " commit=" + revision)
        sys.exit(0)
    except (OSError, RuntimeError, subprocess.TimeoutExpired) as error:
        print("yuruna: pinned " + source + " materialization failed (" + str(error) + ")", file=sys.stderr)
    finally:
        if os.path.isdir(stage):
            shutil.rmtree(stage)
sys.exit(1)
YURUNA_PINNED_GIT
}

# --- REGION: yuruna_materialize_repositories
yuruna_materialize_repositories() {
    local REAL_HOME="$1" REAL_USER="$2" FRAMEWORK_URL="$3" PROJECT_URL="$4"
# --- REGION: Fetch the framework
if [ ! -d "$REAL_HOME/yuruna" ]; then
  HOST_OK=false
  # See https://yuruna.link/42e220c4-000d
  for host_attempt in 1 2; do
    if [ "$host_attempt" -eq 2 ]; then
      if ! yuruna_host_relocate; then
        echo "yuruna: host coordinates could not be refreshed - the pool directory has no live address for this host."
        break
      fi
      echo "yuruna: host coordinates refreshed; retrying the tarball fetch."
    else
      yuruna_host_env || break
    fi
    TARBALL_URL="http://${YURUNA_HOST_SERVICE_IP}:${YURUNA_HOST_SERVICE_PORT}/yuruna-archive.tar.gz"
    if yuruna_host_livecheck; then
      echo "yuruna: fetching committed tarball from $TARBALL_URL"
      mkdir -p "$REAL_HOME/yuruna"
      if yuruna_fetch_archive "$TARBALL_URL" "$REAL_HOME/yuruna" "${E_ARCHIVE_COMMIT:-}" "${E_ARCHIVE_SHA:-}" && [ -f "$REAL_HOME/yuruna/VERSION" ] && [ -s "$REAL_HOME/yuruna/VERSION" ]; then
        HOST_OK=true
        break
      else
        echo "yuruna: tarball fetch/extract failed - falling back to git clone"
        rm -rf "$REAL_HOME/yuruna"
      fi
    fi
  done
  if [ "$HOST_OK" = "false" ]; then
    local framework_repository="${E_FB_REPO:-${EXEC_FALLBACK_REPO:-${YURUNA_GITHUB_REPO:-}}}"
    local framework_revision="${E_FB_REF:-${EXEC_FALLBACK_REF:-${YURUNA_GITHUB_REF:-}}}"
    if [ -n "$framework_repository" ] || [ -n "$framework_revision" ]; then
      if ! yuruna_materialize_framework_pin "$REAL_HOME/yuruna" "$framework_repository" "$framework_revision" "${YURUNA_CACHING_PROXY_SERVICE_IP:-}"; then
        echo 'yuruna: pinned framework unavailable; refusing an unpinned clone' >&2
        exit 1
      fi
    else
    echo 'yuruna: legacy framework fallback is unpinned (no immutable invocation identity)'
    if [ -z "$FRAMEWORK_URL" ]; then
      echo "yuruna: repositories.frameworkUrl missing from test.config.yml - cannot clone framework" >&2
      exit 1
    fi
    for attempt in 1 2 3; do
      git -c http.lowSpeedLimit=1024 -c http.lowSpeedTime=60 clone "$FRAMEWORK_URL" "$REAL_HOME/yuruna" && [ -f "$REAL_HOME/yuruna/VERSION" ] && [ -s "$REAL_HOME/yuruna/VERSION" ] && break
      echo "git clone attempt $attempt failed"
      rm -rf "$REAL_HOME/yuruna"
      [ $attempt -lt 3 ] && sleep 60
    done
    if [ ! -f "$REAL_HOME/yuruna/VERSION" ] || [ ! -s "$REAL_HOME/yuruna/VERSION" ]; then
      echo "git clone failed after 3 attempts" >&2
      exit 1
    fi
    fi
  fi
fi

# --- REGION: Fetch the project
if [ ! -d "$REAL_HOME/yuruna/data/work/project" ]; then
  PROJECT_HOST_OK=false
  # See https://yuruna.link/42e220c4-000d
  for project_attempt in 1 2; do
    if [ "$project_attempt" -eq 2 ]; then
      if ! yuruna_host_relocate; then
        echo "yuruna: host coordinates could not be refreshed - the pool directory has no live address for this host."
        break
      fi
      echo "yuruna: host coordinates refreshed; retrying the project tarball fetch."
    else
      yuruna_host_env || break
    fi
    PROJECT_TARBALL_URL="http://${YURUNA_HOST_SERVICE_IP}:${YURUNA_HOST_SERVICE_PORT}/yuruna-project-archive.tar.gz"
    if ! yuruna_host_livecheck; then
      echo "yuruna: host service did not answer at ${YURUNA_HOST_SERVICE_IP}:${YURUNA_HOST_SERVICE_PORT}"
      continue
    fi
    echo "yuruna: trying project tarball at $PROJECT_TARBALL_URL"
    mkdir -p "$REAL_HOME/yuruna/data/work/project"
    if yuruna_fetch_archive "$PROJECT_TARBALL_URL" "$REAL_HOME/yuruna/data/work/project" \
         "${E_PROJECT_ARCHIVE_COMMIT:-}" "${E_PROJECT_ARCHIVE_SHA:-}" 2>/dev/null \
         && [ -n "$(ls -A "$REAL_HOME/yuruna/data/work/project" 2>/dev/null)" ]; then
      PROJECT_HOST_OK=true
      break
    else
      echo "yuruna: project tarball not served (or empty) - falling back to git clone"
      rm -rf "$REAL_HOME/yuruna/data/work/project"
    fi
  done
  if [ "$PROJECT_HOST_OK" = "false" ] && [ -n "$PROJECT_URL" ]; then
    for attempt in 1 2 3; do
      git -c http.lowSpeedLimit=1024 -c http.lowSpeedTime=60 clone "$PROJECT_URL" "$REAL_HOME/yuruna/data/work/project" && break
      echo "project git clone attempt $attempt failed"
      rm -rf "$REAL_HOME/yuruna/data/work/project"
      [ $attempt -lt 3 ] && sleep 60
    done
    if [ ! -d "$REAL_HOME/yuruna/data/work/project" ]; then
      echo "project git clone failed after 3 attempts" >&2
      exit 1
    fi
  fi
fi

# --- REGION: Restore operator file ownership
# Tarball extraction and any sudo'd cleanup may have left root-owned files.
sudo chown -R "$REAL_USER:$REAL_USER" "$REAL_HOME/yuruna" 2>/dev/null || true

}
  yuruna_materialize_repositories "$REAL_HOME" "$REAL_USER" "$FRAMEWORK_URL" "$PROJECT_URL"
fi

# --- REGION: Wait for network convergence
# See https://yuruna.link/4220a755-0014
# Give guest networking time to settle before the first host SSH connection.
echo ""
echo -e "\e[1;36m==== Wait for network convergence ====\e[0m"
if command -v yuruna_wait_network >/dev/null 2>&1; then
  yuruna_wait_network
else
  if systemctl is-active --quiet NetworkManager && command -v nm-online >/dev/null 2>&1; then
    nm-online -q -t 30 || echo "WARNING: nm-online did not report 'online' within 30s; continuing."
  elif systemctl is-active --quiet systemd-networkd; then
    # See https://yuruna.link/4220a755-0014
    # Resolve the non-PATH wait tool; --any waits for the single guest NIC.
    networkd_wait=""
    for cand in /usr/lib/systemd/systemd-networkd-wait-online /lib/systemd/systemd-networkd-wait-online; do
      if [ -x "$cand" ]; then
        networkd_wait="$cand"
        break
      fi
    done
    if [ -n "$networkd_wait" ]; then
      "$networkd_wait" --any --timeout=30 || echo "WARNING: systemd-networkd-wait-online did not report 'online' within 30s; continuing."
    else
      echo "WARNING: systemd-networkd active but systemd-networkd-wait-online not found; continuing."
    fi
  else
    echo "WARNING: no active NetworkManager/systemd-networkd to wait on; continuing."
  fi
fi

# --- REGION: Completion
# See https://yuruna.link/42e220c4-000e
echo -e "\e[1;32m==== Network ready. ====\e[0m"
