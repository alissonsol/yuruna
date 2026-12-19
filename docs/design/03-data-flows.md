# Runtime data flows
These diagrams show how Yuruna gets data for a deployment or a test and where it keeps the results.

## Deployment

The operator runs 3 commands in sequence.
This example uses the `website` project and `config/localhost/`.
The resource phase writes `resources.output.yml` in the same directory as the 3 input files.
The component phase and the workload phase read this file.

```mermaid
sequenceDiagram
    participant deploy-resource as Deploy-Resource.ps1
    participant config as Project configuration
    participant tofu as OpenTofu
    participant publish-component as Publish-Component.ps1
    participant registry as Registry
    participant deploy-workload as Deploy-Workload.ps1
    participant helm as Helm
    deploy-resource->>config: Read resources.yml
    deploy-resource->>tofu: tofu init
    deploy-resource->>tofu: tofu plan
    deploy-resource->>tofu: tofu apply
    deploy-resource->>tofu: tofu output -json
    tofu-->>deploy-resource: Resource values
    deploy-resource->>config: Write resources.output.yml
    publish-component->>config: Read components.yml
    publish-component->>config: Read resources.output.yml
    publish-component->>publish-component: docker build
    publish-component->>registry: docker push
    deploy-workload->>config: Read workloads.yml
    deploy-workload->>config: Read resources.output.yml
    deploy-workload->>helm: Install chart
    helm-->>deploy-workload: Release result
```

OpenTofu supplies the registry address.
Docker uses this address to publish the image.
The workload phase uses the selected Kubernetes context and the values for the chart.
The [tool logs](#the-stderrlog--rc-sidecar-contract) give the result of each command.

**Sources**

- `framework/automation/Deploy-Resource.ps1` and `framework/automation/Yuruna.Resource.psm1`
- `framework/automation/Publish-Component.ps1` and `framework/automation/Yuruna.Component.psm1`
- `framework/automation/Deploy-Workload.ps1` and `framework/automation/Yuruna.Workload.psm1`
- `framework/deployment/resources/localhost/registry/localhost-registry.tf`
- `yuruna-project/example/website/config/localhost/`

<a id="guest-test-cycle"></a>

## Guest cycle

`Start-TestRunner.ps1` starts the outer runner.
For each cycle, a worker starts the watchdog and the inner runner.
This example shows a virtual machine (VM) with Ubuntu on a KVM host.

```mermaid
sequenceDiagram
    participant invoke-cycle-worker as Cycle worker
    participant invoke-inner-runner as Inner runner
    participant yuruna-host as Host driver
    participant ubuntu-server-24 as Ubuntu guest
    participant test-ocr-engine as OCR engine
    participant test-status as Status module
    participant notification as Notification extension
    invoke-cycle-worker->>invoke-inner-runner: Start cycle
    invoke-inner-runner->>yuruna-host: New-YurunaVM
    invoke-inner-runner->>yuruna-host: Start-YurunaVM
    yuruna-host->>ubuntu-server-24: Start VM
    opt Screen test
        ubuntu-server-24-->>yuruna-host: Console output
        invoke-inner-runner->>yuruna-host: Get-VMScreenshot
        yuruna-host-->>invoke-inner-runner: Screenshot
        invoke-inner-runner->>test-ocr-engine: Read screen
        test-ocr-engine-->>invoke-inner-runner: Text
    end
    invoke-inner-runner->>test-status: Write step result
    opt Failure alert
        invoke-inner-runner->>notification: Send cycle.failure
    end
    invoke-inner-runner-->>invoke-cycle-worker: Exit code
```

The guest sequence uses optical character recognition (OCR) to find a prompt on the screen.
The status module writes `data/runtime/status.json`.
If `AlertArmed` is `true` and the failure count is at or above `FailuresBeforeAlert`, the runner sends a notification.

On a timeout, the runner records the VM state and the wait time.
After a shutdown request, a guest that ignores the request fails as `vm_not_stopped` with that evidence.
If an installer must stop the VM without a request, a timeout gives `provisioning_failure`.

The watchdog reads `runner.stepHeartbeat`.
If the time since the last update is more than the limit, the watchdog writes `runner.watchdog.lapsed` and stops the inner runner.
See [Cycle states](04-lifecycle-state.md) for the restart conditions.

**Sources**

- `operate/Start-TestRunner.ps1` and `framework/runner/modules/Test.OuterRunner.psm1`
- `framework/runner/modules/Invoke-CycleWorker.ps1` and `framework/runner/modules/Test.RunnerWatchdog.psm1`
- `framework/runner/modules/Invoke-InnerRunner.ps1` and `framework/runner/modules/Test.InnerRunner.psm1`
- `framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1` and `framework/runner/sequences/start.guest.ubuntu.server.24.yml`
- `framework/runner/modules/Test.SequenceHandler.psm1` and `framework/runner/modules/Test.OcrEngine.psm1`
- `framework/runner/modules/Test.Status.psm1` and `framework/runner/modules/Test.SequenceFailureState.psm1`
- `framework/runner/modules/Test.Notify.psm1` and `framework/runner/extension/notification/default.psm1`

## Pool status and events

The pool aggregator reads the status of each host.
The cycle directory in the status gives the location of the event file.
The host can also send events directly to the aggregator.

```mermaid
sequenceDiagram
    participant test-pool-push as Event forwarder
    participant start-host-service-listener as Host service
    participant pool-aggregator-service as Pool aggregator
    participant loki as Loki
    pool-aggregator-service->>start-host-service-listener: GET /runtime/status.json
    start-host-service-listener-->>pool-aggregator-service: Status and cycle directory
    opt Available cycle log
        pool-aggregator-service->>start-host-service-listener: Read cycle.events.ndjson
        start-host-service-listener-->>pool-aggregator-service: Cycle events
        pool-aggregator-service->>loki: Send new events
    end
    opt Event push
        test-pool-push->>pool-aggregator-service: POST /ingest
        pool-aggregator-service->>loki: Send events
    end
```

If the host cannot send the events, the aggregator can get them from the host service.

**Sources**

- `framework/runner/modules/Test.PoolPush.psm1` and `operate/service/Start-HostServiceListener.ps1`
- `framework/runner/extension/pool-aggregator-service/main.go`
- `framework/runner/extension/pool-aggregator-service/internal/hostpoll/hostpoll.go`
- `framework/runner/extension/pool-aggregator-service/internal/poll/events.go`
- `framework/runner/extension/pool-aggregator-service/internal/routes/ingest.go`

## Guest scripts

The guest uses `fetch-and-execute.sh` to get a script.
With IPv4 and no `EXEC_BASE_URL` override, the guest tries the host service first.
If the host is not available, the guest can use the Git mirror on the cache VM.

```mermaid
sequenceDiagram
    participant fetch-and-execute as Guest
    participant start-host-service-listener as Host service
    participant git-mirror as Git mirror
    participant github as GitHub
    fetch-and-execute->>start-host-service-listener: GET /livecheck
    alt Host available
        fetch-and-execute->>start-host-service-listener: Script request
        start-host-service-listener-->>fetch-and-execute: Local copy
    else No host response
        opt Mirror probe
            fetch-and-execute->>git-mirror: GET /git-mirror/status.json
        end
        alt Mirror selected
            fetch-and-execute->>git-mirror: GET /git-raw/...
            git-mirror-->>fetch-and-execute: Script at commit
        else GitHub selected
            fetch-and-execute->>github: Script request
            github-->>fetch-and-execute: Script
        end
    end
```

The guest can select the mirror only for a commit ID with 40 hexadecimal digits.
If the guest selects GitHub, it uses the Contents API with a token or a raw URL without a token.

**Sources**

- `framework/automation/fetch-and-execute.sh` and `framework/automation/yuruna-host-locate.sh`
- `operate/service/Start-HostServiceListener.ps1` and `framework/host/vmconfig/caching-proxy-service.base.user-data`
- `framework/runner/extension/caching-proxy-service/gitmirror.go`
- `framework/runner/extension/caching-proxy-service/gitmirror_stream.go`

## Package cache

If the operator selects the caching proxy, the Ubuntu guest sets the proxy address for APT.
Squid can use a copy of the package from the cache for subsequent requests.

```mermaid
sequenceDiagram
    participant apt as APT
    participant squid as Squid
    participant ubuntu as Ubuntu repository
    apt->>squid: Package request
    alt Cache hit
        squid-->>apt: Package from cache
    else Cache miss
        squid->>ubuntu: Package request
        ubuntu-->>squid: Package
        opt Cacheable package
            squid->>squid: Save copy
        end
        squid-->>apt: Package
    end
```

**Sources**

- `framework/host/vmconfig/ubuntu.server.base.user-data`
- `framework/host/vmconfig/caching-proxy-service.base.user-data`

## Guest images

With a download agent, the host sends the image ID and data about its local copy.
The agent uses the host platform and the image key to find the image directory.
A pointer file identifies the version for the processor and the image variant.

```mermaid
sequenceDiagram
    participant yuruna-download-agent as Host
    participant download-agent-service as Download agent
    participant yuruna-images as Image storage
    yuruna-download-agent->>download-agent-service: POST .../ensure
    download-agent-service->>yuruna-images: Read pointer and metadata
    alt Same image
        download-agent-service-->>yuruna-download-agent: localCurrent
    else Transfer necessary
        download-agent-service-->>yuruna-download-agent: File URL and SHA-256
        yuruna-download-agent->>download-agent-service: GET fileUrl
        download-agent-service->>yuruna-images: Read image
        yuruna-images-->>download-agent-service: Image data
        download-agent-service-->>yuruna-download-agent: Image data
        yuruna-download-agent->>yuruna-download-agent: Compare SHA-256 values
    end
```

The host sends `POST /api/v1/images/<hostPlatform>/<imageKey>/ensure`.
While the agent sends `downloading`, the host sends the request again up to the time limit.
If the agent sends `localCurrent` with a value of `true`, no transfer is necessary.
If the SHA-256 values are different, the host gives the error `source_integrity`.

**Sources**

- `framework/host/modules/Yuruna.DownloadAgent.psm1`
- `framework/runner/extension/download-agent-service/server/internal/httpsrv/handlers.go`
- `framework/runner/extension/download-agent-service/server/internal/imagestore/refresh.go`
- `framework/runner/extension/download-agent-service/server/internal/imagestore/store.go`

## Stash files

The stash service gives each upload an ID.
This example shows an upload through the web interface with the share available.
Each service on the share can read the file.
The service that receives the download request uses the host ID to select the record.

```mermaid
sequenceDiagram
    participant browser as Browser
    participant stash-service as Stash service
    participant stash-sqlite as Local index
    participant yuruna-stash as Stash share
    browser->>stash-service: POST /api/stashes
    stash-service->>stash-sqlite: Write pending ID
    stash-service->>yuruna-stash: Write file
    stash-service->>stash-sqlite: Write final record
    stash-service->>yuruna-stash: Write metadata
    stash-service-->>browser: Stash ID
    browser->>stash-service: GET /api/stashes
    stash-service-->>browser: Available files
    browser->>stash-service: GET /download/...
    alt Local file owner
        stash-service->>stash-sqlite: Find file path
        stash-sqlite-->>stash-service: Local record
    else Different file owner
        stash-service->>yuruna-stash: Read metadata
        yuruna-stash-->>stash-service: File metadata
    end
    stash-service->>yuruna-stash: Read file
    yuruna-stash-->>stash-service: File data
    stash-service-->>browser: File or ZIP archive
```

The download path is `/download/<hostID>/<year>/<month>/<day>/<id>`.
For a local record, the service compares the date in the path with the UTC date of the upload.
If the share is not available, the service can keep new files in a local buffer.
When the share is available again, the service moves the files to the share.

**Sources**

- `framework/runner/extension/stash-service/server/internal/httpsrv/handlers.go`
- `framework/runner/extension/stash-service/server/internal/sshsrv/ingest.go`
- `framework/runner/extension/stash-service/server/internal/sshsrv/sshsrv.go`
- `framework/runner/extension/stash-service/server/internal/sshsrv/flush.go`
- `framework/runner/extension/stash-service/server/internal/store/store.go`

## Pool storage

The service VMs use different mount points for the 3 directories.
For example, the download agent writes its status to `/mnt/yuruna-pool` and its images to `/mnt/yuruna-images`.
The arrows show the data that each system writes when the shares are available.

```mermaid
flowchart LR
    hosts[Pool hosts] -->|Identity and cycles| yuruna-pool[yuruna.pool]
    download-agent-service[Download agent] -->|Audit and status| yuruna-pool
    download-agent-service -->|Images and metadata| yuruna-images[yuruna.images]
    pool-control-service[Pool control] -->|Configuration and status| yuruna-pool
    stash-service[Stash service] -->|Files and metadata| yuruna-stash[yuruna.stash]
```

| Directory | Relative path | Contents |
| --- | --- | --- |
| `yuruna.pool` | `hosts/info.<hostID>.yml` | Host ID, host name and platform |
| `yuruna.pool` | `hosts/<hostID>/cycles/<cycle>/` | Cycle logs and results. The host writes `.yuruna-complete` after the copy. |
| `yuruna.pool` | `hosts/<hostID>/services/caching-proxy-service/` | Backups for Loki, Prometheus and Grafana |
| `yuruna.pool` | `download-agent-service/` | `audit.<agent>.jsonl` and `status.<agent>.json` for each agent |
| `yuruna.pool` | `pool-control-service/` | `audit.jsonl` and `status.json` for changes to the pool |
| `yuruna.pool` | `pool-configuration.git/` | Git repository for `pools.yml` |
| `yuruna.images` | `<hostPlatform>/<imageKey>/` | Image files, `<generation>.meta.json` and `current.<arch>.<variant>.json` |
| `yuruna.stash` | `stash/<hostID>/files/<year>/<month>/<day>/` | File or `<id>.yuruna.archive.zip` and `<id>.yuruna.meta.json` |

The stash VM usually mounts the share at `/mnt/ystash-nas`.
It keeps the index in `/var/lib/stash-service/metadata/stash.sqlite` and the buffer in `/var/lib/stash-service/buffer/`.

**Sources**

- `framework/runner/modules/Test.LabStorageSetup.psm1` and `framework/runner/modules/Test.LocalLabStorage.psm1`
- `framework/runner/modules/Test.HostIdentity.psm1` and `framework/runner/modules/Test.PoolStorage.psm1`
- `framework/host/vmconfig/caching-proxy-service.base.user-data`
- `framework/guest/ubuntu.server.26/ubuntu.server.26.download-agent-service.sh`
- `framework/runner/extension/download-agent-service/server/internal/state/state.go`
- `framework/runner/extension/download-agent-service/server/internal/config/config.go`
- `framework/runner/extension/download-agent-service/server/internal/imagestore/store.go`
- `framework/guest/ubuntu.server.26/ubuntu.server.26.pool-control-service.sh`
- `framework/runner/extension/pool-control-service/server/internal/state/state.go`
- `framework/guest/ubuntu.server.26/ubuntu.server.26.stash-service.sh`
- `framework/runner/extension/stash-service/server/main.go`
- `framework/runner/extension/stash-service/server/internal/config/config.go`
- `framework/runner/extension/stash-service/server/internal/store/store.go`

## The stderr.log / rc sidecar contract

Each deployment phase writes tool output to a `*.stderr.log` file.
A sidecar is a file in the same directory with related data.
The `*.rc` sidecar gives the last exit code that the phase recorded for the tool.

| Module | Directory in `.yuruna/<cloud>/` | Output | Exit code |
| --- | --- | --- | --- |
| `Yuruna.Resource.psm1` | `resources/<resourceName>/` | `tofu.stderr.log` | `tofu.rc` |
| `Yuruna.Component.psm1` | `components/` | `docker.stderr.log` | `docker.rc` |
| `Yuruna.Workload.psm1` for a local chart | `workloads/<context>/<installName>/` | `helm.stderr.log` | `helm.rc` |
| `Yuruna.Workload.psm1` for a tool command | `workloads/<context>/` | `<tool>.stderr.log` | `<tool>.rc` |

`Get-SystemDiagnostic.ps1` finds each log and reads the related exit code if the sidecar is available.
Before it shows the last part of the log, the script removes the secret values that it identifies.
An exit code of `0` for one command does not show that the deployment is complete.

**Sources**

- `framework/automation/Yuruna.Resource.psm1` and `framework/automation/Yuruna.Component.psm1`
- `framework/automation/Yuruna.Workload.psm1` and `framework/automation/Yuruna.Retry.psm1`
- `framework/automation/Get-SystemDiagnostic.ps1`

---

[Architecture](../architecture.md) · [Design overview](README.md)
