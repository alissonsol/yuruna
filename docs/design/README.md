<a id="425aae9a-0001"></a>

# Yuruna design diagrams

Use these views to follow a project from its YAML files to a running application, a cycle result, or a lab dashboard.

The [architecture](../architecture.md) explains the system model. Start
with [context](01-context-and-components.md) to locate a responsibility,
then open the matching [component](02-component-breakdown.md) to find
its implementation. Relative source links open the framework. Project
links open [yuruna-project](https://github.com/alissonsol/yuruna-project).

| View | Question it answers | Source starting points |
| --- | --- | --- |
| [01 Context and components](01-context-and-components.md) | How does a project sequence reach the deployment commands? | [Setup](../../install/Invoke-YurunaSetup.ps1), [CLI](../../automation/Invoke-Yuruna.ps1), [runner](../../test/Start-TestRunner.ps1), [website guest script](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/ubuntu.server.26/ubuntu.server.26.workload.k8s.website.sh) |
| [02 Component breakdown](02-component-breakdown.md) | Which script, module, or provider owns each operation? | [Host contract](../../host/Yuruna.Host.Contract.psm1), [guest scripts](../../guest/), [resource templates](../../global/resources/), [service launchers](../../test/service/) |
| [03 Runtime data flows](03-data-flows.md) | Who sends a request, changes a file, or verifies the result? | [Inner runner](../../test/modules/Test.InnerRunner.psm1), [guest fetcher](../../automation/fetch-and-execute.sh), [pool storage](../../test/modules/Test.PoolStorage.psm1), [service extensions](../../test/extension/) |
| [04 Runner lifecycle](04-lifecycle-state.md) | Why did a cycle retry, pause, restart, or leave a guest running? | [Transition table](../../test/modules/Test.RunnerState.psm1), [outer runner](../../test/modules/Test.OuterRunner.psm1), [watchdog](../../test/modules/Test.RunnerWatchdog.psm1), [warm resume](../../test/modules/Test.WarmResume.psm1) |
| [05 Configuration data model](05-data-model.md) | How do configuration fields resolve to outputs, credentials, and Secrets? | [Website configuration](https://github.com/alissonsol/yuruna-project/tree/main/example/website/config), [starter project](https://github.com/alissonsol/yuruna-project/tree/main/template), [managed settings](../../automation/Yuruna.Configuration.psm1), [authentication provider](../../test/extension/authentication/default.psm1) |
| [06 Deployment topology](06-deployment.md) | Which host, port, VM, or share serves a request? | [Syzygy startup](../../test/lab/Start-Syzygy.ps1), [VM seeds](../../host/vmconfig/), [host settings](../../config/template/test.config.yml.template), [dashboard](../../test/extension/caching-proxy-service/lab_dashboard.go) |
| [07 Globalization](07-globalization.md) | How does a client select a language and reuse a response? | [Locale manifest](../../globalization/locale-manifest.json), [PowerShell resolver](../../test/modules/Test.Locale.psm1), [Go middleware](../../test/extension/extension-sdk/i18n/http.go), [browser kernel](../../globalization/kernel/yuruna.i18n.js) |

<a id="425aae9a-0002"></a>

## Reading the views

**Trace a website image.** Start at the [project runner file](https://github.com/alissonsol/yuruna-project/blob/main/test/test.runner.yml)
and open its [website sequence](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/workload.guest.ubuntu.server.26.k8s.website.yml).
Find `componentsRegistry` in the [phase records](05-data-model.md#phase-records-and-references).
Follow `registryLocation` through the [deployment calls](03-data-flows.md#three-phase-deployment)
to the [local cluster](06-deployment.md#local-deployment-target). The
[HTTP probe](../../test/test-localhost.sh) checks the running application.

**Diagnose a stopped cycle.** Compare the last [guest exchange](03-data-flows.md#guest-cycle)
with the [cycle outcome](04-lifecycle-state.md#cycle-outcome).
A worker can exit before it records a verdict. Check the
[watchdog](04-lifecycle-state.md#watchdog) for a stall or the
[diagnostic hold](04-lifecycle-state.md#durable-diagnostic-preservation)
for a VM deliberately left on the host.

**Find a lab file.** Compare the [NAS settings](05-data-model.md#lab-storage-settings)
with the [guest mounts](06-deployment.md#storage-nodes).
The [storage layout](03-data-flows.md#pool-storage-layout) separates host
archives, pool configuration, and agent state in `yuruna.pool` from image
bytes in `yuruna.images` and uploads in `yuruna.stash`. To follow an image
request, start at the [dashboard link](06-deployment.md#lab-dashboard-and-service-links)
and follow the [catalog scan](03-data-flows.md#opening-the-image-catalog).

**Check a translation.** Start with the [locale decision](07-globalization.md#locale-decisions-at-boundaries).
Compare the [browser exchange](07-globalization.md#status-browser-exchange)
with the [server cache rules](07-globalization.md#go-pages-and-response-caching)
to see when a language change requires a new response.

Each diagram has at most seven boxes, participants, states, or entities.
The context groups expand one at a time. A driver stands for a hypervisor
family and a launcher can represent several services. Network views split
the lab by connection. Sequence diagrams group helpers with callers and
name conditional branches. State diagrams separate persisted states from
individual decisions. Entity diagrams separate authored records from
generated values and show cardinality at each end of a relationship.
Dashed flowchart arrows mark conditional paths.

<a id="425aae9a-0003"></a>

## Regeneration

Check both source trees. Trace each arrow to the caller and the reader,
writer, or provider in the linked code. Keep directory and phase order
stable. Derive kebab-case IDs from the artifacts and keep labels to four
words or fewer. Mermaid state transitions need underscores in place of
hyphens in IDs. Keep the on-disk spelling in visible state labels.

Render every block and count subgraph frames and state entry and exit
symbols against the seven-box limit. Check source links and incoming
heading fragments. Run `pwsh -NoProfile -File tools/Sync-DocumentAnchor.ps1 -Check -Quiet`
to verify the registered headings. The [documentation index](../README.md)
and [published design link](https://yuruna.link/425aae9a) both lead here.
See [naming conventions](naming.md) for the terms used across these views.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.14

[Architecture](../architecture.md) | [Design overview](README.md)
