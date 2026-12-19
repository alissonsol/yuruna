# Test Modules

Cross-host harness modules. Each is a `.psm1` imported by
[`../../../operate/Start-TestRunner.ps1`](../../../operate/Start-TestRunner.ps1) (and ad-hoc by
[`../../../operate/Debug-TestSequence.ps1`](../../../operate/Debug-TestSequence.ps1) for one-off
sequence runs). Module list and per-module purpose:
[Test harness -- architecture](../../../docs/test-harness.md#module-responsibilities).

This folder also holds the two scripts the outer runner (`Start-TestRunner.ps1`)
spawns per cycle --
[`Invoke-CycleWorker.ps1`](Invoke-CycleWorker.ps1) (the cycle worker,
launched in a fresh `pwsh` so an edit to cycle logic takes effect
without restarting the runner) and
[`Invoke-InnerRunner.ps1`](Invoke-InnerRunner.ps1) (the
inner runner).

Use [`Start-TestRunner.ps1`](../../../operate/Start-TestRunner.ps1) to start a cycle.
Do not start the two internal scripts directly.
If the outer runner is active, the inner runner gives a warning and stops.

For scripts in this directory, `Initialize-YurunaEntryPoint -InsideSubfolder`
sets `TestRoot` to `framework/runner/`.

For attended Ubuntu and macOS scripts, call `Initialize-SudoCache -Reasons`
with a list of operations before the first privileged step. The host contract
uses `Write-YurunaSudoNotice` from
[`Yuruna.Common`](../../automation/Yuruna.Common.psm1) to display the list.
Use `-ShowWhenAuthorized` at a top-level entry point that should explain
the work even when sudo is already authorized. Nested calls stay quiet
while the credential is valid. For a conditional operation, pass `-Reason`
to `Invoke-YurunaSudo` so the box appears only if sudo asks for a password.

**Strict binding.** `../../../operate/Start-TestRunner.ps1`, `Invoke-CycleWorker.ps1`
and `Invoke-InnerRunner.ps1` use `[CmdletBinding()]`.
If a parameter name is incorrect, PowerShell reports a binding error.
It does not put the value in `$args` and run the script with default settings.

The inner runner's argument list is built
from the caller's own bound parameters with
`Test.InnerSpawn\New-InnerRunnerArgumentList` -- by the runner and again by the
cycle worker -- so a parameter the caller accepts and the inner runner does not must
be excluded there: the runner's handoff pair (`-HandoffResume`,
`-HandoffToken`) and the cycle's `-Cycle` and `-CycleGeneration` are. A
new transport parameter follows the same rule;
[`Test.RunnerCycleOptionForwarding.Tests.ps1`](Test.RunnerCycleOptionForwarding.Tests.ps1)
pins the forwarded argv.

## The Pester suites

Most files here are `*.Tests.ps1`, and they are **not** part of a cycle --
nothing in the cycle path references them. Run them beside the harness:

```
pwsh -NoProfile -File ../../tools/Invoke-TestSuite.ps1
pwsh -NoProfile -File ../../tools/Invoke-TestSuite.ps1 -Filter 'Test.Pool*'
```

The runner loads the Pester 6.x line, which the pre-commit test pass requires
on the host as well; [Pester install](../../../docs/install.md#pester-install)
covers it. A bare `Invoke-Pester -Path` loads the newest installed copy and
splits discovery from the run (see below), so run suites through the runner.

Two rules apply to every suite here, both enforced by
[`Test.SuiteHelperAdoption.Tests.ps1`](Test.SuiteHelperAdoption.Tests.ps1):

- **Fixtures live in a `BeforeAll`**, never at file scope. A file-scope
  assignment works under `pwsh -File` and binds as empty under
  `Invoke-Pester -Path`, so the suite passes one way and fails the other.
- **No local `Assert-*`.** Import
  [`Test.Assert.psm1`](Test.Assert.psm1) instead. `Assert-Equal` compares by
  value; use `Assert-StringEqual` when comparing string renderings.

`suite-baseline.json` records the suite set and each suite's test count. The
runner fails when a suite disappears or its count drops -- the two ways coverage
leaks without anything turning red. Re-record it only deliberately.

For the reasoning behind all of this, see
[Test harness -- running the suites](../../../docs/test-harness.md#running-the-suites).

## Sequence engine and cycle planner

The cycle needs no per-guest `.ps1` extensions. The runner walks
`data/work/project/test/test.runner.yml` to derive an ordered execution plan,
and runs every sequence inline through
[`Test.SequenceEngine.psm1`](Test.SequenceEngine.psm1) -- the engine that
implements the YAML `actions` (keystrokes, OCR waits, SSH pushes,
etc.). Action reference and per-host
[Yuruna.Host](../../host) contract notes:
[Actions and host contracts](../../../docs/test-sequences.md).

### Where the work lives

- **Runner definition** -- `data/work/project/test/test.runner.yml`:
  top-level workload sequence names to drive each cycle.
- **Guest prerequisites** -- every sequence's `guestPrerequisites` field
  declares which guest OSes it supports and which prerequisite
  sequences must complete first, keyed by OS:
  ```json
  "guestPrerequisites": { "ubuntu.server.24": ["start.guest.ubuntu.server.24"] }
  ```
  Walking these recursively produces the dependency chain.
- **Sequence files** --
  - Generic per-OS sequences live flat under
    [`../sequences/`](../sequences/) -- e.g.
    `start.guest.<os>.yml`, `workload.guest.<os>.yml`, with SSH variants
    as distinct `<name>.ssh.yml` files.
  - Project-specific sequences live with the project itself, under
    `data/work/project/<...>/test/` (e.g.
    `data/work/project/example/website/test/workload.guest.ubuntu.server.24.k8s.website.yml`).
  - `Resolve-SequencePath` searches the project tree first, then the
    framework; a host-specific `<name>.<hostShort>.yml` wins over the plain file.

### Cycle planner

[`Test.SequencePlanner.psm1`](Test.SequencePlanner.psm1) exposes:

| Function | Purpose |
|---|---|
| `Resolve-CyclePlan` | Reads `data/work/project/test/test.runner.yml` and walks each top-level sequence's dependency chain to produce ordered `(topLevel, guestKey, fullChain)` entries. |
| `Get-CyclePlanGuestList` | Deduplicated guest list in plan order -- used for preflight folder checks and image refresh. |
| `Get-CyclePlanSequencesForGuest` | Merged `startSequences` / `workloadSequences` for a single guest across all matching plan entries (current runner contract: one VM lifecycle per unique guest). |

Sequences whose name starts with `start.` route to the runner's
`Invoke-GuestOSSequence` step; everything else routes to `Invoke-GuestWorkloadSequence`.

## Three loggers, three jobs

Three modules carry "Log" or `Write-*` helpers in their exports. The
names look interchangeable from a distance, but they own three
disjoint responsibilities, and a contributor who adds helpers to the
wrong one introduces silent shadowing. Pick one with this decision
tree:

- **Want every console `Write-*` to also land in the cycle HTML?**
  Use [`framework/automation/Yuruna.Log.psm1`](../../automation/Yuruna.Log.psm1)
  (already loaded via `Initialize-YurunaEntryPointModuleSet`).
- **Need cycle-folder paths, NDJSON event lines, or the per-cycle
  `manifest.json`?** Use [`Test.Log.psm1`](Test.Log.psm1).
- **Writing a one-shot `Test-*` check script that needs a PASS/FAIL
  tally + a 0/1 exit code at the end?** Use [`Test.Output.psm1`](Test.Output.psm1).
- **None of the above?** Don't add a fourth logger -- open an issue and
  describe the gap. The three modules below cover the framework's
  documented logging contract; a new one almost certainly belongs as
  a function inside one of them.

### Niches

| Module | Path | Job | Doesn't do |
|---|---|---|---|
| `Yuruna.Log` | [`framework/automation/Yuruna.Log.psm1`](../../automation/Yuruna.Log.psm1) | **Stream interceptor.** Shadows `Write-Output`, `Write-Error`, `Write-Warning`, `Write-Debug`, `Write-Verbose`, `Write-Information` so every framework call that goes to the operator's console also gets teed into `$global:__YurunaLogFile`. | Doesn't manage file system layout; doesn't tally PASS/FAIL. |
| `Test.Log` | [`Test.Log.psm1`](Test.Log.psm1) | **Cycle-filesystem owner.** Creates `data/log/<cycleFolder>/`, manages per-guest subfolders (`Get-CycleGuestDataFolder`, `Get-CycleScreenDir`), appends to `cycle.events.ndjson` (`Write-CycleNdjsonEvent`), writes `manifest.json` at cycle close (`Write-CycleManifest`). | Doesn't wrap any `Write-*` cmdlet; doesn't print to the console directly. |
| `Test.Output` | [`Test.Output.psm1`](Test.Output.psm1) | **Per-script PASS/FAIL tally.** `Write-Pass` / `Write-Fail` / `Write-InstallerWarning` / `Write-Info` / `Write-Section` increment counters in a script-scope state object; `Write-Summary` prints a banner + final pass/fail count; `Exit-WithSummary` exits 0/1 accordingly. Used by `Test-RunnerConfig.ps1` and `Test.ConfigValidator.psm1`. | Doesn't touch the cycle folder; doesn't shadow standard cmdlets. |

### Drift scenarios this section prevents

- A `Write-Pass` added to `Test.Log` would silently shadow `Test.Output`'s
  `Write-Pass` whenever both modules are imported, and the cycle's
  pass/fail tally would stop incrementing without any error.
- A `Start-Log` added to `Yuruna.Log` would compete with `Test.Log`'s
  `Start-LogFile` and create two cycle folders per cycle.
- A fourth logger ("just a small one") that nobody noticed already
  existed in one of the three above.

If you find an existing function that doesn't fit any of the three
niches, that's the surface this section is protecting against; either
move it into the correct module or update this table.

### Adding a new test

1. Drop a `<phase>.<guest-key>[.<suffix>].yml` sequence under either
   `framework/runner/sequences/` (framework-generic) or
   `data/work/project/<...>/test/` (project-specific).
2. Set `guestPrerequisites` to the guest OS keys and prerequisite sequence
   names. An empty array terminates the chain (used by `start.guest.*`).
3. Reference the new sequence (or anything that depends on it) from
   the `data/work/project/test/test.runner.yml` `sequences` list.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../../../README.md)
