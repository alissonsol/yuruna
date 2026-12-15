# Runtime data flows

Follow a website deployment, a guest cycle or a lab request from its first caller to the files and services that hold the result.

Read each sequence from top to bottom. Each participant represents a process,
module or store. The [deployment topology](06-deployment.md) locates these
participants on the network.

| Follow a request | Start here |
| --- | --- |
| Deploy a project | [Phase inputs and outputs](#three-phase-deployment) / [Tool logs](#the-stderrlog--rc-sidecar-contract) |
| Diagnose a test | [Guest cycle](#guest-cycle) / [Startup retry](#startup-stall-cold-restart) / [Clock evidence](#advisory-restart-accounting) / [Console fetch](#gui-fetch-transport) / [Page steps](#page-steps) |
| Trace source code | [Selection](#cycle-source-selection) / [Git mirror](#git-mirror-resolution) / [Guest routing](#guest-fetch-source-routing) / [Archives](#guest-checkout-archives) |
| Trace a download | [VM images](#download-agent-and-shared-images) / [Squid](#cached-image-download) / [Container images](#container-image-pull) / [Release assets](#github-release-asset-caching) |
| Inspect a lab | [NAS settings](#lab-storage-discovery) / [Image catalog](#opening-the-image-catalog) / [Pool settings](#pool-control-and-configuration-synchronization) |
| Find stored data | [Telemetry](#pool-telemetry) / [Share layout](#pool-storage-layout) / [Cycle archive](#per-host-cycle-archive) / [Stash](#stash-upload-and-retrieval) |
| Manage a host | [Join](#pool-worker-join) / [Start](#pool-worker-setup-completion) / [Edit](#host-configuration-edits) / [Update](#host-update) |

## Three-phase deployment

The [Ubuntu Server 26.04 website test](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/ubuntu.server.26/ubuntu.server.26.workload.k8s.website.sh)
[starts the registry](https://github.com/alissonsol/yuruna-project/blob/main/tools/example-workload.sh)
and runs three PowerShell commands in order, each with `website localhost`. [Deploy-Resource](../../automation/Deploy-Resource.ps1),
[Publish-Component](../../automation/Publish-Component.ps1) and
[Deploy-Workload](../../automation/Deploy-Workload.ps1) exchange data through
[config/localhost](https://github.com/alissonsol/yuruna-project/tree/main/example/website/config/localhost).
Each participant on the left combines a command with its phase module.
The guest script starts each command after its predecessor succeeds. On this
fresh run the two later phases both read the resource outputs.

```mermaid
sequenceDiagram
    participant deploy-resource-ps1 as Deploy-Resource
    participant publish-component-ps1 as Publish-Component
    participant deploy-workload-ps1 as Deploy-Workload
    participant config-localhost as Project config
    participant tofu as OpenTofu
    participant docker as Docker
    participant helm as Helm
    deploy-resource-ps1->>config-localhost: Read resources.yml
    loop Registry and context
        deploy-resource-ps1->>tofu: Initialize and plan
    end
    deploy-resource-ps1->>config-localhost: Save expanded globals
    loop Each planned resource
        deploy-resource-ps1->>tofu: Initialize
        deploy-resource-ps1->>config-localhost: Record resource ownership
        deploy-resource-ps1->>tofu: Apply saved plan
        deploy-resource-ps1->>tofu: Read JSON outputs
        tofu-->>deploy-resource-ps1: Resource values
        deploy-resource-ps1->>config-localhost: Update resources.output.yml
    end
    publish-component-ps1->>config-localhost: Read components.yml
    publish-component-ps1->>config-localhost: Load resources.output.yml
    publish-component-ps1->>docker: Build website image
    publish-component-ps1->>docker: Tag and push
    deploy-workload-ps1->>config-localhost: Read workloads.yml
    deploy-workload-ps1->>config-localhost: Load resources.output.yml
    deploy-workload-ps1->>helm: Lint local chart
    deploy-workload-ps1->>helm: Upgrade or install
    helm-->>deploy-workload-ps1: Output and exit
```

- [Resources](../../automation/Yuruna.Resource.psm1) resolve the
  [registry](../../global/resources/localhost/registry/localhost-registry.tf)
  and [context](../../global/resources/localhost/context-copy/context-copy.tf)
  templates from the framework because the project supplies neither. The
  command records ownership before applying each plan so cleanup can find
  a partially created resource. A repeat run keeps
  the `runID` in `resources.output.yml`. The guest script reads
  `clusterDnsPrefix` from that file to rename the Kubernetes context to `localhost-<clusterDnsPrefix>`.
- [Components](../../automation/Yuruna.Component.psm1) run the project's
  [preprocessor](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/components.yml)
  and tag the image using `componentsRegistry.registryLocation`.
- [Workloads](../../automation/Yuruna.Workload.psm1) run the project's
  [ordered deployments](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/workloads.yml).
  They create the namespace, install ingress and create the pod certificate
  Secret before installing `frontend/website`. The guest script then waits
  for both the website and the ingress controller to become available.

On retry after a later phase fails, the [deployment phase ledger](../../automation/Yuruna.DeploymentPhaseLedger.psm1)
can reuse a passing phase once if its inputs still match and its outputs
pass verification. See [tool logs and exit codes](#the-stderrlog--rc-sidecar-contract).

<a id="guest-test-cycle"></a>

## Guest cycle

[Start-TestRunner](../../test/Start-TestRunner.ps1) enters the
[resident supervisor](../../test/modules/Test.OuterRunner.psm1).
The supervisor normally starts a fresh [cycle worker](../../test/modules/Invoke-CycleWorker.ps1)
for each cycle. The worker starts a [watchdog](../../test/modules/Test.RunnerWatchdog.psm1)
and launches the [inner runner](../../test/modules/Invoke-InnerRunner.ps1).
The [provisioning path](../../test/modules/Test.InnerRunner.psm1) below
shows a new VM. See [watchdog behavior](04-lifecycle-state.md#watchdog)
for interrupted cycles. For each guest the
[planner](../../test/modules/Test.SequencePlanner.psm1) expands
`guestPrerequisites`. The inner runner includes the
[sequence engine](../../test/modules/Test.SequenceEngine.psm1) and its
[action handlers](../../test/modules/Test.SequenceHandler.psm1).

```mermaid
sequenceDiagram
    participant test-inner-runner-psm1 as Inner runner
    participant yuruna-host-psm1 as Host driver
    participant guest-vm as Guest
    participant test-ocr-engine-psm1 as OCR engines
    participant runtime as Runner files
    participant start-host-service-listener-ps1 as Host service
    participant test-notify-psm1 as Notifications
    test-inner-runner-psm1->>runtime: Mark provisioning active
    test-inner-runner-psm1->>yuruna-host-psm1: New-YurunaVM
    test-inner-runner-psm1->>yuruna-host-psm1: Start-YurunaVM
    yuruna-host-psm1->>guest-vm: Boot guest
    loop Startup and workload
        alt Console check
            test-inner-runner-psm1->>yuruna-host-psm1: Get-VMScreenshot
            yuruna-host-psm1-->>test-inner-runner-psm1: Screenshot
            test-inner-runner-psm1->>test-ocr-engine-psm1: Read frame
            test-ocr-engine-psm1-->>test-inner-runner-psm1: Recognized text
        else SSH command
            test-inner-runner-psm1->>guest-vm: Execute command
            guest-vm-->>test-inner-runner-psm1: Output and exit
        end
        test-inner-runner-psm1->>runtime: Record step outcome
    end
    opt Status requested
        start-host-service-listener-ps1->>runtime: Read status.json
        runtime-->>start-host-service-listener-ps1: Current guest and step
    end
    opt Cleanup allowed
        test-inner-runner-psm1->>yuruna-host-psm1: Stop and remove
    end
    opt Failure alert due
        test-inner-runner-psm1->>test-notify-psm1: Deliver failure evidence
    end
    test-inner-runner-psm1->>runtime: Persist runner.gating.json
```

[Host bootstrap](../../test/modules/Test.HostBootstrap.psm1) loads the Hyper-V,
KVM or UTM driver. Each driver checks its exports against the
[host contract](../../host/Yuruna.Host.Contract.psm1).
[OCR](../../test/modules/Test.OcrEngine.psm1) supplies text for console
matches. The [status writer](../../test/modules/Test.Status.psm1) records
the guest and step in `status.json`. The
[host service](../../test/service/Start-HostServiceListener.ps1)
reads status and evidence on demand. [Notification delivery](../../test/modules/Test.Notify.psm1)
depends on the failure threshold and subscribers. After one alert, the runner
suppresses repeats until enough successful cycles rearm it. The counters
survive a change of worker process through `runner.gating.json`.

For `stopVM` the host records the observed state and wait duration. With
forced shutdown disabled, a guest that ignores the request fails as `vm_not_stopped` with that evidence.
A `startVM` step waiting for installer power-off made no shutdown request.
If that wait expires, the [failure record](../../test/modules/Test.SequenceFailureState.psm1)
reports `provisioning_failure`.

## Startup stall cold restart

The [Ubuntu Server 26.04 startup sequence](../../test/sequences/start.guest.ubuntu.server.26.yml)
opts into `coldPowerCycle` around login. The [retry handler](../../test/modules/Test.SequenceHandler.psm1)
checks both the allowed steps and the [console evidence](../../test/modules/Test.SequenceEngine.psm1)
before touching power.

```mermaid
sequenceDiagram
    participant test-sequence-handler-psm1 as Retry handler
    participant test-sequence-engine-psm1 as Sequence engine
    participant yuruna-host-psm1 as Host driver
    participant cycle-events-ndjson as Cycle evidence
    loop Bounded attempts
        test-sequence-handler-psm1->>test-sequence-engine-psm1: Run login steps
        test-sequence-engine-psm1->>yuruna-host-psm1: Sample console
        test-sequence-engine-psm1-->>test-sequence-handler-psm1: Outcome and observations
        opt Failed attempt
            test-sequence-handler-psm1->>cycle-events-ndjson: Save diagnostics
            alt Restart eligible
                test-sequence-handler-psm1->>yuruna-host-psm1: Force stop
                yuruna-host-psm1-->>test-sequence-handler-psm1: Confirm stopped
                opt Installer still active
                    test-sequence-handler-psm1->>yuruna-host-psm1: Select installer media
                end
                test-sequence-handler-psm1->>yuruna-host-psm1: Start and reconnect
                test-sequence-handler-psm1->>cycle-events-ndjson: Record restart outcome
            else Unsafe retry
                test-sequence-handler-psm1->>cycle-events-ndjson: Record retry_suppressed
            end
        end
    end
```

A failed password entry cannot be replayed. A qualifying stall while waiting
for the next prompt can permit recovery before input. A restart needs another
attempt available and confirmation of each power transition. See
[the startup states](04-lifecycle-state.md#startup-login-retry).

## Advisory restart accounting

For supported Linux guests on native ARM64 Hyper-V, the
[clock action](../../test/modules/Test.SequenceHandler.psm1) requests samples
before and after a change in vCPU count. The
[collector](../../test/modules/Test.Diagnostic.psm1) uses the
[SSH helper](../../test/modules/Test.Ssh.psm1) with a bounded wait.

```mermaid
sequenceDiagram
    participant test-sequence-handler-psm1 as Clock action
    participant test-diagnostic-psm1 as Evidence collector
    participant test-ssh-psm1 as SSH helper
    participant guest-vm as Guest
    participant cycle-events-ndjson as Cycle events
    test-sequence-handler-psm1->>test-diagnostic-psm1: Sample restart phase
    opt After restart
        test-diagnostic-psm1->>test-ssh-psm1: Wait for login
        test-ssh-psm1->>guest-vm: Probe SSH
        opt Readiness failed
            test-ssh-psm1->>cycle-events-ndjson: Record ssh_handshake_failed
        end
    end
    opt Proven address available
        test-diagnostic-psm1->>test-ssh-psm1: Request clock sample
        test-ssh-psm1->>guest-vm: Read counters
        test-ssh-psm1-->>test-diagnostic-psm1: Sample or timeout
    end
    test-diagnostic-psm1-->>test-sequence-handler-psm1: Capture outcome
    test-sequence-handler-psm1->>cycle-events-ndjson: Record guest_clock_accounting
```

The `guest.cpu-clock.<phase>` files distinguish complete, partial and
unavailable evidence. Missing samples leave the workload verdict unchanged.

## GUI fetch transport

For `fetchAndExecute`, the [sequence handler](../../test/modules/Test.SequenceHandler.psm1)
can type a compact command envelope through the console. SSH checks launcher
support and execution state. The [guest launcher](../../automation/yuruna-fetch-context.sh)
verifies the envelope before passing its context to
[fetch-and-execute.sh](../../automation/fetch-and-execute.sh).

```mermaid
sequenceDiagram
    participant test-sequence-handler-psm1 as Sequence handler
    participant yuruna-host-psm1 as Host driver
    participant guest-vm as Guest shell
    participant yuruna-fetch-context-sh as Context launcher
    participant fetch-and-execute-sh as Guest fetch
    test-sequence-handler-psm1->>guest-vm: Probe launcher support
    opt Compact envelope selected
        test-sequence-handler-psm1->>yuruna-host-psm1: Type guarded command
        yuruna-host-psm1->>guest-vm: Send console input
        test-sequence-handler-psm1->>guest-vm: Check guard state
        opt Submission demonstrably missed
            test-sequence-handler-psm1->>yuruna-host-psm1: Resend Enter once
            yuruna-host-psm1->>guest-vm: Submit staged input
        end
        guest-vm->>yuruna-fetch-context-sh: Decode envelope
        alt Digest matches
            yuruna-fetch-context-sh->>fetch-and-execute-sh: Run verified context
        else Rejected before execution
            yuruna-fetch-context-sh-->>guest-vm: Record rejection
        end
    end
```

Resubmission requires consistent evidence that the guard never ran and that
the frame still shows staged input. Silence alone cannot establish that.
The script payload has a [separate digest check](#guest-fetch-source-routing).

## Page steps

[Page verbs](../../test/modules/Test.WebHandler.psm1) operate a
[web session](../../test/modules/Test.WebSession.psm1) per VM. The
[launcher](../../automation/yuruna-web-browser.sh) runs Chrome in the guest,
so `localhost` in a page URL resolves inside that VM.

```mermaid
sequenceDiagram
    participant test-web-handler-psm1 as Page verbs
    participant test-web-session-psm1 as Web session
    participant test-ssh-psm1 as SSH helper
    participant yuruna-web-browser-sh as Guest launcher
    participant google-chrome as Headless Chrome
    test-web-handler-psm1->>test-web-session-psm1: Open guest page
    test-web-session-psm1->>test-ssh-psm1: Run launcher
    test-ssh-psm1->>yuruna-web-browser-sh: Start browser
    yuruna-web-browser-sh->>google-chrome: Launch isolated profile
    yuruna-web-browser-sh-->>test-ssh-psm1: Debugging endpoint
    test-ssh-psm1-->>test-web-session-psm1: Endpoint details
    test-web-session-psm1->>test-ssh-psm1: Open forwarding tunnel
    test-ssh-psm1->>yuruna-web-browser-sh: Hold browser session
    loop Page actions
        test-web-session-psm1->>google-chrome: Send tunneled commands
        google-chrome-->>test-web-session-psm1: Page and events
    end
    test-web-session-psm1->>test-ssh-psm1: Close tunnel
    test-ssh-psm1->>yuruna-web-browser-sh: End hold input
    yuruna-web-browser-sh->>google-chrome: Stop browser
```

In the [website browser test](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/workload.guest.ubuntu.server.26.k8s.website.page.ssh.yml),
the [SSH prerequisite](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/workload.guest.ubuntu.server.26.k8s.website.ssh.yml)
runs the [deployment](#three-phase-deployment). The page steps then open
`http://localhost/Privacy`, check the heading, follow the site link and
check the home page heading.

The [SSH tunnel](../../test/modules/Test.Ssh.psm1) both forwards DevTools
traffic and holds the launcher open. `webClose`, sequence cleanup or loss of
the tunnel releases the browser.

## Cycle source selection

For GitHub repositories the [cycle worker](../../test/modules/Test.OuterRunner.psm1)
and [configuration gate](../../test/Test-RunnerConfig.ps1) share a
[cycle-specific selection](../../test/modules/Test.SourceSelection.psm1).
The [inner runner](../../test/modules/Test.InnerRunner.psm1) checks the
installed revisions before reporting them as the source of a run.

```mermaid
sequenceDiagram
    participant test-outer-runner-psm1 as Cycle worker
    participant test-host-git-psm1 as Git resolver
    participant source-selection-json as Selection records
    participant test-runner-config-ps1 as Configuration gate
    participant test-inner-runner-psm1 as Inner runner
    test-outer-runner-psm1->>test-host-git-psm1: Update framework
    test-host-git-psm1-->>test-outer-runner-psm1: Installed revision
    test-outer-runner-psm1->>source-selection-json: Save framework selection
    test-runner-config-ps1->>source-selection-json: Read cycle selection
    test-runner-config-ps1->>test-host-git-psm1: Validate framework revision
    test-runner-config-ps1->>test-host-git-psm1: Resolve project HEAD
    test-host-git-psm1-->>test-runner-config-ps1: Project commit
    test-runner-config-ps1->>source-selection-json: Add project selection
    test-inner-runner-psm1->>source-selection-json: Read both selections
    test-inner-runner-psm1->>test-host-git-psm1: Fetch selected project
    test-inner-runner-psm1->>source-selection-json: Save installed revision
```

`source-selection.json` carries the cycle generation and selected revisions.
`installed-sources.json` records what was actually installed. A failed refresh
cannot replace the last successful installation record.

## Git mirror resolution

In `prefer` mode, [Test.HostGit](../../test/modules/Test.HostGit.psm1)
can ask the caching proxy's [Git mirror](../../test/extension/caching-proxy-service/gitmirror.go)
for a signed resolution. The [mirror Git client](../../test/extension/caching-proxy-service/gitmirror_git.go)
checks upstream refs and refreshes the bare repository as needed.

```mermaid
sequenceDiagram
    participant test-host-git-psm1 as Git resolver
    participant gitmirror-go as Mirror worker
    participant github as GitHub
    opt Verification key enrolled
        test-host-git-psm1->>gitmirror-go: Read capabilities
        test-host-git-psm1->>gitmirror-go: Resolve with nonce
        opt Refresh needed
            gitmirror-go->>github: List upstream refs
            opt Refs changed
                gitmirror-go->>github: Fetch new objects
            end
        end
        gitmirror-go-->>test-host-git-psm1: Signed receipt
        test-host-git-psm1->>test-host-git-psm1: Verify receipt
    end
    alt Mirror selection accepted
        test-host-git-psm1->>gitmirror-go: Fetch pinned commit
        opt Mirror fetch failed
            test-host-git-psm1->>github: Fetch same commit
        end
    else Origin resolution allowed
        test-host-git-psm1->>github: Resolve and fetch
    end
    test-host-git-psm1->>test-host-git-psm1: Check fetched revision
```

The resolver verifies the signature, nonce, repository and ref. Stale
receipts must also pass age and rollback checks. The
[mirror configuration](../../test/modules/Test.SourceSelection.psm1)
defaults to a seven-day age limit. Choosing the commit and transferring its
objects are separate operations.

## Guest fetch source routing

[fetch-and-execute.sh](../../automation/fetch-and-execute.sh) honors an
explicit `EXEC_BASE_URL` first. Otherwise the [host locator](../../automation/yuruna-host-locate.sh)
tries the recorded address and can ask the
[pool aggregator](../../test/extension/pool-aggregator-service/main.go)
where the owning host has moved.

```mermaid
sequenceDiagram
    participant fetch-and-execute-sh as Guest fetch
    participant start-host-service-listener-ps1 as Host service
    participant pool-aggregator-service as Pool directory
    participant gitmirror-go as Git mirror
    participant github as GitHub
    fetch-and-execute-sh->>start-host-service-listener-ps1: Probe livecheck
    opt Address changed
        fetch-and-execute-sh->>pool-aggregator-service: Look up hostID
        pool-aggregator-service-->>fetch-and-execute-sh: Registered address
        fetch-and-execute-sh->>start-host-service-listener-ps1: Recheck identity
    end
    alt Host reachable
        fetch-and-execute-sh->>start-host-service-listener-ps1: GET yuruna-repo path
        start-host-service-listener-ps1-->>fetch-and-execute-sh: Payload bytes
    else Pinned mirror available
        fetch-and-execute-sh->>gitmirror-go: GET git-raw path
        gitmirror-go-->>fetch-and-execute-sh: Payload or 404
        opt Object missing
            fetch-and-execute-sh->>github: GET pinned path
        end
    else Origin pin available
        fetch-and-execute-sh->>github: GET pinned path
    end
    fetch-and-execute-sh->>fetch-and-execute-sh: Verify payload digest
```

The [host service](../../test/service/Start-HostServiceListener.ps1)
serves both trees. A `project/` fallback needs the project's own repository
and revision. Only a mirror HTTP 404 switches that request to GitHub.
A digest mismatch allows one refetch from the selected source, then fails
if the bytes still differ.

## Guest checkout archives

For shell update scripts the [handler](../../test/modules/Test.SequenceHandler.psm1)
computes a separate commit and SHA-256 pair per checkout. The
[archive builder](../../test/modules/Test.HostGit.psm1) supplies the same
committed bytes to the [archive routes](../../test/service/Start-HostServiceListener.ps1).

```mermaid
sequenceDiagram
    participant test-sequence-handler-psm1 as Sequence handler
    participant test-host-git-psm1 as Archive builder
    participant ubuntu-update-sh as Guest updater
    participant start-host-service-listener-ps1 as Host service
    loop Framework then project
        test-sequence-handler-psm1->>test-host-git-psm1: Hash committed archive
        test-host-git-psm1-->>test-sequence-handler-psm1: Commit and digest
    end
    test-sequence-handler-psm1->>ubuntu-update-sh: Pass archive identities
    loop Each pinned tree
        ubuntu-update-sh->>start-host-service-listener-ps1: Request committed archive
        start-host-service-listener-ps1->>test-host-git-psm1: Export commit
        test-host-git-psm1-->>start-host-service-listener-ps1: Archive bytes
        start-host-service-listener-ps1-->>ubuntu-update-sh: Compressed archive
        ubuntu-update-sh->>ubuntu-update-sh: Verify before extraction
    end
```

The [shared helper](../../automation/yuruna-retry.sh) used by
[Ubuntu](../../guest/shared/ubuntu.update.sh),
[Amazon Linux](../../guest/amazon.linux.2023/amazon.linux.2023.update.sh)
and [macOS](../../guest/macos.26/macos.26.update.sh) rejects mismatched
archives. Without an identity pair the helper streams the current
archive directly into the extractor. With a guest-channel key, the
[Windows updater](../../guest/windows.11/Update-WindowsGuest.ps1) obtains the
commit and digest from `/archive-digest` and verifies the nonce-bound HMAC.

## Pool telemetry

The pool aggregator [polls host status](../../test/extension/pool-aggregator-service/internal/hostpoll/hostpoll.go)
and [reads new event bytes](../../test/extension/pool-aggregator-service/internal/poll/events.go).
An optional [push forwarder](../../test/modules/Send-CycleEventBatch.ps1)
can also deliver events when the host has the internal authentication key.
The host files include the latest [status](../../test/modules/Test.Status.psm1)
and the event stream.
[Restoring observations](../../test/extension/pool-aggregator-service/internal/rehydrate/)
from Loki occurs at startup.

```mermaid
sequenceDiagram
    participant runtime as Runner files
    participant start-host-service-listener-ps1 as Host service
    participant send-cycle-event-batch-ps1 as Push forwarder
    participant pool-aggregator-service as Pool aggregator
    participant loki-outbox as Loki outbox
    participant loki as Loki
    pool-aggregator-service->>loki: Restore recent history
    loop Host polls
        pool-aggregator-service->>start-host-service-listener-ps1: GET /runtime/status.json
        start-host-service-listener-ps1->>runtime: Read status.json
        start-host-service-listener-ps1-->>pool-aggregator-service: Host and cycle
        pool-aggregator-service->>start-host-service-listener-ps1: Request event range
        start-host-service-listener-ps1-->>pool-aggregator-service: New event lines
        pool-aggregator-service->>loki-outbox: Queue observations
    end
    opt Push enabled
        send-cycle-event-batch-ps1->>runtime: Read cycle.events.ndjson
        send-cycle-event-batch-ps1->>pool-aggregator-service: POST /ingest
        pool-aggregator-service->>loki-outbox: Queue event lines
    end
    loki-outbox->>loki: Deliver queued lines
```

[Push](../../test/modules/Test.PoolPush.psm1) uses HTTPS pinned to the pool
CA. The [aggregator](../../test/extension/pool-aggregator-service/main.go)
uses its [local outbox](../../test/extension/pool-aggregator-service/internal/loki/outbox.go)
to retry delivery. The [cycle archive](#per-host-cycle-archive) preserves
the complete files separately.

## Cached image download

For a VM image, first check [download agent selection](#download-agent-and-shared-images).
A [container pull](#container-image-pull) uses the registry mirror, and a
[stash download](#stash-upload-and-retrieval) reads a stored upload by ID.
Neither uses the VM image catalog.

When a direct publisher download is permitted, [host downloads](../../host/modules/Yuruna.HostDownload.psm1)
can route it through Squid. This example follows an HTTPS VM image and the
[proxy CA check](../../test/modules/Test.CachingProxy.psm1).

```mermaid
sequenceDiagram
    participant yuruna-host-download-psm1 as Host downloader
    participant caching-proxy-service as Caching proxy
    participant ubuntu as Ubuntu publisher
    opt Proxy discovered
        yuruna-host-download-psm1->>caching-proxy-service: Probe listeners
        yuruna-host-download-psm1->>caching-proxy-service: Request CA proof
        caching-proxy-service-->>yuruna-host-download-psm1: Certificate and statement
        yuruna-host-download-psm1->>yuruna-host-download-psm1: Check trust
    end
    alt Trusted proxy available
        yuruna-host-download-psm1->>caching-proxy-service: Request image
        opt Cache miss
            caching-proxy-service->>ubuntu: Request image
            ubuntu-->>caching-proxy-service: Image bytes
        end
        caching-proxy-service-->>yuruna-host-download-psm1: Image bytes
    else Direct download
        yuruna-host-download-psm1->>ubuntu: Request image
        ubuntu-->>yuruna-host-download-psm1: Image bytes
    end
```

[Image acquisition](../../host/modules/Yuruna.Image.psm1) checks the published
checksum before promoting a verified Ubuntu image. In shared NAS mode,
[agent coordination](#download-agent-and-shared-images) restricts when a
host may open its own publisher connection.

## Container image pull

The [Ubuntu Kubernetes setup](../../guest/shared/ubuntu.k8s.sh) can configure
Docker and containerd to use Zot on port 5000. The [proxy seed](../../host/vmconfig/caching-proxy-service.base.user-data)
defines the registry routes and on-demand sync. The
[live sync test](../../host/vmconfig/tests/test_collector_seed.py) follows a
`registry.k8s.io/pause` pull through its architecture-specific manifest.

```mermaid
sequenceDiagram
    participant containerd as Guest containerd
    participant zot as Zot
    participant registry-k8s-io as Kubernetes registry
    containerd->>zot: Request manifest list
    opt On-demand sync
        zot->>registry-k8s-io: Fetch matching image
        registry-k8s-io-->>zot: Manifests and blobs
    end
    zot-->>containerd: Manifest list
    containerd->>zot: Request platform manifest
    zot-->>containerd: Manifest by digest
    containerd->>zot: Request blobs
    zot-->>containerd: Config and layers
```

## GitHub release asset caching

A [guest download](../../automation/yuruna-retry.sh) can receive a signed
CDN redirect for a stable release URL. The [Squid configuration and learner](../../host/vmconfig/caching-proxy-service.base.user-data)
associate that URL with the asset's cache key.

```mermaid
sequenceDiagram
    participant yuruna-retry-sh as Guest downloader
    participant squid as Squid
    participant github as GitHub
    participant release-assets as Release CDN
    participant yuruna-release-asset-learn-py as Redirect learner
    yuruna-retry-sh->>squid: Request release URL
    squid->>github: Forward uncached request
    github-->>squid: Signed redirect
    squid-->>yuruna-retry-sh: Redirect to CDN
    yuruna-retry-sh->>squid: Follow redirect
    squid->>release-assets: Fetch uncached asset
    release-assets-->>squid: Asset bytes
    squid-->>yuruna-retry-sh: Asset bytes
    yuruna-release-asset-learn-py->>squid: Read redirect log
    opt Mapping changed
        yuruna-release-asset-learn-py->>squid: Update rules and reload
    end
    opt Later cache hit
        yuruna-retry-sh->>squid: Request release URL
        squid-->>yuruna-retry-sh: Cached asset
    end
```

The learner runs every minute. Its [tests](../../host/vmconfig/tests/test_release_asset_learn.py)
cover log rotation, choosing the latest redirect per URL and leaving unrelated
URLs unmapped.

## Pool storage layout

[Lab setup](../../test/modules/Test.LabStorageSetup.psm1) separates pool
records, images and uploaded files. For NAS storage, setup appends
`<labFolder>/yuruna.pool` and `<labFolder>/yuruna.stash` to the respective
parents. The shared image directory is `<share>/yuruna.images`, outside
the lab folder. With [local SMB](../../test/modules/Test.LocalLabStorage.psm1)
all three directories live under `<labStorageRoot>/<labFolder>`.

The three directories can have different SMB accounts and servers.
The arrows below show independent writes. Each runner publishes an identity
record and can archive its completed cycles. The pool control and download agent VMs see the pool at
`/mnt/yuruna-pool`. The runner mounts it at the
[configured](../../config/template/test.config.yml.template)
`networkStorage.poolStorageMountPoint`.

```mermaid
sequenceDiagram
    participant test-pool-storage-psm1 as Runner host
    participant pool-control-service as Pool control service
    participant download-agent-service as Download agent
    participant stash-service as Stash service
    participant yuruna-pool as yuruna.pool
    participant yuruna-images as yuruna.images
    participant yuruna-stash as yuruna.stash
    test-pool-storage-psm1->>yuruna-pool: Publish host identity
    opt Replication enabled
        test-pool-storage-psm1->>yuruna-pool: Archive completed cycles
    end
    pool-control-service->>yuruna-pool: Commit pools.yml
    pool-control-service->>yuruna-pool: Record control activity
    download-agent-service->>yuruna-pool: Record agent activity
    download-agent-service->>yuruna-images: Publish verified images
    stash-service->>yuruna-stash: Persist SSH host key
    stash-service->>yuruna-stash: Store uploads and metadata
```

| Path relative to `yuruna.pool` | Producer and contents |
| --- | --- |
| `hosts/info.<hostID>.yml` | [Host identity](../../test/modules/Test.HostIdentity.psm1) publishes the host ID and hardware fingerprint. |
| `hosts/<hostID>/cycles/<cycle>/` | [Pool storage](../../test/modules/Test.PoolStorage.psm1) copies logs, events and diagnostic artifacts, then writes `.yuruna-complete`. |
| `hosts/<hostID>/services/caching-proxy-service/` | The [cache VM](../../host/vmconfig/caching-proxy-service.base.user-data) optionally replicates Loki, Prometheus and Grafana data through `/mnt/ypool-nas`. |
| `pool-configuration.git/` | [Pool administration](../../test/modules/Test.PoolAdmin.psm1) publishes `pools.yml` with membership, assignments and configured state. |
| `pool-control-service/` | [Control state](../../test/extension/pool-control-service/server/internal/state/state.go) writes `audit.jsonl` and `status.json`. The [scanner](../../test/extension/pool-control-service/server/internal/httpsrv/scan.go) writes `discovered-hosts.json`. |
| `download-agent-service/` | [Agent state](../../test/extension/download-agent-service/server/internal/state/state.go) writes `audit.<agent>.jsonl` and `status.<agent>.json` per agent. |
| `notifications/` | The optional [pool notifier](../../test/modules/Test.PoolNotifier.psm1) moves messages through `outgoing`, `sending`, `delivered` or `failed`. |

| Other storage | Contents |
| --- | --- |
| [Image storage](../../guest/ubuntu.server.26/ubuntu.server.26.download-agent-service.sh) at `/mnt/yuruna-images` | [Verified generations](#download-agent-and-shared-images) and metadata. NAS agents also share download claims under `.downloads/`. |
| [Stash storage](../../guest/ubuntu.server.26/ubuntu.server.26.stash-service.sh) at `/mnt/ystash-nas` | [Uploads](#stash-upload-and-retrieval) and metadata under `stash/<hostID>/files/`, with the SSH key under `stash/<hostID>/hostkey/`. |

The [service credential channel](06-deployment.md#service-credential-channel)
supplies the credentials for these mounts.
[Lab removal](../../test/lab/Remove-Syzygy.ps1) checks `syzygy.tag` on
lab-owned storage and preserves the shared NAS image tier.

## Lab storage discovery

The [Syzygy listener](../../test/service/Start-HostServiceListener.ps1)
reads the saved `networkStorage` settings. The
[pool aggregator](../../test/extension/pool-aggregator-service/internal/poll/poll.go)
checks the service identity and host ID before the
[caching proxy dashboard](../../test/extension/caching-proxy-service/lab_dashboard.go)
reads its latest poll.

```mermaid
sequenceDiagram
    participant pool-aggregator-service as Pool aggregator
    participant start-host-service-listener-ps1 as Syzygy listener
    participant test-config-yml as Host configuration
    participant lab-dashboard-go as Proxy dashboard
    pool-aggregator-service->>start-host-service-listener-ps1: GET /syzygy.json
    start-host-service-listener-ps1->>test-config-yml: Read storage settings
    start-host-service-listener-ps1-->>pool-aggregator-service: Identity and optional NAS
    pool-aggregator-service->>pool-aggregator-service: Validate identity
    lab-dashboard-go->>pool-aggregator-service: GET /api/v1/syzygy
    pool-aggregator-service-->>lab-dashboard-go: Latest builder status
    opt Configured and reachable
        lab-dashboard-go->>lab-dashboard-go: Display NAS settings
    end
```

The optional [`nas` object](../../test/extension/extension-sdk/pool/pool.go)
contains a parent directory and account name per recognized NAS path. The
listener strips the lab folder for pool and stash. It omits local SMB
settings, mount points, passwords and vault references. The dashboard hides
these NAS readings when the builder becomes unreachable.

## Opening the image catalog

The [lab dashboard](../../test/extension/caching-proxy-service/lab_dashboard.go)
uses the [extension directory](../../test/extension/extension-sdk/pool/pool.go)
to build its links. Follow a download agent link to see where the browser
changes servers. The same [redirect handler](../../test/extension/pool-aggregator-service/internal/routes/deeplinks.go)
serves the stash and pool control links. For the download agent, the
dashboard builds `/go/stash?host=<hostID>&area=download-agent-service`.
The host ID identifies the owner. The area selects its service.

```mermaid
sequenceDiagram
    participant browser as Operator browser
    participant lab-dashboard-go as Lab dashboard
    participant pool-aggregator-service as Pool aggregator
    participant download-agent-service as Download agent
    participant yuruna-images as Image storage
    browser->>lab-dashboard-go: GET /
    lab-dashboard-go->>pool-aggregator-service: GET /api/v1/extension-hosts
    pool-aggregator-service-->>lab-dashboard-go: Current service targets
    lab-dashboard-go-->>browser: Links for reachable services
    browser->>pool-aggregator-service: Follow agent link
    pool-aggregator-service-->>browser: HTTP 302 to agent
    browser->>download-agent-service: GET /
    download-agent-service-->>browser: Catalog page
    loop Visible page
        browser->>download-agent-service: GET /api/v1/images
        opt New scan
            download-agent-service->>yuruna-images: Read generation metadata
        end
        alt Scan complete
            download-agent-service-->>browser: Images and totals
        else Refresh pending
            download-agent-service-->>browser: Previous catalog and age
        else First scan pending
            download-agent-service-->>browser: HTTP 503 catalog-pending
        end
    end
```

If the aggregator can no longer resolve the target, it returns HTTP 404
before the browser reaches the agent. Once the page opens, the
[agent](../../test/extension/download-agent-service/server/internal/httpsrv/handlers.go)
shares one [catalog scan](../../test/extension/download-agent-service/server/internal/imagestore/refresh.go)
among concurrent requests. After three seconds it can return the last complete
catalog with `catalogPendingSeconds`. Without one it sends HTTP 503 with a
five-second retry interval. The [page](../../test/extension/download-agent-service/server/internal/httpsrv/web/assets/images.js)
polls every five seconds while visible. A successful `/healthz` answers the
separate question of whether the service responds.

## Per-host cycle archive

The [outer cycle worker](../../test/modules/Test.OuterRunner.psm1) calls
[Invoke-PoolStorageReplication](../../test/modules/Test.PoolStorage.psm1) to archive
finished local cycles. The ledger `runtime/poolstorage.state.json` stays on
the host. The completion marker lives in the destination cycle directory.

```mermaid
sequenceDiagram
    participant test-outer-runner-psm1 as Cycle worker
    participant test-pool-storage-psm1 as Pool storage
    participant poolstorage-state-json as Local ledger
    participant cycles as Local cycle folders
    participant yuruna-pool as Pool share
    test-outer-runner-psm1->>test-pool-storage-psm1: Drain pending cycles
    test-pool-storage-psm1->>poolstorage-state-json: Read archive history
    loop Pending cycle
        test-pool-storage-psm1->>cycles: Read completed cycle
        test-pool-storage-psm1->>yuruna-pool: Copy artifacts
        opt Move mode
            test-pool-storage-psm1->>yuruna-pool: Verify destination
        end
        opt Copy succeeded
            test-pool-storage-psm1->>yuruna-pool: Write completion marker
            opt Verified move
                test-pool-storage-psm1->>poolstorage-state-json: Record committed cycle
                test-pool-storage-psm1->>cycles: Delete local copy
            end
        end
    end
    test-pool-storage-psm1->>poolstorage-state-json: Save drain results
```

When a backlog exceeds one batch, `Get-PoolStorageReplicationOrder` takes a mix of
recent and oldest cycles. Copy mode retains local files. Move mode gives the
[push forwarder](#pool-telemetry) a bounded wait to finish reading and checks
free space before copying. A full share can fail the cycle. An interrupted
move can resume from the completion marker even if local deletion began.

Between cycles the [host service](../../test/service/Start-HostServiceListener.ps1)
can mount the archive on demand. It releases its own mount lease after two
idle minutes and waits five minutes before retrying a failed mount.

## Download agent and shared images

The [host image client](../../host/modules/Yuruna.DownloadAgent.psm1) checks
`/healthz` on candidates in order of preference, starting with a configured
endpoint override, then a local service VM, then pool discovery. It posts the local
file's name, size and SHA-256, when available, to
[`/api/v1/images/{hostPlatform}/{imageKey}/ensure`](../../test/extension/download-agent-service/server/internal/httpsrv/handlers.go).
A `localCurrent` match saves a transfer. Otherwise the client can request
the selected generation through `file/{generation}`. The `ensure` query
includes `arch` and `variant`. The [catalog page](#opening-the-image-catalog)
only requests a listing during its normal refresh.

```mermaid
sequenceDiagram
    participant yuruna-download-agent-psm1 as Host image client
    participant download-agent-service as Download agent
    participant yuruna-images as Image storage
    participant publisher as Publisher
    yuruna-download-agent-psm1->>download-agent-service: POST ensure
    download-agent-service->>yuruna-images: Check current generation
    opt Refresh needed
        download-agent-service-->>yuruna-download-agent-psm1: Downloading
        download-agent-service->>publisher: Request image
        publisher-->>download-agent-service: Image and metadata
        download-agent-service->>yuruna-images: Publish verified generation
        yuruna-download-agent-psm1->>download-agent-service: Poll ensure
    end
    download-agent-service-->>yuruna-download-agent-psm1: Current or available
    opt Transfer needed
        yuruna-download-agent-psm1->>download-agent-service: GET generation file
        download-agent-service->>yuruna-images: Read verified bytes
        download-agent-service-->>yuruna-download-agent-psm1: Resumable download
        yuruna-download-agent-psm1->>yuruna-download-agent-psm1: Verify SHA-256
    end
```

The [local store](../../test/extension/download-agent-service/server/internal/imagestore/store.go)
keeps generations, `.meta.json` sidecars and `current.<arch>.<variant>.json`
under `<hostPlatform>/<imageKey>/`. The [refresh path](../../test/extension/download-agent-service/server/internal/imagestore/refresh.go)
can use Squid, reuse an unchanged image or adopt a
[manual drop](../../test/extension/download-agent-service/server/internal/imagestore/manual.go).

In NAS mode the [shared store](../../test/extension/download-agent-service/server/internal/imagestore/shared_images.go)
coordinates agents under `.downloads/<acquisitionKey>/group-*/`.
This [competing download](../../test/extension/download-agent-service/server/internal/imagestore/shared_refresh.go)
shows a slow primary that still finishes first. A second host can claim the
backup slot once [the head start](06-deployment.md#shared-nas-images) expires.

```mermaid
sequenceDiagram
    participant download-agent-primary as Primary agent
    participant yuruna-images as Image storage
    participant download-agent-backup as Backup agent
    participant publisher as Publisher
    download-agent-primary->>yuruna-images: Reserve primary slot
    download-agent-primary->>publisher: Begin download
    opt Cutoff reached
        download-agent-backup->>yuruna-images: Reserve backup slot
        download-agent-backup->>publisher: Begin competing download
        download-agent-primary->>yuruna-images: Publish verified result
        download-agent-backup->>yuruna-images: Read winning generation
        download-agent-backup->>download-agent-backup: Verify peer result
        download-agent-backup->>publisher: Cancel competing stream
    end
```

## Pool control and configuration synchronization

The [pool browser](../../test/extension/pool-control-service/server/internal/httpsrv/web/assets/pools.js)
calls the [pool control service API](../../test/extension/pool-control-service/server/internal/httpsrv/handlers.go),
which dispatches [administration commands](../../test/extension/pool-control-service/server/internal/configuration/configuration.go)
to the [pool scripts](../../test/pool/). The diagram follows a local bare
repository with the [seeded read URL](../../test/lab/Register-LabHost.ps1).

```mermaid
sequenceDiagram
    participant pools-js as Pool browser
    participant pool-control-service as Pool control service
    participant test-pool-admin-psm1 as Pool scripts
    participant pool-configuration-git as pool-configuration.git
    participant caching-proxy-service as Cache VM
    participant test-pool-sync-psm1 as Runner sync
    pools-js->>pool-control-service: Request configuration change
    pool-control-service->>test-pool-admin-psm1: Run authorized operation
    test-pool-admin-psm1->>pool-configuration-git: Publish validated commit
    test-pool-admin-psm1-->>pool-control-service: Mutation result
    pool-control-service-->>pools-js: Report result
    test-pool-sync-psm1->>caching-proxy-service: Fetch configuration
    caching-proxy-service->>pool-configuration-git: Read Git objects
    caching-proxy-service-->>test-pool-sync-psm1: Repository snapshot
    test-pool-sync-psm1->>test-pool-sync-psm1: Resolve membership
```

The [pool control VM](../../guest/ubuntu.server.26/ubuntu.server.26.pool-control-service.sh)
can write the mounted repository. [Apache on the cache VM](../../host/vmconfig/caching-proxy-service.base.user-data)
serves it read-only over HTTP. [Runner sync](../../test/modules/Test.PoolSync.psm1)
uses `pool.configurationRepositoryUrl` and can retain the last good checkout when
a fetch fails.

## Pool worker join

[Setup](../../install/Invoke-YurunaSetup.ps1) uses [Syzygy discovery](../../test/modules/Test.SyzygyDiscovery.psm1)
to identify the lab and reference host. The [join helper](../../test/modules/Test.SyzygyWorker.psm1)
exchanges a fresh lab token for the internal authentication key and verifies storage of the
key in the pool worker's vault.

```mermaid
sequenceDiagram
    participant invoke-yuruna-setup-ps1 as Worker setup
    participant pool-aggregator-service as Pool aggregator
    participant grafana as Grafana
    participant convert-to-pool-worker-ps1 as Worker conversion
    participant start-syzygy-service-ps1 as Syzygy service
    participant start-host-service-ps1 as Worker host service
    participant pool-control-service as Pool control service
    invoke-yuruna-setup-ps1->>pool-aggregator-service: Discover lab services
    pool-aggregator-service-->>invoke-yuruna-setup-ps1: Hosts and endpoints
    invoke-yuruna-setup-ps1->>grafana: Read current lab token
    invoke-yuruna-setup-ps1->>pool-aggregator-service: Exchange lab token
    pool-aggregator-service-->>invoke-yuruna-setup-ps1: Internal authentication key
    invoke-yuruna-setup-ps1->>convert-to-pool-worker-ps1: Configure pool worker
    convert-to-pool-worker-ps1->>start-syzygy-service-ps1: Request lab configuration
    start-syzygy-service-ps1-->>convert-to-pool-worker-ps1: Configuration snapshot
    convert-to-pool-worker-ps1-->>invoke-yuruna-setup-ps1: Conversion result
    opt Host service enabled
        invoke-yuruna-setup-ps1->>start-host-service-ps1: Restart with settings
    end
    invoke-yuruna-setup-ps1->>grafana: Reread lab token
    invoke-yuruna-setup-ps1->>pool-control-service: Check membership
    opt Unassigned with default
        invoke-yuruna-setup-ps1->>pool-control-service: Log in
        invoke-yuruna-setup-ps1->>pool-control-service: Add host
    end
```

[Conversion](../../test/pool/ConvertTo-PoolWorker.ps1) synchronizes the lab
configuration. When enabled, the [worker listener](../../test/service/Start-HostService.ps1)
restarts with the new settings and key. Setup rereads the rotating token
before the membership request because conversion can outlast its validity.
[Membership](../../test/modules/Test.SyzygyMembership.psm1)
preserves an existing assignment, otherwise preferring the lab's advertised
pool and then the pool named `default`. With neither available, setup warns
that the host remains unassigned.

## Pool worker setup completion

[Setup](../../install/Invoke-YurunaSetup.ps1) applies optional
[automation settings](../../test/lab/Enable-TestAutomation.ps1) after joining,
then runs [Test-RunnerConfig](../../test/Test-RunnerConfig.ps1) against the joined settings.

```mermaid
sequenceDiagram
    participant operator as Operator
    participant invoke-yuruna-setup-ps1 as Worker setup
    participant enable-test-automation-ps1 as Enable-TestAutomation
    participant test-runner-config-ps1 as Test-RunnerConfig
    participant start-runner-console-ps1 as Start-RunnerConsole
    participant start-test-runner-ps1 as Start-TestRunner
    opt Automation enabled
        invoke-yuruna-setup-ps1->>enable-test-automation-ps1: Apply host settings
    end
    invoke-yuruna-setup-ps1->>test-runner-config-ps1: Validate joined host
    test-runner-config-ps1-->>invoke-yuruna-setup-ps1: Verdict and advisories
    invoke-yuruna-setup-ps1-->>operator: Report setup outcome
    opt Clean interactive handoff
        invoke-yuruna-setup-ps1-->>operator: Show runner command
        opt Operator starts runner
            operator->>start-runner-console-ps1: Launch runner
            start-runner-console-ps1->>start-test-runner-ps1: Start resident process
        end
    end
```

[Start-RunnerConsole](../../test/Start-RunnerConsole.ps1) forwards arguments to
[Start-TestRunner](../../test/Start-TestRunner.ps1) in a separate PowerShell
process. The operator controls when the first cycle begins.

## Stash upload and retrieval

The [upload page](../../test/extension/stash-service/server/internal/httpsrv/web/assets/new.js)
sends artifacts directly to the [stash HTTP service](../../test/extension/stash-service/server/internal/httpsrv/handlers.go).
The [stash page](../../test/extension/stash-service/server/internal/httpsrv/web/assets/stash.js)
reads metadata from `/api/stashes/{hostID}/{year}/{month}/{day}/{id}` and
uses the same key under `/download/` for the file. Web and SSH uploads share
the [ingestion code](../../test/extension/stash-service/server/internal/sshsrv/ingest.go).
The stash service reads the original upload independently of the proxy caches.

```mermaid
sequenceDiagram
    participant new-js as Upload page
    participant stash-js as Stash page
    participant stash-service as Stash service
    participant stash-sqlite as Local SQLite
    participant buffer as Local buffer
    participant yuruna-stash as Stash share
    new-js->>stash-service: POST /api/stashes
    stash-service->>stash-sqlite: Reserve upload ID
    alt Share online
        stash-service->>yuruna-stash: Write artifact
    else Share offline
        stash-service->>buffer: Buffer artifact
    end
    stash-service->>stash-sqlite: Complete upload record
    opt Share online
        stash-service->>yuruna-stash: Write metadata sidecar
    end
    stash-service-->>new-js: Permalink or error
    opt Buffered upload recovered
        stash-service->>buffer: Read local bytes
        stash-service->>yuruna-stash: Publish artifact and sidecar
        stash-service->>stash-sqlite: Clear buffered flag
        stash-service->>buffer: Remove local copy
    end
    stash-js->>stash-service: Request stash metadata
    alt Local upload
        stash-service->>stash-sqlite: Resolve stored path
    else Peer upload
        stash-service->>yuruna-stash: Read metadata sidecar
    end
    stash-service-->>stash-js: Stash metadata
    stash-js->>stash-service: GET download path
    alt Still buffered
        stash-service->>buffer: Read local file
    else Published
        stash-service->>yuruna-stash: Read shared file
    end
    stash-service-->>stash-js: Stream artifact bytes
```

The [store](../../test/extension/stash-service/server/internal/store/store.go)
uses `hostkey/` and `files/yyyy/mm/dd/` beneath each host's stash directory.
A peer uses the `.yuruna.meta.json` sidecar to find an upload. A buffered file
is available only through its owner until the [flush worker](../../test/extension/stash-service/server/internal/sshsrv/flush.go)
copies both files to the share. The [SQLite index](../../test/extension/stash-service/server/internal/config/config.go)
remains local to the VM.

## Host configuration edits

The [configuration page](../../test/status/config.html) uses the
[browser editor](../../test/status/yuruna.common.js) to read a registered
document through the [host service](../../test/service/Start-HostServiceListener.ps1).
For an existing document it sends the revision back with `If-Match`.
Creating a document uses `If-None-Match: *`.

```mermaid
sequenceDiagram
    participant config-html as Configuration editor
    participant start-host-service-listener-ps1 as Host service
    participant yuruna-configuration-psm1 as Document store
    participant config-current as Current version
    participant config-previous as Previous versions
    config-html->>start-host-service-listener-ps1: GET /control/config/{id}
    start-host-service-listener-ps1->>yuruna-configuration-psm1: Read document
    yuruna-configuration-psm1->>config-current: Read current bytes
    yuruna-configuration-psm1-->>start-host-service-listener-ps1: Content and revision
    start-host-service-listener-ps1-->>config-html: Redacted view and ETag
    config-html->>start-host-service-listener-ps1: POST with If-Match
    start-host-service-listener-ps1->>yuruna-configuration-psm1: Save validated changes
    yuruna-configuration-psm1->>config-current: Recheck under lock
    alt Revision changed
        yuruna-configuration-psm1-->>start-host-service-listener-ps1: Revision conflict
        start-host-service-listener-ps1-->>config-html: 409 Conflict
    else Changed document accepted
        yuruna-configuration-psm1->>config-previous: Preserve old bytes
        yuruna-configuration-psm1->>config-current: Replace current document
        yuruna-configuration-psm1-->>start-host-service-listener-ps1: New revision
        start-host-service-listener-ps1-->>config-html: Success and ETag
    end
```

The [configuration module](../../automation/Yuruna.Configuration.psm1)
owns the write lock and version history. After a conflict the editor offers
to reload the current version. See [managed host configuration](05-data-model.md#managed-host-configuration).

## Host update

The [diagnostics page](../../test/status/yuruna.common.js) submits an update
to the [host service](../../test/service/Start-HostServiceListener.ps1).
The service checks authorization, scope and controller readiness before
queuing a request in the [operation journal](../../test/modules/Test.HostOperationJournal.psm1).

```mermaid
sequenceDiagram
    participant yuruna-common-js as Diagnostics page
    participant start-host-service-listener-ps1 as Host service
    participant test-host-operation-journal-psm1 as Operation journal
    participant start-host-update-controller-ps1 as Host controller
    participant invoke-host-update-step-ps1 as Update step
    participant start-test-runner-ps1 as Resident runner
    participant host-update-state-json as Update state
    yuruna-common-js->>start-host-service-listener-ps1: POST /control/host-update
    start-host-service-listener-ps1->>test-host-operation-journal-psm1: Queue authorized update
    start-host-service-listener-ps1-->>yuruna-common-js: Request ID and stateUrl
    start-host-update-controller-ps1->>test-host-operation-journal-psm1: Claim request
    start-host-update-controller-ps1->>invoke-host-update-step-ps1: Run preflight
    start-host-update-controller-ps1->>start-test-runner-ps1: Drain active cycle
    loop Remaining phases
        start-host-update-controller-ps1->>invoke-host-update-step-ps1: Start phase
        invoke-host-update-step-ps1-->>start-host-update-controller-ps1: Return result file
        start-host-update-controller-ps1->>test-host-operation-journal-psm1: Persist phase outcome
        start-host-update-controller-ps1->>host-update-state-json: Publish progress
    end
    yuruna-common-js->>start-host-service-listener-ps1: Poll update state
    start-host-service-listener-ps1->>host-update-state-json: Read progress
    start-host-service-listener-ps1-->>yuruna-common-js: Phase and verdict
```

The [controller](../../test/lab/Start-HostUpdateController.ps1) can resume
after an interruption. It launches a [step process](../../test/lab/Invoke-HostUpdateStep.ps1)
for individual phases and writes `runtime/host-update.state.json` for the browser. The [restart scope](../../test/modules/Test.HostUpdate.psm1)
stops the runner, updates the framework and starts the listener and runner.
Full scope adds [installation and host settings](../../test/modules/Test.HostUpdateStep.psm1)
and, on Windows, a PowerShell upgrade through the
[controller shim](../../test/lab/Start-HostUpdateSupervisor.ps1).

## The stderr.log / rc sidecar contract

[Deployment logging](../../automation/Yuruna.Retry.psm1) captures both output
streams and redacts sensitive values. Each `.rc` sidecar records the last
logged tool exit code. A zero code alone cannot establish phase success.

| Producer | Directory below `.yuruna/<cloud>/` | Log and exit code |
| --- | --- | --- |
| [Resources](../../automation/Yuruna.Resource.psm1) | `resources/<resourceName>/` | `tofu.stderr.log` and `tofu.rc` |
| [Components](../../automation/Yuruna.Component.psm1) | `components/` | `docker.stderr.log` and `docker.rc` |
| [Local chart](../../automation/Yuruna.Workload.psm1) | `workloads/<context>/<installName>/` | `helm.stderr.log` and `helm.rc` |
| [Other workload](../../automation/Yuruna.Workload.psm1) | `workloads/<context>/` | `<tool>.stderr.log` and `<tool>.rc` |

[Get-SystemDiagnostic](../../automation/Get-SystemDiagnostic.ps1) scans for
`*.stderr.log`, derives the companion `.rc` path and reports the redacted
log tail. It also compares provisioning evidence with cluster state to detect
missing deployments.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.14

[Architecture](../architecture.md) | [Design overview](README.md)
