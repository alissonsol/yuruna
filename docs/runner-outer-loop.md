<a id="42f909ad-0001"></a>

<a id="test-runner----setup-outer-loop-dispatcher-watchdog-and-state-machine"></a>

<a id="test-runner-setup-and-outer-loop"></a>

# Test runner setup and outer runner

Please read the **Administrator Risk Warning** section of the
[Yuruna License](../LICENSE.md).

`operate/Start-TestRunner.ps1` is the test loop, meant to run for hours
or days without an operator present. This document covers both halves: what to
do **once per machine** before leaving the runner unattended, then what the
test loop it launches does.

See [test-config.md](test-config.md) for the `test.config.yml` parameter
reference, including the optional `networkStorage` NAS replication tier and how
to set its SMB password in the vault; [pool-storage.md](pool-storage.md) covers
that tier's architecture and operations. For the commands in `operate/` and the modules in
`framework/runner/`, see [Test harness architecture](test-harness.md).

The test loop in
[`framework/runner/modules/Test.OuterRunner.psm1`](../framework/runner/modules/Test.OuterRunner.psm1)
is what makes the test runner resilient. Each pass updates the repository,
re-reads `test.config.yml`, refreshes base images on a configurable cadence,
then walks the cycle plan resolved from `test.runner.yml` -- creating a fresh
VM, driving its sequences, and recording results. Concretely, each cycle:

1. Fetch the framework's configured upstream and install its exact revision.
   Rewritten history and remote rewinds are supported. Preserve the previous
   revision in a backup ref; refuse dirty tracked files and collisions with
   untracked operator data. Detached version pins and `-NoGitPull` keep their
   existing revision.
2. Reconcile the pool configuration when the host belongs to a pool: `drain` stops
   the runner at this cycle boundary, `paused` holds without spawning.
3. Wipe last cycle's `inner.pid` / `inner.start` / `runner.stepHeartbeat` /
   `runner.phase` / `last_failure.json` / `break-active.json`.
4. Arm the [watchdog](#watchdog-and-heartbeat-protocol).
5. Spawn the inner runner through `Diagnostics.Process.Start` and wait for its exit.
6. On `exitCode == 0`, loop immediately. On non-zero, pause until one of the
   [break-out triggers](#failure-pause-break-out-triggers) fires.

Steps 1-5 run in a **new cycle worker** (`Invoke-CycleWorker.ps1`), so
the cycle logic and every module it imports are re-read from disk every cycle
and an operator edit takes effect on the next one with no runner restart. The
outer runner keeps the state shared by cycles, including the PID file,
startup recovery, the state machine, the Ctrl+C subscription, and the
cross-cycle counters.

On Linux and macOS, only the outer runner reads terminal input.
The worker and the inner runner write logs without a progress bar.
If PowerShell sends a cursor query, the outer runner can read the terminal response.
PowerShell can then wait for the response until the watchdog stops the process.

When you use Ctrl+C, the outer runner writes the cycle generation
to `runner.cycle-shutdown`. The inner runner can then remove temporary VMs.
If the worker does not stop in 300 seconds, the outer runner stops the process tree.
If there is no cycle script, the outer runner runs the cycle in the same process.
In this mode, restart the runner after a change to the code.

The loop runs in a separate module.
[`operate/Start-TestRunner.ps1`](../operate/Start-TestRunner.ps1) uses this module. Unit
tests can replace the operation call and `Set-RunnerState` to test the sequence of states
without a separate inner runner.

While a host repair runs, every one of these steps is held; see
[Host repair and the runner](#host-repair-and-the-runner).

A framework update failure in the outer runner is a yellow preflight failure. Its retained attempt
record explains the failed update, while the previous completed cycle keeps its
original verdict and counters. The runner retries without starting a guest cycle.
An ordinary update follows the configured branch rather than comparing CalVer
strings, so an intentionally pinned release is never silently advanced.

<a id="42f909ad-0002"></a>

## Why unattended cycles

Continuous validation across hours or days catches intermittent
failures -- timing-sensitive UI hangs, transient network issues,
cumulative resource leaks, upstream-mirror rate limits, OS auto-update
windows -- that a single interactive run misses. The unattended runner
trades human monitoring for coverage breadth: it
runs the same cycle plan every cycle, surfaces every
fault through the same `last_failure.json` + NDJSON event channels,
and absorbs each transient via the
[failure pause](#failure-pause-break-out-triggers)
without operator intervention. The lab environment described below
(test account, isolated network, no personal data) is what makes that
unattended-by-design contract safe to leave running.

<a id="42f909ad-0003"></a>

## Prepare the host

**Do not run unattended test automation using a personal account.**

Unattended machines are assumed to be in a physically protected
environment, like a test lab, with controlled access. Even so, use test
accounts with limited network access and no access to personal data on
the local machine.

<a id="42f909ad-0004"></a>

### Create a test account

  - Use `operate/New-LocalTestUser.ps1` to create a local test account. It creates
    the account, sets the password, and grants machine-administrator rights in
    one step, on Windows, macOS, and Ubuntu alike:

    ```
    pwsh operate/New-LocalTestUser.ps1 -Admin
    ```

    The account name defaults to `yurunatest`; pass `-AccountName <name>` for a
    different one. The password is prompted for on the elevated side, so it
    never reaches shell history, and the account can log in immediately.
    `-Password <value>` is the noninteractive equivalent for a scripted run,
    `-NoPassword` creates the account locked to have a password set out-of-band,
    and `-ForcePasswordChange` makes the password a one-shot credential that
    must be changed at first login. An account name the host vault
    already holds a password for is re-created with that same password rather
    than a new one, so Yuruna's copy keeps working; `-PromptForPassword` opts
    out. If the OS account already exists, the run reports what deleting it
    removes -- home directory included -- and asks to confirm before
    recreating it; `-Force` answers that in advance for an unattended run,
    and `-Force -WhatIf` previews what would go.
  - **Do not leave the password in open text files and sticky notes.**
  - Log in using the test account.
  - Execute the install script one-liners for your host, per the [install](../install/README.md) instructions.
  - Run the `Enable-TestAutomation.ps1` script that ships under your host platform:

    | Host platform | Script |
    |-----------|--------|
    | `host.windows.hyper-v` | [`framework/host/windows.hyper-v/Enable-TestAutomation.ps1`](../framework/host/windows.hyper-v/Enable-TestAutomation.ps1) |
    | `host.macos.utm`       | [`framework/host/macos.utm/Enable-TestAutomation.ps1`](../framework/host/macos.utm/Enable-TestAutomation.ps1) |
    | `host.ubuntu.kvm`      | [`framework/host/ubuntu.kvm/Enable-TestAutomation.ps1`](../framework/host/ubuntu.kvm/Enable-TestAutomation.ps1) |

    You may be asked for the administrator (sudo) password (multiple
    times, depending on the OS).

    Each variant configures the host-side settings that would otherwise
    interrupt a long run -- display timeout, machine inactivity lock, lock
    screen on resume, ICMP / host-service firewall rules, display scale
    (HiDPI laptops up-scale screenshots and break Tesseract OCR). The
    scripts are idempotent; re-running them is safe.

<a id="42f909ad-0005"></a>

## First interactive run

Before the first unattended run, execute `operate/Start-TestRunner.ps1`
at least once **interactively** on the machine. Two things only the
operator can do happen on that run:

- **Approve runtime permissions.** Some platform prompts (Hyper-V
  service, accessibility / screen-recording on macOS, virsh / libvirt
  group membership on Linux) only fire on first use and cannot be
  pre-accepted from a script.
- **Seed the base-image cache.** The runner's image-refresh step
  downloads each guest's base image on first execution; subsequent
  cycles reuse the cached copy and re-download only on the configured
  refresh cadence. Pre-seeding lets the unattended loop recover from a
  later failure (or a step that needs manual intervention) without
  blocking on a multi-gigabyte download mid-cycle.
  - **The Windows 11 ISO may need a manual download** (an image-provider
    limitation): if neither a download agent nor Fido (Hyper-V and UTM
    only) can fetch it, follow the `image_media_required` recovery steps in
    the failure report. The [manual folder](download-agent.md#4268e4cb-0007)
    lets one ISO serve multiple hosts.

<a id="42f909ad-0006"></a>

## Run unattended

With the host prepared and the first interactive cycle complete,
launch the runner:

```
pwsh operate/Start-TestRunner.ps1
```

The script self-supervises: stale-heartbeat detection and the single-instance
guard are described under
[Watchdog](#watchdog-and-heartbeat-protocol), the backoff after a failed
cycle under
[Failure-pause break-out triggers](#failure-pause-break-out-triggers).
Per-step visibility is controlled by [Log levels](loglevels.md).

On macOS, keep this command in a [tmux or screen
session](host-macos.md#42885ada-0015) started from the logged-in desktop's
terminal application. Detach before closing the terminal, then reattach to
steer or stop the runner. A multiplexer protects the session from a closed
terminal; the in-process supervisor cannot restart a process that SIGHUP ended.

<a id="42f909ad-0007"></a>

### What a `test.runner.yml` entry can be

To make a cycle plan, list the sequence names in `sequences` in `test.runner.yml`.
Use one of the 2 types of sequence for the cycle.

- For guest sequences, give a `guestPrerequisites` map for each sequence.
  A key in this map identifies a guest OS.
  For each applicable OS, `Resolve-CyclePlan` reads the dependency chain.
  The runner makes the VM, starts it and runs the sequence.
  You can list more than one guest sequence.
- For an orchestration sequence, use steps with `action: InvokeTestSequence`.
  Do not include `guestPrerequisites`.
  Use the [schema for an orchestration sequence](../framework/runner/schemas/orchestration-sequence.schema.yml).
  List only one orchestration sequence in the cycle plan.

For an orchestration sequence, `Get-CycleOrchestrationList` identifies the sequence.
The runner calls `Invoke-OrchestrationSequence` in `Test.Orchestrator`.
All inner sequences, guest chains and `host:` actions use the same cycle in `status.json`.
Each inner sequence has a row on the dashboard.
The command `pwsh operate/Debug-TestSequence.ps1 <name>` uses the same procedure.
An example is `amisad.end-to-end` in the AmisAd project.

If the list contains both types or more than one orchestration sequence,
the runner stops with `plan_invalid`. It does not run part of the list.

<a id="42f909ad-0008"></a>

## Startup gates

`Start-TestRunner.ps1` refuses to enter the eternal loop when either of
two conditions holds. Both are hard stops rather than warnings, because
the failure mode they guard against is a loop that keeps producing
near-empty cycles -- expensive to notice and diagnose after the fact.

A fresh start runs every refusal -- these two, the elevation check, and
the one-shot lease below -- before the startup recovery and before it stops
the runner it would replace: a start that is going to refuse must leave
the other runner and its runtime state as they were. A start resumed by a
host repair runs them once it owns `runner.pid`.
Either way a refusal records that the start's launch ended cleanly, so a repair
does not take it for a crashed runner to restart -- except while a live
runner owns `runner.pid`, whose launch record is that runner's.

An `Invoke-ProjectCycle` or `Debug-TestSequence` run holds the runtime's
one-shot lease (`oneshot.pid` + `oneshot.start`) from before its first
side effect until it exits, and the runner refuses to start while a live
process holds it, naming the PID and the lease file. It reads the lease
again right after it writes `runner.pid`, because the one-shot entry
points take the lease first and then look for `runner.pid`: of two starts
at the same moment, at least one sees the other. A lease whose holder
cannot be proven alive or gone is reported and does not block the runner.
A host repair reads the lease each time it has closed the runner gate
before a repair step, and runs no step while a live process holds it
(reason code `oneshot-active`); an unproven holder is reported once and
does not stop the repair.

A workload session (`operate/service/Start-WorkloadSessionWorker.ps1`) holds the same
lease until the session ends. During the session, the runner cannot start and host repair
cannot do a repair step. An idle session does not expire.

<a id="42f909ad-0009"></a>

### powershell-yaml must be installed

The cycle planner (`Test.SequencePlanner.Resolve-CyclePlan`) parses
`data/work/project/test/test.runner.yml` through `powershell-yaml`. When the module
is missing, the inner runner's `try`/`catch` turns the throw into a
`Write-Warning` -- a stream the per-cycle log does not capture -- and falls
back to the legacy `guestSequence` list. That fallback leaves
`Invoke-GuestOSSequence` with no sequence names, so the step is recorded as
`skipped` in `status.json` with no line in the cycle log.

The condition is not transient, so the outer runner surfaces it once at
startup and exits instead of spinning an eternal loop of degraded cycles.
The reason goes through `Write-OuterLog` so it lands in `outer.log`, not
only the transient console Warning stream. Fix with:

```
Install-Module powershell-yaml -Scope CurrentUser
```

or re-run `framework/host/<host platform>/Enable-TestAutomation.ps1`.

<a id="42f909ad-000a"></a>

<a id="pre-cycle-config-gate"></a>

### Pre-cycle configuration check

The gate blocks startup when `test.config.yml`, the extension configs,
`vault.yml`, or `users.yml` are in a state that would make the first
cycle's `New-YurunaVM`/`Invoke-GuestOSSequence` fail in a confusing way.
[`Test-RunnerConfig.ps1`](../operate/Test-RunnerConfig.ps1) is the single source of
validation rules -- schema, completeness, and cross-references -- and
calling it as a startup gate turns it from an operator tool into a hard
production guardrail (`users.yml` strict mode, the
vaultKey-resolves-in-`vault.yml` check, and the rest).

The gate always runs `Test-RunnerConfig.ps1` with `-SkipSend`. Its notification
path is a smoke test for an operator-initiated run, not a cycle event;
delivering an email on every outer relaunch would flood the
`subscribers["config.smoke"]` list.

It runs at two points, and only those two: once at outer startup, and once
at the front of each cycle the inner runner opens. Startup alone would say
nothing about hour nine of an eternal loop, where a credential expires or a
config is edited mid-run. Re-checking any deeper would be worse than
useless: the gate reaches the network, so a remote that stops answering
between two stages of a running cycle would abort work that was succeeding
and discard every stage already built. Nested `Debug-TestSequence` stages
spawned by host actions therefore inherit the cycle's verdict rather than
re-gating -- a standalone `Debug-TestSequence` still gates for itself.

Bypass with `-SkipPreCycleConfigCheck` for ad-hoc runs and dev iteration against
an in-progress edit. It forwards from the outer runner to the cycle, so
one switch covers both:

```
pwsh operate/Start-TestRunner.ps1 -SkipPreCycleConfigCheck
```

A failed gate logs the raw `Test-RunnerConfig.ps1` exit code for diagnostics but
exits through the canonical Ok/Failure contract, like every other exit
path in the entry point: the exit surface is binary (0 = ran a cycle loop,
1 = refused or failed) so CI consumers need no per-script code lookup.

`Invoke-PreCycleConfigCheck` returns the child's whole transcript as `lines` on
every path, including a green one. The console still sees nothing on a
pass -- a green gate is silent, like every other preflight -- but a caller
that keeps a run log can file it there. `install/Invoke-YurunaSetup.ps1` does exactly
that, at `CHILD` level, so the warnings the gate raised about the machine
(an unreachable server, a missing vault credential, a skipped active
preflight) survive the terminal. A caller with nowhere to file a
transcript ignores the field.

`-ExpectStorageConfigured` is a caller telling the gate that shared
storage was supposed to have been stood up before it ran. An absent or
half-populated `networkStorage` pool tier is ordinary on a host that never
asked for shared storage, and is proof that nothing landed on one that
did; the gate cannot tell those apart by reading the file. Only
`install/Invoke-YurunaSetup.ps1` passes it, and only when `storage.kind` is not
`none` -- an operator running `Test-RunnerConfig.ps1` by hand is unaffected.

<a id="42f909ad-000b"></a>

## Public surface

`Start-OuterRunner -State <hashtable>` is the entry point: it returns
when `State.ShutdownState['Requested']` flips. Everything else the module
exports -- the git probes, the config readers, the pool-storage helpers, the
outer log writer -- is exported so a future test fixture or alternate driver
(a one-shot CI variant) can reuse them instead of re-implementing them.

The authoritative list is the `Export-ModuleMember` block at the end of
[`Test.OuterRunner.psm1`](../framework/runner/modules/Test.OuterRunner.psm1), and
each function carries its own comment-based help. A hand-copied table here
would only drift from it.

<a id="42f909ad-000c"></a>

## State hashtable

`Start-OuterRunner` reads no caller-scope variables implicitly.
Every value the loop needs is threaded through `-State`. The 14
required keys, validated at entry:

| Key | Type | Purpose |
|---|---|---|
| `RepoRoot` | `[string]` | Framework repo root for the upstream update calls. |
| `ConfigPath` | `[string]` | Resolved `test.config.yml` path. |
| `InnerScript` | `[string]` | Absolute path to `Invoke-InnerRunner.ps1`. |
| `PwshExe` | `[string]` | `pwsh` binary to invoke (operator's choice). |
| `ArgList` | `[string[]]` | Argv built by `Test.InnerSpawn\New-InnerRunnerArgumentList`. |
| `ForwardEnvSnapshot` | `[hashtable]` | Launch-time `YURUNA_*` env-var snapshot. |
| `ShutdownState` | `[hashtable]` | Reference-shared with the caller's Ctrl+C handler. Flipping `['Requested']` ends the loop. |
| `NoGitPull` | `[bool]` | Skip the framework update (operator's `-NoGitPull` switch). |
| `FailurePauseMaxSeconds` | `[int]` | Failure-pause cap (default 60 min). |
| `FailureCommitPollSeconds` | `[int]` | Trigger-poll cadence inside the pause (default 30 s). |
| `OuterPullErrorSleepSeconds` | `[int]` | Short retry sleep when the outer's own upstream update fails. |
| `InnerSpawnErrorSleepSeconds` | `[int]` | Base retry delay for `spawn-failed` and `cycle-aborted` (default 30 s). |
| `StepTimeoutSecondsDefault` | `[int]` | Watchdog default (overridden per-cycle by `cycle.stepTimeoutSeconds`). |
| `WatchdogPollSeconds` | `[int]` | Watchdog poll cadence (default 30 s). |

A missing key throws `Start-OuterRunner: -State is missing
required key '<name>'.` at entry, catching wiring bugs at the
entry-point edit site rather than mid-cycle.

The timing keys (the failure-pause cap, the poll and retry sleeps, the
watchdog and cycle bounds) come from one table, `Get-RunnerTunableDefault` in
`Test.OuterRunner.psm1`: the outer runner and the cycle worker
both build their state from it, so the value tuned there is the one the
cycle worker -- which arms the watchdog -- uses. The `cycle` keys
of `test.config.yml` still override the three timeouts.

Three more keys are optional, each resolved to a default when absent so an
older caller (or a unit test) that omits them still runs: `CycleScript`, the
path to `Invoke-CycleWorker.ps1` -- absent, the cycle runs in-process --
`PreambleTimeoutSecondsDefault`, the watchdog's tighter preamble bound, and
`RunnerInstanceID`, 32 lowercase hex characters naming this runner process,
minted at loop entry when absent. Before each dispatch the loop writes
`CycleGeneration` = `<RunnerInstanceID>:<cycle>`; the cycle worker receives
it as `-CycleGeneration` and hands it to the inner as
`YURUNA_CYCLE_GENERATION`, so evidence an inner writes can be matched to the
cycle that produced it and never counted for another.

Three keys carry [host-repair](#host-repair-and-the-runner) state between
dispatches, and all three may be absent:

| Key | Type | Purpose |
|---|---|---|
| `RunnerHandoff` | `[hashtable]` | A handoff the next dispatch runs as a preflight chain: `TokenId`, `RequestID`, `Purpose`, `Generation`. `Start-TestRunner.ps1` sets it on a resumed start; the automatic repair decision sets it for the outer runner. |
| `HandoffBarrierRequestId` | `[string]` | The request whose held-control barrier the next ordinary cycle carries. Cleared once a cycle completes. |
| `RunnerGateHoldSeconds` | `[int]` | The interruptible hold between dispatches while a host operation holds the runner (default 15). |

<a id="42f909ad-000d"></a>

## Failure-pause break-out triggers

After the inner exits non-zero, the loop captures three baselines and
polls six triggers every `FailureCommitPollSeconds` until the cap or one of
them fires. The 5-second slice sleep inside the poll loop keeps
Ctrl+C responsive (`Start-Sleep` cannot be interrupted by our event
handler in long sweeps). The pause and its poll interval are measured on a
monotonic clock (`Get-OuterMonotonicTime`), so a daylight-saving change or
a clock correction neither ends the pause early nor stretches it by an hour.

| Trigger | Baseline | Probe |
|---|---|---|
| Framework commit | `git rev-parse HEAD` | `git fetch` + `rev-parse @{u}` |
| Project commit | `git ls-remote <projectUrl> HEAD` | Same `ls-remote` at poll time |
| Local config edit | `Get-OuterConfigMtime` | Same call at poll time; `-ne` comparison handles changed / created / deleted in one shot |
| Status-UI start request | (none) | Existence of `$YURUNA_RUNTIME_DIR/control.cycle-restart` |
| Automatic repair (default off) | (none) | The failure's class is one the [remediation dispatcher](failure-schema.md#remediation-dispatcher) maps to a clearly-safe retry, the [recovery ledger](failure-schema.md#recovery-result-and-ledger) still has budget for the failure's fingerprint, and the class has runner-minutes left in its 24 h budget |
| Recovery probe (default off, with automatic repair) | (none) | The probe registered for a host condition (`hypervisor_unresponsive`, `host_network_degraded`, `pool_storage_full`) says it has cleared |

Network / IO failure on any individual probe is treated as "no
change for now" (return `$null` / unchanged baseline) so a flaky
network can't cut a pause short and a missing config file can't
crash the loop.

The automatic repair trigger is one of the bounded repairs described under
[Recovery after a failed cycle](#recovery-after-a-failed-cycle). Its attempt budget
is kept in the recovery ledger (`runtime/recovery.ledger.ndjson`), keyed by the
failure's fingerprint, and not in the outer runner: a runner restart does not hand
a deterministic transient a fresh set of retries. A passing cycle re-arms the
budget, and so does the passage of 24 hours. Everything the dispatcher does not
classify as clearly-safe keeps the full failure pause.

[`Test.FailureTaxonomy`](../framework/runner/modules/Test.FailureTaxonomy.psm1) defines
four independent choices for each failure class. `UnattendedRetry` lets the
outer runner end a pause early. `WarmResume` permits resuming a step in place.
`TransientNetwork` identifies transport failures the network checks can retry.
`GuestRebuild` lets the inner runner rebuild a guest once in the same cycle
after a startup or workload failure. A class without a route gets none of
these options.

The early end is a real backoff: it waits one poll interval after the first
failure, then doubles with each early end the ledger already holds for the same
fingerprint, to at most 15 minutes, and a pass re-arms it with the budget. A
class also has a rolling 24-hour retry budget per rolling 24 hours (`RetryMinutesPerDay`
in `Test.FailureTaxonomy`, 180 by default): the runner cycles that failed with
it add their `durationSeconds`, and once the sum reaches the budget no pause of
that class ends early -- neither by this trigger nor by a recovery probe --
until older failures leave the window. A hang that the watchdog killed is filed
as a `wait_timeout`, whose repair is the retry; without the budget the same
hang would repeat after every early end. A wait that ended on a wedged guest
kernel is filed as `guest_kernel_stalled`, whose budget is its own (180
minutes, written in its route), so a host whose guests keep wedging spends
that class's minutes and not the ones real step timeouts are retried on. A
cycle whose guest was built again after such a wedge and then passed is a pass
and adds nothing; one whose rebuilt guest failed too adds its whole duration,
both builds, under the class it finally failed with.

The automatic host-repair decision runs after every dispatch, through
`Test.HostRepairTrigger` when that module is present (it is off by default;
[test-config.md](test-config.md) describes `cycle.automaticHostRepairStallThreshold`).
Every outcome first consumes the cycle's evidence file,
`runner.repair-evidence.json`; only a completed cycle counts. The decision then
has three call sites in the loop. A passing cycle asks it on the success branch
before looping. A failing cycle asks it on the failure branch after the streak
and crash-gating accounting and before the pause: when the repair reports the
host `repaired`, the pause is skipped (the state machine goes `fault -> idle`
and `outer.log` says so) and the next cycle starts at once. Either branch may
return a handoff for this runner, which the next dispatch runs as a
[preflight chain](#handoff-and-preflight). A held cycle asks it on its own
`gated` branch, and a pool drain withdraws an automatic request no worker has
started. A failure inside the decision is logged to `outer.log` and never
changes what the loop does.

<a id="42f909ad-000e"></a>

## State transitions emitted

The dispatcher calls `Set-RunnerState` at every cycle boundary so a
streaming consumer sees the lifecycle explicitly. Full enum and
transition table live in
[Runner state machine](#runner-state-machine) below.

| Cycle phase | Transition |
|---|---|
| Cycle opened, before any per-cycle work | `idle -> cycle-start` |
| Watchdog armed | `cycle-start -> in-cycle` |
| Inner exited 0, or 75 after a completed degraded cycle | `in-cycle -> cycle-end -> idle` |
| Inner exited non-zero, other than a completed degraded cycle (75) | `in-cycle -> fault` |
| Pool `configuredState=paused` (hold) | `cycle-start -> paused`, then `paused -> cycle-start` on the ~30s configuration re-poll |
| Entering failure-pause | `fault -> paused` |
| Pause broke out | `paused -> idle` |
| Host operation holds the dispatch or the cycle start | none: the cycle changes nothing |
| Host operation holds the cycle after its pull (before the wipe) | `cycle-start -> paused`, then `paused -> cycle-start` on the next dispatch |
| Inner held at one of its own gate sites | `in-cycle -> cycle-end -> idle` |
| Handoff preflight cycle exited | `in-cycle -> cycle-end -> idle` |
| An automatic repair fixed the host after a failure | `fault -> idle` (the failure pause is skipped) |

Each `Set-RunnerState` call is `Get-Command`-guarded so a stripped-
down test fixture that did not import `Test.RunnerState` still runs
the loop body.

<a id="42f909ad-000f"></a>

## Pre-spawn cleanup ordering

Six files are wiped before the watchdog is armed, each for its own reason.

| File | Why it is wiped pre-spawn |
|---|---|
| `inner.pid` | A stale file makes `Start-Watchdog` skip its wait-for-pidfile loop, read the dead PID, fail to capture an identity for it, and lapse within seconds -- leaving the new inner unwatched for the whole cycle. |
| `inner.start` | The start-time sidecar of `inner.pid`, which the host-repair identity checks read with it. It goes with its pidfile, so a new inner's PID is never paired with the previous inner's start time. |
| `runner.stepHeartbeat` | The symmetric trap: the watchdog would see an hours-old mtime and kill the new inner before it started its first step. |
| `last_failure.json` | `Invoke-Sequence` removes it at the start of each sequence, but between the previous cycle's failure and the new cycle's first sequence there is a multi-second window where a dashboard or host-service reader sees stale cycle-N failure context attached to cycle N+1. Pre-spawn deletion closes that window. |
| `runner.phase` | It selects the watchdog's TIGHT preamble bound, so a copy left behind by a killed inner would apply that bound to the next cycle's sequence steps and kill healthy long ones. The new inner re-creates it within its first second; until then its absence means the loose bound, which is the safe direction. |
| `break-active.json` | Written by the `breakpoint` action when a breakpoint parks the cycle, and removed on resume. Restarting only `Start-TestRunner.ps1` while a breakpoint is active leaves the file behind, and the first new-cycle step's Gate #1 then hangs the cycle waiting on a breakpoint nobody set. Host-service startup sweeps it too, but the runner can start without the host service, so both startup paths clean it. |

A [handoff preflight cycle](#handoff-and-preflight) wipes only `inner.pid`,
`inner.start`, `runner.stepHeartbeat` and `runner.phase`. It keeps
`last_failure.json` and `break-active.json`, which still describe the cycle the
host operation interrupted, and skips the pool-storage check below, because it
archives nothing.

The **pool-storage space check** runs immediately after the `last_failure.json`
wipe, and the ordering is load-bearing. On a host archiving in move mode it
refuses to spawn a cycle whose
results the share has no room for, recording a `pool_storage_full`
`last_failure.json` of its own -- and the fault status in `status.json` reads exactly that
file. Placed *before* the wipe, the previous cycle's record would still be there and
would name the wrong cause. The check returns the `storage-full` outcome, which is
deliberately absent from the short-hold list so it takes the full pause. The
recovery planner does not depend on the order: a `storage-full` result is classed
`pool_storage_full` from the outcome itself, and no repair covers that class, so
the runner does not spend the day re-discovering that nobody has deleted anything
yet.

Order matters elsewhere too: `Remove-Item` first, then a "force-fresh"
`WriteAllText` on `runner.stepHeartbeat`. If `Remove-Item` fails on
the heartbeat (locked file, AV mid-scan, anything), the watchdog
about to arm would read the stale mtime and kill the new inner
within one poll. The unconditional `WriteAllText` defends against
that -- the new inner overwrites it again immediately at startup, so
the force-touch is harmless when the wipe succeeded.

<a id="42f909ad-0028"></a>

## VM admission at cycle start

Two cycles on one VM set corrupt each other, so every entry point that starts
cycles -- the runner's inner, the project run through it, and
`Debug-TestSequence.ps1` (its orchestration and single-sequence paths alike) --
asks the same function before it touches the host: `Invoke-HostVMAdmission`.
Its answer has three states, because "could not look" is not "nothing there":

| State | Meaning | The entry point |
|---|---|---|
| `clear` | The inventory was read and nothing outside the service VMs is running. | Proceeds. |
| `occupied` | A VM outside the allowlist is running and did not stop. | Exits 1. |
| `unknown` | The inventory failed, no host driver is loaded, or some VM's state could not be determined, on every read. | Exits 2 (cannot run). |

A running guest is stopped first and the host read again: a guest left behind by
a cycle that died before its teardown is the common case, and refusing over it
strands the host, since the sweep that would remove it only runs once a cycle
starts. Stopping never deletes. The inventory is re-read up to three times, a few
seconds apart, because a hypervisor CLI that is merely slow answers the second
time and one that is wedged does not; a VM seen running ends the reads at once.

`unknown` refuses. Proceeding with a warning when the inventory cannot be read is
how a cycle ends up sharing a host it never looked at. The cost is one refused
cycle on a host whose hypervisor tooling is broken and says so; the failure pause then gives it time to recover or be fixed,
and the next loop asks again.

Every verdict, `clear` included, is written to `runtime/vm-admission.json`
(`state`, `reason`, `occupants`, `stoppedVms`, `probes`, `detail`, `hostPlatform`,
`observedUtc`) so a later verdict replaces an earlier refusal. `stoppedVms`
holds each guest the stop was issued to, as its hypervisor reported it just
before (`Get-VMPlatformState`: `{name, state, uptimeSeconds, createdUtc}`, plus
`reason` when the state could not be read), and is empty when nothing was
stopped. The cycle-start sweep's leftover-VM record takes a stopped guest's
state from there, because by the sweep a guest the hypervisor had running reads
as off. After a failed cycle the loop
reads the record when it is newer than the cycle's spawn and names the fault for
what it is: `status.json` carries `lastFailure.failureClass`
`vm_admission_unknown` or `vm_admission_occupied`, and `runnerStateReason` reads
"VM admission unknown (inventory-failed); inner exited 2" instead of a bare exit
code that points at the tests.

<a id="42f909ad-0022"></a>

## Host repair and the runner

A host repair -- `operate/lab/Invoke-HostRepair.ps1` run by hand, the
`POST /control/host-repair` route in [control-routes.md](control-routes.md), or
the automatic repair above -- repairs a stalled runner or hypervisor. While it
reclaims processes or restarts the hypervisor, no runner process may start a
cycle, pull, or sweep VMs; when it is done, it hands the host back to a runner
without an operator. Three mechanisms carry that: the runner gate, the handoff,
and the held-control barrier. The gate and handoff records live in
`Test.SingleInstance`, which the loop, the cycle worker and the inner all
consult; the barrier runs in the inner (`Test.InnerRunner`).

**Upgrade to 2026.11.23.** This release changed the name of host refresh to host repair.
It removed the old name from the route, headers, proof prefixes, private root, journal,
locks and handoff variables. Update all hosts and the pool control VM in one maintenance
period. Before the upgrade, make sure that no repair, update or start-cycle operation is
active.

The runner pulls the framework at each cycle. Before the release reaches the branch that
the hosts use, stop each runner or use `-NoGitPull`. Otherwise, a cycle can move the
private root while the old listener and controller still operate. A `migration-conflict`
can then make manual removal of `host-refresh` necessary.

On each host, stop the runner. Stop the status listener. Stop the host controller. On
Ubuntu KVM, use `sudo systemctl stop yuruna-host-controller`. If you kill the process or
reboot, the old controller starts again and locks the old directory.

Before the pull, make sure that `Start-HostAddressBeacon.ps1` stopped. It usually stops in
15 seconds or less after the host service stops. If a new service starts first, the beacon
continues to use the old code.

Pull the release. Start the runner again. The old controller and new runner use different
private roots and handoff files. Thus, **Update host** and repair operations cannot
install this change.

On Ubuntu KVM, run `framework/host/ubuntu.kvm/Enable-TestAutomation.ps1` again with sudo
in the same maintenance period, before a reboot. This sets the new private root in the
controller unit. The first runner start or this script moves `$HOME/.yuruna/host-refresh/`
to `$HOME/.yuruna/host-repair/`. The output shows `previous -> new` for each item.

If a different process holds a lock, the runner refuses to start and reports
`migration-pending` with the lock name. If the two directories exist, the runner refuses
to start, reports `migration-conflict` with the two paths and merges nothing. When all
processes that use the old code stop, keep `host-repair/`. Move the new copy of
`host-refresh/` to a different location. Set the secrets for remote repair again
([pool-admin.md](pool-admin.md#remote-host-repair)).

<a id="42f909ad-0023"></a>

### The runner gate

A hypervisor repair affects all runtime directories of the user. Thus, each user has one
gate record, `runner-gate.record`, under `$HOME/.yuruna/host-repair/`. Each writer takes
`runner-gate.lock`. The repair worker opens, closes and transfers the gate. The specified
runner writes once to complete the handoff. All other runner operations only read the
record.

The gate state is `open`, `closed`, `recovery-pending` or `handoff`. Damage, a newer
schema or a private directory that fails a safety check can prevent access to the record.
The runner treats an unreadable gate as closed. A gate does not expire. If the worker
stops unexpectedly, the runner reports the hold and gives the command
`operate/lab/Invoke-HostRepair.ps1 -Resume`.

The runner can resume an incomplete repair automatically only if the owner disappeared and
started before the current boot. This can occur after a power failure or a reboot during
repair. The first `Start-TestRunner.ps1` start of each boot runs `-Resume` once for the
request in a detached process. It still refuses to start the runner. The repair starts the
runner at handoff.

The file `boot-resume.json` beside the gate identifies the request and the boot. If the
operation fails, the next automatic attempt must wait until the next boot. The file
`boot-resume.err` contains the standard error output from the worker. If the owner stopped
during this boot or its start time is unknown, the operator must resume the repair. The
host controller keeps control of a gate that it closed for an update (see
[Host update and the runner's console](#host-update-and-the-runners-console)).

An orphaned gate -- its owner proven dead or recycled, with no live handoff
token -- still holds the runner, but not the observational host service:
both a refused `Start-TestRunner.ps1` start and the outer's failure-pause
re-ensure bring that service back for an orphaned gate, where a gate with a
live owner defers (its worker may be restarting the listener itself). Without
this, a dead worker's hold would also take down the dashboard that carries the
unresolved request's state and resume controls, leaving a remote operator
nothing but connection errors.

Six sites read it, each before anything it guards can change:

| Site | Process | Guards |
|---|---|---|
| Dispatch | loop | Spawning the cycle worker at all |
| Cycle start | cycle | The framework update, the pool-configuration sync and the first state transition |
| Before the wipe | cycle | The pre-spawn wipe and the inner spawn, which can be reached after the gate closed during the pull |
| Cycle start | inner | The per-cycle host-condition re-check and everything after it |
| Before the pull | inner | The auth vault, the status reset and the framework update |
| Before the cycle-start sweep | inner | `Remove-CycleStartOrphanVM` and everything after it |

A held dispatch or cycle returns the outcome `gate-held`. An inner held at
its own sites exits 0 and leaves `runner.gate-held.json` naming itself and
its parent; the cycle worker accepts that file only from its own inner during
this spawn, deletes it, and reports `gate-held` too, skipping every
cycle-end hook. An inner held before the cycle-start sweep has already opened
the cycle log, so it closes it as aborted and records the cycle as `skipped`
in the status history, which the fleet counters do not tally. `gate-held` is neither a pass nor a failure: no fault state,
no crash gating or streak, no failure pause, no failure notification, and no
completed cycle for the automatic decision to count. The loop holds for
`RunnerGateHoldSeconds` (sliced, so Ctrl+C still lands within seconds) and
dispatches again. It logs the hold to the console and `outer.log` once per
change of request, gate state or orphaned worker, and logs one line when the
gate releases. The host service re-ensure before a failure pause is skipped
while the gate holds, so the runner never restarts a service the repair is
restoring.

A normal `Start-TestRunner.ps1` start refuses while the gate holds -- it would
race the repair, which restarts the runner itself -- and so does the
single-instance banner (`Assert-NoOtherRunner`) of the other entry points.

<a id="42f909ad-0024"></a>

### Handoff and preflight

When the repair is done, the worker hands the host back through a handoff token
recorded in the gate: 32 hex characters, a purpose, the designated runner, and
an expiry measured on the boot clock (a reboot expires it). The purpose names
which runner receives it:

- **`new-outer`**: the worker restarts the runner itself -- see
  [A runner restarted by a handoff](#a-runner-restarted-by-a-handoff) -- and the
  new runner's first dispatch is the preflight chain.
- **`resident-outer`**: the runner that called an automatic repair was never
  stopped. The token comes back in the repair's result, and that runner's next
  dispatch is the preflight chain.

The gate admits only the preflight chain of the designated runner. A preflight
cycle skips the pull and the pool-configuration sync, wipes only the four files named
under [Pre-spawn cleanup ordering](#pre-spawn-cleanup-ordering), and carries the
token to its inner in the environment (`YURUNA_HANDOFF_PREFLIGHT`,
`YURUNA_HANDOFF_TOKEN`). The preflight inner is bounded (120 seconds)
and changes nothing: no git, no VM, no control sweep, no status document. It
probes the hypervisor from the final process ancestry -- the one that matters
for per-process permissions -- and writes a readiness acknowledgment,
`runner-handoff.<token>.ack.json` under `$HOME/.yuruna/host-repair/`, carrying
the three chain identities and the operator controls it found. An
acknowledgment is written only while the gate holds that token.

A `new-outer` preflight inner then parks, refreshing its step heartbeat, while
the worker verifies the acknowledgment against the live chain and completes the
handoff; it exits once the gate is released, the handoff revoked, or the token
expired. A
`resident-outer` preflight inner exits at once, because the runner that must
verify it is waiting on it: that runner checks the acknowledgment against the
cycle it spawned and completes the handoff itself, `released` when it verified
readiness and `recovery-pending` otherwise. Either way the cycle reports the
outcome `handoff-preflight`, which runs no cycle-end hook and never counts as a
completed cycle. A successful preflight arms the barrier below; a failed one
keeps the runner held, so no inner starts into the same fault.

A `resident-outer` token names that runner as the gate's owner, and the worker
that issued it has already exited, so nobody else would complete it. When the
token expires (or the host reboots) before the runner dispatched its preflight,
the runner completes the handoff `recovery-pending` itself and reports
readiness failed (`handoff-expired`) to the repair's request record. If this runner owns
the gate in that state or its preflight failed, the log gives the same instructions for
recovery. As for a worker that stopped unexpectedly, run
`operate/lab/Invoke-HostRepair.ps1 -Resume`.

<a id="42f909ad-0025"></a>

### Held-control barrier

A host repair preserves the operator's controls: `control.cycle-pause`,
`control.step-pause`, `control.pause`, a lab hold and its release, and
`control.cycle-restart` all survive it. The first ordinary cycle after a
handoff carries the barrier (`YURUNA_HANDOFF_BARRIER`, the request id), and its
inner stops right after host detection, before anything can touch a VM or the
host. While a pause flag exists it parks, refreshing its step heartbeat, until
the status page's resume removes the flag. A preserved lab hold goes to its
normal consumer, the lab-health gate, which re-probes, holds, honors a release,
and ends the cycle as a failure when the hold gives up. The barrier never
deletes a pause flag, and leaves `control.cycle-restart` for the inner's normal
startup consumer.

<a id="42f909ad-0026"></a>

### A runner restarted by a handoff

A repair that had to reclaim the runner restarts it from its launch record:
`runner-launch.<runtime key>.record` under `$HOME/.yuruna/host-repair/`,
written by `Start-TestRunner.ps1` after it wins its pidfile. The record holds
the six operator options with their resolved values (`-ConfigPath`,
`-NoGitPull`, `-NoHostService`, `-SkipPreCycleConfigCheck`, `-CycleDelaySeconds`,
`-LogLevel`), the working directory, the runtime directory and the forwarded
`YURUNA_*` environment. It is validated against the runner script's own
parameter metadata before any launch, so it never replays a command line. A
runner that could not write one says so at startup; a later repair then cannot
restart it and reports that the operator must start it. A runner whose last
exit was clean (Ctrl+C) is not restarted either. A runner still running from an
older checkout has no launch record, and a repair cannot hand the host back to
it: restart it once so it writes one.

The worker starts `Start-TestRunner.ps1 -HandoffResume -HandoffToken
<token>` detached, with the recorded options. Both parameters are internal and
travel together; neither reaches the inner or the launch record. A resumed
start:

- refuses when the token does not validate for this runtime, writing a failed
  acknowledgment the worker is waiting for;
- never takes over a runner: a live or unidentifiable `runner.pid` refuses the
  start, and only the exact runner generation proven dead is removed;
- only once it holds `runner.pid`, runs the startup recovery in
  preservation mode and resets the runner state, so a refused start never
  touches a live runner's state: pause flags, lab holds and the restart request
  stay for their normal consumers; `inner.pid` goes only when its process is
  proven gone; `runner.pid`, `server.pid` and `config-server.pid` are left
  alone; and `break-active.json` is archived only for the inner the repair
  reclaimed;
- never prompts: a host whose elevation check would ask for a password
  refuses the start, as an unattended start does;
- runs the preflight chain as its first dispatch, then the barrier cycle.

A startup refusal after the launch record is written -- `powershell-yaml`
missing, elevation, the pre-cycle configuration check -- marks the record as a clean exit, like
Ctrl+C, so a later repair does not restart the runner into the same refusal.
The worker watches the runner it launched: one that exits before
acknowledging ends the wait at once as a failed launch instead of holding the
repair until its deadline.

Host repair can identify the runner for this checkout from an absolute path or a symbolic
link to the checkout. It also accepts a path relative to the initial directory, as in
`pwsh operate/Start-TestRunner.ps1` or `./operate/Start-TestRunner.ps1`. If these methods
fail, it uses the process identity in the launch record.

**Stopping a resumed runner.** A restarted runner has no console: its stdout is
discarded, its stderr goes to `runner.<request id>.err` in the repair's private
directory (captures untouched for a week are pruned at the next restart, the
four newest always kept), and `outer.log` and the per-cycle logs remain the
durable record.
Ctrl+C cannot reach it, and the `operate/service/Stop-*` scripts stop services,
not the runner. To take it back into a terminal, start `operate/Start-TestRunner.ps1`
there as usual: the single-instance takeover stops the detached runner and its
whole process tree first.

To stop the detached runner, select **Pause after cycle**.
Wait for the host dashboard to show **Test paused** for the cycle.
Then stop the child processes before you stop the process in `runtime/runner.pid`.
At the next start, the runner uses the recovery procedure.

<a id="42f909ad-002b"></a>

## Host update and the runner's console

A host update brings the host's checkout to its upstream's newest commit and starts the
runner again on the new code, without an operator at the keyboard. It is asked for by
`POST /control/host-update` (the Diagnostics page's **Update host**, from the host itself or,
through pool control service, from another machine; see
[control-routes.md](control-routes.md#post-controlhost-update)) or by
`pwsh operate/lab/Invoke-HostUpdate.ps1` in the host's shell. Either way the request is one
queued row in the host-repair request journal under `$HOME/.yuruna/host-repair/`, of the
kind `host-update`; nothing is launched by the caller. The repair of the sections above
keeps its own rows, and every repair reader ignores host-update rows.

**The host controller** runs in a separate process. It continues to operate when the
runner and listener stop. On Ubuntu KVM, `Enable-TestAutomation.ps1` registers the system
unit `yuruna-host-controller.service`. The unit runs
`/bin/sh <private root>/host-controller/shim` (see the
[KVM host notes](../framework/host/ubuntu.kvm/README.md#the-host-controller)).

On Windows, the script registers the scheduled task **Yuruna Host Controller**. The task
starts each time the test account logs on and uses the highest privileges of that account.
It runs Windows PowerShell on `%ProgramData%\yuruna\host-controller\shim.ps1` (see the
[Windows host notes](../framework/host/windows.hyper-v/README.md#the-host-controller)).
Only Administrators can write to this controller folder. It contains the work folders
described below.

On macOS, `Enable-TestAutomation.ps1` deploys the shim and first snapshot without
registration (see the
[macOS host notes](../framework/host/macos.utm/README.md#the-host-controller)). A normal
start of `operate/Start-TestRunner.ps1` from a desktop terminal starts the shim if no
controller holds the lock. The shim runs in a separate detached session named
`yuruna-controller`.

A shim uses its initial file until the session ends. After deployment of a replacement,
Enable ends an idle controller session. If a controller has a claim or Enable cannot
identify the session, the session continues. The `session-restart-pending` record defers
the restart until a subsequent Enable run.

The shim starts `operate/lab/Start-HostUpdateController.ps1` from a private **snapshot**
under `host-controller/versions/<hash>/`. The snapshot contains `framework/automation/`,
`framework/runner/modules/` without tests, generated PowerShell catalogs, locale manifests
and the controller and step scripts. Its name uses the first 16 hexadecimal digits of a
hash of the files. The file `current` identifies the snapshot, the previous snapshot and
the checkout. The controller imports only from its snapshot. A pull cannot change the code
of an active update.

After exit 75 (new snapshot), the shim restarts the controller immediately. After exit 76
(a different controller holds the lock), it waits 30 seconds. On macOS, if the first
controller returns 76, its shim exits so that only one session keeps a shim. For other
exits, the delay starts at 10 seconds and doubles to a maximum of 60 seconds. After three
consecutive failures without an `ok` file, the shim puts the snapshot in `rejected` and
uses the previous snapshot.

Only the shim receives the signal to stop the unit. It sends the signal to the controller
and gives it 30 seconds. The runner, listener and console continue to operate. The Windows
shim uses the same rules. After exit 77, it also upgrades PowerShell 7 at the request of
the controller before a restart. A `stop` file in the controller folder causes the Windows
shim to stop only its controller and exit.

Only an attended run of `Enable-TestAutomation.ps1` replaces a deployed shim. After a
commit changes the shim, `Enable-TestAutomation.ps1 -NoOperatorPrompt` reports an
unverified shim (exit 2) until that attended run. Thus, the `enable` phase of a `full`
update ends with the remark `host_settings_unmet`.

Both shims reset the restart delay to ten seconds after a five-minute run.
If the current snapshot is unusable, the shim looks for the newest `ok`
marker under a snapshot that has not been rejected. The Windows shim waits
on the controller's process handle alone. Waiting for its descendants would
also wait for the listener and runner, which can run for weeks. On both
platforms a step already in progress can finish within its own time limit,
and the next controller resumes from the journal. On Windows the shim reads
`pwsh-upgrade.request`, allows the upgrade 1,200 seconds and writes
`pwsh-upgrade.result` before restarting the controller even if the upgrade failed.

One controller runs per host: it holds `host-controller.lock` for its whole life and exits
76 when another holds it. Every two seconds it looks for a queued host update, compares the
checkout with its snapshot and claims the oldest request under `host-operation.lock`; every
five minutes while idle it stages a snapshot of a checkout that changed and exits 75. It
publishes `runtime/host-controller.state.json` and `runtime/host-update.state.json` every
five seconds, waits included, so the page can tell a long wait from a dead controller. The
phases of the `restart` scope, and in between the three of the `full` scope:

| Phase | Bound | What it does | When it fails |
| --- | --- | --- | --- |
| `preflight` | 60 s | Refuses before anything changes: the private root's file system does not qualify for the locks, the home directory cannot be verified, a one-shot run holds the host, a VM is kept for diagnosis, on macOS the session cannot start a working runner (`session_unusable`: an SSH login, not the desktop session, or a privacy grant read as denied), the runner is to be started and its launch record or its sudoers rule is missing, or the scope is `full` and the host does not list it now. | `refused`, with the reason and its remedy |
| `drain` | `drainSeconds` | The controller closes the runner gate to prevent new cycles and pulls. It does 2 checks at an interval of 5 seconds. Each check must show the same condition. There is no active worker, or the runner gives a pause signal after VM cleanup. With `-Drain now`, the controller continues immediately. | The gate opens on `drain_timeout` or `refused` for a one-shot run or a diagnostic hold. |
| `stop_runner` | 120 s | Records once what the last phase will do (start the runner when it is running or its last exit was not clean), then stops the inner, the cycle worker and the resident, each by identity. | Gate opened; `stop_failed` |
| `update_source` | 300 s | The framework update a cycle runs, with the runner's recorded options and configuration; skipped under `-NoGitPull`. `expectCommit` is checked here. A checkout whose host-update protocol number changed gets a new snapshot, and the controller continues from it. | Restore; `failed_restored` |
| `install` (`full`) | 2400 s KVM and macOS, 3600 s Windows | The checkout's installer with `--unattended` (`-Unattended` on Windows, from an Administrator-only copy under `%ProgramData%\yuruna`); its result record, matched by request id and attempt, decides, and the remark tokens it records (macOS: `utm_upgrade_deferred`, `brew_update_failed`) become the update's remarks. On KVM and macOS a PowerShell it moved to a new version makes the controller stop the listener and start again on it. | Restore; `failed_restored` with the installer's reason |
| `upgrade_pwsh` (`full`, Windows) | 1200 s | When the install recorded a newer PowerShell 7: the listener is stopped and the shim runs the upgrade on exit 77. | The update goes on; remark `pwsh_upgrade_failed` |
| `enable` (`full`) | 300 s, 600 s on macOS | `Enable-TestAutomation.ps1 -SkipPoolStorage -NoOperatorPrompt`; exit 2 is a pass with the remark `host_settings_unmet`. | Restore; `failed_restored` |
| `start_listener` | 60 s | Starts the status listener again, replacing one that is wedged; skipped when the runner has no host service. | The update goes on; the listener is listed as debt |
| `start_runner` | 240 s | Starts the runner through the repair's resumed start, with the handoff token, in a console, and waits for its readiness acknowledgment, which opens the gate. | `recovering` |

For each phase except `drain`, the controller starts a detached child process with
`operate/lab/Invoke-HostUpdateStep.ps1 -Step <phase>`. The output and result file go in
`host-controller/work/<request id>/`. The journal records up to three starts per phase.
After a crash, unit stop or reboot, the controller uses the journal to continue. It skips
completed phases.

The controller waits for an active child process. It uses the command line to find a
process that has no journal entry yet. If a process completed while the controller was
unavailable, the controller uses its result. After a reboot, the controller starts the
listener first, for all phases.

Restore removes the temporary units and sudoers rule for the `full` scope. It then
restores the listener and starts the runner with the current checkout. If no runner must
start, it restores the gate.

On KVM, the `install` and `enable` phases run as root through a temporary sudoers rule in
`/etc/sudoers.d/yuruna-host-update`. After validation with `visudo -cf`, the step writes
the rule with the passwordless `tee` command of the runner. It confirms access with
`sudo -n -k true`. Root starts the temporary timer `yuruna-host-update-expire`. The timer
removes the rule two minutes after the phase limit. A controller failure cannot stop the
timer.

The work runs in the temporary unit `yuruna-host-update-<phase>-<attempt>`. The step,
restore and `-Release` use the passwordless `systemctl` command of the runner to stop the
unit. The host lists `full` when the commands in the runner manifest (`systemctl`, `tee`,
`rm`) work without a password. The controller tests these permissions at startup and at
10-minute intervals after a failure until the test passes.

macOS has no systemd or passwordless manifest. An attended run of
`Enable-TestAutomation.ps1` installs the permanent entry
`/etc/sudoers.d/yuruna-host-update-access`. The entry lets the test account run only
`/usr/bin/tee` and `/bin/rm -f` on the specified rule file as root. The rule expires two
minutes after the phase limit through
`<account> ALL=(ALL:ALL) NOTAFTER=<UTC time>Z NOPASSWD: ALL`.

The step validates the rule with `visudo -cf`, writes it through the entry with umask 0227
and confirms access with `sudo -n -k true`. It removes the rule with `sudo -n /bin/rm -f`.
The installer and `Enable-TestAutomation` run as child processes of the step under the
test account. They use closed standard input, `NONINTERACTIVE=1`, a `SUDO_ASKPASS` that
fails and Homebrew prefixes first on `PATH`. Output goes to
`work/<request id>/<phase>.<attempt>.work.log`.

At the time limit and always before rule removal, the step stops the process tree for the
phase. It finds the tree from the arguments of the installer or `Enable-TestAutomation`.
It stops processes of the test account by identity. For root processes, it uses
`sudo -n /bin/kill` while the rule still permits this command.

A macOS host lists `full` if the controller probe passes. The probe writes a file with
only a comment through the entry with `sudo -n -k` and then removes it. The controller
runs the probe at startup and at 10-minute intervals while it fails. It repeats the probe
immediately before a `full` claim, at most once per minute for the same request. A refused
request stays in the queue. Each read of the queue starts a new attempt.

The probe writes the rule file itself. Thus, it cannot run during a claimed update or when
an unreadable journal could hide a claim. In these conditions, the controller keeps the
last published status for `full`. Preflight reads the scopes from that status without
`sudo`. On Windows, if the installer enabled Hyper-V and the runner refuses to start, the
update ends as `reboot_required`.

In `recovering`, the controller tries the source update and the start again. It also tries
the listener if `start_listener` did not complete and no restore ran. It retries after 5,
10 and 15 minutes and then at 15-minute intervals. It releases `host-operation.lock`
between attempts. If the request specified no runner start, the update ends as
`updated_not_started`.

An update that takes control from a recovering update takes its stopped runner and closed
gate. The new request cannot expire before a claim. If the checkout protocol changed and
the controller cannot stage a new snapshot, it claims the request directly in
`recovering`.

To end the update, run `pwsh operate/lab/Invoke-HostUpdate.ps1 -Release <request id>`.
With an active controller, this command marks a recovering update for release. The
controller writes `released` in a few seconds. If the claimed update is outside recovery,
the command refuses release and gives the controller process ID.

Without a controller, the command takes the two locks. It refuses release while a child
process of the update is active or a Windows shim could still run a PowerShell upgrade. It
ends the temporary units for `full`, or the process tree of the installer or
`Enable-TestAutomation` on macOS. It removes the temporary sudoers rule and opens the
gate. It starts nothing and records `released` with the remaining work.

On macOS, release identifies the update's `Enable-TestAutomation` process by
the checkout it runs from. It accepts the controller's recorded checkout or
the runner's recorded checkout and uses its own checkout if neither was
recorded. It signals root members while the temporary sudoers rule is in force.
The rule is removed even if a member survives, and the request records the
surviving cleanup obligation.

**An ordinary runner start during a host update** refuses, as it does during a repair, and
does not launch the repair's boot resume for a gate the controller closed. The refusal
follows the controller lock: while a controller holds it, the line says the controller
continues the update and names the console to attach to; otherwise it says no controller
is running, that the system service starts one within seconds, and names the `-Release`
command.

**The macOS runner starts the controller.** On a normal start of
`operate/Start-TestRunner.ps1`, the runner sets the host identity and then tries to start
the controller. It does this before it reads the gate. A start with `-HandoffResume` skips
this step. The step writes one `Host controller:` line to the console and `outer.log`. The
result cannot stop the runner at this step.

The step does nothing if the controller root has no shim or `current` file. This occurs
before deployment by Enable or after removal by Disable. SSH logins and sessions outside
the desktop also prevent a start. The step starts nothing if the lock is held (`running`)
or unreadable. For a start, the host must have `tmux` or `screen`.

The step looks for `tmux` on `PATH`, then in `/opt/homebrew/bin` and `/usr/local/bin`. It
looks for `screen` on `PATH`, then in `/usr/bin`. An existing `yuruna-controller` session
indicates that the shim is between controller runs. The step does not start a second
session.

Otherwise, the step has 5 seconds to start a session with
`/bin/sh <private root>/host-controller/shim`. It removes all `YURUNA_*` variables except
the `YURUNA_SKIP_*` overrides from the initial environment. These overrides apply to the
controller and the runner that it starts. It also removes `TMUX`, `TMUX_PANE`, `STY` and
`WINDOW`. The step monitors the lock for 10 seconds. It reports `started` if a controller
took the lock or `not_held` otherwise.

To see the controller, use `tmux -L yuruna-controller attach -t yuruna-controller`
(`Ctrl+B`, then `D`) or `screen -r yuruna-controller` (`Ctrl+A`, then `D`). This session
is independent of the runner. Ctrl+C in the runner terminal and the `stop_runner`
operation cannot stop it. A logout or host restart ends it. It starts again only at the
next normal runner start.

If an update holds the gate, the runner refuses to start after it starts the controller.
The controller then continues the update. If the gate check cannot confirm the lock, the
refusal message depends on the step result. For results other than `running` and
`started`, it repeats the step output and gives two options. Start the runner from a
desktop terminal or use `-Release` for the update.

After `running` or `started`, a free or missing lock indicates a short interval between
controller runs. After this interval, the shim restarts the controller. The refusal
message gives only the `-Release` option. If the lock is unreadable, the controller status
is unknown and the message gives the two options. Without a controller, `-Release` holds
the controller lock. A runner start during that interval cannot start a controller.

<a id="42f909ad-002c"></a>

### The runner's console

A runner a host update starts runs in a console an operator can open, so its output can be
watched and Ctrl+C stops it as it stops a runner started by hand. On KVM and macOS the start
step creates a detached `tmux` session on the socket `runner-console.sock` in the controller
root (on macOS another session than the controller's `yuruna-controller`, and never the
terminal the operator started the first runner from), without the account's `tmux`
configuration, named `runner-<request id>-<attempt>`, so a name is never reused. The pane runs the resident itself through `/usr/bin/env` with the
recorded environment, minus the names a pane must never inherit: the relaunch markers
`YURUNA_SG_RELAUNCH` and `YURUNA_RUNNER_RELAUNCH`, which would skip the libvirt group re-exec
and the inner's single-instance check; the handoff transport (`YURUNA_HANDOFF_TOKEN`,
`YURUNA_HANDOFF_PREFLIGHT`, `YURUNA_HANDOFF_BARRIER`, `YURUNA_CYCLE_GENERATION`), which belongs
to one spawn of the resident; `STY`, which the tmux server copies from a screen session the
launcher runs in (on macOS the host controller's own), so a `screen` command run in the console
without `-S` would act on that session (`screen -X quit` would end the host controller); and
`TMUX_PANE`, so no runner code targets the pane implicitly. `TMUX` stays, so the runner records
that it runs in tmux, and every session record checks `TMUX` before `STY`. The session's output is copied to
`work/<request id>/console.<attempt>.log` until the readiness acknowledgment. As the test
account, from any shell on the host, SSH included:

```
tmux -S ~/.yuruna/host-repair/host-controller/runner-console.sock attach
```

`Ctrl+B`, then `D`, leaves the runner running. On Windows the runner gets a console window
of its own instead, on the desktop of the test account, started by the launcher's
intermediate process with nothing redirected and not hidden: open it at the machine or over
a remote desktop connection to that session; closing the window ends the runner as a
killed session does. Before the start the step reads `PATH` again from the registry, so a
tool installed earlier in the same update is found. `tmux` is looked for on `PATH`, then at
`/opt/homebrew/bin/tmux` and `/usr/local/bin/tmux`, where Homebrew puts it on macOS. A host
without `tmux`, a socket path too long
for a socket, or a session that `tmux` confirms it did not create starts the runner as the
repair does, without a console, and the update carries the remark
`runner_console_unavailable`; a missing console never fails an update. When `tmux` fails
and cannot say whether the session exists, the attempt fails as `console_state_unknown`, and
the next attempt first stops any resident it finds. The repair's own start never uses a
console.

| Ctrl+C in the console | Effect |
| --- | --- |
| After the acknowledgment, or between updates | The runner stops in an orderly way and marks its launch record a clean exit; nothing starts it again. The next host update starts no runner and ends `updated_not_started`. |
| On the resident while an update waits for its cycle | No resident is alive, so the drain is done; the update ends `updated_not_started`. |
| In `start_runner`, before the acknowledgment | A failed start, whoever ended it: the update is `recovering`, and the controller starts the runner again after its backoff. Press Ctrl+C again once the preflight is ready, or release the update. |
| The session is killed instead | A lost runner: the next host update starts one. |

<a id="42f909ad-0010"></a>

## Why the cycle call must not capture the inner runner's stdout

The cycle worker now starts the inner through `Diagnostics.ProcessStartInfo`
and `Diagnostics.Process.Start`, with native stdout attached to the console,
and waits on that process with `WaitForExit()`. Capturing the cycle function's
typed result therefore does not put the inner's stdout in a PowerShell
success-stream pipe.

The earlier call-operator launch let the enclosing function's success stream
determine the inner's stdout: capture the result anywhere up the chain -- assign
it, pipe it, or wrap the caller in `$(...)` -- and PowerShell created an anonymous
pipe and read it to EOF.

With that launch, EOF rather than the inner's exit released the cycle. The
inner's host-service descendant inherited a duplicate of the write end and
held it for its unbounded lifetime, so the cycle never returned: the inner
logged that it was about to exit with code 0, and the outer's "back in control"
line never followed. One cycle passed and the runner started no more, without
reporting an error. This was observed on a live Hyper-V host with the cycle
process blocked 44 minutes past a passing cycle, released within a second of
killing the host service.

This is a Windows-only exposure. The POSIX branch of `Start-HostService.ps1`
detaches through `bash -c "... </dev/null >/dev/null 2>err &"`, whose
redirections replace the descriptors outright, so nothing crosses the exec and
no Linux or macOS host in the pool can reach the condition.

A regression test rebuilds the cycle -> inner -> host-service topology in a
temporary directory and asserts that the cycle worker returns once the inner
exits, so a future refactor that captures the stream fails a suite instead of a
lab.

<a id="42f909ad-0027"></a>

<a id="a-cycle-is-scored-from-its-outcome-record"></a>

## Scoring a cycle from its cycle outcome record

The cycle worker reports through `runtime/runner.cycle.outcome.json`, a small
JSON object with an `outcome` name, an integer `exitCode` and the
`cycleGeneration` the loop issued, plus, when the cycle knows them, a
`failureClass` and a redacted `detail` that never decide validity. The record is
required: the loop counts a
cycle as a pass only when a record exists, parses, carries both fields, and
names the generation of the cycle it just ran. An exit code of 0 is not
evidence, because a process can exit 0 having failed to say anything, and
reading an absent file as `completed` turns every failure to record into a
green host.

Anything else is the outcome `outcome-unrecorded`, with the reason on the
result: `missing` (no file), `malformed` (not a JSON object, or a field absent
or of the wrong kind) or `stale-generation` (another cycle's record, or one with
no stamp). It is an infrastructure fault of the runner on that host, not a test
verdict, so it takes the failure branch: the state machine goes to `fault`,
`status.json` carries `lastFailure.failureClass` `outcome_unrecorded` (unless the
inner left a classified failure of its own, which wins) with the reason in
`runnerStateReason`, and the failure pause applies. The automatic repair
shortcut can end that pause early only for a failure the inner itself
classified; the unrecorded outcome alone gives it nothing to match. A non-zero
child exit code is kept as the exit code (a failure stays a failure whether or
not it was recorded); a clean one is replaced by 70, so nothing downstream reads
the cycle as a success. A rejected record is kept as
`runtime/runner.cycle.outcome.rejected.json` for diagnosis.

A child that dies within seconds of its spawn, with a non-zero exit and no
record, remains `cycle-aborted`: it never ran a cycle, and the loop holds briefly
and retries instead of pausing.

The hold after an attempt that produced no verdict -- `pull-error`,
`spawn-failed` or `cycle-aborted` -- starts at its base (30 seconds) and doubles
for each such attempt in a row, up to 15 minutes; the first cycle that runs to
a verdict ends the streak. A cycle worker that could not be started is
published as a runner fault (`cycle_spawn_failed`, stage `CycleSpawn`), the
same way a failed framework update already is, so the pool sees a host that
cannot start its cycles.

`status.json` holds only the current `runnerFault`, so each fault the runner
publishes is also queued once per attempt generation as a `runner_fault` event
with the same fields; the fault and the pause that republishes it are one
event. A fault published without an attempt generation (an escape from the
outer runner, a diagnostic hold) is an event each time. The next cycle writes it
into its stream, which reaches the pool's event log. A runner keeps the code it
started with, so one started before runners queued these events never queues
them; the cycle worker, which loads the current code each cycle, also queues from
`runtime/runner-attempts/index.json` each failed attempt that finished after
the newest passing attempt and that no `runner_fault` carried yet, marking it
with `runner-fault.queued` beside its record. A fault the runner queued itself
gets the marker and no second event, and a failure before the newest passing
attempt is not sent late: its line would be more than an hour behind the
stream, which Loki refuses. A fault without an attempt generation has no record
there, so only a runner that queues it sends it.
`runtime/runner-attempts/index.json` lists the latest 20 attempts in
`attempts` and, in `olderFailures`, up to 30 older failed attempts that a later
attempt passed after, with their evidence: on a host that recovers, the
passing cycles after a failure would otherwise retire it within hours.

The cycle worker writes the record through `Publish-CycleOutcomeRecord`, which
reads it back through the same validator (`Read-CycleOutcomeRecord`, both in
[`Test.RecoveryContract`](../framework/runner/modules/Test.RecoveryContract.psm1)) before it
lets the process exit cleanly. When the write or the read-back fails, the process exits 70, not 0.
A cycle that returned without publishing any result is recorded as
`no-cycle-result` with a failing exit code instead of defaulting to a clean
completion, and the fault it raises carries the same `outcome_unrecorded` class
and says the cycle returned no result.

<a id="42f909ad-0029"></a>

## Recovery after a failed cycle

After every dispatch the loop records the cycle's typed result in
`runtime/recovery.result.json` (the fields are in the
[failure schema](failure-schema.md#recovery-result-and-ledger)). It is built from the
dispatch outcome, the outcome record, `last_failure.json` and `vm-admission.json`;
the outcomes that say no cycle ran to a conclusion (`drain`, `gate-held`,
`handoff-preflight`, `paused`, `shutdown`) produce none. A `passed` result appends a
`resolved` line to the recovery ledger, which re-arms every repair budget.

Bounded repairs run at three points, all gated by `cycle.automaticRepair.enabled`
(default off; with it off the result says `advised` and nothing is written to the
ledger):

1. **A failed framework update** (`pull-error`), before the short hold. The pull runs in
   the cycle worker, so its redacted failure text reaches the loop through the
   outcome record's `detail`; a stale `.git/index.lock` is the case this serves.
2. **The failure branch**, after the fault accounting, the host-repair decision and
   the host service check, and before the pause. A repair that applied replaces the
   pause: the state machine goes `fault -> idle`, `outer.log` names the repair, and the
   next cycle is its proof.
3. **Inside the pause**, as the automatic repair trigger above: the early end for a
   transient class, which waits for its doubling hold and is decided once per pause;
   and, for a host condition that clears on its own (`hypervisor_unresponsive`,
   `host_network_degraded`, `pool_storage_full`), the probe that
   `Test.RecoveryProbe` registers for the class. The pause runs the probe at most once per
   interval in a temporary process. The script
   `framework/runner/modules/Invoke-RecoveryProbe.ps1` loads the host driver and the
   checks that identify the failure class. The resident process never loads them. If the
   condition clears, the probe ends the pause through `end_failure_pause_on_probe`.
   Otherwise, it writes nothing to the ledger.

The pool's `automaticRepair` override reaches these decisions too: the cycle
process resolves the pool's `cycle` block and records it in the cycle's
outcome record (`poolCycleSettings`), and the resident reads it from there, because
the resident never syncs the pool configuration itself.

A cycle that failed nothing but skipped a planned guest (a quarantined one) is
degraded, not a pass. The inner exits 75 (`Get-DegradedCycleExitCode`, from
sysexits `EX_TEMPFAIL`), the recovery result says `degraded`, and the cycle
summary line reads `DEGRADED (n of m guests skipped)`. It raises no fault and
takes no failure pause, but it has none of a pass's effects: it re-arms no
repair budget, ends no failure streak, counts toward no alert re-arm and gives
the automatic host repair no success, because the skipped guest proves
nothing. The status page and the history row still show the guests that ran as
passing and the skipped guest as `skipped`.

The ledger decides every time, so a restart between two identical failures changes
nothing. What each repair does, and the ledger's rules, are in the
[failure schema](failure-schema.md#the-repairs). `Debug-TestSequence` and
`Invoke-ProjectCycle` never run repairs: an operator-driven run should not change the
machine behind the operator's back, so their results are `advised` or `none`.

<a id="42f909ad-002a"></a>

<a id="when-the-resident-runner-itself-is-the-problem"></a>

## When the outer runner itself is the problem

Three faults sit above everything the cycle worker can repair, because each one
stops the cycle worker from running or from being bounded. The outer runner
handles them itself, with the code it loaded when it started.

- **An exception escapes the loop.** `Start-TestRunner.ps1` runs the loop under
  `Invoke-RunnerOuterSupervisor`. An exception that escapes, for example a
  `test.config.yml` saved half-edited while the failure pause polls the
  configured sources, is written to `outer.log` with its type and script line,
  published to `status.json` as a `runnerFault` (`script_error`), and counted
  toward the crash alert. The loop is entered again after a hold that starts at
  30 seconds and doubles with each repeat within an hour, up to 15 minutes. A
  cycle worker the escaped loop left running is stopped first, and the cycle
  counter continues, so no cycle generation is issued twice. The two source polls
  of the failure pause never throw: an unreadable configuration is a logged
  "no answer". Ctrl+C and a shutdown request still end the runner.
- **The framework cannot start its own cycle worker.** The framework update runs
  inside the cycle worker, after that process imports the framework, so a
  commit that breaks the import also stops every pull that would bring the fix.
  `runtime/runner.framework-health.json` keeps the last commit whose cycle
  process produced a valid outcome record, and a streak of dispatches at the
  current commit that ended without one (`cycle-aborted`, or
  `outcome-unrecorded` with no record behind it). From the second such dispatch
  the resident pulls the framework itself, logs the result (`updated`,
  `unchanged` or `failed`), and for `cycle-aborted`, which skips the failure
  pause, publishes the fault and counts it toward the alert. The hold after a
  repeated abort doubles to at most 15 minutes. A runner started with
  `-NoGitPull` does not pull.
- **A cycle has no bound.** The step watchdog is armed inside the cycle worker
  and stands down when it cannot prove the inner runner's identity, leaving
  `runtime/runner.watchdog.lapsed` with the step and preamble bounds it would
  have applied. The resident notices that file while it waits, says so at once,
  and takes over the watchdog's job with those bounds: the preamble bound while
  `runner.phase` exists, the step bound after, measured from the last change it
  saw in `runner.stepHeartbeat` on a monotonic clock. When a bound runs out it
  writes `runtime/runner.watchdog-kill.json` with the class the watchdog would
  have used (`wait_timeout`, or `preamble_stall` with the phase), stops the
  cycle worker and every descendant, and reports the outcome as unrecorded
  with reason `resident-watchdog`; the recovery result is `aborted` with that
  class and stage `ResidentWatchdog`. The status page shows a cycle running
  without its step watchdog, or one whose heartbeat is past its bound, with an
  amber banner instead of "Test in progress".
  Every cycle is also bounded by `cycle.maxCycleSeconds` (default 21600, 0
  disables), enforced by the resident on the cycle worker it spawned and
  measured on a monotonic clock. Only working time counts: while a step pause,
  a cycle pause, a lab hold or a breakpoint is in place the clock stops, so a
  cycle an operator held is not stopped soon after it resumes. Once the cycle
  publishes its plan in `status.json`, the ceiling rises to two step timeouts
  for each planned run when that is more than the configured value; the
  default is three runs at the template's one-hour step timeout. At the
  ceiling the resident writes `runtime/runner.watchdog-kill.json` with
  `failureClass: cycle_killed` and stops the cycle worker and every
  descendant, so a wedged capture, OCR engine or ssh below the inner runner
  goes too. The recovery result for that cycle is `aborted`
  (`cycle_killed`, stage `CycleCeiling`).

The resident keeps the modules it imported when it started until it exits: a
host pull changes what each later cycle worker loads, but never the resident's
own handling of these faults, of the failure pause and of the repairs. So the
runner publishes, as it starts and once its startup refusals are behind it, the
framework commit it started on and the moment it started, as `runnerResident`
(`commitSha`, `startedAtUtc`) in `status.json`. Every cycle start carries the
field forward, and only the next runner start changes it. The status page
shows it in the "Runner attempt failures" section, and `/control/host-facts`
relays it (`runnerCommitSha`, `runnerStartedAtUtc`) to the pool Hosts page's
Runner column. For a runner started before the report existed, the status page
says it has not reported, and the column shows `--` with that reason as its
title. It is a report, not a gate: a runner whose commit is older than its
host's checkout keeps running, and a restart is what brings it the newer code.

<a id="42f909ad-0011"></a>

## Watchdog and heartbeat protocol

The test runner survives indefinitely under sustained guest, network,
and host-OS failures because every long-running activity emits a
heartbeat that an out-of-process watchdog reads. When the heartbeat
goes stale, the watchdog kills the wedged process and the outer
runner respawns the inner from a clean state.

<a id="42f909ad-0012"></a>

### Layout under `$YURUNA_RUNTIME_DIR`

| File                     | Writer                  | Reader                | Purpose |
|--------------------------|-------------------------|-----------------------|---------|
| `runner.pid`             | outer runner            | next outer + host service | Single-instance check; PID of the outer runner. |
| `runner.start`           | outer runner            | next outer + host service | StartTime sidecar -- used to confirm a recovered PID belongs to a still-live outer (forgery-resistant: PID reuse has a different StartTime). |
| `inner.pid`              | inner runner per cycle  | step watchdog        | PID of the current inner cycle. Wiped by the outer before each spawn. |
| `runner.heartbeat`       | C# `System.Threading.Timer` inside inner | (legacy) | Process heartbeat. Keeps ticking even when the runspace is wedged inside a non-terminating OCR / SSH loop -- therefore **NOT a safe signal for "the cycle is making progress."** |
| `runner.stepHeartbeat`   | `Write-RunnerStepHeartbeat`, from the runspace as work completes | step watchdog | Step heartbeat used to detect a stalled step. Its one writer counts failed writes and reports them, at most once a minute, as a warning and in `runner.stepHeartbeat.errors.log`. |
| `runner.phase`           | inner runner during its preamble | step watchdog | Runner startup marker. Its presence means the inner runner has not reached its first step, which selects the tighter preamble bound. |
| `runner.watchdog.lapsed` | step watchdog          | outer runner, cycle worker, host service | Durable sentinel written when the watchdog gives up before arming, ending in the bounds it would have applied (`[stepSeconds=N preambleSeconds=M]`). The resident guards the cycle with those bounds while it runs, the status page shows the cycle as unguarded, and the cycle worker reports it and removes the file once the inner returns. |
| `inner.start`            | inner runner per cycle  | host repair, startup recovery | StartTime sidecar of `inner.pid`, written before it. Wiped with `inner.pid` before each spawn. |
| `runner.cycle.json`      | outer runner            | host repair, inner (preflight) | PID, start time, cycle number and generation of the running cycle worker, plus the outer's own identity; removed once the cycle exits. Lets a repair identify the whole runner chain. |
| `runner.gate-held.json` | inner runner         | cycle worker         | Written when the inner stops at one of its runner gate sites, naming itself and its parent. Consumed by the cycle worker that spawned it. |
| `runner.repair-evidence.json` | inner runner (service-VM restore) | outer runner | Hypervisor evidence for the automatic repair decision, stamped with the cycle generation. Read and consumed by the outer after every dispatch. |
| `outer.log`              | outer + inner           | postmortem, host service | Append-only runner milestone log. Survives a `conhost` output wedge. |
| `cycle-events.pending.json` | outer runner (startup recovery, runner faults); inner runner (an orchestration cycle's leftover-VM record) | next cycle's `Start-LogFile` | Events raised while no cycle is open, written into the next cycle's `cycle.events.ndjson` ahead of `cycle_start`. See [queued events](definition.md#42fa6f45-0030). |

<a id="42f909ad-0013"></a>

### Why two heartbeats

`runner.heartbeat` is written by a `Yuruna.HeartbeatWriter`
`System.Threading.Timer` callback that fires on a thread pool thread.
This is robust to PowerShell pipeline blocks -- which makes it useful
as "the inner runner exists at all," but **blind to in-runspace
hangs**.
The thread pool keeps updating the heartbeat even if a sequence step
spins forever in an OCR loop.

`runner.stepHeartbeat` is touched from the runspace itself: at the top
of every step iteration inside `Invoke-Sequence`, and inside the waits
that make progress on their own clock -- each finished `Wait-ForText`
poll, each `Wait-VMStopped` probe, and the breakpoint, which also has a
bound (the step's `timeoutSeconds`, else `YURUNA_BREAK_MAX_SECONDS`, else
`cycle.stepTimeoutSeconds`, 2700 s without one) and ends as a
graceful timeout instead of a watchdog kill. A wedged step stops touching
it. The watchdog reads this file's mtime and kills the
inner when its age exceeds the bound in force -- once the sequence is
running, `cycle.stepTimeoutSeconds` (2700-second fallback; 3600 in the
shipped template).

During image acquisition the inner runner renews the step heartbeat only
when the agent or host reports more bytes than previously observed for
that image and transfer phase. Repeated polls, a retry replaying the same
bytes and phase changes alone cannot keep the step alive. The read
timeout and the overall acquisition deadline still apply.

The cycle transcript records `[image]` lines for resolution, agent activity,
transfer and verification. Inspect `runtime/runner.image-progress.json`
during the operation for the latest phase, elapsed seconds, byte counts,
bytes per second, retry count and last progress time in UTC. A watchdog
timeout includes the guest, image, phase, byte counts and retries when the
snapshot matches the current inner process and cycle attempt.

<a id="42f909ad-0014"></a>

<a id="watchdog-job"></a>

### Step watchdog

The outer's watchdog is a `Start-Job` (own pwsh) -- heavier than an
in-runspace timer but independent of the outer's pipeline, which is
blocked waiting for the inner runner; any
in-runspace monitor (`Register-ObjectEvent`, ThreadJob) cannot pump
during that wait. The Start-Job child fires reliably even when the
outer is completely wedged on the spawn.

The watchdog:

1. Waits up to 180 s for `inner.pid` to appear. The cycle worker writes
   `inner.start` and `inner.pid` itself the moment it starts the inner, so
   the identity is there before the inner has loaded a module; the inner
   rewrites the same values. The wait covers a cycle worker that could
   not write them. If the file never appears it reports the lapse and
   exits without action, preferable to picking a PID blindly.
2. Reads `inner.pid` and captures the process's `StartTime` alongside it.
   That pair is the armed identity: a PID alone can be reused mid-cycle,
   and killing the wrong process is worse than a missed kill.
3. Every `WatchdogPollSeconds` (default 30 s) checks both:
   - The armed identity still holds. A negative reading is confirmed
     across three spaced probes before disarming, because `Get-Process`
     fails transiently on a loaded host and acting on one false reading
     would disable hang protection for the rest of the cycle.
   - `runner.stepHeartbeat` changed within the bound in force. Its age is
     the heartbeat's UTC age when the job first saw it plus time on a
     monotonic clock since it last changed: an age taken in local time
     moves by an hour at a daylight-saving change, which would kill healthy
     inners each spring. With no heartbeat file yet, age is measured from
     arm time, so an inner wedged before its first step write is still
     detected.
4. On a stale heartbeat: re-verifies the identity, appends a `[watchdog]`
   line to `outer.log` with the observed age and bound, then kills the
   inner **and its descendants** -- a wedged step usually has live
   children (console capture, OCR, ssh) that would otherwise orphan,
   keep handles open, and confuse the next cycle's process discovery.

Every early exit above also writes `runner.watchdog.lapsed`, ending in the
step and preamble bounds the watchdog would have applied. The cycle worker
waits for the inner runner while the watchdog gives up, but the resident
runner is not: it reads the sentinel while the cycle runs and applies those
bounds to `runner.stepHeartbeat` itself, so a cycle the watchdog cannot guard
still stops when its heartbeat does. The bounds ride in the sentinel because
the pool's `cycle` overrides that shape them are resolved only in the
cycle worker. See [When the outer runner itself is the
problem](#42f909ad-002a).

<a id="42f909ad-0015"></a>

### Two bounds: preamble and step

`runner.phase` selects which bound applies, and the watchdog re-reads it
every poll rather than caching it -- the inner clears the marker the moment a
legitimately long stretch begins, and a cached "still in preamble" would kill
it mid-download.

| `runner.phase` | Bound | Why |
|---|---|---|
| Present | `cycle.preambleTimeoutSeconds` (default 600) | The inner is still in bootstrap, host detection, the caching proxy gate, host-service start. None of that is legitimately slow. |
| Absent | `cycle.stepTimeoutSeconds` (2700-second fallback; 3600 in the shipped template) | Either the inner cleared it for a legitimately long stretch (the weekly base-image download) or the sequence has taken over. |

The inner *seeds* `runner.stepHeartbeat` at startup, so without the tighter
bound the preamble is nominally guarded but effectively unguarded: a preamble
stall -- the motivating case being a bare `sudo` prompting on the inherited
terminal with nobody present -- burns the full step budget while the dashboard
still shows the previous cycle's green. Absence of the marker restores plain
step-timeout behavior, so the looser bound is always the failure direction.
A preamble bound at or above the step bound, or a nonpositive one, collapses
to "no tighter bound"; that is the documented escape hatch for a host whose
preamble is genuinely slow.

<a id="42f909ad-0016"></a>

### Detecting a watchdog kill after the fact

Read `runtime/runner.watchdog-kill.json` and `runtime/outer.log`.
The stop record gives the cycle generation, the process ID and the time limit.
If the cycle and process identifiers agree, the record also identifies the active sequence, step, action, and VM.
See [Failure records](failure-schema.md#42820e91-000b).

After the inner runner stops, the runner can remove the temporary VM for that cycle.
The cycle status must identify one active guest and show that the runner made the VM.
The runner keeps managed snapshots.
If you set `cycle.stopOnFailure` to `true`, the runner keeps the VM for diagnostics.
The `vmCleanup` entry in `runtime/outer.log` gives the result.

<a id="42f909ad-0017"></a>

<a id="tuning-testcyclesteptimeoutseconds"></a>

### Tuning `cycle.stepTimeoutSeconds`

The shipped `config/template/test.config.yml.template` sets 3600 seconds (60 minutes);
the runner falls back to 2700 (45 minutes) when no valid override is configured.
It and `cycle.preambleTimeoutSeconds` are both
re-read on every cycle's spawn, so an operator can edit `test.config.yml`
between cycles without restarting the outer, and a pool can tighten either
one fleet-wide through its `config.cycle` override without editing each
host. Tightening helps on hosts where genuine slow steps complete
under, say, 1200; loosening protects against a known-slow first-run
image-build step.

While an edit leaves `test.config.yml` unparsable -- a save caught half
written, a typo in the YAML -- every resident decision (these timeouts, the
cycle ceiling, automatic recovery and its budget, the automatic repair
threshold, the pool-storage checks) keeps the last configuration that parsed,
and the runner warns once per broken content (`Read-TestConfig
-LastGoodOnError`). Without the fallback, a broken file would read as no configuration,
and the decisions would fall back to their defaults, automatic recovery off among
them. The next cycle's own configuration gate still refuses to start on a file
that does not parse.

<a id="42f909ad-0018"></a>

### Module: Test.RunnerWatchdog

[`framework/runner/modules/Test.RunnerWatchdog.psm1`](../framework/runner/modules/Test.RunnerWatchdog.psm1)
holds the arm/teardown pair the cycle calls, plus the shared
armed-identity predicate. A separate module lets unit tests simulate a heartbeat failure
without an inner runner. A test can call `Start-Watchdog`, write a stale
`runner.stepHeartbeat` and confirm that the watchdog stops the process. The test does not
start [`operate/Start-TestRunner.ps1`](../operate/Start-TestRunner.ps1). The
`Export-ModuleMember` block and the help in the module list the exports and their
parameters.

Each cycle starts a watchdog for each new process. The `finally` block stops the watchdog
when the cycle ends, the process fails to start or an exception occurs.

`Start-Watchdog` returns a `System.Management.Automation.Job` whose
own child pwsh runs the polling script block. `Stop-Watchdog` is
safe with `$null` and safe after the watchdog has already exited
(both `Stop-Job` and `Remove-Job` are `SilentlyContinue`).

The identity predicate is exported as *source text* and rebuilt inside the
job, because a `Start-Job` child is a separate process that cannot see this
module's functions. The tests and the live watchdog therefore exercise one
definition rather than two that can drift apart.

<a id="42f909ad-0019"></a>

#### `$using:` scope discipline

The script block passed to `Start-Job` reads its inputs -- the runtime dir,
both timeout bounds, the poll cadence and the identity-predicate source --
via `$using:` rather than
`-ArgumentList`. The `$using:` form pulls each variable straight from
the enclosing function's scope at job-dispatch time -- cleaner than
threading them through a positional argument list, and dodges a
PSScriptAnalyzer false positive on
`PSUseUsingScopeModifierInNewRunspaces` when the script block has its
own `param()` declaration.

The function carries an explicit
`[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'PollSeconds')]`
because PSSA's static analyzer does not follow `$using:` references
back to the enclosing function's param block.

<a id="42f909ad-001a"></a>

## Runner state machine

The outer test runner's lifecycle is an explicit six-state machine in
[`framework/runner/modules/Test.RunnerState.psm1`](../framework/runner/modules/Test.RunnerState.psm1).
Every transition writes `$YURUNA_RUNTIME_DIR/runner.state.json`
atomically and emits a `runner_state_transition` NDJSON event so a
dashboard or off-host consumer can follow the runner without
reconstructing what it is doing from heartbeat mtimes and pidfile
presence.

Without it, a watchdog or dashboard has to guess: "if `inner.pid`
exists and `runner.stepHeartbeat` is fresh then a cycle is running,
unless the inner just exited and we're between cycles, unless..." The
explicit machine gives the lifecycle a single observable shape.

<a id="42f909ad-001b"></a>

### States

| State | Meaning |
|---|---|
| `idle` | The runner is alive and ready for the next cycle. |
| `cycle-start` | A new cycle is starting; pre-spawn work (framework update, cleanup) is in flight. |
| `in-cycle` | The inner runner is executing sequence steps. |
| `cycle-end` | The outer is closing an attempt after exit 0, a completed degraded cycle (75), an inner-side runner-gate hold, or handoff preflight. |
| `fault` | The outer is handling a failed or unrecorded cycle attempt. |
| `paused` | The failure pause is waiting for a new commit, a config edit, or the cap. |

<a id="42f909ad-001c"></a>

### Valid transitions

```
idle         -> cycle-start, fault   (fault when startup recovery sees a stale prior state)
cycle-start  -> in-cycle, fault, paused
in-cycle     -> cycle-end, fault
cycle-end    -> idle
fault        -> paused, idle
paused       -> idle, cycle-start
```

The `cycle-start <-> paused` pair is the healthy pool-hold loop: when a
pulled pool configuration has `configuredState=paused`, a started cycle moves to
`paused`, and each ~30s configuration re-poll re-enters `cycle-start`.

The validator never rejects -- an unrecognized pair logs a
`Write-Warning` and writes the new state anyway. Same contract as the
event-schema validator: catch drift loudly, never lose telemetry.

<a id="42f909ad-001d"></a>

### Public surface

Two functions carry the lifecycle: `Initialize-RunnerState` at outer startup
and `Set-RunnerState` at every cycle boundary. The rest of the module's
exports are readers -- the canonical state names, the on-disk path, the
current state, and the transition predicate -- for the capability matrix, the
dashboard and the tests. The list is the module's `Export-ModuleMember` block
in [`Test.RunnerState.psm1`](../framework/runner/modules/Test.RunnerState.psm1).

<a id="42f909ad-001e"></a>

### Files on disk

| File | Writer | Reader | Purpose |
|---|---|---|---|
| `runner.state.json` | `Set-RunnerState` (atomic) | Host service, next outer's `Initialize-RunnerState`, postmortem | Current state and when it was entered, the writing runner's runID and PID, the last 20 transitions, and the most recent cycle's start/number carried forward so a single read has the cycle context without joining to the manifest. |
| NDJSON event stream | `Set-RunnerState` via [`Test.Log`](../framework/runner/modules/Test.Log.psm1) | Off-host log shipper | One `runner_state_transition` event per transition, carrying `fromState`, `toState` and the free-text `reason` verbatim so a consumer can pivot on it without joining back to the cycle context. Boot-recovery transitions add `synthetic` plus the crashed runner's identity. |

<a id="42f909ad-001f"></a>

<a id="boot-recovery"></a>

### Startup recovery

On outer startup, `Initialize-RunnerState` reads the prior
`runner.state.json`. If it shows a runID other than ours AND a state
that isn't `idle`, the previous outer crashed mid-lifecycle. The
function synthesizes a `<stale-state> -> fault -> idle` transition
pair so a downstream consumer sees the crash explicitly, not as a
silent gap in the stream. Then it writes a fresh `idle` state under
the new runID.

This pairs with [`Test.Recovery`](../framework/runner/modules/Test.Recovery.psm1)'s
startup recovery, which archives orphan `.incomplete` cycle folders, deletes
pidfiles whose PID is no longer live, and archives a `break-active.json`
no live runner can honor. The state machine
synthesizes the *narrative*; `Test.Recovery` cleans the *state*.

Before archiving an orphaned cycle, the sweep compares the newest write
time of any file in its folder with the host's boot time (`btime` in
`/proc/stat` on Linux, `kern.boottime` on macOS, the time since boot on
Windows). A host that froze leaves files whose data never reached the disk
but whose entries did, so that newest write is within seconds of the
freeze. The host counts as restarted under the cycle when it booted after
both that write and the start in the cycle's marker, or no more than five
seconds before the later of them;
a runner killed and started again without a reboot finds a boot from
before the cycle and never counts. The archived `.aborted.<UTC>.json`
carries `lastWriteUtc`, `bootUtc`, `hostRestarted` and `downSeconds`, the
seconds from the cycle's last write to the boot. That is not how long the
host was down: a runner that died hours before an unrelated reboot leaves a
gap the host spent up.

The previous runner's exit record (below) can name the signal that ended
it. A cycle's marker names the inner runner that wrote it, not the runner
that received the signal, so the sweep matches the signal to a cycle by
time: the newest orphaned cycle that started before the signal and last
wrote at most ten minutes before it. That cycle's archive also carries
`signal`, `signalAtUtc` and `endedBy`: `signal` when the host did not
restart, or booted more than 15 minutes after the signal, so the runner was
gone long before any shutdown; `host-restart` when the boot came sooner,
because the shutdown sent the signal. With `endedBy` `signal` it also carries
`silentSeconds`, from the signal to the boot, or to the sweep when the host
did not restart.

For a host restart, or a runner a signal ended on a host that has not
rebooted since, the sweep also writes evidence into the aborted folder:
`host-restart.json` and `host-restart.txt` after a restart,
`runner-signal.json` and `runner-signal.txt` otherwise. The `.json` says
what each command returned, the hardware-error lines, the crash and app
reports found, and whether the system journal was readable; the `.txt`
holds the output. The time-boxed readings center on the signal when one
ended the runner, else on the cycle's newest write. Every command is
bounded, and a failure is recorded, never thrown.

- **Linux.** After a restart: `journalctl --list-boots`, the previous
  boot's last 300 journal lines and its kernel warnings, and the current
  boot's kernel lines naming BERT, a hardware error, a machine check, EDAC,
  AER or a watchdog. Always the head of `last -x -F`. With `endedBy`
  `signal`, rebooted since or not, the newest 2000 journal lines from three
  minutes before the signal to one minute after it. journalctl reads only
  the runner's own journal unless the account is in `systemd-journal` or
  `adm`. The evidence identifies this limit.
  In deep diagnostics mode, the host writes a bundle to
  `/var/log/yuruna/deep-diagnostics/` for each boot.

  After a restart, the runner looks for bundles since the last write in the cycle.
  It copies a maximum of 4 of the newest bundles as
  `host-restart.deep-diagnostics.<name>`.
  The `deepDiagnosticsBundles` field gives the number of copies.
  If the runner cannot read a bundle, it records the cause.
- **Windows.** One query of the System log per source, from half an hour
  before the center to ten minutes after the boot, or after the center when
  the host has not rebooted; each keeps its newest 50 records, so the window
  ends there rather than at the sweep, which can come days later: User32
  1074 and 1076 (who asked for the restart and why), EventLog 6005, 6006
  and 6008, Kernel-Power 41 and 109, Kernel-General 12 and 13, BugCheck
  1001, and Windows Update 19, 20, 43 and 44. After a restart also the
  minidumps written since the last write, and `osBuildBefore` and
  `osBuildAfter`: the build with its update revision as the cycle recorded
  it (the cycle-start host diagnostic's JSON sidecar, else the host
  samples) and as the registry gives it now.
- **macOS.** The head of `last -30`; the unified log of loginwindow,
  WindowServer, Terminal, UTM, QEMU, softwareupdated, appleeventsd,
  launchservicesd and tccd from three minutes before the center to one
  minute after it, read again from half a minute before the center when it
  fills its 4 MiB capture; the head of `softwareupdate --history`; and the
  Terminal, UTM, QEMU, WindowServer, loginwindow and JetsamEvent reports in
  the user's and the system's `DiagnosticReports` written within ten
  minutes of the center, the first 16 KiB of each. After a restart also the
  head of `last reboot` and the panic reports written since the last write.

No cycle is open during the sweep, so its events -- one `host_restart` per
cycle the host restarted under, one `runner_ended_by_signal` per cycle
whose runner a signal ended on a host that has not rebooted since (a later
reboot reports it as `host_restart` with `endedBy` `signal`), then
`boot_recovery_completed` -- wait in
`runtime/cycle-events.pending.json` and are written into the next cycle's
event stream ahead of its `cycle_start`, where the pool collects them
(see [queued events](definition.md#42fa6f45-0030)).

A runner whose terminal or SSH session ends is sent SIGHUP and stops with its
cycle and its readers; status.json goes on saying the cycle runs. So each
runner records how it was started, in `runtime/runner.session.json` (whether
under an SSH session, a terminal program or a multiplexer, its parent
processes, and the host's boot time), and its SIGHUP and SIGTERM handlers write
the signal to `runtime/runner.exit.json` before the process ends as the signal
would end it. On Windows the session record also says how the runner was
started -- `sessionId`, `sessionName` (`SESSIONNAME`: `Console` on the local
desktop, `RDP-Tcp#<n>` over remote desktop, unset for a scheduled task),
`windowsTerminal` and `elevated` -- because Windows sets no `TERM_PROGRAM`
and a console runner's parent is often gone. Until the next runner starts,
`/control/runner-status` reports both as `lastExit`
([runner-status](control-routes.md#42185271-000b)). The next runner's sweep
reads them before it clears `runner.pid`, and its `boot_recovery_completed`
event carries them as `previousRunner`; only then does the new runner
replace them with its own. When it has none to carry, the event says why in
`previousRunnerAbsent`: `no-session-record`, `unreadable`, or
`same-process` for records that carry the sweeping process's own pid and
start time, which it wrote in an earlier run in the same pwsh. A record
with its pid but another start time is a previous runner's whose pid the
OS gave to this one, after a reboot or a pid wrap, and is reported.

The inner runner's progress sidecars -- `current-action.json` (the step it
was running), `runner.stepHeartbeat`, `runner.heartbeat` and
`runner.phase` -- are cleared or rewritten by the new runner's first cycle,
and nothing keeps an earlier copy: the host service serves
`current-action.json` only as it stands
([file serving](control-routes.md#42185271-000d)) and refuses the other
three files; `/control/runner-status` reports only the step heartbeat's age
and the phase. The sweep reads them before it changes anything, ahead of
the new runner's state and records, and copies them with each file's write
time into the newest orphaned cycle that started before their newest write
and last wrote at most ten minutes before it, as
`runner-state-at-loss.json`.

<a id="42f909ad-0020"></a>

### History depth

`runner.state.json` keeps the last 20 transitions inline as a cheap
"what just happened" cache for `/control/runner-status` and similar
quick lookups. The NDJSON stream is the canonical history.

<a id="42f909ad-0021"></a>

## Related

- [Remediation dispatcher](failure-schema.md#remediation-dispatcher) -- what runs *after* a `fault`.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
