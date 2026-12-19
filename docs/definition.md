<a id="42fa6f45-0001"></a>

<a id="yuruna-definitions"></a>

# Glossary

This file collects generic and Yuruna-specific terms so definitions
stay consistent across the framework, guest scripts, and docs.

Source files reference an entry with a single line of the form:

```
# --- REGION: https://yuruna.link/42fa6f45-0003
```

The heading ID resolves to a `### Defining <topic>` heading here. It stays
stable when the heading is reworded or translated.

Siblings: [Yuruna memory](memory.md) (historical / incident rationale),
[VM configuration](vmconfig.md) (`user-data` topic rationale),
and [Yuruna network workarounds](network.md) (network-specific
rationale). All four use the same `# --- REGION:` convention.

**Out of scope for this file:**

- PowerShell comment-based help (`<# .SYNOPSIS ... #>` blocks). Those
  are load-bearing for `Get-Help` and must stay attached to the
  function or script they document. Where a `.SYNOPSIS` is also the
  canonical definition of a yuruna concept (e.g. "resource",
  "component", "workload"), link to the script here instead of moving
  the help block.

Adding a new entry:

1. Pick the source comment block (must be a true inline comment, not a
   `.SYNOPSIS` docstring).
2. Add a `### Defining <topic>` heading here with the migrated content.
3. Run `framework/tools/Sync-DocumentAnchor.ps1 -Update -Path docs/definition.md` to assign
   the heading's permanent anchor.
4. Replace the source comment with a single `# --- REGION:` line using that
   heading ID (or
   `// --- REGION: ...` for Go, etc.).
5. The document ID in the link catalog covers every anchored
   heading, so no `yuruna.link.json` edit is needed for individual topics.

---

<a id="42fa6f45-0002"></a>

## Fetch-and-execution contract

<a id="42fa6f45-0003"></a>

### Defining fetch-and-execute base URL resolution

`fetch-and-execute.sh` is the guest-side fetch helper. It resolves the
base URL for `curl`-style fetches in priority order:

1. **`$EXEC_BASE_URL`** -- explicit per-call override, used verbatim;
   always wins over auto-discovery. Classified by scheme: an
   `http://` override is treated as a host service (`--no-proxy`,
   eligible for the perf-checkpoint POST);
   anything else is remote and gets neither.
2. **`/etc/yuruna/host.env`** -- written by `New-GuestVM.ps1` at provision
   time. Holds `YURUNA_HOST_SERVICE_IP` / `YURUNA_HOST_SERVICE_PORT` for the dev
   iteration loop. We probe `/livecheck` with a short timeout; on
   success the host service takes precedence over GitHub. No
   `/etc/yuruna/host.env` (CI, fresh demo) or a stopped server falls
   through to the GitHub fallback below.
3. **GitHub, same repository, pinned commit** -- the final fallback.

**The fallback is not a fixed public URL.** It is built from a repo slug
and an exact commit supplied by the host: `E_FB_REPO` / `E_FB_REF`, carried
in the private fetch context alongside `E_SHA` (see below), or
`YURUNA_GITHUB_REPO` / `YURUNA_GITHUB_REF`
baked into `host.env` at New-YurunaVM time. The per-step pair wins: it names the
commit the host is serving *now*, not whenever this VM was provisioned.

The host supplies project files from `data/work/project/...` without changes. For the
GitHub fallback, the separate project checkout supplies the GitHub remote
(`E_PROJECT_REPO`) and HEAD commit (`E_PROJECT_REF`). Only
that leading `data/work/project/` is removed from the GitHub path. Framework helpers,
including `framework/automation/yuruna-retry.sh`, continue to use the framework pair.
A plain project directory, missing HEAD, or non-GitHub project remote
provides no project fallback; it never inherits the framework repository.

Two properties make this the only sound fallback, both from the
integrity gate -- the host digests *its* copy of the file, and the guest
refuses bytes that don't match:

- **Same repository.** A fallback aimed anywhere else -- a public mirror of
  a private repo being the obvious case -- serves bytes the digest was never
  taken from. The guest refuses to run them, and the run dies with an
  `INTEGRITY MISMATCH` whose real meaning is *wrong repository*.
- **Pinned commit, never a branch.** `main` moves on every push; the digest
  does not.

With no repo+ref available, there is **no** fallback: the fetch fails with
`NO FETCH SOURCE` rather than guessing at another repository.

**Private repositories.** When `repositories.gitHubToken` is configured, the
guest receives it on the cloud-init seed (never over the console, which the
host screenshots and OCRs into the published run log, and never over HTTP).
With a token the fetch goes through the GitHub Contents API, which serves a
file body verbatim under the raw media type whether the repo is public or
private; without one it uses `raw.githubusercontent.com`, which can only
read a public repo. Both are pinned to the same commit, so either satisfies
the digest. The token reaches `wget` through a `0600` wgetrc (`--config`),
never `--header`, so it never appears in the process list -- where any `ps`
snapshot in a diagnostic dump would carry it into the published log.

Cache-busting via environment variables (priority order):

1. **`$EXEC_QUERY_PARAMS`** -- explicit override, used verbatim (include
   `?`).
2. **`YurunaCacheContent`** -- systemwide cache-buster. Leave unset so
   caching proxies (e.g. the optional cache VM) serve stored copies;
   set it to force a fresh fetch:
   `export YurunaCacheContent="$(date +%Y%m%d%H%M%S)"`.

Both unset/empty -> empty suffix, URL stays cacheable.
An explicit query in the requested path is combined with these parameters
for host/manual sources. Queries do not change the payload's identity or
digest path. GitHub fallback uses only its commit pin and API `ref` query.

**`--no-proxy` on `/etc/yuruna/host.env` probes.** Keeps the probe off
any inherited `http_proxy`, which cannot route to the host's NAT IP --
details under "host environment variables" below.

Source: [`framework/automation/fetch-and-execute.sh`](../framework/automation/fetch-and-execute.sh).

<a id="42fa6f45-0004"></a>

### Defining fetch-and-execute host environment variables

When `/etc/yuruna/host.env` defines `YURUNA_HOST_SERVICE_IP` and
`YURUNA_HOST_SERVICE_PORT`, `fetch-and-execute.sh` probes
`http://${YURUNA_HOST_SERVICE_IP}:${YURUNA_HOST_SERVICE_PORT}/livecheck` and, on success,
serves files from the host service. Two probe details are
load-bearing:

**`--no-proxy`.** The host service lives on a Hyper-V Default
Switch / VZ Shared NAT IP. If anything (subiquity leakage,
`/etc/wgetrc`, the harness itself on the host) left `http_proxy`
pointing at the caching proxy, the probe rewrites to that proxy -- which
is meant for external mirrors and cannot route to the host's internal
IP -- and times out. We then silently fall through to GitHub even
though the host service is right there. `NO_PROXY` won't save us: this
is a private 172.x address that any custom `NO_PROXY` list might
omit.

**GET (not `--spider`).** `wget --spider` issues HEAD, and the host's
`HttpListener`-backed host service RSTs HEAD on endpoints that
declare `Content-Length` and write a body (HTTP.sys closes the
connection rather than truncating the body). The `/livecheck` body is
88 bytes -- discarding to `/dev/null` is cheap. The server handles
HEAD safely today, but the probe stays GET-based so a future
HEAD-RST regression in any handler can't silently push every guest
back to GitHub.

Source: [`framework/automation/fetch-and-execute.sh`](../framework/automation/fetch-and-execute.sh).

<a id="42fa6f45-0005"></a>

<a id="defining-the-fetch-and-execute-typed-envelope"></a>

### Defining the fetch-and-execute lookup key and launcher

The host sends a 16-character launch prefix, `yfe <11 lowercase hex> `,
before the existing `bash -c` command. The identifier is an opaque,
single-use fetch context ID. It is not a shortened digest. Console and SSH use the
same host-built context; a freshly provisioned guest has the `yfe` launcher
at `/usr/local/bin/yfe`.

Before launch, the host sends a data-only context through the existing
transport. Console input is split into verified lines of at most 400
characters; SSH carries it inside its detached supervisor. Preparation takes
additional input time, but the launch prefix stays 16 characters and the
guest does not execute a partial or failed preparation. A single step
deadline covers preparation and completion. Context metadata is limited to
4 KiB; a fully wrapped SSH command also has a Windows process-length guard.

The private guest context carries the full SHA-256 hashes of the fetched
payload and retry library, the framework and optional project fallback
repositories and full commits,
the full observation IDs, profiling flags, and a SHA-256 binding to the exact
UTF-8 `bash -c` argument. The seeded launcher validates and consumes it
once, exports the existing `E_SHA`, `E_RETRY_SHA`,
`EXEC_REQUIRE_SHA256=1`, and observation variables, then executes the
unchanged command. The fetched script still verifies the full hashes before
executing downloaded bytes. No token or command body is stored in the
context. Missing, changed, or oversized context data fails before the
payload runs.

An update script (`framework/guest/*.update.sh`) receives the commit and SHA-256 of
the framework archive in `E_ARCHIVE_COMMIT` and `E_ARCHIVE_SHA`. If the host has a
project checkout, the script also receives `E_PROJECT_ARCHIVE_COMMIT` and
`E_PROJECT_ARCHIVE_SHA` for that archive.

The digest is of the archive `Export-YurunaGitArchive` builds for that commit,
which is what the host service sends for `?commit=`. The script asks for
each archive by its commit and unpacks it only when the bytes match; a mismatch
is reported, and the script falls back as it does when the host serves
nothing. Only these scripts carry the fields, because a console guest types the
whole context. A run by hand has no context and unpacks the archive as served.
The Windows updater, which does not run under this envelope, verifies the
archive with the guest-channel key when available; without a key it remains
unverified.

If the guest gets a key release too slowly, the same character can occur again.
One extra character can make the base64 text in the compact envelope invalid.
Then `yfe --gui` shows the nonzero script exit marker with a code
(`NONZERO SCRIPT EXIT: YFE_<code>`). The exit marker can show a
rejection before the payload starts.

The launcher saves the code, text length and SHA-256 of the input in
`~/.local/state/yuruna/gui-rejection/`. The host types a digest before the envelope.
The digest identifies the record.
The host reads the record and removes it through SSH.

Only `YFE_GUI_ENCODING` and `YFE_GUI_DIGEST` let the host type the envelope
one more time. The guest must have no prepared context or active fetch.
The failure record for the step gives the rejection in
`causeDetail.launcherRejection`.

Guests are rebuilt from current seeds; this contract has no warm-image or
mixed-version fallback. A missing `yfe` is a provisioning failure.
Existing guests and snapshots with an older launcher must be rebuilt from
the current seed before using project contexts with the new fields.

The wrapper replaces its invocation log before resolving a source or
downloading a payload. Its header identifies the root script and both
observation IDs; a nested fetch also records the current payload script.
Failure-log and profile capture require the expected script, step ID, and
sequence ID to match that complete header. Stale or incomplete logs produce
an explicit attribution verdict instead of a tail from another execution.

Sources: [`framework/automation/yuruna-fetch-context.sh`](../framework/automation/yuruna-fetch-context.sh),
[`framework/automation/fetch-and-execute.sh`](../framework/automation/fetch-and-execute.sh),
[`framework/runner/modules/Test.SequenceHandler.psm1`](../framework/runner/modules/Test.SequenceHandler.psm1).

<a id="42fa6f45-0006"></a>

### Defining fetch-and-execute host-address mobility

The coordinates in `/etc/yuruna/host.env` were written when this VM was
provisioned. A host that renumbers under DHCP -- the norm wherever the site
router is the DHCP server and hands out short, non-sticky leases -- leaves
every guest it provisioned aimed at an address nobody answers. The GitHub leg
cannot stand in: when the framework repository is private, a dead host is a
dead cycle rather than a degraded one. So `resolve_fetch_source` tries to
*repair* the address before it probes it.

`yuruna-host-locate` probes the coordinate this guest already holds and
consults the pool directory only once that has gone dead, so the common path
costs a single LAN round trip -- which is what makes it affordable in front of
every fetch. A guest seeded with its host's guest-channel key
(`/etc/yuruna/guest-channel.key`) sends a fresh nonce and accepts a host
service only when it answers with the key's HMAC for this guest's host ID, so
neither a stale address nor a directory answer can hand it to another
responder; the plain probe of the seeded address that follows a failed resolve
is held to the same check. A guest built before the key existed has no file and
probes as before. The resolver itself is seeded by cloud-init and never fetched over the network, so
unlike the retry library it needs no digest of its own; the block is guarded
on the file being readable, so a guest imaged before the resolver existed
resolves exactly as it always did.

A success is taken directly as `FETCH_SOURCE='host'` rather than falling into
the `/livecheck` probe below: locate has just made that same call, so a
second round trip would only re-learn it.
A failure deliberately falls *through* instead of short-circuiting, which
keeps [the host-unreachable
warning](#defining-fetch-and-execute-host-unreachable-warning) the single
place that explains a dead host. That banner then names what the directory was
asked -- the `hostID` and the caching proxy address it was asked at -- so a
renumbered host reads as a cause already ruled out rather than the reader's
leading hypothesis, and points at whichever coordinate of the indirection is
missing.

**What the guest-channel key proves.** The key is per host, not per guest:
the host writes the same key, readable by every account, into every Linux and
Windows guest and every service VM it builds -- `/etc/yuruna/guest-channel.key`,
mode 0644, in the Ubuntu, Amazon Linux and four service-VM seeds, and
`C:\ProgramData\yuruna\guest-channel.key` on Windows. macOS guests have no
seed and hold no key. The key proves the host to a guest -- an answer at a
stale address, or at an address the directory supplied, comes from this
guest's own host -- and nothing more. Any process on any guest of that host
can compute the same proof, so the key does not tell one guest of a host from
another, and a guest that takes over its host's address can answer that
host's other guests as the host. That is accepted inside the lab LAN, the
trust boundary the [control routes](control-routes.md) also rely on. The same
key, under a separate scope for each question, proves the host's answers about
its archives (`/archive-digest`) and its clone URLs ([the two-source
scheme](#defining-the-two-source-scheme-for-framework-and-project-urls)).

Source: [`framework/automation/fetch-and-execute.sh`](../framework/automation/fetch-and-execute.sh),
[`framework/automation/yuruna-host-locate.sh`](../framework/automation/yuruna-host-locate.sh).

<a id="42fa6f45-0007"></a>

### Defining fetch-and-execute host-unreachable warning

When `/etc/yuruna/host.env` exists and names a host but `/livecheck`
answers none of 4 probes (2 s timeout each, 3 s apart), that's an UNEXPECTED failure: this guest was
provisioned to talk to that host, so silently falling through to
GitHub would hide the real problem. Common causes:

- The host's IP changed since this VM was provisioned -- a DHCP lease
  renewed across a host reboot, or Wi-Fi roamed to another subnet. The
  address in `host.env` was baked at New-YurunaVM time; if host-address
  mobility cannot find the new address, a reused VM outlives it.
- Host service crashed.
- Host firewall change.
- Default Switch / VZ Shared NAT gateway changed.

The cycle can still complete via the GitHub fallback, but only if the
commit the host is serving is actually *on* the remote: the fallback
fetches a pinned commit, so a commit that exists only in the host's
working tree (uncommitted, or committed but unpushed) cannot be fetched,
and the integrity gate refuses whatever else it finds. Either way the dev
iteration loop stays broken until the host is reachable again;
`fetch-and-execute.sh` warns loudly on stderr.

**The no-IPv4 precondition comes first.** Every cause the banner names
is host-side and presumes the guest's own network works -- an assumption
the banner cannot make, since it prints during source resolution while
the network diagnostic is sourced much later, at failure time. So before
the livecheck probe, `resolve_fetch_source` checks the cheapest local
fact: whether any interface that is up holds a global IPv4 address
(`ip -4 -o address show scope global`; loopback and container, bridge
and tunnel interfaces do not count). If none does, nothing is
reachable from this guest -- neither the host nor GitHub -- so no
host-side theory above can be true. A distinct `GUEST HAS NO IPv4`
banner then prints instead of `HOST UNREACHABLE`, states that the cause
could sit on either side of the virtual NIC (a link held down inside the
guest, or no live uplink on the vSwitch, a disconnected vNIC, or no
DHCP lease), and resolution falls
through to `github` -- which will fail too, but for a reason the artifact
names correctly at the top instead of contradicting itself several
screens later.

The predicate is the *address*, not the default route: a host service
on the same L2 segment is reachable with no default route at all, so
keying on the route would divert guests that could still have fetched
from the host. The check is skipped when `ip` is absent, leaving such a
guest on the probe path.

The host uses optical character recognition (OCR) to read the 2 banners
on the guest console. Keep "fetch" and "execute" out of the 2 banners.
A partial match with the command on the screen can stop the wait before the script gives a result.
Keep the exit marker (`NONZERO SCRIPT EXIT:`) in the last image that the host gets.

Source: [`framework/automation/fetch-and-execute.sh`](../framework/automation/fetch-and-execute.sh).

<a id="42fa6f45-0008"></a>

### Defining fetch-and-execute failure modes

`fetch-and-execute.sh` separates fetch from execute so the operator
can tell the two failure categories apart immediately.

**Fetch failure** (network, 404, empty file). The script fetches
first and runs `/bin/bash -c "$script_content"` second, so network
problems surface distinctly from inner-script errors. When
`source=host` the URL is a local-only IP (Hyper-V Default Switch / VZ
Shared NAT) -- `--no-proxy` is added to wget for the same reason
`resolve_fetch_source` does (see "host environment variables" above). For
`source=github`, the proxy is left on so the caching proxy can serve
cached external fetches.

The payload fetch carries `--timeout` and `--tries`. That is a bound,
not a retry ladder: the diagnose-rather-than-retry stance below is
deliberate, and a link with no carrier never gains one. What the bound
buys is the *half*-open path -- a SYN blackhole, a stalled response
body, an origin that accepts the connection and never answers -- where
wget's defaults are effectively unbounded and the only remaining
limit is the step's whole timeout, so one guest can burn more than a
cycle on a single fetch.

The failure banner names what the exit code means, because wget's
codes are not self-explanatory: **exit 4 collapses DNS failure,
"network is unreachable" and "connection refused" into one value** --
precisely the distinction a reader needs. The script resolves it from
local state at the moment of failure: no global IPv4 means the link
never came up; a missing default route means nothing can leave this
subnet; a hostname that will not resolve points at DNS; anything
else means the guest was addressed and routed, so the peer refused or
dropped the connection. The retry library's classifier cannot answer
this -- it is installed and sourced only after a payload has landed,
and it reports retry-worthiness rather than a cause.

If the script cannot get the file, the script shows the exit marker (`NONZERO SCRIPT EXIT:`).
The GUI uses `FailurePattern` to find the exit marker at each OCR interval.
The host can then stop the wait and show the fetch error.

**Failure in the script.** With `set -euo pipefail`, a command that returns
a nonzero status can stop the script. The output of the command is above
the failure message. The end tag includes the same exit marker.
Thus, the host can identify a failure after the guest gets the file.

Source: [`framework/automation/fetch-and-execute.sh`](../framework/automation/fetch-and-execute.sh).

<a id="42fa6f45-0009"></a>

### Defining fetch-and-execute end tags

`fetch-and-execute.sh` uses `clear` before the fetch.
This command removes the previous prompt from the screen.
Thus, the host cannot read that prompt as a result of the new command.

After the script runs, the script uses `$rc` to select the end tag.

- For success, the script shows `FETCHED AND EXECUTED:`.
- For failure, the script shows the exit marker `NONZERO SCRIPT EXIT:`.

If the 2 results have the same end tag, the host can show success
after a failure. For example, the next step can try to connect to
a website that the script did not install.

Existing sequences use `waitPattern: "FETCHED AND EXECUTED:"`.
The `fetchAndExecute` action supplies `"NONZERO SCRIPT EXIT:"` to
`Wait-ForText` as the `FailurePattern`. The host looks for the 2 results
at the same OCR interval. For SSH, the host uses the exit code.

`Test-OcrMatch` can find a partial match with the command on the screen
before the script gives output. Thus, the exit marker contains
`NONZERO`. It does not contain "fetch" or "execute". The usual output of
`dnf`, Git and PowerShell does not contain `NONZERO`.
Use the same exit marker in `framework/automation/fetch-and-execute.sh` and in
the `FailurePattern` in `Test.SequenceHandler.psm1`.

Source: [`framework/automation/fetch-and-execute.sh`](../framework/automation/fetch-and-execute.sh).

<a id="42fa6f45-000a"></a>

### Defining fetch-and-execute checkpoints

A fetched script can mark phase boundaries so the perf graph shows
*where* the time inside a `fetchAndExecute` step went, not just how
long the whole step took. The convention is a single output line that
**starts with four equals signs**:

```bash
echo "==== Installing base packages ===="
# ... work ...
echo -e "\e[1;36m==== Configuring services ====\e[0m"   # color is fine
```

The phase name is the text after the leading `====`, up to a
trailing `====` or the end of the line, trimmed. Any output line that
does not begin with the four-equals marker is ignored, so checkpoints
cost nothing to scripts that don't use them. The marker test is
ANSI-tolerant: a colorized line has its leading color escapes peeled
off before the column-0 test, and
any escapes inside the captured name are stripped, so the phase name
shows clean. The `====` must still be the first *visible* characters
on the line -- only ANSI color codes may precede it.

**How they are collected.** `fetch-and-execute.sh` runs the fetched
script with the bash xtrace profiler enabled to a dedicated descriptor
(`BASH_XTRACEFD`), so a full timestamped command trace becomes a
guest-local artifact without polluting the visible console. Each
checkpoint line is read off the script's live stdout and stamped with
bash's high-resolution `EPOCHREALTIME` clock -- the same clock the
profiler's `PS4` uses -- then converted to an offset in milliseconds from
the script's start. Profiling needs `EPOCHREALTIME` (bash >= 5); set
`EXEC_PROFILE=0` to opt out, or `EXEC_KEEP_PROFILE=1` to keep the raw
trace file for debugging.

**How they reach the host.** When the script was fetched from the host
(not the GitHub fallback), the wrapper POSTs the collected checkpoints to
`control/perf-checkpoints` on the host service **after** printing the
completion marker. The host's step window remains open until OCR observes
that marker, so the POST can still arrive inside it. The POST is best-effort: a failed or skipped POST never
changes the exit code or the end-tag markers above. The host service
host-stamps the arrival time and writes one sidecar JSON under
`status/perf/checkpoints/`.

**How they are attached.** `control/perf-aggregates` joins each sidecar
to its `fetchAndExecute` or `sshFetchAndExecute` step by matching both
step and sequence invocation IDs. Only untagged legacy sidecars use the
`[startedAtUtc, endedAtUtc]` window containing their host-stamped arrival
time; an identified sidecar with mismatched IDs never falls back to time.
Both sides of the legacy comparison are host-clock, so guest/host clock
skew cannot break that match. `performance.html` subdivides the bar into one
sub-segment per phase -- the slice before the first checkpoint is the
fetch/preamble `(setup)`, and the slice after the last checkpoint runs to
the step's end. Steps without checkpoints render unchanged.

Source: [`framework/automation/fetch-and-execute.sh`](../framework/automation/fetch-and-execute.sh),
[`operate/service/Start-HostService.ps1`](../operate/service/Start-HostService.ps1),
[`framework/runner/status/yuruna.common.js`](../framework/runner/status/yuruna.common.js).

<a id="42fa6f45-000b"></a>

### Defining fetch-and-execute log timestamps

Every line the fetched script writes is mirrored to the console unchanged and
appended, stamped, to the guest-local log. The stamp is elapsed time since the
start recorded in the log header, rendered `[   s.mmm]`, so an absolute time is
one addition away and no time zone assumption is baked into the format.

The console copy MUST stay byte-identical. The host matches OCR patterns against
what is on screen, and the checkpoint scanner tests for the four-equals marker at
column 0, so a prefix on the visible stream would silently break both. Only the
log copy carries the stamp -- and it is the only copy anyone can ask "where did
the time go" of. With no stamp, a script that spent two minutes blocked on one
command is indistinguishable from one that ran fast and then waited.

The elapsed-time origin is kept in **microseconds** so the arithmetic stays
integer: the shell has no floats, and forking a helper per output line to get
them would be its own kind of slow. The origin is read from `EPOCHREALTIME`
(bash >= 5); where the shell does not provide it, the sink degrades to a plain
`tee` and the log carries no stamps.

Source: [`framework/automation/fetch-and-execute.sh`](../framework/automation/fetch-and-execute.sh).

<a id="42fa6f45-000c"></a>

### Defining the two-source scheme for framework and project URLs

Guest scripts that need to clone the yuruna framework and/or the
project repo (e.g. `ubuntu.server.24.update.sh`, `amazon.linux.2023.update.sh`,
`ubuntu.server.24.workload.k8s.website.sh`) follow a uniform two-source
scheme so framework + project URLs are NOT duplicated across them:

1. Read host coordinates from `/etc/yuruna/host.env`
   (cloud-init-populated; Windows guests read the same keys from
   `C:\ProgramData\yuruna\host.env`).
2. Pull `repositories.frameworkUrl` / `repositories.projectUrl` from
   the host service's `/control/test-config` endpoint. A guest
   seeded with its host's guest-channel key asks with a fresh nonce and
   takes the two URLs only from an answer that proves the key over them
   for its host ID; any other answer counts as no answer. A guest without
   the key (macOS, or a guest built before the key existed) reads the
   answer as served.
3. Fall back to `YURUNA_FRAMEWORK_URL` / `YURUNA_PROJECT_URL` in
   `host.env` when step 2 returned nothing or its answer was not proven.
   That endpoint lives *on* the host, so a guest cut off from the host
   gets nothing from it -- exactly the moment it most needs a URL to
   clone from. Two clone URLs are baked into the seed at New-YurunaVM time for
   that case. Outside a pooled cycle they are the pair the endpoint
   serves. In a pooled cycle the seed carries the pool's pair, the
   repositories the cycle tests: the runner publishes it as
   `YURUNA_POOL_FRAMEWORK_URL` and `YURUNA_POOL_PROJECT_URL` for the
   New-YurunaVM processes it starts, and `Get-YurunaGitHubSource` prefers that
   pair over this host's configuration. The endpoint still serves this
   host's own pair from `config/current/test.config.yml`, because the pool
   override changes only the runner's in-memory configuration. A guest
   that gets a proven answer in step 2 therefore uses this host's pair,
   including for the clone fallbacks in steps 4 and 5; only a guest
   without one uses the pool's pair.
4. **Framework**: prefer the host's `/yuruna-archive.tar.gz` (committed
   working tree, no `.git/`), fall back to `git clone $FRAMEWORK_URL`
   with retries.
5. **Project** -- If `repositories.projectUrl` is empty, the guest skips this step
   without a message. If the URL is set, the guest first requests
   `/yuruna-project-archive.tar.gz` from the host, as in step 4. The route supplies
   `<repoRoot>/data/work/project/`. Each cycle, `Update-ProjectClone` updates this
   checkout from `repositories.projectUrl`. If the host has no Git repository at that
   path, the route returns **404**. The guest then uses the normal fallback, `git
   clone $PROJECT_URL` into `$REAL_HOME/yuruna/project`.

**Private repositories: `repositories.gitHubToken`.** git does **not** read
`GH_TOKEN` -- that name is a `gh(1)` convention, not a git one. A bare
`git clone https://github.com/owner/private-repo` therefore prompts for a
username, which hangs an unattended guest (or fails outright under
`GIT_TERMINAL_PROMPT=0`). What makes the clone work is a git credential
helper registered for `https://github.com` alone
(`[credential "https://github.com"]` in `/etc/gitconfig`, or in the user's
`.gitconfig` on Windows): git consults it for that host only, and the helper
(`/usr/local/lib/yuruna/git-credential-github`; Windows:
`C:\ProgramData\yuruna\git-credential-github.ps1`) still checks the protocol
and host git hands it before answering with the token. On Windows the section
first clears the other helpers for that host, so Git Credential Manager never
opens a dialog. A `GIT_ASKPASS` shim at `/usr/local/lib/yuruna/git-askpass.sh`
(Windows: `C:\ProgramData\yuruna\git-askpass.cmd`) stays as the fallback for
a git that reaches the prompt anyway; it too answers only a prompt for
`github.com`. Every `clone` / `fetch` / `pull` then authenticates with no
change at any call site, and a project that clones from another host never
receives the token. The token lives in `~/.config/yuruna/github-token` (Linux:
mode 0600, owned by the guest user; Windows: in the user's profile folder,
with an ACL that admits only that user and SYSTEM), and both the helper and
the shim read it from there; no machine-wide variable or world-readable
profile script carries it. The token is never in a `.gitconfig` or a remote
URL, so it cannot leak through `git remote -v` or the process list. Leave
`repositories.gitHubToken` empty for public repositories and the token file is
not written.

**Scope it read-only.** The guests only ever pull, but the token is copied
onto every test VM and is served on `/control/test-config`, so it should be
the least-privileged credential that works: a fine-grained token, scoped to
the `frameworkUrl` and `projectUrl` repositories only, with **Contents:
Read-only** -- which covers both the `git clone` and the Contents API fetch
above. A classic PAT's smallest useful scope (`repo`) is read-write across
every repository the account can see -- a far larger blast radius than this
job needs. See
[CONTRIBUTING](../.github/CONTRIBUTING.md#repositoriesgithubtoken--reading-a-private-frameworkproject-repo)
for the exact settings; one fine-grained token can only cover repositories
under a single owner.

**`--no-proxy` on host probes.** The host service lives on a private
NAT IP that any inherited `http_proxy` (e.g. the caching proxy) cannot
route to.

Sources (every guest script that needs framework/project repositories
reimplements the scheme):

- [`framework/guest/ubuntu.server.24/ubuntu.server.24.update.sh`](../framework/guest/ubuntu.server.24/ubuntu.server.24.update.sh)
- [`framework/guest/amazon.linux.2023/amazon.linux.2023.update.sh`](../framework/guest/amazon.linux.2023/amazon.linux.2023.update.sh)
- Per-workload guest scripts in the yuruna-project tree (e.g.
  `data/work/project/example/website/...`) repeat the same shape.

---

<a id="42fa6f45-000d"></a>

## Host-side networking and registry contracts

<a id="42fa6f45-000e"></a>

### Defining the Windows host-proxy registry keys

Yuruna's Hyper-V host-proxy helpers read and write the following
registry values:

**WinINet (`HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings`):**

| Value | Type | Notes |
|---|---|---|
| `ProxyEnable` | DWORD | `0` / `1` |
| `ProxyServer` | REG_SZ | `host:port` |
| `ProxyOverride` | REG_SZ | `;`-separated bypass list (`<local>` bypasses plain hostnames) |

**Environment (`HKCU\Environment`):**

| Value | Type | Notes |
|---|---|---|
| `HTTP_PROXY` / `HTTPS_PROXY` | REG_SZ | `http://host:port/` |
| `NO_PROXY` | REG_SZ | `,`-separated bypass list |

**Yuruna-managed markers:**

- `YurunaProxyManaged` (DWORD) under the WinINet key.
- `YURUNA_PROXY_MANAGED` (REG_SZ) under `HKCU\Environment`.

The markers flag "this state was set by yuruna" so a re-promotion
across a missing backup file doesn't capture our own value as if it
were the user's original.

Source:
[`framework/host/windows.hyper-v/modules/Yuruna.Host.psm1`](../framework/host/windows.hyper-v/modules/Yuruna.Host.psm1).

<a id="42fa6f45-000f"></a>

### Defining the tofu external hook shell choice

The tofu resources under `framework/deployment/resources/localhost/` run their
host-side checks through `data "external"` blocks whose `program` is
`["bash", "<hook>.sh"]` -- POSIX bash plus the tool each check needs
(`kubectl`, `docker inspect`, `python3` + PyYAML). A
`null_resource` + `provisioner "local-exec" { interpreter = pwsh }`
is deliberately avoided: spawning pwsh from a tofu provisioner is a
recurring failure point under pwsh 7.6.x / .NET 10 (observed on
7.6.1) -- the child pwsh crashes at process startup with a
`FileLoadException` on `System.Collections.Specialized` carrying a
truncated `PublicKeyToken`, before any script line runs. The
`framework/deployment/resources/azure/aks-cluster` hooks share the same rationale.

**Plan-time execution.** `Deploy-Resource`'s planfile-pinned apply means
a `data "external"` program runs at plan time only: its result is
captured once into the plan, and the apply pass never re-invokes it.

**Standard input.** OpenTofu sends the `query` map as one JSON object
on standard input (`stdin`). If the block has no `query`, OpenTofu
also sends a JSON object. Thus, a hook without arguments must read
all the input before it sends a response. This operation is a stream drain.

The program writes one JSON object with string values to standard output
(`stdout`). It writes diagnostic messages to standard error (`stderr`).
If the exit code is nonzero, OpenTofu stops the plan and shows these messages.

The localhost hooks:

- [`context-copy.sh`](../framework/deployment/resources/localhost/context-copy/context-copy.sh)
  (wired by
  [`context-copy.tf`](../framework/deployment/resources/localhost/context-copy/context-copy.tf))
  copies a kube context bundle -- cluster + user + context -- from the
  query's `sourceContext` under `destinationContext` inside
  `~/.kube/config`, renaming the entries with python3/PyYAML.
- [`localhost-registry-check.sh`](../framework/deployment/resources/localhost/registry/localhost-registry-check.sh)
  (wired by
  [`localhost-registry.tf`](../framework/deployment/resources/localhost/registry/localhost-registry.tf))
  uses `docker inspect -f '{{.State.Running}}'` to make sure that the
  local Docker container for `registry` is in operation.
  A container runs an application in an isolated environment.
  A container image supplies the files for the container.
  If the container is not in operation, the hook gives an error.

Before `Deploy-Resource` runs, the workload script starts the container.
For example, `ubuntu.server.24.workload.k8s.website.sh` can try again
and show a problem with the rate limit.


---

<a id="42fa6f45-0010"></a>

## Guest-side container runtime contracts

<a id="42fa6f45-0011"></a>

### Defining containerd hosts.toml cache mirror

The guest's `ubuntu.server.24.k8s.sh` reconfigures containerd to:

1. **Enable the CRI plugin** (disabled by default in the
   `containerd.io` package).
2. **Use `SystemdCgroup`** (k8s requirement).
3. **Route `/v2/` pulls through the `yuruna-caching-proxy-service`'s zot.**
   Without (3), containerd -- the runtime
   `kubeadm` / `kubelet` / `k3s` actually use -- bypasses zot entirely;
   only `docker pull` via dockerd benefits from the `daemon.json`
   `registry-mirrors` set above.

Step (3) is conditional on the lab having a caching proxy, the same way
the guest's proxy egress rules are. Where no cache is configured, the
`daemon.json` mirror, the `certs.d` tree, the registry liveness gate and
the image warm passes are all skipped, and pulls go to the upstreams
directly -- the cache is an optimization, not a prerequisite. The guest
prints which of the two it is on before installing Docker.

`config_path = '/etc/containerd/certs.d'` is the modern containerd
v1.7+ mechanism: drop a `hosts.toml` per upstream registry to rewrite
the pull host. We register `docker.io`, `registry.k8s.io` (the
`kubeadm` pre-pull set), `public.ecr.aws`, `ghcr.io` (flannel), and `mcr.microsoft.com`.
zot's sync extension is configured (caching proxy `user-data`)
to mirror those upstreams plus `quay.io` / `gcr.io`, so a workload
pulling from those also flows through cache on the first hit.

**Each `hosts.toml` names the cache twice, and both spellings are
load-bearing.** containerd tries the `[host]` entries in order and then
falls back to `server`, and `server` *defaults to the upstream* when the
key is omitted -- so naming the upstream there, or leaving it out, means
any mirror miss is quietly completed against the origin from the lab's
shared egress IP. That is the path that converts an anonymous-pull
throttle into a failed pull: the throttled origin answers 429 and the
pull dies even though the cache holds -- or would shortly hold -- the
layer. Pointing `server` at the cache leaves no upstream to fall back to.
The `[host]` entry is kept alongside it because that form is what makes
containerd append the `ns=<namespace>` query parameter, which is how zot
learns *which* upstream a repository belongs to; without it requests
arrive namespace-less and zot probes its configured upstreams in order,
spending rate-limited `docker.io` lookups on images that never lived
there.

The trade is deliberate: a cache that is merely slow is fine (containerd
waits, and `image_pull_progress_timeout` bounds a genuine wedge), but a
cache that is **down** is now terminal for image pulls. The guest script
therefore probes `http://${CACHE_HOST}:5000/v2/` right after writing the
files and fails there with that reason, rather than letting the outage
resurface later as an unexplained `ImagePullBackOff`.

**Set `config_path` by matching whatever value is there, not the empty
`""`.** containerd 1.x generated `config_path = ""`; containerd 2.2
generates `config_path = '/etc/containerd/certs.d:/etc/docker/certs.d'`
-- single-quoted, nonempty, and colon-joined, which containerd 2.2
itself then ignores ([containerd#12808][ctd12808]). A substitution
anchored on `""` matches nothing there and says nothing about it, so
every `hosts.toml` goes inert and containerd pulls bypass zot while
dockerd's `daemon.json` mirror keeps working -- which makes the breakage
so quiet. The same applies to `SystemdCgroup`, which
containerd dropped from the generated default once already
([containerd#12101][ctd12101]). Both substitutions are followed by a
`grep` postcondition that exits non-zero, so the next schema change
fails at the edit instead of surfacing later as a flannel image pull
that hangs at `Init:0/2` with `/etc/cni/net.d` empty and the node
`NotReady`.

[ctd12808]: https://github.com/containerd/containerd/issues/12808
[ctd12101]: https://github.com/containerd/containerd/issues/12101

Source:
[`framework/guest/ubuntu.server.24/ubuntu.server.24.k8s.sh`](../framework/guest/ubuntu.server.24/ubuntu.server.24.k8s.sh).

---

<a id="42fa6f45-0012"></a>

## System diagnostics

<a id="42fa6f45-0013"></a>

### Defining Get-SystemDiagnostic

`framework/automation/Get-SystemDiagnostic.ps1` produces a read-only diagnostics
dump grouped into 17 sections (11b and 11c print on Linux only). The script's SYNOPSIS lists each
section and what it reports; this entry covers HOW each section is
implemented and the contracts of its helpers. Incident-driven design
rationale for specific checks is in the
[memory.md "System diagnostics" group](memory.md#system-diagnostics).

**Helpers**

- **`$script:Problems`** -- collected problem signals; printed at the
  end so the operator gets a punch list without re-reading the full
  dump. Anything that adds an entry has been flagged by a script
  reader as out-of-band.
- **`Write-Section` / `Write-Sub`** -- output helpers.
  `Write-Section` emits a banner; `Write-Sub` a sub-header.
  `Invoke-Tool` (below) streams a raw command's stdout so multi-line output
  (kubectl, docker ps) keeps its alignment. Output stays on the
  success stream so a `>` redirect by the operator captures the whole
  report.
- **`Invoke-DiagnosticSection`** -- wraps a section so a thrown
  exception does NOT abort the whole dump. The catch logs the failing
  section by name, records a Problems entry for the summary, emits
  the inner exception's `PositionMessage` (file:line:col so the line
  is jumpable from the console), and falls through to the next
  section. Rationale in
  [Yuruna memory](memory.md#why-get-systemdiagnostic-wraps-each-section-in-invoke-diagnosticsection).
- **`Invoke-Tool`** -- runs a native command and streams stdout +
  stderr. Returns nothing (output streams to the parent). Logs a
  problem on non-zero exit so the summary catches missing / broken
  tools without aborting the whole dump. The parameter is named
  `ToolArgs` (not `$Args`) because `$Args` is a PowerShell automatic
  variable.
- **`Format-ByteCount`** -- converts a byte count to a human-readable
  string (B / KB / MB / GB / TB / PB). PowerShell ships no built-in
  helper; this is small enough to inline.
- **`Get-BiosPropertyOrder`** -- returns the fixed 31-field BIOS
  contract. `Get-BiosDiagnosticLine` follows it with any newer
  `Bios*` properties in ordinal name order, so a PowerShell upgrade
  can add data without moving any established row.
- **`Format-BiosDiagnosticValue`** -- renders nulls explicitly and
  converts dates, arrays, enums, booleans, numbers, and strings to
  invariant single-line text. It does not use PowerShell's formatting
  views, terminal width, current culture, or enumeration limit.
- **`Get-BiosDiagnosticLine`** -- maps one BIOS object onto the ordered
  property list and emits one labeled line for every field. Missing
  values remain visible, and unavailable/query-error results use stable
  text so two captures remain structurally comparable.
- **`-OutFile` transcript wrapper** -- when `-OutFile` is set, captures
  via `Start-Transcript` so the file mirrors the console verbatim;
  `Stop-Transcript` runs in a `finally` block. `Tee-Object` over the
  whole script is not an option because `PSScriptInfo` + `param()`
  resist inline pipelining.
- **`logLevel` cascade** -- see `Remove-DeploymentResource.ps1` for the shared
  rationale (each level shows itself plus all higher-priority
  streams).

**Section internals**

**1. HOST** -- platform-conditional. Windows uses
`Win32_OperatingSystem` for OS/version/uptime, and the registry's
`CurrentVersion` key for the UBR, which
identifies the installed cumulative update and which BuildNumber does
not carry, and for `DisplayVersion`, which names the feature release and
stays the same across a cumulative update: the OS line reads
`<Caption> <DisplayVersion> (build <CurrentBuild>.<UBR>)`. A
`Restart pending:` line follows, naming the
servicing keys that exist (`WindowsUpdate\Auto Update\RebootRequired`,
`Component Based Servicing\RebootPending`), or `no`. A key that cannot be
read counts as absent. The JSON sidecar carries the same reading as
`windowsOs` (`build`, `displayVersion`, `restartPending`,
`restartPendingSources`), where the startup recovery finds the build a cycle
that a restart later aborted ran on. macOS/Linux use
`uname -a` + `uptime` (plus `sw_vers` on macOS, `/etc/os-release` on
Linux).

**1b. BIOS** -- occupies the same position after HOST on every platform.
On Windows it makes one `Get-ComputerInfo -Property 'Bios*'` call, then
renders the result without `Format-List` or the default object view. The
canonical property order is:

`BiosCharacteristics`, `BiosBIOSVersion`, `BiosBuildNumber`,
`BiosCaption`, `BiosCodeSet`, `BiosCurrentLanguage`,
`BiosDescription`, `BiosEmbeddedControllerMajorVersion`,
`BiosEmbeddedControllerMinorVersion`, `BiosFirmwareType`,
`BiosIdentificationCode`, `BiosInstallableLanguages`, `BiosInstallDate`,
`BiosLanguageEdition`, `BiosListOfLanguages`, `BiosManufacturer`,
`BiosName`, `BiosOtherTargetOS`, `BiosPrimaryBIOS`, `BiosReleaseDate`,
`BiosSerialNumber`, `BiosSMBIOSBIOSVersion`, `BiosSMBIOSMajorVersion`,
`BiosSMBIOSMinorVersion`, `BiosSMBIOSPresent`,
`BiosSoftwareElementState`, `BiosStatus`,
`BiosSystemBiosMajorVersion`, `BiosSystemBiosMinorVersion`,
`BiosTargetOperatingSystem`, `BiosVersion`.

Dates use UTC ISO 8601,
arrays are complete rather than truncated by `$FormatEnumerationLimit`,
and all values are escaped onto one invariant line. Linux reports world-readable DMI identity and CPU microcode revisions.
Other non-Windows hosts and failed Windows queries retain the section with
stable unavailable/error output. `BiosSerialNumber` and `BiosIdentificationCode` can uniquely
identify hardware, so diagnostic captures containing this section are
sensitive artifacts.

**2. CPU** -- Windows: `Win32_Processor`. macOS: `sysctl` +
`top -l 1`. Linux: parses `/proc/cpuinfo` and `/proc/loadavg`. The
"model name" line may be missing on ARM cores / qemu-KVM generic CPU
/ container-stripped cpuinfos; the script falls back to
`(unknown -- no "model name" line in /proc/cpuinfo)` rather than
blowing up on `-f` format. `$cores` is defaulted to 0 so the
`loadavg` branch has a sane denominator. `@(...)` wraps the
processor-line count so `.Count` is always an int. Failure-mode
rationale in
[Yuruna memory](memory.md#why-the-cpu-section-guards-against-proccpuinfo-automationnull).

**3. MEMORY** -- Linux iterates `/proc/meminfo` with a literal
`foreach` rather than `$mi -match '...'` because the latter is filter
semantics and `$Matches` after an array match is unreliable for
capture extraction. Flags >= 90 % used.

**4. DISK** -- Windows: `Win32_LogicalDisk DriveType=3`. macOS/Linux:
`df -h` for the human-readable view, then `df -Pl` for portable
parseable output. Any file system at >= 90 % is flagged.

**5. GPU** -- prefers `nvidia-smi`; falls back per-platform
(`Win32_VideoController`, `system_profiler SPDisplaysDataType`,
`lspci -nnk`).

**6. NETWORK** -- interfaces, default route, and a DNS sanity probe
(`one.one.one.one` -- a name that should always resolve from a
healthy host).

**7. TOP PROCESSES** -- `Get-Process` sorted by CPU and by working
set.

**8. RECENT EVENTS** -- Windows: `Get-WinEvent System Level=Error`
(last hour). Linux: `journalctl -p err -n 20 --since '1 hour ago'`.
macOS: `dmesg | tail -n 30` (`log show --last 1h` is slow; dmesg
covers the most useful signal).

**9. DOCKER** -- `docker info` short-circuits with a single problem
when the daemon is unreachable. The image listing parses the
human-readable `--format` Size column (`359MB` etc.) into bytes so
it can sort largest-first; an unfiltered table listing dumps every
layer, which on a busy build host drowns the rest of the report.
A `/v2/_catalog` probe of
`http://localhost:5000` checks the yuruna local registry: if
reachable, its repositories are listed; an empty catalog is a problem
because it means no images have been pushed (or the registry's storage
was reset). 3-second timeout so the probe can't hang on a wedged
registry container. `/v2/_catalog` has no auth in the default
yuruna registry config.

**10. KUBE** -- `kubectl version --output=json` (since `--short` is
deprecated). Surfaces nodes, namespaces, pods, services,
deployments, DaemonSets, StatefulSets, jobs/cronjobs, ingresses,
PV/PVCs, configmap/secret counts. Warning events use
`--sort-by .lastTimestamp` (ascending) and tail the last 100. Helm
releases are listed and any release not in `deployed` / `superseded`
states is flagged; `superseded` is what a prior revision moves to
after a successful upgrade. Empty namespaces (no Pods AND no
Deployments, excluding the k8s built-ins `default`, `kube-system`,
`kube-public`, `kube-node-lease`, `kube-flannel`) are flagged.
`kubectl port-forward` runs as a host process -- `Win32_Process` on
Windows, `/bin/ps` on Unix -- because it's not a cluster resource.
Failure-mode rationale for helm + empty-namespace flagging in
[Yuruna memory](memory.md#why-get-systemdiagnostic-flags-helm-releases-not-in-deployedsuperseded-states).

**11. HOST DETAIL** -- includes the runner process tree on every platform.
The Linux-specific detail includes the networking
blueprint (netplan, `/etc/resolv.conf`, `/etc/hosts`, resolvectl /
systemd-resolve); runtime networking state (`ip route`,
`ss -tulpn`, `ping`); firewall (`iptables -t filter -S` + `iptables -t nat -S`,
capped at 200 lines each); kernel signals (`dmesg -T` last 100
lines + full-ring OOM and hardware-error scan); virtualization
kernel modules (`lsmod` filtered to KVM / virtio / Hyper-V / VMware
/ VirtualBox / Xen prefixes); `journalctl -xe` last 100 lines with
PowerShell `ScriptBlock_Compile_Detail` entries redacted (see
[Yuruna memory](memory.md#why-the-journalctl-sample-redacts-get-systemdiagnostics-own-script-echo));
container runtime journals for docker / containerd / kubelet (last
100 warning+ since 6 h ago); CNI plugin presence under
`/opt/cni/bin/` and config under `/etc/cni/net.d/`. Each sub-section
degrades gracefully when its tool/file is absent. Tool quirks:
- `ss -p` needs `CAP_NET_ADMIN` / root to attach process info;
  without it `ss` still lists sockets, just with empty users.
- `ping -W 2` caps each probe at 2 s so a black-hole route can't
  hang the whole dump (max ~6 s total).
- `iptables` needs `CAP_NET_ADMIN` -- as an unprivileged user it
  answers only "Permission denied", so it runs through the same
  privilege prefix as the process and journal probes; `ss -tuln`
  runs unprivileged (no `-p` so no root needed to read other users'
  `/proc` entries).
- `dmesg -T` pretty-prints kernel timestamps. On Ubuntu 24.04
  `/proc/sys/kernel/dmesg_restrict=1` by default so unprivileged
  callers get EPERM; the failure is treated as informational.

**11c. GUEST PROVISIONING (Linux)** -- Linux-only side-channel
collector for the `pwsh_retry`-wrapped actions in guest update
scripts (see
[`Defining yuruna retry lib`](network.md#defining-yuruna-retry-lib)).
Lists `/var/log/yuruna/`, then cats every `*.log` under it with
size-tagged headers. Any log containing the
`_yuruna_retry` exhaustion string `all N attempts exhausted` is
flagged as a problem so the SUMMARY catches it (the wrapped
action retried until the cycle aborted). Adds the last 80 lines
of `journalctl -u systemd-resolved --since '15 min ago'` so a
DNS-side explanation is visible without re-shelling into the
guest, and a current `Get-PSRepository` /
`Get-PackageProvider -ListAvailable` / module snapshot so the
operator can compare against the preflight state captured in
the log at install time. That log holds a preflight only when the
parser needed repair, taken before the install, so the snapshot is
not a copy of it. `Get-PSRepository` and `Get-PackageProvider` run in a
child `pwsh -NonInteractive` under a five-second deadline: loading
PowerShellGet can take a slow guest's whole diagnostic budget, and every
later section with it, and a module load stuck in-process cannot be
stopped. The deadline is sized to leave room for the sections after
this one inside the guest diagnostic's 60-second per-command SSH budget:
a slow guest reaches this section late in that budget. A part finished
before the deadline prints; a stopped one says so and raises
`DIAG.probe-timeout`. The module versions come from
`Get-Module -ListAvailable`, which loads nothing, in the report's own
process, so they print even when the child is stopped. Rationale in
[Yuruna memory](memory.md#why-ubuntu--al2023-guest-update-scripts-wrap-install-module-powershell-yaml-with-pwsh_retry).

**12. YURUNA PROJECT** -- surfaces three artifacts that pinpoint
deploy-time issues otherwise visible only as opaque kubelet errors
hours later:

- **(a) `resources.output.yml`** -- the bridge between
  `yuruna resources` (writes it) and `yuruna components` /
  `yuruna workloads` (read it). The parser is line-by-line WITHOUT
  the `powershell-yaml` module so the diagnostic still works on a
  fresh box. Two heuristics flag known failure modes:
  1. A top-level key whose value is empty AND no indented nonblank
     line follows is a "block present but empty" -- exactly what
     produces empty `registryLocation` lookups in Helm.
  2. A nested `value:` field with nothing after the colon means
     `tofu output` captured the field but its value was empty/null.
- **(b) Errors / failures / warnings under `.yuruna/`** -- grep
  across every `.yuruna/` working folder. Two filters keep the dump
  signal-only:
  - **Skip patterns**: `.terraform/providers/` paths, binary /
    archive extensions (`.exe`, `.dll`, `.so`, `.zip`, `.iso`,
    `.qcow2`, `.vhd*`, image files, `.pdf`, etc.), and files over
    5 MB.
  - **Identifier denylist**: PowerShell preference variables
    (`ErrorAction*`), helm/k8s threshold knobs (`failureThreshold*`),
    log-level constants (`WarningLevel*`). Denylist mechanism is in
    [Yuruna memory](memory.md#why-the-yuruna-grep-filters-trigger-word-identifiers-via-a-denylist).
- **(c) Recent cycle footprint** -- top-100 most recently modified
  files under any `.yuruna/`, with mtime + size. See
  [Yuruna memory](memory.md#why-the-diagnostic-shows-recent-yuruna-file-mtime-as-cycle-footprint)
  for the design rationale.

Path is resolved from `$PSScriptRoot` (the `framework/automation/` folder) so
the section works regardless of where the operator launched pwsh.

**14. SUMMARY** -- list of problems detected. Intentionally OUTSIDE
`Invoke-DiagnosticSection` -- see
[Yuruna memory](memory.md#why-summary-is-outside-invoke-diagnosticsection).
`Stop-Transcript` failures in the cleanup `finally` are swallowed
(best-effort tee for the operator; a transient transcript error must
not drown the dump in red text).

Source:
[`framework/automation/Get-SystemDiagnostic.ps1`](../framework/automation/Get-SystemDiagnostic.ps1).

---

<a id="42fa6f45-0014"></a>

## VM provisioning policies

<a id="42fa6f45-0015"></a>

### Defining the VM core-count policy

Every `New-GuestVM.ps1` script in this repo assigns vCPUs to its guest from
the host's capacity. The default rule is:

```
vmCores = max(4, floor(hostCores / 2))
```

The **test guests on the Ubuntu KVM host** (amazon.linux.2023,
ubuntu.server.24, ubuntu.server.26, windows.11) apply a small-host
clamp instead:

```
vmCores = min(hostCores - 1, max(2, floor(hostCores / 2)))
```

`hostCores` is detected per platform:

| Platform        | Detection                                                  |
|-----------------|------------------------------------------------------------|
| Windows Hyper-V | `Win32_Processor.NumberOfCores`, summed across all sockets |
| macOS UTM       | `sysctl -n hw.physicalcpu`                                 |
| Ubuntu KVM      | `nproc --all` (installed **threads**, not physical cores)  |

**Rationale.** Floor-half-of-host is generous enough for typical yuruna
test workloads (k8s cluster bring-up, image pulls, helm renders, .NET /
Java builds) without starving the host of cycles for the runner, host
service, and VM management itself. The 4-core floor is the practical
minimum for `kubeadm` + `containerd` + `dockerd` plus a small workload:
below 4 the guest churns at startup and cycles flake (kubelet self-heal
loops, helm install timeouts).

**Why the clamp on small KVM hosts.** On Ubuntu KVM, `nproc` counts
hardware threads, so a 4-thread host (2 physical cores) evaluates the
default rule to `max(4, 2) = 4` -- every guest gets the whole machine. With
more than one guest up (plus the runner and OCR polling on the same
host), the oversubscription can deschedule a guest's vCPUs for seconds
at a time; an OS installer then appears frozen on the console until
the sequence step times out. The clamp keeps at least one thread for
the host and accepts a 2-vCPU guest as the honest small-host sizing --
2 vCPUs that actually run beat 4 that contend 3-to-1. On hosts with 8+
threads the clamp evaluates identically to the default rule.

**Failure mode.** If the host has fewer than 4 cores total, `New-GuestVM.ps1`
exits non-zero rather than silently provisioning an
under-sized guest that will time out later in the cycle. The operator
must either run on a larger host or edit the specific guest's
`New-GuestVM.ps1` to override the policy.

**Infra guests keep the default rule.** The infra-service VMs
(caching proxy, stash service, download agent,
pool control service) stay on the default rule: they normally run on
dedicated hosts where taking half the threads is the point, and their
sizing is coupled to service budgets (Squid `cache_mem`, SCP receive)
rather than to cycle co-tenancy. ARM64 Hyper-V caps the shared Linux
service builder at two vCPUs. Its Ubuntu Server test builder also caps
Ubuntu 24 at two and provisions Ubuntu 26 with one; the Ubuntu 26 sequence
raises that to two offline before kubeadm. These caps also constrain
explicit core requests.

**Related runner guard.** On hosts with four threads or fewer, the runner stops the
other test guests in the cycle before it prepares the next guest. This rule in
`framework/runner/modules/Test.InnerRunner.psm1` prevents another test guest from
using the host during OS installation.

**Explicit overrides.** The macOS 26 guest's `-CpuCount` parameter
exists because the IPSW restorer's minimum varies by macOS version.
Passing `-CpuCount <n>` overrides the policy, but `<n>` must still be
>= 4 or `New-GuestVM.ps1` exits with the same error. Ubuntu Server 24 and 26
also accept `-Cores`, clamped to host capacity and the ARM64 Hyper-V
provisioning caps above.

Source files (the guest wrappers apply the policy directly or through shared builders):

- `framework/host/macos.utm/guest.<amazon.linux.2023|ubuntu.server.24|ubuntu.server.26|windows.11|caching-proxy-service|stash-service|download-agent-service|pool-control-service|macos.26>/New-GuestVM.ps1`
- `framework/host/windows.hyper-v/guest.<amazon.linux.2023|ubuntu.server.24|ubuntu.server.26|windows.11|caching-proxy-service|stash-service|download-agent-service|pool-control-service>/New-GuestVM.ps1`
- `framework/host/ubuntu.kvm/guest.<amazon.linux.2023|ubuntu.server.24|ubuntu.server.26|windows.11|caching-proxy-service|stash-service|download-agent-service|pool-control-service>/New-GuestVM.ps1`

<a id="42fa6f45-0016"></a>

### Defining the VM memory policy

Unlike the core count, the memory default does not depend on host capacity.
The table lists defaults for direct `New-GuestVM.ps1` builds. The caching proxy launcher selects a memory profile separately.

| Guest               | Hyper-V | macOS UTM        | Ubuntu KVM |
|---------------------|---------|------------------|------------|
| `amazon.linux.2023` | 12 GiB  | 12 GiB           | 4 GiB      |
| `ubuntu.server.24`  | 12 GiB  | 12 GiB           | 8 GiB      |
| `ubuntu.server.26`  | 12 GiB  | 12 GiB           | 8 GiB      |
| `windows.11`        | 12 GiB  | 12 GiB           | 8 GiB      |
| `caching-proxy-service`     | 12 GiB  | 12 GiB           | 12 GiB     |
| `stash-service`     | 2 GiB   | 2 GiB            | 2 GiB      |
| `download-agent-service` | 2 GiB | 2 GiB          | 2 GiB      |
| `pool-control-service` | 2 GiB | 2 GiB            | 2 GiB      |
| `macos.26`          | --       | 8 GiB (`-MemoryMiB`) | --        |

**Rationale.** 12 GiB carries the heaviest guest workload the cycles run: a
single-node `kubeadm` cluster (control plane + containerd + pulled images,
~3-4 GB) alongside a `dotnet-sdk` build/run. It is a ceiling, not a
reservation the guest is expected to fill.

**Hyper-V reserves the full amount.** `Set-VM` sets Startup = Minimum =
Maximum, i.e. dynamic memory is off, so a guest holds its whole allocation
for the life of the VM. That is why a leftover guest from a previous cycle
starves the next one with `0x800705AA` (insufficient system resources)
until it is torn down -- the runner's cleanup paths exist for exactly that.

**KVM guests are sized down** to the minimum that carries the workload
rather than matching the Hyper-V / UTM allocation, because every extra GiB
per VM subtracts from how many guests a KVM host can run concurrently in a
busy pool.

**The caching proxy launcher pairs VM memory with Squid's `cache_mem`.**
`Start-CacheVM.ps1` sets 8 GiB with `cache_mem 3 GB` for a
standalone host, or 12 GiB with `cache_mem 7 GB` for a Syzygy host.
The larger Squid cache uses 58% of the VM. Both profiles leave room for the
zot OCI registry, which needs about 2 GiB. With swap masked, an OOM is unrecoverable.
Tune VM RAM, `cache_mem`, and zot together -- see
[caching.md](caching.md#42f6b05f-003c).

**The extension services share one 2 GiB default allocation**, a working-set fit
rather than a budget. None of the three holds a large resident set: the
stash streams an SCP receive to disk next to a SQLite metadata writer,
the download agent streams artifacts through to the pool share instead
of buffering them in RAM, and the pool control service serves registry reads beside
short-lived pwsh CLI invocations. Because all three hosts pin the
allocation, the number that matters on a host carrying several of these
at once -- a standalone host runs the caching proxy and stash, plus
the download agent when it opts in -- is their **sum**, committed whether or
not the guests touch it. Every GiB left in them subtracts directly from
what the test guests on the same machine can start with. The
caching proxy is the one that cannot join the default allocation, for the
`cache_mem` reason above.

What sets the default allocation is not steady state but first boot: each guest is
an Ubuntu Server cloud image whose bring-up script installs `golang-go`
and compiles the service in-guest, with no swap configured. The stash is
the largest of the three builds -- its pure-Go SQLite driver is the
biggest compile in any of the graphs -- and peaks near 1.1 GB cold, on
both `amd64` and `arm64`; the download agent and pool control service build
stdlib-only graphs in about 0.4 GB. The peak does not grow with the
guest's vCPU count, so a large host's wider `go build` parallelism does
not raise it. That is the number the 2 GiB has to carry, and the reason
it cannot go lower without moving the build out of the guest. The size
is not only a measurement: complete cycles carry it on all three host
drivers, both against a central pool and standalone, with every service
built from scratch in-guest.

**Changing it.** Edit the guest's `New-GuestVM.ps1`; the value is expressed
differently per host -- Hyper-V takes `-MemoryStartupBytes` /
`-MemoryMinimumBytes` / `-MemoryMaximumBytes`, which must move **together**
(a Startup above Maximum is rejected); macOS UTM substitutes
`__MEMORY_SIZE__` (MiB) into the `config.plist` template; KVM passes
`--memory` (MiB) to `virt-install`. The setting applies only to **new VMs**.
To change the memory of an existing VM, create it again or follow the
[host instructions](../framework/host/read.more.md).

Host sizing assumes this: the 32 GB host minimum in
[install.md](install.md) is what lets a cycle hold a guest plus the cache
VM without the host itself swapping.

---

<a id="42fa6f45-0017"></a>

## Status pages (UI)

<a id="42fa6f45-0018"></a>

### Defining the status-page browser baseline

This requirement applies to **all Yuruna web interfaces**. It includes
`framework/runner/status/index.html`, `framework/runner/status/config.html` and all
future pages in `framework/runner/status/`. It also applies to all extension
services in `framework/runner/extension/*/server/internal/httpsrv/web/`. These
include the pool control service, stash, download agent and future services.
All of them are written so they render correctly on **Safari 16 /
Safari iOS 16** -- the macOS Ventura contemporaries -- and on Chrome
and Firefox 105 or later.

Every color token is a CSS custom property (`var(--...)`). Each
property is defined once, in a `:root` block, and its only
redefinition sits behind `@media (prefers-color-scheme: dark)`, so a
token carries exactly one value per theme and the palette can be read
out of the stylesheet without tracing a cascade.

ES2022 syntax and APIs run natively: arrow functions, template
literals, `async`/`await`, destructuring, optional chaining, nullish
coalescing, default parameters, spread/rest, `for-of`, classes with
private fields, `Object.hasOwn` and `Array.prototype.at` all parse and
run with no transform step in front of them. Wrap each page's code in
an IIFE all the same -- that rule is scope hygiene, keeping helpers
off the global object where two pages sharing a runtime would collide,
and it has nothing to do with which syntax parses.

The CSS and DOM these pages reach for need no guard either. CSS Grid,
flex and grid `gap`, the `inset` shorthand, logical properties such as
`margin-inline`, `aspect-ratio`, `:focus-visible`, `accent-color`,
`env()` / `max()` safe-area insets, `<dialog>`, `fetch` with
`AbortController`, `PointerEvent`, `Element.closest` and
`KeyboardEvent.key` are all present across the floor.

A short list sits above the floor and ships behind `@supports` or a
feature test, with the plain path complete on its own: CSS nesting
(Safari 17.2), `:has()` (Firefox 121), container queries (Firefox
110), `text-wrap: balance` (Chrome 114), the dynamic viewport units
`dvh` / `svh` (Chrome 108) -- written after a plain `vh` declaration
of the same property, so the engine that cannot parse the second keeps
the first -- and class static initialization blocks (Safari 16.4).
Each is bounded by the ONE engine that shipped it last, and those
versions move: check current support data before adding to this list
or dropping a guard from it.

Each extension service loads
[`framework/runner/extension/extension-sdk/webui/assets/yuruna.core.js`](../framework/runner/extension/extension-sdk/webui/assets/yuruna.core.js)
before its own scripts. This shared browser runtime supplies the page controls, JSON
client and table components. It
exposes `Y.key(ev)`, a thin normalizer that returns `''` when there is
no event or no key on it, so the six keyboard handlers that call it
compare against a string instead of each guarding the call.

**How the floor is held.** The floor is an engine anyone can run: a
Mac on Ventura or later opens these pages in Safari 16, and Chrome and
Firefox 105 are several years behind what a current desktop carries.
A page that breaks at the floor breaks in front of whoever changed it,
so checking a change means opening the page.

Two rules in this section are deliberate choices rather than engine
limits:

- A feature newer than the floor is a progressive enhancement. It
  goes behind `@supports` or a feature test, and the page is complete
  without it.
- One runtime per surface. A service asks the shared `webui` package
  for an asset instead of keeping its own copy, so a fix to the
  chrome or the JSON client reaches every service UI at once, and a
  page cannot drift onto its own private runtime unnoticed.

<a id="42fa6f45-0019"></a>

### Defining the status-page mobile and dark-mode hardening

All status pages read color tokens from CSS properties in `:root` of
[`framework/runner/status/yuruna.common.css`](../framework/runner/status/yuruna.common.css).
A `@media (prefers-color-scheme: dark)` block changes the palette. The same rules
apply to the two themes, so operators can reduce glare at night without changes to
individual pages.

Touch targets reach the iOS HIG / Material Design floor: every
`.meta-btn` and bare `<button>` inherits `min-height: 2.75rem` and
`min-width: 2.75rem` (44 px / 48 dp) from the `.yuruna-touchable`
rule so a phone-sized finger can hit them. The shared chrome's
`.menu-button` sets its own, tighter metrics on the desktop and
claims the full touch square at `max-width: 600px`, where it also
drops its label and keeps only the glyph.

`@media (max-width: 600px)` trims side padding so the dashboard reads
on a 375 px portrait phone without horizontal scrolling. The header
bar itself does not reflow: its one variable-width item (the machine
identity) truncates rather than pushing the menu off the screen.

<a id="42fa6f45-001a"></a>

### Defining the status-page visibility-aware polling

Status pages that refresh on a `setInterval` / countdown would burn
cellular battery when a phone tab is left in the background.
[`framework/runner/status/yuruna.common.js`](../framework/runner/status/yuruna.common.js)
exports `Yuruna.startVisibilityAwarePolling`, which returns a controller. Each second
the page calls `.tick()`. The controller first reads `document.hidden`. If the tab is
hidden, it prevents the fetch and stops the countdown at `...`. On `visibilitychange`
back to visible the
countdown resets to 0 so the operator sees a fresh reload at once.

<a id="42fa6f45-001b"></a>

### Defining the status-page cache policy

Every `.html` response from `Start-HostService.ps1` carries
`Cache-Control: public, max-age=60, must-revalidate`, and each HTML
file includes a matching `<meta http-equiv="Cache-Control">` tag.
Operators often browse the status page through a shared caching proxy
(`Test-CachingProxy -SetHostProxy`, corp proxy, etc.); without a
cache window the dashboard re-fetches on every navigation/poll, and
a `no-store` header leaks stale content through some intermediary
clients. `max-age=60 + must-revalidate` bounds staleness at 60 s -- on
the next access after that, the client must revalidate. The server issues
an ETag for the final localized HTML and returns 304 for a matching
If-None-Match, or 200 with the current body otherwise; If-Modified-Since
matching is not implemented. Content-Language and Vary: Accept-Language
keep validators specific to the selected locale. The meta tag is the
belt to that brace, covering
intermediaries that forward HTTP headers but not every client path.

Other extensions (`.json`, `.txt`, `.css`, `.js`, `.sh`, `.ps1`,
`.psm1`, `.yml`, `.yaml`, `.md`) are served `no-store` so polled
data lands fresh, except content-addressed locale catalogs: their captured
bytes carry an ETag and a one-year immutable cache policy.

<a id="42fa6f45-001c"></a>

### Defining the status-page HostInfo aggregator

`Yuruna.getHostInfo()` (in
[`framework/runner/status/yuruna.common.js`](../framework/runner/status/yuruna.common.js))
returns a Promise that resolves to a single object aggregating the
host-level data the status pages need. Three sources are
fetched in parallel; the result is cached for the lifetime of the
page so additional consumers do not re-fetch.

| Field         | Source                    | Notes |
|---------------|---------------------------|-------|
| `repoName`    | `status.json.repoUrl`     | Trailing path segment, `.git` stripped, first letter upper-cased. |
| `version`     | `/yuruna-repo/VERSION`    | First line only. |
| `hostname`    | `status.json.hostname`    | Falls back to `window.location.hostname`. |
| `host`        | `status.json.host`        | `host.` prefix stripped. |
| `ipAddresses` | `/runtime/ipaddresses.txt`  | Raw text, trailing whitespace stripped. |

Each field is `null` (or `''` for hostname) when its source is
unavailable; the renderer is expected to no-op rather than throw.

`Yuruna.populateHeader()` consumes HostInfo to fill `#header-title`,
`#header-version`, and `#header-machine` in one pass. Callers that
need to refresh the machine identity from live polled data (e.g. the
dashboard's `renderStatus`) call
`Yuruna.renderHeaderMachine(el, name, host)` directly with the
freshly polled fields.

<a id="42fa6f45-001d"></a>

### Defining the status-page header anatomy

Every status page renders the same header shape as the three
extension service UIs, from a page-chrome
stylesheet block kept byte-identical across all four stylesheets
(`Test.ExtensionUIChrome.Tests.ps1` fails when the copies drift):

```
<header class="app">
  <div class="brand">
    <span class="name"><a href="index.html"><span id="header-title">Yuruna</span></a></span>
    <span class="version" id="header-version"></span>
  </div>
  <span class="spacer"></span>
  <span class="machine" id="header-machine"></span>
  <div class="menu">...</div>
</header>
```

| Element            | Populated by                           | Content                              |
|--------------------|----------------------------------------|--------------------------------------|
| `#header-title`    | `Yuruna.populateHeader`                | Capitalized repo name (`Yuruna`, `Yurunadev`, ...). Hard-coded `Yuruna` is the no-JS fallback. |
| `#header-version`  | `Yuruna.populateHeader`                | `v<VERSION>` from the project root.  |
| `#header-machine`  | `Yuruna.populateHeader` then per page  | Hostname stack (`name` / `(host platform)`), linking to the host diagnostic. |

Navigation is the menu in the top-right corner, never a per-page
button: `Status`, `Config`, `Performance`, `Diagnostics`, then a rule and
the outbound `Guide`. Its links are static markup, so every page
stays reachable if the script fails; `Yuruna.initMenu` only wires
open/close, and runs ahead of the per-page handler so an open panel
gets first refusal on `Escape` (which the config editor otherwise
reads as "discard and leave").

Because the rem-sized chrome resolves against the root element, the
base font size belongs on `body` and never on `html`: a `15px` root
rescales the whole bar -- title, version, menu button, bar height --
against every other Yuruna UI, with no rule anywhere saying so.

<a id="42fa6f45-001e"></a>

### Defining the status-page hostinfo dump

Select the host name in the header of any status page to open
[`diagnostics.html`](../framework/runner/status/diagnostics.html). The page shows results from
[`framework/automation/Get-SystemDiagnostic.ps1`](../framework/automation/Get-SystemDiagnostic.ps1).
The script runs on the host that supplies the page. It does not run on a guest.

Round trip:

1. The page's bootstrap fires a `GET /control/host-diagnostic`.
2. The host service launches the detached worker
   [`framework/runner/modules/Invoke-HostDiagnosticWorker.ps1`](../framework/runner/modules/Invoke-HostDiagnosticWorker.ps1)
   and answers `202` with `{action: "pending", runID, retryAfterSeconds: 3}`.
   The worker runs the script in a child `pwsh` (`pwsh -NoLogo -NoProfile
   -NonInteractive -ExecutionPolicy Bypass -WorkingDirectory <repoRoot>
   -Command <wrapper>`, where the wrapper sets UTF-8 console output and
   dot-sources the script named by `YURUNA_HOST_DIAGNOSTIC_SCRIPT`) under a
   time limit, captures stdout and stderr, and
   writes the report and a state record to the host's private
   `host-diagnostic/` directory under `$HOME/.yuruna/host-repair/`. The
   stored report is at most 4 MiB of UTF-8, the most the route serves;
   a longer one is cut between characters and ends with a truncation
   notice.
3. The page asks again after the advertised wait, one request at a time.
   Once the run has finished, the route answers `200` with the report as
   `text/plain; no-store` (a run that finished in the last 15 seconds is
   served as is; one whose report cannot be sent is served as its
   failure sentence, never answered with a new run).
4. The page renders the text inside a `<pre>` with
   `white-space: pre-wrap` so the diagnostic's column-aligned tables
   keep their layout while still wrapping on narrow viewports.

**Why a child `pwsh`.** The host service already runs in pwsh, but
invoking the diagnostic in-process would interleave the script's
transcript writes with the server's own logging and could mutate
global preference variables
(`InformationPreference`/`WarningPreference`/etc.) the script sets
for its `-LogLevel` handling. A child process keeps those
side-effects isolated.

**Why a private result file.** The latest report is always
`$HOME/.yuruna/host-repair/host-diagnostic/result.txt` -- one canonical
"most recent host diagnostic" an operator can read from the shell
without timestamped clutter. That directory is outside every tree the
host service serves; reading the report through the server takes the
same `/control/host-diagnostic` request.

**Why a detached worker.** The host service handles one request at a
time, and the diagnostic reaches tools that can take minutes or never
answer (`system_profiler`, `scutil`, `lsof`, the hypervisor client).
Run inside the request loop, one slow call parked every route --
including the read-only status page an operator opens to see whether
the host is alive at all. The worker runs one diagnostic at a time: a
second request while it runs is answered `pending` rather than given a
second run, and a finished report is reused for 15 seconds.

**Why the hostname is the click target.** It is the same string the
operator reads at the top right of every page, so the affordance
"click my host to see its diagnostic" needs no extra label. The link
is styled (`a.hm-name`) to read as plain text at rest,
underlining only on hover.

**Host operations below the report.** The bottom of the page holds the
host's **Update host** section
([POST /control/host-update](control-routes.md#post-controlhost-update))
and, while the host advertises a repair it can run, its **Repair host**
section
([POST /control/host-repair](control-routes.md#post-controlhost-repair)).
Each has its own live region, so its progress never overwrites the report.
The Configuration page keeps **Save and start cycle**.

<a id="42fa6f45-001f"></a>

<a id="defining-the-status-page-caching-proxy-service-banner"></a>

### Defining the status-page caching proxy banner

`$env:YURUNA_RUNTIME_DIR/caching-proxy-service.txt` is rewritten when
`Start-HostService.ps1` launches the host service and runs its
`Resolve-CachingProxyUrl` probe. A cycle reuses a healthy server
at the same framework commit; restart the service to refresh the reading
after bringing the cache up or down. The file contains trusted
server-generated HTML -- possibly an `<a href>` to the cache's dashboard
landing page -- and the dashboard applies that href to the "Latest
cycle" Dashboards link via `setAttribute` (not `innerHTML`, so the
fetched markup is never injected). The dashboard re-fetches the
file on every `loadStatus()` poll so a page left open sees an updated
reading within one poll interval, even across cycles.

<a id="42fa6f45-0020"></a>

### Defining the status-page banner

Every status page (`index.html`, `config.html`, `diagnostics.html`)
renders the same `#banner` strip just below the header, so an
operator switching between the dashboard, the config editor, and the
host-diagnostic dump sees the same color + dot + text for the same
runner state.

**State precedence and colors** (highest priority first):

| State     | Background | When fired                                    |
|-----------|------------|-----------------------------------------------|
| `stopped` | `#374151`  | `control/runner-status` reports `running:false` -- the runner process is dead. Always wins, so a page left open after a stop doesn't look "live". |
| `paused`  | `#ca8a04`  | Pause-state text is non-null (see below); amber pulse on the dot is suppressed (would clash with the meaning). |
| `fail`    | `#dc2626`  | `data.overallStatus === 'fail'`               |
| `pass`    | `#16a34a`  | `data.overallStatus === 'pass'`               |
| `running` | `#2563eb`  | `data.overallStatus === 'running'`. The dot pulses (`@keyframes pulse`) so a hung tab is visually distinct from a fresh load. |
| `idle`    | `#6b7280`  | No data and runner not stopped (e.g. fresh host). |

**Pause-state text decision.** Four pause signals interact:

- `data.stepPaused` (server flag) -- operator clicked "Pause after step".
- `data.cyclePaused` -- operator clicked "Pause after cycle".
- `data.labHold` / `data.labHoldAreas` -- the runner is holding for a lab service that is down.
- `current-action.json.code` -- written by `Invoke-Sequence`; `sequence_paused_waiting_resume` means the runner has reached the step boundary. The `line` field supplies display text.

```
stepPaused && code === 'sequence_paused_waiting_resume' -> "Test paused" (plus the hold's age from 2 min, and the live guest when known)
stepPaused                                             -> "Test pausing (after step)"
cyclePaused && status !== 'running'                    -> "Test paused" (plus the hold's age from 2 min)
cyclePaused                                            -> "Test pausing (after cycle)"
labHold                                                -> "Lab hold -- waiting for <areas>" (or "a lab service" when no area is named)
otherwise                                              -> null (use the status-based text)
```

Step pause wins over cycle pause because the step boundary is
always reached first. The banner is amber whenever any pause text
fires; the per-guest action pill stays its normal color until the
runner is actually waiting for resume, so the operator can tell
"armed but still working" from "stopped at the boundary".

**Polling cadence.** All three pages poll the same triple:
`runtime/status.json` + `runtime/current-action.json` +
`control/runner-status`. The dashboard (`index.html`) shows a
visible countdown badge; `config.html` and `diagnostics.html` poll
silently. The interval is **60 seconds** across all pages --
matched to the `Cache-Control: max-age=60` window so each poll
crosses the cache boundary cleanly. Faster polling would either
land on a cache hit (no fresher data) or fight the cache for the
same ETag-less file; slower polling would let a finished cycle go
stale on the editor pages longer than the cache window.

**User-account row** (`diagnostics.html` only). The right-aligned
`User account: <name>` text shows the OS account the
`Start-HostService.ps1` pwsh process is running as -- surfaced via
`GET /control/runtime-env` -> `serverUserAccount`
(`[Environment]::UserName`, cross-platform). Useful when sudo /
Run-As elevation is in play or on a host with multiple operator
accounts. Rendered as plain `<span>` text on a transparent
background so it blends into the banner color in any state; not
present on `index.html` (dashboard real estate is denser) or on
`config.html` (the editor is operator-facing so the account is
implicit). Fetched once per page load -- the value is stable for the
server process's lifetime.

**Page-specific extras.** Beyond the shared banner contract, only
`index.html` carries Pause buttons (`Pause after step`, `Pause after
cycle`), a Continue button when a break action is parked
(`runtime/break-active.json`), and the visible refresh countdown.
Those are dashboard concerns; the other pages keep the banner
display-only.

<a id="42fa6f45-0021"></a>

### Defining the status-page dashboard

[`framework/runner/status/index.html`](../framework/runner/status/index.html). The operator's
landing page; one yuruna.link reference at the top of the file points
here. Subsystems covered separately:
[banner state](#defining-the-status-page-banner),
[header anatomy](#defining-the-status-page-header-anatomy),
[HostInfo aggregator](#defining-the-status-page-hostinfo-aggregator),
[cache policy](#defining-the-status-page-cache-policy),
[browser baseline](#defining-the-status-page-browser-baseline),
[caching-proxy-service banner](#42fa6f45-001f).

Page-specific behavior:

- **60 s poll with visible countdown.** `setInterval` ticks every
  second and decrements a `#countdown` badge; reaching zero re-fires
  `loadStatus()` which sequences three soft fetches --
  `runtime/status.json`, `runtime/current-action.json`, and
  `control/runner-status` -- before re-rendering. 404s are tolerated
  (`null` propagates and the renderer falls through to "no data" /
  "stopped" branches).
- **Pause buttons.** Two `.meta-btn`s (`step` and `cycle`) toggle the
  banner's amber state. A button stays enabled while EITHER the cycle
  is running OR a pause is armed, so the operator can flip between
  modes mid-flight. "Armed" -> the label switches to "Continue" and the
  button gets the `paused-active` amber class; clicking POSTs to
  `/control/<kind>-resume`, then forces a `loadStatus()` so the banner
  flips without waiting for the next poll.
- **Continue at a breakpoint.** When a guest is parked at a `breakpoint` action
  the runner writes `runtime/break-active.json`; the renderer emits an
  inline Continue button on that guest's action pill. Server-side
  Continue resumes in place by default. Snapshot restore and VM restart require
  `restoreOnContinue: true` and an existing snapshot identified by the step's
  `id`. After resuming, the handler removes the break-active sidecar, so the
  button vanishes on the next poll.
- **VM-prep collapse.** `New-YurunaVM`, `Start-YurunaVM`, and `New-YurunaVM.Resource`
  render as a single combined pill labeled "New VM". Status
  precedence inside the triplet is `fail > running > pass > skipped >
  pending`, so one failure surfaces even if the other two passed. The
  combined pill carries the earliest-start / latest-finish timestamps
  so the duration reading stays meaningful.
- **Sequence cards (Latest cycle).** When `status.json` carries
  `sequences[]`, the "Test sequences" section renders one card per
  entry, in runner-list order, nesting the guest(s) that sequence
  drives. The card header shows the sequence name plus ONE aggregate
  status badge (`fail > running > pass > skipped > pending` over its
  guests). The nested guest blocks deliberately omit their own badge --
  for the common one-guest sequence it would repeat the card's --
  but keep the guest-name link to the results folder. The flat
  fallback list (no `sequences[]`: legacy `guestSequence` path, or the
  brief pre-`Initialize-StatusDocument` window) renders each guest as a
  standalone card WITH its badge, the only status indicator there.
- **Log file URL resolution.** Two layouts are supported: new
  (per-cycle folder via `cycleFolderUrl`, HTML log lives inside with
  the same base name) and legacy flat
  (`log/<cycleStartTimeUtc>.<host>.<sha>.html`). The renderer picks
  `cycleFolderUrl` when present and falls through to the flat form
  otherwise, so historical browsing keeps working under either layout.
- **Commit links.** History rows carry either the new
  `gitCommits: [{sha, repoUrl}, ...]` shape or the legacy
  `gitCommit` + top-level `repoUrl`. The `<a href>` is gated on
  `https?://` scheme AND alphanumeric SHA so a hostile `repoUrl`
  cannot inject markup. `gitCommits[0]` is the framework SHA (used
  to build the per-cycle log URL); later entries are project repositories
  and additional layers. The runner records a browser-routable
  `repoUrl` for the project entry: a `repositories.projectUrl` that is
  a local clone path or an SSH remote (both valid clone sources) is
  resolved to its underlying web remote at cycle start
  (`Resolve-GitRepositoryWebUrl`, `Test.HostGit.psm1`), falling back
  to the raw value -- rendered as plain text -- when nothing resolves.
- **Recent cycles sequence buttons.** The "Sequences" column renders
  one badge per entry in the row's `sequenceSummary`
  (`[{ name, status, folderUrl }]`), each wrapped in an `<a href>` to
  that sequence's results folder -- the driven guest's per-VM folder
  for a 1:1 sequence, or the cycle folder when a sequence fans out to
  more than one guest. `status` is the worst of the sequence's guests,
  matching the Latest cycle sequence-card badge. Rows without `sequenceSummary` -- older
  rows, and the legacy `guestSequence` path, which has no sequences --
  carry only `guestSummary`, so the renderer falls back to one badge
  per guest: `guestSummary[k]` is either a bare string ("pass"/"fail",
  old rows) or `{ status, failureArtifacts }`, and when
  `failureArtifacts` is set that pill links to the per-guest cycle
  folder. In that fallback the pill is still *labeled* with the
  sequence name(s) driving its guest in the CURRENT cycle plan
  (`status.json.sequences[]`, joined with " + " when a guest serves
  more than one), so the column reads as sequences even for old rows;
  a guest the current plan no longer references degrades to its bare
  guest key.
- **Outer runner line (`#runner-resident`).** In the "Runner attempt
  failures" section, one line names the framework commit the resident
  runner loaded (its first nine characters) and when that runner started,
  from `status.json`'s `runnerResident`, which the runner writes as it
  starts and every cycle start carries forward. A runner keeps that code
  until it restarts, so a commit older than the cycle's own is a runner
  still on old code. A document without the field says the runner has not
  reported them, and an unavailable `status.json` hides the line. The
  values are rendered as text, never as markup. A report, not a gate.
- **`#cycle-timestamp`, `#cycle-started`, `#cycle-commit`,
  `#cycle-images-refresh`.** The four "Latest cycle" meta-cards
  (`#cycle-timestamp` holds the cycle start time in UTC shown under the
  "Cycle start time (UTC)" label). The static `#sec-cycle-title` label sits
  to the LEFT in the section header; the dashboards link sits in the
  right-aligned `#banner-dash-row` instead.
- **Per-page dashboards label.** Right-aligned `#banner-dash-row`
  inside `#banner`, transparent background. Parses
  `runtime/caching-proxy-service.txt` for an `<a href="...">` -- if present,
  renders a **`Dashboards`** anchor to that URL (the landing page
  at `http://<cache>/` on the caching proxy, an index of the
  Grafana dashboards and extension services); otherwise renders text **`No
  dashboard server`**. `&amp;` in the file is unescaped to `&` before
  `setAttribute('href', ...)` so the browser hits the actual URL on
  click.

<a id="42fa6f45-0022"></a>

### Defining the nested-run subtree

`status.json` carries a `nested` map (`nodeId` -> node) authored by
nested `Debug-TestSequence` child processes -- a host-action stage
that re-enters `Debug-TestSequence.ps1` in its own pwsh (e.g.
`set-resource` -> `Deploy-Resource.ps1` fanning out per-stage guest
builds). Each node's `parentId` points at the id of the tile it nests
under: a top-level `sequences[]` name, a guest key, or another nested
node's id. The dashboard renders the nodes recursively as indented
sub-tiles, so the owner's top-level tiles stay stable while a stage
expands to show its children, to any depth. The "Nested-cycle support" section of
[`framework/runner/modules/Test.Status.psm1`](../framework/runner/modules/Test.Status.psm1)
writes the data.
[`framework/runner/status/yuruna.common.js`](../framework/runner/status/yuruna.common.js)
displays it.

<a id="42fa6f45-0023"></a>

### Defining the status-page config editor

[`framework/runner/status/config.html`](../framework/runner/status/config.html).
Live edit of `config/current/test.config.yml`. GET `/control/test-config` parses
the YAML on disk and returns JSON; the page renders it as an
expandable tree. Save POSTs the in-memory JSON back; server converts
to YAML and atomically replaces the file. Subsystems covered:
[banner state](#defining-the-status-page-banner),
[header anatomy](#defining-the-status-page-header-anatomy),
[cache policy](#defining-the-status-page-cache-policy),
[browser baseline](#defining-the-status-page-browser-baseline).

Page-specific behavior:

- **Type-aware leaf inputs.** Booleans render as toggle switches with
  a True/False side label; numbers use
  `<input type=text inputmode=decimal>` (change, blur and Enter commit
  only a complete number; an invalid edit keeps the stored number and
  sets `aria-invalid`, so an in-progress edit doesn't poison the
  saved JSON with `NaN`); strings get a free-form `<input type=text>`
  EXCEPT for the enum key `logLevel`, which uses
  the custom dropdown, and for `guestSequence` array entries which
  use a host-aware dropdown filtered by `/control/guest-folders`.
- **Custom `.ydd` dropdown.** Replaces the native `<select>` element
  because Firefox-on-Wayland fails to paint the native popup on some
  Linux sessions. A capture-phase document pointerdown listener closes
  the open menu when the user clicks outside; the per-item handler
  uses `pointerdown` (not `click`) so the pick fires BEFORE the wrap
  blurs and our blur handler closes the menu underneath the click.
  Keyboard navigation (arrow keys, Enter, Escape, Space) runs through
  a `keyOf(e)` normalizer, so every handler compares one string and an
  event carrying no key reads as no match rather than as `undefined`.
- **`guestSequence` array editor.** Already-selected guest folders
  filter out of the add-item dropdown so each guest appears at most
  once. A stale value (folder no longer present under the current
  host) renders as a disabled option flagged with
  "(not under host folder)" so the operator can see what's being
  replaced rather than the value silently dropping.
- **`vmStart.cachingProxyIPAddress` probe driver.** Live verdict mark next
  to the input: green [OK] (probe succeeded), red [X] (probe failed),
  amber [..] (probe in flight), gray [-] (empty / invalid format / not
  yet probed). The driver triggers a fetch ONLY on field blur, not
  per-keystroke -- a valid-looking prefix like `192.168.7.4` en route
  to `192.168.7.46` would be probed as if it were the final value.
  While the probe is in flight the input stays editable. Out-of-order
  responses are dropped via a `latestId`
  counter so a stale response from probe-N-1 can't overwrite the
  fresh mark from probe-N.
- **Env-var mirror.** Beneath the editable `vmStart.cachingProxyIPAddress`
  row, a read-only mirror shows whatever
  `$env:YURUNA_CACHING_PROXY_SERVICE_IP` the host service inherited at
  startup. At cycle start the persisted value is probed first and
  wins when its `:3128` answers; the env var is the fallback probed
  only when the config value is absent or unreachable (see
  `Resolve-CachingProxyEndpoint`). Showing both side by side
  makes it obvious which one the next run will use.
- **Save and start cycle.** Destructive: orange button at the far
  left of the footer (hard to click by accident). Confirms with
  `window.confirm()` only when a runner is currently alive -- starting
  from a stopped state is non-destructive so no prompt fires. POSTs
  to `/control/test-config` first (atomic file replace) and then to
  `/control/start-cycle`, which queues a detached worker and answers
  `202`. The worker, holding the host's lifetime host-operation lock, clears the pause
  flags, runs `Remove-TestVM.ps1`, and then either signals the
  inner runner to break its delay OR starts a fresh runner if none is
  alive; the page follows its progress in
  `runtime/start-cycle.state.json` every three seconds. While a host
  operation holds the host the request is refused and nothing is
  changed. 6-second dwell on the final "Cycle restarted / Runner
  started" message before navigating to the status page so the
  operator can read it before the dashboard takes over.

<a id="42fa6f45-0024"></a>

### Defining the status-page perf chart

[`framework/runner/status/performance.html`](../framework/runner/status/performance.html). Per-sequence
**icicle / flame graph**: one horizontal icicle per cycle (latest 10,
newest first), time on the x-axis (shared scale across the shown
cycles, so a slower cycle's bar reads as wider) and step-hierarchy
depth on the y-axis. Subsystems covered:
[banner state](#defining-the-status-page-banner),
[header anatomy](#defining-the-status-page-header-anatomy),
[cache policy](#defining-the-status-page-cache-policy),
[browser baseline](#defining-the-status-page-browser-baseline).

Page-specific behavior:

- **Aggregation.** Server endpoint `/control/perf-aggregates` (GET =
  cached, POST = recompute) scans `data/perf/cycles/*.jsonl`.
  Each cycle bucket holds the full step list -- `{ordinal, occurrence,
  name, kind, durationMs, outcome, parentOrdinal, parentAction,
  startedMs, endedMs}` -- plus the per-cycle totals (`durationMs`,
  `stepCount`, `failCount`). `startedMs` / `endedMs` are
  epoch-millisecond INTEGERS, not ISO strings, so the browser never
  has to parse a .NET `'o'`-format (7-digit fractional) timestamp.
  fetchAndExecute and sshFetchAndExecute steps additionally keep the ISO
  `startedAtUtc` / `endedAtUtc` window used only for untagged legacy
  checkpoint-sidecar joins; current sidecars match invocation IDs.
  Cache lives in the detached server's memory; endpoint edits in
  `Start-HostService.ps1` require a server restart to take effect.
- **Hierarchy by time containment.** The page builds each cycle's step
  tree from the `[startedMs, endedMs]` windows: a step whose window
  sits inside another's becomes its child, one level deeper. A `retry`
  parent therefore renders as a single bar with its child steps nested
  INSIDE it -- not as a separate bar stacked on top of the children.
  (Stacking double-counted the nested time: the retry bar re-added its
  children's durations, inflating the cycle total.) The wall-clock
  duration shown per cycle is the span `max(end) - min(start)`, not the
  sum of every step's duration.
- **fetchAndExecute checkpoints** become a further nested level: each
  guest-pushed phase marker is a child segment under its step, so the
  per-phase breakdown is preserved inside the icicle.
- **Cycle data link.** Each row's timestamp links to that cycle's
  results folder. performance.html fetches `runtime/status.json` alongside the
  aggregates and joins `cycleStartTimeUtc` -> `cycleFolderUrl` (lifecycle suffix
  stripped, as the history rows do). A miss (cycle older than
  `history[]`, or status.json unavailable) drops only the link, not the
  chart.
- **Most-recent-10 display.** The page shows the latest `MAX_CYCLES`
  (10) cycles per sequence, newest first, however many the server
  returns. The server still scans up to
  `cycle.recentDisplayCount` (default 30, from
  `config/current/test.config.yml` -- the same cap that bounds
  `status.json.history[]`); files are sorted name-descending (ISO-8601
  filename prefixes make lexical order chronological) and clipped to
  that N before the scan.
- **Stable per-step palette.** `stepColor(name)` djb2-hashes the step
  name to a 16-color palette. Idempotent across page loads, so the same
  step always gets the same color across cycles -- a regression in step
  X surfaces as "the magenta bar got wider" rather than as a position
  shift. Collisions are possible past 16 distinct step names, but
  adjacent cells rarely share a color by chance.
- **Cell labels + tooltips.** A cell wide enough gets an in-cell label
  (dark glyphs with a white halo via `paint-order: stroke`, legible on
  any palette color AND on touch devices, which never get the hover
  `<title>`). The `<title>` carries the full name / kind / duration /
  outcome / enclosing action.
- **Failed steps.** Same fill color as the success case (so the
  color-identity invariant survives) with a red 1.5 px stroke; the
  row's duration label turns red and gets a [X].
- **Fallback for missing step timing.** A cycle whose steps lack usable
  `startedMs` / `endedMs` is drawn as ONE gray bar and increments
  `staleCycleCount`; after the pass, `staleCycleCount > 0` inserts an
  amber `.stale-banner` explaining that the detached host-service
  process predates the icicle endpoint, and how to restart it.
- **Recalculate button.** Right-aligned in the banner area. POSTs to
  `/control/perf-aggregates`; server invalidates the cache and
  recomputes. Page re-renders with the fresh payload.

---

<a id="42fa6f45-0025"></a>

## Lab credentials

<a id="42fa6f45-0026"></a>

### Defining the two lab secrets

A lab holds two secrets that authorize the same operations and are easy to
confuse by name. They are told apart by shape, and nothing in the system has to
guess which one it was handed.

| | **Lab token** | **Internal authentication key** |
|---|---|---|
| Shape | 6 characters, `^[a-z0-9]{6}$` | 48 lowercase hex characters |
| Where an operator sees it | the Yuruna hosts dashboard's *Lab token* tile | nowhere; it is never displayed |
| Lifetime | rotates every 60 s; a shown code stays redeemable about 3 minutes | stable for the life of the lab |
| What it is for | redeeming, once, for the internal authentication key | HMAC key for control proofs, the `/ingest` push bearer, and cross-host credential fetch |
| Where it lives | minted by the pool aggregator, held only in flight | each host's vault under the logical user `internal-auth-key`; baked into a service VM at `/etc/yuruna/internal-auth.key` |

**"Lab token" names the 6-character code and nothing else.** The key is a
distinct term precisely so that a sentence, a prompt, or a comment naming one
cannot be read as the other.

The redemption path is `operate/lab/Register-LabHost.ps1 -LabToken <code>`: it exchanges
the code at the aggregator's `POST /api/v1/lab-token` and stores the key in this
host's vault. An operator who reaches a prompt asking for the key and has only
the tile in front of them can type the code there too -- the sync redeems it in
place rather than refusing it, because the alternative is a host that borrows a
secret for one command and stays unenrolled.

A host provisioned before this vocabulary still resolves through the legacy
logical names `lab-auth-token` and `pool-auth-token`, which are read as
fallbacks and retired the next time the key is written.

<a id="42fa6f45-0027"></a>

## Canonical yuruna concepts

The PowerShell help for each command gives the applicable definition.
`Get-Help` reads the `.SYNOPSIS` and `.DESCRIPTION` sections of the scripts.

- **Resource.** A deployment resource is infrastructure that a project
  includes in its configuration. For example, Yuruna uses
  [`Deploy-Resource.ps1`](../framework/automation/Deploy-Resource.ps1) with OpenTofu.
  Components read the results from `resources.output.yml`.
- **Component.** A component is part of an application.
  [`Publish-Component.ps1`](../framework/automation/Publish-Component.ps1) builds a
  container image for the component and sends the image to a registry.
- **Workload.** An application workload is a deployment of one or more
  components with a workload configuration. For example, Yuruna uses
  [`Deploy-Workload.ps1`](../framework/automation/Deploy-Workload.ps1) with Helm.
- **Operations.** [`Invoke-Yuruna.ps1`](../framework/automation/Invoke-Yuruna.ps1)
  runs the `resources`, `components` and `workloads` operations in that sequence.
- **Forwarder.** On the host,
  [`Start-ProxyForwarderWorker.ps1`](../framework/host/macos.utm/Start-ProxyForwarderWorker.ps1)
  sends TCP traffic to Squid for the caching proxy.
- **Stash entry.** One upload to the stash service can contain one item
  or a group of items. A stash entry includes these items and the
  metadata for the upload.

For more information, see [Yuruna architecture](architecture.md)
and [Test harness architecture](test-harness.md).

<a id="42fa6f45-0028"></a>

## Cycle-folder sidecar inventory

Each cycle leaves a small set of well-known sidecar files alongside the
captured artifacts. Their lifecycle is documented here so an autonomous
remediator can reason about cycle state without re-deriving the layout
by walking directories. Unless specified, paths start at the cycle directory
(`<repo>/data/log/<cycleBaseName>/`). Runtime files are in `<runtimeDir>/` (usually
`<repo>/data/runtime/`).

<a id="42fa6f45-0029"></a>

### Defining the cycle-folder sidecar inventory

| Sidecar | Path | Producer | Removed | Purpose |
| --- | --- | --- | --- | --- |
| `.incomplete` | cycle folder | `Start-LogFile` in [Test.Log.psm1](../framework/runner/modules/Test.Log.psm1) | `Stop-LogFile` after manifest write | Marker file (JSON: cycleStartTimeUtc, cycleNumber, cycleFolder, pid, startedAtUtc, hostname) that lets a boot-time recovery sweep detect crashed cycles in O(1). Paired with the folder-name `.incomplete` suffix: marker FILE carries forensic detail; folder NAME signals state at a glance. Presence means "this cycle did not reach a clean end." |
| `manifest.json` | cycle folder | `Write-CycleManifest` in [Test.Log.psm1](../framework/runner/modules/Test.Log.psm1) at cycle close | overwritten on next cycle close (same folder is single-use) | Enumerates every artifact in the cycle folder with kind + sha256 + size + mtime so downstream consumers (CI, remediator, dashboard) don't have to walk the directory. |
| `cycle.events.ndjson` | cycle folder | `Write-CycleNdjsonEvent` in [Test.Log.psm1](../framework/runner/modules/Test.Log.psm1) -- every emit site routes through the `Send-CycleEventSafely` wrapper | append-only for the life of the cycle | JSON-Lines event stream stamped with `cycleStartTimeUtc` + `cycleFolder` so multi-host pool consumers can join events without parsing folder names. |
| `cycle.events.gaps` | cycle folder | `Write-CycleNdjsonEvent` failure sentinel | append-only | One line per failed NDJSON append (open-handle race, disk full). Surfaces stream gaps to a remediator that would otherwise consume truncated truth. |
| `leftover-vms.json` | cycle folder | `Save-CycleLeftoverVMRecord` in [Test.InnerRunner.psm1](../framework/runner/modules/Test.InnerRunner.psm1), just before the cycle-start VM sweep deletes anything | persists with the cycle | Written only when its own inventory read finds VMs to delete (the sweep reads the inventory again): `{schema, recordedUtc, prefixes, vms[]}`, each VM as the `leftover_vms_found` event records it. The sweep deletes the only other evidence of what became of an aborted cycle's VMs while no runner watched them. An orchestration cycle has no folder yet at the sweep: it gets no file, and its event waits in `cycle-events.pending.json` and is written into the stream of the cycle that opens next, normally the orchestration's own, ahead of `cycle_start`. |
| `last_failure.json` | `$YURUNA_LOG_DIR`, mirrored in cycle and per-guest folders | the failure-emit blocks in [Test.SequenceEngine.psm1](../framework/runner/modules/Test.SequenceEngine.psm1) | root copy cleared at each sequence start and before ordinary cycle spawns by [Start-TestRunner.ps1](../operate/Start-TestRunner.ps1); mirrors are removed on pass and retained on non-pass; a guest rebuild (`guest_kernel_stalled`) removes the root copy and that build's cycle and guest mirrors | Schema-v2 record (failureClass, severity, suggestedRecoveries, action, vmName, guestKey, hostPlatform) that an out-of-process remediator consumes to choose a recovery handler. |
| `cycle_failures.json` | `$YURUNA_LOG_DIR`; archived into the cycle folder as `failures.json` | `Add-CycleFailureIndexRow` in [Test.Log.psm1](../framework/runner/modules/Test.Log.psm1), from every `Copy-CycleFailureRecord` | belongs to one cycle generation and starts over when another cycle writes to it; a sequence start does not clear it; a guest rebuild (`guest_kernel_stalled`) removes it | One row per failing guest or stage, in the order the failures happened. `Get-LastFailureFact` reads its first row -- the cycle's first failure -- before the root `last_failure.json`, which by the end of a cycle that ran on past a failure is gone or names a later guest. |
| `current-action.json` | `<runtimeDir>` | retry-with-backoff write loop in [Test.SequenceEngine.psm1](../framework/runner/modules/Test.SequenceEngine.psm1) | every action transition rewrites it; cleared at cycle end | In-flight action breadcrumb the dashboard reads to display "running step N of M: `<verb>` `<description>`". |
| `break-active.json` | `<runtimeDir>` | retry-with-backoff write loop in [Test.SequenceHandler.psm1](../framework/runner/modules/Test.SequenceHandler.psm1) `breakpoint` handler | breakpoint handler removes on resume; pre-wiped by [Start-TestRunner.ps1](../operate/Start-TestRunner.ps1) before each spawn | Marks a breakpoint as parked so the status UI can render a Resume button. |
| `runner.pid` + `runner.start` | `<runtimeDir>` | `Write-RunnerPidFile` in [Test.SingleInstance.psm1](../framework/runner/modules/Test.SingleInstance.psm1) | rewritten by every outer launch; an atomic temp->rename keeps the pair consistent | Outer's pidfile + StartTime sidecar so a re-launched outer can classify the prior occupant as Self / Stale / OtherRunner without misreading via cmdline regex. |
| `inner.pid` | `<runtimeDir>` | atomic write at top of [Invoke-InnerRunner.ps1](../framework/runner/modules/Invoke-InnerRunner.ps1) | pre-wiped by outer before each spawn | Inner's PID -- read by the outer's watchdog. Temp-file + Move-Item makes the write atomic so a crash mid-write can't leave a truncated digit. |
| `runner.heartbeat` | `<runtimeDir>` | C# `Yuruna.HeartbeatWriter` timer in [Test.RunnerHeartbeat.psm1](../framework/runner/modules/Test.RunnerHeartbeat.psm1), started by [Invoke-InnerRunner.ps1](../framework/runner/modules/Invoke-InnerRunner.ps1) | overwritten every 30 s | Process-level proof of life. Stays fresh even when the runspace is wedged inside a long SSH/OCR call. |
| `runner.stepHeartbeat` | `<runtimeDir>` | runspace-side touch at step boundaries and after completed pause polls or lab-health probes; outer pre-wipes + force-touches before each spawn | overwritten on completed progress | Runspace-level proof of life. Deliberate holds remain live; blocked calls still age beyond `cycle.stepTimeoutSeconds` and trigger the watchdog. |
| `runner.configGate.json` + `runner-attempts/<attempt>/config-gate.{json,log}` | `<runtimeDir>` | [Test.ConfigPreflight.psm1](../framework/runner/modules/Test.ConfigPreflight.psm1) after a gate verdict | latest pointer replaced; the folders of the latest 20 attempts retained, plus up to 30 older failed attempts that a later attempt passed after (`olderFailures` in `runner-attempts/index.json`) | Structured configuration findings and transcript with attempt generation, timestamps and framework commit. Separate from completed cycle artifacts. |
| `runner-attempts/<attempt>/runner-fault.queued` | `<runtimeDir>` | `Start-LogFile` in [Test.Log.psm1](../framework/runner/modules/Test.Log.psm1), once a `runner_fault` for the failed attempt is queued, found queued by the runner or found in an earlier cycle's stream | removed with its attempt folder | `{ attemptGeneration, queuedAtUtc }`: the attempt's fault reached the pending queue or a cycle stream, so no later cycle queues it again. Not served. |
| `cycle-events.pending.json` | `<runtimeDir>` | `Add-PendingCycleEvent` in [Test.Log.psm1](../framework/runner/modules/Test.Log.psm1), for events raised while no cycle is open (startup recovery, runner faults, an orchestration cycle's leftover-VM record) | emptied by `Send-PendingCycleEvent` once the next cycle's stream holds the events | Events waiting for a cycle stream, oldest first, each with its own `timestamp` and an `eventId`; at most 200 events and 512 KiB, the oldest dropped and counted past either bound; an event larger than 512 KiB on its own is the only one dropped. Changed only under the held-open `cycle-events.pending.json.lock`. Not served. |
| `recovery.health.json` | `<runtimeDir>` | `Set-RecoveryLedgerHealth` in [Test.RecoveryLedger.psm1](../framework/runner/modules/Test.RecoveryLedger.psm1) when the recovery ledger cannot be read or written | removed once a ledger line is written again | Why automatic recovery is disabled (`ledger-unreadable` or `ledger-unwritable`); `/control/runner-status` reports it as `recoveryDisabled`, the status page shows it, and the pool notifier queues one `pool.alert` notice per episode. |
| `server.lease.json` | `<runtimeDir>` | the host service's listener loop (`Update-HostServiceLease` in [Test.HostControlRoute.psm1](../framework/runner/modules/Test.HostControlRoute.psm1)), renewed while idle and stamped with each request | replaced by the next listener; a lease naming another process is ignored | The listener's liveness: `idle` or `busy`, the route being served and since when. A start whose probe times out leaves a listener the lease shows serving, and the host address beacon replaces one whose lease reads wedged (`Get-HostServiceLeaseVerdict`). Not served. |
| `status-replace.out`, `status-replace.err` | `<runtimeDir>` | the host address beacon, from the `Start-HostService.ps1 -NonDestructive -ReplaceWedged` run that replaced a wedged listener | replaced by the next replacement | That start's console output, for the operator who wants to know why a listener was replaced. Not served. |
| `runner.watchdog-kill.json` | `<runtimeDir>` | [Test.RunnerWatchdog.psm1](../framework/runner/modules/Test.RunnerWatchdog.psm1) before terminating a matching stale inner; `Write-OuterStopRecord` in [Test.OuterRunner.psm1](../framework/runner/modules/Test.OuterRunner.psm1), in the same shape, for a cycle the resident stopped | cleared before the next spawn | Attempt-bound evidence that termination was initiated by the watchdog; a non-zero gate exit alone is not a stall. |
| `.caching-proxy-service.env.json` | `<runtimeDir>` | no longer written | removed by [operate/service/Start-CacheVM.ps1](../operate/service/Start-CacheVM.ps1) | Older versions kept the cleared `*_proxy` values here for a restore that was never built. A proxy URL can carry credentials, so the cleared names are logged and the values are not kept. |
| `yuruna-caching-proxy-service.yml` | `<runtimeDir>` | `Save-CachingProxyState` in [Test.CachingProxy.psm1](../framework/runner/modules/Test.CachingProxy.psm1) (temp-file + Move-Item + `.backup` rotation) | merged on next save | Cache-VM password + IP. Has a `.backup` sibling rotated on each successful write; `Read-CachingProxyState` falls back to the backup when the main is corrupt and rotates the bad copy to `.corrupt.<UTC>` for forensics. |

Conventions:

- Every JSON sidecar is UTF-8 without BOM; YAML follows the same.
- Atomic writes go through `Write-YurunaStateFile` / `Write-YurunaStateFileJson`
  in [Test.StateFile.psm1](../framework/runner/modules/Test.StateFile.psm1) -- the
  shared temp-file + rename primitive. New sidecar writers should use
  it rather than re-implementing the pattern. The canonical example
  is `Save-CachingProxyState` (which predates the helper and adds
  `.backup` rotation on top of the same shape).
- Ephemeral inner-process sidecars in `<runtimeDir>` are pre-wiped by
  the outer runner at each new cycle spawn. Ownership, cache, configuration
  and recovery records follow the persistent lifecycles listed above.
  Sidecars in the cycle folder are CYCLE-SCOPED and persist with the cycle
  artifacts.
- A startup recovery runs ONCE per outer startup via
  `Invoke-RunnerRecovery` in [Test.Recovery.psm1](../framework/runner/modules/Test.Recovery.psm1).
  It archives orphan `.incomplete` markers (renamed to
  `.aborted.<UTC>.json` so a future sweep is a no-op), deletes stale
  pidfiles whose process is provably dead, and renames a stale
  `break-active.json` to `break-active.<UTC>.json.aborted`. A clean
  boot is silent; a non-trivial sweep emits a single
  `boot_recovery_completed` NDJSON event with the archived /
  cleared counts. No cycle is open during the sweep, so the event
  waits in `cycle-events.pending.json` and is written into the next
  cycle's stream. An archived cycle whose host booted after its
  last file write also gets `host-restart.json` and
  `host-restart.txt` and a `host_restart` event; one whose runner
  the previous runner's recorded signal ended and whose host has not
  rebooted since gets `runner-signal.json`, `runner-signal.txt` and a
  `runner_ended_by_signal` event. The cycle that ran when the
  inner's progress sidecars were last written gets a copy of them,
  `runner-state-at-loss.json`.

<a id="42fa6f45-002a"></a>

## Cycle folder lifecycle

A cycle's on-disk folder transitions through three named states.
Discovery + startup recovery use the folder name to classify a cycle
in O(1) without opening any file inside it:

| On-disk folder name | Cycle state | Written by |
| --- | --- | --- |
| `<base>.incomplete/`        | In progress, OR crashed (marker file inside) | `Start-LogFile` |
| `<base>/`                   | Cleanly closed                              | `Stop-LogFile` rename |
| `<base>.aborted.<UTC>/`     | Boot-recovered crash; folder + content preserved as forensics | startup recovery (`Resolve-OrphanIncompleteCycle`) |

Where `<base>` is the canonical `NNNNNN.YYYY-MM-DD.HH-mm-ss.HOSTID`
shape from `Format-CycleFolderBaseName` -- the 4th segment is the opaque
per-host `hostID` (not the hostname), so the cycle-folder name (and the
Yuruna hosts dashboard's `cycleFolderUrl` deep-link derived from it) discloses no
hostnames.

<a id="42fa6f45-002b"></a>

<a id="defining-the-cycle-folder-identity"></a>

### Defining the cycle directory base name

Every NDJSON event records `cycleFolder` as the bare `<base>` (no
suffix), called the cycle's **identity**. A streaming consumer
joining events across the rename boundary sees a stable identifier
even as the on-disk folder transitions through the three states
above. Consumers that need to FIND on-disk artifacts try the bare
`<base>/` first, then `<base>.incomplete/`, then any
`<base>.aborted.<UTC>/` archive.

`Get-CycleFolderIdentity` in [Test.Log.psm1](../framework/runner/modules/Test.Log.psm1)
is the one-liner that strips any of the three suffixes from a path
or leaf and returns the identity.

<a id="42fa6f45-002c"></a>

### Defining the clean-close rename

At a successful `Stop-LogFile` the sequence is:

1. Emit `cycle_end` NDJSON event into `<base>.incomplete/cycle.events.ndjson`.
2. Close the HTML log inside `<base>.incomplete/`.
3. Write `<base>.incomplete/manifest.json`.
4. Delete the `.incomplete` marker file inside the folder.
5. `Move-Item <base>.incomplete/ -> <base>/` (atomic single rename
   on same-volume NTFS / ext4 / APFS).
6. `Set-CycleFolderUrl -RelativeUrl log/<base>/` so the dashboard's
   next poll of status.json sees the post-rename URL.

A crash between steps 1-4 leaves the folder as `<base>.incomplete/`
WITH the marker file -- startup recovery handles it. A crash AT step 5
(folder rename failed) leaves `<base>.incomplete/` WITHOUT the
marker file -- startup recovery handles that too (the folder suffix
alone is the orphan signal).

<a id="42fa6f45-002d"></a>

<a id="defining-the-boot-recovery-folder-rename"></a>

### Defining the startup recovery folder rename

`Resolve-OrphanIncompleteCycle` (Test.Recovery.psm1) handles both
recovery signals:

1. **Marker file inside `<base>.incomplete/`** (the common case)
   -- read marker payload, augment with `recoveredAtUtc` +
   `recoveredByPid`, rename folder to `<base>.aborted.<UTC>/`,
   write augmented payload to `<base>.aborted.<UTC>/.aborted.<UTC>.json`,
   delete the original marker file.

2. **Folder with `.incomplete` suffix but NO marker inside**
   (rename-failure during Stop-LogFile) -- rename folder to
   `<base>.aborted.<UTC>/`. No marker payload to archive.

Both end with the folder name carrying the `.aborted.<UTC>` suffix
so a second startup recovery on the same host is an idempotent no-op.

<a id="42fa6f45-002e"></a>

## Cycle-event NDJSON schema

`cycle.events.ndjson` is the cycle-scoped append-only event stream
that drives every off-host consumer: the status page, the
remediation dispatcher, multi-host pool joins. Each line is a JSON
object validated at the emit site by [Test.EventSchema.psm1](../framework/runner/modules/Test.EventSchema.psm1)
before it reaches disk.

<a id="42fa6f45-002f"></a>

### Defining the cycle.events.ndjson record shape

Every record carries an envelope plus event-specific payload fields.
The envelope is enforced by the schema; payload fields are accepted
as-is so a new event type can introduce fields without amending the
schema in lockstep.

**Required envelope fields:**

| Field       | Type   | Source                                           |
| ---         | ---    | ---                                              |
| `timestamp` | string | ISO-8601 UTC; emitter sets at write time.        |
| `event`     | string | Free-form event name (`step_end`, `cycle_start`, etc.). |

**Auto-stamped correlation fields** (set by Write-CycleNdjsonEvent if missing):

| Field         | Type   | Set when                                         |
| ---           | ---    | ---                                              |
| `cycleFolder` | string | `$global:__YurunaCycleIdentity`, the leaf name of `$global:__YurunaCycleFolder` without its `.incomplete` suffix -- always present mid-cycle. |
| `cycleStartTimeUtc` | string | `$global:__YurunaCycleStartTimeUtc`, the ISO timestamp the outer assigned at cycle start. |
| `runID`         | string | `$global:__YurunaRunId`, a per-runner-process GUID generated once at module load. |

A multi-host pool consumer joins on `(runID, cycleStartTimeUtc)` to identify a
specific cycle on a specific host without parsing the leaf-name format
or relying on hostnames, which can collide across the pool.

The four cycle-identity fields name four different things, so a consumer
never has to guess: `cycleStartTimeUtc` is a timestamp,
`runID` a GUID, `cycleNumber` the ordinal within this runner process, and
`cycleFolder` the folder leaf name. A cycle folder's `manifest.json` carries
`schemaVersion` 2.

**Typed payload fields** (validated when present; absent is fine):

`stepNumber`, `totalSteps`, `cycleNumber`, `pid` are `int`. `ok` is
`bool`. `durationMs` is `int-or-null`. `suggestedRecoveries` is an
array. `failureClass` and `severity` are matched against the canonical
enums of [Test.FailureTaxonomy.psm1](../framework/runner/modules/Test.FailureTaxonomy.psm1) (`Get-FailureClassEnum`, `Get-SeverityEnum`):

* **failureClass**: ocr_timeout, console_flooded, network_timeout,
  credential_expired, host_io_blocked, pattern_matched_failure, retry_exhausted,
  snapshot_restore_failed, script_error, wait_timeout,
  extension_error, instrumentation_failure, provisioning_failure,
  bootstrap_sync, plan_invalid, elevation_required, project_access_denied,
  host_network_degraded, ip_not_discovered, payload_unavailable,
  pool_storage_full, dhcp_identity_unbounded, lab_dependency_down, input_lost,
  hypervisor_unresponsive, source_integrity, image_media_required, vm_not_stopped, guest_run_lost,
  guest_kernel_stalled, guest_display_stalled, web_step_failed, unknown.
* **severity**: hard, soft, unknown.

`actionVerb`, `action`, `description`, `sequencePath`, `vmName`,
`guestKey`, `hostPlatform`, `error`, `reason`, `hostname`, `handler`,
`snapshotId`, `eventId` are typed as strings. On `runner_fault`,
`failureClass` may also be one of the runner fault classes
(`RunnerFaultClassEnum` in [Test.RecoveryContract.psm1](../framework/runner/modules/Test.RecoveryContract.psm1)),
which `status.json` publishes in `runnerFault`.

<a id="42fa6f45-0030"></a>

### Defining the cycle.events.ndjson event-name catalog

Every event name emitted into `cycle.events.ndjson` today. Order
follows the lifecycle: cycle boundary -> per-step -> failure / recovery
-> infrastructure-class. An off-host consumer joins on `(runID,
cycleStartTimeUtc)` (see above) and routes on `event` plus the validated
typed fields.

| Event name | Producer | Trigger |
| --- | --- | --- |
| `cycle_start` | [Start-LogFile](../framework/runner/modules/Test.Log.psm1) | New cycle begins; carries `cycleStartTimeUtc`, `cycleNumber`, `cycleFolder`, `hostname`, and `runnerPowerShellVersion` (the runner's `$PSVersionTable.PSVersion`). |
| `cycle_end` | [Stop-LogFile](../framework/runner/modules/Test.Log.psm1) | The cycle closes with `outcome` (pass/fail/aborted/unknown), `reason`, `quarantinedGuestCount` and `degraded`. A degraded pass skipped at least one quarantined guest. |
| `image_progress` | [Test.RunnerHeartbeat](../framework/runner/modules/Test.RunnerHeartbeat.psm1) | Image preparation, transfer or verification for a guest. The [Yuruna hosts dashboard](pool-dashboard.md#422226cb-0009) uses the measured durations, byte counts and rates. |
| `step_end` | [Test.SequenceEngine](../framework/runner/modules/Test.SequenceEngine.psm1) | Each step finishes; carries `stepNumber`, `actionVerb`, `ok`, `durationMs`, `failureClass`/`severity`/`suggestedRecoveries` from the verb's static registration. |
| `step_failure` | [Test.SequenceEngine](../framework/runner/modules/Test.SequenceEngine.psm1) | Normal-path or engine-crash failure; mirrors `step_end` plus `lastSucceededStepNumber`, `innerActionVerb`, `failureScreenshotPath`, `failureOcrPath`. |
| `failure_diagnostic` | [Test.InnerRunner](../framework/runner/modules/Test.InnerRunner.psm1) | Failure cleanup records diagnostic outcomes. A matching failed guest invocation can add `command`, `errorMessage`, `attempt` and `maxAttempts`. Count the original `step_failure` once. |
| `runner_state_transition` | [Test.RunnerState](../framework/runner/modules/Test.RunnerState.psm1) | Every state transition + synthetic startup recovery fault pair; carries `fromState`, `toState`, optional `reason` / `synthetic`. |
| `remediation_recommended` | [Test.Remediation](../framework/runner/modules/Test.Remediation.psm1) | `Invoke-Remediation` dispatched a handler; carries `recommendation` enum, `handledBy`, `autoApply`. |
| `boot_recovery_completed` | [Test.Recovery](../framework/runner/modules/Test.Recovery.psm1) | Startup recovery found at least one stale class to clean; carries `archivedCycleCount`, `clearedPidFileCount`, `archivedBreakActive`, `clearedPauseFlagCount`, `clearedPauseFlags` (one `{name, recordedAtUtc, fileWrittenAtUtc}` per pause or lab-hold flag cleared: the time the flag records, when it holds one, and its file time), `warningCount`, and `previousRunner` (the previous runner's session and exit records, as runner-status's `lastExit`) when it left them, else `previousRunnerAbsent`: `no-session-record`, `unreadable`, or `same-process` for records with the sweeping process's own pid and start time, which it wrote itself. Silent on clean boot. Queued, and delivered by the next cycle (see below). |
| `host_restart` | [Test.Recovery](../framework/runner/modules/Test.Recovery.psm1) | Startup recovery archived a cycle whose host booted after the cycle's last file write; carries `abortedCycleFolder`, `abortedCycleStartTimeUtc`, `abortedCycleNumber`, `lastWriteUtc`, `bootUtc`, `downSeconds` (seconds from the cycle's last write to the boot, not downtime), `evidenceFiles[]`, `deepDiagnosticsBundles`. When the previous runner's recorded signal fell in the cycle, also `endedBy` (`signal` when the boot came more than 15 minutes after it, else `host-restart`), `signal`, `signalAtUtc` and, with `endedBy` `signal`, `silentSeconds` (signal to boot); on Windows `osBuildBefore` and `osBuildAfter` (CurrentBuild.UBR) when known. Queued. |
| `runner_ended_by_signal` | [Test.Recovery](../framework/runner/modules/Test.Recovery.psm1) | Startup recovery archived a cycle whose runner the previous runner's recorded signal ended and whose host has not rebooted since; carries `abortedCycleFolder`, `abortedCycleStartTimeUtc`, `abortedCycleNumber`, `lastWriteUtc`, `signal`, `signalAtUtc`, `silentSeconds` (signal to sweep), `terminalProgram`, `sshSession`, `evidenceFiles[]` (`runner-signal.json`, `runner-signal.txt`, and `runner-state-at-loss.json` when saved). No `endedBy`: a reboot after the signal reports the cycle as `host_restart` instead. Queued. |
| `runner_fault` | [Update-RunnerFaultStatus](../framework/runner/modules/Test.OuterRunner.psm1), [Start-LogFile](../framework/runner/modules/Test.Log.psm1) | The runner published a new `runnerFault` in `status.json`, once per attempt generation, and each time for a fault published without one (an escape from the outer runner, a diagnostic hold); carries the same fields (`failureClass`, `stage`, `severity`, `stepName`, `errorMessage`, `attemptGeneration`, `attemptStartedAtUtc`, `attemptElapsedSeconds`, `frameworkCommitSha`, `recordPath`, `transcriptPath`, `recordedAt`). A cycle that opens also queues one for each failed attempt in the `attempts` list of `runtime/runner-attempts/index.json` that finished after the newest passing attempt and that no `runner_fault` carried, from the fields the history keeps (no `severity` or `stepName`), dated when the attempt failed and placed ahead of any queued event dated after it, with an `eventId` derived from `attemptGeneration`. Queued. |
| `pending_cycle_events_dropped` | [Send-PendingCycleEvent](../framework/runner/modules/Test.Log.psm1) | The pending queue dropped events at a bound, its oldest or one too large to queue; carries `droppedCount` and `lastDroppedEvent`, dated by the newest event dropped but never after the first event that survived, which it precedes. |
| `cycle_log_rotated` | [Invoke-CycleLogRotation](../framework/runner/modules/Test.Log.psm1) | Cycle-folder count reached `CYCLE_HISTORY_TRIGGER`; carries `historyFolder`, `moved`, `kept`. |
| `leftover_vms_found` | [Save-CycleLeftoverVMRecord](../framework/runner/modules/Test.InnerRunner.psm1) | The cycle-start VM sweep found VMs a killed or restarted cycle left behind, before it deletes them; carries `leftoverVmCount` and `leftoverVms[]`, one `{name, state, uptimeSeconds, createdUtc, stoppedByAdmission}` per VM, with `reason` when `state` is `unknown`. `state` is the hypervisor's own word from before the cycle-start VM admission stopped anything (Hyper-V `Running`/`Saved`/`Off`, UTM `started`/`suspended`/`stopped`/`paused`, libvirt `running`/`paused`/`shut off`): admission force-stops every running guest first and reads each one just before (`stoppedVms` in `vm-admission.json`), so a VM it stopped has `stoppedByAdmission` true and the state read at the sweep as `stateAtSweep`. Uptime and creation time come from Hyper-V only and are `null` elsewhere. A VM whose state admission cannot classify (any state `Get-VMState` reads as `unknown`: Hyper-V `Paused` and other transitional states, UTM `starting`/`stopping`/`pausing`/`resuming`) keeps the cycle from starting (exit 2, `state-unverified` in `vm-admission.json`), so it is never swept or recorded. Silent when nothing is left over; when the record's own inventory read fails, carries `leftoverVmCount` 0 and that failure as `reason`, because the sweep reads the inventory again and may still delete. Queued when no cycle is open at the sweep (an orchestration cycle). |
| `snapshot_missing` | [loadDiskSnapshot / recoverFromSnapshot](../framework/runner/modules/Test.SequenceHandler.psm1) | `Test-VMDiskSnapshot` returned $false; carries `vmName`, `snapshotId`, `handler`. |
| `snapshot_manifest_missing` | snapshot handlers | Manifest sidecar absent -- legacy snapshot; warn-only. |
| `snapshot_manifest_mismatch` | snapshot handlers | Manifest present but `vmName`/`snapshotId`/`hostPlatform` disagree -- hard refuse. Carries `violations[]`. |
| `ssh_handshake_failed` | [Test.Ssh.Wait-SshReady](../framework/runner/modules/Test.Ssh.psm1) | The runner could not make an SSH connection. The event includes `target`, `user`, `privateKey`, `attempts`, `lastError` and `elapsedMs`. On Hyper-V, `addressDiscovery` includes the results of adapter, KVP and neighbor checks. |
| `ssh_password_rotation` | [Test.Ssh.Invoke-GuestSshPasswordRotation](../framework/runner/modules/Test.Ssh.psm1) | An `sshWaitReady` step changed, or failed to change, an expired guest password over SSH; carries `vmName`, `guestKey`, `user`, `target`, `ok`, `code`, `answered` (prompts answered, 0 to 3), `durationMs` and `detail` (the guest's text with both passwords removed), and `failureClass` `credential_expired` with `severity` `hard` when `ok` is false. |
| `ssh_password_set` | [Test.Ssh.Set-GuestSshPassword](../framework/runner/modules/Test.Ssh.psm1) | An `sshWaitReady` step with `newPassword` reached a shell without an expired password and set the password over SSH with `sudo -n chpasswd`, or failed to; carries `vmName`, `guestKey`, `user`, `target`, `ok`, `code`, `exitCode`, `durationMs` and `detail` (the guest's text with the password removed), and `failureClass` `provisioning_failure` with `severity` `hard` when `ok` is false. |
| `web_session_opened` | [Test.WebSession.Open-GuestWebSession](../framework/runner/modules/Test.WebSession.psm1) | A web session opened: the browser started in the guest and its tunnel answered; carries `vmName`, `guestKey`, `generation`, `browser` (the product and version the browser reports, such as `Chrome/157.0.8103.78`), `localPort`, `remotePort`, `durationMs`. |
| `web_session_closed` | [Test.WebSession.Close-GuestWebSession](../framework/runner/modules/Test.WebSession.psm1) | A web session ended; carries `vmName`, `guestKey`, `generation`, `reason`, `forced`, `durationMs`. |
| `ocr_provider_unavailable` | [Test.OcrEngine](../framework/runner/modules/Test.OcrEngine.psm1) | A requested OCR provider isn't available on this platform; carries `provider`. |
| `ocr_provider_failed` | [Test.OcrEngine](../framework/runner/modules/Test.OcrEngine.psm1) | Provider call threw mid-OCR; carries `provider`, `imagePath`, `error`. |
| `vnc_reconnect_failed` | [Test.VncProvider.Repair-VncConnection](../framework/runner/modules/Test.VncProvider.psm1) | VNC re-handshake threw; carries `vmName`, `hostPlatform`, `error`. |
| `perf_context_unavailable` | [Test.SequenceEngine](../framework/runner/modules/Test.SequenceEngine.psm1) | perf-context setup failed; carries `reason` (`sequence_read_failed`/`setup_failed`), `path`. |
| `last_failure_write_failed` | [Test.SequenceEngine](../framework/runner/modules/Test.SequenceEngine.psm1) | last_failure.json write failed; carries `path`, `error`. |
| `sidecar_write_failed` | [Test.SequenceEngine](../framework/runner/modules/Test.SequenceEngine.psm1), [Test.SequenceHandler](../framework/runner/modules/Test.SequenceHandler.psm1) | An action's sidecar write (current-action.json / break-active.json) exhausted retries; carries `file`, `path`, `attempts`, `error`. |
| `status_doc_corrupt` | [Test.Status](../framework/runner/modules/Test.Status.psm1) | status.json parse failed at cycle start; original moved to `.corrupt.<UTC>.json`. |
| `guest_diagnostic` | [Test.SequenceHandler.saveSystemDiagnostic](../framework/runner/modules/Test.SequenceHandler.psm1) | The event includes `success`, `mechanism`, `attempted[]`, `exitCode`, `bytes` and `skipped`. If the time is available, `elapsedSeconds` gives the number of full seconds and `elapsedMs` gives the total time in milliseconds. For each SSH failure, `rungEvidence[]` includes `elapsedMs` and `timeoutSeconds`. If the guest sent a progress marker, `lastOperation` and `operationStartMs` identify the last operation and its start time in the report. |
| `guest_clock_accounting` | [Test.SequenceHandler.saveGuestClockSnapshot](../framework/runner/modules/Test.SequenceHandler.psm1) | Advisory ARM64 Hyper-V clock sample around the processor restart. Carries `phase`, `diagnosticOutcome`, `analysis`, `outPath` and, for an incomplete capture, `reason` (`ssh-timeout`, `ssh-not-ready`, `ssh-failed`, `samples-incomplete`, `clock-evidence-capture-error`). After the restart, `sshReadiness` reports `ready`, `cause`, `attempts` and total `waitedSeconds`. When the [closing handshake](test-sequences.md#428e4df6-003a) counts as a login attempt, its duration is included as `closingHandshakeSeconds`. |
| `schema_violation` | [Send-CycleEventSafely](../framework/runner/modules/Test.Log.psm1) | An emit-site record failed the schema check; carries `badEvent` + `violations[]`. The bad event is preserved on the line that follows. |
| `ndjson_write_gap` | [Write-CycleNdjsonEvent](../framework/runner/modules/Test.Log.psm1) | The NDJSON append itself failed; gap-sentinel written to `cycle.events.gaps` carrying `droppedEvent`, `droppedAction`, `writeError`. |

New events MUST be added here in the same commit that introduces them,
so a streaming consumer never discovers a new
event name in production.

**Queued events.** An event raised while no cycle is open -- the outer
runner's startup recovery and its runner faults, and the leftover-VM
record of an orchestration cycle, whose folder opens after the
cycle-start sweep -- has no stream to join,
and the log-root fallback is a file nothing collects. It waits in
`<runtimeDir>/cycle-events.pending.json` (`Add-PendingCycleEvent`) and
`Start-LogFile` writes it into the next cycle's stream through
`Send-CycleEventSafely`, ahead of `cycle_start` and oldest first. A
runner keeps the code it started with, so before that drain
`Start-LogFile` also queues a `runner_fault` for each failed attempt
the attempt history records after its newest passing attempt and no
`runner_fault` carried, ahead of any queued event dated after it, and
marks the attempt (`runner-fault.queued`) so neither it nor a fault the
runner queued itself is sent twice. A fault already in the stream of
one of the newest few cycles opened after the attempt failed whose
folders the log directory still holds (a cycle running older code
carried it) is marked and not queued again. A failure the history
moved to `olderFailures` is never queued, so the oldest failure of a
streak longer than the attempt window is left out when the opening
cycle's own gate pushes it there. Each queued event keeps its own
`timestamp` and is stamped with the delivering cycle's
`cycleFolder`, `cycleStartTimeUtc`, `runID` and `hostID`, so it names the
cycle it belongs to under its own fields (`abortedCycleFolder`,
`attemptGeneration`). The order is Loki's: a line joins a stream only
while it is at most an hour behind the newest line already there, and
a runner fault followed by an hour-long failure pause would be refused
after `cycle_start` or after a newer queued event. Delivery is at least
once: the queue is rewritten only after the stream holds what was
delivered, so a failed write leaves the event queued for the next
cycle, and an interruption between the two writes delivers it again
with the same `eventId`.

<a id="42fa6f45-0031"></a>

### Defining the schema-violation contract

When a record fails validation, Send-CycleEventSafely:

1. Logs a `Write-Warning` naming the bad fields + event type.
2. Emits a synthetic `schema_violation` event **before** the original
   record, carrying the violation list + the offending event's `event`
   name (the payload itself is NOT duplicated because the original
   record follows on the next line).
3. Writes the original record as-is. The original is NEVER rejected
   -- a cycle does not fail because its telemetry was malformed, and
   truncated telemetry is a worse signal than a bad record with its
   violation report next to it.

`Get-CycleEventSchemaDescriptor` exposes the live schema to
dashboards / CI / introspection tooling that needs the required +
typed contract without re-deriving it.

<a id="42fa6f45-0032"></a>

## Snapshot manifest sidecars

[Test.SnapshotManifest.psm1](../framework/runner/modules/Test.SnapshotManifest.psm1)
co-locates Yuruna-owned metadata next to every hypervisor-level
snapshot so a restore can refuse a snapshot it doesn't recognize.

<a id="42fa6f45-0033"></a>

### Defining the snapshot manifest

`saveDiskSnapshot` writes a JSON manifest at
`<runtimeDir>/snapshots/<vmName>__<snapshotId>.manifest.json`
immediately after the hypervisor confirms the save. Payload:

| Field            | Source                                                  |
| ---              | ---                                                     |
| `vmName`         | The VM the snapshot was taken on.                       |
| `snapshotId`     | Hypervisor-level id (Hyper-V checkpoint name, virsh snapshot name, UTM bundle name). |
| `hostPlatform`       | Platform (host.windows.hyper-v, host.macos.utm, host.ubuntu.kvm). |
| `hostName`       | `[System.Net.Dns]::GetHostName()` for multi-host pools. |
| `takenAtUtc`     | ISO-8601 timestamp.                                     |
| `writerPid`      | PID that took the snapshot.                             |
| `cycleStartTimeUtc`        | The cycle that took it (joined with NDJSON events).     |
| `runID`          | The runner spawn that took it.                          |
| `manifestVersion`| Schema version (1).                                     |

<a id="42fa6f45-0034"></a>

### Defining the snapshot restore contract

`loadDiskSnapshot` and `recoverFromSnapshot` call
`Test-SnapshotManifestMatch` between the existing-snapshot check
and the actual `Restore-VMDiskSnapshot` call. Three outcomes:

* **`ok`** -- manifest present + every field matches the requested
  `(VMName, SnapshotId, HostPlatform)`. Restore proceeds.
* **`missing`** -- no manifest. Warn-only: emit a
  `snapshot_manifest_missing` NDJSON event, proceed (legacy
  snapshots predate the manifest sidecar).
* **`mismatch`** -- manifest present but at least one field differs.
  HARD REFUSE: emit a `snapshot_manifest_mismatch` NDJSON event
  carrying the violation list, return `$false` from the handler.

The handler emits `failureClass=snapshot_restore_failed,
severity=hard` on a mismatch so the remediation dispatcher
routes the operator straight to the snapshot subsystem.

<a id="42fa6f45-0035"></a>

## Image-integrity gateway

[Yuruna.Image.psm1](../framework/host/modules/Yuruna.Image.psm1) generalizes
the warn-only SHA-256 verification policy first established for the
Ubuntu live-server ISOs.

The Windows 11 ISO is outside this gateway: `Initialize-GuestImage.ps1` downloads it
from the short-lived signed URL that Fido obtains from Microsoft, and
Microsoft publishes no machine-readable digest for that file, so its
content is not checked. Only `Fido.ps1` itself, pinned by version and
SHA-256, is verified before it runs.

<a id="42fa6f45-0036"></a>

### Defining Save-ImageWithChecksum

`Save-ImageWithChecksum -SourceUrl <url> -DestPath <path>
[-ExpectedSha256 <hex>] [-ChecksumUrl <url>]
[-ChecksumTargetFileName <name>] [-ChecksumPattern <regex>]
[-OnMismatch <policy>] [-OnMissingChecksum <policy>]
[-OnUnreachableChecksum <policy>] [-VerifyUbuntuSignature]
[-RetryBudgetSeconds <n>]`

Behavior:

1. Routes the download through `Save-CachedHttpUri` when available
   (Squid bump + per-process custom CA trust) and falls back to a
   direct `Invoke-WebRequest`.
2. Computes SHA-256 of the downloaded file.
3. Compares against `-ExpectedSha256` directly OR by parsing a
   publisher checksum file at `-ChecksumUrl` (default pattern
   matches the conventional `<sha256>  <filename>` layout used by
   the cloud-images mirrors). The checksum file is fetched to disk
   and those exact bytes serve both the hash parse and the optional
   GPG verify, so the signature and the hash can never describe two
   different fetches -- and no response has to be decoded from a
   `.Content` whose type depends on the server sending a
   `Content-Type` header.

Three separate outcomes, three separate policies, each taking
`WarnAndContinue` *(default)* / `WarnAndDelete` / `Throw`:

* **`-OnMismatch`** -- a hash was found and it does not match. Emit a
  visual banner `Write-Warning`; keep, delete, or throw.
* **`-OnMissingChecksum`** -- nothing was available to compare
  against: no checksum source was supplied, the publisher's list
  carries no line for this file, or the file is not published at all
  (HTTP 403/404/410).
* **`-OnUnreachableChecksum`** -- the checksum file could not be
  fetched inside the retry budget. Kept distinct because an
  unreachable mirror says nothing about what the publisher ships,
  and this fetch is the request most exposed to a half-built proxy.

All three default permissive so a call site that has not stated a
policy keeps the behavior it had. A mirror that ships no hash is a
publisher's choice rather than evidence of tampering, and the
no-source branch is the one every AL2023 bring-up takes when the
release directory lists no sidecar. Tighten per call site, not by
flipping the default.

`Test-UbuntuServerImageChecksum` in
[Yuruna.UbuntuImage.psm1](../framework/host/modules/Yuruna.UbuntuImage.psm1)
keeps the codename resolver on top of this gateway and classifies
the same three outcomes.

<a id="42fa6f45-0037"></a>

## Log rotation

[Test.LogRotation.psm1](../framework/runner/modules/Test.LogRotation.psm1) is
the general-purpose byte-bounded rotation primitive for the
`Add-Content`-style append-only files outside the per-cycle log
folder (which has its own rotation via
`Invoke-CycleLogRotation`).

<a id="42fa6f45-0038"></a>

### Defining the log-rotation policy

* `LOG_BYTE_LIMIT = 1 MB` -- threshold for rotation
* `LOG_FILE_KEEP = 10` -- number of `.1 .. .10` archives retained

Both are code constants by design (matches `FailurePauseMaxSeconds` /
`CycleHistoryLimit` patterns); an operator greps + tunes without a
config-schema migration.

`Invoke-LogRotation -Path <file>` is throttled per-path via
`Test-LogRotationDue` (60 s window) so a tight write loop doesn't
pay a `Get-Item` on every emit. When the size threshold is crossed:

```
events.log         -> events.log.1
events.log.1       -> events.log.2
...
events.log.9       -> events.log.10
events.log.10      -> (dropped)
```

Currently wired into `Write-VaultEvent` in the authentication
extension. Future `Add-Content` paths adopt the helper with one
`Invoke-LogRotation -Path $logPath -Confirm:$false` call before each
append.

<a id="42fa6f45-0039"></a>

### Cycle-folder rotation policy (`Invoke-CycleLogRotation`)

The per-host cycle-log directory is bounded so a long-running runner
does not fill disk with thousands of cycle folders. Rotation fires when
the top-level folder count reaches `CYCLE_HISTORY_TRIGGER`, moving the
oldest folders into a `history.YYYY-MM-DD/` subdirectory and keeping the
most recent `CYCLE_HISTORY_KEEP` (30) at the top level for quick triage.
`CYCLE_HISTORY_LIMIT` (1000) is the absolute hard ceiling. A trigger
equal to that ceiling would let the count swing KEEP..LIMIT (30..1000)
between trims -- a large, mostly-idle backlog -- so the trigger is kept a
small multiple of KEEP, holding the swing to KEEP..TRIGGER while
trimming infrequently enough that the sort cost is negligible.

<a id="42fa6f45-003a"></a>

## Runner state machine

[Test.RunnerState.psm1](../framework/runner/modules/Test.RunnerState.psm1) gives
the outer runner's lifecycle an explicit observable shape so a
watchdog / dashboard / autonomous loop doesn't have to reconstruct
"what is the runner doing right now" from heartbeat mtimes, pidfile
presence, and cycle-folder existence. Each transition is atomically
written to `<runtimeDir>/runner.state.json` AND emitted as a
schema-validated `runner_state_transition` NDJSON event.

<a id="42fa6f45-003b"></a>

### Defining the runner-state enum

| State          | Meaning                                                            |
| ---            | ---                                                                |
| `idle`         | Runner alive and ready for the next cycle.                         |
| `cycle-start`  | A new cycle is starting; pre-spawn work in flight.                 |
| `in-cycle`     | Inner runner is executing steps.                                   |
| `cycle-end`    | The outer is closing an attempt after exit 0, a completed degraded cycle (75), an inner-side runner-gate hold, or handoff preflight.                |
| `fault`        | The outer is handling a failed or unrecorded cycle attempt.                      |
| `paused`       | Failure pause waiting for new commit / cap elapsed.           |

<a id="42fa6f45-003c"></a>

### Defining the valid transitions

```
idle        -> cycle-start, fault   (fault only from startup recovery)
cycle-start -> in-cycle, fault, paused
in-cycle    -> cycle-end, fault
cycle-end   -> idle
fault       -> paused, idle
paused      -> idle, cycle-start
```

The `cycle-start <-> paused` pair is the healthy pool-hold loop
(`configuredState=paused` gates a started cycle; each ~30s re-poll
re-enters `cycle-start`).

`Test-RunnerStateTransition` is the predicate. An out-of-band write
(e.g. an extension that ships its own state pump) that goes through
`Set-RunnerState` with a pair outside the adjacency map is logged as
`Write-Warning` but recorded anyway -- the validator's purpose is
to surface drift, never to lose telemetry. The schema validator
ALSO enforces that `fromState` and `toState` values are in
the canonical enum.

<a id="42fa6f45-003d"></a>

### Defining the boot-time fault synthesis

`Initialize-RunnerState` reads the prior `runner.state.json` at outer
startup. If the prior `current` is not `idle` AND the prior `runID`
differs from the new outer's, the previous runner crashed
mid-lifecycle. The startup emits TWO synthetic transitions on the NDJSON
stream:

1. `<prior-state> -> fault`  (the crash boundary)
2. `fault -> idle`           (the startup recovery resolution)

A downstream consumer following the stream therefore sees the crash as
a discrete event pair rather than a silent gap. Pairs with the
filesystem-level startup recovery: file system artifacts get
archived; the state machine narrates the semantic recovery.

<a id="42fa6f45-003e"></a>

### Defining the runner.state.json shape

```
{
  "current":   "<state>",
  "since":     "<ISO-8601 UTC>",
  "runID":     "<GUID>",
  "writerPid": <int>,
  "lastCycleStartTimeUtc":     "<ISO-8601 UTC>",
  "lastCycleNumber": <int>,
  "history": [
    { "from": "<state>", "to": "<state>", "at": "<UTC>", "reason": "<text>" },
    ...
  ]
}
```

`history` is capped at the last 20 transitions; the canonical
history is the cycle.events.ndjson stream.

<a id="42fa6f45-003f"></a>

## Cycle remediation dispatcher

[Test.Remediation.psm1](../framework/runner/modules/Test.Remediation.psm1) routes a
recorded failure to a recovery handler based on its `failureClass`.
The FailureClass enum has been the routing key on the wire since
schema v2 of `last_failure.json`; the dispatcher gives that key
something to dispatch *to*.

<a id="42fa6f45-0040"></a>

### Defining the remediation dispatcher contract

`Invoke-Remediation` reads `last_failure.json` (or accepts an inline
hashtable) and returns a recommendation:

```
@{
  FailureClass   = '<one of the FailureClass enum>'
  Severity       = '<hard|soft|unknown>'
  Recommendation = '<one of the recommendation enum>'
  Actions        = [string[]]   # ordered ops the caller should run
  Rationale      = '<short human-readable>'
  HandledBy      = '<handler identifier>'
  AutoApply      = $false       # advisory by design (today)
  Source         = '<path or "(inline)">'
}
```

The **Recommendation enum** is a small finite set so a streaming
consumer can pivot without free-text matching:

`retry_immediately`, `retry_with_backoff`, `restart_from_snapshot`,
`reconnect`, `pause_and_inspect`, `operator_intervention_required`,
`escalate`.

Built-in handlers cover every value in the FailureClass enum so
`last_failure.json` is never observed without a routing target. The
handlers are **advisory** today: they return what to do, not what was
done. A future iteration can flip individual handlers to active mode
(calling Repair-VncConnection / Wait-SshReady / Restore-VMDiskSnapshot
directly) when the autonomous loop's blast radius is bounded.

`Register-RecoveryHandler` lets external modules override or extend a
class -- last-writer-wins, so loading a project-specific
`Test.Remediation.<area>.psm1` can replace the default for any class.
The registry appears in `Get-YurunaRegistryDirectory` alongside
SequenceAction / HostIO / OcrProvider / HostCondition.

Every dispatch emits a `remediation_recommended` NDJSON event
(failureClass, severity, recommendation, handledBy, autoApply, vmName,
guestKey, hostPlatform, actionVerb, source) so a stream consumer follows
the dispatcher's decision without reading the recommendation object
back from memory.


<a id="42fa6f45-0041"></a>

### Defining Baseline, Configuration, Implementation, and Telemetry

These four views use the terminology of `protect-sequence.txt` and the
Syzor article `2026-09.syzor.draft04.pdf` (Tables 2 and 3). They describe
related evidence, not four interchangeable names for configuration files.

| View | Meaning | Yuruna usage |
| --- | --- | --- |
| **Baseline** | Intended requirements: permitted outcomes and required outcomes. | State the requirement separately from settings and observations. A test expectation can express a requirement, but a snapshot named `baseline` is still a snapshot. |
| **Configuration** | Explicit settings in code, files, and tools. | `pools.yml`, `test.config.yml`, resource declarations, and configured pool state. |
| **Implementation** | What the running system actually does. | Running hosts, guests, services, and their effective behavior. Source code and an SBOM alone do not establish this view. |
| **Telemetry** | Observations and evidence collected from the system. | Heartbeats, probe results, logs, events, and measurements. These observations may cover only part of the Implementation. |

Pool configuration is Configuration, not Baseline: it records explicit
settings, not the independent requirement those settings should satisfy.
`configuredState` is the pool's saved `run`, `paused`, or `drain` setting.
A member's reported status and immediate pause/resume controls remain
separate. Service start/stop requests use `requestedState`; observed service
health is evidence and does not change that request by itself.

Use **running implementation** when "implementation" could mean source
code. Keep established technical names such as container runtime, process
environment, Kubernetes manifest, artifact manifest, and snapshot baseline.
These are not names for the security views above.

<a id="42fa6f45-0042"></a>

### Defining access conditions and differences

The article uses sets to compare the results of access requests.
**B** contains the permitted results in the Baseline.
**N** contains the necessary results in the Baseline and is a subset of B.
**C** is Configuration, **I** is Implementation and **T** is Telemetry.
Use the same scope, format for results and period of observation for each set.

| Term | Meaning in the article |
| --- | --- |
| **Authorized** | Access that the Baseline identifies as permitted. The authorization decision of a tool and the type of incident have different meanings. |
| **Shortfall** | Results in the Configuration that are not permitted in the Baseline (C minus B). Each set must have the same scope, format for results and period of observation. |
| **Patch** | The part of a Shortfall that the Implementation does not include ((C minus B) minus I). This difference can be good. The Configuration and the Implementation must agree. Use "software update" for a change to software. |
| **Drift** | Results in the Implementation that the Configuration does not include, together with Patch ((I minus C) union Patch). Drift can include good changes. Drift does not always show an incident. |
| **Finding** | Results in the Telemetry that the Configuration does not include (T minus C). A missing namespace declaration does not always show a Finding. |
| **Unmonitored** | Results in the Implementation that the Telemetry does not show (I minus T). If observations are missing, they cannot show which results occur in the Implementation. |
| **Nonconformity** | Results in the Telemetry that are not permitted in the Baseline (T minus B). This condition does not automatically identify the type of incident. |
| **Exposure** | Results in the Implementation that are not permitted in the Baseline (I minus B). This condition does not automatically identify the type of incident. |
| **Unavailability** | Necessary results that the Implementation does not include (N minus I). N is the set of necessary results in the Baseline. A service interruption does not always show this condition. |

These terms are assessment conditions and differences, not automatic incident
classifications. A failed test, absent namespace, stale configuration revision,
or invalid runner-state transition does not by itself prove a Finding,
Nonconformity, or Drift in this model. Diagnostics describe the evidence they
have: a **configuration mismatch**, **diagnostic observation**, **outdated
configuration**, or **unexpected transition** as appropriate. Operational
incidents keep their existing meaning and workflow.

The [Yuruna ontology](ontology/README.md) models this vocabulary as the four
assessment views and nine assessment conditions, with
their provenance recorded in the ontology file. It does not add security-set comparisons, proof agents, or
new detectors.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
