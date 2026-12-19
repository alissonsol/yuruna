<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4219b9e1-52b6-463b-b9d7-5d2aecaadd27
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
    Builds the Yuruna download agent VM bundle for macOS UTM.

.DESCRIPTION
    Creates a UTM .utm bundle (QEMU backend with -vnc) that boots the
    arm64 Ubuntu 26.04 LTS cloud image. Cloud-init fetches the framework
    and runs the bring-up script, which mounts image storage and the per-lab
    pool state share, builds the daemon, and launches it under systemd.

    See https://yuruna.link/4268e4cb for the full specification.

.PARAMETER VMName
    Name of the UTM VM. Default: yuruna-download-agent-service.
.PARAMETER AllowPseudoLocale
    Enable developer pseudo locales for this VM. Disabled by default.
.PARAMETER PlanOnly
    Resolve and check every input the build needs, report seed values that
    would be baked empty, and exit 0 without changing anything.
#>

param(
    [Parameter(Position = 0)]
    [string]$VMName = "yuruna-download-agent-service",
    [switch]$AllowPseudoLocale,
    [switch]$PlanOnly
)

Import-Module (Join-Path $PSScriptRoot '../../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
$ErrorActionPreference = 'Stop'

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
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_e147c2f7708fdd27' -Arguments @{ vmName = "$VMName" })
    exit 1
}

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$GuestDir = "$HOME/.yuruna/guest.nosync"
if (-not $PlanOnly) { New-Item -ItemType Directory -Force -Path $GuestDir | Out-Null }
$UtmDir = "$GuestDir/$VMName.utm"
$DataDir = "$UtmDir/Data"
# Per-service scratch dir (cloud-init seed staging). The base image itself is
# shared with the other extension services and lives elsewhere.
$downloadDir = "$HOME/.yuruna/image/download-agent-service"

# --- REGION: Environment checks
$utmPlist = "/Applications/UTM.app/Contents/Info.plist"
if (-not (Test-Path $utmPlist)) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_b17b4a09c8f6f0f6') -ErrorAction Continue
    exit 1
}

# --- REGION: Resolve the build plan
# Every input that can refuse the build is read before anything is torn down,
# so a missing key, password, template or network leaves the working VM
# untouched. -PlanOnly stops after this region, having changed nothing.
$_repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))

# --- REGION: Yuruna harness SSH key
# See https://yuruna.link/42e220c4-0004
# Seed the shared harness key so guest provisioning and failure diagnostics agree.
Import-Module (Join-Path $_repoRoot 'framework/runner/modules/Test.Ssh.psm1')       -Force -DisableNameChecking
Import-Module (Join-Path $_repoRoot 'framework/runner/modules/Test.Extension.psm1') -Global -Force -Verbose:$false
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
$baseUserData     = Join-Path $_repoRoot 'framework/host/vmconfig/download-agent-service.base.user-data'
$overlayUserData  = Join-Path $_repoRoot 'framework/host/vmconfig/download-agent-service.utm.overlay.yml'
$metaDataTemplate = Join-Path $_repoRoot 'framework/host/vmconfig/download-agent-service.meta-data'
foreach ($f in @($baseUserData, $overlayUserData, $metaDataTemplate)) {
    if (-not (Test-Path -LiteralPath $f)) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_9a1ef2a7551102d0' -Arguments @{ f = "$f" }) -ErrorAction Continue
        exit 1
    }
}

# --- REGION: Select the guest network
# See https://yuruna.link/42e220c4-0004
# Resolve the network mode once so the seed and the bundle cannot disagree.
Import-Module (Join-Path (Split-Path -Parent $ScriptDir) 'modules/Yuruna.Host.psm1') -Force
Import-Module (Join-Path $_repoRoot 'framework/runner/modules/Test.PoolStorage.psm1')  -Global -Force
Import-Module (Join-Path $_repoRoot 'framework/runner/modules/Test.YurunaDirectory.psm1')    -Global -Force
Import-Module (Join-Path $_repoRoot 'framework/runner/modules/Test.Config.psm1')       -Global -Force
Import-Module (Join-Path $_repoRoot 'framework/runner/modules/Test.Locale.psm1') -Global -Force
Import-Module (Join-Path $_repoRoot 'framework/runner/modules/Test.CachingProxy.psm1') -Global -Force
Import-Module (Join-Path $PSScriptRoot '../../../automation/Yuruna.Common.psm1') -Force -DisableNameChecking
$NetworkMode = Resolve-UtmNetworkMode

# --- REGION: Yuruna host coordinates
# See https://yuruna.link/4220a755-001b
# Bake the host-service address and storage coordinates for the selected network.
# YURUNA_GUEST_REACHABLE_HOST_IP overrides the host address.
if ($env:YURUNA_GUEST_REACHABLE_HOST_IP) {
    $YurunaHostIP = $env:YURUNA_GUEST_REACHABLE_HOST_IP
} else {
    $YurunaHostIP = Get-GuestReachableHostIP -NetworkMode $NetworkMode
}
if (-not $YurunaHostIP) { $YurunaHostIP = '' }
$_statusSeed = Get-YurunaHostServiceSeed -RepoRoot $_repoRoot -Service Syzygy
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
Import-Module (Join-Path $_repoRoot 'framework/runner/modules/Test.ExtensionService.psm1') -DisableNameChecking -Verbose:$false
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
$baseImageFile = (Get-UbuntuExtensionImageInfo -HostPlatform 'macos.utm').BaseImageFile
if (-not (Assert-YurunaBaseImage -BaseImageFile $baseImageFile -GuestFolder $PSScriptRoot)) { exit 1 }

Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_d9b89a1cbf294786' -Arguments @{ vmName = "$VMName"; baseImageFile = "$baseImageFile" })
# --- REGION: Base image provenance
# Emit the source URL from a healthy sidecar; warn when provenance is incomplete.
Import-Module (Join-Path $_repoRoot 'framework/runner/modules/Test.Provenance.psm1') -Force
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
# with an address THIS HOST can dial, and on macOS that can be 127.0.0.1 -- the
# local forwarder into the cache VM, which no guest can reach -- so a loopback
# answer is not a usable seed value.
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
Import-Module (Join-Path $_repoRoot 'framework/automation/Yuruna.CloudInitTemplate.psm1') -Force
# The NAS password is fetched by the guest over mutual TLS; the seed carries
# only this VM's client leaf for the configuration service.
Import-Module (Join-Path $PSScriptRoot '../../../runner/modules/Test.ConfigurationServiceCA.psm1') -Force
$configSeed = Get-YurunaConfigServiceSeedMaterial -VMName $VMName -HostID ([string]$poolNas.HostID) -Config $tc -DownloadAgent
$UserData = New-CloudInitUserData `
    -BasePath    $baseUserData `
    -OverlayPath $overlayUserData `
    -RepoRoot    $_repoRoot `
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
Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'modules/Yuruna.Host.psm1') -Force
if (-not (Remove-UtmTestVM -VMName $VMName -Confirm:$false)) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_7565389d0d010c89' -Arguments @{ utmDir = "$UtmDir" }) -ErrorAction Continue
    exit 1
}

# --- REGION: Create copies and files for VM
New-Item -ItemType Directory -Force -Path $DataDir | Out-Null

# --- REGION: Copy base image -> per-VM disk
# See https://yuruna.link/429f3d06-0092
# Copy the prebuilt qcow2 cloud image into the bundle as the boot disk; qcow2,
# not raw, avoids the macOS F_PUNCHHOLE alignment failure a raw disk hits.
$DiskImage = "$DataDir/disk.qcow2"
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_6288433a06ff55be')
# `/bin/cp -c` triggers APFS clone (O(1), sparse-preserving). Falls back
# to Copy-Item if the destination isn't APFS (rare). Full path bypasses
# the PowerShell `cp` alias for Copy-Item.
& /bin/cp -c $baseImageFile $DiskImage
if ($LASTEXITCODE -ne 0) {
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_6a80b3350f680db8')
    Copy-Item -Path $baseImageFile -Destination $DiskImage
}

# --- REGION: Grow the per-VM disk to 256 GB
# Apparent size only: qcow2 grows on write, so the host gives up nothing
# until the download agent actually stores that much. The pool itself
# lives on the NAS, not here.
if (-not (Expand-ExtensionVMDisk -Path $DiskImage -SizeBytes 256GB -Format 'qcow2')) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_5a636fde131a5a2f' -Arguments @{ diskImage = "$DiskImage" }) -ErrorAction Continue
    exit 1
}

# --- REGION: Stage the cloud-init seed directory
# The seed carries the admin password. It is staged in a private (0700)
# workspace inside the bundle and published as an owner-only image, and the
# finally below removes the workspace on every exit, a failed build included.
Import-Module (Join-Path $PSScriptRoot '../../modules/Yuruna.SeedMedia.psm1') -Force
# A plaintext source an older builder left in the image directory goes first.
Remove-Item -LiteralPath (Join-Path $downloadDir "seed_temp/$VMName") -Recurse -Force -ErrorAction SilentlyContinue
$seedWorkspace = $null
try {
    $seedWorkspace = New-SeedMediaWorkspace -ParentPath $DataDir
    $SeedDir = $seedWorkspace.Source

    Set-Content -LiteralPath (Join-Path $SeedDir 'user-data') -Value $UserData -NoNewline
    Set-Content -LiteralPath (Join-Path $SeedDir 'meta-data') -Value $metaData -NoNewline
    # --- REGION: https://yuruna.link/4220a755-000b
    Copy-Item -Path (Join-Path $_repoRoot 'framework/host/vmconfig/guest-dhcp.network-config') `
        -Destination (Join-Path $SeedDir 'network-config')

    # --- REGION: Generate cloud-init seed ISO
    $SeedIso = "$DataDir/seed.iso"
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_5f1478be62ab5e8d')
    & hdiutil makehybrid -o "$($seedWorkspace.Image)" -joliet -iso -default-volume-name cidata "$SeedDir" 2>&1 | ForEach-Object { Write-Verbose $_ }
    if ($LASTEXITCODE -ne 0) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_fea701fd46026b88') -ErrorAction Continue
        exit 1
    }
    Publish-SeedMediaImage -Workspace $seedWorkspace -Path $SeedIso -Confirm:$false

    # --- REGION: Create and configure the UTM bundle
    # config.plist selects the QEMU backend.
    Import-Module (Join-Path $PSScriptRoot '../modules/Yuruna.Host.psm1') -DisableNameChecking -Verbose:$false
    New-UtmServiceBundleConfiguration -TemplatePath (Join-Path $ScriptDir 'config.plist.template') -BundlePath $UtmDir -VMName $VMName -NetworkMode $NetworkMode -MemoryMiB 2048 -Confirm:$false
    $VncDisplay = Get-VncDisplayForVM -VMName $VMName

} finally {
    # --- REGION: Clean up temporary files
    Remove-SeedMediaWorkspace -Workspace $seedWorkspace -Confirm:$false
}

# --- REGION: Guidance
# See https://yuruna.link/42e220c4-0004
# UTM bundles are registered and started by the operator, so this phase prints
# the next steps instead of waiting for an IP.
# Keep the here-string literal: expandable strings would execute the shell examples.
Write-Output ""
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_e12d6ba22d26fe5a')
Write-Output "  Path:      $UtmDir"
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_0a95ec9679adce8d' -Arguments @{ vncDisplay = "$VncDisplay"; vncDisplay2 = "$(5900 + $VncDisplay)" })
Write-Output ""
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_a19074ac4867746e')
Write-Output "    user:     download-agent-service-admin"
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_0650f798a0996483')
$guidance = @'

Next steps:

  1. Register with UTM:
       open '__UTM_DIR__'    # double-click equivalent

  2. Start the VM and wait 1-3 minutes for cloud-init:
       utmctl start __VM_NAME__

  3. Find the VM's IP. The seed installs qemu-guest-agent, so
     `utmctl ip-address __VM_NAME__` answers once the guest has booted;
     until it does (or on an older bundle), use one of these instead:
     a) Look in the UTM window console; eth0 prints its IP at the
        login prompt after DHCP.
     b) Your LAN router's DHCP leases (the VM is bridged, so macOS's
        /var/db/dhcpd_leases does not contain it).

  4. Watch the bring-up (cloud-init fetches the framework and builds +
     launches the daemon; the harness key stays authorized on :22):
       ssh download-agent-service-admin@$ip 'sudo tail -f /var/log/cloud-init-output.log'

  5. Once cloud-init finishes, the download-agent-service UI serves on :80:
       open http://$ip/

See https://yuruna.link/4268e4cb.
'@
Write-Output ($guidance.
    Replace('__VM_NAME__', $VMName).
    Replace('__UTM_DIR__', $UtmDir))

# --- REGION: Restore operator file ownership
# See https://yuruna.link/42e220c4-0004
# If invoked through sudo, return generated artifacts to the original operator.
[void](Restore-SudoUserOwnership -Path @("$HOME/.yuruna", "$HOME/.yuruna/image", $GuestDir, (Join-Path $_repoRoot 'data')) -Confirm:$false)
