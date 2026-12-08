<#PSScriptInfo
.VERSION 2026.12.07
.GUID 42b76467-f8fe-4947-8d67-c0052ebd3b61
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

<#
.SYNOPSIS
    Stop the download agent, pool control, stash, and caching proxy service VMs,
    then the host config and status services.
.DESCRIPTION
    Runs the sibling service scripts sequentially in the listed order. Resolves
    their absolute paths from this script's directory. Active local Syzygy
    names take precedence over recorded names, which are still used for the
    preview and for roles with no active guest. Each service script receives
    the explicit common parameters and owns its confirmation.

    After every VM stopped, it stops the config service the caching proxy
    start launched and the status service Start-Syzygy.ps1 launched, and waits
    for the status service's host-address beacon to exit, so no process holds
    files in the checkout. A test runner on this host starts both services
    again at its next cycle.
.EXAMPLE
    pwsh test/lab/Stop-Syzygy.ps1
.EXAMPLE
    pwsh test/lab/Stop-Syzygy.ps1 -WhatIf
#>

[CmdletBinding(SupportsShouldProcess)]
param()

$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
Import-Module (Join-Path $PSScriptRoot '../modules/Test.Syzygy.psm1') -Force -DisableNameChecking -Verbose:$false

$stopParameters = @{} + $PSBoundParameters
$targets = @(Get-SyzygyServiceVmStopTarget -RepoRoot $repoRoot)
if ($WhatIfPreference) {
    $stopParameters.WhatIf = $true
} else {
    Import-Module (Join-Path $PSScriptRoot '../modules/Test.HostDetection.psm1') -DisableNameChecking -Verbose:$false
    $hostType = Get-HostType
    # On KVM the inventory read below needs the libvirt group, which a fresh
    # membership does not grant an already-running shell. The relaunch runs
    # non-interactively; this script prompts for nothing itself.
    Invoke-LibvirtGroupReExecIfNeeded -HostType $hostType -ScriptPath $PSCommandPath -BoundParameters $PSBoundParameters
    $active = @(Get-SyzygyActiveServiceVm -RepoRoot $repoRoot -HostType $hostType)
    $targets = @(foreach ($deployment in $targets) {
        $activeRole = @($active | Where-Object Key -CEQ $deployment.Key)
        if ($activeRole.Count) { $activeRole } else { $deployment }
    })
}
Invoke-SyzygyServiceVmStop -RepoRoot $repoRoot -Target $targets -StopParameters $stopParameters
Stop-SyzygyHostService -RepoRoot $repoRoot -StopParameters $stopParameters
