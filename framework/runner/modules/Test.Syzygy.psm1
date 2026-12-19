<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42823366-4b3c-48fb-9b30-61a984578adc
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna lab Syzygy service VM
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

Import-Module (Join-Path $PSScriptRoot 'Test.HostBootstrap.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Test.HostContract.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Test.ServiceCensus.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Common.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Configuration.psm1') -DisableNameChecking

$script:SyzygyStopScripts = [ordered]@{
    'download-agent' = 'Stop-DownloadAgentVM.ps1'
    'pool-control'   = 'Stop-PoolControlVM.ps1'
    'stash'          = 'Stop-StashVM.ps1'
    'caching-proxy'  = 'Stop-CacheVM.ps1'
}

# The host platform word in a Syzygy name. These are the words the lab folders use.
$script:SyzygyHostPlatformWord = @{
    'host.macos.utm'       = 'macos'
    'host.windows.hyper-v' = 'windows'
    'host.ubuntu.kvm'      = 'ubuntu'
}

function Get-SyzygyPrimaryIP {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$HostPlatform)

    try {
        [void](Initialize-YurunaHost -RepoRoot $RepoRoot -HostPlatform $HostPlatform)
        # Get-BestHostIP follows the LAN-facing host address. The address a
        # guest uses to reach its own host can be a shared NAT gateway.
        return Get-BestHostIP -ErrorAction Stop
    } catch {
        Write-Verbose "Syzygy host driver address lookup failed: $($_.Exception.Message)"
    }
}

function Get-SyzygyInterfaceIP {
    [CmdletBinding()]
    [OutputType([Net.IPAddress])]
    param()

    try {
        $networks = foreach ($adapter in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($adapter.OperationalStatus -ne 'Up' -or $adapter.NetworkInterfaceType -in 'Loopback', 'Tunnel') { continue }
            # Host-only networks commonly assign the same private gateway to
            # every builder. External bridges still count as LAN interfaces.
            if ($adapter.Name -match '^(virbr|vmnet|docker\d+$|vEthernet \((?:Default Switch|WSL)\b)') { continue }
            $properties = $adapter.GetIPProperties()
            $hasGateway = $properties.GatewayAddresses.Count -gt 0
            # UTM's vmnet-shared interfaces use bridge100 and higher, with
            # no default route. The host's physical LAN may be IPv6-only.
            if ($IsMacOS -and -not $hasGateway -and $adapter.Name -match '^bridge1\d{2}$') { continue }
            [pscustomobject]@{ HasGateway = $hasGateway; Address = $properties.UnicastAddresses.Address }
        }
        $networks | Sort-Object HasGateway -Descending -Stable | ForEach-Object Address
    } catch {
        Write-Verbose "Syzygy host interface address lookup failed: $($_.Exception.Message)"
    }
}

function Test-SyzygyLanIP {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Net.IPAddress]$Address)

    if (-not $Address -or [Net.IPAddress]::IsLoopback($Address)) { return $false }
    if ($Address.AddressFamily -eq 'InterNetwork') {
        $octets = $Address.GetAddressBytes()
        return ($octets[0] -gt 0 -and $octets[0] -lt 224 -and -not ($octets[0] -eq 169 -and $octets[1] -eq 254))
    }
    return (-not ($Address.Equals([Net.IPAddress]::IPv6Any) -or $Address.IsIPv6LinkLocal -or
        $Address.IsIPv6Multicast -or $Address.IsIPv4MappedToIPv6))
}

function Get-SyzygyAddressSuffix {
    <#
    .SYNOPSIS
        Resolve the suffix that Syzygy names take from this host's LAN address.
    .DESCRIPTION
        Prefer IPv4 and use its final octet in decimal. On an IPv6-only host,
        use the final hextet in lowercase hexadecimal without leading zeros.
        Resolve the address each run so the names follow a change to the host
        address. The names do not determine how the guests get their leases.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$HostPlatform)

    $address = $null
    $primary = Get-SyzygyPrimaryIP -RepoRoot $RepoRoot -HostPlatform $HostPlatform
    if (-not [Net.IPAddress]::TryParse($primary, [ref]$address) -or -not (Test-SyzygyLanIP -Address $address)) {
        $candidates = @(Get-SyzygyInterfaceIP | Where-Object { Test-SyzygyLanIP -Address $_ })
        $address = $candidates | Where-Object AddressFamily -EQ 'InterNetwork' | Select-Object -First 1
        if (-not $address -and $candidates.Count) { $address = $candidates[0] }
    }
    if (-not $address) {
        throw 'Could not find a LAN IPv4 or IPv6 address for the Syzygy service VM names. Connect this host to the lab network and rerun the command.'
    }

    $bytes = $address.GetAddressBytes()
    if ($address.AddressFamily -eq 'InterNetwork') { return [string]$bytes[-1] }
    return ('{0:x}' -f (([int]$bytes[-2] -shl 8) -bor $bytes[-1]))
}

function Get-SyzygyServiceVMName {
    <#
    .SYNOPSIS
        Resolve the four Syzygy service VM names from this host's LAN address.
    .DESCRIPTION
        Each name is yuruna-<service>-<suffix>, with the suffix that
        Get-SyzygyAddressSuffix resolves.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$HostPlatform)

    $suffix = Get-SyzygyAddressSuffix -RepoRoot $RepoRoot -HostPlatform $HostPlatform
    $names = @{}
    foreach ($key in $script:SyzygyStopScripts.Keys) { $names[$key] = "yuruna-$key-$suffix" }
    return $names
}

function Get-SyzygyName {
    <#
    .SYNOPSIS
        Resolve this host's Syzygy name, syzygy-<host platform>-<suffix>.
    .DESCRIPTION
        The host platform is macos, windows or ubuntu, and the suffix is the one the
        service VM names carry. The name is also the ID of the pool that
        Start-Syzygy.ps1 and setup's Lab mode create, and that pool-control
        reports as the pool a joining host is added to.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$HostPlatform)

    $word = $script:SyzygyHostPlatformWord[$HostPlatform]
    if (-not $word) { throw "No Syzygy name is defined for host platform '$HostPlatform'." }
    return "syzygy-$word-$(Get-SyzygyAddressSuffix -RepoRoot $RepoRoot -HostPlatform $HostPlatform)"
}

function Test-SyzygyServiceVMForRole {
    <# .SYNOPSIS
        Match the exact address-suffixed VM name for a Syzygy role.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Key, [AllowEmptyString()][string]$VMName)

    return $VMName -cmatch ('\Ayuruna-' + [regex]::Escape($Key) + '-[0-9a-f]{1,4}\z')
}

function Get-SyzygyServiceVMStopTarget {
    <#
    .SYNOPSIS
        Read the recorded Syzygy VM names in reverse startup order.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$RepoRoot)

    $runtimeDir = if ($env:YURUNA_RUNTIME_DIR) { $env:YURUNA_RUNTIME_DIR } else { Join-Path $RepoRoot 'data/runtime' }
    $identity = Get-YurunaServiceVMIdentitySet -RuntimeDir $runtimeDir
    foreach ($key in $script:SyzygyStopScripts.Keys) {
        $row = $identity.Rows | Where-Object Key -CEQ $key | Select-Object -First 1
        $name = [string]$row.VMName
        # Reuse the recorded name after an address change. Keep the individual
        # stop script's default when no Syzygy VM is recorded for this role.
        [pscustomobject]@{
            Key = $key
            StopScript = $script:SyzygyStopScripts[$key]
            VMName = if ($row.HostingMode -eq 'vm' -and (Test-SyzygyServiceVMForRole -Key $key -VMName $name)) { $name } else { '' }
        }
    }
}

function Get-SyzygyActiveServiceVM {
    <#
    .SYNOPSIS
        Find the registered local Syzygy guests that can still hold lab storage.
    .DESCRIPTION
        Local hypervisor inventory supplies the names even when a deployment
        marker refers to a different address. Paused and transitional guests
        can still hold open files. If the provider cannot account for a
        matching VM, throw before the caller changes storage.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$HostPlatform)

    try {
        [void](Initialize-YurunaHost -RepoRoot $RepoRoot -HostPlatform $HostPlatform)
        $names = @(Get-VMName -ErrorAction Stop | Sort-Object -CaseSensitive -Unique)
    } catch {
        throw "Could not read the local Syzygy VM inventory. $($_.Exception.Message)"
    }
    $targets = foreach ($key in $script:SyzygyStopScripts.Keys) {
        foreach ($name in $names) {
            if (-not (Test-SyzygyServiceVMForRole -Key $key -VMName $name)) { continue }
            # The normalized state folds paused and suspended into stopped
            # on some hosts even while the guest can still hold NAS handles.
            $observation = Get-VMPlatformState -VMName $name
            $state = [string]$observation.state
            if ($state -in 'absent', 'stopped', 'off', 'offcritical', 'saved', 'shut off', 'crashed') { continue }
            $activeState = $state -replace 'critical$', ''
            if ($activeState -notin 'started', 'running', 'paused', 'suspended', 'saving', 'fastsaving', 'starting', 'stopping',
                'pausing', 'resuming', 'reset', 'resetting', 'in shutdown', 'idle', 'blocked', 'pmsuspended') {
                throw "Could not determine whether local Syzygy VM '$name' is active (state '$state'). $($observation.reason)"
            }
            [pscustomobject]@{ Key = $key; StopScript = $script:SyzygyStopScripts[$key]; VMName = $name; State = $state }
        }
    }
    return $targets
}

function Remove-SyzygyServiceVM {
    <#
    .SYNOPSIS
        Run the existing service teardown scripts for the given Syzygy targets.
    .DESCRIPTION
        Forward the caller's common parameters to each service script. Attempt
        every target in order and report any failures before the caller can
        proceed to storage removal.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Each removal script handles ShouldProcess with the forwarded caller options.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Target,
        [hashtable]$StopParameters = @{}
    )

    $serviceDirectory = Join-Path $RepoRoot 'operate/service'
    $failed = [Collections.Generic.List[string]]::new()
    foreach ($deployment in $Target) {
        $parameters = @{} + $StopParameters
        if ($deployment.VMName) { $parameters.VMName = $deployment.VMName }
        $label = if ($deployment.VMName) { $deployment.VMName } else { $deployment.Key }
        try {
            & (Join-Path $serviceDirectory $deployment.StopScript) @parameters
            if (-not $?) { $failed.Add($label) }
        } catch {
            $failed.Add("$label ($($_.Exception.Message))")
        }
    }
    if ($failed.Count) { throw "Could not stop the Syzygy service VMs $($failed -join ', ')." }
}

function Stop-SyzygyLocalService {
    <#
    .SYNOPSIS
        Stop the config, Syzygy and host services a Syzygy start left running.
    .DESCRIPTION
        Start-Syzygy.ps1 starts the Syzygy service and the caching proxy start
        starts the configuration service. The host service is stopped too, because a
        host service started from the same checkout keeps it busy the same way.
        All are detached processes of the checkout: they hold their logs in its
        runtime directory and the working directory they inherited, and
        Windows refuses to delete or rename a checkout while they run. Call
        this only after every service VM stopped, because the VMs read their
        NAS credentials from the configuration service. A later cycle can
        start the host service when enabled. The caching proxy owns configuration
        service startup.

        The host service's host address beacon exits on its own once the
        service is gone. Wait a bounded time for it to release its lock and
        warn when it still holds it. A declined or previewed stop leaves the
        host service recorded, so there is nothing to wait for.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Each service stop script owns its confirmation and receives the forwarded common parameters.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [hashtable]$StopParameters = @{},
        [int]$BeaconWaitSeconds = 60
    )

    $serviceDirectory = Join-Path $RepoRoot 'operate/service'
    $failed = [Collections.Generic.List[string]]::new()
    foreach ($service in @(@('Stop-ConfigurationService.ps1', 'configuration service'), @('Stop-SyzygyService.ps1', 'Syzygy service'),
            @('Stop-HostService.ps1', 'host service'))) {
        try {
            & (Join-Path $serviceDirectory $service[0]) @StopParameters
            if (-not $?) { $failed.Add($service[1]) }
        } catch {
            $failed.Add("$($service[1]) ($($_.Exception.Message))")
        }
    }
    if ($failed.Count) { throw "Could not stop the host $($failed -join ', ')." }

    $runtimeDirectory = if ($env:YURUNA_RUNTIME_DIR) { $env:YURUNA_RUNTIME_DIR } else { Join-Path $RepoRoot 'data/runtime' }
    if ($StopParameters['WhatIf'] -or (Test-Path -LiteralPath (Join-Path $runtimeDirectory 'server.pid'))) { return }
    $lockPath = Join-Path $runtimeDirectory 'hostaddress.beacon.lock'
    $deadline = [DateTime]::UtcNow.AddSeconds($BeaconWaitSeconds)
    while (Test-Path -LiteralPath $lockPath) {
        try {
            [IO.File]::Open($lockPath, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::None).Dispose()
            return
        } catch {
            Write-Verbose "The host address beacon still holds '$lockPath': $($_.Exception.Message)"
        }
        if ([DateTime]::UtcNow -ge $deadline) {
            Write-Warning "The host address beacon still holds '$lockPath' $BeaconWaitSeconds seconds after the host service stopped. It exits after its current pass; if it does not, end the PowerShell process running Start-HostAddressBeacon.ps1."
            return
        }
        Start-Sleep -Milliseconds 500
    }
}

function Get-SyzygyStorageBinding {
    <#
    .SYNOPSIS
        Compare namespaced storage settings with those used by the last successful start.
    .DESCRIPTION
        Guests keep storage coordinates in their boot seed. The deployment record
        also detects changes configured by Update-Syzygy before its unattended start,
        or a start that failed before all guests switched to the new storage.
    .PARAMETER Config
        A configuration snapshot already read by the caller. Compare the binding
        against the same settings used to select the storage targets.
    .PARAMETER Images
        Compare the images binding used only by the download agent VM.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Collections.IDictionary]$Config,
        [switch]$Images
    )

    if (-not $PSBoundParameters.ContainsKey('Config')) {
        $configPath = Get-YurunaConfigPath -ID test-config -RepoRoot $RepoRoot
        if (-not (Test-Path -LiteralPath $configPath)) { return }
        $Config = Get-YurunaConfigContent -ID test-config -RepoRoot $RepoRoot -Path $configPath -NoCache
    }
    $storage = if ($Config) { $Config['networkStorage'] }
    if ($storage -isnot [Collections.IDictionary] -or -not $storage['labFolder']) { return }
    if ($Images -and -not $storage['imageStorageNetworkPath']) { return }
    $coordinates = if ($Images) {
        $limit = if ($storage.Contains('downloadHeadStartSeconds')) { [string]$storage['downloadHeadStartSeconds'] } else { '10800' }
        @([string]$storage['labStorageRoot'], [string]$storage['imageStorageNetworkPath'], [string]$storage['imageStorageSmbAccount'], $limit)
    } else {
        foreach ($key in 'labFolder', 'labStorageRoot', 'poolStorageNetworkPath', 'poolStorageSmbAccount', 'stashStorageNetworkPath', 'stashStorageSmbAccount') {
            [string]$storage[$key]
        }
    }
    $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject @($coordinates) -Compress))
    $fingerprint = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
    $runtimeDir = if ($env:YURUNA_RUNTIME_DIR) { $env:YURUNA_RUNTIME_DIR } else { Join-Path $RepoRoot 'data/runtime' }
    $name = if ($Images) { 'syzygy-images-storage-binding.txt' } else { 'syzygy-storage-binding.txt' }
    $path = Join-Path $runtimeDir $name
    $recorded = Test-Path -LiteralPath $path
    $previous = if ($recorded) { Get-Content -LiteralPath $path -Raw -ErrorAction Stop }
    [pscustomobject]@{ Path = $path; Fingerprint = $fingerprint; Recorded = $recorded; Rebuild = ($previous -cne $fingerprint); Images = $Images.IsPresent }
}

function Save-SyzygyStorageBinding {
    <#
    .SYNOPSIS
        Record the storage settings after the new guests mount their shares successfully.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][pscustomobject]$Binding)

    $current = Get-SyzygyStorageBinding -RepoRoot $RepoRoot -Images:([bool]$Binding.Images)
    if (-not $current -or $current.Fingerprint -cne $Binding.Fingerprint) {
        Write-Warning 'Lab storage changed during startup. Run Start-Syzygy.ps1 again to apply the current settings.'
        return
    }
    if (-not $PSCmdlet.ShouldProcess($current.Path, 'Record the Syzygy storage used by the running guests')) { return }
    Import-Module (Join-Path $PSScriptRoot 'Test.StateFile.psm1') -DisableNameChecking -Verbose:$false
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $current.Path))
    [void](Write-YurunaStateFile -Path $current.Path -Content $current.Fingerprint -WarnOnFailure -Confirm:$false)
}

function Invoke-SyzygyGitHubUserRequest {
    <#
    .SYNOPSIS
        Ask GitHub who a token belongs to.
    .DESCRIPTION
        The one network call of the token check, apart so a test replaces it.
        The token goes only in the Authorization header, never in the URL.
    .OUTPUTS
        [pscustomobject] StatusCode and Content.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Token, [int]$TimeoutSeconds = 15)
    $response = Invoke-WebRequest -Uri 'https://api.github.com/user' -TimeoutSec $TimeoutSeconds -SkipHttpErrorCheck -ErrorAction Stop -Headers @{
        Authorization          = "Bearer $Token"
        Accept                 = 'application/vnd.github+json'
        'X-GitHub-Api-Version' = '2022-11-28'
        'User-Agent'           = 'yuruna-syzygy'
    }
    return [pscustomobject]@{ StatusCode = [int]$response.StatusCode; Content = [string]$response.Content }
}

function Get-SyzygyGitHubTokenState {
    <#
    .SYNOPSIS
        Whether GitHub accepts a token, as valid, invalid or unknown.
    .DESCRIPTION
        At start the Syzygy does not know which repositories the token will
        read, so it checks only that GitHub accepts it. Only a 401 proves a
        token invalid. A network failure, a rate limit or any other answer
        says nothing about the token and reads unknown, so a lab without
        Internet access still starts.
    .OUTPUTS
        [pscustomobject] State (valid, invalid or unknown), Login and Detail.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Token)
    try {
        $answer = Invoke-SyzygyGitHubUserRequest -Token $Token
    } catch {
        return [pscustomobject]@{ State = 'unknown'; Login = ''; Detail = "GitHub did not answer: $($_.Exception.Message)" }
    }
    switch ($answer.StatusCode) {
        200 {
            $login = ''
            try { $login = [string](($answer.Content | ConvertFrom-Json -ErrorAction Stop).login) } catch { $login = '' }
            return [pscustomobject]@{ State = 'valid'; Login = $login; Detail = 'GitHub accepted it' }
        }
        401 { return [pscustomobject]@{ State = 'invalid'; Login = ''; Detail = 'GitHub answered 401 Unauthorized' } }
        default { return [pscustomobject]@{ State = 'unknown'; Login = ''; Detail = "GitHub answered HTTP $($answer.StatusCode)" } }
    }
}

function Read-SyzygySecretText {
    <#
    .SYNOPSIS
        Read a secret from the console without echoing it; empty when none was typed.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Prompt)
    # Nobody to answer reads as nothing typed, the answer that changes nothing.
    if (-not (Test-YurunaCanPrompt)) { return '' }
    $secure = Read-Host -Prompt $Prompt -AsSecureString
    if ($null -eq $secure) { return '' }
    $buffer = [IntPtr]::Zero
    try {
        $buffer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        return [string][Runtime.InteropServices.Marshal]::PtrToStringBSTR($buffer)
    } finally {
        if ($buffer -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($buffer) }
        $secure.Dispose()
    }
}

function Read-SyzygyInvalidTokenChoice {
    <#
    .SYNOPSIS
        Ask what to do with a token GitHub refused: 1 enter a new one,
        2 remove it and continue without one, 3 stop (the default).
    .DESCRIPTION
        Removing deletes a stored credential, so it also needs the
        confirmation word; any other answer there stops.
    .OUTPUTS
        [string] replace, remove or stop.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Question, [Parameter(Mandatory)][string]$Where)
    # Nobody to answer takes the default, which stops.
    if (-not (Test-YurunaCanPrompt)) { return 'stop' }
    $choice = Read-YurunaChoice -Question $Question -Default 3 -Option @(
        'Enter a new token',
        'Remove it and continue without one',
        'Stop')
    if ($choice -eq 1) { return 'replace' }
    if ($choice -eq 2) {
        if (Read-YurunaYesNo -Question "Remove the token from ${Where}?" -Destructive) { return 'remove' }
    }
    return 'stop'
}

function Set-SyzygyGitHubToken {
    <#
    .SYNOPSIS
        Store a GitHub token in the vault and write its reference to test.config.yml.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Read inside the configuration lock action.')]
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [AllowEmptyString()][string]$Token,
        [string]$RepoRoot = (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))
    )
    if (-not $PSCmdlet.ShouldProcess($ConfigPath, 'Write repositories.gitHubToken')) { return $false }
    $key = 'repositories.gitHubToken'
    return Use-YurunaConfigLock -ID test-config -Path $ConfigPath -RepoRoot $RepoRoot -RequireLock -Action {
        $document = Get-YurunaConfigDocument -ID test-config -Path $ConfigPath -RepoRoot $RepoRoot
        $repositories = $document.Content['repositories']
        if ($null -ne $repositories -and $repositories -isnot [Collections.IDictionary]) {
            throw 'config-key-invalid: repositories is not a mapping.'
        }
        $stored = if ($repositories) { [string]$repositories['gitHubToken'] } else { '' }
        $entry = if ($stored -cmatch '^vault:([A-Za-z0-9._-]+)\z') { $Matches[1] }
        $reference = ''
        if ($Token -or $entry) {
            $authentication = Get-YurunaConfigContent -ID 'extension:authentication' -RepoRoot $RepoRoot -ThrowOnError
            if ($authentication.active -ne 'default') {
                throw 'config-secret-resolver-unavailable: repositories.gitHubToken requires the file-backed authentication provider.'
            }
            $vaultModule = Import-Module (Join-Path $RepoRoot 'framework/runner/extension/authentication/default.psm1') -PassThru -DisableNameChecking -ErrorAction Stop
        }
        if ($Token) {
            if (-not $entry) {
                $entry = (Get-YurunaConfigSecretDescriptor -ID test-config -Key $key -RepoRoot $RepoRoot).VaultKey
            }
            $reference = "vault:$entry"
            Use-YurunaConfigLock -ID vault -RepoRoot $RepoRoot -Action {
                if ($stored -ceq $reference -and (& $vaultModule.ExportedCommands['Get-VaultSecret'] -VaultKey $entry)) {
                    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.syzygy_github_token_replaced' -Arguments @{ entry = $entry })
                }
                & $vaultModule.ExportedCommands['Set-Password'] -Username $entry -NewPassword $Token
            }
        }
        $write = Set-YurunaConfigValue -ID test-config -Path $ConfigPath -RepoRoot $RepoRoot -Key $key `
            -Value $reference -ExpectedRevision $document.Revision -Writer 'syzygy-github-token' -Confirm:$false
        if (-not $Token -and $entry) {
            $null = & $vaultModule.ExportedCommands['Remove-VaultEntry'] -VaultKey $entry -Confirm:$false
        }
        return ($write.Wrote -or [bool]$Token)
    }
}

function Confirm-SyzygyGitHubToken {
    <#
    .SYNOPSIS
        Check the Syzygy's configured GitHub tokens before starting services.
    .DESCRIPTION
        Two tokens: the caching proxy's Git mirror PAT (vault user
        github-mirror-token) and the test repositories token referenced from
        repositories.gitHubToken. Each is checked against GitHub and reported with
        its configuration location. A token GitHub refuses stops the start; an attended run may enter
        a new one or remove it and continue without one. A run that cannot
        ask stops and names the file. A check GitHub could not answer is a
        warning: it proves nothing about the token.
    .OUTPUTS
        [bool] True when the mirror PAT changed, so the caching proxy is
        rebuilt to bake it in.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$RepoRoot)

    Import-Module (Join-Path $PSScriptRoot 'Test.CachingProxy.psm1') -Global -DisableNameChecking -Verbose:$false
    Import-Module (Join-Path $PSScriptRoot 'Test.Extension.psm1') -Global -DisableNameChecking -Verbose:$false
    $null = @(Import-Extension -Area 'authentication' -RequireSingle)
    $mirrorChanged = $false

    # --- REGION: Git mirror PAT
    $logical = 'github-mirror-token'
    :mirror while ($true) {
        $status = Get-CachingProxyGitMirrorTokenStatus
        $vaultPath = if ($status.Path) { $status.Path } else { 'the host vault' }
        $mappedKey = [string](Get-EffectiveUser -LogicalUser $logical).vaultKey
        $vaultKey = if ($mappedKey) { $mappedKey } else { $logical }
        $token = if (Test-VaultEntry -VaultKey $vaultKey) { [string](Get-Password -Username $logical) } else { '' }
        if (-not $token) {
            Write-Information "GitHub PAT for the Git mirror: none. The mirror reads public repositories anonymously. To add one, choose to redefine the settings at the next Start-Syzygy; it is stored in $vaultPath as $vaultKey." -InformationAction Continue
            break
        }
        $check = Get-SyzygyGitHubTokenState -Token $token
        $token = $null
        if ($check.State -eq 'valid') {
            Write-Information "GitHub PAT for the Git mirror: valid for GitHub user '$($check.Login)'. To change it, edit $vaultKey in $vaultPath or redefine the settings at the next Start-Syzygy." -InformationAction Continue
            break
        }
        if ($check.State -eq 'unknown') {
            Write-Warning "GitHub PAT for the Git mirror could not be checked: $($check.Detail). It is stored in $vaultPath as $vaultKey; the start continues with it."
            break
        }
        $question = "GitHub refused the Git mirror PAT stored in $vaultPath as $vaultKey ($($check.Detail))."
        if (-not (Test-YurunaCanPrompt)) {
            throw "$question Replace or remove it there, then run Start-Syzygy.ps1 again. Nothing was started."
        }
        switch (Read-SyzygyInvalidTokenChoice -Question "$question What now?" -Where $vaultPath) {
            'replace' { if (Initialize-CachingProxyGitMirrorToken -Confirm:$false) { $mirrorChanged = $true } }
            'remove' {
                if ($PSCmdlet.ShouldProcess("$vaultKey in $vaultPath", 'Remove the GitHub PAT')) {
                    $null = Remove-VaultEntry -VaultKey $vaultKey -Confirm:$false
                    Write-Information "Removed $vaultKey from $vaultPath. The Git mirror reads public repositories anonymously." -InformationAction Continue
                    $mirrorChanged = $true
                }
                break mirror
            }
            default { throw "$question Nothing was started." }
        }
    }

    # --- REGION: repositories.gitHubToken
    $configPath = Get-YurunaConfigPath -ID test-config -RepoRoot $RepoRoot
    $secretDescriptor = Get-YurunaConfigSecretDescriptor -ID test-config -Key 'repositories.gitHubToken' -RepoRoot $RepoRoot
    :gitHubToken while ($true) {
        $secret = Get-YurunaConfigValue -ID test-config -Key $secretDescriptor.Key -RepoRoot $RepoRoot -Path $configPath -ResolveSecret
        $entry = if ($secret.Entry) { $secret.Entry } else { $secretDescriptor.VaultKey }
        $setHelp = Format-YurunaOperatorMessage -Key 'runner.syzygy_github_token_set_help' -Arguments @{ entry = $entry; path = $configPath }
        $gitHubToken = [string]$secret.Value
        if ($secret.State -eq 'dangling') {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.syzygy_github_token_dangling' -Arguments @{
                entry = $entry; instructions = $setHelp
            })
            break
        }
        if ($secret.State -eq 'invalid') {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.syzygy_github_token_invalid' -Arguments @{ instructions = $setHelp })
            break
        }
        if ([string]::IsNullOrWhiteSpace($gitHubToken)) {
            Write-Information "GitHub token for the test repositories: none. $setHelp" -InformationAction Continue
            break
        }
        $check = Get-SyzygyGitHubTokenState -Token $gitHubToken
        $secret = $gitHubToken = $null
        if ($check.State -eq 'valid') {
            Write-Information "GitHub token for the test repositories: valid for GitHub user '$($check.Login)'. To change it, $setHelp" -InformationAction Continue
            break
        }
        if ($check.State -eq 'unknown') {
            Write-Warning "GitHub token in repositories.gitHubToken could not be checked: $($check.Detail). It is set in $configPath; the start continues with it."
            break
        }
        $question = "GitHub refused the token in repositories.gitHubToken of $configPath ($($check.Detail))."
        if (-not (Test-YurunaCanPrompt)) {
            throw "$question $setHelp Or clear the setting, then run Start-Syzygy.ps1 again. Nothing was started."
        }
        switch (Read-SyzygyInvalidTokenChoice -Question "$question What now?" -Where $configPath) {
            'replace' {
                $newToken = Read-SyzygySecretText -Prompt 'New GitHub token (input hidden; Enter keeps the current one)'
                if ($newToken -match '[\x00-\x20\x7f''"\\]') { Write-Warning 'That token has characters a GitHub token never has; it was not saved.' }
                elseif ($newToken) { $null = Set-SyzygyGitHubToken -ConfigPath $configPath -RepoRoot $RepoRoot -Token $newToken -Confirm:$false }
                $newToken = $null
            }
            'remove' {
                if ($PSCmdlet.ShouldProcess("repositories.gitHubToken in $configPath", 'Clear the GitHub token')) {
                    $null = Set-SyzygyGitHubToken -ConfigPath $configPath -RepoRoot $RepoRoot -Token '' -Confirm:$false
                }
                break gitHubToken
            }
            default { throw "$question Nothing was started." }
        }
    }
    return $mirrorChanged
}

Export-ModuleMember -Function Get-SyzygyServiceVMName, Get-SyzygyName, Get-SyzygyServiceVMStopTarget, Get-SyzygyActiveServiceVM, Remove-SyzygyServiceVM, Stop-SyzygyLocalService, `
    Get-SyzygyStorageBinding, Save-SyzygyStorageBinding, Invoke-SyzygyGitHubUserRequest, Get-SyzygyGitHubTokenState, Confirm-SyzygyGitHubToken, `
    Set-SyzygyGitHubToken
