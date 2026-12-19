// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 42e3d36c-a156-428d-bf39-bc9bf6996a4d

// Yuruna stash service daemon; see docs/stash-guide.md#good-to-know.
package main

import (
	"context"
	"flag"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"
	"yuruna.com/framework/runner/extension/extension-sdk/servicecfg"

	"stash-service/internal/config"
	"stash-service/internal/httpsrv"
	"stash-service/internal/id"
	"stash-service/internal/meta"
	"stash-service/internal/sshsrv"
	"stash-service/internal/store"
	"yuruna.com/framework/runner/extension/extension-sdk/beacon"
	"yuruna.com/framework/runner/extension/extension-sdk/hostcheck"
)

// version is the framework version shown in the UI header. The bring-up
// build stamps it from the repo VERSION file via
// -ldflags "-X main.version=<v>"; ad-hoc dev builds keep "dev".
var version = "dev"

func main() {
	shareFolder := flag.String("share-folder", "", "share-side StashFolder on the mounted stash share, e.g. <localPath>/stash/<hostID> (holds hostkey/ + files/) (https://yuruna.link/429e934f-000a) -- required")
	metadataDir := flag.String("metadata-dir", config.DefaultMetadataDir, "VM-local metadata index directory (https://yuruna.link/429e934f-000c)")
	bufferDir := flag.String("buffer-dir", config.DefaultBufferDir, "VM-local NAS-offline buffer directory (https://yuruna.link/429e934f-000e)")
	listenAddr := flag.String("listen-addr", config.ListenAddress, "SCP/SFTP sink listen address (https://yuruna.link/429e934f-0003); override only for dev when :22 is taken by the OS sshd")
	httpAddr := flag.String("http-addr", config.DefaultHTTPAddress, "UI/API HTTP listen address; empty disables the UI")
	poolWindowDays := flag.Int("pool-window-days", config.DefaultPoolWindowDays, "days of cross-host sidecars the pool index holds in memory")
	poolRefreshSecs := flag.Int("pool-refresh-secs", 60, "pool-index rescan interval in seconds")
	listLimit := flag.Int("list-default-limit", config.DefaultListLimit, "default page size for the recent-stash list")
	aggregatorURL := flag.String("aggregator-url", "", "pool-aggregator-service base URL for hostID->stash-UI resolution and the presence beacon (https://yuruna.link/429e934f-0006); empty disables both (best-effort)")
	hostID := flag.String("host-id", "", "owning HOST's hostID (the pool-table identity) the presence beacon announces under (https://yuruna.link/429e934f-0006); empty disables the beacon")
	presenceInterval := flag.Duration("presence-interval", config.DefaultPresenceInterval, "presence re-announce period to the pool-aggregator-service (https://yuruna.link/429e934f-0006); 0 disables the beacon")
	language := flag.String("language", "auto", "Display language: auto or a supported locale")
	allowPseudo := flag.Bool("allow-pseudo-locale", false, "Enable diagnostic pseudo locales")
	allowedHostnames := flag.String("allowed-host-names", "", "comma-separated names the UI answers to in the Host header besides its addresses, this VM's hostname and localhost; a request naming any other host is refused (421)")
	flag.Parse()

	log.SetFlags(log.LstdFlags | log.LUTC | log.Lmicroseconds)

	if *shareFolder == "" {
		log.Fatalf("--share-folder is required (the daemon writes to the mounted stash share; see https://yuruna.link/42f5e921)")
	}
	log.Printf("stash-service starting; share=%s metadata=%s buffer=%s", *shareFolder, *metadataDir, *bufferDir)

	st, err := store.New(*shareFolder)
	if err != nil {
		log.Fatalf("store.New: %v", err)
	}
	// The share may be offline at startup (e.g. the cifs mount failed). That
	// is NOT fatal -- the daemon buffers locally and flushes when the share
	// returns (https://yuruna.link/429e934f-000e). Surface it loudly so an operator isn't left guessing
	// when uploads are buffering instead of landing on the NAS.
	if !store.ShareOnline(*shareFolder) {
		log.Printf("WARNING: share %s is not a writable network mount; buffering locally until it returns (https://yuruna.link/429e934f-000e)", *shareFolder)
	}

	// VM-local dirs: the metadata index and the offline buffer never live
	// on the share (https://yuruna.link/429e934f-000a, https://yuruna.link/429e934f-000c). The buffer mirrors the share's files/ layout
	// (NewFilesOnly) so a flush is a same-relative-path copy (https://yuruna.link/429e934f-000e).
	if err := os.MkdirAll(*metadataDir, 0o700); err != nil {
		log.Fatalf("metadata dir: %v", err)
	}
	buf, err := store.NewFilesOnly(*bufferDir)
	if err != nil {
		log.Fatalf("buffer store: %v", err)
	}

	m, err := meta.Open(filepath.Join(*metadataDir, config.DatabaseFileName))
	if err != nil {
		log.Fatalf("meta.Open: %v", err)
	}
	defer m.Close()

	// On a fresh VM (e.g. after a reimage) the VM-local index is
	// empty -- rebuild it from the durable on-share sidecars (https://yuruna.link/429e934f-000f) so prior
	// uploads remain searchable. A normal restart finds a populated index
	// and skips the (potentially large) share scan.
	if n, cerr := m.Count(); cerr != nil {
		log.Printf("index count: %v", cerr)
	} else if n == 0 {
		if rebuilt, rerr := m.RebuildFromSidecars(st.FilesRoot()); rerr != nil {
			log.Printf("rebuild from sidecars: %v", rerr)
		} else if rebuilt > 0 {
			log.Printf("rebuilt %d metadata record(s) from on-share sidecars", rebuilt)
		}
	}

	// Seed the allocator from BOTH the share and the buffer so a restart
	// mid-outage cannot reissue an ID a not-yet-flushed buffered artifact
	// already claims (https://yuruna.link/429e934f-0009, https://yuruna.link/429e934f-000e), and give it the index lookup so
	// it cannot hand out an ID an older day's row still owns -- the index's id
	// column is a primary key spanning every day, not just today's folder.
	ids := id.New(m.Exists, st.FilesRoot(), buf.FilesRoot())

	srv, err := sshsrv.New(st, buf, m, ids)
	if err != nil {
		log.Fatalf("sshsrv.New: %v", err)
	}

	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()

	// Drain the offline buffer in the background (and on startup, covering
	// a restart after the outage ended) (https://yuruna.link/429e934f-000e).
	go srv.RunFlushWorker(ctx)

	// Two listeners in one process: the SCP/SFTP sink on :22 and the UI/API
	// HTTP server (default :80). Both stop on ctx cancel and return nil; a
	// real bind/serve failure on either is fatal. Each goroutine sends exactly
	// one result to errCh, and listeners counts how many were started so the
	// shutdown drain below reads every pending send.
	listeners := 1
	errCh := make(chan error, 2)
	go func() { errCh <- srv.ListenAndServe(ctx, *listenAddr) }()
	if *httpAddr != "" {
		hostnames := hostcheck.ParseNames(*allowedHostnames)
		ui := httpsrv.New(srv, httpsrv.Options{
			Language: *language, AllowPseudoLocale: *allowPseudo,
			Addr:             *httpAddr,
			AggregatorURL:    *aggregatorURL,
			PoolWindowDays:   *poolWindowDays,
			PoolRefresh:      time.Duration(*poolRefreshSecs) * time.Second,
			DefaultLimit:     *listLimit,
			Version:          version,
			AllowedHostnames: hostnames,
		})
		log.Printf("stash-service UI on %s (pool window %dd, refresh %ds, aggregator=%q)", *httpAddr, *poolWindowDays, *poolRefreshSecs, *aggregatorURL)
		log.Printf("stash-service UI answers to any address, localhost, this VM's hostname and the configured names [%s]; a request naming another host is refused", strings.Join(hostnames, ", "))
		if *aggregatorURL != "" {
			log.Printf("stash-service delete authz: a lab-token session or a dashboard control proof, checked by %s; reads/writes stay open", *aggregatorURL)
		} else {
			log.Printf("stash-service delete authz: DELETE IS DISABLED -- without --aggregator-url no lab token or control proof can be checked; reads/writes stay open")
		}
		listeners++
		go func() { errCh <- ui.ListenAndServe(ctx) }()
	} else {
		log.Printf("stash-service UI disabled (--http-addr empty)")
	}

	// Presence beacon (https://yuruna.link/429e934f-0006): self-announce to the pool-aggregator-service on boot,
	// every --presence-interval, and (best-effort) at shutdown, so the
	// dashboard's Extension hosts row exists WITHOUT the owning host's host
	// service. The announce carries only the UI PORT; the aggregator derives the
	// service URL from the connection's source address, so the daemon never has
	// to know its own IP.
	bcn := beacon.New(*aggregatorURL, *hostID, config.PresenceArea, uiPort(*httpAddr), *presenceInterval)
	beaconDone := make(chan struct{})
	if bcn.Enabled() {
		log.Printf("presence beacon: %s/%s -> %s every %s", bcn.HostID, bcn.Area, bcn.AggregatorURL, bcn.Interval)
		go func() { bcn.Run(ctx); close(beaconDone) }()
	} else {
		log.Printf("presence beacon disabled (needs --aggregator-url, --host-id, and --presence-interval > 0)")
		close(beaconDone)
	}

	// Block until the OS signals shutdown (ctx.Done) or a listener returns
	// early. pending tracks how many listener results still owe a send to
	// errCh so the drain below can surface every one; the select consumes at
	// most one, so decrement only in the errCh case.
	pending := listeners
	select {
	case <-ctx.Done():
	case err := <-errCh:
		pending--
		if err != nil {
			log.Fatalf("listen: %v", err)
		}
	}
	// Either a listener returned nil on its own or the signal fired: cancel so
	// every remaining listener observes it and returns (idempotent when the
	// signal already canceled ctx), which guarantees the drain below cannot
	// block waiting on a still-serving listener.
	cancel()

	// Graceful shutdown: drain in-flight SCP/SFTP handlers -- an active
	// finalize/commit -- before the deferred m.Close() tears down the meta DB
	// the commit path writes to. Explicit (not deferred) so it runs before
	// that already-registered defer.
	if cerr := srv.Close(); cerr != nil {
		log.Printf("sshsrv close: %v", cerr)
	}

	// Drain the remaining listener results before exit. A non-nil error here
	// is a bind/serve failure that surfaced as the listeners wound down; log
	// it so it reaches journald instead of being dropped. It is not fatal:
	// this is an intentional, signal-initiated teardown, so completing the
	// graceful close (including the deferred m.Close) beats aborting via
	// log.Fatalf, which the errCh channel buffer (cap 2) lets us do without
	// the senders having blocked.
	for i := 0; i < pending; i++ {
		if err := <-errCh; err != nil {
			log.Printf("listen (shutdown): %v", err)
		}
	}
	// Give the beacon's bounded goodbye announce its window so a deliberate
	// stop drops the dashboard row immediately instead of aging out; the
	// timeout backstops a hung network (the goodbye itself is best-effort).
	select {
	case <-beaconDone:
	case <-time.After(8 * time.Second):
	}
	log.Printf("stash-service stopped")
}

// uiPort extracts the port from an --http-addr value like "0.0.0.0:80" for
// the presence announce's targetPort. 0 (no port to advertise) for an empty
// or unparseable address -- the beacon still announces presence; the row just
// carries no service link.
func uiPort(httpAddr string) int { return servicecfg.UIPort(httpAddr) }
