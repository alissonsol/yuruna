# Deployment topology

These network views place the current runners, host providers, guest VMs, lab services, storage, and deployment targets.

Each subgraph identifies a machine or service endpoint; the explicitly named
cloud worker pools aggregate their configured VM instances. Repeated IDs across
views identify the same role. Each diagram contains at most seven boxes,
including subgraph frames. Ports are source defaults; bridge, NAT, and forwarding
settings determine which address reaches them. See [Architecture](../architecture.md)
for the system boundaries.

## Runner and guest endpoints

```mermaid
flowchart LR
    subgraph operator-host["Operator host"]
    end
    subgraph host["Hypervisor host"]
        start-test-runner-ps1["Runner processes"]
        yuruna-host-psm1["Hyper-V KVM UTM"]
        start-host-service-ps1["Host service"]
        yuruna-host-controller-service["Host controller"]
    end
    subgraph guest["Workload guest VM"]
    end
    operator-host -->|HTTP pages 8080| start-host-service-ps1
    start-test-runner-ps1 -->|local provider calls| yuruna-host-psm1
    yuruna-host-psm1 -->|console and VM state| guest
    %% optional: SSH sequences, page-step browser tunnels, GUI launcher probes, and guest evidence capture.
    start-test-runner-ps1 -.->|SSH commands, evidence 22| guest
    guest -->|HTTP scripts, uploads 8080| start-host-service-ps1
    %% optional: a host runs the host controller once Enable-TestAutomation has set it up (on macOS, after a runner start).
    start-host-service-ps1 -.->|queued update journal| yuruna-host-controller-service
    yuruna-host-controller-service -.->|stop, update, restart| start-test-runner-ps1
```

Sources: [Start-Runner](../../test/Start-Runner.ps1),
[Start-TestRunner](../../test/Start-TestRunner.ps1),
[outer runner](../../test/modules/Test.RunnerOuterLoop.psm1),
[cycle entry point](../../test/modules/Invoke-TestCycleRunner.ps1),
[inner entry point](../../test/modules/Invoke-TestRunnerInnerLoop.ps1),
[host contract](../../host/Yuruna.Host.Contract.psm1),
[SSH transport](../../test/modules/Test.Ssh.psm1),
[sequence handlers](../../test/modules/Test.SequenceHandler.psm1),
[host controller](../../test/modules/Test.HostUpdate.psm1),
[controller unit](../../host/ubuntu.kvm/host-controller/yuruna-host-controller.service),
[controller task](../../host/windows.hyper-v/host-controller/yuruna-host-controller.task.xml),
[Start-HostService](../../test/service/Start-HostService.ps1), and
[fetch-and-execute.sh](../../automation/fetch-and-execute.sh).

`Start-Runner.ps1` forwards its arguments to `Start-TestRunner.ps1` in a
foreground PowerShell process. The outer, cycle, and inner runners are host
processes. The selected driver controls the guest through its native
hypervisor interface, including console
input, screenshots, and the VM state used to observe shutdown; Hyper-V also
captures COM1 through a named pipe, and UTM the guest's UART through a loopback
TCP port. On KVM, pointer clicks reach the guest as QEMU monitor input events
through `virsh qemu-monitor-command` on the local libvirt connection; see
[Test.Transport](../../test/modules/Test.Transport.psm1).
The host service is another host process,
serving operator pages, controls, runtime evidence, repository script fetches,
and bounded guest diagnostic and log uploads. A file under its runtime directory
is served only when it is one of the allow-listed status records, whichever path
names it, so credentials, keys, and other private state there answer 403;
harness state under `test/status/` is refused through the repository mount.
The `/control/runner-status` route, which the pool aggregator reads, says
whether the outer runner is alive and, while it is gone, why: each runner
records how it was started in `runner.session.json`, its SIGHUP and SIGTERM
handlers write the caught signal to `runner.exit.json`, and the route joins the
two as `lastExit`, dropping a record that names a different process than
`runner.pid`; see [Test.SingleInstance](../../test/modules/Test.SingleInstance.psm1)
and [Invoke-HostServiceRuntime](../../test/service/Invoke-HostServiceRuntime.ps1).
Sequences selecting SSH connect directly from the runner to the guest. Console
fetches also use SSH for launcher capability checks, refusal records, payload
state, and execution evidence when the guest is reachable; the payload itself
still starts through console input. See [GUI fetch transport](03-data-flows.md#gui-fetch-transport).
Page steps start a headless browser inside the guest over SSH and reach its
loopback DevTools port through an SSH tunnel from a host loopback port, so the
browser adds no network listener; see [Test.WebSession](../../test/modules/Test.WebSession.psm1)
and [yuruna-web-browser.sh](../../automation/yuruna-web-browser.sh).
The host service can remain available while tests are idle. A browser can run on this same host;
the operator frame shows the separate-machine case. Seven boxes include all four
host processes/families and the two other network nodes.

On KVM hosts, [Enable-TestAutomation](../../host/ubuntu.kvm/Enable-TestAutomation.ps1)
registers the system unit `yuruna-host-controller.service`, which runs the host
controller beside the runner and the host service; on Windows hosts,
[Enable-TestAutomation](../../host/windows.hyper-v/Enable-TestAutomation.ps1)
registers the scheduled task `Yuruna Host Controller` for the same purpose; and
on macOS hosts, [Enable-TestAutomation](../../host/macos.utm/Enable-TestAutomation.ps1)
only deploys the controller, which an ordinary runner start from the desktop
session starts in a session of its own. The host service's
**Update host** control, `POST /control/host-update`, only queues a request in
the host's private request journal; the controller claims it, stops the runner,
runs the framework update shown under [Git mirror source endpoints](#git-mirror-source-endpoints)
(and, for the `full` scope, the checkout's installer unattended, the PowerShell 7
upgrade on Windows, and Enable-TestAutomation), starts the host service again
when it is down or wedged, and starts the runner again. The
route accepts a loopback caller whose `Host` header names `localhost`,
`127.0.0.1`, or `[::1]` at the listener's port, and any other caller only with a
`yup1` update proof that pool-control signs and the host verifies with the
public key in its `pool-control.record`. A separate operator machine queues
an update through pool-control. The controller reads the local journal and
keeps its lock and code snapshots outside the served trees. [POST /control/host-update](../control-routes.md#42185271-0014)
[Start-McpServer](../../test/service/Start-McpServer.ps1) serves the framework's
MCP tools over the standard input and output of a client-started process, so it
adds no network endpoint.
[Start-WorkloadMcpServer](../../test/service/Start-WorkloadMcpServer.ps1) serves
the workload authoring tools the same way; its session worker runs on the
hypervisor host and drives a running guest through the runner's driver and SSH
paths. The caching-proxy, pool-aggregator, pool-control,
download-agent, and stash daemons mount `POST /mcp` on their existing HTTP
ports; the caching-proxy-parser daemon serves its HTTP API without MCP.
Sources: [cache routes](../../test/extension/caching-proxy-service/main.go),
[aggregator routes](../../test/extension/pool-aggregator-service/main.go),
[pool-control routes](../../test/extension/pool-control-service/server/internal/httpsrv/handlers.go),
[download-agent routes](../../test/extension/download-agent-service/server/internal/httpsrv/handlers.go),
[stash routes](../../test/extension/stash-service/server/internal/httpsrv/handlers.go),
and [parser routes](../../test/extension/caching-proxy-parser-service/parse.go).

## Cache, image, and stash endpoints

```mermaid
flowchart LR
    subgraph operator-host["Operator host"]
    end
    subgraph host["Hypervisor host"]
    end
    subgraph guest["Workload guest VM"]
    end
    subgraph caching-proxy-service["Caching proxy VM"]
    end
    subgraph download-agent-service["Download agent VM"]
    end
    subgraph stash-service["Stash VM"]
    end
    subgraph origin["Publisher origins"]
    end
    host -->|HTTP proxy 3128/3129| caching-proxy-service
    guest -->|HTTP proxy 3128/3129| caching-proxy-service
    guest -->|OCI pulls 5000| caching-proxy-service
    host -->|HTTP images 80| download-agent-service
    download-agent-service -->|HTTP proxy 3128/3129| caching-proxy-service
    host -->|HTTP health 80| stash-service
    operator-host -->|SCP or SFTP 22| stash-service
    operator-host -->|HTTP browse 80| stash-service
    caching-proxy-service -->|HTTPS artifacts 443| origin
    download-agent-service -->|HTTPS freshness 443| origin
    %% optional: byte downloads can bypass an unavailable or unusable cache.
    host -.->|direct image download| origin
    download-agent-service -.->|direct artifact download| origin
```

Sources: [host download client](../../host/modules/Yuruna.HostDownload.psm1),
[host image-agent client](../../host/modules/Yuruna.DownloadAgent.psm1),
[image publishers](../../host/modules/Yuruna.Image.psm1),
[agent refresh](../../test/extension/download-agent-service/server/internal/imagestore/refresh.go),
[cache seed](../../host/vmconfig/caching-proxy-service.base.user-data),
[CA trust](../../test/modules/Test.CachingProxyService.psm1),
[guest CA self-heal](../../automation/yuruna-retry.sh),
[stash client](../../test/extension/stash-service/default.psm1),
[stash server](../../test/extension/stash-service/server/main.go), and the companion
[example workload helper](https://github.com/alissonsol/yuruna-project/blob/main/tools/example-workload.sh).

Squid handles package/file requests, and Zot handles OCI pulls on the cache VM.
Hosts also fetch the cache CA from Apache on port 80. The copy a host seeds
into guests, serves at its host service's `/ca.crt`, pins for pool event
push and trusts for its own HTTPS downloads is accepted only when it is a root
the host trusts for that proxy: the CA it seeds into the proxies it builds, the
root pinned for that address, a matching legacy cached root, or a root named
by a builder-signed statement that verifies with an enrolled mirror public key
(`yuruna-squid-ca.sig.json` beside the CA). A host
that enrolls that key never trusts a CA on first use; one that enrolls none
pins the first root it sees. A builder that is handed an untrusted root stops
with the `source_integrity` class, and a host download sends HTTPS direct. The
download-agent receives the CA in its seed instead. The cache builders seed an ssl-bump CA that
the building host keeps in its private state, so a rebuilt proxy keeps its root,
and the Linux guest and service seeds name that root's SHA-256 in `host.env`; a
guest's CA self-heal installs a CA from the host's `/ca.crt` only when it
matches. The download-agent serves shared OS images from its own VM and fetches
origin bytes through the cache. Its freshness and checksum requests bypass the
cache, and its byte downloads can fall back to direct origin access. Hosts can fall back
to their ordinary image download path when the agent cannot supply an image.
The seventh frame groups the configured image, package, and registry publishers;
each URL selects an independent external endpoint. Stash runs its SCP/SFTP listener on port
22 and its browse/download service on port 80. Uploads come from any `scp` or
`sftp` client; host code only probes `/healthz`. The
[stash guest installer](../../guest/ubuntu.server.26/ubuntu.server.26.stash-service.sh)
frees port 22 from the ordinary SSH daemon before starting the stash daemon.

[setup.ps1](../../install/setup.ps1) prepares storage before provisioning
service VMs in standalone and lab modes. Both modes bring up the cache and
start stash when storage is configured. The download-agent also needs storage
and defaults to enabled in lab mode and disabled in standalone mode.
`downloadAgentService.enabled` overrides those defaults. Lab mode also adds
pool-control and the Syzygy's pool. Joining workers use the existing lab's
service VMs. [Start-CachingProxyServiceVM.ps1](../../test/service/Start-CachingProxyServiceVM.ps1)
defaults to a full rebuild and authenticated enrollment of the builder's public
signing key on discovered pool hosts, preserving their CA pins. Pending host
enrollment warns after a ready rebuild; explicitly requesting
`-RepairPoolCaTrust` requires every discovered host to succeed. With
`-RepairPoolCaTrust:$false`, startup can instead adopt a healthy existing cache
and reassert its host services and forwarding. Ordinary runner hosts use the
configured cache address without launching this builder. They find the lab's
stash and download-agent through the aggregator's extension-host discovery.
Each service seed first fetches Yuruna source from the building host's Syzygy
service on port 8081. [Git mirror source endpoints](#git-mirror-source-endpoints)

[Start-Syzygy.ps1](../../test/lab/Start-Syzygy.ps1) names the four service
VMs `yuruna-<service>-N`, where `N` is the last octet of the host's LAN IPv4
address, or on an IPv6-only host the last hextet in hexadecimal, so several
Syzygy labs can share one network. A standalone service start keeps the
`yuruna-<service>-service` default. A Syzygy name or the default is also the
guest's hostname, while a custom standalone name keeps the template hostname,
and each service reports its hostname as `hostName` on `/api/hostinfo`: the
stash, pool-control, and download-agent page headers read `<service>: <hostname>`,
and the caching-proxy page heading reads `Caching proxy service - <hostname>`. The
pool-control seed carries `YURUNA_POOL_DEFAULT_ID`, the Syzygy pool
`syzygy-<host type>-N` with the same suffix, which a joining worker reads to
choose its pool.

The KVM and Hyper-V cache builders wait for the Zot sync self-test verdict on
`/cache-health` and exit 1 for an incompatible release or a Zot that does not
answer; the UTM builder prints
that check as a manual step. The runner's cycle-start registry gate reads Zot
`/v2/` and `/zot-meta` and stops at once on an incompatible verdict.
`vmStart.cachingProxyZotVersion` and `vmStart.cachingProxyZotSha256` replace the
pinned release at build time.

### Provider networking

| Host provider | Source-backed reachability |
| --- | --- |
| [Hyper-V](../../host/windows.hyper-v/modules/Yuruna.Host.psm1) | Uses an External vSwitch on a wired PCI uplink. A Wi-Fi or USB-Ethernet uplink, or no External switch, builds on the Default Switch (NAT and DHCP); the cache launcher then installs `netsh portproxy` forwarders, and other service VMs get none. |
| [KVM](../../host/ubuntu.kvm/modules/Yuruna.Host.psm1) | Prefers the external bridge and can fall back to libvirt NAT. It checks the VM's actual interface and named network forwarding mode; a host-only fallback does not by itself expose the guest to the LAN. On the NAT fallback the cache launcher installs `systemd-socket-proxyd` forwarders, which re-originate connections, so the aggregator sees one client and the pool view needs a bridged cache. |
| [UTM](../../host/macos.utm/modules/Yuruna.Host.psm1) | `Start-Syzygy.ps1` defaults all four service VMs to Bridged. A standalone service start uses Bridged on Ethernet or Shared NAT on Wi-Fi when no mode is set. With Shared NAT, the cache launcher forwards host ports 80, 3000, 9302, 9400, 3128, and 3129 to the guest and maps host 8022 to guest 22. The host service and runner can forward host proxy ports 3128 and 3129 to guest 3138 and 3139 with PROXY headers. Stash maps host 2222 to guest 22, download-agent maps 8082 to 80, and pool-control maps 8091 to 80. [Pool-control forwarder](../../test/service/Start-ExtensionService.pool-control.ps1) |

The [cache launcher](../../test/service/Start-CachingProxyServiceVM.ps1) checks
the built VM's attachment before deciding whether port maps are needed. Hyper-V
and KVM cache forwarders, and the UTM launcher's, carry 80, 3000, 9302, 9400, 3128,
3129, and 8022 to 22; Zot 5000 and management 9310 are not forwarded on any
provider, so peers on other machines cannot
reach a NAT-attached cache's Zot through the host address.
The [UTM forwarder](../../host/macos.utm/Start-CachingProxyServiceForwarder.ps1)
can preserve the original proxy client address using PROXY headers and the
seed's dedicated 3138/3139 listeners. A forwarded host address and its guest
destination are different endpoints; the provider's saved guest address targets
the forwarder without routing it back to the host listener.

## Git mirror source endpoints

```mermaid
flowchart LR
    subgraph host["Hypervisor host"]
        start-host-service-ps1["Host service"]
    end
    subgraph syzygy-host["Syzygy builder host"]
    end
    subgraph guest["Workload guest VM"]
    end
    subgraph extension-service-vms["Extension service VMs"]
    end
    subgraph caching-proxy-service["Caching proxy VM"]
    end
    subgraph github["GitHub"]
    end
    host -->|HTTP resolve, Git 80| caching-proxy-service
    guest -->|HTTP repository 8080| start-host-service-ps1
    extension-service-vms -->|HTTP archive 8081| syzygy-host
    caching-proxy-service -->|HTTP build source 8081| syzygy-host
    caching-proxy-service -->|HTTPS mirror refresh 443| github
    %% optional: build source fallback when the Syzygy service does not answer.
    caching-proxy-service -.->|HTTPS raw source 443| github
    %% optional: pinned LAN mirror fallback when the corresponding host endpoint provides no source.
    guest -.->|HTTP Git, git-raw 80| caching-proxy-service
    extension-service-vms -.->|HTTP Git fetch 80| caching-proxy-service
    %% optional: GitHub fallback when no local source supplies the commit.
    host -.->|HTTPS origin 443| github
    guest -.->|HTTPS raw, clone 443| github
    extension-service-vms -.->|HTTPS clone 443| github
```

Sources: [source selection](../../test/modules/Test.SourceSelection.psm1),
[host Git updates](../../test/modules/Test.HostGit.psm1),
[mirror seed settings](../../test/modules/Test.CachingProxyService.psm1),
[fetch-and-execute.sh](../../automation/fetch-and-execute.sh),
[shared guest updater](../../guest/shared/ubuntu.update.sh),
[Syzygy service](../../test/service/Start-SyzygyService.ps1),
[download-agent seed](../../host/vmconfig/download-agent-service.base.user-data),
[pool-control seed](../../host/vmconfig/pool-control-service.base.user-data),
[stash seed](../../host/vmconfig/stash-service.base.user-data),
[cache seed](../../host/vmconfig/caching-proxy-service.base.user-data),
[archive construction](../../test/modules/Test.HostGit.psm1),
[seed digests](../../automation/Yuruna.CloudInitTemplate.psm1),
[mirror roles](../../test/extension/caching-proxy-service/gitmirror.go), and
[mirror Git client](../../test/extension/caching-proxy-service/gitmirror_git.go).

The caching proxy's Git mirror keeps bare copies of the seeded GitHub
repositories and serves them through Apache on port 80. Its worker refreshes
them from `https://github.com` every `vmStart.cachingProxyGitMirrorRefreshSeconds`
(default 60) and signs resolve receipts with a key minted in the host's
authentication vault; an optional GitHub token from that vault authenticates the
refresh. Apache serves read-only smart HTTP at `/git/<owner>/<repo>.git`, pinned
files at `/git-raw/<owner>/<repo>/<commit>/<path>`, and status, metrics, and
signed resolution under `/git-mirror/`. It admits these paths only from loopback
and private IPv4 ranges and refuses `git-receive-pack`. The mirror relay answers
only in the management daemon's local mode. A NAT-attached cache's port 80
forwarder carries these paths as well.

A host's framework update (the pull each cycle runs, and the `update_source` phase of a host
update) reads `repositories.mirror`, whose URL defaults to
`http://<caching proxy>`. The default `prefer` mode asks `/git-mirror/v1/resolve`
for a receipt, verifies it with an enrolled public key, and fetches the selected
commit from `/git/`. Without an enrolled key or an answering mirror, the host
fetches from GitHub. A verified stale receipt no older than
`repositories.mirror.mirrorOnlyMaxAgeSeconds` (default seven days) selects the
mirror's last confirmed pin with no GitHub call, unless that would roll back the
installed revision. Any other receipt that is not ready falls through to GitHub.
`fallback` mode asks GitHub first and uses
the mirror only after a network timeout; `off` uses the configured origin.
Setup enrolls the key of the host's own cache, and configuration sync asks the
operator before accepting a reference host's key.

Workload guests first take source from their runner's host service.
`fetch-and-execute.sh` reads files under `/yuruna-repo/` against a
runner-supplied digest. For guest updaters, the host's command context also
carries the framework and project archive commits and SHA-256 values when it
can compute them. The updater requests `/yuruna-archive.tar.gz?commit=<sha>`
and `/yuruna-project-archive.tar.gz?commit=<sha>` and extracts only bytes matching
the supplied digest. Without an archive identity pair, the legacy current
archive path still applies. [Guest checkout archives](03-data-flows.md#guest-checkout-archives)

The download-agent, pool-control, and stash seeds use the builder's Syzygy
service. They request
`/yuruna-archive.tar.gz?commit=<sha>` for the commit the seed names and extract
it only when its bytes match the SHA-256 seeded beside that commit; a seed
without the digest skips the archive. When the corresponding host endpoint
provides no source, `fetch-and-execute.sh` tries pinned files under `/git-raw/`
and guest updaters try a pinned shallow `/git/` fetch, with GitHub fallbacks.
The extension service seeds try the same pinned `/git/` fetch before cloning
the public GitHub repository. The cache seed builds its own daemons from the
Syzygy service and falls back to GitHub raw content at the build commit while
its mirror is starting. Each file must match the seeded per-file SHA-256
manifest for that daemon to build. The extension frame groups the three VMs
that follow the same source order. The builder and runner roles can share one
machine.

## Pool coordination endpoints

```mermaid
flowchart LR
    subgraph operator-host["Operator host"]
    end
    subgraph host["Runner host"]
    end
    subgraph guest["Workload guest VM"]
    end
    subgraph caching-proxy-service["Caching proxy VM"]
    end
    subgraph pool-control-service["Pool control VM"]
    end
    subgraph download-agent-service["Download agent VM"]
    end
    subgraph stash-service["Stash VM"]
    end
    operator-host -->|HTTP dashboards 3000| caching-proxy-service
    operator-host -->|HTTP deep links 9400| caching-proxy-service
    operator-host -->|HTTP control UI 80| pool-control-service
    operator-host -->|HTTP image UI 80| download-agent-service
    host -->|HTTPS events, enrollment 9400| caching-proxy-service
    caching-proxy-service -->|HTTP status 8080| host
    host -->|HTTP configuration Git 80| caching-proxy-service
    pool-control-service -->|HTTPS pool facts 9400| caching-proxy-service
    download-agent-service -->|HTTPS presence, checks 9400| caching-proxy-service
    stash-service -->|HTTPS presence, checks 9400| caching-proxy-service
    pool-control-service -->|HTTP scan, control 8080| host
    %% optional: guests ask for a new host address when the saved one stops answering.
    guest -.->|HTTP host lookup 9400| caching-proxy-service
    %% optional: remote repair and update require a configured authority or signing key and operator credentials.
    pool-control-service -.->|signed repair, update 8080| host
    %% optional: windows_exporter on Windows hosts; status-listener memory metrics on Ubuntu and macOS hosts.
    caching-proxy-service -.->|Host metrics 9182/8080| host
```

Sources: [pool event push](../../test/modules/Test.PoolPush.psm1),
[pool configuration sync](../../test/modules/Test.PoolSync.psm1),
[aggregator](../../test/extension/pool-aggregator-service/main.go),
[pool-control server](../../test/extension/pool-control-service/server/main.go),
[download-agent server](../../test/extension/download-agent-service/server/main.go),
[stash server](../../test/extension/stash-service/server/main.go), and the
[cache seed](../../host/vmconfig/caching-proxy-service.base.user-data).

The cache VM hosts the aggregator, Grafana, and Apache's HTTP endpoint for
pool-configuration.git. Runner event ingestion uses CA-pinned HTTPS. The aggregator
polls host status over HTTP and receives the configured service presence
announcements. It serves both HTTP and HTTPS on port 9400 when its readable TLS
certificate/key pair is present; without them it serves HTTP. The protocol choice
is specific to each client, rather than a separate aggregator process. Service
VMs bake `https://<cache>:9400` and try TLS without certificate verification
first, then plain HTTP. Hosts also announce themselves to the aggregator over
plain HTTP from the [host address beacon](../../test/modules/Invoke-HostAddressBeacon.ps1),
a detached sidecar the host service starts, which records each move of the
host's own address. Prometheus on the cache scrapes the reachable hosts that the
aggregator lists as scrape targets: `windows_exporter` on port 9182 for Windows
hosts, and memory gauges at `/metrics` on the status listener for Ubuntu and
macOS hosts; see [Test.HostMetricsExporter](../../test/modules/Test.HostMetricsExporter.psm1)
and [Test.HostMemoryMetrics](../../test/modules/Test.HostMemoryMetrics.psm1).

The [dashboard queries](../../test/extension/pool-aggregator-service/grafana-pool-dashboard.json)
keep the host inventory even when memory readings are absent; `n/a` is not a
zero-memory reading. Windows commit headroom uses
`windows_memory_commit_limit_bytes`, falling back to the older
`windows_memory_commit_limit`, before subtracting
`windows_memory_committed_bytes`. Ubuntu uses its native commit gauges, while
macOS has no equivalent commit counter. Scrape availability and guest liveness
are separate observations; an answering exporter does not prove a guest healthy.

Each poll, every 30 seconds by default, reads a host's `/runtime/status.json`,
`/runtime/host.registration.json`, `/yuruna-repo/VERSION`,
`/control/control-status`, and `/control/runner-status`, and reads
`/runtime/current-action.json` only while a step pause is armed; see
[poll](../../test/extension/pool-aggregator-service/internal/poll/poll.go) and
[hostpoll](../../test/extension/pool-aggregator-service/internal/hostpoll/hostpoll.go).
[views.go](../../test/extension/pool-aggregator-service/internal/poolstate/views.go)
folds the readings into one status per host, which `yuruna_pool_host_status`
carries as a code: unreachable (0), running (1), pass (2), fail (3), idle (4),
paused (5), pausing-cycle (6), pausing-step (7), stopped (8), preflight-failed
(9), and lost (10). A host reads stopped when `/control/runner-status` answers
`running: false`, and lost when that stopped runner's `runnerState` still reads
`in-cycle` and its `runner.pid` is still present: the runner died inside a
cycle, whereas an operator's Ctrl+C ends a cycle through the orderly shutdown
that removes the pid file. The pool gate counts a host healthy when it reads
running, pass, idle, pausing-cycle, pausing-step, stopped, or lost, and the
Grafana [pool dashboard](../../test/extension/pool-aggregator-service/grafana-pool-dashboard.json)
shows lost as "runner lost mid-cycle" in its hosts table and state timeline.

A guest or service VM whose saved host address stops answering asks the
aggregator's `/api/v1/host-address`, then `/api/v1/pool-status`, over plain HTTP
on port 9400; the workload guest box stands for both. These read-only routes carry
no proof. `Set-LabToken` exchanges the rotating dashboard code at
`/api/v1/lab-token`, trying HTTPS and then HTTP, and receives the internal
authentication key sealed under that code. Service write gates redeem submitted
codes at the same route. Browser links also use `/go/cycle`, `/go/host-event`, and
`/go/cycle-share`, and `/archive/` serves committed cycles from the pool share.
Pool-control's auto-enrollment sweep ships disabled and adds no network link.

Pool-control sweeps for hosts every 15 minutes by default, reads their status and
host facts, and sends pause and resume controls, each carrying a control proof
bound to the host it targets and scoped to its pause and resume routes:
pool-control mints it from the internal authentication key when it holds that
key, or asks the aggregator's `/go/host` for each member otherwise, and resends
a host that predates scoped proofs its full proof; see
[hostctl.go](../../test/extension/pool-control-service/server/internal/hostctl/hostctl.go)
and [hostcontrol.go](../../test/extension/pool-control-service/server/internal/httpsrv/hostcontrol.go).
Dashboard links reach a host or an extension service through the aggregator's
`/go/host` and `/go/stash` redirects, which mint a short-lived proof bound to
that host id or to `svc-<area>` for the service area they open, `stash-service`
by default; these redirects are unauthenticated because the LAN is the trust
boundary. Hosts verify the binding through
[Test.ConfigServiceSync](../../test/modules/Test.ConfigServiceSync.psm1) and
services through the SDK's
[controlproof](../../test/extension/extension-sdk/controlproof/controlproof.go)
package; both refuse an unbound proof, which names no target. A service that holds
no internal authentication key posts the proof to the aggregator's
`/api/v1/control-proof`, which verifies it and mints nothing.

Pool-control's remote repair path is optional. Its separate authority and
operator credential checks are implemented in
[hostrepair.go](../../test/extension/pool-control-service/server/internal/httpsrv/hostrepair.go).
Its `POST /api/host/repair` mints a repair proof bound to one host and request,
and [hostctl.go](../../test/extension/pool-control-service/server/internal/hostctl/hostctl.go)
sends it to that host's `POST /control/host-repair`; the host service refuses
a non-loopback repair without that proof. Pool-control's remote update path is
optional as well: with the operator credential and an update signing key, its
`POST /api/host/update` reads the host's `/control/control-status`, signs a
`yup1` update proof, and sends it with a control proof to that host's
`POST /control/host-update`; see
[hostupdate.go](../../test/extension/pool-control-service/server/internal/httpsrv/hostupdate.go).
The diagram shows one runner host; other pool members repeat that node and its
links, independently of where the service fleet is hosted.

## Syzygy discovery and services

```mermaid
flowchart LR
    subgraph worker-host["Joining worker host"]
    end
    subgraph syzygy-host["Syzygy builder host"]
        start-syzygy-service-ps1["Syzygy service"]
    end
    subgraph caching-proxy-service["Caching proxy VM"]
    end
    subgraph pool-control-service["Pool control VM"]
    end
    subgraph download-agent-service["Download agent VM"]
    end
    subgraph stash-service["Stash VM"]
    end
    worker-host -->|HTTPS discovery 9400| caching-proxy-service
    %% optional: discovery retries over HTTP when HTTPS is unavailable.
    worker-host -.->|HTTP discovery 9400| caching-proxy-service
    %% optional: the 9310 request is attempted, but a single live registry identity can supply the builder ID if management is unavailable.
    worker-host -.->|HTTP identity 9310| caching-proxy-service
    worker-host -->|HTTP dashboard code 3000| caching-proxy-service
    worker-host -->|HTTP settings 8081| start-syzygy-service-ps1
    worker-host -->|HTTP membership 80| pool-control-service
    caching-proxy-service -->|HTTP identity 8081| start-syzygy-service-ps1
    pool-control-service -->|HTTP source 8081| start-syzygy-service-ps1
    download-agent-service -->|HTTP source 8081| start-syzygy-service-ps1
    stash-service -->|HTTP source 8081| start-syzygy-service-ps1
```

The worker reads pool status and the service registry on port 9400. It probes
cache management on port 9310 for the builder's host ID and falls back to a
single live cache identity in the registry if management does not supply one.
The aggregator polls `/syzygy.json` on the builder. The worker checks that the
resulting Syzygy entry names the cache builder before reading configuration
from the advertised Syzygy address. Setup reads the lab code through Grafana
on port 3000, exchanges it with the aggregator, and uses pool-control to
assign an unassigned worker. After the join, setup offers host automation
and validates the joined configuration. The interactive runner handoff
requires enabled automation and no failures or unmet setup conditions. The Syzygy service and the runner's host service share an HTTP
runtime implementation with separate ports, state, and route sets. Syzygy
serves read-only enrollment and build data. The runner host serves status and
live controls.
[Worker discovery](../../test/modules/Test.SyzygyDiscovery.psm1),
[worker enrollment](../../test/modules/Test.SyzygyWorker.psm1),
[worker membership](../../test/modules/Test.SyzygyMembership.psm1),
[setup](../../install/setup.ps1),
[aggregator polling](../../test/extension/pool-aggregator-service/internal/poll/poll.go),
[Syzygy service launcher](../../test/service/Start-SyzygyService.ps1),
[HTTP runtime](../../test/service/Invoke-HostServiceRuntime.ps1)

The four service VMs shown here belong to the complete lab built by
`Start-Syzygy.ps1`. The launchers resolve the Syzygy endpoint for each seed and
the discovery client uses the advertised port if it differs from the default.
[Lab launcher](../../test/lab/Start-Syzygy.ps1),
[cache launcher](../../test/service/Start-CachingProxyServiceVM.ps1),
[extension launcher](../../test/service/Start-ExtensionService.ps1)

## Storage nodes

```mermaid
flowchart LR
    subgraph host["Runner host"]
    end
    subgraph caching-proxy-service["Caching proxy VM"]
    end
    subgraph pool-control-service["Pool control VM"]
    end
    subgraph download-agent-service["Download agent VM"]
    end
    subgraph stash-service["Stash VM"]
    end
    subgraph network-storage["SMB server"]
    end
    host -->|SMB cycle archives| network-storage
    caching-proxy-service -->|SMB replicas, configuration, archives| network-storage
    pool-control-service -->|SMB configuration and state| network-storage
    download-agent-service -->|SMB images and state| network-storage
    stash-service -->|SMB uploaded files| network-storage
```

Sources: [pool storage](../../test/modules/Test.PoolStorage.psm1),
[local storage provisioning](../../test/lab/New-LocalLabStorage.ps1),
[cache seed](../../host/vmconfig/caching-proxy-service.base.user-data),
[control seed](../../host/vmconfig/pool-control-service.base.user-data),
[download-agent seed](../../host/vmconfig/download-agent-service.base.user-data), and
[stash seed](../../host/vmconfig/stash-service.base.user-data).

This six-node deployment uses one SMB server for the independently configured
pool and stash shares. If their network paths select different servers, each
server is its own node. With local storage, New-LocalLabStorage exports the
shares from the hypervisor host, so the SMB server and that host share one
machine. Pool paths hold host archives, monitoring replicas, images, control
state, the configuration repository, and the pool-alert spool; the stash path
holds uploaded files. The cache mounts the pool share whenever the host serves its
credential; replication is a separate option. Its aggregator and history backfill
also read host archives there. Exact
path ownership is expanded in [Data flows](03-data-flows.md).

New Syzygy `yuruna.pool` and `yuruna.stash` roots under the LabFolder hold a
`syzygy.tag` with the SHA-256 of the creating host's stable ID. Removal uses
the saved storage paths. An existing tier with a missing tag or a tag from
another host requires a second destructive confirmation before teardown.
An unreadable or malformed tag blocks removal.
[Local lab creation](../../test/lab/New-Lab.ps1),
[NAS storage provisioning](../../test/modules/Test.PoolStorage.psm1),
[host tag computation](../../test/modules/Test.Lab.psm1), and
[Remove-Syzygy](../../test/lab/Remove-Syzygy.ps1).

Stash buffers uploads locally when its configured share is unavailable. A
service's local buffer or working state is distinct from the durable SMB data.
The cache's monitoring replication and host archive draining are configured
operations, rather than a claim that every byte is synchronously on the share.

## Caching-proxy VM processes

```mermaid
flowchart TB
    subgraph caching-proxy-service["Caching proxy VM"]
        squid-zot["Squid, Zot, self-tests"]
        caching-proxy-parser-service["Cache parser"]
        pool-aggregator-service["Pool aggregator"]
        prometheus-loki["Metrics and logs"]
        grafana["Grafana"]
        apache2["Apache and management"]
    end
    squid-zot -->|Squid access log| caching-proxy-parser-service
    squid-zot -->|client IP discovery| pool-aggregator-service
    prometheus-loki -->|scrape and log tail| squid-zot
    prometheus-loki -->|metrics scrape| pool-aggregator-service
    prometheus-loki -->|meta and mirror scrape| apache2
    pool-aggregator-service -->|events to Loki| prometheus-loki
    grafana -->|metrics and logs| prometheus-loki
    apache2 -->|cache status| squid-zot
    apache2 -->|recent requests| caching-proxy-parser-service
```

Sources: the [cache seed](../../host/vmconfig/caching-proxy-service.base.user-data),
[cache management daemon](../../test/extension/caching-proxy-service/main.go),
[parser unit](../../test/extension/caching-proxy-parser-service/caching-proxy-parser-service.service),
[aggregator unit](../../test/extension/pool-aggregator-service/pool-aggregator-service.service),
and the [qualified Zot release](../../host/vmconfig/caching-proxy-service.zot-qualified.json).

One VM frame and six child families total seven boxes. The aggregator family
includes `pool-history-backfill.service`, the same binary in backfill mode, which
reads host archives from the pool share and writes past samples and events to
Prometheus and Loki. The first family groups
Squid, Zot, the Zot prewarm, `zot-sync-selftest.py`, `yuruna-release-asset-learn.py`, and
`yuruna-apt-index-selftest.py`, which every 30 minutes reads each probe
repository's apt metadata pair through the local Squid and reports any pair that
disagrees. Squid answers mutable apt metadata from the origin and still stores
it, so a stored `InRelease` cannot sit beside an index from a later publish.
Squid files a versioned PowerShell Gallery package request under the CDN object
the gallery redirects to, so a stored package is served without asking the
gallery. Squid also logs each GitHub release-download redirect, and one minute
after boot and every minute `yuruna-release-asset-learn.py` learns from that log
one exact Store ID rule per release URL, filing the request under the CDN object
it redirected to, so a stored release asset is served without asking GitHub;
GitHub's redirect itself is never stored or collapsed under an asset's key, and
the static gallery rule alone serves when the learner cannot run. Zot is a pinned,
SHA-256-checked release with `http.compat` enabling Docker manifests, and its
upstream sync leaves through the local Squid 3129 listener. The self-test syncs
one probe image per upstream through Zot when Zot is installed and after each
warm run, blames Zot only when the upstream serves the image, and can add an
`http.compat` mode and restart Zot. Metrics and logs group Prometheus, Loki,
Alloy, and exporters; the Zot metadata exporter publishes the Zot self-test
verdict on Apache's `/zot-meta` and `/cache-health`, and the apt index verdict
appears on `/squid-meta` and `/cache-health`. Apache and management group the web
server with the Go caching-proxy-service daemon and that binary's Git mirror
roles: the [worker unit](../../test/extension/caching-proxy-service/git-mirror-worker.service)
refreshes and signs over a private Unix socket, the
[reader unit](../../test/extension/caching-proxy-service/git-mirror-reader.service)
serves pinned files, and the
[CGI wrapper](../../test/extension/caching-proxy-service/git-mirror-http-backend.sh)
runs read-only smart HTTP for Apache. Prometheus scrapes the mirror's metrics
from the management daemon, and Alloy tails the worker's journal. These
processes communicate locally inside this VM.

The Grafana family includes `yuruna-fit-pool-dashboard.timer`. The fitter reads
the count of `yuruna_pool_host_extension` series independently of the pool worker
count, so the Extension hosts panel can resize in a lab with extensions and no
workers. Pool worker and timeline heights update when the worker count is
positive. The fitter keeps the extension height when the count is unavailable or
empty with no worker rows and no live collector. [Dashboard fitter seed](../../host/vmconfig/caching-proxy-service.base.user-data).

| Endpoint | Default role |
| --- | --- |
| Squid 3128/3129 | HTTP proxy/CONNECT and the TLS inspection path. The latter needs the cache CA trusted by the client. |
| Squid 3138/3139 | PROXY-header twins of 3128/3129; macOS Shared NAT forwarders target them to keep the client address. |
| Zot 5000 | OCI registry API and on-demand pull-through sync; upstream fetches go through Squid 3129. |
| Apache 80 | Landing page, CA certificates, `/squid-meta`, `/zot-meta`, `/cache-health` with the Zot and apt index self-test verdicts, pool configuration, and the Git mirror's `/git/`, `/git-raw/`, and `/git-mirror/` paths. |
| Management 9310 | Go management API and Git mirror relay; Apache proxies its landing page and mirror status and resolution. |
| Mirror reader 9311 | Loopback-only pinned file reads behind Apache's `/git-raw/`. |
| Parser 9302 | Recent Squid requests held in memory. |
| Aggregator 9400 | Pool facts, discovery, event ingestion, controls, dashboard redirects, the `/archive/` browser, host address lookup, lab-token exchange, control-proof verification, and MCP. |
| Grafana 3000 | Dashboards querying metrics and logs. |

A responding dashboard does not establish the health of an independent
collector, parser, or cache fetch.

## Service credential channel

```mermaid
flowchart LR
    subgraph caching-proxy-service["Caching proxy VM"]
    end
    subgraph extension-service-vms["Extension service VMs"]
    end
    subgraph host["Hypervisor host"]
        start-config-service-ps1["Config service"]
        test-config-yml["Host configuration"]
        authentication["Authentication vault"]
    end
    %% optional: enabled ConfigService and configured pool storage.
    caching-proxy-service -.->|mutual TLS 8443| start-config-service-ps1
    %% optional: enabled ConfigService and configured stash or pool storage.
    extension-service-vms -.->|mutual TLS 8443| start-config-service-ps1
    start-config-service-ps1 -->|local settings read| test-config-yml
    start-config-service-ps1 -->|local password resolution| authentication
```

Sources: [Start-ConfigService](../../test/service/Start-ConfigService.ps1),
[ConfigServiceCA](../../test/modules/Test.ConfigServiceCA.psm1),
[authentication provider](../../test/extension/authentication/default.psm1),
[configuration template](../../config/template/test.config.yml.template),
[cache builder](../../host/ubuntu.kvm/guest.caching-proxy-service/New-VM.ps1),
[cache seed](../../host/vmconfig/caching-proxy-service.base.user-data),
[stash seed](../../host/vmconfig/stash-service.base.user-data),
[credential helper](../../automation/yuruna-nas-credential.sh), and the
[service-VM start pipeline](../../test/modules/Test.ServiceVm.psm1).

The configuration listener is a host process distinct from the HTTP host
service. ConfigService is enabled in the template, and each provider's service
builders bake the host CA and a client certificate for the VM they build. The
shared service-VM start pipeline ensures the listener before it builds a stash,
download-agent, or pool-control guest. When pool storage is configured, a cache
timer fetches /v1/nas/pool 30 seconds after boot and hourly, and enabled
replication fetches it again before each run. The fetch rewrites its root-only
CIFS credential and remounts on a credential version change. The service-VM frame
aggregates the stash, download-agent, and pool-control VMs: the stash fetches
/v1/nas/stash and the other two fetch /v1/nas/pool at first boot through
`yuruna-nas-credential.sh`, which writes the 0600 CIFS credentials file their share
mount reads. Their seeds carry no NAS password. A refresh timer re-runs the helper
every 30 minutes and remounts a mounted share in place when the credential changed
or the share stopped answering. A share the bring-up configured but could not mount
is mounted once it can be, with the host-resolved NAS address where its fstab entry
has none, and the guest's bring-up runs again under the first-boot bring-up's lock. The
listener rereads current host settings and resolves the current
vault password for each request. Its configuration and vault edges are local
reads.

On Linux the listener tries to allow its port through an active ufw without a
sudo prompt. Where that cannot act, an operator allows the port, or service
guests cannot reach the listener and their shares do not mount. The listener
implements /v1/nas/stash for the cache helper as well, but the current cache
seed does not activate a stash mount. The cache seed also bakes the internal
authentication key, an optional Docker Hub token for Zot sync, the Git mirror's
signing key and optional GitHub token from the host's vault, and the ssl-bump
CA from the host's private state. During host-to-host configuration sync,
`/control/vault-credential` can supply a missing storage credential. The
client uses the reference host's host service or the advertised Syzygy service
for a joining worker. The route requires the internal authentication key and
returns the password encrypted with a key derived from it.
[Configuration sync](../../test/modules/Test.ConfigServiceSync.psm1),
[sync entry point](../../test/lab/Sync-HostConfiguration.ps1)

## Deep diagnostics netconsole

```mermaid
flowchart LR
    subgraph host["KVM hypervisor host"]
    end
    subgraph netconsole-receiver["Netconsole receiver machine"]
    end
    %% optional: only when deep diagnostics names a netconsole target.
    host -.->|UDP kernel messages 6666| netconsole-receiver
```

Sources: [Enable-DeepDiagnostics](../../host/ubuntu.kvm/Enable-DeepDiagnostics.ps1),
[Yuruna.Host.DeepDiagnostics](../../host/ubuntu.kvm/modules/Yuruna.Host.DeepDiagnostics.psm1),
and [Receive-Netconsole](../../test/lab/Receive-Netconsole.ps1).

With `-NetconsoleTarget <IPv4>[:port]`, a KVM host sends kernel messages over UDP,
port 6666 by default, to a receiver that should run on another always-on machine.
Lines sent before a freeze survive there. The receiver's firewall must allow the
port.

## Local deployment target

```mermaid
flowchart LR
    subgraph guest["Workload guest VM"]
        automation["Deployment phases"]
        ubuntu-server-26-k8s-sh["Kubernetes node"]
        localhost-registry["Local registry"]
    end
    automation -->|selected Kubernetes context| ubuntu-server-26-k8s-sh
    automation -->|push localhost:5000| localhost-registry
    ubuntu-server-26-k8s-sh -->|pull localhost:5000| localhost-registry
```

Sources: [Ubuntu 26 Kubernetes entry point](../../guest/ubuntu.server.26/ubuntu.server.26.k8s.sh),
[shared Kubernetes setup](../../guest/shared/ubuntu.k8s.sh),
[local context-copy](../../global/resources/localhost/context-copy/context-copy.tf),
[local registry check](../../global/resources/localhost/registry/localhost-registry.tf),
the companion [example helper](https://github.com/alissonsol/yuruna-project/blob/main/tools/example-workload.sh),
[website guest deployment](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/ubuntu.server.26/ubuntu.server.26.workload.k8s.website.sh),
and [localhost resources](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/resources.yml).

This four-box view is the Ubuntu website test's placement: its guest runs the
deployment client, a kubeadm Kubernetes node, and a registry:2.8.3 container on
port 5000. The Kubernetes installer removes the control-plane taint and renames
its context to docker-desktop; that context name does not imply another Docker
Desktop machine.
After Set-Resource, the website test renames that context to
`localhost-<clusterDnsPrefix>`. The project helper starts the registry before
Set-Resource and, when a cache is configured, pulls `registry:2.8.3` and base images
through the cache's Zot on port 5000. With a cache, the shared Kubernetes setup
writes Docker's `daemon.json` before installing Docker: the cache is the registry
mirror, and `insecure-registries` names the cache, `localhost:5000` and
`127.0.0.1:5000`, because Docker Engine 29.10 and later stop trusting a loopback
registry implicitly once that key is set. Without a cache the file is not written
and Docker keeps its loopback default. The localhost
resource templates verify this existing registry and copy the existing context;
they do not create another cluster or registry VM. Other callers can select an
existing local context from their own deployment host.

<a id="aws-application-ingress"></a>

## AWS deployment target

```mermaid
flowchart LR
    subgraph automation["Deployment client"]
    end
    subgraph aws["AWS APIs"]
    end
    subgraph eks-cluster["EKS control plane"]
    end
    subgraph eks-managed-node-groups["EKS worker pool"]
    end
    subgraph aws-ecr-repository["ECR endpoint"]
    end
    subgraph operator-host["Application client"]
    end
    subgraph aws-lb-ingress["Ingress load balancer"]
    end
    automation -->|OpenTofu cloud calls| aws
    automation -->|Kubernetes API| eks-cluster
    automation -->|HTTPS image push| aws-ecr-repository
    eks-managed-node-groups -->|HTTPS image pull| aws-ecr-repository
    operator-host -->|HTTP/HTTPS 80/443| aws-lb-ingress
    aws-lb-ingress -->|NodePorts 30080/30443| eks-managed-node-groups
```

Sources: [EKS cluster](../../global/resources/aws/eks-cluster/cluster.tf),
[API outputs](../../global/resources/aws/eks-cluster/outputs.tf),
[ingress resources](../../global/resources/aws/eks-cluster/endpoints.tf),
[ECR repository](../../global/resources/aws/registry/registry.tf),
[component publisher](../../automation/Yuruna.Component.psm1), and the companion
[AWS resources](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/aws/resources.yml)
and [AWS workloads](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/aws/workloads.yml).

This view applies when AWS is selected. The deployment client can run on an
operator host or in a guest. The worker-pool frame aggregates the managed node
group's distinct EC2 nodes; nodeCount controls their number, and the checked-in
website configuration requests three. The managed control-plane API, worker
nodes, ECR endpoint, and ingress load balancer are separate network roles.

clusterEndpoint is the Kubernetes API address. Application hostname and
frontendIp come from the separately provisioned network load balancer. Its
80/443 listeners route to worker NodePorts 30080/30443, which the website's
ingress Helm release binds. The API's configured CIDR allow-list and the
application ingress address therefore serve different connections.

## Azure deployment target

```mermaid
flowchart LR
    subgraph automation["Deployment client"]
    end
    subgraph azure["Azure APIs"]
    end
    subgraph aks-cluster["AKS control plane"]
    end
    subgraph aks-cluster-default-node-pool["AKS worker pool"]
    end
    subgraph azurerm-container-registry["ACR endpoint"]
    end
    subgraph operator-host["Application client"]
    end
    subgraph azurerm-public-ip["Ingress load balancer"]
    end
    automation -->|OpenTofu cloud calls| azure
    automation -->|Kubernetes API| aks-cluster
    automation -->|HTTPS image push| azurerm-container-registry
    aks-cluster-default-node-pool -->|HTTPS image pull| azurerm-container-registry
    operator-host -->|HTTP/HTTPS 80/443| azurerm-public-ip
    azurerm-public-ip -->|ingress service traffic| aks-cluster-default-node-pool
```

Sources: [AKS cluster](../../global/resources/azure/aks-cluster/cluster.tf),
[public IP outputs](../../global/resources/azure/aks-cluster/endpoints.tf),
[ACR registry](../../global/resources/azure/registry/registry.tf),
[component publisher](../../automation/Yuruna.Component.psm1),
[workload publisher](../../automation/Yuruna.Workload.psm1), and the companion
[Azure resources](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/azure/resources.yml)
and [Azure workloads](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/azure/workloads.yml).

This is the alternative Azure placement. Its worker-pool frame aggregates the
default node pool, whose size comes from nodeCount; the website configuration
requests three. Set-Resource provisions AKS, ACR, and the frontend public IP.
Set-Workload installs ingress-nginx with that IP as the Kubernetes LoadBalancer
service address, rather than using the AWS template's prebuilt NodePort/NLB
attachment. The workload also installs cert-manager for its configured public
certificate flow. API access is restricted by its own authorized CIDRs. The
registry template enables ACR admin credentials, and the website workloads
create a `docker-registry` pull secret from them; the AKS template grants no
registry role.

The current [global resources](../../global/resources/) and companion website
configurations supply localhost, AWS, and Azure deployment paths. There is no
active GCP deployment template or project configuration. Google Artifact
Registry authentication exists in
[Yuruna.CredentialProvider](../../automation/Yuruna.CredentialProvider.psm1);
that registry support does not create a GCP cluster or network topology.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.11

[Architecture](../architecture.md) | [Design overview](README.md)
