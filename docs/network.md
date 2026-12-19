<a id="4220a755-0001"></a>

# Yuruna network workarounds

This file collects rationale for network-related workarounds in guest
scripts and the host harness, keeping source comments short and the
workarounds discoverable from one place.

Source files reference an entry with a single line of the form:

```
# --- REGION: https://yuruna.link/4220a755-0003
```

The heading ID resolves to a `### Defining <topic>` heading in this file and
stays stable when the heading is reworded or translated.

This file is the network-specific sibling of [Glossary](definition.md),
[Yuruna memory](memory.md) (historical / incident rationale), and
[VM configuration](vmconfig.md). The same `# --- REGION:`
convention is used in all four.

---

<a id="4220a755-0002"></a>

## Package-manager and curl retries

<a id="4220a755-0003"></a>

### Defining yuruna retry lib

Guest provisioning scripts call `apt-get` (Ubuntu) and `dnf` (Amazon
Linux 2023) to install workload dependencies, plus `curl` to fetch
release tags, install scripts, GPG keys, and binaries from GitHub /
filippo.io / dot.net / etc. All of these reach external mirrors and
CDNs that occasionally fail on transients that recover within seconds.
Without a wrapper, a single flaky lookup aborts the whole script via
`set -e` and the cycle wastes its remaining budget.

**Motivating failure modes.** Two examples:

1. A remote macOS UTM host (dnf transient DNS):

   ```
   Error: Error downloading packages:
     Curl error (6): Could not resolve hostname for
     https://cdn.amazonlinux.com/al2023/core/mirrors/.../mirror.list
     [Could not resolve host: cdn.amazonlinux.com]
   ```

2. A remote Windows Hyper-V host (GitHub edge 502):

   ```
   curl: (22) The requested URL returned error: 502
   ```

   from `curl -fsSLI https://github.com/PowerShell/PowerShell/releases/latest`.

In both cases adjacent cycles passed with the same code on the same
host. The flap lasted less than the package manager's own in-process
retry window (librepo) or curl's default no-retry behavior, so the
script failed even though the network was healthy seconds later.

The same pattern applies to apt: transient mirror flakes, DNS bounces
on first-boot DHCP, `Hash Sum mismatch` from a half-refreshed mirror
(transient, handled by `apt_retry`). A mismatch the caching proxy keeps
serving is not transient; `apt_retry` purges it (see
[Healing an apt index the caching proxy holds out of step](#4220a755-005e)).

**Library.** All five retry wrappers live in
[framework/automation/yuruna-retry.sh](../framework/automation/yuruna-retry.sh) -- single
source of truth. cloud-init's `write_files:` deploys it
(base64-encoded) to every supported guest at install time, landing at
`/usr/local/lib/yuruna/yuruna-retry.sh` before any provisioning
script runs. Guest scripts source it after their arch-detection block:

```
# --- REGION: https://yuruna.link/4220a755-0003
. /usr/local/lib/yuruna/yuruna-retry.sh
```

The library provides five retry wrappers:

| Function | Wraps | Notes |
|---|---|---|
| `apt_retry`  | `apt-get ...` | Ubuntu 24/26 guests |
| `dnf_retry`  | `dnf ...`     | Amazon Linux 2023 guests |
| `curl_retry` | `curl ...`    | Any caller; prepends `--retry 3 --retry-connrefused --retry-delay 5` so curl handles transient HTTP 5xx + connection-refused in-process before the outer attempt loop fires. Deliberately NOT `--retry-all-errors`: that would also retry 4xx (auth failures, 404s), which are non-transient and only waste attempts. |
| `wget_try`   | `wget ...`    | wget analog of `curl_retry`: prepends `--tries=3 --waitretry=5 --retry-connrefused` for in-process transient handling and shares the transient/permanent gate below. |
| `pwsh_retry` | `sudo pwsh ...` | Reads the body from stdin (here-doc), writes a temporary `.ps1`, and invokes `sudo pwsh -NoProfile -File <script>`. This preserves multi-line execution and the script's exit code; `-Command -` can skip incomplete constructs and report success. All pwsh streams append to a caller-supplied log under `/var/log/yuruna/` with a UTC-stamped per-attempt header. The log is the failure-collector handoff -- see [`Defining Get-SystemDiagnostic`](definition.md#defining-get-systemdiagnostic), GUEST PROVISIONING section. The body must `throw` / `exit 1` on failure. A script file avoids command-line length limits (32 K on Windows `CreateProcess`, `ARG_MAX` on Linux) and argument quoting pitfalls. |

The wrappers and every helper they call must be exported together. The
fetch-and-execute launcher sources the library, then runs the payload in a
child Bash process. That child inherits exported functions only; checking that
`_yuruna_retry` exists does not prove its configuration, recording, or CA-repair
helpers are present. Validate this contract from a fresh child shell, including
a failed attempt and the resulting retry or final exit code.

**Outer-loop behavior** (all five wrappers share `_yuruna_retry`):

1. Runs up to **5 attempts** (override via `YURUNA_RETRY_MAX_ATTEMPTS`),
   except a GitHub release fetch, which retries through a window (item 8).
2. Sleeps with **exponential backoff + equal jitter**: a random point
   in `[delay/2, delay]` rather than exactly `delay` (base 10 s, 20 s,
   40 s, 80 s; override via `YURUNA_RETRY_DELAY_SECONDS`), so parallel
   guests that failed in lockstep -- a shared caching proxy blip, a
   mirror 429 burst -- don't all wake at the same instant and re-form
   the thundering herd that caused the failure. The jitter
   never exceeds the base delay, so the ~2.5-min worst-case total is
   unchanged.
3. Streams the wrapped command's stdout/stderr normally so the log
   shows what the wrapped tool is doing.
4. Prints `!! <name>: attempt N/5 failed (rc=...)` banners between
   attempts so the log makes the retry visible.
5. Returns the real exit code after the final attempt; `set -e` then
   aborts the script with a diagnosable failure.
6. **Transient/permanent gate** (`curl_retry` + `wget_try`): stops the
   ladder immediately on a deterministic **HTTP 404** (or other 4xx bar
   429) or a malformed URL, instead of burning all 5 attempts on
   something that cannot succeed. curl (exit 22) and wget (exit 8) both
   collapse every HTTP error to one exit code, so on that code the gate
   re-probes the status (a bounded, output-discarding GET through the
   same proxy env) to tell a permanent 4xx from a retryable one; `429`,
   `5xx`, timeouts, and network errors still retry. Certificate-verification
   failures (curl `60`, wget `5`) retry only if the proxy CA repair succeeds;
   an unchanged or still-untrusted anchor stops the ladder. Other ambiguous
   failures retry. `YURUNA_RETRY_NO_TRANSIENT_GATE=1` restores
   retry-everything; `apt_retry`/`dnf_retry` keep retry-everything (they
   funnel every failure into one generic exit code, so a package-not-
   found gate would need stderr classification -- not implemented).
   `apt_retry` reads the stderr of `apt-get update` only to heal an index
   that disagrees with its `InRelease`, never to stop the ladder.
7. **Structured attempt record.** Each failed attempt emits a
   machine-readable `YURUNA_RETRY {...}` line to stderr (`stack`, `label`,
   `attempt`, `maxAttempts`, `rc`, `permanent`, `elapsedSeconds` since the
   call's first attempt, `windowSeconds` for a windowed retry, and for
   `curl_retry` / `wget_try` the `url` without its query, fragment or
   userinfo and the re-probed `httpStatus`), and a retry that gives up adds
   one outcome record. The host publishes these as `retry_attempt` /
   `retry_exhausted` NDJSON events on the cycle stream with `origin`
   `guest`. The SSH verbs publish them from the command's output. The
   console `fetchAndExecute` verb's output reaches the host only through
   the wrapper's execution log: a passing step's records are published
   when its evidence capture reads that log (a step that ran at least 60
   seconds and is not `sensitive`), and a failed step's when the runner's
   failure path reads that step's own log. No records are published for
   any other passing console step, or for an attempt that failed inside a
   sequence `retry` that later passed (see
   [retry telemetry](failure-schema.md#42820e91-0011)). The sequence `retry`
   verb, and `Yuruna.Retry` in a process with a cycle stream, emit the same
   events directly (`Yuruna.Retry` adds `retry_recovered` when a retried
   attempt is accepted as the completion of an earlier one); in a guest
   payload `Yuruna.Retry` prints its records as these markers. See
   [Failure records and remediation](failure-schema.md).
8. **GitHub release window** (`curl_retry` + `wget_try`). A fetch from
   `github.com/<owner>/<repo>/releases/download/...` or the
   `releases/latest` redirect retries through a **30-minute window**
   with each backoff capped at **two minutes**, instead of five attempts
   over about four minutes. GitHub's release endpoints have answered
   `504` for most of half an hour at a time while the rest of github.com
   answered, and every guest that fetched a release in those minutes
   failed its cycle; the window lets the cycle wait the outage out, and
   the cap brings the next attempt within two minutes of GitHub
   recovering. No attempt starts after the window closes, and the last
   sleep is shortened to end as it does. The attempt count becomes a
   backstop, sized so the window binds first, and a run the window ends
   records the attempts it made as its `maxAttempts`, so "exhausted N
   attempts" stays true. A `404` still stops at once (item 6).
   `YURUNA_RETRY_WINDOW_SECONDS` and `YURUNA_RETRY_MAX_DELAY_SECONDS`, when
   set, replace the window and the cap; `YURUNA_RETRY_MAX_ATTEMPTS` still
   bounds the attempts. On the host, `tofu init` retries through the same
   window (see
   [Shared transient-failure retry policy](architecture.md#42e568c8-000c)).
   The steps that run these fetches have budgets that hold a full window
   on top of their slowest normal run: the update script steps take
   3600 s.

**wget exit codes.** `_yuruna_classify_wget` mirrors the curl classifier:

| Exit code | Meaning | Handling |
|---|---|---|
| `2`, `6` | Command-line/parse error; authentication failure | Permanent; stop |
| `3`, `4`, `7` | File I/O; network; protocol error | Retry |
| `5` | SSL verification failure | Repair the proxy CA, like curl `60`; retry only after successful repair |
| `8` | Server error response | Re-probe the HTTP status, like curl `22` |
| `1` or unclassified | Generic or unknown failure | Retry |

For `curl_retry`, curl's own `--retry 3 --retry-connrefused` fires
first (sub-30 s for transient 5xx + ECONNREFUSED). Combined budget:
5 outer x (1 initial + 3 retries) = up to 20 transfer attempts -- still bounded, sized for
a one-shot provisioning script under `set -euo pipefail`. curl's inner
`--retry` retries HTTP 408/429 but not other 4xx, and the transient gate
(item 6) stops on deterministic 4xx, so a deterministic 404 costs one attempt, not the full
~2.5-min ladder.

**Call signature.** Generic -- the wrapper takes the full command,
including the caller's `sudo` and any options:

```
apt_retry sudo apt-get update -y
apt_retry sudo apt-get install -y postgresql-18 postgresql-contrib-18

dnf_retry sudo dnf -y install libicu tar gzip
dnf_retry sudo dnf update -y

curl_retry -fsSL "https://example.com/release.tar.gz" -o /tmp/release.tar.gz
PS_TAG=$(curl_retry -fsSLI -o /dev/null -w '%{url_effective}' \
  "https://github.com/PowerShell/PowerShell/releases/latest")

pwsh_retry /var/log/yuruna/pwsh-yaml-install.log <<'PSEOF'
$ErrorActionPreference = 'Stop'
Install-Module -Name powershell-yaml -Scope AllUsers -Force -Verbose 4>&1
Import-Module powershell-yaml
$null = ConvertFrom-Yaml 'k: v'
PSEOF
```

`apt_retry` / `dnf_retry` / `curl_retry` share the same body and
exist only so the failure banner names the wrapped tool explicitly.
macOS guests use `softwareupdate` (Apple's CDN already retries
internally) and need no apt/dnf equivalent; `curl_retry` is
independent of OS and works anywhere the library is sourced.
`pwsh_retry` is the side-channel-logged variant for `sudo pwsh`
actions -- see [`Why ubuntu/AL2023 guest update scripts wrap
Install-Module powershell-yaml with pwsh_retry?`](memory.md#why-ubuntu--al2023-guest-update-scripts-wrap-install-module-powershell-yaml-with-pwsh_retry).

`--retry-connrefused` is supported on every shipped guest OS
(present since curl 7.52, December 2016). Ubuntu 24/26, Amazon
Linux 2023, and macOS 26 all ship newer.

<a id="4220a755-0004"></a>

### Why the stall bound hoists timeout inside sudo and stays foreground

`_yuruna_retry` supports a per-attempt wall-clock bound
(`YURUNA_RETRY_STALL_TIMEOUT_SECONDS`, whole seconds; `0` = unbounded): an
HTTP transfer that stalls after response headers -- or trickles too
slowly to trip the client's own connect/read-gap timeout -- otherwise
hangs the attempt forever, and the retry loop never gets to retry on
a fresh connection (the stalled-transfer trap class: apt InRelease
fetches wedging mid-body behind a caching proxy). A malformed value
fails LOUD and unbounded, not silently unbounded -- silence would leave
the operator believing a bound is active.

The bound mode is invariant across attempts: none | direct | sudo.
`timeout(1)` can only exec real commands, so the generic wrapper leaves
shell-function attempts unbounded. `pwsh_retry`'s helper separately bounds
its inner `pwsh` process with `YURUNA_PWSH_STALL_TIMEOUT_SECONDS` (default
600 seconds; `0` disables it), using the same foreground and sudo-hoist
rules. When the command is a
plain `sudo <tool> ...`, the bound is hoisted INSIDE sudo so the
expiry TERM -- and the unrelayable KILL backstop -- land on the
privileged tool itself; signaling sudo from outside can reap sudo
while the root child survives, still holding e.g. the dpkg lock,
which would wedge every retry. The hoist is skipped when the word
after sudo is an option (it would be misread as an option of
timeout).

`--foreground` is load-bearing: without it timeout `setpgid()`s the
command into its own process group, which on a console/pty (these
scripts run on the guest console, and sudo's `use_pty` adds a pty of
its own) makes the command a BACKGROUND group of that terminal. The
first tty read or `tcsetattr` in a maintainer-script/hook then stops
the whole run with SIGTTIN/SIGTTOU -- it freezes silently until the
expiry TERM+CONT wakes it to die, converting a healthy apt run into a
phantom 600 s "stall" (the background-pgrp tty-stop trap class). With
`--foreground` the command keeps the inherited foreground group; the
tradeoff -- expiry signals only the direct child, not a group -- is
what the sudo-hoist already assumes.

<a id="4220a755-0005"></a>

### Why apt and dnf attempts run unbounded by default

Package-manager attempts run UNBOUNDED by default (opt in via
`YURUNA_APT_STALL_TIMEOUT_SECONDS` / `YURUNA_DNF_STALL_TIMEOUT_SECONDS`, seconds). A
wall-clock bound here is attractive -- a wedged mirror/proxy transfer
otherwise consumes the whole step budget as one silent hang -- but
wrapping apt in `timeout(1)` is the wrapped-apt teardown-hang trap
class: with the wrapper as apt's parent, every apt run that performs
REAL dpkg work (upgrade with triggers, removal, install) has been
observed to block silently at end-of-transaction AFTER dpkg fully
commits (~0 CPU, no sockets, dpkg gone, locks held) until the bound
kills it, while a control guest running the identical transaction
unwrapped completes in seconds, every time. Until that interaction is
root-caused (suspects: apt's dpkg-pty EOF drain or its hook-child
wait under a `timeout(1)` parent), the safe default is the plain
unwrapped invocation; the mirror-stall exposure is instead bounded at
the transfer layer (curl/wget/git low-speed aborts, apt's own
`Acquire::http::Timeout`, and the caching proxy's `read_timeout`).

<a id="4220a755-0006"></a>

### Bounding apt-get update without bounding dpkg

`apt-get update` is the one package-manager call the guest update scripts DO
bound, and the reason is the same one that keeps every other call unbounded: it
fetches indexes and runs no dpkg transaction. A wall-clock kill there costs a
re-fetch rather than a half-applied package state, so the retry ladder can
absorb it and the teardown-hang trap class that rules out wrapping the
transactional calls cannot apply.

**The drop-in.** `/etc/apt/apt.conf.d/99yuruna-acquire` bounds how long apt will
sit on a single index fetch. apt's own `Acquire::http::Timeout` covers a silent
socket, not a mirror that answers and then trickles, so a degraded origin can
hold `apt-get update` open for as long as the step allows -- which is how one
stalled `InRelease` consumed an entire 30-minute step budget with the guest at
0% CPU and nothing in the log after the last `Get:` line. The drop-in makes apt
give up and hand the failure to the retry ladder while the step still has time
to report it.

It is written on every cycle rather than relied on from the autoinstall seed,
because the guest update script must not depend on the installer having applied
the seed's apt block. The `99-` prefix sorts after curtin's own drop-ins, and
none of these keys overlap the proxy drop-in curtin writes.

**The stall bound.** 300s is roughly five times a healthy full update against a
cold cache; a mirror that has not finished by then is degraded, and every
further second is taken from the steps after this one. The bound is requested
only when the sourced retry lib advertises the safe wrapper (`timeout
--foreground`, hoisted inside `sudo`); against an older baked lib the expansion
is empty and the call falls back to unbounded rather than to a wrapper with the
background-pgrp tty-stop trap in it.

**The outer cap.** The retry ladder is capped at 2 attempts for this one call
because it is not the only retry in play: `Acquire::Retries "2"` already
re-fetches each index inside a single run, so the default 5 outer attempts would
mean up to fifteen tries per index. Cost is what rules that out rather than the
redundancy -- 5 bounded attempts plus the doubling backoff is ~1575-1650s of an
1800s step, leaving nothing for `dist-upgrade` and the clones that follow, so a
persistent stall would still fail the step after spending the whole budget. Two
attempts cost ~610s and leave most of it, and a stall that outlasts both is an
outage the next cycle should retry rather than something to keep hammering here.

Both settings are handed back to their defaults immediately afterward, because
everything below that point runs real dpkg transactions.

<a id="4220a755-005e"></a>

### Healing an apt index the caching proxy holds out of step

apt checks every index it downloads against the size and hash its `InRelease`
lists. When they disagree, `apt-get update` fails with
`File has unexpected size (A != B). Mirror sync in progress?` or
`Hash Sum mismatch`, and `[IP: <address> <port>]` names the caching proxy when
the fetch went through it.

From a mirror that is a moment's race. Through the caching proxy it can last
until the cache is rebuilt: squid runs with `offline_mode on`, which serves a
stored object without asking the origin whether it changed, and a client's
`Cache-Control: no-cache` does not override it. Each index URL is frozen at its
first fetch, so a repository without `Acquire-By-Hash` -- Docker rewrites its
indexes in place several times a day -- can leave the cache holding an
`InRelease` from one publish beside one architecture's `Packages` from a later
one. Every retry then reads the same pair, and only the guests of that
architecture fail. The cache now sends that metadata to the origin (see
[Apt metadata under offline_mode](caching.md#42f6b05f-0057)),
which leaves this heal for caches built before that change.

For `apt-get update`, `apt_retry` keeps each attempt's stderr in a temporary
file and replays it at once. When it shows one of those lines and apt has a
proxy for the URL's scheme (`Acquire::http::Proxy` or `Acquire::https::Proxy`
from `apt-config`, else `http_proxy` or `https_proxy`), it:

1. prints that proxy's headers (`Age`, `Last-Modified`, `Content-Length`,
   `X-Cache`) for the failing index and for its `InRelease`, at
   `dists/<suite>/InRelease` or beside `Packages` in a flat repository, so the
   log shows how old the stored copy is;
2. sends `PURGE` for both through that proxy, which allows `PURGE` from RFC1918
   clients, so the next attempt reads a pair the origin published together.

Without a proxy for the scheme the origin itself is mid-publish, and only the
retry helps. Purging an `InRelease` also strands every other architecture's
stored index from the older publish; the first update of that architecture
fails the same way and purges its own index. The heal never stops the ladder
and writes no `YURUNA_RETRY` record. When the step still fails, the host reads
the apt line and these reports into `causeDetail.aptIndexMismatch` (see
[failure-schema.md](failure-schema.md)).

---

<a id="4220a755-0007"></a>

## Guest dependency version pins

<a id="4220a755-0008"></a>

### Defining yuruna versions pins

[framework/automation/yuruna-versions.sh](../framework/automation/yuruna-versions.sh) is the
single source of truth for the pinned upstream dependency versions the guest
provisioning scripts install. cloud-init deploys it (base64) to
`/usr/local/lib/yuruna/` alongside `yuruna-retry.sh`, and the retry library
sources it -- so every guest script that sources the retry library also sees
the pins. Guest scripts reference the exported variables and **never** the version
literals.

| Variable | Pins | Consumed by |
|---|---|---|
| `YURUNA_K8S_MINOR` | Kubernetes apt-repo minor track (`pkgs.k8s.io/core:/stable:/v<minor>/deb`) | Ubuntu `*.k8s.sh` |
| `YURUNA_OPENTOFU_VERSION`, `YURUNA_OPENTOFU_SHA256_AMD64`, `YURUNA_OPENTOFU_SHA256_ARM64` | OpenTofu release tarball `tofu_<x>_linux_<arch>.tar.gz` and its digests | Ubuntu `*.k8s.sh` |
| `YURUNA_HELM_VERSION`, `YURUNA_HELM_SHA256_AMD64`, `YURUNA_HELM_SHA256_ARM64` | Helm release tarball `helm-v<x>-linux-<arch>.tar.gz` and its digests | Ubuntu `*.k8s.sh` |
| `YURUNA_FLANNEL_VERSION`, `YURUNA_FLANNEL_MANIFEST_SHA256` | flannel release whose `Documentation/kube-flannel.yml` the guest applies, and that file's digest | Ubuntu `*.k8s.sh`; the caching proxy's image warm |
| `YURUNA_MKCERT_VERSION`, `YURUNA_MKCERT_SHA256_AMD64`, `YURUNA_MKCERT_SHA256_ARM64` | mkcert release binary `mkcert-v<x>-linux-<arch>` and its digests | Ubuntu `*.k8s.sh` |
| `YURUNA_NVM_VERSION`, `YURUNA_NVM_INSTALL_SHA256` | nvm release tag (`nvm-sh/nvm`) the Ubuntu guests fetch `install.sh` from, and that script's digest | Ubuntu `*.n8n.sh` / `*.openclaw.sh` |
| `YURUNA_DOTNET_INSTALL_COMMIT`, `YURUNA_DOTNET_INSTALL_SHA256` | `dotnet/install-scripts` commit whose `src/dotnet-install.sh` the code guests run, and that script's digest (the Windows code workload pins the same commit's `dotnet-install.ps1` inline) | Ubuntu + AL2023 `*.code.sh` |
| `YURUNA_NODE_MAJOR` | Node.js major (`nvm install <major>`; NodeSource `pub_<major>.x` repository on AL2023) | Ubuntu + AL2023 Node installs |

**Why pin at all.** Bump `YURUNA_K8S_MINOR` only across a minor your
kubeadm/kubelet/kubectl are validated on. `YURUNA_OPENTOFU_VERSION` exists so
the standalone installer never queries the rate-limited GitHub releases API for
"latest" -- an unauthenticated `api.github.com` call that starts returning 403
once many guests share one NAT egress IP, which makes the fallback
non-deterministic exactly when a pool is busiest.

**Why a digest beside each version.** The guests reach these downloads
through the caching proxy, which re-signs every HTTPS response it relays, so
TLS proves nothing about the bytes a guest receives. Every third-party
installer artifact a guest fetches and installs or executes is therefore
pinned by version **and** SHA-256, and `yuruna_verify_sha256` (in
`yuruna-retry.sh`) checks the downloaded file before anything installs or runs
it. What a verified installer downloads in turn follows the floating lines this
file chooses and is not digest-pinned: the .NET SDK from its LTS channel,
Node.js within `YURUNA_NODE_MAJOR` (nvm checks it against the release's
`SHASUMS256.txt`), npm packages, and the newest PowerShell (checked against its
release's `hashes.sha256`). A missing or malformed
pin fails the step too: a guest whose seed-baked `yuruna-versions.sh` predates
a pin has nothing to verify against and must be rebuilt. No upstream installer
script is piped to a shell: Helm, OpenTofu and mkcert install from their
release tarballs or binaries, the nvm `install.sh` runs only after it matches
its digest, and Amazon Linux reaches NodeSource through a repository file whose
signing key is checked against a pinned fingerprint (dnf then verifies every
package). Apt repository keys are pinned the same way, by fingerprint.

**What floats.** Besides what the verified installers fetch in turn (above),
these lines take the newest version their source serves at install time, and
no pin in this file governs them. The powershell-yaml module: every guest path
that installs it (the Ubuntu, Amazon Linux 2023 and macOS update scripts, the
pool control service guest, and the Windows update and k8s workloads) runs
`Install-Module` with no version. The Windows update workload's `winget
upgrade --all` and its PSWindowsUpdate module, also an unversioned
`Install-Module`. Every Windows WinGet install, which carries no `--version`:
PowerShell and Git on the update workload; Git, the Azure, AWS and Google
Cloud CLIs, Docker Desktop, kubectl, Helm, OpenTofu, Graphviz, the GitHub CLI
and mkcert on the k8s workload, where the Linux path pins Helm, OpenTofu and
mkcert by SHA-256; Git, Visual Studio Code, PowerShell and the GitHub CLI on
the code workload. The Windows code workload's Temurin JDK, resolved as the
newest LTS from the Adoptium API and downloaded as that release's latest MSI.

The flannel pin also decides which images the caching proxy warms: its warm
job reads `YURUNA_FLANNEL_VERSION` from the host's copy of this file, so the
warm set and the manifest a guest applies stay the same release.

`YURUNA_NVM_VERSION` pins the installer script URL fetched by the Ubuntu n8n
and OpenClaw guests. A moving script could change provisioning behavior between
otherwise identical guest builds. `YURUNA_NODE_MAJOR` keeps their Node.js
runtime on one tested major across Ubuntu (nvm) and Amazon Linux (NodeSource),
while allowing security and patch releases within that major. Review the
workloads and both installation paths before advancing either pin.

**File format.** Use one POSIX statement of the form `export KEY=value` on each line. Do
not put spaces or quotation marks in the value.
[framework/automation/Compare-DependencyVersion.ps1](../framework/automation/Compare-DependencyVersion.ps1)
can then read each line with a regular expression. It does not run a shell. The child
shell for the `bash << 'EOF'` heredocs in the nvm/node guest scripts gets only values from
`export`.

**To bump a dependency.** Run `Compare-DependencyVersion.ps1`; when it reports a
newer stable release upstream, edit the matching number here **and** replace
its digests, taking them from the source the comment above each digest pin
names: the release's own checksum file where upstream publishes one (Helm's
`<file>.sha256sum`, OpenTofu's GPG-signed `tofu_<x>_SHA256SUMS`), otherwise
`sha256sum` of the release asset or of the file at the new tag or commit
(flannel's manifest, mkcert, nvm's `install.sh`, the .NET installer script). A bump that leaves an old digest fails
the guest step with a `sha256 verify` mismatch rather than installing an
unverified file.

---

<a id="4220a755-0009"></a>

## Guest network diagnostics and DHCP lease release

<a id="4220a755-000a"></a>

### Defining deterministic guest MAC addresses

Every hypervisor hands a freshly-built VM a **random** MAC, and a Yuruna lab
rebuilds its guests constantly. On a bridged network that is a slow leak: each
build asks the DHCP server for a *new* lease while the old one is still held by a
guest that no longer exists. A pool serving one `/24` drains over hours until it
has nothing left, and guests then boot with **no IPv4 at all** -- `wget` fails,
the guest script exits non-zero, and cycles fail on unrelated hosts and
hypervisors at once, with no shared cause visible from any single one of them.

`Get-YurunaGuestMacAddress`
([framework/automation/Yuruna.Common.psm1](../framework/automation/Yuruna.Common.psm1))
calculates the MAC address from the identity of the host and the guest slot. All three
host platforms use `New-GuestVM.ps1` to set this address on the NIC. When the host creates
the guest again in the same slot, the DHCP server gives it the same lease.

```
42 : HH:HH : VV:VV:VV
|    |       +- SHA-256(host seed + "|" + VM name)
|    +--------- SHA-256(host seed)
+-------------- Yuruna's marker
```

* **`42`** is not decorative. `0x42` is `0100 0010`: the locally-administered bit
  (`0x02`) is set and the multicast bit (`0x01`) is clear, so it is a valid
  unicast LAA octet needing no correction -- and it is the same `42` a Yuruna
  `hostID` carries, so an operator reading a DHCP lease table can tell Yuruna's
  addresses from everything else on the LAN at a glance.
* **The host pair is constant for every guest on one host**, so leases visibly
  group by machine in that same table.
* **The VM bytes hash the host in as well**, not the name alone. Guest slots are
  named identically on every host -- `test-guest.ubuntu.server.24-01` exists
  everywhere -- so hashing the name by itself would leave the whole address resting
  on the two host bytes, and two hosts landing on the same pair would then collide
  on every guest they share. Mixing the host in restores the full 40 bits.

The host seed is `runtime/host.uuid`, which survives reboots and the reimage
reclaim, so a rebuilt host keeps its guests' addresses. A host that has never
completed a cycle falls back to its hostname -- deliberately something stable, never
a random value, which would reintroduce exactly the churn this removes.

**The name to key on is the guest's, not the VM's.** No guest keeps the name it was
built with: every one is built as the per-kind slot
(`test-guest.ubuntu.server.24-01`) and promoted to its real name when its baseline is
snapshotted -- sometimes twice, through an intermediate tier. The address must not
move at either step, so it is derived at build time from the identity the guest keeps
for its whole life: its cloud-init hostname, which the sequence declares and every
`New-GuestVM.ps1` that accepts `-Hostname` passes to `Get-YurunaGuestMacAddress` in place
of the VM name. Promotion is then a pure metadata change and the NIC is never touched.

Keying on the VM name instead is not a cosmetic mismatch. The guest is on the
network while it is built, and what it builds records the address it had: a
`kubeadm` control plane writes it into the apiserver's advertise address, etcd's
listen and peer URLs, the certificate SANs and every kubeconfig. Re-key the NIC after
that and the guest reboots onto a different lease, with a control plane that answers
at an address no longer assigned anywhere on the segment -- `no route to host`, from a
cluster whose snapshot is deterministic, so every retry reproduces it exactly.

**A rename still releases the name it vacates.** A guest whose sequence declares no
hostname is pinned to the slot, and *that* address must not stay behind: it belongs
to a name the VM no longer answers to, so the next build of the slot asks for one
already in use. `virt-install` refuses that build outright (`in use by another
VM`); UTM and Hyper-V accept it and put two live NICs with one address
on one segment, which surfaces later as guests answering for each other and reads as
a network fault rather than a naming one. So `Rename-YurunaVM` asks
`Test-YurunaGuestMacMatchesName` whether the NIC is still on the outgoing name's
address before it rewrites anything -- libvirt in the same `define` that relocates the
disks, UTM while the app is quit (alongside the VNC display, which is frozen at build
time for the same reason), Hyper-V with `Set-VMNetworkAdapter` on the new name. An
address that is not the outgoing name's belongs to the guest, and is left alone.

**A rename back restores the address the VM had under that name.** The rule above
does not undo itself. A guest pinned at build time to an identity equal to the name
it is promoted to -- one whose hostname is its snapshot id -- keeps its address on the
way in, and on the way back, when a failed snapshot save renames it back, carries
exactly the address the name being left derives. So every rename records what it left
on the NIC (`Register-YurunaRenameMac`), and a rename that returns a VM to the name it
had before restores the address it carried under that name while the NIC still holds
what that rename wrote (`Resolve-YurunaRenameMac`). The record lives in the process
that renamed the VM; every other rename follows the outgoing-name rule.

**A rebuild under a new managed snapshot name uses that name.** After a new
installation, the runner can find a managed snapshot without its manifest file.
The runner keeps that VM and makes the baseline again under `<ID>-<suffix>`
([managed snapshots](test-sequences.md#428e4df6-0009)). The two VMs have the same
hostname, but the runner gives the new name to the builder as `-MacAddressKey`.
The builder derives the address from that key, not from the hostname. Without the
key, `virt-install` does not accept the build because the VM that stays uses the address.

The pool footprint this settles at is one address per *guest identity* a host has
built, not one per slot: two guests built one after another in the same slot now hold
two leases rather than passing one between them. That is the point -- an address the
next guest can take is an address the previous guest cannot be found at -- and it is
still bounded and still reclaimed, because the identities are declared in the
sequences and a rebuild of one presents the same address again.

<a id="4220a755-000b"></a>

### Defining guest DHCP client identity

A stable MAC is only half of it. systemd-networkd identifies itself to the DHCP
server with a DUID derived from `/etc/machine-id`, and NetworkManager with an
RFC 4361 client-id from the same source -- and cloud-init *writes* machine-id on
first boot and restarts networking. The guest therefore re-requests under an
identity it did not have moments earlier, the server sees a new client, and leases
it a **second** address. Every build drew twice from the pool.

Every **netplan** guest Yuruna builds pins its client identity to its MAC the
same way: `dhcp-identifier: mac` in
[guest-dhcp.network-config](../framework/host/vmconfig/guest-dhcp.network-config), shipped
on the cidata seed as `network-config`.

Amazon Linux receives **no seed `network-config` at all**, and that is a
deliberate exception rather than a gap waiting to be closed. Its live image uses
systemd-networkd: user-data installs `ClientIdentifier=mac` drop-ins beside the
cloud-init fallback profiles, with a best-effort `nmcli` pin for images managed
by NetworkManager. See [Amazon Linux's renderer-specific
setup](#4220a755-000c) before adding a shared network seed.

**When it is applied matters as much as whether.** cloud-init reads
`network-config` *before* it configures networking. Everything else that could
carry the pin -- a `runcmd`, a `bootcmd`, an installer late-command -- runs after
the interface is already up and the wrong-identity lease is already taken. A pin
applied late is a lease too late, and it costs a full lease period on every
build: minutes on a lab lease, a week on a customer's.

**Where it is applied decides whether the fix reaches the fleet.** Baked into an
image, a pin holds only for guests built from an image new enough to have it -- so
a lab that pulls fresh vendor images every few days and restores baselines built
before the fix keeps leaking with the fix nominally shipped. On the seed, it
applies at instantiation: it holds on an image downloaded an hour ago and on a
baseline that predates the pin entirely.

These details are load-bearing:

- The shared file matches `en*` and `eth*` by **name**, not by MAC, because one
  file serves every netplan guest on every host platform -- `enp0s1` on UTM, `eth0`
  on Hyper-V, `enp1s0` on KVM.
- **A guest matching nothing is not a no-op, it is a guest with no network.**
  Handing cloud-init a `network-config` *replaces* the fallback it would
  otherwise generate rather than adding to it, so a file that resolves to no
  interface leaves the guest with no network configuration at all -- nothing
  claims the NIC, it stays with `IFF_UP` clear, and the guest cannot report why
  because the console is the only route left. This is why the shared glob file
  must never reach a NetworkManager or `ifcfg` guest. The same renderer question
  decides whether an autoinstall `network:` key is safe during a subiquity
  install, where a wrong match strands the installer with no route.
- **Dropping the file instead is not the safe alternative.** A guest with no
  seeded `network-config` falls back to whatever cloud-init infers, which is
  bound to nothing it keeps across a rebuild, so it asks under a fresh identity
  every build and the address it gets back is whatever the server happens to
  hand out. What that costs depends on the lease period and the scope size --
  facts about the DHCP server, not about the seed -- so this is a reason to pin
  the identity, not grounds for predicting exhaustion. A guest booting with no
  IPv4 is **not** evidence of a drained pool: see 'Reading a guest that has no
  IPv4' below before concluding anything about the pool.
- **On Amazon Linux the pin therefore lands late, and that is the accepted
  cost.** The networkd drop-in and optional `nmcli` step run after networking,
  so the first DHCP transaction still uses the image's initial identity. Nothing better is
  reachable without seeding a `network-config`, and that trade is settled the
  other way: cloud-init runs no user-supplied content -- not `runcmd`, not
  `bootcmd`, not a boothook -- before it renders the network, so the seed is the
  only pre-network lever, and on this guest the seed is the thing that breaks
  it. An unpinned client-id costs a lease; an unclaimed NIC costs the guest.
- The KVM builders hand `genisoimage` each seed file **by path**, so the file
  must be named in that invocation and written into the seed directory.
  Dropping it in the directory is enough for the builders that image a whole
  directory (Hyper-V, UTM) and a silent no-op for the ones that enumerate --
  the ISO builds fine either way.
  [Test.GuestDhcpIdentity](../framework/runner/modules/Test.GuestDhcpIdentity.Tests.ps1)
  pins all of it, including which guests are in scope.

`windows.11` and `macos.26` carry no pin and need none: their DHCP clients send
the MAC as the client identifier by default, so the deterministic MAC already
bounds them, and there is no netplan to pin.

The `ubuntu.server.24` / `.26` autoinstall late-command that patches the
installed netplan in place stays, as the belt to this braces -- it covers a
future installer that stops carrying its own network config into the target. It
cannot replace the seed, for the timing reason above: by the time a late-command
runs, the installer has already taken a lease.

**Why the DHCP address is pinned as critical.** Both installer-side pins, the
overlays' `network:` block and the late-command patch of the installed netplan,
also set `critical: true` on each interface, and the reason is a clock, not a
lease. systemd-networkd installs the DHCPv4 address in the kernel with a valid
lifetime (`valid_lft`) equal to the lease lifetime, and from then on two
clocks run: the kernel expires the address by its own jiffies-based clock
(`check_lifetime` in `net/ipv4/devinet.c`), while networkd's renewal timers
run on `CLOCK_BOOTTIME`. They agree until a guest clock anomaly advances
jiffies past the lease -- the ARM64 Hyper-V host has produced jumps of tens of
thousands of seconds -- at which point the kernel deletes the address and its
routes while networkd still believes the lease is valid and never asks for
another. From outside, that is a guest that vanished from the network with a
healthy lease still on the server. netplan renders `critical: true` as
`KeepConfiguration=true` in the generated `.network` file (`yes`/`true`
includes `dynamic`, whose older spelling is `dhcp`), and under that setting
networkd installs the address with an infinite kernel lifetime
(`dhcp4_request_address` in `networkd-dhcp4.c` sets the valid lifetime to
`USEC_INFINITY`), so the kernel never expires it and only the lease's own
bookkeeping can take it away. Lease renewal still runs on networkd's timers.
The release on shutdown is unaffected: `network_release` brings the link down
with `networkctl down`, which stops the DHCP client and sends the
`DHCPRELEASE` whatever lifetime the address was installed with
([Test.GuestLeaseRelease](../framework/runner/modules/Test.GuestLeaseRelease.Tests.ps1)).
In the late-command, the critical pin is a second pass with its own
`grep -q 'critical:'` guard, anchored on the `dhcp-identifier: mac` line the
first pass guarantees: the identity guard skips every file the installer
already wrote from the overlay, which is the common case, so a pin folded into
that pass would never land there.
[Test.GuestDhcpIdentity](../framework/runner/modules/Test.GuestDhcpIdentity.Tests.ps1)
pins both places.

<a id="4220a755-000c"></a>

<a id="why-the-networkmanager-guest-gets-no-seed-network-config"></a>

### Why Amazon Linux gets no seed network-config

Amazon Linux is the one Linux guest built with no `network-config` on its seed.
The temptation to close that gap is strong -- it is the only guest whose
client-id pin lands late -- so this records why the gap stays open.

Handing cloud-init a `network-config` **replaces** the fallback it would
otherwise generate rather than adding to it. So the file is not a pin bolted
onto a working configuration; it *is* the configuration. If it resolves to no
device, nothing claims the NIC, `IFF_UP` stays clear, and the guest has no
address, no readable carrier, and no route out but a console it cannot be
reached on. The verdict a guest in that state prints is `DOWN INSIDE THIS
GUEST ... NOTHING CLAIMED IT`, with `flags=0x1002`.

Both obvious match forms have been shipped to this guest and both produced
exactly that:

- `match: name:` with a glob (`en*` / `eth*`) -- netplan resolves globs against
  real devices, NetworkManager does not.
- `match: macaddress:` rendered per VM from the guest's deterministic MAC --
  which the cloud-init v2 parser *documents* as the renderer-agnostic form, and
  which still left the NIC unclaimed on both KVM (`enp1s0`) and Hyper-V
  (`eth0`).

The current image's live renderer is systemd-networkd. Its cloud-init fallback
lands in `/etc/systemd/network/10-cloud-init-*.network`. The seed adds a
`[DHCPv4] ClientIdentifier=mac` drop-in beside every such file and a lower-priority
`98-yuruna-fallback-dhcp.network` matching `eth* en*`. Networkd selects the first
matching file in lexical order, so the latter claims a NIC only when no earlier
profile did. It adds a safety net without replacing cloud-init's fallback.

`networkctl reload` applies the changed profiles and starts address acquisition.
The seed waits for that acquisition before attempting `networkctl reconfigure`;
issuing both immediately can restart a DHCP transaction in flight and leave the
link configuring with DNS but no address or route. One transient DUID lease on
first boot is accepted so subsequent activations use the stable MAC identity.

Never disable global networking to apply an identity change. NetworkManager
persists its disabled state, so a failed re-enable can strand the guest through
later reboots. Reload/reconfigure retains the link, reports failures, and remains
bounded. The optional `nmcli` path pins existing connections for a different
image renderer without changing this networkd contract.

Only a real guest cycle can establish that a replacement seed network mapping
works. Until then, [Test.GuestDhcpIdentity](../framework/runner/modules/Test.GuestDhcpIdentity.Tests.ps1)
asserts that the Amazon Linux seed carries no `network-config` by any name.

<a id="4220a755-000d"></a>

### Reading a guest that has no IPv4

A guest that boots with an IPv6 address and no IPv4 is the most commonly
misread failure in this lab, because the shape that is easiest to reach for --
the DHCP pool has run dry -- is the one thing the guest **cannot** see.

Read it in this order:

1. **The lease may not have landed yet.** A lost `DISCOVER` puts the
   client into exponential backoff, so minutes can pass before the next
   attempt. IPv6 being up proves nothing here and is not a control: SLAAC rides
   unsolicited router advertisements that keep repeating, so it succeeds on its
   own schedule while DHCPv4 is still backing off. `fetch-and-execute.sh` waits
   out this case before failing (`YURUNA_FETCH_IPV4_WAIT`, default 180s), and
   says which way the wait ended.
2. **The request or the reply may not be getting through** -- a bridge port not
   forwarding yet, a VLAN or cabling fault, a DHCP server that is down.
3. **Only then, the pool.** A free-lease count lives on the DHCP server. It is
   not derivable from a guest, from a host, or from how often anything
   re-addresses, and no amount of guest-side evidence substitutes for reading
   it. Check the server before acting on a pool theory.

The measurement that separates these reads the client's own state against the
server's record for that guest's MAC. It distinguishes "never asked", "asked and
got no answer", and "was answered and did not take it", which have three
different fixes -- and `ip addr` alone tells none of them apart, because it
cannot show a client that gave up as different from one still trying.

A failing run leaves both halves without anyone being at the console:

* **The guest half** is the `DHCP client state` block at the end of the console
  diagnostic -- which profile claimed the NIC, the link state, the client
  identity in use, and the last DHCP lines the client logged. See
  [Defining network diag](#defining-network-diag).
* **The host half**, where libvirt runs the guest network, is
  `dhcp.capture.txt` beside the failure diagnostics. See
  [Reading the DHCP server a libvirt host runs](#reading-the-dhcp-server-a-libvirt-host-runs).

By hand on a live guest the same questions are `networkctl status <if>` and
`nmcli device show <if>`; on the host, `tcpdump -i <bridge> -n 'port 67 or port
68'` while a failing guest boots.

<a id="4220a755-000e"></a>

### Reading the DHCP server a libvirt host runs

Where guests sit on a libvirt network, the host **is** the DHCP server they
talk to, and none of its own address, route and socket dumps say anything about
that service. Two artifacts close the gap, and both exist because the guest is
destroyed at cleanup minutes after it fails -- with it goes the mapping from VM
name to MAC and bridge that the server's log has to be read through.

**`dhcp.capture.txt`, beside the failure diagnostics.** The window opens at
`Start-YurunaVM` -- the guest's first `DISCOVER` lands seconds after firmware, so no
later hook could contain it -- and it opens at an *instant*, not a duration,
because a duration drifts with how long the failing step took and either misses
that first ask or drags in the previous guest's. Arming costs a timestamp and
two lookups: there is no capture session to collide with another guest's and
nothing to leak if a flow never tears one down, which is what lets every start
arm one. The file carries the guest's MAC, bridge and network, the dnsmasq
transactions logged inside the window, and the lease table as it stands at save
time. It is written only on the failure path; a clean teardown discards the
window, and only for the VM that owns it (the cycle-start sweep removes leftover
VMs by prefix, and an unowned discard would throw away the window of the guest
actually under test).

**The wire capture is the optional half.** It answers the one question the
server's log cannot -- whether a frame the server never logged reached the
bridge at all -- and it runs only where `tcpdump` can open the bridge WITHOUT
privilege. Nothing elevates to capture: a root `tcpdump` started by the runner
could not be stopped by it afterward, and a passwordless grant for a program
that writes files and runs commands as root is a larger hole than the evidence
is worth. Grant the capability instead, per host:

```bash
sudo setcap cap_net_raw,cap_net_admin=eip "$(command -v tcpdump)"
```

Without it, or when the capture cannot be started at all, the journal half
still lands and `dhcp.capture.txt` records why there is no `dhcp.capture.pcap`
next to it -- a capture that did not run must say so, or its absence reads as
silence on the wire.

**The host diagnostic asks libvirt directly** as well: domains, per-domain MAC
and bridge, each network's bridge, forward mode and DHCP range, its lease
table, and the last 30 minutes of dnsmasq transactions. That section is
read-only by construction -- a diagnostic that could define, start or destroy a
network could cause the outage it was run to explain.

<a id="4220a755-000f"></a>

### Defining lease release on teardown

**The guest returns its own lease.** `yuruna-dhcp-release.service`, installed by
the `ubuntu.server` and `amazon.linux.2023` seeds, calls `network_release`
(below) on the way down. Four lines carry it, and each fails silently if it is
wrong -- the unit stays enabled, the shutdown stays clean, and the address
never comes back:

| Line | Why |
|---|---|
| `ExecStop=` (not `ExecStart=`) | the release belongs at stop; on start it drops the lease the harness is about to SSH to |
| `RemainAfterExit=yes` | a `Type=oneshot` goes inactive when `ExecStart` returns, and systemd runs no `ExecStop` for an inactive unit |
| `After=network.target` | shutdown reverses start order, so this is the only reason the stop happens while there is still a network to release onto |
| `TimeoutStopSec=15` | a guest wedged inside the unit is still a wedged guest, and must not stall the sweep |

Doing it from inside removes the three things a host-side release needs and
cannot always have: a login user, an address that still resolves, and a guest
that is still running. The guests that hold leases longest have none of them at
the only moment they could be asked -- they are **stopped while running and
deleted while off**, so a host-side release has no point in their lifecycle at
which to happen.

`network_release` elevates through `_yuruna_net_sudo`, which is a no-op when
already root: the unit runs as root at a point where the authentication stack
`sudo` consults is being torn down, and a bare `sudo` there can fail on a
machine where it works perfectly from a login shell.

**The SSH path remains, for the kills the guest never sees.** Teardown is a hard
power-off on the paths that discard the disk, and a guest that is wedged or
already gone runs no shutdown unit. `Invoke-GuestDhcpRelease`
([Test.VMUtility.psm1](../framework/runner/modules/Test.VMUtility.psm1)) asks over SSH
immediately before the kill, calling the same `network_release` by path rather
than reimplementing it, so there stays one answer to "how does a guest give a
lease back". It is strictly best-effort and tightly bounded: one short attempt,
no address wait, no retry, every failure swallowed.

Neither path is what keeps the pool from draining -- see
[What an unpinned host costs the whole lab](#what-an-unpinned-host-costs-the-whole-lab)
for the bound that does. Release shortens how long an abandoned address stays
abandoned; it cannot reduce how many are abandoned, because it can always miss.


<a id="4220a755-0010"></a>

### Defining yuruna network lib

The guest network helper lives in
[framework/automation/yuruna-network.sh](../framework/automation/yuruna-network.sh) -- the
network-specific sibling of the retry library above. cloud-init deploys
it to `/usr/local/lib/yuruna/yuruna-network.sh` at install time. It
targets Ubuntu Server and Amazon Linux 2023, which both ship `ip` and a
systemd-networkd DHCP client. The file is `source`d by
[fetch-and-execute.sh](../framework/automation/fetch-and-execute.sh) (for
`network_diag`, so a failing guest step can attach that diagnostic to
its failure output) and invoked by the `networkRelease` action
(for `network_release`).

The same file carries two bounded helpers the Kubernetes guest script's
cache-liveness wait uses: `yuruna_net_tcp_verdict HOST [PORT]` prints one
line naming what the guest itself can see about a connection that failed
(no IPv4 address, a name that does not resolve, no default route, no route,
no ARP reply from the next hop, refused, timed out, or connected), and
`yuruna_net_self_report HOST [PORT]` prints a fixed-height view of the
guest's addresses, default route, neighbor entry, carrier and clocks with
that verdict last, sized for the console frame the host OCRs. Both exist
because curl reports every connect failure with the same words, which sent
readers after a healthy service when the guest had lost its own address.

<a id="4220a755-0011"></a>

### Defining network diag

`network_diag` prints a connectivity diagnostic for the guest:
per-interface addresses, IPv4 and IPv6-default routes, and the
`/etc/resolv.conf` nameservers. It then walks the real (non-loopback,
non-virtual) interfaces and classifies each one.

**Link down.** An interface whose `operstate` is not `up` and whose
`carrier` does not read `1` is reported, not skipped. Reading
`/sys/class/net/<if>/carrier` on a down interface returns `EINVAL`, so
the value comes back empty and the report names both raw values
(`operstate=down,carrier=none`). A down link never reaches DHCP at all,
so lease-pool questions do not apply. With `IFF_UP` clear, the cause is
inside the guest: no profile claimed the NIC, or something brought it down.
Otherwise the missing carrier points to the vSwitch's uplink, cable,
or disabled port. These verdicts print before lease theories because a
down interface cannot request a lease.

**Carrier up, no IPv4.** A carrier-up interface with neither a static
address nor a DHCP lease can reflect **DHCP pool exhaustion**: on a
bridged hypervisor the guest competes with every other LAN client for
the router's finite lease pool, and a fast-booting guest that loses the
lease race comes up with only an IPv6 SLAAC address and no IPv4.
IPv6-via-RA needs no DHCP server, so its presence does not clear the
flag. Other causes the banner names: the DHCP server is down, a
VLAN/cabling fault, or the link is not forwarding yet.

**All clear** is claimed only when at least one interface was examined
and every one holds an IPv4 address. A walk that examined nothing
prints "no non-loopback interface is carrier-up" instead -- that is a
finding, not a pass. The distinction is
load-bearing: "all carrier-up interfaces hold an IPv4 address" is
vacuously true on a guest whose only interface is DOWN. Both
postmortem routes (SSH into the guest, and the host service)
need exactly the network such a guest does not have, so this console
capture is its only record and its correctness carries
disproportionate weight.

The link report gives the total number of interfaces and the names of
the first few interfaces. The script then shows the nonzero script exit
marker (`NONZERO SCRIPT EXIT:`). A longer report can move the exit marker
out of the image that the host reads with OCR. Then the host can show
a timeout without the cause of the failure.

Keep "fetch" and "execute" out of the messages in this file.
A partial match with the command on the screen can stop the OCR wait
before the result is available.

`YURUNA_NET_SYSFS` overrides the sysfs root the walk reads (default
`/sys/class/net`) so the function can be driven against a fixture tree
in tests; production behavior with the variable unset is unchanged. It
covers only the sysfs reads -- the `ip` invocations are live.

**The client is asked, not recommended.** Every verdict above bottoms out at
"no address", which cannot separate a lease that is late from a client that
stopped asking, or either of those from a lease the server granted and the
client never installed -- and those three indict different machines. The report
therefore ends with a `DHCP client state` block for the one interface the
verdict named: the `Network File` that claimed it (`n/a` is the shape where DHCP
is never attempted), its state, the DHCP client identity in use, and the last
few lines from the client's own journal. Those lines carry a `HH:MM:SS.mmm`
stamp and nothing else of the journal's prefix, because ordering is what tells
the three shapes apart while a date, hostname and unit name would wrap the line
on the console this is read back from. They reach past the DHCP words into the
address plane as well: a lease that was acknowledged and never installed leaves
its evidence in the refusal or error that stopped the address, not in any line
mentioning DHCP. The journal is read unprivileged first and
only then through `sudo -n`, which never prompts -- a console nobody is watching
must not be parked at a password prompt. Exactly one interface is asked, and
each probe is capped, for the same reason the verdict block is bounded. A silent
journal is itself reported: an empty block would read as a probe that did not
run. `YURUNA_NET_JOURNAL` overrides the journal command for tests, the same way
`YURUNA_NET_SYSFS` overrides the walk.

<a id="4220a755-0012"></a>

### Defining network release

`network_release` releases DHCP leases (and any other transient network
resources) so the address returns to the pool immediately instead of
lingering until lease expiry. It runs at end-of-sequence teardown so a
churning test fleet does not exhaust a shared LAN's DHCP pool. It is
best-effort across the DHCP clients a guest may run -- a client that is
not installed is skipped:

- **systemd-networkd** (Ubuntu + Amazon Linux 2023): `networkctl down`
  per managed link. `SendRelease` defaults to yes, so bringing a link
  down emits a `DHCPRELEASE` for its lease.
- **classic dhclient** stacks: `dhclient -r` releases all held leases.
- **dhcpcd** stacks: `dhcpcd -k`.

<a id="4220a755-0013"></a>

### Defining yuruna network cli

The file is dual-use: `source` it to get the functions, or run it
directly with a verb so the `networkRelease` action can invoke
it by path on the guest console
(`bash /usr/local/lib/yuruna/yuruna-network.sh release`). The
entry point dispatches `diag` -> `network_diag` and `release` ->
`network_release`; any other argument prints usage and exits 2.

<a id="4220a755-0014"></a>

## Guest-update network convergence before handoff

The Linux guest update scripts wait for the network to settle before
signaling "script done". Package transactions (apt/dnf) that touch the
network stack, kernel, or systemd can bounce the primary connection at
the tail of the transaction, briefly dropping the DHCP lease. The
harness's next sequence step is `saveSystemDiagnostic`, which opens the
FIRST host->guest SSH of the run; if it fires during the bounce window
the host's neighbor entry is stale (the Hyper-V external switch
ARP-discovery trap; UTM has the vmnet analog) and SSH times out for
the full 180 s `Wait-SshReady` budget.

The probe MUST match whichever manager owns the link: server
spins default to systemd-networkd (where `nm-online` is absent), while
NetworkManager spins ship `nm-online`. A probe keyed on the wrong
manager silently no-ops -- skipping the settle entirely -- or blocks its
full timeout for nothing, so the scripts branch on the active manager.
Every branch is capped at 30 s so a broken stack cannot hang the cycle,
and non-zero exits are swallowed so `set -e` does not abort.

<a id="4220a755-0015"></a>

<a id="caching-proxy-service-ca-cert-rc60-gate"></a>

## Proxy CA certificate check for rc60

The Ubuntu `New-GuestVM.ps1` scripts fetch the caching proxy CA certificate on
the host and base64-embed it in the autoinstall seed
(`CA_CERT_BASE64_PLACEHOLDER`). The installer's late-commands write the
cert before any HTTPS apt fetch, so SSL-bump caching works from the first
install request.

An empty `$CaCertBase64` is NOT a harmless no-op: the seed still routes
the guest's HTTPS through the bump (`:3129`) and locks direct `:443`
egress, so a CA-less guest fails every HTTPS request with curl rc=60
("self-signed certificate in certificate chain"). That is why the CA
fetch is retried under the shared capped-backoff policy -- one blip
against a slow or flapping caching proxy must not strand the guest
without the CA.

A finite host-side retry budget can still be outlasted by a longer proxy
flap, so the empty-CA case is recovered at two further layers without
relaxing egress:

- **Host-side fallback.** `Get-CachingProxyServiceCACertBase64` (in
  `Test.CachingProxy.psm1`, shared by all six ubuntu `New-GuestVM.ps1`) persists
  each successfully fetched CA into the `yuruna-caching-proxy-service.yml` state
  file, keyed by cache host, and reuses it when a later live fetch flaps --
  so a guest provisioned during a flap can still bake a valid CA. When even that comes up empty (retry
  budget exhausted, nothing persisted), the `New-YurunaVM` scripts warn that the
  guest boots CA-less and will self-heal at update time; plain-HTTP caching
  via `:3128` is unaffected by the missing CA -- only bumped `:3129` HTTPS
  needs the trust anchor.
- **Guest CA recovery.** All downloaded scripts get `yuruna_ca_selfheal` from
  `framework/automation/yuruna-retry.sh`. If the guest does not trust the proxy
  certificate, this function gets the CA again from the host service at `/ca.crt`. It uses
  `wget --no-proxy` over the HTTP route that RFC1918 addresses can use. It then runs
  `update-ca-certificates` and does the probe again.

  The endpoint reads the CA directly from the current cache. Only if the cache is
  unavailable does the endpoint use the saved CA. If the two sources cannot supply a CA,
  the endpoint returns `404` and the guest reports the error.

  Usually, the cache operates again before the update and apt can use port `:3128`. The
  new CA restores trust after a temporary failure during setup. HTTPS traffic must still
  go through the proxy for inspection. If `host.env` is missing, the host is unavailable
  or the response is empty, the guest reports the initial error (`rc=60`). The update
  continues.
- **Re-anchoring at every step boundary.** An empty seed CA is not the only
  way a guest ends up holding the wrong one: the CA is a *copy*, and it goes
  stale the moment the cache is rebuilt with another root -- by a different
  host, which seeds its own CA, or from a seed that carries none, which mints
  a fresh one. A guest that anchored to the old one keeps
  every step it already passed and fails the next bumped HTTPS on a
  certificate nobody touched -- so checking once per guest is not enough.
  `fetch-and-execute.sh` runs the re-anchor before handing control to any
  payload, which is the one file a run re-enters through when it is resumed
  mid-way. The helper reports three outcomes, not two -- repaired, nothing to
  repair, tried and still untrusted -- because the retry gate below spends a
  retry only on the first.
- **rc=60 is not a transient.** A certificate that will not verify is a
  trust-anchor mismatch, and re-running the identical fetch cannot change the
  anchor; classified as transient it only spends the whole backoff budget
  arriving back where it started. `_yuruna_classify_curl` (and its wget
  analog, exit 5) therefore routes the code through the re-anchor and lets the
  outcome decide: transient when the anchor actually changed, permanent
  otherwise.

On macOS UTM the fetch has an extra reason to run host-side: guests on VZ
Shared NAT cannot reach the cache VM directly, but the host can. The UTM
scripts must also resolve **which IP** serves the CA:

- An **external cache** (`YURUNA_CACHING_PROXY_SERVICE_IP` set to a valid IP) wins:
  `$CachingProxyUrl` already points at the remote IP (no VZ-gateway
  rewrite), and the remote cache image is identical to the local one -- the
  same Apache on `:80` serves `/yuruna-squid-ca.crt`. The
  `yuruna-caching-proxy-service.yml` state file is not updated for external caches,
  so the IP is read straight from the environment variable.
- Otherwise the persisted state file's `ipAddress` is used when it parses
  as an IP.
- When a proxy URL is set but neither source yields an IP, the script warns
  instead of silently skipping the fetch; the guest boots CA-less and
  relies on the update-time self-heal above.

<a id="4220a755-0016"></a>

## UTM cache-VM bridged discovery

<a id="4220a755-0017"></a>

### Defining utm cache vm bridged discovery

The macOS UTM ubuntu `New-GuestVM.ps1` scripts detect the caching proxy and
inject its proxy URL into the autoinstall seed when available. The cache
VM is bridged to the host's physical NIC
(`VZBridgedNetworkDeviceAttachment` in `config.plist.template`), so it
carries its own LAN DHCP IP -- e.g. `http://192.168.7.150:3128`. Install
VMs on Shared NAT reach that LAN IP through VMnet's outbound NAT (the
same path they use to reach Ubuntu mirrors), so no host-side TCP
forwarder layer is needed. Discovery delegates to
`Resolve-CachingProxyUrl`, which owns the (state-file fast path ->
LAN /24 scan -> state refresh) logic.

Severity policy:

- `Resolve-CachingProxyUrl` returns a URL -> inject it.
- `utmctl` sees the cache VM started but no `:3128` answer on the LAN ->
  ERROR, exit 1 (the cache came up but is not on the LAN; a bridge
  interface or DHCP problem).
- Cache VM not registered / not started -> WARNING, proceed direct.

<a id="4220a755-0018"></a>

## Guest-to-guest addressing on KVM

<a id="4220a755-0019"></a>

### Defining the guest-to-guest rail

A second, stable address per guest on libvirt's NAT network, for guests that
have to reach **each other**.

The problem it solves is narrow. Guests are bridged
onto the site LAN so remote clients can reach them, which means their addresses
come from a DHCP server this lab does not control -- and on a host with a short
lease, a guest that another guest is talking to can move mid-scenario. The
workload's answer today is for each guest to publish its address to the host and
for its peers to read that file back, which works only as often as the
publishing does.

libvirt's NAT network is the one piece of addressing this host owns outright:
`virbr0` holds a static gateway no lease can move, and a reservation keyed on
MAC pins both an address and a *name* that its dnsmasq answers for. So a guest
given a second NIC there has a coordinate for its peers that does not depend on
the site router, while its bridged NIC keeps carrying everything else.

A consumer resolves the peer by name and tries the rail first: with both guests
on it, libvirt's own resolver answers the peer's reserved name, so there is
nothing to publish and nothing to go stale. The answer is accepted only when it
falls inside the rail subnet, because these VM names also resolve on the site
LAN, and that LAN answer is precisely the one that can be out of date. The
published handoff file stays underneath as the fallback, unchanged.

What this deliberately does **not** do: move host-to-guest traffic. The harness
keeps reaching guests over the churning LAN, because surviving that is the
property this lab exists to prove, and routing around it would retire the test.

KVM-only by construction. The same workload runs on macOS/UTM and Hyper-V hosts
that have no libvirt network at all, so every consumer must treat a rail address
as an optimization that may be absent, never as a dependency.

<a id="4220a755-001a"></a>

### Why the rail is not wired up

Nothing calls `framework/host/ubuntu.kvm/modules/Yuruna.GuestRail.psm1`. It is kept for
the derivation and its tests, and wiring it back in as it stands would break VM
creation on the second guest of every cycle -- which it did, twice, before being
disconnected.

The defect is in `Get-GuestRailAddress` and not in the plumbing around it: it
keys on the VM name, and guests here are *created* under a shared transient name
(`test-guest.ubuntu.server.24-01`) and renamed later by `saveDiskSnapshot`. So
every guest in a cycle derives the same MAC, the first one keeps it through the
rename, and libvirt refuses to define the second. The same assumption made the
reservation useless even when it succeeded: it was filed under the transient
name, while the peers that would resolve it ask for the final one.

A working version must key on an identity that survives a rename and is unique
per guest -- the domain UUID, or a MAC allocated at creation and registered under
the final name once `saveDiskSnapshot` assigns it. Until then this stays
disconnected.

**`framework/host/ubuntu.kvm/modules/Yuruna.GuestRail.psm1`.**

A second, stable libvirt-NAT address per guest, for guests that must reach
EACH OTHER. KVM-only: every consumer treats a rail address as an optimization
that may be absent, never as a dependency.
NOTHING CALLS THIS. Get-GuestRailAddress keys on the transient VM name, so
wiring it back as it stands breaks VM creation on the second guest of every
cycle. It is kept for the derivation and its tests --
https://yuruna.link/4220a755-001a

<a id="4220a755-001b"></a>

## Cache-VM seed host binding

On all three drivers, Linux service VM builders bake the Syzygy service's
IP and port into the seed in their `Yuruna host coordinates` phase.
The caching proxy builders use them so
the cache VM's cloud-init build block fetches the source for the pool aggregator and Squid access log parser
from the LOCAL host working tree (`/yuruna-repo/`) instead of public
GitHub -- a rebuild never waits on the private->public mirror.
`$env:YURUNA_GUEST_REACHABLE_HOST_IP` overrides the resolved host IP
on ubuntu.kvm and macos.utm (windows.hyper-v has no override); empty
values make the build fall back to GitHub.
`Start-CacheVM.ps1` ensures the Syzygy service the baked
address points at is running. Whichever base serves a source file, the
build compiles it only when its SHA-256 matches the manifest the
renderer seeds (`/etc/yuruna/build-source.sha256`, from
`Get-YurunaSourceDigestManifest` over the working tree the host serves);
a file that differs is removed and its service is not built. The
GitHub fallback is pinned to the host's commit, so a working tree with
uncommitted changes to those sources builds only from the host. The
stash, pool control service and download agent seeds take the framework as an
archive of the commit `host.env` names, requested with `?commit=` and
extracted only when it matches the seeded
`/etc/yuruna/framework-archive.sha256`; otherwise they fall through to
the mirror fetch of that exact commit (a seed with no digest or commit goes
there at once instead of waiting through the six attempts for an archive it
could not accept), and when that fails too, to a
shallow clone of the public GitHub repository's default branch, which runs
published code rather than the host's commit.

The reachable host address and the network the cache VM attaches to
are a topology-aware matched pair -- the address only works from the
network it was derived for -- so each driver resolves the two together:

- **ubuntu.kvm**: `Resolve-GuestHostBinding` resolves the libvirt
  network and the host address at once -- the same helper every install
  guest uses, so the cache and the guests always land on the same
  network. On the bridged `yuruna-external` network the cache VM gets
  a LAN IP and reaches the host at its LAN address; on the NAT
  `default` network it reaches the host at the libvirt gateway
  (`192.168.122.1`).
- **macos.utm**: the host address mirrors the NetworkMode decision made
  in the same script: a wired (Ethernet) default route makes the cache
  VM bridged (LAN IP), reaching the host at its LAN address
  (`Get-BestHostIP`); on a standalone start with no mode set, a Wi-Fi
  default route makes it UTM Shared NAT,
  reaching the host at the VZ gateway
  (`Get-GuestReachableHostIP` = `192.168.64.1`).
- **windows.hyper-v**: `Get-GuestReachableHostIP -SwitchName` derives
  the host address from the vSwitch resolved earlier in the script
  (Default Switch = the `172.x` NAT gateway; Hyper-V external switch = the
  host's LAN IP).

The matched pair is what makes the Hyper-V address sources
**switch-qualified** rather than best-effort.
`Wait-ExternalSwitchHostIpv4` prefers the `vEthernet (<switch>)`
address; its fallback source -- the adapter carrying the host's IPv4
default route -- is accepted only when that adapter belongs to the same
topology as the guest, i.e. it *is* `vEthernet (<switch>)`, or it is
the switch's own bound physical NIC (the `-AllowManagementOS:$false`
shape, where the host legitimately keeps its address on the bridged NIC
and the guest lands on that same L2 segment). A default-route address
on any other segment is not a degraded answer but a wrong one, in a way
the guest can only discover after its seed has been burned: the address
resolves on the host, so nothing fails host-side, while the guest dials
an address it holds no route to. An
unqualified match is rejected and the wait falls through to its
deadline rather than returning.

Returning nothing is the correct answer here, and callers are built for
it: every seed builder flattens a `$null` to an empty string and the
guest falls back to GitHub. When the management vNIC is confirmed
absent -- no `Get-VMNetworkAdapter -ManagementOS -SwitchName` result at
all -- the wait gives up on the first iteration instead of polling for
an adapter that cannot appear; the poll is reserved for the transient
it was written for, an adapter that exists but has not finished DHCP.

The same rule governs a **third** address, and it is the one that gets
missed: the `networkStorage` server (`ypool-nas` / `ystash-nas`). That
name is resolved on the HOST, so on a host running local lab storage it
resolves to the loopback address -- correct for the host's own mount,
and meaningless inside a guest, which would dial its own loopback and
fail with `cifs_mount -111`. The guest must use an address on its network.
If the host gets a loopback or link-local address, `Get-YurunaPoolSeedValue` and
`Get-YurunaStashSeedValue` select a host address that the guest can use. The two functions
are in `framework/runner/modules/Test.PoolStorage.psm1`. In the guest, the caching proxy
uses `yuruna-config-fetch.sh` for the same operation on the address from the configuration
service.

On **macos.utm** the mode is resolved once per build by
`Resolve-UtmNetworkMode` and rendered into the bundle's
`config.plist` (`__NETWORK_MODE__`). That same mode selects the host address
baked into the guest. `Start-Syzygy.ps1` defaults to Bridged mode so each
service VM can obtain a LAN DHCP address. Standalone service starts select
Shared NAT automatically on Wi-Fi when no mode is set. In Shared mode,
`Add-PortForwarding` publishes service endpoints through the host. Stash takes
`:2222` because the Mac's own sshd owns `:22`; the pool control service takes `:8091`
because the caching proxy already forwards `:80` for its CA-cert endpoint --
reusing it would publish the cache at the URL the
pool control service bring-up prints, and the Mac's own host and Syzygy services
listen on `:8080` and `:8081`; and the download agent takes
`:8082`, the next free port clear of all three. The allocation is
therefore fixed per service rather than picked at runtime:

| Service | Host port on a Shared NAT Mac | Guest port |
|---|---|---|
| caching proxy | `80` (plus its own squid/dashboard ports) | 80 |
| stash service | `2222` | 22 |
| pool control service | `8091` | 80 |
| download agent | `8082` | 80 |

Because the beacon's announce is derived from the connection's source IP
-- NAT-internal, and unroutable from any peer -- the download agent's **marker** carries the published endpoint instead:
`downloadAgentBaseUrl` is written as
`http://<mac-lan-ip>:8082/` on a Shared NAT bundle, and as the VM's own
address on a bridged one. A Shared NAT Mac is still a reduced-value
placement for the agent; prefer a bridged host.

<a id="4220a755-001c"></a>

## Registry rate limits disguised as 400

<a id="4220a755-001d"></a>

### Defining registry rate limit 400

The workload scripts use `docker run` to start a local registry container.
If the command gives an error, the scripts look for a **rate limit exceeded** response
before they try again.

- **Docker Hub** can return `pull rate limit`, `toomanyrequests` or
  `429 Too Many Requests`.
- **AWS ECR Public** returns `400 Bad Request` when an anonymous client
  uses all its quota. The scripts look for `400 Bad Request` and
  `public.ecr.aws` in the response, in one sequence or the other.
  Other errors with code 400 can have a different cause.

The quota applies to the external IP address for a specified period.
A wait of 10 to 30 seconds does not reset the quota.
The scripts show instructions and stop immediately.
The operator can wait or authenticate the proxy.
Other options are to include the image in the guest base image
or to examine the zot endpoint on the caching proxy.

<a id="4220a755-001e"></a>

## Apt signing-key fingerprint verification

The Ubuntu guest provisioning scripts (`*.k8s.sh`, `*.code.sh`,
`ubuntu.browser.sh`) fetch third-party apt signing keys -- Docker
(`download.docker.com/linux/ubuntu/gpg`), Kubernetes
(`pkgs.k8s.io/.../Release.key`), Microsoft
(`packages.microsoft.com/keys/microsoft.asc`), and Google
(`dl.google.com/linux/linux_signing_key.pub`) -- over the guest's
SSL-bump caching proxy, which is a **trust boundary**: a tampering proxy
or CDN could otherwise land an attacker key in apt's trust store.
`_yuruna_verify_key_fpr` verifies every downloaded key against a pinned
allow-set of PRIMARY-key fingerprints before it is trusted:

- Call contract: arg1 is the key file; the remaining args are the
  ALLOWED primary fingerprints, and the FIRST of those is also REQUIRED
  to be present in the key file.
- Only **primary-key** fingerprints are checked, so a vendor rotating a
  signing *subkey* under a stable primary stays trusted without a pin
  update.
- If the helper cannot read the key file, it returns a nonzero status.
  It does the same for an unlisted fingerprint or a missing necessary fingerprint.
  The caller stops before it installs the key.
  The exit marker shows the failure (`NONZERO SCRIPT EXIT: ... fingerprint mismatch`).
- The helper mirrors `verify_key_fingerprints` in
  [install/ubuntu.kvm.sh](../install/ubuntu.kvm.sh); keep the two in
  sync when the pinning scheme changes.

<a id="4220a755-001f"></a>

## Helm installer fetch

The Ubuntu `*.k8s.sh` scripts install Helm from the release tarball
`get.helm.sh/helm-v$YURUNA_HELM_VERSION-linux-<arch>.tar.gz`, fetched with
`curl_retry` and checked against `YURUNA_HELM_SHA256_<ARCH>` before the binary
is installed to `/usr/local/bin/helm` -- see
[`Defining yuruna versions pins`](#defining-yuruna-versions-pins). Upstream's
`get-helm-4` installer script is not used: it is served from a moving branch
and would run unverified, and it fetched the tarball with its own un-retried
download. Taking the tarball directly also keeps the guest off the
unauthenticated "latest" lookup and lands exactly the pinned 4.x release.

A download, digest or install failure stops the script at once, and the
binary is then probed: a swallowed failure here otherwise surfaces far away as
a `helm: not recognized` abort in the k8s.website workload.

<a id="4220a755-0020"></a>

## Why Hyper-V never bridges Wi-Fi or USB uplinks

`Initialize-YurunaExternalSwitch`
(`framework/host/windows.hyper-v/modules/Yuruna.Host.psm1`) opens with a
not-bridgeable-uplink divert that mirrors macos.utm's Shared-vs-Bridged
choice keyed on `Test-MacUplinkNotBridgeable`. A Hyper-V external switch
bridges the guest MAC onto the uplink, and Wi-Fi (802.11) and USB
Ethernet adapters both refuse to carry that MAC -- so when
`Test-WindowsUplinkNotBridgeable` reports such an uplink the function
never bridges: it returns `$null` and the caller falls back to the
built-in Default Switch (NAT + DHCP).

The divert supersedes an already-present External switch only when that
switch is the one the check actually looked at.
`Test-WindowsUplinkNotBridgeable` resolves the NIC behind the host's
IPv4 **default route** (following a `vEthernet (<switch>)` back to the
switch's physical NIC when the route rides one), so it answers "is the
uplink the host is currently reachable through bridgeable?" -- not "is
every External switch on this host bridgeable?". On a host whose
default route rides a wired NIC the divert correctly reports `$false`
and control reaches the reuse branch, even when the switch about to be
reused is bound to a Wi-Fi/USB adapter, to a NIC that no longer exists,
or to nothing at all. A stale switch on a non-bridgeable uplink has a
dead port (its vEthernet sits at APIPA) and would strand guests with
eth0 DOWN; catching that is the reuse validation below, not this
divert. When either path declines to bridge, cache export to the LAN
rides host port-forwarders (`Test-CacheVMOnYurunaExternalSwitch` ->
`$false` -> `netsh portproxy`), exactly as macOS does over Wi-Fi.

The divert logs Verbose, not Warning: on a Wi-Fi/USB-uplink host this
is the permanent steady state, not an anomaly, and it is re-evaluated
once per VM creation -- a warning would repeat for every guest of every
cycle while asking the operator to do nothing.
That severity policy is specific to the divert and does **not** carry
over to the reuse validation below: a wired host whose External switch
lost its uplink is an anomaly an operator has to act on, so it warns.

<a id="4220a755-0021"></a>

<a id="why-a-reused-external-vswitch-is-validated-before-it-is-handed-out"></a>

## Why a reused Hyper-V external switch is validated before it is handed out

A Hyper-V vSwitch object outlives its uplink binding across a host
reboot. `Get-VMSwitch -Name 'Yuruna-External'` can return a switch with
`SwitchType 'External'` and `AllowManagementOS $true` while the bridge
behind it forwards nothing -- the `vEthernet (Yuruna-External)` adapter
is gone, the host's IPv4 sits directly on the bare physical NIC, and
every guest attached to that switch boots with eth0 DOWN. The object's
survival is therefore no evidence that the bridge works, and reusing a
switch on existence alone hands every guest of every
subsequent cycle a dead port. `Initialize-YurunaExternalSwitch`
classifies a switch before it returns its name.

**The verdicts.** `Test-YurunaExternalSwitchUplink` is driver-private
to
[`framework/host/windows.hyper-v/modules/Yuruna.Host.psm1`](../framework/host/windows.hyper-v/modules/Yuruna.Host.psm1)
(callers outside that module resolve it through `Get-Command` and treat
its absence as `unknown`). It returns exactly one string:

| Verdict | Meaning | Treated as |
|---|---|---|
| `healthy` | switch is External, bound to an adapter that is Up, and its management-OS vNIC holds a usable IPv4 | OK |
| `unknown` | not evaluable: non-Windows, a probe cmdlet missing, a throw, no switch record, or an ambiguous binding | OK |
| `not-external` | the name is taken by an Internal/Private switch | degraded |
| `uplink-missing` | the switch carries no adapter binding at all | degraded |
| `uplink-down` | the bound adapter is present but its `Status` is not `Up` | degraded |
| `management-os-detached` | `AllowManagementOS` is `$true` but the switch has no management-OS vNIC | degraded |
| `management-os-unaddressed` | the management-OS vNIC exists but holds no usable IPv4 (APIPA / no lease) | degraded |

**Fail-open is a hard rule.** Anything the classifier cannot evaluate
yields `unknown`, never a degraded verdict -- a switch bound to a
Switch Embedded Team, an operator-renamed management vNIC, a host with
no `Get-VMSwitch` cmdlet. A false degraded verdict would demote a whole
healthy fleet to NAT; a false `healthy` costs one cycle of the failure
this validation exists to catch. Only positively-established faults
degrade.

`management-os-unaddressed` exists so the classifier and
`Wait-ExternalSwitchHostIpv4` cannot disagree: a switch whose vEthernet
sits at APIPA forwards nothing AND yields no seed address, so calling
it healthy would attach the guest to a dead bridge *and* bake an empty
host IP into its seed -- strictly worse for diagnosis than declining the
switch.

**What a degraded verdict does.** The switch name is not returned. Both
reuse branches return `$null`, which the eight `guest.*/New-GuestVM.ps1`
scripts already map to the built-in `Default Switch` (NAT + DHCP) --
the same fully-working topology every Wi-Fi host runs on every cycle.
Guests get no bridged LAN address, reach the host at the Default Switch
NAT gateway, and any LAN-facing service rides host port-forwarders.
Nothing is repaired and nothing is deleted: the switch object, and the
long-lived caching proxy / stash / pool control VMs still
attached to it, are left exactly as they are.

Two bounds on that substitution:

- `Default Switch` ships only with Windows client SKUs and an operator
  can delete it, so the fallback name is checked before it is used.
  `New-YurunaVM` throws on a switch name that resolves to nothing, which
  would turn a degraded network into a failed provision for every
  guest; when the Default Switch is absent the scripts warn and attach
  to whatever vSwitch the host does have (non-External first, then by
  name). Non-External ranks first because this path is normally reached
  on a host whose uplink Hyper-V refuses to bridge, and an External
  switch there hands the guest a vNIC with no carrier at all, while an
  Internal or NAT switch still yields a working address. A bridge with
  no carrier still creates and boots a VM, which is strictly better
  than not creating one.
- With several External switches present, the healthy ones are ranked
  deterministically (the one whose bound NIC carries the IPv4 default
  route first, then by name) instead of taken in enumeration order. If
  External switches exist but none is healthy, the function declines
  rather than creating another one: Hyper-V allows one External switch
  per physical NIC, so a blind create tears the original down and
  disconnects every VM on it.

**What the runner does.** A degraded host is a *running* host. The
cycle-start host-network gate classifies every External switch, warns
naming the switch, the verdict, and the remedy, and lets the cycle run;
guests land on Default Switch NAT and the cycle passes. The gate
refuses a cycle only on total loss -- no viable External path AND no
Default Switch address -- the one state in which every guest is
guaranteed to fail identically. Escalation goes through the runner's
existing consecutive-failure notification gate (`AlertArmed` /
`FailuresBeforeAlert` / `SuccessesBeforeRearm`), so a host that stays
degraded alerts once per streak rather than once per cycle. A guest
failure that coincides with a degraded host verdict is filed as
`host_network_degraded`, a class deliberately kept out of the
fast-retry and warm-resume allow-lists (retrying cannot fix a switch
with no carrier) and exempt from per-guest quarantine streaks (a host
fault produces the identical class on every network-touching guest, so
counting it would quarantine them all and leave a green dashboard over
a dead uplink).

**There is no automatic repair, deliberately.** Every remedy below
reconfigures a live vSwitch on a machine that is usually headless and
unattended, and the failure mode of getting it wrong is that the host
loses its own management path with nothing left running to restore it.
Yuruna detects and degrades; an operator repairs.

<a id="4220a755-0022"></a>

### Diagnosing the switch by hand

Read-only, safe to run at any time (substitute the switch name):

```powershell
Get-VMSwitch -Name 'Yuruna-External' |
    Format-List Name, SwitchType, AllowManagementOS,
                NetAdapterInterfaceDescription, NetAdapterInterfaceDescriptions
Get-VMNetworkAdapter -ManagementOS -SwitchName 'Yuruna-External'
Get-NetAdapter | Format-Table Name, InterfaceDescription, Status, LinkSpeed
Get-NetIPAddress -AddressFamily IPv4 |
    Format-Table InterfaceAlias, IPAddress, PrefixOrigin
Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' |
    Format-Table InterfaceAlias, NextHop, RouteMetric
Get-VM | Get-VMNetworkAdapter | Where-Object SwitchName -eq 'Yuruna-External'
```

The fingerprint of the object-outlives-its-binding state is: the switch
lists `SwitchType External` and `AllowManagementOS True`,
`Get-VMNetworkAdapter -ManagementOS -SwitchName` returns nothing, and
the host's IPv4 plus default route sit on a bare physical NIC
(`Ethernet`) rather than on a `vEthernet (...)` alias.

<a id="4220a755-0023"></a>

### Repairing the switch by hand

Run these **at the host console**, never over an SSH/RDP session that
rides the adapter being reconfigured.

- `management-os-detached` / `management-os-unaddressed` -- recreate the
  management vNIC. Setting a property to the value it already holds is
  a no-op, so toggle it:

  ```powershell
  Set-VMSwitch -Name 'Yuruna-External' -AllowManagementOS $false
  Set-VMSwitch -Name 'Yuruna-External' -AllowManagementOS $true
  ```

  The two halves carry different risk. The `$false` step is inert
  in this state -- there is no management vNIC left to remove, which is
  what the verdict says. The `$true` step is the one that re-plumbs the
  host's IP stack onto a new adapter, so it is the one to have console
  access for; see what a rebind costs, below.

- `uplink-missing` / `uplink-down` -- check the cable and the switch
  port first (`uplink-down` is often physical). Then rebind to the live
  NIC:

  ```powershell
  Set-VMSwitch -Name 'Yuruna-External' -NetAdapterName 'Ethernet' -AllowManagementOS $true
  ```

- `not-external` -- the preferred name is held by an Internal/Private
  switch. Confirm nothing is attached to it (the `Get-VM |
  Get-VMNetworkAdapter` line above), then remove it and let the next
  cycle create the External switch:

  ```powershell
  Remove-VMSwitch -Name 'Yuruna-External' -Force
  ```

  Removal is never automatic: nothing in the harness calls
  `Connect-VMNetworkAdapter`, so deleting a switch strands the vNICs of
  the long-lived service VMs with no code path back -- they have to be
  reattached by hand.

**What a rebind costs.** Any command that binds a physical NIC into a
vSwitch (or removes one that is bound) re-plumbs the host's IP stack:
Windows strips the address off the physical adapter and moves it onto a
`vEthernet (<switch>)` adapter that carries a fresh Hyper-V-pool MAC.
A DHCP reservation or firewall-profile classification keyed to the old
MAC no longer matches, **so the host can come back on a different
address -- or, if the new adapter gets no lease at all, on none**. The
NIC also drops for a few seconds while the binding changes. On a
single-NIC host that adapter is the only management path, which is
why this is an operator action with eyes on the console and not
something the runner does on its own.

<a id="4220a755-0024"></a>

## KVM host bridge netplan: identity pins

The generated netplan that moves the NIC onto the yuruna bridge
(`framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1`) carries three
identity/ownership pins so it behaves the same on every host:

- `renderer: networkd` on each stanza -- a global
  `renderer: NetworkManager` (standard on Ubuntu Desktop) would turn the
  definitions into NM keyfiles and fight the explicit NIC handoff to
  systemd-networkd.
- `macaddress:` pins the bridge's MAC to the NIC's so the upstream DHCP
  server re-issues the same lease (host keeps its IP; the operator's SSH
  session reconnects). Without it, `MACAddressPolicy=persistent` hands
  the bridge a generated MAC: the IP changes, and MAC-filtering DHCP
  setups issue nothing. Note `[NetDev] MACAddress` only applies at
  device creation -- the bridge must not already exist when the yaml is
  first applied.
- `dhcp-identifier: mac` -- networkd's DHCPv4 client defaults to a
  machine-id-derived DUID, so even with the cloned MAC a server keying
  leases on client-id would renumber the host.

<a id="4220a755-0025"></a>

## Host address stability, and what happens without it

A host that renumbers under DHCP strands every guest it provisioned. Guests
are seeded with the host's host-service address at `New-YurunaVM` time, and
nothing in the guest image can notice that the address has moved: the
host service is unreachable, and the GitHub fallback cannot stand
in for it when the framework repository is private.

Two independent things address this. Pin the address where the lab allows
it; the discovery path below is the safety net for the labs that do not.

<a id="4220a755-0026"></a>

### What an unpinned host costs the whole lab

A host that renumbers does not only strand its own guests. Every address it
leaves behind stays allocated on the DHCP server until that lease expires, so
an unpinned host spends the pool at a rate set by **the lease time, not by how
many machines are on the LAN**. One host renewing every 30 minutes takes about
48 addresses a day. Three of them will empty a `/24` in under two days on a
week-long lease -- while the same fault on a 20-minute lease recycles fast
enough to look healthy.

That asymmetry is why the check reads the *shape* of the changes rather than
their rate. A host renumbering on reboots and link events produces changes at
irregular intervals; a host whose DHCP identity is not being honored produces
them at one interval, repeated, because that interval **is** the renewal timer.
`Get-HostAddressChurnVerdict` ([Test.HostAddressBeacon.psm1](../framework/runner/modules/Test.HostAddressBeacon.psm1))
reports `renewal-churn` for the second shape at any period, so the verdict is
the same on a 20-minute lease and a week-long one.

When the pool does run out, the guests are what fail, and they fail in a way
that points away from the cause: `wget exit 4`, no IPv4 address on a
carrier-up interface, and a network diagnostic that can only list possibilities.
Nothing in that output names the host that consumed the addresses.

The pin and the observation are checked as a **pair**, by
`Get-HostAddressStabilityReport`, surfaced in `pwsh operate/Test-RunnerConfig.ps1`. A pin
the DHCP server ignores looks like a working pin from the configuration and
like no pin at all from the address log; only the pair separates "nobody pinned
it" (fix it here) from "it is pinned and the server does not care" (no pin will
help -- reserve or go static).

A third shape is read apart from those two. A client renews its lease at half
its length and rebinds before it ends, so a pinned host whose moves come one
lease length apart is one whose renewals never took effect: each lease ran out
and the next was a fresh allocation, whichever side dropped the renewals. On a
NetworkManager bridge the report reads the lease length (`dhcp_lease_time`)
from NetworkManager, and when the moves come within a tenth of it, it says the
renewals are not taking effect instead of blaming the server's handling of the
pin, and points at NetworkManager's `dhcp4` journal lines, which the host
diagnostic prints in its early-boot timeline section
([system-diagnostic.md](system-diagnostic.md#423ef7f5-000b)). Where the lease
length cannot be read (a systemd-networkd bridge, no nmcli, or a lease that
names no length), the pinned reading above stands.

<a id="4220a755-0027"></a>

### Pinning the host address

The bridge takes its MAC from the uplink NIC, so a reservation keyed on that
MAC is the durable fix -- the same recipe the cache VM uses
([Pinning the cache VM's IP](caching.md#pinning-the-cache-vms-ip-stable-mac--dhcp-reservation)),
applied to the host instead:

```bash
cat /sys/class/net/yuruna-br0/address     # the MAC to reserve
```

Create a one-time reservation for it on the LAN router. Where the router is
not yours to program, give the bridge a static address instead. On a
NetworkManager-managed bridge (Ubuntu Desktop, and any host whose netplan
was rendered to NM keyfiles):

```bash
nmcli con mod yuruna-br0 ipv4.method manual \
    ipv4.addresses 192.168.7.10/24 ipv4.gateway 192.168.7.1 ipv4.dns "8.8.8.8,8.8.4.4"
nmcli con up yuruna-br0
```

The netplan identity pins described above (`macaddress:`,
`dhcp-identifier: mac`) do the equivalent where the netplan/networkd path owns
the bridge. `New-YurunaBridgeViaNmcli` sets the same identity in the nmcli
spelling -- `ipv4.dhcp-client-id mac`, `ipv4.dhcp-iaid mac` -- alongside
`ipv4.dhcp-send-release yes`, which hands the address back when the profile
goes down instead of parking it until expiry.

Cloning the MAC is not enough on its own, on either path. It fixes the layer-2
identity while the DHCP client still identifies itself with a
machine-id-derived DUID, so a server keying leases on client-id renumbers the
host anyway -- the failure the `dhcp-identifier` line exists to prevent.

Both pins apply at profile creation, and nobody rebuilds a working bridge -- so
a host built before they existed would keep renumbering forever while the
remedy sat in this document. `pwsh operate/Test-RunnerConfig.ps1` therefore **applies**
it rather than printing it, through `Set-HostBridgeDhcpIdentity`. That check is
the runner's pre-cycle configuration check, so it runs on every host at every runner start.

Running it unattended is safe for one narrow reason: `nmcli connection modify`
writes the stored profile and does **not** reactivate it. The live connection
keeps its address, no interface goes down, and no remote session is dropped;
the setting takes effect at the next activation. An `nmcli connection up` would
be a different thing entirely, and a test asserts it is absent.

A netplan-managed bridge is reported, never changed: fixing that one means
rewriting `/etc/netplan` and running `netplan apply`, which re-plumbs the
host's IP stack -- an operator action with eyes on the console.

The unattended remedy needs root for one `nmcli` call, and
`framework/host/ubuntu.kvm/yuruna-bridge-pin.sudoers` grants exactly that call. The rule
spells out the whole argument vector rather than ending in `nmcli connection
modify yuruna-br0 *`: a trailing wildcard would permit any property on that
connection, including `ipv4.method`, `ipv4.addresses` and
`connection.autoconnect` -- enough to take the host off the network
permanently. Matching the exact vector grants the three identity properties
and nothing else, and it is the same vector `Set-HostBridgeDhcpIdentity`
builds, so a change to either has to be a change to both; a test holds them
equal. The neighboring `operate/lab/yuruna-churn.sudoers` grants `connection up`,
which does reactivate the connection. The two are separate grants on purpose,
and neither implies the other.

<a id="4220a755-0028"></a>

### When the address moves anyway

Identity is the constant, not the address. Each guest is seeded with two
coordinates DHCP cannot invalidate -- the host's `hostID`, and the
caching proxy machine's address, which is pinned by MAC reservation -- and
the seeded host-service address is treated as a **hint**.

When that hint stops answering, `yuruna-host-locate` asks the pool
aggregator on the cache VM where the `hostID` lives now, probes
the answer from the guest's own vantage point, and rewrites
`/etc/yuruna/host.env`, the `yuruna-host` alias in `/etc/hosts`, and
`wgetrc`'s `no_proxy`. Consumers keep reading `YURUNA_HOST_SERVICE_IP` and
never learn it moved. It runs at the top of every `fetch-and-execute` and on
a one-minute timer, so a step that runs for many minutes is covered too.

The directory it asks is kept current from the host side by a beacon that
announces on address change, on host-service start, and on a periodic
beat. Without that push, the aggregator learns a host's address only by
tailing the Squid access log -- which lags exactly when it matters, since a
host appears there only when it or its guests pull through the proxy.

Two properties are worth knowing:

- **A guest on a NAT network is already immune.** libvirt's `default`, the
  Hyper-V Default Switch and UTM's Shared mode all put the host at a gateway
  address no lease can move. The resolver is inert there by design.
- **A lab with no caching proxy machine has no directory.** Those guests keep
  the seeded hint and behave exactly as they did before this mechanism
  existed, so pinning the host address is the whole answer there.

<a id="4220a755-0029"></a>

### Surviving a move that lands mid-step

Repairing coordinates keeps a guest able to *find* the host. It does not help
the work that was already in flight when the address moved, and on a host whose
lease turns over every half hour that is most of a cycle's long steps.

Three things cover that, and they are independent.

**The failure is named correctly.** `ssh` reports its own faults as exit 255 and
passes anything else through as the remote command's status. A dropped transport
and a script that genuinely exited 255 are therefore identical in exit status,
and attributing both to the guest script sends an operator to read a script that
has often run perfectly. The stderr text separates them
(an authentication refusal and a rejected host key are 255 too, and are *not*
transport losses), and a dropped transport is reported as `network_timeout`,
which is the class warm resume acts on.

**The work outlives the session.** A detached step runs its payload under a
supervisor on the guest; the output accumulates in a file, and a reconnect
attaches and resumes the stream from the last complete line rather than
re-running the command. This is what makes a step recoverable when its payload
is *not* safe to run twice -- one that seeds records and then asserts counts over
them, where a second pass fails on its own assertion and names that instead of
the transport. See
[Surviving a dropped session](test-sequences.md#surviving-a-dropped-session).

**Discovery answers from what is current.** A guest that renumbers leaves its old
address in the host's neighbor cache under the same MAC, aged to `STALE` but
still present, so the table routinely holds two addresses for one guest.
Candidates are ranked by how recently the kernel confirmed them; the guest agent,
which reports what the guest holds now over a channel carrying no IP, is asked
before the caches; and the address SSH last authenticated to is used as a last
resort before dialing a bare VM name. The neighbor sweep also falls back to the
last prefix the host held, so it still works during the seconds between leases --
which is exactly when it is needed.

<a id="4220a755-002a"></a>

### Knowing whether any of it was exercised

A cycle that passes on a renumbering host is only evidence that the harness
survives instability if instability happened while it ran. Each address change
is timestamped into `runtime/hostaddress.changes.ndjson`, and the number falling
inside a cycle is recorded on its `cycle_end` event as
`hostAddressChangesDuringCycle`; each re-attach is a `guest_run_reattach` event.
Pairing the two shows which steps were in flight when each change landed.

If the lease is too long for the test, `operate/lab/Start-HostAddressChurn.ps1` starts
renewals at regular intervals. The script needs permission to activate the connection.
Without this permission, it does not start.

`operate/lab/yuruna-churn.sudoers` permits only two commands for one specified connection.
The first command gets the version to test permissions. The second command activates the
connection. A wildcard such as `nmcli *` would also permit `nmcli connection modify`,
`nmcli connection delete` and `nmcli device disconnect`. These commands can disconnect the
host permanently. A renewal usually disconnects it for only one second.

<a id="4220a755-002b"></a>

### Diagnosing it

From inside a guest, `framework/automation/Test-HostServiceEndpoint.ps1` reports whether
`host.env`, the `yuruna-host` alias and the live service agree. A stale
name-to-address mapping is called out explicitly.

From the host, `runtime/ipaddresses.txt` is refreshed by the beacon on every
change; if it disagrees with `ip -4 addr`, the beacon is not running and the
pool's view of this host is as old as the file.

<a id="4220a755-002c"></a>

## Host coordinate resolution

<a id="4220a755-002d"></a>

### Defining yuruna host locate lib

A guest is seeded with the host's host-service address at `New-YurunaVM` time
and nothing refreshes it, so a host that renumbers under DHCP strands
every guest it provisioned: the host service is unreachable at the baked
address, and every consumer of `YURUNA_HOST_SERVICE_IP` -- the framework's
fetch path and the project's own scripts alike -- builds URLs at a host that
is no longer there. Short non-sticky leases make that the normal case in a
lab whose DHCP server is the site router.

[framework/automation/yuruna-host-locate.sh](../framework/automation/yuruna-host-locate.sh)
(and its Windows peer `Resolve-YurunaHostAddress.ps1`) is an indirection the
consumers never see. Identity is the constant on both ends: the host is
named by its `hostID`, persistent across reboots, reimages and address
changes, and the directory that resolves it lives on the caching proxy
machine, whose address is pinned by MAC reservation and is therefore the
one coordinate a guest can be born knowing. Both are seeded as **facts**;
the host service address is seeded as a **hint**.

Nothing here throws. A guest that cannot resolve ends up exactly where it
would have been -- the caller degrades on a return code, and
`fetch-and-execute.sh` deliberately falls through to its existing
unreachable diagnostic rather than short-circuiting, so one place still
explains a dead host. The resolve path is bounded rather than instant:
when the baked coordinate is dead the directory is re-asked a few times
over some seconds, because a guest that starts looking at the moment the
host renumbers is racing the same change the directory is still learning.
That wait is paid only by a caller whose other option is to fail.

**Seeding the two identities.** `New-CloudInitUserData` defaults
`YURUNA_HOST_ID_PLACEHOLDER` and
`YURUNA_CACHING_PROXY_SERVICE_IP_PLACEHOLDER` centrally, for the same
reason it defaults the base64 script bodies: every seed wants the identical
answer, and a per-caller copy is a per-caller chance to seed a guest that
cannot find its way home. A caller with a better answer still wins -- the
service-VM seeds pass a `hostID` they already resolved. Both are read from
the ambient environment rather than through the harness modules that own
them, keeping the leaf dependency-free, and empty is a supported outcome:
a lab with no pool directory seeds empty values and its guests behave as
they did before the indirection existed.

**Why Windows needs it most.** The seed ISO carrying
`Initialize-WindowsGuest.ps1` is burned *before* Windows Setup runs, and
Setup takes longer than a short lease -- so the address written into it can
already name a host that has moved by the time the guest first reads it.
An address cannot be the contract when the medium carrying it outlives its
validity. The generated bootstrap therefore does the coordinate work
unconditionally and gates only the git-credential work, runs the resolver
once at first logon before anything reads the coordinates, and registers a
SYSTEM scheduled task (`AtStartup` plus a one-minute repetition) to keep
them true. The resolver itself is seeded, never fetched: it decides *where*
the guest fetches from, so it must arrive over the same trusted channel as
the answer file rather than over the network it exists to repair.

On UTM the split is visible per network mode: under Shared (VZ NAT) the
host answers at a gateway address no lease can move and the seeded address
stays true on its own; under Bridged the guest takes a LAN lease alongside
the host, which is the case the resolver exists for.

<a id="4220a755-002e"></a>

### Defining host locate file targets

`YURUNA_HOST_ENV_FILE`, `YURUNA_HOSTS_FILE` and `YURUNA_WGETRC_FILE` name
the three files that carry the host's address into the guest's runtime.
They are overridable only so a test can drive the persistence against a
fixture tree; unset, they are the real paths and behavior is identical.

**The wall-clock caps are backstops, not budgets.** Every request this file
makes is a LAN round trip that completes in milliseconds when the peer is
up, so the timeouts exist for an unreachable peer, not for the normal path.
`YURUNA_LOCATE_PROBE_TIMEOUT` is the tightest because it is paid on *every*
call including the happy path, where it is pure overhead;
`YURUNA_LOCATE_QUERY_TIMEOUT` is paid only when the host has actually
moved, and a second of latency there is cheaper than a failed cycle.

**The retry knobs size a race, not a flaky link.** The directory learns the
host's new address from the host itself, so a guest that starts resolving
at the instant of a renumber can be told the address that just died -- both
ends are racing the same change. `YURUNA_LOCATE_RETRY_ATTEMPTS` and
`YURUNA_LOCATE_RETRY_DELAY` space a few re-asks over roughly ten seconds to
cover that gap, against a cycle that otherwise ends; they are overridable so
a test can exercise the loop without paying the wall clock.

`YURUNA_LOCATE_DIRECTORY_PORT` is fixed rather than derived from the seed:
the port is a property of the pool-aggregator-service unit, not of this
guest's provisioning, so a guest seeded before a port change still asks the
right place. `YURUNA_LOCATE_MAX_BYTES` bounds a directory read because the
pool view grows with the member count and this parse runs during bootstrap
on a guest with no tooling installed -- a bounded read keeps a pathological
(or hostile) body from becoming this guest's problem.

<a id="4220a755-002f"></a>

### Defining host locate http

`__yhl_http_get` is one bounded, proxy-free GET to stdout, non-zero when the
peer did not answer. `--no-proxy` / `--noproxy '*'` are load-bearing: the
caching proxy and the host are both on the LAN and both already sit
in the guest's `no_proxy` list, but a project script that exported its own
`http_proxy` would otherwise route this through Squid and cache an address
lookup. An address lookup is the one answer in this framework that must
never be served from a cache -- the whole point is that it changes, which is
also why the aggregator sets `Cache-Control: no-store` on the answer.

wget is tried first because it is what the rest of the fetch path uses;
curl second because Amazon Linux ships curl and not always wget. Neither
being present returns non-zero rather than reporting an error: it is a
resolvable state, and the caller degrades. The response is truncated at
`YURUNA_LOCATE_MAX_BYTES` through `head -c`, and the return code is taken
from `PIPESTATUS[0]` so the fetcher's own status is reported rather than
`head`'s, which succeeds whatever the transfer did.

`__yhl_livecheck` layers the single question that decides everything else
in this file -- does a host service answer at this base URL -- onto that
primitive, discarding the body and keeping only the verdict.

<a id="4220a755-0030"></a>

### Defining host locate plausible

A directory answer is a claim from another machine about where a third
machine lives, so `__yhl_plausible` refuses an address that is wrong on its
face before a probe is spent on it. The two forms that matter are loopback
and link-local: both would resolve *locally* and appear to work while
pointing at nothing -- loopback at this guest itself, link-local at whatever
answers first on the segment. A probe cannot tell those apart from a real
host, so the rejection has to happen before the probe, not after it.

The check also requires an `http://` or `https://` scheme and a nonempty
host part, and rejects `0.0.0.0` and the multicast range `224.` - `239.`,
which name no single machine at all. The host part is peeled with parameter
expansion rather than a parser because this runs during bootstrap with no
tooling installed.

The Windows peer applies the same rule set through `System.Uri`, so the two
implementations accept and reject the same answers -- a guest that adopts an
address its sibling would have refused is a divergence that could only be
diagnosed on one platform.

<a id="4220a755-0031"></a>

### Defining host locate directory read

`__yhl_query_directory` asks the pool aggregator where this `hostID` is now.
It deliberately does **not** use `/go/host`, which answers the same question
in one 302: that route mints a short-lived control proof into the redirect
fragment, and a guest holding a control proof for its own host is exactly
the capability the host service's control-route authentication exists to
deny. The read routes used here mint nothing.

Two routes are tried in order. `/api/v1/host-address?hostID=` answers one
host in a body small enough to parse with certainty, and 404s for a host the
pool does not know -- so the guest can tell "the pool has never heard of this
host" from "the pool says it is nowhere", and only the first is worth
falling back for. `/api/v1/pool-status` predates it and is the compatibility
leg: a guest carrying this file still resolves against an aggregator that
has never heard of the narrow route, which is what lets the two sides ship
independently.

**Parsing without jq.** Nothing is installed yet at bootstrap, so the
fallback leg splits the payload on `{` and treats each fragment as one flat
object. That split is what keeps a host's own `hostID` distinct from the
`hostID` carried inside that host's nested `status` object -- a nested object
ends its parent's fragment. Both keys must land on the *same* fragment for
the match to mean anything, so the `hostID` is required and the `baseUrl` is
taken from that line alone. The aggregator holds up its end by keeping
`hostID` and `baseUrl` adjacent and ahead of anything nested in `hostView`;
reordering those fields silently breaks this parser.

If the shape ever changes in a way this cannot read, the function finds
nothing and the caller degrades to the seeded hint. A wrong address is the
one outcome that must not be possible here, so silence is the safe failure.

<a id="4220a755-0032"></a>

### Defining host locate persist

The resolved address is written into three files, each write independent and
best-effort. Best-effort is the point, not a shortcut: a guest with a
read-only `/etc`, or one whose sudo is gone, has still resolved the address
correctly in memory, and the export the caller receives is what unblocks the
step it is running right now. Failing the resolve because a file could not
be written would trade a working step for a tidy file system.

`__yhl_install_file` moves a staged temp file over its destination directly
first -- the elevation is not always needed, and a process that can already
write the file should not shell out to ask -- then falls back to `sudo -n`.
The `-n` is what makes this safe: the resolver runs unattended, on the
bootstrap path behind a console the host is watching and on a timer with no
console at all. A prompting `sudo` there would not fail, it would **hang**,
holding the step open until the watchdog kills the cycle. Refusing to ask is
the only safe form of asking here.

- `host.env` is rewritten in place, substituting only the two coordinate
  lines, so the file keeps whatever else it carries -- repo, ref, `hostID`,
  cache address.
- `/etc/hosts` removal is **line**-based, matching `Set-HostAlias` on the
  host side: a line mapping `yuruna-host` is dropped whole, including any
  aliases that shared it, so the two implementations cannot disagree about
  what "replace the mapping" means.
- `wgetrc`'s `no_proxy` is belt-and-braces for the one file that names an
  address. The environment's `no_proxy` already covers the RFC1918 ranges,
  but a single stale literal here sends a plain `wget` at the host through
  Squid, which then caches a host-service response.

<a id="4220a755-0033"></a>

### Defining host locate entrypoint

`yuruna_host_locate` exports `YURUNA_HOST_SERVICE_IP` / `_PORT` and
returns 0 when they are known-good; it returns 1 when they could not be
established, which the caller must treat as "behave as though this file did
not exist".

**Probe-first ordering is what keeps this affordable.** On the
overwhelmingly common path the baked coordinate is still correct, the
directory is never consulted, nothing is written, and the whole call costs
one LAN round trip -- which is why it is safe in front of every
`fetch-and-execute` and on a one-minute timer. Its variables are `local`
because `fetch-and-execute.sh` *sources* this file, and anything left
unscoped would land in the caller's shell.

Both coordinates of the indirection are required before the directory is
asked. A guest imaged before this file existed carries neither, and a lab
with no caching proxy machine has no directory -- in both cases the honest
answer is that this guest cannot re-resolve, and the caller's existing
unreachable path is the right one.

**Every candidate is confirmed from the guest's own vantage point.** The
directory reports where *it* reached the host; this guest may sit on a
different segment, and an address that does not serve this guest is not an
improvement on the stale one it would replace. The same check is what makes
re-asking worthwhile -- a stale answer fails it too, so the loop keeps asking
until the directory has caught up with the renumber. A base URL that carries
no port defaults to 80, and the move is announced on stderr naming the old
coordinate, the new one and the directory that supplied it, so a log makes
the repair visible.

**Sourcing versus executing.** Sourcing defines the function and does
nothing else, which is what `fetch-and-execute.sh` needs; the
`BASH_SOURCE`/`$0` guard runs it when the file is executed, which is the
refresh unit's entry point. That unit is ordered `Before=network-online.target`
and after whichever wait-online service the image ships, so anything in the
guest that waits on the network-online barrier never reads a stale address --
and it achieves that without naming a single consumer, which is the whole
point of the indirection. `Type=oneshot` because no state carries between
ticks and a oneshot cannot wedge, with `TimeoutStartSec=30` as the backstop
for the day one of the internal bounds is not honored. Windows guests get
the same cadence from a SYSTEM scheduled task instead.

<a id="4220a755-0034"></a>

## The yuruna-run supervisor

<a id="4220a755-0035"></a>

### Defining yuruna run supervisor

[framework/automation/yuruna-run.sh](../framework/automation/yuruna-run.sh) is the guest-side
start-or-attach supervisor behind a detached step. An SSH session dies when
either endpoint's address moves under it, and the command it was running
dies with it -- all the host sees is `ssh`'s own exit 255, which says nothing
about whether the payload succeeded, failed, or is still going. The obvious
repair, re-running on reconnect, is available only to a payload that is safe
to run twice, and the payloads that most need recovering are not: a script
that seeds records and then asserts counts over them fails its own assertion
on the second pass, and names that instead of the transport that caused the
re-run.

This turns the reconnect into an **attach**. The payload runs detached, its
output accumulates in `out.log`, and every invocation -- the first and each
reconnect after it -- streams that file from a caller-supplied line offset
and reports the payload's real exit status once one exists. Invocations are
idempotent on the token: start if it is not running, attach if it is.

stdout carries payload bytes **only**. Every diagnostic goes to stderr,
because the host counts stdout lines to know where to resume, and a
supervisor line on stdout would both corrupt that count and land in the
transcript the OCR and checkpoint scanners read.

<a id="4220a755-0036"></a>

### Why the run directory is scoped to the boot id

The run directory is `${TMPDIR:-/tmp}/yuruna-run/<token>.<boot>`, keyed on
the first eight characters of `/proc/sys/kernel/random/boot_id` and not on
the token alone. Guests here are restored from disk snapshots ten times a
cycle, and a snapshot taken while a run was in flight carries that run's
directory -- `pid`, `out.log` and all -- back onto a machine where the process
it names does not exist, and where that pid may since belong to something
unrelated.

Without the boot component, the next attach on that token would find a
directory already claimed, holding a pid it cannot trust: dead, and the
attach declares the run vanished; reused by an unrelated process, and it
streams a file that will never grow again until the step's budget is spent.
Either way the payload never runs. Scoping on the boot makes the restored
corpse invisible -- the token/boot pair has no directory, so the
caller wins the claim and starts a clean run. `noboot` is the fallback when
the file is unreadable, which degrades to token-only scoping rather than
failing.

<a id="4220a755-0037"></a>

### Why `mkdir` is the claim

Which caller starts the payload is decided by whether its `mkdir` of the run
directory succeeds. That one call is the whole concurrency story: it either
creates the directory or fails, atomically, with no window in which two
callers both believe they are the starter. A test-then-create -- stat the
directory, create it when absent -- has exactly that window, and two
supervisors running the same payload against the same `out.log` is precisely
the double execution this script exists to stop.

Losing the `mkdir` is not an error, it is the ordinary attach path: a
reconnect after a dropped session always loses it, logs
`YURUNA_RUN_ATTACH`, and goes straight to streaming from the caller's line
offset. The only genuine failure is losing the race and then finding no
directory there at all, which means the base path is not writable rather
than that someone else claimed it; that is reported as exit 74 instead of
being treated as a reason to start a second copy.

<a id="4220a755-0038"></a>

### Why a run directory is never removed

Nothing in this script removes a run directory. It is created once and from
then on only gains files, which makes the `mkdir` claim monotonic: no later
invocation can win a token that has already been claimed, whatever it
concludes about the state of the run.

The temptation is to clean up on a terminal verdict -- a missing `--cmd-b64`,
a command that is not valid base64, a run judged dead because its pid is
gone. Every one of those hands the token back, and the next attach then
starts a **second copy** of a payload that may still be running. For a
script that seeds records and then asserts counts over them, that is the
same double execution the whole mechanism exists to prevent, arrived at from
the other direction: the verdict was about this invocation's ability to
proceed, never proof that no payload is alive.

So a terminal verdict is recorded as a status instead. `yr_terminate` writes
it to `status.tmp` and renames it into place, so no reader ever sees a
half-written status, and every later attach reads that value, reports it,
and runs nothing. Reclaiming the space is left to the boot-scoped directory
going away with `/tmp`.

<a id="4220a755-0039"></a>

### Why the claim is confirmed before it is used

`mkdir` is decided by exactly one caller on any POSIX file system, and the
tiebreak that follows it is the belt to that brace. Every winner appends its
pid to `claim` and settles briefly; only the process whose pid is the first
line of that file goes on to start the payload. A second winner logs
`YURUNA_RUN_CLAIM_YIELD` and falls through to the attach path, so even a
directory creation that somehow admitted two winners still yields one
runner.

The cost is one append and a fifth of a second, on the start path only, paid
once per step. What it buys is the guarantee everything else rests on -- a
payload that seeds records and asserts counts over them must run once or not
at all -- and "the file system promised" is a thin thing to rest that on when
the check is this cheap. It also makes the property testable rather than
assumed: on a file system whose `mkdir` is not atomic, the claim alone would
admit two starters, and the tiebreak is what keeps a double winner from
becoming a double run.

<a id="4220a755-003a"></a>

### Why the payload gets its own process group

Inside the detached runner, `set -m` puts the payload in a process group of
its own, with `$!` as the group id, which is recorded in `payload_pgid`. Two
things depend on that.

The budget watchdog signals the whole **group** -- `SIGTERM` to `-PGID`, then
`SIGKILL` thirty seconds later -- so a payload that backgrounds `helm`,
`kubectl` or a build does not leave those running into the next step.
`timeout(1)`, and any kill aimed at the payload's pid alone, reach only the
direct child. `--cancel` uses the same recorded group id for the same
reason. And the runner sits **outside** that group, so the signal does not
take down the one process whose job is to record the exit status; a budget
kill therefore comes back as a status the host can attribute to the budget,
not as the vanished-run report the supervisor emits when no status is ever
written.

Session detachment is a separate concern: `setsid` (or `nohup` where
util-linux is absent) keeps the SSH hangup from reaching the runner. Neither
path changes how the payload is bounded or reaped -- that comes from `set -m`
in the runner either way.

<a id="4220a755-003b"></a>

### Why the replay counts only complete lines

Replay is by complete lines only, on both ends. `wc -l` counts newlines, so
`yr_drain` emits whole lines and advances its cursor by exactly those, and
the host banks stdout only up to its last newline and advances its resume
offset by the same count. A half-written trailing line is neither emitted
nor counted; the next attach re-sends it whole.

Emitting it would put the two ends permanently out of step. The host would
count the fragment as delivered and ask to resume past it, and the rest of
that line would be lost from the transcript the failure-pattern matcher and
the retry-marker parser read -- dropping exactly the markers those consumers
exist to match on, and splitting them mid-token so no later pass recovers
them.

The rule has one exception, at the end. Once `status` exists nothing more
can be appended, so a final byte that is not a newline is a complete line
the payload merely failed to terminate; the supervisor appends the newline
itself before the last drain, so that line is delivered rather than held
back forever by the complete-lines rule.

<a id="4220a755-005f"></a>

## The yuruna-web-browser launcher

<a id="4220a755-0060"></a>

### Defining the yuruna-web-browser launcher

[framework/automation/yuruna-web-browser.sh](../framework/automation/yuruna-web-browser.sh)
starts, holds and stops the headless browser of a web session in the guest.
Like the run supervisor it is never installed: the host sends its text inside
the ssh command, so a guest restored from an old snapshot still runs the
current launcher.

- `start` creates the session folder, starts the browser detached from the
  ssh session with its DevTools endpoint on a port the browser picks, and
  returns once that endpoint is written.
- `hold` keeps the browser of a session while its stdin lasts; when
  the input ends it stops the browser and removes the session folder.
- `stop` ends one session, or with `--all` every session of the guest
  account, and removes their folders.

Each verb writes exactly one result line, `YURUNA_WEB_BROWSER <json>`, on
stdout: whether it succeeded, the event or the refusal kind, and for `start`
the port, the endpoint path and the process identity. Every diagnostic goes to
stderr.

<a id="4220a755-0061"></a>

### Why the tunnel holds the browser

The remote command of the host's tunnel is `hold`, so the browser lives exactly
as long as the tunnel's input. An owner that dies, a dropped connection and an
orderly close all end that input, so each of them ends the browser and removes
its folder, and no state is left on the host. A tunnel opened with `ssh -N`
would have no remote command to tie the browser to, and it would outlive an
owner that was killed.

On the host, [`Test.WebSession`](../framework/runner/modules/Test.WebSession.psm1)
uses the SSH tunnel to reach the browser's DevTools endpoint. Its registries
retain one session per VM and a generation counter across forced imports of
the web and SSH modules. A script block or PowerShell class instance would
retain a dependency on the module that created it, so the session stores only
data and .NET objects. Unloading a module leaves the tunnel open for its owner.

<a id="4220a755-0062"></a>

### Why the session folder is short and under /tmp

The browser binds a socket below its temporary folder and stops at start when
that path is longer than a socket address may be, so the base folder is
`/tmp/yuruna-web-<uid>` whatever `TMPDIR` says and a session id has at most
sixteen characters. The session folder holds the browser profile, the
temporary folder and the home folder, so one removal takes everything the
browser wrote. The first eight characters of the boot id are part of its name,
which separates folders that a guest restored from a snapshot or a reboot left
behind from the session of the running boot.

<a id="4220a755-003c"></a>

## Driving a guest over SSH across an address change

<a id="4220a755-003d"></a>

### Why a proven address is remembered

Every rung of address discovery is a *report* about the guest -- the guest
agent's, the lease database's, the kernel neighbor cache's -- and each rung
can decline. A proven address is different in kind: `ssh` completed a key
exchange with the guest there, so it was true rather than reported. That is
why the memo is the last word in discovery and not the first. It does not
prove the address is current, and it is consulted only after every rung has
declined, where the alternative is dialing the bare VM name and failing
inside `getaddrinfo` -- a resolver error that names nothing about the real
fault, and one no guest-side change can fix. A renumbering host is exactly
where the other rungs go quiet, because the neighbor sweep needs a host
prefix the host is in the middle of changing.

Three properties keep the memo honest. It is banked on any exit other than
255, not only on success: an exit from the far end proves the session was
established, and banking only on success would forget the address precisely
on the runs that go on to need it. It is age-bounded (30 minutes by
default) because VM names are reused every cycle, so an entry with no expiry
would offer an address from a guest generation ago. And it is cleared
outright on a snapshot restore, where the identity-to-address binding is
known to be broken rather than merely suspected.

The table is anchored in the global scope for the same reason as the guest
SSH user overrides: the harness re-imports this module with `-Force`
mid-cycle, and a memo wiped at that moment is empty exactly when a renumber
is in progress.

<a id="4220a755-003e"></a>

### Why a detached step is bounded by a deadline

Detached mode changes what an attempt costs, so it cannot reuse the
non-detached retry accounting. A re-run may have the full `timeoutSeconds`
because it starts the work over. An attach may not: the payload has been
running on the guest the whole time the session was gone, and the step's
budget has been draining with it. Giving each attach a fresh full budget
would let a step declared at 1800 s occupy an hour and a half across three
reconnects, and the cycle's own schedule has no defense against that.

So the deadline is computed once when the call starts, and every attach is
bounded by what is left of it rather than by a per-attempt figure. The
inverse bound is deliberately absent: the number of reconnects is limited
only by the deadline, because on a host renumbering every ten minutes a
fixed small retry count is the thing that runs out first, and it would
abandon work that was still healthy. Each attach keeps a 30 s floor so a
reconnect is never started with no time to say anything.

When the deadline passes while reconnecting, the step reports the timeout
with everything already streamed, and says the guest may still be running
the payload -- the host stopped watching, which is not the same as the work
having stopped.

<a id="4220a755-003f"></a>

### Why the supervisor status outranks `ssh`

The supervisor's contract gives the harness two separate channels: payload
bytes on stdout, the supervisor's own markers on stderr. The harness relies
on that split in both directions. Only *complete* lines of stdout are
banked, and the resume offset advances by exactly those, so a partial
trailing line is dropped and re-sent by the next attach -- which is what
keeps the two ends from drifting apart on where the transcript resumes.

The `YURUNA_RUN_EXIT` line on stderr is the authority on how the payload
ended. `ssh`'s exit code describes only the session, and the two disagree
in exactly the case that matters: a payload that genuinely exits 255 is
indistinguishable from a dropped transport by exit code alone. When the
marker is present the question is settled and no reconnect is owed,
whatever `ssh` reported -- reconnecting there would attach to a run that had
already finished and re-decide a verdict the guest had already given.

One reserved status is carried through rather than treated as a payload
failure: a run that disappeared before recording an exit status is reported
as lost, with a preface saying the output is everything it produced. That
is a different fault with a different owner than a script that ran and
failed.

<a id="4220a755-0040"></a>

### Why a started run with no exit is a lost session

The supervisor sends a start or attach line before it sends output.
If you see that line without an exit line, the session stopped while
the script was in operation. The missing exit line identifies a loss
of the connection independently of the messages from `ssh`.

That inference is worth more than the client's wording, and it is available
only on the detached path. The call sites run with `LogLevel=ERROR`, so
the client's own explanation is frequently absent altogether; classifying on
the text alone reported a step whose payload was merely mid-wait as the
guest script failing, and attempted no reconnect. A non-detached session
has no such witness and must still fall back to matching the client's
wording, which is why the two paths classify differently.

The classification reads the supervisor's stream alone, never the combined
output. Payload bytes arrive on stdout by the supervisor's contract, so
merging them in buries a one-line client message under kilobytes of
provisioning output -- and the rule that treats a silent 255 as a transport
loss can then never fire at all, because the output is never empty.

<a id="4220a755-0041"></a>

### Why detached is the default for fetched scripts

`sshFetchAndExecute` carries long provisioning payloads, and the common
shape of those payloads is a script that seeds records and then asserts
counts over them. Such a payload cannot be re-run against the state it has
already changed: a second pass fails on its own assertion and names that
instead of the transport that forced the retry, sending an operator to read
a script that was healthy. Detaching makes the payload outlive the session,
so an address change costs a re-attach instead of the step, and
repeat-safety stops being a precondition for surviving one. That is why the
default here is the opposite of `sshExec`'s, which runs whatever the YAML
names and therefore cannot assume anything about repeating it.

The run token is derived from the step's coordinates -- sequence file, step
number, VM -- rather than generated per call, and that is load-bearing
twice. A reconnect inside the step attaches to the same run instead of
starting a second copy of the payload; and a warm resume that re-enters the
step on a guest that is still up attaches to work already in flight rather
than restarting it.

`transportRetries` is ignored while detached, since attaching needs no
judgment about whether the payload is safe to repeat. `detach: false`
opts a step out.

<a id="4220a755-0042"></a>

## Finding a guest's address on KVM

<a id="4220a755-0043"></a>

### Why neighbor entries are ranked, not taken in order

The host's neighbor cache is not a map from MAC to address -- it is a
map from address to MAC, and nothing evicts the old row when a guest
renumbers. The entry the guest has left ages to `STALE` and sits there
alongside the new one, so `ip -4 neigh show` routinely holds two
addresses for one guest MAC. Taking the first matching line returns
whichever the table's order happens to yield, and half the time that is
the address the guest no longer answers on -- a lookup that succeeds
loudly and connects to nothing.

`Get-KvmNeighborIP` collects every row carrying the wanted MAC and
orders them by how recently the kernel confirmed the entry:
`REACHABLE` first (verified within the last few seconds), then
statically configured `PERMANENT`/`NOARP`, then the in-flight
`DELAY`/`PROBE` states, then `STALE`, which asserts only that the
mapping was true at some point. `FAILED` and `INCOMPLETE` are dropped
entirely: the kernel is publishing no link-layer address for them, so
they carry nothing to return.

A tie can only be stale-versus-stale, since the kernel keeps at most one
`REACHABLE` entry per address. Two stale rows carry no information to
choose between, so the tie is broken by asking -- one bounded `ping -c 1
-W 1` per tied candidate, first reply wins, falling back to the
highest-ranked row when none answers.

Reading the table directly is also why this rung exists next to `virsh
domifaddr --source arp`. libvirt matches the same table but sees an
entry only while a link-layer address is published for it, so a guest
that is up and serving traffic vanishes from that source for as long as
its entry sits in `FAILED` or `INCOMPLETE`.

<a id="4220a755-0044"></a>

### Why the sweep remembers the last known prefix

Both `--source arp` and the neighbor rung are passive reads of a cache
that decays, and nothing in a normal cycle makes a guest talk to this
host often enough to keep its entry alive. `Update-GuestNeighborCache`
is the active half: one bounded ICMP sweep of the host's own subnet,
whose replies are irrelevant -- the point is the ARP exchange each probe
forces, which is what lands in the table the next read consults.

The subnet to sweep comes from the host's own default-route IPv4, and a
host between leases has none for a few seconds; `Get-HostIPv4Prefix`
answers with nothing. Treating that as a reason to skip the sweep gets
the timing exactly backward: a host that just renumbered is precisely
when the guest's neighbor entry has gone stale and a lookup is about to
fail. The subnet does not move when the address within it does, so
`$script:LastKnownHostPrefix` carries the last prefix this host held
forward and the sweep runs against it, turning "no prefix, no sweep, no
address" into a sweep that answers. Only a host that has never been seen
with an address declines.

The prefix is read rather than assumed for the same reason it is
width-checked: the sweep is defensible on a `/24` and nothing wider. At
`/16` it is 65k probes across the operator's LAN, which is a scan, not a
lookup. Two cheaper guards sit ahead of it -- a per-VM cooldown, so a
polling caller cannot turn its poll interval into a sweep interval, and
a running-state check, so a stopped or absent domain never pays.

<a id="4220a755-0045"></a>

### Why the guest agent is asked first

`Get-VMIP` runs an ordered ladder -- agent, lease, arp, neighbor cache,
neighbor cache after an active refresh -- and the first rung to produce
an address ends it. That first-answer-wins shape is what makes the order
load-bearing: a rung that answers *wrongly* ends the ladder just as
surely as one that answers correctly, so the rung most likely to be
confidently wrong must not go first.

The lease database and the ARP/neighbor table are both records of what
was true earlier. On a guest that has just moved they do not fall silent
-- they still hold the address it left, which is the worse failure,
because it produces a plausible target that refuses connections instead
of a `$null` the caller can narrate. The agent asks the guest what
addresses it holds right now, over a virtio-serial channel that carries
no IP and therefore cannot itself be broken by the renumbering this
ladder exists to survive.

It is a preference, not an authority. The channel needs a
`qemu-guest-agent` that has finished starting, so it is absent for the
whole boot window after every snapshot restore -- which is when a cycle
does most of its address lookups. The cache rungs stay beneath it
unchanged for that window. Which rungs can answer at all is a property
of the host, not of this code: `lease` needs libvirt to be the DHCP
server, so it is silent for a guest on a bridge-forward network with no
`<dhcp>` element. Where both agent and lease are silent, the arp and
neighbor rungs are the whole of discovery.

<a id="4220a755-0046"></a>

### Why a MAC sweep is spent only on a failed bring-up

Address discovery is the step that fails first, and it can fail without the
caller ever probing the service it came for: a guest whose lease this host
cannot see -- a bridged guest on a hypervisor that keeps no lease file for it,
carrying no guest agent -- is invisible to every rung above while serving its
peers normally. A wait can then spend its entire budget on nothing.

The VM bundle's MAC is the identity that survives that. Matching it costs ICMP
sweeps of every candidate `/24` until one answers or their budgets run out,
measured at about two minutes when the cheap lookups have nothing to offer.
That is far too expensive to repeat on a poll, so it is not part of the ordinary
ladder at all.

It is spent in exactly one place: on a bring-up that has already failed, where
the alternative is reporting a healthy daemon as a failed one, and where two
minutes is cheap against the run that is otherwise about to be called a failure.
An address it recovers is also worth naming in the failure line, since a reader
comparing the guest's own address against the ones this host dialed cannot rule
out a candidate that was never printed.

<a id="4220a755-0047"></a>

## Proving the lab survives address churn

<a id="4220a755-0048"></a>

### Why churn is injected rather than waited for

A canary host proves nothing on a quiet network. If the harness
waits for the site router to renumber it, the evidence becomes a matter
of luck -- the lease is what it is, the changes fall where they fall, and
a green cycle may only mean the run happened to sit inside a calm half
hour. `operate/lab/Start-HostAddressChurn.ps1` drives the renewal instead,
so "this cycle passed through N address changes" describes the harness
rather than the router's mood. The 780-second default puts three or more
renewals inside a typical ~50-minute cycle without landing on the cycle's
own boot windows.

What it can force is a fresh lease negotiation, not a fresh address: the
DHCP server still decides. A server that hands back the same address
yields an honest "no change" line, and that outcome is reported rather
than retried -- hammering until the address finally moves would
misrepresent how much churn the cycle actually met, and surviving a
renewal that keeps the address is a legitimate case too. Only real
changes reach the beacon's `runtime/hostaddress.changes.ndjson`, which is
what a cycle's count is read from; the injector's own
`hostaddress.churn.log` records intent, not evidence.

Each tick uses `nmcli connection up` rather than a down/up pair. Both
produce a DISCOVER, but taking the connection down first drops the bridge
out from under every running guest -- a harsher event than the renumber
this is meant to model, and one that would test something other than
address instability.

<a id="4220a755-0049"></a>

### Why the privilege check runs before the first sleep

The injector's loop sleeps first and renews second, so with the default
unbounded `-Count` the first real attempt is thirteen minutes away. A
sidecar that starts cleanly and only then discovers it cannot activate
the connection would fail silently for the whole cycle, and that cycle
would still be filed as evidence of surviving churn that was never
injected. Refusing to start is the strictly better failure, so the
readability probe (`nmcli -t connection show`, which also catches a wrong
bridge name) and the privilege probe both run before the loop is entered.

Activating a connection is privileged and the test runner is deliberately
not root, so the probe is `sudo -n nmcli --version`. The `-n` matters:
without it a missing rule blocks on a password prompt that nobody is
present to answer, turning a hard failure into a hang. The error names
the exact `install` command for `operate/lab/yuruna-churn.sudoers` and says
plainly that a pass without the rule is not evidence.

That sudoers file grants the two spelled-out commands -- the version probe
and `nmcli connection up` on one named connection -- instead of `nmcli *`,
which would also permit `connection modify`, `connection delete` and
`device disconnect`, any of which can take the host off the network
permanently rather than for the second a renewal costs. Because the probe
precedes the `ShouldProcess` gate, `-WhatIf` confirms the privilege is in
place without touching the network.

<a id="4220a755-004a"></a>

### Why a cycle records the churn it met

A verdict alone cannot be read as a claim about instability. `Stop-LogFile`
therefore counts the address changes falling between the cycle's start and
its close and carries the number on the `cycle_end` event as
`hostAddressChangesDuringCycle`. A pass with three changes inside it is
evidence the harness survives renumbering; a pass with none says only that
the network was quiet. Without the number both are the same word in the
same place.

Because zero is a *meaningful* answer, an unmeasurable cycle records `-1`
instead. A failure to count must not be able to imitate the reading that
says "this run proves nothing about churn" -- reporting an unmeasured cycle
as zero is worse than reporting nothing, since it reads as evidence. The
same rule holds one level down: `Get-HostAddressChangeCount` returns `-1`
when `hostaddress.changes.ndjson` is absent, and skips unparseable rows
rather than throwing, since this feeds a report and no single malformed
line is worth failing a cycle over.

The beacon module is imported rather than probed for. A `Get-Command`
guard alone is always false for a module nothing else in this session
state loads, which is exactly how every cycle came to record 0; the beacon
imports nothing itself, so there is no import cycle to fear. The count is
announced out loud on a pass -- that is the case where a low number quietly
weakens the claim, while a failing cycle already has a louder problem.

<a id="4220a755-004b"></a>

## Guest-side fetch and session behavior

<a id="4220a755-004c"></a>

### Why sshd notices a client that left

The long-lived service VMs -- `pool-control-service`, `stash-service`,
`download-agent-service`, `caching-proxy-service` -- install
`/etc/ssh/sshd_config.d/60-yuruna-keepalive.conf` from their seeds.
Upstream leaves `ClientAliveInterval` at `0`, so sshd never asks whether
the client is still there: a session broken by either endpoint
renumbering is noticed only when the kernel's TCP timeout finally
expires, minutes later. Until then the command the host was running
keeps running, unwatched, holding whatever it held -- a dpkg lock, a
mount, a port. That lingering command, not the lost session, is what the
bound exists to prevent: the host reconnects and re-runs, and two copies
racing the same locks turn a recoverable blip into a new failure.

These VMs outlive the host that drives them, and that host moves on
every DHCP renewal. `15s x 4` mirrors the `ServerAliveInterval` /
`ServerAliveCountMax` pair `Invoke-GuestSsh` passes, so both ends give up
on the same schedule, and the reconnect wait in `Test.Ssh.psm1` is sized
off that bound with margin -- the re-run then starts against a guest that
has already reaped the previous copy. A guest from an image predating
this drop-in reaps on the kernel timeout instead, far outside any wait
worth spending, which is the case for disabling transport retries
altogether. `TCPKeepAlive yes` stays on as the second, kernel-level path
to the same verdict.

<a id="4220a755-004d"></a>

### Why host coordinates are re-read per use

`/etc/yuruna/host.env` is a moving target. `yuruna-host-locate.timer`
rewrites it every 60 seconds, so the host's current address is always on
disk -- but a script that sources it once at the top holds whatever the
address was when it started, and these scripts run for minutes on a host
whose DHCP lease moves under them. Re-sourcing immediately before each
use costs nothing and is the difference between following the host and
being stranded by it. The Ubuntu guest update script wraps that read in
`yuruna_host_env`; the amisad guest scripts wrap the same shape in
`amisad_host_fetch`.

A failed fetch additionally earns one forced run of
`yuruna-host-locate.sh` rather than waiting for the timer to come around.
The file can be up to a full refresh interval behind the move that
broke the fetch, so a retry that skips the refresh does nothing but
re-dial the address that already failed. Both callers spend exactly one
such attempt -- the framework-tarball fetch runs its livecheck twice and
relocates in between -- so a host that is genuinely gone still falls
through to the git-clone path instead of looping on a resolver that has
no better answer.

<a id="4220a755-004e"></a>

### Why the single-VM fallback is gated

The amisad fulfillment scenario resolves the edge VM's address -- the KVM
`192.168.122.0/24` neighbor entry first, then the handoff file the
host service publishes -- and deploys `slice-runtime` there. When no
address resolves, the branch that follows can run the whole scenario
against this one VM instead, then assert the full Target Verification
Point over it and print `PASSED`. That is precisely the problem: a cycle
in which the edge was merely unreachable reports the same result as one
in which the distributed topology actually worked. On a host whose
address moves, an unreachable edge is a routine event rather than a rare
one, so the degraded shape would be entered often and silently.

The branch therefore refuses -- exit 4, with the reason on stderr --
unless `AMISAD_ALLOW_SINGLE_VM=1` is set. The fallback is kept because
it is genuinely useful for working on the scenario without a second VM,
but entering it has to be a deliberate choice. Refusing rather than
degrading is what keeps a green cycle meaning that the thing the
scenario exists to test was the thing that ran.

<a id="4220a755-004f"></a>

### Why git never prompts here

These guests are driven by OCR of a console. There is no terminal for
git to ask a question on, so a credential prompt is not a failure but a
hang: the step burns its entire timeout before anyone learns the clone
could not authenticate. `GIT_TERMINAL_PROMPT=0` turns that into an
immediate, readable error, and the `git-askpass.sh` shim is what lets a
private clone succeed at all -- git does not read `GH_TOKEN`, which is a
`gh(1)` convention rather than a git one. See
[Defining the two-source scheme for framework and project URLs](definition.md#defining-the-two-source-scheme-for-framework-and-project-urls).

The seeds write both variables unconditionally, and separately from the
token block, because the two have opposite conditions. A token being
present is what makes a private clone succeed; a token being *absent* is
what makes git prompt. Gating the prompt suppression on the token would
install it in exactly the case that does not need it and omit it from
the case that does.

The guest update scripts then export the same two variables again before
cloning, as belt to the seed's braces. They run under `sudo` and through
non-login shells, either of which drops what `/etc/profile.d` exported,
and a guest built from an older seed has no such export to drop in the
first place.

Private repository credentials reach Ubuntu and Amazon Linux guests through
the seed ISO, never through OCR console input or HTTP. When a token is set,
the seed writes it to the guest user's `~/.config/yuruna/github-token` (mode
0600), which the `github.com`-scoped credential helper and the askpass shim
read; the startup files load it from there for `gh` and never carry it
themselves. An unset token omits that credential block while preserving the
independent prompt-suppression settings and the helper registration.

<a id="4220a755-0050"></a>

## Local Subnet Connectivity

During `Invoke-YurunaSetup.ps1` execution, service VMs (such as the caching proxy or stash service) must reach the host across the local subnet (typically a `/24`). If host-level firewall rules or network isolation block that traffic, the `Invoke-YurunaSetup.ps1` preflight fails.

Follow the instructions below for your OS.

---

<a id="4220a755-0051"></a>

## Ubuntu / Linux (UFW & iptables)

<a id="4220a755-0052"></a>

### 1. Check Firewall Status

Review active `ufw` rules:

```bash
sudo ufw status verbose

```

If `ufw` is active and contains outbound block rules (e.g., `DENY OUT` or `REJECT OUT` targeting a `/24` subnet such as `192.168.7.0/24`), service VMs on that subnet cannot reach the host.

<a id="4220a755-0053"></a>

### 2. Allow Local Subnet Traffic

Allow outbound and inbound traffic across your local `/24` subnet:

```bash
# Allow local subnet outbound traffic (replace 192.168.7.0/24 with your subnet)
sudo ufw allow out to 192.168.7.0/24

# If specific service ports are restricted, allow them explicitly
sudo ufw allow 8888/tcp
sudo ufw allow 8080/tcp
sudo ufw allow 8081/tcp

# Reload firewall rules
sudo ufw reload

```

<a id="4220a755-0054"></a>

### 3. Verify Connectivity

Test reachability to the local network interface or router:

```bash
ping -c 3 192.168.7.1

```

---

<a id="4220a755-0055"></a>

## Windows (Hyper-V & Windows Defender Firewall)

<a id="4220a755-0056"></a>

### 1. Check Outbound Rules

Open PowerShell as **Administrator** and inspect active outbound block rules:

```powershell
Get-NetFirewallRule -Direction Outbound -Enabled True -Action Block | Format-Table Name, DisplayName

```

<a id="4220a755-0057"></a>

### 2. Add Firewall Exception for Local Subnet

Allow local subnet communication through Windows Defender Firewall:

```powershell
# Allow all outbound traffic to the local subnet
New-NetFirewallRule -DisplayName "Yuruna Local Subnet Allow" `
                    -Direction Outbound `
                    -Action Allow `
                    -RemoteAddress LocalSubnet `
                    -Enabled True

# Allow incoming connections on required service ports
New-NetFirewallRule -DisplayName "Yuruna Service Ports" `
                    -Direction Inbound `
                    -Action Allow `
                    -Protocol TCP `
                    -LocalPort 8080, 8081, 8888 `
                    -Enabled True

```

<a id="4220a755-0058"></a>

### 3. Verify Connectivity

Test reachability from PowerShell:

```powershell
Test-Connection -TargetName 192.168.7.1 -Count 2

```

---

<a id="4220a755-0059"></a>

## macOS (UTM & PF Firewall)

<a id="4220a755-005a"></a>

<a id="1-check-packet-filter-pf-status"></a>

### 1. Check PF status

Inspect whether the macOS `pf` firewall is active and blocking local traffic:

```bash
sudo pfctl -s info

```

View active rules:

```bash
sudo pfctl -s rules

```

<a id="4220a755-005b"></a>

### 2. Allow Local Traffic

If custom anchor rules or `/etc/pf.conf` entries isolate local subnets, add a pass rule to your PF configuration:

1. Open `/etc/pf.conf` in a text editor:
```bash
sudo nano /etc/pf.conf

```


2. Add a rule permitting local subnet traffic:
```text
pass out quick on en0 proto tcp from any to 192.168.7.0/24

```


3. Reload the PF ruleset:
```bash
sudo pfctl -f /etc/pf.conf
sudo pfctl -e

```

<a id="4220a755-005c"></a>

### 3. Check macOS Application Firewall

Ensure `socketfilterfw` is not blocking incoming service connections:

```bash
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate

```

---

<a id="4220a755-005d"></a>

## Related Links & Further Reading

* [Ubuntu UFW Firewall Documentation](https://help.ubuntu.com/community/UFW)
* [Microsoft Defender Firewall with Advanced Security](https://learn.microsoft.com/en-us/windows/security/operating-system-hardware-security/network-security/windows-firewall/)
* [macOS PF Firewall Guide](https://support.apple.com/guide/mac-help/mh34041/mac)

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
