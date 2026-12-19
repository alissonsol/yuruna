<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42e86329-1c8d-47ab-b9aa-49b5bb5ed6e2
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

<#
.SYNOPSIS
    Creates the Yuruna download agent VM on Ubuntu KVM (libvirt).

.DESCRIPTION
    Builds a libvirt VM that boots the Ubuntu 26.04 LTS cloud image
    for the download agent (operator UI + API over the shared
    download store in image storage). Cloud-init fetches the framework and
    runs the bring-up script, which mounts image storage and the per-lab
    pool state share, builds the daemon, and launches it under systemd.

    See https://yuruna.link/4268e4cb for the full specification.

.PARAMETER VMName
    libvirt domain name. Default: yuruna-download-agent-service.
.PARAMETER AllowPseudoLocale
    Enable developer pseudo locales for this VM. Disabled by default.
.PARAMETER PlanOnly
    Resolve and check every input the build needs, report seed values that
    would be baked empty, and exit 0 without changing anything.
#>

param(
    [Parameter(Position = 0)]
    [string]$VMName = 'yuruna-download-agent-service',
    [switch]$AllowPseudoLocale,
    [switch]$PlanOnly
)

Import-Module (Join-Path $PSScriptRoot '../../../automation/Yuruna.Globalization.psm1') -DisableNameChecking

# --- REGION: Log level from environment
# See https://yuruna.link/42e220c4-0003
# Reuse the caller's log module; a forced reload discards its state.
$_logLevelMod = Join-Path $PSScriptRoot '../../../runner/modules/Test.LogLevel.psm1'
if (-not (Get-Command Use-LogLevelFromEnv -ErrorAction SilentlyContinue) -and (Test-Path $_logLevelMod)) {
    Import-Module $_logLevelMod -Global
}
$loadedLogLevel = Get-Command Use-LogLevelFromEnv -ErrorAction SilentlyContinue
if ($loadedLogLevel) {
    if (-not $PlanOnly) { Use-LogLevelFromEnv }
    elseif ($loadedLogLevel.Parameters.ContainsKey('NoTranscript')) { Use-LogLevelFromEnv -NoTranscript }
}

# --- REGION: Validate the VM name
if ($VMName -notmatch '^[a-zA-Z0-9._-]+$') {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_8be0c49190d15cd0' -Arguments @{ vmName = "$VMName" }) -ErrorAction Continue
    exit 1
}

# --- REGION: Platform guard
if (-not $IsLinux) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_5ca4228177cbc075') -ErrorAction Continue
    exit 1
}

$ErrorActionPreference = 'Stop'
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# --- REGION: Resolve the build plan
# Every input that can refuse the build is read before anything is torn down,
# so a missing key, password, template or network leaves the working VM
# untouched. -PlanOnly stops after this region, having changed nothing.
$repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $ScriptDir)))

# --- REGION: Yuruna harness SSH key
# See https://yuruna.link/42e220c4-0004
# Seed the shared harness key so guest provisioning and failure diagnostics agree.
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.Ssh.psm1')       -Force -DisableNameChecking
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.Extension.psm1') -Global -Force -Verbose:$false
$SshAuthorizedKey = Get-YurunaSshPublicKey -ReadOnly:$PlanOnly
if (-not $SshAuthorizedKey -and -not $PlanOnly) { Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_24e40b06bcf4c618') -ErrorAction Continue; exit 1 }

# --- REGION: Vault admin password
# Each service family has its own admin account: a shared name would map several
# VMs to one vault entry, and the last build would invalidate the others' credential.
$_authActiveName = @(Import-Extension -Area 'authentication' -RequireSingle)[0]
$passwordArguments = @{ Username = 'download-agent-service-admin' }
if ($PlanOnly) {
    $passwordCommand = Get-Command -Name 'Get-Password' -ErrorAction Stop
    if (-not $passwordCommand.Parameters.ContainsKey('ReadOnly')) {
        throw (Format-YurunaOperatorMessage -Key 'host.service_build_plan_auth_readonly_unsupported' -Arguments @{ provider = "$_authActiveName" })
    }
    $passwordArguments.ReadOnly = $true
}
$AdminPassword = Get-Password @passwordArguments
if (-not $AdminPassword -and -not $PlanOnly) { Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_ce7652d3e480135e') -ErrorAction Continue; exit 1 }
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_762658980a25b8fb' -Arguments @{ authActiveName = "$_authActiveName" })
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_c427eb2402415f42' -Arguments @{ authentication = "$(Resolve-ExtensionAreaDir -Area 'authentication')" })

# --- REGION: Locate cloud-init templates
# See https://yuruna.link/42f52e37-001d
$baseUserData     = Join-Path $repoRoot 'framework/host/vmconfig/download-agent-service.base.user-data'
$overlayUserData  = Join-Path $repoRoot 'framework/host/vmconfig/download-agent-service.kvm.overlay.yml'
$metaDataTemplate = Join-Path $repoRoot 'framework/host/vmconfig/download-agent-service.meta-data'
foreach ($f in @($baseUserData, $overlayUserData, $metaDataTemplate)) {
    if (-not (Test-Path -LiteralPath $f)) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_9a1ef2a7551102d0' -Arguments @{ f = "$f" }) -ErrorAction Continue
        exit 1
    }
}

# --- REGION: Select the guest network
# See https://yuruna.link/42e220c4-0004
# Resolve the network and reachable host address together before rendering the seed.
Import-Module (Join-Path (Split-Path -Parent $ScriptDir) 'modules/Yuruna.Host.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../../automation/Yuruna.Common.psm1') -Force -DisableNameChecking
$guestBinding = Resolve-GuestHostBinding
$networkName  = $guestBinding.NetworkName
if (-not $networkName) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_a32e7c960a5619ec') -ErrorAction Continue
    exit 1
}
if ($networkName -eq 'default') {
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_c3465a5d4374dceb')
} else {
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_a992df14833de4b7' -Arguments @{ networkName = "$networkName" })

    # --- REGION: Bridge-uplink preflight
    # See https://yuruna.link/42e220c4-0004
    # Reject a confirmed dead bridge; leave network repair to the caching proxy launcher.
    $netXml = (Invoke-Virsh -VirshArgs @('net-dumpxml', $networkName)) -join "`n"
    if ($netXml -match "<forward\s+mode='bridge'" -and $netXml -match "<bridge\s+name='([^']+)'") {
        $extBridge = $Matches[1]
        $brifDir   = "/sys/class/net/$extBridge/brif"
        $physPorts = if (Test-Path -LiteralPath $brifDir) {
            @(Get-ChildItem -LiteralPath $brifDir -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -notmatch '^(vnet|tap)\d+$' })
        } else { @() }
        if ($physPorts.Count -eq 0) {
            Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_da47370b58937f49' -Arguments @{ networkName = "$networkName"; extBridge = "$extBridge" }) -ErrorAction Continue
            exit 1
        }
    }
}

# --- REGION: Yuruna host coordinates
# See https://yuruna.link/4220a755-001b
# Bake the host-service address and storage coordinates for the selected network.
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.PoolStorage.psm1')  -Global -Force
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.YurunaDirectory.psm1')    -Global -Force
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.Config.psm1')       -Global -Force
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.Locale.psm1') -Global -Force
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.CachingProxy.psm1') -Global -Force
$YurunaHostIP = $guestBinding.HostIp
$_statusSeed = Get-YurunaHostServiceSeed -RepoRoot $repoRoot -Service Syzygy
$YurunaHostPort = $_statusSeed.Port
$tc = $_statusSeed.Config
$serviceLanguage = Resolve-SeedLanguageTag -Config $tc
$allowPseudoLocaleValue = if ($AllowPseudoLocale) { 'true' } else { 'false' }
if (-not $PlanOnly) {
    $poolNas = Get-YurunaPoolSeedValue -Config $tc -GuestReachableAddress $YurunaHostIP
    $imagesNas = Get-YurunaImagesSeedValue -Config $tc -GuestReachableAddress $YurunaHostIP
    $imagesMode = if ($imagesNas.SharedNas) { 'nas' } else { 'local' }
}
# The names the VM answers to besides its addresses, from this host's
# test.config.yml. Read in the plan, while the working VM is still advertised,
# because a malformed vmStart.serviceHostnames entry refuses the build.
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.ExtensionService.psm1') -DisableNameChecking -Verbose:$false
try { $serviceHostnames = Get-ServiceHostnameSeed -Config $tc }
catch { Write-Error $_.Exception.Message -ErrorAction Continue; exit 1 }

# --- REGION: Report seed values baked empty
# The build goes on without them, because the guest can still serve, but it
# reports each one so the Start says the bring-up is degraded instead of clean.
Import-Module (Join-Path $PSScriptRoot '../../modules/Yuruna.SeedMedia.psm1') -Force
if (-not $YurunaHostIP) { Write-SeedDegradation -VMName $VMName -Name 'hostAddress' }

if ($PlanOnly) {
    Write-Output (Format-YurunaOperatorMessage -Key 'host.service_build_plan_accepted' -Arguments @{ vmName = "$VMName" })
    exit 0
}

# --- REGION: Seek the base image
# All extension services on this host use one cloud image. The VM increases the
# size of its own copy (framework/host/modules/Yuruna.Image.psm1).
Import-Module -Name (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'modules/Yuruna.Image.psm1') -Force
$baseImageFile = (Get-UbuntuExtensionImageInfo -HostPlatform 'ubuntu.kvm').BaseImageFile

if (-not (Assert-YurunaBaseImage -BaseImageFile $baseImageFile -GuestFolder $PSScriptRoot)) { exit 1 }

Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_d9b89a1cbf294786' -Arguments @{ vmName = "$VMName"; baseImageFile = "$baseImageFile" })
# --- REGION: Base image provenance
# Emit the source URL from a healthy sidecar; warn when provenance is incomplete.
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.Provenance.psm1') -Force
Write-BaseImageProvenance -BaseImagePath $baseImageFile

# --- REGION: https://yuruna.link/42e220c4-0004
# Wait before resolving the aggregator URL: an empty value remains baked into the guest seed.
$null = Wait-YurunaAggregatorReady
$aggregatorSeedUrl = Get-PoolAggregatorSeedUrl
if (-not $aggregatorSeedUrl -and @(Get-PoolAggregatorServiceClaim).Count -gt 0) { Write-SeedDegradation -VMName $VMName -Name 'aggregatorUrl' }

# --- REGION: Download agent configuration
# Config seconds become Go durations here because the value lands unmodified on
# the daemon's flag line. Defaults match the daemon's own frozen defaults, so a
# host with no downloadAgentService block and a bare daemon behave identically.
$agentScanInterval = '900s'
$agentFreshness    = '86400s'
$agentPrefetchLead = '7200s'
$agentAutoSeed     = 'true'
if ($tc -and $tc.downloadAgentService) {
    $agentConfig = $tc.downloadAgentService
    if ($agentConfig.scanIntervalSeconds) { $agentScanInterval = "$([int]$agentConfig.scanIntervalSeconds)s" }
    if ($agentConfig.freshnessSeconds)    { $agentFreshness    = "$([int]$agentConfig.freshnessSeconds)s" }
    if ($agentConfig.prefetchLeadSeconds) { $agentPrefetchLead = "$([int]$agentConfig.prefetchLeadSeconds)s" }
    # autoSeed is a real boolean, so an explicit `false` must survive: test for
    # presence, not truthiness, or opting out silently reverts to the default.
    if ($null -ne $agentConfig.autoSeed) {
        $agentAutoSeed = if ($agentConfig.autoSeed) { 'true' } else { 'false' }
    }
}
# Squid coordinates for the daemon's byte downloads. Resolve-CacheHostIP answers
# with an address THIS HOST can dial, and a loopback answer is a host-local
# forwarder the guest can never reach, so it is not a usable seed value.
$cacheProxyIP = ''
try {
    $cacheProxyIP = [string](Resolve-CacheHostIP)
} catch {
    Write-Verbose "Resolve-CacheHostIP: $($_.Exception.Message)"
}
if (-not $cacheProxyIP -or $cacheProxyIP -eq '127.0.0.1' -or $cacheProxyIP -eq '::1') { $cacheProxyIP = '' }
# The proxy CA travels in the seed, resolved through this host's pin
# (Resolve-YurunaPinnedProxyCA), instead of the guest fetching it over HTTP.
$cacheCAB64 = ''
if ($cacheProxyIP) {
    Import-Module (Join-Path $PSScriptRoot '../../../runner/modules/Test.CachingProxy.psm1') -Global -Force -WarningAction SilentlyContinue
    $cacheUrlHost = if ($cacheProxyIP.Contains(':')) { "[$cacheProxyIP]" } else { $cacheProxyIP }
    $cacheCA = Get-CachingProxyServiceCACertBase64 -CacheCAUrl "http://$cacheUrlHost/yuruna-squid-ca.crt" -CacheHost $cacheProxyIP -MaxAttempts 2
    if ($cacheCA.Refused) {
        # An agent seeded with another root would meet a proxy that bumps with
        # this one; the refusal is reported as source_integrity, not built around.
        Write-Error (Format-YurunaOperatorMessage -Key 'host.proxy_ca_refused_build' -Arguments @{ vmName = "$VMName"; cacheHost = "$cacheProxyIP"; reason = "$($cacheCA.Reason)" }) -ErrorAction Continue
        exit (Get-YurunaSourceIntegrityExitCode)
    }
    $cacheCAB64 = [string]$cacheCA.CaCertBase64
}
if ($cacheProxyIP) {
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_d4bb65397ec1cb33' -Arguments @{ cacheProxyIp = "$cacheProxyIP" })
} else {
    # Every pool image then bypasses the cache, so this is a warning, which a
    # start that hides this builder's narration still shows.
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_fdd52e517bbdfc60')
}

# --- REGION: Render user-data / meta-data
# See https://yuruna.link/42e220c4-0004
# Render both templates before teardown so an invalid seed leaves the VM intact.
Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.CloudInitTemplate.psm1') -Force
# The NAS password is fetched by the guest over mutual TLS; the seed carries
# only this VM's client leaf for the configuration service.
Import-Module (Join-Path $PSScriptRoot '../../../runner/modules/Test.ConfigurationServiceCA.psm1') -Force
$configSeed = Get-YurunaConfigServiceSeedMaterial -VMName $VMName -HostID ([string]$poolNas.HostID) -Config $tc -DownloadAgent
$userData = New-CloudInitUserData `
    -BasePath    $baseUserData `
    -OverlayPath $overlayUserData `
    -RepoRoot    $repoRoot `
    -ServiceVMName $VMName `
    -Replacement @{
        YURUNA_LANGUAGE_PLACEHOLDER = $serviceLanguage
        YURUNA_ALLOW_PSEUDO_LOCALE_PLACEHOLDER = $allowPseudoLocaleValue
        SSH_AUTHORIZED_KEY_PLACEHOLDER = $SshAuthorizedKey
        PASSWORD_PLACEHOLDER           = $AdminPassword
        YURUNA_SYZYGY_SERVICE_IP_PLACEHOLDER     = $YurunaHostIP
        YURUNA_SYZYGY_SERVICE_PORT_PLACEHOLDER   = $YurunaHostPort
        YURUNA_HOST_ID_PLACEHOLDER     = $poolNas.HostID
        YURUNA_AGGREGATOR_URL_PLACEHOLDER      = $aggregatorSeedUrl
        POOL_NAS_NETWORK_PATH_PLACEHOLDER  = $poolNas.NetworkPath
        POOL_NAS_NETWORK_IP_PLACEHOLDER    = $poolNas.NetworkIP
        POOL_NAS_NETWORK_USER_PLACEHOLDER  = $poolNas.NetworkUser
        IMAGES_NAS_NETWORK_PATH_PLACEHOLDER = $imagesNas.NetworkPath
        IMAGES_NAS_NETWORK_IP_PLACEHOLDER   = $imagesNas.NetworkIP
        IMAGES_STORAGE_MODE_PLACEHOLDER     = $imagesMode
        IMAGES_SINGLE_DOWNLOAD_LIMIT_PLACEHOLDER = $imagesNas.SingleDownloadLimit
        YURUNA_CONFIG_SERVICE_PORT_PLACEHOLDER               = $configSeed.Port
        YURUNA_CONFIG_SERVICE_CA_CERT_BASE64_PLACEHOLDER     = $configSeed.CaCertBase64
        YURUNA_CONFIG_SERVICE_CLIENT_CERT_BASE64_PLACEHOLDER = $configSeed.ClientCertBase64
        YURUNA_CONFIG_SERVICE_CLIENT_KEY_BASE64_PLACEHOLDER  = $configSeed.ClientKeyBase64
        DOWNLOAD_AGENT_SCAN_INTERVAL_PLACEHOLDER = $agentScanInterval
        DOWNLOAD_AGENT_FRESHNESS_PLACEHOLDER     = $agentFreshness
        DOWNLOAD_AGENT_PREFETCH_LEAD_PLACEHOLDER = $agentPrefetchLead
        DOWNLOAD_AGENT_AUTO_SEED_PLACEHOLDER     = $agentAutoSeed
        YURUNA_CACHE_PROXY_IP_PLACEHOLDER        = $cacheProxyIP
        YURUNA_CACHE_CA_CERT_BASE64_PLACEHOLDER  = $cacheCAB64
        YURUNA_SERVICE_HOST_NAMES_PLACEHOLDER    = $serviceHostnames
    } -Confirm:$false
$metaData = ConvertTo-CloudInitServiceSeed -TemplateContent (Get-Content -Raw -LiteralPath $metaDataTemplate) -VMName $VMName

# --- REGION: Remove existing VM
# See https://yuruna.link/42e220c4-0004
# Runs after the plan, the base image and the rendered seed are confirmed,
# so a refused input or a failed fetch never destroys a working VM.
Import-Module (Join-Path $PSScriptRoot '../modules/Yuruna.Host.psm1') -DisableNameChecking -Verbose:$false
$virshUri = 'qemu:///system'
Remove-KvmDomainDefinition -VMName $VMName -Confirm:$false

# --- REGION: Create copies and files for VM
$vmDir   = Join-Path (Get-YurunaHostDataRoot) "vms/$VMName"
$diskImg = Join-Path $vmDir "$VMName.qcow2"
$seedImg = Join-Path $vmDir 'seed.iso'
New-Item -ItemType Directory -Force -Path $vmDir | Out-Null

# --- REGION: KVM storage search ACL
# See https://yuruna.link/42e220c4-0004
Import-Module (Join-Path $PSScriptRoot '../modules/Yuruna.KvmStorage.psm1') -DisableNameChecking
Grant-KvmStorageSearchAccess -Directory $vmDir -Confirm:$false

# --- REGION: Copy base image -> per-VM disk
# See https://yuruna.link/42e220c4-0004
# Copy the base image: a persistent VM cannot depend on a backing file that rotates.
if (Test-Path -LiteralPath $diskImg) { Remove-Item -Force -LiteralPath $diskImg }
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_8531557fc4c0c787')
# Avoid allocating unused space in the copied qcow2.
# GNU cp's default detects already-sparse files. --sparse=always turns long
# runs of zero bytes into holes even when the source is dense.
& /bin/cp --sparse=always -- $baseImageFile $diskImg
if ($LASTEXITCODE -ne 0) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_a61a7d21cdb5e750' -Arguments @{ baseImageFile = "$baseImageFile"; diskImg = "$diskImg" }) -ErrorAction Continue
    exit 1
}

# --- REGION: Grow the per-VM disk to 256 GB
# Apparent size only: qcow2 grows on write, so the host gives up nothing
# until the download agent actually stores that much. The pool itself
# lives on the NAS, not here.
if (-not (Expand-ExtensionVMDisk -Path $diskImg -SizeBytes 256GB -Format 'qcow2')) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_6012ed9325995e9f' -Arguments @{ diskImg = "$diskImg" }) -ErrorAction Continue
    exit 1
}

# --- REGION: Stage the cloud-init seed directory
# The seed carries the admin password. It is staged in a private (0700)
# workspace beside the disk and published as an owner-only image, and the
# finally below removes the workspace on every exit, a failed build included.
Import-Module (Join-Path $repoRoot 'framework/host/modules/Yuruna.SeedMedia.psm1') -Force
# A plaintext source an older builder left beside the disk goes first.
Remove-Item -LiteralPath (Join-Path $vmDir 'seed.src') -Recurse -Force -ErrorAction SilentlyContinue
$seedWorkspace = $null
try {
    $seedWorkspace = New-SeedMediaWorkspace -ParentPath $vmDir
    $seedDir = $seedWorkspace.Source

    Set-Content -LiteralPath (Join-Path $seedDir 'user-data') -Value $userData -NoNewline
    Set-Content -LiteralPath (Join-Path $seedDir 'meta-data') -Value $metaData -NoNewline
    # --- REGION: https://yuruna.link/4220a755-000b
    Copy-Item -Path (Join-Path $repoRoot 'framework/host/vmconfig/guest-dhcp.network-config') `
        -Destination (Join-Path $seedDir 'network-config')

    # --- REGION: Generate cloud-init seed ISO
    & genisoimage -output $seedWorkspace.Image -volid cidata -joliet -rock `
        (Join-Path $seedDir 'user-data') (Join-Path $seedDir 'meta-data') `
        (Join-Path $seedDir 'network-config') 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_3d53fa1f73f89fed' -Arguments @{ lastExitCode = "$LASTEXITCODE" }) -ErrorAction Continue
        exit 1
    }
    Publish-SeedMediaImage -Workspace $seedWorkspace -Path $seedImg -Confirm:$false

    Write-Output ""
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_2fcefbb032f41229')
    Write-Output "  user:     download-agent-service-admin"
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_32648bd2ca442e7e')
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_fa07a6efcd13635f')
    Write-Output "    virt-viewer --connect $virshUri $VMName"
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_095582e0ec3b9dc8')
    Write-Output ""

    # --- REGION: Create and configure the libvirt domain
    if (-not (New-KvmServiceDomain -VMName $VMName -DiskPath $diskImg -SeedPath $seedImg -NetworkName $networkName -MemoryMiB 2048 -Confirm:$false)) { exit 1 }

    # The agent is meant to be always available: a host that reboots with no runner
    # active would otherwise leave the pool unserved until someone re-runs the
    # start script. The service-VM roster re-ensure remains the guarantee; this is
    # the cheap belt-and-braces libvirt already offers.
    $autostartOut = Invoke-Virsh -VirshArgs @('autostart', $VMName)
    if ($LASTEXITCODE -ne 0) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_d86a196b1addbb2e' -Arguments @{ vmName = "$VMName"; join = "$($autostartOut -join '; ')" })
    }

} finally {
    # --- REGION: Clean up temporary files
    Remove-SeedMediaWorkspace -Workspace $seedWorkspace -Confirm:$false
}

# --- REGION: Wait for VM IP
# See https://yuruna.link/42e220c4-0004
# Bridged discovery can require the first-boot guest-agent installation, not just DHCP.
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_2c8ff2df499f232c')
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_b93b853caa0a1c89')

$dockIP = Wait-KvmGuestIP -VMName $VMName -DiskPath $diskImg -TimeoutSeconds 1200
if (-not $dockIP) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_2387f9a3bd0995a8' -Arguments @{ vmName = "$VMName"; virshUri = "$virshUri" }) -ErrorAction Continue
    exit 1
}

Write-Output ""
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_250f3d63ba951317')
Write-Output "  VM:       $VMName"
Write-Output "  IP:       $dockIP"
Write-Output "  Network:  $networkName"
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_0d2c724a13016680' -Arguments @{ dockIp = "$dockIP" })
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_a0be18b888b1e5b4' -Arguments @{ dockIp = "$dockIP" })
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_3e974f3b27099a83' -Arguments @{ virshUri = "$virshUri"; vmName = "$VMName" })
Write-Output ""
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_57389bd87d496290')
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_01b477e8e8a80cd5')
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_7e7ca66d8925191f')
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_6867e2b5e9483983' -Arguments @{ dockIp = "$dockIP" })
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_aa82b2cbd9678151')
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_c2aed401248959b0')
exit 0
