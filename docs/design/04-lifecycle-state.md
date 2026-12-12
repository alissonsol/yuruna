# Runner lifecycle state

This page maps runner telemetry, guest stages, diagnostic preservation, and recovery controls to the current public test harness.

The first view describes the persisted runner states. The remaining views
expand provisioning, validation, and recovery paths into diagrams of at most
seven elements each, counting start and end markers. [Architecture](../architecture.md), [runtime data flows](03-data-flows.md)

## Persistent outer lifecycle

[Test.RunnerState.psm1](../../test/modules/Test.RunnerState.psm1) declares six states, their transition matrix, `runner.state.json`, and `runner_state_transition` events. [Start-TestRunner.ps1](../../test/Start-TestRunner.ps1) initializes state and enters the loop in [Test.RunnerOuterLoop.psm1](../../test/modules/Test.RunnerOuterLoop.psm1) through `Invoke-RunnerOuterSupervisor`. The diagram shows the declared transition pairs with their common runtime causes. Holds and dispatch outcomes use the existing states.

The [worker setup handoff](03-data-flows.md#pool-worker-setup-completion) offers [Start-Runner.ps1](../../test/Start-Runner.ps1) as a console entry point. The launcher forwards arguments to a new PowerShell process whose command line names `Start-TestRunner.ps1`, the identity tracked by host operations. An ordinary resident launch checks configuration unless `-NoConfigGate` was supplied, then initializes its state and starts supervision. A failed startup gate exits before the cycle loop. [Start-TestRunner.ps1](../../test/Start-TestRunner.ps1), [configuration gate](../../test/modules/Test.ConfigPreflight.psm1)

```mermaid
stateDiagram-v2
    state "idle" as idle
    state "cycle-start" as cycle_start
    state "in-cycle" as in_cycle
    state "cycle-end" as cycle_end
    state "fault" as fault
    state "paused" as paused
    [*] --> idle
    idle --> cycle_start: Dispatch cycle
    idle --> fault: Diagnostic preservation
    cycle_start --> in_cycle: Spawn inner
    cycle_start --> fault: Archive space exhausted
    cycle_start --> paused: Pool, gate, or pull
    in_cycle --> cycle_end: Pass, degraded, gate, held
    in_cycle --> fault: Failure, watchdog, or ceiling
    cycle_end --> idle: Close cycle
    fault --> paused: Backoff or preservation
    fault --> idle: Repair or handoff
    paused --> idle: Release or trigger
    paused --> cycle_start: Retry after hold
```

The persistent outer starts a fresh [Invoke-TestCycleRunner.ps1](../../test/modules/Invoke-TestCycleRunner.ps1), which starts a fresh [Invoke-TestRunnerInnerLoop.ps1](../../test/modules/Invoke-TestRunnerInnerLoop.ps1). The cycle worker reloads cycle code and owns inner supervision and end hooks; the inner owns guest work, finalization, boundary cleanup, and configured cycle delay. `idle` means the supervisor is ready, rather than describing a VM.

`Invoke-RunnerOuterSupervisor` keeps the resident runner alive when an exception escapes the outer loop. It writes the exception type and location to `outer.log`, publishes a `script_error` `runnerFault` in `status.json`, counts it toward the crash alert, stops a cycle process that the escaped loop left running, and re-enters the loop after a hold that starts at 30 seconds and doubles with each escape within an hour, up to 15 minutes. The supervisor writes no enum transition, and the cycle counter continues; Ctrl+C and a shutdown request still end the runner.

Startup with a different prior run ID and unfinished state emits a synthetic transition from that prior state to `fault`, followed by `idle`. The validator warns about unexpected transition pairs but still persists telemetry. A missing, malformed, or mismatched cycle-outcome record is reported separately from a completed test verdict; a zero process exit without its expected record is insufficient to declare success.

The startup sweep compares each orphaned cycle folder with the host's boot time. A boot after the cycle's last write, or no more than five seconds before it, means the host restarted under the cycle: the folder receives `host-restart.json` and `host-restart.txt`, and a `host_restart` event waits for the next cycle's stream. When the previous runner's exit record names a signal that falls inside the cycle, the archive names it and whether the signal or the restart ended the runner; a runner that a signal ended on a host that has not rebooted since leaves `runner-signal.json`, `runner-signal.txt` and a `runner_ended_by_signal` event instead. The inner's progress sidecars, read before anything replaces them, are copied into the cycle that was running as `runner-state-at-loss.json`. On an Ubuntu KVM host in deep diagnostics mode, entered through [Enable-DeepDiagnostics.ps1](../../host/ubuntu.kvm/Enable-DeepDiagnostics.ps1), the sweep also copies up to four of the newest boot bundles written since that write; it can read them only as a member of `systemd-journal`. Deep diagnostics adds no runner state.

Each runner also records how it started and which signal ended it. `Register-YurunaRunnerExitRecord` in [Test.SingleInstance.psm1](../../test/modules/Test.SingleInstance.psm1), called by `Start-TestRunner.ps1` after the sweep, writes `runtime/runner.session.json` with the process ID and start time, the host's boot time, whether the runner runs under an SSH session, a terminal program, or a multiplexer, and its parent processes; it removes the previous runner's `runner.exit.json` and registers a compiled handler that writes a new one, with the signal and time, on `SIGHUP` or `SIGTERM` before the signal's default action ends the process. `SIGKILL`, an out-of-memory kill, and a power loss leave no exit record; the recorded boot time tells a host restart from a kill. While no runner runs, the status listener's `/control/runner-status` route serves the joined report as `lastExit`; the next runner's sweep reads it before clearing `runner.pid` and carries it as `previousRunner` on `boot_recovery_completed`, which explains the synthetic transition above, or says in `previousRunnerAbsent` why it has none. Neither record adds a runner state.

A completed cycle that failed nothing but skipped a planned guest exits 75 and
closes through `cycle-end` to `idle`, with a degraded summary. It takes no
failure pause, claims no success for automatic repair, and does not rearm
repair budgets. [Test.RecoveryContract.psm1](../../test/modules/Test.RecoveryContract.psm1)
defines that exit code and the outcome-record contract.
[Invoke-TestProject.ps1](../../test/Invoke-TestProject.ps1) dispatches one cycle
through the same worker, watchdog, cycle ceiling, and end hooks with framework
pulling disabled; it reports the cycle's exit code, or 2 when pool, runner-gate, or
shutdown controls prevent a verdict.

A workload authoring session started through [Start-WorkloadMcpServer.ps1](../../test/service/Start-WorkloadMcpServer.ps1) claims the same one-shot lease in `Start-WorkloadSessionRuntime` in [Test.WorkloadRuntime.psm1](../../test/modules/Test.WorkloadRuntime.psm1); while a resident runner or another one-shot run owns the runtime, the session start is refused as `workload_runtime_owned`, and while the session holds the lease, a runner start is refused. The session adds no runner state.

A framework pull error moves `cycle-start` to `paused` and publishes a `runnerFault` with stage `FrameworkPull` before an interruptible hold that starts at 30 seconds and doubles with each consecutive pull or process-creation failure, up to 15 minutes; with automatic remediation enabled, a pull error from a stale Git lock is repaired and retried immediately. The pull selects its source through [Test.SourceSelection.psm1](../../test/modules/Test.SourceSelection.psm1) and [Test.HostGit.psm1](../../test/modules/Test.HostGit.psm1) within one deadline; an unavailable mirror, or a mirror reply that is not a successful protocol response, falls back to the origin instead of failing the update. A signed stale receipt within `repositories.mirror.mirrorOnlyMaxAgeSeconds` selects the mirror's last confirmed revision without asking the origin. A canary-ring follower installs only the revision its pool qualified and otherwise stays on its current commit, which counts as a successful pull. A cycle process that cannot start holds the same way and publishes a `runnerFault` with stage `CycleSpawn` and class `cycle_spawn_failed`. A very early unexplained cycle-worker abort holds 30 seconds, doubling with each consecutive abort at the same framework commit up to 15 minutes. Neither hold transitions state, so the next dispatch can record an undeclared `cycle-start` or `in-cycle` to `cycle-start` pair that the validator warns about. `runner.framework-health.json` keeps the last framework commit whose cycle recorded an outcome and the streak of dispatches at the current commit that ended without one, aborted or unrecorded. From the second such dispatch the outer pulls the framework with the code it loaded at startup, because a commit that breaks the cycle process also stops the pull that process would make; for an abort it also publishes a `runnerFault` with stage `FrameworkRescue` and class `cycle_killed`, counted toward the crash alert. Pool `paused` rechecks configuration after a short hold; `drain` stops at dispatch. Move-mode archive-space exhaustion can fault before an inner starts or change a passing inner's cycle verdict afterward. `gate-held` short-holds without ordinary verdict accounting: a hold before the pull changes no state, a hold before the wipe moves `cycle-start` to `paused`, and a hold inside the inner closes through `cycle-end` to `idle` with a runner-gate reason.

## VM provisioning

`Invoke-GuestProvisionIteration` in [Test.RunnerInnerLoop.psm1](../../test/modules/Test.RunnerInnerLoop.psm1) performs the four named steps below. The [host contract](../../host/Yuruna.Host.Contract.psm1) is implemented by [windows.hyper-v](../../host/windows.hyper-v/), [ubuntu.kvm](../../host/ubuntu.kvm/), and [macos.utm](../../host/macos.utm/). `New-VM.Resource` polls VM running state; it is distinct from the deployment command `Set-Resource.ps1`.

```mermaid
stateDiagram-v2
    state "New-VM" as new_vm
    state "Start-VM" as start_vm
    state "Start-GuestOS" as start_guest_os
    state "New-VM.Resource" as new_vm_resource
    state "Handle guest failure" as complete_guest_step_failure
    [*] --> new_vm
    new_vm --> start_vm: Created
    start_vm --> start_guest_os: Boot initiated
    start_guest_os --> new_vm_resource: Passed or skipped
    new_vm_resource --> [*]: Ready for validation
    new_vm --> complete_guest_step_failure: Creation failed
    start_vm --> complete_guest_step_failure: Start failed
    start_guest_os --> complete_guest_step_failure: Sequence failed
    new_vm_resource --> complete_guest_step_failure: Readiness failed
    complete_guest_step_failure --> new_vm: Wedged kernel, rebuild once
    complete_guest_step_failure --> [*]: Apply failure policy
```

The success exit leads to guest validation and cleanup. If an eligible start
or workload step ends on a wedged kernel (`guest_kernel_stalled`), the failure
tail saves evidence and removes the VM before rebuilding it once. A rebuild
requires `stopOnFailure` to be off and an otherwise passing cycle. A second
failure follows the ordinary failure path. Before guest iteration the cycle
resolves configuration and sequences, prepares images, and applies admission,
bootstrap, and host-health gates. The iteration removes a same-name remnant.
Hosts with four or fewer logical processors also force-stop other running
guests of this cycle. Guest iterations run in order. [Validation and cleanup](#validation-and-cleanup)

Before resetting the cycle status or building VMs, `Test-RunnerHypervisorControlGate`
asks a capable host driver to exercise a no-op lifecycle command. The
[UTM driver](../../host/macos.utm/modules/Yuruna.Host.psm1) implements this probe.
Only a corroborated lifecycle timeout refuses the cycle as
`hypervisor_unresponsive`, attempting a control snapshot and using the bootstrap
failure handler. A missing probe, inconclusive result, or thrown probe does not
refuse the cycle. Once per cycle, `Invoke-RunnerTempHousekeeping` also calls the
process and temporary-file helpers in
[Yuruna.Common.psm1](../../automation/Yuruna.Common.psm1) to remove bounded,
recognized orphaned entries; housekeeping errors do not fail the cycle.

The pre-VM gates also run `Test-OcrKnownAnswer` in
[Test.OcrEngine.psm1](../../test/modules/Test.OcrEngine.psm1) against a committed
frame. An enabled provider passes at 80% word recall. `Or` mode needs one
passing provider and reports a failing peer as degraded; `And` needs every
provider. A failed check records `instrumentation_failure` at
`OcrKnownAnswer` and takes bootstrap failure handling before resetting the
cycle's status document or creating a guest.

Before the cycle body, a total guest-network loss can refuse VM work in
[Invoke-TestRunnerInnerLoop.ps1](../../test/modules/Invoke-TestRunnerInnerLoop.ps1).
Its stranded-VM sweep runs once per loss in a separate process bounded to 300
seconds, only when the runner gate allows VM mutation; the network-streak
record remembers the attempt. A healthy check clears that record.

Start sequences that power the guest off use the `stopVm` action in [Test.SequenceHandler.psm1](../../test/modules/Test.SequenceHandler.psm1): the driver's `Stop-VM -ShutdownTimeoutSeconds -NoForce` requests the shutdown, and the stopped state is observed through the host. A guest that ignores the request leaves console frames, OCR text, the observed state, the livelock verdict, and the first guest-silence marker, and `Start-GuestOS` fails as `vm_not_stopped`. With `forceOnTimeout`, the VM is turned off with a recorded `guest-shutdown` degradation and the sequence continues. `startVm` shares the same stopped-wait evidence.

The SSH start sequences for [Ubuntu 24](../../test/sequences/start.guest.ubuntu.server.24.ssh.yml) and [Ubuntu 26](../../test/sequences/start.guest.ubuntu.server.26.ssh.yml) build a fresh guest without a console login: they confirm the installer's autoinstall question by blind key injection, and their `sshWaitReady` step carries `currentPassword` and `newPassword` and reads the console only to fail fast on installer error text. In [Test.SequenceHandler.psm1](../../test/modules/Test.SequenceHandler.psm1), the first expired-password answer rotates the password once over SSH and the wait continues within the same budget; a second expiry or a failed rotation fails the step. [Test.Ssh.psm1](../../test/modules/Test.Ssh.psm1) forgets a host-key pin that no login confirmed during the step when the guest presents another key, at most three times per step, so the installed system is not refused because the live installer was pinned. The sequence commits the new password to the vault only after a shell command proves the rotated login. These steps run inside `Start-GuestOS` and add no runner state.

On macOS UTM the Ubuntu overlay ends the install with a power-off, because a warm reset can wedge the first boot under UTM's QEMU. The UTM start sequences use `startVm` with `installPowerOff: true`, which waits up to 2,400 seconds for the stopped state and then starts the installed system cold; the login wait and its bounded cold restart remain as a safety net. A power-off that never comes saves the same evidence but stays `provisioning_failure`, since the install did not finish. An installer that caught its own error waits at a shell and never powers off either, so the same wait reads the text of each frame it captures, across every OCR engine, and ends on a declared `failurePatterns` entry: the step then fails as `pattern_matched_failure` with that frame as evidence instead of spending the rest of the deadline. The [Ubuntu 24 UTM](../../test/sequences/start.guest.ubuntu.server.24.macos.utm.yml) and [Ubuntu 26 UTM](../../test/sequences/start.guest.ubuntu.server.26.macos.utm.yml) sequences declare `install_fail.crash`, `Press enter to start a shell`, and `An error occurred` on that step.

Quarantine can skip repeatedly failing guests until their skip budget or a
framework or project revision change releases them. During image refresh a
failed `Get-Image` can still use an existing local image. Without one, the
cycle records the image failure before VM creation. A deterministic Ubuntu
image refusal for an unsupported host architecture on KVM or Hyper-V, or a
missing Hyper-V VM disk directory, records kind `unsupported` and class
`plan_invalid`. [Guest quarantine](../../test/modules/Test.GuestQuarantine.psm1),
[image preparation](../../test/modules/Test.RunnerInnerLoop.psm1#L4133),
[result classes](../../host/modules/Yuruna.HostProvision.psm1#L360),
[KVM image helper](../../host/ubuntu.kvm/modules/Get-UbuntuServerImage.ps1),
[Hyper-V image helper](../../host/windows.hyper-v/modules/Get-UbuntuServerImage.ps1)

## Startup login retry

The `retry` action in [Test.SequenceHandler.psm1](../../test/modules/Test.SequenceHandler.psm1) re-runs its inner steps. With `restartVmBeforeRetry: coldPowerCycle`, which the login waits of the [Ubuntu 24](../../test/sequences/start.guest.ubuntu.server.24.yml) and [Ubuntu 26](../../test/sequences/start.guest.ubuntu.server.26.yml) start sequences use, a failed attempt can cold-restart the guest before the next one. This runs inside `Start-GuestOS` and adds no runner state; the [retry reference](../test-sequences.md#428e4df6-001c) documents its parameters.

```mermaid
stateDiagram-v2
    state "Check cold policy" as test_sequence_cold_power_cycle_policy
    state "Run attempt" as invoke_step_block
    state "Save attempt evidence" as save_step_failure_evidence
    state "Cold power cycle" as invoke_sequence_cold_power_cycle
    state "Boot recovery steps" as steps_after_vm_restart
    [*] --> test_sequence_cold_power_cycle_policy
    test_sequence_cold_power_cycle_policy --> invoke_step_block: Host and shape allowed
    test_sequence_cold_power_cycle_policy --> [*]: Policy refused
    invoke_step_block --> [*]: Attempt passed
    invoke_step_block --> save_step_failure_evidence: Attempt failed
    save_step_failure_evidence --> invoke_sequence_cold_power_cycle: Restartable prompt wait
    save_step_failure_evidence --> [*]: Suppressed or exhausted
    invoke_sequence_cold_power_cycle --> steps_after_vm_restart: Running, console refreshed
    invoke_sequence_cold_power_cycle --> [*]: Restart unconfirmed
    steps_after_vm_restart --> invoke_step_block: Recovered or none
    steps_after_vm_restart --> [*]: Recovery failed
```

The policy check admits only Windows Hyper-V, Ubuntu KVM, and macOS UTM hosts. Its observation prefix permits non-sensitive `Enter` redraw keys, waits of at most 60 seconds, and one login wait; an optional password tail must match the exact five-prompt first-login flow, ending with the confirming new-password entry. Declared recovery steps remain limited to short waits and installer confirmation. A refusal emits `retry_suppressed` before any attempt. The block is capped at three attempts, each attempt refreshes the step heartbeat, and the final attempt never restarts the guest.

A failed hard-severity attempt saves its frames, the observed VM state, and the console second opinion before power is touched. A restart then requires that evidence and either a login-wait OCR timeout or a display-stall end while an admitted password prompt is waiting, with neither a matched failure pattern nor a console flood. Password input failures cannot replay; the final confirming entry ends the eligible block, so later shell checks and password persistence cannot replay it either. When the failed wait recorded an installer stage, or its OCR tail still shows the live installer, restart also requires a driver that can put the installer media first; only the [Hyper-V driver](../../host/windows.hyper-v/modules/Yuruna.Host.psm1) implements that. Otherwise `retry_suppressed` ends the block without replaying input. `Invoke-SequenceColdPowerCycle` force-stops the VM, confirms that it stopped, optionally reselects installer media, starts it, confirms that it runs, and refreshes the console; any failed or ambiguous phase ends the block, and `retry_vm_restart` records the phase and outcome.

The login waits inside such a block end early on a guest livelock instead of spending their whole budget. `Wait-ForText` in [Test.SequenceEngine.psm1](../../test/modules/Test.SequenceEngine.psm1) takes that verdict from the Hyper-V host recording or, where QEMU paints `Display output is not active`, from a 300-second run of such frames confirmed by a `guest-wedged` console second opinion, which only the [UTM driver](../../host/macos.utm/modules/Yuruna.Host.psm1) reports. Any frame with other content restarts that run. On Hyper-V, such a wait and every `fetchAndExecute` completion wait end once the serial console holds a kernel fault report written after the wait began and either one processor has serviced no interrupt for 180 seconds or the console output and the guest recorder's uploads have both stopped for 180 seconds; `guestKernelStallEnd` records the basis as `no-interrupts-serviced` or `guest-silent`. No reading alone ends a wait, and a sensitive step has no recorder path, which keeps the guest-silent rule off. Those login waits and the admitted password prompts also end on a display stall: the retry marks a copy of each applicable step with `endWaitOnDisplayStall`, and `Wait-ForText` ends once the serial console holds at least six page-flip timeout reports from `hyperv_drm` or `virtio_gpu` written after the wait began, spanning at least 20 seconds, with the newest within 30 seconds of the console's newest record, while the console's text or blank run has stayed unchanged for 30 seconds. The retry treats that end as restartable only in the eligible login or password-wait phase, with no matched failure pattern or console flood, and cold-restarts the guest when attempts remain; the failure record carries `causeDetail.guestDisplayStallEnd`, and `retry_attempt` and `retry_vm_restart` carry `guestDisplayStall`. [Test.SequenceFailureState.psm1](../../test/modules/Test.SequenceFailureState.psm1) classifies it as `guest_display_stalled`, with `restart_from_snapshot` and `pause_and_inspect`, and the retry preserves that inner class when exhausted. Explicit guest failure statements and kernel-stall evidence retain precedence. `hyperv_drm` and `virtio_gpu` are named, but only the Hyper-V driver exports the live serial reader the rule needs, so the rule ends waits on Hyper-V guests; without an opted-in display-stall end, `causeDetail.guestKernelFault.serial.displayStall` remains diagnostic evidence that alone adds no kernel-fault kind or failure class. The `arm64HyperVColdPowerCycle` and `arm64HyperVInstallerBoot` modes keep their native ARM64 Hyper-V restriction, and a plain `retry` runs the same attempt loop without the policy check or restart.

## Validation and cleanup

The inner runs configured screenshot checks and [Test.Start-GuestWorkload.psm1](../../test/modules/Test.Start-GuestWorkload.psm1) sequences. `Complete-GuestStepFailure` records the failed step and preserves evidence before applying `stopOnFailure`. Unless `stopOnFailure` is set or another failure of the cycle already stands, a stage that ended on a wedged guest kernel has its evidence preserved and its VM removed, nothing is recorded the first time, and the guest starts again at VM provisioning.

```mermaid
stateDiagram-v2
    state "Screenshots" as screenshots
    state "Start-GuestWorkload" as start_guest_workload
    state "Handle guest failure" as complete_guest_step_failure
    state "Stop and remove" as remove_vm
    [*] --> screenshots: Checks configured
    [*] --> start_guest_workload: No screenshot checks
    screenshots --> start_guest_workload: Passed or skipped
    screenshots --> complete_guest_step_failure: Failed
    start_guest_workload --> start_guest_workload: Eligible warm resume
    start_guest_workload --> remove_vm: Passed or skipped
    start_guest_workload --> complete_guest_step_failure: Final failure
    complete_guest_step_failure --> remove_vm: Continue guests
    complete_guest_step_failure --> [*]: Preserve diagnostic VM
    remove_vm --> [*]: Wedged kernel, rebuild once
    remove_vm --> [*]: Return guest result
```

Workload sequences are skipped when none apply. Eligible transient workload failures can resume on the same live VM from a permitted checkpoint or restore point, bounded by `testCycle.warmResume.maxAttempts` (default 2). Unsafe replay or unsuccessful retries leave the failure to normal handling.

Within an individual `fetchAndExecute` action, a damaged compact GUI envelope
can be typed once more. The retry shares the original step timeout; the next
OCR wait receives only the remaining time, though typing and probes can overrun
that budget. The
[sequence handler](../../test/modules/Test.SequenceHandler.psm1) requires the
guest launcher's encoding/digest rejection and an SSH-confirmed `NOT_PREPARED`
payload state. This transport retry does not restart the workload or add a
runner state; the [exchange diagram](03-data-flows.md) shows its evidence path.

Passing guests release DHCP, force-stop, and remove the VM. Teardown forces deliberately because the disk is deleted next; the graceful `Stop-VM` path serves steps that keep the disk. If a VM still runs after retrying removal, cleanup fails and the runner refuses to start the next guest. Failed guests are removed when `stopOnFailure` is false. When true, the guest loop breaks, the cycle result is finalized, and the inner exits before its normal boundary sweep and delay. On macOS UTM, removal, the snapshot rename, and the failure save first stop the guest's serial reader through `Stop-VMSerialCaptureJob` in [Yuruna.Host.Capture.ps1](../../host/macos.utm/modules/Yuruna.Host.Capture.ps1): the stop request runs on a pool thread, the reader has five seconds to honor it, and one still running is then killed by the process identity it announced when it started; a reader whose process is already dead is not waited on, and one left running stays listed for the next stop, so the stop is bounded and cannot hold teardown or evidence capture.

`Complete-CycleRun` seals the transcript and overall result; when rebuilt guests received different addresses, it fails an otherwise passing cycle as `dhcp_identity_unbounded`. Failure evidence includes the `serial-console.log` the Hyper-V driver captures from COM1 and the UTM driver from the guest's UART; the saved log is read again into `serial-console.kernel.json`, because a wedged kernel can flush held output after the step failed. On Hyper-V the step's failure record reads that capture from the step's start mark through [Test.Diagnostic.psm1](../../test/modules/Test.Diagnostic.psm1) for the guest kernel's own fault reports, for a display driver whose page flips timed out (`displayStall`, which is no fault), and for a console clock past the VM's age, keeps the guest recorder's frozen first stall beside them, and lists the host's own address moves between the step start and the failure from the [host address beacon](../../test/modules/Test.HostAddressBeacon.psm1) records; the events carry them as `causeGuestKernelFault` and `causeHostAddressChange`. For a failed Ubuntu install whose seed error hook uploaded an `installer-fail/` bucket since the step started, `Get-InstallerFailureCause` in [Test.SequenceFailureState.psm1](../../test/modules/Test.SequenceFailureState.psm1) classifies apt's own words as `apt-unreachable`, `package-index-inconsistent`, `apt-fetch-failed`, `apt-error`, or `unclassified` into `causeDetail.installerFailure`, carried flat as `causeInstallerFailure`; `Write-CycleInfraFailure` copies it from the kept record onto the infra event a lab stage sends, which is all the pool receives from that stage. When such a record lists kernel faults or processors that serviced no interrupt, the `wait_timeout` handler in [Test.Remediation.psm1](../../test/modules/Test.Remediation.psm1) names the wedged kernel rather than a slow package mirror and still recommends a retry with backoff. The `failuresBeforeAlert` threshold, the armed latch, and successful rearm streaks gate notifications; the crash streak drives only backoff and the abort. Bounded artifact capture can fail without replacing the original error. Authentication vault keys are reused across cycles and retained after passing and failing results, through `Initialize-CycleAuthVault`.

Before guest diagnostics attempt SSH, failure capture runs
[Test.GuestNetworkCrossCheck.psm1](../../test/modules/Test.GuestNetworkCrossCheck.psm1)
to record the host's reachability of the caching service and guest. It adds that
verdict and available SSH-readiness evidence to `failure_diagnostic` events.
Readiness events from [Test.Ssh.psm1](../../test/modules/Test.Ssh.psm1) identify the
VM and guest. CPU-restart evidence additionally marks its wait advisory and
includes the phase and invocation identities, so a missing diagnostic sample
can be separated from a failed workload; the
[accounting flow](03-data-flows.md#advisory-restart-accounting) shows that path.
A transport failure alone does not establish whether a command ran.
The [Hyper-V driver](../../host/windows.hyper-v/modules/Yuruna.Host.psm1)
additionally saves adapter, address, neighbor, TCP, and worker-event evidence
through `Save-VMNetworkState`, and checkpoint, disk-chain and storage-folder
evidence through `Save-VMStorageState`. These captures explain a failure
without changing its original verdict.

An Ubuntu installer that stalls before the target account accepts SSH leaves
no guest diagnostics, so the recorder in
[ubuntu.server.base.user-data](../../host/vmconfig/ubuntu.server.base.user-data)
uploads a bounded progress snapshot every minute while the live installer runs.
Before attempting SSH, `Copy-FailureArtifactsToStatusLog` in
[Test.RunnerInnerLoop.psm1](../../test/modules/Test.RunnerInnerLoop.psm1)
copies the latest snapshot into the guest's cycle folder as
`installer-progress.log`, unless it is older than the cycle start or the
failed step's start; the [recorder notes](../vmconfig.md#429f3d06-002f)
describe its contents. This capture adds no runner state.

## Durable diagnostic preservation

[Test.DiagnosticPreservation.psm1](../../test/modules/Test.DiagnosticPreservation.psm1) implements `diagnostic-preserve.json`. The failure handler writes the hold before diagnostic capture can throw or hang. The outer checks it both before dispatch and before automatic repair or recovery; the hold therefore survives repository updates and runner restarts.

```mermaid
stateDiagram-v2
    state "Record failure" as complete_guest_step_failure
    state "Preserve failed VM" as diagnostic_preserve_json
    state "Hold outer runner" as wait_diagnostic_vm_preservation
    state "Resume supervision" as invoke_runner_outer_loop
    [*] --> complete_guest_step_failure
    complete_guest_step_failure --> diagnostic_preserve_json: stopOnFailure enabled
    diagnostic_preserve_json --> wait_diagnostic_vm_preservation: Inner exits
    wait_diagnostic_vm_preservation --> wait_diagnostic_vm_preservation: Marker remains
    wait_diagnostic_vm_preservation --> invoke_runner_outer_loop: Operator releases
    wait_diagnostic_vm_preservation --> [*]: Shutdown requested
    invoke_runner_outer_loop --> [*]: Apply normal policy
```

The outer reports `fault` then `paused` while evidence is held. Removing the marker or explicitly setting the Boolean `testCycle.stopOnFailure` to false releases the hold. Missing/unreadable configuration and corrupt/nonregular preservation markers keep it held. A completed failed cycle lacking its expected marker can receive an unknown-VM fallback hold; if that hold cannot be persisted, the outer requests shutdown.

Release returns supervision to its normal outcome policy, which may still include failure backoff before another cycle. A revision change or restart marker alone does not release preservation. Subsequent ordinary cleanup can remove the failed VM after release; [Remove-TestVMFiles.ps1](../../test/Remove-TestVMFiles.ps1) also provides explicit operator cleanup.

## Pause, restart, and cancellation

The status listener in [Invoke-HostServiceRuntime.ps1](../../test/service/Invoke-HostServiceRuntime.ps1), launched by [Start-HostService.ps1](../../test/service/Start-HostService.ps1), serves dashboard controls as runtime flag files; [Test.StatusControlRoute.psm1](../../test/modules/Test.StatusControlRoute.psm1) supplies its bounded request, reply, and worker-launch helpers. [Test.SequenceEngine.psm1](../../test/modules/Test.SequenceEngine.psm1) handles step-boundary pause and restart markers. The inner handles finalization, boundary cleanup, pause, and delay in this separate control view.

```mermaid
stateDiagram-v2
    state "Invoke sequence" as invoke_sequence
    state "Abort and finalize" as remove_guest_vm_quietly
    state "Pause before delay" as wait_cycle_pause_flag_before_delay
    state "Wait cycle delay" as wait_with_progress
    state "Pause after delay" as wait_cycle_pause_flag_after_delay
    [*] --> invoke_sequence
    invoke_sequence --> invoke_sequence: Step pause
    invoke_sequence --> remove_guest_vm_quietly: Restart or exception
    invoke_sequence --> wait_cycle_pause_flag_before_delay: Complete paused cycle
    invoke_sequence --> wait_with_progress: Complete unpaused cycle
    invoke_sequence --> [*]: Failed with stopOnFailure
    remove_guest_vm_quietly --> wait_cycle_pause_flag_before_delay: Pause present
    remove_guest_vm_quietly --> wait_with_progress: No pause
    remove_guest_vm_quietly --> [*]: Third consecutive crash
    wait_cycle_pause_flag_before_delay --> wait_with_progress: Pause cleared
    wait_cycle_pause_flag_before_delay --> [*]: Shutdown requested
    wait_with_progress --> wait_cycle_pause_flag_after_delay: Countdown ends paused
    wait_with_progress --> [*]: Delay or restart
    wait_cycle_pause_flag_after_delay --> [*]: Resume or shutdown
```

The abort state groups best-effort active-VM removal and one-time finalization. Emergency removal and the normal boundary sweep respect diagnostic preservation. The ordinary path seals the run and attempts cleanup before boundary waits; `stopOnFailure` takes its earlier exit. An unhandled exception other than a restart increments the crash streak; at three consecutive crashes the inner exits, and otherwise it waits a jittered backoff (30 seconds doubling to a 300-second cap) that refreshes the step heartbeat before the boundary sweep. Its redacted message and stack are first appended to `outer.log`, so a bootstrap failure that precedes the cycle transcript keeps its origin.

An explicit `break` action in
[Test.SequenceHandler.psm1](../../test/modules/Test.SequenceHandler.psm1) also
holds execution but has its own deadline: the step's `timeoutSeconds`, then
`YURUNA_BREAK_MAX_SECONDS`, then a positive `testCycle.stepTimeoutSeconds`
(2,700 seconds otherwise). Invalid or nonpositive selected values use that fallback.
While held, it refreshes the step heartbeat on a ten-second cadence. Timeout
or marker deletion resumes in place; only an explicit Continue action with
`restoreOnContinue: true` can restore a named existing snapshot. This adds no
persisted runner state.

Step pause refreshes the step heartbeat while waiting before another action. Cycle pause holds at a boundary. Clearing a pre-delay pause permits the configured countdown. A cycle pause armed during countdown is honored after the countdown ends; clearing it then returns without repeating the delay. Pool-wide host control in [hostcontrol.go](../../test/extension/pool-control-service/server/internal/httpsrv/hostcontrol.go) applies the same live pause switches to every pool member, and the [pool page](../../test/extension/pool-control-service/server/internal/httpsrv/web/assets/pools.js) blocks further pool interactions until that fan-out and its status readback finish. That wait adds no runner state, and host repair is deliberately not one of its actions: [hostrepair.go](../../test/extension/pool-control-service/server/internal/httpsrv/hostrepair.go) authorizes each repair per host.

A sequence restart throws `YurunaCycleRestart`; the inner catches it, finalizes once, and follows its exit path. A restart marker during delay ends the wait; the inner verdict still controls subsequent outer failure handling. [Invoke-StartCycleWorker.ps1](../../test/modules/Invoke-StartCycleWorker.ps1) confirms the listener's start-cycle reservation under the lifetime host-operation lock, clears pause/lab controls, requests restart, and performs bounded VM cleanup. It then rechecks runner identity before waking the resident runner or starting an absent one. Ctrl+C sets shared shutdown state; the outer stops an active cycle child's process tree. A `SIGHUP` from a closed terminal or SSH session, or a `SIGTERM`, is written to `runner.exit.json` and then ends the runner as the signal would; the cycle it leaves appears at the next start as the synthetic prior-state transition.

## Watchdog

[Test.RunnerWatchdog.psm1](../../test/modules/Test.RunnerWatchdog.psm1) monitors `runner.stepHeartbeat`, independently of the timer-driven `runner.heartbeat`. This view follows its handlers and files, rather than adding runner enum states.

```mermaid
stateDiagram-v2
    state "Arm watchdog" as start_watchdog
    state "Monitor step heartbeat" as runner_step_heartbeat
    state "Verify inner identity" as get_watchdog_inner_identity_script
    state "Kill process tree" as stop_process
    state "Disarm watchdog" as stop_watchdog
    [*] --> start_watchdog
    start_watchdog --> runner_step_heartbeat: Capture inner identity
    start_watchdog --> stop_watchdog: Inner identity unavailable
    runner_step_heartbeat --> runner_step_heartbeat: Heartbeat within bound
    runner_step_heartbeat --> get_watchdog_inner_identity_script: Heartbeat stale
    runner_step_heartbeat --> stop_watchdog: Inner exits
    get_watchdog_inner_identity_script --> runner_step_heartbeat: Probe inconclusive
    get_watchdog_inner_identity_script --> stop_process: Identity still matches
    get_watchdog_inner_identity_script --> stop_watchdog: Exited or reused
    stop_process --> stop_watchdog: Termination attempted
    stop_watchdog --> [*]: Supervisor cleanup
```

Defaults in `Get-RunnerTunableDefault` in [Test.RunnerOuterLoop.psm1](../../test/modules/Test.RunnerOuterLoop.psm1) are 2,700 seconds for steps, 600 seconds for preamble work, and 30-second polling. `runner.phase` selects the tighter preamble bound until the inner clears it on entering the cycle body; configuration can override or disable the tighter bound. Missing step heartbeats age from watchdog arming. Preamble phases are `bootstrap`, `handoff-preflight` in a preflight chain, `config-gate`, `host-detect`, `host-registration`, `host-driver`, `handoff-barrier` on the first chain after a handoff, `stash-address`, `host-conditions`, `vm-admission`, `host-network`, `service-vm-restore`, `caching-proxy-gate`, and `host-service`; the cycle body briefly re-enters the `config-gate` phase for its project storage gate. Each phase write also appends an `[inner phase]` line with PID and generation to `outer.log`, so a kill stays attributable after `runner.phase` is overwritten. When no inner is found, the watchdog writes `runner.watchdog.lapsed` with the bounds it would have applied, the resident outer guards the cycle with them, and the cycle worker reports the lapse when the inner returns.

### Resident cycle guard

The resident checks the cycle worker's working time and takes over step
heartbeat checks if the inner watchdog lapses. Either guard can stop the
cycle worker and its descendants. [Resident supervision](../../test/modules/Test.RunnerOuterLoop.psm1#L3745)

```mermaid
stateDiagram-v2
    state "Watch cycle worker" as invoke_outer_cycle_dispatch
    state "Guard step heartbeat" as step_outer_heartbeat_guard
    state "Record watchdog stop" as write_outer_stop_record
    state "Stop cycle tree" as stop_yuruna_process_tree
    [*] --> invoke_outer_cycle_dispatch
    invoke_outer_cycle_dispatch --> [*]: Cycle worker returns
    invoke_outer_cycle_dispatch --> step_outer_heartbeat_guard: Watchdog lapses
    invoke_outer_cycle_dispatch --> write_outer_stop_record: Cycle ceiling reached
    step_outer_heartbeat_guard --> [*]: Cycle worker returns
    step_outer_heartbeat_guard --> write_outer_stop_record: Heartbeat stale
    step_outer_heartbeat_guard --> write_outer_stop_record: Cycle ceiling reached
    write_outer_stop_record --> stop_yuruna_process_tree
    stop_yuruna_process_tree --> [*]: Outer fault outcome
```

The outer rereads `testCycle.maxCycleSeconds` for each cycle. The default is
21,600 seconds and 0 disables it. The monotonic clock excludes step and cycle
pauses, lab holds, and debug breaks. Once the cycle publishes its plan, the
ceiling rises to two step timeouts per planned run if that is higher. When the
ceiling expires, the outer attempts to write `runner.watchdog-kill.json` with
class `cycle_killed` and reports an unrecorded outcome with reason
`cycle-ceiling`. When `runner.watchdog.lapsed` appears, the outer uses the
step and preamble bounds it recorded. An expired heartbeat then uses class
`wait_timeout` or `preamble_stall` and reason `resident-watchdog`. Both
outcomes follow the in-cycle failure path to `fault`.

Completed pause polls and lab-health probes refresh the runspace step heartbeat.
A deliberate hold can therefore outlast the step timeout, while a blocked probe
or abandoned hold still ages out. The timer heartbeat alone never excuses a
stalled runspace.

The watchdog captures PID plus process start identity and rechecks before termination. A confirmed exited/reused PID disarms it; an inconclusive probe retries without killing an uncertain target. Stale matching inners and descendants are terminated. Before termination it writes `runner.watchdog-kill.json`, bound to the attempt generation, with failure class `preamble_stall` when a phase is present and `wait_timeout` otherwise. The cycle worker always stops its watchdog in `finally`.

Configuration rejection is `config_gate_failed`, rather than a crash or watchdog
stall. The inner returns the dedicated `EX_CONFIG` exit code 78, so the refusal
stays classified even if evidence cannot be written. After synchronizing the
project and before replacing the last completed cycle, the cycle body also runs
`Invoke-ProjectStorageGate` from
[Test.ConfigPreflight.psm1](../../test/modules/Test.ConfigPreflight.psm1); a
storage-admission refusal finalizes the cycle and takes the same exit.
[Test.RunnerAttemptHistory.psm1](../../test/modules/Test.RunnerAttemptHistory.psm1)
retains each gate run's verdict and transcript, and each outer fault of an
unfinished attempt as `runner-fault.json`, under `runtime/runner-attempts/`;
`runner.configGate.json` points to the latest gate result. The history index is
rebuilt from the retained evidence and bounded to 20 attempts; its
`olderFailures` list keeps, with their evidence, up to 30 older failed attempts
that a later attempt passed after. The cycle worker
deletes the previous `runner.configGate.json` and `runner.watchdog-kill.json`
before each spawn. The outer publishes a separate `runnerFault` with attempt
time, generation, stage, framework commit and evidence paths. The status page
and pool view show the host failure while preserving the previous completed
cycle's verdict, provenance and pass/fail accounting. A successful gate clears the prior attempt fault; a fault
during an unfinished cycle still finalizes that cycle as failed.

The resident opens no cycle, so each attempt's first published fault also queues a
`runner_fault` event in `cycle-events.pending.json`, bounded to 200 events and
512 KiB, with drops reported as `pending_cycle_events_dropped`. The next cycle's
`Start-LogFile` first queues any failed attempt no event carried, marking it
`runner-fault.queued`, then drains the queue ahead of `cycle_start`. Each event's
identifier comes from the attempt generation, so a redelivered copy is one event
to a consumer.

## Recovery and host repair

The outer uses `Invoke-OuterRecovery` to choose actions from the recovery
ledger when `testCycle.autoRemediation.enabled` is on. The default is off.
The startup sweep handles stale state independently. An applied repair can
bypass ordinary backoff and use the next cycle for verification.
[Recovery ledger](../../test/modules/Test.RecoveryLedger.psm1),
[outer supervision](../../test/modules/Test.RunnerOuterLoop.psm1#L1157),
[startup recovery](../../test/modules/Test.Recovery.psm1)

The ordinary failure pause defaults to one hour. Every 30 seconds it checks
the configured framework upstream tip, the project tip, and local configuration
changes. A restart request, an enabled bounded repair, or the deadline can
release the pause. The outer reads settings through
`Get-YurunaConfigContent -Id test-config -LastGoodOnError`, so a malformed save
warns and retains the last parsed recovery and timeout settings. From the third
consecutive stall in the same preamble phase, the pause widens up to eight
times its length while retaining early-release triggers. A passing cycle or
a failure outside a preamble stall resets the streak. If a configuration gate
refuses the cycle and every structured failure is transient network-related,
the hold starts at 120 seconds and doubles to 15 minutes while consecutive
holds expire without recovery. It probes repository access every 30 seconds
and can release when every required source answers, configuration changes, or
a restart is requested. [Failure pause and configuration reads](../../test/modules/Test.RunnerOuterLoop.psm1),
[configuration store](../../automation/Yuruna.Configuration.psm1)


With automatic remediation enabled, a failure pause also runs the registered
checks in [Test.RecoveryProbe.psm1](../../test/modules/Test.RecoveryProbe.psm1)
from [Test.RunnerOuterLoop.psm1](../../test/modules/Test.RunnerOuterLoop.psm1),
through the bounded child process
[Invoke-RecoveryProbe.ps1](../../test/modules/Invoke-RecoveryProbe.ps1).
`hypervisor_unresponsive` and `host_network_degraded` are probed every 300
seconds, and `pool_storage_full` every 600 seconds; each child has a 180-second
limit. Only a completed exit 0 can end the pause, through the recovery ledger.
A timeout, failed launch, or inconclusive answer keeps it held. The separate
`end_failure_pause_early` shortcut first waits one poll interval and doubles
that wait after each use, to a 15-minute cap. Both shortcuts honor the failure
class's rolling 24-hour runner-minute budget in
[Test.RecoveryActions.psm1](../../test/modules/Test.RecoveryActions.psm1).

```mermaid
stateDiagram-v2
    state "Failure pause" as test_runner_outer_loop_psm1
    state "Run registered probe" as invoke_recovery_probe
    state "Check recovery ledger" as invoke_recovery_action
    state "Resume supervision" as invoke_runner_outer_loop
    [*] --> test_runner_outer_loop_psm1
    test_runner_outer_loop_psm1 --> invoke_recovery_probe: Enabled and probe due
    invoke_recovery_probe --> test_runner_outer_loop_psm1: Not cleared or inconclusive
    invoke_recovery_probe --> invoke_recovery_action: Confirmed cleared
    invoke_recovery_action --> test_runner_outer_loop_psm1: Budget spent or refused
    invoke_recovery_action --> invoke_runner_outer_loop: Applied
    invoke_runner_outer_loop --> [*]: Dispatch next cycle
```

Host repair uses [Test.HostRepair.psm1](../../test/modules/Test.HostRepair.psm1), [Test.HostRepairTrigger.psm1](../../test/modules/Test.HostRepairTrigger.psm1), and the runner-gate dispatch and handoff preflight/barrier handlers in both runner loops. The view below shows the existing dispatch roles; preflight and the ordinary barrier run in separate fresh cycle chains.

```mermaid
stateDiagram-v2
    state "Resolve dispatch" as resolve_outer_runner_gate_dispatch
    state "Hold dispatch" as write_outer_runner_gate_hold
    state "Handoff preflight" as invoke_yuruna_handoff_preflight
    state "Wait held controls" as wait_yuruna_held_control_barrier
    state "Ordinary cycle" as invoke_runner_inner_cycle
    [*] --> resolve_outer_runner_gate_dispatch
    resolve_outer_runner_gate_dispatch --> write_outer_runner_gate_hold: Gate blocks dispatch
    resolve_outer_runner_gate_dispatch --> invoke_yuruna_handoff_preflight: Valid handoff
    resolve_outer_runner_gate_dispatch --> wait_yuruna_held_control_barrier: Barrier pending
    resolve_outer_runner_gate_dispatch --> invoke_runner_inner_cycle: Open ordinary gate
    write_outer_runner_gate_hold --> resolve_outer_runner_gate_dispatch: Recheck admission
    invoke_yuruna_handoff_preflight --> write_outer_runner_gate_hold: Readiness failed
    invoke_yuruna_handoff_preflight --> wait_yuruna_held_control_barrier: Verified release
    wait_yuruna_held_control_barrier --> wait_yuruna_held_control_barrier: Operator controls held
    wait_yuruna_held_control_barrier --> invoke_runner_inner_cycle: Controls released
    wait_yuruna_held_control_barrier --> [*]: Shutdown or exhaustion
    invoke_runner_inner_cycle --> [*]: Ordinary outcome
```

Closed, recovery-pending, handoff, or unreadable gates prevent ordinary pulls, spawns, and sweeps. An earlier private root that has not been moved yet (`migration-pending`) or that remains beside the current one (`migration-conflict`) reads as unknown and holds every spawn, and a normal [Start-TestRunner.ps1](../../test/Start-TestRunner.ps1) start refuses until it is resolved. A valid handoff admits a preflight inner, which probes the host from its final process ancestry and writes a readiness acknowledgment without ordinary Git, VM, control-sweep, or status-document work. The repair worker, a host update's runner start, or the resident outer validates that acknowledgment before release. Failed preflight holds again; it is not counted as an ordinary failed test.

The outer can re-ensure the host service when a held gate is proven orphaned
and has no live handoff, keeping the dashboard's recovery controls reachable.
That exception does not release cycle dispatch. On a normal
[Start-TestRunner.ps1](../../test/Start-TestRunner.ps1) start, an orphaned
unfinished repair whose owner predates this boot can also launch
[Invoke-HostRepair.ps1](../../test/lab/Invoke-HostRepair.ps1) with `-Resume`
once per boot and request. The normal start still refuses; the repair's
verified handoff owns restarting the runner. If the repair still finds a hung
hypervisor and no applicable restart or reboot rung ran, its summary names the
provider's manual remedy; another resume alone only repeats the probe.
A gate that the host controller closed belongs to a host update: the boot
resume leaves it to the controller, and the refused start names that update.

The first ordinary chain after a handoff adopts preserved pause and lab-hold controls before VM mutation. It refreshes the step heartbeat and waits for their normal consumers; it does not delete pause flags to force progress. The normal lab-health gate handles lab-hold release or exhaustion.

Manual repair rungs are provider-specific and further constrained by qualification, privilege, and session requirements. The current automatic-repair qualification table disables unattended repair for every provider, and `testCycle.autoRepairAfterStalls` defaults to zero. Declared but unavailable repair rungs are not implied operational paths in this diagram.

## Host update

**Update host** on the Diagnostics page, sent through the status listener's `host-update` route in [Invoke-HostServiceRuntime.ps1](../../test/service/Invoke-HostServiceRuntime.ps1), and [Invoke-HostUpdate.ps1](../../test/lab/Invoke-HostUpdate.ps1) each queue one request row in the journal of [Test.HostOperationJournal.psm1](../../test/modules/Test.HostOperationJournal.psm1). The host controller, [Invoke-HostUpdateController.ps1](../../test/lab/Invoke-HostUpdateController.ps1), claims the row and walks the scope's phases in [Test.HostUpdate.psm1](../../test/modules/Test.HostUpdate.psm1); it drains in its own process and runs every other phase as a detached [Invoke-HostUpdateStep.ps1](../../test/lab/Invoke-HostUpdateStep.ps1) child from [Test.HostUpdateStep.psm1](../../test/modules/Test.HostUpdateStep.psm1). A shim starts the controller from a private snapshot of the framework code that each host's Enable-TestAutomation deploys. On Ubuntu KVM, [Enable-TestAutomation.ps1](../../host/ubuntu.kvm/Enable-TestAutomation.ps1) installs [yuruna-host-controller.service](../../host/ubuntu.kvm/host-controller/yuruna-host-controller.service), which starts [yuruna-host-controller-shim.sh](../../test/lab/yuruna-host-controller-shim.sh); on Windows, [Enable-TestAutomation.ps1](../../host/windows.hyper-v/Enable-TestAutomation.ps1) registers the scheduled task `Yuruna Host Controller` from [yuruna-host-controller.task.xml](../../host/windows.hyper-v/host-controller/yuruna-host-controller.task.xml), which starts [yuruna-host-controller-shim.ps1](../../test/lab/yuruna-host-controller-shim.ps1); on macOS, [Enable-TestAutomation.ps1](../../host/macos.utm/Enable-TestAutomation.ps1) registers nothing, and an ordinary [Start-TestRunner.ps1](../../test/Start-TestRunner.ps1) start from the desktop session starts the shell shim in a `tmux` or `screen` session of its own, so nothing starts that controller again before the next ordinary runner start. With no controller holding its lock, a request is refused with nothing queued. Every host type declares the `restart` and `full` scopes; `full` adds `install`, `upgrade_pwsh` (Windows only) and `enable` after `update_source`, a host lists it only while the controller's elevation probe passes, and a scope the host does not list is refused as `scope_unavailable`. The view groups the six journaled phases of the `restart` scope, and folds the `full` scope's three phases into `Update source`: preflight is the entry guard, and `start_listener` and `start_runner` are folded into the transitions out of `Update source`.

```mermaid
stateDiagram-v2
    state "Drain cycle" as invoke_host_update_drain
    state "Stop runner" as invoke_host_update_step_stop_runner
    state "Update source" as invoke_host_update_step_update_source
    state "Restore runner" as invoke_host_update_restore
    state "Recover on backoff" as invoke_host_update_recovering
    state "Write verdict" as complete_host_update_operation
    [*] --> invoke_host_update_drain: Preflight passed
    [*] --> complete_host_update_operation: Preflight refused
    invoke_host_update_drain --> invoke_host_update_step_stop_runner: Drained or drain now
    invoke_host_update_drain --> complete_host_update_operation: Timeout or refusal
    invoke_host_update_step_stop_runner --> invoke_host_update_step_update_source: Runner stopped
    invoke_host_update_step_stop_runner --> complete_host_update_operation: Stop failed
    invoke_host_update_step_update_source --> complete_host_update_operation: Started or none planned
    invoke_host_update_step_update_source --> invoke_host_update_restore: Pull, install, enable failed
    invoke_host_update_step_update_source --> invoke_host_update_recovering: Start failed or mismatch
    invoke_host_update_restore --> complete_host_update_operation: Runner restored
    invoke_host_update_restore --> invoke_host_update_recovering: Restore failed
    invoke_host_update_recovering --> invoke_host_update_recovering: Retry after backoff
    invoke_host_update_recovering --> complete_host_update_operation: Started or released
```

Preflight refuses, changing nothing, on an unqualified lock file system, an unverified home, a held one-shot lease, a diagnostic preservation hold, on macOS a desktop session the started runner could not use, for the `full` scope missing elevation, or, when a runner is to start again, an invalid launch record or missing runner elevation. The drain closes the runner gate under the controller's role, so the resident runner holds at its next gate site, and waits until no resident runs, no cycle process is seen at two consecutive checks, or the cycle is seen parked on a cycle pause twice; `drainSeconds` bounds the wait, and `-Drain now`, offered only by the local command, skips it. A diagnostic hold or a held one-shot lease during the drain also refuses. Stopping identity-checks each inner, cycle, and resident process; a survivor ends the update as `stop_failed`, with the gate open. A failed pull, a commit that does not match `-ExpectCommit`, or a failed `install` or `enable` phase restores the listener and then the runner on the checkout as it is, ending as `failed_restored`; a row that took over a recovering update's stopped runner restores instead of ending on a refusal. A step-protocol change in the pulled code restarts the controller on a new snapshot (exit 75), which continues from the journal, or enters recovery when no snapshot can be staged; an `install` that replaced PowerShell stops the listener and also exits 75, so the shim starts the same snapshot on the new PowerShell, and on Windows the shim runs a pending PowerShell upgrade between two controller runs (exit 77), whose failure is only a remark.

The runner start goes through `Invoke-YurunaRunnerHandoffResume` in [Test.SingleInstance.psm1](../../test/modules/Test.SingleInstance.psm1), so the restarted runner passes the handoff preflight and barrier of the view above; a failed start enters recovery, unless the `install` phase reported that Windows must restart, which ends the update as `reboot_required` with no retry. Recovery retries the source update with the snapshot's own step script and then the starts, after 5, 10, and then every 15 minutes, until the runner starts, a new request takes it over and it ends as `superseded`, or `Invoke-HostUpdate.ps1 -Release` ends it as `released`. A step child that ends without a result, or at its phase's bound, is interrupted; outside recovery the phase starts at most three times before it fails as `step_interrupted`. A stopped controller ends as if killed, with no restore and no new phase; the shim starts another, which continues from the journal. The gate is opened before any verdict is written, and a listener that did not start remains on the verdict as debt. Host update adds no runner state.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.11

[Architecture](../architecture.md) | [Design overview](README.md)
