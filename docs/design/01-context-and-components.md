# Context and components

Follow a project from its runner file to a guest, or start at a deployment command and follow its inputs to the target cluster.

The [architecture](../architecture.md) describes the system model. Follow
the [setup command](../../install/Invoke-YurunaSetup.ps1) or the
[project runner file](https://github.com/alissonsol/yuruna-project/blob/main/test/test.runner.yml)
from the top of the diagram. Each box expands into a
[component diagram](02-component-breakdown.md). Dashed arrows depend on
the machine role, available media, or selected workload.

```mermaid
flowchart TB
    subgraph install["Provisioning"]
    end
    subgraph automation["Deploy engine"]
    end
    subgraph test["Test harness"]
    end
    subgraph host["Providers"]
    end
    subgraph yuruna-project["Project data"]
    end
    subgraph yuruna-common-psm1["Shared modules"]
    end
    subgraph global-resources["External services"]
    end
    %% Optional host settings and runner handoff
    install -.->|configures host| host
    install -.->|offers runner command| test
    yuruna-project -->|supplies sequences| test
    yuruna-project -->|supplies phase files| automation
    test -->|controls VMs| host
    %% Optional deployment from a project guest script
    test -.->|runs guest deployment| automation
    test -->|reads settings| yuruna-common-psm1
    automation -->|uses tool retries| yuruna-common-psm1
    %% Optional network dependencies
    host -.->|downloads images| global-resources
    automation -.->|publishes images| global-resources
```

## Follow the website example

1. **Select the guest.** The companion [runner file](https://github.com/alissonsol/yuruna-project/blob/main/test/test.runner.yml)
   lists two sequences. The [website sequence](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/workload.guest.ubuntu.server.26.k8s.website.yml)
   declares `start.guest.ubuntu.server.26` as a prerequisite. The
   [planner](../../test/modules/Test.SequencePlanner.psm1) resolves the plan
   and the [inner runner](../../test/modules/Test.InnerRunner.psm1) calls
   the host driver to create the VM.
2. **Run the deployment.** The sequence uses [fetch-and-execute](../../automation/fetch-and-execute.sh)
   to run the [Kubernetes installer](../../guest/ubuntu.server.26/ubuntu.server.26.k8s.sh)
   and the [website script](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/ubuntu.server.26/ubuntu.server.26.workload.k8s.website.sh)
   inside that VM. The script prepares a registry and invokes the
   [three deployment commands](03-data-flows.md#three-phase-deployment)
   with `website localhost`. Here `localhost` is the guest.
3. **Check the result.** The sequence runs the [HTTP probe](../../test/test-localhost.sh)
   and waits for `200 OK` on the guest console. A successful
   [phase record](05-data-model.md#generated-phase-data) tells you the
   deployment command succeeded. The [guest cycle](03-data-flows.md#guest-cycle)
   also checks whether the application answered and the runner saw the result.

## Where the responsibilities live

| Component | Source and responsibility |
| --- | --- |
| [Provisioning](02-component-breakdown.md#provisioning) | The [installers](../../install/) prepare the platform. [Setup](../../install/Invoke-YurunaSetup.ps1) selects a standalone host, lab, or worker role. |
| [Deploy engine](02-component-breakdown.md#deploy-engine) | [Invoke-Yuruna](../../automation/Invoke-Yuruna.ps1) lets an operator call a single publisher directly, independently of the runner. |
| [Test harness](02-component-breakdown.md#test-harness) | [Start-TestRunner](../../test/Start-TestRunner.ps1) supervises cycles. [Service launchers](../../test/service/) also support a lab running between cycles. |
| [Providers](02-component-breakdown.md#providers) | The [host contract](../../host/Yuruna.Host.Contract.psm1) defines VM operations. [Guest scripts](../../guest/) run inside the resulting machines. |
| [Project data](02-component-breakdown.md#project-data) | The [project checkout](https://github.com/alissonsol/yuruna-project) supplies sequences, [configuration](https://github.com/alissonsol/yuruna-project/tree/main/example/website/config), build contexts, and deployment assets. |
| [Shared modules](02-component-breakdown.md#shared-modules) | [Configuration](../../automation/Yuruna.Configuration.psm1), [common helpers](../../automation/Yuruna.Common.psm1), and [retries](../../automation/Yuruna.Retry.psm1) serve multiple commands. |
| [External services](02-component-breakdown.md#external-services) | [Image acquisition](../../host/modules/Yuruna.Image.psm1), [resource templates](../../global/resources/), and [registry login](../../automation/Yuruna.Component.Registry.psm1) select the network dependencies. |

A component can span machines. For example, the harness starts a
[host service](../../test/service/Start-HostService.ps1) on the hypervisor
and can launch a [caching proxy](../../test/service/Start-CacheVM.ps1)
in its own VM. Use the [deployment topology](06-deployment.md) to locate
the endpoints.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.14

[Architecture](../architecture.md) | [Design overview](README.md)
