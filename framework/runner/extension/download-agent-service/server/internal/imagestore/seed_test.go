// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 42e653b8-147b-4942-9427-a3d571f269d6

package imagestore

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"reflect"
	"testing"

	"yuruna.com/framework/runner/extension/extension-sdk/pool"
)

// poolStatusFixture is the aggregator's real serialization shape: hosts carry a
// nested status whose `host` field is the "host.<hostPlatform>" prefixed form, and a
// host whose host service was unreachable serializes status as null.
const poolStatusFixture = `{
  "pool": "lab",
  "lastPollUtc": "2026-08-03T12:00:00Z",
  "hosts": [
    {"hostID": "aaaa", "currentIp": "10.0.0.1", "reachable": true,
     "status": {"hostID": "aaaa", "host": "host.windows.hyper-v", "overallStatus": "pass"}},
    {"hostID": "bbbb", "currentIp": "10.0.0.2", "reachable": true,
     "status": {"hostID": "bbbb", "host": "host.macos.utm", "overallStatus": "pass"}},
    {"hostID": "cccc", "currentIp": "10.0.0.3", "reachable": false, "status": null},
    {"hostID": "dddd", "currentIp": "10.0.0.4", "reachable": true,
     "status": {"hostID": "dddd", "host": "host.ubuntu.kvm", "overallStatus": "fail"}},
    {"hostID": "eeee", "currentIp": "10.0.0.5", "reachable": true,
     "status": {"hostID": "eeee", "host": "host.ubuntu.kvm", "overallStatus": "pass"}},
    {"hostID": "ffff", "currentIp": "10.0.0.6", "reachable": true,
     "status": {"hostID": "ffff", "host": "host.freebsd.bhyve", "overallStatus": "pass"}}
  ],
  "announcedExtensions": [{"hostID": "aaaa", "area": "stash-service", "active": true}]
}`

func TestDeriveHostPlatformsStripsThePrefixAndSkipsNullStatus(t *testing.T) {
	var ps pool.Status
	if err := json.Unmarshal([]byte(poolStatusFixture), &ps); err != nil {
		t.Fatalf("unmarshal fixture: %v", err)
	}
	hostPlatforms, skipped := DeriveHostPlatforms(ps)
	want := []string{HostPlatformUTM, HostPlatformKVM, HostPlatformHyperV}
	// DeriveHostPlatforms sorts, so compare against the sorted expectation.
	wantSorted := []string{"macos.utm", "ubuntu.kvm", "windows.hyper-v"}
	if !reflect.DeepEqual(hostPlatforms, wantSorted) {
		t.Fatalf("hostPlatforms = %v, want %v (from %v)", hostPlatforms, wantSorted, want)
	}
	if skipped != 1 {
		t.Fatalf("skipped = %d, want 1 (the host with a null status)", skipped)
	}
}

func TestDeriveHostPlatformsIgnoresUnknownHostPlatforms(t *testing.T) {
	ps := pool.Status{Hosts: []pool.Host{
		{HostID: "x", Status: &pool.HostStatus{Host: "host.freebsd.bhyve"}},
	}}
	hostPlatforms, skipped := DeriveHostPlatforms(ps)
	if len(hostPlatforms) != 0 {
		t.Fatalf("hostPlatforms = %v, want none: an unknown host platform must not become a pool directory", hostPlatforms)
	}
	if skipped != 0 {
		t.Fatalf("skipped = %d, want 0: an unknown host platform is not a missing status", skipped)
	}
}

func TestDeriveHostPlatformsTreatsAnEmptyHostFieldAsMissingStatus(t *testing.T) {
	ps := pool.Status{Hosts: []pool.Host{{HostID: "x", Status: &pool.HostStatus{Host: "  "}}}}
	_, skipped := DeriveHostPlatforms(ps)
	if skipped != 1 {
		t.Fatalf("skipped = %d, want 1", skipped)
	}
}

func TestArchitecturesAreInferredFromTheHostPlatform(t *testing.T) {
	// Pool-status carries no arch field; the mapping is the whole inference.
	// Hyper-V and KVM ship on both, and naming only the commoner one would leave
	// the other with no catalog row, no seed and no drop folder.
	for hostPlatform, want := range map[string][]string{
		HostPlatformHyperV: {ArchAMD64, ArchARM64},
		HostPlatformKVM:    {ArchAMD64, ArchARM64},
		HostPlatformUTM:    {ArchARM64},
	} {
		got := ArchitecturesForHostPlatform(hostPlatform)
		if !reflect.DeepEqual(got, want) {
			t.Errorf("ArchitecturesForHostPlatform(%q) = %v, want %v", hostPlatform, got, want)
		}
	}
	if len(ArchitecturesForHostPlatform("freebsd.bhyve")) != 0 {
		t.Error("an unknown host platform must infer no arch")
	}
}

func TestSeedTargetsCoverTheStableFamiliesOnly(t *testing.T) {
	targets := SeedTargets([]string{HostPlatformUTM})
	if len(targets) != len(SeedFamilies) {
		t.Fatalf("got %d targets for one host platform, want %d", len(targets), len(SeedFamilies))
	}
	keys := map[string]bool{}
	for _, id := range targets {
		if id.HostPlatform != HostPlatformUTM {
			t.Errorf("target %s has the wrong host platform", id)
		}
		if id.Arch != ArchARM64 {
			t.Errorf("target %s must inherit the host platform's inferred arch", id)
		}
		if id.Variant != VariantStable {
			t.Errorf("target %s must be stable; daily is demand-driven", id)
		}
		keys[id.ImageKey] = true
	}
	for _, want := range []string{KeyUbuntuServer24, KeyUbuntuServer26, KeyUbuntuExtension, KeyAmazonLinux2023} {
		if !keys[want] {
			t.Errorf("seed targets are missing %s", want)
		}
	}
	if keys["guest.windows.11"] || keys["virtio-win"] {
		t.Error("best-effort families must not consume seed bandwidth")
	}
}

func TestSeedTargetsSkipHostPlatformsWithNoInferredArch(t *testing.T) {
	if got := SeedTargets([]string{"freebsd.bhyve"}); len(got) != 0 {
		t.Fatalf("got %d targets, want none", len(got))
	}
}

func TestSeedTargetsCoverEveryArchAHostPlatformCanRun(t *testing.T) {
	targets := SeedTargets([]string{HostPlatformHyperV})
	if len(targets) != 2*len(SeedFamilies) {
		t.Fatalf("got %d targets for a both-arch host platform, want %d", len(targets), 2*len(SeedFamilies))
	}
	perArch := map[string]int{}
	for _, id := range targets {
		perArch[id.Arch]++
	}
	for _, arch := range []string{ArchAMD64, ArchARM64} {
		if perArch[arch] != len(SeedFamilies) {
			t.Errorf("arch %s has %d seed target(s), want %d", arch, perArch[arch], len(SeedFamilies))
		}
	}
}

func TestBestEffortTargetsGiveAnArm64HyperVHostAWindows11Row(t *testing.T) {
	// The row is the whole point: with no entry and a resolver that cannot run,
	// Ensure answers "unsupported" and the drop folder that would let an operator
	// hand the media over is never created. Naming the arch here is what makes
	// that host addressable at all.
	var found bool
	for _, id := range BestEffortTargets([]string{HostPlatformHyperV}) {
		if id.ImageKey == KeyWindows11 && id.Arch == ArchARM64 {
			found = true
		}
	}
	if !found {
		t.Error("an ARM64 Hyper-V host has no guest.windows.11 target")
	}
}

func TestBestEffortTargetsKeepVirtioWinOffArm64(t *testing.T) {
	// The bundle carries x86-64 drivers only, so an arm64 row would promise media
	// that does not exist.
	for _, id := range BestEffortTargets([]string{HostPlatformKVM}) {
		if id.ImageKey == KeyVirtioWin && id.Arch != ArchAMD64 {
			t.Errorf("virtio-win must not be offered for %s", id.Arch)
		}
	}
}

func TestThePoolClientReadsTheAggregatorSnapshot(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/pool-status" {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		_, _ = w.Write([]byte(poolStatusFixture))
	}))
	defer srv.Close()

	c := pool.New(pool.Options{BaseURL: srv.URL + "/", CacheTTL: pool.NoCache})
	ps, err := c.Status(context.Background())
	if err != nil {
		t.Fatalf("Status: %v", err)
	}
	if len(ps.Hosts) != 6 {
		t.Fatalf("got %d hosts, want 6", len(ps.Hosts))
	}
	if _, err := pool.New(pool.Options{}).Status(context.Background()); err == nil {
		t.Error("an unset aggregator URL must be an error so the pass is skipped, not silently empty")
	}
}

func TestSeedPassSkipsInLeaseReadOnlyMode(t *testing.T) {
	a := newTestAgent(t, Options{PoolDir: t.TempDir(), AutoSeed: true, AggregatorURL: "http://aggregator.invalid"})
	// Force read-only by planting a live foreign lease.
	writeLease(t, a.lease.Path, Lease{HostID: "someone-else", RenewedAtUTC: fixedNow.UTC().Format(rfc3339)})
	a.lease.ConfirmDelay = 0
	if _, _, err := a.lease.Renew(fixedNow); err != nil {
		t.Fatal(err)
	}

	out := a.seedPass(context.Background(), fixedNow)
	if out.Skipped == "" {
		t.Fatal("a read-only agent must skip the seed pass and say why")
	}
	if out.Started != 0 {
		t.Fatalf("a read-only agent started %d seed downloads", out.Started)
	}
}

func TestSeedPassSkipsWhenAutoSeedIsOff(t *testing.T) {
	a := newTestAgent(t, Options{PoolDir: t.TempDir(), AutoSeed: false})
	out := a.seedPass(context.Background(), fixedNow)
	if out.Skipped != "auto-seed disabled" {
		t.Fatalf("Skipped = %q", out.Skipped)
	}
}
