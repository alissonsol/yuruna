<a id="42dc5bb9-0001"></a>

<a id="windows-hyper-v-host----troubleshooting"></a>

# Windows Hyper-V host troubleshooting

<a id="42dc5bb9-0002"></a>

## ARM64 hosts: `$env:PROCESSOR_ARCHITECTURE` reports the wrong answer

An ARM64 Windows host runs x64 processes under emulation, and inside such a
process `$env:PROCESSOR_ARCHITECTURE` is `AMD64` -- the emulated view, not
the machine. An operator checking the host by hand that way concludes the
machine is AMD64, and the answer differs between an x64 shell and a native
ARM64 one on the same host.

Everything that picks a guest image reads
`[System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture`
instead, which reports `Arm64` for the host whether or not the process is
emulated. That is true of .NET 7 and later -- earlier runtimes, and .NET
Framework (so Windows PowerShell 5.1), report the emulated `X64` there
too, which is why the answer is only trustworthy from `pwsh`. To check by
hand:

```powershell
[System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture
```

An image fetched for the wrong architecture does not fail at download time.
It fails when the VM is started, as a guest that never boots.

<a id="42dc5bb9-0003"></a>

## ARM64 hosts: Amazon Linux 2023 needs qemu-img

Amazon publishes its `hyperv` platform (a zipped VHDX) for x86-64 only.
`guest.amazon.linux.2023/Initialize-GuestImage.ps1` therefore pulls the ARM64 KVM
qcow2 on an ARM64 host and converts it locally, so `qemu-img` has to be on
the machine -- `winget install SoftwareFreedomConservancy.QEMU`. Without it
the script stops with a conversion error after a successful download.

`qemu-img` is not an ARM64-only dependency, though. Hyper-V boots VHDX and
the Ubuntu cloud image the four extension-service guests share ships as
qcow2, so those convert on AMD64 too. Only the Ubuntu Server and Windows 11
guests skip conversion entirely; they install from vendor ISOs.

The QEMU installer does not put `qemu-img` on PATH. Every caller resolves it
through `Resolve-QemuImgCommand`, which falls back to `%ProgramFiles%\qemu`,
so conversion works on a machine where `qemu-img --version` fails at a
prompt. If a report says `qemu-img` is missing, confirm with
`Test-Path "$env:ProgramFiles\qemu\qemu-img.exe"` before reinstalling.

<a id="42dc5bb9-0004"></a>

### The converted ARM64 image does not boot

The conversion is only a container change, and the guest inside it has no
Hyper-V drivers. Amazon's aarch64 kernel package ships no `drivers/hv/`
and no `drivers/net/hyperv/` at all -- no `hv_vmbus`, `hv_storvsc`,
`hv_netvsc`, `hid_hyperv`, or Hyper-V framebuffer. That is consistent with
Amazon publishing the `hyperv` platform for x86-64 only: the ARM64 image is
built for KVM, where the disk and NIC are virtio, and Hyper-V offers
neither. Every device a Gen2 Hyper-V guest has is synthetic and reached over
VMBus.

The failure is therefore not in the download or the conversion, both of
which succeed. GRUB runs (the firmware reads the disk through UEFI, not
through Linux), prints `Booting 'Amazon Linux ...'`, hands off, and the
kernel then never enumerates a root device:

```
dracut-initqueue: timeout, still waiting for following initqueue hooks:
/lib/dracut/hooks/initqueue/finished/devexists-...by-uuid...sh
```

It repeats until the step's whole budget is spent. The guest also never
sends a DHCP DISCOVER -- there is no NIC driver either -- so it is
unreachable by console and by SSH alike, and no host-side setting reaches
any of it: Generation 2, Secure Boot off, a `cidata`-labeled seed on a
SCSI DVD and a hand-built minimal `user-data` all reproduce it exactly.

Reading that boot has a trap of its own, and it is not specific to this
guest. The image pins `console=ttyS0,115200n8 console=tty0` on the kernel
cmdline, and on ARM64 there is no `ttyS0` -- the guest UART is the SBSA
PL011, `ttyAMA0`. A COM port attached with `Set-VMComPort` therefore stays
at zero bytes however far the guest gets, which reads as a dead guest
rather than a console pointed at a UART that does not exist. Override the
cmdline with `console=ttyAMA0,115200n8` to make the boot readable. That
same pin is what keeps the AL2023 framebuffer silent until `getty@tty1`
is enabled -- [vmconfig.md](vmconfig.md#al2023-framebuffer-console)
describes it from the x86 side, where `ttyS0` is a real device.

Console ORDER then decides where the interesting text lands. The last
`console=` on the cmdline becomes `/dev/console`, so with `console=tty0`
last the kernel's own printk still reaches the serial line while userspace
output -- dracut's `initqueue: timeout` warnings among them -- goes only to
the framebuffer, where `GetVirtualSystemThumbnailImage` is the way to read
it. Put `console=tty0` first when the message you need comes from
userspace. Streaming a boot over the synthetic COM port also slows that
boot down, so treat any timing measured through serial as suspect and
confirm it on a VM with no COM port attached.

The Ubuntu Server overlay
([ubuntu.server.hyperv.overlay.yml](../framework/host/vmconfig/ubuntu.server.hyperv.overlay.yml))
picks the serial device inside the installer, where the kernel already
runs the target's architecture: `ttyAMA0` when `uname -m` reports
`aarch64` and `ttyS0` elsewhere, for both `yuruna-serial-journal.service` and
the kernel's `console=` argument, with `console=tty0` still last. The reader's
side of the same question is in `serial-console.info.txt`, beside
`serial-console.log` in the failure folder: `attempts:` and `connects:`
count how often the host-side reader tried to open the COM1 pipe and how
often it succeeded, `lastError:` keeps its last failure, and `lastByte:`
dates the newest byte the log received. A reader that never connected points
at the pipe -- the VM worker creates the server end only while the VM is on,
under the name `Set-VMComPort` was given -- while a reader that connected and
still saved 0 bytes points at the guest's `console=` setting or at a UART that
stopped draining into the pipe.

The journal reaches that UART through `yuruna-serial-journal.service`, not
journald's `ForwardToConsole=`. journald writes to its console tty inline, so
a UART that stops draining blocks journald. Everything that logs to journald
then blocks behind it:
`sudo` and `sshd` hang, while the guest shows almost no CPU, no hung-task
report (the waits are interruptible sleeps) and TCP 22 still open with an SSH
banner. journald's three-minute watchdog restarts it into the same wait. The
service takes that wait in its own process, so a stalled UART costs serial
output and nothing else. It opens the tty for each line, as journald does,
because `agetty`'s hangup at every boot invalidates a descriptor held open.

To recognize a UART stall on an x64 guest, read the `IO Instructions/sec`
counters in `host-samples-*`: thousands per second while the journal flows,
exactly 0 when the UART has stopped. The guest recorder's samples add the
`/proc/tty/driver/serial` counters, the age and wait channel of journald's
clients, and the queue on `/run/systemd/journal/dev-log`. A sample carrying
`recorderPrivilege=sudo-unresponsive` means `sudo` itself hung, and the
sample's remaining reads ran unprivileged.

Three more host-side readings land beside `dhcp.capture.txt` (the pktmon
capture of the guest's DHCP exchange, which also keeps the guest's own ARP
and ICMP frames, so a guest that stopped asking for a lease but kept
answering ARP stays visible) when a step fails:

`vm-network.state.txt` (and `.json`) is the host's view of the guest's link
at failure time: whether the synthetic adapter is still connected to its
switch, the addresses the integration services (KVP) last reported, the
host neighbor-cache entries for the guest's MAC, a TCP 22 probe against
each reported IPv4 address, and the last 20 minutes of the
`Microsoft-Windows-Hyper-V-*` event logs. It answers whether the guest lost
its address or the host lost the guest.

`vm-storage.state.txt` (and `.json`) records the VM's checkpoints and
storage at failure time, while the VM is still registered: the cycle's
teardown deletes it soon after. It lists the checkpoints the Hyper-V module
reports and the ones Hyper-V itself records for the VM's Id, the VM's
checkpoint type and storage paths, and every disk with its parent, where an
`.avhdx` proves a checkpoint was taken whatever it is named. It also lists
the folders that hold those disks and the folders under the virtual hard
disk path changed in the last 30 minutes, plus the Hyper-V and VHDMP events
of the last 20 minutes that name the VM. It answers whether a failed save or
restore met a checkpoint that exists but is not listed, one under another
name, or none at all.

`network-cross-check.json` (and `.txt`) records which of the two ends a
failed cycle gets blamed on were still reachable from the host: the caching proxy
(`http://<cache>:5000/v2/` and `http://<cache>/cache-health`) and the guest
(TCP 22, ICMP, and the neighbor cache for its last proven address). Its
`verdict` -- `proxy-reachable-guest-unreachable`,
`proxy-unreachable-guest-reachable`, `both-reachable`, `both-unreachable`,
or an `-unknown` side when there was no address to probe -- also travels on
the `failure_diagnostic` cycle event as `networkCrossCheck`, so a failure
record can name the end that went silent instead of the one the console
happened to mention. The cross-check runs on every host platform; the
`vm-network.state` and `vm-storage.state` files are Hyper-V only.

Separate `cacheHttpTcp` and `cacheHttpsTcp` records check the web proxy's
listeners, normally ports 3128 and 3129, with configured port overrides.
They retain the address, port, connection result, elapsed time, and error.
Read them alongside the verdict: a reachable registry does not establish that
the HTTPS proxy listener answers, and a successful host probe does not
establish the guest's NAT path or explain a connection that failed earlier.

For ARM64 coverage of this guest use `host.macos.utm` or `host.ubuntu.kvm`,
which present the virtio devices the image drives. On Hyper-V it is an
AMD64-only guest.

<a id="42dc5bb9-0005"></a>

## ARM64 hosts: early Linux boot stalls and the Heartbeat workaround

**Symptom:** a Linux guest boots as far as its VMBus drivers and stops dead.
The console freezes on the three integration-service version lines and never
prints another, so `hv_storvsc` never registers, the root disk never
enumerates, and the installer is never reached:

```
hv_vmbus: Vmbus version:5.3
hv_vmbus: registering driver hv_netvsc
hv_utils: Registering HyperV Utility Driver
hv_utils: Heartbeat IC version 3.0
hv_utils: TimeSync IC version 4.0
        <- nothing further, ever
```

The harness reports it as whatever OCR step was waiting -- for Ubuntu Server
that is `waitForAndEnter: "Continue with autoinstall?"` timing out with the
console static for the whole window -- which points at the wrong thing.
Keystrokes are refused at the same time (`Msvm_Keyboard` returns 32775), for
the same reason: no guest driver has attached to the synthetic keyboard.

**Observed stack:** affected boots report a soft lockup with
`hv_do_fast_hypercall8` at the PC and RCU stalls. A heartbeat response can
reach this function through `heartbeat_onchannelcallback`, `vmbus_sendpacket`
and `vmbus_setevent`, but storage requests also use that path. The stack
alone does not establish a heartbeat rearming defect. Similar boot symptoms
were observed with Ubuntu 24.04, 26.04 and the ISO's HWE kernel.

**Retained workaround:** the Ubuntu guests call `Disable-HyperVHeartbeatForLinuxGuest` at VM
creation, which turns the Heartbeat integration service off on ARM64 and does
nothing on AMD64. Nothing in the harness depends on that service --
`Get-VMIP` resolves through KVP and ARP, and only the caching proxy guest
reads the heartbeat, as one line of a readiness summary. A Windows guest is
unaffected either way and keeps it.

Disabling Heartbeat helped earlier boots, but later installer stalls and
high hypervisor overhead occurred with it already disabled. Keep this
workaround separate from the clockevent investigation below; neither the historical
stack nor a successful boot proves that all workload failures share one cause.

<a id="42dc5bb9-0006"></a>

<a id="arm64-hyper-v-host-a-linux-guest-loses-half-its-cpu-to-hypervisor-intercepts"></a>

## ARM64 Hyper-V host: historical performance observations and vCPU boot configuration

**Symptom:** everything works and everything is slow. The guest boots,
installs, logs in and runs its workloads, but a package step that costs
minutes elsewhere costs tens of minutes here, and step budgets sized on
another host expire on this one. Nothing in the guest or in the harness log
names a cause, because neither can see it.

**Historical observation.** A manual sample on this lab's ARM64 host reported
hypervisor runtime above guest runtime and a high intercept rate while a
two-vCPU Ubuntu guest installed packages. The raw counter capture is not
committed; this heading reflects that historical reading. Treat the readings
as a diagnostic lead, not a reproducible
measurement or proof of a particular cause. Repeat the sample on the current
host and workload before attributing a slow step. Compare package download
time with unpacking time, and check the storage filter stack with
`Test-RunnerConfig.ps1` when investigating disk overhead.

**How to read it.** Sample these while a guest is under load; the instances
do not exist until the VM is running, so expand the wildcard per sample
rather than once:

```powershell
Get-Counter -Counter @(
  '\Hyper-V Hypervisor Virtual Processor(*)\% Guest Run Time'
  '\Hyper-V Hypervisor Virtual Processor(*)\% Hypervisor Run Time'
  '\Hyper-V Hypervisor Virtual Processor(*)\Total Intercepts/sec'
  '\Hyper-V Hypervisor Root Virtual Processor(*)\Total Intercepts/sec'
) -MaxSamples 1
```

**Boot configuration.** The ARM64 Linux VM builders cap the guest vCPU count.
The [host module](../framework/host/windows.hyper-v/modules/Yuruna.Host.psm1) records an
earlier one-vCPU versus two-vCPU boot comparison, but
the underlying timings are not committed. Measure from the same powered-off
checkpoint before changing the cap. Moving-console timeouts and static-console
stalls still require separate diagnosis.

Ubuntu 26.04 provisions with one vCPU on ARM64 to reduce hypervisor traps
during its serial install path. Its start sequence then powers the installed
guest off and restores two vCPUs before Kubernetes workloads, which require
at least two. Ubuntu 24.04 retains the shared Linux guest cap. On AMD64 the
limiter leaves the requested count unchanged.

<a id="42dc5bb9-0012"></a>

### Distinguish external interrupts from hypercalls

Total intercepts alone do not identify their source. The host sampler records
`Total Intercepts/sec` and `Other Intercepts/sec` for guest vCPUs,
plus `External Interrupts/sec` and `Hypercalls/sec` when the installed
performance provider exposes them. Save these readings with the guest console
and disk-latency readings. A VMBus stack or udev timeout alone does not identify
the interrupt source.

Compare these host readings with the guest's timestamped `/proc/interrupts`,
`/proc/softirqs`, and retained kernel stacks. An RCU timer-wakeup warning or a
soft-lockup stack in interrupt handling establishes a guest kernel symptom;
it does not identify a specific host device, timer, driver, or firmware defect.
A clock jump the size of the partition's counter offset is the one link to the
host the recordings can check; see
[guest kernel stalls and counter-offset jumps](#42dc5bb9-0014).
Host external-interrupt rates and guest cumulative IRQ counts measure different
things and must not be treated as the same counter. The
[guest evidence recorder](system-diagnostic.md#423ef7f5-0014) preserves the first
bounded stall report and a following sample outside its rotating history.

The same [host module](../framework/host/windows.hyper-v/modules/Yuruna.Host.psm1) records
a same-kernel clockevent comparison as historical
context. No raw capture or Ubuntu backport recipe for that comparison is
committed here. Reproduce it before treating clockevent selection as a fix
for this host.

PDH can return a success status with an out-of-range per-VP runtime percentage.
The sampler accepts finite cooked values whose PDH status is 0 or 1; it does
not apply a 0-100 range check. It records the PDH status and raw values along
with the cooked value, so inspect those fields before averaging utilization.

<a id="42dc5bb9-0007"></a>

### Budgeting a step on this host

Two ceilings bound a step and they are not interchangeable. A sequence step's
own `timeoutSeconds` fails that step and names it. `cycle.stepTimeoutSeconds`
is the step watchdog: `runner.stepHeartbeat` is touched at the top of every
step, and the outer runner kills the whole inner runner when one step's
heartbeat goes older than that. **Keep every step budget below the watchdog**,
or a slow step costs an unattributed runner kill instead of a precise failure.

Measured on this host for `ubuntu.server.26.code.sh` -- a JDK, the .NET SDK,
and Code with its GTK and X11 closure: 24 packages for the JDK and 149 for
Code. The durations below were measured with Code's full RECOMMENDED closure
installed and are an upper bound on the current script, which asks for Code
with `--no-install-recommends`:

| condition | duration |
|---|---|
| host otherwise quiet | 1373 s (JDK 456, .NET 20, Code 897) |
| a cycle running with the host busy | still short of done at 1810 s; JDK alone 854 s |

Host contention moves this by nearly 2x. A full clean run of the whole chain
measured this step at 2828 s and passed, so the step is budgeted at 3000 s and
`cycle.stepTimeoutSeconds` ships at 3600 s to stay above it. The earlier
2700 s default would have killed that successful run a hundred seconds short
of the end -- as a watchdog kill of the whole inner runner, which names
nothing, rather than a failure naming the step.

<a id="42dc5bb9-0014"></a>

<a id="arm64-hyper-v-host-guest-kernel-wedges-and-counter-offset-jumps"></a>

## ARM64 Hyper-V host: guest kernel stalls and counter-offset jumps

**Symptom:** a Linux guest that has worked for many minutes stops in the middle
of a step -- on this lab's ARM64 host, while a Kubernetes workload builds or
pushes container images, or while the guest's update script upgrades its
packages. The console freezes, SSH stops answering, the recorder heartbeat
goes stale, and the step fails with a `progress-suspect` advisory. While some
processor is still outside the hypervisor's hold, the all-processor livelock
verdict stays `not-livelocked`. Once every processor,
the only one on a one-processor guest, has been held for five minutes, the
verdict turns `livelocked` and `fetchAndExecute`'s wait ends on it, well
before the budget. The same wait also ends on a kernel fault report that
reached the serial console after the wait began, once one processor has
serviced no interrupt for three minutes, which the first shape below shows
within minutes, or once the guest has been silent for three minutes: its
console output unchanged and its recorder's uploads no longer reaching the
host. A wedge can show that silence while every processor still services
interrupts and the console carries only hung-task reports. No silence ends
the wait without the report, and a static console alone is not silence: a
payload can print nothing for minutes, while a busy guest's recorder still
reaches the host at least once a minute.
`causeDetail.guestKernelStallEnd` records which rule ended the wait in `basis`
(`no-interrupts-serviced` or `guest-silent`) with the readings behind it, and
the remediation names the wedged kernel instead of a package mirror. A wait
that ended on either rule, or on the `livelocked` verdict, files the step as
`guest_kernel_stalled` instead of `wait_timeout`. Unless
`cycle.stopOnFailure` is set or another failure of the cycle already
stands, the runner then removes the guest and builds it again once in the same
cycle, and a cycle whose rebuilt guest passes is a pass. When the rebuilt guest
fails with the class too, and
`cycle.automaticRepair.enabled` is on, the runner retries the cycle
unattended on a runner-minute budget of its own (`RetryMinutesPerDay`, 180 in
24 hours), so a host whose guests keep wedging does not spend the budget of
real step timeouts, and once that budget is spent the usual failure pause runs
its length. A guest that wedges without a kernel fault report on the console
and without the verdict, such as the third shape, still spends the whole step
budget, files as `wait_timeout` and is not built again. A wait that times out
before either rule
or the verdict holds keeps its class too, but the record names what the
processor window saw: the progress advisory lists `no-interrupts-serviced`
once a processor has serviced no interrupt for a minute, and an `ocr_timeout`
whose window lists such a processor for two minutes gets the wedged-kernel
advice instead of a diverged workload's. A cold-restart retry's
`retry_attempt` event carries the attempt's `guestKernelStallEnd` and a
summary of its processor window, and the attempt's evidence folder keeps the
boot's `serial-console.log`, which the restart would otherwise delete, when the
boot wrote any; otherwise `serialCapture` in the folder's `vm-diagnostics.json`
says why.

**Signatures.** Three shapes have been seen. In the first the guest kernel
locks up on one processor, and the failure record carries two independent
readings of it:

- `causeDetail.guestKernelFault.serial`, the serial console read from where
  it ended when the failing step started: a soft lockup on one CPU whose stuck
  seconds grow with every report, usually beside RCU stall reports that name
  another CPU as stalled. The serial console carries kernel messages at or
  above the guest's console log level only -- errors and worse with the stock
  Ubuntu settings, so no stack traces -- and a kernel whose CPUs are wedged can
  hold even those and flush them much later. The reading taken when the step
  fails may hold only the first reports; `serial-console.kernel.json`, beside
  the saved `serial-console.log`, reads the newest 16 MiB of it again once the
  capture closes.
- `causeDetail.guestKernelFault.serial.displayStall`, for a console wait that
  timed out while the guest ran: `hyperv_drm` reporting `flip_done timed out`
  and `commit wait timed out` every ten seconds or so. The framebuffer the wait
  reads stopped updating, so it shows a frozen screen while the serial log
  goes on, often to a login prompt. It is no kernel fault and does not file
  the step as one. A login wait inside a cold-restart `retry` does not wait
  for its deadline on it: once three commits in a row have timed out and the
  console has stayed unchanged for 30 seconds, the wait ends with
  `causeDetail.guestDisplayStallEnd` and the retry cold-restarts the guest (see
  [test sequences](test-sequences.md#428e4df6-001c)). The first-login password
  prompts use that path only while the current prompt has typed nothing; a
  stalled wait replays from login. Once that prompt starts typing, or the
  confirming entry has completed, recovery never replays the password flow.
  Every wait outside the bounded first-login retry keeps the stall as a diagnostic.
- `guestLivelock.processorWindow`: one processor in the storm shape, about 91%
  hypervisor time on millions of external-interrupt intercepts per second,
  that services no interrupt at all, so its `noInterruptsServicedSeconds` keeps
  growing, while its sibling runs about two-thirds guest time and takes about a
  thousand virtual interrupts per second -- a CPU spinning in the kernel on its
  1 kHz tick, waiting for the one that no longer services its interrupts. The
  run starts when the silence takes the storm shape, which can be tens of
  seconds after the processor stopped servicing interrupts while it still spun
  in guest code. Idle Linux processors on this host have the storm shape too
  but keep taking tens of interrupts a second, and healthy guests showed a run
  for one or two sample intervals at most.

In the second every processor of the guest ends in that storm shape,
servicing no interrupt, and the verdict turns `livelocked`. On two-processor
guests the console can carry RCU stall reports whose jiffies count runs far
beyond the guest's uptime; on a one-processor guest whose clock jump stayed,
the storm began about a minute after the jump, with the watchdog kills the
third shape shows.

In the third, seen on a one-processor guest, the guest's clock jumps forward
by days and stays there while the kernel keeps running. systemd's
watchdogs see their three-minute limits pass at once and kill networkd,
journald, logind, resolved and udevd; some of the services an upgrade restarts
never exit, even after `SIGKILL`, while others restart normally; and the
step's script never returns. The console holds no kernel report at all, and
the processor goes nearly idle while it keeps servicing its timer.

A jump that stays shows in the console's timestamps whatever the shape.
`causeDetail.guestKernelFault.serial` names it as the kind `clock-jump` when a
console timestamp runs more than a minute past the time since Hyper-V created
the VM, which no boot of it can have exceeded. Kernel records and forwarded
journal lines both count: journald stamps a forwarded line with the guest's
`CLOCK_MONOTONIC` as it forwards it, a kernel record carries printk's clock,
and a jump can move one and leave the other alone.
`clockJump.minimumJumpSeconds` is the least the clock jumped.
`largestForwardLeap` is the newest boot's largest step forward within one kind
of record, from the largest timestamp of that kind before a record to that
record's; the first record of its kind steps from the other kind's largest
earlier timestamp not above it. When the jump happened inside that boot of the
text, the leap that spans it is the most it jumped, and its
`fromUptimeSeconds` dates it in guest uptime; a leap shorter than
`minimumJumpSeconds`, or in another boot than `clockJump.boot`, is not the
jump. A clock that jumped this way reads about the hypervisor's time, which
restarts with the host, so the kind is never named on a VM created before the
host last started, such as a baseline restored after a host restart or a VM
kept for a debug run, nor on one created less than about a minute, plus the
time the console was silent before the step failed, after the host started;
`largestForwardLeap` still shows the leap.
`serial-console.kernel.json` carries the leap but judges no clock, because a
reader reconnects across the VM's restarts, so one log can hold more than
one boot.

**Counter-offset jumps.** The same host sometimes moves a guest's clock
forward by hours or days in one step: an RCU report prints a jiffies count far
beyond the guest's uptime (`largestStallJiffies`), or the recorder's clock
analysis flags `cpu-idle-exceeds-boot-uptime`. The size is not arbitrary.
Measured by those counter readings, it matches the hypervisor's time within a
few seconds of the guest partition's start or reset in most recorded jumps.
That fits a guest that read its counter without the offset the hypervisor gave
its partition. Several jumps showed only in such a counter reading and left
the console's timestamps alone, while others stayed for the rest of the boot.
A console leap is a different measurement: the journal's clock and the jiffies
count can jump by different amounts -- where both were recorded, the
journal's timestamps leapt about 1000 seconds more -- and a leap also counts
the real time between the records on either side of it. Leaps seen only in
console timestamps ran past the hypervisor's time at the boot's start by about
half a minute in one jump and about seven minutes in another, so compare a
jiffies count when there is one. Hypervisor time is the base of the sampled
`% Guest Run Time` counter (its `SecondValue`), and on this host it runs a
constant, about 104 seconds, ahead of the performance-counter time the other
counters carry. The host sampler's rings keep both, so a recorded jump can be
compared with hypervisor time near the boot's start. The rings hold about the
last 35 to 45 minutes, which reaches the boot's start only for a jump found
soon after it, such as an early-boot crawl; for a wedge found by a step that
waited out a half-hour budget, take a sample's hypervisor time and subtract
the seconds since the guest booted (the recorder's `guestClockUtc` minus
`guestClockUptimeSeconds` dates the boot, a few firmware seconds after the
start). A jump during early boot can leave the guest crawling until a cold
restart rescues it; a later one can end in any of the shapes above. Not every
wedge shows a jump.

**Probable cause.** This matches an erratum documented for Qualcomm's X1
(Oryon) processors, the family of this host's Snapdragon X: the counter offset
a hypervisor programs for a guest (`CNTVOFF_EL2`) does not work reliably, and a
non-zero offset leaves the virtual timer interrupt firing continuously. Linux
KVM works around it as `ARM64_WORKAROUND_QCOM_ORYON_CNTVOFF` (commit
`0bc9a9e85fcf`, "KVM: arm64: Work around x1e's CNTVOFF_EL2 bogosity"). An
offset that is not applied explains jumps the size of the offset, and the
continuously firing timer matches the external-interrupt storm on idle Linux
processors, which the Windows guest on the same host does not show. Where a
jump stayed, one one-processor guest's storm stopped as its clock jumped,
while another one-processor guest and a two-processor guest ended with every
processor in the storm. It is a match, not a proof: nothing from the hypervisor's vendor
confirms it. Upstream Linux on Hyper-V ARM64 uses only the architectural
counter and timer
([Hyper-V clocks](https://docs.kernel.org/virt/hyperv/clocks.html)), so no
guest kernel parameter or newer Ubuntu kernel avoids that path.

**What to do.** Nothing in the harness repairs the defect. The runner removes a
guest whose kernel wedged and builds it again once in the same cycle; a guest
rebuilt by the following cycle has usually passed. When the rebuilt guest
fails too, the cycle fails under that failure's class and is retried or paused
as that class is: unattended, as described above, when it is
`guest_kernel_stalled` again, and for the full failure pause when the VM could
not be built again (`provisioning_failure`). A recovered cycle runs two
builds, so it can be reported as over its cycle-time budget. Count the
`guest_kernel_stalled` step failures and the `guest-kernel` degradation events
against cycle results to see how often guests wedge and how often the rebuild
recovers. Report the
readings above to the platform vendor -- above all, jump sizes from RCU
jiffies counts against hypervisor time at each partition's start or reset --
and keep the host's Windows build and firmware current. Treat guest-side
changes -- one vCPU, `nohz=off`, kernels with Hyper-V synthetic timers -- as
experiments that need enough clean cycles to compare, not as fixes.

<a id="42dc5bb9-0008"></a>

## ARM64 Hyper-V host: the first keystroke after a fresh login is dropped

**Symptom:** a typed command arrives missing its first character. The console
shows the shell answering `Command 'cho' not found` to an `echo`, and the
step waiting on that command's output spends its whole budget.

**Where it bites.** Only the first send to a console that has just come up --
a session established seconds earlier by a login. A console that has already
been typed at takes the next command whole. That makes it invisible in most
runs and fatal in the one step that types first, and a lost character does
not fail loudly: it silently turns one command into a different one, which
for a line that begins with a variable assignment or an absolute path can
mean running something other than what was asked for.

**Working around it.** Give the first command a sacrificial leading
character. The Linux sequences type ` echo ...` with a leading space: dropped,
the command still starts at `echo`; delivered, the shell ignores leading
whitespace. Because that step is the first thing typed after a login, it also
absorbs the loss for every step below it. This is a sequence-level
workaround, not a transport fix -- the per-character send path in
`Send-TextHyperV` does not yet prime the console itself.

Related PS/2 delivery traps on this host are in
`docs/host-io.md#hyper-v-ps2-scancode-behavior`: a multi-character payload in
one `TypeScancodes` call arrives as nothing, and a character sent after a
modifier-release burst is swallowed. All three return success.

<a id="42dc5bb9-0009"></a>

## Cleaning up old files

Run `Remove-OrphanedVMArtifact.ps1`. It removes per-VM artifacts (VHDX, seed ISOs, NVRAM, etc.) for any VM that no longer exists in Hyper-V. Downloaded base images (named `host.windows.hyper-v.guest.<name>.*`) are KEPT so later `Initialize-GuestImage.ps1` runs don't re-download them; refresh a base image with the matching `Initialize-GuestImage.ps1`.

<a id="42dc5bb9-0013"></a>

## WMI screenshot size is rejected during early boot

An ARM64 guest can expose a 1024x768 framebuffer while `Get-VMVideo`
reports its configured 1920x1080 mode. Requesting the configured size can
return WMI code 32775 and no image even while the guest is progressing.
On this host, requests for 1024x768 and 640x480 succeeded at the same point.

`Get-HyperVScreenshot` tries the configured size first, then smaller
1024x768 and 640x480 requests when needed. It writes the PNG at the successful
request's dimensions. Click-by-OCR continues to use the window capture path,
whose coordinates match the viewer. An unavailable image alone is insufficient
evidence that the guest has frozen.

<a id="42dc5bb9-000a"></a>

## Screen capture / OCR fails when no monitor is connected to the host

**Symptom:** `Start-TestRunner.ps1` runs, the VM boots fine and is reachable
over SSH, but every captured screenshot is all-black and `waitForText` /
OCR steps time out. Plugging a real monitor into the host (even briefly)
makes the next screenshot capture content; unplugging it makes captures go
black again.

**Cause:** Hyper-V's synthetic GPU on Windows hands the guest framebuffer
to the host's DWM for rendering. DWM is gated on
the host having an active display surface -- with no monitor detected DWM
enters a low-power state and **stops painting the synthetic GPU's
framebuffer**. Both code paths
[Get-HyperVScreenshot](../framework/host/windows.hyper-v/modules/Yuruna.Host.psm1) uses are affected:

- `GetVirtualSystemThumbnailImage` (WMI, the OCR primary path) returns an
  all-black bitmap because the synthetic GPU has nothing to read out.
- `PrintWindow` against the `vmconnect` window (the click-by-OCR fallback)
  returns black because `vmconnect` can't render off-screen without DWM.

This is Windows-side behavior, not a VM-side or harness-side bug. The
guest's own framebuffer (`getty@tty1` etc.) is fine -- nothing on the host
is rendering it.

**Optional fix (opt-in virtual display).**
Set `YURUNA_VIRTUAL_DISPLAY` to a truthy value (`true`/`1`/`yes`/`on`,
case-insensitive) to have the runner attach a *virtual* display that stays
present whether or not a physical monitor is connected, so DWM keeps
painting. Unset or false is a no-op: the host's monitor topology, resolution, and
scaling are untouched -- capture then depends on a real monitor or a
manual fallback below. When enabled it runs
**even when a real monitor is attached**, because gating on "currently
headless" loses a race: a run often starts with a monitor present and then a
**KVM switch** (or an unplugged monitor / closed lid) drops the physical
display mid-cycle. The virtual display is the stable surface the VMs render
through; the physical monitor merely makes it *visible* and can come and go
freely.

**Setting it.** To persist the opt-in across sessions (run elevated):

```powershell
[Environment]::SetEnvironmentVariable('YURUNA_VIRTUAL_DISPLAY', 'true', 'Machine')
```

That writes the registry and broadcasts `WM_SETTINGCHANGE`, but does **not**
update the current process's environment block -- nor any child it launches,
since children inherit the parent's block. So `dir env:` in that shell won't
show it, and a new terminal only picks it up if launched from Explorer / the
Start menu (not as a child of the shell that set it). The runner sidesteps
this: `Test-YurunaVirtualDisplayEnabled` (the gate behind
`Install-YurunaVirtualDisplay` and the scale enforcement) checks the live
process variable first, then the persisted **User** then **Machine** scope --
so a runner started from the same stale shell still attaches the display. An
explicit per-shell value wins, so a one-off
`$env:YURUNA_VIRTUAL_DISPLAY = 'true'` (or `'false'` to override a persisted
opt-in for that shell only) takes effect immediately.

The attach is a **per-cycle** step, not an enable-time one, because the
physical monitor can come and go between cycles. The inner runner re-runs
`Initialize-HostDisplay` (-> `Install-YurunaVirtualDisplay`) at the start
of every cycle (idempotent),
and `Remove-TestVM.ps1` tears it down via `Remove-HostDisplay`
(-> `Remove-YurunaVirtualDisplay`, a `deviceinstaller64 enableidd 0`) when
a machine stops running tests, so a stale/duplicate monitor left by a
mid-cycle KVM switch does not linger. `Enable-TestAutomation.ps1` does not
attach it.

It downloads the Amyuni `usbmmidd_v2` indirect-display driver to a
machine-wide cache (`%ProgramData%\Yuruna`), verifies a pinned SHA-256
(fails closed on mismatch), stages the signed driver, and activates one
virtual display (`deviceinstaller64 enableidd 1`). Idempotent -- an
already-active virtual display short-circuits the step, so it never stacks
extra monitors, and success is confirmed against the *usbmmidd* monitor
(not a generic monitor count, which a still-attached physical display
would satisfy). The activation may not survive a host reboot; the
next cycle's `Initialize-HostDisplay` re-activates the monitor without
re-downloading or re-staging the driver.
Install/activation/teardown transcripts land in
`data/log/VirtualDisplay/usbmmidd.log`.

**Manual fallbacks** (for hosts where auto-provisioning can't run -- host
is offline, the checksum doesn't match, or driver install is locked
down):

1. **HDMI dummy plug** (~$5-10). Plugs into a physical port; Windows
   treats it as a real display and DWM keeps rendering. Survives
   reboots, no driver install. Good for dedicated test hosts.
2. **Virtual display driver** -- the software equivalent of the dummy
   plug, installed by hand.
3. **Keep an RDP session connected to the host** -- `mstsc` from any
   other machine, even idle and minimized. RDP creates a virtual
   display surface for the session; closing it reverts to the
   headless symptom.

If auto-provisioning fails, the per-cycle `Initialize-HostDisplay` step
falls back to a one-line warning that points back at this section, and
`Get-HyperVScreenshot` writes a verbose-level note when the WMI thumbnail comes
back all-black.

<a id="42dc5bb9-000b"></a>

## Host windows open on an invisible monitor (virtual display extends instead of duplicating)

**Symptom:** With a physical monitor attached (e.g. via a KVM switch),
windows are half off the visible screen, and opening Display Settings or
similar windows sends them somewhere you can't see. Dragging a window back
to the physical monitor works, but the phantom desktop region remains.

**Cause:** the opt-in virtual display (above) attaches in **extend**
mode by default, so the host desktop spans the physical monitor *plus* an
invisible region on the virtual one. A Windows clone (duplicate) binds
**only when every active display shares one identical mode**. usbmmidd's
native mode is 1920x1080, so when the physical monitor is at any other
resolution (2560x1440, 4K, a laptop panel) there is no common mode and
Windows keeps the desktop extended.

**Automatic fix.** After attaching the virtual display, the per-cycle
`Initialize-HostDisplay` step calls
[`Set-YurunaDisplayCloneAndResolution`](../framework/runner/modules/Test.HostCondition.Windows.psm1),
which:

- **pins the virtual display to 1920x1080 first** -- it powers up at a
  1024x768 default too small for OCR, and the clone step below would not
  otherwise resize it while the desktop is extended;
- makes the **virtual** monitor the **primary at desktop origin (0,0)**, so
  the captured surface survives the physical monitor being unplugged -- a cable
  unplug hot-removes the primary, and if that were the physical monitor the
  guest-console capture would freeze on a stale frame. Because the topology is a
  clone, the operator still sees the same image on the physical monitor
  while it is attached;
- **resolution policy** -- the physical monitor is **always normalized to
  1920x1080** so it shares the virtual display's only mode and the clone can
  bind, **downscaling** a higher-resolution monitor for the run (the accepted
  cost of an always-duplicated surface). The exception is an exotic panel that
  advertises **no 1920x1080 mode at all**, which stays extended because no
  common clone mode exists -- the virtual display stays primary even then, so
  the capture surface remains independent of the physical;
- applies clone (duplicate) topology via
  `SetDisplayConfig(SDC_TOPOLOGY_CLONE)` (falling back to
  `DisplaySwitch.exe /clone`) **whenever the physical monitor supports
  1920x1080** -- i.e. essentially always;
- **verifies** clone by re-reading every active display's desktop position
  (in a clone they all sit at `(0,0)`; any non-`(0,0)` means extended);
- forces the **primary's display scale to 100%** live via the CCD
  per-monitor DPI device-info call (OCR needs 100%; the registry knobs in
  `Set-WindowsHostConditionSet` are the persisted backstop, applied only
  on next sign-in);
- **pulls any window whose center sits off the primary** back onto it, so a
  window can't strand on an extended (invisible) virtual display -- this also
  covers the exotic-panel case that stays extended.

Idempotent: it does nothing once converged (already duplicated / already
100% / no stray windows), so the screen does not flicker each cycle.
Transcripts land in `data/log/VirtualDisplay/usbmmidd.log`.

Topology (clone vs extend) is mostly a **host-operability** concern (stranded
windows), but the virtual display's **resolution, scale, and health are not**:
the WMI-thumbnail capture comes back all-black when DWM has no live surface to
paint, and the vmconnect-window capture crops or mis-scales when the surface is
below 1920x1080 or above 100% scale -- either of which makes OCR silently time
out on text that is on the guest console but not in the captured frame. Hence
the resolution floor and 100% scale are enforced here, not just the topology.
After changing the interop in that module, **restart the runner**: the
`Yuruna.DisplayConfig` interop type is compiled once per process, so a new
method only appears in a fresh process.

<a id="42dc5bb9-000c"></a>

## Add-VMDvdDrive fails: "service account does not have permission to open attachment"

`New-GuestVM.ps1` fails attaching the base ISO with `0x8007053C` / `0x80070005`,
even when elevated. This is **ACL bloat**, not a permissions problem: each
VM adds a per-VM ACE to the shared base image and `Remove-YurunaVM` never removes
it, so the file's DACL eventually hits the ~64 KB limit and Hyper-V can no
longer add the next VM's ACE. The harness prunes stale per-VM ACEs
before each attach and during cleanup. Full explanation, manual
remediation, and diagnostics: [Hyper-V base-image ACL bloat](vmconfig.md#hyper-v-iso-ace-bloat).

<a id="42dc5bb9-000d"></a>

## Display text scale must be 100% for OCR

OCR on VM screenshots (Tesseract, `Get-HyperVWindowScreenshot`) degrades when
the host display scales above 100%. `vmconnect` renders the guest
framebuffer through the DPI-scaled compositor; the upscaled bitmap
defeats Tesseract segmentation and `waitForText` silently times out on
text a human reads fine. Fresh Windows 11 (HiDPI, 4K) ships at 125% or
150%.

When `YURUNA_VIRTUAL_DISPLAY` is truthy, `Set-WindowsHostConditionSet`
therefore resets three independent scaling knobs (HKCU). All require sign-out to take effect; a warning
fires if any value changed.

| Knob | Registry | Reset to |
|------|----------|----------|
| Per-monitor DPI (Settings -> System -> Display -> Scale) | `HKCU:\Control Panel\Desktop\PerMonitorSettings\<id>\DpiValue` (offset from `RecommendedDpiValue`; 0 = recommended, negative = smaller) | 100% (i.e. `-RecommendedDpiValue`) |
| System-wide DPI fallback (non-per-monitor-aware processes) | `HKCU:\Control Panel\Desktop\LogPixels` + `Win8DpiScaling` | 96 + 1 |
| Windows 11 text size (Settings -> Accessibility -> Text size) | `HKCU:\Software\Microsoft\Accessibility\TextScaleFactor` | 100 |

<a id="42dc5bb9-000e"></a>

## ICMP echo (ping) and the host firewall

For `ping <host>` to work two conditions must hold: (a) an enabled Allow
rule for inbound ICMPv4 Echo Request in every profile whose interface you
want ping on -- Windows ships built-in rules ("File and Printer Sharing
(Echo Request - ICMPv4-In)") in all three profiles (Domain, Private,
Public) but DISABLED -- and (b) no higher-precedence block rule matches. A
custom `-InterfaceAlias`-scoped rule (e.g. for `vEthernet (Default
Switch)`) does not make ping work on its own: disabled built-ins coexist
with it untriggered, and Windows Firewall does not merge them. The
reliable fix (applied by `Test.HostCondition.Windows.psm1`) is to enable
the built-in echo-request rules across all profiles. This opens ping on
the LAN NIC too (expected -- operators also ping the host from peers for
diagnostics); no TCP is exposed. A custom scoped rule is still created
in case built-ins are missing (stripped server SKUs, GPO).

<a id="42dc5bb9-000f"></a>

## Host clock skew reaches the guests

Hyper-V seeds a guest's virtual RTC from the host clock at power-on. A host
whose clock is not disciplined starts every VM equally wrong; a few seconds
into boot the guest's own NTP client reaches a real time server and
**steps** the clock to true time, landing in the middle of whatever the
guest is starting.

The symptom is nowhere near the cause. On a Kubernetes guest the step
leaves the control-plane static pods and part of the workload `Running`
but never `Ready` -- with no probe-failure events, because kubelet recorded
their status at a timestamp now in the future (`kubectl` prints their age
as `<invalid>`). Services lose every endpoint and each NodePort refuses,
while `curl http://<podIP>:8080/health` from the node answers `200`. A
test that waits on a NodePort times out.

Not Hyper-V-specific -- all three hosts report and repair the clock the
same way, described in [test-harness.md](test-harness.md#the-host-clock).
On Windows: `Assert-WindowsHostConditionSet` measures against a public NTP
server (`Get-HostClockSkew`, direct UDP -- the Windows Time service is
exactly what is broken on a drifting host) and warns once per cycle past
120s of skew. The cycle runs on. Repair needs an Administrator shell no
unattended loop has, so it lives where someone can authorize it:
`Test-RunnerConfig.ps1` reports the skew and offers the fix.

`Sync-WindowsHostClock` -- reached from `Set-WindowsHostConditionSet`, so
`Enable-TestAutomation.ps1` applies it -- fixes the underlying state: W32Time
set to Automatic, started, and resynchronized. W32Time ships trigger-started,
so on a lab host that never joins a domain it can sit stopped for weeks --
long enough to drift by hours. To repair by hand (elevated PowerShell):

```powershell
Set-Service W32Time -StartupType Automatic
Start-Service W32Time
w32tm /resync /force
w32tm /stripchart /computer:time.windows.com /samples:1 /dataonly   # verify
```

<a id="42dc5bb9-0010"></a>

## Host metrics and the commit limit

A Hyper-V host can refuse a VM allocation with `0x800705AA` while the host's
commit charge briefly exceeds its available commit budget. Physical free memory
alone cannot explain that refusal. The exporter and local sampler preserve the
commit charge and limit alongside CPU, storage, and VM evidence.

Disk capacity is a separate admission check. Before each VM start, the driver
checks the volume that holds its configuration/runtime state, credits only
physically allocated `.vmrs` bytes, and reserves 2 GiB of headroom. A sparse
file's logical length is not reusable capacity. Volume identity follows mount
points and junctions, and available bytes honor the caller's storage quota.
Known shortages stop before `Start-YurunaVM`; an unavailable probe is reported as
unknown and leaves the normal startup attempt in place. Numeric disk-full
errors are retained even if capacity recovers before a later reading.

A project can declare topology-wide requirements in
`test/host-storage.requirements.json` (schema version 1). Each `virtualMachines`
entry supplies `name`, `startupMemoryBytes`, and `additionalStorageBytes`;
the policy also supplies `hostPlatform` and `reserveBytes`. Optional
`provisioningMemoryBytes` describes the peak sequential provisioning VM on
Hyper-V's default configuration volume before its storage is moved. On a shared
volume, the larger of that peak and the final topology's runtime requirement is
charged, since those phases do not overlap. Separate configuration and VHD
volumes are checked independently, with one reserve per volume. An explicit
zero startup requirement describes a VM that retains disks but will be stopped
before the final topology runs.

Additional disk allowances are project policy, not measured future growth or
guarantees. Existing VHD/checkpoint chains are reported with bounded traversal;
admission does not delete files, change VM paths, or resize disks. A project
should check growth before provisioning and recheck actual runtime requirements
before concurrent starts, without charging the same growth allowance twice.
When capacity is insufficient, reclaim only storage known to be disposable or
move the VM store to a volume with sufficient capacity, then retry.

Windows hosts publish `http://<host>:9182/metrics` with the collectors `cpu`,
`hyperv`, `logical_disk`, `memory`, `net`, and `os`. The `net` collector and
the `virtual_network_adapter` and `virtual_switch` Hyper-V sub-collectors
publish `windows_net_*`, `windows_hyperv_virtual_network_adapter_*` and
`windows_hyperv_virtual_switch_*`, which the proxy's Prometheus keeps: they
are the only series in which a host uplink or vSwitch fault leaves a
trace, so a guest that blames the caching proxy can be checked against what
its own adapter and switch were doing at that minute. The commit pair is
`windows_memory_commit_limit` and `windows_memory_committed_bytes`. Installation
and convergence request these collectors without making an unavailable exporter
a cycle failure. The service is automatic and its TCP 9182 firewall rule is
scoped to `vmStart.cachingProxyIPAddress`, or `LocalSubnet` when no scrape address is
configured. Convergence preserves unrelated service arguments and restores the
prior command line if the changed service fails its readiness probe.

Each cycle converges existing installs under a 60-second process bound, including
the collector set, wildcard listener, automatic service, and firewall coverage
on all profiles. Healthy services are never restarted. Command-line changes
report `command line: previous -> new` before writing, preserving custom
configuration-file paths and unrelated flags. A successful local probe does not
prove reachability from Prometheus: a running exporter with local samples and a
remote scrape timeout requires checking its listener and inbound firewall scope.

Readiness and capability are separate. A healthy payload can contain Hyper-V
host metrics while no VM is running. Guest runtime and dispatch-wait capability
are then `not-applicable`; with a running VM, missing series are `absent`, not
zero. The sampler records the actual build-info sample, exporter service command
line, VM census, and capabilities. Missing VM enumeration remains unknown.

Metric names depend on the installed exporter version. v0.31.8 publishes guest
and hypervisor runtime as
`windows_hyperv_hypervisor_virtual_processor_time_total{state="guest"|"hypervisor"}`;
newer documentation calls this `..._mode_time_total`. These are cumulative
seconds, so a per-instance `rate()` gives processor-time share. Keep VM/VP labels,
and exclude `_Total` before combining instances. The stock collector does not
publish intercept counts or costs. Its raw `CPU Wait Time Per Dispatch` series
omits the PDH base and must not be interpreted as average dispatch latency;
the local sampler retains the cooked PDH value and counter type instead.
See the [versioned collector source](https://github.com/prometheus-community/windows_exporter/blob/v0.31.8/internal/collector/hyperv/hyperv_hypervisor_virtual_processor.go)
and [PDH conversion](https://github.com/prometheus-community/windows_exporter/blob/v0.31.8/internal/pdh/collector.go).

The outer runner starts a dedicated host sampler outside the inner runner's
process tree. Every 15 seconds it collects per-instance runtime, intercepts and
cost, dispatch wait, context switches, frequency/performance, DPC/interrupt time,
disk latency/queues, and memory commit/paging. Each attached VHD or VHDX also
reports its own `Hyper-V Virtual Storage Device` latency, queue length, write
operations and bytes per second, and flush count: a guest can stall on its disk
while `PhysicalDisk` shows the host's disk idle, and `PhysicalDisk` counts no
flushes. It discovers actual localized PDH
names through the host inventory and Perflib IDs. An inventory capability means
a path exists; each sampled row separately reports valid or unavailable data.
Version-specific counters that are absent remain explicitly marked as unavailable.
Per-cause intercept rates split `Total Intercepts/sec` by source: hypercalls,
register traps (`SysReg Accesses/sec` on ARM64; `MSR Accesses/sec` and
`IO Instructions/sec` on x64), virtual, synthetic, hardware and pending
interrupts, memory intercept messages, and nested page faults. A processor
trapping millions of times a second then names what it is trapping on.

The inner runner reads the same recording to judge whether a guest is
livelocked: every vCPU of the VM at least 80% busy, with the
hypervisor holding at least 88% of that time, in an unbroken run of samples.
Healthy guests on the ARM64 lab host hold that shape for at most about half a
minute, including a vCPU parked in a spin wait while its sibling works.
Wedged boots hold it until they are powered off. Every OCR wait that times
out records the verdict in `causeDetail.guestLivelock` (see the
[failure schema](failure-schema.md)). A run of 300 seconds is a livelock.
A sample whose Get-VM listing shows the VM not running, such as one taken
while it is powered off, also ends the run. A sample with no readings for a
VM the host still lists as running is a failed counter read instead: a hole
that ends the run only when the gap between readings exceeds 45 seconds or
three sampling intervals, whichever is longer. The sampler can miss a
restart that completes between two samples, so a wait that ends on the
verdict judges only the readings taken since it began.
On native ARM64 Hyper-V, the cold-restart retry modes end their wait as soon
as the verdict holds, rather than spending the rest of a 30- or 40-minute
budget (see [test sequences](test-sequences.md)). A host without a recording
yields no verdict, which the record keeps distinct from a measured one.

Every verdict also carries `processorWindow`: per-processor averages over the
latest contiguous five-minute window, counter availability and valid sample
counts. This evidence is retained when only one processor traps heavily and
the recovery verdict is `not-livelocked`. Missing rates remain unavailable;
explicitly unsupported architecture-specific rates are listed separately from
missing readings. The unexplained intercept residual is labeled an estimate
because the diagnostic counter categories may overlap. Up to twelve additional
rates are selected from the installed counter inventory for attribution.

Failed steps can carry a separate `progressAdvisory` combining static console
output, execution-recorder heartbeat age and SSH responsiveness. It never
authorizes a restart. A single heavily trapping processor also occurs during
successful workloads, so the all-processor recovery predicate remains intact.
Kernel-stall evidence can explain a failed workload even when that recovery
verdict remains `not-livelocked`; it does not relax the predicate.

Each [clock capture](test-sequences.md#428e4df6-003a) has ten seconds for SSH
and sampling. After a CPU restart, a separate login wait first gives SSH
ten seconds, plus up to 15 seconds for the closing handshake. Look for
`ready=true` and `closingHandshakeSeconds` together in the
`guest_clock_accounting` event's `sshReadiness` to identify a late login.
Each observation retains uptime,
CPU accounting, interrupts, and softirqs before optional Python clock reads;
both observations precede optional boot metadata. Missing or partial captures
remain advisory and cannot establish that a processor-count change caused a
later stall.

Records carry host UTC and monotonic QPC anchors, actual AC/DC state, and VM CPU
and memory configuration, including processor reserve/maximum/weight, nested
virtualization exposure, and dynamic-memory minimum/maximum/buffer. Unsupported
properties or failed configuration queries have explicit unavailable states;
recorded settings do not establish that the current scheduler enforces them. Recording metadata includes Windows build plus UBR,
firmware, scheduler event, and exporter identity. The sampler flushes an append-only
ring under `runtime/host-sampling/`: four segments of about 4 MiB each, with at
most four recordings retained. A supervisor ends collection after 45 seconds
without a new record, or three sampling intervals when that is longer. Failed
probes do not block guest execution. Failure diagnostics, explicit diagnostics,
and cycle completion copy the bounded ring into the cycle's evidence before
archiving; a killed inner runner leaves the original runtime ring intact.

Set `YURUNA_HOST_SAMPLING_DISABLED=1` to opt out, or
`YURUNA_HOST_SAMPLE_INTERVAL_SECONDS` to choose 5 through 300 seconds. Compare a
sampled cycle with an unsampled cycle before adopting a tighter interval on a
slow host: collection adds work. These defaults are instrumentation limits, not
a measured claim that the overhead is negligible.

For an operator capture during a slow phase, run from the repository root:

```powershell
pwsh framework/automation/Export-HostPerformanceEvidence.ps1 -Phase prerequisite-packages
```

The default records host evidence for 60 seconds at two-second intervals and
prints the ZIP path. It changes no host settings or VMs. Add
`-GuestAddress <address> -GuestUser <account>` to include the short Linux snapshot
using existing SSH key authentication and known-host trust. That optional command
runs halfway through the host recording after a valid sample exists, has a
20-second budget and records host UTC/QPC before and after it; guest boot ID
and uptime are in its output. The harness also collects guest snapshots at its
diagnostic steps. Host QPC and guest uptime are distinct clock domains; correlate
through these anchors rather than comparing their raw values.

`-Trace` additionally requests the installed WPR CPU profile in bounded memory
mode, saves the discovered profiles/status, and stops only a recording it
successfully started. An existing recording or unrecognized localized status is
preserved. Profile or ARM64 stack support is a runtime capability; this option
does not promise guest stacks or a complete Hyper-V intercept trace. If start or
stop cannot be confirmed, the bundle records that uncertainty for the operator.

To install or repair the exporter by hand (elevated):

```powershell
winget install --id Prometheus.WindowsExporter --exact --source winget --silent
pwsh .\framework\host\windows.hyper-v\Enable-TestAutomation.ps1
```

`Disable-TestAutomation.ps1` removes the firewall rule and leaves the package
running. Uninstall it with `winget uninstall --id Prometheus.WindowsExporter`.
The monitoring filter and its live-update command are documented in
[vmconfig](vmconfig.md#429f3d06-0046).

<a id="42dc5bb9-0011"></a>

<a id="a-hyper-v-virtual-switch-that-looks-fine-but-is-not-bridging"></a>

## A Hyper-V vSwitch that looks fine but is not bridging

A Hyper-V vSwitch object outlives its uplink binding across a host reboot,
so the switch still being defined is no evidence that it bridges anything.
Address and route dumps cannot show the difference either: a host whose
management address has moved off the switch onto the bare physical NIC
reads as entirely healthy in both. What does separate a working bridge from
a dead one is the bound physical NIC's link state, whether the
management-OS vNIC exists when the switch says it should, and whether that
vNIC holds a usable address -- so the diagnostic reports those three facts
next to the addresses they explain, and a degraded switch counts toward the
problem tally.

Every step in that check fails open: an unevaluable probe reports
`unknown` and raises nothing. The diagnostic also runs inside guests, which
have no Hyper-V cmdlets at all, and an unelevated host run has the cmdlets
but no access to them -- so a missing answer there is the normal case, not
a finding.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
