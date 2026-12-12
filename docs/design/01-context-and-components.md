# Context and components

This view maps the current implementation to seven responsibility boundaries expanded in the component breakdown.

The [canonical architecture](../architecture.md) defines the capabilities and
deployment model. The seven boundaries group related code across directories
and processes.

```mermaid
flowchart LR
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
    install -->|prepares| test
    install -->|configures| host
    install -->|checks requirements| automation
    test -->|drives| host
    host -->|imports harness modules| test
    yuruna-project -->|configuration and sources| automation
    yuruna-project -->|guest scripts invoke| automation
    yuruna-project -->|test definitions| test
    install -->|imports| yuruna-common-psm1
    automation -->|imports| yuruna-common-psm1
    test -->|imports| yuruna-common-psm1
    host -->|imports| yuruna-common-psm1
    install -->|downloads tools| global-resources
    automation -->|deploys and publishes| global-resources
    test -->|fetches and notifies| global-resources
    host -->|downloads images| global-resources
```

Each empty subgraph is a placeholder expanded by the identically titled section
in [Component breakdown](02-component-breakdown.md). The seven boxes cover these
current sources:

| Boundary | Source and scope |
| --- | --- |
| Provisioning | OS bootstrappers in [install/](../../install/), [setup.ps1](../../install/setup.ps1), [Yuruna.HostSetup](../../automation/Yuruna.HostSetup.psm1), host commands in [test/lab/](../../test/lab/), pool administration in [test/pool/](../../test/pool/), and service VM launchers in [test/service/](../../test/service/). |
| Deploy engine | [Set-Resource](../../automation/Set-Resource.ps1), [Set-Component](../../automation/Set-Component.ps1), [Set-Workload](../../automation/Set-Workload.ps1), their phase modules, validators, and [Invoke-Clear](../../automation/Invoke-Clear.ps1). |
| Test harness | [Start-Runner](../../test/Start-Runner.ps1), [Start-TestRunner](../../test/Start-TestRunner.ps1), supervision and sequence modules in [test/modules/](../../test/modules/), [diagnostic preservation](../../test/modules/Test.DiagnosticPreservation.psm1), [test/sequences/](../../test/sequences/), the [workload MCP server](../../test/service/Start-WorkloadMcpServer.ps1), [host and lab services](../../test/service/), [test/status/](../../test/status/), pool runtime modules, and [test/extension/](../../test/extension/). |
| Providers | The shared [host contract](../../host/Yuruna.Host.Contract.psm1), platform drivers in [host/](../../host/), shared [host/modules/](../../host/modules/), cloud-init seeds in [host/vmconfig/](../../host/vmconfig/), and OS scripts in [guest/](../../guest/). |
| Project data | The companion repository's [layout](https://github.com/alissonsol/yuruna-project/blob/main/README.md), [template](https://github.com/alissonsol/yuruna-project/blob/main/template/README.md), [examples](https://github.com/alissonsol/yuruna-project/blob/main/example/README.md), and [test/test.runner.yml](https://github.com/alissonsol/yuruna-project/blob/main/test/test.runner.yml). |
| Shared modules | Cross-cutting [automation/](../../automation/) libraries, [managed settings and vault access](../../automation/Yuruna.Configuration.psm1), guest shell helpers, reusable [global/](../../global/) assets, [globalization/](../../globalization/), and [tools/](../../tools/). |
| External services | Implemented integration points in [global/resources/](../../global/resources/), [Yuruna.CredentialProvider](../../automation/Yuruna.CredentialProvider.psm1), [Yuruna.GitHubSource](../../automation/Yuruna.GitHubSource.psm1), [Yuruna.HostDownload](../../host/modules/Yuruna.HostDownload.psm1), and [notification/](../../test/extension/notification/). |

The deploy engine and shared modules occupy the same automation directory.
Standalone and lab setup launch local service VMs. A worker joins an existing
lab and uses its services. When attended setup enables host automation and finishes without failures or
unmet conditions, it offers `Start-Runner.ps1`, which runs `Start-TestRunner.ps1`
in a child process. [Setup](../../install/setup.ps1),
[runner launcher](../../test/Start-Runner.ps1).

The runner's host service serves status and guest files. A lab's Syzygy service
serves discovery and service VM bootstrap files, and its configuration service
delivers NAS credentials. [Host service](../../test/service/Start-HostService.ps1),
[Syzygy service](../../test/service/Start-SyzygyService.ps1),
[configuration service](../../test/service/Start-ConfigService.ps1).
The host implementations are [Windows Hyper-V](../../host/windows.hyper-v/),
[Ubuntu KVM](../../host/ubuntu.kvm/), and [macOS UTM](../../host/macos.utm/).
They select scripts for [Amazon Linux 2023](../../guest/amazon.linux.2023/),
[Ubuntu Server 24](../../guest/ubuntu.server.24/),
[Ubuntu Server 26](../../guest/ubuntu.server.26/),
[Windows 11](../../guest/windows.11/), and [macOS 26](../../guest/macos.26/).
The macOS 26 [UTM builder](../../host/macos.utm/guest.macos.26/New-VM.ps1)
restores an IPSW and leaves startup and Setup Assistant to the operator; no
automated setup sequence is shipped. Its
[update script](../../guest/macos.26/macos.26.update.sh) applies to a guest
the operator has already configured.
Host drivers execute on the hypervisor host and import harness modules for
configuration, logging, SSH, and sequences; guest scripts execute in the VM,
source the automation shell helpers, and install their tools from distribution
archives and vendor sources, fetching PowerShell, OpenTofu, and mkcert from
GitHub releases. GUI fetch execution crosses that boundary:
the harness [prepares and types the command](../../test/modules/Test.SequenceHandler.psm1),
while the guest [validates the envelope](../../automation/yuruna-fetch-context.sh)
before invoking the downloaded script. Project guest scripts, rather than
framework guest scripts, invoke the deploy engine inside a test guest. The
bootstrappers check tool version floors through
[Test-Requirement](../../automation/Test-Requirement.ps1) and download the tools
from their sources: the Ubuntu archive, Microsoft's package repository, and
GitHub releases in [ubuntu.kvm.sh](../../install/ubuntu.kvm.sh), Homebrew in
[macos.utm.sh](../../install/macos.utm.sh), winget in
[windows.hyper-v.ps1](../../install/windows.hyper-v.ps1), and pinned PowerShell
Gallery modules in all three; each run ends by reporting the newer versions
those sources still offer.
Page steps also cross the host and guest boundary: the harness's
[web session](../../test/modules/Test.WebSession.psm1) sends the
[browser launcher](../../automation/yuruna-web-browser.sh) inside its SSH
command and drives the page through an SSH tunnel to the browser's DevTools
port, after [ubuntu.browser.sh](../../guest/shared/ubuntu.browser.sh) has
installed that browser in the guest.
Setup, the runner, and the status editor use the same managed document registry
for host configuration. The registry resolves current files, templates,
revision-checked writes, and vault references. The deploy phases read the
companion project's `config/<cloud>/` files through their own phase modules.
[Managed configuration](../../automation/Yuruna.Configuration.psm1),
[status editor routes](../../test/service/Invoke-HostServiceRuntime.ps1),
[project configuration](05-data-model.md).

The runner obtains project data from `repositories.projectUrl`, including
pool repository assignments, through
[Test.RunnerInnerLoop](../../test/modules/Test.RunnerInnerLoop.psm1); its runtime
project checkout is input to the harness and deploy engine.
[Test.SourceSelection](../../test/modules/Test.SourceSelection.psm1) resolves the
framework and project revisions once per cycle gate. Under `repositories.mirror`
it tries an enrolled Git mirror on the caching proxy before GitHub (`prefer`),
after GitHub (`fallback`), or not at all (`off`); a signed stale answer within
`mirrorOnlyMaxAgeSeconds` can select its retained pin without a GitHub check, and
a host with no verification keys uses no mirror. The mirror runs inside the
[caching-proxy extension](../../test/extension/caching-proxy-service/), so it
adds no boundary and no external edge.

Related module and extension families remain named aggregates to keep this view
at seven boxes. Host repair is implemented by
[Invoke-HostRepair](../../test/lab/Invoke-HostRepair.ps1) and
[Test.HostRepair](../../test/modules/Test.HostRepair.psm1) within the provisioning
and harness boundaries. Its admission and recovery behavior is shown in
[Lifecycle](04-lifecycle-state.md). Service placement and network connections are
shown in [Deployment](06-deployment.md).
Host update is implemented by
[Invoke-HostUpdate](../../test/lab/Invoke-HostUpdate.ps1), the host controller
[Invoke-HostUpdateController](../../test/lab/Invoke-HostUpdateController.ps1), and
[Test.HostUpdate](../../test/modules/Test.HostUpdate.psm1) within the same two
boundaries. The controller outlives the runner it stops and starts, and starts
the host service again when it is down or wedged: on Ubuntu KVM the
provider's Enable-TestAutomation registers it as a
[system unit](../../host/ubuntu.kvm/host-controller/yuruna-host-controller.service),
on Windows as a
[scheduled task](../../host/windows.hyper-v/host-controller/yuruna-host-controller.task.xml),
and on macOS an ordinary runner start from the desktop session starts it in a
session of its own.

The resource directories implement localhost, AWS, and Azure. The
credential-provider module supports Google Artifact Registry authentication.
The tracked [Google access-key template](../../vault/template/gcp-access-key.json.template)
shows the JSON shape for the local credential at
`vault/current/gcp-access-key.json`. The diagram shows infrastructure
deployment paths.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.11

[Architecture](../architecture.md) | [Design overview](README.md)
