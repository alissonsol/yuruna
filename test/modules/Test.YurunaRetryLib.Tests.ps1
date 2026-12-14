<#PSScriptInfo
.VERSION 2026.12.13
.GUID 421b43ea-86ef-4745-ba78-cc02250870e2
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test retry jitter transient-gate pester
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
.ICONURI
.EXTERNALMODULEDEPENDENCIES
.REQUIREDSCRIPTS
.EXTERNALSCRIPTDEPENDENCIES
.RELEASENOTES
.PRIVATEDATA
#>

#requires -version 7

<#
.SYNOPSIS
    Pester guard on automation/yuruna-retry.sh: the transient/permanent gate
    (a deterministic 404 fails fast; a 503/429/network error still retries) and
    the equal-jitter backoff (a random point in [delay/2, delay]).
.DESCRIPTION
    The whole lib is sourced inline under bash and exercised with a driver fed on
    stdin (no Windows/POSIX path to translate). The curl re-probe is stubbed with
    a shell `curl` returning a fixed status, so no network is touched. Skipped
    (passes) where bash is unavailable -- the live path is covered by the pool
    cycle, which sources this lib on every guest.
#>

BeforeAll {
$here     = Split-Path -Parent $PSCommandPath
$repoRoot = Split-Path -Parent (Split-Path -Parent $here)
$script:libPath  = Join-Path $repoRoot 'automation/yuruna-retry.sh'
$script:bash = Get-Command bash -ErrorAction SilentlyContinue
$script:lib = Get-Content -Raw -LiteralPath $script:libPath
function ConvertTo-BashStdin {
    <# .SYNOPSIS
        Ends a script with a comment line so it can be piped to bash.
        PowerShell on Windows ends text piped to a native command with CRLF, so
        the last line reaches bash with a stray CR: a final `fi` never closes,
        and a final "$@" gains a CR in its last argument. The comment line takes
        that CR and leaves every real line as written.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$Script)
    return $Script + "`n#"
}
function Invoke-RetryLibDriver {
    <# .SYNOPSIS
        Runs one deterministic driver against the cached guest retry library.
    .PARAMETER Driver
        Bash code appended after the library.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$Driver)
    return ((ConvertTo-BashStdin ($script:lib + "`n" + $Driver)) | & $script:bash.Source 2>$null | Select-Object -Last 1 | Out-String).Trim()
}

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

}

# --- REGION: Exported retry functions
Describe 'yuruna-retry.sh exported functions in a child Bash' {
    It 'preserves <Name> after the parent sources the library' -TestCases @(
        @{ Name = 'first-attempt success'; Attempts = '2'; SucceedAt = 1; ExpectedCalls = 1; ExpectedCode = 0; StrictSuccess = 'yes' }
        @{ Name = 'retry then success'; Attempts = '3'; SucceedAt = 3; ExpectedCalls = 3; ExpectedCode = 0; StrictSuccess = 'no' }
        @{ Name = 'exhaustion exit status'; Attempts = '2'; SucceedAt = 0; ExpectedCalls = 2; ExpectedCode = 9; StrictSuccess = 'no' }
        @{ Name = 'invalid configuration defaults'; Attempts = 'invalid'; SucceedAt = 0; ExpectedCalls = 5; ExpectedCode = 9; StrictSuccess = 'no' }
    ) {
        param($Name, $Attempts, $SucceedAt, $ExpectedCalls, $ExpectedCode, $StrictSuccess)
        if (-not $script:bash) { Set-ItResult -Skipped -Because 'bash is not available on this host'; return }
        # A fetched guest script inherits exported functions without sourcing
        # the library again; only the parent shell receives its source here.
        $driver = @'
bash -c '
set -euo pipefail
export YURUNA_RETRY_MAX_ATTEMPTS="$1" YURUNA_RETRY_DELAY_SECONDS=invalid
unset YURUNA_RETRY_CLASSIFY YURUNA_RETRY_RECORD YURUNA_RETRY_HEAL
unset YURUNA_RETRY_STALL_TIMEOUT_SECONDS
sleep() { :; }
calls=0
succeed_at="$2"
_probe() {
    calls=$((calls + 1))
    if [ "$calls" -eq "$succeed_at" ]; then return 0; fi
    return 9
}
rc=0
if [ "$3" = yes ]; then
    _yuruna_retry child_probe _probe
else
    _yuruna_retry child_probe _probe || rc=$?
fi
printf "RESULT:%s:%s\n" "$calls" "$rc"
exit "$rc"
' -- "$@"
'@
        $lines = @((ConvertTo-BashStdin ($script:lib + "`n" + $driver)) | & $script:bash.Source -s -- $Attempts $SucceedAt $StrictSuccess 2>&1)
        $actualCode = $LASTEXITCODE
        $output = ($lines | Out-String).Trim()
        Assert-Equal -Expected $ExpectedCode -Actual $actualCode -Because "$Name must preserve the wrapped command's status: $output"
        Assert-Match -Pattern "(?m)^RESULT:${ExpectedCalls}:${ExpectedCode}\r?$" -Actual $output `
            -Because "$Name must execute the command the expected number of times"
        Assert-False ($output -match 'command not found') 'every transitive retry helper must survive the child-shell boundary'
        if ($ExpectedCalls -gt 1) {
            $records = @($lines | ForEach-Object { "$_" } | Where-Object { $_ -like 'YURUNA_RETRY *' } |
                ForEach-Object { $_.Substring('YURUNA_RETRY '.Length) | ConvertFrom-Json })
            $failedAttempts = @($records | Where-Object { $_.event -eq 'attempt' })
            $expectedFailures = if ($ExpectedCode -eq 0) { $ExpectedCalls - 1 } else { $ExpectedCalls }
            Assert-Equal -Expected $expectedFailures -Actual $failedAttempts.Count -Because 'child retries must retain structured failure telemetry'
        }
    }

    It 'exports every library helper that an exported function calls' {
        if (-not $script:bash) { Set-ItResult -Skipped -Because 'bash is not available on this host'; return }
        # A payload inherits only exported functions: an exported function whose
        # helper stays unexported fails there with "command not found", while
        # every caller that sources the library still passes.
        $driver = @'
library_functions=$(declare -F | while read -r _ _ name; do printf '%s ' "$name"; done)
export library_functions
bash -c '
missing=""
while read -r _ _ caller; do
    body=$(declare -f "$caller")
    for callee in $library_functions; do
        [ "$callee" = "$caller" ] && continue
        if [[ "$body" =~ (^|[^A-Za-z0-9_])$callee([^A-Za-z0-9_]|$) ]] && ! declare -F "$callee" >/dev/null; then
            missing="$missing $caller->$callee"
        fi
    done
done < <(declare -F)
printf "MISSING:%s\n" "${missing# }"
'
'@
        Assert-StringEqual -Actual (Invoke-RetryLibDriver -Driver $driver) -Expected 'MISSING:' `
            -Because 'every helper an exported function calls must reach a child Bash with it'
    }
}

Describe 'yuruna-retry.sh transient gate + jitter (bash)' {
    It 'uses the same positive decimal configuration defaults as PowerShell' {
        if (-not $script:bash) { Set-ItResult -Skipped -Because 'bash is not available on this host'; return }
        Import-Module (Join-Path (Split-Path -Parent $script:libPath) 'Yuruna.Retry.psm1') -Force
        $variable = 'YURUNA_RETRY_CONSISTENCY_TEST'
        $previous = Save-YurunaTestEnvironment -Name $variable
        try {
            foreach ($raw in @('', '0', '-1', 'bad', '1.5', '1', '02', '08', '0008', ' +8 ', '2147483647', '2147483648', '99999999999999999999999')) {
                [Environment]::SetEnvironmentVariable($variable, $raw)
                $expected = Get-YurunaRetryDefault -EnvName $variable -Fallback 10
                $driver = $script:lib + "`n" + '_yuruna_retry_positive_integer "$1" 10'
                $actual = ((ConvertTo-BashStdin $driver) | & $script:bash.Source -s -- $raw 2>$null | Out-String).Trim()
                Assert-StringEqual -Actual $actual -Expected "$expected" -Because "retry default differs for '$raw'"
            }
        } finally { Restore-YurunaTestEnvironment -Saved $previous }
    }

    It 'executes the default attempts on invalid configuration and preserves the command failure' {
        if (-not $script:bash) { Set-ItResult -Skipped -Because 'bash is not available on this host'; return }
        $driver = @'
sleep() { :; }
_counted() { calls=$((calls + 1)); return 9; }
for raw in '' 0 -1 bad 2147483648 02 08; do
    calls=0
    YURUNA_RETRY_MAX_ATTEMPTS="$raw" YURUNA_RETRY_DELAY_SECONDS=bad \
        _yuruna_retry probe _counted >/dev/null 2>&1
    printf '%s:%s ' "$calls" "$?"
done
printf '\n'
'@
        $out = Invoke-RetryLibDriver -Driver $driver
        Assert-StringEqual -Actual $out -Expected '5:9 5:9 5:9 5:9 5:9 2:9 8:9' -Because 'a retry configuration must never turn an unexecuted command into success'
    }

    It 'classifies 404 permanent / 503 + 429 + network transient, fails fast on permanent, and jitters within [delay/2, delay]' {
        if (-not $script:bash) { Set-ItResult -Skipped -Because 'bash is not available on this host'; return }
        $driver = @'

r=""
# classifier: network transient -> 0, malformed URL -> 1
_yuruna_classify_curl 7  >/dev/null 2>&1; r="$r$? "
_yuruna_classify_curl 3  >/dev/null 2>&1; r="$r$? "
# HTTP-error (rc 22): re-probe stubbed to a fixed status. 404 -> permanent(1), 503/429 -> transient(0)
curl() { echo 404; }
YURUNA_RETRY_CURL_URL=x _yuruna_classify_curl 22 >/dev/null 2>&1; r="$r$? "
curl() { echo 503; }
YURUNA_RETRY_CURL_URL=x _yuruna_classify_curl 22 >/dev/null 2>&1; r="$r$? "
curl() { echo 429; }
YURUNA_RETRY_CURL_URL=x _yuruna_classify_curl 22 >/dev/null 2>&1; r="$r$? "
unset -f curl
# gate integration: a permanent rc (3) stops the ladder after exactly 1 attempt
_p() { return 3; }
a=$(YURUNA_RETRY_CLASSIFY=_yuruna_classify_curl YURUNA_RETRY_MAX_ATTEMPTS=5 YURUNA_RETRY_DELAY_SECONDS=1 _yuruna_retry t _p 2>&1 | grep -c 'attempt .* failed')
r="$r$a "
# jitter: a retried failure sleeps a value in [5,10] for a base delay of 10
_x() { return 9; }
sleep() { :; }
n=$(YURUNA_RETRY_MAX_ATTEMPTS=2 YURUNA_RETRY_DELAY_SECONDS=10 _yuruna_retry t _x 2>&1 | sed -n 's/.*sleeping \([0-9][0-9]*\)s before retry (backoff 10s.*/\1/p' | head -1)
if [ -n "$n" ] && [ "$n" -ge 5 ] && [ "$n" -le 10 ]; then r="${r}J"; else r="${r}j($n)"; fi
echo "$r"
'@
        $out = Invoke-RetryLibDriver -Driver $driver
        # rc7=transient(0) rc3=permanent(1) 404=permanent(1) 503=transient(0) 429=transient(0) | 1 attempt | jitter-in-band
        Assert-StringEqual -Actual $out -Expected '0 1 1 0 0 1 J' -Because "classifier/gate/jitter result was: '$out'"
    }

    It 'waits out a half-hour GitHub release outage, keeps other fetches at five attempts, and still stops on a 404' {
        # GitHub's release endpoints have answered 504 for most of half an hour
        # while the rest of github.com answered. Each stand-in attempt costs 16 s
        # of simulated time, as curl's own three retries did against those 504s,
        # and every sleep advances the same clock.
        if (-not $script:bash) { Set-ItResult -Skipped -Because 'bash is not available on this host'; return }
        $driver = @'
# The stubs own this clock; Bash's special variable would also add real time.
unset SECONDS
err=$(mktemp)
sleep() { naps="$naps $1"; SECONDS=$(( SECONDS + $1 )); }
curl() { case " $* " in *"%{http_code}"*) echo "$probe"; return 0 ;; esac; calls=$((calls + 1)); SECONDS=$(( SECONDS + 16 )); return 22; }
wget() { calls=$((calls + 1)); SECONDS=$(( SECONDS + 16 )); return 4; }
fetch() { calls=0; naps=""; SECONDS=0; "$@" 2>"$err"; rc=$?; end=$SECONDS; }
outcome() { grep '"event":"outcome"' "$err" | tail -1; }
r=""
probe=504
fetch curl_retry -fsSL -o /dev/null "https://github.com/PowerShell/PowerShell/releases/download/v7.6.9/hashes.sha256"
max=0; for n in $naps; do [ "$n" -gt "$max" ] && max=$n; done
[ "$rc" -eq 22 ] && r="${r}rc " || r="${r}rc($rc) "
# The last attempt starts before the window closes and ends 16 s later.
{ [ "$end" -ge 1800 ] && [ "$end" -le 1816 ]; } && r="${r}window " || r="${r}window($end) "
[ "$max" -le 120 ] && r="${r}cap " || r="${r}cap($max) "
[ "$calls" -gt 5 ] && r="${r}longer " || r="${r}longer($calls) "
rec=$(outcome); el=${rec##*'"elapsedSeconds":'}; el=${el%'}'}
{ printf '%s' "$rec" | grep -qF "\"outcome\":\"exhausted\",\"attempt\":${calls},\"maxAttempts\":${calls},\"rc\":22,\"windowSeconds\":1800,\"url\":\"https://github.com/PowerShell/PowerShell/releases/download/v7.6.9/hashes.sha256\",\"httpStatus\":504,\"elapsedSeconds\":${el}}" \
  && [ "$el" -ge 1800 ] && [ "$el" -le "$end" ]; } && r="${r}record " || r="${r}record(${rec}) "
fetch curl_retry -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/PowerShell/PowerShell/releases/latest"
{ [ "$end" -ge 1800 ] && [ "$calls" -gt 5 ]; } && r="${r}latest " || r="${r}latest($end/$calls) "
fetch wget_try -qO /dev/null "https://github.com/nats-io/nats-server/releases/download/v2.12.1/nats-server.tar.gz"
{ [ "$end" -ge 1800 ] && [ "$calls" -gt 5 ]; } && r="${r}wget " || r="${r}wget($end/$calls) "
fetch curl_retry -fsSL -o /dev/null "https://download.docker.com/linux/ubuntu/gpg"
{ [ "$calls" -eq 5 ] && ! grep -q windowSeconds "$err"; } && r="${r}other " || r="${r}other($calls) "
probe=404
fetch curl_retry -fsSL -o /dev/null "https://github.com/PowerShell/PowerShell/releases/download/v0.0.0/missing.tar.gz"
[ "$calls" -eq 1 ] && r="${r}permanent" || r="${r}permanent($calls)"
rm -f "$err"
echo "$r"
'@
        $out = Invoke-RetryLibDriver -Driver $driver
        Assert-StringEqual -Actual $out -Expected 'rc window cap longer record latest wget other permanent' -Because "release-window result was: '$out'"
    }

    It 'names the fetched URL without its credentials, the re-probed status and the elapsed seconds on its records' {
        # A pool-wide upstream outage is attributed from these records alone:
        # which URL failed, what it answered, and how long the call kept trying.
        if (-not $script:bash) { Set-ItResult -Skipped -Because 'bash is not available on this host'; return }
        $driver = @'
# The stubs own this clock; Bash's special variable would also add real time.
unset SECONDS
sleep() { SECONDS=$(( SECONDS + $1 )); }
curl() { case " $* " in *"%{http_code}"*) echo "$probe"; return 0 ;; esac; SECONDS=$(( SECONDS + 7 )); return 22; }
wget() { SECONDS=$(( SECONDS + 7 )); return 8; }
_down() { SECONDS=$(( SECONDS + 3 )); return 100; }
probe=000; SECONDS=0
YURUNA_RETRY_MAX_ATTEMPTS=2 curl_retry -fsSL -o /dev/null 'https://mirror:fixture-secret@downloads.example.org/pool/tool.tar.gz?token=fixture-token#part' || true
probe=404; SECONDS=0
wget_try -qO /dev/null 'https://downloads.example.org/pool/missing.tar.gz?sig=fixture-sig' || true
SECONDS=0
YURUNA_RETRY_MAX_ATTEMPTS=2 _yuruna_retry apt_retry _down || true
'@
        $lines = @((ConvertTo-BashStdin ($script:lib + "`n" + $driver)) | & $script:bash.Source 2>&1 | ForEach-Object { "$_" })
        $markers = @($lines | Where-Object { $_ -like 'YURUNA_RETRY *' })
        Assert-False ((@($markers) -join "`n") -match 'fixture-secret|fixture-token|fixture-sig|mirror:|#part') 'a record never carries the query, fragment or userinfo'
        $records = @($markers | ForEach-Object { $_.Substring('YURUNA_RETRY '.Length) | ConvertFrom-Json })
        Assert-Equal -Expected 8 -Actual $records.Count -Because "two attempts and an outcome per retried call, one attempt and an outcome for the 404: $($markers -join ' | ')"
        foreach ($record in $records) {
            Assert-True ($record.elapsedSeconds -is [long] -or $record.elapsedSeconds -is [int]) "every record carries elapsedSeconds: $($record | ConvertTo-Json -Compress)"
        }

        $curl = @($records | Where-Object { $_.label -ceq 'curl_retry' })
        Assert-Equal -Expected 3 -Actual $curl.Count -Because 'curl_retry: two attempts and the exhausted outcome'
        foreach ($record in $curl) {
            Assert-StringEqual -Actual $record.url -Expected 'https://downloads.example.org/pool/tool.tar.gz' -Because 'scheme, host and path only'
            Assert-Equal -Expected 0 -Actual ([int]$record.httpStatus) -Because 'a re-probe that got no answer reads 0'
        }
        Assert-Equal -Expected 7 -Actual ([int]$curl[0].elapsedSeconds) -Because 'the first simulated attempt took seven seconds'
        Assert-True ([int]$curl[1].elapsedSeconds -ge 19) 'the second attempt counts the first, its backoff and its own run'
        Assert-StringEqual -Actual $curl[2].outcome -Expected 'exhausted'
        Assert-Equal -Expected 0 -Actual ([int]$curl[2].elapsedSeconds - [int]$curl[1].elapsedSeconds) -Because 'the outcome closes the call when its last attempt failed'

        $wget = @($records | Where-Object { $_.label -ceq 'wget_try' })
        Assert-Equal -Expected 2 -Actual $wget.Count -Because 'a 404 stops wget_try after one attempt'
        Assert-StringEqual -Actual $wget[1].outcome -Expected 'permanent'
        foreach ($record in $wget) {
            Assert-StringEqual -Actual $record.url -Expected 'https://downloads.example.org/pool/missing.tar.gz'
            Assert-Equal -Expected 404 -Actual ([int]$record.httpStatus)
        }

        $apt = @($records | Where-Object { $_.label -ceq 'apt_retry' })
        Assert-Equal -Expected 3 -Actual $apt.Count -Because 'apt_retry: two attempts and the exhausted outcome'
        Assert-Equal -Expected 3 -Actual ([int]$apt[0].elapsedSeconds) -Because 'the first simulated apt attempt took three seconds'
        foreach ($record in $apt) {
            Assert-False ($record.PSObject.Properties.Name -contains 'url') 'only the URL wrappers name a URL, and a call never inherits another call''s'
            Assert-False ($record.PSObject.Properties.Name -contains 'httpStatus') 'nothing re-probed an apt failure'
        }
    }
    It 'advertises the safe-stall marker and wraps a bounded call in timeout --foreground' {
        # The marker is what lets a guest script ask for a wall-clock bound
        # without knowing which copy of this lib its image baked. It certifies
        # two properties, so both are asserted here rather than trusted:
        # --foreground (a bounded command that touches the console tty is
        # otherwise stopped by SIGTTIN/SIGTTOU) and the --kill-after backstop.
        # If the wrapper ever loses those flags the marker becomes a lie, and
        # every guest that gated on it starts killing apt the unsafe way.
        if (-not $script:bash) { Set-ItResult -Skipped -Because 'bash is not available on this host'; return }
        $driver = @'

r=""
[ "${YURUNA_RETRY_LIB_SAFE_STALL:-}" = "1" ] && r="${r}M " || r="${r}m(${YURUNA_RETRY_LIB_SAFE_STALL:-unset}) "
# A stubbed timeout records the exact argv the wrapper builds.
timeout() { echo "TARGS:$*"; return 0; }
o=$(YURUNA_RETRY_STALL_TIMEOUT_SECONDS=300 _yuruna_retry t true 2>&1)
case "$o" in
  *"TARGS:--foreground --kill-after=30 300 true"*) r="${r}B " ;;
  *) r="${r}b($o) " ;;
esac
# Default (no stall requested) must not wrap at all: that is the state an
# older baked lib's callers rely on, and the gate expands to empty for them.
# The command must also succeed on its single attempt: macOS has no
# /bin/true, and a command that is not found is retried with backoff.
c=0
o=$(YURUNA_RETRY_MAX_ATTEMPTS=1 _yuruna_retry t true 2>&1) || c=$?
case "$c:$o" in
  *TARGS:*) r="${r}u($o)" ;;
  0:*) r="${r}U" ;;
  *) r="${r}x($c:$o)" ;;
esac
echo "$r"
'@
        $out = Invoke-RetryLibDriver -Driver $driver
        Assert-StringEqual -Actual $out -Expected 'M B U' -Because "marker/wrap/no-wrap result was: '$out'"
    }
    It 'forces apt attempts non-interactive through sudo without breaking the stall hoist' {
        # See https://yuruna.link/42e220c4-0014
        # Inject debconf settings after sudo and keep env executable by timeout(1).
        if (-not $script:bash) { Set-ItResult -Skipped -Because 'bash is not available on this host'; return }
        # The library only bounds a command when timeout(1) exists; it is GNU
        # coreutils on a Linux guest and absent from a stock macOS host.
        & $script:bash.Source -c 'command -v timeout >/dev/null 2>&1'
        if ($LASTEXITCODE -ne 0) { Set-ItResult -Skipped -Because 'timeout(1) is not on this host, so the bounded apt leg cannot run'; return }
        $driver = @'

r=""
pre="env DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical"
# A real sudo/apt-get on PATH, not shell stubs: the stall hoist declines to
# bound a shell function, so a stubbed sudo would quietly test the unbounded
# path instead of the one under test. The fake sudo records argv and does NOT
# exec, and the fake apt-get shadows the host's own so nothing is installed.
d=$(mktemp -d) || { echo "no-tmpdir"; exit 0; }
printf '#!/bin/sh\necho "SUDOARGS:$*"\n' > "$d/sudo"
printf '#!/bin/sh\necho "APTENV:${DEBIAN_FRONTEND:-unset}/${DEBIAN_PRIORITY:-unset}"\n' > "$d/apt-get"
chmod +x "$d/sudo" "$d/apt-get"
PATH="$d:$PATH"
hash -r
if [ "$(command -v sudo)" != "$d/sudo" ] || [ "$(command -v apt-get)" != "$d/apt-get" ]; then
    rm -rf "$d"
    echo "shadow-not-executable"
    exit 0
fi
export YURUNA_RETRY_MAX_ATTEMPTS=1
sleep() { :; }

# Unbounded (the dist-upgrade shape): the prefix lands directly after sudo.
o=$(YURUNA_APT_STALL_TIMEOUT_SECONDS=0 apt_retry sudo apt-get dist-upgrade -y 2>&1)
case "$o" in
  *"SUDOARGS:$pre apt-get dist-upgrade -y"*) r="${r}N " ;;
  *) r="${r}n($o) " ;;
esac

# Bounded: timeout must still hoist INSIDE sudo, with the prefix inside it.
o=$(YURUNA_APT_STALL_TIMEOUT_SECONDS=300 apt_retry sudo apt-get update 2>&1)
case "$o" in
  *"SUDOARGS:timeout --foreground --kill-after=30 300 $pre apt-get update"*) r="${r}H " ;;
  *) r="${r}h($o) " ;;
esac

# Already root, so no sudo token to insert after: the variables still have to
# reach the tool, or a root-run guest keeps the hang the sudo path just lost.
o=$(YURUNA_APT_STALL_TIMEOUT_SECONDS=0 apt_retry apt-get install -y git 2>&1)
case "$o" in
  *"APTENV:noninteractive/critical"*) r="${r}R" ;;
  *) r="${r}r($o)" ;;
esac

rm -rf "$d"
echo "$r"
'@
        $out = Invoke-RetryLibDriver -Driver $driver
        Assert-StringEqual -Actual $out -Expected 'N H R' -Because "apt non-interactive/hoist result was: '$out'"
    }
    It 'purges a cached apt index that disagrees with its InRelease before the next attempt' {
        # See https://yuruna.link/4220a755-005e
        # offline_mode serves a stored object without asking the origin, and a
        # no-cache request does not change that, so only a PURGE frees the pair.
        if (-not $script:bash) { Set-ItResult -Skipped -Because 'bash is not available on this host'; return }
        $driver = @'

r=""
d=$(mktemp -d) || { echo "no-tmpdir"; exit 0; }
# Real executables on PATH, as in the test above. The fake apt-get fails its
# first call the way apt reports a mismatched pair; MODE picks the repository.
cat > "$d/apt-get" <<'EOF'
#!/bin/sh
n=$(cat "$CTR" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$CTR"
case "$MODE" in
  suite) u="https://repo.example/linux/dists/noble/stable/binary-arm64/Packages.bz2" ;;
  flat)  u="https://pkgs.example/core:/stable:/v1.37/deb/Packages" ;;
  other) echo "E: Failed to fetch https://repo.example/linux/dists/noble/InRelease  Could not connect to 10.0.0.5:3129" >&2; exit 100 ;;
esac
if [ "$n" -eq 1 ]; then
  echo "E: Failed to fetch $u  File has unexpected size (5 != 6). Mirror sync in progress? [IP: 10.0.0.5 3129]" >&2
  exit 100
fi
exit 0
EOF
cat > "$d/curl" <<'EOF'
#!/bin/sh
echo "$*" >> "$CURLLOG"
case "$*" in
  *" -I "*) printf 'HTTP/1.1 200 OK\r\nAge: 9\r\nServer: s\r\n' ;;
  *PURGE*) printf 200 ;;
esac
EOF
cat > "$d/apt-config" <<'EOF'
#!/bin/sh
[ -n "$PROXY" ] && echo "p_https='$PROXY'"
exit 0
EOF
chmod +x "$d/apt-get" "$d/curl" "$d/apt-config"
PATH="$d:$PATH"
hash -r
unset http_proxy https_proxy
export YURUNA_RETRY_MAX_ATTEMPTS=3 CURLLOG="$d/curl.log"
sleep() { :; }
p="--max-time 10 --proxy http://10.0.0.5:3129 -X PURGE"

export MODE=suite PROXY=http://10.0.0.5:3129 CTR="$d/c1"
o=$(apt_retry apt-get update -y 2>&1) && [ "$(cat "$d/c1")" = 2 ] && r="${r}R " || r="${r}r "
grep -qF -- "$p https://repo.example/linux/dists/noble/InRelease" "$d/curl.log" \
  && grep -qF -- "$p https://repo.example/linux/dists/noble/stable/binary-arm64/Packages.bz2" "$d/curl.log" && r="${r}S " || r="${r}s "
case "$o" in *"proxy copy of https://repo.example/linux/dists/noble/InRelease: HTTP/1.1 200 OK;Age: 9"*) r="${r}H " ;; *) r="${r}h " ;; esac

: > "$d/curl.log"; export MODE=flat CTR="$d/c2"
apt_retry apt-get update -y >/dev/null 2>&1
grep -qF -- "$p https://pkgs.example/core:/stable:/v1.37/deb/InRelease" "$d/curl.log" && r="${r}F " || r="${r}f "

: > "$d/curl.log"; export MODE=suite PROXY= CTR="$d/c3"
o=$(apt_retry apt-get update -y 2>&1)
[ ! -s "$d/curl.log" ] && case "$o" in *"no caching proxy for https"*) r="${r}X " ;; *) r="${r}x " ;; esac || r="${r}x "

: > "$d/curl.log"; export MODE=other PROXY=http://10.0.0.5:3129 CTR="$d/c4"
apt_retry apt-get update -y >/dev/null 2>&1 || true
[ ! -s "$d/curl.log" ] && [ "$(cat "$d/c4")" = 3 ] && r="${r}N" || r="${r}n"

rm -rf "$d"
echo "$r"
'@
        $out = Invoke-RetryLibDriver -Driver $driver
        Assert-StringEqual -Actual $out -Expected 'R S H F X N' -Because "apt index heal result was: '$out'"
    }
    It 'classifies wget exit codes (incl. re-probe on exit 8) and emits one YURUNA_RETRY marker per failed attempt' {
        if (-not $script:bash) { Set-ItResult -Skipped -Because 'bash is not available on this host'; return }
        $driver = @'

r=""
_yuruna_classify_wget 4 >/dev/null 2>&1; r="$r$? "   # net -> transient 0
_yuruna_classify_wget 6 >/dev/null 2>&1; r="$r$? "   # auth -> permanent 1
_yuruna_classify_wget 2 >/dev/null 2>&1; r="$r$? "   # parse -> permanent 1
curl() { echo 404; }
YURUNA_RETRY_WGET_URL=x _yuruna_classify_wget 8 >/dev/null 2>&1; r="$r$? "  # 404 -> permanent 1
curl() { echo 503; }
YURUNA_RETRY_WGET_URL=x _yuruna_classify_wget 8 >/dev/null 2>&1; r="$r$? "  # 503 -> transient 0
unset -f curl
# one structured marker per failed attempt, carrying stack/label/attempt/rc.
# Counting the attempt event specifically: the run also records one outcome
# event at the end, and a bare marker count would fold the two together.
_r9() { return 9; }
sleep() { :; }
mk=$(YURUNA_RETRY_MAX_ATTEMPTS=2 YURUNA_RETRY_DELAY_SECONDS=1 _yuruna_retry curl_retry _r9 2>&1 | grep -c '"event":"attempt"')
r="${r}${mk}"
echo "$r"
'@
        $out = Invoke-RetryLibDriver -Driver $driver
        # wget: net=0 auth=1 parse=1 404=1 503=0 | 2 markers over 2 failed attempts
        Assert-StringEqual -Actual $out -Expected '0 1 1 1 0 2' -Because "wget classifier + marker result was: '$out'"
    }
    It 'writes its verdict into the log a wrapped attempt appends to' {
        # The wrapper's prose goes to the CALLER's stderr, while the log an
        # attempt writes is opened around the attempt alone -- so a consumer
        # reading that log never sees a sentence the wrapper printed. The
        # outcome record is what reaches it.
        if (-not $script:bash) { Set-ItResult -Skipped -Because 'bash is not available on this host'; return }
        # The log is written and read back inside bash. A Windows path is not one
        # every host bash can open: WSL bash reads C:/x as a relative name.
        $driver = @'

d=$(mktemp -d)
log="$d/retry-record.log"
_fail() { return 7; }
_perm() { return 3; }
export YURUNA_RETRY_MAX_ATTEMPTS=2 YURUNA_RETRY_DELAY_SECONDS=1
sleep() { :; }
YURUNA_RETRY_RECORD="$log" _yuruna_retry exhaust_probe _fail >/dev/null 2>&1 || true
_classify() { return 1; }
YURUNA_RETRY_CLASSIFY=_classify YURUNA_RETRY_RECORD="$log" _yuruna_retry perm_probe _perm >/dev/null 2>&1 || true
if [ -f "$log" ]; then echo RECORD_FILE_EXISTS; cat "$log"; fi
rm -rf "$d"
'@
        $lines = @((ConvertTo-BashStdin ($script:lib + "`n" + $driver)) | & $script:bash.Source 2>$null)
        Assert-True ($lines -contains 'RECORD_FILE_EXISTS') 'the wrapper wrote no record file at all'
        $records = @($lines |
            Where-Object { $_ -like 'YURUNA_RETRY *' } |
            ForEach-Object { ConvertFrom-Json -InputObject $_.Substring('YURUNA_RETRY '.Length) })
        $outcomes = @($records | Where-Object { [string]$_.event -ceq 'outcome' })
        Assert-Equal -Expected 2 -Actual $outcomes.Count 'each run must record exactly one outcome'

        $exhausted = @($outcomes | Where-Object { [string]$_.outcome -ceq 'exhausted' })
        Assert-Equal -Expected 1 -Actual $exhausted.Count 'a run that used every attempt records exhausted'
        Assert-Equal -Expected 7 -Actual ([int]$exhausted[0].rc) 'the record carries the failing exit code'
        Assert-Equal -Expected 2 -Actual ([int]$exhausted[0].maxAttempts) 'and how many attempts it was allowed'

        $permanent = @($outcomes | Where-Object { [string]$_.outcome -ceq 'permanent' })
        Assert-Equal -Expected 1 -Actual $permanent.Count 'a classified-permanent failure records permanent, not exhausted'
        Assert-Equal -Expected 1 -Actual ([int]$permanent[0].attempt) 'and stops on the attempt that classified it'
    }

    It 'gives a consumer no sentence to recognize' {
        # The diagnostic reads these records. Matching the English
        # "all N attempts exhausted" would be wrong: the wrapper writes it to a stream that
        # log never receives -- so the check found nothing on any real run, and
        # would have followed the host's language even if it had.
        $here = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
        $diagnostic = [IO.File]::ReadAllText((Join-Path (Split-Path -Parent $here) 'automation/Get-SystemDiagnostic.ps1'))
        Assert-False ($diagnostic -match "(?i)-match\s+'[^']*attempts exhausted") `
            'the diagnostic recognizes the retry outcome by a sentence again'
        Assert-Match "\`$record\.event -cne 'outcome'" $diagnostic `
            'the diagnostic must select the outcome record, not any YURUNA_RETRY line'
    }

    It 'routes certificate failures through repair in <Shell> Bash and retries only after a repair' -TestCases @(
        @{ Shell = 'parent' }
        @{ Shell = 'child' }
    ) {
        param($Shell)
        if (-not $script:bash) { Set-ItResult -Skipped -Because 'bash is not available on this host'; return }
        if (-not (Get-Command openssl -ErrorAction SilentlyContinue)) { Set-ItResult -Skipped -Because 'openssl is not available on this host'; return }
        # A stale bump CA is the only cert failure a retry can survive, and only
        # after the anchor has actually been replaced. The stub stands in for the
        # trust store: TRUSTED tracks what a spider probe would see, and the
        # stubbed trust refresh flips it only when the served CA matches. The
        # served CA is a real certificate whose fingerprint the seed names, so
        # the pin check runs as it does on a guest.
        $rsa = [Security.Cryptography.RSA]::Create(2048)
        try {
            $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new(
                'CN=retry-lib fixture CA', $rsa, [Security.Cryptography.HashAlgorithmName]::SHA256,
                [Security.Cryptography.RSASignaturePadding]::Pkcs1)
            $certificate = $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddMinutes(-5), [DateTimeOffset]::UtcNow.AddDays(1))
        } finally { $rsa.Dispose() }
        $caPem = $certificate.ExportCertificatePem()
        $caSha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($certificate.RawData)).ToLowerInvariant()
        $certificate.Dispose()
        $driver = @'

r=""
TRUSTED=no; CA_SERVED=yes; HEAL_WORKS=yes
CA_PEM=$(mktemp)
cat > "$CA_PEM" <<'FIXTURE_PEM'
__CA_PEM__
FIXTURE_PEM
YURUNA_CA_SHA256=__CA_SHA__
YURUNA_CA_ANCHOR_FILE="$CA_PEM.anchor"
YURUNA_HOST_ENV_FILE="$CA_PEM.host.env"
wget() {
  case "$*" in
    *--spider*) [ "$TRUSTED" = yes ] && return 0 || return 1 ;;
    *ca.crt*)   [ "$CA_SERVED" = yes ] || return 1
                prev=""; for a in "$@"; do [ "$prev" = "-qO" ] && cp "$CA_PEM" "$a"; prev="$a"; done
                return 0 ;;
  esac; return 1
}
update-ca-certificates() { :; }
sudo() {
  if [ "$1" = update-ca-certificates ] && [ "$HEAL_WORKS" = yes ]; then TRUSTED=yes; fi
  return 0
}
YURUNA_HOST_SERVICE_IP=10.0.0.2; YURUNA_HOST_SERVICE_PORT=8080
# no bump in front of the guest -> nothing to repair, so a cert failure is the
# far end's certificate and retrying it is pointless
https_proxy=""
yuruna_ca_selfheal >/dev/null 2>&1; r="$r$? "                       # 1
_yuruna_classify_curl 60 >/dev/null 2>&1; r="$r$? "                 # 1 permanent
# bump present and already trusted -> same verdict, without a fetch
https_proxy="http://10.0.0.1:3129/"; TRUSTED=yes
yuruna_ca_selfheal >/dev/null 2>&1; r="$r$? "                       # 1
_yuruna_classify_curl 60 >/dev/null 2>&1; r="$r$? "                 # 1 permanent
# stale CA the host service can replace -> repaired, so spend a retry
TRUSTED=no
yuruna_ca_selfheal >/dev/null 2>&1; r="$r$? "                       # 0
TRUSTED=no; _yuruna_classify_curl 60 >/dev/null 2>&1; r="$r$? "     # 0 transient
TRUSTED=no; _yuruna_classify_wget 5 >/dev/null 2>&1; r="$r$? "      # 0 transient
# a CA that arrives but does not match the bump -> tried and still untrusted
TRUSTED=no; HEAL_WORKS=no
yuruna_ca_selfheal >/dev/null 2>&1; r="$r$? "                       # 2
_yuruna_classify_curl 60 >/dev/null 2>&1; r="$r$? "                 # 1 permanent
# nothing usable served at all -> same, and never a silent pass
TRUSTED=no; CA_SERVED=no
yuruna_ca_selfheal >/dev/null 2>&1; r="$r$? "                       # 2
# the ladder stops on the first attempt once the anchor cannot be repaired
_c60() { return 60; }
a=$(YURUNA_RETRY_CLASSIFY=_yuruna_classify_curl YURUNA_RETRY_MAX_ATTEMPTS=5 YURUNA_RETRY_DELAY_SECONDS=1 _yuruna_retry t _c60 2>&1 | grep -c 'attempt .* failed')
r="$r$a "
# a served CA that is not the one the seed names -> never installed
TRUSTED=no; CA_SERVED=yes; HEAL_WORKS=yes
YURUNA_CA_SHA256=0000000000000000000000000000000000000000000000000000000000000000
yuruna_ca_selfheal >/dev/null 2>&1; r="$r$? "                       # 2
[ "$TRUSTED" = no ] && r="${r}untouched " || r="${r}refreshed "     # untouched
# no fingerprint in host.env -> nothing fetched over HTTP becomes an anchor
YURUNA_CA_SHA256=""
yuruna_ca_selfheal >/dev/null 2>&1; r="$r$? "                       # 2
[ "$TRUSTED" = no ] && r="${r}untouched" || r="${r}refreshed"       # untouched
rm -f "$CA_PEM"
echo "$r"
'@
        $driver = $driver.Replace('__CA_PEM__', $caPem.Trim()).Replace('__CA_SHA__', $caSha)
        if ($Shell -eq 'child') {
            $driver = "bash <<'YURUNA_CHILD_BASH'`n" + $driver + "`nYURUNA_CHILD_BASH`n"
        }
        $out = Invoke-RetryLibDriver -Driver $driver
        Assert-StringEqual -Actual $out -Expected '1 1 1 1 0 0 0 2 1 2 1 2 untouched 2 untouched' -Because "cert-failure re-anchor result was: '$out'"
    }
}

# --- REGION: Pinned-digest verification
Describe 'yuruna_verify_sha256' {
    It 'accepts only a file whose SHA-256 equals a well-formed pin, in <Shell> Bash' -TestCases @(
        @{ Shell = 'parent' }, @{ Shell = 'child' }
    ) {
        param($Shell)
        if (-not $script:bash) { Set-ItResult -Skipped -Because 'bash is not available on this host'; return }
        $driver = @'
f="$(mktemp)"; printf 'artifact\n' > "$f"
good="$(sha256sum "$f")"; good="${good%% *}"
r=""
yuruna_verify_sha256 "$f" "$good" artifact >/dev/null 2>&1; r="$r$? "
yuruna_verify_sha256 "$f" "${good^^}" artifact >/dev/null 2>&1; r="$r$? "
yuruna_verify_sha256 "$f" 0000000000000000000000000000000000000000000000000000000000000000 artifact >/dev/null 2>&1; r="$r$? "
yuruna_verify_sha256 "$f" "" artifact >/dev/null 2>&1; r="$r$? "
yuruna_verify_sha256 "$f" "${good:0:63}" artifact >/dev/null 2>&1; r="$r$? "
yuruna_verify_sha256 "$f.missing" "$good" artifact >/dev/null 2>&1; r="$r$? "
msg="$(yuruna_verify_sha256 "$f" "" artifact 2>&1)"
case "$msg" in *"no valid pinned digest for artifact"*) r="${r}named" ;; *) r="${r}unnamed" ;; esac
rm -f "$f"
echo "$r"
'@
        if ($Shell -eq 'child') {
            $driver = "bash <<'YURUNA_CHILD_BASH'`n" + $driver + "`nYURUNA_CHILD_BASH`n"
        }
        $out = Invoke-RetryLibDriver -Driver $driver
        Assert-StringEqual -Actual $out -Expected '0 0 1 1 1 1 named' -Because "verification results were: '$out'"
    }
}
