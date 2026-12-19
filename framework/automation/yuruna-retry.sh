#!/bin/bash
# Version: 2026.12.18
# LICENSEURI https://yuruna.link/license
# Copyright (c) 2019-2026 by Alisson Sol et al.
# GUID: 426a6ad8-45b3-4008-972c-5b67700fa245
#
# Single source of truth for retry wrappers used by guest provisioning
# scripts. Sourced via /usr/local/lib/yuruna/yuruna-retry.sh after
# cloud-init deploys this file at install time.
#
# --- REGION: https://yuruna.link/4220a755-0003
# See https://yuruna.link/4220a755-0004
# Only this safe timeout implementation permits opt-in transaction bounds.
export YURUNA_RETRY_LIB_SAFE_STALL=1

# --- REGION: _yuruna_retry_record
# See https://yuruna.link/4220a755-0003
# Write retry records to stderr and the optional attempt log; recording is best-effort.
_yuruna_retry_record() {
    echo "YURUNA_RETRY $1" >&2
    if [ -n "${YURUNA_RETRY_RECORD:-}" ]; then
        echo "YURUNA_RETRY $1" >>"${YURUNA_RETRY_RECORD}" 2>/dev/null || true
    fi
}

# --- REGION: Retry configuration
# Match the PowerShell retry defaults; invalid bounds must never skip execution.
_yuruna_retry_positive_integer() {
    local raw="$1" fallback="$2" digits=''
    if [[ "$raw" =~ ^[[:space:]]*\+?([0-9]+)[[:space:]]*$ ]]; then
        digits="${BASH_REMATCH[1]}"
        digits="${digits#"${digits%%[!0]*}"}"
        if [ -n "$digits" ] && [ "${#digits}" -le 10 ] \
            && [ "$((10#$digits))" -le 2147483647 ]; then
            printf '%s' "$((10#$digits))"
            return 0
        fi
    fi
    printf '%s' "$fallback"
}

# --- REGION: Retry window
# See https://yuruna.link/4220a755-0003
# With a window, the attempt count is only a backstop: enough attempts that
# their shortest jittered sleeps alone fill the window, so the window is what
# ends a retry whose every attempt fails, and a wall clock that jumps cannot
# keep it retrying for ever. Without one, the default stays five attempts.
_yuruna_retry_window_attempts() {
    local window="$1" delay="$2" max_delay="$3" slept=0 attempts=1 half
    if [ "$window" -le 0 ]; then printf '5'; return 0; fi
    while [ "$slept" -lt "$window" ] && [ "$attempts" -lt 1000 ]; do
        if [ "$max_delay" -gt 0 ] && [ "$delay" -gt "$max_delay" ]; then delay="$max_delay"; fi
        half=$(( delay / 2 ))
        [ "$half" -lt 1 ] && half=1
        slept=$(( slept + half ))
        attempts=$(( attempts + 1 ))
        delay=$(( delay * 2 ))
    done
    printf '%s' "$attempts"
}

# --- REGION: Retry execution
_yuruna_retry() {
    local label="$1"; shift
    local max_attempts delay window max_delay
    delay=$(_yuruna_retry_positive_integer "${YURUNA_RETRY_DELAY_SECONDS:-}" 10)
    # A window (seconds) bounds the retries by elapsed time; a maximum delay
    # caps each backoff so no single sleep outgrows it. Both are off at 0.
    window=$(_yuruna_retry_positive_integer "${YURUNA_RETRY_WINDOW_SECONDS:-}" 0)
    max_delay=$(_yuruna_retry_positive_integer "${YURUNA_RETRY_MAX_DELAY_SECONDS:-}" 0)
    max_attempts=$(_yuruna_retry_positive_integer "${YURUNA_RETRY_MAX_ATTEMPTS:-}" \
        "$(_yuruna_retry_window_attempts "$window" "$delay" "$max_delay")")
    local window_field="" started="$SECONDS"
    [ "$window" -gt 0 ] && window_field=",\"windowSeconds\":${window}"
    # curl_retry and wget_try name the URL they fetch, and a record names it
    # by scheme, host and path only: a query, a fragment or the userinfo part
    # can carry a credential.
    local url="${YURUNA_RETRY_CURL_URL:-${YURUNA_RETRY_WGET_URL:-}}" authority url_field=""
    if [[ "$url" == *://* ]]; then
        url="${url%%[?#]*}"
        authority="${url#*://}"
        authority="${authority%%/*}"
        url="${url%%://*}://${authority##*@}${url#*://"$authority"}"
        url="${url//[\"\\[:cntrl:]]/}"
        url_field=",\"url\":\"${url}\""
    fi
    # The classifier's re-probe stores the HTTP status here (see
    # _yuruna_http_status_class); 0 is a probe that got no answer.
    local _yuruna_retry_http_status='' detail="${window_field}${url_field}"
    local stall="${YURUNA_RETRY_STALL_TIMEOUT_SECONDS:-0}"
    local attempt=1 rc=0
    # --- REGION: https://yuruna.link/4220a755-0004
    # Keep diagnostics off stdout because download output may feed Bash.
    case "$stall" in
        ''|*[!0-9]*)
            echo "!! ${label}: YURUNA_RETRY_STALL_TIMEOUT_SECONDS='$stall' is not a whole number of seconds; running unbounded" >&2
            stall=0
            ;;
    esac
    # See https://yuruna.link/4220a755-0004
    # Only real commands can be bounded; hoist foreground timeout inside sudo.
    local bound_mode=none
    if [ "$stall" -gt 0 ] \
        && [ "$(type -t "$1")" != "function" ] \
        && command -v timeout >/dev/null 2>&1; then
        bound_mode=direct
        if [ "$1" = "sudo" ]; then
            case "${2:-}" in
                ''|-*) : ;;
                *) bound_mode=sudo ;;
            esac
        fi
    fi
    while [ "$attempt" -le "$max_attempts" ]; do
        if [ "$attempt" -gt 1 ]; then
            echo "" >&2
            echo ">> ${label}: attempt $attempt/$max_attempts for: $*" >&2
        fi
        rc=0
        # A classifier that reads the failure text gets this attempt's stderr in
        # YURUNA_RETRY_STDERR_FILE; it is replayed at once so the log keeps it.
        if [ -n "${YURUNA_RETRY_STDERR_FILE:-}" ]; then
            _yuruna_retry_run "$bound_mode" "$stall" "$@" 2>"$YURUNA_RETRY_STDERR_FILE" || rc=$?
            cat "$YURUNA_RETRY_STDERR_FILE" >&2 2>/dev/null || true
        else
            _yuruna_retry_run "$bound_mode" "$stall" "$@" || rc=$?
        fi
        if [ "$rc" -eq 0 ]; then return 0; fi
        # timeout(1) exits 124 on TERM-expiry, 137 when the KILL backstop fired.
        if [ "$bound_mode" != "none" ] && { [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; }; then
            echo "!! ${label}: attempt $attempt/$max_attempts stalled; killed by the ${stall}s per-attempt bound (rc=$rc): $*" >&2
        else
            echo "!! ${label}: attempt $attempt/$max_attempts failed (rc=$rc): $*" >&2
        fi
        # See https://yuruna.link/4220a755-0003
        # Stop only on a clearly permanent classification; ambiguity keeps retrying.
        local permanent=false
        _yuruna_retry_http_status=''
        if [ -n "${YURUNA_RETRY_CLASSIFY:-}" ] && ! "$YURUNA_RETRY_CLASSIFY" "$rc"; then permanent=true; fi
        detail="${window_field}${url_field}"
        [ -n "$_yuruna_retry_http_status" ] && detail="${detail},\"httpStatus\":${_yuruna_retry_http_status}"
        # See https://yuruna.link/4220a755-0003
        # Emit scalar retry fields on stderr for host telemetry.
        _yuruna_retry_record "{\"stack\":\"bash\",\"label\":\"${label}\",\"event\":\"attempt\",\"attempt\":${attempt},\"maxAttempts\":${max_attempts},\"rc\":${rc},\"permanent\":${permanent}${detail},\"elapsedSeconds\":$(( SECONDS - started ))}"
        if [ "$permanent" = true ]; then
            _yuruna_retry_record "{\"stack\":\"bash\",\"label\":\"${label}\",\"event\":\"outcome\",\"outcome\":\"permanent\",\"attempt\":${attempt},\"maxAttempts\":${max_attempts},\"rc\":${rc}${detail},\"elapsedSeconds\":$(( SECONDS - started ))}"
            echo "!! ${label}: PERMANENT failure (rc=$rc, not retryable) -- not spending the remaining $((max_attempts - attempt)) attempt(s): $*" >&2
            return "$rc"
        fi
        local remaining=0
        if [ "$window" -gt 0 ]; then
            remaining=$(( window - (SECONDS - started) ))
            if [ "$remaining" -le 0 ]; then
                # The window allowed the attempts made so far; the record says
                # so, which keeps "exhausted N attempts" true for its readers.
                _yuruna_retry_record "{\"stack\":\"bash\",\"label\":\"${label}\",\"event\":\"outcome\",\"outcome\":\"exhausted\",\"attempt\":${attempt},\"maxAttempts\":${attempt},\"rc\":${rc}${detail},\"elapsedSeconds\":$(( SECONDS - started ))}"
                echo "!! ${label}: the ${window}s retry window closed after $attempt attempt(s) for: $*" >&2
                return "$rc"
            fi
        fi
        if [ "$attempt" -lt "$max_attempts" ]; then
            # See https://yuruna.link/4220a755-0005
            # Repair interrupted package state before another attempt, including ordinary failures.
            if [ -n "${YURUNA_RETRY_HEAL:-}" ]; then
                bash -c "$YURUNA_RETRY_HEAL" >/dev/null 2>&1 || true
            fi
            # See https://yuruna.link/4220a755-0003
            # Equal jitter prevents parallel guests from retrying in lockstep.
            if [ "$max_delay" -gt 0 ] && [ "$delay" -gt "$max_delay" ]; then delay="$max_delay"; fi
            local half=$(( delay / 2 ))
            local nap=$(( half + (RANDOM % (half + 1)) ))
            [ "$nap" -lt 1 ] && nap=1
            # The last attempt starts as the window closes, not after it.
            [ "$window" -gt 0 ] && [ "$nap" -gt "$remaining" ] && nap="$remaining"
            echo "!! ${label}: sleeping ${nap}s before retry (backoff ${delay}s, jittered)" >&2
            sleep "$nap"
            delay=$((delay * 2))
        fi
        attempt=$((attempt + 1))
    done
    _yuruna_retry_record "{\"stack\":\"bash\",\"label\":\"${label}\",\"event\":\"outcome\",\"outcome\":\"exhausted\",\"attempt\":${max_attempts},\"maxAttempts\":${max_attempts},\"rc\":${rc}${detail},\"elapsedSeconds\":$(( SECONDS - started ))}"
    echo "!! ${label}: all $max_attempts attempts exhausted for: $*" >&2
    return "$rc"
}

# One attempt of _yuruna_retry, in the bound mode it chose.
_yuruna_retry_run() {
    local bound_mode="$1" stall="$2"; shift 2
    case "$bound_mode" in
        sudo)   sudo timeout --foreground --kill-after=30 "$stall" "${@:2}" ;;
        direct) timeout --foreground --kill-after=30 "$stall" "$@" ;;
        *)      "$@" ;;
    esac
}

# --- REGION: https://yuruna.link/4220a755-0005
# Package transactions run unbounded; env inside sudo preserves noninteractive settings.
apt_retry() {
    local -a cmd=()
    if [ "${1:-}" = "sudo" ]; then
        cmd+=("$1"); shift
    fi
    cmd+=(env DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical "$@")
    # An index update keeps its stderr so a stale cached index can be named and purged.
    local stderr_file="" rc=0
    case " $* " in
        *" apt-get update "*|*" apt update "*) stderr_file=$(mktemp 2>/dev/null) || stderr_file="" ;;
    esac
    YURUNA_RETRY_STDERR_FILE="$stderr_file" \
    YURUNA_RETRY_CLASSIFY="${stderr_file:+_yuruna_classify_apt_update}" \
    YURUNA_RETRY_STALL_TIMEOUT_SECONDS="${YURUNA_APT_STALL_TIMEOUT_SECONDS:-0}" \
    YURUNA_RETRY_HEAL='sudo env DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical dpkg --configure -a' \
        _yuruna_retry apt_retry "${cmd[@]}" || rc=$?
    if [ -n "$stderr_file" ]; then rm -f "$stderr_file"; fi
    return "$rc"
}

# See https://yuruna.link/4220a755-005e
# Every failed update stays retryable; one whose index disagrees with its
# InRelease is healed first, because a cache serving that pair serves it again.
_yuruna_classify_apt_update() {
    if grep -qE '^E: Failed to fetch .*(File has unexpected size|Hash Sum mismatch)' "${YURUNA_RETRY_STDERR_FILE:-/dev/null}" 2>/dev/null; then
        _yuruna_apt_index_heal "$YURUNA_RETRY_STDERR_FILE" || true
    fi
    return 0
}

# See https://yuruna.link/4220a755-005e
# Name the copy the caching proxy holds for each mismatched index and its
# InRelease, then PURGE both through the proxy apt used, so the next attempt
# reads a pair the origin published together. Without a proxy for that scheme
# the origin itself is mid-publish and only the retry helps.
_yuruna_apt_index_heal() {
    local file="$1" line url suite scheme proxy inrelease target code headers
    local p_http="" p_https=""
    if command -v apt-config >/dev/null 2>&1; then
        eval "$(apt-config shell p_http Acquire::http::Proxy p_https Acquire::https::Proxy 2>/dev/null)" || true
    fi
    [ -n "$p_http" ] || p_http="${http_proxy:-}"
    [ -n "$p_https" ] || p_https="${https_proxy:-}"
    grep -E '^E: Failed to fetch .*(File has unexpected size|Hash Sum mismatch)' "$file" 2>/dev/null | head -n 8 |
    while IFS= read -r line; do
        url="${line#E: Failed to fetch }"
        url="${url%% *}"
        scheme="${url%%://*}"
        case "$scheme" in
            https) proxy="$p_https" ;;
            http)  proxy="$p_http" ;;
            *)     continue ;;
        esac
        if [ -z "$proxy" ]; then
            echo "!! apt_retry: index mismatch on $url with no caching proxy for $scheme; the origin is mid-publish, so only the retry can help" >&2
            continue
        fi
        # A suite's InRelease sits at dists/<suite>/; a flat repository keeps
        # it beside its Packages index.
        case "$url" in
            */dists/*/*) suite="${url#*/dists/}"; inrelease="${url%%/dists/*}/dists/${suite%%/*}/InRelease" ;;
            *)           inrelease="${url%/*}/InRelease" ;;
        esac
        echo "!! apt_retry: the caching proxy ${proxy} served an index that disagrees with its InRelease: ${line#E: Failed to fetch }" >&2
        for target in "$inrelease" "$url"; do
            headers=$(curl -sS -I --max-time 10 --proxy "$proxy" "$target" 2>&1 | tr -d '\r' \
                | grep -iE '^(HTTP/|date:|last-modified:|age:|content-length:|x-cache:)' | paste -sd ';' -)
            echo "!! apt_retry: proxy copy of ${target}: ${headers:-no answer}" >&2
            code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 --proxy "$proxy" -X PURGE "$target" 2>/dev/null) || true
            echo "!! apt_retry: asked the caching proxy to PURGE ${target}: HTTP ${code:-000}" >&2
        done
    done
}
# --- REGION: dnf_retry
dnf_retry() {
    YURUNA_RETRY_STALL_TIMEOUT_SECONDS="${YURUNA_DNF_STALL_TIMEOUT_SECONDS:-0}" \
        _yuruna_retry dnf_retry "$@"
}

# --- REGION: https://yuruna.link/4220a755-0003
# Re-probe collapsed HTTP errors without contaminating downloaded stdout.
_yuruna_http_status_class() {
    local url="$1"
    [ -z "$url" ] && return 0
    local code
    code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "$url" 2>/dev/null)" || true
    [ -n "$code" ] || code=000
    echo "  yuruna-retry: re-probed HTTP status for ${url} = ${code}" >&2
    # Read back by _yuruna_retry, whose local this assignment reaches.
    if [[ "$code" =~ ^[0-9]{3}$ ]]; then _yuruna_retry_http_status=$((10#$code)); fi
    case "$code" in
        429|5[0-9][0-9]|000) return 0 ;;               # rate-limit / server error / no-answer -> transient
        4[0-9][0-9]) return 1 ;;                        # 404/403/401/... -> permanent (retrying cannot help)
    esac
    return 0
}

# --- REGION: https://yuruna.link/4220a755-0015
# Probe the current bump trust through the active proxy environment.
_yuruna_bump_trusted() {
    wget -q --spider --timeout="${YURUNA_CA_PROBE_TIMEOUT:-15}" --tries=1 \
        "${YURUNA_CA_PROBE_URL:-https://github.com/}" 2>/dev/null
}

# --- REGION: https://yuruna.link/4220a755-0015
# Install the cache CA using the trust-store path and refresh command for this OS.
# YURUNA_CA_ANCHOR_FILE overrides the anchor path for fixtures; production never sets it.
_yuruna_ca_trust() {
    local anchor
    if command -v update-ca-certificates >/dev/null 2>&1; then
        anchor=${YURUNA_CA_ANCHOR_FILE:-/usr/local/share/ca-certificates/yuruna-squid-ca.crt}
        sudo install -d -m 0755 "${anchor%/*}" \
            && sudo install -m 0644 "$1" "$anchor" \
            && sudo update-ca-certificates >/dev/null 2>&1
    elif command -v update-ca-trust >/dev/null 2>&1; then
        anchor=${YURUNA_CA_ANCHOR_FILE:-/etc/pki/ca-trust/source/anchors/yuruna-squid-ca.crt}
        sudo install -d -m 0755 "${anchor%/*}" \
            && sudo install -m 0644 "$1" "$anchor" \
            && sudo update-ca-trust extract >/dev/null 2>&1
    else
        echo "CA self-heal: no update-ca-certificates or update-ca-trust on PATH; cannot add a trust anchor here." >&2
        return 1
    fi
}

# --- REGION: https://yuruna.link/4220a755-0015
# The anchor path _yuruna_ca_trust writes, for this OS; empty where it has none.
_yuruna_ca_anchor_path() {
    if [ -n "${YURUNA_CA_ANCHOR_FILE:-}" ]; then
        echo "$YURUNA_CA_ANCHOR_FILE"
    elif command -v update-ca-certificates >/dev/null 2>&1; then
        echo /usr/local/share/ca-certificates/yuruna-squid-ca.crt
    elif command -v update-ca-trust >/dev/null 2>&1; then
        echo /etc/pki/ca-trust/source/anchors/yuruna-squid-ca.crt
    fi
}

# --- REGION: https://yuruna.link/4220a755-0015
# Rebuild the trust store after an anchor changed.
_yuruna_ca_refresh() {
    if command -v update-ca-certificates >/dev/null 2>&1; then
        sudo update-ca-certificates --fresh >/dev/null 2>&1
    elif command -v update-ca-trust >/dev/null 2>&1; then
        sudo update-ca-trust extract >/dev/null 2>&1
    fi
}

# --- REGION: https://yuruna.link/4220a755-0015
# SHA-256 of a PEM certificate's DER bytes: the fingerprint the host seeds as
# YURUNA_CA_SHA256, whatever line endings the PEM text carries.
_yuruna_ca_sha256() {
    command -v openssl >/dev/null 2>&1 || return 1
    if command -v sha256sum >/dev/null 2>&1; then
        openssl x509 -in "$1" -outform DER 2>/dev/null | sha256sum | cut -d' ' -f1
    else
        openssl x509 -in "$1" -outform DER 2>/dev/null | shasum -a 256 | cut -d' ' -f1
    fi
}

# --- REGION: yuruna_read_env_file
# host.env is data, not a script: KEY=VALUE lines the seed and the host-locate
# refresh write. Sourcing it would run whatever a value spells as shell, so
# only YURUNA_* names are taken, each value literally, with one level of
# matching quotes removed. The same function is in fetch-and-execute.sh,
# yuruna-host-locate.sh and yuruna-retry.sh, each of which is deployed alone.
yuruna_read_env_file() {
    local file="$1" line key value
    [ -r "$file" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        key="${line%%=*}"
        [ "$key" != "$line" ] || continue
        [[ "$key" =~ ^YURUNA_[A-Z0-9_]+$ ]] || continue
        value="${line#*=}"
        value="${value%$'\r'}"
        case "$value" in
            \'*\'|\"*\") value="${value:1:${#value}-2}" ;;
        esac
        printf -v "$key" '%s' "$value"
    done < "$file"
    return 0
}

# --- REGION: yuruna_ca_selfheal
yuruna_ca_selfheal() {
    # Guard on the bump port with a boundary so a no-cache/direct guest (empty
    # https_proxy) or a proxy on some other port is a hard no-op.
    printf '%s' "${https_proxy:-}" | grep -qE ':3129/?($|[^0-9])' || return 1
    _yuruna_bump_trusted && return 1
    # YURUNA_HOST_ENV_FILE is the override yuruna-host-locate.sh honors for fixtures.
    local host_env="${YURUNA_HOST_ENV_FILE:-/etc/yuruna/host.env}"
    yuruna_read_env_file "$host_env" || true
    if [ -z "${YURUNA_HOST_SERVICE_IP:-}" ] || [ -z "${YURUNA_HOST_SERVICE_PORT:-}" ]; then
        echo "CA self-heal: bump HTTPS untrusted and no host.env coordinates; cannot recover CA." >&2
        return 2
    fi
    # The CA arrives over plain HTTP from whatever answers the host address, so
    # it becomes a trust anchor only when it is the CA the seed named.
    local pin
    pin=$(printf '%s' "${YURUNA_CA_SHA256:-}" | tr 'A-F' 'a-f')
    if ! printf '%s' "$pin" | grep -Eq '^[0-9a-f]{64}$'; then
        echo "CA self-heal: bump HTTPS untrusted, and host.env names no CA fingerprint; a CA fetched over HTTP is not installed without one." >&2
        return 2
    fi
    echo "CA self-heal: bump HTTPS untrusted; fetching CA from host service ..." >&2
    local ca_tmp rc=2 got anchor backup=''
    ca_tmp=$(mktemp) || return 2
    if wget --no-proxy --timeout=10 --tries=2 -qO "$ca_tmp" \
            "http://${YURUNA_HOST_SERVICE_IP}:${YURUNA_HOST_SERVICE_PORT}/ca.crt" \
       && [ -s "$ca_tmp" ] && grep -q 'BEGIN CERTIFICATE' "$ca_tmp"; then
        got=$(_yuruna_ca_sha256 "$ca_tmp")
        anchor=$(_yuruna_ca_anchor_path)
        if [ "$got" != "$pin" ]; then
            echo "CA self-heal: the host served CA sha256 ${got:-unreadable}, not the CA this guest was seeded to trust ($pin); not installed." >&2
        elif [ -n "$anchor" ] && [ -f "$anchor" ] && [ "$(_yuruna_ca_sha256 "$anchor")" = "$pin" ]; then
            echo "CA self-heal: the seeded CA is already trusted; bump HTTPS fails for another reason (cache unreachable?)." >&2
        else
            if [ -n "$anchor" ] && [ -f "$anchor" ]; then
                backup=$(mktemp) && cp "$anchor" "$backup" || backup=''
            fi
            _yuruna_ca_trust "$ca_tmp" || true
            if _yuruna_bump_trusted; then
                echo "CA self-heal: OK -- bump HTTPS now trusted." >&2
                rc=0
            else
                # A root that did not help is not left trusted: restore the
                # anchor that was there before, or remove the new one.
                if [ -n "$backup" ]; then
                    sudo install -m 0644 "$backup" "$anchor"
                elif [ -n "$anchor" ]; then
                    sudo rm -f "$anchor"
                fi
                _yuruna_ca_refresh
                echo "CA self-heal: CA installed but bump still untrusted (cache unreachable?); the previous trust anchors are restored." >&2
            fi
            [ -n "$backup" ] && rm -f "$backup"
        fi
    else
        echo "CA self-heal: host service served no usable CA (cache may still be unreachable); HTTPS through the bump will still fail." >&2
    fi
    rm -f "$ca_tmp"
    return "$rc"
}

# --- REGION: _yuruna_classify_curl
# See https://yuruna.link/4220a755-0003
# Retry network failures; classify HTTP errors and repair stale bump trust.
_yuruna_classify_curl() {
    local rc="$1"
    case "$rc" in
        3|43) return 1 ;;                              # malformed URL / bad usage -> permanent
        5|6|7|16|18|28|35|52|55|56|92) return 0 ;;     # DNS/connect/timeout/recv/http2 -> transient
    esac
    # See https://yuruna.link/4220a755-0015
    # Retry a certificate failure only after the stale bump CA was repaired.
    if [ "$rc" -eq 60 ]; then
        if yuruna_ca_selfheal; then return 0; fi
        return 1
    fi
    if [ "$rc" -eq 22 ]; then _yuruna_http_status_class "${YURUNA_RETRY_CURL_URL:-}"; return $?; fi
    return 0
}

# --- REGION: _yuruna_classify_wget
# See https://yuruna.link/4220a755-0003
# Classify wget failures using the same transient policy as curl.
_yuruna_classify_wget() {
    local rc="$1"
    case "$rc" in
        2|6) return 1 ;;                               # command-line/parse, auth -> permanent
        3|4|7) return 0 ;;                             # file I/O, network, protocol -> transient
    esac
    if [ "$rc" -eq 5 ]; then
        if yuruna_ca_selfheal; then return 0; fi
        return 1
    fi
    if [ "$rc" -eq 8 ]; then _yuruna_http_status_class "${YURUNA_RETRY_WGET_URL:-}"; return $?; fi
    return 0
}

# --- REGION: GitHub release retry window
# See https://yuruna.link/4220a755-0003
# GitHub's release endpoints (releases/download and the releases/latest
# redirect) have answered 504 for most of half an hour at a time while the rest
# of github.com answered, which outlasts five attempts over about four minutes.
# A fetch from them keeps retrying through a 30-minute window with each backoff
# capped at two minutes, so it lands within two minutes of GitHub recovering.
# A deterministic 404 still fails at once, and a caller's own window or cap
# wins. Prints "<window> <max delay>" for the call.
_yuruna_retry_release_bounds() {
    local window="${YURUNA_RETRY_WINDOW_SECONDS:-}" max_delay="${YURUNA_RETRY_MAX_DELAY_SECONDS:-}"
    local release='^https://github\.com/[^/?#]+/[^/?#]+/releases/(download/|latest([?#]|$))'
    if [[ "${1:-}" =~ $release ]]; then
        window="${window:-1800}"
        max_delay="${max_delay:-120}"
    fi
    printf '%s %s' "${window:-0}" "${max_delay:-0}"
}

# --- REGION: https://yuruna.link/4220a755-0003
# Bound stalled transfer throughput, preserving moving large downloads.
curl_retry() {
    local url="" _a window max_delay
    for _a in "$@"; do case "$_a" in http://*|https://*) url="$_a" ;; esac; done
    local classify=_yuruna_classify_curl
    [ -n "${YURUNA_RETRY_NO_TRANSIENT_GATE:-}" ] && classify=""
    read -r window max_delay <<<"$(_yuruna_retry_release_bounds "$url")"
    YURUNA_RETRY_CLASSIFY="$classify" YURUNA_RETRY_CURL_URL="$url" \
    YURUNA_RETRY_WINDOW_SECONDS="$window" YURUNA_RETRY_MAX_DELAY_SECONDS="$max_delay" \
    _yuruna_retry curl_retry curl --retry 3 --retry-connrefused --retry-delay 5 \
        --speed-limit 1024 --speed-time 60 "$@"
}

# --- REGION: https://yuruna.link/4220a755-0003
# Use the same classifier and backoff as curl_retry with a bounded read stall.
wget_try() {
    local url="" _a window max_delay
    for _a in "$@"; do case "$_a" in http://*|https://*) url="$_a" ;; esac; done
    local classify=_yuruna_classify_wget
    [ -n "${YURUNA_RETRY_NO_TRANSIENT_GATE:-}" ] && classify=""
    read -r window max_delay <<<"$(_yuruna_retry_release_bounds "$url")"
    YURUNA_RETRY_CLASSIFY="$classify" YURUNA_RETRY_WGET_URL="$url" \
    YURUNA_RETRY_WINDOW_SECONDS="$window" YURUNA_RETRY_MAX_DELAY_SECONDS="$max_delay" \
    _yuruna_retry wget_try wget --tries=3 --waitretry=5 --retry-connrefused \
        --read-timeout=60 "$@"
}

# --- REGION: https://yuruna.link/4220a755-0003
pwsh_retry() {
    local log_file="$1"
    if [ -z "$log_file" ]; then
        echo "pwsh_retry: usage: pwsh_retry <log_file> <<<pwsh body on stdin>>>" >&2
        return 2
    fi
    mkdir -p "$(dirname "$log_file")" 2>/dev/null || true
    local body
    body="$(cat)"
    # The log this wrapper's attempts append to is the one a diagnostic reads
    # later, so the wrapper's verdict belongs in it.
    local prior_record="${YURUNA_RETRY_RECORD:-}"
    YURUNA_RETRY_RECORD="$log_file"
    local rc=0
    _yuruna_retry pwsh_retry _yuruna_pwsh_attempt "$log_file" "$body" || rc=$?
    YURUNA_RETRY_RECORD="$prior_record"
    return "$rc"
}

# --- REGION: _yuruna_pwsh_attempt
_yuruna_pwsh_attempt() {
    local log="$1"; shift
    local body="$*"
    # See https://yuruna.link/4220a755-0003
    # Run a .ps1 file so multiline execution and the payload exit code survive.
    local rc=0 tmp script
    tmp="$(mktemp /tmp/yuruna-pwsh-attempt.XXXXXX)" || return 1
    script="${tmp}.ps1"
    mv "$tmp" "$script" || { rm -f "$tmp"; return 1; }
    printf '%s\n' "$body" >"$script"
    # See https://yuruna.link/4220a755-0004
    # Bound the inner runner process directly, inside sudo.
    local stall="${YURUNA_PWSH_STALL_TIMEOUT_SECONDS:-600}"
    {
        printf '\n===== %s sudo pwsh attempt =====\n' \
            "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        if [ "$stall" -gt 0 ] 2>/dev/null && command -v timeout >/dev/null 2>&1; then
            sudo timeout --foreground --kill-after=30 "$stall" pwsh -NoProfile -File "$script"
        else
            sudo pwsh -NoProfile -File "$script"
        fi
    } >>"$log" 2>&1 || rc=$?
    rm -f "$script"
    return "$rc"
}


# --- REGION: yuruna_host_env
# Guest update bootstrap shared by Ubuntu and Amazon Linux.
yuruna_host_env() {
    yuruna_read_env_file /etc/yuruna/host.env || return 1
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

# --- REGION: yuruna_host_livecheck
# Ask the host service whether it is up the way fetch-and-execute.sh
# does: four 2s asks, 3s apart. The service answers one request at a time, so
# an ask that lands behind a slow request waits for it, and a single ask reads
# that as a dead host and sends the guest to GitHub, which cannot serve a
# private repository. The host is on the LAN: it is asked --no-proxy whatever
# proxy the guest's other downloads use.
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

# --- REGION: yuruna_materialize_framework_pin
# This complete helper is embedded in standalone updaters. Python's process
# groups provide the same finite Git deadline on Linux and macOS.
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

# --- REGION: yuruna_fetch_archive
# Unpacks an archive the host serves into a directory. With the commit and
# digest the fetch context carries, which the host sends for every update script
# it launches, it asks for that commit's archive and checks the bytes before
# unpacking any of them. Without them, as in a run by hand, it unpacks the
# archive as served. The updaters keep identical copies for a guest whose lib
# predates this one.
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

# --- REGION: yuruna_wait_network
yuruna_wait_network() {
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
}

# --- REGION: _yuruna_verify_key_fpr
_yuruna_verify_key_fpr() {
    local keyfile="$1"; shift
    local required="${1^^}" allowed=("$@") present a fpr ok found=0
    present="$(gpg --show-keys --with-colons "$keyfile" 2>/dev/null \
              | awk -F: '/^pub:/{p=1} /^fpr:/{if(p){print toupper($10); p=0}}')"
    [ -n "$present" ] || { echo "!! key verify: no primary key fingerprints in $keyfile (is gpg installed?)" >&2; return 1; }
    while IFS= read -r fpr; do
        fpr="${fpr//[$'\r\n\t ']/}"; [ -z "$fpr" ] && continue
        ok=0; for a in "${allowed[@]}"; do [ "${a^^}" = "$fpr" ] && { ok=1; break; }; done
        [ "$ok" = 1 ] || { echo "!! key verify: unexpected fingerprint $fpr in $keyfile (not in the pinned allow-set)" >&2; return 1; }
        [ "$fpr" = "$required" ] && found=1
    done <<< "$present"
    [ "$found" = 1 ] || { echo "!! key verify: required fingerprint $required missing from $keyfile" >&2; return 1; }
    echo "  key verify: OK ($keyfile)"
}

# --- REGION: yuruna_verify_sha256
# arg1 = downloaded file, arg2 = pinned SHA-256, arg3 = label for messages.
# Runs before anything installs or executes the file. TLS alone is no proof: the
# caching proxy re-signs every HTTPS response it relays. A missing or malformed
# pin fails too, because a guest whose baked yuruna-versions.sh predates the pin
# has nothing to verify against.
yuruna_verify_sha256() {
    local file="$1" want="${2:-}" label="${3:-$1}" got=""
    want="${want,,}"
    if ! [[ "$want" =~ ^[0-9a-f]{64}$ ]]; then
        echo "!! sha256 verify: no valid pinned digest for ${label}; this guest's /usr/local/lib/yuruna/yuruna-versions.sh may predate the pin (rebuild the guest)" >&2
        return 1
    fi
    if command -v sha256sum >/dev/null 2>&1; then got="$(sha256sum "$file" 2>/dev/null)"; else got="$(shasum -a 256 "$file" 2>/dev/null)"; fi
    got="${got%% *}"
    if [ "$got" != "$want" ]; then
        echo "!! sha256 verify: ${label} has SHA-256 ${got:-unreadable}, the pin is ${want}" >&2
        return 1
    fi
    echo "  sha256 verify: OK (${label})"
}

# --- REGION: yuruna_install_pwsh_tarball
# See https://yuruna.link/42d69dfa-0036
# Install the same verified tarball on every Linux guest. Dependencies are caller-owned.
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
export -f yuruna_read_env_file yuruna_host_env yuruna_host_relocate yuruna_host_livecheck yuruna_fetch_archive yuruna_materialize_framework_pin yuruna_materialize_repositories yuruna_wait_network _yuruna_verify_key_fpr yuruna_verify_sha256 yuruna_install_pwsh_tarball

# --- REGION: https://yuruna.link/4220a755-0003
# Child Bash payloads need the wrappers and every helper they call.
export -f _yuruna_retry _yuruna_retry_positive_integer _yuruna_retry_record _yuruna_retry_run \
    _yuruna_retry_window_attempts _yuruna_retry_release_bounds \
    apt_retry _yuruna_classify_apt_update _yuruna_apt_index_heal \
    dnf_retry curl_retry wget_try pwsh_retry _yuruna_pwsh_attempt \
    _yuruna_http_status_class _yuruna_classify_curl _yuruna_classify_wget \
    yuruna_ca_selfheal _yuruna_bump_trusted _yuruna_ca_trust \
    _yuruna_ca_anchor_path _yuruna_ca_refresh _yuruna_ca_sha256

# See https://yuruna.link/4220a755-0008
# Load exported dependency pins for callers and child Bash payloads.
if [ -r /usr/local/lib/yuruna/yuruna-versions.sh ]; then
    . /usr/local/lib/yuruna/yuruna-versions.sh
fi
