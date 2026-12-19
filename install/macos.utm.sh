#!/bin/bash
# Version: 2026.12.18
# LICENSEURI https://yuruna.link/license
# Copyright (c) 2019-2026 by Alisson Sol et al.
# GUID: 42f9c4ac-c6ad-4def-81e6-8822c5a6abdb
# Install Yuruna on a macOS host with UTM.
# See https://yuruna.link/429fb30b
# One-liner: /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/macos.utm.sh)"

set -euo pipefail

YURUNA_REPO_PUBLIC="https://github.com/alissonsol/yuruna.git"
YURUNA_REPO_PRIVATE="https://github.com/alissonsol/yurunadev.git"
YURUNA_REPO="${YURUNA_REPO:-$YURUNA_REPO_PUBLIC}"
# --- REGION: https://yuruna.link/429fb30b-0008
YURUNA_BRANCH_EXPLICIT=0
[[ -n "${YURUNA_BRANCH:-}" ]] && YURUNA_BRANCH_EXPLICIT=1
YURUNA_BRANCH="${YURUNA_BRANCH:-main}"
# --- REGION: https://yuruna.link/429fb30b-0006
PIN_VERSION="${PIN_VERSION:-0}"
for _yuruna_arg in "$@"; do
  [[ "$_yuruna_arg" == "--pin-version" ]] && PIN_VERSION=1
done
YURUNA_DIR="${YURUNA_DIR:-$HOME/git/yuruna}"

# --- REGION: Unattended mode
# For an update of a macOS host, the controller uses --unattended.
# The host must have a Yuruna checkout, PowerShell, Homebrew, UTM, the
# Command Line Tools and permission to use sudo without a password.
# If a runner is active, the installer stops.
# The installer reads no standard input and shows no prompts.
# It runs no Git commands and stops no services, VMs or UTM.
# It keeps the status directory, recovery capsule, baseline and host settings.
#
# Before the controller starts the installer, it reads the protocol marker.
# A previous installer can ignore --unattended and show prompts.
# The installer records --request-id and --attempt in the result.
# The controller uses these values to identify the installation attempt.
# shellcheck disable=SC2034 # read from this file's text by the install step
YURUNA_UNATTENDED_PROTOCOL_VERSION=1
YURUNA_UNATTENDED=0
YURUNA_REQUEST_ID=""
YURUNA_REQUEST_ATTEMPT=""
YURUNA_RESULT_REASON=""
_yuruna_expect=""
for _yuruna_arg in "$@"; do
  case "$_yuruna_expect" in
    request-id) [[ "$_yuruna_arg" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] && YURUNA_REQUEST_ID="$_yuruna_arg"; _yuruna_expect=""; continue ;;
    attempt) [[ "$_yuruna_arg" =~ ^[1-9][0-9]{0,3}$ ]] && YURUNA_REQUEST_ATTEMPT="$_yuruna_arg"; _yuruna_expect=""; continue ;;
  esac
  case "$_yuruna_arg" in
    --unattended) YURUNA_UNATTENDED=1 ;;
    --request-id) _yuruna_expect=request-id ;;
    --attempt) _yuruna_expect=attempt ;;
  esac
done
if (( YURUNA_UNATTENDED )); then exec </dev/null; fi

# --- REGION: All-users mode
# For an attended installation, the installer uses sudo for the host
# settings. With --all-users or YURUNA_ALL_USERS=1, it makes the links
# for all accounts. Without this option, it makes the link for utmctl
# only if a new login shell cannot find the same tool on its path.
#
# With `bash -c "$(curl ...)" --all-users`, the option is in $0.
# The installer also reads $0 to find this option.
# With --unattended, the installer ignores --all-users and makes the links
# for all accounts.
[[ "${YURUNA_ALL_USERS:-0}" == 1 ]] && YURUNA_ALL_USERS=1 || YURUNA_ALL_USERS=0
[[ "${0:-}" == --all-users ]] && YURUNA_ALL_USERS=1
for _yuruna_arg in "$@"; do
  [[ "$_yuruna_arg" == --all-users ]] && YURUNA_ALL_USERS=1
done
if (( YURUNA_UNATTENDED )); then YURUNA_ALL_USERS=0; fi

# Where a tool is linked when it has to be reachable by name from the whole
# machine rather than from a shell that ran `brew shellenv`: the stock
# /etc/paths lists this directory, so a login shell, a LaunchAgent and an
# `ssh host command` all resolve what is linked here. utmctl lands in it, and so
# does any tool whose newest copy has to be put in front of an older one.
PATH_LINK_DIR="/usr/local/bin"

# Where UTM keeps its command line: inside the app bundle, on nobody's PATH until
# the UTM verification region below links it. Defined up here because the
# service-VM gate has to ask that same binary well before the link exists.
UTM_APP="/Applications/UTM.app"
UTMCTL_BUNDLE="$UTM_APP/Contents/MacOS/utmctl"

_yuruna_step="<starting up>"
log()  { _yuruna_step="$*"; printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!! \033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mXX \033[0m %s\n' "$*" >&2; exit 1; }

# Every destructive region calls this before it acts. It sits next to die() so
# it exists before its first call, and it dies unless the repair dispatch took
# its explicit install branch: a region reached any other way is a run whose
# intent was never confirmed, and guessing "install" there is how a repair
# request ends up rewriting the checkout.
yuruna_require_install_mode() {
  [[ "${YURUNA_INSTALL_MODE:-0}" == "1" ]] || die "Internal error: a destructive installer step ran outside a confirmed install run."
}

# Every sudo password ask is yellow and says why root is needed: a bare
# "Password:" reads as a question about some other account, or as a hang.
sudo_notice() {
  local border='  +---------------------------------------------------------------+' reason prefix line
  printf '\n\033[1;33m%s\n' "$border"
  printf '  | %-61s |\n' 'This script needs sudo for:'
  for reason in "$@"; do
    prefix='    * '
    while [[ -n "$reason" ]]; do
      # Wrap at a space when possible. A long path still needs every character.
      line=${reason:0:55}
      if (( ${#reason} > 55 )) && [[ ${reason:55:1} != ' ' && "$line" == *' '* ]]; then
        line=${line% *}
      fi
      printf '  | %s%-55s |\n' "$prefix" "$line"
      reason=${reason:${#line}}
      reason=${reason# }
      prefix='      '
    done
  done
  printf '  | %-61s |\n' 'If prompted, enter your login password on this machine.'
  printf '%s\033[0m\n\n' "$border"
}
yuruna_sudo_prompt() { printf '\033[33m[sudo] Administrator rights are necessary to %s. Enter the login password for %%u on this machine.\nPassword: \033[0m' "$1"; }
# sudo uses this prompt when its caller does not supply -p.
SUDO_PROMPT="$(yuruna_sudo_prompt 'run this step')"
export SUDO_PROMPT

# A failure whose cause the installation result names with a token of its own.
refuse() { YURUNA_RESULT_REASON="$1"; shift; die "$@"; }

# --- REGION: Repair dispatch
# --repair hands off to the installed checkout's own repair entry script, ahead of
# every gate and mutation so a malformed signal ends the run. The --repair token and
# YURUNA_REPAIR=1 are both required; either alone refuses.
# See https://yuruna.link/4213a0b3-019b
YURUNA_REPAIR_PROTOCOL_VERSION=1

yuruna_pwsh_candidates() {
  # In resolution order, without assuming a login shell ran `brew shellenv`: a host
  # whose only pwsh is the Microsoft package, reached over ssh before any link was made,
  # still resolves one.
  # See https://yuruna.link/4213a0b3-019c
  command -v pwsh 2>/dev/null || true
  printf '%s\n' "/opt/homebrew/bin/pwsh"
  printf '%s\n' "/usr/local/bin/pwsh"
  printf '%s\n' "$PATH_LINK_DIR/pwsh"
  printf '%s\n' "/usr/local/microsoft/powershell/7/pwsh"
}

yuruna_resolve_pwsh() {
  local candidate
  while IFS= read -r candidate; do
    # -f as well as -x: -x alone is true for a DIRECTORY named pwsh (search
    # permission), and exec'ing a directory fails only after this function has
    # already reported success.
    if [[ -n "$candidate" && -f "$candidate" && -x "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done < <(yuruna_pwsh_candidates)
  return 1
}

yuruna_repair_dispatch() {
  local arg0="$1"; shift
  local want_repair=0 has_extra=0 a
  # --refresh and YURUNA_REFRESH=1 are retired spellings of the repair
  # signals. An installer that ignored them would read them as an install, so
  # it refuses and names the current ones instead.
  for a in "$arg0" "$@"; do
    if [[ "$a" == "--refresh" ]]; then
      die "--refresh is retired; host repair is requested with --repair and YURUNA_REPAIR=1. Nothing was changed."
    fi
  done
  if [[ "${YURUNA_REFRESH:-0}" == "1" ]]; then
    die "YURUNA_REFRESH=1 is retired; host repair is requested with --repair and YURUNA_REPAIR=1. Unset YURUNA_REFRESH; nothing was changed."
  fi
  [[ "$arg0" == "--repair" ]] && want_repair=1
  for a in "$@"; do
    if [[ "$a" == "--repair" ]]; then
      want_repair=1
    else
      has_extra=1
    fi
  done

  if [[ "$want_repair" -eq 0 && "${YURUNA_REPAIR:-0}" != "1" ]]; then
    YURUNA_INSTALL_MODE=1
    return 0
  fi
  if [[ "$want_repair" -eq 0 ]]; then
    die "YURUNA_REPAIR=1 was set without the --repair argument. Refusing rather than guessing whether an install or a repair was intended; pass --repair explicitly."
  fi
  if [[ "${YURUNA_REPAIR:-0}" != "1" ]]; then
    die "--repair was given without YURUNA_REPAIR=1. Refusing rather than guessing whether an install or a repair was intended; set YURUNA_REPAIR=1 explicitly."
  fi
  if [[ "$has_extra" -eq 1 ]]; then
    die "--repair accepts no other arguments."
  fi

  [[ "$(uname -s)" == "Darwin" ]] || die "Repair only supports macOS."
  [[ $EUID -ne 0 ]] || die "Do not run repair as root. It calls sudo itself when an operation needs elevation."

  local entry="$YURUNA_DIR/operate/lab/Invoke-HostRepair.ps1"
  local version_file="$YURUNA_DIR/framework/runner/host-repair.protocol-version"
  [[ -d "$YURUNA_DIR" ]] || die "Repair target not found: $YURUNA_DIR is not an existing Yuruna checkout. Run the installer without --repair first."
  [[ -f "$version_file" ]] || die "Repair protocol declaration not found: $version_file. This checkout predates host repair; run the installer without --repair to update it first."
  local installed_version
  installed_version="$(cat "$version_file" 2>/dev/null || true)"
  [[ "$installed_version" == "$YURUNA_REPAIR_PROTOCOL_VERSION" ]] || die "Installed host-repair protocol version '$installed_version' does not match this installer's '$YURUNA_REPAIR_PROTOCOL_VERSION'. Run the installer without --repair to update the checkout first."
  [[ -f "$entry" ]] || die "Repair entry script not found: $entry."

  local pwsh_path
  pwsh_path="$(yuruna_resolve_pwsh)" || die "pwsh not found (checked PATH, /opt/homebrew/bin, /usr/local/bin, $PATH_LINK_DIR and /usr/local/microsoft/powershell/7). Run the installer without --repair first."

  # The repair may run with nobody at the keyboard (the ssh form has no
  # terminal to answer on), so every prompt predicate in the checkout has to
  # decline rather than wait on a read that never completes. Exported, not
  # passed as an argument: the entry script and every child it starts read it
  # from the environment.
  export YURUNA_NONINTERACTIVE=1
  exec "$pwsh_path" -NoLogo -NoProfile -NonInteractive -File "$entry"
  # Reached only when exec failed and the shell kept going: bash does that under
  # `shopt -s execfail` whenever errexit is not in force at this call (a caller
  # that runs the dispatch as a condition suspends it). Returning here would
  # fall through into the installer body with an unconfirmed mode, so a failed
  # hand-off ends the run instead.
  die "Could not start $pwsh_path for the repair entry script; nothing was changed."
}
YURUNA_INSTALL_MODE=0
yuruna_repair_dispatch "$0" "$@"

# --- REGION: Deferred issues
# Every nonfatal problem is recorded here as well as printed where it happens:
# hundreds of lines scroll past, and the closing summary is what survives.
# Nothing here stops the run, but a problem must not pass unmentioned either.
YURUNA_ISSUES=()
note_issue() { YURUNA_ISSUES+=("$*"); warn "$*"; }
# A remark is a token beside the issue text, for the host update that reads the
# record: it names a known condition the run went on past (a deferred UTM
# upgrade, a failed brew update) without parsing the issue's wording.
YURUNA_REMARKS=()
note_remark() {
  local r
  for r in ${YURUNA_REMARKS[@]+"${YURUNA_REMARKS[@]}"}; do [[ "$r" == "$1" ]] && return 0; done
  YURUNA_REMARKS+=("$1")
}

# --- REGION: Required machine-level steps
# What this run needs root for is decided before its first change, and sudo is
# asked for once, after the list says why, only when the list is not empty. A
# step that only moves a sufficient package to a newer release runs on a
# credential the run already holds and is otherwise reported at the end. The
# Ubuntu installer carries these functions word for word.
YURUNA_REQUIRED_STEPS=()
YURUNA_NOT_PERFORMED=()
YURUNA_SUDO_HELD=0
yuruna_require_step() {
  YURUNA_REQUIRED_STEPS+=("$*")
}
yuruna_holds_sudo() {
  (( YURUNA_SUDO_HELD ))
}
yuruna_not_performed() {
  YURUNA_NOT_PERFORMED+=("$*")
}
report_not_performed() {
  local item
  [[ ${#YURUNA_NOT_PERFORMED[@]} -gt 0 ]] || return 0
  log "Not performed (they need administrator rights this run did not ask for; --all-users runs them)"
  for item in ${YURUNA_NOT_PERFORMED[@]+"${YURUNA_NOT_PERFORMED[@]}"}; do log "  $item"; done
}

# --- REGION: Installation log
# See https://yuruna.link/429fb30b-0003
if [[ -z "${YURUNA_INSTALL_LOG:-}" ]]; then
  YURUNA_INSTALL_LOG=""
  _yuruna_log_dir="$HOME/.yuruna/logs"
  if mkdir -p "$_yuruna_log_dir" 2>/dev/null; then
    YURUNA_INSTALL_LOG="$_yuruna_log_dir/macos.utm.install.$(date +%Y%m%d-%H%M%S).log"
  fi
fi
export YURUNA_INSTALL_LOG
_yuruna_tee_pid=""
_yuruna_logfifo="$(mktemp -u 2>/dev/null || echo "${TMPDIR:-/tmp}/yuruna-logfifo.$$")"
if [[ -n "$YURUNA_INSTALL_LOG" ]] && mkfifo "$_yuruna_logfifo" 2>/dev/null; then
  tee -a "$YURUNA_INSTALL_LOG" < "$_yuruna_logfifo" &
  _yuruna_tee_pid=$!
  exec > "$_yuruna_logfifo" 2>&1
  rm -f "$_yuruna_logfifo"        # fds keep the unlinked pipe alive
fi
# Flush + reap tee at exit so the on-disk log is complete. Called LAST from the
# EXIT trap, after the sudo keepalive (another holder of the pipe) is killed.
_yuruna_flush_log() {
  if [[ -n "${_yuruna_tee_pid:-}" ]]; then
    exec >&- 2>&- || true        # close the write end so tee sees EOF
    wait "$_yuruna_tee_pid" 2>/dev/null || true
  fi
}
if [[ -n "$_yuruna_tee_pid" ]]; then
  log "Installation log: $YURUNA_INSTALL_LOG"
  log "  (inspect this file if the installer stops midway)"
else
  warn "Could not create an installation log file; output goes to this terminal only."
fi

# --- REGION: EXIT trap
# Every temp path this installer creates is registered here and removed by the
# EXIT trap, whatever ends the run: a die(), a set -e abort, the ERR trap, or a
# signal. Removing a path on each function's own success path is not enough --
# those paths are exactly the ones a failure skips. A subshell that may exit
# early sets yuruna_cleanup_tmp_paths as its own EXIT trap, because the parent's
# registry never sees what the subshell adds. The ${arr[@]+...} form keeps an
# empty array safe under set -u on bash 3.2, which macOS still ships.
YURUNA_TMP_PATHS=()
yuruna_track_tmp() {
  [[ -n "${1:-}" ]] && YURUNA_TMP_PATHS+=("$1")
  return 0
}
yuruna_cleanup_tmp_paths() {
  local p
  for p in ${YURUNA_TMP_PATHS[@]+"${YURUNA_TMP_PATHS[@]}"}; do
    [[ -n "$p" && ( -e "$p" || -L "$p" ) ]] || continue
    # Completed recovery capsules survive until the operator removes them:
    # restart and rollback can happen after this installer process exits.
    if [[ "$p" == "${YURUNA_INSTALLER_STATE_DIR:-}" && "${YURUNA_INSTALLER_STATE_RETAINED:-0}" -eq 1 ]]; then continue; fi
    # A build tree can hold root-owned files; sudo is primed for the whole run.
    rm -rf -- "$p" 2>/dev/null || sudo -n rm -rf -- "$p" 2>/dev/null || true
  done
  YURUNA_TMP_PATHS=()
}
# --- REGION: Machine-readable installation result
# See https://yuruna.link/429fb30b-001f
yuruna_json_string() {
  # A character loop rather than ${s//...}: bash 3.2 (macOS) and 5.x treat a
  # backslash in a pattern replacement differently, while double-quote escaping
  # below means the same in every version.
  local s="$1" out="" c i
  for (( i = 0; i < ${#s}; i++ )); do
    c="${s:i:1}"
    case "$c" in
      '\') out="$out\\\\" ;;
      '"') out="$out\\\"" ;;
      $'\n') out="$out\\n" ;;
      $'\r') out="$out\\r" ;;
      $'\t') out="$out\\t" ;;
      *) out="$out$c" ;;
    esac
  done
  out="$(printf '%s' "$out" | LC_ALL=C tr -d '\000-\010\013\014\016-\037')"
  printf '"%s"' "$out"
}
yuruna_pwsh_version() {
  local v
  hash -r 2>/dev/null || true
  command -v pwsh >/dev/null 2>&1 || return 0
  # shellcheck disable=SC2016 # a PowerShell expression, expanded by pwsh
  v="$(pwsh -NoLogo -NoProfile -NonInteractive -Command '$PSVersionTable.PSVersion.ToString()' 2>/dev/null </dev/null | tr -d '\r' | head -n 1 || true)"
  [[ "$v" =~ ^[0-9]+(\.[0-9]+){1,3}(-[0-9A-Za-z.]+)?$ ]] && printf '%s' "$v"
  return 0
}
YURUNA_PWSH_BEFORE=""
if (( YURUNA_UNATTENDED )); then YURUNA_PWSH_BEFORE="$(yuruna_pwsh_version)"; fi
write_installation_result() {
  local rc="$1" installer="$2" outcome dir file issues_json="" issue remarks_json="" remark version="" reason="null" upgrade="null" after="" attempt="null" unattended=false
  if [[ "$rc" -ne 0 ]]; then
    outcome="failed"
  elif [[ ${#YURUNA_ISSUES[@]} -gt 0 ]]; then
    outcome="succeeded-with-issues"
  else
    outcome="succeeded"
  fi
  if [[ ${#YURUNA_ISSUES[@]} -gt 0 ]]; then
    for issue in "${YURUNA_ISSUES[@]}"; do
      [[ -z "$issues_json" ]] || issues_json="$issues_json,"
      issues_json="$issues_json$(yuruna_json_string "$issue")"
    done
  fi
  # The ${arr[@]+...} form: an installer that never records a remark defines no
  # array, and set -u on bash 3.2 refuses an empty one too.
  for remark in ${YURUNA_REMARKS[@]+"${YURUNA_REMARKS[@]}"}; do
    [[ -z "$remarks_json" ]] || remarks_json="$remarks_json,"
    remarks_json="$remarks_json$(yuruna_json_string "$remark")"
  done
  if [[ -n "${YURUNA_DIR:-}" && -r "${YURUNA_DIR:-}/VERSION" ]]; then
    version="$(tr -d '[:space:]' < "$YURUNA_DIR/VERSION" 2>/dev/null || true)"
  fi
  if [[ "${YURUNA_UNATTENDED:-0}" -eq 1 ]]; then
    unattended=true
    if [[ "$rc" -ne 0 ]]; then reason="$(yuruna_json_string "${YURUNA_RESULT_REASON:-installer_failed}")"; fi
    after="$(yuruna_pwsh_version)"
    if [[ -n "${YURUNA_PWSH_BEFORE:-}" && -n "$after" && "$after" != "${YURUNA_PWSH_BEFORE:-}" ]]; then
      upgrade="{\"from\":$(yuruna_json_string "$YURUNA_PWSH_BEFORE"),\"to\":$(yuruna_json_string "$after"),\"pending\":false}"
    fi
  fi
  if [[ -n "${YURUNA_REQUEST_ATTEMPT:-}" ]]; then attempt="$YURUNA_REQUEST_ATTEMPT"; fi
  dir="$HOME/.yuruna"
  mkdir -p "$dir" 2>/dev/null || return 0
  file="$dir/install-result.json"
  if printf '{"schema":1,"installer":%s,"version":%s,"outcome":"%s","exitCode":%d,"step":%s,"issues":[%s],"log":%s,"finishedUtc":"%s","requestId":%s,"attempt":%s,"unattended":%s,"reason":%s,"pwshUpgrade":%s,"restartRequired":false,"remarks":[%s]}\n' \
       "$(yuruna_json_string "$installer")" "$(yuruna_json_string "$version")" "$outcome" "$rc" \
       "$(yuruna_json_string "${_yuruna_step:-}")" "$issues_json" "$(yuruna_json_string "${YURUNA_INSTALL_LOG:-}")" \
       "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(if [[ -n "${YURUNA_REQUEST_ID:-}" ]]; then yuruna_json_string "$YURUNA_REQUEST_ID"; else printf null; fi)" \
       "$attempt" "$unattended" "$reason" "$upgrade" "$remarks_json" > "$file.tmp" 2>/dev/null && mv -f "$file.tmp" "$file" 2>/dev/null; then
    if [[ -n "${YURUNA_INSTALL_LOG:-}" ]]; then cp -f "$file" "${YURUNA_INSTALL_LOG%.log}.result.json" 2>/dev/null || true; fi
  fi
  return 0
}

yuruna_install_cleanup() {
  local rc=$?
  if [[ -n "${SUDO_KEEPALIVE_PID:-}" ]]; then kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true; fi
  yuruna_cleanup_tmp_paths
  if [[ $rc -ne 0 ]]; then
    printf '\n\033[1;31mXX \033[0m installer exited with code %d.\n' "$rc" >&2
    printf '   Full log: %s\n' "${YURUNA_INSTALL_LOG:-<none>}" >&2
  fi
  write_installation_result "$rc" "macos.utm"
  _yuruna_flush_log
}
trap yuruna_install_cleanup EXIT

# --- REGION: Preflight: macOS only
[[ "$(uname -s)" == "Darwin" ]] || die "This installer only supports macOS."
[[ $EUID -ne 0 ]] || die "Do not run as root. The script will call sudo when needed."

# --- REGION: Preflight: this account can elevate
# See https://yuruna.link/42e220c4-0015
# Check the running session before any interactive elevation prompt.
group_names() {
  { id -Gn ${1:+"$1"} 2>/dev/null || true; } | tr ' ' '\n'
}
_yuruna_whoami="${USER:-$(id -un)}"
# Unattended, elevation must already be in force: sudo -n true, never sudo -v,
# which asks for a password while any rule of the account lacks NOPASSWD.
if (( YURUNA_UNATTENDED )); then
  sudo -n true 2>/dev/null || refuse not_elevated "$_yuruna_whoami cannot elevate without a password, and an unattended run never prompts."
elif ! sudo -n -v 2>/dev/null && ! group_names | grep -x admin >/dev/null; then
  die "$_yuruna_whoami cannot elevate: this session is not in the 'admin' group, so sudo will refuse and the installer cannot continue.

   From an account that IS an administrator, run:
       sudo dseditgroup -o edit -a $_yuruna_whoami -t user admin

   Then sign $_yuruna_whoami out and back in -- the group list is fixed when a
   session starts, so an already-open one stays refused -- and start the
   installer again."
fi

# --- REGION: Preflight: host architecture
# Apple Silicon is a hard gate, not a tunable performance baseline: the guest
# VMs are arm64 images and Homebrew publishes no x86_64 bottles for the required
# formulae/casks (qemu, tesseract, UTM, ...). Fail up front with an actionable
# message instead of part-way through the brew package phase.
[[ "$(uname -m)" == "arm64" ]] || die "This installer requires Apple Silicon (arm64). This Mac reports '$(uname -m)', which cannot run the arm64 test VMs or install the required Homebrew arm64 bottles (qemu, tesseract, UTM)."

log "Yuruna macOS installer starting"
log "  repo   : $YURUNA_REPO ($YURUNA_BRANCH)"
log "  target : $YURUNA_DIR"

# --- REGION: Process identity
# Defined ahead of the unattended preflight, which asks whether a runner is alive.
# A recycled PID can pass the comm check below, so a PID-file entry must also run
# a Yuruna script or have started within two seconds of its .start record (ps -o
# lstart= has one-second precision).
# See https://yuruna.link/429fb30b-000b
yuruna_epoch_from_utc() {
  local stamp="${1%Z}"
  stamp="${stamp%%.*}"
  [[ "$stamp" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}$ ]] || return 1
  if date --version >/dev/null 2>&1; then
    date -u -d "$stamp" +%s 2>/dev/null
  else
    date -j -u -f '%Y-%m-%dT%H:%M:%S' "$stamp" +%s 2>/dev/null
  fi
}

yuruna_process_start_epoch() {
  local started
  started="$(LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null || true)"
  [[ -n "$started" ]] || return 1
  if date --version >/dev/null 2>&1; then
    LC_ALL=C date -d "$started" +%s 2>/dev/null
  else
    LC_ALL=C date -j -f '%a %b %d %T %Y' "$started" +%s 2>/dev/null
  fi
}

# pid_file_owner_ok <pid> <start-record> <script pattern>...
pid_file_owner_ok() {
  local pid="$1" start_file="$2" args pat recorded live delta
  shift 2
  args="$(ps -ww -p "$pid" -o args= 2>/dev/null || true)"
  if [[ -n "$args" ]]; then
    for pat in "$@"; do
      case "$args" in *"$pat"*) return 0 ;; esac
    done
  fi
  [[ -f "$start_file" ]] || return 1
  recorded="$(yuruna_epoch_from_utc "$(tr -d ' \r\n' < "$start_file" 2>/dev/null || true)")" || return 1
  live="$(yuruna_process_start_epoch "$pid")" || return 1
  [[ -n "$recorded" && -n "$live" ]] || return 1
  delta=$((live - recorded))
  [[ ${delta#-} -le 2 ]]
}

# A runner of this checkout is alive: its pid file names a live owner, or a
# PowerShell process runs one of its scripts.
yuruna_runner_alive() {
  local runtime_dir="${YURUNA_RUNTIME_DIR:-$YURUNA_DIR/data/runtime}" pidname raw pat p pcomm
  local -a patterns=("Start-TestRunner.ps1" "Invoke-InnerRunner.ps1" "Debug-TestSequence.ps1")
  for pidname in runner.pid inner.pid; do
    [[ -f "$runtime_dir/$pidname" ]] || continue
    raw=$(tr -dc '0-9' < "$runtime_dir/$pidname" 2>/dev/null || true)
    if [[ -n "$raw" ]] && kill -0 "$raw" 2>/dev/null && pid_file_owner_ok "$raw" "$runtime_dir/${pidname%.pid}.start" "${patterns[@]}"; then
      return 0
    fi
  done
  for pat in "${patterns[@]}"; do
    while IFS= read -r p; do
      [[ -n "$p" && "$p" != "$$" ]] || continue
      pcomm="$(ps -p "$p" -o comm= 2>/dev/null || true)"
      case "$pcomm" in *pwsh*) return 0 ;; esac
    done < <(pgrep -f "$pat" 2>/dev/null || true)
  done
  return 1
}

# Where Homebrew lives when it is installed, in the order the shellenv region
# below asks. A process that never ran `brew shellenv` does not see it on PATH,
# so an unattended run looks for it here rather than by name.
yuruna_brew_candidates() {
  printf '%s\n' "/opt/homebrew/bin/brew"
  printf '%s\n' "/usr/local/bin/brew"
}

# --- REGION: Preflight: an unattended run needs a provisioned host
# A first install asks things of a person and opens dialogs; an unattended run
# refuses it. Every refusal here comes before the first change, and none of
# them installs what is missing: the Command Line Tools dialog and the Homebrew
# bootstrap below are not reachable from an unattended run. A live runner is a
# refusal too: the host controller stops what must stop, with its identity
# check, and the installer stops nothing.
if (( YURUNA_UNATTENDED )); then
  log "  mode   : unattended (request ${YURUNA_REQUEST_ID:-<none>}, attempt ${YURUNA_REQUEST_ATTEMPT:-<none>})"
  if [[ ! -d "$YURUNA_DIR/.git" || ! -f "$YURUNA_DIR/operate/Start-TestRunner.ps1" ]] || ! yuruna_resolve_pwsh >/dev/null; then
    refuse not_provisioned "No framework checkout with PowerShell at $YURUNA_DIR; an unattended run only updates a host that already runs the framework."
  fi
  if ! xcode-select -p >/dev/null 2>&1; then
    refuse clt_missing "The Xcode Command Line Tools are not installed; an unattended run never opens their install dialog. Run the installer once from a terminal of the desktop session."
  fi
  if yuruna_runner_alive; then
    refuse runner_present "A Yuruna runner is still running; an unattended run stops nothing."
  fi
  _yuruna_brew_found="" _yuruna_brew_looked=""
  while IFS= read -r _yuruna_brew; do
    [[ -n "$_yuruna_brew" ]] || continue
    _yuruna_brew_looked="${_yuruna_brew_looked:+$_yuruna_brew_looked, }$_yuruna_brew"
    if [[ -f "$_yuruna_brew" && -x "$_yuruna_brew" ]]; then _yuruna_brew_found="$_yuruna_brew"; break; fi
  done < <(yuruna_brew_candidates)
  [[ -n "$_yuruna_brew_found" ]] || refuse not_provisioned "Homebrew is not installed (looked for $_yuruna_brew_looked); an unattended run never bootstraps it."
  [[ -d "$UTM_APP" ]] || refuse not_provisioned "UTM is not installed at $UTM_APP; an unattended run never installs it."
fi

# --- REGION: Preflight: system requirements
preflight_system_requirements() {
  local issues=()
  local osver osmajor arch cores mem_bytes mem_gb disk_kb disk_gb
  osver=$(sw_vers -productVersion 2>/dev/null || echo '')
  osmajor=${osver%%.*}
  if [[ -z "${osmajor:-}" || ! "$osmajor" =~ ^[0-9]+$ || "$osmajor" -lt 26 ]]; then
    issues+=("macOS ${osver:-unknown} detected (need 26+)")
  fi
  arch=$(uname -m)   # guaranteed arm64 by the hard gate above; kept for the summary line
  cores=$(sysctl -n hw.physicalcpu 2>/dev/null || echo 0)
  if (( cores < 16 )); then
    issues+=("$cores physical cores detected (need 16+)")
  fi
  mem_bytes=$(sysctl -n hw.memsize 2>/dev/null || echo 0)
  # Round to nearest GB (add half the divisor) so a box a fraction under the
  # boundary is not warned as one GB short of its true capacity.
  mem_gb=$(( (mem_bytes + 512 * 1024 * 1024) / (1024 * 1024 * 1024) ))
  if (( mem_gb < 32 )); then
    issues+=("${mem_gb}GB RAM detected (need 32GB+)")
  fi
  disk_kb=$(df -k / 2>/dev/null | awk 'NR==2 {print $4}')
  disk_gb=$(( (${disk_kb:-0} + 512 * 1024) / (1024 * 1024) ))
  if (( disk_gb < 512 )); then
    issues+=("${disk_gb}GB free on / (need 512GB+)")
  fi
  if (( ${#issues[@]} == 0 )); then
    log "System OK: macOS $osver, $arch, $cores cores, ${mem_gb}GB RAM, ${disk_gb}GB free on /"
    return 0
  fi
  # A host in service already runs below whatever it misses: recorded, not asked.
  if (( ${YURUNA_UNATTENDED:-0} )); then
    local u; for u in "${issues[@]}"; do note_issue "Below the tested baseline: $u"; done
    return 0
  fi
  warn ''
  warn '========'
  warn '  System does not meet Yuruna TESTED requirements:'
  local i; for i in "${issues[@]}"; do warn "    - $i"; done
  warn ''
  warn '  Tested baseline (macOS host):'
  warn '    32GB RAM, 512GB free, macOS 26+ on arm64, 16+ cores.'
  warn ''
  warn '  Continuing is permitted but UNTESTED; the test harness may'
  warn '  fail in ways the core development team cannot reproduce.'
  warn '========'
  warn ''
  # Answered by number, as every question in the project is: 1 and 2 read the
  # same on every locale and keyboard, where a letter does not.
  warn 'Continue anyway?'
  warn '  [1] Yes'
  warn '  [2] No (default)'
  local ans
  while :; do
    read -r -p 'Choice: ' ans || ans=''
    case "${ans//[[:space:]]/}" in
      1)    log 'Proceeding despite unmet requirements.'; break ;;
      ''|2) die 'Aborted by user (system requirements not met).' ;;
      *)    warn '  Enter a number between 1 and 2.' ;;
    esac
  done
}
preflight_system_requirements

# --- REGION: Elevation announcement
# Prime sudo once and keep its timestamp alive for the whole run.
# See https://yuruna.link/429fb30b-002b
# Unattended, the preflight above found sudo -n in force; nothing is primed.
# Homebrew may start sudo by itself: NONINTERACTIVE keeps it from asking, and
# SUDO_ASKPASS names a program that fails, so a sudo that would read a password
# fails at once instead of waiting on the terminal the step runs in.
SUDO_KEEPALIVE_PID=""
# Whether utmctl resolves to the bundle's copy on the PATH a new login shell
# gets: the directories /etc/paths and /etc/paths.d list, which path_helper
# reads, not this shell's PATH, which ran `brew shellenv`. The link directory
# itself is left out, because its link is what this answers for.
utmctl_on_login_path() {
  local list dir
  for list in /etc/paths /etc/paths.d/*; do
    [[ -r "$list" ]] || continue
    while IFS= read -r dir || [[ -n "$dir" ]]; do
      [[ -n "$dir" && "$dir" != "$PATH_LINK_DIR" ]] || continue
      [[ "$dir/utmctl" -ef "$UTMCTL_BUNDLE" ]] && return 0
    done < "$list"
  done
  return 1
}
# What an attended run needs root for. The host settings step is always on the
# list: the installer cannot tell without running it whether a setting is unmet,
# and it needs root for the settings a cycle cannot start without.
collect_required_steps() {
  local prefix owner
  yuruna_require_step "host settings: display sleep, screen lock, power management and network time (framework/host/macos.utm/Enable-TestAutomation.ps1)"
  if [[ ! -x /opt/homebrew/bin/brew && ! -x /usr/local/bin/brew ]]; then
    yuruna_require_step "Homebrew: install it into /opt/homebrew"
  else
    prefix=/opt/homebrew
    [[ -x /opt/homebrew/bin/brew ]] || prefix=/usr/local
    if [[ ! -w "$prefix" ]]; then
      owner="$(stat -f %Su "$prefix" 2>/dev/null || printf 'another account')"
      yuruna_require_step "Homebrew: take over $prefix, which belongs to $owner"
    fi
  fi
  [[ -d "$UTM_APP" ]] || yuruna_require_step "UTM: install the cask into $UTM_APP"
  if [[ "$(readlink "$PATH_LINK_DIR/utmctl" 2>/dev/null || true)" != "$UTMCTL_BUNDLE" ]] \
     && { (( YURUNA_ALL_USERS )) || ! utmctl_on_login_path; }; then
    yuruna_require_step "utmctl: link $PATH_LINK_DIR/utmctl to $UTMCTL_BUNDLE"
  fi
  return 0
}
if (( YURUNA_UNATTENDED )); then
  export YURUNA_SUDO_PRIMED=1 NONINTERACTIVE=1 SUDO_ASKPASS=/usr/bin/false
  YURUNA_SUDO_HELD=1
else
  collect_required_steps
  if (( YURUNA_ALL_USERS )); then
    yuruna_require_step "All users (--all-users): write every machine-wide link"
  fi
  sudo_notice "${YURUNA_REQUIRED_STEPS[@]}"
  sudo -v -p "$(yuruna_sudo_prompt 'make the changes shown above')" || die "sudo did not authorize this run; the steps listed above need root."
  YURUNA_SUDO_HELD=1
  export YURUNA_SUDO_PRIMED=1
  ( while true; do sudo -n true 2>/dev/null || true; sleep 30; kill -0 "$$" 2>/dev/null || exit; done ) </dev/null >/dev/null 2>&1 &
  SUDO_KEEPALIVE_PID=$!
fi

# --- REGION: Xcode Command Line Tools
# See https://yuruna.link/429fb30b-0024
# Unattended, the preflight refused clt_missing before this point.
if (( ! YURUNA_UNATTENDED )) && ! xcode-select -p >/dev/null 2>&1; then
  log "Installing Xcode Command Line Tools (a GUI prompt will appear)"
  xcode-select --install || true
  until xcode-select -p >/dev/null 2>&1; do
    sleep 10
    warn "Waiting for Xcode Command Line Tools to finish installing..."
  done
fi

# --- REGION: Homebrew
# See https://yuruna.link/429fb30b-0025
# Unattended, Homebrew was found at its fixed location by the preflight; a brew
# that is only missing from PATH is not a reason to bootstrap it.
if (( ! YURUNA_UNATTENDED )) && ! command -v brew >/dev/null 2>&1; then
  log "Installing Homebrew"
  # Pin Homebrew's bootstrap to a known commit and verify its SHA-256 before
  # running it -- the upstream one-liner pipes the moving HEAD straight to bash.
  # Homebrew/install publishes no tags or signatures, so a pinned commit + a
  # content hash is the available control. Refresh on a Homebrew installer
  # update: set HOMEBREW_INSTALL_COMMIT to the last commit changing install.sh and
  # HOMEBREW_INSTALL_SHA256 to `shasum -a 256` of that install.sh.
  HOMEBREW_INSTALL_COMMIT='d17e74230425aaad45f4c5da9c7d563744cb9b80'
  HOMEBREW_INSTALL_SHA256='1a3e980f037257256f665a6dd3a67091d6f760e62459ea73c1bbd2e454c6530b'
  hb_tmp="$(mktemp)"
  yuruna_track_tmp "$hb_tmp"
  if ! curl -fsSL "https://raw.githubusercontent.com/Homebrew/install/${HOMEBREW_INSTALL_COMMIT}/install.sh" -o "$hb_tmp"; then
    rm -f "$hb_tmp"
    die "Could not download the pinned Homebrew installer (commit $HOMEBREW_INSTALL_COMMIT)."
  fi
  hb_actual="$(shasum -a 256 "$hb_tmp" | cut -d' ' -f1)"
  if [[ "$hb_actual" != "$HOMEBREW_INSTALL_SHA256" ]]; then
    rm -f "$hb_tmp"
    die "Homebrew install.sh SHA-256 mismatch (pinned $HOMEBREW_INSTALL_COMMIT): expected $HOMEBREW_INSTALL_SHA256, got $hb_actual. If Homebrew updated its installer, refresh the pin in install/macos.utm.sh."
  fi
  NONINTERACTIVE=1 /bin/bash "$hb_tmp"
  rm -f "$hb_tmp"
fi

if [[ -x /opt/homebrew/bin/brew ]]; then
  eval "$(/opt/homebrew/bin/brew shellenv)"
elif [[ -x /usr/local/bin/brew ]]; then
  eval "$(/usr/local/bin/brew shellenv)"
else
  die "Homebrew installation failed -- 'brew' not found on PATH."
fi

# --- REGION: https://yuruna.link/429fb30b-0026
# Best-effort ownership/.git repair; sudo already cached, no-op on a healthy prefix.
BREW_PREFIX="$(brew --prefix 2>/dev/null || true)"
if [[ -z "$BREW_PREFIX" ]]; then
  if   [[ -x /opt/homebrew/bin/brew ]]; then BREW_PREFIX=/opt/homebrew
  elif [[ -x /usr/local/bin/brew    ]]; then BREW_PREFIX=/usr/local
  fi
fi

# HOMEBREW_NO_AUTO_UPDATE=1 silences the git-checkout errors that brew install and
# brew upgrade print when the prefix is not a git checkout, which would look like real
# failures. The explicit brew update step below still runs when it is, so per-operation
# auto-update is redundant.
export HOMEBREW_NO_AUTO_UPDATE=1
# HOMEBREW_NO_ENV_HINTS=1 suppresses the "Homebrew is run entirely by unpaid
# volunteers" donations banner and similar one-shot hints that accumulate
# across the half-dozen brew ops here. Cosmetic; the install works either way.
export HOMEBREW_NO_ENV_HINTS=1
# NONINTERACTIVE=1 keeps `brew install` / `brew upgrade` / `--cask` from blocking
# on an interactive confirmation (a cask overwrite, a post-install question)
# during the package phase; it is set inline ABOVE only for the Homebrew
# bootstrap, and without exporting it here the per-package ops can stop and wait
# for a 'y'. The sudo keepalive already handles the password, so this suppresses
# Homebrew's own prompts only.
export NONINTERACTIVE=1
# Unattended, the listener, the host controller and the step that started this
# run all run the PowerShell keg that an upgrade replaces. Homebrew removes the
# old keg after an upgrade unless HOMEBREW_NO_INSTALL_CLEANUP is set, and those
# processes would then lose files they still load; the cleanup below is skipped
# for the same reason. The next attended run cleans up.
if (( YURUNA_UNATTENDED )); then
  export HOMEBREW_NO_INSTALL_CLEANUP=1
fi

BREW_SKIP_UPDATE=0
if [[ -n "$BREW_PREFIX" && -d "$BREW_PREFIX" ]]; then
  # Repair signals (see the REGION doc): prefix root not writable; no .git
  # (tarball install); or any brew write-target subdir not writable.
  NEEDS_REPAIR=0
  if [[ ! -w "$BREW_PREFIX" ]]; then NEEDS_REPAIR=1; fi
  if [[ ! -d "$BREW_PREFIX/.git" ]]; then NEEDS_REPAIR=1; fi
  for sub in \
    etc/bash_completion.d \
    lib/pkgconfig \
    share/aclocal share/doc share/info share/locale \
    share/man share/man/man1 share/man/man3 share/man/man5 \
    share/man/man7 share/man/man8 \
    share/zsh share/zsh/site-functions \
    var/homebrew/locks Cellar Caskroom; do
    if [[ -d "$BREW_PREFIX/$sub" && ! -w "$BREW_PREFIX/$sub" ]]; then
      NEEDS_REPAIR=1
      break
    fi
  done
  if [[ $NEEDS_REPAIR -eq 1 ]]; then
    yuruna_require_install_mode
    BREW_OWNER="$(stat -f '%Su' "$BREW_PREFIX" 2>/dev/null || echo '?')"
    log "Homebrew prefix $BREW_PREFIX has ownership/state issues for $USER (top-level owner: $BREW_OWNER) -- transferring ownership recursively (sudo cached)."
    # `|| warn` so a stray protected file (rare but seen on some images)
    # doesn't abort the install -- the chown is best-effort; subsequent
    # brew ops will surface anything still broken.
    sudo -n chown -R "$USER":admin "$BREW_PREFIX" || warn "  chown -R reported errors; per-package brew ops below will surface anything still broken."
  fi
  # Skip the explicit `brew update` if the prefix isn't a git checkout
  # -- it will only emit "fatal: not in a git directory" and exit non-
  # zero. Per-package install/upgrade still works on cached metadata.
  if [[ ! -d "$BREW_PREFIX/.git" ]]; then
    warn "$BREW_PREFIX has no .git directory (tarball-installed Homebrew) -- skipping 'brew update'."
    BREW_SKIP_UPDATE=1
  fi
fi

if [[ $BREW_SKIP_UPDATE -eq 0 ]]; then
  log "Updating Homebrew"
  # Trap non-zero `brew update` (broken tap, missing tap .git, network
  # blip) and downgrade to a warning. The installer's job is to get
  # Yuruna's package set on disk; stale Homebrew metadata is acceptable
  # as long as `brew install` and `brew upgrade` find the formulae.
  if ! brew update; then
    # Unattended, a host update that went on past a failed brew update ends
    # with that remark rather than as a clean update: the packages below were
    # judged on stale metadata.
    if (( YURUNA_UNATTENDED )); then
      note_issue "brew update exited non-zero -- the packages were installed and upgraded from cached package metadata."
      note_remark brew_update_failed
    else
      warn "brew update exited non-zero -- continuing with cached package metadata."
    fi
  fi
fi

# --- REGION: Quit a macOS app gracefully
quit_mac_app() {
  local app="$1" procPattern="${2:-$1}"
  if pgrep -x "$procPattern" >/dev/null 2>&1 || pgrep -f "/$app.app/" >/dev/null 2>&1; then
    log "  quitting $app (in-flight upgrade)"
    osascript -e "tell application \"$app\" to quit" >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5; do
      pgrep -x "$procPattern" >/dev/null 2>&1 || pgrep -f "/$app.app/" >/dev/null 2>&1 || break
      sleep 1
    done
    if pgrep -x "$procPattern" >/dev/null 2>&1 || pgrep -f "/$app.app/" >/dev/null 2>&1; then
      warn "  $app did not quit gracefully -- sending SIGTERM"
      pkill -x "$procPattern" 2>/dev/null || true
      pkill -f "/$app.app/" 2>/dev/null || true
      sleep 1
    fi
  fi
}

# --- REGION: Private installer recovery state
# Keep this copy independent of checkout modules.
YURUNA_INSTALLER_STATE_DIR=""
YURUNA_INSTALLER_CONFIG_ONLY=0
YURUNA_INSTALLER_STATE_RETAINED=0
invoke_yuruna_installer_state() {
  YURUNA_INSTALLER_ACTION="$1" YURUNA_INSTALLER_ROOT="$YURUNA_DIR" \
    YURUNA_INSTALLER_SNAPSHOT="$YURUNA_INSTALLER_STATE_DIR/state.json" \
    pwsh -NoProfile -NonInteractive -Command - <<'YURUNA_INSTALLER_STATE_PS'
function Invoke-YurunaInstallerState {
    <#
    .SYNOPSIS
        Capture or restore private installer recovery state without a module dependency.
    .DESCRIPTION
        Embedded verbatim in each standalone installer. Capture runs before
        stopping a runner; restore validates the candidate runner before any
        config seeding. Existing different files are never overwritten. The
        frozen launch record is retained for an explicit operator start, and
        never changes the live record's cleanExit flag.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Installer transaction helper; capture and restore are explicit actions with fail-closed validation.')]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][ValidateSet('Capture', 'Restore', 'Read')][string]$Action,
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$SnapshotPath,
        [string]$RuntimeDir,
        [string]$PrivateRoot
    )
    $ErrorActionPreference = 'Stop'
    $comparison = if ($IsLinux) { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
    $repo = [IO.Path]::GetFullPath($RepoRoot).TrimEnd('/', '\')
    $defaultConfig = Join-Path $repo 'config/current/test.config.yml'
    $legacyConfig = Join-Path $repo 'operate/test.config.yml'
    $canonicalPath = {
        param([string]$Path)
        try {
            if (-not [IO.Path]::IsPathRooted($Path)) {
                $Path = [IO.Path]::Combine((Get-Location -PSProvider FileSystem).ProviderPath, $Path)
            }
            $separator = [IO.Path]::DirectorySeparatorChar
            $separators = [char[]]@($separator, [IO.Path]::AltDirectorySeparatorChar)
            $root = [IO.Path]::GetPathRoot($Path)
            $current = $root
            $remaining = $Path.Substring($root.Length)
            $links = 0
            $missing = $false
            # Consume segments in order so .. after a link applies to its target.
            while ($remaining) {
                $part, $remaining = $remaining.Split($separators, 2)
                if ($part -in '', '.') { continue }
                if ($part -eq '..') {
                    $current = [IO.Path]::GetDirectoryName($current) ?? $root
                    continue
                }
                $candidate = [IO.Path]::Combine($current, $part)
                if (-not $missing) {
                    $target = [IO.FileInfo]::new($candidate).LinkTarget
                    if ($target) {
                        if (++$links -gt 40) { return $null }
                        if ([IO.Path]::IsPathRooted($target)) {
                            $root = [IO.Path]::GetPathRoot($target)
                            $current = $root
                            $target = $target.Substring($root.Length)
                        }
                        $remaining = "$target$separator$remaining"
                        continue
                    }
                    $missing = -not ([IO.Directory]::Exists($candidate) -or [IO.File]::Exists($candidate))
                }
                $current = $candidate
            }
            return $current
        } catch {
            return $null
        }
    }
    $runtimeExplicit = -not [string]::IsNullOrEmpty($RuntimeDir) -or -not [string]::IsNullOrEmpty($env:YURUNA_RUNTIME_DIR)
    if (-not $RuntimeDir) { $RuntimeDir = if ($env:YURUNA_RUNTIME_DIR) { $env:YURUNA_RUNTIME_DIR } else { Join-Path $repo 'data/runtime' } }
    $runtime = [IO.Path]::GetFullPath($RuntimeDir).TrimEnd('/', '\')
    $snapshot = [IO.Path]::GetFullPath($SnapshotPath)
    foreach ($served in @($repo, $runtime)) {
        if ($snapshot.StartsWith($served + [IO.Path]::DirectorySeparatorChar, $comparison)) {
            throw 'Installer recovery state must be outside the checkout and runtime directory.'
        }
    }
    $hashBytes = { param([byte[]]$Value) [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Value)).ToLowerInvariant() }
    $readBytes = {
        param([string]$Path, [long]$Limit)
        $info = [IO.FileInfo]::new($Path)
        if ($info.LinkTarget -or -not $info.Exists -or $info.Length -gt $Limit) { throw "Installer state file is missing, linked, or too large: $Path" }
        [byte[]]$value = [IO.File]::ReadAllBytes($Path)
        if ($value.Length -gt $Limit) { throw "Installer state file grew beyond its limit: $Path" }
        return ,$value
    }
    $jsonOption = @{}
    if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $jsonOption.DateKind = 'String' }
    $validateLaunch = {
        param($Launch)
        if ($null -eq $Launch) { return }
        if ($Launch -isnot [Collections.IDictionary] -or $Launch.schemaVersion -ne 1 -or $Launch.runnerProtocolVersion -ne 1) {
            throw 'Installer launch record has an unsupported schema or runner protocol.'
        }
        $scriptPath = Join-Path $repo 'operate/Start-TestRunner.ps1'
        if (-not [string]::Equals([IO.Path]::GetFullPath([string]$Launch.scriptPath), $scriptPath, $comparison) -or
            -not [string]::Equals([IO.Path]::GetFullPath([string]$Launch.repoRoot).TrimEnd('/', '\'), $repo, $comparison)) {
            throw 'Installer launch record belongs to another checkout.'
        }
        if ($Launch.parameters -isnot [Collections.IDictionary] -or $Launch.environment -isnot [Collections.IDictionary]) {
            throw 'Installer launch record has no validated parameters or environment.'
        }
        # A runner started before the host service took that name records the
        # option as NoStatusService. Reading it under its current name keeps an
        # upgrade from refusing that host's own launch evidence; the runner's
        # command line accepts only the current name.
        if ($Launch.parameters.Contains('NoStatusService') -and -not $Launch.parameters.Contains('NoHostService')) {
            $Launch.parameters['NoHostService'] = $Launch.parameters['NoStatusService']
            $Launch.parameters.Remove('NoStatusService')
            if ($Launch.Contains('explicitlyBound')) {
                $Launch.explicitlyBound = @(@($Launch.explicitlyBound) | ForEach-Object { if ($_ -ceq 'NoStatusService') { 'NoHostService' } else { $_ } })
            }
        }
        $names = @('ConfigPath', 'NoGitPull', 'NoHostService', 'SkipPreCycleConfigCheck', 'CycleDelaySeconds', 'LogLevel')
        if ($Launch.parameters.Count -ne $names.Count) { throw 'Installer launch record has an incomplete option set.' }
        $command = Get-Command -Name $scriptPath -CommandType ExternalScript -ErrorAction Stop
        foreach ($name in $names) {
            if (-not $Launch.parameters.Contains($name)) { throw "Installer launch record lacks option $name." }
            $meta = $null
            try { $meta = $command.ResolveParameter($name) } catch { $meta = $null }
            if (-not $meta -or $meta.Name -cne $name) { throw "Candidate runner does not accept recorded option $name." }
            $value = $Launch.parameters[$name]
            if ($null -eq $value) { continue }
            if ($meta.SwitchParameter) {
                if ($value -isnot [bool]) { throw "Recorded option $name must be Boolean." }
                continue
            }
            $converted = [Management.Automation.LanguagePrimitives]::ConvertTo($value, $meta.ParameterType)
            foreach ($attribute in @($meta.Attributes)) {
                $valid = $true
                if ($attribute -is [Management.Automation.ValidateSetAttribute]) {
                    $comparer = if ($attribute.IgnoreCase) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
                    $valid = @($attribute.ValidValues | Where-Object { $comparer.Equals([string]$_, [string]$converted) }).Count -gt 0
                } elseif ($attribute -is [Management.Automation.ValidateRangeAttribute]) {
                    $valid = ($null -eq $attribute.MinRange -or $converted -ge $attribute.MinRange) -and
                        ($null -eq $attribute.MaxRange -or $converted -le $attribute.MaxRange)
                } elseif ($attribute -is [Management.Automation.ValidatePatternAttribute]) {
                    $valid = [regex]::IsMatch([string]$converted, $attribute.RegexPattern, $attribute.Options)
                } elseif ($attribute -is [Management.Automation.ValidateNotNullOrEmptyAttribute]) {
                    $valid = -not [string]::IsNullOrEmpty([string]$converted)
                }
                if (-not $valid) { throw "Recorded option $name is invalid for the candidate runner." }
            }
        }
        if (-not [IO.Path]::IsPathRooted([string]$Launch.parameters.ConfigPath)) { throw 'Recorded ConfigPath is not absolute.' }
        foreach ($name in $Launch.environment.Keys) {
            if ([string]$name -cnotmatch '^YURUNA_[A-Z0-9_]+$' -or $Launch.environment[$name] -isnot [string]) {
                throw 'Installer launch record has an invalid environment entry.'
            }
        }
    }
    $readLaunch = {
        param([string]$Path)
        # The public protocol is a bounded ASCII header plus UTF-8 JSON.
        # Refuse damaged evidence instead of inferring launch defaults.
        $raw = & $readBytes $Path 1048576
        $lineEnd = [Array]::IndexOf($raw, [byte]10)
        if ($lineEnd -lt 1 -or $lineEnd -gt 4096) { throw 'Installer launch record has a malformed header.' }
        $header = [Text.Encoding]::ASCII.GetString($raw, 0, $lineEnd) | ConvertFrom-Json -AsHashtable @jsonOption
        if ($header.format -cne 'yuruna.critical-record' -or $header.version -ne 1 -or $header.kind -cne 'runner-launch' -or $header.generation -lt 1) {
            throw 'Installer launch record has an unsupported header.'
        }
        $payload = [byte[]]::new($raw.Length - $lineEnd - 1)
        [Array]::Copy($raw, $lineEnd + 1, $payload, 0, $payload.Length)
        if ($header.payloadBytes -ne $payload.Length -or $header.payloadSha256 -cne (& $hashBytes $payload)) {
            throw 'Installer launch record checksum failed.'
        }
        return [Text.UTF8Encoding]::new($false, $true).GetString($payload) | ConvertFrom-Json -AsHashtable -Depth 64 @jsonOption
    }
    if ($Action -eq 'Capture') {
        if ([IO.File]::Exists($snapshot)) { throw "Installer snapshot already exists: $snapshot" }
        $launch = $null
        if (-not $PrivateRoot) {
            $PrivateRoot = Join-Path $HOME '.yuruna/host-repair'
            # Code that predates the host-repair root keeps its launch records
            # under host-refresh until a later resolver moves that root, and the
            # runner being upgraded may be that code, so the earlier root is read
            # when it is the only one.
            $earlierRoot = Join-Path $HOME '.yuruna/host-refresh'
            if (-not [IO.Directory]::Exists($PrivateRoot) -and [IO.Directory]::Exists($earlierRoot)) { $PrivateRoot = $earlierRoot }
        }
        if (([IO.DirectoryInfo]::new($PrivateRoot)).LinkTarget) { throw 'Installer launch state root is linked.' }
        if (-not $runtimeExplicit -and [IO.Directory]::Exists($PrivateRoot)) {
            $recordMatches = @()
            $records = @([IO.Directory]::EnumerateFiles($PrivateRoot, 'runner-launch.*.record'))
            if ($records.Count -gt 128) { throw 'Too many runner launch records; select YURUNA_RUNTIME_DIR explicitly.' }
            foreach ($candidatePath in $records) {
                $candidate = & $readLaunch $candidatePath
                if (-not [string]::Equals([string]$candidate.repoRoot, $repo, $comparison)) { continue }
                $alive = $false
                try {
                    $process = [Diagnostics.Process]::GetProcessById([int]$candidate.runner.pid)
                    $started = [DateTimeOffset]::new($process.StartTime.ToUniversalTime()).ToUnixTimeMilliseconds()
                    $alive = $started -eq [long]$candidate.runner.startTimeUnixMs
                    $process.Dispose()
                } catch { $alive = $false }
                $recordMatches += @{ record = $candidate; alive = $alive }
            }
            $live = @($recordMatches | Where-Object { $_.alive })
            if ($live.Count -eq 1) { $recordMatches = $live }
            if ($recordMatches.Count -gt 1) { throw 'Multiple recorded runtimes use this checkout; select YURUNA_RUNTIME_DIR explicitly before upgrade.' }
            if ($recordMatches.Count -eq 1) { $runtime = [IO.Path]::GetFullPath([string]$recordMatches[0].record.runtimeDir).TrimEnd('/', '\') }
            if ($snapshot.StartsWith($runtime + [IO.Path]::DirectorySeparatorChar, $comparison)) {
                throw 'Installer recovery state must be outside the recorded runtime directory.'
            }
        }
        $keyPath = if ($IsLinux) { $runtime } else { $runtime.ToLowerInvariant() }
        $key = (& $hashBytes ([Text.Encoding]::UTF8.GetBytes($keyPath))).Substring(0, 16)
        $recordPath = Join-Path $PrivateRoot "runner-launch.$key.record"
        if ([IO.File]::Exists($recordPath)) {
            $launch = & $readLaunch $recordPath
            & $validateLaunch $launch
            if (-not [string]::Equals([IO.Path]::GetFullPath([string]$launch.runtimeDir).TrimEnd('/', '\'), $runtime, $comparison)) {
                throw 'Installer launch record belongs to another runtime directory.'
            }
        } elseif ([IO.File]::Exists("$recordPath.prev") -or [IO.File]::Exists((Join-Path $runtime 'runner.pid'))) {
            throw 'Runner launch evidence is missing; choose the configuration and launch options before stopping or upgrading this runner.'
        }
        $configPath = $defaultConfig
        if ($launch) {
            $configPath = [string]$launch.parameters.ConfigPath
            $recordedPath = & $canonicalPath $configPath
            $legacyPath = & $canonicalPath $legacyConfig
            if ($recordedPath -and $legacyPath -and [string]::Equals($recordedPath, $legacyPath, $comparison)) {
                $configPath = $defaultConfig
            }
        }
        $configs = @()
        foreach ($path in @($configPath, $defaultConfig) | Select-Object -Unique) {
            if (-not [IO.File]::Exists($path)) {
                if ($launch -and $path -eq $configPath) { throw "Recorded configuration is missing: $path" }
                continue
            }
            $bytes = & $readBytes $path 4194304
            $config = @{ path = $path; bytes = [Convert]::ToBase64String($bytes); sha256 = (& $hashBytes $bytes) }
            if ($IsWindows) { $config.sddl = (Get-Acl -LiteralPath $path).Sddl }
            else { $config.unixMode = [int][IO.File]::GetUnixFileMode($path) }
            $configs += $config
        }
        if (-not $launch -and $configs.Count -eq 0) { return $null }
        $state = @{ schema = 'yuruna.installer-state/v1'; repoRoot = $repo; configPath = $configPath; privateRoot = $PrivateRoot
            launchRecord = $launch; configurations = $configs; capturedUtc = [DateTime]::UtcNow.ToString('o') }
        $parent = Split-Path $snapshot -Parent
        $directory = [IO.DirectoryInfo]::new($parent)
        if ($directory.LinkTarget) { throw 'Installer snapshot directory is linked.' }
        if ($directory.Exists -and @($directory.EnumerateFileSystemInfos()).Count -ne 0) {
            throw 'Installer snapshot requires a dedicated empty directory.'
        }
        if ($IsWindows) {
            $null = [IO.Directory]::CreateDirectory($parent)
            $acl = [Security.AccessControl.DirectorySecurity]::new()
            $identity = [Security.Principal.WindowsIdentity]::GetCurrent().User
            $acl.SetOwner($identity)
            $acl.SetAccessRuleProtection($true, $false)
            $rule = [Security.AccessControl.FileSystemAccessRule]::new($identity, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')
            $acl.AddAccessRule($rule)
            Set-Acl -LiteralPath $parent -AclObject $acl
        } else {
            $null = [IO.Directory]::CreateDirectory($parent, [IO.UnixFileMode]448)
            [IO.File]::SetUnixFileMode($parent, [IO.UnixFileMode]448)
        }
        [IO.File]::WriteAllText($snapshot, ($state | ConvertTo-Json -Depth 64), [Text.UTF8Encoding]::new($false))
        if (-not $IsWindows) { [IO.File]::SetUnixFileMode($snapshot, [IO.UnixFileMode]384) }
        return $state
    }
    $snapshotDirectory = [IO.DirectoryInfo]::new((Split-Path $snapshot -Parent))
    if ($snapshotDirectory.LinkTarget) { throw 'Installer snapshot directory is linked.' }
    if (-not $IsWindows -and (([int][IO.File]::GetUnixFileMode($snapshotDirectory.FullName) -band 63) -ne 0 -or
            ([int][IO.File]::GetUnixFileMode($snapshot) -band 63) -ne 0)) {
        throw 'Installer snapshot permissions must restrict access to its owner.'
    }
    $savedBytes = & $readBytes $snapshot 16777216
    $state = [Text.UTF8Encoding]::new($false, $true).GetString($savedBytes) | ConvertFrom-Json -AsHashtable -Depth 64 @jsonOption
    if ($state.schema -cne 'yuruna.installer-state/v1' -or -not [string]::Equals([string]$state.repoRoot, $repo, $comparison)) {
        throw "Installer snapshot does not identify this checkout: $snapshot"
    }
    & $validateLaunch $state.launchRecord
    if (@($state.configurations).Count -eq 0) { throw 'Installer snapshot has no saved configuration.' }
    # Validate every file before the first write, so an incompatible runner or
    # changed external configuration cannot leave a partially restored setup.
    foreach ($config in @($state.configurations)) {
        $fullConfig = [IO.Path]::GetFullPath([string]$config.path)
        if (-not [string]::Equals($fullConfig, [string]$state.configPath, $comparison) -and
            -not [string]::Equals($fullConfig, $defaultConfig, $comparison) -and
            -not [string]::Equals($fullConfig, $legacyConfig, $comparison)) {
            throw 'Installer snapshot contains an unrelated configuration path.'
        }
        $bytes = [Convert]::FromBase64String([string]$config.bytes)
        if ((& $hashBytes $bytes) -cne [string]$config.sha256) { throw "Installer configuration snapshot hash failed: $snapshot" }
        if ($Action -eq 'Restore' -and [IO.File]::Exists([string]$config.path)) {
            $present = & $readBytes ([string]$config.path) 4194304
            if ((& $hashBytes $present) -cne [string]$config.sha256) { throw "Configuration changed after capture; recovery snapshot retained at $snapshot" }
        } elseif ($Action -eq 'Restore' -and -not [IO.File]::Exists([string]$config.path) -and -not ([string]$config.path).StartsWith($repo + [IO.Path]::DirectorySeparatorChar, $comparison)) {
            throw "External configuration is missing; recovery snapshot retained at $snapshot"
        }
    }
    if ($Action -eq 'Restore') {
        foreach ($config in @($state.configurations)) {
            if (-not [IO.File]::Exists([string]$config.path)) {
                $options = [IO.FileStreamOptions]::new()
                $options.Mode = [IO.FileMode]::CreateNew
                $options.Access = [IO.FileAccess]::Write
                $options.Share = [IO.FileShare]::None
                if (-not $IsWindows) { $options.UnixCreateMode = [IO.UnixFileMode][int]$config.unixMode }
                $stream = [IO.FileStream]::new([string]$config.path, $options)
                $stream.Dispose()
                if ($IsWindows) {
                    $acl = [Security.AccessControl.FileSecurity]::new()
                    $acl.SetSecurityDescriptorSddlForm([string]$config.sddl)
                    Set-Acl -LiteralPath ([string]$config.path) -AclObject $acl
                }
                [IO.File]::WriteAllBytes([string]$config.path, [Convert]::FromBase64String([string]$config.bytes))
            }
        }
    }
    return $state
}

try {
    Invoke-YurunaInstallerState -Action $env:YURUNA_INSTALLER_ACTION -RepoRoot $env:YURUNA_INSTALLER_ROOT -SnapshotPath $env:YURUNA_INSTALLER_SNAPSHOT | Out-Null
} catch {
    Write-Error $_ -ErrorAction Continue
    exit 1
}
YURUNA_INSTALLER_STATE_PS
}

canonical_installer_config_path() {
  local path="$1" parent leaf target hops=0
  while :; do
    leaf="${path##*/}"
    if [[ "$path" == */* ]]; then parent="${path%/*}"; else parent=.; fi
    parent="$(cd -P -- "${parent:-/}" 2>/dev/null && pwd -P)" || return 1
    path="${parent%/}/$leaf"
    if [[ ! -L "$path" ]]; then printf '%s\n' "$path"; return 0; fi
    hops=$((hops + 1))
    [[ "$hops" -le 40 ]] || return 1
    target="$(readlink "$path")" || return 1
    if [[ "$target" == /* ]]; then path="$target"; else path="${parent%/}/$target"; fi
  done
}

installer_test_config_path() {
  local legacy="$YURUNA_DIR/operate/test.config.yml" config="$YURUNA_DIR/config/current/test.config.yml"
  local override="${YURUNA_CONFIG_PATH:-}" candidate canonical_legacy
  if [[ -z "$override" ]]; then printf '%s\n' "$config"; return 0; fi
  if candidate="$(canonical_installer_config_path "$override")" &&
     canonical_legacy="$(canonical_installer_config_path "$legacy")"; then
    if [[ "$(uname -s)" == Darwin ]]; then
      candidate="$(printf '%s' "$candidate" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
      canonical_legacy="$(printf '%s' "$canonical_legacy" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
    fi
    if [[ "$candidate" == "$canonical_legacy" ]]; then printf '%s\n' "$config"; return 0; fi
  fi
  printf '%s\n' "$override"
}

capture_installer_state() {
  [[ -d "$YURUNA_DIR" ]] || return 0
  local state_root="$HOME/.yuruna/installer-state"
  [[ ! -L "$HOME/.yuruna" && ! -L "$state_root" ]] || die "Installer recovery storage must not be a symbolic link."
  ( umask 077; mkdir -p "$state_root" ) || die "Cannot create private installer recovery storage."
  chmod 700 "$state_root" || die "Cannot protect installer recovery storage."
  YURUNA_INSTALLER_STATE_DIR="$(mktemp -d "$state_root/capture.XXXXXXXX")"
  yuruna_track_tmp "$YURUNA_INSTALLER_STATE_DIR"
  if command -v pwsh >/dev/null 2>&1; then
    invoke_yuruna_installer_state Capture || die "Cannot capture existing runner/configuration; installer stopped before stopping processes. Recovery directory: $YURUNA_INSTALLER_STATE_DIR"
  else
    # Without PowerShell, preserve the default only when no launch evidence exists.
    if [[ -f "${YURUNA_RUNTIME_DIR:-$YURUNA_DIR/data/runtime}/runner.pid" ]] || \
       compgen -G "$HOME/.yuruna/host-repair/runner-launch.*.record*" >/dev/null || \
       compgen -G "$HOME/.yuruna/host-refresh/runner-launch.*.record*" >/dev/null; then
      die "PowerShell is required to validate the existing runner launch record before upgrade."
    fi
    if [[ -f "$YURUNA_DIR/config/current/test.config.yml" ]]; then
      [[ ! -L "$YURUNA_DIR/config/current/test.config.yml" ]] || die "Cannot snapshot a linked configuration."
      cp "$YURUNA_DIR/config/current/test.config.yml" "$YURUNA_INSTALLER_STATE_DIR/config.yml" || die "Cannot preserve existing configuration."
      chmod 600 "$YURUNA_INSTALLER_STATE_DIR/config.yml"
      YURUNA_INSTALLER_CONFIG_ONLY=1
    fi
  fi
  if [[ -f "$YURUNA_INSTALLER_STATE_DIR/state.json" || -f "$YURUNA_INSTALLER_STATE_DIR/config.yml" ]]; then
    YURUNA_INSTALLER_STATE_RETAINED=1
    log "Private installer recovery state: $YURUNA_INSTALLER_STATE_DIR (retain for restart/rollback; remove when no longer needed)"
  fi
}

restore_installer_state() {
  [[ -n "$YURUNA_INSTALLER_STATE_DIR" ]] || return 0
  if [[ "$YURUNA_INSTALLER_CONFIG_ONLY" -eq 1 ]]; then
    if [[ -e "$YURUNA_DIR/config/current/test.config.yml" || -L "$YURUNA_DIR/config/current/test.config.yml" ]]; then
      if [[ -L "$YURUNA_DIR/config/current/test.config.yml" ]] || ! cmp -s "$YURUNA_INSTALLER_STATE_DIR/config.yml" "$YURUNA_DIR/config/current/test.config.yml"; then
        die "Configuration changed during upgrade; preserved copy: $YURUNA_INSTALLER_STATE_DIR/config.yml"
      fi
    else
      ( umask 077; mkdir -p "$YURUNA_DIR/config/current" &&
        cp "$YURUNA_INSTALLER_STATE_DIR/config.yml" "$YURUNA_DIR/config/current/test.config.yml" ) ||
        die "Cannot restore configuration; preserved copy: $YURUNA_INSTALLER_STATE_DIR/config.yml"
    fi
  elif [[ -f "$YURUNA_INSTALLER_STATE_DIR/state.json" ]]; then
    invoke_yuruna_installer_state Restore || die "Cannot verify restored configuration and launch options; setup stopped. Recovery snapshot: $YURUNA_INSTALLER_STATE_DIR/state.json"
    log "Recorded runner options retained. To explicitly start this runner after setup, run: pwsh '$YURUNA_DIR/operate/lab/Start-CapturedRunner.ps1' -SnapshotPath '$YURUNA_INSTALLER_STATE_DIR/state.json'"
  fi
}

# --- REGION: https://yuruna.link/429fb30b-000a
# Stop Yuruna processes before renaming the checkout. UTM and the cache VM are handled separately.
stop_yuruna_processes() {
  local runtime_dir="${YURUNA_RUNTIME_DIR:-$YURUNA_DIR/data/runtime}"
  local -a target_pids=()
  local pid

  local -a patterns=(
    "Start-TestRunner.ps1"
    "Invoke-InnerRunner.ps1"
    "Debug-TestSequence.ps1"
    "Start-HostService.ps1"
    ".host-service.ps1"
    "Start-SyzygyService.ps1"
    ".syzygy-service.ps1"
    "Start-HostAddressBeacon.ps1"
    "Start-ConfigurationService.ps1"
  )

  # (1) PID files count only while the recorded process still owns the PID.
  local pidname pidfile raw
  for pidname in runner.pid inner.pid server.pid; do
    pidfile="$runtime_dir/$pidname"
    if [[ -f "$pidfile" ]]; then
      raw=$(tr -dc '0-9' < "$pidfile" 2>/dev/null || true)
      if [[ -n "$raw" ]] && pid_file_owner_ok "$raw" "$runtime_dir/${pidname%.pid}.start" "${patterns[@]}"; then
        target_pids+=("$raw")
      fi
    fi
  done

  # (2) Command-line pattern match.
  local pat p
  for pat in "${patterns[@]}"; do
    while IFS= read -r p; do
      if [[ -n "$p" ]]; then target_pids+=("$p"); fi
    done < <(pgrep -f "$pat" 2>/dev/null || true)
  done

  # (3) Include the configured host-service port and both default service ports.
  local -a ports=("8080" "8081")
  local cfg
  cfg="$(installer_test_config_path)"
  if [[ -f "$cfg" ]]; then
    local cport
    cport=$(awk '
      /^hostService:[[:space:]]*$/ { inblk=1; next }
      inblk && /^[^[:space:]]/        { exit }
      inblk && /^[[:space:]]+port:[[:space:]]*[0-9]+/ { gsub(/[^0-9]/,""); print; exit }
    ' "$cfg" 2>/dev/null || true)
    if [[ -n "$cport" && "$cport" != "8080" ]]; then ports+=("$cport"); fi
  fi
  local port plist pp
  for port in "${ports[@]}"; do
    plist=""
    if command -v lsof >/dev/null 2>&1; then
      plist=$(lsof -ti "tcp:$port" 2>/dev/null || true)
    elif command -v ss >/dev/null 2>&1; then
      plist=$(ss -ltnpH "sport = :$port" 2>/dev/null | grep -oE 'pid=[0-9]+' | cut -d= -f2 || true)
    fi
    if [[ -n "$plist" ]]; then
      while IFS= read -r pp; do
        if [[ -n "$pp" ]]; then target_pids+=("$pp"); fi
      done <<< "$plist"
    fi
  done

  # --- REGION: https://yuruna.link/429fb30b-000b
  # Keep only pids whose executable (comm) is pwsh; never kill a recycled or self-matched pid.
  local -a uniq_pids=()
  local seen=" " pcomm
  for pid in "${target_pids[@]:-}"; do
    if [[ -z "$pid" || "$pid" == "$$" ]]; then continue; fi
    case "$seen" in *" $pid "*) continue ;; esac
    seen="$seen$pid "
    kill -0 "$pid" 2>/dev/null || continue   # dead or not ours -- nothing to stop
    # The installer itself can match the script names in argv. Read comm (wide on BSD).
    # An empty comm for a live PID falls back to the original match.
    pcomm="$(ps -ww -p "$pid" -o comm= 2>/dev/null || ps -p "$pid" -o comm= 2>/dev/null || true)"
    case "$pcomm" in
      ''|*pwsh*|*powershell*|*PowerShell*) uniq_pids+=("$pid") ;;
      *) ;;   # alive and provably NOT a PowerShell process -- stale/recycled, skip
    esac
  done

  if [[ ${#uniq_pids[@]} -eq 0 ]]; then
    log "  no running Yuruna runner / host service found"
    return 0
  fi

  log "  stopping Yuruna services and waiting for exit (pids: ${uniq_pids[*]})"
  kill "${uniq_pids[@]}" 2>/dev/null || true

  # Wait up to 15s for a clean exit, then SIGKILL any straggler.
  local waited alive
  waited=0
  while [[ $waited -lt 15 ]]; do
    alive=0
    for pid in "${uniq_pids[@]}"; do
      if kill -0 "$pid" 2>/dev/null; then alive=1; break; fi
    done
    if [[ $alive -eq 0 ]]; then break; fi
    sleep 1
    waited=$((waited + 1))
  done
  for pid in "${uniq_pids[@]}"; do
    if kill -0 "$pid" 2>/dev/null; then kill -9 "$pid" 2>/dev/null || true; fi
  done

  # Final settle so the caller's checkout rename does not race a dying tree.
  waited=0
  while [[ $waited -lt 5 ]]; do
    alive=0
    for pid in "${uniq_pids[@]}"; do
      if kill -0 "$pid" 2>/dev/null; then alive=1; break; fi
    done
    if [[ $alive -eq 0 ]]; then return 0; fi
    sleep 1
    waited=$((waited + 1))
  done
  warn "  some Yuruna service PIDs did not exit; re-run the installer if the repo update reports the checkout is busy."
}

# --- REGION: Preserve running service VMs
# See https://yuruna.link/429fb30b-000c
# Quitting UTM suspends every running VM it owns, not only the one the installer
# cares about, so any running service VM is a reason not to quit.
SERVICE_VM_DETECT_REASON=""
YURUNA_SERVICE_VM_NAME=(yuruna-caching-proxy-service yuruna-stash-service yuruna-pool-control-service yuruna-download-agent-service)
# The same cap the macOS host driver gives one `utmctl status` call.
UTMCTL_STATUS_TIMEOUT_SECONDS=20

# One `utmctl status` call bounded by UTMCTL_STATUS_TIMEOUT_SECONDS: prints its answer
# and returns 0, or prints nothing and returns 124 at the cap and 125 when it cannot start.
# See https://yuruna.link/4213a0b3-01b4
yuruna_utmctl_status() {
  local bin="$1" vm="$2" out pid ticks=0
  local limit_ticks=$((UTMCTL_STATUS_TIMEOUT_SECONDS * 10))
  out="$(mktemp "${TMPDIR:-/tmp}/yuruna-utmctl.XXXXXX" 2>/dev/null)" || return 125
  "$bin" status "$vm" >"$out" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if (( ticks >= limit_ticks )); then
      kill -KILL "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      rm -f "$out"
      return 124
    fi
    sleep 0.1
    ticks=$((ticks + 1))
  done
  wait "$pid" 2>/dev/null || true
  cat "$out" 2>/dev/null || true
  rm -f "$out"
  return 0
}

is_service_vm_running() {
  local state_file="$YURUNA_DIR/data/runtime/yuruna-caching-proxy-service.yml"
  if [[ -f "$state_file" ]] && command -v nc >/dev/null 2>&1; then
    local cache_ip
    cache_ip=$(grep -E '^ipAddress:' "$state_file" 2>/dev/null | head -1 \
                 | sed -E "s/^ipAddress:[[:space:]]*//; s/[\"' ]//g")
    if [[ -n "$cache_ip" ]] && nc -G 2 -z "$cache_ip" 3128 >/dev/null 2>&1; then
      SERVICE_VM_DETECT_REASON="squid answers at ${cache_ip}:3128"
      return 0
    fi
  fi

  # utmctl answers through Apple Events, so it misreports a UTM that is not running and
  # cannot be trusted to say "stopped" from a Mac that never granted Automation. No VM runs
  # without UTM, so an absent UTM process settles the question first.
  # See https://yuruna.link/429fb30b-000c
  if command -v pgrep >/dev/null 2>&1 && ! pgrep -x UTM >/dev/null 2>&1; then
    SERVICE_VM_DETECT_REASON=""
    return 1
  fi

  # UTM is up (or could not be ruled out), so the question has to be asked. The
  # link on PATH is made only further down, so a first run -- or a Mac whose link
  # was removed -- has no utmctl by name even though the bundle carries one.
  # Neither copy answering is not evidence that nothing runs: it only means the
  # state cannot be read, and an unread state preserves.
  local utmctl_bin
  utmctl_bin="$(command -v utmctl 2>/dev/null || true)"
  if [[ -z "$utmctl_bin" && -f "$UTMCTL_BUNDLE" && -x "$UTMCTL_BUNDLE" ]]; then
    utmctl_bin="$UTMCTL_BUNDLE"
  fi
  if [[ -z "$utmctl_bin" ]]; then
    SERVICE_VM_DETECT_REASON="UTM is running but no utmctl was found (not on PATH, not at $UTMCTL_BUNDLE) -- cannot confirm service VM state; preserving out of caution"
    return 0
  fi
  # Every call is bounded: on a first run with UTM up, the call below can be the
  # one that raises the Automation consent dialog, and a call stopped at its cap
  # has read nothing, so it preserves like any other unread state.
  local vm status status_rc
  for vm in "${YURUNA_SERVICE_VM_NAME[@]}"; do
    status_rc=0
    status="$(yuruna_utmctl_status "$utmctl_bin" "$vm")" || status_rc=$?
    if [[ $status_rc -eq 124 ]]; then
      SERVICE_VM_DETECT_REASON="utmctl status for $vm did not answer within ${UTMCTL_STATUS_TIMEOUT_SECONDS}s (an unanswered Automation consent dialog, or a UTM that stopped responding) -- cannot confirm service VM state; preserving out of caution"
      return 0
    fi
    if [[ $status_rc -ne 0 ]]; then
      SERVICE_VM_DETECT_REASON="utmctl status for $vm could not be started -- cannot confirm service VM state; preserving out of caution"
      return 0
    fi
    case "$status" in
      started|paused|suspended)
        SERVICE_VM_DETECT_REASON="utmctl reports $vm '$status'"
        return 0 ;;
      *OSStatus*|*"-1743"*|*"Apple Event"*|*"does not work from SSH"*)
        SERVICE_VM_DETECT_REASON="utmctl could not reach UTM (Apple Events denied) -- cannot confirm service VM state; preserving out of caution"
        return 0 ;;
      stopped|*"not found"*)
        ;;
      "")
        # An empty answer is a call that produced nothing -- killed, wedged
        # and reaped, or a client that exited before writing. It names no
        # state at all, so it cannot stand for "stopped".
        SERVICE_VM_DETECT_REASON="utmctl status for $vm returned no output -- cannot confirm service VM state; preserving out of caution"
        return 0 ;;
      *)
        SERVICE_VM_DETECT_REASON="utmctl status for $vm returned an unrecognized result ('$status'); preserving out of caution"
        return 0 ;;
    esac
  done
  SERVICE_VM_DETECT_REASON=""
  return 1
}

PRESERVE_SERVICE_VM=0
if (( YURUNA_UNATTENDED )); then
  # Avoid unattended Apple Events consent dialogs by preserving UTM without probing.
  PRESERVE_SERVICE_VM=1
elif is_service_vm_running; then
  warn "A Yuruna service VM is running (or its state is uncertain): $SERVICE_VM_DETECT_REASON."
  warn "  Skipping UTM quit + UTM cask upgrade for this run. Quitting UTM would suspend"
  warn "  every running service VM -- guests that consume the caching proxy, the stash"
  warn "  service or the pool control service then fail -- and it would also let the orphaned-bundle"
  warn "  sweep delete the cache VM's multi-GB squid spool. To upgrade UTM later: stop"
  warn "  the services (pwsh operate/service/Stop-CacheVM.ps1, operate/service/Stop-StashVM.ps1)"
  warn "  or quit UTM manually, then re-run this installer."
  PRESERVE_SERVICE_VM=1
fi

# The unattended preflight refuses live runners. The controller owns the launch record and stopping decisions.
if (( YURUNA_UNATTENDED )); then
  log "Leaving the host service and UTM running (unattended)"
else
  yuruna_require_install_mode
  log "Stopping anything that would block a repo update (runner + host service; VMs preserved)"
  capture_installer_state
  stop_yuruna_processes
  if [[ $PRESERVE_SERVICE_VM -eq 0 ]]; then
    quit_mac_app "UTM"
  fi
fi

# --- REGION: Install platform packages
# A pipe into `grep -v` reports grep's exit status, not brew's, and `|| true` then hides
# brew's verdict and its error text: a failed cask reads exactly like a successful one.
# Capture brew's status directly and replay its output in full when it fails.
brew_run() {
  local what="$1"; shift
  local out status=0
  out="$(brew "$@" 2>&1)" || status=$?
  if (( status != 0 )); then
    warn "brew $* failed (exit $status) while $what:"
    [[ -n "$out" ]] && printf '%s\n' "$out" | sed 's/^/     /' >&2
    return "$status"
  fi
  # `|| true` here discards GREP's verdict only -- brew's is already captured
  # and acted on above. It is still needed: grep exits 1 when every line it was
  # given is noise, which under `set -e` would kill the installer on the most
  # ordinary outcome there is, an up-to-date package.
  if [[ -n "$out" ]]; then
    printf '%s\n' "$out" | grep -vE "already installed|up-to-date" || true
  fi
  return 0
}

brew_ensure_formula() {
  local name="$1"
  if brew list --formula --versions "$name" >/dev/null 2>&1; then
    log "  upgrading $name (formula, if outdated)"
    # A failed UPGRADE is reported but not fatal: the installed version is still
    # on the box, and everything this script hard-requires is verified below by
    # running the tool rather than by trusting the package manager.
    brew_run "upgrading the $name formula" upgrade --formula "$name" \
      || note_issue "Homebrew could not upgrade the '$name' formula; the version already on this machine is what the rest of the install used."
  else
    log "  installing $name (formula)"
    brew_run "installing the $name formula" install --formula "$name"
  fi
}

brew_ensure_cask() {
  local name="$1" appPath="${2:-}"
  if brew list --cask --versions "$name" >/dev/null 2>&1; then
    # A brew receipt is not an app. An operator who dragged the bundle to the
    # Trash, or an upgrade that died between removing the old bundle and
    # unpacking the new one, leaves the receipt behind -- and `brew upgrade` on
    # a cask brew already believes is current then does nothing at all, so the
    # step "succeeds" against an application that is not on the disk.
    if [[ -n "$appPath" && ! -d "$appPath" ]]; then
      warn "  $name is recorded as installed but $appPath is missing -- reinstalling the cask"
      brew_run "reinstalling the $name cask" reinstall --cask "$name"
      return
    fi
    log "  upgrading $name (cask, if outdated)"
    brew_run "upgrading the $name cask" upgrade --cask "$name" \
      || note_issue "Homebrew could not upgrade the '$name' cask; the version already on this machine is what the rest of the install used."
    return 0
  fi
  if [[ -n "$appPath" && -d "$appPath" ]]; then
    # A copy the App Store installed is the App Store's to update; replacing it
    # would take it away from the channel the operator chose.
    if [[ -d "$appPath/Contents/_MASReceipt" ]]; then
      log "  $name at $appPath came from the App Store -- leaving it to the App Store's updates"
      return 0
    fi
    # A copy dragged in from the release DMG never advances on its own. The cask
    # downloads that same release, so replacing the bundle keeps its bundle id
    # and signature; the VMs live in the app's container, not in the bundle.
    log "  $name at $appPath was installed outside brew -- the cask takes it over"
    brew_run "replacing $appPath with the $name cask" install --cask --force "$name"
    return
  fi
  log "  installing $name (cask)"
  brew_run "installing the $name cask" install --cask "$name"
}

# Whether Homebrew names a newer UTM cask than the installed one. --greedy, as
# the report of newer versions asks: the cask updates itself, and brew leaves
# such a cask out otherwise. A brew that does not answer names nothing.
utm_cask_outdated() {
  brew list --cask --versions utm >/dev/null 2>&1 || return 1
  [[ -n "$(brew outdated --cask --greedy --quiet utm 2>/dev/null || true)" ]]
}

# A formula this installer adds only when a floor needs it is upgraded from then
# on like the rest, and never installed just for being listed.
brew_upgrade_if_installed() {
  local name="$1"
  brew list --formula --versions "$name" >/dev/null 2>&1 || return 0
  brew_ensure_formula "$name"
}

yuruna_require_install_mode
log "Installing / upgrading required formulae"
brew_ensure_formula git
# Floor repair chooses among the brew and .pkg copies of pwsh.
brew_ensure_formula powershell
brew_ensure_formula tesseract
brew_ensure_formula qemu
brew_ensure_formula wget
brew_ensure_formula openssl
brew_ensure_formula gh
brew_ensure_formula python
# Match the guest Node LTS major. The floor repair promotes its keg-only tools.
brew_ensure_formula node@24
# The host controller's session runs in tmux, and the runner's console in it.
brew_ensure_formula tmux
# Added by the floor repair when the system curl is below its floor.
brew_upgrade_if_installed curl

log "Installing / upgrading required casks"
if (( YURUNA_UNATTENDED )); then
  # Upgrading the cask quits UTM, which suspends every VM it runs. The newer
  # version waits for an attended run, and the record says so.
  if utm_cask_outdated; then
    note_issue "A newer UTM is available; an unattended run does not upgrade it, because upgrading quits UTM and suspends every VM it runs. Run this installer from a terminal of the desktop session to upgrade it."
    note_remark utm_upgrade_deferred
  else
    log "  leaving the UTM cask as it is (unattended; brew names no newer version)"
  fi
elif [[ ${PRESERVE_SERVICE_VM:-0} -eq 1 ]]; then
  log "  skipping UTM cask upgrade -- a service VM is running, UTM cannot be quit"
else
  # Not fatal here on purpose: the UTM verification region below decides, and it
  # can say what is actually wrong with the end state instead of relaying a
  # package-manager exit code. brew_run has already printed brew's own output.
  brew_ensure_cask utm "/Applications/UTM.app" || note_issue "The UTM cask step did not succeed -- the verification below says whether the installed UTM is still usable."
fi

# --- REGION: record_dotnet_install_location
# See https://yuruna.link/42885ada-0006
# A nested sudo pwsh reads this machine-wide location. Keep valid operator
# paths; report and back up a stale value before replacing it with Homebrew's.
record_dotnet_install_location() {
  local location_file="$1" wanted="$2" previous="" backup
  if [[ -r "$location_file" ]]; then
    previous="$(head -n 1 "$location_file" 2>/dev/null || true)"
  fi
  [[ "$previous" == "$wanted" ]] && return 0
  if [[ -n "$previous" && -d "$previous" ]]; then
    log "Keeping the .NET runtime location in $location_file: $previous (Homebrew's runtime is $wanted; a nested 'sudo pwsh' uses the kept one)"
    return 0
  fi
  if [[ -n "$previous" ]]; then
    backup="$location_file.yuruna-backup.$(date +%Y%m%d%H%M%S)"
    log "install_location: $previous -> $wanted (the recorded directory no longer exists; the previous file is kept as $backup)"
    if ! sudo -n cp -p "$location_file" "$backup"; then
      note_issue "Could not back up $location_file to $backup, so it was left unchanged ($previous)."
      return 0
    fi
  else
    log "Recording the .NET runtime location at $location_file"
  fi
  # A refused write ends an unattended run, as a host update expects of a step
  # it cannot finish; an attended run records it and goes on, because the
  # runner works without the file until a nested 'sudo pwsh' needs it.
  if ! { sudo -n mkdir -p "$(dirname "$location_file")" \
         && printf '%s\n' "$wanted" | sudo -n tee "$location_file" >/dev/null; }; then
    local repair="sudo mkdir -p $(dirname "$location_file") && echo '$wanted' | sudo tee $location_file"
    if (( ${YURUNA_UNATTENDED:-0} )); then
      die "Could not record the .NET runtime location in $location_file. Run: $repair"
    fi
    note_issue "Could not record the .NET runtime location in $location_file, so a nested 'sudo pwsh' may not find its runtime. Run: $repair"
  fi
}
if command -v pwsh >/dev/null 2>&1 && dotnet_libexec="$(brew --prefix dotnet 2>/dev/null)/libexec" \
   && [[ -d "$dotnet_libexec" ]]; then
  record_dotnet_install_location "/etc/dotnet/install_location_$(uname -m)" "$dotnet_libexec"
fi

if (( YURUNA_UNATTENDED )); then
  log "Leaving brew cleanup to an attended run (the running processes still use the PowerShell keg an upgrade replaced)"
else
  log "Running brew cleanup"
  brew cleanup --quiet || true
fi

command -v pwsh >/dev/null 2>&1 || die "pwsh not found after install."
command -v git  >/dev/null 2>&1 || die "git not found after install."

# --- REGION: UTM verification
# See https://yuruna.link/42885ada-0005
# Verify the UTM install and link utmctl onto PATH: noninteractive children need the
# system-visible link, not a shell-only PATH edit.
UTMCTL_LINK="$PATH_LINK_DIR/utmctl"
UTMCTL_LINK_DIR="$PATH_LINK_DIR"

[[ -d "$UTM_APP" ]] || die "UTM is not installed at $UTM_APP -- every VM operation needs it, so this install is not usable.
   Look for a 'brew ... failed' block earlier in this run (also in $YURUNA_INSTALL_LOG), then:
       brew install --cask utm
   or install it from https://mac.getutm.app. Re-run this installer afterwards."

[[ -x "$UTMCTL_BUNDLE" ]] || die "UTM is installed at $UTM_APP but the bundle does not carry $UTMCTL_BUNDLE, so the install is incomplete.
   Repair it with:
       brew reinstall --cask utm
   then re-run this installer."

UTMCTL_LINK_PREVIOUS="$(readlink "$UTMCTL_LINK" 2>/dev/null || true)"
if [[ "$UTMCTL_LINK_PREVIOUS" == "$UTMCTL_BUNDLE" ]]; then
  log "utmctl already on PATH: $UTMCTL_LINK -> $UTMCTL_BUNDLE"
elif (( ! YURUNA_UNATTENDED && ! YURUNA_ALL_USERS )) && utmctl_on_login_path; then
  log "utmctl resolves to $UTMCTL_BUNDLE on the PATH a login shell gets, so no link in $PATH_LINK_DIR is written (--all-users writes one)"
else
  UTMCTL_LINK_READY=1
  if [[ -e "$UTMCTL_LINK" && ! -L "$UTMCTL_LINK" ]]; then
    # A copied utmctl, or one an older UTM left, is not this installer's to
    # delete; the timestamped neighbor it moves to is the previous value.
    UTMCTL_LINK_PREVIOUS="$UTMCTL_LINK.pre-yuruna.$(date +%Y%m%d-%H%M%S)"
    warn "$UTMCTL_LINK is a real file rather than a link -- keeping it as $UTMCTL_LINK_PREVIOUS"
    if ! sudo -n mv "$UTMCTL_LINK" "$UTMCTL_LINK_PREVIOUS"; then
      note_issue "Could not move $UTMCTL_LINK aside, so it was left in place and not linked to $UTMCTL_BUNDLE. Move it by hand and re-run this installer."
      UTMCTL_LINK_READY=0
    fi
  fi
  if (( UTMCTL_LINK_READY )); then
    # The link it replaces is named with the new one, so the earlier target can
    # be put back from this line.
    log "Linking utmctl onto PATH: $UTMCTL_LINK: ${UTMCTL_LINK_PREVIOUS:-<none>} -> $UTMCTL_BUNDLE"
    # -sfn, not -sf: with a plain -sf, a target that is already a symlink to a
    # DIRECTORY makes ln create the new link INSIDE it rather than replacing it.
    sudo -n mkdir -p "$UTMCTL_LINK_DIR" && sudo -n ln -sfn "$UTMCTL_BUNDLE" "$UTMCTL_LINK" \
      || die "Could not create $UTMCTL_LINK. Run it by hand and re-run this installer:
       sudo mkdir -p $UTMCTL_LINK_DIR && sudo ln -sfn $UTMCTL_BUNDLE $UTMCTL_LINK"
  fi
fi

hash -r 2>/dev/null || true
command -v utmctl >/dev/null 2>&1 || die "$UTMCTL_LINK exists, but 'utmctl' still does not resolve by name -- $UTMCTL_LINK_DIR is not on this shell's PATH.
   The stock macOS /etc/paths lists that directory, so a shell profile here is REPLACING PATH instead of adding to it. Fix the profile, open a new terminal, and re-run this installer.
   PATH seen by this run: $PATH"

# --- REGION: PowerShell modules
# Before the installer installs the pinned gallery package, it makes sure that
# the SHA-512 of the package agrees with the pin. The gallery gives this value
# as PackageHash in base64.
# The other host installers and framework/runner/modules/Test.HostGit.psm1 use
# the same pin. The module can install the package without this script.
# Test.HostGitInstall compares all copies of the pin.
# See https://yuruna.link/429fb30b-0016
POWERSHELL_YAML_VERSION="0.4.12"
POWERSHELL_YAML_SHA512="Vc5DLyw7hLsCL6yFlSvzsdUUWmgfqoM35XmRavtKOz37GHBg3p+vWxaO/9wS8MbptzWspdUBcVRGSqAdlJmtUg=="
log "Installing required PowerShell modules"
YURUNA_MODULE_VERSION="$POWERSHELL_YAML_VERSION" YURUNA_MODULE_SHA512="$POWERSHELL_YAML_SHA512" pwsh -NoProfile -Command '
    $name = "powershell-yaml"; $version = $env:YURUNA_MODULE_VERSION; $sha512 = $env:YURUNA_MODULE_SHA512
    # A copy older than the pin is replaced by it: the pinned copy installs beside
    # the old one, and the module loader picks the highest version. A newer copy
    # is left alone.
    $newest = Get-Module -ListAvailable -Name $name -ErrorAction SilentlyContinue | Sort-Object Version -Descending | Select-Object -First 1
    if ($newest -and $newest.Version -ge [version]$version) {
        Write-Output "  powershell-yaml $($newest.Version) already installed"
    } else {
        if ($newest) { Write-Output "  replacing powershell-yaml $($newest.Version) with the pinned $version (CurrentUser scope)" }
        else { Write-Output "  installing powershell-yaml $version (CurrentUser scope)" }
        $package = Join-Path ([IO.Path]::GetTempPath()) ("yuruna-$name-" + [guid]::NewGuid().ToString("N") + ".nupkg")
        try {
            Invoke-WebRequest -Uri "https://www.powershellgallery.com/api/v2/package/$name/$version" -OutFile $package -TimeoutSec 300 -ErrorAction Stop | Out-Null
            $actual = [Convert]::ToBase64String([Security.Cryptography.SHA512]::HashData([IO.File]::ReadAllBytes($package)))
            if ($actual -cne $sha512) { throw "the package SHA-512 $actual does not match the pinned $sha512" }
            $data = if ($env:XDG_DATA_HOME) { $env:XDG_DATA_HOME } else { Join-Path $HOME ".local/share" }
            $nameDir = Join-Path $data "powershell/Modules/$name"
            $staging = Join-Path $nameDir (".$version." + [guid]::NewGuid().ToString("N") + ".staging")
            $stagingFull = [IO.Path]::GetFullPath($staging) + [IO.Path]::DirectorySeparatorChar
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $zip = [IO.Compression.ZipFile]::OpenRead($package)
            try {
                foreach ($entry in $zip.Entries) {
                    $relative = [uri]::UnescapeDataString($entry.FullName)
                    if (-not $entry.Name -or $relative -eq "[Content_Types].xml" -or $relative -like "_rels/*" -or $relative -like "package/*" -or ($relative -notmatch "/" -and $relative -like "*.nuspec")) { continue }
                    $destination = [IO.Path]::GetFullPath((Join-Path $staging $relative))
                    if (-not $destination.StartsWith($stagingFull, [StringComparison]::Ordinal)) { throw "package entry $($entry.FullName) escapes the module directory" }
                    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination))
                    [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $destination, $false)
                }
            } finally { $zip.Dispose() }
            $target = Join-Path $nameDir $version
            if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Recurse -Force }
            [IO.Directory]::Move($staging, $target)
        } catch {
            if ($staging) { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue }
            Write-Warning "  installing powershell-yaml $version failed: $($_.Exception.Message)"
            Write-Warning "  Invoke-ProjectCycle.ps1 will refuse to run until this is fixed."
            exit 1
        } finally {
            Remove-Item -LiteralPath $package -Force -ErrorAction SilentlyContinue
        }
    }
' || note_issue "Installing the powershell-yaml module reported an error; the harness needs it to read any YAML config. Re-run this installer, or install it by hand with: pwsh -Command 'Install-Module powershell-yaml -RequiredVersion $POWERSHELL_YAML_VERSION -Scope CurrentUser'"

# --- REGION: Preserve checkout state
# See https://yuruna.link/429fb30b-0012
TEST_STATUS_SUBDIRS=(runtime perf log extension captures ssh image vms lab-storage work)
CONFIG_STORE_SUBDIRS=(config/current config/previous vault/current vault/previous)

# --- REGION: Tolerate a v / no-v tag mismatch
# See https://yuruna.link/429fb30b-0007
# Reserve stdout for the resolved ref.
resolve_yuruna_ref() {
  local remote="$1" ref="$2" variant=""
  if [[ -z "$remote" || -z "$ref" ]]; then printf '%s' "$ref"; return 0; fi
  if   [[ "$ref" =~ ^v([0-9]{4}\.[0-9]{2}\.[0-9]{2}(\.[0-9]+)?)$ ]]; then variant="${BASH_REMATCH[1]}"
  elif [[ "$ref" =~ ^([0-9]{4}\.[0-9]{2}\.[0-9]{2}(\.[0-9]+)?)$  ]]; then variant="v$ref"
  else printf '%s' "$ref"; return 0; fi
  if GIT_TERMINAL_PROMPT=0 git ls-remote --exit-code "$remote" "refs/tags/$ref" "refs/heads/$ref" >/dev/null 2>&1; then
    printf '%s' "$ref"; return 0
  fi
  if GIT_TERMINAL_PROMPT=0 git ls-remote --exit-code "$remote" "refs/tags/$variant" "refs/heads/$variant" >/dev/null 2>&1; then
    warn "Requested ref '$ref' not found on $remote; using existing variant '$variant' (canonical Yuruna release tags are bare CalVer, no 'v')."
    printf '%s' "$variant"; return 0
  fi
  warn "Neither '$ref' nor '$variant' resolves on $remote -- the pinned release tag may not be published yet. To install the latest unreleased code, re-run with YURUNA_BRANCH=main."
  printf '%s' "$ref"
}

# --- REGION: Development repo pulls latest main, not a release tag
# See https://yuruna.link/429fb30b-0008
use_dev_branch_if_needed() {
  local basename="$1"
  if [[ "$basename" == "yurunadev" && "$YURUNA_BRANCH_EXPLICIT" -eq 0 && "$YURUNA_BRANCH" != "main" ]]; then
    # Interpolate the private source name to keep it out of shipped catalog text.
    log "  $basename is a development repo (tagged only at release) -- tracking latest 'main' instead of '$YURUNA_BRANCH'"
    YURUNA_BRANCH="main"
  fi
}

# --- REGION: Checkout repair helpers
# Keep these Bash 3.2 helpers equivalent to the Ubuntu installer.

# A collision would move the checkout inside the backup directory.
unique_backup_path() {
  local base candidate n=1
  base="$1.backup.$(date +%Y-%m-%d.%H-%M-%S)"
  candidate="$base"
  while [[ -e "$candidate" || -L "$candidate" ]]; do
    candidate="$base.$n"
    n=$(( n + 1 ))
  done
  printf '%s\n' "$candidate"
}

# --- REGION: carry_test_status
# See https://yuruna.link/429fb30b-0012
carry_test_status() {
  local from="$1" dst="$YURUNA_DIR" sub destination
  local -a state_paths=()
  if [[ -d "$from/data" ]]; then
    log "Moving data runtime state from $1"
    for sub in "${TEST_STATUS_SUBDIRS[@]}"; do state_paths+=("data/$sub"); done
  fi
  for sub in "${CONFIG_STORE_SUBDIRS[@]}"; do state_paths+=("$sub"); done
  for sub in "${state_paths[@]}"; do
    [[ -d "$from/$sub" ]] || continue
    destination="$dst/$sub"
    if [[ -e "$destination" || -L "$destination" ]]; then
      note_issue "Did not move $sub from $1: the fresh clone already has $destination. The state is still at $from/$sub."
    elif ! ( umask 077; mkdir -p "${destination%/*}" && mv "$from/$sub" "$destination" ); then
      note_issue "Could not move $sub from $1 into the fresh clone; it is still at $from/$sub."
    fi
  done
}

# Put the previous checkout back if cloning fails, keeping the host usable.
reclone_checkout() {
  local backup="$1" remote="$2"
  log "Cloning fresh Yuruna into $YURUNA_DIR from $remote"
  if git clone --branch "$YURUNA_BRANCH" "$remote" "$YURUNA_DIR"; then
    carry_test_status "$backup"
    return 0
  fi
  rm -rf "$YURUNA_DIR" 2>/dev/null || true
  # Something still at the path would take the moved checkout inside it.
  if [[ ! -e "$YURUNA_DIR" && ! -L "$YURUNA_DIR" ]] && mv "$backup" "$YURUNA_DIR"; then
    YURUNA_BACKUP_CREATED=""
    note_issue "Re-cloning from $remote ('$YURUNA_BRANCH') failed, so the previous checkout was put back at $YURUNA_DIR and used as-is. Re-run the installer once the remote and the ref are reachable."
    return 0
  fi
  die "Re-cloning from $remote failed and the previous checkout could not be put back. It is at $backup, with its data runtime state inside."
}

# A failed rebuild can leave an empty index. Restore it from HEAD and tell the
# operator how to retry once the lock is gone.
renormalize_checkout() {
  log "Renormalizing repo line endings (per .gitattributes)"
  git -C "$YURUNA_DIR" config core.autocrlf input \
    || warn "  could not set core.autocrlf in $YURUNA_DIR -- continuing."
  if ! git -C "$YURUNA_DIR" config --get-all include.path 2>/dev/null \
       | grep -Fx '../.gitconfig.yuruna' >/dev/null; then
    if git -C "$YURUNA_DIR" config --local --add include.path '../.gitconfig.yuruna'; then
      log "  Enabled pull.rebase via .gitconfig.yuruna include"
    else
      warn "  could not add the .gitconfig.yuruna include to $YURUNA_DIR -- continuing."
    fi
  fi
  git -C "$YURUNA_DIR" update-index --refresh >/dev/null 2>&1 || true
  if ! git -C "$YURUNA_DIR" diff-index --quiet HEAD -- 2>/dev/null; then
    warn "  Working tree has uncommitted changes -- only renormalizing the index."
    git -C "$YURUNA_DIR" add --renormalize . || true
    warn "  After resolving local changes, run: git checkout HEAD -- ."
  elif git -C "$YURUNA_DIR" rm -r --cached --quiet . \
       && git -C "$YURUNA_DIR" reset --hard HEAD >/dev/null; then
    log "  Working tree rebuilt under current .gitattributes (LF for *.sh, etc.)"
  else
    git -C "$YURUNA_DIR" reset --quiet HEAD 2>/dev/null || true
    note_issue "Could not rebuild $YURUNA_DIR under .gitattributes; another git process may hold .git/index.lock, or a crashed one left it behind. Once it is free, run: git -C '$YURUNA_DIR' reset --hard HEAD"
  fi
}

# --- REGION: Clone / update the repo
yuruna_require_install_mode
# The unattended controller owns source selection, including pins and -NoGitPull.
YURUNA_BACKUP_CREATED=""
mkdir -p "$(dirname "$YURUNA_DIR")"
if (( YURUNA_UNATTENDED )); then
  log "Using the checkout at $YURUNA_DIR as it is (unattended: no fetch, pull, clone or renormalize)"
elif [[ -d "$YURUNA_DIR/.git" ]]; then
  log "Updating existing Yuruna checkout at $YURUNA_DIR"
  actual_remote="$(git -C "$YURUNA_DIR" remote get-url origin 2>/dev/null || true)"
  remote_normalized="${actual_remote%/}"
  remote_basename="$(basename "${remote_normalized%.git}" 2>/dev/null || true)"
  log "  remote : ${actual_remote:-<none>}"

  skip_pull=0
  if [[ "$remote_basename" == "yurunadev" ]]; then
    if ! GIT_TERMINAL_PROMPT=0 git ls-remote --exit-code "$actual_remote" HEAD >/dev/null 2>&1; then
      warn ""
      warn "========"
      warn "  $actual_remote requires GitHub authentication to pull, and"
      warn "  the current credentials don't grant access (or no credentials"
      warn "  are configured)."
      warn ""
      warn "  Authenticate first, then re-run this installer:"
      warn "    gh auth login     # interactive GitHub CLI sign-in"
      warn "    # OR configure an SSH key with read access to the repo"
      warn ""
      warn "  Continuing this run WITHOUT updating $YURUNA_DIR --"
      warn "  existing on-disk content will be used as-is."
      warn "========"
      warn ""
      skip_pull=1
    fi
  fi

  if [[ $skip_pull -eq 0 ]]; then
    use_dev_branch_if_needed "$remote_basename"
    YURUNA_BRANCH="$(resolve_yuruna_ref "$actual_remote" "$YURUNA_BRANCH")"
    # Force tags shared between public and development origins to match the remote.
    if ! git -C "$YURUNA_DIR" fetch --tags --force origin; then
      warn "git fetch reported rejected/partial tag updates -- continuing; checkout/pull below will surface anything fatal."
    fi
    # A checkout blocked by local edits needs the same re-clone recovery as a failed pull.
    if ! { git -C "$YURUNA_DIR" checkout "$YURUNA_BRANCH" \
           && git -C "$YURUNA_DIR" pull --ff-only origin "$YURUNA_BRANCH"; }; then
      YURUNA_BACKUP_DIR="$(unique_backup_path "$YURUNA_DIR")"
      warn "git pull --ff-only failed -- moving the existing checkout aside and re-cloning."
      warn "  from: $YURUNA_DIR"
      warn "  to:   $YURUNA_BACKUP_DIR"
      if ! mv "$YURUNA_DIR" "$YURUNA_BACKUP_DIR"; then
        die "Could not move '$YURUNA_DIR' to '$YURUNA_BACKUP_DIR'. Close any shells / editors / Finder windows holding the path open and re-run this installer."
      fi
      YURUNA_BACKUP_CREATED="$YURUNA_BACKUP_DIR"
      reclone_remote="${actual_remote:-$YURUNA_REPO}"
      reclone_checkout "$YURUNA_BACKUP_DIR" "$reclone_remote"
    fi
  fi
else
  clone_basename="$(basename "${YURUNA_REPO%/}" 2>/dev/null || true)"
  clone_basename="${clone_basename%.git}"
  use_dev_branch_if_needed "$clone_basename"
  YURUNA_BRANCH="$(resolve_yuruna_ref "$YURUNA_REPO" "$YURUNA_BRANCH")"
  log "Cloning Yuruna into $YURUNA_DIR from $YURUNA_REPO"
  git clone --branch "$YURUNA_BRANCH" "$YURUNA_REPO" "$YURUNA_DIR"
fi

# --- REGION: Renormalize line endings under .gitattributes
if (( ! YURUNA_UNATTENDED )) && [[ -d "$YURUNA_DIR/.git" ]]; then
  renormalize_checkout
fi

# --- REGION: Pin to the current release
# Opt-in through PIN_VERSION=1 or --pin-version.
# See https://yuruna.link/429fb30b-0006
if [[ "$PIN_VERSION" != "0" && "$YURUNA_BRANCH_EXPLICIT" -eq 0 && "$YURUNA_UNATTENDED" -eq 0 && -d "$YURUNA_DIR/.git" ]]; then
  if [[ -f "$YURUNA_DIR/VERSION" ]]; then
    pin_tag="$(tr -d '[:space:]' < "$YURUNA_DIR/VERSION")"
    log "Pinning to release $pin_tag (from VERSION) -- this host will NOT auto-update"
    if ! git -C "$YURUNA_DIR" checkout "$pin_tag"; then
      warn "Could not check out '$pin_tag' (the release tag may not be published yet) -- leaving the host on 'main' (it will auto-update). Re-run with PIN_VERSION=1 after the tag is cut, or set YURUNA_BRANCH=<tag>."
    fi
  else
    warn "No VERSION file in $YURUNA_DIR -- cannot resolve a release to pin; leaving the host on 'main'."
  fi
fi
restore_installer_state

# --- REGION: Seed test.config.yml from template
TEST_DIR="$YURUNA_DIR/operate"
( umask 077
  for directory in "${CONFIG_STORE_SUBDIRS[@]}"; do mkdir -p "$YURUNA_DIR/$directory"; done
  config="$YURUNA_DIR/config/current/test.config.yml"
  template="$YURUNA_DIR/config/template/test.config.yml.template"
  if [[ ! -e "$config" && ! -L "$config" && -f "$template" ]]; then
    log "Creating config/current/test.config.yml from template (review before running tests)"
    cp -n "$template" "$config"
  fi
)

# --- REGION: Baseline reset: remove test-* VMs
yuruna_require_install_mode
# Unattended, skipped: a cycle that ended has removed its VMs, a VM kept for
# diagnosis must stay, and the VMs of a cycle the update ended are the next
# cycle's to remove.
REMOVE_TEST_VMS="$YURUNA_DIR/operate/Remove-TestVM.ps1"
if (( YURUNA_UNATTENDED )); then
  log "Leaving test-* VMs to the next cycle (unattended)"
elif [[ -f "$REMOVE_TEST_VMS" ]]; then
  log "Removing test-* VMs left over from previous cycles (cache VM preserved)"
  pwsh -NoLogo -NoProfile -File "$REMOVE_TEST_VMS" || \
    warn "Remove-TestVM.ps1 exited non-zero; continuing install."
else
  warn "Remove-TestVM.ps1 not found at $REMOVE_TEST_VMS -- skipping test-VM cleanup."
fi

# --- REGION: Test modules
# Pester 6 and PSScriptAnalyzer. The version policy lives in framework/tools/Install-TestModule.ps1,
# shared by the installer of every host platform, so it runs once the checkout exists.
# Each MODULE-ISSUE line it prints reaches the closing summary; a missing test module
# does not stop the install.
install_test_modules() {
  local script="$YURUNA_DIR/framework/tools/Install-TestModule.ps1" out rc=0 line
  if [[ ! -f "$script" ]]; then
    warn "framework/tools/Install-TestModule.ps1 not found under $YURUNA_DIR -- skipping the test modules."
    return 0
  fi
  log "Installing the PowerShell modules the tests need (Pester 6, PSScriptAnalyzer)"
  out="$(pwsh -NoLogo -NoProfile -File "$script" 2>&1)" || rc=$?
  while IFS= read -r line; do
    case "$line" in
      'MODULE-ISSUE: '*) note_issue "${line#MODULE-ISSUE: }" ;;
      *) if [[ -n "$line" ]]; then printf '%s\n' "$line"; fi ;;
    esac
  done <<< "$out"
  if (( rc != 0 )); then
    note_issue "framework/tools/Install-TestModule.ps1 could not run (exit $rc), so Pester 6 and PSScriptAnalyzer may be missing -- see the output above."
  fi
}
install_test_modules

# --- REGION: Minimum version repair
# See https://yuruna.link/429fb30b-0029
# Repair managed tools in up to two passes before reporting remaining issues.
FLOOR_TOOL_LIST="PowerShell,git,qemu-img,wget,tesseract,curl,python3,node,npm"

# Read the first version token from --version. An unusable binary returns none.
tool_version() {
  local bin="$1"
  [[ -n "$bin" && -x "$bin" ]] || return 1
  "$bin" --version 2>/dev/null | head -3 | grep -oE '[0-9]+(\.[0-9]+){1,3}' | head -1
}

# Compare version fields numerically so 8.21.0 sorts above 8.7.1.
version_ge() {
  [[ -n "$1" ]] || return 1
  [[ -n "$2" ]] || return 0
  [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | head -1)" == "$2" ]]
}

# The binary a Homebrew formula provides, whether or not brew linked it: a
# keg-only formula is installed and unlinked BY DESIGN, so `command -v` is not
# the question to ask about it.
brew_formula_binary() {
  local formula="$1" cmd="$2" prefix
  prefix="$(brew --prefix --installed "$formula" 2>/dev/null || true)"
  [[ -n "$prefix" && -x "$prefix/bin/$cmd" ]] || return 1
  printf '%s\n' "$prefix/bin/$cmd"
}

# A pin is a deliberate "hold this version", and it is also the one state in
# which `brew upgrade` reports success while changing nothing. Lifted only for a
# formula whose version is already failing a floor, and said out loud. An
# unattended run never lifts it: the pin is the operator's, so it stays and the
# formula below its floor is an issue, recorded once however many repair passes
# meet it. The non-zero status tells the caller to skip the upgrade, which a pin
# holds back and brew would report as a failure.
brew_unpin_if_pinned() {
  local formula="$1"
  brew list --pinned 2>/dev/null | grep -qx "$formula" || return 0
  if (( ${YURUNA_UNATTENDED:-0} )); then
    case " ${_yuruna_pins_reported:-} " in
      *" $formula "*) ;;
      *)
        note_issue "The '$formula' formula is pinned below its required version; an unattended run leaves the pin. Lift it with 'brew unpin $formula' and re-run this installer."
        _yuruna_pins_reported="${_yuruna_pins_reported:-} $formula"
        ;;
    esac
    return 1
  fi
  log "  unpinning the '$formula' formula -- a pin is why 'brew upgrade' left it where it was"
  brew unpin "$formula" >/dev/null 2>&1 || warn "  could not unpin '$formula'"
}

# Make `<cmd>` resolve to the newest copy this Mac carries. Extra arguments are
# install locations no package manager reports (Microsoft's PowerShell .pkg
# lands outside every Homebrew prefix).
prefer_newest_binary() {
  local cmd="$1" formula="$2"; shift 2
  local link="$PATH_LINK_DIR/$cmd"
  local current="" current_ver="" best="" best_ver="" cand cand_ver
  local brew_bin="" brew_ver="" brew_link keep now now_ver link_ver="" link_stale=0 previous

  current="$(command -v "$cmd" 2>/dev/null || true)"
  brew_bin="$(brew_formula_binary "$formula" "$cmd" || true)"
  [[ -n "$current" ]] && current_ver="$(tool_version "$current" || true)"
  [[ -n "$brew_bin" ]] && brew_ver="$(tool_version "$brew_bin" || true)"

  # Homebrew's copy first, so it wins a tie: its opt path follows every upgrade,
  # and a tie that went to a link pointing into the same keg would read as an
  # older Homebrew copy below.
  for cand in "$brew_bin" "$current" "$link" "$@"; do
    [[ -n "$cand" ]] || continue
    cand_ver="$(tool_version "$cand" || true)"
    [[ -n "$cand_ver" ]] || continue
    if [[ -z "$best_ver" ]] || ! version_ge "$best_ver" "$cand_ver"; then
      best="$cand"; best_ver="$cand_ver"
    fi
  done
  if [[ -z "$best" ]]; then
    warn "  no runnable '$cmd' to promote -- nothing on this Mac answers --version"
    return 1
  fi
  # This shell ran `brew shellenv`; the host service and the runner's children
  # did not, and resolve the name through the link directory. A link there that
  # answers older than the best copy (Microsoft's .pkg links one) is what they
  # run, whatever this shell resolves.
  if [[ -x "$link" ]]; then
    link_ver="$(tool_version "$link" || true)"
    if [[ -z "$link_ver" ]] || ! version_ge "$link_ver" "$best_ver"; then link_stale=1; fi
  fi
  if (( link_stale == 0 )) && [[ -n "$current_ver" ]] && version_ge "$current_ver" "$best_ver"; then
    log "  '$cmd' already resolves to the newest copy here: $current_ver ($current)"
    return 0
  fi

  if (( link_stale )); then
    log "  $link answers ${link_ver:-nothing}, older than $best_ver at $best -- shells that never ran 'brew shellenv' resolve '$cmd' there"
  else
    log "  '$cmd' resolves to ${current_ver:-nothing} (${current:-not on PATH}); this Mac carries $best_ver at $best"
  fi
  previous="$(readlink "$link" 2>/dev/null || true)"
  if [[ "$best" != "$link" && "$previous" != "$best" ]]; then
    if [[ -e "$link" && ! -L "$link" ]]; then
      # A real binary someone put there is not this installer's to delete, and
      # a timestamped neighbor is a state the operator can walk back from.
      keep="$link.pre-yuruna.$(date +%Y%m%d-%H%M%S)"
      warn "  $link is a real file rather than a link -- keeping it as $keep"
      sudo -n mv "$link" "$keep" \
        || { note_issue "Could not move $link aside, so '$cmd' still resolves to ${current_ver:-nothing}. Move it by hand and re-run this installer."; return 1; }
      previous="$keep"
    fi
    # The value it replaces is named with the new one -- the earlier link
    # target, or where a real file was moved -- so it can be put back from
    # this line.
    log "  linking $cmd $best_ver onto PATH: $link: ${previous:-<none>} -> $best"
    # -sfn, not -sf: with a plain -sf, a target that is already a symlink to a
    # DIRECTORY makes ln create the new link INSIDE it rather than replacing it.
    sudo -n mkdir -p "$PATH_LINK_DIR" && sudo -n ln -sfn "$best" "$link" \
      || { note_issue "Could not create $link, so '$cmd' still resolves to ${current_ver:-nothing}. Run 'sudo ln -sfn $best $link' and re-run this installer."; return 1; }
  fi

  # A Homebrew-linked copy that is OLDER than the best one keeps winning
  # whatever the link above says: `brew shellenv` puts $(brew --prefix)/bin
  # ahead of /usr/local/bin. Unlinking leaves the keg installed -- `brew link`
  # puts it back -- and is the only way the newer copy becomes reachable by name
  # in this shell as well as in the ones that never ran shellenv.
  if [[ -n "$brew_bin" && "$brew_bin" != "$best" ]] && ! version_ge "$brew_ver" "$best_ver"; then
    brew_link="$(brew --prefix)/bin/$cmd"
    if [[ -e "$brew_link" || -L "$brew_link" ]]; then
      log "  unlinking Homebrew's '$formula': its $cmd is older than $best_ver and sits ahead of $link on PATH"
      brew unlink "$formula" >/dev/null 2>&1 || warn "  could not unlink '$formula'"
    fi
  fi

  hash -r 2>/dev/null || true
  now="$(command -v "$cmd" 2>/dev/null || true)"
  now_ver=""
  [[ -n "$now" ]] && now_ver="$(tool_version "$now" || true)"
  log "  '$cmd' now resolves to ${now_ver:-nothing} (${now:-not on PATH})"
}

repair_brew_tool() {
  local cmd="$1" formula="$2"
  log "  repairing '$cmd' through the '$formula' formula"
  if brew_unpin_if_pinned "$formula"; then brew_ensure_formula "$formula"; fi
  prefer_newest_binary "$cmd" "$formula"
}

# Upgrade the Homebrew formula, or install it beside Microsoft's .pkg or an older
# cask; the promotion picks the copy the name runs. Homebrew no longer carries a
# PowerShell cask, so the formula is the one build this repair can add.
# See https://yuruna.link/429fb30b-0029
repair_powershell() {
  local round="$1"
  log "  repairing 'pwsh' through the 'powershell' formula (repair pass $round)"
  if brew_unpin_if_pinned powershell; then brew_ensure_formula powershell; fi
  # Microsoft's .pkg installs outside every Homebrew prefix and is invisible to
  # `brew --prefix`, so its location is named here.
  prefer_newest_binary pwsh powershell /usr/local/microsoft/powershell/7/pwsh
}

# Which repair a requirement line asks for. The report names the tool first.
# AES-GCM is a property of the PowerShell runtime rather than a tool of its own,
# so it repairs as PowerShell -- and disappears with it.
requirement_repair_key() {
  case "$1" in
    PowerShell*|AES-GCM*) printf 'powershell\n' ;;
    curl*)                printf 'curl\n' ;;
    git*)                 printf 'git\n' ;;
    wget*)                printf 'wget\n' ;;
    tesseract*)           printf 'tesseract\n' ;;
    qemu-img*)            printf 'qemu-img\n' ;;
    python3*)             printf 'python3\n' ;;
    node*)                printf 'node\n' ;;
    npm*)                 printf 'npm\n' ;;
    *) return 1 ;;
  esac
}

# The command name a repair key is judged on, for the closing report.
requirement_key_command() {
  case "$1" in
    powershell) printf 'pwsh\n' ;;
    *)          printf '%s\n' "$1" ;;
  esac
}

run_requirement_repair() {
  local key="$1" round="$2"
  case "$key" in
    powershell) repair_powershell "$round" ;;
    curl)       repair_brew_tool curl curl ;;
    git)        repair_brew_tool git git ;;
    wget)       repair_brew_tool wget wget ;;
    tesseract)  repair_brew_tool tesseract tesseract ;;
    qemu-img)   repair_brew_tool qemu-img qemu ;;
    python3)    repair_brew_tool python3 python ;;
    node|npm)   repair_brew_tool "$key" node@24 ;;
    *) return 1 ;;
  esac
}

# Runs the floor check once, leaving its output in floor_out and its exit status
# in floor_rc (globals, as everything in this region is, for bash 3.2). With
# -WarnOnly the check exits 0 whenever it ran, so any other status means it could
# not run -- a missing powershell-yaml module is the usual cause -- and its
# silence then says nothing about the versions. NO_COLOR keeps pwsh's error text
# free of escape codes, since it is printed for the operator when that happens.
requirement_issue_check() {
  floor_rc=0
  floor_out="$(NO_COLOR=1 pwsh -NoProfile -File "$YURUNA_DIR/framework/automation/Test-Requirement.ps1" \
       -Tool "$FLOOR_TOOL_LIST" -WarnOnly 2>&1)" || floor_rc=$?
}

# Check, repair, check again. Arrays stay global rather than `local`: the bash
# macOS ships as /bin/bash is 3.2, where a local array declaration is a syntax
# error, and this function is called once.
bring_tools_to_required_versions() {
  log "Checking installed versions against the required floors"
  floor_round=0
  floor_issues=()
  # Two repair passes, then report. The second retries what the first left
  # short, such as an upgrade that failed once; a third would only repeat the
  # second against a floor no build on this Mac can reach, which is the
  # operator's to decide about, not this script's to loop on.
  while :; do
    floor_issues=()
    requirement_issue_check
    if (( floor_rc != 0 )); then
      # Printed whole: a last line cut from pwsh's wrapped error names nothing.
      printf '%s\n' "$floor_out" >&2
      note_issue "The minimum versions could not be checked: framework/automation/Test-Requirement.ps1 exited $floor_rc, with its output printed above. A missing powershell-yaml module is the usual cause; install it with: pwsh -Command 'Install-Module powershell-yaml -RequiredVersion $POWERSHELL_YAML_VERSION -Scope CurrentUser', then re-run this installer."
      return 0
    fi
    while IFS= read -r floor_line; do
      [[ -n "$floor_line" ]] && floor_issues+=("$floor_line")
    done <<< "$(printf '%s\n' "$floor_out" | sed -n 's/^REQUIREMENT-ISSUE: //p')"
    if (( ${#floor_issues[@]} == 0 )); then
      log "  every managed tool meets its required version"
      break
    fi
    if (( floor_round >= 2 )); then break; fi
    floor_round=$(( floor_round + 1 ))
    log "Bringing ${#floor_issues[@]} tool(s) up to the required versions (pass $floor_round)"
    floor_keys=()
    for floor_line in "${floor_issues[@]}"; do
      floor_key="$(requirement_repair_key "$floor_line" || true)"
      [[ -n "$floor_key" ]] || continue
      case " ${floor_keys[*]:-} " in *" $floor_key "*) continue ;; esac
      floor_keys+=("$floor_key")
    done
    if (( ${#floor_keys[@]} == 0 )); then break; fi
    for floor_key in "${floor_keys[@]}"; do
      run_requirement_repair "$floor_key" "$floor_round" || true
    done
    hash -r 2>/dev/null || true
  done
  # What survived two repair passes. The binary each name resolves to is named
  # with it: a floor no package on this Mac can reach and a newer copy that
  # something ahead on PATH is hiding read identically without it.
  if (( ${#floor_issues[@]} > 0 )); then
    for floor_line in "${floor_issues[@]}"; do
      floor_key="$(requirement_repair_key "$floor_line" || true)"
      floor_note=""
      if [[ -n "$floor_key" ]]; then
        floor_cmd="$(requirement_key_command "$floor_key")"
        floor_bin="$(command -v "$floor_cmd" 2>/dev/null || true)"
        if [[ -n "$floor_bin" ]]; then
          floor_note=" ('$floor_cmd' resolves to $floor_bin after the repair passes)"
        fi
      fi
      note_issue "$floor_line$floor_note"
    done
  fi
}

# Every run, not only when a floor fails: the formula is upgraded in place above,
# but a copy Microsoft's .pkg linked into the link directory keeps answering for
# every caller that never ran `brew shellenv` until it is replaced there.
if command -v pwsh >/dev/null 2>&1; then
  log "Making the newest PowerShell on this Mac the one 'pwsh' runs"
  prefer_newest_binary pwsh powershell /usr/local/microsoft/powershell/7/pwsh || true
  hash -r 2>/dev/null || true
fi
# Check the service PATH link even when this shell already finds the newer keg.
prefer_newest_binary tesseract tesseract || true

if command -v pwsh >/dev/null 2>&1 && [[ -f "$YURUNA_DIR/framework/automation/Test-Requirement.ps1" ]]; then
  bring_tools_to_required_versions
fi

# --- REGION: Newer versions available
# See https://yuruna.link/429fb30b-003c
# The upgrades above have run, so a tool listed here is one its own source still
# offers newer than what this Mac runs: deferred on purpose (UTM while a service
# VM runs), held by a brew pin, or a copy no package manager here owns. Advisory:
# it never fails the run, and a source that cannot be asked reads as unknown,
# never as current.
REPORT_BREW_FORMULAE="git powershell tesseract qemu wget openssl gh python node@24 tmux curl"
REPORT_BREW_CASKS="utm"

# One "name<TAB>installed<TAB>available<TAB>pinned" row per outdated entry, read
# from brew's JSON. `brew outdated` exits 1 whenever a named package IS outdated,
# so its status says nothing about whether it answered; the JSON does.
brew_outdated_rows() {
  local kind="$1" json
  shift
  (( $# > 0 )) || return 0
  if [[ "$kind" == "cask" ]]; then
    json="$(brew outdated --json=v2 --cask --greedy "$@" 2>/dev/null || true)"
  else
    json="$(brew outdated --json=v2 --formula "$@" 2>/dev/null || true)"
  fi
  [[ -n "$json" ]] || return 1
  # The script goes in as one argument: `-Command -` reads stdin as a console
  # would and prints terminal-mode escapes in place of the rows.
  local script=""
  read -r -d '' script <<'YURUNA_BREW_OUTDATED_PS' || true
  $ErrorActionPreference = 'Stop'
  $doc = $env:YURUNA_BREW_OUTDATED | ConvertFrom-Json
  foreach ($entry in @($doc.formulae) + @($doc.casks)) {
      if ($null -eq $entry) { continue }
      "{0}`t{1}`t{2}`t{3}" -f $entry.name, (@($entry.installed_versions) -join ','), $entry.current_version, ([bool]$entry.pinned).ToString().ToLowerInvariant()
  }
YURUNA_BREW_OUTDATED_PS
  YURUNA_BREW_OUTDATED="$json" pwsh -NoProfile -NonInteractive -Command "$script"
}

# The pwsh a caller runs when Homebrew does not own it: this shell's, and the one
# in the link directory that shells without `brew shellenv` resolve. A Homebrew
# copy is left to `brew outdated`.
non_brew_pwsh_paths() {
  local cand target seen=""
  for cand in "$(command -v pwsh 2>/dev/null || true)" "$PATH_LINK_DIR/pwsh"; do
    [[ -n "$cand" && -x "$cand" ]] || continue
    target="$(readlink "$cand" 2>/dev/null || printf '%s' "$cand")"
    case "$target" in */Cellar/powershell/*|*/opt/powershell/*) continue ;; esac
    case " $seen " in *" $target "*) continue ;; esac
    seen="$seen $target"
    printf '%s\n' "$cand"
  done
}

# PowerShell's newest release, from the redirect GitHub answers for "latest".
github_latest_pwsh() {
  local url tag
  url="$(curl -fsSLI -o /dev/null -w '%{url_effective}' --max-time 20 \
    "https://github.com/PowerShell/PowerShell/releases/latest" 2>/dev/null)" || return 1
  tag="${url##*/}"
  [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  printf '%s\n' "${tag#v}"
}

# "name<TAB>installed<TAB>pinned" for each module installed older than its pin.
# This script specifies the version of powershell-yaml. The file
# framework/tools/Install-TestModule.ps1 in the checkout specifies the version of
# PSScriptAnalyzer.
module_rows_below_pin() {
  local script=""
  read -r -d '' script <<'YURUNA_MODULE_PIN_PS' || true
  $ErrorActionPreference = 'Stop'
  $pins = [ordered]@{ 'powershell-yaml' = $env:YURUNA_YAML_PIN }
  if (Test-Path -LiteralPath $env:YURUNA_TEST_MODULE_SCRIPT) {
      $text = Get-Content -LiteralPath $env:YURUNA_TEST_MODULE_SCRIPT -Raw
      $match = [regex]::Match($text, "(?m)^\s*'PSScriptAnalyzer'\s*=\s*@\{\s*Version\s*=\s*'([^']+)'")
      if ($match.Success) { $pins['PSScriptAnalyzer'] = $match.Groups[1].Value }
  }
  foreach ($name in $pins.Keys) {
      $have = Get-Module -ListAvailable -Name $name -ErrorAction SilentlyContinue | Sort-Object Version -Descending | Select-Object -First 1
      if ($have -and $have.Version -lt [version]$pins[$name]) { "{0}`t{1}`t{2}" -f $name, $have.Version, $pins[$name] }
  }
YURUNA_MODULE_PIN_PS
  YURUNA_YAML_PIN="$POWERSHELL_YAML_VERSION" \
  YURUNA_TEST_MODULE_SCRIPT="$YURUNA_DIR/framework/tools/Install-TestModule.ps1" \
    pwsh -NoProfile -NonInteractive -Command "$script"
}

report_newer_versions() {
  local name have want pinned path latest rows reason lines="" unknown=""
  local formulae="" casks=""
  for name in $REPORT_BREW_FORMULAE; do
    if brew list --formula --versions "$name" >/dev/null 2>&1; then formulae="$formulae $name"; fi
  done
  for name in $REPORT_BREW_CASKS; do
    if brew list --cask --versions "$name" >/dev/null 2>&1; then casks="$casks $name"; fi
  done
  # shellcheck disable=SC2086 # the lists are words on purpose
  if rows="$(brew_outdated_rows formula $formulae)"; then
    while IFS=$'\t' read -r name have want pinned; do
      [[ -n "$name" ]] || continue
      reason="brew did not move it in this run"
      [[ "$pinned" == "true" ]] && reason="held by 'brew pin' -- 'brew unpin $name' lets it upgrade"
      lines="$lines  $name: $have -> $want (Homebrew formula; $reason)"$'\n'
    done <<< "$rows"
  else
    unknown="$unknown  Homebrew formulae: unknown (brew outdated did not answer)"$'\n'
  fi
  # shellcheck disable=SC2086 # the lists are words on purpose
  if rows="$(brew_outdated_rows cask $casks)"; then
    while IFS=$'\t' read -r name have want pinned; do
      [[ -n "$name" ]] || continue
      reason="brew did not move it in this run"
      # In the order of the cask step: an unattended run defers the upgrade
      # whether or not a service VM runs.
      if [[ "$name" == "utm" ]]; then
        if (( ${YURUNA_UNATTENDED:-0} )); then
          reason="an unattended run never upgrades UTM; run this installer from a terminal of the desktop session"
        elif (( ${PRESERVE_SERVICE_VM:-0} )); then
          reason="a service VM is running, so UTM cannot quit"
        fi
      fi
      lines="$lines  $name: $have -> $want (Homebrew cask; $reason)"$'\n'
    done <<< "$rows"
  else
    unknown="$unknown  Homebrew casks: unknown (brew outdated did not answer)"$'\n'
  fi
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    have="$(tool_version "$path" || true)"
    if ! latest="$(github_latest_pwsh)"; then
      unknown="$unknown  PowerShell: ${have:-unreadable} -> unknown (GitHub did not name the newest release)"$'\n'
    elif [[ -z "$have" ]] || ! version_ge "$have" "$latest"; then
      lines="$lines  PowerShell: ${have:-unreadable} -> $latest (GitHub release; $path comes from a source this installer does not manage)"$'\n'
    fi
  done <<< "$(non_brew_pwsh_paths)"
  if rows="$(module_rows_below_pin)"; then
    while IFS=$'\t' read -r name have want; do
      [[ -n "$name" ]] || continue
      lines="$lines  $name: $have -> $want (pinned in the PowerShell Gallery; the install of the pin did not complete)"$'\n'
    done <<< "$rows"
  else
    unknown="$unknown  PowerShell modules: unknown (pwsh could not list them)"$'\n'
  fi
  log "Newer versions available"
  if [[ -z "$lines$unknown" ]]; then
    log "  none: every tool this installer manages is at the newest version its source offers"
    return 0
  fi
  while IFS= read -r name; do
    [[ -n "$name" ]] && log "$name"
  done <<< "$lines$unknown"
  return 0
}

if command -v pwsh >/dev/null 2>&1; then
  report_newer_versions || true
fi

# --- REGION: Host configuration
# See https://yuruna.link/429fb30b-0015
# Reapply settings after UTM updates; skip the separate storage questionnaire.
# Exit 2 records remaining operator action rather than a failed installation.
# Unattended, not run: the attended form raises consent dialogs and restarts the
# Dock, and the host update applies the settings in a phase of its own with
# -NoOperatorPrompt.
HOST_SETUP="$YURUNA_DIR/framework/host/macos.utm/Enable-TestAutomation.ps1"
log ""
if (( YURUNA_UNATTENDED )); then
  log "Leaving the host settings to the host update's own phase (unattended)"
else
  log "Configuring host settings for unattended runs (display sleep, screen lock, UTM lifetime)"
  if [[ ! -f "$HOST_SETUP" ]]; then
    note_issue "Host setup script not found at $HOST_SETUP; this Mac still needs display sleep, screen lock and the UTM lifetime knobs set before Start-TestRunner."
  elif ! command -v pwsh >/dev/null 2>&1; then
    note_issue "pwsh is not available, so host settings were not applied. Run this once pwsh works: pwsh '$HOST_SETUP'"
  else
    # `|| RC=$?` rather than toggling errexit off and back on: the compound
    # command is already exempt from -e, and the exit code is the thing this
    # needs -- 2 means "applied, and a person still has to answer something".
    HOST_SETUP_RC=0
    pwsh -NoLogo -NoProfile -File "$HOST_SETUP" -SkipPoolStorage || HOST_SETUP_RC=$?
    case "$HOST_SETUP_RC" in
      0) log "  Host settings applied." ;;
      2) note_issue "Host settings were applied, but some still need an operator (listed above). Re-run when you can answer them: pwsh '$HOST_SETUP'" ;;
      *) note_issue "Host setup exited $HOST_SETUP_RC. The host-setting sections of 'pwsh $TEST_DIR/Test-RunnerConfig.ps1' name what is still missing; re-run: pwsh '$HOST_SETUP'" ;;
    esac
    # UTM reads its App Nap and last-window-closed preferences at launch, so a UTM
    # that was already up when they were written keeps its old behavior until it
    # is next started.
    log "  Quit and reopen UTM so it picks up the App Nap and last-window settings."
  fi
fi

# --- REGION: Done summary
BREW_PREFIX="$(brew --prefix)"
BREW_SHELLENV="eval \"\$($BREW_PREFIX/bin/brew shellenv)\""

cat <<EOF

$(log "Yuruna is ready.")

Next steps (in order):

  1. Activate the new PATH in your CURRENT terminal. The installer ran in a
     subshell so 'brew', 'pwsh', 'git' from Homebrew are not yet visible to
     the shell you used to paste the curl command. Either open a new Terminal
     window, or run this one-liner to patch the current session:

       $BREW_SHELLENV

  2. Review and edit the test config:
       \$EDITOR $YURUNA_DIR/config/current/test.config.yml

  3. Launch UTM once so it can register with macOS and request any first-run
     permissions (network, file access):
       open -a UTM

  4. Grant Accessibility permission to your terminal app. This step is NOT
     automated because macOS TCC requires a human click in System Settings --
     no script (even with sudo) can toggle Accessibility for another process.
       System Settings > Privacy & Security > Accessibility
       -> add and enable Terminal.app (or iTerm2, Ghostty, ...)

  5. Re-run the host setup if step 4 was the first time this terminal got
     Accessibility, or if anything above reported that a setting still needs
     you. This installer already applied it once -- display sleep, auto-logout
     and screen lock off (so VM screen captures stay readable), utmctl on PATH,
     UTM kept awake and alive past its last window, and the TCC grants
     requested -- but a grant you clicked afterwards is only picked up on the
     next run. Run it again after every macOS major upgrade, which rebuilds
     app preferences and re-asks the grants:
       pwsh $YURUNA_DIR/framework/host/macos.utm/Enable-TestAutomation.ps1

  6. Confirm the host is ready. This is the same gate Start-TestRunner runs
     before every cycle, and it names each thing that is missing plus the
     command that fixes it:
       pwsh $TEST_DIR/Test-RunnerConfig.ps1

  7. Run the test runner:
       cd $TEST_DIR && pwsh ./Start-TestRunner.ps1

  8. (Optional, one-time) Authenticate the GitHub CLI so 'gh' can act on
     your behalf -- the installer installs the binary, but authentication
     requires an interactive web-or-token flow you have to drive:
       gh auth login

If Start-TestRunner reports "Pre-cycle configuration check FAILED", run step 6: every
FAILURE it prints carries its own remediation command. The two that block a
fresh Mac most often are utmctl not being on PATH (this installer linked
$UTMCTL_LINK; re-create it with
'sudo mkdir -p $UTMCTL_LINK_DIR && sudo ln -sfn $UTMCTL_BUNDLE $UTMCTL_LINK')
and the host settings from step 5 not having been applied.

Re-running this installer is safe; it will update Homebrew packages and
fast-forward the Yuruna checkout when possible.
EOF

# --- REGION: Backup notice
if [[ -n "$YURUNA_BACKUP_CREATED" ]]; then
  warn ""
  warn "========"
  warn "IMPORTANT: a backup of your previous Yuruna checkout was created"
  warn "  because 'git pull --ff-only' could not advance the local repo."
  warn ""
  warn "  Backup location: $YURUNA_BACKUP_CREATED"
  warn ""
  warn "Review the backup for any local edits you want to preserve."
  warn "When you no longer need it, delete it manually:"
  warn "  rm -rf '$YURUNA_BACKUP_CREATED'"
  warn "========"
fi

# --- REGION: Installation summary
# The last thing printed. Everything above scrolls; this does not.
if [[ ${#YURUNA_ISSUES[@]} -gt 0 ]]; then
  warn ""
  warn "========"
  warn "INSTALL FINISHED WITH ${#YURUNA_ISSUES[@]} ISSUE(S)"
  warn ""
  for issue in "${YURUNA_ISSUES[@]}"; do
    warn "  - $issue"
  done
  warn ""
  warn "The install completed and the machine is usable. Each line above is"
  warn "something that did not happen as intended -- re-running this installer"
  warn "is safe and retries every one of them."
  warn "========"
else
  log ""
  log "Install finished with no issues."
fi
