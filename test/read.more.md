# Test Runner -- Nerd-Level Details

The crisp version lives in [Yuruna Test ...](README.md); this file holds the
full configuration table, the host vault, sequence development,
logging knobs, and host-service details.

## Configuration keys

`test.config.yml` uses a nested layout -- related settings are grouped
under `vmStart`, `vmImage`, `vmCommunication`, `repositories`, and
`cycle` nodes. The dotted paths below are the YAML node + key.

| Key | Default | Description |
|-----|---------|-------------|
| `guestSequence` | _fallback_ | Guest keys, read only when no cycle plan resolves from `test/test.runner.yml` in the project repository; each must correspond to `host/<short-host>/<guestKey>/` |
| `cycle.cycleDelaySeconds` | `300` | Pause between cycles |
| `cycle.stopOnFailure` | `false` | `true` = stop on first failure and preserve VM; `false` = clean up and continue. Failure artifacts always copied to `status/log/` |
| `cycle.recentDisplayCount` | `30` | Runs kept in status history |
| `cycle.stepTimeoutSeconds` | `3600` (template), `2700` (fallback) | Watchdog bound: kill the inner runner when a single step's heartbeat is older than this |
| `cycle.automaticRepair.enabled` | `false` | Let the runner apply bounded repairs after a failed cycle (stale git lock, project re-clone, early end of the failure pause) before the next spawn |
| `cycle.automaticRepair.repairAttemptLimit` | `2` | Repair attempts per failure fingerprint and repair, counted in the recovery ledger across runner restarts; a passing cycle or 24 hours re-arms it |
| `vmStart.startTimeoutSeconds` | `120` | Wait for VM to reach running state |
| `vmStart.bootDelaySeconds` | `15` | Extra wait after running, before tests |
| `vmStart.testVMNamePrefix` | `"test-"` | Prefix for test VM names |
| `vmImage.refreshIntervalSeconds` | `604800` | Seconds between automatic re-downloads |
| `vmImage.alwaysRedownload` | `false` | Force re-download even if image exists |
| `vmCommunication.delayBetweenCharactersMs` | `10` | ms between keystrokes in `inputText`/`typeTextAndPressEnter` (per-step `charDelayMs` in sequences overrides this default) |
| `vmCommunication.pollSeconds` | `5` | Default poll interval (seconds) for wait-style actions (`waitForText`, `passwdPrompt`, `waitForAndEnter`, `sshWaitReady`, ...). A step's own `pollSeconds` overrides this default |
| `vmCommunication.screenHistorySize` | `20` | Raw console frames kept per VM by the wait loop. Deleted when the guest passes; kept (and copied next to the failure log) when it fails, so this sets how much of the run-up to a failure a reader gets. A frame costs a screenshot plus an OCR pass on top of `pollSeconds` -- around 8 s each -- so 20 is about two and a half minutes of history, at a PNG plus its OCR text (order 100 KB) per frame. Values outside `1..240` are clamped |
| `vmCommunication.timeoutSeconds` | `180` | Default timeout (seconds) for wait-style actions (`waitForText`, `passwdPrompt`, `fetchAndExecute`, `sshExec`, `sshWaitReady`, ...). A step's own `timeoutSeconds` overrides this default |
| `vmCommunication.vncPort` | `5900` | Fallback VNC port when no VM name is given. Per-VM ports (5910..5989) are derived from the VM name by `Get-VncDisplayForVM` (`host/macos.utm/modules/Yuruna.Host.psm1`); each QEMU-backed UTM guest gets a unique port so concurrent VMs can't poach each other's framebuffer |
| `repositories.frameworkUrl` | `https://github.com/alissonsol/yurunadev` | URL of the framework repo. Used by status page for commit links AND polled by the outer runner during a failure-pause to break out early when a new commit lands upstream. |
| `repositories.projectUrl` | `https://github.com/alissonsol/yurunadev-project` | URL of the project-under-test repo. Polled alongside `repositories.frameworkUrl` during a failure-pause, so a fix pushed to the project also breaks out of the 1-hour wait. Empty value disables the project clone (in-tree `project/` is used instead). |
| `repositories.gitHubToken` | `""` | Fine-grained read-only GitHub token for private framework/project repos |
| `hostService.enabled` | `true` | Start built-in HTTP host service |
| `hostService.port` | `8080` | Port for host service |
| `syzygyService.port` | `8081` | Port for the Syzygy service that pool workers and service VMs read |
| `configurationService.enabled` | `true` | Start the mTLS configuration service that serves NAS credentials to this host's VMs |
| `configurationService.port` | `8443` | Port for the configuration service |

### Format enforcement and auto-reset

At cycle start, the runner reconciles `config/current/test.config.yml` with
`config/template/test.config.yml.template`. It applies registered renames,
adds missing defaults, and preserves operator values that still map to the
template. Before writing a change, it saves the exact current bytes under
`config/previous/test.config.yml/`.

When a populated setting no longer maps, the runner warns and stops. Review
the named keys and previous version in the warning before restarting. See
[test configuration](../docs/test-config.md) for write and restore behavior.

### Guest ordering and skipping

A cycle takes its guests from the `sequences:` list in `test/test.runner.yml`
in the project repository. `guestSequence` is the fallback, read only when that
file resolves no plan at all -- so on a host whose project repository resolves a
plan, editing it changes nothing. The cycle transcript says which of the two
decided the run, in the guest-set block right after the config echo.

When the fallback is in use: omit a guest from `guestSequence` to skip it.
Listing one with no folder marks a per-guest failure; others still run unless
`cycle.stopOnFailure`.

### Notifications (Resend) — full setup

Notifications are dispatched by the active extension(s) under
[`test/extension/notification/`](extension/notification/). The shipped
default delivers email via Resend; subscribers are configured per
event code (`cycle.failure`, `config.smoke`).

1. Create a free account at [resend.com](https://resend.com).
2. Create an [API key](https://resend.com/api-keys) (starts with `re_`).
3. Add and verify a sender domain under
   [Domains](https://resend.com/domains), or use `onboarding@resend.dev`
   for testing.
4. Copy
   [`config/template/transports.yml.template`](../config/template/transports.yml.template)
   to `config/current/transports.yml` and fill in:
    - `transports.resend.apiKey`
    - `transports.resend.fromEmail`
    - `subscribers["cycle.failure"][].address` (one entry per recipient)
    - `subscribers["config.smoke"]` -- leave empty unless you want
      `Test-RunnerConfig.ps1` smoke runs to deliver mail.
5. Run `pwsh test/Test-RunnerConfig.ps1` to validate the config and dispatch a
   `config.smoke` event end-to-end. The file is gitignored.

Legacy `secrets.resend` and `notification.toEmailAddress` keys in
`test.config.yml` are no longer read; the runner warns at cycle start
when it sees populated legacy values that need a manual move.

<a id="authentication-vault-external-provider-simulation"></a>

### Host vault (external-provider simulation)

VM passwords come from the active extension under
[`test/extension/authentication/`](extension/authentication/). The
default extension keeps a YAML vault (`vault.yml`, gitignored) that
SIMULATES an external authentication provider: users are never
deleted and passwords never change without an explicit Set-Password
call. The vault persists across cycles -- the "fake" behavior is the
lazy-create branch in Get-Password (first reference for a username
generates+stores a password; every later call returns the same stored
value).

- `Initialize-VaultConnection` ensures vault.yml exists. Idempotent:
  a no-op when the file is already present.
- `Get-Password -Username <name>` returns the stored value or
  generates+stores one on first call.
- `New-RandomPassword` is a pure helper used by the rotation flow.
- `Set-Password -Username <name> -NewPassword <value>` commits a
  rotation (the only path that changes an existing password).
- A named system mutex serializes read-modify-write so multiple guests
  provisioning in parallel cannot race.

The `caching-proxy-service-admin` user persists across cycles via
`test/status/runtime/yuruna-caching-proxy-service.yml`
(host-agnostic, gitignored, managed by
[`test/modules/Test.CachingProxy.psm1`](modules/Test.CachingProxy.psm1)),
which the cache VM's `New-GuestVM.ps1` writes back to the vault on each
cycle start. The same file also carries the cache VM's IP; the
per-platform `cache-ip.txt` breadcrumb near the VHD/raw image is no
longer read.

The test user is configured per-guest in `test/sequences/**/*.yml`
(under `variables.username`) and mirrored as the `-Username` default
in each host's `guest.<type>/New-GuestVM.ps1`. Ubuntu guests carry the
major version in the suffix so 24.04 and 26.04 don't collide in shared
logs: `yuuser24` for ubuntu.server.24, `yuuser26` for ubuntu.server.26.
Other guests use the greppable `y[aw]user1` form encoding the family in
the second character: `yauser1` for amazon.linux.2023, `ywuser1` for
windows.11 -- intentionally unique/greppable versus the cloud-image
defaults `ubuntu` and `ec2-user`. Trailing digits anticipate a
multi-user future (a second user per guest, etc.) defined in a
manifest, not created on the fly.

Sequence steps fetch live values via the inline `${ext:area.Method(args)}`
substitution form, e.g. `${ext:authentication.GetPassword(${username})}` and
`${ext:authentication.NewRandomPassword()}`. Each `${ext:...}` is invoked
fresh on every reference -- no caching. To pin a generated value across
multiple steps (e.g. `New password:` and the matching `Retype:`), assign
the call to a variable in the sequence's `variables:` block:

```
variables:
  username: yuuser24
  currentPassword: ${ext:authentication.GetPassword(${username})}
  newPassword: ${ext:authentication.NewRandomPassword()}
```

Entries there are evaluated eagerly at sequence start, in file order, so
each entry can reference earlier entries and the built-ins
(`${vmName}`, `${hostPlatform}`, `${guestKey}`). Use `$$` for a literal `$`
(in particular `$${foo}` stores the six-character literal `${foo}`).

### Username cascade + corporate identity mapping

A top-level workload's `variables.username` propagates down through its
entire dependency chain. Hypothetical example:

  - `start.guest.ubuntu.server.26.yml` declares `username: yuuser26`
    (the baseline default for any chain rooted here).
  - `workload.guest.ubuntu.server.26.k8s.website.yml` declares
    `username: webuser`. As the cycle's top-level, it wins.
  - The planner injects `webuser` as the effective username across
    the entire chain (`start.*` -> `workload.*` -> workload-website).
  - Cloud-init creates a local OS account named `webuser`, **not**
    `yuuser26`. Every `${username}` substitution in every sequence
    of the chain renders as `webuser`. The baseline `start.*.yml`
    keeps its `username: yuuser26` line as the standalone-invocation
    default (used only by `Debug-TestSequence.ps1` runs outside a
    workload context).

The cascade applies to **any** key declared under `variables:` (not
just `username`). For each key, the first nonempty value encountered
walking the chain top-down wins, so a sequence lower in the chain
declares a default that any sequence above it can redefine.

Logical usernames map to corporate identities (Active Directory /
Entra / SSSD-against-LDAP / ...) via
`config/current/users.yml`. The committed
template at `config/template/users.yml.template` ships
pre-seeded with the four bundled logical users (`yuuser24`,
`yuuser26`, `yauser1`, `ywuser1`) plus the service-VM admin accounts,
all with empty corporate fields -> out of the box, behavior is the
local-only flow (`${loginUser}` = `${username}`, vault auto-generates
passwords).

```
# Example users.yml entry that maps the logical user 'webuser' to a
# corporate AD identity (DOMAIN\sam form). Sequence-login steps render
# ${loginUser} as "CORP\alisson.sol"; ${ext:authentication.GetPassword(${username})}
# returns vault[corp.alisson.sol].password (must be prepopulated --
# the vault NEVER auto-generates for an operator-supplied vaultKey).
# The LOCAL OS account on the transient test VM is decoupled: it
# receives a fresh auto-gen password from vault[webuser] so the
# corporate plaintext never lands in the guest's /etc/shadow.
webuser:
  localOSUser: webuser
  corporate:
    domain: "CORP"
    sam:    "alisson.sol"
  vaultKey:           "corp.alisson.sol"
  localOSPasswordRef: ""
```

Inside sequences, use:

  - `${username}` -- logical/local-OS username (cascade-resolved).
    Use this for shell-side references (`/home/${username}`, `whoami`).
  - `${loginUser}` -- rendered corporate identity from `users.yml`
    (`CORP\alisson.sol` or `user@upn.domain`); falls back to
    `${username}` when no corporate mapping is set. Use this for
    interactive login prompts.
  - `${ext:authentication.GetPassword(${username})}` -- password for
    the sequence-login prompt. Routed through `users.yml`'s `vaultKey`.
  - `${ext:authentication.GetLocalOsPassword(${username})}` -- password
    for the local OS account at cloud-init time. Routed through
    `users.yml`'s `localOSPasswordRef`.

`users.yml` validation defaults to `strict: true`; the shipped template
sets it false. Every logical username referenced by an active sequence
MUST be declared, and every populated `vaultKey` MUST exist in
`vault.yml` -- `Test-RunnerConfig.ps1`
blocks the cycle on the first violation, and `Start-TestRunner.ps1`
runs `Test-RunnerConfig.ps1` automatically as a pre-cycle configuration check (bypass with
`-SkipPreCycleConfigCheck` for ad-hoc / in-progress edit runs).
Side-effecting commits (e.g. `authentication.SetPassword`) use the
`callExtension` action.

## Developing test sequences

[`Debug-TestSequence.ps1`](Debug-TestSequence.ps1) runs a single
sequence without downloading images or recreating a VM:

```
pwsh test/Debug-TestSequence.ps1 -SequenceName "workload.guest.ubuntu.server.24"
pwsh test/Debug-TestSequence.ps1 -SequenceName "workload.guest.ubuntu.server.24" -StartStep 5
pwsh test/Debug-TestSequence.ps1 -SequenceName "workload.guest.ubuntu.server.24" -StartStep 3 -StopStep 7
pwsh test/Debug-TestSequence.ps1 -SequenceName "workload.guest.ubuntu.server.24" -VMName "private-ubuntu"
pwsh test/Debug-TestSequence.ps1 ..\project\example\text-to-sql\test\workload.guest.ubuntu.server.24.k8s.text-to-sql.baseline.yml
```

`-SequenceName` accepts either a **name** (no folder, no `.yml`; the
`.ssh` segment, when present, is part of the name) or a **path** to an
existing `.yml` file -- the path form is shell-tab-completion friendly
and supplies the top-level file directly (useful when `yuruna-project`
is mounted as a sibling working tree, not cloned under
`<RepoRoot>/project/`), skipping host-variant resolution. Both forms
still walk the dependency chain. Sequences are flat and
self-describing: each declares its own `keystrokeMechanism`, and an SSH
variant is a distinct `<name>.ssh` sequence -- no gui/ssh fallback.
Missing sequence -> listing from `test/sequences/` and the project test
tree.
When the path form points to a generic `.yml` and a
`<name>.<hostShort>.yml` sibling exists, Debug-TestSequence warns -- the
runner would have picked the variant on this host, so the path form is
hiding a tier the runner sees.

Guest folder lookup walks dotted prefixes longest-first so cascade-child
sequences (e.g. `workload.guest.ubuntu.server.24.k8s.text-to-sql.baseline`)
auto-resolve to the existing `guest.ubuntu.server.24` folder. Pass
`-GuestKey` to override the walk.

So that a sequence behaves the same once wired into the runner,
Debug-TestSequence mirrors the runner-side resolutions:

* **Dependency chain walk** -- the same `Resolve-CyclePlan` logic the runner
  uses. When a sequence's `guestPrerequisites:` field declares prereqs, every
  prereq is run in dependency order (deepest first, top-level last)
  before the named sequence. `-StartStep`/`-StopStep` index into the
  CONCATENATED step list across the whole chain, so step 1 is always
  the first step of the deepest prereq -- not the named sequence's
  step 1. Prereqs resolve via the standard search (framework
  `test/sequences/` and project `<RepoRoot>/project/...`).
* `Test-RunnerConfig.ps1` runs as a pre-cycle configuration check (same as Start-TestRunner).
  Pass `-SkipPreCycleConfigCheck` to skip while iterating on test.config.yml,
  vault.yml, or users.yml edits.
* The chain's `effectiveUsername` (cascaded top-down from the named
  sequence's `variables.username` through every prereq) is forwarded as
  `-Username` to `New-YurunaVM`, matching the runner's same forward. The
  full `effectiveVariables` map is passed as `-EffectiveVariables` to
  each `Invoke-Sequence` call so a workload-level `username: webuser`
  propagates into the baseline's `${username}` substitutions.
* `Resolve-CachingProxyUrl` is consulted and the resolved URL is
  forwarded as `-CachingProxyUrl` to `New-YurunaVM`. Before that, the shared
  `Resolve-CachingProxyEndpoint` probes `vmStart.cachingProxyIPAddress` from
  test.config.yml first and `$Env:YURUNA_CACHING_PROXY_SERVICE_IP` only on its
  failure, publishing the winner into the env var (same precedence the
  runner uses).
* `control.cycle-restart` is consumed at startup so leftover state from a
  Ctrl-C'd runner can't make a clean Debug-TestSequence run look broken.
* `-ShowSensitive` is OFF by default (matches Start-TestRunner's masked
  output). Add the switch when local debugging needs cleartext.

The script prints a numbered step list with run markers, grouped under
each sequence in the chain; `-StopStep` leaves the VM running.

Parameters: `-SequenceName` (required), `-StartStep` (default 1),
`-StopStep`, `-ConfigPath`, `-VMName`, `-GuestKey`, `-ShowSensitive`,
`-SkipPreCycleConfigCheck`, `-NoHostService`, `-NoProjectClone`, `-LogLevel`.

## Logging knobs

`-LogLevel` accepts `Error|Warning|Information|Verbose|Debug`. Each level
shows itself plus all higher-priority streams (Error is highest); the
default is `Information`, so the runner's progress narration reaches the
console. Three-state resolution: cmdline `-LogLevel <level>` (for the
lifetime of the runner) > `logLevel` in `test.config.yml` >
`Information`. The level maps to PowerShell's preference variables:

| Level | Stream | Cmdlet | Use it for |
|-------|--------|--------|-----|
| Error       | 2 | `Write-Error`       | non-terminating errors only (silent narrative) |
| Warning     | 3 | `Write-Warning`     | + potential issues that don't stop execution |
| Information | 6 | `Write-Information` | + general progress (the runner's default narrative) |
| Verbose     | 4 | `Write-Verbose`     | + per-poll OCR hits, network re-applies (use when a `waitForText` hangs) |
| Debug       | 5 | `Write-Debug`       | + VNC capture ticks, screen-diff, AppleScript/CGEvent results |

## Status page details

`http://localhost:8080/status/` polls `status.json` every 60s and
shows pass/fail, per-guest step status (New-YurunaVM, Start-YurunaVM,
New-YurunaVM.Resource, Invoke-GuestOSSequence, Screenshots, Invoke-GuestWorkloadSequence),
history, and clickable cycle-start timestamps. Stop
the detached server with `pwsh test/service/Stop-HostService.ps1`.

## Adding a test sequence

Drop a YAML sequence under `test/sequences/` (framework
generic) or `project/<...>/test/` (project-specific), wire
its `guestPrerequisites` to declare prerequisites, then reference the top-level
sequence from the `project/test/test.runner.yml` `sequences` list. Full
architecture: [Test Modules ...](modules/README.md).

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.14

Back to [Yuruna](../README.md)
