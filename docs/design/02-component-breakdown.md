# Component breakdown
This page identifies the scripts, modules and directories in each [level 1 component](01-context-and-components.md).

## Provisioning

The operator selects one installer for the host.
The operator then runs the setup command.
Setup can prepare a standalone host, join a pool or start a Syzygy lab.

```mermaid
flowchart TB
    subgraph install["Host installers"]
        install-yuruna-hyper-v-host-ps1["Install-YurunaHyperVHost.ps1"]
        ubuntu-kvm-sh["ubuntu.kvm.sh"]
        macos-utm-sh["macos.utm.sh"]
    end
    install -->|Next step| invoke-yuruna-setup["Invoke-YurunaSetup.ps1"]
    invoke-yuruna-setup -->|Host settings| test-config-yml["test.config.yml"]
    invoke-yuruna-setup -->|Local storage| data["data/"]
```

Setup reads the template and keeps the values that the operator set.
The runner reads the result from `config/current/test.config.yml`.
The `data/` directory contains local images, logs and runtime files.

**Sources**

- `install/Install-YurunaHyperVHost.ps1`, `install/ubuntu.kvm.sh`, `install/macos.utm.sh`
- `install/Invoke-YurunaSetup.ps1`, `config/template/test.config.yml.template`
- `framework/automation/Yuruna.Configuration.psm1`

## Project data

The website example has a directory for each type of deployment input.
The `test/` directory adds the test plans and sequences for this example.

```mermaid
flowchart TB
    website["example/website/"] --> config["config/"]
    website --> resources["resources/"]
    website --> components["components/"]
    website --> workloads["workloads/"]
    website --> test["test/"]
```

The `config/` directory has a set of YAML files for each target.
The example uses resource templates from Yuruna.
Its `resources/` directory has a placeholder.
The `components/` directory supplies the image source.
The `workloads/` directory supplies the Helm chart.

The `template/` directory has the same four deployment directories.
The [data model](05-data-model.md) shows the fields that connect the files.

**Sources**

- `yuruna-project/example/website/`, `yuruna-project/template/`
- `yuruna-project/example/website/config/localhost/`, `framework/deployment/resources/localhost/`

## Test harness

The outer runner stays in the process that runs `Start-TestRunner.ps1`.
It starts a worker for each cycle.
The worker starts a new process for the inner runner.

```mermaid
flowchart TB
    start-test-runner["Start-TestRunner"] --> test-outer-runner["Test.OuterRunner"]
    test-outer-runner --> invoke-cycle-worker["Invoke-CycleWorker"]
    invoke-cycle-worker --> test-runner-watchdog["Test.RunnerWatchdog"]
    invoke-cycle-worker --> invoke-inner-runner["Invoke-InnerRunner"]
    invoke-inner-runner --> test-inner-runner["Test.InnerRunner"]
    invoke-inner-runner -.->|Optional service| start-host-service["Start-HostService"]
    %% Optional host service
```

The worker starts the watchdog before the inner runner.
The watchdog monitors the step heartbeat.
The inner runner prepares the VM and uses `Test.SequenceEngine` to run the guest sequences.
The host service supplies the status page and control commands.

**Sources**

- `operate/Start-TestRunner.ps1`, `operate/service/Start-HostService.ps1`
- `framework/runner/modules/Test.OuterRunner.psm1`, `framework/runner/modules/Invoke-CycleWorker.ps1`
- `framework/runner/modules/Test.RunnerWatchdog.psm1`, `framework/runner/modules/Invoke-InnerRunner.ps1`
- `framework/runner/modules/Test.InnerRunner.psm1`, `framework/runner/modules/Test.SequenceEngine.psm1`

## Deployment engine

The arrows with the label `Next` show the phase sequence.
Each file name identifies the input for a module.
The operator can also select one operation with `Invoke-Yuruna.ps1`.

```mermaid
flowchart TB
    deploy-resource["Deploy-Resource"] -->|Next| publish-component["Publish-Component"]
    publish-component -->|Next| deploy-workload["Deploy-Workload"]
    deploy-resource -->|resources.yml| yuruna-resource["Yuruna.Resource"]
    publish-component -->|components.yml| yuruna-component["Yuruna.Component"]
    deploy-workload -->|workloads.yml| yuruna-workload["Yuruna.Workload"]
```

Each command reads its file from `config/<cloud>/` in the project.
The resource phase uses OpenTofu.
The website example uses Docker to build the image and push it to the registry.
The workload phase uses Helm and `kubectl` to install the application.

The operator can use `Test-Requirement.ps1` to examine the tools and `Test-DeploymentConfig.ps1` to examine the project.
`Test-Runtime.ps1` examines the Kubernetes nodes, Helm and the local certificate authority.
`Get-SystemDiagnostic.ps1` gives the status of the host, Docker and Kubernetes.
`Set-HostAlias.ps1` changes the entry for a host name in the local hosts file.
These commands can run independently of the three phases.

**Sources**

- `framework/automation/Deploy-Resource.ps1`, `framework/automation/Yuruna.Resource.psm1`
- `framework/automation/Publish-Component.ps1`, `framework/automation/Yuruna.Component.psm1`
- `framework/automation/Deploy-Workload.ps1`, `framework/automation/Yuruna.Workload.psm1`
- `framework/automation/Invoke-Yuruna.ps1`, `yuruna-project/example/website/config/localhost/`
- `framework/automation/Test-Requirement.ps1`, `framework/automation/Test-DeploymentConfig.ps1`, `framework/automation/Test-Runtime.ps1`
- `framework/automation/Get-SystemDiagnostic.ps1`, `framework/automation/Set-HostAlias.ps1`

## Providers

The host contract gives the commands that each driver must supply.
The runner selects a driver for the host and a sequence for the guest.

```mermaid
flowchart TB
    test-inner-runner["Test.InnerRunner"] --> yuruna-host["Yuruna.Host"]
    yuruna-host --> windows-hyper-v["windows.hyper-v"]
    yuruna-host --> ubuntu-kvm["ubuntu.kvm"]
    yuruna-host --> macos-utm["macos.utm"]
    test-inner-runner --> sequences["sequences/"]
    sequences --> guest["guest/"]
```

Each host directory has a `modules/Yuruna.Host.psm1` file.
The driver creates, starts, stops and removes VMs.
The `guest/` box includes the scripts for Amazon Linux 2023, Ubuntu Server 24 and 26, Windows 11 and macOS 26.
Each sequence applies to a specified set of hosts and guests.

**Sources**

- `framework/runner/modules/Test.InnerRunner.psm1`, `framework/runner/sequences/`
- `framework/host/Yuruna.Host.Contract.psm1`, `framework/host/windows.hyper-v/`, `framework/host/ubuntu.kvm/`, `framework/host/macos.utm/`
- `framework/guest/amazon.linux.2023/`, `framework/guest/ubuntu.server.24/`, `framework/guest/ubuntu.server.26/`, `framework/guest/windows.11/`, `framework/guest/macos.26/`

## Shared modules

Each arrow points to a module that the first module imports.
`Yuruna.Configuration` reads host settings.
`Yuruna.Requirement` examines the tools and `Yuruna.Validation` examines the deployment inputs.

```mermaid
flowchart TB
    yuruna-configuration["Yuruna.Configuration"] --> yuruna-common["Yuruna.Common"]
    yuruna-common --> yuruna-globalization["Yuruna.Globalization"]
    yuruna-requirement["Yuruna.Requirement"] --> yuruna-result["Yuruna.Result"]
    yuruna-validation["Yuruna.Validation"] --> yuruna-result
    yuruna-requirement --> yuruna-globalization
    yuruna-validation --> yuruna-globalization
```

`Yuruna.Globalization` selects the messages for the operator.
The [globalization diagrams](07-globalization.md) show the language selection.
`Yuruna.Result` supplies the result format for the commands.

**Sources**

- `framework/automation/Yuruna.Configuration.psm1`, `framework/automation/Yuruna.Common.psm1`
- `framework/automation/Yuruna.Globalization.psm1`, `framework/automation/Yuruna.Requirement.psm1`
- `framework/automation/Yuruna.Validation.psm1`, `framework/automation/Yuruna.Result.psm1`

## External services

The website project selects one target.
Each target supplies a Kubernetes context and a registry location.

```mermaid
flowchart TB
    config["Website configuration"] --> localhost["localhost"]
    config --> aws["AWS"]
    config --> azure["Azure"]
    localhost --> localhost-registry["Local registry"]
    aws --> aws-registry["Amazon ECR"]
    azure --> azure-registry["Azure Container Registry"]
```

The local target copies a Kubernetes context from the host.
AWS uses Amazon Elastic Kubernetes Service (EKS).
Azure uses Azure Kubernetes Service (AKS).
The [deployment topology](06-deployment.md) shows the connections.
GCP is a planned target.
Yuruna has a credential template for GCP, but the website project has no `config/gcp/` directory.

**Sources**

- `yuruna-project/example/website/config/`
- `framework/deployment/resources/localhost/`, `framework/deployment/resources/aws/`, `framework/deployment/resources/azure/`
- `framework/automation/Yuruna.CredentialProvider.psm1`, `vault/template/gcp-access-key.json.template`

---

[Architecture](../architecture.md) · [Design overview](README.md)
