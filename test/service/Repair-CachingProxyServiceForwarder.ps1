<#PSScriptInfo
.VERSION 2026.12.13
.GUID 42a369ad-01e2-44e3-b547-f5faae54a6ba
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS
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
    Verify the caching-proxy-service VM is reachable on the LAN and refresh the
    yuruna-caching-proxy-service state file. macOS/UTM only.

.DESCRIPTION
    Pre-bridged-mode this script revived dead host-side port forwarders.
    With VZBridgedNetworkDeviceAttachment (config.plist.template) the
    cache VM has its own LAN DHCP IP and there is no host-side forwarder
    layer to revive -- the LAN cable IS the data path. What can still
    drift is the state file under <runtime>/yuruna-caching-proxy-service.yml: an
    old shared-NAT IP from before the upgrade, or an empty entry from
    Stop-CachingProxyServiceVM. This script:

      1. Calls Test-CachingProxyServiceAvailable (state file only, no scan --
         see Yuruna.Host.psm1). Returns the URL or $null.
      2. Reports the cache URL + LAN IP for the operator.
      3. Tears down any leftover host-side forwarders from a prior
         shared-NAT cycle (Remove-PortMap), so a future Mac:3128 bind
         (e.g. another tool) does not conflict with stale pwsh
         subprocesses still listening from before the upgrade.

    Safe to re-run. NEVER touches: utmctl / the .utm bundle / the VM
    itself / Get-Image / cloud-init / system proxy / Wi-Fi / DNS.

    Auto-discovery: if the state file is empty (e.g. after
    Stop-CachingProxyServiceVM.ps1) there is nothing to consult and the script
    errors out. Re-run Start-CachingProxyServiceVM.ps1 to repopulate, or pass
    -CacheIP <lan-ip> to commit a known IP directly. LAN-wide cache discovery
    is a separate future feature.

.PARAMETER CacheIP
    Override auto-discovery. When provided, the LAN scan is skipped and
    this IP is committed to the state file (after a quick :3128 probe
    confirms it answers). Must be IPv4.

.EXAMPLE
    pwsh test/service/Repair-CachingProxyServiceForwarder.ps1

.EXAMPLE
    # State file has the wrong IP; you already know the right one:
    pwsh test/service/Repair-CachingProxyServiceForwarder.ps1 -CacheIP 192.168.7.150
#>

param(
    [string]$CacheIP
)

$global:InformationPreference = "Continue"
$global:ProgressPreference    = "SilentlyContinue"

# Every refusal below writes its Write-Error with -ErrorAction Continue before
# it exits: under a caller's ErrorActionPreference Stop a bare Write-Error
# would end this script before the exit that reports the code.
# A caller that runs this script with & would also lose the rest of the
# explanation after the first line.
if (-not $IsMacOS) {
    Write-Error "Repair-CachingProxyServiceForwarder.ps1 is macOS-only. On Hyper-V the External vSwitch keeps the cache LAN-direct with no host-side layer to repair." -ErrorAction Continue
    exit 1
}

# --- REGION: Initialize service runtime
Import-Module (Join-Path $PSScriptRoot '../modules/Test.Prelude.psm1') -Global -Force
$paths      = Initialize-YurunaEntryPoint -ScriptRoot $PSScriptRoot -InsideSubfolder
$RepoRoot   = $paths.RepoRoot
$ModulesDir = $paths.ModulesDir
# CachingProxyService kind loads Test.VMUtility + Test.CachingProxyService + Test.HostContract
# with -Global -Force, so the trio is in scope for the rest of the
# script.
Initialize-YurunaEntryPointModuleSet -For CachingProxyService -ModulesDir $ModulesDir

# --- REGION: Initialize host access
[void](Initialize-YurunaHost -RepoRoot $RepoRoot)
# Must come AFTER Initialize-YurunaHost so Save-/Read-CachingProxyServiceState survive.
# See https://yuruna.link/42aaf735-0006
Import-Module (Join-Path $ModulesDir 'Test.CachingProxyService.psm1') -Global -Force -Verbose:$false

$StateFile = Get-CachingProxyServiceStatePath
$httpPort  = Get-CachingProxyServicePort -Scheme http
$httpsPort = Get-CachingProxyServicePort -Scheme https

# --- REGION: Validate the arguments
if ($CacheIP -and -not (Test-IPAddress $CacheIP)) {
    Write-Error "CacheIp '$CacheIP' is not a valid IPv4 or IPv6 address." -ErrorAction Continue
    exit 1
}

# --- REGION: Remove legacy host-side forwarders
# See https://yuruna.link/42e220c4-0008
Write-Output ""
Write-Output "== Step 1: tear down any legacy host-side forwarders =="
[void](Remove-PortMap -Owner 'caching-proxy-service' -Confirm:$false)

# --- REGION: Resolve the VM address
Write-Output ""
Write-Output "== Step 2: locate the cache VM on the LAN =="
if ($CacheIP) {
    # Use the shared multi-attempt probe (3 attempts / 3000 ms / 200 ms backoff) rather than a
    # single 1500 ms connect: a healthy remote / Wi-Fi cache routinely takes 600 ms-1 s+ to
    # ACCEPT, so a one-shot 1500 ms deadline spuriously rejects the very IP the operator passed
    # to override the LAN scan.
    $probe = Invoke-CachingProxyServiceProbe -CacheIP $CacheIP -CacheSource '-CacheIP parameter'
    foreach ($probeLine in $probe.Lines) { Write-Output $probeLine }
    if (-not $probe.HttpProxyReachable) {
        Write-Error "${CacheIP}:${httpPort} did not answer squid HTTP after retries. The IP you passed is not serving squid. If the VM is up but on a different LAN IP, omit -CacheIP and let the LAN scan find it." -ErrorAction Continue
        exit 1
    }
    Write-Output "  -CacheIP parameter probed OK: ${CacheIP}:${httpPort} answered."
    $foundUrl = "http://$(Format-IPUrlHost $CacheIP):${httpPort}"
    [void](Save-CachingProxyServiceState -IPAddress $CacheIP -Confirm:$false)
} else {
    # Test-CachingProxyServiceAvailable does the state-file fast path + LAN
    # /24 scan + state refresh atomically. No need to re-implement here.
    $foundUrl = Test-CachingProxyServiceAvailable
    if (-not $foundUrl) {
        Write-Error "Could not locate yuruna-caching-proxy-service VM on the LAN." -ErrorAction Continue
        Write-Error "  Yuruna.Host.psm1's Test-CachingProxyServiceAvailable returned no URL." -ErrorAction Continue
        Write-Error "  If the VM is stopped/missing, rebuild with: pwsh test/service/Start-CachingProxyServiceVM.ps1" -ErrorAction Continue
        Write-Error "  If you already know the VM's LAN IP, rerun with:" -ErrorAction Continue
        Write-Error "    pwsh test/service/Repair-CachingProxyServiceForwarder.ps1 -CacheIP <lan-ip>" -ErrorAction Continue
        exit 1
    }
    $CacheIP = ([Uri]$foundUrl).IdnHost
}

# --- REGION: Report the service state
Write-Output ""
Write-Output "========"
Write-Output "== caching-proxy-service REACHABLE (LAN-direct) =="
Write-Output "========"
$urlHost = Format-IPUrlHost $CacheIP
Write-Output "  VM IP:       $CacheIP"
Write-Output "  Proxy URL:   $foundUrl"
Write-Output "  HTTPS bump:  http://${urlHost}:${httpsPort}"
Write-Output "  Grafana:     http://${urlHost}:3000"
Write-Output "  Recent 100:  http://${urlHost}:9302/"
Write-Output "  cachemgr:    ssh to the VM, then 'squidclient mgr:info'  (web UI dropped in Ubuntu 26.04)"
Write-Output "  CA cert:     http://${urlHost}/yuruna-squid-ca.crt"
Write-Output "  State file:  $StateFile  (refreshed)"
Write-Output "========"
exit 0
