# Component breakdown

These flowcharts map each Level-1 boundary to its current public scripts, modules, and artifact families.

Section order and titles match [Context and components](01-context-and-components.md).
A family box groups the sources listed below it. Each view contains at most
seven boxes; arrows identify the stated calls or dependencies, and unconnected
boxes are inventory rather than additional execution steps.

## Provisioning

```mermaid
flowchart LR
    install["OS bootstrappers"]
    setup-ps1["setup.ps1"]
    enable-test-automation-ps1["Host preparation"]
    yuruna-host-setup-psm1["Yuruna.HostSetup"]
    new-local-lab-storage-ps1["Storage preparation"]
    test-service["Service launchers"]
    test-lab["Lab administration"]
    %% optional: only the macOS bootstrapper applies host settings.
    install -.->|macOS host settings| enable-test-automation-ps1
    %% optional: setup.runTests or the worker's final choice can skip host settings.
    setup-ps1 -.-> enable-test-automation-ps1
    enable-test-automation-ps1 --> yuruna-host-setup-psm1
    %% optional: standalone or lab setup prepares storage when configured.
    setup-ps1 -.-> new-local-lab-storage-ps1
    %% optional: standalone or lab setup launches local services.
    setup-ps1 -.-> test-service
    %% optional: lab mode only.
    setup-ps1 -.->|lab initialization| test-lab
    %% optional: worker mode only.
    setup-ps1 -.->|worker join| test-lab
    test-lab -->|Syzygy service controls| test-service
```

Sources: the [Windows](../../install/windows.hyper-v.ps1),
[Ubuntu](../../install/ubuntu.kvm.sh), and [macOS](../../install/macos.utm.sh)
bootstrappers install prerequisites, move each tool they manage to the newest
compatible release its own source offers, clone the repository, run a
[Test-Requirement](../../automation/Test-Requirement.ps1) check against the
[version floors](../../automation/Yuruna.Requirement.yml), and end with an
advisory "Newer versions available" report: every managed tool whose source
still offers a newer version, with the reason the run left it there, and
"unknown" for a lookup that did not answer; the report never fails the run.
PowerShell moves through its platform source, each attempt judged by the
version `pwsh` answers afterward. Ubuntu moves an apt-installed package through
its configured source unless the operator holds it, then through the release's
own `.deb`, verified against the release's `hashes.sha256` in a directory only
root can write, then through a pinned installer-owned Microsoft Ubuntu 24.04
suite for `powershell` alone, removed once another source offers it, and a
tarball last. Native apt sources use the Microsoft signing key for the host
release. The Ryzen source repair verifies and builds Git upstream when the
system package falls short or an earlier installer build needs replacement.
macOS installs Homebrew Python and Node, and promotes updated PowerShell and
Tesseract for services that resolve tools through `/usr/local/bin`. The cask
can take over a DMG-installed UTM when service VMs are stopped. The attended
Windows PowerShell upgrade helper runs `winget` after the installer exits,
then verifies the active runtime. Windows selects the ADK servicing family
and uses the current Tesseract WinGet channel. Windows and Ubuntu report
Tesseract security fixes their selected package sources still lack.
A powershell-yaml or PSScriptAnalyzer copy older than its pinned,
hash-checked version gets the pin installed beside it, since an import loads
the highest version; [Install-TestModule](../../tools/Install-TestModule.ps1)
holds that pinned installer, which the Windows bootstrapper also embeds.
Before they update a checkout, they save a private recovery snapshot of a
running runner's options and stop the runner and host service; when a runner
was recorded, they print the
[Start-RecordedTestRunner](../../test/lab/Start-RecordedTestRunner.ps1) command
that restarts it explicitly after setup.
The operator runs setup.ps1 separately: there is no bootstrap-to-setup
invocation. Windows and Ubuntu print an Enable-TestAutomation command; macOS
applies its host settings with -SkipPoolStorage and reports any remaining
operator action. [setup.ps1](../../install/setup.ps1) runs in one of three
modes: a standalone host, a lab beacon, or a pool worker that joins an existing
Syzygy lab. It creates `test.config.yml` from its template, refreshing an
existing file only when the run supplies a project URL or NAS storage; a worker
run keeps an existing file and writes only a project URL from its answer file.
Standalone and lab runs apply host settings through
[Enable-TestAutomation](../../test/lab/Enable-TestAutomation.ps1) if
`setup.runTests` is enabled. They continue with storage preparation, the
caching-proxy launcher, a wait for the pool aggregator, the stash launcher
when configured, and the Test-Config gate. The download-agent launcher and
lab steps follow the gate. [Service VM launchers](../../test/service/),
[configuration gate](../../test/modules/Test.ConfigPreflight.psm1).
After the caching proxy starts, setup points `vmStart.cachingProxyIp` at
it and enrolls the proxy's Git mirror verification key under
`repositories.mirror` through
[Test.CachingProxyService](../../test/modules/Test.CachingProxyService.psm1),
leaving a different proxy address that the operator set unchanged.
`-AnswerFile` runs setup unattended. An interactive run can save the resolved
answers under `config/current/setup.answers.<type>.yml` for reuse, where the
type is `standalone`, `lab`, or `worker`. A worker run takes the lab's dashboard
address in `syzygy.address`, which accepts the line Start-Syzygy prints.
[Test.SyzygyDiscovery](../../test/modules/Test.SyzygyDiscovery.psm1) reads the
lab's services from the aggregator, and
[Test.SyzygyWorker](../../test/modules/Test.SyzygyWorker.psm1) lists the local
service VMs and SMB shares the join retires; setup asks before retiring them
(`syzygy.retireLocalServices`). Test.SyzygyWorker then converts the host with
[Convert-ToPoolWorker](../../test/pool/Convert-ToPoolWorker.ps1) and adds it
to a pool through
[Test.SyzygyMembership](../../test/modules/Test.SyzygyMembership.psm1).
After the join, a worker run offers to enable host automation and validates
the joined configuration with storage expected. An answer file supplies the
automation choice for an unattended worker. A successful attended run with
automation enabled and no unmet setup conditions changes into `test/` and
prints `pwsh -NoProfile -File ./Start-Runner.ps1`. The original shell takes
that handoff when Windows setup used an elevated child.
[Setup](../../install/setup.ps1), [runner launcher](../../test/Start-Runner.ps1),
[pool worker join](03-data-flows.md#pool-worker-join).

The host dispatcher uses
[Yuruna.HostRedirect](../../automation/Yuruna.HostRedirect.psm1) to select the
platform script; those scripts import
[Yuruna.HostSetup](../../automation/Yuruna.HostSetup.psm1).

Storage preparation groups
[New-LocalLabStorage](../../test/lab/New-LocalLabStorage.ps1) with setup's configured
NAS path. For a NAS, setup writes the pool and stash share coordinates after a
backup and a `previous -> new` report, stores an operator-supplied NAS password
in the authentication vault, then mounts and verifies both shares;
`storage.onFailure: local` falls back to local shares. Storage is prepared
before the service guests. On Windows [Test.PoolStorage](../../test/modules/Test.PoolStorage.psm1)
creates remote subfolders through a temporary parent-share mount on a spare
drive. It excludes configured drive letters, live mappings, and disconnected
mappings Windows saved in the user's registry. Lab administration
groups [test/lab/](../../test/lab/) and the [test/pool/](../../test/pool/)
administration scripts, including token initialization, pool creation,
enrollment, storage administration,
[Invoke-HostRepair](../../test/lab/Invoke-HostRepair.ps1), and the
[Start-Syzygy](../../test/lab/Start-Syzygy.ps1) and
[Stop-Syzygy](../../test/lab/Stop-Syzygy.ps1) controls, which run the four
service VM scripts in order and in reverse. Stop-Syzygy then stops the
configuration, Syzygy, and host services. The pool-control
service invokes the same pool scripts.
Start-Syzygy first reviews the lab settings through
[Test.LabStorageSetup](../../test/modules/Test.LabStorageSetup.psm1), with a
30-second choice to keep them; a new or redefined lab names a `LabFolder`
(`networkStorage.labFolder`, `syzygy/<host type>` by default) under the local
or NAS storage parent, so several labs share one NAS. Storage without a
`LabFolder` is not kept: Start-Syzygy asks for one as for new storage, and a
run that cannot ask stops. Start-Syzygy names the service VMs and their guest
hostnames `yuruna-<service>-N` from the last part of the host's LAN address
([Test.Syzygy](../../test/modules/Test.Syzygy.psm1)), starts the Syzygy service
on the host, retires a deployment named for a previous address, and creates
the Syzygy's own pool,
`syzygy-<host type>-N`, when it is missing, in a configuration store it builds
under the LabFolder share once the pool mount point is proven to hold that
share. An explicit `pool.configurationGitUrl` outside the LabFolder still wins
and draws a warning. When a `LabFolder` is set, a
storage change forces the four guests to rebuild until a start records it, and
the run ends by checking the share mounts of the stash, pool-control, and
download-agent guests. A guest built for a share the configuration no longer
names releases that share in
[yuruna-nas-credential.sh](../../automation/yuruna-nas-credential.sh) and fails
its refresh until it is rebuilt; the check reports it as moved, with the
rebuild command. Stop-Syzygy prefers the names of active local Syzygy VMs.
When storage preparation creates a tier directory, it writes a `syzygy.tag`
with the local host ID hash. Existing directories keep their original tag.
[Local lab storage](../../test/lab/New-Lab.ps1),
[NAS lab storage](../../test/modules/Test.PoolStorage.psm1).

[Remove-Syzygy](../../test/lab/Remove-Syzygy.ps1) previews the saved
LabFolder, pool and stash paths, and active service VMs. After confirmation,
it checks the host ID hash in each storage root's `syzygy.tag`. A missing
tag or a tag from another host requires a second confirmation. A malformed
or unreadable tag blocks removal. The approved teardown removes the tier
roots and their named LabFolder once it is empty.
[Update-Syzygy](../../test/lab/Update-Syzygy.ps1) asks Start-Syzygy's questions
first, waits for a new commit on the checkout's upstream, pulls it, and runs
Start-Syzygy in a new process. [Invoke-HostUpdate](../../test/lab/Invoke-HostUpdate.ps1)
queues a host update, the request the Diagnostics page's **Update host** sends, as
one row in the private request journal, and its `-Release` ends one that cannot
end on its own. Its `restart` scope stops the runner, updates the source, and
starts the runner again; `full`, which a host offers while its elevation probe
passes, also runs the checkout's bootstrapper with `--unattended` (`-Unattended`
on Windows) and Enable-TestAutomation `-SkipPoolStorage -NoOperatorPrompt` in
between. An unattended bootstrapper never prompts, runs no git command, stops
nothing, refuses a first install or a live runner before its first change, and
writes its result record on every path.
The host controller,
[Invoke-HostUpdateController](../../test/lab/Invoke-HostUpdateController.ps1),
claims the row from a private snapshot of its code and runs every phase but the
drain as an
[Invoke-HostUpdateStep](../../test/lab/Invoke-HostUpdateStep.ps1) child; the
[shim](../../test/lab/yuruna-host-controller-shim.sh) starts it again when it
ends and goes back to the previous snapshot when a new one never starts. Each
provider's Enable-TestAutomation deploys the shim and a first snapshot, and its
Disable-TestAutomation removes them. On Ubuntu KVM,
[Enable-TestAutomation](../../host/ubuntu.kvm/Enable-TestAutomation.ps1) also
registers
[yuruna-host-controller.service](../../host/ubuntu.kvm/host-controller/yuruna-host-controller.service);
on Windows, [Enable-TestAutomation](../../host/windows.hyper-v/Enable-TestAutomation.ps1)
registers the scheduled task of
[yuruna-host-controller.task.xml](../../host/windows.hyper-v/host-controller/yuruna-host-controller.task.xml),
which runs [the PowerShell shim](../../test/lab/yuruna-host-controller-shim.ps1);
on macOS, [Enable-TestAutomation](../../host/macos.utm/Enable-TestAutomation.ps1)
registers nothing, and an ordinary runner start from the desktop session starts
the shim in a `tmux` or `screen` session named `yuruna-controller`.
Standalone and lab setup bring up the cache and start the stash when storage
is configured. The download-agent defaults off in standalone mode and on in
lab mode unless `downloadAgentService.enabled` overrides it. Lab mode enrolls the lab
token and adds the Syzygy's pool and pool-control. Setup adopts any healthy service
VM, the caching proxy included, unless `-Rebuild` is set; rebuilding applies
changed provisioning settings. Whenever it runs, the caching-proxy launcher
defaults to a full rebuild and authenticated pool CA trust recovery;
`-RepairPoolCaTrust:$false` permits its healthy-VM adoption path. Recovery verifies the proxy's signed CA statement
before enrolling the builder's public mirror key through audience-bound host
control. Existing CA pins remain until the next verified CA fetch. Unreachable
hosts receive individual pending-enrollment diagnostics; an explicit
`-RepairPoolCaTrust` makes incomplete enrollment fail the launcher. An interactive
[caching-proxy launcher](../../test/service/Start-CachingProxyServiceVM.ps1)
start also offers an optional GitHub token for the Git mirror; a supplied token
is stored in the host's authentication vault and forces a rebuild, so the new
seed carries it.

## Deploy engine

```mermaid
flowchart LR
    set-resource-ps1["Set-Resource.ps1"]
    set-component-ps1["Set-Component.ps1"]
    set-workload-ps1["Set-Workload.ps1"]
    yuruna-resource-psm1["Yuruna.Resource"]
    yuruna-component-psm1["Yuruna.Component"]
    yuruna-workload-psm1["Yuruna.Workload"]
    test-configuration-ps1["Checks and cleanup"]
    set-resource-ps1 --> yuruna-resource-psm1
    set-component-ps1 --> yuruna-component-psm1
    set-workload-ps1 --> yuruna-workload-psm1
    set-workload-ps1 -->|runtime check| test-configuration-ps1
    yuruna-resource-psm1 -->|configuration validation| test-configuration-ps1
    yuruna-component-psm1 -->|configuration validation| test-configuration-ps1
    yuruna-workload-psm1 -->|configuration validation| test-configuration-ps1
```

Sources: [Set-Resource](../../automation/Set-Resource.ps1),
[Set-Component](../../automation/Set-Component.ps1), and
[Set-Workload](../../automation/Set-Workload.ps1) import
[Yuruna.Resource](../../automation/Yuruna.Resource.psm1),
[Yuruna.Component](../../automation/Yuruna.Component.psm1), and
[Yuruna.Workload](../../automation/Yuruna.Workload.psm1), respectively.
The seventh box groups
[Test-Configuration](../../automation/Test-Configuration.ps1),
[Test-Requirement](../../automation/Test-Requirement.ps1),
[Test-Runtime](../../automation/Test-Runtime.ps1), and
[Invoke-Clear](../../automation/Invoke-Clear.ps1), together with their
[validation](../../automation/Yuruna.Validation.psm1),
[requirement](../../automation/Yuruna.Requirement.psm1),
[deployment-kind](../../automation/Yuruna.DeploymentKind.psm1), and
[cleanup](../../automation/Yuruna.Clear.psm1) modules. Cleanup is an explicit
entry point, not an automatic fourth deployment phase.

The phase entry points do not invoke one another. The companion
[website guest script](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/ubuntu.server.26/ubuntu.server.26.workload.k8s.website.sh)
calls them in this order. The phase modules read the selected config directory,
use resource outputs, and return
[result manifests](../../automation/Yuruna.Result.psm1).
Resource templates resolve from the project first, then global/resources.
The workload module and validator share
[Yuruna.DeploymentKind](../../automation/Yuruna.DeploymentKind.psm1), whose current
built-ins are chart, kubectl, helm, and shell. Registry publication uses
[Yuruna.Component.Registry](../../automation/Yuruna.Component.Registry.psm1).
A retry skips a phase that passed before a later phase failed, when its input
hash and outputs still hold, through the
[deploy phase ledger](../../automation/Yuruna.DeployLedger.psm1); the last phase
passing deletes the ledger.
[yuruna.ps1](../../automation/yuruna.ps1) dispatches the same modules as one CLI,
and [Start-McpServer.ps1](../../test/service/Start-McpServer.ps1) exposes the entry
points as stdio MCP tools; neither adds a phase.

## Test harness

```mermaid
flowchart LR
    start-test-runner-ps1["Runner supervision"]
    test-sequence-runner-psm1["Sequence execution"]
    test-ocr-engine-psm1["OCR and diagnostics"]
    start-host-service-ps1["Host and lab services"]
    test-pool["Pool coordination"]
    test-extension["Extension services"]
    test-notify-psm1["Notifications"]
    start-test-runner-ps1 --> test-sequence-runner-psm1
    test-sequence-runner-psm1 --> test-ocr-engine-psm1
    start-test-runner-ps1 -->|host status| start-host-service-ps1
    start-test-runner-ps1 --> test-pool
    start-test-runner-ps1 --> test-notify-psm1
    test-sequence-runner-psm1 -->|extension calls, probes| test-extension
    %% optional: mirror mode off or no enrolled keys uses no mirror.
    start-test-runner-ps1 -.->|Git source selection| test-extension
```

Sources and aggregate membership:

| Box | Sources |
| --- | --- |
| Runner supervision | [Start-Runner](../../test/Start-Runner.ps1), [Start-TestRunner](../../test/Start-TestRunner.ps1), [Test.RunnerOuterLoop](../../test/modules/Test.RunnerOuterLoop.psm1), [Invoke-TestCycleRunner](../../test/modules/Invoke-TestCycleRunner.ps1), [Invoke-TestRunnerInnerLoop](../../test/modules/Invoke-TestRunnerInnerLoop.ps1), [Test.RunnerInnerLoop](../../test/modules/Test.RunnerInnerLoop.psm1), [Test.RunnerWatchdog](../../test/modules/Test.RunnerWatchdog.psm1), [Test.ConfigPreflight](../../test/modules/Test.ConfigPreflight.psm1), [Test.RunnerAttemptHistory](../../test/modules/Test.RunnerAttemptHistory.psm1), [Test.SourceSelection](../../test/modules/Test.SourceSelection.psm1), [Test.HostGit](../../test/modules/Test.HostGit.psm1), [Test.FrameworkRing](../../test/modules/Test.FrameworkRing.psm1), [Test.PrivateStateRepair](../../test/modules/Test.PrivateStateRepair.psm1), the one-shot [Invoke-TestProject](../../test/Invoke-TestProject.ps1) and [Debug-TestSequence](../../test/Debug-TestSequence.ps1) entry points, [Test.SingleInstance](../../test/modules/Test.SingleInstance.psm1), and runner identity/recovery modules in [test/modules/](../../test/modules/). |
| Sequence execution | [Test.SequenceRunner](../../test/modules/Test.SequenceRunner.psm1), [Test.SequenceEngine](../../test/modules/Test.SequenceEngine.psm1), [Test.SequenceHandler](../../test/modules/Test.SequenceHandler.psm1), [Test.SequencePlanner](../../test/modules/Test.SequencePlanner.psm1), [Test.Orchestrator](../../test/modules/Test.Orchestrator.psm1), [Test.Start-GuestOS](../../test/modules/Test.Start-GuestOS.psm1), [Test.Start-GuestWorkload](../../test/modules/Test.Start-GuestWorkload.psm1), [Test.StepPhrase](../../test/modules/Test.StepPhrase.psm1), [Test.WebHandler](../../test/modules/Test.WebHandler.psm1), [Test.WebSession](../../test/modules/Test.WebSession.psm1), [Test.SequenceSecret](../../test/modules/Test.SequenceSecret.psm1), the [workload MCP server](../../test/service/Start-WorkloadMcpServer.ps1) with its [worker](../../test/service/Invoke-WorkloadSession.ps1) and Test.Workload* modules, [sequences/](../../test/sequences/), and [schemas/](../../test/schemas/). |
| OCR and diagnostics | [Test.OcrEngine](../../test/modules/Test.OcrEngine.psm1), [Test.OcrMatch](../../test/modules/Test.OcrMatch.psm1), [Test.Tesseract](../../test/modules/Test.Tesseract.psm1), [Test.Ssh](../../test/modules/Test.Ssh.psm1), [Test.Diagnostic](../../test/modules/Test.Diagnostic.psm1), [Test.DiagnosticPreservation](../../test/modules/Test.DiagnosticPreservation.psm1), the [guest](../../test/Invoke-GuestDiagnosticWorker.ps1) and [host](../../test/modules/Invoke-HostDiagnosticWorker.ps1) diagnostic workers, [Get-SystemDiagnostic](../../automation/Get-SystemDiagnostic.ps1), and the [guest stall sampler](../../automation/guest-performance-snapshot.sh). |
| Host and lab services | [Start-HostService](../../test/service/Start-HostService.ps1) and its listener [Invoke-HostServiceRuntime](../../test/service/Invoke-HostServiceRuntime.ps1), [Start-SyzygyService](../../test/service/Start-SyzygyService.ps1), [Start-ConfigService](../../test/service/Start-ConfigService.ps1), [Repair-PrivateState.py](../../test/service/Repair-PrivateState.py), the [host address beacon](../../test/modules/Invoke-HostAddressBeacon.ps1) sidecar and [Test.HostAddressBeacon](../../test/modules/Test.HostAddressBeacon.psm1), [Test.HostMemoryMetrics](../../test/modules/Test.HostMemoryMetrics.psm1), and [status/](../../test/status/). |
| Pool coordination | [Test.PoolWorker](../../test/modules/Test.PoolWorker.psm1), [Test.PoolSync](../../test/modules/Test.PoolSync.psm1), [Test.PoolPush](../../test/modules/Test.PoolPush.psm1), [Test.PoolStorage](../../test/modules/Test.PoolStorage.psm1), [Test.PoolPlanner](../../test/modules/Test.PoolPlanner.psm1), and [Test.PoolAdmin](../../test/modules/Test.PoolAdmin.psm1). |
| Extension services | [extension/](../../test/extension/) holds authentication, digest, cache management/parser, download-agent, pool aggregator/control, stash, notification, and the shared SDK. The [caching-proxy extension](../../test/extension/caching-proxy-service/) also holds the Git mirror, and [Test.ServiceVm](../../test/modules/Test.ServiceVm.psm1) holds the start pipeline the service launchers share. The pool aggregator runs in the caching-proxy guest and splits polling, the Loki feed, rehydration, routes, extension merge, incidents, and pool state into [internal packages](../../test/extension/pool-aggregator-service/internal/). |
| Notifications | [Test.Notify](../../test/modules/Test.Notify.psm1), [Test.PoolNotifier](../../test/modules/Test.PoolNotifier.psm1), and configured providers in [notification/](../../test/extension/notification/). |

`Start-Runner.ps1` forwards arguments to `Start-TestRunner.ps1` in a child
PowerShell process. The runner stays attached to the console and host
operations recognize its command line. The outer runner supervises a fresh
cycle process, which launches an inner sequence process. The outer re-enters
its loop after an exception escapes it,
bounds each cycle process's working time with `testCycle.maxCycleSeconds`,
applies the step watchdog's bounds itself when that watchdog stands down, and
pulls the framework with its own loaded code when cycle processes keep ending
without an outcome; [Lifecycle state](04-lifecycle-state.md) shows these paths.
The [Test-Config gate](../../test/Test-Config.ps1) runs at startup and for each
cycle unless bypassed or inherited. Its verdict and transcript are kept per
attempt in a bounded attempt history, so the outer
runner separates gate refusals from watchdog kills and unexpected exits. The
gate resolves the framework and project revisions once through
Test.SourceSelection, and the inner process checks out the pinned project
commit from that handoff; while a network-only gate refusal holds the next
cycle, the outer runner polls source access the same way. Test.HostGit
accepts a caching-proxy Git mirror answer only with a receipt signed by an
enrolled `repositories.mirror` key. A stale signed receipt within
`repositories.mirror.mirrorOnlyMaxAgeSeconds` selects its retained pin without a
GitHub check unless that pin would roll the host back; other mirror outcomes use
GitHub according to the configured mode. A pool's `frameworkRing` block makes
non-canary members followers: each installs only the newest framework revision
the pool aggregator reports with enough canary passes, and otherwise stays where
it is. Canaries and pools without the block install the tip. The runner and
host service repair
private startup state before they start. Each runner then records how it was
started in `runtime/runner.session.json`, and its SIGHUP and SIGTERM handlers
write the signal to `runtime/runner.exit.json` before the signal ends the
process; the runner-status route reports both as `lastExit` while the runner is
gone, the next runner's boot-recovery event carries them as `previousRunner`,
and the pool aggregator shows a runner that died inside a cycle, its pid file
still present, as lost rather than stopped. These are processes on the host, rather
than additional network services. The watchdog follows the step heartbeat; OCR
and guest diagnostics supply sequence evidence. Test.Diagnostic also reads the
guest kernel's lockup, RCU stall, hung-task, oops, and panic reports from the
Hyper-V serial console and the guest recorder, and names a display driver whose
page flips time out as a display stall. That evidence adds no kernel-fault kind;
an enabled wait that ends on the serial-backed verdict is classified
`guest_display_stalled`, and an exhausted retry preserves that inner class.
The beacon's address records name the host's own moves during a failed step.
CPU-restart evidence remains advisory; its failed SSH readiness event carries
the VM, guest, phase, and caller invocation identities. An SSH banner-exchange
timeout is a `probe_timeout` cause, rather than evidence of an unreachable
network. Sequence execution also includes
[Test.Transport](../../test/modules/Test.Transport.psm1) for console input and
[Test.SequenceFailureState](../../test/modules/Test.SequenceFailureState.psm1)
for shared failure evidence; the latter reads the newest bucket an Ubuntu
installer's error hook uploaded since the step started into the record's
installer failure cause, which the inner loop also puts on the infra event a
lab stage sends to the pool. `fetchAndExecute` records envelope transfer details;
it retypes a damaged compact envelope once only when the guest confirms that the
payload was not prepared. The guest-side verifier is
[yuruna-fetch-context.sh](../../automation/yuruna-fetch-context.sh), in the shared
helpers family. [Data flows](03-data-flows.md) follows this exchange.
`startVm` and `stopVm` observe
VM state through the host driver and save console evidence when a guest stops
answering. A `retry` step with `restartVmBeforeRetry: coldPowerCycle`
power-cycles a stalled startup guest on all three hosts before its next
attempt; when the failed wait saw the installer still running, in its OCR tail
or the installer stage it retained, the restart must first select the installer
media, which only the Hyper-V driver can do, so other hosts end the retry
instead. Text waits ask a driver that exports a console second opinion
whether the guest stopped drawing; on UTM, a sustained inactive display with
static frames ends the wait as a livelock. Login waits and uncommitted password
prompts within an admitted cold-restart retry also end early when a
`hyperv_drm` or `virtio_gpu` display stopped presenting frames, once the console has stayed
unchanged and the serial console carries repeated reports from that driver
since the wait began. Only the Hyper-V driver exports the live serial reader
this end needs, so it applies to Hyper-V guests only. The retry can then
cold-restart the guest; waits that do
not enable this exit retain the stall as failure evidence.
The host status listener also runs
when testing is idle, and serves the native Linux and macOS memory gauges
from Test.HostMemoryMetrics on its metrics endpoint. The
caching-proxy launcher starts the host status and config services through
[Test.Prelude](../../test/modules/Test.Prelude.psm1), and the shared service-VM
start pipeline in [Test.ServiceVm](../../test/modules/Test.ServiceVm.psm1)
ensures the config service before it builds a stash, download-agent, or
pool-control guest that needs a NAS credential. The Syzygy listener uses a
separate runtime and port for lab discovery and service VM file delivery.
The host listener serves [the configuration editor](../../test/status/config.html).
Its control routes read registered document snapshots and enforce revision
checks on edits. The editor and the NAS credential service have separate
entry points and contracts. [Host listener](../../test/service/Invoke-HostServiceRuntime.ps1),
[Syzygy launcher](../../test/service/Start-SyzygyService.ps1),
[credential service](../../test/service/Start-ConfigService.ps1).

Sequence execution also reads step sentences.
[Test.StepPhrase](../../test/modules/Test.StepPhrase.psm1) replaces a `step:`
sentence, when the file is read, with the action steps of the phrase it matches
in [_phrases.yml](../../test/sequences/_phrases.yml) or a project library; no
library may redefine or overlap a phrase of another. Page steps, `webOpen` to
`webClose`, are registered by [Test.WebHandler](../../test/modules/Test.WebHandler.psm1)
and drive a headless browser in the guest through
[Test.WebSession](../../test/modules/Test.WebSession.psm1), which reaches the
browser's DevTools port over an SSH tunnel; a page ends no later than the
sequence that opened it. On KVM, Test.Transport presses `tapOn` clicks as absolute pointer
events sent through `virsh qemu-monitor-command`. When a non-sensitive
`fetchAndExecute` command is typed at the console in legacy staged lines, its evidence
keeps a console image and OCR text after each of the first 16 lines beside each
line's planned digest, to help tell lost input from a guest that failed to run
it. The `start.guest.ubuntu.server.*.ssh.yml`
sequences build a fresh Ubuntu guest without a console login: their
`sshWaitReady` step, given `currentPassword` and `newPassword`, rotates the
expired first-login password or sets it on a guest provisioned already, and the
sequence then commits the new password to the vault. The
[workload MCP server](../../test/service/Start-WorkloadMcpServer.ps1) drives the
same engine to author sequences against a running guest. Its front end answers
the stdio client within a call budget and never loads the engine; its
[worker](../../test/service/Invoke-WorkloadSession.ps1) holds the runtime's
one-shot lease for the session, runs each step through `Invoke-Sequence`, saves
what worked under [sequences/](../../test/sequences/), and replays a saved file
in a Debug-TestSequence child.
[Test.SequenceSecret](../../test/modules/Test.SequenceSecret.psm1) filters every
reply and session file for the secrets the session registered. The server is
grouped with sequence execution, the engine it drives, and adds no box.

The extension family contains more than seven implementations and remains one
aggregate here. Sequence steps call PowerShell extension methods through
[Test.Extension](../../test/modules/Test.Extension.psm1), and the
[lab-health gate](../../test/modules/Test.LabHealth.psm1) probes each area at
step boundaries; the Go daemons keep separate launch paths. The Git mirror
runs inside the caching-proxy extension:
[gitmirror.go](../../test/extension/caching-proxy-service/gitmirror.go) gives
the same daemon worker, reader, CGI, and credential roles, so
[git-mirror-worker.service](../../test/extension/caching-proxy-service/git-mirror-worker.service)
refreshes and signs the GitHub repositories,
[git-mirror-reader.service](../../test/extension/caching-proxy-service/git-mirror-reader.service)
serves them read-only, and
[git-mirror-http-backend.sh](../../test/extension/caching-proxy-service/git-mirror-http-backend.sh)
answers Git HTTP clones. Their runtime
placement and exchanges are expanded in [Deployment](06-deployment.md) and
[Data flows](03-data-flows.md). Host repair groups
[Test.HostRepair](../../test/modules/Test.HostRepair.psm1),
[Test.HostOperationJournal](../../test/modules/Test.HostOperationJournal.psm1),
[Test.HostRepairTrigger](../../test/modules/Test.HostRepairTrigger.psm1), and
[Test.HostRepairAuth](../../test/modules/Test.HostRepairAuth.psm1) with runner
supervision.
Host update groups [Test.HostUpdate](../../test/modules/Test.HostUpdate.psm1), the
host controller's snapshot, journal, locks, and runner gate, and
[Test.HostUpdateStep](../../test/modules/Test.HostUpdateStep.psm1), the work of
each phase, with runner supervision as well. Its rows share
Test.HostOperationJournal with host repair, and the host service's
`POST /control/host-update` route, which the Diagnostics page's **Update host**
calls from the host itself, queues the same row as the lab command. From
another machine, the page opens pool-control, whose `POST /api/host/update`
signs a `yup1` proof that the route verifies through
[Test.HostRepairAuth](../../test/modules/Test.HostRepairAuth.psm1) against the
public key in the host's `pool-control.record` before it queues the row.

## Providers

```mermaid
flowchart LR
    yuruna-host-contract-psm1["Host contract"]
    windows-hyper-v["windows.hyper-v"]
    ubuntu-kvm["ubuntu.kvm"]
    macos-utm["macos.utm"]
    host-modules["host/modules"]
    host-vmconfig["VM configuration"]
    guest["Guest families"]
    windows-hyper-v -->|asserts coverage| yuruna-host-contract-psm1
    ubuntu-kvm -->|asserts coverage| yuruna-host-contract-psm1
    macos-utm -->|asserts coverage| yuruna-host-contract-psm1
    windows-hyper-v --> host-modules
    ubuntu-kvm --> host-modules
    macos-utm --> host-modules
    windows-hyper-v --> host-vmconfig
    ubuntu-kvm --> host-vmconfig
    macos-utm --> host-vmconfig
    windows-hyper-v --> guest
    ubuntu-kvm --> guest
    macos-utm --> guest
```

Sources: [host contract](../../host/Yuruna.Host.Contract.psm1),
[Hyper-V driver](../../host/windows.hyper-v/modules/Yuruna.Host.psm1),
[KVM driver](../../host/ubuntu.kvm/modules/Yuruna.Host.psm1),
[UTM driver](../../host/macos.utm/modules/Yuruna.Host.psm1),
[host/modules/](../../host/modules/), [host/vmconfig/](../../host/vmconfig/), and
[guest/](../../guest/).
Each driver imports the contract and asserts at load time that it exports every
contract verb; its `modules/` folder holds the helper scripts the module
dot-sources, such as capture, lifecycle, screenshot, port-map, storage,
virtualization-repair, and service-guest helpers. It dispatches per-guest image and VM builders and implements
lifecycle, console input, screenshots, discovery, and networking. `Stop-VM` takes
`-ShutdownTimeoutSeconds` and `-NoForce` on all three drivers, so a sequence can
request a graceful shutdown and observe it through the host. Hyper-V captures
COM1 and UTM captures the guest UART's loopback port during a cycle, each through
a reader job found by name (on Hyper-V, its pipe name), so the driver re-import
between the runner's `Start-VM` and a sequence's own `startVm` finds the running
reader instead of arming a second one. Hyper-V's `Start-VM` first stops the
previous boot's reader, which would otherwise take the new boot's pipe; UTM arms
its reader before power-on, because QEMU drops what the guest writes while no
client is attached. UTM's stop requests the reader's end on a pool thread, waits
a few seconds, and kills the reader process only when its id and start time
still match those the job recorded, so a reader that ignores the request never
holds a teardown or a failure's save; arming skips a reader whose process is
gone even while its sidecar still names the port. The KVM and Hyper-V drivers delete a VM
directory only when no registered VM uses a file in it, after first finishing a
rename that stopped between the registration and the storage move; the KVM
orphan sweep likewise skips referenced disks. The Hyper-V and UTM drivers also export
`Get-VMConsoleSecondOpinion`, outside the contract, which reads the framebuffer
independently of the screenshot path. The Hyper-V driver also exports
`Read-VMSerialCapture` and `Get-VMCreationTime`, which give failure evidence
the console text written since a step's mark and the age that bounds every
timestamp an honest guest clock can print, and `Get-VMSerialCaptureLogPath`,
which names the live capture so a failed retry attempt keeps it before a
restart deletes it. UTM defines `Read-VMSerialCapture` but
does not export it, so its waits never end on a kernel report. Each provider
folder also holds the Enable/Disable-TestAutomation, Sync-HostConfiguration, and
Remove-OrphanedVMFiles scripts that the [test/lab/](../../test/lab/) dispatchers
select through [Yuruna.HostRedirect](../../automation/Yuruna.HostRedirect.psm1).

The KVM provider also holds
[Enable-DeepDiagnostics](../../host/ubuntu.kvm/Enable-DeepDiagnostics.ps1) and
[Disable-DeepDiagnostics](../../host/ubuntu.kvm/Disable-DeepDiagnostics.ps1), run
directly on a host under investigation, with
[Yuruna.Host.DeepDiagnostics](../../host/ubuntu.kvm/modules/Yuruna.Host.DeepDiagnostics.psm1)
and [deep-diagnostics/](../../host/ubuntu.kvm/deep-diagnostics/). They make a hard
freeze leave evidence and record every prior value for restoration.
[Receive-Netconsole](../../test/lab/Receive-Netconsole.ps1) receives the optional
kernel stream on another machine, and
[Test.Recovery](../../test/modules/Test.Recovery.psm1) copies the boot bundles
into host-restart evidence.

VM configuration groups the [host/vmconfig/](../../host/vmconfig/) cloud-init
seeds for guests and services (base user-data plus per-hypervisor overlays), the
Windows 11 `autounattend.xml` in each provider's builder, the UTM
`config.plist.template` files, and the seed renderers
[Yuruna.CloudInitTemplate](../../automation/Yuruna.CloudInitTemplate.psm1) and
[Yuruna.GuestSeed](../../automation/Yuruna.GuestSeed.psm1). The caching-proxy seed
carries a Zot sync self-test, and
[caching-proxy-service.zot-qualified.json](../../host/vmconfig/caching-proxy-service.zot-qualified.json)
records the release [Test-ZotRelease.py](../../tools/Test-ZotRelease.py) qualified.
The seed also installs `yuruna-release-asset-learn.py` under a one-minute timer:
it reads squid's log of GitHub release-download redirects and writes one exact
Store ID rule per release URL, filing the asset under the CDN object it
redirected to, so a stored asset is served without asking GitHub while GitHub's
own redirect is never stored under the asset's key;
[test_release_asset_learn.py](../../host/vmconfig/tests/test_release_asset_learn.py)
runs the learner out of the seed against stand-in logs.
The caching-proxy seed also installs the Git mirror worker and reader units and
their HTTP routes, and the ssl-bump CA that the building host keeps in its
private state, so a rebuilt proxy keeps its root, and a statement of that CA's
SHA-256 signed with the mirror signing key, which hosts that did not build the
proxy verify. Every service and test-guest builder stages its secret-bearing
seed media, including that CA key, the proxy's mirror signing key, a guest's
password or password hash, and any GitHub token, through
[Yuruna.SeedMedia](../../host/modules/Yuruna.SeedMedia.psm1) in the
host/modules box. The renderer also seeds integrity data: the stash,
download-agent, and pool-control seeds carry the SHA-256 of the framework
archive for the seeded commit, the caching-proxy seed carries a per-file SHA-256
manifest of the sources it builds, and the Linux guest and service seeds name
the proxy CA's fingerprint in `host.env`. The Ubuntu base seed installs
`yuruna-ssh-hostkeys.service`, a oneshot `ssh-keygen -A` ordered before
`ssh.service`, so a guest whose cold restart emptied the host keys that
cloud-init had just written still starts its SSH daemon. Its installer error hook
uploads `installer-cause.txt`, apt's error lines extracted from curtin's
archive, beside `network-at-failure.txt`, which probes the proxy baked into the
seed, because curtin writes that proxy into the target rather than into the
installer's own apt configuration. The Hyper-V and UTM Ubuntu
overlays install `yuruna-serial-journal.service`, which copies the journal to the
UART in its own process, so a stalled UART costs serial output rather than
blocking journald, `sudo`, and `sshd`. The UTM overlay ends the install with
`shutdown: poweroff`, and the `start.guest.ubuntu.server.*.macos.utm.yml` sequences
wait for that stop with `startVm` `installPowerOff: true` and `failurePatterns`
naming the installer's own error screens, so an installer that caught its error
and waits at a shell ends the wait as a pattern match instead of spending the
deadline on a known result, then cold-start the
installed system. The stash, download-agent, and
pool-control seeds carry configuration-service client certificates and
[yuruna-nas-credential.sh](../../automation/yuruna-nas-credential.sh) instead of
a NAS password.
The Ubuntu base seed's early commands also start a recorder that, for at most
two hours and until the late commands stop it, uploads a bounded snapshot of
the installer's logs, process wait state, and network to the host
service every minute, so an
installer that hangs before SSH and before its error hook still leaves evidence;
[Test.RunnerInnerLoop](../../test/modules/Test.RunnerInnerLoop.psm1) copies the latest
snapshot into the cycle folder unless it predates the cycle or the failed step.
Guest edges identify the scripts selected for the guest, not a requirement that
every driver execute every script.

The guest family groups amazon.linux.2023, ubuntu.server.24, ubuntu.server.26,
windows.11, macos.26, and [guest/shared](../../guest/shared/) helpers. Platform
support comes from the corresponding builder folders; the diagram does not imply
every provider supports every guest. macos.26 has a UTM builder only. That
[builder](../../host/macos.utm/guest.macos.26/New-VM.ps1) restores an IPSW into a
stopped VM bundle; the operator starts it and completes Setup Assistant. A
[guest update script](../../guest/macos.26/macos.26.update.sh) exists, but no
checked-in macos.26 start sequence automates initial setup. Hyper-V, libvirt,
and UTM retain their own native console and networking implementations.
When a guest update script materializes a pinned framework revision, it tries
the caching-proxy Git mirror first if the guest has the proxy address, then
GitHub.
Caching-proxy, stash, download-agent, and pool-control builders live under each
provider and reuse the shared seeds; the stash, download-agent, and pool-control
seeds run their ubuntu.server.26 service scripts, while the caching-proxy seed
carries its own setup in runcmd and has no guest service script. It fetches
extension sources from the building host's host service, or GitHub when that
host is unreachable, and builds only files matching the seeded manifest. The network
differences are expanded in [Deployment](06-deployment.md).

The service builders resolve a `-PlanOnly` preview before removing a working
guest or creating its replacement. On all three hosts the preview reads
existing credentials, SSH keys, storage coordinates, and network settings
without creating keys, vault entries, persistent seed state, or virtual
switches. A missing automatic credential is a planned creation; a missing
explicitly mapped credential still refuses the plan. The shared
[service pipeline](../../test/modules/Test.ServiceVm.psm1) runs that preview
before withdrawing the service's advertisement. The
[Hyper-V](../../host/windows.hyper-v/guest.stash-service/New-VM.ps1),
[KVM](../../host/ubuntu.kvm/guest.stash-service/New-VM.ps1), and
[UTM](../../host/macos.utm/guest.stash-service/New-VM.ps1) stash builders show
the same read-only ordering used by the service families.

## Project data

```mermaid
flowchart LR
    example["example projects"]
    template["template project"]
    config["config"]
    resources["resources"]
    components["components"]
    workloads["workloads"]
    test-runner-yml["Project tests"]
    example --> config
    template --> config
    config -->|references| resources
    config -->|references| components
    config -->|references| workloads
    example -->|supplies sequences| test-runner-yml
```

Sources in yuruna-project:
[example/README.md](https://github.com/alissonsol/yuruna-project/blob/main/example/README.md),
[template/README.md](https://github.com/alissonsol/yuruna-project/blob/main/template/README.md),
[website resources configuration](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/resources.yml),
[component configuration](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/components.yml),
[workload configuration](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/workloads.yml),
[Dockerfile](https://github.com/alissonsol/yuruna-project/blob/main/example/website/components/frontend/website/Dockerfile),
[Helm chart](https://github.com/alissonsol/yuruna-project/blob/main/example/website/workloads/frontend/website/Chart.yaml),
and [test/test.runner.yml](https://github.com/alissonsol/yuruna-project/blob/main/test/test.runner.yml).

The tests box groups the repository cycle plan with example and book sequence
definitions in [book/](https://github.com/alissonsol/yuruna-project/tree/main/book).
The website example's
[page check](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/workload.guest.ubuntu.server.26.k8s.website.page.ssh.yml)
chains on its SSH full-install sequence and checks the deployed pages in the
guest's browser with step sentences that resolve to page steps.
The current deployment examples select localhost, AWS, or Azure; no checked-in
GCP configuration is present. Examples contain projects below their name;
template itself contains
config, resources, components, and workloads without another project-name folder.
Project-wide sequences can live outside the deployable project roots, as in
[book/test/](https://github.com/alissonsol/yuruna-project/tree/main/book/test).
The companion [tools/](https://github.com/alissonsol/yuruna-project/tree/main/tools)
folder holds the shared example workload helper and build module used by example
guest and component scripts.
The authentication vault belongs to the harness, as detailed in
[Data model](05-data-model.md).

## Shared modules

```mermaid
flowchart LR
    yuruna-common-psm1["Shared configuration helpers"]
    fetch-and-execute-sh["Guest shell helpers"]
    yuruna-result-psm1["Results and logging"]
    yuruna-retry-psm1["Retry and credentials"]
    global["global templates"]
    globalization["Globalization"]
    tools["tools"]
```

Sources:
[Yuruna.Common](../../automation/Yuruna.Common.psm1),
[Yuruna.Configuration](../../automation/Yuruna.Configuration.psm1),
[Yuruna.VariableExpansion](../../automation/Yuruna.VariableExpansion.psm1),
[Import.Yaml](../../automation/Import.Yaml.psm1),
[fetch-and-execute.sh](../../automation/fetch-and-execute.sh),
[yuruna-retry.sh](../../automation/yuruna-retry.sh),
[yuruna-service-bringup.sh](../../automation/yuruna-service-bringup.sh),
[yuruna-host-locate.sh](../../automation/yuruna-host-locate.sh),
[yuruna-nas-credential.sh](../../automation/yuruna-nas-credential.sh),
[Yuruna.Result](../../automation/Yuruna.Result.psm1),
[Yuruna.Log](../../automation/Yuruna.Log.psm1),
[Yuruna.LogLevel](../../automation/Yuruna.LogLevel.psm1),
[Yuruna.Retry](../../automation/Yuruna.Retry.psm1),
[Yuruna.CredentialProvider](../../automation/Yuruna.CredentialProvider.psm1),
[global/](../../global/), [globalization/](../../globalization/), and
[tools/](../../tools/).

Seven boxes group related libraries and assets. Shared configuration helpers
include host, network, bounded-process, process-identity, PID-file lock, and
canonical-path helpers, YAML loading, and variable expansion. The configuration
module registers settings and vault documents, resolves their locations and
secret references, locks writes, and keeps exact-byte history. The PID-file lock implementation
in Yuruna.Common is shared by the
[pool-storage drain](../../test/modules/Test.PoolStorage.psm1) and
[pool push forwarder](../../test/modules/Invoke-PoolPushForwarder.ps1).
Guest shell helpers group the scripts that guest seeds and
guest scripts install or source: fetch-and-execute.sh, yuruna-fetch-context.sh,
yuruna-retry.sh, yuruna-run.sh, yuruna-web-browser.sh, yuruna-network.sh,
yuruna-versions.sh, yuruna-service-bringup.sh, yuruna-nas-credential.sh, the
yuruna-host-locate pair, Test-YurunaHost.ps1, and windows-guest-bootstrap.ps1. When the host
service is unreachable, fetch-and-execute.sh reads a pinned commit's files from
the caching-proxy Git mirror before GitHub, and yuruna-retry.sh provides the
pinned Git materializer that the guest update scripts also embed, plus the CA
self-heal that installs a proxy CA only when it matches the seeded fingerprint.
Its `curl` and `wget` wrappers retry a GitHub release download or
`releases/latest` lookup through a 30-minute window with each backoff capped at
two minutes, so a fetch lands soon after GitHub's release endpoints recover.
yuruna-web-browser.sh is never installed: the web session sends its text inside
each SSH command, so a guest restored from an old snapshot still runs the
current launcher that starts, holds, and stops its browser.
Results and logging include
completion manifests, log levels, and entry-point root and transcript resolution in Yuruna.LogLevel.
The deploy engine groups its validation, requirement, and deployment-kind
modules with its checks. Bootstrap installers also use the requirement check.
Retry and credentials group the
transient-operation helper, the secret redaction that retry labels, workload
logs, and component output share, and the registry authentication provider
catalog. The helper takes the same retry window, under which `tofu init` runs,
and its transient classifier includes etcd's request timeout and leader change
and the API server's not-serving answers, so kubectl deployments back off and
retry.
Global includes the shared [component](../../global/components/) and
[workload](../../global/workloads/) roots. `global/resources/` appears under
External services. The globalization aggregate includes
[Yuruna.Globalization](../../automation/Yuruna.Globalization.psm1), the
[Test.Catalog](../../test/modules/Test.Catalog.psm1) and
[Test.Locale](../../test/modules/Test.Locale.psm1) runtime it loads, and catalogs;
[Globalization](07-globalization.md) expands its language contract.
Tools include [Invoke-TestSuite](../../tools/Invoke-TestSuite.ps1) and its
[worker](../../tools/_InvokeOneSuite.ps1), which run isolated Pester suites and
retain validation evidence independently of the continuous VM runner; on Linux,
a selective run can reuse a suite's recorded pass when
[suite_impact.py](../../tools/suite_impact.py) shows every input it read is
unchanged. The tools also include
[Gate.Scope](../../tools/Gate.Scope.psm1), the scope resolver shared by the lint
and shellcheck gates, and
[Invoke-CrossRepoGate](../../tools/Invoke-CrossRepoGate.ps1), which runs its
gate rows, its project stages among them, from one throttled pool;
[Invoke-A11yCheck](../../tools/Invoke-A11yCheck.ps1), one of those rows,
measures Chrome and each Firefox color scheme and pointer in processes of
their own. The Git mirror release qualification tools also belong
to this box: [Invoke-GitMirrorQualification](../../tools/Invoke-GitMirrorQualification.ps1)
prepares candidate fixtures and merges native results,
[Invoke-GitMirrorNativeQualification](../../tools/Invoke-GitMirrorNativeQualification.ps1)
runs the checked-in [recipes](../../test/fixtures/git-mirror/) on a disposable
host, and [GitMirror.Qualification](../../tools/GitMirror.Qualification.psm1)
holds their shared checks. Runners, setup, and the proxy never load them.

## External services

```mermaid
flowchart LR
    localhost["Local cluster"]
    aws["AWS"]
    azure["Azure"]
    yuruna-credential-provider-psm1["Container registries"]
    yuruna-github-source-psm1["GitHub sources"]
    yuruna-host-download-psm1["Image and package upstreams"]
    notification["Notification transports"]
    localhost -->|image pulls| yuruna-credential-provider-psm1
    aws -->|image pulls| yuruna-credential-provider-psm1
    azure -->|image pulls| yuruna-credential-provider-psm1
```

Sources: [localhost resources](../../global/resources/localhost/),
[AWS resources](../../global/resources/aws/),
[Azure resources](../../global/resources/azure/),
[registry providers](../../automation/Yuruna.CredentialProvider.psm1),
[GitHub source resolution](../../automation/Yuruna.GitHubSource.psm1),
[host downloads](../../host/modules/Yuruna.HostDownload.psm1),
[guest setup](../../guest/), and
[notification providers](../../test/extension/notification/).

The cluster/cloud boxes group targets referenced by current resource templates:
localhost context/registry verification, AWS EKS/ECR, and Azure AKS/ACR plus the
checked-in resource-group, Linux VM, PostgreSQL, and storage-share templates.
Registry providers implement ACR, ECR, Google Artifact Registry, Docker Hub, and
generic Docker authentication. GAR support does not supply GCP provisioning.
GitHub sources also include the repositories that the caching-proxy Git mirror
worker refreshes, with the optional token described under Provisioning.
The localhost registry template checks a registry already started by the caller,
and context-copy copies an existing local Kubernetes context under the configured
destination name. Image and package upstreams include the container registries
the cache's Zot mirror syncs from, which the Zot sync self-test probes, and the
apt repositories whose metadata pairs the cache's apt index self-test reads, and
the GitHub release endpoints whose assets the cache serves from store once its
release-asset learner has filed them. The
registry providers authenticate the component phase's push; cluster pull access
comes from project workload configuration, such as the Azure website's
`docker-registry` secret.
Image and package upstreams also include Google's signed apt repository, from
which [ubuntu.browser.sh](../../guest/shared/ubuntu.browser.sh) installs the
browser for page steps, trusting its key by a pinned fingerprint because the lab
proxy re-signs HTTPS.
The AWS template exposes the Kubernetes control-plane API separately from
application ingress, as shown in [Deployment](06-deployment.md#aws-application-ingress).

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.11

[Architecture](../architecture.md) | [Design overview](README.md)
