<#PSScriptInfo
.VERSION 2026.12.14
.GUID 42ab6606-a979-4194-9acd-a8d1c653dace
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna host contract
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
    Canonical Yuruna.Host driver contract.
.DESCRIPTION
    Each driver exports this common surface alongside its platform helpers.
    Assert-YurunaHostContractCoverage checks the actual module exports at load
    time and fails the load when one is missing. See
    https://yuruna.link/42e220c4-0004 for scope and naming rules.
#>

# --- REGION: Host driver contract
# Change every driver before adding a verb that shared callers will consume.
Import-Module (Join-Path $PSScriptRoot '../automation/Yuruna.Globalization.psm1') -DisableNameChecking
$script:YurunaHostContract = @(
    # --- REGION: VM lifecycle
    'New-YurunaVM', 'Start-YurunaVM', 'Stop-YurunaVM', 'Stop-YurunaVMForce', 'Remove-YurunaVM',
    'Rename-YurunaVM', 'Get-VMState',
    # --- REGION: VM inventory
    # Inventory errors must throw; they cannot authorize cleanup as an empty host.
    'Get-VMName',
    # --- REGION: Disk snapshots
    'Save-VMDiskSnapshot', 'Restore-VMDiskSnapshot', 'Test-VMDiskSnapshot', 'Get-VMDiskSnapshotState',
    # --- REGION: VM console
    'Test-VMConsoleOpen', 'Restart-VMConsole',
    # --- REGION: Image
    'Save-YurunaVMImage', 'Get-YurunaVMImagePath',
    # --- REGION: VM I/O
    'Send-VMText', 'Send-VMKey', 'Send-VMClick',
    'Get-VMScreenshot', 'Get-VMConsoleHandle',
    # --- REGION: Discovery
    'Wait-VMIP', 'Get-VMIP', 'Get-VMMacAddress',
    # --- REGION: Neighbor cache refresh
    # Each driver provides an active refresh alongside passive address discovery.
    'Update-GuestNeighborCache',
    # --- REGION: Networking
    'Get-ExternalNetwork', 'New-ExternalNetwork', 'Test-CacheVMOnExternalNetwork',
    # --- REGION: Port forwarding
    'Add-PortForwarding', 'Remove-PortForwarding',
    'Get-BestHostIP', 'Get-GuestReachableHostIP',
    # --- REGION: Caching proxy
    'Resolve-CachingProxyUrl', 'Get-CacheVMIP',
    # --- REGION: Host configuration
    'Set-HostProxy', 'Clear-HostProxy', 'Remove-HostProxy',
    'Get-HostProxyBackupPath', 'Assert-Virtualization',
    # --- REGION: Virtualization repair
    # See https://yuruna.link/42e5cdfd-0030
    'Invoke-VirtualizationProbe', 'Start-VirtualizationServiceIfStopped'
)

# --- REGION: Get-YurunaHostContractCommand
function Get-YurunaHostContractCommand {
    <#
    .SYNOPSIS
        Canonical verb names every host driver must export.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
    param()
    return ,$script:YurunaHostContract
}

# --- REGION: Assert-YurunaHostContractCoverage
function Assert-YurunaHostContractCoverage {
    <#
    .SYNOPSIS
        Verifies that the supplied function list covers the canonical
        Yuruna.Host contract.
    .DESCRIPTION
        Each per-host Yuruna.Host.psm1 calls this once at module load,
        declaring the contract verbs it means to export and handing over
        its own module (-Module $ExecutionContext.SessionState.Module).
        The declaration alone is a second copy of the contract and can
        only validate the contract against itself; the module's export
        table is what callers actually see, so a verb that is declared
        here but never reached Export-ModuleMember counts as missing.
        A gap throws one terminating error naming every missing verb, so
        the operator sees the full delta in one line and the driver fails
        to import instead of loading with part of the contract: a
        host-neutral caller would otherwise stop at command-not-found
        mid-cycle, or on Windows reach the Hyper-V cmdlet of the same name.
        Returns $true when coverage is complete.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$HostPlatform,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ExportedFunction,
        [System.Management.Automation.PSModuleInfo]$Module
    )
    $exported = [System.Collections.Generic.HashSet[string]]::new(
        [string[]]$ExportedFunction, [System.StringComparer]::OrdinalIgnoreCase)
    if ($Module) {
        # Export-ModuleMember has already published the driver's surface by
        # the time the driver calls this at the bottom of its module body,
        # so ExportedFunctions is populated and authoritative here. Keeping
        # only the names it agrees with is what makes the guard catch a verb
        # dropped from the export block instead of reporting a clean pass.
        $actual = [System.Collections.Generic.HashSet[string]]::new(
            [string[]]@($Module.ExportedFunctions.Keys), [System.StringComparer]::OrdinalIgnoreCase)
        $exported.IntersectWith($actual)
    }
    $missing = New-Object System.Collections.Generic.List[string]
    foreach ($name in $script:YurunaHostContract) {
        if (-not $exported.Contains($name)) { [void]$missing.Add($name) }
    }
    if ($missing.Count -gt 0) {
        throw (Format-YurunaOperatorMessage -Key 'host.operator_a9f9eb3eae0014c6' -Arguments @{ hostPlatform = "$HostPlatform"; count = "$($missing.Count)"; join = "$($missing -join ', ')" })
    }
    Write-Verbose "Yuruna.Host driver '$HostPlatform' covers all $($script:YurunaHostContract.Count) contract verbs."
    return $true
}

# --- REGION: Exports
Export-ModuleMember -Function Get-YurunaHostContractCommand, Assert-YurunaHostContractCoverage
