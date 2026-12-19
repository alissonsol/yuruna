<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42876323-908f-424a-bc58-2069b325aa64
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

# Chain planning + chain execution helpers for Debug-TestSequence.ps1; each
# function's inputs and return shape are in its own .SYNOPSIS block below.
# Every input arrives by parameter (no script-scope reads) so a test harness
# can call these with fixture data. The host-driver-resolved $VMName and
# Invoke-Sequence's $ShowSensitive switch are passed through verbatim.
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Test.SnapshotManifest.psm1') -DisableNameChecking -Global

function Assert-ManagedSnapshotProducer {
    <#
    .SYNOPSIS
        An unmanaged save uses the initial VM name. Only a managed save can use the new name.
    #>
    [CmdletBinding()]
    param([System.Collections.IList]$Entries, [string]$SnapshotID)
    $found = $false
    $failure = "$(Format-YurunaOperatorMessage -Key 'runner.operator_b4188041c1c0989b') [saveDiskSnapshot=$SnapshotID, snapshotPolicy]"
    foreach ($entry in $Entries) {
        $steps = @($entry.sequence.steps)
        while ($steps.Count) {
            foreach ($step in $steps) {
                if ($step.action -ne 'saveDiskSnapshot' -or $step.id -ne $SnapshotID) { continue }
                if (-not $entry.sequence.snapshotPolicy) { throw $failure }
                $found = $true
            }
            $steps = @($steps | ForEach-Object { if ($_.steps) { $_.steps } })
        }
    }
    if (-not $found) { throw $failure }
}

function Resolve-TestSequencePlan {
    <#
    .SYNOPSIS
        Build the chain plan + entries for Debug-TestSequence and detect a
        warm-path requiresSnapshot.
    .DESCRIPTION
        Walks the named sequence's baseline chain via
        Resolve-SequenceDependencyChain, reads
        each entry's YAML, computes per-entry stepCount + globalStart,
        and -- when the top-level declares requiresSnapshot.id with a
        persisted snapshot already on the host -- drops every prereq so
        the truncated chain runs only the top-level entry against the
        persisted VM (warm path).
    .PARAMETER RepoRoot
        Yuruna root directory that contains operate/ and framework/.
    .PARAMETER SequencesDir
        sequences/ dir under the framework tree.
    .PARAMETER HostPlatform
        host.windows.hyper-v / host.macos.utm / host.ubuntu.kvm.
    .PARAMETER SequenceName
        Base name of the top-level sequence (no .yml).
    .PARAMETER OSKey
        Guest OS key (the GuestKey with the leading "guest." stripped),
        used by Resolve-SequenceDependencyChain to partition the baseline
        graph.
    .PARAMETER SequencePathOverride
        When the user passed a path (not a name), forwards the top-level
        file directly to the planner via -TopLevelPath. Prereqs still
        resolve via the standard search.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory=$true)][string]$RepoRoot,
        [Parameter(Mandatory=$true)][string]$SequencesDir,
        [Parameter(Mandatory=$true)][string]$HostPlatform,
        [Parameter(Mandatory=$true)][string]$SequenceName,
        [Parameter(Mandatory=$true)][string]$OSKey,
        [string]$SequencePathOverride = $null
    )

    $plannerArgs = @{
        RepoRoot     = $RepoRoot
        SequencesDir = $SequencesDir
        HostPlatform     = $HostPlatform
        SequenceName = $SequenceName
        OSKey        = $OSKey
    }
    if ($SequencePathOverride) { $plannerArgs.TopLevelPath = $SequencePathOverride }
    $ChainPlan = Resolve-SequenceDependencyChain @plannerArgs
    $effectiveUser   = $ChainPlan.effectiveUsername
    $effectiveHost   = $ChainPlan.effectiveHostname
    $effectiveMemory = $ChainPlan.effectiveMemoryStartupBytes
    $effectiveCores  = $ChainPlan.effectiveCores
    $effectiveExposeVirt = $ChainPlan.effectiveExposeVirtualizationExtensions

    # Build (name, path, sequence, stepCount, globalStart) per chain entry
    # using the planner's chainPaths map. Re-reading the YAML here (vs.
    # returning parsed sequences from the planner) keeps the planner's
    # return type simple; YAML parse cost is trivial next to running steps.
    $ChainEntries = New-Object System.Collections.Generic.List[object]
    $globalCount = 0
    foreach ($name in $ChainPlan.fullChain) {
        $path = $ChainPlan.chainPaths[$name]
        if (-not $path) {
            $searched = Get-SequenceSearchPath -SequencesDir $SequencesDir -Name $name -HostPlatform $HostPlatform -RepoRoot $RepoRoot
            Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_9b3ed84eefe28021' -Arguments @{ name = "$name"; sequenceName = "$SequenceName" })
            # Status via Write-Information, never Write-Output: this function's
            # return value is captured (`$plan = Resolve-TestSequencePlan`), so a
            # Write-Output string would join the returned hashtable into an array
            # (the pipeline-pollution trap). A later `$plan.chainEntries` member
            # access would then enumerate and unwrap a single warm-path entry to a
            # bare object, failing the chain runner's [IList] binding.
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_bb6ea47ea248dbf6') -InformationAction Continue
            foreach ($p in $searched) { Write-Information "  $p" -InformationAction Continue }
            return @{
                chainEntries       = $null
                chainPlan          = $ChainPlan
                effectiveUser      = $effectiveUser
        effectiveHost      = $effectiveHost
                effectiveMemoryStartupBytes = $effectiveMemory
                effectiveCores     = $effectiveCores
                effectiveExposeVirtualizationExtensions = $effectiveExposeVirt
                chainTotalSteps    = 0
                requiredSnapshotId = $null
                warmPath           = $false
                resolveFailed      = $true
            }
        }
        $seq = Read-SequenceFile -Path $path
        $count = @($seq.steps).Count
        $ChainEntries.Add([pscustomobject]@{
            name        = $name
            path        = $path
            sequence    = $seq
            stepCount   = $count
            globalStart = ($globalCount + 1)
        })
        $globalCount += $count
    }
    $ChainTotalSteps = $globalCount

    if ($ChainPlan.fullChain.Count -gt 1) {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_84795985ec3433c6' -Arguments @{ join = "$($ChainPlan.fullChain -join ' -> ')" }) -InformationAction Continue
    } else {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_57d386e54fe5ebcf' -Arguments @{ fullChain = "$($ChainPlan.fullChain[0])" }) -InformationAction Continue
    }

    # --- REGION: requiresSnapshot warm-path probe
    # See https://yuruna.link/4213a0b3-0167
    $requiredSnapshotID = $null
    $warmPath           = $false
    $macAddressKey      = ''
    $topLevelEntry      = $ChainEntries[$ChainEntries.Count - 1]
    if ($topLevelEntry.sequence.requiresSnapshot -is [System.Collections.IDictionary] -and
        $topLevelEntry.sequence.requiresSnapshot.Contains('id') -and
        $topLevelEntry.sequence.requiresSnapshot.id) {
        $requiredSnapshotID = [string]$topLevelEntry.sequence.requiresSnapshot.id
    }
    if ($requiredSnapshotID) {
        $logicalID = $requiredSnapshotID
        $policy = $topLevelEntry.sequence.snapshotPolicy
        # Distinguish "snapshot absent" (a normal cold-path build) from "could
        # not determine" (a probe error). Treating a query failure as absent
        # would trigger a full cold rebuild whose saveDiskSnapshot renames a
        # build VM onto <X> -- clobbering a snapshot that may in fact exist.
        # Retry briefly to ride out a transient hypervisor blip; if the probe
        # still cannot answer, fail the plan loudly rather than silently
        # rebuilding on an unconfirmed "absent".
        $snapPresent     = $false
        $probeDetermined = $false
        $probeError      = $null
        for ($probeAttempt = 1; $probeAttempt -le 3 -and -not $probeDetermined; $probeAttempt++) {
            try {
                if ($policy) { $requiredSnapshotID = Resolve-ManagedSnapshotID -SnapshotID $logicalID }
                $snapPresent     = [bool](Test-VMDiskSnapshot -VMName $requiredSnapshotID -ID $requiredSnapshotID)
                $probeDetermined = $true
            } catch {
                $probeError = $_.Exception.Message
                if ($probeAttempt -lt 3) { Start-Sleep -Milliseconds (250 * $probeAttempt) }
            }
        }
        if (-not $probeDetermined) {
            $message = Format-YurunaOperatorMessage -Key 'runner.operator_cd765839a3cbe235' -Arguments @{ requiredSnapshotId = "$requiredSnapshotID"; probeError = "$probeError" }
            Write-Warning $message
            return @{
                errorMessage       = $message
                chainEntries       = $null
                chainPlan          = $ChainPlan
                effectiveUser      = $effectiveUser
        effectiveHost      = $effectiveHost
                effectiveMemoryStartupBytes = $effectiveMemory
                effectiveCores     = $effectiveCores
                effectiveExposeVirtualizationExtensions = $effectiveExposeVirt
                chainTotalSteps    = 0
                requiredSnapshotId = $requiredSnapshotID
                warmPath           = $false
                resolveFailed      = $true
            }
        }
        if ($policy -and ($snapPresent -or $requiredSnapshotID -ne $logicalID)) {
            try {
                $reuse = $null
                if ($snapPresent) {
                    $identity = Get-SnapshotSourceIdentity -RepoRoot $RepoRoot -GuestKey "guest.$OSKey" `
                        -Policy $policy -Variables $ChainPlan.effectiveVariables
                    $reuse = Test-SnapshotReusePolicy -VMName $requiredSnapshotID -SnapshotID $requiredSnapshotID `
                        -HostPlatform $HostPlatform -Policy $policy -SourceIdentity $identity
                }
                $allocate = $reuse.ManifestMissing -and $policy.rebuildOnMismatch -eq $true -and $requiredSnapshotID -eq $logicalID
                if ($allocate -or ($requiredSnapshotID -ne $logicalID -and (-not $snapPresent -or $reuse.Status -eq 'stale'))) {
                    Assert-ManagedSnapshotProducer -Entries $ChainEntries -SnapshotID $logicalID
                }
                if ($allocate) {
                    # Keep the initial VM. The new name must be free before the build and at the save step.
                    $requiredSnapshotID = Resolve-ManagedSnapshotID -SnapshotID $logicalID -Allocate -Confirm:$false
                } elseif ($reuse.Status -eq 'stale' -and $policy.rebuildOnMismatch -eq $true) {
                    if (-not (Remove-StaleManagedSnapshot -SnapshotID $requiredSnapshotID -HostPlatform $HostPlatform `
                        -Policy $policy -SourceIdentity $identity -Confirm:$false)) {
                        throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_2751aa86523ed820')
                    }
                } elseif (-not $snapPresent) {
                    Assert-ManagedSnapshotDestination -SnapshotID $requiredSnapshotID
                } elseif ($reuse.Status -ne 'reusable') {
                    throw $reuse.Reason
                }
                if ($snapPresent -and $reuse.Status -ne 'reusable') {
                    Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_975dbdbeee0d6269' -Arguments @{ reason = "$($reuse.Reason)"; requiredSnapshotId = "$requiredSnapshotID" }) -InformationAction Continue
                    $snapPresent = $false
                }
            } catch {
                $message = Format-YurunaOperatorMessage -Key 'runner.operator_4b69403b63858415' -Arguments @{ requiredSnapshotId = "$requiredSnapshotID"; message = "$($_.Exception.Message)" }
                Write-Warning $message
                return @{
                    errorMessage = $message
                    chainEntries = $null; chainPlan = $ChainPlan
                    effectiveUser = $effectiveUser; effectiveHost = $effectiveHost
                    effectiveMemoryStartupBytes = $effectiveMemory; effectiveCores = $effectiveCores
                    effectiveExposeVirtualizationExtensions = $effectiveExposeVirt
                    chainTotalSteps = 0; requiredSnapshotId = $requiredSnapshotID
                    warmPath = $false; resolveFailed = $true
                }
            }
        }
        if ($snapPresent) {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_f89ff497e73a195c' -Arguments @{ requiredSnapshotId = "$requiredSnapshotID" }) -InformationAction Continue
            $warmPath = $true
            # Drop every prereq; keep only the top-level entry and rebase its
            # globalStart to 1 so -StartStep / -StopStep index into the
            # truncated step list naturally.
            $topLevelEntry.globalStart = 1
            $ChainEntries = New-Object System.Collections.Generic.List[object]
            [void]$ChainEntries.Add($topLevelEntry)
            $ChainTotalSteps = $topLevelEntry.stepCount
        } else {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_173d23fb320278cc' -Arguments @{ requiredSnapshotId = "$requiredSnapshotID" }) -InformationAction Continue
            # The VM with the name in requiresSnapshot.id keeps the address of its hostname.
            # A new VM with a different name must not use that address.
            if ($requiredSnapshotID -cne $logicalID) { $macAddressKey = $requiredSnapshotID }
        }
    }

    return @{
        chainEntries       = $ChainEntries
        chainPlan          = $ChainPlan
        effectiveUser      = $effectiveUser
        effectiveHost      = $effectiveHost
        effectiveMemoryStartupBytes = $effectiveMemory
        effectiveCores     = $effectiveCores
        effectiveExposeVirtualizationExtensions = $effectiveExposeVirt
        chainTotalSteps    = $ChainTotalSteps
        requiredSnapshotId = $requiredSnapshotID
        macAddressKey      = $macAddressKey
        warmPath           = $warmPath
        resolveFailed      = $false
    }
}

function Get-FirstExecutedStepAction {
    <#
    .SYNOPSIS
        The action that ACTUALLY executes first for this run (pure).
    .DESCRIPTION
        The chain is a flat concatenation across ChainEntries -- a prerequisite
        chain can occupy ChainEntries[0], and -StartStep can begin the run partway
        in -- so the first executed step is not necessarily ChainEntries[0].steps[0].
        Resolve it by the global 1-based StartStep index.

        A wrapper step runs an inner list of its own, so the action that reaches
        the guest first is the wrapper's first inner step -- resolved by
        Get-StepLeadAction (Test.SequenceResolve.psm1). Reading through the
        wrapper is what lets a caller see a `loadDiskSnapshot` that a sequence
        nests inside a `retry` block: the restore behaves identically either way
        (it tolerates a stopped VM and starts one on return), so a caller
        deciding whether to pre-start the VM must read through the wrapper or it
        will boot a VM the restore immediately has to stop again.
    .OUTPUTS
        [string] the action name; $null when StartStep is past the end of the
        chain.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param($ChainEntries, [int]$StartStep = 1)
    $idx = 0
    foreach ($entry in $ChainEntries) {
        foreach ($step in @($entry.sequence.steps)) {
            $idx++
            if ($idx -eq $StartStep) { return Get-StepLeadAction -Step $step }
        }
    }
    return $null
}

function Save-ChainFailureArtifact {
    <#
    .SYNOPSIS
        Gather a failed chain's postmortem into the cycle's per-guest folder.
    .DESCRIPTION
        A failing step leaves a frozen-moment screenshot, which says what was on
        the screen and nothing about the guest. The evidence an operator actually
        reads -- system diagnostics, and the last fetch-and-execute log holding
        the failing script's own output -- is gathered by
        Copy-FailureArtifactsToStatusLog, which the inner runner calls from
        its own failure paths. A chain run under the orchestrator or straight from
        Debug-TestSequence reaches none of those paths, so it calls this and a
        failed sequence stops being a screenshot with no story behind it.

        Soft by contract, like the capture it wraps: an unreachable guest, an
        unloadable module or a cycle with no transcript degrade to a verbose line.
        The outcome is already decided; collecting evidence must not change it.
        Test.InnerRunner is imported lazily, so a passing run never pays for
        a module it will not use.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
        Justification = '$global:__YurunaLogFile is the cross-module transcript handle Start-LogFile (Test.Log) publishes; the capture appends its artifact link to that transcript and returns early when it is empty.')]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [string]$GuestKey = '',
        [Parameter(Mandatory)][string]$RepoRoot,
        [string]$ModulesDir = $PSScriptRoot
    )
    try {
        if (-not (Get-Command Copy-FailureArtifactsToStatusLog -ErrorAction SilentlyContinue)) {
            Import-Module (Join-Path $ModulesDir 'Test.InnerRunner.psm1') -Force -Global -ErrorAction Stop
        }
        # The capture reports each artifact on the SUCCESS stream. Callers here
        # return a hashtable the caller captures, and a bare call would join those
        # strings to it, so the lines are re-emitted as information: the
        # transcript still shows them, and no return value can absorb them.
        Copy-FailureArtifactsToStatusLog -VMName $VMName -GuestKey $GuestKey `
            -RepoRoot $RepoRoot -ModulesDir $ModulesDir -LogFile ([string]$global:__YurunaLogFile) |
            ForEach-Object { Write-Information ([string]$_) -InformationAction Continue }
    } catch {
        Write-Verbose "Save-ChainFailureArtifact: capture skipped -- $($_.Exception.Message)"
    }
}

function Invoke-TestSequenceChain {
    <#
    .SYNOPSIS
        Run the requested step range across the planned chain entries.
    .DESCRIPTION
        For each chain entry, intersects its global step range with the
        operator's requested range and runs that local step window against
        the entry's real file via Invoke-Sequence -StartStep / -StopStep
        (no temp-YAML slicing -- Invoke-Sequence windows the steps itself
        through Select-SequenceStepWindow). Passes the chain plan's
        effectiveVariables, detects mid-chain saveDiskSnapshot renames, and
        returns the final VM name so the caller can update its outer $VMName.
    .PARAMETER ChainEntries
        Planner-built entries: each a [pscustomobject] with name, path,
        sequence, stepCount, globalStart.
    .PARAMETER ChainPlan
        The whole plan hashtable from Resolve-TestSequencePlan; this
        function reads chainPlan.effectiveVariables and
        chainPlan.fullChain.Count for the completion banner.
    .PARAMETER StartStep
        1-based start step in the concatenated chain (caller-validated).
    .PARAMETER EffectiveStop
        1-based inclusive stop step in the concatenated chain (caller-
        validated; equals $StopStep when set, else $ChainTotalSteps).
    .PARAMETER StopStep
        The operator's -StopStep, used only to format the trailing
        "left running for inspection" vs. "Chain completed" banner.
    .PARAMETER ChainTotalSteps
        Total step count across the entire planned chain.
    .PARAMETER HostPlatform
        Forwarded to Invoke-Sequence.
    .PARAMETER GuestKey
        Forwarded to Invoke-Sequence.
    .PARAMETER VMName
        Initial VM name. Updated locally on a mid-chain rename, picked up from
        Get-SequenceFinishedVMName after each entry.
    .PARAMETER ShowSensitive
        Forwarded to Invoke-Sequence verbatim.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory=$true)]
        [System.Collections.IList]$ChainEntries,

        # Resolve-SequenceDependencyChain returns a [pscustomobject], which a
        # [hashtable] constraint here would reject at coercion. [psobject]
        # accepts both shapes, and all access below is via `.` member
        # access which works equivalently for either.
        [Parameter(Mandatory=$true)]
        [psobject]$ChainPlan,

        [Parameter(Mandatory=$true)][int]$StartStep,
        [Parameter(Mandatory=$true)][int]$EffectiveStop,
        [Parameter(Mandatory=$true)][int]$StopStep,
        [Parameter(Mandatory=$true)][int]$ChainTotalSteps,

        [Parameter(Mandatory=$true)][string]$HostPlatform,
        [Parameter(Mandatory=$true)][string]$GuestKey,
        [Parameter(Mandatory=$true)][string]$VMName,

        [string]$SequenceName = '',

        [switch]$ShowSensitive
    )

    # Progress goes through Write-Information, never Write-Output: the caller
    # captures this function's return (`$result = Invoke-TestSequenceChain`), so a
    # Write-Output string would join the returned hashtable into an array (the
    # pipeline-pollution trap) -- `$result.ok` then survives only by member-
    # enumeration luck and the operator loses the progress lines into `$result`.
    Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_ceb894661c0bb86d' -Arguments @{ startStep = "$StartStep"; effectiveStop = "$EffectiveStop" }) -InformationAction Continue
    Write-Information "" -InformationAction Continue

    foreach ($entry in $ChainEntries) {
        $thisStart = $entry.globalStart
        $thisEnd   = $thisStart + $entry.stepCount - 1

        # Intersect this entry's global range with the requested range.
        $sliceStart = [Math]::Max($StartStep, $thisStart)
        $sliceEnd   = [Math]::Min($EffectiveStop, $thisEnd)
        if ($sliceStart -gt $sliceEnd) {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_4bc20230e5c927ae' -Arguments @{ name = "$($entry.name)" }) -InformationAction Continue
            continue
        }

        # Convert global -> local 1-based indices for this entry's window.
        $localStart = $sliceStart - $thisStart + 1
        $localEnd   = $sliceEnd   - $thisStart + 1

        Write-Information "" -InformationAction Continue
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_019df28e2a34d19e' -Arguments @{ name = "$($entry.name)"; localStart = "$localStart"; localEnd = "$localEnd"; stepCount = "$($entry.stepCount)"; sliceStart = "$sliceStart"; sliceEnd = "$sliceEnd" }) -InformationAction Continue

        # Run the entry's real file with the local step window. Invoke-Sequence
        # slices internally (Select-SequenceStepWindow), so there is no temp YAML
        # to write or sweep, and the perf row + SSH-variant resolution see the
        # real sequence path instead of a random temp name. -ShowSensitive
        # defaults OFF to match Start-TestRunner's masking; the operator opts in
        # for cleartext during local debugging.
        $ok = Invoke-Sequence -HostPlatform $HostPlatform -GuestKey $GuestKey -VMName $VMName -SequencePath $entry.path -EffectiveVariables $ChainPlan.effectiveVariables -ShowSensitive:$ShowSensitive -StartStep $localStart -StopStep $localEnd
        if ($ok -ne $true) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_d9a6cf39bfb7156a' -Arguments @{ name = "$($entry.name)" })
            Write-Information "" -InformationAction Continue
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_d2018d2fd5d50e44') -InformationAction Continue
            Write-Information "  pwsh operate/Debug-TestSequence.ps1 -SequenceName `"$SequenceName`" -StartStep $sliceStart -LogLevel Debug" -InformationAction Continue
            return @{ ok = $false; finishedVmName = $VMName }
        }

        # Pick up a mid-chain saveDiskSnapshot rename (test-X -> <id>) the engine
        # performed: Invoke-Sequence's $VMName update is scriptblock-local, so it
        # surfaces the final name via Get-SequenceFinishedVMName. Reading it here
        # -- the same mechanism the inner runner's Start-Guest* loops use -- keeps
        # subsequent entries on the renamed VM instead of the now-absent original.
        $finishedVMName = Get-SequenceFinishedVMName
        if ($finishedVMName -and $finishedVMName -ne $VMName) {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_4c506c1c34e3d41a' -Arguments @{ vmName = "$VMName"; finishedVmName = "$finishedVMName" }) -InformationAction Continue
            $VMName = $finishedVMName
        }
    }

    Write-Information "" -InformationAction Continue
    if ($StopStep -ne 0 -and $EffectiveStop -lt $ChainTotalSteps) {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_66ea655ef4171c82' -Arguments @{ effectiveStop = "$EffectiveStop"; chainTotalSteps = "$ChainTotalSteps"; vmName = "$VMName" }) -InformationAction Continue
    } else {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_cf1a72c9998c9f41' -Arguments @{ chainTotalSteps = "$ChainTotalSteps"; count = "$($ChainPlan.fullChain.Count)" }) -InformationAction Continue
    }

    return @{ ok = $true; finishedVmName = $VMName }
}

function Write-SequenceCompletionSidecar {
    <#
    .SYNOPSIS
        Writes the completion record a parent process matches by invocation id.
    .DESCRIPTION
        A parent that started Debug-TestSequence.ps1 learns only its exit code;
        this record also tells it whether a step was reached, why the run
        failed and which VM name was in effect at the end. Never throws: a
        missing parent folder or a failed write returns $false.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$InvocationID,
        [AllowEmptyString()][string]$SequenceName = '',
        [Parameter(Mandatory)][ValidateSet('pass', 'fail', 'not-run')][string]$Outcome,
        [AllowEmptyString()][string]$Reason = '',
        [AllowEmptyString()][string]$FinishedVMName = ''
    )
    try {
        $parent = Split-Path -Parent $Path
        if ([string]::IsNullOrEmpty($parent) -or -not (Test-Path -LiteralPath $parent -PathType Container)) { return $false }
        $record = [ordered]@{
            schema         = 'yuruna.sequence-completion/v1'
            invocationId   = $InvocationID
            sequenceName   = $SequenceName
            outcome        = $Outcome
            reason         = $Reason
            finishedVmName = $FinishedVMName
            completedAtUtc = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
        }
        return (Write-YurunaStateFileJson -Path $Path -InputObject $record -Confirm:$false)
    } catch {
        Write-Verbose "The completion record '$Path' was not written: $($_.Exception.Message)"
        return $false
    }
}

Export-ModuleMember -Function Resolve-TestSequencePlan, Get-FirstExecutedStepAction, Save-ChainFailureArtifact, Invoke-TestSequenceChain, `
    Write-SequenceCompletionSidecar
