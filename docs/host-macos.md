<a id="42885ada-0001"></a>

<a id="macos-utm-host----troubleshooting"></a>

# macOS UTM host troubleshooting

**WARNING:** If you do not understand an operation, do not do it.
These short instructions omit details. An incorrect command can stop the runner or change the host configuration.

<a id="42885ada-0015"></a>

## Keep the runner in a tmux or screen session

On the Mac, use the desktop account that has the necessary permissions.
Open the terminal application that has Accessibility, Screen Recording
and Automation permissions. An SSH session cannot supply these permissions.

A session in `tmux` or `screen` keeps the runner and its child processes
open when you close the terminal window. Without this session, the
processes can receive the SIGHUP signal.

From the repository root, start a session with one of these commands.

```sh
tmux new-session -s yuruna
```

or:

```sh
screen -S yuruna
```

In that session, start the runner with your usual options.

```sh
pwsh operate/Start-TestRunner.ps1
```

Before you close the terminal, disconnect from the session.
In `tmux`, press **Ctrl+B**, then **D**.
In `screen`, press **Ctrl+A**, then **D**.

To connect again, use the same desktop account.
Use `tmux attach-session -t yuruna` or `screen -r yuruna`.
Do not start a second runner.

To stop the runner, connect to the session.
If the current cycle must finish first, select **Pause after cycle**.
When you are ready to stop the runner, press **Ctrl+C**.

Stay logged in to the desktop. Keep the Mac awake.
The session cannot restart the runner after a failure.
If you log out or restart the Mac, start the session again.

That start also starts the host controller, which carries out a host update
(**Update host** on the Diagnostics page), when no controller is running and
`Enable-TestAutomation.ps1` has deployed it. The controller gets a detached
session of its own, `yuruna-controller`, on a `tmux` server of its own
(`-L yuruna-controller`, without your `tmux` configuration), or under `screen`
on a host without `tmux`; your own session is never used. Leave it running.
Read it with `tmux -L yuruna-controller attach -t yuruna-controller` or
`screen -r yuruna-controller`. A runner a host update starts runs in yet
another session, its console:
`tmux -S ~/.yuruna/host-repair/host-controller/runner-console.sock attach`.
After a logout or a reboot the controller is back only once you start the
runner again from the desktop session; a start over SSH starts none. See
[Host update and the runner's console](runner-outer-loop.md#host-update-and-the-runners-console).

<a id="42885ada-0002"></a>

## Packages, PATH, and Homebrew issues

- Non-Homebrew packages (e.g. PowerShell) aren't covered by `brew update`/`upgrade`.
- Different install methods can shadow each other via PATH order.
- For most cases, use `brew-doctor-fix.sh`; occasionally you'll need manual steps like `brew uninstall powershell && brew install powershell`.

<a id="42885ada-0012"></a>

## After a macOS major upgrade

A major upgrade -- 26 to 27, not 27.0 to 27.1 -- rebuilds parts of the surface
the harness configures. App preference domains come back at their defaults, and
the privacy grants are re-asked. Settings that were applied months ago are then
gone, and the gate reports each of them separately, so one event arrives as a
handful of unrelated-looking failures.

The knobs in UTM's own domain are the ones that go quietly, because nothing
about UTM looks different afterwards:

```
defaults read com.utmapp.UTM NSAppSleepDisabled                  # want: 1
defaults read com.utmapp.UTM KeepRunningAfterLastWindowClosed    # want: 1
```

Unset, the first lets macOS throttle UTM until its window leaves the capture
list while the VM keeps running, and the second makes closing any VM window
quit UTM -- which saves the state of every VM still up, so the service VMs come
back `suspended`. Neither needs sudo.

**Check first whether they are unset or unreadable.** UTM is sandboxed, so that
domain resolves into its container, and macOS gates one app's access to
another's container data behind a grant the terminal application holds. Without
it both reads and both writes fail and the exit code alone cannot say why:

```
defaults write com.utmapp.UTM NSAppSleepDisabled -bool YES
# Error: Could not write domain .../com.utmapp.UTM; exiting
```

That is a file-access refusal, not a switch that is off, and no amount of
re-running the host setup changes it -- the write is refused the same way each
time. The POSIX mode is not the signal either: the plist is owned by the
account at `-rw-------` and still will not open. Grant **Full Disk Access** to
the terminal application, then fully quit it (Cmd-Q) and relaunch -- macOS does
not honor that grant in an already-running process. Rename-YurunaVM edits the same
container, so it is blocked by the same missing grant.

With the container readable, re-run the host setup, which re-applies all of it
and re-requests the grants:

```
pwsh operate/lab/Enable-TestAutomation.ps1
```

Before you close UTM, stop the service VMs with `operate/service/Stop-CacheVM.ps1`
and `operate/service/Stop-StashVM.ps1`. Then close UTM and start it again. UTM reads
both preferences only at startup. See [Service VMs come back `suspended` after UTM is
quit](#service-vms-come-back-suspended-after-utm-is-quit).

If setup used an earlier major version, `pwsh operate/Test-RunnerConfig.ps1` reports
the upgrade under **Host setup freshness**. This section identifies the common cause
before subsequent sections give the effects.

<a id="42885ada-0003"></a>

## The unified screen lock asks for your account password, not sudo's

`sysadminctl -screenLock` is backed by a secure-keyring entry, so it wants the
**macOS account password** on top of sudo. `Enable-TestAutomation.ps1` asks for
it separately from the sudo prompt, and it is masked.

Do **not** run the shape that looks obvious:

```
sudo sysadminctl -screenLock off -password -     # DON'T
```

`-password -` makes sysadminctl read the password from stdin with a plain
stream read -- it never turns terminal echo off, so every character you type
appears on screen and stays in the scrollback. Passing `-password <plaintext>`
is worse: `ps` shows it to every account on the machine while the call runs.

To set it by hand, pipe a silently-read password in (works in both zsh and
bash -- `read -p` is bash-only and means something else in zsh):

```
printf 'Enter the macOS account password.\nPassword: ' && read -rs YPW && echo && \
  printf '%s\n' "$YPW" | sudo sysadminctl -screenLock off -password -; unset YPW
```

The state persists across reboots, so this is a one-time step. The same
command with a number instead of `off` restores a delay in seconds -- which is
what `Disable-TestAutomation.ps1` does from the captured pre-automation state.

<a id="42885ada-0004"></a>

## The permissions only a person can give (and why no password replaces them)

Four macOS privacy grants gate the harness. They are held by the **terminal
application**, not by `pwsh`:

| Grant | Pane | Needed for |
| --- | --- | --- |
| Accessibility | Privacy & Security > Accessibility | posting keystrokes into UTM guest windows without holding focus |
| Screen Recording | Privacy & Security > Screen Recording | window **titles** from `CGWindowList` and `screencapture -l <windowId>` |
| Automation -> UTM | Privacy & Security > Automation | `utmctl`, which drives UTM over Apple Events |
| Full Disk Access | Privacy & Security > Full Disk Access | reading and writing UTM's preferences, which live inside its sandbox container |

**No script can grant these, with or without an administrator password.** macOS
keeps them in the TCC databases; System Integrity Protection guards those
against every writer including root, and `tccutil` can only *reset* a decision,
never make one. The only supported way to pre-authorize them is a **Privacy
Preferences Policy Control (PPPC) payload delivered by an MDM server** the Mac
is enrolled with -- a profile installed by hand is not honored for PPPC. On a
fleet, that is the route: ship a PPPC profile that grants
`kTCCServiceAccessibility`, `kTCCServiceScreenCapture` and
`kTCCServiceAppleEvents` (target `com.utmapp.UTM`) to your terminal's bundle id.
Anything short of MDM means a human clicks once per grant per machine.

So the harness does everything short of that:

- **Detection without prompting.** `AXIsProcessTrusted` and
  `CGPreflightScreenCaptureAccess` read the current state and never raise a
  dialog, so the pre-cycle configuration check can report them.
- **`Enable-TestAutomation.ps1` raises each dialog, opens the exact pane, and
  then waits and re-reads**, so the run confirms the grant rather than telling
  you to re-run and find out.
- **One registry, one wording.** Detection and instructions live in
  `Get-MacOperatorGrant` (`framework/runner/modules/Test.HostCondition.Mac.psm1`). Both
  `Test-RunnerConfig.ps1` and the per-cycle `Assert-HostConditionSet` render from it,
  so the gate and the runner cannot describe the same permission differently.
  Adding another grant is one entry in that registry and nothing else.

Automation -> UTM is the one exception to "the gate reports it": macOS offers no
way to *read* that grant that does not itself raise the dialog, and a gate that
pops a modal before every cycle would hang an unattended host on a question
nobody is there to answer. `Test-RunnerConfig.ps1` lists it so the prompt is expected;
`Enable-TestAutomation.ps1` triggers it while you are at the machine.

If a grant is toggled ON and the check still refuses, the usual causes are: the
entry is for `pwsh` rather than the terminal app; Screen Recording was granted
without fully quitting the terminal afterward; or the check is running in an
SSH session, which cannot hold these grants at all (the gate says so instead of
failing, since it is describing the wrong session).

The host controller reads the grants that have a silent probe in its own
session when it starts. When one reads as denied, or its session is an SSH
login or not the desktop session, a host update is refused with
`session_unusable` before anything stops: end its session
(`tmux -L yuruna-controller kill-session -t yuruna-controller`, or
`screen -S <pid>.yuruna-controller -X quit` from `screen -ls`), stop a running runner
after its cycle, and start the runner again from the terminal application that holds the
grants.

The `full` scope of a host update needs root for the installer and the
settings. `Enable-TestAutomation.ps1` installs, asking for the password only
when its rule is not already in force, `/etc/sudoers.d/yuruna-host-update-access`, which lets the test
account write and remove one file, `/etc/sudoers.d/yuruna-host-update`, and
nothing else. During those two phases that file holds a temporary rule that
expires by its own date (`NOTAFTER`); `Disable-TestAutomation.ps1` removes both.
The access entry is Yuruna's own file, replaced when its text differs, and
`-NoOperatorPrompt` never installs it. Its password box also lists the root
writes of the settings pass that follows, so one prompt covers both, and a
declined prompt is not asked again.
To see what is there: `sudo ls /etc/sudoers.d | grep yuruna`.

<a id="42885ada-0005"></a>

## `utmctl missing on PATH` -- the gate fails on a Mac where UTM is installed

If UTM is on the Mac but `utmctl` is not on `PATH`,
`Test-RunnerConfig.ps1` shows `[PASS] UTM.app installed.`
The next line starts with `[FAIL] utmctl missing on PATH`.
`Start-TestRunner.ps1` does not start the cycle.
It shows **Pre-cycle configuration check FAILED**.

UTM keeps `utmctl` in the application bundle at
`/Applications/UTM.app/Contents/MacOS/utmctl`.
The UTM installer does not add this directory to `PATH`.
Yuruna uses `utmctl` for each VM operation.

Either repair works:

```
pwsh framework/host/macos.utm/Enable-TestAutomation.ps1
```

or, for a session that already has a warm `sudo` timestamp:

```
sudo mkdir -p /usr/local/bin && sudo ln -sfn /Applications/UTM.app/Contents/MacOS/utmctl /usr/local/bin/utmctl
```

`install/macos.utm.sh` creates this link and refuses to report success without
it, so a host installed with the current bootstrapper never reaches this state.
An attended run without `--all-users` skips the link where a new login shell already finds
the bundle's `utmctl` through another directory of `/etc/paths` or
`/etc/paths.d` (Homebrew's `bin`, where the cask links it, once
`/etc/paths.d/homebrew` exists).
A host provisioned before that, or one where UTM was installed by hand from the
`.dmg`, needs one of the two commands above. A re-run of the installer also
hands a UTM installed from the `.dmg` to the cask, so it is upgraded from then
on, unless a service VM is running.

`/usr/local/bin` and not only Homebrew's `bin`: the stock `/etc/paths` lists
`/usr/local/bin`, so a login shell, a LaunchAgent and an `ssh host command` all
see it. Homebrew's `bin` only reaches shells that ran `brew shellenv`, which the
host service and the runner's own children do not.

If the link is in place and `utmctl` *still* does not resolve, the shell profile
on this account is replacing `PATH` rather than adding to it -- check
`~/.zprofile` and `~/.zshrc` for a bare `export PATH=...`.

<a id="42885ada-0006"></a>

## PowerShell, .NET, and nested `sudo pwsh`

`install/macos.utm.sh` prefers the Homebrew **formula** for PowerShell, which is
framework-dependent on brew's `dotnet` and locates its runtime through
`DOTNET_ROOT`, exported by the wrapper on `PATH`. A Mac that also carries
Microsoft's `.pkg` keeps it installed, but every installer run upgrades the
formula and links the newest `pwsh` into `/usr/local/bin`, so the host
service and the runner's children, which never ran `brew shellenv`, run that
copy too. Any `pwsh` started without
that environment -- notably a nested `sudo pwsh`, whose `env_reset` strips it --
fails to find `libhostfxr` and exits **131** before running a line of script.
The error names .NET, never the caller, so it surfaces far from its cause -- for
example `New-LocalLabStorage.ps1` dying at step 5/8.

The installer records the runtime location in `/etc/dotnet/install_location_$(uname
-m)` for all users. The file applies to each `pwsh` process, regardless of its
environment. On macOS, `Get-SudoPwshArgumentList` in
`framework/automation/Yuruna.Common.psm1` adds `-E` for each nested launch. When the
write is refused, an attended install records
an issue and goes on, and an unattended one fails. To repair a host that predates
both, or whose write was refused:

```
sudo mkdir -p /etc/dotnet
echo "$(brew --prefix dotnet)/libexec" | sudo tee /etc/dotnet/install_location_$(uname -m)
```

`-E` is macOS-only on purpose: Linux ships a self-contained PowerShell that
needs nothing preserved, and a `NOSETENV` sudoers rule there rejects `-E`
outright.

<a id="42885ada-0007"></a>

## Do not run the harness scripts under `sudo`

They are built to run unelevated and to elevate individual operations. Under
`sudo` the failure is not (mainly) file ownership -- it is that **root has no
Aqua session**: `open -g -a UTM`, `utmctl`, and the `osascript` dialog watchdog
are per-GUI-session, so a root run dies at "UTM did not register `<vm>`" long
before anything mounts. Plain `sudo` also resets `HOME` to `/var/root`, so
bundles, images, the harness SSH key and the vault land in root's home.

Restore ownership on the affected `~/.yuruna/image` or
`~/.yuruna/guest.nosync` tree and re-run unelevated. If `~/.yuruna` itself
has the wrong owner, restore ownership of that directory without recursion
so its private state retains its existing permissions.

<a id="42885ada-0008"></a>

## Cleaning up old files

Run `Remove-OrphanedVMArtifact.ps1`. It removes per-VM artifacts (bundles, ISOs, etc.) for any VM that no longer exists. Downloaded base images are KEPT so later `Initialize-GuestImage.ps1` runs don't re-download them; refresh one with the matching `Initialize-GuestImage.ps1`.

<a id="42885ada-0009"></a>

## `tapOn` loops on "UTM window for `<vm>` not found"

Symptom: the first OCR step (e.g. "Try or Install Ubuntu") matches and
steps succeed, then a later `tapOn` warns repeatedly:

```
WARNING: UTM window for 'test-...' not found (CG query returned: not_found).
  Open the VM in UTM.app before using tapOn.
DEBUG:   Window capture unavailable -- retrying
```

Two possible causes:

1. **Terminal lacks Screen Recording permission.**
   `CGWindowListCopyWindowInfo` strips window titles without this TCC
   grant. Region-capture OCR still works via the AppleScript /
   Accessibility fallback (a different TCC bucket).

2. **UTM's VM window has `NSWindowSharingNone`** (some UTM + Apple
   Virtualization builds). Reachable via the Accessibility API but
   omits `kCGWindowName` from CGWindowList regardless of Screen
   Recording. The harness automatically falls back to AppleScript bounds --
   debug output shows `CG window query: not_found` then
   `Window bounds query (fallback): <x>,<y>,<w>,<h>`.

Fix for (1):

1. System Settings -> Privacy & Security -> **Screen Recording** ->
   enable your terminal.
2. **Fully quit** the terminal (Cmd-Q) and relaunch -- TCC grants don't
   apply to a running process.
3. Re-run the harness.

Case (2) needs no action. If `Window bounds query (fallback)` also
returns `not_found`, UTM's window isn't open: double-click the `.utm`
bundle or click the VM in UTM's sidebar.

<a id="42885ada-000a"></a>

## `screencapture -l` returns black, or "UTM window for `<vm>` not found", on a different macOS Space

If you switched Spaces and the runner started failing screen captures
or window-id lookups, verify:

- The window-finder JXA in
  [`Yuruna.Host.psm1`](../framework/host/macos.utm/modules/Yuruna.Host.psm1)
  uses `kCGWindowListOptionAll` (not `OnScreenOnly`) -- only `OptionAll`
  enumerates UTM windows on another Space.
- `Enable-TestAutomation.ps1` flipped `AppleSpacesSwitchOnActivation` to
  `false`:

  ```bash
  defaults read NSGlobalDomain AppleSpacesSwitchOnActivation
  ```

  Returns `1` or "does not exist" -> re-run `pwsh ./Enable-TestAutomation.ps1`.

- Right-click UTM in the Dock -> Options -> Assign To -> All Desktops.
  Pins UTM windows on every Space. (Not scripted -- Dock plist edits are
  fragile.)

QEMU+VNC guests (any guest opting into `-vnc` in `AdditionalArguments`)
are Space-independent and need none of the above.

<a id="42885ada-000b"></a>

## `Assert-ScreenRecording` false positive -- toggle is on but harness refuses to start

System Settings shows the toggle ON, you've fully quit and relaunched,
yet `Start-TestRunner.ps1` still rejects with "Screen Recording is
not granted" -- the probe is misreporting.

Ground-truth JXA call:

```
osascript -l JavaScript -e '
ObjC.import("CoreGraphics");
ObjC.bindFunction("CGPreflightScreenCaptureAccess", ["bool", []]);
$.CGPreflightScreenCaptureAccess();'
```

If that prints `true`, the grant is in place. Workaround:

```
export YURUNA_SKIP_SCREEN_RECORDING_CHECK=1
pwsh operate/Start-TestRunner.ps1
```

The host controller's session keeps the `YURUNA_SKIP_*` variables of the start
that created it, so the override also holds for the controller's reading of its
own session and for the runner a host update starts. A controller already
running keeps the environment it started with: set the override before the
start that creates the controller session.

Open an issue with:
- `sw_vers -productVersion`
- `echo $TERM_PROGRAM $TERM_PROGRAM_VERSION`
- The JXA command above
- And:
  ```bash
  osascript -l JavaScript -e '
  ObjC.import("CoreGraphics"); ObjC.import("Foundation");
  $.CFArrayGetCount($.CGWindowListCopyWindowInfo(1, 0));'
  ```

<a id="42885ada-000c"></a>

## Unrelated UTM VMs split test guests onto a second vmnet-shared bridge

**Limitation:** before starting a `Start-TestRunner.ps1` cycle, stop
(or pause) every other UTM VM in the library. Leaving an unrelated VM
running is a known-bad state -- cloud-init in the test guests will fail
to reach the host caching proxy and the cycle will fail at the first
`fetch-and-execute` step.

Symptom in the cycle log:

```
cachingProxyIPAddress: 192.168.7.46
guest.<os> Start-YurunaVM: PASS ==> IP: 192.168.64.4
Failure pattern matched: 'NONZERO SCRIPT EXIT:' -- aborting wait early
```

OCR of the failing console shows the guest cloud-init retrying:

```
cloud-init[...]: --... (try: N) http://192.168.64.1:8080/yuruna-repo/usr/local/lib/yuruna/fetch-and-execute.sh
cloud-init[...]: Connecting to 192.168.64.1:8080... failed: Connection timed out.
```

Root cause: macOS `vmnet-shared` allocates **one bridge interface per
vmnet "session"**. The first running VM owns `bridge100` (host side
`192.168.64.1/24`); the second is pushed onto `bridge101` (host side
`192.168.65.1/24`). The two bridges do not route to each other, and
yuruna only observes the first bridge at cycle start -- so the host
proxy IP it bakes into the test guests' cloud-init seed.iso is the
bridge100 host IP. When the guests land on bridge101 (an unrelated UTM
VM already claimed bridge100), `192.168.64.1:8080` is unreachable from
inside the guest.

Confirm:

```
ifconfig | grep -E '^bridge|inet 192\.168\.6[45]'
# Two bridges present => second one is the trap. Stop the
# unrelated VM and rerun:
utmctl list
utmctl stop <unrelated-vm-name>
```

A persisted snapshot-renamed VM (e.g. `k8s.text-to-sql`) is safe while
stopped -- only **running** UTM VMs occupy a vmnet-shared session and
trigger the split.

<a id="42885ada-000d"></a>

## `pmset` guards keep UTM visible across multi-hour runs

Even with `sleep=0`, macOS can blank the display or suspend UTM via
Power Nap (dark wake for Mail/Backup), `standby` (deep sleep),
`autopoweroff` (power-off after N hours of sleep), or
`hibernatemode` (RAM-to-disk). Any of these during a multi-hour cycle
hides the UTM window from CoreGraphics enumeration; the symptom is
`"UTM window for '<vm>' not found. CG: not_found, bounds: not_found"`.

`Set-MacHostConditionSet` therefore asserts an extended set of `pmset`
keys (Test.HostCondition.Mac.psm1, `$pmsetGuards`):

| Key | Want | Why |
|-----|------|-----|
| `disablesleep` | 1 | Closing a MacBook's lid suspends the host, and every guest running on it, unless this is 1. Also belt-and-suspenders against another subsystem re-enabling idle-sleep on battery. `-a` covers AC + battery + UPS. |
| `powernap` | 0 | Stops dark-wake Mail/Backup cycles. |
| `standby`, `standbydelay*`, `autopoweroff`, `hibernatemode` | 0 | Stops deep sleep / RAM-to-disk transitions that hide UTM. |
| `ttyskeepawake` | 1 | Active tty (SSH, screen capture) keeps the system awake. |
| `tcpkeepalive` | 1 | Sockets stay responsive across idle. |
| `proximitywake` | 0 | Apple-Watch proximity wake can flip lock state. |

Every guard is treated as `OptionalKey` because macOS evolves these
names across major versions (Sonoma split `standbydelay` into
`standbydelaylow`/`standbydelayhigh`; later releases rename or remove
more). The host setup step (`Set-MacHostConditionSet`, run by
`framework/host/macos.utm/Enable-TestAutomation.ps1`) applies them all using the
legacy names, which `pmset` accepts as compatibility aliases. The install
script does not apply `pmset` settings; it only primes the sudo cache
for that step. The precheck reads `pmset -g custom` (no sudo) and invokes
`sudo pmset` only if a key is present AND has the wrong value, so correct
values cost no sudo prompt; a missing key is treated as "macOS no longer
surfaces it under that name", not as a verification failure.

`disablesleep` is the one key exempt from that rule (`AlwaysApply` in
`Get-MacPmsetGuardList`). macOS does not list it in `pmset -g custom`
until it has been written at least once, so on a Mac that never had it
set -- precisely the host that needs it -- absence would read as "already
1" and `sudo pmset -a disablesleep 1` would never run. Closing the lid
then suspends the host mid-cycle. `Set-MacHostConditionSet` therefore
writes it unconditionally. `Assert-ScreenLock` still skips it when
absent: a Mac with no lid never surfaces the key, and failing the gate
on a setting that host cannot have would block a working desktop test
host. A laptop that drifts back to 0 does list the key, so the gate
still catches it.

<a id="42885ada-000e"></a>

## Service VMs come back `suspended` after UTM is quit

Symptom: `yuruna-caching-proxy-service` and `yuruna-stash-service` show
`suspended` in the UTM library (`utmctl status` agrees), and every guest
that consumes them fails -- package installs time out against the proxy,
the build cannot upload to the stash. Nothing resumes them until someone
presses play.

Root cause: **quitting UTM saves the state of every VM still running.**
UTM's termination handler returns `NSTerminateLater`, writes each running
VM's RAM to disk, and only then lets the app exit. What was `started`
before the quit is `suspended` after it. In the unified log the sequence
shows as a `Handling Quit AppleEvent` /
`applicationShouldTerminate: NSTerminateLater` pair followed seconds
later by `replyToApplicationShouldTerminate:YES` -- the gap is the state
being written.

Two things quit UTM, and each has its own guard:

1. **Closing the last window.** UTM's default is to terminate with it.
   `Set-MacHostConditionSet` writes
   `com.utmapp.UTM KeepRunningAfterLastWindowClosed = YES` so the app
   stays resident instead, and `Assert-HostConditionSet` fails a host
   where it drifts back off. UTM reads the key at launch, so a UTM
   already running keeps its old behavior until it is next started.
2. **The framework quitting it on purpose.** `Rename-YurunaVM` has to take UTM
   down to edit its Registry plist (`utmctl` has no rename verb), and
   `install/macos.utm.sh` has to take it down to upgrade the cask. The
   rename path captures the running service VMs first and calls
   `Resume-YurunaServiceVM` after the relaunch on every path out; the
   installer refuses to quit while any service VM is running
   (`is_service_vm_running`, which also reports running when `utmctl`
   cannot be reached -- Apple Events are denied over SSH, and reading that as
   "nothing is running" would quit on exactly the unattended hosts that
   can least afford it).

Side effect: QEMU writes the saved state into the first qcow2 on its
command line, which for these bundles is `Data/efi_vars.fd` -- a 64 MiB
UEFI variable store. Each suspend inflates it by roughly the VM's RAM,
and resuming deletes the snapshot without shrinking the file, so a
bundle suspended a few times carries gigabytes of dead space:

```
qemu-img info -U ~/.yuruna/guest.nosync/<vm>.utm/Data/efi_vars.fd
# virtual size: 64 MiB   disk size: 7.55 GiB   <- leaked suspend state
```

Reclaim it with the VM stopped (never while it runs -- QEMU holds a write
lock, and `qemu-img info -U` bypasses that lock for *reading* only):

```
qemu-img convert -O qcow2 efi_vars.fd efi_vars.fd.new && mv efi_vars.fd.new efi_vars.fd
```

<a id="42885ada-000f"></a>

## A service VM answers, but the dashboard links to a dead address

Symptom: the stash service is up and reachable at its real address, the
Extension hosts row is present, and the deep-link off it goes nowhere.
`runtime/stash-service.json` and `runtime/host.registration.json` disagree
about `stashBaseUrl` / `extensionTargets`.

Root cause is the lease store. macOS files every DHCP lease under the name
the guest sent and never prunes, and a rebuilt guest presents a fresh client
identity -- systemd derives its DHCP DUID from a machine-id the rebuild
regenerates -- so it gets a **new** address instead of its predecessor's.
One name therefore accumulates one block per incarnation:

```
grep -c 'name=yuruna-stash-service' /var/db/dhcpd_leases     # 3, on a host rebuilt twice
```

`Get-VMIP` falls back to that file keyed on the guest name, and
`Select-DhcpLeaseIPAddress` picks the largest `lease=` expiry among the
matches. That is right once the live guest has taken its lease, and wrong for
the seconds before it does -- the only blocks bearing the name then belong to
guests that no longer exist, so the address handed back parses, sits on-link,
and is dead.

Two things follow, and both are guarded:

- **Advertising it.** Stash startup probes `/healthz` at the address that passed
  readiness before advertising its URL in the service marker. The marker withholds
  addresses outside the pool-facing network. Shared NAT forwards port 2222 to
  the address that passed readiness. A later marker refresh reads the
  hypervisor's address and checks `/healthz` within its probe budget. If that
  refresh publishes a new address it could not confirm, it warns that the
  address is unconfirmed.
- **The duplication itself.** `framework/host/macos.utm/Remove-StaleDhcpLease.ps1`
  collapses each name down to its live block. It keeps the largest-expiry block
  of every name, every name carrying only one block, and any block whose
  address still answers ARP or ping -- so it is safe to run with guests up.
  `-WhatIf` reports without changing anything; a timestamped backup is written
  first, and a lease file that the DHCP server rewrote mid-run is left alone.

`extensionTargets` in `host.registration.json` is a snapshot taken when the
registration was last written, and the runner writes it *before* it refreshes
the marker (the refresh needs `Get-VMIP`, wired later in startup). A corrected
address therefore reaches the dashboard on the next cycle, not the current one.

<a id="42885ada-0010"></a>

## macOS guest install: embedded Swift VZMacOSInstaller helper

`framework/host/macos.utm/guest.macos.26/New-GuestVM.ps1` uses an embedded Swift
function to restore a macOS 26 guest. The function loads the IPSW with
`VZMacOSRestoreImage.load(from:)`. It selects `mostFeaturefulSupportedConfiguration`
because VZ rejects a hardware model that the host cannot use. The function compares
the requested CPU count and memory with `minimumSupportedCPUCount` and
`minimumSupportedMemorySize`.

It makes a new `VZMacMachineIdentifier`, `VZMacAuxiliaryStorage` at `aux.img` and a
sparse raw disk at `disk.img`. It builds a minimal `VZVirtualMachineConfiguration`.
UTM configures graphics and networking at runtime from the generated `config.plist`.

`VZMacOSInstaller` restores the IPSW and reports progress on stderr. The function
returns `MAC_PLATFORM<TAB>{hardwareModel-base64}<TAB>{machineId-base64}` for
PowerShell to write to the UTM plist. The statement `defer { sema.signal() }`
releases the wait on each exit path. Without this signal, an error in the
installation handler can cause an indefinite wait.

The restore itself cannot wait the same way. The helper creates its
`VZVirtualMachine` without an explicit queue, so the VM is bound to the main
dispatch queue, and `VZMacOSInstaller` delivers both its progress KVO updates
and its completion handler on that queue. Blocking the main thread there, as
the IPSW load's semaphore wait does, would stall the queue and deadlock the
install before it writes a single byte: the completion handler could never
run. The helper hands the thread to `dispatchMain()` instead, which never
returns, and the completion handler exits the process with the result.

<a id="42885ada-0011"></a>

## `utmctl list` answers but every `start`, `stop` and `delete` times out

Symptom: a cycle's `initialize-lab` (or any VM start) fails an hour in with
`Error from event: The operation couldn't be completed. (OSStatus error
-1712.)` repeated for every start attempt, sometimes after a single
`-609`, while `utmctl status` and `utmctl list` keep answering throughout.
The next cycle's teardown then prints `utmctl stop '<vm>' did not return
within 120s` for VMs that are already stopped, and `delete` leaves them
listed. The VMs are untouched; the failure is in UTM.app itself.

Root cause: **UTM.app's lifecycle handlers stopped completing while its
enumeration still answers.** `-1712` is the Apple Event timeout -- utmctl
sent the request and UTM never replied -- and `-609` (connection invalid)
is the transport reporting that the UTM process it was talking to went
away mid-request, which is what a crash and relaunch looks like from
utmctl. Only restarting UTM.app repairs it; no retry and no rebuild
reaches the fault.

What the framework does about it:

- The driver's start retry stops after two consecutive control-channel
  timeouts and returns `kind = apple-event`, `controlHung = $true` in the
  Start-YurunaVM record, with a message that names the restart. A project that
  reads the record (AmisAd's `Start-AmisAdEdge` does) skips its remaining
  edges instead of spending three more timeouts on each.
- `Invoke-VirtualizationProbe -LifecycleProbe` sends one `utmctl stop`
  to a VM its own listing shows stopped -- a no-op on a healthy UTM that
  returns at once -- and reports a corroborated `Unresponsive/timeout` when
  that verb hangs. The runner runs it at cycle start and fails the cycle in
  seconds as `hypervisor_unresponsive` instead of an hour later as
  `unknown`.
- `Save-UtmControlSnapshot` writes `utm-control-snapshot.<trigger>.json`,
  `utm-log-show.<trigger>.txt` and any recent crash reports into the cycle
  folder: the UTM and QEMUHelper pids with their start times (a pid or
  start time that differs from the cycle's start is a relaunch), the raw
  listing, and the unified-log lines for `UTM`, `QEMUHelper` and `utmctl`
  over the last half hour.

What to do: quit UTM.app from the desktop session (or run
`operate/lab/Invoke-HostRepair.ps1`), confirm `utmctl stop` on a stopped VM
returns immediately, then resume the runner. Read the snapshot before
restarting if the cause matters: the process census tells a crash from a
wedge, and the log excerpt names what preceded it.

A responsive UTM control channel can still have a guest whose display stops
updating and whose emulator stays busy. Ubuntu startup login waits now use
the portable [cold restart policy](test-sequences.md#retry). Each failed
attempt preserves its frames and `vm-diagnostics.json` before recovery,
including the independent direct-VNC and VM-specific CPU observations when
available. UTM control snapshots also retain recent unified logs and crash
reports. Automatic snapshots skip an additional screenshot so a stuck native
capture cannot hold up recovery; the failed wait's existing frames are still
saved. The manual command below retains its normal screenshot attempt.
These observations distinguish a capture failure from unchanged
guest output without claiming which kernel or hypervisor component failed.

Ubuntu guests built from the UTM templates also carry two loopback-only TCP
serial devices that never wait for a client. The guest's PL011 UART listens
on the VM's VNC port plus 1000 (6910..6989) and QEMU's human monitor (HMP) on
the VNC port plus 2000 (7910..7989); both move with the display when a start
reassigns it, and `Get-UtmConsolePortFromBundle` reads them from the bundle.
`Start-YurunaVM` arms a reader before UTM powers the VM on, because QEMU drops what
the guest writes while no client is attached. The reader appends to
`serial-console.log` in the VM's folder of the cycle log (`<cycle>/<vm>/`),
reconnects across restarts and keeps its own account in
`serial-console.reader.json`. At 4 MiB the log rolls over to
`serial-console.1.log`, so the folder keeps the newest 4 to 8 MiB. The log
stays after a cycle that passes, so a guest that wedged and then recovered
through a cold restart still shows what it printed first. When a guest
fails, its two segments are joined, oldest first, into one
`serial-console.log` of at most 8 MiB, because the runner reads that one
file for the kernel's reports, as it does on Hyper-V. A failed guest also
gets `serial-console.info.txt`, the reader's account at that moment with how
many bytes came from the rolled segment and when the newest byte arrived, and,
when the log holds kernel reports the runner recognizes,
`serial-console.kernel.json`.

Stopping the reader is bounded. The stop makes its request without waiting on
it, gives the reader 5 s, and then kills the process the job named as its first
output, as [the Hyper-V reader's stop](host-source-rationale.md#42f52e37-001e)
does. The reader polls and never parks in a read, so it normally honors the
request at once; the kill is for a request PowerShell dropped, which would
otherwise leave `Stop-Job` waiting two minutes on a teardown or a failure's
save. A killed reader's job stays listed for about a minute, and arming the VM
again in that minute starts a new reader beside it.

The log is the raw byte stream: firmware and GRUB output with their terminal
escapes, then the kernel's console. No `console=` argument is added. With
none on the command line the arm64 kernel takes the ACPI SPCR UART, which is
this PL011, as its console, so it already logs there while getty and the
installer keep drawing on the framebuffer the OCR reads. The kernel prints
only messages at or above its console log level: the installer's
`dmesg -n 1` early-command limits the rest of the install to emergency
messages (soft lockups, oopses, panics), and the installed system's
`loglevel=3` adds alert and critical ones. The installed system's
`yuruna-serial-journal.service` also copies what its services and systemd log to this UART (see
[Ubuntu installs end with a power-off and a cold start](#42885ada-0014)),
but never the kernel's own records, so RCU stalls and hung tasks stay in
the journal.

When a startup wait ends with the guest wedged, the control snapshot taken
before the cold restart also asks the monitor for `info status`, `info cpus`
and `info registers -a`, into `qemu-monitor.<trigger>.txt` beside the
snapshot, and copies the newest 256 KiB of the serial log, across a
rollover and byte for byte, into `serial-console.<trigger>.log`. The
snapshot's `qemuMonitor` and `serialConsole` fields record each outcome, the
time each command took, and `logBytes`, where the restart begins in the live
log. In the log a failure saves, the restart begins `previousLogBytes` plus
`logBytes` bytes in, unless the log rolled over again in between. Every step
is bounded: a monitor that does not answer costs seconds and is recorded as
`no-prompt`, `no-answer` or `partial`. The `PC=` values of
`info registers -a` say where each virtual CPU was executing, and the thread
ids of `info cpus` match the QEMU threads in a host `sample` or spindump.

To attach by hand, run `nc 127.0.0.1 <port>`. Each port serves one client at
a time: while the runner's reader holds the serial console a second client
waits until the reader lets go, and the monitor is free except during a
snapshot.

The monitor asks for no password, and it exposes more than the loopback VNC
display, which reaches only the guest's screen and keyboard. Any account on
the host can connect to it and act on the host as the account that runs UTM,
within whatever sandbox UTM gives its QEMU process: `migrate "exec:<command>"`
starts a host process, and `pmemsave` and `dump-guest-memory` write the
guest's memory to host files, including any secret the guest holds, such as
the GitHub token the seed installs when one is configured. It can also stop,
reset or quit the VM. On a host where other accounts can log in, treat each
of them as able to run commands as the account that runs UTM while these
guests run.

Before a manual restart, copy the guest's `failed_step*-attempt*` folders and
`last_failure.json` from its cycle log directory. If no attempt snapshot was
saved, run this in PowerShell from the repository root, using the exact VM
name from that failure record and a new evidence directory:

```powershell
Import-Module ./framework/host/macos.utm/modules/Yuruna.Host.psm1 -DisableNameChecking
Save-UtmControlSnapshot -VMName 'test-guest.ubuntu.server.26-01' `
    -OutputDirectory /tmp/yuruna-startup-evidence -Trigger operator -Confirm:$false
```

Inspect the VM console before choosing recovery. An installer still running
may need a rebuild from its installer media; an installed guest that cannot
reach login may recover through a cold VM restart. Restart UTM.app itself
only for a corroborated control-channel problem, since that affects the
other VMs it hosts. Keep the saved evidence if restarting recovers the guest:
successful recovery alone does not identify the underlying cause.

<a id="42885ada-0014"></a>

## Ubuntu installs end with a power-off and a cold start

Subiquity ends an install with a reboot by default, a warm reset inside the
same QEMU process. Under UTM the installed system's first boot after that
reset can wedge: one virtual CPU waits in `csd_lock_wait` for an idle one
that QEMU never wakes, and the display never activates. A new QEMU process
booting the same disk does not wedge, which is why the login wait's cold
restart recovered such a guest, though only after minutes of a dead
console.

The UTM overlay therefore sets `shutdown: poweroff`, and the runner starts
the installed system cold. The Ubuntu UTM templates boot the disk before the
ISO, so that start runs the installed system. The KVM and Hyper-V seeds keep the
installer's reboot: their overlays carry the `SHUTDOWN` section empty.

The GUI sequences for UTM are
`framework/runner/sequences/start.guest.ubuntu.server.24.macos.utm.yml` and
`framework/runner/sequences/start.guest.ubuntu.server.26.macos.utm.yml`. Each is the
generic file of its release with two steps after the autoinstall answer: a
`startVM` with `installPowerOff: true`, which waits up to 2400 seconds for
the VM to report stopped, saving a console frame every 30 seconds, and then
starts it, and a 15-second settle. The installed-login wait and its bounded
cold restart follow unchanged, as a safety net. A parity case in
`framework/runner/modules/Test.SourceConsistency.Tests.ps1` fails when a generic file
changes and its UTM copy does not.

For SSH on UTM, the runner selects the sequence for the Ubuntu Server version.
It uses `framework/runner/sequences/start.guest.ubuntu.server.24.ssh.macos.utm.yml` or
`framework/runner/sequences/start.guest.ubuntu.server.26.ssh.macos.utm.yml`.
If the installer stopped the VM, the runner does not send the second
autoinstall confirmation. The same `startVM` step starts the installed system.
The runner waits 15 seconds before the first SSH connection.

On Ubuntu Server 24.04, the GUI and SSH sequences use `sudo reboot now` after
the update. If the VM does not show the login prompt, the GUI sequence can
do a cold restart.

The costs: every UTM Ubuntu cycle pays one cold start, on hosts that never
wedged too. The power-off wait reads the installer's failure text from the
frames it saves, so an installer that caught its own error ends the wait within
one frame interval and fails as `pattern_matched_failure`, as it does on the
other hosts, with its logs on the host service through the seed's
[error-commands upload](vmconfig.md#429f3d06-002f). An installer that hangs
without printing that text keeps the VM running until the 2400-second limit.
The step then fails as `provisioning_failure`, with the console frames of the
wait, the last frame's OCR text and the observed VM state on the failure
record. The guest is not recorded as silent: an installer still drawing its own
screen has not stopped answering.

To confirm that a cycle took this path, look for `reboot: Power down` at the
end of the install in `serial-console.log` (the installer's reboot prints
`reboot: Restarting system` instead), a `startVM` step that lasted about as
long as the install, and no retry at "Wait for installed login prompt". A VM
built by hand with `New-GuestVM.ps1` ends its install powered off as well: start
it again in UTM to reach the login prompt.

The installed system also copies its journal to the PL011 UART the runner's
serial reader logs. A late command installs `yuruna-serial-journal.service`,
the service the Hyper-V overlay installs for its COM1, writing to
`/dev/ttyAMA0`. journald itself keeps the base seed's `ForwardToConsole=no`:
its console writes are inline, so a UART that stopped draining would block
journald and then every `sudo` and `sshd` logging to it. The copy starts with
the installed system's first boot, at every priority, and covers what services
and systemd log, not the kernel's own records. The kernel command line keeps no
`console=` argument: the PL011 that SPCR names stays the kernel's console,
so kernel and systemd console output stays off the framebuffer the OCR
reads, where getty and the installer draw. Forwarded lines make the serial
log roll over sooner, and the runner skips them when it reads the log for
kernel reports.

<a id="42885ada-0013"></a>

## Why the UTM dialog watchdog is narrowly scoped

The launch watchdog in `framework/host/macos.utm/modules/Yuruna.Host.psm1` clicks a
small allowlist of affirmative button titles on UTM sheets. It cannot inspect
the meaning of a sheet, so every accepted label must mean "continue the
requested operation" wherever UTM uses it. `Close` is intentionally excluded:
although it is a localized UTM button title, a synthetic click correlated with
QEMU teardown and saved-state growth in `efi_vars.fd`, leaving the bring-up
loop waiting on a VM that was no longer executing. The exact sheet was not
captured, so that observation is a safety bound rather than a claimed causal
mechanism.

The remaining list is still not intrinsically safe. In particular, `OK` is
required by the custom-QEMU-arguments warning but is also affirmative on a
generic confirmation sheet. The real protection is therefore the watchdog's
lifetime: callers arm it only around the launch operation that can raise the
known modal and stop it immediately afterward. `Okay` and `Open` do not match
current UTM-localized titles; they cover macOS-supplied sheets attached to a
UTM window without broadening the list to cancellation or destructive labels.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
