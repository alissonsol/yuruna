<a id="425aae9a-0001"></a>

# Yuruna design diagrams

Use these views to trace a project from a YAML entry to a running guest, a deployed application, or a stored cycle result.

The [architecture](../architecture.md) explains the system model. Start
with a question below to find the corresponding diagram and the code
behind it. Relative links open the framework. Project links open
[`yuruna-project`](https://github.com/alissonsol/yuruna-project).

| View | Question | Source starting points |
| --- | --- | --- |
| [01 Context and components](01-context-and-components.md) | Where does control pass from the framework to the project? | [Setup](../../install/setup.ps1), [CLI](../../automation/yuruna.ps1), [runner](../../test/Start-TestRunner.ps1), [website guest script](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/ubuntu.server.26/ubuntu.server.26.workload.k8s.website.sh) |
| [02 Component breakdown](02-component-breakdown.md) | Which script, module, or driver owns the operation? | [Host contract](../../host/Yuruna.Host.Contract.psm1), [guest scripts](../../guest/), [resource templates](../../global/resources/), [catalog compiler](../../tools/Invoke-CatalogCompile.ps1) |
| [03 Runtime data flows](03-data-flows.md) | Which process reads a file, sends a request, or saves the result? | [Inner loop](../../test/modules/Test.RunnerInnerLoop.psm1), [guest fetcher](../../automation/fetch-and-execute.sh), [pool storage](../../test/modules/Test.PoolStorage.psm1), [service extensions](../../test/extension/) |
| [04 Runner lifecycle](04-lifecycle-state.md) | What causes a retry, diagnostic hold, restart, or teardown? | [State table](../../test/modules/Test.RunnerState.psm1), [outer loop](../../test/modules/Test.RunnerOuterLoop.psm1), [watchdog](../../test/modules/Test.RunnerWatchdog.psm1), [warm resume](../../test/modules/Test.WarmResume.psm1) |
| [05 Configuration data model](05-data-model.md) | How does a name resolve to an output, a credential, or a Kubernetes Secret? | [Website configuration](https://github.com/alissonsol/yuruna-project/tree/main/example/website/config), [starter project](https://github.com/alissonsol/yuruna-project/tree/main/template), [configuration registry](../../automation/Yuruna.Configuration.psm1), [authentication provider](../../test/extension/authentication/default.psm1) |
| [06 Deployment topology](06-deployment.md) | Which host, port, VM, or share handles a request? | [Syzygy startup](../../test/lab/Start-Syzygy.ps1), [service launchers](../../test/service/), [VM seeds](../../host/vmconfig/), [host settings](../../config/template/test.config.yml.template) |
| [07 Globalization](07-globalization.md) | Which language does the client receive and when can it reuse a response? | [Locale manifest](../../globalization/locale-manifest.json), [PowerShell resolver](../../test/modules/Test.Locale.psm1), [Go middleware](../../test/extension/extension-sdk/i18n/http.go), [browser kernel](../../globalization/kernel/yuruna.i18n.js) |

<a id="425aae9a-0002"></a>

## Reading the views

**Trace the website image.** The [runner file](https://github.com/alissonsol/yuruna-project/blob/main/test/test.runner.yml)
selects a [website sequence](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/workload.guest.ubuntu.server.26.k8s.website.yml).
Find `componentsRegistry` in the [phase records](05-data-model.md#phase-records-and-references),
then follow `registryLocation` through the [deployment calls](03-data-flows.md#three-phase-deployment).
The [deploy engine](02-component-breakdown.md#deploy-engine) identifies
the writer of each output. The [local target](06-deployment.md#local-deployment-target)
shows how the cluster gets the image.

**Diagnose a stopped cycle.** Compare the last [guest exchange](03-data-flows.md#guest-cycle)
with the [cycle outcome](04-lifecycle-state.md#cycle-outcome). A worker
can exit before recording a verdict. Use the [watchdog](04-lifecycle-state.md#watchdog)
to investigate a missing heartbeat or [diagnostic preservation](04-lifecycle-state.md#durable-diagnostic-preservation)
to understand why a failed VM remains on the host.

**Find a lab file.** The [storage layout](03-data-flows.md#pool-storage-layout)
maps host archives, pool configuration and agent records to `yuruna.pool`.
Verified image bytes go to `yuruna.images` and stash uploads to `yuruna.stash`.
Compare the [storage settings](05-data-model.md#lab-storage-settings)
with the [mounted shares](06-deployment.md#storage-nodes). The
[dashboard exchange](03-data-flows.md#lab-storage-discovery) shows where
the displayed NAS names come from.

**Read the scale.** Each context group expands into one component diagram.
A driver represents a hypervisor family and a launcher can represent several
services. The network views split the lab by connection. Sequence diagrams
group helpers with their callers, state diagrams separate persisted states
from individual decisions, and entity diagrams separate source records from
generated values. This keeps each diagram within seven boxes, participants,
states, or entities. Dashed flowchart arrows mark conditional paths.
Sequence branches name their conditions. Entity line ends show cardinality.

<a id="425aae9a-0003"></a>

## Regeneration

Trace each arrow from its caller to the reader, writer, or provider in the
linked source. Verify the companion project files alongside the framework.
Keep the same directory and phase order, artifact-based IDs and labels of
at most four words. Use kebab-case IDs except in state transitions, where
Mermaid requires underscores in place of hyphens. Keep on-disk names in
the visible state labels.

Render every block and count boxes, including subgraph frames and state
entry and exit symbols. Check source links and incoming heading fragments.
Run `pwsh -NoProfile -File tools/Invoke-DocAnchor.ps1 -Check -Quiet` to
verify the registered headings. The [documentation index](../README.md)
and [published design link](https://yuruna.link/425aae9a) both lead here.
See [naming conventions](naming.md) for the terms used across these views.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.13

[Architecture](../architecture.md) | [Design overview](README.md)
