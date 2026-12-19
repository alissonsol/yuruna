<a id="42d38664-0001"></a>

<a id="test-harness----architecture"></a>

# Test harness architecture

The operator scripts are in `operate/`. The test harness is in `framework/runner/`.
See [Yuruna architecture](architecture.md) for the framework design.
See [Yuruna Test Runner](../operate/README.md) for the operator procedures.

<a id="42d38664-0002"></a>

## Entry points

| Script | Purpose |
|--------|---------|
| `Start-RunnerConsole.ps1` | Starts the test runner in a separate process in this console. |
| `Start-TestRunner.ps1`                             | Test loop |
| `New-LocalTestUser.ps1`                            | Create a local OS user (Windows / macOS / Ubuntu), optionally with a password and machine-administrator rights, and register it in the default authentication `users.yml` |
| `Remove-TestVM.ps1`                           | Purge test VMs and per-VM artifacts |
| `service/Repair-CachingProxyForwarder.ps1`  | macOS/UTM: verify the cache VM is reachable on the LAN and refresh the `yuruna-caching-proxy-service` state file |
| `service/Start-CacheVM.ps1` / `service/Stop-CacheVM.ps1` | Expose the Cache VM to remote clients |
| `service/Start-HostService.ps1` / `service/Stop-HostService.ps1` | Detached HTTP status UI |
| `Test-CachingProxy.ps1`                            | Preflight a local or remote cache |
| `Test-RunnerConfig.ps1`                                  | Validate `test.config.yml` + optional notification send |
| `Invoke-ProjectCycle.ps1` | Runs one cycle. The inner runner replaces `data/work/project/` with a new clone. |
| `Debug-TestSequence.ps1`                                 | Dev helper: single sequence, any start/stop step |
| `check/Invoke-TesseractOcrProbe.ps1`                      | OCR sanity check via Tesseract (open-source; independent of WinRT) |
| `check/Invoke-WinRtOcrProbe.ps1`                          | OCR sanity check via WinRT -- also demonstrates the modern-pwsh "closed access" issue |

The paths in the table start in `operate/`. The seven scripts in this directory
include `Start-RunnerConsole.ps1`. The subdirectories group related operations.

- `operate/lab/` contains the commands for lab setup, local storage and token enrollment.
  It also contains the commands for host repair and remote repair credentials.
- `operate/pool/` contains the administration commands and configuration examples for pools.
- `operate/service/` contains the scripts for service VMs, local services and the caching proxy.
- `operate/check/` contains standalone checks.

The scripts use the internal modules in `framework/runner/modules/`.
The script `framework/tools/Test-AsciiNoBom.ps1` tests the encoding of files in the repository.

**Shared startup code.** `Initialize-YurunaEntryPoint` in
`framework/runner/modules/Test.Prelude.psm1` returns `$TestRoot`, `$RepoRoot`,
`$ModulesDir`, `$SequencesDir`, `$StatusDir` and `$ConfigPath`. Thus, `Start-TestRunner`,
`Invoke-InnerRunner`, `Debug-TestSequence` and `Invoke-ProjectCycle` use the same paths.
New entry points need no separate path calculations with `$PSScriptRoot`, `Split-Path` and
`Join-Path`.

Without `-ConfigPath`, the entry point uses the path that its parent sets in
`YURUNA_CONFIG_PATH`. If the variable is empty, it uses
`<RepoRoot>/config/current/test.config.yml`. Thus, the host service, service VM startup
and configuration check before each cycle use the same file as the parent process. If a
module is missing, `Initialize-YurunaEntryPointModuleSet` prevents startup, reports
`runner.entry_point_module_missing` and imports nothing.

**Exit codes.** Code `0` indicates success and `1` indicates a preflight failure. Code `2`
indicates an inconclusive check. For example, VM admission cannot identify if other guests
are active. The command `Invoke-ProjectCycle` returns the exit code from the cycle or `2`
if the cycle did not run. A drained or paused pool, a host operation or Ctrl+C can prevent
a cycle.

For a preflight failure, `Stop-WithReason` shows "STOP (exit 1) at &lt;Step&gt;" and the
reason. Operators and CI parsers can use this information to identify the failure.

<a id="42d38664-0003"></a>

## Cycle

Each iteration of `Start-TestRunner.ps1`:

1. Update the framework to its configured upstream revision, then re-read the
   preserved `test.config.yml`. The updater accepts rewritten Git history and
   keeps a recoverable previous revision; local file conflicts stop the attempt
   before a guest cycle starts. The project uses a separately validated fresh
   clone, so project updates do not depend on Git ancestry either.
2. Every 7 days by the shipped configuration (configurable): refresh base
   images via `Initialize-GuestImage.ps1`. The fallback when the setting is absent is 24h.
3. For each guest in the cycle plan resolved from `test/test.runner.yml` in the
   project repository (`guestSequence` is the fallback, read only when that
   file resolves no plan):
   - Make sure that `framework/host/<short-host>/<guestKey>/` exists. If the folder is
     missing, the test fails for that guest. Other guests still run unless
     `cycle.stopOnFailure` is active.
   - Clean the previous test VM.
   - `New-GuestVM.ps1` -> `Start-YurunaVM` -> poll until running -> screenshot
     checkpoints -> YAML sequences dispatched via the cycle planner.
4. On failure: clean up the test VM unless `cycle.stopOnFailure` is set,
   continue with other guests when allowed, and report the failed cycle.
   A guest whose start or workload stage ended on a wedged kernel
   (`guest_kernel_stalled`) is first removed and built again once in the same
   cycle, unless `cycle.stopOnFailure` is set or the cycle has already
   failed; only a second failure is reported.
   The outer runner sends a notification after the configured
   `failuresBeforeAlert` streak and enters its failure pause.

Ahead of each chain entry and each sequence step the
[lab-health gate](failure-schema.md#the-lab-health-gate-lab_health_-events) checks
the lab's declared services and **holds** the cycle -- the same parked state the
*Pause* button produces -- while one that was answering is away, resuming when it
returns. A service this host has never reached never holds, so a host with no
stash still fails fast rather than parking.

The runner removes obsolete temporary files at the start of each cycle. A cleanup error
does not cause the cycle to fail. After a .NET process ends, the runner can remove its
remaining `clr-debug-pipe-*`, `dotnet-diagnostic-*` and `CoreFxPipe_PSHost.*` entries. It
removes temporary entries of the harness after 12 hours.

The function `Get-YurunaStaleTempPattern` in `framework/automation/Yuruna.Common.psm1`
lists the permitted names. These include `yuruna-browser-profile-*`, seed folders and
obsolete `tmp*.tmp` files with a PowerShell transcript header. The runner keeps all other
entries. On Linux and macOS, the two cleanup operations remove only entries that belong to
the harness account. The runner logs the number of entries that each operation removed.

<a id="42d38664-0004"></a>

## Modes

Each sequence declares its own `keystrokeMechanism` (gui|ssh, default
gui), selecting how the harness drives the guest:

- `gui` -- keystroke injection (Hyper-V scancodes, UTM VNC/CGEvent).
- `ssh` -- routes workloads over SSH using a per-host key under
  `data/ssh/` that cloud-init injects into each guest.

Sequences live flat under `sequences/<name>.yml`; an SSH variant is a
distinct `<name>.ssh.yml` selected by its own name.

<a id="42d38664-0005"></a>

## Module responsibilities

Cross-host harness modules live in `framework/runner/modules/`. All host-specific
code (VM lifecycle, image fetch, screenshots, port maps, host proxy)
is delegated to a per-host driver module -- see [Yuruna.Host
contract](#yurunahost-contract).

Every module in `framework/runner/modules/` appears below, grouped by the question it
answers, so a new function can be placed without grepping the tree. Where a
family has one sibling per host or per platform, the siblings share a row: they
hold no logic beyond wiring their platform into the family's registry, so they
are never the right home for anything new.

**Sequence engine and cycle planning** -- what a step is, and which steps a
cycle runs:

| Module | Purpose |
|--------|---------|
| `Test.SequenceEngine`  | Engine driver: the step loop, `Wait-ForText`, and context callbacks for registered handlers -- see [Sequence engine layering](#sequence-engine-layering) |
| `Test.SequenceHandler` | Catalog of built-in verb Handler scriptblocks |
| `Test.WebHandler`      | Handler scriptblocks of the seven page verbs (webOpen to webClose), imported last by Test.SequenceHandler |
| `Test.Action`  | Per-verb metadata registry (FailureLabel, capability requirements, engine-behavior flags) consumed by the engine and the capability gate |
| `Test.SequenceVariable`| `${var}` and `${ext:area.Method(...)}` substitution in step text |
| `Test.SequenceResolve` | Parses a sequence YAML and resolves a sequence name to a file across the flat search path |
| `Test.StepPhrase`     | Reads `_phrases.yml` libraries and turns a step sentence into action steps |
| `Test.SequencePlanner` | Builds the per-cycle plan from `test.runner.yml` plus each sequence's `guestPrerequisites` chain |
| `Test.SequenceRunner`  | Chain planning + chain execution helpers for `Debug-TestSequence.ps1` |
| `Test.SequenceFailureState` | The single `$global:`-anchored failure-slot store that the engine and the handler catalog both read and write |
| `Test.SequenceSecret`  | Values a run resolved as secrets and the text filter over them, on only when `YURUNA_SECRET_FILTER` is `1` |
| `Test.WorkloadProtocol` | The frames, limits, operation ids and snapshot text shared by the workload MCP server and its worker |
| `Test.WorkloadSession` | The workload session worker's executor, variables, journal and validation |
| `Test.WorkloadRuntime` | Runtime ownership of a workload session: the lease, the owner cycle and the replay child |
| `Test.WorkloadSequenceFile` | The text of a saved sequence and its publication without overwrite |
| `Test.Orchestrator`    | Runs an orchestration sequence's inner sequences in-process under one `status.json` cycle |
| `Test.GuestStartup` / `Test.GuestWorkload` | The two runner tiles: the planner walks each top-level dependency chain, sends `start.*` sequences to the first, and sends everything else to the second |
| `Test.Capability`      | [Capability matrix](#42d38664-000f) and cycle-plan gate (refuses cycles whose sequences need an unwired host I/O backend) |
| `Test.WarmResume`      | Which failure classes an warm resume is sound for, plus the checkpoint that says which step to resume at |
| `Test.Backoff`         | Shared poll-delay math (exponential, jittered) for every filesystem-state wait loop |

Dispatcher modules use the `Test.<exported-cmdlet>.psm1` filename convention so
source searches and status-UI click-throughs land on their exported entry point.

**Driving and perceiving the guest** -- keyboard, mouse, screen, OCR, SSH:

| Module | Purpose |
|--------|---------|
| `Test.HostIO`          | Per-host I/O provider registry for `Send-VMKey` / `Send-VMText` / `Send-VMClick` -- see [Host I/O registry](host-io.md) |
| `Test.HostIO.{HyperV,Kvm,Utm}` | Registration-only wiring: bind each host platform to its backends. No logic |
| `Test.Transport`       | The backend bodies themselves -- PS/2 scancodes, VNC/RFB, AppleScript/CGEvent -- and the settle windows they need |
| `Test.KeyCodeRegistry` | Per-transport key-code and character tables the transports look up |
| `Test.VncProvider`     | VNC connection registry + `Repair-VncConnection`, which forces the next keystroke send to re-handshake after a cached handle goes stale and reports `{ Attempted, Effective, Mechanism }` |
| `Test.ScreenshotProvider` | Screenshot-capture provider registry + `Repair-ScreenshotRing`, which clears a VM's frame ring after a cold recovery |
| `Test.OcrEngine` / `Test.Tesseract` | Pluggable [OCR providers](ocr.md) and the Tesseract locate / install / invoke helpers |
| `Test.OcrMatch`        | OCR-tolerant normalization and matching (confusion groups) + the multi-engine combiner |
| `Test.OcrPath`         | `Resolve-OcrImagePath` -- copies a capture to a short temporary path when the real one is past a native OCR engine's path ceiling; shared by the Tesseract and WinRT providers |
| `Test.Ssh`             | Per-guest SSH keys, the mandatory host-key options, and the `ssh` / `scp` helpers, and the tunnel a web session keeps open (`Start-GuestSshTunnel`, `Stop-GuestSshTunnel`) |
| `Test.WebSession`      | Web sessions: the launcher command for the browser in the guest, the session table (`Open-GuestWebSession`, `Close-GuestWebSession`) and where a session ends; the Chrome DevTools Protocol client, the page reader and locator, and the page operations the page verbs call (Connect-WebCdp, Read-WebPageForest, Invoke-WebPageClick) |

**Host platform** -- what this machine is, and what it must be for a cycle to run:

| Module | Purpose |
|--------|---------|
| `Test.HostContract`    | Thin facade re-exporting the four `Test.Host*` siblings; new code imports the sibling directly |
| `Test.HostDetection`   | Host platform discovery, host-folder mapping, test VM-name derivation, minimum-requirement checks |
| `Test.HostBootstrap`   | `Initialize-YurunaHost` -- imports the matching `Yuruna.Host` driver into the runner's session |
| `Test.HostCondition` (+ `.Mac`, `.Windows`, `.Linux`) | Facade + per-platform Set/Assert/AssertMinimum triplets -- see [Host-condition registry](#host-condition-registry) |
| `Test.SourceSelection` | Host source settings read before the first update, credential-free source URLs, the installed source selection and the git source gate |
| `Test.GitOutageFixture` | Test fixture: redirects GitHub Git traffic and direct probes to loopback stand-ins, restored on disposal |
| `Test.HostGit`         | Cycle-start framework update (`Invoke-GitPull`), HEAD short hashes, verified project clone replacement, Windows file-locker PID diagnosis after `Remove-Item` failures (Restart Manager / PEB current-directory scanner), repository-access answers for pool UIs (`Get-HostRepositoryAccess`), and on-demand PSGallery installs (`powershell-yaml`, `PSScriptAnalyzer`) PowerShell 7 does not ship |
| `Test.HostAutomationState` | Records each host knob's prior value before `Enable-TestAutomation` writes it, so `Disable` can restore rather than guess |
| `Test.HostFacts`       | The machine's own hardware facts in the shape `/control/host-facts` serves them, including the storage-counting rules |
| `Test.HostSampling`    | Bounded host performance evidence retained independently of the inner runner: counter inventory, power status, VM snapshots and the VM livelock verdict (`Start-YurunaHostSampling`, `Get-YurunaVMLivelockVerdict`) |
| `Test.HostMemoryMetrics` | Native Linux and macOS memory gauges the host service exports; an unreadable or incomplete sample is never reported as zero |
| `Test.HostMetricsExporter` | Converges the Windows host-metrics exporter, the per-host Prometheus endpoint for memory commit, CPU, disk and Hyper-V VM state: package acquisition, service, firewall rule and probe (`Set-YurunaHostMetricsExporter`). Best-effort; never throws |
| `Test.HostIdentity`    | Hardware fingerprint + the operator-confirmed uuid reclaim that keeps a reimaged host's pool history from forking |
| `Test.HostIdentitySeed` | `Resolve-SeededHostID` -- the hardware-derived seed for a new `host.uuid`, derived only when needed, with a random fallback when hardware is unavailable or `YURUNA_HOST_ID_SEED` is `random` |
| `Test.HostAddressBeacon` | Push half of address discovery: re-announces this host when its address changes instead of waiting for the aggregator's pull |
| `Test.VMUtility`       | Cross-host VM helpers shared by every Yuruna.Host driver |
| `Test.ServiceGuest`       | Service-VM roster and the reachability probe that brings them back after a host reboot; the Preserve/Repair policy that decides what an unknown state means (`Get-ServiceGuestRuntimeState`), and restoration that carries each probe's reason, skips a service an operator stopped, and verifies the consumer endpoint within a shared deadline |
| `Test.ServiceCensus`   | Passive service-VM census written by the host address beacon without a single Apple Events call, the stop/start intents the service scripts publish, per-service-key operation locks, and the identity rows a host repair captures before it disrupts anything |
| `Test.SingleFlightLock` | Cross-process exclusive lock backed by an OS file lock held open for a whole operation's lifetime, not just its metadata write: bounded waits, lock ranks (HostOperation, then ServiceKey, then one of Admission, CensusMerge or Gate), self-verified exclusion, and state, ownership and file system qualification checks |
| `Test.HostRepair`     | Host-repair worker and its host-neutral pieces: the rung declaration (`Get-VirtualizationRepairRung`, available only where an executor exists and the platform is qualified), the 915-second budget and its phases, the verdict and exit-code table, the public `host-repair.state.json` projection and its heartbeat publisher, the capability summary, and the worker argument vector. Holds no driver import, so the host service can load it |
| `Test.HostOperationJournal` | The host-operation request journal (a critical record under the private root): admission under its own lock, claim, retry and abandonment, recovery records and the obligations a repair must discharge, the start-cycle reservation, and the recorded automation-grant subjects |
| `Test.HostOperationAuthorization` | Authorizes remote host repair through `Test-YurunaHostRepairAuthorization` in the listener and supplies the remote state summary. It generates and verifies versioned proofs with an explicit clock and tolerance for clock differences. The module stores a verification key for each host and requires owner-only access, no links and a matching host. For `operate/lab/Set-HostRepairCredential.ps1`, it supplies functions including `ConvertTo-YurunaHostRepairHostKeyLine`, which formats the key as a single-line secret. It imports only `Yuruna.Globalization`. Its suite uses the same test vectors as the Go verifier. |
| `Test.HostServiceFirewall`  | Per-OS allow rule that makes the host service port reachable from the LAN |
| `Test.RootArtifact`    | Finds and clears the root-owned state a `sudo` run of an entry point leaves behind (Unix only) |

**Runner lifecycle** -- starting, supervising and recovering the loop:

| Module | Purpose |
|--------|---------|
| `Test.Prelude`         | The canonical path bundle, module-set bootstrap and exit-code contract every entry point starts from |
| `Test.OuterRunner` | The test loop -- see [Test runner setup and outer runner](runner-outer-loop.md) |
| `Test.InnerRunner` | Per-cycle helpers threaded through one cycle by the inner runner |
| `Test.RunnerWatchdog`  | Out-of-process step watchdog; kills a wedged inner |
| `Test.RunnerHeartbeat` | A timer in the thread pool keeps the process heartbeat current while the runspace blocks |
| `Test.FaultInjection` | Named fault points chaos tests fire inside the composed loop, armed only by `YURUNA_FAULT_POINTS` plus a marker in the runtime folder |
| `Test.RunnerState`     | Explicit outer-runner state machine with persisted state + NDJSON transition events |
| `Test.RunnerAttemptHistory` | Per-attempt evidence directories under `runner-attempts/`, outer runner fault artifacts, and the bounded history index rebuilt from retained evidence (`Update-RunnerAttemptHistory`) |
| `Test.RunnerElevation` | Launch-time elevation contract: resolve it once while an operator is present, or refuse to start |
| `Test.PrivateStateRepair` | `Repair-YurunaStartupPrivateState` -- recovers private-state permissions at runner or host-service startup; elevates only on an explicit interactive request and never prompts an unattended caller |
| `Test.SingleInstance`  | Single-instance check shared by the runner trio (`Get-RunnerInstanceState`, `Stop-StaleRunner`); the process-table builder and identity classifier that decide which runner processes a repair may stop, the runner gate that holds spawns during a repair, the handoff token and readiness acknowledgment that bring the runner back, and the persisted launch record a resumed runner starts from |
| `Test.InnerSpawn`      | `New-InnerRunnerArgumentList` -- type-preserving `pwsh -Command` argv builder for the outer->inner spawn; `Start-YurunaDetachedProcess`, which starts a worker that outlives its launcher and confirms it with a handshake |
| `Test.Recovery`        | Startup recovery that detects and archives every stale state class a crashed cycle left behind; its handoff-preservation mode keeps operator controls and the reclaimed runner's records when a repair restarts the runner |
| `Test.HostRepairTrigger` | Automatic host-repair policy: per-cycle hypervisor-timeout evidence, the persisted count, the UTC-day attempt budget and the outer runner's post-cycle repair decision -- see [cycle.automaticHostRepairStallThreshold](test-config.md) |
| `Test.OuterLog`        | Timestamped `outer.log` writer shared by the outer runner and the host-repair worker; never throws when the runtime directory is unset |

**Configuration**:

| Module | Purpose |
|--------|---------|
| `Test.Config`          | Cached YAML reader (`Read-TestConfig`, `Get-TestConfigValue`) used by every runner / entry point |
| `Test.ConfigValidator` | `Test-AgainstSchema`, `Test-NonBlankValue`, `Test-RepoFreshness` -- the rules layer, reusable by any check script |
| `Test.ConfigPreflight` | `Invoke-PreCycleConfigCheck` -- pre-cycle `Test-RunnerConfig.ps1` gate shared by every entry point |
| `Test.TemplateReconciliation`      | Live `test.config.yml` <-> shipped-template reconciliation at cycle start |
| `Test.ConfigNaming`    | The retired-key table: old dotted path -> new path + unit factor, shared by the validator and the rewriter |
| `Test.HostConfigSync` | Copies a reference pool host's configuration onto this host, converting the platform-specific values |
| `Test.ConfigurationServiceCA` | Per-host configuration service CA (mTLS) backing the configuration service: one server leaf, one client leaf per VM |
| `Test.LogLevel`        | Canonical log-level cascade (`Resolve-LogLevel`, `Use-LogLevelFromEnv`) -- see [Log-level cascade](loglevels.md) |

**Logging, status and telemetry**:

| Module | Purpose |
|--------|---------|
| `Test.Log`             | Cycle-filesystem owner: cycle folder, per-guest subfolders, `cycle.events.ndjson`, `manifest.json` |
| `Test.Output`          | Per-script PASS/FAIL/WARN tally + `Write-Summary` banner, reused across `Test-RunnerConfig` and the check scripts |
| `Test.LogRotation`     | Byte-bounded N-file rotation for the cycle-independent append-only files |
| `Test.YurunaDirectory`       | Resolves and creates `$env:YURUNA_LOG_DIR` / `$env:YURUNA_RUNTIME_DIR` |
| `Test.Status`          | `status.json` lifecycle, including the nested-cycle lock |
| `Test.EventSchema`     | Validates every NDJSON record at the emit site, so a field typo is caught before it lands on disk |
| `Test.Message`         | The versioned message envelope that crosses a process, persistence or network boundary: one namespaced code, typed JSON-safe arguments and a bounded, redacted detail (`New-MessageEnvelope`, `Test-MessageEnvelope`), plus the one converter for legacy fields |
| `Test.Locale`          | Locale decisions: the supported-locale manifest, canonical tags, `Accept-Language` selection and the immutable context for one cycle, command or request (`New-LocaleContext`) |
| `Test.Catalog`         | Renders a message key from the compiled catalogs in a resolved locale, with plural categories and locale number formatting (`Format-CatalogMessage`) |
| `Test.Performance`            | One JSONL perf row per step execution, one file per cycle; phase rows (preamble phases, teardown, delays, failure pause, whole cycles) per UTC day, and the learned cycle-time budget |
| `Test.PerformanceAggregate`   | Groups perf rows by sequence invocation, counting enclosing work once, and matches a checkpoint to its execution (`ConvertTo-PerfSequenceAggregate`, `Find-PerfCheckpoint`) |
| `Test.Provenance`      | Reads the image metadata file `Initialize-GuestImage.ps1` writes |
| `Test.FrameworkSource` | Which framework snapshot a service VM was built from, and whether the guest fell back to the public mirror |
| `Test.PortOwner`       | `Get-PortListenerPid` (Windows HTTP.sys + Unix lsof) + `Resolve-PortOrphan` for the host service port |
| `Test.Notify`          | Thin dispatcher to the active notification extension(s) (`Send-Notification -EventCode -EventMessage -EventNote`); the default extension delivers email via Resend |
| `Test.HostControlRoute` | Driver-free helpers behind the host service's host-repair, start-cycle and host-diagnostic routes: the bounded request-body reader, request validation, the admission replies and the `repair` summary in `/control/control-status` |
| `Invoke-CycleRequestWorker.ps1` / `Invoke-HostDiagnosticWorker.ps1` | Detached workers the host service launches for *Save and start cycle* and for the host diagnostic, so a slow cleanup or a hung probe never blocks the listener |

**Failure classification and recovery**:

| Module | Purpose |
|--------|---------|
| `Test.FailureTaxonomy` | Canonical `FailureClass` / `Severity` arrays; a leaf module every other consumer reads from |
| `Test.Remediation`     | Failure-class -> recovery dispatcher (`Register-RecoveryHandler`) -- see [Failure schema](failure-schema.md) |
| `Test.GuestQuarantine` | Guest quarantine after N failures of the same class, excluding host failures |
| `Test.Diagnostic`      | Post-failure guest capture and its strategy chain -- see [Per-cycle diagnostic capture](#per-cycle-diagnostic-capture) |
| `Test.DiagnosticPreservation` | The durable failed-VM hold (`diagnostic-preserve.json`): recorded before capture can throw or hang, it parks the runner before recovery or VM cleanup until the operator releases the evidence |
| `Test.GuestNetworkCrossCheck` | Host-side probe of the caching proxy and the guest after a failure, which tells a guest that lost its address from a proxy that stopped answering (`network-cross-check.json`); never throws |
| `Test.SnapshotManifest`| Snapshot sidecars, so a restore can refuse a snapshot it does not recognize |
| `Test.RecoveryContract` | The one result shape every entry point returns -- outcomes, runner fault classes, recovery states, failure fingerprint, redaction, evidence and step results -- and its best-effort persistence |
| `Test.RecoveryLedger`  | The append-only `recovery.ledger.ndjson` that bounds what the runner repairs on its own, the registry of repairs and the protocol that runs one: write before act, and an unreadable ledger counts as an exhausted budget |
| `Test.RecoveryProbe`   | The probes the failure pause runs, in a short-lived process (`Invoke-RecoveryProbe.ps1`), to learn that a host condition (`hypervisor_unresponsive`, `host_network_degraded`, `pool_storage_full`) has cleared |
| `Test.RecoveryActions` | The four repairs registered on the ledger (`Register-BuiltinRecoveryAction`): move a stale git lock aside, retry the project clone, end the failure pause early, and end it when a recovery probe says the condition cleared |
| `Test.CredentialProvider` | Test-only inspection / repair helpers over the [component-login registry](authentication.md#component-registry-login) |

**Pool and lab** -- everything that is only meaningful with more than one machine:

| Module | Purpose |
|--------|---------|
| `Test.PoolSync`        | Pulls the pool configuration (membership + configuredState) and reconciles it into the outer runner |
| `Test.PoolPlanner`     | Reads the pool manifest -- the pool's framework and project repositories -- for the runner |
| `Test.PoolAdmin`       | Helpers behind the pool-admin CLI; every change is schema-validated before it is committed |
| `Test.PoolStorage`     | Optional SMB3 share as the durable tier for cycle output, with pool storage replication to commit cycles and reclaim space |
| `Test.PoolPush`        | Pushes a cycle's NDJSON to the aggregator over CA-pinned HTTPS, closing the between-poll gap |
| `Test.PoolNotifier`    | Delivers the aggregator's pool-degraded alerts through the notification extension, spooled on the share |
| `Test.PoolWorker`      | Converting a standalone host into a pool worker, and retiring the local services that would otherwise win the lookup |
| `Test.Lab`             | Lab-vault format and the machine-credential lookup; read-only, and never mints a credential |
| `Test.LocalLabStorage` | Turns one machine into its own SMB pool/stash server so a single-host lab exercises the network path |

**Extensions and service VMs**:

| Module | Purpose |
|--------|---------|
| `Test.Extension`       | Loader for the pluggable extension areas under `framework/runner/extension/<area>/`, plus `Get-ExtensionHostAddress` -- where a service area is reachable for this host -- see [Extensions API](extensions-api.md) |
| `Test.ExtensionService`| The `service:` manifest an area declares about itself, and the service marker saying this host runs it |
| `Test.DownloadAgent` | Host-side download agent lifecycle: the marker, the readiness probe, the published address |
| `Test.CachingProxy` | Cross-cycle state for the cache VM (admin password + IP) -- see [Caching](caching.md) |
| `Test.CachingProxyLock` | The serialization lock around cache VM rebuild / port-map writes, and the adopt-if-healthy decision |

**Shared primitives** -- leaf modules with no harness dependencies:

| Module | Purpose |
|--------|---------|
| `Test.Registry`        | `New-YurunaRegistry` -- the closure-bundle + global-anchor primitive every registry above is built on |
| `Test.StateFile`       | Atomic sidecar writer -- see [State sidecars](#state-sidecars) |
| `Test.CriticalRecord`  | Checksummed, generation-numbered private records with a retained previous generation and bounded, flushed writes (process-crash durability), for state that authorizes a mutation |
| `Test.Hash`            | Byte array -> lowercase hex, so every hashing caller shares one encoding |
| `Test.CanonicalJson`   | `ConvertTo-CanonicalApprovalJson` -- one deterministic JSON text (ordinal key order, invariant-culture numbers, no insignificant whitespace) for digests compared byte for byte |
| `Test.LocalizationExchange` | The localization exchange's row model -- terms, messages, documents and project scalars as rows with one identity and one source digest -- and the request digest that binds an answer to its request |
| `Test.Assert`          | The suite assertion vocabulary and test scaffolds -- see [One assertion vocabulary](#one-assertion-vocabulary). Imported by suites only, never by harness code |
| `Test.MacUtmFakeHost`  | Test support: a stand-in macOS/UTM host (fake `utmctl`, `osascript`, `pgrep` and friends) for the macOS driver suites `Test.MacVirtualizationResponsive`, `Test.MacUtmLifecycle` and `Test.MacUtmBoundedNative`. Imported by suites only |
| `Test.CatalogSource`   | Test support: `Get-CatalogSourceMessage` resolves the literal catalog keys in an inspected source body to their compiled English text. Imported by suites only |
| `Test.ProductGlobalization` | Test support: `Invoke-ProductGlobalizationCheck` runs a product's own Node, Go or Pester checks and fails when a test process or a required row fails. Imported by suites only |

<a id="42d38664-0006"></a>

### Test.Config* role pyramid

Three of the `Test.Config*` modules in the table split by role:
`Test.Config` is the mtime-cached YAML reader (the data layer);
`Test.ConfigValidator` holds the schema + freshness primitives (the
rules layer), reusable across callers; `Test.ConfigPreflight` is the
pre-cycle configuration check that spawns `Test-RunnerConfig.ps1` and refuses the cycle on
FAIL items (the policy layer).

<a id="42d38664-0007"></a>

### Yuruna.Host contract

`Initialize-YurunaHost` (in `Test.HostContract`) imports the matching driver
based on host platform:

| Host platform | Driver |
|-----------|--------|
| `host.windows.hyper-v` | [`framework/host/windows.hyper-v/modules/Yuruna.Host.psm1`](../framework/host/windows.hyper-v/modules/Yuruna.Host.psm1) (real) |
| `host.macos.utm`       | [`framework/host/macos.utm/modules/Yuruna.Host.psm1`](../framework/host/macos.utm/modules/Yuruna.Host.psm1) (real) |
| `host.ubuntu.kvm`      | [`framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1`](../framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1) (real) |

The driver exports a fixed set of contract functions covering VM
lifecycle (`New-YurunaVM`, `Start-YurunaVM`, `Stop-YurunaVM`, `Stop-YurunaVMForce`, `Remove-YurunaVM`,
`Rename-YurunaVM`, `Get-VMState`), VM inventory (`Get-VMName`), snapshot
management (`Save-VMDiskSnapshot`, `Restore-VMDiskSnapshot`,
`Test-VMDiskSnapshot`, `Get-VMDiskSnapshotState`), VM console (`Test-VMConsoleOpen`,
`Restart-VMConsole`), image fetch (`Save-YurunaVMImage`, `Get-YurunaVMImagePath`),
VM I/O (`Send-VMText`, `Send-VMKey`, `Send-VMClick`, `Get-VMScreenshot`,
`Get-VMConsoleHandle`), discovery (`Wait-VMIP`, `Get-VMIP`, `Get-VMMacAddress`,
`Update-GuestNeighborCache`), networking (`Get-ExternalNetwork`,
`New-ExternalNetwork`, `Test-CacheVMOnExternalNetwork`), port maps and
host addresses (`Add-PortForwarding`, `Remove-PortForwarding`, `Get-BestHostIP`,
`Get-GuestReachableHostIP`), caching proxy
(`Resolve-CachingProxyUrl`, `Get-CacheVMIP`),
host-side proxy (`Set-HostProxy`, `Clear-HostProxy`, `Remove-HostProxy`,
`Get-HostProxyBackupPath`), virtualization checks
(`Assert-Virtualization`), and virtualization repair
(`Invoke-VirtualizationProbe`, a bounded read-only probe of the
hypervisor's control channel, and `Start-VirtualizationServiceIfStopped`, which
starts a hypervisor service only on positive evidence that it is stopped).
`Test.HostDriverContractParity` checks that all three drivers define, export and
declare every contract verb, and `Test.KvmStartIfStopped` and
`Test.HyperVVirtualizationResponsive` cover the two verbs on KVM and Hyper-V.
At load, each driver hands its exports to `Assert-YurunaHostContractCoverage`,
which refuses the import with one message naming every missing verb, so a
driver never loads with part of the contract.
Per-host notes for the contracts that
diverge in operationally significant ways (snapshot + rename, screen
I/O):
[Actions and host contracts](test-sequences.md#yurunahost-contract).

For each cycle, the planner reads the names of the workload sequences
from `data/work/project/test/test.runner.yml` to make the cycle plan.
For each guest OS, the planner gets the dependency chain from
`guestPrerequisites` in the sequence. The runner rejects the previous
token `resource` for this chain.
[`Test.SequenceEngine.psm1`](../framework/runner/modules/Test.SequenceEngine.psm1)
runs each entry in the chain.

`Invoke-GuestOSSequence` runs sequences with names that start with `start.`.
`Invoke-GuestWorkloadSequence` runs the other sequences.
The planner reads each chain. All operating systems can use the same PowerShell code.
See [Test Modules](../framework/runner/modules/README.md) for the architecture.

<a id="42d38664-0008"></a>

## Runtime directories

The runner reads the files in `framework/runner/` and writes runtime data under `data/`.
The following example shows two of the nine [extension areas](extensions-api.md).

```
framework/runner/
+-- sequences/
|   +-- actions.yml
|   +-- _snippets.yml
|   +-- _phrases.yml
|   +-- <name>[.ssh].yml
+-- schemas/
+-- extension/
|   +-- authentication/
|   |   +-- default.psm1
|   |   +-- authentication.contract.yml
|   +-- notification/
|       +-- default.psm1
|       +-- notification.contract.yml
+-- screenshots/<guestKey>/
|   +-- schedule.json
|   +-- reference/<checkpoint>.png
+-- status/
    +-- index.html
    +-- diagnostics.html
    +-- config.html
    +-- yuruna.common.css
    +-- yuruna.common.js
    +-- status.json.template

data/
+-- runtime/
+-- log/
+-- perf/
+-- extension/authentication/events.log
+-- captures/
|   +-- sequences/
|   +-- training/<guestKey>__<checkpoint>.png
+-- ssh/
    +-- yuruna_ed25519
    +-- yuruna_ed25519.pub
```

The `sequences/` directory contains the action catalog, shared snippets, step phrases and
sequence files. The `.ssh.yml` suffix identifies the SSH variant.
The `schemas/` directory contains JSON schemas in YAML for the extensions and vault.
The `status/` directory contains the pages and template for the status service.

The `screenshots/` directory is optional. For screenshot validation, add a schedule with
checkpoints and thresholds for each guest. Commit a reference image for each checkpoint.
The runner saves the images for comparison in `data/captures/training/`.
The `takeScreenshot` action saves diagnostic images in `data/captures/sequences/`.

The default for `$env:YURUNA_RUNTIME_DIR` is `data/runtime/`. This directory contains process
IDs, control flags, `status.json`, `ipaddresses.txt`, `host.uuid`, `server.err` and `.host-service.ps1`.
It also contains `caching-proxy-service.txt` and `yuruna-caching-proxy-service.yml`.

The default for `$env:YURUNA_LOG_DIR` is `data/log/`. It contains HTML transcripts, OCR
diagnostics and failure screenshots. The runner writes JSONL performance records and
host and guest dumps to `data/perf/`. The authentication extension records credential
events in `events.log`. Each host has its own key pair in `data/ssh/`.

Per-action reference (verb-by-verb behavior and per-host contract
notes) lives in [Test Sequences](test-sequences.md).

<a id="42d38664-0009"></a>

### Extension areas

Each area ships code and a contract under `framework/runner/extension/<area>/`.
`config/template/<area>.config.yml.template` supplies framework fields and
the default `active:` list. To select a different provider on this host,
put its `<name>.psm1` beside `default.psm1` and specify only `active:`
in `config/current/<area>.config.yml`. Authentication loads exactly one
provider, and notification iterates the list.

- **authentication** -- host vault simulating an external auth
  provider. The default extension's `vault/current/vault.yml` persists across cycles
  (Initialize-VaultConnection is a no-op when the file already
  exists); the "fake" behavior is the lazy-create branch in
  Get-Password (first reference for a username generates+stores a
  password, every later call returns the same stored value). Sequence
  steps fetch live values via
  `${ext:authentication.GetPassword(${username})}` /
  `${ext:authentication.NewRandomPassword()}` substitutions; commits go
  through the `callExtension` action (`authentication.SetPassword`). A
  named system mutex serializes read-modify-write across parallel guests.
- **notification** -- per-event-code dispatch (`cycle.failure`,
  `config.smoke`). Subscribers and transport credentials live in
  the gitignored `config/current/transports.yml`. The tracked template
  is `config/template/transports.yml.template`.

Override runtime and log directories via `$env:YURUNA_RUNTIME_DIR` and
`$env:YURUNA_LOG_DIR` before launch; the host service remaps the URL
prefixes.

<a id="42d38664-000a"></a>

## Pester discovery and file-scope variables

A suite that stands up a throwaway `$env:YURUNA_RUNTIME_DIR` names it from
`$PID` and holds that name in an UNQUALIFIED (not `$script:`-qualified)
file-scope variable. Both details are load-bearing, and both failures are
silent:

- The file's body is executed during Pester's DISCOVERY pass -- and, when the
  file is run as the entry script, once more before that.
  `$env:YURUNA_RUNTIME_DIR` is process-global, so the last body execution wins,
  while the `It` blocks read the name captured by the first. A per-execution
  GUID would therefore point the module under test at one directory and the
  assertions at another; a `$PID`-derived name is identical in every pass, so
  the two cannot diverge.
- An `It` block runs in a fresh script scope. A `$script:`-qualified read from a
  test resolves to THAT scope and comes back `$null` even though the file
  assigned the name. Only an unqualified name walks the scope chain out to the
  file's own variables.

Cleanup belongs in `AfterAll` for the same reason, never at the end of the file:
file-level code runs during discovery, BEFORE any `It`, so a trailing
`Remove-Item` deletes the directory the tests are about to mint into rather than
cleaning up after them.

Fixtures and helper functions belong in a `BeforeAll` -- the scope Pester shares
with every `It`. A file-scope assignment resolves under `pwsh -File <suite>` and
binds as EMPTY under `Invoke-Pester -Path <suite>`, so a suite written that way
reports green one way and red the other. See
[Pester file-scope fixtures](memory.md#pester-file-scope-fixtures) for the full
rule, including the three placements that look like the trap and are correct.
`Test.SuiteHelperAdoption.Tests.ps1` fails any suite that declares no
`BeforeAll`.

<a id="42d38664-000b"></a>

## Running the suites

The suite runner and pre-commit test pass require Pester 6.x. The host installers
install the newest release on that line. See [Pester install](install.md#pester-install).
Suites use `BeforeAll`/`AfterAll` for execution setup and cleanup across the
discovery/run boundary. Pester 5 and 4 are not supported runners.

The suites are **not** part of a cycle. They run beside the harness:

```
pwsh -NoProfile -File framework/tools/Invoke-TestSuite.ps1            # everything
pwsh -NoProfile -File framework/tools/Invoke-TestSuite.ps1 -Filter 'Test.Pool*'
pwsh -NoProfile -File framework/tools/Invoke-TestSuite.ps1 -ListOnly  # discovery only
```

One process per suite, so one suite's imports, global state or crash cannot
color another's result. Each child sets a `PesterConfiguration` and then invokes
the suite with the call operator rather than `Invoke-Pester -Path`, which is
what keeps the file-scope-fixture suites working while still emitting NUnit XML.

**Each suite runs in a temp folder of its own.** The runner creates a
`yrn-suite-<id>` folder under the run's `yrn-run-<id>` master (which sits under
`/tmp` on Linux, `/private/tmp` on macOS, or the user temp folder on Windows)
and points `TMPDIR`, `TMP` and `TEMP` at it, so the suite, Pester's `TestDrive`
and every process the suite starts write there. The folder is kept until the run ends,
including after a timeout or a cancellation kill, and the run's master folder
is removed then; a folder that resists removal is named in a warning. The runner
also sets `DOTNET_EnableDiagnostics=0`, so a killed suite process leaves no .NET
debugger pipes or diagnostic socket behind. `framework/tools/Invoke-SingleTestSuite.ps1` does the
same for itself when it runs directly. After the last suite, the runner applies
the same temp housekeeping a cycle does.

On macOS, the Linux guest and installer fixtures use GNU Bash, coreutils, and
sed. The Python test programs in `framework/tools/tests/` and `framework/host/vmconfig/tests/`
also use Python 3.11 or newer. Install Homebrew's `bash`, `coreutils`,
`gnu-sed`, and `python`. The runner then puts `<prefix>/opt/bash/bin`,
`<prefix>/opt/coreutils/libexec/gnubin`, `<prefix>/opt/gnu-sed/libexec/gnubin`
and `<prefix>/bin` ahead of the operator's `PATH` for the suite processes only,
so the shell's startup files and its own `PATH` stay unchanged. It finds the
prefix through `HOMEBREW_PREFIX`, the `brew` command, or `/opt/homebrew` and
`/usr/local`, and warns with the `brew install` command when `bash`,
`coreutils` or `gnu-sed` is missing.

```sh
brew install bash coreutils gnu-sed python
pwsh -NoProfile -File framework/tools/Invoke-TestSuite.ps1
```

**Parallel PowerShell startup profiles are disabled in suite workers.** Before
launching a worker, the runner sets `DOTNET_MultiCoreJitProfile=(D)` for that
process and its descendants. This .NET switch disables startup JIT profile
playback and recording; it prevents concurrent shells from corrupting the shared
`StartupProfileData-*` cache and subsequently crashing with exit 134 or 139
([upstream runtime issue](https://github.com/dotnet/runtime/issues/121977)).
The direct single-suite shim sets the same switch for its descendants. The
operator's cache files and calling shell environment remain unchanged.

**On Windows, run the suites from an elevated PowerShell that has Git for Windows'
`usr\bin` on `PATH`.** Elevation: some suites create symbolic links or rewrite the
owner of a file, and a non-elevated token lacks the privileges for both (the
symbolic-link privilege and `SeSecurityPrivilege`), so those cases fail there; a
Windows cycle host runs elevated as well. Git tools: several suites run
`bash`, `chmod` and `openssl`. In a plain PowerShell `bash` is the WSL launcher in
`System32`, which does not read a Windows path such as `C:\x` as a file, and
`chmod` and `openssl` are not found at all; Git for Windows ships all three under
`usr\bin`. The private suites under `dev-only/test` follow the same rule.

**Plan for the time.** Three quarters of the logical processors, at least 8 and
at most 24, run suite processes at once by default (`-ThrottleLimit`). Past three
quarters the suites, which start child processes of their own, only stretch one
another: on the 32-thread Ubuntu KVM reference host a complete run takes as long
at 28 as at 24, and at 32 timing bounds inside suites begin to fail. An explicit
`-ThrottleLimit` may exceed 24, and the private suite wrapper inherits the same
default. Recorded complete runs of the tracked suites have taken about 5 minutes
on that reference host, about 7 minutes on macOS and 17 to 20 minutes on Windows.
A suite runs beside up to twenty-three others by default, so a timing bound inside
a suite has to hold on a busy machine, and a test that needs a free port must not
assume that a port it just released stays free.

**Recorded passes.** On Linux with `strace` and `python3`, `-Record` uses
`framework/tools/suite_impact.py` to trace each suite that runs. For each successful
suite, it saves the NUnit result. It also saves a fingerprint for each path that the
process tree read, probed, listed or changed. A subsequent run without `-All` can use this
result while the record stays valid.

- Every recorded input is unchanged. Inside the workspace (this checkout and
  each Git checkout beside it), a file is compared by content and mode, a
  listed directory by its entry names, a probed path by what is there now,
  absence included, and a Git index by what it stages. Outside the workspace, a
  file the suite read is compared by size, modification time and mode, a listed
  directory by its entry names, and a probed path by what is there, unless its
  directory was listed.
- The context is unchanged: the calendar day (UTC and local), the root, the
  platform, the account, the PowerShell and Pester versions, the runner's own
  files, and the environment. Variables that only name a process, session,
  socket or token are left out of the environment.

A suite is not recorded when an input changed while it ran, when it changed a
path it had read, or when strace showed a relative path whose directory was not
known. A traced suite that does not pass runs again untraced, and that run
decides: ptrace changes how a traced process ends, so a test that bounds how
long a process takes to die can fail only because it was traced. A suite that
fails that way twice in a day runs untraced for the rest of it. A reused suite
still meets all six conditions below, from its recorded NUnit file; the report
marks it `reused`, and `suite-results.json` gives each suite's `impact`: why it
ran, and whether it was recorded. Such a run is complete for a commit. A release
runs every suite with `-All`, as `-UpdateBaseline` and `-RegisterNewSuites`
always do. A traced suite runs up to three times slower when it probes many
paths, so its cap is four times the untraced one. Records live under the clone's
Git directory (`.git/yuruna/test-impact`); removing that folder only means the
next run reuses nothing.

`framework/tools/Start-TestWatcher.ps1` keeps the records current. It calculates a
workspace fingerprint each second and starts after two seconds without changes. Public and
private suites run together with `-Background` at idle priority and share one concurrency
limit. While a foreground run is active on the clone, the watcher starts no other suite.
It reports failed or interrupted runs. If no file changes, it still tries again.

An old report cannot replace a missing report from a child process.

The environment is part of each record. Start the watcher from the same type of shell that
runs the checks. With `-Once`, it records each suite without a valid pass and exits with
the result of that run. Start the watcher when you edit files. An immediate foreground run
uses only records with matching inputs. It runs changed suites and suites that cannot
supply a record.

**The exit code of a single suite is not a pass/fail signal.** Pester's
standalone path does not propagate a failing run through the call operator: a
suite whose tests fail still returns 0, and one that discovers nothing returns 0
with zero tests. The runner therefore reads the result file and fails on six
conditions -- no result file (crash, parse error, timeout), failures or errors,
zero tests, a suite in the baseline missing from the run, a suite's test count
below its baseline, or a suite that skipped more tests than its baseline
budget. The last three are what catch SILENT test loss: a deleted suite, a
`Describe` that quietly stopped discovering half its cases, and a host that
lacks a tool a suite needs, whose skipped tests still count toward the total.

The runner reports every skip in `skipped`. Only skips on a supported host
consume the suite's budget. The report gives the excluded subset in
`otherHostSkipped`. A baseline refresh records the applicable count. Missing
tools, insufficient privileges and unavailable services on a supported host
still count, as does a skip with no evidence of a platform restriction.

A direct platform guard such as `-Skip:$IsWindows` or `-Skip:(-not $IsLinux)`
on an `It`, `Context` or `Describe` identifies an exclusion for that host.
For a conditional fixture, put the supported hosts on the narrowest matching
block, for example `-Tag 'Host:linux,macos'`. The tag describes applicability
and does not skip the test. Use a comma-separated list of `windows`, `linux`
and `macos`. The NUnit skip reason preserves the exclusion for later checks.

An overrun names the first applicable cases. `-AllowSkipGrowth` reports it
as a warning on a developer host that knowingly lacks a tool. The run records
`skipGrowthAllowed`, and release evidence refuses such a run.

The runner finds only `*.Tests.ps1` files. A suite must name each test program in a
different language. The suite `Test.ToolPrograms` runs the Python, PowerShell contract and
Node programs beside the tools. It makes sure that each program has the minimum number of
tests. The suite fails for each tracked or untracked test program that no suite names. The
patterns are `test_*.py`, `*.test.js`, `*.test.cjs`, `*.test.mjs`, `*_contracts.*` and
`framework/runner/shell/test-*.sh`.

The private suite `Test-Ontology` uses `YURUNA_ONTOLOGY_PYTHON`, then
`dev-only/ontology/.venv`, then a `python3` that can import the necessary packages. See
`dev-only/ontology/README.md`. The workspace check runs the test programs from
yuruna-project (`project-tests`). If the workspace contains an adjacent amisad.dev
checkout, the check also runs its regression suite (`amisad-tests`).

Time is reported, never adjudicated. A suite that ran longer than twice its
recorded `seconds` and more than `-SlowdownAllowanceSeconds` (default 60) over
them is printed as a warning, the five largest first, and listed under
`slowdowns` in `suite-results.json`. A run never fails for it: the warning is
there so a feedback loop that grows slower is noticed before a suite reaches its
kill cap.

A suite that fails in the parallel run runs once more, alone, after it (up to
ten suites; not under `-FailFast` or a throttle of 1). Its row records `alone`
as `passed` or `failed`, its problem line says which, and a suite that passed
alone is listed under `loadSensitive`: its timing margins do not hold under the
load of a parallel run. A suite whose process the host ended before it wrote a
result file runs alone the same way: a signal death on Linux and macOS (exit
129 to 159, such as 134 for SIGABRT and 139 for SIGSEGV) or an exception
status on Windows (`0xC0000005`, `0xC00000FD`), never a code the shim, pwsh or
the runner assigns (0 to 2, 124 to 126). Its row records `alone` as
`load-crash` when it then passes and it is listed under `loadSensitive` with
the others; a crash that repeats is `failed`, and a process that ended on its
own account with no result file (a script error) is not re-run. The verdict is
the first run's either way, and the alone run's result is kept beside it as
`nunit-<suite>.alone.xml`.

If a process continues after its suite ends, the runner stops the process and shows a
warning. It lists the process under `leftovers` in `suite-results.json` and on the row for
the suite. The suite result does not change. On Linux and macOS, the runner identifies
these processes by the temporary folder for the suite in their environment. If a worker
fails, it reports an incomplete suite (rc 126). The runner completes the other suites.

The script `framework/tools/Invoke-SingleTestSuite.ps1` exposes only `$PesterPreference`
to the suite. All other script variables are private. Thus, a mock that reads an undefined
name gets no value in a separate run or under the runner.

The pre-commit hook runs the baseline gate with `-Staged`: it compares the
suites and the baseline in the commit's index, so a suite or a baseline edit left
unstaged neither fails nor passes the commit.

`framework/runner/modules/suite-baseline.json` is that reference and is tracked. Re-record
all rows with `-UpdateBaseline` only from a passing full run, as a deliberate,
reviewed change. The refresh rejects lost suites, lower test counts, and new
skips; deliberate removals or skip allowances require a separate reviewed edit.

A baseline row is `total`, `skipped` and `seconds` from the host that recorded it,
plus two optional fields that are edited by hand in a reviewed change and that a
refresh carries over. `platformTotal` (for example `{ "macos": 6 }`) is the test
count a platform must reach when it differs from `total`: a suite that defines
some of its `Describe` blocks only on Windows or only on Linux has fewer tests
elsewhere, and one flat count would fail every full run on the platform with
fewer. A platform with no entry is held to `total`, and a refresh on another
platform never lowers such a row's `total`. `timeoutSeconds` gives one suite a
cap of its own, for a suite that takes several times longer on a slow host than
its recorded cost plus the 300 s allowance covers; it can only raise the cap.
`framework/tools/Test-SuiteBaseline.ps1` rejects a malformed value in either field.

To register newly added suites without refreshing historical rows, run:

```powershell
pwsh -NoProfile -File framework/tools/Invoke-TestSuite.ps1 -RegisterNewSuites
```

Registration runs **every** discovered suite absent from the baseline and
requires passing NUnit evidence with no skipped tests. It preserves all existing
rows, skip allowances, and the historical full-run timestamp, and records the
registration timestamp and new suite source hashes separately. It rejects
removed suites and changes to discovery, new suite sources, or the baseline
during execution. Filters and `-UpdateBaseline` cannot be combined with this
mode. Review and stage the resulting baseline with the new suites.

Registration is not a full-run success claim: existing suites are not re-run,
and their failures or lost tests still fail an ordinary full run.

`framework/tools/Invoke-GoTest.ps1` is the same idea for the extension services: `go
build`, `go vet` and `go test` per module, discovered by walking for `go.mod`.

<a id="42d38664-0026"></a>

### Why suite temp folders have this shape

The per-suite temp folders described above follow from these constraints:

- **Isolation.** Every process a suite starts inherits its folder through
  `TMPDIR` (Unix), `TMP` and `TEMP` (Windows) and `YURUNA_TEST_TEMP_ROOT`, so a
  test that leaks a file, a child killed mid-write and Pester's own `TestDrive`
  all land in a folder the run removes.
- **Kept until the run ends.** A cygwin mount keeps the `TMP` of the first
  cygwin process that starts. Removing a suite folder when its worker exits,
  even after a timeout or cancellation kill, would leave `/tmp` dangling for
  every bash process started later in the run, so only the master folder is
  removed, when the run ends.
- **A short path.** The .NET runtime puts its sockets in the temp folder, and
  a Unix socket path is capped near 104 bytes on macOS, so the master sits
  directly under the system temp folder (`/tmp` or `/private/tmp`) rather than
  under the longer per-user temp folder.
- **No diagnostics endpoints.** `DOTNET_EnableDiagnostics=0` stops every .NET
  child from creating the debugger FIFOs and the diagnostic socket at all.
  Nobody attaches a debugger to a suite worker, and a killed process would
  otherwise leave them behind.

<a id="42d38664-000c"></a>

## One assertion vocabulary

Suites import [`Test.Assert.psm1`](../framework/runner/modules/Test.Assert.psm1) rather than
declaring their own helpers -- `Assert-True/False/Equal/StringEqual/NotEqual/
Null/NotNull/Match/Throw/NoFinding`, plus `Get-YurunaTestRepoRoot`,
`New-YurunaTestTempDir` and the AST loaders. `Test.SuiteHelperAdoption.Tests.ps1`
fails a suite that redeclares any of them; without that guard the count grew from
234 to 296 hand-rolled definitions, in three mutually incompatible meanings for
`Assert-Equal`.

A fixture git repository comes from `New-YurunaTestGitRepository` (and a clone
gets `Set-YurunaTestGitIdentity`): a fixed identity, commit and tag signing off,
no line-ending conversion and hooks pointed at an empty directory, all in the
repository's own config, with an optional seeded first commit (`-File`, or
`-AddExisting` for what the directory already holds), an optional `origin`
(`-Remote`) and git's failures thrown instead of discarded. Fixture git calls go
through `Invoke-YurunaTestGit`, which throws with git's output on a failure and
returns its lines; a suite may keep its own `Invoke-*Git` name as a wrapper. The
`$global:__Yuruna*` channels the entry points publish (host ID, run id, cycle
folder, log file, cycle start) change only through `Save-YurunaTestGlobal`,
`Set-YurunaTestGlobal` and `Restore-YurunaTestGlobal`, which tell an absent
channel from one holding `$null`. A process environment entry a test changes is
saved with `Save-YurunaTestEnvironment` and put back with
`Restore-YurunaTestEnvironment`, which removes an entry that was absent and keeps
an empty one empty; the hand copies cleared the entry or dropped the outer value,
so seven suites left `YURUNA_RUNTIME_DIR`, and one `YURUNA_LOG_DIR`, pointing at a
fixture folder or unset for whatever ran next in the process. A test whose
subject sets entries it cannot name in advance saves them all with `-All` and
restores with `-RemoveOthers`, which also removes what was added. The guard
reads a hand restore wherever a teardown reaches it: in the `finally`,
`AfterEach` or `AfterAll` block itself and in any suite-local function such a
block calls, in the list form `Remove-Item Env:A, Env:B` as much as in the
single one; and it holds every entry a suite sets by a literal name to a
`Save-YurunaTestEnvironment` that names it (or saves `-All`), because an entry
set and never put back leaks to whatever runs next in the process. A uniquely
named fixture folder comes from `New-YurunaTestTempDir` and goes with
`Remove-YurunaTestTempDir`; a file or a path that must not exist yet goes under
such a folder. A loopback listener comes from `New-YurunaTestTcpListener` (on
every address with `-AnyAddress`, unstarted with `-NoStart`), a port nothing
listens on from `Get-YurunaTestFreePort`, two connected ends from
`New-YurunaTestSocketPair`, and an HTTP stand-in from
`Start-YurunaTestHttpResponder`: scripted replies (`New-YurunaTestHttpReply`) in
order or by request pattern, each request read whole, optionally held open for a
client deadline, and handed back by `Stop-YurunaTestHttpResponder`. The same
guard fails a suite that sets a `user.email` by hand, keeps a git runner that
runs git itself, writes one of those globals by hand outside a runspace of its
own, puts a process environment entry back by hand in a teardown, joins the temp
folder with a GUID or random name, or opens a listener or accepts a connection
itself; a suite whose listener is the subject of its tests is listed with the
reason.

The functions `Get-YurunaTestFileAst` and `Get-YurunaTestSourceText` read
`framework/host/<driver>/modules/Yuruna.Host.psm1` as a full driver. Each part replaces
the statement that loads it. The module
[`Test.DriverSource.psm1`](../framework/runner/modules/Test.DriverSource.psm1) lists the
files, extracts a function from its source file and reads each path the same way. Tests
read the full driver, so code can move between the root and its parts.

The scripts `Start-StashVM.ps1`, `Start-PoolControlVM.ps1` and `Start-DownloadAgentVM.ps1`
run `operate/service/Start-ExtensionService.ps1`. This shared script runs the applicable
readiness script, `Invoke-*Service.ps1`. The module
[`Test.ServiceStartSource.psm1`](../framework/runner/modules/Test.ServiceStartSource.psm1)
inserts the service code where the shared script loads it. Tests can then read one text or
syntax tree. If code moves between files, tests for call order and banners still work.

`Assert-Equal` compares **by value**; `Assert-StringEqual` compares string
renderings. They are separate exports because they genuinely differ -- on leading
zeros, whitespace, float rendering, `$null` against an empty string, and, most
sharply, on arrays, where `-ne` filters element-wise instead of comparing and so
REJECTS two identical arrays. They are NOT separated by type strictness:
`1 -ne '1'` is false in both.

<a id="42d38664-000d"></a>

## Self-healing extension points

The harness exposes five registries that the operator, a project,
or a future recovery loop can extend without forking the framework.
Each is enumerated at startup by the [capability matrix](#42d38664-000f);
four of the five share the
[`New-YurunaRegistry`](../framework/runner/modules/Test.Registry.psm1) primitive
and surface through `Get-YurunaRegistryDirectory`.
`New-YurunaRegistry -Name '<DomainName>'` returns a closure-bundle
hashtable (`Register` / `Get` / `Has` / `GetMatrix` / `Clear`
scriptblocks) closing over a shared backing store anchored under
`$global:__YurunaRegistry__<DomainName>`, so a `-Force` re-import of
the calling module does not evict already-registered entries. Domain
modules wrap the bundle with their own `Register-*`/`Get-*` names; the
primitive itself stays generic so future per-cycle registries can
reuse it.

The registry for component login keeps its own global table, `$global:YurunaCredentialProviders`.
The module [`framework/automation/Yuruna.CredentialProvider.psm1`](../framework/automation/Yuruna.CredentialProvider.psm1)
implements this registry outside `framework/runner/`.
Thus, `Get-YurunaRegistryDirectory` does not list it.

- [OCR providers](ocr.md) -- `Register-OcrProvider`
- [Host I/O registry](host-io.md) -- `Register-HostIOProvider`
- Actions -- `Register-SequenceAction` (see
  [`Test.Action.psm1`](../framework/runner/modules/Test.Action.psm1))
- [Component registry login](authentication.md#component-registry-login) -- `Register-CredentialProvider`
- [Host-condition registry](#host-condition-registry) -- `Register-HostConditionProvider`

Plus the [remediation dispatcher](failure-schema.md#remediation-dispatcher) (`Register-RecoveryHandler`,
failure-class to recommendation), and the file-based
[Extensions API](extensions-api.md) under
`framework/runner/extension/<area>/` for authentication, notification transports,
and caching proxy log parsing.

[`Test.LabHealth.psm1`](../framework/runner/modules/Test.LabHealth.psm1) uses the
`service:` manifests in `framework/runner/extension/<area>/` to select probes for lab
availability. Each area that specifies a `healthPort` gets an automatic check. No
registration or framework change is necessary.

The runner lifecycle is observable through the
[runner state machine](runner-outer-loop.md#runner-state-machine) (`Set-RunnerState` at every
cycle boundary; NDJSON `runner_state_transition` events). The
outer-runner loop and its heartbeat-watchdog are split
into [Test.OuterRunner](runner-outer-loop.md) and
[Test.RunnerWatchdog](runner-outer-loop.md#module-testrunnerwatchdog) so both can be unit-tested
independently of the entry-point script.

Cloud-init seed rendering goes through the
[cloud-init template pipeline](vmconfig.md#how-user-data-is-rendered) -- shared base
+ per-host overlay + placeholder safety net.

<a id="42d38664-000e"></a>

## Sequence engine layering

Three modules share the sequence-engine surface:

- `Test.Action.psm1` -- the registry primitive
  (`Register-SequenceAction`, per-verb FailureLabel + capability metadata).
- `Test.SequenceHandler.psm1` -- the catalog of built-in verb Handler
  scriptblocks. Adding a verb is a local edit here, not a merge-conflict
  magnet on the engine. Every handler in this module talks to the
  engine through the `$Context` hashtable, the shared
  `Test.SequenceFailureState` store, and the standard `Yuruna.Host` /
  `Test.Ssh` / `Test.Extension` / `Test.Log` exports. This catalog includes
  the stateful `retry` and `recoverFromSnapshot` handlers.
- `Test.SequenceEngine.psm1` -- the engine driver. It runs the step loop
  and supplies the recursive `InvokeStepBlock` callback through `$Context`.
  Both modules read and write one shared failure-slot store, so handlers
  can coordinate retry and recovery without engine-owned verb branches.
  `Invoke-Sequence` also runs an in-memory definition (`-Definition`)
  against a caller-owned variable table (`-VariableScope`), which is how a
  workload session runs one step at a time.

<a id="42d38664-000f"></a>

<a id="capability-matrix-and-cycle-plan-gate"></a>

## Capability matrix and cycle plan checks

At every cycle start the inner runner publishes a single banner naming
what the harness can do on the current host -- which OCR engines are
available, which host I/O actions are wired, which extensions are
active in each area. The same matrix is cross-referenced against the
per-cycle sequence plan: cycles that reference an unimplemented host
I/O action, or a step whose handler runs a host command this host does
not have, fail before any VM is touched, with a message naming the
missing backend or command instead of failing late inside a step with
"Unknown host: ..." or a command that cannot start.

Implementation:
[`framework/runner/modules/Test.Capability.psm1`](../framework/runner/modules/Test.Capability.psm1).
Surfaces three underlying registries:
[OCR providers](ocr.md),
[host I/O providers](host-io.md), and
[extension areas](extensions-api.md).

<a id="42d38664-0010"></a>

### The banner

```
---------------------------------------------------------
Yuruna capability matrix (host.windows.hyper-v)
---------------------------------------------------------
  Host I/O:   Send-VMClick, Send-VMKey, Send-VMText
  OCR:        winrt, tesseract
  Recovery:   VNC reconnect (built-in (clear cached handle)), screenshot (legacy capture)
  Extensions:
    authentication         default
    caching-proxy-parser-service   default
    notification           default
---------------------------------------------------------
```

Printed once per cycle, right after `Resolve-CyclePlan` succeeds. Lands
in the per-cycle HTML log via the Information stream, so postmortem
readers see what was wired at cycle start without re-running.

<a id="42d38664-0011"></a>

<a id="the-cycle-plan-gate"></a>

### Cycle plan checks

After printing the banner the inner calls
`Test-CyclePlanCapabilityFromPlan`, which:

1. Walks every sequence in the cycle plan (including nested `retry`
   blocks) and collects the actions used and the steps that use them.
2. For each verb, looks up its requirements via
   [`Test.Action\Get-SequenceActionRequirementMap`](../framework/runner/modules/Test.Action.psm1) --
   each verb declares which host I/O actions it needs, which host
   commands its handler runs, which OCR engines its handler calls by
   name, and whether OCR is required.
3. Cross-references the requirements against the live
   `Test.HostIO`/`Test.OcrEngine` matrices, and looks each host command
   up the way the handlers launch it (`Get-Command -CommandType Application`,
   so on Windows `ssh` is the OpenSSH client's `ssh.exe`). The command
   itself never runs. Each OCR engine a handler calls by name is asked of
   `Test-OcrProviderAvailable`, which also finds a Tesseract install that is
   not on `PATH`; whether some other provider is enabled does not answer for
   it.

When a required host I/O action is missing the cycle aborts with:

```
!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
  CAPABILITY GATE FAILED -- cycle aborted on 'host.your.new.host'.
  Sequences reference host I/O actions this host has no backend for:
    - Send-VMClick
  Wire a backend via Register-HostIOProvider in Test.SequenceEngine.psm1,
  or drop the requiring action from the cycle's sequence YAMLs.
!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
```

A required OCR engine but no enabled+available provider produces the
parallel:

```
  Sequences require OCR but no OCR provider is enabled+available.
  Install tesseract or wire a per-host provider via Register-OcrProvider.
```

A step whose handler runs a host command this host does not have names
the command and every step that runs it, by sequence and step number
(the number a failure record carries):

```
  Sequences run host commands this host does not have:
    - ssh
        workload.guest.ubuntu.server.24.ssh, step 1: sshWaitReady
        workload.guest.ubuntu.server.24.ssh, step 2: sshExec
  Install the missing commands on this host, or drop the steps that run them from the cycle's sequence YAMLs.
```

A step whose handler calls an OCR engine this host does not have, such as a
`tapOn` step on a host without Tesseract, names the engine and every step
that needs it the same way:

```
  Sequences locate text through OCR engines this host does not have:
    - tesseract
        workload.guest.ubuntu.server.24, step 2: tapOn
  Install the missing engine on this host, or drop the steps that need it from the cycle's sequence YAMLs.
```

The cycle does NOT spin up a VM after a capability-gate failure;
`$GuestList` is emptied so the per-guest loop runs zero iterations,
and the cycle finalizes with `$OverallPassed=false`. This bumps
`ConsecutiveFailures` and fires notifications on the same threshold
as any other failure. The failure record is `plan_invalid` from the
`Test-CyclePlanCapability` stage, and its message lists every gap the
gate found, each missing host command with the steps that run it, and each
missing OCR engine with the steps that need it.

<a id="42d38664-0012"></a>

<a id="unknown-verbs-are-warnings-not-failures"></a>

### Unknown actions produce warnings

When a sequence references a verb not registered in
`Test.Action`, the gate emits a `Write-Warning` listing the
unknown verbs but does NOT abort the cycle. The engine's action
switch in
[`Test.SequenceEngine.psm1`](../framework/runner/modules/Test.SequenceEngine.psm1)
throws at runtime; the warning surfaces the typo / new-verb-in-progress
before the slow path.

<a id="42d38664-0013"></a>

### What's in the requirements table

Today (see the `Register-SequenceAction` calls in
[`Test.SequenceHandler.psm1`](../framework/runner/modules/Test.SequenceHandler.psm1) and
[`Test.WebHandler.psm1`](../framework/runner/modules/Test.WebHandler.psm1)):

| Verb                     | HostIO required           | Host commands       | OCR required |
|--------------------------|---------------------------|---------------------|--------------|
| `pressKey`               | `Send-VMKey`                | _(none)_            | no           |
| `inputText`              | `Send-VMText`               | _(none)_            | no           |
| `typeTextAndPressEnter`      | `Send-VMText`, `Send-VMKey`   | _(none)_            | no           |
| `tapOn`                  | `Send-VMClick`              | _(none)_            | yes          |
| `waitForText`            | _(none)_                  | _(none)_            | yes          |
| `waitForTextWithNudge`   | `Send-VMKey`                | _(none)_            | yes          |
| `waitForAndEnter`        | `Send-VMText`, `Send-VMKey`   | _(none)_            | yes          |
| `passwdPrompt`           | `Send-VMText`, `Send-VMKey`   | _(none)_            | yes          |
| `fetchAndExecute`        | `Send-VMText`, `Send-VMKey`   | _(none)_            | yes          |
| `networkRelease`         | `Send-VMText`, `Send-VMKey`   | _(none)_            | no           |
| `sshExec` / `sshFetchAndExecute` / `sshWaitReady` | _(none)_ | `ssh`, `ssh-keygen` | no |
| `webOpen` / `webClick` / `webFill` / `webSelect` / `webPress` / `webExpect` / `webClose` | _(none)_ | `ssh`, `ssh-keygen` | no |
| `startVM` / `stopVM` / `saveDiskSnapshot` / `loadDiskSnapshot` / `saveGuestClockSnapshot` / `saveSystemDiagnostic` / `takeScreenshot` / `breakpoint` / `callExtension` / `recoverFromSnapshot` / `retry` / `waitForSeconds` | _(none)_ | _(none)_ | no |

The ssh verbs run `ssh-keygen` through the harness key check on the first
ssh call of each runner process. `fetchAndExecute` and `saveSystemDiagnostic`
use ssh when the host has it but do not need it: the first types its command
on the console, and the second's diagnostic ladder goes on without it.

`tapOn` also needs Tesseract itself, whatever OCR providers are enabled: it
locates words with Tesseract alone and declares
`-OcrEngineRequirement @('tesseract')`, so the gate refuses a plan that clicks
on a host without it.

Adding a new verb means one `Register-SequenceAction` call that
declares its capabilities -- the gate picks it up on the next cycle.

<a id="42d38664-0014"></a>

### Guest coverage caveats

Apple permits virtualization of **macOS 26** only on a macOS host. The only guest
directory is `framework/host/macos.utm/guest.macos.26/`. The framework does not include
`framework/host/windows.hyper-v/guest.macos.26/` and
`framework/host/ubuntu.kvm/guest.macos.26/`. On other hosts, the planner cannot find the
directory for `guest.macos.26` and rejects the plan before the first step.

<a id="42d38664-0015"></a>

### Calling the matrix outside a cycle

The matrix is queryable programmatically:

```
Import-Module framework/runner/modules/Test.Capability.psm1 -Global -Force
Import-Module framework/runner/modules/Test.SequenceEngine.psm1 -Global -Force   # populates the registries

$matrix = Get-HostCapabilityMatrix -HostPlatform 'host.windows.hyper-v'
$matrix.hostIO        # @('Send-VMKey','Send-VMText','Send-VMClick')
$matrix.ocr           # @('winrt','tesseract')
$matrix.extensions    # ordered dict: area -> [active...]
```

Used by future health-checks, CI smoke tests, and the upcoming
`/control/capability` endpoint on the host service.

<a id="42d38664-0016"></a>

## Host-condition registry

Each supported host platform (Windows Hyper-V, macOS UTM, Ubuntu KVM)
exposes the same three-method contract:

- `Set-<Platform>HostConditionSet` -- apply settings the unattended
  runner needs (display timeout, screen lock, sudo cache, libvirt
  group membership, ...). Called by `Enable-TestAutomation.ps1`.
- `Assert-<Platform>HostConditionSet` -- gate every cycle on
  those settings still being in effect.
- `Test-<Platform>HostMinimum` -- quick check for one-off operator
  helpers (`Remove-TestVM.ps1`, `Remove-OrphanedVMArtifact.ps1`,
  ...) where the full Assert would be a false positive during
  interactive maintenance.

The module
[`framework/runner/modules/Test.HostCondition.psm1`](../framework/runner/modules/Test.HostCondition.psm1)
contains the registry. It imports each platform module
([`.Mac`](../framework/runner/modules/Test.HostCondition.Mac.psm1),
[`.Windows`](../framework/runner/modules/Test.HostCondition.Windows.psm1),
[`.Linux`](../framework/runner/modules/Test.HostCondition.Linux.psm1)) with
`-Global -Force` to export the function names again. Each module exports the three
applicable functions and helpers for its platform. The helpers handle TCC permissions on
macOS, firewall rules on Windows and libvirt diagnostics on Linux. The module
`Test.HostDetection.psm1` identifies hosts and determines VM names.

The registry replaces parallel per-host dispatch chains: inline
dispatch needs two edits in two files per new host; the registry needs
one `Register-HostConditionProvider` call. Callers keep
`Import-Module Test.HostCondition` and resolve names as before.

<a id="42d38664-0017"></a>

### Public surface

| Function | Used by |
|---|---|
| `Register-HostConditionProvider -HostPlatform -Assert -AssertMinimum [-RequiresElevation] [-Display] [-DisplayTeardown] [-ClockSync] [-NetworkHealth] [-MetricsExporter] [-Failure]` | Facade loader; external host plugins |
| `Get-HostConditionProvider -HostPlatform` | Dispatchers; introspection |
| `Get-HostConditionProviderMatrix` | Startup capability matrix |
| `Clear-HostConditionProvider` | Tests only |
| `Get-HostConditionVerdict -HostPlatform` | Inner runner preamble and per-cycle gate: `Passed`, the refused `Condition` and `Detail`, the `FailureClass` and the failure record's `Message` |
| `Assert-HostConditionSet -HostPlatform` | The verdict's `Passed` alone (`Debug-TestSequence`) |
| `Get-HostClockSkew` / `Get-HostClockSkewLimitSeconds` | Host-clock measurement (direct NTP over UDP) |
| `Write-HostClockDriftWarning -HostPlatform` | Every platform's `Assert` -- measures once per process and warns |
| `Reset-HostClockReport` | Tests only (re-arms the once-per-process latch) |
| `Sync-HostClock -HostPlatform` | `Test-RunnerConfig` fix offer; `Enable-TestAutomation.ps1` -- never a running cycle |
| `Test-ElevationRequired -HostPlatform` | Cleanup helpers ([`Test.HostDetection`](../framework/runner/modules/Test.HostDetection.psm1)) |
| `Test-HostRequirement -HostPlatform [-Quiet]` | One-off operator helpers ([`Test.HostDetection`](../framework/runner/modules/Test.HostDetection.psm1)) |

<a id="42d38664-0018"></a>

### Provider record shape

Each registration carries a ten-field ordered dict:

```
@{
    HostPlatform          = 'host.windows.hyper-v'
    Assert            = { param([string]$HostPlatform) ... [bool] }
    AssertMinimum     = { param() ... [bool] }
    RequiresElevation = $true   # consumed by Test-ElevationRequired
    Display           = { param() ... }   # optional: per-cycle display-surface ensure (e.g. attach a virtual monitor on headless Hyper-V); $null when unneeded. Invoked by Initialize-HostDisplay.
    DisplayTeardown   = { param() ... }   # optional inverse: tear the surface down; $null when unneeded. Invoked by Remove-HostDisplay.
    ClockSync         = { param() ... @{ Succeeded; Message } }   # optional: put this host's clock back under NTP discipline. Invoked by Sync-HostClock from the operator-facing paths only -- it needs privileges an unattended cycle cannot obtain.
    NetworkHealth     = { param([string]$HostPlatform) ... }   # optional: can this host still put a guest on a working network? $null for a host with no way to answer. Invoked by Get-HostGuestNetworkHealth.
    MetricsExporter   = { param() ... @{ Status; Reason } }   # optional: per-cycle convergence of this host's metrics exporter; $null for a host where that repair would have to ask for its privilege. Invoked by Initialize-HostMetricsExporter.
    Failure           = { param() ... @{ Condition; Detail } }   # optional: the condition the last Assert refused on, $null after a pass. Read by Get-HostConditionVerdict; a refusal it cannot attribute is filed as 'unnamed'.
}
```

`Assert` takes `-HostPlatform` and may be called multiple times per
cycle. Its probes are bounded, and a probe that could not answer is a
refusal naming the probe, never a pass: a refused cycle's failure
record carries the condition (`elevation` is filed as
`elevation_required`, every other condition as `unknown`, since none
is fixed by an unattended retry). `AssertMinimum` is lighter than
`Assert` (no display-timeout / screen-lock / TCC-grant checks), for
cleanup helpers that legitimately run during interactive maintenance.

<a id="42d38664-0019"></a>

### Three platforms today

| HostPlatform | RequiresElevation | What `Assert` gates on | `ClockSync` |
|---|---|---|---|
| `host.windows.hyper-v` | `$true` | Administrator elevation, vmms service, display timeout, lock screen | W32Time -> Automatic + started + `w32tm /resync /force` |
| `host.macos.utm` | `$false` | Accessibility + Screen Recording TCC grants, display sleep, screen lock | `systemsetup -setusingnetworktime on` + `sntp -sS` |
| `host.ubuntu.kvm` | `$false` | `/dev/kvm` present, libvirtd active, virsh round trip, current shell's group set includes `libvirt` | `timedatectl set-ntp true` + step the active daemon |

Every `Assert` also reports the host clock, but never gates on it --
see below.

The Linux `Assert` diagnostic distinguishes "kvm missing" from
"libvirtd down" from "stale group set" from "not in libvirt group at
all" so the operator gets actionable steps, not a generic
"permission denied".

<a id="42d38664-001a"></a>

### The host clock

Every hypervisor here seeds a guest's clock from the host at
power-on, so a host that has drifted starts every VM equally wrong --
and the guest's own NTP client steps it to real time seconds into the
boot, landing in the middle of whatever that guest is bringing up. A
Kubernetes guest survives that step looking healthy from every angle
except the one that matters: pods `Running` but never `Ready` (their
status timestamps sit in the future, so `kubectl` prints their age as
`<invalid>`), Services with no endpoints, every NodePort refusing,
while a `curl` straight at the pod IP answers `200`. Nothing in that
picture points back at a clock.

A cycle reports the clock; only an operator repairs it. Every
platform's fix is a privileged call -- Administrator, or a sudo
credential nobody is present to type -- so an unattended loop can
neither perform it nor stop to ask, and a host that refused cycles
over a clock would run none until someone noticed.

| Level | What happens |
|-------|--------------|
| `Write-HostClockDriftWarning`, in every platform's `Assert` | Measures **once per process** (a fresh process runs each cycle, so once per cycle) and warns past `Get-HostClockSkewLimitSeconds` (120s) with the symptom spelled out. The cycle continues. An **unmeasurable** clock says nothing -- an isolated lab has no route to a time server and is a normal deployment. |
| `Test-RunnerConfig.ps1` | Reports the skew, then offers the repair -- only to a console that can answer. Accepting primes the sudo credential cache (`Initialize-SudoCache`) before `Sync-HostClock`, because every platform's sync is `sudo -n` and would otherwise fail on the answer just given. |
| `Set-*HostConditionSet` / `Enable-TestAutomation.ps1` | The durable fix: enable the platform's time service so it stays disciplined. |

`Get-HostClockSkew` speaks NTP directly over UDP rather than shelling
out to the platform's time client: on a drifting host that client is
usually broken or absent, its output is localized, and its timeouts
are not ours to choose. It returns `$null` -- never `0` -- when nothing
answers, so "unreachable network" can never be mistaken for
"disciplined clock".

<a id="42d38664-001b"></a>

### Registry shape

The facade calls
[`New-YurunaRegistry -Name 'HostCondition' -AnchorVar
'YurunaHostConditionProviders'`](../framework/runner/modules/Test.Registry.psm1)
and exposes thin wrappers around `Register` / `Get` / `GetMatrix` /
`Clear`. The provider entries survive `-Force` re-imports of the
facade because the backing store is anchored under
`$global:YurunaHostConditionProviders` -- the same eviction-safety
pattern `Test.HostIO`, `Test.Action`, and `Test.CredentialProvider`
use. `Assert-HostConditionSet`, `Test-ElevationRequired`, and
`Test-HostRequirement` are therefore pure registry lookups.

<a id="42d38664-001c"></a>

### Adding a new host

1. Implement the three functions for your platform:
   - `Set-<Platform>HostConditionSet -HostPlatform <id>`
   - `Assert-<Platform>HostConditionSet -HostPlatform <id>`
   - `Test-<Platform>HostMinimum`
2. Add a sibling module under `framework/runner/modules/Test.HostCondition.<Platform>.psm1`
   and export the triplet.
3. Add the sibling to the facade's `Import-Module` block; add the
   `Register-IfAvailable` line listing the new HostPlatform + function
   names + `RequiresElevation`. Add `-ClockSyncFn` pointing at a
   `Sync-<Platform>HostClock` that returns `@{ Succeeded; Message }`
   -- without it the platform reports a drifted clock but offers the
   operator no way to fix it.
4. Add the matching `HostPlatform` token to
   [`Test.HostDetection`](../framework/runner/modules/Test.HostDetection.psm1)'s
   `Get-HostPlatform` discovery so the new platform is detectable.
5. Provide a host driver under
   `framework/host/<short>/modules/Yuruna.Host.psm1`
   matching the `Yuruna.Host` contract (`New-YurunaVM`, `Start-YurunaVM`,
   `Stop-YurunaVM`, `Remove-YurunaVM`, `Get-VMState`, ...).
6. The startup capability matrix picks the new entry up
   automatically.

Related registries: [Component registry login](authentication.md#component-registry-login)
-- same eviction-safe global-anchor pattern, hand-rolled rather than
built on `New-YurunaRegistry`; [Host I/O registry](host-io.md) -- the older
two-level registry that established the pattern. Per-platform deep
dives: [macOS host](host-macos.md), [Hyper-V host](host-hyperv.md).

<a id="42d38664-001d"></a>

## State sidecars

Every harness state sidecar (pidfile, JSON sidecar, service marker) goes
through the atomic writer in
[`modules/Test.StateFile.psm1`](../framework/runner/modules/Test.StateFile.psm1)
(`Write-YurunaStateFile`, `Write-YurunaStateFileJson`). The contract:

1. Write payload to `<Path>.<PID>-<GUID>.tmp` as UTF-8 (no BOM by
   default; `-WithBom` for PowerShell scripts that must satisfy
   `PSUseBOMForUnicodeEncodedFile`).
2. `[System.IO.File]::Move(<tmp>, <Path>, $true)` -- atomic on same-volume NTFS / ext4
   / APFS, a single rename syscall.
3. Return `$true` on success, `$false` on failure. The helper itself is
   silent -- high-frequency callers do not flood `Verbose`. Callers log
   the specific reason at the call site if they need to.

A concurrent reader sees either the prior file (if any) or the new
file in full -- never a partial write, so the startup recovery can
trust every sidecar it finds on disk.

**Per-writer unique temp name.** A fixed `$Path.tmp` lets two processes
writing the same destination (e.g. the runner and the host service
both flushing `status.json`) rename each other's half-written temp.
`PID + GUID` keeps each writer's temp private; the rename to the final
path stays atomic. The `.tmp` suffix is preserved so any `*.tmp`
cleanup/ignore rules still match.

<a id="42d38664-001e"></a>

## Single-instance locks

Several harness processes must have at most one instance per runtime directory
-- the host address beacon, the pool push forwarder, and the pool storage replication.
Two lock shapes are in use, and every detail of both closes a failure that was
otherwise silent.

**An OS-held handle, where the kernel can be the lock.** The beacon opens its
lock file with `FileShare::None` and keeps the handle open for the whole run: a
second beacon cannot open it, and the kernel releases it when the process
dies -- including on a kill, where no cleanup code would have run. Nothing parses
the file; its contents are diagnostics only.

**A PID record, where a stale lock has to be reclaimable.** The forwarder and
the replication process create the file with `[System.IO.File]::Open` in `CreateNew` mode -- an
OS create-if-not-exists -- and record the holder's PID together with its process
start time. Acquisition being atomic is what makes concurrent starters safe: a
check-then-write loses to a starter that reads the zero-byte file the winner has
created but not yet filled, fails to parse it, concludes the lock is stale, and
reclaims it.

**Identity is PID AND start time.** The liveness check requires both a live PID
and a matching start time, so OS PID reuse after a crash cannot let a stale lock
masquerade as a running holder -- which would break the guarded work forever
without ever saying so.

**Start time is recorded as ticks, never as a formatted timestamp.**
`ConvertFrom-Json` materializes an ISO-8601 field as a `[datetime]`, and
rendering that back to a string yields a culture-formatted value
(`08/11/2026 19:07:24`) that can never equal the `'o'` round trip form it was
written as. Every comparison mismatches, every start judges a LIVE lock stale
and reclaims it, and the single-instance guarantee evaporates with nothing in
the log. A number survives the round trip unchanged.

**Claim the slot before the expensive work.** The beacon takes its lock ahead of
the module imports beneath it: those pull in the host driver and take seconds,
and two beacons spawned seconds apart would otherwise both clear the check
before either had written anything.

**Where the lock lives is part of the design.** The pool-storage lock is held by
the orchestrator rather than by the wrapper script, because the runner calls the
function directly and in-process -- a lock held only by the script would leave a
move at cycle end free to race a manual replication run through the script, one
deleting local folders the other is mid-copy from.

<a id="42d38664-001f"></a>

## status.json history schema

Each history entry's `guestSummary` is an `[ordered]@{}` so the JSON
preserves `guestSequence` order. A plain `@{}` is a `[hashtable]`
whose enumeration is bucketed and arbitrary, which would scramble the
pill order in the dashboard's "Recent cycles" table even though the
cycle ran in order.

Per-guest value shape (backward-compatible):

| Shape | Meaning |
|-------|---------|
| `"pass"` / `"fail"` (bare string) | Older history rows pre-dating `stepDurationsSeconds` / `failureArtifacts`. Older dashboards still render these. |
| `{ status, stepDurationsSeconds, [failureArtifacts], [errorMessage], [failureClass] }` | Current form. |

- `stepDurationsSeconds` is a per-step wall-clock seconds map, one entry
  per step in the guest's step list (`New-YurunaVM`, `Start-YurunaVM`,
  `Invoke-GuestOSSequence`, `New-YurunaVM.Resource`, optionally `Screenshots` /
  `Invoke-GuestWorkloadSequence`). Unlocks p50/p95 trend analysis across
  history without log-grep.
- `failureArtifacts` is present only when a debug folder exists, so
  pass-only cycles keep the payload tight.

The dashboard reads `.status` off the object form and falls back to
the whole value as a string, so both shapes still render.

Each history entry also carries a `sequenceSummary` array --
`[{ name, status, folderUrl }]`, one element per test.runner.yml
sequence the cycle ran, in runner-list order. The dashboard's "Recent
cycles" table renders one button per element, linking `folderUrl` to
that sequence's results folder (the driven guest's per-VM folder for a
1:1 sequence; the cycle folder when a sequence fans out to more than
one guest). `status` is the worst of the sequence's guests
(`fail > running > pass > skipped > pending`). The field is `[]` on
the legacy `guestSequence` path (no sequences) and absent from rows
recorded before it existed; the dashboard falls back to per-guest
pills from `guestSummary` in both cases.

Each history entry also carries its own `gitCommits` snapshot so a
row written months ago still links to the right framework + project
commits even if the runner has since picked up a new repo URL or
added/removed a project clone.

The cycle-opening NDJSON event carries that same `gitCommits` array, so a
consumer reading only the event stream can identify the framework and project
revisions used by a cycle without fetching the host's status.json -- which by the time the
stream is read describes whichever cycle is running now, not the one those
events belong to. Framework entry first, project entry second, short SHAs, and
the key is absent entirely on a cycle whose commits could not be resolved.
The same event carries `runnerPowerShellVersion`, the runner's
`$PSVersionTable.PSVersion`: a Store or package update can replace the
runner's PowerShell between cycles, and nothing else in the stream records
which release ran a cycle.

<a id="42d38664-0020"></a>

## Host-service port-orphan resolution

The pidfile checks in `Start-HostService.ps1` know only about the
last server *we* launched. A prior detached `pwsh` can still hold the
HttpListener on the configured port if a previous run survived a
terminal close, or a failed launch overwrote `server.pid` with a
stillborn PID. New launches then die with:

```
Failed to listen on prefix 'http://*:<port>/' because it conflicts
with an existing registration on the machine.
```

The detached child logs that to `$RuntimeDir/server.stderr` and exits, so
the outer script *appears* to start cleanly while nothing is serving,
and any orphan bound to a stale control-file directory (`$StatusDir`
or `$StatusDir/track` instead of `$RuntimeDir`) keeps writing there,
silently breaking the dashboard's Pause / Cycle buttons.

Explicit listener errors go to `server.err`, separate from native process
stderr. Before an admitted launch, startup preserves three generations of
each error file (`.previous.1` through `.previous.3`), retaining at most the
latest 1 MiB per generation. A rejected or concurrent launch leaves the
current logs untouched.

Diagnostic and installer-log uploads read asynchronously alongside health
requests. They share a four-request limit, have a 30-second body deadline,
and retain the 5 MiB diagnostic / 4 MiB installer-log size limits. Completed
uploads replace artifacts atomically; failed or stalled uploads preserve
the existing artifact.

`Resolve-PortOrphan` (in `framework/runner/modules/Test.PortOwner.psm1`) probes
with a throwaway `HttpListener`. If that succeeds the detached
launch will too. If not, it resolves the real owner via OS tools
(`netstat`/`Get-NetTcpConnection` on Windows HTTP.sys, `lsof` on
Unix) and stops it -- **only** if it is a `pwsh` process plausibly
ours. Unknown owners (dev server, another tool) get a clear error
and the launch bails. Keeping the helper in `Test.PortOwner.psm1`
makes the dispatch reusable by future callers (health-check,
`Stop-HostService`, `Test-CachingProxy`) without pulling in the
host service's full module.

<a id="42d38664-0021"></a>

## Host-service port and the host firewall

`Start-HostService` binds `http://*:<port>/` (every interface), but a
host firewall silently DROPs inbound TCP on non-loopback interfaces
unless an allow rule exists -- so localhost answers while a LAN client
(the pool aggregator, an operator's browser) times out. One host with
this gap disappears from the Yuruna hosts dashboard and drops its extension-host
deep-link. `Test.HostServiceFirewall.psm1` centralizes the per-OS allow-rule
logic used by BOTH the one-time elevated host setup
(`Set-WindowsHostConditionSet` / `framework/host/ubuntu.kvm/Enable-TestAutomation.ps1`)
and the best-effort self-heal at every host-service start. Managed:
Windows Defender Firewall (`New-NetFirewallRule`) and Linux ufw.
Reported but never touched: nftables/iptables without ufw, and the macOS
application firewall (application-scoped, not port-scoped -- the port is
not blocked by default).

The same helper controls the configuration service port (`configurationService.port`,
default 8443). Service guests use this port to get the NAS credential from
`operate/service/Start-ConfigurationService.ps1`. On Ubuntu KVM,
`framework/host/ubuntu.kvm/Enable-TestAutomation.ps1` adds a ufw rule for the configured
port beside the status port rule. The script
`framework/host/ubuntu.kvm/Disable-TestAutomation.ps1` removes the two rules if they have
the comment from the helper. It keeps manual rules and older rules without that comment.

At each start, the launcher also tries to apply the rule without a sudo prompt. If it
cannot confirm that the port is open, it gives a warning that identifies the configuration
service. Possible causes include a missing or unreadable ufw installation, a refused rule
or a helper error.

<a id="42d38664-0022"></a>

## Per-cycle diagnostic capture

`Save-GuestDiagnostic` (Test.Diagnostic.psm1) runs at end-of-cycle to
pull a guest diagnostics to the host. It uses a three-rung strategy
chain: **SSH key authentication -> SSH password authentication -> console**. SSH is the default
because it works the same on every host (Linux / macOS / Windows)
without a per-host keyboard injector, a guest-reachable host
service, or an interactive shell on `tty1`. The console rung is the
emergency fallback for when SSH itself is the bug (sshd down, host-key
mismatch, auth failure); when SSH is healthy the diagnostic ships
immediately, skipping console-typing latency and keystroke corruption
(character-table misses, host-specific Shift handling).

No rung can replace the evidence another rung left. A rung that fails
after capturing output keeps that output in its own file beside the main
capture, `<stamp>.system.diagnostic.<Id>.key-ssh.txt` or
`.password-ssh.txt`, and the manifest lists each such file under
`rungEvidence` with its exit code and its timeout and truncation flags.
The console rung has the guest upload to
`<stamp>.system.diagnostic.<Id>.console.txt`: an upload that arrives in
time is renamed to the main capture, and one that arrives after the rung
gave up stays under its own name. When every rung fails, the main capture
holds the most informative failed output -- `$lastResult` keeps the fuller
of the SSH captures.

Each SSH rung retains up to 16,777,216 characters per stream. A report
longer than the cap is reported as truncated and the rung as failed, which
hands the capture to the next rung, so the cap sits far above a real
report: a guest running Kubernetes with a deployed project already
produces about 600 KB.

The console step downloads only `framework/automation/Get-SystemDiagnostic.ps1` to `/tmp`
in the guest. Thus, the script imports no module. It sets its own log level, formats its
messages and contains all message text in en-US. In a checkout, it uses the compiled
catalogs in the configured language.

After a message change, compile the catalogs. Run
`pwsh -NoProfile -File framework/tools/Update-SystemDiagnosticText.ps1`. The test
`Test.SystemDiagnosticSelfContained.Tests.ps1` fails until the embedded copy matches the
catalog.

The entire capture runs in `Invoke-GuestDiagnosticWorker.ps1`, supervised
by a monotonic **300-second deadline**. This includes process startup,
host and guest samples, host-driver calls, credential lookup, SSH,
console input and cleanup. Each SSH attempt has a **60-second cap**;
stream draining, process-tree termination and disposal share that cap.
Blocking cleanup runs outside the caller's PowerShell runspace.

The worker restores the current guest's SSH username and proven address,
the host driver and the resolved operator locale. It imports them in a
separate process so the live runner's driver state remains intact.
Password SSH passes `SSHPASS` only in the child client's environment.

Atomic, invocation-specific checkpoints preserve completed samples and
partial SSH output before another fallback starts. The supervisor writes
the final `.manifest.json`, including `diagnosticOutcome`, `timedOut`,
`budgetExceeded`, `elapsedSeconds` and worker cleanup status. An expired
worker yields `reasonCode: diagnostic-deadline-exceeded`; display language
does not determine the outcome. Diagnostic failure remains nonfatal to
the sequence, and the cycle watchdog remains independent.

The Linux fetch wrapper also arms a guest flight recorder before launching a
nonsensitive invocation. It runs independently of the console pipeline and SSH.
Every 30 seconds it records UTC, boot ID and uptime, invocation IDs, per-thread
CPU/state and bounded runnable, CPU-heavy and blocked thread stacks, pressure,
interrupts, disk statistics, VMBus channel attributes and recent kernel messages.
Process inventories use command names without arguments or environment. Missing
or denied stacks remain explicit in the sample. Known environment credentials,
secret assignments, authorization headers and private key blocks are filtered
before local retention or upload; sensitive steps disable the recorder and trace.

Each collection has an 8-second limit plus a 1-second kill grace. The recorder
keeps eight samples of at most 128 KiB each, stops after 240 samples or two hours,
and checks its invoking shell once per second while waiting. In-flight collection
and upload keep their own limits when that shell exits. Sample
`sampleDurationSeconds` and byte caps make its overhead visible. The optional
manual `EXEC_RECORDER_INTERVAL_SECONDS` (1-300) and
`EXEC_RECORDER_MAX_SAMPLES` (1-240) values change cadence and sample count;
`EXEC_RECORDER=0` disables recording. These controls do not change the workload's
execution deadline. On a local Linux validation host, one collection took
24 ms and produced approximately 19 KiB; measure the ARM64 guest separately.

The runner supplies an integrity-bound relative `E_RECORDER_PATH` targeting its
existing cycle guest folder. The wrapper reuses its resolved host origin or
trusted seed coordinates; preparing capture makes no additional host-driver
call. Each sample replaces
`execution.system.diagnostic.<stepInvocationId>.txt` through the existing
`/diagnostics/<cycle>/<guest>/<file>` upload handler, whose atomic write and
5 MiB cap also apply here. Each POST has a 6-second limit plus kill grace;
failed uploads remain visible in the next sample and local `status` file. The
final upload marks the recorder stopped. Local samples remain in the private
`/tmp/yuruna-fae-recorder.*` directory named in the execution log until a
later invocation on that guest removes the directory and profile the previous
log names, once the invocation that owns them has exited, or until guest
cleanup. An invocation started from a running invocation's payload keeps that
outer invocation's directory and profile, and names them on `# retained:`
lines of its own log. Without a status endpoint, local recording still works.

After a slow or failed invocation, `fetch-and-execute.<id>.evidence.json` and the
`step_end` execution evidence record distinguish SSH timeout, missing trace,
invocation mismatch, partial output and complete capture. A prior recorder
upload remains linked when SSH cannot answer, with its heartbeat UTC and age.
A capture attempt's duration therefore does not conceal an absent artifact.

**Wait-SshReady preflight.** Sequences often end with "Reboot the
VM", so the guest may be mid-reboot when `Save-GuestDiagnostic` runs.
Without a real-handshake gate, the call would either bail at
`Get-GuestAddress` (empty per-guest folder) or write a near-useless
file whose body is just the SSH connection error (a port-22-open but
sshd-still-binding "half-up sshd" race). `Wait-SshReady` polls a real
`echo yuruna-ssh-ready` handshake and re-resolves `Get-GuestAddress`
each iteration, so a late-binding KVP entry on the Hyper-V external
switch is picked up automatically. On timeout, the SSH rungs are skipped
and the console fallback can use the remaining budget.

The wait budget is capped by `min(180, remaining-of-total-budget)`,
so a near-deadline call cannot push the cycle past the
`$SaveGuestDiagnosticTotalTimeoutSeconds` cap. 180 s covers ARP probe
(~5 s) + typical Linux post-reboot bring-up (60-120 s) + slack.

<a id="42d38664-0023"></a>

## Watchdog and per-cycle resilience

The outer runner's job is to keep the inner running forever. Stale
heartbeat detection, single-instance check, and the failure-pause
backoff protocol all live in
[Watchdog](runner-outer-loop.md#watchdog-and-heartbeat-protocol). Per-step
log-stream visibility is controlled by [Log levels](loglevels.md).

**`config/template/test.config.yml.template`.**

Automatic host repair. 0 (the default) keeps it off; the recommended
opt-in is 2, and 1 is treated as 2 because one timeout is not proof.
Counts only completed cycles whose service-vm-restore sweep saw the
hypervisor control channel time out with no service answering. A denial,
a missing utmctl, no GUI session, unrecognized output, any other phase
(git, network, vault, packages) and aborted, paused or drained cycles
never count, and an answering hypervisor resets the count. At most one
automatic attempt per UTC day, never while the pool is paused or
draining, and never a forced stop of UTM or its helpers. It acts only on
platforms that passed native qualification; elsewhere the runner records
the evidence, logs why it does not act, and Test-RunnerConfig warns. A pool's
cycle override wins, including 0.

Step watchdog, not a second step budget: runner.stepHeartbeat is touched at
the top of every step and the outer runner kills the inner runner when
one step goes staler than this. It therefore has to sit ABOVE the largest
step budget any sequence asks for -- below it, a step that is merely slow is
killed as a wedged runner, trading a failure that names the step for one that
names nothing.

The 3600 s template gives the Visual Studio Code workload headroom.
That step requests 3000 s and has been measured at 2828 s on
an ARM64 Hyper-V host where a Linux guest runs at about a third of the speed
the same work takes elsewhere (docs/host-hyperv.md). That run SUCCEEDED; a
2700 s watchdog would have killed it a hundred seconds short. Hosts that
finish the same step in minutes pay nothing for the headroom -- the only cost
of a generous value is how long a genuinely wedged step takes to be noticed,
and preambleTimeoutSeconds below still bounds the phase where a stall is
never legitimate.

<a id="42d38664-0025"></a>

### Fault points for chaos tests

`Test.FaultInjection.psm1` names places where a test can fire a fault inside
the composed loop: `cycle-import` (the cycle worker, modules loaded),
`inner-import` and `before-inner-pid` (the inner), `step-heartbeat`,
`capture` (before each screen capture of `Wait-ForText`), `ocr`,
`ledger-read` and `status-write`. A point fires only when
`YURUNA_FAULT_POINTS` names it (`name[:throw|exit|hang|kill]`, comma
separated) AND the runtime folder holds the test-only marker
`fault-injection.enabled`, which a runner's own runtime never has; each fired
point appends to `fault-injection.log` first. Every call site tests the
variable before anything else, so a cycle without it pays one environment
read. The chaos cases in `Test.RunnerThreeProcess.Tests.ps1` fire points
inside the real resident, cycle worker and inner and assert the end state:
a scored non-pass and a resident still running.

<a id="42d38664-0024"></a>

## Exit codes

| Code | Meaning |
|------|---------|
| `0` | Success, including a passed cycle or an orderly resident-runner stop |
| `1` | One or more guests failed, or an ordinary preflight error |
| `2` | A gate could not produce a verdict, or a one-shot dispatch did not run a cycle |
| `70` | A cycle exited cleanly without a usable outcome record |
| `75` | No guest failed, but a planned guest was skipped (degraded cycle) |
| `78` | The configuration gate refused the cycle before tests ran |

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
