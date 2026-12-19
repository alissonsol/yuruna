<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4264b221-526c-4487-9f9f-8d58b28b11dd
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
    Creates a libvirt VM that boots Amazon Linux 2023 from the AL2023 KVM
    cloud image and provisions itself via cloud-init NoCloud seed.

.DESCRIPTION
    Same shape as guest.ubuntu.server.24/New-GuestVM.ps1 but uses the AL2023 qcow2
    base image; default user is ec2-user (matches AL2023 conventions).
#>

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
Import-Module (Join-Path $PSScriptRoot '../../../automation/Yuruna.Common.psm1') -DisableNameChecking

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
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_8be0c49190d15cd0' -Arguments @{ vmName = "$VMName" }) -ErrorAction Continue
    exit 1
}

# --- REGION: Validate the guest hostname
# Use the durable name for DHCP even when the VM slot has a temporary name.
if ($Hostname -and $Hostname -notmatch '^[a-zA-Z0-9.-]+$') {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_3127c22c5596f553' -Arguments @{ hostname = "$Hostname" }) -ErrorAction Continue
    exit 1
}
$GuestHostname = if ($Hostname) { $Hostname } else { $VMName }

# --- REGION: Platform guard
if (-not $IsLinux) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_0deceeff2eb90b38') -ErrorAction Continue
    exit 1
}

$ErrorActionPreference = 'Stop'
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# --- REGION: Host architecture
$arch = (& uname -m).Trim()

# --- REGION: Locate cloud-init templates
# See https://yuruna.link/42e220c4-0004
$repoRoot         = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))
$hostVMConfigDir  = Join-Path $repoRoot 'framework/host/vmconfig'
$baseUserData     = Join-Path $hostVMConfigDir 'amazon.linux.2023.base.user-data'
$overlayUserData  = Join-Path $hostVMConfigDir 'amazon.linux.2023.kvm.overlay.yml'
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
$downloadDir   = (Join-Path (Get-YurunaHostDataRoot) 'image/amazon.linux.2023')
$baseImageName = "host.ubuntu.kvm.guest.amazon.linux.2023"
$baseImageFile = Join-Path $downloadDir "$baseImageName.qcow2"
Import-Module -Name (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'modules/Yuruna.Image.psm1') -Force
if (-not (Assert-YurunaBaseImage -BaseImageFile $baseImageFile -GuestFolder $PSScriptRoot)) { exit 1 }

# --- REGION: Base image provenance
# Emit the source URL from a healthy sidecar; warn when provenance is incomplete.
Import-Module (Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))) 'framework/runner/modules/Test.Provenance.psm1') -Force
Write-BaseImageProvenance -BaseImagePath $baseImageFile

# --- REGION: Import host modules
Import-Module (Join-Path $PSScriptRoot '../modules/Yuruna.Host.psm1') -DisableNameChecking -Verbose:$false

# --- REGION: Remove existing VM
# See https://yuruna.link/42e220c4-0004
# Check the seed templates and base image before removing the working VM.
$virshUri = 'qemu:///system'
Remove-KvmDomainDefinition -VMName $VMName -Confirm:$false

# --- REGION: New-PrivateBackingFile
# A hard link keeps the base image's current bytes reachable for as long as this
# guest's directory holds it, at no copy cost; a replacement published by rename
# leaves the linked inode untouched. A file system that cannot link falls back to
# a full copy, which is slower but equally private.
function New-PrivateBackingFile {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$BaseImageFile,
        [Parameter(Mandatory)][string]$VMDirectory
    )
    $backing = Join-Path $VMDirectory 'base.qcow2'
    if (-not $PSCmdlet.ShouldProcess($backing, 'Link the base image for this guest')) { return $backing }
    if (Test-Path -LiteralPath $backing) { Remove-Item -Force -LiteralPath $backing }
    try {
        $null = New-Item -ItemType HardLink -Path $backing -Target $BaseImageFile -ErrorAction Stop
    } catch {
        Write-Verbose "hard link to the base image failed ($($_.Exception.Message)); copying it instead"
        Copy-Item -LiteralPath $BaseImageFile -Destination $backing -ErrorAction Stop
    }
    return $backing
}

# --- REGION: Create copies and files for VM
$vmDir   = Join-Path (Get-YurunaHostDataRoot) "vms/$VMName"
$diskImg = Join-Path $vmDir "$VMName.qcow2"
$seedImg = Join-Path $vmDir 'seed.iso'
New-Item -ItemType Directory -Force -Path $vmDir | Out-Null

# --- REGION: KVM storage search ACL
# See https://yuruna.link/42e220c4-0004
Import-Module (Join-Path $PSScriptRoot '../modules/Yuruna.KvmStorage.psm1') -DisableNameChecking
Grant-KvmStorageSearchAccess -Directory @($vmDir, $downloadDir) -Confirm:$false

# --- REGION: Stage the cloud-init seed directory
# The seed carries the guest password in plaintext and the harness key. It is
# staged in a private (0700) workspace beside the disk and published as an
# owner-only image, and the finally below removes the workspace on every exit,
# a failed build included.
Import-Module (Join-Path $PSScriptRoot '../../modules/Yuruna.SeedMedia.psm1') -Force
# A plaintext source an older builder left beside the disk goes first.
Remove-Item -LiteralPath (Join-Path $vmDir 'seed.src') -Recurse -Force -ErrorAction SilentlyContinue
$seedWorkspace = $null
try {
    $seedWorkspace = New-SeedMediaWorkspace -ParentPath $vmDir
    $seedDir = $seedWorkspace.Source

    # --- REGION: Yuruna harness SSH key
    # See https://yuruna.link/42e220c4-0004
    # Seed the shared harness key so guest provisioning and failure diagnostics agree.
    $TestSshModule = Join-Path $repoRoot 'framework/runner/modules/Test.Ssh.psm1'
    Import-Module $TestSshModule -Force -DisableNameChecking
    $sshPub = Get-YurunaSshPublicKey
    if (-not $sshPub) { Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_6424990f88c7f7bc' -Arguments @{ testSshModule = "$TestSshModule" }) -ErrorAction Continue; exit 1 }

    # --- REGION: Vault user password
    # See https://yuruna.link/42e220c4-0004
    # Read the persistent host vault; a new cycle must not reset credentials.
    Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.Extension.psm1') -Global -Force -Verbose:$false
    Import-Module (Join-Path $PSScriptRoot '../../../automation/Yuruna.Common.psm1') -Force -DisableNameChecking
    $_authActiveName = @(Import-Extension -Area 'authentication' -RequireSingle)[0]
    $plaintextPassword = Get-LocalOSPassword -Username $Username
    if (-not $plaintextPassword) { Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_a8c8c2c47e517a44' -Arguments @{ username = "$Username" }) -ErrorAction Continue; exit 1 }
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_762658980a25b8fb' -Arguments @{ authActiveName = "$_authActiveName" })
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_c427eb2402415f42' -Arguments @{ authentication = "$(Resolve-ExtensionAreaDir -Area 'authentication')" })

    # --- REGION: Select the guest network
    # See https://yuruna.link/42e220c4-0004
    # Resolve the network and reachable host address together before rendering the seed.
    Import-Module (Join-Path (Split-Path -Parent $ScriptDir) 'modules/Yuruna.Host.psm1') -Force -DisableNameChecking
    $guestBinding = Resolve-GuestHostBinding
    $networkName  = $guestBinding.NetworkName

    # --- REGION: Yuruna host coordinates
    # See https://yuruna.link/4220a755-001b
    # Bake the host-service address reachable through the selected guest network.
    $hostIP       = $guestBinding.HostIp
    Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.Config.psm1') -Global -Force
    $_statusSeed = Get-YurunaHostServiceSeed -RepoRoot $repoRoot
    $hostPort = $_statusSeed.Port

    # --- REGION: Render user-data / meta-data
    # See https://yuruna.link/4220a755-0003
    # Embed the guest libraries as base64 write_files entries so bootstrap needs no download.
    Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.CloudInitTemplate.psm1') -Force
    $userData = New-CloudInitUserData `
        -BasePath    $baseUserData `
        -OverlayPath $overlayUserData `
        -RepoRoot    $repoRoot `
        -Replacement @{
            USERNAME_PLACEHOLDER           = $Username
            PLAINTEXT_PASSWORD_PLACEHOLDER = $plaintextPassword
            SSH_AUTHORIZED_KEY_PLACEHOLDER = $sshPub
            YURUNA_HOST_SERVICE_IP_PLACEHOLDER     = $hostIP
            YURUNA_HOST_SERVICE_PORT_PLACEHOLDER   = $hostPort
        } -Confirm:$false
    $metaData = (Get-Content -Raw -LiteralPath $metaDataTemplate).
        Replace('INSTANCE_ID_PLACEHOLDER', $VMName).Replace('HOSTNAME_PLACEHOLDER', $GuestHostname)

    Set-Content -LiteralPath (Join-Path $seedDir 'user-data') -Value $userData -NoNewline
    Set-Content -LiteralPath (Join-Path $seedDir 'meta-data') -Value $metaData -NoNewline
    # --- REGION: https://yuruna.link/4220a755-000b
    # Amazon Linux preserves cloud-init fallback networking; pin DHCP identity in user-data.

    # --- REGION: Generate cloud-init seed ISO
    & genisoimage -output $seedWorkspace.Image -volid cidata -joliet -rock `
        (Join-Path $seedDir 'user-data') (Join-Path $seedDir 'meta-data') 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_3d53fa1f73f89fed' -Arguments @{ lastExitCode = "$LASTEXITCODE" }) -ErrorAction Continue
        exit 1
    }
    Publish-SeedMediaImage -Workspace $seedWorkspace -Path $seedImg -Confirm:$false

    # --- REGION: Copy base image -> per-VM disk
    # See https://yuruna.link/42e220c4-0004
    # Delay destructive replacement until the seed preflight succeeds.
    if (Test-Path -LiteralPath $diskImg) { Remove-Item -Force -LiteralPath $diskImg }
    # The overlay backs onto this guest's own name for the base image, never the
    # shared path: Save-YurunaVMImage publishes a new base by renaming it over that path,
    # and an overlay whose backing file changed under it reads corrupt blocks.
    $backingImg = New-PrivateBackingFile -BaseImageFile $baseImageFile -VMDirectory $vmDir
    # An overlay must never be smaller than its backing disk; retain the 16 GiB floor.
    $baseInfo = (& qemu-img info --output=json -- $backingImg | ConvertFrom-Json)
    if ($LASTEXITCODE -ne 0) { Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_411b830ef7e4b606' -Arguments @{ baseImageFile = "$baseImageFile" }) -ErrorAction Continue; exit 1 }
    $baseVirtualBytes = [int64]$baseInfo.'virtual-size'
    $overlayBytes = [int64]16 * 1024 * 1024 * 1024  # 16 GiB minimum
    if ($baseVirtualBytes -gt $overlayBytes) { $overlayBytes = $baseVirtualBytes }
    & qemu-img create -f qcow2 -F qcow2 -b $backingImg $diskImg $overlayBytes | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_919e5b9a9a611298') -ErrorAction Continue; exit 1 }

    # --- REGION: https://yuruna.link/42d69dfa-0008
    $osVariant = Resolve-KvmOSVariant -Candidates @('amazonlinux2023')

    # --- REGION: https://yuruna.link/4220a755-000a
    # Key the MAC by durable guest identity so rebuilds and VM renames keep the DHCP lease.
    # For a new managed snapshot name, use that name. The initial VM keeps the hostname address.
    $macAddressName = if ($MacAddressKey) { $MacAddressKey } else { $GuestHostname }
    $YurunaGuestMac = Get-YurunaGuestMacAddress -VMName $macAddressName
    Write-Verbose "Deterministic guest MAC for '$macAddressName': $YurunaGuestMac"

    # --- REGION: https://yuruna.link/42fa6f45-0015
    $hostCores = [int](& nproc --all)
    if ($hostCores -lt 4) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_243943232cde57ac' -Arguments @{ hostCores = "$hostCores" }) -ErrorAction Continue
        exit 1
    }
    # See https://yuruna.link/42fa6f45-0015
    # Reserve at least one host thread while applying the shared guest core policy.
    $vmCores = [math]::Min($hostCores - 1, [math]::Max(2, [math]::Floor($hostCores / 2)))

    # --- REGION: Create and configure the libvirt domain
    $installArgs = @(
        '--connect', $virshUri,
        '--name',    $VMName,
        '--memory',  '4096',
        '--vcpus',   "$vmCores",
        '--cpu',     'host-passthrough',
        '--os-variant', $osVariant,
        '--disk',    "path=$diskImg,format=qcow2,bus=virtio",
        '--disk',    "path=$seedImg,device=cdrom",
        '--network', "network=$networkName,model=virtio,mac=$YurunaGuestMac",
        '--graphics','vnc,listen=127.0.0.1',
        # See https://yuruna.link/42e220c4-0004
        # Keep guest reboots inside QEMU so the domain and console connection survive.
        '--events',  'on_reboot=restart',
        '--noautoconsole',
        '--import',
        # --- REGION: https://yuruna.link/42e220c4-0004
        # Start-YurunaVM must open DHCP capture before the first guest boot.
        '--noreboot'
    )
    # --- REGION: https://yuruna.link/42d69dfa-0009
    if ($arch -eq 'aarch64') {
        $installArgs += @('--boot', 'uefi')
        $installArgs += @('--machine', 'virt')
    }

    Write-Verbose "virt-install $($installArgs -join ' ')"
    # See https://yuruna.link/42e220c4-0004
    $installed = Invoke-BoundedNativeCommand -FilePath 'virt-install' -ArgumentList $installArgs -TimeoutSeconds 300
    $virtInstallOutput = @(Get-BoundedNativeOutputLine -Result $installed -IncludeError)
    $virtInstallExit = if (Test-BoundedNativeResultComplete -Result $installed) { $installed.ExitCode } else { -1 }
    $virtInstallOutput | ForEach-Object { Write-Verbose "$_" }
    if ($virtInstallExit -ne 0) {
        # Surface the captured output on failure so the operator has
        # something to debug from without re-running with -Verbose.
        $virtInstallOutput | ForEach-Object { Write-Output "$_" }
        $message = Format-YurunaOperatorMessage -Key 'host.operator_d74692e9db12304f' -Arguments @{ virtInstallExit = "$virtInstallExit" }
        Write-YurunaProvisionResult -Kind $(if ($installed.Started -and $virtInstallExit -eq -1) { 'unresponsive' } else { 'tool' }) -Message $message
        Write-Error $message -ErrorAction Continue
        exit 1
    }
} finally {
    # --- REGION: Clean up temporary files
    Remove-SeedMediaWorkspace -Workspace $seedWorkspace -Confirm:$false
}

# --- REGION: Guidance
Write-Verbose "VM '$VMName' defined and left shut off; Start-YurunaVM boots it. Get IP via 'virsh -c $virshUri domifaddr $VMName' once cloud-init finishes."
