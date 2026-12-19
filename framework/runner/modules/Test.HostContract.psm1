<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42a04c70-e7da-4354-977e-5dd4778e74a0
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

# See https://yuruna.link/4213a0b3-007b

# See https://yuruna.link/4213a0b3-007c
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))) 'framework/automation/Yuruna.Common.psm1') -Global -Force -DisableNameChecking

$siblingModules = @(
    'Test.HostDetection.psm1',
    'Test.HostCondition.psm1',
    'Test.HostGit.psm1',
    'Test.HostBootstrap.psm1'
)
foreach ($mod in $siblingModules) {
    $p = Join-Path $PSScriptRoot $mod
    if (Test-Path $p) {
        Import-Module $p -Global -Force -DisableNameChecking
    }
}

function Stop-ConcurrentVM {
    <#
    .SYNOPSIS
        Stop every running VM the cycle is not allowed to share the host
        with. Returns $true when none remain running.
    .DESCRIPTION
        A leftover guest from a cycle that died before its teardown keeps
        running, and the next cycle cannot use the host until it is gone.
        Telling the operator to stop it by hand turns one failed cycle into
        an indefinite outage: the sweep that would clear it only runs once a
        cycle starts, and the cycle refuses to start while it is running.
        This breaks that loop by issuing the stop the operator would have
        typed.

        Stops, never deletes. A running VM this function does not recognize
        may be something the operator cares about; a stop is recoverable and
        a delete is not. Guests that are the framework's own to discard are
        removed by name prefix in the cycle sweep (Remove-TestVM.ps1),
        where the prefix is what proves they are disposable.

        Host-neutral: enumeration and lifecycle both go through the host
        contract, so this behaves the same on UTM, Hyper-V and libvirt.
    .PARAMETER AlwaysAllow
        VM names that may keep running. The service VMs are infrastructure the
        cycle CONSUMES, not competitors for the host: the caching proxy serves
        every guest install, the stash service receives the build's binaries, and
        the pool control service serves the configuration store, and the download
        agent supplies base images. Stopping one at cycle
        start does not free the host for the cycle, it removes something the
        cycle is about to require -- the stash service in particular fails the
        very first orchestration step, which refuses to provision when nothing
        answers /healthz.

        A service VM stopped this way is also stopped WITHOUT its marker being
        cleared (Stop-StashVM.ps1 owns that), so the dashboard keeps
        advertising a service that is no longer running.

        The defaults allow the four shipped service VM names and Syzygy's
        address-derived names. Pass an explicit list to use different names.
    .PARAMETER ExceptVMName
        A VM to leave alone -- the dev loop where an operator re-runs a
        sequence against a guest they left up on purpose.
    .OUTPUTS
        [bool] $true when it enumerated the host and nothing disallowed is
        still running; $false when a VM would not stop, or when the host could
        not be enumerated (no driver loaded, or the inventory failed). It does
        not decide whether a cycle may start -- Get-VMAdmission does, from a
        fresh read -- and its return never claims a clean host it did not see.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [string[]]$AlwaysAllow = (Get-YurunaServiceVMName),
        [string]$ExceptVMName
    )
    if (-not (Get-Command Get-VMName -ErrorAction SilentlyContinue)) {
        Write-Verbose "Stop-ConcurrentVM: no host driver loaded; nothing was enumerated."
        return $false
    }
    try {
        $all = @(Get-VMName)
    } catch {
        # "Could not ask the host" is not "nothing is running". Report it and
        # say so in the return value; the admission check that follows decides
        # whether a cycle may start on a host that could not be read.
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_2cf896e3e62bdec5' -Arguments @{ message = "$($_.Exception.Message)" })
        return $false
    }
    $allowSyzygyNames = -not $PSBoundParameters.ContainsKey('AlwaysAllow')
    $stillRunning = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $all) {
        if ($AlwaysAllow -contains $name -or ($allowSyzygyNames -and (Test-YurunaSyzygyServiceVMName -VMName $name))) { continue }
        if ($ExceptVMName -and $name -eq $ExceptVMName) { continue }
        if ((Get-VMState -VMName $name) -ne 'running') { continue }
        if (-not $PSCmdlet.ShouldProcess($name, (Format-YurunaOperatorMessage -Key 'runner.operator_984c43950954554c'))) { continue }
        # Progress goes to the information stream, never the success stream:
        # this function's output IS its return value, so a Write-Output here
        # would make it return an array whose truthiness is always $true --
        # a caller testing `-not (Stop-ConcurrentVM)` would then never refuse.
        Write-Information -MessageData (Format-YurunaOperatorMessage -Key 'runner.operator_56c32c1062db2379' -Arguments @{ name = "$name" }) -InformationAction Continue
        try {
            [void](Stop-YurunaVMForce -VMName $name -Confirm:$false)
        } catch {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_c28697ef783ec9f0' -Arguments @{ name = "$name"; message = "$($_.Exception.Message)" })
        }
        if ((Get-VMState -VMName $name) -eq 'running') { [void]$stillRunning.Add($name) }
    }
    if ($stillRunning.Count -gt 0) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_e10e72b69afe78cd' -Arguments @{ join = "$($stillRunning -join ', ')" })
        return $false
    }
    return $true
}

function Get-VMAdmission {
    <#
    .SYNOPSIS
        One answer to "is the host free of VMs a cycle may not share it with?":
        clear, occupied or unknown.
    .DESCRIPTION
        Two cycles on one VM set corrupt each other, so a cycle may start only on
        a host it has positively found empty of other guests. That is a three-way
        question, not a boolean:

          clear     the inventory was read and nothing outside the allowlist is
                    running.
          occupied  at least one VM outside the allowlist is running.
          unknown   the inventory could not be read, or the state of some VM could
                    not be determined, on every attempt. Nothing was seen
                    running, and nothing was shown not to be.

        "Could not ask the host" is never "nothing is running". A host contract
        driver throws when its inventory fails, and reports a VM whose state it
        cannot determine as 'unknown'; both land here as unknown, after a bounded
        number of re-reads, because a CLI that is merely slow answers the second
        time and one that is wedged does not. A VM seen running decides the answer
        immediately, whatever else could not be read.
    .PARAMETER AlwaysAllow
        VM names that may keep running: the service VMs, which are infrastructure
        the cycle consumes (see Stop-ConcurrentVM).
    .PARAMETER ExceptVMName
        A VM to leave out of the question -- the dev loop where an operator
        re-runs a sequence against a guest they left up on purpose.
    .PARAMETER MaxProbes
        How many times the inventory is read before the answer is unknown.
    .PARAMETER ProbeDelaySeconds
        Pause between reads.
    .OUTPUTS
        [pscustomobject] State (clear | occupied | unknown), Reason (ok |
        running-vm | no-host-driver | inventory-failed | state-unverified),
        Occupants (the running VMs), Probes (reads made), Detail.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string[]]$AlwaysAllow = (Get-YurunaServiceVMName),
        [string]$ExceptVMName,
        [ValidateRange(1, 10)][int]$MaxProbes = 3,
        [ValidateRange(0, 60)][int]$ProbeDelaySeconds = 3
    )
    $verdict = {
        param([string]$State, [string]$Reason, [string[]]$Occupants, [int]$Probes, [string]$Detail)
        [pscustomobject]@{ State = $State; Reason = $Reason; Occupants = @($Occupants); Probes = $Probes; Detail = $Detail }
    }
    if (-not (Get-Command Get-VMName -ErrorAction SilentlyContinue) -or -not (Get-Command Get-VMState -ErrorAction SilentlyContinue)) {
        return (& $verdict 'unknown' 'no-host-driver' @() 0 'the host driver functions Get-VMName and Get-VMState are not loaded')
    }
    $allowSyzygyNames = -not $PSBoundParameters.ContainsKey('AlwaysAllow')
    $reason = 'inventory-failed'
    $detail = ''
    for ($probe = 1; $probe -le $MaxProbes; $probe++) {
        $running = [System.Collections.Generic.List[string]]::new()
        $unverified = [System.Collections.Generic.List[string]]::new()
        $failure = ''
        $names = @()
        try { $names = @(Get-VMName) } catch { $failure = "the inventory failed: $($_.Exception.Message)" }
        if (-not $failure) {
            foreach ($name in $names) {
                if ($AlwaysAllow -contains $name -or ($allowSyzygyNames -and (Test-YurunaSyzygyServiceVMName -VMName $name))) { continue }
                if ($ExceptVMName -and $name -eq $ExceptVMName) { continue }
                $state = 'unknown'
                try { $state = [string](Get-VMState -VMName $name) } catch { $state = 'unknown' }
                if ($state -eq 'running') { [void]$running.Add($name) }
                elseif ($state -notin @('stopped', 'absent')) { [void]$unverified.Add($name) }
            }
        }
        if ($running.Count -gt 0) { return (& $verdict 'occupied' 'running-vm' $running.ToArray() $probe '') }
        if (-not $failure -and $unverified.Count -eq 0) { return (& $verdict 'clear' 'ok' @() $probe '') }
        $reason = if ($failure) { 'inventory-failed' } else { 'state-unverified' }
        $detail = if ($failure) { $failure } else { "the state of $($unverified -join ', ') could not be determined" }
        if ($probe -lt $MaxProbes -and $ProbeDelaySeconds -gt 0) { Start-Sleep -Seconds $ProbeDelaySeconds }
    }
    return (& $verdict 'unknown' $reason @() $MaxProbes $detail)
}

function Write-VMAdmissionRecord {
    <#
    .SYNOPSIS
        Records the cycle-start admission verdict beside the other runtime
        sidecars, so the runner that spawned this process can say WHY the cycle
        did not run.
    .DESCRIPTION
        The refusing process exits with a bare code, and a bare code reads as
        "the tests failed". The outer runner picks this record up (when it is
        newer than the cycle it just ran) to name the fault for what it is: a
        host that could not show it was free of other guests. Written on every
        verdict, a clear one included, so a later cycle's record replaces an
        older refusal instead of leaving it to be read as current.
    .PARAMETER StoppedVM
        Each VM admission found running and stopped (or tried to stop), as its
        hypervisor reported it just before the stop (Get-VMPlatformState).
    .OUTPUTS
        [bool] $true when the record was written.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]$Admission,
        [string]$HostPlatform,
        [string]$RuntimeDir = $env:YURUNA_RUNTIME_DIR,
        [object[]]$StoppedVM = @()
    )
    if ([string]::IsNullOrWhiteSpace($RuntimeDir) -or -not (Test-Path -LiteralPath $RuntimeDir -PathType Container)) { return $false }
    if (-not (Get-Command Write-YurunaStateFileJson -ErrorAction SilentlyContinue)) {
        $stateModule = Join-Path $PSScriptRoot 'Test.StateFile.psm1'
        if (Test-Path -LiteralPath $stateModule) { Import-Module $stateModule -Global -ErrorAction SilentlyContinue }
        if (-not (Get-Command Write-YurunaStateFileJson -ErrorAction SilentlyContinue)) { return $false }
    }
    $path = Join-Path $RuntimeDir 'vm-admission.json'
    if (-not $PSCmdlet.ShouldProcess($path, 'Record the VM admission verdict')) { return $false }
    $record = [ordered]@{
        schemaVersion = 1
        state         = [string]$Admission.State
        reason        = [string]$Admission.Reason
        occupants     = @($Admission.Occupants)
        stoppedVms    = @($StoppedVM)
        probes        = [int]$Admission.Probes
        detail        = [string]$Admission.Detail
        hostPlatform      = [string]$HostPlatform
        observedUtc   = (Get-Date).ToUniversalTime().ToString('o', [Globalization.CultureInfo]::InvariantCulture)
    }
    return [bool](Write-YurunaStateFileJson -Path $path -InputObject $record -Depth 4 -Confirm:$false)
}

function Get-VMPlatformState {
    <#
    .SYNOPSIS
        One VM as its hypervisor reports it: name, state, uptime and creation
        time. Never throws.
    .DESCRIPTION
        The state is the platform's own word, read through the driver's
        bounded state read, because Get-VMState folds the words that tell a
        restored VM from an abandoned one: Hyper-V Saved and Off, UTM suspended
        and stopped, libvirt paused and shut off all read 'stopped' there.
        Hyper-V's read (Resolve-HyperVVM) also carries the VM's uptime and
        creation time; UTM's (Get-VMStateRecord) and libvirt's
        (Get-KvmDomainState) carry neither, so those stay $null. A driver with
        none of these reads answers through Get-VMState. A read that fails or
        does not answer is 'unknown' with its reason: the reading is evidence
        for the admission stop and the cycle-start sweep, never a condition on
        either.
    .OUTPUTS
        [ordered] name, state, uptimeSeconds, createdUtc, and reason when the
        state is 'unknown'.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][string]$VMName)
    $record = [ordered]@{ name = $VMName; state = 'unknown'; uptimeSeconds = $null; createdUtc = $null }
    $reason = ''
    try {
        if (Get-Command Resolve-HyperVVM -ErrorAction SilentlyContinue) {
            $resolved = Resolve-HyperVVM -VMName $VMName
            if ($resolved.Presence -eq 'present') {
                $record.state = [string]$resolved.VM.State
                if ($resolved.VM.Uptime -is [timespan]) { $record.uptimeSeconds = [long]$resolved.VM.Uptime.TotalSeconds }
                $created = $resolved.VM.CreationTime
                if ($created -is [datetime] -and $created -ne [datetime]::MinValue) {
                    $record.createdUtc = $created.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                }
            } else {
                $record.state = [string]$resolved.Presence
                $reason = [string]$resolved.Cause
            }
        } elseif (Get-Command Get-VMStateRecord -ErrorAction SilentlyContinue) {
            $read = Get-VMStateRecord -VMName $VMName
            $record.state = if ([string]$read.RawState) { [string]$read.RawState } else { [string]$read.State }
            $reason = [string]$read.Reason
        } elseif (Get-Command Get-KvmDomainState -ErrorAction SilentlyContinue) {
            $read = Get-KvmDomainState -VMName $VMName
            $record.state = if ([string]$read.Raw) { [string]$read.Raw } else { [string]$read.State }
            $reason = [string]$read.Reason
        } else {
            $record.state = [string](Get-VMState -VMName $VMName)
        }
    } catch {
        $record.state = 'unknown'
        $reason = $_.Exception.Message
    }
    if (-not $record.state) { $record.state = 'unknown' }
    if ($record.state -eq 'unknown') { $record.reason = if ($reason) { $reason } else { 'unclassified' } }
    return $record
}

function Invoke-HostVMAdmission {
    <#
    .SYNOPSIS
        The cycle-start check every entry point runs: stop what is left over,
        then require the host to be provably free of other guests.
    .DESCRIPTION
        One implementation for the runner, the project run and the sequence
        runner, so the three cannot disagree about what a host must look like
        before a cycle starts. A leftover guest from a cycle that died before its
        teardown is the common case, and refusing over it strands the host (the
        sweep that would remove it only runs once a cycle starts), so a running
        guest is stopped first and the host asked again. What is left decides:

          clear     proceed.
          occupied  refuse. A guest would not stop, or is not the framework's to
                    stop; the message names it.
          unknown   refuse. The host could not show it was free. Proceeding on a
                    guess is how two cycles end up on one VM set; refusing costs
                    one cycle on a host whose hypervisor CLI is wedged, and says
                    so.

        The verdict is recorded (Write-VMAdmissionRecord) whatever it is, with
        each guest it stopped as its hypervisor reported it just before the
        stop. The caller exits on anything but 'clear': 1 for occupied, 2
        (cannot run) for unknown, so the two read differently to whoever looks
        at the exit code.
        On a clear host the driver's Repair-VMStorageLocation, where it has one,
        then finishes any rename an interrupted snapshot promotion left half done.
    .PARAMETER HostPlatform
        The host platform string; on macOS UTM an occupied host also gets that
        driver's explanation of why concurrent guests split the vmnet bridge.
    .PARAMETER ExceptVMName
        A VM to leave alone (the dev loop's target).
    .OUTPUTS
        [pscustomobject] the Get-VMAdmission verdict of the final read.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string]$HostPlatform,
        [string]$ExceptVMName,
        [ValidateRange(1, 10)][int]$MaxProbes = 3,
        [ValidateRange(0, 60)][int]$ProbeDelaySeconds = 3,
        [string]$RuntimeDir = $env:YURUNA_RUNTIME_DIR
    )
    $admission = Get-VMAdmission -ExceptVMName $ExceptVMName -MaxProbes $MaxProbes -ProbeDelaySeconds $ProbeDelaySeconds
    $stoppedVms = @()
    if ($admission.State -eq 'occupied') {
        # Read before the stop: afterwards a guest the hypervisor restored and
        # ran reads as one that never started (Hyper-V Off with no uptime), and
        # the cycle-start sweep that records the leftover guests runs later.
        $stoppedVms = @(foreach ($name in @($admission.Occupants)) { Get-VMPlatformState -VMName $name })
        $null = Stop-ConcurrentVM -ExceptVMName $ExceptVMName
        $admission = Get-VMAdmission -ExceptVMName $ExceptVMName -MaxProbes $MaxProbes -ProbeDelaySeconds $ProbeDelaySeconds
    }
    switch ($admission.State) {
        'occupied' {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.vm_admission_occupied' -Arguments @{ occupants = "$($admission.Occupants -join ', ')" })
            if ($HostPlatform -eq 'host.macos.utm' -and (Get-Command Assert-NoConcurrentUtmVM -ErrorAction SilentlyContinue)) {
                $null = Assert-NoConcurrentUtmVM -ExceptVMName $ExceptVMName
            }
        }
        'unknown' {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.vm_admission_unknown' -Arguments @{ probes = "$($admission.Probes)"; reason = "$($admission.Reason)"; detail = "$($admission.Detail)" })
        }
    }
    # A clear host runs no guest, which is when a rename that an interrupted
    # snapshot promotion left half done can be finished: before this cycle's
    # sweep or builds reach the directory it vacated. Never part of the verdict:
    # a driver without the repair, or a repair that fails, admits the host the
    # same, and every delete stays reference-checked.
    if ($admission.State -eq 'clear' -and (Get-Command Repair-VMStorageLocation -ErrorAction SilentlyContinue)) {
        try {
            $null = Repair-VMStorageLocation -Confirm:$false
        } catch {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.vm_storage_reconcile_failed' -Arguments @{ message = "$($_.Exception.Message)" })
        }
    }
    $null = Write-VMAdmissionRecord -Admission $admission -HostPlatform $HostPlatform -RuntimeDir $RuntimeDir -StoppedVM $stoppedVms -Confirm:$false
    return $admission
}

Export-ModuleMember -Function Get-HostPlatform, Get-HostDriverPath, Invoke-LibvirtGroupReExecIfNeeded, Initialize-YurunaHost, Get-GuestList, Test-GuestFolder, Get-TestVMName, Test-ElevationRequired, Test-HostRequirement, Assert-HostConditionSet, Get-HostConditionVerdict, Initialize-SudoCache, Install-PowerShellYamlIfMissing, Install-PSScriptAnalyzerIfMissing, Set-MacHostConditionSet, Set-MacUtmctlLink, Get-MacUtmctlRemediation, Set-MacScreenLockState, Get-MacScreenLockManualCommand, Get-MacScreenLockIssue, Get-MacSessionKind, Get-MacTccSubjectName, Get-MacOperatorGrant, Get-MacOperatorGrantState, Get-MacOperatorGrantInstruction, Assert-MacOperatorGrant, Invoke-MacOperatorGrantAssist, Set-WindowsHostConditionSet, Invoke-GitPull, Get-CurrentGitCommit, Get-FileLockingProcess, Update-ProjectClone, Test-GitRemoteAuthFailure, Write-GitAuthRefreshBanner, Stop-ConcurrentVM, Get-VMAdmission, Write-VMAdmissionRecord, Get-VMPlatformState, Invoke-HostVMAdmission, Get-MacDisplayScaleProfile, Get-MacDisplayScaleIssue, Get-WindowsDisplayScaleSetting, Get-WindowsDisplayScaleIssue
