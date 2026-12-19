<a id="42f6b05f-0001"></a>

# Caching

Three layers that compose: keeping `YurunaCacheContent` unset
lets the cache VM serve cached copies of install scripts.

1. **[`YurunaCacheContent`](#the-yurunacachecontent-cache-buster)** --
   env var controlling cache-busting of `irm`/`wget`/`curl` one-liners.
2. **[Cache VM](#42f6b05f-0003)** -- optional VM that caches
   HTTP/HTTPS for test VMs. First install populates; subsequent installs
   pull from LAN.
3. **[Git mirror](#git-mirror)** -- the same VM checks GitHub refs and serves
   immutable framework and project commits over LAN HTTP.

<a id="42f6b05f-0002"></a>

## The `YurunaCacheContent` cache-buster

Every Yuruna one-liner appends `?nocache=<value>` when `YurunaCacheContent`
is set. Unset -> cacheable URL (intermediate proxies can serve stored
copies). Set to any unique string (typically a datetime) -> fresh fetch.

Exception: the bootstrap installers in
[install/README.md](../install/README.md) cache-bust unconditionally via
`?nocache=$(Get-Date -Format yyyyMMddHHmmss)` (PowerShell) or
`?nocache=$(date +%Y%m%d%H%M%S)` (bash). The bootstrap is one-shot per
fresh host, and a stale cached installer is the worst kind of stale --
the operator can't tell, and re-running from the README is the
documented recovery path. `YurunaCacheContent` is ignored there.

```
# Windows PowerShell -- current session:
$env:YurunaCacheContent = (Get-Date -Format yyyyMMddHHmmss)
# Persist for the user (open a new shell):
setx YurunaCacheContent (Get-Date -Format yyyyMMddHHmmss)
# Clear:
Remove-Item Env:YurunaCacheContent        # current session
setx YurunaCacheContent ""                # persisted
```

```
# macOS / Linux -- current session:
export YurunaCacheContent="$(date +%Y%m%d%H%M%S)"
# Persist: add the line to ~/.zshrc or ~/.bash_profile.
unset YurunaCacheContent                  # clear
```

Read by: guest README `irm ... | iex` one-liners,
[`framework/automation/fetch-and-execute.sh`](../framework/automation/fetch-and-execute.sh),
and `wget`/`curl` calls in each `framework/guest/<name>/` install script.
`fetch-and-execute.sh` also honors an explicit `EXEC_QUERY_PARAMS`
override (used verbatim, takes precedence).

The variable is read by whichever shell expands the URL -- it is **not**
auto-pushed into guests. Set it again inside the guest to cache-bust
guest install scripts.

---

<a id="42f6b05f-0003"></a>

<a id="squid-cache-vm"></a>

## Cache VM

Optional local HTTP/HTTPS caching proxy packaged as a standalone VM.
Works identically on Windows Hyper-V, macOS UTM, and Ubuntu KVM/libvirt.

<a id="42f6b05f-0004"></a>

### What it does

Ubuntu Server VM (8 GB RAM with 3 GB `cache_mem`, 12 GB / 7 GB on a Syzygy
host; host-derived vCPUs, 512 GB disk with a 384 GB `cache_dir`) on `:3128`,
transparently caching every
cacheable response (`.deb` packages, ISO metadata, firmware blobs,
anything fetched over plain HTTP). This is a *dedicated* VM -- the
memory budget is sized around Squid's hot-object LRU plus the zot OCI
registry; the full breakdown is in
[Cache VM sizing](#cache-vm-sizing).

<a id="42f6b05f-0005"></a>

### Why Squid over apt-cacher-ng

- **Caches more.** apt-cacher-ng recognized only apt-shaped URLs, so
  subiquity's in-install `apt-get install linux-firmware` bypassed it
  and kept hitting `security.ubuntu.com`'s 429 rate limit.
- **Tunnels HTTPS by default** (`:3128` CONNECT) and **caches HTTPS**
  via an SSL-bump listener on `:3129` (see [HTTPS caching](#https-caching)).
  apt-cacher-ng refused CONNECT.

Rate-limiting bites macOS faster: Apple Virtualization's Shared NAT
egresses every UTM VM through the host's single public IP.

<a id="42f6b05f-0006"></a>

## Setup

<a id="42f6b05f-0007"></a>

### Windows Hyper-V

From an elevated PowerShell (one-time):

```
cd $HOME\git\yuruna\framework\host\windows.hyper-v\guest.caching-proxy-service
pwsh .\Initialize-GuestImage.ps1
pwsh .\New-GuestVM.ps1
```

- [Initialize-GuestImage.ps1](../framework/host/windows.hyper-v/guest.caching-proxy-service/Initialize-GuestImage.ps1)
  downloads Ubuntu Server Resolute for the host's own architecture (amd64 or
  arm64 -- Hyper-V has no cross-architecture emulation, so the host's
  architecture is the guest's), converts qcow2->VHDX via `qemu-img`, keeps the
  image's native capacity (`New-GuestVM.ps1` grows the VM's own copy to 512 GB).
- [New-GuestVM.ps1](../framework/host/windows.hyper-v/guest.caching-proxy-service/New-GuestVM.ps1)
  creates Gen 2 VM `yuruna-caching-proxy-service` on the Yuruna-External vSwitch
  (falling back to the Default Switch when no LAN-routable NIC is
  available), attaches a cloud-init seed ISO that installs and configures
  squid, and waits until port 3128 responds. Prints the proxy URL on ready.

<a id="42f6b05f-0008"></a>

### macOS UTM

```
cd ~/git/yuruna/framework/host/macos.utm/guest.caching-proxy-service
pwsh ./Initialize-GuestImage.ps1
pwsh ./New-GuestVM.ps1
```

- [Initialize-GuestImage.ps1](../framework/host/macos.utm/guest.caching-proxy-service/Initialize-GuestImage.ps1)
  downloads arm64 qcow2, keeps it qcow2 (a raw disk trips the macOS
  F_PUNCHHOLE sparse-clone path) at the image's native capacity
  (`New-GuestVM.ps1` grows the VM's own copy to 512 GB).
- [New-GuestVM.ps1](../framework/host/macos.utm/guest.caching-proxy-service/New-GuestVM.ps1)
  assembles `~/.yuruna/guest.nosync/yuruna-caching-proxy-service.utm/`
  with `config.plist` (QEMU backend),
  `Data/disk.qcow2` (APFS-clone of the qcow2 image),
  `Data/seed.iso` (cloud-init via `hdiutil`). Double-click the `.utm` to
  register it with UTM, then start.

<a id="42f6b05f-0009"></a>

### Ubuntu KVM/libvirt

```
cd ~/git/yuruna/framework/host/ubuntu.kvm/guest.caching-proxy-service
pwsh ./Initialize-GuestImage.ps1
pwsh ./New-GuestVM.ps1
```

- [Initialize-GuestImage.ps1](../framework/host/ubuntu.kvm/guest.caching-proxy-service/Initialize-GuestImage.ps1)
  downloads the Ubuntu Server Resolute cloud image native to the host's
  architecture (amd64 or arm64), keeps qcow2 (libvirt-qemu boots it
  natively -- no conversion) at the image's native capacity
  (`New-GuestVM.ps1` grows the VM's own sparse copy to 512 GB).
- [New-GuestVM.ps1](../framework/host/ubuntu.kvm/guest.caching-proxy-service/New-GuestVM.ps1)
  copies the base image to `~/git/yuruna/data/vms/yuruna-caching-proxy-service/`. It
  makes a seed ISO with `genisoimage` and runs `virt-install --import`. The preferred
  libvirt network is the `yuruna-external` bridge with a LAN address. The alternative
  is the `default` NAT network for host access only. The script waits for a VM
  address and for Squid to listen on `:3128`. Then it shows the proxy URL.

On the first run, `operate/service/Start-CacheVM.ps1` sets up the `yuruna-external`
bridge. For manual setup and rollback, see [Cache VM (Ubuntu
KVM)](../framework/host/ubuntu.kvm/guest.caching-proxy-service/README.md).

<a id="42f6b05f-000a"></a>

### Finding the cache VM's IP

| Host | Method |
|------|--------|
| **Hyper-V** | `Get-VM yuruna-caching-proxy-service \| Get-VMNetworkAdapter`, or reuse the IP `New-GuestVM.ps1` printed. |
| **UTM** | `utmctl ip-address yuruna-caching-proxy-service` (preferred, answers through the qemu-guest-agent the UTM overlay installs once the guest has booted); otherwise (a) read `eth0: <ip>` at the console login; (b) `awk -F'[ =]' '/name=yuruna-caching-proxy-service/{f=1} f && /ip_address/{print $NF; exit}' /var/db/dhcpd_leases`; (c) port-scan 192.168.64.2-254 for `:3128`. |
| **KVM/libvirt** | `virsh -c qemu:///system domifaddr --source agent yuruna-caching-proxy-service` (preferred, requires qemu-guest-agent which the cloud-init user-data installs); falls back to `--source lease` for the NAT `default` network and `--source arp` for bridged networks. `Get-VMIP` in `framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1` runs the same source-of-sources lookup with loopback/link-local filtering. |

<a id="42f6b05f-000b"></a>

<a id="pre-warm-on-first-boot"></a>

### Cache warming on first boot

After squid starts, cloud-init points the VM's own apt at
`http://127.0.0.1:3128` and runs `apt-get install --download-only --reinstall`
for `linux-firmware`, the HWE kernel meta, and (amd64 only)
`intel-microcode`, `amd64-microcode`, `firmware-sof-signed`. Without
this, the *first* guest install still races the 429 rate limiter for
`linux-firmware` (~330 MB).

Expect **5-15 min** for cache warming on first boot. Cloud-init then enables
[offline_mode](#offline_mode).

<a id="42f6b05f-000c"></a>

## How guests use it

At seed-ISO creation time, each guest's `New-GuestVM.ps1` discovers the cache
and writes its URL into autoinstall `apt.proxy` plus a persistent apt
proxy drop-in inside the installed target. Subiquity, cloud-init's
first-boot `openssh-server` install, and every subsequent `apt-get` flow
through the cache.

<a id="42f6b05f-000d"></a>

### Amazon Linux 2023 picks the cache up at run time

AL2023 takes the other route: its `New-GuestVM.ps1` declares no
`-CachingProxyUrl` and its seed templates no proxy, because that
guest boots a prebuilt cloud image rather than running an installer, so a
templated address is written before anything can confirm it still answers
-- and a stale one strands every `dnf` transaction with no way back.

Instead `amazon.linux.2023.update.sh` derives the address when it runs,
from `$http_proxy`, then `/etc/yuruna/host.env`, then the bare
`yuruna-caching-proxy-service` name. Whichever it finds is a *candidate*
until a probe of `:3128` answers -- including one read off disk, since an
address that was right at seed time is no evidence the cache is up now. A
cache that answers gets `proxy=` under `[main]` in `/etc/dnf/dnf.conf`
plus `/etc/profile.d/yuruna-proxy.sh` for the workload scripts that follow
in their own shells; one that does not answer clears both, so a guest whose
cache was rebuilt or moved returns to the direct path instead of pointing
at a dead address forever.

HTTPS reaches the cache through Squid's ssl-bump on `:3129`, which needs
the proxy CA in the guest's trust store. Nothing seeds it there, so the
script calls `yuruna_ca_selfheal` to fetch it from the host service
over the plain-HTTP path the bump is not in front of. When that cannot be
made to verify, HTTPS falls back to the CONNECT port on `:3128` --
uncached, but working.

Unlike the k8s guests' registry gate, none of this is fatal. That gate is
terminal because containerd is configured to pull *only* from zot; here
nothing routes exclusively through the cache, so its absence costs
bandwidth rather than the run.

<a id="42f6b05f-000e"></a>

### Discovery

| Host | Method |
|------|--------|
| **Hyper-V** | `Get-VM yuruna-caching-proxy-service` -> IP via ARP on Default Switch (matched by MAC) or KVP, then TCP-probe `:3128`. |
| **UTM** | Honor an explicit `-CachingProxyUrl` (empty disables the proxy); otherwise `Resolve-CachingProxyUrl` probes `$Env:YURUNA_CACHING_PROXY_SERVICE_IP` when set, otherwise the locally recorded cache IP, on `:3128` by default. No subnet scan. |
| **KVM/libvirt** | Honor an explicit `-CachingProxyUrl` (empty disables the proxy); otherwise `Resolve-CachingProxyUrl` probes `$Env:YURUNA_CACHING_PROXY_SERVICE_IP` when set, otherwise the locally recorded cache IP, on `:3128` by default, with up to three connect attempts. |

<a id="42f6b05f-000f"></a>

### Severity policy

Silent fallback-to-CDN can't mask a 429:

- **No cache VM registered / not running** -> **WARNING**, proceed against CDN.
- **Cache VM running but `:3128` unreachable** -> **ERROR**, exit 1.

See the [test-harness operator reference](#42f6b05f-003c)
below for the wrappers that expose the cache and preflight it.

<a id="42f6b05f-0010"></a>

## Cache configuration

Squid is tuned as a **replayable snapshot**: once an object lands, it
stays; the cache keeps serving when origin is unreachable. Fully
populated = guest installs with zero internet.

Config lives in the shared
[`framework/host/vmconfig/caching-proxy-service.base.user-data`](../framework/host/vmconfig/caching-proxy-service.base.user-data)
plus the per-host `caching-proxy-service.{hyperv,kvm,utm}.overlay.yml` (the overlay
swaps only the guest agent, NIC offload, gateway alias and arch-specific package
list; New-YurunaVM merges them via
`New-CloudInitUserData`).

<a id="42f6b05f-0011"></a>

### Never release unless needed

- `cache_swap_high 99` / `cache_swap_low 98` -- eviction starts only above
  98% full and grows more aggressive toward 99%. The defaults (low 90, high 95)
  would start evicting with ~38 GB of the 384 GB cache still free.
- `cache_replacement_policy heap LFUDA` +
  `memory_replacement_policy heap GDSF` -- eviction retains large,
  frequently-used blobs (linux-firmware, kernels); drops rare small ones.
- `quick_abort_min -1 KB` -- finish a fetch whose response has started even
  when the client disconnects, so the next client gets a cache hit. A fetch
  with no response headers yet is still dropped when its last client leaves,
  and apt metadata is answered from the origin while upstream is allowed, so
  a retry of a stalled `InRelease` asks the origin again (see
  [Apt metadata under offline_mode](#42f6b05f-0057)).

<a id="42f6b05f-0012"></a>

### Serve stale, never serve failures

- `negative_ttl 0 seconds` -- do not cache 4xx/5xx. A transient blip
  mustn't leave a cached 504 for an object Squid could otherwise fetch.
- Aggressive `refresh_pattern` for content-addressable files
  (`.deb .udeb .tar.xz .tar.gz .tar.bz2 .iso`):
  `override-expire override-lastmod ignore-reload ignore-no-store
  ignore-private`. Apt metadata is never served from the cache while
  upstream is allowed, so apt still sees fresh package lists (see
  [Apt metadata under offline_mode](#42f6b05f-0057)).

<a id="42f6b05f-0013"></a>

### OpenTofu provider + binary caching

The squid drop-in pins year-long TTLs on four OpenTofu-adjacent
hostnames so a single warm-up makes every subsequent `tofu init` and
every `tofu` binary install survive upstream blips:

| Host                         | What it serves                                              |
|------------------------------|-------------------------------------------------------------|
| `registry.opentofu.org`      | `/v1/providers/.../<ver>/download/...` JSON metadata        |
| `releases.opentofu.org`      | First-party (`hashicorp/*`) provider artifacts              |
| `packages.opentofu.org`      | Apt repo for the `tofu` binary (`/opentofu/tofu/any/...`)   |
| `get.opentofu.org`           | `opentofu.gpg` + `install-opentofu.sh`                      |

Every path served by those hostnames is content-addressed by version
(provider zips are immutable per release; `.deb` files include the
version in the URL), so a long-TTL `refresh_pattern` with
`override-expire override-lastmod ignore-reload ignore-no-store
ignore-private` is safe.

Apt repository indexes under `packages.opentofu.org/.../dists/` would
otherwise be frozen by the host-level pattern, but the
`/InRelease|/Release|/Release.gpg|/Packages*` short-TTL
`refresh_pattern` entries declared earlier in `yuruna.conf` match
first, and every `/dists/` path outside `by-hash/` is answered from the
origin while upstream is allowed (see
[Apt metadata under offline_mode](#42f6b05f-0057)).
A second class of provider zips
lives on GitHub releases (`github.com/.../releases/download/` -> 302 ->
`release-assets.githubusercontent.com/...`). A year-long TTL alone does
not cache those, because squid cannot store the redirect; see
[GitHub release downloads](#42f6b05f-005d).

Guests reach these endpoints through the SSL-bumped `:3129` listener
(see [HTTPS caching](#https-caching)): cloud-init exports
`https_proxy=http://<cache>:3129/` system-wide, so `curl`,
`apt-get update`, and `tofu init` all flow through squid and pick up
cached responses without the install scripts knowing about the proxy.

Source: the `refresh_pattern` block in
[`framework/host/vmconfig/caching-proxy-service.base.user-data`](../framework/host/vmconfig/caching-proxy-service.base.user-data).

<a id="42f6b05f-0014"></a>

### Metered metadata endpoints

Version-lookup endpoints -- "what is the latest X" -- are asked
repeatedly and answer the same thing for days. Several are metered:
`api.github.com` allows 60 requests/hour to an unauthenticated caller,
keyed to the egress IP and so shared by every guest behind this cache.

They need explicit `refresh_pattern` entries because they carry a **query
string**, and a query string is disqualifying by default. Ubuntu's stock
`squid.conf` includes `conf.d/*.conf` at line 1618 and declares its own
patterns near line 5915, ending with:

```
refresh_pattern -i (/cgi-bin/|\?) 0 0% 0
```

`refresh_pattern` is first-match-wins, so the yuruna drop-in gets first
refusal -- but any `?` URL it does **not** claim falls to that stock line,
which pins it to zero freshness. Squid then declines to store it at all,
`offline_mode` never applies to it, and it is re-fetched on every
request.

Currently listed: `api.github.com`, `www.powershellgallery.com`,
`dl.filippo.io`, `api.snapcraft.io`, `contracts.canonical.com`,
`livepatch.canonical.com`. Add a host when its lookups start showing up
as repeated upstream fetches for an unchanged answer.

The floor covers **anonymous** callers only -- an authenticated request is
unstorable by a shared cache regardless (see
[Keeping tag resolution off a metered upstream](#keeping-tag-resolution-off-a-metered-upstream)).

<a id="42f6b05f-005c"></a>

### PowerShell Gallery packages

`Install-Module` downloads a package from
`www.powershellgallery.com/api/v2/package/<id>/<version>`, and the gallery
answers with a 302 to `cdn.powershellgallery.com/packages/<id>.<version>.nupkg`.
Squid stores the CDN object, but it cannot store the redirect: a 302 is kept
only with an explicit `Expires`, and the gallery sends `Cache-Control: private`
and none, which no `refresh_pattern` can override. Every install therefore
asked the gallery first, and while the gallery answered that URL with 404,
every guest's update script failed, although the package sat in the cache.

A [Store ID](https://wiki.squid-cache.org/Features/StoreID) closes that gap.
`store_id_access` sends only versioned package URLs to squid's stock
`storeid_file_rewrite` helper, and `/etc/squid/yuruna-store-id.rules` maps each
one to the CDN URL it redirects to, keeping the request's scheme. A stored
package is then served for the gallery URL directly (`TCP_MEM_HIT/200` or
`TCP_HIT/200` on the `www.powershellgallery.com` line of the access log),
without asking the gallery. A miss still goes to the gallery, follows the
redirect, and stores the CDN object for the next request. Versioned packages
never change after publication, so the CDN objects get a year-long
`refresh_pattern` like the other release artifacts.

The helper copies the id as the request spells it, while the CDN names the
file in lower case, so a package whose id has uppercase letters misses this
mapping and keeps the redirect behavior. The rules file holds one tab-separated
rule and no comments, because the helper reports a comment line as a parse
error. Squid appends request details after the URL it sends the helper, so the
rule's regex ends at whitespace or at the end of the line.

A running cache adopts its existing configuration, so the rule reaches it
when the VM is rebuilt from the seed (`Start-CacheVM.ps1
-ForceRebuild`).

<a id="42f6b05f-005d"></a>

### GitHub release downloads

Guests download release assets -- PowerShell's tarball and its
`hashes.sha256`, `tofu`, `mkcert`, OpenTofu providers -- from
`github.com/<owner>/<repo>/releases/download/<tag>/<file>`. GitHub answers
with a 302 to a signed URL on `release-assets.githubusercontent.com`. As with
the gallery, squid cannot store the redirect: it carries `Cache-Control:
no-cache` and no `Expires`. And the CDN URL cannot be computed from the release
URL, because it names the asset by an opaque id and carries a signature that
changes about every hour. So the year-long `refresh_pattern` entries for these
hosts serve nothing by themselves: every download asks GitHub's redirect
endpoint first, and while that endpoint answers 504, every download fails,
although the asset is in the cache.

The redirect is therefore learned, and a [Store ID](#42f6b05f-005c) files the
release URL under the CDN URL it was redirected to:

- squid writes each release-download reply to
  `/var/log/squid/yuruna_release_redirects.log`: the time, the status it
  received, the request URL (`%>ru`, which keeps the query) and the `Location`
  header. The `has request` ACL comes first on that `access_log` line, so the
  URL ACL is not evaluated for request-less log events, which would write "ACL
  is used in context without an HTTP request" to `cache.log` each time (see
  [Squid access log and self-scrape filtering](vmconfig.md#429f3d06-0045)).
- `yuruna-release-asset-learn.py`, run every minute by
  `yuruna-release-asset-learn.timer`, reads that log and its rotated copies,
  keeps the newest 302 of each release URL in
  `/var/lib/yuruna/release-asset-map.tsv`, and writes
  `/etc/squid/yuruna-store-id.rules`: the static rules from
  `/etc/squid/yuruna-store-id.static.rules` (the gallery rule), then one exact
  rule per learned URL. It replaces the file atomically and runs `squid -k
  reconfigure` only when the content changed. The build runs it once before
  squid first starts, because the helper reads its rules as squid starts it.
- A request for a learned URL is looked up under the CDN URL. A stored asset is
  served directly (`TCP_MEM_HIT/200`, `TCP_HIT/200` or `TCP_OFFLINE_HIT/200` on
  the `github.com` line of the access log) without asking GitHub, so an outage
  of GitHub's redirect endpoint no longer fails a download the cache holds. A
  miss still goes to GitHub, follows the redirect and stores the CDN object,
  and the learner replaces the mapping with the newer redirect.
- The CDN's signed URLs get a year-long `refresh_pattern`; otherwise their query
  string would leave them to the stock zero-freshness rule, unstored. A Store
  ID hit is judged by the pattern that matches the CDN URL, not the release URL.

What it leaves alone, on purpose:

- Only a release URL without a query is learned, so a cache-busting request
  (`?nocache=`, from `YurunaCacheContent`) still reaches GitHub.
- `releases/latest`, which the PowerShell installs follow to find the current
  tag, is a moving target and is never stored; that lookup still needs GitHub.
- Release assets are treated as immutable per tag, as the year-long patterns
  already assume. An asset replaced under the same tag keeps its stored content
  until it is purged: `curl -x http://127.0.0.1:3129 -X PURGE <release URL>` on
  the VM goes through the same Store ID and drops the stored CDN object, and
  the next download fetches and learns it again.

Three details keep it correct:

- `store_miss deny` and `collapsed_forwarding_access deny` apply to release
  downloads. squid does not store GitHub's 302, but it shares it with requests
  that collapse onto the same key while it is in flight. GitHub repeats the same
  signed URL for about an hour, so a mapped release URL that misses can be
  answered with exactly the CDN URL its key names; a CDN request collapsed onto
  it would receive a redirect to itself.
- squid %-decodes the Store ID the helper answers with, so the learner writes
  each `%` of the CDN URL as `%25`; the key then matches the CDN request
  exactly.
- The helper tries its rules in order for every release download, so the
  learner keeps at most 4096 mappings and drops the oldest first. A request
  URL and a `Location` are learned only when they hold no character the
  helper's rules file or squid's reply parser treats specially.

A running cache adopts its existing configuration, so this reaches it when the
VM is rebuilt from the seed (`Start-CacheVM.ps1 -ForceRebuild`).

<a id="42f6b05f-0015"></a>

### offline_mode

After cache warming, cloud-init writes `offline_mode on` only to
`/etc/squid/conf.d/yuruna-offline.conf` and runs `squid -k reconfigure`.

**`offline_mode` suppresses revalidation, not fetching.** A stored object
is served without asking the origin whether it changed; a cache **miss
still goes to the origin**. The directive reads like an egress kill
switch and is not one. To actually refuse upstream, see
[no-upstream mode](#no-upstream-mode).

Serving a warm cache this way saves a conditional request per object
on metered upstreams. The caching proxy and the manual refresh procedure
both control this setting through the same drop-in.

<a id="42f6b05f-0057"></a>

### Apt metadata under offline_mode

`offline_mode` also overrides the short apt-metadata `refresh_pattern`
lines, and a client's `Cache-Control: no-cache` does not get past it
either: every stored `InRelease`, `Release` and `Packages` index would
be served as first fetched. Those URLs are rewritten in place on each
publish, and apt rejects an index whose size or hash differs from what
its `InRelease` lists. A repository without `Acquire-By-Hash` therefore
breaks one architecture for good when its `InRelease` and that
architecture's index are first fetched across a publish: Docker's
`noble` `InRelease` was stored with the amd64 index, the arm64 index
came hours and one publish later, and every arm64 guest then failed
`apt-get update` with `File has unexpected size` while amd64 guests
passed.

So `yuruna.conf` never answers mutable apt metadata from the cache, and never
lets a request for it wait on another client's fetch of it:

```
acl yuruna_apt_index urlpath_regex -i /dists/ /(InRelease|Release|Release\.gpg)$ /(Packages|Sources)(\.gz|\.xz|\.bz2|\.lz4|\.zst)?$
acl yuruna_apt_by_hash urlpath_regex -i /by-hash/
acl yuruna_no_upstream src 255.255.255.255/32
send_hit deny yuruna_apt_index !yuruna_apt_by_hash !yuruna_no_upstream
collapsed_forwarding_access deny yuruna_apt_index !yuruna_apt_by_hash !yuruna_no_upstream
```

- Each request goes to the origin, which answers apt's
  `If-Modified-Since` with a small `304` when nothing changed, and the
  answer is still stored. `/dists/` covers every index of a suite;
  `/by-hash/` URLs name their content, so they stay cached.
- Each request also makes its own origin fetch. Under
  `collapsed_forwarding on`, squid would share the first request's fetch,
  and every request for the same URL arriving before the origin answered
  would wait for that fetch's headers without asking the origin; squid logs
  one that gives up as `TCP_HIT_ABORTED/000` with `HIER_NONE`. Waiting can
  never save an origin request here, because once headers arrive `send_hit`
  sends each waiting request to the origin anyway. When an origin stalls,
  one stuck fetch would fail every `apt-get update` that joined it for apt's
  whole `Acquire::http::Timeout`, while a fetch of its own can reach an
  origin server that still answers. The price is more origin requests
  during a stall, one per guest request, as without a proxy. By-hash
  indexes, packages and images still share a fetch.
- [no-upstream mode](#no-upstream-mode) adds the client ranges the cache
  serves (RFC1918 and loopback) to `yuruna_no_upstream`, so the stored
  copies are served while misses are refused. The never-matching value
  above shares no range with them: squid drops an address that overlaps
  another in the same list, and which one it drops depends on the order
  it reads `conf.d`.
- The cost is that an origin outage now fails `apt-get update` for that
  repository instead of being covered by the stored copy; `apt_retry`
  rides out a short one.

Guests on a cache built before this rule heal a stored pair by purging
it (see the network notes on
[healing an apt index](network.md#4220a755-005e)),
and the [apt index pairs self-test](#42f6b05f-005b) reports
any pair the cache still serves out of step.

A running cache adopts its existing configuration, so the
`collapsed_forwarding_access` rule reaches it when the VM is rebuilt from the
seed (`Start-CacheVM.ps1 -ForceRebuild`). The cache-health
dashboard shows an apt origin that stops answering
([index requests with no answer](cache-health-dashboard.md#4227a895-0017)) and
any request still left waiting on another client's fetch
([requests that waited on another client's fetch](cache-health-dashboard.md#4227a895-0018)).

<a id="42f6b05f-0016"></a>

### no-upstream mode

The switch that actually refuses upstream.

```
sudo yuruna-no-upstream on       # misses refused, nothing leaves the VM
sudo yuruna-no-upstream off      # back to fetching misses
sudo yuruna-no-upstream status
```

`on` writes `/etc/squid/conf.d/yuruna-no-upstream.conf`
(`miss_access deny all`, plus the client ranges that let stored apt
metadata be served again -- see
[Apt metadata under offline_mode](#42f6b05f-0057)),
validates it with `squid -k parse` **before**
letting it take effect -- a squid that FATALs on a drop-in does not fall
back to the previous config; it fails to start and takes the lab's proxy
with it -- then reloads.

A refused fetch returns **503 with `Retry-After: 3600`**. The retry functions in
[framework/automation/yuruna-retry.sh](../framework/automation/yuruna-retry.sh) stop
on any 4xx response because they interpret it as permanent. A 403 would stop
provisioning before the operator could disable the mode and try again.

Because zot's egress is routed through squid, this covers OCI pulls too.
An unrouted registry would keep reaching Docker Hub while the proxy in
front of it refused everything.

Off by default because the first pull of anything not already stored
fails while it is on, and a lab that provisions long-tail images on
demand hits that often. Leave it off for normal runs; turn it on to prove
a workflow is genuinely self-contained, or to hard-stop egress during an
incident.

The refusal template is installed in Squid's existing error-template directory; overriding `error_directory` would replace the complete stock error set. It is a standalone HTML document with charset and language metadata, literal foreground/background colors, inline CSS, and wrapping for long URLs. It must render without network access or CSS custom-property support. `%U` remains Squid's request-URL macro.

Zot's upstream requests traverse the local SSL-bump listener so the same refusal switch and access log cover registry egress. This routing is for gating and attribution, not caching authenticated manifest replies. The VM imports its own proxy CA into the system trust store with a `.crt` suffix; `update-ca-certificates` silently ignores a `.pem` there.

<a id="42f6b05f-0017"></a>

### Refreshing the cache

Remove the drop-in and reload Squid to allow revalidation. Check that
`squid_offline_mode_configured` reads 0 while Squid is running. Refresh
the moved tag or index, then restore the drop-in and reload Squid.

```
ssh caching-proxy-service-admin@<caching-proxy-service-ip>
sudo rm /etc/squid/conf.d/yuruna-offline.conf && sudo squid -k reconfigure
# ... apt-get update etc. ...
echo "offline_mode on" | sudo tee /etc/squid/conf.d/yuruna-offline.conf
sudo squid -k reconfigure
```

Full rebuild:

```
# Windows Hyper-V:
Stop-YurunaVM yuruna-caching-proxy-service -Force; Remove-YurunaVM yuruna-caching-proxy-service -Force
Remove-Item -Recurse "<HyperVVHDPath>\yuruna-caching-proxy-service"
pwsh .\New-GuestVM.ps1
```

```
# macOS UTM:
utmctl stop yuruna-caching-proxy-service
rm -rf ~/.yuruna/guest.nosync/yuruna-caching-proxy-service.utm
pwsh ./New-GuestVM.ps1
```

<a id="42f6b05f-0018"></a>

## Workload registry pulls

<a id="42f6b05f-0019"></a>

### Workload registry pull-through

The example workload scripts start a local Docker registry from
`registry:2.8.3` (Docker Hub canonical, i.e.
`docker.io/library/registry:2.8.3`), but they never name it that way.

A bare `registry:2.8.3` is a docker.io reference, and dockerd resolves those
through the `registry-mirrors` entry in `/etc/docker/daemon.json` (set by
`framework/guest/<GUEST>/<GUEST>.k8s.sh` at provision time). That entry is a
*mirror*: dockerd abandons it once it is slower than dockerd's own
patience and completes the pull against docker.io directly. Revalidating
a mutable tag through an anonymous pull-through routinely costs tens of
seconds, and minutes at the tail, so that fallback is the common path --
and the direct pull then egresses from the lab's shared IP and earns a
`429 Too Many Requests`. A warm, healthy cache does not help: at that
point it is no longer in the path.

So the scripts take the image from the guest's local Docker store first,
and otherwise pull `${CACHE_HOST}:5000/library/registry:2.8.3` -- the cache
addressed **by name**, with the `library/` prefix spelled out (only the
docker.io mirror protocol lets it be elided). An explicit reference has no
upstream to fall back to, so a slow cache stays a slow pull instead of
turning into a hard failure. The image is then re-tagged to the bare
`registry:2.8.3` that `docker run` names, so the container starts from the
store without resolving anything over the network.

The tag is one exact release, written once as `REGISTRY_TAG` in the
project's `tools/example-workload.sh`. The caching proxy's warm set
(`WORKLOAD_REFS` in `zot-prewarm.sh`) names the same tag, so the image a
guest pulls is the one the cache keeps resident. Another release changes
both and reaches the cache with a caching proxy rebuild. The project
workload parity case in `framework/runner/modules/Test.SourceConsistency.Tests.ps1`
fails while the two differ.

Taking the image from `public.ecr.aws/docker/library/registry` to dodge
Docker Hub's anonymous limit is unreliable -- that mirror has itself
returned 400 across multiple test hosts simultaneously; addressing the zot
pull-through directly is the durable fix.

Transient egress blips surface here as `network is unreachable`,
connection resets, or DNS hiccups while pulling the registry image -- e.g. a
host-side DHCP re-lease that momentarily blackholes the guest's NAT
route, or TLS jitter to the cache. These are not rate limits and clear
within seconds, so the scripts retry with backoff (mirroring the
`docker build` retry) instead of aborting the run under
`set -euo pipefail`. Each attempt is stall-bounded with
`timeout --foreground` (`YURUNA_PULL_STALL_TIMEOUT`, default 300 s), a
bound chosen to out-wait the cache's slowest honest answer rather than a
typical one: set below that tail it would only trade the rate-limit
failure for a timeout. A capped attempt is not wasted either -- the cache
finishes the sync in the background, so the retry behind it usually lands
warm.

Because the cache is the only source, a cache that is *down* is terminal
rather than something a silent retry against upstream papers over, and the
scripts report it as such: reaching docker.io directly from a guest is
rate limited and fails anyway.

That verdict is held back until the retry ladder is spent, because a cache
that is down and a cache that is being *replaced* put the same
`connection refused` on the wire -- and the second one comes back on its
own. The replacement VM refuses connections on `:5000` for as long as it
takes to boot and start zot, which is minutes rather than seconds, so the
ladder is sized to outlast that (five attempts over roughly two and a half
minutes) and only the last attempt turns the refusal into a failed run.
`framework/guest/<GUEST>/<GUEST>.k8s.sh` waits for the same interval on the `/v2/`
liveness endpoint. The default for `YURUNA_CACHE_WAIT_SECONDS` is 180 s. Requests to
this endpoint do not decrease the shared pull allowance for the lab.

What that wait reports is what the guest itself can see, because curl prints
one `could not connect` for a refused port, a missing address and a missing
route alike. Each poll names curl's exit code and a verdict read from the
guest's own state -- no IPv4 address, no default route, no route to the cache,
no ARP reply from the next hop, connection refused, or a connect that timed
out -- and a guest that finds itself without an address asks its DHCP client
for one again, once per wait, then keeps polling inside the same budget. When
the budget runs out, only a refusal still points at the cache: zot down, or the
VM being replaced. A lost address, route or ARP reply is reported as this
guest's own path to the LAN, with a bounded view of its interfaces, default
route, neighbor entry and clock printed last so the console tail the host
keeps carries it; a timeout is reported as packets lost between the two.

The warm-up probe ahead of each pull reports *why* it got no answer rather
than assuming the slow case. No HTTP status has several causes that send a
reader to different places -- a refusal in milliseconds because nothing is
listening yet, a name that does not resolve, a genuine timeout inside the
budget -- and curl's exit code is the only thing that separates them.
Reporting all of them as the timeout wording sends every reader after a
sync that is still running, which is the wrong place to look for a cache
that is still booting.

<a id="42f6b05f-001a"></a>

### Workload registry local-first

`docker build` resolves every `FROM` tag inside a single invocation
(buildkit's `load metadata` step). When that resolution targets a
remote registry, a wedged endpoint hangs the build mid-command, where
no retry loop can reach it. The workload scripts therefore never build
against a remote registry:

1. Every base image the Dockerfile needs is looked up in the guest's
   local Docker store first (matched by `repo:tag` under any registry
   prefix). Only when missing is it pulled into the store, trying
   `${CACHE_HOST}:5000/` (zot pull-through cache -- LAN-fast, absorbs
   MCR TLS jitter) and then `mcr.microsoft.com/` -- the survival path
   when the cache VM is absent, unreachable, or unable to serve the
   tag. A cheap manifest GET (`curl --max-time 30`) gates each
   candidate, so a wedged registry is skipped in seconds rather than
   consuming a pull window -- and on zot that GET also triggers the
   onDemand sync ahead of the pull. The pull itself is stall-bounded
   (`timeout --foreground`, default 300 s, overridable via
   `YURUNA_PULL_STALL_TIMEOUT` for slow links), and a candidate
   that stalls mid-pull is dropped for the rest of the run -- a
   mid-stream wedge is not a blip, so a retry would burn another full
   bound with no better odds.
2. The images are tagged and pushed into the guest-local
   `localhost:5000` distribution registry -- the same `registry:2.8.3`
   container the built app image is pushed to.
3. The build runs with `--build-arg REGISTRY=localhost:5000/`, so
   `FROM` metadata and base layers resolve over loopback only, with no
   network dependency.

The localhost `components.yml` `buildCommand` passes the same
`REGISTRY=<registryLocation>/` build-arg, and each component's
`Publish-BaseContainerImage.ps1` pre-processor re-seeds idempotently (a manifest
already served by the local registry is a no-op), so the
`Publish-Component` build is loopback-only in every flow -- guest test
runs, book chapters, or a dev machine -- not just when a workload
script seeded first. The Ubuntu website and text-to-SQL entrypoints let `Publish-Component` own
the single application build and push, then prune build caches before deployment.
On a machine where the base images were never
pulled, that seed step is the single place that still touches a
registry over the network, with the same cache-first source order.
(The Dockerfiles' `RUN` package restores remain a separate, per-build
network dependency.)

<a id="42f6b05f-001b"></a>

## Monitoring

The VM runs these services alongside squid:

| Service         | Port | Binding                  | Purpose |
|-----------------|------|--------------------------|---------|
| Grafana OSS     | 3000 | 0.0.0.0                  | Primary dashboard UI; anonymous Viewer. |
| Prometheus      | 9090 | 127.0.0.1                | Metrics datastore. |
| Loki            | 3100 | 127.0.0.1                | Log datastore -- backs the access-log panel. |
| Alloy        | 9080 | 127.0.0.1                | Tails `/var/log/squid/yuruna_access.log` into Loki. |
| squid-exporter  | 9301 | 127.0.0.1                | Reads squid cachemgr over `:3128`. |
| CA cert         | 80   | 0.0.0.0                  | `/yuruna-squid-ca.crt` via Apache. |
| Squid HTTP      | 3128 | 0.0.0.0, RFC1918         | Plain HTTP + HTTPS CONNECT. |
| Squid HTTPS     | 3129 | 0.0.0.0, RFC1918         | SSL-bump -- caches HTTPS bodies. |
| zot             | 5000 | 0.0.0.0                  | zot OCI registry. |

**Grafana (primary UI)** -- `http://<caching-proxy-service-vm-ip>:3000`.

On a **standalone** machine `Invoke-YurunaSetup.ps1` also publishes a hosts-file alias,
`yuruna-dash`, pointing at that VM -- so the Yuruna hosts dashboard is
`http://yuruna-dash:3000/d/yuruna-pool/yuruna-hosts` and stays that URL across a
cache-VM rebuild, where the IP does not. It is rewritten on every run from the
same proxy state that sets `vmStart.cachingProxyIPAddress`, so the two cannot disagree;
a run that finds it already correct reports the step as done. The port stays in
the URL because `:80` on that VM is Apache, serving the CA cert a guest installer
fetches. A lab gets no alias: its proxy is shared, and the other machines find it
through `vmStart.cachingProxyIPAddress`.

Pre-provisioned "Yuruna caching proxy" dashboard:

- Client HTTP(S) data served (kB/s): total vs cached -- Total:
  `rate(squid_client_http_kbytes_out_kbytes_total[5m])`,
  Cached: `rate(squid_client_http_hit_kbytes_out_bytes_total[5m])`.
- Served / From cache (7 days, 24 hours) -- four stat panels driven by
  `increase(squid_client_http_kbytes_out_kbytes_total[...]) * 1024` and
  `increase(squid_client_http_hit_kbytes_out_bytes_total[...]) * 1024`.
- Internet connectivity / Offline mode support -- `squid_internet_reachable`
  and `squid_offline_mode_configured` from `squid-meta-exporter.sh`.
- Cached (Mem) / Cached (Disk) -- current cached content ready to be served:
  `squid_info_Storage_Mem_size * 1024` (in-memory) and
  `squid_info_Storage_Swap_size * 1024` (on-disk).
- Recent 100 requests (client IP / status / size / method / URL / User-Agent) -- Loki
  logs panel parses `/var/log/squid/yuruna_access.log` at query time.
  Size uses `%<st`; User-Agent from `%{User-Agent}>h`. The custom
  `logformat yuruna` writes to a *separate* file -- the stock `access.log`
  keeps its default format for cachemgr.cgi / manual `tail -f`. Empty
  until Alloy ships its first line. Cardinality stays bounded: the
  configured source label is `job=squid`; client IPs and URLs are not
  stream labels.

No HTTPS-specific client counter -- Squid's `client_http.*` counters
aggregate HTTP + HTTPS (CONNECT + ssl-bump), hence "HTTP(S)".
boynux/squid-exporter mixes unit suffixes: Total uses `_kbytes_total`,
Cached uses `_bytes_total` (both are kbytes). Verify with
`curl -s http://127.0.0.1:9301/metrics | grep hit_kbytes_out`.

Every dashboard on this VM opens with a read-only brand banner across its
top: the framework repository the VM was built from (`Yuruna`,
`Yurunadev`, ...) beside that enlistment's VERSION -- the same pair the
host's status pages show in their header, resolved by the same rule so the
two cannot name different repositories. A lab running both repositories
otherwise holds two proxies whose dashboards are indistinguishable, and a
proxy long outlives the bring-up that built it. The banner is a panel, not
toolbar chrome -- Grafana's toolbar is not reachable from dashboard JSON --
and it is a full-width strip one line tall, so the panels that carry the
data keep the whole 24-unit row and pay one band of height for it.
`yuruna-brand-dashboards.py` stamps it, covering the community Zot
dashboard and any dashboard dropped into `/var/lib/grafana/dashboards`
later; `systemctl start yuruna-brand-dashboards.service` re-stamps on
demand. A missing banner means the VM was built without a resolvable
repository name -- the dashboards are otherwise unaffected.

Edit dashboards as `admin`, with the password the proxy's build generated
([Email for each failed cycle](alerts.md) says where to read it).
Data source UIDs: `yuruna-prometheus`, `yuruna-loki`. Grafana
is the OSS build from `apt.grafana.com stable main`.

**Prometheus** -- loopback-only. SSH in then
`curl 'http://127.0.0.1:9090/api/v1/query?query=up'`, or use Grafana
Explore. Scrapes `:9090`, `:9301`, `:5000` (zot), `:80` (squid and zot meta),
`:9100` (node exporter) and `:9400` (pool aggregator), plus the per-host targets
the aggregator lists, every 15 s.

**Loki + Alloy** -- loopback-only, same repo. The seed pins Alloy 1.22.0
(package `1.22.0-1`) and validates `/etc/alloy/config.alloy` before starting it.
Alloy tails
`/var/log/squid/yuruna_access.log`, the Squid loopback log and the zot log,
and ships them to Loki on `127.0.0.1:3100` with configured `job` labels
`squid`, `squid_loopback` and `zot`. Retention is
90d by default (a 7d window applies to `{src="event"}` streams).
Verify with
`curl -G 'http://127.0.0.1:3100/loki/api/v1/query_range' --data-urlencode 'query={job="squid"}' --data-urlencode 'limit=5'`.

**squid-exporter** -- [boynux/squid-exporter](https://github.com/boynux/squid-exporter)
speaks Squid's cache-manager protocol on `localhost:3128`. Built from
source during cloud-init (`go install`); `golang-go` is purged once
the static binary lands in `/usr/local/bin/squid-exporter`.

<a id="42f6b05f-001c"></a>

### Alert rules

Grafana unified alerting is provisioned from
`/etc/grafana/provisioning/alerting/yuruna.yaml`, in the `Yuruna` folder.
One rule ships today:

| Rule | Fires when | Pending |
|---|---|---|
| Docker Hub pull budget exhausted | `(yuruna_dockerhub_ratelimit_remaining == bool 0) * (yuruna_dockerhub_ratelimit_probe_ok == bool 1)` is above 0.5 | 10m |

Two details in that expression are load-bearing:

- It is a **product of two gauges**, not a reading off `remaining` alone.
  The exporter publishes an unread budget as `remaining=0`, so a rule
  watching only that number announces an exhausted allowance for what is
  really a refused credential or a broken egress path. The probe gauge is
  what separates the two, exactly as it does on the panel.
- Both halves use `== bool`, which keeps the result a `1`/`0` series that
  **always exists**. Written with a plain `and`, the healthy case is an
  empty vector, and alerting cannot tell an empty vector from an exporter
  that stopped publishing. As written, an absent series means the exporter
  is gone and surfaces as `NoData` -- a different fault, kept under its own
  name.

The rule is annotated with `__dashboardUid__` / `__panelId__`, so its state
renders on the *Upstream pull budget left* panel of the cache-health
dashboard rather than only in the alerting UI.

**No contact point is provisioned.** The rule routes to Grafana's default
notification policy, and with no SMTP configured, delivery is a no-op that
logs a send failure when it fires. The rule still earns its place: it turns
a number somebody has to notice into a condition with a state, a start
time, and history. To wire real delivery, add a `contactPoints:` block and
a `policies:` block to the same file -- nothing else has to change.

<a id="42f6b05f-001d"></a>

### Loki + Alloy boot-order traps

`runcmd` brings Loki and Alloy up explicitly (not just relying on
the debs' enable-by-default postinst). The migration follows [Grafana's Promtail migration guide](https://grafana.com/docs/alloy/latest/set-up/migrate/from-promtail/).
Before starting Alloy, stop and disable any existing Promtail service. Copy
`/var/lib/promtail/positions.yaml` once to
`/var/lib/alloy/promtail-positions.yaml`, owned by `alloy:alloy`; each file source
imports those legacy offsets on first startup. Subsequent restarts use Alloy's
own storage under `/var/lib/alloy`. Keep that storage to avoid replay. The source
jobs remain `squid`, `squid_loopback`, and `zot`; timestamps come from the log,
`/metrics` self-scrapes are dropped, and zot background records are retained.
The loopback diagnostics port remains 9080. Existing guests require applying this
migration or rebuilding from the updated seed; changing the repository alone
does not replace their running pool aggregator.

Three traps to respect:

- **Restart after the `proxy` group exists.** The Alloy drop-in
  declares `SupplementaryGroups=proxy` so it can read
  `/var/log/squid/access.log` (which squid writes mode 0640
  `proxy:adm`). The `proxy` group lands with `squid-openssl`; if
  Alloy was started by deb-postinst before squid landed, it
  caches the old unit and logs `permission denied` on every poll
  forever. Solution: `daemon-reload` + explicit `restart` after
  packages settle.
- **Pre-create per-service state dirs.** Neither postinst reliably
  creates `/var/lib/alloy` (positions file) or `/var/lib/loki`
  (Loki's `path_prefix`). Loki crashes with
  `mkdir /var/lib/loki: permission denied` because `/var/lib` is
  `root:root` and the `loki` user can't create top-level entries.
  systemd retries 19x then gives up with "Start request repeated
  too quickly"; Alloy then silently retries `POST
  /loki/api/v1/push` forever and the Grafana panel stays empty.
  `runcmd` runs `install -d -o alloy` / `install -d -o loki`
  and `systemctl reset-failed` to clear the rate-limit.
- **Create the `zot` user BEFORE Alloy starts.** Alloy's
  drop-in lists `SupplementaryGroups=proxy zot`; on modern systemd a
  missing group either silently drops the entry (OCI "Recent 100"
  panel stays empty even once zot starts logging) or the unit fails
  to start (which also takes down the squid "Recent 100" panel
  because nothing tails `yuruna_access.log`). The zot binary
  install later in `runcmd` would create the user -- but Alloy is
  already enabled by then. Idempotent
  `id zot >/dev/null 2>&1 || useradd ...` up front.

<a id="42f6b05f-001e"></a>

## zot OCI registry

Squid catches digest-pinned blob / manifest URLs (immutable,
content-addressable) but **cannot** cache the tag-pointer freshness
check (`HEAD /v2/<image>/manifests/<tag>`) -- that's a revalidation
against upstream by definition. AWS ECR Public's anonymous quota
and Docker Hub's anonymous-pull limits both bite on those HEADs.

`zot` is OCI-protocol-aware, so it holds manifests and blobs in a form
it can serve on its own -- which is what masks the "`registry:2` returns
400 from `public.ecr.aws`" class of incident that has taken out multiple
test hosts simultaneously.

**It does not apply a TTL to a tag.** A request naming a **digest** is
answered from local storage without touching the network. A request
naming a **tag** runs the on-demand sync *unconditionally* -- before any
local-storage check, and whether the tag is already held -- because
resolving a mutable tag means asking upstream which digest it points at
now. There is no freshness window and no negative cache to shorten that,
so **N pulls of a tag cost N upstream manifest fetches**, all of them
billed where the upstream meters. See
[Keeping tag resolution off a metered upstream](#keeping-tag-resolution-off-a-metered-upstream).

Guests reach `zot` at `http://<cache-vm>:5000` and configure
`dockerd` with `registry-mirrors` (set by
`framework/guest/ubuntu.server.24/ubuntu.server.24.k8s.sh` at provision
time). Plain HTTP (no TLS) -- intra-LAN, same trust boundary as the
proxy CA the guests already trust. The `zot` binary is fetched
from GitHub releases by `runcmd` and installed only when its SHA-256
matches the value the seed pins beside `ZOT_VERSION`, or the one a host names
with `vmStart.cachingProxyZotVersion` and `vmStart.cachingProxyZotSha256`. See
[When a zot release cannot sync the lab's images](#when-a-zot-release-cannot-sync-the-labs-images).

<a id="42f6b05f-001f"></a>

### Registry routing, glob syntax, and retry budgets

The order of `registries[]` **is** the routing table, and the JSON cannot say
so itself. `zot` walks the list in file order and syncs from the first upstream
whose content filter matches the repository. When that sync fails it tries the
next matching entry, so every failed sync ends with a lookup against the
catch-all. A pull that arrives without an
`ns=` parameter -- which is every pull a `dockerd` registry-mirror sends --
resolves against whichever entry claims it first. When every entry claims `**`,
Docker Hub answers for images it never hosted, putting each `dotnet`, `flannel`
or k8s pull on the one metered budget in the lab. Docker Hub therefore stays
**last** as the `**` catch-all: still reachable for an unclaimed repository,
but only after every scoped upstream has declined.

Prefixes are **gobwas globs** where `/` is a separator: `*` stops at a path
element, `**` crosses it, and a bare name matches exactly.

`http.compat` lists `docker2s2`. zot 2.1.22 and later store a Docker manifest
as the upstream served it instead of converting it to OCI, and refuse to sync
one unless this compatibility mode is on. registry.k8s.io and
mcr.microsoft.com serve Docker manifest lists, so without it every image from
them answers HTTP 503 in under a second while `GET /v2/` stays up, and zot's
log records `docker media type requires http.compat docker2s2`. Keeping the
served form also keeps the upstream digest, so a reference by digest resolves
against the cache.

Retry budgets differ by whether a client is blocked on the path:

| Entry kind | `maxRetries` / `retryDelay` | Why |
|---|---|---|
| `onDemand` | 1 / 2s | A caller is waiting. A slow retry against an unreachable upstream spends the caller's entire response-header budget and turns a slow pull into a failed one; failing fast returns the caller to a cache that is by then warming. |
| scheduled (`pollInterval`) | 3 / 15s | Nobody is waiting on a poll. |

`mirror.gcr.io` does not implement `/v2/_catalog`, which zot must enumerate
before every periodic sync even when `content` names one exact repository.
The mirror therefore has an on-demand entry only. The explicit warm set asks
for `mirror.gcr.io/library/registry:2.8.3`, the one Docker Hub image the
workloads depend on, at the release the example workload helper pins, and
follows its `linux/amd64` and `linux/arm64` children. Kubernetes
and flannel tags also stay in that warm set, which resolves the exact versions
in use instead of polling broad, floating prefixes.

That residency is also the reason the manifest canary is labeled
**`zot resident-tag revalidation`** rather than as a reading about pulls. It
times a tag the scheduled poll keeps resident, so it walks the upstream leg and
returns in milliseconds -- including while an image the cache does *not* hold is
mid-copy and a guest is minutes into waiting for it. The canary cannot show that
state, by construction: any tag it can measure cheaply and repeatedly is one the
cache already holds. The warm-set residency counts are the reading that shows
it.

Source: **`framework/host/vmconfig/caching-proxy-service.base.user-data`.**

<a id="42f6b05f-0055"></a>

### Probing pull-through liveness needs a manifest request, not `GET /v2/`

`GET /v2/` is answered out of `zot`'s own process and returns in single-digit
milliseconds no matter how badly the pull-through path behind it is stalled,
so it cannot tell a live cache from one whose upstream leg is wedged. A
manifest request is the only request shaped like the pull it stands in for,
because resolving a tag is what re-runs the upstream sync. It must name a
**tag**, not a digest -- a digest is immutable and answered from local
storage, which is exactly why it stays fast through an outage that a tag
request would expose. The `Accept:` header has to be spelled out too: a
manifest request that states no preference gets whatever `zot` considers the
default, which for a multi-arch tag is not the index a pull actually
resolves.

A caller timing this probe should send it with no proxy in the path -- a
runtime pulls straight at the cache's registry port, so routing the probe
through the proxy would time a path no real pull takes, and the proxy
refuses `CONNECT` to that port anyway, which reads as a dead cache rather
than a routing mismatch.

The test harness applies that distinction immediately before every Kubernetes
guest entry. It requires `GET /v2/`, complete non-refused Kubernetes and CNI
counts from `/zot-meta`, and one held Kubernetes manifest through the same
`?ns=registry.k8s.io` route containerd uses. A rebuild can begin after the
cycle itself starts, so a cycle-start probe alone is insufficient. The harness
waits up to 900 seconds for the required path to settle; set
`vmStart.cachingProxyRegistryWaitSeconds` to override that bound. Other guest
types retain the optional cache behavior.

<a id="42f6b05f-0020"></a>

### Warm sets and the cold-sync reading

A tag request the cache cannot answer from storage copies the tag's index. A
platform's manifest and layers are copied when a client then asks for that
child by digest, and the client waits on that request while they copy. On a
control-plane set that can be minutes per image, against a guest step budget
sized for a warm cache -- and because containerd abandons a pull at its
response-header deadline and retries, the result reads as a bare step timeout
naming no image.

During that first tag request zot logs `skipping missing manifest blob in image
index, continuing sync with other manifests` for the children it intentionally
did not copy. That warning describes the sparse on-demand index; it does not
mean the stored index is corrupt. The following child requests populate the
platform manifests and layers and are the requests whose status determines
whether the warm completed.

`zot-prewarm.service` (timer: `OnBootSec=3min`, then every 6h) keeps those sets
resident and times every fetch. It asks for each tag and then for the tag's
`linux/amd64` and `linux/arm64` children, the platforms the lab's guests run:
a warm that asked only for the tag would hold the index and none of the
layers. The workload support image follows the fixed example-workload
contract; the dynamic guest versions are resolved instead of pinned here:

| Set | Resolved from |
|---|---|
| Workload support | The project script `tools/example-workload.sh` specifies the release for the fixed cache route `mirror.gcr.io/library/registry:2.8.3`. The upstream registry has no catalog, so it requires direct requests. |
| Kubernetes control plane | `YURUNA_K8S_MINOR` fetched from `framework/automation/yuruna-versions.sh` -> `dl.k8s.io/release/stable-<minor>.txt` -> `kubeadm config images list` run from the matching release binary |
| CNI (flannel) | `YURUNA_FLANNEL_VERSION` fetched from `framework/automation/yuruna-versions.sh` (the `releases/latest` redirect only for a versions file without that pin), then the `image:` names in the `kube-flannel.yml` that tag publishes |

Resolving through `kubeadm` itself is not indirection for its own sake:
`coredns`, `pause` and `etcd` carry tags of their own, baked into the binary and
moved on their own schedule, so a tag glob or any arithmetic on the Kubernetes
version misses three of the seven images -- and those three are then the ones
that arrive cold. Fetching the pin rather than restating it in the seed matters
for the same reason: the seed is not handed `yuruna-versions.sh` at build time,
so a version named here would be a second pin, and a second pin only announces
its staleness as a cold cache during a provisioning run. A resolution outage
falls back to the previously resolved set rather than to an empty one.

The published reading, on `http://<cache>/cache-health` and as
`yuruna_prewarm_*` gauges, has this shape (versions and timings come from
the live resolver and will differ by run):

```
Warm sets, last warmed <UTC timestamp> (versions resolved via local host service):
  Workload support image set (mirror.gcr.io/library/registry:2.8.3):
    resident                 : 1 of 1 held
      answered from storage  : 1
      copied in by that run  : 0
  Kubernetes image set (<resolved Kubernetes version>, pinned minor <YURUNA_K8S_MINOR>):
    resident                 : 7 of 7 held
      answered from storage  : 3
      copied in by that run  : 4
  CNI image set (flannel <resolved tag>):
    resident                 : 2 of 2 held
      answered from storage  : 2
      copied in by that run  : 0
  cold-sync watermark        : 611s (registry.k8s.io/kube-scheduler:<resolved Kubernetes version>)
```

The held count includes both images answered from storage and images whose
cold synchronization completed during that run. A completed cold fetch is
available to the next guest; only timeout/failed rows remain missing. The split
also preserves whether a guest arriving during the run would have waited.
An image counts as copied in when one of its platform children was missing
from storage before the run asked for it, however quickly the copy finished.
An image the cache answered with an error status is listed as
`refused (HTTP <code>)` rather than counted as a cold sync a guest will pay:
a refusal is the answer every guest gets again, and zot's sync log -- the
**Sync / upstream lines** panel of the cache health dashboard -- names its
cause.
The **cold-sync watermark** is the
slowest fetch that actually moved content at the currently resolved versions,
carried across runs and reset when a version moves. Once a set is warm every
later reading is sub-second, so the watermark is the only place the cold cost
survives. `Get-SystemDiagnostic.ps1` lifts any shortfall into the problems
summary, since every other reading on the page stays green through it. It
counts refused images from the per-image warm rows (`state="failed"`), names
their HTTP statuses from the `yuruna_prewarm_images_refused` series when the
exporter publishes it, and reports them as `REGISTRY.image-set-refused` apart
from the ones still to copy, `REGISTRY.image-set-incomplete`.

Guests warm the same way before they pull -- `yuruna_warm_refs` in the
`*.k8s.sh` scripts asks for each tag and then for the guest's own
`linux/<arch>` child by digest, prints what it waited on, and stops the run
with a diagnosable message if the control-plane set has not arrived inside
`YURUNA_IMAGE_WARM_BUDGET` (default 900s). Stopping is the point: the
alternative is spending the whole step budget on retries and failing as a
timeout that names nothing. Asking for the child is what makes the check cover
the layers kubeadm pulls next, and a refused child is reported with the
platform it belongs to (`linux/amd64 manifest HTTP 503`). Interrupted syncs
continue in the cache, so a re-run lands warm. A refusal is different, and the
guest reports it as one: an image answered with an HTTP error is not being
copied, and a re-run meets the same answer unless the cause was transient
upstream trouble.

Guests **read** the published reading rather than measuring it. The liveness
gate a guest runs first proves only that the registry process is alive, which it
stays -- in milliseconds -- however badly the pull-through behind it is stalled;
what a pull actually waits on is a manifest request, because that is what
re-runs the upstream sync. The cache times that itself and publishes the result,
so reading the page costs nothing, whereas timing a manifest request from the
guest would spend one pull from the upstream budget the whole lab shares, on
every provisioning run. The reading is advisory and never fatal -- containerd
waits a slow cache out, and the pull-progress cap bounds a genuine wedge -- so a
slow reading is not grounds to fail a run that can survive it. Its value is
having the cache's condition recorded in **that guest's** log at provisioning
time, so a pull that fails an hour later has a before-picture instead of only an
`ImagePullBackOff`.

Both the cache warming job and the guest loop send `?ns=<upstream>` -- the parameter
containerd's `hosts.toml` form sends, and the cache's only way to know which
upstream a repository belongs to. Dropping it puts the lookup on the Docker Hub
catch-all described below, spending metered quota on images Docker Hub never
served.

On-demand sync copies only the platforms a client asks for, so the warm sets
hold `linux/amd64` and `linux/arm64` and nothing else. The scheduled polls are
the exception: a poll copies every platform in the index unless its entry lists
`platforms`. Cache warming moves the copy off the path a guest is waiting on.

<a id="42f6b05f-0056"></a>

### When a zot release cannot sync the lab's images

A zot release can accept the seed's configuration under `zot verify`, answer
`GET /v2/`, and still refuse every image of a manifest format that
configuration does not allow. zot 2.1.22 did exactly that: until `http.compat`
listed `docker2s2`, every registry.k8s.io and mcr.microsoft.com image answered
HTTP 503, and every Kubernetes guest stopped at its control-plane warm pass.
Three checks catch that class of change, each as early as it can run.

**The cache tests its own release.** `zot-sync-selftest.py` syncs one probe
image per upstream the guests pull from, covering both manifest formats those
registries publish (`/etc/zot/yuruna-sync-probes.list`), through the installed
zot: the tag with `ns=`, its `linux/amd64` child by digest, then that child's
config blob. It runs when zot is installed, after every warm run, and on demand.
When zot refuses a probe, the self-test asks the upstream registry for the same
manifest. Only a refusal of an image the upstream serves is a verdict against
zot, so an upstream outage reads as no verdict rather than as an incompatible
release. zot answers HTTP 503 both when its release cannot handle an image and
when one on-demand sync failed on the way, so a refusal whose log line names no
`http.compat` mode is asked again up to three times, 15 seconds apart, and
counts only if it repeats. A probe that synced on a later attempt is listed
under `OK`. zot's own log line is quoted, including the `http.compat` mode it
asks for.

| Verdict | Meaning |
|---|---|
| `OK` | Every probe image synced. |
| `OK AFTER REPAIR` | zot asked for an `http.compat` mode the shipped configuration lacks. The self-test added it to `/etc/zot/config.json` (the original stays as `config.json.before-selftest`), restarted zot, and every probe then synced. Every rebuild repeats the repair until a release ships the mode. |
| `INCOMPATIBLE` | zot refused an image its upstream serves after the applicable rechecks and any attempted compatibility repair. Guests pulling that image cannot proceed while the refusal persists. |
| `PROBE IMAGE GONE` | The upstream no longer publishes a probe image. This says nothing about zot. |
| `NO VERDICT` | zot, or an upstream, did not answer. |

The verdict is the `zot sync self-test` line right under liveness on
`/cache-health`, the `yuruna_zot_selftest_*` series in `/zot-meta`, and the
last lines of the build's cloud-init readiness summary. From there it reaches:

- **The build.** On Hyper-V and KVM, `New-GuestVM.ps1` waits for the verdict after
  squid answers and exits 1 for `INCOMPATIBLE`, or for a zot that does not
  answer `/v2/`, printing the cache's fix
  instructions. On UTM, and for a cache built earlier,
  `operate/Test-CachingProxy.ps1` reports it.
- **Cycle start.** The registry wait before a Kubernetes guest ends at once on
  `INCOMPATIBLE` and names the release, the refused image and the mode, rather
  than waiting out `vmStart.cachingProxyRegistryWaitSeconds`.
- **The guest.** A guest whose control-plane images are refused prints the
  cache's verdict, fixes included, under its own error.
- **The diagnostic.** `Get-SystemDiagnostic.ps1` reports
  `REGISTRY.zot-incompatible` or `REGISTRY.zot-compat-repaired`.

**Fixing it without changing code** takes any one of:

1. On the cache VM (`ssh caching-proxy-service-admin@<cache>`), run
   `sudo /usr/local/bin/zot-sync-selftest.py --heal`. It adds the
   `http.compat` mode zot's log asks for, restarts zot and records the new
   verdict. By hand: add the mode to the `compat` list in the `http` block of
   `/etc/zot/config.json`, run `sudo systemctl restart zot`, then
   `sudo /usr/local/bin/zot-sync-selftest.py`.
2. Install a release that works. In `config/current/test.config.yml` on the host that
   builds the cache, set `vmStart.cachingProxyZotVersion` to its tag (for
   example `v2.1.21`) and `vmStart.cachingProxyZotSha256` to the SHA-256 of
   `zot-linux-amd64` (`zot-linux-arm64` on an ARM64 host) from that release's
   `checksums.sha256.txt`, then rebuild the cache. The VM installs the binary
   only when its checksum matches, and the self-test checks that release like
   any other.
3. Update Yuruna to a release that ships the fix, then rebuild the cache.

**Before a release ships it.** A change to `ZOT_VERSION`, either
`ZOT_SHA256_*` pin, `/etc/zot/config.json` or the probe list in the seed needs
a passing live sync. `python3 framework/tools/Test-ZotRelease.py` downloads the
specified release once to the user cache. The tool starts the release locally with
the routing table from the seed. It runs the seed self-test and records a successful
result and the input fingerprint in
`framework/host/vmconfig/caching-proxy-service.zot-qualified.json`.

The pre-commit hook
runs it whenever the seed or that record is staged; an unchanged fingerprint is
settled offline in well under a second. A release that does not qualify blocks
the commit with zot's own words and what to change, and so does a
qualification that cannot run. The release gate's `zot-qualification` row runs
`framework/runner/modules/Test.ZotQualification.Tests.ps1`, which recomputes the
fingerprint without network or Python, so a pin committed past the hook still
cannot ship.

<a id="42f6b05f-005b"></a>

### Apt index pairs self-test

`yuruna-apt-index-selftest.py` reads apt metadata through the local squid the
way a guest does. It reads the `InRelease` of each repository in
`/etc/squid/yuruna-apt-index-probes.list`, then each listed architecture's
index, and compares that index's size and SHA-256 with what the `InRelease`
lists. The probes are the repositories the guests use that publish without
`Acquire-By-Hash`: Docker's `noble` and `resolute` suites for amd64 and arm64,
and the Kubernetes repository of the minor the warm run resolved. A pair that
disagrees is read again after 30 seconds, so an origin caught mid-publish is not
reported. It runs 10 minutes after boot and every 30 minutes
(`yuruna-apt-index-selftest.timer`), and on demand with
`sudo /usr/local/bin/yuruna-apt-index-selftest.py`.

| Verdict | Meaning |
|---|---|
| `OK` | Every pair that could be read matched its `InRelease`. |
| `MISMATCH` | The cache serves an index that disagrees with its `InRelease`. Every guest of that architecture fails `apt-get update` on it. |
| `NO VERDICT` | No pair could be read: squid or every origin did not answer. |

A pair that could not be read is listed as `unverified` with its reason. The
verdict is the `apt index pairs` line on `/cache-health`, the
`yuruna_apt_index_*` series in `/squid-meta`, and the "Apt index pairs out of
step" panel of the cache health dashboard.

A `MISMATCH` that survives the re-read means one of three things:

- the origin itself published that pair, so wait for its next publish;
- no-upstream mode is serving a stored pair, so turn the switch off;
- the cache predates the [apt metadata rule](#42f6b05f-0057).
  On such a cache, purge both URLs the line names, for example
  `curl -x http://127.0.0.1:3129 -X PURGE <url>` on the VM, or let a guest's
  `apt_retry` purge them.

<a id="42f6b05f-0021"></a>

### Keeping tag resolution off a metered upstream

Docker Hub is the only upstream here that meters. Anonymously it allows
~100 pulls/hour keyed to the **egress IP**, so every guest in the lab
draws from one allowance, and the thing it counts is a **manifest fetch**
-- not bytes. A warm blob cache saves no quota at all.

Combined with zot resolving every tag request upstream, the arithmetic is
unforgiving: one image pulled by a dozen hosts on a provisioning loop
exhausts the hour on its own, while the content sits complete in local
storage the whole time. Exhaustion never reaches a client as a 429, and the
shape it *does* take depends on whether the repository is already resident.
One that is keeps serving from local storage, so the failure stays invisible
until something new is pulled. One that is not fails through the on-demand
retry budget in a couple of seconds, and zot then reports the manifest
**missing** -- a bare `404 manifest unknown`, which reads like a misspelled
image name and sends the reader hunting in the wrong place. The
timeout shape belongs to a *slow* upstream rather than a refusing one: there
zot sends no response headers until its sync resolves, so the client hits its
own header deadline first.

Five things keep that off the meter, in descending order of effect:

1. **Reference images by digest, not tag.** A digest request is answered
   from local storage with no network call -- it is the only reference
   shape that costs nothing by construction. This is a property of the
   *caller*, so it belongs in whatever names the image; the pull sites
   for the workload images live outside this repo.
2. **Scope each upstream to the repositories it really serves**, so a
   namespace-less pull resolves against its true home instead of falling
   through to the Docker Hub catch-all. Already in place; the catch-all
   stays last so an unclaimed repository is still resolvable.
3. **Route Docker Hub's own official images to an unmetered mirror.**
   Scoping (point 2) can only redirect repositories another upstream
   genuinely hosts; `library/*` is Hub's by definition, so it lands on the
   catch-all no matter how carefully everything else is scoped -- and it is
   the namespace the workloads pull hardest. `mirror.gcr.io` is a
   pull-through of Docker Hub over identical `library/...` paths, so a
   `library/**` entry ahead of the catch-all needs no repository rewriting
   and takes the largest metered consumer to zero. The limit is that routing
   is first-success, not first-match: a repository `mirror.gcr.io` cannot
   serve falls through to the catch-all and is retried against Hub, so the
   mirror keeps only the images it serves off the meter. This is a
   different move from pinning a mirror at the *caller*, which the workload
   scripts deliberately do not do -- see [Workload registry
   pull-through](#workload-registry-pull-through).
4. **Keep the health probe off the metered path.** The canary walks a
   real mutable-tag revalidation, so it must resolve against an upstream
   that meters nothing, or the probe becomes a contributor to the
   exhaustion it reports. The Docker Hub budget read is separately
   rate-limited to hourly, matching the window it describes. The corollary
   is that a green canary says nothing about the metered path, which is why
   exhaustion needs its own alert rather than a reading off the canary.
5. **A one-hour freshness floor on tag manifests** in the squid drop-in,
   which reaches the registries that answer *without* a bearer token.

Point 5 stops at Docker Hub: a shared cache may not store the reply
to a request carrying `Authorization`
unless the origin marks it public or `s-maxage`, and registries do not.
The `refresh_pattern` option that used to override this, `ignore-auth`,
is **obsolete in Squid 7** -- it still parses, emits
`UPGRADE: ... is obsolete. Remove it.`, and changes nothing. A config
review that greps only for `FATAL`/`ERROR` will not see it. So Squid
cannot be made the manifest store for a token-authenticated registry:
Squid gates and accounts, zot stores.

Token responses are excluded separately from manifest caching. Registries in the gcr.io family can advertise an authentication realm on their own hostname, so host-only exclusions would either miss the bearer response or disable caching for that registry entirely. Token-path ACLs keep credentials uncacheable while leaving the host's manifest and blob paths available.

<a id="42f6b05f-0022"></a>

### Optional Docker Hub account for the sync

`zot` syncs from the first `registries[]` entry whose content filter
claims the repository, and asks the next one only when that sync fails.
Every `onDemand` entry but one is scoped to the
namespaces that upstream really serves; `registry-1.docker.io` sits
last among them with `prefix: **`, answering for anything nothing else
claimed. (The `pollInterval` entry follows it in the file, but
it warms the cache on a schedule and never serves the on-demand path, so it
does not affect the ordering.) That ordering keeps a namespace-less pull
of a `dotnet/`, `flannel-io/`, `library/` or k8s image off Hub, whose
anonymous budget is metered per **egress IP** and shared by every guest
behind the cache.

The Hub sync can authenticate, which moves that spend onto the
account's own budget. It is optional and off by default:

- Store the Hub **account name** as the `localOSUser` of the logical
  user `dockerhub-token` in `users.yml`, and its **access token**
  under that user's `vaultKey` in the vault.
- `New-GuestVM.ps1` bakes the pair into `/etc/zot/sync-credentials.json`
  (mode `0600`, handed to the `zot` account at boot) and points
  `extensions.sync.credentialsFile` at it.
- With no account stored, the boot removes both the file and the
  config key before `zot` starts -- an empty credential is worse than
  none, because Hub answers 401 on calls the anonymous path serves.
- Only a complete pair travels. A name without a token (or the
  reverse) is dropped and the build warns.

`/cache-health` reports which budget the numbers describe --
authenticated or anonymous -- but never the account name: that page
takes no login.

<a id="42f6b05f-0023"></a>

### Upstreams that appear twice

MCR is declared twice in the zot `registries[]` block because an `onDemand`
entry serves the client-blocking path and a separate `pollInterval` entry
warms the cache with tags that would otherwise stall a cold pull. The two entry kinds
carry different retry budgets and cannot be collapsed into one.

`mcr.microsoft.com`:

1. `onDemand: true` + prefixes scoped to the MCR namespaces the lab
   pulls (`dotnet/**`, `windows/**`, `oss/**`, `powershell/**`,
   `mssql/**`) -- serves the client-blocking path. The scope is what
   keeps a namespace-less `dotnet/*` pull from resolving against the
   Docker Hub catch-all that sits later in `registries[]`.
2. `pollInterval: 6h` + tagged content for `dotnet/sdk:10.0` and
   `dotnet/aspnet:10.0` -- first on-demand sync of `dotnet/sdk:10.0`
   takes ~30 s end-to-end (skopeo walks the index, per-arch
   manifests, config blobs, disk commit) and trips the workload
   acquisition gate running `curl --max-time 30` right at the
   boundary. The scheduled cache warming keeps the two manifests
   resident so the gate returns in 0 ms and the subsequent pull
   starts streaming immediately.

`mirror.gcr.io`:

1. `onDemand: true` + `library/**` -- takes Docker Hub's official-image
   namespace off the metered catch-all. Same paths as Hub, so nothing is
   rewritten.
2. The separate `zot-prewarm` warm set requests `library/registry:2.8.3` directly.
   A second `registries[]` entry with `pollInterval` cannot do this job because
   zot starts a poll by listing `/v2/_catalog`, which this upstream answers
   with HTTP 405.

<a id="42f6b05f-0024"></a>

## macOS UTM platform notes

Apple Virtualization framework (AVF) and UTM Shared NAT introduce
several traps that the cache-VM `user-data` accounts for. These conditions apply only
to `framework/host/macos.utm/`. The same image needs no special configuration on
Hyper-V or KVM.

<a id="42f6b05f-0025"></a>

### Disable NIC TX offloads on AVF bridge

`/etc/systemd/network/10-yuruna-no-offload.link` switches off TSO,
GSO, GRO, and TX-checksum offload on every `virtio_net` interface.
Without it, the cache VM tops out at **~360 KB/s** (cwnd collapsed to
1-2 segments); with offloads off, iperf3 from a remote LAN host
measures line-rate **~941 Mbps** -- a ~120x gain.

Mechanism: with offloads on, the guest defers segmentation and
checksumming to "the NIC", but AVF's bridge path forwards onto the
host's `en0` without performing those deferred ops -- remote
receivers see invalid checksums / oversized segments, drop them,
and cubic collapses cwnd.

Two layers, both required:

- **systemd `.link` drop-in** (write-files) applies at udev rename
  time on every subsequent boot, **before** the NIC is brought up.
- **`ethtool -K enp0s1 tx off gso off tso off gro off`** (runcmd,
  first line) applies the change on **this** boot. cloud-init
  write-files runs after `enp0s1` is already up and DHCP'd, so
  udev has already processed the interface without the `.link` in
  place. Without the runcmd step, the first apt fetches
  through the proxy crawl until reboot.

The Hyper-V build of the same `user-data` does **not** include
either step -- the Hyper-V virtual NIC handles offloads correctly in
kernel.

<a id="42f6b05f-0026"></a>

### UTM Shared NAT topology

UTM's Shared mode hands out `192.168.64.0/24` with a gateway of
`192.168.64.1` (the host). Three consequences in the squid config:

- **RFC1918 ACL covers all three blocks** (`10/8`, `172.16/12`,
  `192.168/16`) so the same `yuruna.conf` is reusable across
  alternate network modes -- only the `192.168/16` entry matches on
  UTM.
- **`macos-host` `/etc/hosts` alias.** `runcmd` discovers the
  gateway dynamically via `ip -4 route show default` and appends
  `<gw> macos-host` so squid access-log triage is readable without
  hardcoding a subnet that could change.
- **All UTM VMs egress through the host's single public IP.** That
  amplifies upstream rate-limiting (`security.ubuntu.com` 429s bite
  faster than on Hyper-V where every VM may NAT through its own
  source) -- one of the reasons Squid's broader caching matters most
  on this platform.

<a id="42f6b05f-0027"></a>

### Cache-VM disk sizing for the macOS install image

`maximum_object_size 65 GB` is sized so the cache covers **every**
install image yuruna currently provisions, including the macOS
install image (~18 GB) and headroom for a 64 GB worst case
(Xcode-bundled SDKs, full Windows Server install media, full-fat
dev VM templates). Squid's `maximum_object_size` is **inclusive** --
anything strictly larger is silently not cached, so the 1 GB
headroom on top of 64 GB matters. Raising the value does not
allocate disk on its own; it only changes the rejection threshold.

<a id="42f6b05f-0028"></a>

### CA cert published over Apache without ACL

The `runcmd` step
`install -m 0644 /etc/squid/ssl_cert/ca.pem /var/www/html/yuruna-squid-ca.crt`
publishes the proxy CA at `http://<cache>/yuruna-squid-ca.crt`
intentionally **world-readable**. RFC1918 reachability is enforced
at the UTM Shared NAT network layer, not by Apache. Only the public
cert is copied; `ca.key` stays inside `/etc/squid/ssl_cert/` with
mode `600 proxy:proxy`.

**cachemgr (CLI only)** -- the `squid-cgi` (`cachemgr.cgi`) web UI was
dropped in Ubuntu 26.04 / Squid 7, so cache-manager data is read with
`squidclient mgr:<page>` on the VM instead (`info`, `utilization`,
`storedir`, `mem`, `client_list`, `objects`). Squid's `manager` ACL
allows only `localhost`.

**CLI** inside the VM:

```
sudo squidclient mgr:info | mgr:utilization | mgr:5min
sudo tail -f /var/log/squid/access.log   # 3rd-to-last field: TCP_HIT/MISS/OFFLINE_HIT
```

<a id="42f6b05f-0029"></a>

### Purging a single cached entry

The `yuruna.conf` drop-in enables the `PURGE` method for RFC1918:

```
# Inside the cache VM:
sudo squidclient -m PURGE http://<origin>:<port>/<path>

# From any RFC1918 workstation:
curl -x http://<cache-vm-ip>:3128 -X PURGE http://<origin>:<port>/<path>
```

`200` = purged; `404` = wasn't cached (safe no-op). For total wipes:
stop squid, `rm -rf /var/spool/squid/*`, `squid -z`.

<a id="42f6b05f-002a"></a>

## Access / credentials

Cloud-init creates a single `caching-proxy-service-admin` debug user (replaces the cloud
image's default `ubuntu` -- `users:` without a `- default` entry
suppresses ubuntu creation):

- **Password** -- managed by the authentication extension
  (code at
  [`framework/runner/extension/authentication/`](../framework/runner/extension/authentication/);
  the persistent vault at
  `vault/current/vault.yml`). Cross-cycle
  persistence lives in `data/runtime/yuruna-caching-proxy-service.yml`
  (host-agnostic), kept aligned with the vault as described in
  [Cache-VM password persistence](#cache-vm-password-persistence).
  The ready banner prints the path of the file holding it, never the value;
  baked into the seed via
  `chpasswd`. Expiry disabled. The first-ever rebuild on a host
  generates a fresh 10-character random password (alphanumeric first
  character, so the vault value never needs YAML quoting); subsequent
  rebuilds preserve it.
- **SSH key** -- harness public key from `data/ssh/yuruna_ed25519` via
  [Test.Ssh.psm1](../framework/runner/modules/Test.Ssh.psm1). `ssh caching-proxy-service-admin@<ip>` is
  passwordless from the host.
- **Sudo** -- passwordless (`NOPASSWD:ALL`). VM is on a private switch,
  RFC1918-only.

<a id="42f6b05f-002b"></a>

### Reaching the cache from outside the host (port 8022)

On the NAT fallback path, `Start-CacheVM.ps1` adds an
`8022 -> 22` host port forward alongside the Squid and Grafana ports.

```
ssh -p 8022 caching-proxy-service-admin@<host-lan-ip>     # -> cache VM :22
```

Port 8022 avoids colliding with the host's own SSH listener on 22.
Like ports 80 and 3000, it uses netsh portproxy and a Yuruna firewall
rule on Windows or a detached pwsh TcpListener on macOS. The runner
and host service refresh these mappings through `Add-PortForwarding`. The
macOS repair script removes the forwards and checks direct LAN access.

<a id="42f6b05f-002c"></a>

### Real client IPs in the access log: PROXY protocol on :3128 / :3129

Plain TCP forwarding NATs the source IP -- every connection through the
host shows the host's NAT-side IP (e.g. `172.24.208.1` on Hyper-V
Default Switch), obscuring which LAN client made each request.

Squid's `require-proxy-header` http_port option (Squid 6 / Noble
spelling; older docs say `accept-proxy-protocol`) parses a HAProxy PROXY
v1 line -- `PROXY TCP4 <client_ip> <bind_ip> <client_port> <bind_port>\r\n`
prepended by the forwarder -- and uses the supplied client IP for ACLs
and the access log.

Both platforms preserve the source IP, via different plumbing forced by
what each host's network stack allows.

<a id="42f6b05f-002d"></a>

#### macOS: pwsh forwarder + PROXY v1

Apple VZ Shared NAT keeps `192.168.64.0/24` behind the Mac (guests on the
same Mac reach each other directly on that bridge), so LAN clients can't
reach the cache VM directly. The Mac host runs
[`Start-ProxyForwarderWorker.ps1`](../framework/host/macos.utm/Start-ProxyForwarderWorker.ps1)
on `0.0.0.0:3128` / `:3129`, accepts each LAN client's TCP connection,
opens an upstream connection to the cache VM's `:3138` / `:3139` (Squid
binds with `require-proxy-header`), prepends the PROXY v1 line, and
bridges bytes. Squid logs the supplied client IP.

<a id="42f6b05f-002e"></a>

<a id="windows-external-vswitch-bridged-cache-vm"></a>

#### Windows: Hyper-V external switch (bridged cache VM)

On Hyper-V the userspace pwsh forwarder is **silently dropped on
inbound LAN traffic**, even with port-scope and per-program Defender
Allow rules -- confirmed by remote probing and re-probing from the cache
VM through the Default-Switch NAT. The filter sits below
`New-NetFirewallRule`'s reach (per-process Defender on Public profile,
EDR / corporate-policy overlays, or a Hyper-V WFP module -- none reliably
overridable from PowerShell). Kernel-mode netsh portproxy bypasses the
filter (which is why 80/3000/8022 work), but netsh has no PROXY-protocol
mode and rewrites the source IP at the kernel NAT.

The fix is to **bypass the host's forwarder layer entirely**: bridge the
cache VM to LAN with a Hyper-V external switch.
[`framework/host/windows.hyper-v/modules/Yuruna.Host.psm1`](../framework/host/windows.hyper-v/modules/Yuruna.Host.psm1)
supplies `Initialize-YurunaExternalSwitch`. If necessary, this function makes
`Yuruna-External` on the physical NIC for the default IPv4 route. The host keeps its
network connection through `-AllowManagementOS:$true`.
[`guest.caching-proxy-service/New-GuestVM.ps1`](../framework/host/windows.hyper-v/guest.caching-proxy-service/New-GuestVM.ps1)
calls the function each time it provisions the VM. If no NIC has a LAN route, it uses
`Default Switch`.

The cache VM then gets a real LAN IP via
DHCP; remote clients hit `<cache-lan-ip>:3128` directly -- Squid sees
real client IPs at TCP level, no PROXY protocol needed.

Constraints: a PCI-attached wired NIC works best. Two uplink classes
can't carry a bridged guest MAC -- Wi-Fi APs typically refuse frames for
MACs they didn't authenticate, and USB Ethernet adapters lack the
promiscuous/MAC-spoofing support Hyper-V bridging needs -- so on such an
uplink DHCP fails and the guest boots with eth0 DOWN; the helper
(`Test-WindowsUplinkNotBridgeable`) warns and diverts to the Default
Switch. The cache VM is on the LAN broadcast domain --
Squid's RFC1918 ACL still gates proxy use, but anyone on the LAN can
TCP-connect. Removing the bridge requires explicit
`Remove-VMSwitch -Name 'Yuruna-External'` (no auto-clean -- other VMs
may share the switch).

The wiring (per platform):

| Endpoint       | Host port | macOS VM | Windows VM | macOS forwarder  | Windows forwarder        | Notes                                                  |
|----------------|-----------|----------|------------|------------------|--------------------------|--------------------------------------------------------|
| Squid HTTP     | 3128      | 3138     | n/a        | pwsh + PROXY v1  | direct (Hyper-V external switch) | macOS: `http_port 3138 require-proxy-header`           |
| Squid SSL-bump | 3129      | 3139     | n/a        | pwsh + PROXY v1  | direct (Hyper-V external switch) | macOS: `http_port 3139 require-proxy-header ssl-bump`  |
| Apache CA cert | 80        | 80       | n/a        | pwsh (sudo bind) | direct (Hyper-V external switch) | static file -- source IP not relevant                   |
| Grafana        | 3000      | 3000     | n/a        | pwsh             | direct (Hyper-V external switch) | dashboard UI                                           |
| SSH            | 8022      | 22       | n/a        | pwsh             | direct (Hyper-V external switch) | sshd has its own client-IP logging                     |

`n/a` for Windows host port: no host-side listener on the
Hyper-V external switch path. Operators hit Grafana at
`http://<cache-lan-ip>:3000`, the cache at `<cache-lan-ip>:3128`, etc.
`New-GuestVM.ps1` prints the LAN IP on success; `Test-CachingProxy` consumes
it via `$Env:YURUNA_CACHING_PROXY_SERVICE_IP`.

The cache VM keeps both squid listener pairs regardless of platform:
`http_port 3128`/`3129` (no PROXY) for direct LAN clients and bridged
guests, plus `http_port 3138`/`3139 require-proxy-header` for the macOS
PROXY-v1 path.

Local Default-Switch guests on Hyper-V reach the cache via host routing
through the Hyper-V external switch, so they appear at squid as the host's LAN
IP. To get per-guest IP visibility, migrate them to the Hyper-V external
switch.

`proxy_protocol_access` allows PROXY headers from RFC1918 + loopback
only. The macOS host forwarder is on a private network, but the
deny-by-default posture costs nothing.

<a id="42f6b05f-002f"></a>

#### Windows fallback: Default Switch + netsh portproxy

If `Initialize-YurunaExternalSwitch` cannot bridge the uplink, the cache VM
uses the built-in `Default Switch`. The host can lack a LAN adapter.
Some Wi-Fi and USB Ethernet adapters do not support a bridge.
An existing switch can also lose its connection to the uplink.
See [Why a reused Hyper-V external switch is validated before it is handed out](network.md#why-a-reused-external-vswitch-is-validated-before-it-is-handed-out).

In these conditions, the scripts in `operate/service/` enable `netsh portproxy` again.
LAN clients use `<host-lan-ip>:3128`.
Squid records the vEthernet IP address of the host and loses the client IP address.
The runtime detection switch is
`Test-CacheVMOnExternalNetwork`, the Yuruna.Host contract function built
on `Test-CacheVMOnYurunaExternalSwitch` in
[`framework/host/windows.hyper-v/modules/Yuruna.Host.psm1`](../framework/host/windows.hyper-v/modules/Yuruna.Host.psm1).

<a id="42f6b05f-0030"></a>

#### Windows: App Execution Alias self-heal (latent)

`Add-PortForwarding` in
[`framework/host/windows.hyper-v/modules/Yuruna.Host.psm1`](../framework/host/windows.hyper-v/modules/Yuruna.Host.psm1)
corrects the firewall rule if `Get-Command pwsh` returns a Microsoft Store App
Execution Alias. After the userspace forwarder starts pwsh, the function reads
`(Get-Process -Id <pid>).Path`. It uses the actual program path in the rule. The
Hyper-V external switch does not use this forwarder on Windows.

Implementation:
* macOS -- `-PrependProxyV1` on
  [`Start-ProxyForwarderWorker.ps1`](../framework/host/macos.utm/Start-ProxyForwarderWorker.ps1),
  wired through `-ProxyProtocolPort` on `Add-PortForwarding` in
  [`framework/host/macos.utm/modules/Yuruna.Host.psm1`](../framework/host/macos.utm/modules/Yuruna.Host.psm1).
* Windows -- `Initialize-YurunaExternalSwitch` and
  `Test-CacheVMOnYurunaExternalSwitch` in
  [`Yuruna.Host.psm1`](../framework/host/windows.hyper-v/modules/Yuruna.Host.psm1),
  exposed cross-platform via the `New-ExternalNetwork` /
  `Test-CacheVMOnExternalNetwork` contract functions, consumed by
  [`guest.caching-proxy-service/New-GuestVM.ps1`](../framework/host/windows.hyper-v/guest.caching-proxy-service/New-GuestVM.ps1)
  and by the Windows branches of
  [`Start-CacheVM.ps1`](../operate/service/Start-CacheVM.ps1),
  [`Start-TestRunner.ps1`](../operate/Start-TestRunner.ps1), and
  [`Start-HostService.ps1`](../operate/service/Start-HostService.ps1).

The console password isn't a secret: Squid's `http_access` ACL restricts
proxy use to RFC1918. The VM is most often debugged before cloud-init
finishes (Apache, Squid, Grafana, Prometheus all install over apt) --
console fallback via `vmconnect` is the normal path during that window.

<a id="42f6b05f-0031"></a>

## Management

The cache VM is independent of the test harness -- **not** created or
destroyed by [Start-TestRunner.ps1](../operate/Start-TestRunner.ps1).

The bring-up script starts the host service before creating the guest.
Status startup holds an exclusive file handle and releases it in `finally`,
including when the operation is canceled. A `held-elsewhere` startup error
means that handle is still held; the lock file's existence alone does not
prevent startup. Use the reported lock path with `lslocks` or `lsof` on Linux
to identify the holder, and let an active startup finish. Do not delete a held
lock file: recreating it can allow two launchers to run concurrently.

An older launcher interrupted in an interactive PowerShell session can leave
its handle open until that session exits. A module reload can also make a
lock held by that same process appear to be held elsewhere. After confirming
that no startup is still active in that session, exit it normally and retry
from a fresh PowerShell session.

<a id="42f6b05f-0032"></a>

### Windows Hyper-V

- Start/Stop: `Start-YurunaVM yuruna-caching-proxy-service` / `Stop-YurunaVM yuruna-caching-proxy-service`
- Delete: `Stop-VM -Force; Remove-VM -Force`, then delete
  `<HyperVVHDPath>\yuruna-caching-proxy-service`.
- Auto-start on host boot: `Set-VM yuruna-caching-proxy-service -AutomaticStartAction Start`

<a id="42f6b05f-0033"></a>

### macOS UTM

- Start/Stop: `utmctl start yuruna-caching-proxy-service` / `utmctl stop yuruna-caching-proxy-service`.
- Delete: stop, right-click -> Delete in UTM, then
  `rm -rf ~/.yuruna/guest.nosync/yuruna-caching-proxy-service.utm`.

<a id="42f6b05f-0034"></a>

### Both hosts

- Clear cache (wipe objects, keep VM):

```
ssh caching-proxy-service-admin@<cache-ip>
sudo systemctl stop squid && sudo rm -rf /var/spool/squid/* && sudo squid -z -N
sudo systemctl start squid
```

- Reload config: `sudo squid -k reconfigure` inside the VM.
- Watch hits/misses: `sudo tail -f /var/log/squid/access.log`.

<a id="42f6b05f-0035"></a>

### The management service (`:9310`)

Since the VM became the `caching-proxy-service` extension area it runs a small
management daemon beside squid, and most of what used to need an SSH session is
a request:

```
curl -s http://<cache-ip>:9310/api/status     # squid summary, both switches, zot
curl -s http://<cache-ip>:9310/api/switches   # just the switch state
```

Reads are open on the trusted LAN, like every other Yuruna service's read
surface, to a request that names the VM in its `Host` header by an address, its
hostname, `localhost` or a name the building host configured (its
[`vmStart.serviceHostnames`](test-config.md#42b11c32-0015) and the names in its
`vmStart.cachingProxyIPAddress`, `repositories.mirror.url` and
`pool.configurationRepositoryUrl`). Any other name is refused with `421`, including on
the routes Apache forwards here from port 80 with the caller's own `Host`
(`/landing` and the git mirror's), so a host that reaches the proxy by a name
the building host did not list loses the mirror's resolve route and falls back
as its `repositories.mirror.mode` says. The two switches are the write surface
and take the internal authentication key as a bearer:

```
curl -s -X POST http://<cache-ip>:9310/api/switches/offline \
  -H "Authorization: Bearer $(sudo cat /etc/yuruna/internal-auth.key)" \
  -H 'Content-Type: application/json' -d '{"on":true}'
```

The daemon writes the same `conf.d` drop-in and runs the same
`squid -k reconfigure` an operator would, so a switch flipped through it and one
flipped by hand are the same change -- there is no second state to reconcile.
When squid refuses the reconfigure, the offline drop-in goes back to what squid
is running, so the switch never reads "on" over a squid running without it.
Every switch request is logged with its source and outcome
(`journalctl -u caching-proxy-service`), because either switch makes every
guest's downloads fail lab-wide.
It also beacons, which is what puts the proxy in the dashboard's **Extension
hosts** row rather than being the one service the pool could not see.

The daemon can also run on a different host in a read-only mode; see
[Running the caching proxy from another host](extensions-api.md#42fffc2c-000e)
for what that costs and the one squid ACL it needs.

<a id="42f6b05f-0036"></a>

## HTTPS caching

Shipped on Hyper-V, UTM, and Ubuntu KVM. A second squid listener on `:3129`
performs **SSL-bump** -- terminates TLS with a locally-generated CA,
caches plaintext bodies through the same `refresh_pattern` and
`offline_mode` pipeline, and re-encrypts with a per-SNI leaf cert minted
on the fly. Guests that trust the CA get cached HTTPS apt traffic; the
rest stays on `:3128` with CONNECT tunneling (no caching).

<a id="42f6b05f-0037"></a>

### Key / cert material

The CA belongs to the host that builds the proxy. `Get-YurunaProxyCA` creates it once in
that host's private state (`~/.yuruna/host-repair/caching-proxy/bump-ca.pem` and the
owner-only `bump-ca.key`), and every proxy build seeds it through the protected seed media;
cloud-init installs it and deletes the seeded key copy. A rebuild therefore keeps the root
every guest and host already trusts. When upgrading a proxy whose CA exists only in
the VM, both the service entry point and the direct platform builders retrieve its
certificate and matching private key through the existing harness SSH connection
**before removing the VM**. The address comes from the local hypervisor, never
from discovery of another host's proxy. Failed reads, mismatched pairs, expired
certificates, and partial host storage preserve the VM and require recovery of
the existing pair. An already owned pair takes precedence and is never replaced.
A seed that carries no CA (one rendered by an older builder) still makes
cloud-init generate one on first boot, idempotently:

| Path                                 | Contents |
|--------------------------------------|----------|
| `/etc/squid/ssl_cert/ca.key`         | 2048-bit RSA key, `proxy:proxy 600`. Seeded from the builder's private state. |
| `/etc/squid/ssl_cert/ca.pem`         | Self-signed CA (10 years). CN: hostname + UTC timestamp. |
| `/var/lib/squid/ssl_db/`             | `security_file_certgen` DB of per-SNI leaves. |
| `/var/www/html/yuruna-squid-ca.crt`  | Public cert, served by Apache. |

Public cert published at `http://<cache-vm-ip>/yuruna-squid-ca.crt`.

<a id="42f6b05f-0038"></a>

### Guest trust flow

All three hosts pre-fetch the cache CA and embed it in the seed. UTM Shared
NAT differs only in addressing: a guest is given the cache VM's recorded
`192.168.64.x` address and reaches it directly on the vmnet bridge (the host
forwarder serves only remote LAN hosts); bridged guests use the cache address.

**Host pre-fetch + base64 in seed:** each Ubuntu Server builder derives the
cache host from the resolved proxy URL and calls the shared CA helper. It
fetches the CA from the cache's HTTP endpoint, validates it as X509, and
accepts it only when it is a CA this host trusts for that address
(`Resolve-YurunaPinnedProxyCA`): the CA this host seeds into the proxies it
builds, the one pinned for it, the same one it cached
for that address before pins carried a fingerprint, or one the proxy's builder
signed. Each proxy builder signs its CA's SHA-256 with the lab's mirror
signing key, and the proxy serves that statement at
`http://<cache-vm-ip>/yuruna-squid-ca.sig.json`; a host that enrolls the
matching key in `repositories.mirror.verificationPublicKeys` verifies it, so it
never trusts a CA on first use, and a signed rotation replaces its pin. Only a
host with no key enrolled still pins the first CA it sees for an address. A
CA the host does not trust is not seeded: the builder stops with exit code 65,
which the runner records as `source_integrity`, including the refusal reason,
proxy address, expected and fetched fingerprints, and enrolled-key count.
If that count is zero despite configured keys, look for
`YURUNA_PROXY_CA_KEY_LOAD_ERROR` in the builder output. It identifies the
configuration path and whether reading, importing the key validator, or key
validation failed, without recording configuration values. The CA loader
uses the exported mirror-key validator across a module boundary; fresh-process
tests exercise real configuration loading as well as signature verification.
Keep the existing pin when repairing a rotation. On the **proxy builder**, run:

```powershell
pwsh -NoProfile -File operate/service/Start-CacheVM.ps1
```

The lab wrapper uses the same recovery by default:
`pwsh operate/lab/Start-Syzygy.ps1`. No recovery argument is needed. Both entry
points rebuild the cache and attempt to enroll its signing key on every
discovered host. Unavailable hosts remain pending with per-host diagnostics;
they do not prevent a working proxy or the remaining lab services from starting.
An empty inventory is reported while the first hosts register. Invalid CA
statements still stop startup without changing host trust.

The proxy launcher's `RepairPoolCaTrust` switch defaults to true and forces a
full rebuild, including when the current proxy is healthy or
`-ForceRebuild:$false` is supplied. Recovery uses the current builder and seed
to publish the signed CA statement. Explicitly supplying `-RepairPoolCaTrust`
also requires complete enrollment and a nonempty inventory; automatic recovery
does not turn every remote host into a proxy startup prerequisite. To retain
adopt-if-healthy startup, explicitly pass `-RepairPoolCaTrust:$false` to the proxy launcher: this retains
adopt-if-healthy behavior and best-effort enrollment after a full rebuild.

The rebuilt proxy reuses the CA pair from the builder and publishes its signed CA
statement. Recovery verifies this statement with the **local** export in
`data/runtime/git-mirror-public-key.json`. Recovery adds this public key to each
applicable pool host. It uses control requests for each specific host and the
existing internal authentication key on the builder. It does not get a key from HTTP.

The rebuild keeps the previous aggregator inventory in memory. Thus, recovery can
find hosts even if their cycles stopped. It skips hosts that explicitly use a
different proxy. It keeps the existing verification keys, mirror mode and URL,
repository URLs, secrets and CA pins.

Before each replacement request, the builder shows the host address and the change as
`<hostID> repositories.mirror.verificationPublicKeys: [<previous key ids>] -> [<new
key ids>]`. If a host accepts the change, it saves the original bytes under
`config/previous/test.config.yml/`.

Recovery warnings give the confirmed cause and show if the host configuration in
`test.config.yml` changed. When possible, the warnings give instructions for a retry.
An unclear response leaves the write unconfirmed. For HTTP read or write errors other
than a control refusal, the builder keeps only the status. The host service records
the cause in `data/runtime/server.err`. The warning gives this path.

The last line gives totals for hosts examined, enrolled, already enrolled, on another
proxy, in preview and with failures. Incomplete recovery causes an explicit recovery
request to fail. During automatic startup, the status stays pending. The next guest
build verifies the signed rotation and saves the new CA. Rebuild existing guests to
give them the new CA. Make sure that new cycles pass `New-YurunaVM` without exit 65.

The configuration service supplies its resolved NAS address with the credential
over mutual TLS, so guest name resolution can differ from the host's hosts file
or NetBIOS. A loopback NAS address means a share on the builder and uses the
guest's reachable host address; a remote NAS keeps its resolved address. Cache
rebuilds restart the configuration service to apply the current payload format.
`/config-fetch-pool-status` reports the selected address and mount exit code on
failure, and a failed mount does not record the credential version as current.
When the configured pool share changed, or the mounted share cannot be
identified, and the mounted one is too busy to unmount, the fetch detaches it and
reports `share-changed-unmount-failed` with `old=` and `new=`; the next fetch
mounts the configured share. When even the detach fails it reports
`share-changed-detach-failed`, and the old share stays mounted until it is
unmounted by hand.

If a host was unavailable during recovery, repeat either command above:
it rebuilds the proxy again and preserves already enrolled keys. An empty host
inventory is incomplete for explicitly requested recovery; retry after the
aggregator has discovered the hosts. Do not delete pins
or disable verification. Hosts must share the builder's internal authentication key and
have a reachable host service for remote enrollment.

Recovery stops before it changes any pool host, and the start fails while the
rebuilt proxy keeps running, when the builder's local `git-mirror-public-key.json`
does not match its key id (`proxy-ca-repair-public-export-invalid`), the served
CA statement does not verify (`proxy-ca-repair-statement-invalid`), the builder
holds no internal authentication key (`proxy-ca-repair-control-token-missing`;
the proxy build warns when it could not store one), or no earlier inventory was
kept and the rebuilt aggregator did not answer in time
(`proxy-ca-repair-aggregator-unavailable`; inside the cache VM,
`journalctl -u pool-aggregator-service -n 50` shows why). The error names the
proxy's address and the stop. `Start-Syzygy.ps1` does not print the lab
dashboard line, because pool workers cannot discover a lab whose other
services did not start. Correct the cause, then repeat the start.

If a host refuses `host-config-write` with `proof-invalid` or `proof-expired`, the
builder reads the public `/control/control-status` on that host once. It compares the
result with its own state to identify the cause in the warning. If the builder makes
and stores a new internal authentication key, `Start-Syzygy.ps1` reports this as
setup information.

For HTTP 403 refusals with a different `tokenTag`, one warning lists all applicable
hosts. The proxy can be ready while these hosts still have different keys. A retry
cannot correct this difference. The code `host-token-missing` means that the host has
no key.

For either condition, use the current lab token for each listed host that belongs to
this lab. Run `pwsh operate/lab/Register-LabHost.ps1 -LabToken <code>
-CachingProxyAddress <proxy> -RestartHostService`. Then start it again on the
builder.

If the builder key contains whitespace or a quotation mark, the proxy build excludes
the key. The proxy shows no lab token. The warning directs the operator to the vault
on the builder.

A different `hostID` indicates an obsolete inventory entry or an old identity in the
listener. Restart the listener with `pwsh operate/service/Start-HostService.ps1
-Restart`. A value of `utcNow` outside the proof interval indicates clock skew. If an
old listener lacks this route or the response is inconclusive, the warning requests a
manual comparison.

For each audience check, the listener reads the current `runtime/host.uuid`,
including after setup or host repair. Keep the proofs for each audience and all
existing CA pins.

The builder base64-encodes the CA and splices it into the seed as
`CA_CERT_BASE64_PLACEHOLDER`, and the renderer writes its SHA-256 (of the DER
bytes) into the guest's `host.env` as `YURUNA_CA_SHA256`. The download agent
receives the same CA in its seed rather than fetching it, and the pool push
pins `pool-ca.crt`, which is the same certificate, the same way. Guest
`late-commands`:

1. `printf '%s' "<base64>" | base64 -d > /target/.../yuruna-squid-ca.crt`
2. `curtin in-target -- update-ca-certificates`
3. Append the HTTPS apt proxy at the resolved proxy host's `:3129`. On UTM
   Shared NAT that host is the cache VM's own `192.168.64.x` address, reached
   directly rather than through the gateway's host-side forwarder.

An empty CA placeholder omits the explicit HTTPS apt stanza, but the seed
still sets the HTTPS proxy environment to `:3129`. Missing trust can therefore
fail certificate verification rather than send HTTPS direct. The guest retry
helper can repair trust from the host service's CA endpoint, but only
with the CA `YURUNA_CA_SHA256` names: that endpoint answers over plain HTTP, so a
fetched CA with another fingerprint, or a guest whose `host.env` names none, is
never installed. When the seeded CA is already trusted the helper leaves it, and
when installing it does not make the bump trusted it restores the anchors that
were there before. If that cannot provide a usable CA, the bumped HTTPS request
remains a diagnosed failure.

<a id="42f6b05f-0039"></a>

### Where caching actually kicks in

- **Subiquity in-install HTTPS** (kernel, firmware) -- `:3128` CONNECT,
  **not cached**. The CA isn't in subiquity's trust store; only the
  target chroot gets it.
- **Guest first-boot + post-install apt** -- HTTPS routes through `:3129`,
  bumped, lands in cache alongside HTTP content.
- **Non-apt HTTPS** (browsers, curl, snap, Go) -- clients that honor the seeded proxy environment use it. Others attempt their own routes; the seeded IPv4 egress policy rejects direct public HTTP/HTTPS while exempting loopback, private and link-local destinations.

<a id="42f6b05f-003a"></a>

### ssl_bump rules

Minimum viable: `peek step1` -> `bump all`. Squid reads the TLS
ClientHello for SNI, then intercepts. For pin-checking clients (snap,
Go HTTPS), add `acl nobump dstdomain ...` + `ssl_bump splice nobump`
**above** `bump all` rather than disabling bumping. See
`/etc/squid/conf.d/yuruna.conf`.

<a id="42f6b05f-003b"></a>

### Squid 6 parser traps

The yuruna squid drop-in encodes four FATAL-at-parse traps the Ubuntu
squid packages surface but older docs do not. The heading keeps its
`squid-6-parser-traps` anchor because the seed's `REGION` comments
link to it:

- **ssl-bump exists only in the `squid-openssl` build** (Ubuntu 26.04 /
  Squid 7.2). `at_step`, `http_port ... ssl-bump`, `sslcrtd_program`,
  and the `/usr/lib/squid/security_file_certgen` helper are all
  compiled under `#if USE_OPENSSL`; the plain `squid` package omits
  every one of them. Feed this drop-in to a non-OpenSSL binary and
  Squid FATALs at config parse, never binds 3128/3129, and cloud-init
  moves on without ever retrying the failed unit. Two symptoms, one
  cause: `FATAL: ... invalid ACL type 'at_step'` at
  `acl step1 at_step SslBump1`, and -- if that line is deleted --
  `FATAL: Unknown http_port option 'ssl-bump'` on the next line. The
  syntax is fine; the seed's `packages:` list asks for `squid-openssl`,
  but the binary answering at `runcmd` time can still be the other
  build, which is why a manual `squid -k parse` on the same VM
  succeeds minutes later. The seed therefore guards the
  **capability**, not the package name: its **first** `runcmd` item
  probes `/usr/sbin/squid -v` for `--with-openssl` and reinstalls
  `squid-openssl` when it is absent (first, because the
  `security_file_certgen` step further down needs the same build), a
  `squid -k parse` gate runs after the CA + `ssl_db` steps and before
  `systemctl enable squid`, and the post-start bind-wait attempts one
  `systemctl restart squid` before dumping diagnostics. Operator
  recovery on a VM that never bound `:3128` -- on the guest, run
  `/usr/sbin/squid -v | grep with-openssl`; no output means the wrong
  binary, so `sudo apt-get install --reinstall squid-openssl` and then
  `sudo systemctl restart squid` once the right one is in place.
- **`step1` ACL must be declared explicitly** -- Squid does NOT
  auto-define `at_step` ACLs. Without `acl step1 at_step SslBump1`,
  `ssl_bump peek step1` FATALs with `"Bungled ... ssl_bump peek
  step1"` and Squid never binds 3128/3129.
- **`dynamic_cert_mem_cache_size` is TOP-LEVEL in Squid 6** (not an
  `http_port` option). Inlining it on the `http_port` line FATALs
  with `"Bungled"`. The default 4 MB is fine; leave it unset.
- **PROXY-protocol option name changed** -- Squid 6 spells it
  `require-proxy-header`; the old `accept-proxy-protocol` (Squid 4 /
  older docs) FATALs at parse with
  `"Unknown http_port option 'accept-proxy-protocol'"`. Same
  semantics -- every connection on the port MUST start with a PROXY
  v1 (or v2) header. The `:3138` / `:3139` listeners (separate from
  `:3128` / `:3129`) exist precisely because `require-proxy-header`
  is mandatory: local NAT-shared guests that connect without one
  still need `:3128` / `:3129` open.

Always run `squid -k parse` before `squid -k reconfigure` to surface
these at deploy time rather than after a restart that fails to bind.

<a id="42f6b05f-003c"></a>

<a id="caching-proxy-service--test-harness-operator-reference"></a>

## Caching proxy operator guide

Wrappers around the cache VM: exposing it to remote clients,
pointing a test host at a remote cache, preflighting before a run.
Cache-VM concepts (setup, config, HTTPS/SSL-bump, monitoring,
credentials, `YurunaCacheContent`) are covered above.

<a id="42f6b05f-003d"></a>

### Why a separate cache VM

Back-to-back cycles hammer Ubuntu CDN endpoints
(`archive.ubuntu.com`, `security.ubuntu.com`, GitHub container
registries, k8s artifact mirrors) on every fresh-VM install. Without a
cache, a typical cycle hits 429
"Too Many Requests" responses within minutes and stretches each
install from ~2 min (warm cache) to ~30 min (live), or fails outright
when an upstream mirror rate-limits the test-lab egress IP. The
cache VM sits on the same host network as the test guests
and serves the same bytes from disk on every cycle; only the cache VM
contacts the CDN, so the test guests stay network-isolated and the
upstream rate limit applies once per cache miss rather than once per
guest install.

<a id="42f6b05f-003e"></a>

### Rebuild, adopt-if-healthy, and the bring-up lock

`Start-CacheVM.ps1` **adopts a healthy proxy** with `-RepairPoolCaTrust:$false` instead of
rebuilding it. Each run probes the existing `yuruna-caching-proxy-service` VM at
the address the host driver resolves now (running + squid `:3128` + ssl-bump
`:3129` + Grafana `:3000`; the `:80` CA cert only warns); a healthy one skips the ~15-min destroy / image /
New-YurunaVM / discovery and only re-asserts the host-side services and port maps. The
recorded address never decides on its own: DHCP can hand it to another machine,
and a recorded address that differs from the live one is reported and replaced in
the state file. Pass **`-ForceRebuild`** for a full destroy+rebuild -- do this
after a base-image or config change, since adopt is health-only and does not
re-check the image. A half-wedged proxy (any probe failure) rebuilds
automatically.

A rebuild first runs the builder with `-PlanOnly`, which checks the SSH key, the
vault password, the seed templates and the guest network without changing
anything; a refused plan stops the run before Step 1 tears the working proxy
down. The builder then runs as a child under the same wall-clock bound as the
other service builders (`YURUNA_SERVICE_VM_BUILD_TIMEOUT_SECONDS`, 90 minutes
by default): a build that outlives it has its process tree killed and the
start exits 124, so a wedged hypervisor call or download cannot hold the
bring-up lock indefinitely. A seed value the builder had to bake empty is
reported as a degraded bring-up once the proxy is ready. A stop requested
while the rebuild runs wins: the new CA is not pushed to the pool and the start
is not confirmed.

Bring-up is serialized by a drain-style **PID+StartTime lock**
(`caching-proxy-service.lock` plus a `.start` sidecar in the runtime dir) so the
destructive VM lifecycle and the host port-map writes cannot interleave -- two
concurrent `Start-CacheVM` runs, or a bring-up racing the runner's
per-cycle `Add-PortForwarding`.

The last check inside the guarded rebuild section requires a discovered cache
VM address. State publication and LAN port maps both depend on that address;
without it, a successful exit would report a ready proxy while configuring no
caching for later guests. The check belongs to the bring-up step that owns the
failure, before its success summary, so the next service step does not waste its
readiness budget on an unreachable VM. Exiting inside the `try` still runs the
`finally` lock release.

Lock identity mirrors `runner.pid` (`Test.SingleInstance`): a holder counts as
alive only if its PID still exists **and** its recorded process `StartTime`
still matches, so a reused PID cannot impersonate a dead holder. A dead or
mismatched holder is STALE and is reclaimed on the next acquire.

The stale drain alone **cannot** recover a leaked bring-up lock, hence three
further rules. A `.ps1` runs *inside* the caller's `pwsh`, so the PID a bring-up
records is the operator's long-lived interactive shell, not a short-lived child.
A run that exits without releasing leaves a holder alive indefinitely: the drain
never fires, and every later `Start` is refused with *"Another
caching-proxy-service bring-up holds the lock (PID ...)"* until that shell is
killed.

1. **Release is guaranteed, not best-effort.** The whole rebuild critical section
   in `Start-CacheVM.ps1` sits in a `try`/`finally` that releases the
   lock, so the fourteen `exit 1` error paths (image, `New-YurunaVM`, the config-service
   gate, the UTM register/start gates, the host-LAN-IP gate, the superseded-request
   and no-cache-address checks) and the adopt fast
   path's `exit 0` all release. PowerShell 7 runs `finally` when a script calls
   `exit` inside `try`, and preserves the exit code.
2. **A self-owned lock is reclaimed.** If the holder PID is *our own* process, the
   lock is a leftover from an earlier invocation in this same shell, so it is
   drained (with a warning) and the acquire proceeds instead of waiting out the
   timeout. This is safe because one `pwsh` process never holds two bring-up locks
   at once -- the runner's `portmap` hold is `try`/`finally`-scoped and never starts
   a bring-up inside its window.
3. **An abandoned lock ages out.** A lock whose `acquiredAtUtc` is more than **6 h**
   old is drained with a warning naming the age and the recorded PID -- the case a
   *brand-new* terminal hits, where the recorded PID belongs to some other shell
   that is still alive. The ceiling cannot fire during a legitimate slow rebuild:
   the bounded phases total ~36 min (20 min for the VM's IP + 15 min for squid on
   KVM; 15 min of MAC/ARP discovery on UTM), leaving >5 h for the only unbounded
   phase, the ~600 MB base-image fetch. A missing or unparseable `acquiredAtUtc`
   means the age is unknown, and an unknown age never drains.

**If you see the refusal, run `Stop-CacheVM.ps1`** -- its first
step clears an abandoned bring-up lock (stale, self-owned, or past the age
ceiling) and then tears the service down, so the next `Start` runs clean. A
genuinely live rebuild in *another* process is reported and left alone: the reset
warns and keeps its lock rather than stealing it out from under a real rebuild.

Two hold profiles share the one lock, distinguished only by their timeout:

| Role | Typical hold | Timeout behavior |
| --- | --- | --- |
| `rebuild` (`Start-CacheVM`) | ~15 min | Bounded wait, long enough to absorb a runner's sub-second port-map hold; a live holder still there past the bound means fail-fast. |
| `portmap` (runner `Add-PortForwarding`) | ~1 s | Try-once (`TimeoutSeconds 0`). If a rebuild holds the lock, the runner skips this cycle's port map -- the rebuild owns the maps and the cache is down mid-rebuild anyway -- and re-applies on the next cycle. |

The adopt-or-rebuild decision itself is a pure function over the cache VM's
state, its live address and a health probe at that address, wrapped by a thin
I/O layer that resolves `Get-VMState` / `Get-VMIP` / `Read-CachingProxyState` /
`Invoke-CachingProxyServiceProbe` at call time behind `Get-Command` guards, so the
decision stays testable without a VM.

<a id="42f6b05f-003f"></a>

#### yuruna-external bridge bring-up (KVM, Step 1.5)

libvirt's NAT `default` network keeps the cache VM host-only
(192.168.122/24 behind masquerade), so `Start-CacheVM` promotes it
to the bridged `yuruna-external` network. `New-YurunaExternalNetwork` is
idempotent and self-healing: if the network exists it ensures started +
autostart, verifies the backing bridge still has its LAN uplink, and heals
or rebuilds the bridge if not (a brief flap, announced by Step 0's plan).
The step runs unattended (`-Confirm:$false`) because Step 0's
`Get-YurunaExternalNetworkPlan` already showed the operator the full
host-networking impact and rollback recipe.
`YURUNA_EXTERNAL_BRIDGE_SKIP=1` short-circuits it for the host-only path.

<a id="42f6b05f-0040"></a>

### Cache VM sizing

The cache VM is built with **8 GiB RAM** by default, and with **12 GiB**
on a Syzygy host (`Start-CacheVM.ps1 -Lab`, which `Invoke-YurunaSetup.ps1`
passes for a `lab` setup type). The sizes are matched explicitly across
Hyper-V, macOS UTM, and Ubuntu KVM, so a cache rebuilt on any host has the
same headroom.

The default is the smaller pairing because the ordinary host runs this VM
beside the stash, the download agent and its own test guests, and every
gigabyte here is one those guests cannot have. A Syzygy host's cache answers every
machine in the pool, so its hot set is worth more of the host. Using the larger profile
on a standalone host leaves less memory for the test guests. Using the smaller
profile on a Syzygy host only shrinks the in-RAM hot set. The on-disk
`cache_dir` is untouched, so a memory miss still lands on local disk instead
of the network.

RAM and `cache_mem` are one inseparable pair, resolved together by
`Get-CachingProxyMemoryProfile` and passed to the builder together. Swap is
masked in the guest, so an over-subscribed `cache_mem` is an unrecoverable OOM
rather than a slowdown -- moving one without the other is the failure this
pairing exists to prevent.

This is a DEDICATED cache VM (squid and the zot OCI pull-through registry
are its only top-priority workloads), so the memory budget is sized around
those two rather than the other way around. Per the
`framework/host/vmconfig/caching-proxy-service.base.user-data` tuning, Squid's `cache_mem`
is **3 GB** by default and **7 GB** on a Syzygy host. Empirically Squid's RSS runs
~1 GB above `cache_mem` (sslcrtd children + connection buffers + in-RAM hot
objects), so those imply ~4 GB and ~8 GB of Squid RSS respectively.

What the two pairings hold constant is the headroom above that resident set,
not a proportion of the VM: both leave **4 GB** -- 2 GB for zot, which handles
the Docker Hub manifest HEADs Squid cannot and peaks at ~500 MB during heavy
parallel pulls, and ~2 GB for the rest of the stack (apache, grafana,
prometheus, loki, alloy, squid-exporter, caching-proxy-parser-service,
kernel, page cache). 3 GB in 8 GB and 7 GB in 12 GB are 37 % and 58 % of their
VMs, so a third pairing has to satisfy the headroom arithmetic rather than
carry a percentage across.

The shared service builders assign half the host cores, rounded down, with
a four-vCPU floor; ARM64 Hyper-V caps that allocation at two. Caching is
I/O- and memory-bound, so raising the vCPU count without raising RAM
wouldn't help. If you tune `cache_mem` upward, raise the VM total
proportionally.

<a id="42f6b05f-0041"></a>

### Cache-VM password persistence

The cache VM's `caching-proxy-service-admin` password must survive rebuilds
on any host. The vault (external-auth simulation) persists across cycles,
but the password also lives in `<track>/yuruna-caching-proxy-service.yml`
(host-agnostic, under the framework's status/runtime dir, managed by
`Test.CachingProxy` / `Read-`/`Save-CachingProxyState`). The runtime state
file is the source of truth: if it has a value, `Set-Password` rewrites the
vault entry from it before `Get-Password` reads it back. This keeps the
runtime state file and vault aligned even if they ever diverge (e.g. the
vault is rebuilt from scratch or the state file is restored from a backup),
and keeps the authentication extension generic -- it never sees the runtime
state path; the host-specific `New-GuestVM.ps1` bridges the two. The same track
file is shared by all hosts, so a cache VM rebuilt by any host hands the
same credentials to the harness.

Order of operations in every caching proxy `New-GuestVM.ps1`:

1. If the runtime state file has a password, `Set-Password 'caching-proxy-service-admin'` from it.
2. `Get-Password 'caching-proxy-service-admin'` returns either the rehydrated value or a fresh
   random one (first-ever install).
3. Write the value back to the runtime state file (idempotent on rebuild).

The Grafana `admin` password does not persist. Each build mints a new one and
seeds it in `/etc/yuruna/grafana-admin.env` (mode 0600, root), which the
`grafana-server` unit reads through `EnvironmentFile=`; Grafana applies it when
it creates its database at first start. The builder records it with
`Set-Password 'caching-proxy-grafana-admin'` after the seed renders and before
it removes the old VM, and a failed write stops the build there. Run on its own,
the builder then leaves the old VM running. A rebuild through
`operate/service/Start-CacheVM.ps1` does not: that script removes the
VM in its Step 1, before the builder runs. The vault keeps the value the write
replaces as `previousPassword`.

<a id="42f6b05f-0042"></a>

<a id="cache-vm-nas-and-config-service"></a>

### Cache VM NAS and configuration service

Every caching proxy `New-GuestVM.ps1` bakes the same three credential surfaces
into the seed, resolved on the host at VM-creation time:

- **networkStorage pool (ypool-nas) service replication** -- the
  `networkUser` credential name, the share path (unix form), and this
  host's id, so the proxy can rsync its observability data to the NAS.
  `REPLICATE` stays `false` unless the networkStorage pool is configured
  AND `networkUser` has a vault password, so an empty credential is never
  baked. `networkUser` is the single NAS account used for every storage
  connection (host drain + guest mount alike). The NAS password itself is
  NOT baked -- it is served at runtime by the configuration service
  (`/v1/nas/pool`) and written by `yuruna-config-fetch`, so a rotated NAS
  password reaches a running VM without a rebuild; the service's own
  vault gate returns 503 (no replication, self-healing) until the
  operator sets the password.
- **Pool push-ingest shared bearer** -- the internal authentication key
  gating the aggregator's `POST /ingest`, baked to
  `/etc/yuruna/internal-auth.key`. It is read from the vault's
  `internal-auth-key` entry (the older `lab-auth-token` and the legacy `pool-auth-token` entries are also
  accepted, so hosts holding one keep working); when the building host's
  vault has none of the three, `New-YurunaVM` mints and stores a random `internal-auth-key`
  first, so a proxy is never built with an empty token. An empty-token
  proxy (no control proofs minted, `/ingest` refused with 503, "Lab
  token" tile "off") remains diagnosable but is a failure state, not a
  normal early state.
- **configuration service mTLS materials** -- a per-VM client leaf minted by
  THIS host's configuration service CA, baked with the CA cert + service port so the
  cache VM fetches the ypool-nas credentials at boot AND hourly over mTLS
  (its helper also handles ystash-nas, which the seed does not enable),
  so a rotated NAS password reaches the running
  VM without a rebuild. The client leaf chains to this host's CA, so the
  service serves ONLY this host's VMs.
  PEMs are baked base64 so they survive the cloud-init `write_files`
  block scalar (`encoding: b64`).

Values containing a single quote (share path / user) or a newline / quote
(token) are refused with a warning instead of baked -- they would
unbalance the guest's single-quoted, sourced `/etc/yuruna/ypool-nas.env`
or corrupt the baked token file and the runner's bearer header.

<a id="42f6b05f-0043"></a>

### Serving remote clients

A cache VM on Hyper-V Default Switch or UTM Shared NAT is only reachable
from its own host. To let a different LAN machine use it,
[Start-CacheVM.ps1](../operate/service/Start-CacheVM.ps1) forwards the VM's
ports onto the host's interfaces: `:3128` (HTTP + HTTPS CONNECT), `:3129`
(ssl-bump), `:80` (Apache + CA cert), `:3000` (Grafana), `:9302` (parser live
tail), `:9400` (pool aggregator) and `8022 -> 22` (SSH).

**Windows Hyper-V** (elevated PowerShell):

```
cd $HOME\git\yuruna\operate\service
pwsh .\Start-CacheVM.ps1
```

`Add-PortForwarding` issues `netsh interface portproxy add v4tov4`
per port and adds a matching `Yuruna-CachingProxyAddress-Port-<N>` inbound
firewall rule. Without elevation the portproxy/firewall calls are
skipped with a warning and the cache stays reachable only from guests
on the Default Switch.

**macOS UTM** -- run it **unelevated**:

```
cd ~/git/yuruna/operate/service
pwsh ./Start-CacheVM.ps1
```

Binding `:80` needs root, and the script asks for it itself (one
`sudo` prompt, scoped to that forwarder). Do **not** run the whole
script under `sudo`: root has no GUI login session, so registering the
bundle with UTM, `utmctl`, and the dialog watchdog all fail, and every
artifact lands root-owned where UTM cannot open it. Declining the
prompt is fine -- `:3128`, `:3129` and `:3000` still launch
unprivileged; only `:80` is skipped, with a warning, leaving the remote
CA-cert download unavailable.

Remote clients point at `http://<host-lan-ip>:3128` (apt) or
`http://<host-lan-ip>/yuruna-squid-ca.crt` (CA).

**Squid ACL** accepts only RFC1918 sources (`10/8`, `172.16/12`,
`192.168/16`). Public-IP clients stay denied even if firewall + portproxy
let the packets through. Not an open internet proxy.

<a id="42f6b05f-0044"></a>

### The bare :80 redirect, and what must not be redirected

`http://<cache>/` -- the address an operator types from memory, and where every
status page's **Dashboards** link points -- serves the lab dashboard:
an index of the Grafana dashboards and the extension services, each linked only
where it is actually reachable. Unconfigured it answers with Ubuntu's stock
apache2 placeholder, which says nothing about this VM.

The page is built by the caching proxy management daemon
([`lab_dashboard.go`](../framework/runner/extension/caching-proxy-service/lab_dashboard.go)), which is
what lets a link's presence mean something: it asks Grafana which dashboards
exist and the aggregator where each extension service is, and renders plain
text plus "(unavailable)" for anything it cannot find. An operator hunting a
service that is down is told it is down, rather than left to infer it from a
missing row.

The read-only **Storage** section shows the NAS parent directory and
account for each of the pool, stash and images tiers. The values come
from the Syzygy host's saved settings. For example, a pool path of
`//nas/work/syzygy/macos/yuruna.pool` with LabFolder `syzygy/macos`
displays `//nas/work`. The images directory lives directly under its
share, so two labs can share images while keeping separate pool data.

Anyone who can read the lab dashboard can see these directory and account
names. The summary excludes passwords, tokens and local paths. A missing
or unconfirmed value appears as **Unavailable**. The section reports
configuration. To check whether the download agent can read the share,
see [Download agent troubleshooting](download-agent.md#4268e4cb-0014).

**It proxies, it does not redirect** (`[P]`, not `[R=302]`). The daemon listens
on `9310`, which is deliberately not in the host port-map set
(`Get-CachingProxyServiceExposedPort`), so a redirect would hand the browser an
address it cannot reach whenever this VM is behind a port map rather than
bridged. Proxying keeps the operator on `:80`, which is mapped everywhere.
`mod_proxy` and `mod_proxy_http` are enabled alongside `mod_rewrite` for this;
without them the `[P]` rule parses and then fails every request at runtime.

**The page carries no script.** What `:80` served before was a redirect straight
into a Grafana dashboard, and Grafana is a single-page application: a browser
too old to run it landed on a blank screen with nothing to say why. The landing
page is server-rendered HTML held to the same
[browser baseline](definition.md#defining-the-status-page-browser-baseline) as
the rest of the UI, so it renders on anything and names the destinations rather
than choosing one. "Yuruna cache health" is deliberately not among them -- it is
a registry-path canary the alerting rules read, not a page anyone browses to.

**Only the document root is proxied.** Every other published path on `:80`
has a consumer that needs its actual content, and each of these breaks
differently if it starts answering something else:

| Path | Consumer |
|---|---|
| `yuruna-squid-ca.crt`, the proxy CA certificate | guest provisioning fetches the CA before it can trust the proxy |
| `squid-meta`, `zot-meta` | Prometheus scrapes both by explicit `metrics_path` against `localhost:80` |
| `cache-health` | the human-readable health page, and the diagnostic that lifts its shortfalls |
| the `*-status` breadcrumbs | operator triage of what the seed reached |
| `/pool-configuration.git` | the read-only configuration store guests and the pool control service clone |

**The rule lives in `<Directory>`, not at server level.** mod_rewrite rules are
NOT inherited into `<VirtualHost>` blocks, and Ubuntu serves `:80` from the
stock `000-default.conf` vhost -- so a server-level `RewriteRule` here parses
cleanly, passes `apache2ctl configtest`, and then silently never fires.
`<Directory>` sections merge into the vhost normally, and this path is the
vhost's own `DocumentRoot`. In that context the match is relative to the
directory, which is why the empty string is the request for `/`.

**Every link the page emits is plain HTTP**, whatever scheme the daemon was
configured with. The aggregator answers both on one dual-protocol listener and
its TLS leaf is signed by the proxy CA -- which the VMs trust and an operator's
browser does not -- so an https link raises a certificate warning in front of a
redirect whose destination is a plain-http page anyway. The scheme is forced
down for the browser only; this daemon still reads the pool over whatever
`--aggregator-url` names. The dashboard's Extension hosts cell and the service
UIs' `goBaseURL` make the same choice for the same reason.

**`ProxyPreserveHost On`, so the page can build its own links.** This VM takes
its IP from DHCP, and the operator may have reached it by IP, by name, or
through a port-forward from the hypervisor host. Preserving the Host means the
daemon behind the proxy sees the address the operator actually typed and builds
every link from it; without it the backend would see `127.0.0.1` and publish a
page of links that work only for a browser running on the VM itself.

Enable `rewrite`, `proxy`, and `proxy_http` before applying the landing configuration and retain it only if `apache2ctl configtest` succeeds. Otherwise remove the landing configuration and keep Apache's ordinary file service alive: a convenience page must not take down CA cert delivery or exporter endpoints.

<a id="42f6b05f-0045"></a>

### Pinning the cache VM's IP (stable MAC + DHCP reservation)

A `Start-CacheVM.ps1` rebuild keeps a deterministic MAC derived
from the host and VM identity unless `-MacAddress` overrides it. DHCP can
still assign a different IP without a reservation. There is no reliable
way to *request* a specific IP
from DHCP across the three hypervisors (on the preferred bridged
networks the DHCP server is the LAN router, which no host API can
program), so the supported path keeps DHCP as the source of truth and
pins the *MAC* instead:

```
pwsh ./Start-CacheVM.ps1 -MacAddress 02:11:22:33:44:55
```

`-MacAddress` (accepted as `AA:BB:CC:DD:EE:FF`, `AA-BB-CC-DD-EE-FF`, or
bare `AABBCCDDEEFF`; also on each platform's
`guest.caching-proxy-service/New-GuestVM.ps1` directly) gives the VM's NIC the same
MAC on every rebuild: Hyper-V `Set-VMNetworkAdapter -StaticMacAddress`,
virt-install `--network ...,mac=`, and the UTM bundle's `config.plist`.
Create a one-time DHCP reservation for that MAC on the LAN router (or
in libvirt's `default`-network dnsmasq / macOS `bootpd` on the NAT
fallback paths) and the cache IP becomes known and stable -- a natural
fit for `vmStart.cachingProxyIPAddress` (below).

Rules of thumb:

- Use a **locally-administered unicast** address: first octet `02`,
  `06`, `0A`, or `0E`. Multicast and all-zero MACs are rejected at
  validation; a globally-unique OUI draws a warning (it can collide
  with real hardware).
- Pick a **distinct MAC per host** -- two hosts on one LAN each running
  a cache VM must not share one.
- Some Wi-Fi access points drop locally-administered MACs, the same
  limitation that already applies to bridged cache networking on Wi-Fi.

<a id="42f6b05f-0046"></a>

### External cache override

A client machine names a remote cache through two sources, resolved at
cycle start by `Resolve-CachingProxyEndpoint` (Test.CachingProxy) --
shared by `Invoke-InnerRunner.ps1` and
[Debug-TestSequence.ps1](../operate/Debug-TestSequence.ps1);
[Start-TestRunner.ps1](../operate/Start-TestRunner.ps1) and
[Invoke-ProjectCycle.ps1](../operate/Invoke-ProjectCycle.ps1) both funnel into the
former. In priority order:

1. `vmStart.cachingProxyIPAddress` in `config/current/test.config.yml` -- persistent key,
   editable on the status page (which also probe-validates it at save
   time). Probed first; wins when its squid HTTP port `:3128` answers.
2. `$Env:YURUNA_CACHING_PROXY_SERVICE_IP` -- session-scope env var, probed only
   when the config key is empty or its probe fails:

```
# Windows
$Env:YURUNA_CACHING_PROXY_SERVICE_IP = '10.0.0.5'
```

```
# macOS
export YURUNA_CACHING_PROXY_SERVICE_IP=10.0.0.5
```

The winner (from either source) is published into
`$Env:YURUNA_CACHING_PROXY_SERVICE_IP` for the rest of the cycle, so
[Start-HostService.ps1](../operate/service/Start-HostService.ps1) and every
downstream consumer route through the remote IP. Guest `New-GuestVM.ps1`
inherits the URL, fetches the CA from
`http://<remote>/yuruna-squid-ca.crt`, and configures apt with:

- `apt.proxy = http://<remote>:3128` (HTTP)
- `Acquire::https::Proxy "http://<remote>:3129";` (HTTPS body caching)

When both sources are empty -- or both fail their `:3128` probes (the
env var is then cleared) -- local discovery runs unchanged: a host
running its own cache VM falls back to it, and a host with none
proceeds without a caching proxy.

<a id="42f6b05f-0047"></a>

### Port-map dispatch by host topology

`Invoke-InnerRunner.ps1` picks one of three branches when wiring
clients up to the cache:

1. **External cache** (resolved from `vmStart.cachingProxyIPAddress` or
   `$Env:YURUNA_CACHING_PROXY_SERVICE_IP`). The remote
   exposes all its ports itself. Install VMs default to `Yuruna-External` and
   sit on the LAN, so they reach the remote IP directly via outbound
   NAT -- no host-side forwarder needed. Any leftover portproxy from a
   prior local-cache cycle is torn down so the old VM IP cannot answer
   stale proxy requests. The dashboard URL points at the remote IP.

2. **Local cache on `Yuruna-External` vSwitch** (fast path). When the
   cache VM is bridged to LAN, install VMs (which also prefer
   `Yuruna-External`) sit on the same segment and reach squid at its
   DHCP-assigned LAN IP. Squid sees real client IPs at TCP level -- no
   forwarder, no PROXY-protocol header, no portproxy. Any leftover
   `netsh portproxy` from a prior Default-Switch cycle is removed so
   it cannot silently NAT-rewrite a parallel path. The dashboard URL
   points at the cache VM's LAN IP (not the host IP -- the host is no
   longer the proxy entry point).

3. **Local cache on Hyper-V Default Switch** (fallback). Squid lives
   on the same NAT as the install VMs but does not accept LAN clients
   directly, so the runner forwards host:port -> cache:port. Default
   Switch's NAT does **not** route to LAN destinations without
   `IPEnableRouter=1` (which the runner does not toggle), which is
   why both the install scripts and the cache prefer
   `Yuruna-External` and only fall back here when External cannot be
   created (no LAN, or a not-bridgeable uplink -- Wi-Fi or a USB Ethernet
   adapter) or when the existing Hyper-V external switch has lost its uplink
   binding and is therefore declined, see
   [Why a reused Hyper-V external switch is validated before it is handed out](network.md#why-a-reused-external-vswitch-is-validated-before-it-is-handed-out).

Per-port platform divergence in branch 3:

| Concern | Windows | macOS |
|---------|---------|-------|
| Port-map atomicity | `Add-PortForwarding` replaces the forwarders the cache owns with the list it is given, so every port the host should expose for the cache must appear in every caller's list. | Per-port pidfile; callers manage subsets independently. |
| Port 80 (Apache + CA cert) | Included in the runner's list. | Included with Grafana `:3000` -- `:80` (<1024) needs root, so a root-owned forwarder from `Start-CacheVM.ps1`, the only caller that pre-caches sudo, is left running and a missing one is spawned with `sudo -n`. |
| HTTP / HTTPS forwarder shape | `host:HTTP -> VM:HTTP` / `host:HTTPS -> VM:HTTPS` via plain `netsh portproxy`. | `host:HTTP -> VM:3138` / `host:HTTPS -> VM:3139` via userspace pwsh forwarder + PROXY v1 header -- squid logs real client IPs. |

`Yuruna.Host`'s `Test-CacheVMOnExternalNetwork` is the discriminator:
on Windows it asks whether the cache VM's own vNIC sits on an
External-type vSwitch; on macOS it returns `$true` only for a readable
UTM bundle in Bridged mode, so a Shared NAT cache (as on a Wi-Fi host)
takes branch 3.

The branch-2-vs-3 decision is made upstream: a vSwitch that
fails uplink validation is never handed out as an attachment
([Why a reused Hyper-V external switch is validated before it is handed out](network.md#why-a-reused-external-vswitch-is-validated-before-it-is-handed-out)),
so a newly built cache VM lands on the Default Switch and this
discriminator reports where it landed.

On Windows, an unevaluable uplink verdict must **fail open toward
`$true`** -- a Hyper-V external switch whose uplink cannot be evaluated is
treated as bridged. The asymmetry is not stylistic. A false `$false`
sends a bridged, healthy cache down branch 3, and `Add-PortForwarding` on
Windows replaces the cache's forwarders: it tears down every netsh
mapping, firewall rule and forwarder the cache owns before installing
its own list, then
publishes a redundant NAT path in front of a cache that already has a
real LAN IP -- losing the real client IP branch 2 exists to preserve, so
squid logs the host address for every LAN client. A false `$true` costs
only a missing forwarder. The discriminator is also read from more than
one process (the runner and the host service), a second reason
not to key it on a single live probe of a value that churns while VMs
start and stop.

The "detected" word printed at startup is an ANSI OSC 8 hyperlink to
the Grafana dashboard so modern terminals (Windows Terminal, VS Code)
can ctrl-click into the caching proxy dashboard. Terminals without OSC 8
drop the escapes silently.

<a id="42f6b05f-0048"></a>

<a id="updating-the-pool-dashboard-without-a-rebuild"></a>

### Updating the Yuruna hosts dashboard without a rebuild

The proxy serves the Yuruna hosts dashboard on `:3000`. During the VM build,
cloud-init uses an embedded copy of
`framework/runner/extension/pool-aggregator-service/grafana-yuruna-hosts-dashboard.json`.
It writes this copy once to `/var/lib/grafana/dashboards/pool.json`. A running proxy
does not read the repository again. To apply a new panel label, an extension value
mapping or a corrected link, rebuild the VM.

[Sync-YurunaHostsDashboard.ps1](../operate/pool/Sync-YurunaHostsDashboard.ps1) pushes the
canonical file onto a **running** proxy instead:

```
pwsh operate/pool/Sync-YurunaHostsDashboard.ps1            # resolve the proxy and push
pwsh operate/pool/Sync-YurunaHostsDashboard.ps1 -WhatIf    # say what would happen, change nothing
pwsh operate/pool/Sync-YurunaHostsDashboard.ps1 -ProxyAddress 10.0.0.5
```

It resolves the proxy the way the runner does -- `vmStart.cachingProxyIPAddress`, then
`$Env:YURUNA_CACHING_PROXY_SERVICE_IP`, then the address this host recorded when
it built a proxy of its own -- and connects over the harness SSH key as
`caching-proxy-service-admin`, so it only works from a host that built the VM.
In the guest it rewrites `AGGREGATOR_BASE_PLACEHOLDER` to `http://<vm-ip>:9400`
exactly as cloud-init does, refuses to install anything that does not parse as
JSON, and replaces the file only after that check passes. Re-running it is free:
a proxy already serving the canonical dashboard is left untouched.

Grafana is **not** restarted. Its file provider re-reads the dashboards
directory every 30 seconds, so reload the browser tab about half a minute after
the script reports success.

**Panel heights.** `yuruna-fit-pool-dashboard.timer` owns the `gridPos.h` of the
three per-host panels on the proxy -- it sizes them to the live host count, and
the heights in the canonical file are only pre-collector defaults. A push
therefore resets them, and the timer would not correct that for up to five
minutes, so the script runs the fitter once immediately and says `FITTED:` when
it has. If the fitter is absent or refuses (an older proxy build, or an unavailable
pool aggregator), the script says so and the panels stay at the file's defaults
until the timer next fires. Because the fitter's geometry is deliberately not
compared, a proxy whose panels are correctly sized still reports "already
current" instead of being rewritten into a re-fit on every run.

**The brand banner.** The canonical file carries no banner -- it is stamped on
the proxy, from an identity only the proxy holds -- so the push stamps the
candidate too, with the proxy's own `yuruna-brand-dashboards.py` and its own
`/etc/yuruna/brand.env`, before anything is compared. Doing it in that order is
what keeps an up-to-date proxy reading as unchanged instead of being rewritten
every run, and it means the pushed file arrives already branded rather than
going without until the brander's timer next fires. A proxy with no brander
(an older build) says `BRAND-SKIPPED:` and serves the dashboard unbranded.

A **VM rebuild** is the alternative if the update fails. A rebuild is necessary if
SSH cannot reach the guest, Grafana is missing or the change affects more than the
dashboard JSON. The rebuilt proxy reads the embedded copy in
`framework/host/vmconfig/caching-proxy-service.base.user-data`. Thus, both copies
must contain identical bytes.

<a id="42f6b05f-0049"></a>

### Validating before a run

[Test-CachingProxy.ps1](../operate/Test-CachingProxy.ps1) probes every port the
runner relies on and reports PASS/FAIL/WARN -- runnable from any machine,
even without Hyper-V / UTM installed:

```
$Env:YURUNA_CACHING_PROXY_SERVICE_IP = '10.0.0.5'
pwsh operate/Test-CachingProxy.ps1
# == Summary: 6 PASS, 0 WARN, 0 FAIL ==

pwsh operate/Test-CachingProxy.ps1 -CacheIP 10.0.0.5   # ad-hoc, no env var
```

With no `-CacheIP`, the script resolves the cache in the **same order
the runner does at cycle start**, through the same
`Resolve-CachingProxyEndpoint` resolver -- so the IP it
smoke-tests is the one `Start-TestRunner.ps1` will pick. A configured source with no
reachable HTTP proxy port is reported (WARN) and the script falls back
to local discovery, exactly as the runner would; unlike the runner, it
never publishes the winner into `$Env:YURUNA_CACHING_PROXY_SERVICE_IP`
(read-only probe). `-CacheIP` bypasses resolution to probe an
arbitrary IP. Exit 1 on any required-port failure -- suitable for a
`&&` chain.

Before a cycle commits to the selected cache address, the orchestrator confirms
that its listener remains available. A newly rebuilt cache can open its ports
before the restart that applies SSL-bump configuration; a single successful
probe in that gap would pin an address that disappears during provisioning.
Kubernetes guests also require the registry readiness gate because a pinned
registry has no upstream fallback. Registry-less labs do not pay that optional
registry wait.

<a id="42f6b05f-004a"></a>

### Promoting to the host system proxy

`Test-CachingProxy.ps1 -SetHostProxy` repoints WinINet (Windows) or
networksetup (macOS) at the cache so every host-side
`Invoke-WebRequest` / `curl` / `git` flows through it. The previous
proxy state is snapshotted to `~/.yuruna/host-proxy.backup.json`.
`Stop-CacheVM.ps1` does not restore it: it wipes every host-proxy
reference with `Remove-HostProxy` and deletes the backup.

Yuruna also writes a "managed" marker (HKCU registry value on
Windows, `~/.yuruna/host-proxy.managed` on macOS) so a re-promotion
across a missing backup file recognizes the existing state as
Yuruna's own and snapshots it as clean. Without the marker, a lost
backup turns every subsequent `Stop-CacheVM` +
`Test-CachingProxy.ps1 -SetHostProxy` cycle into a self-loop, because
the contaminated snapshot keeps getting restored. `Start-CacheVM.ps1`
also clears any leftover Yuruna proxy state at startup, so a fresh
provision never inherits a stale `ProxyServer` from a prior cycle.

<a id="42f6b05f-004b"></a>

### In-process proxy env var hygiene at provision time

`Start-CacheVM.ps1`'s whole job is to *bring up* the cache, so
every network call it makes (Save-YurunaVMImage's `Invoke-WebRequest`,
`Save-CachedHttpUri`'s no-cache fall-through, `virt-install` fetching
osinfo, `qemu-img`/`genisoimage` reaching upstream) must go DIRECTLY
to the public internet. .NET's `HttpClient` honors
`HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY` from the process
environment. If the caller's shell exports any of those pointing at
a cache IP that no longer hosts squid (stale after a
host reboot, wrong LAN, or a cache VM destroyed by
`Stop-CacheVM.ps1`), every download fails with "Network is
unreachable" -- well before the cache we're about to build exists.
`YURUNA_CACHING_PROXY_SERVICE_IP` belongs in the same bucket: downstream
discovery (`Start-TestRunner.ps1`'s remote-cache branch,
`Test-CachingProxy.ps1`) translates it into a proxy URL.

The script therefore drops `HTTP_PROXY`, `http_proxy`, `HTTPS_PROXY`,
`https_proxy`, `NO_PROXY`, `no_proxy`, `ALL_PROXY`, `all_proxy`, and
`YURUNA_CACHING_PROXY_SERVICE_IP` from THIS process and its children. The
user's shell is untouched -- anything they exported for OTHER scripts
(later runs of `Start-TestRunner.ps1`, `Test-CachingProxy.ps1` with
the remote-cache env fallback) is still set in the next shell. Step 1's
`Remove-HostProxy` handles the persistent OS-level state (WinINet
registry, `/etc/environment`, `networksetup`); this in-process gap is
what `Remove-HostProxy` cannot reach. The behavior is uniform across
ubuntu.kvm / windows.hyper-v / macos.utm -- all three run the same
.NET `HttpClient`.

<a id="42f6b05f-004c"></a>

<a id="migrating-to-a-replacement-cache-vm"></a>

### Cache VM migration

How to replace the cache VM (host retirement, resize, newer base
image) without ever serving clients from a cold cache.
[Move-SquidCache.ps1](../operate/service/Move-SquidCache.ps1) builds a
temporary parent-child Squid hierarchy -- the NEW cache fetches its
misses from the OLD cache's warm store at LAN speed -- and later tears
it down and retires the old VM. Short link:
<https://yuruna.link/42f6b05f-004c>.

<a id="42f6b05f-004d"></a>

#### Why migrate warm

A cold cache re-fights the battle the cache VM exists to win: 429
rate limits stretch a ~2 min warm install to ~30 min or fail it
outright (see [why a separate cache VM](#why-a-separate-cache-vm)).
Warming the new cache from the old one keeps every hot object served
from disk on the LAN, and only true misses go to the origin -- once,
from one VM.

<a id="42f6b05f-004e"></a>

#### How it works

```
[ client ] --> [ NEW cache (miss) ] --tls :3130--> [ OLD cache (hit or origin) ]
```

`-Start` writes one drop-in file on each VM --
`/etc/squid/conf.d/yuruna-migration.conf` -- and reloads squid.
`squid.conf` and the stock `yuruna.conf` are never modified, so ending
the migration is exactly "delete the drop-in, reconfigure".

On the **old** cache (the parent):

- `acl yuruna_migration_child src <new-ip>` + `http_access allow` --
  explicit admission for the child (belt-and-suspenders: the stock
  yuruna ACL already admits RFC1918 sources).
- `https_port 3130 tls-cert=... tls-key=...` -- a TLS proxy port that
  reuses the proxy CA pair as its server certificate.

On the **new** cache (the child):

- `cache_peer <old> parent 3130 0 no-query default tls
  tls-flags=DONT_VERIFY_PEER,DONT_VERIFY_DOMAIN` -- the old cache
  becomes the default parent. The link is TLS because Squid refuses to
  relay ssl-bumped `https://` requests over a plaintext peer link;
  over TLS, both the ssl-bumped HTTPS objects **and** the plain-HTTP
  objects warm from the old cache. Verification is off because the old
  cache presents its self-minted proxy CA as the server certificate --
  a lab-internal, migration-lifetime link between two VMs the operator
  controls.
- `prefer_direct off` + `nonhierarchical_direct off` -- send misses
  (including requests Squid would classify as non-hierarchical)
  through the parent instead of going direct.

If the old cache has no proxy CA pair, or `:3130` fails to come up,
the script falls back automatically to a plain `:3128` parent and says
so -- plain-HTTP objects still warm from the old cache; ssl-bumped
HTTPS objects re-fetch direct.

`-End` deletes the drop-in on the new cache (it keeps everything it
cached and goes direct from then on), deletes the drop-in on the old
cache, and runs `systemctl disable --now squid` there so the old VM is
inert and ready to power off -- even across an accidental reboot.

Every configuration write on either VM is validated with
`squid -k parse` **before** `squid -k reconfigure` (a FATAL config
error fed to a reconfigure can kill the running squid); a failed parse
restores the exact prior state of both VMs.

<a id="42f6b05f-004f"></a>

#### Prerequisites

- Control machine: PowerShell 7 and OpenSSH client 8.4+ (any machine;
  no hypervisor access needed). The script is standalone -- no harness
  modules required.
- Both cache VMs reachable over SSH with password login (`caching-proxy-service-admin`
  user by default) and sudo rights.
- VM-to-VM reachability: the new cache must reach the old cache's
  `:3128`/`:3130` **directly**. Both VMs should sit on bridged/LAN
  networks (`Yuruna-External` / `yuruna-external`); a cache behind
  host NAT (Hyper-V Default Switch, libvirt default network) is
  invisible to the other VM even when its host forwards `:3128`.
- squid active on both VMs (the script verifies this and stops if not).

<a id="42f6b05f-0050"></a>

#### Starting the copy cycle

```
pwsh operate/service/Move-SquidCache.ps1 -Start -OldAddress 192.168.68.13 -NewAddress 192.168.68.60
```

Prompts (masked) for both passwords; `-OldUser`/`-NewUser` default to
`caching-proxy-service-admin`, and `-OldPassword`/`-NewPassword` exist for scripted use.
The script then:

1. Opens SSH sessions to both VMs and probes sudo (NOPASSWD or
   password-on-stdin -- never on a command line).
2. Verifies both look like yuruna cache VMs (squid installed and
   active, `conf.d` present) and that the new VM reaches the old VM's
   `:3128` directly.
3. Checks `:3130` is free on the old cache, writes the parent drop-in,
   parse-gates it, reconfigures, and waits for `:3130` to listen
   (falling back to plain `:3128` peering if it does not).
4. Writes the child drop-in on the new cache, parse-gates it, and
   reconfigures. Any failure here rolls **both** VMs back to the state
   they were found in.
5. Verifies end to end (warn-only): an HTTP fetch through the new
   cache's `:3128`, an ssl-bump HTTPS fetch through `:3129`, and a
   check that the old cache's `access.log` shows the child.

It ends by printing the guidance to **go to the clients and switch
them to the new cache VM**:

- Harness machines: set `vmStart.cachingProxyIPAddress: <new>` in
  `config/current/test.config.yml` (or the status page's Config menu entry). That key
  is probed **first** at cycle start, and while the warm-up hierarchy
  runs the old cache still answers -- so a stale old IP persisted there
  keeps winning no matter what the env var says. Only machines whose
  config key is empty can switch via the fallback env var instead:
  `$Env:YURUNA_CACHING_PROXY_SERVICE_IP = '<new>'` (Windows) /
  `export YURUNA_CACHING_PROXY_SERVICE_IP=<new>` (macOS/Linux) -- see
  [External cache override](#external-cache-override).
- Hand-wired clients (DNS, DHCP options, WPAD, apt proxy files):
  repoint `<old>:3128 -> <new>:3128` and `<old>:3129 -> <new>:3129`.
- Validate from any client: `pwsh operate/Test-CachingProxy.ps1 -CacheIP <new>`.

Re-running `-Start` is safe: it rewrites the same drop-ins.

<a id="42f6b05f-0051"></a>

#### While the hierarchy runs

As clients use the new cache, its misses fill from the old cache and
the old cache's request rate decays naturally -- typically a few days
for the hot set. Watch the drain:

```
ssh caching-proxy-service-admin@<old>
sudo tail -f /var/log/squid/access.log
```

Both VMs also expose their Grafana dashboards on `:3000`.

<a id="42f6b05f-0052"></a>

#### Ending the copy cycle

When old-cache traffic is negligible:

```
pwsh operate/service/Move-SquidCache.ps1 -End -OldAddress 192.168.68.13 -NewAddress 192.168.68.60
```

The script then:

1. Detaches the new cache first (removes the drop-in, parse-gates,
   reconfigures, confirms `:3128` still serves) -- once the child
   forgets the parent, nothing depends on the old cache.
2. Removes the old cache's drop-in and runs
   `systemctl disable --now squid` there. An unreachable old VM is a
   warning, not a failure -- it usually means the VM is already off.
3. Prints the guidance to **go to the old VM's host and deactivate
   it** (default VM name `yuruna-caching-proxy-service`):
   - Power off: `Stop-YurunaVM` (Hyper-V) / `virsh shutdown` (KVM) /
     `utmctl stop` (UTM).
   - Tear down host-side plumbing that pointed at it (port forwards,
     host-proxy promotion): `pwsh operate/service/Stop-CacheVM.ps1` on that
     host.
   - Keep the powered-off VM for a grace period; rollback is booting
     it and `sudo systemctl enable --now squid`. Delete the VM and its
     disk once the new cache has proven itself.

Re-running `-End` is safe: already-done parts are skipped with a note.

<a id="42f6b05f-0053"></a>

#### Resilience model

- **Parse-gate + rollback.** Every write is `squid -k parse`-validated
  before `squid -k reconfigure`; on failure both VMs are restored to
  their captured prior state and the original error surfaces.
- **TLS fallback.** No CA pair on the old cache, or `:3130` never
  listens -> automatic downgrade to plain `:3128` peering with a
  warning describing the reduced coverage.
- **Bounded SSH.** Every remote command runs under a hard wall-clock
  cap and connection retries, so a half-dead session cannot hang the
  run; host keys are not pinned because cache VMs are recreated on
  recycled DHCP addresses (the same policy as the harness's SSH
  driver).
- **Idempotent phases.** Both `-Start` and `-End` can be re-run after
  any interruption.
- **Credential hygiene.** Passwords travel via a per-run `SSH_ASKPASS`
  helper (temp directory ACLed to the current user, deleted on exit)
  and via sudo's stdin -- never on a command line, never in output.

<a id="42f6b05f-0054"></a>

#### Troubleshooting

| Symptom | Likely cause / action |
|---------|----------------------|
| `SSH authentication failed` | Wrong password, or password auth disabled on the VM. |
| `cannot reach <old>:3128 directly` | One of the VMs is behind host NAT. Put both caches on the bridged network, or accept a cold start. |
| `:3130 did not come up ... falling back` | The old squid cannot open a TLS port (missing certs / build). HTTP objects still warm; HTTPS re-fetches direct. |
| End-to-end probe returned `000` (warn) | No internet egress from the lab, or squid unhealthy -- check `sudo systemctl status squid` and the VM's Grafana. |
| `-End`: parse fails after drop-in removal | The new cache's config is broken independently of the migration; the drop-in is put back and nothing is reconfigured. Fix the config, re-run. |
| Old VM unreachable during `-End` (warn) | Usually already powered off. If not intended, re-run `-End` when it is reachable. |

---

<a id="42f6b05f-0058"></a>

## Git mirror

The cache VM exposes Git smart HTTP at `/git/<owner>/<repo>.git`,
resolution at `/git-mirror/v1/resolve`, and health at
`/git-mirror/status.json` on port 80. Package caching remains independent.
Existing cache VMs keep working as package caches until rebuilt with the new
seed. Hosts can update before that rebuild: without an enrolled mirror key,
they make no mirror request and use their normal GitHub credentials. An older
proxy that lacks these routes, or a mirror that cannot answer, also falls back
to GitHub. Mirror fallback shares the operation's deadline and retains the
normal final Git attempt through the machine's credential manager or SSH agent.

Hosts default to `repositories.mirror.mode: prefer`. With an enrolled key they
ask the mirror first; the worker checks the requested GitHub ref and fetches
objects only when needed. Hosts verify its signed receipt, fetch the exact
commit, and retain that selection through configuration validation and project
checkout. A healthy mirror selection needs no direct host GitHub probe. A
successful GitHub ref query also satisfies connectivity validation; a separate
TCP failure cannot veto that observed result. SSH GitHub remotes use the same
selection policy. Other repository types keep their existing transport.

Guests use host-served code first, then the mirror, then GitHub. Fallback uses
the host-selected full commit ID; it cannot silently choose a newer branch.
Raw script downloads keep their host-supplied digest check. Legacy manual
updater calls without immutable source metadata retain their existing behavior.
See [mirror configuration](test-config.md#git-mirror) for modes, age limits,
endpoint precedence, and key encoding.

<a id="42f6b05f-0059"></a>

### Upgrade and enrollment

1. Upgrade the proxy-owning host through its normal updater or standalone
   installer, then rebuild the cache VM using its platform's existing
   `New-GuestVM.ps1`. The seed takes its source repository and full commit from that
   checkout. It reuses the vault's `github-mirror-signing-key`; a failed vault
   read never rotates or replaces the key. The optional `github-mirror-token`
   is read only when configured and present; public repositories need no PAT.
2. Run setup on the owning host. It enrolls the exported public identity for
   its own proxy, including a host whose proxy IP was already configured.
   Setup preserves a different operator-selected endpoint. Seed source and
   ISO files contain secrets; keep the seed media protected and use the builder's
   cleanup path. Never copy a signing key into a served directory.
3. Join other hosts with their existing `Sync-HostConfiguration.ps1`, naming
   the reference host explicitly. Accept the displayed old/new key fingerprints
   interactively, or supply `-AcceptMirrorKey` after verifying them for an
   unattended run. Config changes are backed up and reported before writing.
   The control-proof configuration editor and a hand edit are also valid
   enrollment paths. Mirror and pool responses cannot enroll trust.
4. Relaunch an already outer runner to activate its new pause policy. Use
   `operate/lab/Invoke-HostRepair.ps1 -Force -MaxRung reclaim` locally when an
   otherwise healthy runner must be replaced. HTTP control does not accept
   `-Force`. The clean-exit guard still applies. To resume a launch that the
   installer recorded, run `operate/lab/Start-CapturedRunner.ps1`.
   macOS launch requires the user's Aqua session.

To configure the optional GitHub personal access token (PAT), run
`operate/service/Start-CacheVM.ps1` interactively on the proxy-owning
host. Its optional Git mirror PAT prompt hides the input and automatically stores
the token in that host's vault, preserving an existing custom vault-key mapping. Use a
read-only Contents token limited to the GitHub repositories the mirror needs.
Press Enter to retain the stored token, or anonymous access when none is stored;
healthy-proxy reuse also requires `-RepairPoolCaTrust:$false`.

Entering a token requests a full cache VM rebuild to apply it, even if the same
value is already stored on the host: the running VM may hold a different value.
The prompt explains the rebuild before accepting input. Allow about 15 minutes
and a cold proxy cache, and retain your usual MAC address and other startup
options. The token never appears in command-line arguments or logs.

Setup, other automation, captured input/output and PowerShell `-NonInteractive`
skip this optional prompt. For unattended provisioning, populate the owner's
`github-mirror-token` vault entry and its nonempty `vaultKey` mapping beforehand,
then pass `-ForceRebuild` to apply a changed token to an existing VM.
`repositories.gitHubToken` is separate: it supplies direct and guest GitHub fallback
credentials, not the mirror worker's token.

For signing-key rotation, keep both verified public keys enrolled during the
transition, provision the new private key deliberately, confirm new receipt key
IDs, then remove the retired public key. Rebuilding a proxy ordinarily reuses
its existing identity. Missing trust causes origin fallback without a mirror
request; malformed trust is a configuration failure and is left unchanged.

<a id="42f6b05f-005a"></a>

### Outage behavior and diagnostics

`mirror`, `mirror stale`, `remote`, and `not applicable` appear in brackets
after each commit in host status and the pool. `mirror` means the host
accepted the mirror's signed confirmation of the selected upstream commit;
`remote` means the host successfully checked the ref directly with GitHub,
including when the mirror was unavailable. `not applicable` means mirroring is
disabled or the repository is outside its supported scope. The labels describe
verification; even a `remote` selection can fetch matching objects from
the mirror. Legacy freshness wording is displayed as `mirror fresh`. The
[dashboard Commit column guide](pool-dashboard.md#422226cb-0006) explains each
label, its saved protocol value, and where to find the fallback reason.

A stale selection uses a signed receipt within the configured age and cannot
replace a newer or unknown installed snapshot. In `fallback` mode, it also requires
a bounded direct origin attempt to fail with a transport error. Authentication,
missing refs, invalid signatures, and mismatched objects never authorize stale
content. Integrity failures retain their diagnostic even when verified origin
fallback succeeds. Setting the stale age to zero disables stale use.

A configuration refusal caused only by network failures retries after a bounded
120-to-900-second hold. Recovery polling checks required refs every 30 seconds
and can resume after connectivity recovers without a new commit. Configuration,
authentication, and integrity failures keep the ordinary failure policy.

The panel's short commit hashes are display values; source provenance is
checked against the full commit IDs installed in each checkout. An unexpected
cycle exception before its transcript opens is retained with a redacted stack
in `runtime/outer.log` on the host.

On the VM, inspect `/cache-health`, `/git-mirror/status.json`,
`journalctl -u git-mirror-worker -u git-mirror-reader`, and the mirror metrics
collected by Prometheus. Check repository registration, pending population,
last origin confirmation, queue/capacity failures, and free-space status before
rebuilding. A registry that cannot reload, so the mirror stops learning new pool
repositories, shows as `registryError` in the status document and counts in
`yuruna_git_mirror_registry_reload_failures_total`; refreshes that the queue refused
and failed weekly maintenance runs count in
`yuruna_git_mirror_refresh_admit_failures_total` and
`yuruna_git_mirror_maintenance_failures_total`. A first population can run in the background while hosts use
GitHub. Worker failure preserves published content and an interrupted mutation
must pass recovery checks before it is served again. Do not remove repository
locks, maintenance barriers, or confirmation state to force a refresh.

The mirror's Prometheus endpoint is `/git-mirror/metrics`. Outcome names in
status responses remain `local-error` and `auth-denied`; their metric-name
components use underscores, such as
`yuruna_git_mirror_checks_local_error_total`, to keep the exposition valid.
An unavailable mirror metric does not establish that host Git fallback failed.

Repository status and worker failure logs include a sanitized diagnostic:
`phase`, Git `operation`, `exitCode`, `outputLimit`, and `failure`. Use these
to distinguish a failed origin check, fetch, local repository check, or
publication step before changing credentials or rebuilding. `outputLimit`
identifies a bounded stdout or stderr capture that filled; raw command
arguments, Git stderr, and tokens are not exposed in this diagnostic. Save
the status document and the corresponding worker journal entry before
restarting or rebuilding the proxy.

The fixed failure code `git-output-wait-expired` means Git exited successfully
but the bounded wait for its output pipes expired. The existing public outcome
classification is unchanged; the diagnostic identifies the incomplete output
drain without recording arguments or stderr. It does not establish why
the pipes remained open, so retain that evidence before changing time limits.

The recent-request parser recovers from same-inode copytruncate rotation when
it observes a file shorter than its consumed offset; it discards any unfinished
old line. Rename rotation and partial appends remain supported. Numeric parse
overflow and timestamps outside the supported four-digit-year range fall back to
zero and increment the field-error diagnostic. Invalid values cannot poison the
entire JSON response. A truncate-and-regrow that completes beyond the old offset
between polls cannot be distinguished from an append by this size check.

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
