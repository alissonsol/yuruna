// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 424f05a4-4360-4269-9ba5-ad263aaab7e4

package imagestore

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"time"
)

func (a *Agent) flightKey(id ImageID) string {
	if a.shared != nil {
		return acquisitionKey(id, id.Variant)
	}
	return id.Key()
}

func (a *Agent) listEntries() ([]Entry, error) {
	if a.shared == nil {
		return a.store.List()
	}
	var entries []Entry
	for _, id := range a.sharedTargets() {
		e, _, _, err := a.shared.entry(id, true)
		if err != nil {
			return entries, err
		}
		if e.Pointer != nil {
			entries = append(entries, e)
		}
	}
	return entries, nil
}

func (a *Agent) sharedTargets() []ImageID {
	a.mu.Lock()
	types := append([]string(nil), a.knownHostPlatforms...)
	a.mu.Unlock()
	targets := CatalogTargets(types)
	for _, id := range targets {
		if FamilyOf(id.ImageKey) == FamilyUbuntuISO {
			id.Variant = VariantDaily
			targets = append(targets, id)
		}
	}
	return targets
}

func (a *Agent) refreshShared(ctx context.Context, id ImageID, p *Progress) error {
	res, size, lastMod, err := a.resolveOrigin(ctx, id, p)
	if err != nil {
		return err
	}
	key := acquisitionKey(id, res.Variant)
	results, err := a.shared.results(key)
	if err != nil {
		return err
	}
	var baseline string
	if len(results) != 0 {
		top := results[0]
		baseline = top.record
		f, err := a.shared.openVerified(ctx, top, false)
		if err != nil {
			a.audit("verify", id, "failed", err.Error())
			a.logf("shared image %s: %v", key, err)
		} else {
			f.Close()
			if sameOrigin(&top.Sidecar, res, size, lastMod) {
				return a.shared.revalidate(ctx, top)
			}
		}
	}
	r, err := a.shared.admit(ctx, key, a.opts.HostID, baseline, a.opts.SingleDownloadLimit)
	if r != nil {
		defer a.stopShared(key, id, *r)
	}
	if err != nil {
		return err
	}
	slot := "primary"
	if filepath.Base(r.path) == "backup.json" {
		slot = "backup"
	}
	a.audit("shared-download", id, "started", fmt.Sprintf("%s %s, backup eligibility %s", slot, key, r.cutoff.UTC().Format(time.RFC3339Nano)))

	dir := filepath.Join(filepath.Dir(r.path), r.Attempt)
	if err := a.shared.store.checkMount(); err != nil {
		return err
	}
	if err := os.Mkdir(dir, 0o755); err != nil {
		return err
	}
	defer os.Remove(dir)
	staged := filepath.Join(dir, ".part")
	defer os.Remove(staged)

	attemptCtx, finish := context.WithTimeout(ctx, downloadDeadline)
	defer finish()
	streamCtx, cancelStream := context.WithCancelCause(attemptCtx)
	defer cancelStream(nil)
	watchCtx, stopWatch := context.WithCancel(attemptCtx)
	defer stopWatch()
	go a.watchShared(watchCtx, cancelStream, key, id, *r, &res)
	sc, err := a.downloadCandidate(streamCtx, id, p, res, size, lastMod, staged)
	stopWatch()
	if cause := context.Cause(streamCtx); cause != nil {
		if errors.Is(cause, errSharedPeerReady) {
			return nil
		}
		return cause
	}
	if err != nil {
		return err
	}
	p.SetPhase(PhasePromoting)
	return a.publishShared(attemptCtx, key, id, *r, staged, sc, &res)
}

func (a *Agent) stopShared(key string, id ImageID, r sharedReservation) {
	// Keep the admission slot until the flight's image download streams have closed.
	stopCtx, finish := context.WithTimeout(context.Background(), 5*time.Second)
	defer finish()
	if err := a.shared.stop(stopCtx, key, r); err != nil {
		a.audit("shared-stop", id, "failed", err.Error())
		a.logf("could not close shared image claim %s: %v", r.path, err)
	}
}

func (a *Agent) watchShared(ctx context.Context, cancel context.CancelCauseFunc, key string, id ImageID, r sharedReservation, res *Resolved) {
	ticker := time.NewTicker(a.shared.poll)
	defer ticker.Stop()
	var observed string
	for {
		if ctx.Err() != nil {
			return
		}
		var winner *sharedResult
		err := a.shared.withKey(ctx, key, func() error {
			g, err := a.shared.snapshot(key)
			if err != nil {
				return err
			}
			if !g.owns(r) {
				return errSharedChanged
			}
			if len(g.results) > 0 {
				winner = &g.results[0]
			}
			return nil
		})
		if err != nil {
			if ctx.Err() == nil {
				cancel(fmt.Errorf("shared image %s: %w", key, err))
			}
			return
		}
		if winner != nil && winner.record != observed {
			observed = winner.record
			if a.verifySharedPeer(ctx, id, *winner, res) == nil {
				cancel(errSharedPeerReady)
				return
			}
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func (a *Agent) verifySharedPeer(ctx context.Context, id ImageID, winner sharedResult, res *Resolved) error {
	f, err := a.shared.openVerified(ctx, winner, true)
	if err == nil {
		f.Close()
		// A candidate for the same publisher revision can also be verified
		// against its live publisher evidence before aborting our own body.
		if res != nil && sameOrigin(&winner.Sidecar, *res, winner.Sidecar.ByteCount, winner.Sidecar.LastModified) {
			var verdict string
			verdict, err = a.verifyChecksum(ctx, *res, winner.Sidecar.SHA256)
			if err == nil && verdict != winner.Sidecar.ChecksumVerdict {
				err = fmt.Errorf("peer publisher checksum verdict changed from %s to %s", winner.Sidecar.ChecksumVerdict, verdict)
			}
		}
	}
	if err != nil && ctx.Err() == nil {
		a.audit("verify-peer", id, "failed", err.Error())
		a.logf("peer result %s failed verification: %v", winner.record, err)
	}
	return err
}

func (a *Agent) publishShared(ctx context.Context, key string, id ImageID, r sharedReservation, staged string, sc Sidecar, res *Resolved) error {
	if err := syncCandidate(staged); err != nil {
		return err
	}
	var rejected string
	for {
		peer, err := a.shared.publish(ctx, key, r, staged, sc, rejected)
		if err != nil {
			// A disconnect can hide a successful commit. Reacquire the key
			// and examine the committed record before treating it as failed.
			checkErr := a.shared.withKey(ctx, key, func() error {
				g, readErr := a.shared.snapshot(key)
				if readErr != nil {
					return readErr
				}
				if len(g.results) > 0 {
					peer = &g.results[0]
				}
				return nil
			})
			if checkErr != nil || peer == nil || peer.record == rejected {
				return errors.Join(err, checkErr)
			}
		}
		if peer == nil || peer.Attempt == r.Attempt {
			return nil
		}
		err = a.verifySharedPeer(ctx, id, *peer, res)
		if err == nil {
			return nil
		}
		if !errors.Is(err, errSharedIntegrity) {
			return err
		}
		rejected = peer.record
	}
}

func syncCandidate(path string) error {
	f, err := os.OpenFile(path, os.O_RDWR, 0)
	if err != nil {
		return err
	}
	return errors.Join(f.Sync(), f.Close())
}

func (a *Agent) publishSharedManual(ctx context.Context, id ImageID, source string, sc Sidecar, p *Progress) error {
	key := acquisitionKey(id, id.Variant)
	results, err := a.shared.results(key)
	if err != nil {
		return err
	}
	var baseline string
	if len(results) != 0 {
		baseline = results[0].record
		if results[0].Sidecar.SHA256 == sc.SHA256 {
			p.SetPhase(PhaseVerifying)
			if f, err := a.shared.openVerified(ctx, results[0], false); err == nil {
				f.Close()
				return nil
			}
			p.SetPhase(PhasePromoting)
		}
	}
	r, err := a.shared.admit(ctx, key, a.opts.HostID, baseline, a.opts.SingleDownloadLimit)
	if r != nil {
		defer a.stopShared(key, id, *r)
	}
	if err != nil {
		return err
	}
	if err := a.shared.store.checkMount(); err != nil {
		return err
	}
	dir := filepath.Join(filepath.Dir(r.path), r.Attempt)
	if err := os.Mkdir(dir, 0o755); err != nil {
		return err
	}
	defer os.Remove(dir)
	staged := filepath.Join(dir, ".part")
	defer os.Remove(staged)
	in, err := os.Open(source)
	if err != nil {
		return err
	}
	defer in.Close()
	dest, err := os.OpenFile(staged, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	hash := sha256.New()
	n, err := io.Copy(io.MultiWriter(dest, hash, p), &ctxReader{ctx: ctx, r: in})
	if err := errors.Join(err, dest.Close()); err != nil {
		return err
	}
	if n != sc.ByteCount || fmt.Sprintf("%x", hash.Sum(nil)) != sc.SHA256 {
		return fmt.Errorf("manual drop %s changed during the copy", source)
	}
	return a.publishShared(ctx, key, id, *r, staged, sc, nil)
}
