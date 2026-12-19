<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42be7ab9-fa9c-488d-9bb3-ba2d13fdc175
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna syzygy pool worker setup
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
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Configuration.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Test.HostDetection.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Test.PoolWorker.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Test.YurunaDirectory.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Test.HostConfigSync.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Test.SyzygyDiscovery.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Test.SyzygyMembership.psm1') -DisableNameChecking

function Get-YurunaSyzygyConversionState {
    <#
    .SYNOPSIS
        List the local VMs and shares that setup needs permission to retire.
    .DESCRIPTION
        A VM whose state is unknown is included, since only an observed absence
        can establish that setup has nothing to remove.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$HostPlatform
    )
    $null = Initialize-YurunaHost -RepoRoot $RepoRoot -HostPlatform $HostPlatform
    $vms = @(Get-PoolWorkerServiceState | Where-Object { $_.State -ne 'absent' } | ForEach-Object { $_.VMName })
    $shares = @(Get-PoolWorkerManagedShare)
    return [pscustomobject]@{
        ServiceVMs = [string[]]$vms
        Shares = [string[]]$shares
        RequiresConsent = [bool]($vms.Count -or $shares.Count)
    }
}

function Join-YurunaSyzygy {
    <#
    .SYNOPSIS
        Enroll this host in a discovered Syzygy lab and assign it to a pool.
    .DESCRIPTION
        Setup passes a lab discovered from a URL the operator chose to trust.
        The rotating lab token and the redeemed key stay in this process. The
        converter reads the key from the local vault even if a libvirt group
        relaunch is needed.
    .PARAMETER RetireLocalServices
        The operator gave consent to retire the local service VMs and shares.
    .OUTPUTS
        The membership record, including PoolID and Added.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)]$Lab,
        [switch]$RetireLocalServices
    )
    if (-not $PSCmdlet.ShouldProcess($Lab.ProxyBaseUrl, 'Join the Syzygy lab')) { return }
    $state = Get-YurunaSyzygyConversionState -RepoRoot $RepoRoot -HostPlatform (Get-HostPlatform)
    if ($state.RequiresConsent -and -not $RetireLocalServices) {
        throw 'Local service VMs or SMB shares require confirmation. Run setup again and confirm the Syzygy conversion.'
    }
    $hostID = Get-YurunaHostID
    if ($hostID -notmatch '^[0-9a-f]{32}$') { throw 'The local host identity could not be resolved.' }
    if ($hostID -eq $Lab.ReferenceHostId) { throw 'This host already runs the selected Syzygy lab. Join from a different host.' }

    $testRoot = Join-Path $RepoRoot 'framework/runner'
    Import-Module (Join-Path $testRoot 'extension/authentication/default.psm1') -Global -DisableNameChecking -ErrorAction Stop
    $code = Get-YurunaSyzygyLabToken -Lab $Lab
    $exchange = Request-LabTokenExchange -AggregatorBaseUrl $Lab.AggregatorBaseUrl -LabToken $code
    if (-not $exchange.Ok) { throw "The Syzygy lab token exchange failed (status $($exchange.Status)). Verify the lab and retry setup." }
    $provision = Set-InternalAuthenticationKey -InternalAuthenticationKey $exchange.Token -Confirm:$false
    if (-not $provision.ok) { throw 'The internal authentication key could not be stored and verified in the host vault.' }

    # The status routes build HTTP URLs from their host and port separately.
    $reference = [string]$Lab.ReferenceHost
    if ($reference.Contains(':') -and -not $reference.StartsWith('[')) { $reference = "[$reference]" }
    $convert = Join-Path $RepoRoot 'operate/pool/ConvertTo-PoolWorker.ps1'
    & $convert -ReferenceHost $reference -ReferencePort $Lab.ReferencePort `
        -SyzygyProxyBaseUrl $Lab.ProxyBaseUrl -RetireLocalServices:$RetireLocalServices `
        -NonInteractive -SkipValidation -Confirm:$false | Write-Information -InformationAction Continue
    if (-not $? -or $LASTEXITCODE -ne 0) { throw 'The host could not complete the Syzygy worker configuration.' }

    # Restart after the configuration change so the listener starts with the
    # new lab bindings and key. Respect an operator's disabled host service.
    $configPath = Get-YurunaConfigPath -ID test-config -RepoRoot $RepoRoot
    $config = Get-YurunaConfigContent -ID test-config -Path $configPath -ThrowOnError
    if ($config.hostService.enabled -ne $false) {
        $status = Join-Path $RepoRoot 'operate/service/Start-HostService.ps1'
        $bounce = Restart-HostService -PwshExe ([Environment]::ProcessPath) -StartScript $status
        if (-not $bounce.ok) { throw "The host service could not be started. See $($bounce.logPath)." }
        Remove-Item -LiteralPath @($bounce.logPath, "$($bounce.logPath).out", "$($bounce.logPath).err") -Force -ErrorAction SilentlyContinue
    }

    # Conversion can outlast a code's grace period. Read it again immediately
    # before the central write.
    $code = Get-YurunaSyzygyLabToken -Lab $Lab
    return (Add-YurunaSyzygyDefaultMembership -PoolControlBaseUrl $Lab.PoolControlBaseUrl -LabToken $code -HostID $hostID -Confirm:$false)
}

Export-ModuleMember -Function Get-YurunaSyzygyConversionState, Join-YurunaSyzygy
