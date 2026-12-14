# Context and components

Trace who selects a workload, who runs it, and which parts of Yuruna it can use.

The [architecture](../architecture.md) defines the system model. Here each
subgraph stands for one responsibility. Follow a solid arrow for a named
input or dependency and a dashed arrow for a path that depends on setup
or the selected workload.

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
    install -->|configures host| host
    %% optional: setup can present the runner command
    install -.->|runner handoff| test
    yuruna-project -->|sequence list| test
    yuruna-project -->|phase files| automation
    test -->|VM operations| host
    %% optional: a project script in the guest calls the deploy engine
    test -.->|guest deployment| automation
    test -->|settings and messages| yuruna-common-psm1
    automation -->|results and retries| yuruna-common-psm1
    %% optional: local media and existing resources can avoid upstream calls
    host -.->|image downloads| global-resources
    automation -.->|registry and cluster| global-resources
```

## Follow the website example

1. The project's [runner file](https://github.com/alissonsol/yuruna-project/blob/main/test/test.runner.yml)
   selects the [Ubuntu 26 website sequence](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/workload.guest.ubuntu.server.26.k8s.website.yml).
   The [planner](../../test/modules/Test.SequencePlanner.psm1) resolves the
   sequence and its prerequisites. The [inner runner](../../test/modules/Test.RunnerInnerLoop.psm1)
   issues VM operations through the selected host driver.
2. Inside the guest, the [website script](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/ubuntu.server.26/ubuntu.server.26.workload.k8s.website.sh)
   prepares a registry and calls three PowerShell commands in order. Each
   command reads the [localhost configuration](https://github.com/alissonsol/yuruna-project/tree/main/example/website/config/localhost).
   An operator can also run the commands directly from a project.
3. To locate a failure, check which handoff succeeded. A guest that never
   reaches the script leaves [runner evidence](04-lifecycle-state.md).
   Once a phase runs, its [deployment phase ledger](../../automation/Yuruna.DeployLedger.psm1)
   records the outcome under the project. See [runtime exchanges](03-data-flows.md).

## Where the responsibilities live

The [component breakdown](02-component-breakdown.md) expands these seven
groups. A directory can contribute to more than one group.

| Group | Entry point and boundary |
| --- | --- |
| [Provisioning](02-component-breakdown.md#provisioning) | [OS installers](../../install/) prepare the machine. [Setup](../../install/setup.ps1) configures a standalone host, lab, or worker. |
| [Deploy engine](02-component-breakdown.md#deploy-engine) | [`automation/yuruna.ps1`](../../automation/yuruna.ps1) dispatches a single requested operation to its publisher. |
| [Test harness](02-component-breakdown.md#test-harness) | [`Start-TestRunner.ps1`](../../test/Start-TestRunner.ps1) supervises cycles. [Service launchers](../../test/service/) also run independently of a cycle. |
| [Providers](02-component-breakdown.md#providers) | The [driver contract](../../host/Yuruna.Host.Contract.psm1) defines host operations. [Guest scripts](../../guest/) run inside the machines they create. |
| [Project data](02-component-breakdown.md#project-data) | The [companion repository](https://github.com/alissonsol/yuruna-project) supplies the plan and deployment inputs. [Project refresh](../../test/modules/Test.RunnerInnerLoop.psm1) places the selected source in `project/` for a cycle. |
| [Shared modules](02-component-breakdown.md#shared-modules) | [Managed settings](../../automation/Yuruna.Configuration.psm1), [results](../../automation/Yuruna.Result.psm1) and [retries](../../automation/Yuruna.Retry.psm1) live alongside the deploy commands. |
| [External services](02-component-breakdown.md#external-services) | [Resource templates](../../global/resources/), [registry login](../../automation/Yuruna.Component.Registry.psm1) and [image acquisition](../../host/modules/Yuruna.Image.psm1) identify the external dependencies. |

These groups describe ownership. For example, the harness includes the
[host service](../../test/service/Start-HostService.ps1) and the
[caching proxy launcher](../../test/service/Start-CachingProxyServiceVM.ps1).
The [deployment views](06-deployment.md) show which processes share a machine
and which calls cross the network.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.13

[Architecture](../architecture.md) | [Design overview](README.md)
