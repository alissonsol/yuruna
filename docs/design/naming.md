# Naming conventions

This reference defines naming rules for components, configuration, scripts, and pages, including exemptions for external contracts.

A name is read far more often than it is written, and a name that disagrees
with a neighboring one costs a reader a lookup every time. These rules exist
so a name can be *derived* rather than remembered: knowing the component and
the shape of the thing is enough to predict what it is called.

<a id="components-every-long-running-network-component-is-a-service"></a>

## Component names

Use sentence case in prose. The name describes the component's role.
Use the exact deployment slug in commands, extension areas, VM names
and systemd units. [Syzygy names](#syzygy-names) apply to the service VMs
that a Syzygy host builds for the lab.

| Component | Name in prose | Deployment slug or configuration key |
| --- | --- | --- |
| Squid on the cache VM | caching proxy | `caching-proxy-service` |
| Parser for Squid requests | Squid access log parser | `caching-proxy-parser-service` |
| Prometheus metrics for Squid | Squid exporter | `squid-exporter` |
| Pool configuration UI and API | pool control service | `pool-control-service` |
| Fleet telemetry | pool aggregator | `pool-aggregator-service` |
| Artifact store daemon | stash service | `stash-service` |
| Shared image downloads | download agent | `download-agent-service` (`downloadAgentService` in configuration) |
| Per-host HTTP endpoint | host service | `hostService` |
| Per-host mTLS credentials | configuration service | `configurationService` |

Upload an artifact to the **stash**. The **stash service** stores it as
a **stash entry**. Its backing files use **stash storage**. The **cache VM**
runs several services, including the **caching proxy** and the **pool aggregator**.

Each host has a **status page**. The **lab dashboard** links to Grafana's
**Yuruna hosts dashboard**, **cache health dashboard** and **caching proxy
dashboard**. The last two show registry traffic and web traffic respectively.

## Durations: two units, spelled out

`<name>Ms` for sub-second values, `<name>Seconds` for everything else, and no
unsuffixed duration. Environment variables follow with `YURUNA_*_SECONDS` /
`YURUNA_*_MS`. A new name takes one of those two units.

A few names carry another unit. They are configuration keys, wire fields and
command-line flags that callers already depend on, so they keep their names:
`cycle.labHealth.armWindowHours` and the sequence baseline's `maxAgeHours`;
the pool aggregator's `windowMinutes` and `atUtcMillis` fields; the Git mirror
status's `pinRetentionDays`; and the stash service's `--pool-window-days` and
`--pool-refresh-secs` flags.

A value carried in a **type that already names its unit** -- .NET `TimeSpan`,
Go `time.Duration` -- takes no suffix: `hostTtl`, `pushTimeout`,
`$sw.Elapsed`. The suffix exists to disambiguate a bare number, and there is
nothing bare about `2 * time.Hour`.

## Booleans: a bare adjective or verb phrase

`enabled`, `stopOnFailure`, `moveLogsToPoolStorage`, `alwaysRedownload`. No `is` or
`should` prefix, and no `Enabled` suffix on a compound -- nest it instead:

```yaml
automaticRepair:
  enabled: false
  repairAttemptLimit: 2
```

PowerShell locals are the exception that proves the rule: `$isRunning` /
`$shouldRetry` are idiomatic *there* and stay.

<a id="acronyms-are-words-in-camelcase"></a>

## Acronyms in prose and code

Write **ID**, **IP**, **VM**, **OCR** and **XML** in prose. In .NET and
PowerShell names, keep two-letter acronyms uppercase (`HostID`, `Get-VMIP`)
and capitalize only the first letter of longer acronyms (`OcrProvider`,
`XmlReader`). See the [host contract](../../framework/host/Yuruna.Host.Contract.psm1).

Start lower camel case names with a lowercase word or acronym, as in
`hostID`, `vmStart`, `cachingProxyIPAddress` and `xmlReader`.
Use the spelling required by a protocol or external API when naming its
fields. Environment variables use `SCREAMING_SNAKE_CASE`.

## PowerShell verbs and module namespaces

- `Test-` is a **validation predicate** and nothing else: it answers a
  question, it does not run work. `Test-RunnerConfig.ps1` validates; the thing that
  *runs* a sequence is `Debug-TestSequence.ps1`.
- `Invoke-` runs something to completion and returns; `Start-` launches a
  long-running process that owns the host until it is stopped -- whether it
  detaches (`Start-HostService.ps1`) or holds the terminal until Ctrl+C
  (`Start-TestRunner.ps1`); `Debug-` also runs to completion but is built for
  a human in the loop -- it reuses existing state and takes a step window so a
  failure can be re-entered, which is why the sequence dev helper is
  `Debug-TestSequence.ps1`.
- Module namespaces: `Test.*` is the test harness, `Yuruna.*` is product
  automation and the host drivers.

## Config keys

camelCase, nested under the block that owns them, named for what they mean
rather than for the file they came from. "pool" unqualified means the host
fleet; the NAS that fleet shares is **pool storage**
(`poolStorageNetworkPath`), which is what the code calls it.

Use only the current names. If a configuration contains an obsolete key,
`operate/Test-RunnerConfig.ps1` reports an error and gives the new name. To convert the
file, including values and nested keys, run
`pwsh framework/tools/Convert-RunnerConfig.ps1`. The two scripts read the table of
obsolete keys in
[`framework/runner/modules/Test.ConfigNaming.psm1`](../../framework/runner/modules/Test.ConfigNaming.psm1).

## Test-VM names

`<testVMNamePrefix><guestKey>[-<hostID8>]-<NN>`, with the guest key **verbatim**
-- `test-guest.ubuntu.server.24-01`. See
[framework/host/README.md](../../framework/host/README.md) for what a host implementation may
assume about it.

## Syzygy names

[Start-Syzygy](../../operate/lab/Start-Syzygy.ps1) names a lab's service VMs
`yuruna-<key>-N`, as in `yuruna-caching-proxy-159`, and its pool
`syzygy-<host platform>-N`, as in `syzygy-macos-159`. The key is the service's
area without `-service`; the host platform is `macos`, `windows`, or `ubuntu`,
the same word as the `LabFolder` Start-Syzygy proposes, `syzygy/<host platform>`.
`N` is the last
octet of the host's LAN IPv4 address in decimal, or on an IPv6-only host the
last hextet in lowercase hexadecimal, so every name of one lab carries the
same suffix. [Test.Syzygy](../../framework/runner/modules/Test.Syzygy.psm1) derives them.

## Host IDs: one key, two renderings

The host ID is `42` plus 30 hex, and the **undashed 32-hex** form is the only one
that is ever a key -- `runtime/host.uuid`, the `members` of `pools.yml`, every telemetry label.
Two renderings exist and neither may be written back to a store:

| Form | Where | Produced by |
| --- | --- | --- |
| `42a1b2c3d4e5...` (32 hex) | every store, join and label | `Get-YurunaHostID` |
| `42a1b2c3-d4e5-...` (8-4-4-4-12) | any surface showing an operator a **full** ID | `Format-YurunaHostID`, JS `Y.guid` |
| `42a1b2c3` (first 8) | dense surfaces -- dashboard columns, `<hostID8>` in a VM name | JS `Y.shortHost`, the dashboard's value mapping, `Get-TestVMName` |

The dashes are not decoration: a lab holds a dozen IDs that share the `42`
prefix, and 32 undifferentiated hex characters cannot be checked against another
screen by eye. Because the dashed form is what an operator copies, every
pool administration command canonicalizes on the way in through
`ConvertTo-YurunaHostID`.

Render and canonicalize are not inverses. A renderer passes anything that is not
32 bare hex through untouched, so a pool GUID keeps its own dashes; the
canonicalizer strips braces and dashes first and returns `$null` on anything that
is not `42` + 30 hex. Never feed a rendering back to a store, and never hand a
pool GUID to the canonicalizer.

## Names in commands and diagnostic records

Use these English names in messages and guides. Copy the literal spelling
from the right column when invoking a command or reading a record.

**Service discovery and host settings**

| Name | Where to find it |
| --- | --- |
| Caching proxy base URL | `cachingProxyBaseUrl` in the caching proxy marker |
| Download agent base URL | `downloadAgentBaseUrl` in the download agent marker |
| Pool control service base URL | `poolControlServiceBaseUrl` in the pool control service marker |
| Stash service base URL | `stashServiceBaseUrl` in the stash service marker, separate from the host URL |
| Set pool run state | `Set-PoolConfiguredState.ps1` or `/api/pool/configured-state`. The requested state and the observed state can differ. |
| Writable pool configuration repository URL | `-ConfigurationGitUrl` or `pool.configurationRepositoryUrl` for administration, `POOL_CONTROL_CONFIGURATION_GIT_URL` in the service VM |
| Internal authentication key vault entry | `internal-auth-key`. The short-lived lab token is exchanged for the key. |
| Use the internal authentication key for this run only | `Sync-HostConfiguration.ps1 -UseInternalAuthenticationKeyForThisRunOnly` |
| Save the internal authentication key | `-SaveInternalAuthenticationKey` with `-InternalAuthenticationKey`. Run-only mode and `-NoPool` prevent saving. |
| Runner configuration file | `test.config.yml`, identified by `test-config` |
| Runner configuration path | `-ConfigPath` or `YURUNA_CONFIG_PATH` |
| Database node IP address | The Text-to-SQL pod reads Kubernetes `status.hostIP` as `HOST_IP`. The address belongs to the node running the pod. |

**Installation and guest scripts**

| Name | PowerShell, shell or record spelling |
| --- | --- |
| Yuruna repository URL | `-YurunaRepo` or `YURUNA_REPO` |
| Git branch or tag | `-YurunaBranch` or `YURUNA_BRANCH` |
| Pin the current release | `-PinVersion`, `--pin-version` or `PIN_VERSION=1` selects the release in `VERSION` |
| Git reference resolver | `Resolve-YurunaRef` or `resolve_yuruna_ref` |
| Configuration subdirectory | `ConfigSubfolder` or `ConfigSubfolder` selects the cloud configuration |
| Validation success | `Success` and `OK` expose the same Boolean. `Reason` carries the diagnostic. |
| Source image filename | `Filename` in provenance and `LocalFilename` in the request fingerprint, before disk conversion |
| Base image source URL | `Url` in provenance and `SourceUrl` in the request fingerprint |
| Downloaded image size | `SizeBytes`, `downloadedSize` or `LocalByteCount` measures bytes before conversion |
| Expected script SHA-256 digest | `E_SHA` or `EXEC_SHA256` |
| Expected retry library SHA-256 digest | `E_RETRY_SHA` or `EXEC_RETRY_SHA256` covers `framework/automation/yuruna-retry.sh` separately |
| Fallback framework repository | `E_FB_REPO`, `EXEC_FALLBACK_REPO`, then `YURUNA_GITHUB_REPO` |
| Fallback framework revision | `E_FB_REF`, `EXEC_FALLBACK_REF`, then `YURUNA_GITHUB_REF` |
| Type text and press Enter | `typeTextAndPressEnter` in a sequence |

**Cycle evidence**

Use the manifest kind to find an artifact. A missing event and a gap in
other telemetry have separate records.

| Name | File or pattern | Manifest kind |
| --- | --- | --- |
| Cycle event delivery report | `cycle.events.delivery.json` | `ndjson-delivery` |
| Cycle event gaps | `cycle.events.gaps` | `ndjson-gaps` |
| Cycle telemetry gaps | `telemetry_gaps.json` | `telemetry-gaps` |
| Cycle failure index | `failures.json` in the archive | `failures` |
| Failure screenshot | `failure_screenshot*.png` | `screenshot-failure` |
| Failure screenshot OCR text | `failure_ocr*.txt` | `ocr-failure` |
| Guest diagnostic report | `*.system.diagnostic.*` | `diagnostic-guest` |
| Host diagnostic report | `host.diagnostic.txt` | `diagnostic-host` |
| Guest fetch helper log | `last-fetch-and-execute.log` | `fetch-and-execute-log` |
| Guest fetch helper profile | `fetch-and-execute-profile.log` | `fetch-and-execute-profile` |

The **cycle generation ID** (`cycleGeneration`, `YURUNA_CYCLE_GENERATION`)
connects the attempt to its child processes. The **sequence invocation ID**
(`E_QI`) and **step invocation ID** (`E_SI`) identify work inside it.
Read the **failure reproduction command** from `repro.command` and
**host storage at failure** from `context.hostStorage`. The event exposes
them as `reproCommand` and `hostStorage`. On rewind, `checkpointStep` gives
the **failed step number**. The `warm_resume` event's `resumeFromStep`
gives the earlier restoration point.

| Diagnostic | Recorded value |
| --- | --- |
| Host busy with another VM | `vm_admission_occupied` |
| Host availability unknown | `vm_admission_unknown` |
| Cycle worker launch failed | `cycle_spawn_failed` |
| Unrecorded cycle outcome | `outcome_unrecorded` |

**Catalog names** use English (United States) for `en-US`, Hebrew (Israel)
for `he-IL`, Portuguese (Brazil) for `pt-BR` and Simplified Chinese (China)
for `zh-CN`. Keep request tags distinct even when they select the same catalog.

## Pages

Named for their function, not their file history: `config.html`,
`diagnostics.html`, `performance.html`. `index.html` is the status page.

## Exempt: foreign contracts

These look like rule violations and are not. They belong to somebody else's
schema, and "fixing" them breaks the contract:

| Name | Owner |
| --- | --- |
| `AddSeconds`, `TotalSeconds`, `ElapsedMilliseconds` | .NET API surface |
| `periodSeconds`, `initialDelaySeconds`, `timeoutSeconds` in manifests | Kubernetes schema |
| `squid-exporter`, `squid.service`, `/var/log/squid` | upstream squid + boynux/squid-exporter |
| `GH_TOKEN` as an **environment variable** | `gh(1)` convention (the config *key* is `gitHubToken`) |
| `ypool-nas`, `ystash-nas` | external NAS hostnames |
| `RestartSec`, `OnBootSec`, `OnUnitActiveSec`, `AccuracySec` | systemd unit/timer directives |
| `-TimeoutSec` as a cmdlet **argument** | PowerShell (`Invoke-WebRequest`); our own parameters are `-TimeoutSeconds` |
| `TEST-NET-1/2/3` | RFC 5737 documentation ranges |

Cycle-artifact files under `status/log/` and the entries in the changelog
record what was true when they were written; they keep their original
spellings.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

[Architecture](../architecture.md) | [Design overview](README.md)
