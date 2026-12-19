<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42e5c0b7-3a91-4d68-b2f4-8c07d15e9a36
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna preflight gates tooling versions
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
    Report which gates this machine can actually run, and refuse to call a
    skipped one green.
.DESCRIPTION
    Every gate needs something: a language runtime, a linter, a browser. When
    one of those is missing the gate does not fail -- it skips, prints a
    cheerful line, and the run ends green. That is the worst of the three
    possible answers, because it is indistinguishable from the gate having
    passed, and the thing it was watching is now unwatched by a machine that
    reports no problem.

    This names each tool, the gate that needs it, and what goes unchecked
    without it. It does not run the gates; it answers whether running them
    would mean anything.

    Release mode is the difference between a developer's machine and a build
    that speaks for the project. On a laptop a missing browser is an
    inconvenience and the row is reported as degraded. In release mode every
    row is required, because a release that skipped a gate has not been checked
    -- it has been described as checked.
.PARAMETER Release
    Treat every row as required. A missing tool then fails.
.PARAMETER Quiet
    Print only the rows that are not satisfied, and the summary.
.EXAMPLE
    pwsh -File framework/tools/Invoke-Preflight.ps1
.EXAMPLE
    pwsh -File framework/tools/Invoke-Preflight.ps1 -Release
#>

[CmdletBinding()]
param(
    [switch]$Release,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'

# The PowerShell floor declared in framework/automation/Yuruna.Requirement.yml, as a bare
# version number. A two-key line read rather than powershell-yaml: that module
# is a row of this report, so the report cannot depend on it being installed.
function Get-PowerShellMinimumVersion {
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$Path = (Join-Path $PSScriptRoot '../automation/Yuruna.Requirement.yml'))
    $selected = $false
    foreach ($line in [IO.File]::ReadAllLines($Path)) {
        if ($line -match '^\s*-\s+tool:\s*"(?<t>[^"]+)"') { $selected = $Matches['t'] -ceq 'PowerShell'; continue }
        if ($selected -and $line -match '^\s*version:\s*"(?<v>[^"]+)"') {
            if ($Matches['v'] -match '\d+(?:\.\d+)+') { return $Matches[0] }
            break
        }
    }
    throw "No PowerShell minimum version in $Path."
}

# Required means the project cannot be checked at all without it. Everything
# else is a gate that would silently stop watching, which is why the row still
# exists rather than being left out of the report. RequiredMinVersion, when
# given, splits a required row's lower bound in two: a version below it blocks
# every run, while a version between it and MinVersion degrades a workstation
# and blocks only a release. A pwsh from 7.4 up to the floor runs the gates,
# but the complete suites were not qualified on it; one older than 7.4 is
# outside what the harness supports at all.
$Rows = @(
    @{ Name = 'pwsh'; Kind = 'command'; Command = 'pwsh'; Required = $true
       MinVersion = Get-PowerShellMinimumVersion; RequiredMinVersion = '7.4'
       Gate = 'every PowerShell gate and the whole suite'
       Missing = 'nothing can run' }
    @{ Name = 'git'; Kind = 'command'; Command = 'git'; Required = $true
       Gate = 'the registry coverage checks, which enumerate the tracked tree'
       Missing = 'a shipped source could leave every gate unnoticed' }
    # The runner loads the 6.x line by resolved path, so an older line left on
    # the host is never selected; the row reports the copy the runner will load.
    # framework/tools/Install-TestModule.ps1 installs the newest 6.x.
    @{ Name = 'Pester'; Kind = 'module'; Module = 'Pester'; Required = $true
       MinVersion = '6.0'; MaxVersion = '7.0'
       Gate = 'framework/tools/Invoke-TestSuite.ps1'
       Missing = 'no test runs' }
    @{ Name = 'PSScriptAnalyzer'; Kind = 'module'; Module = 'PSScriptAnalyzer'; Required = $true
       Gate = 'the PowerShell lint, and the generated-catalog lint bound'
       Missing = 'the emitter could produce PowerShell nobody reads' }
    @{ Name = 'powershell-yaml'; Kind = 'module'; Module = 'powershell-yaml'; Required = $true
       MinVersion = '0.4'
       Gate = 'the structured project display inventory and the cycle planner'
       Missing = 'reachable project YAML cannot be parsed, so display metadata can escape the release inventory' }
    @{ Name = 'go'; Kind = 'command'; Command = 'go'; Required = $false
       VersionArgs = @('version')
       Gate = 'framework/tools/Invoke-GoTest.ps1'
       Missing = 'every service binary and the shared i18n package go unbuilt and untested' }
    @{ Name = 'node'; Kind = 'command'; Command = 'node'; Required = $false
       Gate = 'framework/tools/Invoke-JavaScriptTest.ps1'
       Missing = 'the JavaScript suites report as run and assert nothing' }
    @{ Name = 'shellcheck'; Kind = 'command'; Command = 'shellcheck'; Required = $false
       VersionArgs = @('--version')
       Gate = 'framework/tools/Invoke-ShellCheck.ps1'
       Missing = 'the guest bring-up scripts go unchecked' }
    @{ Name = 'chrome'; Kind = 'anyCommand'; Any = @('google-chrome', 'google-chrome-stable', 'chromium', 'chromium-browser')
       Required = $false
       Gate = 'the accessibility, catalog-kernel and request-timeout suites'
       Missing = 'nothing renders, so every floor claim rests on reading the source' }
)

function Get-CommandVersion {
    <#
    .SYNOPSIS
        A tool's own version line, or '' when it will not give one.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name, [string[]]$VersionArgs = @('--version'))
    try {
        # 2>&1 because several of these write their banner to stderr, and a
        # version that lands on the wrong stream is not a missing version.
        # The first line that actually carries a number, not simply the first
        # line: shellcheck opens with a banner and puts its version underneath,
        # and taking the banner would report a present tool as versionless.
        $out = @(& $Name @VersionArgs 2>&1 | ForEach-Object { [string]$_ })
        foreach ($line in $out) {
            if ($line -match '\d+\.\d+') { return $line.Trim() }
        }
        if ($out.Count -gt 0) { return ([string]$out[0]).Trim() }
        return ''
    } catch { return '' }
}

function Get-FirstVersionNumber {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $m = [regex]::Match($Text, '(\d+)\.(\d+)(\.\d+)?')
    if (-not $m.Success) { return '' }
    return $m.Value
}

# The version a module row reports, or '' when the module is absent. MaxVersion
# is exclusive. The newest copy below it is the one the gate loads, so a newer
# major installed beside it does not fail the row, and one installed alone is
# reported by its own version.
function Select-ModuleVersion {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name, [string]$MaxVersion)
    $mods = @(Get-Module -ListAvailable -Name $Name -ErrorAction SilentlyContinue | Sort-Object Version -Descending)
    if ($MaxVersion) {
        $belowCeiling = @($mods | Where-Object { $_.Version -lt [version]$MaxVersion })
        if ($belowCeiling.Count -gt 0) { $mods = $belowCeiling }
    }
    if ($mods.Count -gt 0) { return [string]$mods[0].Version }
    return ''
}

# Why a found version falls outside a row's bounds, or '' when it is inside
# them. MinVersion compares only as many parts as it names, so '6.0' ignores a
# patch-level difference while a floor such as '7.7.0' holds the patch level;
# MaxVersion is exclusive and compares the whole version.
function Get-VersionBoundProblem {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string]$Version, [string]$MinVersion, [string]$MaxVersion)
    if (-not $Version) { return '' }
    $have = $null; $bound = $null
    if ($MinVersion -and [version]::TryParse($MinVersion, [ref]$bound) -and
        [version]::TryParse((($Version -split '\.')[0..(($MinVersion -split '\.').Count - 1)] -join '.'), [ref]$have) -and
        $have -lt $bound) {
        return "found $Version, needs $MinVersion or newer"
    }
    if ($MaxVersion -and [version]::TryParse($Version, [ref]$have) -and
        [version]::TryParse($MaxVersion, [ref]$bound) -and $have -ge $bound) {
        return "found $Version, needs a version below $MaxVersion"
    }
    return ''
}

$results = [Collections.Generic.List[object]]::new()

foreach ($row in $Rows) {
    $found = $false
    $version = ''
    $detail = ''

    switch ($row.Kind) {
        'command' {
            $cmd = Get-Command $row.Command -ErrorAction SilentlyContinue
            if ($cmd) {
                $found = $true
                $probeArgs = if ($row.VersionArgs) { $row.VersionArgs } else { @('--version') }
                $version = Get-FirstVersionNumber -Text (Get-CommandVersion -Name $row.Command -VersionArgs $probeArgs)
            }
        }
        'anyCommand' {
            foreach ($candidate in $row.Any) {
                $cmd = Get-Command $candidate -ErrorAction SilentlyContinue
                if ($cmd) {
                    $found = $true
                    $detail = $candidate
                    $version = Get-FirstVersionNumber -Text (Get-CommandVersion -Name $candidate)
                    break
                }
            }
            # Windows installs Chrome under the program directories, off PATH, and
            # its executable prints no version: the file's own metadata has it.
            if (-not $found -and $IsWindows -and $row.Name -eq 'chrome') {
                foreach ($base in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA)) {
                    if (-not $base) { continue }
                    $exe = Join-Path $base 'Google/Chrome/Application/chrome.exe'
                    if (Test-Path -LiteralPath $exe) {
                        $found = $true
                        $detail = $exe
                        $version = Get-FirstVersionNumber -Text ([string](Get-Item -LiteralPath $exe).VersionInfo.ProductVersion)
                        break
                    }
                }
            }
        }
        'module' {
            $version = Select-ModuleVersion -Name $row.Module -MaxVersion $row.MaxVersion
            $found = [bool]$version
        }
    }

    $state = 'ok'
    $why = ''
    if (-not $found) {
        $state = if ($Release -or $row.Required) { 'missing' } else { 'degraded' }
        $why = $row.Missing
    } else {
        $why = Get-VersionBoundProblem -Version $version -MinVersion $row.MinVersion -MaxVersion $row.MaxVersion
        $blocks = $Release -or $row.Required
        if ($why -and -not $Release -and $row.RequiredMinVersion) {
            $blocks = [bool](Get-VersionBoundProblem -Version $version -MinVersion $row.RequiredMinVersion -MaxVersion $row.MaxVersion)
        }
        if ($why) { $state = if ($blocks) { 'missing' } else { 'degraded' } }
    }

    $results.Add([pscustomobject]@{
            Name = $row.Name; State = $state; Version = $version
            Detail = $detail; Gate = $row.Gate; Why = $why
        })
}

$blocking = @($results | Where-Object State -EQ 'missing')
$degraded = @($results | Where-Object State -EQ 'degraded')

foreach ($r in $results) {
    if ($Quiet -and $r.State -eq 'ok') { continue }
    $shown = if ($r.Detail) { "$($r.Name) ($($r.Detail))" } else { $r.Name }
    $stamp = if ($r.Version) { $r.Version } else { '--' }
    Write-Output ("{0,-8} {1,-20} {2,-12} {3}" -f $r.State.ToUpperInvariant(), $shown, $stamp, $r.Gate)
    if ($r.Why) { Write-Output ("         without it: {0}" -f $r.Why) }
}

$mode = if ($Release) { 'release' } else { 'developer' }
Write-Output ("Invoke-Preflight [{0}]: {1} row(s), {2} blocking, {3} degraded." -f
    $mode, $results.Count, $blocking.Count, $degraded.Count)

if ($blocking.Count -gt 0) { exit 1 }
exit 0
