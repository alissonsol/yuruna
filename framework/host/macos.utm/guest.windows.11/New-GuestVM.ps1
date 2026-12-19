<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4224d5e4-9d07-4231-afd5-1a7a005a431d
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
    # Shared = UTM NAT (default). Use Bridged when the Mac host runs a VPN.
    [ValidateSet("Shared", "Bridged")]
    [string]$NetworkMode = "Shared",
    # Physical interface to bridge to (e.g. en0, en1). Auto-detected when empty.
    [string]$BridgeInterface = ""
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
if (Get-Command Use-LogLevelFromEnv -ErrorAction SilentlyContinue) { Use-LogLevelFromEnv }

# --- REGION: Validate the VM name
if ($VMName -notmatch '^[a-zA-Z0-9._-]+$') {
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_e147c2f7708fdd27' -Arguments @{ vmName = "$VMName" })
    exit 1
}

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

$GuestDir = "$HOME/.yuruna/guest.nosync"
New-Item -ItemType Directory -Force -Path $GuestDir | Out-Null
$UtmDir = "$GuestDir/$VMName.utm"
$DataDir = "$UtmDir/Data"
$downloadDir = "$HOME/.yuruna/image/windows.env"

# --- REGION: Environment checks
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
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_5a985d0dcd1b4057') -ErrorAction Continue
    exit 1
}
if ($chipName -notmatch 'Apple M\d') {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_6428deaf8329b8f4' -Arguments @{ chipName = "$chipName" }) -ErrorAction Continue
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

# --- REGION: Select the guest network
# See https://yuruna.link/42e220c4-0004
# Resolve a bridged interface before replacing the VM.
Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'modules/Yuruna.Host.psm1') -Force
if ($NetworkMode -eq "Bridged") {
    if (-not $BridgeInterface) {
        $BridgeInterface = Get-MacDefaultRouteInterface
        if (-not $BridgeInterface) {
            Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_84b2ff2c0bf73bc0') -ErrorAction Continue
            Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_a57c3a4beb072a46') -ErrorAction Continue
            exit 1
        }
    }
    Write-Verbose "Network mode: Bridged (interface: $BridgeInterface)"
} else {
    Write-Verbose "Network mode: Shared (NAT)"
}
Write-Output ""

# --- REGION: Locate Windows answer file
# See https://yuruna.link/42e220c4-0004
$AnswerFileTemplate = Join-Path $PSScriptRoot 'vmconfig/autounattend.xml'
if (-not (Test-Path -LiteralPath $AnswerFileTemplate)) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_659701d157b56883' -Arguments @{ answerFileTemplate = "$AnswerFileTemplate" }) -ErrorAction Continue
    exit 1
}

# --- REGION: Seek the base image
# See https://yuruna.link/42e220c4-0003
# Fetch missing media once; fail if manual-download requirements remain unmet.
$baseImageName = "host.macos.utm.guest.windows.11"
$baseImageFile = Join-Path $downloadDir "$baseImageName.iso"
Import-Module -Name (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'modules/Yuruna.Image.psm1') -Force
if (-not (Assert-YurunaBaseImage -BaseImageFile $baseImageFile -GuestFolder $PSScriptRoot -ManualHint 'Run Initialize-GuestImage.ps1 manually and follow its instructions.')) { exit 1 }

Write-Verbose "Creating VM '$VMName' using image: $baseImageFile"
# --- REGION: Base image provenance
# Emit the source URL from a healthy sidecar; warn when provenance is incomplete.
Import-Module (Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))) 'framework/runner/modules/Test.Provenance.psm1') -Force
Write-BaseImageProvenance -BaseImagePath $baseImageFile

# --- REGION: Check UTM Guest Tools ISO exists
# Needed after installation, not during.
$spiceImageName = "host.macos.utm.guest.windows.11.spice.iso"
$spiceImageFile = Join-Path $downloadDir $spiceImageName
if (-not (Test-Path $spiceImageFile)) {
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_944823b27b1c41f6' -Arguments @{ spiceImageFile = "$spiceImageFile" })
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_c3ff4ddd33f28602')
}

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
$DiskImage = "$DataDir/disk.qcow2"
Write-Verbose "Creating 512GB disk image (qcow2 format for QEMU backend)..."
& qemu-img create -f qcow2 "$DiskImage" 512G 2>&1 | ForEach-Object { Write-Verbose $_ }
if ($LASTEXITCODE -ne 0) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_15c7a852ad128a63') -ErrorAction Continue
    exit 1
}

# --- REGION: Stage the Windows seed directory
# The bootstrap carries the repository token and the guest-channel key, the
# answer file the default password. They are staged in a private (0700)
# workspace inside the bundle and published as an owner-only image, and the
# finally below removes the workspace on every exit, a failed build included.
Import-Module (Join-Path $PSScriptRoot '../../modules/Yuruna.SeedMedia.psm1') -Force
# A plaintext source an older builder left in the image directory goes first.
Remove-Item -LiteralPath (Join-Path $downloadDir "seed_temp/$VMName") -Recurse -Force -ErrorAction SilentlyContinue
$seedWorkspace = $null
try {
    $seedWorkspace = New-SeedMediaWorkspace -ParentPath $DataDir
    $SeedDir = $seedWorkspace.Source

    # --- REGION: Yuruna host coordinates
    # See https://yuruna.link/4220a755-002d
    # Shared NAT has a stable host gateway; bridged host addresses may need resolver repair.
    $_utmRepoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))
    Import-Module (Join-Path (Split-Path -Parent $ScriptDir) 'modules/Yuruna.Host.psm1') -Force
    Import-Module (Join-Path $_utmRepoRoot 'framework/automation/Yuruna.GitHubSource.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $_utmRepoRoot 'framework/automation/Yuruna.GuestSeed.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $_utmRepoRoot 'framework/runner/modules/Test.Config.psm1') -Global -Force
    Import-Module (Join-Path $PSScriptRoot '../../../automation/Yuruna.Common.psm1') -Force -DisableNameChecking
    $YurunaHostIP = Get-GuestReachableHostIP -NetworkMode $NetworkMode
    if (-not $YurunaHostIP) { $YurunaHostIP = '' }
    $_statusSeed = Get-YurunaHostServiceSeed -RepoRoot $_utmRepoRoot
    $YurunaHostPort = $_statusSeed.Port

    # --- REGION: Prepare the Windows bootstrap
    # See https://yuruna.link/42e220c4-000c
    # Write the bootstrap and address resolver beside the answer file.
    $ghSource = Get-YurunaGitHubSource -RepoRoot $_utmRepoRoot
    $guestBootstrap = New-WindowsGuestBootstrap -RepoRoot $_utmRepoRoot `
        -HostServiceIP $YurunaHostIP -HostServicePort $YurunaHostPort `
        -GitHubToken $ghSource.Token `
        -FrameworkUrl $ghSource.FrameworkUrl -ProjectUrl $ghSource.ProjectUrl

    foreach ($seedFile in $guestBootstrap.Files.Keys) {
        [IO.File]::WriteAllText((Join-Path $SeedDir $seedFile), $guestBootstrap.Files[$seedFile], [Text.UTF8Encoding]::new($true))
    }

    # --- REGION: Render the Windows answer file
    $AnswerFile = (Get-Content -Raw -LiteralPath $AnswerFileTemplate) `
        -replace 'COMPUTERNAME_PLACEHOLDER', (Resolve-YurunaWindowsComputerName -Name $VMName) `
        -replace 'GUEST_BOOTSTRAP_B64_PLACEHOLDER', $guestBootstrap.EncodedCommand
    Set-Content -Path "$SeedDir/autounattend.xml" -Value $AnswerFile -NoNewline

    # --- REGION: Generate Windows seed ISO
    $SeedIso = "$DataDir/seed.iso"
    Write-Verbose "Generating seed.iso with autounattend configuration..."
    # OEMDRV volume label causes Windows Setup to automatically pick up autounattend.xml
    & hdiutil makehybrid -o "$($seedWorkspace.Image)" -joliet -iso -default-volume-name OEMDRV "$SeedDir" 2>&1 | ForEach-Object { Write-Verbose $_ }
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
    # Key the MAC by VM name so a rebuild presents the same address and keeps its DHCP lease.
    $MacAddress = Get-YurunaGuestMacAddress -VMName $VMName

    # --- REGION: https://yuruna.link/42fa6f45-0015
    $hostCores = [int](& /usr/sbin/sysctl -n hw.physicalcpu)
    if ($hostCores -lt 4) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_b35de16dca777b44' -Arguments @{ hostCores = "$hostCores" }) -ErrorAction Continue
        exit 1
    }
    $vmCores = [math]::Max(4, [math]::Floor($hostCores / 2))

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
        '__VNC_DISPLAY__' = "$(Get-VncDisplayForVM -VMName $VMName)"
        '__CPU_COUNT__' = "$vmCores"
        '__MEMORY_SIZE__' = '12288'
    }
    Write-UtmBundleConfiguration -TemplatePath $TemplatePath -BundlePath $UtmDir -Replacement $plistValues -Confirm:$false

    if ($NetworkMode -eq "Bridged") {
        # Each plutil call needs its own exit-code test: a failed -replace leaves
        # Mode at Shared, and only the -insert result would be seen otherwise, so
        # the VM would come up on the wrong network while the script reports success.
        & plutil -replace "Network.0.Mode" -string "Bridged" "$UtmDir/config.plist"
        if ($LASTEXITCODE -ne 0) {
            Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_b488eb4173bc6e6b') -ErrorAction Continue
            exit 1
        }
        & plutil -insert "Network.0.BridgedInterface" -string $BridgeInterface "$UtmDir/config.plist"
        if ($LASTEXITCODE -ne 0) {
            Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_cd34e65cd33797fc') -ErrorAction Continue
            exit 1
        }
        Write-Verbose "Network patched to Bridged (interface: $BridgeInterface)."
    }
} finally {
    # --- REGION: Clean up temporary files
    Remove-SeedMediaWorkspace -Workspace $seedWorkspace -Confirm:$false
}

# --- REGION: Start Windows installer
# UTM can power on the guest before its startup call returns. Arm a separate
# VNC worker first so the DVD prompt is accepted throughout that call.
Import-Module (Join-Path $_utmRepoRoot 'framework/host/modules/Yuruna.WindowsInstallerVnc.psm1') -DisableNameChecking
Start-YurunaWindowsInstallerVnc -VMName $VMName -RepoRoot $_utmRepoRoot -StartVM {
    param($KeyboardArmed)
    $launchSignal = $KeyboardArmed
    $armKeyboard = { $launchSignal.Set() }.GetNewClosure()
    $startResult = Start-UtmVM -VMName $VMName -Confirm:$false -BeforeLaunch $armKeyboard
    if (-not $startResult.success) { throw $startResult.errorMessage }
}

# --- REGION: Guidance
Write-Verbose ""
Write-Verbose "== VM created and started: $UtmDir =="
Write-Verbose ""
Write-Verbose "Network mode : $NetworkMode$(if ($NetworkMode -eq 'Bridged') { " ($BridgeInterface)" })"
Write-Verbose ""
Write-Verbose "The VM was imported into UTM and started; the DVD boot key was sent automatically."
Write-Verbose "The Windows installer will then run automatically. Default credentials: ywuser1 / password"
Write-Verbose ""
Write-Verbose "After Windows installation completes (~15 min):"
Write-Verbose "  1. Open UTM settings for this VM (VM must be stopped)."
Write-Verbose "  2. Go to Drives and remove the two installer drives ($VMName.iso and seed.iso)."
Write-Verbose "  3. Still in Drives, add a new USB CD drive and import:"
Write-Verbose "     $spiceImageFile"
Write-Verbose "  4. Start the VM. Open File Explorer and run the UTM Guest Tools installer"
Write-Verbose "     from the CD drive. This installs SPICE and the virtio-net-pci network driver."
Write-Verbose "     Network will be available after the installer reboots the VM."
Write-Verbose "  5. After the reboot, stop the VM, remove the spice CD drive in UTM settings,"
Write-Verbose "     and start the VM normally."
Write-Verbose ""
Write-Verbose "If the VM has no network (or Windows reports a VPN blockage), re-run with:"
Write-Verbose "  pwsh ./New-GuestVM.ps1 -VMName $VMName -NetworkMode Bridged"
