<a id="4268e4cb-0001"></a>

<a id="yuruna-download-agent-service----one-download-for-the-whole-lab"></a>

# Download agent

> **Who this is for.** Operators configuring guest media reuse in a Syzygy lab.
> The download agent uses the image storage tier and keeps its audit and
> status on the pool tier.

<a id="4268e4cb-0002"></a>

## What it is

The **download agent** runs on a service VM
(`yuruna-download-agent-service`) that serves guest media from `yuruna.images`.
It resolves each guest image the way the host scripts do, downloads it
once, verifies the publisher checksum, stores it under a content-addressed
generation name, and serves the bytes over HTTP with `Range` support. A host
does not take the agent's word for an Ubuntu image: it checks the bytes against
the publisher's checksum list itself, and deletes and refuses an image no list
names. A background scanner re-checks each image against its origin on a schedule so the
pool never drifts silently out of date, and an embedded web UI shows what the
pool holds and what it costs in disk. Operators can force a refresh and can
delete or prune completed images in local mode.

- **Reuse across labs.** Shared image storage coordinates downloads by artifact.
  A managed request retries through the download agent when the agent or share
  is unavailable. Standalone hosts and labs with confirmed local storage keep
  their existing origin fallback.
- **Reads are open, writes are gated.** The UI, the catalog, the metadata, the
  bytes, and `/healthz` answer any client on the trusted LAN. Refresh, delete,
  and prune require the dashboard's rotating lab token or the internal authentication key.
  Every request must name the agent in its `Host` header by an address, its
  hostname, `localhost`, or a name the building host lists in
  [`vmStart.serviceHostnames`](test-config.md#42b11c32-0015); any other name is
  refused (`421`), so a page whose own name was made to resolve to the agent
  cannot start downloads through it.
- **The shares are durable.** Stopping the service destroys the VM. A rebuilt
  agent reads verified artifacts from image storage and writes per-lab
  service state to pool storage.

Every host-side `Initialize-GuestImage.ps1` asks the agent before it contacts a publisher --
the Ubuntu Server ISOs, the shared extension cloud image, Amazon Linux 2023,
virtio-win, and (best effort) the Windows 11 media. What each script does with
the answer is in
[guest-image-setup.md](guest-image-setup.md#agent-first-image-downloads): a host
holding the current artifact stops immediately, and a host that needs bytes
takes them from the LAN. The caching proxy and download agent may fetch the
base cloud image during first-start bootstrap.

The Go daemon (image store over image storage, freshness scanner,
single-flight downloads, embedded web UI) lives under
[`server/`](../framework/runner/extension/download-agent-service/server/) inside the
extension. The extension's own `default.psm1` exposes the host-side cmdlet
vocabulary shared across extension areas: `Get-DownloadAgentInfo`
returns the uniform status hashtable, currently a stub whose flags stay
`$false` until host-side status probing against a running download agent VM is wired
up; `Test-DownloadAgentHost` is the reachability preflight a caller
runs *before* committing to an agent address, so an unreachable agent
surfaces up front rather than in the middle of a multi-gigabyte fetch.

<a id="4268e4cb-0003"></a>

## Activating it

In local mode, `New-LocalLabStorage.ps1` creates `yuruna.images` beside
`yuruna.pool` and `yuruna.stash` under the lab folder. In NAS mode,
`Start-Syzygy.ps1` verifies a separate images account and creates
`yuruna.images` directly within the selected SMB share. Point multiple labs
at that same location to reuse the downloaded media.

To bring it up or rebuild it by hand:

```powershell
pwsh operate/service/Start-DownloadAgentVM.ps1 [-VMName yuruna-download-agent-service]
pwsh operate/service/Stop-DownloadAgentVM.ps1   # tears the VM down; the pool is untouched
```

`Start-DownloadAgentVM.ps1`, in order:

1. **Checks the pool and images bindings.** Each share uses its own scoped
   credential from the configuration service. A missing image mount leaves the
   daemon available for diagnostics and unable to serve image media.
2. **Starts the Syzygy service first.** The guest fetches the framework
   archive from `http://<host>:<port>/yuruna-archive.tar.gz` minutes into its
   first boot.
3. **Delegates to `framework/host/<platform>/guest.download-agent-service/New-GuestVM.ps1`**,
   which builds the seed and the VM. The Go daemon is compiled **inside** the
   guest -- no host `go` toolchain is needed.
4. **Waits for `:80` to serve.** The initial budget is 45 minutes and can double
   while cloud-init reports it is running or has yet to start. After the guest
   gets an address, it still needs to install the toolchain, build the daemon,
   and mount the share. To re-check a running VM, set the initial budget with
   `YURUNA_DOWNLOAD_AGENT_SERVICE_READY_TIMEOUT_SECONDS=<seconds>`.
5. **Publishes the marker with the readiness verdict**, then refreshes the host
   registration so the dashboard picks it up within one aggregator poll.

On Windows the script needs an elevated session (Hyper-V VM creation), and says
so before it changes anything.

If `:80` never comes up, the script SSHes into the guest with the harness key and
prints `cloud-init status`, the unit's journal, the listener table, the pool
and images mount state, and the tail of `/var/log/cloud-init-output.log` -- so a failed build
shows the reason instead of a dead URL.

<a id="4268e4cb-0004"></a>

## The Download pool

Artifacts and service state have separate roots.

```
yuruna.images/
    <hostPlatform>/<imageKey>/                 local generations and manual drops
    .downloads/                           shared NAS reservations and generations
yuruna.pool/download-agent-service/
    audit.<agent>.jsonl                    one line per unlock and mutation
    status.<agent>.json                    last snapshot
```

- `<hostPlatform>` is `windows.hyper-v`, `ubuntu.kvm`, or `macos.utm`.
- `<imageKey>` is the guest folder name (`guest.ubuntu.server.24`,
  `guest.ubuntu.server.26`, `guest.amazon.linux.2023`, `guest.windows.11`),
  except the extension service guests, which share one pooled artifact under
  `ubuntu.extension.26`, and auxiliary artifacts, which get a key of their own
  (`virtio-win`).
- The full identity of one entry is `(hostPlatform, imageKey, arch, variant)`, with
  `arch` in `amd64|arm64` and `variant` in `stable|daily`. `variant` names the
  *requested preference*, so two preferences that resolve to the same artifact
  keep separate pointers.

**Why generation names instead of plain upstream filenames.** Several families
publish a fixed filename whose content changes (the cloud image, daily ISOs).
With plain names, promoting a new download would rename over the previous
generation and could disrupt a host streaming it over SMB. In local mode, a
refresh writes into `.staging/`, verifies the bytes, moves them into place,
writes a sidecar, and updates the pointer last. A host already streaming the
old generation keeps its file handle. When the new hash matches an existing
generation, the agent can update its freshness and pointer. When an existing
file has the right name and wrong byte count, verified bytes replace it while
an existing reader keeps its handle. In shared NAS mode, each attempt stages
under `.downloads/` and publishes a result record after verifying and moving
its payload into place.

**Retention.** Local mode retains the current and previous generation per
identity. A NAS store retains completed generations until manual deletion.
Stop image writers in every lab using the share and verify all transfers
are closed before deleting the shared folder on the NAS or through SMB.

**NAS admission.** One Syzygy downloads an artifact initially. Another Syzygy
may start after `networkStorage.downloadHeadStartSeconds` seconds, which defaults
to 10,800. The first verified result becomes available to all labs. The other
Syzygy verifies that result before canceling its own transfer. An interrupted
attempt can keep its reservation when its stream closure cannot be confirmed.
To clear an abandoned reservation, identify the image and claim path from
the diagnostics, stop all agents using the share, confirm their transfers
closed, and clear the abandoned record before restarting the agents.

**Operational state** -- `audit.<agent>.jsonl` (one line per unlock and pool
mutation) and `status.<agent>.json` (last action, counters, health, heartbeat)
-- survives a service restart because both live on the pool share rather than
inside the disposable VM. `<agent>` is the agent's `--host-id`, or its VM's
hostname when none is set: every agent of a pool writes files of its own, because
over CIFS an append is not atomic across clients, and two agents appending to one
log could interleave or overwrite each other's lines. When no state directory is configured the store is
an inert no-op, so unit tests and a pool-less bring-up run without a NAS. A
write failure there is recorded in the status's health field and never blocks
the mutation itself: losing the audit trail is strictly better than refusing
to serve images because the share went read-only. Internally the store holds
two separate locks rather than one: the mutex guarding the in-memory snapshot
is never held across a file operation, because `/healthz` reads that snapshot
and the launcher polls `/healthz` to decide the daemon is up -- a lock held
across a CIFS write to a hung NAS would hang the one endpoint whose entire
purpose is to keep answering while the share is sick. A second lock
serializes the writes themselves.

<a id="4268e4cb-0005"></a>

## Freshness and the scanner

An image is **fresh** for `freshnessSeconds` after its `lastVerifiedAt`, which is
stamped whenever a direct origin probe matches the stored metadata (filename,
URL, `Content-Length`, `Last-Modified` -- the same four fields the host-side
skip-guard compares). Every `scanIntervalSeconds` the agent walks the pool and
acts on anything whose freshness expires within `prefetchLeadSeconds`:

- **Probe matches** -> `lastVerifiedAt` is bumped. No bytes move. This is the
  common case, and nearly free.
- **Probe differs** (new point release, changed length) -> a single-flight
  download runs, the checksum is verified, a new generation is written, and the
  pointer flips. If it fails, the **previous verified artifact stays servable**
  and the next scan retries.
- **Origin unreachable** -> nothing is stamped. The pool serves stale rather than
  certifying staleness as freshness.

Two caching proxy rules are load-bearing and easy to get backward:

| Traffic | Path | Why |
|---|---|---|
| Byte downloads | Squid first (`:3128` / ssl-bump `:3129`), direct on any proxy failure including the offline-mode `504` | The bytes are exactly what a cache is for |
| Freshness probes and resolver fetches | **always direct** | The proxy pins `.iso`/`.zip` with `override-expire override-lastmod` and runs `offline_mode` after cache warming. A proxied `HEAD` returns headers frozen during cache warming as a success, which would certify staleness as freshness forever |

**Seeding.** Content enters the pool three ways. With `autoSeed` on (the
default), each scan reads the pool aggregator's host roster, derives the host
platforms present, and pre-downloads the stable families for **every architecture
each host platform can run** -- UTM is Apple Silicon, Hyper-V and KVM ship on both,
and the roster carries no arch field to narrow it by -- at most two seed
downloads at a time so seeding never starves an interactive request. Beyond
that, a host's first request creates an entry on demand, and the UI's Force
refresh creates one manually. Hosts the aggregator has no status for are covered
on demand -- never an error.

Seeding both architectures costs one extra copy per stable family on the two
both-arch host platforms, and it is what keeps an ARM64 Hyper-V or KVM host
addressable at all. An architecture left out of the scan gets no catalog row, no
seed and no drop folder, leaving only the on-demand path -- which has to resolve
the family before it can create anything. For a best-effort family whose
resolver is down that is a closed loop: the request answers `unsupported`
because there is no entry, and the entry can never be created because the
resolver cannot run.

`guest.windows.11` and `virtio-win` are never seeded: a best-effort family
should not spend seed bandwidth, and virtio-win is wanted only by hosts that
build a Windows guest. They still get a catalog row -- and Windows 11 a drop
folder -- for each architecture, which costs nothing until an operator fills it.
virtio-win is the exception that stays x86-64 only, because the bundle carries
no ARM64 drivers to offer.

<a id="4268e4cb-0006"></a>

## Windows 11: a best-effort family, and what it is worth

Microsoft publishes no fetchable URL for the Windows 11 media. The page mints a
short-lived signed one per visit, which is why every `guest.windows.11`
`Initialize-GuestImage.ps1` either drives **Fido** (a PowerShell script that asks for that
URL the way the page does) or, on KVM, gives up and prints manual instructions.

The agent does the same centrally: its VM installs PowerShell and vendors Fido --
the same tagged release, verified against the same SHA-256, that the host scripts
pin -- and the daemon runs it to mint a URL and download once for the lab.

Best effort means exactly that:

- **Fido is a Windows-oriented script that refuses other platforms outright**
  ("This feature is not available on this platform.", exit 403 -- which the OS
  reports as 147). The agent VM's cloud-init therefore disables that platform
  gate after verifying the pinned hash; the request flow behind the gate is
  plain web requests and works under Linux pwsh, but nothing guarantees it
  survives a Microsoft page change. The [Diagnostics page](#diagnostics)'s
  resolver test is how you prove the whole chain on a live agent.
- **The minted URL is short-lived**, so the daemon has to download immediately
  on resolve; there is no stored URL to re-check later. Freshness for this one
  family therefore compares filename and size only, never the URL -- every
  resolve produces a different one.
- **PowerShell and Fido are both best-effort installs.** Either can be missing
  after a build. The cloud-init log says which state the VM is in --
  look for the `Windows 11 family ENABLED` or `Windows 11 family UNAVAILABLE`
  line in `/var/log/cloud-init-output.log`.
- **Microsoft can refuse.** A resolve costs one session on their front
  end, and a session it considers too chatty for the address it came from is
  rejected outright: Fido prints `Error: Sentinel marked this request as
  rejected.` and exits 3. The agent runs one resolver per architecture at
  a time. It shares a successful URL for half an hour. The resolver caches
  failures for five minutes, and the agent waits an hour after a failure
  before scheduling another automatic resolve for that architecture.
  Reading a cached error does not restart the timer.

For a confirmed Microsoft refusal the matching Windows catalog entry carries
`windowsRefusedUntilUtc`. While that time is in the future, Hyper-V and UTM
skip their local Fido attempt for the same architecture. An ARM64 refusal
leaves x64 available. A missing interpreter, an expired refusal or an
unrelated error leaves the usual fallback policy in force. Hosts can still
use an existing ISO, including one the agent adopts during the cooldown.

<a id="4268e4cb-0007"></a>

### When the resolver is refused: the drop folder

If a supported guest still needs media, the runner reports
[`image_media_required`](failure-schema.md#failure-class-image_media_required).
Read the reason in the failure report and use the linked Microsoft page to
download the English Windows 11 ISO for the indicated architecture. To share
it across hosts, copy it to the manual folder shown in the report or on the
agent's Windows row. For one host, use the local path in the report.

When Microsoft refuses the download, the agent returns the matching catalog
entry with the refusal. The runner reports missing media immediately and
checks again on the next scheduled cycle. It respects the resolver cooldown
while checking for an ISO supplied manually. Missing media does not count
toward guest quarantine. Other guests continue unless the plan explicitly
stops on failure.

The drop folder is `<hostPlatform>/guest.windows.11/manual/<arch>.<variant>/`
under image storage. Each supported architecture has its own folder, so
ARM64 and x86-64 Hyper-V hosts get the corresponding media. The agent creates
the folder when the family becomes unavailable. The UI shows the SMB path
(`//nas/share/...`) when the guest supplies `--images-network-path` from the
images binding. Otherwise it shows the path under the guest mount point.

What happens next needs no button. Within one scan the agent notices the file,
waits until it has stopped growing (a copy in progress must not be published as
a whole ISO), checks that the image is whole, hashes it, moves it in under the
usual generation name, and publishes it through the local pointer or the
shared NAS result record. A copy that
paused for longer than the wait is caught by the image itself: the file must
reach the size its ISO 9660 volume descriptor declares, and its UDF volume must
end with its closing anchor descriptor, which a copy that set the full length
before writing the bytes has not reached. Until then the row shows why the drop
was not adopted, and the file stays in the folder for the copy to finish.
After adoption, the agent serves the image over the LAN and counts it in the
totals. Operators can delete or prune it in local mode. Shared NAS generations
require manual cleanup. Its `checksumVerdict` is `none` and its `sourceUrl` is
the publisher's download page. The agent can check file integrity, but only
the operator knows where these bytes came from.

Only a family with a hand-download path adopts this way, which today is
Windows 11. Every other family has a resolver of its own -- virtio-win too,
best effort though it is -- and would have its hand-placed copy replaced by the
next resolve, silently, so the drop is refused rather than quietly undone.

**The gain, when it works, is real but uneven.** On Hyper-V and UTM it saves a
repeated multi-gigabyte pull. On **KVM it is a new capability**: that script has
never had an automated path -- it exits non-zero with instructions until an
operator drops an ISO in place -- so a pool holding the media turns a manual step
into an unattended one.

**virtio-win is not best effort.** The KVM Windows guest also needs Fedora's
signed driver ISO: a plain pinned URL the agent resolves like any other family,
seeded on demand and served from the pool like the Ubuntu images.

**These are build-time additions to the agent VM.** An agent VM built before
them has no PowerShell and no Fido; rebuild it (`Stop-` then
`Start-DownloadAgentVM.ps1`, which is what a setup re-run does anyway) to
pick them up.

<a id="4268e4cb-0008"></a>

## The web UI

The daemon serves a single-page UI at `/`, reachable from the Extension hosts
table's deep-link or directly at the base URL the marker publishes. Reads are
open on the LAN; the page polls the same `GET /api/v1/images` that automation
uses, so the UI has no private endpoints.

The catalog and status requests share one storage scan. The agent reads
each distinct shared image recipe once per scan, with at most four
metadata reads in parallel. After three seconds the agent can return the
last complete catalog with its original `asOfUtc` and the time spent on
the current read in `catalogPendingSeconds`. The page marks the delay and
polls again every five seconds while visible.

Before the first catalog is ready, a slow read returns HTTP `503` with
`reason: catalog-pending` and a `Retry-After` header. If the agent has
already checked the mount, `/api/v1/status` can report storage availability
while the catalog is pending. It omits totals until a scan completes.

<a id="4268e4cb-0009"></a>

### The per-image API

Beyond the pool-wide `GET /api/v1/images` above, every image is addressable on
its own by the `{hostPlatform}/{imageKey}` pair the pool catalog names it with:

| Method | Path | Auth | Purpose |
|---|---|---|---|
| GET | `/api/v1/status` | none | agent-level state, including image storage mode, availability, and scan cadence |
| GET | `/api/v1/images/{hostPlatform}/{imageKey}` | none | one image's catalog entry -- its generations, freshness and current verdict |
| GET | `/api/v1/images/{hostPlatform}/{imageKey}/file/{generation}` | none | the artifact bytes for one generation, which is how a host fetches an image rather than downloading it from upstream |
| POST | `/api/v1/images/{hostPlatform}/{imageKey}/ensure` | none | make sure this generation is present, downloading it if it is not. **Deliberately ungated**: it is the call a host makes for itself on the read path, and gating it would mean a host could not fetch an image without an operator credential. It creates no new artifact an unauthenticated caller could not already request. An identity the host platform cannot use -- an arch it does not run, or a best-effort family it does not take -- answers `404` `unsupported`, and a request a browser marks cross-site answers `403`, so a page elsewhere cannot start downloads through an operator's browser |
| POST | `/api/v1/images/{hostPlatform}/{imageKey}/refresh` | lab-token | re-check this one image upstream now |
| POST | `/api/v1/images/{hostPlatform}/{imageKey}/delete` | lab-token | delete a generation in local mode |
| POST | `/api/v1/images/{hostPlatform}/{imageKey}/prune` | lab-token | drop the superseded generations of this image in local mode |

The host allows the agent up to two hours to prepare an image. Once it is
ready, the host has a separate two hours to transfer it. All transfer attempts
share that second deadline. A stream that stops delivering bytes for 60 seconds
can resume from its saved offset. The host checks the complete image against
the agent's SHA-256 before using it.

`POST /api/v1/refresh` (below) is the pool-wide counterpart to the per-image
`refresh`, and is the one route gated by the shared **bearer** token rather
than a UI session -- it is meant for automation, not a button.

<a id="4268e4cb-000a"></a>

### What you can see

**Agent header** shows the daemon version, images availability, scanner
cadence, and the most recent auto-seed outcome. A pending NAS download shows
the time when a second Syzygy can begin.

**One row per `(hostPlatform, imageKey, arch, variant)`:**

| Field | What it tells you |
|---|---|
| State badge | Current state and, during preparation, the active phase and elapsed time. The verification queue shows time spent waiting for the shared image check. |
| Upstream filename | The current generation's real name, as published |
| Size on disk | Current plus previous generation -- what this row costs |
| `lastVerifiedAt` + time to expiry | When the origin last confirmed these bytes, and when the scanner will look again |
| `checksumVerdict` | `verified` (publisher checksum matched), `unpublished` (family publishes none), `none`. When measured, SHA-256 details include the phase, bytes, duration, rate and completion time. A manual image can have separate adoption and verification times. |
| `sourceUrl` / `downloadedAt` | Provenance: exactly where these bytes came from and when |
| Progress | `bytesDone`/`bytesTotal` while a download is in flight |
| Last error | On a `failed` row, the string the attempt died with -- replaced, on a Windows row whose resolver cannot run, by the [hand-download instructions](#when-the-resolver-is-refused-the-drop-folder) |

The completion time identifies the last measured check of this generation.
Reading a cached result does not run another hash. Compare the agent's
measurements with [transfer and verification on the hosts](pool-dashboard.md#422226cb-0009)
to locate a delay.

**Totals row** -- pool bytes used, with per-hostPlatform subtotals: the answer to
"what is eating the share".

<a id="4268e4cb-000b"></a>

### Sorting the table

The table opens with a counter column that numbers the rows *as shown*: it reads
1&hellip;n down the page whatever the sort, which is how many entries the pool
holds. It is furniture, not data, so it does not sort.

Every other column header except Actions is a button: click to sort,
click again to reverse. The arrow says which column is active and which way it
runs. The choice is remembered in the browser and survives a reload.

Two columns deliberately do not sort alphabetically, because their text is not
the question:

- **State** sorts by severity -- `failed`, `downloading`, `absent`, `stale`,
  `fresh`. Alphabetical order would bury the row that needs an operator
  between `absent` and `fresh`.
- **Size** sorts by bytes. As text, "9 GiB" orders ahead of "12 GiB", which
  puts the wrong row at the top.

`Last verified` sorts by timestamp, with never-verified rows gathered at the
oldest end. Rows that tie on the sorted column fall back to their identity, so
the order does not shuffle under the cursor while the page polls.

<a id="4268e4cb-000c"></a>

### The three actions, and when to use each

All three are per-row and gated (an unlocked session or a bearer). Each appends
`{atUtc, action, hostPlatform, imageKey, arch, variant, outcome}` to
`<pool root>/download-agent-service/audit.<agent>.jsonl` and is also available as an API
route for automation. Unlock attempts land in the same file as `unlock` lines
(outcome `ok`, `refused`, `throttled`, or `unavailable`, with the caller's
address), so the trail shows who opened the board and what they changed.

| Action | What it does | Reach for it when |
|---|---|---|
| **Force refresh** | Re-verifies against the origin **now**. Downloads only if something changed -- an unchanged origin just re-stamps freshness in seconds. On an `absent` row it triggers the first download. | A point release just shipped and you do not want to wait for the scan window; or you want to populate an entry the seed pass does not cover (a daily variant, an arch nothing reported). This is the cheap, safe, everyday button. |
| **Delete** | Cancels any in-flight download for the key, clears its staging, removes the pointer **first**, then every generation and sidecar. The row shows `deleting` until complete, and meanwhile an `ensure`, a Force refresh or the scan starts nothing for the row (`ensure` answers `503` with reason `deleting`, so hosts take their own path). | You suspect the stored bytes are wrong, or you need the space back now. The next host request or seed pass re-downloads from the origin -- so this is also the **"force a genuinely new download"** path, stronger than Force refresh, which will not re-fetch bytes the origin calls unchanged. Hosts' local copies are untouched, and an unchanged origin yields the same SHA-256, so their fingerprints match again after the re-download with nothing re-transferred. |
| **Prune previous** | Deletes only the previous generation. The current one stays servable throughout. | The share is filling up and you have accepted the current generation. Retention drops to one for that row until the next refresh creates a new previous. |

`POST /api/v1/refresh` re-verifies the whole pool in one call. That one is
**bearer-only** (the internal authentication key): an automation route, not a button.

<a id="4268e4cb-000d"></a>

## Diagnostics

The **Diagnostics** page (menu -> Diagnostics, or `/diagnostics`) answers
the question the pool table cannot: *why* does a best-effort family not work on
this agent. The table collapses every resolver failure into one `absent` row --
deliberately, so hosts have one behavior -- which leaves nothing to act on when
the family is down. This page shows the evidence, without an SSH session into
the guest:

- **The environment the resolver runs in**: guest OS and kernel, the resolved
  PowerShell interpreter and its version, the vendored `Fido.ps1` with its
  **live SHA-256** (after the platform-gate patch this differs from the pinned
  download hash -- the pin vouches for what was fetched, the page shows what is
  installed), pool and proxy configuration.
- **Windows 11 availability** for AMD64 and ARM64, with the reason and
  retry time for each remembered failure.
- **The last resolver run** with its arguments, exit code, duration and
  both output streams. Fido can report a refusal on standard output.
  Diagnostics omit temporary signed URLs and credentials.
- **Recent per-image refresh errors**, newest first: the strings behind any
  `failed` badge on the pool page.

Reads are open. The one action, **Resolver test**, is
gated (same Lab token / bearer as the pool actions): it runs the vendored Fido
once with the exact parameters a resolve uses, mints a URL and downloads
nothing, and displays the diagnostic capture. Each run spends a Microsoft session
(their servers rate-ban chatty addresses), so it is a diagnosis button, not a
health check to poll. Its outcome feeds the family state in both directions: a
successful test clears the remembered failure for the tested architecture.

`GET /api/v1/diagnostics` serves the same report as JSON;
`POST /api/v1/diagnostics/fido-test?arch=amd64|arm64` is the test route
(gated), and both land in the audit log like every other action.

<a id="4268e4cb-000e"></a>

## Unlocking the actions

**Usually there is nothing to unlock.** Open the Download pool from the *Yuruna
hosts* dashboard -- the *Extension hosts* table, `Download agent` -- and it
arrives already unlocked. That link goes through the aggregator's `/go/stash`
redirect, which hands the page a short-lived control proof in the URL fragment
(never sent to a server, never in an access log); the page exchanges it for a
session on arrival.

The prompt below is what you see when there is no proof to spend: the page was
opened by typing its address, or bookmarked, or the proof expired while the tab
sat open.

The board's **Unlock actions** prompt takes the same 6-character **Lab token**
the Yuruna hosts dashboard shows on its own tile. Type the code from the tile
into the board, and that browser holds an unlocked session for a week.
There is nothing to provision, nothing to look up in a vault, and nothing to
remember between rebuilds.

**The code rotates about once a minute.** The dashboard's tile trails a rotation
by up to about three quarters of a minute (a Prometheus scrape plus a panel
refresh), so the aggregator accepts the current code *and* its two predecessors.
A code you have just read stays redeemable for at least one full rotation; one
that leaked out of the lab stops working on its own within roughly three.

**The daemon does not validate the code itself.** It forwards what you typed to
the aggregator's `POST /api/v1/lab-token` exchange, which owns the codes and
their rotation, and believes only a definite answer. Two consequences:

- An **unreachable or unconfigured aggregator means the board cannot be
  unlocked** -- the answer is `503 {"reason":"lab-token-unavailable"}`, which is
  deliberately a different answer from "wrong code". The gate fails closed.
  Automation is unaffected:
  `Authorization: Bearer <internal-auth-key>` still works, and is the way to drive
  the agent when the aggregator is down.
- With **neither** an aggregator to ask nor a token configured, the mutating
  routes answer `503 {"ok":false,"reason":"auth-unconfigured"}` -- never an
  ungated write.

A rejected code answers `401`, and eight rejections from one address inside ten
minutes answer `429` without troubling the aggregator -- so a typo loop cannot
burn through the lab's shared attempt budget. Every attempt, accepted or not, is recorded in the audit log.

**The code is public on the LAN by design.** The aggregator publishes it to the
dashboard's Prometheus and the dashboard paints it on a tile, so anyone who can
reach the dashboard can read it. That is the point: the gate stops a stray click on a
Delete button, it is not a secret. Its value is the rotation -- unlike a stored
passcode, a code that walks out of the lab expires by itself.

<a id="4268e4cb-000f"></a>

## Discovery, ports, and the Extension hosts row

The daemon listens on `0.0.0.0:80` in the guest, plain HTTP on the trusted LAN,
the same posture as the stash and pool control services.

The host advertises the agent two independent ways, and either alone paints the
dashboard row:

- **The marker.** `runtime/download-agent-service.json` --
  `{active, area, vmName, hostPlatform, startedAtUtc, downloadAgentBaseUrl}` --
  written by the start script and folded into `host.registration.json`, which the
  aggregator already polls. `active` carries the **readiness verdict**, not "the
  script ran": a bring-up that never saw `:80` publishes `active:false` rather
  than deep-linking operators to a dead UI.
- **The beacon.** The daemon posts to the aggregator's `/announce` at boot, every
  two minutes by default, and once more as a goodbye on shutdown.

<a id="4268e4cb-0010"></a>

### UTM Shared NAT and port 8082

A standalone UTM service start defaults to Shared NAT on Wi-Fi. In that mode
the start script forwards **host `:8082` to guest `:80`** and writes the marker's
`downloadAgentBaseUrl` as `http://<mac-lan-ip>:8082/`. With a bridged
bundle, the marker carries the VM's own LAN address. For the macOS lab's
Bridged default and the Shared NAT option, see the [Syzygy network mode instructions](lab-operator.md#b4-start-the-stash-service).

The port is fixed, not picked at runtime: `:80` is the caching proxy's
CA-cert endpoint, `:2222` is the stash service, and `:8091` is the pool control service.
Asking for a port already forwarded would attach to that forwarder and publish
the wrong service at the advertised URL.

The beacon cannot cover this case -- the aggregator derives the announcing
address from the request's source IP, which NAT rewrites to the Mac's address
*without* the port that reaches the guest. That is why the published endpoint
comes from the marker. A Shared NAT Mac is a **reduced-value placement**: prefer
a bridged host for the agent.

<a id="4268e4cb-0011"></a>

### Pinning an endpoint by hand

`YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE=<address>` pins the endpoint for a
host, ahead of any discovery -- the escape hatch for a lab whose agent lives
somewhere discovery cannot see.

<a id="4268e4cb-0012"></a>

## Configuration

Five keys under `downloadAgentService` in `config/current/test.config.yml`; the reference
table is in
[test-config.md](test-config.md#42b11c32-0006).

```yaml
downloadAgentService:
  autoSeed: true              # pre-download stable families for reported host platforms
  enabled: true               # declared master switch
  freshnessSeconds: 86400     # 24 h
  prefetchLeadSeconds: 7200   # act 2 h before expiry
  scanIntervalSeconds: 900    # walk the pool every 15 min
```

The live values are read at **VM-create time** and baked onto the daemon's flag
line in the guest seed, so a change takes effect on the next stop/start of the
agent VM, not on the next cycle. The same defaults are compiled into the daemon,
so a bare daemon and one with no config block behave identically.

Enrollment records the lab's images mode on pool workers. Workers need no
manual image storage settings. Discovery uses the aggregator, with the
environment pin above as the manual override.

<a id="4268e4cb-0013"></a>

## The agent's vault user

The agent VM's login is `download-agent-service-admin`, declared in
`config/template/users.yml.template`. Bootstrap copies that
template only when the runtime `users.yml` is absent, so an
**already-bootstrapped host running strict mode** would otherwise fail
`Test-RunnerConfig`'s user scan the first time it sees the smoke sequence. The
authentication area merges template-declared service-VM entries into an existing
runtime `users.yml`, so there is no manual migration step, and strict mode ships
default-off, so only opt-in hosts are affected.

The merge is additive only. A host carried over from an older build keeps a
`download-agent-service-passcode` entry in its runtime `users.yml`, and possibly
a value under that key in `vault.yml`. Neither grants access
to anything -- no daemon compares against them and no seed carries them -- so
leaving them is harmless. Delete both by hand if you would rather the vault
held only live credentials.

<a id="4268e4cb-0014"></a>

## Troubleshooting

| Symptom | Likely cause | What to do |
|---|---|---|
| Start script times out waiting on `:80` | First boot is still installing the toolchain and building the daemon | Re-run to re-check, or raise `YURUNA_DOWNLOAD_AGENT_SERVICE_READY_TIMEOUT_SECONDS`. The printed `cloud-init status` says whether it is still running |
| Start script prints a `go build` or `apt` error | Package or source problem in the guest | The log tail names the line; fix and rebuild with Stop then Start |
| Daemon serves, UI reports images unavailable | Image storage did not mount in the guest | Verify the configured images path and account from the Syzygy host. Run `Start-Syzygy.ps1` to review the binding. |
| Catalog is still loading or showing an older timestamp | Reading image metadata is slow | Compare the Images parent directory and account under **Storage** on the [lab dashboard](caching.md#42f6b05f-0044). Check `agent.imagesAvailable` on `/api/v1/status`. If it is true and the delay keeps growing, check SMB latency from the agent VM. |
| "the daemon IS serving in-guest but this host cannot connect" | The address is not reachable from here | A stale DHCP lease (compare the guest console's own `eth0` line), a guest firewall dropping `:80`, or a bridged-mode address being probed on a Shared NAT host. Waiting cannot help -- the daemon is already up |
| No Extension hosts row | The Syzygy service is not serving `host.registration.json`, or the marker says `active:false` | Run `operate/service/Start-SyzygyService.ps1` and check `runtime/download-agent-service.json`. The beacon alone still paints a row, minus the status baseUrl link |
| Row appears but the deep-link is dead from other machines | Shared NAT Mac whose `:8082` forward did not install | Re-run the start script once the VM has an address; prefer a bridged host for the agent |
| Unlock says `503 lab-token-unavailable` | The daemon could not reach the aggregator to check the code, so it refused rather than guessing | Check the cache VM and the aggregator (`journalctl -u pool-aggregator-service`). Until it answers, drive the agent with the `Authorization: Bearer <internal-auth-key>` API routes |
| Unlock refuses a code you just read | The code rotated more than about three minutes ago, or the tile is stale | Re-read the tile and retry. If the tile itself reads "Collector down", fix the pool aggregator first |
| UI actions return `503 auth-unconfigured` | The VM was built with no aggregator URL and no internal authentication key, so neither gate exists | Enroll the host with `operate/lab/Register-LabHost.ps1` so it stores the internal authentication key, then rebuild the agent VM so the seed carries the aggregator URL |
| A NAS image stays pending | Another Syzygy holds its download reservation | Wait for the verified result or the eligibility time for a second attempt. Examine abandoned reservations when an interrupted agent cannot record closure. |
| An entry is stale and refuses to refresh | The origin is unreachable directly | The pool keeps serving the previous verified generation. Nothing to do but restore origin reachability; the next scan retries |
| `guest.windows.11` stays unavailable | The agent lacks PowerShell or Fido, or the resolver failed. | Check **Diagnostics** for the interpreter, script, affected architecture and retry time. A manual ISO can still be adopted. |
| `Fido failed: exit status 3 (Error: Sentinel marked this request as rejected.)` | Microsoft refused the session. | Use the publisher link and manual folder on the affected row. Wait for the agent to adopt the ISO. Another request during the cooldown spends a session and can trigger another refusal. |
| Host refuses an image because the architecture does not match | The agent serves media for a different architecture | Check the agent's resolver and the architecture on the catalog entry. Retry through the agent after correcting the selection. |
| Completed images are filling the share | NAS generations are retained until manual deletion | In local mode use Prune or Delete. For shared NAS images, stop all writers before manual cleanup. |

The manual smoke test for the daemon build itself is
`framework/runner/sequences/workload.guest.ubuntu.server.26.download-agent-service.yml`. It
is standalone and deliberately **not** listed in any project's `test.runner.yml`:
run it by hand to verify the daemon compiles and starts on a vanilla guest.

<a id="4268e4cb-0015"></a>

## See also

- [pool-admin.md](pool-admin.md#4207d71a-0016) -- the service in the
  context of the rest of the pool tooling.
- [pool-storage.md](pool-storage.md) -- the pool share itself: paths,
  credentials, and the on-share layout.
- [caching.md](caching.md) -- the Squid caching proxy the agent's byte
  downloads ride through, and its offline-mode behavior.
- [network.md](network.md) -- the Shared NAT host-port allocation table.
- [test-config.md](test-config.md#42b11c32-0006) --
  the config-key reference.
- [guest-image-setup.md](guest-image-setup.md) -- how hosts obtain guest images.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
