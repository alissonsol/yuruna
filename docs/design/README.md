<a id="425aae9a-0001"></a>

# Yuruna design diagrams
Use these diagrams to follow a project from host setup to a test result or a Kubernetes deployment.

The [architecture](../architecture.md) explains the system model.
The [context diagram](01-context-and-components.md) shows which parts of Yuruna do the work.
Each component links to its [scripts and modules](02-component-breakdown.md).

| Task | First diagram | Next diagram |
| --- | --- | --- |
| Deploy the website | [Project files](05-data-model.md#project-files) | [Deployment](03-data-flows.md#deployment) |
| Find the cause of a test failure | [Guest cycle](03-data-flows.md#guest-cycle) | [VM provisioning](04-lifecycle-state.md#vm-provisioning) |
| Stop a host for an update | [Pause after cycle](04-lifecycle-state.md#pause-after-cycle) | [Restart and recovery](04-lifecycle-state.md#restart-and-recovery) |
| Find the data for a pool | [Lab discovery](06-deployment.md#lab-discovery) | [Pool storage](03-data-flows.md#pool-storage) |
| Find the source of a message | [Locale selection](07-globalization.md#locale-selection) | [Host status page](07-globalization.md#host-status-page) |

<a id="425aae9a-0002"></a>

## Reading the views

The tables give the number of boxes and a source path for each diagram.
Each diagram has a list of the applicable sources.
Paths start at the root of Yuruna unless they start with `yuruna-project/`.

A box identifies one component, participant, state, entity or network node.
A frame can group related items.
Each diagram and each group has a maximum of seven boxes.
In a sequence diagram, the name at the bottom identifies the same participant as the name at the top.
The arrows show the sequence of operations or the direction of a request.

**[01 · Context and components](01-context-and-components.md)**

The seven frames group the system by function.
Each frame shows one example or operation.
The table below the diagram connects each frame to the next level.

| Diagram | Boxes | Function | Source |
| --- | ---: | --- | --- |
| [Complete system](01-context-and-components.md) | 7 | Connect host setup and project data to the runner and deployment commands. | `install/Invoke-YurunaSetup.ps1`, `operate/Start-TestRunner.ps1`, `framework/automation/Invoke-Yuruna.ps1` |

**[02 · Component breakdown](02-component-breakdown.md)**

Each frame from level 1 has one diagram at level 2.
A directory or a module can supply many operations in one box.
For example, the guest directory supplies scripts for five guest systems.

| Diagram | Boxes | Function | Source |
| --- | ---: | --- | --- |
| [Provisioning](02-component-breakdown.md#provisioning) | 6 | Group the three installers before the setup command. | `install/` |
| [Project data](02-component-breakdown.md#project-data) | 6 | Identify the deployment and test directories in one project. | `yuruna-project/example/website/` |
| [Test harness](02-component-breakdown.md#test-harness) | 7 | Show the worker, watchdog and host service for one cycle. | `framework/runner/modules/Test.OuterRunner.psm1` |
| [Deployment engine](02-component-breakdown.md#deployment-engine) | 6 | Connect each command to its input file and module. | `framework/automation/Deploy-Resource.ps1` |
| [Providers](02-component-breakdown.md#providers) | 7 | Show the host drivers and the path to guest scripts. | `framework/host/`, `framework/guest/` |
| [Shared modules](02-component-breakdown.md#shared-modules) | 6 | Show which modules supply configuration, messages and results. | `framework/automation/Yuruna.Configuration.psm1` |
| [External services](02-component-breakdown.md#external-services) | 7 | Connect each target to its registry. | `framework/deployment/resources/` |

**[03 · Runtime data flows](03-data-flows.md)**

Each sequence includes only the participants in one exchange.
The storage diagram groups files by share.
The table for that diagram gives the directories and file names.

| Diagram | Boxes | Function | Source |
| --- | ---: | --- | --- |
| [Deployment](03-data-flows.md#deployment) | 7 | Follow the registry address through the three phases. | `yuruna-project/example/website/config/localhost/` |
| [Guest cycle](03-data-flows.md#guest-cycle) | 7 | Follow a screen test from VM startup to a failure alert. | `framework/runner/modules/Test.InnerRunner.psm1` |
| [Pool status and events](03-data-flows.md#pool-status-and-events) | 4 | Show how the aggregator gets events for Loki. | `framework/runner/extension/pool-aggregator-service/` |
| [Guest scripts](03-data-flows.md#guest-scripts) | 4 | Show the selection of the host, mirror or GitHub. | `framework/automation/fetch-and-execute.sh` |
| [Package cache](03-data-flows.md#package-cache) | 3 | Compare an APT request with and without a copy in Squid. | `framework/host/vmconfig/ubuntu.server.base.user-data` |
| [Guest images](03-data-flows.md#guest-images) | 3 | Show when the host must download an image. | `framework/host/modules/Yuruna.DownloadAgent.psm1` |
| [Stash files](03-data-flows.md#stash-files) | 4 | Connect an upload ID to its index and file. | `framework/runner/extension/stash-service/` |
| [Pool storage](03-data-flows.md#pool-storage) | 7 | Identify the writers for the pool, images and stash. | `framework/runner/modules/Test.PoolStorage.psm1` |

**[04 · Runner lifecycle](04-lifecycle-state.md)**

The first diagram gives the six states on disk.
The other diagrams show one part of the cycle or one control procedure at a time.

| Diagram | Boxes | Function | Source |
| --- | ---: | --- | --- |
| [Outer runner](04-lifecycle-state.md#outer-runner) | 6 | Show the transitions in the state file. | `framework/runner/modules/Test.RunnerState.psm1` |
| [VM provisioning](04-lifecycle-state.md#vm-provisioning) | 7 | Follow one guest through startup, tests and cleanup. | `framework/runner/modules/Test.InnerRunner.psm1` |
| [Snapshot and retry](04-lifecycle-state.md#snapshot-and-retry) | 7 | Show when the runner can use a checkpoint or a new VM. | `framework/runner/modules/Test.WarmResume.psm1` |
| [Pause after cycle](04-lifecycle-state.md#pause-after-cycle) | 7 | Show when the runner writes the pause confirmation. | `framework/runner/modules/Test.SingleInstance.psm1` |
| [Watchdog](04-lifecycle-state.md#watchdog) | 7 | Show which process stops the test after a heartbeat timeout. | `framework/runner/modules/Test.RunnerWatchdog.psm1` |
| [Restart and recovery](04-lifecycle-state.md#restart-and-recovery) | 7 | Show the paths for a restart, a retry and a stop. | `framework/runner/modules/Test.OuterRunner.psm1` |

**[05 · Configuration data model](05-data-model.md)**

Each diagram shows a different part of the schema.
Each entity contains the fields for one type of record.

| Diagram | Boxes | Function | Source |
| --- | ---: | --- | --- |
| [Project files](05-data-model.md#project-files) | 5 | Connect a target directory to its three inputs. | `yuruna-project/template/config/localhost/` |
| [Phase records](05-data-model.md#phase-records) | 5 | Show how component and workload records use resource outputs. | `framework/automation/Yuruna.VariableExpansion.psm1` |
| [Host vault and secrets](05-data-model.md#host-vault-and-secrets) | 7 | Show the user mappings and the two locations for project secrets. | `framework/runner/schemas/vault.schema.yml` |

**[06 · Deployment topology](06-deployment.md)**

Each frame identifies a machine or a service endpoint.
The cache diagram shows six processes in one VM.
The last three diagrams show one deployment target each.

| Diagram | Boxes | Function | Source |
| --- | ---: | --- | --- |
| [Hosts and guests](06-deployment.md#hosts-and-guests) | 7 | Show the operator connection and one VM for each driver. | `framework/host/`, `operate/service/Start-HostServiceListener.ps1` |
| [Lab discovery](06-deployment.md#lab-discovery) | 4 | Find the Syzygy host and the pool control service. | `framework/runner/modules/Test.SyzygyDiscovery.psm1` |
| [Downloads and storage](06-deployment.md#downloads-and-storage) | 7 | Identify the services for images, packages and files. | `framework/guest/ubuntu.server.26/` |
| [Storage credentials](06-deployment.md#storage-credentials) | 5 | Show which VMs request credentials from the host. | `operate/service/Start-ConfigurationService.ps1` |
| [Cache VM processes](06-deployment.md#cache-vm-processes) | 6 | Connect the management service to the proxy, registry and dashboards. | `framework/host/vmconfig/caching-proxy-service.base.user-data` |
| [Local Kubernetes](06-deployment.md#local-kubernetes) | 3 | Show the registry and cluster on the local host. | `yuruna-project/example/website/config/localhost/` |
| [AWS deployment](06-deployment.md#aws-deployment) | 5 | Follow a request through the load balancer to Amazon EKS. | `framework/deployment/resources/aws/eks-cluster/endpoints.tf` |
| [Azure deployment](06-deployment.md#azure-deployment) | 5 | Follow a request from the public IP address to AKS. | `yuruna-project/example/website/config/azure/` |

**[07 · Globalization](07-globalization.md)**

The first two diagrams show the rules for all services.
Each client example uses one service and one language.

| Diagram | Boxes | Function | Source |
| --- | ---: | --- | --- |
| [Message catalogs](07-globalization.md#message-catalogs) | 7 | Group the messages by runtime. | `framework/tools/Build-MessageCatalog.ps1` |
| [Locale selection](07-globalization.md#locale-selection) | 6 | Show which language settings have priority. | `framework/runner/modules/Test.Locale.psm1` |
| [Host status page](07-globalization.md#host-status-page) | 6 | Follow a Portuguese label from the server to the browser. | `framework/runner/status/yuruna.common.js` |
| [Pool control service](07-globalization.md#pool-control-service) | 5 | Show how the browser tests a copy of the Hebrew page. | `framework/runner/extension/pool-control-service/server/internal/httpsrv/` |

<a id="425aae9a-0003"></a>

## Regeneration

Use the source paths for each diagram in Yuruna and `yuruna-project`.
Keep the sequence of directories and phases.
Use the artifact names for identifiers and a maximum of four words for each label.
For states, use one word for the identifier and the full name for the label.
Keep dates, host names and local values out of the diagrams.

The address [yuruna.link/design](https://yuruna.link/design) opens `docs/design/README.md`.
The anchor tool controls the IDs above the headings on this page.

```powershell
pwsh -NoProfile -File framework/tools/Sync-DocumentAnchor.ps1 -Check -Quiet
```

---

[Architecture](../architecture.md) · [Design overview](README.md)
