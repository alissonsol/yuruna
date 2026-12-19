<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42bdbb68-d8ab-4a5d-ab31-5e9f7428a1a6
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

# --- REGION: Import the sequence engine
# See https://yuruna.link/42e220c4-0007
Import-Module (Join-Path $PSScriptRoot "Test.YurunaDirectory.psm1") -Force -ErrorAction SilentlyContinue -Verbose:$false
$script:EngineModule = Join-Path $PSScriptRoot "Test.SequenceEngine.psm1"
if (Test-Path $script:EngineModule) {
    # A private forced import would hide the engine from later guests.
    Import-Module $script:EngineModule -Global -Force -DisableNameChecking -Verbose:$false -ErrorAction SilentlyContinue
}

# --- REGION: Invoke-GuestWorkloadSequence
function Invoke-GuestWorkloadSequence {
    <#
    .SYNOPSIS
        Runs the workload-phase sequences for a guest.
    .DESCRIPTION
        Runs the supplied sequences in order. An empty list succeeds as skipped.
        Failures include the step location when the sequence wrote a fresh record.
    .PARAMETER EffectiveVariables
        Ordered variable overrides from the cycle planner.
    .PARAMETER ShowOutput
        Accepted for compatibility with a running controller. Has no effect.
    .PARAMETER ResumeFromSequence
        Restart at this sequence after a warm resume. The default runs the full list.
    .PARAMETER ResumeFromStep
        First step to run in the resumed sequence. Later sequences start at step 1.
    .PARAMETER ReplanOnExpiration
        Let the runner make a new plan if the first restore finds an expired baseline.
    .OUTPUTS
        A hashtable with success, skipped, and errorMessage.
        If the runner must make a new plan, `snapshotExpired` is `$true`.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Internal dispatcher: state changes happen inside per-step Invoke-Sequence calls. Gating here would only add a redundant prompt.')]
    param(
        [Parameter(Mandatory)][string]$HostPlatform,
        [Parameter(Mandatory)][string]$GuestKey,
        [Parameter(Mandatory)][string]$VMName,
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$SequencesDir,
        [string[]]$SequenceNames = @(),
        # See https://yuruna.link/4213a0b3-017b
        [System.Collections.IDictionary]$EffectiveVariables,
        [bool]$ShowOutput = $true,
        [string]$ResumeFromSequence = '',
        [int]$ResumeFromStep = 1,
        [switch]$ReplanOnExpiration
    )
    Write-Debug "Invoke-GuestWorkloadSequence: -ShowOutput=$ShowOutput accepted as a no-op (transitional shim)."
    return Invoke-GuestSequenceList -PhaseLabel 'Workload' `
        -HostPlatform $HostPlatform -GuestKey $GuestKey -VMName $VMName -RepoRoot $RepoRoot `
        -SequencesDir $SequencesDir -SequenceNames $SequenceNames -EffectiveVariables $EffectiveVariables `
        -ResumeFromSequence $ResumeFromSequence -ResumeFromStep $ResumeFromStep -ReplanOnExpiration:$ReplanOnExpiration
}

# --- REGION: Exports
Export-ModuleMember -Function Invoke-GuestWorkloadSequence
