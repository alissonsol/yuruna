<a id="42820e91-0001"></a>

<a id="failure-record-schema"></a>

# Failure records and remediation

When a sequence step fails (or the engine crashes mid-step), the runner
writes `$YURUNA_LOG_DIR/last_failure.json` and emits one `step_failure`
NDJSON line into `cycle.events.ndjson`. Both come from one builder --
[`New-SequenceFailureRecord`](../framework/runner/modules/Test.SequenceFailureState.psm1)
in the slot-owning module -- so the record and the event stream cannot
drift on classification or fields. The
[remediation dispatcher](#remediation-dispatcher) routes on `failureClass`; the
class/severity/recovery vocabulary comes from each verb's registration
(see [action handler contract](test-sequences.md#428e4df6-0029)).

The slots that record lands in are a **shared, cross-module store**, not a
per-module `$script:` variable. The engine's verb handlers and the SSH/OCR
handlers in `Test.SequenceHandler` must read and write the same failure
slots, but a PowerShell `$script:` variable resolves to the module that
*defined* it -- a handler in `Test.SequenceHandler` writing
`$script:WaitForTextMatchedFailurePattern` would land in a scope the engine
(`Invoke-Sequence`) never reads, and the signal would silently vanish, with
an installer crash then mis-classified as a plain timeout. Anchoring the
slots in one `New-YurunaRegistry`-backed store instead (an eviction-safe
`$global:` ordered hashtable, surviving `-Force` re-imports) lets every
module share one object: each does `$script:Fail = Get-SequenceFailureState`
once and then reads and writes `$script:Fail.<slot>`. This is also the
prerequisite that lets verbs like `retry` and `recoverFromSnapshot` migrate
out of the engine without losing their failure-state coupling.

The record is written to the shared log root, and every sequence start clears
it there so one sequence's step location can never be reported as the next
one's. Each writer therefore also mirrors it under the running cycle's folder
(`Copy-CycleFailureRecord`) the instant the failure is classified: on a host
that runs several guests per cycle and does not stop at the first failure,
that clear falls between a failing guest's record and the end of the cycle,
so the root copy is routinely gone before the notifier, the warm-resume
checkpoint or the remediation dispatcher ever reads it.

Two copies are written, not one. `<cycleFolder>/last_failure.json` describes
the cycle. `<cycleFolder>/<vmName>/last_failure.json` describes one guest, and
is written whenever the record names a VM; the guest identity comes from the
record's own `vmName`, so a bootstrap, planner or host-stage failure that names
no guest writes the cycle copy alone. Two guests failing in one cycle keep
separate records, and a consumer that names its guest (`Get-FailureEventData
-VMName`) reads that guest's copy first and refuses a shared copy that names a
different guest -- so a guest whose own failure produced no record is reported
as `unknown` rather than inheriting its predecessor's cause. A record naming no
guest is host-level and is still offered to everyone. The manifest catalogs the
cycle copy as kind `failure` and each guest copy as `failure-guest`.

`Stop-LogFile` refreshes the mirrors from the root on a non-pass outcome -- the
root carries any enrichment written after the record first landed -- and removes
every copy on a pass, since a cycle recovered by a warm resume has no failure of
its own. A root copy older than a mirror is never copied over it: it belongs to
an earlier run.

<a id="42820e91-0002"></a>

## `last_failure.json` (schema v2)

In `YURUNA_RESULT`, `failureClass` gives the class of the automation failure.
For example, if `Complete-YurunaRun` gets no result, `failureClass` is `unknown`.
The `canonicalFailureClass` field gives the equivalent class for the runner.

The table shows the sequence of top-level fields in `last_failure.json`.

| Field | Type | Notes |
|---|---|---|
| `schemaVersion` | int | `2`. Readers branch on this. |
| `stepNumber` | int | 1-based position of the failing step (the outer step for a retry-exhausted failure). `0` on a crash before any step. |
| `totalSteps` | int | Steps in the sequence. |
| `action` | string | Human failure label. For retry-exhausted, already wrapped `retry exhausted (N attempts): ...`; for a crash with no label, `engine crash: <message>`. |
| `description` | string | The step's `description:`. |
| `vmName` / `guestKey` | string | Failing guest identity. |
| `timestamp` | string | UTC `yyyy-MM-dd HH:mm:ss`. |
| `failureClass` | enum | Machine-routable class. The canonical set lives in [`Test.FailureTaxonomy`](../framework/runner/modules/Test.FailureTaxonomy.psm1) (one source of truth for the verb `ValidateSet` and the event-schema validator). Guest/sequence classes come from the failing verb's registration; `unknown` when the verb is unresolved; `pattern_matched_failure` when `Wait-ForText` short-circuited on a hard-block pattern; the host infra classes `provisioning_failure` / `bootstrap_sync` / `plan_invalid` / `image_media_required` / `network_timeout` / `hypervisor_unresponsive` come from the runner's infra stages (see [Infra-stage records](#infra-stage-records)). |
| `docUrl` | string | Where the class's meaning and first check are documented: the failure schema's link with the class's anchor, as in `https://yuruna.link/42820e91#failure-class-network_timeout`, the [class table](#why-each-infra-failure-class-exists) row the Yuruna hosts dashboard also links to; the schema itself for a value outside the taxonomy. Mirrored on the event. |
| `severity` | enum | The verb gives `hard` or `soft`. If the runner cannot identify the severity, `severity` is `unknown`. |
| `suggestedRecoveries` | string[] | Verb's `SuggestedRecoveries` (always a JSON array, never `null`). |
| `actionVerb` | string | The failing verb name (`script_error` for an unattributed crash; the stage name for an infra record). |
| `reason` | enum | `step` (step failure), `crash` (engine failure during a step), `infra` (host stage failure), or [`watchdog_kill`](#42820e91-000b) (the watchdog stopped the inner runner). |
| `classificationSource` | enum | How `failureClass` was derived: `verb-registry`, `pattern-match` (a hard-block OCR pattern reclassified the step), `unresolved-verb` (`unknown` only because the verb carries no registration -- register it, don't escalate), `handler-exception` (the step's handler threw: the step failed like any other, so a `retry` around it ran it again, and the class is `unknown` because the exception says nothing about the verb's own class), `deploy-result` (an ssh verb read the guest's `YURUNA_RESULT` line: a deploy entry point or an example workload named its own failure class, which replaces the verb's `script_error`), `crash`, `infra-stage` (a runner infra stage), or `synthetic` (a watchdog-synthesized record). Lets a consumer distinguish a genuinely-novel cause from missing metadata. |
| `sequenceName` | string | Failing sequence's filename stem (no `.yml`) -- first-class identity for routing and repro (the path is still under `context.sequencePath`). |
| `stepInvocationId` / `sequenceInvocationId` | string | Failed outer invocation identities, shared with that step's events. A failed retry retains its wrapper's IDs. Empty when a crash or infrastructure failure occurred before an invocation existed. |
| `originatingStepInvocationId` / `originatingSequenceInvocationId` | string | Failed leaf identities when a retry propagates an inner failure, joining its fetch evidence and progress advisory. Otherwise the failed invocation's own IDs, including when an outer handler throws a distinct error. |
| `repro` | object | Ready-to-run reproduction; see [repro](#repro). |

With `YURUNA_SECRET_FILTER=1` the record's strings are filtered for the
secrets the process resolved before the record is written. A workload
session shows a filtered view of the record through `workload_failure` (the
class, the step, `context.stepFailurePhase`, `context.fromStep` and the cause
detail) and never the file itself.

<a id="42820e91-0003"></a>

### `repro`

A reproduction an operator or autonomous remediator can run without reconstructing arguments.

| Field | Notes |
|---|---|
| `command` | `pwsh operate/Debug-TestSequence.ps1 -SequenceName <name> [-GuestKey <k>] [-VMName <vm>] -LogLevel Debug`. Re-runs the failing sequence (and its dependency chain) deterministically. It deliberately **omits** `-StartStep`: `stepNumber` / `resumeFromStep` are **file-local** (1-based within this sequence file), but `Debug-TestSequence -StartStep` is **chain-global**, so a naive `-StartStep` would mis-target a leaf that still has an unbuilt baseline. |
| `runnerScript` / `entrypoint` | `operate/Debug-TestSequence.ps1` / `Debug-TestSequence`. |
| `sequenceName` | Same as the top-level field. |
| `resumeFromStep` | The file-local failing step. Safe to pass as `-StartStep` only when the sequence has no unbuilt baseline (the warm / `requiresSnapshot` path, or a baseline-less sequence). |

<a id="42820e91-0004"></a>

### Replay-boundary + inner-cause fields

These appear on **both** step and crash records (a crash after step N began still has a safe replay boundary and, if it bubbled through an exhausted `retry`, an inner cause worth routing on):

| Field | Type | Notes |
|---|---|---|
| `lastSucceededStepNumber` | int | Last successful step number. Step N succeeded; the failure landed on N+1. A "what's safe to replay past" marker, not an auto-resume pointer. |
| `stepEffect` / `stepEffectSource` | string / string | What the failing step is proven to have done to the guest: `none-proven` when its own handler showed that nothing ran, with how it knows -- `address-unresolved` (no address was discovered and ssh itself failed, so no session opened), `no-source-served` (the fetch wrapper reported that no source served its script) or `web-not-dispatched` (a page step ended before it handed the browser anything that changes the page) -- else `unknown` and `''`. Only the failing step's own proof counts, so a `retry` wrapper never inherits one from a step inside it, and a matched failure pattern or a thrown handler leaves it `unknown`. Crash records carry `unknown`. Mirrored on the event. Warm resume replays a `none-proven` step where it failed ([rewind](#42820e91-0010)); a proven page step that needs an open page (every page verb but `webOpen` and `webClose`) is still not replayed in place, because its page closed with the failed run. |
| `innerActionVerb` / `innerFailureClass` / `innerSeverity` / `innerSuggestedRecoveries` | string / string / string / string[] | Set only when the failure bubbled through an exhausted `retry`; carry the deepest inner verb's classification so a remediator routes on the inner cause rather than the outer `retry_exhausted`. The [dispatcher](#remediation-dispatcher) routes on `innerFailureClass` when the outer class is `retry_exhausted` and an inner handler exists. `null` (array empty) otherwise. |

<a id="42820e91-0005"></a>

### `context`

| Field | Notes |
|---|---|
| `hostPlatform` | e.g. `host.windows.hyper-v`. |
| `matchedFailurePattern` | The hard-block pattern `Wait-ForText` matched, or `null`. |
| `stepFailurePhase` | Which part of a wait-then-type step failed: `wait` (the screen never showed what the step waited for), `input`, or empty. A step that failed in its wait is filed as `ocr_timeout` whatever class the verb registers, because the verb's class describes the part after the wait: a `passwdPrompt` whose prompt never appeared is not a rejected password. A `tapOn` whose click failed after its label was found is `input` and is filed as `host_io_blocked`, with the recoveries `inputText` registers, unless the fault is deterministic. |
| `fromStep` | Step records only: the sentence the failed step was generated from, with secret values and extension calls shown as `***`; `''` for a step that no sentence generated. When a `retry` fails the record describes the `retry` step, so the value is that step's. |
| `sequencePath` | Path of the failing sequence YAML. |
| `cycleFolder` | The cycle's stable identity (step failures only) -- the same value the NDJSON stream stamps, so this file joins to the event stream and resolves to the folder on disk. |
| `nestedNode` | The nested run the record was written in (step failures only): the folder under the cycle's `nested/`, named for the host action's stage and the sequence it ran, as in `initialize-lab_workload.guest.ubuntu.server.24.amisad-core.deploy`. Lab stages share one VM name and one start sequence, so this is what says which stage failed. `''` for a run that is not nested. |
| `failureScreenshotPath` / `failureOcrPath` | Cycle-dir-relative names of this failure's screen evidence (step failures only). **Absent** unless the artifact exists and was last written after the failing step began: both are sticky per-VM files that only the screen-reading verbs rewrite, so a failure in a verb that reads no text would otherwise point at an earlier step's screen. A reader follows these; nothing audits them, so a present name is a claim the record has to be able to keep. |
| `staleEvidence` | Each artifact dropped from the two pointers above, named with how many seconds before the failing step it was last written; `[]` when none was. The file is still in the cycle folder under that name, so evidence belonging to an earlier step stays findable while the pointers stay trustworthy -- and an absent pointer is never read as "no screen evidence exists at all", which is a different fact with a different next step. |
| `causeDetail` | Step records only: `{ ocrTail, patternsSought }` -- the freshest on-screen OCR text (bounded tail, <=1200 chars) and the patterns the wait was seeking at the failure site. Lets a consumer see the runtime cause behind a verb-static `failureClass`. Mirrored flat on the event as `causeOcrTail` / `causePatternsSought`. `patternsSought` is recorded on every timed-out wait, including one whose console never showed readable text. Also carries `freshWindowNearMiss`, `closestOnScreen`, `consoleFlood`, `consoleStaticSeconds`, `blankScreenSeconds`, `guestLivelock`, `consoleSecondOpinion`, `installerStage`, `installerStageUnchangedSeconds`, `pauseBeforeStepSeconds`, `pauseReleasedAtUtc`, `vmState`, `vmStateWaitedSeconds`, `vmStateRequestedAtUtc`, `firstGuestSilenceUtc`, `firstGuestSilenceSource`, `launcherRejection`, `aptIndexMismatch`, `aptUpdateStall`, `hostInputFault`, `guestKernelFault`, `retryExhausted` and `web` (below). |
| `crash` | Crash records only: `{ error, origin, stack }`. |
| `dependencyFailures` | Optional infra evidence for unavailable lab services. Lab-health entries include area, attempted and last known addresses, last success, detail and pool discovery outcome. Stash preflight entries include area, address, endpoint, source, outcome, detail and retry attempt. Discovery HTTP responses remain available to distinguish missing registration from an unreachable service. Mirrored as `dependencyFailures` on the event. |
| `hostMemory` | Infra records only, and only when the host driver could measure the machine: `{ availableMb, committedBytes, commitLimitBytes, commitAvailableBytes, source }`. A VM's startup memory is charged against the system commit limit -- physical memory plus the current page-file size -- and not against free physical memory, so a provisioning refusal is explained by the commit figures while free physical memory can be at its highest in the same instant. **Absent** when nothing measured, never zeroed: a zeroed block reads as a machine that was measured and found empty, which is a different fact with a different next step. Mirrored flat on the event as `hostAvailableMb` / `hostCommittedBytes` / `hostCommitLimitBytes` / `hostCommitAvailableBytes`. |
| `hostStorage` | Optional infra storage evidence: `{ allowed, status, reason, timestamp, source, errorCode, volumes, vms }`. Volume rows retain caller-available bytes and required bytes on the actual runtime/configuration and VHD volumes; VM rows retain startup requirements, allocated runtime-file bytes, extra disk allowances, and bounded VHD/checkpoint footprint evidence. `status` is `ready`, `insufficient`, or `unknown`. Unavailable readings remain `null`, never zero; the block is absent when no probe ran. The event carries the same nested object as `hostStorage`. |

<a id="42820e91-0006"></a>

#### `causeDetail` fields that describe the screen

The independent console check bypasses the viewer. Hyper-V compares two WMI
thumbnails without using VMConnect. UTM requests two full frames over separate
QEMU VNC connections without using the UTM window. Downsampling can hide small
changes, and a blinking cursor can change a frame while the guest is stalled.
Use the comparison alongside the other measurements to judge guest progress.

| Field | Notes |
|---|---|
| `freshWindowNearMiss` | Set when a `freshMatch` wait timed out on text the OCR engines DID read but that had scrolled above the tail window; names the engine, the pattern and how many lines above. `[]` covers three unrelated screens -- no window was in force, the window covered the whole frame, or the text was genuinely nowhere on it -- so it is never on its own evidence that nothing resembled the pattern. Read it with `closestOnScreen`. |
| `closestOnScreen` | For each OCR engine and each pattern the wait sought, the line on the final frame that came closest and how close, as the percentage of normalized pattern characters that lined up (a match needs 85%, measured on the same canonical form the matcher uses, so OCR character confusion costs nothing). A high percentage means the text printed and the read of it fell short -- look at the capture or the matching tolerance; a low one means the screen was showing something else, so the guest never printed it. Three states, on the same discipline as `consoleFlood`: the lines, when the scan ran and found some; `[]` when it ran and nothing on the frame resembled the pattern; `null` when it never ran -- a wait that ends on a failure pattern returns the moment the pattern matches, and a failure outside a wait has no frame of its own. An empty list is a reading of the screen; `null` is the absence of one, and only the first supports a conclusion. For `tapOn` each line lists, for one label, the closest words read (up to five, at 60% or more), or says that none came close or that no words were read; further lines name a label that matched fewer times than `nth` asked, and a last read that failed. |
| `consoleFlood` | Set when the console filled with one repeating line while the wait was seeking its pattern; carries the dominant line and its share of the screen. `''` when the screen was not repetitive. `null` when the wait confined its match to the console tail (`freshMatch`): that path reads the same frames but runs no flood check, so the field says "not looked at" rather than "not repetitive". |
| `consoleStaticSeconds` | The longest run, in seconds, that the console CONTENT did not change during the wait. Repetition is counted within a single frame, so a wall of text that scrolled by earlier and then stopped reads as a flood -- this is what tells the two apart. A high value means a guest that is waiting, not one that is working, and a guest that is waiting can often be unblocked by answering it. `0` when the screen kept moving, and `null` when the wait confined its match to the console tail (`freshMatch`) and never measured it -- `0` is a reading, `null` is the absence of one, and only the first supports a conclusion about the guest. For a `freshMatch` timeout the screen evidence is `freshWindowNearMiss` and `ocrTail` instead. |
| `blankScreenSeconds` | Seconds the console had read blank -- no OCR engine found any text -- when the wait ended; `0` when its last frame carried text. A blank console leaves `ocrTail` empty and `consoleStaticSeconds` unmeasured, since both read text, so this is the field that says the screen went black rather than that nothing was compared. Mirrored on the event as `causeBlankScreenSeconds`. On a step declared `expectBlankConsole: true` the no-text repair does not run, so a capture feed that stayed blank to the timeout is recorded here rather than repaired. |
| `guestLivelock` | The hypervisor's view of the guest when the wait ended, from the host sampler's recording: `{ verdict, livelockedSeconds, minimumSeconds, virtualProcessors, guestRunPercent, hypervisorRunPercent, interceptsPerSecond, dominantIntercept, interceptBreakdown, sampleCount, newestSampleUtc, reason }`. `verdict` is `livelocked` when every vCPU sat at least 80% busy with the hypervisor holding at least 88% of that time for `minimumSeconds` (300), `not-livelocked` otherwise, and `unavailable` when the recording had no recent readings for the VM. `interceptBreakdown` averages the per-cause intercept rates over the run, highest first, and `dominantIntercept` names the top one. `null` when the host keeps no recording (every host but Windows, or sampling turned off): not measured, which is not the same reading as measured and found running. On macOS UTM, a login wait inside a cold-restart retry can instead record a display verdict with the same fields: `livelocked` after 300 seconds of QEMU's `Display output is not active.` with a `guest-wedged` console probe, no processor readings, and a `reason` naming that evidence (see [retry](test-sequences.md#428e4df6-001c)). A `livelocked` verdict with processor readings files the step as `guest_kernel_stalled`; the display verdict, which has none, leaves the verb's class. Mirrored on the event as `causeGuestLivelocked` / `causeGuestLivelockedSeconds`. |
| `guestKernelStallEnd` | Why a wait that ends on a livelock ended before its deadline on a wedged guest kernel, though `guestLivelock` was not `livelocked`: `{ basis, processors, noInterruptsServicedSeconds, noInterruptsServicedSinceUtc, kinds, outputStaticSeconds, recorderUploadAgeSeconds, waitedSeconds }`. Every such end needs a kernel fault report that reached the serial console after the wait began (`kinds`, read as `guestKernelFault.serial` reads it). `basis` names the rule that held with it: `no-interrupts-serviced` when a vCPU has serviced no interrupt for at least 180 seconds (`processors` lists each, and the next two fields describe the longest run, from `guestLivelock.processorWindow`); otherwise `guest-silent` when the console's text has stayed unchanged (`outputStaticSeconds`) and the guest recorder's upload has not reached the host (`recorderUploadAgeSeconds`, by the host's clock) for at least 180 seconds each, in which case `processors` is empty and the two fields after it are `null`. Both silence readings are kept under either basis, `null` when not measured; a wait whose caller names no recorder upload never ends as `guest-silent`. `waitedSeconds` is how long the wait ran. Only the Windows Hyper-V driver offers the live serial reading both rules need, so no other host ends a wait this way. A wait that ended so files the step as `guest_kernel_stalled`. `null` when the wait did not end so. |
| `guestDisplayStallEnd` | Why a login or untyped first-login password wait that a cold-restart `retry` runs ended before its deadline on a display that stopped presenting frames: `{ driver, reports, firstUptimeSeconds, lastUptimeSeconds, spanSeconds, newestRecordUptimeSeconds, consoleUnchangedSeconds, text, waitedSeconds }`. It needs at least six page-flip timeout reports from `hyperv_drm` or `virtio_gpu` that reached the serial console after the wait began (read as `guestKernelFault.serial.displayStall` reads them), spanning at least 20 seconds (`spanSeconds`), the newest within 30 seconds of the newest record of the same boot (`newestRecordUptimeSeconds`), and the console's text, or its blank run, unchanged for at least 30 seconds (`consoleUnchangedSeconds`). The DRM core waits ten seconds for a flip and a stalled commit prints two lines, so six are three commits in a row that never reached the screen. Only the eligible waits the retry hands down end this way. The retry cold-restarts the guest and replays from login; a password prompt that has started typing never permits that restart. The confirming entry ends the retry block, so later failures cannot replay a committed password. Every other wait keeps the stall as a diagnostic. It is no kernel fault. A wait that ended this way files as `guest_display_stalled`, including after the bounded cold-restart attempts are exhausted. `waitedSeconds` is how long the wait ran. `null` when the wait did not end so. |
| `consoleSecondOpinion` | The independent host-side console probe taken after capture repair was exhausted: verdict, explanation, and available measurements. On UTM these include the VM state, VM-specific QEMU PID and VNC port, two direct-frame hashes, CPU samples, interval, and observation time. Missing readings remain null. `guest-wedged` describes unchanged output with a busy emulator; it does not identify a kernel or hypervisor defect, and CPU activity without readable frames cannot clear the capture path. The object survives retry exhaustion and nested failures and is also retained with attempt evidence. It is not permission for an arbitrary workload restart. |
| `installerStage` / `installerStageUnchangedSeconds` | The last `start:` or `finish:` marker for a substantive Subiquity Install or Mirror stage visible during this wait, and seconds since that marker changed. Network update chatter is excluded. This records the last observed marker, not proof that its command is still running. `''` / `0` when no stage was seen. Mirrored on the event as `causeInstallerStage` / `causeInstallerStageUnchangedSeconds`. |
| `progressAdvisory` | Independent observations: `outputStaticSeconds`, `heartbeatAgeSeconds`, SSH responsiveness, `clockWarnings` and an advisory verdict. `sshResponsiveness` is `unresponsive` when the harness killed the evidence client or when the client itself reported a dead path (exit 255 with a connect timeout, no route, an unreachable network, a refusal or a name that did not resolve); it is `unavailable` only when no transport was measured. `clockWarnings` lists the codes the clock analysis of the step's recorder samples raised (for example `cpu-idle-exceeds-boot-uptime`), and a nonempty list adds the `guest-clock-anomaly` signal, which is evidence about the guest's time base and never a stall signal on its own. `kernelFaults` lists the kinds counted for the step, those in `causeGuestKernelFault`, and a nonempty list adds the `guest-kernel-fault` signal, likewise listed and never scored: a report that reached the console says the kernel saw a stall, not how long the guest stopped, and `clock-jump` says the guest's time base moved, not that the guest stopped. `noInterruptsServicedSeconds` is the longest run of any processor that serviced no interrupt in the failed wait's `guestLivelock.processorWindow`, `null` when no host recording read the processors, and a run of at least 60 seconds adds the `no-interrupts-serviced` signal: healthy processors show such a run for a sample interval or two, so it names a processor the guest kernel stopped servicing before the window's own 120-second list or the livelock verdict does. It is listed only and left out of the verdict, which reads as it would without it. At least two sustained stall signals yield `progress-suspect`; absent measurements stay null/unavailable. Output is observed during tail-confined waits too, without enabling their disabled recovery signals. `automaticRecoveryAllowed` is always false. |
| `pauseBeforeStepSeconds` | Seconds an operator hold ran, when one was released before the failing step. The pause gate holds the runner and not the guest, so a prompt the guest printed once during the hold is off the screen the resumed step then has to read -- which looks identical to a prompt that never printed. `0` when there was no hold. |
| `pauseReleasedAtUtc` | When that hold ended, so it can be placed against the step's own start. `''` when there was no hold. |
| `vmState` / `vmStateWaitedSeconds` / `vmStateRequestedAtUtc` | Set by `stopVM` and `startVM` when the guest never reached the stopped state: the state the host reported when the wait gave up, how long it waited, and when the shutdown was requested. The class is then `vm_not_stopped`, and the event carries `causeVmState` and `causeVmStateWaitedSeconds`. A `startVM` step with `installPowerOff` waits for an install's own power-off and requested no shutdown, so when the power-off never comes it keeps the verb's `provisioning_failure`. `''` and `0` otherwise. |
| `firstGuestSilenceUtc` / `firstGuestSilenceSource` | The earliest moment in the current sequence at which the guest stopped answering, and the mechanism that saw it: an SSH transport dropped mid-command, typed input the console never acknowledged, a diagnostic no rung could reach, or a shutdown request the guest ignored. Set once per sequence by the first observer and never cleared by a later step, so a record names the first symptom rather than the step that finally gave up. `''` when nothing observed a silence. |
| `launcherRejection` | Set by `fetchAndExecute` when the guest launcher (`yfe --gui`) refused the typed compact envelope, read from the record the launcher leaves under the envelope digest: `{ code, attempt, receivedChars, expectedChars, receivedSha256, expectedSha256, payloadState }`. Every refusal comes before the payload runs, so the class stays the matched failure pattern while this names what the keyboard delivered: one more received character than typed is a key that repeated. A `YFE_GUI_ENCODING` or `YFE_GUI_DIGEST` refusal with `payloadState` `NOT_PREPARED` is typed once more within the step, and a `retry_attempt` event with `stack` `gui-envelope` records it; `attempt` names the attempt this refusal ended. `null` when the launcher refused nothing or predates the record. Mirrored on the event as `causeLauncherRejection` (the code, `''` when none). |
| `retryExhausted` | The last guest retry that gave up anywhere in the failing step's execution log, read when the runner's failure path finds the step's own log (`executionLog.state` `current`): `{ label, outcome, url, httpStatus, rc, attempts, maxAttempts, windowSeconds, elapsedSeconds, atSeconds, logEndSeconds }` from that retry's `YURUNA_RETRY` outcome record ([retry telemetry](#42820e91-0011)). `outcome` is `exhausted` when the retry's attempts or window ran out and `permanent` when its classifier stopped it, as on a `404`. `url` (scheme, host and path) and `httpStatus` (the re-probed status, `0` for no answer) come only from `curl_retry` and `wget_try`; a field the record lacks is `null`. The OCR tail shows the same URL and status as the camera read them, which a search for the host or the status misses; this field names them as the guest printed them. The script can continue after a failed retry and fail later for another reason. For example, if the mkcert download fails, `framework/guest/shared/ubuntu.k8s.sh` uses apt. `atSeconds` and `logEndSeconds` tell the two apart: they are the wrapper's stamps, in seconds since it started, on the outcome record and on the log's last stamped line, and a retry that ended the step gave up within seconds of the log's end. A nested log holds each line twice, stamped by both wrappers, and `atSeconds` takes the later stamp, the outer wrapper's, whose clock also stamps the log's last line. Both are `null` in a log without stamps. Failures that one upstream outage ended read as one when a reader keeps the records whose `atSeconds` is within seconds of `logEndSeconds`. Absent when no retry gave up or the log is not the step's own. The `step_failure` event has been sent before the log is read, so the failure's `remediation_recommended` event carries it as `causeRetryExhausted`. |
| `aptIndexMismatch` | Set by `sshFetchAndExecute` when apt reported an index that disagrees with its `InRelease` (`File has unexpected size` or `Hash Sum mismatch`): `{ kind, url, receivedBytes, expectedBytes, server, releaseFileCreated, occurrences, proxyCopy, proxyPurgeStatus }`, from the last such line, which is the attempt the step failed on. `server` is the address and port apt named, which is the caching proxy when the fetch went through it; `proxyCopy` and `proxyPurgeStatus` are what `apt_retry` reported of the proxy's stored copy and of the `PURGE` it sent (see [Healing an apt index](network.md#4220a755-005e)). The class stays `script_error`, because the script did fail; this field says the fix is in the cache or at the origin. `null` when apt reported no such line. Mirrored on the event as `causeAptIndexMismatch` (the URL, `''` when none). |
| `aptUpdateStall` | Set by `fetchAndExecute` and `sshFetchAndExecute` when `apt-get update`, the one call the guest update scripts bound (see [Bounding apt-get update](network.md#4220a755-0006)), failed after `apt_retry`'s per-attempt bound killed at least one of its attempts: `{ stalledAttempts, maxAttempts, boundSeconds, rc, server, pendingSources, failedSources, summary }`. `stalledAttempts` lists the attempts the bound killed and `rc` is the last one's exit (`124`, or `137` when the kill backstop fired). From the guest's own output, `pendingSources` names each `InRelease` (host, path and suite) whose last line in the last killed attempt was `Ign` -- still being fetched when the bound fired -- and `failedSources` each one that ended `Err`; `server` is the address and port apt named for a failure, which is the caching proxy when the fetch went through it, so this field alone cannot tell a stalled origin from a stalled proxy. At the console the record is first built from the screen, which yields only the stall lines: a hostname read through OCR can be damaged, so the sources and the server stay empty there until the guest's own log of the same invocation (`last-fetch-and-execute.log`, read after the event is sent) replaces the reading in this file. `summary` reads `attempt 1,2 of 2 killed at 300s (rc=124) via <server>; pending <sources>; failed <sources>`. The class stays the matched failure pattern. `null` when no attempt was killed or a later attempt succeeded: `apt_retry` prints nothing on success, so a kill counts only when it hit the call's last attempt or `apt_retry`'s closing line for the update follows it, and on the screen, which shows neither that line nor the attempt banners, only a kill of the last attempt counts. Mirrored on the event as `causeAptUpdateStall` (the summary the record was built with, `''` when none). |
| `installerFailure` | What an Ubuntu installer that failed during the step reported through the seed's [error-commands upload](vmconfig.md#429f3d06-002f), from the newest bucket written since the step started: `{ kind, summary, missingPackages, lines, artifacts }`. `kind` is `package-index-inconsistent` (the apt index requires packages it does not carry, named in `missingPackages`), `apt-unreachable` (apt could not connect; `summary` names the endpoint, which is the caching proxy when the install went through it), `apt-fetch-failed`, `apt-error`, or `unclassified` (apt stated nothing, as when storage failed first). `lines` holds apt's own words and `artifacts` the bucket's path under the host service. The event carries `causeInstallerFailure`, including on the `initialize-lab` infra event a lab stage sends. `null` when no installer reported a failure. |
| `loginEcho` | The user name the guest's `login` refused with keystrokes missing, read when a console wait failed (`waitForText`, `waitForTextWithNudge`, `waitForAndEnter`, or a `passwdPrompt` still waiting for its prompt, before it typed): `{ expected, received, source, lostLeadingCharacters }`. `expected` is the sequence's `username` variable, which step descriptions already show. `source` `serial` reads `login`'s own `FAILED LOGIN <n> FROM <tty> FOR <name>,` lines on the serial console after the step's mark (Hyper-V only), where the newest refusal decides; `ocr` reads, on the wait's last screen, each `<host> login: <name>` echo followed by `Login incorrect`, so an OCR misreading of a name `login` accepted is never reported. A refusal stops counting once `login` accepted a name after it: on the serial console, `login`'s `pam_unix(login:session)` line; on the screen, a shell prompt (`<user>@<host>:`). A later attempt that sent the name intact therefore records nothing, whether `login` accepted it or refused its password (a refusal of `expected` itself is a rejected password, never a lost keystroke). The serial console decides whenever it holds a refusal of the name, even one a later login dropped; the screen is read only when it holds none. The screen's text holds each OCR engine's reading, one after another, in engine order rather than in the order of the attempts, so the screen decides only when every refusal it still shows names the same name, and records nothing when they differ. `received` only ever holds characters of `expected`, in order: anything else typed at a login prompt, such as a command or a password sent to the wrong prompt, is never recorded. `lostLeadingCharacters` counts the missing leading characters when `received` is a suffix of `expected`, else `null`. Evidence only: the class, the advisory and the recovery are unchanged. `null` when the step is `sensitive`, when it is a `passwdPrompt` that failed while typing its always-sensitive text, when the sequence has no `username`, or when no such refusal was found. Mirrored on the event as `causeLoginEcho`: `<received> for <expected> (<source>, <n> leading lost)`, without the count when it is `null`, and `''` when none. |
| `hostInputFault` | Set when the step's last key, text or click send failed, as the transport reported it: `{ action, kind, reason, transport, detail, delivered, total }`. `kind` `deterministic` is a send that fails the same way on every attempt -- `reason` `unmappable-character` for text the transport's key map cannot type, with `detail` naming each character by code point and position, never by value; `unknown-key` for a key name no map defines; `action-unavailable` for an action the host never registered; `click-kind-unsupported` for a click kind the host's pointer provider cannot send (`detail` the kind); `invalid-frame` for a KVM click with no usable frame size; `no-absolute-pointer` for a KVM guest with no absolute pointer device; and, recorded by `tapOn` before or instead of a click, `invalid-argument` for a step option it cannot use (`detail` names the field and value), `ambiguous-label` for a whole-word label read more than once without `nth`, and `locator-unavailable` for a host without Tesseract -- and files the step as `plan_invalid` with `pause_and_inspect`, where the input verbs register the retryable `host_io_blocked`; a sequence `retry` around it stops after that attempt with `retrySuppressionReason` `deterministic-input-fault`. `kind` `transient` (`connection-unavailable`, `write-failed`, `send-failed`, `delivery-unknown`, `provider-error`, `unspecified`) keeps the verb's class. `delivered` counts the characters written before the failure, `-1` when that is unknown. For a click, `delivered` and `total` count the button events QEMU acknowledged and the events the click planned, `delivered` being `-1` when a press may have reached the guest unconfirmed; `send-failed` on a click means the failing monitor call sent nothing, while `delivered` keeps the events acknowledged before it. Nothing is typed when a character has no key, so the guest never receives a different string than the step asked for. `null` when no send failed, or when a later send of the step succeeded. Mirrored on the event as `causeHostInputFault` (the reason, `''` when none). |
| `web` | A page step's own account of how it ended: `{ verb, kind, effect, locator, candidates, matchCount, url, title, detail, waitedSeconds }`. `kind` is `not_found` (no element matched the locator), `ambiguous` (more than one matched and the step gave no `nth`), `not_actionable` (the element never became ready for input), `expectation` (a `webExpect` condition, or the value read back after an input, did not hold), `navigation` (a load failed), `unsupported` (the page opened a dialog, a new window or a download) or `page_lost` (the page crashed, closed or stopped answering), each filed as `web_step_failed`; `transport` (the tunnel, the socket or the endpoint was lost), filed as `network_timeout`; `address_unresolved` (no guest address was found), filed as `ip_not_discovered`; or `browser_unavailable` (the guest has no browser that starts), `protocol` (the browser refused a command the channel needs) or `invalid_step` (the step cannot run as written), filed as `plan_invalid`. `effect` is `none-proven` when the step handed the browser nothing that changes the page, `applied` when every such command was sent and answered without an error, else `uncertain`. `locator` holds the step's nonempty `role` (at most 40 characters), `name` (200), `match` (20), `css` (200), `text` (200) and `nth`; `candidates` the first 10 matches as `{ role, name }` (40 and 120 characters); `matchCount` how many elements matched; `url` keeps scheme, host, port and path, at most 300 characters, with no user information, query or fragment; `title` is cut at 120 and `detail` at 300 characters. No typed value is recorded, and the sought `text` of a `sensitive` step reads `***`. Mirrored on the event as `causeWeb` (the kind, `''` when none). `null` for any other step. An exhausted `retry` keeps its leaf's object. The screenshot pointers of such a record show the guest's console, because the browser is headless. |
| `guestKernelFault` | The guest kernel's own reports for the failing step: `{ serial, recorder }`. `serial` reads the VM's serial console from where it ended when the step started (Hyper-V only); `recorder` reads the first stall the guest recorder froze while the step's payload ran (the `--- first observed kernel stall ---` section of its upload). Each holds `{ source, boots, records, kernelRecords, faultRecords, kinds, firstFault, lastFault, lastNormalRecordUptimeSeconds, newestRecordUptimeSeconds, softLockups, rcuStalledCpus, largestStallJiffies, largestForwardLeap, uptimeLimitSeconds, clockJump }`. `serial` adds `bytesRead`, `truncated` and `replaced`: the capture was re-armed by a VM restart after the step's mark and holds only what followed, so a reading without a fault does not clear the whole step. It also adds `totalBytes`, how much the capture held when it was read, and `lastByteUtc`, when the reader last wrote to it (`null` for an empty capture), so a reading with `bytesRead` `0` says the console has been silent since that moment, not that the reader stopped. `recorder` adds `firstStallSampleIndex` and `mayPredateStep`: each recorder sample is the newest 256 kernel records of the boot, so the recorder's first sample (index 0) can hold reports from before the step began, and a reading that may predate the step keeps its kinds out of `causeGuestKernelFault` and the advisory's `kernelFaults`. `kinds` names any of `soft-lockup`, `hard-lockup`, `rcu-stall`, `rcu-kthread-starved`, `rcu-timer-wakeup-missed`, `hung-task`, `oops` and `panic`, and in `serial` also `clock-jump`. Only kernel records count as faults: lines journald forwards to the console are skipped, so a script that quotes a kernel message is not a fault unless the quote carries a printk timestamp of its own. Times are guest uptime seconds as printed, and in serial text a timestamp that falls back to an early one, or any earlier timestamp after a `reboot: ` or panic record, starts a new boot, which every fault names; once each has a record in the boot, kernel records and forwarded journal lines fall back on their own clocks, because a clock jump can move one and leave the other, though kernel records printed by different processors can still carry different clocks. `softLockups[].longestStuckSeconds` is the largest stuck count any of that CPU's reports printed in the boot; `task`, `pid`, `lastUptimeSeconds` and `lastStuckSeconds` come from its newest report, which can belong to a later lockup on the same CPU. `largestStallJiffies` is the largest jiffies count an RCU report printed; one far beyond the guest's uptime is a clock jump (see [guest kernel wedges](host-hyperv.md#42dc5bb9-0014)). `largestForwardLeap` is the newest boot's largest step forward within one kind of record, from the largest timestamp of that kind before a record to that record's, `{ boot, recordKind, fromUptimeSeconds, toUptimeSeconds, seconds }` with `recordKind` `kernel` or `forwarded`, so a record the console flushed late starts none; the first record of its kind steps from the other kind's largest earlier timestamp not above it. `serial` judges the guest's clock against `uptimeLimitSeconds`, the seconds since Hyper-V created the VM, which no boot of it can have exceeded: a timestamp more than a minute past it names the kind `clock-jump` and sets `clockJump` `{ boot, uptimeSeconds, minimumJumpSeconds }`, that record and the least the clock jumped. Kernel records and forwarded journal lines both count there: journald stamps a forwarded line with the guest's `CLOCK_MONOTONIC` as it forwards it, a kernel record carries printk's clock, and a jump can move one and leave the other alone. When the jump happened inside the newest boot of the text, the leap that spans it is the most the clock jumped and its `fromUptimeSeconds` dates it; a leap shorter than `minimumJumpSeconds`, or in another boot than `clockJump.boot`, is not the jump. A clock that jumped by its partition's counter offset reads about the hypervisor's time, which restarts with the host, so no jump is named on a VM created before the host last started, nor on one created less than about a minute, plus the time the console was silent before the step failed, after the host started. `uptimeLimitSeconds` and `clockJump` are `null` when no clock was judged: the host named no creation time, or the reading is `recorder`'s. A kernel whose CPUs are wedged can hold console output and flush it after the step fails, so few reports do not bound the hang; `serial-console.kernel.json` beside the saved `serial-console.log` reads the newest 16 MiB of it again, every boot within them, once the capture closes, and its `truncated` says when older bytes were left out; it judges no clock, because a log an orphaned reader kept open can hold an earlier VM's boots, which this VM's creation time does not bound. A reading's `displayStall` names a display driver whose page flips timed out, `{ driver, reports, boot, firstUptimeSeconds, lastUptimeSeconds, text }`: the framebuffer a console wait reads stopped changing while the guest ran, which explains a text wait that timed out on a live guest. It is no fault, so it adds no kind and changes no class. A source that could not be read is `null`; a serial console that was read and held no fault is a reading with `faultRecords` `0`. The field is `null` when neither source could be read. Mirrored on the event as `guestKernelFault`, and flat as `causeGuestKernelFault` (the kinds counted for the step, comma-separated, `''` when none). |

The write is atomic (temp-file + rename via `Write-YurunaStateFile`) so a
remediator or the host service never observes a truncated record.

`guestLivelock.processorWindow` retains individual processor counters and
availability even when the all-processor livelock predicate does not hold.
The event carries it as `guestProcessorWindow`. Per-counter averages use their
own valid sample counts; missing or invalid readings do not become zeros.
Residuals require paired measurements of every supported named counter and
remain estimates because categories may overlap. Each processor also carries
`hypervisorShare` (its hypervisor time over its busy time), `stormed` (busy
at least 80% with the hypervisor holding at least 88% of it, or at least a
million intercepts per second, over the window) and `dominantIntercept`; the
window lists `stormedProcessors` and `stormTransitions`, the sample instants
at which the set of stormed processors changed. Each processor also carries
`noInterruptsServicedSeconds` and `noInterruptsServicedSinceUtc`: the newest
unbroken run, over the readings since the wait began, in which the processor
took no virtual interrupt -- under one per second, from the raw count over
each sample interval, never the one-second cooked rate -- while it had the
storm shape. That is a processor the guest kernel stopped servicing. Idle
Linux processors on the ARM64 lab host have the storm shape too but still take
tens of virtual interrupts a second, so the floor is what keeps them out, and
the storm shape keeps out processors idle to the hypervisor. The run starts
when the silence took the storm shape, which can trail the moment the guest
stopped servicing the processor by tens of seconds while it still spins in
guest code. The seconds are `0` outside such a run and `null` when the
recording holds no raw interrupt counts. The window lists `noInterruptsServicedProcessors`, the processors whose
run reached 120 seconds (see
[guest kernel stalls](host-hyperv.md#42dc5bb9-0014)). The verdict is recorded on a
timed-out wait and on a wait that a failure pattern ended, so a script that
gave up on the console carries the processors' state at that moment.

Heartbeat age describes recorder and guest sampling liveness; a fresh heartbeat
does not prove the application made progress.

Fetch step-end events include `executionEvidence` with capture outcome, reason,
artifact path and retained recorder status. The capture names the transport it
met: `transport` is `responsive`, `timed-out`, `unreachable` or `unknown`,
`transportDetail` keeps the client line that decided it, and `transportFailed`
is true for the two dead states; a dead transport keeps its reason code
(`profile-ssh-timeout` or `profile-ssh-unreachable`) over the log-identity
verdict, because a path that never reached the guest says nothing about which
log the guest holds. `recorder.clockAnalysis` runs the advisory clock analysis
over the retained recorder samples, sorted into time order.
`recorder.ioAnalysis` measures, between consecutive retained samples of the same
boot, how long the guest stalled on I/O (`ioFullStallSeconds`, from the PSI io
`full` total) and how long each device took per completed write and per flush
(`writeMsPerOp` and `flushMsPerOp`, from `/proc/diskstats`). Partitions are left
out because the kernel counts their I/O on the whole disk too. A device-mapper
volume, such as the LVM volume that holds the guest's root file system and
etcd's data, gets rows of its own with `wholeDisk` false: it counts each
request as the file system submitted it, before the disk merges requests,
including the time spent below the volume, and counts flushes among its
writes, so its flush fields are null. `intervals` holds one row per interval
and device that completed a write or flush, at most 64 (`rowsOmitted` counts
any beyond). An interval with no whole-disk row keeps one row with a null
`device`, so its stall is kept: its `writes` is 0 when both samples read the
same whole disks and none completed a write or flush, and null when a disk's
counts could not be compared across the interval, as after a counter went
backwards (`counterResets` counts the deltas left out for that reason). A
sample whose collection was cut short before its readings is left out, as is
one without disk lines between samples of its boot that carry them, so the
interval across it is measured whole. `worstInterval` is the interval with the
longest full stall, or with the slowest write when no sample could read the
pressure file, given as the row of its slowest-writing whole disk. `totals`
reads whole disks only, since a volume's data reaches its disk again, and sums
only the intervals whose whole-disk counts could be compared; its
`ioFullStallSeconds` is null unless each of those intervals has a stall
reading. Like the clock analysis, it is advisory and never changes the step's
result.

The `image_progress` event records the guest, image, phase, elapsed time and
byte counts. Preparation can include the agent's phase, queue and hash times.
Completed transfers and successful host checks supply rates for the
[Yuruna hosts dashboard](pool-dashboard.md#422226cb-0009) when measurable.

For a failed guest command, `failure_diagnostic` can include `command`,
`errorMessage`, `attempt` and `maxAttempts`. Only the current invocation's
execution log qualifies. The runner selects recognized command names, error
codes and short causes without copying arguments. The counts describe the last
retry that gave up, which can precede the final error.

Failure cleanup
emits a `failure_diagnostic` event carrying independent host/guest snapshot
outcomes, including capture exceptions, plus `sshReadiness` (the cause, target,
attempts and last client line the readiness wait recorded when no rung reached
the guest) and `networkCrossCheck` (the verdict of the host's own reachability
check, below). After a CPU restart the clock snapshot waits up to ten seconds
for an SSH login. If the probe times out, the closing handshake has up to
15 seconds to prove the login with a successful exit and the guest's reply
on standard output. A late success allows sampling to proceed. The snapshot
records this additional time in `sshReadiness.closingHandshakeSeconds` when
available. It also keeps `{ ready, cause, attempts, waitedSeconds }`, a smaller record
than `failure_diagnostic`'s, with no target or client line; `cause` is
`wait-error` when the wait itself failed. It adds `sshProbe`: one bounded TCP
touch on the proven address with the banner sshd sent, so a daemon still
starting and a guest off the network read differently without a further wait.
A capture that is not complete names why in `reason`: `ssh-timeout`,
`ssh-not-ready`, `ssh-failed`, `samples-incomplete` or
`clock-evidence-capture-error`. The `guest_clock_accounting` event carries
`reason` and `sshReadiness` too (see
[saveGuestClockSnapshot](test-sequences.md#428e4df6-003a)). For an exhausted retry, its diagnostic manifest
and event use the originating leaf IDs so they join the fetch recorder; the
failure event retains the outer wrapper IDs and publishes both pairs. A
distinct outer crash uses its own IDs. Failed retry wrappers retain the leaf's
progress advisory rather than replacing its SSH and heartbeat observations
with unavailable measurements.

<a id="42820e91-0007"></a>

## `step_failure` NDJSON event

Emitted alongside the file so a stream consumer (host service,
remediation loop, CI hook) sees the failure without reading the file.
It carries the same values, flattened (no nested `context`), plus
`event` = `step_failure`, `ok` = `false`, and `durationMs` = `null`
(mirrors the `step_end` shape so a consumer can join the two on a single
field). It also carries `reason`, `classificationSource`, `sequenceName`,
`reproCommand` (the `repro.command` string), and `matchedFailurePattern`
(the nested-context field lifted flat). A crash event adds `crashError`. An
infra event whose stage measured the host adds `hostAvailableMb`,
`hostCommittedBytes`, `hostCommitLimitBytes` and `hostCommitAvailableBytes`
(the nested `context.hostMemory` block lifted flat); the four are present or
absent together.

When a storage probe ran, `hostStorage` on the event preserves the complete
`context.hostStorage` object, including per-volume evidence and unknown readings.

`failureClass`, `severity` and `suggestedRecoveries` on this event are the
classification of the failure that happened. A failed `step_end` row carries
the failing verb's registration under `verbDefaultFailureClass`,
`verbDefaultSeverity` and `verbDefaultSuggestedRecoveries`: those say what
the verb WOULD call a failure of itself, and a matched failure pattern or an
unreachable guest moves the real class off the registration -- so a join
across the two rows never compares a measurement with a constant under one
key.

<a id="42820e91-0008"></a>

## `last_remediation.json` (the dispatcher's decision, persisted)

When the [remediation dispatcher](#remediation-dispatcher) routes a failure it
writes `$YURUNA_LOG_DIR/last_remediation.json` beside `last_failure.json`.
Three easily-confused signals describe a failure; this file keeps the
authoritative one durable:

- the verb's `suggestedRecoveries` is a **hint** (what the failing action
  thinks might help),
- the `remediation_recommended` NDJSON event is a **transient breadcrumb**
  on the stream, and
- `last_remediation.json` is the dispatcher's **decision** -- the single
  recommendation a consumer should act on -- written as a self-contained file
  so a filesystem-polling consumer (dashboard, pool aggregator, a
  future autonomous loop) never has to tail the event stream or re-run the
  dispatcher to recover it.

Schema-versioned (`schemaVersion` = `1`), written through the atomic,
no-BOM state-file primitive. Fields: `timestamp`, `runID` (the run that produced it), `failureClass`,
`severity`, `recommendation` (from the canonical recovery vocabulary),
`rationale`, `actions` (string[]), `handledBy`, `autoApply`, `source`, plus
`outerFailureClass` when the dispatcher routed past a `retry_exhausted`
wrapper, and the correlation fields (`vmName`, `guestKey`, `hostPlatform`,
`stepNumber`, `actionVerb`, `sequenceName`) the failure carried.

`autoApply` is **always `false` today**: the dispatcher records what should
happen; it never performs the action. Acting on the recommendation is a
separate, default-off capability gated behind a per-cycle attempt cap, a
class allowlist, and enough human review of these records first -- which is
why the decision is persisted ahead of any actor that consumes it.

`Stop-LogFile` archives the file into the per-cycle folder on a non-pass
outcome (same path as `last_failure.json`), `Write-CycleManifest` catalogs
it as `kind` = `remediation`, and the pool replication copies the whole
cycle folder -- so the recommendation travels with the failure to the pool
without a dedicated push.

<a id="42820e91-0009"></a>

## Synthetic & infra records

Two record variants reuse the schema-v2 shape for failures outside a
normal step:

<a id="42820e91-000a"></a>

### Infra-stage records

Host stages that fail outside the sequence engine (GitPull, ProjectClone,
Resolve-CyclePlan, capability gate, folder-check, GetImage, New-YurunaVM,
Start-YurunaVM, New-YurunaVM.Resource) write a schema-v2 `last_failure.json` +
`step_failure` event via `New-InfraFailureRecord`, so the remediation
loop can route on them like any other failure. They carry `reason` =
`infra`, `classificationSource` = `infra-stage`, `stepNumber` = `0`, and
`actionVerb` = the stage name. The class maps the stage to a routable
recovery: `provisioning_failure` (New-YurunaVM/Start-YurunaVM -- `retry_with_backoff`),
`network_timeout` (GetImage unless the stage said otherwise -- below -- and a
git failure whose DNS/TCP probe failed -- `retry_with_backoff`), `bootstrap_sync` (ProjectClone, or a non-network
git divergence -- `operator_intervention_required`), `plan_invalid`
(Resolve-CyclePlan / capability gate / folder-check --
`operator_intervention_required`), and `pool_storage_full`
(PoolStorageSpaceCheck / PoolStorageMove -- `operator_intervention_required`;
written by the Outer runner rather than the sequence engine, since a share that
cannot hold the results is discovered either before the cycle spawns or after it
finishes), and `hypervisor_unresponsive` (HypervisorControl, the pre-cycle
probe of the hypervisor's control channel, or a host action whose VM start
reported the channel hung -- `operator_intervention_required`). A GetImage or
New-YurunaVM stage that knows why it failed says so before it exits:
`Write-YurunaProvisionResult` writes `{ kind, failureClass, message }` and
an optional `imagePhase` (`agent`, `transfer` or `verify`) to
`<log>/provision/<guestKey>.<stage>.json` (`GetImage` or `NewVM`), the path
`Invoke-GuestImageScript` and `Invoke-GuestVMBuilder` name in `YURUNA_PROVISION_RESULT`
for that run after deleting any earlier record. `kind` is closed: `network`
(`network_timeout`), `integrity` (`source_integrity`: a checksum or signature
failure, which another download of the same bytes repeats), `unsupported`
(`plan_invalid` for an unsupported host or architecture), `media`
(`image_media_required` when a supported guest needs a Windows ISO), `tool`
(`provisioning_failure`) and `unresponsive` (`hypervisor_unresponsive`: a
hypervisor call that did not answer within its deadline). Every Save-YurunaVMImage
script records the kinds it can name, and the shared download helpers record
`network` or `integrity` themselves; a GetImage stage that records nothing keeps
`network_timeout`, a New-YurunaVM stage that records nothing keeps
`provisioning_failure`, and a guest with no `Initialize-GuestImage.ps1` on the host is
`plan_invalid`. A driver's Start-YurunaVM result carries the same classes in its
`failureClass` field (a start the hypervisor never answered is
`hypervisor_unresponsive`), and the Start-YurunaVM stage is filed under it. That
result's `kind` is the driver's own vocabulary, not the closed set above:
Hyper-V names `storage-capacity` and `error`, UTM its Apple Event outcomes
(`apple-event`, `qemu`, `absent`, `unresolved`, `none`), so a consumer routes
on `failureClass` alone and never reads `kind` as the host-result set. A record already
at the log root is replaced only when it was written before the current guest
iteration began -- another guest's, or this guest's from an earlier iteration --
so a failure is never filed under an earlier one's class. A record written during
the iteration (the engine's richer account of the same failure, or the dependency
record an orchestration stage inherits) is kept, and so is any record outside a
guest iteration. The write is fully guarded so telemetry cannot fail the cycle.

A host action (a project's `host:` sequence such as `initialize-lab`) that
exits non-zero is recorded under its own name with whatever class the action
itself wrote to `last_failure.json` during its run, else `unknown`; the
description is the action's last error line, else its last output line, so a cause
the script named survives outside the transcript. A stage's own sequences run
apart from the cycle's event stream, so the stage's event is all the pool
receives of the failure: when the record the run kept is one the engine wrote
during that stage, the event carries that record's `vmName` (when the stage
named none), `sequenceName`, `action` (the failed step), `nestedNode` (from
`context`) and `causeAptUpdateStall`, while `actionVerb` keeps the stage name.
A record written before the stage began, such as one an earlier run left at the
log root, names another failure, and an infra record names only the stage that
wrote it, so the event takes none of these fields from either.

A stage whose host driver can measure the machine also carries
[`context.hostMemory`](#context) -- the physical memory available and the system
commit position at the instant of the failing call. Only the driver making that
call can take the reading: by the time the record is filed the guest has been
torn down and the numbers that explain the refusal are gone. Drivers that cannot
measure their host omit the block rather than filling it with zeros, so its
presence always means a real measurement.

Hyper-V startup also carries `context.hostStorage` when the storage probe ran.
A measured shortage or numeric disk-full error (`0x80070070` / `0x80070027`)
requires operator intervention; the remediation proposal does not recommend
blind retries. A probe that could not measure capacity retains the existing
retry policy. Storage admission before a cycle uses the configuration-gate
failure path (yellow on the Yuruna hosts dashboard); a VM startup failure during a
cycle remains a provisioning failure with its original evidence.

Three classes carry top-level fields that their recovery handler quotes. A
record filed or re-filed as `host_network_degraded` carries `hostNetworkSwitch`
(the host's Hyper-V external switches, comma-separated) and
`hostNetworkVerdict` (the classifier's verdict for each, in the same order). A
`dhcp_identity_unbounded` record carries `previousAddress` and
`currentAddress`, the two addresses of the first guest that was rebuilt under
its own identity and handed a different one. When the runner does not accept a
managed snapshot, the `plan_invalid` record has `snapshotId`. The handler then
gives instructions for the snapshot, not the instructions for the cycle plan.
Every write of a failure record, of its history and of the remediation decision
reports a write that did not happen as a warning naming the path, because a
missing record reads the same as no failure to everything downstream.

<a id="42820e91-000b"></a>

### Synthetic (watchdog-kill) record

If the watchdog stops the inner runner during a step, the outer runner writes
`last_failure.json` only if the file is missing. The record has `reason` =
`watchdog_kill`, `classificationSource` = `synthetic`, and `failureClass` =
`wait_timeout`.

The watchdog reads `current-action.json` for the active step.
The cycle and process identifiers must agree with those of the inner runner.
The watchdog records the sequence, step number, `action`, guest, VM name, and time in `runner.watchdog-kill.json`.
It does not copy the step description because the text can contain passwords.
If the step data is missing or incorrect, `last_failure.json` has `stepNumber` = `0` and `sequenceName` = `''`.

The same kill also reaches `status.json`. `Complete-Run` is what normally
appends a cycle to `history[]`, and a killed inner never gets there, so the
outer writes the row itself: `overallStatus` = `fail`, a `finishedAt` of its
own (the cycle never recorded one), and `cycleFolderUrl` still carrying its
`.incomplete/` suffix, because only the completion path renames that folder
and the partial results are under the suffixed name. The row is keyed on
`cycleStartTimeUtc`, so the `fault` -> `paused` pair one kill produces writes one
row, and a cycle that did reach `Complete-Run` keeps its own richer row. The
record's `failureClass` is copied onto the live `lastFailure` when the inner
left none, which is what stops a killed cycle from reaching the Yuruna hosts
dashboard's class breakdown as `unknown`.

<a id="42820e91-000c"></a>

## `degradation` event (non-failure observability)

The same `cycle.events.ndjson` stream also carries `degradation` events --
emitted by `Send-YurunaDegradation` (`Test.Log.psm1`) when the harness falls
back from a primary mechanism to a lesser alternative and **continues** the
cycle degraded. It is deliberately distinct from the `*_failed` /
`*_unavailable` events (a capability that broke): a degradation reports a
capability that was unavailable and *worked around*, so a
degraded-but-passing cycle is queryable instead of reading as a clean pass.
Fields:
`event` = `degradation`, `timestamp`, `dependency` (the subsystem, e.g.
`keystroke-mechanism`), `primary` (preferred mechanism), `fallback`
(alternative taken), `reason`, and `severity` (`soft` by nature). `vmName` is
present only when the degradation concerns one guest: a `dhcp-capture`
degradation names the guest whose DHCP evidence is missing. A `guest-kernel`
degradation whose `fallback` is `guest-rebuild` names a guest that was removed
after a stage ended on a class routed to a guest rebuild and that the cycle
then builds again: the event is sent before that build starts. `reason` gives
the class, the cycle stage, the sequence and the step, and the removed build's
`step_failure` event precedes it. The emit is
best-effort (`Send-CycleEventSafely`) and never fails the cycle. A stream
consumer that counts only failures should skip this event type.

<a id="42820e91-0025"></a>

## `network_cross_check` event (the host's own reachability reading)

Emitted by `Invoke-GuestNetworkCrossCheck` (`Test.GuestNetworkCrossCheck.psm1`)
during failure cleanup, before the guest diagnostic runs, and written beside
the failure artifacts as `network-cross-check.json` and `.txt`. From the host
it probes the caching proxy's registry (`/v2/`) and health page and the guest's
last proven address (TCP 22, ICMP, the neighbor cache). Separate TCP probes
check the proxy's HTTP and HTTPS listeners (normally 3128 and 3129, honoring
configured port overrides). The registry, health page, and guest probes name the
combination: `proxy-reachable-guest-unreachable`, `proxy-unreachable-guest-reachable`,
`both-reachable`, `both-unreachable`, a one-sided reading when only one of the
two could be probed (`guest-unreachable-proxy-unknown`, `guest-reachable-proxy-unknown`,
`proxy-reachable-guest-unknown`, `proxy-unreachable-guest-unknown`) or
`unavailable` when neither a cache host nor a guest address was known. Fields: `event` = `network_cross_check`,
`timestamp`, `vmName`, `guestKey`, `verdict`, `cacheHost`, `cacheV2Status`,
`cacheV2Ms`, `cacheHealthOk`, `cacheHttpTcp`, `cacheHttpsTcp`, `guestAddress`,
`guestTcp22Ok`, `guestPingOk`, `neighborState`. Each proxy TCP record carries
`address`, `port`, `open`, `ms`, and `error`, or is null when no cache host is
known. Read these records even when the verdict is `both-reachable`: the
registry and health page can answer while a proxy listener is unavailable.
The probes describe the host's current path; they do not prove the guest's
egress path, TLS negotiation, or reachability during an earlier timeout.
The event exists because a guest's console can blame a service the
guest could not reach for reasons of its own. Compare the host observations
with guest evidence and service logs from the failing interval.

<a id="42820e91-001e"></a>

## `cycle.events.delivery.json` (is the event stream complete?)

Emission is best-effort by design -- a cycle never fails because an event could
not be written -- and on its own that makes a lost event invisible. A consumer
reading a quiet stream cannot tell "nothing happened" from "the writer broke",
and a writer that was never loaded leaves no trace at all. Every emission is
therefore counted, and every loss is recorded with its reason beside the stream:

| Field | Meaning |
|---|---|
| `attempted` / `delivered` / `dropped` | Emissions since the cycle opened, and how they ended. |
| `lastDroppedEvent` | The `event` name of the most recent loss. |
| `lastDropReason` | `writer-unavailable` (the writer was not loaded in that scope), `writer-threw: <message>`, or `write-failed: <message>` (the append failed: open-handle race, disk full). |
| `lastDropAtUtc` | When it happened. |

The file is written when an event is lost, not for every event, and a clean cycle
has none; the manifest catalogs it as kind `ndjson-delivery`. The first loss in a
cycle is also a warning, and later ones are counted rather than repeated.
`cycle.events.gaps` still carries one line per failed append (with the dropped
event's name and action), which is the per-event detail the ledger summarizes.

An event emitted while no cycle is open is counted as dropped with the reason
`no-cycle-folder` but is not warned about and writes no file: with no cycle there
is no stream to be incomplete, and tools and tests emit in that state routinely.
None of this changes what a failed write does to the cycle -- the failure being
reported keeps its own class and reason; the ledger only says how much of the
evidence around it reached disk.

<a id="42820e91-000d"></a>

<a id="guest_quarantined-event-circuit-breaker"></a>

## Guest quarantine event (`guest_quarantined`)

Missing Windows media (`image_media_required`) and degraded host networking
(`host_network_degraded`) do not count toward guest quarantine. A failed
`GetImage` still marks that guest as failed in `status.json`. The next
scheduled cycle checks for the ISO again.

The guest quarantine policy (`Test.GuestQuarantine.psm1`) tracks a
per-guest consecutive-failure count keyed by `failureClass` in
`runner.quarantine.json` (sibling of `runner.gating.json` in the runtime dir,
surviving the single-cycle inner respawn). After `failuresToQuarantine`
failures of the **same** class (default 3), the guest is skipped for up to
`skipCycles` cycles (default 5) or until a framework/project commit changes --
whichever comes first -- so a deterministically-broken guest stops costing a
full provision+deploy every cycle, while a guest that fails a *different* way
each time is never trapped. Enabled by default; set
`cycle.guestQuarantine.enabled: false` to disable. Tripping the threshold
emits one `guest_quarantined` event: `event` = `guest_quarantined`,
`timestamp`, `guestKey`, `failureClass`, `consecutiveFailures`, `skipCycles`,
`quarantinedUntilCommit` (and `vmName` / `hostPlatform` /
`quarantinedUntilProjectCommit` when known). The skipped guest is also
flagged on `status.json` (`guests[].quarantined` +
`quarantinedUntilCommit`) so the dashboard shows a **quarantined** pill -- the
skip is loud, never a silent pass. The emit is best-effort
(`Send-CycleEventSafely`) and never fails the cycle.

The `cycle_end` event records `quarantinedGuestCount` for skipped guests.
A pass with any such skips sets `degraded` to true. The pool summary
(`/api/v1/pool-stats`) includes degraded cycles in the pass total and
reports their count separately. It sums guest skips across passes and
failures in the selected time range. A guest skipped in three cycles
therefore contributes three skips.

<a id="42820e91-000e"></a>

## The lab-health gate (`lab_health_*` events)

A cycle step needs the lab's services -- the stash it uploads binaries to, the
caching proxy its guests fetch through -- and a service being rebuilt is away for
minutes to tens of minutes. Long enough that the preflight retry windows sized
for a DHCP renew cannot cover it, and short enough that failing the cycle throws
away a pass for a condition that cures itself.

So the gate (`Test.LabHealth.psm1`) **holds** instead. Ahead of each chain entry
and each sequence step it checks the services this lab declares, and when one
that *was* answering has stopped, the cycle parks exactly as the operator's
*Pause after the next step* parks it -- re-probing on the same 59 s-capped
backoff the pause loop polls with, and resuming on its own when the service
returns.

**The probe set is derived, never configured.** Every extension area already
declares `healthPort`/`healthPath` in its `service:` block
([extensions-api.md](extensions-api.md)), so an area that ships tomorrow is gated
the day it lands. An area exporting the contract verb `Test-<Area>Host` is probed
through it instead: the caching proxy's `healthPort` is Squid's 3128 while its
daemon answers `/healthz` on 9310, and a manifest-driven probe there would report
a dead daemon on every healthy proxy in the lab.

**A hold needs a change of condition, not an absent service.** An area arms only
when this host reached it inside `cycle.labHealth.armWindowHours` (default
24), and that record -- `runtime/lab-health.json` -- is read **across cycles**. A
service stopped for a rebuild is already gone when the next cycle starts, so a
baseline captured at cycle start would never see the transition the gate exists
to catch. A service this host has *never* reached is deliberately never a hold:
holding would park a fresh host on its first cycle, where a preflight gives a
faster and more accurate "there is no stash here".

**Cost.** An armed area is probed at its last known address first, with no
discovery at all -- one HTTP call per armed area, no pool round trip -- and its
verdict is reused for `minIntervalSeconds` (default 30). An area the gate is not
watching is re-asked only every `discoveryIntervalSeconds` (default 600), because
its lookup is the expensive one and its answer is the one that almost never
changes.

**Ending a hold.** Recovery clears it. `POST /control/lab-hold-release`
([control-routes.md](control-routes.md)) is the operator judging the outage
permanent: the gate drops the hold and lets the step run so it fails on its own
terms. `/control/start-cycle` clears it too. And at `maxHoldAttempts` -- clamped
to a compiled **999**, about sixteen hours at the backoff cap -- the gate records
`lab_dependency_down` and the cycle ends the way any hard infra failure ends.

Completed health probes and operator-pause polls refresh `runner.stepHeartbeat`,
so a live hold can exceed the ordinary step timeout. A blocked probe or abandoned
hold does not refresh it and remains subject to watchdog termination. Exhaustion
retains the unavailable service's addresses and discovery details in
`context.dependencyFailures`; child stash preflight failures use the same
classified evidence instead of an unexplained `unknown` failure.

Three events ride the NDJSON stream: `lab_health_change` (with `fromVerdict` /
`toVerdict` / `areas` / `armed`, and `attempts` + `heldSeconds` on the way back
up), `lab_health_released`, and `lab_health_exhausted`. `status.json` carries
`labHold` and `labHoldAreas`, mirrored from the flag file on every flush, which
is what the status page's banner renders.

The hold's flag (`control.lab-hold`) is deliberately **not** the operator's
`control.step-pause`. The auto-release deletes the flag it raised; if that were
the operator's flag, a service coming back would un-pause a cycle its operator
had parked and walked away from.

<a id="42820e91-000f"></a>

<a id="warm_resume-event-checkpoint-resume"></a>

## `warm_resume` event (warm resume)

Warm-resume checkpointing (`Test.WarmResume.psm1`) turns a late-step transient
into a warm resume instead of redoing the whole install. When a workload
sequence fails with a **transient** class (`network_timeout`, `wait_timeout`,
`instrumentation_failure`, `host_io_blocked`, `ip_not_discovered`,
`payload_unavailable`, `input_lost` -- `Get-WarmResumeEligibleClass`), the runner re-runs the
*failed* sequence from `repro.resumeFromStep`
on the **same still-alive VM** (the teardown fires only on the final result),
up to `cycle.warmResume.maxAttempts` (default 2), then continues any
remaining workload sequences. On exhaustion or an ineligible class it falls
through to the normal teardown + cold re-provision, so warm resume is
safe-on-failure. Enabled by default; set `cycle.warmResume.enabled: false`
to disable. Each attempt emits a `warm_resume` event: `event` = `warm_resume`,
`timestamp`, `guestKey`, `sequenceName`, `resumeFromStep`, `attempt`, plus
`failureClass` / `vmName` / `hostPlatform` when known -- so a run that only passed
because it resumed stays queryable, never a silent pass.

<a id="42820e91-0010"></a>

### Rewind to a restore boundary

`repro.resumeFromStep` names the step that **failed**, and a transient class says
why that step stopped, not how much of its work landed first -- an install that
unpacked before its network call died leaves the guest changed. Restarting there
would replay the step onto its own residue, which is not the run the sequence
describes. `loadDiskSnapshot` is the one action that makes guest state known
again, so the resume point is pulled back to the nearest one **at or before** the
checkpoint, and every replayed step then runs against the state it was written
for. The cost is redoing the steps in between -- the same trade warm resume
already makes against a full cold rebuild.

A sequence with no `loadDiskSnapshot` at or before the checkpoint has nothing to
restore to. The checkpoint step is then replayed in place only when it merely
observes -- waits, reads the screen, captures evidence -- and that is judged over
the whole step: a `retry` block that leads with a wait and then types is a typing
step. A step that types, clicks, or changes guest, host or external state would
run onto its own residue, so the resume is declined and the original failure
stands. Each verb declares its class when it registers (`ReplaySafety`:
`observe`, `input`, `state-changing`, `restore-point` or `composite`); a verb that
declared none, an unregistered name, an unreadable sequence and a missing safety
check all count as unsafe. A restore point whose snapshot the host definitely
lacks counts as no boundary, so it cannot license a replay. A checkpoint already
sitting on the boundary is not a rewind.

A record whose `stepEffect` is `none-proven` needs neither reading: the step's
own handler showed it did nothing, so the guest is as the steps before it left it
-- the state the step was written for -- and the step is replayed where it
failed, with no rewind, whatever its verb's replay class. The class still decides
whether to resume at all: the proof says a replay is safe, not that it will
succeed. A typed command the console never took (`input_lost` from
`fetchAndExecute`) carries no proof, because its shell may still hold the open
input. A proven step the sequence file no longer has is read as above. The
`warm_resume` event names the proof in `stepEffectSource`.

A replay also needs the page its steps act on, and a page is closed when the
sequence that opened it ends. The plan therefore reads every step from the
resume step to the end of the file, wrappers included, and declines with
`page-session-ended` when the first page verb it meets is not `webOpen`. This
holds for an observing step, for a `none-proven` step and for a console step
that page steps follow; `webClose` needs no page.

A resume that was eligible and declined says so with a `warm_resume_declined`
event: `timestamp`, `event`, `guestKey`, `sequenceName`, `resumeFromStep` and a
`reason` token -- `no-restore-point`, `restore-point-missing`,
`safety-check-unavailable` or `page-session-ended` -- plus `replayClass` (what
made the step unsafe; absent for `page-session-ended`), `failureClass`, `vmName`
and `hostPlatform` when known. Without it a declined
recovery is invisible: the cycle fails with its original class.

When a rewind happens the event carries `checkpointStep` (the step that failed)
and `rewoundSteps` (how many were replayed) alongside `resumeFromStep` (where the
run actually restarted); all three are absent when nothing was rewound, so a
replay is never inferred from step numbers that merely disagree. The console line
says the same thing in words, naming the count of replayed steps -- a resumed pass
that redid work is loud in both places.

Step numbers are positions in the sequence's flat step list -- `component:` then
`workload:`, after snippet and sentence expansion -- which is the same list `-StartStep` counts
against.

Soundness rests on the runner running each workload sequence as a **single
file** (`Invoke-SequenceByName` -> `Invoke-Sequence`), so `resumeFromStep`
(file-local) maps directly onto `Invoke-Sequence -StartStep` (file-local). This is
the "warm / no unbuilt baseline" case the [`repro`](#repro) note calls out --
Debug-TestSequence's chain runner concatenates baselines and is *not* this
case, which is why `repro.command` still omits `-StartStep`.

<a id="42820e91-0011"></a>

## `retry_attempt` / `retry_exhausted` events (retry telemetry)

The three retry stacks emit a structured attempt record so a flaky retry is
queryable in `cycle.events.ndjson`, not just buried in the human log:

- **`Yuruna.Retry`** (pwsh: tofu init/plan/apply and the helm/kubectl
  deployment tools, wherever `Deploy-Resource`, `Publish-Component` and `Deploy-Workload`
  run) emits `retry_attempt` before each backoff and `retry_exhausted` on the
  final failure -- best-effort (`Send-CycleEventSafely` is Get-Command-guarded, so a
  standalone tofu run that never loaded `Test.Log` is unaffected). It emits
  `retry_recovered` in place of `retry_exhausted` when a retried attempt fails
  in the way that completes an earlier attempt -- a `kubectl create` refused as
  `AlreadyExists` after its first attempt timed out, because the API server
  committed the request whose answer was lost
  ([the retry policy](architecture.md#42e568c8-000c)); the event keeps the
  attempt's own `exitCode` and carries `basis` (`already-applied`), the earlier
  attempt's `retry_attempt` stays, and the call ends as a pass. In a guest
  payload, which has no cycle stream, it prints each of these records as a
  `YURUNA_RETRY` marker on stderr instead (below), but only under the guest's
  `fetch-and-execute.sh`, which exports `FAE_INVOCATION_SCRIPT` to the payload;
  anywhere else without `Test.Log` it stays silent.
- **The sequence `retry` verb** emits `retry_attempt` per failed inner pass and
  `retry_exhausted` on exhaustion, the latter carrying the deepest inner
  `failureClass` (the outer class collapses to `retry_exhausted`). The ARM64
  installer boot guard also emits `retry_suppressed` when it declines a
  planned native ARM64 restart, with `reason`, `attempt`, `maxAttempts`,
  `permittedMaxAttempts`, and `configuredMaxAttempts`. Its terminal record carries
  `retrySuppressionReason` so the cause remains visible without joining events.
  Any `retry` also stops early, with `retrySuppressionReason`
  `deterministic-input-fault`, when the attempt's failed send is one every
  attempt would repeat (`causeDetail.hostInputFault` above), or
  `uncertain-click-delivery`, when the attempt's click may have reached the
  guest and another attempt could click twice.
  Each sequence `retry_attempt` also carries `guestLivelocked` and
  `guestLivelockedSeconds`, the host livelock verdict when the attempt failed,
  so restarts that verdict justified can be counted, and `guestDisplayStall`,
  the evidence when the attempt's login wait ended on a display that stopped
  presenting frames (`causeDetail.guestDisplayStallEnd` above), `null`
  otherwise. `guestKernelStallEnd` is the attempt's
  `causeDetail.guestKernelStallEnd`, `null` when its wait did not end on a
  wedged kernel, and `stormedProcessors`, `noInterruptsServicedProcessors` and
  `longestNoInterruptsServicedSeconds` summarize the processor window the wait
  last read (`causeDetail.guestLivelock.processorWindow` above; all three `null`
  when no host recording read it), so boot-wedge shapes and early ends can be
  counted from the event stream. Its `installerRunning`
  field records whether the failed wait's OCR tail still showed the live
  installer's `subiquity/` event lines; on that evidence an ARM64 Hyper-V
  login-wait restart boots the installer DVD instead of the target disk.
  `installerStage` and `installerStageUnchangedSeconds` carry the attempt's
  `causeDetail.installerStage` reading, `''` and `0` when its OCR showed no
  stage, so a restart of an install that was still moving can be told from a
  restart of a stuck one.
- **Guest retry libraries** cannot use the host stream. The Bash library
  (`framework/automation/yuruna-retry.sh`) and the guest copy of `Yuruna.Retry` write
  `YURUNA_RETRY {json}` lines to stderr. Each attempt record has `"event":"attempt"`.
  Unless the operation ends in ordinary success, one final record has
  `"event":"outcome"`. Its `"outcome"` is `exhausted`, `permanent` or, only for pwsh,
  `recovered`. The bash lib prints an attempt record for every failed
  attempt, the last one included. `Yuruna.Retry` prints one only before each
  backoff, where it would send `retry_attempt`, so its last failed attempt, a
  permanent stop and an attempt accepted as already applied appear only in
  the outcome record. The outcome's `attempt` names the last attempt, so the
  attempt count of a retry that ended without a plain success comes from the
  outcome record, not from counting attempt records. A record carries
  `stack`, `label`, `attempt`, `maxAttempts`, `rc` and `elapsedSeconds` (the
  seconds since the call's first attempt), with `permanent`, `windowSeconds`
  for a windowed retry, and for `curl_retry` / `wget_try` the `url` they fetch
  (scheme, host and path only: a query, a fragment or the userinfo can carry a
  credential) and `httpStatus`, the status the failure classifier's re-probe
  got (`0` for no answer); a pwsh record adds `transient`, `sleepSeconds` and
  `basis`. The host publishes them through `Publish-GuestRetryMarker`: an
  attempt as `retry_attempt`, an exhausted or permanent outcome as
  `retry_exhausted` (`permanent` says which), and a recovered outcome as
  `retry_recovered`, each with `origin` `guest` and the `stepInvocationId` of
  the step that ran them. The SSH verbs (`sshExec` / `sshFetchAndExecute`)
  publish them from the command's output. The console `fetchAndExecute` verb's
  output reaches the host only through the wrapper's execution log: a passing
  step's records are published from the log its evidence capture read, which
  happens for a step that ran at least 60 seconds and is not `sensitive`, and
  a failed step's from the log the runner's failure path reads when that log
  is the step's own. A console step that passed sooner, a passing `sensitive`
  step, or an attempt that failed inside a sequence `retry` that later passed,
  leaves its records in the guest's log. A generated entry point delegates to
  its shared workflow through a nested wrapper and both wrappers write each
  payload line to that log, so the host reads each record of such a log once.

Fields (all additive; the schema is open): `event`, `timestamp`, `stack`
(`pwsh` / `sequence` / `bash`), `attempt`, `maxAttempts`, `exitCode`,
`description` (the label), and optionally `transient` / `permanent` /
`sleepSeconds` / `basis` / `failureClass` / `severity` / `guestKey` / `vmName` /
`evidencePath`. A guest's records add `origin` / `stepInvocationId` / `url` /
`httpStatus` / `windowSeconds` / `elapsedSeconds`, and a `pwsh` event carries
`elapsedSeconds`, with `windowSeconds` for a windowed retry, wherever it runs.

`evidencePath` (sequence stack) is the cycle-relative folder holding the screen
frames and OCR text the failed attempt produced, copied aside before the next
attempt recycles them. It is present only when the failed inner verb is
`hard`-severity and there was something to capture. It is the only durable
record of an attempt that a later retry recovers: such a cycle ends `pass`, and
every other artifact-gathering path runs on cycle failure. Its
`failure_ocr.txt` is the log root's `failure_ocr_<vm>.txt` only when that file
was written after the failed step began, with the two seconds of slack the
record's own `staleEvidence` check allows. A wait that fails saves the last
text it read, so a wait that read none leaves an earlier wait's file in place;
the folder then holds a one-line note saying when that file was written, not a
copy that would pass for this attempt's screen.

Startup retries also save `vm-diagnostics.json` in that folder, even when no
frame is available, and expose `consoleSecondOpinion` on the attempt event.
On Windows Hyper-V, whose serial capture lives outside the cycle folder and is
deleted by every VM start, they also keep `serial-console.log` there before the
cold restart: what the guest wrote to COM1 since the VM's latest start, its
file time the capture's last write, with `serial-console.kernel.json` read from
it as the failure path reads a saved log. A capture the guest wrote nothing to
is not copied, and the live installer writes nothing to COM1.
`vm-diagnostics.json` records the outcome as `serialCapture`
`{ written, reason, bytes, lastByteUtc }`: `reason` is `copied`, `empty`,
`no-capture-file` (there was no capture file: no reader reached the COM1 pipe
since the VM's latest start) or the error that stopped the copy, and `bytes`
and `lastByteUtc` are the copy's size and the capture's last write.
`serialCapture` is `null` when no copy was attempted: the retry does not
cold-restart the VM, or the host names no live capture. UTM keeps its capture
in the cycle folder across restarts, and its startup snapshot copies the newest
part beside the attempt; KVM keeps none.
The portable `coldPowerCycle` mode works across Hyper-V, KVM, and UTM.
`retry_vm_restart.recovery` records `phase`, `reasonCode`, `outcome`,
`requiredCommand`, `initialState`, `stoppedState`, and `runningState`, and
`retry_vm_restart.guestDisplayStall` carries the attempt's display stall when
that is what ended its wait.
The same recovery object accompanies a capability-based `retry_suppressed`
event. An unsupported installer-media capability never powers off the guest. Native
UTM snapshots are best effort; their capture outcome is recorded separately.

The cross-language fetch-and-execute failure sentinel `NONZERO SCRIPT EXIT:`
(the string the guest wrapper prints and the `fetchAndExecute` verb matches) is
a declared constant on each side (`Get-NonzeroScriptExitSentinel` + the bash
producer) with a drift-guard test, so the two sides can't silently diverge.

<a id="42820e91-0012"></a>

## `sequence_paused` / `sequence_resumed` events (operator holds)

Both pause gates report both ends of a hold, so a cycle that spent most of its
wall-clock parked reads as parked rather than as slow, and a failure that
follows a hold can be read against it.

| Field | Notes |
|---|---|
| `pauseScope` | `step` (the sequence gate, from `control.step-pause`) or `cycle` (the cycle-boundary gate, from `control.cycle-pause`). |
| `label` | Where the gate fired: `[sequence start]`, `[3/9]`, or `[cycle boundary]`. |
| `requestedAtUtc` | When the operator armed the hold, read from the flag file the host service stamps. `''` when unreadable. |
| `heldSeconds` | Release event only. An open hold has no duration yet, and an unpaired `sequence_paused` is the only record that a runner died while parked rather than while stuck. |
| `guestKey` / `vmName` / `sequenceName` | Step scope only: what was parked. |

The two scopes differ in what a hold costs, and the distinction is the reason
the scope is on the event at all:

- **`cycle`** holds after teardown, with no guest running. Nothing can expire
  underneath it; the pair is duration reporting.
- **`step`** holds the runner while the guest keeps running. A guest prints on
  its own schedule, so anything it prints once and does not reprint -- a
  boot-time confirmation prompt above all -- can scroll away unanswered during
  the hold. The step that resumes then reads a screen the prompt has left, which
  is indistinguishable from a prompt that never printed. That is why a released
  hold is also carried into the failure record as
  `causeDetail.pauseBeforeStepSeconds`.

<a id="42820e91-0013"></a>

## status.json `lastFailure` summary

For the live dashboard, `Set-LastFailureSummary` records a denormalized
top-level `lastFailure` object on `status.json` at failure time:
`{ failureClass, routingClass, innerFailureClass, classificationSource, reason,
severity, stepNumber, sequenceName, guestKey, stepName, errorMessage,
reproCommand, relPath, vmName, recordedAt }` -- `null` on a passing cycle.
`routingClass` is the class a consumer routes on: for a wrapper class such as
`retry_exhausted` it is the inner class the record carries, so the summary says
what kept failing rather than only that the retries ran out. One function,
`Resolve-RoutingClass` in `Test.FailureTaxonomy`, decides it for the summary,
the remediation dispatcher and `Get-LastFailureFact`. `relPath` points at the per-guest cycle-folder
`last_failure.json` (the dashboard resolves it against the per-guest
folder URL). `Complete-Run` snapshots it into the history row (alongside
per-guest `failureClass` / `errorMessage` in `guestSummary`) so a row is
self-describing. `status.json`'s own `schemaVersion` stays `1`; the field
is additive (old readers ignore it).

<a id="42820e91-0014"></a>

## Remediation dispatcher

The `failureClass` token on the record above is drawn from the enum in
[`Test.Action`](../framework/runner/modules/Test.Action.psm1). The
remediation dispatcher in
[`framework/runner/modules/Test.Remediation.psm1`](../framework/runner/modules/Test.Remediation.psm1)
maps that token to an actionable recommendation. Without it, an operator
(or a future autonomous loop) would have to grep the free-text error
message and guess; the dispatcher instead reads the failure record,
routes on `failureClass`, and returns what the caller should do.

The dispatcher is **advisory**: it records a decision and emits a
recommendation, and applying that recommendation is someone else's job. Nothing
in the tree calls `Repair-Credential`, for instance. The only code that acts on a
failure is the set of bounded repairs described under
[Recovery result and ledger](#recovery-result-and-ledger): they are off by
default, limited to a short allowlist, and capped per failure fingerprint in a
ledger that survives a runner restart, so that a misclassified failure cannot
drive a repair in a loop.

The dashboard's failure-class links open the matching entry below. A class
describes the failed operation or observed condition, not necessarily its root
cause; read the recorded reason, `causeDetail`, and cycle artifacts before
choosing a recovery. The canonical list comes from
[`Test.FailureTaxonomy`](../framework/runner/modules/Test.FailureTaxonomy.psm1).

| Failure class | Meaning | First check |
|---|---|---|
| <a id="failure-class-ocr_timeout"></a>`ocr_timeout` | The expected console text did not appear before the OCR wait expired. | Compare the screenshot and OCR tail with the expected sequence state. When `causeDetail.guestLivelock.processorWindow` lists a processor that serviced no interrupt for 120 seconds (`noInterruptsServicedProcessors`), the remediation names the wedged kernel instead of a diverged workload; the class and the recommended recovery stay. |
| <a id="failure-class-console_flooded"></a>`console_flooded` | Repeated console output prevented the wait from reading the expected text. | Inspect `causeDetail.consoleFlood`, the repeated line, and whether the console was static or changing. |
| <a id="failure-class-network_timeout"></a>`network_timeout` | A network operation did not become ready or finish within its deadline. | Check the recorded endpoint, DNS, routing, and service availability before retrying with backoff. |
| <a id="failure-class-credential_expired"></a>`credential_expired` | The guest rejected the configured credential. | Verify that the vault value matches the guest's current credential. |
| <a id="failure-class-host_io_blocked"></a>`host_io_blocked` | The host could not deliver keyboard, text, or pointer input to the guest. | Check the VNC or hypervisor input connection and reconnect it if stale. |
| <a id="failure-class-pattern_matched_failure"></a>`pattern_matched_failure` | A registered failure pattern or failure-end marker appeared on the console. | Read `matchedFailurePattern` and the surrounding console output to identify the reported problem. |
| <a id="failure-class-retry_exhausted"></a>`retry_exhausted` | A retry wrapper consumed its attempt budget without succeeding. | Follow `innerFailureClass` and the last attempt's artifacts to the underlying failure. |
| <a id="failure-class-snapshot_restore_failed"></a>`snapshot_restore_failed` | Restoring the requested VM snapshot failed. | Check the snapshot's existence, storage, and hypervisor restore diagnostics. |
| <a id="failure-class-script_error"></a>`script_error` | A command or script reported an execution error. | Read its exit code, error output, and transcript before rerunning it. |
| <a id="failure-class-wait_timeout"></a>`wait_timeout` | A wait or script-completion marker exceeded its deadline. | Check whether the guest script is still running, blocked on a dependency, or waiting for input. |
| <a id="failure-class-extension_error"></a>`extension_error` | An extension invocation failed. | Inspect the extension's error and configuration. |
| <a id="failure-class-instrumentation_failure"></a>`instrumentation_failure` | Capturing a screenshot or diagnostic artifact failed. | Check the capture tool and output path; distinguish missing evidence from guest failure. |
| <a id="failure-class-provisioning_failure"></a>`provisioning_failure` | Creating, starting, or bringing a VM to its required running state failed. | Check hypervisor diagnostics, available resources, and the VM definition. |
| <a id="failure-class-bootstrap_sync"></a>`bootstrap_sync` | Framework or project synchronization failed for a non-network reason. | Inspect Git diagnostics for authentication, divergence, or local changes. |
| <a id="failure-class-plan_invalid"></a>`plan_invalid` | The configured cycle plan is ambiguous or cannot run on this host. | Check duplicate sequences, required backends and host commands, and missing guest configuration. |
| <a id="failure-class-elevation_required"></a>`elevation_required` | A required privileged command needs operator authentication. | Resolve the elevation requirement at the host console. |
| <a id="failure-class-project_access_denied"></a>`project_access_denied` | The host's credential cannot read the project assigned by the pool. | Have the pool administrator verify the assignment and repository access. |
| <a id="failure-class-host_network_degraded"></a>`host_network_degraded` | The host's guest-network path is broken, affecting guests attached to it. | Inspect the vSwitch or bridge, uplink binding, and carrier state. |
| <a id="failure-class-ip_not_discovered"></a>`ip_not_discovered` | No host-side discovery probe found an address for the guest. | Check DHCP and hypervisor address-discovery data before retrying discovery. |
| <a id="failure-class-payload_unavailable"></a>`payload_unavailable` | The guest fetch wrapper ran, but no source supplied its script. | Check the host's current address, payload-serving endpoint, and fallback access. |
| <a id="failure-class-pool_storage_full"></a>`pool_storage_full` | The pool share lacks room for cycle results. | Compare the reported free and required space; free or expand storage before resuming. |
| <a id="failure-class-dhcp_identity_unbounded"></a>`dhcp_identity_unbounded` | A rebuilt guest received a different address despite retaining its intended identity. | Compare the recorded old and new addresses with DHCP leases and client identifiers. |
| <a id="failure-class-lab_dependency_down"></a>`lab_dependency_down` | A required lab service stayed unavailable through the runner's extended recovery wait. | Check the named service and its last known address on the host that owns it. |
| <a id="failure-class-input_lost"></a>`input_lost` | Typed shell input did not launch the payload; guest-side checks confirmed it never ran. | Inspect the console and input-delivery diagnostics before repeating the step. |
| <a id="failure-class-hypervisor_unresponsive"></a>`hypervisor_unresponsive` | The hypervisor answers state queries but its lifecycle control requests time out. | Inspect the control snapshot and the hypervisor application's process or crash logs. |
| <a id="failure-class-source_integrity"></a>`source_integrity` | Signed source evidence or fetched content failed verification. A verified origin fallback may still succeed while preserving this warning. | Inspect the receipt, enrolled key IDs, selected commit and transport attempts. Never bypass signature or commit verification. |
| <a id="failure-class-image_media_required"></a>`image_media_required` | The host needs a Windows installation ISO and could not acquire it automatically. | Follow the publisher link in the failure description. Download the indicated architecture and copy the ISO to the shared manual folder when listed, or use the indicated local path. Check that the guest runs when next eligible. |
| <a id="failure-class-vm_not_stopped"></a>`vm_not_stopped` | The guest never reached the stopped state the step waited for: it ignored the shutdown request. Not a wait to repeat -- waiting again only waits for the shutdown it already ignored. | Power the VM off from the host (a `stopVM` step with `forceOnTimeout: true` does it in the sequence, or turn it off from the hypervisor), then inspect the console if it recurs. |
| <a id="failure-class-guest_run_lost"></a>`guest_run_lost` | The guest's supervisor answered but could not account for the run, so the payload's process is gone. Not an instrumentation fault to re-run, and not a network fault to reconnect. | Restore the last good snapshot and read the guest's execution log for what ended the process. |
| <a id="failure-class-guest_kernel_stalled"></a>`guest_kernel_stalled` | The step's wait ended on a wedged guest kernel: a kernel fault report on the serial console with a processor or the whole guest silent, or every vCPU held in the hypervisor. Not a slow mirror or a payload fault, and the same boot does not recover. | Read `causeDetail.guestKernelStallEnd`, `causeDetail.guestLivelock` and the kernel's reports in the guest folder's `serial-console.log`; on the ARM64 Hyper-V host, date the stall with [guest kernel stalls](host-hyperv.md#42dc5bb9-0014). |
| <a id="failure-class-guest_display_stalled"></a>`guest_display_stalled` | The step's wait ended on serial-backed display-driver page-flip timeouts while the console stayed unchanged. The guest can still run behind the stalled display; this is distinct from a wedged kernel or an OCR capture failure. | Read `causeDetail.guestDisplayStallEnd`, the saved console evidence and `serial-console.log`; restore a clean snapshot or boot the guest again before rerunning. |
| <a id="failure-class-web_step_failed"></a>`web_step_failed` | A page step ended on what its page showed: the element was not found, more than one matched, it could not take input, an expectation did not hold, a navigation failed, or the page opened a dialog or a new window, crashed or closed. A lost tunnel or socket is `network_timeout`; a step this guest cannot run is `plan_invalid`. | Read `causeDetail.web`: `kind`, `locator`, `candidates` and `effect`. Correct the step or the site, then replay with `Debug-TestSequence.ps1`. |
| <a id="failure-class-unknown"></a>`unknown` | If the runner cannot identify the failure class, `failureClass` in `last_failure.json` is `unknown`. | Read `classificationSource` and the artifacts. Before you identify a cause, look for the verb in the registry. |

<a id="42820e91-0015"></a>

### Why each infra failure class exists

A token earns its own class only where the retry policy, or the person who can
fix it, differs from every class already in the enum. The infra classes are
where that line is easiest to get wrong -- they all look like "the environment
broke" from a distance -- so each one's reason is recorded here.

The routing these reasons decide -- whether the runner may retry a class
unattended, whether a step that failed with it may be resumed in place,
whether it is a transport-only network refusal, and whether a guest whose
start or workload stage failed with it is built again once in the same cycle
-- is one table in `Test.FailureTaxonomy`, which the automatic repair
allowlist, warm resume, the network gates and the guest loop all read. A
class the table does not name is routed nowhere.

- **`elevation_required`** -- the host asked for a sudo password with no operator
  present. Its own class because it is the one failure that is provably
  unfixable from anywhere but the console: retrying it, on this cycle or any
  later one, can only reproduce it, so remediation routes it straight to
  `operator_intervention_required` rather than burning the backoff.
- **`project_access_denied`** -- a pool assigned this host a `projectUrl` its
  credential cannot read. Distinct from `bootstrap_sync` (this host's own
  project failing to clone) because the fix belongs to a different person -- the
  pool administrator who made the assignment, not the host owner -- and distinct from
  `network_timeout` because no retry can ever succeed.
- **`host_network_degraded`** -- the HOST's own guest-network path is broken, so
  every network-touching guest on it fails identically for a reason no
  guest-level retry can influence. It needs its own class because a
  virtual-switch object outlives its uplink binding across a host reboot: the
  switch is still there but forwards no traffic, and each guest reports
  only its own symptom (`network_timeout` / `provisioning_failure`). It is
  deliberately absent from the transient fast-retry allow-lists -- retrying
  against a bridge with no carrier can only spend the cycle budget -- so it
  routes to the operator the way `elevation_required` does.
- **`ip_not_discovered`** -- no host-side probe could name an address for the
  guest, so the step never reached it. Distinct from `network_timeout`, which
  means a real address was found and the path to it failed, and from
  `host_network_degraded`, which is unrecoverable. This is the recoverable
  lateness class: hypervisor address discovery rests on caches that age out and
  daemons that publish late, so the same call usually answers seconds later. It
  therefore belongs in the transient fast-retry allow-lists, and must never be
  reported as `script_error` -- the guest script never ran, and sending a reader
  to debug it wastes the cycle.
- **`payload_unavailable`** -- the guest was reached and ran the fetch wrapper,
  but no source served the script, so the payload never executed. Distinct from
  `ip_not_discovered`, where the HOST could not name the guest: here the guest
  is up and talking, and it is the host that it cannot reach. Distinct from
  `script_error` for the reason that matters most -- nothing ran, so there is no
  script to debug and no guest state to distrust, which is what makes replaying
  the step sound. The usual cause is a host that renumbered under DHCP while the
  guest still held its old address; the guest re-asks the pool directory and
  normally recovers, so this belongs in the warm-resume allowlist, though not in automatic repair's. It
  stays ONE class rather than splitting on which leg failed: whether the payload
  arrives next time depends on the host becoming reachable again, not on the
  GitHub fallback, so a terminal 404 from that fallback does not make the
  failure permanent. Where the fallback IS the dead end -- a private repository
  with no token -- the recovery text names it.
- **`input_lost`** -- a GUI fetch typed its command into the guest shell, the
  wait ran to its timeout with the staged subshell still open on screen, and the
  guest confirmed that the guard never ran: no prepared context exists for the
  command and no fetch process is running. Distinct from `wait_timeout`, where a
  script was running and stalled, and from `script_error`, where a script exited
  non-zero: nothing ran here, so there is no script to debug. A screen that
  shows an open subshell is not enough on its own, because a payload that ran
  and went quiet can look the same, so the guest decides. Because nothing
  executed, replaying the step repeats no work, which is why it belongs in the
  warm-resume and automatic repair allow-lists, and its recovery leads with
  `retry_with_backoff`.
- **`pool_storage_full`** -- the pool share has no room for this cycle's results.
  Like `elevation_required`, retrying is provably useless: the runner has
  nothing of its own to delete, and nothing about the next cycle makes the share
  emptier, so it routes straight to `operator_intervention_required` instead of
  burning the backoff. Deliberately absent from automatic repair's transient
  list for the same reason -- an early retry would only re-fill the same wall.
- **`dhcp_identity_unbounded`** -- a guest was rebuilt under the identity it is
  supposed to keep for life and the DHCP server handed it a *different* address.
  Its own class because the remedy belongs to nobody else: the guest is healthy,
  the host is healthy, and what is broken is the property that makes a long lease
  survivable -- that the number of addresses a client ever requests is bounded by
  identity count rather than by elapsed time. Every address left behind stays
  allocated for the whole lease, so the pool drains at a rate the lease time sets
  rather than the machine count, and the eventual symptom is guests booting with
  no IPv4 at all -- arriving as `pattern_matched_failure` on whatever step first
  needed the network, on hosts with nothing else in common. Absent from the
  transient retry allow-lists on purpose: the next build asks the same question
  and is handed another new address, so retrying spends more of the pool. A first
  sighting of an identity is never this class, and a guest whose address could
  not be resolved is recorded as unchecked rather than as passing.
- **`lab_dependency_down`** -- a lab service this host had been reaching stopped
  answering, and the cycle already **held** for it: the lab-health gate re-probed
  on backoff for up to sixteen hours before recording this. That history is the
  reason it is a class of its own. Automated retry has provably been tried at the
  only scale that could have worked, so the class stays out of the transient
  fast-retry allow-lists and out of automatic repair's transient list, and routes
  to `operator_intervention_required` -- the next cycle would spend the same
  hours reaching the same answer. Distinct from `payload_unavailable`, where a
  live guest cannot fetch from its host: here nothing is running yet and no
  address for the service exists at all. Distinct from `network_timeout`, which
  means an address WAS found and the path to it failed. And distinct from every
  host-scoped class because the service need not live on this host -- under a
  pool it is normally a VM somebody else owns, which is also why the recovery
  text names the service and its last known address rather than sending the
  reader to this host's own network.
- **`hypervisor_unresponsive`** -- the hypervisor's control channel stopped
  acting on lifecycle requests while still answering state queries: on macOS,
  `utmctl list` and `status` return at once while every `start`, `stop` and
  `delete` waits out the Apple Event timeout. Its own class because the fault
  sits in the hypervisor application's own process, where neither a retry nor
  a rebuild reaches it -- each retry only adds another timeout, and the VMs
  are untouched -- so it routes to `operator_intervention_required` and stays
  out of every retry allowlist. Distinct from `provisioning_failure`, where
  the hypervisor acted and the VM did not come up, and from `unknown`, which
  is what the same outage is filed as when nothing probes the lifecycle path.
  Recognized either by the pre-cycle control gate, which sends one no-op
  `stop` to a VM already stopped and fails the cycle in seconds when that
  verb hangs, or by a driver's start retry reporting two consecutive
  control-channel timeouts. The driver records a control snapshot in the
  cycle folder (process census with start times, the raw listing, recent
  crash reports, a unified-log excerpt) so the reader can tell a crash and
  relaunch from a wedge.
- **`console_flooded`** -- a wait spent its whole budget against a console that
  was overwriting itself with one repeating line, so the pattern could not be
  read off the screen whether or not it was ever printed. Its own class because
  it is the one wait failure a replay cannot help, which is exactly what
  `ocr_timeout` recommends: that class assumes the screen diverged from the
  recorded path and a clean run will follow it again, whereas here the screen was
  never readable and a replay refills it at the same rate. It is also invisible
  to both capture self-heals -- the no-text counter sees a screen full of text and
  the frozen-frame check sees a feed changing on every frame, so the transport is
  healthy and only the content is useless. The dominant line and its share of the
  surface ride along in `causeDetail.consoleFlood`, because the thing that is
  repeating is what names the cause. Absent from the transient retry allow-lists:
  a longer timeout cannot make a self-overwriting surface readable.
- **`guest_kernel_stalled`** -- a wait ended on a wedged guest kernel, by
  evidence the wait itself recorded: `causeDetail.guestKernelStallEnd` (a kernel
  fault report on the serial console with a processor or the whole guest
  silent), or a `livelocked` host verdict that held every vCPU in
  the hypervisor. Split out of `wait_timeout`, which a wedged fetch was filed
  as, and out of the screen-wait classes, which never retried it unattended:
  the kernel cannot finish the step and the same boot does not recover, so the
  repair is a new boot.
  For a managed snapshot, the runner can restore the disk only if the replay plan starts at `loadDiskSnapshot` in step 1.
  For a guest without a managed snapshot, the runner can rebuild the VM.
  If `Invoke-GuestOSSequence` or `Invoke-GuestWorkloadSequence` gives this class, the runner saves the data and removes the VM.
  The runner starts again at `New-YurunaVM`.
  That happens once per guest per cycle, only while no other failure of the
  cycle stands, never under `stopOnFailure`, which keeps the VM as it failed,
  and only on the record the build itself wrote: a record that wraps the class
  in `retry_exhausted`, or one filed under a VM the sequence renamed, is left
  as it is. A cycle whose rebuilt guest passes is a pass: its stream holds the
  first build's `step_failure` and a `degradation` event (`dependency`
  `guest-kernel`, `primary` `first-build`, `fallback` `guest-rebuild`), the
  guest folder holds the first build's evidence, no `last_failure.json`
  remains, and the removed build's address reading is neither counted toward
  `dhcp_identity_unbounded` nor reported. When the rebuilt guest fails too,
  the cycle is filed under that failure, whatever its class
  (`provisioning_failure` when the VM could not be built again); that
  failure's capture replaces the first build's fixed-name files in the guest
  folder only where it produces them, and the status document keeps the first
  build's results for the stages the rebuilt guest did not reach, with the
  stage that wedged shown as `skipped`. A cycle that fails with
  this class is retried unattended on a rolling 24-hour retry budget of its own
  (`RetryMinutesPerDay` 180), so a host whose guests keep wedging cannot spend
  the budget real step timeouts are retried on; once the budget is spent, the
  usual failure pause runs its length. The runner cannot continue on the same
  boot after a kernel stall. A display-only verdict, which has no
  processor readings, and a guest clock that jumped on its own do not file
  here. It outranks `console_flooded`, because a wedged kernel's repeated
  stall reports can flood the console, and gives way to the guest's own
  statements (a matched failure pattern, a deploy result) and to
  `vm_not_stopped`. A wedge that leaves no such evidence still files under the
  waiting verb's class.

- **`guest_display_stalled`** -- an eligible console wait ended on sustained
  display-driver timeout reports in its own serial capture while the console
  stayed unchanged. The guest kernel can still run, so the owner checks the
  display driver and its kernel version rather than the OCR path or the
  kernel-stall processor counters. A static frame alone cannot file this class.
  It gives way to a proved kernel stall and to explicit guest failure statements.
  The existing bounded login recovery remains the only automatic cold restart;
  the class adds no unattended retry or warm resume. After recovery is exhausted,
  remediation recommends a clean snapshot or new boot and inspection of
  `causeDetail.guestDisplayStallEnd` and `serial-console.log`.

- **`web_step_failed`** -- a page step ended on what its page showed: the
  element was not found, more than one matched, it could not take input, an
  expectation did not hold, a navigation failed, or the page opened a dialog or
  a new window, crashed or closed. It stands beside `ocr_timeout` so that page
  failures count apart from console waits on the dashboard, and because the
  test's author or the site's owner fixes it, not the lab. It is filed from the
  page step's own account (`causeDetail.web`); the same verbs file
  `network_timeout` for a lost tunnel or socket, `ip_not_discovered` for a guest
  without an address and `plan_invalid` for a guest without a browser, a
  protocol refusal or a step that cannot run. It has no unattended retry,
  because a rerun meets the same page, and no warm resume, because a page ends
  with the sequence that opened it and an warm resume finds none.
  Remediation recommends
  `pause_and_inspect`, and repeated failures quarantine the guest as for any
  class.

<a id="42820e91-0016"></a>

### Public surface

| Function | Signature | Used by |
|---|---|---|
| `Register-RecoveryHandler` | `-FailureClass -Handler` | External modules add or override a handler |
| `Register-BuiltinRecoveryHandler` | (no args) | Installs the default handler set at module load |
| `Get-RecoveryHandler` | `-FailureClass` | Dispatcher; introspection |
| `Get-RegisteredFailureClass` | (no args) | Suites that check handler coverage; introspection |
| `Get-RecoveryRecommendationName` | (no args) | Canonical recommendation vocabulary (shared with each verb's SuggestedRecoveries) |
| `Invoke-Remediation` | `-FailureRecord [-LastFailurePath]` | Operator / autonomous loop; returns the recommendation hashtable |
| `Clear-RecoveryHandler` | (no args) | Tests only |

<a id="42820e91-0017"></a>

### Recommendation taxonomy

Each handler returns a hashtable whose `Recommendation` field MUST be
one of the canonical values below, so a streaming consumer can pivot on
a small finite set instead of free-text matching:

| Recommendation | Meaning |
|---|---|
| `retry_immediately` | Transient; re-run the failing step now. |
| `retry_with_backoff` | Likely transient (network blip, rate limit); the caller picks the backoff. |
| `restart_from_snapshot` | Guest state went sideways; restore to the last good snapshot and replay from there. |
| `reconnect` | Transport-level (VNC dropped, SSH session died); rebuild the connection and continue. |
| `pause_and_inspect` | Repeating the step risks burning resources; surface and wait. |
| `operator_intervention_required` | The runner cannot self-recover (vault password wrong, image unsigned). |
| `escalate` | Reserved -- an external handler may return it to flag a novel case for the framework to learn. No built-in handler emits it; the no-handler / handler-error fallback is `operator_intervention_required`. |

<a id="42820e91-0018"></a>

### Inner-cause routing past `retry_exhausted`

An exhausted `retry` reports the outer class `retry_exhausted`, which
masks the deepest verb's actionable cause. The failure record preserves
that cause in `innerFailureClass`; when the outer class is
`retry_exhausted` and the inner class has its own registered handler, the
dispatcher routes on the **inner** class so the recommendation targets
the real failure, not the retry wrapper. `severity` and
`suggestedRecoveries` follow the routed class; the outer class stays
visible as `RoutedFromFailureClass` on the result and `outerFailureClass`
on the `remediation_recommended` event. With no inner class (or no inner
handler) the dispatcher routes on the outer class unchanged.

<a id="42820e91-0019"></a>

### Advisory by design

Handlers return **what the caller should do**, not what they **did**, and a
handler never acts. Acting is the recovery module's job: a repair registers a
precondition, a bounded action, a postcondition probe and a rollback, and the
[ledger](#recovery-result-and-ledger) decides whether it may run again. Wiring
`Repair-VncConnection`, `Wait-SshReady` or `Restore-VMDiskSnapshot` in the same way
is how a handler's advice would become an action, one repair at a time.

<a id="42820e91-001a"></a>

### Registry shape

The registry uses the shared
[`New-YurunaRegistry`](../framework/runner/modules/Test.Registry.psm1)
primitive, so it appears in `Get-YurunaRegistryDirectory` alongside
`SequenceAction`, `HostIO`, `OcrProvider`, and
[`HostCondition`](test-harness.md#host-condition-registry) -- autonomous
tooling enumerates every routing surface through one API.

<a id="42820e91-001b"></a>

### Event emission

Every dispatch emits a `remediation_recommended` NDJSON event
carrying `(failureClass, recommendation, severity, handledBy)` so a
streaming consumer follows what the dispatcher chose without parsing
the recommendation object. When the record's `causeDetail` names the last
guest retry that gave up during the step, the event carries it as
`causeRetryExhausted`: it is the failure's first event sent after the runner
reads the step's execution log. Schema lives in
[`Test.EventSchema`](../framework/runner/modules/Test.EventSchema.psm1) -- the same
validator that gates the cycle event stream.

<a id="42820e91-001c"></a>

### Adding a new failure class

1. Add the new value to the canonical `FailureClass` list in
   [`Test.FailureTaxonomy`](../framework/runner/modules/Test.FailureTaxonomy.psm1)
   AND to the literal `ValidateSet` in
   [`Test.Action`](../framework/runner/modules/Test.Action.psm1)
   (a `ValidateSet` attribute argument must be a constant expression, so
   it can't read the shared array; an `Assert-FailureTaxonomyInSync` call
   at module load warns if the two ever drift). The event-schema
   validator derives its enum from the taxonomy module automatically.
   Built-in infra classes already added this way: `provisioning_failure`,
   `bootstrap_sync`, `plan_invalid`, `image_media_required`, `hypervisor_unresponsive`.
2. Register a handler in
   [`Test.Remediation`](../framework/runner/modules/Test.Remediation.psm1)'s
   built-in block, or from an external module via
   `Register-RecoveryHandler`.
3. The handler is a `param([hashtable]$c)` script block that reads
   `$c.Failure` (the parsed last_failure.json) and `$c.Context`
   (`vmName`, `guestKey`, `hostPlatform`, `stepNumber`, `actionVerb`,
   `severity`, `suggestedRecoveries`, `failureClass`, plus the
   actionability fields `sequenceName`, `sequencePath`,
   `matchedFailurePattern`, `innerFailureClass`, `outerFailureClass`,
   and `reproCommand` -- each an empty string when absent, so a handler
   string-tests without a null guard -- and the `causeDetail` readings
   `consoleStaticSeconds`, `consoleStaticMeasured` and
   `pauseBeforeStepSeconds`, which read `0`, `true` and `0` when absent,
   `webFailure` (a page step's `causeDetail.web`), which reads `0` when
   absent, and the wedged-kernel readings `guestKernelFaultKinds`,
   `silentProcessors` and `guestLivelockedSeconds`, which read as empty
   lists and `0` when absent),
   returning `@{ Recommendation =
   '<enum>'; Rationale = '<short>' }` (optional `Actions`, `HandledBy`,
   `AutoApply`). The dispatcher attaches severity from the failure
   record, not the handler.
4. `Test.Remediation.Tests.ps1` fails if any enum value is missing a
   handler; at run time the dispatcher routes a class with no handler
   to the `unknown` handler.

<a id="42820e91-001f"></a>

## Recovery result and ledger

The runner, the project run and the sequence runner used to say how a cycle went
in three shapes: a Boolean from the sequence engine, a clone result plus an exit
code, a cycle object plus a sidecar file. They now also record one typed result,
and a durable ledger bounds what the runner may repair on its own. Nothing that
existed changed: every exit code, `status.json`, `last_failure.json`,
`last_remediation.json` and the required fields of `runner.cycle.outcome.json`
are as they were. The new data is added beside them.

The code is in [`Test.RecoveryContract`](../framework/runner/modules/Test.RecoveryContract.psm1)
(the result, the shared steps), [`Test.RecoveryLedger`](../framework/runner/modules/Test.RecoveryLedger.psm1)
(the ledger and the repair protocol) and
[`Test.RecoveryActions`](../framework/runner/modules/Test.RecoveryActions.psm1) (the repairs).

<a id="42820e91-0020"></a>

<a id="recoveryresultjson-the-typed-result"></a>

### `recovery.result.json` (the recovery result)

Written under `$YURUNA_RUNTIME_DIR` by every entry point when a run ends, and
replaced each time; `recovery.results.ndjson` beside it keeps one compact line per
result, trimmed to the newest 200. A failed write is a warning and never changes
how the run ends.

| Field | Meaning |
|---|---|
| `schemaVersion` | `1`. |
| `resultId` | A new GUID (N format) per result. |
| `entryPoint` | `runner`, `project` or `sequence`. |
| `cycleGeneration` | `<runnerInstanceId>:<cycle>` for the runner. A one-shot entry point mints `<new guid>:1`, exports it as `YURUNA_CYCLE_GENERATION`, and everything it starts shares it. |
| `durationSeconds` | How long the run took, from its spawn to the result; `0` for a one-shot entry point. The rolling 24-hour retry budget of a failure class adds up the durations of the runner cycles that failed with it. |
| `outcome` | `passed`; `degraded` (nothing failed, but the cycle skipped a planned guest, a quarantined one; exit code 75); `failed` (the tests ran and failed); `infrastructure-fault` (the machinery around the tests failed); `cannot-run` (a precondition such as VM admission refused the cycle); `aborted` (a child died before it could run a cycle). |
| `exitCode` | The exit code the entry point (or, for the runner, the cycle) ended with. |
| `failureClass` | Empty, a [failure class](#why-each-infra-failure-class-exists) of the shared taxonomy, or a runner fault class (below). |
| `fingerprint` | `fp1-` plus 16 hex characters: the SHA-256 of failure class, stage, sequence name and action, each trimmed and lowercased. Counts, timestamps, VM names and addresses are never inputs, so the same failure has the same fingerprint on the next cycle and after a restart. Empty for a pass or a failure without a class. |
| `stage` | The stage of an infrastructure failure (`ConfigGate`, `ProjectClone`, `FrameworkPull`, `VmAdmission`, `CycleOutcome`, `CycleStart`, `CycleSpawn`, `PoolStorage`) or empty. |
| `reason` | Short text, redacted (credentials in URLs, `password=` style pairs, long opaque tokens) and cut at 300 characters. |
| `evidence` | Pointers: `{ kind: file\|record\|event\|command, ref, note }`, for example the `last_failure.json` path or the rejected outcome record. |
| `steps` | The shared steps the run took (`checkout`, `admission`, `replay`, `cycle`), each `{ step, ok, failureClass, reason }`. |
| `recovery` | `{ state, action, attempt, ledgerId, advised }`; see the states below. |

`recovery.state`: `none` (nothing to recover); `advised` (repairs apply but
automatic repair is off, and `advised` names them); `declined` (a repair applied
and its precondition did not hold); `applied` (a repair ran and its postcondition
held, and the next cycle is the proof); `failed` (a repair ran, its postcondition
failed, and rollback ran); `exhausted` (the attempt budget for this fingerprint
and repair is spent). `escalated` is reserved: the ledger records the hand-off to
the operator as an `escalated` line after a failed attempt, and the result reports
that attempt as `failed`. After `failed` and `exhausted` alike the runner takes the
normal failure pause, which is where an operator comes in.

<a id="42820e91-0021"></a>

### Runner fault classes

Eight entries in `RunnerFaultClassEnum` describe the runner rather than a
sequence step. They are outside the shared taxonomy and have no dispatcher
handler:

| Class | Meaning |
|---|---|
| `config_gate_failed` | Configuration validation refused to start a cycle; a failed validation is distinct from a stalled validator. |
| `inner_exited` | The inner runner exited unexpectedly without matching configuration-gate or watchdog evidence. |
| `outcome_unrecorded` | A cycle left no usable outcome record. |
| `vm_admission_occupied` | The cycle-start admission check found an occupied host. |
| `vm_admission_unknown` | The cycle-start admission check could not establish whether the host was available. |
| `preamble_stall` | The watchdog stopped the inner runner after its heartbeat expired during a named preamble phase. |
| `cycle_killed` | The legacy classification for an abrupt or aborted cycle, including a cycle worker that exited before reporting an outcome. |
| `cycle_spawn_failed` | The cycle worker could not be started. |

A watchdog stop during an active cycle uses `wait_timeout` from the shared
taxonomy. `cycle_killed` does not establish that the watchdog stopped a process;
the watchdog records its own decision as `preamble_stall` or `wait_timeout`.

For an attempt that has not completed a cycle, the current fault appears in
`status.json`'s `runnerFault.failureClass`, alongside the attempt identity,
timing, framework commit and evidence pointers. A new attempt fault preserves
the prior completed cycle's verdict, `lastFailure` and history. If the same
attempt started a cycle that is still running, the runner marks that cycle as
failed and supplies a missing `lastFailure` and history row. Runner fault
classes may also appear in a typed result's `failureClass`.

A cycle whose runner was ended from outside -- a host restart, or a signal such
as the SIGHUP of a closed terminal -- leaves no failure record: every process
that would write one is gone. The next runner's startup recovery archives the cycle
as `.aborted.<UTC>` and reports it as `host_restart` when the host has rebooted
since the cycle's last write, and as `runner_ended_by_signal` when it has not
rebooted by the time the sweep runs. A `host_restart` names in `endedBy` what
ended the runner: `signal` when the boot came more than 15 minutes after the
signal, `host-restart` when it came sooner. `runner_ended_by_signal` carries no
`endedBy`, because a signal is always its cause. `signal` and `signalAtUtc` say
which signal it was and when, and `silentSeconds`, present unless `endedBy` is
`host-restart`, how long the host then ran without a runner: from the signal to
the boot, or to the sweep (see the
[event catalog](definition.md#42fa6f45-0030)).

<a id="42820e91-0022"></a>

### The shared steps

The pieces that decide whether a cycle may run, be replayed or count as a pass are
step functions in the contract module, and all three entry points call the same
ones. Each returns the same shape: `Step`, `Ok`, `Skipped`, `FailureClass`,
`Reason`, `Evidence`, plus fields of its own.

| Step | Wraps | Fails as |
|---|---|---|
| `Invoke-CycleCheckoutStep` | `Update-ProjectClone` (clone beside, verify, swap) | `bootstrap_sync`, stage `ProjectClone` |
| `Invoke-CycleAdmissionStep` | `Invoke-HostVMAdmission` | `vm_admission_occupied` (exit 1) or `vm_admission_unknown` (exit 2) |
| `Resolve-CycleReplayStep` | `Resolve-WarmResumeReplayPlan` | not a failure: `Ok` is false with a reason (`no-restore-point`, `restore-point-missing`, `safety-check-unavailable`, `page-session-ended`) and the original failure stands |
| `Publish-CycleOutcomeRecord` / `Read-CycleOutcomeRecord` | the cycle outcome record | `outcome_unrecorded` |

The outcome record may also carry `failureClass` and `detail` (redacted, at most
300 characters), written only when the cycle knows them. They never decide whether
a record is valid. The framework update is the case that needs them: it runs in the
cycle worker, and the runner has to tell a stale git lock from a network failure.

<a id="42820e91-0023"></a>

### `recovery.ledger.ndjson` (what the runner may repair, and how often)

An append-only file under `$YURUNA_RUNTIME_DIR`, one JSON object per line. The
attempt budget used to be a counter in the outer runner's memory, which a runner
restart reset; a deterministic fault that outlived a restart was retried without
bound. The ledger keeps the count where a restart does not erase it, and every
decision is derived from the file, so a new process reading it reaches the same
answer.

| `kind` | Lines |
|---|---|
| `attempt` | `phase`: `started` (written and flushed before the action runs), then one of `succeeded`, `failed`, `declined`, `exhausted`, `rolled-back`, `rollback-failed`, `abandoned`, `escalated`. Carries `attemptId`, `fingerprint`, `failureClass`, `action`, `attempt`, `generation`, `reason`, `evidence`. |
| `resolved` | `scope` `all` or `fingerprint`: a passing cycle re-arms every budget. |

Rules:

1. **No durable record, no repair.** If the `started` line cannot be written, the
   action does not run. A ledger that exists but cannot be read counts as a spent
   budget, not an empty one.
2. **The budget** for a fingerprint and a repair is the number of `started` lines
   after the latest covering `resolved` line and within the last 24 hours. It is
   spent when that number reaches the repair's cap (`cycle.automaticRepair.
   repairAttemptLimit`, default 2; a repair may lower it).
3. **A crash is an attempt.** A `started` line with no terminal line younger than
   10 minutes is another process still working: the repair declines
   (`attempt-in-progress`). Older, it is abandoned: one `abandoned` line is
   appended, it counts as used, and it is never silently re-run.
4. Text is redacted before it is written, and lines that do not parse (a torn
   write) are skipped and counted.
5. Two runner processes can append at the same moment, and .NET appends do not
   serialize across processes: without a guard, lines were lost silently. Every
   append and every compaction therefore holds the companion file
   `recovery.ledger.guard`, opened exclusively; the OS releases it
   when its holder dies. A writer that cannot get the guard within about two
   seconds treats the line as not written, which means no repair.
6. The file is compacted past 256 KB, keeping seven days, every unfinished attempt
   and the latest `resolved` line of each scope.
7. A ledger that cannot be read or written stops every repair, and no ledger line
   can say so. `recovery.health.json` in the runtime directory names the state
   (`ledger-unreadable` or `ledger-unwritable`) until a later attempt writes a
   line again; `/control/runner-status` reports it as `recoveryDisabled`, and the
   status page adds a note to its banner. The runner warns when the state
   starts, not on every refusal, and the pool notifier queues one `pool.alert`
   notice per episode on the pool spool. No `recovery_action` event is emitted,
   because the events mirror ledger lines.

<a id="42820e91-0024"></a>

### The repairs

Automatic repair is off by default (`cycle.automaticRepair.enabled`, see
[test-config.md](test-config.md#42b11c32-000d)). With it off, nothing
is written to the ledger and a result carries `recovery.state` `advised` with the
names of the repairs that would have applied. With it on, the runner tries the
repairs that apply, in this order, and stops at the first that was applied. Each is
idempotent, takes no hypervisor action, and runs only a bounded git command at
most. None has been exercised against a live host; the tests use temporary
repositories and stand-in functions.

| Repair | Applies to | Precondition | Action | Postcondition | Rollback |
|---|---|---|---|---|---|
| `clear_stale_git_lock` | a `bootstrap_sync` failure at stage `FrameworkPull` or `ProjectClone` whose reason names a `.lock` file | a `*.lock` file directly under a repository's `.git` (or under `.git/refs`, three levels deep) is older than 10 minutes, and no `git` process is running on the machine (a process list that cannot be read counts as running, and so does a resident file-system-monitor daemon) | moves each lock into `runtime/recovery.quarantine/<attemptId>/<framework or project>/<path inside the repository>` (never deletes; nothing prunes the folder afterwards) | `git --no-optional-locks status --porcelain` (read-only, so it cannot recreate the lock) exits 0 within 30 seconds in every repository touched | moves the locks back, and never over a lock that has reappeared |
| `reclone_project` | a `bootstrap_sync` failure at stage `ProjectClone` | a project URL resolves (a pool assignment in `project.access.json` that is not `denied`, else `repositories.projectUrl`), and the current `data/work/project/` is not already healthy | `Update-ProjectClone`: clone beside, verify, swap; the previous checkout is kept when it fails | the checkout passes the health check | restores an interrupted swap |
| `end_failure_pause_early` | a failure class the dispatcher maps to a clearly safe retry (`wait_timeout`, `network_timeout`, `ip_not_discovered`, `input_lost`, `instrumentation_failure`, `host_io_blocked`, `guest_kernel_stalled`) | the class is on that list | none: the effect is that the pause ends | always | none |
| `end_failure_pause_on_probe` | a failure class with a registered recovery probe (`hypervisor_unresponsive`, `host_network_degraded`, `pool_storage_full`) | the probe, run by the pause in a short-lived process, says the condition has cleared | none: the effect is that the pause ends | always | none |

`clear_stale_git_lock` and `reclone_project` run before the failure pause (and
`clear_stale_git_lock` also before the hold that follows a failed framework update);
`end_failure_pause_early` runs inside the pause, after a hold of one poll interval
that doubles with each early end the ledger already holds for the fingerprint, to
at most 15 minutes, and `end_failure_pause_on_probe` runs there too, writing its
ledger lines only once a probe says the condition cleared. Both decline with
`class-budget-spent` once the runner cycles that failed with the class took its
rolling 24-hour retry budget (`RetryMinutesPerDay`, 180 by default) in the last 24 hours. A repair that applied replaces the pause, and the next cycle is its
proof: a pass re-arms every budget, and a repeat of the same fingerprint spends it.
When a budget is spent the result says `exhausted` and the normal failure pause
applies.

Every ledger line also emits a `recovery_action` event (`action`, `decision`,
`phase`, `fingerprint`, `failureClass`, `attempt`, `attemptId`, `generation`,
`reason`). `failureClass` is left out when the result has none and when it is a
runner fault class, because the event schema checks the field against the shared
taxonomy; the ledger line keeps it. The older `auto_remediation_applied` event is
still emitted for the early pause end, now with the `attemptId`.

<a id="42820e91-001d"></a>

## Related

- [Action handler contract](test-sequences.md#428e4df6-0029) -- where the class / severity / recovery vocabulary is declared.
- [Test harness](test-harness.md) -- overall architecture.
- [Watchdog and heartbeat protocol](runner-outer-loop.md#watchdog-and-heartbeat-protocol) -- the kill side of self-healing.
- [Runner state machine](runner-outer-loop.md#runner-state-machine) -- the lifecycle that surfaces a fault transition.
- [Per-step perf log](test-perf.md) -- the `step_end` rows this shares a join shape with.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
