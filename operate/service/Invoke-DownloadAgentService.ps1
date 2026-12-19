<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42f891c9-8b81-4f84-a567-4c9eaa355537
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna download agent extension service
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

# Runs in the shared launcher scope after the service VM is adopted or built.
# See https://yuruna.link/42e220c4-0008
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'serviceOpResult',
    Justification = 'The launcher reads this outcome when it closes the start operation.')]
param()

if ($startPart -ne $PSCommandPath) { throw "$PSCommandPath runs only inside Start-ExtensionService.ps1." }

# --- REGION: Resolve the VM address
. $resolveServiceVMAddress

# --- REGION: Configure Shared NAT forwarding
# See https://yuruna.link/42e220c4-0008
$bundleMode  = ''
$hostAddress = ''
if ($HostPlatform -eq 'host.macos.utm') {
    $bundleMode = [string](Get-UtmNetworkModeFromBundle -VMName $VMName)
    $uplinkMode = Resolve-UtmNetworkMode
    if ($bundleMode -and $uplinkMode -and $bundleMode -ne $uplinkMode) {
        Write-Warning "'$VMName' was built for '$bundleMode' networking but this host's uplink now wants '$uplinkMode' (Wi-Fi and Ethernet differ). The VM's baked addresses are for the old topology; run Stop-DownloadAgentVM.ps1 and then this script again to rebuild it."
    }
    # Host port 8082, not 80: on a Syzygy host the caching proxy
    # already forwards host :80 (its CA-cert endpoint) and pool-control holds
    # 8091, so this UI takes a host port of its own.
    if ($bundleMode -eq 'Shared') {
        if ($vmIP) {
            $mapped = Add-PortForwarding -Owner 'download-agent-service' -VMIP $vmIP -Port @() -PortRemap @{ 8082 = 80 } -Confirm:$false
            $hostAddress = [string](Get-BestHostIP)
            if ($mapped) { Write-Information "  Shared NAT: peers reach the download agent UI at http://${hostAddress}:8082/ (forwarded to ${vmIP}:80), not at the VM's address." -InformationAction Continue }
            else {
                Write-Warning "Shared NAT: could not forward host port 8082 to ${vmIP}:80; the download agent is reachable from this host only."
                $hostAddress = ''
            }
        } else {
            Write-Warning "Shared NAT: '$VMName' has no address yet, so no host port was forwarded; re-run once it has booted to publish the UI to the LAN."
        }
    }
}

# --- REGION: Probe service readiness
# See https://yuruna.link/42e220c4-0008
$readyTimeoutSeconds = Get-DownloadAgentServiceReadyTimeoutSeconds
$readyTimeoutMinutes = [int]($readyTimeoutSeconds / 60)

$daemonReady = $false
# A different question, kept apart from the one above: the daemon can be serving
# while THIS host has no route to it. That costs this host its local path and
# nothing else -- peers reach the daemon through its own announce -- so it
# suppresses the published URL without withdrawing the service.
$listeningButUnreachable = $false
$stillBuilding = $false
# $null until a wait actually runs, which is itself an answer: a verdict that was
# never taken is not a pass.
$endpoint = $null
# Re-points the host forward at an address the guest moved to: during the
# wait below, and when the guest is found again at another address.
$repointForwarder = {
    param($newAddress)
    $script:vmIP = $newAddress
    if ($HostPlatform -eq 'host.macos.utm' -and $bundleMode -eq 'Shared') {
        if (Add-PortForwarding -Owner 'download-agent-service' -VMIP $newAddress -Port @() -PortRemap @{ 8082 = 80 } -Confirm:$false) {
            $script:hostAddress = [string](Get-BestHostIP)
            Write-Verbose "  Re-pointed host :8082 -> ${newAddress}:80."
        }
    }
}
if ($vmIP) {
    Write-Verbose "VM '$VMName' is at $vmIP. Waiting up to $readyTimeoutMinutes min for the download agent to serve on :80 (first boot builds it in-guest)."
    Write-Verbose "  The wait extends itself while the guest reports it is still building; progress is printed as it happens."
    Write-Verbose "  Override the budget with YURUNA_DOWNLOAD_AGENT_SERVICE_READY_TIMEOUT_SECONDS."
    $endpoint = Wait-YurunaServiceVMDaemon -VMName $VMName -Port 80 `
        -TimeoutSeconds $readyTimeoutSeconds -Address $vmIP `
        -GuestKey 'guest.download-agent-service' -User 'download-agent-service-admin' `
        -ServiceLabel 'download-agent-service daemon' `
        -OnAddressChanged $repointForwarder
    if ($endpoint.Address) { $vmIP = $endpoint.Address }
    if ($endpoint.ExtendedSeconds -gt 0) {
        Write-Verbose ("  Waited $([int]($endpoint.WaitedSeconds / 60)) min in total -- the budget was extended by " +
                           "$([int]($endpoint.ExtendedSeconds / 60)) min because the guest reported it was still building.") -InformationAction Continue
    }
} else {
    Write-Warning ("Could not resolve the VM's IP after waiting ${ipWaitSeconds}s (Wait-VMIP); the VM IS running, so this is address " +
                   "discovery, not a boot failure. Asking the guest itself whether the daemon is up.")
    if (Get-Command Invoke-GuestSsh -ErrorAction SilentlyContinue) {
        $inGuest = $null
        try {
            $inGuest = Invoke-GuestSsh -VMName $VMName -GuestKey 'guest.download-agent-service' `
                -User 'download-agent-service-admin' -TimeoutSeconds 30 `
                -Command 'ss -ltn 2>/dev/null | grep -qE "(^|[^0-9]):80\b" && echo YURUNA_LISTENING || echo YURUNA_NOT_LISTENING'
        } catch { Write-Verbose "download-agent-service in-guest listener probe: $($_.Exception.Message)" }
        if ($inGuest -and "$($inGuest.output)" -match 'YURUNA_LISTENING') {
            $endpoint = [pscustomobject]@{
                Ready         = $false
                Unreachable   = $true
                StillBuilding = $false
                Address       = ''
                WaitedSeconds = $ipWaitSeconds
                ObservedState = 'the guest itself reports the daemon bound on :80; this host never resolved its address'
            }
        }
    }
}

# --- REGION: Recover the VM address
. $recoverServiceVMAddress

# --- REGION: Evaluate service readiness
# See https://yuruna.link/42e220c4-0008
$verdict = Get-ServiceVMReadinessVerdict -Endpoint $endpoint
# Every downstream branch reads these, and all three come from the one verdict:
# a bring-up cannot be "ready" in the banner and "not ready" in the marker.
$daemonReady             = ($verdict.Outcome -eq 'Ready' -or $verdict.Outcome -eq 'Unreachable')
$listeningButUnreachable = ($verdict.Outcome -eq 'Unreachable')
$stillBuilding           = ($verdict.Outcome -eq 'StillBuilding')

switch ($verdict.Outcome) {
    'Ready' {
        Write-Information "  The download agent is serving on :80." -InformationAction Continue
    }
    'Unreachable' {
        # Address-safe: this outcome is reached both with and without a resolved
        # address, and naming a host that was never resolved would print a
        # connection target that does not exist.
        $unreachableAt = if ($endpoint.Address) { "$($endpoint.Address):80" }
                         else { "it at all -- this host never resolved the guest's address" }
        Write-Warning @"
The download-agent-service daemon IS serving on :80 inside the guest (the guest was
asked directly), and this host cannot open a connection to $unreachableAt.

The daemon is listening. This host cannot reach the agent for image requests.
The daemon can still register itself with the pool through its own announce,
whose address the aggregator confirms by probing.

Worth checking if you want the local path back:
  * The guest firewall may be dropping :80 from outside (ufw).
  * On UTM Shared NAT, the host reaches the guest through the 192.168.64.0/24
    gateway only -- a bridged-mode address is not routable from here.
"@
    }
    'StillBuilding' {
        # Not a failure: the guest is working, it just needs longer than any
        # budget this script is willing to hold the operator for. It finishes on
        # its own, and the daemon registers with the pool through its own
        # announce -- so the honest report is "not yet", not "broken".
        Write-Warning @"
The download-agent-service guest is STILL BUILDING after $([int]($endpoint.WaitedSeconds / 60)) min (cloud-init: $($endpoint.CloudInitStatus)).
$(if ($endpoint.LastProgress) { "Last step seen: $($endpoint.LastProgress)`n" })
Nothing is broken and nothing needs fixing -- a first boot installs a Go toolchain
and compiles the daemon, which runs long on a slow arch or a cold package mirror.
The build finishes on its own and the daemon then registers itself with the pool.

The bring-up is NOT failed over this, so the run continues. To confirm once it is up:
  operate/service/Start-DownloadAgentVM.ps1     # adopts a VM that is already serving
To hold this script longer next time:
  `$env:YURUNA_DOWNLOAD_AGENT_SERVICE_READY_TIMEOUT_SECONDS = '5400'
"@
    }
}

# --- REGION: Report the deployed source
. $reportServiceVMSource

# --- REGION: Decide the start outcome
. $decideServiceStartOutcome

# --- REGION: Publish service readiness
# See https://yuruna.link/42fffc2c-0008
$downloadAgentBaseUrl = if ($startOutcome.Advertise -and -not $listeningButUnreachable) {
    Resolve-DownloadAgentServiceBaseUrl -VMIP ([string]$vmIP) -NetworkMode $bundleMode -HostAddress $hostAddress
} else { '' }
$imagesUnavailable = $false
if ($downloadAgentBaseUrl) {
    try {
        $agentStatus = Invoke-RestMethod -Method Get -Uri "$downloadAgentBaseUrl/api/v1/status" -TimeoutSec 5 -NoProxy -ErrorAction Stop
        $imagesUnavailable = $agentStatus.agent.imagesAvailable -eq $false
    } catch {
        Write-Verbose "Could not read download agent storage readiness: $($_.Exception.Message)"
    }
}
[void](Write-DownloadAgentMarker -RuntimeDir $runtimeDir -Active $startOutcome.Advertise -VMName $VMName -HostPlatform $HostPlatform -BaseUrl $downloadAgentBaseUrl)
try {
    Set-Variable -Name '__YurunaHostID' -Scope Global -Value (Get-YurunaHostID)
    Import-Module (Join-Path $ModulesDir 'Test.Capability.psm1') -Global -Force
    [void](Write-HostRegistrationRecord -HostPlatform $HostPlatform -RepoRoot $repoRoot)
} catch { Write-Verbose "registration refresh: $($_.Exception.Message)" }

if ($startOutcome.Degraded.Count -gt 0) {
    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.service_start_degraded' -Arguments @{ vmName = $VMName; names = ($startOutcome.Degraded -join ', ') })
}
if ($startOutcome.State -eq 'stop-requested') {
    Write-Verbose "  Stop: operate/service/Stop-DownloadAgentVM.ps1"
    exit $ExitFailure
}
if ($startOutcome.State -eq 'wrong-build') {
    Write-Verbose ""
    Write-Verbose "== Download agent start: FAILED (deployed an obsolete framework snapshot) =="
    Write-Verbose "  VM:   $VMName ($HostPlatform)"
    Write-Information "  The VM is up and the daemon is serving -- it is running the WRONG BUILD, not nothing." -InformationAction Continue
    Write-Verbose "  Stop: operate/service/Stop-DownloadAgentVM.ps1"
    exit $ExitFailure
}
if ($imagesUnavailable) {
    $serviceOpResult = 'failed'
    Write-Warning "The download agent is serving diagnostics, but /mnt/yuruna-images is unavailable. Check the image storage '$($imagesCfg.NetworkPath)' and the guest's NAS credential refresh log."
    exit $ExitFailure
}

if ($stillBuilding) {
    Write-Verbose ""
    Write-Information "== Download agent is STILL BUILDING (VM up, daemon not serving yet) ==" -InformationAction Continue
    Write-Verbose "  VM:   $VMName ($HostPlatform)"
    Write-Verbose "  Watch the build finish:"
    # Never an ssh line with a hole where the host should be: an address this
    # host never learned makes the command unrunnable AND hides the fact that is
    # actually blocking the reader.
    foreach ($hintLine in ((Format-GuestSshDiagnosticHint -User 'download-agent-service-admin' -Address ([string]$vmIP) -VMName $VMName `
                -Command 'sudo tail -f /var/log/cloud-init-output.log') -split "`r?`n")) {
        Write-Verbose "  $hintLine"
    }
    Write-Verbose "  Then:  operate/service/Start-DownloadAgentVM.ps1   (adopts it once it serves)"
    exit $ExitOk
}

if ($daemonReady) {
    Write-Verbose ""
    if ($listeningButUnreachable) {
        Write-Verbose "== Download agent is RUNNING (daemon serving on :80 in-guest; not reachable from this host) =="
    } else {
        Write-Verbose "== Download agent is READY (daemon serving on :80) =="
    }
    Write-Verbose "  VM:   $VMName ($HostPlatform)"
    if ($downloadAgentBaseUrl) {
        Write-Verbose "  UI:   $downloadAgentBaseUrl"
    } else {
        Write-Verbose "  UI:   not published -- this host cannot reach the daemon, so no URL is advertised. The pool still"
        Write-Verbose "        resolves the service from its own announce; the Yuruna hosts dashboard links it there."
    }
    if ($vmIP) { Write-Verbose "  SSH:  ssh download-agent-service-admin@$vmIP  (harness key authorized)" }
    Write-Verbose "  Stop: operate/service/Stop-DownloadAgentVM.ps1"
    Write-Verbose "  Unlock the UI's actions with the 6-character Lab token from the Yuruna hosts dashboard (docs/download-agent.md)."
    exit $ExitOk
}

# --- REGION: Collect failure diagnostics
# See https://yuruna.link/42fffc2c-000c
$failureDetail = if ($vmIP -and $recoveredIP -and $recoveredIP -ne [string]$vmIP) {
    "is NOT serving on :80 at $vmIP after $readyTimeoutMinutes min, nor at $recoveredIP, the other address this host could find for the guest"
} elseif ($vmIP) {
    "is NOT serving on :80 (VM $vmIP) after $readyTimeoutMinutes min"
} elseif ($recoveredIP) {
    "did not answer on :80 at $recoveredIP, the only address this host could find for the guest"
} else {
    "never got an address (no IP after ${ipWaitSeconds}s), so :80 was never probed"
}
Write-Warning "download agent $failureDetail -- $($verdict.Summary). Collecting in-guest diagnostics over the harness SSH key..."

# The MAC-match sweep above already ran on this path; reusing its answer keeps a
# second ICMP sweep out of a script that has already made the operator wait.
$diagIP = if ($vmIP) { [string]$vmIP } else { [string]$recoveredIP }
if (-not $diagIP) { Write-Information "  '$VMName' could not be located by any discovery route this host has." -InformationAction Continue }

Invoke-YurunaServiceVMFailureDiagnostic -ServiceName 'download-agent-service' -GuestKey 'guest.download-agent-service' -User 'download-agent-service-admin' -VMName $VMName -Address $diagIP
Write-Verbose ""
Write-Information "The download agent did not come up on :80. Reading the capture above:" -InformationAction Continue
Write-Information "  * cloud-init status 'running'  -> the in-guest build (golang) is still going; wait, then" -InformationAction Continue
Write-Verbose "                                    re-run to re-check (or raise YURUNA_DOWNLOAD_AGENT_SERVICE_READY_TIMEOUT_SECONDS)."
Write-Information "  * 'cifs_mount failed' / -111   -> check the configured share and the mount named in the guest log." -InformationAction Continue
Write-Information "  * a 'go build' / apt error     -> a package or source problem; the log tail shows the line." -InformationAction Continue
Write-Information "  * '/mnt/yuruna-pool' unmounted -> the pool share is unreachable; re-check the pool storage credential." -InformationAction Continue
Write-Verbose "                                    This affects audit persistence."
Write-Information "  * '/mnt/yuruna-images' unmounted -> verify the image storage and its credential." -InformationAction Continue
Write-Information "  * nothing at all over SSH      -> the console capture above is the remaining evidence." -InformationAction Continue
Write-Verbose "See docs/download-agent.md."
Write-Verbose ""
Write-Verbose "== Download agent start: FAILED (the daemon never served on :80) =="
Write-Verbose "  VM:   $VMName"
Write-Verbose "  Host: $HostPlatform"
Write-Verbose "  Stop: operate/service/Stop-DownloadAgentVM.ps1"
exit $ExitFailure
