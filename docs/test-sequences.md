<a id="428e4df6-0001"></a>

<a id="sequence-actions-and-host-contracts"></a>

# Actions and host contracts

Use this guide for actions in [framework sequences](../framework/runner/sequences/)
and project sequences in `data/work/project/<...>/test/`.
The [Yuruna.Host](../framework/host) functions supply operations for each host type.

- The `Register-SequenceAction` registry in
  [Test.SequenceHandler.psm1](../framework/runner/modules/Test.SequenceHandler.psm1)
  gives the action names.
- The [sequence schema](../framework/runner/schemas/sequence.schema.yml) gives the
  values of `action` and the fields for each action.
- [actions.yml](../framework/runner/sequences/actions.yml) gives a short description
  of each action. The [actions schema](../framework/runner/schemas/actions.schema.yml)
  gives the structure of that file.
- [Test.SequenceCatalogParity.Tests.ps1](../framework/runner/modules/Test.SequenceCatalogParity.Tests.ps1)
  compares the action names in the registry, the 2 schemas, `actions.yml`
  and the [action reference](#action-reference). If the names differ, the test fails.
- The [phrase library](../framework/runner/sequences/_phrases.yml) gives the
  [step sentences](#step-sentences).

<a id="428e4df6-0002"></a>

## How a sequence step runs

Use a YAML map for each step. Select only one of these keys.

- For an action, set `action` to the action name.
- For a snippet, set `snippet` to a name in `_snippets.yml`.
- For a step sentence, give the sentence in `step`.
  To select the surface for this step, use `on`.
  Without `on`, the loader uses `defaultSurface` for the sequence.
  The default is `screen`.

The loader changes snippets and step sentences into actions.
The cycle log shows the `description` of each action step.
Before the engine calls the handler, it replaces references such as `${var}`.
The values can come from `variables`, the built-in variables
`${vmName}`, `${hostPlatform}` and `${guestKey}`, or extension calls
such as `${ext:area.Method(args)}`.

If the handler returns `$true`, the step passes.
The first failure stops the sequence after the applicable attempts in `retry`.
For a failed action, the `actionVerb` field in `last_failure.json` identifies the action.

A workload authoring session runs the same steps through `Invoke-Sequence`.
At startup the worker loads the planner, engine and host driver once.
[`Test.WorkloadSession`](../framework/runner/modules/Test.WorkloadSession.psm1) calls
them by name so it cannot replace the engine while a session is running.

Before returning a reply or writing a journal entry, failure view or screen
reading, the worker filters secrets learned from variable names, authentication
results and sensitive steps. The worker calls `Enable-SequenceSecretFilter`.
Other callers can set `YURUNA_SECRET_FILTER=1` before the first import of
[`Test.SequenceSecret`](../framework/runner/modules/Test.SequenceSecret.psm1). The filter
is off by default. Separate registries preserve its state and registered values
when the engine reloads the module.

<a id="428e4df6-0003"></a>

### Pause gates and consumable prompts

Two gates can hold a run inside `Invoke-Sequence`: one at `[sequence start]`,
one at each step boundary. Both hold the **runner**. The guest is created and
started before the sequence begins, so it keeps running -- and printing -- for
as long as the hold lasts.

That matters for any step whose pattern is printed once and never reprinted.
Ubuntu Server's `Continue with autoinstall?` is the canonical one: subiquity
asks it a few seconds into boot, does not re-ask on a bare Enter, and goes on
waiting for input behind whatever the console prints next. A hold long enough
for that text to scroll away leaves the resumed step waiting out its budget for
a question it can no longer see -- while the installer waits, still answerable,
on the other side.

Handling, in order of preference:

1. Give the step `blindAfterSeconds` (see `waitForAndEnter`). It answers a
   console that has gone quiet and takes the console moving again as proof the
   answer landed.
2. Where the prompt reprints on any input -- `login:` from agetty does -- nudge
   before the wait instead, as `start.guest.ubuntu.server.24` does for its login
   block. The two recoveries are not interchangeable: one prompt redraws and the
   other does not.
3. Prefer `control.cycle-pause` over `control.step-pause` when nothing needs a
   guest frozen mid-sequence. See
   [control-routes.md](control-routes.md#pause-and-resume-the-flag-file-back-channel).

A hold that ended just before a failing step is recorded on that step's failure
as `causeDetail.pauseBeforeStepSeconds`, so the record says so rather than
reading as a guest that never printed.

<a id="428e4df6-0004"></a>

## Built-in variables

| Name | Value |
|---|---|
| `${vmName}` | Current VM name. Updated mid-sequence by `saveDiskSnapshot` after a successful rename -- see [saveDiskSnapshot](#savedisksnapshot). |
| `${hostPlatform}` | `host.windows.hyper-v` / `host.macos.utm` / `host.ubuntu.kvm`. |
| `${guestKey}` | `guest.<os>` key the sequence is bound to. |

<a id="428e4df6-0005"></a>

### Variable substitution rules

- **Sequence-level `variables`** are evaluated **eagerly in YAML order**
  at sequence start. Each entry can reference any variable declared
  above it plus the built-ins; the resolved value is stored and reused
  on every later `${name}` reference. This is the "stable value across
  multiple steps" path -- when a "New password:" must be typed, then
  re-typed at "Retype:", assign the `${ext:...}` call to a sequence
  variable so both prompts see the same string.
- **Inline `${ext:area.Method(args)}` references in a step's args** are
  **invoked fresh on every reference** (no per-step memoization).
  Inner `${var}` placeholders inside the args are resolved first.
- **Digests of what a guest script downloads** come from the `digest` area
  (`${ext:digest.GetFileSha256(<path>)}`, `GetArchiveSha256(project)`,
  `GetPublishedSha256(<name>)`). Put them in the step's `command:` text so
  they travel the typed channel with the script's own digest, and let the
  guest script compare before it extracts or runs anything. See
  [the digest area](../framework/runner/extension/digest/README.md).
- **Escape `$`** by doubling: `$$` produces a literal `$`. In
  particular `$${foo}` yields the literal `${foo}`
  (no substitution). To embed two literal dollars, write `$$$$`.
- **Planner-cascaded overrides REPLACE same-named sequence variables.**
  A `workload.*.yml` that defines `username: webuser` propagates that
  value into every sequence in its dependency chain, so a baseline
  `start.*.yml` still declaring `username: yuuser26` silently runs with
  `webuser` whenever the workload is the cycle's top-level. Sequence
  YAML stays self-contained -- the local `variables:` block remains the
  standalone-invocation fallback for `Debug-TestSequence.ps1` runs with no
  cascade context.
- **`${hostname}` defaults to the VM name** -- that is what the guest is
  called when nothing pins it (`New-YurunaVM` falls back to
  `-VMName` for cloud-init's `local-hostname`), so a sequence can match
  the shell prompt on `${hostname}` unconditionally; the sequence's own
  `variables:` block or the planner cascade overwrites it when
  declared.

`Expand-Variable` in `framework/runner/modules/Test.SequenceVariable.psm1` supplies the
same substitution rules to the engine and the action handlers. The engine calls the
function by name. Each handler gets a reference to the script block
`${function:Expand-Variable}` through the step context. `Test.Extension` is imported
lazily inside
`Invoke-ExtensionExpression` so the import travels with the function itself
and no top-level import is needed in this module.

<a id="428e4df6-0006"></a>

<a id="new-vm-consumed-variables"></a>

### New-YurunaVM-consumed variables

Five sequence `variables:` are also forwarded to the per-guest `New-GuestVM.ps1`
when it declares the matching parameter (a "declare-or-drop" rule -- a guest
that does not take the parameter ignores it, logged on the Verbose
stream). They cascade top-down like any other variable, so a top-level
sequence sets the value for its whole chain:

| Variable | New-YurunaVM param | Effect | Default when unset |
|---|---|---|---|
| `username` | `-Username` | cloud-init account | per-guest (`yuuser24`) |
| `hostname` | `-Hostname` | cloud-init `local-hostname` | the VM name |
| `memoryStartupBytes` | `-MemoryStartupBytes` | VM RAM | 12 GB (Hyper-V / UTM), 8 GB (KVM) |
| `cores` | `-Cores` | vCPU count before platform caps | `max(4, floor(host/2))` (Hyper-V / UTM), `min(host-1, max(2, floor(host/2)))` (KVM) |
| `exposeVirtualizationExtensions` | `-ExposeVirtualizationExtensions` | nested virtualization (Hyper-V guests only) | `false` |

`memoryStartupBytes` accepts bytes or a value with a binary suffix (`KB`, `MB`, `GB` or
`TB`). For example, `34359738368`, `32768MB` and `32GB` are equal. The function
`ConvertTo-MemoryStartupBytes` in `framework/automation/Yuruna.Common.psm1` converts the
value. The positive integer `cores` cannot exceed the host count. Hyper-V and UTM count
physical cores. KVM counts logical processors.

The Ubuntu Server 24 and 26 builders on all three hosts accept the two settings. On ARM64
Hyper-V, the builders limit setup to two vCPUs for Ubuntu 24 and one for Ubuntu 26. An
override cannot increase these limits. The Ubuntu 26 start sequences restore two vCPUs
before the VM restarts for workloads.

`exposeVirtualizationExtensions: true` exposes virtualization extensions to
the guest so it can run its own hypervisor (a nested host running KVM, a
Windows guest running WSL2). It is consumed by the Hyper-V guest scripts
(`guest.windows.11`, `guest.ubuntu.server.24`, `guest.ubuntu.server.26`);
KVM and UTM guests drop it (nested virtualization is a host-level setting
on KVM and unavailable on UTM). Hyper-V supports it only on AMD64 hosts:
on an ARM64 host a `true` request fails the New-YurunaVM step fast, before any
VM state is created, instead of failing later at VM start with
"this platform does not support nested virtualization". Example:

```yaml
variables:
  memoryStartupBytes: 32GB   # a nested host that runs inner guests
  cores: 8
  exposeVirtualizationExtensions: true
```

<a id="428e4df6-0007"></a>

## Failure artifacts

When a step fails, the engine writes the following under the cycle's
log directory (`$env:YURUNA_LOG_DIR`):

| File | What it carries |
|---|---|
| `last_failure.json` | Schema-v2 record of the failed step (`stepNumber`, `action`, `description`, `vmName`, `guestKey`, `failureClass`, `severity`, `suggestedRecoveries`, `actionVerb`, `context`). The parent runner reads it; `Send-Notification`'s `-EventData` payload is built from it. See [`framework/runner/modules/Test.SequenceEngine.psm1`](../framework/runner/modules/Test.SequenceEngine.psm1) for the writer and [`framework/runner/modules/Test.Notify.psm1`](../framework/runner/modules/Test.Notify.psm1) for the consumer. |
| `failure_screenshot_<VM>.png` | Last VM screenshot at failure time. Present for every failing step that has a host-IO backend. |
| `failure_ocr_<VM>.txt` | Last OCR text. Written by `waitForText` family failures and by a failed `tapOn`, which writes the words it read, one run of adjacent words per line. |

[`Test.SequenceFailureState`](../framework/runner/modules/Test.SequenceFailureState.psm1)
declares each field's default and lifetime together. A sequence start resets
sequence, step and wait fields. Each step attempt, including a nested step,
resets step and wait fields. Each screen wait resets wait fields again so a
later failure cannot inherit an earlier wait's evidence. The pause gate clears
its own field before it runs so the first step can read the hold it recorded.
The engine overwrites process fields before each use.

A failed wait records what it sought. `WaitForTextClosestOnScreen` stays null
unless the timeout path compares the final frame. An empty list means the
comparison ran and found no close match.

The per-cycle `manifest.json` ([`Stop-LogFile`](../framework/runner/modules/Test.Log.psm1)) enumerates every artifact in the cycle folder with `kind`, `sizeBytes`, `sha256`, and `modifiedUtc` -- a single well-known entry point for autonomous remediators.

---

<a id="428e4df6-0008"></a>

## Sequence-level fields

Use `sequenceGuid` to identify the test sequence in the performance log.
If you change the name of the sequence, keep the same `sequenceGuid`.
See the [sequence schema](../framework/runner/schemas/sequence.schema.yml) for its format.

Other keys at this level include `description`, `guestPrerequisites`,
`variables`, `component` and `workload`.
For `keystrokeMechanism`, use `gui` (the default) or `ssh`.
For the [step sentences](#step-sentences), set `defaultSurface` to
`screen` (the default) or `page`. The `on` key selects a surface for one step.

<a id="428e4df6-0009"></a>

### requiresSnapshot

An earlier sequence in the dependency chain (`guestPrerequisites`) makes
the disk snapshot for this sequence. Usually, a `.baseline.yml` file ends
with [`saveDiskSnapshot`](#savedisksnapshot).

| Parameter | Type | Notes |
|---|---|---|
| `id` | string | Required. Use the exact `id` of the last `saveDiskSnapshot` step in the chain. |

The planner calls [`Test-VMDiskSnapshot`](#test-vmdisksnapshot) with the same name for the VM and the snapshot.
The name is `id` unless the runner adds a suffix for a managed snapshot.
If the check fails on all 3 attempts, the planner stops.
This prevents a rebuild that could overwrite a snapshot.

- If the runner can use the snapshot, it skips the prerequisites.
  It uses the saved VM. The first [`loadDiskSnapshot`](#loaddisksnapshot)
  restores the disk.
- If the snapshot is absent, the runner uses the full chain.
  The default VM name is `test-<guestKey>`. The `saveDiskSnapshot`
  step gives the VM the snapshot name. The runner uses the new name
  for the next entries in the chain.

**WARNING:** Before you use a snapshot again, check each variable that
sets data on the disk. Use the values from the sequence that made the
snapshot. The runner skips the steps that set these values when it
uses a saved snapshot. For example, [`passwdPrompt`](#passwdprompt)
can refer to a user that is absent from `/etc/passwd`.

When the runner makes the snapshot, the prerequisites get the values
from `variables` in the top sequence. These values include `username`,
the host name and the values for cloud-init and SSH keys.

If a value on the disk must change, use the managed policy below.
Alternatively, delete the saved VM and its snapshot for a full rebuild.
This removes the saved disk state.

The sequences that make and use the snapshot can specify the same
optional `snapshotPolicy` at the top level.

```yaml
snapshotPolicy:
  maxAgeHours: 2
  rebuildOnMismatch: true
  sourceFiles:
    - framework/guest/shared/*.sh
    - framework/guest/ubuntu.server.26/*.sh
    - framework/host/*/guest.ubuntu.server.26/*.ps1
    - framework/host/*/modules/*UbuntuServer*.ps1
    - framework/host/*/modules/Yuruna.Host.psm1
    - framework/host/modules/Yuruna.UbuntuImage.psm1
    - framework/host/modules/Yuruna.Image.psm1
    - framework/host/vmconfig/ubuntu.server.*
    - framework/host/vmconfig/guest-dhcp.network-config
    - framework/host/macos.utm/guest.ubuntu.server.26/config.plist.template
    - framework/automation/Yuruna.CloudInitTemplate.psm1
    - framework/automation/Yuruna.Common.psm1
    - framework/automation/Yuruna.GitHubSource.psm1
    - framework/automation/Yuruna.GuestSeed.psm1
    - framework/automation/fetch-and-execute.sh
    - framework/automation/yuruna-fetch-context.sh
    - framework/automation/yuruna-retry.sh
    - framework/automation/yuruna-versions.sh
    - framework/automation/yuruna-network.sh
    - framework/automation/yuruna-host-locate.sh
    - framework/runner/modules/Test.Ssh.psm1
    - framework/runner/modules/Test.Config.psm1
    - framework/runner/modules/Test.CachingProxy.psm1
```

The producer's `saveDiskSnapshot` stores a managed marker, checkout revisions
when Git metadata is available, hashes of every matching source file, and the
guest's username, hostname, memory and CPU settings in the existing manifest.
The image-builder and cloud-init hashes identify the image definition and
version pins; they do not attest to the downloaded ISO's bytes. Secrets are
excluded. Every source pattern must match, and paths must remain relative to
the framework checkout. Include the baseline sequence itself and any additional
scripts it invokes in `sourceFiles`. The list has no implicit source defaults:
include shared image/VM builders, seed renderers, guest helpers, and network
configuration as well as release-specific wrappers. The example above shows
shared inputs; each producer and consumer must declare the same complete list
for its own baseline.

The consumer's chain planner and `loadDiskSnapshot` both validate source
identity and age. A matching baseline skips prerequisites; an absent snapshot
runs them. With `rebuildOnMismatch: true`, a stale baseline is stopped and
removed through the host contract before rebuilding. Removal requires a
managed manifest matching the VM name, snapshot ID, hostname and platform.
If the manifest is incorrect or identifies a different host, the runner stops the sequence.
Without `snapshotPolicy`, the rules for snapshots stay the same.

After a new installation, the runner can find a VM and its snapshot without the manifest file.
The runner does not change that VM or its snapshot.
If `rebuildOnMismatch` is not `true`, the runner stops the sequence.

If the initial manifest file is missing and `rebuildOnMismatch` is `true`, the runner saves a random suffix in `data/runtime/snapshots/<ID>.suffix`.
The sequence that saves this snapshot must also have a `snapshotPolicy`.
Before the rebuild, the runner does a check of the VM names `<ID>-<suffix>` and `<ID>-<suffix>.previous`.
If a VM has one of these names or the VM state is unknown, the runner stops the sequence.
If no VM has one of these names, the runner runs the full chain.
The runner uses `<ID>-<suffix>` for the new VM and snapshot in this cycle and subsequent cycles.

The new VM gets the same host name, but its MAC address comes from `<ID>-<suffix>`.
Thus the new VM and the initial VM have different addresses.
See [deterministic guest MAC addresses](network.md#4220a755-000a).

For a warm cycle, put the guest sequence in `test.runner.yml`.
Use only one top-level sequence for that guest.
Set `requiresSnapshot.id` and `snapshotPolicy` in the sequence.
Do not use a VM name that starts with a prefix from `vmStart.cleanupVMNamePrefixes` or `vmStart.testVMNamePrefix`.
The runner deletes VMs with these prefixes.

The runner does a check of the snapshot before it starts the guest.
If the snapshot passes the check, the runner runs only the selected sequence.
The runner stops the VM and keeps the snapshot for the next cycle.

The initial check can show that the runner can use a snapshot.
When `loadDiskSnapshot` starts, the same snapshot can be expired.
If this occurs at step 1 and `rebuildOnMismatch` is `true`, the runner does the ownership check again before removal.
The runner can do one rebuild for each guest in a cycle.
This limit includes a rebuild after a boot failure.
If the snapshot is expired after step 1, the runner stops the sequence.

During recovery, the runner can start the selected sequence again at step 1 if this step restores the managed snapshot.
The same time limit and rebuild limit apply.
Before the restore, the runner saves the first failure record in `failure-before-restore.json` in the guest folder.

For example, the website test for Ubuntu Server 26.04 uses a snapshot for up to 2 hours.
To change the limit, set `snapshotPolicy.maxAgeHours` in the sequences that save and restore the snapshot.
The time starts when the runner saves the snapshot.
The Windows 11 test in the same plan starts with a new VM in each cycle.

The same snapshot checks apply to `InvokeTestSequence` in an orchestration sequence and to `Debug-TestSequence.ps1`.

---

<a id="428e4df6-000a"></a>

<a id="snippets-reusable-step-lists"></a>

## Snippets

A **snippet** is a named, reusable list of steps spliced into a sequence
wherever a `snippet:` step appears -- so a common preamble lives in one
place instead of being copied across every sequence. The classic case is
the cold-agetty login prime (see [`firstLoginPrime`](#firstloginprime)
below), shared by the Linux `workload.guest.*` gui sequences.

Reference one with a step whose only key is `snippet:` (it has no
`action:`). It works at the top level **and inside `retry.steps`**:

```yaml
component:
  - action: retry
    maxAttempts: 2
    steps:
      - snippet: firstLoginPrime        # spliced out to the 3 primed steps
      - action: passwdPrompt
        pattern: "login:"
        text: "${username}"
```

<a id="428e4df6-000b"></a>

### Where snippets live

Put each snippet in `_snippets.yml` in the directory for the sequences.
The library maps each snippet name to a list of steps.

- **Framework:** `framework/runner/sequences/_snippets.yml`
- **Project:** `data/work/project/<...>/test/_snippets.yml` (any example's test tree)

```yaml
# framework/runner/sequences/_snippets.yml
firstLoginPrime:
  - action: pressKey
    name: Enter
  - action: waitForSeconds
    seconds: 2
  - action: waitForText
    pattern: "login:"
    description: "OCR: login:"
```

Schema: [`framework/runner/schemas/snippets.schema.yml`](../framework/runner/schemas/snippets.schema.yml).

<a id="428e4df6-000c"></a>

### Resolution and rules

- **Project overrides framework.** A snippet name defined in a project
  `_snippets.yml` wins over the same name in the framework library --
  mirroring how a project sequence overrides a framework sequence of the
  same name. Defining the same name in **two project** libraries is a
  fatal ambiguity (the cycle aborts before any guest runs).
- **Variables resolve in the consumer's scope.** A snippet may use
  `${username}` and other tokens; they expand against the sequence that
  references the snippet, at execute time. Snippets are parameter-free.
- **Snippets may reference snippets.** Nesting is expanded recursively;
  a reference cycle is a fatal error.
- **Each use gets its own copy.** `Expand-StepList` copies the steps and
  expands snippets and sentences inside both `retry.steps` and
  `stepsAfterVMRestart`. All nested sentences share the enclosing sequence's
  default surface and phrase library, which loads once on first use. The
  resolver tracks active snippet names to detect cycles, bounds nesting depth
  and includes the step path in form errors, such as `workload[3].steps[1]`.
- **Expansion is invisible downstream.** Splicing happens at file-read
  time, so step windows (`-StartStep`/`-StopStep`), perf step rows, and
  the executor all see the already-expanded steps -- identical to writing
  the steps inline.
- An **unknown snippet name** is a fatal error listing the available
  names, so a typo fails fast instead of silently dropping steps.

Every sequence in the framework and the project tree is read (and thus
snippet-expanded) by [`Test-RunnerConfig.ps1`](../operate/Test-RunnerConfig.ps1), so a
broken or missing snippet reference is caught before a cycle starts.

<a id="428e4df6-000d"></a>

#### firstLoginPrime

The bundled gui snippet. Wakes a freshly rebooted agetty before a
username is typed: the first keystroke into a cold `login:` prompt is
swallowed while the tty input layer drains, so on KVM (one
key RPC per char, no lead-in) the leading character of the
username is lost. Pressing Enter (a harmless empty submit at a `login:`
prompt) and pausing lets the prompt settle before the
[`passwdPrompt`](#passwdprompt) types the username.

---

<a id="428e4df6-003c"></a>

## Step sentences

A **step sentence** is a step written as a sentence from a fixed vocabulary
instead of an `action:` map. When the sequence file is read, each sentence is
replaced by the action steps it stands for -- at the moment snippets are
spliced -- so the engine, the capability gate, step windows and the status
page all see ordinary steps. Nothing interprets a sentence at run time: it
matches exactly one phrase of the vocabulary, or the file fails to load.

```yaml
component:
  - snippet: firstLoginPrime
  - step: "login ${username} with password ${ext:authentication.GetPassword(${username})}"
    timeoutSeconds: 600
workload:
  - step: "type 'systemctl is-active ssh' and press Enter"
  - step: "wait for text active"
  - action: saveSystemDiagnostic      # action steps and sentences mix freely
    id: example
```

<a id="428e4df6-003d"></a>

<a id="writing-a-sentence-step"></a>

### Writing a step sentence

| Key | Type | Notes |
|---|---|---|
| `step` | string | Required. The sentence, written as a quoted YAML string. |
| `on` | string | The surface the sentence acts on: `screen` or `page`. Default: the sequence's `defaultSurface`, else `screen`. The vocabulary table names the surfaces each sentence has. |
| `timeoutSeconds` | integer | 1 or more. Set on every generated step whose action takes `timeoutSeconds`; it bounds each of those steps, not the sentence as a whole. A sentence none of whose steps takes it fails to load. |
| `description` | string | Label for the cycle log and the status page, in place of the generated one. A sentence that becomes several steps adds ` (1/2)`, ` (2/2)` to it. |
| `descriptionLocalized` | map | Localized labels, as on an action step. Needs `description`. |

A step sentence accepts no other key. It is written wherever an action step
is in a guest sequence (a file with `guestPrerequisites:`): in `component` and
`workload`, under `steps` and `stepsAfterVMRestart` of a `retry`, and in a
snippet such a sequence uses. An orchestration sequence takes none.

- **Words.** The fixed words of a sentence match without regard to case or
  extra spaces. Sentences are English only: they are source text, like action
  names. What an operator reads is the description, which localizes through
  `descriptionLocalized`.
- **Values.** A value (`<label>` in the table below) is one bare word, a
  string in single or double quotes, or a `${...}` reference taken whole; a
  value that holds a space needs quotes. Inside a quoted string, write the
  quote twice to mean it: `'it''s ready'`. `$$` stands for a literal `$`, as
  in any step field. A backslash is an ordinary character in a sentence, but
  a double-quoted YAML string reads its own escapes first: write `\\` there
  for one backslash. A sentence is at most 2000 characters.
- **Secrets.** A value in a secret position (`<password:secret>`,
  `<text:secret>`) belongs in the file as a reference such as
  `${ext:authentication.GetPassword(${username})}`. The generated step is
  `sensitive`, so `inputText`, `typeTextAndPressEnter`, `passwdPrompt`, `webFill`
  and `webExpect` keep the typed text out of the logs, and the label shows
  `***` in its place. A literal there is accepted and masked in labels, but
  it is then stored in the sequence file.
- **Labels.** Without a `description`, the label is the sentence with its
  words separated by one space and each secret value and each `${ext:...}`
  expression shown as `***`. A sentence that becomes several steps numbers
  them: `login ${username} with password *** (1/2)`. Each generated step also
  carries `fromStep`, the masked sentence; handlers ignore it.
- **Step numbers.** `-StartStep` and `-StopStep` count the generated steps, as
  they do for snippets: `login` occupies two positions.
- **Errors.** Every error is raised when the file is read, so
  [`Test-RunnerConfig.ps1`](../operate/Test-RunnerConfig.ps1) reports it before a cycle
  starts. A sentence that matches no phrase names the file and the step's
  position (for example `workload[3]`), shows the sentence with each word
  that is not in the vocabulary as `***`, and lists the three nearest
  sentences. A sentence whose phrase has no steps for the chosen surface
  names the surfaces it has. A value that is not a whole number for
  `<n:int>`, or not a key name for `<key:key>`, fails with the accepted
  values.

<a id="428e4df6-003e"></a>

### Starter vocabulary

| Sentence | Surface | Becomes |
|---|---|---|
| `login <user> with password <password:secret>` | screen | two `passwdPrompt` steps: `login:`, then `Password:` |
| `wait for text <text>` | screen | `waitForText` with `noSegmentMatch: true` |
| `expect text <text>` | screen, page | `waitForText` with `noSegmentMatch: true`, `webExpect` |
| `type <text>` | screen | `inputText` |
| `type <text> and press Enter` | screen | `typeTextAndPressEnter` |
| `type secret <text:secret> and press Enter` | screen | `typeTextAndPressEnter`, sensitive |
| `press <key:key>` | screen, page | `pressKey`, `webPress` |
| `wait <n:int> seconds` | screen, page | `waitForSeconds` |
| `click button <label>` | screen, page | `tapOn` with `match: word`, `webClick` role button |
| `click <label>` | screen | `tapOn` |
| `click link <label>` | page | `webClick` role link |
| `open page <url>` | page | `webOpen` |
| `fill <field> with <text>` | page | `webFill` role textbox |
| `fill <field> with secret <text:secret>` | page | `webFill` role textbox, sensitive |
| `select <option> in <field>` | page | `webSelect` role combobox |
| `check <label>` | page | `webClick` role checkbox, `checked: true` |
| `uncheck <label>` | page | `webClick` role checkbox, `checked: false` |
| `expect no text <text>` | page | `webExpect` with `gone` |
| `expect heading <text>` | page | `webExpect` role heading |

- `login` waits for `login:`, types the user, waits for `Password:` and types
  the password. It neither wakes a console nor waits for the shell: after a
  reboot put `snippet: firstLoginPrime` before it, and a wait for the prompt
  after it.
- `press` takes the key names of [`pressKey`](#presskey), without quotes;
  `wait <n:int> seconds` takes a whole number from 0 to 999999999, without
  quotes. Neither takes a `${...}` reference.
- `wait for text` and `expect text` read the screen as
  [`waitForText`](#waitfortext) does with `noSegmentMatch`: the quoted words
  must be read on one line, with the usual tolerance for confused and dropped
  characters. To match words that stand on different lines, write the
  `waitForText` action. OCR matching drops spaces and the characters `-`,
  `[`, `]`, `$`, `~`, `"` and the backtick, so a text made only of those,
  such as a bare `$` prompt, never matches.
- **A click on the screen acts on a word.** OCR cannot tell a button from a
  label, so `click button Next` clicks the word `Next` wherever it is read. It
  requires the whole word (`Next` does not match `Nextcloud`) and fails when
  the word is read twice. `click <label>` accepts the label inside a longer
  word and clicks the first match. For `nth`, an offset, or a double or right
  click, write the [`tapOn`](#tapon) action. Hosts that can click are listed
  under [backends](host-io.md#backends-today).
- **On a page a sentence names a role.** `click button Next` with `on: page`
  clicks the one element whose role is button and whose accessible name is
  `Next`; a link or a paragraph that reads `Next` is not a candidate. Names
  compare whole, without case. Two matches fail the step and list both: write
  the [`webClick`](#webclick) action with `nth`. Other roles than the ones in
  the table take the action form as well.
- A page step drives a browser inside the guest through SSH. A sequence
  installs the browser once with `sshFetchAndExecute` of
  `framework/guest/shared/ubuntu.browser.sh` and needs working SSH before the first
  page step. See [Page steps](#page-steps).
- On a page, `expect text` and `expect no text` read the rendered text of
  the page as [`webExpect`](#webexpect) does: anywhere on the page, without
  case, and not inside field values.
- No sentence closes a page: it ends with its sequence. To close it earlier,
  write the [`webClose`](#webclose) action.

<a id="428e4df6-003f"></a>

### Phrase libraries

The framework uses the phrase library
[framework/runner/sequences/_phrases.yml](../framework/runner/sequences/_phrases.yml).
To add a phrase library to a project, put `_phrases.yml` in the directory for the test sequences.
Use the `phrases` key for the map of phrase names to their definitions.

```yaml
# data/work/project/<...>/test/_phrases.yml
phrases:
  open-orders:
    sentence: "open the orders list for <customer>"
    screen:
      - action: typeTextAndPressEnter
        text: "orders --customer <customer>"
      - action: waitForText
        pattern: "Orders for <customer>"
```

- A phrase has an id (its key: lower-case words joined by `-`), one
  `sentence`, and one step list for each surface it supports (`screen`,
  `page`). A sentence is fixed words (a letter, then letters, digits or `-`)
  and values, separated by single spaces, starting with a word, at most 12
  in all. A value is written `<name>` for text, `<name:secret>` for a value
  that is never shown, `<name:int>` for a whole number and `<name:key>` for a
  [`pressKey`](#presskey) key name; the angle brackets keep it apart from
  `${variable}` references.
- A template step uses a registered action, with the fields
  that action requires. It holds none of `step`, `snippet`, `description`,
  `descriptionLocalized` and `fromStep`. Each surface's steps use every value
  of the sentence and no other. A field of a template step holds no text of
  the form `<word>` other than a value of the sentence, and a secret value
  fills only a `text` or `command` field.
- **A project adds sentences and never redefines one.** A phrase whose id is
  already defined, or whose sentence could match the same text as a phrase
  already loaded, fails the load. Two sentences collide when they have as
  many parts and no position holds two different fixed words. A sentence
  therefore means the same thing in every project. This differs from
  snippets, where a project name overrides a framework name.
- The framework's library loads first; the project libraries and the
  library in the sequence's own folder follow, sorted together by path in
  ordinal order, so the order is the same on every file system. A sequence
  read from outside a framework checkout, such as a project working tree
  beside it, uses the library of the framework that reads it.
- Every `_phrases.yml` is checked by [`Test-RunnerConfig.ps1`](../operate/Test-RunnerConfig.ps1),
  also when no sequence uses it.

Schema: [`framework/runner/schemas/phrases.schema.yml`](../framework/runner/schemas/phrases.schema.yml).

---

<a id="428e4df6-000e"></a>

## Action reference

<a id="428e4df6-000f"></a>

<a id="break"></a>

### breakpoint

Use `breakpoint` to pause a sequence at a step boundary. Inspect the live
guest before continuing, or restore a snapshot to repeat the last few steps.

The action writes `.yuruna-break-<NNN>.lock` under the per-guest
`cycleGuestDataFolder` and busy-waits for one of two resume signals.

By default either resume signal continues at the next step **in place**,
without restoring a snapshot or restarting the VM. The `id` field is a label only (shown in the marker file
and the status UI); it does NOT trigger a restore, even when it matches
a real snapshot name such as the workload's `requiresSnapshot` /
[`loadDiskSnapshot`](#loaddisksnapshot) `id`.

- **Manual** -- operator deletes the marker file. Always resumes in
  place. The VM stays as it was when the breakpoint fired, so the
  operator's mid-pause edits carry forward. Use it to inspect or fix
  the live guest before continuing.
- **UI Continue** -- operator clicks the **Continue** button on
  the status page (`http://localhost:8080/status/`) for the running
  guest's card. The button POSTs to `/control/break-continue`; the
  action consumes the flag and resumes. By default this also resumes in
  place; only when the step set `restoreOnContinue: true` (and `id`
  names an existing snapshot) does it call
  [`Restore-VMDiskSnapshot`](#restore-vmdisksnapshot) with `breakpoint.id`
  then [`Start-YurunaVM`](#yurunahost-contract) (snapshot restore always
  leaves the VM stopped) before resuming.

<a id="428e4df6-0010"></a>

#### restoreOnContinue (opt-in rewind)

Set `restoreOnContinue: true` on a `breakpoint` to rewind the disk to
`breakpoint.id` and restart the VM on UI Continue -- the
**resume-from-known-good-state** case, where you iterate on the steps
after a disk-only snapshot (pair it with a prior
[`saveDiskSnapshot`](#savedisksnapshot) `-ID <same>`). Marker-delete
always resumes in place regardless of this flag.

The Continue button is driven by `/runtime/break-active.json`, a sidecar
the action writes on entry and removes on exit. Not a failure -- the
step succeeds either way. `YURUNA_BREAK_DISABLED=1` turns the action
into a no-op for unattended runs.

A breakpoint always has a bound: the step's `timeoutSeconds`, else
`YURUNA_BREAK_MAX_SECONDS`, else `cycle.stepTimeoutSeconds` (2700 s
without one). At the bound the breakpoint ends with its timeout warning and the
sequence carries on, instead of outliving the step watchdog and having the
whole cycle killed. While it holds, the breakpoint moves the step heartbeat
every 10 seconds.

<a id="428e4df6-0011"></a>

#### Programmatic Continue (matches the UI button)

The UI button has a one-to-one programmatic equivalent -- useful for CI
hooks, scripted iteration loops, or remote-debug sessions with no
browser handy. All three paths produce the same on-disk state
(`<runtimeDir>/control.break-continue` exists), which the running
sequence's `breakpoint` handler polls for:

```
# HTTP (mirrors the UI button exactly; refuses with 409 when no breakpoint
# is active, so a stray POST cannot arm the NEXT breakpoint).
curl -fsS -X POST -H 'X-Yuruna: 1' http://localhost:8080/control/break-continue

# Direct flag-file write (no host service required; useful on a
# headless host or when the dashboard isn't running).
#   pwsh: Set-Content -Path "$env:YURUNA_RUNTIME_DIR/control.break-continue" -Value (Get-Date -Format o)
#   bash: date -u +%FT%TZ > "$YURUNA_RUNTIME_DIR/control.break-continue"

# Marker-delete (always resumes in place; see "Manual" above).
rm "$(cat <cycleGuestDataFolder>/.yuruna-break-NNN.lock | grep marker | ...)"
```

The HTTP and direct-write paths are indistinguishable from the UI
Continue button to the sequence, so they honor `restoreOnContinue` the
same way: in place by default, snapshot-restore + `Start-YurunaVM` only when
the step opted in.

Login after a snapshot-restore is **the sequence author's
responsibility** -- the guest boots fresh from the snapshot disk and
sits at the login prompt, so place
[`passwdPrompt`](#passwdprompt) / [`sshWaitReady`](#sshwaitready) /
similar steps after the breakpoint.

| Parameter | Type | Notes |
|---|---|---|
| `reason` | string | Optional. Written into the marker file so the operator knows why the sequence stopped. |
| `id` | string | Optional. Label shown in the marker file and the status UI. Restores only when `restoreOnContinue` is set; then it must name a snapshot, typically from a `saveDiskSnapshot` step earlier in the same sequence. |
| `restoreOnContinue` | boolean | Optional, default `false`. When true AND `id` names an existing snapshot, UI Continue rewinds the disk and restarts the VM before resuming. |

> **On "resume from step N" generally.** Yuruna does not expose a
> `--resume-from N` flag on the runner: mid-sequence resumption is only
> safe when the author has guaranteed the precondition state for step N,
> and Yuruna can't infer that from the YAML. A `breakpoint` (optionally paired with a
> [`saveDiskSnapshot`](#savedisksnapshot)) is the author's explicit
> assertion that "resumption here is well-defined", which is also what
> snapshot-restore + Start-YurunaVM materializes at runtime. For ad-hoc dev
> iteration on a specific step, [`Debug-TestSequence.ps1`](../operate/Debug-TestSequence.ps1)
> takes `-StartStep` / `-StopStep` and indexes into the concatenated
> dependency chain.

<a id="428e4df6-0012"></a>

### callExtension

Side-effecting call into the active extension for a given area (the
write counterpart to `${ext:...}` substitution, which must be
side-effect-free).

| Parameter | Type | Notes |
|---|---|---|
| `method` | string | `'area.Method'`; the `area` selects which extension family loads. |
| `args` | object | Named parameters forwarded to the extension method; string values support `${var}` and `${ext:...}` substitution. |

<a id="428e4df6-0013"></a>

### fetchAndExecute

Type a command + Enter, then wait for `waitPattern` to appear on screen
(OCR poll, `freshMatch` semantics).

| Parameter | Type | Notes |
|---|---|---|
| `text` | string | Command to type. |
| `charDelayMs` | number | Default `vmCommunication.delayBetweenCharactersMs` (`10` ms). |
| `delaySeconds` | number | Drain pause before Enter; default `2` for the final input and `0` for intermediate verified staging lines, except on `host.macos.utm`, where intermediate lines keep `2`. An explicit value applies to every line. |
| `waitPattern` | string | Required completion marker. |
| `noSegmentMatch` | boolean | Default `false`. Require the completion pattern within one line and a bounded character span, preserving OCR character tolerance. |
| `timeoutSeconds` | number | Default `vmCommunication.timeoutSeconds`. |
| `pollSeconds` | number | Default `vmCommunication.pollSeconds`. |

<a id="428e4df6-0014"></a>

### The fetchAndExecute typing length budget

`fetchAndExecute` does not pipe its command anywhere -- it TYPES it into the
guest console, one key event per character, and the whole line has to land
intact. Long lines have been observed to corrupt mid-send on `host.macos.utm`
(RFB -> QEMU -> guest): characters are silently dropped, and then a key is left
held down that the guest kernel auto-repeats at the console default of
~30 chars/sec, filling the screen until the VM is rebuilt. A 557-character send
has been lost repeatedly, degrading around character ~416, while the 370- and
410-character sends in the same sequence were unaffected.

On GUI hosts, a complete `fetchAndExecute` command longer than 400
characters uses verified staging. The harness types quoted chunks of
at most 240 characters into an open Bash subshell, then types a verification
line below 400 characters. Bash waits for the closing line before executing
the group. The complete command must match its host-computed SHA-256 before
evaluation; a missing or changed chunk produces the ordinary failure marker.
Each chunk assignment ends with a semicolon, counted in the input budget.
A lost Enter between chunks, including before the verification line, therefore
cannot join an assignment to the next shell command. Duplicate inter-line
Enters are harmless; the final Enter is still needed to submit the group.
The temporary variable stays inside the subshell, and the payload's exit status
is preserved. Both VNC and the CGEvent fallback receive literal continuation
lines, without the fallback's per-command shell rewrite.

Staging preserves both file digests, the required-verification flag, the pinned
fallback source, full invocation IDs and profiling. It uses GUI input throughout
after a small optional capability check. When an existing SSH key, proven guest
address and login user are available, a read-only probe asks the seeded `yfe`
launcher whether it supports compact envelopes. It spends at most one second
on SSH, with another second reserved for local prerequisites, and performs no
IP discovery or key creation. The answer is checked on every fetch so restoring
an older VM snapshot cannot inherit a cached capability. An absent connection,
old launcher, failed probe or unexpected answer retains the original GUI input
before anything is typed; the first fetch on a fresh VM can therefore use the
original form.

For nonsensitive steps, the execution evidence manifest records the selected
input format and the capability probe's reason and duration. Legacy staging
also retains a console image and OCR sidecar after each of the first 16 input
lines, the final verification line, and any failed send. These copies live
beside the execution evidence and survive rolling screenshot-history cleanup.
Each line's record includes its planned character count and SHA-256, dispatch
timestamps and result, and the retained frame's path and hash. Input dispatch and VNC
connection events, plus the payload state observed on failure, complete the
transfer record. Dispatch events identify the backend that accepted a send;
they do not acknowledge delivery inside the guest. Console
images show what the guest displayed; planned line digests describe what the
host intended to send and do not prove guest receipt. Missing diagnostic
captures do not fail a step, and legacy diagnostics do not resend input.

On a supported guest, the harness compresses the unchanged context and original
command together, using raw byte lengths inside the envelope to avoid nested
base64 expansion. The launcher caps decompression at 65,536 bytes, checks the
full envelope SHA-256 and gzip footer, and then applies the existing context
byte count, full digest, field allowlist, one-use consumption and command binding.
This replaces repeated typed shell syntax with a short verification call. The
compact form is selected only when it uses fewer input characters and no more
physical lines. Once typing starts, a failed send or execution is never replayed
through the original form.

The original context transport uses gzip when that reduces
input length; the existing launcher verifies the decompressed byte count and
full SHA-256 before consuming the context. A failed decoder or decompressor
aborts preparation even when it emitted all expected bytes before reporting an
error; pipeline options stay isolated from the payload. SSH retains its original transport.
Short commands retain one send. The completion
and failure OCR checks continue after the final input. The verification line encodes its failure marker
so the echoed command cannot itself trigger the fuzzy failure matcher.
The existing 20-second shell-rejection window also recognizes Bash syntax
errors, which can occur before the verification code or payload starts and
therefore cannot emit the wrapper's failure marker.

**Authors: the budget includes the YAML `text:`, metadata and shell quoting.**
The complete invocation includes the integrity envelope, observation IDs,
shell wrapper, and assignment terminators. Each send retains character pacing
and an 800-millisecond drain. Intermediate staging lines only assemble data in
an open subshell, so on most backends their default additional drain pause is
zero. UTM is the exception: it delivers each line through its own AppleScript
call, and the staged subshell has stalled when lines followed each other with no
settle, so UTM keeps the two-second default on intermediate lines. The final
verification and launch line keeps the two-second default everywhere. An
explicit `delaySeconds`, including zero, applies to every input line. Keep substantive
work inside the fetched script to limit typing overhead.

<a id="428e4df6-0015"></a>

### inputText

Type a text string.

| Parameter | Type | Notes |
|---|---|---|
| `text` | string | |
| `sensitive` | boolean | Masks output in logs. |
| `charDelayMs` | number | Default `vmCommunication.delayBetweenCharactersMs` (`10` ms). Hyper-V uses `Msvm_Keyboard.TypeScancodes`. |

<a id="428e4df6-0016"></a>

<a id="inputtextandenter"></a>

### typeTextAndPressEnter

Type the text, wait for the configured delay and press Enter.

| Parameter | Type | Notes |
|---|---|---|
| `text` | string | |
| `sensitive` | boolean | |
| `charDelayMs` | number | Default `vmCommunication.delayBetweenCharactersMs` (`10` ms). |
| `delaySeconds` | number | Default `2`. |
| `skipIfStopped` | boolean | The default is `false`. With `true`, the runner does not send the text if the VM state is `stopped`. With this setting, the runner waits up to 3 seconds for `stopped` after an input error. Only this state lets the runner continue after the error. |
| `acknowledgeWithinSeconds` | nonnegative integer | Optional. After Enter, capture console frames until the screen differs from the frame taken before typing. The host reports keystrokes as delivered even when the guest has stopped servicing its keyboard. An unchanged console within this window fails the step as `input_lost` and records the guest as silent. `0` (default) skips the check. |

<a id="428e4df6-0017"></a>

### loadDiskSnapshot

Revert the VM to a previously saved disk-only snapshot via the
[`Restore-VMDiskSnapshot`](#restore-vmdisksnapshot) contract, then start
the VM so the next step interacts with a live guest. The host driver
stops the VM first if running, restores the disk, and the sequence
engine then calls [`Start-YurunaVM`](#other-contract-surface) (Hyper-V / KVM / UTM all
implement the contract). No RAM state is restored -- guest boots fresh
from the snapshot disk, so re-DHCP and SSH re-handshake are expected
(gate downstream consumers on `sshWaitReady`, and on-screen consumers
on `waitForText` for the login prompt).

| Parameter | Type | Notes |
|---|---|---|
| `id` | string | Required. Snapshot name previously written by `saveDiskSnapshot`. |

<a id="428e4df6-0018"></a>

### networkRelease

Release the guest DHCP lease and network resources at the end of a
sequence so the address returns to the pool instead of lingering until
lease expiry (keeps a churning fleet from exhausting a shared LAN's DHCP
pool). In GUI mode types `bash /usr/local/lib/yuruna/yuruna-network.sh
release` on the guest console for Ubuntu / Amazon Linux guests;
Windows.11 is a no-op reminder (TODO). Uses the `Send-VMText` and
`Send-VMKey` host I/O contracts.

| Parameter | Type | Notes |
|---|---|---|
| `text` | string | Optional override of the typed command. Default `bash /usr/local/lib/yuruna/yuruna-network.sh release` (Ubuntu / Amazon only). |
| `charDelayMs` | number | Per-character delay; default `vmCommunication.delayBetweenCharactersMs` (`10` ms). |

<a id="428e4df6-0019"></a>

### passwdPrompt

Like `waitForAndEnter`, but `text` is always treated as sensitive -- for
PAM prompts (`Current password:`, `Retype new password:`) whose
non-newline-terminated lines get overwritten on the framebuffer by late
console messages. Parameters are the same as
`waitForAndEnter`, minus the explicit `sensitive` flag.

`noSegmentMatch` defaults to `true` for this action, including username
prompts. A match must fit within one OCR line and a bounded character span;
character confusion and dropped characters remain tolerated. Installer text
containing an account name and `/etc/login.defs` must not count as a login
prompt and trigger input before installation finishes. An explicit `false`
restores segment matching for a caller that requires reordered OCR text.

A PAM rotation prompt is also the standard case for `sinceStepStart`. The
banner announcing that the password must be changed carries the words of
the prompt that follows it, so a wait allowed to read the whole frame
matches the banner and types the secret into a tty PAM has not yet
switched to no-echo: the password echoes in the clear and the retype can
no longer match.

<a id="428e4df6-001a"></a>

### recoverFromSnapshot

Declarative auto-recovery primitive. Place AFTER a step whose failure
should trigger a restore-from-snapshot. The Handler is a no-op when
the prior step succeeded; on prior-step failure, it validates the
snapshot exists (and matches the
[snapshot manifest](definition.md#snapshot-manifest-sidecars), if one
was written), runs [`Restore-VMDiskSnapshot`](#restore-vmdisksnapshot),
then `Start-YurunaVM`, and clears the engine's `LastFailed*` markers so the
sequence continues with a clean guest.

| Parameter | Type | Notes |
|---|---|---|
| `id` | string | Required. Snapshot name previously written by `saveDiskSnapshot`. |

Missing snapshot is a hard refuse (emits `snapshot_missing` event).
Manifest mismatch is a hard refuse (`snapshot_manifest_mismatch`);
missing manifest is warn-only (`snapshot_manifest_missing`, legacy
snapshots). On any restore failure the step returns failure and
downstream steps see the prior-failure markers untouched.

<a id="428e4df6-001b"></a>

### pressKey

Send a single keystroke. Supported names: `Enter`, `Tab`, `Space`,
`Escape`, `Up`, `Down`, `Left`, `Right`, `F1`-`F12`.

| Parameter | Type | Notes |
|---|---|---|
| `name` | string | |

<a id="428e4df6-001c"></a>

### retry

Failure-recovery wrapper around a block of inner steps. Re-runs the
block from its first inner step on any failure, up to `maxAttempts`.
The block succeeds when one attempt completes every inner step; if all
attempts fail, the deepest inner-failure label is wrapped with
`retry exhausted (N attempts)` in `last_failure.json`. `retry` blocks
may nest. An attempt whose failed send the host can never make -- text with a
character the input path has no key for, a key name no map defines -- ends the
block at once with the reason `deterministic-input-fault`, since every later
attempt would fail the same way; the inner class is `plan_invalid`. An attempt
whose click may have reached the guest ends the block with the reason
`uncertain-click-delivery`, because another attempt could click twice.

| Parameter | Type | Notes |
|---|---|---|
| `maxAttempts` | integer | Default `3`, must be `>= 1`. |
| `steps` | array | Step objects, recursive (same shape as a top-level `steps:`). |
| `restartVMBeforeRetry` | string | Optional. `coldPowerCycle` cold-restarts a guest after a safe login-wait timeout, or an untyped password wait ended by a display stall, on Windows Hyper-V (AMD64 or ARM64), Ubuntu KVM, and macOS UTM. Another attempt must remain. `arm64HyperVColdPowerCycle` retains its native ARM64 Hyper-V restriction for existing sequences. `arm64HyperVInstallerBoot` provides the separately gated initial-installer recovery described below. |
| `stepsAfterVMRestart` | array | Optional recursive steps run only after that cold restart succeeds. Use this to restore or settle boot state (for example, re-answering an installer confirmation or waiting for an installed guest's console) before the next attempt. |

The portable cold-restart mode accepts the bounded first-login flow used by
the Ubuntu startup sequences: console redraw keys and a login wait, optionally
followed by the five prompts for the username, login password, current
password, new password, and confirming entry. A password prompt restarts only
when its wait ended on a proven display stall before that prompt typed
anything. An ordinary password timeout, a matched `failurePatterns` entry, a
console flood, or an input-phase failure never restarts the flow. The retry
ends at the confirming entry: shell confirmation, password persistence, and
provisioning stay outside it, so no later failure replays a committed password.

If the wait still ends on a proven display stall after its permitted recovery,
the failure class is `guest_display_stalled`. Its remediation points to the
display-driver reports and the saved console evidence. An ordinary prompt
timeout remains `ocr_timeout`; the display class adds no unattended retry or
password replay.

Ubuntu 24 and 26 use `coldPowerCycle` for their login waits. Recovery saves
the failed attempt's evidence before stopping the VM, confirms that the VM
stopped, starts it, confirms that it is running, and refreshes the console.
A failed or ambiguous operation ends recovery rather than replaying input
against an unknown boot. Recovery is limited to three attempts; the final
attempt never restarts the guest. This handles a guest that stops reaching
login; it does not establish the underlying kernel or hypervisor fault.

The login waits inside such a retry end early, instead of spending the rest of
their budget, once the guest is proven wedged. On native ARM64 Hyper-V the proof
is the host recording's livelock verdict, described below. Where QEMU draws the
console, it paints `Display output is not active.` itself when the guest has no
active scanout; a healthy warm reboot shows that text for seconds. When every
frame of the wait has carried it for 300 seconds and the host driver's
independent console probe still finds byte-identical frames with a busy emulator
(`guest-wedged`), the wait ends with a `livelocked` verdict and the retry
cold-restarts the guest. Neither reading is enough alone: the message does not
show that the guest is still executing, and the probe's CPU measurement cannot
tell guest work from a hypervisor spin. Any frame with other content restarts
the 300-second run. Only the macOS UTM driver's probe can report `guest-wedged`,
so other hosts keep their full budget. The failure record keeps the verdict in
`causeDetail.guestLivelock`, whose `reason` names the display evidence, and the
probe's reading in `causeDetail.consoleSecondOpinion`.

The same login waits and the first-login password prompts also end on a display that stopped presenting frames.
A display driver whose page flips time out leaves the framebuffer on its last
presented frame while the guest runs on, so the prompt can be printed and never
reach the screen in that boot. The guest's kernel reports each timed-out commit
on the serial console, which the Hyper-V driver reads live. Once at least six
`hyperv_drm` or `virtio_gpu` reports that reached the console after the wait began span 20
seconds or more, the newest of them within 30 seconds of the console's newest
record, and the console's text, or its blank run, has stayed unchanged for 30
seconds, the wait ends and the retry cold-restarts the guest as it does after
a login timeout. The DRM core waits ten seconds for a flip and a stalled commit
prints two lines, so a single timed-out commit, such as a mode set can leave,
never ends a wait. The retry hands each eligible wait a copy of its step marked
`endWaitOnDisplayStall`; the post-restart recovery steps, the installer
confirmation of `arm64HyperVInstallerBoot`, `fetchAndExecute` and every step
outside such a retry keep the stall
as a diagnostic (`causeDetail.guestKernelFault.serial.displayStall`). The
failure record carries the evidence in `causeDetail.guestDisplayStallEnd`, and
`retry_attempt` and `retry_vm_restart` carry it as `guestDisplayStall`.

`retry_attempt.evidencePath` points to the retained frames and
`vm-diagnostics.json` for that attempt, and on Hyper-V to the guest's serial
console since its latest start (`serial-console.log`, with its kernel reading
in `serial-console.kernel.json`), which the cold restart would otherwise
delete; when there is no copy, `serialCapture` in `vm-diagnostics.json` says
why. `retry_attempt` also carries the attempt's `guestKernelStallEnd`, a
summary of the processor window its wait read, and the installer stage its OCR
showed. `retry_vm_restart` records the
recovery phase, outcome, and observed VM states, so a failed stop, failed
start, or console refresh can be distinguished from another guest timeout.
Copy these artifacts and the guest's `last_failure.json` before a manual
restart. The independent console observation is also preserved through
nested failures; see the [failure schema](failure-schema.md#causedetail-fields-that-describe-the-screen).

When the timed-out wait's OCR tail still shows the live installer's
`subiquity/` event lines, the install never finished, and the restart puts the
installer DVD back at the head of the firmware boot order before starting the
guest. Curtin registers the target disk in the guest's UEFI boot entries ahead
of the DVD when it installs the bootloader, so without that step a wedge
between the bootloader and the late-commands would boot a target that lacks
the changes its late-commands make: the first login would skip the forced password change
and the sequence would fail later on a missing `Current password` prompt. With
the DVD first, the guest reinstalls and `stepsAfterVMRestart` answers the
installer confirmation again. Recovery ends if selecting exactly one
installer DVD fails; a failure after the stop leaves the VM stopped for
inspection. A missing selection capability is detected before stopping the
VM. This capability currently exists only on Hyper-V. KVM and UTM can restart a timed-out login
wait with its existing boot configuration, but do not automatically restart
a visibly incomplete installer that requires this firmware change. Preserve
its attempt evidence and inspect the installer before manually deciding
whether to rebuild it.

`arm64HyperVInstallerBoot` permits at most two attempts of a single
`waitForAndEnter` step answering `yes` to `Continue with autoinstall?`.
That step also accepts visible `subiquity/Install/install/configure_apt` and
`subiquity/Install/install/curtin_install` stages as proof that the
confirmation is past, and does not type at those screens. The same stages
block the blind answer. Only stages that Subiquity opens after confirmation
qualify: it enters the parent `subiquity/Install/install` context at server
start and runs the autoinstall mirror check (`subiquity/Mirror/cmd-apt-config`)
before it asks, so either one on screen says nothing about the answer. A
confirmation wait that stopped on them would leave the prompt unanswered
for the whole login wait. The later login wait owns a stall after
installation began.
It requires a timed-out wait and one of two proofs of a stall. The first is
read off the screen: at least 120 seconds of currently unchanged console
content, an independent Hyper-V framebuffer verdict of `guest-static`, and
pre-installer evidence in the OCR tail: `/scripts/casper-` or
`Setting up console keyboard`. The second comes from the hypervisor: the host
recording shows every vCPU of the VM pinned in the hypervisor
for 300 seconds (see [host metrics](host-hyperv.md#42dc5bb9-0010)). The
second proof covers boots that wedge before the console prints anything --
a blank framebuffer has no casper line to read and no text to call unchanged
-- and wedges in the installer before its confirmation, when nothing has been
written to the target disk. It is refused only when the OCR tail shows an
installed system's `login:` prompt, which the later login wait owns. The code
does not recognize storage-stall stack frames. Missing boot markers without a
livelock verdict, explicit failure patterns (including the installer error
patterns added for this mode), and console floods end the retry without
restarting. A `retry_suppressed` event and the terminal failure label name
the reason and the number of attempts the configuration allowed. Each
`retry_attempt` event records `guestLivelocked` and `guestLivelockedSeconds`.

On native ARM64 Hyper-V, both cold-restart modes also end their wait early:
the installer confirmation wait here, and the `waitForTextWithNudge` login
wait under `arm64HyperVColdPowerCycle`. Each ends as soon as the livelock
verdict holds, rather than after the remainder of its 1800- or 2400-second
budget. Such a wait judges the verdict only on readings taken after it began,
for the early end and for the verdict it records on timeout alike, so the
pinned run of the previous boot can neither end the next wait nor be recorded
against it. Both windows of a blind-answer wait count from the step's start.
The retry hands the wait a copy of its step marked
`endWaitOnGuestLivelock`. The sequence file is unchanged, and other hosts keep
the declared wait.
This is a bounded recovery from a confirmed boot stall, not a fix for the
underlying Hyper-V fault. Sensitive input and
post-restart steps are forbidden in this mode. AMD64 Hyper-V and other
providers execute the original prompt wait once, with no cold restart.

Ubuntu 26 opts into this mode for its first installer confirmation, retaining
the 1800-second timeout and blind-answer fallback. Attempt evidence is saved
before recovery. The retry refreshes the step watchdog heartbeat between
attempts; each attempt, including capture-repair grace, must fit within the
configured watchdog budget. With the shipped 3600-second watchdog, the
1800-second wait leaves room for diagnostics and the bounded stop/start.

<a id="428e4df6-0039"></a>

### startVM

Wait for a guest-requested clean shutdown, optionally change the processor
count of an ARM64 Hyper-V guest while it is off, then start it through the host
driver. On other hosts, and on AMD64 Hyper-V, the processor option changes
nothing. This is the provisioning-to-workload transition used by Ubuntu 26:
one vCPU to avoid the measured intercept storm during installation and update,
then two to meet kubeadm's minimum for the workload.
The macOS UTM Ubuntu start sequences also use it, with `installPowerOff`, to
wait for the install's own power-off and cold-start the installed system (see
[Ubuntu installs end with a power-off and a cold start](host-macos.md#42885ada-0014)).

| Parameter | Type | Notes |
|---|---|---|
| `timeoutSeconds` | integer | Time to wait for the VM to become stopped; default `120`. |
| `installPowerOff` | boolean | Optional; default `false`. The wait is for an install that powers the VM off on its own, not for a requested shutdown: a VM that never reports stopped then fails as `provisioning_failure`, because the install did not finish, and the guest is not recorded as silent. |
| `arm64HyperVProcessorCount` | integer or string | Optional positive target; supports variable substitution. |
| `frameIntervalSeconds` | nonnegative integer | While waiting for the stopped state, capture a console frame with its OCR sidecar this often. Defaults to `30`. Set `0` to disable captures. |
| `failurePatterns` | string or string[] | Optional. Console text on a captured frame that ends the wait, because the VM will not reach the stopped state on its own after it. Read case-insensitively across every OCR engine, and only on captured frames, so `frameIntervalSeconds` sets how fast it reacts. The step fails as `pattern_matched_failure`, with no stopped-wait evidence. |

When the VM never reports stopped, the step fails as `vm_not_stopped` rather
than `provisioning_failure`: nothing was started. A VM the host reports
absent fails as `provisioning_failure`, with no stopped-wait evidence. The
record's `causeDetail` carries the state the host observed and the seconds
waited (`vmState`, `vmStateWaitedSeconds`, `vmStateRequestedAtUtc`), the
console frame and OCR text at that moment, and the host sampler's livelock
verdict, and the guest is recorded as silent (`firstGuestSilenceUtc`). A step
with `installPowerOff` instead keeps the action's `provisioning_failure`, with
the same evidence and no silence marker, because no shutdown was requested.
Otherwise, precede it with `stopVM` so the shutdown itself is requested and
observed through the host.

<a id="428e4df6-0048"></a>

### Windows Setup media prompt

The Hyper-V and UTM Windows VM builders answer the DVD boot prompt themselves.
Their start sequences hand control directly to `autounattend.xml`. Sending
Enter again at that point can activate Windows Setup controls. The generic
Windows start sequence answers the prompt when the host builder leaves it open.

<a id="428e4df6-003b"></a>

### stopVM

Request a guest shutdown through the host driver and wait for the VM to report
stopped. This replaces typing a power-off command into the console: a guest
that has stopped servicing its keyboard reports typed keys as delivered, and the
failure would then surface one step later under a start label. The request is
asynchronous on every provider; the step polls the host state and captures a
console frame at each interval while it waits.

| Parameter | Type | Notes |
|---|---|---|
| `timeoutSeconds` | integer | Time to wait for the stopped state after the request; default `120`. |
| `forceOnTimeout` | boolean | When the guest ignores the request: record the console frame, OCR text, hypervisor counters, and a `degradation` event, then force the VM off and continue. Default `false`, which fails the step with the same evidence. |
| `frameIntervalSeconds` | integer | Console frame cadence while waiting; default `30`, `0` disables. |

A VM already stopped passes at once. A VM that is absent, or whose state the
host cannot read, fails. The forced path clears the step's own failure signal
so a later failure is not misattributed to this wait; the evidence and the
`firstGuestSilenceUtc` marker remain.

<a id="428e4df6-001d"></a>

### saveDiskSnapshot

Disk-only snapshot of the sequence's VM via the
[`Save-VMDiskSnapshot`](#save-vmdisksnapshot--rename-vm) contract. It first
RENAMES the VM (and relocates its storage, where supported) to the
snapshot id before taking the snapshot, so the next cycle's
[`Remove-TestVM.ps1`](../operate/Remove-TestVM.ps1) -- which sweeps
every VM whose name matches the `test-*` prefix -- leaves the persisted
VM alone. After a successful rename the engine updates its internal
`$VMName` to the snapshot id, so subsequent steps target the persisted
VM transparently, and moves the guest's pinned SSH host key to the new
name (`Move-GuestHostKeyPin`), replacing the pin an earlier guest of
that name left behind.

| Parameter | Type | Notes |
|---|---|---|
| `id` | string | Required. **Snapshot name AND the new VM name** -- must be valid as a VM name on every host you target. Dots, dashes, underscores, alphanumerics are safe; `/`, `:`, embedded `"` are not. |

VM is stopped before the snapshot (graceful -> `Stop-YurunaVMForce` fallback)
and left stopped -- a sequence wanting to keep going must explicitly
start the VM. Without `snapshotPolicy`, the runner replaces a snapshot with the same ID.
For managed snapshots, the [rules for `requiresSnapshot`](#428e4df6-0009) apply.

Per-host backend and rename support: see
[Save-VMDiskSnapshot + Rename-YurunaVM](#save-vmdisksnapshot--rename-vm).

<a id="428e4df6-003a"></a>

### saveGuestClockSnapshot

Collect two guest clock and CPU-accounting samples using the snapshot helper
and a proven SSH address. The required `phase` is
`before-cpu-restart` or `after-cpu-restart`. Native ARM64 Hyper-V Linux guests
use a ten-second SSH wall budget; other hosts skip the action. The two samples
are collected before optional boot metadata so slow metadata reads cannot erase
the observations. The budget includes authentication and transport cleanup.
Missing evidence and clock warnings are advisory, so the action does not fail
the sequence.

After the processor restart, the guest can answer on its SSH port before it
can run a command. Before sampling, `after-cpu-restart` gives `Wait-SshReady`
ten seconds to log in. If the probe times out at a discovered IP address,
the existing closing handshake gets up to 15 seconds to complete the login.
A successful command must print the expected marker on standard output.
The runner then confirms the guest's host key and address and proceeds
without reporting a failed handshake.

If the wait fails, the runner emits `ssh_handshake_failed` and still tries
the sample at the previously proven address. The event is a soft
`network_timeout` unless the guest reports an expired password.
The `guest_clock_accounting` event records `sshReadiness.ready`, `cause`,
`attempts`, and total `waitedSeconds`. When the closing handshake counts as
a login attempt, `closingHandshakeSeconds` reports its share of that wait.
An incomplete capture reports `ssh-timeout`, `ssh-not-ready`, `ssh-failed`,
or `samples-incomplete` in `reason`.

Ubuntu Server 26 places these captures before clean shutdown and after the
existing SSH readiness or console login steps. `startVM` separately brackets
the offline processor change with bounded host Hyper-V context.

Raw text, parsed samples, and analysis are written under the guest's cycle
artifact directory. See [guest evidence](system-diagnostic.md#423ef7f5-0014)
for accounting rules, provenance, and preservation limits.

<a id="428e4df6-001e"></a>

### saveSystemDiagnostic

Mid-sequence checkpoint dump. SSHes into the guest, runs
`framework/automation/Get-SystemDiagnostic.ps1`, writes the captured text to
`<cycleGuestDataFolder>/yyyy-MM-dd.HH-mm.system.diagnostic.<id>.txt`.
Soft-failing -- unreachable guest or missing pwsh does not break the
sequence. Capture is opt-in; the runner does not auto-invoke it.
The complete collection has a 300-second deadline, including sampling,
fallbacks and process cleanup. Partial evidence and a typed timeout
manifest survive a hung collector; the workload's result is preserved.

| Parameter | Type | Notes |
|---|---|---|
| `id` | string | Required. Appended to the saved filename so two captures in the same cycle don't collide. |

<a id="428e4df6-001f"></a>

### sshExec

Run a command on the guest over SSH. Non-zero exit fails the step
unless `allowFailure=true`.

| Parameter | Type | Notes |
|---|---|---|
| `command` | string | |
| `timeoutSeconds` | number | Default `vmCommunication.timeoutSeconds`. |
| `allowFailure` | boolean | If true, non-zero exit logs a warning instead of failing. |
| `sensitive` | boolean | Masks command in logs. |
| `detach` | boolean | Ignored here; this action never detaches. See [Surviving a dropped session](#surviving-a-dropped-session). Off for this action because it runs whatever the YAML names, and a detached run stages that command to a file on the guest -- which the deploy sequence's password piping must not do. |
| `transportRetries` | number | Default `0`. Reconnects to spend when the session dies mid-command. Raise it only for a command that is safe to run twice. |

<a id="428e4df6-0020"></a>

### sshFetchAndExecute

Long-lived command over SSH (SSH counterpart to `fetchAndExecute`). No
OCR polling, no password-prompt handling -- sudo must be passwordless or
the command handles its own auth.

| Parameter | Type | Notes |
|---|---|---|
| `command` | string | |
| `timeoutSeconds` | number | Default `vmCommunication.timeoutSeconds`. |
| `detach` | boolean | Default **true** here. See [Surviving a dropped session](#surviving-a-dropped-session). Set `false` to run in a plain session instead. |
| `transportRetries` | number | Default `0`, and ignored while `detach` is true -- a detached step re-attaches rather than re-running, which needs no judgment about whether the payload is safe to repeat. |

On ARM64 Hyper-V, the host checks the virtual processors during a detached command.
If the host finds a livelock for 5 minutes, the runner stops the SSH client.
The failure record gives `guest_kernel_stalled` and the processor data in `context.causeDetail.guestLivelock`.
A timeout during a reconnection shows the number of SSH attempts and the number of reconnections.

<a id="428e4df6-0021"></a>

### Surviving a dropped session

An SSH session dies when either endpoint's address moves under it, which on a
host with a short DHCP lease is an ordinary event rather than a fault. Two
things follow from that, and they are separate.

The harness can tell a dropped transport from a command that failed. `ssh`
reports its own faults as exit 255 and passes anything else through as the
remote command's status, so 255 alone proves nothing -- an authentication
refusal and a rejected host key are 255 too. When the stderr says the transport
died, the step is reported as `network_timeout` rather than `script_error`,
which is both the honest description and the class warm resume acts on.

A detached step's work outlives its session. The payload runs under a supervisor
on the guest, its output accumulates in a file, and a reconnect **attaches** and
resumes the stream from the last complete line it already received. It does not
re-run the command. That distinction is the reason `detach` defaults to true for
`sshFetchAndExecute`: a script that seeds records and then asserts counts over
them cannot be re-run against the state it already changed, so before this it
could not be recovered at all. The payload's real exit status is read back from
the guest, so a command that genuinely exits 255 is no longer indistinguishable
from a session that died.

Each re-attach is recorded as a `guest_run_reattach` event, and the number of
host address changes that fell inside a cycle is recorded on its `cycle_end`.

<a id="428e4df6-0022"></a>

### sshWaitReady

Wait until the guest accepts SSH with the yuruna harness key --
handshakes to an authenticated shell, not just TCP/22. Use after a
reboot or a snapshot restore before any consumer that talks SSH.

| Parameter | Type | Notes |
|---|---|---|
| `timeoutSeconds` | number | Default `vmCommunication.timeoutSeconds`. |
| `pollSeconds` | number | Default `vmCommunication.pollSeconds`. |
| `installerFailurePatterns` | string or string[] | Console text that ends the wait at once; the console is read between 15-second waits. |
| `currentPassword`, `newPassword` | string | Given together or not at all. Secrets: write a reference such as `${currentPassword}`, never the value. See below. |

**Expired password.** A guest whose seed expires the account's password
(`passwd --expire`, see [vmconfig.md](vmconfig.md#429f3d06-0018))
answers a key login with `Password change required but no TTY available`, so
no command can run over SSH until the password is changed. With
`currentPassword` and `newPassword`, the first such answer ends the wait,
the step changes the password once over SSH on a forced terminal (`ssh -tt`),
answering the current, new and retype prompts, and then goes on waiting within
the same `timeoutSeconds`. A change the guest refuses or never confirms, and
an expired password after the change, fail the step at once; the
`ssh_password_rotation` event records how the change ended, and a second
expiry leaves the usual `ssh_handshake_failed` event with
`credential_expired`. The step stores nothing: persist the new password with
`callExtension` `authentication.SetPassword` after a later step has logged in,
as the SSH start sequences of Ubuntu Server do. Without the two fields an
expired password is waited out like any other answer.

**Password in place.** With the two fields, a step that passes leaves the
account with `newPassword`. A login that reaches a shell without an expired
password (the step replayed on a guest provisioned already, or after its own
rotation by a resume or a retry, where `newPassword` may expand to a new value)
has nothing to rotate, so the step sets the password to `newPassword` over SSH
with `sudo -n chpasswd`, writing the `user:password` line only to the remote
command's standard input; the harness user's passwordless sudo
([vmconfig.md](vmconfig.md#429f3d06-001a)) makes this possible. Without the
set, the later `authentication.SetPassword` would store a password the guest
never received. A set that fails, including a `sudo` that asks for a password,
fails the step, so the store never runs; the `ssh_password_set` event records
how the set ended. A step that rotated the password does not set it again.
The action is still replayed as an observation, because replaying it in place
is what puts `newPassword` back after a resume, but a workload operation that
runs it reports the effect `applied` when the step rotated or set the
password, and `uncertain` when either failed after the guest may have taken
the change.

<a id="428e4df6-0023"></a>

### takeScreenshot

Capture a screenshot for debugging.

| Parameter | Type | Notes |
|---|---|---|
| `label` | string | Used in filename; default `step<n>`. |

<a id="428e4df6-0024"></a>

### tapOn

Wait for a button label to appear on the VM screen via OCR, then click
at the label's center. Hyper-V uses `vmconnect` + SendInput
(`vmconnect` must be open). UTM uses CGEvent mouse-click synthesis
(requires Accessibility permission on macOS). KVM sends pointer events
through the QEMU monitor, and the guest needs an absolute pointer device.

| Parameter | Type | Notes |
|---|---|---|
| `label` | string or string[] | Candidate labels. |
| `timeoutSeconds` | number | Default `vmCommunication.timeoutSeconds`. |
| `pollSeconds` | number | Default `vmCommunication.pollSeconds`. |
| `offsetX`, `offsetY` | number | Pixel offset from the center; default `0`. |
| `match` | `contains` or `word` | How a label word is compared with a word read; default `contains`. |
| `nth` | integer from 1 | Which match of the label to click, counted in reading order. |
| `click` | `left`, `right`, `double` | The kind of click; default `left`. |

**Matching.** Both modes compare literally and ignore case, so `[`, `]`, `*`
and `?` in a label are ordinary characters. Under `contains` a word read
matches when it contains the label word. Under `word` the two must be equal
once every leading and trailing character that is not a letter or a digit is
stripped from both: `Next.` and `(Next)` match `Next`, `Nextcloud` does not,
and neither does `test-ubuntu` for the label `test`, because a hyphen inside a
word stays. A word read with no letter or digit, such as `|`, is stepped over.
`match`, `nth` and `click` are taken as written; unlike `label`, none of them
expands `${...}`.

**Several words.** A label of several words matches words read one after the
other on the same line, each starting no further right of the previous word's
right edge than twice the median word height of that line. Tesseract reads a
frame as one block, so text at equal height in two columns shares a line; the
gap keeps those columns apart.

**Which match.** On each frame the labels are tried in the order written. A
label with no match, or with fewer matches than `nth`, is passed over, and the
first label left decides the step. Without `nth`, `contains` takes the first
match and `word` needs exactly one: two whole-word matches fail the step at
once, with both positions in the warning and no click, because waiting does
not make a label unique. A step whose labels all have fewer than `nth`
matches keeps polling. One run of the step sends at most one click.

**When the label is not found.** At the timeout the step keeps the last frame
it read as `failure_screenshot_<VM>.png` and the words read on it as
`failure_ocr_<VM>.txt`, and `causeDetail.closestOnScreen` of the failure
record holds one line per label with the closest words read (up to five, at
60% or more), or says that none came close, that no words were read, that a
label matched fewer times than `nth` asked, or that the last read failed. The
step fails as `ocr_timeout`; a click that the host failed to send after the
label was found fails as `host_io_blocked`.

**The second look.** Words are located with Tesseract alone, whatever OCR
providers are enabled. After a read that finds no label, the step reads a
copy of the frame doubled in both directions and matches the labels over its
words mapped back to the frame's pixels, so a match there is clicked at the
coordinates of the frame as captured. The scaler is the host's own:
ImageMagick (`magick`, else `convert`) on Linux, `sips` on macOS and
`System.Drawing` on Windows. The copy is a temporary file removed at once. A
host with no scaler, or a frame that is not a PNG or is larger than 4096
pixels a side, keeps one look for the rest of the step; a failed scaler or a
failed read of the copy warns once and does the same. None of these fails the
step.

**Checks before the first capture.** In this order: the options (a `match`,
`nth` or `click` outside the values above, no usable label, or a label with no
letter or digit under `match: word`), a pointer provider for the host
(`Test-HostIOActionAvailable` for `Send-VMClick`) and a Tesseract install
(`Find-Tesseract`). The first that is missing fails the step at once, as
`plan_invalid`, and a `retry` around it stops after one attempt. A host whose
pointer provider cannot send the requested click kind (Hyper-V and UTM send
`left` only) fails the step the same way, with nothing sent.

<a id="428e4df6-0025"></a>

### waitForAndEnter

Wait for a text pattern via OCR, then type a string + Enter. Parameters
are `waitForText`'s set plus `text`, `sensitive`, `tabCount`,
`charDelayMs`, `delaySeconds` (same defaults as `typeTextAndPressEnter`),
plus the blind-answer set below.

| Parameter | Type | Notes |
|---|---|---|
| `blindAfterSeconds` | integer | Split the budget: wait this long normally, then, if the console has gone quiet, send `text` anyway and watch for it to be consumed. `0`/absent (default) keeps the plain one-window behavior. Ignored when it is not shorter than `timeoutSeconds`. |
| `blindSkipPattern` | string/array | Screens that block a blind answer. The step matches without segment matching. If a pattern matches the quiet console, it sends nothing and resumes the ordinary wait for the remaining budget. |
| `skipInputPattern` | string/array | If the OCR frame that satisfied `pattern` also matches this value, finish without typing. Include a later-state marker in both `pattern` and `skipInputPattern` when the guest may already be past the prompt. |
| `confirmPattern` | string/array | What proves the blind answer landed. Without it, the proof is the console content changing at all. |
| `confirmSeconds` | integer | How long to wait for that proof (default `90`). |

`blindAfterSeconds` exists for prompts that are printed once and never
reprinted. Such a prompt outlives its own text on screen: the guest is still
reading input, but the pattern that would have proved it is gone and no further
waiting brings it back. The answer is sent only when the wait's own verdict says
the guest is parked -- console content unchanged for most of the window just
spent -- so a guest that is still printing, and whose console may be read by
something other than this step's prompt, is left alone. If the answer is not
warranted, or is sent and nothing changes, the step spends the rest of its
budget on the wait it was asked for and fails on its own terms.

<a id="428e4df6-0026"></a>

### waitForSeconds

Wait a fixed number of seconds.

| Parameter | Type | Notes |
|---|---|---|
| `seconds` | number | |

<a id="428e4df6-0027"></a>

### waitForText

Capture + OCR the VM screen until `pattern` appears. `freshMatch=true`
restricts matching to the last `freshMatchTailLines` lines of each OCR
result. `failurePatterns` short-circuits
the wait if an anti-pattern matches -- canonical use: subiquity's
`install_fail.crash` / `Press enter to start a shell` so an installer
crash fails the cycle in ~20s instead of waiting the full
`timeoutSeconds` for a login prompt that will never come.

| Parameter | Type | Notes |
|---|---|---|
| `pattern` | string or string[] | OR-matched. |
| `timeoutSeconds` | number | Default `vmCommunication.timeoutSeconds`. |
| `pollSeconds` | number | Default `vmCommunication.pollSeconds`. |
| `freshMatch` | boolean | |
| `freshMatchTailLines` | number | Default `12`. |
| `sinceStepStart` | boolean | Match only text the guest printed after this wait began. |
| `expectBlankConsole` | boolean | Default `false`. The wait starts while the guest boots, so blank captures are its expected run-up: the no-text capture repair stays off and a timeout still records `blankScreenSeconds`. Set on the login waits that follow the install reboot and a cold restart. |
| `noSegmentMatch` | boolean | Default `false`; `passwdPrompt` defaults to `true`. Disable matching words scattered across the screen; retain bounded, per-line OCR tolerance. |
| `failurePatterns` | string or string[] | Anti-patterns; matching any fails the step with a label naming the matched pattern. |

`sinceStepStart=true` narrows the positive match in time rather than in
space: it matches only against lines absent from a baseline capture of
what was already on screen.

That baseline is the frame the *previous* wait in the sequence matched on,
so anything the guest printed in reply to what the step before typed
counts as new however long the gap between the two waits was. This matters
wherever a guest answers faster than the poll interval -- PAM prints its
next prompt within milliseconds of the answer it was given, and each
prompt is printed exactly once, so a baseline taken any later would
already contain the prompt the step exists to answer and the step could
only ever time out. Where no previous wait is available to hand one on --
the first gated wait of a sequence, or one whose predecessor failed -- the
wait falls back to its own first poll, which records what is on screen and
tests nothing; that costs one poll but is never wrong.

Use it wherever the pattern's own words also occur in the text standing
above the prompt -- a PAM prompt under the banner announcing that the
password must be changed is the standard case -- because a fuzzy match
against that banner returns on the first poll, and the action then answers a
prompt the guest has not printed yet. `failurePatterns` keep reading the
whole frame either way: a crash screen is evidence whenever it is visible,
including when it was already visible on arrival. It is independent of
`freshMatch`, which narrows the same match to the last
`freshMatchTailLines` lines and therefore excludes nothing on a screen
shorter than that window.

Set `noSegmentMatch: true` for login-readiness waits as well as the action
that types the username. The option applies to every positive-match path:
each OCR engine, accumulated frames, `sinceStepStart` filtering, and
fresh-window diagnostics. For `waitForAndEnter`, it also governs
`skipInputPattern` and `confirmPattern`. Ordinary text waits retain segment
matching for callers that need OCR word reordering.

<a id="428e4df6-0028"></a>

### waitForTextWithNudge

Use this for a one-shot console prompt that a harmless keypress can redraw.
It has the same OCR matching and failure-pattern behavior as `waitForText`,
but periodically presses `nudgeKey` without restarting or extending the
configured wall-clock deadline. Each poll checks the positive and failure
patterns before pressing the key.

| Parameter | Type | Notes |
|---|---|---|
| `pattern`, `timeoutSeconds`, `pollSeconds`, `freshMatch`, `freshMatchTailLines`, `sinceStepStart`, `noSegmentMatch`, `expectBlankConsole`, `failurePatterns` | same as `waitForText` | |
| `nudgeKey` | string | Required key name; typically `Enter` for agetty. |
| `nudgeIntervalSeconds` | integer | Required; must be at least `1`. The first periodic nudge occurs after this interval. |

<a id="428e4df6-0040"></a>

### Page steps

The page actions drive a web page in a browser that runs inside the guest. The
browser is Google Chrome, headless, started in the guest through SSH. A
sequence installs it once with `sshFetchAndExecute` of
`framework/guest/shared/ubuntu.browser.sh` and needs working SSH before its first page
step. Because the browser runs in the guest, `http://localhost:8080/` in a
step names the guest, not the host.

**Reach.** A page step reaches pages on the guest itself (`localhost`) and on
lab addresses. A page that needs external HTTPS through the lab's
intercepting proxy is not promised to load: no proxy certificate authority is
imported into the browser.

**Lifetime.** The first `webOpen` of a guest opens its page, and no other action
does; any other page action without an open page fails as a step that cannot
run. The page ends at `webClose`, when the sequence that opened it ends, and
before the VM is stopped, started, saved as a snapshot, restored or
power-cycled. A sequence needs no closing step.

**The locator.** `webClick`, `webFill`, `webSelect` and `webExpect` find an
element by `role` and `name`, with `match` (`exact`, the default, or
`contains`) and `nth`, or by `css`, which reads the top document only. Names
compare without regard to case, with whitespace collapsed; there is no
case-sensitive mode. Roles are those of the browser's accessibility tree:
`image`, not `img`; `spinbutton` for a number field; `searchbox` for a search
field. Two matches without `nth` fail the step before any input, and the
failure lists both.

**Ready, read and settled.** A click waits until its element is visible,
enabled, still, inside the viewport after scrolling and not covered by
another element; a fill waits until its field is enabled, editable, not
read-only, has a box and takes the focus. `webExpect` with `text` reads the
rendered text of the page, as `contains`, and not the values of fields.
`webSelect` handles a native, single-choice `select`. `webOpen` does not read
the HTTP status: a 404 or 500 page loads like any page. After a click, a key
or a changed selection the step waits until the page has been quiet for
500 ms, or until a navigation it started has loaded.

**Dialogs, windows and downloads.** A JavaScript dialog is dismissed (a
leave-page prompt is accepted only during `webOpen`), a window the page
opened is closed, a download is refused, and in every case the step fails
with kind `unsupported`; it never continues past one of them.

**Failures.** A page step that ends on what its page showed files
[`web_step_failed`](failure-schema.md#failure-class-web_step_failed): the
element was not found, more than one matched, it could not take input, an
expectation did not hold, a navigation failed, or the page opened a dialog or
a new window, crashed or closed. A lost tunnel or socket is `network_timeout`;
a step this guest cannot run is `plan_invalid`. Read `causeDetail.web` of the
failure record: `kind`, `locator`, `candidates` and `effect`.

<a id="428e4df6-0041"></a>

### webClick

Click the page element found by the locator with one left click. With
`checked`, the element must have a checked state: a checkbox that is
already in the state asked for gets no click, and after the click the state
is read back and must equal it.

| Parameter | Type | Notes |
|---|---|---|
| `role` | string | Accessibility role, such as `button` or `link`; with `name`. |
| `name` | string | Accessible name; expands `${...}`. |
| `match` | `exact` or `contains` | How the name is compared; default `exact`. |
| `nth` | integer from 1 | Which match to click, in document order. |
| `css` | string | A selector of the top document, instead of `role` and `name`; expands `${...}`. |
| `timeoutSeconds` | integer from 1 | Default `vmCommunication.timeoutSeconds`. |
| `checked` | boolean | The state to set on a checkbox. |

<a id="428e4df6-0042"></a>

### webClose

Close the guest's page, its protocol connection and the SSH tunnel; the
browser then stops in the guest and its profile is removed. With no page
open the step succeeds and does nothing. It takes no parameter.

<a id="428e4df6-0043"></a>

### webExpect

Wait until an element or a text is on the page, or, with `gone`, until it is
no longer there. Give a locator or `text`, not both. More than one match is
not an error here.

| Parameter | Type | Notes |
|---|---|---|
| `role`, `name`, `match`, `nth`, `css` | as on `webClick` | The element to wait for. |
| `text` | string | Rendered text anywhere on the page, compared as `contains` without case; field values do not count. Expands `${...}`. |
| `gone` | boolean | Wait until the element or text is absent; default `false`. |
| `sensitive` | boolean | Shows `***` in place of `text` in labels, logs and the failure record. |
| `timeoutSeconds` | integer from 1 | Default `vmCommunication.timeoutSeconds`. |

<a id="428e4df6-0044"></a>

### webFill

Replace the whole content of a text field with `text`, then read the value
back. An empty `text` clears the field. The typed value never appears in a
label, a failure detail or the failure record.

| Parameter | Type | Notes |
|---|---|---|
| `role`, `name`, `match`, `nth`, `css` | as on `webClick` | The field to fill. |
| `text` | string | Required. What to type; expands `${...}`. |
| `sensitive` | boolean | Shows `***` in place of `text` in the debug log. |
| `timeoutSeconds` | integer from 1 | Default `vmCommunication.timeoutSeconds`. |

<a id="428e4df6-0045"></a>

### webOpen

Open a URL in the guest's page and wait for it to load. The first `webOpen`
of a guest starts the browser and the tunnel; a later one reuses them.

| Parameter | Type | Notes |
|---|---|---|
| `url` | string | Required. `about:blank` or an absolute `http` or `https` URL; expands `${...}`. |
| `timeoutSeconds` | integer from 1 | Default `vmCommunication.timeoutSeconds`. |

<a id="428e4df6-0046"></a>

### webPress

Press one key in the page. The key goes to whatever has the focus.

| Parameter | Type | Notes |
|---|---|---|
| `key` | string | Required. `Enter`, `Tab`, `Space`, `Escape`, `Up`, `Down`, `Left`, `Right` or `F1` to `F12`; taken as written. |
| `timeoutSeconds` | integer from 1 | Default `vmCommunication.timeoutSeconds`. |

<a id="428e4df6-0047"></a>

### webSelect

Choose an option of a native, single-choice `select` by its label, compared
without case and with whitespace collapsed. An option that is already
selected is left as it is.

| Parameter | Type | Notes |
|---|---|---|
| `role`, `name`, `match`, `nth`, `css` | as on `webClick` | The `select` to change; its role is `combobox`. |
| `option` | string | Required. The label of the option; expands `${...}`. |
| `timeoutSeconds` | integer from 1 | Default `vmCommunication.timeoutSeconds`. |

---

<a id="428e4df6-0029"></a>

<a id="handler-contract"></a>

## Action handler contract

Everything above is the sequence author's view. This section is the
implementer's view: what an action's Handler receives, what it must
return, and how to add a new one.

A **Handler** is a PowerShell script block registered against an action
name via `Register-SequenceAction`. When the engine hits a step with
`action: <action>` it looks the action up in
`$global:YurunaSequenceActions` and dispatches through
`Invoke-SequenceActionHandler`. A registration without a Handler is a
hard step failure -- the engine warns "Unknown action" and fails the
step.

Three modules carry the contract:

- **[`Test.Action.psm1`](../framework/runner/modules/Test.Action.psm1)** --
  registry primitives (`Register-`, `Get-`, `Invoke-`,
  `Test-...HasHandler`, `Clear-`). Owns the field shape and the
  `FailureClass` / `Severity` / `SuggestedRecoveries` value sets.
- **[`Test.SequenceHandler.psm1`](../framework/runner/modules/Test.SequenceHandler.psm1)** --
  the Handler bodies for built-in actions. Adding a new action is a local
  edit here, not a merge-conflict magnet on the engine.
- **[`Test.WebHandler.psm1`](../framework/runner/modules/Test.WebHandler.psm1)** --
  the Handler bodies of the page actions, imported last by
  `Test.SequenceHandler.psm1`, so loading the handler module alone still
  registers the whole catalog.

`Test.SequenceEngine.psm1` imports `Test.SequenceHandler.psm1` `-Global` at
module load, so that module's `Register-SequenceAction` side effects
populate the same registry the engine dispatches against, without the
engine itself carrying a per-action branch. The built-in catalog registered
that way includes `retry` and `recoverFromSnapshot`; the cross-module
failure state those two coordinate through lives in the shared
`Test.SequenceFailureState` store (see
[Failure records and remediation](failure-schema.md#42820e91-0001)), which is
what lets the engine module itself stay a pure executor with no
action-specific state of its own.

<a id="428e4df6-002a"></a>

### The `$Context` hashtable

Every Handler receives a single argument: a `[hashtable]` named
`$Context` (conventional alias `$c`), populated by the engine before
dispatch.

| Field                  | Type                          | Meaning                                                                    |
|------------------------|-------------------------------|----------------------------------------------------------------------------|
| `Step`                 | `IDictionary`                 | The parsed YAML step. Field access via dot (`$c.Step.name`) or `.Contains`.|
| `StepNum`              | `int` (1-based)               | Position of this step within the current sequence.                         |
| `StepCount`            | `int`                         | Total step count in the current sequence.                                  |
| `Steps`                | `IList`                       | Full parsed sequence; only `retry` typically inspects this.                |
| `Vars`                 | `hashtable` (writable)        | Variable scope. `Expand-Variable` reads from it; some actions write back.    |
| `VMName`               | `string`                      | Target VM name on the current host.                                        |
| `GuestKey`             | `string`                      | Planner identity for the guest (e.g. `ubuntu.server.24`).                  |
| `HostPlatform`             | `string`                      | Host platform (`host.windows.hyper-v`, `host.macos.utm`, `host.ubuntu.kvm`, ...).         |
| `LogDir`               | `string`                      | Per-cycle log directory.                                                   |
| `RuntimeDir`           | `string`                      | Per-cycle runtime/control-flag directory.                                  |
| `ScreenshotDir`        | `string`                      | Where OCR snapshots and screenshots go.                                    |
| `SequencePath`         | `string`                      | Path to the YAML sequence currently being executed.                        |
| `Description`          | `string`                      | Engine-expanded human description for this step.                           |
| `ShowSensitive`        | `bool`                        | When `$true`, masked text (passwords) may be logged literally.             |
| `ExpandVariable`       | `scriptblock` reference       | Live `Expand-Variable` function (Test.Action does not import it).  |
| `DefaultTimeoutSeconds`| `int`                         | Engine default for actions that take a `timeoutSeconds:` field.              |
| `DefaultPollSeconds`   | `int`                         | Engine default for actions that poll.                                        |
| `DefaultCharDelayMs`   | `int`                         | Engine default per-character delay for text-typing actions.                  |
| `RepoRoot`             | `string`                      | Served-repo root (the base the host service serves at `/yuruna-repo`); fetch actions hash the script the guest is about to fetch. |
| `WriteCurrentAction`   | `scriptblock`                 | Engine callback for updating the "current action" status feed.             |
| `WaitWhilePaused`      | `scriptblock`                 | Engine callback that blocks until a pause flag clears.                     |
| `InvokeStepBlock`      | `scriptblock`                 | Recursive dispatcher for actions that nest steps (`retry`, ...).             |

Handlers should treat `$Context` as read-mostly. The mutable fields are
`$Context.Vars` (write a captured value back for later steps) and the
screenshot/log directories (side-effect writes are expected).

<a id="428e4df6-002b"></a>

### Return-value contract

A Handler returns `[bool]`:

- `$true` -- the step succeeded. The engine moves on.
- `$false` -- the step failed, but in an *expected*, well-modeled way.
  The engine consults `FailureLabel`, `FailureClass`, `Severity`, and
  `SuggestedRecoveries` to fill out `last_failure.json` and routes to
  `retry` / `recoverFromSnapshot` if those wrap the failing step.
- **Throw** -- the engine treats it as an unexpected handler bug. The
  exception message is captured in the failure record with
  `FailureClass = 'script_error'` regardless of the registered class.

A bare `return` (no value) is coerced to `$false`. Always be explicit.

<a id="428e4df6-002c"></a>

### `Register-SequenceAction` parameters

| Parameter            | Type / values                                                                                                                                                                                                                                                                                  | Notes                                                                                                                                                       |
|----------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `Name`               | `[string]` (mandatory)                                                                                                                                                                                                                                                                         | Verb as it appears in YAML `action:` fields. Case-sensitive on read, OrdinalIgnoreCase on registry lookup.                                                  |
| `FailureLabel`       | `[scriptblock]` `param($Context)` -> `[string]`                                                                                                                                                                                                                                                 | Builds the human-readable failure label. Defaults to the action name when omitted.                                                                            |
| `HostIORequirement`  | `[string[]]` from `Send-VMKey`, `Send-VMText`, `Send-VMClick`                                                                                                                                                                                                                                        | Consumed by `Test-CyclePlanCapability` to refuse cycles on hosts that can't drive the needed I/O.                                                           |
| `HostCommandRequirement` | `[string[]]` of host command names, such as `ssh`                                                                                                                                                                                                                                              | Host commands the Handler runs, looked up with `Get-Command -CommandType Application` the way `Invoke-BoundedNativeCommand` finds what it launches. `Test-CyclePlanCapability` refuses a plan whose steps need one this host lacks, as `plan_invalid`, before any VM is built. `sshWaitReady`, `sshExec` and `sshFetchAndExecute` declare `ssh` and `ssh-keygen`. |
| `OcrRequired`        | `[bool]`                                                                                                                                                                                                                                                                                       | `$true` when the action needs at least one enabled OCR provider.                                                                                              |
| `OcrEngineRequirement` | `[string[]]` of OCR provider names, such as `tesseract` | The OCR providers, named as `Register-OcrProvider` names them, that the Handler calls directly whatever providers are enabled. `Test-CyclePlanCapability` refuses a plan whose steps need one this host lacks (`missingOcrEngine`), as `plan_invalid`. `tapOn` declares `tesseract`. |
| `Description`        | `[string]`                                                                                                                                                                                                                                                                                     | Free-form note carried on the entry. Nothing in the engine reads it; it is there for `Get-SequenceAction` consumers (matrix dumps, docs generators).         |
| `Aliases`            | `[string[]]`                                                                                                                                                                                                                                                                                   | Alternate YAML names that resolve to the same entry (legacy renames).                                                                                       |
| `Handler`            | `[scriptblock]` `param([hashtable]$c)` -> `[bool]`                                                                                                                                                                                                                                              | The body that runs when the action dispatches.                                                                                                                |
| `FailureClass`       | `ValidateSet`: `ocr_timeout`, `console_flooded`, `network_timeout`, `credential_expired`, `host_io_blocked`, `pattern_matched_failure`, `retry_exhausted`, `snapshot_restore_failed`, `script_error`, `wait_timeout`, `extension_error`, `instrumentation_failure`, `provisioning_failure`, `bootstrap_sync`, `plan_invalid`, `elevation_required`, `project_access_denied`, `host_network_degraded`, `ip_not_discovered`, `payload_unavailable`, `pool_storage_full`, `dhcp_identity_unbounded`, `lab_dependency_down`, `input_lost`, `hypervisor_unresponsive`, `source_integrity`, `image_media_required`, `vm_not_stopped`, `guest_run_lost`, `guest_kernel_stalled`, `guest_display_stalled`, `web_step_failed`, `unknown` | Machine-readable failure category for downstream routing (no regex-on-label needed). The canonical list lives in `Test.FailureTaxonomy.psm1`; the ValidateSet is a literal copy because an attribute argument must be a constant expression, and `Assert-FailureTaxonomyInSync` at module load catches the two drifting apart. |
| `Severity`           | `ValidateSet`: `hard`, `soft`, `unknown`                                                                                                                                                                                                                                                       | `soft` = retry is plausible; `hard` = retry won't help (e.g. snapshot restore failed); `unknown` = no claim either way.                                     |
| `SuggestedRecoveries`| `[string[]]` -- free-form, ordered                                                                                                                                                                                                                                                              | Hints for an autonomous remediation loop. Common values: `retry_immediately`, `retry_with_backoff`, `restart_from_snapshot`, `operator_intervention_required`. A token outside the remediation dispatcher's vocabulary warns at registration. |
| `UsesWaitSignals`    | `[bool]`                                                                                                                                                                                                                                                                                       | **Changes engine behavior.** `$true` lets the engine append `-- matched failurePattern "..."` to the step's failure label when the action short-circuited on an anti-pattern. Set it on any action that writes that signal: without it the step is labeled as a plain "pattern not found within Ns" timeout, so the ERROR banner and `last_failure.json` both hide the real cause -- a guest process that crashed and printed why. |
| `CapturesOwnFailureScreenshot` | `[bool]`                                                                                                                                                                                                                                                                             | **Changes engine behavior.** `$true` suppresses the engine's generic post-failure `Get-VMScreenshot`. Set it on an action that already writes `failure_screenshot_<vm>.png` from inside its own failure path: that frame was captured at the moment of failure, and the engine's later capture would overwrite it with whatever the screen shows once the step has given up. |
| `ReplaySafety`       | `ValidateSet`: `observe`, `input`, `state-changing`, `restore-point`, `composite`, `unclassified` (default) | **Changes warm-resume behavior.** What running this step a second time, in place, on top of a failed first attempt's leftovers can do. Only `observe` actions are replayed with no restore point; `unclassified` counts as unsafe. Every built-in action declares one, and `Test.WarmResume.Tests.ps1` fails when a registered action does not. |

Both flags are registry entries rather than action-name lists inside the engine
because the engine's two decision sites would otherwise each carry a literal
list that silently goes stale the moment an action is added -- a new wait action would
lose its annotation, and a new self-capturing action would have its frame
overwritten, with nothing failing. Today `waitForText`, `waitForTextWithNudge`,
`waitForAndEnter` and `passwdPrompt` set both; `sshWaitReady` sets only `UsesWaitSignals`;
`fetchAndExecute` and `tapOn` set only `CapturesOwnFailureScreenshot`.
`Test.SequenceEngineFlags.Tests.ps1` pins those sets.

`ReplaySafety` is a registry entry for the same reason, and it defaults the other
way: an action added without a decision reads as `unclassified`, which a warm resume
refuses to replay in place, instead of as harmless. The classes are `observe`
(waits, reads the screen, captures evidence: a second run costs time only),
`input` (keystrokes, text or clicks: a second run types over what the first left
on the line), `state-changing` (a fetched script, a snapshot, a network lease, an
extension call: the effect outlives the step), `restore-point` (makes guest
state known again: the boundary a resume rewinds to) and `composite` (a wrapper
such as `retry`, whose safety is that of the steps it holds). When a sequence has
no `loadDiskSnapshot` at or before the failed step, only a step whose whole body
is `observe` is replayed in place; see
[Rewind to a restore boundary](failure-schema.md#rewind-to-a-restore-boundary).

<a id="428e4df6-002d"></a>

### Example registrations

A pure-PowerShell action with no host I/O:

```
Register-SequenceAction -Name 'waitForSeconds' -ReplaySafety 'observe' `
    -HostIORequirement @() -OcrRequired $false `
    -FailureClass 'wait_timeout' -Severity 'soft' `
    -SuggestedRecoveries @('retry_immediately') `
    -Description 'Sleep N seconds with progress ticks.' `
    -Handler {
        param([hashtable]$c)
        $secs = [int]$c.Step.seconds
        for ($r = $secs; $r -gt 0; $r--) {
            $pct = [math]::Round((($secs - $r) / [math]::Max($secs,1)) * 100)
            Write-ProgressTick -Activity 'waitForSeconds' -Status "${r}s remaining" -PercentComplete $pct
            Start-Sleep -Seconds 1
        }
        Write-ProgressTick -Activity 'waitForSeconds' -Completed
        return $true
    }
```

An action that drives host I/O adds the `HostIORequirement` plus a
`FailureLabel` so the rendered failure includes the key name:

```
Register-SequenceAction -Name 'pressKey' -ReplaySafety 'input' `
    -HostIORequirement @('Send-VMKey') -OcrRequired $false `
    -FailureClass 'host_io_blocked' -Severity 'soft' `
    -SuggestedRecoveries @('retry_immediately') `
    -Description 'Send a single named keystroke.' `
    -FailureLabel { param($c) "pressKey: $($c.Step.name)" } `
    -Handler {
        param([hashtable]$c)
        return [bool](Test.SequenceEngine\Send-VMKey `
            -HostPlatform $c.HostPlatform -VMName $c.VMName `
            -KeyName $c.Step.name)
    }
```

The `Test.SequenceEngine\Send-VMKey` qualified call is mandatory, not
stylistic -- see [Naming collisions to watch](#naming-collisions-to-watch).

<a id="428e4df6-002e"></a>

<a id="how-a-new-verb-gets-added"></a>

### How a new action gets added

1. Pick a Name (camelCase, present-tense imperative) and decide which
   `HostIORequirement` items it needs (`@()` if pure-PowerShell with
   no host I/O) and which host commands its Handler runs
   (`HostCommandRequirement`, such as `ssh`).
2. Add a `Register-SequenceAction ...` block to
   [`Test.SequenceHandler.psm1`](../framework/runner/modules/Test.SequenceHandler.psm1).
3. Fill in the metadata: `FailureClass` (pick from the ValidateSet --
   if none fits, prefer `unknown` over inventing a new class without
   updating the ValidateSet in `Test.Action.psm1`), `Severity`,
   ordered `SuggestedRecoveries`.
4. Write the Handler body. Use `$c.ExpandVariable` for any
   user-supplied string fields; `$c.Vars` for variable expansion
   context. Return `[bool]`.
5. If the action has a non-trivial failure label (e.g. the YAML field
   names the target), add a `FailureLabel` script block.
6. If the action replaces a deprecated action name, add the old name to
   `Aliases` so existing sequences keep resolving.
7. If the action waits on text, or saves its own failure screenshot, set the
   matching engine flag (`UsesWaitSignals` / `CapturesOwnFailureScreenshot`).
   Both default to `$false`, and an action that needs one but omits it still
   passes and still fails -- it just loses the annotation or the frame.
8. Declare `ReplaySafety`. Ask what a second run does on top of the first
   attempt's leftovers: nothing but spend time (`observe`), re-type over them
   (`input`), or change state that outlives the step (`state-changing`). When in
   doubt, pick the less safe class; omitting it leaves the action `unclassified`.
9. In the same change, update the `action` enum in
   [`framework/runner/schemas/sequence.schema.yml`](../framework/runner/schemas/sequence.schema.yml).
   Add an `if` branch for the fields of the action. Update the property name enum in
   [`framework/runner/schemas/actions.schema.yml`](../framework/runner/schemas/actions.schema.yml).
   Add an entry to
   [`framework/runner/sequences/actions.yml`](../framework/runner/sequences/actions.yml).

   Add a `### <action>` section under [Action reference](#action-reference). Update the
   requirements table in [test-harness.md](test-harness.md#42d38664-0013) and its
   translation. If the action has an alias, include it in the two enums and `actions.yml`.
   Give the alias in the section for the action.
   [`Test.SequenceCatalogParity.Tests.ps1`](../framework/runner/modules/Test.SequenceCatalogParity.Tests.ps1)
   fails until all entries agree with the registry.

No edit to `Test.SequenceEngine.psm1` is required for the registry path --
the engine discovers the registration via `$global:YurunaSequenceActions`.

---

<a id="428e4df6-002f"></a>

## Yuruna.Host contract

Actions for the VM lifecycle, snapshots, screen I/O, networks and proxies use the host
driver in [`framework/host/<short-host>/modules/Yuruna.Host.psm1`](../framework/host).
These actions do not call Hyper-V, virsh or utmctl directly. The driver exports a fixed
set of functions. The engine selects the driver with `Initialize-YurunaHost` in
[`Test.HostContract`](../framework/runner/modules/Test.HostContract.psm1). See
[Test harness architecture](test-harness.md#yurunahost-contract) for the full list.

Below are the contract functions whose **per-host behavior diverges in
operationally significant ways** -- where a sequence author needs to
know what happens on each host.

<a id="428e4df6-0030"></a>

<a id="save-vmdisksnapshot--rename-vm"></a>

### `Save-VMDiskSnapshot` + `Rename-YurunaVM`

Backs the [`saveDiskSnapshot`](#savedisksnapshot) action. Two
operations run in sequence through the shared save
(`Invoke-YurunaDiskSnapshotSave`): move the VM out of the `test-*`
namespace so it survives the next cycle's cleanup sweep, then capture a
disk-only snapshot under that final name. The rename is **part of the contract** -- calling the
contract function commits to both legs and returns `$false` if either
fails, after renaming the VMs back.

<a id="428e4df6-0031"></a>

#### Hyper-V -- full support

- **Snapshot:** stop VM (`Stop-YurunaVM` graceful, `Stop-YurunaVMForce` fallback
  that escalates to killing `vmwp.exe`), drop any prior disk-only snapshot with
  the same ID, then call `Hyper-V\Checkpoint-VM` on the offline guest. With
  no RAM to capture, the resulting `.avhdx` differencing disk + `.vmrs`
  pair is effectively a disk-only snapshot.
- **Rename:** `Hyper-V\Rename-VM -Name <old> -NewName <id>` followed by
  `Hyper-V\Move-VMStorage -DestinationStoragePath
  <VirtualHardDiskPath>\<id>\`. The storage move is essential --
  Hyper-V's rename only touches the registry, leaving VHDX files at the
  old path. Without the move,
  [`Remove-OrphanedVMArtifact.ps1`](../framework/host/windows.hyper-v/Remove-OrphanedVMArtifact.ps1)
  on the next cycle would reclaim the orphan dir and kill the persisted
  snapshot.

<a id="428e4df6-0032"></a>

#### KVM (Ubuntu / libvirt) -- full support

- **Snapshot:** stop VM, drop any prior snapshot with the same name,
  `virsh snapshot-create-as --atomic --domain <id> --name <id>` on the
  offline domain. `--atomic` rolls back partial snapshots on failure.
- **Rename:** `virsh domrename <old> <new>` (libvirt >= 1.2.19;
  available on the Ubuntu baseline). Followed by:
  - `Rename-Item ~/git/yuruna/data/vms/<old>/` -> `<new>/`
  - Per-file rename for files whose basename starts with `<old>`
    (qcow2, seed.iso, autounattend.iso, nvram), so `ls` is
    self-consistent.
  - `virsh dumpxml | <path replace> | virsh define` to fix
    `<disk source file=...>` references that still point at the old
    dir.

  The XML rewrite uses literal string `Replace` on `$oldDir` and
  `"$VMName."` (with the trailing dot to bound the match). Safe for the
  cloud-init naming convention the test harness uses; would over-replace
  if a guest's name were a substring of an unrelated XML token.

<a id="428e4df6-0033"></a>

#### UTM (macOS) -- full support via plist surgery

UTM has no first-class rename API, and macOS 26 builds mark the
AppleScript `name` property of `virtual machine` as read-only, so
Rename-YurunaVM performs direct on-disk surgery while UTM is offline:

- **Snapshot:** stop VM (`utmctl stop`), 2-second settle pause (QEMU
  helper can keep the qcow2 open briefly), then for each `*.qcow2`
  under `~/.yuruna/guest.nosync/<vm>.utm/Data/`:
  `qemu-img snapshot -d <id>` (idempotent overwrite) followed by
  `qemu-img snapshot -c <id>`. Multi-disk VMs get the same id on every
  disk so [`Restore-VMDiskSnapshot`](#restore-vmdisksnapshot) reverts
  them as a group.
- **Rename:** with UTM quit, `killall cfprefsd` to drop the
  preference daemon's cache; renames `~/.yuruna/guest.nosync/<old>.utm`
  -> `<new>.utm` (qcow2 disks + snapshots ride the directory); then
  PlistBuddy sets `:Information:Name` in the new bundle's
  `config.plist`, and both `:Registry:<UUID>:Name` and
  `:Registry:<UUID>:Package:Path` in
  `~/Library/Containers/com.utmapp.UTM/Data/Library/Preferences/com.utmapp.UTM.plist`;
  one more `killall cfprefsd` so UTM re-reads our edits on next launch;
  `open -a UTM`; poll `utmctl` until the new name surfaces.
  `:Registry:<UUID>:Package:Bookmark` is left untouched because macOS
  file bookmarks resolve via catalog inode + volume UUID, so a
  same-volume directory rename continues to resolve to the new path.
  Source VM must be stopped (UTM holds an exclusive lock on the bundle
  while running); `Save-VMDiskSnapshot` stops it before calling.

<a id="428e4df6-0034"></a>

### `Restore-VMDiskSnapshot`

Backs the [`loadDiskSnapshot`](#loaddisksnapshot) action.

| Host | Implementation |
|---|---|
| Hyper-V | Verifies that the disk-only snapshot exists, stops the VM and calls `Hyper-V\Restore-VMCheckpoint`. |
| KVM | Verifies snapshot via `virsh snapshot-info`, force-stops an active domain, confirms `shut off`, then runs `virsh snapshot-revert`. |
| UTM | For each `*.qcow2` in the bundle's `Data/`: `qemu-img snapshot -a <id>`. |

All three leave the VM stopped on return -- callers must explicitly
start the VM again, and gate any SSH/console step on
[`sshWaitReady`](#sshwaitready) because a fresh-from-snapshot boot
re-DHCPs and re-handshakes SSH.

<a id="428e4df6-0035"></a>

### `Test-VMDiskSnapshot`

Probe used by Debug-TestSequence's [`requiresSnapshot`](#requiressnapshot)
warm-path detection: returns `$true` when snapshot `Id` is present on
VM `VMName`, `$false` when it is absent (including when the VM does not exist),
and throws when the hypervisor could not answer, so a caller's indeterminate
branch runs instead of a blip reading as a missing snapshot. It is a thin
reading of `Get-VMDiskSnapshotState`, which answers `present`, `absent` or
`unknown`. Pure read; never stops the VM, never mutates state.

| Host | Implementation of `Get-VMDiskSnapshotState` |
|---|---|
| Hyper-V | Every checkpoint of the VM (`Hyper-V\Get-VMCheckpoint -VMName <name>`) after a `Get-VMState`-not-`absent` guard, matched by name; the listing runs in a bounded call (`Invoke-HyperVLifecycleCmdlet`), as the calls that create and remove checkpoints do, and a listing that fails or does not answer within the cap is `unknown`. When a new checkpoint is not listed at once, the save also reads Hyper-V's own record for the VM's Id while it waits, bounded, for the listing. |
| KVM | `virsh snapshot-list --domain <name> --name` after a `Get-VMState`-not-`absent` guard, matched by name: the list does not depend on the language libvirt reports errors in; a failed listing is `unknown`. |
| UTM | `qemu-img snapshot -l` on every `*.qcow2` in the bundle's `Data/`; all disks must list `<id>` to be `present`. A missing bundle or disk is `absent`; a missing `qemu-img` or a read that did not complete is `unknown`. |

<a id="428e4df6-0036"></a>

<a id="send-text-send-key-send-click"></a>

### `Send-VMText`, `Send-VMKey`, `Send-VMClick`

Back the keystroke and click actions. The mechanism differs sharply
per host (and per the sequence's own `keystrokeMechanism`):

| Host | GUI mode | SSH mode |
|---|---|---|
| Hyper-V | Batched PS/2 scancodes through `Msvm_Keyboard.TypeScancodes`; mouse via VMConnect + `SendInput`. | OpenSSH to the per-host harness key in `data/ssh/`. |
| KVM | libvirt text chords / `virsh send-key` named keys / `virsh screenshot`; mouse through the QEMU monitor (`virsh qemu-monitor-command`). | Same. |
| UTM | VNC first for keys and text, with AppleScript / CGEvent fallback; mouse via CGEvent. | Same. |

The ssh variant of a sequence is a distinct `<name>.ssh.yml` file; the
per-host driver routes the gui vs ssh backend.

<a id="428e4df6-0037"></a>

### Other contract surface

[Test harness -- Yuruna.Host contract](test-harness.md#yurunahost-contract) describes the
functions for each operation. The VM lifecycle functions are `New-YurunaVM`,
`Start-YurunaVM`, `Stop-YurunaVM`, `Remove-YurunaVM` and `Get-VMState`. Image downloads
use `Save-YurunaVMImage` and `Get-YurunaVMImagePath`. Discovery uses `Wait-VMIP`,
`Get-VMIP` and `Get-VMMacAddress`. The guide also covers networks, caching proxy port maps
and the host proxy. For the exact signatures, see each driver in
[`framework/host/<short-host>/modules/Yuruna.Host.psm1`](../framework/host).

---

<a id="428e4df6-0038"></a>

## Naming collisions to watch

`Yuruna.Host` exports `New-YurunaVM`, `Start-YurunaVM`, `Stop-YurunaVM`, `Remove-YurunaVM`,
`Rename-YurunaVM` -- every one of these is also a cmdlet name in Windows'
`Hyper-V` module. Per-guest scripts under
[`framework/host/windows.hyper-v/`](../framework/host/windows.hyper-v) that import
`Yuruna.Host.psm1` AND call those cmdlets directly to drive Hyper-V
must qualify with `Hyper-V\` (e.g. `Hyper-V\Rename-VM -Name ...`).
`Get-VM`, `Set-VM`, `Set-VMMemory`, `Add-VMDvdDrive`, `Enable-VMTPM`
are NOT in `Yuruna.Host`'s exports and remain safe unqualified.

The same hazard reaches into Handler bodies: `Send-VMKey` is also a
platform cmdlet name in some host modules, so a Handler calling host
I/O must qualify with `Test.SequenceEngine\` (e.g.
`Test.SequenceEngine\Send-VMKey`). The rule extends to `New-YurunaVM` /
`Start-YurunaVM` / `Stop-YurunaVM` / `Remove-YurunaVM` and any other contract export
whose unqualified name collides with a platform cmdlet.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
