<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42b76467-f8fe-4947-8d67-c0052ebd3b61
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

<#
.SYNOPSIS
    Stop the download agent, pool control, stash, and cache VMs,
    then the config, Syzygy, and host services.
.DESCRIPTION
    Runs the sibling service scripts sequentially in the listed order. Resolves
    their absolute paths from this script's directory. Active local Syzygy
    names take precedence over recorded names, which are still used for the
    preview and for roles with no active guest. Each service script receives
    the explicit common parameters and owns its confirmation.

    After the VM stop scripts complete successfully, this calls the config,
    Syzygy, and host service stop scripts. On a real stop with the host
    service marker gone, it gives the host-address beacon up to 60 seconds
    to release the lock that can keep the checkout busy. It warns if the lock
    is still held. A later cycle can start the host service when enabled.
    Caching proxy startup owns the configuration service.
.EXAMPLE
    pwsh operate/lab/Stop-Syzygy.ps1
.EXAMPLE
    pwsh operate/lab/Stop-Syzygy.ps1 -WhatIf
#>

[CmdletBinding(SupportsShouldProcess)]
param()

# --- REGION: Resolve paths
$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
Import-Module (Join-Path $PSScriptRoot '../../framework/runner/modules/Test.Syzygy.psm1') -Force -DisableNameChecking -Verbose:$false

# --- REGION: Resolve the service VMs
$stopParameters = @{} + $PSBoundParameters
$targets = @(Get-SyzygyServiceVMStopTarget -RepoRoot $repoRoot)
if ($WhatIfPreference) {
    $stopParameters.WhatIf = $true
} else {
    Import-Module (Join-Path $PSScriptRoot '../../framework/runner/modules/Test.HostDetection.psm1') -DisableNameChecking -Verbose:$false
    $hostPlatform = Get-HostPlatform
    # On KVM the inventory read below needs the libvirt group, which a fresh
    # membership does not grant an already-running shell. The relaunch runs
    # non-interactively; this script prompts for nothing itself.
    Invoke-LibvirtGroupReExecIfNeeded -HostPlatform $hostPlatform -ScriptPath $PSCommandPath -BoundParameters $PSBoundParameters
    $active = @(Get-SyzygyActiveServiceVM -RepoRoot $repoRoot -HostPlatform $hostPlatform)
    $targets = @(foreach ($deployment in $targets) {
        $activeRole = @($active | Where-Object Key -CEQ $deployment.Key)
        if ($activeRole.Count) { $activeRole } else { $deployment }
    })
}
# --- REGION: Stop the service VMs
Remove-SyzygyServiceVM -RepoRoot $repoRoot -Target $targets -StopParameters $stopParameters
# --- REGION: Stop the local services
Stop-SyzygyLocalService -RepoRoot $repoRoot -StopParameters $stopParameters
