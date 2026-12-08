<#PSScriptInfo
.VERSION 2026.12.07
.GUID 42823366-4b3c-48fb-9b30-61a984578adc
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna lab syzygy service vm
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

$script:SyzygyStopScripts = [ordered]@{
    'download-agent' = 'Stop-DownloadAgentServiceVM.ps1'
    'pool-control'   = 'Stop-PoolControlServiceVM.ps1'
    'stash'          = 'Stop-StashServiceVM.ps1'
    'caching-proxy'  = 'Stop-CachingProxyServiceVM.ps1'
}

# The host type word in a Syzygy name. These are the words the lab folders use.
$script:SyzygyHostTypeWord = @{
    'host.macos.utm'       = 'macos'
    'host.windows.hyper-v' = 'windows'
    'host.ubuntu.kvm'      = 'ubuntu'
}

function Get-SyzygyPrimaryIp {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$HostType)

    try {
        [void](Initialize-YurunaHost -RepoRoot $RepoRoot -HostType $HostType)
        # Get-BestHostIp follows the LAN-facing host address. The address a
        # guest uses to reach its own host can be a shared NAT gateway.
        return Get-BestHostIp -ErrorAction Stop
    } catch {
        Write-Verbose "Syzygy host driver address lookup failed: $($_.Exception.Message)"
    }
}

function Get-SyzygyInterfaceIp {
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

function Test-SyzygyLanIp {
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
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$HostType)

    $address = $null
    $primary = Get-SyzygyPrimaryIp -RepoRoot $RepoRoot -HostType $HostType
    if (-not [Net.IPAddress]::TryParse($primary, [ref]$address) -or -not (Test-SyzygyLanIp -Address $address)) {
        $candidates = @(Get-SyzygyInterfaceIp | Where-Object { Test-SyzygyLanIp -Address $_ })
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

function Get-SyzygyServiceVmName {
    <#
    .SYNOPSIS
        Resolve the four Syzygy service VM names from this host's LAN address.
    .DESCRIPTION
        Each name is yuruna-<service>-<suffix>, with the suffix that
        Get-SyzygyAddressSuffix resolves.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$HostType)

    $suffix = Get-SyzygyAddressSuffix -RepoRoot $RepoRoot -HostType $HostType
    $names = @{}
    foreach ($key in $script:SyzygyStopScripts.Keys) { $names[$key] = "yuruna-$key-$suffix" }
    return $names
}

function Get-SyzygyName {
    <#
    .SYNOPSIS
        Resolve this host's Syzygy name, syzygy-<host type>-<suffix>.
    .DESCRIPTION
        The host type is macos, windows or ubuntu, and the suffix is the one the
        service VM names carry. The name is also the ID of the pool that
        Start-Syzygy.ps1 and setup's Lab mode create, and that pool-control
        reports as the pool a joining host is added to.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$HostType)

    $word = $script:SyzygyHostTypeWord[$HostType]
    if (-not $word) { throw "No Syzygy name is defined for host type '$HostType'." }
    return "syzygy-$word-$(Get-SyzygyAddressSuffix -RepoRoot $RepoRoot -HostType $HostType)"
}

function Test-SyzygyServiceVmForRole {
    <# .SYNOPSIS
        Match the exact address-suffixed VM name for a Syzygy role.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Key, [AllowEmptyString()][string]$VMName)

    return $VMName -cmatch ('\Ayuruna-' + [regex]::Escape($Key) + '-[0-9a-f]{1,4}\z')
}

function Get-SyzygyServiceVmStopTarget {
    <#
    .SYNOPSIS
        Read the recorded Syzygy VM names in reverse startup order.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$RepoRoot)

    $runtimeDir = if ($env:YURUNA_RUNTIME_DIR) { $env:YURUNA_RUNTIME_DIR } else { Join-Path $RepoRoot 'test/status/runtime' }
    $identity = Get-YurunaServiceVmIdentitySet -RuntimeDir $runtimeDir
    foreach ($key in $script:SyzygyStopScripts.Keys) {
        $row = $identity.Rows | Where-Object Key -CEQ $key | Select-Object -First 1
        $name = [string]$row.VMName
        # Reuse the recorded name after an address change. Keep the individual
        # stop script's default when no Syzygy VM is recorded for this role.
        [pscustomobject]@{
            Key = $key
            StopScript = $script:SyzygyStopScripts[$key]
            VMName = if ($row.HostingMode -eq 'vm' -and (Test-SyzygyServiceVmForRole -Key $key -VMName $name)) { $name } else { '' }
        }
    }
}

function Get-SyzygyActiveServiceVm {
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
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$HostType)

    try {
        [void](Initialize-YurunaHost -RepoRoot $RepoRoot -HostType $HostType)
        $names = @(Get-VMName -ErrorAction Stop | Sort-Object -CaseSensitive -Unique)
    } catch {
        throw "Could not read the local Syzygy VM inventory. $($_.Exception.Message)"
    }
    $targets = foreach ($key in $script:SyzygyStopScripts.Keys) {
        foreach ($name in $names) {
            if (-not (Test-SyzygyServiceVmForRole -Key $key -VMName $name)) { continue }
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

function Invoke-SyzygyServiceVmStop {
    <#
    .SYNOPSIS
        Run the existing service teardown scripts for the given Syzygy targets.
    .DESCRIPTION
        Forward the caller's common parameters to each service script. Attempt
        every target in order and report any failures before the caller can
        proceed to storage removal.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Target,
        [hashtable]$StopParameters = @{}
    )

    $serviceDirectory = Join-Path $RepoRoot 'test/service'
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

function Stop-SyzygyHostService {
    <#
    .SYNOPSIS
        Stop the host config and status services a Syzygy start left running.
    .DESCRIPTION
        Start-Syzygy.ps1 starts the status service and the caching proxy start
        starts the config service. Both are detached processes of the checkout:
        they hold their logs in its runtime directory and the working directory
        they inherited, and Windows refuses to delete or rename a checkout
        while they run. Call this only after every service VM stopped, because
        the VMs read their NAS credentials from the config service. A test
        runner on this host starts both again at its next cycle.

        The status service's host-address beacon exits on its own once the
        service is gone. Wait a bounded time for it to release its lock and
        warn when it still holds it. A declined or previewed stop leaves the
        status service recorded, so there is nothing to wait for.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Each service stop script owns its confirmation and receives the forwarded common parameters.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [hashtable]$StopParameters = @{},
        [int]$BeaconWaitSeconds = 60
    )

    $serviceDirectory = Join-Path $RepoRoot 'test/service'
    $failed = [Collections.Generic.List[string]]::new()
    foreach ($service in @(@('Stop-ConfigService.ps1', 'config service'), @('Stop-StatusService.ps1', 'status service'))) {
        try {
            & (Join-Path $serviceDirectory $service[0]) @StopParameters
            if (-not $?) { $failed.Add($service[1]) }
        } catch {
            $failed.Add("$($service[1]) ($($_.Exception.Message))")
        }
    }
    if ($failed.Count) { throw "Could not stop the host $($failed -join ', ')." }

    $runtimeDirectory = if ($env:YURUNA_RUNTIME_DIR) { $env:YURUNA_RUNTIME_DIR } else { Join-Path $RepoRoot 'test/status/runtime' }
    if ($StopParameters['WhatIf'] -or (Test-Path -LiteralPath (Join-Path $runtimeDirectory 'server.pid'))) { return }
    $lockPath = Join-Path $runtimeDirectory 'hostaddress.beacon.lock'
    $deadline = [DateTime]::UtcNow.AddSeconds($BeaconWaitSeconds)
    while (Test-Path -LiteralPath $lockPath) {
        try {
            [IO.File]::Open($lockPath, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::None).Dispose()
            return
        } catch {
            Write-Verbose "The host-address beacon still holds '$lockPath': $($_.Exception.Message)"
        }
        if ([DateTime]::UtcNow -ge $deadline) {
            Write-Warning "The host-address beacon still holds '$lockPath' $BeaconWaitSeconds seconds after the status service stopped. It exits after its current pass; if it does not, end the PowerShell process running Invoke-HostAddressBeacon.ps1."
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
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$RepoRoot)

    $configPath = Join-Path $RepoRoot 'test/test.config.yml'
    if (-not (Test-Path -LiteralPath $configPath)) { return }
    Import-Module (Join-Path $PSScriptRoot 'Test.Config.psm1') -DisableNameChecking -Verbose:$false
    $storage = (Read-TestConfig -Path $configPath -NoCache)['networkStorage']
    if ($storage -isnot [Collections.IDictionary] -or -not $storage['labFolder']) { return }

    $coordinates = foreach ($key in 'labFolder', 'labStorageRoot', 'poolStorageNetworkPath', 'poolStorageNetworkUser', 'stashStorageNetworkPath', 'stashStorageNetworkUser') {
        [string]$storage[$key]
    }
    $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject @($coordinates) -Compress))
    $fingerprint = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
    $runtimeDir = if ($env:YURUNA_RUNTIME_DIR) { $env:YURUNA_RUNTIME_DIR } else { Join-Path $RepoRoot 'test/status/runtime' }
    $path = Join-Path $runtimeDir 'syzygy-storage-binding.txt'
    $previous = if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path -Raw }
    [pscustomobject]@{ Path = $path; Fingerprint = $fingerprint; Rebuild = ($previous -cne $fingerprint) }
}

function Save-SyzygyStorageBinding {
    <#
    .SYNOPSIS
        Record the storage settings after the new guests mount their shares successfully.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][pscustomobject]$Binding)

    $current = Get-SyzygyStorageBinding -RepoRoot $RepoRoot
    if (-not $current -or $current.Fingerprint -cne $Binding.Fingerprint) {
        Write-Warning 'Lab storage changed during startup. Run Start-Syzygy.ps1 again to apply the current settings.'
        return
    }
    if (-not $PSCmdlet.ShouldProcess($current.Path, 'Record the Syzygy storage used by the running guests')) { return }
    Import-Module (Join-Path $PSScriptRoot 'Test.StateFile.psm1') -DisableNameChecking -Verbose:$false
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $current.Path))
    [void](Write-YurunaStateFile -Path $current.Path -Content $current.Fingerprint -WarnOnFailure -Confirm:$false)
}

Export-ModuleMember -Function Get-SyzygyServiceVmName, Get-SyzygyName, Get-SyzygyServiceVmStopTarget, Get-SyzygyActiveServiceVm, Invoke-SyzygyServiceVmStop, Stop-SyzygyHostService, `
    Get-SyzygyStorageBinding, Save-SyzygyStorageBinding
