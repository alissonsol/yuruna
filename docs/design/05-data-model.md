# Configuration data model

Trace a project setting from YAML to a resource output, a Helm release, or a credential lookup.

## Project configuration

The project root and configuration subfolder select the files read by
[Deploy-Resource](../../automation/Deploy-Resource.ps1),
[Publish-Component](../../automation/Publish-Component.ps1), and
[Deploy-Workload](../../automation/Deploy-Workload.ps1). For example, the root
`example/website` and subfolder `localhost` select
[`example/website/config/localhost/`](https://github.com/alissonsol/yuruna-project/tree/main/example/website/config/localhost).
See [the architecture](../architecture.md#three-phase-deployment-model)
for the purpose of each phase.

Each complete deployment target has three phase files in `config/<cloud>/`.
The two dashed links group optional secret files by directory. Project
secrets can serve several targets. The [host vault](#test-identities-and-vault)
belongs to the test harness and has a separate lookup path.

```mermaid
erDiagram
    project-root ||--|{ config-subfolder : contains
    config-subfolder ||--|| resources-yml : defines
    config-subfolder ||--|| components-yml : defines
    config-subfolder ||--|| workloads-yml : defines
    %% Optional project and target secrets
    project-root ||..o{ config-secrets : shares
    config-subfolder ||..o{ target-secrets : scopes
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
```

| Project root | Configuration subfolders | What the tree supplies |
| --- | --- | --- |
| [`example/website`](https://github.com/alissonsol/yuruna-project/tree/main/example/website) | `localhost`, `aws`, `azure` | The same web application with three sets of phase files |
| [`example/text-to-sql`](https://github.com/alissonsol/yuruna-project/tree/main/example/text-to-sql) | `localhost` | A web app that connects to PostgreSQL |
| [`template/`](https://github.com/alissonsol/yuruna-project/tree/main/template) | `localhost` | A project template with `yrn42template` component and workload directories |
| [`example/nested.host`](https://github.com/alissonsol/yuruna-project/blob/main/example/nested.host/test/install-yuruna.sh) | None | An installer for an Ubuntu KVM host |

The framework's [shared resource templates](../../global/resources/) cover
the website's three targets. [Registry authentication](../../automation/Yuruna.CredentialProvider.psm1)
also recognizes Google Artifact Registry. GCP provisioning remains
[planned](../architecture.md#three-capabilities).

[Validation](../../automation/Yuruna.Validation.psm1) checks
`config/<cloud>/secrets/*.txt` for the resource phase and reports blank
files. The workload check rejects blank files there or in the shared
`config/secrets/*.txt` directory. Both directories may be absent.
The [Kubernetes Secret writer](#kubernetes-secret-references) runs separately during deployment.

## Phase records and references

The localhost website's
[resource file](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/resources.yml)
defines the registry and Kubernetes context. Its
[component file](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/components.yml)
and [workload file](https://github.com/alissonsol/yuruna-project/blob/main/example/website/config/localhost/workloads.yml)
refer to those resources by name. The dashed links show the lookups in
this example. Other projects can use their own expressions.

```mermaid
erDiagram
    resources-yml ||--|| global-variables : globalVariables
    resources-yml ||--|{ resources-entry : resources
    %% Website lookups through the resource outputs
    global-variables |o..o| resources-entry : registryName
    resources-entry |o..o{ components-entry : registryLocation
    resources-entry |o..o{ workloads-entry : context
    workloads-entry ||--o{ deployments-entry : orders
    global-variables {
        string runID
        string runTag
        string project
        string registryName
        string namespace
    }
    resources-entry {
        string name
        string template
        map variables
    }
    components-entry {
        string project
        string buildPath
        map variables
        string buildCommand
        string tagCommand
        string pushCommand
    }
    workloads-entry {
        string context
        map variables
        list deployments
    }
    deployments-entry {
        string kubectl
        string helm
        string shell
        string chart
        map variables
    }
```

| Resource name after expansion | How the website uses it |
| --- | --- |
| `componentsRegistry` | `registryName` points to this resource. The Docker commands and the workload's `_registryLocation` read `componentsRegistry.registryLocation` from the [registry output](../../global/resources/localhost/registry/localhost-registry.tf). |
| `localhost-website-<runID>` | `runTag`, `project` and `runID` form both the destination context and the workload's `context`. The workload reads `<context>.hostname` and `<context>.frontendIP` from the [context copy outputs](../../global/resources/localhost/context-copy/endpoints.tf). |

- [Resources](../../automation/Yuruna.Resource.psm1) expand `name` before
  using it as an output key. [Validation](../../automation/Yuruna.Validation.psm1)
  checks uniqueness both before and after expansion. A nonempty `template`
  selects `resources/<template>` in the project first, then
  `global/resources/<template>` in the framework. Resource variables
  override globals in `terraform.tfvars.json`.
- [Components](../../automation/Yuruna.Component.psm1) build in
  `components/<buildPath>`. The default path is the component's `project`.
  For the website, `project` is `website` and `buildPath` is
  `frontend/website`. Each build, tag, or push command can come from the
  entry or fall back to the file's globals. The website defines all three
  commands in `globalVariables`.
- [Workloads](../../automation/Yuruna.Workload.psm1) expand `context` to a
  Kubernetes context name and run the listed deployments in order.
  Validation rejects duplicate contexts before and after expansion.
  Each chart needs a `variables.installName` that expands to a unique
  release name within its context. The website installs the
  [`frontend/website` chart](https://github.com/alissonsol/yuruna-project/tree/main/example/website/workloads/frontend/website)
  as `website-<runID>`.
- A [deployment](../../automation/Yuruna.DeploymentKind.psm1) selects one
  operation. `kubectl` and `helm` supply arguments to their tools, `shell`
  supplies a command, and `chart` names a directory under `workloads/`.
  When multiple operation keys have values, `chart` takes precedence. Otherwise
  the last populated key in the order `kubectl`, `helm`, `shell` wins.

## Generated phase data

The [resource publisher](../../automation/Yuruna.Resource.psm1) writes
`config/<cloud>/resources.output.yml`. It keeps a recorded
`globalVariables.runID` across reruns. Before applying a managed resource,
it records the expanded name with an empty map so that
[cleanup](../../automation/Yuruna.Clear.psm1) can find a failed deployment.
A successful apply replaces that map with the result of `tofu output -json`.

```mermaid
erDiagram
    resources-yml ||--o| resources-output-yml : generates
    resources-output-yml ||--o{ resource-name : indexes
    resource-name ||--o{ tofu-output : exports
    %% Optional inputs, including shared workload fallback
    resources-output-yml |o..o| components-yml : supplies
    resources-output-yml |o..o{ workloads-yml : supplies
    resources-output-yml {
        map globalVariables
    }
    tofu-output {
        bool sensitive
        object type
        object value
    }
```

[Variable expansion](../../automation/Yuruna.VariableExpansion.psm1) exports
globals by key and `<name>.<output>.value` as `<name>.<output>` in the
process environment. Both consumers read those values verbatim. Later
layers override earlier ones.

| Consumer | Layers from lowest to highest precedence |
| --- | --- |
| [Component publisher](../../automation/Yuruna.Component.psm1) | Resource outputs, component file globals, component variables |
| [Workload publisher](../../automation/Yuruna.Workload.psm1) | Resource outputs, workload file globals, workload variables, deployment variables |

Only the workload publisher tries `config/resources.output.yml` when the
selected subfolder has no output file. It writes the merged chart values
and `contextName` to the staged `values.yaml`. Under `.yuruna/<cloud>/`,
`resources/<name>/` holds OpenTofu state, `components/` holds build logs,
and `workloads/<context>/<installName>/` holds the chart copy.
The [deployment phase ledger](../../automation/Yuruna.DeploymentPhaseLedger.psm1)
stores input hashes and phase results separately in `deploy-ledger.json`.
A retry can reuse an earlier phase once if its inputs still match and its
outputs remain available. A successful final phase removes the ledger.

## Kubernetes Secret references

The [Text-to-SQL workload](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/config/localhost/workloads.yml)
passes Secret **names** to Helm. `appTlsSecret` selects the ingress TLS
Secret, `appPodCertSecret` the pod certificate, and `applicationDatabaseSecret` the
database credential. The diagram follows the database password.

```mermaid
flowchart TB
    ubuntu-server-24-workload-k8s-text-to-sql-db-sh["Database setup"] -->|writes| agent-ro-password["agent_ro.password"]
    agent-ro-password -->|one password| set-database-secret-ps1["Set-DatabaseSecret.ps1"]
    workloads-yml["workloads.yml"] -->|applicationDatabaseSecret| set-database-secret-ps1
    set-database-secret-ps1 -->|kubectl create| text-to-sql-db["text-to-sql-db"]
    workloads-yml -->|applicationDatabaseSecret| text-to-sql-ui-yml["Pod template"]
    text-to-sql-ui-yml -->|secretKeyRef| text-to-sql-db
    text-to-sql-db -->|password| text2sql-pg-password["TEXT2SQL_PG_PASSWORD"]
```

The [guest database setup](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/test/ubuntu.server.24/ubuntu.server.24.workload.k8s.text-to-sql.db.sh)
writes `~/.text-to-sql/agent_ro.password` with mode `0600`.
[The Secret writer](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Set-DatabaseSecret.ps1)
checks for one nonblank line and rejects characters that could change the
connection string. It deletes the previous Secret in the specified
namespace and sends the replacement manifest through
standard input. The [pod template](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/workloads/frontend/text-to-sql-ui/templates/01-text-to-sql-ui.yml)
combines the password with `HOST_IP` and the read-only role
`yuruna_agent_ro` in `TEXT2SQL_PG_CONN`.
The [web app](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Services/PostgresConnectionString.cs)
checks that variable first, then `ConnectionStrings:Postgres`, then a
password-only setting for a local database.

## Test identities and vault

The [project runner file](https://github.com/alissonsol/yuruna-project/blob/main/test/test.runner.yml)
lists top-level sequences by name. The
[resolver](../../test/modules/Test.SequenceResolve.psm1) looks in project
test directories before framework sequences. For a
[guest sequence](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/workload.guest.ubuntu.server.26.k8s.website.page.ssh.yml),
the [planner](../../test/modules/Test.SequencePlanner.psm1) follows
`guestPrerequisites` for the selected guest OS. The
[sequence schema](../../test/schemas/sequence.schema.yml) requires
`description`, `keystrokeMechanism` and `guestPrerequisites`. It defines
`component` and `workload` as ordered action lists. For example, the
Ubuntu Server 26.04 website page check names
`workload.guest.ubuntu.server.26.k8s.website.ssh` as its prerequisite
so the deployment runs before the browser checks.

```mermaid
erDiagram
    test-runner-yml }o..o{ sequence-yml : selects
    sequence-yml }o..o{ sequence-yml : requires
    %% Only sequences with a username request a mapping
    sequence-yml }o..o| users-entry : username
    users-yml ||--o{ users-entry : users
    users-entry ||--o| corporate : maps
    vault-yml ||--o{ vault-entry : users
    users-entry }o..o| vault-entry : vaultKey
    users-entry }o..o| vault-entry : localOSPasswordRef
    test-runner-yml {
        list sequences
    }
    sequence-yml {
        string sequenceGuid
        int sequenceRevision
        string keystrokeMechanism
        map guestPrerequisites
        map variables
        list component
        list workload
    }
    users-yml {
        bool strict
    }
    users-entry {
        string localOSUser
        string vaultKey
        string localOSPasswordRef
    }
    corporate {
        string domain
        string sam
        string upn
    }
    vault-entry {
        string password
        string previousPassword
        string updatedUtc
    }
```

The [sequence engine](../../test/modules/Test.SequenceEngine.psm1) treats
`variables.username` as a logical name. In the example it is `yuuser26`.
The [default authentication provider](../../test/extension/authentication/default.psm1)
looks up that name under `users` in `config/current/users.yml`. It selects
`loginUser` in order from `domain\sam`, `sam`, `upn`, or `localOSUser`.
The provider falls back to the logical name when a mapping is absent.
By default, [runner validation](../../test/Test-RunnerConfig.ps1) applies
`strict: true` and blocks the cycle if a sequence names an undeclared
user or a declared `vaultKey` has no matching entry.

Both lookups read `users.<key>.password` in the host's plaintext
credential cache, `vault/current/vault.yml`. The two keys let a corporate
login and a guest OS account use different credentials.

| Use | Key from the [user mapping](../../test/schemas/users.schema.yml) | Missing [vault entry](../../test/schemas/vault.schema.yml) |
| --- | --- | --- |
| Sequence login | `vaultKey`, otherwise the logical name | An explicit key must exist. The default key allows generation. |
| Guest OS provisioning | `localOSPasswordRef`, otherwise the logical name | Either key allows generation. |

## Managed host configuration

The [configuration registry](../../automation/Yuruna.Configuration.psm1)
maps document IDs to files, templates and secret fields. Managed files
live in `config/current/` or `vault/current/`, with prior versions under
the corresponding `previous/` directory.

| File | Field | Reader |
| --- | --- | --- |
| [`test.config.yml`](../../config/template/test.config.yml.template) | `repositories.projectUrl` | [Project checkout](../../test/modules/Test.InnerRunner.psm1) |
| [`test.config.yml`](../../config/template/test.config.yml.template) | `repositories.gitHubToken` | [GitHub source access](../../automation/Yuruna.GitHubSource.psm1) |
| [`transports.yml`](../../config/template/transports.yml.template) | `transports.resend.apiKey` | [Notification provider](../../test/extension/notification/default.psm1) |

For the two credential fields, `Get-YurunaConfigValue -ResolveSecret`
accepts a literal or a reference with the lowercase prefix `vault:`,
such as `vault:github-token`. References
require the default file-backed provider. It reads the raw key without
creating a password or consulting a logical user's mapping. A malformed
reference yields `invalid`, a missing credential yields `dangling`, and
a successful lookup yields `set`. Empty values yield `unset` and plain
values yield `literal`. [Configuration sync](../../test/modules/Test.HostConfigSync.psm1)
preserves host-specific secrets, local project paths and mount settings.

## Lab storage settings

[Lab creation](../../test/lab/New-Lab.ps1) pairs
[`config/current/lab.<name>.yml`](../../test/schemas/lab.schema.yml)
with [`vault/current/lab.<name>.vault.yml`](../../test/schemas/lab.vault.schema.yml)
by `lab.name`. Both documents use `schemaVersion: 3`. The settings
record `lab.createdUtc` and can include `lab.poolPath`, `lab.stashPath`
and `lab.configurationGitPath`. The lab vault supplies `users` entries
for workers to merge into their host vaults. Each lab entry requires
both `password` and `updatedUtc`.

[Pool storage](../../test/modules/Test.PoolStorage.psm1) reads each
host's `test.config.yml` under `networkStorage`.

| Store | Network location | Account | Local path |
| --- | --- | --- | --- |
| Pool | `poolStorageNetworkPath` | `poolStorageSmbAccount` | `poolStorageMountPoint` |
| Stash | `stashStorageNetworkPath` | `stashStorageSmbAccount` | `stashStorageMountPoint` |
| Images | `imageStorageNetworkPath` | `imageStorageSmbAccount` | `imageStorageMountPoint` |

For shared NAS images, `Get-ImageStorageConfig` requires a separate
mount point and a `yuruna.images` directory directly under the share
root. Its credential key is `smb.images.` followed by a SHA-256 digest
of the normalized server name and account. This lets the same account
name use different passwords on different servers.

See the [storage layout](03-data-flows.md#pool-storage-layout) for the contents of these locations.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.14

[Architecture](../architecture.md) | [Design overview](README.md)
