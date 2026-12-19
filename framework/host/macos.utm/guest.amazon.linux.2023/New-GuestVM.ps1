<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42f81a2e-d65b-4d01-a8b1-3eb5638207d8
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

# AL2023 resolves its dnf proxy at runtime; see https://yuruna.link/42e220c4-0004.
param(
    [string]$VMName = "amazon-linux01",
    # Greppable test user added on top of ec2-user; force-expired by
    # cloud-init chpasswd default so the rotation flow runs.
    [string]$Username = 'yauser1',
    # An empty hostname follows the VM name for host-side lookup.
    [string]$Hostname = '',
    # An empty key derives the guest MAC address from the hostname.
    [string]$MacAddressKey = ''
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

# --- REGION: Validate the guest hostname
# Use the durable name for DHCP even when the VM slot has a temporary name.
if ($Hostname -and $Hostname -notmatch '^[a-zA-Z0-9.-]+$') {
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_cd82e39650ead9bb' -Arguments @{ hostname = "$Hostname" })
    exit 1
}
$GuestHostname = if ($Hostname) { $Hostname } else { $VMName }

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$GuestDir = "$HOME/.yuruna/guest.nosync"
New-Item -ItemType Directory -Force -Path $GuestDir | Out-Null
$UtmDir = "$GuestDir/$VMName.utm"
$DataDir = "$UtmDir/Data"
$downloadDir = "$HOME/.yuruna/image/amazon.linux.2023"

# --- REGION: Locate cloud-init templates
# See https://yuruna.link/42e220c4-0004
$repoRoot         = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))
$hostVMConfigDir  = Join-Path $repoRoot 'framework/host/vmconfig'
$baseUserData     = Join-Path $hostVMConfigDir 'amazon.linux.2023.base.user-data'
$overlayUserData  = Join-Path $hostVMConfigDir 'amazon.linux.2023.utm.overlay.yml'
$metaDataTemplate = Join-Path $hostVMConfigDir 'amazon.linux.2023.meta-data'
foreach ($f in @($baseUserData, $overlayUserData, $metaDataTemplate)) {
    if (-not (Test-Path -LiteralPath $f)) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_9a1ef2a7551102d0' -Arguments @{ f = "$f" }) -ErrorAction Continue
        exit 1
    }
}

# --- REGION: Seek the base image
# See https://yuruna.link/42e220c4-0003
# Fetch missing media once; fail if manual-download requirements remain unmet.
$baseImageName = "host.macos.utm.guest.amazon.linux.2023"
$baseImageFile = Join-Path $downloadDir "$baseImageName.qcow2"
Import-Module -Name (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'modules/Yuruna.Image.psm1') -Force
if (-not (Assert-YurunaBaseImage -BaseImageFile $baseImageFile -GuestFolder $PSScriptRoot)) { exit 1 }

Write-Verbose "Creating VM '$VMName' using image: $baseImageFile"
# --- REGION: Base image provenance
# Emit the source URL from a healthy sidecar; warn when provenance is incomplete.
Import-Module (Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))) 'framework/runner/modules/Test.Provenance.psm1') -Force
Write-BaseImageProvenance -BaseImagePath $baseImageFile

# --- REGION: Import host modules
Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'modules/Yuruna.Host.psm1') -Force

# --- REGION: Remove existing VM
# See https://yuruna.link/42e220c4-0004
# Check the seed templates and base image before removing the working VM.
if (-not (Remove-UtmTestVM -VMName $VMName -Confirm:$false)) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_7565389d0d010c89' -Arguments @{ utmDir = "$UtmDir" }) -ErrorAction Continue
    exit 1
}
# --- REGION: Create copies and files for VM
New-Item -ItemType Directory -Force -Path $DataDir | Out-Null

# --- REGION: Copy base image -> per-VM disk
# See https://yuruna.link/42e220c4-0004
# Copy qcow2 directly; its sparse allocation keeps the initial host footprint small.
$DiskImage = "$DataDir/disk.qcow2"
Write-Verbose "Copying base qcow2 disk image..."
Copy-Item -Path $baseImageFile -Destination $DiskImage
if (-not (Test-Path $DiskImage)) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_e543f3b62fe834ce' -Arguments @{ diskImage = "$DiskImage" }) -ErrorAction Continue
    exit 1
}

# --- REGION: Grow the per-VM disk to 128 GB
# Resize to 128GB (thin-provisioned inside qcow2; no host disk usage until
# written by the guest).
Write-Verbose "Resizing disk image to 128GB..."
& qemu-img resize -f qcow2 "$DiskImage" 128G 2>&1 | ForEach-Object { Write-Verbose $_ }
if ($LASTEXITCODE -ne 0) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_d077adca37bbf33b') -ErrorAction Continue
    exit 1
}

# --- REGION: Stage the cloud-init seed directory
# The seed carries the guest password in plaintext and the harness key. It is
# staged in a private (0700) workspace inside the bundle and published as an
# owner-only image, and the finally below removes the workspace on every exit,
# a failed build included.
Import-Module (Join-Path $PSScriptRoot '../../modules/Yuruna.SeedMedia.psm1') -Force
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

    # --- REGION: Yuruna host coordinates
    # See https://yuruna.link/4220a755-001b
    # Bake the host-service address reachable through the selected guest network.
    Import-Module (Join-Path (Split-Path -Parent $ScriptDir) "modules/Yuruna.Host.psm1") -Force
    Import-Module (Join-Path $PSScriptRoot '../../../automation/Yuruna.Common.psm1') -Force -DisableNameChecking
    $YurunaHostIP = Get-GuestReachableHostIP
    Import-Module (Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $ScriptDir)))) 'framework/runner/modules/Test.Config.psm1') -Global -Force
    $_statusSeed = Get-YurunaHostServiceSeed -RepoRoot (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $ScriptDir))))
    $YurunaHostPort = $_statusSeed.Port

    # --- REGION: Render user-data / meta-data
    # See https://yuruna.link/4220a755-0003
    # Embed the guest libraries as base64 write_files entries so bootstrap needs no download.
    Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.CloudInitTemplate.psm1') -Force
    $UserData = New-CloudInitUserData `
        -BasePath    $baseUserData `
        -OverlayPath $overlayUserData `
        -RepoRoot    $repoRoot `
        -Replacement @{
            USERNAME_PLACEHOLDER           = $Username
            PLAINTEXT_PASSWORD_PLACEHOLDER = $Password
            SSH_AUTHORIZED_KEY_PLACEHOLDER = $SshAuthorizedKey
            YURUNA_HOST_SERVICE_IP_PLACEHOLDER     = $YurunaHostIP
            YURUNA_HOST_SERVICE_PORT_PLACEHOLDER   = $YurunaHostPort
        } -Confirm:$false

    $MetaData = (Get-Content -Raw -LiteralPath $MetaDataTemplate) `
        -replace 'INSTANCE_ID_PLACEHOLDER', $VMName `
        -replace 'HOSTNAME_PLACEHOLDER', $GuestHostname

    Set-Content -Path "$SeedDir/user-data" -Value $UserData -NoNewline
    Set-Content -Path "$SeedDir/meta-data" -Value $MetaData -NoNewline
    # --- REGION: https://yuruna.link/4220a755-000b
    # Amazon Linux preserves cloud-init fallback networking; pin DHCP identity in user-data.

    # --- REGION: Generate cloud-init seed ISO
    $SeedIso = "$DataDir/seed.iso"
    Write-Verbose "Generating seed.iso with cloud-init configuration..."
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
        '__SEED_IDENTIFIER__' = $SeedID
        '__SEED_IMAGE_NAME__' = 'seed.iso'
        '__VNC_DISPLAY__' = "$VncDisplay"
        '__CPU_COUNT__' = "$vmCores"
        '__MEMORY_SIZE__' = '12288'
    }
    Write-UtmBundleConfiguration -TemplatePath $TemplatePath -BundlePath $UtmDir -Replacement $plistValues -Confirm:$false
} finally {
    # --- REGION: Clean up temporary files
    Remove-SeedMediaWorkspace -Workspace $seedWorkspace -Confirm:$false
}

# --- REGION: Guidance
Write-Verbose ""
Write-Verbose "VM bundle created: $UtmDir"
Write-Verbose "Backend: QEMU (HVF) with -vnc 127.0.0.1:$VncDisplay (port $(5900 + $VncDisplay))"
Write-Verbose "Drive without focus: the harness picks up VNC automatically (Get-VncScreenshot,"
Write-Verbose "Send-TextVnc, Send-KeyVnc). UTM no longer needs to be raised to inject keystrokes."
Write-Verbose "Double-click '$VMName.utm' in ~/.yuruna/guest.nosync/ to import it into UTM."
Write-Verbose "Cloud-init will configure the VM on first boot."
Write-Verbose "Default credentials - username: $Username, password: <vault-managed> (must be changed on first login). Vault: vault/current/vault.yml"
