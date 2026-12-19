// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 428ab1b3-56d9-4cef-a36c-46ccd9aafd26

package imagestore

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"runtime"
	"strings"
	"testing"
	"time"
)

// --- REGION: Attempt capture
func TestAttemptCapturesARefusalPrintedToStdout(t *testing.T) {
	// The incident class this guards: Fido refuses non-Windows platforms by
	// printing the reason to STDOUT and exiting 403 (reported as 147). An error
	// that quotes only stderr reads "exit status 147 ()" -- evidence discarded.
	stub := newFidoStub(t, stubRefuse)
	at := stub.cfg.Attempt(context.Background(), "x64")

	if at.ExitCode != 147 {
		t.Fatalf("ExitCode = %d, want 147", at.ExitCode)
	}
	const refusal = "not available on this platform"
	if !strings.Contains(at.Stdout, refusal) {
		t.Fatalf("Stdout = %q, want the refusal text captured", at.Stdout)
	}
	if !strings.Contains(at.Error, refusal) {
		t.Fatalf("Error = %q, want the stdout refusal quoted when stderr is silent", at.Error)
	}
	if at.URL != "" || at.TimedOut {
		t.Fatalf("attempt = %+v, want no URL and no timeout", at)
	}
}

func TestAttemptReportsSuccessWithArgvAndURL(t *testing.T) {
	stub := newFidoStub(t, stubEcho)
	stub.setURL(t, signedURL1)
	at := stub.cfg.Attempt(context.Background(), "x64")

	if at.Error != "" || at.ExitCode != 0 || at.URL != signedURL1 {
		t.Fatalf("attempt = %+v, want a clean success minting %s", at, signedURL1)
	}
	if at.AtUTC == "" {
		t.Fatal("a success must still be stamped")
	}
	if !strings.Contains(strings.Join(at.Argv, " "), "-GetUrl") {
		t.Fatalf("Argv = %v, want the real parameter list recorded", at.Argv)
	}
}

func TestObserveSeesAttemptsThatNeverStartAChild(t *testing.T) {
	var seen []FidoAttempt
	cfg := FidoConfig{
		Interpreter: []string{"no-such-interpreter-for-this-suite"},
		Observe:     func(at FidoAttempt) { seen = append(seen, at) },
	}
	at := cfg.Attempt(context.Background(), "x64")
	if at.Error == "" || at.ExitCode != -1 {
		t.Fatalf("attempt = %+v, want a no-child failure", at)
	}
	if len(seen) != 1 || seen[0].Error != at.Error {
		t.Fatalf("observer saw %v, want exactly the returned attempt", seen)
	}
}

// --- REGION: Agent surface
func TestDiagnosticViewsDoNotPublishSignedWindowsLinks(t *testing.T) {
	stub := newFidoStub(t, stubEcho)
	stub.setURL(t, signedURL1)
	a := newTestAgent(t, Options{PoolDir: t.TempDir(), Fido: stub.cfg})
	at, err := a.FidoTest(t.Context(), ArchAMD64)
	if err != nil || at.URL != signedURL1 {
		t.Fatal("the resolver must retain the signed link to fetch the ISO")
	}
	a.opts.ProxyHTTPS = "https://user:password@proxy.invalid:1234/token?auth=private"
	var logged string
	a.opts.Logf = func(format string, args ...any) { logged = fmt.Sprintf(format, args...) }
	a.logf("proxy fetch of %s failed", signedURL1)
	if strings.Contains(logged, "SIGNATURE-ONE") || !strings.Contains(logged, signedName) {
		t.Fatal("the log must retain the filename without the signed query")
	}
	a.lastErr[windowsID.Key()] = "download " + signedURL1 + " failed"
	a.resolver.Fido.Interpreter = append(a.resolver.Fido.Interpreter, signedURL1)
	a.resolver.Fido.Gate.Do(t.Context(), ArchARM64, true, func(context.Context) FidoAttempt {
		return FidoAttempt{Error: "failed: " + signedURL1}
	})
	rep := a.Diagnostics(t.Context())
	if rep.ProxyHTTPS != "https://proxy.invalid:1234" {
		t.Fatal("proxy diagnostics must show only the endpoint")
	}
	at.Stderr = "diagnostic " + signedURL1
	row := a.decorate(Entry{ID: windowsID, Sidecar: &Sidecar{SourceURL: signedURL1}}, fixedNow)
	for _, v := range []any{at, rep, row} {
		data, err := json.Marshal(v)
		if err != nil || strings.Contains(string(data), "SIGNATURE-ONE") {
			t.Fatal("resolver output, URL or error exposed a signed query in diagnostics")
		}
	}
}

func TestFidoTestArmsAndClearsTheRememberedFailure(t *testing.T) {
	stub := newFidoStub(t, stubEcho)
	a := newTestAgent(t, Options{PoolDir: t.TempDir(), Fido: stub.cfg})

	// Empty output first: the resolve fails and the family goes unavailable.
	stub.setURL(t, "")
	at, err := a.FidoTest(context.Background(), ArchAMD64)
	if err != nil {
		t.Fatalf("FidoTest: %v", err)
	}
	if at.Error == "" {
		t.Fatal("an empty stub must fail the resolve")
	}
	if reason := a.familyUnavailable(ImageID{ImageKey: KeyWindows11, Arch: ArchAMD64}); reason == "" {
		t.Fatal("a failed test must arm the remembered failure")
	}
	rep := a.Diagnostics(context.Background())
	if len(rep.RememberedFailures) != 1 || rep.RememberedFailures[0].Arch != ArchAMD64 || rep.LastFidoAttempt == nil {
		t.Fatalf("report = %+v, want the failure and the attempt surfaced", rep)
	}
	if rep.LastFidoAttempt.Error != at.Error {
		t.Fatalf("LastFidoAttempt.Error = %q, want %q", rep.LastFidoAttempt.Error, at.Error)
	}

	// A working resolve must clear it on the spot -- an operator who just fixed
	// the guest should not wait out the failure TTL.
	stub.setURL(t, signedURL1)
	at, err = a.FidoTest(context.Background(), ArchAMD64)
	if err != nil || at.Error != "" || at.URL != signedURL1 {
		t.Fatalf("FidoTest after fix = %+v (%v), want success", at, err)
	}
	if reason := a.familyUnavailable(ImageID{ImageKey: KeyWindows11, Arch: ArchAMD64}); reason != "" {
		t.Fatalf("family still unavailable (%q) after a successful test", reason)
	}
	if rep := a.Diagnostics(context.Background()); len(rep.RememberedFailures) != 0 {
		t.Fatal("a successful test must clear the remembered failure from the report")
	}

	if _, err := a.FidoTest(context.Background(), "x86"); err == nil {
		t.Fatal("an unknown pool arch must be refused, not guessed at")
	}
}

func TestDiagnosticsReportsInterpreterScriptAndEnvironment(t *testing.T) {
	stub := newFidoStub(t, stubEcho)
	a := newTestAgent(t, Options{PoolDir: t.TempDir(), Fido: stub.cfg})
	rep := a.Diagnostics(context.Background())

	if rep.GOOS != runtime.GOOS || rep.GOARCH != runtime.GOARCH {
		t.Fatalf("report says %s/%s, want the build's own platform", rep.GOOS, rep.GOARCH)
	}
	if rep.Interpreter.ResolvedPath == "" {
		t.Fatalf("interpreter = %+v, want the stub shell resolved on PATH", rep.Interpreter)
	}
	b, err := os.ReadFile(stub.cfg.Script)
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(b)
	if rep.Script.SHA256 != hex.EncodeToString(sum[:]) {
		t.Fatalf("script SHA-256 = %s, want the live hash of the vendored file", rep.Script.SHA256)
	}
	if rep.Script.Path != stub.cfg.Script || rep.Script.SizeBytes != int64(len(b)) {
		t.Fatalf("script = %+v, want the stub's path and size", rep.Script)
	}
	if !rep.PoolAvailable {
		t.Fatal("the fixture pool dir must read as available")
	}
	if len(rep.BestEffort) == 0 {
		t.Fatal("the report must carry the best-effort family answers")
	}
}

func TestCanceledFidoDiagnosticsPreservesFamilyHealth(t *testing.T) {
	for _, prior := range []string{"", "prior resolver refusal"} {
		for _, midflight := range []bool{false, true} {
			t.Run(fmt.Sprintf("prior=%q/running=%t", prior, midflight), func(t *testing.T) {
				stub := newFidoStub(t, stubHang)
				a := newTestAgent(t, Options{PoolDir: t.TempDir(), Fido: stub.cfg})
				if prior != "" {
					a.resolver.Fido.Gate.Do(t.Context(), "x64", false, func(context.Context) FidoAttempt {
						return FidoAttempt{Arch: "x64", Error: prior}
					})
				}
				id := ImageID{ImageKey: KeyWindows11, Arch: ArchAMD64}
				before := a.familyUnavailable(id)
				ctx, cancel := context.WithCancel(context.Background())
				defer cancel()
				if midflight {
					time.AfterFunc(50*time.Millisecond, cancel)
				} else {
					cancel()
				}
				at, err := a.FidoTest(ctx, ArchAMD64)
				if err != nil || at.Error == "" {
					t.Fatalf("canceled attempt=%+v err=%v", at, err)
				}
				if got := a.familyUnavailable(id); got != before {
					t.Fatalf("family health changed: %q -> %q", before, got)
				}
			})
		}
	}
}
