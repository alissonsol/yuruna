<a id="4207d71a-0001"></a>

<a id="yuruna-pool-admin-guide----assign-test-sequences-to-a-host-pool"></a>

# Pool administration guide

> **Who this is for.** A **pool administrator / operator** running several Yuruna test
> hosts who wants them to share work and report together. It is *not* a guide to writing
> test sequences or harness code, and assumes the test **sequences already exist** (the
> ones a single host runs from `test.runner.yml`); your job here is to point a set of
> hosts at the project that runs them.

<a id="4207d71a-0002"></a>

## What a pool is

A **pool** is a named group of test hosts that run the same assigned work and report
under one label (the `poolID`). You manage a pool by editing one small file
of **configuration** -- `pools.yml` -- through a handful of admin commands. You never touch the
hosts directly: each runner **pulls** the configuration every cycle and acts on it.

Configuration has three parts:

- **members** -- which hosts belong to the pool (by their stable host ID).
- **repositories** -- the pool repository URLs for the framework and project repositories the pool runs (its
  **Framework repository URL** and **Project repository URL**); that project's own `test.runner.yml` is
  the work. A pool without them leaves each member on its own configured
  repositories.
- **configuredState** -- configured runner state (running, paused or draining).

```
  you --run--> admin CLI --writes--> pools.yml  (pool configuration repository on the cache VM)
                                          |
  every host --pulls read-only each cycle-+--> runs the pool's project, reports under <poolID>
```

The configuration repository holds **only non-secret** files (`pools.yml`,
`guests.compatibility.yml`). No credential is ever routed through it.

**Planning is decentralized -- there is no central dispatch.** A member of a
pool that carries repositories switches to the pool's framework and project for
the cycle and resolves that project's own `test.runner.yml` plan itself, exactly
as a standalone host resolves its own. Members do not coordinate or split the
work: each one runs the whole plan. `guests.compatibility.yml` does not narrow
it either -- `Test-PoolConfiguration.ps1` validates that file, and no runner reads it.
The switch is strictly additive and best-effort -- a pool without repositories,
or a pool manifest the runner cannot read, leaves the host on its own
configured repositories rather than throwing or halting the loop.

**The pull itself** is a small git spine, optional and default-off: a host
with `pool.enabled: false`, or one whose configuration store is unreachable,
keeps cycling as a single host. Each runner clones/fetches the configuration repository
over the LAN, finds its own pool by locating its stable `hostID` in
`members[]` -- the single source of truth for membership -- and reconciles
the pulled `configuredState` (`run`/`paused`/`drain`) into the outer runner
exactly like the local `control.cycle-restart` flag. Every git call is
wall-clock-bounded and proofed against a credential prompt
(`GIT_TERMINAL_PROMPT=0`, an empty `GIT_ASKPASS`, `GCM_INTERACTIVE=never`,
and stdin closed immediately), so a hung or unreachable remote fails fast
instead of hanging the unattended loop -- or, on the bare-`pwsh` path, an
interactive one.

<a id="4207d71a-0003"></a>

## Before you start

1. **The configuration store exists.** The cache VM seeds a bare git repo at
   `/mnt/ypool-nas/pool-configuration.git` and serves it **read-only over HTTP** at
   `http://<proxy>/pool-configuration.git`. Set up automatically when the caching proxy is
   provisioned.
2. **Each host has opted in.** In each host's `config/current/test.config.yml`, set the `pool` block:
   ```yaml
   pool:
     enabled: true
     configurationRepositoryUrl: http://<proxy>/pool-configuration.git   # the READ-ONLY HTTP url
     localClonePath: ''                              # optional; defaults under runtime/
   ```
   A host with `pool.enabled: false` (the default) runs standalone.
3. **You know each host's id.** Every host has a stable id in `runtime/host.uuid` -- a
   `42`-prefixed 32-hex string, also shown as `hostID` on the host's own status page and
   on the Yuruna hosts dashboard. Anywhere a FULL one is put in front of you it is spelled
   GUID-dashed (`42abcdef-0123-4567-89ab-cdef01234567`); the stores hold the bare hex.
4. **You can write the configuration repository.** The HTTP URL above is read-only. The admin commands
   need a **writable** path/URL, so run them **on the caching proxy** against the local repo
   (`/mnt/ypool-nas/pool-configuration.git`), or against any pre-authenticated writable remote.
   Pass it with `-ConfigurationGitUrl <writable-url>`, or set `pool.configurationRepositoryUrl` to a writable
   value in the `test.config.yml` you run the admin CLI from (then you can omit the flag).
   The admin CLIs reuse `Test.PoolSync`'s same bounded, prompt-proof git wrapper the
   runner's pull path uses, and every change is schema-validated **before** commit,
   so a malformed configuration can never reach the store the whole pool pulls from.

Run the commands below from the repo root. Steps 1, 2 and 4 also name the
pool control service page (`http://<pool-control>/`) that makes the same change
by running the same command; a change made there unlocks with the lab token
([Unlocking the actions](#4207d71a-0012)) instead of taking `-ConfigurationGitUrl`.

The caching proxy mounts pool storage with root write access and `www-data`
group read access (`0640` files, `0750` directories). NAS credentials remain
private. Apache serves static Git files, so runners use full clones and fetches;
this transport does not support shallow operations. Rebuilds preserve an existing
configuration repository and its Git settings. The
`yuruna-pool-configuration.timer` retries setup every minute after a run finishes,
including when the NAS becomes available after boot, and refreshes static Git
metadata for stores whose push hooks cannot execute on CIFS.

To diagnose access, read `http://<proxy>/pool-configuration-status` and
`http://<proxy>/config-fetch-pool-status`. The first reports storage, repository,
Apache read permissions, HTTP status, and a full HTTP clone check; its timestamp
shows when it last ran. Detailed command errors are in
`journalctl -u yuruna-pool-configuration.service` on the VM. The boot readiness
summary includes this result. `Test-CachingProxy.ps1` also checks Git
`HEAD` and `info/refs` from the calling host, so an HTTP 403 or an HTML landing
page cannot be mistaken for working pool access merely because port 80 answers.
The runner retains its cached configuration when a fetch fails; without a cache,
it runs standalone and cannot receive pool changes until access is restored.

The serving regression tests run on a Linux development host with Apache 2,
Git, PowerShell, Python 3, curl, and jq:
`python3 -m unittest discover -s framework/host/vmconfig/tests -p test_pool_configuration.py -v`.

<a id="4207d71a-0004"></a>

## Step 1 -- Create the pool

```powershell
pwsh operate/pool/New-Pool.ps1 -PoolID lab -DisplayName 'Lab pool' -ConfigurationGitUrl <writable-url>
```

- `-PoolID` is a short, lowercase, DNS-safe name (`a-z 0-9 -`). It becomes the **permanent
  label** for this pool's telemetry on the dashboard, so pick it deliberately -- renaming it
  later forks the history.
- The pool starts empty (`configuredState: run`, no members, no repositories).
- On the pool control service: the Pools page (`/pools`) takes the **Pool ID**
  and an optional **Display name**, then **Create pool**.

<a id="4207d71a-0005"></a>

## Step 2 -- Add the hosts

Run once per host:

```powershell
pwsh operate/pool/Add-PoolMembership.ps1 -PoolID lab -HostID 42abcdef0123456789abcdef01234567 -ConfigurationGitUrl <writable-url>
```

- `-HostID` is the host's `runtime/host.uuid` (`42` + 30 hex). The Yuruna hosts dashboard's
  **Host ID** column shows its first 8 characters and reveals the full id GUID-dashed
  from the cell's own menu; every pool-admin command accepts that form, so a value
  copied off the panel works as pasted, and each command echoes it back the same way.
  Membership is the single source of truth; re-adding a host is a no-op.
- On the pool control service: choose the pool in the host's **Pool** picker on
  the Hosts page (`/hosts`).
- To remove a host later, see **Step 6** below (drain it first if it is running).

<a id="4207d71a-0006"></a>

## Step 3 -- Choose the framework and project repositories

A pool runs one pair of repositories: a **Framework repository URL** (the Yuruna framework
repository) and a **Project repository URL** (the project whose own `test.runner.yml` is
the work). When a pool carries both, every member overrides its own
`repositories.frameworkUrl` / `repositories.projectUrl` with them for the cycle
and runs that project's `test.runner.yml` plan. A pool that carries none leaves
each member on its own configured repositories.

`GH_TOKEN` is never stored in pool configuration; it stays host-local, so each member's
own credential must be able to read both repositories (see
[Project access](#4207d71a-000f)). Nothing is registered up front: Step 4
records both URLs directly on the pool.

<a id="4207d71a-0007"></a>

## Step 4 -- Set the repositories on the pool

```powershell
pwsh operate/pool/Set-PoolRepository.ps1 -PoolID lab -FrameworkUrl <framework-url> -ProjectUrl <project-url> -ConfigurationGitUrl <writable-url>
pwsh operate/pool/Set-PoolRepository.ps1 -PoolID lab -Clear -ConfigurationGitUrl <writable-url>   # back to each member's own repositories
```

- A pool holds **exactly one** pair; setting it replaces the previous one, and
  `-Clear` removes it.
- `-FrameworkUrl` and `-ProjectUrl` go together. Each is trimmed, and a value
  that is empty, contains whitespace or a control character, or starts with `-`
  is refused.
- The URLs are recorded inline in `pools.yml`, so the setting is
  self-contained -- no file in the project repo is involved:

  ```yaml
  schemaVersion: 4
  pools:
    - poolID: lab
      # ...poolGuid, displayName, members, configuredState...
      repositories:
        frameworkUrl: <framework-url>
        projectUrl: <project-url>
  ```

  See
  [`framework/runner/schemas/pools.schema.yml`](../framework/runner/schemas/pools.schema.yml)
  for all fields. See
  [`operate/pool/examples/pools.yml`](../operate/pool/examples/pools.yml) for a full
  example.
- The auto-enrollment target pool never carries repositories: setting them
  there is refused, and `-Clear` is allowed ([Auto-enrollment](#4207d71a-0014)).
- Nothing probes the URLs when they are set: a typo first surfaces when a
  member's next cycle tries to clone.
- On the pool control service: the pool's **Framework / Project** cell on the
  Pools page ([Framework / Project](#4207d71a-0024)).

<a id="4207d71a-0008"></a>

## Step 5 -- Verify

```powershell
pwsh operate/pool/Test-PoolConfiguration.ps1             # schema-validates pools.yml (+ guests.compatibility.yml); host-in-one-pool invariant
pwsh operate/pool/Get-PoolStatus.ps1 -PoolID lab  # shows members, configuredState, and repositories
```

There is nothing to "deploy": each runner picks up the new configuration at the start of its
**next cycle**, so no host restart is needed. Once a pooled host completes a cycle,
confirm it took effect on the **Yuruna hosts dashboard** in Grafana (it groups every host under
your `poolID`), or directly: `curl -sk https://<proxy>:9400/api/v1/pool-status`.

`Test-PoolConfiguration.ps1` validates the stored document against schemaVersion 4.
Readers accept versions 2 and 3 in memory and preserve `run`, `paused`, and
`drain` while converting `desiredState` to `configuredState`. Version 2's
`testSet` repository URLs also become `repositories`. Matching duplicate state
fields collapse during migration; conflicting values are rejected before any
change. Version 4 permits only `configuredState`.

Upgrade the framework on every runner, the pool control VM, and all
admin checkouts before updating the shared store. Older binaries do not
understand the new field and must not keep running against a version 4 store.
Then run:

```powershell
pwsh framework/tools/Convert-RunnerConfig.ps1 -ConfigPath <test.config.yml>
pwsh operate/pool/Update-PoolConfigurationSchema.ps1 -ConfigurationGitUrl <writable-url>
```

The first command renames `pool.intentGitUrl` to `pool.configurationRepositoryUrl`
and keeps the URL value. The second validates, commits, and pushes the pool
configuration migration when invoked by the operator; an already-current
store is unchanged. No running pool is migrated just by updating this checkout.

New installations use `pool-configuration.git`. Re-running `New-Lab.ps1` or
the service bootstrap adopts an existing managed `pool-intent.git` store,
preserving its Git history. `New-Lab.ps1` also upgrades lab-vault metadata to
schemaVersion 2 (`configurationGitPath`) while retaining credentials. Update
any explicitly configured file system or `git://` URL to the adopted path;
the proxy retains the old HTTP route as an upgrade alias. Custom repository
URLs are not rewritten automatically.

The public command is `Set-PoolConfiguredState.ps1`; its API route and relay
operation are `/api/pool/configured-state` and `configured-state`. The daemon
uses `--configuration-git-url` and `POOL_CONTROL_CONFIGURATION_GIT_URL`.
The old environment key is read only as an upgrade fallback, with the new
key taking precedence. Upgrade the service unit together with the binary.

<a id="4207d71a-0009"></a>

## Step 6 -- Operate the pool

```powershell
pwsh operate/pool/Set-PoolConfiguredState.ps1 -PoolID lab -State paused -ConfigurationGitUrl <writable-url>   # run | paused | drain
pwsh operate/pool/Remove-PoolMembership.ps1  -PoolID lab -HostID 42<...30 hex...> -ConfigurationGitUrl <writable-url>
```

- **run** -- cycle normally.
- **paused** -- finish the in-flight cycle, then hold (re-checking every ~30 s) until you set
  it back to `run`.
- **drain** -- stop after the current cycle; the runner process exits. Re-add the host and
  restart its runner to rejoin.
- **Removing a running host:** set `drain` first, let it stop, then `Remove-PoolMembership`.

In-flight cycles always finish, so pause/drain never corrupt an accumulating run.

<a id="4207d71a-0023"></a>

## Handing over a re-keyed host

When a machine is reimaged or re-cloned, it can answer with a new host ID while
the aggregator still remembers its previous ID. On the pool control service `/hosts`
page, **Hand over** appears on the old row only when the new ID answers at the
same address. The action moves membership in one configuration-store commit, records
a durable old-to-new identity alias on the aggregator, and removes the old live
row immediately. It reports failure if the aggregator cannot persist the alias;
retry the same pair after fixing the error. Repeating a completed handover is
safe.

The current host's row links its previous IDs to a combined history view.
That view includes cycle, event, and incident lines from both IDs and requires
an unlocked pool control service session. Loki records keep their original host ID,
and archived cycle paths are left in place, so older deep links still work.
Grafana's raw Loki log panels still show each record's original ID. The **Pool
hosts** table groups historical Pass and Fail counts under the current ID for
the selected time range, and `/api/v1/pool-stats` does the same. Use the combined
history link on `/hosts` to inspect individual cycles across both IDs.

The pool aggregator needs `-handover-state-file` on durable storage. The provisioned
systemd unit supplies `/var/lib/pool-aggregator-service/handovers.json` through
`StateDirectory=pool-aggregator-service`. A missing ledger loads as empty; a
corrupt or unsupported ledger prevents the aggregator from starting. A
successful handover is persisted before it is reported as successful, so its
alias survives a restart and the retired ID stays retired.

<a id="4207d71a-000a"></a>

## Purging a stale host

`Remove-PoolMembership` only drops a host from ONE pool's `members[]`. A host that
ran cycles also leaves a `hosts/info.<hostID>.yml` identity record plus replicated
cycle folders on the NAS, and -- separately -- keeps showing on the **Yuruna hosts dashboard**, which is the pool aggregator's own polled, in-memory view (each host
kept for the aggregator's host TTL after last contact -- 24h by default, set with
`-host-ttl`), *not* the NAS records. To fully retire a stale host -- a disposable
`example/nested.host` run, a decommissioned box, an id that will never return -- use:

```powershell
pwsh operate/pool/Remove-PoolHost.ps1 -HostID 42<...30 hex...>          # add -WhatIf to preview
```

It (1) reads `networkStorage.poolStorageMountPoint` from `test.config.yml` and deletes
`<poolStorageMountPoint>/hosts/info.<hostID>.yml` + `<poolStorageMountPoint>/hosts/<hostID>/` + the legacy `<poolStorageMountPoint>/<hostID>/`; (2) strips
the id from EVERY pool's `members[]` (needs `pool.configurationRepositoryUrl`; without it the NAS
records are still removed and membership is skipped with a warning); and (3) asks
the aggregator to **forget** the host (`POST /api/v1/forget-host`) so it leaves the
dashboard NOW instead of after the host TTL. Step 3 is opt-in + best-effort: it
fires only when an internal authentication key and a caching proxy are configured (the same
CA-pinned bearer transport as pool push), and a missing token / unreachable
aggregator is a silent skip -- the panel still self-clears on the TTL. A host that
is still live is re-discovered on the aggregator's next poll, so stop/drain it
before forgetting. It refuses this host's own uuid, or a record last seen < 24 h
ago, unless `-Force`. Run it on a host with the pool share mounted.

<a id="4207d71a-0025"></a>

## A step failure names the caching proxy

A guest-side message that blames the caching proxy -- an image pull that could not
reach the registry cache, a package fetch that timed out on the web cache -- has two
causes that look identical from inside the guest: the proxy is unavailable, or that
guest lost its path to it. Compare these three checks over the failing interval;
successful probes afterward can miss a transient failure.

1. **The Yuruna hosts dashboard, row *Drill-down: caching proxy*.** Set the time
   range around the failing minute; the *Step failures that name the caching proxy*
   panel in that row lists the event with its UTC time. Green liveness and pull-path
   tiles, every other guest's line still present in the per-client panels, and the
   failing guest's line absent, points toward that guest's path; continue with
   check 2. Red tiles, or every client line ending at once, point toward a shared
   service or network failure: continue on the cache health dashboard (the cache
   VM's own board). What each tile and panel means is in
   [pool-dashboard](https://yuruna.link/422226cb).
2. **The failure folder on the host, beside `last_failure.json`.** The host writes two
   files there at failure time: `network-cross-check.json`, whose verdict records what
   the host itself could still reach at that moment, and, on Hyper-V hosts, `vm-network.state.txt`,
   the guest's network adapter and vSwitch state as the host saw it. Read the
   verdict first: a host that reached the proxy while its guest's adapter was
   disconnected, or sat on a switch with no uplink, names a host-side fault, and the
   state file says which; a host that reached nothing names its own uplink.
   For web downloads, also read `cacheHttpTcp` and `cacheHttpsTcp`: the registry
   and health page can answer while port 3128 or 3129 does not. These are
   host-side observations at capture time; a recovered connection or a failure
   confined to the guest's NAT path can leave every probe successful.
3. **The proxy's logs for the guest's own address, in the failing minute.** In
   Grafana Explore against the Loki data source, with the time range set to that minute
   and the guest's lab address in place of the example:

   ```
   {job="squid"} |= "192.0.2.57"
   {job="zot"} | json | clientIP=~"192.0.2.57:.*"
   ```

   Lines from other clients and none from this guest support a failure before the
   proxy logged a request; they do not identify where a TCP connection stalled.
   Lines from this guest with a slow or failed status show that its request reached
   the proxy and provide the next evidence to inspect.

<a id="4207d71a-000b"></a>

## Command summary

Every command below lives in `operate/pool/`.

| Command | Does | Key parameters |
|---|---|---|
| `New-Pool.ps1` | create a pool | `-PoolID` (req), `-DisplayName`, `-ConfiguredState` |
| `Remove-Pool.ps1` | delete a pool (refuses one that still has members unless `-Force`) | `-PoolID` (req), `-Force` |
| `Add-PoolMembership.ps1` | add a host | `-PoolID` (req), `-HostID` (req) |
| `Remove-PoolMembership.ps1` | remove a host from ONE pool's members | `-PoolID` (req), `-HostID` (req) |
| `Move-PoolMembership.ps1` | replace a re-keyed host ID in one configuration-store commit | `-OldHostID` (req), `-NewHostID` (req) |
| `Remove-PoolHost.ps1` | **purge** a stale host: delete its NAS records + strip ALL memberships | `-HostID` (req), `-Force`, `-ConfigPath` |
| `Set-PoolRepository.ps1` | set the pool's framework and project URLs (replaces), or clear them | `-PoolID` (req), then `-FrameworkUrl` + `-ProjectUrl` (req together) or `-Clear` |
| `Set-PoolConfiguredState.ps1` | run / pause / drain | `-PoolID` (req), `-State` (req) |
| `Get-PoolStatus.ps1` | read members + the pool's repositories (configuration) | `-PoolID` |
| `Get-PoolConfiguration.ps1` | dump the whole configuration store as JSON (what the dashboard reads) | -- |
| `Test-PoolConfiguration.ps1` | validate the configuration files | -- |
| `Update-PoolConfigurationSchema.ps1` | migrate `pools.yml` to `schemaVersion: 4` once (a re-run changes nothing) | -- |
| `ConvertTo-PoolWorker.ps1` | turn a standalone machine into a worker of an existing lab | `-ReferenceHost` (req), `-InternalAuthenticationKey`, `-KeepCachingProxy` |

All mutating commands support `-WhatIf` (preview) and `-Confirm`, validate against the
schemas **before** writing, and `git commit` + `push` for you. `-ConfigurationGitUrl` defaults to
`pool.configurationRepositoryUrl` from `test.config.yml` when omitted.
For command help, use `Get-Help`, for example, `Get-Help operate/pool/Set-PoolRepository.ps1 -Full`.

If Git cannot push a commit, the command gives an exit code other than `0`.
The local commit stays in the admin clone.
If the histories have a common ancestor but the store does not contain the local commit, the next command stops.

> **CAUTION**
>
> Do not delete the admin clone or its backups.
> You can erase the only copy of a local change.

If you make a new store at the same local path, the Git history can change.
This also applies to a NAS share.
The command replaces the default admin clone only if the Git histories have no common ancestor.
It keeps the previous clone as `pool-configuration-admin.previous-<guid>` in the same parent directory.
If you use `-ConfigurationDir`, the command does not replace the clone.
An active rebase or a different origin also prevents replacement.

If the new store is empty, you can run `pwsh operate/lab/Start-Syzygy.ps1` on the Syzygy host.
If the Syzygy pool is missing, the script creates it. It does not restore previous memberships.

<a id="4207d71a-000c"></a>

## Pool control service

The pool control service is the operator UI + API for the LAN pool configuration. It
manages the pool configuration repository. Runners have read-only access. Every button routes through the admin CLIs above,
so the UI and the command line cannot diverge.

<a id="4207d71a-000d"></a>

### What it does

- **Board** (`/`) &mdash; one card per pool for the chosen period (1h, 24h, 7d
  or 30d): how many of its hosts report, its success rate, its cycle and
  failure counts, and the project it runs &mdash; its Project URL, or *the
  hosts' own projects* when its members run their own. A card also flags hosts
  that cannot read the pool's project (below). The board changes nothing.
- **Pools** (`/pools`) &mdash; create a pool (mints its stable `poolGuid`), drive
  every member's **Pool status** (below), set the pool's **Framework / Project**
  repositories (below), add/remove hosts (a host
  belongs to at most one pool), delete an empty pool.
- **Hosts** (`/hosts`) &mdash; every host the aggregator knows *and* every host
  the network scan found, not just pool members, so a host that was never
  auto-enrolled &mdash; or never registered at all &mdash; is visible along with
  the reason. Columns: **Host ID** (links to that host's status page),
  **Hostname**, **Type** (the host platform without its `host.` prefix, e.g.
  `ubuntu.kvm`), **Memory**, **Cores**, **Total storage** and **Free storage**
  (each host's own report of its hardware, read from its host service),
  **Control** (the wire value: `ready` / `none` / `mismatch` /
  `skew`), **Framework** and **Project** (below), **Runner** (the commit the
  host's outer runner loaded and since when, which only a runner restart
  changes; `--` until a runner started with that report), and the
  **Pool** picker, which *moves* the host.
  Storage is what the machine keeps: each space pool counts once &mdash; the
  volumes of one APFS container are a single 2 TB pool, not five &mdash; and
  attached storage (a USB or Thunderbolt drive, a card, a mounted image, a
  network share) is left out, since it cannot be planned against and a share
  would otherwise be counted once per host that mounts it.
  **Hostname** is the one column withheld from an uncredentialed read &mdash;
  the pool's own view of a host is deliberately hostname-free and this page
  renders unattended too, so the name arrives only once the browser is
  unlocked (below). **Show hostnames** prompts for the lab token; arriving from
  the dashboard link unlocks the page on its own.
- **Scan** (`/scan`) &mdash; sweep a network for Yuruna hosts and add the ones
  that answer to the monitored list, pool member or not (below).
- **Diagnostics** (`/diagnostics`) &mdash; every dependency a UI request
  touches, probed in the order a request touches it; a failing check names what
  to fix in the guest. The page is open, so a credential in the configuration
  URL (`https://user:token@...`) shows as `https://***@...` in the URL, the
  command line and the CLI's error text, and in the audit log.

Hosts and Pools sort on any column header &mdash; clicking the sorted one
reverses it, and the columns that hold a control sort on the value that
control stands for (**Framework / Project** on the saved URLs, not on text typed
but not yet saved; **Members** on how many there are). The order survives the
page's own minute-by-minute re-read, so a table left sorted stays that way. Each
of those tables opens with a counter column that numbers the rows *as shown*: it
reads 1&hellip;n down the page whatever the sort, which is how many pools or
hosts there are.

Saving a pool's **Framework / Project** runs the same `Set-PoolRepository.ps1`
as Step 4, so members behave exactly as on the CLI path in Steps 3-4 above.

<a id="4207d71a-000e"></a>

### Framework and Project -- which repositories is each host on?

The two repository columns on `/hosts` are each host's own account of what it
runs on: the **framework** checkout its host service runs from, and the
**project** clone beside it. Each cell names the repository -- the last segment
of that clone's `remote.origin.url`, so `https://github.com/alius-git/amisad.dev`
reads `amisad.dev` -- which makes the table a lab-wide inventory: one glance says
which machines are on `yuruna` and which on a fork of it, and which project each
is testing.

Each cell also **links** to that repository, so a name that is not the one you
expected is one click from the repository itself rather than a URL to retype.
The link is the host's own `remote.origin.url`, wherever it points: an SSH
remote (`git@github.com:owner/repo.git`) opens as its `https://` equivalent, and
a host running from a **local copy** links to that path as a `file:` URL -- most
browsers will not follow one from a served page, but it still names the location
and copies. A credential written into a remote is stripped at the host, before
the URL is served. A cell whose host reported no URL at all stays plain text.

| Value | What it means | What to do |
| --- | --- | --- |
| a repository name | the clone this host holds, named by its own `remote.origin.url`, and linked to it | nothing |
| **`No access`** | the host was configured with a repository it cannot read -- a credential without access, or a URL that did not answer. It links to the URL that failed | grant that host's `GH_TOKEN` access to the repo, or fix the URL in its `test.config.yml` |
| `--` | the host has no such clone *and* none configured (the in-tree project layout), or it has not answered yet | nothing |

The clone answers before the network does: it is what the machine actually
tracks -- which is not always the configured URL, since a pool's repositories
override it for a cycle -- and it costs no round trip. Only a host with no
readable clone probes the URL it was configured with, which is what separates
"cannot read it" from "has not cloned it yet"; that probe runs *after* the
answer is sent, so it can never make a host's other columns time out with it,
and such a host reads `--` for one refresh before its answer arrives. Like the
hardware columns, these are read on page load and on **Refresh**, not on the
footer countdown.

<a id="4207d71a-000f"></a>

### Project access -- can each host read what its pool assigned?

A pool can hand a host a `projectUrl` that host's git credential cannot read:
the assignment is made centrally, the credential is host-local, and `GH_TOKEN`
deliberately never travels in pool configuration. So each host also runs a
`git ls-remote` against a **pool-assigned** URL at the top of a cycle *before*
the clone -- the problem is named at the host that has it, rather than surfacing
minutes later as a generic bootstrap error. Only a pool-assigned URL is probed
this way; a host's own `projectUrl` is already preflighted by the clone, and
probing it twice would cost every unpooled host a round trip for nothing.

That answer rides in the host's registration record, and it is a different
question from the columns above -- *what the pool told this host to read*, not
*what the host holds*. It surfaces as the board's pool-level attention flag,
and as a tooltip on the host's **Project** cell.

| Value | What it means | What to do |
| --- | --- | --- |
| `ok` | the probe read the assigned project | nothing |
| `denied` | this host's git credential cannot read the assigned project -- a private repo, or a token without access to it | grant that host's `GH_TOKEN` access to the repo, **or** set the pool's Project URL to a project every member can read |
| `unreachable` | the repo did not answer -- network or DNS, not permission | nothing; it is transient, and the cycle's clone retries through the normal backoff |
| absent | no probe ran: the host is in no pool, its pool carries no repositories, the host did not answer, or the aggregator is unavailable | nothing |

`denied` **fails that host's cycle**, and the host does *not* fall back to its
own project: a green cycle running something the pool never assigned would
misreport the pool's coverage. It is classed `project_access_denied`, which
routes to operator intervention instead of consuming automatic repair attempts
on a problem no retry can fix -- so every member of a pool with a bad assignment
goes red until someone acts, which is the intended loudness. The board names the
same hosts as a pool-level attention flag, which is advisory and changes no
state.

One timing caveat: a host publishes `host.registration.json` before the pool's
repositories override it, so this answer describes the *previous* cycle's view.
Immediately after a pool's repositories change, expect one cycle in which it
has not caught up yet.

<a id="4207d71a-0010"></a>

### Pool status — pausing and continuing every member at once

The **Pool status** column on `/pools` is the Pause/Continue buttons of every
member's own status page, driven from one place. It offers exactly what a single
host offers:

| Choice | What each member does |
| --- | --- |
| **Continue** | release a stored pool pause and clear both host pause switches |
| **Pause after cycle** | finish the cycle in flight, then hold |
| **Pause after step** | finish the step in flight, then hold |

A host has two independent pause switches, and choosing one of the three here
leaves **at most one** of them armed on every member. The cell combines their
reports with any stored pool pause: **Paused after cycle and step** means both
holds apply. It shows **Mixed** when members differ or a
member did not answer (the disagreeing hosts are then listed under the
selector), `--` when none answered. Hosts stay individually controllable from
their own status pages; this changes them all and then reads them back.

The selector also reflects a stored `configuredState: paused` hold. Hosts can
report both live pause switches cleared while the outer runner is holding on
that configuration, so those switches alone do not prove the pool can continue.
**Continue** first publishes `paused -> run` through the pool configuration CLI,
then clears the members' live switches. A failed publication fails the action;
the page never reports a successful resume over a stored pause. The CLI reports
the previous and new values. The pool configuration repository retains the
previous value in its Git history.
The pause choices preserve an existing stored hold. `drain` remains a separate
configured operation that ends the runner process; change it with
`Set-PoolConfiguredState.ps1` and restart the runner when rejoining the pool.

Driving another host's control routes needs a **control proof** (see
[control-routes.md](control-routes.md)), which the service obtains one of two
ways, in order:

1. the internal authentication key from `--auth-token-file`
   (default `/etc/yuruna/internal-auth.key`), if present &mdash; no round trip; or
2. the pool aggregator's `/go/host` redirect, the identical proof a browser
   receives from a dashboard host link.

Nothing bakes that token file into a service VM, so path 2 is what normally
carries this. When neither is available the change is refused **once**, naming
the file, rather than collecting one `403` per host.

The control proof itself is an HMAC over the shared internal authentication
key, carried as the `X-Yuruna-Control` header -- see
[control-routes.md](control-routes.md#where-the-proof-comes-from) for the full
mechanism. Three independent implementations (the pool aggregator, a target
host's own PowerShell verifier, and this service's Go client) must derive that
HMAC byte for byte identically, which is what a shared golden test vector
pins.

Members are driven individually and reported individually: `2 applied, 1 failed
-- 42ab12cd (the host holds no internal authentication key ...)`. A host that was never
enrolled, is powered off, or holds a different internal authentication key fails on
its own without costing the others their change. Every fan-out is written to the
audit log with how much of it landed.

<a id="4207d71a-0024"></a>

### Framework / Project -- which repositories each pool runs

The **Framework / Project** column on `/pools`, right after **Pool status**, is
where a pool's framework and project repositories are set. Saving it runs the
same `Set-PoolRepository.ps1` as [Step 4](#4207d71a-0007), so each member picks
the change up at the start of its next cycle, with no restart. A new pool
starts with both boxes empty: create it first, then fill in its row.

Each cell holds two stacked text boxes with no visible labels, each as wide as
the column: the **Framework repository URL** on top and the **Project repository URL** below. An
empty box shows its name as placeholder text, and a screen reader announces
which pool each box belongs to. A URL longer than its box scrolls sideways as
the caret moves (arrow keys, Home and End, or a selection); the box never shows
a scrollbar.

- **Saving.** The row's **Save** button, in the Actions column, is enabled
  while either box differs from what the pool carries. **Save**, or Enter in
  either box, writes the change; the first change of a session prompts for the
  Lab token ([Unlocking the actions](#4207d71a-0012)).
- **Both or neither.** Fill both boxes to set the pool's repositories; empty
  both to clear them, so each member goes back to its own configured
  repositories. With only one box filled, the page says so and sends nothing.
- **Confirmation.** When the pool has members, the page asks first, naming how
  many hosts will switch to the new project -- or, for a clear, go back to
  their own projects.
- **Unsaved text.** What you type survives the page's minute-by-minute re-read
  until you save it, and sorting the column uses the saved URLs, not the text
  in the boxes.
- **The auto-enrollment target pool.** Its boxes are disabled, with the note
  that hosts land there automatically and keep running their own project
  ([Auto-enrollment](#4207d71a-0014)). If the store nevertheless carries
  repositories for it, the boxes show them, still disabled, and **Clear**
  replaces **Save**.
- **Checks.** Both URLs are trimmed, and one that contains whitespace or a
  control character, or starts with `-`, is refused. Nothing probes the URLs
  when they are saved: a wrong one first surfaces when a member's next cycle
  tries to clone, or on the board when a member's credential cannot read the
  project ([Project access](#4207d71a-000f)).

This column is what the pool tells its members to run. The **Framework** and
**Project** columns on `/hosts` ([Framework and Project](#4207d71a-000e)) are
what each host holds.

Automation makes the same change with `POST /api/pool/repositories` and the
body `{"poolID": "...", "frameworkUrl": "...", "projectUrl": "..."}` -- both
URLs empty clears them -- or with the MCP tool
`pool_control_set_pool_repositories`, which also clears when both URLs are
omitted. Both take the write credential described in
[Unlocking the actions](#4207d71a-0012).

<a id="4207d71a-0011"></a>

### Architecture

A small Go daemon (`framework/runner/extension/pool-control-service/server`, module `pool-control-service`) that:

- Serves the embedded static pages + a JSON API. Strict page CSP; XSS-safe DOM.
  The full surface, split by the gate each route sits behind:

  | Auth | Routes |
  |---|---|
  | open (GET) | `/healthz`, `/api/hostinfo`, `/api/session`, `/api/board`, `/api/hosts`, `/api/hosts/facts`, `/api/state`, `/api/scan`, `/api/diagnostics`, `/api/pool/host-control`, `/api/host/update` (the confirmation page's read: it signs and sends nothing) |
  | open (POST) | `/api/login`, `/api/unlock-proof` -- the two ways INTO the gate |
  | lab-token | `/api/pool` (POST, DELETE), `/api/pool/configured-state`, `/api/pool/host`  (POST, DELETE), `/api/pool/move-host`, `/api/pool/adopt-rekey`, `/api/pool/repositories`, `/api/pool/host-control`, `/api/scan`, `/api/scan/forget`, `/api/hosts/history` (GET) |
  | lab-token **and** operator credential | `/api/host/repair` (POST) -- see [Remote host repair](#remote-host-repair); `/api/host/update` (POST) -- see [Remote host update](#remote-host-update) |

  Reads are open on the trusted LAN so a wall display needs no credential;
  everything that rewrites pool configuration goes through `gate.Require`.
- **Reads the aggregator's `GET /api/v1/pool-stats`** for the numbers on the
  board's cards: per-**host** terminal-cycle counts over a preset window.
  A partial pass counts toward the success percentage. The card also shows
  how many passes skipped quarantined guests and how many guest runs were
  skipped across all passes and failures. A guest skipped in three cycles
  counts three times.
  Per-host rather than per-pool because that route returns only what Loki can
  answer, and pool membership lives in the configuration store the aggregator has never
  read -- its sole notion of a pool is the `poolID` a host self-advertises. The
  control service owns the join, because it already reads `members[]`. That
  split is what lets the board render a card for a pool whose hosts are all
  silent (`0` reporting) instead of that pool vanishing because no Loki stream
  happened to mention it. Read-only and open, like `pool-status`.
- **Pool administration.** The Go service uses the PowerShell commands in `operate/pool/`
  for Git, YAML, schema validation, commits and pushes. These commands are
  `Get-PoolConfiguration.ps1`, `New-Pool.ps1`, `Remove-Pool.ps1`,
  `Set-PoolConfiguredState.ps1`, `Add-PoolMembership.ps1`, `Remove-PoolMembership.ps1`,
  `Move-PoolMembership.ps1` and `Set-PoolRepository.ps1`. If a push fails, the interface
  shows an error.

  A read starts pwsh and locks the administration clone for exclusive access. Concurrent
  requests share the same read. A successful read supplies the open read routes for 15
  seconds. Each other command clears the saved result. A maximum of four commands can run
  at the same time.
- **Drives the members' own control routes** for Pool status
  (`/api/pool/host-control`): the one thing here that acts on other machines
  rather than on the configuration store. Membership comes from configuration and addresses
  from the aggregator, because the aggregator's notion of a pool is a label a
  host self-advertises &mdash; it cannot say who belongs.
- **Self-announces** to the pool aggregator (beacon, area `pool-control-service`) and, via
  the `runtime/pool-control-service.json` marker + `host.registration.json`, appears in the
  Extension hosts table (shown as "Pool control service"). Either path alone paints the row.
- Persists an **audit log** (`audit.jsonl`) + **status.json** (last write,
  last-publish outcome, heartbeat, configuration-readable, health) under
  `poolStorageNetworkPath/pool-control-service/` (the pool NAS), surviving restarts. `/healthz`
  serves that status. A monitor loop probes the configuration every `--monitor-interval`.

The area's own `default.psm1` is its host-side presence: it makes the area
visible to `Get-ExtensionAreaName`, gives it a capability-matrix entry, and
supplies the reachability preflight a caller needs before it commits to a
resolved board address. `Get-PoolControlServiceInfo` returns the same uniform
status hashtable every extension area's host-side cmdlet vocabulary uses,
currently a stub whose flags stay `$false` until host-side status probing
against a running board VM is wired up. `Test-PoolControlServiceHost` is the
reachability preflight, the same contract `Test-DownloadAgentHost` and
the stash preflight carry.

The **pool aggregator** it reads `/api/v1/pool-stats` from and
self-announces to is a separate, read-only daemon on the caching proxy
machine. It needs no configured host list: it auto-discovers pool members from
the Squid access log, identifies each one on its stable `hostID`
(`runtime/host.uuid`, DHCP- and DNS-independent) rather than its address, and
ships cycle transitions and per-step events to Loki and Prometheus for the
Grafana Yuruna hosts dashboard. Being read-only and killable without affecting any
runner is deliberate -- nothing about scheduling or executing a cycle
depends on it being up. Full design:
[the aggregator's own README](../framework/runner/extension/pool-aggregator-service/README.md).

**Why every extension service self-announces (beacons) independently of the
host.** A host's own host service also reports that service in its
registration record, but the dashboard reads that record *through* the host's
host service -- so the moment that process is down, which a host reboot
routinely leaves behind, the Extension hosts row vanishes even though the
service itself is still up and serving. The beacon (`POST /announce`, a hello
retried at boot, a re-announce every interval, and a best-effort goodbye at
shutdown) is what covers that window, which is why it has to keep working
when nothing else on the host does.

<a id="4207d71a-0012"></a>

### Unlocking the actions

Everything this service changes **is** pool configuration &mdash; which pools
exist, which hosts belong to them, which framework and project repositories
each one runs &mdash; so every
mutating route takes the write gate that
[docs/extensions-api.md](extensions-api.md#the-lab-token-rule) applies to every
extension service:

- **From a browser**, the first change you attempt prompts for the rotating
  6-character **Lab token** the Yuruna hosts dashboard shows on its own tile.
  Entering it exchanges the code for a session cookie (7 days, HttpOnly,
  SameSite=Lax so the dashboard deep-link keeps it) and re-sends the change you
  were making. There is nothing to set up: the daemon already knows the
  aggregator, and the aggregator owns the codes.
- **From automation**, send the internal authentication key as
  `Authorization: Bearer ...`. The daemon reads it from `--auth-token-file`
  (default `/etc/yuruna/internal-auth.key`, absent by default). Nothing bakes that
  file into the VM seed, so the bearer is opt-in: drop the token there yourself
  on a service VM that automation drives.

**Reads are open**, matching the aggregator's own `pool-status` and every other
extension service: the board renders on a wall display with no credential, and
nothing it shows is a secret the LAN cannot already read from the pool.

This gate is deliberately **not per-user auth.** It stops a stranger on the LAN
and an accidental visitor; it does not tell you *who* assigned something, which
is why every mutation is still recorded in the audit log with the address that
made it -- the same reasoning as the [Lab token
rule](extensions-api.md#the-lab-token-rule) elsewhere. If per-operator
traceability ever matters, this is the piece to replace.

An aggregator that is down means the board cannot be unlocked &mdash; a
deliberate fail-closed, reported as `503` with reason `lab-token-unavailable`
rather than as a wrong code, so an operator does not retype a correct one until
they give up.

<a id="4207d71a-001f"></a>

### Remote host repair

If a hypervisor or test runner stops responding, request repair for one host at a time.
The **restart** tier can reclaim a stalled runner, start a stopped hypervisor service or
restart an unresponsive service where supported. It changes no packages or settings. The
service only authorizes and sends the request. The host uses the same repair as
`operate/lab/Invoke-HostRepair.ps1`. Pool control (`/api/pool/host-control` and its MCP
tool) refuses repair requests before it sends a call.

Remote repair is **off until provisioned**, and stays off for a host unless
all of these hold:

- this service holds both of its remote-repair secrets (below);
- the host has installed its own repair verification key;
- the host runs on a platform that qualifies for remote repair -- today
  Ubuntu KVM only; macOS and Windows hosts report `unqualified`;
- the host's host service advertises repair as available, and the pool
  aggregator read that advertisement recently (the host's `repair` object on
  the Hosts page and in `/api/hosts`).

<a id="4207d71a-0020"></a>

#### The three secrets

Remote repair uses secrets of its own. The Lab token, a lab session cookie and
the internal authentication key never authorize it: the internal authentication key is reachable
from the lab token, and a lab session from a public control
proof.

| Secret | Form | Where it lives |
|---|---|---|
| Signing authority | one line `yrpa1.<key>` | the operator's machine, and this service's `/etc/yuruna/host-repair/authority.key` (`-repair-authority-file`) |
| Operator credential | one line `yoc1.<key>` | the operator or automation, and this service's `/etc/yuruna/host-repair/operator.credential` (`-operator-credential-file`) |
| Repair verification key | one line `yrpk1.<hostID>.<key>` | each host's `$HOME/.yuruna/host-repair/remote-verifier.key` |

Every file must be readable by its owner only (`chmod 600`); a file that is
missing, malformed or readable by others disables remote repair with one log
line that names the file and never its content. The service also refuses an
authority or credential equal to the internal authentication key, and a
credential equal to the authority. Each host key is derived from the authority
for that host alone, so a compromised host can verify requests for itself but
can sign nothing for another host.

<a id="4207d71a-0021"></a>

#### Provisioning

`operate/lab/Set-HostRepairCredential.ps1` creates and moves the secrets and
prompts for nothing. Tags in its output are non-secret names you can compare;
the secrets themselves never reach the output.

```powershell
# 1. On the operator's machine: create the authority and the credential.
pwsh operate/lab/Set-HostRepairCredential.ps1 -NewAuthority
# Copy authority.key and operator.credential from the printed directory to the
# pool-control VM's /etc/yuruna/host-repair/, owner-only, then restart the service.

# 2. Still on the operator's machine: write one host's key.
pwsh operate/lab/Set-HostRepairCredential.ps1 -ExportHostKey -HostID <hostID> -OutputPath ./<hostID>.key

# 3. On that host, after moving the file there privately: install it, then delete the file.
pwsh operate/lab/Set-HostRepairCredential.ps1 -InstallHostKey -KeyPath ./<hostID>.key

# Status of this host's key and of the local authority; withdraw a host.
pwsh operate/lab/Set-HostRepairCredential.ps1
pwsh operate/lab/Set-HostRepairCredential.ps1 -RemoveHostKey
```

A host that is also the authority machine can skip the transport:
`-InstallHostKey -AuthorityDirectory <dir>`. `-NewAuthority -Rotate` replaces
the authority and credential; every host key derived from the old authority
stops verifying, so export and install each host's key again. If a rotation
reports that it wrote `authority.key` but not `operator.credential`, run
`-NewAuthority -Rotate` again. Every action accepts `-WhatIf`, which previews
it without creating anything, even on a host that has no private state
directory yet.

**Secrets provisioned before 2026.11.23.**

Before release 2026.11.23, the **Config** page had the label **Refresh host**
for host repair. On the **Diagnostics** page, **Repair host** sends a
request to repair the runner or the hypervisor.
**Update host** sends a request to update the code and start the runner again.
An automatic page refresh only shows the data from the host.

Yuruna does not accept the previous flags, headers, or key prefixes.
Before this release is on the branch that the hosts use, stop all runners or
run them with `-NoGitPull`. At the start of each cycle, the runner gets the
framework from Git. The new code can move the private root while the previous
listener and controller run.

If these processes make a new `host-refresh` directory after the root moves,
the runner shows `migration-conflict`. Stop these processes.
Keep the `host-repair/` directory. Move the new `host-refresh/` directory
to a different location. See the [procedure for host repair](runner-outer-loop.md#42f909ad-0022).

The previous authority is in the private root or in its `-AuthorityDirectory`.
Yuruna cannot read it. To make a new authority and credential, run
`Set-HostRepairCredential.ps1 -NewAuthority -Rotate`. Use `-ExportHostKey`
to export a new key for each host. On each host, install its key with
`-InstallHostKey`.

On the pool control VM, put the new `authority.key` and
`operator.credential` files in `/etc/yuruna/host-repair/`.
Then remove `/etc/yuruna/host-refresh/`.
If you added `-refresh-authority-file` or `-refresh-credential-file`,
remove these flags. If the service does not accept a flag, it cannot start.
Build or start the VM again with the new code.

If the pool configuration contains `config.cycle.autoRefreshAfterStalls`,
change the name to `automaticHostRepairStallThreshold`.
Until you make this change, each runner shows a warning with the 2 keys.
The runner keeps the value from the host.

<a id="4207d71a-0022"></a>

#### Asking a host to repair itself

```bash
curl -s -X POST http://<pool-control>/api/host/repair \
  -H 'Content-Type: application/json' \
  -H "Authorization: Bearer $(cat internal-auth.key)" \
  -H "X-Yuruna-Operator-Credential: $(cat operator.credential)" \
  -d '{"hostID":"<hostID>","requestId":"<uuid>","tier":"restart","maxRung":"start-if-stopped"}'
```

The request needs the ordinary write credential **and** the operator credential
in its own header. The body is exactly `hostID`, `requestId` (a lowercase UUID
the caller generates once and reuses on every retry), `tier` (`restart`) and
optionally `maxRung` (`probe`, `reclaim`, `start-if-stopped`,
`restart-if-hung` or `restart-broker`, default `restart-broker`; the host
lowers it to what it can execute). Any other key -- every spelling of force or
hard-stop included -- is refused.

This service checks the host's advertised capability, obtains the host's
ordinary control proof, signs a repair proof bound to that host, request id,
tier and ceiling that expires in two minutes, and sends both to the host's
`/control/host-repair`. A transport failure is resent once with the identical
request. Replies:

| Status | Meaning |
|---|---|
| 202 | accepted: `action` is `spawned` or `already_claimed`; poll `stateUrl` |
| 200 | this request id already completed: `replay`, `verdict`, `state` |
| 400 / 413 | the body was refused (`code` names why) |
| 401 / 429 / 503 | a credential is missing or wrong, the source is throttled, or remote repair is not provisioned (`reason` is `operator_credential_required`, `operator_auth_throttled` or `operator_auth_unconfigured`; a missing authority is `pool.host_repair_signing_unconfigured`) |
| 404 / 409 | the host is unknown, has no address, does not advertise remote repair (`hostReason`), is busy with `activeRequestId`, or already used this request id differently or to completion |
| 502 | the host refused (`hostStatus`, `hostReason`, e.g. `repair_proof_expired` when the clocks differ by more than a minute) or answered unusably |
| 503 / 504 | the host could not start or did not answer; `retryable` is true -- retry with the same request id |

The MCP tool `pool_control_repair_host` takes the same four arguments and is
listed only while both secrets are provisioned. It is gated exactly like the
route: the MCP request needs the ordinary write credential and the
`X-Yuruna-Operator-Credential` header, so a client that can send only
`Authorization` cannot use it.

Every request is written to the audit log as action `host-repair` with the
host, request id, tier, ceiling, outcome and the host's status and reason --
never a credential, key or proof -- and every refused credential as
`operator-credential` with its source address.

Pool control service serves plain HTTP, so the credential and the proofs cross the LAN
in the clear, as the lab's other credentials do. A proof is bound to one host
and one request and expires in two minutes, and resending it only repeats the
same request; the credential lives until you rotate it.

<a id="4207d71a-0027"></a>

### Remote host update

A **host update** stops a host's runner after its running cycle, brings its checkout
current and starts the runner again (scope `restart`), or also re-runs the installer and
`Enable-TestAutomation` first (scope `full`). The host's own controller does the work (see
[POST /control/host-update](control-routes.md#post-controlhost-update)); this service
only signs the request and carries it there, so an operator on any machine can ask.

It needs, besides the operator credential of [Remote host repair](#remote-host-repair):

| What | Form | Where it lives |
|---|---|---|
| Update signing key | one PKCS#8 RSA PEM block of 3072 bits | the operator's machine, and this service's `/etc/yuruna/host-repair/update-signing.key` (`-update-signing-key-file`) |
| Pool control service record | pool control service's base URL and the signing key's public half | each host's `$HOME/.yuruna/host-repair/pool-control.record` |

The host keeps no secret for this: it verifies the signature with a public key, so no host
platform is barred by where a secret could be kept. What it relies on is that only its own
account can replace the record. The key file must be readable by its owner only; a key
that is missing, malformed, smaller than 3072 bits or readable by others disables remote
host update with one log line that names the file.

```powershell
# 1. On the operator's machine: create the key. The output ends with the
#    command each host runs, carrying the public key line.
pwsh operate/lab/Set-HostRepairCredential.ps1 -NewUpdateSigningKey
# Copy update-signing.key to the pool-control VM's /etc/yuruna/host-repair/,
# owner-only, then restart the service.

# 2. On each host: install the record. The URL is where its Diagnostics page sends
#    a press made from another machine.
pwsh operate/lab/Set-HostRepairCredential.ps1 -InstallPoolControlRecord -PoolControlUrl http://<pool-control> -PublicKey yupk1.<...>

# Status; withdraw a host.
pwsh operate/lab/Set-HostRepairCredential.ps1
pwsh operate/lab/Set-HostRepairCredential.ps1 -RemovePoolControlRecord
```

A host that is also the operator's machine can use `-AuthorityDirectory <dir>` in place of
`-PublicKey`. Installing over an existing record prints each value it replaces as
`previous -> new` before it writes. `-NewUpdateSigningKey -Rotate` replaces the key; every
record must then be installed again with the new public key.

**From a host's Diagnostics page.** On another machine, **Update host** opens this service's
confirmation page, `GET /host/update?host=<hostID>&scope=<scope>`, at the address the
host's record names. The page shows the host by id, address and type and every field it
will sign, mints the request id, and asks for the operator credential; nothing is signed
or sent before that. After the host queues the update, the page returns to the host's
Diagnostics page with the request id in `#yhu=`, where the page follows it. The Hosts page
offers the same page from each host's row while this service can sign. The confirmation
page refuses to be framed.

**From the API.** `POST /api/host/update` takes the same two gates as the repair route:

```bash
curl -s -X POST http://<pool-control>/api/host/update \
  -H 'Content-Type: application/json' \
  -H "Authorization: Bearer $(cat internal-auth.key)" \
  -H "X-Yuruna-Operator-Credential: $(cat operator.credential)" \
  -d '{"hostID":"<hostID>","requestId":"<uuid>","scope":"restart"}'
```

The body is exactly `hostID`, `requestId` (a lowercase UUID the caller generates once and
reuses on every retry), and optionally `scope` (`restart`, the default, or `full`),
`drainSeconds` (a JSON integer from 60 to 21600, default 7200: how long the update waits for
the running cycle before it gives up with nothing changed) and `expectCommit` (7 to 40
lowercase hex digits the checkout must reach). A key that names `drain` in any other
spelling is refused with `pool.host_update_field_forbidden`: no request this service sends
ends a running cycle. To end one, run `pwsh operate/lab/Invoke-HostUpdate.ps1 -Drain now` in a
shell on the host.

This service first reads the host's own `GET /control/control-status`, and sends nothing
unless the host's `update` object is `available`, lists the scope and reports `remote:
provisioned`. It then obtains the host's ordinary control proof, signs a `yup1` proof over
the host, request id, scope, drain bound and expected commit that expires in two minutes,
and sends both to the host's `/control/host-update`. A transport failure is resent once with
the identical request. Replies:

| Status | Meaning |
|---|---|
| 202 | queued: `action` is `queued`, `already_queued` or `already_claimed`; poll `stateUrl`, or open `diagnosticsUrl`, the host's Diagnostics page following this request |
| 200 | this request id already ended: `replay`, `verdict`, `state` |
| 400 / 413 | the body was refused (`code` names why) |
| 401 / 429 / 503 | a credential is missing or wrong, the source is throttled, or remote update is not provisioned (`pool.host_update_signing_unconfigured`) |
| 404 / 409 | the host is unknown, has no address, cannot take a remote update now (`pool.host_update_unavailable` with `hostReason`, such as `controller_absent`, `update_remote_unprovisioned` or `scope_unavailable`), is busy with `activeRequestId`, or already used this request id differently |
| 502 | the host refused (`hostStatus`, `hostReason`, e.g. `update_proof_expired` when the clocks differ by more than a minute) or answered unusably |
| 503 / 504 | the host could not queue it or did not answer; `retryable` is true -- retry with the same request id |

The MCP tool `pool_control_update_host` takes the same arguments, has no drain input, and
is listed only while the signing key and the operator credential are both provisioned; it
is gated like the route. Every request is written to the audit log as action
`host-update` with the host, request id, scope, drain bound, expected commit, outcome and
the host's status and reason -- never a credential, key or proof.

<a id="4207d71a-0013"></a>

### Running it

**Default &mdash; on its own VM:**

```powershell
pwsh operate/service/Start-PoolControlVM.ps1 [-VMName yuruna-pool-control-service]
# stop (and tear down the VM) with operate/service/Stop-PoolControlVM.ps1
```

Like Start-CacheVM and Start-StashVM, this command starts the service in a separate VM.
The file `framework/host/vmconfig/pool-control-service.base.user-data` prepares an Ubuntu
guest. The guest builds the daemon, installs pwsh and `powershell-yaml` and mounts the
pool NAS over CIFS for the state directory. It runs the daemon under systemd (see
`framework/guest/ubuntu.server.26/ubuntu.server.26.pool-control-service.sh`).

As for the stash VM, each hypervisor uses its own
`guest.pool-control-service/New-GuestVM.ps1` to make the seed. The seed includes
`/etc/yuruna/{globalization.env,pool.env,host.env,pool-nas.cifs.cred}` and a separate
guest username. **The host does not need a `go` toolchain.** The Extension hosts row shows
the VM address from the beacon. After VM deletion, the row disappears when the
announcement TTL expires.

After the VM boots, the launcher waits for the daemon to serve on `:80`
(45 min by default, extending to at most twice that while SSH confirms
cloud-init is running or has not started; override with
`YURUNA_POOL_CONTROL_SERVICE_READY_TIMEOUT_SECONDS=<seconds>`) before
reporting the daemon ready &mdash; an IP alone is not "up": the guest still
has to build it. A confirmed ongoing build ends the wait as nonfatal
`StillBuilding`, with an inactive marker. A failed bring-up pulls the build log,
`cloud-init status`, and the `pool-control-service.service` journal over the harness SSH
key and prints them, so a failed build shows you the reason instead of a dead URL.
(That log is root-only; the harness `yuruna` account has NOPASSWD `sudo`, so
`sudo tail /var/log/cloud-init-output.log` reads it &mdash; a plain `tail` returns
`Permission denied`.)

**Host-side (proof / fallback):**

```powershell
pwsh operate/service/Start-PoolControlVM.ps1 -HostSideProof [-Port 8090] [-AggregatorUrl <url>]
# UI at http://<host>:8090/ ; stop with operate/service/Stop-PoolControlVM.ps1
```

`-HostSideProof` builds + runs the daemon directly on this host instead of a VM.
Needs `go` + `pwsh` on PATH and the framework checkout (the CLIs live at
`<repo>/operate/pool/*.ps1`).

<a id="4207d71a-0014"></a>

### Auto-enrollment

A host that has enrolled its Lab token, and is in **no pool at all**, can join a
pool without you adding it. It **ships off**: the sweep runs only when an
`autoEnrollment` block in the configuration store's `pools.yml` sets `enabled: true` and names a target pool
*and* the daemon runs with `--auto-enroll` (`--auto-enroll-interval`, default 60s,
sets the cadence).

Once on, each tick does exactly this and no more:

- **Candidates are hosts whose `control` field is `ready` on the wire.**
  "Remote" and "onsite" are Grafana *display* mappings of that same field and
  appear nowhere in the API &mdash; a predicate written against those words
  matches zero hosts forever, and looks exactly like "nothing needed enrolling".
- **Only hosts in zero pools are added.** That preserves "a host belongs to at
  most one pool" by construction, and means the sweep can never move a host you
  placed deliberately.
- **`autoEnrollment.excluded[]` is honored**, so a host you removed from the
  target pool is never re-added &mdash; otherwise you and a 60-second timer would
  fight forever.
- **Nothing to do means nothing happens**: no commit, no push, no audit row.
- **Every tick logs the candidate count**, so "never enrolls anyone" reads
  differently from "nothing to enroll".

Failure is **bounded, not atomic**. Each host is its own CLI run, commit and
push, so a failure partway through leaves the earlier hosts enrolled. Enrollment
is idempotent and resumable, so the next tick finishes the job.

**The target pool never carries repositories.** Its members keep running their
own configured projects: `Set-PoolRepository.ps1` refuses to set repositories
there, `Test-PoolConfiguration.ps1` fails a store that carries them, the Pools page
shows the pool's **Framework / Project** boxes disabled, and a runner that still
finds them ignores them with a warning. To remove repositories a hand edit left
there, use **Clear** on the Pools page or
`Set-PoolRepository.ps1 -PoolID <target-pool> -Clear`.

<a id="4207d71a-0015"></a>

### Network scan -- finding hosts nobody registered

A host reaches the pool's pages by registering with the aggregator. A machine
that is running a Yuruna host service but has never enrolled is therefore
invisible to every pool UI, even while it sits on the same subnet answering
probes. The **Scan** page asks the network instead.

**What it does.** Every address in the network you give it is asked for
`/livecheck` on the host service port (8080 by default,
`--scan-port`). An address counts as a Yuruna host only when that answer
*identifies itself* as `yuruna-host-service` &mdash; a 200 from some other web
server on the same port is not enough. Each host that answers is then asked for
its own registration record, which is where its host ID, hostname and type come
from; a host that will not name itself is still recorded, by address.

**What it does not do.** Nothing on the scanned hosts changes, and pool configuration
is never written: a discovered host is **monitored, not enrolled**. It appears
on the Hosts page marked `discovered`, in no pool, with its **Control** column
blank &mdash; that is the pool's reading of a *member*. Its hardware and
repository columns still fill in: those are the host's own answer about itself,
asked for at the address the sweep reached it at.
Its **address** is the link to its status page, and its host ID is plain text:
a pool host's id links through the aggregator's `/go/host`, which resolves what
that host registered, and a discovered host registered nothing &mdash; so the
address, where the scan just got an answer, is the one way in that works.
Putting it in a pool stays your decision, made with that row's Pool picker.
(A host that never reported an id cannot be put in a pool at all, because
membership is recorded against the id; its picker says so.)

**The range, in CIDR notation.** An address and a prefix length:
`192.168.7.0/24` is the 254 machines whose first three numbers are `192.168.7`.
A larger prefix length covers fewer addresses (`/32` is one machine); a smaller
one covers more. Typing an address inside the network is fine &mdash;
`192.168.7.34/24` means the same subnet. The field says how many addresses your
entry covers before you press Scan, and refuses anything over **4096 addresses**
(wider than `/20`): a mistyped `/8` is one keystroke from `/24` and would put
sixteen million connection attempts onto the lab network.

**The sweep.** The same scan runs on its own every **15 minutes**
(`--scan-interval`, `0` turns the timer off and leaves the page's button as the
only way to scan). With no `--scan-cidr` it sweeps the `/24` around the
service's own address, re-derived each time so a service that changed subnet
sweeps the one it is on now. A sweep that lands while you are running a scan is
skipped rather than queued.

**What the page shows.** The addresses being probed as they go by, how far the
run has got, and then only the hosts it **added** &mdash; a Yuruna host that was
already monitored is counted, not listed again. Below that is every host that
discovery has seen in the last 14 days (`--scan-ttl`), with first- and last-seen times and a **Forget**
button for a machine that has been retired. Starting a scan and forgetting a
host both need the lab token; reading the page does not.

The list is this service's own, kept beside the audit log under `--state-dir`
(`discovered-hosts.json`), so it survives an aggregator outage &mdash; which is
the case it exists for. With no state dir it lives in memory and is rebuilt by
the next sweep.

<a id="4207d71a-0016"></a>

<a id="download-agent-service"></a>

## Download agent

The download agent stores verified guest images on `yuruna.images`
and keeps each lab's audit log and status on `yuruna.pool`. It checks images
against their origins on a schedule and serves them to hosts over HTTP.
Several labs can [use the same images folder on a NAS](download-agent.md#4268e4cb-0003)
to reuse downloads even after a lab shuts down.

<a id="4207d71a-0017"></a>

### What it does

- **Stores verified images.** Local storage keeps the current and previous
  generations for each `(hostPlatform, imageKey, arch, variant)`. The agent writes
  the `current.<arch>.<variant>.json` pointer last so a refresh can finish
  while a host streams the previous generation. Shared NAS storage keeps
  completed generations until an operator removes them manually.
- **Keeps it fresh.** A background scanner walks the pool every
  `downloadAgentService.scanIntervalSeconds` and acts on anything expiring within
  `prefetchLeadSeconds` of its `freshnessSeconds` budget. Freshness probes go
  **direct** to the origin, never through the Squid cache -- a proxied HEAD would
  return frozen headers captured during cache warming and certify staleness as freshness. Byte
  downloads do use the cache, falling back to direct on any proxy failure. When a
  refresh fails, the previous verified artifact stays servable.
- **Seeds itself.** With `autoSeed` on (the default) it reads the pool
  aggregator's host roster, derives the host platforms actually present, and
  pre-downloads the stable families for them. Hosts the aggregator has no status
  for are covered on demand instead.
- **Announces itself.** A beacon to the pool aggregator plus the
  `runtime/download-agent-service.json` marker put it in the dashboard's
  Extension hosts table as "Download agent", deep-linking to its UI.

<a id="4207d71a-0018"></a>

### The UI and its three actions

The daemon serves a single-page UI at `http://<agent-vm-ip>/` -- the agent
header (version, pool availability, lease state, scanner cadence, last seed
outcome), one row per image with its state badge, current filename, size on disk,
`lastVerifiedAt` and time-to-expiry, checksum verdict, source URL, and live
progress for in-flight downloads, plus a totals row answering "what is eating the
share". Reads are open on the LAN. The following actions require authorization.
**Delete** and **Prune previous** apply only to local storage. Before
[removing shared images](download-agent.md#4268e4cb-0004), stop all writers
in every lab using the NAS folder and confirm that all transfers have closed.

- **Force refresh** -- re-verify against the origin now; download only if it
  changed. Also usable on an absent row to trigger a first download.
- **Delete** -- cancel any in-flight download, remove the pointer first, then
  every generation and sidecar. The next host request or seed pass re-downloads
  from the origin; this is the "force a new download" path. Hosts' local copies
  are untouched.
- **Prune previous** -- drop only the previous generation to reclaim space; the
  current one stays servable.

Each action is appended to `<pool root>/download-agent-service/audit.<agent>.jsonl`, one log per agent. The
same three exist as API routes for automation, which also accept the shared
internal authentication key as a bearer.

<a id="4207d71a-0019"></a>

### Unlocking the actions

**Usually there is nothing to unlock.** Open a service UI from the *Yuruna
hosts* dashboard's *Extension hosts* table and it arrives already unlocked: that
link goes through the aggregator's `/go/stash` redirect, which hands the page a
short-lived control proof in the URL fragment (never sent to a server, never in
an access log), and the page exchanges it for a session on arrival. The prompt
below is what you see when there is no proof to spend -- the page was opened by
typing its address, or bookmarked, or the proof expired while the tab sat open.

Read the current 6-character code on the **Lab token** tile of the Yuruna hosts dashboard.
Enter it at the **Unlock actions** prompt. The browser stays unlocked for one week. The
code changes regularly. The script `operate/lab/Register-LabHost.ps1` uses the same code
for host enrollment. This operation installs and stores nothing on the agent VM.

The daemon does not judge the code itself: it forwards it to the aggregator's
`POST /api/v1/lab-token` exchange, which owns the rotation. So an aggregator
that is down means the board cannot be unlocked -- a deliberate fail-closed,
answered as `503 lab-token-unavailable` rather than as "wrong code". Automation
is unaffected; the same routes take `Authorization: Bearer <internal-auth-key>`.

The code is public on the LAN by construction (the dashboard shows it on its
"Lab token" tile). It stops a stray click on Delete; it is not a secret, and
it is worth having because it expires on its own.

With neither an aggregator to ask nor an internal authentication key configured the mutating
routes answer `503` -- never an ungated write.

<a id="4207d71a-001a"></a>

### Running it

```powershell
pwsh operate/service/Start-DownloadAgentVM.ps1 [-VMName yuruna-download-agent-service]
# stop (and tear down the VM) with operate/service/Stop-DownloadAgentVM.ps1
```

As for the pool control service, the guest builds the daemon. The host needs no `go`
toolchain. The guest uses `framework/host/vmconfig/download-agent-service.base.user-data`
and `framework/guest/ubuntu.server.26/ubuntu.server.26.download-agent-service.sh`. The
script mounts the pool share at `/mnt/yuruna-pool` and image storage at
`/mnt/yuruna-images` over CIFS.

The launcher waits for a response from the daemon on `:80`. The default timeout is 45
minutes. To change it, set
`YURUNA_DOWNLOAD_AGENT_SERVICE_READY_TIMEOUT_SECONDS=<seconds>`. If SSH confirms that
cloud-init is active or has not started, the launcher can wait up to twice the timeout.
After a failure at startup, it gets the build log and journal from the guest. If the build
is still active, the wait ends with the nonfatal result `StillBuilding` and an inactive
marker.

If storage is configured, `install/Invoke-YurunaSetup.ps1` stops and restarts the service
in a lab. On a standalone host, `downloadAgentService.enabled: true` is also necessary. In
either mode, `enabled: false` skips this operation. A service failure does not stop setup.
See [test-config.md](test-config.md#42b11c32-0006) for configuration keys.

<a id="4207d71a-001b"></a>

## Design choices

- **One framework and project pair per pool** -- split hosts into two pools to
  run two bodies of tests side by side.
- **Repository URLs are not probed** -- `Set-PoolRepository.ps1` and the Pools
  page record the repo URLs without cloning them, and `Test-PoolConfiguration.ps1`
  checks shape, not reachability.
- **Members do not split the work** -- every member runs the assigned project's
  full `test.runner.yml` plan; there is no per-guest scheduling across members.

<a id="4207d71a-001c"></a>

## Advanced: two more optional `pools.yml` blocks

These settings have no dedicated command. Write them directly in `pools.yml`. Use
`Test-PoolConfiguration.ps1` for validation. See
[`framework/runner/schemas/pools.schema.yml`](../framework/runner/schemas/pools.schema.yml).

- **`config.cycle`** -- override cycle knobs for the whole pool (e.g.
  `stepTimeoutSeconds`, `automaticRepair.enabled`); pool value wins over each host's config.
  The cycle records the override it applied in its outcome record, so the resident
  runner's repair decisions after a failed cycle follow `automaticRepair` too.
- **`gating`** -- pool health-alert thresholds (the healthy-member quorum + how long before a
  pool is flagged "degraded"). Advisory: it drives alerting + the dashboard, never gating a
  cycle. Delivery is configured separately on the alert host (see the notifier docs).

<a id="4207d71a-0026"></a>

<a id="advanced-the-framework-canary-ring"></a>

## Advanced: the canary ring

Without a canary ring, each pool member installs the newest framework revision
at the next cycle boundary. Thus, a defective revision can go to all members.

To test a revision on selected members first, add `canaryRing` to the pool
configuration in `pools.yml`. In `canaryMembers`, list the IDs of the
selected members. Include each ID in `members` also.
Set `requiredPasses` to the minimum number of satisfactory cycles.

```yaml
    canaryRing:
      canaryMembers:
        - 42abcdef0123456789abcdef01234567
      requiredPasses: 2
```

The members in the canary ring install the newest revision.
The pool aggregator counts the cycles for each revision from the cycle history
(`/api/v1/framework-ring`). A cycle must finish on a canary member and pass
without a skip for a planned guest.

Other members install the newest revision with a sufficient number of passes.
If a host cannot reach the aggregator or no revision is ready, the host keeps
its revision. The cycle output gives the cause.
The host does not install an earlier revision or one that is not in the
history of its upstream branch.

If `canaryMembers` is empty, all members keep their revisions.
Each member uses the configuration from its previous cycle.
Thus, a change has an effect in the next cycle.
Before a host first gets the pool configuration, it runs a cycle as a standalone host.

- `Remove-PoolMembership.ps1`, `Remove-PoolHost.ps1` and `Move-PoolMembership.ps1`
  keep `canaryMembers` in step with `members`, and `Test-PoolConfiguration.ps1`
  reports a canary that is not a member.

<a id="4207d71a-001d"></a>

## Default-off + safety

The pool layer is entirely opt-in: a host with no `pool` block, or a pool with no
members or no repositories, runs its local `test.runner.yml` exactly as a
standalone host. An unreachable configuration store falls back to the last good copy,
then to standalone -- a pool never stops a host from testing.

<a id="4207d71a-001e"></a>

## See also

- [control-routes.md](control-routes.md) -- what a host accepts from the dashboard's action
  buttons, and the one-time internal authentication key setup that enables them from another machine.
- [pool-storage.md](pool-storage.md) -- optional NAS replication of pool observability data
  (a separate, NAS-only feature).
- [framework/runner/extension/pool-aggregator-service/README.md](../framework/runner/extension/pool-aggregator-service/README.md) --
  the read-only Yuruna hosts dashboard + pool aggregator.
- [pool-dashboard.md](pool-dashboard.md) -- what each panel of the Yuruna hosts
  dashboard means, including the caching proxy row the triage recipe above starts from.
- [test-config.md](test-config.md) -- the host-side `pool` config keys.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
