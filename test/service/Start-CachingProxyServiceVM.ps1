<#PSScriptInfo
.VERSION 2026.12.07
.GUID 42647c3a-19a7-4931-b638-07791d5f0b1b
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
    Brings up the yuruna-caching-proxy-service VM and exposes its ports
    (80, 3128, 3129, 3000, 9302) directly on the LAN or through host forwarding. See docs/caching.md
    for remote-client setup, elevation requirements (Windows admin;
    macOS `sudo -E` to bind :80), and the external-cache sources
    (vmStart.cachingProxyIp probed first, YURUNA_CACHING_PROXY_SERVICE_IP as
    fallback) that make this a no-op.
.DESCRIPTION
    Interactive starts offer an optional GitHub token with input hidden. Enter
    keeps the stored token or anonymous access. Supplying a token saves it in
    the host's authentication vault and selects a full VM rebuild to apply it.
    Captured and noninteractive starts use the existing vault without prompting.
    Normal output reports and checks the lab dashboard URL.
    On macOS, an explicit UTM network mode rebuilds a cache on a different
    network even when its services are healthy.

.PARAMETER VMName
    Name for the cache VM. Default: yuruna-caching-proxy-service.

.PARAMETER MacAddress
    Optional stable MAC address for the cache VM's NIC, accepted as
    AA:BB:CC:DD:EE:FF, AA-BB-CC-DD-EE-FF, or AABBCCDDEEFF. Without it,
    every rebuild gets a fresh random MAC, so the DHCP server leases a
    new IP each time. With it, the operator can create a one-time DHCP
    reservation on the LAN router (or libvirt/UTM NAT DHCP) and the
    cache VM's IP is known and stable across rebuilds. Use a
    locally-administered unicast address (first octet 02/06/0A/0E),
    distinct per host -- two hosts on one LAN must not share a MAC.
.PARAMETER AllowPseudoLocale
    Enable developer pseudo locales for the rebuilt service VM. Disabled by default.
.PARAMETER RepairPoolCaTrust
    Enabled by default. Force a full rebuild, then enroll this builder's verified
    public signing key on pool hosts through authenticated control requests after
    readiness. Keeps existing CA pins and settings. Automatic recovery reports
    pending hosts without blocking a ready proxy; explicitly supplying this switch
    requires every discovered host to succeed. Explicitly pass
    -RepairPoolCaTrust:$false to retain adopt-if-healthy startup and best-effort enrollment.
.PARAMETER SkipGitMirrorTokenPrompt
    Use the stored GitHub credential without offering to replace it.
    Syzygy uses this after reviewing the lab settings.
.PARAMETER DashboardLine
    Optional reference used by Start-Syzygy to display the dashboard line after
    the remaining services start. The dashboard probe still runs here.
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidDefaultValueSwitchParameter', '', Justification='Recovery is the default; the switch preserves existing explicit opt-in and opt-out calls.')]
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Position = 0)]
    [string]$VMName = "yuruna-caching-proxy-service",
    [Parameter()]
    [string]$MacAddress,
    # Force a full destroy+rebuild even when a healthy proxy already exists.
    # With -RepairPoolCaTrust:$false, adopt-if-healthy skips the rebuild
    # when the VM is running and its probe has no FAIL (squid, ssl-bump, Grafana;
    # CA checks only warn). Pass this after a base-image or config change to rebuild.
    [switch]$ForceRebuild,
    # See https://yuruna.link/42e220c4-0008
    [switch]$Lab,
    [switch]$AllowPseudoLocale,
    [switch]$RepairPoolCaTrust = $true,
    [switch]$SkipGitMirrorTokenPrompt,
    [ref]$DashboardLine
)

# --- REGION: Confirm the service operation
# See https://yuruna.link/42e220c4-0008
if (-not $PSCmdlet.ShouldProcess($VMName, 'Start or rebuild the service VM and configure host services')) { return }

$dashboardOutput = @{}
if ($DashboardLine) { $dashboardOutput.DashboardLine = $DashboardLine }

function Write-CachingProxyLandingPageStatus {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$CacheIp, [string]$LanIp, [ref]$DashboardLine, [switch]$LineOnly)

    $forwarded = $LanIp -and $LanIp -ne $CacheIp
    $address = if ($LanIp) { $LanIp } else { $CacheIp }
    $route = if ($forwarded) { 'Forwarded' }
        elseif ($LanIp) { 'LanDirect' }
        else { 'CacheAddress' }
    $uri = [UriBuilder]::new('http', $address, 80, '/').Uri
    $line = "$(Get-YurunaSyzygyDashboardLabel -Route $route): $($uri.AbsoluteUri)"
    if ($DashboardLine) { $DashboardLine.Value = $line }
    else { Write-Output "  $line" }
    if ($LineOnly) { return }

    $timeout = @{ TimeoutSec = 5 }
    if ((Get-Command Invoke-WebRequest).Parameters.ContainsKey('OperationTimeoutSeconds')) { $timeout.OperationTimeoutSeconds = 5 }
    $failure = try {
        $response = Invoke-WebRequest -Uri $uri -Method Get -NoProxy -MaximumRedirection 0 -SkipHttpErrorCheck `
            -ErrorAction Stop -Verbose:$false @timeout
        if ([int]$response.StatusCode -ne 200) {
            "HTTP $($response.StatusCode)"
        } else {
            $content = if ($response.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($response.Content) } else { [string]$response.Content }
            if ($content -notmatch '<title>\s*Yuruna\s*</title>') { 'HTTP 200 served a different page' }
        }
    } catch { $_.Exception.Message }
    if ($failure) {
        $guidance = if ($forwarded) {
            $guestUrl = [UriBuilder]::new('http', $CacheIp, 80, '/').Uri.AbsoluteUri
            "Check the host's port 80 forwarder and firewall. Test $guestUrl directly from the host."
        } else { 'Check Apache and the caching proxy service inside the VM.' }
        Write-Warning "Could not verify the lab dashboard at $($uri.AbsoluteUri) ($failure). $guidance"
    }
}

$global:InformationPreference = "Continue"
$global:ProgressPreference    = "SilentlyContinue"

# --- REGION: Initialize service runtime
# See https://yuruna.link/42fffc2c-000b
# See https://yuruna.link/42162449-0004
# After the preference assignments above on purpose: an explicit level is the
# operator's choice and replaces this script's own default.
Import-Module (Join-Path $PSScriptRoot '../modules/Test.LogLevel.psm1') -Global -Force -DisableNameChecking
Use-LogLevelFromEnv

# Every refusal below writes its Write-Error with -ErrorAction Continue before
# it exits: under a caller's ErrorActionPreference Stop a bare Write-Error
# would end this script before the exit that reports the code.
if ($VMName -notmatch '^[a-zA-Z0-9._-]+$') {
    Write-Error "Invalid VMName '$VMName'. Only alphanumeric, dot, hyphen, and underscore are allowed." -ErrorAction Continue
    exit 1
}

# --- REGION: Elevation check
# See https://yuruna.link/42e220c4-0008
if ($IsWindows -and -not ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole] "Administrator")) {
    Write-Output ""
    Write-Output "This script requires elevation (Run as Administrator)."
    Write-Output "Start-CachingProxyServiceVM needs an elevated session to:"
    Write-Output "  * query Hyper-V for the VHD folder (Get-VMHost)"
    Write-Output "  * create and remove the '$VMName' VM and its disk"
    Write-Output "  * set the host proxy (WinINet) and netsh portproxy rules"
    Write-Output "Re-launch PowerShell as Administrator and run this script again."
    Write-Error "Start-CachingProxyServiceVM requires Administrator on Windows. Nothing was changed." -ErrorAction Continue
    exit 1
}

# --- REGION: Clear the inherited proxy environment
# Pre-flight: drop inherited proxy env vars from THIS process and its
# children so .NET HttpClient downloads go DIRECT (a stale upstream IP
# would fail every Get-Image / virt-install / qemu-img call before the
# cache exists). Rationale and scope: https://yuruna.link/42f6b05f-003c
$proxyEnvVars = @(
    'HTTP_PROXY',  'http_proxy',
    'HTTPS_PROXY', 'https_proxy',
    'NO_PROXY',    'no_proxy',
    'ALL_PROXY',   'all_proxy',
    'YURUNA_CACHING_PROXY_SERVICE_IP'
)
# See https://yuruna.link/42e220c4-0008
$cpRuntimeDir = if ($env:YURUNA_RUNTIME_DIR) { $env:YURUNA_RUNTIME_DIR } else { Join-Path $PSScriptRoot '../status/runtime' }
# A proxy URL can carry a user and password, so the cleared values are
# neither kept nor logged. An older copy of them, written for a restore that
# nothing performs, is removed.
Remove-Item -LiteralPath (Join-Path $cpRuntimeDir '.caching-proxy-service.env.json') -Force -ErrorAction SilentlyContinue
$clearedProxy = @()
foreach ($pv in $proxyEnvVars) {
    $envProvPath = "Env:$pv"
    if (Test-Path -LiteralPath $envProvPath) {
        $clearedProxy += $pv
        Remove-Item -LiteralPath $envProvPath -ErrorAction SilentlyContinue
    }
}
if ($clearedProxy.Count -gt 0) {
    Write-Verbose "Pre-flight: cleared inherited proxy env vars from this process so cache bring-up reaches the public Internet directly (caller's shell untouched): $($clearedProxy -join ', ')"
}

# --- REGION: Initialize host access
# Canonical path bundle + CachingProxyService module kind (Test.VMUtility,
# Test.CachingProxyService, Test.HostContract -- the union every caching-proxy-service
# entry-point script needs).
Import-Module (Join-Path $PSScriptRoot '../modules/Test.Prelude.psm1') -Global -Force
$paths      = Initialize-YurunaEntryPoint -ScriptRoot $PSScriptRoot -InsideSubfolder
$RepoRoot   = $paths.RepoRoot
$ModulesDir = $paths.ModulesDir
Initialize-YurunaEntryPointModuleSet -For CachingProxyService -ModulesDir $ModulesDir
Import-Module (Join-Path $ModulesDir 'Test.SyzygyDiscovery.psm1') -DisableNameChecking -Verbose:$false

# Normalize + validate the optional stable MAC NOW, before any teardown or
# download work, so a typo'd value stops the run while nothing has changed.
# The canonical colon form is what every platform New-VM.ps1 accepts; each
# reformats to its hypervisor's native notation.
if ($MacAddress) {
    Import-Module (Join-Path $RepoRoot 'automation/Yuruna.Common.psm1') -Force -DisableNameChecking
    $MacAddress = ConvertTo-YurunaMacAddress -MacAddress $MacAddress
    if (-not $MacAddress) {
        Write-Error "Invalid -MacAddress (see warning above). Nothing was changed." -ErrorAction Continue
        exit 1
    }
    Write-Verbose "Cache VM NIC will use stable MAC $MacAddress (set a DHCP reservation for it to pin the cache IP)."
}

# --- REGION: Configure optional Git mirror authentication
# The libvirt relaunch cannot prompt. Persist the answer before it, and carry
# only the rebuild decision so a healthy VM cannot retain its old credential.
if (-not $SkipGitMirrorTokenPrompt -and (Initialize-CachingProxyGitMirrorToken -Confirm:$false)) {
    $ForceRebuild = $true
    $PSBoundParameters['ForceRebuild'] = $true
}

# Recovery must publish a statement from the current seed and builder, even
# when the old VM still passes its ordinary proxy health checks.
if ($RepairPoolCaTrust) {
    $ForceRebuild = $true
    $PSBoundParameters['ForceRebuild'] = $true
}

# Auto-relaunch under sg libvirt on host.ubuntu.kvm when this shell's
# group set is stale -- Start-CachingProxyServiceVM on Linux provisions the cache
# VM via virt-install and queries its IP via virsh, both of which need
# libvirt-socket access. No-op on macOS / Windows / fresh shells.
Invoke-LibvirtGroupReExecIfNeeded -HostType (Get-HostType) -ScriptPath $PSCommandPath -BoundParameters $PSBoundParameters

# See https://yuruna.link/42e220c4-0008
if ($IsMacOS -or $IsLinux) {
    Write-Verbose ""
    Write-Verbose "Note: bringing up the cache proxy uses sudo -- you may be prompted for your password."
    Write-Verbose "  Elevation is needed to:"
    if ($IsMacOS) {
        Write-Verbose "    * clear the macOS system HTTP/HTTPS proxy (networksetup)"
    } else {
        Write-Verbose "    * wipe machine-wide host proxy config (/etc/environment, apt)"
        Write-Verbose "    * if needed, build/heal the 'yuruna-external' libvirt bridge"
        Write-Verbose "      (nmcli or netplan, plus cleanup of any half-built leftovers)"
    }
    Write-Verbose "    * if needed, stop whatever still holds the status-service port"
    Write-Verbose "      (a root-owned server from an earlier run keeps this one from binding)"
}

if ($IsMacOS) {
    $HostType = 'macos.utm'
    $UtmDir   = "$HOME/yuruna/guest.nosync/$VMName.utm"
} elseif ($IsWindows) {
    $HostType = 'windows.hyper-v'
} elseif ($IsLinux) {
    $HostType = 'ubuntu.kvm'
} else {
    Write-Error "Unsupported host. Start-CachingProxyServiceVM.ps1 runs on macOS (UTM), Windows (Hyper-V), or Linux (KVM/libvirt)." -ErrorAction Continue
    exit 1
}

# --- REGION: Resolve the VM builder
# See https://yuruna.link/42e220c4-0008
# See https://yuruna.link/42f52e37-0020
# Resolved ahead of Preflight and the start intent: a missing builder script
# stops the run before anything is recorded or changed.
$HostDir = Join-Path $RepoRoot "host/$HostType/guest.caching-proxy-service"

Import-Module (Join-Path $RepoRoot 'host/modules/Yuruna.Image.psm1') -Force
try {
    $ImageFile = (Get-UbuntuExtensionImageInfo -HostType $HostType).BaseImageFile
} catch {
    Write-Error $_.Exception.Message -ErrorAction Continue
    exit 1
}

$PasswordFile = Get-CachingProxyServiceStatePath

$GetImageScript = Join-Path $HostDir 'Get-Image.ps1'
$NewVMScript    = Join-Path $HostDir 'New-VM.ps1'

foreach ($p in @($GetImageScript, $NewVMScript)) {
    if (-not (Test-Path $p)) { Write-Error "Missing required script: $p" -ErrorAction Continue; exit 1 }
}

# --- REGION: Preflight
# See https://yuruna.link/42e5cdfd-0031
Write-Verbose ""
Write-Verbose "== Step 0: plan + preflight =="

$preflightErrors = @()
$plannedBridge   = $null   # set on Linux to the Get-YurunaExternalNetworkPlan result

if ($IsLinux) {
    # --- REGION: Hard requirements -- without these the cache VM cannot boot
    if (-not (Test-Path -LiteralPath '/dev/kvm')) {
        $preflightErrors += "/dev/kvm is missing -- KVM acceleration unavailable (kvm.ko not loaded, or VT-x/AMD-V disabled in firmware). The cache VM cannot boot."
    }
    $libvirtdActive = ((& systemctl is-active libvirtd 2>$null) | Out-String).Trim()
    if ($libvirtdActive -ne 'active') {
        $preflightErrors += "libvirtd is not active (state: '$libvirtdActive'). Start it with: sudo systemctl enable --now libvirtd"
    }

    # --- REGION: Bridge plan -- does the bridge step perturb host networking?
    # Decided NOW and told to the operator before anything is touched.
    Import-Module (Join-Path $RepoRoot 'host/ubuntu.kvm/modules/Yuruna.Host.psm1') -Force -DisableNameChecking
    if ($env:YURUNA_EXTERNAL_BRIDGE_SKIP -eq '1') {
        Write-Verbose "  Network plan: bridge step SKIPPED (YURUNA_EXTERNAL_BRIDGE_SKIP=1)."
        Write-Verbose "    Cache VM will use libvirt NAT 'default' (reachable from this host only)."
    } else {
        $plannedBridge = Get-YurunaExternalNetworkPlan
        Write-Verbose "  Network plan: $($plannedBridge.Action)"
        foreach ($line in ($plannedBridge.Explanation -split "`r?`n")) {
            Write-Verbose "    $line"
        }
        if ($plannedBridge.WillChangeHostNetworking) {
            Write-Verbose ""
            Write-Verbose "  >> This run WILL briefly interrupt host networking (detail above).  <<"
            Write-Verbose "  >> Proceeding automatically and unattended. To keep the cache VM   <<"
            Write-Verbose "  >> on host-only NAT and avoid the change, re-run with              <<"
            Write-Verbose "  >>   YURUNA_EXTERNAL_BRIDGE_SKIP=1 test/service/Start-CachingProxyServiceVM.ps1        <<"
        }
    }
}

if ($preflightErrors.Count -gt 0) {
    Write-Verbose ""
    Write-Verbose "  Preflight FAILED -- the run cannot succeed. Nothing was created:"
    foreach ($e in $preflightErrors) { Write-Output "    - $e" }
    Write-Error "Start-CachingProxyServiceVM preflight failed ($($preflightErrors.Count) blocking issue(s)). Resolve the above and re-run." -ErrorAction Continue
    exit 1
}

# See https://yuruna.link/42e5cdfd-0032
$proxyWipeReason = if ($IsMacOS) {
    "clear the macOS system HTTP/HTTPS proxy (networksetup)"
} else {
    "wipe machine-wide host proxy config (/etc/environment, apt)"
}
$sudoReasons = @($proxyWipeReason)
# Step 2.5 starts the status service, and the port it needs can still be held by
# a root-owned server from an earlier run -- which only root can stop. Priming
# for it HERE keeps the promise the preflight prints ("proceeding unattended, no
# further prompts"): without it, the takeover would have to raise a second
# password prompt in the middle of the bring-up, or give up and refuse.
$sudoReasons += 'stop a leftover root-owned holder of the status-service port, if one is still there'
if ($IsLinux -and $plannedBridge -and $plannedBridge.WillChangeHostNetworking) {
    # The reuse-network plan branch flags a heal/rebuild without always
    # resolving the NIC -- don't render an empty '' into the prompt.
    $sudoReasons += if ($plannedBridge.Nic) {
        "build Linux bridge '$($plannedBridge.BridgeName)' on NIC '$($plannedBridge.Nic)' via nmcli/netplan (sweeping half-built leftovers first)"
    } else {
        "heal or rebuild Linux bridge '$($plannedBridge.BridgeName)' for the existing 'yuruna-external' network"
    }
}
[void](Initialize-SudoCache -Reasons $sudoReasons)

Write-Verbose "  Preflight OK -- proceeding unattended (no further prompts)."

# --- REGION: Record the start intent
# See https://yuruna.link/42e220c4-0008
Import-Module (Join-Path $RepoRoot 'automation/Yuruna.Globalization.psm1') -Global -DisableNameChecking
Import-Module (Join-Path $ModulesDir 'Test.ServiceCensus.psm1') -Global -Force -DisableNameChecking
$serviceOp = Enter-YurunaServiceOperation -Key 'caching-proxy' -VMName $VMName -Operation Start -Script 'Start-CachingProxyServiceVM.ps1' -Confirm:$false
if (-not $serviceOp.Proceed) {
    Write-Error $serviceOp.Message -ErrorAction Continue
    exit 1
}
# Every exit below runs the outer finally at the end of this file, which
# records the result and releases the operation lock even inside a long-lived
# shell.
$serviceOpResult = 'failed'
try {

# --- REGION: Acquire the service lifecycle lock
# Hold one lock across VM replacement and host port-map changes.
# See https://yuruna.link/42e220c4-0008
$cpLock = Enter-CachingProxyServiceLock -RuntimeDir $cpRuntimeDir -Role 'rebuild' -TimeoutSeconds 30
if (-not $cpLock.Acquired) {
    Write-Error "Another caching-proxy-service bring-up holds the lock (PID $($cpLock.HolderPid)). Refusing a second concurrent destroy/rebuild -- wait for it to finish (or stop that process), then re-run. Run Stop-CachingProxyServiceVM.ps1 to clear an abandoned lock." -ErrorAction Continue
    exit 1
}

# Release on every exit: this script can share the caller's long-lived PID.
# See https://yuruna.link/42e220c4-0008
try {

# --- REGION: Adopt a healthy VM
# Load the host contract so Get-VMState / Test-CacheVMOnExternalNetwork /
# Add-PortMap resolve for the probe + exposure re-assert. The Test.CachingProxyService
# re-import afterward is mandatory, not redundant.
# See https://yuruna.link/42aaf735-0006
if (-not $ForceRebuild) {
    Import-Module (Join-Path $PSScriptRoot '../modules/Test.HostContract.psm1') -Force
    [void](Initialize-YurunaHost -RepoRoot (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))
    Import-Module (Join-Path $PSScriptRoot '../modules/Test.CachingProxyService.psm1') -Global -Force -Verbose:$false
    $cpAdopt = Test-CachingProxyServiceAdoptable -VMName $VMName
    if ($cpAdopt.Adoptable -and $IsMacOS -and $env:YURUNA_UTM_SERVICE_NETWORK_MODE -in 'Bridged', 'Shared') {
        $installedMode = Get-UtmNetworkModeFromBundle -VMName $VMName
        $requestedMode = Resolve-UtmNetworkMode
        if ($installedMode -and $installedMode -ne $requestedMode) {
            $cpAdopt.Adoptable = $false
            $cpAdopt.Reason = "UTM network mode $installedMode -> $requestedMode"
        }
    }
    if ($cpAdopt.Adoptable) {
        Write-Verbose ""
        Write-Verbose "== Adopting the healthy '$VMName' at $($cpAdopt.Ip) (pass -ForceRebuild to rebuild from scratch) =="
        Write-Verbose "  squid, ssl-bump and Grafana answered (CA checks only warn) -- skipping destroy/rebuild + ~15-min discovery;"
        Write-Verbose "  re-asserting host-side services + port maps only."
        # Host services the running VM depends on -- best-effort (no hard-fail):
        # we are NOT minting a new client cert here, so a down config service just
        # means the VM keeps its current baked creds until it is back up.
        Import-Module (Join-Path $ModulesDir 'Test.Config.psm1') -Global -Force
        $cpAdoptConfig = Read-TestConfig -Path (Join-Path $PSScriptRoot '../test.config.yml')
        [void](Start-YurunaStatusServiceIfEnabled -Config $cpAdoptConfig -StartScript (Join-Path $PSScriptRoot 'Start-StatusService.ps1'))
        [void](Start-YurunaConfigServiceIfEnabled -Config $cpAdoptConfig -StartScript (Join-Path $PSScriptRoot 'Start-ConfigService.ps1'))
        # Re-assert LAN exposure (idempotent; replaces the cache's own
        # forwarders and no other owner's): LAN-direct
        # (bridged/external) needs no forwarder; a NAT'd cache gets host port maps.
        # Best-effort -- the per-cycle runner re-applies port maps regardless.
        $adoptLanIp = $null
        try {
            if (Test-CacheVMOnExternalNetwork -VMName $VMName) {
                Write-Verbose "  Cache VM is LAN-direct (bridged/external) -- no host port-forwarders needed."
                [void](Remove-PortMap -Owner 'caching-proxy-service' -Confirm:$false)
                $adoptLanIp = $cpAdopt.Ip
            } else {
                $adoptHttpPort  = Get-CachingProxyServicePort -Scheme http
                $adoptHttpsPort = Get-CachingProxyServicePort -Scheme https
                if (Add-PortMap -Owner 'caching-proxy-service' -VMIp $cpAdopt.Ip `
                        -Port (Get-CachingProxyServiceExposedPort -HttpPort $adoptHttpPort -HttpsPort $adoptHttpsPort) `
                        -PortRemap @{8022 = 22} -Confirm:$false) {
                    $adoptLanIp = Get-BestHostIp
                    Write-Verbose "  Re-applied host port-forwarders to the cache at $($cpAdopt.Ip)."
                } else { Write-Warning "  Cache port forwarding was incomplete. The cache is reachable from this host at $($cpAdopt.Ip). Check the port 80 mapping before using the host address for the lab dashboard." }
            }
        } catch {
            Write-Warning "  Port-map refresh on adopt failed: $($_.Exception.Message). The per-cycle runner re-applies port maps, so this is non-fatal."
        }
        # Record the live address: unchanged in the usual case, and a repair
        # when DHCP moved the proxy since the record was written.
        Import-Module (Join-Path $PSScriptRoot '../modules/Test.CachingProxyService.psm1') -Global -Force -Verbose:$false
        if ($cpAdopt.Moved) { Write-Warning "  $($cpAdopt.Reason): the recorded caching-proxy address is updated to $($cpAdopt.Ip)." }
        [void](Save-CachingProxyServiceState -IpAddress $cpAdopt.Ip -Confirm:$false)
        Write-Verbose ""
        Write-Verbose "========"
        Write-Output "== caching-proxy-service ADOPTED (already healthy -- no rebuild) =="
        Write-Verbose "========"
        Write-Verbose "  VM name:  $VMName"
        Write-Verbose "  VM IP:    $($cpAdopt.Ip)"
        Write-Verbose "  Detail:   verified healthy; skipped the ~15-min destroy/rebuild/discovery."
        Write-Verbose "            Pass -ForceRebuild to force a fresh build (e.g. after an image/config change)."
        Write-Verbose "========"
        [void](Exit-CachingProxyServiceLock -Handle $cpLock)
        Write-CachingProxyLandingPageStatus -CacheIp $cpAdopt.Ip -LanIp $adoptLanIp @dashboardOutput
        $serviceOpResult = 'confirmed'
        exit 0
    }
    Write-Verbose ""
    Write-Verbose "== Cannot adopt '$VMName' ($($cpAdopt.Reason)) -- performing a full rebuild. =="
} else {
    Write-Verbose ""
    Write-Verbose "== -ForceRebuild specified -- rebuilding '$VMName' from scratch (adopt fast-path skipped). =="
}

# A stop published while this start was preparing wins: nothing is torn down
# or built for a request that no longer stands (the outer finally reports the
# newer one).
if (-not (Test-YurunaServiceOperationCurrent -Context $serviceOp)) { exit 1 }

# --- REGION: Check the build plan
# The builder's plan runs while the working proxy is still in place, so a
# refused input (SSH key, vault password, seed templates, guest network) stops
# the rebuild before Step 1 tears anything down.
Import-Module (Join-Path $ModulesDir 'Test.ServiceVm.psm1') -Global -DisableNameChecking -Verbose:$false
$cpPlan = Test-YurunaServiceVmBuildPlan -BuilderPath $NewVMScript -VMName $VMName -AllowPseudoLocale:$AllowPseudoLocale
if (-not $cpPlan.Ok) {
    Write-Error $cpPlan.Error -ErrorAction Continue
    exit 1
}
$cpBuildDegraded = @()

# --- REGION: Remove existing VM
Write-Verbose ""
Write-Verbose "== Step 1: cleanup previous '$VMName' VM =="

# See https://yuruna.link/42e5cdfd-0033
try {
    Import-Module (Join-Path $PSScriptRoot '../modules/Test.HostContract.psm1') -Force
    [void](Initialize-YurunaHost -RepoRoot (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))
    [void](Remove-HostProxy -Confirm:$false)
} catch {
    Write-Warning "  Remove-HostProxy failed: $($_.Exception.Message). Cleanup will continue."
}
# The entry point also removes the VM, before the platform builder runs.
# Capture its only CA key here so the builder can reuse the persisted pair.
Import-Module (Join-Path $ModulesDir 'Test.CachingProxyService.psm1') -Global -Force -DisableNameChecking
$preservedCa = Get-YurunaBumpCa -Create -ReadExistingCa {
    if ((Get-VMState -VMName $VMName) -ne 'absent') {
        $existingAddress = Get-VMIp -VMName $VMName
        if (-not $existingAddress) { throw 'bump-ca-migration-address-unavailable: existing proxy preserved' }
        Get-CachingProxyServiceLegacyCa -VMName $VMName -Address $existingAddress
    }
} -Confirm:$false
if (-not $preservedCa) { throw 'bump-ca-unavailable: existing proxy preserved' }
$poolRepairArgs = @{}
if ((Get-VMState -VMName $VMName) -ne 'absent') {
    # A new aggregator has not yet rediscovered stopped hosts. Keep the old
    # inventory in memory across teardown so recovery can reach those hosts.
    $previousProxyAddress = Get-VMIp -VMName $VMName
    if ($previousProxyAddress) {
        try {
            $previousProxyUrl = 'http://' + (Format-IpUrlHost $previousProxyAddress)
            $previousPool = Invoke-RestMethod -Uri "${previousProxyUrl}:9400/api/v1/pool-status" -NoProxy -TimeoutSec 15 -MaximumRedirection 0 -ErrorAction Stop
            if (@($previousPool.hosts).Count -gt 0) { $poolRepairArgs.HostRecord = @($previousPool.hosts) }
        } catch {
            Write-Warning 'Could not retain the previous pool inventory; recovery will use the rebuilt aggregator inventory.'
        }
    }
}
if ($IsMacOS) {
    # See https://yuruna.link/42e5cdfd-0033
    try {
        Import-Module (Join-Path $PSScriptRoot '../modules/Test.HostContract.psm1') -Force
        [void](Initialize-YurunaHost -RepoRoot (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))
        [void](Remove-PortMap -Owner 'caching-proxy-service' -Confirm:$false)
    } catch {
        Write-Warning "  Remove-PortMap (legacy forwarder cleanup) failed: $($_.Exception.Message). Cleanup will continue."
    }
    # Kill any UTM dialog watchdog left over from a prior run that exited
    # before its Step 4 Stop, so it isn't still auto-clicking UTM dialogs.
    # Yuruna.Host (loaded by Initialize-YurunaHost above) exports it.
    if (Get-Command Stop-UtmDialogWatchdog -ErrorAction SilentlyContinue) { Stop-UtmDialogWatchdog }
    # The host contract removes registration and private VM files; keep the base image.
    # See https://yuruna.link/42e220c4-0004
    if ((Get-VMState -VMName $VMName) -ne 'absent') {
        Write-Verbose "  Prior VM registered with UTM -- stopping and deleting..."
        [void](Remove-VM -VMName $VMName -Confirm:$false)
    } else {
        Write-Verbose "  No prior VM registered with UTM."
    }
} elseif ($IsWindows) {
    # The host contract removes registration and private VM files; keep the base image.
    # See https://yuruna.link/42e220c4-0004
    if ((Get-VMState -VMName $VMName) -ne 'absent') {
        Write-Verbose "  Prior VM found (state: $(Get-VMState -VMName $VMName)) -- stopping and removing..."
        [void](Stop-VM -VMName $VMName -Force -Confirm:$false)
        [void](Remove-VM -VMName $VMName -Confirm:$false)
    } else {
        Write-Verbose "  No prior VM registered with Hyper-V."
    }
} elseif ($IsLinux) {
    # The host contract removes registration and private VM files; keep the base image.
    # See https://yuruna.link/42e220c4-0004
    if ((Get-VMState -VMName $VMName) -ne 'absent') {
        Write-Verbose "  Prior VM registered with libvirt -- destroying and undefining..."
        [void](Remove-VM -VMName $VMName -Confirm:$false)
    } else {
        Write-Verbose "  No prior VM registered with libvirt."
    }

    # --- REGION: Configure the external bridge
    # Promote the cache VM off libvirt's NAT 'default' network onto the
    # bridged 'yuruna-external' network so other LAN hosts can reach it.
    # Unattended; YURUNA_EXTERNAL_BRIDGE_SKIP=1 short-circuits it.
    # See the operator reference in docs/caching.md (yuruna-external bridge bring-up).
    Import-Module (Join-Path $RepoRoot 'host/ubuntu.kvm/modules/Yuruna.Host.psm1') -Force -DisableNameChecking
    if ($env:YURUNA_EXTERNAL_BRIDGE_SKIP -eq '1') {
        Write-Verbose ""
        Write-Verbose "== Step 1.5: bridge auto-creation skipped (YURUNA_EXTERNAL_BRIDGE_SKIP=1) =="
        Write-Verbose "  Cache VM will land on libvirt's NAT 'default' network (host-only)."
    } elseif ($plannedBridge -and -not $plannedBridge.CanBridge) {
        # See https://yuruna.link/42e220c4-0008
        Write-Verbose ""
        Write-Verbose "== Step 1.5: bridge step skipped (per Step 0 plan: $($plannedBridge.Action)) =="
        Write-Verbose "  Cache VM will use libvirt's NAT 'default' network (host-only). Reason"
        Write-Verbose "  and remediation were printed in the Step 0 plan above."
    } else {
        Write-Verbose ""
        Write-Verbose "== Step 1.5: ensure 'yuruna-external' libvirt bridge network =="
        $extNet = New-YurunaExternalNetwork -Confirm:$false
        if ($extNet) {
            Write-Verbose "  libvirt network ready: $extNet (cache VM will get a LAN-routable IP)"
            # New-VM.ps1's Get-ExternalNetwork preferentially honors this
            # env var when picking which libvirt network to use; setting
            # it here removes ambiguity in case the operator has another
            # bridge defined that also passes the 'yuruna-external'
            # detection ordering.
            $env:YURUNA_EXTERNAL_NETWORK = $extNet
        } else {
            Write-Warning "  Could not provision 'yuruna-external'. Cache VM will fall back to NAT 'default' (host-only)."
            Write-Warning "  To use the cache from other LAN hosts you'll need to: define yuruna-external manually (see host/ubuntu.kvm/guest.caching-proxy-service/README.md), or set YURUNA_EXTERNAL_BRIDGE_SKIP=1 to suppress this attempt next time."
        }
    }
}

# --- REGION: Acquire the base image
# Get-Image owns sentinel validation, including URL and version changes.
# See https://yuruna.link/42e220c4-0003
Write-Verbose ""
Write-Verbose "== Step 2: base image (Get-Image.ps1 decides cache vs refetch) =="
$global:LASTEXITCODE = $null
& $GetImageScript
# $? must be captured on the VERY next statement; it detects the child
# never having run at all (parse failure), which $LASTEXITCODE cannot see
# -- and on a cache-hit re-run the artifact check below false-passes
# because the image file already exists.
$getImageInvokeOk = $?
# Read the child's exit code after resetting the global, never a local shadow.
# See https://yuruna.link/42e220c4-0008
if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) {
    Write-Error "Get-Image.ps1 failed (exit $LASTEXITCODE)." -ErrorAction Continue
    exit 1
}
if (-not $getImageInvokeOk) {
    Write-Error "Get-Image.ps1 did not run to completion (invocation failed -- e.g. parse error; see the error above)." -ErrorAction Continue
    exit 1
}
if (-not (Test-Path $ImageFile)) {
    Write-Error "Get-Image.ps1 exited 0 but '$ImageFile' is still missing." -ErrorAction Continue
    exit 1
}

# --- REGION: Start the host status service
# See https://yuruna.link/42e5cdfd-0034
Write-Verbose ""
Write-Verbose "== Step 2.5: host status service (serves the local repo to the cache VM) =="
Import-Module (Join-Path $ModulesDir 'Test.Config.psm1') -Global -Force
$cpStatusScript = Join-Path $PSScriptRoot 'Start-StatusService.ps1'
$cpConfig = Read-TestConfig -Path (Join-Path $PSScriptRoot '../test.config.yml')
$cpStatusDecision = Start-YurunaStatusServiceIfEnabled -Config $cpConfig -StartScript $cpStatusScript -CacheRebuild
if ($cpStatusDecision.ShouldStart) {
    # "ShouldStart" is a decision, not an outcome: it says the config asked for
    # the service, and stays true whether or not the port ever answered. A
    # headline printed off it can therefore claim the service is up in the same
    # breath as the launch reports that it is not. Verify the port the way Step
    # 2.6 verifies the config service, and say which of the two actually happened.
    $cpStatusUp = Test-TcpEndpointOpen -Address '127.0.0.1' -Port ([int]$cpStatusDecision.Port) -TimeoutMilliseconds 3000
    if ($cpStatusUp) {
        Write-Verbose "  status service up on :$($cpStatusDecision.Port) -- the cache VM will build from http://<host>:$($cpStatusDecision.Port)/yuruna-repo/"
    } else {
        # Not fatal, unlike the config service: the guest's build block falls back
        # to the public github mirror when the local repo is unreachable, so the VM
        # still comes up -- just built from mirrored source rather than this
        # working tree. Say exactly that instead of claiming the service is up.
        Write-Warning "  status service is NOT answering on :$($cpStatusDecision.Port) -- the cache VM will build collector/parser source from github instead of this working tree."
        $cpStatusRuntimeDir = if ($env:YURUNA_RUNTIME_DIR) { $env:YURUNA_RUNTIME_DIR } else { Join-Path $PSScriptRoot '../status/runtime' }
        Write-Warning "  Server error log: $(Join-Path $cpStatusRuntimeDir 'server.err')"
    }
} else {
    Write-Verbose "  statusService disabled (test.config.yml) -- the cache VM will fall back to github for collector/parser source."
}

# --- REGION: Start the host config service
# See https://yuruna.link/42e5cdfd-0035
Write-Verbose ""
Write-Verbose "== Step 2.6: config service (serves NAS creds to this host's VMs over mTLS) =="
# Rebuilt guests need the current credential payload and NAS address resolver,
# even when an older config-service process still answers on the same port.
$cpConfigDecision = Start-YurunaConfigServiceIfEnabled -Config $cpConfig -StartScript (Join-Path $PSScriptRoot 'Start-ConfigService.ps1') -Restart
if ($cpConfigDecision.ShouldStart) {
    # See https://yuruna.link/42e5cdfd-0036
    # The seed is baked from the current CA, so only a listener that passes
    # the guests' own handshake with it counts; an accepting port does not.
    Import-Module (Join-Path $ModulesDir 'Test.ConfigServiceCA.psm1') -Global -DisableNameChecking -Verbose:$false
    $cpConfigUp = Test-YurunaConfigServiceIdentity -Port ([int]$cpConfigDecision.Port)
    if ($cpConfigUp) {
        Write-Verbose "  config service verified on :$($cpConfigDecision.Port): it passes the guests' mTLS handshake with this machine's CA."
    } else {
        # See https://yuruna.link/42e5cdfd-0036
        # A refusal explains itself in full: this is failure guidance, not detail.
        Write-Information "  A cache VM built now could not fetch its ystash-nas/ypool-nas credentials: no password rotation," -InformationAction Continue
        Write-Information "  and an empty 'Extension Hosts' panel (the stash crawler never appears, since ystash-nas is never mounted)." -InformationAction Continue
        Write-Information "  Fix the config service first (its warnings above, and config-server.err under the runtime dir), then run" -InformationAction Continue
        Write-Information "  Start-CachingProxyServiceVM.ps1 again. To build without it intentionally, set configService.enabled=false." -InformationAction Continue
        Write-Error "no config service on :$($cpConfigDecision.Port) passes the guests' mTLS handshake with this machine's CA -- refusing to build the cache VM (configService is enabled)." -ErrorAction Continue
        exit 1
    }
} else {
    Write-Verbose "  configService disabled (test.config.yml) -- VMs use their baked NAS credential; password rotation won't propagate until re-enabled."
}

# --- REGION: Create the VM
Write-Verbose ""
Write-Verbose "== Step 3: create VM '$VMName' =="
# See https://yuruna.link/42e220c4-0008
# Each builder parameter is a separate string after its name, so the child's
# command line binds it by name.
$newVmArgs = [Collections.Generic.List[string]]::new()
if ($MacAddress) { $newVmArgs.AddRange([string[]]@('-MacAddress', $MacAddress)) }
# Both or neither: the profile is the only place these two are chosen, so a
# caller cannot shrink the VM and leave squid budgeted for the larger one.
# Imported here rather than relying on the -MacAddress branch above, which only
# loads the module when the operator pinned a MAC.
Import-Module (Join-Path $RepoRoot 'automation/Yuruna.Common.psm1') -Force -DisableNameChecking
$cacheProfile = Get-CachingProxyMemoryProfile -Lab:$Lab
$newVmArgs.AddRange([string[]]@('-MemoryMb', [string]$cacheProfile.VmMemoryMb, '-SquidCacheMem', [string]$cacheProfile.SquidCacheMem))
Write-Verbose ("  Cache VM sizing: {0} MB RAM, squid cache_mem {1} ({2} profile)." -f `
    $cacheProfile.VmMemoryMb, $cacheProfile.SquidCacheMem, $(if ($Lab) { 'lab' } else { 'standalone' }))
# The rebuilt guest has new SSH host keys; forget the pinned one.
Import-Module (Join-Path $ModulesDir 'Test.Ssh.psm1') -Global -DisableNameChecking -WarningAction SilentlyContinue
Reset-GuestHostKeyPin -VMName $VMName -Confirm:$false
# The builder runs as a bounded child, as the other service builders do: run in
# this process, a wedged hypervisor call or download would hold the service
# lock, and every Stop queued behind it, for as long as it lasted. The child's
# lines are relayed, the seed values it baked empty are collected, and a
# builder that never ran (a parse or binding failure) exits non-zero. New-VM.ps1
# is the real gate: it builds and (Hyper-V/KVM) starts the VM and blocks on
# :3128; the UTM branch's registration check below is a further gate.
$cpBuild = Invoke-YurunaServiceVmBuilderRun -BuilderPath $NewVMScript -VMName $VMName -BuilderArgument $newVmArgs.ToArray() -AllowPseudoLocale:$AllowPseudoLocale
if (-not $cpBuild.Ok) {
    Write-Error $cpBuild.Error -ErrorAction Continue
    exit $cpBuild.ExitCode
}
$cpBuildDegraded = @($cpBuild.Degraded)

# --- REGION: Register and start the UTM VM
# (Hyper-V's New-VM.ps1 already starts the VM and waits for :3128.)
$cacheIp = $null
# A bridged cache is exposed on the VM address. A NAT cache is exposed on
# the host's LAN address when forwarding is configured.
$cacheLanIp     = $null
$cacheForwarded = $false
if ($IsMacOS) {
    Write-Verbose ""
    Write-Verbose "== Step 4: register '$VMName' with UTM and start =="
    if (-not (Test-Path $UtmDir)) {
        Write-Error "Expected bundle '$UtmDir' missing after New-VM.ps1 ran." -ErrorAction Continue
        exit 1
    }
    # See https://yuruna.link/42e5cdfd-0037
    if (-not (Get-Command Start-UtmDialogWatchdog -ErrorAction SilentlyContinue)) {
        Import-Module (Join-Path $RepoRoot 'host/macos.utm/modules/Yuruna.Host.psm1') -Global -Force -DisableNameChecking
    }
    Start-UtmDialogWatchdog
    # `open -g -a UTM` launches UTM in background and imports the bundle.
    # utmctl has no 'import' verb -- `open` is the only way to register a
    # freshly-built .utm bundle from the CLI.
    & open -g -a UTM $UtmDir
    if ($LASTEXITCODE -ne 0) {
        Stop-UtmDialogWatchdog
        Write-Error "'open -g -a UTM $UtmDir' failed (exit $LASTEXITCODE)." -ErrorAction Continue
        exit 1
    }

    # See https://yuruna.link/42e5cdfd-0037
    $cpUtmctl = {
        param([string]$Verb, [string]$Name, [int]$TimeoutSeconds)
        if ($Verb -eq 'start' -and (Get-Command Invoke-UtmctlLifecycle -ErrorAction SilentlyContinue)) {
            return (Invoke-UtmctlLifecycle -Verb start -VMName $Name -TimeoutSeconds $TimeoutSeconds -Quiet)
        }
        if ($Verb -eq 'status' -and (Get-Command Invoke-UtmctlProbe -ErrorAction SilentlyContinue)) {
            return (Invoke-UtmctlProbe -Arguments @('status', $Name) -TimeoutSeconds $TimeoutSeconds -Quiet)
        }
        return (Invoke-BoundedNativeCommand -FilePath 'utmctl' -ArgumentList @($Verb, $Name) -TimeoutSeconds $TimeoutSeconds)
    }
    # UTM registers asynchronously after import -- poll for up to 30 s against a
    # wall-clock deadline (an iteration counter drifts past 30 s by the per-call
    # utmctl status latency). Each call
    # gets at most the whole seconds left of those 30 s, and none starts with
    # less than one left, so the window ends on time.
    $registered = $false
    $cpRegisterDeadline = [DateTime]::UtcNow.AddSeconds(30)
    while ([DateTime]::UtcNow -lt $cpRegisterDeadline) {
        Start-Sleep -Seconds 1
        $cpRegisterLeft = [int][Math]::Min(10, [Math]::Floor(($cpRegisterDeadline - [DateTime]::UtcNow).TotalSeconds))
        if ($cpRegisterLeft -lt 1) { break }
        $cpRegisterProbe = & $cpUtmctl 'status' $VMName $cpRegisterLeft
        if ((Test-BoundedNativeResultComplete -Result $cpRegisterProbe) -and [int]$cpRegisterProbe.ExitCode -eq 0) { $registered = $true; break }
    }
    if (-not $registered) {
        Stop-UtmDialogWatchdog
        Write-Error "UTM did not register '$VMName' within 30 s. Open UTM manually to continue." -ErrorAction Continue
        exit 1
    }
    # See https://yuruna.link/42e5cdfd-0037
    Write-Verbose "  Registered. Starting VM..."
    $started = $false
    $lastState = ''
    for ($attempt = 1; $attempt -le 3 -and -not $started; $attempt++) {
        # A start that timed out or could not be read has an unknown outcome,
        # which is a failure here: the status poll below cannot tell a start
        # still in flight from one that never happened.
        $cpStartCall = & $cpUtmctl 'start' $VMName 120
        $cpStartRc = if (Test-BoundedNativeResultComplete -Result $cpStartCall) { [int]$cpStartCall.ExitCode } else { -1 }
        if ($cpStartRc -ne 0) {
            Stop-UtmDialogWatchdog
            Write-Error (Format-YurunaOperatorMessage -Key 'runner.service_cachingproxy_utmctl_start_failed' -Arguments @{ vmName = "$VMName"; exitCode = "$cpStartRc" }) -ErrorAction Continue
            exit 1
        }
        # Poll up to 15 s (wall-clock) for the VM to report itself running. Only
        # 'started' counts; see the allow-list note above.
        $cpStartDeadline = [DateTime]::UtcNow.AddSeconds(15)
        while ([DateTime]::UtcNow -lt $cpStartDeadline) {
            Start-Sleep -Seconds 1
            # See https://yuruna.link/42e5cdfd-0037
            $cpStatusCall = & $cpUtmctl 'status' $VMName 10
            $statusRc = if (Test-BoundedNativeResultComplete -Result $cpStatusCall) { [int]$cpStatusCall.ExitCode } else { -1 }
            $statusOut = @(Get-BoundedNativeOutputLine -Result $cpStatusCall -IncludeError | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
            # Scanned across every line rather than taken from the first: utmctl
            # puts its diagnostics ahead of its payload, so the state is not
            # reliably line one. Confirm-UtmVMStarted reads it the same way.
            if ($statusRc -eq 0 -and $statusOut.Count -gt 0) { $lastState = ($statusOut -join '; ') }
            if ($statusRc -eq 0 -and @($statusOut | Where-Object { $_ -match '^(started|running)$' }).Count -gt 0) {
                $started = $true
                break
            }
        }
        if (-not $started) {
            Write-Warning "  'utmctl start' attempt $attempt returned 0 but VM reports '$lastState' -- retrying."
        }
    }
    if (-not $started) {
        Stop-UtmDialogWatchdog
        # See https://yuruna.link/42e5cdfd-0037
        $observed = if ($lastState) { "it reports '$lastState'" } else { 'utmctl never returned a status for it' }
        Write-Error ("UTM did not bring '$VMName' to 'started' after 3 attempts; $observed. " +
            "Open UTM, bring the VM to a running state, then re-run.") -ErrorAction Continue
        exit 1
    }
    # VM is up; the launch-time custom-QEMU-args warning is past. Stop the
    # watchdog so it isn't left clicking UTM dialogs through the (up to
    # 15-min) Step 5 discovery wait and the cache VM's long lifetime.
    Stop-UtmDialogWatchdog

    # The installed bundle determines how clients reach this VM, including
    # when the operator selected bridged networking on Wi-Fi.
    Import-Module (Join-Path $RepoRoot 'host/macos.utm/modules/Yuruna.Host.psm1') -Global -Force -DisableNameChecking
    $cacheNetworkMode = Get-UtmNetworkModeFromBundle -VMName $VMName
    if ($cacheNetworkMode -notin 'Shared', 'Bridged') {
        Write-Error "Could not identify the Shared or Bridged network mode in the UTM bundle '$UtmDir'." -ErrorAction Continue
        exit 1
    }
    if ($cacheNetworkMode -eq 'Shared') {
        # --- REGION: Configure Shared NAT forwarding
        # See https://yuruna.link/42e220c4-0008
        Write-Verbose ""
        Write-Verbose "== Step 5: discover Shared-NAT cache VM + expose to LAN =="
        $httpPort  = Get-CachingProxyServicePort -Scheme http
        $httpsPort = Get-CachingProxyServicePort -Scheme https
        # See https://yuruna.link/42e5cdfd-0038
        $sharedGw     = Get-GuestReachableHostIp           # 192.168.64.1
        $sharedPrefix = $sharedGw -replace '\d+$', ''      # 192.168.64.
        Write-Verbose "  Discovering cache VM by bundle MAC on ${sharedPrefix}0/24 + waiting for squid on :${httpPort} (up to 15 min)..."
        $probeEvidence = $null
        $cacheIp = Resolve-UtmGuestIpByMac -PlistPath (Join-Path $UtmDir 'config.plist') `
            -SubnetPrefix $sharedPrefix -HostIp $sharedGw -SharedNatLeaseName $VMName -ProbePort $httpPort `
            -TimeoutMinutes 15 -PollSeconds 5 -ProbeEvidence ([ref]$probeEvidence)
        if (-not $cacheIp) {
            if ($probeEvidence) {
                $probeDetail = Get-TcpOutcomeExplanation -Outcome $probeEvidence.TcpOutcome -Endpoint "$($probeEvidence.Address):$httpPort"
                $socketError = $probeEvidence.TcpOutcome.SocketErrorCode
                if ($socketError) { $probeDetail += " (Socket error: $socketError.)" }
                Write-Warning "Shared-NAT readiness timed out for '$VMName'. The bundle MAC last matched $($probeEvidence.Address) ($($probeEvidence.Source)). $probeDetail"
            } else {
                Write-Warning "Shared-NAT discovery timed out for '$VMName'. No ARP entry or current Ethernet DHCP lease matched its bundle MAC on ${sharedPrefix}0/24."
            }
            if (-not $probeEvidence -or $probeEvidence.TcpOutcome.Outcome -eq 'unreachable' -or $socketError -eq 'AccessDenied') {
                Write-Warning "Check the host network and the launching app's access in System Settings > Privacy & Security > Local Network."
            }
            Write-Warning "Inspect '$VMName' in UTM before retrying. From its console, run 'cloud-init status --long' and 'sudo journalctl -b -u squid --no-pager'. The default start rebuilds the cache VM."
        } else {
            Write-Verbose "  Cache VM (Shared NAT) is at $cacheIp (bundle MAC matched via $($probeEvidence.Source), squid listening)."
            # Expose to the LAN via host port-forwarders (mirrors the Linux
            # NAT branch). squid's ACL already allows 192.168.0.0/16, which
            # covers the host's gateway forwarder source, so plain forwarding
            # works with no PROXY protocol. Re-import the host contract first
            # so Add-PortMap / Get-BestHostIp resolve.
            Import-Module (Join-Path $RepoRoot 'test/modules/Test.HostContract.psm1') -Force
            [void](Initialize-YurunaHost -RepoRoot $RepoRoot)
            # See https://yuruna.link/42e5cdfd-0038
            if (Get-Command Initialize-SudoCache -ErrorAction SilentlyContinue) {
                [void](Initialize-SudoCache -Reasons @("bind host port 80 to forward the cache VM's CA-cert page to remote LAN clients"))
            } elseif ((& /usr/bin/id -u).Trim() -ne '0') {
                # Same reason the branch above prefers Initialize-SudoCache: a bare
                # `sudo -v` reads the password from /dev/tty, which a captured child
                # cannot show and cannot answer. The forwarder is a remote-LAN
                # convenience, so declining to prompt costs only that.
                if ($env:YURUNA_NONINTERACTIVE -eq '1') {
                    & sudo -n -v 2>$null
                    if ($LASTEXITCODE -ne 0) {
                        Write-Warning ("  sudo has no live authorization and this run is non-interactive, so the :80 forwarder " +
                                       "will be skipped. Remote LAN clients can still fetch the CA cert from the VM directly.")
                    }
                } else {
                    Write-Verbose "  Re-priming sudo (the :80 forwarder needs root to bind a sub-1024 port)..."
                    & sudo -v
                }
            }
            $cacheForwarded = [bool](Add-PortMap -Owner 'caching-proxy-service' -VMIp $cacheIp `
                    -Port (Get-CachingProxyServiceExposedPort -HttpPort $httpPort -HttpsPort $httpsPort) `
                    -PortRemap @{8022 = 22} -Confirm:$false)
            if ($cacheForwarded) {
                $cacheLanIp = Get-BestHostIp
                Write-Verbose "  Cache exposed to the LAN at host $cacheLanIp via pwsh socket forwarders."
            } else {
                Write-Warning "  Cache port forwarding was incomplete. The cache is reachable from this host and Shared-NAT UTM guests at $cacheIp, but not from other LAN machines. Check the port 80 mapping before using the host address for the lab dashboard."
            }
            # Re-import: Initialize-YurunaHost evicts this script's view of Test.CachingProxyService.
            # See https://yuruna.link/42aaf735-0006
            Import-Module (Join-Path $PSScriptRoot '../modules/Test.CachingProxyService.psm1') -Global -Force -Verbose:$false
            [void](Save-CachingProxyServiceState -IpAddress $cacheIp -Confirm:$false)
        }
    } else {
    # See https://yuruna.link/42e5cdfd-0038
    $httpPort = Get-CachingProxyServicePort -Scheme http
    Import-Module (Join-Path $RepoRoot 'test/modules/Test.HostContract.psm1') -Force
    [void](Initialize-YurunaHost -RepoRoot $RepoRoot)
    $lanPrefix = $null
    $hostLanIp = $null
    try { $hostLanIp = Get-BestHostIp } catch { $null = $_ }
    if ($hostLanIp -and $hostLanIp -match '^(\d+\.\d+\.\d+)\.(\d+)$') {
        $lanPrefix = $matches[1] + '.'
    }
    if (-not $lanPrefix) {
        Write-Error "Could not resolve host's LAN /24 (no default-route IPv4). The cache VM is bridged to the host's NIC; without a host LAN address we cannot resolve the cache's DHCP-assigned IP. Connect the Mac to a network with a default route and re-run." -ErrorAction Continue
        exit 1
    }

    # --- REGION: Step 5: macOS bridged -- wait for the cache VM to DHCP and squid to listen
    # See https://yuruna.link/42e5cdfd-0038
    Write-Verbose ""
    Write-Verbose "== Step 5: wait for the bridged cache VM to acquire a LAN IPv4 and for squid on :${httpPort} (up to 15 min) =="
    Write-Verbose "  (first boot = cloud-init installs squid + apache2,"
    Write-Verbose "   then pre-warms by pulling linux-firmware through the proxy)"
    Write-Verbose "  Looking for this guest's reported IPv4 or a bundle MAC match on ${lanPrefix}0/24."
    $probeEvidence = $null
    $cacheIp = Resolve-UtmGuestIpByMac -PlistPath (Join-Path $UtmDir 'config.plist') `
        -SubnetPrefix $lanPrefix -HostIp $hostLanIp -GuestAgentVmName $VMName -ProbePort $httpPort `
        -TimeoutMinutes 15 -PollSeconds 5 -ProbeEvidence ([ref]$probeEvidence)
    if (-not $cacheIp) {
        if ($probeEvidence) {
            $probeDetail = Get-TcpOutcomeExplanation -Outcome $probeEvidence.TcpOutcome -Endpoint "$($probeEvidence.Address):$httpPort"
            Write-Warning "Bridged cache readiness timed out for '$VMName'. Last address source: $($probeEvidence.Source). $probeDetail"
        } else {
            Write-Warning "No guest agent or bundle MAC address was found on ${lanPrefix}0/24 for '$VMName' within 15 minutes."
        }
        # Asked for rather than asserted: whether the VM is still running is one
        # of the things that can be wrong here -- a VM
        # stopped or suspended out from under the sweep looks identical to one
        # that never got a DHCP lease, and sending the operator inside a guest
        # that is not running costs them the whole diagnosis.
        Write-Warning "First check the VM is still running:  utmctl status $VMName"
        Write-Warning "If it reports 'started', log in through the UTM window and run:"
        Write-Warning "  sudo grep -E 'E:|429 |Hash Sum|Failed to fetch|Unable to locate|Exit code' /var/log/cloud-init-output.log | head -40"
        Write-Warning "  ip -4 addr show           # verify the VM got a DHCP lease on the LAN"
    }

    # --- REGION: Step 6: macOS bridged -- tear down legacy host-side forwarders
    # See https://yuruna.link/42e5cdfd-0039
    if ($cacheIp) {
        Write-Verbose ""
        Write-Verbose "== Step 6: tear down any legacy host-side forwarders (bridged cache is LAN-direct) =="
        [void](Remove-PortMap -Owner 'caching-proxy-service' -Confirm:$false)
        $cacheLanIp = $cacheIp

        # See https://yuruna.link/42e5cdfd-0039
        Import-Module (Join-Path $PSScriptRoot '../modules/Test.CachingProxyService.psm1') -Global -Force -Verbose:$false
        [void](Save-CachingProxyServiceState -IpAddress $cacheIp -Confirm:$false)
    }
    }
} elseif ($IsLinux) {
    # --- REGION: Linux -- re-query the cache VM IP for persistence + summary
    # See https://yuruna.link/42e5cdfd-0039
    Write-Verbose ""
    Write-Verbose "== Step 4: re-query cache VM IP for persistence + summary =="
    Import-Module (Join-Path $RepoRoot 'host/ubuntu.kvm/modules/Yuruna.Host.psm1') -Force -DisableNameChecking
    # Get-VMIp probes virsh domifaddr in source order lease -> agent ->
    # arp, so a NAT 'default' VM (lease) and a 'yuruna-external' VM
    # (agent or arp) both resolve.
    $cacheIp = Get-VMIp -VMName $VMName
    if (-not $cacheIp) {
        Write-Warning "  Get-VMIp returned no IPv4 for '$VMName'. New-VM.ps1 reported the VM started, but discovery sources (lease/agent/arp) are silent. The VM is likely still warming up the guest agent -- retry Start-CachingProxyServiceVM.ps1 in 30 s, or run 'virsh -c qemu:///system domifaddr --source agent $VMName' to inspect."
    } else {
        Write-Verbose "  Cache VM IP: $cacheIp"
        # Persist for guest provisioners + status service fast path.
        # Re-import: Initialize-YurunaHost evicts this script's view of Test.CachingProxyService.
        # See https://yuruna.link/42aaf735-0006
        Import-Module (Join-Path $PSScriptRoot '../modules/Test.CachingProxyService.psm1') -Global -Force -Verbose:$false
        [void](Save-CachingProxyServiceState -IpAddress $cacheIp -Confirm:$false)
    }

    # See https://yuruna.link/42e5cdfd-003a
    if ($cacheIp) {
        Import-Module (Join-Path $RepoRoot 'test/modules/Test.HostContract.psm1') -Force
        [void](Initialize-YurunaHost -RepoRoot $RepoRoot)
        if (Test-CacheVMOnExternalNetwork -VMName $VMName) {
            Write-Verbose "  Cache VM is on a bridged libvirt network (LAN-direct, real client IPs preserved). Skipping host portproxy."
            [void](Remove-PortMap -Owner 'caching-proxy-service' -Confirm:$false)
            $cacheLanIp = $cacheIp
        } else {
            $hPort  = Get-CachingProxyServicePort -Scheme http
            $hsPort = Get-CachingProxyServicePort -Scheme https
            # Port set: squid (3128 / 3129), Apache CA cert (80),
            # Grafana (3000), caching-proxy-parser-service (9302),
            # pool-aggregator-service (9400), SSH remap 8022 -> 22 for jump-host access.
            $cacheForwarded = [bool](Add-PortMap -Owner 'caching-proxy-service' -VMIp $cacheIp `
                    -Port (Get-CachingProxyServiceExposedPort -HttpPort $hPort -HttpsPort $hsPort) `
                    -PortRemap @{8022 = 22} -Confirm:$false)
            if ($cacheForwarded) {
                $cacheLanIp = Get-BestHostIp
                Write-Verbose "  Cache exposed to the LAN at host $cacheLanIp via systemd socket forwarders."
            } else {
                Write-Warning "  Cache port forwarding was incomplete. The cache is reachable from this host only, at $cacheIp. Check the port 80 mapping before using the host address for the lab dashboard."
            }
            # See https://yuruna.link/42e5cdfd-003a
            Write-Warning ""
            Write-Warning "  POOL DASHBOARD: the 'Yuruna hosts' dashboard on this cache VM will show NO"
            Write-Warning "  hosts while it is on the NAT 'default' network -- the host-side forwarder"
            Write-Warning "  masks every client as the NAT gateway, so the pool-aggregator-service discovers"
            Write-Warning "  nothing. To fix, put the cache VM on the bridged 'yuruna-external' network"
            Write-Warning "  (needs a WIRED default-route NIC; Wi-Fi APs block bridging) and rebuild it:"
            Write-Warning "    connect the host by Ethernet, then re-run test/service/Start-CachingProxyServiceVM.ps1"
            Write-Warning "    (it auto-builds yuruna-external + rebuilds the cache VM on the bridge),"
            Write-Warning "    or define the bridge by hand per host/ubuntu.kvm/guest.caching-proxy-service/README.md."
            Write-Warning ""
        }
    }
} elseif ($IsWindows) {
    # --- REGION: Windows -- discover the cache VM and expose its ports to the LAN
    # See https://yuruna.link/42e5cdfd-003b
    $vmCommon = Join-Path $RepoRoot "host/windows.hyper-v/modules/Yuruna.Host.psm1"
    Import-Module $vmCommon -Force
    $CachingProxyServiceUrl = Get-WorkingCachingProxyServiceUrl -VMName $VMName
    if ($CachingProxyServiceUrl -match '^http://([0-9.]+):') { $cacheIp = $matches[1] }
    # Both outcomes are said out loud, because everything downstream on this
    # branch is gated on $cacheIp and silently does nothing without it -- no
    # recorded state, no port maps -- and a bring-up that ends that way stops
    # the run with nothing on screen to explain why.
    if (-not $cacheIp) {
        if ($CachingProxyServiceUrl) {
            # See https://yuruna.link/42e5cdfd-003b
            Write-Warning "The cache answered at $CachingProxyServiceUrl, but no IPv4 address could be read from it, so there is nothing to record or to point guests at. A cache reachable only over IPv6 lands here; give it an IPv4 address on the vSwitch it is attached to."
        } else {
            Write-Warning "No caching-proxy VM answered on the proxy port. Hyper-V KVP may be cold (hv_kvp_daemon not yet running in the guest) and the host's neighbor entry for the VM's MAC may have aged out. Check the VM is running, then re-run this script."
        }
    }

    # Persist the cache VM's IP so Test-CachingProxyServiceAvailable's state-
    # file-only discovery path can find it next call. Mirrors the macOS
    # branch above.
    # Re-import: the host module import above evicts this script's view of Test.CachingProxyService.
    # See https://yuruna.link/42aaf735-0006
    if ($cacheIp) {
        Import-Module (Join-Path $PSScriptRoot '../modules/Test.CachingProxyService.psm1') -Global -Force -Verbose:$false
        [void](Save-CachingProxyServiceState -IpAddress $cacheIp -Confirm:$false)
    }

    # See https://yuruna.link/42e5cdfd-003b
    if ($cacheIp) {
        Import-Module (Join-Path $RepoRoot 'test/modules/Test.HostContract.psm1') -Force
        [void](Initialize-YurunaHost -RepoRoot $RepoRoot)
        # See https://yuruna.link/42e5cdfd-003b
        if (Test-CacheVMOnExternalNetwork -VMName $VMName) {
            Write-Verbose "  Cache VM is on an External vSwitch (LAN-direct, real client IPs preserved). Skipping host portproxy."
            [void](Remove-PortMap -Owner 'caching-proxy-service' -Confirm:$false)
            $cacheLanIp = $cacheIp
        } else {
            $hPort  = Get-CachingProxyServicePort -Scheme http
            $hsPort = Get-CachingProxyServicePort -Scheme https
            # 9302: caching-proxy-parser-service endpoint (see
            # test/extension/caching-proxy-parser-service/). Reached directly via
            # netsh portproxy along with squid/Apache/Grafana.
            $cacheForwarded = [bool](Add-PortMap -Owner 'caching-proxy-service' -VMIp $cacheIp `
                    -Port (Get-CachingProxyServiceExposedPort -HttpPort $hPort -HttpsPort $hsPort) `
                    -PortRemap @{8022 = 22} -Confirm:$false)
            if ($cacheForwarded) {
                try {
                    $cacheLanIp = Get-BestHostIp
                    Write-Verbose "  Cache exposed to the LAN at host $cacheLanIp via netsh portproxy."
                }
                catch { Write-Verbose "Could not resolve the host LAN address for the cache forwarder. $($_.Exception.Message)" }
            } else { Write-Warning "  Cache port forwarding was incomplete. The cache is reachable from this host at $cacheIp. Check the port 80 mapping before using the host address for the lab dashboard." }
        }
    }
}

# --- REGION: Confirm caching proxy readiness
# See https://yuruna.link/42f6b05f-003e
# A successful bring-up must record the guest address before releasing its lock.
if (-not $cacheIp) {
    Write-Output "== caching-proxy-service is NOT READY -- '$VMName' =="
    exit 1
}
# A stop requested while this rebuild ran wins: its CA is not pushed to the
# pool, and the start is not confirmed.
if (-not (Test-YurunaServiceOperationCurrent -Context $serviceOp)) {
    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.service_start_stop_requested' -Arguments @{ vmName = $VMName; stopScript = 'Stop-CachingProxyServiceVM.ps1' })
    exit 1
}
# Start-Syzygy prints this line after the remaining services start. Only the
# line is published here, so a recovery stop below still leaves the caller a
# dashboard line to print with its error. The page itself is checked in the
# summary, after recovery: on UTM the proxy answers before the guest starts the
# landing daemon, which comes up beside the aggregator recovery waits for.
if ($DashboardLine) { Write-CachingProxyLandingPageStatus -CacheIp $cacheIp -LanIp $cacheLanIp @dashboardOutput -LineOnly }
$repair = $null
try {
    Import-Module (Join-Path $ModulesDir 'Test.CachingProxyService.psm1') -Global -Force -DisableNameChecking
    $repair = Repair-CachingProxyPoolCaTrust -CacheHost $cacheIp @poolRepairArgs -Confirm:$false
} catch {
    # Each of these stops comes before any pool host is changed, while the
    # proxy itself answers.
    if ($RepairPoolCaTrust) {
        throw (Format-YurunaOperatorMessage -Key 'runner.proxy_ca_recovery_stopped' -Arguments @{ vmName = "$VMName"; cacheIp = "$cacheIp"; detail = "$($_.Exception.Message)" })
    }
    Write-Warning 'Proxy rebuilt, but its signing key could not be enrolled on pool hosts. Run Start-Syzygy.ps1 on this builder to diagnose and complete recovery.'
}
if ($repair -and -not $repair.Success) {
    $failedHosts = @($repair.Hosts | Where-Object { -not $_.Success })
    # Only the facts a result holds: an unreachable host has no HTTP status,
    # and only a control refusal has a reason.
    $pending = @($failedHosts | ForEach-Object {
            $facts = @(if ([int]$_.HttpStatus -gt 0) { "HTTP $($_.HttpStatus)" }; if ($_.ControlReason) { [string]$_.ControlReason }; if ($_.Cause) { [string]$_.Cause })
            if ($facts.Count -gt 0) { "$($_.HostId): $($_.Reason) ($($facts -join '; '))" } else { "$($_.HostId): $($_.Reason)" }
        }) -join '; '
    if ($RepairPoolCaTrust -and $PSBoundParameters.ContainsKey('RepairPoolCaTrust')) {
        throw "proxy-ca-pool-repair-incomplete: $pending; see per-host results and retry on this builder"
    }
    if (@($repair.Hosts).Count -gt 0) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.proxy_ca_enrollment_pending' -Arguments @{ count = "$($failedHosts.Count)"; total = "$(@($repair.Hosts).Count)"; pending = $pending })
    } else {
        Write-Information 'Proxy CA enrollment: no pool hosts discovered yet. After hosts register, run Start-Syzygy.ps1 on this builder.' -InformationAction Continue
    }
}
$serviceOpResult = 'confirmed'

} finally {
    # Rebuild critical section done -- normally, via any of the `exit 1` paths above,
    # or via a throw. Release the serialization lock before the (read-only) summary so
    # a waiting bring-up / the runner's port-map can proceed. Exit- is idempotent and
    # ownership-checked, so the adopt fast path's explicit release is not double-work.
    [void](Exit-CachingProxyServiceLock -Handle $cpLock)
}

# --- REGION: Report the service state
# See https://yuruna.link/42e5cdfd-003c
Write-Verbose ""
Write-Verbose "========"
# Reached only when the cache answered -- the critical section exits before this
# otherwise -- so READY is a claim this can still make truthfully.
Write-Output "== caching-proxy-service is READY -- '$VMName' =="
Write-Verbose "========"
if ($cpBuildDegraded.Count -gt 0) {
    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.service_start_degraded' -Arguments @{ vmName = $VMName; names = ($cpBuildDegraded -join ', ') })
}
if ($cacheIp) {
    Write-Output "  VM IP:       $cacheIp"
    # A caller that asked for the dashboard line has it already; this sets the
    # same line again and checks the page.
    Write-CachingProxyLandingPageStatus -CacheIp $cacheIp -LanIp $cacheLanIp @dashboardOutput
    $summaryHttpPort  = Get-CachingProxyServicePort -Scheme http
    $summaryHttpsPort = Get-CachingProxyServicePort -Scheme https
    if ($IsMacOS -and -not $cacheForwarded) {
        # Ethernet/bridged: the cache has its own LAN DHCP IP and every
        # consumer (host, Shared-NAT install VMs, remote LAN hosts) reaches
        # it at $cacheIp:<port> directly. No host-side forwarder layer.
        # Mirrors the Hyper-V Yuruna-External vSwitch path's summary lines.
        Write-Verbose "  Proxy URL:   http://${cacheIp}:${summaryHttpPort}"
        Write-Verbose "  HTTPS bump:  http://${cacheIp}:${summaryHttpsPort}  (squid SSL-bump listener)"
        Write-Verbose "  Grafana:     http://${cacheIp}:3000  (anonymous Viewer)"
        Write-Verbose "  Recent 100:  http://${cacheIp}:9302/  (in-memory live tail)"
        Write-Verbose "  cachemgr:    ssh to the VM, then 'squidclient mgr:info'  (web UI dropped in Ubuntu 26.04)"
        Write-Verbose "  CA cert:     http://${cacheIp}/yuruna-squid-ca.crt  (trust to enable :${summaryHttpsPort} HTTPS caching)"
        Write-Verbose ""
        Write-Verbose "  Remote LAN clients (other hosts on this network):"
        Write-Verbose "    Set on the remote host BEFORE Start-TestRunner.ps1:"
        Write-Verbose "      export YURUNA_CACHING_PROXY_SERVICE_IP=${cacheIp}"
        Write-Verbose "      (or on Windows: setx YURUNA_CACHING_PROXY_SERVICE_IP ${cacheIp})"
        Write-Verbose "    Quick check from the remote host:"
        Write-Verbose "      curl -x http://${cacheIp}:${summaryHttpPort} http://cdimage.ubuntu.com/ -I"
        Write-Verbose "    NOTE: a populated vmStart.cachingProxyIp in the remote host's"
        Write-Verbose "      test.config.yml is probed first and outranks the env var."
    } elseif ($IsMacOS) {
        # See https://yuruna.link/42e5cdfd-003c
        Write-Verbose "  Local URL:   http://${cacheIp}:${summaryHttpPort}  (this host + same-Mac UTM test VMs, auto-discovered)"
        Write-Verbose "  HTTPS bump:  http://${cacheIp}:${summaryHttpsPort}  (squid SSL-bump listener)"
        Write-Verbose "  Grafana:     http://${cacheIp}:3000  (anonymous Viewer)"
        Write-Verbose "  Recent 100:  http://${cacheIp}:9302/  (in-memory live tail)"
        Write-Verbose "  cachemgr:    ssh to the VM, then 'squidclient mgr:info'  (web UI dropped in Ubuntu 26.04)"
        Write-Verbose "  CA cert:     http://${cacheIp}/yuruna-squid-ca.crt  (trust to enable :${summaryHttpsPort} HTTPS caching)"
        Write-Verbose ""
        Write-Verbose "  Same-Mac test VM: just run Start-TestRunner.ps1 -- do NOT set"
        Write-Verbose "    YURUNA_CACHING_PROXY_SERVICE_IP. The guest finds the cache at ${cacheIp}."
        if ($cacheLanIp) {
            Write-Verbose ""
            Write-Verbose "  Remote LAN clients (OTHER physical hosts only) -- best-effort:"
            Write-Verbose "    reach the cache via host $cacheLanIp, which forwards these ports to"
            Write-Verbose "    $cacheIp (pwsh socket-proxy). NOTE: this forwarder is torn down by any"
            Write-Verbose "    later Remove-PortMap (test run / status restart); if a remote client"
            Write-Verbose "    gets 'connection refused', re-run Start-CachingProxyServiceVM.ps1 to restore it."
            Write-Verbose "    export YURUNA_CACHING_PROXY_SERVICE_IP=${cacheLanIp}    # remote host, before Start-TestRunner.ps1"
            Write-Verbose "      (or on Windows: setx YURUNA_CACHING_PROXY_SERVICE_IP ${cacheLanIp})"
            Write-Verbose "    quick check:  curl -x http://${cacheLanIp}:${summaryHttpPort} http://cdimage.ubuntu.com/ -I"
            Write-Verbose "    NOTE: a populated vmStart.cachingProxyIp in the remote host's"
            Write-Verbose "      test.config.yml is probed first and outranks the env var."
        }
    } else {
        # Linux / Windows. $cacheLanIp is the address LAN clients use:
        # the VM's own IP when it is on a bridge / external vSwitch, or
        # the host's LAN IP when host port forwarders expose the NAT VM.
        $lanIp = if ($cacheLanIp) { $cacheLanIp } else { $cacheIp }
        if ($cacheForwarded -and $cacheLanIp -and $cacheLanIp -ne $cacheIp) {
            Write-Verbose "  LAN access:  via host $cacheLanIp -- the cache VM is NAT'd at $cacheIp and"
            Write-Verbose "               the host forwards these ports to it."
        }
        Write-Verbose "  Proxy URL:   http://${lanIp}:${summaryHttpPort}"
        Write-Verbose "  Grafana:     http://${lanIp}:3000  (anonymous Viewer)"
        Write-Verbose "  Recent 100:  http://${lanIp}:9302/  (in-memory live tail)"
        Write-Verbose "  cachemgr:    ssh to the VM, then 'squidclient mgr:info'  (web UI dropped in Ubuntu 26.04)"
        if ($cacheForwarded -and $cacheLanIp -and $cacheLanIp -ne $cacheIp) {
            Write-Verbose ""
            Write-Verbose "  Remote LAN clients (OTHER physical hosts only):"
            Write-Verbose "    export YURUNA_CACHING_PROXY_SERVICE_IP=${lanIp}    # remote host, before Start-TestRunner.ps1"
            Write-Verbose "    quick check:  curl -x http://${lanIp}:${summaryHttpPort} http://cdimage.ubuntu.com/ -I"
            Write-Verbose "    NOTE: a populated vmStart.cachingProxyIp in the remote host's"
            Write-Verbose "      test.config.yml is probed first and outranks the env var."
            Write-Verbose "  This host needs no env var: the runner auto-detects its own cache, and a"
            Write-Verbose "  YURUNA_CACHING_PROXY_SERVICE_IP naming this host's own IP is treated as local."
        }
    }
}
Write-Verbose ""
Write-Verbose "  SSH / console login:"
Write-Verbose "    user:     caching-proxy-service-admin"
Write-Verbose "    password: (saved at $PasswordFile)"
if ($cacheForwarded -and $cacheLanIp -and $cacheLanIp -ne $cacheIp) {
    # NAT path: SSH reaches the cache via the host's 8022 -> 22
    # forwarder, not the VM's own (host-only) IP.
    Write-Verbose "    direct:   ssh -p 8022 caching-proxy-service-admin@${cacheLanIp}   (host forwards :8022 -> VM :22)"
} elseif ($cacheIp) {
    # macOS bridged + Hyper-V External-vSwitch + Linux bridged: the cache
    # VM has its own LAN IP, so direct SSH from anywhere on the LAN works.
    Write-Verbose "    direct:   ssh caching-proxy-service-admin@${cacheIp}"
}
Write-Verbose "========"
} finally {
    [void](Exit-YurunaServiceOperation -Context $serviceOp -Result $serviceOpResult -Confirm:$false)
}
