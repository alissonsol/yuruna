<a id="pool-aggregator-service"></a>

# Pool aggregator

The read-only multi-host **pool view** for the Yuruna test harness -- the
MVP of the pool harness (see [docs/opportunities.md](../../../docs/opportunities.md)).

## What it does

A small stdlib-only Go daemon that runs on the **cache VM** (the
pool services host). It needs **no host list** -- it auto-discovers pool members.
Every `-interval` (default 30s) it:

1. **Discovers candidate IPs from the Squid access log**
   (`/var/log/squid/yuruna_access.log`) -- every host that pulls
   packages/images through the proxy appears there. Reads only the recent tail
   (last ~35 min, just over a 30-min DHCP lease), plus the last-known IP of each
   host already in the view (so an idle host stays live).
2. **Probes** each candidate IP's host service (`http://<ip>:8080/runtime/status.json`)
   and keeps the ones that answer with a `hostID`. Non-runners (guests, other
   clients) don't serve it and are dropped. Every host is also
   asked `control/runner-status` -- `status.json` is a record of what *ran*, so it
   reads identically an hour after the runner went away, and only that route can
   tell a live cycle from a green cell nobody is refreshing. A host whose
   **step-pause** flag is armed gets one more, `runtime/current-action.json`, for
   the single bit that says whether the runner has reached the step boundary yet
   (see the pause statuses below); an unarmed host -- nearly all of them, nearly
   always -- costs nothing extra.
3. **Identifies on the stable `hostID`** (the persistent `runtime/host.uuid`), not the
   IP. This makes the pool **DHCP-resilient**: a host that changes IP -- even one
   cycling through many IPs over short leases -- reappears at the new address and
   still resolves to the **same** `hostID` (one member, not two); and there is
   **no DNS dependency** -- everything keys off log IPs + `hostID`.
4. On a **cycle-status transition**, pushes one line to **Loki**
   (`/loki/api/v1/push` on `127.0.0.1:3100`) with labels `{pool,hostID,cycleStartTimeUtc,src=cycle}`
   and the proxy-side **ingest clock** as the timestamp (defends against host
   clock skew); the line carries the host's current `baseUrl` for drill-down.
4b. **Tails per-step events:** for each reachable host it fetches the
   current cycle's NDJSON event log
   (`<baseUrl>/<cycleFolderUrl>cycle.events.ndjson`) and ships new lines to Loki
   under `{pool,hostID,src=event}` -- `cycle_start`/`step_end`/`step_failure`/typed
   sub-events, so the dashboard can answer *which step failed*, not just which
   host. A per-host byte cursor forwards only new lines (resets per cycle); each
   entry uses the **event's own timestamp**, so a restart that re-ships the
   in-flight cycle is idempotent (Loki drops exact duplicates). A line without
   one (`step.start`/`step.end` from an older runner) takes the timestamp of the
   line before it in the file, or the cycle's start, never the ingest clock: in a
   catch-up the ingest clock would move the stream past the hour Loki accepts
   behind its newest entry, and Loki would refuse the cycle's older lines.
4c. **Records what it observes itself** in the host's event stream, under
   `{pool,hostID,src=event,emitter=pool-aggregator-service}`: `runner_lost` once
   per runner found lost mid-cycle (with the runner's exit report and an
   `episodeKey`; a pool aggregator restart repeats it once for a runner still lost),
   `host_unreachable` once per stretch a host it reached goes 5 minutes without
   answering (with the last probe's error), and `host_dropped` when the host TTL
   removes a host (again after each pool aggregator restart that restores a host still
   silent). See
   [Events the pool aggregator observes](../../../docs/pool-aggregator-implementation-notes.md#42c29d04-0025).
5. Bumps **Prometheus** counters (`yuruna_pool_cycles_{pass,fail}_total` by
   `hostID`) once per terminal cycle, and on every scrape exposes per-host
   series that drive the dashboard table/timeline: `yuruna_pool_host_info`
   (labels: hostPlatform, version, commit, commitUrl, projectCommitUrl, baseUrl,
   cycleStartTimeUtc, cycleFolderUrl, derived status --
   keyed on `hostID`, **no** hostname; `version` is the host's framework
   `VERSION`, fetched per poll from `<baseUrl>/yuruna-repo/VERSION`; `commit` is
   the current cycle's short SHAs (framework, project) from `status.json`'s
   `gitCommits`, with `commitUrl`/`projectCommitUrl` the per-repo
   `.../commit/<sha>` deep-links the table's Commit column resolves; `control` is
   the remote-control verdict of point 5e),
   `yuruna_pool_host_status` (numeric 0-10:
   unreachable/running/pass/fail/idle/paused/pausing-cycle/pausing-step/stopped/preflight-failed/lost),
   and `yuruna_pool_host_last_seen_seconds`.
   Served at `/metrics`. The whole pool telemetry is **hostname-free** (see below).
5b. **Discovers extension hosts (registration-driven).** Each poll it reads every
   pool host's `host.registration.json` (already fetched for poolID/gating) and, for
   each `area` in that record's **`activeExtensions`** -- the runtime list of
   extension services the host is ACTIVELY running (e.g. `stash-service` when it
   hosts a stash VM; the host writes it via `Start-StashVM` ->
   `runtime/stash-service.json` -> `Write-HostRegistrationRecord`, which also refreshes
   it on bring-up so the host appears WITHOUT waiting for a cycle) -- exposes
   `yuruna_pool_host_extension{hostID,area,address,baseUrl,target}` (+`_last_seen_seconds`).
   This keys on the SAME `hostID` namespace as the pool table, so a host that both runs
   cycles and hosts a stash service shows one Host ID in both. It needs **no ystash-nas
   mount and no configuration service** on the aggregator's host -- a host self-reports the
   service it runs and the aggregator already polls its registration. Drives the
   dashboard's **Extension hosts** table (`stash-service` -> "Stash service").
   `target` records the service UI the host advertised through
   **`extensionTargets`**, such as the stash VM's base URL from `Get-VMIP`.
   The Extension cell and Host ID menu use the hidden `goPath` field, which
   supplies `/go/stash?host=<hostID>&area=<area>` with the original area slug.
   Grafana data links interpolate the displayed cell value, such as "Stash
   service". The redirect resolves the current target and includes a short-lived
   control proof when the aggregator holds the internal authentication key.
   `baseUrl` carries the host status URL when available. Open host status from
   **Pool hosts**. An extension-only host can appear without a status page.
   The Extension hosts Host ID menu offers the full ID and the extension link.
   `hostIdDashed` rides beside `hostID` for the first of those: the column shows the
   id's first 8 characters, and a Grafana data link interpolates a field's DISPLAYED
   value, so the full one cannot be recovered from the cell being shown. The
   `extensionTargets` map is also exposed in `/api/v1/pool-status` for the stash UI's
   `hostID -> stashBaseUrl` lookup, and `/go/stash` resolves it for IP-free consumers.
5c. **Accepts extension self-announces (`POST /announce`).** The registration path
   above goes silent whenever the owning host's host service is down -- routinely,
   after a host reboot -- while the service VM auto-restarts and keeps serving. So the
   service announces ITSELF: the stash service POSTs `{hostID, area, targetPort}` at
   startup, every beacon period (default 2 min), and `active:false` at shutdown. The advertised URL is derived from the announce's SOURCE
   address (an announcer can only advertise itself -- the same trust squid-log
   discovery extends to any LAN client), and the row's `baseUrl` fills from the host
   view when the host is known. Because the URL comes from the source address,
   re-announcing is also the only way a service that has RENUMBERED reports where
   it went -- which is why the period is set from `extensions.HealthGrace` (point
   5c-ii) rather than from the TTL: a beacon slower than that grace would leave
   the pool holding neither the old address nor the new one.
   Entries reap after `-announce-ttl` (default 45m), on a
   goodbye, or when the owning host retracts its marker -- NOT when the address
   stops answering the pool's own probe, which suppresses instead (point
   5c-ii); every accepted announce is pushed to Loki (`{pool,hostID,src=announce}`)
   so a pool aggregator restart restores live rows instantly instead of waiting a period.
   Open-by-design write route (no bearer): telemetry-only,
   tightly validated, bounded, self-identity-bound; `-announce-ttl 0` disables it.
5c-ii. **Confirms every advertised address before publishing it.** No address
   reaches a consumer until THIS aggregator has reached it at `<target>/healthz` --
   the same gate the host-side preflight and the guest workloads apply, asked
   from where the consumers sit. A host can only see its own machine: a service
   VM that came up on a hypervisor-private network (the macOS shared vmnet, a
   Hyper-V Default Switch, libvirt's `virbr0`) answers its host and nobody else,
   so the host confirms it in good faith, registers it, and every other member
   then spends a whole cycle's timeout budget on an address it cannot route to.
   Addresses that are wrong on their face (loopback, link-local, multicast,
   anything that is not an `http(s)` URL) are refused without a probe -- an
   announce naming one is rejected outright (`400`).
   Each poll re-confirms every advertised address (bounded, concurrent). A
   confirmed address that goes quiet is carried for **5 minutes**
   (`extensions.HealthGrace`) so a service restart or a DHCP renewal does not empty
   the panel, and is then *suppressed* -- for BOTH sources, and without removing
   the entry. A registration-sourced address is re-asserted by its owning host on
   every poll, so removing it would achieve nothing; an announce-sourced one
   belongs to a service that has most likely renumbered and will re-announce from
   its new address within a beacon period, and removing it in that gap would
   leave the area with no record at all -- so the pool would report *no stash in
   this pool* instead of *the stash is advertised at X and X does not answer*, and
   only the second is something an operator can act on. Removal is left to the
   announce TTL, a goodbye, or the owning host retracting its marker
   (`Stop-StashVM` clears it).
   A suppressed entry keeps its place in `/api/v1/extension-hosts`'s `services`
   list with `suppressed`, `suppressedTarget` and `suppressReason`, and exports
   `yuruna_pool_extension_unreachable{hostID,area,target,reason}`, but is kept
   OUT of `yuruna_pool_host_extension` -- the **Extension hosts** panel lists
   services a member can use, and one the pool refuses to resolve is not one.
   A newly announced address is confirmed by the announce handler itself, so a
   service that just came up is resolvable at once rather than at the next poll.
   The grace and the probe path are **code constants**, not flags: where a lab's
   services answer is not an operator preference, and a per-pool override would
   let one host's misconfiguration be configured away instead of fixed.
5c-i. **Which source wins.** Both sources merge in ONE place
   (`extensions.Candidates`), read by the `/metrics` rows, `/api/v1/extension-hosts`,
   pool-status `stashBaseUrl`, and `/go/stash` alike -- a precedence rule written out
   four times is how a correction lands in one of them and not the others. The order
   puts **usability first** -- an address this aggregator has reached beats one it
   has not, whoever named it, because ranking evidence is how to choose between two
   addresses that could both work, not a reason to prefer a better-sourced one that
   demonstrably does not. Among usable candidates the order is by strength of
   evidence, not by who sent it:
   **live announce** (the target came off the source address of a request this process
   received -- first-hand proof the service answers there) -> **registration** (a value
   the owning host computed and wrote to a file; correct when nobody announces, but it
   lags: the runner writes `host.registration.json` *before* it refreshes the stash
   marker, because the refresh needs `Get-VMIP`, so `extensionTargets` always carries
   the previous refresh's value and a service VM rebuilt onto a new DHCP address is
   advertised at its predecessor's for a whole cycle) -> **rehydrated announce**
   (restored from Loki after a pool aggregator restart: a real observation, but a historical
   one, so the host's current word outranks it until a live beacon re-binds it).
   When two sources name different addresses the loser rides on
   `yuruna_pool_extension_target_disagreement{hostID,area,target,superseded}` and in the
   `supersededTarget` field of `/api/v1/extension-hosts` -- normally absent; present means
   a host's registration has fallen behind its own service.
5d. **Answers "where is area X served?" (`GET /api/v1/extension-hosts`).** The
   registration + announce records above are also the pool's answer to a host that
   NEEDS a service it does not run. Such a host cannot find the stash service (or
   pool control service) on its own: the service lives on another host, often another
   subnet, at an address DHCP is free to change, and nothing in the consuming
   host's config knows where it is -- so the alternative is a hard-coded literal
   that is correct only until the service moves, and then a cycle spends its whole
   timeout budget on a machine that no longer exists. Since the aggregator runs
   inside the cache VM, knowing the **proxy** address -- which every host
   already needs, to reach the cache at all -- becomes enough to locate everything
   else the pool offers. Conversely a host with no caching proxy has no aggregator
   to ask, and no pool: there is nothing to look up, and the lookup says so.

   `?area=<slug>` returns one area (`404` when the pool knows no live host for it,
   so a caller can tell "not there" from "here it is"); no query returns every
   area under `areas`, plus a `services` array carrying EVERY `(hostID, area)` the
   pool knows -- including the ones it refuses (point 5c-ii). One area has one
   answer, so a second host advertising the same area at an address nobody can
   reach would otherwise be invisible until a cycle needed it; `services` is what
   `Test-RunnerConfig.ps1` reads to report it before a cycle starts instead of after it
   fails. Each entry carries `host` (the bare address callers compose probes and
   scp targets from), `target` (the advertised base URL, blank when suppressed),
   `hostID`, `source` (`registration` | `announce`), `lastSeenUnixMs`, and the
   health fields `healthy` / `lastOkUnixMs` / `lastError` / `suppressed` /
   `suppressedTarget` / `suppressReason`. The ordering is point 5c-i's: usable
   first, then live announce over registration over rehydrated announce, then
   freshest, then lowest hostID -- deterministic, so a consumer that re-asks is not
   walked between equally valid hosts. A TTL-expired announce is skipped at read
   time rather than trusted until the next poll reaps it. Read-only and unauthenticated, the same
   posture as `/api/v1/pool-status`: it discloses service coordinates to a caller
   already on the LAN those services listen on, and every consumer proves the
   address independently (the stash preflight demands `/healthz`) before using it.
   Host-side reader: `Get-PoolExtensionHost -Area stash-service` in
   [`default.psm1`](default.psm1) -- the pool half on its own. Client code calls
   the framework entry point instead,
   `Get-ExtensionHostAddress -ExtensionArea stash-service`
   ([`Test.Extension.psm1`](../../modules/Test.Extension.psm1)), which returns
   this answer in a list alongside the addresses the host can see without a pool.
   See [Extensions API -- finding a service this host does not
   run](../../../docs/extensions-api.md#finding-a-service-this-host-does-not-run).

   The Syzygy host -- the machine that builds the lab's service VMs -- registers those
   VMs the same way, but it is not a pool host and runs no host service. Each poll
   re-reads `-syzygy-host-env` (the cache VM's `/etc/yuruna/host.env`), and when
   `YURUNA_SYZYGY_SERVICE_IP` (with `YURUNA_SYZYGY_SERVICE_PORT`, default `8081`)
   names an address, asks `GET /syzygy.json` there. The answer counts only when
   `service` is `yuruna-syzygy-service` and `hostID` is 32 lowercase hex equal to
   `YURUNA_HOST_ID` when that key is set; the Syzygy's
   `/runtime/host.registration.json` is then read like a host's, and its areas join
   the merge above as `registration` entries under the Syzygy's `hostID`. When the
   configured address does not answer as that machine and `YURUNA_HOST_ID` is set,
   the poll asks its host-discovery candidates on the same port, with the host
   probes' concurrency bound and timeout, and reports a match at its discovered
   `baseUrl` beside the host.env `configuredBaseUrl`; the guest-side locator then
   rewrites host.env. Without `YURUNA_HOST_ID` no candidate is asked. The
   Syzygy itself stays out of `pool-status`, the host series of `/metrics`, the
   scrape document and the pool gate, unless it also runs the test runner: its host
   service then makes it a pool host like any other. The service VMs it builds are
   machines of their own, so they keep their `yuruna_pool_host_extension` rows under
   its `hostID`, each at the VM's own `address`. `GET /api/v1/syzygy` reports it, and
   `/api/v1/extension-hosts` resolves the services it builds. The optional
   `nas` object in `/api/v1/syzygy` carries only the parent directories and
   account names for the [Storage section](../../../docs/caching.md#42f6b05f-0044).
   An unanswered poll clears these values immediately.
5e. **Reports which hosts it can actually drive.** Each poll it also reads every
   reachable host's `GET /control/control-status` (open, read-only) and classifies
   the answer into `yuruna_pool_host_info`'s **`control`** label -- the dashboard's
   **Control** column, which is also the host link. `ready` ("remote") means the
   host holds the SAME internal authentication key this proxy mints proofs from, so its
   control buttons will work; `none`/`mismatch`/`skew` ("onsite") mean they will
   403 because the host holds no token, holds a different one (enrolled against a
   proxy since rebuilt), or has a clock skewed far enough to expire a fresh proof;
   `unknown` means the host never answered -- a framework build older than that
   route does not serve it, and guessing "onsite" there would read as a false
   negative on every host during a rollout. The comparison is on a non-secret
   **tag** (`HMAC-SHA256(token,"yuruna-control|tag|v1")`) that names the token
   without disclosing it, compared **inside this process**: only the state name is
   ever exported, because `/metrics` is unauthenticated. A host that answers
   replaces its verdict (including the 404 of an older build, so a stale `ready`
   cannot persist); a host that does not answer keeps the last one, since the row
   already reports it unreachable. See
   [control-routes.md](../../../docs/control-routes.md#get-controlcontrol-status).
5f. **Reports whether each host can take a remote repair.** The same
   `control-status` answer carries a small `repair` object (protocol,
   availability, ceiling rung, reason, whether the host holds a remote verifier
   key, and its request state). The aggregator clamps every field to its
   vocabulary and publishes it as the `repair` object of each
   `/api/v1/pool-status` host, next to the unchanged `control` string, stamped
   with `observedUnixMs` and `ageSeconds`. Unlike `control`, the reading is
   **never carried forward**: a host whose control-status fails to read (a
   transport error, an error status, or an answer over the 4096-byte cap, which
   is refused rather than truncated) reads `unavailable` with reason
   `control_status_unreadable`; an answering host without the field reads
   `not_advertised`; an unreachable host reads `host_unreachable`; and an
   `available` reading older than `max(2 min, 3 x -interval)` reads
   `observation_expired`. The last detail is kept for display only. `/metrics`
   exports one bounded gauge,
   `yuruna_pool_host_repair_available{pool,hostID,hostIdDashed,state}` (1 or 0;
   `state` is one of `idle`, `active`, `recovery_pending`, `unknown`), and
   `yuruna_pool_host_info` gains no label. This service never mints, stores or
   forwards a repair proof and has no repair route or MCP tool: remote repair
   is authorized only by pool control service's credential-gated per-host route. See
   [pool-admin.md](../../../docs/pool-admin.md#remote-host-repair).
6. **Survives its own restart:** on startup it rehydrates the cycle counters (and
   the seen/counted dedup state) from Loki -- the durable transition record --
   over the trailing `-rehydrate-window`. The counter resumes at its prior value
   rather than resetting to zero, so from Prometheus's view there is no reset:
   both the table's raw Pass/Fail and the 24h `increase()` tile stay correct
   across a pool aggregator restart, with no dashboard change. Before it reads, it waits
   (up to two minutes) for Loki's `/ready`, since a Loki started beside it answers
   503 while its ingester warms up and an early read comes back empty, and it
   delivers the lines an earlier run left in its outbox (see *Loki delivery*). If
   Loki is still unreachable the pool aggregator starts empty and rebuilds as cycles
   complete.
   It also **re-seeds its (volatile) host view** from Loki -- each host's last-known
   IP, taken from the cycle-transition feed and from an on-discovery **presence**
   beacon (`{pool,hostID,src=presence}`, pushed whenever a host is first discovered
   or changes IP) -- so a host discovered before the restart is re-probed on the
   first poll instead of vanishing. This closes the discovery-liveness gap for a
   host that is up + reachable but pulling nothing through the proxy right now (a
   paused runner, or a **stash-only** host that runs no cycles and so emits no
   transition line): without it, such a host drops off the Extension-hosts panel
   until it next routes through the proxy.
7. **Correlates incidents.** A host that fails `-incident-fails` cycles within
   `-incident-window` (default 3 in 2h) opens an **incident** -- a fail-burst, not
   a one-off fail. Exposed as `yuruna_pool_incidents_active` /
   `yuruna_pool_host_incident` / `yuruna_pool_host_recent_fail_count` (Prometheus)
   and pushed to Loki as `incident_open` / `incident_resolved` lifecycle lines
   (`{pool,hostID,src=incident}`, with `failCount` / `peakFails` / `durationSeconds`).
   Each line also carries the incident's failure-class breakdown:
   `classHistogram` counts the classes in the fail window and `dominantClass`
   names the most frequent one (lexical tiebreak, `unknown` when the cycles
   carried no classified failure). The open line has the counts at open; the
   resolve line has the counts at the incident's peak, like `peakFails`.
   Hysteresis (open at >=N, resolve at 0) keeps a still-failing host in one
   incident. The resolve is **time-based**: an incident closes when its last
   fail ages out of the window, not on evidence of recovery. A host that goes
   dark or whose runner stops after a burst reads as resolved once the window
   empties, and a host that recovered keeps its incident open until its last
   fail ages out. On restart the fail window rehydrates from the cycle feed,
   and any **open** incident is restored from the `src=incident` feed with its
   **original** `incidentId` + `startedAt`, so the eventual `incident_resolved`
   pairs with its `incident_open` and reports the true duration. Known gaps:
   forgetting a host (`/api/v1/forget-host`) or handing its identity over
   (`/api/v1/handover-host`) drops its open incident without writing an
   `incident_resolved` line, and a lifecycle line Loki refuses outright (a 4xx
   other than a timeout or rate limit) is dropped from the outbox, so the feed can
   hold an open line with no close.
8. **Correlates cross-host (pool-wide) incidents.** When `-cross-host-fails`
   distinct hosts each fail within `-cross-host-window` (default 3 hosts in 15m)
   **with the same failure class**, it opens a **pool-wide** incident -- a
   systemic signal (shared cause: proxy, network, a bad commit hitting one class
   everywhere) rather than unrelated single-host failures that merely coincide in
   time. The class with the most distinct failing hosts opens the incident and
   is pinned to it: the incident resolves when fewer than `-cross-host-fails`
   minus one hosts (at least one) still show a fail of that class in the window,
   and a different class reaching the threshold opens a new incident with a new
   id rather than taking the old one over. Exposed as
   `yuruna_pool_wide_incident` / `yuruna_pool_wide_incident_hosts` (Prometheus)
   and `pool_incident_open` / `pool_incident_resolved` lines
   (`{pool,src=incident,scope=pool}`, with `class`, `affectedHostCount` /
   `affectedHosts` at open and `peakHosts` / `durationSeconds` at resolve);
   restored from the incident feed on restart like per-host.
9. **Serves the lab token exchange.** Every `-lab-token-rotate`
   (default 60s) it mints a 6-character **lab token** (lowercase
   a-z0-9) and exposes it as `yuruna_pool_lab_token{pool,token}` -- an info
   gauge carrying the current code -- which drives the dashboard's **Lab token**
   stat tile. A host redeems the displayed code at `POST /api/v1/lab-token`
   (via `test/lab/Register-LabHost.ps1`) and receives the **internal authentication key**,
   the bearer that gates `/ingest` and the other token-gated pool routes; a
   displayed code stays redeemable for about three rotations, so the tile never
   shows a code that is already dead. The reply is **sealed under the redeemed
   code** (AES-256-GCM, PBKDF2-HMAC-SHA256 key over code + fresh salt): that is
   what authenticates this aggregator to a host that cannot verify its TLS leaf
   -- the leaf is signed by the proxy's own CA, which an enrolling host has no
   reason to trust yet -- and it keeps the key off the wire in the clear
   on a proxy running plain HTTP. The exchange is per-address throttled (IPv6
   grouped by /64) and every attempt is audited (aggregator log + Loki, label
   `src="lab-token"`; the code itself is never logged) and counted in
   `yuruna_pool_lab_token_exchanges_total{pool,outcome}`. `-lab-token-rotate 0`
   disables the tile and the exchange; the tile shows `off` when the aggregator
   holds no token.

The pool view is rendered by **Grafana** (`grafana-yuruna-hosts-dashboard.json`, uid
`yuruna-pool`) over Prometheus + Loki: a six-tile summary row (**Lab token** -
**Hosts total** - **Success%** - **Failed cycles** - **Total cycles** -
**Addresses/day**), where **Total cycles** counts terminal cycles lab-wide,
including hosts no longer in the live table, and **Success%** is
`100 * Pass / (Pass + Fail)` over that same Loki transition log, to two
decimals -- `n/a` when the range holds no terminal cycle, so an idle pool
cannot read as healthy, and **Addresses/day** is the distinct client addresses
the whole lab drew through the proxy in 24h
(`yuruna_pool_lab_distinct_addresses_24h`) -- the figure that predicts DHCP-pool
exhaustion, which no per-host number substitutes for.
(`yuruna_pool_hosts_reachable` and `yuruna_pool_host_status` are exported for
alerting but have no tiles of their own.) The **Lab token** tile carries TWO signals in one place:
normally the six-character lab token (point 9) on blue, but red **Collector
down** -- linked to [the fix](#troubleshooting-collector-down) --
whenever `yuruna_pool_collector_up` is absent from the scrape. The pool aggregator
exports that gauge as a constant `1`, so its disappearance *is* the outage, and
`absent()` turns that into the tile's second query; exactly one of the two ever
returns a series, so the tile always shows one value. Folding them together
costs nothing (a pool aggregator that cannot report cannot mint a token either) and
buys the summary row a tile that says something on a healthy pool.
`yuruna_pool_collector_up` is still exported for alerting. Then the **Extension
hosts** table, a **per-host table** (control -
type - framework version - last cycle - status - last seen - pass/fail, with
deep-links to each host's own status page and cycle folder), a **host x time state-timeline**, and a collapsed **drill-down**
row (incidents - **failures by class & severity** - recent step failures - host
restarts and runner faults - full cycle event stream - status transitions) over Loki. **Every** panel identifies
each host by its opaque **Host ID** (the stable `hostID`, shown as its first 8
characters and revealed in full, GUID-formatted, from the cell's own menu)
and its `hostPlatform`, **not** its hostname, so the whole pool view stays safe to
expose unauthenticated; the hostname stays on each host's own
(to-be-authenticated) status page. Host deep-links point at each host's **own host
service**; cycle-results links prefer committed copies in pool storage.

The timeline shows **host state**, including failures before a cycle exists.
`config_gate_failed` is **preflight failed** (yellow, status code 9); failed
cycles and other runner faults remain red (code 3). Preflight failures never
increment the completed-cycle failure count. Existing stored code-3 samples
keep their original color; the distinction applies to newly collected samples.

**Open results or diagnostics** resolves a failed attempt from the host's
`runtime/runner-attempts/index.json`, including after recovery. The interval
runs from the failed preflight's completion until the next completed successful
preflight; a retry still running does not hide the prior failure. The index
retains the latest 20 attempts. If an old yellow block's evidence has expired
or cannot be read, its link opens the host's runner-attempt history instead of
the preceding cycle. Explicit `/go/cycle` links retain their cycle-only meaning.
Older failures that a later attempt passed after are listed separately in the
index's `olderFailures`, without the passes that followed them. Link resolution
reads them only for a block older than every attempt among the latest 20, and at
most 30 of them, as the status page shows. The latest one that finished by the
clicked time answers unless a cycle began after it: a cycle opens only once an
attempt has passed, so the block then belongs to that cycle. A red runner-fault
or yellow preflight block therefore opens its own record. A block in a later
cycle opens that cycle when red and the runner-attempt history when yellow, as
does a block older than every retained failure. When no source can place the
clicked cycle, the older failure's record opens.

**Loki delivery.** Cycle transitions, event lines (polled and pushed to
`/ingest`), incident and pool-alert lifecycle lines, presence beacons and the
lab-token audit go through an **outbox**: each line is written and synced to
`-loki-outbox-dir` before the pool aggregator counts it as sent, and one worker sends
the lines to Loki in order, each only after Loki has accepted the one before,
retrying with a backoff from one second to a minute while Loki is away. A cycle
transition is recorded as seen, and an event file's read position moves on,
only once the line is held, so a line that could not be held is built and sent
again by the next poll. The outbox is bounded by a count of queued pushes and
by their total size: see the constants `DefaultMaxItems` and `DefaultMaxBytes`
in `internal/loki/outbox.go`. Past either limit new lines are refused (logged
once) and `/ingest` answers `503` with the code `aggregator.ingest_queue_full`. A line the outbox could not write to its
folder is answered `503` with `aggregator.ingest_not_recorded` instead, so the
pusher can tell a fault on the pool aggregator from backpressure. The
`yuruna_pool_loki_outbox_pending` gauge shows how many pushes wait; one push
carries one or more lines. An announce is still pushed directly, because its
reply states whether Loki took it. With no usable directory the outbox works in
memory, capped by `defaultMemoryMaxBytes` in the same file, which bridges a
Loki outage but not a restart of the pool aggregator.

**Canary ring.** For a pool whose `pools.yml` carries a
`canaryRing` block, the members it names as canaries track the framework tip
and every other member installs the newest revision with enough valid canary
passes. This service keeps the facts that decision needs: for each host, the full
framework revision every completed cycle in its `status.json` history ran
(`selectedSha` of the framework entry in `gitCommits`) and whether the cycle
passed without skipping a planned guest. `/api/v1/framework-ring` answers for
the canary list and pass count the asking host reads from its own copy of
`pools.yml`, so a ring change needs nothing propagated here. A revision is
ordered by the start of the first canary cycle that ran it, failures do not
subtract, and a retired host ID counts for the host that replaced it. The facts
are kept in `-framework-ring-state-file`, because hosts re-report only their
recent history; at most 256 revisions and 64 cycles per host and revision are
kept.

**Read-only by design:** killing this daemon leaves every runner testing
unaffected (graceful degradation).

## Files

- `main.go`, `handover.go`, and `mcp.go` -- the pool aggregator's flags, settings and wiring, the durable host-identity ledger, and the MCP routes. `canary_ring.go` keeps the canary ring's facts and answers `/api/v1/framework-ring`. `internal/localization/` and `internal/catalog/` supply the compiled UI and API messages. Stdlib plus the shared extension SDK (a static binary, no Go toolchain at
  runtime), cross-platform (no host-specific syscalls; builds + vets on the
  Windows harness toolchain identically to the Linux target).
- `backfill.go`, `backfill_index.go`, `backfill_loki.go`, `backfill_prom.go`,
  `backfill_record.go`, `backfill_source.go`, and `backfill_state.go` -- the history
  backfill, the same binary's second mode (`pool-aggregator-service backfill`; see
  *History backfill* below). It builds its Loki lines with the pool aggregator's own
  builders, so the two cannot drift apart.
- `internal/poll/` -- the poll: discovery from the squid log and the pool view,
  the host probes, the merge of their answers into the view under its lock, and
  the event tail that forwards each host's cycle events.
- `internal/feed/` -- the Loki lines the pool aggregator writes: cycle transitions,
  presence and announce beacons, forwarded events and the incident lifecycle,
  and the sender that queues the best-effort ones through the outbox.
- `internal/rehydrate/` -- the startup restore from Loki: cycle counters, open
  incidents and alert latches, last-known host addresses and live announces.
- `internal/routes/` -- the HTTP route handlers: pool status, extension hosts,
  statistics, incidents and health, metrics, the dashboard deep links and the
  archive, ingest, the announces, forget-host and the lab-token exchange.
- `internal/extensions/` -- the extension merge: the registration and announce
  sources, this aggregator's reachability verdict on each advertised address,
  and the one resolution every consumer reads.
- `internal/localization/` -- the catalog renderers behind the localized errors
  and log lines, and the `-language` and `-allow-pseudo-locale` flags.
- `internal/loki/` -- the Loki client: the push call, the query endpoints, the
  readiness wait and the outbox (*Loki delivery* above).
- `internal/hostpoll/` -- the host-facing half of the poll: the bounded reads of
  each host's host service and the wire types they decode.
- `internal/incident/` -- the incident rules: host incidents, pool-wide
  same-class incidents and the pool health gate. It keeps no state; the pool
  view owns the records and calls the rules under its one lock.
- `internal/poolstate/` -- the pool view and the one lock that guards it: the
  host records, the cycle counters, incidents, announces, the lab connection
  codes, the address counts, the identity aliases and the canary ring's facts.
  Code reaches the view only inside `State.Do`. Methods own host-map membership,
  cycle counters, incidents, announces, lab tokens, address counts, aliases and
  ring facts, preserving their invariants. The poll (`internal/poll/`) still
  updates individual host-record fields, and the extension merge
  (`internal/extensions/`) the extension-health logging latch, while holding
  the view's lock.
- `internal/metrics/` -- the Prometheus exposition: one text body rendered from
  the pool view under its lock, with the pool aggregator's settings and the resolved
  extension services handed in. `internal/routes/` keeps the route and its
  loopback gate.
- `internal/httpserve/` -- the HTTP transport: the listener that serves plain
  HTTP and TLS on one port, and the shared request and response helpers. The
  route handlers live in `internal/routes/`.
- `go.mod` -- module + Go version. Zero external dependencies.
- `pool-aggregator-service.service` -- systemd unit (`User=proxy`, hardened,
  `ReadOnlyPaths=/var/log/squid` to read the access log; `:9400`; `ExecStart`
  carries `-auth-token-file /etc/yuruna/internal-auth.key -host-ttl 24h
  -lab-token-rotate 60s -handover-state-file /var/lib/pool-aggregator-service/handovers.json`).
- `pool-history-backfill.service` -- systemd unit for the history backfill (`User=proxy`,
  hardened like the pool aggregator's, `StateDirectory=pool-history-backfill`, lowest CPU and
  I/O priority, `GOMAXPROCS=1`, `MemoryMax=512M`, and a CPU quota.
  The cloud-init drop-in `cpu-quota.conf` sets ten percentage points per
  vCPU minus one point, giving `CPUQuota=39%` on a 4-vCPU VM).
- `pool-aggregator-service.config.yml` / `pool-aggregator-service.contract.yml` -- the Yuruna
  extension area scaffolding (mirrors `caching-proxy-parser-service`).
- `default.psm1` -- `Get-PoolAggregatorManifest` (metadata; nothing runs on the
  harness host).
- `grafana-yuruna-hosts-dashboard.json` -- the `yuruna-pool` dashboard. **Canonical,
  lintable copy.** It is NOT fetched at boot; an identical copy ships inline via
  `write_files` in `host/vmconfig/caching-proxy-service.base.user-data` so the dashboard
  deploys even when the pool aggregator build fails or its source has not yet reached
  public `yuruna`. Edit this file, then sync the inline copy.
  The timeline links "Open results or diagnostics for this host at this time"
  and "Open status page", and the Pool hosts table's **Control** cell, use `${aggregator}`, a hidden
  constant holding the proxy's aggregator base URL. The **Open status page**
  links use `/go/host`, which supplies the short-lived control proof the host's
  Pause/Continue buttons require. The timeline uses `/go/host-event` to open
  results or diagnostics. **A Host ID cell opens a menu, never a single destination.** Its
  first entry is that row's full id, GUID-formatted -- text to read and copy, pointing
  at `#` so it navigates nowhere; the second is the row's own action, which is why a
  click always opens the menu rather than following one link. In **Pool hosts** that
  action is the same `/go/host` hop the **Control** cell takes, and Control remains
  the cell that says whether control is on offer (point 5e); in **Extension hosts**
  it is the extension UI, because a host may run an extension service without running
  cycles and then has no status page for `/go/host` to resolve at all. The full
  menu ID and Pool hosts status link use the hidden `hostIdDashed` column.
  Grafana data links interpolate a field's displayed
  value, and that cell displays 8 characters. Both copies carry the literal `AGGREGATOR_BASE_PLACEHOLDER`,
  which cloud-init substitutes at boot with `http://<proxy-ip>:9400`. This avoids
  a browser certificate warning on redirects. When its TLS certificate and key are
  available, the aggregator also serves HTTPS on `:9400` for the ingest
  forwarder, `Register-LabHost.ps1`, and Prometheus.

  The `gridPos.h` of the three **per-host** panels (host x time timeline, Pool
  hosts, Extension hosts) is only a default before the pool aggregator starts on this fixed grid.
  The cache VM runs `yuruna-fit-pool-dashboard.py` every five minutes through
  `yuruna-fit-pool-dashboard.timer`. It uses the Pool inventory for Pool hosts,
  historical host counts for the timeline, and extension rows for Extension
  hosts. It rewrites the provisioned dashboard in place. The summary tiles
  across the top -- **Lab token**
  (id `18`) included -- are a fixed 4 units tall and the re-stack starts below
  them. Changing the panel **ids** (`7`, `6`, `17`) or adding a fourth per-host
  panel means updating that script.

  Timeline rows retain each host's history across pool changes. At each time
  step the query selects the most recently sampled series for that host before
  dropping pool and scrape labels. A stale failure in the old pool cannot
  override a newer running state, and the fitter counts distinct historical
  host IDs rather than historical label sets.

## Flags

`-squid-log` (default `/var/log/squid/yuruna_access.log`) - `-host-service-port`
(default `8080`) - `-syzygy-host-env` (default `/etc/yuruna/host.env`, re-read
every poll; empty disables the Syzygy read) - `-loki` - `-pool` (default `default`) - `-interval`
(default `30s`) - `-listen` (default `:9400`) - `-rehydrate-window` (default
`168h`; `0` disables -- see above) - `-incident-fails` (default `3`) -
`-incident-window` (default `2h`) - `-cross-host-fails` (default `3`) -
`-cross-host-window` (default `15m`) - `-host-ttl` (default `24h`) - `-announce-ttl` (default `45m`; `0`
disables `POST /announce`) - `-auth-token-file` (file holding the shared
internal authentication key that bearer-gates `/ingest` + `/api/v1/forget-host` + `/api/v1/handover-host` + `/api/v1/host-history`; the unit
points it at `/etc/yuruna/internal-auth.key`) - `-lab-token-rotate` (default
`60s`; `0` disables the lab token tile and the `/api/v1/lab-token` exchange) -
`-pool-archive-root` (empty; the `hosts/` directory in pool storage on this
machine -- empty leaves the `/archive` route unregistered) -
`-handover-state-file` (empty disables handover; the provisioned unit stores
the ledger in its systemd `StateDirectory`) -
`-host-metrics-port` (default `9182`; the port each Windows host's metrics
exporter listens on, as published in `/api/v1/prometheus-targets`) - `-tls-cert` /
`-tls-key` (PEM paths for HTTPS alongside HTTP on the same port, with
HTTP alone if either file is missing or empty) - `-backfill-state-dir` (default
`/var/lib/pool-history-backfill`; where `/go/cycle` reads the history backfill's
cycle indexes; empty skips them) - `-loki-outbox-dir` (default
`/var/lib/pool-aggregator-service/loki-outbox`, in the unit's `StateDirectory`;
empty keeps queued Loki lines in memory only, at most 64 MiB) -
`-framework-ring-state-file`
(default `/var/lib/pool-aggregator-service/framework-ring.json`, in the unit's
`StateDirectory`; empty keeps the canary ring's facts in memory only).

### History backfill

`pool-aggregator-service backfill` restores the history a rebuilt proxy lost, for the
hosts in the pool now: every 15 minutes (every minute while history is left) it reads
`/api/v1/pool-status`, lists each host's cycle folders -- `log/`, the rotated
`log/history.<date>/` buckets, and committed copies in pool storage -- and writes
what Loki and Prometheus lack, exactly as the pool aggregator would have: the cycle's
transition lines, its event lines when it started within the last 167 hours, the
per-host incidents that were over before the pool aggregator first saw the host, and
`yuruna_pool_host_status` samples where the series has none, through Prometheus
remote write. Cycles are written newest first, so the dashboard refills
backwards from the rebuild. Times are UTC throughout. The operator view is in
[pool-dashboard.md](../../../docs/pool-dashboard.md) (*History after a rebuild*).

It keeps one state file per host in `<state-dir>/hosts/` (what it wrote, what it gave up
on, which history buckets it already read, when it last listed the host) and one cycle
index per host in `<state-dir>/index/` (every folder the host holds and the outcome the
backfill wrote for it). It remembers what it wrote rather than asking Loki again, because
Loki answers for a line stamped days in the past only once it has filed it away; the
timeline and the incident replay are built from the index for the same reason.

Completed verdicts retained in the pool aggregator's `status.history` also restore known
timeline intervals when cycle files cannot be read. These summaries supply neither
event lines nor cycle counts, and do not extend a final verdict beyond its known
finish. Existing live samples and the more detailed Loki/index outcomes take
precedence. Recent summary coverage is checked each sweep even while the full
derived-history refresh is cached.

A host's log listing is the one expensive request: the host service is a single
PowerShell listener, and a guest waits behind whatever it is serving. So a host is
listed once and then at most hourly; the passes between work from the folders the index
recorded and from pool storage. If the proxy can read that host's archive directory,
it requests `/log/?localOnly=true` to avoid making the host enumerate the same archive
over the network. Otherwise it retains the merged listing so archives reachable only
through the host remain discoverable. A listing request slower than 10 seconds, or one that
timed out, sets `listingDeferredUntil` in the host's state file, and for the next 24 hours
the host is sent no request at all while its pool-share copies and retained timeline
summaries are still restored. A
listing that fails does not end the host's pass either. Both are logged with the time the
host is asked again.

Flags, all with working defaults: `-aggregator` (`http://127.0.0.1:9400`) - `-loki` -
`-prometheus` (`http://127.0.0.1:9090`) - `-state-dir`
(`/var/lib/pool-history-backfill`) - `-archive-root` (empty; the unit passes
`/mnt/ypool-nas/hosts`) - `-horizon` (`2160h`) - `-event-horizon` (`167h`; Loki keeps
events 168h) - `-sweep-interval` (`15m`) - `-start-delay` (`3m`, so the pool aggregator has
found the hosts after a boot) - `-host-interval` (`2s` between requests to one host,
doubled after a slow answer) - `-host-concurrency` (`4`) - `-cycles-per-minute`
(`120`) - `-incident-fails` / `-incident-window` (the pool aggregator's `3` / `2h`) -
`-sample-step` (`2m`; must be shorter than the 5-minute lookback) - `-settle` (`30m`;
a cycle that ended more recently is the pool aggregator's) - `-once` (one sweep, then exit).

## Endpoints (`:9400`)

Cloud-init issues the proxy-CA leaf at `/etc/squid/ssl_cert/pool-aggregator-service.crt`.
With a valid certificate and key, port 9400 accepts both HTTP and HTTPS.
If either path fails the file check (stat, regular file, nonempty), only
HTTP starts. If both files pass that check but the pair cannot be loaded,
startup fails.

| Path | Method | Auth | Purpose |
|---|---|---|---|
| `/healthz` | GET | none | `ok` liveness |
| `/metrics` | GET | none | Prometheus text (`yuruna_pool_*`) -- scraped by the local Prometheus |
| `/api/v1/pool-status` | GET | none | JSON snapshot of every discovered host's last poll |
| `/api/v1/prometheus-targets` | GET | none | the pool's Windows, Ubuntu, and macOS hosts as a Prometheus HTTP service-discovery document -- `[{"targets":["<ip>:<port>"],"labels":{"pool","hostID","hostIdDashed","hostPlatform"}}]` -- so the local Prometheus scrapes each host's machine-metrics exporter without holding a single host address of its own. Only hosts this service currently REACHES are listed, and only types that run the exporter: a host that is switched off leaves the scrape pool within one refresh instead of failing in it for as long as it stays off. Windows uses `-host-metrics-port`; Ubuntu and macOS serve native memory metrics at `/metrics` on their confirmed status endpoint, including an announced custom port. Open, like `pool-status` -- it re-shapes addresses that endpoint already serves, and the labels match the ones `/metrics` exports so the two join on `hostID` |
| `/api/v1/extension-hosts[?area=<slug>]` | GET | none | where the pool currently sees each extension area served. With `?area=` one entry (`area`, `host`, `target`, `hostID`, `source`, `lastSeenUnixMs`, plus the health fields) and **404** when no live host serves it; without it every area (`areas`) plus every known registration (`services`), including the ones the pool refuses. Only addresses the aggregator has itself reached are answered (point 5c-ii); usable first, then live announce over registration over rehydrated announce, then freshest, then lowest hostID; a TTL-expired announce is skipped at read time. The lookup a host uses to find the stash / pool control service knowing only the caching-proxy-service address |
| `/api/v1/syzygy` | GET | none | The last Syzygy poll (point 5d) returns `{"configured","reachable","hostID","hostPlatform","version","baseUrl","configuredBaseUrl","lastSeenUtc","lastError","activeExtensions","extensionTargets"}` and optionally `nas`. Always `200`. The `configured` field is `false` when `-syzygy-host-env` names no usable address, and `lastError` says why the last read failed. Its identity and registration are kept through unanswered polls until `-host-ttl` passes. |
| `/go/cycle?host=<hostID>&t=<epochMs>` | GET | none | explicit cycle link -> 302 to that cycle's results. **Archive-first**: once the cycle is committed in pool storage the redirect goes to this service's own `/archive/...` copy, which answers from local disk and keeps working when the host is off or reimaged; otherwise it goes to the host, resolving its **current** IP from the live view (so the link survives a host IP change). The cycle covering `t` is resolved from the history backfill's cycle index, else the archive listing, else the host's `/log/` listing -- which follows the rotated `history.<date>/` buckets newest first -- else the Loki transition feed (current cycle in-memory short-circuits all four); degrades to the host's status root when the folder can't be resolved |
| `/go/host-event?host=<hostID>&t=<epochMs>&status=<code>` | GET | none | dashboard host-state click -> retained runner-attempt diagnostics for a preflight/runner fault, otherwise the existing cycle resolver. Yellow status 9 always falls back to the host's runner-attempt history when diagnostics are unavailable; it never opens a previous cycle. The observed numeric status comes from the clicked sample |
| `/archive/<hostID>/cycles/<cycle>/...` | GET, HEAD | none | archived cycle results served straight from pool storage (`-pool-archive-root`, the proxy's existing `/mnt/ypool-nas/hosts` mount). Read-only, Range-capable, with directory listings for folder URLs. The path shape IS the authorization: 32-hex hostID, the literal `cycles`, and a bare cycle identity (no `.incomplete` / `.aborted` suffix -- on-share leaves are always the stripped identity) are validated before any file system call, and `os.Root` contains the rest in the kernel. The root is re-opened **per request**, because the proxy's CIFS mount is `nofail` and arrives asynchronously after boot. Absent flag => route not registered; mount away => 404 and `yuruna_pool_archive_available 0` |
| `/go/host?host=<hostID>` | GET | none | dashboard status link -> 302 to that host's status-page **root**. Same `host` uuid -> **current** IP resolution as `/go/cycle` (survives a host IP change), but always lands on the status page rather than a cycle folder -- the IP-free state-timeline rows can't carry the IP, so the link resolves it here |
| `/go/stash?host=<hostID>&area=<area>` | GET | none | 302 to that host's extension-service UI (default `area=stash-service`, the stash VM). The dashboard's **Extension hosts** links and other Host ID consumers use this route. It prefers the live service announcement and falls back to the host's `extensionTargets` registration (see 5c-i). When the aggregator holds the internal authentication key, the redirect adds a short-lived control proof in the URL fragment. Unknown host or target returns 404 |
| `/api/v1/lab-token` | POST | none (per-IP throttled) | lab-token exchange: body `{"labToken":"<6 chars>"}` -> `200 {"ok":true,"v":1,"salt":...,"nonce":...,"ciphertext":...,"tag":...}` -- redeems the dashboard's **Lab token** code for the internal authentication key, sealed under that code so only the redeemer can open it (called by `test/lab/Register-LabHost.ps1`). `400` malformed, `403` unknown/expired code, `429` per-IP throttle, `503` disabled (`-lab-token-rotate 0`). Every attempt audited (aggregator log + Loki, `src="lab-token"`) |
| `/ingest` | POST | Bearer | runner-side push of NDJSON events (supplements pull); the bearer is the internal authentication key (`-auth-token-file`). `503` when the proxy holds no key -- a failure state, since the proxy build mints one |
| `/api/v1/forget-host?hostID=<42-hex>` | POST | Bearer | operator eviction: drop one hostID from the in-memory view NOW (all per-host maps -> gone from the next `/metrics` scrape) instead of waiting out the configured host TTL (`-host-ttl`). Same token as `/ingest`; 503 when no token, 400 on a malformed id. JSON `{forgotten, hostID, wasPresent}`. A still-reachable host is re-discovered on the next poll -- stop/drain it first. Called by `test/pool/Remove-PoolHost.ps1` |
| `/api/v1/handover-host` | POST | Bearer | body `{oldHostId,newHostId}`. Requires an unreachable old ID and reachable new ID at the same host-service address. Persists the alias before removing the old live row; repeated requests for the same pair succeed. Fails if the ledger cannot be written, and refuses conflicting pairs. The old ID remains available in archived cycle paths and Loki records |
| `/api/v1/framework-ring?canary=<id>,<id>&passes=<n>` | GET | none | the canary ring's answer for that canary list (at most 64 42-prefixed host IDs; repeatable) and pass count (1 to 1000): `qualifyingRevision` (the newest framework revision with at least `passes` valid canary passes, `""` when none), `qualifyingPasses`, and the 20 newest `revisions` the canaries ran with their `firstSeenUtc`, `passes` and `failures`. `400` on a malformed query. Open, like `pool-status`: host IDs and commits are already public there. Read by a ring follower's framework update (`test/modules/Test.CanaryRing.psm1`) |
| `/api/v1/host-aliases?hostID=<42-hex>` | GET | none | current canonical host ID and all historical IDs attached to it. The live host also carries `previousHostIds` in `/api/v1/pool-status` |
| `/api/v1/host-history?hostID=<42-hex>&range=30d` | GET | Bearer | merged cycle, event, and incident lines for the current and retired IDs. `range` accepts `1h`, `24h`, `7d`, or `30d`; at most 1,000 newest lines are returned with their original host IDs and a `truncated` flag. Raw log bodies require the internal authentication key. The pool control service exposes the same history to unlocked operators at `/api/hosts/history` |
| `/announce` | POST | none (self-identity-bound) | extension-presence beacon (stash service et al., point 5c): the advertised URL derives from / must match the sender's address, so an announcer can only advertise itself, and must be an address the pool could route to (`400` for loopback/link-local/multicast/non-URL); the handler confirms a newly announced address against `/healthz` before it is resolvable (point 5c-ii). Telemetry-only, bounded, disabled (503) when `-announce-ttl` is `0` |
| `/api/v1/pool-stats` | GET | none | per-**host** terminal-cycle counts over a preset window -- the numbers behind the pool control service page's cards. Per-host rather than per-pool because pool membership lives in the configuration store this service never reads; the control service does the join. Read-only and open, like `pool-status` |
| `/api/v1/host-announce` | POST | none (self-identity-bound) | host-presence beacon, the host-level counterpart to `/announce`. Same open, self-identity-bound posture, but the confirm is an identity check against the announced address's own `status.json` rather than a `/healthz` probe. Self-gates on `-announce-ttl` (503 when `0`) |
| `/api/v1/host-address?hostID=<hostID>` | GET | none | one host's current base URL, for the guest-side resolver. The read-only, proof-free counterpart to `/go/host`: it answers with the address instead of redirecting to it, so a guest can resolve a host without following a 302 or carrying a control proof. Documented in [network.md](../../../docs/network.md) |
| `/api/v1/control-proof` | POST | none | verifier, not a mint: "was this proof made from the pool's internal authentication key, and is it still live?" -- asked by an extension service that holds no key of its own and so cannot check the proof the `/go/stash` redirect handed its UI. 503 when the proxy holds no key. Documented in [control-routes.md](../../../docs/control-routes.md) |
| `/go/cycle-share?host=<hostID>&t=<epochMs>` | GET | none | the `/go/cycle` click resolved the same way, but landing on the host's **share** page for that cycle -- one archive of the whole results folder, ready for the operator's mail client. Open, like the redirects around it. Documented in [control-routes.md](../../../docs/control-routes.md) |

## Deploy + verify

Built + installed on the cache VM's first boot by that VM's cloud-init
(`host/vmconfig/caching-proxy-service.base.user-data`). The build fetches the source
from the **local working tree** served by the deploying host's Syzygy service
(`http://<host>:<port>/yuruna-repo/test/extension/pool-aggregator-service/`). It
reads the Syzygy service address and port from `/etc/yuruna/host.env` as seeded
by `New-GuestVM.ps1` and probes `/livecheck`. An unreachable service triggers a GitHub
raw fetch for the provisioning checkout's repository and commit. The build
checks the fetched source against the seed's digests, compiles it with `go build`,
installs the binary and unit, and starts it with `systemctl enable --now`. A build
failure leaves the VM running.

`Start-CacheVM.ps1` starts the Syzygy service before creating the
VM. A reachable service supplies local source without a mirror wait. If required source files cannot be fetched or fail digest
verification, the pool aggregator build is skipped and the reason is logged in
`/var/log/cloud-init-output.log`.

The **dashboard does not share this dependency** -- it deploys inline via
`write_files` regardless of the build, so the *Yuruna hosts dashboard* is present
from first boot (showing "No data" until the pool aggregator comes up).

Discovery is automatic after installation. A rebuilt proxy normally supports
both protocols on `:9400`. The following examples use `https` with `-k`.
The proxy CA that signed the leaf is available for pinning at
`http://<proxy>/yuruna-pool-ca.crt`.

```
systemctl status pool-aggregator-service
systemctl status pool-history-backfill             # the history backfill, same binary
journalctl -u pool-history-backfill -n 20          # one line per sweep
curl -sk https://localhost:9400/healthz            # -> ok
curl -sk https://localhost:9400/api/v1/pool-status | jq   # discovered hosts (after some proxy traffic)
curl -sk https://localhost:9400/api/v1/extension-hosts | jq              # every area the pool can locate
curl -sk 'https://localhost:9400/api/v1/extension-hosts?area=stash-service' | jq   # one area; 404 when nobody serves it
curl -sk https://localhost:9400/metrics            # -> yuruna_pool_* lines
# Prometheus target pool-aggregator-service UP; Loki has {pool,hostID,cycleStartTimeUtc} streams;
# Grafana 'Yuruna hosts dashboard' renders the 24h cross-host view.
```

<a id="when-the-lab-token-tile-reads-collector-down"></a>

### Troubleshooting “Collector down”

The dashboard's first summary tile turns red and reads **Collector down** when
Prometheus has no `yuruna_pool_collector_up` sample. The pool aggregator exports that
gauge as a constant `1`, and Prometheus stales a target's series on the first
failed scrape, so the tile means one thing: *this proxy's
`pool-aggregator-service` is not answering.* Nothing on the pool is broken by
it -- the pool aggregator is read-only, so every runner keeps testing (the same
graceful degradation as killing the daemon on purpose) -- but no Lab token can
be minted, no host can enroll, and every other panel on the board is frozen at
its last scrape.

Fix it on the cache VM (`ssh caching-proxy-service-admin@<proxy-ip>`, or
`ssh -p 8022 caching-proxy-service-admin@<host-lan-ip>` from off-host):

```
systemctl status pool-aggregator-service
journalctl -u pool-aggregator-service -n 50 --no-pager
systemctl restart pool-aggregator-service          # if it is simply stopped
curl -sk https://localhost:9400/metrics | grep yuruna_pool_collector_up   # -> 1
```

Three causes account for nearly all of it:

- **Crash loop on an unknown flag.** A flag added to `ExecStart` that this
  binary does not know makes it exit immediately, and `Restart=on-failure`
  turns that into a loop (`journalctl` shows the same `flag provided but not
  defined` line repeating). Check the flag against the binary
  (`pool-aggregator-service -h`) before adding it, and re-provision the proxy
  when the binary predates the flag.
- **The binary was never installed.** The cloud-init build is deliberately
  soft-fail: if the deploying host's host service was unreachable at boot and
  the GitHub fallback had no source, the dashboard still deployed but the
  pool aggregator did not. `ls /usr/local/bin/pool-aggregator-service` and
  `grep pool-aggregator /var/log/cloud-init-output.log` say so; the fix is a
  proxy rebuild from a host whose host service is running.
- **The service is up but the scrape is not.** Check the
  `pool-aggregator-service` target in Prometheus
  (`curl -s 'http://127.0.0.1:9090/api/v1/targets' | grep -A3 pool-aggregator`).
  The job scrapes `https://localhost:9400` with `insecure_skip_verify`.
  A rotated leaf can still work. Check the port and whether a missing or
  empty certificate or key left the service running on HTTP alone.

The tile clears itself: the token returns on the next 15s scrape plus the
dashboard's 30s refresh, with no Grafana or dashboard action.

## MVP limits

- **Initial** discovery is **proxy-traffic-driven** or uses a host's
  `/api/v1/host-announce` beacon (registration-driven discovery is planned). Once discovered, though, a host is remembered -- re-probed at its
  last-known IP while idle (`hostTtl`) and re-seeded from Loki's presence beacon
  across a pool aggregator restart -- so an idle / stash-only host stays on the dashboard
  without fresh proxy traffic. The **Extension hosts** row additionally has a
  discovery-independent path: the service VM's own `/announce` beacon (point 5c)
  keeps that row (and `/go/stash`) alive even when the owning host is neither
  probeable nor generating proxy traffic.
- Per-step NDJSON events are tailed into Loki for the
  step-failure / event-stream drill-down, surfaced as Loki logs panels.
- Incident correlation covers **per-host** (N-failures-in-M-minutes) and
  **cross-host / pool-wide** (K hosts failing with the same class within a
  short window); per-host incident lines carry the failure-class breakdown
  and pool-wide ones the class their hosts share (points 7 and 8). Incidents resolve when their fails age out of the window,
  not on evidence of recovery, and a forgotten or handed-over host leaves its
  open incident without a resolve line. A pool aggregator restart re-derives fail
  windows + restores open incidents (per-host and pool-wide) from Loki's
  retained feeds; fails older than that retention aren't reconstructed.
- Only the **current** cycle's events are tailed, so a cycle that completes and
  rolls to a new folder between 30s polls can drop its trailing events. A failed
  cycle lingers in the runner's failure-pause, so its `step_failure` is reliably
  captured; a fast passing rollover may lose the final `step_end` lines (the
  cycle's pass/fail outcome is still captured via the status.json transition).
- Assumes each host's host service is on `:8080` (`-host-service-port`); a host on a
  remapped port isn't probed correctly until the registration record carries the
  real port (planned).
- TLS on `:9400` (proxy-CA leaf) + a bearer-gated `POST /ingest` push
  route that SUPPLEMENTS pull (closing the trailing-event gap; Loki dedups the overlap).
  The bearer is the internal authentication key, minted and stored in the building
  host's vault at proxy build when none exists -- so push is enabled once the
  proxy is built and hosts enroll (`test/lab/Register-LabHost.ps1` redeems the
  dashboard's Lab token code). `/metrics`, `/healthz`, `/api/v1/pool-status`
  stay open + unauthenticated for the
  hostname-free dashboard + the local Prometheus scrape. Still trusted-LAN posture
  (the runner's `/metrics` read uses encryption-without-pinning; the token-bearing push
  pins the proxy CA).
- **Service-data durability:** the pool aggregator itself is stateless -- it rehydrates
  counters + open incidents from Loki on restart (point 6) -- and the underlying
  Loki / Prometheus / Grafana stores on the proxy are archived to the NAS by
  networkStorage.pool* **service replication** (an hourly guest-side `ypool-nas-replicate.timer`),
  so a reimaged proxy can be restored. Squid + zot caches are excluded. See
  [docs/pool-storage.md](../../../docs/pool-storage.md) (Service replication +
  restore procedure). Where no replica exists, the **history backfill** rebuilds the
  last 90 days from the hosts themselves (see *History backfill* under Flags).
- The pool telemetry is **hostname-free**: hosts are identified by `hostID`
  everywhere. The `hostname` label is dropped from every metric; the transition (`src=cycle`) and
  incident (`src=incident`) Loki lines carry no hostname (cross-host incidents
  report affected hosts by `hostID`); and each forwarded NDJSON event
  (`src=event`) is run through `feed.RedactEventLine`, which strips the `hostname` field
  and the hostname-bearing `cycleFolder`. The metric/JSON struct field carrying
  the hostname is `json:"-"` (never parsed or serialized), so the unauthenticated
  `/api/v1/pool-status` snapshot is hostname-free too. The host's own (separately
  authenticated) status page keeps the full detail. **Legacy folders:**
  `cycleFolderUrl` is still present in the table's Last-cycle deep-link URL and
  in the `/api/v1/pool-status` JSON snapshot -- never as rendered dashboard text.
  New cycle-folder names use the opaque `hostID`; retained legacy names can
  still embed a hostname. Removing hostnames from those legacy URLs needs a
  host-side cycle-folder rename (or dropping the per-cycle deep-link), out of the
  pool aggregator's control.
- The table is mixed-datasource: `host_info` + last-seen (Prometheus, deep-link
  URLs as hidden columns) joined by `hostID` via `merge` + `organize` with the
  Pass/Fail counts, which come from **Loki** `count_over_time(...[$__range])` over
  the transition log -- exact, range-scoped, and reaching back to Loki retention
  (a Prometheus counter window can't, and `metric - offset` collapses to 0 once
  the range exceeds Prometheus's scrape history). A per-host `... or (count(all
  terminal cycles) * 0)` zero-baseline keeps the columns present (showing 0) when
  a range has no fails. The "Failed cycles" tile is the same Loki count summed.
  The state-timeline keys on `host_status` (Prometheus). Verify rendering on a
  live Grafana when iterating the JSON.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.14

Back to [Yuruna](../../../README.md)
