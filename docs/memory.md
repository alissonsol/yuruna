<a id="42d69dfa-0001"></a>

# Yuruna memory

This file collects load-bearing rationale comments that used to live
inline in the codebase. Long historical explanations -- "this code is
shaped this way because of incident X on date Y" -- drift out of date
when scattered across files; one place is easier to update and
cross-reference.

Source files stay short -- each large comment block collapses to a
single line of the form:

```
# --- REGION: https://yuruna.link/42d69dfa-0003
```

The semi-GUID resolves to a `### Why <topic>?` heading in this file and stays
stable when the heading is reworded or translated.

Siblings of this file: [Yuruna definitions](definition.md) (terminology),
[vmconfig topic reference](vmconfig.md) (`user-data` topic rationale),
and [Yuruna network workarounds](network.md) (network-specific
rationale). All four use the same `# --- REGION:` convention.

Adding a new entry:

1. Pick the source comment block.
2. Add a `### Why <topic>?` heading here with the migrated content.
3. Run `framework/tools/Sync-DocumentAnchor.ps1 -Update -Path docs/memory.md` to assign the
   heading's permanent anchor.
4. Replace the source comment with a single `# --- REGION:` line using that
   semi-GUID (or `// --- REGION: ...` for Go, etc.).
5. The document's existing semi-GUID catalog entry covers every anchored
   heading, so no `yuruna.link.json` edit is needed for individual topics.

---

<a id="42d69dfa-0002"></a>

## Build / install path

<a id="42d69dfa-0003"></a>

### Why we patch virt-install's phase-1 XML on KVM

The ubuntu.server.24 KVM guest uses `virt-install --cdrom --print-xml=1`,
patches the emitted XML, then `virsh define` + `virsh start` instead of
letting virt-install orchestrate the install. Each piece addresses a
specific virt-install behavior:

- **`--cdrom $baseImageFile` is the install method.** virt-install
  rejects the domain build without one of
  `--location` / `--cdrom` / `--pxe` / `--import` /
  `--boot hd|cdrom`; `--boot cdrom,hd` is not accepted as a
  substitute. The cidata `seed.iso` is added as a SECOND cdrom via
  `--disk` so subiquity can find it at `/dev/sr1` and consume the
  autoinstall config; `--cdrom` owns the install media slot and only
  takes one path.
- **`--wait 0` is critical.** With `--cdrom`, virt-install blocks by
  default until the install completes (~5-10 min). The test runner
  expects `New-GuestVM.ps1` to return promptly so the GUI sequence can pick
  up at "Continue with autoinstall?". `--wait 0` returns immediately
  after defining + starting the domain.
- **UEFI on x86_64** matches the macOS UTM and Hyper-V variants, both
  UEFI-only by their hypervisor's choice. `ubuntu-installer`
  uses `efibootmgr` to add an `ubuntu` UEFI boot entry that takes
  priority over the CDROM in the firmware boot order, so the
  post-install reboot lands on the installed disk's GRUB. Without UEFI
  on legacy BIOS the CDROM would still be priority-1 and the live ISO
  would re-trigger autoinstall in a loop. `ovmf` is pulled by
  `install/ubuntu.kvm.sh` on x86_64; aarch64 already required UEFI
  (no BIOS on virt machine type).
- **The on_reboot dance.** virt-install's `--cdrom` install path is
  two-phase. Phase 1 bakes `<on_reboot>destroy</on_reboot>` into the
  install XML -- that's how virt-install detects "install reboot just
  happened": libvirt destroys the domain on reboot, virt-install sees
  it gone, generates phase 2 XML (no install media,
  `on_reboot=restart`) and starts the domain again. The
  `--events on_reboot=restart` flag does NOT override
  phase 1's hardcoded destroy; verified empirically -- subiquity's
  post-install reboot at ~105 s killed the domain and
  `virsh screenshot failed` looped forever. Letting virt-install do its
  own phase-2 transition requires `--wait > 0`, which blocks until the
  install completes -- equally intolerable for the test runner.
- **Workaround.** Ask virt-install to print the phase-1 XML
  (`--print-xml=1`) instead of starting the domain,
  regex-replace `on_reboot=destroy` to `on_reboot=restart`, then
  `virsh define` + `virsh start` ourselves. With `on_reboot=restart`
  from the start, subiquity's post-install reboot triggers a QEMU
  `system_reset` (NVRAM preserved), UEFI boots the `ubuntu` entry that
  efibootmgr added during install (priority 0 in BootOrder, ahead of
  the still-attached CDROM), and the same QEMU process keeps serving
  QMP screen-dumps to `virsh` -- the harness's OCR loop never sees the
  install boundary.

`--noautoconsole` and `--wait 0` are no-ops with `--print-xml=1` (the
latter only governs install-time blocking, the former only governs
console attach); they're omitted from the `--print-xml` call because
some virt-install versions warn about the combination.

Source:
[`framework/host/ubuntu.kvm/guest.ubuntu.server.24/New-GuestVM.ps1`](../framework/host/ubuntu.kvm/guest.ubuntu.server.24/New-GuestVM.ps1).

<a id="42d69dfa-0004"></a>

### Why we swap boot order 1 and 2 in the install XML?

Even with `on_reboot=restart` patched in, subiquity's post-install
reboot lands back on the live ISO and re-runs autoinstall in a loop --
visible as "Continue with autoinstall?" reappearing right after
`${vmName} login:`. Root cause: OVMF re-evaluates QEMU `bootindex`
hints on EVERY `system_reset` (not just first boot), so the `ubuntu`
`Boot####` entry that subiquity's efibootmgr writes into NVRAM is
overridden by the QEMU hint on each subsequent boot -- back to CDROM,
back to autoinstall.

virt-install `--cdrom` emits the boot ordering in one of two shapes
depending on its version; both must be handled:

- **(a) Per-device, single-quoted (older virt-install):**
  `<boot order='1'/>` on the install CDROM device,
  `<boot order='2'/>` on the qcow2 device.
  Swapping `order=1` <-> `order=2` promotes the qcow2 to priority-1.
  A sentinel-based 3-step swap keeps the second replace from rewriting
  what the first just produced.
- **(b) Domain-level, double-quoted (current virt-install on Noble):**

  ```xml
  <os firmware="efi">
    <boot dev="cdrom"/>
    <boot dev="hd"/>
  </os>
  ```

  libvirt expands this into per-device `bootindex` behind the scenes;
  swapping the two elements has the same effect as the per-device swap.

In both cases, on first boot the qcow2 has no EFI System Partition so
OVMF falls through to the CDROM and the install runs normally. After
install, OVMF still tries the qcow2 first and finds the `ubuntu` boot
entry there. The `seed.iso` has no boot hint of its own in either
emitted XML, so it sits below both entries, unaffected by the swap.

The code errors loudly if neither pattern is present, so a future
virt-install format change surfaces as a noisy failure rather than a
silent regression back into the `virsh screenshot failed` reboot loop.

Source:
[`framework/host/ubuntu.kvm/guest.ubuntu.server.24/New-GuestVM.ps1`](../framework/host/ubuntu.kvm/guest.ubuntu.server.24/New-GuestVM.ps1).

<a id="42d69dfa-0005"></a>

### Why the bootstrap installer must stay ASCII-only?

`install/Install-YurunaHyperVHost.ps1` is invoked from a fresh Windows where
`pwsh.exe` does not yet exist, via the one-liner

```
irm "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/Install-YurunaHyperVHost.ps1?nocache=$(Get-Date -Format yyyyMMddHHmmss)" | iex
```

from the only shell that ships in-box: Windows PowerShell 5.1. PS 5.1's
`Invoke-RestMethod` returns the response body as a string WITHOUT
stripping a leading UTF-8 BOM (`EF BB BF`). When that string is piped
to `iex`, the BOM character (`U+FEFF`) becomes the first token of the
parse stream and PS 5.1 fails the first line with "Unexpected
token at the beginning of the script." Direct invocation as a file
works either way -- both PS 5.1 and pwsh handle BOM-prefixed files on
disk -- but the `irm | iex` path is the documented installer entry
point (see the [installation guide](../install/README.md)) and MUST work.

Consequence: every comment, string, here-doc, and identifier in the
installer file MUST stay plain 7-bit ASCII. No em-dashes, no smart
quotes, no box-drawing characters. If a future edit introduces
non-ASCII content, replace it with an ASCII equivalent (e.g. `--`
instead of an em-dash) rather than adding a BOM.

Source:
[`install/Install-YurunaHyperVHost.ps1`](../install/Install-YurunaHyperVHost.ps1).

<a id="42d69dfa-0006"></a>

### Why the arm64 autoinstall apt block writes a curtin-owned sources.list.d entry?

The macOS UTM ubuntu.server.24 guest is arm64-only. When a cache is
reachable, the autoinstall apt block injects:

- **`proxy`** -- routes apt (and, unavoidably, `http_proxy` /
  `https_proxy`) via Squid.
- **`primary`** -- pins the arm64 mirror to `ports.ubuntu.com` so
  subiquity doesn't elect `archive.ubuntu.com` (the amd64 default)
  and 404 behind the proxy.
- **`geoip: false`** -- skips the HTTPS `geoip.ubuntu.com` lookup that
  otherwise goes through Squid (`http_proxy` is exported globally when
  `apt.proxy` is set -- `subiquity/server/controllers/proxy.py:43-44`)
  and can stall on the Squid CONNECT path, keeping subiquity's
  mirror-election retry loop (`mirror.py:200-227`) alive.
- **`sources_list`** -- legacy `/etc/apt/sources.list` with
  `ports.ubuntu.com` entries.
- **`preserve_sources_list: false`** -- tells curtin it owns the
  sources.
- **`sources.yuruna-ports`** -- curtin writes this entry to
  `/etc/apt/sources.list.d/yuruna-ports.list`. The 24.04 arm64 Server
  squashfs ships `ubuntu.sources` with ONLY a `file:/cdrom` entry, and
  curtin's `primary` modifymirrors step only *rewrites* an existing
  URI -- it cannot add one. With no network URI in `ubuntu.sources`,
  curtin's mirror config never reaches the target and any post-install
  `apt install <pkg>` for a package not on the cdrom fails with
  `E: Unable to locate package`. Writing a separate file under
  `sources.list.d/` bypasses that no-op: apt merges `ubuntu.sources`
  (cdrom) + `yuruna-ports.list` (network).

A background early-commands watcher racing to overwrite
`ubuntu.sources` before post-install lost that race on an observed
arm64 Server install, and the install failed. Curtin-owned sources
land synchronously and deterministically.

The retry loop is the driver of the
"subiquity/Network/_send_update CHANGE enp0s1" console spam -- each
retry's netplan re-apply fires `RTM_NEWLINK` events that subiquity
consumes in `update_link -> _send_update`. Pinning `primary` +
disabling `geoip` makes the mirror election succeed on the first try.

Source:
[`framework/host/macos.utm/guest.ubuntu.server.24/New-GuestVM.ps1`](../framework/host/macos.utm/guest.ubuntu.server.24/New-GuestVM.ps1).

<a id="42d69dfa-0007"></a>

### Why the guest seed's apt Acquire retries are 3 x 30s?

Acquire tuning is a step-budget decision, not a networking preference.
apt blocks on each index fetch, and a sequence step that waits for a
completion marker has a fixed timeout (10-30 min). `Retries 5` x
`Timeout 120` allows ~12 minutes of stalling PER INDEX, so a single
unreachable mirror consumed an entire step budget and the step failed
with the guest still wedged inside apt -- no marker, no error, nothing
to read but a truncated log. Three attempts at 30s bounds one index to
~90s, which leaves the failure legible and the remaining budget
available to the rest of the script. `Timeout` is an inactivity
timeout, not a transfer deadline, so a large `.deb` that keeps
streaming is unaffected.

`Languages "none"` drops the `Translation-*` indexes: fewer objects to
fetch means fewer chances to stall, and the guests never read localized
descriptions.

These values are NOT the guest's only copy, and must not be treated as
proof the installed system has them: whether the installer applies this
block is its business, and an unapplied block is indistinguishable from
an applied one without dumping apt's config on the guest. The ubuntu
update scripts write the same keys to
`/etc/apt/apt.conf.d/99yuruna-acquire` on every run, which is what the
runtime behavior actually rests on. This block still earns its place:
it is the only one of the two that exists during the install itself,
before any guest script has run.

Source:
[`framework/automation/Yuruna.GuestSeed.psm1`](../framework/automation/Yuruna.GuestSeed.psm1).

<a id="42d69dfa-0008"></a>

### Why osinfo-db variant detection parses canonical-token-first?

Ubuntu 24.04 may not be in the host's `osinfo-db` yet (the shipped
package can predate the release). The KVM `New-GuestVM.ps1` probes
`virt-install --osinfo list` and falls back through `ubuntu22.04` ->
`linux2022` generic so a fresh host doesn't fail at VM-create time
with "Unknown OS name 'ubuntu24.04'". Same pattern as
`guest.amazon.linux.2023/New-GuestVM.ps1`.

Each line of `virt-install --osinfo list` is `<canonical>, <aliases>`
(e.g. `ubuntu24.04, ubuntunoble`), NOT one short-id per line. The
parser extracts the canonical id (first whitespace-or-comma-separated
token, trailing comma removed) before equality-checking, otherwise the
lookup never matches even when the variant is present.

Source:
[`framework/host/ubuntu.kvm/guest.ubuntu.server.24/New-GuestVM.ps1`](../framework/host/ubuntu.kvm/guest.ubuntu.server.24/New-GuestVM.ps1).

<a id="42d69dfa-0009"></a>

### Why the amazonlinux KVM guest uses SeaBIOS, not UEFI?

x86_64 amazon.linux.2023 on KVM uses the libvirt default (i440fx + SeaBIOS).
Switching to UEFI/q35 to chase a `dracut-initqueue: starting timeout
scripts` stall broke fresh boots with "No bootable option or device
was found", because the AL2023 KVM cloud image's EFI System Partition
only carries `\EFI\amazon\grubx64.efi` -- it does NOT ship the fallback
`\EFI\BOOT\BOOTX64.EFI` that OVMF requires when the NVRAM has no boot
entries. `New-GuestVM.ps1` calls `virsh undefine --nvram` every cycle, so
the NVRAM is always fresh on first boot and OVMF has nothing to load.
SeaBIOS reads the hybrid GRUB MBR directly and boots cleanly.

That stall under SeaBIOS+i440fx was disk-size truncation (now fixed:
`qemu-img create` with a SIZE smaller than the backing file clips
visible partitions and dracut waits forever for a rootfs device that
never enumerates). If it resurfaces, the next suspects are missing
virtio modules in the initramfs or a stale `root=` on the kernel
cmdline -- root-cause those rather than re-disabling boot entirely.

aarch64 has no BIOS option in QEMU, so UEFI is mandatory there.

Source:
[`framework/host/ubuntu.kvm/guest.amazon.linux.2023/New-GuestVM.ps1`](../framework/host/ubuntu.kvm/guest.amazon.linux.2023/New-GuestVM.ps1).

<a id="42d69dfa-000a"></a>

### Why the macOS UTM ubuntu-server guest uses QEMU and HVF

This guest runs on QEMU+HVF (see the `config.plist.template` comment) to
get a `-vnc` RFB server for focus-independent harness control. HVF on
Apple Silicon does NOT expose nested virtualization, so `/dev/kvm` is
unavailable inside the guest; a cycle that depends on nested virt must
run on a different host (Hyper-V on Windows ships nested virt for Linux
guests).

Source:
[`framework/host/macos.utm/guest.ubuntu.server.24/New-GuestVM.ps1`](../framework/host/macos.utm/guest.ubuntu.server.24/New-GuestVM.ps1).

<a id="42d69dfa-000b"></a>

### Why cache VHDX uses Resize-VHD instead of qemu-img resize?

The Hyper-V caching-proxy-service VM's VHDX is grown to 512 GB for cache
storage (384 GB `squid cache_dir` + ~128 GB OS/logs/headroom). VHDX is
dynamic, so 512 GB is the APPARENT size only -- actual disk consumption
stays low until Squid starts caching (or unattended-upgrades pulls a
kernel). The previous limit for `cache_dir` was 128 GB. The larger cache lets Squid keep
the macOS installation image (approximately 18 GB) and other large objects. See
`maximum_object_size 65 GB` in
`framework/host/vmconfig/caching-proxy-service.base.user-data`.

Prefer Hyper-V's native `Resize-VHD`: `qemu-img` reports
"This image does not support resize" for VHDX files it creates, even
with `subformat=dynamic`. `Resize-VHD` handles VHDX correctly.

Source:
[`framework/host/modules/Yuruna.Image.psm1`](../framework/host/modules/Yuruna.Image.psm1).

---

<a id="42d69dfa-000c"></a>

## Test harness path

<a id="42d69dfa-000d"></a>

### Why YURUNA env vars are snapshotted and re-asserted across inner spawns?

A child process inherits the parent's environment -- `Start-Process`
too, as long as `-UseNewEnvironment` is not passed -- so anything in
`$env:` at spawn time reaches the inner automatically. That implicit
inheritance breaks down quietly when a long-running outer is mutated
mid-run (a module unset / overwrite, or a `Remove-Item Env:X` slipping
through), and the operator only finds out cycles later when the inner
says "no caching proxy". The snapshot in
`Start-TestRunner.ps1` makes the contract explicit:

- Captured ONCE at outer startup (from whatever shell launched us).
- RE-ASSERTED into `$env:` right before every inner spawn, so even if
  intermediate code clobbered a value, the inner sees the value the
  operator set when launching the outer.
- Logged at the banner AND on every spawn so there is a clear record
  of what was forwarded.

The inner pwsh is spawned with `-NoProfile` so the operator's `$PROFILE`
can't re-set these vars AFTER inheritance and override the snapshot.
Without that flag, a profile line like

```
$env:YURUNA_CACHING_PROXY_SERVICE_IP = '192.168.7.223'
```

silently wins in the child even when the operator cleared the var in
the outer shell -- the inner inherited the cleared state but then ran
profile and re-wrote it. That produced a cycle pointing at an external
(stale) cache while `Test-CachingProxy` reported the local
cache correctly. (With config-first resolution, a profile-injected env
value decides a cycle only when `vmStart.cachingProxyIPAddress` is empty or
fails its probe, but the `-NoProfile` snapshot guard still protects
every other forwarded knob.)

Add new `YURUNA_*` knobs to `$script:ForwardEnvNames` when introduced;
only `YURUNA_RUNNER_RELAUNCH` is intentionally outer-internal (set
per-spawn, not snapshotted).

Source:
[`operate/Start-TestRunner.ps1`](../operate/Start-TestRunner.ps1).

<a id="42d69dfa-000e"></a>

### Why the inner spawn uses the call operator instead of Start-Process?

The recurring runner's cycle worker launches the inner `pwsh` through
`Diagnostics.ProcessStartInfo` and `Diagnostics.Process.Start`, then waits on
that process and reads its exit code. Its native stdout remains attached to the
console even when a caller captures the cycle function's typed result, so
descendant services do not inherit a PowerShell success-stream pipe. The
standalone `Invoke-ProjectCycle.ps1` entry point runs its one cycle through the
same dispatcher and cycle worker.

An earlier `Start-Process -NoNewWindow -Wait -PassThru` launch was observed
to remain blocked after the inner emitted its final cycle-end line.
`Start-Process -Wait` waits for the descendant tree, including a host
service intended to outlive the inner. Waiting on the inner process alone
avoids that descendant-lifetime wait; service launchers must also keep
long-lived descendants from holding callers' redirected streams open.

Sources:
[`framework/runner/modules/Test.OuterRunner.psm1`](../framework/runner/modules/Test.OuterRunner.psm1),
[`operate/Invoke-ProjectCycle.ps1`](../operate/Invoke-ProjectCycle.ps1), and
[host service launch constraints](https://yuruna.link/42aaf735-0005).

<a id="42d69dfa-000f"></a>

### Why the diagnostic shows recent .yuruna/ file mtime as cycle footprint?

The yuruna runner streams its real-time log to a transcript in the
bounded `yuruna-transcripts` temp folder, OUTSIDE the project tree
(`Resolve-YurunaTranscriptPath`, called by `Deploy-Resource.ps1` and `Deploy-Workload.ps1`), so the diagnostic
dump can't reach it from the project root. What it CAN show is which
files the last cycle wrote: the top-N most-recently-modified files
under any `.yuruna/` working folder, with mtime and size. On an
aborted cycle the timestamp tells the operator how recent the failure
is, and the last few files hint at which stage was reached:

- mtime stops at a `templates/01-website.yml` -> helm rendered but
  never installed.
- mtime stops at a `terraform.tfstate` -> tofu apply succeeded but the
  workload phase never started.

Source:
[`framework/automation/Get-SystemDiagnostic.ps1`](../framework/automation/Get-SystemDiagnostic.ps1).

<a id="42d69dfa-0010"></a>

### Why the installer's baseline reset removes legacy test VMs?

An install is a "return-to-baseline" operation. Host service +
runner processes are killed earlier (`Stop-YurunaProcess`); their VMs
are not. `Remove-TestVM.ps1` enumerates Hyper-V VMs matching the
`test-` prefix and stops + removes each. `yuruna-caching-proxy-service`
does NOT match this prefix and is preserved.

Skipped when Hyper-V was just enabled in this run -- `vmms` only
exists after the pending reboot, and `Hyper-V\Get-VM` would fail with
the same "permission required" error `Enable-TestAutomation.ps1`
skips for the same reason. Failure on a single VM (locked `.vhdx`,
wedged `vmms`) is non-fatal; a try/catch keeps the cleanup going for
the remaining VMs.

Source:
[`install/Install-YurunaHyperVHost.ps1`](../install/Install-YurunaHyperVHost.ps1).

<a id="42d69dfa-0011"></a>

### Why the log tee writes HTML-encoded severity spans?

`Add-YurunaLogLine` appends one already-stringified line to the
per-cycle transcript via `[IO.File]::AppendAllText`, preserving
`Out-File`'s open/write/close per-call durability without the
PowerShell pipeline + `Out-File` cmdlet overhead -- the thousands of
`Write-*` calls per cycle add up. A failed append is non-fatal
(swallowed to Verbose) so logging never breaks the caller; the catch
uses the fully-qualified `Microsoft.PowerShell.Utility\Write-Verbose`
to bypass the module's own override.

Severity is stamped as a CSS class on a wrapping `<span>` so the
transcript is both eye-scannable (a stylesheet can color
errors/warnings) and machine-filterable (select `.log-error` /
`.log-warning` records) without reparsing free text. Only the message
body is HtmlEncode'd; the span markup is emitted verbatim so it
renders as an element rather than escaped angle brackets inside the
`<pre>`. An unknown/empty severity degrades to
the neutral `log-output` class rather than dropping the record -- the
tag is additive and never gates whether a line is written.

Source:
[`framework/automation/Yuruna.Log.psm1`](../framework/automation/Yuruna.Log.psm1).

<a id="42d69dfa-0012"></a>

### Why port-ownership diagnostics live in one module?

`Test.PortOwner.psm1` is shared by Start-HostService, the test
prelude, the root-artifact scan, the installer, and future health
checks, so the Windows HTTP.sys / `netsh` versus Unix `lsof` dispatch
is written once. Every caller asks the same three questions in the
same order, and the answers are not interchangeable:

**Who holds the port?** `Get-PortListenerPid` uses `netsh` on Windows --
HTTP.sys hides the real owner from `Get-NetTCPConnection` -- and `lsof`
on macOS/Linux. It returns empty when the holder belongs to another
user, because both tools hide those without elevation. Empty means
"no PID resolvable", not "port free", so it cannot be the source of
truth on its own. `netsh` prints its 'Request queue name:' label in the
display language of Windows; a listing that names the port without that
line yields no PID and a diagnostic, because without the queue boundary
every queue's process IDs would read as holders of the port. The parser
returns that case as a flag beside the diagnostic, and
`Resolve-PortOrphan` reads the flag, never the rendered text: it tries no
takeover, which would read the same listing and stop nothing, and its
banner says the label could not be read instead of naming another user
or elevation as the cause. When `netsh` names no holder,
`Resolve-PortOrphan` also reads the TCP table (`Get-NetTCPConnection`) to
name a program that listens with a socket of its own; PID 4, the System
process behind every HTTP.sys listener, is ignored. Such a program is
named in the conflict banner and never handed to the takeover.

**Can we bind?** `Test-PortListenerFree` attempts `http://*:$Port/` and
is the OS-agnostic source of truth: a holder owned by another user
still makes it `$false` even when no PID is resolvable.

**Were we merely not allowed to ask?** `Test-PortPrivilegeBlocked`
separates "something holds the port" from "this process may not RESERVE
the wildcard URL while the port is in fact empty". Wanting the bind and
being permitted to request it are different questions; a failed bind
alone cannot tell them apart.

`Resolve-PortOrphan` is the one opinionated entry point. It reclaims an
orphan pwsh holder this user owns; otherwise it classifies the port as
`Conflict`, or as `PrivilegeRequired` when nothing holds it and the
wildcard reservation was refused. Both outcomes refuse to start -- the
host service binds the same prefix and would fail identically -- but
only one of them has a holder that can be stopped. It returns a
structured result and never exits or throws, so the caller
(Start-HostService) decides how to refuse, and that refusal aborts
the cycle instead of running blind with no host service.

`Get-ProcessOwnerName` and `Get-PortHolderServiceInfo` are the
best-effort identity helpers those classifications report with.

Source:
[`framework/runner/modules/Test.PortOwner.psm1`](../framework/runner/modules/Test.PortOwner.psm1).

<a id="42d69dfa-0013"></a>

### Why warm resume is sound?

On an eligible transient workload failure the runner re-runs the failed
sequence from its last-good step on the SAME live VM, instead of tearing
the guest down and redoing the whole (~40-minute) install from step 0.
`Test.WarmResume.psm1` is only the pure decision core, the checkpoint
reader, and the `warm_resume` event builder; the retry loops live in
the runner (`Test.InnerRunner`, for a guest's workload sequences) and
the orchestrator (`Test.Orchestrator`, for a failed guest entry of an
orchestration chain), and the re-invocation in the engine
(`Invoke-Sequence`'s `-StartStep`, `Invoke-GuestSequenceList`'s
`-ResumeFromSequence` / `-ResumeFromStep`).

Two constraints make it sound. First, resume is attempted only for
genuinely transient failure classes -- the same allow-list the outer
runner's gated automatic repair uses. A hard, deterministic failure would
redo the install and fail again: nothing to gain, a cycle of wall-clock
to lose.

Second, the checkpoint is file-local: `last_failure.json`'s
`repro.resumeFromStep` is the failed step's number in its own sequence file
(the engine numbers steps from a window's offset), and `sequenceName` is that
file's stem. In the runner's workload path each sequence runs as a single
file (`Invoke-SequenceByName`), so the step maps directly onto
`Invoke-Sequence`'s `-StartStep`. An orchestration's guest entry runs a chain
(prerequisites first, `Invoke-TestSequenceChain`), whose `-StartStep` is
chain-global, so `Invoke-OrchestratorGuestRun` maps the file step onto the
chain through that sequence's `globalStart`
(`Invoke-OrchestratorWarmResume` retries the entry in place before the
orchestration scores it). See [failure-schema.md](failure-schema.md).

The mechanism is safe-on-failure regardless: a resume that targets the
wrong VM or step fails and falls through to the ordinary teardown plus
cold re-provision.

The module is a leaf: the runner resolves `Send-CycleEventSafely` at
call time (`Get-Command`-guarded); this module only builds the event
record.

Source:
[`framework/runner/modules/Test.WarmResume.psm1`](../framework/runner/modules/Test.WarmResume.psm1).

<a id="42d69dfa-0014"></a>

### Why warm resume rewinds to a snapshot?

A checkpoint names the step that FAILED, and its class says why that step
stopped -- not how much of its work landed first. An install that unpacked
before its network call died, or a seed script that wrote some rows, leaves
the guest changed; restarting there replays the step onto its own residue,
which is a different run from the one the sequence describes. `loadDiskSnapshot`
is the one action that makes guest state known again, so it is the only honest
place to restart. The contract itself -- event fields, the no-boundary
degradation, step numbering -- is in
[failure-schema.md](failure-schema.md#rewind-to-a-restore-boundary); what
follows is why `Get-WarmResumeRewindStep` and its input are shaped this way.

The scan reads each step's *lead* action, not the name the step carries. A
sequence that nests its restore inside a `retry` block has no `loadDiskSnapshot`
at top level, so reading the wrapper's own name would leave the rewind with no
boundary to find -- and "no boundary" degrades to resuming in place, onto
exactly the residue the boundary exists to discard. Rewinding to the wrapper is
sound because entering it runs that restore first.

With no boundary the checkpoint step is replayed in place only if it merely
observes. Which verbs do is a fact about each verb, so each declares it when it
registers (`Register-SequenceAction -ReplaySafety`) and the resume code only reads
it: a list kept in the resume module would name the verbs known when it was
written, and a verb added later would default to "replay is fine". The default
runs the other way -- a verb that declared nothing is `unclassified` and counts as
unsafe -- and a test over the live registry fails when a registration forgets.
The class is read over the whole step, descending into a `retry` block, because
replaying a wrapper replays everything it holds and its lead verb says nothing
about the steps after it.

The step list comes from the engine's own loader rather than a private parse,
so `steps` is the same flat list `Invoke-Sequence` walks and the indexes are the
ones `-StartStep` counts against. Normalizing that result again would re-reject
it: the loader's output carries a synthesized `baseline` key the normalizer
treats as the legacy shape. Any failure to read yields an empty list, which the
rewind treats as "no boundary known" and leaves the checkpoint alone. A
checkpoint past the end -- a sequence edited since the failure -- is clamped to
the step count so it still gets a boundary from the steps that do exist rather
than no answer at all.

Source:
[`framework/runner/modules/Test.WarmResume.psm1`](../framework/runner/modules/Test.WarmResume.psm1).

<a id="42d69dfa-0015"></a>

### Pester file-scope fixtures

Helper functions and fixtures belong in a `BeforeAll`, which is the
scope Pester shares with every `It` body. A `Describe` body runs
during discovery and its variables and functions are discarded before
any `It` executes, so a fixture defined there is gone by the time a
test reads it.

The tempting shortcut -- assigning fixtures at file scope, above the
first `Describe` -- is **invocation-dependent, and must not be used**.
It resolves under `pwsh -File <suite>` and binds as empty under
`Invoke-Pester -Path <suite>`, where the failure surfaces far from its
cause as `Cannot bind argument ... because it is an empty string`. A
suite written that way therefore reports green one way and red the
other, which is how three suites stayed broken while the set looked
healthy. `framework/runner/modules/Test.SuiteHelperAdoption.Tests.ps1` now fails any
suite that declares no `BeforeAll`.

Two placements that ARE correct and are easy to mistake for the
shortcut: a `BeforeAll` nested inside a `Describe` (shared with that
block's tests), and a file-scope assignment feeding the discovery pass,
such as the case array behind `It ... -TestCases $cases` -- discovery
descends those statements while they are still in scope.

Fixtures are values, not side effects. The file body runs twice
(discovery, then run), so directory creation, file writes and spawned
processes stay inside `BeforeAll` / `It` bodies, where they run once.

Source:
[`framework/runner/modules/Test.Notify.Tests.ps1`](../framework/runner/modules/Test.Notify.Tests.ps1),
[`framework/runner/modules/Test.SingleInstance.Tests.ps1`](../framework/runner/modules/Test.SingleInstance.Tests.ps1),
[`framework/runner/modules/Test.SuiteHelperAdoption.Tests.ps1`](../framework/runner/modules/Test.SuiteHelperAdoption.Tests.ps1).

<a id="42d69dfa-0016"></a>

### Why the guest SSH-user overrides are anchored in the global scope?

`$GuestSshUserOverrides` holds per-cycle overrides for `Get-GuestSshUser`, populated by the runner (`Invoke-InnerRunner` / `Debug-TestSequence`) from the cycle plan's `effectiveUsername`. That is how a workload's `variables.username:` cascade reaches every SSH call site routed through `Get-GuestSshUser`: `Wait-SshReady`, `Invoke-GuestSsh`, `Save-GuestDiagnostic`, the host driver `Send-VMText` / `Send-VMKey` SSH-mode dispatchers, and the inner runner's fetchAndExecute SSH path. The alternative -- a `-Username` parameter threaded through every public signature -- would touch every call site and the host contract for the same outcome.

The table is anchored in the GLOBAL scope because `Save-GuestDiagnostic` and several host drivers `-Force` re-import `Test.Ssh` defensively. A module-scoped `$script:GuestSshUserOverrides = @{}` would be re-initialized on every re-import, wiping the cascade value registered at plan-resolution time and falling SSH auth back to the per-guest default (e.g. `yauser1`) -- breaking exactly the workloads `variables.username:` was meant to serve. This is the same eviction-safe pattern `Test.Output` and the `Test.Registry`-based registries already use. `Set-Variable` / `Get-Variable -Scope Global` is used instead of `$global:` so PSSA's `PSAvoidGlobalVars` stays quiet for the rest of that large module.

Source: [`framework/runner/modules/Test.Ssh.psm1`](../framework/runner/modules/Test.Ssh.psm1).

<a id="42d69dfa-0017"></a>

### Why the test.config.yml cache key includes a content hash?

`Yuruna.Configuration` reads managed `test.config.yml`. It caches the parsed
document by provider and absolute path, reusing it only when the SHA-256 of
the file's complete bytes matches. The hash distinguishes edits that preserve
both size and modification time, such as a checkout or a restored backup.

`Test.Config` reads unregistered YAML, including sequences and snippet
libraries. Its cache uses the absolute path, `LastWriteTimeUtc`, and the
SHA-256 of the first 64 KB. Both readers accept `-NoCache` to force a fresh
parse. The runner uses it when re-reading cycle timeouts.

See [`framework/automation/Yuruna.Configuration.psm1`](../framework/automation/Yuruna.Configuration.psm1)
and [`framework/runner/modules/Test.Config.psm1`](../framework/runner/modules/Test.Config.psm1).

<a id="42d69dfa-0018"></a>

### Why the preflight gate child gets empty-pipeline stdin plus -NonInteractive?

No-prompt discipline, the same two measures every other child in the
harness gets, and neither is redundant.

The empty pipeline input is what redirects the child's stdin. Without
it a native command on the SOURCE side of a pipeline has its stdout
captured and its stdin INHERITED, so inside the child
`[Console]::IsInputRedirected` is `$false` and every prompt guard that
consults it concludes an operator is present -- while the question it
then asks goes into the captured-output buffer, which is printed only
on a non-zero exit. A blocked child never exits, so that is a run
parked forever on a question nobody was shown. `@()` rather than `''`
so the child reads EOF immediately instead of one blank line: a blank
line is an answer, and an invented answer to a consent question is a
silent yes-or-no.

`-NonInteractive` makes an engine-level prompt an error rather than a
wait, which covers the reads that never consult a guard at all. That
error is NOT terminating: the read returns nothing and the child
carries on, so the switch bounds the damage to a wrong answer recorded
in the transcript, and the guards inside the child are still what
decide.

The native-command pipeline is kept deliberately: `$LASTEXITCODE` is
set only by a native command, and a hand-rolled two-pipe drain would
re-introduce the deadlock that a child filling one 64K buffer while the
reader blocks on the other produces. Converting this to
`[Diagnostics.Process]` means changing the exit-code read in the SAME
edit -- a stale `$LASTEXITCODE` of 0 turns a FAILING gate into
`passed = $true`, which is worse than the hang.

Source:
[`framework/runner/modules/Test.ConfigPreflight.psm1`](../framework/runner/modules/Test.ConfigPreflight.psm1).

<a id="42d69dfa-0019"></a>

### Why the SSH readiness probe runs in-process with its own wall-clock cap?

`ConnectTimeout=5` only bounds TCP setup. If the SSH banner /
`kex_exchange_identification` stalls -- or the post-handshake session
goes half-dead, with TCP `ESTABLISHED` on both ends and no data flowing
-- `ssh` has no further timeout of its own. A foreground probe in the
runner runspace would make the outer
`while ((Get-Date) -lt $deadline)` deadline useless: it is checked only
between iterations, so one stuck `ssh` holds the loop forever and
`saveSystemDiagnostic` blows past `Save-GuestDiagnostic`'s cap.

An in-process .NET `Process.Start` + `WaitForExit(timeoutMs)` gives a
hard per-probe cap without the `Start-Job` / `Wait-Job` runspace cost
(~200-500 ms cold-start per iteration; ~18 iterations on a 90 s boot is
4-9 s of pure overhead). On timeout the child `ssh` is killed directly
via `Process.Kill($true)` -- the entire process tree -- which also
closes the OS-level `ssh` a `Start-Job` implementation leaks, since
`Stop-Job` cannot terminate the native child. The `ServerAlive` options
shorten in-flight detection of a half-dead session to ~6 s, so most
probes complete well under the cap on a healthy guest.

Source: [`framework/runner/modules/Test.Ssh.psm1`](../framework/runner/modules/Test.Ssh.psm1).

<a id="42d69dfa-001a"></a>

### Why the host service exposes a /log-upload/ write endpoint?

Subiquity's `error-commands` block runs **inside the installer
environment** -- not the half-built target -- when an install aborts, and
`PUT`s `/var/log/installer/*` here before the VM dies. Without this
endpoint the only failure evidence is the screen OCR; the apt stderr
and curtin trace are lost when the installer drops to a shell. It
mirrors the static `/log/` GET route, so an uploaded file appears in
the dashboard's cycle-log listing as soon as it lands.

The write surface is scoped narrowly:

| Constraint | Value |
|---|---|
| Method | `PUT` or `POST` only |
| Path | `log-upload/<rel>` with no `..` segments |
| Extension | `.log` `.txt` `.json` `.err` `.crash` `.tar` -- what `/var/log/installer/*` actually produces; rejects e.g. `.ps1` / `.exe` upload attempts |
| Body cap | 4 MB (a typical curtin-install.log tail is ~200 KB; the full file ~1-2 MB) |

The path is normalized and range-checked against `$logDir` so nothing
escapes the log mount.

Source: [`operate/service/Start-HostService.ps1`](../operate/service/Start-HostService.ps1).

---

<a id="42d69dfa-001b"></a>

## Host orchestration

<a id="42d69dfa-001c"></a>

### Why orphaned VM cleanup skips Hyper-V's VirtualMachinePath root?

Hyper-V's `VirtualMachinePath` root contains service-owned metadata
that `vmms` keeps open for its lifetime: `data.vmcx` at the root,
`Resource Types\<GUID>.vmcx` per registered provider, plus empty
placeholder subdirs for planned/snapshot/undo state. Walking the whole
tree flags those files as "unclaimed" on a no-VMs host and tries to
delete them -- `vmms` refuses every delete with "file in use",
producing ~26 warnings per cycle on a fresh install. The canonical
VM-data subtree is `Virtual Machines\`; that stays in scope along with
all of `VirtualHardDiskPath`.

Source:
[`framework/host/windows.hyper-v/Remove-OrphanedVMArtifact.ps1`](../framework/host/windows.hyper-v/Remove-OrphanedVMArtifact.ps1).

<a id="42d69dfa-001d"></a>

### Why utmctl list needs a UUID-anchored parser?

UTM 4.x `utmctl list` layout is
`<uuid 36c> <status 9-col-padded><name>`. UUID col is 37 wide
(UUID + 1 padding space); Status col is 9 wide (longest UTM.sdef enum
`starting`/`stopping` is 8 chars). So between UUID and Status there
is exactly ONE space: a `-split '\s{2,}'` parser sees only two tokens
-- `<uuid> <status>` and `<name>` -- and the UUID regex check on
`parts[0]` (44 chars) always fails. `$registeredVMs` then stays empty
and every bundle looks orphaned (the UUID-keyed orphan dedupe path
still works by accident through `Get-UtmBundleUuid`, but the
human-readable "registered VMs" listing is blank). A UUID-anchored
regex avoids the spacing trap entirely.

Source:
[`framework/host/macos.utm/Remove-OrphanedVMArtifact.ps1`](../framework/host/macos.utm/Remove-OrphanedVMArtifact.ps1).

<a id="42d69dfa-001e"></a>

<a id="why-remove-vm-on-kvm-omits-remove-all-storage"></a>

### Why Remove-YurunaVM on KVM omits remove-all-storage?

`libvirt` walks every `<disk>` entry in the domain XML and deletes
the file at each path. For KVM guests in this repo that includes
ATTACHED INSTALL ISOs that live in the SHARED `~/git/yuruna/data/image/<guest>/`
tree:

- **Windows 11:** `--cdrom $winIso`
  (`~/git/yuruna/data/image/windows.11/host.ubuntu.kvm.guest.windows.11.iso`)
  plus `virtio-win.iso` (same dir).
- **Ubuntu Server 24.04:** `--cdrom $baseImageFile`
  (`~/git/yuruna/data/image/ubuntu.env/...iso`).

So `--remove-all-storage` silently deletes the shared install image on each
cycle. For Windows 11, `Save-YurunaVMImage` can adopt an existing local ISO or restore
it from the download agent. If neither supplies the ISO, download it from
Microsoft and place it in the image directory. The per-VM `Remove-Item` call
cleans up everything we created under `~/git/yuruna/data/vms/<vmname>/`, so
`undefine --nvram` plus `--managed-save`, `--snapshots-metadata` and
`--checkpoints-metadata` is sufficient and safe.

Source:
[`framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1`](../framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1).

<a id="42d69dfa-001f"></a>

### Why the libvirt bridge self-heal probes brif and activates the slave?

A bring-up can create and activate the bridge NM connection but never
activate the matching `bridge-slave`, leaving the bridge interface up
with only tap ports (`vnetN`) attached and no LAN uplink. In that
state DHCP loops forever on the bridge,
any guest on this libvirt network stays stranded with no IP, and
`Start-CacheVM.ps1` times out at `Get-VMIP`.

- **Detection:** the bridge's `/sys/class/net/<br>/brif` directory
  lists only `vnet*` / `tap*` ports.
- **Repair:** find NM connection(s) whose `connection.master` is this
  bridge and `nmcli connection up` them. NM deactivates the
  conflicting profile on the slave's NIC (e.g. `netplan-<nic>`) as
  part of the user-initiated activation -- this is the moment SSH may
  flap.

Idempotent and best-effort: a no-op on a healthy bridge or when NM
isn't active. On failure it logs a recovery hint but does not throw --
the caller (`New-YurunaExternalNetwork`) prefers to return the network
name and let the operator see the downstream timeout in full context.

Source:
[`framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1`](../framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1).

<a id="42d69dfa-0020"></a>

### Why the bridge residue sweep covers three backends

`Clear-YurunaExternalBridgeResidue` removes every stranded artifact a
failed bridge bring-up can leave behind, so the next build starts
clean. A half-built bridge strands THREE kinds of state, each from a
different backend, and any one makes the next attempt fail in a new
way:

- **NM connection profiles** (`$BridgeName` / `$BridgeName-slave-*`):
  re-adding on top of them errors out, and feeding NM conflicting
  profiles can trigger its nm-settings-utils.c assertion crash.
- **The netplan file** (`99-yuruna-external.yaml`): systemd-networkd
  keeps claiming the bridge + NIC, and netplan's generated udev rule
  marks them NM_UNMANAGED -- which makes `nmcli connection up <bridge>`
  fail with "Failed to find a compatible device for this connection".
- **The kernel bridge device itself**: deleting the NM profile or the
  netplan file does NOT remove an already-created device, and a
  same-named device NM does not manage also produces that same
  "no compatible device" nmcli failure.

Source:
[`framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1`](../framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1).

<a id="42d69dfa-0021"></a>

### Why Remove-MacHostProxy sets state-off as the LAST step?

`networksetup` has no "remove server" verb; setting `0.0.0.0:0` is
the documented neutralizer. CRITICAL: `-setwebproxy` /
`-setsecurewebproxy` flip the proxy state back ON as a side effect,
so `-setwebproxystate off` MUST be the last step or the system ends
up `Enabled=Yes` pointing at `0.0.0.0` -- and .NET `HttpClient` (which
reads `CFNetworkCopySystemProxySettings`) then fails the next
`Invoke-WebRequest` with
"IPv4 address 0.0.0.0 ... cannot be used as a target address".
The re-enable is silent, so state-off first looks correct and fails
only later.

Public `Remove-HostProxy` in `Yuruna.Host` owns `ShouldProcess`; the
private helper suppresses to avoid a double-prompt.

Source:
[`framework/host/macos.utm/modules/Yuruna.Host.psm1`](../framework/host/macos.utm/modules/Yuruna.Host.psm1).

<a id="42d69dfa-0022"></a>

### Why the group-membership probe uses getent rather than the id command?

`id -nG` reports the RUNNING shell's group set, which was sampled at
login -- on a first install run, `usermod -aG libvirt,kvm` has just
updated `/etc/group` but the parent shell still carries the stale
set, so `id -nG` would falsely claim the user is "not in 'libvirt'
group yet" even though the membership took. Masking that in
`install/ubuntu.kvm.sh` with `sg libvirt -c "sg kvm -c '...'"` does
not help: nested `sg` calls `initgroups()` fresh each time and only
the inner group survives, so the warning keeps firing for the outer
group. `getent` answers the question we actually mean ("is the user a
member?") without depending on the shell's snapshot.

Source:
[`framework/host/ubuntu.kvm/Enable-TestAutomation.ps1`](../framework/host/ubuntu.kvm/Enable-TestAutomation.ps1).

<a id="42d69dfa-0023"></a>

### Why Get-CacheVmCandidateIp emits a bare pipeline?

Callers that need a guaranteed array wrap with `@()`. The bare
pipeline shape avoids three traps:

1. **No leading `,` array-wrap** -- it makes the function emit ONE
   `String[]`; `@(Get-CacheVmCandidateIp ...)` then wraps that into
   `Object[1]` whose sole element is the array, breaking
   `foreach ($ip in ...)` with
   "Cannot convert value to type System.String".
2. **No `[string[]](pipeline)` as the return expression** -- on empty
   input the cast emits a single `$null` instead of zero items, so
   callers get a ghost element.
3. **No outer `@(...)`** -- PSScriptAnalyzer statically infers
   `System.Array` from the `@`-subexpression even with string content,
   tripping `PSUseOutputTypeCorrectly`. The bare pipeline emits
   strings directly.

Source:
[`framework/host/windows.hyper-v/modules/Yuruna.Host.psm1`](../framework/host/windows.hyper-v/modules/Yuruna.Host.psm1).

<a id="42d69dfa-0024"></a>

### Why stash-service bring-up waits for the daemon, not just the VM?

Returning as soon as the VM is registered used to end
`Start-StashVM.ps1` roughly 15-30 minutes before the
service existed: a first boot installs a Go toolchain and compiles the
daemon, and until that finishes there is nothing listening. Everything
downstream inherited that gap. The dashboard's Extension cell has no
link, because the address a link needs comes from the daemon's own
announce and there is no daemon yet to announce -- this host withholds
its own copy of the address whenever the VM sits on a
hypervisor-private network, which is every Wi-Fi UTM host. So the
operator finished a "successful" run and found an unlinked row, with
nothing to tell them it was merely early.

Waiting here costs the build's wall-clock and buys two things: the link
is live when the run ends, and a guest that never finishes building is
reported instead of passing silently. The budget is extended only on
the guest's own answer that cloud-init is still running, and the wait's
progress line quotes what was measured rather than naming a step
nothing observed.

The wait is NOT conditional on the runtime dir: the marker is a
dashboard concern, while readiness is the question of whether the
script's whole purpose was achieved. A host that could not open its
runtime dir must still be told its daemon never started.

Source:
[`operate/service/Invoke-StashService.ps1`](../operate/service/Invoke-StashService.ps1),
the stash part of the shared start that `Start-StashVM.ps1` runs.

<a id="42d69dfa-0025"></a>

### Why the service daemons bind low ports with AmbientCapabilities, not setcap

Every Yuruna service-VM daemon runs as an unprivileged service user and
still has to listen below 1024 -- stash-service on `:22` (the SCP/SFTP
sink) plus `:80`, pool-control-service and download-agent-service on
`:80`. Each installer therefore issues two apparently redundant grants:
a `setcap 'cap_net_bind_service=+ep'` on the installed binary, and an
`AmbientCapabilities=CAP_NET_BIND_SERVICE` line in the systemd unit.
They are not redundant, and only one of them is load-bearing under
systemd.

`setcap` writes a FILE capability into the binary's extended
attributes. The kernel reads it at `execve` and raises the new process's
permitted/effective sets from it -- which is precisely the kind of
privilege gain `no_new_privs` exists to forbid. All three units set
`NoNewPrivileges=true` as part of their hardening block, so the kernel
DROPS the file capabilities at `execve` and the daemon starts with an
empty permitted set. Nothing warns: the unit activates, the daemon
comes up, the `bind()` fails with `EACCES`, and systemd restart-loops a
service that answers on no port at all.

Ambient capabilities work the other way round. They live in the process
and are inherited ACROSS `execve` rather than being granted by it, so
`no_new_privs` has no quarrel with them and systemd can hand the
service user exactly one capability with no setuid anywhere in the
picture. That is why `AmbientCapabilities=CAP_NET_BIND_SERVICE` is the
grant the systemd path actually rests on, and why removing it -- on the
reasoning that "the binary already has the capability" -- takes every
daemon down. `CapabilityBoundingSet=CAP_NET_BIND_SERVICE` alongside it
caps what the unit could ever hold to that same single capability.

The `setcap` call is still kept, because the unit is not the only way
these binaries run. An operator debugging on the guest invokes
`/usr/local/bin/<daemon>` directly, and a direct launch from an
ordinary shell has no `no_new_privs` set -- there the file capability is
the ONLY grant available, and without it the same debug run needs root.
`setcap` itself ships in `libcap2-bin`, which each installer adds to its
apt line for this purpose. All three installers tolerate a
`setcap` failure (`|| true`) precisely because the systemd path does not
depend on it.

Source:
[`framework/guest/ubuntu.server.26/ubuntu.server.26.stash-service.sh`](../framework/guest/ubuntu.server.26/ubuntu.server.26.stash-service.sh),
[`framework/guest/ubuntu.server.26/ubuntu.server.26.pool-control-service.sh`](../framework/guest/ubuntu.server.26/ubuntu.server.26.pool-control-service.sh),
[`framework/guest/ubuntu.server.26/ubuntu.server.26.download-agent-service.sh`](../framework/guest/ubuntu.server.26/ubuntu.server.26.download-agent-service.sh).

<a id="42d69dfa-0026"></a>

### Why the stash guest masks the OS sshd instead of disabling it

The stash service IS the guest's SSH endpoint: it speaks the SCP/SFTP
protocol itself so runners can push cycle output at it with an ordinary
`scp`, which means it must own `:22`. Stock Ubuntu already has OpenSSH
listening there, so one of the two has to go, and the deploy is
deliberately the LAST step of the bring-up -- everything that needed a
conventional SSH login has already happened by then, and afterward
`:22` speaks the stash protocol.

`systemctl disable` does not achieve this. Disabling removes a unit's
own `[Install]` symlinks and nothing else, so the unit stays perfectly
startable by anything that pulls it in by name or activates its socket
-- and stock Ubuntu's `cloud-init-network.service` carries
`Wants=sshd.service`. A merely disabled sshd is therefore back on the
NEXT boot, takes `:22` before the daemon is up, and the daemon dies on
`bind: address already in use` without ever reaching its `:80` listener.
systemd then restart-loops a stash service that answers on no port at
all. The failure is invisible at VM-build time, where the disable ran
after cloud-init had already finished and the daemon did get the port
once.

Masking is the stronger statement: the unit is symlinked to
`/dev/null`, so it cannot be started manually, by a dependency, or by
socket activation. `ssh.service`, `ssh.socket` and the `sshd.service`
alias are all masked -- masking the target unit normally covers its
alias, but naming the alias too costs nothing and does not depend on
how the distribution happens to wire it.

What it costs the operator: this guest has no conventional SSH login
anymore. Console access (the hypervisor's serial or graphical console)
is the way in when the daemon is wedged, and nothing on the host may
assume it can `ssh` into a stash guest. A mask is reversible with
`systemctl unmask ssh.service`, but doing that while the daemon holds
`:22` gives OpenSSH a port conflict of its own -- stop the stash
service first.

Source:
[`framework/guest/ubuntu.server.26/ubuntu.server.26.stash-service.sh`](../framework/guest/ubuntu.server.26/ubuntu.server.26.stash-service.sh).

<a id="42d69dfa-0027"></a>

### Why Set-HostAlias writes the hosts file via a staged sibling swap?

The rewritten hosts file is written UTF-8 WITHOUT a BOM: a leading
`EF BB BF` confuses Linux/macOS resolvers (the first entry is read as
`<BOM>127.0.0.1`). On PS7 `Set-Content -Encoding utf8NoBOM` writes no
BOM and uses platform-native line endings.

The content is staged to a sibling temp file on the same volume, then
swapped in. A crash or disk-full mid-write can never truncate the
live hosts file (the half-written bytes land in the temp), and
`[IO.File]::Replace` preserves the live file's ACLs/owner -- a plain
`Move-Item` would inherit the temp's. If the swap throws, the live
file is left intact and the temp is removed. `[NullString]::Value`
passes a real null for the (declined) backup argument; a bare `$null`
would bind as an empty path and fault.

Source:
[`framework/automation/Set-HostAlias.ps1`](../framework/automation/Set-HostAlias.ps1).

<a id="42d69dfa-0028"></a>

### Why the networkStorage vault sync probes before prompting, and rewrites on drift?

`Sync-StorageCredential` converges every networkStorage user's vault entry onto the credential the REFERENCE host holds, fetched over the token-gated, encrypted endpoint, prompting the operator only for what the reference cannot supply. Two rules earn their keep:

- **Ask the reference what it can do BEFORE asking the operator for anything.** The internal authentication key unlocks the fetch, but a reference host with no key of its own can never serve a credential, whatever the operator types. Prompting for the key, then for every password once the operator skips it, demands by hand precisely the values this sync exists to copy. The capability probe needs no key and turns that into one sentence naming the fix.
- **An existing vault entry is not a reason to stop.** Skipping every user who already had one makes the sync a one-shot bootstrap: a NAS password rotated on the reference never reaches a host holding the old one, and the mount fails with a credential the sync was staring right at. The fetched value is compared against the stored one and written only when they differ, so a re-run converges and a no-op run writes nothing.

Requires the authentication extension; degrades to warnings when it cannot be loaded.

Source: [`framework/runner/modules/Test.HostConfigSync.psm1`](../framework/runner/modules/Test.HostConfigSync.psm1).

---

<a id="42d69dfa-0029"></a>

## System diagnostics

<a id="42d69dfa-002a"></a>

### Why Get-SystemDiagnostic wraps each section in Invoke-DiagnosticSection?

Each diagnostic section runs inside a try/catch helper so a throw in
one section doesn't abort the whole dump. Sub-tools called from a
section already log their own failures via `Invoke-Tool`'s try/catch;
the wrapper is the safety net for inline pipelines (e.g. a `-f` format
mismatch when a regex returns no match on an unfamiliar
`/proc/cpuinfo`) that would otherwise unwind to the script top, run
the `finally` block, and rethrow with no SUMMARY.

The catch records the failing section in `$script:Problems` and
emits the inner exception's `PositionMessage` (file:line:col) so the
operator can jump straight to the failing line.

Source:
[`framework/automation/Get-SystemDiagnostic.ps1`](../framework/automation/Get-SystemDiagnostic.ps1).

<a id="42d69dfa-002b"></a>

### Why the CPU section guards against /proc/cpuinfo AutomationNull?

When `/proc/cpuinfo` has no `model name` line (some ARM cores,
qemu/KVM generic CPU, container-stripped cpuinfos), the pipeline
that extracts it produces `AutomationNull`. The downstream `-replace`
then also yields `AutomationNull`, which `-f` treats as ZERO
arguments -- raising "Index (zero based) must be greater than or
equal to zero and less than the size of the argument list".

The CPU section captures the line first and falls back to a literal
`(unknown -- no "model name" line in /proc/cpuinfo)`, which keeps
the formatter happy and tells the operator why the value is missing
rather than showing a blank field. `@(...)` wraps the
processor-line count because on some PS versions a zero-match
pipeline returns `$null` instead of an empty array, which would
break the downstream `.Count` comparison.

Source:
[`framework/automation/Get-SystemDiagnostic.ps1`](../framework/automation/Get-SystemDiagnostic.ps1).

<a id="42d69dfa-002c"></a>

### Why Get-SystemDiagnostic flags helm releases not in deployed/superseded states?

`helm install` is the most common cycle-aborting step in this
harness: when the chart values are malformed (e.g. an empty
`componentsRegistry.registryLocation` that produces
`/<image>:<tag>`), helm typically exits non-zero with no release
created, leaving the target namespace empty and almost no other
signal in `kubectl get pods`. Listing helm releases + flagging any
release not in a healthy steady state surfaces this failure mode in
the SUMMARY without the operator having to remember `helm list -A`.

`deployed` and `superseded` are the healthy steady states (the
latter is what a prior revision moves to after a successful
upgrade). Anything else -- `failed`, `pending-*`, `uninstalling`,
`unknown` -- is worth flagging.

Source:
[`framework/automation/Get-SystemDiagnostic.ps1`](../framework/automation/Get-SystemDiagnostic.ps1).

<a id="42d69dfa-002d"></a>

### Why empty namespaces are flagged as "helm install never landed"?

On a yuruna cycle the namespace is created early (often by
`helm install` or `kubectl apply`) but the workload manifests come in
a later step; if that step fails silently (helm exit 0 with a
rendered-but-rejected manifest, or a fail-fast that doesn't
propagate), the namespace is left as a tombstone.

The diagnostic excludes the K8s built-ins (`default`, `kube-public`,
`kube-node-lease` are empty by design; `kube-system` and
`kube-flannel` are populated by the cluster bootstrap). Any OTHER
namespace that exists with zero Pods AND zero Deployments is the
smoking gun for "helm install never landed".

Source:
[`framework/automation/Get-SystemDiagnostic.ps1`](../framework/automation/Get-SystemDiagnostic.ps1).

<a id="42d69dfa-002e"></a>

### Why the journalctl sample redacts Get-SystemDiagnostic's own script echo?

PowerShell's `ScriptBlock_Compile_Detail` logging emits the body of
every compiled script (Get-SystemDiagnostic.ps1 included) into the
journal, split across "Creating Scriptblock text (N of M):" entries
whose script body lands on indented continuation lines. Left alone it
dominates the journal sample with an echo of this script.

The redactor catches each such entry via the `(N of M)` marker -- no
end-of-script sentinel needed -- and drops the indented continuation
lines carrying the source.

Source:
[`framework/automation/Get-SystemDiagnostic.ps1`](../framework/automation/Get-SystemDiagnostic.ps1).

<a id="42d69dfa-002f"></a>

### Why the .yuruna/ grep filters trigger-word identifiers via a denylist?

PowerShell preference variables (`$ErrorActionPreference`), helm/k8s
threshold knobs (`failureThreshold`), log-level constants
(`WarningLevel`) and similar identifiers incidentally CONTAIN our
trigger words but are NOT real failures.

Mechanism: each denylist match is wiped from a copy of the line
before re-testing the base pattern. If the stripped line no longer
matches `error|fail|warning`, the original hits were ALL inside
denylisted identifiers -> skip the line. Lines that contain BOTH a
denylisted identifier AND an unrelated trigger word still surface
(e.g. `$ErrorActionPreference = 'Stop'  # real error here` because
stripping `ErrorAction` leaves "real error here").

Pattern: `(?i)\b(?:term1|term2|...)\w*\b` -- `(?i)` makes the deny
match case-insensitive even if the caller passes
`-CaseSensitive`; leading `\b` anchors to a word boundary; trailing
`\w*` eats any camelCase / PascalCase suffix, so `ErrorAction` also
covers `ErrorActionPreference`, and `failureThreshold` covers
`failureThresholdSeconds`. Deny entries are *root identifiers* -- list
the shortest prefix you want suppressed.

The `linesFiltered` counter appears in the tail summary, so an
unexpectedly quiet section still shows the denylist did its job.

Source:
[`framework/automation/Get-SystemDiagnostic.ps1`](../framework/automation/Get-SystemDiagnostic.ps1).

<a id="42d69dfa-0030"></a>

### Why SUMMARY is outside Invoke-DiagnosticSection?

SUMMARY sits OUTSIDE `Invoke-DiagnosticSection` deliberately: if it
threw (which it shouldn't -- it just iterates `$script:Problems`),
there is no later section to fall through to, and the safety net
would swallow the most important section to surface.

Source:
[`framework/automation/Get-SystemDiagnostic.ps1`](../framework/automation/Get-SystemDiagnostic.ps1).

---

<a id="42d69dfa-0031"></a>

## Resource / project pipeline

<a id="42d69dfa-0032"></a>

<a id="why-set-resource-fails-fast-on-empty-tofu-outputs"></a>

### Why Deploy-Resource fails fast on empty tofu outputs?

`tofu output -json` returning `'{}'` means apply ran but every `output`
block evaluated to nothing. The cause is always an upstream silent
failure inside a `null_resource` provisioner -- typically a
`local-exec` script that wrote no JSON to stdout because its
underlying command (a `docker run`, a `pwsh` data-source program)
failed without propagating a non-zero exit. Letting that empty block
flow downstream makes the helm step render an `InvalidImageName` pod,
masking the real cause in a long helm trace.

The throw surfaces the failing resource's template path and the tail
of `tofu.stderr.log`, so the operator lands on the provisioner script,
not on a confused kubelet event.

Source:
[`framework/automation/Yuruna.Resource.psm1`](../framework/automation/Yuruna.Resource.psm1).

<a id="42d69dfa-0033"></a>

### Why tofu init retries before failing?

`tofu init` downloads providers from `registry.opentofu.org`,
`releases.opentofu.org`, and the GitHub release CDN. All three return
transient 5xx under load, and a single blip fails the provider
download. A swallowed first-attempt exit then cascades into
`tofu output -json` returning `{}`, an empty `resources.output.yml`
block, and a helm chart rendering an `InvalidImageName` pod -- the
failure surfaces ~30 minutes downstream from the cause.

The shared Yuruna.Retry backoff (10 s initial delay, jittered
exponential), capped at two minutes and run through a 30-minute window
for init rather than the shared five attempts, waits out an upstream
outage of up to half an hour, as long as GitHub's release endpoints have
answered `504`.
Longer outages still surface, framed as "tofu init failed ... after N
attempts" with the stderr tail attached, so the operator immediately
sees whether it's a 5xx, a checksum mismatch, or something else. When
the last attempt's output names the download that failed, the message
names it too -- its URL without the query, and the status or client
error tofu printed for it -- because a provider is fetched from GitHub's
release hosts and the registry, and a fixed hint naming the
registry sends the reader to the wrong host. The
retry sits **inside** the per-resource helper so the captured
`tofu.stderr.log` records each attempt's exit code separately.

Source:
[`framework/automation/Yuruna.Resource.psm1`](../framework/automation/Yuruna.Resource.psm1).

<a id="42d69dfa-0034"></a>

<a id="why-set-resource-uses-a-saved-planfile-for-apply"></a>

### Why Deploy-Resource uses a saved planfile for apply?

Default `tofu apply` re-runs refresh before applying, which
re-evaluates every `data` source and re-invokes any provisioner
program lookups. A successful plan does not guarantee a successful
apply: the apply pass exercises those external programs a second time,
and pwsh cold-start jitter, transient HTTPS errors, or a briefly empty
stdout are each enough to fail that second read. `data "external"`
blocks are the most common offender -- spawning pwsh, parsing stdin
JSON, and emitting JSON on stdout, on every apply.

Switching to `tofu plan -out=tofu.planfile` followed by `tofu apply tofu.planfile`
makes apply deterministic: the planfile pins all values, no refresh
runs, no external programs re-execute. The class of "plan succeeded
but apply failed" failures collapses to zero.

Defensive fallback: if the planfile is missing at apply time (e.g.
someone called the apply helper directly without a prior plan pass),
the helper logs a verbose note and falls back to a refreshing apply
rather than hard-failing.

Source:
[`framework/automation/Yuruna.Resource.psm1`](../framework/automation/Yuruna.Resource.psm1).

<a id="42d69dfa-0035"></a>

### Why tofu failure throws include the stderr tail?

The per-resource `tofu.stderr.log` lives inside the guest and gets
cleaned up after a failed cycle, so "Inspect $tofuLogFile" alone
forces the operator to SSH into a VM that may no longer exist.
Appending the last 30 lines of that log to every throw makes the
cycle log self-contained -- the test-runner output already captures
the throw message, so the tofu Error frame (header, frame hint, inner
provider message) is preserved with no extra plumbing.

Thirty lines captures a typical tofu Error block (`Error: ...` header
+ 1-2 frame lines + provider message) without flooding the
test-runner log on a multi-screen warning dump. The
helper that builds the tail is null-safe: a missing log file yields
an empty string, so throws that fire before the first
`Add-Content -LiteralPath $tofuLogFile` still surface cleanly.

Source:
[`framework/automation/Yuruna.Resource.psm1`](../framework/automation/Yuruna.Resource.psm1).

---

<a id="42d69dfa-0036"></a>

### Why ubuntu guest update scripts install PowerShell first?

[`framework/guest/ubuntu.server.24/ubuntu.server.24.update.sh`](../framework/guest/ubuntu.server.24/ubuntu.server.24.update.sh)
and the related `ubuntu.server.26` script install `pwsh` before other work where possible.
A subsequent failure can stop the script because of `set -euo pipefail`. The host can then
collect diagnostic data in the guest with
`pwsh -NoProfile -File $HOME/yuruna/framework/automation/Get-SystemDiagnostic.ps1`.

The version is discovered at install time by resolving the GitHub
`/releases/latest` redirect, so this stays current without code edits
when Microsoft ships a new pwsh.

The same install-early rationale applies to the Amazon Linux 2023
guest. AL2023 ships no first-party pwsh package, so its update script
installs the same GitHub release tarball the ubuntu `code.sh` script
uses, which works on both x86_64 and aarch64.

Source:
[`framework/guest/ubuntu.server.24/ubuntu.server.24.update.sh`](../framework/guest/ubuntu.server.24/ubuntu.server.24.update.sh),
[`framework/guest/ubuntu.server.26/ubuntu.server.26.update.sh`](../framework/guest/ubuntu.server.26/ubuntu.server.26.update.sh),
[`framework/guest/amazon.linux.2023/amazon.linux.2023.update.sh`](../framework/guest/amazon.linux.2023/amazon.linux.2023.update.sh).

---

<a id="42d69dfa-0037"></a>

### Why ubuntu guest update scripts pre-extract the yuruna tarball?

Both `ubuntu.server.{24,26}.update.sh` pre-extract the yuruna
framework tarball before the long `apt-get update` / `apt-get upgrade`
block.

If the apt-get block stalls (UTM bridge throughput is the known
culprit on macOS hosts) the cycle watchdog fires, the orchestrator
captures diagnostics, and `Get-SystemDiagnostic.ps1` must already be
on disk -- else `pwsh` exits 64 and writes its usage banner instead of
real guest state.

Tarball-only at this position: the git-clone fallback stays later in
the script because it needs `git`, which requires `apt-get` to work --
exactly what may be stuck.

The same rationale applies to the other supported guests:

- **Amazon Linux 2023**: identical structure with `dnf` in the stuck
  role -- the early extract runs before the long dnf transaction, and
  the git-clone fallback stays late because it needs `git`, which
  needs a working `dnf`.
- **Windows 11**: the update script pre-fetches the tarball before the
  winget / Windows Update stages (the analogous stall risks), while
  the git-clone fallback lives in the late "Materialize" section
  because it needs `git`, which winget may only install in the update
  stage that follows. The host coordinates (`YURUNA_HOST_SERVICE_IP` /
  `YURUNA_HOST_SERVICE_PORT`) come from `C:\ProgramData\yuruna\host.env` -- the
  Windows-side equivalent of the Linux `host.env` injection -- written
  when the host driver supports it; when the file or the variables are
  absent the early-extract block soft-fails into a no-op.

Source:
[`framework/guest/ubuntu.server.24/ubuntu.server.24.update.sh`](../framework/guest/ubuntu.server.24/ubuntu.server.24.update.sh),
[`framework/guest/ubuntu.server.26/ubuntu.server.26.update.sh`](../framework/guest/ubuntu.server.26/ubuntu.server.26.update.sh),
[`framework/guest/amazon.linux.2023/amazon.linux.2023.update.sh`](../framework/guest/amazon.linux.2023/amazon.linux.2023.update.sh),
[`framework/guest/windows.11/Update-WindowsGuest.ps1`](../framework/guest/windows.11/Update-WindowsGuest.ps1).

---

<a id="42d69dfa-0038"></a>

### Why ubuntu / AL2023 guest update scripts wrap Install-Module powershell-yaml with pwsh_retry?

A bare `sudo pwsh -NoProfile -Command "Install-Module -Name powershell-yaml -Scope AllUsers -Force"` fails periodically with:

```
Install-Package: No match was found for the specified search criteria and module name 'powershell-yaml'.
                 Try Get-PSRepository to see all available registered module repositories.
Import-Module: The specified module 'powershell-yaml' was not loaded ...
ConvertFrom-Yaml: The term 'ConvertFrom-Yaml' is not recognized ...
```

Adjacent cycles on the same host with the same `pwsh` build succeed,
so it is not a version regression. PowerShellGet emits that same
one-line error for at least four distinct failure modes, none
discriminable from the rendered text:

| Failure mode | What actually happened upstream |
|---|---|
| PSGallery OData edge 5xx / empty body | `https://www.powershellgallery.com/api/v2/Search()?searchTerm='powershell-yaml'` returned 0 results that one moment |
| NuGet provider bootstrap fetch flake | First `Install-Module` on a fresh pwsh fetches the NuGet provider; if that one GET fails, the search runs without a provider and returns empty |
| DNS / TLS blip in the guest at the install window | systemd-resolved or CA chain transiently unhappy |
| Cache-VM HTTPS CONNECT stall | Squid VM saturated when multiple guests install in parallel |

Wrapping the call in
[`pwsh_retry`](network.md#defining-yuruna-retry-lib) does two things:

1. **Rides out the transient.** Five attempts with jittered
   exponential backoff (10/20/40/80 s base) absorb a couple of minutes
   of PSGallery edge flapping at no cost on the happy path.
2. **Captures the discriminating evidence.** Each attempt's
   `Resolve-DnsName www.powershellgallery.com` + HEAD on
   `api/v2/` is appended to
   `/var/log/yuruna/pwsh-yaml-install.log` along with the
   `Install-Module -Verbose 4>&1` stream, plus a one-shot preflight
   (`Get-PSRepository`, `Get-PackageProvider -ListAvailable`,
   PowerShellGet + PSResourceGet versions) recorded before the loop.

The matching `Import-Module powershell-yaml; ConvertFrom-Yaml 'k: v'`
smoke test lives inside the retried body so a manifest that lands
without a loadable module re-triggers instead of slipping through.

Failure-collector handoff: `Get-SystemDiagnostic.ps1`'s
[GUEST PROVISIONING (Linux) section](definition.md#defining-get-systemdiagnostic)
cats every file under `/var/log/yuruna/` and flags any log
containing `all N attempts exhausted` (the `_yuruna_retry`
exhaustion string) as a problem. The operator gets the full
per-attempt timeline without re-shelling into the guest.

Source:
[`framework/guest/ubuntu.server.24/ubuntu.server.24.update.sh`](../framework/guest/ubuntu.server.24/ubuntu.server.24.update.sh),
[`framework/guest/ubuntu.server.26/ubuntu.server.26.update.sh`](../framework/guest/ubuntu.server.26/ubuntu.server.26.update.sh),
[`framework/guest/amazon.linux.2023/amazon.linux.2023.update.sh`](../framework/guest/amazon.linux.2023/amazon.linux.2023.update.sh).

---

<a id="42d69dfa-0039"></a>

### Why fetch-and-execute tees into a well-known per-run log?

[`framework/automation/fetch-and-execute.sh`](../framework/automation/fetch-and-execute.sh)
tees the inner script's combined stdout/stderr into
`/tmp/yuruna-last-fetch-and-execute.log` so the harness can `scp` it
back on failure (`Copy-FailureArtifactsToStatusLog` copies it into the
sequence's log folder as `last-fetch-and-execute.log`).
The file is truncated at every fetch-and-execute call so it always
holds the LAST script's output -- the most useful post-mortem artifact
for a sequence that ended on a `fetchAndExecute` step.

Without the tee -- say a workload wrapper exits 0 with no useful
output -- that wrapper's console output has already scrolled
off-screen behind the `test-localhost.sh` poll loop, and the OCR
screenshot captures only the polling, not the wrapper.

The header records WHICH script was fetched, so a reader of the file
alone can tell whether the last fetch was the workload wrapper or a
smaller helper (`test-localhost.sh`, etc.). The tee runs in a subshell
so the inner script still sees a "regular" stdout/stderr (some tools
behave differently under a pipe -- e.g. `docker build`'s progress UI).

Source:
[`framework/automation/fetch-and-execute.sh`](../framework/automation/fetch-and-execute.sh).

---

<a id="42d69dfa-003a"></a>

### Why fetch-and-execute self-heals the yuruna_retry library?

[`framework/automation/fetch-and-execute.sh`](../framework/automation/fetch-and-execute.sh)
sources `/usr/local/lib/yuruna/yuruna-retry.sh` at startup so the
inner script (spawned via `bash -c "$script_content"`) inherits
`apt_retry` / `dnf_retry` / `curl_retry` via `export -f`.

Cloud-init drops the library into `/usr/local/lib/yuruna/` at install
time (`write_files: base64`). If that didn't happen (hand-cloned
guest, a future host platform), fetch-and-execute fetches it once from
the resolved `BASE_URL`, and installs it as root only when the download
matches `E_RETRY_SHA` (or the caller waived verification with
`EXEC_ALLOW_UNVERIFIED=1`): every fetched script sources this file, so
bytes nobody vouched for must not become library code. A missing library
is still non-fatal (`[ -r ... ] && . ...`); the inner script runs
without the retry helpers in scope.

Source:
[`framework/automation/fetch-and-execute.sh`](../framework/automation/fetch-and-execute.sh).

---

<a id="42d69dfa-003b"></a>

### Why the Yuruna result-manifest is shaped this way?

`New-YurunaResultManifest` (in
[`framework/automation/Yuruna.Result.psm1`](../framework/automation/Yuruna.Result.psm1)) is
the project-wide contract for what publish-step functions return.

Every key is always present so callers can branch on values without
`ContainsKey` gymnastics:

| Key            | Type            | Meaning                                                                   |
|----------------|-----------------|---------------------------------------------------------------------------|
| `success`      | `[bool]`        | `$true` iff the operation completed without error.                        |
| `skipped`      | `[bool]`        | `$true` iff the operation was a soft no-op (precondition not met, or the [deployment phase ledger](architecture.md#42e568c8-0010) reused an earlier pass). |
| `errorMessage` | `[string]`      | Short human reason on failure, `''` on success.                           |
| `failureClass` | `[string]`      | One of `ok`, `config_error`, `cluster_unreachable`, `chart_invalid`, `tool_failed`, `tool_timeout`, `unknown`. |
| `exitCode`     | `[int]`         | External-tool exit code (kubectl/helm/tofu/docker/etc) or `0` on no-tool failure. |
| `durationMs`   | `[long]`        | Wall-clock duration of the operation.                                     |
| `artifacts`    | `[hashtable[]]` | Zero or more artifact descriptors (`path`, `kind`, `sizeBytes`) for things written to disk. |

`Save-GuestDiagnostic` in
[`framework/runner/modules/Test.Diagnostic.psm1`](../framework/runner/modules/Test.Diagnostic.psm1)
returns a manifest of the same shape family
(`success`/`exitCode`/`skipped`/...). For new functions in `framework/automation/` that
return a manifest, use `New-YurunaResultManifest` from `Yuruna.Result.psm1`. This function
makes the hashtable.

Source:
[`framework/automation/Yuruna.Result.psm1`](../framework/automation/Yuruna.Result.psm1).

<a id="42d69dfa-003c"></a>

<a id="why-set-resource-pre-seeds-tf_plugin_cache_dir"></a>

### Why Deploy-Resource pre-seeds TF_PLUGIN_CACHE_DIR?

`Publish-ResourceList` points `TF_PLUGIN_CACHE_DIR` at an on-disk
provider cache shared across resources and cycles. Once `tofu init`
has fetched a provider, later inits reuse the cached plugin instead of
round-tripping to github.com -- guarding against the
registry-5xx-burst class where releases.opentofu.org /
registry.opentofu.org returns the same 5xx within a tight retry
window: a per-attempt retry loop cannot survive the burst, but a
cached plugin sidesteps it.

The cache is self-populating; nothing external (Squid, network
mirror) needs to be reachable. The operator can override the path via
`TF_PLUGIN_CACHE_DIR`; otherwise it lives under the project's
`.yuruna/` tree so a `yuruna clear` purges it. Upstream's
`plugin_cache_may_break_dependency_lock_file` caveat is harmless here
because every resource is its own working dir with its own
`.terraform.lock.hcl`.

Source:
[`framework/automation/Yuruna.Resource.psm1`](../framework/automation/Yuruna.Resource.psm1).

<a id="42d69dfa-003d"></a>

### Why Publish-ComponentList splits its pipeline through a state hashtable?

`Invoke-ComponentCommand` replays each phase's captured streams via
`Write-Output` so the transcript stays informative, but those strings
would array-wrap the result manifest in `Publish-ComponentList`'s
pipeline output and trip callers' hashtable-shape check
(`$result = Publish-ComponentList ...` becomes `String[]+Hashtable`).
The inner scriptblock's pipeline is therefore split at the call site:
hashtables go to `$state.manifest`, everything else routes to the
host via `Out-Default` (the caller's `Start-Transcript` still
captures it).

State is held in a hashtable so the `ForEach-Object` child scope can
mutate it; a plain `$manifest = $_` would only write the child scope.

Source:
[`framework/automation/Yuruna.Component.psm1`](../framework/automation/Yuruna.Component.psm1).

<a id="42d69dfa-003e"></a>

### Why the chart deploy lints before installing?

A non-zero `helm lint` exit indicates the chart has a
schema/required-field violation that WILL cascade to a failed install
-- e.g. an `image: /<repo>:<tag>` produced when
`componentsRegistry.registryLocation` rendered as `""` because
`resources.output.yml` had `componentsRegistry: {}`. The captured
output goes to the Information stream and the cycle aborts BEFORE
install.

The chart PATH (`.`, the pushed-to work folder) must be passed
explicitly: helm 4 made it a required argument, where helm 3
defaulted it to the current directory. A bare `helm lint` exits 1
with "requires at least 1 argument", which reads as a rejected chart
and fails the cycle before install.

Source:
[`framework/automation/Yuruna.Workload.psm1`](../framework/automation/Yuruna.Workload.psm1).

<a id="42d69dfa-003f"></a>

### Why the chart deploy rolls back pending helm releases pre-flight?

A watchdog SIGKILL of helm mid-upgrade (or a host crash) leaves the
release in a `pending-*` state. Helm's atomic-rollback guarantees
fire only on a helm-detected failure -- a process kill bypasses them.
The next cycle's `helm upgrade --install` then exits with "another
operation in progress", and no auto-recovery is wired downstream. The
deploy therefore probes `helm status` first, detects a `pending-*`
state, and clears it via `helm rollback` (which preserves history) so
the upgrade proceeds cleanly.

Rollback to revision 0 fails when there is no prior good revision
(the first upgrade was the one that was killed); the recovery
then falls through to `helm uninstall --no-hooks` so the next
`upgrade --install` can land a fresh release.

Source:
[`framework/automation/Yuruna.Workload.psm1`](../framework/automation/Yuruna.Workload.psm1).

<a id="42d69dfa-0040"></a>

### Why chart deploys use one atomic helm upgrade?

`helm upgrade --install --atomic` is idempotent in the
"release-already-exists" case (no uninstall/install race window where
the release disappears mid-cycle) AND atomic in the failure case
(automatic rollback to the prior revision on any helm-detected
failure, so an interrupted deployment never leaves a half-rendered
release in the namespace). A two-step uninstall+install pair would, on
a watchdog kill between the two calls, strand the operator with no
release, a dirty namespace, and no recovery beyond a full re-run.

A non-zero exit is still authoritative -- the release did NOT land (or
it landed and was auto-rolled-back). The captured output is ALSO
scanned for helm's terminal error shapes because helm can return 0 on
certain post-render rejections (server-side admission failures that
surface only in the trailing log). Either signal aborts the test
sequence.

The install goes through the shared retry policy with the transient-failure
classifier, like the helm and kubectl tool deployments: an install whose chart or image
fetch fails for a passing reason runs again, over the release
`--atomic` has rolled back, and each attempt is one section of
`helm.stderr.log`. The chart is copied into an emptied work folder first,
so a template the chart dropped is not installed again from an earlier copy,
and a copy that fails stops the deployment. A failed lint, install or tool
deployment puts the last lines of the tool's output into the result's
`errorMessage` (`Get-YurunaOutputTail`, redacted and bounded): the entry
points run at `-LogLevel Error` by default, which drops the lines they print,
and the `YURUNA_RESULT` line is what reaches the host.

Source:
[`framework/automation/Yuruna.Workload.psm1`](../framework/automation/Yuruna.Workload.psm1).

---

<a id="42d69dfa-0041"></a>

## Kubernetes guest bootstrap

<a id="42d69dfa-0042"></a>

### Why the k8s guest configures the docker registry mirror before installing docker-ce?

`/etc/docker/daemon.json` is written **before** `docker-ce` is installed.
The package `postinst` auto-starts `dockerd`, and `dockerd` reads
`daemon.json` only at startup -- inserting the file afterward would
require a service restart and races with workloads that may already be
pulling.

`registry-mirrors` routes every `docker.io` pull through the
yuruna-caching-proxy-service's zot pull-through cache. The cache's
stale-on-error semantics mask upstream rate-limit blips (e.g. AWS ECR
Public returning HTTP 400 for `library/registry:2` manifest HEADs -- an
incident class that has taken out multiple test hosts at once).
`CACHE_HOST` is parsed from the guest's system-wide
`$http_proxy`, falling back to the well-known `yuruna-caching-proxy-service`
hostname.

`insecure-registries` names the cache and the guest's own registry,
`localhost:5000` and `127.0.0.1:5000`. Docker Engine 29.10 and later stop
treating loopback registries as insecure once that key is set, so a file
that names only the cache makes every workload push to the local plain-HTTP
registry fail with `http: server gave HTTP response to HTTPS client`. Guests
install the newest Docker release, so a daemon default that changes
upstream reaches each guest at its next build.

Source:
[`framework/guest/ubuntu.server.24/ubuntu.server.24.k8s.sh`](../framework/guest/ubuntu.server.24/ubuntu.server.24.k8s.sh)
(and its `ubuntu.server.26` sibling).

---

<a id="42d69dfa-0043"></a>

### Why the k8s guest fetches the Flannel manifest from the in-tree path at the pinned tag?

The install applies the Flannel release that `YURUNA_FLANNEL_VERSION` pins and
fetches the in-tree `Documentation/kube-flannel.yml` at that tag instead of a
`kube-flannel.yml` release asset, then checks it against
`YURUNA_FLANNEL_MANIFEST_SHA256` before `kubectl apply`.

A release asset depends on the maintainers attaching one, and a release can
ship without it (v0.28.6 did), so the download 404s and aborts the whole
install under `set -euo pipefail`. `Documentation/kube-flannel.yml` is present
at every tag. It is not byte-identical to the release asset, so the digest pin
names the in-tree file.

The pin replaces resolving the newest release at install time: a manifest that
changes between two builds of the same commit changes the CNI images too, and
the caching proxy warms exactly the images of the pinned manifest. Upstream
publishes no checksum for the in-tree file, so the digest is computed from it
at the tag when the pin is bumped.

Source:
[`framework/guest/ubuntu.server.24/ubuntu.server.24.k8s.sh`](../framework/guest/ubuntu.server.24/ubuntu.server.24.k8s.sh)
(and its `ubuntu.server.26` sibling).

---

<a id="42d69dfa-0044"></a>

### Why the k8s guest installs the OpenTofu release tarball at a pinned version and digest?

OpenTofu is installed from the release tarball
`tofu_<version>_linux_<arch>.tar.gz` on GitHub releases, fetched with
`curl_retry` (the backoff every other fetch in the script gets), checked
against `YURUNA_OPENTOFU_SHA256_<ARCH>` and unpacked into `/opt/opentofu` with
a `/usr/local/bin/tofu` link. The digests come from the release's
`tofu_<version>_SHA256SUMS`, whose GPG signature verifies against OpenTofu's
signing key. The third-party `install-opentofu.sh` is not used: it is fetched
from a moving URL and would run unverified, and it ran its inner fetches with
no retry.

Naming the exact version keeps the guest off the GitHub releases API's
"latest" lookup -- an unauthenticated `api.github.com` call that 403s on rate
limits once many guests share one NAT egress IP. A guest that already has the
pinned version runnable skips the download.

The post-install version check aborts the script when the pinned version is
not runnable, because every downstream `Deploy-Resource` step needs `tofu`; a
missing binary otherwise surfaces far away as an HTTP 503 at the ingress.

Source:
[`framework/guest/shared/ubuntu.k8s.sh`](../framework/guest/shared/ubuntu.k8s.sh).

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
