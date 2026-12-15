# Runner lifecycle state

Trace a cycle from dispatch through guest provisioning and cleanup to the decision to retry, pause, or stop.

| What do you see? | Where to look |
| --- | --- |
| A worker exited | [Persistent states](#persistent-outer-lifecycle) and [cycle outcome](#cycle-outcome) |
| A VM restarted | [Provisioning](#vm-provisioning), [login retry](#startup-login-retry), or [warm resume](#warm-resume) |
| A VM remains | [Cleanup](#validation-and-cleanup) and [diagnostic hold](#durable-diagnostic-preservation) |
| Progress stopped | [Controls](#pause-restart-and-cancellation), [watchdog](#watchdog), and [cycle guard](#resident-cycle-guard) |
| The host needs attention | [Recovery and repair](#recovery-and-host-repair) and [host update](#host-update) |

## Persistent outer lifecycle

[Start-RunnerConsole](../../test/Start-RunnerConsole.ps1) can launch
[Start-TestRunner](../../test/Start-TestRunner.ps1) in a separate process.
The resident [outer runner](../../test/modules/Test.OuterRunner.psm1)
dispatches a [cycle worker](../../test/modules/Invoke-CycleWorker.ps1).
The worker arms the [watchdog](#watchdog) and starts an
[inner runner](../../test/modules/Invoke-InnerRunner.ps1) for guest work.
All three processes use the [runtime directory](../../test/modules/Test.YurunaDirectory.psm1)
named by `YURUNA_RUNTIME_DIR`.

Only this diagram shows the six states written to `runner.state.json`.
Each arrow represents an allowed pair in the [transition table](../../test/modules/Test.RunnerState.psm1).
The labels use the on-disk spelling. Mermaid state IDs use underscores.
The remaining diagrams expand decisions within or between dispatches.

```mermaid
stateDiagram-v2
    state "cycle-start" as cycle_start
    state "in-cycle" as in_cycle
    state "cycle-end" as cycle_end
    [*] --> idle
    idle --> cycle_start: Dispatch
    idle --> fault: Preserved guest
    cycle_start --> in_cycle: Launch inner
    cycle_start --> paused: Pool or host hold
    cycle_start --> fault: Pool storage full
    in_cycle --> cycle_end: Completed or held
    in_cycle --> fault: Failure or timeout
    cycle_end --> idle: Close cycle
    fault --> paused: Backoff or inspection
    fault --> idle: Recovery applied
    paused --> idle: Hold released
    paused --> cycle_start: Recheck pool
```

The state writer emits `runner_state_transition` for
[pool telemetry](03-data-flows.md#pool-telemetry). It warns on an unexpected
pair and still records the transition. At startup it can close an interrupted
run through `fault` and `idle`. [Session records](../../test/modules/Test.SingleInstance.psm1)
preserve process and boot evidence.

If an exception escapes the outer loop, `Invoke-RunnerOuterSupervisor`
stops any worker it can prove it owns and reenters the loop after 30 seconds.
Consecutive escapes within an hour double the delay up to 15 minutes.
See the [runner operating guide](../runner-outer-loop.md).

## Cycle outcome

The [worker](../../test/modules/Invoke-CycleWorker.ps1) writes
`runner.cycle.outcome.json` before exiting. On ordinary worker exit, the
[resident](../../test/modules/Test.OuterRunner.psm1) uses the
[record reader](../../test/modules/Test.RecoveryContract.psm1) to check the
outcome, integer exit code, and generation assigned to this dispatch.
A zero process exit alone cannot establish a pass.

```mermaid
stateDiagram-v2
    state "Validate record" as read_cycle_outcome_record
    state "Use recorded outcome" as cycle_outcome
    state "Check early exit" as test_yuruna_cycle_aborted
    state "cycle-aborted" as cycle_aborted
    state "outcome-unrecorded" as outcome_unrecorded
    [*] --> read_cycle_outcome_record: Worker exited
    read_cycle_outcome_record --> cycle_outcome: Valid and current
    read_cycle_outcome_record --> test_yuruna_cycle_aborted: Missing, malformed, stale
    cycle_outcome --> [*]: Apply recorded result
    test_yuruna_cycle_aborted --> cycle_aborted: Early nonzero exit
    test_yuruna_cycle_aborted --> outcome_unrecorded: Other exit
    cycle_aborted --> [*]: Retry after delay
    outcome_unrecorded --> [*]: Record infrastructure fault
```

| Evidence | Resident decision |
| --- | --- |
| Completed cycle with a skipped guest and no failures | Exit `75` means degraded. Return to `idle` without changing recovery budgets. |
| No valid record, nonzero exit in under 30 seconds | Treat as an aborted attempt. |
| Any other exit without a valid record | Keep a nonzero code or replace zero with `70`. Try to retain the rejected file as `runner.cycle.outcome.rejected.json`. |
| Two consecutive aborted or unrecorded attempts on one revision | The resident can attempt a framework update. |

A pool drain stops dispatch. [Invoke-ProjectCycle](../../test/Invoke-ProjectCycle.ps1)
uses a single dispatch with framework pulls disabled and returns `2` if
controls prevent a verdict.

## VM provisioning

The [inner entry point](../../test/modules/Invoke-InnerRunner.ps1) and
[cycle body](../../test/modules/Test.InnerRunner.psm1) check admission,
networking, the cache, hypervisor control, and [OCR](../../test/modules/Test.OcrEngine.psm1).
The [planner](../../test/modules/Test.SequencePlanner.psm1) expands startup
and workload prerequisites. An invalid plan can fail as `plan_invalid`
before a guest starts. [Quarantine](../../test/modules/Test.GuestQuarantine.psm1)
can exclude a guest before [image preparation](03-data-flows.md#download-agent-and-shared-images).
If a refresh fails, the runner can use a cached image. Without a usable
image it records a `GetImage` failure.

For each admitted guest, `Invoke-GuestProvisionIteration` removes a
same-name remnant and calls the [loaded driver](../../test/modules/Test.HostBootstrap.psm1)
through the [host contract](../../host/Yuruna.Host.Contract.psm1).
[Invoke-GuestOSSequence](../../test/modules/Test.GuestStartup.psm1) runs
the selected startup sequences. The runner reports the final
`Wait-VMRunning` check as `New-YurunaVM.Resource`.

```mermaid
stateDiagram-v2
    state "New-YurunaVM" as new_yuruna_vm
    state "Start-YurunaVM" as start_yuruna_vm
    state "Invoke-GuestOSSequence" as invoke_guest_os_sequence
    state "New-YurunaVM.Resource" as new_yuruna_vm_resource
    state "Handle guest failure" as complete_guest_step_failure
    [*] --> new_yuruna_vm
    new_yuruna_vm --> start_yuruna_vm: Created
    start_yuruna_vm --> invoke_guest_os_sequence: Boot initiated
    invoke_guest_os_sequence --> new_yuruna_vm_resource: Passed or skipped
    new_yuruna_vm_resource --> [*]: Begin validation
    new_yuruna_vm --> complete_guest_step_failure: Creation failed
    start_yuruna_vm --> complete_guest_step_failure: Boot failed
    invoke_guest_os_sequence --> complete_guest_step_failure: Sequence failed
    new_yuruna_vm_resource --> complete_guest_step_failure: Readiness timeout
    complete_guest_step_failure --> new_yuruna_vm: Eligible kernel stall
    complete_guest_step_failure --> [*]: Apply failure policy
```

A fresh [`guest_kernel_stalled` result](../../test/modules/Test.FailureTaxonomy.psm1)
during startup or workload execution permits **one rebuild per guest**
when the cycle was otherwise passing and `stopOnFailure` is off.
The handler saves evidence, removes the guest, and clears cached addresses,
console frames, and failure records before recreating the VM.

A power-off during installation can be expected. The UTM sequences for
[Ubuntu 24](../../test/sequences/start.guest.ubuntu.server.24.macos.utm.yml)
and [Ubuntu 26](../../test/sequences/start.guest.ubuntu.server.26.macos.utm.yml)
wait for the installer to power off before a cold start. A timeout under
`installPowerOff` is a [provisioning failure](../../test/modules/Test.SequenceFailureState.psm1).
Later, a `stopVM` step with `forceOnTimeout` can force a power-off, record
a degradation, and continue. Without it, a guest that ignores the requested
shutdown stays running, and `Invoke-GuestOSSequence` fails as `vm_not_stopped`.
The [SSH startup sequence](../../test/sequences/start.guest.ubuntu.server.26.ssh.yml)
uses an SSH login and verifies the password change with a shell command.

## Startup login retry

The console sequences for [Ubuntu 24](../../test/sequences/start.guest.ubuntu.server.24.yml)
and [Ubuntu 26](../../test/sequences/start.guest.ubuntu.server.26.yml)
use `restartVMBeforeRetry: coldPowerCycle`. The [retry handler](../../test/modules/Test.SequenceHandler.psm1)
validates the host and enclosed steps before attempting login. A cold
restart keeps the **same VM**.

```mermaid
stateDiagram-v2
    state "Check restart policy" as test_sequence_cold_power_cycle_policy
    state "Attempt login" as invoke_step_block
    state "Save attempt evidence" as save_step_failure_evidence
    state "Cold power cycle" as invoke_sequence_cold_power_cycle
    state "Run recovery steps" as steps_after_vm_restart
    [*] --> test_sequence_cold_power_cycle_policy
    test_sequence_cold_power_cycle_policy --> [*]: Refused
    test_sequence_cold_power_cycle_policy --> invoke_step_block: Allowed
    invoke_step_block --> [*]: Passed
    invoke_step_block --> save_step_failure_evidence: Failed
    save_step_failure_evidence --> [*]: Suppressed or exhausted
    save_step_failure_evidence --> invoke_sequence_cold_power_cycle: Eligible prompt timeout
    invoke_sequence_cold_power_cycle --> [*]: Restart unconfirmed
    invoke_sequence_cold_power_cycle --> steps_after_vm_restart: Recovery steps configured
    invoke_sequence_cold_power_cycle --> invoke_step_block: No recovery steps
    steps_after_vm_restart --> invoke_step_block: Ready
    steps_after_vm_restart --> [*]: Recovery failed
```

A retry requires remaining attempts and saved evidence. A matched failure
pattern or console flood suppresses it. An active installer also requires
support for selecting installation media. The [power cycle](03-data-flows.md#startup-stall-cold-restart)
must confirm stopped and running states and reconnect the console before
`stepsAfterVMRestart` can run. See the [retry parameters](../test-sequences.md#428e4df6-001c).

## Validation and cleanup

The [guest iteration](../../test/modules/Test.InnerRunner.psm1) can compare
screenshots and run [workload sequences](../../test/modules/Test.GuestWorkload.psm1).
Both are optional. The failure handler copies evidence for all three
paths, including when it [preserves a VM](#durable-diagnostic-preservation)
for inspection.

```mermaid
stateDiagram-v2
    state "Optional screenshots" as screenshots
    state "Optional workload" as invoke_guest_workload_sequence
    state "Handle guest failure" as complete_guest_step_failure
    state "Stop and remove" as remove_yuruna_vm
    state "Record cleanup failure" as write_cycle_infra_failure
    [*] --> screenshots
    screenshots --> invoke_guest_workload_sequence: Passed or skipped
    screenshots --> complete_guest_step_failure: Mismatch
    invoke_guest_workload_sequence --> invoke_guest_workload_sequence: Optional warm resume
    invoke_guest_workload_sequence --> complete_guest_step_failure: Failed
    invoke_guest_workload_sequence --> remove_yuruna_vm: Passed or skipped
    complete_guest_step_failure --> [*]: Continue, rebuild, preserve
    remove_yuruna_vm --> [*]: Guest stopped
    remove_yuruna_vm --> write_cycle_infra_failure: Still running
    write_cycle_infra_failure --> [*]: Stop guest loop
```

After a pass the runner attempts DHCP release, calls `Stop-YurunaVM -Force`
and then `Remove-YurunaVM`. It retries removal once if the VM still runs.
A survivor stops the guest loop with `provisioning_failure` at `Cleanup`.

## Warm resume

After a workload failure, the [inner runner](../../test/modules/Test.InnerRunner.psm1)
checks for a host network fault. The [checkpoint reader](../../test/modules/Test.WarmResume.psm1)
rejects stale `last_failure.json` records and sequences outside this
workload. The [failure class](../../test/modules/Test.FailureTaxonomy.psm1)
can allow replay for `network_timeout` and refuse it for
`host_network_degraded` or `web_step_failed`.

```mermaid
stateDiagram-v2
    state "Check checkpoint" as get_warm_resume_decision
    state "Choose replay step" as resolve_warm_resume_replay_plan
    state "Run workload" as invoke_guest_workload_sequence
    state "Keep failure" as complete_guest_step_failure
    [*] --> get_warm_resume_decision: Resume enabled
    get_warm_resume_decision --> complete_guest_step_failure: Ineligible or missing
    get_warm_resume_decision --> resolve_warm_resume_replay_plan: Eligible failure
    resolve_warm_resume_replay_plan --> complete_guest_step_failure: Unsafe replay
    resolve_warm_resume_replay_plan --> invoke_guest_workload_sequence: Safe starting step
    invoke_guest_workload_sequence --> get_warm_resume_decision: Failed, attempts remain
    invoke_guest_workload_sequence --> complete_guest_step_failure: Attempts exhausted
    invoke_guest_workload_sequence --> [*]: Passed
    complete_guest_step_failure --> [*]: Apply failure policy
```

The [replay decision](../../test/modules/Test.RecoveryContract.psm1) can
rewind to a preceding `loadDiskSnapshot` or repeat a safe step. A handler
can prove it made no change with `stepEffect: none-proven`. A step that
requires a closed [browser session](03-data-flows.md#page-steps) still
cannot resume. The [configuration template](../../config/template/test.config.yml.template)
allows two replay attempts. Events distinguish `warm_resume` from
`warm_resume_declined`.

### Selecting a baseline snapshot

Before the [website orchestration](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/website.ubuntu26.warm.yml)
runs its [warm workload](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/workload.guest.ubuntu.server.26.k8s.website.warm.ssh.yml),
the [sequence runner](../../test/modules/Test.SequenceRunner.psm1) probes
`requiresSnapshot.id` and checks the [snapshot manifest](../../test/modules/Test.SnapshotManifest.psm1).
The workload sets a 24-hour age limit and enables `rebuildOnMismatch`.

```mermaid
stateDiagram-v2
    state "Probe snapshot" as test_vm_disk_snapshot
    state "Check reuse policy" as test_snapshot_reuse_policy
    state "Build baseline" as save_disk_snapshot
    state "Load baseline" as load_disk_snapshot
    state "Reject plan" as resolve_failed
    [*] --> test_vm_disk_snapshot
    test_vm_disk_snapshot --> test_snapshot_reuse_policy: Present
    test_vm_disk_snapshot --> save_disk_snapshot: Absent
    test_vm_disk_snapshot --> resolve_failed: Three probe errors
    test_snapshot_reuse_policy --> load_disk_snapshot: Reusable
    test_snapshot_reuse_policy --> save_disk_snapshot: Stale snapshot removed
    test_snapshot_reuse_policy --> resolve_failed: Unsafe to replace
    save_disk_snapshot --> load_disk_snapshot: Baseline saved
    save_disk_snapshot --> [*]: Build failed
    load_disk_snapshot --> [*]: Restored or failed
    resolve_failed --> [*]: Stop sequence
```

A reusable snapshot skips the [baseline prerequisite](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/workload.guest.ubuntu.server.26.k8s.website.baseline.ssh.yml).
An inconclusive probe stops the plan so a build cannot overwrite a
snapshot whose presence the runner could not establish.

## Durable diagnostic preservation

With `cycle.stopOnFailure` enabled the [failure handler](../../test/modules/Test.InnerRunner.psm1)
writes `diagnostic-preserve.json` **before** collecting diagnostics and
leaves the guest available for inspection. The [outer runner](../../test/modules/Test.OuterRunner.psm1)
checks the [durable hold](../../test/modules/Test.DiagnosticPreservation.psm1)
before dispatch and again before recovery.

```mermaid
stateDiagram-v2
    state "Preserve failed VM" as set_diagnostic_vm_preservation
    state "Copy evidence" as copy_failure_artifacts_to_status_log
    state "Hold runner" as wait_diagnostic_vm_preservation
    state "Resume supervision" as start_outer_runner
    [*] --> set_diagnostic_vm_preservation: stopOnFailure enabled
    set_diagnostic_vm_preservation --> copy_failure_artifacts_to_status_log
    copy_failure_artifacts_to_status_log --> wait_diagnostic_vm_preservation: Inner exits
    wait_diagnostic_vm_preservation --> wait_diagnostic_vm_preservation: Marker remains
    wait_diagnostic_vm_preservation --> [*]: Shutdown
    wait_diagnostic_vm_preservation --> start_outer_runner: Operator releases
    start_outer_runner --> [*]: Apply outcome policy
```

Removing the marker or explicitly setting `cycle.stopOnFailure` to Boolean
`false` releases the hold. An unreadable configuration, corrupt marker,
new commit or runner restart alone leaves it in place. A failed cycle
missing its marker can receive an unknown-VM hold. If that fallback write
fails, the supervisor requests shutdown. Release can still lead to normal
failure backoff.

## Pause, restart, and cancellation

The [host service](../../test/service/Start-HostServiceListener.ps1)
publishes control files. Its [start-cycle worker](../../test/modules/Invoke-CycleRequestWorker.ps1)
clears pause and lab-hold controls under the host-operation lock and
signals `control.cycle-restart`. The [sequence engine](../../test/modules/Test.SequenceEngine.psm1)
checks for restart and step pause at action boundaries. The
[inner cycle](../../test/modules/Test.InnerRunner.psm1) handles the
resulting abort separately from a crash.

```mermaid
stateDiagram-v2
    state "Run sequence" as invoke_sequence
    state "Abort and finalize" as remove_guest_vm_quietly
    state "Check cycle pause" as wait_cycle_pause_flag
    state "Wait cycle delay" as wait_with_progress
    state "Honor late pause" as wait_cycle_pause_flag_after_delay
    [*] --> invoke_sequence
    invoke_sequence --> invoke_sequence: Step pause
    invoke_sequence --> remove_guest_vm_quietly: Restart or exception
    invoke_sequence --> wait_cycle_pause_flag: Ordinary completion
    invoke_sequence --> [*]: Preserve failure
    remove_guest_vm_quietly --> wait_cycle_pause_flag: Cleanup complete
    remove_guest_vm_quietly --> [*]: Crash limit
    wait_cycle_pause_flag --> wait_with_progress: Clear or resumed
    wait_cycle_pause_flag --> [*]: Shutdown
    wait_with_progress --> wait_cycle_pause_flag_after_delay: Pause during delay
    wait_with_progress --> [*]: Finished or interrupted
    wait_cycle_pause_flag_after_delay --> [*]: Resume or shutdown
```

Abort cleanup spares a preserved VM and finalizes the run at most once.
A restart interrupts the delay. A pause requested during the countdown
takes effect after it ends, so resume does not repeat the delay.
Step pauses refresh the heartbeat. A sequence [`breakpoint` action](../../test/modules/Test.SequenceHandler.psm1)
has its own deadline. A supervisor shutdown stops the active cycle tree
and ends dispatch.

## Watchdog

The [cycle worker](../../test/modules/Invoke-CycleWorker.ps1) starts the
[watchdog](../../test/modules/Test.RunnerWatchdog.psm1) in a separate
PowerShell job. The job waits up to 180 seconds for
`inner.pid` and records the process start time to detect PID reuse.
It watches `runner.stepHeartbeat` for progress independently of the
[process heartbeat](../../test/modules/Test.RunnerHeartbeat.psm1).
The [runner settings](../../test/modules/Test.OuterRunner.psm1) set a
30-second poll interval. The [configuration template](../../config/template/test.config.yml.template)
and the fallback values differ for ordinary steps.

| Progress signal | Template | Fallback when unset |
| --- | ---: | ---: |
| `runner.phase` names a preamble phase | 600 seconds | 600 seconds |
| Ordinary step | 3,600 seconds | 2,700 seconds |

Setting `cycle.preambleTimeoutSeconds` to zero applies the step timeout
during the preamble as well.

```mermaid
stateDiagram-v2
    state "Arm watchdog" as start_watchdog
    state "Monitor step heartbeat" as runner_step_heartbeat
    state "Verify inner identity" as get_watchdog_inner_identity_script
    state "Stop inner tree" as stop_yuruna_process_tree
    state "Disarm watchdog" as stop_watchdog
    [*] --> start_watchdog
    start_watchdog --> runner_step_heartbeat: PID and start time
    start_watchdog --> [*]: Report arm lapse
    runner_step_heartbeat --> stop_watchdog: Inner exited
    runner_step_heartbeat --> get_watchdog_inner_identity_script: Heartbeat stale
    get_watchdog_inner_identity_script --> runner_step_heartbeat: Inconclusive
    get_watchdog_inner_identity_script --> stop_watchdog: Identity changed
    get_watchdog_inner_identity_script --> stop_yuruna_process_tree: Identity confirmed
    stop_yuruna_process_tree --> stop_watchdog
    stop_watchdog --> [*]
```

Before stopping the inner process tree, the watchdog tries to write
`runner.watchdog-kill.json`. Its generation and process start time identify
the attempt. The class distinguishes `preamble_stall` from `wait_timeout`.
When an image operation stalls, the watchdog can include progress from
`runner.image-progress.json` in the report.

### Resident cycle guard

[`Invoke-OuterCycleDispatch`](../../test/modules/Test.OuterRunner.psm1)
owns the cycle worker. A fresh `runner.watchdog.lapsed` file activates its
backup step timer. Separately, the resident can enforce a working-time
ceiling even when the inner watchdog is healthy.

```mermaid
stateDiagram-v2
    state "Watch cycle worker" as invoke_outer_cycle_dispatch
    state "Guard step heartbeat" as step_outer_heartbeat_guard
    state "Record stop" as write_outer_stop_record
    state "Stop cycle tree" as stop_yuruna_process_tree
    [*] --> invoke_outer_cycle_dispatch
    invoke_outer_cycle_dispatch --> step_outer_heartbeat_guard: Watchdog lapse
    invoke_outer_cycle_dispatch --> write_outer_stop_record: Ceiling exceeded
    invoke_outer_cycle_dispatch --> [*]: Worker exited
    step_outer_heartbeat_guard --> [*]: Worker exited
    step_outer_heartbeat_guard --> write_outer_stop_record: Stall or ceiling
    write_outer_stop_record --> stop_yuruna_process_tree
    stop_yuruna_process_tree --> [*]: Outcome unrecorded
```

The ceiling defaults to 21,600 seconds. Once the worker publishes its plan,
the effective ceiling is the larger of `maxCycleSeconds` and twice the step
timeout per planned run. Zero disables that ceiling. Operator pauses, lab
holds and active breakpoints suspend its clock. The step timer continues
independently. Both guards use `runner.watchdog-kill.json` to tie a stop to
its dispatch. A ceiling stop records `cycle_killed`, while a resident
heartbeat stop retains `preamble_stall` or `wait_timeout`. Either yields
`outcome-unrecorded` for this cycle.

## Recovery and host repair

The [failure pause](../../test/modules/Test.OuterRunner.psm1) can end
on a new revision, configuration change, operator restart or timeout.
When enabled, [recovery probes](../../test/modules/Test.RecoveryProbe.psm1)
run in a [bounded child process](../../test/modules/Invoke-RecoveryProbe.ps1).
The [recovery ledger](../../test/modules/Test.RecoveryLedger.psm1) and
[action policy](../../test/modules/Test.RecoveryActions.psm1) limit early
retries by failure class.

```mermaid
stateDiagram-v2
    state "Failure pause" as failure_pause
    state "Run optional probe" as invoke_recovery_probe
    state "Check recovery budget" as invoke_recovery_action
    state "Resume supervision" as start_outer_runner
    [*] --> failure_pause
    failure_pause --> start_outer_runner: Trigger or timeout
    failure_pause --> invoke_recovery_probe: Probe due
    invoke_recovery_probe --> failure_pause: Unresolved or inconclusive
    invoke_recovery_probe --> invoke_recovery_action: Cleared
    invoke_recovery_action --> failure_pause: Refused or exhausted
    invoke_recovery_action --> start_outer_runner: Applied
    start_outer_runner --> [*]
```

The network and hypervisor probes run at five-minute intervals and the
storage probe at ten-minute intervals. Each has a three-minute deadline.
Only a completed exit zero confirms recovery.

[Host repair](../../test/lab/Invoke-HostRepair.ps1) and host updates use
a different path. The [outer gate](../../test/modules/Test.OuterRunner.psm1)
selects dispatch mode. A valid handoff admits a restricted
[preflight inner](../../test/modules/Invoke-InnerRunner.ps1)
to prove readiness before ordinary VM operations resume.

```mermaid
stateDiagram-v2
    state "Resolve dispatch" as resolve_outer_runner_gate_dispatch
    state "Hold dispatch" as write_outer_runner_gate_hold
    state "Handoff preflight" as invoke_yuruna_handoff_preflight
    state "Check held controls" as wait_yuruna_held_control_barrier
    state "Ordinary cycle" as invoke_runner_inner_cycle
    [*] --> resolve_outer_runner_gate_dispatch
    resolve_outer_runner_gate_dispatch --> write_outer_runner_gate_hold: Closed or unreadable
    write_outer_runner_gate_hold --> resolve_outer_runner_gate_dispatch: Recheck
    resolve_outer_runner_gate_dispatch --> invoke_yuruna_handoff_preflight: Valid handoff
    invoke_yuruna_handoff_preflight --> write_outer_runner_gate_hold: Readiness failed
    invoke_yuruna_handoff_preflight --> wait_yuruna_held_control_barrier: Verified release
    resolve_outer_runner_gate_dispatch --> wait_yuruna_held_control_barrier: Barrier pending
    resolve_outer_runner_gate_dispatch --> invoke_runner_inner_cycle: Open
    wait_yuruna_held_control_barrier --> invoke_runner_inner_cycle: Controls released
    wait_yuruna_held_control_barrier --> [*]: Shutdown or exhaustion
    invoke_runner_inner_cycle --> [*]
```

Preflight and the [held-control barrier](../../test/modules/Test.InnerRunner.psm1)
run in separate process chains. The first ordinary chain honors existing
operator pauses before mutating VMs. The [qualification table](../../test/modules/Test.HostRepairTrigger.psm1)
currently disables unattended host repair on all three providers.

## Host update

The [host service](../../test/service/Start-HostServiceListener.ps1) and
[local update command](../../test/lab/Invoke-HostUpdate.ps1) queue requests
in the [host operation journal](../../test/modules/Test.HostOperationJournal.psm1).
A [controller](../../test/lab/Start-HostUpdateController.ps1) claims the
request and follows the [phase table](../../test/modules/Test.HostUpdate.psm1).
The diagram groups draining with stopping, source updates with installation,
and listener startup with runner startup.

```mermaid
stateDiagram-v2
    state "Drain and stop" as stop_runner
    state "Update source" as update_source
    state "Start services" as start_runner
    state "Restore services" as restore
    state "Retry recovery" as recover
    [*] --> stop_runner: Preflight passed
    stop_runner --> [*]: Timeout or refusal
    stop_runner --> update_source: Stopped
    update_source --> start_runner: Updated
    update_source --> restore: Update failed
    update_source --> recover: Protocol mismatch
    restore --> [*]: Restored
    restore --> recover: Restore failed
    start_runner --> [*]: Started, deferred, reboot
    start_runner --> recover: Start failed
    recover --> recover: Retry after backoff
    recover --> [*]: Started, released, superseded
```

A refused preflight, drain timeout or failed stop ends the request before
source changes. `full` adds installation, a Windows-only PowerShell upgrade
phase and automation enablement. The [step worker](../../test/lab/Invoke-HostUpdateStep.ps1)
starts the listener before a planned runner restart. A successful restore
after a failed update yields `failed_restored`. Recovery waits 5, then 10,
then 15 minutes between attempts until success, release or supersession.
A required Windows reboot can end the operation as `reboot_required`.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.14

[Architecture](../architecture.md) | [Design overview](README.md)
