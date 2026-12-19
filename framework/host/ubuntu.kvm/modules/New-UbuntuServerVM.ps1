<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42ada8e8-3ff4-49bc-88b3-4e1d20a217de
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
Import-Module (Join-Path $GuestScriptRoot '../../../automation/Yuruna.Common.psm1') -DisableNameChecking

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
    Write-Error (Format-YurunaOperatorMessage -Key $EnvironmentErrorKey) -ErrorAction Continue
    exit 1
}

# --- REGION: https://yuruna.link/42e220c4-0004
# Stop on failed VM configuration; the child process exit is the caller's failure signal.
$ErrorActionPreference = 'Stop'
$ScriptDir = $GuestScriptRoot

# --- REGION: Host architecture
# Ubuntu publishes native and ports packages on separate mirrors.
$arch = (& uname -m).Trim()
switch ($arch) {
    'x86_64'  { $virtArch = 'x86_64';  $primaryUri = 'http://archive.ubuntu.com/ubuntu' }
    'aarch64' { $virtArch = 'aarch64'; $primaryUri = 'http://ports.ubuntu.com/ubuntu-ports' }
    default   { Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_fdfd0961eabd7db1' -Arguments @{ arch = "$arch" }) -ErrorAction Continue; exit 1 }
}

# --- REGION: Locate cloud-init templates
# See https://yuruna.link/42e220c4-0004
$repoRoot         = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $GuestScriptRoot)))
$hostVMConfigDir  = Join-Path $repoRoot 'framework/host/vmconfig'
$baseUserData     = Join-Path $hostVMConfigDir 'ubuntu.server.base.user-data'
$overlayUserData  = Join-Path $hostVMConfigDir 'ubuntu.server.kvm.overlay.yml'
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
$downloadDir   = (Join-Path (Get-YurunaHostDataRoot) 'image/ubuntu.env')
$baseImageName = "host.ubuntu.kvm.guest.ubuntu.server.$Release"
$baseImageFile = Join-Path $downloadDir "$baseImageName.iso"
Import-Module -Name (Join-Path (Split-Path -Parent (Split-Path -Parent $GuestScriptRoot)) 'modules/Yuruna.Image.psm1') -Force
if (-not (Assert-YurunaBaseImage -BaseImageFile $baseImageFile -GuestFolder $GuestScriptRoot)) { exit 1 }

# --- REGION: Vault user password
# See https://yuruna.link/42e220c4-0004
# KVM retains its documented ad hoc environment override before using the vault.
# The hash below needs openssl; check it before any credential is read.
if (-not (Get-Command openssl -ErrorAction SilentlyContinue)) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_356561278d80158b') -ErrorAction Continue
    exit 1
}
$Password = $env:YURUNA_GUEST_PASSWORD
if (-not $Password) {
    Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.Extension.psm1') -Global -Force -Verbose:$false
    $_authActiveName = @(Import-Extension -Area 'authentication' -RequireSingle)[0]
    $Password = Get-LocalOSPassword -Username $Username
    if (-not $Password) { Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_a8c8c2c47e517a44' -Arguments @{ username = "$Username" }) -ErrorAction Continue; exit 1 }
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_762658980a25b8fb' -Arguments @{ authActiveName = "$_authActiveName" })
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_c427eb2402415f42' -Arguments @{ authentication = "$(Resolve-ExtensionAreaDir -Area 'authentication')" })
} else {
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_ada79849fa8dc53a')
}

# --- REGION: Autoinstall password hash
# See https://yuruna.link/429f3d06-0017
# Keep the shared hash helper: its -- separator protects leading-dash passwords.
Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.Common.psm1') -Force -DisableNameChecking
try {
    $PasswordHash = ConvertTo-Sha512CryptHash -Plaintext $Password
} catch {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_a22129b198b9c117' -Arguments @{ message = "$($_.Exception.Message)" }) -ErrorAction Continue
    exit 1
}

# --- REGION: Base image provenance
# Emit the source URL from a healthy sidecar; warn when provenance is incomplete.
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.Provenance.psm1') -Force
Write-BaseImageProvenance -BaseImagePath $baseImageFile

# --- REGION: Import host modules
Import-Module (Join-Path (Split-Path -Parent $ScriptDir) 'modules/Yuruna.Host.psm1') -Force -DisableNameChecking

# --- REGION: Remove existing VM
# See https://yuruna.link/42e220c4-0004
# Check the seed templates and base image before removing the working VM.
$virshUri = 'qemu:///system'
Remove-KvmDomainDefinition -VMName $VMName -Confirm:$false

# --- REGION: Create copies and files for VM
$vmDir   = Join-Path (Get-YurunaHostDataRoot) "vms/$VMName"
$diskImg = Join-Path $vmDir "$VMName.qcow2"
$seedImg = Join-Path $vmDir 'seed.iso'
New-Item -ItemType Directory -Force -Path $vmDir | Out-Null

# --- REGION: KVM storage search ACL
# See https://yuruna.link/42e220c4-0004
Import-Module (Join-Path $PSScriptRoot 'Yuruna.KvmStorage.psm1') -DisableNameChecking
Grant-KvmStorageSearchAccess -Directory @($vmDir, $downloadDir) -Confirm:$false
# --- REGION: Stage the cloud-init seed directory
# The seed carries the autoinstall password hash and the harness key. It is
# staged in a private (0700) workspace beside the disk and published as an
# owner-only image, and the finally below removes the workspace on every exit,
# a failed build included.
Import-Module (Join-Path $repoRoot 'framework/host/modules/Yuruna.SeedMedia.psm1') -Force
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

    # --- REGION: Detect the caching proxy
    # See https://yuruna.link/42e220c4-0004
    # A bound URL, including empty for direct fetching, overrides discovery. A missing
    # or stopped cache permits direct fetching; a running but unresponsive cache fails.
    if (-not $PSBoundParameters.ContainsKey('CachingProxyUrl')) {
        $CachingProxyUrl = Resolve-CachingProxyUrl
        if (-not $CachingProxyUrl -and
            (Get-VMState -VMName (Get-CacheVMName)) -eq 'running') {
            Write-Error (Format-YurunaOperatorMessage -Key 'host.kvm_running_cache_unreachable') -ErrorAction Continue
            exit 1
        }
    }

    # --- REGION: Build the autoinstall apt block
    # See https://yuruna.link/429f3d06-000a
    # Use the shared apt builder to keep mirror selection and retry budgets identical.
    Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.GuestSeed.psm1') -Force
    $AptProxyBlock = New-AptProxyBlock -PrimaryUri $primaryUri -CachingProxyUrl $CachingProxyUrl

    # --- REGION: Select the guest network
    # See https://yuruna.link/42e220c4-0004
    # Resolve the network and reachable host address together before rendering the seed.
    $guestBinding = Resolve-GuestHostBinding
    $networkName  = $guestBinding.NetworkName

    # --- REGION: Yuruna host coordinates
    # See https://yuruna.link/4220a755-001b
    # Bake the host-service address reachable through the selected guest network.
    $hostIP = $guestBinding.HostIp
    Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.Config.psm1') -Global -Force
    $_statusSeed = Get-YurunaHostServiceSeed -RepoRoot $repoRoot
    $hostPort = $_statusSeed.Port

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
    $userData = New-CloudInitUserData `
        -BasePath    $baseUserData `
        -OverlayPath $overlayUserData `
        -RepoRoot    $repoRoot `
        -Replacement @{
            HOSTNAME_PLACEHOLDER           = $GuestHostname
            USERNAME_PLACEHOLDER           = $Username
            SSH_AUTHORIZED_KEY_PLACEHOLDER = $sshPub
            HASH_PLACEHOLDER               = $PasswordHash
            APT_PROXY_BLOCK_PLACEHOLDER    = $AptProxyBlock
            CACHING_PROXY_URL_PLACEHOLDER  = ($CachingProxyUrl ?? '')
            CA_CERT_BASE64_PLACEHOLDER     = $CACertBase64
            YURUNA_HOST_SERVICE_IP_PLACEHOLDER     = $hostIP
            YURUNA_HOST_SERVICE_PORT_PLACEHOLDER   = $hostPort
        } -Confirm:$false
    $metaData = (Get-Content -Raw -LiteralPath $metaDataTemplate).
        Replace('INSTANCE_ID_PLACEHOLDER', $VMName).Replace('HOSTNAME_PLACEHOLDER', $GuestHostname)

    Set-Content -LiteralPath (Join-Path $seedDir 'user-data') -Value $userData -NoNewline
    Set-Content -LiteralPath (Join-Path $seedDir 'meta-data') -Value $metaData -NoNewline
    # --- REGION: https://yuruna.link/4220a755-000b
    # The shared network-config pins DHCP identity during installation and after reboot.
    Copy-Item -LiteralPath (Join-Path $hostVMConfigDir 'guest-dhcp.network-config') `
        -Destination (Join-Path $seedDir 'network-config') -Force

    # --- REGION: Generate cloud-init seed ISO
    # CIDATA volume label is what cloud-init's NoCloud data source scans for.
    & genisoimage -output $seedWorkspace.Image -volid cidata -joliet -rock `
        (Join-Path $seedDir 'user-data') (Join-Path $seedDir 'meta-data') `
        (Join-Path $seedDir 'network-config') 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_3d53fa1f73f89fed' -Arguments @{ lastExitCode = "$LASTEXITCODE" }) -ErrorAction Continue
        exit 1
    }
    Publish-SeedMediaImage -Workspace $seedWorkspace -Path $seedImg -Confirm:$false

    # --- REGION: Create empty install target
    # See https://yuruna.link/42e220c4-0004
    # Delay destructive replacement until the seed preflight succeeds.
    # All hosts use a 64 GB sparse disk for Kubernetes and .NET builds. In
    # framework/host/vmconfig/ubuntu.server.base.user-data, "sizing-policy: all"
    # lets the root logical volume use the full physical volume.
    if (Test-Path -LiteralPath $diskImg) { Remove-Item -Force -LiteralPath $diskImg }
    & qemu-img create -f qcow2 $diskImg 64G | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_919e5b9a9a611298') -ErrorAction Continue; exit 1 }

    # --- REGION: Create and configure the libvirt domain
    # See https://yuruna.link/42d69dfa-0008
    $osVariant = Resolve-KvmOSVariant -Candidates $(if ($Release -eq '26') { @('ubuntu26.04', 'ubuntu24.04', 'ubuntu22.04') } else { @('ubuntu24.04', 'ubuntu22.04') })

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
    # Cascaded variables.cores overrules the default; clamp to the host cores so an
    # over-ask can't fail virt-install.
    if ($Cores) {
        $coresInt = 0
        if (-not [int]::TryParse($Cores, [ref]$coresInt) -or $coresInt -lt 1) {
            Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_0e7d8993e0f54ff9' -Arguments @{ cores = "$Cores" }) -ErrorAction Continue
            exit 1
        }
        if ($coresInt -gt $hostCores) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_8e635d5ac6761fab' -Arguments @{ coresInt = "$coresInt"; hostCores = "$hostCores" })
            $coresInt = $hostCores
        }
        $vmCores = $coresInt
    }

    # --- REGION: https://yuruna.link/42fa6f45-0016
    # virt-install --memory is in MB, so convert from the canonical byte count.
    try { $vmMemoryBytes = ConvertTo-MemoryStartupBytes $MemoryStartupBytes } catch { Write-Error $_.Exception.Message -ErrorAction Continue; exit 1 }
    $vmMemoryMb = if ($vmMemoryBytes -gt 0) { [int]($vmMemoryBytes / 1MB) } else { 8192 }

    $installArgs = @(
        '--connect', $virshUri,
        '--name',    $VMName,
        '--memory',  "$vmMemoryMb",
        '--vcpus',   "$vmCores",
        '--cpu',     'host-passthrough',
        '--os-variant', $osVariant,
        '--disk',    "path=$diskImg,format=qcow2,bus=virtio",
        '--cdrom',   $baseImageFile,
        '--disk',    "path=$seedImg,device=cdrom,readonly=on",
        '--network', "network=$networkName,model=virtio,mac=$YurunaGuestMac",
        # See https://yuruna.link/42e220c4-0004
        '--channel', 'unix,target_type=virtio,name=org.qemu.guest_agent.0',
        '--graphics','vnc,listen=127.0.0.1',
        # --- REGION: https://yuruna.link/42e220c4-0004
        # Pin virtio video on both Ubuntu releases to avoid installer framebuffer stalls.
        '--video',   'virtio'
    )
    switch ($virtArch) {
        'x86_64'  { $installArgs += @('--machine', 'q35',  '--boot', 'uefi') }
        'aarch64' { $installArgs += @('--machine', 'virt', '--boot', 'uefi') }
    }

    Write-Verbose "virt-install --print-xml=1 $($installArgs -join ' ')"
    # virt-install reads the host's capabilities from libvirt even to print.
    $printed = Invoke-BoundedNativeCommand -FilePath 'virt-install' -ArgumentList (@($installArgs) + '--print-xml=1') -TimeoutSeconds 120
    # The definition is stdout alone; a warning on stderr is not XML.
    $installXml = @(Get-BoundedNativeOutputLine -Result $printed) -join "`n"
    $printExit = if (Test-BoundedNativeResultComplete -Result $printed) { $printed.ExitCode } else { -1 }
    if ($printExit -ne 0) {
        $printedText = @(Get-BoundedNativeOutputLine -Result $printed -IncludeError) -join "`n"
        $message = Format-YurunaOperatorMessage -Key 'host.operator_bba21c5cbbc83755' -Arguments @{ lastExitCode = "$printExit"; installXml = "$printedText" }
        Write-YurunaProvisionResult -Kind $(if ($printed.Started -and $printExit -eq -1) { 'unresponsive' } else { 'tool' }) -Message $message
        Write-Error $message -ErrorAction Continue
        exit 1
    }

    # --- REGION: https://yuruna.link/42d69dfa-0003
    # Force on_reboot=restart so subiquity's post-install reboot doesn't kill
    # the domain. Sanity-check the substitution actually fired -- if a future
    # virt-install version stops emitting the destroy literal we want a noisy
    # failure here, not a silent regression that lands us back in the same
    # `virsh screenshot failed` loop.
    $patchedXml = $installXml -replace '<on_reboot>[^<]*</on_reboot>', '<on_reboot>restart</on_reboot>'
    if ($patchedXml -eq $installXml -and $installXml -notmatch '<on_reboot>restart</on_reboot>') {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_7dcd4815768ac5a4') -ErrorAction Continue
        exit 1
    }

    # --- REGION: https://yuruna.link/42d69dfa-0004
    $preBootSwap = $patchedXml
    if ($patchedXml -match "<boot order='1'/>" -and $patchedXml -match "<boot order='2'/>") {
        $patchedXml = $patchedXml -replace "<boot order='1'/>", "<boot order='__YURUNA_BOOT_SWAP__'/>"
        $patchedXml = $patchedXml -replace "<boot order='2'/>", "<boot order='1'/>"
        $patchedXml = $patchedXml -replace "<boot order='__YURUNA_BOOT_SWAP__'/>", "<boot order='2'/>"
    }
    elseif ($patchedXml -match '<boot dev="cdrom"/>' -and $patchedXml -match '<boot dev="hd"/>') {
        $patchedXml = $patchedXml -replace '<boot dev="cdrom"/>(\s*)<boot dev="hd"/>', '<boot dev="hd"/>$1<boot dev="cdrom"/>'
    }
    if ($patchedXml -eq $preBootSwap) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_cdc9bbc4510f4f72' -Arguments @{ installXml = "$installXml" }) -ErrorAction Continue
        exit 1
    }

    $xmlFile = New-TemporaryFile
    try {
        Set-Content -LiteralPath $xmlFile.FullName -Value $patchedXml -NoNewline
        # Bounded like every other virsh call: a daemon that stops answering is
        # recorded as such for the runner instead of holding the build. Each
        # failure key is passed by name so the catalog source map can trace it
        # to the formatter.
        function Invoke-BuildVirshStep {
            param([string[]]$Arguments, [string]$FailureKey)
            $virsh = Invoke-BoundedNativeCommand -FilePath 'virsh' -ArgumentList (@('--connect', $virshUri) + $Arguments) `
                -Environment @{ LC_MESSAGES = 'C'; LC_ALL = '' } -TimeoutSeconds 120
            Get-BoundedNativeOutputLine -Result $virsh -IncludeError | ForEach-Object { Write-Information $_ -InformationAction Continue }
            $complete = Test-BoundedNativeResultComplete -Result $virsh
            if ($complete -and $virsh.ExitCode -eq 0) { return }
            $exitText = if ($complete) { "$($virsh.ExitCode)" } else { 'no answer' }
            $message = Format-YurunaOperatorMessage -Key $FailureKey -Arguments @{ lastExitCode = $exitText }
            Write-YurunaProvisionResult -Kind $(if ($virsh.Started -and -not $complete) { 'unresponsive' } else { 'tool' }) -Message $message
            Write-Error $message -ErrorAction Continue
            exit 1
        }
        Invoke-BuildVirshStep -Arguments @('define', $xmlFile.FullName) -FailureKey 'host.operator_a419339df771d79e'
        Invoke-BuildVirshStep -Arguments @('start', $VMName) -FailureKey 'host.operator_1b83e0a223018f37'
    } finally {
        Remove-Item -LiteralPath $xmlFile.FullName -Force -ErrorAction SilentlyContinue
    }
} finally {
    # --- REGION: Clean up temporary files
    Remove-SeedMediaWorkspace -Workspace $seedWorkspace -Confirm:$false
}

# --- REGION: Guidance
Write-Verbose "VM '$VMName' created. Subiquity will autoinstall (~5-10 min)."
Write-Verbose "Default credentials - username: $Username, password: <vault-managed> (must be changed on first login). Vault: vault/current/vault.yml (set YURUNA_GUEST_PASSWORD to bypass vault for ad-hoc dev runs)"
Write-Verbose "Console:  virt-viewer --connect $virshUri $VMName"
Write-Verbose "Get IP via 'virsh -c $virshUri domifaddr $VMName' once cloud-init finishes."

# --- REGION: Completion
# Clear a successful native probe's stale exit code before returning to the wrapper.
exit 0
