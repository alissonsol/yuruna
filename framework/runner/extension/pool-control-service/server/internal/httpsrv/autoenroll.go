// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 4212fbdc-da3f-4513-8bec-3235ac3ab69f

package httpsrv

import (
	"context"
	"encoding/json"
	"log"
	"strings"
	"time"

	"yuruna.com/framework/runner/extension/extension-sdk/pool"
)

// The auto-enrollment sweep: a host that has enrolled its lab token, and is in no
// pool at all, joins the target pool automatically.
//
// SHIPPED OFF (--auto-enroll). Turn it on once the pieces it depends on are
// observed working.
//
// --- REGION: https://yuruna.link/4207d71a-0014
// Two invariants the `inAPool || excluded` skip below encodes: a host already
// in a pool is never touched, which keeps "a host belongs to at most one pool"
// true by construction; and a host an operator removed from the target pool is
// never re-added, or the operator and a 60-second timer would fight forever.

// AutoEnrollOptions configures the sweep.
type AutoEnrollOptions struct {
	Enabled  bool
	Interval time.Duration
}

// RunAutoEnrollment sweeps until ctx is done. Safe to call when disabled: it
// returns immediately.
//
// Runs on its OWN ticker, started unconditionally by the caller, rather than
// riding the monitor goroutine -- that one is gated on --state-dir and simply
// does not run on the host-side launcher, which would make the sweep silently
// absent there.
func (s *Server) RunAutoEnrollment(ctx context.Context, opts AutoEnrollOptions) {
	if !opts.Enabled || opts.Interval <= 0 {
		return
	}
	tick := time.NewTicker(opts.Interval)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
			s.sweepOnce(ctx)
		}
	}
}

// sweepOnce performs one pass. Never panics out; every failure is a logged
// no-op so a transient aggregator outage cannot corrupt configuration.
func (s *Server) sweepOnce(ctx context.Context) {
	if !s.pool.Configured() {
		return
	}
	status, err := s.pool.Status(ctx)
	if err != nil {
		log.Printf("auto-enrollment: aggregator unreachable (%v); skipping this tick", err)
		return
	}

	res := s.configuration.State(ctx)
	if !res.OK {
		log.Printf("auto-enrollment: configuration unreadable (%s); skipping this tick", firstNonEmpty(res.Error, res.Stderr, "unknown"))
		return
	}
	var doc configurationDoc
	if err := json.Unmarshal([]byte(strings.TrimSpace(res.Stdout)), &doc); err != nil {
		log.Printf("auto-enrollment: could not parse configuration (%v); skipping this tick", err)
		return
	}
	target := strings.TrimSpace(doc.AutoEnrollment.TargetPoolID)
	if !doc.AutoEnrollment.Enabled || target == "" {
		// The LAN has not opted in. Nothing to say every 60 seconds.
		return
	}

	inAPool := map[string]bool{}
	targetExists := false
	for _, p := range doc.Pools {
		if p.PoolID == target {
			targetExists = true
		}
		for _, m := range p.Members {
			inAPool[m] = true
		}
	}
	excluded := map[string]bool{}
	for _, h := range doc.AutoEnrollment.Excluded {
		excluded[h] = true
	}

	candidates := 0
	var toAdd []string
	for _, h := range status.Hosts {
		// The WIRE value. `ready` means the host holds the same internal authentication key
		// the proxy mints proofs from AND its clock agrees; `none`, `mismatch`,
		// `skew`, `unknown` and an absent field (omitempty, which is what a
		// token-less proxy produces for every host) are all non-candidates, so a
		// proxy with no token makes this a no-op. Fail-closed, which is wanted.
		if h.Control != pool.ControlReady {
			continue
		}
		candidates++
		if inAPool[h.HostID] || excluded[h.HostID] {
			continue
		}
		toAdd = append(toAdd, h.HostID)
	}

	if len(toAdd) == 0 {
		// Logged even when empty: this line is how "the predicate is broken" is
		// told apart from "everything is already enrolled".
		log.Printf("auto-enrollment: %d ready host(s), 0 to add", candidates)
		return
	}

	if !targetExists {
		r := s.configuration.NewPool(ctx, target, "", "")
		if !r.OK {
			log.Printf("auto-enrollment: could not create target pool %q (%s); skipping", target, firstNonEmpty(r.Error, r.Stderr, "unknown"))
			return
		}
		log.Printf("auto-enrollment: created target pool %q", target)
	}

	added := 0
	for _, hid := range toAdd {
		r := s.configuration.AddHost(ctx, target, hid)
		if !r.OK {
			// Bounded, not atomic: stop here and let the next tick resume.
			// Enrollment is idempotent, so the hosts already added stay added.
			log.Printf("auto-enrollment: adding %s to %q failed (%s); %d added this tick, retrying next tick",
				hid, target, firstNonEmpty(r.Error, r.Stderr, "unknown"), added)
			return
		}
		added++
	}
	log.Printf("auto-enrollment: %d ready host(s), added %d to %q", candidates, added, target)
}
