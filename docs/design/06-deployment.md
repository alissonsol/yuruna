# Deployment topology
These diagrams show which machines run Yuruna and which services receive each request.

Each frame identifies a network node.
Each arrow identifies the destination of a request or a VM command.
The port numbers are the defaults.
A local installation can use one machine for more than one role.

## Hosts and guests

The operator opens the status page on a test host.
Each host runs a driver and a host service.
The examples show one guest on each host.
A guest can use `/livecheck` to test the connection to its host.

```mermaid
flowchart TB
    subgraph operator["Operator host"]
        browser["Web browser"]
    end
    subgraph windows-hyper-v["Windows Hyper-V"]
        windows-hyper-v-yuruna-host["Host service 8080"]
    end
    subgraph ubuntu-kvm["Ubuntu KVM"]
        ubuntu-kvm-yuruna-host["Host service 8080"]
    end
    subgraph macos-utm["macOS UTM"]
        macos-utm-yuruna-host["Host service 8080"]
    end
    subgraph guest-windows-11["Windows 11"]
        windows-11["Guest VM"]
    end
    subgraph guest-ubuntu-server-26["Ubuntu Server 26"]
        ubuntu-server-26["Guest VM"]
    end
    subgraph guest-ubuntu-server-24["Ubuntu Server 24"]
        ubuntu-server-24["Guest VM"]
    end
    operator -->|HTTP| windows-hyper-v
    operator -->|HTTP| ubuntu-kvm
    operator -->|HTTP| macos-utm
    windows-hyper-v -->|VM control| guest-windows-11
    ubuntu-kvm -->|VM control| guest-ubuntu-server-26
    macos-utm -->|VM control| guest-ubuntu-server-24
    classDef endpoint fill:transparent,stroke:none
    class browser,windows-hyper-v-yuruna-host,ubuntu-kvm-yuruna-host,macos-utm-yuruna-host,windows-11,ubuntu-server-26,ubuntu-server-24 endpoint
```

Each driver implements `Yuruna.Host`.
The table gives the guest definitions in each provider directory.

| Host provider | Guest definitions for tests |
| --- | --- |
| `windows.hyper-v` | Amazon Linux 2023, Ubuntu Server 24 and 26, Windows 11 |
| `ubuntu.kvm` | Amazon Linux 2023, Ubuntu Server 24 and 26, Windows 11 |
| `macos.utm` | Amazon Linux 2023, Ubuntu Server 24 and 26, Windows 11, macOS 26 |

**Sources**

- `framework/host/windows.hyper-v/`, `framework/host/ubuntu.kvm/`, `framework/host/macos.utm/`, `framework/guest/`
- `operate/service/Start-HostServiceListener.ps1`, `framework/automation/Test-HostServiceEndpoint.ps1`
- `config/template/test.config.yml.template`

## Lab discovery

To join a lab, the operator gives setup the dashboard address of the cache VM.
Setup uses that address to find the pool aggregator.
The aggregator reads `/syzygy.json` from the Syzygy host.
Pool control keeps the membership of the pool.

```mermaid
flowchart TB
    subgraph install["New pool host"]
        invoke-yuruna-setup["Invoke-YurunaSetup"]
    end
    subgraph caching-proxy-service["Cache VM"]
        pool-aggregator-service["Pool aggregator 9400"]
    end
    subgraph start-syzygy["Syzygy host"]
        start-syzygy-service["Syzygy service 8081"]
    end
    subgraph start-pool-control-vm["Pool control VM"]
        pool-control-service["Pool control 80"]
    end
    install -->|Pool and services| caching-proxy-service
    caching-proxy-service -->|GET /syzygy.json| start-syzygy
    install -->|Reference configuration| start-syzygy
    install -->|Membership| start-pool-control-vm
    classDef endpoint fill:transparent,stroke:none
    class invoke-yuruna-setup,pool-aggregator-service,start-syzygy-service,pool-control-service endpoint
```

Setup tries HTTPS on port `9400` first.
If the status request fails, setup tries HTTP.
The responses from `/api/v1/pool-status`, `/api/v1/extension-hosts` and `/api/v1/syzygy` identify the lab and its services.

Setup reads `/api/state` on the pool control VM.
If the host must join the pool, setup sends the host ID and pool ID to `/api/pool/host`.

**Sources**

- `install/Invoke-YurunaSetup.ps1`, `operate/lab/Start-Syzygy.ps1`, `operate/service/Start-SyzygyService.ps1`
- `framework/runner/modules/Test.SyzygyDiscovery.psm1`, `framework/runner/modules/Test.SyzygyMembership.psm1`
- `framework/runner/extension/pool-aggregator-service/main.go`
- `framework/guest/ubuntu.server.26/ubuntu.server.26.pool-control-service.sh`

## Downloads and storage

The pool host requests an image from the download agent.
The guest uses the caching proxy for packages.
The operator can upload a file to the stash or download a file from it.
This example uses network storage.

```mermaid
flowchart TB
    subgraph operate["Pool host"]
        start-test-runner["Test runner"]
    end
    subgraph guest-ubuntu-server-26["Guest VM"]
        apt["Ubuntu APT"]
    end
    subgraph operator["Operator host"]
        browser["Web browser"]
    end
    subgraph start-download-agent-vm["Download agent VM"]
        download-agent-service["Image service 80"]
    end
    subgraph start-cache-vm["Cache VM"]
        squid["Squid 3128"]
    end
    subgraph start-stash-vm["Stash VM"]
        stash-service["Stash service 80"]
    end
    subgraph network-storage["Storage server"]
        network-storage-shares["SMB shares"]
    end
    operate -->|Image request| start-download-agent-vm
    guest-ubuntu-server-26 -->|Package request| start-cache-vm
    operator -->|HTTP| start-stash-vm
    start-download-agent-vm -->|yuruna.images| network-storage
    start-stash-vm -->|yuruna.stash| network-storage
    classDef endpoint fill:transparent,stroke:none
    class start-test-runner,apt,browser,download-agent-service,squid,stash-service,network-storage-shares endpoint
```

The stash service also accepts file transfers through SSH on port `22`.
The download agent and pool control write their status and audit records to `yuruna.pool`.
The [storage diagram](03-data-flows.md#pool-storage) gives the paths in each share.

**Sources**

- `framework/host/modules/Yuruna.DownloadAgent.psm1`, `framework/host/vmconfig/caching-proxy-service.base.user-data`
- `framework/guest/ubuntu.server.26/ubuntu.server.26.download-agent-service.sh`, `framework/guest/ubuntu.server.26/ubuntu.server.26.stash-service.sh`
- `framework/runner/extension/stash-service/server/internal/config/config.go`, `framework/runner/modules/Test.LabStorageSetup.psm1`

## Storage credentials

The configuration service on the Syzygy host supplies the connection settings for the shares.
Mutual TLS authenticates the service and each client.
The service uses the client role to control access to the credentials for images.

```mermaid
flowchart TB
    subgraph start-cache-vm["Cache VM"]
        caching-proxy-service["Caching proxy"]
    end
    subgraph start-download-agent-vm["Download agent VM"]
        download-agent-service["Download agent"]
    end
    subgraph start-pool-control-vm["Pool control VM"]
        pool-control-service["Pool control"]
    end
    subgraph start-stash-vm["Stash VM"]
        stash-service["Stash service"]
    end
    subgraph start-syzygy["Syzygy host"]
        start-configuration-service["Configuration service 8443"]
    end
    start-cache-vm -->|Pool| start-syzygy
    start-download-agent-vm -->|Pool and images| start-syzygy
    start-pool-control-vm -->|Pool| start-syzygy
    start-stash-vm -->|Stash| start-syzygy
    classDef endpoint fill:transparent,stroke:none
    class caching-proxy-service,download-agent-service,pool-control-service,stash-service,start-configuration-service endpoint
```

The configuration service starts with the cache VM.
Only the download agent can request the credentials for the image share.
The test runner on a pool host does not start the configuration service.

**Sources**

- `operate/service/Start-CacheVM.ps1`, `operate/service/Start-ConfigurationService.ps1`
- `operate/service/Start-DownloadAgentVM.ps1`, `operate/service/Start-PoolControlVM.ps1`, `operate/service/Start-StashVM.ps1`
- `framework/runner/modules/Invoke-InnerRunner.ps1`

<a id="caching-proxy-vm-processes"></a>

## Cache VM processes

The lab dashboard and the Grafana dashboards use different ports on the same VM.
The lab dashboard gives links to the services.
Grafana reads metrics from Prometheus and logs from Loki.

```mermaid
flowchart TB
    subgraph start-cache-vm["Cache VM"]
        caching-proxy-service["Cache service 9310"] -->|Proxy status| squid["Squid 3128"]
        caching-proxy-service -->|Registry status| zot["Zot 5000"]
        caching-proxy-service -->|Dashboard list| grafana["Grafana 3000"]
        grafana -->|Metrics| prometheus["Prometheus 9090"]
        grafana -->|Logs| loki["Loki 3100"]
    end
```

Apache serves the lab dashboard on port `80` through the cache service.
Zot supplies images from a registry cache.
The project publishes its images to a different registry.
The aggregator on this VM supplies pool data and the list of hosts for Prometheus.

**Sources**

- `framework/host/vmconfig/caching-proxy-service.base.user-data`
- `framework/runner/extension/caching-proxy-service/main.go`, `framework/runner/extension/caching-proxy-service/lab_dashboard.go`
- `framework/runner/extension/pool-aggregator-service/main.go`

## Local Kubernetes

The website example uses a Kubernetes context from the host.
The resource phase copies the context and gets the registry address.
The diagram shows the endpoints on the local machine.

```mermaid
flowchart TB
    subgraph framework-automation["Deployment host"]
        publish-component["Docker and Helm"]
    end
    subgraph localhost-registry["Local registry"]
        registry-location["localhost:5000"]
    end
    subgraph localhost-context-copy["Local Kubernetes"]
        source-context["Docker Desktop"]
    end
    framework-automation -->|Push image| localhost-registry
    framework-automation -->|Install chart| localhost-context-copy
    localhost-context-copy -->|Pull image| localhost-registry
    classDef endpoint fill:transparent,stroke:none
    class publish-component,registry-location,source-context endpoint
```

The default source context is `docker-desktop`.
The workload installs an ingress controller with host ports.
The example uses `localhost` as the host name for the website.

**Sources**

- `framework/deployment/resources/localhost/context-copy/`, `framework/deployment/resources/localhost/registry/localhost-registry-check.sh`
- `yuruna-project/example/website/config/localhost/`

<a id="aws-application-ingress"></a>

## AWS deployment

The deployment host pushes the website image to Amazon ECR.
Helm installs the application on Amazon EKS.
The network load balancer sends client requests to the ingress controller.

```mermaid
flowchart TB
    subgraph framework-automation["Deployment host"]
        publish-component["Docker and Helm"]
    end
    subgraph operator["Operator host"]
        browser["Web browser"]
    end
    subgraph aws-registry["Amazon ECR"]
        ecr["Image repository"]
    end
    subgraph aws-lb["AWS load balancer"]
        ingress["TCP 80 and 443"]
    end
    subgraph eks-cluster["Amazon EKS"]
        ingress-nginx["NGINX and website"]
    end
    framework-automation -->|Push image| aws-registry
    framework-automation -->|Install chart| eks-cluster
    operator -->|HTTP or HTTPS| aws-lb
    aws-lb -->|NodePort| eks-cluster
    eks-cluster -->|Pull image| aws-registry
    classDef endpoint fill:transparent,stroke:none
    class publish-component,browser,ecr,ingress,ingress-nginx endpoint
```

The listener on port `80` forwards requests to port `30080` on a node.
The listener on port `443` forwards requests to port `30443`.

**Sources**

- `framework/deployment/resources/aws/eks-cluster/endpoints.tf`, `framework/deployment/resources/aws/registry/registry.tf`
- `yuruna-project/example/website/config/aws/`

## Azure deployment

The Azure example uses a public IP address for the ingress controller.
The deployment host pushes the image to Azure Container Registry.
The nodes in Azure Kubernetes Service (AKS) get the image from that registry.

```mermaid
flowchart TB
    subgraph framework-automation["Deployment host"]
        publish-component["Docker and Helm"]
    end
    subgraph operator["Operator host"]
        browser["Web browser"]
    end
    subgraph azure-registry["Azure Container Registry"]
        acr["Image repository"]
    end
    subgraph azure-aks-cluster["Azure load balancer"]
        frontend-ip["Public IP address"]
    end
    subgraph aks-cluster["AKS"]
        ingress-nginx["NGINX and website"]
    end
    framework-automation -->|Push image| azure-registry
    framework-automation -->|Install chart| aks-cluster
    operator -->|HTTPS| azure-aks-cluster
    azure-aks-cluster -->|Ingress traffic| aks-cluster
    aks-cluster -->|Pull image| azure-registry
    classDef endpoint fill:transparent,stroke:none
    class publish-component,browser,acr,frontend-ip,ingress-nginx endpoint
```

The workload passes `_frontendIP` to Helm as `controller.service.loadBalancerIP`.
The [deployment sequence](03-data-flows.md#deployment) shows how the phases use the resource outputs.

**Sources**

- `framework/deployment/resources/azure/aks-cluster/endpoints.tf`, `framework/deployment/resources/azure/registry/registry.tf`
- `yuruna-project/example/website/config/azure/`

---

[Architecture](../architecture.md) · [Design overview](README.md)
