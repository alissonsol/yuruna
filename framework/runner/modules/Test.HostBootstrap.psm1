<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42b7a403-f88e-4a99-bea6-e01180846f3b
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test host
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

Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking


# The runner imports the driver at framework/host/<host>/modules/Yuruna.Host.psm1.
# Each platform supplies New-YurunaVM, Start-YurunaVM, Stop-YurunaVM, Get-VM and
# Remove-YurunaVM. The module also imports Test.HostDetection, Test.HostCondition
# and Test.HostGit with -Global. Callers can use all Test.Host* functions after
# one import.

# See https://yuruna.link/4213a0b3-0063
foreach ($mod in @('Test.HostDetection.psm1','Test.HostCondition.psm1','Test.HostGit.psm1')) {
    $p = Join-Path $PSScriptRoot $mod
    if ((Test-Path $p) -and -not (Get-Module -Name ([System.IO.Path]::GetFileNameWithoutExtension($mod)))) {
        Import-Module $p -Global -DisableNameChecking
    }
}

function Initialize-YurunaHost {
    <#
    .SYNOPSIS
    Imports the driver at framework/host/<host>/modules/Yuruna.Host.psm1.
    The runner can use the same interface on all platforms.
    .DESCRIPTION
    Get-HostPlatform identifies the host. The function finds the driver
    and imports it with -Global. Thus, Start-TestRunner.ps1, Debug-TestSequence.ps1
    and sequence extensions can call the driver functions directly.

    The driver's New-YurunaVM/Start-YurunaVM/Stop-YurunaVM/Get-VM/Remove-YurunaVM exports shadow
    Hyper-V's same-named cmdlets in the runner's session -- intentional;
    callers want the harness contract, and the driver's body uses
    module-qualified Hyper-V\... calls when it needs to talk to the
    underlying cmdlet.

    Idempotent: Import-Module -Force re-loads the driver if the file
    changes, otherwise no-ops.
    .PARAMETER RepoRoot
    Absolute path to the Yuruna root directory that contains framework/ and operate/.
    Use the path that the runner supplies.
    .PARAMETER HostPlatform
    Optional override for the host identifier; default is Get-HostPlatform.
    Used by tests that simulate other hosts.
    .OUTPUTS
    [string] -- absolute path to the imported Yuruna.Host.psm1, or
    throws if the file is missing for the current host or the driver
    refuses to load.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [string]$HostPlatform
    )
    if (-not $HostPlatform) { $HostPlatform = Get-HostPlatform }
    $hostFolderRel = Get-HostDriverPath -HostPlatform $HostPlatform
    $modulePath    = Join-Path $RepoRoot (Join-Path $hostFolderRel 'modules/Yuruna.Host.psm1')
    if (-not (Test-Path $modulePath)) {
        throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_62eaa799b46f377c' -Arguments @{ hostPlatform = "$HostPlatform"; modulePath = "$modulePath" })
    }
    # A driver that throws while it loads, such as one missing a contract
    # verb, fails Import-Module with an error that ends only the statement:
    # a caller with no try on its call stack, such as the inner runner, would
    # print it and carry on with no driver at all. Thrown again from here, it
    # stops that caller too.
    try { Import-Module $modulePath -Force -DisableNameChecking -Global -ErrorAction Stop }
    catch { throw }
    # Test.VMUtility.psm1 holds host-agnostic test helpers (Wait-VMRunning,
    # ...) that build on the host driver's contract. Imported alongside
    # the driver so callers can rely on either set without a separate
    # bootstrap step.
    $vmCommonPath = Join-Path $RepoRoot 'framework/runner/modules/Test.VMUtility.psm1'
    # Import once: Test.VMUtility is a shared helper other modules pull in transitively, so a
    # -Force re-import would reset its state out from under them.
    if ((Test-Path $vmCommonPath) -and -not (Get-Module -Name 'Test.VMUtility')) {
        Import-Module $vmCommonPath -DisableNameChecking -Global
    }
    Write-Verbose "Initialize-YurunaHost: imported $modulePath"
    return $modulePath
}

Export-ModuleMember -Function Initialize-YurunaHost
