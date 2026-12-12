<#PSScriptInfo
.VERSION 2026.12.11
.GUID 42f8395b-50cf-4a59-bfc3-49af26e60079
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
    Creates the squid HTTP-caching-proxy service VM on Ubuntu KVM (libvirt).

.DESCRIPTION
    Builds a libvirt VM that boots the Ubuntu 26.04 cloud image and runs
    Squid 7 on port 3128 plus an SSL-bump listener on 3129. Cloud-init
    (NoCloud seed) installs squid-openssl + apache2 +
    Prometheus + Grafana + loki + alloy + caching-proxy-parser-service,
    pre-warms linux-firmware through the proxy, then flips into
    `offline_mode on` so guest installs against this proxy work fully
    disconnected from the internet.

    Network choice:
      * Prefer the libvirt-defined `yuruna-external` bridge so the cache
        VM gets a real LAN IP via the upstream DHCP server and remote
        LAN clients reach it directly by IP. Squid then sees the actual
        client IP at TCP level with no host-side forwarder in the path.
      * Fall back to the built-in NAT 'default' network when no
        bridged network is defined. Cache still works for guests on
        the same host but is NOT reachable from LAN clients without an
        additional host-side port forwarder. README.md documents the
        net-define command for the bridged path.

.PARAMETER VMName
    libvirt domain name. Default: yuruna-caching-proxy-service

.PARAMETER MacAddress
    Optional stable MAC for the VM's NIC (AA:BB:CC:DD:EE:FF, dashed, or
    bare hex). Lets the operator pin the cache IP with a one-time DHCP
    reservation on the LAN router (bridged 'yuruna-external') or in the
    'default' network's dnsmasq (NAT fallback); without it virt-install
    assigns a fresh random MAC on every rebuild and the lease moves.
.PARAMETER AllowPseudoLocale
    Enable developer pseudo locales for this VM. Disabled by default.
.PARAMETER PlanOnly
    Resolve and check every input the build needs, report seed values that
    would be baked empty, and exit 0 without changing anything.
#>

param(
    [Parameter(Position = 0)]
    [string]$VMName = 'yuruna-caching-proxy-service',
    [Parameter()]
    [string]$MacAddress,
    # Sizing travels as a pair. Swap is masked in the guest, so a cache_mem that
    # outgrows its VM is an unrecoverable OOM rather than a slowdown -- passing
    # one without the other is the mistake these two parameters exist to make
    # visible. The defaults are the lab profile, and they stay literal because
    # the setup preflight reads the committed size out of this source.
    [Parameter()]
    [int]$MemoryMb = 12288,
    [Parameter()]
    [string]$SquidCacheMem = '7 GB',
    [switch]$AllowPseudoLocale,
    [switch]$PlanOnly
)

Import-Module (Join-Path $PSScriptRoot '../../../automation/Yuruna.Globalization.psm1') -DisableNameChecking

# --- REGION: Log level from environment
# See https://yuruna.link/42e220c4-0003
# Reuse the caller's log module; a forced reload discards its state.
$_logLevelMod = Join-Path $PSScriptRoot '../../../test/modules/Test.LogLevel.psm1'
if (-not (Get-Command Use-LogLevelFromEnv -ErrorAction SilentlyContinue) -and (Test-Path $_logLevelMod)) {
    Import-Module $_logLevelMod -Global
}
$loadedLogLevel = Get-Command Use-LogLevelFromEnv -ErrorAction SilentlyContinue
if ($loadedLogLevel) {
    if (-not $PlanOnly) { Use-LogLevelFromEnv }
    elseif ($loadedLogLevel.Parameters.ContainsKey('NoTranscript')) { Use-LogLevelFromEnv -NoTranscript }
}

if ($VMName -notmatch '^[a-zA-Z0-9._-]+$') {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_8be0c49190d15cd0' -Arguments @{ vMName = "$VMName" }) -ErrorAction Continue
    exit 1
}
# --- REGION: Platform guard
if (-not $IsLinux) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_7e2bf182cc305e95') -ErrorAction Continue
    exit 1
}

$ErrorActionPreference = 'Stop'
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# Normalize the optional stable MAC before any image seek or VM work so a
# typo'd value stops the run before anything heavy or destructive happens.
if ($MacAddress) {
    Import-Module (Join-Path $ScriptDir '../../../automation/Yuruna.Common.psm1') -Force -DisableNameChecking
    $MacAddress = ConvertTo-YurunaMacAddress -MacAddress $MacAddress
    if (-not $MacAddress) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_5a147a3482612cdd') -ErrorAction Continue
        exit 1
    }
}

# --- REGION: libvirt-qemu search ACL on $HOME
# See https://yuruna.link/42e220c4-0004
# Grant libvirt-qemu traverse-only access to the VM storage below this home directory.
if (-not $PlanOnly -and (Get-Command -Name 'setfacl' -ErrorAction SilentlyContinue)) {
    & getent passwd libvirt-qemu *>$null
    if ($LASTEXITCODE -eq 0) {
        & setfacl -m 'u:libvirt-qemu:--x' $HOME 2>$null
    }
}

# --- REGION: Resolve the build plan
# Every input that can refuse the build is read before anything is torn down,
# so a missing key, password, template or network leaves the working VM
# untouched. -PlanOnly stops after this region, having changed nothing.
$repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $ScriptDir))

# --- REGION: Yuruna harness SSH key
# See https://yuruna.link/42e220c4-0004
# Seed the shared harness key so guest provisioning and failure diagnostics agree.
$TestSshModule = Join-Path $repoRoot 'test/modules/Test.Ssh.psm1'
Import-Module $TestSshModule -Force -DisableNameChecking
$SshAuthorizedKey = Get-YurunaSshPublicKey -ReadOnly:$PlanOnly
if (-not $SshAuthorizedKey -and -not $PlanOnly) { Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_6424990f88c7f7bc' -Arguments @{ testSshModule = "$TestSshModule" }) -ErrorAction Continue; exit 1 }

# --- REGION: Vault admin password
# See https://yuruna.link/42f6b05f-0041
# The runtime state file <track>/yuruna-caching-proxy-service.yml is the source of
# truth; a real build rehydrates the vault before Get-Password, while the
# read-only plan validates the same proposed value without persisting it.
Import-Module (Join-Path $repoRoot 'test/modules/Test.Extension.psm1')    -Global -Force -Verbose:$false
Import-Module (Join-Path $repoRoot 'test/modules/Test.CachingProxyService.psm1') -Global -Force -Verbose:$false
$_authActiveName = @(Import-Extension -Area 'authentication' -RequireSingle)[0]
$persisted = (Read-CachingProxyServiceState -ReadOnly:$PlanOnly).password
$passwordArguments = @{ Username = 'caching-proxy-service-admin' }
if ($PlanOnly) {
    $passwordCommand = Get-Command -Name 'Get-Password' -ErrorAction Stop
    if (-not $passwordCommand.Parameters.ContainsKey('ReadOnly') -or
        ($persisted -and -not $passwordCommand.Parameters.ContainsKey('ProposedSecret'))) {
        throw (Format-YurunaOperatorMessage -Key 'host.service_build_plan_auth_readonly_unsupported' -Arguments @{ provider = "$_authActiveName" })
    }
    $passwordArguments.ReadOnly = $true
    if ($persisted) { $passwordArguments.ProposedSecret = $persisted }
} elseif ($persisted) { Set-Password -Username 'caching-proxy-service-admin' -NewPassword $persisted }
$AdminPassword = Get-Password @passwordArguments
if (-not $AdminPassword -and -not $PlanOnly) { Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_47959938846e1bd4') -ErrorAction Continue; exit 1 }
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_762658980a25b8fb' -Arguments @{ authActiveName = "$_authActiveName" })
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_c427eb2402415f42' -Arguments @{ authentication = "$(Resolve-ExtensionAreaDir -Area 'authentication')" })
if (-not $PlanOnly) { [void](Save-CachingProxyServiceState -Secret $AdminPassword -Confirm:$false) }
$PasswordFile = Get-CachingProxyServiceStatePath -ReadOnly:$PlanOnly

# Check the shared seed templates before the guest network is resolved.
$baseUserData     = Join-Path $repoRoot 'host/vmconfig/caching-proxy-service.base.user-data'
$overlayUserData  = Join-Path $repoRoot 'host/vmconfig/caching-proxy-service.kvm.overlay.yml'
$metaDataTemplate = Join-Path $repoRoot 'host/vmconfig/caching-proxy-service.meta-data'
foreach ($f in @($baseUserData, $overlayUserData, $metaDataTemplate)) {
    if (-not (Test-Path -LiteralPath $f)) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_9a1ef2a7551102d0' -Arguments @{ f = "$f" }) -ErrorAction Continue
        exit 1
    }
}

# --- REGION: Select the guest network
# See https://yuruna.link/42e220c4-0004
# Resolve the network and reachable host address together before rendering the seed.
Import-Module (Join-Path $repoRoot 'host/ubuntu.kvm/modules/Yuruna.Host.psm1') -Force -DisableNameChecking
$guestBinding = Resolve-GuestHostBinding
$networkName  = $guestBinding.NetworkName

# --- REGION: Validate the resolved libvirt network
# See https://yuruna.link/42f52e37-001d
# $networkName was resolved above via Resolve-GuestHostBinding; see the
# .DESCRIPTION network-choice notes for what each mode costs.
if (-not $networkName) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_a32e7c960a5619ec') -ErrorAction Continue
    exit 1
}
if ($networkName -eq 'default') {
    Write-Warning ""
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_00a55c89ffcb04b0')
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_53bfb93c5ec083e3')
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_703158263ed6da77')
    Write-Warning ""
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_5cf83067e8662a8a')
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_b7901bbfe602a61f')
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_cba19cd860e44a28')
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_2c39a46858dd9e79')
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_a8fc864c6160b85c')
    Write-Warning ""
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_d32b2d3c28f9479a')
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_c431836a3783fc70')
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_710fc121edba17d5')
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_bd5a9e331c6b0e59')
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_a127790ebde6e4ff')
    Write-Warning "host/ubuntu.kvm/guest.caching-proxy-service/README.md."
    Write-Warning ""
} else {
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_a2981769678f97b3' -Arguments @{ networkName = "$networkName" })

    # --- REGION: Bridge-uplink preflight
    # See https://yuruna.link/42e220c4-0004
    # Require a physical uplink only for bridge-mode networks; NAT bridges need none.
    $netXml = Invoke-Virsh -VirshArgs @('net-dumpxml', $networkName)
    $isBridgeMode = $false
    $bridgeDev = $null
    foreach ($line in @($netXml)) {
        if ("$line" -match "<forward\s+mode='bridge'") { $isBridgeMode = $true }
        if (-not $bridgeDev -and "$line" -match "<bridge\s+name='([^']+)'") { $bridgeDev = $Matches[1] }
    }
    if ($isBridgeMode -and $bridgeDev) {
        $brifDir = "/sys/class/net/$bridgeDev/brif"
        $uplink = if (Test-Path -LiteralPath $brifDir) {
            @(Get-ChildItem -LiteralPath $brifDir -ErrorAction SilentlyContinue |
              Where-Object { $_.Name -notmatch '^(vnet|tap)\d+$' })
        } else { @() }
        if ($uplink.Count -eq 0) {
            Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_08b96223c1b8497a' -Arguments @{ networkName = "$networkName"; bridgeDev = "$bridgeDev" }) -ErrorAction Continue
            exit 1
        }
    }
}

# --- REGION: Yuruna host coordinates
# See https://yuruna.link/4220a755-001b
# Bake the host-service address reachable through the selected guest network.
$YurunaHostIp = $guestBinding.HostIp
Import-Module (Join-Path $repoRoot 'test/modules/Test.Config.psm1') -Global -Force
Import-Module (Join-Path $repoRoot 'test/modules/Test.Locale.psm1') -Global -Force
$_statusSeed = Get-YurunaHostServiceSeed -RepoRoot $repoRoot -Service Syzygy
$YurunaHostPort = $_statusSeed.Port
$tc = $_statusSeed.Config
$serviceLanguage = Resolve-SeedLanguageTag -Config $tc
# A zot release this host's test.config.yml names in place of the seed's pin,
# for when the pinned release cannot sync the lab's images.
try { $zotOverride = Resolve-CachingProxyZotOverride -Config $tc }
catch { Write-Error $_.Exception.Message -ErrorAction Continue; exit 1 }
# The names the VM answers to besides its addresses, from the same file. Read in
# the plan, while the working proxy is still in place, because a malformed
# vmStart.serviceHostNames entry refuses the build.
Import-Module (Join-Path $repoRoot 'test/modules/Test.ExtensionService.psm1') -DisableNameChecking -Verbose:$false
try { $serviceHostNames = Get-ExtensionServiceHostNameSeed -Config $tc }
catch { Write-Error $_.Exception.Message -ErrorAction Continue; exit 1 }
$allowPseudoLocaleValue = if ($AllowPseudoLocale) { 'true' } else { 'false' }

$virshUri = 'qemu:///system'

# --- REGION: Report seed values baked empty
# The build goes on without them, because the guest can still serve, but it
# reports each one so the Start says the bring-up is degraded instead of clean.
Import-Module (Join-Path $PSScriptRoot '../../modules/Yuruna.SeedMedia.psm1') -Force
if (-not $YurunaHostIp) { Write-SeedDegradation -VMName $VMName -Name 'hostAddress' }

if ($PlanOnly) {
    Write-Output (Format-YurunaOperatorMessage -Key 'host.service_build_plan_accepted' -Arguments @{ vMName = "$VMName" })
    exit 0
}

# --- REGION: Seek the base image
# One cloud image backs every extension service on this host; this VM grows
# its own copy below (host/modules/Yuruna.Image.psm1).
Import-Module -Name (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'modules/Yuruna.Image.psm1') -Force
$baseImageFile = (Get-UbuntuExtensionImageInfo -HostType 'ubuntu.kvm').BaseImageFile

if (-not (Assert-YurunaBaseImage -BaseImageFile $baseImageFile -GuestFolder $PSScriptRoot)) { exit 1 }

Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_d9b89a1cbf294786' -Arguments @{ vMName = "$VMName"; baseImageFile = "$baseImageFile" })
# --- REGION: Base image provenance
# Emit the source URL from a healthy sidecar; warn when provenance is incomplete.
Import-Module (Join-Path $repoRoot 'test/modules/Test.Provenance.psm1') -Force
Write-BaseImageProvenance -BaseImagePath $baseImageFile

# --- REGION: Pool storage replication
# See https://yuruna.link/42f6b05f-0042
# Bake the networkUser credential name, share path, and host id, resolved
# here on the host (networkStorage pool config + vault).
Import-Module (Join-Path $repoRoot 'test/modules/Test.PoolStorage.psm1') -Force
Import-Module (Join-Path $repoRoot 'test/modules/Test.YurunaDir.psm1')   -Force
$ypoolNasCfg = $null
if ($tc) { try { $ypoolNasCfg = Get-YurunaPoolStorageConfig -Config $tc } catch { Write-Verbose "ypool-nas config: $_" } }
$ypoolNasHostId = ''
try { $ypoolNasHostId = [string](Get-YurunaHostId) } catch { $ypoolNasHostId = '' }
if (-not $ypoolNasHostId) { $ypoolNasHostId = 'unknown-host' }
$ypoolNasUser    = if ($ypoolNasCfg) { [string]$ypoolNasCfg.NetworkUser } else { '' }
$ypoolNasNetPath = if ($ypoolNasCfg) { Get-PoolStorageUncPath -Path $ypoolNasCfg.NetworkPath -Style unix } else { '' }
# Refuse to bake a value containing a single quote: it would unbalance the guest's
# single-quoted, sourced /etc/yuruna/ypool-nas.env and could strand the guest's runcmd.
if (($ypoolNasNetPath -match "'") -or ($ypoolNasUser -match "'")) {
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_4f836dfb9d84f4e5')
    $ypoolNasUser = ''; $ypoolNasNetPath = ''
}
# REPLICATE turns on only when pool storage is configured; the NAS password
# is NOT baked -- the config service serves it at runtime (/v1/nas/pool).
$ypoolNasReplicate = if ($ypoolNasCfg -and $ypoolNasUser -and $ypoolNasNetPath) { 'true' } else { 'false' }

# --- REGION: Internal authentication key
# See https://yuruna.link/42f6b05f-0042
# Empty vaultKey means the token is unset: do NOT call Get-Password then (it
# would auto-generate a junk per-host key). 'internal-auth-key' first, then the
# legacy 'lab-auth-token' and 'pool-auth-token' names, so a host enrolled under
# an older logical user rebuilds its proxy with the key the pool already shares.
$internalAuthKey = ''
# A read that THREW is not the same as a vault with no entry: the vault lock
# can time out, and a mint on that path would replace a token the rest of the
# lab still shares. Track the difference so only a completed read that found
# nothing reaches the mint below.
$keyReadFailed = $false
try {
    foreach ($keyLogical in @('internal-auth-key', 'lab-auth-token', 'pool-auth-token')) {
        $paEff = Get-EffectiveUser -LogicalUser $keyLogical
        if ($paEff.vaultKey -and (Test-VaultEntry -VaultKey $paEff.vaultKey)) {
            $internalAuthKey = [string](Get-Password -Username $keyLogical)
            break
        }
    }
} catch {
    $keyReadFailed = $true
    Write-Warning ((Format-YurunaOperatorMessage -Key 'host.operator_7691e5e3206997ff' -Arguments @{ message = "$($_.Exception.Message)" }))
}
# Trim first, then refuse whatever survives. Every reader of the baked file strips
# surrounding whitespace, so a stored value that merely picked up a trailing newline
# is healed here rather than costing the proxy its key. Interior whitespace or a
# quote has no safe reading: it would corrupt the baked key file or the runner's
# bearer header.
$internalAuthKey = $internalAuthKey.Trim()
if ($internalAuthKey -match '[\s''"]') {
    Write-Warning ((Format-YurunaOperatorMessage -Key 'host.operator_714943b9011e0bbd'))
    $internalAuthKey = ''
    $keyReadFailed = $true
}
# See https://yuruna.link/429f3d06-005f
if ([string]::IsNullOrEmpty($internalAuthKey) -and -not $keyReadFailed) {
    $internalAuthKey = [Convert]::ToHexString([System.Security.Cryptography.RandomNumberGenerator]::GetBytes(24)).ToLowerInvariant()
    Import-Module (Join-Path $repoRoot 'test/modules/Test.ConfigServiceSync.psm1') -Global -Force -DisableNameChecking
    # The vault throws when it cannot replace its file; the build then goes on with an
    # EMPTY key, as it does for a store that did not verify, and the warning says why.
    $keyProvision = $null
    try { $keyProvision = Set-InternalAuthKey -Token $internalAuthKey }
    catch { Write-Warning ((Format-YurunaOperatorMessage -Key 'host.proxy_builder_key_store_failed' -Arguments @{ message = "$($_.Exception.Message)" })) }
    if ($null -eq $keyProvision) {
        $internalAuthKey = ''
    } elseif ($keyProvision.ok) {
        # A warning, not a status line: this mint sets the key for the WHOLE lab, and
        # it is silent from every other host's point of view. A pool that was already
        # enrolled against an earlier proxy keeps the old key and reads as
        # "onsite (token mismatch)" on the dashboard from the moment this proxy comes
        # up, with no clue pointing back here.
        Write-Warning ((Format-YurunaOperatorMessage -Key 'host.operator_2098089a9d722ad9' -Arguments @{ vaultKey = "$($keyProvision.vaultKey)" }))
    } else {
        Write-Warning ((Format-YurunaOperatorMessage -Key 'host.operator_641824f231dc3781' -Arguments @{ keyChanged = "$($keyProvision.keyChanged)"; verified = "$($keyProvision.verified)" }))
        $internalAuthKey = ''
    }
}

# --- REGION: Docker Hub pull-through credential
# See https://yuruna.link/42e220c4-0004
# Only use stored Docker Hub credentials; a generated password cannot authenticate.
$dockerHubUsername = ''
$dockerHubToken    = ''
$dockerHubWarned   = $false
try {
    $dhEff = Get-EffectiveUser -LogicalUser 'dockerhub-token'
    if ($dhEff.vaultKey -and (Test-VaultEntry -VaultKey $dhEff.vaultKey)) {
        $dockerHubToken = [string](Get-Password -Username 'dockerhub-token')
        # loginUser falls back to the logical user's own name when the mapping
        # names no account, so that value means "no username configured" rather
        # than a Docker Hub identity.
        if ($dhEff.loginUser -and ($dhEff.loginUser -ne 'dockerhub-token')) {
            $dockerHubUsername = [string]$dhEff.loginUser
        }
    }
} catch {
    Write-Warning ((Format-YurunaOperatorMessage -Key 'host.operator_c8f003fc6b37a1de' -Arguments @{ message = "$($_.Exception.Message)" }))
    $dockerHubWarned = $true
}
# Refuse a value carrying a control character, quote, or backslash: the guest
# stores this pair as JSON. A control character or a bare quote leaves that file
# unparseable, and a backslash is the JSON escape introducer, so a stored
# backslash-n reads back as a newline -- a DIFFERENT secret, presented to Hub on
# every sync in place of the anonymous path that would have been served.
if (($dockerHubUsername -match '[\x00-\x1f\x7f''"\\]') -or ($dockerHubToken -match '[\x00-\x1f\x7f''"\\]')) {
    Write-Warning ((Format-YurunaOperatorMessage -Key 'host.operator_62a464c885f1b62c'))
    $dockerHubUsername = ''
    $dockerHubToken    = ''
    $dockerHubWarned   = $true
}
# The pair travels together or not at all: an account name with no secret (or a
# secret with no account name) authenticates as nobody, which is worse than the
# anonymous path it replaces.
if ((-not $dockerHubUsername) -or (-not $dockerHubToken)) {
    $dockerHubUsername = ''
    $dockerHubToken    = ''
    if (-not $dockerHubWarned) {
        Write-Verbose ("Docker Hub: no complete credential (account name + secret) for logical user 'dockerhub-token' in this host's vault; the cache syncs " +
            "anonymously against a pull budget shared by every guest behind this egress IP. Store the Hub account name as that user's localOsUser and its " +
            "access token in the vault to move the cache onto the account's own budget.")
    }
}

# --- REGION: Config service mTLS materials
# See https://yuruna.link/42f6b05f-0042
# Mint a per-VM client leaf signed by THIS host's Config CA; PEMs are baked
# base64 so they survive the cloud-init write_files block scalar.
Import-Module (Join-Path $repoRoot 'test/modules/Test.ConfigServiceCA.psm1') -Force
$configPort = '8443'
if ($tc -and $tc.configService -and $tc.configService.port) { $configPort = "$($tc.configService.port)" }
$configClientCertB64 = ''
$configClientKeyB64  = ''
$configCaCertB64     = ''
try {
    $clientPem  = New-YurunaConfigClientCertificate -SubjectName $VMName -HostId $ypoolNasHostId
    $utf8NoBom  = [System.Text.UTF8Encoding]::new($false)
    $configClientCertB64 = [Convert]::ToBase64String($utf8NoBom.GetBytes($clientPem.CertificatePem))
    $configClientKeyB64  = [Convert]::ToBase64String($utf8NoBom.GetBytes($clientPem.PrivateKeyPem))
    $configCaCertB64     = [Convert]::ToBase64String($utf8NoBom.GetBytes($clientPem.CaCertificatePem))
} catch {
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_d4180c81874e5196' -Arguments @{ message = "$($_.Exception.Message)" })
}

Import-Module (Join-Path $PSScriptRoot '../modules/Yuruna.Host.psm1') -DisableNameChecking -Verbose:$false
# Preserve a deployed root before replacing the only disk that holds its key.
Import-Module (Join-Path $PSScriptRoot '../../../test/modules/Test.CachingProxyService.psm1') -Global -Force -DisableNameChecking
$bumpCa = Get-YurunaBumpCa -Create -ReadExistingCa {
    if ((Get-VMState -VMName $VMName) -ne 'absent') {
        $existingAddress = Get-VMIp -VMName $VMName
        if (-not $existingAddress) { throw 'bump-ca-migration-address-unavailable: existing proxy preserved' }
        Get-CachingProxyServiceLegacyCa -VMName $VMName -Address $existingAddress
    }
} -Confirm:$false
if (-not $bumpCa) { throw 'bump-ca-unavailable: existing proxy preserved' }

# --- REGION: ssl-bump CA
# The proxy bumps HTTPS with a CA this host keeps across rebuilds, so the
# fingerprint every guest and host pins stays the same; see Get-YurunaBumpCa.
Import-Module (Join-Path $PSScriptRoot '../../../test/modules/Test.CachingProxyService.psm1') -Global -Force
if (-not $bumpCa) { Write-Error (Format-YurunaOperatorMessage -Key 'runner.bump_ca_unavailable') -ErrorAction Continue; exit 1 }
$bumpCaCertB64 = [Convert]::ToBase64String([System.Text.UTF8Encoding]::new($false).GetBytes($bumpCa.CertPem))
$bumpCaKeyB64  = [Convert]::ToBase64String([System.Text.UTF8Encoding]::new($false).GetBytes($bumpCa.KeyPem))

# --- REGION: Dashboard brand identity
# The Grafana dashboards this VM serves name the enlistment that built it --
# the same pair the host's status pages carry in their header. Resolved here
# because the guest is handed built artifacts and never the framework
# repository, so it has no way to answer this for itself.
Import-Module (Join-Path $repoRoot 'test/modules/Test.FrameworkSource.psm1') -Force
$brand = Get-YurunaBrandIdentity -RepoRoot $repoRoot -Config $tc
$gitMirrorSeed = Get-CachingProxyGitMirrorSeedSetting -RepoRoot $repoRoot -Config $tc
# A host that did not build this proxy trusts its CA through this statement,
# signed with the key lab hosts enroll to verify mirror receipts; see
# Resolve-YurunaPinnedProxyCa. No signing key means no statement.
$proxyCaStatement = ConvertTo-YurunaProxyCaStatement -SigningKeyBase64 ([string]$gitMirrorSeed.SigningKeyBase64) -CaPem $bumpCa.CertPem
$proxyCaStatementB64 = [Convert]::ToBase64String([System.Text.UTF8Encoding]::new($false).GetBytes($proxyCaStatement))

# --- REGION: Grafana admin password
# See https://yuruna.link/42f6b05f-0041
# A new password for every build. It is recorded in the vault only after the seed
# that carries it has rendered, so a refused render leaves the record matching the
# previous build's VM.
$grafanaAdminPassword = [Convert]::ToHexString([System.Security.Cryptography.RandomNumberGenerator]::GetBytes(24)).ToLowerInvariant()

# --- REGION: Render user-data / meta-data
# Render user-data from the shared base + KVM overlay (host/vmconfig/
# caching-proxy-service.*). New-CloudInitUserData resolves placeholders with literal
# .Replace(), so values carrying regex-special chars are safe.
Import-Module (Join-Path $repoRoot 'automation/Yuruna.CloudInitTemplate.psm1') -Force
$userData = New-CloudInitUserData `
    -BasePath    $baseUserData `
    -OverlayPath $overlayUserData `
    -RepoRoot    $repoRoot `
    -ServiceVMName $VMName `
    -Replacement @{
        YURUNA_LANGUAGE_PLACEHOLDER = $serviceLanguage
        YURUNA_ALLOW_PSEUDO_LOCALE_PLACEHOLDER = $allowPseudoLocaleValue
        SQUID_CACHE_MEM_PLACEHOLDER    = $SquidCacheMem
        SSH_AUTHORIZED_KEY_PLACEHOLDER = $SshAuthorizedKey
        PASSWORD_PLACEHOLDER           = $AdminPassword
        YURUNA_GRAFANA_ADMIN_PASSWORD_PLACEHOLDER = $grafanaAdminPassword
        YURUNA_SYZYGY_SERVICE_IP_PLACEHOLDER     = $YurunaHostIp
        YURUNA_SYZYGY_SERVICE_PORT_PLACEHOLDER   = $YurunaHostPort
        YPOOL_NAS_REPLICATE_PLACEHOLDER     = $ypoolNasReplicate
        YPOOL_NAS_NETWORK_PATH_PLACEHOLDER  = $ypoolNasNetPath
        YPOOL_NAS_NETWORK_USER_PLACEHOLDER  = $ypoolNasUser
        YPOOL_NAS_HOST_ID_PLACEHOLDER       = $ypoolNasHostId
        INTERNAL_AUTH_KEY_PLACEHOLDER  = $internalAuthKey
        YURUNA_DOCKERHUB_USERNAME_PLACEHOLDER = $dockerHubUsername
        YURUNA_DOCKERHUB_TOKEN_PLACEHOLDER    = $dockerHubToken
        YURUNA_CONFIG_SERVICE_PORT_PLACEHOLDER               = $configPort
        YURUNA_CONFIG_SERVICE_CLIENT_CERT_BASE64_PLACEHOLDER = $configClientCertB64
        YURUNA_CONFIG_SERVICE_CLIENT_KEY_BASE64_PLACEHOLDER  = $configClientKeyB64
        YURUNA_BUMP_CA_CERT_BASE64_PLACEHOLDER               = $bumpCaCertB64
        YURUNA_BUMP_CA_KEY_BASE64_PLACEHOLDER                = $bumpCaKeyB64
        YURUNA_PROXY_CA_STATEMENT_BASE64_PLACEHOLDER = $proxyCaStatementB64
        YURUNA_CONFIG_SERVICE_CA_CERT_BASE64_PLACEHOLDER     = $configCaCertB64
        YURUNA_BRAND_NAME_PLACEHOLDER    = $brand.Name
        YURUNA_BRAND_VERSION_PLACEHOLDER = $brand.Version
        YURUNA_GIT_MIRROR_SIGNING_KEY_BASE64_PLACEHOLDER = $gitMirrorSeed.SigningKeyBase64
        YURUNA_GIT_MIRROR_TOKEN_BASE64_PLACEHOLDER = $gitMirrorSeed.TokenBase64
        YURUNA_GIT_MIRROR_REPOSITORIES_BASE64_PLACEHOLDER = $gitMirrorSeed.RepositoriesBase64
        YURUNA_GIT_MIRROR_REFRESH_SECONDS_PLACEHOLDER = $gitMirrorSeed.RefreshSeconds
        YURUNA_GIT_MIRROR_BUILD_REPOSITORY_PLACEHOLDER = $gitMirrorSeed.BuildRepository
        YURUNA_GIT_MIRROR_BUILD_COMMIT_PLACEHOLDER = $gitMirrorSeed.BuildCommit
        YURUNA_ZOT_OVERRIDE_VERSION_PLACEHOLDER = $zotOverride.Version
        YURUNA_ZOT_OVERRIDE_SHA256_PLACEHOLDER  = $zotOverride.Sha256
        YURUNA_SERVICE_HOST_NAMES_PLACEHOLDER   = $serviceHostNames
    } `
    -AllowedUnresolved 'AGGREGATOR_BASE_PLACEHOLDER' `
    -Confirm:$false
$metaData = ConvertTo-CloudInitServiceSeed -TemplateContent (Get-Content -Raw -LiteralPath $metaDataTemplate) -VMName $VMName
# Recorded before this builder removes the old VM, so a failed write ends the
# build first. Run on its own, the builder then leaves that VM running;
# test/service/Start-CachingProxyServiceVM.ps1 has already removed it in its
# Step 1, before the builder runs. -ErrorAction Stop because the vault module
# does not see this script's preference when the builder runs in-process. The
# vault keeps the value this replaces as previousPassword.
Set-Password -Username 'caching-proxy-grafana-admin' -NewPassword $grafanaAdminPassword -ErrorAction Stop

# --- REGION: Remove existing VM
# See https://yuruna.link/42e220c4-0004
# Runs after the plan, the base image and the rendered seed are confirmed,
# so a refused input or a failed fetch never destroys a working VM.
Import-Module (Join-Path $PSScriptRoot '../modules/Yuruna.Host.psm1') -DisableNameChecking -Verbose:$false

$virshUri = 'qemu:///system'
Remove-KvmDomainDefinition -VMName $VMName -Confirm:$false

# --- REGION: Create copies and files for VM
$vmDir   = Join-Path $HOME "yuruna/vms/$VMName"
$diskImg = Join-Path $vmDir "$VMName.qcow2"
$seedImg = Join-Path $vmDir 'seed.iso'
New-Item -ItemType Directory -Force -Path $vmDir | Out-Null

# --- REGION: Copy base image -> per-VM disk
# See https://yuruna.link/42e220c4-0004
# Copy the base image: a persistent VM cannot depend on a backing file that rotates.
if (Test-Path -LiteralPath $diskImg) { Remove-Item -Force -LiteralPath $diskImg }
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_8531557fc4c0c787')
# `cp --sparse=always` preserves qcow2 hole semantics on ext4/btrfs/xfs.
# The cloud image is mostly empty; cp WITHOUT --sparse=always would fully
# allocate every hole in it.
& /bin/cp --sparse=always -- $baseImageFile $diskImg
if ($LASTEXITCODE -ne 0) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_a61a7d21cdb5e750' -Arguments @{ baseImageFile = "$baseImageFile"; diskImg = "$diskImg" }) -ErrorAction Continue
    exit 1
}

# --- REGION: Grow the per-VM disk to 512 GB
# See https://yuruna.link/42e220c4-0004
# Keep enough virtual capacity for the Squid cache and OS/log headroom.
if (-not (Expand-ExtensionVmDisk -Path $diskImg -SizeBytes 512GB -Format 'qcow2')) {
    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_c3812246baa50ef9' -Arguments @{ diskImg = "$diskImg" }) -ErrorAction Continue
    exit 1
}

# --- REGION: Stage the cloud-init seed directory
# The seed carries the admin password. It is staged in a private (0700)
# workspace beside the disk and published as an owner-only image, and the
# finally below removes the workspace on every exit, a failed build included.
Import-Module (Join-Path $PSScriptRoot '../../modules/Yuruna.SeedMedia.psm1') -Force
$seedWorkspace = $null
try {
    $seedWorkspace = New-SeedMediaWorkspace -ParentPath $vmDir
    $seedDir = $seedWorkspace.Source

    Set-Content -LiteralPath (Join-Path $seedDir 'user-data') -Value $userData -NoNewline
    Set-Content -LiteralPath (Join-Path $seedDir 'meta-data') -Value $metaData -NoNewline
    # --- REGION: https://yuruna.link/4220a755-000b
    Copy-Item -Path (Join-Path $repoRoot 'host/vmconfig/guest-dhcp.network-config') `
        -Destination (Join-Path $seedDir 'network-config')

    # --- REGION: Generate cloud-init seed ISO
    & genisoimage -output $seedWorkspace.Image -volid cidata -joliet -rock `
        (Join-Path $seedDir 'user-data') (Join-Path $seedDir 'meta-data') `
        (Join-Path $seedDir 'network-config') 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_3d53fa1f73f89fed' -Arguments @{ lASTEXITCODE = "$LASTEXITCODE" }) -ErrorAction Continue
        exit 1
    }

    Publish-SeedMediaImage -Workspace $seedWorkspace -Path $seedImg -Confirm:$false

    # Surface credentials BEFORE the long VM-create/boot/cloud-init wait.
    # If anything in those 20-35 minutes fails (cloud-init stall, apt rate-
    # limit, yuruna.conf parse error), the operator needs to console-login
    # via virt-viewer -- without the password they'd have to dig seed.iso
    # off disk. The final "ready" banner reprints the same credentials.
    Write-Output ""
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_988e727e609d9616')
    Write-Output "  user:     caching-proxy-service-admin"
    Write-Output "  password: $PasswordFile"
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_fa07a6efcd13635f')
    Write-Output "    virt-viewer --connect $virshUri $VMName"
    Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_095582e0ec3b9dc8')
    Write-Output ""

    # --- REGION: Create and configure the libvirt domain
    if (-not (New-KvmServiceDomain -VMName $VMName -DiskPath $diskImg -SeedPath $seedImg -NetworkName $networkName -MemoryMb $MemoryMb -MacAddress $MacAddress -Confirm:$false)) { exit 1 }

} finally {
    # --- REGION: Clean up temporary files
    Remove-SeedMediaWorkspace -Workspace $seedWorkspace -Confirm:$false
}

# --- REGION: Wait for VM IP
# See https://yuruna.link/42e220c4-0004
# Bridged discovery can require the first-boot guest-agent installation, not just DHCP.
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_2c8ff2df499f232c')
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_9e6aad8fd131bdbe')
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_e6346c74a10ae90e')

# --- REGION: https://yuruna.link/42e220c4-0004
# Use shared address discovery to reject loopback and link-local agent rows.
$cacheIp = $null
$maxIterations = 240  # 240 * 5s = 20 minutes
$startTime = Get-Date
$baselineSizeMB = [math]::Round((Get-Item $diskImg).Length / 1MB, 0)

for ($i = 0; $i -lt $maxIterations; $i++) {
    $cacheIp = Get-VMIp -VMName $VMName
    if ($cacheIp) { break }
    Start-Sleep -Seconds 5

    # Print a one-line status every 6 iterations (30 s) so the operator
    # can see apt is making progress even before the network comes up.
    # Disk growth is the reliable apt-busy signal.
    if (($i % 6) -eq 5) {
        $elapsed = [int]((Get-Date) - $startTime).TotalSeconds
        $sizeMB  = [math]::Round((Get-Item $diskImg).Length / 1MB, 0)
        $deltaMB = $sizeMB - $baselineSizeMB
        $min     = [int][math]::Floor($elapsed / 60)
        $sec     = [int]($elapsed % 60)
        $totalMinutes = [int][math]::Floor($maxIterations * 5 / 60)
        Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_ab6af692ee9143e8' -FormatValues ($min, $sec, $totalMinutes, $sizeMB, $deltaMB) -FormatBindings @{ min = '0:D2'; sec = '1:D2'; totalMinutes = '2'; sizeMB = '3'; deltaMB = '4' })
    }
}

if (-not $cacheIp) {
    $detail = @"

========
ERROR: caching-proxy-service VM '$VMName' did not obtain an IP address within 20 minutes.
========

The VM is running but virsh domifaddr (sources: lease, agent, arp) all
returned empty. Exiting with failure so guest installs won't silently
fall back to direct CDN access and 429.

If the VM is on the 'yuruna-external' bridge and the upstream AP is
Wi-Fi: some access points refuse to forward the cache VM's DHCP request
(MAC-based AP isolation). Use a wired connection, or fall back to the
NAT 'default' network by undefining 'yuruna-external' before re-running
this script.

Accessing the VM for debugging:
  * Console:  virt-viewer --connect $virshUri $VMName
              login:    caching-proxy-service-admin
              password: $PasswordFile
              (cloud-init sets it from user-data; does NOT expire.)

Diagnostic steps inside the VM:
  1. Check network:          ip -br a   # should show ens* with an IPv4
  2. Check cloud-init:       cloud-init status --long
  3. Check squid:            systemctl status squid
  4. Check guest agent:      systemctl status qemu-guest-agent
  5. View cloud-init logs:   sudo journalctl -u cloud-init -n 200

If cloud-init is still running (package install is slow or the mirror
is throttled), re-run New-VM.ps1 after it finishes -- the script is
idempotent and will rebuild the VM cleanly.
========
"@
    Write-Output $detail
    exit 1
}

Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_9e2d9646b0f0ef93' -Arguments @{ cacheIp = "$cacheIp" })
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_9fd4cfcb4f9f1fd3')
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_4ace8c3ff53c8f23')
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_d5a3fa645b8d4936')
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_6a2d68f7c8f9b5ed')
Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_a7dbfa1fdd6ae717')

$portMaxIterations = 360  # 360 * 2.5s = 15 minutes
$portStartTime = Get-Date

for ($i = 0; $i -lt $portMaxIterations; $i++) {
    $tcp = New-Object System.Net.Sockets.TcpClient
    try {
        $async = $tcp.BeginConnect($cacheIp, 3128, $null, $null)
        if ($async.AsyncWaitHandle.WaitOne(500, $false) -and $tcp.Connected) {
            $tcp.EndConnect($async) | Out-Null
            $tcp.Close()
            Write-Output ""
            Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_4535de8a13b4592f')
            Write-Output "  VM:        $VMName"
            Write-Output "  IP:        $cacheIp"
            Write-Output "  Network:   $networkName"
            Write-Output "  Proxy:     http://${cacheIp}:3128"
            Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_1043864cdd7a3dc7')
            Write-Output "  Grafana:   http://${cacheIp}:3000"
            Write-Output ""
            Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_a19074ac4867746e')
            Write-Output "    user:     caching-proxy-service-admin"
            Write-Output "    password: $PasswordFile"
            Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_a9dbdd1577bb8c0e')
            Write-Output ""
            Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_53cb004a6b8ce8fe')
            Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_34f70e922875bd84')
            Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_ecb97e42bf6353fc')
            Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_a3e88d164570394c')
            Write-Output ""
            Write-Output ((Format-YurunaOperatorMessage -Key 'host.operator_ac9a237901fc8f7d').Replace("`n", [Environment]::NewLine))
            # squid answers long before zot is installed, and a zot release that cannot
            # sync the lab's images would otherwise surface only in the first Kubernetes
            # guest. The cache tests its own release; this waits for that verdict.
            Write-Output ''
            $zotCheck = Wait-CachingProxyZotSelfTest -CacheIp $cacheIp -InformationAction Continue
            # A verdict other than PASS is a warning, so it stays on screen when the
            # start hides this builder's narration.
            foreach ($line in $zotCheck.Lines) { if ($zotCheck.Level -eq 'PASS') { Write-Output $line } else { Write-Warning $line } }
            exit $zotCheck.ExitCode
        }
    } catch {
        Write-Verbose "squid :3128 probe failed (will retry): $($_.Exception.Message)"
    } finally {
        $tcp.Close()
    }

    # Print a one-line status every ~30 s (~12 iterations of 2.5 s) -- see
    # the rationale on the IP-wait loop above. The probe itself takes
    # up to 0.5 s blocking on BeginConnect + 2 s Start-Sleep below.
    if (($i % 12) -eq 11) {
        $elapsed = [int]((Get-Date) - $portStartTime).TotalSeconds
        $sizeMB  = [math]::Round((Get-Item $diskImg).Length / 1MB, 0)
        $deltaMB = $sizeMB - $baselineSizeMB
        $min     = [int][math]::Floor($elapsed / 60)
        $sec     = [int]($elapsed % 60)
        $totalMinutes = 15
        Write-Output (Format-YurunaOperatorMessage -Key 'host.operator_36df4ca1dba64b69' -FormatValues ($min, $sec, $totalMinutes, $sizeMB, $deltaMB) -FormatBindings @{ min = '0:D2'; sec = '1:D2'; totalMinutes = '2'; sizeMB = '3'; deltaMB = '4' })
    }

    Start-Sleep -Seconds 2
}
$detail = @"

========
ERROR: squid did not start listening on :3128 within 15 minutes.
  Cache IP probed: $cacheIp
========

The VM is running and has an IP, but port 3128 never accepted a TCP
connection. Exiting with failure so subsequent guest installs can't
silently fall back to direct CDN access and hit 429 rate limits.

Accessing the VM for debugging:
  * Console:  virt-viewer --connect $virshUri $VMName
              login:    caching-proxy-service-admin
              password: $PasswordFile
              (cloud-init sets it from user-data; does NOT expire.)
  * SSH:      ssh caching-proxy-service-admin@$cacheIp
              (uses the yuruna harness key at test/status/ssh/yuruna_ed25519 --
               same key the Ubuntu Server guest uses; passwordless)

=== Step 1: find the actual apt / cloud-init error ===
'cloud-init status --long' only SHOWS the fact that something failed;
the REAL error is in the output log. Run this first -- it's the single
most useful diagnostic:

  sudo grep -E 'E:|429 |Hash Sum|Failed to fetch|Unable to locate|Exit code' /var/log/cloud-init-output.log | head -40

Or dump the whole tail:

  sudo tail -n 300 /var/log/cloud-init-output.log

Common patterns you'll see there:
  * '429 Too Many Requests'    -> Ubuntu's CDN is rate-limiting this
                                  host's public IP. Wait 15-30 min and
                                  re-run New-VM.ps1 (idempotent -- it
                                  rebuilds the VM cleanly).
  * 'Unable to locate package' -> a package name changed on the mirror;
                                  report the specific name so it can be
                                  fixed in host/vmconfig/caching-proxy-service.base.user-data.
  * 'Could not resolve'        -> DNS broken inside the VM. Check
                                  'resolvectl status' and netplan config.

=== Step 2: deeper diagnostics (only if step 1 is inconclusive) ===
  systemctl status squid                # 'could not be found' = install failed
  ss -ltn 'sport = :3128'               # port bound? who's listening?
  sudo ufw status ; sudo iptables -L -n # guest-side firewall
  ip -br a                              # IP matches $cacheIp ?

Recovery options:
  * Retry:   re-run New-VM.ps1 (idempotent rebuild).
  * Manual:  ssh in, fix (e.g. wait for rate-limit, then
             'sudo cloud-init clean --logs && sudo cloud-init init').
  * Probe:   nc -z -w 3 $cacheIp 3128
========
"@
Write-Output $detail
exit 1
