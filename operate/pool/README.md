<a id="pool-admin"></a>

# Pool administrator

The pool administration CLI -- everything that reads or writes a lab's pool
configuration store -- plus the sample configuration files under [`examples/`](examples/).

| Script | Purpose |
|---|---|
| `New-Pool.ps1` | create a pool |
| `Remove-Pool.ps1` | delete one |
| `Add-PoolMembership.ps1` | add a host to a pool's members |
| `Remove-PoolMembership.ps1` | remove a host from ONE pool's members |
| `Move-PoolMembership.ps1` | replace a re-keyed host ID in one pool-configuration commit |
| `Remove-PoolHost.ps1` | purge a stale host: delete its NAS records and strip ALL memberships |
| `Set-PoolRepository.ps1` | set a pool's framework and project repository URLs (both, replacing any previous pair), or clear them with `-Clear` |
| `Set-PoolConfiguredState.ps1` | flip a pool between `run`, `paused` and `drain` |
| `Get-PoolConfiguration.ps1` | dump the whole configuration store as JSON |
| `Get-PoolStatus.ps1` | read a pool's members and its framework and project repositories |
| `Test-PoolConfiguration.ps1` | schema-validate `pools.yml` (+ `guests.compatibility.yml`) and enforce the one-pool-per-host invariant |
| `Update-PoolConfigurationSchema.ps1` | migrate the configuration store to `pools.yml` schemaVersion 4 once; a re-run changes nothing |
| `ConvertTo-PoolWorker.ps1` | turn a standalone machine into a worker of an existing lab |
| `Sync-YurunaHostsDashboard.ps1` | push the canonical dashboard assets to the lab's caching proxy |
| `Sync-PrometheusHostMetricFilter.ps1` | push host metrics configuration to the lab's caching proxy |

```
pwsh operate/pool/Test-PoolConfiguration.ps1
pwsh operate/pool/Set-PoolConfiguredState.ps1 -PoolID lab -State paused -ConfigurationGitUrl <writable-url>
```

Full command table, parameters and workflow:
[Pool administration guide](../../docs/pool-admin.md).

<a id="the-pool-control-service-daemon-shells-out-to-these"></a>

## The pool control service shells out to these

The [pool control service](../../framework/runner/extension/pool-control-service/)
uses this CLI for Git operations and YAML validation.
The service uses paths relative to `operate/`.
If you move a script, update these files in `server/internal/`:

- `configuration/configuration.go` starts the PowerShell scripts.
- `httpsrv/diagnostics.go` checks that the scripts in `poolAdminCLIs` exist.
- `configuration/cliargs_test.go` checks the Go arguments against the PowerShell parameters.
  If a script is missing, the test fails.

The daemon is `go build`-ed inside its guest at VM bring-up, so a running
pool control VM keeps the paths it was built with until rebuilt.

## Cross-folder callers

`ConvertTo-PoolWorker.ps1` uses
[`Sync-HostConfiguration.ps1`](../lab/Sync-HostConfiguration.ps1) and
[`Test-RunnerConfig.ps1`](../Test-RunnerConfig.ps1).
It gives the path to `operate/` to the `Test.PoolWorker` functions.
These functions find scripts in `operate/service/` and `operate/lab/`.

## Path base

For scripts in this directory,
`Initialize-YurunaEntryPoint -ScriptRoot $PSScriptRoot -InsideSubfolder`
returns the repository root and the path to `framework/runner/`.
To load a module before this call, use
`Join-Path $PSScriptRoot '../../framework/runner/modules/<name>.psm1'`.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../../README.md)
