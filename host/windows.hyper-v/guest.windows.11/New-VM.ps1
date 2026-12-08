<#PSScriptInfo
.VERSION 2026.12.07
.GUID 427027e4-02aa-49bd-8f50-95db47263320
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

param(
    [string]$VMName = "windows11-01",
    # Nested virtualization is opt-in and requires an AMD64 Hyper-V host.
    # See https://yuruna.link/42e220c4-0004
    [string]$ExposeVirtualizationExtensions = ''
)

Import-Module (Join-Path $PSScriptRoot '../../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
$ErrorActionPreference = 'Stop'

# --- REGION: Log level from environment
# See https://yuruna.link/42e220c4-0003
# Reuse the caller's log module; a forced reload discards its state.
$_logLevelMod = Join-Path $PSScriptRoot '../../../test/modules/Test.LogLevel.psm1'
if (-not (Get-Command Use-LogLevelFromEnv -ErrorAction SilentlyContinue) -and (Test-Path $_logLevelMod)) {
    Import-Module $_logLevelMod -Global
}
if (Get-Command Use-LogLevelFromEnv -ErrorAction SilentlyContinue) { Use-LogLevelFromEnv }

if ($VMName -notmatch '^[a-zA-Z0-9._-]+$') {
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_e147c2f7708fdd27' -Arguments @{ vMName = "$VMName" })
    exit 1
}

$ProgressPreference = 'SilentlyContinue'

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$commonModulePath = Join-Path -Path (Split-Path -Parent $ScriptDir) -ChildPath "modules/Yuruna.Host.psm1"
Import-Module -Name $commonModulePath -Force

# --- REGION: Environment checks
$hostCores = (Get-CimInstance -ClassName Win32_Processor | Measure-Object -Property NumberOfCores -Sum).Sum
if ($hostCores -lt 4) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_b35de16dca777b44' -Arguments @{ hostCores = "$hostCores" }) -ErrorAction Continue
    exit 1
}

# Get-YurunaGitHubSource: the token that opens a private frameworkUrl/projectUrl.
# The Linux guests get it from New-CloudInitUserData; Windows has no cloud-init,
# so this seed resolves it directly.
$repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
Import-Module (Join-Path $repoRoot 'automation/Yuruna.GitHubSource.psm1') -Force -DisableNameChecking

if (-not ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole] "Administrator")) {
    Write-Verbose "This script requires elevation (Run as Administrator)."
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_73905e18abf967cb')
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_d9fd336c78bc7623')
    exit 1
}

# Assert-HyperVEnabled calls dism.exe directly instead of
# Get-WindowsOptionalFeature -- avoids the "Class not registered" COM
# failure on first post-install runs on fresh Windows 11.
if (-not (Assert-HyperVEnabled)) {
    Write-Output "Instructions: https://learn.microsoft.com/en-us/virtualization/hyper-v-on-windows/quick-start/enable-hyper-v"
    exit 1
}

$downloadDir = (Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Get-VMHost').VirtualHardDiskPath
if (!(Test-Path -Path $downloadDir)) {
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_84177e952e2487af' -Arguments @{ downloadDir = "$downloadDir" })
    exit 1
}

# See https://yuruna.link/42e220c4-0004
$exposeVirt = $false
if ($ExposeVirtualizationExtensions) {
    if (-not [bool]::TryParse($ExposeVirtualizationExtensions, [ref]$exposeVirt)) {
        Write-Error (Format-YurunaOperatorMessage -Key 'exceptions.host_6ac6dfe19b3c2194' -Arguments @{ exposeVirtualizationExtensions = "$ExposeVirtualizationExtensions" }) -ErrorAction Continue
        exit 1
    }
}
if ($exposeVirt -and [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne [System.Runtime.InteropServices.Architecture]::X64) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_09429947681e4567' -Arguments @{ oSArchitecture = "$([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture)" }) -ErrorAction Continue
    exit 1
}

# --- REGION: Seek the base image
# See https://yuruna.link/42e220c4-0003
# Fetch missing media once; fail if manual-download requirements remain unmet.
$baseImageName = "host.windows.hyper-v.guest.windows.11"
$baseImageFile = Join-Path $downloadDir "$baseImageName.iso"
Import-Module -Name (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'modules/Yuruna.Image.psm1') -Force
if (-not (Assert-YurunaBaseImage -BaseImageFile $baseImageFile -GuestFolder $PSScriptRoot -ManualHint 'Run Get-Image.ps1 manually and follow its instructions.')) { exit 1 }

Write-Verbose "Creating VM '$VMName' using image: $baseImageFile"
# --- REGION: Base image provenance
# Emit the source URL from a healthy sidecar; warn when provenance is incomplete.
Import-Module (Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))) 'test/modules/Test.Provenance.psm1') -Force
Write-BaseImageProvenance -BaseImagePath $baseImageFile

# --- REGION: Remove existing VM
# See https://yuruna.link/42e220c4-0004
# Runs AFTER the base image is confirmed so a failed image fetch never
# destroys a working VM.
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
Write-Verbose "Creating 512GB dynamically expanding VHDX..."
$null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\New-VHD' -Parameter @{ Path = $vhdxFile; SizeBytes = 512GB; Dynamic = $true }

# --- REGION: Render the autounattend.xml + build a CD with it
# Autounattend seed ISO: Windows Setup scans all drives for autounattend.xml.
# The bootstrap carries the repository token and the guest-channel key, the
# answer file the default password. They are staged in a private workspace
# beside the disk (owner, SYSTEM and Administrators only), published as an
# image only the new VM may read, and removed on every exit (finally below).
Import-Module (Join-Path $PSScriptRoot '../../../automation/Yuruna.Common.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../modules/Yuruna.SeedMedia.psm1') -Force
# A plaintext source an older builder left in the temp folder goes first.
Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter "seed_${VMName}_*" -ErrorAction SilentlyContinue |
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
$seedWorkspace = $null
try {
    $seedWorkspace = New-SeedMediaWorkspace -ParentPath $vmDir
    $SeedDir = $seedWorkspace.Source

    $VmConfigDir = Join-Path $ScriptDir "vmconfig"
    $AnswerFileTemplate = Join-Path $VmConfigDir "autounattend.xml"
    if (-not (Test-Path $AnswerFileTemplate)) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_659701d157b56883' -Arguments @{ answerFileTemplate = "$AnswerFileTemplate" }) -ErrorAction Continue
        exit 1
    }

    # --- REGION: Select the guest network
    # See https://yuruna.link/42e220c4-0004
    # Select the switch before resolving the host address reachable through it.
    $switchName = Resolve-HyperVGuestSwitch

    # --- REGION: https://yuruna.link/4220a755-002d
    # Seed durable host identity; treat the status address as a hint that may expire during Setup.
    $YurunaHostIp = Get-GuestReachableHostIp -SwitchName $switchName
    if (-not $YurunaHostIp) { $YurunaHostIp = '' }
    Import-Module (Join-Path $repoRoot 'test/modules/Test.Config.psm1') -Global -Force
    Import-Module (Join-Path $PSScriptRoot '../../../automation/Yuruna.Common.psm1') -Force -DisableNameChecking
    $_statusSeed = Get-YurunaStatusServiceSeed -RepoRoot $repoRoot
    $YurunaHostPort = $_statusSeed.Port
    $YurunaHostId = ''
    if ($env:YURUNA_RUNTIME_DIR) {
        $uuidPath = Join-Path $env:YURUNA_RUNTIME_DIR 'host.uuid'
        if (Test-Path -LiteralPath $uuidPath -PathType Leaf) {
            $YurunaHostId = ([string](Get-Content -LiteralPath $uuidPath -Raw -ErrorAction SilentlyContinue)).Trim()
        }
    }
    $YurunaCacheIp = "$($env:YURUNA_CACHING_PROXY_SERVICE_IP)".Trim()

    # The first-logon bootstrap: coordinates, resolver, refresh schedule, then git
    # credentials. Shared with the UTM and KVM Windows guests -- the script it
    # builds is byte-identical given the same inputs, and only the resolution of
    # those inputs above is per-platform.
    Import-Module (Join-Path $repoRoot 'automation/Yuruna.GuestSeed.psm1') -Force -DisableNameChecking
    $ghSource = Get-YurunaGitHubSource -RepoRoot $repoRoot
    $guestBootstrap = New-WindowsGuestBootstrap -RepoRoot $repoRoot `
        -StatusServiceIp $YurunaHostIp -StatusServicePort $YurunaHostPort `
        -HostId $YurunaHostId -CachingProxyIp $YurunaCacheIp -GhToken $ghSource.Token `
        -FrameworkUrl $ghSource.FrameworkUrl -ProjectUrl $ghSource.ProjectUrl

    foreach ($seedFile in $guestBootstrap.Files.Keys) {
        [IO.File]::WriteAllText((Join-Path $SeedDir $seedFile), $guestBootstrap.Files[$seedFile], [Text.UTF8Encoding]::new($true))
    }

    # Windows Setup applies only the answer-file components whose architecture
    # matches the image, and Get-Image fetches ARM64 media on an ARM64 host, so
    # an amd64-only answer file would leave Setup waiting on its first page.
    $answerArch = if ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq [System.Runtime.InteropServices.Architecture]::Arm64) { 'arm64' } else { 'amd64' }
    $AnswerFile = (Get-Content -Raw $AnswerFileTemplate) `
        -replace 'COMPUTERNAME_PLACEHOLDER', (Resolve-YurunaWindowsComputerName -Name $VMName) `
        -replace 'GUEST_BOOTSTRAP_B64_PLACEHOLDER', $guestBootstrap.EncodedCommand `
        -replace 'processorArchitecture="amd64"', "processorArchitecture=`"$answerArch`""
    Set-Content -Path "$SeedDir/autounattend.xml" -Value $AnswerFile -NoNewline

    $SeedIso = Join-Path $vmDir "seed.iso"
    Write-Verbose "Generating seed.iso with autounattend configuration..."
    # OEMDRV volume label causes Windows Setup to automatically pick up autounattend.xml
    CreateIso -SourceDir $SeedDir -OutputFile $seedWorkspace.Image -VolumeId "OEMDRV"
    Publish-SeedMediaImage -Workspace $seedWorkspace -Path $SeedIso -Confirm:$false

    # --- REGION: Create and configure the Hyper-V VM
    Write-Verbose "Creating new VM '$VMName' on switch '$switchName'..."
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\New-VM' -Parameter @{ Name = $VMName; Generation = 2; MemoryStartupBytes = 12288MB; SwitchName = $switchName; VHDPath = $vhdxFile }

    # --- REGION: https://yuruna.link/4220a755-000a
    # Key the MAC by VM name so a rebuild presents the same address and keeps its DHCP lease.
    $YurunaGuestMac = Get-YurunaGuestMacAddress -VMName $VMName
    # Hyper-V takes bare hex, no separators.
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Set-VMNetworkAdapter' -Parameter @{ VMName = $VMName; StaticMacAddress = ($YurunaGuestMac -replace ':','') }
    Write-Verbose "Deterministic guest MAC for '$VMName': $YurunaGuestMac"

    # Static (min=max=startup, dynamic disabled) so a hung swap/paging never
    # distorts a cycle -- see https://yuruna.link/429f3d06-001b.
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Set-VM' -Parameter @{ Name = $VMName; MemoryStartupBytes = 12288MB; MemoryMinimumBytes = 12288MB; MemoryMaximumBytes = 12288MB; AutomaticCheckpointsEnabled = $false }
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Set-VMMemory' -Parameter @{ VMName = $VMName; DynamicMemoryEnabled = $false }

    # Enable Secure Boot with Microsoft Windows certificate (required for Windows 11)
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Set-VMFirmware' -Parameter @{ VMName = $VMName; SecureBootTemplate = 'MicrosoftWindows' }

    # Add virtual TPM (required for Windows 11)
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Set-VMKeyProtector' -Parameter @{ VMName = $VMName; NewLocalKeyProtector = $true }
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Enable-VMTPM' -Parameter @{ VMName = $VMName }

    # Prune stale per-VM ACEs accumulated on this SHARED base image before
    # Hyper-V appends this VM's ACE on attach. Without it the file's DACL grows
    # unbounded across runs (Hyper-V never revokes on Remove-VM) and eventually
    # hits the ~64 KB ACL limit, failing the attach with 0x8007053C ("does not
    # have permission to open attachment"). See https://yuruna.link/429f3d06-0093
    $prunedAce = Remove-OrphanedVMFileAccess -Path $baseImageFile
    if ($prunedAce -gt 0) { Write-Verbose "Pruned $prunedAce stale per-VM ACE(s) from base image before attach." }
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Add-VMDvdDrive' -Parameter @{ VMName = $VMName; Path = $baseImageFile }
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Add-VMDvdDrive' -Parameter @{ VMName = $VMName; Path = $SeedIso }
    Grant-SeedMediaVmRead -Path $SeedIso -VMId (Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Get-VM' -Parameter @{ Name = $VMName }).Id -Confirm:$false

    # The DVD drive is named by the image it holds; the call finds the drive.
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Set-VMFirmware' -Parameter @{ VMName = $VMName; FirstBootDevice = $baseImageFile }

    # --- REGION: https://yuruna.link/42fa6f45-0015
    $vmCores = [math]::Max(4, [math]::Floor($hostCores / 2))
    Write-Verbose "Host cores: $hostCores -- assigning $vmCores virtual processors to VM."
    # Virtualization extensions only on request (validated in the environment
    # checks above): the flag is unsupported on ARM64 hosts and unnecessary for
    # guests that run no hypervisor of their own.
    $vmProcessorArgs = @{ VMName = $VMName; Count = $vmCores }
    if ($exposeVirt) { $vmProcessorArgs.ExposeVirtualizationExtensions = $true }
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Set-VMProcessor' -Parameter $vmProcessorArgs

    # Enable Guest Service Interface for file copy (Hyper-V Integration Services)
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Enable-VMIntegrationService' -Parameter @{ VMName = $VMName; Name = 'Guest Service Interface' }

    # WARNING: The test harness OCR is calibrated for 1920x1080.
    # Changing this resolution may break automated screen-text detection
    # in waitForText sequence steps.
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Set-VMVideo' -Parameter @{ VMName = $VMName; HorizontalResolution = 1920; VerticalResolution = 1080; ResolutionType = 'Single' }

    # Disable Enhanced Session so VMConnect uses basic mode (no resolution dialog)
    # Note: EnhancedSessionTransportType only accepts VMBus or HvSocket; disable at host level instead.
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Set-VMHost' -Parameter @{ EnableEnhancedSessionMode = $false }

} finally {
    # --- REGION: Clean up temporary files
    Remove-SeedMediaWorkspace -Workspace $seedWorkspace -Confirm:$false
}

# --- REGION: Start Windows installer
# Load the keyboard transport before powering on: console initialization can
# outlast the DVD loader's brief keypress prompt.
Import-Module (Join-Path $repoRoot 'test/modules/Test.Transport.psm1') -DisableNameChecking
Import-Module (Join-Path $repoRoot 'host/modules/Yuruna.WindowsInstaller.psm1') -DisableNameChecking
Start-YurunaWindowsInstaller -VMName $VMName -StartVM {
    $null = Invoke-HyperVGuestBuildCmdlet -VMName $VMName -Command 'Hyper-V\Start-VM' -Parameter @{ Name = $VMName }
} -SendBootKey {
    Test.Transport\Send-KeyHyperV -VMName $VMName -KeyName Space
} -Confirm:$false

# --- REGION: Guidance
Write-Verbose "VM '$VMName' created and started; the initial DVD boot key was sent automatically."
Write-Verbose "The Windows installer runs unattended via autounattend.xml."
Write-Verbose "To view the installation: vmconnect.exe localhost '$VMName'"
Write-Verbose "Default credentials - username: ywuser1, password: password (must be changed on first login)"
