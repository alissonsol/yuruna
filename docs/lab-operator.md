<a id="42383647-0001"></a>

<a id="yuruna-lab-operator-guide"></a>

# Lab operator guide

Bring-up runbook for a Yuruna lab: several machines sharing one
caching proxy, NAS-backed pool and stash storage, and a
pool control service, grouped into pools that each run their own framework
and project repositories.

[Section A: Quickstart](#section-a-quickstart) is the complete command
sequence -- shared services first, then machine by machine.
[Section B: Deep dive](#section-b-deep-dive) explains each step. The
guide ends with a worked
[two-pool split](#two-pools-running-two-different-projects).

Prerequisite: every lab machine has completed the
[single-host operator guide](operator.md) through A.2 (signed in as the test
user). The shared services are built once, on the most powerful
machine; every other machine points at them.

> **Shortcut for the Syzygy host.** [install/Invoke-YurunaSetup.ps1](../install/Invoke-YurunaSetup.ps1)
> runs the shared-services half of this quickstart --
> [A.1](#a1-enable-test-automation-every-machine)-[A.6](#a6-bring-up-the-first-machine)
> -- as one guided command:
>
> ```
> pwsh install/Invoke-YurunaSetup.ps1    # choose "Lab"
> ```
>
> It runs the scripts below on the Syzygy host. On each joining machine, run
> setup and choose **Join an existing Syzygy lab?**, or follow the manual
> steps in [A.7](#a7-enroll-each-additional-machine). Re-running on the Syzygy host adopts healthy
> service VMs; `-Rebuild` replaces them (~15 minutes for the proxy).
> Coverage, `-WhatIf`, and unattended runs:
> [B.0](#42383647-000b).

---

<a id="42383647-0002"></a>

## Section A: Quickstart

"Elevated" means an Administrator PowerShell on Windows. Run commands
from the `yuruna` folder. The one Windows
exception is `install/Invoke-YurunaSetup.ps1`: start it from any PowerShell and it
relaunches itself elevated once, up front.

**On macOS and Ubuntu, do not run these scripts with `sudo`.** The scripts request
`sudo` only for operations that need it. If you run a script as root, its files
belong to root. On macOS, root has no GUI session. Thus, UTM registration, `utmctl`
and the dialog watchdog fail. UTM cannot open these files with your account.

If root owns these files, restore their ownership to your account. Run the script
again without elevation. The UTM image and bundle directories are `~/.yuruna/image`
and `~/.yuruna/guest.nosync`. On Ubuntu, the KVM images and VMs are in `data` in the
checkout.

<a id="42383647-0003"></a>

### A.1 Enable test automation (every machine)

On each lab machine: elevated on Windows; without `sudo` on macOS and Ubuntu
([B.1](#b1-enable-test-automation-every-machine)):

```
pwsh operate/lab/Enable-TestAutomation.ps1
```

On Windows, sign out and back in if it reports display-scaling
changes.

**Guided path** -- on the Syzygy host, `install/Invoke-YurunaSetup.ps1` runs this step
(skipped if the machine only hosts services). Every other lab machine
runs the command above by hand.

<a id="42383647-0004"></a>

### A.2 Create lab storage

Run where the storage lives -- on a machine that mounts the NAS path,
or on the Syzygy host if there is no NAS
([B.2](#b2-lab-storage-pool-and-stash-shares-ideally-on-a-nas)).

**Storage on this machine (no NAS)** -- one command does all of it
(folders, accounts, shares, mounts, config). Elevated on Windows; on
macOS and Ubuntu run it **without** `sudo`:

```
pwsh operate/lab/New-LocalLabStorage.ps1
```

It asks only where storage should live (suggesting a per-OS default),
calls `New-Lab`, and writes `networkStorage.*` and the vault entries --
then skip to the last paragraph of this step.
A later lab on the same machine needs only
`pwsh operate/lab/New-Lab.ps1 -Name <lab-name>` -- it reuses the folders and
accounts already here.

**Storage on a NAS or a separate file server** -- create the folders
and the lab vault here, then create the accounts and grant the share
permissions **on that device**:

```
pwsh operate/lab/New-Lab.ps1 -Name <lab-name> -Root <storage-root>
```

`<lab-name>` is lowercase (letters, digits, hyphens); `<storage-root>`
is e.g. `D:\work` or `/srv`. Share the two folders it created -- one
dedicated account per share, using the passwords `New-Lab` just
generated into the lab vault:

```powershell
# On the machine hosting the shares (elevated, Windows example)
$passwordLabel = switch -Wildcard ($PSUICulture) {
    'pt*' { 'Senha' }
    'zh*' { '密码' }
    'he*' { 'סיסמה' }
    default { 'Password' }
}
New-LocalUser yuruna-pool  -Password (Read-Host -AsSecureString "yuruna-pool`n$passwordLabel")
New-LocalUser yuruna-stash -Password (Read-Host -AsSecureString "yuruna-stash`n$passwordLabel")
New-SmbShare -Name yuruna.pool  -Path D:\work\yuruna.pool  -FullAccess yuruna-pool
New-SmbShare -Name yuruna.stash -Path D:\work\yuruna.stash -FullAccess yuruna-stash
icacls D:\work\yuruna.pool  /grant 'yuruna-pool:(OI)(CI)M'
icacls D:\work\yuruna.stash /grant 'yuruna-stash:(OI)(CI)M'
```

Then, on each machine you configure by hand -- the shared-services
machine now and the first cycle machine in
[A.6](#a6-bring-up-the-first-machine) -- fill `networkStorage.*` in
`config/current/test.config.yml` and store both share passwords in the host
vault ([Setting the SMB passwords in the vault](test-config.md#setting-the-smb-passwords-in-the-vault)).
Machines enrolled in [A.7](#a7-enroll-each-additional-machine)
receive both through the sync.

**Guided path** -- `install/Invoke-YurunaSetup.ps1` runs `New-LocalLabStorage.ps1`
on the Syzygy host when you answer that storage lives here. For a NAS, first
create the shares and accounts on the NAS. Setup configures and mounts
the existing pool and stash shares. In both interactive and unattended
runs, `storage.onFailure` decides whether a failed mount stops setup
(default `stop`) or falls back to local shares (`local` with
`storage.localRoot`). A lab cannot decline
shared storage: the stash service and the pool configuration repository both need
it.

<a id="42383647-0005"></a>

<a id="a3-start-the-caching-proxy-service-one-per-lab"></a>

### A.3 Start the caching proxy (one per lab)

On the Syzygy host; elevated on Windows, unelevated on
macOS ([B.3](#42383647-000e)):

```
pwsh operate/service/Start-CacheVM.ps1
```

Note the cache VM's IP the script prints -- every machine's
`vmStart.cachingProxyIPAddress` ([A.6](#a6-bring-up-the-first-machine))
points at it.

In Grafana, the "Lab token" tile on the Yuruna hosts dashboard shows the
six-character lab token used to enroll hosts. It rotates about
once a minute -- read it fresh each time you run `Register-LabHost.ps1`.

**Guided path** -- `install/Invoke-YurunaSetup.ps1` starts this VM, waits for the
pool aggregator, and writes **this** machine's
`vmStart.cachingProxyIPAddress`. Every other machine gets the value by hand
or through the sync.

<a id="42383647-0006"></a>

### A.4 Start the stash service

Elevated on Windows, unelevated on macOS; needs the A.2 configuration
on this machine ([B.4](#b4-start-the-stash-service)):

```
pwsh operate/service/Start-StashVM.ps1
```

**Guided path** -- `install/Invoke-YurunaSetup.ps1` starts it once storage is
configured; otherwise it lists the stash service as skipped.

<a id="42383647-0007"></a>

### A.5 Start the pool control service

Elevated on Windows, unelevated on macOS
([B.5](#b5-start-the-pool-control-service)):

```
pwsh operate/service/Start-PoolControlVM.ps1
pwsh operate/lab/Register-LabHost.ps1 -LabToken <code>
```

`<code>` is the current "Lab token" tile value
([A.3](#42383647-0005)); `Register-LabHost.ps1`
enrolls this host in the lab.

**Guided path** -- `install/Invoke-YurunaSetup.ps1` does both lines, reading the
rotating token where the tile reads it, from the dashboard's Prometheus
data source -- no tile to copy -- and printing a copy-pasteable command if it could not. It
also ensures the lab's Syzygy pool exists and validates the configuration store;
[pool-admin.md](pool-admin.md) covers manual administration. It does not turn on
auto-enrollment ([B.5](#b5-start-the-pool-control-service)).

<a id="42383647-0008"></a>

### A.6 Bring up the first machine

On the machine that will run cycles first: edit
`config/current/test.config.yml` -- at minimum `repositories.projectUrl` (and
`GH_TOKEN` if private) and `guestSequence`, plus the
`networkStorage.*` values and share passwords from
[A.2](#a2-create-lab-storage) and the `vmStart.cachingProxyIPAddress` from
[A.3](#42383647-0005) -- then enroll,
validate, and run ([B.6](#b6-configure-the-first-machine)):

```
pwsh operate/lab/Register-LabHost.ps1 -LabToken <code>
pwsh operate/Test-RunnerConfig.ps1
pwsh operate/Invoke-ProjectCycle.ps1
pwsh operate/Start-TestRunner.ps1
```

Skip `Register-LabHost.ps1` if this is the Syzygy host --
[A.5](#a5-start-the-pool-control-service) already enrolled it. Fix
every `Test-RunnerConfig` FAIL; debug `Invoke-ProjectCycle` until green; then
leave the runner cycling -- it serves the status page at
`http://<host>:8080/`.

**Guided path** -- on the Syzygy host, `install/Invoke-YurunaSetup.ps1` has already
created `config/current/test.config.yml`, set `repositories.projectUrl` (if
given) and `vmStart.cachingProxyIPAddress`, and run this `Test-RunnerConfig` gate;
the [A.5](#a5-start-the-pool-control-service) enrollment also seeds
`pool.enabled` and `pool.configurationRepositoryUrl`. `guestSequence` and `GH_TOKEN`
are never touched. It runs no cycles -- `Invoke-ProjectCycle.ps1` and
`Start-TestRunner.ps1` are left to you.

<a id="42383647-0009"></a>

### A.7 Enroll each additional machine

> **First time, or a machine that still needs its test account?**
> [Adding a machine to a lab](lab-new-machine.md) walks this same
> sequence in full -- creating the account, signing into it, the GitHub
> credential, and the first `Test-RunnerConfig.ps1` report.

On each remaining machine ([B.7](#b7-each-additional-machine)):

```
pwsh operate/lab/Register-LabHost.ps1 -LabToken <code>
pwsh operate/lab/Sync-HostConfiguration.ps1 -ReferenceHost <ip-or-name>
pwsh operate/Invoke-ProjectCycle.ps1
```

The sync copies the reference host's config converted for this host
and finishes by running `Test-RunnerConfig.ps1`.

If the machine was previously a **standalone host**, run
`pwsh operate/pool/ConvertTo-PoolWorker.ps1 -ReferenceHost <ip-or-name>` in
place of the sync. It does the same sync and then retires the local
services the lab now provides -- which otherwise keep winning the
lookup and quietly serve this host's cycles
([B.7](#b7-each-additional-machine)).

Once `Invoke-ProjectCycle`
is green, open the pool control service UI at
`http://<pool-control-service-vm-ip>/`, add the host to a pool on its Hosts
page, and set that pool's Framework URL and Project URL on its Pools page,
then:

```
pwsh operate/Start-TestRunner.ps1
```

**Guided path** -- run `pwsh install/Invoke-YurunaSetup.ps1` on the machine joining the lab.
Choose **1** (Yes) at **Join an existing Syzygy lab?** and enter the caching proxy's
landing URL. Setup discovers the lab services, enrolls the host, configures its
pool settings, and assigns it to the lab's Syzygy pool if it has no pool
membership, or to `default` in a lab set up before Syzygy pools. With neither
pool, the host stays unassigned and setup warns. It asks for confirmation
before retiring local service VMs or shares.

After enrollment, setup offers to enable test automation. Then it runs
`operate/Test-RunnerConfig.ps1`.
If you enable automation, interactive setup shows the start command after a successful run without warnings.
It first changes the current directory to `operate/`.
To start the runner there, run `pwsh -NoProfile -File ./Start-RunnerConsole.ps1`.

---

<a id="42383647-000a"></a>

## Section B: Deep dive

<a id="42383647-000b"></a>

<a id="b0-the-guided-setup-script-on-a-beacon"></a>

### B.0 Guided setup on a Syzygy host

Reference for the shortcut at the top of this guide. In lab mode
`install/Invoke-YurunaSetup.ps1` covers, on the Syzygy host only: host settings
([A.1](#a1-enable-test-automation-every-machine)), storage
([A.2](#a2-create-lab-storage)), the caching proxy
([A.3](#42383647-0005)), stash
([A.4](#a4-start-the-stash-service)) and pool control service
([A.5](#a5-start-the-pool-control-service)), this host's own
enrollment -- reading the rotating token from the dashboard's Prometheus
data source on the proxy (`<proxy-ip>:3000`) -- and the
`test.config.yml` work and validation gate from
[A.6](#a6-bring-up-the-first-machine), and ensures the lab's Syzygy pool
exists. Host settings are skipped if the machine only hosts
services. The stash service requires storage. For an existing NAS, setup
writes the pool and stash bindings, creates local mount points and mounts
the shares. On Ubuntu it first installs the sudoers rule for `sudo -n`.

Install the OS prerequisites and clone the repository with the bootstrapper.
Create NAS shares and accounts on the storage device. Run the auto-enrollment
sweep ([B.5](#b5-start-the-pool-control-service)) and start the cycles yourself.
You still complete [A.6](#a6-bring-up-the-first-machine).

Bring-up adopts a healthy service VM and replaces an unhealthy,
half-removed, or missing one. `-Rebuild` replaces every service VM in the
run; budget roughly 15 minutes for the proxy.

An interactive run saves the answers it uses in `config/current/setup.answers.lab.yml`.
To use the same settings on the next Syzygy host, specify this file with
`-AnswerFile`. The lab adds only `lab.name` to the keys for a standalone host.

The installer selects the pool name `syzygy-<host platform>-N` automatically. For
example, in `syzygy-macos-159`, `159` is the suffix of the service VM names. The
installer and `operate/lab/Start-Syzygy.ps1` create this pool in the configuration
store only if it is missing. They keep existing pools, including a `default` pool.
The pool control service tells workers which pool to join.

An unattended `storage.kind: local` run also needs
`storage.localRoot`, and is refused in its first second without it --
`New-LocalLabStorage.ps1` runs as a child with its stdin closed, so it
cannot be asked. An interactive run does not ask either: it takes the
platform's convention and records that in the run log. On a Syzygy host,
storage failing ends the run, because the pool configuration repository and the
stash service both live on it.

Parameters, re-run semantics, and what makes a run fail are shared
with the standalone path:
[operator.md B.0](operator.md#b0-the-guided-setup-script). To put a
machine back, see
[operate/lab/Disable-TestAutomation.ps1](../operate/lab/Disable-TestAutomation.ps1)
([B.1](#b1-enable-test-automation-every-machine)).

<a id="42383647-000c"></a>

### B.1 Enable test automation (every machine)

```
pwsh operate/lab/Enable-TestAutomation.ps1
```

Run on each lab machine. Explicit opt-in that turns it into a test
host: display sleep, screensaver, screen lock, display scaling
(Windows), TCC grants (macOS). Administrator on Windows; unelevated on
macOS and Ubuntu -- under `sudo` its PowerShell modules land in root's
profile. Idempotent; supports `-WhatIf`. On Windows, sign out and back
in if it reports display-scaling changes -- OCR needs 100% scaling.
Details: `framework/host/<platform>/Enable-TestAutomation.ps1`.

**Restore the machine.** Stop the test runner first. While the runner controls the
runtime directory, the script cannot start. Run `pwsh
operate/lab/Disable-TestAutomation.ps1`. See
[operator.md](operator.md#putting-the-machine-back).

The optional switch `-StopServices` also stops the cache, stash and pool control VMs.
On the Syzygy host, this stops all lab services. The default operation keeps these
services active.

The script keeps the enrollment, the `pool.*` keys and the internal authentication
key. To leave a pool, use the commands in [pool-admin.md](pool-admin.md). To remove a
host from the dashboard, run `operate/pool/Remove-PoolHost.ps1`.

<a id="42383647-000d"></a>

### B.2 Lab storage: pool and stash shares (ideally on a NAS)

Pool and stash storage ([pool-storage.md](pool-storage.md),
[stash-guide.md](stash-guide.md)) use separate SMB3 shares, `yuruna.pool` and
`yuruna.stash`, on a NAS or on the machine hosting the shared services.
`operate/lab/New-Lab.ps1` creates
the folders, the lab settings and vault, and the seeded pool-configuration
repository in one idempotent step. See [A.2](#a2-create-lab-storage) for the
commands.

`config/current/lab.<lab-name>.yml` records the lab name, creation time,
pool and stash paths, and the path to the pool configuration repository. The corresponding
`vault/current/lab.<lab-name>.vault.yml` holds the lab name and share
credentials. Both YAML documents use schema version 3.

For storage, `Start-Syzygy.ps1` requests a relative `LabFolder` and a separate parent
directory. The defaults are `syzygy/macos`, `syzygy/windows` and `syzygy/ubuntu`.
With the NAS parent `//ypool-nas/work`, the default pool path on macOS is
`//ypool-nas/work/syzygy/macos/yuruna.pool`. Stash uses `yuruna.stash` in the same
`LabFolder` on its selected parent.

For local storage, the SMB shares in `LabFolder` are `yuruna.pool`, `yuruna.stash`
and `yuruna.images`. The third share uses a separate account, `yuruna-images`. The
same rules apply to ownership and confirmation of removal. The default directory for
these shares is `data/lab-storage` in the checkout.

When defining NAS storage, Start-Syzygy collects the pool, stash, and image
storage details in that order before mounting any share. The images prompts
default to `//yimages-nas/work` and `yuruna-images`. Choose the share root.
Syzygy creates `yuruna.images` directly under it and verifies access. Several
labs can use that folder. The first upgraded start needs the images settings.
A newly created directory starts empty. Labs that select an existing directory
can reuse its images. Schedule the restart of the participating Syzygies together.
`Remove-Syzygy.ps1` displays the shared images location and leaves it in
place. To delete it manually on the NAS or through SMB, first stop image
writers in every lab that shares the folder.

Choose a distinct `LabFolder` for another lab of the same host platform, or
accept sharing the existing storage. Choose **1** (Yes) at **Continue with
current settings?** to keep a configured lab's paths. Choose **2** (No) to
redefine storage. Storage without a `LabFolder` is not kept: Start-Syzygy
asks for a `LabFolder` as it does for new storage and offers the previous
folders as copy sources. `Update-Syzygy.ps1` asks for it in its settings
review, before it waits for a commit. A start that cannot ask, such as an
unattended `Update-Syzygy.ps1` start whose review recorded no `LabFolder`,
stops instead. When a destination changes, Syzygy checks the previous pool
and stash folders separately. If it
finds a folder, it asks whether to copy its data. Choose **2** (No, the
default) to skip the copy.
If the previous folder is missing, setup continues with the selected folder,
creating it if needed. Let writes to the previous storage finish before
starting a copy so it captures a consistent set of files. A copy retains
the source data. Syzygy rebuilds the service VMs to use the selected storage.

Syzygy generates one credential for each share account in the lab vault. File system
permissions protect the plain YAML file. You can copy this file to other lab
machines. Other machines cannot decrypt files that use local DPAPI keys. See
`framework/runner/schemas/lab.vault.schema.yml`.

Share the folders with one account for each share, as in A.2. You can use any Samba
or SMB server with the same share names and accounts. On each machine, set
`networkStorage.*`. Put the share passwords in the vault. On hosts that archive
cycles, set `networkStorage.moveLogsToPoolStorage: true`. See
[test-config.md](test-config.md).

**For local storage, run `operate/lab/New-LocalLabStorage.ps1`.** This script calls
`New-Lab` and configures the accounts, SMB server, shares, vault entries, mounts and
six `networkStorage.*` keys. You can run the script again with the same result. Use
`-WhatIf` to see the proposed changes. Use `-MoveLogs` to set
`networkStorage.moveLogsToPoolStorage`. See [operator.md
B.7](operator.md#b7-local-shares-for-pool-and-stash-storage).

The shares are consumed through hosts-file aliases (`ypool-nas`,
`ystash-nas`) resolving to loopback, so a one-machine lab exercises
the same mount and replication code as one with a NAS
([operator.md B.7](operator.md#b7-local-shares-for-pool-and-stash-storage)).

A **standalone** machine gets one more alias, `yuruna-dash`, pointing at
the cache VM rather than at loopback: it makes the Yuruna hosts
dashboard `http://yuruna-dash:3000/d/yuruna-pool/yuruna-hosts`, a URL
worth bookmarking because it survives the cache VM being rebuilt onto a
new DHCP lease. `Invoke-YurunaSetup.ps1` rewrites it every run from the same address
it writes into `vmStart.cachingProxyIPAddress`. A lab gets no such alias -- its
proxy is shared, and every other machine reaches it through that config
key instead.

The alias is **host-local on purpose** -- the service VMs do not use
it. Inside a guest `127.0.0.1` is the guest's own loopback (the mount
fails with `cifs_mount ... -111`), so each VM build bakes the address
this host is reachable at from that VM's network: the LAN address for
a bridged VM, the hypervisor's gateway for a NAT'd one. Two
consequences: the address is fixed at **build** time, so a host that
changes address (or moves between Wi-Fi and Ethernet) needs the
service VMs rebuilt; and inbound TCP 445 must be reachable from the
VM's network for a bridged guest to mount.

**Adding more labs to that machine** takes only `New-Lab`: the share
accounts are machine-wide, so it reuses the root and the credentials
already present rather than minting a second set -- see
[operator.md B.7](operator.md#b7-local-shares-for-pool-and-stash-storage).

**It is for local storage only.** A NAS owns its own accounts -- create
them on the device, then point `networkStorage.*` at it as above.

<a id="42383647-000e"></a>

<a id="b3-start-the-caching-proxy-service--dashboards"></a>

### B.3 Start the caching proxy + dashboards

```
pwsh operate/service/Start-CacheVM.ps1
```

One proxy serves the whole lab. Builds the
`yuruna-caching-proxy-service` VM and exposes ports 80 (CA cert),
3128/3129 (Squid), 3000 (Grafana), 9302 (parser live tail). Elevated on
Windows; unelevated on macOS. On every lab machine, set
`vmStart.cachingProxyIPAddress` to this proxy's IP. The build mints an
internal authentication key into this host's vault when none exists, and the
Yuruna hosts dashboard in Grafana shows the rotating six-character lab
token that later steps redeem to enroll hosts. The cache VM survives
framework reinstalls. Details:
[caching.md](caching.md#42f6b05f-003c).

<a id="42383647-000f"></a>

### B.4 Start the stash service

```
pwsh operate/service/Start-StashVM.ps1
```

Brings up the `yuruna-stash-service` VM -- the lab-wide drop box for
files and snippets (web UI + scp). Elevated on Windows, unelevated on
macOS. It mounts the `yuruna.stash` share
from [B.2](#b2-lab-storage-pool-and-stash-shares-ideally-on-a-nas), so
set that up first. No login; trusted networks only. User guide:
[stash-guide.md](stash-guide.md).

On macOS, `pwsh operate/lab/Start-Syzygy.ps1` defaults all four service VMs to
Bridged mode so each can obtain its own DHCP address on the LAN. Check those
addresses from another LAN machine, including the stash web UI on port 80
and SCP on port 22. Use `-UtmNetworkMode Shared` on a Wi-Fi network that
cannot carry bridged guest traffic. An existing
`YURUNA_UTM_SERVICE_NETWORK_MODE` value of `Bridged` or `Shared` applies
when you omit `-UtmNetworkMode`.

Standalone UTM service starts use Shared NAT on Wi-Fi and Bridged on
Ethernet, including USB Ethernet, when no mode is set. In Shared NAT mode,
peers use `<host-lan-ip>:2222` for stash SSH and SCP.

<a id="42383647-0010"></a>

### B.5 Start the pool control service

```
pwsh operate/service/Start-PoolControlVM.ps1
```

This command starts the `yuruna-pool-control-service` VM. Its UI and API let you
create pools, add hosts and set the repositories for each pool. On Windows, run the
command with administrator rights. On macOS, run it without elevation.

First, configure the shares in
[B.2](#b2-lab-storage-pool-and-stash-shares-ideally-on-a-nas). Cloud-init builds the
daemon in the guest. The host needs no `go` installation. The daemon stores its audit
log and status in `poolStorageNetworkPath`. Open the UI on port 80 at
`http://<pool-control-service-vm-ip>/`. In Grafana, the "Extension hosts" table on
the "Yuruna hosts" dashboard also links to this UI.

With UTM Shared NAT ([B.4](#b4-start-the-stash-service)), other machines use
`http://<host-lan-ip>:8091/`. The host forwards fixed ports for the caching proxy
(`:80`), stash (`:2222`), pool control service (`:8091`) and download agent
(`:8082`).

To enroll this host, run `operate/lab/Register-LabHost.ps1 -LabToken <code>` with the
value from the "Lab token" tile. The script stores the shared authentication key in
the host vault. For the Syzygy host, `install/Invoke-YurunaSetup.ps1` does this step.

An enrolled host joins a pool automatically only if two conditions apply. The
`autoEnrollment` block in `pools.yml` in the configuration store must specify the
target pool. The daemon must run with `--auto-enroll`.

To run the service directly on this host, add `-HostSideProof`. This mode needs
`go` and `pwsh`. The UI is at `http://<host>:8090/`. See [Pool control
service](pool-admin.md#pool-control-service).

Each service VM has its own administrator account and vault key -- see
[VM administrator accounts](operator.md#vm-administrator-accounts).

<a id="42383647-0011"></a>

### B.6 Configure the first machine

On the machine that will run cycles first (any of them):

1. **Enroll in the lab.** Run `pwsh operate/lab/Register-LabHost.ps1 -LabToken
   <code>` with the current value from the "Lab token" tile. For the Syzygy host,
   [B.5](#b5-start-the-pool-control-service) includes this step. Without the token,
   the host runs standalone cycles and sends no reports to the lab dashboards.
2. **Configure the host.** Edit `config/current/test.config.yml`. Include the
   `networkStorage.*` values from
   [B.2](#b2-lab-storage-pool-and-stash-shares-ideally-on-a-nas). Put the share
   passwords from that step in the vault. Set
   `vmStart.cachingProxyIPAddress` to the address from [B.3](#42383647-000e). Run
   `pwsh operate/Test-RunnerConfig.ps1`. See [single-host operator guide
   B.6](operator.md#b6-configure-and-validate).
3. **Test one local cycle.** Run `pwsh operate/Invoke-ProjectCycle.ps1`. If the cycle
   fails, correct the problem. Run the test again until the cycle passes. A single cycle
   makes it easier to find problems.
4. **Start continuous cycles.** Run `pwsh operate/Start-TestRunner.ps1`. The runner
   starts the status page at `http://<host>:8080/`. See
   [runner-outer-loop.md](runner-outer-loop.md).

<a id="42383647-0012"></a>

### B.7 Each additional machine

Step by step, with the human parts (test account, sign-in, GitHub
credential, reading the first validation report):
[Adding a machine to a lab](lab-new-machine.md).

1. **OS baseline, preflight, install, test user** -- single-host operator guide
   through [A.2](operator.md#a2-create-the-test-user); reboot if the
   installer asks.
2. **Enable test automation** -- `pwsh operate/lab/Enable-TestAutomation.ps1`
   ([B.1](#b1-enable-test-automation-every-machine)).
3. **Enroll in the lab, then sync configuration from an existing
   host:**

   ```
   pwsh operate/lab/Register-LabHost.ps1 -LabToken <code>
   pwsh operate/lab/Sync-HostConfiguration.ps1 -ReferenceHost <ip-or-name>
   ```

   `Register-LabHost.ps1` redeems the "Lab token" tile code at the
   aggregator and stores the internal authentication key in this
   host's vault. The sync then copies the reference host's
   `test.config.yml` converted for this host (share paths, mount
   points, host aliases) and **finishes by running Test-RunnerConfig.ps1**.
   If the aggregator is unreachable, skip `Register-LabHost.ps1` and pass
   the raw key (from the shared-services host's vault) to the sync:
   `-InternalAuthenticationKey '<raw-key>' -SaveInternalAuthenticationKey`. No local
   caching proxy is needed -- the synced `vmStart.cachingProxyIPAddress`
   points at the shared one.

   Before a write, the script compares the reference configuration with the local
   `test.config.yml.template`. If the reference is out of date, the script asks for
   confirmation. It lists obsolete keys still in use, missing keys and keys that the
   schema no longer includes.

   On the reference host, run `pwsh framework/tools/Convert-RunnerConfig.ps1`. Then
   run `pwsh operate/Test-RunnerConfig.ps1` there. Synchronize the configuration
   again. The switch `-AllowStaleReference` permits differences. With
   `-NonInteractive`, an obsolete reference stops the operation unless you specify
   this switch.

   **For a former standalone host, convert the host first.** The script
   `Sync-HostConfiguration.ps1` replaces the configuration but keeps the local
   service VMs. For each extension, the runner first checks the operator setting,
   then a local VM and then the pool record. A local stash VM can supply all cycles
   successfully without access to the lab service. Each cycle restarts registered
   service VMs that you stopped. Run the commands below.

   ```
   pwsh operate/lab/Register-LabHost.ps1 -LabToken <code>
   pwsh operate/pool/ConvertTo-PoolWorker.ps1 -ReferenceHost <ip-or-name>
   ```

   It runs the sync above, then retires every local service VM
   (caching proxy, stash, pool control service, download agent) through each
   service's own `Stop-*VM.ps1` -- which also clears the
   extension marker and refreshes `host.registration.json`, so the
   host drops off the dashboard's Extension hosts row within one
   aggregator poll -- drops the hosts-file aliases those services
   owned, and verifies the end state. `-KeepCachingProxy` keeps a warm
   local Squid on a slow link. Add `-WhatIf` to preview; that needs no
   elevation.

   The internal authentication key is **required** for the conversion.
   Without it the vault entries this machine minted for the shares it
   used to serve itself would survive, and the lab's storage has never
   seen those passwords -- the mount fails later with a credential
   error nobody connects back to this step.

   First, run `pwsh operate/lab/Clear-LocalLabStorage.ps1` with `-ReportOnly`.
   Without this option, the script removes the SMB shares, the accounts
   `yuruna-pool`, `yuruna-stash` and `yuruna-images`, and the loopback exemptions. It
   keeps the data. It shows the sizes of directories in the storage root and the
   command to release the space.
4. **(Recommended) one local cycle** -- `pwsh operate/Invoke-ProjectCycle.ps1` to
   prove the host green standalone before the pool drives it.
5. **Join a pool and take assignments** -- open the pool control service UI at
   `http://<pool-control-service-vm-ip>/` (linked as "Pool control service" in the
   "Extension hosts" table on the Yuruna hosts dashboard in Grafana), add
   this host to a pool on the Hosts page, and set that pool's Framework URL
   and Project URL on the Pools page. CLI equivalent:
   `operate/pool/Add-PoolMembership.ps1` + `operate/pool/Set-PoolRepository.ps1`
   ([pool-admin.md](pool-admin.md)). Then start
   `pwsh operate/Start-TestRunner.ps1`.

---

<a id="42383647-0013"></a>

## Troubleshooting bring-up

Symptoms specific to this runbook. Storage-mount problems in general
are in [pool-storage.md](pool-storage.md#operating--troubleshooting).

**`New-LocalLabStorage.ps1` stops at `[5/8]` with an exit-131 error
naming .NET or `libhostfxr` (macOS).** The step re-launches itself
under `sudo` to write `/etc/hosts`, and a Homebrew PowerShell cannot
start without the `DOTNET_ROOT` its wrapper sets. Record the runtime
location once, then re-run -- the script picks up where it stopped:

```
echo "$(brew --prefix dotnet)/libexec" | sudo tee /etc/dotnet/install_location_$(uname -m)
```

Current installs write this file for you; only older hosts need it.

**SMB mounts fail at `[8/8]` with an authentication error, and
the password is right (macOS).** `smbd` accepts only the SMB-NT
credential, which `sysadminctl` does not create; current versions
enable and prove it. To repair an account created earlier, per
account:

```
sudo pwpolicy -u yuruna-pool -sethashtypes SMB-NT on
sudo sysadminctl -resetPasswordFor yuruna-pool -newPassword '<the lab-vault password>'
```

The hash type only affects passwords set *afterward*, so the re-set
is required. The password is in
`vault/current/lab.<lab-name>.vault.yml`.

**A service VM script reports success but the VM is not running, or
blames cloud-init / the daemon build / the NAS for a VM that never
booted.** All three scripts assert the VM reached `running` before
anything downstream and fail naming the state they observed, so this
symptom means the scripts are out of date.

**A service VM reports its pool or stash share as unavailable.** The
building host resolves the NAS server name for the VM, and a name that
exists only in another machine's hosts file resolves nowhere on a new
one. The scripts `Start-Syzygy.ps1` and `install/Invoke-YurunaSetup.ps1` request the
IP address for this name. To add the name manually, open a shell with administrator
rights. Run `pwsh framework/automation/Set-HostAlias.ps1 -Hostname ypool-nas
-IPAddress <NAS address>`.
On a VM built from the current seeds, the 30-minute NAS credential
refresh then mounts the share and runs the VM's bring-up again; an older
VM needs a rebuild.

**Worker setup reports that the caching proxy does not reach the Syzygy
service.** A pool worker finds the Syzygy through the pool aggregator in the
caching proxy, which polls the Syzygy service of the machine that built the
proxy (`syzygyService.port`, 8081 by default). On that machine, run `pwsh
operate/lab/Start-Syzygy.ps1`. The script starts the Syzygy service. It opens the
port with the firewall rule `Yuruna: Allow inbound TCP :8081 (Syzygy service)`. Older
service VMs still use port 8080 for the host service. Rebuild them with the same
command.

The aggregator reads the Syzygy service once per poll, every 30 seconds by
default, so a lab built moments ago, or one read that timed out, looks
unconfirmed until a later poll. Setup waits up to 90 seconds for the
aggregator to confirm the service before it fails, and the message names the
reason it still reports: the cache VM has no Syzygy service address
(rebuild it with `Start-Syzygy.ps1`), the last read of the address failed,
with the aggregator's error, or the address answers as another machine.
`Start-Syzygy.ps1` runs the same discovery on the Syzygy before it shows the
lab dashboard address, so an address it printed was discoverable then.

**A pool worker warns that the Syzygy has no enrolled Git mirror signing
key.** The host joins without a key and its Git mirror reads stay unverified.
`Start-Syzygy.ps1` enrolls its caching proxy's key in its own
`config/current/test.config.yml` after the proxy starts; run it on the Syzygy, then join
again. A key that fails validation is never copied.

**The pool control VM never mounts the pool share --
`cifs_mount failed w/return code = -111`.** The share's server name
resolved to something host-local (`mount error(13)` is a rejected
credential instead -- see above). Current builds bake a guest-reachable
address into the seed; an older VM needs rebuilding. Confirm from
inside the guest:

```
getent hosts ypool-nas          # what the guest resolves, if anything
grep cifs /etc/fstab            # the ip= option should name the host
```

**Bundle or artifacts are root-owned and UTM will not open the VM
(macOS).** Something was run with `sudo`. See the note at the top of
[Section A](#section-a-quickstart) for the affected directories, then
re-run unelevated.

---

<a id="42383647-0014"></a>

<a id="two-pools-running-two-different-test-sets"></a>

## Two pools running two different projects

A worked example: one lab, two groups of hosts, each running a
different body of tests. Names are placeholders.

Assume four hosts registered and green standalone
([B.7](#b7-each-additional-machine)), the pool NAS
([B.2](#b2-lab-storage-pool-and-stash-shares-ideally-on-a-nas)), and
the pool control VM
([B.5](#b5-start-the-pool-control-service)). `<configuration-url>` is the
writable pool-configuration git URL; every command that mutates configuration takes
it.

<a id="42383647-0015"></a>

### 1. Choose each pool's framework and project repositories

Each pool runs one framework/project repo **pair**: a pooled member
overrides its `repositories.*` URLs with the pool's pair for the cycle
and runs that project's `test.runner.yml` plan. Two bodies of tests
therefore mean two project repos -- or two branches or forks of one.
`GH_TOKEN` is never stored in pool configuration; it stays host-local.
Nothing is registered up front: step 4 sets each pair directly on its
pool.

<a id="42383647-0016"></a>

### 2. Create both pools

```powershell
pwsh operate/pool/New-Pool.ps1 -PoolID poola -DisplayName 'Pool A' -ConfigurationGitUrl <configuration-url>
pwsh operate/pool/New-Pool.ps1 -PoolID poolb -DisplayName 'Pool B' -ConfigurationGitUrl <configuration-url>
```

`-PoolID` is permanent -- `New-Pool.ps1` mints a stable `poolGuid` for
it, so renaming later means a new pool
and forks the telemetry history.

<a id="42383647-0017"></a>

### 3. Split the hosts between them

A host belongs to **at most one pool**, which is what makes the split
meaningful. Each `-HostID` is that host's `runtime/host.uuid`:

```powershell
pwsh operate/pool/Add-PoolMembership.ps1 -PoolID poola -HostID <host-1-uuid> -ConfigurationGitUrl <configuration-url>
pwsh operate/pool/Add-PoolMembership.ps1 -PoolID poola -HostID <host-2-uuid> -ConfigurationGitUrl <configuration-url>
pwsh operate/pool/Add-PoolMembership.ps1 -PoolID poolb -HostID <host-3-uuid> -ConfigurationGitUrl <configuration-url>
pwsh operate/pool/Add-PoolMembership.ps1 -PoolID poolb -HostID <host-4-uuid> -ConfigurationGitUrl <configuration-url>
```

<a id="42383647-0018"></a>

### 4. Set each pool's framework and project URLs

```powershell
pwsh operate/pool/Set-PoolRepository.ps1 -PoolID poola -FrameworkUrl <framework-url> -ProjectUrl <project-a-url> -ConfigurationGitUrl <configuration-url>
pwsh operate/pool/Set-PoolRepository.ps1 -PoolID poolb -FrameworkUrl <framework-url> -ProjectUrl <project-b-url> -ConfigurationGitUrl <configuration-url>
```

From the pool control service UI, type the same two URLs into each pool's
**Framework / Project** cell on the Pools page (`/pools`) -- the Framework
URL in the top box, the Project URL in the bottom one -- and save. A pool
holds exactly one pair; setting it replaces the previous one. Members do
not split the work: every `poola` member clones `<project-a-url>` and runs
its full plan, reporting under the pool.

<a id="42383647-0019"></a>

### 5. Verify before the next cycle

```powershell
pwsh operate/pool/Test-PoolConfiguration.ps1 -ConfigurationGitUrl <configuration-url>          # schema-validates the configuration files
pwsh operate/pool/Get-PoolStatus.ps1  -PoolID poola -ConfigurationGitUrl <configuration-url>
pwsh operate/pool/Get-PoolStatus.ps1  -PoolID poolb -ConfigurationGitUrl <configuration-url>
```

`Test-PoolConfiguration.ps1` also enforces the one-pool-per-host rule;
`Get-PoolStatus.ps1` shows members, `configuredState`, and the pool's
framework and project URLs. Neither probes the repo URLs -- a typo first
surfaces when a member's next cycle clones. Each runner pulls configuration at
cycle start, so a change takes effect next cycle with no restart.

<a id="42383647-001a"></a>

### 6. Operate the two pools independently

`configuredState` is per pool, so one can be paused while the other keeps
cycling:

```powershell
pwsh operate/pool/Set-PoolConfiguredState.ps1 -PoolID poolb -State paused -ConfigurationGitUrl <configuration-url>
pwsh operate/pool/Set-PoolConfiguredState.ps1 -PoolID poolb -State run    -ConfigurationGitUrl <configuration-url>
```

To move a host from Pool A to Pool B, drain it first, let its current
cycle finish, then remove and re-add:

```powershell
pwsh operate/pool/Set-PoolConfiguredState.ps1  -PoolID poola -State drain  -ConfigurationGitUrl <configuration-url>
pwsh operate/pool/Remove-PoolMembership.ps1   -PoolID poola -HostID <host-2-uuid> -ConfigurationGitUrl <configuration-url>
pwsh operate/pool/Add-PoolMembership.ps1        -PoolID poolb -HostID <host-2-uuid> -ConfigurationGitUrl <configuration-url>
pwsh operate/pool/Set-PoolConfiguredState.ps1  -PoolID poola -State run    -ConfigurationGitUrl <configuration-url>
```

Draining stops the runner process on every Pool A member, so restart
`Start-TestRunner.ps1` on the hosts that stayed -- and on the moved
host once it is in Pool B. Full command reference and limitations:
[pool-admin.md](pool-admin.md).

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
