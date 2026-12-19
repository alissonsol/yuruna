# Context and components
This diagram shows how a host uses a project to run a test or deploy an application.

Each frame shows one entry point, example or operation for a component.
The arrows show the direction of work or data.
The links below the diagram open the components at [level 2](02-component-breakdown.md).

```mermaid
flowchart TB
    subgraph install["Provisioning"]
        invoke-yuruna-setup["Invoke-YurunaSetup"]
    end
    subgraph yuruna-project["Project data"]
        website["Website example"]
    end
    subgraph operate["Test harness"]
        start-test-runner["Start-TestRunner"]
    end
    subgraph framework-automation["Deployment engine"]
        invoke-yuruna["Resources, components, workloads"]
    end
    subgraph framework-host["Providers"]
        yuruna-host["Host and guest"]
    end
    subgraph yuruna-common["Shared modules"]
        yuruna-globalization["Yuruna.Globalization"]
    end
    subgraph framework-deployment-resources["External services"]
        registry["Clouds and registries"]
    end
    install -->|Host settings| operate
    yuruna-project -->|Test plan| operate
    yuruna-project -->|Target files| framework-automation
    operate -->|VM operations| framework-host
    operate -->|Messages| yuruna-common
    framework-automation -->|Messages| yuruna-common
    framework-automation -->|Application| framework-deployment-resources
    classDef item fill:transparent,stroke:none
    class invoke-yuruna-setup,website,start-test-runner,invoke-yuruna,yuruna-host,yuruna-globalization,registry item
```

| Component | Source paths | Function |
| --- | --- | --- |
| [Provisioning](02-component-breakdown.md#provisioning) | `install/Invoke-YurunaSetup.ps1`, `config/template/` | Set the host configuration and prepare local storage. |
| [Project data](02-component-breakdown.md#project-data) | `yuruna-project/example/website/`, `yuruna-project/template/` | Supply the application files and the test steps for the example. |
| [Test harness](02-component-breakdown.md#test-harness) | `operate/Start-TestRunner.ps1`, `framework/runner/modules/Test.OuterRunner.psm1` | Start a cycle and monitor the result. |
| [Deployment engine](02-component-breakdown.md#deployment-engine) | `framework/automation/Invoke-Yuruna.ps1` | Select the operation for each phase. |
| [Providers](02-component-breakdown.md#providers) | `framework/host/Yuruna.Host.Contract.psm1`, `framework/guest/` | Control the virtual machine (VM) and configure the guest. |
| [Shared modules](02-component-breakdown.md#shared-modules) | `framework/automation/Yuruna.Common.psm1`, `framework/automation/Yuruna.Globalization.psm1` | Supply functions and messages for the runner and deployment commands. |
| [External services](02-component-breakdown.md#external-services) | `framework/deployment/resources/`, `yuruna-project/example/website/config/` | Supply a Kubernetes cluster and an image registry. |

The host keeps its settings in `config/current/` and its credentials in `vault/current/`.
Yuruna makes `data/` for local files on the first run.
The runner gets a copy of the project in `data/work/project/`.
The deployment commands can also use a project in a different directory.

For the website example, the host driver starts the guest.
The scripts in the guest can deploy the application.
The [data flows](03-data-flows.md) show the sequence of calls.
The [deployment topology](06-deployment.md) shows which machines make the connections.

---

[Architecture](../architecture.md) · [Design overview](README.md)
