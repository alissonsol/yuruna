<#PSScriptInfo
.VERSION 2026.12.07
.GUID 42ca1491-7225-47ce-8075-fbf605f70a50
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
    Start the host status service and the Syzygy service VMs.
.DESCRIPTION
    Runs the sibling service scripts sequentially in the listed order. Resolves
    their absolute paths from this script's directory, independent of the
    caller's working directory. Each service script owns its confirmation and
    failure behavior; explicit common parameters are forwarded unchanged.
    The caching proxy's default rebuild and authenticated pool CA recovery
    complete before the remaining services start.

    Service VM and guest hostnames use the final part of this host's LAN
    address. A previous Syzygy deployment is retired if the suffix changes.

    On Windows, run from an elevated PowerShell session, including for -WhatIf.
    On macOS and Linux, an attended start requests sudo authorization before
    reviewing settings. A preview does not request it.

    Before any of them, it checks the pool and stash storage the stash,
    pool-control and download-agent services require and asks for what is
    missing, as install/setup.ps1 does: local shares on this machine or an
    existing NAS. A run that cannot ask (YURUNA_NONINTERACTIVE=1, as
    Update-Syzygy.ps1 starts it) stops there, naming every missing value.
    With complete settings, it shows the shares, accounts and GitHub PAT
    status and gives the operator 30 seconds to choose redefinition. When a
    kept NAS LabFolder no longer exists, as after Remove-Syzygy.ps1, its
    directories are recreated, empty, before the shares are mounted. Existing
    storage without a LabFolder is not kept: Start-Syzygy asks for a LabFolder
    as for new storage, and a run that cannot ask stops.

    The host status service starts before the VMs and publishes the cache
    builder's identity so joining workers can find it through the aggregator.

    The Syzygy's own pool is created when it is missing. Its name is
    syzygy-<host type>-<suffix>, as in syzygy-macos-159, with the suffix the
    service VM names carry. Pool-control reports it as the pool a joining
    host is added to. A 'default' pool from an older lab is left as it is.
    An explicit pool.configurationGitUrl keeps precedence; a value outside the
    LabFolder storage produces a warning. The pool is written through an admin
    clone made for this run and removed after it. A pool that cannot be
    created produces one warning that names it and the reason, and the service
    VMs still start.

    The caching proxy starts first, and its failure stops the run. A stash,
    pool-control or download-agent start that fails is reported, and the
    remaining starts and the share check still run.

    After them, it checks inside each service VM that its share is mounted: a
    VM without it still starts and answers, but the pool control has no
    configuration store and the download agent serves nothing. A share the NAS
    refused is asked again and tested here. The pool VMs retry the mount over
    SSH. The stash checks its mount over HTTP, retrying an unavailable route
    and looking up the guest again if needed. On macOS it can check and refresh
    the mount inside the VM through UTM's guest agent. The run fails when a
    share is missing or its state remains unknown after those checks. A stash
    daemon from an older build that cannot report its share produces a warning.

    The console shows prompts, outcomes, warnings and failures. -Verbose adds
    the detail of every step, the service VM builders' own included.
    When the dashboard address is known, the final line shows it in green, or
    in yellow if the run reports a warning or error.
.PARAMETER MacAddress
    Override the MAC address for the caching proxy VM. The default
    depends on the host type (Ubuntu KVM 42:42:42:42:42:42, Windows Hyper-V
    42:42:42:42:42:43, macOS UTM 42:42:42:42:42:44).
.PARAMETER UtmNetworkMode
    On macOS, choose Bridged or Shared for all four service VMs. Bridged
    is the default and lets each guest obtain a LAN DHCP address. An existing
    YURUNA_UTM_SERVICE_NETWORK_MODE setting of Bridged or Shared applies when
    this parameter is omitted. Select Shared on a network that cannot carry
    bridged guest traffic.
.PARAMETER LabFolder
    Relative folder under the chosen storage parent. When defining or changing
    storage, omit it to choose the folder interactively. Keeping current
    settings keeps their folder and paths.
.EXAMPLE
    pwsh test/lab/Start-Syzygy.ps1
.EXAMPLE
    pwsh test/lab/Start-Syzygy.ps1 -UtmNetworkMode Shared
.EXAMPLE
    pwsh test/lab/Start-Syzygy.ps1 -WhatIf
.EXAMPLE
    pwsh test/lab/Start-Syzygy.ps1 -Verbose
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification='The final dashboard line uses the requested console foreground color.')]
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$MacAddress,
    [ValidateSet('Bridged', 'Shared')][string]$UtmNetworkMode = 'Bridged',
    [string]$LabFolder
)

$ErrorActionPreference = 'Stop'
$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
if ($IsWindows) {
    Import-Module (Join-Path $repoRoot 'automation/Yuruna.Common.psm1') -DisableNameChecking -Verbose:$false
    if (-not (Yuruna.Common\Test-IsAdministrator)) {
        throw 'Start-Syzygy.ps1 requires Administrator rights on Windows. Open PowerShell with Run as Administrator and rerun the command.'
    }
}

$serviceDirectory = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../service'))
$serviceParameters = @{} + $PSBoundParameters
$useDefaultMac = -not $serviceParameters.ContainsKey('MacAddress')
$serviceParameters.Remove('MacAddress')
$overrideUtmNetworkMode = $serviceParameters.ContainsKey('UtmNetworkMode')
$serviceParameters.Remove('UtmNetworkMode')
$serviceParameters.Remove('LabFolder')
$storageParameters = @{} + $serviceParameters
if ($PSBoundParameters.ContainsKey('LabFolder')) { $storageParameters.LabFolder = $LabFolder }
$savedUtmNetworkMode = $env:YURUNA_UTM_SERVICE_NETWORK_MODE

# -Verbose stays in this script's scope unless it is published: module
# functions read the global preference, and the service VM builders, which
# run as child processes, read only YURUNA_LOG_LEVEL. The level is raised to
# Verbose, never lowered from Debug. The service starts apply a published
# level to the session's other preferences too, so all of them are restored
# when the run ends, and a session that ran this keeps its own settings.
$verboseRun = $VerbosePreference -ne 'SilentlyContinue'
$savedLogLevel = $env:YURUNA_LOG_LEVEL
$savedPreferences = foreach ($name in 'VerbosePreference', 'WarningPreference', 'InformationPreference', 'DebugPreference', 'ProgressPreference', 'YurunaSavedProgressPreference') {
    $variable = Get-Variable -Scope Global -Name $name -ErrorAction SilentlyContinue
    @{ Name = $name; Exists = $null -ne $variable; Value = $(if ($variable) { $variable.Value }) }
}
if ($verboseRun) {
    if ($env:YURUNA_LOG_LEVEL -notin 'Verbose', 'Debug') { $env:YURUNA_LOG_LEVEL = 'Verbose' }
    $global:VerbosePreference = 'Continue'
}
$dashboardLine = [ref]''
$run = @{ HasProblems = $false }
$startServices = {
    # --- REGION: Lab storage
    # The stash, pool-control and download-agent starts each refuse without their
    # storage, after the caching proxy's build; a new lab is asked for it first.
    $modulesDirectory = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../modules'))
    Import-Module (Join-Path $modulesDirectory 'Test.HostDetection.psm1') -Global -DisableNameChecking -Verbose:$false
    Import-Module (Join-Path $modulesDirectory 'Test.LabStorageSetup.psm1') -Global -Force -DisableNameChecking -Verbose:$false
    Import-Module (Join-Path $modulesDirectory 'Test.Syzygy.psm1') -DisableNameChecking -Verbose:$false
    $hostType = Get-HostType
    if ($overrideUtmNetworkMode -and $hostType -ne 'host.macos.utm') {
        throw 'UtmNetworkMode is only available on macOS UTM hosts.'
    }
    if ($hostType -eq 'host.macos.utm' -and ($overrideUtmNetworkMode -or $savedUtmNetworkMode -notin 'Bridged', 'Shared')) {
        # The individual VM builders also run in child PowerShell processes.
        $env:YURUNA_UTM_SERVICE_NETWORK_MODE = $UtmNetworkMode
    }
    # Storage setup can mount a temporary NAS share while collecting answers.
    # Take any needed sudo authorization before the interactive settings review.
    if (-not $WhatIfPreference -and ($IsLinux -or $IsMacOS) -and (Test-YurunaCanPrompt)) {
        [void](Initialize-SudoCache -Reasons @('mount lab storage and start the Syzygy service VMs'))
    }
    $keepSettings = Initialize-SyzygyConfiguration -RepoRoot $repoRoot -HostType $hostType @storageParameters
    $storageBinding = if (-not $WhatIfPreference) { Get-SyzygyStorageBinding -RepoRoot $repoRoot }
    $vmNames = Get-SyzygyServiceVmName -RepoRoot $repoRoot -HostType $hostType

    # --- REGION: Start the host status service
    if (-not $WhatIfPreference) {
        & (Join-Path $serviceDirectory 'Start-StatusService.ps1') -PublishHostIdentity
        if (-not $?) { throw 'The host status service failed to start. No Syzygy service VMs were started.' }
    }

    # --- REGION: Retire VMs named for a previous host address
    $retireParameters = @{} + $serviceParameters
    $retireParameters.Confirm = $false
    foreach ($deployment in (Get-SyzygyServiceVmStopTarget -RepoRoot $repoRoot)) {
        if (-not $deployment.VMName -or $deployment.VMName -ceq $vmNames[$deployment.Key]) { continue }
        if (-not $PSCmdlet.ShouldProcess($deployment.VMName, 'Retire the Syzygy VM for the previous host address')) {
            if ($WhatIfPreference) { continue }
            throw "Retirement of '$($deployment.VMName)' was declined. The new Syzygy service VMs were not started."
        }
        # This script's Stop preference reaches the hosted stop script, where an error
        # becomes terminating; the reason then joins the retirement message.
        $reason = ''
        try {
            & (Join-Path $serviceDirectory $deployment.StopScript) -VMName $deployment.VMName @retireParameters
            $retired = $?
        } catch {
            $retired = $false
            $reason = " $($_.Exception.Message)"
        }
        if (-not $retired) {
            throw "Could not retire '$($deployment.VMName)' for the previous host address.$reason The new Syzygy service VMs were not started."
        }
    }

    # --- REGION: Ensure this Syzygy's pool
    # Pool-control reports this pool to a joining host as the one to join, so
    # it exists before pool-control starts. -IfMissing leaves a pool an
    # operator paused or drained as it is, and a 'default' pool from an older
    # lab stays beside it. The store is the one on the pool storage, which the
    # pool-control VM mounts too. Its path is built from the local mount point,
    # so the point must be proven to hold the configured share first: a point
    # still mapping the NAS root or an older LabFolder would put the store
    # outside this Syzygy's LabFolder.
    if (-not $WhatIfPreference) {
        Import-Module (Join-Path $modulesDirectory 'Test.Config.psm1') -Global -DisableNameChecking -Verbose:$false
        Import-Module (Join-Path $modulesDirectory 'Test.PoolStorage.psm1') -Global -DisableNameChecking -Verbose:$false
        $syzygyName = Get-SyzygyName -RepoRoot $repoRoot -HostType $hostType
        $testConfig = Read-TestConfig -Path (Join-Path $repoRoot 'test/test.config.yml') -NoCache
        $poolStorage = Get-YurunaPoolStorageConfig -Config $testConfig -WarningAction SilentlyContinue
        # An explicit store keeps precedence over the LabFolder one, so a store
        # elsewhere is reported, not replaced. The read-only proxy route that the
        # lab token and host sync write serves the LabFolder store and passes the
        # check. URL credentials are left out of the message.
        $configuredStore = "$($testConfig.pool.configurationGitUrl)".Trim()
        if ($poolStorage -and $configuredStore -and -not (Test-PoolStorageLabFolderLocation -Location $configuredStore -Config $testConfig)) {
            $shownStore = $configuredStore -replace '^([A-Za-z][A-Za-z0-9+.-]*://)[^/@]+@', '$1'
            Write-Warning "pool.configurationGitUrl in test.config.yml names '$shownStore', outside this Syzygy's LabFolder storage $($poolStorage.NetworkPath). The pool-control service and pool commands use that store, so they do not see the pool this run creates in the LabFolder. The caching proxy's /pool-configuration.git route serves the LabFolder store."
        }
        if (-not $poolStorage -or -not $poolStorage.LocalPath) {
            Write-Warning "The pool '$syzygyName' was not created because the pool storage has no local path. Hosts that join this lab stay unassigned until it exists."
        } elseif (-not (Connect-YurunaPoolStorage -Config $poolStorage -Confirm:$false)) {
            Write-Warning "The pool '$syzygyName' was not created because $($poolStorage.LocalPath) does not hold the pool storage $($poolStorage.NetworkPath). Hosts that join this lab stay unassigned until it exists."
        } else {
            # An admin clone of its own: the shared one outlives the store it was cloned
            # from, and once the LabFolder's store is recreated it holds history the new
            # store lacks, which every later pool step refuses to reset.
            $poolClone = Join-Path ([IO.Path]::GetTempPath()) ('yuruna-syzygy-pool-' + [guid]::NewGuid().ToString('N'))
            $poolFailures = [Collections.Generic.List[string]]::new()
            $global:LASTEXITCODE = 0
            try {
                # Errors are collected, not shown, so the operator reads one warning that
                # names the pool and the reason; a terminating error inside the pool
                # command must not end the start before any service VM.
                & (Join-Path $repoRoot 'test/pool/New-Pool.ps1') -PoolId $syzygyName -IfMissing -ConfigurationGitUrl (Join-Path $poolStorage.LocalPath 'pool-configuration.git') -ConfigurationDir $poolClone 2>&1 | ForEach-Object {
                    if ($_ -is [Management.Automation.ErrorRecord]) { $poolFailures.Add("$($_.Exception.Message)".Trim()) } else { $_ }
                }
                if ($LASTEXITCODE -and -not $poolFailures.Count) { $poolFailures.Add("New-Pool.ps1 exited with code $LASTEXITCODE.") }
            } catch {
                $poolFailures.Add("$($_.Exception.Message)".Trim())
            } finally {
                # New-Pool keeps its clone locked for the life of the process, and this
                # session outlives the start.
                if (Get-Command Unlock-YurunaPoolConfigurationClone -ErrorAction SilentlyContinue) { Unlock-YurunaPoolConfigurationClone -All }
                Remove-Item -LiteralPath $poolClone, "$poolClone.lock" -Recurse -Force -ErrorAction SilentlyContinue -Confirm:$false
            }
            if ($poolFailures.Count) {
                Write-Warning "The pool '$syzygyName' could not be created. $($poolFailures -join ' ') Hosts that join this lab stay unassigned until it exists."
            }
        }
    }

    # --- REGION: Start the service VMs
    if ($useDefaultMac) {
        $MacAddress = switch ($hostType) {
            'host.ubuntu.kvm'      { '42:42:42:42:42:42' }
            'host.windows.hyper-v' { '42:42:42:42:42:43' }
            'host.macos.utm'       { '42:42:42:42:42:44' }
        }
    }
    if ($storageBinding -and $storageBinding.Rebuild) { $serviceParameters.ForceRebuild = $true }
    $startFailed = $false
    & (Join-Path $serviceDirectory 'Start-CachingProxyServiceVM.ps1') -VMName $vmNames['caching-proxy'] -MacAddress $MacAddress -AllowPseudoLocale -SkipGitMirrorTokenPrompt -DashboardLine $dashboardLine @serviceParameters
    if (-not $?) { throw 'Caching proxy startup or pool CA recovery failed; other service starts were not attempted.' }
    # The other three do not depend on each other: a start that fails, or that throws
    # under this script's Stop preference, is reported and the next one still runs.
    try {
        & (Join-Path $serviceDirectory 'Start-StashServiceVM.ps1') -VMName $vmNames['stash'] -AllowPseudoLocale @serviceParameters
        if (-not $?) { $startFailed = $true }
    } catch {
        $startFailed = $true
        Write-Warning "The stash service did not start: $($_.Exception.Message)"
    }
    try {
        & (Join-Path $serviceDirectory 'Start-PoolControlServiceVM.ps1') -VMName $vmNames['pool-control'] -AllowPseudoLocale @serviceParameters
        if (-not $?) { $startFailed = $true }
    } catch {
        $startFailed = $true
        Write-Warning "The pool-control service did not start: $($_.Exception.Message)"
    }
    try {
        & (Join-Path $serviceDirectory 'Start-DownloadAgentServiceVM.ps1') -VMName $vmNames['download-agent'] -AllowPseudoLocale @serviceParameters
        if (-not $?) { $startFailed = $true }
    } catch {
        $startFailed = $true
        Write-Warning "The download-agent service did not start: $($_.Exception.Message)"
    }
    if ($startFailed) { $run.HasProblems = $true }

    # --- REGION: Service storage
    # A start reports its VM ready once the service answers, mounted share or not.
    if (-not $WhatIfPreference -and -not (Confirm-LabServiceStorage -RepoRoot $repoRoot -HostType (Get-HostType) -SkipCredentialPrompt:$keepSettings)) {
        throw 'Syzygy startup could not verify all service NAS mounts. See the service storage warnings above.'
    }
    if ($storageBinding -and $storageBinding.Rebuild -and -not $startFailed) {
        Save-SyzygyStorageBinding -RepoRoot $repoRoot -Binding $storageBinding -Confirm:$false
    }
}
try {
    # Track diagnostics as they reach the console. Caught probe failures and
    # suppressed diagnostics do not color an otherwise clean run yellow.
    & $startServices 3>&1 2>&1 | ForEach-Object {
        if ($_ -is [Management.Automation.WarningRecord]) {
            $run.HasProblems = $true
            Write-Warning $_.Message -WarningAction Continue
        } elseif ($_ -is [Management.Automation.ErrorRecord]) {
            $run.HasProblems = $true
            Write-Error -ErrorRecord $_ -ErrorAction Continue
        } else { $_ }
    }
} catch {
    if (-not $dashboardLine.Value) { throw }
    $run.HasProblems = $true
    # Report before the dashboard in finally. A rethrow would make the shell
    # print the error after the dashboard.
    Write-Error -ErrorRecord $_ -ErrorAction Continue
    exit 1
} finally {
    $env:YURUNA_UTM_SERVICE_NETWORK_MODE = $savedUtmNetworkMode
    if ($verboseRun) { $env:YURUNA_LOG_LEVEL = $savedLogLevel }
    # Service starts set global preferences on every run, not only a verbose one. The
    # restore is not part of what -WhatIf previews or -Confirm asks about.
    foreach ($saved in $savedPreferences) {
        if ($saved.Exists) { Set-Variable -Scope Global -Name $saved.Name -Value $saved.Value -Confirm:$false -WhatIf:$false }
        else { Remove-Variable -Scope Global -Name $saved.Name -ErrorAction SilentlyContinue -Confirm:$false -WhatIf:$false }
    }
    if ($dashboardLine.Value) {
        $color = if ($run.HasProblems) { 'Yellow' } else { 'Green' }
        Write-Host ''
        Write-Host $dashboardLine.Value -ForegroundColor $color
    }
}
