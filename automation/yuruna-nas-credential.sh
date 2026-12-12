#!/bin/sh
# Version: 2026.12.11
# LICENSEURI https://yuruna.link/license
# Copyright (c) 2019-2026 by Alisson Sol et al.
# GUID: 42f6780f-6201-4bb8-94a5-7862ef198dac
#
# Write one NAS credential (stash or pool) as a cifs credentials file, read
# from the building host's config service over mutual TLS. cloud-init deploys
# this file at /usr/local/bin/yuruna-nas-credential.sh, and a service guest
# runs it before its first share mount, so the NAS password is never part of
# the seed media and is never written anywhere but the 0600 file the mount
# reads.
#
# Usage: yuruna-nas-credential.sh <stash|pool> <credentials-file> [<mount-point> [<bring-up>]]
# Exit 0 when the file was written (or, with a mount point, is current); 1
# otherwise, with the reason on stderr. The caller's mount then fails the way an
# absent share already does, so a host without a running config service
# degrades instead of blocking boot.
#
# With a mount point the script is the periodic refresh: it replaces a changed
# credential, remounts a mounted share in place, mounts a share the first boot
# could not and reruns the bring-up under its lock. It never mounts over a
# mount point that holds files. A share the configuration no longer names is
# unmounted, or detached when busy, its fstab entry is kept from mounting at
# boot, and the refresh fails naming it, since only a rebuild applies a changed
# share; the entry mounts at boot again once the configuration names it.
# See https://yuruna.link/428405a0-0013
set -u
NAME="${1:-}"
CRED="${2:-}"
MOUNT="${3:-}"
BRINGUP="${4:-}"
CDIR="${YURUNA_HOST_CONFIG_DIR:-/etc/yuruna/host-config}"
HOST_ENV="${YURUNA_HOST_ENV_FILE:-/etc/yuruna/host.env}"
FSTAB="${YURUNA_FSTAB_FILE:-/etc/fstab}"
LOCK="${YURUNA_SERVICE_BRINGUP_LOCK:-/run/lock/yuruna-service-bringup.lock}"
ATTEMPTS="${YURUNA_NAS_CREDENTIAL_ATTEMPTS:-5}"
PAUSE="${YURUNA_NAS_CREDENTIAL_PAUSE_SECONDS:-10}"
fail() { echo "yuruna-nas-credential: $NAME: $1" >&2; exit 1; }
case "$NAME" in stash|pool) ;; *) fail "usage: $0 <stash|pool> <credentials-file>" ;; esac
[ -n "$CRED" ] || fail "no credentials file named"
# Read, never sourced: the values are written by the host but this script
# runs as root, and sourcing would execute anything a value carried.
# Only service VMs run this: their seed names the Syzygy that built them,
# where the config service runs.
HOST_IP=$(sed -nE 's/^YURUNA_SYZYGY_SERVICE_IP=([0-9A-Za-z.:-]+)$/\1/p' "$HOST_ENV" 2>/dev/null | head -n1)
PORT=$(sed -nE 's/^YURUNA_CONFIG_SERVICE_PORT=([0-9]+)$/\1/p' "$CDIR/config.env" 2>/dev/null | head -n1)
PORT="${PORT:-8443}"
SAN="yuruna-host-config"
[ -n "$HOST_IP" ] || fail "no host address in $HOST_ENV"
for f in ca.crt client.crt client.key; do
  [ -s "$CDIR/$f" ] || fail "mutual-TLS material $CDIR/$f is absent"
done
command -v curl >/dev/null 2>&1 || fail "curl is not installed"
command -v python3 >/dev/null 2>&1 || fail "python3 is not installed"
# The host config service may still be starting while the guest boots.
JSON=''
i=1
while [ "$i" -le "$ATTEMPTS" ]; do
  JSON=$(curl -sS --max-time 20 --cacert "$CDIR/ca.crt" --cert "$CDIR/client.crt" --key "$CDIR/client.key" \
    --connect-to "$SAN:$PORT:$HOST_IP:$PORT" "https://$SAN:$PORT/v1/nas/$NAME" 2>/dev/null) && [ -n "$JSON" ] && break
  JSON=''
  i=$((i + 1))
  [ "$i" -le "$ATTEMPTS" ] && sleep "$PAUSE"
done
[ -n "$JSON" ] || fail "the config service at $HOST_IP:$PORT did not answer"
# One field per line; a value holding a newline is refused rather than split.
# The address is kept only when it is made of address characters, since it
# becomes a mount option.
FIELDS=$(printf '%s' "$JSON" | python3 -c '
import json, re, sys
d = json.load(sys.stdin)
u, p = str(d.get("username") or ""), str(d.get("password") or "")
np = str(d.get("networkPath") or "")
if not u or not p or "\n" in u + p + np:
    sys.exit(1)
ip = str(d.get("networkIp") or "")
print(u)
print(p)
print(ip if re.fullmatch(r"[0-9A-Fa-f:.]+", ip) else "")
print(np)
' 2>/dev/null) || fail "the config service returned no usable credential"
NAS_USER=$(printf '%s\n' "$FIELDS" | sed -n 1p)
NAS_PASS=$(printf '%s\n' "$FIELDS" | sed -n 2p)
NAS_IP=$(printf '%s\n' "$FIELDS" | sed -n 3p)
# Empty from a config service that does not send the share, which skips the
# moved-share check.
NAS_PATH=$(printf '%s\n' "$FIELDS" | sed -n 4p)
# A share on the building host itself resolves to loopback there; the guest
# reaches that host at its seeded address.
case "$NAS_IP" in 127.*|::1) NAS_IP="$HOST_IP" ;; esac
# A disconnected CIFS mount can make mountpoint's filesystem probe fail.
# Read the mount table without resolving the target; keep the original probe
# as a fallback where findmnt is absent or cannot answer.
share_is_mounted() {
  if command -v findmnt >/dev/null 2>&1 && \
     findmnt --nocanonicalize --mountpoint "$MOUNT" --noheadings --output TARGET >/dev/null 2>&1; then
    return 0
  fi
  mountpoint -q "$MOUNT" 2>/dev/null
}
# Linux refuses a changed primary password while its session is active. A
# password2-only reconfigure leaves that primary alone across successive
# rotations. Both source and target are named so mount does not merge the
# fstab credentials back in. Existing noncredential mount options are retained.
# https://github.com/piastry/cifs-utils/blob/master/mount.cifs.rst
remount_alternate_password() {
  python3 - "$MOUNT" "$CRED" <<'PY_REMOUNT'
import json, os, subprocess, sys, tempfile, time
from pathlib import Path

mount, credentials = sys.argv[1:]
path = None
try:
    table = subprocess.run(["findmnt", "--json", "--nocanonicalize", "--mountpoint", mount,
                            "--output", "SOURCE,OPTIONS"], capture_output=True, text=True, timeout=5, check=True)
    entry = json.loads(table.stdout)["filesystems"][0]
    values = dict(line.split("=", 1) for line in Path(credentials).read_text().splitlines() if "=" in line)
    excluded = {"credentials", "cred", "password", "pass", "password2", "pass2", "username", "user"}
    options = [item for item in entry["options"].split(",") if item.split("=", 1)[0] not in excluded]
    with tempfile.NamedTemporaryFile(mode="w", prefix=".nas-remount-", dir=Path(credentials).parent,
                                     delete=False) as temporary:
        path = Path(temporary.name)
        temporary.write("username=" + values["username"] + "\npassword2=" + values["password"] + "\n")
    deadline = time.monotonic() + 60
    subprocess.run(["mount", "-t", "cifs", "-o", "remount," + ",".join(options) + ",credentials=" + str(path),
                    entry["source"], mount], timeout=60, check=True)
    # Updating the alternate password need not finish the kernel's reconnect.
    # Wait for a bounded filesystem read instead of reporting the mount call alone.
    while time.monotonic() < deadline:
        remaining = deadline - time.monotonic()
        try:
            ready = subprocess.run(["stat", "-f", mount], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                   timeout=min(5, remaining)).returncode == 0
        except subprocess.TimeoutExpired:
            ready = False
        if ready:
            sys.exit(0)
        time.sleep(min(0.5, max(0, deadline - time.monotonic())))
except (OSError, ValueError, KeyError, IndexError, subprocess.SubprocessError):
    pass
finally:
    if path is not None:
        path.unlink(missing_ok=True)
sys.exit(1)
PY_REMOUNT
}
# remount_share: in place, with the credentials file the share's fstab entry names.
remount_share() {
  if timeout 60 mount -o remount "$MOUNT" || remount_alternate_password; then
    echo "yuruna-nas-credential: $NAME: $MOUNT remounted with the current credentials"
  else
    fail "$MOUNT could not be remounted; it keeps its previous session until the guest is rebuilt or the share is remounted by hand"
  fi
}
# mount_late: mount a share the bring-up configured but left unmounted, then
# run the bring-up again so the services use it.
mount_late() {
  if ! awk -v m="$MOUNT" '$1 !~ /^#/ && $2 == m && $3 == "cifs" { found = 1 } END { exit !found }' "$FSTAB" 2>/dev/null; then
    echo "yuruna-nas-credential: $NAME: $MOUNT has no cifs entry in $FSTAB; the bring-up has not configured the share"
    return 0
  fi
  if [ -n "$(ls -A "$MOUNT" 2>/dev/null)" ]; then
    fail "$MOUNT is not mounted and is not empty; move its contents away so the share can be mounted there"
  fi
  command -v flock >/dev/null 2>&1 || fail "flock is not installed, so the share cannot be mounted without risking an overlap with the bring-up"
  exec 9>"$LOCK" || fail "could not open the bring-up lock $LOCK"
  if ! flock -n 9; then
    echo "yuruna-nas-credential: $NAME: a bring-up is running; the next refresh mounts $MOUNT"
    return 0
  fi
  if share_is_mounted; then return 0; fi
  if [ -n "$NAS_IP" ] && ! awk -v m="$MOUNT" '$1 !~ /^#/ && $2 == m && $3 == "cifs" && $4 ~ /(^|,)ip=/ { found = 1 } END { exit !found }' "$FSTAB"; then
    # Replaced through a temporary file, so a failed write never leaves a
    # partial table behind.
    TABLE="$FSTAB.yuruna.$$"
    if awk -v m="$MOUNT" -v ip="$NAS_IP" '$1 !~ /^#/ && $2 == m && $3 == "cifs" { $4 = $4 ",ip=" ip } { print }' "$FSTAB" > "$TABLE" &&
       chmod 0644 "$TABLE" && mv -f "$TABLE" "$FSTAB"; then
      echo "yuruna-nas-credential: $NAME: $MOUNT entry in $FSTAB: ip=(none) -> ip=$NAS_IP"
    else
      rm -f "$TABLE"
      fail "could not add the NAS address to the $MOUNT entry in $FSTAB"
    fi
  fi
  if ! timeout 60 mount "$MOUNT" || ! share_is_mounted; then
    fail "$MOUNT did not mount; the next refresh tries again"
  fi
  echo "yuruna-nas-credential: $NAME: $MOUNT mounted"
  [ -n "$BRINGUP" ] || return 0
  if bash "$BRINGUP"; then
    echo "yuruna-nas-credential: $NAME: $BRINGUP ran again with $MOUNT mounted"
  else
    fail "$BRINGUP failed after $MOUNT was mounted; run it again by hand"
  fi
}
# SMB paths are case-insensitive; one trailing slash is not significant.
same_share() {
  [ -n "$1" ] && [ "$(printf '%s' "${1%/}" | tr '[:upper:]' '[:lower:]')" = "$(printf '%s' "${2%/}" | tr '[:upper:]' '[:lower:]')" ]
}
# set_entry_options: replace the options of the share's fstab entry through a
# temporary file, so a failed write never leaves a partial table behind. The
# previous options are reported before the write, so they stay recoverable from
# the journal whatever the write does.
set_entry_options() {
  TABLE="$FSTAB.yuruna.$$"
  echo "yuruna-nas-credential: $NAME: $MOUNT entry in $FSTAB for $TABLE_SHARE: $OPTIONS -> $1"
  if ! { awk -v m="$MOUNT" -v o="$1" '$1 !~ /^#/ && $2 == m && $3 == "cifs" { $4 = o } { print }' "$FSTAB" > "$TABLE" &&
     chmod 0644 "$TABLE" && mv -f "$TABLE" "$FSTAB"; }; then
    rm -f "$TABLE"
    echo "yuruna-nas-credential: $NAME: could not change the $MOUNT entry in $FSTAB from $OPTIONS to $1" >&2
  fi
}
# release_moved_share: the fstab entry and the seed name the share this guest
# was built for, so a configured share that differs is applied only by a
# rebuild. The previous share takes no new writes: it is unmounted, or detached
# when busy so new path lookups no longer reach it, and its entry gets noauto
# with a marker so it does not mount at boot. Once the configuration names the
# entry's share again, the marker and the noauto added with it are removed. A
# process that already holds files open on a detached share finishes that work
# there.
MOVED=x-yuruna-share-moved
release_moved_share() {
  [ -n "$MOUNT" ] && [ -n "$NAS_PATH" ] || return 0
  TABLE_SHARE=$(awk -v m="$MOUNT" '$1 !~ /^#/ && $2 == m && $3 == "cifs" { print $1; exit }' "$FSTAB" 2>/dev/null)
  [ -n "$TABLE_SHARE" ] || return 0
  OPTIONS=$(awk -v m="$MOUNT" '$1 !~ /^#/ && $2 == m && $3 == "cifs" { print $4; exit }' "$FSTAB" 2>/dev/null)
  if same_share "$TABLE_SHARE" "$NAS_PATH"; then
    case ",$OPTIONS," in
      *",$MOVED,"*)
        # The marker and the last noauto, which is the one added with it; an
        # operator's own noauto stays.
        set_entry_options "$(awk -v o="$OPTIONS" -v x="$MOVED" 'BEGIN {
          n = split(o, t, ","); last = 0
          for (i = 1; i <= n; i++) if (t[i] == "noauto") last = i
          s = ""
          for (i = 1; i <= n; i++) if (t[i] != x && i != last) s = s (s == "" ? "" : ",") t[i]
          print (s == "" ? "defaults" : s)
        }')"
        ;;
    esac
    return 0
  fi
  case ",$OPTIONS," in
    *",$MOVED,"*) ;;
    *) set_entry_options "${OPTIONS:+$OPTIONS,}noauto,$MOVED" ;;
  esac
  if ! share_is_mounted; then STATE='is not mounted'
  elif timeout 30 umount "$MOUNT"; then STATE='was unmounted'
  elif timeout 30 umount -l "$MOUNT"; then STATE='was busy and is detached, so nothing new is written to it'
  else STATE='is still mounted because it could be neither unmounted nor detached; unmount it by hand'
  fi
  fail "the configured $NAME share is $NAS_PATH, but $MOUNT is set up for $TABLE_SHARE, which $STATE; rebuild this VM to use the configured share"
}
release_moved_share
if [ -n "$MOUNT" ] && [ -f "$CRED" ] && \
   [ "$(cat "$CRED" 2>/dev/null)" = "$(printf 'username=%s\npassword=%s' "$NAS_USER" "$NAS_PASS")" ]; then
  if share_is_mounted; then
    if ! timeout 15 stat -f "$MOUNT" >/dev/null 2>&1; then
      echo "yuruna-nas-credential: $NAME: $MOUNT does not answer; remounting it"
      remount_share
    fi
  else
    mount_late
  fi
  echo "yuruna-nas-credential: $NAME: credentials in $CRED are current"
  exit 0
fi
umask 077
TMP="$CRED.tmp.$$"
# printf %s writes the password literally, so vault special characters reach
# the credentials file intact.
printf 'username=%s\npassword=%s\n' "$NAS_USER" "$NAS_PASS" > "$TMP" || fail "could not write $TMP"
if ! { chmod 600 "$TMP" && mv -f "$TMP" "$CRED"; }; then
  rm -f "$TMP"
  fail "could not install $CRED"
fi
echo "yuruna-nas-credential: $NAME: credentials written to $CRED"
if [ -n "$MOUNT" ]; then
  if share_is_mounted; then remount_share; else mount_late; fi
fi
exit 0
