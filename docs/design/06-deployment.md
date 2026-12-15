# Deployment topology

Locate the runner, service VMs, storage and Kubernetes endpoints that participate in a deployment.

| Network question | Views |
| --- | --- |
| Which host answers? | [Runner and guest](#runner-and-guest-endpoints) / [Syzygy](#syzygy-discovery-and-services) / [Forwarded ports](#provider-networking) |
| How does a file reach a VM? | [Downloads and stash](#cache-image-and-stash-endpoints) / [Git mirror](#git-mirror-source-endpoints) / [Cache processes](#cache-vm-processes) |
| Where does the lab keep data? | [SMB mounts](#storage-nodes) / [Shared images](#shared-nas-images) / [Credentials](#service-credential-channel) |
| How does the operator reach a service? | [Lab dashboard](#lab-dashboard-and-service-links) / [Pool coordination](#pool-coordination-endpoints) / [Monitoring](#operator-and-monitoring-connections) / [Netconsole](#deep-diagnostics-netconsole) |
| Where does the website run? | [Local](#local-deployment-target) / [AWS](#aws-deployment-target) / [Azure](#azure-deployment-target) |

Each outline represents a machine, an endpoint or a group of peers.
Arrows run from caller to destination. Dashed paths depend on configuration
or a fallback. Ports are [defaults](../../config/template/test.config.yml.template)
at the destination. For forwarded ports, see [Provider networking](#provider-networking).
See [Architecture](../architecture.md) for the deployment model and
[Data flows](03-data-flows.md) for request order.

## Runner and guest endpoints

A [runner](../../test/Start-TestRunner.ps1) and its host service share the
hypervisor host. Repeat this view for each pool worker. One [provider](../../host/Yuruna.Host.Contract.psm1) controls the local VMs.
The [host service](../../test/service/Start-HostService.ps1) shares one
[HTTP listener](../../test/service/Start-HostServiceListener.ps1) among the
dashboard, control routes and guest bootstrap.

```mermaid
flowchart TB
    subgraph operator-host["Operator host"]
    end
    subgraph hypervisor-host["Hypervisor host"]
        start-test-runner-ps1["Test runner"]
        yuruna-host-psm1["Hyper-V, KVM, UTM"]
        start-host-service-ps1["Host service"]
        start-host-update-controller-ps1["Host controller"]
    end
    subgraph workload-guest["Workload guest"]
    end
    operator-host -->|HTTP dashboard 8080| start-host-service-ps1
    start-test-runner-ps1 -->|Local calls| yuruna-host-psm1
    yuruna-host-psm1 -->|Power and console| workload-guest
    workload-guest -->|HTTP scripts, uploads 8080| start-host-service-ps1
    %% Optional SSH transport and host updates
    start-test-runner-ps1 -.->|SSH 22| workload-guest
    start-host-service-ps1 -.->|Local update journal| start-host-update-controller-ps1
    start-host-update-controller-ps1 -.->|Restart| start-test-runner-ps1
```

[Guests](../../automation/fetch-and-execute.sh) fetch scripts under
`/yuruna-repo/` and return evidence to their own host. The provider can
type into the console and capture the screen even before
[SSH](../../test/modules/Test.Ssh.psm1) is available. SSH can also carry
the [browser tunnel](../../test/modules/Test.WebSession.psm1).

The [host controller](../../test/lab/Start-HostUpdateController.ps1)
runs independently so it can stop and restart the runner during an update.
[Registration](../../test/modules/Test.HostUpdate.psm1) uses a
[systemd unit](../../host/ubuntu.kvm/host-controller/yuruna-host-controller.service)
on Ubuntu, a [scheduled task](../../host/windows.hyper-v/host-controller/yuruna-host-controller.task.xml)
on Windows and a desktop session on macOS. The
[framework](../../test/service/Start-FrameworkMcpServer.ps1) and
[workload](../../test/service/Start-WorkloadMcpServer.ps1) MCP servers use
standard input and output without an extra network listener.

## Syzygy discovery and services

[Start-Syzygy.ps1](../../test/lab/Start-Syzygy.ps1) builds the shared lab
on a hypervisor host called the builder. It runs four service VMs.
The [Syzygy service](../../test/service/Start-SyzygyService.ps1)
runs on the builder itself. It uses the restricted `Syzygy` role of the
[host listener](../../test/service/Start-HostServiceListener.ps1) on **8081**.
A worker discovers this address through the cache VM. The builder can supply
identity, configuration and source with no runner listening on **8080**.
The four VM outlines below all belong to this builder.

```mermaid
flowchart TB
    subgraph worker-host["Worker host"]
    end
    subgraph syzygy-host["Syzygy host"]
        start-syzygy-service-ps1["Syzygy service"]
        subgraph caching-proxy-service["Cache VM"]
        end
        subgraph stash-service["Stash VM"]
        end
        subgraph pool-control-service["Pool control VM"]
        end
        subgraph download-agent-service["Download agent VM"]
        end
    end
    worker-host -->|HTTPS discovery 9400| caching-proxy-service
    worker-host -->|HTTP settings 8081| start-syzygy-service-ps1
    worker-host -->|HTTP membership 80| pool-control-service
    caching-proxy-service -->|HTTP identity 8081| start-syzygy-service-ps1
    stash-service -->|HTTP source 8081| start-syzygy-service-ps1
    pool-control-service -->|HTTP source 8081| start-syzygy-service-ps1
    download-agent-service -->|HTTP source 8081| start-syzygy-service-ps1
    %% Optional discovery fallback, identity check and token retrieval
    worker-host -.->|HTTP discovery 9400| caching-proxy-service
    worker-host -.->|HTTP identity 9310| caching-proxy-service
    worker-host -.->|HTTP Grafana 3000| caching-proxy-service
```

- Startup checks storage and prepares the pool configuration repository.
  The [caching proxy](../../test/service/Start-CacheVM.ps1) must start first.
  Syzygy then calls the [stash](../../test/service/Start-StashVM.ps1),
  [pool control](../../test/service/Start-PoolControlVM.ps1) and
  [download agent](../../test/service/Start-DownloadAgentVM.ps1) scripts
  in order. Each uses the [extension VM launcher](../../test/service/Start-ExtensionService.ps1).
  A failure in one extension still allows startup of the others. The
  agent needs image storage.
- A service can answer HTTP before its share is mounted. The
  [storage check](../../test/modules/Test.LabStorageSetup.psm1) inspects
  guest mounts over SSH. The stash service owns its SSH port, so setup
  checks that mount over HTTP and can use the UTM guest agent on macOS.
  A missing or unverified mount fails the storage check.
- The [aggregator](../../test/extension/pool-aggregator-service/internal/poll/poll.go)
  polls the builder's `/syzygy.json` separately from runner status.
  [Discovery](../../test/modules/Test.SyzygyDiscovery.psm1) matches the
  builder in `/api/v1/syzygy` to the cache identity. If NAT hides port
  9310, one live cache identity in `/api/v1/extension-hosts` can identify
  the builder.
- Syzygy waits up to five minutes for discovery to confirm the builder,
  the pool control service, the other services that started, and the lab
  token. Only then does it display the dashboard address.
- Workers [read settings](../../test/modules/Test.HostConfigSync.psm1)
  from the builder, including `/control/test-config`. They can obtain the
  lab token through Grafana and [join the pool](../../test/modules/Test.SyzygyMembership.psm1)
  through the pool control service.

### Lab dashboard and service links

The operator opens the cache VM on port 80. [Apache](../../host/vmconfig/caching-proxy-service.base.user-data)
forwards the root request to the [lab dashboard](../../test/extension/caching-proxy-service/lab_dashboard.go)
on port 9310. That page looks up Grafana dashboards and registered services.
One outline groups the stash, pool control and download agent VMs because
the [pool aggregator](../../test/extension/pool-aggregator-service/internal/routes/deeplinks.go)
resolves their addresses in the same way.

```mermaid
flowchart TB
    subgraph operator-host["Operator host"]
    end
    subgraph caching-proxy-service["Cache VM"]
        apache["Apache"]
        lab-dashboard-go["Lab dashboard"]
        pool-aggregator-service["Pool aggregator"]
        grafana["Grafana"]
    end
    subgraph extension-service-vms["Extension VMs"]
    end
    operator-host -->|HTTP dashboard 80| apache
    apache -->|HTTP landing 9310| lab-dashboard-go
    lab-dashboard-go -->|Services and storage 9400| pool-aggregator-service
    lab-dashboard-go -->|Dashboard search 3000| grafana
    %% Optional service navigation
    operator-host -.->|HTTP redirect request 9400| pool-aggregator-service
    operator-host -.->|HTTP service page 80| extension-service-vms
```

The dashboard builds HTTP links using the hostname the browser used and
the configured aggregator port. When the operator follows a link,
`/go/stash` takes a host and service area and redirects the browser to
the current service address.
The browser requests the page and its API directly from that VM. The
[image catalog trace](03-data-flows.md#opening-the-image-catalog) separates
these requests from the [storage summary](03-data-flows.md#lab-storage-discovery)
that the dashboard reads from the aggregator.

## Cache, image, and stash endpoints

[Host downloads](../../host/modules/Yuruna.HostDownload.psm1) and
[guest setup](../../guest/shared/ubuntu.k8s.sh) can share the
[cache VM](../../host/vmconfig/caching-proxy-service.base.user-data).
The [image client](../../host/modules/Yuruna.DownloadAgent.psm1) requests VM
media from the agent at `/api/v1/images/{hostPlatform}/{imageKey}`. Publishers
group the upstream package, image and registry servers.

```mermaid
flowchart LR
    subgraph hypervisor-host["Hypervisor host"]
    end
    subgraph workload-guest["Workload guest"]
    end
    subgraph download-agent-service["Download agent VM"]
    end
    subgraph caching-proxy-service["Cache VM"]
        squid["Squid"]
        zot["Zot"]
    end
    subgraph publisher-origins["Publishers"]
    end
    hypervisor-host -->|HTTP media 80| download-agent-service
    hypervisor-host -->|Proxy 3128/3129| squid
    workload-guest -->|Proxy 3128/3129| squid
    workload-guest -->|OCI pulls 5000| zot
    squid -->|Fetch artifacts| publisher-origins
    zot -->|Fetch images| publisher-origins
    download-agent-service -->|HTTPS freshness checks| publisher-origins
    %% Optional proxy and permitted direct downloads
    download-agent-service -.->|Proxy 3128/3129| squid
    download-agent-service -.->|Direct download| publisher-origins
    hypervisor-host -.->|Direct download| publisher-origins
```

Squid accepts HTTP and CONNECT on 3128. HTTPS interception on 3129
requires trust in the cache CA. The [guest helper](../../automation/yuruna-retry.sh)
can fetch that CA through the host. The [agent](../../test/extension/download-agent-service/server/internal/imagestore/refresh.go)
checks publisher metadata and checksums directly so cached bytes cannot
answer their own freshness check. The [image policy](../../host/modules/Yuruna.Image.psm1)
permits service bootstrap and local fallback. Ordinary requests for
supported media in shared NAS mode go through the agent.

The [stash service](../../test/extension/stash-service/server/main.go)
has separate upload and browser listeners. The
[host resolver](../../test/extension/stash-service/default.psm1) checks
`/healthz` on the HTTP listener. The [stash VM](../../host/vmconfig/stash-service.base.user-data)
keeps its SQLite index and offline buffer locally.

```mermaid
flowchart LR
    subgraph operator-host["Operator host"]
    end
    subgraph hypervisor-host["Hypervisor host"]
    end
    subgraph stash-service["Stash VM"]
        stash-service-server["Stash service"]
    end
    subgraph network-storage["SMB server"]
        yuruna-stash["yuruna.stash"]
    end
    operator-host -->|SCP/SFTP 22| stash-service-server
    operator-host -->|HTTP files 80| stash-service-server
    hypervisor-host -->|HTTP health 80| stash-service-server
    stash-service-server -->|SMB files, metadata| yuruna-stash
```

### Provider networking

Use the VM address on a bridged or external network. Under shared NAT,
peers use the hypervisor address and the published port. For example, the
download agent serves its page and API on guest port 80. The forwarded
address uses the builder on port 8082.

| Service | Host port | Guest port |
| --- | --- | --- |
| [Cache](../../test/service/Start-CacheVM.ps1) | 80, 3000, 9302, 9400, 3128, 3129 | [Same ports](../../test/modules/Test.VMUtility.psm1), with configurable proxy ports |
| Cache SSH | 8022 | 22 |
| [Stash uploads](../../test/service/Invoke-StashService.ps1) | 2222 | 22 |
| [Pool control service](../../test/service/Invoke-PoolControlService.ps1) | 8091 | 80 |
| [Download agent](../../test/service/Invoke-DownloadAgentService.ps1) | 8082 | 80 |

These [cache forwarding rules](../../test/modules/Test.VMUtility.psm1)
omit Zot on 5000 and the management API on 9310. The stash rule publishes
the SSH upload port only. Dashboard access alone gives no assurance that
a peer can reach every VM listener.

[Hyper-V](../../host/windows.hyper-v/modules/Yuruna.Host.psm1) uses Windows
forwarding or `netsh portproxy`. [KVM](../../host/ubuntu.kvm/modules/Yuruna.Host.psm1)
uses `systemd-socket-proxyd`. [UTM](../../host/macos.utm/modules/Yuruna.Host.psm1)
can launch a [forwarder](../../host/macos.utm/Start-ProxyForwarderWorker.ps1).
Forwarding can hide individual client addresses from Squid, which affects
pool discovery even when dashboard requests succeed.

## Git mirror source endpoints

[Source selection](../../test/modules/Test.SourceSelection.psm1) and the
[host Git client](../../test/modules/Test.HostGit.psm1) pin a revision.
A workload guest can use its [host's archives](../../test/service/Start-HostServiceListener.ps1)
at `/yuruna-archive.tar.gz` and `/yuruna-project-archive.tar.gz`.
The [pool control service](../../host/vmconfig/pool-control-service.base.user-data),
[stash](../../host/vmconfig/stash-service.base.user-data) and
[download agent](../../host/vmconfig/download-agent-service.base.user-data)
seeds share a different first choice, the builder on 8081. One outline
groups those three VMs.

```mermaid
flowchart TB
    subgraph workload-guest["Workload guest"]
    end
    subgraph hypervisor-host["Runner host"]
    end
    subgraph extension-service-vms["Extension VMs"]
    end
    subgraph syzygy-host["Syzygy host"]
    end
    subgraph caching-proxy-service["Cache VM"]
        git-mirror-reader["Git mirror"]
    end
    subgraph github["GitHub"]
    end
    workload-guest -->|HTTP source 8080| hypervisor-host
    extension-service-vms -->|HTTP source 8081| syzygy-host
    %% Optional mirror and direct origin paths
    hypervisor-host -.->|HTTP resolve 80| git-mirror-reader
    hypervisor-host -.->|HTTPS origin| github
    workload-guest -.->|HTTP source 80| git-mirror-reader
    workload-guest -.->|HTTPS source| github
    extension-service-vms -.->|HTTP Git 80| git-mirror-reader
    extension-service-vms -.->|HTTPS clone| github
    caching-proxy-service -.->|HTTPS mirror refresh| github
```

With verification keys enrolled, `repositories.mirror.mode` chooses the
order. `prefer` tries the mirror first, `fallback` tries the origin first
and `off` uses only the origin. The host verifies the signed response from
`/git-mirror/v1/resolve`. A retained pin can cover an outage for up to
`mirrorOnlyMaxAgeSeconds`.

A [worker](../../test/extension/caching-proxy-service/gitmirror_git.go)
refreshes the mirror from GitHub. [Apache](../../host/vmconfig/caching-proxy-service.base.user-data)
serves read-only Git and raw files under `/git/` and `/git-raw/`.
The [script fetcher](../../automation/fetch-and-execute.sh) and
[archive helper](../../automation/yuruna-retry.sh) can use these paths
when a host archive is unavailable.

## Pool coordination endpoints

The [aggregator](../../test/extension/pool-aggregator-service/main.go)
on the cache VM receives [runner events](../../test/modules/Test.PoolPush.psm1)
and independently [polls host status](../../test/extension/pool-aggregator-service/internal/hostpoll/hostpoll.go).
The diagram groups the
[stash service](../../test/extension/stash-service/server/main.go) and the
[download agent](../../test/extension/download-agent-service/server/main.go)
because they register through the same listener.

```mermaid
flowchart TB
    subgraph workload-guest["Workload guest"]
    end
    subgraph hypervisor-host["Runner host"]
    end
    subgraph caching-proxy-service["Cache VM"]
        pool-aggregator-service["Pool aggregator"]
    end
    subgraph pool-control-service["Pool control VM"]
    end
    subgraph registered-services["Stash and agent"]
    end
    %% Optional event push
    hypervisor-host -.->|HTTPS events 9400| pool-aggregator-service
    pool-aggregator-service -->|HTTP status 8080| hypervisor-host
    pool-control-service -->|HTTPS pool 9400| pool-aggregator-service
    %% Optional registration and address recovery
    registered-services -.->|HTTPS presence 9400| pool-aggregator-service
    workload-guest -.->|HTTP lookup 9400| pool-aggregator-service
```

With a certificate, port 9400 accepts both HTTP and HTTPS. Event ingest
at `/ingest` uses HTTPS with a pinned CA and bearer token. A
[guest locating its host](../../automation/yuruna-host-locate.sh)
can query `/api/v1/host-address` and `/api/v1/pool-status`.

### Operator and monitoring connections

The [pool control service](../../test/extension/pool-control-service/server/internal/hostctl/hostctl.go)
contacts selected hosts directly. The operator can [follow a service link](#lab-dashboard-and-service-links)
or open Grafana on the cache VM. The pool control page and the runner's
own control routes live on different machines.

```mermaid
flowchart TB
    subgraph operator-host["Operator host"]
    end
    subgraph hypervisor-host["Runner host"]
    end
    subgraph caching-proxy-service["Cache VM"]
        pool-aggregator-service["Pool aggregator"]
    end
    subgraph pool-control-service["Pool control VM"]
    end
    operator-host -->|HTTP Grafana 3000| caching-proxy-service
    operator-host -->|HTTP host links 9400| pool-aggregator-service
    operator-host -->|HTTP controls 80| pool-control-service
    hypervisor-host -->|HTTP Git 80| caching-proxy-service
    pool-control-service -->|HTTP controls 8080| hypervisor-host
    %% Optional maintenance and metrics
    pool-control-service -.->|Signed operations 8080| hypervisor-host
    caching-proxy-service -.->|HTTP metrics 9182/8080| hypervisor-host
```

- The [configuration client](../../test/modules/Test.PoolSync.psm1) reads
  `/pool-configuration.git` on port 80. This repository holds lab settings.
  The source mirror serves framework and project revisions separately.
- [Repair](../../test/extension/pool-control-service/server/internal/httpsrv/hostrepair.go)
  and [update](../../test/extension/pool-control-service/server/internal/httpsrv/hostupdate.go)
  require separate authorization. Monitoring can scrape the
  [Windows exporter](../../test/modules/Test.HostMetricsExporter.psm1) on
  9182 or [host memory metrics](../../test/modules/Test.HostMemoryMetrics.psm1)
  on 8080 for Ubuntu and macOS.

## Storage nodes

[Lab setup](../../test/modules/Test.LabStorageSetup.psm1) supports a NAS or
[local SMB storage](../../test/modules/Test.LocalLabStorage.psm1) on the
builder. The SMB outline groups independent shares that can reside on
different servers. This view follows pool records and installation media.
The [stash VM](#cache-image-and-stash-endpoints) mounts its own share.
See the [storage layout](03-data-flows.md#pool-storage-layout) for file names.

```mermaid
flowchart LR
    subgraph hypervisor-host["Runner host"]
    end
    subgraph caching-proxy-service["Cache VM"]
    end
    subgraph pool-control-service["Pool control VM"]
    end
    subgraph download-agent-service["Download agent VM"]
    end
    subgraph network-storage["SMB storage"]
        yuruna-pool["yuruna.pool"]
        yuruna-images["yuruna.images"]
    end
    hypervisor-host -->|SMB identity, cycles| yuruna-pool
    caching-proxy-service -->|SMB configuration, archives| yuruna-pool
    pool-control-service -->|SMB configuration, audit| yuruna-pool
    download-agent-service -->|SMB status, audit| yuruna-pool
    download-agent-service -->|SMB verified media| yuruna-images
```

[Storage setup](../../test/modules/Test.LabStorageSetup.psm1) puts
`yuruna.pool` and `yuruna.stash` under the lab folder. With local storage,
the builder keeps all three directories under `<labStorageRoot>/<labFolder>/`.
On a NAS, `yuruna.images` sits directly under the share root.

| Client | Storage boundary |
| --- | --- |
| [Runner](../../test/modules/Test.PoolStorage.psm1) | The pool holds `hosts/info.<hostID>.yml` and `hosts/<hostID>/cycles/`. With `moveLogsToPoolStorage`, the host verifies the copy before removing local logs. |
| [Cache](../../host/vmconfig/caching-proxy-service.base.user-data) | The pool mount at `/mnt/ypool-nas` supplies the bare `pool-configuration.git` repository and archives. |
| [Pool control service](../../guest/ubuntu.server.26/ubuntu.server.26.pool-control-service.sh) | `/mnt/yuruna-pool` holds the configuration repository and `pool-control-service/` state. |
| [Agent](../../guest/ubuntu.server.26/ubuntu.server.26.download-agent-service.sh) | Status and audit files stay in `/mnt/yuruna-pool/download-agent-service/`. Image bytes live under `/mnt/yuruna-images`. |
| [Stash](../../guest/ubuntu.server.26/ubuntu.server.26.stash-service.sh) | Uploaded files and metadata use `/mnt/ystash-nas` independently of pool logs and installation media. |

### Shared NAS images

Two labs with distinct `labFolder` values and the same image share can
reuse an image while keeping pool and stash data separate. The [shared store](../../test/extension/download-agent-service/server/internal/imagestore/shared_images.go)
coordinates [refresh workers](../../test/extension/download-agent-service/server/internal/imagestore/shared_refresh.go)
by writing claims alongside the image store. The agents can run on
different hypervisors.

```mermaid
flowchart LR
    subgraph download-agent-service-a["Lab A agent"]
    end
    subgraph download-agent-service-b["Lab B agent"]
    end
    subgraph network-storage["Shared NAS"]
        yuruna-images["yuruna.images"]
    end
    download-agent-service-a -->|SMB claims, images| yuruna-images
    download-agent-service-b -->|SMB claims, images| yuruna-images
```

The first agent reserves the download. If it still has no result after
[`networkStorage.downloadHeadStartSeconds`](../../config/template/test.config.yml.template)
(default 10,800 seconds), one other host can claim a backup attempt.
See the [competing downloads](03-data-flows.md#download-agent-and-shared-images)
for the handoff.

<a id="caching-proxy-vm-processes"></a>

## Cache VM processes

The [VM seed](../../host/vmconfig/caching-proxy-service.base.user-data)
places the proxy, registry, management and monitoring services on one VM.
This view groups the two caches and the two Grafana data sources. The
[management API](../../test/extension/caching-proxy-service/main.go)
reads the [parser](../../test/extension/caching-proxy-parser-service/caching-proxy-parser-service.service)
and Zot. The [aggregator](../../test/extension/pool-aggregator-service/main.go)
publishes metrics and forwards events.

```mermaid
flowchart LR
    subgraph caching-proxy-service["Cache VM"]
        squid-zot["Squid and Zot"]
        caching-proxy-parser-service["Cache parser"]
        caching-proxy-service-api["Management API"]
        pool-aggregator-service["Pool aggregator"]
        prometheus-loki["Prometheus and Loki"]
        grafana["Grafana"]
    end
    caching-proxy-parser-service -->|Read Squid log| squid-zot
    caching-proxy-service-api -->|Requests 9302| caching-proxy-parser-service
    caching-proxy-service-api -->|Zot status 5000| squid-zot
    pool-aggregator-service -->|Discover Squid clients| squid-zot
    pool-aggregator-service -->|Send Loki events| prometheus-loki
    prometheus-loki -->|Scrape pool 9400| pool-aggregator-service
    prometheus-loki -->|Scrape cache metrics| squid-zot
    grafana -->|Query 9090/3100| prometheus-loki
```

Grafana queries Prometheus on 9090 and Loki on 3100. The management API
listens on 9310. The optional [Git worker](../../test/extension/caching-proxy-service/git-mirror-worker.service)
and [reader](../../test/extension/caching-proxy-service/git-mirror-reader.service)
use the [mirror paths](#git-mirror-source-endpoints) served through Apache.

## Service credential channel

When enabled, the builder's [configuration service](../../test/service/Start-ConfigurationService.ps1)
checks [client certificates](../../test/modules/Test.ConfigurationServiceCA.psm1)
and resolves the configured share and [vault credential](../../test/extension/authentication/default.psm1).
Each VM's [credential helper](../../automation/yuruna-nas-credential.sh)
then mounts SMB storage directly.

```mermaid
flowchart LR
    subgraph syzygy-host["Syzygy host"]
        start-configuration-service-ps1["Configuration service"]
        vault-yml["Host vault"]
    end
    subgraph caching-proxy-service["Cache VM"]
    end
    subgraph stash-service["Stash VM"]
    end
    subgraph pool-control-service["Pool control VM"]
    end
    subgraph download-agent-service["Download agent VM"]
    end
    %% Optional credential delivery for configured shares
    caching-proxy-service -.->|Pool mTLS 8443| start-configuration-service-ps1
    stash-service -.->|Stash mTLS 8443| start-configuration-service-ps1
    pool-control-service -.->|Pool mTLS 8443| start-configuration-service-ps1
    download-agent-service -.->|Pool/images mTLS 8443| start-configuration-service-ps1
    start-configuration-service-ps1 -->|Resolve password| vault-yml
```

The pool and stash routes are `/v1/nas/pool` and `/v1/nas/stash`.
Only a certificate with the download agent role can request
`/v1/nas/images`. This mutual TLS listener is separate from the builder's
HTTP settings endpoint on 8081.

## Deep diagnostics netconsole

On Ubuntu KVM, [deep diagnostics](../../host/ubuntu.kvm/Enable-DeepDiagnosticsMode.ps1)
can point [kernel netconsole](../../host/ubuntu.kvm/modules/Yuruna.Host.DeepDiagnostics.psm1)
at a [receiver](../../test/lab/Receive-Netconsole.ps1) on a second machine.
The receiver keeps a daily log per sender so messages that arrive before
a host freeze remain available.

```mermaid
flowchart LR
    subgraph ubuntu-kvm["Ubuntu KVM host"]
        netconsole["Kernel netconsole"]
    end
    subgraph receiver-host["Receiver host"]
        receive-netconsole-ps1["Netconsole receiver"]
    end
    %% Optional remote kernel logging
    netconsole -.->|UDP 6666| receive-netconsole-ps1
```

## Local deployment target

The [Ubuntu Server 26.04 website test](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/ubuntu.server.26/ubuntu.server.26.workload.k8s.website.sh)
runs the deployment client and the [kubeadm node](../../guest/shared/ubuntu.k8s.sh)
in one guest. The project's [workload helper](https://github.com/alissonsol/yuruna-project/blob/main/tools/example-workload.sh)
starts the local registry. The [website workload](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/workloads.yml)
enables host ports for ingress and keeps the controller's Service at
`ClusterIP`. The [ingress rule](https://github.com/alissonsol/yuruna-project/blob/main/example/website/workloads/frontend/website/templates/03-ingress-to-website-with-tls.yml)
forwards requests to the website Service over HTTPS.

```mermaid
flowchart LR
    subgraph workload-guest["Workload guest"]
        automation["Deployment client"]
        ubuntu-k8s-sh["Kubernetes node"]
        localhost-registry["Local registry"]
        localhost["Local client"]
        nginx-ingress["NGINX ingress"]
        website["Website"]
    end
    automation -->|Kubernetes API| ubuntu-k8s-sh
    automation -->|Push localhost:5000| localhost-registry
    ubuntu-k8s-sh -->|Pull localhost:5000| localhost-registry
    localhost -->|HTTP/HTTPS 80/443| nginx-ingress
    nginx-ingress -->|HTTPS 443| website
```

The [localhost resources](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/resources.yml)
[check the registry](../../global/resources/localhost/registry/localhost-registry.tf)
and [copy the context](../../global/resources/localhost/context-copy/context-copy.tf).
Here `docker-desktop` names the local kubeadm context. Guest loopback
`127.0.0.1:5000` holds [website images](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/components.yml).
The [cache VM](#cache-image-and-stash-endpoints) also listens on port
5000. Its Zot mirror serves upstream images at the cache VM address.

<a id="aws-application-ingress"></a>

## AWS deployment target

The website's [AWS resources](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/aws/resources.yml)
select [EKS](../../global/resources/aws/eks-cluster/cluster.tf) and
[ECR](../../global/resources/aws/registry/registry.tf). The deployment
client uses the [cluster endpoint](../../global/resources/aws/eks-cluster/outputs.tf).
Application traffic enters a [network load balancer](../../global/resources/aws/eks-cluster/endpoints.tf)
in public subnets and reaches the worker group in private subnets.

```mermaid
flowchart TB
    subgraph automation["Deployment client"]
    end
    subgraph aws["AWS APIs"]
    end
    subgraph eks-cluster["EKS control plane"]
    end
    subgraph eks-managed-node-groups["EKS worker pool"]
    end
    subgraph aws-ecr-repository["ECR registry"]
    end
    subgraph application-client["Application client"]
    end
    subgraph aws-lb-ingress["Network load balancer"]
    end
    automation -->|OpenTofu API calls| aws
    automation -->|Kubernetes API| eks-cluster
    automation -->|HTTPS image push| aws-ecr-repository
    eks-managed-node-groups -->|HTTPS image pull| aws-ecr-repository
    application-client -->|HTTP/HTTPS 80/443| aws-lb-ingress
    aws-lb-ingress -->|TCP 30080/30443| eks-managed-node-groups
```

The [component publisher](../../automation/Yuruna.Component.psm1) pushes
[website images](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/aws/components.yml)
to ECR. The [website chart](https://github.com/alissonsol/yuruna-project/blob/main/example/website/workloads/frontend/website/templates/01-website.yml)
uses `registry-credential` for pulls. The [AWS workload](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/aws/workloads.yml)
sets the ingress controller's NodePorts to 30080 and 30443 to match
the load balancer's target groups.

## Azure deployment target

The [Azure resources](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/azure/resources.yml)
select [AKS](../../global/resources/azure/aks-cluster/cluster.tf) and
[ACR](../../global/resources/azure/registry/registry.tf). The
[endpoint template](../../global/resources/azure/aks-cluster/endpoints.tf)
reserves a static public IP in the node resource group. The
[Azure workload](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/azure/workloads.yml)
passes it to the ingress controller's `service.loadBalancerIP` and
configures the DNS label.

```mermaid
flowchart TB
    subgraph automation["Deployment client"]
    end
    subgraph azure["Azure APIs"]
    end
    subgraph aks-cluster["AKS control plane"]
    end
    subgraph aks-cluster-default-node-pool["AKS worker pool"]
    end
    subgraph azurerm-container-registry["ACR registry"]
    end
    subgraph application-client["Application client"]
    end
    subgraph azurerm-public-ip["Public ingress IP"]
    end
    automation -->|OpenTofu API calls| azure
    automation -->|Kubernetes API| aks-cluster
    automation -->|HTTPS image push| azurerm-container-registry
    aks-cluster-default-node-pool -->|HTTPS image pull| azurerm-container-registry
    application-client -->|HTTP/HTTPS 80/443| azurerm-public-ip
    azurerm-public-ip -->|Ingress service traffic| aks-cluster-default-node-pool
```

The [registry provider](../../automation/Yuruna.CredentialProvider.psm1)
authenticates the client for [component publication](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/azure/components.yml).
The [workload engine](../../automation/Yuruna.Workload.psm1) runs the
commands that create the pull secret and install the website. The
[resource templates](../../global/resources/) cover localhost, AWS
and Azure. GCP is planned and has no deployment view.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.14

[Architecture](../architecture.md) | [Design overview](README.md)
