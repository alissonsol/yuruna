<#PSScriptInfo
.VERSION 2026.12.18
.GUID 420eae9d-b5a9-4ca6-af97-df678c83b820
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
    Provides the shared Ubuntu Server release builder workflow.
#>

param(
    [string]$VMName = "ubuntu-server01",
    # A bound URL, including empty for direct fetching, overrides discovery.
    # See https://yuruna.link/42e220c4-0004
    [string]$CachingProxyUrl,
    # Versioned usernames keep release-specific guest logs distinguishable.
    [string]$Username = 'yuuser26',
    # An empty hostname follows the VM name for host-side lookup.
    [string]$Hostname = '',
    # An empty key derives the guest MAC address from the hostname.
    [string]$MacAddressKey = '',
    # Accept raw bytes or a KB/MB/GB suffix; an empty value keeps the host default.
    # See https://yuruna.link/42fa6f45-0016
    [string]$MemoryStartupBytes = '',
    # An empty core count keeps the host default; explicit values are clamped.
    # See https://yuruna.link/42fa6f45-0015
    [string]$Cores = '',
    [Parameter(Mandatory)][ValidateSet('24', '26')][string]$Release,
    [Parameter(Mandatory)][string]$GuestScriptRoot,
    [string]$EnvironmentErrorKey
)

Import-Module (Join-Path $GuestScriptRoot '../../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
# --- REGION: https://yuruna.link/42e220c4-0004
# Stop on failed VM configuration; the child process exit is the caller's failure signal.
$ErrorActionPreference = 'Stop'

# --- REGION: Log level from environment
# See https://yuruna.link/42e220c4-0003
# Reuse the caller's log module; a forced reload discards its state.
$_logLevelMod = Join-Path $GuestScriptRoot '../../../runner/modules/Test.LogLevel.psm1'
if (-not (Get-Command Use-LogLevelFromEnv -ErrorAction SilentlyContinue) -and (Test-Path $_logLevelMod)) {
    Import-Module $_logLevelMod -Global
}
if (Get-Command Use-LogLevelFromEnv -ErrorAction SilentlyContinue) { Use-LogLevelFromEnv }

# --- REGION: Validate the VM name
if ($VMName -notmatch '^[a-zA-Z0-9._-]+$') {
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_e147c2f7708fdd27' -Arguments @{ vmName = "$VMName" })
    exit 1
}

# --- REGION: Validate the guest hostname
# Use the durable name for DHCP even when the VM slot has a temporary name.
if ($Hostname -and $Hostname -notmatch '^[a-zA-Z0-9.-]+$') {
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_cd82e39650ead9bb' -Arguments @{ hostname = "$Hostname" })
    exit 1
}
$GuestHostname = if ($Hostname) { $Hostname } else { $VMName }

$ScriptDir = $GuestScriptRoot
$GuestDir = "$HOME/.yuruna/guest.nosync"
New-Item -ItemType Directory -Force -Path $GuestDir | Out-Null
$UtmDir = "$GuestDir/$VMName.utm"
$DataDir = "$UtmDir/Data"
$downloadDir = "$HOME/.yuruna/image/ubuntu.env"

# --- REGION: Environment checks
# See https://yuruna.link/42d69dfa-000a
# UTM 4.x requires macOS 12 or later.
$macosVersion = & sw_vers -productVersion 2>$null
$macosMajor = [int]($macosVersion -split '\.')[0]
if ($macosMajor -lt 12) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_f51ff9819bafacb5' -Arguments @{ macosVersion = "$macosVersion" }) -ErrorAction Continue
    exit 1
}
Write-Verbose "macOS version: $macosVersion (OK)"

# --- REGION: Host architecture
# QEMU with HVF supports any Apple M chip.
$chipName = (& system_profiler SPHardwareDataType 2>$null | Select-String "Chip" | ForEach-Object { $_ -replace '.*Chip:\s*', '' }).Trim()
if (-not $chipName) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_c748b36dc0a02031') -ErrorAction Continue
    exit 1
}
if ($chipName -notmatch 'Apple M\d') {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_7e08260225888b2c' -Arguments @{ chipName = "$chipName" }) -ErrorAction Continue
    exit 1
}
Write-Verbose "Chip: $chipName (OK)"

# --- REGION: UTM version
# The QEMU backend uses ConfigurationVersion 4.
$utmPlist = "/Applications/UTM.app/Contents/Info.plist"
if (-not (Test-Path $utmPlist)) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_b17b4a09c8f6f0f6') -ErrorAction Continue
    exit 1
}
$utmVersion = (& /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" $utmPlist 2>$null)
if ($utmVersion) {
    $utmParts = $utmVersion -split '\.'
    $utmMajor = [int]$utmParts[0]
    if ($utmMajor -lt 4) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_ce8e82f0d1b545c8' -Arguments @{ utmVersion = "$utmVersion" }) -ErrorAction Continue
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_9c80476fdd14c462') -ErrorAction Continue
        exit 1
    }
    Write-Verbose "UTM version: $utmVersion (OK)"
} else {
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_fa7ca00859916941')
}

Write-Verbose "All requirements met."
Write-Output ""

# --- REGION: Locate cloud-init templates
# See https://yuruna.link/42e220c4-0004
$repoRoot         = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $GuestScriptRoot)))
$hostVMConfigDir  = Join-Path $repoRoot 'framework/host/vmconfig'
$baseUserData     = Join-Path $hostVMConfigDir 'ubuntu.server.base.user-data'
$overlayUserData  = Join-Path $hostVMConfigDir 'ubuntu.server.utm.overlay.yml'
$metaDataTemplate = Join-Path $hostVMConfigDir 'ubuntu.server.meta-data'
foreach ($f in @($baseUserData, $overlayUserData, $metaDataTemplate)) {
    if (-not (Test-Path -LiteralPath $f)) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_9a1ef2a7551102d0' -Arguments @{ f = "$f" }) -ErrorAction Continue
        exit 1
    }
}

# --- REGION: Seek the base image
# See https://yuruna.link/42e220c4-0003
# Fetch missing media once; fail if manual-download requirements remain unmet.
$baseImageName = "host.macos.utm.guest.ubuntu.server.$Release"
$baseImageFile = Join-Path $downloadDir "$baseImageName.iso"
Import-Module -Name (Join-Path (Split-Path -Parent (Split-Path -Parent $GuestScriptRoot)) 'modules/Yuruna.Image.psm1') -Force
if (-not (Assert-YurunaBaseImage -BaseImageFile $baseImageFile -GuestFolder $GuestScriptRoot)) { exit 1 }

# --- REGION: Vault user password
# See https://yuruna.link/42e220c4-0004
# Read the persistent host vault; a new cycle must not reset credentials.
$_repoRootForExt = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $ScriptDir)))
Import-Module (Join-Path $_repoRootForExt 'framework/runner/modules/Test.Extension.psm1') -Global -Force -Verbose:$false
$_authActiveName = @(Import-Extension -Area 'authentication' -RequireSingle)[0]
$Password = Get-LocalOSPassword -Username $Username
if (-not $Password) { Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_a8c8c2c47e517a44' -Arguments @{ username = "$Username" }) -ErrorAction Continue; exit 1 }
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_762658980a25b8fb' -Arguments @{ authActiveName = "$_authActiveName" })
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_c427eb2402415f42' -Arguments @{ authentication = "$(Resolve-ExtensionAreaDir -Area 'authentication')" })

# --- REGION: Autoinstall password hash
# See https://yuruna.link/429f3d06-0017
# Keep the shared hash helper: its -- separator protects leading-dash passwords.
Import-Module (Join-Path $_repoRootForExt 'framework/automation/Yuruna.Common.psm1') -Force -DisableNameChecking
try {
    $PasswordHash = ConvertTo-Sha512CryptHash -Plaintext $Password
} catch {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_a22129b198b9c117' -Arguments @{ message = "$($_.Exception.Message)" }) -ErrorAction Continue
    exit 1
}

Write-Verbose "Creating VM '$VMName' using image: $baseImageFile"
# --- REGION: Base image provenance
# Emit the source URL from a healthy sidecar; warn when provenance is incomplete.
Import-Module (Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $GuestScriptRoot)))) 'framework/runner/modules/Test.Provenance.psm1') -Force
Write-BaseImageProvenance -BaseImagePath $baseImageFile

# --- REGION: Import host modules
# Load shared helpers (retry-on-EACCES bundle removal -- handles the race
# where UTM.app / QEMUHelper.xpc still holds file handles on disk.qcow2
# immediately after `utmctl delete`).
Import-Module (Join-Path (Split-Path -Parent $ScriptDir) "modules/Yuruna.Host.psm1") -Force

# --- REGION: Remove existing VM
# See https://yuruna.link/42e220c4-0004
# Check the seed templates and base image before removing the working VM.
if (-not (Remove-UtmTestVM -VMName $VMName -Confirm:$false)) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_7565389d0d010c89' -Arguments @{ utmDir = "$UtmDir" }) -ErrorAction Continue
    exit 1
}
# --- REGION: Create copies and files for VM
New-Item -ItemType Directory -Force -Path $DataDir | Out-Null

$DestIso = "$DataDir/$VMName.iso"
Copy-Item -Path $baseImageFile -Destination $DestIso
Write-Verbose "Copied installer ISO as: $VMName.iso"

# --- REGION: Create empty install target
# All hosts use a 64 GB sparse disk for Kubernetes and .NET builds. In
# framework/host/vmconfig/ubuntu.server.base.user-data, "sizing-policy: all" lets
# the root logical volume use the full physical volume.
$DiskImage = "$DataDir/disk.qcow2"
Write-Verbose "Creating 64GB disk image (qcow2 format for QEMU backend)..."
& qemu-img create -f qcow2 "$DiskImage" 64G 2>&1 | ForEach-Object { Write-Verbose $_ }
if ($LASTEXITCODE -ne 0) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_15c7a852ad128a63') -ErrorAction Continue
    exit 1
}

# --- REGION: Stage the cloud-init seed directory
# The seed carries the autoinstall password hash and the harness key. It is
# staged in a private (0700) workspace inside the bundle and published as an
# owner-only image, and the finally below removes the workspace on every exit,
# a failed build included.
Import-Module (Join-Path $GuestScriptRoot '../../modules/Yuruna.SeedMedia.psm1') -Force
# A plaintext source an older builder left in the image directory goes first.
Remove-Item -LiteralPath (Join-Path $downloadDir "seed_temp/$VMName") -Recurse -Force -ErrorAction SilentlyContinue
$seedWorkspace = $null
try {
    $seedWorkspace = New-SeedMediaWorkspace -ParentPath $DataDir
    $SeedDir = $seedWorkspace.Source

    # --- REGION: Yuruna harness SSH key
    # See https://yuruna.link/42e220c4-0004
    # Seed the shared harness key so guest provisioning and failure diagnostics agree.
    $TestSshModule = Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $ScriptDir)))) "framework/runner/modules/Test.Ssh.psm1"
    Import-Module $TestSshModule -Force
    $SshAuthorizedKey = Get-YurunaSshPublicKey
    if (-not $SshAuthorizedKey) { Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_6424990f88c7f7bc' -Arguments @{ testSshModule = "$TestSshModule" }) -ErrorAction Continue; exit 1 }

    # --- REGION: Detect the caching proxy
    # See https://yuruna.link/42e220c4-0004
    # A bound URL, including empty for direct fetching, overrides discovery. A missing
    # or stopped cache permits direct fetching; a running but unresponsive cache fails.
    # See https://yuruna.link/4220a755-0017
    if ($PSBoundParameters.ContainsKey('CachingProxyUrl')) {
        # URL was forwarded by the caller (test runner). Skip the probe so this
        # script and the runner's detection agree on a single cache URL.
        if ($CachingProxyUrl) {
            Write-Verbose "  caching proxy URL forwarded by caller: $CachingProxyUrl -- skipping local probe."
        } else {
            Write-Verbose "  No proxy forwarded by caller -- guest will download directly."
        }
    } else {
    $CachingProxyUrl = ""
    $cacheVMName = Get-CacheVMName
    $cacheState = Get-VMStateRecord -VMName $cacheVMName
    $squidStatus = [string]$cacheState.State

    # Delegate to the host driver: state-file and UTM guest-address discovery
    # (self-healing if state went stale). Yuruna.Host is already imported
    # by the caller via Initialize-YurunaHost. Returns http://<lan-ip>:3128
    # or $null.
    $probedUrl = $null
    try { $probedUrl = Resolve-CachingProxyUrl } catch {
        Write-Verbose "Resolve-CachingProxyUrl threw: $($_.Exception.Message)"
    }

    if ($probedUrl) {
        $CachingProxyUrl = $probedUrl
        Write-Verbose "  caching-proxy-service reachable on LAN -- guest will use $CachingProxyUrl."
    } elseif ($squidStatus -eq 'running') {
        # VM is up but no :3128 answer was found on the LAN. Could be: the
        # bridged DHCP lease failed (Wi-Fi AP MAC filter), cloud-init still
        # bringing up squid (5-15 min on first boot), or the recorded guest address
        # does not match the cache's current lease. Abort loudly so this
        # surfaces during the install, not as a slow 429 storm later.
        $detail = @"

========
ERROR: $cacheVMName VM is started but no :3128 listener was
       found at the recorded or UTM-discovered guest address.
========
  utmctl status $cacheVMName : $squidStatus
  Recorded / UTM guest address      : no answer

The cache VM is bridged to the host's physical NIC (QEMU/vmnet
bridged mode) and is expected to have a DHCP lease on the
same /24 the host is on. If it doesn't answer:
  * Wi-Fi AP may be filtering the cache's locally-administered MAC
    (rotate the cache and retry on a network that allows it, or
    switch to Ethernet).
  * cloud-init may still be installing squid (5-15 min first boot).
  * LAN may not be /24 (the scan assumes a single contiguous /24).

Fix:
  operate/service/Start-CacheVM.ps1   (rebuilds and re-discovers; safe to re-invoke)

To intentionally skip the cache:
  operate/service/Stop-CacheVM.ps1     (guest will then WARN and download direct).
========
"@
        $Host.UI.WriteLine([ConsoleColor]::Red, $Host.UI.RawUI.BackgroundColor, $detail)
        exit 1
    } elseif ($squidStatus -notin @('stopped', 'absent')) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.utm_cache_state_unconfirmed' -Arguments @{ state = "$squidStatus"; reason = "$($cacheState.Reason)" }) -ErrorAction Continue
        exit 1
    } elseif ($squidStatus) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_b8e47643acd55dfa' -Arguments @{ squidStatus = "$squidStatus" })
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_852eb7f6f45f8c86')
    } else {
        if (-not $utmctl) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_ed6f405da50b5ea4')
        } else {
            Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_9a5f74f11757033e')
        }
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_d02a5e01de3815cb')
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_13283fba83b986c8')
    }
    }

    # --- REGION: Build the autoinstall apt block
    # See https://yuruna.link/429f3d06-000a
    # Use the shared apt builder to keep mirror selection and retry budgets identical.
    Import-Module (Join-Path $RepoRoot 'framework/automation/Yuruna.GuestSeed.psm1') -Force
    $AptProxyBlock = New-AptProxyBlock -PrimaryUri 'http://ports.ubuntu.com/ubuntu-ports' -CachingProxyUrl $CachingProxyUrl

    # --- REGION: Yuruna host coordinates
    # See https://yuruna.link/4220a755-001b
    # Bake the host-service address reachable through the selected guest network.
    $YurunaHostIP = Get-GuestReachableHostIP
    Import-Module (Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $ScriptDir)))) 'framework/runner/modules/Test.Config.psm1') -Global -Force
    $_statusSeed = Get-YurunaHostServiceSeed -RepoRoot (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $ScriptDir))))
    $YurunaHostPort = $_statusSeed.Port

    # --- REGION: Fetch the proxy CA cert
    # Embedded in the seed as base64.
    # See https://yuruna.link/4220a755-0015
    # An empty $CACertBase64 is NOT a harmless no-op (curl rc=60 SSL-bump gate).
    Import-Module (Join-Path $RepoRoot "framework/runner/modules/Test.CachingProxy.psm1") -Force -DisableNameChecking
    $CACertBase64 = ""
    $cacheVMIP = $null
    if ($CachingProxyUrl) {
        try { $cacheVMIP = ([uri]$CachingProxyUrl).IdnHost } catch { $cacheVMIP = $null }
    }
    if ($CachingProxyUrl -and $cacheVMIP) {
        $cacheVMHost = Format-IPUrlHost $cacheVMIP
        $ca = Get-CachingProxyServiceCACertBase64 -CacheCAUrl "http://${cacheVMHost}/yuruna-squid-ca.crt" -CacheHost $cacheVMIP
        $CACertBase64 = $ca.CaCertBase64
        if ($ca.Exhausted) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_f2bb24df290cd0c1')
        }
        if ($ca.Refused) {
            # A guest seeded with another root would meet a proxy that bumps with
            # this one; the refusal is reported as source_integrity, not built around.
            Write-Error (Format-YurunaOperatorMessage -Key 'host.proxy_ca_refused_build' -Arguments @{ vmName = "$VMName"; cacheHost = "$cacheVMIP"; reason = "$($ca.Reason)" }) -ErrorAction Continue
            exit (Get-YurunaSourceIntegrityExitCode)
        }
    } elseif ($CachingProxyUrl) {
        # No cache IP resolved: surface it rather than skipping silently.
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_3116a0bcc76026cb' -Arguments @{ cachingProxyServiceUrl = "$CachingProxyUrl" })
    }

    # --- REGION: Render user-data / meta-data
    # See https://yuruna.link/4220a755-0003
    # Embed the guest libraries as base64 write_files entries so bootstrap needs no download.
    Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.CloudInitTemplate.psm1') -Force
    $null = New-CloudInitUserData `
        -BasePath    $BaseUserData `
        -OverlayPath $OverlayUserData `
        -RepoRoot    $RepoRoot `
        -OutputPath  "$SeedDir/user-data" `
        -Replacement @{
            HOSTNAME_PLACEHOLDER           = $GuestHostname
            USERNAME_PLACEHOLDER           = $Username
            HASH_PLACEHOLDER               = $PasswordHash
            SSH_AUTHORIZED_KEY_PLACEHOLDER = $SshAuthorizedKey
            APT_PROXY_BLOCK_PLACEHOLDER    = $AptProxyBlock
            CACHING_PROXY_URL_PLACEHOLDER  = $CachingProxyUrl
            CA_CERT_BASE64_PLACEHOLDER     = $CACertBase64
            YURUNA_HOST_SERVICE_IP_PLACEHOLDER     = $YurunaHostIP
            YURUNA_HOST_SERVICE_PORT_PLACEHOLDER   = $YurunaHostPort
        } -Confirm:$false
    $MetaData = (Get-Content -Raw -LiteralPath $MetaDataTemplate) `
        -replace 'INSTANCE_ID_PLACEHOLDER', $VMName `
        -replace 'HOSTNAME_PLACEHOLDER', $GuestHostname
    Set-Content -Path "$SeedDir/meta-data" -Value $MetaData -NoNewline
    # --- REGION: https://yuruna.link/4220a755-000b
    # The shared network-config pins DHCP identity during installation and after reboot.
    Copy-Item -LiteralPath (Join-Path $HostVMConfigDir 'guest-dhcp.network-config') `
        -Destination "$SeedDir/network-config" -Force

    # --- REGION: Generate cloud-init seed ISO
    $SeedIso = "$DataDir/seed.iso"
    Write-Verbose "Generating seed.iso with autoinstall configuration..."
    & hdiutil makehybrid -o "$($seedWorkspace.Image)" -joliet -iso -default-volume-name cidata "$SeedDir" 2>&1 | ForEach-Object { Write-Verbose $_ }
    if ($LASTEXITCODE -ne 0) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_fea701fd46026b88') -ErrorAction Continue
        exit 1
    }
    Publish-SeedMediaImage -Workspace $seedWorkspace -Path $SeedIso -Confirm:$false

    # --- REGION: Create and configure the UTM bundle
    # config.plist selects the QEMU backend.
    $TemplatePath = Join-Path $ScriptDir "config.plist.template"
    if (-not (Test-Path $TemplatePath)) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_603b5ff75924a72c' -Arguments @{ templatePath = "$TemplatePath" }) -ErrorAction Continue
        exit 1
    }

    $VMUuid = [guid]::NewGuid().ToString().ToUpper()
    $DiskID = [guid]::NewGuid().ToString().ToUpper()
    $IsoID = [guid]::NewGuid().ToString().ToUpper()
    $SeedID = [guid]::NewGuid().ToString().ToUpper()
    # --- REGION: https://yuruna.link/4220a755-000a
    # Key the MAC by durable guest identity so rebuilds and VM renames keep the DHCP lease.
    # For a new managed snapshot name, use that name. The initial VM keeps the hostname address.
    $macAddressName = if ($MacAddressKey) { $MacAddressKey } else { $GuestHostname }
    $MacAddress = Get-YurunaGuestMacAddress -VMName $macAddressName

    # --- REGION: VNC display
    # See https://yuruna.link/42e220c4-000b
    # Use the same VM name as the capture and keyboard clients.
    $VncDisplay = Get-VncDisplayForVM -VMName $VMName
    $ConsolePort = Get-UtmConsolePortForDisplay -Display $VncDisplay

    # --- REGION: https://yuruna.link/42fa6f45-0015
    $hostCores = [int](& /usr/sbin/sysctl -n hw.physicalcpu)
    if ($hostCores -lt 4) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_b35de16dca777b44' -Arguments @{ hostCores = "$hostCores" }) -ErrorAction Continue
        exit 1
    }
    $vmCores = [math]::Max(4, [math]::Floor($hostCores / 2))
    # Cascaded variables.cores overrules the default; clamp to the host cores.
    if ($Cores) {
        $coresInt = 0
        if (-not [int]::TryParse($Cores, [ref]$coresInt) -or $coresInt -lt 1) {
            Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_0e7d8993e0f54ff9' -Arguments @{ cores = "$Cores" }) -ErrorAction Continue
            exit 1
        }
        if ($coresInt -gt $hostCores) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_fb77dad01082953b' -Arguments @{ coresInt = "$coresInt"; hostCores = "$hostCores" })
            $coresInt = $hostCores
        }
        $vmCores = $coresInt
    }

    # --- REGION: https://yuruna.link/42fa6f45-0016
    # The UTM plist __MEMORY_SIZE__ is in MB, so convert from the byte count.
    try { $vmMemoryBytes = ConvertTo-MemoryStartupBytes $MemoryStartupBytes } catch { Write-Error $_.Exception.Message -ErrorAction Continue; exit 1 }
    $vmMemoryMb = if ($vmMemoryBytes -gt 0) { [int]($vmMemoryBytes / 1MB) } else { 12288 }

    $plistValues = @{
        '__VM_NAME__' = $VMName
        '__VM_UUID__' = $VMUuid
        '__MAC_ADDRESS__' = $MacAddress
        '__DISK_IDENTIFIER__' = $DiskID
        '__DISK_IMAGE_NAME__' = 'disk.qcow2'
        '__ISO_IDENTIFIER__' = $IsoID
        '__ISO_IMAGE_NAME__' = "$VMName.iso"
        '__SEED_IDENTIFIER__' = $SeedID
        '__SEED_IMAGE_NAME__' = 'seed.iso'
        '__VNC_DISPLAY__' = "$VncDisplay"
        '__SERIAL_PORT__' = "$($ConsolePort.Serial)"
        '__MONITOR_PORT__' = "$($ConsolePort.Monitor)"
        '__CPU_COUNT__' = "$vmCores"
        '__MEMORY_SIZE__' = "$vmMemoryMb"
    }
    Write-UtmBundleConfiguration -TemplatePath $TemplatePath -BundlePath $UtmDir -Replacement $plistValues -Confirm:$false
} finally {
    # --- REGION: Clean up temporary files
    Remove-SeedMediaWorkspace -Workspace $seedWorkspace -Confirm:$false
}

# --- REGION: Guidance
Write-Output ""
Write-Verbose "VM bundle created: $UtmDir"
Write-Verbose "Backend: QEMU (HVF) with -vnc 127.0.0.1:$VncDisplay (port $(5900 + $VncDisplay))"
Write-Verbose "Serial console on 127.0.0.1:$($ConsolePort.Serial), QEMU monitor on 127.0.0.1:$($ConsolePort.Monitor) (one client at a time)."
Write-Verbose "Drive without focus: the harness picks up VNC automatically (Get-VncScreenshot,"
Write-Verbose "Send-TextVnc, Send-KeyVnc). UTM no longer needs to be raised to inject keystrokes."
Write-Verbose "Double-click '$VMName.utm' in ~/.yuruna/guest.nosync/ to import it into UTM."
Write-Verbose ""
Write-Verbose "Boot sequence:"
Write-Verbose "  1. Ubuntu Server autoinstalls via subiquity (~5-10 min)."
Write-Verbose "  2. The install powers the VM off; the next start lands at the text-mode login prompt."
Write-Verbose ""
Write-Verbose "Default credentials - username: $Username, password: <vault-managed> (must be changed on first login). Vault: vault/current/vault.yml"

# --- REGION: Completion
# Clear a successful native probe's stale exit code before returning to the wrapper.
exit 0
