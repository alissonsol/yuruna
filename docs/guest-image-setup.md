<a id="42ec97cd-0001"></a>

<a id="guest-image-setup----common-pattern"></a>

# Guest image setup

> Shared lifecycle that every `framework/host/<HOST>/guest.<GUEST>/` folder
> follows. Per-host READMEs document only the deltas (paths, package
> manager, ISO source, host-specific verification steps).

Placeholders used in this document:

| Placeholder    | Meaning                                                   | Examples                                          |
|----------------|-----------------------------------------------------------|---------------------------------------------------|
| `<HOST>`       | The host platform                                         | `windows.hyper-v`, `macos.utm`, `ubuntu.kvm`      |
| `<GUEST>`      | The guest identity used by the planner                    | `ubuntu.server.24`, `amazon.linux.2023`, ...      |
| `<CODENAME>`   | OS release codename for Ubuntu guests                     | `noble` (24.04), `resolute` (26.04)               |
| `<USERNAME>`   | The per-guest test user                                   | `yuuser24`, `yuuser26`, `yauser1`                 |

<a id="42ec97cd-0002"></a>

## Lifecycle stages

The same six stages apply across hosts. A per-host README that
diverges is documenting host-specific knowledge -- keep that content;
don't duplicate the common stages.

<a id="42ec97cd-0003"></a>

### 1. Download / refresh the image

```
pwsh ./Initialize-GuestImage.ps1                # macOS UTM, Ubuntu KVM
.\Initialize-GuestImage.ps1                     # Windows Hyper-V (elevated PowerShell)
```

`Initialize-GuestImage.ps1` is idempotent -- it skips the download when the local
copy matches the upstream metadata (size + timestamp). The script
writes into an image family directory such as `ubuntu.env/` or
`amazon.linux.2023/`. Ubuntu KVM uses `data/image/` within
the checkout, macOS UTM uses `~/.yuruna/image/`, and Windows uses Hyper-V's
`VirtualHardDiskPath`. Architecture
(amd64 / arm64) follows the host automatically -- there is no flag to
force a cross-architecture image.

Image source by host:

- **Hyper-V** -- vendor ISO (Ubuntu live-server, Windows 11 media)
  pulled directly, on an AMD64 or ARM64 host. Some publishers gate the
  download behind a short-lived URL; `Initialize-GuestImage.ps1` prints manual
  fallback steps when the automated fetch is blocked. Amazon Linux 2023
  is the one guest whose publisher offers no ARM64 Hyper-V image, so on
  ARM64 the script pulls the ARM64 KVM qcow2 and converts it to VHDX
  with `qemu-img` -- the same filename either way, so `New-GuestVM.ps1` is
  unaffected. The converted guest does not boot on Hyper-V, though: that
  image carries no Hyper-V drivers, so it finds neither its root disk nor
  a NIC. See
  [host-hyperv.md](host-hyperv.md#the-converted-arm64-image-does-not-boot).
- **macOS UTM** -- same as Hyper-V for ISO-based guests. macOS guests
  use `.ipsw` (queried via the Virtualization framework rather than a
  stable URL).
- **Ubuntu KVM** -- qcow2 cloud image for amazon.linux.2023; live-server
  ISO for ubuntu.server.\<N\>. The script resizes the qcow2 to the
  target size with `qemu-img resize`.

<a id="42ec97cd-0004"></a>

#### Agent-first image downloads

When a [download agent](download-agent.md) is running somewhere in
the lab, `Initialize-GuestImage.ps1` asks it before touching the publisher. This
covers the Ubuntu live-server ISOs (24.04, 26.04), the shared
`ubuntu.extension.26` cloud image every extension-service VM boots,
Amazon Linux 2023, the KVM guest's virtio-win driver ISO, and -- best
effort, see below -- the Windows 11 media. macOS images are not part of
it (the Virtualization framework mints `.ipsw` URLs per Mac), and
neither is the UTM guest's SPICE guest-tools fetch.

The host sends the *identity* of what it wants -- host platform, guest key,
architecture, `stable` or `daily` -- plus a fingerprint of the copy it
already holds, taken from the sentinel's filename and byte count. Three
things can come back:

- **"you already hold the current artifact"** -- the script prints a skip
  line naming the agent and exits `0`. No index page is scraped, no HEAD
  probe sent, no bytes moved. The agent answers from its own record of
  the origin, so the answer holds even while it is busy refreshing that
  image for someone else.
- **verified bytes** -- streamed from the agent (resumable, SHA-256
  checked against what the agent recorded at download time) into the same
  staging file the publisher download would have used. Everything after
  that is the same: previous generation preserved, zip extracted or
  qcow2 converted to VHDX where that applies, and the four-line image metadata file
  written -- from the agent's record of the origin URL, byte count and
  Last-Modified, so the next run's skip guard compares the same four
  fields it always has.
- **unavailable or failed** -- standalone hosts and confirmed local labs
  use the origin path below. Managed NAS requests report a retryable failure.
- **pending** -- the agent is still waiting for a verified shared image.

A script whose staging step depends on the container format states the
filename shape it can handle, and an answer that names anything else is
refused before a byte moves. The hash proves the agent served the
artifact it described, not that the artifact is the one this host asked
for -- and the two differ where one guest key maps to different
publisher platforms per architecture. Amazon Linux 2023 on Hyper-V is
that case: AMD64 unzips the publisher's native VHDX, ARM64 converts the
same `kvm-arm64` qcow2 the UTM hosts boot, and the x86-64 zip fed to
that converter would fail with an unreadable-image error far from its
cause.

When a NAS lab's agent cannot serve a managed image, retry after restoring
agent or share access. The same rule applies to a failed checksum, a wrong
artifact format, or a polling timeout. The agent can carry on downloading
after a host stops polling. A transfer directly from the publisher would
skip the shared download limit. The caching proxy and download agent VM
bootstrap can still fetch a missing base image on first start.

Discovery, the pool layout, and the agent's own board are in
[download-agent.md](download-agent.md).

<a id="42ec97cd-0005"></a>

#### Windows 11: the agent is asked last, and only sometimes answers

The three `guest.windows.11` scripts differ from the rest in two
deliberate ways.

**The agent is consulted only when the ISO is genuinely absent.** Those
scripts open with their own file-existence checks -- the configured VHD
folder on Hyper-V, the download folder on UTM and KVM, plus the "adopt
any `Win11*.iso` the operator dropped here" step -- and all of them run
first. The agent is asked only if the host lacks the ISO. The two-line
sidecar records the filename and a stable source location. For a Windows
download, the location is Microsoft's download page. The scripts use the
file check in place of a byte-count fingerprint.

**Windows resolution is best effort.** If the agent cannot supply an ISO,
Hyper-V and UTM try Fido when the storage policy allows it. A confirmed
Microsoft refusal pauses automatic attempts for the affected architecture
until the agent's retry time. KVM relies on the agent or manual installation
media. The `image_media_required` failure gives the architecture, official
download page, local path and, when available, the
[shared folder for manual downloads](download-agent.md#4268e4cb-0007).

What this buys, when it works, is uneven: on Hyper-V and UTM it replaces
a repeated multi-gigabyte pull, and on **KVM it is a capability that host
never had** -- that script has always exited non-zero with manual
instructions, and a pool holding the media makes it unattended. The
virtio-win ISO the same KVM script stages is *not* best effort: a plain
pinned URL, pooled and fingerprinted like the Ubuntu images, so a host
that already holds the current one transfers nothing.

<a id="42ec97cd-0006"></a>

<a id="skip-if-same-source-guard"></a>

#### Image reuse check

`Test-DownloadAlreadyCurrent` (framework/host/modules/Yuruna.HostDownload.psm1) returns
`$true` -- and `Initialize-GuestImage.ps1` exits without downloading -- only when ALL of
the following match the on-disk state:

- the base image file exists, and
- the four-line image metadata file (`<baseImageName>.txt`: filename, source URL, byte
  count, Last-Modified) records the same filename, URL, byte count, AND
  Last-Modified date as a fresh HEAD probe of the source URL.

Any mismatch -- including a legacy 3-line sentinel that lacks the
Last-Modified field -- forces a re-download. The only manual way to force
one is to delete or rename the base image (or the sentinel).

The four-line image metadata file guards against the silent-skip regression class where a
release-codename URL bump (e.g. noble -> resolute) matches the previous byte
count by coincidence: the sentinel filename is derived from the URL the same
way the reader re-derives it, so a URL change can never be mistaken for
"already current".

`Write-ImageSentinel` (same module) is the one writer for every
`Initialize-GuestImage.ps1`, keeping the sentinel shape in lockstep with the reader. It
captures the upstream Last-Modified header after the download finishes, so
the sentinel records what the server said at fetch time. Some CDNs
strip the header; a missing header records an empty 4th line and the reader
skips the date comparison in that direction (URL + size still gate the
skip).

<a id="42ec97cd-0007"></a>

### 2. Checksum verification

When the upstream publisher provides a `SHA256SUMS` (or equivalent)
file alongside the image, `Initialize-GuestImage.ps1` downloads it and verifies
the local file before declaring success. Failures surface as a
script-level error, not a silent retry. If the publisher does not
publish a checksum (Apple IPSWs, some Windows ISO mirrors), the
script falls back to size + timestamp and prints a one-line warning.

<a id="42ec97cd-0008"></a>

### 3. Conversion (Hyper-V only, for cloud images)

Hyper-V requires VHDX. The caching proxy and any other cloud-image-based
Hyper-V guests run `qemu-img convert ... -O vhdx` and then clear the
NTFS-sparse flag that qemu-img leaves on the output (otherwise
`Resize-VHD` fails with `0xC03A001A`). `Initialize-GuestImage.ps1` encapsulates the
step for the hosts that need it.

<a id="42ec97cd-0009"></a>

### 4. Create / install the VM

```
pwsh ./New-GuestVM.ps1                          # default VM name from the planner
pwsh ./New-GuestVM.ps1 -VMName myhost           # custom VM name
pwsh ./New-GuestVM.ps1 -CachingProxyUrl http://192.168.122.10:3128
```

What `New-GuestVM.ps1` does depends on the host:

- **virt-install (KVM)** -- The script combines the shared user-data from
  `framework/host/vmconfig/` with the host overlay and meta-data. It uses the cycle
  SSH key in `data/ssh/yuruna_ed25519` and generates the key if necessary. It makes a
  seed ISO with `genisoimage` and allocates an empty qcow2 disk. Then it runs
  `virt-install` on `qemu:///system` with the live ISO and seed CD attached.
- **New-YurunaVM (Hyper-V)** -- calls `New-YurunaVM` / `Set-VMProcessor` /
  `Add-VMHardDiskDrive` directly. Contract names (`New-YurunaVM`,
  `Start-YurunaVM`, `Stop-YurunaVM`, `Remove-YurunaVM`) collide with the Hyper-V
  cmdlets; the Yuruna.Host module qualifies them with `Hyper-V\` to
  bypass the collision.
- **UTM (macOS)** -- writes a `.utm` bundle in
  `~/.yuruna/guest.nosync/` that the operator double-clicks in Finder
  to import. The bundle ships the same cloud-init seed content as
  the KVM path.

<a id="42ec97cd-000a"></a>

### 5. Unattended install + first boot

The install method depends on the guest family:

- **Ubuntu live-server** -- subiquity autoinstall driven by the CIDATA
  seed, fully unattended (`interactive-sections: []`). After install
  the VM reboots and lands at a text-mode login.
- **Amazon Linux 2023** -- boots straight from the cloud image; first
  boot triggers cloud-init, which lays down `<USERNAME>` on top of
  the default `ec2-user` and forces a password rotation.
- **Windows 11** -- installer runs unattended via `autounattend.xml`
  (~15 min). First login auto-logs as `ywuser1`/`password`; a password
  change is forced at the next login.

<a id="42ec97cd-000b"></a>

### 6. SSH ready / first-cycle readiness

The harness considers a guest ready when:

1. The VM is in the `running` state (per the host driver's
   `Get-VMState`, polled by `Wait-VMRunning`).
2. The guest's IP is discoverable (`Wait-VMIP` / `Get-VMIP`; KVP on
   Hyper-V -- a Hyper-V external switch puts a third party in charge of DHCP,
   so KVP can be 5-15 min late and an active probe of the subnet may
   be needed; `virsh domifaddr` on KVM).
3. SSH completes a real handshake -- `Wait-SshReady`, not just TCP/22
   (a TCP-only check races a half-up sshd in the moments after a
   guest reboot).

For ad-hoc verification:

```
# Hyper-V
Get-VM -Name <VMName>
# KVM
virsh -c qemu:///system list
virsh -c qemu:///system domifaddr <VMName>
ssh -i ../../../../data/ssh/yuruna_ed25519 <USERNAME>@<ip>
# UTM (after the .utm bundle is imported)
# IP via `arp -a` or the guest's serial console.
```

<a id="42ec97cd-000c"></a>

## Keeping a guest patched: `<GUEST>.update.sh`

Each `framework/guest/<GUEST>/` folder ships a `<GUEST>.update.sh` script (e.g.
`ubuntu.server.24.update.sh`, `amazon.linux.2023.update.sh`,
`ubuntu.server.26.update.sh`). These run the guest's native package
manager noninteractively, clear stale state, and reboot if the
kernel was bumped. Two ways to invoke them:

- **Inside a cycle** -- the framework's workload sequences call the
  matching update script during the per-guest workload phase.
- **Ad-hoc** -- to refresh a long-running VM without a full cycle:

  ```
  ssh -i ../../../../data/ssh/yuruna_ed25519 <USERNAME>@<ip> \
      'bash -s' < ../../../guest/<GUEST>/<GUEST>.update.sh
  ```

You can run the scripts again safely after a clean reboot. A GUI lock or a problem in
the settings panel can require this reboot. See
[framework/host/README.md](../framework/host/README.md#troubleshooting-themes).

<a id="42ec97cd-000d"></a>

## Guest workloads

Each optional workload has a script beside `<GUEST>.update.sh` in
`framework/guest/<GUEST>/`. To install a workload, download its script and run it in
the active guest. The fetcher honors `YurunaCacheContent`, and requires the
script's expected SHA-256 as `E_SHA=<sha256>` in front of each Linux command
below: [Supplying the digest by hand](../framework/guest/README.md#supplying-the-digest-by-hand)
says why and how. See
[Yuruna architecture](architecture.md) for the workload pattern, and each
guest folder's `README.md` for which workloads that guest supports.
Kubernetes has its own page ([kubernetes.md](kubernetes.md)).

<a id="42ec97cd-000e"></a>

### Code

Installs Java (JDK), .NET SDK, Git, [Visual Studio Code](https://code.visualstudio.com/),
and PowerShell.

| Guest | Command |
|---|---|
| **Amazon Linux 2023** | `E_SHA=<sha256> /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/amazon.linux.2023/amazon.linux.2023.code.sh` |
| **Ubuntu Server 24.04** | `E_SHA=<sha256> /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/ubuntu.server.24/ubuntu.server.24.code.sh` |
| **Ubuntu Server 26.04** | `E_SHA=<sha256> /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/ubuntu.server.26/ubuntu.server.26.code.sh` |
| **Windows 11** | `irm ".../framework/guest/windows.11/Install-WindowsDevelopmentToolchain.ps1$nc" \| iex` (see [Windows 11 ...](../framework/guest/windows.11/README.md)) |

After install:

```
gh auth login
git config --global user.name "Your Name"
git config --global user.email "your@email.com"
```

Then open VS Code and sign in to each extension that needs it.

<a id="42ec97cd-000f"></a>

### n8n

Installs [n8n](https://n8n.io/) workflow automation.

| Guest | Command |
|---|---|
| **Amazon Linux 2023** | `E_SHA=<sha256> /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/amazon.linux.2023/amazon.linux.2023.n8n.sh` |
| **Ubuntu Server 24.04** | `E_SHA=<sha256> /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/ubuntu.server.24/ubuntu.server.24.n8n.sh` |
| **Ubuntu Server 26.04** | `E_SHA=<sha256> /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/ubuntu.server.26/ubuntu.server.26.n8n.sh` |

Verify + run:

```
n8n --version
n8n start     # open http://localhost:5678
```

Full docs: [n8n.io/docs](https://docs.n8n.io/).

<a id="42ec97cd-0010"></a>

### OpenClaw

Installs Git, Node.js, and [OpenClaw](https://docs.openclaw.ai/start/getting-started).

| Guest | Command |
|---|---|
| **Amazon Linux 2023** | `E_SHA=<sha256> /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/amazon.linux.2023/amazon.linux.2023.openclaw.sh` |
| **Ubuntu Server 24.04** | `E_SHA=<sha256> /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/ubuntu.server.24/ubuntu.server.24.openclaw.sh` |
| **Ubuntu Server 26.04** | `E_SHA=<sha256> /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/ubuntu.server.26/ubuntu.server.26.openclaw.sh` |

**CAUTION**

Before you give OpenClaw access, examine the permissions.
OpenClaw can get privileged access to your accounts.

After the restart, run this command to configure OpenClaw.

```
openclaw onboard --install-daemon
```

![OpenClaw shows "Install missing skill dependencies" with the option "Skip for now".](images/001.openclaw.config.png)

See [Getting Started](https://docs.openclaw.ai/start/getting-started).

<a id="42ec97cd-0011"></a>

### PostgreSQL

Installs [PostgreSQL](https://www.postgresql.org/).

| Guest | Command |
|---|---|
| **Amazon Linux 2023** | `E_SHA=<sha256> /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/amazon.linux.2023/amazon.linux.2023.postgresql.sh` |
| **Ubuntu Server 24.04** | `E_SHA=<sha256> /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/ubuntu.server.24/ubuntu.server.24.postgresql.sh` |
| **Ubuntu Server 26.04** | `E_SHA=<sha256> /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/ubuntu.server.26/ubuntu.server.26.postgresql.sh` |

Verify:

```
sudo -u postgres psql -c "SELECT version();"
```

Download guides: [Ubuntu](https://www.postgresql.org/download/linux/ubuntu/) -
[Red Hat](https://www.postgresql.org/download/linux/redhat/).

<a id="42ec97cd-001c"></a>

### Browser

Installs [Google Chrome](https://www.google.com/chrome/) from Google's signed apt
repository, on amd64 and arm64, for the page steps of a sequence.

| Guest | Command |
|---|---|
| **Ubuntu Server 24.04 and 26.04** | `E_SHA=<sha256> /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/shared/ubuntu.browser.sh` |

A page step reaches pages on the guest itself (`localhost`) and on lab addresses.
A page that needs external HTTPS through the lab's intercepting proxy is not promised
to load: no proxy certificate authority is imported into the browser.

<a id="42ec97cd-0012"></a>

## Credentials

The per-cycle test password lives in the authentication extension's
vault at `vault/current/vault.yml` (code under
[`framework/runner/extension/authentication/`](../framework/runner/extension/authentication/)).
The autoinstall / cloud-init configuration marks the password
**expired**, so the first interactive login asks for current / new /
retype before yielding a shell. The harness's `start.guest.*.yml`
sequence drives that rotation against the OS prompt.

For ad-hoc Ubuntu Server runs on KVM, set `$env:YURUNA_GUEST_PASSWORD`
to a known plaintext before `New-GuestVM.ps1` to bypass the vault. The Windows
and macOS builders use the host vault.

<a id="42ec97cd-0013"></a>

<a id="caching-proxy-service"></a>

## Caching proxy

When a `guest.caching-proxy-service` VM is running on any host, pass its IP via
`-CachingProxyUrl` to `New-GuestVM.ps1` for supported guests. Ubuntu Server
guests (24.04, 26.04) accept the parameter and cloud-init / autoinstall
points apt at it for the install, much faster than hitting upstream
mirrors on every rebuild. Amazon Linux 2023 guests take no
`-CachingProxyUrl` parameter, because templating a dnf proxy into
cloud-init proved unreliable on a guest that boots a prebuilt cloud image.
They still use the cache: `amazon.linux.2023.update.sh` derives its address
at run time and points dnf at it once a probe answers. See the per-guest
README files for feature availability, and
[`docs/caching.md`](caching.md).

<a id="42ec97cd-0014"></a>

## Shared extension-service base image

The stash, pool control service, caching proxy and download agent VMs all boot
the **same** Ubuntu Server cloud image: same release, same arch, same publisher
URL. They differ only in cloud-init and required disk size. One
artifact per host platform therefore serves all of them -- a per-service copy would be
byte-identical, costing an extra download and an extra full-size disk each. The
nominal size is deliberately **not** baked into the shared artifact (see
`Expand-ExtensionVMDisk`): every consumer grows its own per-VM copy instead.

It is deliberately **not** the `guest.ubuntu.server.26` image. That one is the
live-server *installer* ISO driven by subiquity autoinstall, while these services
boot a prebuilt cloud rootfs directly with no install pass.

The release is Ubuntu 26.04 LTS (Resolute Raccoon). A current LTS keeps these
long-lived service VMs inside the supported-LTS window, so the
`unattended-upgrades` their user-data enables keeps pulling security patches
rather than going EOL mid-cycle. It also has to be recent enough that the distro
Go toolchain satisfies the stash / pool control service daemons' `go.mod` directive.

The on-disk stem (`ubuntu.extension.26`) carries the release number too, so a
codename bump moves both -- and the changed stem gives the new release a fresh
artifact rather than silently overwriting the one running VMs were built from.

<a id="42ec97cd-0015"></a>

### What each service VM folder holds

Each `framework/host/<host platform>/guest.<service>-service/` directory contains
`Initialize-GuestImage.ps1` and `New-GuestVM.ps1`. UTM directories also contain
`config.plist.template`. [`framework/host/vmconfig/`](../framework/host/vmconfig/)
supplies two shared cloud-init files, `<service>.base.user-data` and
`<service>.meta-data`. The first sets up the `yuruna` account with the runner SSH key
and a console password from the host vault.

The following defaults apply to the stash VM, pool control VM and download agent VM; the caching proxy uses a 512 GiB disk and defaults to 12288 MiB
RAM on all three hosts. Its memory can be configured separately. The base image
format and VM configuration also vary by host:

| Host platform | Base image | What `New-GuestVM.ps1` creates |
| --- | --- | --- |
| `macos.utm` | arm64 qcow2, resized to 256 GB sparse on APFS | a UTM bundle (QEMU backend, `-vnc`, Bridged or Shared NAT networking), seeded via cloud-init |
| `ubuntu.kvm` | host-architecture qcow2, resized to 256 GB sparse | a libvirt domain, seeded via a seed ISO |
| `windows.hyper-v` | host-architecture qcow2 converted to VHDX, resized to 256 GB dynamic | a Hyper-V VM, seeded via a cloud-init ISO |

These three services use 2 GB RAM and the host core-count policy. The policy
requests at least four vCPUs; Hyper-V caps Linux service guests at two on ARM64.

Canonical documentation per service:
[stash](stash-guide.md), [pool control service](pool-admin.md),
[download agent](download-agent.md).

The `guest.caching-proxy-service` folders keep their own READMEs: that service
is not a plain consumer of this pattern -- it is the machine the pool services
run on, and its notes carry network-selection, bridging and `cache_mem` sizing
rationale that is not recoverable from the scripts. Read them per host:
[ubuntu.kvm](../framework/host/ubuntu.kvm/guest.caching-proxy-service/README.md),
[macos.utm](../framework/host/macos.utm/guest.caching-proxy-service/README.md),
[windows.hyper-v](../framework/host/windows.hyper-v/guest.caching-proxy-service/README.md).
The parser that reads its access log has its own notes:
[caching-proxy-parser-service](../framework/runner/extension/caching-proxy-parser-service/README.md).

<a id="42ec97cd-0016"></a>

## Shared host-driver modules

The modules in [`framework/host/modules/`](../framework/host/modules/) supply the
common functions of `New-GuestVM.ps1` and `Initialize-GuestImage.ps1`. One correction
applies to all three host drivers (`windows.hyper-v`, `macos.utm` and `ubuntu.kvm`).

<a id="42ec97cd-0017"></a>

### Per-guest provisioning: `Yuruna.HostProvision.psm1`

Holds the `New-YurunaVM` child-process runner and the `Save-YurunaVMImage` console +
HTML-log line writer. A fix to the child-arg forwarding, the
%-complete line filter, or the log-line HTML encoding lands here once.
It also holds the three pieces of the host contract every driver shares:
the stage result record (`Write-YurunaProvisionResult`), the transactional
disk snapshot save (`Invoke-YurunaDiskSnapshotSave`), and the port-map
ownership record (`Set-YurunaPortMapOwner`); see
[Host provisioning](source-consistency.md#42e220c4-0004).

The **only** platform variable in the New-YurunaVM runner is the host
subdirectory string literal, so it is a plain `-HostSubdir` parameter
each driver's thin wrapper fills in with its constant value.

Each driver imports the module with `-Global` so a forced driver re-import
preserves the shared commands used by other modules:
`New-YurunaVM` becomes a thin wrapper passing its host subdir, and
`Save-YurunaVMImage` calls the imported `Write-GetImageLine` directly. The
driver-private pieces a shared body cannot see are **injected** as
`CommandInfo` objects or scriptblocks rather than called by name:

- `Get-VMIP` (used by `Wait-StableVMIP`)
- `Get-YurunaVMImagePath` (used by `Invoke-GuestImageScript`)
- the KVM-only `Write-Information` log writer

Injection is required because a name typed inside the shared module
resolves in *that* module's session state, not the importing driver's
-- a bare-name call to a driver-private command would silently fail to
bind.

The caching proxy probe's cross-module dependencies are the exception:
`Get-CachingProxyServicePort`, `Test-IPAddress`, and `Format-IPUrlHost` from
`Yuruna.Common`, plus `Read-CachingProxyState` from
`Test.CachingProxy`, are called **by name**, so the module owns those
imports rather than assuming a driver imported them into a visible
scope, mirroring the `Yuruna.HostDownload.psm1` self-import pattern. A
load-time check warns if any of the four fails to resolve, so a broken
or moved module surfaces at import instead of on the one
caching proxy probe per cycle -- where it would look like a cache
outage.

<a id="42ec97cd-0018"></a>

### Cache-routed downloads: `Yuruna.HostDownload.psm1`

Holds the shared Squid caching proxy download stack:
`Test-DownloadAlreadyCurrent`, `Get-CacheProxyForHostDownload`,
`Save-CachedHttpUri`, `Invoke-HttpsViaSquidBump`, the resumable download
engine `Invoke-YurunaResumableDownload`, and the TCP port probe.
Centralizing them means a hardening fix to the X509 chain-validation
callback cannot drift between drivers.

Every image path -- direct to the origin, through Squid's HTTP port,
through its SSL-bump port, and from a download agent -- runs on the one
resumable engine. Bytes land in `<file>.partial`, beside a
`<file>.partial.json` record of the URI, the server's validator (a strong
ETag, else Last-Modified) and the full length. A later attempt for the
same URI asks for the rest with `Range` and `If-Range`; an answer that is
not a 206 continuing at the staged offset (a server that ignored the
range, or an entity that changed under its validator) starts the file
again from zero. A transfer whose server sent no validator is never
resumed, except from a download agent, whose artifacts are content-named.
Only a complete transfer takes the destination name, so a download that
outlives one attempt, retry budget or cycle (the step watchdog) resumes
at the next one instead of starting over. An HTTP 4xx other than 408, 425
and 429 is not retried, and its status stays in the message for the
callers that classify it.

The one platform-specific piece -- discovering the cache VM's IP -- stays
per-driver as `Resolve-CacheHostIP` and is **injected** as a
script block, so this module never reaches across a module boundary by
name; a by-name reach would be fragile under `-Force` re-imports (a
`-Force` import without `-Global` evicts the instance another module loaded).

Each driver imports the module with `-Global`, keeps its
own `Resolve-CacheHostIP`, and re-exports the names its callers use.
The driver's thin `Save-CachedHttpUri` wrapper passes
`{ Resolve-CacheHostIP }` so the closure resolves the driver's own
discovery while executing inside the shared module.

Each resolver tries the explicit `YURUNA_CACHING_PROXY_SERVICE_IP` override
first and accepts an address only when Squid's HTTP port (`:3128`) answers.
An unreachable explicit override returns no cache instead of selecting a local
one. A stale address or stopped cache therefore permits a direct download.

UTM next tries the address recorded by `Start-CacheVM.ps1` in
`<track>/yuruna-caching-proxy-service.yml`. A directly reachable guest exposes
`:80` for the CA and `:3129` for SSL-bump as well as `:3128`. Its final fallback
is the host's `127.0.0.1:3128` forwarder, which carries HTTP only. Separate
`:3129` probes prevent HTTPS downloads from using that incomplete path.

KVM next uses the recorded cache address or live libvirt `domifaddr` discovery.
Its NAT or bridged guest address is directly reachable; no loopback forwarder
is needed. Hyper-V probes candidate addresses of the running cache VM. Both
return the address itself so the same caller can reach the CA and SSL-bump
ports as well as HTTP.

<a id="42ec97cd-0019"></a>

### Ubuntu ISO downloads: `Yuruna.UbuntuImage.psm1`

Centralizes the resolve / download / verify / swap workflow for
`framework/host/<HOST>/guest.ubuntu.server.<N>/Initialize-GuestImage.ps1`.

`Save-CachedHttpUri` and `Test-DownloadAlreadyCurrent` are exported
from each per-host `Yuruna.Host.psm1` driver. With the driver imported,
`Save-UbuntuServerImage` routes downloads through the Squid cache --
HTTPS via the SSL-bump port with per-process trust of
the freshly-fetched Yuruna CA, HTTP via the proxy port, falling through
to a direct download on the same resumable engine when no cache is
reachable -- and reads/writes the shared four-line image metadata file. A bare caller that imports
only this module, with no host driver, falls back to a direct
`Invoke-WebRequest` with the inline 3-line same-source guard.

<a id="42ec97cd-001a"></a>

### Download agent client: `Yuruna.DownloadAgent.psm1`

Finds a download agent (`Resolve-DownloadAgentEndpoint`, which
returns an empty string rather than throwing when there is none) and
fetches a pooled artifact from it (`Request-DownloadAgentImage`, which
reports `skipped` / `downloaded` / `unavailable` / `failed` / `pending`). It is the
only thing the agent-first blocks call.

Each driver imports it **globally**, right next to
`Yuruna.HostDownload.psm1`, and that import is the whole switch: the
hooks resolve both functions by name with `Get-Command`, so a driver
that does not import this module never consults an agent and every
`Initialize-GuestImage.ps1` behaves exactly as it does in a lab with none. The
module deliberately exports only its own uniquely-named functions and
imports nothing globally itself, so it cannot displace the driver's
cache-injecting `Save-CachedHttpUri` wrapper. Its artifact fetch runs on
`Yuruna.HostDownload.psm1`'s resumable engine, which it imports into its
own scope only when no driver has made it available.

The shared `Invoke-DownloadAgentFirst` helper keeps all hosts' provenance
handling aligned. A managed NAS request fails with a retry message if the
agent or share is unavailable. A local lab keeps the existing origin path as
a fallback. When a downloaded artifact has no origin `sourceUrl`, the helper
records `agent:<endpoint>/<escaped artifact filename>` in the local image
sentinel. The filename and byte count remain available for the next request's
same-artifact check; this fallback records the agent source without an origin
HEAD request. Supplied origin URLs are preserved.

<a id="42ec97cd-001b"></a>

## Cleanup

Removing a guest is the inverse of stage 4:

```
# Hyper-V
Stop-VM -Name <VMName> -Force; Remove-VM -Name <VMName> -Force
Remove-Item (Join-Path (Get-VMHost).VirtualHardDiskPath "<VMName>") -Recurse -Force
# KVM
virsh -c qemu:///system destroy <VMName>
virsh -c qemu:///system undefine <VMName> --nvram --managed-save --snapshots-metadata --checkpoints-metadata
rm -rf ~/git/yuruna/data/vms/<VMName>
# UTM
# Right-click the VM in UTM -> Delete; then remove the bundle under
# ~/.yuruna/guest.nosync/.
```

Removing a VM preserves the platform's image cache so the next
`New-GuestVM.ps1` can reuse it.

KVM and UTM orphan sweeps use `Get-VMFolderSize` for directory totals. It
recursively enumerates literal paths, so brackets in a VM name cannot select
another directory, and returns Int64 bytes. Empty, missing, or unreadable paths
contribute zero. Hyper-V sums the lengths of its individually selected files.
Provider registration checks still determine whether any artifact may be removed.
See [cleanup outcomes](https://yuruna.link/42e220c4-0004).

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
