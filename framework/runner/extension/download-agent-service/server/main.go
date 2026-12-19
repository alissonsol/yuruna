// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 42cc7bfa-1dd8-4dc6-8fe6-a854c23d3ea6

// Command download-agent-service is the Yuruna download agent. See
// ../../../../../docs/download-agent.md#what-it-is for what it does. -- main.go
package main

import (
	"context"
	"flag"
	"log"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"
	"yuruna.com/framework/runner/extension/extension-sdk/servicecfg"

	"download-agent-service/internal/config"
	"download-agent-service/internal/httpsrv"
	"download-agent-service/internal/imagestore"
	"download-agent-service/internal/state"
	"yuruna.com/framework/runner/extension/extension-sdk/beacon"
	"yuruna.com/framework/runner/extension/extension-sdk/hostcheck"
)

var version = "dev"

func main() {
	if err := run(); err != nil {
		os.Exit(1)
	}
}

func run() error {
	httpAddr := flag.String("http-addr", config.DefaultHTTPAddress, "UI/API listen address (empty disables the server)")
	aggregatorURL := flag.String("aggregator-url", "", "pool aggregator base URL for the presence beacon, the auto-seed roster and the UI's lab-token unlock (empty disables all three)")
	hostID := flag.String("host-id", "", "this host's stable id for the beacon and shared images coordination")
	presenceInterval := flag.Duration("presence-interval", config.DefaultPresenceInterval, "beacon re-announce cadence")
	internalAuthenticationKeyFile := flag.String("auth-token-file", config.DefaultInternalAuthenticationKeyFile, "file holding the internal authentication key accepted as a bearer on the gated routes (empty or missing disables bearer auth)")
	poolDir := flag.String("pool-dir", config.DefaultPoolDir, "pool share mount point")
	poolNetworkPath := flag.String("pool-network-path", "", "the pool share as the rest of the lab reaches it, e.g. //nas/share/yuruna.pool; used only to name pool folders to an operator (empty names the local mount instead)")
	imageStorageDirectory := flag.String("images-dir", "", "mount point for image storage")
	imageStorageNetworkPath := flag.String("images-network-path", "", "expected SMB share for image storage, e.g. //nas/share/yuruna.images")
	imageStorageMode := flag.String("images-mode", "", "image storage mode (local or nas)")
	downloadHeadStartSeconds := flag.Int("single-download-limit", int(config.DefaultSingleDownloadLimit.Seconds()), "seconds of head start before a second Syzygy can download the same NAS image")
	stateDir := flag.String("state-dir", "", "directory (under the pool share) for this agent's audit.<agent>.jsonl and status.<agent>.json; empty disables persistence")
	scanInterval := flag.Duration("scan-interval", config.DefaultScanInterval, "background pool scan cadence")
	freshness := flag.Duration("freshness", config.DefaultFreshness, "how long an image stays fresh after its last origin verification")
	prefetchLead := flag.Duration("prefetch-lead", config.DefaultPrefetchLead, "act on images expiring within this window")
	autoSeed := flag.Bool("auto-seed", true, "pre-download the stable families for the host platforms the aggregator reports")
	proxyHTTP := flag.String("proxy-http", "", "caching proxy for plain-HTTP byte downloads, e.g. http://<cache>:3128 (empty fetches direct)")
	proxyHTTPS := flag.String("proxy-https", "", "caching proxy ssl-bump port for HTTPS byte downloads, e.g. http://<cache>:3129 (empty fetches direct)")
	proxyCA := flag.String("proxy-ca", "", "PEM file holding the caching proxy's CA, required to trust its ssl-bump port")
	fidoScript := flag.String("fido-script", "", "path to the vendored, hash-pinned Fido.ps1 that mints the Windows 11 download URL (empty searches the standard install locations; nothing found leaves that family unavailable)")
	language := flag.String("language", "auto", "Display language: auto or a supported locale")
	allowPseudo := flag.Bool("allow-pseudo-locale", false, "Enable diagnostic pseudo locales")
	allowedHostnames := flag.String("allowed-host-names", "", "comma-separated names the UI/API answers to in the Host header besides its addresses, this machine's hostname and localhost; a request naming any other host is refused (421)")
	flag.Parse()

	log.SetFlags(log.LstdFlags | log.LUTC | log.Lmicroseconds)
	if *downloadHeadStartSeconds <= 0 || int64(*downloadHeadStartSeconds) > int64((1<<63-1)/time.Second) {
		log.Print("download-agent-service: single-download-limit must be a positive number of seconds within the supported duration")
		return syscall.EINVAL
	}

	// An unreadable token file is not a startup failure: it only means the
	// bearer route into the gate is unavailable, and an operator can still
	// unlock with the dashboard's lab token. Every empty flag self-disables its
	// feature.
	internalAuthenticationKey := readTokenFile(*internalAuthenticationKeyFile)

	store := state.New(*stateDir, stateAgentName(*hostID), time.Now())

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	agent, err := imagestore.NewAgent(ctx, imagestore.Options{
		PoolDir:             *poolDir,
		PoolNetworkPath:     *poolNetworkPath,
		ImagesDir:           *imageStorageDirectory,
		ImagesNetworkPath:   *imageStorageNetworkPath,
		ImagesMode:          *imageStorageMode,
		SingleDownloadLimit: time.Duration(*downloadHeadStartSeconds) * time.Second,
		ScanInterval:        *scanInterval,
		Freshness:           *freshness,
		PrefetchLead:        *prefetchLead,
		AutoSeed:            *autoSeed,
		AggregatorURL:       *aggregatorURL,
		HostID:              *hostID,
		VMName:              "yuruna-" + config.PresenceArea,
		AgentVersion:        version,
		ProxyHTTP:           *proxyHTTP,
		ProxyHTTPS:          *proxyHTTPS,
		ProxyCA:             *proxyCA,
		Fido:                imagestore.FidoConfig{Script: *fidoScript},
		Audit: func(e imagestore.AuditEvent) {
			store.Record(time.Now(), state.AuditEntry{
				AtUTC: e.AtUTC, Action: e.Action,
				HostPlatform: e.HostPlatform, ImageKey: e.ImageKey, Arch: e.Arch, Variant: e.Variant,
				Outcome: e.Outcome, Detail: e.Detail,
			})
		},
		Logf: log.Printf,
	})
	if err != nil {
		log.Fatalf("download-agent-service: image store: %v", err)
	}

	hostnames := hostcheck.ParseNames(*allowedHostnames)
	ui := httpsrv.New(httpsrv.Options{
		Language: *language, AllowPseudoLocale: *allowPseudo,
		Addr: *httpAddr, Version: version, Store: store, Images: agent,
		InternalAuthenticationKey: internalAuthenticationKey,
		AggregatorURL:             *aggregatorURL, HostID: *hostID,
		PoolDir: *poolDir, StateDir: *stateDir,
		AllowedHostnames: hostnames,
	})

	errCh := make(chan error, 1)
	go func() { errCh <- ui.ListenAndServe(ctx) }()

	// The scanner owns staging hygiene, the lease, auto-seed and the freshness
	// pass. It runs unconditionally: unlike the state store it has no --state-dir
	// gate, because a pool with no persistence still needs its images kept fresh.
	// Its done channel is load-bearing: Run releases the single-writer lease on
	// its way out, and exiting without waiting for it leaves a stale lease that
	// holds every other agent read-only for three scan intervals.
	agentDone := make(chan struct{})
	go func() { agent.Run(ctx); close(agentDone) }()

	if store.Enabled() {
		go func() {
			tick := time.NewTicker(time.Minute)
			defer tick.Stop()
			beat := func() { store.Beat(time.Now(), agent.PoolAvailable()) }
			beat()
			for {
				select {
				case <-ctx.Done():
					return
				case <-tick.C:
					beat()
				}
			}
		}()
	}

	bcn := beacon.New(*aggregatorURL, *hostID, config.PresenceArea, uiPort(*httpAddr), *presenceInterval)
	beaconDone := make(chan struct{})
	if bcn.Enabled() {
		go func() { bcn.Run(ctx); close(beaconDone) }()
	} else {
		close(beaconDone)
	}

	log.Printf("download-agent-service %s: http=%q pool=%q aggregator=%q area=%s scan=%s freshness=%s lead=%s autoSeed=%t",
		version, *httpAddr, *poolDir, *aggregatorURL, config.PresenceArea, *scanInterval, *freshness, *prefetchLead, *autoSeed)
	log.Printf("download-agent-service answers to any address, localhost, this machine's hostname and the configured names [%s]; a request naming another host is refused", strings.Join(hostnames, ", "))
	var serverErr error
	select {
	case <-ctx.Done():
	case err := <-errCh:
		serverErr = err
		if err != nil {
			log.Printf("download-agent-service: http server error: %v", err)
		}
	}
	stop() // trigger the beacon goodbye and the lease release
	waitBounded(shutdownGrace, agentDone, beaconDone)
	return serverErr
}

// shutdownGrace bounds the whole shutdown wait. A hung NAS must not keep the
// process alive indefinitely, but a lease release worth having needs more than
// an instant.
const shutdownGrace = 8 * time.Second

// waitBounded waits for every channel, sharing one deadline across all of them
// so a slow first waiter cannot grant the rest a fresh budget each.
func waitBounded(grace time.Duration, chans ...chan struct{}) {
	deadline := time.Now().Add(grace)
	for _, ch := range chans {
		timer := time.NewTimer(time.Until(deadline))
		select {
		case <-ch:
		case <-timer.C:
		}
		timer.Stop()
	}
}

// stateAgentName names this agent's files in the shared state directory: the
// host ID the beacon and the lease use, or the VM's hostname when none is set.
func stateAgentName(hostID string) string {
	if hostID != "" {
		return hostID
	}
	name, _ := os.Hostname()
	return name
}

// readTokenFile loads the internal authentication key; an absent or unreadable
// file leaves bearer auth simply unconfigured rather than failing startup.
func readTokenFile(path string) string {
	token, source, err := servicecfg.ReadInternalAuthenticationKey(path, config.DefaultInternalAuthenticationKeyFile, config.LegacyInternalAuthenticationKeyFile)
	if err != nil {
		log.Printf("download-agent-service: internal authentication key file %s unreadable (%v); bearer auth disabled", path, err)
	}
	if source == config.LegacyInternalAuthenticationKeyFile {
		log.Printf("download-agent-service: internal authentication key read from %s; rebuild this VM to move it to %s", source, config.DefaultInternalAuthenticationKeyFile)
	}
	return token
}

// uiPort extracts the port from an addr like "0.0.0.0:80" for the beacon's
// targetPort (0 = no deep-link). The aggregator derives the host from the
// announce source address.
func uiPort(addr string) int { return servicecfg.UIPort(addr) }
