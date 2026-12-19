// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 4249e093-87e3-4e2f-b895-6e2eaff07f40

package httpsrv

import (
	"context"
	"net/http"
	"path/filepath"
	"strings"
	"time"

	"pool-control-service/internal/discovery"
	"pool-control-service/internal/state"
	"yuruna.com/framework/runner/extension/extension-sdk/pool"
)

// The network scan and the hosts it discovers.
//
// A host reaches the pool's UIs by registering with the aggregator, and a host
// nobody registered is invisible even when it is sitting on the same subnet
// answering probes. The scan asks the network directly and keeps what it finds
// in this daemon's own list, so the Hosts page shows the machines that EXIST
// and not only the ones some other component was told about.
//
// Discovery never touches pool configuration: a discovered host is monitored, not
// enrolled. Putting it in a pool stays an operator's decision, made on the
// Hosts page, and the row is there for them to make it on.

// discoveredHostsFile is the discovered list's name under the state dir, beside
// the audit log and status.json.
const discoveredHostsFile = "discovered-hosts.json"

// discoveredHostsPath places the list in the state dir, or returns "" when
// there is none -- which the store reads as "memory only".
func discoveredHostsPath(stateDir string) string {
	if strings.TrimSpace(stateDir) == "" {
		return ""
	}
	return filepath.Join(stateDir, discoveredHostsFile)
}

// scanCIDR is the range this daemon sweeps: the operator's configured value, or
// the /24 around this service's own address when none was configured. Resolved
// per call rather than at launch so a service that moved subnets sweeps the one
// it is on now.
func (s *Server) scanCIDR() string {
	if c := strings.TrimSpace(s.opts.ScanCIDR); c != "" {
		return c
	}
	return discovery.DefaultCIDR()
}

// knownElsewhere lists the hosts the aggregator already monitors, so a scan can
// tell a genuine addition from a machine the pool has known all along.
//
// An aggregator that cannot be reached yields an empty set, which is the safe
// direction: the worst case is that an already-known host is added to this
// daemon's list too, and the Hosts page renders one row for it either way
// because the merge keys on host ID.
func (s *Server) knownElsewhere(ctx context.Context) map[string]struct{} {
	out := map[string]struct{}{}
	status, err := s.pool.Status(ctx)
	if err != nil {
		return out
	}
	for _, h := range status.Hosts {
		if h.HostID != "" {
			out[h.HostID] = struct{}{}
		}
		if base := strings.TrimSpace(h.HostBaseURL); base != "" {
			out[base] = struct{}{}
		}
	}
	return out
}

// tidyDiscovered runs the store's housekeeping after every scan: one row per
// machine, and nothing older than the configured TTL.
//
// After the scan rather than on a clock of its own, because both halves of the
// work are about what the scan just learned -- which addresses answered, and
// under which id -- and because a list that changes only when something looked
// at the network is a list an operator can reason about.
func (s *Server) tidyDiscovered() {
	s.discovered.Prune(time.Now(), s.opts.ScanTTL)
}

// RunDiscovery sweeps the configured range on a timer until ctx is done.
// Started unconditionally by the caller and inert when the interval is zero, so
// "how often" is one launch flag rather than a branch at the call site.
func (s *Server) RunDiscovery(ctx context.Context, interval time.Duration) {
	s.scan.RunSweep(ctx, interval, s.scanCIDR)
}

// handleScanStatus reports the current (or last) scan plus everything the page
// needs to render itself cold: the default range to offer, the sweep cadence,
// and the hosts discovered so far.
//
// Open like every other read on this service. It exposes the addresses of
// machines on the lab's own network to the lab's own network, which is what a
// scan of that network found by asking it.
func (s *Server) handleScanStatus(w http.ResponseWriter, r *http.Request) {
	progress := s.scan.Progress()
	hosts := s.discovered.List()
	if !s.gate.Authed(r) {
		progress.Found = append([]discovery.Host(nil), progress.Found...)
		hosts = append([]discovery.Host(nil), hosts...)
		for i := range progress.Found {
			progress.Found[i].Hostname = ""
		}
		for i := range hosts {
			hosts[i].Hostname = ""
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":           true,
		"scan":         progress,
		"hosts":        hosts,
		"defaultCidr":  s.scanCIDR(),
		"port":         s.opts.ScanPort,
		"sweepSeconds": int(s.opts.ScanInterval / time.Second),
		"maxAddresses": discovery.MaxAddresses,
		"storeError":   s.discovered.LastError(),
	})
}

// handleScanStart begins a scan of the requested range.
//
// Gated like every other change: it adds hosts to what this daemon monitors,
// and it points a burst of connection attempts at a network of the caller's
// choosing. Reading the result stays open; asking for it does not.
func (s *Server) handleScanStart(w http.ResponseWriter, r *http.Request) {
	var body struct{ CIDR string }
	if !decode(w, r, &body) {
		return
	}
	cidr := strings.TrimSpace(body.CIDR)
	if cidr == "" {
		cidr = s.scanCIDR()
	}
	progress, err := s.scan.Start(r.Context(), cidr, "scan")
	if err != nil {
		if err == discovery.ErrScanning {
			// Not a failure: the page asked for what is already happening, and
			// showing it that scan is a better answer than an error it would
			// have to explain away.
			writeJSON(w, http.StatusOK, map[string]any{"ok": true, "scan": progress, "alreadyRunning": true})
			return
		}
		writeErr(w, http.StatusBadRequest, err.Error())
		return
	}
	s.auditScan("scan-start", cidr)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "scan": progress})
}

// handleScanForget drops one discovered host from the monitored list. The way
// out for a machine that has been retired: without it a decommissioned address
// stays on the page until the next sweep fails to find it, and then forever,
// because a silent host is exactly what a monitored list is meant to keep
// showing.
func (s *Server) handleScanForget(w http.ResponseWriter, r *http.Request) {
	var body struct{ Key string }
	if !decode(w, r, &body) {
		return
	}
	key := strings.TrimSpace(body.Key)
	if key == "" {
		writeErr(w, http.StatusBadRequest, "key is required (a discovered host's id or address)")
		return
	}
	if !s.discovered.Forget(key) {
		writeErr(w, http.StatusNotFound, "no discovered host with that id or address")
		return
	}
	s.auditScan("scan-forget", key)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// auditScan records a discovery action in the same append-only log every configuration
// mutation lands in: what this daemon monitors is operator-visible state, and a
// row that appeared on its own needs the same trail as one somebody added.
func (s *Server) auditScan(action, target string) {
	if s.state == nil {
		return
	}
	now := time.Now()
	s.state.Record(now, state.AuditEntry{
		TimeUTC: now.UTC().Format(time.RFC3339),
		Action:  action, Target: target, OK: true,
	})
}

// hostSortKey orders the Hosts table. A host ID when there is one, the address
// otherwise, so a discovered host that could not name itself still lands
// somewhere meaningful instead of being sorted as a blank.
func hostSortKey(h boardHost) string {
	if h.HostID != "" {
		return h.HostID
	}
	return h.Address
}

// discoveredRows turns the discovered list into Hosts-page rows, dropping any
// host the aggregator already reported (matched by id, then by base URL) so a
// machine that is both discovered and registered renders once.
//
// Both maps are also written as rows are emitted, so the same two tests apply
// BETWEEN discovered hosts and not only against the registered ones: two
// entries answering at one base URL are one machine under two ids, and the
// store's order puts the newest sighting first, so the row that survives is the
// id the machine reports now. The store collapses these on its own once a scan
// confirms the address -- this is the backstop that keeps a duplicate off the
// page in the window before that happens, and with no state to migrate.
//
// An empty base URL is never recorded: it identifies nothing, and letting it
// into the map would make the first host that could not name its port hide
// every later one.
//
// Control state and access stay blank: both are the POOL's reading of a member
// -- whether the host holds this lab's token, and how its last probe of the
// project its pool assigned went -- and a discovered host has not been made a
// member of anything. Blank is the honest answer, and the page already renders
// one for every other host it cannot reach. Hardware is not in that class: it
// is the host's own answer about itself, served on the address the sweep
// reached it at, so /api/hosts/facts asks a discovered host directly.
func discoveredRows(hosts []discovery.Host, seen map[string]bool, seenBase map[string]bool, hostnamesVisible bool) []boardHost {
	rows := make([]boardHost, 0, len(hosts))
	for _, h := range hosts {
		if h.HostID != "" && seen[h.HostID] {
			continue
		}
		base := hostBase(h.BaseURL)
		if base != "" && seenBase[base] {
			continue
		}
		hostname := ""
		if hostnamesVisible {
			hostname = h.Hostname
		}
		rows = append(rows, boardHost{
			HostID:     h.HostID,
			Hostname:   hostname,
			Type:       h.HostPlatform,
			Control:    "unknown",
			Repair:     pool.UnobservedRepair(),
			Discovered: true,
			Address:    h.Address,
			BaseURL:    h.BaseURL,
			LastSeen:   h.LastSeenUTC,
		})
		if h.HostID != "" {
			seen[h.HostID] = true
		}
		if base != "" {
			seenBase[base] = true
		}
	}
	return rows
}
