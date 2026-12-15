# Component breakdown

Use these seven views to find the code behind each [context component](01-context-and-components.md).

Each arrow names a call, dependency, or input. Dashed arrows show conditional
paths. A directory box groups siblings that play the same role, such as the
three platform installers or the service launchers.

## Provisioning

The platform determines which installer to run. The role determines
whether setup starts services here or joins a lab elsewhere.

```mermaid
flowchart LR
    install["Platform installers"]
    test-requirement-ps1["Test-Requirement.ps1"]
    invoke-yuruna-setup-ps1["Invoke-YurunaSetup.ps1"]
    enable-test-automation-ps1["Enable-TestAutomation.ps1"]
    test-lab-storage-setup-psm1["Lab storage setup"]
    test-service["Service launchers"]
    test-syzygy-worker-psm1["Worker enrollment"]
    %% Optional when the checkout and PowerShell are available
    install -.->|checks tool versions| test-requirement-ps1
    install -.->|attended macOS| enable-test-automation-ps1
    %% Optional branches selected by machine role and setup answers
    invoke-yuruna-setup-ps1 -.->|host settings| enable-test-automation-ps1
    invoke-yuruna-setup-ps1 -.->|NAS settings| test-lab-storage-setup-psm1
    invoke-yuruna-setup-ps1 -.->|standalone or lab| test-service
    invoke-yuruna-setup-ps1 -.->|worker| test-syzygy-worker-psm1
```

- **Prepare a host.** [Windows](../../install/Install-YurunaHyperVHost.ps1)
  and [Ubuntu](../../install/ubuntu.kvm.sh) print the command to apply
  host settings. An attended [macOS install](../../install/macos.utm.sh)
  runs the [platform script](../../host/macos.utm/Enable-TestAutomation.ps1)
  with `-SkipPoolStorage`. All three can run [Test-Requirement](../../automation/Test-Requirement.ps1).
  [Invoke-YurunaSetup](../../install/Invoke-YurunaSetup.ps1) can also apply settings
  through the [platform dispatcher](../../test/lab/Enable-TestAutomation.ps1).
- **Run a lab.** [Local shares](../../test/lab/New-LocalLabStorage.ps1) and
  [NAS settings](../../test/modules/Test.LabStorageSetup.psm1) supply storage.
  [Start-Syzygy](../../test/lab/Start-Syzygy.ps1) starts [discovery](../../test/service/Start-SyzygyService.ps1)
  and the [cache](../../test/service/Start-CacheVM.ps1), [stash](../../test/service/Start-StashVM.ps1),
  [pool control](../../test/service/Start-PoolControlVM.ps1), and
  [download agent](../../test/service/Start-DownloadAgentVM.ps1) VMs.
  The last three launchers use [Start-ExtensionService](../../test/service/Start-ExtensionService.ps1)
  to select a service script, such as [Invoke-DownloadAgentService](../../test/service/Invoke-DownloadAgentService.ps1).
- **Join a lab.** Setup uses [Syzygy discovery](../../test/modules/Test.SyzygyDiscovery.psm1)
  and [Join-YurunaSyzygy](../../test/modules/Test.SyzygyWorker.psm1).
  Follow the [worker exchange](03-data-flows.md#pool-worker-join) to see
  which settings come from the lab.

## Deploy engine

Read the three rows in phase order. Each entry point calls its publisher
independently. The [website guest script](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/ubuntu.server.26/ubuntu.server.26.workload.k8s.website.sh)
supplies the order for the [example deployment](03-data-flows.md#three-phase-deployment).

```mermaid
flowchart LR
    deploy-resource-ps1["Deploy-Resource.ps1"]
    publish-component-ps1["Publish-Component.ps1"]
    deploy-workload-ps1["Deploy-Workload.ps1"]
    yuruna-resource-psm1["Yuruna.Resource"]
    yuruna-component-psm1["Yuruna.Component"]
    yuruna-workload-psm1["Yuruna.Workload"]
    yuruna-deployment-phase-ledger-psm1["Deployment phase ledger"]
    deploy-resource-ps1 -->|Publish-ResourceList| yuruna-resource-psm1
    publish-component-ps1 -->|Publish-ComponentList| yuruna-component-psm1
    deploy-workload-ps1 -->|Publish-WorkloadList| yuruna-workload-psm1
    yuruna-resource-psm1 -->|resources| yuruna-deployment-phase-ledger-psm1
    yuruna-component-psm1 -->|components| yuruna-deployment-phase-ledger-psm1
    yuruna-workload-psm1 -->|workloads| yuruna-deployment-phase-ledger-psm1
```

| Command | What the publisher does |
| --- | --- |
| [Deploy-Resource](../../automation/Deploy-Resource.ps1) | [Yuruna.Resource](../../automation/Yuruna.Resource.psm1) searches project templates first, falls back to [shared templates](../../global/resources/), and writes `resources.output.yml` beside the phase inputs. |
| [Publish-Component](../../automation/Publish-Component.ps1) | [Yuruna.Component](../../automation/Yuruna.Component.psm1) expands resource outputs, builds and tags the image, resolves [registry login](../../automation/Yuruna.Component.Registry.psm1) when needed, and records the pushed references. |
| [Deploy-Workload](../../automation/Deploy-Workload.ps1) | [Yuruna.Workload](../../automation/Yuruna.Workload.psm1) uses the outputs and the selected [deployment kind](../../automation/Yuruna.DeploymentKind.psm1) to run chart, `kubectl`, Helm, or shell steps. |

The [ledger](../../automation/Yuruna.DeploymentPhaseLedger.psm1) records
outcomes in `.yuruna/<config>/deploy-ledger.json` under the project root.
After a later phase fails, an earlier success can be reused once if the
input hash matches and the output check passes. Resources check files
and work directories. Components check image availability. Workloads
run again. If the ledger cannot be read, the publisher runs the phase.

[Invoke-Yuruna](../../automation/Invoke-Yuruna.ps1) dispatches the same
publishers and supports [validation](../../automation/Test-DeploymentConfig.ps1),
[requirements](../../automation/Test-Requirement.ps1), and
[cleanup](../../automation/Remove-DeploymentResource.ps1). The optional
[framework MCP server](../../test/service/Start-FrameworkMcpServer.ps1)
exposes the scripts as tools.

## Test harness

The supervisor stays resident. Each cycle normally gets a fresh worker
and a separate inner process. This distinction matters when a worker
exits before reporting a result.

```mermaid
flowchart TB
    start-test-runner-ps1["Start-TestRunner.ps1"]
    invoke-cycle-worker-ps1["Invoke-CycleWorker.ps1"]
    test-runner-watchdog-psm1["Step watchdog"]
    invoke-inner-runner-ps1["Invoke-InnerRunner.ps1"]
    start-host-service-ps1["Host service"]
    test-sequence-engine-psm1["Sequence engine"]
    test-notify-psm1["Notifications"]
    start-test-runner-ps1 -->|dispatches cycle| invoke-cycle-worker-ps1
    invoke-cycle-worker-ps1 -->|arms| test-runner-watchdog-psm1
    invoke-cycle-worker-ps1 -->|starts| invoke-inner-runner-ps1
    test-runner-watchdog-psm1 -->|checks progress| invoke-inner-runner-ps1
    %% Optional services, sequences and alert delivery
    invoke-inner-runner-ps1 -.->|ensures running| start-host-service-ps1
    invoke-inner-runner-ps1 -.->|executes steps| test-sequence-engine-psm1
    invoke-inner-runner-ps1 -.->|eligible failures| test-notify-psm1
```

1. [Start-RunnerConsole](../../test/Start-RunnerConsole.ps1) can launch
   [Start-TestRunner](../../test/Start-TestRunner.ps1). Its [outer runner](../../test/modules/Test.OuterRunner.psm1)
   dispatches [Invoke-CycleWorker](../../test/modules/Invoke-CycleWorker.ps1).
   The worker calls `Invoke-RunnerOuterCycle`, which manages the
   [watchdog](../../test/modules/Test.RunnerWatchdog.psm1) and the
   [inner process](../../test/modules/Invoke-InnerRunner.ps1).
2. The [inner runner](../../test/modules/Test.InnerRunner.psm1) checks the
   [host service](../../test/service/Start-HostService.ps1) when enabled
   and loads the [sequence plan](../../test/modules/Test.SequencePlanner.psm1).
   The [HTTP listener](../../test/service/Start-HostServiceListener.ps1)
   serves status and guest requests. [Notification thresholds](../../test/modules/Test.Notify.psm1)
   control alerts. The [lifecycle views](04-lifecycle-state.md) explain
   when the runner keeps a VM for diagnosis.
3. [Guest startup](../../test/modules/Test.GuestStartup.psm1) and
   [workload execution](../../test/modules/Test.GuestWorkload.psm1)
   both call `Invoke-GuestSequenceList` in the [sequence engine](../../test/modules/Test.SequenceEngine.psm1).
   [Step handlers](../../test/modules/Test.SequenceHandler.psm1) use
   [OCR](../../test/modules/Test.OcrEngine.psm1), [SSH](../../test/modules/Test.Ssh.psm1),
   or a [browser session](../../test/modules/Test.WebSession.psm1) as needed.

[Invoke-ProjectCycle](../../test/Invoke-ProjectCycle.ps1) uses the same
dispatcher for a single cycle and returns its exit code to the caller.
The optional [workload MCP server](../../test/service/Start-WorkloadMcpServer.ps1)
exposes sequence execution through a [session worker](../../test/service/Start-WorkloadSessionWorker.ps1).

## Providers

[Host bootstrap](../../test/modules/Test.HostBootstrap.psm1) imports one
driver. Each implements the same [contract](../../host/Yuruna.Host.Contract.psm1)
for VM lifecycle, snapshots, console input, screenshots, image acquisition,
and address discovery. For `New-YurunaVM`, the drivers delegate to
[Invoke-GuestVMBuilder](../../host/modules/Yuruna.HostProvision.psm1).

```mermaid
flowchart TB
    test-host-bootstrap-psm1["Host bootstrap"]
    windows-hyper-v["Windows Hyper-V"]
    ubuntu-kvm["Ubuntu KVM"]
    macos-utm["macOS UTM"]
    yuruna-host-provision-psm1["Guest builder dispatch"]
    host-vmconfig["VM seeds"]
    guest["Guest scripts"]
    %% Optional alternatives selected by host platform
    test-host-bootstrap-psm1 -.-> windows-hyper-v
    test-host-bootstrap-psm1 -.-> ubuntu-kvm
    test-host-bootstrap-psm1 -.-> macos-utm
    windows-hyper-v -->|New-YurunaVM| yuruna-host-provision-psm1
    ubuntu-kvm -->|New-YurunaVM| yuruna-host-provision-psm1
    macos-utm -->|New-YurunaVM| yuruna-host-provision-psm1
    %% Optional Ubuntu guest path
    yuruna-host-provision-psm1 -.->|builder renders| host-vmconfig
    host-vmconfig -.->|enables script fetch| guest
```

For [Hyper-V](../../host/windows.hyper-v/modules/Yuruna.Host.psm1),
[KVM](../../host/ubuntu.kvm/modules/Yuruna.Host.psm1), and
[UTM](../../host/macos.utm/modules/Yuruna.Host.psm1), the host directory
and guest key select a `New-GuestVM.ps1` script. The guest families
differ in how they get their first instructions.

| Guest family | First instructions |
| --- | --- |
| [Amazon Linux 2023](../../guest/amazon.linux.2023/) | The builder combines the [cloud-init base](../../host/vmconfig/amazon.linux.2023.base.user-data) with the host overlay, for example [KVM](../../host/vmconfig/amazon.linux.2023.kvm.overlay.yml). |
| Ubuntu Server [24](../../guest/ubuntu.server.24/) and [26](../../guest/ubuntu.server.26/) | The [KVM entry point for 26](../../host/ubuntu.kvm/guest.ubuntu.server.26/New-GuestVM.ps1) passes the release to the [shared builder](../../host/ubuntu.kvm/modules/New-UbuntuServerVM.ps1). The [Ubuntu seed](../../host/vmconfig/ubuntu.server.base.user-data) installs [fetch-and-execute](../../automation/fetch-and-execute.sh). |
| [Windows 11](../../guest/windows.11/) | The [KVM builder](../../host/ubuntu.kvm/guest.windows.11/New-GuestVM.ps1) uses [guest seed helpers](../../automation/Yuruna.GuestSeed.psm1) to embed the [bootstrap](../../automation/Initialize-WindowsGuest.ps1) in the [answer file](../../host/ubuntu.kvm/guest.windows.11/vmconfig/autounattend.xml). |
| [macOS 26](../../guest/macos.26/) | The [UTM builder](../../host/macos.utm/guest.macos.26/New-GuestVM.ps1) restores the guest. Setup Assistant precedes the guest scripts. |

The [seed directory](../../host/vmconfig/) also contains separate bases
and host overlays for the four [lab service VMs](06-deployment.md#syzygy-discovery-and-services).

## Project data

A sequence name selects a test. A project root and configuration subfolder
select a deployment. The website example connects these two lookups.

```mermaid
flowchart TB
    test-runner-yml["test/test.runner.yml"]
    example["Example projects"]
    template["Starter project"]
    config["config"]
    resources["resources"]
    components["components"]
    workloads["workloads"]
    %% Optional project sequence alongside framework sequences
    test-runner-yml -.->|website sequence| example
    example -->|deployable examples| config
    template -->|starter files| config
    %% Optional project override of a shared template
    config -.->|project templates| resources
    config -->|build contexts| components
    config -->|deployment assets| workloads
```

The [runner file](https://github.com/alissonsol/yuruna-project/blob/main/test/test.runner.yml)
lists a [Windows sequence](../../test/sequences/workload.guest.windows.11.yml)
from the framework and a [website sequence](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/workload.guest.ubuntu.server.26.k8s.website.yml)
from the project. The [resolver](../../test/modules/Test.SequenceResolve.psm1)
searches project `test/` directories before [framework sequences](../../test/sequences/).
Within each group it tries the host-specific filename first.

[Website](https://github.com/alissonsol/yuruna-project/tree/main/example/website),
[Text-to-SQL](https://github.com/alissonsol/yuruna-project/tree/main/example/text-to-sql),
and the [starter template](https://github.com/alissonsol/yuruna-project/tree/main/template)
have deployment inputs. The [nested host example](https://github.com/alissonsol/yuruna-project/blob/main/example/nested.host/test/install-yuruna.sh)
instead verifies and runs the Ubuntu installer.

| Website input | Reference to follow |
| --- | --- |
| [resources.yml](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/resources.yml) | The [project resources directory](https://github.com/alissonsol/yuruna-project/tree/main/example/website/resources) has no matching template, so `localhost/registry` and `localhost/context-copy` resolve in the [framework](../../global/resources/localhost/). |
| [components.yml](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/components.yml) | `buildPath` selects the [website build context](https://github.com/alissonsol/yuruna-project/tree/main/example/website/components/frontend/website). |
| [workloads.yml](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/workloads.yml) | The workload deploys the image through a [chart](https://github.com/alissonsol/yuruna-project/tree/main/example/website/workloads/frontend/website). See the [field relationships](05-data-model.md#phase-records-and-references). |

## Shared modules

Follow the runtime imports down to the catalog reader. The compiler
writes the same artifacts that the reader loads.

```mermaid
flowchart TB
    yuruna-configuration-psm1["Managed configuration"]
    yuruna-common-psm1["Common helpers"]
    yuruna-retry-psm1["Tool retries"]
    yuruna-globalization-psm1["Operator messages"]
    test-catalog-psm1["Catalog reader"]
    globalization-generated["Compiled catalogs"]
    build-message-catalog-ps1["Build-MessageCatalog.ps1"]
    yuruna-configuration-psm1 -->|imports| yuruna-common-psm1
    yuruna-configuration-psm1 -->|imports| yuruna-globalization-psm1
    yuruna-common-psm1 -->|imports| yuruna-globalization-psm1
    yuruna-retry-psm1 -->|imports| yuruna-globalization-psm1
    yuruna-globalization-psm1 -->|looks up key| test-catalog-psm1
    test-catalog-psm1 -->|reads| globalization-generated
    build-message-catalog-ps1 -->|writes| globalization-generated
```

[Configuration](../../automation/Yuruna.Configuration.psm1) owns paths
for managed settings and the host vault. [Common helpers](../../automation/Yuruna.Common.psm1)
provide privilege prompts and process controls. [Tool retries](../../automation/Yuruna.Retry.psm1)
apply capped backoff. All three import [operator messages](../../automation/Yuruna.Globalization.psm1),
which resolve a [locale](../../test/modules/Test.Locale.psm1) and call
the [catalog reader](../../test/modules/Test.Catalog.psm1). Scripts can
inspect [result manifests](../../automation/Yuruna.Result.psm1) independently
of the operator's language.

[Build-MessageCatalog](../../tools/Build-MessageCatalog.ps1) produces the
[compiled catalogs](../../globalization/generated/). [Update-EmbeddedCatalog](../../tools/Update-EmbeddedCatalog.ps1)
packages messages for standalone scripts. The [globalization views](07-globalization.md)
trace message selection at each boundary.

## External services

Each website configuration pairs a cluster with an image source.
The arrows point from the cluster to the registry it pulls from.

```mermaid
flowchart TB
    global-resources["Resource templates"]
    localhost-context-copy["Local cluster"]
    aws-eks-cluster["Amazon EKS"]
    azure-aks-cluster["Azure Kubernetes Service"]
    localhost-registry["Local registry"]
    aws-registry["Amazon ECR"]
    azure-registry["Azure Container Registry"]
    %% Optional alternatives selected by configuration subfolder
    global-resources -.->|localhost| localhost-context-copy
    global-resources -.->|aws| aws-eks-cluster
    global-resources -.->|azure| azure-aks-cluster
    localhost-context-copy -->|pulls images| localhost-registry
    aws-eks-cluster -->|pulls images| aws-registry
    azure-aks-cluster -->|pulls images| azure-registry
```

| Target | Cluster and image source |
| --- | --- |
| [localhost](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/resources.yml) | The [guest helper](https://github.com/alissonsol/yuruna-project/blob/main/tools/example-workload.sh) starts the registry. The templates [check the registry](../../global/resources/localhost/registry/localhost-registry.tf) and [copy an existing context](../../global/resources/localhost/context-copy/context-copy.tf). |
| [AWS](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/aws/resources.yml) | [EKS](../../global/resources/aws/eks-cluster/cluster.tf) supplies the cluster and [ECR](../../global/resources/aws/registry/registry.tf) the repository. |
| [Azure](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/azure/resources.yml) | The configuration also creates a resource group for [AKS](../../global/resources/azure/aks-cluster/cluster.tf) and [Azure Container Registry](../../global/resources/azure/registry/registry.tf). |

The [credential providers](../../automation/Yuruna.CredentialProvider.psm1)
also support Google Artifact Registry, Docker Hub, and generic Docker login.
GCP provisioning is [planned](../architecture.md#three-capabilities).
The [deployment views](06-deployment.md) cover additional dependencies
such as [image publishers](../../host/modules/Yuruna.UbuntuImage.psm1),
[Git sources](../../test/modules/Test.SourceSelection.psm1), and
[network shares](../../test/modules/Test.PoolStorage.psm1).

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.14

[Architecture](../architecture.md) | [Design overview](README.md)
