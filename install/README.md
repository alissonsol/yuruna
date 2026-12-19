<a id="420f54a5-0001"></a>

<a id="install-scripts"></a>

# Host installation scripts

One bootstrap installer per host. Each is idempotent, prompts for
elevation once with an up-front banner, and clones the repo to
`~/git/yuruna` (or `%USERPROFILE%\git\yuruna` on Windows).

By default the clone tracks the `main` branch, so the host **auto-updates
the framework every cycle**. To freeze a host at a fixed release, see
**Pin to a release** below.

Windows and Ubuntu leave test-host settings (display sleep / screen lock) to
the operator. The macOS installer applies its host settings automatically with
`-SkipPoolStorage`; privacy grants and storage setup still need operator action.
Run [Invoke-YurunaSetup.ps1](Invoke-YurunaSetup.ps1) after install -- see **Guided setup** below -- or, for
the host settings alone, `framework/host/<platform>/Enable-TestAutomation.ps1`.

| Host | Installer | Setup notes |
|------|-----------|-------------|
| macOS UTM | [macos.utm.sh](macos.utm.sh) | [macOS UTM ...](../framework/host/macos.utm/README.md) |
| Windows Hyper-V | [Install-YurunaHyperVHost.ps1](Install-YurunaHyperVHost.ps1) | [Windows Hyper-V ...](../framework/host/windows.hyper-v/README.md) |
| Ubuntu KVM/libvirt | [ubuntu.kvm.sh](ubuntu.kvm.sh) | [Ubuntu KVM/libvirt ...](../framework/host/ubuntu.kvm/README.md) |

<a id="420f54a5-0002"></a>

## Guided setup

The installer above puts packages and the repo on the machine. [Invoke-YurunaSetup.ps1](Invoke-YurunaSetup.ps1)
configures a **Pool worker**, **Standalone host**, or **Lab**.

```
pwsh install/Invoke-YurunaSetup.ps1                    # interactive
pwsh install/Invoke-YurunaSetup.ps1 -WhatIf            # print the ordered task list, change nothing
pwsh install/Invoke-YurunaSetup.ps1 -AnswerFile a.yml  # unattended, same code path
pwsh install/Invoke-YurunaSetup.ps1 -LogLevel Debug    # everything the run and its children can say
```

| Mode | What it sets up |
|------|-----------------|
| **Pool worker** | Joins an existing Syzygy lab using its caching proxy address. Discovers the lab's services, enrolls the host, and adds it to the lab's Syzygy pool when it has no pool membership. A lab set up before Syzygy pools adds it to `default` instead. With neither pool, the host stays unassigned and setup warns. |
| **Standalone host** | One machine that runs tests by itself: host settings, storage, the caching proxy and the stash service. |
| **Lab** | A Syzygy other machines join: shared storage, the caching proxy, stash service, pool control service and download agent, this host enrolled, and the Syzygy's own pool, `syzygy-<host platform>-N` (for example `syzygy-macos-159`), where `N` is the suffix of the service VM names. |

To join Syzygy, answer **Yes** to the first setup question and enter the
caching proxy's landing URL, for example `http://192.168.7.42/`. Use a lab
address you trust. Setup uses the lab dashboard's current lab token,
discovers the download agent and pool control services, and configures the lab's
caching proxy, Git mirror trust, and shared storage. If the machine has local
service VMs or SMB shares, setup lists them and asks before retiring them.
Share contents remain on disk after withdrawal.

For unattended worker setup, the answer file uses `setup.type: worker` and
`syzygy.address`. Set `syzygy.retireLocalServices: true` when you authorize
conversion of a host that already provides local services. Generated worker
answer files set it to `false` for the next machine.

Standalone and Syzygy host setup can use **local SMB shares** or **existing NAS
shares**. Create the NAS shares and accounts before setup. Standalone setup
defaults to local shares and also offers **none** to skip storage and the stash
service.

NAS setup configures and verifies **both pool and stash storage**. In answer
files, `storage.networkPath` and `storage.networkUser` retain their existing
meaning as the pool coordinates; `storage.stashStorageNetworkPath` and
`storage.stashStorageSmbAccount` name the network share and account for stash storage. Omitted values use
the existing `networkStorage.*` configuration, which the interactive questions
offer as defaults. Existing local mount paths are preserved; platform defaults
fill missing paths. A chosen replacement is reported as `previous -> new` before
the config is written, with the previous file kept as a backup.

Enter keeps the existing default displayed in brackets. A required NAS path
without a default must be entered; a blank answer repeats that question
immediately. Supply the actual share and account for each tier. Example paths
show the syntax; setup does not guess a missing stash location from the pool.

Before starting backend operations, interactive NAS setup asks for each SMB
account's password with input hidden. Press Enter to retain its stored vault
credential; an account without a stored credential needs its real NAS password.
These are separate from the sudo prompt for **your login password** on Ubuntu
and macOS. Sudo authorization is taken once, up front, only when needed. The
remaining steps and child scripts do not ask for passwords.

Passwords are never written to the answer file or setup log. For unattended
`-AnswerFile` runs, populate the SMB vault entries beforehand using
[the SMB credential instructions](../docs/test-config.md#setting-the-smb-passwords-in-the-vault)
and authorize sudo with `sudo -v` on Ubuntu or macOS when needed. Missing
credentials stop the storage step; setup does not invent NAS passwords.
Required NAS answers must be present in the answer file or existing config.
Without `-AnswerFile`, redirected or captured input or output stops the run
when a question cannot reach an operator, rather than selecting an unseen default.

Setup runs the configuration scripts in the repository.
On standalone hosts and Syzygy hosts, setup prepares storage **before**
it starts the service VMs. Without storage, the stash service stops
with exit code 1. The caching proxy uses the storage configuration
when it makes the guest seed.

If setup stops before the last step, run the command again.
Setup skips the steps that it completed.
On Windows, setup gets administrator permissions at the start.
At the end of a guided run, setup saves the answers in a file.
You can use this file to configure the next host.

Setup records each run, including previews, in `data/log/setup.<yyyy.MM.dd.HH.mm>.log`. It
shows the file name at the start and end of the run. For each question, the log shows the
answer and identifies automatic and manual selections. It includes each step and result,
the command line and exit code for each child script, and the final report.

Setup saves the output of each child script in a separate log and includes it in the main
log. Child scripts have closed standard input, and PowerShell runs in noninteractive mode.
Thus, setup asks all questions and requests credentials before the scripts start. On
Windows, the process with administrator permissions continues to use the same log.

The log gets all of that whatever `-LogLevel` says -- the level decides how much
also reaches the terminal, and how much the child scripts say there. It is the
[shared cascade](../docs/loglevels.md): `Error` through `Debug`, taken from
`logLevel:` in `config/current/test.config.yml` when the switch is omitted, and passed down
to every script the run starts -- including the per-guest image and VM builders --
so `-LogLevel Debug` is the setting for a bring-up that failed somewhere inside
a child.

For what a lab is and how hosts join one, see [docs/lab-operator.md](../docs/lab-operator.md).

<a id="420f54a5-0003"></a>

### Putting a machine back

[operate/lab/Disable-TestAutomation.ps1](../operate/lab/Disable-TestAutomation.ps1) restores the
host settings `Enable-TestAutomation` changed, from the capture Enable wrote
before it changed anything:

```
pwsh operate/lab/Disable-TestAutomation.ps1 -WhatIf        # show what would be restored
pwsh operate/lab/Disable-TestAutomation.ps1
pwsh operate/lab/Disable-TestAutomation.ps1 -StopServices  # also stop the service VMs
```

It reverses settings only. Packages, PSGallery modules, macOS TCC grants, the
credential vault, cloned repos and images, and everything the storage
questionnaire wrote are **reported, mostly with the command to run** rather than removed --
tearing those down on a "disable settings" is a surprise. On a host enabled by a
build that predates the capture, only what is provably ours is removed -- the status-port
firewall rule and the Yuruna ICMP rule on Windows, the `ufw` status-port rule on
Ubuntu, and **nothing at all on macOS**, which adds no objects of its own. Every
other setting is left alone and reported, because restoring a guessed default is
still a change nobody asked for.

It refuses to run while a test runner owns the host's runtime directory. Full
breakdown in [docs/operator.md](../docs/operator.md#putting-the-machine-back).

<a id="420f54a5-0004"></a>

## Remote one-liners

Each one-liner appends `?nocache=<timestamp>` unconditionally. The
install is a one-shot per fresh host and a stale cached installer is
the worst kind of stale (the operator can't tell, and re-running from
the README is the documented recovery path). For the system-wide
`YurunaCacheContent` cache-buster honored by every OTHER Yuruna
one-liner (fetch-and-execute, guest workload installs), see
[docs/caching.md](../docs/caching.md).

**macOS UTM** (paste into Terminal):

```
/bin/bash -c "$(curl -fsSL "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/macos.utm.sh?nocache=$(date +%Y%m%d%H%M%S)")"
```

**Windows Hyper-V** (paste into PowerShell or Windows PowerShell, will
self-elevate):

```
irm "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/Install-YurunaHyperVHost.ps1?nocache=$(Get-Date -Format yyyyMMddHHmmss)" | iex
```

**Ubuntu KVM/libvirt** (paste into Terminal):

```
bash <(curl -fsSL "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/ubuntu.kvm.sh?nocache=$(date +%Y%m%d%H%M%S)")
```

The Ubuntu line uses process substitution (`bash <(curl ...)`) rather
than the macOS `bash -c "$(curl ...)"` form. Both reach the same script,
but process substitution keeps it a real file argument for bash, which
sidesteps a stdin/sudo-prompt edge case some Ubuntu terminals trip on.

> The one-liners above perform an **unverified installation** by
> construction (a single pipe runs the bytes before anything can check them).
> They fetch the moving `refs/heads/main`, and the resulting clone **tracks
> `main` and auto-updates every cycle** (see **Pin to a release** below). For a
> **verified installation**, follow the steps below.

<a id="420f54a5-0005"></a>

## Pin to a release (disable auto-update)

To freeze a host at the current release -- the version in the repo's
`VERSION` file at install time -- add `-PinVersion` (Windows) /
`PIN_VERSION=1` (macOS, Ubuntu).

**From the web (pinned):**

macOS UTM:

```
PIN_VERSION=1 /bin/bash -c "$(curl -fsSL "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/macos.utm.sh?nocache=$(date +%Y%m%d%H%M%S)")"
```

Windows Hyper-V (a piped `irm | iex` cannot take parameters, so build a
script block from the fetched bytes and pass the switch):

```
& ([scriptblock]::Create((irm "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/Install-YurunaHyperVHost.ps1?nocache=$(Get-Date -Format yyyyMMddHHmmss)"))) -PinVersion
```

Ubuntu KVM/libvirt:

```
PIN_VERSION=1 bash <(curl -fsSL "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/ubuntu.kvm.sh?nocache=$(date +%Y%m%d%H%M%S)")
```

**Locally from the repository root (pinned):**

```
# Windows
.\install\Install-YurunaHyperVHost.ps1 -PinVersion

# macOS  (env var or flag, equivalent)
PIN_VERSION=1 bash install/macos.utm.sh
bash install/macos.utm.sh --pin-version

# Ubuntu  (env var or flag, equivalent)
PIN_VERSION=1 bash install/ubuntu.kvm.sh
bash install/ubuntu.kvm.sh --pin-version
```

To pin to a *specific other* release instead of this installer's baked one,
pass the tag directly: `-YurunaBranch 2026.06.20` /
`YURUNA_BRANCH=2026.06.20`.

<a id="420f54a5-0009"></a>

## Install for all users

An attended install asks for administrator rights only for the steps that
need them, and installs what it can for the account that runs it. Add the
all-users switch when you prepare a host for every account, as an
administrator does on the first run on a lab host
([operator guide, A.1](../docs/operator.md#a1-install-the-framework)):
`--all-users` or `YURUNA_ALL_USERS=1` on macOS and Ubuntu, `-AllUsers` on
Windows.

- **Ubuntu.** Without the switch, the installer lists what it needs root for
  before its first change and asks for `sudo` once, only when that list is
  not empty, so a run on a prepared host needs no `sudo`. An absent PowerShell
  is installed for the account alone, under `~/.local`. It leaves installed
  packages at their versions and lists the newer ones at the end. With the
  switch it asks for `sudo` at the start and runs every step, upgrades
  included.
- **macOS.** Every attended run asks for `sudo` once, for the host settings.
  Run on its own, the host settings script asks only when it finds a setting
  to change. Without the switch it writes no `/usr/local/bin/utmctl` where a
  login shell already finds UTM's `utmctl`.
- **Windows.** Without the switch, a host where every machine-wide package
  is installed, Hyper-V is deployed, the checkout belongs to this account and
  no test runner has left its state in it or under `~\.yuruna` runs without
  a UAC prompt and upgrades no machine-wide package; the runner then needs
  an elevated window. Otherwise the run is
  elevated as a whole: an absent Git or GitHub CLI is installed for the
  account alone, before the UAC prompt, and an absent `windows_exporter` is
  left to the test runner, which installs it at its first cycle. With the
  switch the run is always elevated, and Git and the GitHub CLI are installed
  for the machine.

The host update's unattended runs ignore the switch and run every step.

**From the web:**

macOS UTM:

```
/bin/bash -c "$(curl -fsSL "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/macos.utm.sh?nocache=$(date +%Y%m%d%H%M%S)")" _ --all-users
```

Windows Hyper-V:

```
& ([scriptblock]::Create((irm "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/Install-YurunaHyperVHost.ps1?nocache=$(Get-Date -Format yyyyMMddHHmmss)"))) -AllUsers
```

Ubuntu KVM/libvirt:

```
bash <(curl -fsSL "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/ubuntu.kvm.sh?nocache=$(date +%Y%m%d%H%M%S)") --all-users
```

**Locally from the repository root:**

```
# Windows
.\install\Install-YurunaHyperVHost.ps1 -AllUsers

# macOS  (env var or flag, equivalent)
YURUNA_ALL_USERS=1 bash install/macos.utm.sh
bash install/macos.utm.sh --all-users

# Ubuntu  (env var or flag, equivalent)
YURUNA_ALL_USERS=1 bash install/ubuntu.kvm.sh
bash install/ubuntu.kvm.sh --all-users
```

<a id="420f54a5-0006"></a>

<a id="verified-install-signed-release"></a>

## Verified installation (signed release)

> Available for published release **tags**. The signing artifacts
> (`install.sha256.sig`, `install/keys/`) first ship in release `2026.06.12`;
> for an older tag, use the unverified installation above.

A tagged release publishes, next to each installer:

- `install/install.sha256` -- SHA-256 of the three installers, and
- `install/install.sha256.sig` -- the detached RSA manifest signature,

verifiable against the bundled public key `install/keys/yuruna-release-signing.pub`
(`.pem` for `openssl`, `.xml` for Windows PowerShell). This defends against a
compromised CDN/mirror or a moved ref -- not just same-channel corruption. **First
confirm the key fingerprint out-of-band** (see [install/keys/README.md](keys/README.md)):

```
SHA-256(DER public key) = 14fce044df5de1ebbac6fdeae8d4f87abac618393f06e32748b7ef4571c5c337
```

Both snippets refuse unless every download succeeds, the manifest signature
verifies, and the installer's SHA-256 equals the one manifest row whose path is
exactly the file downloaded -- a hash that appears on another row, or anywhere
else in the manifest, does not count.

**Windows Hyper-V** (PowerShell 5.1+; uses .NET, no extra tooling). The block is
one statement, so a failed check stops it even when the console runs pasted
lines one at a time:

```
& { $ErrorActionPreference='Stop'; $base='https://raw.githubusercontent.com/alissonsol/yuruna/refs/tags/2026.12.18'; $t=Join-Path $env:TEMP ('yuruna-install-'+[guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Force $t|Out-Null
'install/Install-YurunaHyperVHost.ps1','install/install.sha256','install/install.sha256.sig','install/keys/yuruna-release-signing.pub.xml'|%{ irm "$base/$_" -OutFile (Join-Path $t (Split-Path $_ -Leaf)) }
$k=New-Object System.Security.Cryptography.RSACryptoServiceProvider; $k.FromXmlString((Get-Content "$t\yuruna-release-signing.pub.xml" -Raw))
if(-not $k.VerifyData([IO.File]::ReadAllBytes("$t\install.sha256"),'SHA256',[IO.File]::ReadAllBytes("$t\install.sha256.sig"))){throw 'SIGNATURE INVALID -- do not run'}
$h=(Get-FileHash "$t\Install-YurunaHyperVHost.ps1" -Algorithm SHA256).Hash.ToLower(); $w=@(Get-Content "$t\install.sha256" | %{ if($_ -cmatch '^([0-9a-f]{64})  install/Install-YurunaHyperVHost\.ps1$'){ $Matches[1] } }); if($w.Count -ne 1 -or $h -cnotmatch '^[0-9a-f]{64}$' -or $w[0] -cne $h){throw 'INSTALLER HASH MISMATCH -- do not run'}
$ErrorActionPreference='Continue'; & "$t\Install-YurunaHyperVHost.ps1" }
```

**macOS UTM / Ubuntu KVM** (uses `openssl`, present on both). On Ubuntu, set
`S=install/ubuntu.kvm.sh` in the first line:

```
BASE='https://raw.githubusercontent.com/alissonsol/yuruna/refs/tags/2026.12.18'; S=install/macos.utm.sh
t=$(mktemp -d); for f in "$S" install/install.sha256 install/install.sha256.sig install/keys/yuruna-release-signing.pub.pem; do curl -fsSL "$BASE/$f" -o "$t/$(basename "$f")" || { echo "DOWNLOAD FAILED: $f -- do not run"; exit 1; }; done
openssl dgst -sha256 -verify "$t/yuruna-release-signing.pub.pem" -signature "$t/install.sha256.sig" "$t/install.sha256" || { echo 'SIGNATURE INVALID -- do not run'; exit 1; }
got=$(openssl dgst -sha256 -r "$t/$(basename "$S")" | cut -d' ' -f1); want=$(awk -v p="$S" 'NF == 2 && $2 == p { print $1; n++ } END { if (n != 1) exit 1 }' "$t/install.sha256") || want=''
printf '%s\n' "$got" | grep -Eqx '[0-9a-f]{64}' && [ "$got" = "$want" ] || { echo 'INSTALLER HASH MISMATCH -- do not run'; exit 1; }
bash "$t/$(basename "$S")"
```

The detached signature is produced at release time by `framework/tools/Update-YurunaReleaseManifest.ps1`.

Each link in the table above goes to the per-host README with post-install
steps (group membership, screensaver settings, TCC grants, etc.).

<a id="420f54a5-0008"></a>

## Repair an installed macOS host

`macos.utm.sh --repair` does not install software. It runs
`operate/lab/Invoke-HostRepair.ps1` from the local checkout. This script tests the
hypervisor and tries repairs with a time limit. The installer signature authenticates only
the script that starts the repair. It does not authenticate the checkout or its modules.
If you do not trust the checkout, install Yuruna again.

Both signals are required: the `--repair` argument and `YURUNA_REPAIR=1`.
Either one alone refuses and changes nothing, so a leftover variable cannot turn
an ordinary install into a repair, or a repair into an install. Releases before
2026.11.23 named these `--refresh` and `YURUNA_REFRESH=1`; the installer now
refuses either one with a message that names `--repair`, and accepts neither in
its place.

Unverified installation, pinned to a release tag. The `_` fills the `$0`
slot that `bash -c` gives its script text, so `--repair` arrives as an
argument:

```
YURUNA_REPAIR=1 /bin/bash -c "$(curl -fsSL 'https://raw.githubusercontent.com/alissonsol/yuruna/refs/tags/2026.12.18/install/macos.utm.sh')" _ --repair
```

Verified form: run the **macOS UTM / Ubuntu KVM** block under **Verified
install** above with `S=install/macos.utm.sh`, replacing its last line with:

```
YURUNA_REPAIR=1 bash "$t/$(basename "$S")" --repair
```

> Use the tag shown here or a newer one. An installer from a release older than
> the first repair-capable one does not know `--repair`: it ignores the
> argument and runs a **full install**, including the reset that removes the
> test VMs.

The exit code is the entry script's: `0` when the host was healthy or has been
repaired, `1` when the repair was refused or failed before changing anything
(the dispatcher's own refusals included), and `2` when the host still needs
attention. Any other code is a failure the entry script did not report itself.
A dispatcher that cannot start `pwsh`, for example, ends with the shell's own
code, such as `126` or `127`, before anything has changed. To see what a
repair would do without changing anything, run the entry script from the
checkout root:

```
pwsh -NoProfile -File operate/lab/Invoke-HostRepair.ps1 -WhatIf
```

The dispatcher is macOS-only; on the other hosts, run the entry script directly.

<a id="420f54a5-0007"></a>

## GitHub CLI (`gh`)

Each installer also installs the [GitHub CLI](https://cli.github.com/)
as one of its package steps (`GitHub.cli` via winget on Windows,
`brew install gh` on macOS, the `cli.github.com` apt repo on Ubuntu).
The binary lands on PATH but is unauthenticated -- run

```
gh auth login
```

once per host. The installer cannot do it: authentication requires an
interactive web flow (or a personal-access token paste) that the
operator has to drive.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
