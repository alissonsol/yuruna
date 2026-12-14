# Component breakdown

Use these seven views to find the script or module responsible for each [context box](01-context-and-components.md).

Arrows show calls, dependencies, or the movement of an input. Dashed links identify
conditional paths. A box can group related scripts,
such as the OS installers or the service launchers.

## Provisioning

Choose an installer by operating system and a setup path by machine role.
A machine joining a lab gets its settings from an existing Syzygy.

```mermaid
flowchart LR
    install["OS installers"]
    test-requirement-ps1["Test-Requirement.ps1"]
    setup-ps1["setup.ps1"]
    enable-test-automation-ps1["Enable-TestAutomation.ps1"]
    test-lab-storage-setup-psm1["Lab storage"]
    test-service["Service launchers"]
    test-syzygy-worker-psm1["Worker enrollment"]
    install -->|checks minimum versions| test-requirement-ps1
    %% optional: only the attended Mac installer runs the settings script
    install -.->|attended macOS| enable-test-automation-ps1
    %% optional: setup branches depend on role and operator choices
    setup-ps1 -.->|host settings| enable-test-automation-ps1
    setup-ps1 -.->|local or NAS| test-lab-storage-setup-psm1
    setup-ps1 -.->|standalone or lab| test-service
    setup-ps1 -.->|worker| test-syzygy-worker-psm1
```

- The [Windows](../../install/windows.hyper-v.ps1) and [Ubuntu](../../install/ubuntu.kvm.sh)
  installers print a command for applying host settings. The attended
  [macOS installer](../../install/macos.utm.sh) invokes the
  [Mac script](../../host/macos.utm/Enable-TestAutomation.ps1) itself.
  All three use [Test-Requirement](../../automation/Test-Requirement.ps1).
- [Setup](../../install/setup.ps1) selects the platform through
  [Enable-TestAutomation](../../test/lab/Enable-TestAutomation.ps1).
  The platform scripts share [Yuruna.HostSetup](../../automation/Yuruna.HostSetup.psm1).
  The [worker branch](../../test/modules/Test.SyzygyWorker.psm1) uses
  [discovery](../../test/modules/Test.SyzygyDiscovery.psm1) before enrollment.
- [Local SMB setup](../../test/lab/New-LocalLabStorage.ps1) and
  [NAS setup](../../test/modules/Test.LabStorageSetup.psm1) provide storage.
  [Start-Syzygy](../../test/lab/Start-Syzygy.ps1) uses the
  [service launchers](../../test/service/) to bring up the caching proxy,
  stash service, pool control service, and download agent. A standalone host can
  opt into the download agent separately.

## Deploy engine

Each command calls one publisher. The three publishers use the same
[deployment phase ledger](../../automation/Yuruna.DeployLedger.psm1) under
`.yuruna/<config>/deploy-ledger.json` in the project.

```mermaid
flowchart LR
    set-resource-ps1["Set-Resource.ps1"]
    set-component-ps1["Set-Component.ps1"]
    set-workload-ps1["Set-Workload.ps1"]
    yuruna-resource-psm1["Yuruna.Resource"]
    yuruna-component-psm1["Yuruna.Component"]
    yuruna-workload-psm1["Yuruna.Workload"]
    yuruna-deploy-ledger-psm1["Deployment phase ledger"]
    set-resource-ps1 -->|Publish-ResourceList| yuruna-resource-psm1
    set-component-ps1 -->|Publish-ComponentList| yuruna-component-psm1
    set-workload-ps1 -->|Publish-WorkloadList| yuruna-workload-psm1
    yuruna-resource-psm1 --> yuruna-deploy-ledger-psm1
    yuruna-component-psm1 --> yuruna-deploy-ledger-psm1
    yuruna-workload-psm1 --> yuruna-deploy-ledger-psm1
```

| Entry point | Publisher and evidence |
| --- | --- |
| [Set-Resource](../../automation/Set-Resource.ps1) | [Yuruna.Resource](../../automation/Yuruna.Resource.psm1) searches the project's `resources/` before [shared templates](../../global/resources/). It writes `resources.output.yml` in the configuration directory. |
| [Set-Component](../../automation/Set-Component.ps1) | [Yuruna.Component](../../automation/Yuruna.Component.psm1) expands those outputs, builds and tags the image, resolves [registry login](../../automation/Yuruna.Component.Registry.psm1) when needed, and records pushed references. |
| [Set-Workload](../../automation/Set-Workload.ps1) | [Yuruna.Workload](../../automation/Yuruna.Workload.psm1) reads the resource outputs and uses the [deployment kind](../../automation/Yuruna.DeploymentKind.psm1) to select a chart, `kubectl`, Helm, or shell operation. |

After a later phase fails, the ledger can reuse a successful earlier phase
once. Its input hash must match and its outputs must still be present.
Resources check the output file and work directories. Components check
the registry. Workloads run again.

The [CLI](../../automation/yuruna.ps1) also dispatches
[validation](../../automation/Test-Configuration.ps1), requirement checks,
and [cleanup](../../automation/Invoke-Clear.ps1). The optional
[automation MCP server](../../test/service/Start-McpServer.ps1) launches the
commands in separate processes. The [deployment sequence](03-data-flows.md#three-phase-deployment)
shows how the website orders its calls.

## Test harness

The outer runner stays open while each cycle loads fresh code. The
cycle worker supervises the inner process and returns the outcome.

```mermaid
flowchart TB
    start-test-runner-ps1["Outer runner"]
    invoke-cycle-worker-ps1["Cycle worker"]
    test-runner-watchdog-psm1["Step watchdog"]
    invoke-test-runner-inner-loop-ps1["Inner runner"]
    test-sequence-engine-psm1["Sequence engine"]
    start-host-service-ps1["Host service"]
    test-notify-psm1["Notifications"]
    start-test-runner-ps1 -->|dispatches cycle| invoke-cycle-worker-ps1
    invoke-cycle-worker-ps1 -->|arms| test-runner-watchdog-psm1
    invoke-cycle-worker-ps1 -->|starts| invoke-test-runner-inner-loop-ps1
    test-runner-watchdog-psm1 -->|checks heartbeat| invoke-test-runner-inner-loop-ps1
    %% optional: service settings, plan and alert thresholds control these calls
    invoke-test-runner-inner-loop-ps1 -.->|ensures running| start-host-service-ps1
    invoke-test-runner-inner-loop-ps1 -.->|guest steps| test-sequence-engine-psm1
    invoke-test-runner-inner-loop-ps1 -.->|eligible failures| test-notify-psm1
```

1. [Start-Runner](../../test/Start-Runner.ps1) forwards arguments to
   [Start-TestRunner](../../test/Start-TestRunner.ps1). Its
   [outer loop](../../test/modules/Test.RunnerOuterLoop.psm1) dispatches
   [Invoke-CycleWorker](../../test/modules/Invoke-CycleWorker.ps1). The worker
   calls `Invoke-RunnerOuterCycle`, which arms the [watchdog](../../test/modules/Test.RunnerWatchdog.psm1)
   and supervises [the inner process](../../test/modules/Invoke-TestRunnerInnerLoop.ps1).
2. The [inner loop](../../test/modules/Test.RunnerInnerLoop.psm1) loads the
   [plan](../../test/modules/Test.SequencePlanner.psm1). [Guest startup](../../test/modules/Test.Start-GuestOS.psm1)
   and [workload execution](../../test/modules/Test.Start-GuestWorkload.psm1)
   pass sequence lists to `Invoke-GuestSequenceList` in the
   [sequence engine](../../test/modules/Test.SequenceEngine.psm1). Its
   [step handlers](../../test/modules/Test.SequenceHandler.psm1) include
   [OCR](../../test/modules/Test.OcrEngine.psm1), [SSH](../../test/modules/Test.Ssh.psm1)
   and [browser](../../test/modules/Test.WebSession.psm1) operations.
3. [Host service startup](../../test/service/Start-HostService.ps1) loads the
   [HTTP runtime](../../test/service/Invoke-HostServiceRuntime.ps1) for status
   and guest requests. Both loops can send [notifications](../../test/modules/Test.Notify.psm1).
   For evidence after a stall, follow [failure and recovery](04-lifecycle-state.md).

The optional [workload MCP server](../../test/service/Start-WorkloadMcpServer.ps1)
exposes sequence execution through a [session worker](../../test/service/Invoke-WorkloadSession.ps1).

## Providers

The [host bootstrap](../../test/modules/Test.HostBootstrap.psm1) imports one
driver. Each driver checks the same [contract](../../host/Yuruna.Host.Contract.psm1)
and dispatches `New-VM` through [Invoke-PerGuestNewVM](../../host/modules/Yuruna.HostProvision.psm1).

```mermaid
flowchart TB
    test-host-bootstrap-psm1["Host bootstrap"]
    windows-hyper-v["Windows Hyper-V"]
    ubuntu-kvm["Ubuntu KVM"]
    macos-utm["macOS UTM"]
    yuruna-host-provision-psm1["Guest builder dispatch"]
    host-vmconfig["VM seeds"]
    guest["Guest scripts"]
    %% optional: only the driver for this host loads
    test-host-bootstrap-psm1 -.-> windows-hyper-v
    test-host-bootstrap-psm1 -.-> ubuntu-kvm
    test-host-bootstrap-psm1 -.-> macos-utm
    windows-hyper-v --> yuruna-host-provision-psm1
    ubuntu-kvm --> yuruna-host-provision-psm1
    macos-utm --> yuruna-host-provision-psm1
    %% optional: the following path illustrates an Ubuntu guest
    yuruna-host-provision-psm1 -.->|builder renders| host-vmconfig
    host-vmconfig -.->|enables script fetch| guest
```

The [Hyper-V](../../host/windows.hyper-v/modules/Yuruna.Host.psm1),
[KVM](../../host/ubuntu.kvm/modules/Yuruna.Host.psm1), and
[UTM](../../host/macos.utm/modules/Yuruna.Host.psm1) drivers expose VM
lifecycle, snapshots, console input, screenshots, image acquisition, and
address discovery. A guest key selects a builder under the driver directory.

| Guest family | How it starts |
| --- | --- |
| [Amazon Linux 2023](../../guest/amazon.linux.2023/) | The [cloud-init base](../../host/vmconfig/amazon.linux.2023.base.user-data) combines with the host overlay. |
| [Ubuntu Server 24](../../guest/ubuntu.server.24/) and [26](../../guest/ubuntu.server.26/) | Both releases use a shared builder per provider, such as [KVM's](../../host/ubuntu.kvm/modules/New-UbuntuServerVM.ps1). The [Ubuntu seed](../../host/vmconfig/ubuntu.server.base.user-data) installs [fetch-and-execute](../../automation/fetch-and-execute.sh) for later steps. |
| [Windows 11](../../guest/windows.11/) | The [Windows builder on KVM](../../host/ubuntu.kvm/guest.windows.11/New-VM.ps1) prepares an answer file and [guest bootstrap](../../automation/windows-guest-bootstrap.ps1). |
| [macOS 26](../../guest/macos.26/) | Only the [UTM builder](../../host/macos.utm/guest.macos.26/New-VM.ps1) restores this guest. Setup Assistant precedes the guest scripts. |

The four service VM families have their own [seed files](../../host/vmconfig/).
See the [topology](06-deployment.md) for their network placement.

## Project data

The runner resolves sequence names. A deployment instead starts with a
project root and a configuration subfolder. Both can refer to the same example.

```mermaid
flowchart TB
    test-runner-yml["test/test.runner.yml"]
    example["Example projects"]
    template["Starter project"]
    config["config"]
    resources["resources"]
    components["components"]
    workloads["workloads"]
    %% optional: a plan can also select a framework sequence
    test-runner-yml -.->|website sequence| example
    example -->|deployable examples| config
    template -->|starter files| config
    %% optional: project templates take precedence over shared templates
    config -.->|project templates| resources
    config -->|build contexts| components
    config -->|deployment assets| workloads
```

The [runner file](https://github.com/alissonsol/yuruna-project/blob/main/test/test.runner.yml)
selects a [framework Windows sequence](../../test/sequences/workload.guest.windows.11.yml)
and a [project website sequence](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/workload.guest.ubuntu.server.26.k8s.website.yml).
The [resolver](../../test/modules/Test.SequenceResolve.psm1) searches project
test directories before [framework sequences](../../test/sequences/). Within
each group it tries a host-specific filename first.

[Website](https://github.com/alissonsol/yuruna-project/tree/main/example/website),
[Text-to-SQL](https://github.com/alissonsol/yuruna-project/tree/main/example/text-to-sql),
and [the template](https://github.com/alissonsol/yuruna-project/tree/main/template)
are project roots. The [nested host installer](https://github.com/alissonsol/yuruna-project/blob/main/example/nested.host/test/install-yuruna.sh)
verifies and runs the Ubuntu installer. To trace a website deployment, open these
[configuration records](05-data-model.md) in order.

| File | Reference to follow |
| --- | --- |
| [resources.yml](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/resources.yml) | `localhost/registry` and `localhost/context-copy` resolve in the [framework](../../global/resources/localhost/) when the [project resources](https://github.com/alissonsol/yuruna-project/tree/main/example/website/resources) supply no matching template. |
| [components.yml](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/components.yml) | `buildPath` points into the [image build context](https://github.com/alissonsol/yuruna-project/tree/main/example/website/components/frontend/website). |
| [workloads.yml](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/workloads.yml) | The chart deploys the image using [website templates](https://github.com/alissonsol/yuruna-project/tree/main/example/website/workloads/frontend/website). |

## Shared modules

A setting, retry message, and translated prompt can all reach the same
catalog. This view separates callers at runtime from the tools that build
their inputs.

```mermaid
flowchart TB
    yuruna-configuration-psm1["Managed configuration"]
    yuruna-common-psm1["Common helpers"]
    yuruna-retry-psm1["Tool retries"]
    yuruna-globalization-psm1["Operator messages"]
    test-catalog-psm1["Catalog reader"]
    globalization-generated["Compiled catalogs"]
    invoke-catalog-compile-ps1["Catalog compiler"]
    yuruna-configuration-psm1 -->|imports| yuruna-common-psm1
    yuruna-common-psm1 -->|imports| yuruna-globalization-psm1
    yuruna-retry-psm1 -->|imports| yuruna-globalization-psm1
    yuruna-globalization-psm1 -->|looks up key| test-catalog-psm1
    test-catalog-psm1 -->|reads| globalization-generated
    invoke-catalog-compile-ps1 -->|writes| globalization-generated
```

[Configuration](../../automation/Yuruna.Configuration.psm1) owns the paths
for settings and the authentication vault. [Common helpers](../../automation/Yuruna.Common.psm1)
include privilege prompts and process controls. [Retries](../../automation/Yuruna.Retry.psm1)
redact secrets in tool output. Both use [operator messages](../../automation/Yuruna.Globalization.psm1),
which resolve a [locale](../../test/modules/Test.Locale.psm1) and call
[the catalog reader](../../test/modules/Test.Catalog.psm1). Callers can
inspect [result manifests](../../automation/Yuruna.Result.psm1) without
parsing the translated text.

The [compiler](../../tools/Invoke-CatalogCompile.ps1) produces
[generated catalogs](../../globalization/generated/). The [embedding tool](../../tools/Invoke-CatalogEmbed.ps1)
bundles messages with standalone runtimes. See [globalization](07-globalization.md).
Separately, [workflow synchronization](../../tools/Sync-GuestWorkflows.py)
pins checksums of [shared Ubuntu scripts](../../guest/shared/) in release
wrappers such as [Ubuntu 26 Kubernetes](../../guest/ubuntu.server.26/ubuntu.server.26.k8s.sh).

## External services

Follow the selected template to its cluster and registry. The pairs below
represent the website's three target configurations.

```mermaid
flowchart TB
    global-resources["Resource templates"]
    localhost-context-copy["Local cluster"]
    aws-eks-cluster["Amazon EKS"]
    azure-aks-cluster["Azure Kubernetes Service"]
    localhost-registry["Local registry"]
    aws-registry["Amazon ECR"]
    azure-registry["Azure Container Registry"]
    %% optional: the requested target selects one cluster and registry pair
    global-resources -.->|localhost| localhost-context-copy
    global-resources -.->|aws| aws-eks-cluster
    global-resources -.->|azure| azure-aks-cluster
    localhost-context-copy -.->|pulls images| localhost-registry
    aws-eks-cluster -.->|pulls images| aws-registry
    azure-aks-cluster -.->|pulls images| azure-registry
```

| Target | Cluster and image source |
| --- | --- |
| [localhost](https://github.com/alissonsol/yuruna-project/tree/main/example/website/config/localhost) | The [guest helper](https://github.com/alissonsol/yuruna-project/blob/main/tools/example-workload.sh) prepares a container registry. The templates [check it](../../global/resources/localhost/registry/localhost-registry.tf) and [copy an existing context](../../global/resources/localhost/context-copy/context-copy.tf). |
| [AWS](https://github.com/alissonsol/yuruna-project/tree/main/example/website/config/aws) | [EKS](../../global/resources/aws/eks-cluster/cluster.tf) and [ECR](../../global/resources/aws/registry/registry.tf) supply the cluster and repository. |
| [Azure](https://github.com/alissonsol/yuruna-project/tree/main/example/website/config/azure) | [AKS](../../global/resources/azure/aks-cluster/cluster.tf) and [Azure Container Registry](../../global/resources/azure/registry/registry.tf) supply the cluster and registry. |

The [credential providers](../../automation/Yuruna.CredentialProvider.psm1)
also recognize Google Artifact Registry, Docker Hub, and generic Docker
registries. GCP provisioning remains [planned](../architecture.md#three-capabilities).
Other external dependencies include [image publishers](../../host/modules/Yuruna.UbuntuImage.psm1),
[Git sources](../../test/modules/Test.SourceSelection.psm1),
[network shares](../../test/modules/Test.PoolStorage.psm1) and
[notification transports](../../test/extension/notification/default.psm1).
The [deployment views](06-deployment.md) locate them on the network.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.13

[Architecture](../architecture.md) | [Design overview](README.md)
