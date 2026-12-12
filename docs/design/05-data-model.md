# Configuration data model

These views describe the project configuration, generated phase data, and host settings read by the deployment engine and test harness.

The entities represent directories, YAML documents, and their records. They are
not database tables. [Architecture](../architecture.md) defines the deployment
phases; this page describes the data those phases exchange.

## Project configuration

```mermaid
erDiagram
    project-root ||--o{ config-subfolder : contains
    config-subfolder ||--|| resources-yml : contains
    config-subfolder ||--|| components-yml : contains
    config-subfolder ||--|| workloads-yml : contains
    config-subfolder ||--o| resources-output-yml : generates
    %% optional: neither secret directory is required to exist.
    project-root ||--o{ config-secrets : contains
    resources-output-yml |o..o| components-yml : supplies
    resources-output-yml |o..o| workloads-yml : supplies
    project-root {
        path project_root
    }
    config-subfolder {
        path config_subfolder
    }
    resources-yml {
        map globalVariables
        list resources
    }
    components-yml {
        map globalVariables
        list components
    }
    workloads-yml {
        map globalVariables
        list workloads
    }
    resources-output-yml {
        map globalVariables
        map resource_name
    }
    config-secrets {
        path txt_files
    }
```

The seven entities separate the selected configuration from its three input
documents and generated output. `config-secrets` groups the optional
`config/<config_subfolder>/secrets/*.txt` and `config/secrets/*.txt` locations.
Resource validation reports empty files in the configuration's own `secrets/`
without failing; workload validation checks both locations and rejects empty or
whitespace-only files. The publishers do not load these files into their
variable maps.

In the companion repository, `example/website/`, `example/text-to-sql/`, and
`template/` are project roots. The template selects `template/config/localhost/`.
Website supplies `localhost`, `aws`, and `azure`
configurations; text-to-SQL and the template supply `localhost`. No companion
project supplies a GCP configuration, and the framework has no GCP resource
template.

The automation entry points resolve the project root and the selected
configuration folder before a phase starts, then export `project_root`,
`config_root`, and `yuruna_root` to the environment. A configured command can
therefore reach project files, as the website workloads do with
`${env:project_root}/components/`.

Sources: [configuration validation](../../automation/Yuruna.Validation.psm1),
[root resolution](../../automation/Yuruna.LogLevel.psm1),
[resource publisher](../../automation/Yuruna.Resource.psm1),
[component publisher](../../automation/Yuruna.Component.psm1), and
[workload publisher](../../automation/Yuruna.Workload.psm1). Companion data:
[website configurations](https://github.com/alissonsol/yuruna-project/tree/main/example/website/config),
[text-to-SQL configuration](https://github.com/alissonsol/yuruna-project/tree/main/example/text-to-sql/config/localhost),
and [template configuration](https://github.com/alissonsol/yuruna-project/tree/main/template/config/localhost).

## Phase records and references

```mermaid
erDiagram
    resources-yml ||--o{ resources-entry : declares
    components-yml ||--o{ components-entry : declares
    workloads-yml ||--o{ workloads-entry : declares
    workloads-entry ||--o{ deployments-entry : orders
    resources-entry |o..o{ components-entry : "registry output"
    resources-yml {
        map globalVariables
    }
    resources-entry {
        string name
        string template
        int commandTimeoutSeconds
        map variables
    }
    components-yml {
        map globalVariables
    }
    components-entry {
        string project
        string buildPath
        string buildCommand
        string tagCommand
        string pushCommand
        int commandTimeoutSeconds
        map variables
    }
    workloads-yml {
        map globalVariables
    }
    workloads-entry {
        string context
        map variables
    }
    deployments-entry {
        string chart
        string kubectl
        string helm
        string shell
        int commandTimeoutSeconds
        map variables
    }
```

This seven-entity view expands the three list types and the ordered deployments
inside a workload. The `*-entry` IDs name records under the corresponding YAML
keys. Fields shown are the fields consumed by the publishers, rather than a
claim that every field is required on every record. Each entity shows at most
seven key fields; retry settings and other constraints appear in the table
below. The dotted relation is the registry lookup described by `registryName`.

| Record or field | Reference and constraint |
| --- | --- |
| `resources[].name` | Expanded name keys the resource output and `.yuruna/<config>/resources/<name>/`. Validation rejects duplicate raw names and expanded-name collisions. |
| `resources[].template` | Resolves project `resources/<template>/` before framework `global/resources/<template>/`. An empty template names an existing resource; the publisher skips it, so it gets no work folder, output mapping, or cleanup. |
| `globalVariables`, `resources[].variables`, chart `variables` | Validation rejects null or empty values. Each phase requires its YAML file. Within that file, the `resources` list must be present; a missing `components` or `workloads` list skips that phase. |
| `registryName` | Names the registry resource. The component publisher reads `<registryName>.registryLocation` from resource outputs to choose a registry-login provider and skips login when none matches. |
| `components[].project` | Required component identity, unique after expansion. |
| `components[].buildPath` | Resolves under project `components/`; defaults to the expanded `project` value when omitted. The folder must contain `Dockerfile`, `dockerfile`, or `<project>-dockerfile`. |
| Component commands | `buildCommand`, `tagCommand`, and `pushCommand` prefer entry values and fall back to document globals. `preProcessor` and `postProcessor` come from the merged variables. |
| `components[].commandTimeoutSeconds` | Read from the entry, overriding `globalVariables.commandTimeoutSeconds`; the default is 600 seconds. The publisher requires integers from 1 through 3600. Each supervised command phase, including registry login, receives this bound. |
| `resources[].commandTimeoutSeconds`, `deployments[].commandTimeoutSeconds` | Read from the entry, overriding the file's `globalVariables.commandTimeoutSeconds`; the publisher requires integers from 1 through 3600. The value bounds every tofu call of a resource's publish, or every helm call of a chart and the command of a `kubectl`, `helm` or `shell` deployment, in place of each call's built-in bound ([deploy tool call bounds](../architecture.md#42e568c8-000f)). Cleanup's `tofu destroy` keeps its built-in bound, and the `kubectl config` calls around a context read only the document's `globalVariables` value. |
| `components[].buildRetry` | Read from the entry, overriding `globalVariables.buildRetry`; the default is 1. The publisher requires integers from 1 through 10. It is the number of build attempts, and another attempt starts only when the failed one's output matches the shared transient-failure classifier, under the shared backoff ([retry policy](../architecture.md#42e568c8-000c)). |
| `workloads[].context` | Selects an existing kubeconfig context; the operator's original context is restored afterward. Raw and expanded duplicate contexts are rejected. The publisher sets `contextName` and `workFolder` before expanding workload variables. |
| `deployments[].chart` | Resolves under project `workloads/`. `variables.installName` is required and must be unique within the expanded context. |
| `deployments[].kubectl`, `.helm`, `.shell` | `kubectl` and `helm` hold arguments that the kind catalog prefixes with the tool name; `shell` holds a PowerShell command. Each runs from `.yuruna/<config>/workloads/<context>/` with the merged variables in the environment. `chart` wins when several keys are present; otherwise the last of `kubectl`, `helm`, `shell` wins. |

Validation expands names against the environment at validation time, before the
document's own `globalVariables` are exported, so a collision that appears only
through those values is not detected.

Variable precedence follows the enclosing record scopes. Later layers replace
matching keys:

| Phase | Layers, lowest to highest |
| --- | --- |
| Resource inputs | Resource-document `globalVariables`, then resource `variables`. |
| Component inputs | Resource-output globals and qualified outputs, component-document `globalVariables`, component `variables`, then the publisher's `project`, `buildPath`, and `dockerfile` values. |
| Workload inputs | Resource-output globals and qualified outputs, workload-document `globalVariables`, workload `variables`, deployment `variables`, then the publisher's `contextName`; a tool deployment also receives the publisher's `workFolder` in its environment. |

Configured expressions expand at the publisher's phase-specific expansion
points. Resource outputs are already produced data and enter component and
workload readers without expression expansion. Component command phases pass
their environment changes to subsequent phases. The companion configurations
name the cluster resource after the workload `context`, so workload variables
can read that cluster's `<context>.hostname` and `<context>.frontendIp`
outputs; the engine does not enforce this convention.

Sources: [resource records](../../automation/Yuruna.Resource.psm1),
[component records](../../automation/Yuruna.Component.psm1),
[workload records](../../automation/Yuruna.Workload.psm1),
[validation](../../automation/Yuruna.Validation.psm1),
[variable layering](../../automation/Yuruna.VariableExpansion.psm1), and
[deployment kinds](../../automation/Yuruna.DeploymentKind.psm1). Concrete records:
[resources.yml](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/resources.yml),
[components.yml](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/components.yml),
and [workloads.yml](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/workloads.yml).

## Generated phase data

| Artifact | Stored data and consumer |
| --- | --- |
| `.yuruna/<config>/resources/<name>/terraform.tfvars.json` | Expanded resource inputs serialized as JSON strings for OpenTofu. Project templates take precedence over the [framework templates](../../global/resources/). |
| `.yuruna/<config>/resources/<name>/tofu.planfile` | The initialization pass's saved plan, consumed by the apply pass when present. Resource work folders also preserve Terraform state. `.workfolder.complete` proves staging finished, and `<name>.new` and `<name>.old` are the staging and rollback folders. Providers cache under `.yuruna/tofu-plugin-cache/` unless `TF_PLUGIN_CACHE_DIR` is set. |
| `config/<config>/resources.output.yml` | Expanded `globalVariables` plus mappings keyed by resource name. Normal OpenTofu leaves retain `value`, `type`, and `sensitive`. |
| `.yuruna/<config>/workloads/<context>/<installName>/values.yaml` | Merged deployment variables plus `contextName`, passed to Helm with the copied project chart. |
| `.yuruna/<config>/` phase folders | Timestamped input backups (newest 20 per phase), tool logs, and exit-code sidecars read by diagnostics. |
| `.yuruna/<config>/deploy-ledger.json` | Each phase's last outcome, input hash and output evidence, read by the next run of a phase to decide whether a retry may reuse its pass; deleted when the workloads phase passes ([deploy phase ledger](../architecture.md#42e568c8-0010)). |

The resource writer preserves previous output mappings and records an empty
resource mapping before apply. That mapping records ownership even when apply
fails before outputs become available; it is not proof that the resource is
ready. Successful output retrieval replaces it with the OpenTofu output object.
The expansion helper exports each output value as
`<resource-name>.<output-name>`, and exports output globals without a prefix.

Components read `resources.output.yml` from the selected configuration when it
exists. Workloads first try the same location, then
`config/<config_subfolder>/../resources.output.yml` when the selected file is
absent. [Cleanup](../../automation/Yuruna.Clear.psm1) takes the resources to
destroy from the `resources.output.yml` keys other than `globalVariables`,
restoring a `<name>.old` folder left by an interrupted
swap; it does not infer ownership from a successful component build. It validates
`resources.yml` but only warns on failure, and exports the output globals without
expansion. It destroys each listed resource
that still has a work folder, deletes the folder on success, and retains it with
its state on failure. Cleanup does not edit `resources.output.yml`, so the next
apply preserves its mappings. A template that produces no outputs fails the
apply. Initialization can run again against an existing work folder: template
refresh carries `.terraform`, the lock file, saved plan, and `*.tfstate*` data
forward before running initialization again. When resource globals include
`runId`, an existing nonblank `globalVariables.runId` in the output document
is reused instead of re-expanded, keeping generated resource names attached to
the same deployment.

Sources: [output serialization and planning](../../automation/Yuruna.Resource.psm1),
[output flattening](../../automation/Yuruna.VariableExpansion.psm1),
[component inputs](../../automation/Yuruna.Component.psm1),
[chart values](../../automation/Yuruna.Workload.psm1), and
[the deploy phase ledger](../../automation/Yuruna.DeployLedger.psm1).

## Test identities and vault

```mermaid
erDiagram
    %% optional: an empty projectUrl skips the clone.
    test-config-yml |o..o| yuruna-project : clones
    yuruna-project ||--o{ test-folder : contains
    yuruna-project ||--|| test-runner-yml : contains
    test-folder ||--o{ sequence-yml : supplies
    test-runner-yml }o..o{ sequence-yml : selects
    sequence-yml }o..o{ users-yml : names
    users-yml }o..o{ vault-yml : resolves
    test-config-yml {
        string projectUrl
        map mirror
    }
    yuruna-project {
        path repository_root
    }
    test-folder {
        path test_folder
    }
    test-runner-yml {
        list sequences
    }
    sequence-yml {
        string description
        string sequenceGuid
        int sequenceRevision
        string keystrokeMechanism
        map resource
        list component
        list workload
    }
    users-yml {
        bool strict
        map users
        string localOsUser
        map corporate
        string vaultKey
        string localOsPasswordRef
    }
    vault-yml {
        map users
        string password
        string previousPassword
        datetime updatedUtc
    }
```

The seven entities separate the host's project selection, the companion
repository's runner selection and project sequences from the framework's
runtime credentials. Dotted relations are name lookups or the optional clone.
Each entity shows at most seven key fields; sequence variables,
localized labels, snapshot settings, and `defaultSurface` are described below. The
`test-config-yml` fields belong to its `repositories` section. The `users-yml`
fields after `users` belong to a logical-user
entry; the `vault-yml` fields after `users` belong to a secret-key entry.

`repositories.projectUrl` in `config/current/test.config.yml` names the project
repository. Each cycle clones it beside the runner's `project/` checkout and
swaps the clone in only after it verifies, so a failed refresh keeps the
previous checkout. An empty value skips the clone. A pool manifest that assigns
both `frameworkUrl` and `projectUrl` replaces the host values for the cycle.
The pre-cycle check also accepts a `file://` URL or a bare local path that holds
a Git checkout. A GitHub URL can be served by the caching-proxy Git mirror under
the host's `repositories.mirror` policy, which a pool assignment never changes;
[Git mirror](../test-config.md#git-mirror) describes those keys.

The companion [test/test.runner.yml](https://github.com/alissonsol/yuruna-project/blob/main/test/test.runner.yml)
lists top-level sequence names. The harness reads this file from its `project/`
checkout and resolves project sequences before framework `test/sequences/`. A
missing file or empty `sequences` list is an error. A planner-fatal failure runs
no guests; a cycle without a plan reads the `guestSequence` list from
`config/current/test.config.yml`.
Directories named `test` under that checkout supply sequences, including
`example/*/test/` and `book/test/`. The book directory sits outside the
deployable project roots. A name found in two directories stops planning.
Entries drop `.yml`, `.yaml`, or `.json` suffixes, and a host-specific
`<name>.<host-short>.yml` wins over `<name>.yml`. An entry can also name a
framework sequence.
Guest sequences require `description`, `keystrokeMechanism`, and `resource`
under the schema. The normalizer supplies `gui` for an omitted mechanism;
explicit mechanisms are `gui` or `ssh`. The `resource` mapping names ordered
prerequisites by guest, followed by `component` and then `workload` actions.
The harness does not validate sequence files against this schema at run time; a
file without `resource` is treated as an orchestration or host sequence. A step
can be `{ snippet: <name> }`, spliced from `_snippets.yml` in framework
`test/sequences/` or a project `test` directory. A project name overrides a
framework name; the same name in two project libraries stops planning.
A guest-sequence step can instead be a sentence, `{ step: <sentence> }`, with
optional `on`, `timeoutSeconds`, `description`, and `descriptionLocalized`; the
reader replaces it with the action steps of the phrase that matches it in the
`_phrases.yml` libraries of those same locations, as the website example's
[page check](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/workload.guest.ubuntu.server.26.k8s.website.page.ssh.yml)
does. `on` selects the phrase's `screen` or `page` steps and defaults to the
sequence's `defaultSurface`, which is `screen` when absent. Phrase libraries
never override one another: a phrase id defined twice, or two phrases that can
match one sentence, stops planning, as does a step that is not exactly one of
an action, a snippet, or a sentence.
An orchestration sequence has `name`, optional `continueOnError`, and `steps`
whose entries are `action: InvokeTestSequence` with a `sequence` name. A host
sequence has a `host` block with `script` or `scripts`, optional `arguments`, and
`elevated`.

The optional `descriptionLocalized` map adds labels by locale while retaining
`description` as the fallback. The `variables` mapping supplies scalar step
substitutions; built-ins such as `vmName`, `hostType`, and `guestKey` come from
the runner. [Globalization](07-globalization.md) covers label selection.

`sequenceGuid` supplies a persistent identity across renames;
`sequenceRevision` distinguishes changes to the action sequence.
`requiresSnapshot.id` identifies the reusable snapshot and VM, and an optional
`snapshotPolicy` adds source provenance and age constraints. These test records
are separate from the deployment YAML despite their shared phase names.

Identity mappings live at `config/current/users.yml`, bootstrapped from
`config/template/users.yml.template`. Credentials live in
`vault/current/vault.yml`. A lab adds two schema-version 3 YAML documents.
`config/current/lab.<lab-name>.yml` holds the lab name, creation time, storage
paths, and the location of the pool configuration repository when set.
`vault/current/lab.<lab-name>.vault.yml` holds the lab name and a `users`
mapping of share credentials. [Lab settings schema](../../test/schemas/lab.schema.yml),
[lab vault schema](../../test/schemas/lab.vault.schema.yml).

An existing `users.yml` can gain new credential-free template entries. A sequence
names its logical user in `variables.username`; along a prerequisite chain the
top-level value wins. That logical username can resolve to `localOsUser` and to
corporate `domain`/`sam` or `upn` login text. The planner also projects `hostname`,
`memoryStartupBytes`, `cores`, and `exposeVirtualizationExtensions` from the same
cascade, which ignores blank values. `domain` with `sam` wins over `upn`, a `sam`
alone is used as is, and a `domain` without `sam` fails the pre-cycle check in
either strict mode.

| Mapping | Secret lookup |
| --- | --- |
| Empty `vaultKey` | Login uses the logical username as the vault key and can generate its password on first access. |
| Nonempty `vaultKey` | Login uses that explicit key. The authentication implementation requires an existing entry and does not generate a replacement. |
| `localOsPasswordRef` | Selects the guest's local account secret, defaulting to the logical username. This path permits generation even for an explicitly named key. |

An absent `strict` key means strict, although the committed template ships
`strict: false`. Strict pre-cycle checks reject undeclared sequence identities
and missing explicit login secrets; without strict, a missing `vaultKey` entry
only warns and usernames are not scanned. An existing entry with an empty
password fails in either mode. The strict checker scans usernames in framework
and project sequence YAML, not only the selected top-level sequences. Initialization creates a vault only if it is
absent. Credentials persist across successful and failed cycles until explicitly
changed or removed; password updates retain the previous password and update
`updatedUtc`. If two reads find a damaged YAML document, the pre-cycle
check takes the vault lock, confirms the revision, and archives the exact
bytes. The previous version is retained under `config/previous/users.yml/`
or `vault/previous/vault.yml/`, respectively. The check recreates the users
mapping from its template or recreates an empty vault. Restore or re-enter
any credentials required by later steps.

Service-builder previews use the authentication implementation's `ReadOnly`
lookup. It reads the existing mapping and vault snapshot without initializing
files, generating passwords, or writing audit records. A missing automatic
credential returns no value to represent work for the real build; an absent
explicit `vaultKey` or an unusable stored credential still fails the preview.

Besides guest login users, the template declares service-VM administrator
accounts and entries that only name vault secrets: `internal-auth-key`,
`github-mirror-token`, and `github-mirror-signing-key`. The caching-proxy seed
reads the mirror token only when its `vaultKey` is nonempty and the entry
exists, so an absent token stays anonymous and is never generated; storing a
token through the proxy start also records that mapping. The signing key is
created only when the vault holds no entry for it and is reused by later
rebuilds; a failed vault read never replaces it.

Sources: [runner selection](../../test/modules/Test.SequencePlanner.psm1),
[sequence resolution](../../test/modules/Test.SequenceResolve.psm1),
[guest schema](../../test/schemas/sequence.schema.yml),
[phrase schema](../../test/schemas/phrases.schema.yml),
[phrase reader](../../test/modules/Test.StepPhrase.psm1),
[users schema](../../test/schemas/users.schema.yml),
[vault schema](../../test/schemas/vault.schema.yml),
[identity template](../../config/template/users.yml.template),
[authentication implementation](../../test/extension/authentication/default.psm1),
[pre-cycle validation](../../test/Test-Config.ps1),
[cycle initialization](../../test/modules/Test.RunnerInnerLoop.psm1),
[project clone](../../test/modules/Test.HostGit.psm1),
[source selection](../../test/modules/Test.SourceSelection.psm1),
[configuration template](../../config/template/test.config.yml.template), and
[caching-proxy seed](../../test/modules/Test.CachingProxyService.psm1).

Registry login uses [credential-provider dispatch](../../automation/Yuruna.Component.Registry.psm1)
and [CLI or environment credentials](../../automation/Yuruna.CredentialProvider.psm1),
rather than implicitly reading the test vault. Kubernetes Secrets are created by
configured workload commands. The [config service](../../test/service/Start-ConfigService.ps1)
separately reads harness-vault credentials for pool and stash storage and
serves them to the caching proxy and the stash, download-agent, and pool-control
VMs over mutual TLS; that exchange is shown in the
[service credential channel](06-deployment.md#service-credential-channel).

## Managed host configuration

The test harness resolves registered document IDs to files in the framework
checkout. This view groups operator configuration, credentials, and saved
versions by their on-disk directories. The dotted relationships describe
lookups and optional references. [Configuration registry](../../automation/Yuruna.Configuration.psm1),
[host configuration](../test-config.md#42b11c32-0014).

```mermaid
erDiagram
    yuruna-config-registry ||..o{ config-current : resolves
    yuruna-config-registry ||..o{ vault-current : resolves
    config-template |o..o{ config-current : seeds
    config-current |o--o{ config-previous : archives
    vault-current |o--o{ vault-previous : archives
    config-current }o..o{ vault-current : "references secrets"
    yuruna-config-registry {
        string Id
        string Store
        string Seed
        string Merge
        string Schema
    }
    config-template {
        path TemplatePath
    }
    config-current {
        path Path
        string Revision
    }
    config-previous {
        string version_name
        bytes original_bytes
    }
    vault-current {
        path Path
        string Revision
    }
    vault-previous {
        string version_name
        bytes original_bytes
    }
```

`config/current/` holds `test.config.yml`, `users.yml`, `transports.yml`,
extension manifests, lab profiles, and wizard answers. `vault/current/` holds
the authentication vault, lab credentials, and the Google Cloud key document.
Templates supply defaults according to the registry's seed and merge policies.
The extension loader reads installed manifests from `config/template/` and
applies an `active` override from `config/current/<area>.config.yml` when set.
`Test-Config` validates the effective manifest for each area with an existing
override. A missing `transports.yml` with its template present produces one
run-level warning that the host will send no notifications.
[Extension loader](../../test/modules/Test.Extension.psm1),
[configuration check](../../test/Test-Config.ps1),
[gate result](../../test/modules/Test.ConfigPreflight.psm1).

`setup.answers.<type>.yml` stores the reusable choices for a standalone, lab,
or worker setup. A worker answer file stores the selected Syzygy address
and automation choice. New machines must separately authorize retirement of
their local services. [Setup answer writer](../../install/setup.ps1).

Designated keys such as `repositories.ghToken` can carry `vault:<key>` references.
The module resolves those references through the main vault at the consumption
point. The status editor exposes secret-state markers in its configuration view.
[Configuration store](../../automation/Yuruna.Configuration.psm1),
[status editor](../../test/service/Invoke-HostServiceRuntime.ps1).

The store computes the revision from the exact file bytes. A change saves the
preceding bytes under `config/previous/<file>/` or `vault/previous/<file>/`, with
the timestamp and writer in the version name. A custom document path uses
`<path>.previous/`. The browser submits an expected revision, and the store
compares it under lock before saving. The configuration Git repository on the
pool share separately carries membership and assignment records.
[Document history](../../automation/Yuruna.Configuration.psm1),
[pool configuration schema](../../test/schemas/pools.schema.yml).

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.11

[Architecture](../architecture.md) | [Design overview](README.md)
