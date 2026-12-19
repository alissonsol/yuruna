<a id="caching-proxy-parser-service"></a>

# Squid access log parser

A ~500-line Go tail-server that exposes a recent-requests view from the Squid
access log. The Grafana "Recent 100 requests" panel reads Loki fed by Alloy.
Optimized for that one scenario -- no tenancy, no persistence, no
authentication, no LogQL, no plugin dependencies.

## Why it exists

The earlier panel stack (Loki + Promtail + Grafana logs panel) wedged with
the ingester rejecting pushes ("Ingester is shutting down") while the
process reported healthy by every nominal probe. A single-host,
single-source, ~25 k requests/day workload doesn't need the loki
ingester lifecycle to view its own access log.

This extension provides its own memory-only ring buffer of
the last 100 parsed lines from `/var/log/squid/yuruna_access.log`,
served as JSON + a self-contained HTML page.

## Files

| File | Purpose |
|---|---|
| `parse.go` | Standard-library logformat parser, in-memory ring, counters, and HTTP handlers. It has no build constraint, so every harness host compiles and tests it. |
| `main_linux.go` | Linux entry point and log tailer; uses `syscall.Stat_t` to detect log rotation by inode. |
| `main_other.go` | Non-Linux entry point that keeps the package buildable while refusing the Linux-only daemon at runtime. |
| `go.mod` | Standard-library-only module file. |
| `caching-proxy-parser-service.service` | systemd unit. Runs as `proxy`, read-only `/var/log/squid`, fully sandboxed. |
| `caching-proxy-parser-service.config.yml` | Extension config (single provider). |
| `caching-proxy-parser-service.contract.yml` | Extension area contract -- the schema the harness validates the config against. |
| `default.psm1` | Harness-side metadata helper. |

<a id="how-it-gets-onto-the-caching-proxy-service-vm"></a>

## How it gets onto the cache VM

The cache VM's cloud-init `runcmd` (in
[user-data](../../../host/vmconfig/caching-proxy-service.base.user-data)):

1. wgets `parse.go`, `main_linux.go`, `main_other.go`, `go.mod`, and
   `caching-proxy-parser-service.service` from the
   harness's yuruna-repo HTTP server (with the GitHub raw fallback
   the rest of the user-data already uses).
2. `go build` produces a static binary; the toolchain is the same
   `golang-go` apt package already pulled in to compile
   `squid-exporter`.
3. Installs the binary at `/usr/local/bin/caching-proxy-parser-service` (0755)
   and the unit at `/etc/systemd/system/caching-proxy-parser-service.service`
   (0644).
4. `systemctl daemon-reload && systemctl enable --now
   caching-proxy-parser-service.service`.
5. `golang-go` is still purged at the end of `runcmd` -- the static
   binary needs no toolchain at runtime.

## Endpoints

The service binds `:9302` on every interface (matching apache + grafana
on the cache VM):

- `GET /recent-requests` -- JSON array of the last 100 parsed entries,
  newest first. Fields: `ts`, `ts_iso`, `client_ip`, `status`, `bytes`,
  `method`, `url`, `ua`. `Cache-Control: no-store`, `CORS: *`.
- `GET /` -- self-contained dark-mode HTML page; auto-refreshes
  every 5 s; no external resources (works offline).
- `GET /healthz` -- a single line beginning `ok`, followed by follower
  diagnostics: `ok parsed=<N> skipped=<M> fielderr=<K> last_read=<iso|never> last_open_err=<msg|empty>`.
  `parsed`/`skipped` are the matched vs. logformat-drift line counts,
  `fielderr` counts matched lines with an unparseable `ts`/`bytes`,
  `last_read` is when a line was last read, and `last_open_err` is the
  most recent open/stat failure (empty while the log is open) -- so a
  wedged tailer is distinguishable from a healthy-but-quiet one.

## Operating notes

- Backfill on first open: scans the last 64 KB of the log so the panel
  is nonempty within ~1 s of boot.
- Logrotate handling: re-opens by inode comparison; the next post-
  rotation line lands in the ring without restart.
- Ring buffer is in memory only. A service restart starts cold; that's
  intentional -- there's nothing worth persisting for a "last 100"
  view.
- All log fields are passed as `textContent` (not `innerHTML`) in the
  HTML view; URL + User-Agent are attacker-controlled and would
  otherwise be a defacement vector.

## Verifying after install

```
ssh caching-proxy-service-admin@<cache-ip>
systemctl status caching-proxy-parser-service
curl -s http://localhost:9302/healthz             # -> begins "ok parsed=... skipped=... last_open_err=..."
curl -s http://localhost:9302/recent-requests | jq '. | length'
xdg-open http://<cache-ip>:9302/                  # the live HTML view
```

## Limits

- One log path, hard-coded default (`/var/log/squid/yuruna_access.log`)
  with a `-log` override flag for testing.
- One ring of fixed size (100).
- No retention, no aggregation, no historical view -- those still
  belong to Prometheus + Grafana.
- Parses only the yuruna logformat declared in
  `/etc/squid/conf.d/yuruna.conf`; the stock squid access.log layout
  is silently skipped.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../../../../README.md)
