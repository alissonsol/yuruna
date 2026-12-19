<#PSScriptInfo
.VERSION 2026.12.18
.GUID 421ff7ed-6fcc-4816-b558-d052d6a39c1a
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna host address dhcp beacon sidecar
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
    Long-running sidecar that keeps the pool directory's idea of this host's
    address true.

.DESCRIPTION
    Ticks Invoke-HostAddressBeaconTick on a short interval for as long as the
    host service is up: notices an address change, refreshes the host's own
    address records, announces to the aggregator, and nudges the squid log.

    A DETACHED PROCESS rather than a timer inside the host service, for the
    same reason the pool push forwarder is one -- and one more. The host
    service's accept loop serves one request at a time and wakes only to renew
    its liveness lease, so work there would hold every request behind it, and
    it is the process being watched. A System.Threading.Timer cannot help
    either: its callback runs on a thread pool thread with no runspace, where a
    PowerShell script block throws (the trap Test.RunnerHeartbeat documents),
    and this work is PowerShell -- HTTP calls and file writes -- not something
    a compiled callback could do. A separate process is the only shape that
    ticks on time without either constraint.

    Bound to the host service's lifetime because that service is what the
    beacon advertises: announcing an address nothing answers on would be
    worse than announcing nothing. It re-announces on start, on change, and on
    a periodic beat, so its own restarts, the collector's restarts, and the
    host renumbering all converge without anyone deciding which happened.

    Single-instance via a PID+start-ticks lock claimed before anything
    expensive runs, the same shape the pool push forwarder uses: a repeated
    host-service start must not stack beacons, and a lock naming a dead
    PID must not wedge the next one out.

    Each loop also runs one service-census tick (Invoke-YurunaServiceCensusTick),
    beside the announce tick rather than inside it: the announce returns early
    unless the address moved or its interval elapsed, while the census has to
    observe the service VMs on every pass to have fresh evidence when a
    refresh needs it. This is the one long-lived host process that ticks on
    time, which is why the census rides here. The tick is bounded to five
    seconds and calls nothing that talks to the hypervisor's control channel
    (a wedged UTM would otherwise stall the beacon itself). A census that
    fails to import or to run never ends the beacon; the announce keeps its
    schedule either way.

    Each loop also runs one listener watch (Invoke-StatusListenerWatch): when
    the host service's liveness lease has read wedged on two passes in a row
    and the service does not answer, the beacon runs Start-HostService.ps1
    -NonDestructive -ReplaceWedged, which stops that listener and starts a new
    one without the full start's sweeps, so a wedged listener is replaced in
    the middle of a cycle. The beacon keeps running across the replacement: it
    follows server.pid.

.PARAMETER RuntimeDir
    The runtime directory holding host.uuid and ipaddresses.txt. Defaults to
    $env:YURUNA_RUNTIME_DIR.

.PARAMETER CacheAddress
    The caching proxy machine's address. Defaults to
    $env:YURUNA_CACHING_PROXY_SERVICE_IP. Empty makes the beacon look for an
    aggregator that answers (Resolve-HostAddressBeaconDirectory); until one
    does, the beacon reduces to keeping the local records honest.

.PARAMETER HostServicePort
    The port this host's host service listens on.

.PARAMETER IntervalSeconds
    Seconds between ticks. A tick that finds the address unchanged and the
    beacon interval unelapsed does nothing and touches no network, so this is
    cheap to keep short.
#>

param(
    [string]$RuntimeDir   = $env:YURUNA_RUNTIME_DIR,
    [string]$CacheAddress = $env:YURUNA_CACHING_PROXY_SERVICE_IP,
    [int]$HostServicePort      = 8080,
    [int]$IntervalSeconds = 15
)

Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
# The level the process that started this one resolved (YURUNA_LOG_LEVEL).
Import-Module (Join-Path $PSScriptRoot 'Test.LogLevel.psm1') -DisableNameChecking
Use-LogLevelFromEnv
$ErrorActionPreference = 'Continue'
# This process exists to leave a record; its stdout is captured to
# hostaddress.beacon.out. The default SilentlyContinue would discard every
# Write-Information the tick emits.
$InformationPreference = 'Continue'

if ([string]::IsNullOrWhiteSpace($RuntimeDir) -or -not (Test-Path -LiteralPath $RuntimeDir)) {
    Write-Verbose 'host address beacon: no runtime directory; exiting.'
    return
}

# --- REGION: Single-instance lock
# See https://yuruna.link/42d38664-001e
# An OS-HELD exclusive handle, not a parsed PID file: opened FileShare::None and
# kept open for the whole run, so the kernel releases it even on SIGKILL. Taken
# BEFORE the module imports below, which pull in the host driver and take
# seconds -- long enough for two beacons spawned seconds apart to both clear a
# later check. File contents are diagnostics only.
$lockPath = Join-Path $RuntimeDir 'hostaddress.beacon.lock'
$script:LockStream = $null
try {
    $script:LockStream = [System.IO.File]::Open(
        $lockPath, [System.IO.FileMode]::OpenOrCreate,
        [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
} catch {
    Write-Verbose 'host address beacon: another beacon holds the lock; exiting.'
    return
}
try {
    $script:LockStream.SetLength(0)
    $stamp = [System.Text.Encoding]::UTF8.GetBytes(
        (@{ pid = $PID; startedUtc = (Get-Date).ToUniversalTime().ToString('o') } | ConvertTo-Json -Compress))
    $script:LockStream.Write($stamp, 0, $stamp.Length)
    $script:LockStream.Flush()
} catch {
    Write-Verbose "host address beacon: could not stamp the lock -- $($_.Exception.Message)"
}

Import-Module (Join-Path $PSScriptRoot 'Test.HostAddressBeacon.psm1') -Force -DisableNameChecking

# The host driver owns "what address does this host answer on" -- it is the
# one question whose answer differs per platform, so it is imported rather
# than reimplemented. Without it there is nothing to beacon.
$repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
$hostFolder = ''
try {
    Import-Module (Join-Path $PSScriptRoot 'Test.HostDetection.psm1') -Force -DisableNameChecking
    # -HostPlatform is Mandatory, so calling Get-HostDriverPath bare does not fail --
    # it PROMPTS, and a prompt in a detached sidecar with no console blocks
    # forever. Resolve the type first and pass it explicitly.
    $detectedType = [string](Get-HostPlatform)
    if (-not [string]::IsNullOrWhiteSpace($detectedType)) {
        # Already repo-relative and prefixed ('framework/host/ubuntu.kvm'), so it is
        # joined to the repo root, not to a 'host' directory.
        $hostFolder = [string](Get-HostDriverPath -HostPlatform $detectedType)
    }
} catch {
    Write-Verbose "host address beacon: host detection failed -- $($_.Exception.Message)"
}
if ([string]::IsNullOrWhiteSpace($hostFolder)) { return }
$hostDriver = Join-Path $repoRoot $hostFolder | Join-Path -ChildPath 'modules/Yuruna.Host.psm1'
if (-not (Test-Path -LiteralPath $hostDriver)) {
    Write-Verbose "host address beacon: no host driver at '$hostDriver'; exiting."
    return
}
Import-Module $hostDriver -Force

# --- REGION: Service census
# Imported after the driver, whose passive resolver the census looks up by
# name. A census that cannot load leaves the beacon announcing as before.
$censusReady = $false
try {
    Import-Module (Join-Path $PSScriptRoot 'Test.ServiceCensus.psm1') -Global -Force -DisableNameChecking -ErrorAction Stop
    $censusReady = [bool](Get-Command -Name 'Invoke-YurunaServiceCensusTick' -ErrorAction SilentlyContinue)
} catch {
    Write-Verbose "host address beacon: service census unavailable -- $($_.Exception.Message)"
}

# --- REGION: Listener watch
# A watch that cannot load leaves the beacon announcing as before.
$watchReady = $false
try {
    Import-Module (Join-Path $PSScriptRoot 'Test.HostControlRoute.psm1') -Force -DisableNameChecking -ErrorAction Stop
    $watchReady = [bool](Get-Command -Name 'Invoke-StatusListenerWatch' -ErrorAction SilentlyContinue)
} catch {
    Write-Verbose "host address beacon: listener watch unavailable -- $($_.Exception.Message)"
}
$listenerWatch = @{ WedgedPasses = 0 }
$probeListener = {
    try {
        $null = Invoke-WebRequest -Uri "http://localhost:$HostServicePort/status/" -TimeoutSec 5 -UseBasicParsing -ErrorAction Stop -Verbose:$false
        return $true
    } catch { return $false }
}
# The replacement runs as its own process, as the non-destructive start must, and
# is bounded by the deadline it is handed plus a margin for its own exit.
$replaceListener = {
    $env:YURUNA_RUNTIME_DIR = $RuntimeDir
    $starter = Join-Path $repoRoot 'operate/service/Start-HostService.ps1'
    $deadline = [Environment]::TickCount64 + 90000
    $options = @{
        FilePath = (Get-Process -ID $PID).Path; PassThru = $true
        ArgumentList = @('-NoProfile', '-NonInteractive', '-File', ('"' + $starter + '"'), '-NonDestructive', '-ReplaceWedged', '-Port', "$HostServicePort", '-DeadlineTickMs', "$deadline")
        RedirectStandardOutput = (Join-Path $RuntimeDir 'status-replace.out'); RedirectStandardError = (Join-Path $RuntimeDir 'status-replace.err')
    }
    if ($IsWindows) { $options.WindowStyle = 'Hidden' }
    $process = Start-Process @options
    if (-not $process.WaitForExit(100000)) { return -1 }
    return $process.ExitCode
}

# The host service's PID file is the liveness signal this beacon follows.
# Read once per tick rather than cached: the service can be restarted under a
# running beacon, and the beacon should keep going for the new one rather than
# exit on a PID that changed underneath it.
$serverPidPath = Join-Path $RuntimeDir 'server.pid'
function Test-HostServiceLive {
    if (-not (Test-Path -LiteralPath $serverPidPath)) { return $false }
    try {
        $svcPid = [int]((Get-Content -Raw -LiteralPath $serverPidPath -ErrorAction Stop).Trim())
        $null = Get-Process -ID $svcPid -ErrorAction Stop
        return $true
    } catch { return $false }
}

try {
    Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_187e3a1cf693b7a5' -Arguments @{ intervalSeconds = "${IntervalSeconds}"; cacheAddress = "$CacheAddress" }) -InformationAction Continue
    # A short grace at the top: this process is spawned alongside the host
    # service, so server.pid may not exist yet on the first tick or two, and
    # exiting on that race would leave the pool with no push path at all.
    $grace = 6
    while ($true) {
        if (-not (Test-HostServiceLive)) {
            if ($grace -le 0) {
                Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_ff5d44dc6a9f0d66') -InformationAction Continue
                break
            }
            $grace--
        } else {
            $grace = 0
        }
        try {
            $current = [string](Get-BeaconHostAddress)
            if ($current) {
                $directory = Resolve-HostAddressBeaconDirectory -Pinned $CacheAddress
                $null = Invoke-HostAddressBeaconTick -RuntimeDir $RuntimeDir -CurrentAddress $current `
                    -CacheAddress $directory -HostServicePort $HostServicePort
            }
        } catch {
            # A tick must never end the beacon: the next one may well succeed,
            # and a host with no beacon is a host the pool loses track of.
            Write-Verbose "host address beacon tick: $($_.Exception.Message)"
        }
        if ($censusReady) {
            try {
                $null = Invoke-YurunaServiceCensusTick -RuntimeDir $RuntimeDir -BudgetMilliseconds 5000 -Confirm:$false
            } catch {
                Write-Verbose "host address beacon census tick: $($_.Exception.Message)"
            }
        }
        if ($watchReady) {
            try {
                $null = Invoke-StatusListenerWatch -RuntimeDir $RuntimeDir -State $listenerWatch -Probe $probeListener -Replace $replaceListener
            } catch {
                Write-Verbose "host address beacon listener watch: $($_.Exception.Message)"
            }
        }
        Start-Sleep -Seconds $IntervalSeconds
    }
} finally {
    # Releasing the handle is what frees the slot. Removing the file is
    # cosmetic -- the next beacon opens it exclusively either way.
    if ($script:LockStream) { $script:LockStream.Dispose(); $script:LockStream = $null }
    Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
}
