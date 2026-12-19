<a id="427ac634-0001"></a>

<a id="yuruna-authentication-instructions"></a>

# Authentication

How an operator authenticates to each supported cloud, how the
component-push pipeline authenticates to a container registry
unattended, and the threat model for the host vault.

<a id="427ac634-0002"></a>

## Docker Desktop

- No need to authenticate!

<a id="427ac634-0003"></a>

## AWS

- Create an administrator user (not the root user) per [AWS guidance](https://docs.aws.amazon.com/IAM/latest/UserGuide/getting-started_create-admin-group.html).
- Login with the [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/cli-configure-quickstart.html) (once per PowerShell session):
  - `aws configure` -- enter `AWS Access Key ID`, `AWS Secret Access Key`, `Default region name`, `Default output format`.
  - Show [current configuration](https://docs.aws.amazon.com/cli/latest/userguide/cli-configure-files.html): `aws configure list`.
  - Verify the account is ready: `aws eks list-clusters`.

<a id="427ac634-0004"></a>

## Azure

- Login and select a subscription (once per PowerShell session):
  - `az login --use-device-code`
  - If needed: list and set a default subscription:
    - `az account list -o table`
    - `az account set --subscription xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxx`
    - Show current: `az account show --query "{name:name, isDefault:isDefault, id:id, user:user.name}" -o tsv`

<a id="427ac634-0005"></a>

## Google Cloud

> **Note:** GCP deployment is planned and not yet available -- the
> `framework/deployment/resources/gcp/` resource templates do not ship yet. These steps
> prepare for it.

- One-time initialization:
  - Check currently active configuration: `gcloud config list`
  - `gcloud init --skip-diagnostics` -- start a new configuration and project so you don't disrupt other work.
  - Enable required APIs (adjust project name as needed). If this is the first API enabled for the project, billing must also be enabled.
    - <https://console.developers.google.com/apis/library/compute.googleapis.com?project=yuruna> -> `Enable API`
    - <https://console.developers.google.com/apis/library/containerregistry.googleapis.com?project=yuruna> -> `Enable API`
  - Set a default region for the project (preferably the same region used in the OpenTofu resource config):
    - Inspect: `gcloud compute project-info describe --project [project]`
    - Change: `gcloud compute project-info add-metadata --metadata google-compute-default-region=[region]`
  - GCP Docker Registry Access:
    - Create a service account with the role 'Container Registry Service Agent' (or reuse the one [auto-added](https://cloud.google.com/container-registry/docs/overview#container_registry_service_account) when you enabled the Container Registry API).
    - Create the JSON access key file:
      - Open the [API credentials](https://console.cloud.google.com/apis/credentials?project=yuruna) page and click the service account.
      - Under "Keys", select `Add Key` -> `Create new key` -> `JSON` -> `CREATE`. Save the downloaded file as `vault/current/gcp-access-key.json`.

- Per-session authentication:
  - Check defaults: `gcloud config list`
  - Active configuration: `gcloud config configurations list`; activate with `gcloud config configurations activate [configuration]`.
  - Active project: `gcloud projects list`; then `gcloud config set project [project]`.
  - Authorize the SDK: `gcloud auth application-default login`.

<a id="427ac634-0006"></a>

## Component registry login

The steps above are what an operator types once per session. The
component-push pipeline in
[`framework/automation/Yuruna.Component.psm1`](../framework/automation/Yuruna.Component.psm1)
does the equivalent unattended: log into the target container
registry before pushing the built image. Supported registries
(Azure ACR, AWS ECR, Google Artifact Registry, Docker Hub, generic
Docker login) each use a different CLI and credential model. The
dispatcher in
[`framework/automation/Yuruna.Component.Registry.psm1`](../framework/automation/Yuruna.Component.Registry.psm1)
asks the credential-provider registry in
[`framework/automation/Yuruna.CredentialProvider.psm1`](../framework/automation/Yuruna.CredentialProvider.psm1)
"what is the login command for `<host>`?" and pipes the answer
through the same `Invoke-ComponentCommand` wrapper that handles
build / tag / push, so the `registryLogin` phase shares
`docker.stderr.log` and `docker.rc` with the rest of the pipeline.

The dispatcher keeps registry knowledge out of `Yuruna.Component`,
which carries no per-registry branching like
`if ($registryLocation -like '*azurecr.io*')`. Adding a registry
kind (ECR, GAR, Docker Hub, Harbor, Nexus, ...) is one
`Register-CredentialProvider` call; nothing in `Yuruna.Component`
changes.

<a id="427ac634-0007"></a>

### Layering

`framework/automation/` contains `Yuruna.Component` and the registry for credential
providers.
[`framework/automation/Yuruna.CredentialProvider.psm1`](../framework/automation/Yuruna.CredentialProvider.psm1)
defines `$global:YurunaCredentialProviders`, `Register-CredentialProvider` and
`Get-CredentialProvider`. It registers the five built-in providers. Thus, the
component pipeline can push components without imports from `framework/runner/`. The
test-only helpers
(`Get-CredentialProviderMatrix`, `Repair-Credential`,
`Clear-CredentialProvider`) stay in
[`framework/runner/modules/Test.CredentialProvider.psm1`](../framework/runner/modules/Test.CredentialProvider.psm1),
which imports the automation module `-Global` and re-exposes
`Register`/`Get` to test callers. The bridge file
[`framework/automation/Yuruna.Component.Registry.psm1`](../framework/automation/Yuruna.Component.Registry.psm1)
concentrates the dispatch in one place.

<a id="427ac634-0008"></a>

### Public surface

| Function | Module | Used by |
|---|---|---|
| `Register-CredentialProvider -Type -Pattern -Authenticator [-LoginCommand]` | `Yuruna.CredentialProvider` | Built-in registrations at module load; external modules can add more |
| `Get-CredentialProvider -Target` | `Yuruna.CredentialProvider` | Dispatcher; introspection |
| `Get-CredentialProviderMatrix` | `Test.CredentialProvider` | Available for a capability matrix; no caller today |
| `Repair-Credential -Target` | `Test.CredentialProvider` | Available for a caller wanting to re-auth after a 401; **no automatic invoker today** |
| `Clear-CredentialProvider` | `Test.CredentialProvider` | Tests only |
| `Resolve-ComponentRegistryLogin -RegistryLocation` | `Yuruna.Component.Registry` | The push pipeline; returns the login command string or `$null` |

Each provider exposes two scriptblocks:

- **`Authenticator`** -- the re-auth entry point
  (`Repair-Credential`, if a caller invokes it). Runs the auth in-process
  (calls `az acr login`, `gcloud auth print-access-token | docker
  login`, ...). Returns `[bool]`.
- **`LoginCommand`** -- batch pipeline
  (`Yuruna.Component` push). Returns the shell command string the
  push pipeline pipes through its own logging wrapper, or `$null`
  when the environment doesn't have the credentials.

<a id="427ac634-0009"></a>

### Built-in providers

| Type | Pattern | Login command shape |
|---|---|---|
| `azurecr` | `\.azurecr\.io(/\|$)` | `az acr login -n <registry>` |
| `ecr` | `\.dkr\.ecr\.[^.]+\.amazonaws\.com(/\|$)` | `aws ecr get-login-password --region <region> \| docker login --username AWS --password-stdin <host>` |
| `gar` | `-docker\.pkg\.dev(/\|$)` | `gcloud auth print-access-token \| docker login -u oauth2accesstoken --password-stdin https://<host>` |
| `dockerhub` | `^(index\.)?docker\.io(/\|$)` | `$env:YURUNA_DOCKER_HUB_PASSWORD \| docker login --username $env:YURUNA_DOCKER_HUB_USERNAME --password-stdin` |
| `docker-generic` | `.+` | `$env:YURUNA_REGISTRY_PASSWORD \| docker login --username $env:YURUNA_REGISTRY_USERNAME --password-stdin <host>` |

Order matters and is preserved: more specific patterns precede the
catch-all `docker-generic`. A provider a project registers from outside the
module is consulted before all of these, the most recently registered first,
so the catch-all cannot shadow it and a project can replace a built-in kind for
its own hosts. The path-suffix tolerance (`(/|$)`) lets
`foo.azurecr.io/myimage` match the same provider as the bare host.

<a id="427ac634-000a"></a>

### Credential env vars

Docker Hub and `docker-generic` read credentials from environment
variables; the others derive auth from the operator's CLI context
(`az login`, `aws configure`, `gcloud auth login`) set up above:

| Env var | Used by |
|---|---|
| `YURUNA_DOCKER_HUB_USERNAME` / `YURUNA_DOCKER_HUB_PASSWORD` | `dockerhub` provider |
| `YURUNA_REGISTRY_USERNAME` / `YURUNA_REGISTRY_PASSWORD` | `docker-generic` provider |

When either env-var pair is missing, that provider's `LoginCommand`
returns `$null`: the push pipeline skips the login phase and the
operator's pre-existing docker credential helper handles the push.
This is the "no login needed" default for any registry without
provider-supplied credentials.

<a id="427ac634-000b"></a>

### Adding a new registry kind

1. Pick a `Type` name (`harbor`, `nexus`, `quay`, ...) and a regex
   `Pattern` matching the host shape.
2. Implement both scriptblocks (self-heal `Authenticator` and batch
   `LoginCommand`); return `[bool]` and `[string]` respectively.
3. Call `Register-CredentialProvider` at the bottom of
   [`Yuruna.CredentialProvider`](../framework/automation/Yuruna.CredentialProvider.psm1)
   in registration order -- more specific patterns first.
4. The push pipeline picks up the new provider on the next outer
   restart.

<a id="427ac634-000c"></a>

### Related registries

- [Host-condition registry](test-harness.md#host-condition-registry) -- same `New-YurunaRegistry` primitive, different domain.
- [Host I/O registry](host-io.md) -- the older, two-level registry that established the pattern.
- [Remediation dispatcher](failure-schema.md#remediation-dispatcher) -- classifies a 401 as `credential_expired` and RECOMMENDS re-authentication. It does not call `Repair-Credential`; applying the recommendation is the caller's job.

<a id="427ac634-000d"></a>

<a id="test-harness-vault--threat-model"></a>

## Host vault threat model

The test harness stores its host vault in `vault/current/vault.yml`.
**The host vault uses plaintext YAML.** Keep production secrets elsewhere.

What lands in it:

- per-cycle passwords for the throwaway guest OS accounts the harness
  creates (`yauser1`, `yuuser24`, `yt2sqluser`, etc.) on test VMs wiped
  and rebuilt every cycle. The accounts exist only inside the test VM;
  the harness rotates the password on first contact via `Set-Password`
  and never exports the value off the local machine;
- the administrator passwords of the service VMs
  (`caching-proxy-service-admin`, `pool-control-service-admin`,
  `stash-admin`, `download-agent-service-admin`, and the cache VM's
  Grafana administrator) and the password of the storage account
  (`networkUser`);
- the internal authentication key (`internal-auth-key`);
- the optional `dockerhub-token` and `github-mirror-token`, and the proxy
  owner's `github-mirror-signing-key`.

A password rotation keeps the replaced value as `previousPassword`.
A write that changes the vault archives the preceding bytes under
`vault/previous/vault.yml/`. The pre-cycle check can archive the exact
bytes of a damaged vault or user mapping before recreating it. A newly
created vault starts empty.

The default provider initializes `config/current/users.yml` from
`config/template/users.yml.template`. It can append new credential-free
entries when `users:` is the last top-level key. Existing mappings and
comments remain intact.

What never lands in it: cloud-provider credentials (`aws configure` /
`az login` / `gcloud auth ...` keep their own files, see sections
above) and SSH host keys (those live under `data/ssh/`).

Trust boundary:

| Layer | Mechanism | Why plaintext is acceptable |
|-------|-----------|----------------------------|
| File system | Active vault files and previous versions are gitignored and owner-only. The host service denies access to both locations. | An attacker with file system read access is already on the operator's machine, with equivalent or greater capability. |
| Process | Normal reads and writes use the vault lock. Writers replace the file atomically. Read-only previews read the current atomic snapshot. | Concurrent cycles cannot corrupt the file; not a confidentiality control. |
| Audit | Normal reads / writes / rotations append one JSON line to `data/extension/authentication/events.log`. Read-only previews write no audit event. Passwords never appear in the log. | Tampering detection, not encryption. |

Service-builder previews use the selected provider's optional
`Get-Password -ReadOnly` capability. The default provider reads existing
mapping and vault data without bootstrapping files, merging template users,
generating a password or logging a read. It returns a stored nonempty string,
or null when the ordinary build may generate an absent automatic credential.
An absent explicitly mapped credential or unusable stored value still refuses
the plan. A custom provider must declare the safe-read switch for a preview;
ordinary builds retain their existing getter contract.

`-ProposedSecret` is accepted only with `-ReadOnly`. It simulates a planned
`Set-Password` write to the raw logical user slot, without changing that slot.
When `users.yml` maps the getter to another vault key, the getter still reads
that mapped key; supplying a proposed logical value does not create or replace
the mapped credential.

If you extend the harness to drive a production system, do NOT
add production credentials to this vault. Wire a separate
authentication extension (see [Extensions API](extensions-api.md))
backed by DPAPI / system keyring / a real secret manager. Today's
`default` extension is intentionally minimal.

Implementation:
[`framework/runner/extension/authentication/default.psm1`](../framework/runner/extension/authentication/default.psm1)
(its header comment carries a one-line pointer back to this section).

---

<a id="427ac634-000e"></a>

## MCP adds no credential kind

The core framework and every Yuruna Go daemon except `caching-proxy-parser-service` serve the Model Context Protocol
(see [Extensions API -- MCP endpoints](extensions-api.md#mcp-endpoints)), and
none of them introduces a new secret, session or trust boundary to do it.

- A **mutating tool** passes the same lab-token gate its HTTP route passes, and
  refuses with the same reason tokens: `auth-unconfigured` when the service has
  no way in configured, `lab-token-unavailable` when the validator cannot be
  reached. There is one answer per service to "may this caller change
  something", and MCP asks it rather than answering it.
- A **read-only tool** carries exactly the exposure of the route it wraps. Those
  routes are open on the trusted LAN by design, so the tools are too.
- The **rotating Lab token remains the human path**. Nothing about MCP mints,
  stores or forwards one; a client that wants a mutating tool presents the same
  internal authentication key an automation caller presents to the route.
- The **core framework's stdio server holds no credential at all**, because its
  transport is the boundary: it has no listener, and a process reading one
  operator's stdin can do exactly what that operator can already do by typing
  the command themselves.

The practical consequence is that revoking or rotating the internal authentication key
closes the MCP surface exactly as it closes the HTTP one -- there is no second
place to look.

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
