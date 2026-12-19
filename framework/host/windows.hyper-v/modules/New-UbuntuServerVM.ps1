<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42aeab54-8f84-4752-b632-c84283524072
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
    Provides the shared Hyper-V Ubuntu Server release builder workflow.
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
    # Nested virtualization is opt-in and requires an AMD64 Hyper-V host.
    # See https://yuruna.link/42e220c4-0004
    [string]$ExposeVirtualizationExtensions = '',
    [Parameter(Mandatory)][ValidateSet('24', '26')][string]$Release,
    [Parameter(Mandatory)][string]$GuestScriptRoot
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

$ProgressPreference = 'SilentlyContinue'

# --- REGION: Import host modules
# Loaded before the host checks: Assert-HyperVEnabled comes from this driver.
$ScriptDir = $GuestScriptRoot
$commonModulePath = Join-Path -Path (Split-Path -Parent $ScriptDir) -ChildPath "modules/Yuruna.Host.psm1"
Import-Module -Name $commonModulePath -Force

# --- REGION: Environment checks
$hostCores = (Get-CimInstance -ClassName Win32_Processor | Measure-Object -Property NumberOfCores -Sum).Sum
if ($hostCores -lt 4) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_b35de16dca777b44' -Arguments @{ hostCores = "$hostCores" }) -ErrorAction Continue
    exit 1
}

# --- REGION: Elevation check
if (-not ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole] "Administrator")) {
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_3e3de8bf7b8f6ba1')
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_73905e18abf967cb')
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_d9fd336c78bc7623')
    exit 1
}

# --- REGION: Hyper-V feature
# See https://yuruna.link/429fb30b-001d and https://yuruna.link/429fb30b-001e
if (-not (Assert-HyperVEnabled -InformationAction Continue)) { exit 1 }

$downloadDir = (Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Get-VMHost').VirtualHardDiskPath
if (!(Test-Path -Path $downloadDir)) {
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_84177e952e2487af' -Arguments @{ downloadDir = "$downloadDir" })
    exit 1
}

# --- REGION: Nested virtualization
# See https://yuruna.link/42e220c4-0004
$exposeVirt = $false
if ($ExposeVirtualizationExtensions) {
    if (-not [bool]::TryParse($ExposeVirtualizationExtensions, [ref]$exposeVirt)) {
        Write-Error (Format-YurunaOperatorMessage -Key 'exceptions.host_6ac6dfe19b3c2194' -Arguments @{ exposeVirtualizationExtensions = "$ExposeVirtualizationExtensions" }) -ErrorAction Continue
        exit 1
    }
}
if ($exposeVirt -and [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne [System.Runtime.InteropServices.Architecture]::X64) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_09429947681e4567' -Arguments @{ osArchitecture = "$([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture)" }) -ErrorAction Continue
    exit 1
}

# --- REGION: Locate cloud-init templates
# See https://yuruna.link/42e220c4-0004
$repoRoot         = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $GuestScriptRoot)))
$hostVMConfigDir  = Join-Path $repoRoot 'framework/host/vmconfig'
$baseUserData     = Join-Path $hostVMConfigDir 'ubuntu.server.base.user-data'
$overlayUserData  = Join-Path $hostVMConfigDir 'ubuntu.server.hyperv.overlay.yml'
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
$baseImageName = "host.windows.hyper-v.guest.ubuntu.server.$Release"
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

# --- REGION: Remove existing VM
# See https://yuruna.link/42e220c4-0004
# Check the seed templates and base image before removing the working VM.
Remove-HyperVGuestDefinition -VMName $VMName -Confirm:$false

# --- REGION: Create copies and files for VM
$vmDir = Join-Path $downloadDir $VMName
if (!(Test-Path -Path $vmDir)) {
    New-Item -ItemType Directory -Path $vmDir -Force | Out-Null
}
$vhdxFile = Join-Path $vmDir "$VMName.vhdx"
if (Test-Path -Path $vhdxFile) {
    Remove-Item -Path $vhdxFile -Force
}
# --- REGION: Create empty install target
# All hosts use a 64 GB sparse disk for Kubernetes and .NET builds. In
# framework/host/vmconfig/ubuntu.server.base.user-data, "sizing-policy: all" lets
# the root logical volume use the full physical volume.
Write-Verbose "Creating 64GB dynamically expanding VHDX..."
$null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\New-VHD' -Parameter @{ Path = $vhdxFile; SizeBytes = 64GB; Dynamic = $true }
if (-not (Test-Path -LiteralPath $vhdxFile)) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_d95598955978034f' -Arguments @{ vhdxFile = "$vhdxFile" }) -ErrorAction Continue
    exit 1
}

# --- REGION: Stage the cloud-init seed directory
# The seed carries the autoinstall password hash and the harness key. It is
# staged in a private workspace beside the disk (owner, SYSTEM and
# Administrators only), published as an image only the new VM may read, and
# removed on every exit by the finally below.
Import-Module (Join-Path $GuestScriptRoot '../../modules/Yuruna.SeedMedia.psm1') -Force
# A plaintext source an older builder left in the temp folder goes first.
Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter "seed_${VMName}_*" -ErrorAction SilentlyContinue |
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
$seedWorkspace = $null
try {
    $seedWorkspace = New-SeedMediaWorkspace -ParentPath $vmDir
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
    if ($PSBoundParameters.ContainsKey('CachingProxyUrl')) {
        # URL forwarded by the test runner. Skip discovery so this script
        # and the runner agree on one cache URL. On Hyper-V the race is
        # narrower than UTM (MAC-scoped neighbor lookup, not subnet scan),
        # but one source of truth still simplifies debugging.
        if ($CachingProxyUrl) {
            Write-Verbose "  caching proxy URL forwarded by caller: $CachingProxyUrl -- skipping local discovery."
        } else {
            Write-Verbose "  No proxy forwarded by caller -- guest will download directly."
        }
    } else {
    $CachingProxyUrl = ""
    $cacheVMName = Get-CacheVMName
    $cacheVM = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Get-VM' -Parameter @{ Name = $cacheVMName } -Optional
    if (-not $cacheVM) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_ebeb445282eb5c15')
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_d3a388ccdbaaa347')
    } elseif ($cacheVM.State -ne 'Running') {
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_e715d99e397197d5' -Arguments @{ state = "$($cacheVM.State)" })
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_e0834681caaac111')
    } else {
        # KVP+ARP discovery + :3128 probe live in Yuruna.Host.psm1
        # (Get-WorkingCachingProxyUrl). One module means this consumer, the
        # producer, and Start-CacheVM.ps1's summary all see the same
        # answer (avoids the regression class where a KVP-only summary
        # reports "discovery failed" while the ARP path already found it).
        $CachingProxyUrl = Get-WorkingCachingProxyUrl -VMName $cacheVMName
        if ($CachingProxyUrl) {
            Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_21498b86b803ec5f' -Arguments @{ cachingProxyServiceUrl = "$CachingProxyUrl" })
        } else {
            $cacheIps = Get-CacheVMCandidateIP -VM $cacheVM
            $ipList = if ($cacheIps) { $cacheIps -join ', ' } else { '(none discovered)' }
            # $Host.UI.WriteLine keeps Write-Host-style color without the
            # PSScriptAnalyzer complaint.
            $detail = @"

========
ERROR: $cacheVMName VM is running but port 3128 is not reachable.
========
  Discovered IPs: $ipList

Aborting so this guest install doesn't silently fall back to direct
CDN access and hit the 429 rate limiter.

Accessing the cache VM for debugging:
  * Console:  vmconnect localhost $cacheVMName
              login:    caching-proxy-service-admin
              password: read the 'password:' field from
                data/runtime/yuruna-caching-proxy-service.yml
  * SSH:      ssh caching-proxy-service-admin@<ip>

Rebuild the cache VM:
  framework\host\windows.hyper-v\guest.caching-proxy-service\New-GuestVM.ps1

To intentionally skip the cache:
  Hyper-V\Stop-VM -Name $cacheVMName   (guest will then WARN and download direct).
========
"@
            $Host.UI.WriteLine([ConsoleColor]::Red, $Host.UI.RawUI.BackgroundColor, $detail)
            exit 1
        }
    }
    }

    # --- REGION: Build the autoinstall apt block
    # See https://yuruna.link/429f3d06-000a
    # Use the shared apt builder to keep mirror selection and retry budgets identical.
    switch ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture) {
        'X64'   { $primaryUri = 'http://archive.ubuntu.com/ubuntu' }
        'Arm64' { $primaryUri = 'http://ports.ubuntu.com/ubuntu-ports' }
        default {
            Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_1f5a3a41f93d6b9f' -Arguments @{ osArchitecture = "$([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture)" }) -ErrorAction Continue
            exit 1
        }
    }
    Import-Module (Join-Path $RepoRoot 'framework/automation/Yuruna.GuestSeed.psm1') -Force
    $AptProxyBlock = New-AptProxyBlock -PrimaryUri $primaryUri -CachingProxyUrl $CachingProxyUrl

    # --- REGION: Select the guest network
    # See https://yuruna.link/42e220c4-0004
    # Select the switch before resolving the host address reachable through it.
    $switchName = Resolve-HyperVGuestSwitch

    # --- REGION: Yuruna host coordinates
    # See https://yuruna.link/4220a755-001b
    # Bake the host-service address reachable through the selected guest network.
    $YurunaHostIP = Get-GuestReachableHostIP -SwitchName $switchName
    if (-not $YurunaHostIP) { $YurunaHostIP = '' }
    Import-Module (Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $GuestScriptRoot)))) 'framework/runner/modules/Test.Config.psm1') -Global -Force
    $_statusSeed = Get-YurunaHostServiceSeed -RepoRoot (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $GuestScriptRoot))))
    $YurunaHostPort = $_statusSeed.Port

    # --- REGION: Fetch the proxy CA cert
    # Embedded in the seed as base64.
    # See https://yuruna.link/4220a755-0015
    # An empty $CACertBase64 is NOT a harmless no-op (curl rc=60 SSL-bump gate).
    $CACertBase64 = ""
    if ($CachingProxyUrl) {
        Import-Module -Name (Join-Path $GuestScriptRoot '../../../runner/modules/Test.CachingProxy.psm1') -Force -DisableNameChecking
        $uri = [System.Uri]$CachingProxyUrl
        $cacheHost = Format-IPUrlHost $uri.IdnHost
        $ca = Get-CachingProxyServiceCACertBase64 -CacheCAUrl "http://$cacheHost/yuruna-squid-ca.crt" -CacheHost $uri.IdnHost
        $CACertBase64 = $ca.CaCertBase64
        if ($ca.Exhausted) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_f2bb24df290cd0c1')
        }
        if ($ca.Refused) {
            # A guest seeded with another root would meet a proxy that bumps with
            # this one; the refusal is reported as source_integrity, not built around.
            Write-Error (Format-YurunaOperatorMessage -Key 'host.proxy_ca_refused_build' -Arguments @{ vmName = "$VMName"; cacheHost = "$($uri.IdnHost)"; reason = "$($ca.Reason)" }) -ErrorAction Continue
            exit (Get-YurunaSourceIntegrityExitCode)
        }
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
    $SeedIso = Join-Path $vmDir "seed.iso"
    Write-Verbose "Generating seed.iso with autoinstall configuration..."
    New-IsoImage -SourceDir $SeedDir -OutputFile $seedWorkspace.Image -VolumeID "cidata"
    Publish-SeedMediaImage -Workspace $seedWorkspace -Path $SeedIso -Confirm:$false

    # --- REGION: Create and configure the Hyper-V VM
    # See https://yuruna.link/42fa6f45-0016
    try { $vmMemoryBytes = ConvertTo-MemoryStartupBytes $MemoryStartupBytes } catch { Write-Error $_.Exception.Message -ErrorAction Continue; exit 1 }
    if ($vmMemoryBytes -le 0) { $vmMemoryBytes = 12288MB }
    Write-Verbose "VM memory: $([math]::Round($vmMemoryBytes / 1GB, 2)) GB ($vmMemoryBytes bytes)."
    Write-Verbose "Creating new VM '$VMName' on switch '$switchName'..."
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\New-VM' -Parameter @{ Name = $VMName; Generation = 2; MemoryStartupBytes = $vmMemoryBytes; SwitchName = $switchName; VHDPath = $vhdxFile }

    # --- REGION: https://yuruna.link/4220a755-000a
    # Key the MAC by durable guest identity so rebuilds and VM renames keep the DHCP lease.
    # For a new managed snapshot name, use that name. The initial VM keeps the hostname address.
    $macAddressName = if ($MacAddressKey) { $MacAddressKey } else { $GuestHostname }
    $YurunaGuestMac = Get-YurunaGuestMacAddress -VMName $macAddressName
    # Hyper-V takes bare hex, no separators.
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Set-VMNetworkAdapter' -Parameter @{ VMName = $VMName; StaticMacAddress = ($YurunaGuestMac -replace ':','') }
    Write-Verbose "Deterministic guest MAC for '$macAddressName': $YurunaGuestMac"

    if (-not (Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Get-VM' -Parameter @{ Name = $VMName } -Optional)) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_b99bf50072be5d3d' -Arguments @{ vmName = "$VMName" }) -ErrorAction Continue
        exit 1
    }
    # Static (min=max=startup, dynamic disabled) so a hung swap/paging never
    # distorts a cycle -- see https://yuruna.link/429f3d06-001b.
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Set-VM' -Parameter @{ Name = $VMName; MemoryStartupBytes = $vmMemoryBytes; MemoryMinimumBytes = $vmMemoryBytes; MemoryMaximumBytes = $vmMemoryBytes; AutomaticCheckpointsEnabled = $false }
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Set-VMMemory' -Parameter @{ VMName = $VMName; DynamicMemoryEnabled = $false }
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Set-VMFirmware' -Parameter @{ VMName = $VMName; EnableSecureBoot = 'Off' }
    # --- REGION: Serial console pipe
    # See https://yuruna.link/42dc5bb9-0004
    # COM1 to a named pipe the host reads during the cycle: the one guest-side
    # record that survives a guest whose VMBus devices stop answering. Harmless
    # when the guest never opens the port.
    # Optional: a refusal is reported Verbose and the build continues.
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Set-VMComPort' -Parameter @{ VMName = $VMName; Number = 1; Path = "\\.\pipe\yuruna-serial-$VMName" } -Optional

    # --- REGION: https://yuruna.link/42dc5bb9-0005
    # No-op on AMD64. Disabling Heartbeat helped affected ARM64 boots pass early
    # stalls and soft lockups. The observed VMBus stack does not isolate Heartbeat
    # as the cause. Set this before the first guest boot.
    $null = Disable-HyperVHeartbeatForLinuxGuest -VMName $VMName -Confirm:$false

    # --- REGION: https://yuruna.link/42e220c4-0004
    # Ubuntu 26.04 needs MAC spoofing to avoid installer stalls from early link-change events.
    if ($Release -eq '26') {
        $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Set-VMNetworkAdapter' -Parameter @{ VMName = $VMName; MacAddressSpoofing = 'On' }
    }

    # --- REGION: https://yuruna.link/429f3d06-0093
    # Prune stale per-VM ACEs accumulated on this SHARED base image before
    # Hyper-V appends this VM's ACE on attach; the DACL otherwise grows unbounded
    # across runs and the attach fails with 0x8007053C.
    $prunedAce = Remove-OrphanedVMFileAccess -Path $baseImageFile
    if ($prunedAce -gt 0) { Write-Verbose "Pruned $prunedAce stale per-VM ACE(s) from base image before attach." }
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Add-VMDvdDrive' -Parameter @{ VMName = $VMName; Path = $baseImageFile }
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Add-VMDvdDrive' -Parameter @{ VMName = $VMName; Path = $SeedIso }
    Grant-SeedMediaVMRead -Path $SeedIso -VMID (Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Get-VM' -Parameter @{ Name = $VMName }).Id -Confirm:$false

    # The DVD drive is named by the image it holds; the call finds the drive.
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Set-VMFirmware' -Parameter @{ VMName = $VMName; FirstBootDevice = $baseImageFile }

    # --- REGION: https://yuruna.link/42fa6f45-0015
    $vmCores = [math]::Max(4, [math]::Floor($hostCores / 2))
    # Cascaded variables.cores overrules the default calculation; clamp to the
    # host's physical cores so an over-ask can't fail Set-VMProcessor.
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
    # Ubuntu 26 provisions with one ARM64 vCPU; Ubuntu 24 retains the two-vCPU cap.
    # See https://yuruna.link/42dc5bb9-0006.
    if ($Release -eq '26') {
        $vmCores = Limit-HyperVLinuxGuestCoreCount -RequestedCores $vmCores -MaximumCores 1
    } else {
        $vmCores = Limit-HyperVLinuxGuestCoreCount -RequestedCores $vmCores
    }
    # Virtualization extensions only on request (validated before the base image
    # is sought): the flag is unsupported on ARM64 hosts and unnecessary for
    # guests that run no hypervisor of their own.
    $vmProcessorArgs = @{ VMName = $VMName; Count = $vmCores }
    if ($exposeVirt) { $vmProcessorArgs.ExposeVirtualizationExtensions = $true }
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Set-VMProcessor' -Parameter $vmProcessorArgs

    # WARNING: The test harness OCR is calibrated for 1920x1080.
    # Changing this resolution may break automated screen-text detection
    # in waitForText sequence steps.
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Set-VMVideo' -Parameter @{ VMName = $VMName; HorizontalResolution = 1920; VerticalResolution = 1080; ResolutionType = 'Single' }

} finally {
    # --- REGION: Clean up temporary files
    Remove-SeedMediaWorkspace -Workspace $seedWorkspace -Confirm:$false
}

# --- REGION: Guidance
Write-Verbose "VM '$VMName' created and configured."
Write-Verbose "Start the VM from Hyper-V Manager to begin Ubuntu Server installation."
Write-Verbose "Boot sequence:"
Write-Verbose "  1. Ubuntu Server autoinstalls via subiquity (~5-10 min)"
Write-Verbose "  2. First boot: text-mode login prompt."
Write-Verbose "Default credentials - username: $Username, password: <vault-managed> (must be changed on first login). Vault: vault/current/vault.yml"
Write-Verbose "After installation completes, remove the DVD drives:"
Write-Verbose "  Get-VMDvdDrive -VMName '$VMName' | Remove-VMDvdDrive"

# --- REGION: Completion
# Clear a successful native probe's stale exit code before returning to the wrapper.
exit 0
