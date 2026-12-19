# Configuration and vault files

Run `pwsh operate/Test-RunnerConfig.ps1` from the checkout root to create a missing
`config/current/test.config.yml` from the tracked template. Edit the current
copy to configure the host. On later runs, template reconciliation fills
missing defaults and keeps the values already set.

| Location | Contents |
| --- | --- |
| `config/template/` | Tracked templates for host settings, user mappings, notification transports, and extensions |
| `config/current/` | Active settings, user mappings, lab settings, and setup answers |
| `config/previous/` | Previous versions of configuration documents |
| `vault/template/` | Tracked example credential files |
| `vault/current/` | Active vault and lab credentials |
| `vault/previous/` | Previous versions of vault documents |

Active settings and vault entries use YAML. The Google Artifact Registry
credential at `vault/current/gcp-access-key.json` uses JSON. Its tracked
[example](../vault/template/gcp-access-key.json.template) contains placeholder
values.

Extension code and contracts live under `framework/runner/extension/`. The tracked
`config/template/<area>.config.yml.template` defines the default `active:`
list and framework settings. An optional `config/current/<area>.config.yml`
can override only `active:`. The loader uses the template when that file
is absent.

A lab has two schema-version 3 documents. `config/current/lab.<name>.yml`
records its name, creation time and storage paths.
`vault/current/lab.<name>.vault.yml` holds its share credentials.

Git ignores the current and previous folders, and the host service denies
requests for their files. The folders and files are restricted to the owner.
On Linux and macOS their modes are 0700 and 0600, respectively. On Windows
the current user holds full control.

Each write takes the document's lock. A write that changes or removes an
existing file keeps the exact prior bytes under
`config/previous/<file name>/` or `vault/previous/<file name>/`. Unchanged writes create no version. Each document keeps up to 20
versions. Before replacing a populated setting, the writer reports its
previous and new values and masks any secrets.

```powershell
Import-Module ./framework/automation/Yuruna.Configuration.psm1
Get-YurunaConfigHistory -ID test-config
Restore-YurunaConfigDocument -ID test-config -Version '<version file name>' -Writer 'operator-restore'
```

An explicitly selected test configuration outside the checkout keeps its
history in a sibling directory named `<path>.previous`.

See [test configuration](../docs/test-config.md) for the host settings and
[authentication](../docs/authentication.md) for vault entries and user mappings.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
