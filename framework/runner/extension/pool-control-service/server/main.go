// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 4220cfdd-06dc-4793-a8ff-18bab584857b

// Command pool-control-service is the Yuruna pool control service daemon: a small HTTP service
// that serves the operator UI (board, hosts, pools, scan, diagnostics) and drives
// the pool-configuration git store by shelling out to the PowerShell pool-admin CLIs. It
// self-announces to the pool aggregator (beacon) so it shows up in the
// Extension hosts table, exactly like the stash service.
package main

import (
	"context"
	"crypto/rsa"
	"flag"
	"log"
	"os"
	"os/signal"
	"regexp"
	"syscall"
	"time"
	"yuruna.com/framework/runner/extension/extension-sdk/servicecfg"

	"pool-control-service/internal/config"
	"pool-control-service/internal/configuration"
	"pool-control-service/internal/discovery"
	"pool-control-service/internal/httpsrv"
	"pool-control-service/internal/state"
	"yuruna.com/framework/runner/extension/extension-sdk/beacon"
	"yuruna.com/framework/runner/extension/extension-sdk/hostrepair"
	"yuruna.com/framework/runner/extension/extension-sdk/hostupdate"
)

var version = "dev"

// poolIDPattern is the pool ID form New-Pool.ps1 accepts.
var poolIDPattern = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,62}$`)

// checkedDefaultPoolID returns id when it is empty or a pool ID the pool-admin
// CLIs accept, and "" otherwise: a joining host must not be pointed at a pool
// no CLI can create or join.
func checkedDefaultPoolID(id string) string {
	if id != "" && !poolIDPattern.MatchString(id) {
		log.Printf("pool-control-service: ignoring --default-pool-id %q: not a pool ID", id)
		return ""
	}
	return id
}

func main() {
	if err := run(); err != nil {
		os.Exit(1)
	}
}

func run() error {
	httpAddr := flag.String("http-addr", config.DefaultHTTPAddress, "UI/API listen address (empty disables the server)")
	aggregatorURL := flag.String("aggregator-url", "", "pool aggregator base URL for the presence beacon (empty disables it)")
	hostID := flag.String("host-id", "", "this host's stable id for the beacon (empty disables it)")
	presenceInterval := flag.Duration("presence-interval", config.DefaultPresenceInterval, "beacon re-announce cadence")
	pwshPath := flag.String("pwsh", "pwsh", "path to the pwsh executable")
	repoDir := flag.String("repo-dir", "", "path to the yuruna framework checkout (the pool-admin CLIs live at <repo-dir>/operate/pool/*.ps1) [required]")
	defaultPoolID := flag.String("default-pool-id", "", "pool a joining host is added to when it has none, reported by /api/hostinfo (empty reports none)")
	configurationGitURL := flag.String("configuration-git-url", "", "writable pool-configuration git URL forwarded to the CLIs (defaults to test.config.yml's pool.configurationRepositoryUrl when empty)")
	stateDir := flag.String("state-dir", "", "directory (under poolStorageNetworkPath/pool-control-service/) for the audit log + status.json; empty disables persistence")
	monitorInterval := flag.Duration("monitor-interval", 60*time.Second, "how often to probe the configuration + refresh status.json")
	configPath := flag.String("config-file", "/etc/yuruna/pool-control-service.env", "env file re-read before each configuration operation for POOL_CONTROL_CONFIGURATION_GIT_URL (empty pins the launch flag)")
	internalAuthenticationKeyFile := flag.String("auth-token-file", config.DefaultInternalAuthenticationKeyFile, "file holding the internal authentication key accepted as a bearer on the mutating routes (empty or missing leaves the dashboard's lab token as the only way in)")
	repairAuthorityFile := flag.String("repair-authority-file", config.DefaultRepairAuthorityFile, "file holding the host repair signing authority (one yrpa1 line, owner-only); missing, malformed or group/world-readable disables remote host repair")
	operatorCredentialFile := flag.String("operator-credential-file", config.DefaultOperatorCredentialFile, "file holding the operator credential (one yoc1 line, owner-only) required in X-Yuruna-Operator-Credential; missing, malformed or group/world-readable disables remote host repair and remote host update")
	updateSigningKeyFile := flag.String("update-signing-key-file", config.DefaultUpdateSigningKeyFile, "file holding the host update signing key (one PKCS#8 RSA PEM block of at least 3072 bits, owner-only); missing, malformed or group/world-readable disables remote host update")
	autoEnroll := flag.Bool("auto-enroll", false, "enable the auto-enrollment sweep (adds lab-token-ready hosts to the target pool); OFF by default")
	autoEnrollInterval := flag.Duration("auto-enroll-interval", 60*time.Second, "how often the auto-enrollment sweep runs when --auto-enroll is set")
	scanCIDR := flag.String("scan-cidr", "", "network to sweep for Yuruna hosts, in CIDR notation (empty = the /24 around this service's own address)")
	scanPort := flag.Int("scan-port", discovery.DefaultPort, "host-service port probed on each address during a scan")
	language := flag.String("language", "", "lab-wide lock on the reader's language (a BCP 47 tag); empty or \"auto\" lets each browser's Accept-Language decide")
	allowPseudoLocale := flag.Bool("allow-pseudo-locale", false, "let a request select a pseudo locale (expanded or mirrored text). For a reference run only: a reader who received one would read the page as broken")
	scanInterval := flag.Duration("scan-interval", discovery.DefaultInterval, "how often the discovery sweep runs (0 disables the timer; the Scan page still scans on demand)")
	scanTTL := flag.Duration("scan-ttl", discovery.DefaultTTL, "drop a discovered host from the monitored list this long after its last sighting (negative keeps every host forever); duplicate rows for one address are collapsed after every scan regardless")
	flag.Parse()

	log.SetFlags(log.LstdFlags | log.LUTC | log.Lmicroseconds)
	if *repoDir == "" {
		log.Fatalf("pool-control-service: --repo-dir is required (the yuruna framework checkout with operate/pool/*.ps1)")
	}
	*defaultPoolID = checkedDefaultPoolID(*defaultPoolID)

	// An unreadable token file is not a startup failure: it only means the bearer
	// route into the gate is unavailable, and an operator can still unlock with
	// the dashboard's lab token.
	internalAuthenticationKey := readTokenFile(*internalAuthenticationKeyFile)
	repairAuthority, operatorCredential := readRepairSecrets(*repairAuthorityFile, *operatorCredentialFile, internalAuthenticationKey)
	updateSigningKey := readUpdateSigningKey(*updateSigningKeyFile, operatorCredential)

	runner := &configuration.Runner{Pwsh: *pwshPath, RepoDir: *repoDir, ConfigurationGitUrl: *configurationGitURL, ConfigPath: *configPath}
	store := state.New(*stateDir, time.Now())
	ui := httpsrv.New(runner, httpsrv.Options{
		Addr: *httpAddr, Version: version, Store: store,
		PwshPath: *pwshPath, RepoDir: *repoDir, StateDir: *stateDir,
		AggregatorURL: *aggregatorURL, HostID: *hostID, ConfigurationGitURL: *configurationGitURL,
		DefaultPoolID:             *defaultPoolID,
		InternalAuthenticationKey: internalAuthenticationKey, InternalAuthenticationKeyFile: *internalAuthenticationKeyFile,
		RepairAuthority: repairAuthority, OperatorCredential: operatorCredential, RepairAuthorityFile: *repairAuthorityFile,
		UpdateSigningKey: updateSigningKey, UpdateSigningKeyFile: *updateSigningKeyFile,
		ScanCIDR: *scanCIDR, ScanPort: *scanPort, ScanInterval: *scanInterval, ScanTTL: *scanTTL,
		Language: *language, AllowPseudoLocale: *allowPseudoLocale,
	})

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	errCh := make(chan error, 1)
	go func() { errCh <- ui.ListenAndServe(ctx) }()

	// Auto-enrollment runs on its OWN ticker, started unconditionally here --
	// deliberately NOT inside the store.Enabled() block below. That block is
	// gated on --state-dir, which the host-side launcher never passes, so a
	// sweep riding it would silently not exist on that deployment.
	go ui.RunAutoEnrollment(ctx, httpsrv.AutoEnrollOptions{
		Enabled:  *autoEnroll,
		Interval: *autoEnrollInterval,
	})

	// Network discovery, on its own ticker for the same reason: the sweep is how
	// a host that registered with nobody becomes visible, and gating it on a NAS
	// would mean the deployment least likely to have one also never looks.
	if *scanInterval > 0 {
		where := *scanCIDR
		if where == "" {
			where = discovery.DefaultCIDR() + " (this service's own network)"
		}
		log.Printf("pool-control-service discovery: sweeping %s every %s, probing port %d", where, *scanInterval, *scanPort)
	} else {
		log.Printf("pool-control-service discovery: sweep disabled (--scan-interval 0); the Scan page still scans on demand")
	}
	go ui.RunDiscovery(ctx, *scanInterval)

	// Continuous monitor: probe the configuration store and refresh status.json (the
	// heartbeat + configuration-readable flag) under poolStorageNetworkPath so an operator (or a
	// health check) can see the service is alive and the configuration is reachable.
	if store.Enabled() {
		go func() {
			tick := time.NewTicker(*monitorInterval)
			defer tick.Stop()
			probe := func() { store.Beat(time.Now(), runner.State(ctx).OK) }
			probe()
			for {
				select {
				case <-ctx.Done():
					return
				case <-tick.C:
					probe()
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

	log.Printf("pool-control-service %s: http=%q aggregator=%q area=%s", version, *httpAddr, *aggregatorURL, config.PresenceArea)
	var serverErr error
	select {
	case <-ctx.Done():
	case err := <-errCh:
		serverErr = err
		if err != nil {
			log.Printf("pool-control-service: http server error: %v", err)
		}
	}
	stop() // trigger beacon goodbye
	select {
	case <-beaconDone:
	case <-time.After(8 * time.Second):
	}
	return serverErr
}

// readTokenFile loads the internal authentication key; an absent or unreadable
// file leaves bearer auth simply unconfigured rather than failing startup.
func readTokenFile(path string) string {
	token, source, err := servicecfg.ReadInternalAuthenticationKey(path, config.DefaultInternalAuthenticationKeyFile, config.LegacyInternalAuthenticationKeyFile)
	if err != nil {
		log.Printf("pool-control-service: internal authentication key file %s unreadable (%v); bearer auth disabled", path, err)
	}
	if source == config.LegacyInternalAuthenticationKeyFile {
		log.Printf("pool-control-service: internal authentication key read from %s; rebuild this VM to move it to %s", source, config.DefaultInternalAuthenticationKeyFile)
	}
	return token
}

// readRepairSecrets loads the repair signing authority and the
// operator credential, and logs whether remote host repair is enabled. The
// rules live in httpsrv.LoadRepairSecrets; the log line names files and tags,
// never secret material.
func readRepairSecrets(authorityFile, credentialFile, legacyToken string) ([]byte, string) {
	authority, credential, err := httpsrv.LoadRepairSecrets(authorityFile, credentialFile, legacyToken)
	if err != nil {
		log.Printf("pool-control-service: remote host repair disabled: %v", err)
		return nil, ""
	}
	log.Printf("pool-control-service: remote host repair enabled (authority tag %s)", hostrepair.AuthorityTag(authority))
	return authority, credential
}

// readUpdateSigningKey loads the host update signing key and logs whether
// remote host update is enabled. The operator credential is read with the
// repair secrets: without it the update route stays closed, and the log says
// so. The log line names the file and the public key tag, never key material.
func readUpdateSigningKey(path, operatorCredential string) *rsa.PrivateKey {
	key, err := hostupdate.LoadSigningKeyFile(path)
	if err != nil {
		log.Printf("pool-control-service: remote host update disabled: %v", err)
		return nil
	}
	if operatorCredential == "" {
		log.Printf("pool-control-service: remote host update disabled: no usable operator credential (key tag %s)", hostupdate.KeyTag(&key.PublicKey))
		return key
	}
	log.Printf("pool-control-service: remote host update enabled (key tag %s)", hostupdate.KeyTag(&key.PublicKey))
	return key
}

// uiPort extracts the port from an addr like "0.0.0.0:80" for the beacon's
// targetPort (0 = no deep-link). The aggregator derives the host from the
// announce source address.
func uiPort(addr string) int { return servicecfg.UIPort(addr) }
