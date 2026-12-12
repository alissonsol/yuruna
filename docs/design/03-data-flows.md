# Runtime data flows

This page traces the data exchanged during deployment, guest tests, artifact fetches, configuration edits, and host operations.

[Yuruna Architecture](../architecture.md) defines the capabilities and phase model. Each view below shows at most seven participants or boxes; grouped tools and optional paths are identified in the surrounding prose.

## Three-phase deployment

The phases are separate commands whose caller supplies their order. The project's [website workload](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/ubuntu.server.26/ubuntu.server.26.workload.k8s.website.sh) invokes [Set-Resource.ps1](../../automation/Set-Resource.ps1), [Set-Component.ps1](../../automation/Set-Component.ps1), and [Set-Workload.ps1](../../automation/Set-Workload.ps1) in this order. Their implementing modules are [Yuruna.Resource.psm1](../../automation/Yuruna.Resource.psm1), [Yuruna.Component.psm1](../../automation/Yuruna.Component.psm1), and [Yuruna.Workload.psm1](../../automation/Yuruna.Workload.psm1). Each tool participant groups its remote cloud, registry, or cluster exchanges.

```mermaid
sequenceDiagram
    participant config-cloud as config/cloud
    participant set-resource-ps1 as Set-Resource.ps1
    participant tofu as OpenTofu
    participant set-component-ps1 as Set-Component.ps1
    participant docker as Docker
    participant set-workload-ps1 as Set-Workload.ps1
    participant helm as Helm
    set-resource-ps1->>config-cloud: Read resources.yml
    set-resource-ps1->>tofu: Initialize and plan
    set-resource-ps1->>config-cloud: Record resource ownership
    set-resource-ps1->>tofu: Apply saved plan
    set-resource-ps1->>tofu: Read JSON outputs
    tofu-->>set-resource-ps1: Resource outputs
    set-resource-ps1->>config-cloud: Write resources.output.yml
    set-component-ps1->>config-cloud: Read components.yml
    set-component-ps1->>config-cloud: Read resources.output.yml
    set-component-ps1->>docker: Build tag push
    set-workload-ps1->>config-cloud: Read workloads.yml
    set-workload-ps1->>config-cloud: Read resources.output.yml
    set-workload-ps1->>helm: Lint local chart
    set-workload-ps1->>helm: Upgrade install atomic
    helm-->>set-workload-ps1: Output and exit
```

Resources run a planning pass followed by an application pass. Before applying each resource, the module atomically saves an ownership entry in `config/<cloud>/resources.output.yml`; successful output collection replaces that entry. A failed apply can therefore leave a partial manifest that still identifies owned resources. The normal apply uses the saved plan; a missing plan falls back to a refreshing apply, which is never retried because it is not idempotent after a partial apply. `tofu init` runs through `Invoke-TofuInitWithRetry` in [Yuruna.Retry.psm1](../../automation/Yuruna.Retry.psm1), which calls `Invoke-WithYurunaRetry` with a 30-minute `-WindowSeconds` and a two-minute backoff cap: no attempt starts after the window closes, the last backoff is shortened to end as it closes, and the `retry_exhausted` event then reports the attempts made as its allowance.

Components and workloads each flatten resource outputs verbatim into their variable sets. Workloads can fall back to `config/resources.output.yml` when the cloud-specific file is absent. There is no component-output manifest. The diagram shows local chart deployment through `helm upgrade --install --atomic`; the workload module also handles configured `kubectl`, Helm-command, and shell deployments. Set-Workload checks and switches the kubectl context and restores the operator's context afterward. Before an upgrade, a release stuck in a `pending-*` state is rolled back, or uninstalled without hooks.

The diagram shows a full run. Each phase runs through `Invoke-YurunaDeployPhase` in [Yuruna.DeployLedger.psm1](../../automation/Yuruna.DeployLedger.psm1), which records outcomes in `.yuruna/<config>/deploy-ledger.json`. A retry skips a passed phase when a later phase failed after it, its input hash and outputs still hold, and it has not already been skipped since passing. The workloads phase passing deletes the ledger.

## Guest test cycle

[Start-TestRunner.ps1](../../test/Start-TestRunner.ps1) runs the persistent outer supervisor. [Test.RunnerOuterLoop.psm1](../../test/modules/Test.RunnerOuterLoop.psm1) starts a fresh [Invoke-TestCycleRunner.ps1](../../test/modules/Invoke-TestCycleRunner.ps1), which starts a fresh [Invoke-TestRunnerInnerLoop.ps1](../../test/modules/Invoke-TestRunnerInnerLoop.ps1). The inner participant groups [Test.RunnerInnerLoop.psm1](../../test/modules/Test.RunnerInnerLoop.psm1) and its sequence modules; provider calls follow [Yuruna.Host.Contract.psm1](../../host/Yuruna.Host.Contract.psm1).

```mermaid
sequenceDiagram
    participant test-runner-inner-loop-psm1 as Inner runner
    participant yuruna-host-contract-psm1 as Host provider
    participant guest-vm as Guest VM
    participant test-ocr-engine-psm1 as OCR engines
    participant status-json as Status and evidence
    participant start-host-service-ps1 as Host service
    participant test-notify-psm1 as Notification extension
    test-runner-inner-loop-psm1->>yuruna-host-contract-psm1: Create and start
    yuruna-host-contract-psm1->>guest-vm: Define and boot
    loop Sequence steps
        alt Console action
            test-runner-inner-loop-psm1->>yuruna-host-contract-psm1: Capture console
            yuruna-host-contract-psm1-->>test-runner-inner-loop-psm1: Screenshot
            test-runner-inner-loop-psm1->>test-ocr-engine-psm1: Recognize screenshot
            test-ocr-engine-psm1-->>test-runner-inner-loop-psm1: Text by engine
            test-runner-inner-loop-psm1->>test-runner-inner-loop-psm1: Match expected text
            test-runner-inner-loop-psm1->>yuruna-host-contract-psm1: Send console input
            yuruna-host-contract-psm1->>guest-vm: Keys and text
        else SSH action
            test-runner-inner-loop-psm1->>guest-vm: Execute through SSH
            guest-vm-->>test-runner-inner-loop-psm1: Output and exit
        else Host-observed shutdown
            test-runner-inner-loop-psm1->>yuruna-host-contract-psm1: Stop without force
            yuruna-host-contract-psm1->>guest-vm: Shutdown request
            loop Until stopped or timeout
                test-runner-inner-loop-psm1->>yuruna-host-contract-psm1: Poll state and frame
                test-runner-inner-loop-psm1->>test-ocr-engine-psm1: Recognize frame
            end
            opt Still running at timeout
                test-runner-inner-loop-psm1->>status-json: Save shutdown evidence
                test-runner-inner-loop-psm1->>yuruna-host-contract-psm1: Force off if allowed
            end
        end
        opt Fetch step
            guest-vm->>start-host-service-ps1: Fetch repository payload
            start-host-service-ps1-->>guest-vm: Payload bytes
        end
        test-runner-inner-loop-psm1->>status-json: Write progress evidence
    end
    start-host-service-ps1->>status-json: Read status artifacts
    status-json-->>start-host-service-ps1: Status and evidence
    opt VM not preserved
        test-runner-inner-loop-psm1->>guest-vm: Release DHCP lease
        test-runner-inner-loop-psm1->>yuruna-host-contract-psm1: Force stop remove
    end
    opt Alert armed at threshold
        test-runner-inner-loop-psm1->>test-notify-psm1: Failure and evidence
        test-notify-psm1->>status-json: Record delivery outcome
    end
```

[Test.SequenceEngine.psm1](../../test/modules/Test.SequenceEngine.psm1) drives console actions and expected-text checks; [Test.OcrEngine.psm1](../../test/modules/Test.OcrEngine.psm1) supplies enabled, available OCR engines. [Test.Ssh.psm1](../../test/modules/Test.Ssh.psm1) executes SSH sequences. [Test.SequenceHandler.psm1](../../test/modules/Test.SequenceHandler.psm1) registers the step actions. `stopVm` requests shutdown through the driver's `Stop-VM -NoForce`, polls `Get-VMState`, and saves console frames with OCR sidecars while it waits; a guest that ignores the request fails as `vm_not_stopped` with that evidence unless `forceOnTimeout` forces it off and records a degradation. `startVm` waits for the same host-observed stopped state; a declared `failurePatterns` match on a frame saved during that wait ends it at once as `pattern_matched_failure` with the frame as evidence, which the UTM Ubuntu install power-off waits declare for `install_fail.crash`, the installer's error text, and its shell prompt. `inputTextAndEnter` with `acknowledgeWithinSeconds` fails as `input_lost` when the console frame does not change. Each sequence records `firstGuestSilenceUtc` and `firstGuestSilenceSource` from the first silence it observes. On Hyper-V, COM1 output is captured during the cycle and saved as `serial-console.log` on failure, and macOS UTM hosts capture the guest's PL011 serial port the same way. The base configuration sets `ForwardToConsole=no`; the Ubuntu Hyper-V and UTM overlays instead install `yuruna-serial-journal.service`, which copies syslog, journal, and stdout entries to the UART, so a UART that stops draining blocks that service rather than journald, and `sudo` and `sshd` behind it. Hyper-V's `Start-VM` stops the previous boot's reader before starting the VM and arms a new one afterward; UTM arms its reader before power-on, because QEMU drops output while no client is attached, and reuses a reader whose port did not change, skipping one whose process is already dead; a stop requests it on a pool thread, waits 5 seconds, then kills the reader by the process identity it announced. `serial-console.info.txt` records `lastByte`, the capture's last write time, on both. On Hyper-V a failed step's record also reads that capture from the step's start mark for the guest kernel's lockup, RCU stall, hung-task, oops, and panic reports (`causeDetail.guestKernelFault`), names a display driver whose page flips time out as `displayStall`, a reading that alone adds no kernel-fault kind or failure class, judges console timestamps against the VM's creation time to name a clock jump, and, on every host, lists the host's own address moves during the step (`causeDetail.hostAddressChanges`); `serial-console.kernel.json` re-reads the saved log once the capture closes. The fetch completion wait, which passes `-EndOnGuestLivelock` directly, and the waits a retry block marks `endWaitOnGuestLivelock` (its login waits, its `stepsAfterVmRestart` waits, and the ARM64 Hyper-V installer confirmation) end early on a livelock verdict, and on Hyper-V on a kernel fault report the serial console received after the wait began, once one processor has serviced no interrupt for 180 seconds or, for the fetch completion wait, which names the step recorder's upload, once the console text and that upload have both stayed unchanged for 180 seconds (`causeDetail.guestKernelStallEnd`, whose `basis` names the rule), and a wait that ends so, or on a livelock verdict with processor readings, files the step as `guest_kernel_stalled`. [Startup stall cold restart](#startup-stall-cold-restart) shows the bounded recovery inside a start sequence's login wait.

`tapOn` is the pointer form of a console action: `Invoke-TapOn` in [Test.SequenceEngine.psm1](../../test/modules/Test.SequenceEngine.psm1) finds the label in the recognized frame and calls the provider's `Send-Click`, which [Test.Transport.psm1](../../test/modules/Test.Transport.psm1) implements with `SetCursorPos` and `mouse_event` in the vmconnect window on Hyper-V, CGEvent on UTM, and QEMU monitor `input-send-event` through `virsh` on KVM; a retry never repeats a click whose delivery is uncertain. The SSH start sequences, such as [start.guest.ubuntu.server.26.ssh.yml](../../test/sequences/start.guest.ubuntu.server.26.ssh.yml), drive the installer by blind key injection: they dismiss GRUB and type the autoinstall confirmation on a timer. Their `sshWaitReady` step, given `currentPassword` and `newPassword`, rotates the seed's expired password over SSH once and keeps waiting, and `authentication.SetPassword` stores the new password in the vault only after `sshExec` proves the login.

Fetch steps, typed at the console or run over SSH, execute fetch-and-execute.sh in the guest, which downloads repository payloads from the host service with a runner-supplied digest; [Guest fetch source routing](#guest-fetch-source-routing) shows its fallbacks. Unless the step is sensitive, its context names `E_RECORDER_PATH`, and the guest's recorder POSTs evidence to that `diagnostics/` path on the host service. Process samples default to every 30 seconds, bounded to 240 samples and 7200 seconds; the kernel uploader sends on change or every 60 seconds. Samples include journal clients with their ages and wait channels, the `dev-log` socket queue, and `/proc/tty/driver/serial`. The collector probes `sudo -n` with a one-second bound; a hang records `recorderPrivilege=sudo-unresponsive` and collection continues unprivileged. A sensitive step uploads nothing, so the whole-guest silence rule is off there. A failed Ubuntu install's error hook in [ubuntu.server.base.user-data](../../host/vmconfig/ubuntu.server.base.user-data) PUTs its own bucket to `/log-upload/installer-fail/<hostname>/<UTC>/` on the host service: the mounts, a network snapshot that probes the proxy baked into the seed, curtin's archive and the installer logs, and apt's error lines extracted from that archive into `installer-cause.txt`. `Get-InstallerFailureCause` in [Test.SequenceFailureState.psm1](../../test/modules/Test.SequenceFailureState.psm1) reads the newest bucket written since the step started into `causeDetail.installerFailure` (`kind`, `summary`, `missingPackages`, `lines`, `artifacts`) and the `causeInstallerFailure` event field, which the infra event a lab stage sends also carries, since that event is all the pool receives from those hosts. Failed guests keep screenshots, OCR sidecars, and bounded failure diagnostics in the cycle folder; a passed guest's screen ring buffer is discarded at teardown. Teardown applies to passed guests and to failed guests unless `stopOnFailure` preserves the VM for inspection. [Test.Status.psm1](../../test/modules/Test.Status.psm1) writes status documents; the separate HTTP process [Invoke-HostServiceRuntime.ps1](../../test/service/Invoke-HostServiceRuntime.ps1), launched by [Start-HostService.ps1](../../test/service/Start-HostService.ps1), reads them and serves artifacts to browsers.

While the Ubuntu live installer runs, an early command in [ubuntu.server.base.user-data](../../host/vmconfig/ubuntu.server.base.user-data) starts `yuruna-installer-progress`, which about every 60 seconds, for at most two hours, PUTs a bounded, redacted snapshot of the process tree, apt wait state, network state, and recent installer log lines to `/log-upload/installer-progress/<vmName>/latest.log` on the host service; `late-commands` stop it before provisioning. When a step fails, `Copy-FailureArtifactsToStatusLog` in [Test.RunnerInnerLoop.psm1](../../test/modules/Test.RunnerInnerLoop.psm1) copies a snapshot written since the later of the cycle's and the failed step's start beside the failure artifacts as `installer-progress.log`, so an install that hangs before SSH still leaves evidence.

Events raised while no cycle is open wait in `cycle-events.pending.json` in the runtime directory, bounded to 200 events and 512 KiB; past a bound the oldest are dropped and counted. The outer queues one `runner_fault` per failed attempt generation. The boot recovery sweep in [Test.Recovery.psm1](../../test/modules/Test.Recovery.psm1) queues `boot_recovery_completed`, plus `host_restart` for an orphaned cycle the host restarted under, and saves `host-restart.json` and `host-restart.txt` in that cycle's folder; for a cycle whose runner a recorded signal ended on a host that has not rebooted since it queues `runner_ended_by_signal` and saves `runner-signal.json` and `runner-signal.txt`. Each runner records how it was started (process, host boot time, SSH session, terminal program, multiplexer, and parent processes) in `runner.session.json` through `Register-YurunaRunnerExitRecord` in [Test.SingleInstance.psm1](../../test/modules/Test.SingleInstance.psm1), and its SIGHUP and SIGTERM handlers write the signal to `runner.exit.json` before it ends the process; the sweep reads both before clearing `runner.pid`, so `boot_recovery_completed` carries them as `previousRunner` with a `hostRestarted` verdict, and `/control/runner-status` reports them as `lastExit` while the runner is gone. As each cycle opens, `Start-LogFile` in [Test.Log.psm1](../../test/modules/Test.Log.psm1) calls `Add-PendingRunnerAttemptFault`, which queues in time order any fault in `runner-attempts/index.json` that finished after the newest passed attempt of another generation and that no runner queued and no recent stream carries. It then calls `Send-PendingCycleEvent`, which writes the queue oldest first ahead of `cycle_start`, each event keeping its timestamp and `eventId`, preceded by `pending_cycle_events_dropped` for any loss.

[Test.Notify.psm1](../../test/modules/Test.Notify.psm1) dispatches configured notification extensions at cycle end. The `failuresBeforeAlert` threshold, the armed latch, and the `successesBeforeRearm` streak gate delivery; the crash counter only drives backoff and the abort. Cycle-failure sends are synchronous, and each outcome is recorded in `notification.delivery.json`; notification failure does not replace the test verdict. [Lifecycle state](04-lifecycle-state.md) explains retries, cleanup, and durable diagnostic preservation.

## Startup stall cold restart

The Ubuntu [start sequence](../../test/sequences/start.guest.ubuntu.server.26.yml) wraps first login and its password-change prompts in `retry` steps with `restartVmBeforeRetry: coldPowerCycle`. The `retry` handler in [Test.SequenceHandler.psm1](../../test/modules/Test.SequenceHandler.psm1) runs the inner steps, and `Invoke-SequenceColdPowerCycle` restarts the guest through the provider contract. The first-login participant groups `Wait-ForText` in [Test.SequenceEngine.psm1](../../test/modules/Test.SequenceEngine.psm1), its OCR engines, and the sequence handler's `passwdPrompt` action. The evidence participant groups `Save-StepFailureEvidence` in [Test.Log.psm1](../../test/modules/Test.Log.psm1) and the cycle event stream.

```mermaid
sequenceDiagram
    participant test-sequence-handler-psm1 as Retry handler
    participant test-sequence-engine-psm1 as First-login steps
    participant yuruna-host-contract-psm1 as Host provider
    participant guest-vm as Guest VM
    participant status-json as Status and evidence
    loop Up to three attempts
        test-sequence-handler-psm1->>test-sequence-engine-psm1: Run first-login steps
        loop Until text or deadline
            test-sequence-engine-psm1->>yuruna-host-contract-psm1: Capture console
            opt Second opinion needed
                test-sequence-engine-psm1->>yuruna-host-contract-psm1: Read console second opinion
            end
        end
        opt Password prompt matched
            test-sequence-engine-psm1->>yuruna-host-contract-psm1: Send protected entry
            yuruna-host-contract-psm1->>guest-vm: Protected input
        end
        test-sequence-engine-psm1-->>test-sequence-handler-psm1: Passed, timeout, or stall
        opt Attempt failed
            test-sequence-handler-psm1->>status-json: Save startup diagnostics
            test-sequence-handler-psm1->>status-json: Emit retry_attempt event
            opt Attempts remain
                alt Restart permitted
                    test-sequence-handler-psm1->>yuruna-host-contract-psm1: Force stop and confirm
                    yuruna-host-contract-psm1->>guest-vm: Power off
                    opt Installer still running
                        test-sequence-handler-psm1->>yuruna-host-contract-psm1: Select installer media
                    end
                    test-sequence-handler-psm1->>yuruna-host-contract-psm1: Start and reconnect console
                    yuruna-host-contract-psm1->>guest-vm: Cold boot
                    test-sequence-handler-psm1->>status-json: Emit retry_vm_restart event
                    test-sequence-handler-psm1->>test-sequence-engine-psm1: Run recovery steps
                else Restart refused
                    test-sequence-handler-psm1->>status-json: Emit retry_suppressed event
                end
            end
        end
    end
```

Cold restart is accepted only on the Hyper-V, KVM, and UTM providers. Its observation prefix permits non-sensitive Enter presses, waits of at most 60 seconds, and one final login `waitForTextWithNudge`; an optional tail must be the exact five-prompt first-login password flow. Recovery steps remain limited to short waits or installer confirmation. Attempts are capped at three, and a passed attempt ends the block. Login waits receive `endWaitOnGuestLivelock` and `endWaitOnDisplayStall`; the admitted password prompts receive only the display-stall end. The display-stall end applies when a driver named in `DisplayStallEndDrivers` (`hyperv_drm` or `virtio_gpu`) has reported at least six page-flip timeouts on the serial console since the wait began, spanning at least 20 seconds, the newest within 30 seconds of the console's newest record, while the console the wait reads, readable or blank, has stayed unchanged for 30 seconds; the failed-attempt record and `retry_vm_restart` carry it as `guestDisplayStall`, and the failure record as `causeDetail.guestDisplayStallEnd`. Only the Hyper-V driver exports the live serial reader this end needs, so it ends waits on Hyper-V guests only. When every frame shows QEMU's `Display output is not active` for the livelock minimum, the wait asks the driver's `Get-VMConsoleSecondOpinion` and ends early on a `guest-wedged` verdict. An exhausted console-repair budget also requests that opinion. Only the Hyper-V and UTM drivers provide it. The Hyper-V kernel-stall end described under [Guest test cycle](#guest-test-cycle) applies to the login waits through its processor rule only: they name no recorder upload, so they never end as `guest-silent`.

A failed attempt saves frames with a diagnostic record holding the VM state and second opinion. A restart then requires that evidence, a login OCR timeout or an admitted password prompt whose wait ended on a display stall before its next entry was sent, no matched failure pattern or console flood, and installer-media selection when the failed wait recorded an installer stage or Subiquity output shows an unfinished install. A failure while typing or after the password-change block cannot replay credentials. The restart stops the VM with `Stop-VMForce`, confirms `stopped`, optionally calls `Set-VMInstallerMediaFirstBoot`, starts it, confirms `running`, and calls `Restart-VMConsole`. Any unconfirmed phase fails the step with its `reasonCode`. Declared `stepsAfterVmRestart` run only after a confirmed restart, and an exhausted retry emits `retry_exhausted` with the deepest inner failure class. The classifier in [Test.SequenceFailureState.psm1](../../test/modules/Test.SequenceFailureState.psm1) records a serial-backed display-stall end as `guest_display_stalled` with `restart_from_snapshot` and `pause_and_inspect`, and the retry handler in [Test.SequenceHandler.psm1](../../test/modules/Test.SequenceHandler.psm1) keeps that class as the inner class after retry exhaustion; explicit guest failure statements and kernel-stall evidence retain precedence. A host input fault that would repeat identically suppresses further attempts as `deterministic-input-fault`.

## Advisory restart accounting

The `saveGuestClockSnapshot` action in
[Test.SequenceHandler.psm1](../../test/modules/Test.SequenceHandler.psm1) records
processor-restart evidence for Linux guests on native ARM64 Hyper-V hosts.
`Save-GuestCpuRestartEvidence` in
[Test.Diagnostic.psm1](../../test/modules/Test.Diagnostic.psm1) groups host
context, bounded SSH collection, and the guest clock snapshot. The readiness
participant is `Wait-SshReady` in [Test.Ssh.psm1](../../test/modules/Test.Ssh.psm1);
the final participant is the event stream written through
[Test.Log.psm1](../../test/modules/Test.Log.psm1).

```mermaid
sequenceDiagram
    participant test-sequence-handler-psm1 as Sequence handler
    participant test-diagnostic-psm1 as Evidence collector
    participant test-ssh-psm1 as SSH helper
    participant guest-vm as Guest VM
    participant cycle-events-ndjson as Cycle events
    test-sequence-handler-psm1->>test-diagnostic-psm1: Sample restart phase
    opt After processor restart
        test-diagnostic-psm1->>test-ssh-psm1: Wait for login
        test-ssh-psm1->>guest-vm: Probe SSH readiness
        guest-vm-->>test-ssh-psm1: Answer or timeout
        opt Readiness wait failed
            test-ssh-psm1->>cycle-events-ndjson: Emit ssh_handshake_failed
        end
        test-ssh-psm1-->>test-diagnostic-psm1: Readiness verdict
    end
    opt Proven address and key
        test-diagnostic-psm1->>test-ssh-psm1: Read bounded samples
        test-ssh-psm1->>guest-vm: Execute clock snapshot
        guest-vm-->>test-ssh-psm1: Samples or timeout
        test-ssh-psm1-->>test-diagnostic-psm1: Sample result
    end
    test-diagnostic-psm1-->>test-sequence-handler-psm1: Capture and reason
    test-sequence-handler-psm1->>cycle-events-ndjson: Emit guest_clock_accounting
```

The after-restart login wait has a ten-second polling budget; its final verbose
probe can add up to 15 seconds while host queries answer promptly. A failed
wait still permits the bounded sample at an already proven address. The
readiness event carries `vmName`, `guestKey`, `advisoryOnly`, and the supplied
phase and step/sequence invocation IDs. Banner-exchange timeouts use
`probe_timeout`, since the connection reached the SSH handshake. Ordinary
network failures remain `network_timeout`/soft, and an expired password remains
`credential_expired`/hard; advisory metadata changes neither classification nor
retry policy.

The capture records `complete`, `partial`, or `unavailable` independently of the
workload verdict and saves `guest.cpu-clock.<phase>.{json,txt}`. The action
returns success even when evidence is unavailable. More generally, a transport
failure from `Invoke-GuestSsh` supplies no command status and cannot establish
whether the command started or completed; it does not justify replay by itself.

## GUI fetch transport

The `fetchAndExecute` action in [Test.SequenceHandler.psm1](../../test/modules/Test.SequenceHandler.psm1) builds an integrity-bound command context and probes the guest's `/usr/local/bin/yfe` over [SSH](../../test/modules/Test.Ssh.psm1). When the launcher supports it and the result is smaller, the host types a compressed envelope through the provider. [yuruna-fetch-context.sh](../../automation/yuruna-fetch-context.sh) implements that launcher. The guest participant groups its shell, launcher, refusal record, and [fetch-and-execute.sh](../../automation/fetch-and-execute.sh); these execute inside one VM. Console recognition is the same [OCR path](../../test/modules/Test.SequenceEngine.psm1) used by the preceding cycle diagram.

```mermaid
sequenceDiagram
    participant test-sequence-handler-psm1 as Sequence handler
    participant yuruna-host-contract-psm1 as Host provider
    participant guest-vm as Guest VM
    participant test-ocr-engine-psm1 as OCR engines
    participant start-host-service-ps1 as Host service
    participant fetch-and-execute-evidence-json as Execution evidence
    opt Compact candidate available
        test-sequence-handler-psm1->>guest-vm: SSH launcher capability
        guest-vm-->>test-sequence-handler-psm1: Capability result
    end
    opt Compact envelope selected
        test-sequence-handler-psm1->>yuruna-host-contract-psm1: Type staged envelope
        yuruna-host-contract-psm1->>guest-vm: Keys and guard
        test-sequence-handler-psm1->>guest-vm: SSH guard state
        guest-vm-->>test-sequence-handler-psm1: Ran or never ran
        opt Never ran, still staged
            test-sequence-handler-psm1->>fetch-and-execute-evidence-json: Emit retry_attempt event
            test-sequence-handler-psm1->>yuruna-host-contract-psm1: Press Enter again
            yuruna-host-contract-psm1->>guest-vm: Enter
        end
        guest-vm->>guest-vm: Validate envelope context
        alt Launcher accepts envelope
            guest-vm->>start-host-service-ps1: Fetch bound payload
            start-host-service-ps1-->>guest-vm: Payload bytes
            guest-vm->>guest-vm: Verify then execute
        else Launcher refuses envelope
            guest-vm->>guest-vm: Record refusal evidence
            test-sequence-handler-psm1->>yuruna-host-contract-psm1: Capture console
            yuruna-host-contract-psm1-->>test-sequence-handler-psm1: Failure frame
            test-sequence-handler-psm1->>test-ocr-engine-psm1: Recognize frame
            test-ocr-engine-psm1-->>test-sequence-handler-psm1: Failure sentinel
            test-sequence-handler-psm1->>guest-vm: SSH consume refusal
            guest-vm-->>test-sequence-handler-psm1: Code length digest
            test-sequence-handler-psm1->>guest-vm: SSH payload state
            guest-vm-->>test-sequence-handler-psm1: Prepared running absent
            opt Eligible first refusal
                test-sequence-handler-psm1->>fetch-and-execute-evidence-json: Emit retry_attempt event
                test-sequence-handler-psm1->>yuruna-host-contract-psm1: Clear and retype
                yuruna-host-contract-psm1->>guest-vm: Keys and guard
            end
        end
    end
    opt Evidence capture required
        test-sequence-handler-psm1->>fetch-and-execute-evidence-json: Save execution evidence
    end
```

The accepted branch shows delivery from the host service. The source resolver
in [fetch-and-execute.sh](../../automation/fetch-and-execute.sh) also supports
`EXEC_BASE_URL`, the caching-proxy Git mirror, and a commit-pinned GitHub
fallback, as [Guest fetch source routing](#guest-fetch-source-routing) shows;
transport validation is the same whichever source supplies the payload.

The launcher verifies the compressed envelope's decoding and digest before preparing or consuming its command context. A refusal records its code, received character count, and received-text SHA-256 under `$HOME/.local/state/yuruna/gui-rejection/<envelopeDigest>`. After a console failure sentinel, the host reads and removes that record over SSH and independently checks for a prepared context or running fetch. Only `YFE_GUI_ENCODING` or `YFE_GUI_DIGEST` with confirmed `NOT_PREPARED` permits one clear-and-retype attempt. A missing record, unavailable SSH probe, other refusal, or payload failure does not permit this retry. A failure sentinel after a continuation prompt also establishes that staged input closed, even when OCR misreads the returning shell prompt.

Right after each attempt's guard line, the host asks the guest over SSH whether the guard ran: a rejection record for the digest, a prepared context, a launcher or fetch process, or a guest log for this step invocation each says it did. When three answers a few seconds apart all say it did not and the console still shows the open subshell, the guard's Enter was lost, and the host presses Enter once more. It does so at most once, and never when the guest does not answer or the console shows anything else.

The evidence participant groups the cycle event stream and `fetch-and-execute.<stepInvocationId>.evidence.json`. The events use `retry_attempt` with `stack: gui-envelope` for a retype and `stack: gui-submission` for a repeated Enter; the manifest records attempted line lengths, sent and received hashes, launcher rejections, and each attempt's submission check: the guest's answers with their times, the outcome, and the VNC connection events since the attempt began typing. Capture runs for failed or at least 60-second fetches, skips sensitive steps, and needs a valid invocation and cycle folder. [Test.SequenceFailureState.psm1](../../test/modules/Test.SequenceFailureState.psm1) carries the refusal into `causeDetail.launcherRejection` and the `causeLauncherRejection` event field. [Test.Transport.psm1](../../test/modules/Test.Transport.psm1) sends each ordinary VNC key's press and release in one write with TCP `NoDelay`, preventing Nagle buffering from holding a release behind acknowledgment of its press.

For a non-sensitive step the manifest also records the selected input format (`compact`, `single`, or `legacy`) with its selection reason, and the capability probe's reason code and duration. Legacy staging keeps a console frame and OCR sidecar, `gui-input.<stepInvocationId>.<line>.png`, after each of the first 16 lines, the final line, and any failed send, apart from the rolling screen history; each receipt holds the line's planned length and SHA-256, its dispatch times, and up to the 16 latest VNC connection events since it began. These records show what the host sent and saw, not what the guest received.

## Page steps

The page verbs in [Test.WebHandler.psm1](../../test/modules/Test.WebHandler.psm1) drive a headless browser inside the guest. [Test.WebSession.psm1](../../test/modules/Test.WebSession.psm1) holds one session per VM and its DevTools protocol client; [Test.Ssh.psm1](../../test/modules/Test.Ssh.psm1) runs the launcher and the tunnel. [yuruna-web-browser.sh](../../automation/yuruna-web-browser.sh) is never installed: its text travels inside each SSH command, so a guest restored from an older snapshot still runs the current launcher. The browser is installed once by `sshFetchAndExecute` of [ubuntu.browser.sh](../../guest/shared/ubuntu.browser.sh), as the project's [website page check](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/workload.guest.ubuntu.server.26.k8s.website.page.ssh.yml) does. The verb participant also groups the closes that [Test.SequenceEngine.psm1](../../test/modules/Test.SequenceEngine.psm1) runs at sequence end and that [Test.SequenceHandler.psm1](../../test/modules/Test.SequenceHandler.psm1) runs before `stopVm`, `startVm`, a cold power cycle, a snapshot rename, or a restore.

```mermaid
sequenceDiagram
    participant test-web-handler-psm1 as Page verbs
    participant test-web-session-psm1 as Web session
    participant test-ssh-psm1 as SSH helper
    participant yuruna-web-browser-sh as Browser launcher
    participant google-chrome as Guest browser
    participant status-json as Status and evidence
    opt webOpen without live session
        test-web-handler-psm1->>test-web-session-psm1: Open guest session
        test-web-session-psm1->>test-ssh-psm1: Send launcher start
        test-ssh-psm1->>yuruna-web-browser-sh: Run start verb
        yuruna-web-browser-sh->>google-chrome: Launch headless browser
        yuruna-web-browser-sh-->>test-web-session-psm1: Debugging port report
        test-web-session-psm1->>test-ssh-psm1: Start tunnel with hold
        test-ssh-psm1->>yuruna-web-browser-sh: Run hold verb
        test-ssh-psm1->>google-chrome: Probe json/version
        test-web-session-psm1->>status-json: Emit web_session_opened
    end
    loop Each page step
        test-web-handler-psm1->>test-web-session-psm1: Locate and act
        test-web-session-psm1->>google-chrome: DevTools commands
        google-chrome-->>test-web-session-psm1: Page tree and events
        test-web-session-psm1-->>test-web-handler-psm1: Result or failure kind
        opt Step failed
            test-web-handler-psm1->>status-json: Record web failure
        end
    end
    test-web-handler-psm1->>test-web-session-psm1: Close owned session
    test-web-session-psm1->>test-ssh-psm1: Stop tunnel
    test-ssh-psm1->>yuruna-web-browser-sh: Close hold input
    yuruna-web-browser-sh->>google-chrome: Stop and remove profile
    test-web-session-psm1->>status-json: Emit web_session_closed
```

The browser runs in the guest, so `http://localhost/` in a step names the guest; messages from the web session reach it through the tunnel's forwarded loopback port. The launcher reports the browser's debugging port on a `YURUNA_WEB_BROWSER` line, and the tunnel runs its `hold` verb, whose standard input ties the browser to the host's session; the open is bounded by the step's deadline and at most 60 seconds, and a browser started without a holding tunnel is stopped. Only `webOpen` opens a session; another page verb without an open page fails as `plan_invalid`. Locators match by accessibility role and name or by CSS, and two matches without `nth` fail before any input. [Test.SequenceFailureState.psm1](../../test/modules/Test.SequenceFailureState.psm1) pairs each page failure kind with one class: what the page showed files `web_step_failed` with `causeDetail.web`, a lost tunnel files `network_timeout` and closes the session, an unresolved guest address files `ip_not_discovered`, and an unavailable browser, a malformed endpoint, or an invalid step files `plan_invalid`.

## Cycle source selection

Each cycle selects its framework and project commits once and hands them forward. [Test.RunnerOuterLoop.psm1](../../test/modules/Test.RunnerOuterLoop.psm1) updates the framework through `Invoke-GitRepositoryUpdate` in [Test.HostGit.psm1](../../test/modules/Test.HostGit.psm1); the resolver participant groups that module's selection and checkout functions. [Test.SourceSelection.psm1](../../test/modules/Test.SourceSelection.psm1) reads mirror settings and owns the source records in private host state: `git-mirror/installed-sources.json` for installed provenance and `git-mirror/source-selection.json` for the handoff bound to the cycle generation. The gate participant is [Test-Config.ps1](../../test/Test-Config.ps1) through `Invoke-GitSourceGate`. The inner participant groups [Invoke-TestRunnerInnerLoop.ps1](../../test/modules/Invoke-TestRunnerInnerLoop.ps1), [Test.RunnerInnerLoop.psm1](../../test/modules/Test.RunnerInnerLoop.psm1), and the fetch context built by [Test.SequenceHandler.psm1](../../test/modules/Test.SequenceHandler.psm1).

```mermaid
sequenceDiagram
    participant test-runner-outer-loop-psm1 as Cycle worker
    participant test-host-git-psm1 as Source resolver
    participant source-selection-json as Source records
    participant test-config-ps1 as Config gate
    participant test-runner-inner-loop-psm1 as Inner runner
    participant guest-vm as Guest VM
    test-runner-outer-loop-psm1->>test-host-git-psm1: Update framework checkout
    test-host-git-psm1-->>test-runner-outer-loop-psm1: Framework selection
    test-runner-outer-loop-psm1->>source-selection-json: Save installed provenance
    test-runner-outer-loop-psm1->>source-selection-json: Write cycle handoff
    test-config-ps1->>source-selection-json: Read cycle handoff
    test-config-ps1->>test-host-git-psm1: Revalidate framework selection
    opt GitHub project URL
        test-config-ps1->>test-host-git-psm1: Resolve project HEAD
        test-host-git-psm1-->>test-config-ps1: Project selection
        test-config-ps1->>source-selection-json: Add project selection
    end
    test-runner-inner-loop-psm1->>source-selection-json: Read cycle handoff
    test-runner-inner-loop-psm1->>test-host-git-psm1: Clone selected project
    test-runner-inner-loop-psm1->>source-selection-json: Save installed provenance
    test-runner-inner-loop-psm1->>guest-vm: Send pinned fetch context
```

`Get-GitSourceConfiguration` reads `repositories.mirror`, where `mode` defaults to `prefer` and `mirrorOnlyMaxAgeSeconds` to 604800. Without a mirror URL it uses `vmStart.cachingProxyIp`, `YURUNA_CACHING_PROXY_SERVICE_IP`, or the recorded caching-proxy state. A pool manifest can reassign `frameworkUrl` and `projectUrl`, but mirror trust always comes from the host's own configuration. The handoff records the cycle generation, checkout and configuration paths, and the framework's selected commit; readers refuse a record whose identity or framework HEAD differs. A `-NoGitPull` cycle, a detached release, or an inner started without a handoff records the installed HEAD as `not-applicable` rather than claiming upstream confirmation, and the gate skips revalidation for it. [Invoke-TestProject.ps1](../../test/Invoke-TestProject.ps1) dispatches its single cycle through the same cycle worker, watchdog, and end hooks, with framework pulling disabled. Only GitHub URLs take part; other project URLs keep their existing Git transport.

When no GitHub selection is required, or every required one succeeded, the gate skips its separate GitHub TCP probe, because the ref query already proved connectivity. The selection's `source`, `verification`, `fallbackReason`, and `keyId` fields are copied into the cycle's commit records for host status and the pool; an orchestration cycle hands the same list through `Invoke-OrchestrationSequence -GitCommits` to `Register-StandaloneCycle` in [Test.Orchestrator.psm1](../../test/modules/Test.Orchestrator.psm1). Fetch steps take `E_FB_REPO` and `E_FB_REF` from the framework checkout's origin and HEAD through [Yuruna.GitHubSource.psm1](../../automation/Yuruna.GitHubSource.psm1), and `project/` payloads take `E_PROJECT_REPO` and `E_PROJECT_REF` from the project checkout, so guest fallbacks use the selected full commit.

## Git mirror resolution

`Resolve-GitSourceSelection` and `Invoke-GitSelectedFetch` in [Test.HostGit.psm1](../../test/modules/Test.HostGit.psm1) form the resolver. On the cache VM, Apache on port 80 forwards `/git-mirror/` to the [caching-proxy-service](../../test/extension/caching-proxy-service/main.go) daemon on port 9310, which relays it over a Unix socket to the [git-mirror-worker](../../test/extension/caching-proxy-service/git-mirror-worker.service). Apache serves read-only `/git/` smart HTTP through [git-mirror-http-backend.sh](../../test/extension/caching-proxy-service/git-mirror-http-backend.sh) and `/git-raw/` through the [git-mirror-reader](../../test/extension/caching-proxy-service/git-mirror-reader.service). The proxy participant groups Apache, the relay, and both read-only servers, as configured by [caching-proxy-service.base.user-data](../../host/vmconfig/caching-proxy-service.base.user-data). The worker's [coordinator](../../test/extension/caching-proxy-service/gitmirror_coordinator.go), [Git runner](../../test/extension/caching-proxy-service/gitmirror_git.go), and [receipt signer](../../test/extension/caching-proxy-service/gitmirror_receipt.go) implement refresh and signing.

```mermaid
sequenceDiagram
    participant test-host-git-psm1 as Source resolver
    participant caching-proxy-service as Caching proxy
    participant git-mirror-worker as Mirror worker
    participant github as GitHub origin
    opt Mirror key enrolled
        test-host-git-psm1->>caching-proxy-service: GET mirror status
        loop While receipt pending
            test-host-git-psm1->>caching-proxy-service: POST resolve with nonce
            caching-proxy-service->>git-mirror-worker: Relay resolve request
            opt Refresh job admitted
                git-mirror-worker->>github: List upstream refs
                opt Refs changed
                    git-mirror-worker->>github: Fetch changed objects
                end
            end
            git-mirror-worker-->>caching-proxy-service: Signed receipt
            caching-proxy-service-->>test-host-git-psm1: Signed receipt
            test-host-git-psm1->>test-host-git-psm1: Verify signature and nonce
        end
    end
    opt No usable receipt
        test-host-git-psm1->>github: Query requested ref
        github-->>test-host-git-psm1: Commit or failure
    end
    alt Mirror holds selected commit
        test-host-git-psm1->>caching-proxy-service: Fetch pinned commit
        opt Mirror fetch failed
            test-host-git-psm1->>github: Fetch same commit
        end
    else Origin-only selection
        test-host-git-psm1->>github: Fetch selected commit
    end
    test-host-git-psm1->>test-host-git-psm1: Verify fetched commit
```

In mode `prefer` with at least one enrolled verification key, the resolver reads the capability document, cached for up to 30 seconds, and posts `repository`, `ref`, and a fresh nonce. The worker admits only registered repositories and coalesces requests into the active or next job. While a first population or refresh runs, it answers `pending` with an `operationId`, and the resolver re-posts within its budget: 45 seconds for a gate and 43 otherwise, extended to 130 seconds for a populating framework update and never past the job's `operationExpiresAt`. A poll has a 23-second budget and does not re-post: a `pending` answer sends it to GitHub. The resolver verifies the RSA signature, nonce, repository, ref, and validity time. A `ready` receipt selects `mirror-confirmed` with the pin `refs/yuruna/pins/<sha>`. Mirror requests bypass proxies and carry no host Git credentials; GitHub requests use the host's normal credential attempts within the same deadline. Gate and poll selections stop before the fetch.

Without a ready receipt or a usable stale one, the resolver queries the requested ref on GitHub. That covers a missing key, an older proxy, an unavailable or unregistered mirror, and a capacity refusal. A confirmed origin commit is `origin-direct`, and its objects still come from the mirror when the receipt already holds that commit. A `stale` receipt, which the mirror returns when its own GitHub check fails, becomes `mirror-stale` without a host GitHub query, within `mirrorOnlyMaxAgeSeconds` and without replacing a newer installed selection; past either limit the resolver queries GitHub. Authentication, missing refs, and receipt integrity failures never authorize stale content. Mode `fallback` asks GitHub first and the mirror only after a transport failure; mode `off` uses GitHub alone. The fetch writes a temporary candidate ref, retries GitHub transport for the same commit after a mirror fetch failure, and refuses content whose commit differs.

The worker's registry combines the seeded repository list with repositories named by `pools.yml` in the pool's `pool-configuration.git`. `Get-CachingProxyGitMirrorSeedSetting` in [Test.CachingProxyService.psm1](../../test/modules/Test.CachingProxyService.psm1) builds that list from the owning host's checkout and configuration. Every 60 seconds by default (`vmStart.cachingProxyGitMirrorRefreshSeconds`), the worker's timer reloads the registry and refreshes each idle repository. A refresh lists upstream refs and runs an atomic fetch only when a ref changed or a recorded commit is missing. The optional `github-mirror-token` reaches Git only through the worker's credential helper. [Yuruna.SeedMedia.psm1](../../host/modules/Yuruna.SeedMedia.psm1) keeps the seed media carrying the signing key and token private while the VM is built.

## Guest fetch source routing

[fetch-and-execute.sh](../../automation/fetch-and-execute.sh) selects one source before downloading. It sources [yuruna-host-locate.sh](../../automation/yuruna-host-locate.sh), which queries the pool directory route `/api/v1/host-address` that the [pool aggregator](../../test/extension/pool-aggregator-service/main.go) serves on the cache VM's port 9400; when that route returns no address, the locator reads `/api/v1/pool-status` on the same port. [Invoke-HostServiceRuntime.ps1](../../test/service/Invoke-HostServiceRuntime.ps1) serves `/yuruna-repo/`, and the caching proxy serves `/git-raw/<owner>/<repo>/<sha>/<path>` through [gitmirror_stream.go](../../test/extension/caching-proxy-service/gitmirror_stream.go).

```mermaid
sequenceDiagram
    participant guest-vm as Guest fetch
    participant start-host-service-ps1 as Host service
    participant pool-aggregator-service as Pool directory
    participant caching-proxy-service as Caching proxy
    participant github as GitHub
    opt Host locator installed
        guest-vm->>start-host-service-ps1: Probe recorded livecheck
        opt No answer, identity seeded
            loop Up to four lookups
                guest-vm->>pool-aggregator-service: Query host address
                pool-aggregator-service-->>guest-vm: Registered endpoint
                guest-vm->>start-host-service-ps1: Probe returned livecheck
            end
        end
    end
    opt Host not located
        loop Up to four probes
            guest-vm->>start-host-service-ps1: Probe recorded livecheck
        end
    end
    opt Host unreachable, commit pinned
        guest-vm->>caching-proxy-service: Probe mirror status
    end
    alt Host answered
        guest-vm->>start-host-service-ps1: GET yuruna-repo path
        start-host-service-ps1-->>guest-vm: Payload bytes
    else Mirror answered
        guest-vm->>caching-proxy-service: GET git-raw path
        caching-proxy-service-->>guest-vm: Bytes or 404
        opt HTTP 404
            guest-vm->>github: GET pinned path
            github-->>guest-vm: Payload bytes
        end
    else Neither answered
        guest-vm->>github: GET pinned path
        github-->>guest-vm: Payload bytes
    end
    guest-vm->>guest-vm: Verify trusted digest
```

An explicit `EXEC_BASE_URL` skips this resolution; an `http://` value is fetched without a proxy as a host source, and any other scheme as an operator-supplied base. A guest without a global IPv4 address first waits up to 180 seconds (`YURUNA_FETCH_IPV4_WAIT`), re-kicking address acquisition at 60 seconds, when the installed [network library](../../automation/yuruna-network.sh) provides the wait. One still without an address skips the probes and goes to GitHub. The locator probes the coordinates in `/etc/yuruna/host.env` first. A guest seeded with `/etc/yuruna/guest-channel.key` sends a fresh nonce with each livecheck and accepts only an answer carrying that key's HMAC over the nonce and host ID, whose `hostId` matches any seeded `YURUNA_HOST_ID`. With the key but without the locator or `openssl`, the guest refuses the host. A guest without the key keeps the plain reachability probe. With a seeded host ID and caching-proxy address, it then queries the directory up to four times, probing each returned endpoint before persisting it. The fallback probes are spaced three seconds apart. The mirror is probed only when the framework pin names a GitHub `owner/repo` and a 40-character commit.

Framework paths use `E_FB_REPO` and `E_FB_REF`, falling back to `EXEC_FALLBACK_*` and then `YURUNA_GITHUB_*` from `host.env`. `project/` payloads need their own `E_PROJECT_REPO` and `E_PROJECT_REF` pin or are refused, and a 64-character project ref cannot use the mirror. Mirror downloads ignore wgetrc and proxies, refuse redirects, and are bounded to 16 MiB and 120 seconds. Only an HTTP 404 from the mirror sends that file to GitHub; other mirror errors fail the fetch. GitHub reads use `raw.githubusercontent.com`, or the Contents API when `GH_TOKEN` is present. Payload verification requires the caller's trusted expected digest in `E_SHA` or `EXEC_SHA256`; runner-issued fetches supply `E_SHA` with `EXEC_REQUIRE_SHA256=1`. An explicit `EXEC_ALLOW_UNVERIFIED=1` permits missing-digest execution only when `EXEC_REQUIRE_SHA256=1` is not enforced, marks that provenance as unverified, and is unset before the payload runs. A supplied digest mismatch is re-fetched once, then refused.

Guest updaters such as [ubuntu.update.sh](../../guest/shared/ubuntu.update.sh) materialize checkouts through `yuruna_materialize_repositories` in [yuruna-retry.sh](../../automation/yuruna-retry.sh). The framework comes from the host's committed tarball, retried once after a directory relocation. Otherwise the pinned commit is fetched from the mirror's `/git/` path, then from GitHub, and HEAD must match before the checkout is renamed into place. Without a pin, the legacy unpinned clone remains. The project falls back from the host's project tarball to a clone of `projectUrl`.

## Guest checkout archives

For `guest/*.update.sh` payloads, `Get-FetchArchiveField` in
[Test.SequenceHandler.psm1](../../test/modules/Test.SequenceHandler.psm1) adds the
framework and project archive identities to the command context. Its archive
builder is `Get-YurunaGitArchiveDigest` in
[Test.HostGit.psm1](../../test/modules/Test.HostGit.psm1); the
[host service](../../test/service/Invoke-HostServiceRuntime.ps1) uses that module's
`Export-YurunaGitArchive` to serve the same committed bytes. The guest updater
participant groups [ubuntu.update.sh](../../guest/shared/ubuntu.update.sh),
[Amazon Linux's updater](../../guest/amazon.linux.2023/amazon.linux.2023.update.sh),
and [macOS's updater](../../guest/macos.26/macos.26.update.sh), which embed the
same `yuruna_fetch_archive` fallback as
[yuruna-retry.sh](../../automation/yuruna-retry.sh). Guest checkouts aggregate
`$HOME/yuruna` and its `project/` subfolder.

```mermaid
sequenceDiagram
    participant test-sequence-handler-psm1 as Sequence handler
    participant test-host-git-psm1 as Archive builder
    participant ubuntu-update-sh as Guest updater
    participant start-host-service-ps1 as Host service
    participant yuruna-project as Guest checkouts
    test-sequence-handler-psm1->>test-host-git-psm1: Hash committed archives
    test-host-git-psm1-->>test-sequence-handler-psm1: Commit and SHA-256
    test-sequence-handler-psm1->>ubuntu-update-sh: Send command context
    loop Framework and project
        alt Archive identity supplied
            ubuntu-update-sh->>start-host-service-ps1: GET archive by commit
            start-host-service-ps1->>test-host-git-psm1: Export committed archive
            test-host-git-psm1-->>start-host-service-ps1: Archive bytes
            start-host-service-ps1-->>ubuntu-update-sh: Archive bytes
            alt Digest matches
                ubuntu-update-sh->>yuruna-project: Extract verified archive
            else Digest differs
                ubuntu-update-sh->>ubuntu-update-sh: Refuse archive extraction
            end
        else Archive identity absent
            ubuntu-update-sh->>start-host-service-ps1: GET current archive
            start-host-service-ps1-->>ubuntu-update-sh: Archive bytes
            ubuntu-update-sh->>yuruna-project: Extract unchecked archive
        end
    end
```

The framework pair is `E_ARCHIVE_COMMIT` / `E_ARCHIVE_SHA`; the project pair is
`E_PROJECT_ARCHIVE_COMMIT` / `E_PROJECT_ARCHIVE_SHA`. The host hashes the committed
archive bytes for a checkout's 40-character HEAD and caches the digest per
process and commit. The
[context launcher](../../automation/yuruna-fetch-context.sh) accepts and exports
these fields. With both values present, the updater downloads to a temporary
file, verifies SHA-256, and extracts only matching bytes; failure returns to its
ordinary source fallbacks. A manual invocation without the pair, or a host that
cannot compute it and warns, still extracts the archive as served. Archive
verification is separate from the fetched updater script's `E_SHA` check.

[Windows 11's updater](../../guest/windows.11/windows.11.update.ps1) takes no
archive context fields. With the guest-channel key it asks `/archive-digest` with a nonce
for the commit and SHA-256 under the key's HMAC, keeps the archive only when its
bytes match, and otherwise throws into its pinned-commit or clone fallback.
Without the key it uses the archive as served.

## Pool telemetry

When installed, the aggregator's [poll](../../test/extension/pool-aggregator-service/internal/poll/poll.go) periodically discovers and polls host services through [hostpoll](../../test/extension/pool-aggregator-service/internal/hostpoll/hostpoll.go) and tails new cycle events with [events.go](../../test/extension/pool-aggregator-service/internal/poll/events.go). [poolstate](../../test/extension/pool-aggregator-service/internal/poolstate/poolstate.go) holds the view, [incident](../../test/extension/pool-aggregator-service/internal/incident/incident.go) holds the incident and gating rules, and [routes](../../test/extension/pool-aggregator-service/internal/routes/routes.go) serves the read and ingest surfaces. [Invoke-PoolPushForwarder.ps1](../../test/modules/Invoke-PoolPushForwarder.ps1) and [Test.PoolPush.psm1](../../test/modules/Test.PoolPush.psm1) add an optional authenticated push after a cycle.

```mermaid
sequenceDiagram
    participant cycle-events-ndjson as Status and cycle files
    participant start-host-service-ps1 as Host service
    participant invoke-pool-push-forwarder-ps1 as Push forwarder
    participant caching-proxy-service as Caching proxy
    participant pool-aggregator-service as Pool aggregator
    participant loki-outbox as Loki outbox
    participant loki as Loki
    pool-aggregator-service->>loki: Restore view at startup
    pool-aggregator-service->>start-host-service-ps1: Poll runtime status
    start-host-service-ps1->>cycle-events-ndjson: Read status document
    start-host-service-ps1-->>pool-aggregator-service: Host and cycle
    pool-aggregator-service->>start-host-service-ps1: Probe runner status
    start-host-service-ps1-->>pool-aggregator-service: Running, state, and pid
    pool-aggregator-service->>loki-outbox: Queue cycle transitions
    pool-aggregator-service->>loki-outbox: Queue incident lines
    pool-aggregator-service->>start-host-service-ps1: Fetch new events
    start-host-service-ps1->>cycle-events-ndjson: Read cycle.events.ndjson
    start-host-service-ps1-->>pool-aggregator-service: Event lines
    pool-aggregator-service->>loki-outbox: Queue event lines
    opt Internal authentication key configured
        invoke-pool-push-forwarder-ps1->>cycle-events-ndjson: Read cycle events
        opt Pool CA not cached
            invoke-pool-push-forwarder-ps1->>caching-proxy-service: GET yuruna-pool-ca.crt
            caching-proxy-service-->>invoke-pool-push-forwarder-ps1: Pool CA
        end
        invoke-pool-push-forwarder-ps1->>pool-aggregator-service: POST ingest HTTPS
        pool-aggregator-service->>loki-outbox: Queue event lines
        pool-aggregator-service-->>invoke-pool-push-forwarder-ps1: Accepted or rejected
    end
    loki-outbox->>loki: Deliver queued lines
```

The default poll interval is 30 seconds. Discovery combines Squid access-log client addresses, hosts already known, and host self-announcements. Each poll also reads `/control/runner-status`, the one probe `status.json` cannot replace, and labels a host whose outer runner is verifiably gone `stopped`, or `lost` (status code 10) when it died inside a cycle, leaving `runnerState` at `in-cycle` and `runner.pid` behind; both count as healthy for pool gating unless an open incident excludes the host, and a missed probe keeps the previous verdict. Push uses the internal authentication key over HTTPS pinned to the pool CA, which the forwarder fetches over HTTP from Apache on the cache VM on first use, caches as `runtime/pool-ca.crt`, and refreshes once when a batch fails. A fetched CA must pass `Resolve-YurunaPinnedProxyCa` in [Test.CachingProxyService.psm1](../../test/modules/Test.CachingProxyService.psm1): the host-owned root, the root pinned for that address, a matching legacy cached root, or a root named by a builder-signed statement verified with an enrolled mirror public key. Only a host without enrolled keys can accept an unpinned root on first use. A signed statement can authorize a rotation; a refused root produces a warning and preserves the pinned copy. The aggregator binds pushed lines to the host already discovered at the sender's address and returns 503 when no key is configured or when the outbox cannot hold the lines. Forwarding is detached, uses bounded HTTP calls, and stops at the first failed batch. Pull remains the discovery and backfill path when push is absent or fails. [Test.PoolNotifier.psm1](../../test/modules/Test.PoolNotifier.psm1) separately evaluates pool alert gauges and, when configured, maintains delivery state and sends through the notification extension.

The [outbox](../../test/extension/pool-aggregator-service/internal/loki/outbox.go) holds each queued Loki push, one or more lines, as a synced file in `/var/lib/pool-aggregator-service/loki-outbox` until Loki accepts it, within the count and size limits that file sets in `DefaultMaxItems` and `DefaultMaxBytes`, or in memory within `defaultMemoryMaxBytes` when that directory is unusable. When it is full, the poll retries from its own records and ingest answers 503. At startup the aggregator waits up to two minutes for Loki and delivers what an earlier run queued. It then [restores](../../test/extension/pool-aggregator-service/internal/rehydrate/rehydrate.go) cycle counts, open incidents, and host addresses from a seven-day window, plus live announcements, before the first poll. A host incident opens at three failed cycles within two hours, and a pool-wide incident when three hosts fail with one class within 15 minutes; incident lines reach Loki as `src=incident`. A separate `pool-history-backfill` service runs [the same binary](../../test/extension/pool-aggregator-service/backfill.go) in `backfill` mode. Every 15 minutes it restores past cycles of current pool hosts, up to 90 days back, from each host or from committed copies under `hosts/`, and writes them to Loki and Prometheus.

The cache seed's dashboard fitter sizes **Extension hosts** from the `yuruna_pool_host_extension` series count, separately from the live Pool host count. Extension rows can therefore resize the panel before any workers join. When a table's count is unavailable, the fitter preserves its height. When the extension count is zero and the pool count is zero or unavailable, the fitter uses `yuruna_pool_collector_up` to decide whether to resize Extension hosts to its zero-row height. [Cache seed](../../host/vmconfig/caching-proxy-service.base.user-data)

## Cached image download

The host driver's `Resolve-CacheHostIp` finds the caching-proxy service and probes its HTTP listener; [Yuruna.HostDownload.psm1](../../host/modules/Yuruna.HostDownload.psm1) probes the bump listener and Apache, fetches the CA (trusted only by this process), and implements `Save-CachedHttpUri`. [caching-proxy-service.base.user-data](../../host/vmconfig/caching-proxy-service.base.user-data) configures Squid, its disk cache, and the Apache endpoint serving the bump CA. [Yuruna.Image.psm1](../../host/modules/Yuruna.Image.psm1) supplies the Ubuntu origin illustrated here.

```mermaid
sequenceDiagram
    participant yuruna-host-download-psm1 as Host download
    participant caching-proxy-service as Caching proxy
    participant cloud-images-ubuntu-com as Ubuntu origin
    yuruna-host-download-psm1->>caching-proxy-service: Probe proxy listeners
    opt HTTPS listeners reachable
        yuruna-host-download-psm1->>caching-proxy-service: Fetch CA and statement
        caching-proxy-service-->>yuruna-host-download-psm1: CA and signed statement
        yuruna-host-download-psm1->>yuruna-host-download-psm1: Verify CA trust
    end
    alt Proxy selected
        yuruna-host-download-psm1->>caching-proxy-service: Fetch image URL
        alt Cache hit
            caching-proxy-service-->>yuruna-host-download-psm1: Cached bytes
        else Cache miss
            caching-proxy-service->>cloud-images-ubuntu-com: Fetch origin URL
            cloud-images-ubuntu-com-->>caching-proxy-service: Image bytes
            caching-proxy-service-->>yuruna-host-download-psm1: Image bytes
        end
    else Direct fallback
        yuruna-host-download-psm1->>cloud-images-ubuntu-com: Fetch directly
        cloud-images-ubuntu-com-->>yuruna-host-download-psm1: Image bytes
    end
```

HTTPS proxying requires the bump listener and a CA accepted by the same host trust policy as pool push and guest seeding. The helper goes direct when no proxy is usable; a proxied transfer that fails is not retried direct. Squid's response cache stays on the service VM at `/var/spool/squid`. Image integrity checks are independent of transport selection.

Guest scripts choose payload sources separately; [Guest fetch source routing](#guest-fetch-source-routing) traces that order.

## GitHub release asset caching

Guest updaters such as [ubuntu.update.sh](../../guest/shared/ubuntu.update.sh) download PowerShell's release package and `hashes.sha256` with `curl_retry` from [yuruna-retry.sh](../../automation/yuruna-retry.sh) through the seeded `https_proxy`, the proxy's bump listener. GitHub answers a `releases/download/` URL with a 302 to a uniquely signed CDN URL and sends no expiry, so without help Squid asks GitHub on every download although the asset is in its cache. [caching-proxy-service.base.user-data](../../host/vmconfig/caching-proxy-service.base.user-data) therefore logs each such redirect to `yuruna_release_redirects.log` and runs `yuruna-release-asset-learn.py` from a one-minute timer. The proxy participant groups Squid, its `storeid_file_rewrite` helper, and that log; the CDN participant groups `release-assets.githubusercontent.com` and `objects.githubusercontent.com`.

```mermaid
sequenceDiagram
    participant yuruna-retry-sh as Guest release fetch
    participant caching-proxy-service as Caching proxy
    participant yuruna-release-asset-learn-py as Store ID learner
    participant github as GitHub
    participant release-assets-githubusercontent-com as Release CDN
    yuruna-retry-sh->>caching-proxy-service: GET release download URL
    alt Learned and stored
        caching-proxy-service-->>yuruna-retry-sh: Stored asset bytes
    else Not stored
        caching-proxy-service->>github: Forward release URL
        github-->>caching-proxy-service: Signed CDN redirect
        caching-proxy-service->>caching-proxy-service: Log redirect
        caching-proxy-service-->>yuruna-retry-sh: Signed CDN redirect
        yuruna-retry-sh->>caching-proxy-service: GET signed URL
        caching-proxy-service->>release-assets-githubusercontent-com: Fetch asset
        release-assets-githubusercontent-com-->>caching-proxy-service: Asset bytes
        caching-proxy-service-->>yuruna-retry-sh: Asset bytes
    end
    loop Every minute
        yuruna-release-asset-learn-py->>caching-proxy-service: Read redirect log
        yuruna-release-asset-learn-py->>yuruna-release-asset-learn-py: Keep newest per URL
        opt Rules changed
            yuruna-release-asset-learn-py->>caching-proxy-service: Write rules and reconfigure
        end
    end
```

The learner keeps the newest redirect of each release URL in `/var/lib/yuruna/release-asset-map.tsv`, bounded to the 4096 newest, and writes `/etc/squid/yuruna-store-id.rules`: the static rule that files a versioned PowerShell Gallery package request under its `cdn.powershellgallery.com` object, then one exact rule per learned URL, reconfiguring Squid only when the content changed. Squid then serves the stored CDN object for the release URL without asking GitHub; a URL whose asset is not stored misses, asks GitHub as before, and its new redirect replaces the mapping. Only a release URL without a query is learned, so a cache-busting query still reaches GitHub. `store_miss` and `collapsed_forwarding` are denied for release URLs, so GitHub's redirect is never stored under, or collapsed onto, an asset's key, and both CDN hosts carry a one-year `refresh_pattern`. The build writes the rules before Squid starts, or installs the static rules alone when the learner cannot run.

`curl_retry` and `wget_try` recognize `github.com/<owner>/<repo>/releases/download/` and `releases/latest` URLs and, unless the caller set them, retry through a 30-minute window (`YURUNA_RETRY_WINDOW_SECONDS`) with each backoff capped at 120 seconds (`YURUNA_RETRY_MAX_DELAY_SECONDS`): the attempt count becomes a backstop sized so the window binds first, the last nap is shortened to end as the window closes, a closed window reports `exhausted` with the attempts made, and the retry records carry `windowSeconds`. The guest update steps allow 3600 seconds for it, and [Three-phase deployment](#three-phase-deployment) gives `tofu init` the same window.

## Pool storage layout

[Test.PoolStorage.psm1](../../test/modules/Test.PoolStorage.psm1) derives archive paths from `networkStorage.poolStorageLocalPath`. The seeded download-agent and pool-control guests mount the configurable pool share at `/mnt/yuruna-pool`; the conventional share is `yuruna.pool`, accessed by the `yuruna-pool` account. A lab whose storage Start-Syzygy defined places its shares in a `LabFolder` under the storage parent, `syzygy/<host type>` unless the operator names another, as in `//nas/work/syzygy/macos/yuruna.pool`, so labs that share a NAS keep separate trees. The root and its six areas fit in seven boxes; the dashed area appears only when a host subscribes to pool alerts or queues a disabled-recovery notice.

```mermaid
flowchart TB
    yuruna-pool["yuruna.pool share"]
    hosts["hosts"]
    images["images"]
    download-agent-service["download-agent-service"]
    pool-control-service["pool-control-service"]
    pool-configuration-git["pool-configuration.git"]
    notifications["notifications"]
    yuruna-pool --> hosts
    yuruna-pool --> images
    yuruna-pool --> download-agent-service
    yuruna-pool --> pool-control-service
    yuruna-pool --> pool-configuration-git
    %% optional: created by a pool.alert subscriber or a queued disabled-recovery notice.
    yuruna-pool -.-> notifications
```

| Pool-relative path | Contents and source |
|---|---|
| `hosts/info.<hostId>.yml` | Identity and hardware fingerprint from [Test.HostIdentity.psm1](../../test/modules/Test.HostIdentity.psm1). |
| `hosts/<hostId>/test-cycles/<cycle>/` | Cycle evidence and `.yuruna-complete` from [Test.PoolStorage.psm1](../../test/modules/Test.PoolStorage.psm1). |
| `hosts/<hostId>/services/caching-proxy-service/` | Optional Loki, Prometheus, and Grafana replication from the [proxy seed](../../host/vmconfig/caching-proxy-service.base.user-data). |
| `images/<hostType>/<imageKey>/` | Generations, `.meta.json`, current pointers, `.staging/`, and `manual/` from the [image store](../../test/extension/download-agent-service/server/internal/imagestore/store.go). |
| `images/.agent-lease.json` | Single-writer lease from [lease.go](../../test/extension/download-agent-service/server/internal/imagestore/lease.go). |
| `download-agent-service/` | `audit.<agent>.jsonl` and `status.<agent>.json`, one pair per agent, from [agent state](../../test/extension/download-agent-service/server/internal/state/state.go). |
| `pool-control-service/` | `audit.jsonl` and `status.json` from [control state](../../test/extension/pool-control-service/server/internal/state/state.go), and `discovered-hosts.json` from the [host scan](../../test/extension/pool-control-service/server/internal/httpsrv/scan.go). |
| `pool-configuration.git/` | Bare repository holding pool membership, configured state, repository assignments, and framework rings in `pools.yml`, along with optional `guests.compatibility.yml`. [New-Lab.ps1](../../test/lab/New-Lab.ps1), [pool administration](../../test/modules/Test.PoolAdmin.psm1), the [pool-control installer](../../guest/ubuntu.server.26/ubuntu.server.26.pool-control-service.sh), and the [cache seed](../../host/vmconfig/caching-proxy-service.base.user-data) can seed it. Installers and New-Lab rename a legacy `pool-intent.git` into place. [Pool schema](../../test/schemas/pools.schema.yml). |
| `notifications/{outgoing,sending,delivered,failed}/` | Pool-alert spool messages from [Test.PoolNotifier.psm1](../../test/modules/Test.PoolNotifier.psm1), written by a host whose `transports.yml` subscribes to `pool.alert`, plus the disabled-recovery notice any host queues for that host to deliver. |

Shares from before the `hosts/` layout keep frozen `<hostId>/` roots that are never read or migrated; [Remove-PoolHost.ps1](../../test/pool/Remove-PoolHost.ps1) deletes them. Write probes and temp-then-rename files appear only briefly. The cache VM mounts pool storage read-write at `/mnt/ypool-nas` when pool storage is configured. It serves `pool-configuration.git` read-only over HTTP (`/pool-configuration.git`, legacy alias `/pool-intent.git`), reads `hosts/` archives through the aggregator and the history backfill, and replicates its services hourly. Its Git mirror worker reads `pools.yml` from that repository to register pool repositories and writes nothing to the share.

Aggregator state stays on the cache VM: `/var/lib/pool-aggregator-service` holds the Loki outbox, `handovers.json`, and `framework-ring.json`, and `/var/lib/pool-history-backfill` holds per-host state and cycle indexes. Incident records exist in aggregator memory and Loki, whose data directory is what the hourly replication copies. Host deep-diagnostics evidence stays in `/var/log/yuruna/deep-diagnostics`, and [Receive-Netconsole.ps1](../../test/lab/Receive-Netconsole.ps1) writes to its own output directory, so neither reaches the share.

Stash uses a separate share and account through `stashStorageNetworkPath`, `stashStorageNetworkUser`, and `stashStorageLocalPath`; the conventional share is `yuruna.stash`, accessed by the `yuruna-stash` account. [New-LocalLabStorage.ps1](../../test/lab/New-LocalLabStorage.ps1) can provide both shares on a lab host, while runtime configuration also supports a NAS.

```mermaid
flowchart TB
    yuruna-stash["yuruna.stash share"]
    stash-host-id["stash/hostId"]
    hostkey["hostkey"]
    files["files/yyyy/mm/dd"]
    yuruna-meta-json["Metadata sidecars"]
    yuruna-stash --> stash-host-id
    stash-host-id --> hostkey
    stash-host-id --> files
    files --> yuruna-meta-json
```

The stash VM mounts this share at `/mnt/ystash-nas` and selects its own `stash/<hostId>/` folder. `hostkey/` holds the stash daemon's SSH host key, and `files/yyyy/mm/dd/` holds each upload beside its `.yuruna.meta.json` sidecar. The SQLite index and the offline buffer stay on the stash VM; [Stash upload and retrieval](#stash-upload-and-retrieval) traces their use.

Each pool or stash root created for a Syzygy can carry a `syzygy.tag` with the SHA-256 of the creating host's ID. The creator writes the tag only when it creates the tier directory. The tag sits directly under `yuruna.pool/` or `yuruna.stash/`. The removal command reads the saved storage paths and checks those targets after the operator confirms removal. An existing tier with a missing tag or a valid tag from another host requires a second destructive confirmation. A malformed or unreadable tag blocks removal. Before stopping services or deleting either tier, the command rechecks the saved paths and approved tag state. [Local creation](../../test/lab/New-Lab.ps1), [NAS creation](../../test/modules/Test.PoolStorage.psm1), [tag definition](../../test/modules/Test.Lab.psm1), [removal](../../test/lab/Remove-Syzygy.ps1)

## Per-host cycle archive

A cycle in [Test.RunnerOuterLoop.psm1](../../test/modules/Test.RunnerOuterLoop.psm1) mounts the pool share when it starts and releases it when it ends, and its cycle-end hooks run the drain in-process before the release. Copy mode stops starting copies after 10 minutes and leaves the rest for the next cycle. Move mode runs after a bounded wait for the push forwarder; each mount, copy, and delete is time-bounded, but the phase as a whole is not. [Invoke-PoolStorageDrain.ps1](../../test/modules/Invoke-PoolStorageDrain.ps1) runs the same drain by hand. The pool-storage participant groups the drain and [Test.PoolStorage.psm1](../../test/modules/Test.PoolStorage.psm1).

```mermaid
sequenceDiagram
    participant test-runner-outer-loop-psm1 as Cycle worker
    participant test-pool-storage-psm1 as Pool storage module
    participant test-cycles as Local cycle folders
    participant hosts as Pool hosts
    participant poolstorage-state-json as Local archive ledger
    test-runner-outer-loop-psm1->>test-pool-storage-psm1: Drain archive backlog
    test-pool-storage-psm1->>poolstorage-state-json: Read local ledger
    alt Share unavailable
        test-pool-storage-psm1->>poolstorage-state-json: Record failure status
    else Share mounted
        test-pool-storage-psm1->>test-cycles: Select pending cycles
        loop Prioritized pending cycles
            test-pool-storage-psm1->>hosts: Copy cycle evidence
            opt Move mode
                test-pool-storage-psm1->>hosts: Verify copied artifacts
            end
            test-pool-storage-psm1->>hosts: Commit completion sentinel
            opt Verified move mode
                test-pool-storage-psm1->>poolstorage-state-json: Record committed cycle
                test-pool-storage-psm1->>test-cycles: Delete local cycle
            end
        end
        test-pool-storage-psm1->>poolstorage-state-json: Record drain results
        test-pool-storage-psm1->>hosts: Refresh host info
    end
```

Move mode excludes `.incomplete` cycles; copy mode can include them. Archive names use stable cycle identities, flattening local history buckets and removing transient suffixes. When more than 100 cycles are pending, each drain takes the 20 newest and then the oldest. A busy drain lock skips the drain without touching the ledger. A missing vault credential, unreachable SMB port, or failed mount records failure status in the ledger and stops the drain. Move commits follow verification, completion sentinel, local ledger, then local deletion; copy mode retains its source and does not request the extra verification. In move mode, recovery can adopt an existing committed sentinel and finish interrupted deletion. `poolstorage.state.json` and the drain lock stay on the host, and host-info refresh is best-effort after any drain that mounted the share.

Move-mode admission checks projected free space before the next inner starts; a full share detected after a passing inner can change the cycle verdict to failure.

The cache VM's separate replication timer in [caching-proxy-service.base.user-data](../../host/vmconfig/caching-proxy-service.base.user-data) targets the host's `services/caching-proxy-service/` subtree.

## Download agent and shared images

[Yuruna.DownloadAgent.psm1](../../host/modules/Yuruna.DownloadAgent.psm1) sends ensures, polls first downloads, streams generations, and verifies SHA-256. The daemon's [refresh.go](../../test/extension/download-agent-service/server/internal/imagestore/refresh.go), [store.go](../../test/extension/download-agent-service/server/internal/imagestore/store.go), and [lease.go](../../test/extension/download-agent-service/server/internal/imagestore/lease.go) implement single-flight refreshes, writer leasing, promotion, and publication. [config.go](../../test/extension/download-agent-service/server/internal/config/config.go) and the [guest installer](../../guest/ubuntu.server.26/ubuntu.server.26.download-agent-service.sh) define storage paths.

```mermaid
sequenceDiagram
    participant yuruna-download-agent-psm1 as Host image client
    participant download-agent-service as Download agent
    participant images as Shared images
    participant caching-proxy-service as Caching proxy
    participant origin as Publisher origin
    participant download-agent-service-state-go as Agent state
    yuruna-download-agent-psm1->>download-agent-service: Ensure with fingerprint
    download-agent-service->>images: Read pointer metadata
    alt Local fingerprint matches
        download-agent-service-->>yuruna-download-agent-psm1: Ready localCurrent
    else Generation available
        download-agent-service-->>yuruna-download-agent-psm1: Ready generation metadata
    else First download needed
        download-agent-service-->>yuruna-download-agent-psm1: Download state
    end
    opt Writer refresh admitted
        alt Manual drop present
            download-agent-service->>images: Adopt manual artifact
        else No manual drop
            download-agent-service->>origin: Check origin freshness
            alt Origin unchanged
                download-agent-service->>images: Stamp sidecar verification
            else New origin bytes
                alt Proxy configured
                    download-agent-service->>caching-proxy-service: Fetch artifact bytes
                    caching-proxy-service->>origin: Fetch on miss
                    origin-->>caching-proxy-service: Artifact bytes
                    caching-proxy-service-->>download-agent-service: Artifact bytes
                else No proxy or fallback
                    download-agent-service->>origin: Fetch artifact bytes
                    origin-->>download-agent-service: Artifact bytes
                end
                download-agent-service->>images: Promote verified generation
                download-agent-service->>images: Write sidecar pointer
            end
        end
        download-agent-service->>download-agent-service-state-go: Record mutation status
    end
    opt Host needs bytes
        yuruna-download-agent-psm1->>download-agent-service: GET generation file
        download-agent-service->>images: Read generation bytes
        download-agent-service-->>yuruna-download-agent-psm1: Resumable artifact bytes
        yuruna-download-agent-psm1->>yuruna-download-agent-psm1: Verify SHA-256
    end
```

A matching local fingerprint returns immediately even when origin freshness has expired. A stale verified generation remains servable during refresh; a read-only lease follower can serve it without promising a refresh. With no generation, first downloads report progress or failure, and lease followers cannot start them. An unavailable pool refuses ensures. A best-effort family the agent cannot resolve and holds no generation for answers as unsupported, so the host takes its own path. Host callers can fall back to their original publisher path through [Yuruna.Image.psm1](../../host/modules/Yuruna.Image.psm1).

For the Windows 11 family, the only family with a documented hand-download path, [manual.go](../../test/extension/download-agent-service/server/internal/imagestore/manual.go) adopts an operator's drop before any resolver or origin request and commits it as the new generation. `Agent.Run`/`ScanOnce` acquires or renews the lease on scan cadence, independently of ensures. Origin verification bypasses the cache-capable byte client. A broken proxy stream restarts the fetch direct, and proxied bytes that fail origin verification are fetched again direct. Publisher checksum verification depends on the image family; the host's agent-hash comparison is a separate transfer check. Generation bytes and metadata exist before the current pointer is replaced.

## Pool control and configuration synchronization

HTTP handlers in [handlers.go](../../test/extension/pool-control-service/server/internal/httpsrv/handlers.go) invoke public [pool administration scripts](../../test/pool/) through [configuration.go](../../test/extension/pool-control-service/server/internal/configuration/configuration.go). [Test.PoolSync.psm1](../../test/modules/Test.PoolSync.psm1) fetches `pool.configurationGitUrl` into a private runtime checkout and derives membership from `pools.yml`. [Set-LabToken.ps1](../../test/lab/Set-LabToken.ps1) seeds that URL as the cache VM's read-only `http://<proxy>/pool-configuration.git`; the seed never gives a runner a writable remote, an operator-set URL is kept as configured, and runner sync only fetches. The seeded [guest installer](../../guest/ubuntu.server.26/ubuntu.server.26.pool-control-service.sh) uses the share's `pool-configuration.git` and `pool-control-service/`; another configuration URL can be configured. The seed also names the Syzygy's own pool, `syzygy-<host type>-N`, which pool-control reports as `defaultPoolId` on `/api/hostinfo`; [Start-Syzygy](../../test/lab/Start-Syzygy.ps1) and setup's lab mode create that pool with [New-Pool](../../test/pool/New-Pool.ps1) `-IfMissing` before pool-control starts.

```mermaid
sequenceDiagram
    participant pools-js as Pool browser
    participant pool-control-service as Pool control
    participant test-pool as Pool administration
    participant pool-configuration-git as pool-configuration.git
    participant pool-control-service-state-go as Control state
    participant caching-proxy-service as Caching proxy
    participant test-pool-sync-psm1 as Runner pool sync
    pools-js->>pool-control-service: Request configuration change
    pool-control-service->>test-pool: Invoke administration script
    test-pool->>pool-configuration-git: Validate commit push
    test-pool-->>pool-control-service: Mutation result
    pool-control-service->>pool-control-service-state-go: Record audit outcome
    pool-control-service-->>pools-js: Success or error
    alt Seeded proxy URL
        test-pool-sync-psm1->>caching-proxy-service: Fetch pool-configuration.git
        caching-proxy-service->>pool-configuration-git: Read bare repository
        caching-proxy-service-->>test-pool-sync-psm1: pools.yml snapshot
    else Other configured URL
        test-pool-sync-psm1->>pool-configuration-git: Fetch latest configuration
        pool-configuration-git-->>test-pool-sync-psm1: pools.yml snapshot
    end
    test-pool-sync-psm1->>test-pool-sync-psm1: Cache effective membership
```

[Control state](../../test/extension/pool-control-service/server/internal/state/state.go) persists audit and health data. Runner sync retains the last good checkout during transient fetch failure and upgrades schema version 2 and 3 documents to version 4 in memory; [Update-PoolConfigurationSchema.ps1](../../test/pool/Update-PoolConfigurationSchema.ps1) persists that upgrade. When the current key is absent, the pool-control guest still reads the legacy `YURUNA_POOL_INTENT_GIT_URL` line in `/etc/yuruna/pool.env` and `POOL_CONTROL_INTENT_GIT_URL` in its service environment file. Guest compatibility is read by administration validation and by the runner's planner from the project checkout, not by the sync. Effective configured state `run` admits ordinary dispatch, `paused` causes periodic configuration rechecks, and `drain` ends the runner at a dispatch boundary. Pool-control also exposes host-control, host-repair, and [host-update](#host-update) routes; [Lifecycle state](04-lifecycle-state.md) describes the independent runner gate.

## Pool worker join

[setup.ps1](../../install/setup.ps1) reports that it is retrieving the lab configuration after the operator supplies the dashboard address. [Test.SyzygyDiscovery](../../test/modules/Test.SyzygyDiscovery.psm1) reads the lab and service URLs from the [pool aggregator](../../test/extension/pool-aggregator-service/). It identifies the host that built the cache from the proxy's `/api/hostinfo` on port 9310 and falls back to a single live cache entry in the aggregator registry when the proxy cannot provide the identity. The aggregator's `/api/v1/syzygy` must confirm that host and gives the Syzygy service address used for configuration sync. The rotating lab code comes from Grafana's Prometheus data source because the aggregator's raw metrics endpoint listens on loopback.

[Test.SyzygyWorker](../../test/modules/Test.SyzygyWorker.psm1) exchanges the code for the internal authentication key and stores the key in the host vault. It runs [Convert-ToPoolWorker](../../test/pool/Convert-ToPoolWorker.ps1) against the advertised Syzygy service. The converter syncs the configuration, retires the local service VMs and shares approved for retirement, mounts the lab storage, and checks worker readiness. The formal `Test-Config.ps1` gate runs after enrollment in [setup completion](#pool-worker-setup-completion). The join restarts the local host service when enabled, reads a fresh lab code, and uses [Test.SyzygyMembership](../../test/modules/Test.SyzygyMembership.psm1) to assign the host through pool-control.

```mermaid
sequenceDiagram
    participant setup-ps1 as setup.ps1
    participant pool-aggregator-service as Pool aggregator
    participant caching-proxy-service as Caching proxy
    participant grafana as Grafana
    participant convert-to-pool-worker-ps1 as Convert-ToPoolWorker
    participant syzygy-service as Syzygy service
    participant pool-control-service as Pool control
    setup-ps1->>pool-aggregator-service: Read status and services
    pool-aggregator-service-->>setup-ps1: Lab, hosts, service URLs
    setup-ps1->>caching-proxy-service: Read builder host ID
    alt Proxy identifies builder
        caching-proxy-service-->>setup-ps1: localHostId
    else Use live registry
        setup-ps1->>setup-ps1: Select unique cache host
    end
    setup-ps1->>pool-aggregator-service: Read Syzygy entry
    pool-aggregator-service-->>setup-ps1: Confirmed service address
    setup-ps1->>grafana: Query rotating lab code
    grafana-->>setup-ps1: Six-character code
    setup-ps1->>pool-aggregator-service: Exchange code for key
    pool-aggregator-service-->>setup-ps1: Internal authentication key
    setup-ps1->>convert-to-pool-worker-ps1: Convert this host
    convert-to-pool-worker-ps1->>syzygy-service: Sync lab configuration
    syzygy-service-->>convert-to-pool-worker-ps1: Lab configuration
    convert-to-pool-worker-ps1-->>setup-ps1: Worker verified
    setup-ps1->>grafana: Refresh lab code
    grafana-->>setup-ps1: Six-character code
    setup-ps1->>pool-control-service: Read pools and default
    alt Host already assigned
        pool-control-service-->>setup-ps1: Existing membership
    else Syzygy or default pool
        setup-ps1->>pool-control-service: Log in, add host
        pool-control-service-->>setup-ps1: Pool assignment
    else No pool to join
        setup-ps1->>setup-ps1: Warn host stays unassigned
    end
```

Setup reads membership from pool-control's `/api/state` and the pool to join from its `/api/hostinfo`: the Syzygy's pool when the configuration store holds it, otherwise `default`, the pool of a lab set up before Syzygy pools. The login uses a session from the lab code, so the internal authentication key never reaches pool-control, and a lost add response is checked against a fresh `/api/state` read before setup reports failure.

## Pool worker setup completion

After a successful worker join, [setup.ps1](../../install/setup.ps1) offers to run [Enable-TestAutomation.ps1](../../test/lab/Enable-TestAutomation.ps1) on an interactive test host. An unattended run uses its configured decision. The automation command receives `-SkipPoolStorage` because enrollment has already configured storage. Setup then invokes [Test.ConfigPreflight.psm1](../../test/modules/Test.ConfigPreflight.psm1) to run [Test-Config.ps1](../../test/Test-Config.ps1) with `-SkipSend` and `-ExpectStorageConfigured`, even if automation was disabled or declined.

```mermaid
sequenceDiagram
    participant operator as Operator
    participant setup-ps1 as setup.ps1
    participant enable-test-automation-ps1 as Enable-TestAutomation.ps1
    participant test-config-ps1 as Test-Config.ps1
    participant start-runner-ps1 as Start-Runner.ps1
    participant start-test-runner-ps1 as Start-TestRunner.ps1
    opt Interactive test host
        setup-ps1->>operator: Offer test automation
        operator-->>setup-ps1: Accept or decline
    end
    opt Automation enabled
        setup-ps1->>enable-test-automation-ps1: Apply host settings
        enable-test-automation-ps1-->>setup-ps1: Outcome and conditions
    end
    setup-ps1->>test-config-ps1: Validate joined configuration
    test-config-ps1-->>setup-ps1: Verdict and advisories
    setup-ps1-->>operator: Report setup outcome
    opt Clean interactive handoff
        setup-ps1-->>operator: Show runner command
        opt Operator starts runner
            operator->>start-runner-ps1: Launch from test/
            start-runner-ps1->>start-test-runner-ps1: Start resident process
        end
    end
```

The gate checks extension overrides that exist in the local configuration store. Shipped templates supply defaults for extensions without overrides. If `transports.yml` is missing and its template exists, the gate records one run-level advisory, which setup prints separately from failures. The automation step records unmet host conditions when its child returns 2. Setup leaves the operator in `test/` with `pwsh -NoProfile -File ./Start-Runner.ps1` only when automation was enabled and no setup steps failed or recorded unmet conditions. The elevated Windows child reports readiness to the original setup shell, which performs the same handoff. The launcher starts the resident runner in a child PowerShell process and forwards its arguments and exit code. [Setup](../../install/setup.ps1), [run-level advisories](../../test/modules/Test.Output.psm1), [launcher](../../test/Start-Runner.ps1), [resident runner](../../test/Start-TestRunner.ps1)

## Stash upload and retrieval

Browser [new.js](../../test/extension/stash-service/server/internal/httpsrv/web/assets/new.js) creates stashes and [stash.js](../../test/extension/stash-service/server/internal/httpsrv/web/assets/stash.js) downloads them through routes in [handlers.go](../../test/extension/stash-service/server/internal/httpsrv/handlers.go). Browser uploads enter through [ingest.go](../../test/extension/stash-service/server/internal/sshsrv/ingest.go), SCP uploads through [sshsrv.go](../../test/extension/stash-service/server/internal/sshsrv/sshsrv.go), SFTP uploads through [sftp.go](../../test/extension/stash-service/server/internal/sshsrv/sftp.go), and all three share sshsrv.go's pending, target, and commit steps and [store.go](../../test/extension/stash-service/server/internal/store/store.go) finalization. [flush.go](../../test/extension/stash-service/server/internal/sshsrv/flush.go) moves buffered uploads when the share returns.

```mermaid
sequenceDiagram
    participant new-js as Stash upload page
    participant stash-js as Stash page
    participant stash-service as Stash service
    participant stash as Stash share
    participant stash-sqlite as Local metadata
    participant buffer as Local buffer
    new-js->>stash-service: POST api/stashes
    stash-service->>stash-sqlite: Reserve pending ID
    alt Share online
        stash-service->>stash: Store artifact
    else Share offline
        stash-service->>buffer: Store buffered artifact
    end
    stash-service->>stash-sqlite: Complete upload record
    alt Share online
        stash-service->>stash: Write metadata sidecar
        alt Sidecar committed
            stash-service-->>new-js: ID and permalink
        else Sidecar retries exhausted
            stash-service-->>new-js: Stored artifact, metadata error
        end
    else Buffered artifact
        stash-service-->>new-js: ID and permalink
    end
    opt Share recovers
        stash-service->>buffer: Read buffered artifact
        stash-service->>stash: Copy artifact sidecar
        stash-service->>stash-sqlite: Clear buffered flag
        stash-service->>buffer: Delete local artifact
    end
    stash-js->>stash-service: GET download/host/date/id
    alt Local upload
        stash-service->>stash-sqlite: Resolve artifact path
    else Another host
        stash-service->>stash: Resolve shared sidecar
    end
    alt Artifact buffered
        stash-service->>buffer: Read artifact bytes
        buffer-->>stash-service: Buffered content
    else Artifact on share
        stash-service->>stash: Read artifact bytes
        stash-->>stash-service: Stored content
    end
    stash-service-->>stash-js: Download bytes
```

[stash-service.base.user-data](../../host/vmconfig/stash-service.base.user-data) mounts the dedicated share at `/mnt/ystash-nas`. [ubuntu.server.26.stash-service.sh](../../guest/ubuntu.server.26/ubuntu.server.26.stash-service.sh) selects `stash/<hostId>/`, containing `hostkey/` and `files/yyyy/mm/dd/`. Committed artifacts carry `.yuruna.meta.json` sidecars so metadata survives a service reimage. Other hosts' uploads resolve through those sidecars; their unflushed local buffers are unavailable through the share.

The SQLite index `stash.sqlite` stays in `/var/lib/stash-service/metadata`; the offline buffer stays in `/var/lib/stash-service/buffer`. [config.go](../../test/extension/stash-service/server/internal/config/config.go) defines these paths and the buffer ceiling. An unavailable share causes buffering; reaching the fixed 5 GiB ceiling rejects new uploads. Without configured stash storage, the installer selects the local fallback `/var/lib/stash-service/share-local`.

The same commit function in
[sshsrv.go](../../test/extension/stash-service/server/internal/sshsrv/sshsrv.go)
serves browser, SCP, and SFTP uploads. A share-side sidecar gets three write
attempts; exhaustion returns an error after the artifact and local metadata
already exist. The diagram therefore acknowledges success only after that
sidecar, or after a buffered commit that schedules later flushing. During a
flush, a sidecar or metadata-update failure keeps the local buffered copy for
another pass. Per-file content is capped at 100 MiB and marked truncated when
longer. HTTP creates additionally cap multipart bodies at 512 MiB and 64 files;
at most four multipart creates are received at once, and another answers 503;
text bodies are bounded to 100 MiB plus framing, with only one large text body
read at a time and a five-minute read deadline.

## Host configuration edits

The status configuration page posts a revision-checked edit to the host
service. The diagram follows an existing registered document through the
editor, HTTP handler, and file provider. [Configuration page](../../test/status/config.html),
[browser editor](../../test/status/yuruna.common.js),
[configuration routes](../../test/service/Invoke-HostServiceRuntime.ps1),
[document store](../../automation/Yuruna.Configuration.psm1).

```mermaid
sequenceDiagram
    participant config-html as Config editor
    participant invoke-host-service-runtime-ps1 as Host service
    participant yuruna-configuration-psm1 as Configuration store
    participant config-current as Current document
    participant config-previous as Previous revisions
    config-html->>invoke-host-service-runtime-ps1: GET configuration
    invoke-host-service-runtime-ps1->>yuruna-configuration-psm1: Read registered document
    yuruna-configuration-psm1->>config-current: Read current bytes
    config-current-->>yuruna-configuration-psm1: Document bytes
    yuruna-configuration-psm1-->>invoke-host-service-runtime-ps1: Content and revision
    invoke-host-service-runtime-ps1-->>config-html: Redacted view and ETag
    config-html->>invoke-host-service-runtime-ps1: POST with If-Match
    invoke-host-service-runtime-ps1->>yuruna-configuration-psm1: Merge and save
    yuruna-configuration-psm1->>config-current: Recheck under lock
    alt Revision changed
        yuruna-configuration-psm1-->>invoke-host-service-runtime-ps1: Revision conflict
        invoke-host-service-runtime-ps1-->>config-html: 409 Conflict
    else Revision matches
        opt Document content changed
            yuruna-configuration-psm1->>config-previous: Save previous bytes
            yuruna-configuration-psm1->>config-current: Replace current document
        end
        yuruna-configuration-psm1-->>invoke-host-service-runtime-ps1: Committed revision
        invoke-host-service-runtime-ps1-->>config-html: 200 and ETag
    end
```

`GET /control/config` lists registered configuration documents. The document
route `/control/config/<id>` returns editable fields, read-only metadata, and
markers for secret state. The write handler checks the revision before
accepting a body and checks it again under the document lock before validation
of the merged settings and replacement. A missing precondition returns 428.
Eligible absent documents can be created with `If-None-Match: *`. The
[data model](05-data-model.md#managed-host-configuration) shows where both
stores retain their history.

## Host update

The Diagnostics page's **Update host** button in [yuruna.common.js](../../test/status/yuruna.common.js) posts `control/host-update`, which [Invoke-HostServiceRuntime.ps1](../../test/service/Invoke-HostServiceRuntime.ps1) validates through [Test.StatusControlRoute.psm1](../../test/modules/Test.StatusControlRoute.psm1) and admits through [Test.HostOperationJournal.psm1](../../test/modules/Test.HostOperationJournal.psm1); `pwsh test/lab/Invoke-HostUpdate.ps1` on the host queues the same row, and pool-control's [hostupdate.go](../../test/extension/pool-control-service/server/internal/httpsrv/hostupdate.go) posts the same route for one remote host with a `yup1` proof it signs; the caller participant groups the Diagnostics page and that relay. The route launches nothing. The host controller, [Invoke-HostUpdateController.ps1](../../test/lab/Invoke-HostUpdateController.ps1) over [Test.HostUpdate.psm1](../../test/modules/Test.HostUpdate.psm1), runs under [yuruna-host-controller.service](../../host/ubuntu.kvm/host-controller/yuruna-host-controller.service) on Ubuntu KVM, under a [scheduled task](../../host/windows.hyper-v/host-controller/yuruna-host-controller.task.xml) on Windows, and on macOS in a `tmux` or `screen` session that an ordinary runner start from the desktop session starts; its shim ([shell](../../test/lab/yuruna-host-controller-shim.sh) or [PowerShell](../../test/lab/yuruna-host-controller-shim.ps1)) starts it from a private snapshot of the code, so a pull never changes the code running the update. The phase-step participant groups [Invoke-HostUpdateStep.ps1](../../test/lab/Invoke-HostUpdateStep.ps1) and [Test.HostUpdateStep.psm1](../../test/modules/Test.HostUpdateStep.psm1); the runner participant groups the resident [Start-TestRunner.ps1](../../test/Start-TestRunner.ps1) and its gate.

```mermaid
sequenceDiagram
    participant yuruna-common-js as Diagnostics page
    participant start-host-service-ps1 as Host service
    participant host-operation-journal as Request journal
    participant invoke-host-update-controller-ps1 as Host controller
    participant invoke-host-update-step-ps1 as Phase step
    participant start-test-runner-ps1 as Resident runner
    participant host-update-state-json as Update state
    yuruna-common-js->>start-host-service-ps1: POST control/host-update
    alt Authorized, controller locked
        start-host-service-ps1->>host-operation-journal: Queue host-update row
        start-host-service-ps1-->>yuruna-common-js: Queued and stateUrl
    else Unauthorized or controller absent
        start-host-service-ps1-->>yuruna-common-js: Refused, nothing queued
    end
    invoke-host-update-controller-ps1->>host-operation-journal: Claim oldest request
    loop Each scope phase
        alt drain
            invoke-host-update-controller-ps1->>start-test-runner-ps1: Close gate, await cycle
        else Step phase
            invoke-host-update-controller-ps1->>invoke-host-update-step-ps1: Start detached step
            opt stop_runner
                invoke-host-update-step-ps1->>start-test-runner-ps1: Stop by identity
            end
            opt update_source
                invoke-host-update-step-ps1->>invoke-host-update-step-ps1: Pull framework checkout
            end
            opt start_listener
                invoke-host-update-step-ps1->>start-host-service-ps1: Start listener if down
            end
            opt start_runner
                invoke-host-update-step-ps1->>start-test-runner-ps1: Start in console
                start-test-runner-ps1-->>invoke-host-update-step-ps1: Readiness acknowledgment
            end
            invoke-host-update-step-ps1-->>invoke-host-update-controller-ps1: Phase result file
        end
        invoke-host-update-controller-ps1->>host-operation-journal: Record phase outcome
        invoke-host-update-controller-ps1->>host-update-state-json: Publish progress
    end
    loop Until terminal verdict
        yuruna-common-js->>start-host-service-ps1: GET host-update state
        start-host-service-ps1->>host-update-state-json: Read runtime file
        start-host-service-ps1-->>yuruna-common-js: Phase and verdict
    end
```

The route queues only while a controller holds `host-controller.lock`, and only for a loopback connection whose single `Host` header names this host's loopback listener or for a caller whose `yup1` update proof pool-control signed and this host verifies with the key in its `pool-control.record`; otherwise it answers `403` with `update_proof_missing` or another proof verdict, or `503` with `controller_absent`, and `409` when the scope is unavailable or another host operation is active; its queued drain is always `after-cycle`. The `restart` scope runs `preflight`, `drain`, `stop_runner`, `update_source`, `start_listener`, and `start_runner` in order; the `full` scope adds `install`, `upgrade_pwsh` (Windows only) and `enable` after `update_source`, and a host lists it only while the controller's elevation probe passes. Every phase except `drain` runs as a detached step child whose output and result stay in the controller's work folder, and each phase's attempts and outcome are recorded in the journal row, so a controller that starts again continues the walk from the journal. `update_source` runs the framework pull a cycle runs, `start_runner` starts the runner in a console when it can (a `tmux` session on KVM and macOS, a window of its own on Windows) and opens the gate after the acknowledgment, and a failure there leaves the update `recovering` with timed retries. The controller publishes `runtime/host-update.state.json` and `runtime/host-controller.state.json` every five seconds. The Diagnostics page keeps polling while the listener does not answer, and `/control/control-status` reports `update.availability` from the route's modules, the controller lock, the journal, and the controller's published state.

## The stderr.log / rc sidecar contract

Deployment logs ending in `.stderr.log` contain captured stdout and stderr. Producers are [Yuruna.Resource.psm1](../../automation/Yuruna.Resource.psm1), [Yuruna.Component.psm1](../../automation/Yuruna.Component.psm1), [Yuruna.Workload.psm1](../../automation/Yuruna.Workload.psm1), and [Yuruna.Retry.psm1](../../automation/Yuruna.Retry.psm1). Sections identify their command or label and `exit=N`; retries include attempt information. Labels, captured output, and retry events first pass through `Protect-YurunaSecretText` in Yuruna.Retry.psm1. Its environment-name matcher covers password, passwd, passphrase, secret, token, credential, and API/private/access key forms; a bare `key` name does not match. Workload manifests, console lines, and the component phase use the same [secret-value redaction rule](../architecture.md#reusable-conventions). The companion `.rc` contains the most recently completed logged operation's native exit code, which can differ from aggregate phase success.

| Producer | Project-relative log | Companion |
|---|---|---|
| Resource | `.yuruna/<cloud>/resources/<resourceName>/tofu.stderr.log` | `tofu.rc` |
| Component | `.yuruna/<cloud>/components/docker.stderr.log` | `docker.rc` |
| Local chart | `.yuruna/<cloud>/workloads/<context>/<installName>/helm.stderr.log` | `helm.rc` |
| Other workload | `.yuruna/<cloud>/workloads/<context>/<tool>.stderr.log` | `<tool>.rc` |

Resources reset the pair at each pass, then capture init, plan or apply, and output through the retry helper. Components reset once per phase and append every component's configured commands. Local charts reset per chart and log lint and installation; pending-release recovery output is appended when needed, but recovery/status probes do not each rewrite `helm.rc`. Other workload kinds append by tool and update sidecars after the retry helper returns.

[Get-SystemDiagnostic.ps1](../../automation/Get-SystemDiagnostic.ps1) recursively scans beneath its framework root with `-Force` for `*.stderr.log`, bounded to depth 12, the first 100 files, and a 10-second deadline. It reports the companion sidecar and displays the last 64 KiB of large logs after redacting them with an embedded copy of that rule, which also replaces secret assignments and GitHub token shapes, because the script runs as one file on guests. Separate gap heuristics compare OpenTofu state and the `globalVariables` namespaces in `resources.output.yml` with the cluster. A native zero exit is insufficient to establish overall success: chart deployment also rejects terminal Helm error output, and diagnostics can detect resources without releases.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.11

[Architecture](../architecture.md) | [Design overview](README.md)
