# Runner lifecycle
This page shows how a runner starts a cycle, tests a virtual machine (VM) and responds to a failure or a control request.

## Outer runner

`runner.state.json` records one of six states.
The arrows show the transitions in `ValidTransition`.
This diagram uses the state names from that file.
The other diagrams show operations in a state or across cycles.

```mermaid
stateDiagram-v2
    state "idle" as idle
    state "cycle-start" as start
    state "in-cycle" as cycle
    state "cycle-end" as finish
    idle --> start : New cycle
    start --> cycle : Start inner runner
    cycle --> finish : Cycle complete
    finish --> idle : Result recorded
    idle --> fault : Startup recovery
    start --> fault : Startup failure
    cycle --> fault : Cycle failure
    start --> paused : Pool hold
    paused --> start : Read settings again
    fault --> paused : Failure delay
    fault --> idle : Recovery complete
    paused --> idle : Delay ends
```

At startup, the outer runner reads the previous state.
If a different run ID has a state other than `idle`, the runner records `fault` and then `idle`.
A transition that is missing from `ValidTransition` causes a warning.
The runner writes the new state and keeps the last 20 transitions.

Exit code `0` shows that the cycle passed.
If the runner does not test a guest in the plan, it can complete the cycle with exit code `75`.
This code identifies a degraded result.
Each path goes through `cycle-end`.
If the cycle fails or the outcome is missing, the runner can go to `fault`.

**Sources**

- `operate/Start-TestRunner.ps1`
- `framework/runner/modules/Test.RunnerState.psm1`, `framework/runner/modules/Test.OuterRunner.psm1`
- `framework/runner/modules/Invoke-CycleWorker.ps1`, `framework/runner/modules/Invoke-InnerRunner.ps1`

## VM provisioning

The inner runner uses this path for a new VM.
The host driver creates the VM and starts it.
The guest sequence prepares the operating system.
The runner then waits for the VM to report `running` before the workload test.

```mermaid
stateDiagram-v2
    state "New-YurunaVM" as new
    state "Start-YurunaVM" as start
    state "Invoke-GuestOSSequence" as guest
    state "New-YurunaVM.Resource" as resource
    state "Invoke-GuestWorkloadSequence" as workload
    state "Record failure" as failure
    state "VM cleanup" as cleanup
    new --> start : VM created
    start --> guest : Boot
    guest --> resource : Startup complete
    resource --> workload : VM running
    workload --> cleanup : Test passes
    new --> failure : Creation fails
    start --> failure : Boot fails
    guest --> failure : Step fails
    resource --> failure : Timeout
    workload --> failure : Test fails
    failure --> cleanup : Remove temporary VM
```

If a guest ignores a shutdown request until the time limit, `Invoke-GuestOSSequence` fails as `vm_not_stopped`.
If the driver reports `absent` at that step, the failure class is `provisioning_failure`.
The [guest cycle](03-data-flows.md#guest-cycle) shows the status and notification paths.

The runner saves failure data before it removes a temporary VM.
With `StopOnFailure`, the runner can keep the VM for diagnostics.
The cleanup procedure uses the recorded name to keep that VM.

**Sources**

- `framework/runner/modules/Test.InnerRunner.psm1`, `framework/runner/modules/Test.SequenceRunner.psm1`
- `framework/runner/modules/Test.SequenceHandler.psm1`, `framework/runner/modules/Test.SequenceFailureState.psm1`
- `framework/runner/modules/Test.DiagnosticPreservation.psm1`, `framework/host/Yuruna.Host.Contract.psm1`

## Snapshot and retry

A managed snapshot can supply a VM for a workload.
The planner examines the snapshot before the runner starts the workload.
A warm resume uses a checkpoint to run part of a sequence again.

```mermaid
stateDiagram-v2
    state "Resolve-TestSequencePlan" as plan
    state "Build VM" as build
    state "Load snapshot" as load
    state "Run workload" as workload
    state "Read checkpoint" as checkpoint
    state "Record failure" as failure
    state "Stop VM" as stop
    plan --> build : New installation
    plan --> load : Snapshot available
    plan --> failure : VM name conflict
    build --> workload : Guest running
    load --> workload : Restore complete
    load --> plan : Expired snapshot
    workload --> stop : Pass
    workload --> failure : No retry
    %% Optional warm resume
    workload --> checkpoint : Optional retry
    checkpoint --> workload : Safe step
    checkpoint --> load : Restore baseline
    checkpoint --> failure : No safe step
```

If the snapshot expires during a restore, the runner can request one new plan.
The planner examines ownership again before it removes an expired VM.
If a different VM has the necessary name, the runner does not use it.

For a warm resume, the runner uses the failure class, checkpoint and step actions to select a safe retry.
A retry can start at a previous step or load the baseline again.
A new installation uses the temporary VM name.

**Sources**

- `framework/runner/modules/Test.InnerRunner.psm1`, `framework/runner/modules/Test.SequenceRunner.psm1`
- `framework/runner/modules/Test.SnapshotManifest.psm1`, `framework/runner/modules/Test.WarmResume.psm1`
- `yuruna-project/example/website/test/website.ubuntu26.warm.yml`

## Pause after cycle

After the test and cleanup, the inner runner reads `control.cycle-pause`.
A pool hold or a failure delay uses the `paused` state in the outer runner.

```mermaid
stateDiagram-v2
    state "Run cycle" as cycle
    state "Remove temporary VMs" as teardown
    state "Pause without confirmation" as wait
    state "Pause confirmation" as pause
    state "Cycle delay" as delay
    state "Next cycle" as next
    state "Shutdown" as shutdown
    cycle --> teardown : Cycle ends
    teardown --> pause : Cleanup passes
    teardown --> wait : No cleanup confirmation
    teardown --> delay : No request
    pause --> delay : Resume
    wait --> delay : Request removed
    pause --> shutdown : Stop
    wait --> shutdown : Stop
    delay --> next : Delay ends
    delay --> next : Restart
```

The runner removes temporary VMs with the test prefixes from the configuration.
A managed snapshot VM must report `stopped`.
If the runner keeps a VM for diagnostics, it does not do the removal step.

For an active request, the runner writes `runner.cycle-pause.json` only if the cleanup check passes.
If the check fails, the runner waits without this confirmation.
The runner writes the heartbeat during the wait.
When the wait ends, it clears the confirmation.

The diagram shows a request before the delay.
If the operator requests a pause during the delay, the runner completes the delay first.
It then examines the request again before the next cycle.

**Sources**

- `framework/runner/modules/Test.InnerRunner.psm1`, `framework/runner/modules/Test.SingleInstance.psm1`
- `framework/runner/modules/Test.RunnerHeartbeat.psm1`, `operate/Remove-TestVM.ps1`

## Watchdog

The worker starts a watchdog for the inner runner.
The watchdog compares the age of `runner.stepHeartbeat` with the time limit for the active phase.
It uses the process ID and start time to identify the inner runner.

```mermaid
stateDiagram-v2
    state "Monitor heartbeat" as heartbeat
    state "Identify process" as identity
    state "Stop inner runner" as kill
    state "Resident guard" as guard
    state "Stop worker tree" as stop
    state "Disarm watchdog" as disarm
    state "Report failure" as fault
    heartbeat --> identity : Timeout
    identity --> heartbeat : Probe error
    identity --> disarm : Different process
    identity --> kill : Same process
    heartbeat --> guard : Watchdog lapse
    guard --> stop : Timeout
    kill --> fault : Inner runner stopped
    stop --> fault : Outcome missing
```

If the inner runner exits or a different process has its ID, the watchdog stops without action.
Before the watchdog stops the inner runner, it tries to write `runner.watchdog-kill.json`.
The heartbeat gives no information about the cause of a stop.

If the watchdog writes `runner.watchdog.lapsed`, the outer runner monitors the heartbeat.
The outer runner also has a time limit for a full cycle.
If that limit expires, it can stop the worker and its child processes.

**Sources**

- `framework/runner/modules/Test.RunnerWatchdog.psm1`, `framework/runner/modules/Test.RunnerHeartbeat.psm1`
- `framework/runner/modules/Test.OuterRunner.psm1`, `framework/runner/modules/Invoke-CycleWorker.ps1`

## Restart and recovery

The operator can restart a cycle during a sequence or a failure delay.
If an exception stops the outer loop, the supervisor starts the loop again.

```mermaid
stateDiagram-v2
    state "Start-OuterRunner" as outer
    state "Run sequence" as sequence
    state "Abort cycle" as abort
    state "Failure delay" as paused
    state "Stop remaining worker" as worker
    state "Supervisor delay" as hold
    state "Shutdown" as shutdown
    outer --> sequence : Start cycle
    sequence --> abort : Restart request
    abort --> outer : Cleanup complete
    sequence --> paused : Failure
    paused --> outer : Restart or timeout
    outer --> worker : Unhandled exception
    worker --> hold : Worker stopped
    hold --> outer : Retry
    outer --> shutdown : Stop request
    hold --> shutdown : Stop request
```

When the sequence engine finds `control.cycle-restart`, it stops the cycle.
The runner records `aborted` and tries to remove the active temporary VM.

If automatic repair is active, the runner can use `last_failure.json` to select a recovery action.
If the repair corrects the fault, the runner can start the next cycle immediately.
A new commit or a configuration change can end the delay.

If a worker stays active after an exception, the supervisor stops that worker before it starts the loop again.
The initial delay is 30 seconds.
If the next exception occurs in 60 minutes or less, the supervisor multiplies the previous interval by 2.
The maximum delay is 900 seconds.
A stop request or `Ctrl+C` ends the runner.

**Sources**

- `framework/runner/modules/Test.SequenceEngine.psm1`, `framework/runner/modules/Test.InnerRunner.psm1`
- `framework/runner/modules/Test.OuterRunner.psm1`, `framework/runner/modules/Test.Recovery.psm1`
- `config/template/test.config.yml.template`

---

[Architecture](../architecture.md) · [Design overview](README.md)
