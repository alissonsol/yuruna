<#PSScriptInfo
.VERSION 2026.12.14
.GUID 42c69a51-1c69-4dba-ad62-2dda7b368e9c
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

# See https://yuruna.link/4213a0b3-00bb

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
    Justification = 'Cross-module-eviction-safe anchor; PASS/FAIL/WARN counts must survive -Force re-imports of either Test.Output or its callers (Test.ConfigValidator).')]
param()

Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
if (-not $global:YurunaOutputState) {
    $global:YurunaOutputState = [ordered]@{
        PassCount         = 0
        FailCount         = 0
        WarnCount         = 0
        CurrentSection    = ''
        Failures          = New-Object System.Collections.Generic.List[pscustomobject]
        WarningsBySection = [ordered]@{}
        RunLevelWarnings  = [System.Collections.Generic.List[string]]::new()
        DiagnosticsJson   = '{}'
    }
}
# A long-lived shell can hold a $global:YurunaOutputState created by a
# previous import that didn't carry WarningsBySection; backfill the key
# so downstream readers don't NRE on first access.
if (-not $global:YurunaOutputState.Contains('WarningsBySection')) {
    $global:YurunaOutputState['WarningsBySection'] = [ordered]@{}
}
if (-not $global:YurunaOutputState.Contains('RunLevelWarnings')) {
    $global:YurunaOutputState['RunLevelWarnings'] = [System.Collections.Generic.List[string]]::new()
}
if (-not $global:YurunaOutputState.Contains('DiagnosticsJson')) {
    $global:YurunaOutputState['DiagnosticsJson'] = '{}'
}
$script:State = $global:YurunaOutputState

function Reset-OutputState {
    <#
    .SYNOPSIS
        Zero the PASS/WARN/FAIL counters and drop the recorded failures.
        Used by tests; production code calls Initialize-OutputState (which
        also zeros) at script entry.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param()
    if (-not $PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_8649c146a02ed4b8'), (Format-YurunaOperatorMessage -Key 'runner.operator_f5bedf160134ef94'))) { return }
    $script:State.PassCount = 0
    $script:State.FailCount = 0
    $script:State.WarnCount = 0
    $script:State.CurrentSection = ''
    $script:State.Failures = New-Object System.Collections.Generic.List[pscustomobject]
    $script:State.WarningsBySection = [ordered]@{}
    $script:State.RunLevelWarnings = [System.Collections.Generic.List[string]]::new()
    $script:State.DiagnosticsJson = '{}'
}

function Initialize-OutputState {
    <#
    .SYNOPSIS
        Reset and bind the writer state. Idempotent. Production entry
        point at the top of each check script.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions',
        '', Justification = 'Resets a process-local counter; no externally observable state change.')]
    param()
    Reset-OutputState -Confirm:$false
}

function Get-OutputState {
    <#
    .SYNOPSIS
        Snapshot of the current counters. Read-only; the returned
        IDictionary is a copy so a caller mutating it does not corrupt
        the live state.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    # WarningsBySection is an [ordered] of section -> List[string]. Returning the
    # live reference would let a caller that mutates the snapshot (adds a section,
    # or .Add()s to a section's list) corrupt the live counter state. Rebuild a
    # fresh ordered dictionary whose values are copied lists so the snapshot is
    # fully isolated -- the copy-safety contract already honored for Failures via
    # @(...).
    $warningsCopy = [ordered]@{}
    foreach ($sectionKey in $script:State.WarningsBySection.Keys) {
        $warningsCopy[$sectionKey] = [System.Collections.Generic.List[string]]::new(
            [System.Collections.Generic.IEnumerable[string]]$script:State.WarningsBySection[$sectionKey])
    }
    return @{
        PassCount         = $script:State.PassCount
        FailCount         = $script:State.FailCount
        WarnCount         = $script:State.WarnCount
        CurrentSection    = $script:State.CurrentSection
        Failures          = @($script:State.Failures)
        WarningsBySection = $warningsCopy
        Diagnostics       = ConvertFrom-Json -InputObject $script:State.DiagnosticsJson -AsHashtable
    }
}

function Write-OutputDiagnostic {
    <#
    .SYNOPSIS
        Retain structured evidence even when a retry recovers and no failure remains.
    .DESCRIPTION
        A JSON snapshot isolates the nested diagnostic data from caller mutations.
        Diagnostics are optional additions to the sidecar, not gate verdicts.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Data
    )
    $diagnostics = ConvertFrom-Json -InputObject $script:State.DiagnosticsJson -AsHashtable
    $diagnostics[$Name] = $Data
    $script:State.DiagnosticsJson = ConvertTo-Json -InputObject $diagnostics -Depth 20 -Compress
}

function Write-Pass {
    <#
    .SYNOPSIS
        Emit a PASS line and bump the pass counter.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Message)
    Write-Output "  [PASS] $Message"
    $script:State.PassCount++
}

function Write-Fail {
    <#
    .SYNOPSIS
        Emit a FAIL line, bump the counter, and record the failure under
        the current section. -FullPath is surfaced verbatim in
        Write-Summary's end-of-run failures block so the operator can
        copy-paste the absolute location of the failing file without
        having to re-derive it from the message.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Message,
        [string]$FullPath,
        [string]$Cause,
        [string]$Class
    )
    Write-Output "  [FAIL] $Message"
    $script:State.FailCount++
    $script:State.Failures.Add([pscustomobject]@{
        Section  = $script:State.CurrentSection
        Message  = $Message
        FullPath = $FullPath
        Cause    = $Cause
        Class    = $Class
    })
}

function Write-InstallerWarning {
    <#
    .SYNOPSIS
        Emit and count a warning. Save ordinary warnings when a section is
        active. Save run-level advisories for the caller's sidecar.
    .PARAMETER RunLevel
        Record an advisory about the entire run so a caller can show it even
        on success. The transcript shows it where it was detected.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Message, [switch]$RunLevel)
    Write-Output "  [WARN] $Message"
    $script:State.WarnCount++
    if ($RunLevel) {
        $script:State.RunLevelWarnings.Add($Message)
        return
    }
    $section = $script:State.CurrentSection
    if ($section) {
        if (-not $script:State.WarningsBySection.Contains($section)) {
            $script:State.WarningsBySection[$section] = New-Object System.Collections.Generic.List[string]
        }
        $script:State.WarningsBySection[$section].Add($Message)
    }
}

function Write-Info {
    <#
    .SYNOPSIS
        Emit a contextual info line (no counter bump).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Message)
    Write-Output "        $Message"
}

function Write-Section {
    <#
    .SYNOPSIS
        Mark the start of a section. The label is threaded into every
        subsequent Failure row so the end-of-run block can group them.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions',
        '', Justification = 'Stores the current section label and writes a header line; no externally observable state change.')]
    param([Parameter(Mandatory)][string]$Message)
    $script:State.CurrentSection = $Message
    Write-Output "`n=== $Message ==="
}

function Write-FailureSidecar {
    <#
    .SYNOPSIS
        Write the failures as data, for a parent process that has to act on
        them rather than only show them.
    .DESCRIPTION
        The block below is written for a person. A parent process used to
        recover it by matching the English words in its header and footer,
        which made a sentence a wire format: rewording it -- or running on a
        host that rendered it in another language -- would silently produce a
        parent that found no failures in a child that failed.

        The path arrives in an environment variable rather than a parameter so
        that a caller which does not set it, and every stand-in gate script the
        tests substitute for this one, keep working untouched.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Writes only the file the caller explicitly named in the environment.')]
    [CmdletBinding()]
    param()

    $path = $env:YURUNA_FAILURE_SIDECAR
    if (-not $path) { return }

    $payload = [ordered]@{
        schema    = 'yuruna.preflight-failures/v1'
        failCount = [int]$script:State.FailCount
        warnCount = [int]$script:State.WarnCount
        warnings  = $script:State.RunLevelWarnings.ToArray()
        diagnostics = ConvertFrom-Json -InputObject $script:State.DiagnosticsJson -AsHashtable
        failures  = @(foreach ($f in $script:State.Failures) {
                [ordered]@{
                    section  = [string]$f.Section
                    message  = [string]$f.Message
                    fullPath = [string]$f.FullPath
                    cause    = [string]$f.Cause
                    class    = [string]$f.Class
                    warnings = @(
                        if ($f.Section -and $script:State.WarningsBySection.Contains($f.Section)) {
                            $script:State.WarningsBySection[$f.Section] | ForEach-Object { [string]$_ }
                        })
                }
            })
    }
    try {
        $dir = Split-Path -Parent $path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $payload -Depth 24),
            [Text.UTF8Encoding]::new($false))
    } catch {
        # The sidecar is a convenience for the parent, not the verdict. A run
        # that could not write it still reports through its exit code and its
        # printed summary, and failing here would turn a reporting problem into
        # a gate failure.
        Write-Verbose "Could not write the failure sidecar to '$path': $($_.Exception.Message)"
    }
}

function Write-Summary {
    <#
    .SYNOPSIS
        End-of-run banner. Always prints the PASS/WARN/FAIL tally; then a
        numbered WARNINGS block for section warnings,
        and a numbered FAILURES block (section + message + optional FullPath)
        when FAIL > 0.
    #>
    [CmdletBinding()]
    param()
    Write-Output ""
    Write-Output "-----------------------------------------"
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_10c685bcf110c44a' -FormatValues ($script:State.PassCount, $script:State.WarnCount, $script:State.FailCount) -FormatBindings @{ passCount = '0,3'; warnCount = '1,3'; failCount = '2,3' })
    Write-Output "-----------------------------------------"
    if ($script:State.WarnCount -gt 0) {
        # Reprint section warnings in section order so the operator can find
        # the context for failures without scrolling the log.
        $allWarns = New-Object System.Collections.Generic.List[pscustomobject]
        foreach ($sectionKey in $script:State.WarningsBySection.Keys) {
            foreach ($w in $script:State.WarningsBySection[$sectionKey]) {
                $allWarns.Add([pscustomobject]@{ Section = $sectionKey; Message = $w })
            }
        }
        if ($allWarns.Count -gt 0) {
            Write-Output ""
            Write-Output "========"
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_c5f51834f799aa65' -Arguments @{ count = "$($allWarns.Count)" })
            Write-Output "========"
            $wi = 0
            foreach ($wentry in $allWarns) {
                $wi++
                Write-Output ""
                Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_015fd1ce7213e3c1' -FormatValues ($wi, $allWarns.Count, $wentry.Section) -FormatBindings @{ wi = '0'; count = '1'; section = '2' })
                Write-Output ("        {0}" -f $wentry.Message)
            }
            Write-Output ""
            Write-Output "========"
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_135b69704b63ad96' -Arguments @{ count = "$($allWarns.Count)" })
            Write-Output "========"
        }
    }
    Write-FailureSidecar

    if ($script:State.FailCount -gt 0) {
        Write-Output ""
        Write-Output "========"
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_367163ea3c6b23bb' -Arguments @{ failCount = "$($script:State.FailCount)" })
        Write-Output "========"
        $i = 0
        foreach ($f in $script:State.Failures) {
            $i++
            Write-Output ""
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_87ae60c04f4abd13' -FormatValues ($i, $script:State.FailCount, $f.Section) -FormatBindings @{ i = '0'; failCount = '1'; section = '2' })
            Write-Output ("        {0}" -f $f.Message)
            if ($f.FullPath) {
                Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_790cb5a2c25f6ab8' -FormatValues ($f.FullPath) -FormatBindings @{ fullPath = '0' })
            }
            if ($f.Section -and $script:State.WarningsBySection.Contains($f.Section)) {
                $sectionWarns = $script:State.WarningsBySection[$f.Section]
                if ($sectionWarns.Count -gt 0) {
                    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_e2c141ede4ed216f' -FormatValues ($sectionWarns.Count) -FormatBindings @{ count = '0' })
                    foreach ($w in $sectionWarns) {
                        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_55db1dbea5f15ba3' -FormatValues ($w) -FormatBindings @{ w = '0' })
                    }
                }
            }
        }
        Write-Output ""
        Write-Output "========"
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_4c9f61ce60ab71d0' -Arguments @{ failCount = "$($script:State.FailCount)" })
        Write-Output "========"
    }
}

function Exit-WithSummary {
    <#
    .SYNOPSIS
        Print Write-Summary then exit with the requested code. Centralized
        so every termination path -- including the early exits for missing
        config / YAML parse error / abort-before-network-checks -- always
        ends with the same banner.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions',
        '', Justification = 'Pure exit helper; behavior is identical to PowerShell exit, plus a banner.')]
    param([Parameter(Mandatory, Position=0)][int]$Code)
    Write-Summary
    exit $Code
}

Export-ModuleMember -Function Write-OutputDiagnostic, Write-FailureSidecar, Reset-OutputState, Initialize-OutputState, Get-OutputState, Write-Pass, Write-Fail, Write-InstallerWarning, Write-Info, Write-Section, Write-Summary, Exit-WithSummary
