<a id="428405a0-0001"></a>

<a id="poolstorage-ypool-nas----nas-backed-durable-replication"></a>

# Pool storage

Hosts in the Yuruna pool are **reimageable at any time**, exactly like the guests
they test. So host-local storage is treated as fast and **ephemeral**, and
the durable tier is an **optional** NAS share -- the *yuruna
pool storage path* (**ypool-nas**). When configured, each host archives its finished
cycle output to the share over **SMB3** (the one network-file protocol uniform
across Windows, macOS, and Linux). Nothing host-local is load-bearing: wipe a host
and its archived cycles still live on the NAS.

Archiving has two **modes**, selected by `networkStorage.moveLogsToPoolStorage`:
**copy** (the default -- the local folder is kept) and **move** (the local folder is
deleted once the copy is verified, so the share holds the only copy). Everything
below describes copy mode unless it says otherwise; [Move mode](#move-mode-the-share-holds-the-only-copy)
covers what changes.

This document is the **architecture + operations** reference. For
`test.config.yml` parameters (and how to set the SMB password in the
vault) see [test-config.md](test-config.md).

**Local storage without a NAS.** On Windows, macOS or Ubuntu, run
`pwsh operate/lab/New-LocalLabStorage.ps1` to use this host for pool and stash storage.
The command prepares the folders, storage accounts, shares, vault entries, mounts and
configuration. You can repeat the command safely. Each tier has a host alias for the
loopback address. `Connect-YurunaPoolStorage` mounts the local shares over SMB, as it does
for remote shares.

To move to separate hardware, change only the address for each alias.

For subsequent labs on this host, run `pwsh operate/lab/New-Lab.ps1 -Name <lab-name>`. The
command uses the same storage root and share credentials to prevent conflicts. This
procedure applies only to local storage. For a NAS, set the accounts and permissions on
the device. See [operator.md](operator.md#b7-local-shares-for-pool-and-stash-storage).

<a id="428405a0-0002"></a>

## The model

- **Local stays local while a cycle runs.** The runner writes cycle folders to
  `data/log/` unchanged. poolStorage never changes the live data path or its
  performance; in move mode a finished folder is removed only after its copy is
  verified on the share.
- **Stash storage is isolated.** The stash service has its own tier under
  `networkStorage.stash*` -- its own NAS share and account, not the pool's share
  or credential. This page covers only the **pool**
  side (`networkStorage.pool*`); for the stash storage
  reference see [test-config.md](test-config.md) and the stash guide.
- **Replication is a cold archive.** It is a one-way **copy** of
  immutable, finished cycle folders -- not a live data directory -- and the Yuruna hosts
  dashboard reads each host's own HTTP host service, not the NAS. So the
  replicated `<hostID>/` roots stay a durable, browsable backup, not a hot
  path. **The share as a whole is not cold**, though: the
  pool services keep their own live subtrees beside the archive -- the
  pool control service its audit log and status, and the download agent
  the guest-image **Download pool** it continuously writes, re-verifies and
  serves to hosts over HTTP (see [On-share layout](#on-share-layout)). Sizing and
  retention are therefore a live concern, not just an archival one.
- **Per-host namespacing.** Each host writes under
  `<poolStorageMountPoint>/hosts/<hostID>/...`, keyed on the stable opaque `hostID`
  (`runtime/host.uuid`), so many hosts use one share without collision.
- **The three paths are the opt-in.** Any of `poolStorageNetworkPath`,
  `poolStorageSmbAccount`, `poolStorageMountPoint` left empty is a complete no-op:
  no mount, no copy, no background work. Populating all three turns archiving on;
  `moveLogsToPoolStorage` then selects copy vs move.
- **Everything is best-effort** in copy mode: a missing, unreachable,
  misconfigured, or merely slow share never throws and never blocks the
  caller, because the unattended test loop has to keep running regardless.
  Every network-touching subprocess is bounded by a wall-clock cap and killed
  on timeout, so a wedged NAS can never freeze the loop. Move mode is the
  deliberate exception at the edges, described next.

[`Test.LabStorageSetup`](../framework/runner/modules/Test.LabStorageSetup.psm1) handles the
NAS questions for both tiers. `install/Invoke-YurunaSetup.ps1` loads the NAS commands into
its session. Loading them again inside the module would shadow commands the
caller supplied, including the recording substitutes in setup tests.
`Initialize-LabStorage` and `Confirm-LabServiceStorage` load those dependencies
for lab starts. The module imports its prompt helpers directly because
`Start-Syzygy` can ask a question before either storage check runs.

<a id="428405a0-0015"></a>

## The share is mounted only while it is used

A Pool host keeps the pool share mounted only while something on it uses the
share. A runner cycle mounts it when it starts and releases it when it ends,
whichever way the cycle ends; the copy or move at cycle end runs before the
release. Between cycles, while the runner pauses, holds for a lab service or
waits out a failure, the host holds nothing open on the share. That is what lets
a lab be removed after its hosts are paused: a server cannot finish deleting a
folder that a client holds open.

Each user of the share records a lease in the runtime folder: the runner cycle
(`runner`), the configuration check in `Test-RunnerConfig.ps1` (`config-check`), a
manual replication run (`drain`), and the host service while it serves an archived
cycle (`host-service`). A release unmounts the share, without forcing it, only
when no live lease remains, so the end of a cycle leaves the share to a host
service still reading from it. A mount that no live lease holds, such as one
left by a runner that stopped mid-cycle or by a setup step, is released by the
next release: at the end of a cycle, and when the runner starts or exits. A busy
share stays mounted and the runner warns.

The host service mounts the share on request, to serve an older cycle while no
cycle runs, and releases it two minutes after the last such request. On Linux
it mounts through the same passwordless sudoers rule as the runner. A mount that
fails is not tried again for five minutes.

The stash share is never mounted on a Pool host: the configuration check only
confirms its credential and that the server answers, and the stash VM
mounts the share inside the VM. Each cycle release also unmounts a stash share
left mounted on the host.

<a id="428405a0-0003"></a>

<a id="how-replication-works----the-poolstoragereplicator"></a>

## How pool storage replication works

At the end of every cycle, while the cycle still holds the share mounted, the
outer runner
([Test.OuterRunner.psm1](../framework/runner/modules/Test.OuterRunner.psm1)) runs
pool storage replication in the same process through `Invoke-PoolStorageReplication`
([Test.PoolStorage.psm1](../framework/runner/modules/Test.PoolStorage.psm1)).
[Invoke-PoolReplicationWorker.ps1](../framework/runner/modules/Invoke-PoolReplicationWorker.ps1) runs
the same operation manually.

**Bounded in copy mode.** Replication in copy mode starts no new cycle copy once 10
minutes have passed; the cycles it did not reach stay pending and are copied at
the end of the next cycle. A copy already started finishes under its own cap.

**Fail-fast.** Before mounting, the replication process probes `<server>:445` (a bounded TCP
connect, ~5 s). An unreachable NAS is detected in seconds, recorded in the local
ledger (`lastConnectOk=false`, `lastError`), and replication stops -- the backlog is
left for next time.

**Replication backlog.** Each run copies **every** cycle not yet recorded as
replicated, **oldest first**, scanning both the top-level log directory and the
rotated `history.YYYY-MM-DD/` buckets. It is capped at **100 cycles per run**
(`-MaxPerRun`) so a first-time catch-up of a large history can't run for hours;
the next run continues where it left off. Steady state (one new cycle per replication run)
never approaches the cap. A big initial catch-up can be hurried with a one-off
`Invoke-PoolStorageReplication ... -MaxPerRun 500`.

**Atomic -- a cycle is copied, or it is not.** Each cycle is copied into
`<poolStorageMountPoint>/hosts/<hostID>/cycles/<cycle>/`, then a tiny
`.yuruna-complete` **sentinel** file
is written **last**, and only then is the cycle recorded in the ledger. A copy
interrupted partway leaves no sentinel and no ledger entry, so the next run
deletes the incomplete folder and recopies it.

The cycle's identity is its **stable base name** -- a folder moves through
`<base>.incomplete` -> `<base>` -> `<base>.aborted.<UTC>` over its lifecycle
(in-progress -> clean close -> boot-recovered crash), and the ledger/destination
key on the suffix-stripped identity
([Get-CycleFolderIdentity](../framework/runner/modules/Test.Log.psm1)) so a crashed cycle is
replicated **once**, not again under each renamed form.

**Single-instance.** Pool storage replication takes a lock file
(`runtime/poolstorage.drain.lock`) via an atomic create-if-not-exists, recording
its PID **and** process start time. A second replication run exits immediately
if the first is still active. If a process crashed, the next run reclaims its
stale lock. Checking the start time along with the PID prevents a reused PID
from blocking replication indefinitely. The runner uses the same check with
`runner.pid` and `runner.start`.

**Loud-fail vault pre-check.** Before mounting, the replication process confirms a real SMB
credential exists for `poolStorageSmbAccount`. If the user has an empty `vaultKey` **and**
no stored vault entry, mounting would make `Get-Password` auto-generate a random
password the NAS will reject -- so replication **stops with a warning** (no mount,
no junk vault entry). The check is read-only
([Test-VaultEntry](../framework/runner/extension/authentication/default.psm1) -- it never
writes the vault or auto-generates). The fix is the recommended vault setup in
[test-config.md](test-config.md#setting-the-smb-passwords-in-the-vault):
map a nonempty `vaultKey` and `Set-Password` it.

<a id="428405a0-0004"></a>

## On-share layout

```
<poolStorageMountPoint>/
  pool-configuration.git/                           # bare pool configuration repository
  pool-control-service/
    audit.jsonl                             # pool-control UI/API mutations
    status.json                             # last-write / heartbeat snapshot
  hosts/
    info.<hostID>.yml                       # host registry (uuid + fingerprint)
    <hostID>/
      cycles/
        000123.2026-06-10.14-22-08.<hostID>/   # one finished cycle's folder
          ...cycle artifacts...
          .yuruna-complete                     # sentinel: copy verified + committed
        000124.2026-06-10.14-39-51.<hostID>/
          ...
      services/                             # this host's service data (proxy)
        caching-proxy-service/{loki,prometheus,grafana}/
  download-agent-service/
    audit.<agent>.jsonl                     # one line per UI/API mutation, per agent
    status.<agent>.json                     # last-write / heartbeat snapshot, per agent

<image storage root>/
  <hostPlatform>/<imageKey>/                    # ubuntu.kvm/guest.ubuntu.server.26/, ...
    current.<arch>.<variant>.json           # local-mode pointer, written last
    <upstreamFilename>.<sha256[:12]>         # local-mode generation
    <upstreamFilename>.<sha256[:12]>.meta.json  # local-mode metadata sidecar
    .staging/                              # local-mode agent staging
    manual/<arch>.<variant>/                # drop a hand-downloaded artifact here
  .downloads/                              # shared NAS reservations, payloads, and results
```

The **download agent** VM mounts pool storage at `/mnt/yuruna-pool`
and image storage at `/mnt/yuruna-images`. Its audit and status files are
under the pool share's `download-agent-service/` directory. A local lab's
image storage is beside its pool and stash shares under the LabFolder. A
shared NAS's `yuruna.images` directory is directly under the selected SMB
share and can serve several labs.

Generation names include the upstream filename and the first 12 hexadecimal
characters of its SHA-256. Distinct names let a refresh publish a new file
while a host is still streaming the old one. In local mode, the agent writes
the `current.<arch>.<variant>.json` pointer last and retains the current and
previous generation per `(hostPlatform, imageKey, arch, variant)`. In NAS mode,
each attempt stages and publishes under `.downloads/`, adding its attempt
ID to the filename. The agent writes the verified result record last. Shared
generations remain until an operator deletes them manually. The normal catalog
walk skips dot-prefixed directories.

Use the `manual/` drop folder for Windows 11 media the agent cannot resolve.
The agent checks the drop on its next scan. See
[download-agent.md](download-agent.md#when-the-resolver-is-refused-the-drop-folder).
These are full guest ISOs and cloud images, so budget for the families the
lab's host platforms use. The UI's totals row reports the current draw. See
[pool-admin.md](pool-admin.md#4207d71a-0016).

Each run also refreshes `hosts/info.<hostID>.yml` with this host's uuid + a
hardware fingerprint, so a reimaged box can **reclaim** its prior `hostID` instead
of re-keying -- see [Host identity & reimage reclaim](#host-identity--reimage-reclaim).
A host that declines the reclaim (or whose hardware no longer matches) re-keys with
a new `runtime/host.uuid`, so its later cycles land under a new `<hostID>/` root and
old archives are never overwritten. Orphaned roots from retired hosts accrete on the
share; pruning them is a manual housekeeping task.

<a id="428405a0-0005"></a>

## The local ledger

`runtime/poolstorage.state.json` is the **source of truth** for what has been
replicated (the share is never consulted to decide). Written atomically
(temp + rename). Shape:

```json
{
  "replicated": { "000123.2026-06-10.14-22-08.<hostID>": "2026-06-10T14:40:11Z" },
  "lastAttemptUtc": "2026-06-10T14:40:09Z",
  "lastConnectOk": true,
  "lastError": "",
  "pendingCount": 0,
  "lastCopied": 1,

  "recentArchivedBytes": [1043216384, 998244352],
  "movedRecent": [ { "cycle": "000123....", "utc": "...", "bytes": 1043216384 } ],
  "lastMove": { "utc": "...", "moved": 1, "deleted": 1, "spaceShort": false,
                "freeBytes": 91234567890, "requiredBytes": 3293216384 }
}
```

`recentArchivedBytes` is a rolling sample of the last few archived cycle sizes,
recorded in **both** modes so a host switched to move mode already has a real
projection to size its space check against. `movedRecent` and `lastMove` are
diagnostics for move mode.

Entries whose cycle folder no longer exists locally (rotated fully away) are
pruned so the ledger stays bounded. The ledger lives on the host's **ephemeral**
disk: a reimaged host loses it and replicates its small local backlog again -- wasted work, never lost or duplicated data, since copies are idempotent
onto immutable folders.

In move mode the pruning empties the `replicated` map almost as fast as it fills,
because every archived cycle's local folder is deleted. That is safe rather than
alarming: the pending set is *local folders minus the ledger*, so a folder that is
gone locally can never re-enter it. The durable record of what was archived is the
share itself -- each committed folder carries a `.yuruna-complete` sentinel.

<a id="428405a0-0006"></a>

## Move mode: the share holds the only copy

With `networkStorage.moveLogsToPoolStorage: true`, each finished cycle is copied,
**verified**, and then deleted locally. Three things change.

**It has no overall deadline.** Copy mode stops starting copies after 10 minutes
and leaves the rest for the next cycle; move mode cannot, because whether the copy
succeeded is part of the cycle's verdict. Each copy is bounded to 10 minutes. A slow
NAS produces a warning, not a failure -- a slow share is not a full one.

**The commit order is load-bearing.** Verify -> sentinel -> ledger -> delete. Every
interruption in that sequence is recovered on the next run:

| Killed | Recovery |
|---|---|
| before the sentinel | the destination is sentinel-less, so it is nobody's archive: the next run deletes and recopies it |
| after the sentinel, before the ledger | the cycle is still pending, and the run **adopts** the finished archive rather than re-copying -- re-verifying would compare a possibly half-deleted local source against a complete copy, fail, and delete a perfectly good archive |
| during the delete | the cycle is no longer pending, so a **delete-sweep** at the start of each run finishes it |

**Verification is shape, not content.** Recursive file count and total bytes, source
against destination, before the sentinel is written. Hashing multi-gigabyte folders
across SMB every cycle costs far more than it buys, and rsync/robocopy already verify
each file's own transfer; what this catches is the truncated or partial tree a
connection that dropped mid-copy leaves behind, which a per-file check cannot see
because the missing files were never attempted.

What is never moved: the **live cycle** and any folder whose on-disk leaf still ends
in `.incomplete`. Rotated `history.YYYY-MM-DD/` buckets **are** archived, flattened
into `cycles/` -- on-share leaves are always the bare cycle identity, with
`.incomplete` / `.aborted.<UTC>` suffixes stripped.

<a id="428405a0-0007"></a>

### Free space, and what a full share does

A share with no room is the one archiving failure that **fails the cycle**, because
in move mode a cycle whose results cannot be archived has lost them. Two checks, one
shared rule -- `free >= ceil(size x 1.10) + 2 GiB reserve`:

- **Before each cycle**, projected from the largest of the last five archived cycles
  (1 GiB floor when there is no sample). Short => the cycle **does not start**: the
  runner records `pool_storage_full` and takes its normal failure pause, which ends
  on a config edit, a new framework/project commit, the dashboard's Start cycle, or
  the one-hour cap -- then re-checks. A cycle that would run for 45 minutes only to
  fail at the end is not worth running.
- **Before each copy**, against the folder's measured size. Short => nothing is copied
  and nothing is deleted; the cycle is marked failed.

The 2 GiB reserve protects the share's **other** tenants -- the guest-image download
pool, the proxy's observability archive, `pool-configuration.git` -- from being squeezed to
zero by archiving. Thresholds are code constants in `Test.PoolStorage.psm1`, next to
the wall-clock caps.

A share whose free space cannot be measured never fails anything: the copy proceeds
and fails loudly on its own if the share really is full.

**Nothing prunes the share.** Running out of room is an expected, recoverable state
whose remedy is a human deleting old archives -- which is exactly what the failure
message says. `operate/pool/Remove-PoolHost.ps1` removes a retired host's whole archive
root (and its pre-unification one, if any).

<a id="428405a0-0008"></a>

## Reading archived results after the local copy is gone

Every link in the product still names the local URL (`log/<cycle>/...`), recorded in
`status.json` history rows written while the folder was local. Rather than rewriting
those after the fact, two read paths resolve them against the share:

- **The host's own host service** re-roots a `log/...` request at
  `<poolStorageMountPoint>/hosts/<hostID>/cycles/` when the local file is gone,
  mapping the URL onto the flat share layout (a leading `history.<date>/` segment is
  dropped and lifecycle suffixes are stripped). The same containment and denylist
  checks apply to the share root as to the local one, and only this host's own
  `hostID` is ever used. The `/cycle/<n>` short link and the `.zip` share page use
  the same fallback, so **Share cycle results** keeps working. The `/log/` index
  merges archived cycle names in, so the directory does not look empty.
- **The pool aggregator** serves the share directly at
  `/archive/<hostID>/cycles/<cycle>/...` on `:9400`, from the mount the proxy
  already has (`-pool-archive-root`). `/go/cycle` -- the dashboard's *Open cycle
  results* link -- redirects there whenever the cycle is committed on the share, which
  keeps the link working even when the host is switched off or reimaged. Only
  sentinel-complete folders resolve, so a click can never land inside a copy that is
  still running. A `yuruna_pool_archive_available` gauge reports 0 when the proxy's
  NAS mount is away.

Neither path changes any recorded URL, so `Test.Status.psm1`, `Test.Log.psm1` and the
dashboard JS are untouched.

<a id="428405a0-0009"></a>

## Host identity & reimage reclaim

A host's pool identity is `runtime/host.uuid` (a `42`-prefixed 32-hex id). It
lives on the **ephemeral** disk, so a reimage would normally mint a fresh uuid
and fork the host's pool history. To avoid that:

- **Registry.** After every successful replication run the host writes
  `hosts/info.<hostID>.yml` to the share, carrying its `hostUuid`, `hostname`,
  `hostPlatform`/`platform`, and a hardware **fingerprint** (SMBIOS product UUID,
  baseboard serial, MAC addresses, CPU model/count, RAM size). Best-effort --
  never blocks replication.
- **Reclaim.** `Enable-TestAutomation` (all three host platforms) ends with an
  interactive **"Configure poolStorage now?"** prompt. On a host with **no local
  uuid**, it mounts the share, fingerprints the hardware, scans `hosts/` and
  **scores** each record against this hardware. A confident single match is
  offered for reclaim (**operator confirms -- never silent**); the chosen uuid is
  written to `runtime/host.uuid` so the next cycle adopts it. Ambiguous or
  multiple strong matches are listed and default to a new uuid. Decline the prompt
  and a **new uuid is minted** (with a warning that reconnecting the history later
  is harder).
- **Why the fingerprint is captured at enable time.** The strong, near-unique keys
  (`/sys/class/dmi/id/product_uuid`, `board_serial`) are **root-only on Linux**,
  which the unprivileged replication process cannot read. `Enable-TestAutomation` has
  sudo primed, so it captures the full fingerprint once and caches it to
  `runtime/host.hwid.json`; replication uses that cached fingerprint. A host that never
  ran the enable step still publishes a degraded (non-privileged) fingerprint --
  weaker, but MAC + CPU + RAM still corroborate.
- **Match weighting.** SMBIOS UUID and baseboard serial are strong (near-unique);
  a MAC overlap is medium (NICs can be swapped/cloned); CPU/RAM/platform only
  corroborate. Firmware placeholders (`Default string`, all-zero UUIDs, etc.) are
  treated as absent so two unrelated boards never match on junk. A strong key
  alone clears the suggest threshold; corroboration alone needs several agreeing
  weak fields. The operator-confirm step is the backstop against a wrong reclaim
  (e.g. cloned VM SMBIOS).
- **Noninteractive runs** (CI, an installer that redirects stdin) **skip** the
  prompt with a warning; re-run `Enable-TestAutomation` in a terminal to configure
  poolStorage and reclaim. The prompt is also skipped under `-WhatIf`.

<a id="428405a0-000a"></a>

## Per-OS mount + the Linux sudo precondition

The mount is idempotent (a correctly-mounted share is a no-op) and every native
mount/copy subprocess is wall-clock-bounded + killed on timeout, so a wedged NAS
can never stall replication.

| OS | Mount | Credential handling |
|---|---|---|
| **Windows** | `New-SmbMapping` (in-process, `-Persistent`) | Password passed in-process; never on a command line. |
| **Linux** | `sudo -n mount -t cifs` | A `0600` credentials file written **before** the secret, deleted after the mount; password never on `ps`. |
| **macOS** | `mount_smbfs -N` | Credentials are URL-encoded into the mount URL (so `@ # % & + =` in a password don't corrupt it). The password is briefly on the `mount_smbfs` argv (visible to `ps`); keychain integration is a future hardening. |

**Linux precondition -- passwordless sudo for the mount.** `sudo -n` never prompts;
without a `NOPASSWD` rule it fails fast (recorded in `lastError`, loop unaffected)
and the share is never archived. The `/etc/sudoers.d/yuruna-poolstorage` drop-in
grants the test account the exact commands the mount runs for each configured
tier (pool and stash), not the `mkdir`, `mount` and `umount` binaries: a bare
`mount` grant lets the account mount any file system over any directory, which is
root access. Per tier the rule names `mkdir -p <localPath>` (used when `localPath` sits
under a **root-owned** parent such as `/mnt`, since `mount` does not create its
own target), the full `mount -t cifs <share> <localPath> -o credentials=...`
line, and `umount <localPath>`. The credentials file therefore has a fixed path
per mount point under the runtime directory; it is created owner-only, holds the
password only for the `mount()` call and is deleted after it. The rule also
grants each binary's `--version` and a marker, `true yuruna-poolstorage-<hash>`,
whose hash covers the whole rule. Example (one line; adjust binary paths to your
distro):

```
test ALL=(root) NOPASSWD: /usr/bin/mkdir -p /mnt/yuruna.pool, /usr/bin/mount -t cifs //nas/yuruna.pool /mnt/yuruna.pool -o credentials\=/home/test/yuruna/data/runtime/poolstorage.0123456789abcdef.cifs.cred\,vers\=3.0\,uid\=1000\,gid\=1000\,iocharset\=utf8\,nofail, /usr/bin/umount /mnt/yuruna.pool, /usr/bin/mkdir --version, /usr/bin/mount --version, /usr/bin/umount --version, /usr/bin/true yuruna-poolstorage-0123456789abcdef
```

Because the rule names the share and the mount point, changing either in
`test.config.yml` needs the rule installed again; until then the mount reports
that the installed drop-in does not name its command. A path sudoers cannot match
exactly (whitespace, a quote or a wildcard character) is refused when the rule is
built. A superseded mount left at an earlier mount point is no longer covered by
the rule, so its cleanup falls back to an unprivileged `umount`.

**`Sync-HostConfiguration` and guided setup install this for you.** The
unattended runner cannot self-elevate, but an interactive config sync can obtain
sudo authorization once. The installer resolves the account, the real
`mkdir`/`mount`/`umount`/`true` paths and the configured tiers, writes the rule
and validates it with `visudo -cf`, removing an invalid rule. The same step is
available directly as `Set-PoolStorageSudoers`.

Readiness executes each binary's harmless `--version` and the marker through
`sudo -n -k`. This proves `NOPASSWD` works without consulting or clearing the
operator's cached authorization. `sudo -n -l` only proves the command is
permitted and can succeed with an ordinary password-protected rule while the
cache is warm. The marker answers only while the installed drop-in is the rule
for the current configuration, so a rule written for other mount points, or the
broad grant of an older release, is replaced. The installer repeats the uncached
probes before reporting success, so an overriding sudoers rule is detected. It
is a no-op when the current rule already works and applies only on Linux; macOS
and Windows mounts need no sudo.

Under `-NonInteractive`, an already-authorized sudo cache allows installation
through bounded `sudo -n` commands. A cold cache returns the manual installation
instructions without prompting. [Guided setup](../install/README.md#guided-setup)
takes sudo authorization before the no-prompt phase and repairs both pool and
stash storage mounts. Its hidden SMB password questions are separate from the sudo
login password; Enter retains a stored SMB credential. Existing storage
coordinates and local mount paths are retained unless the operator chooses
replacements. Answer files use `storage.networkPath` / `storage.networkUser`
for the pool and `storage.stashStorageNetworkPath` /
`storage.stashStorageSmbAccount` for the stash, with existing config values
filling omissions. Unattended runs require the real SMB credentials in the
vault beforehand; passwords never belong in an answer file.

<a id="428405a0-000b"></a>

### Guest-side pool NAS CIFS mount options

The table above is the host side. The service guests -- the download agent and
pool control VMs -- mount the same share themselves, at `/mnt/yuruna-pool`, and
persist it through `/etc/fstab` so it survives a reboot and so systemd exposes a
`.mount` unit the daemon can order `After=`. The option string is short and every
part of it is load-bearing:

```
credentials=/etc/yuruna/pool-nas.cifs.cred,vers=3.0,uid=<svc>,gid=<svc>,file_mode=0666,dir_mode=0777,noperm,nofail,_netdev[,ip=<addr>]
```

**The modes are a mapping, not a permission choice.** CIFS has no per-file POSIX
ownership to expose: the whole mount is presented as belonging to one `uid`/`gid`,
and `file_mode`/`dir_mode` are the permission bits every object on it appears to
carry. The server then maps that mount mode onto the ACL of objects the guest
CREATES -- so a tight `dir_mode` does not harden anything, it locks each new folder
to its single creator, and the hosts that have to read the pool back (guest images,
the audit log, archived cycles) lose access to everything the VM wrote. The open
`0777`/`0666` pair is chosen to MATCH the parent share; the share's own ACL is where
access is actually decided. `noperm` tells the client to stop second-guessing with a
local permission check the server will re-evaluate anyway.

**`ip=` covers name resolution the guest does not have.** The share is configured as
a UNC path, and its server component is frequently a bare NetBIOS name or a
host-side alias that only the host's resolver knows. A guest on a hypervisor-private
network cannot resolve either, and the mount fails at name lookup before any
credential is tried. `ip=` hands cifs the address directly and leaves the UNC name
intact for the SMB session. The value is baked by `Get-YurunaPoolSeedValue`, which
never emits an address a guest cannot dial, so it is safe to pass unconditionally
whenever it is present.

**Only the LOCAL fallback directory is ever `chown`ed.** After creating the state
dir, the installers check `mountpoint -q` and run `chown` only when the path is NOT
on the share. On a mounted share the `uid`/`gid` options have already placed
ownership, so the `chown` would buy nothing -- and worse, on a mode-mapped mount it
can push an owner-only ACL back onto the server and lock the hosts out of the
pool the guest is maintaining. When the mount is absent the daemon degrades to a
local directory that really is POSIX-owned, and there the `chown` is what lets the
unprivileged service user write.

`iocharset=utf8` is deliberately absent: `nls_utf8` is not built into the minimal
cloud kernel and requesting it fails the mount with `error(79)`. Every name in the
pool is ASCII. `nofail` and `_netdev` keep a NAS outage from wedging boot -- the
daemons are written to start without the share and report it as unavailable rather
than refusing to run.

<a id="428405a0-000c"></a>

## What is -- and isn't -- replicated

- **Replicated:** each host's finished **cycle output** (logs, screenshots, NDJSON
  events, diagnostics) -- the per-cycle folders.
- **Not replicated:** the **Squid cache** (`/var/spool/squid`). It is fully
  rebuildable from upstream and is handled by Squid itself; copying it would
  be churn with no durability value.
- **Service data (caching proxy):** the proxy's **Loki, Prometheus, and Grafana**
  data -- archived to ypool-nas by the guest itself (see *Service replication* below).
  The **stash** service is deferred (no data dir yet); zot's OCI cache is excluded
  too (rebuildable).

<a id="428405a0-000d"></a>

<a id="service-replication-caching-proxy-service"></a>

## Service replication (caching proxy)

Beyond the host-side cycle replication above, the cache VM archives its own
**observability data** to the same share so a reimaged proxy can be restored.
The proxy mounts the share with credentials fetched at runtime from the host
configuration service, and its hourly `ypool-nas-replicate.timer` copies the data to
`<poolStorageNetworkPath>/hosts/<hostID>/services/caching-proxy-service/<svc>/`.

- **Replicated:** `loki` + `prometheus` via `rsync -a` (crash-consistent, additive);
  `grafana` via `sqlite3 .backup` of the live `grafana.db` (a plain rsync of an open
  WAL sqlite can restore corrupt) plus an rsync of the rest. **Excluded:** squid +
  zot (caches), alloy (tail cursor).
- **Account (`networkStorage.poolStorageSmbAccount`).** The proxy mounts with the **single**
  `poolStorageSmbAccount` -- the same account the host uses for cycle replication, with no
  separate guest credential. **Operator prerequisite:** scope `poolStorageSmbAccount`
  **storage-only** on the NAS -- write access to `poolStorageNetworkPath` and nothing else -- and
  `Set-Password` its vault entry. **The password is NOT baked into the seed:** the proxy
  fetches it at boot and hourly from the **configuration service** over mutual TLS
  (`yuruna-config-fetch pool` -> `GET /v1/nas/pool`), writing `/etc/yuruna/ypool-nas.cifs.cred`
  (0600) and remounting on change -- so **rotating the vault password reaches the running
  proxy without a rebuild** (the host serves the current value live via `Get-Password`).
  Because the account is storage-only, a leaked credential is confined to the pool share
  (no host login, no other service). Empty `poolStorageSmbAccount` => service replication stays off.
- **Enablement** is baked at VM-create time: the seed gets `YPOOL_NAS_REPLICATE=true`
  whenever poolStorage is **configured** (the three `poolStorage*` paths set) -- the
  password need not exist at bake time. Until the vault entry is set, the configuration
  service answers `503` for `/v1/nas/pool`, the credential file stays empty, the mount
  fails (`nofail`), and replication no-ops -- self-healing on the next hourly run once you
  `Set-Password`. Activating the dynamic fetch requires a baked **client certificate**
  (minted by the host configuration service CA at VM-create); without it the proxy can't fetch and the
  share stays unmounted.
- **Reachability:** the proxy must be on a **LAN-routable (bridged)** network to reach
  the NAS; on a NAT proxy (Default Switch / UTM Shared NAT / Hyper-V-on-Wi-Fi) the mount
  fails (nofail) and replication silently no-ops -- visible at the breadcrumb below.
- **Visibility:** the proxy publishes `http://<proxy>/ypool-nas-status`
  (`last_attempt=... mounted=0|1 rc_loki=... rc_prometheus=... rc_grafana=...`) and logs to
  `journalctl -u ypool-nas-replicate`.

<a id="428405a0-000e"></a>

<a id="restoring-the-caching-proxy-service-after-a-reimage-manual"></a>

### Restoring the caching proxy after a reimage (manual)
Replication is one-way; restore is a documented manual step. On the fresh proxy, with
the share mounted at `/mnt/ypool-nas`:
```sh
systemctl stop loki prometheus grafana-server
for s in loki prometheus grafana; do
  rsync -a "/mnt/ypool-nas/hosts/<hostID>/services/caching-proxy-service/$s/" "/var/lib/$s/"
done
chown -R loki:loki /var/lib/loki; chown -R prometheus:prometheus /var/lib/prometheus; chown -R grafana:grafana /var/lib/grafana
systemctl start loki prometheus grafana-server
```
(Grafana also self-rebuilds its data sources + dashboards from the seed's provisioning,
so a restore mainly recovers retained metrics/logs + any runtime dashboard edits.)

A proxy that has not been rebuilt since the per-host roots were unified is still
writing to the pre-unification `/mnt/ypool-nas/<hostID>/services/...` path. Restore
from whichever of the two roots actually holds data; the proxy moves to the
`hosts/` root on its next rebuild.

<a id="428405a0-000f"></a>

## Syncing a new host's config from a reference host

<a id="428405a0-0010"></a>

### A reference host on older key names

The sync rewrites retired key spellings onto their current paths before it reads
anything, so a reference host that has not been reconciled still hands over its
configuration. This matters most for `networkStorage`: the converter reads a
missing `poolStorageNetworkPath` as *"the reference has no pool storage"* and
**clears the tier**, which also removes the user names, which leaves the
credential sync with nothing to fetch. A reference one rename behind would
therefore erase the section it was asked for, reporting only that the tier was
being cleared.

The renames it handles are in `Get-RetiredConfigKeyMap`
(`framework/runner/modules/Test.ConfigNaming.psm1`) -- including the six
`networkStorage.pool*`/`stash*` -> `*Storage*` moves and unit changes such as
`cycle.stepTimeoutMinutes` -> `stepTimeoutSeconds` (x60).

The conversion applies to **one sync**. The reference host continues to supply the old
names. The sync gives a warning and instructions for a permanent correction. On the
reference host, run `pwsh framework/tools/Convert-RunnerConfig.ps1`. Then run
`pwsh operate/Test-RunnerConfig.ps1`.

<a id="428405a0-0011"></a>

### The copy itself

On a new host or a host with a new image, run
`framework/host/<type>/Sync-HostConfiguration.ps1 -ReferenceHost <name-or-ip>`. Select the
script for the local operating system. On Windows, use an administrator session to write
the hosts file. Each of the three scripts uses
`framework/runner/modules/Test.HostConfigSync.psm1` to copy `test.config.yml` from an
operational pool host. The reference host can use a different supported platform.

**Opting out of pool membership (`-NoPool`).** A disposable or self-verification
host -- e.g. the `example/nested.host` nested-host cycle -- that only needs the
reference host's *cache* but must NOT join the pool can pass `-NoPool`: the sync
drops the `pool` + `networkStorage` nodes, so the host never mounts the NAS,
replicates cycles, or writes a `hosts/info.<hostID>.yml` record. Without it an
ephemeral host (a fresh `hostID` every rebuild) leaves a new dead entry in the
pool set on each run. `vmStart.cachingProxyIPAddress` + `repositories.*` still come
across, so cache reuse is unaffected.

What it does, in order:

1. **Copy + convert.** Fetches the reference config over its host service
   (`GET /control/test-config`, JSON) and converts the platform-specific
   values: share paths get the local slash style (`\\server\share` vs
   `//server/share`), and an EMPTY local mount path gets the local
   convention -- `y:`/`z:` (Windows), `/mnt/<server>` (Ubuntu),
   `~/.yuruna/mounts/<tier>/<server>` (macOS). An already-populated local mount path is
   kept (it reflects a working mount). The local `secrets` node survives;
   the reference's is never adopted. Non-portable reference values
   (`file://` projectUrl, absolute `pool.localClonePath`) are kept local
   with a warning. The write is atomic and archives the preceding bytes
   under `config/previous/test.config.yml/`.
2. **Hosts-file alias.** Each networkStorage server name (e.g. `ypool-nas`)
   is reconciled against the reference host's own resolution of it
   (`GET /control/host-aliases`) -- the reference is the source of truth, so
   its address is adopted whenever it disagrees with what this host resolves
   the name to. That makes a re-run repair a **stale** alias (a NAS that
   moved address) instead of keeping the old entry because it still
   "resolves". If the addresses differ, the sync runs
   `framework/automation/Set-HostAlias.ps1` (with sudo on Linux and macOS). If the
   addresses agree, the file stays the same.

   If the reference supplies no address, the sync keeps a valid local entry. Only an
   unresolved name causes a prompt. If the request fails, the sync reports the cause from
   the server. For example, a host service that starts without its modules returns HTTP
   500. In this case, restart the service on the reference host.
3. **Vault credential.** Each networkStorage user's credential is reconciled
   against the reference's `GET /control/vault-credential`. That route is
   gated by the internal authentication key (the same one that
   gates the aggregator's push ingest, and 503 until it is configured):
   the request proves token knowledge via an HMAC (the token never crosses
   the wire) and the response password is AES-GCM encrypted with a key
   derived from the token, so nothing crosses the plain-HTTP LAN in
   cleartext. Because that gate is mandatory, **credentials sync only once an
   internal authentication key is provisioned on BOTH hosts** -- the reference (so it
   will serve) and this host (so it can unlock). Before prompting, the sync
   probes the reference: one with no token of its own says so in one
   actionable line (naming
   `Register-LabHost.ps1`) instead of asking for a token and then a
   password it could never have used. With the token in place a re-run
   **refreshes a rotated password** -- the fetched value is compared to the
   stored one and rewritten only when they differ. A user that already has a
   local entry and no key available is kept as-is (pass `-InternalAuthenticationKey`, or
   store an `internal-auth-key`, to have re-runs check it against the
   reference). Values are stored with `Set-Password`; an operator prompt is
   the last resort, only for a missing entry the reference cannot serve.
4. **Mount prerequisite (Linux).** Offers to install the passwordless-sudo
   drop-in the poolStorage mount needs, so validation's mount succeeds instead
   of warning while the runner buffers locally. See the Linux precondition
   above; no-op on macOS/Windows and when already configured.
5. **Validate.** Runs `pwsh operate/Test-RunnerConfig.ps1` (skippable with
   `-SkipValidation`) so a wrong password / share typo / missing sudoers rule
   surfaces immediately -- the same gate described below. Its framework/project
   freshness and `projectUrl` reachability checks authenticate to github.com
   with `GH_TOKEN` when set (plain `git` does not read `GH_TOKEN` on its own),
   so a private remote neither fails the check nor blocks on a credential
   prompt.

`-NonInteractive` never prompts (skips with warnings instead);
`-WhatIf` previews. A repeat run with nothing to change writes nothing; re-run
it to pull updated values (a moved NAS, a rotated password) from the reference
host.

<a id="428405a0-0012"></a>

## Operating & troubleshooting

`pwsh operate/Test-RunnerConfig.ps1` is the preflight check -- it validates the
networkStorage pool block (all three pool paths set, a usable vault credential so
the mount won't auto-generate a junk password, and SMB `:445` reachability) before
a cycle runs. When the credential is configured **and** the server is reachable, it
**actively mounts `poolStorageMountPoint` and creates the per-host
folder `<poolStorageMountPoint>/hosts/<hostID>`** -- the same write that pool storage replication performs -- so a wrong
SMB password, a share-name typo, a missing Linux passwordless-sudo rule, or a
read-only share is caught here instead of failing silently at cycle end.
With `moveLogsToPoolStorage: true` a failure of this active step is a **FAIL that stops the
cycle** (the gate refuses to start until it is fixed, or you bypass it with
`-SkipPreCycleConfigCheck`) -- the local copy is about to be deleted, so archiving has to work.
In copy mode it is advisory only, since the local folder survives regardless. A merely-offline
NAS (no answer on `:445`) stays a WARN -- the loop retries it each cycle, so it
never blocks a healthy run.

`Start-TestRunner`, `Debug-TestSequence`, and `Invoke-ProjectCycle` all run this
same gate at startup, so all three refuse to begin when `moveLogsToPoolStorage` is on
and the share is not writable. The one-shot entry points never archive on their own:
a finished folder from `Debug-TestSequence` / `Invoke-ProjectCycle` waits for the
next runner-driven cycle.

Pool storage replication keeps its local state in the runtime directory.

| File | Purpose |
|---|---|
| `runtime/poolstorage.state.json` | the ledger (archived set + last-run status + the move diagnostics) |
| `runtime/poolstorage.drain.lock` | single-instance lock (`{pid,startTicks}`); absent between runs. Taken by the archiver itself, so it covers manual replication and the runner's copy or move |
| `runtime/poolstorage.lease.<key>.<user>.lock` | one lease per user of the mounted share (`runner`, `config-check`, `drain`, `host-service`), named for the mount point; see [the share is mounted only while it is used](#the-share-is-mounted-only-while-it-is-used) |
| `runtime/poolstorage.mount.<key>.lock` | serializes the mounts and releases that leases make |
| `runtime/poolstorage.space-fail.notified` | latch so a share that stays full alerts once per streak rather than once per hour; cleared by the next run that finds room |

A replication summary might read `connectOk=True copied=20 pending=1097 error=''`.

**Run pool storage replication manually** (without waiting for a cycle), from a runner-active shell
where `$env:YURUNA_*` are set:

```powershell
pwsh -NoProfile -File ./framework/runner/modules/Invoke-PoolReplicationWorker.ps1 -HostID '<hostID>'
```

The script resolves the mode from config, so a hand-run on a move-mode host moves
(and deletes) exactly as the runner would. It takes the same single-instance lock,
so it is safe to run while the runner is going -- one of the two waits for the
next cycle.

or call the function directly after importing the module set
(`Test.PoolStorage`, `Test.StateFile`, `Test.Config`, and the authentication
extension):

```powershell
Import-Module ./framework/runner/modules/Test.PoolStorage.psm1 -Force
Invoke-PoolStorageReplication -HostID '<hostID>' -LogDir $env:YURUNA_LOG_DIR -RuntimeDir $env:YURUNA_RUNTIME_DIR -MaxPerRun 500
```

Common findings:

- **`connectOk=False, error='server unreachable...'`** -- the TCP-445 probe failed:
  NAS off, wrong `poolStorageNetworkPath`, or a firewall. The loop is unaffected; the backlog
  resumes when the NAS returns.
- **`error='vault credential not configured'`** -- the loud-fail pre-check: set the
  `poolStorageSmbAccount` password per [test-config.md](test-config.md#setting-the-smb-passwords-in-the-vault).
- **`error='mount failed'` on Linux** -- usually missing passwordless sudo for
  `mount` (see the precondition above).
- **Linux: a message blames the `networkUser` password, but the password is
  correct** -- read the mount's own line first. If it ends in a sudo refusal
  (`sudo: a password is required` on the C sudo, `sudo: interactive
  authentication is required` on sudo-rs, which is Ubuntu's default sudo from
  25.10 on), then `mount` never ran, the NAS was never contacted, and the
  credential cannot be the cause: fix the drop-in, not the password. Confirm in
  one harmless command -- `sudo -n -k /usr/bin/mount --version` exits 0 when the
  `NOPASSWD` rule is in effect, even without a cached login credential. Check it
  *while the failure is happening*: sudo-rs writes **no**
  log entry for a refused `sudo -n`, so nothing on the host records the moment
  afterward. If the rule answers but the mount was still refused, look for
  another `/etc/sudoers.d` file sorting **after** the poolStorage drop-in -- the
  last matching rule wins, so a later one re-requiring a password overrides it.
- **The cycle won't start, gate FAILs on `poolStorageMountPoint / per-host folder
  preflight FAILED`** -- `moveLogsToPoolStorage: true` and the active preflight could not
  mount the share or could not create `<poolStorageMountPoint>/hosts/<hostID>` on it. The FAIL line
  names the stage: a *mount* failure points at the password / share name / Linux
  sudo; a *folder* failure points at a read-only share or missing write
  permission for `poolStorageSmbAccount` under `poolStorageMountPoint`. Fix the share, or set
  `moveLogsToPoolStorage: false` (downgrades it to advisory), or bypass once with
  `-SkipPreCycleConfigCheck` for an unrelated in-progress edit.
- **`spaceShort=True`, or the cycle fails with `pool_storage_full`** -- the share is
  out of room (see [Free space](#free-space-and-what-a-full-share-does)). Nothing was
  archived and nothing was deleted, so no results were lost. First, examine the volume.
  The guest images under `images/` usually use the most space.

  Delete old archives under `<poolStorageMountPoint>/hosts/*/cycles/`, or use
  `operate/pool/Remove-PoolHost.ps1` to remove obsolete hosts. The runner measures the
  free space before each cycle and starts again automatically.
- **A dashboard cycle link 404s on a move-mode host** -- the host's own host service
  serves archived cycles from its mount, and the aggregator serves them from the
  proxy's. If both are away the results are reachable only from the NAS directly.
  `yuruna_pool_archive_available 0` on the proxy's `/metrics` means its mount is the
  one that is gone; `mountpoint -q /mnt/ypool-nas` on the proxy confirms it.
- **Local disk keeps growing on a move-mode host** -- archiving is not reaching the
  share at all. Move mode never deletes a folder it did not verify, so a NAS that is
  unreachable, unmountable or credential-broken leaves everything local by design.
  The health warning at each cycle end names the cause; rotation still caps the
  directory, so this is bounded, not unbounded.
- **`another poolStorage run holds the lock`** -- a previous run is still working
  through a backlog (a first archiving pass after a long outage can take a while).
  This cycle's results stay local and the next run picks them up. Nothing is lost.
- **The whole config won't load** -- a Windows drive-letter `poolStorageMountPoint` must be
  **quoted** in YAML (`poolStorageMountPoint: 'w:'`, not `w:`); unquoted it breaks the entire
  `test.config.yml` parse. See the YAML-quoting note in [test-config.md](test-config.md).
- **macOS: the mount is refused however correct the password is** -- macOS keeps a
  separate credential per authentication authority and `smbd` accepts only the
  SMB-NT one, which `sysadminctl` never creates. Every other check passes on such
  an account, including `dscl . -authonly`, which is why the credential looks
  fine. Enable the hash type and re-set the password (only passwords set
  *after* the change get an SMB-NT hash, so both commands are required):
  `sudo pwpolicy -u yuruna-pool -sethashtypes SMB-NT on` then
  `sudo sysadminctl -resetPasswordFor yuruna-pool -newPassword '<lab-vault password>'`.
  `New-LocalLabStorage.ps1` does this itself and proves it with an `smbutil`
  probe; the manual fix is for accounts it did not create.
- **In a guest: `cifs_mount failed w/return code = -111`** -- not a credential
  problem. `-111` is a refused TCP connection, so the guest *did* get an address
  and dialed it: classically the share's server name resolving to something
  host-local (`127.0.0.1` from a local-lab hosts alias), which inside a VM is the
  guest's own loopback. A rejected credential is `mount error(13)` instead, and an
  unresolvable name fails in `mount.cifs` before the kernel is involved. Check
  from inside the guest with `getent hosts <server>` and `grep cifs /etc/fstab` --
  the `ip=` option should name an address the guest can route to. The host-side
  preflight passes in this case, because on the host the alias is correct.

<a id="428405a0-0013"></a>

## Security notes

The SMB password lives only in the per-host, gitignored vault
(`vault/current/vault.yml`), never in `test.config.yml`. It
is passed in-process (Windows) or through a transient `0600` credentials file
(Linux); on macOS it is briefly on the `mount_smbfs` argv (the one residual
exposure, documented above). The vault pre-check is purely read-only: the
replication process neither writes the vault nor alters the password alphabet, length,
or storage.

The stash service mounts stash storage, the pool control service mounts pool
storage, and the download agent mounts pool and image storage. Each VM's seed carries a
client certificate minted by the building host's configuration service CA. At first boot,
`/usr/local/bin/yuruna-nas-credential.sh` fetches the password from the host
configuration service over mutual TLS and writes the mount's `0600` credentials file.
The configuration service is the only source of these SMB passwords for the guests.
The routes are `/v1/nas/stash`, `/v1/nas/pool`, and `/v1/nas/images`.
The images route requires a download agent client certificate.
The service start pipeline ensures the configuration service before building
these VMs. A stash, pool control service, or download agent guest that cannot reach
the configuration service leaves the share unmounted and records that in
`cloud-init-output.log`. An unconfigured share has the same outcome. The
caching proxy fetches its pool share credential through
`yuruna-config-fetch.sh` at boot and hourly. With a share configured, stash,
pool control service, and download agent also start
`yuruna-nas-credential-refresh.timer`, which runs their credential helper
with the mount point every 30 minutes. A credential that changed on the host
replaces the file, and a share that is mounted is
remounted in place (`mount -o remount`) when the credential changed or when the
share stops answering a bounded `stat -f`. The kernel keeps the password a share
was mounted with, so every reconnect after a rotation would otherwise fail; it
takes the current one on a remount while the session needs to reconnect, which
is the state a rotation leaves it in. The share a guest uses is fixed when it is
built, so when the configured share no longer matches its `/etc/fstab` entry
(compared without case and ignoring one trailing `/`), the refresh releases the
old share: it unmounts it, or detaches it with `umount -l` when it is busy, adds
`noauto,x-yuruna-share-moved` to the entry so it no longer mounts at boot, and
fails with a journal line that names both shares and says to rebuild the VM. If
the configuration names the entry's share again, the refresh removes those two
options and mounts the share as before. A lazy detach does not stop a process
that already has files open on the old share; that work finishes there. After a
share change made while the VM was off, the old share mounts at boot and is used
until the first refresh, 15 minutes later. The remedy is a rebuild, which
`Start-Syzygy.ps1` performs when the LabFolder storage binding changes. A share
the bring-up configured in `/etc/fstab` but could not mount at first boot, because
the credential, the NAS address or the NAS itself was not available yet, is
mounted by the refresh once it can be. An fstab entry without an `ip=` option
takes the address the configuration service sends, so a NAS name the guest cannot
resolve still mounts. The guest's bring-up script then runs again, so the service
picks the paths it skipped while the share was absent, and restarts. It runs
under the lock the first-boot bring-up holds, so the two never overlap. A mount
point that already holds files is never mounted over, since the mount would hide
them. A failed remount keeps the old mount and is logged in the unit's journal.

`Start-Syzygy.ps1` verifies the service mounts after startup. It retries the stash
HTTP check and looks up the VM's address again if needed. On macOS, if the stash
mount still cannot be verified over HTTP, UTM's guest agent checks the CIFS mount
in the named VM. When it finds a missing mount, startup ensures the configuration service, runs the existing guest refresh unit, and verifies the mount again.

The download agent VM reads media from `/mnt/yuruna-images` and keeps its
audit and service state under `/mnt/yuruna-pool/download-agent-service`.
Its two mounts refresh their credentials separately. The image account goes
to the download agent VM through the configuration service. Pool workers get
image bytes over HTTP. [Download agent](download-agent.md)

All twelve
service builders, and the nine test-guest builders, also stage every seed in a private
workspace beside the disk (`Yuruna.SeedMedia.psm1`: owner-only directory, owner-only
image, VM-only read on Hyper-V) and remove it on every exit, a failed build included,
because the seed still carries the guest's admin password, password hash or repository
token.

---

<a id="428405a0-0014"></a>

## Pool harness -- membership, configuration, and assigned-project execution

The **pool control service plane** -- creating pools, adding hosts, assigning already-developed
test sequences, and operating the fleet -- is documented step by step in
**[pool-admin.md](pool-admin.md)**; read that to *use* pools. This
page covers only the NAS replication of pool observability data described above.

In brief: the operator authors slow-changing **configuration** (pool membership +
`configuredState` + the pool's framework and project repositories) into a small **git repo
on the caching proxy** (`/mnt/ypool-nas/pool-configuration.git`, served read-only over
HTTP). Each runner pulls it at cycle start, finds its pool by locating its `hostID` in
`members[]`, and -- when the pool carries repositories -- switches to that framework and
project for the cycle and runs the project's own `test.runner.yml` instead of its local
one (decentralized: members do not coordinate, each runs the whole plan, and no
runner reads `guests.compatibility.yml` to narrow it). Everything is best-effort
and default-off: an unreachable store, an unpooled host, or a pool with no
repositories all fall back to single-host behavior. The configuration repository holds only
**non-secret** files; no credential is
ever routed through it.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
