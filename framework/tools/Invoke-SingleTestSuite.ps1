<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4243f981-9a67-4b29-81f5-966316b4be67
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test pester runner
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
.ICONURI
.EXTERNALMODULEDEPENDENCIES Pester
.REQUIREDSCRIPTS
.EXTERNALSCRIPTDEPENDENCIES
.RELEASENOTES
.PRIVATEDATA
#>

#requires -version 7

<#
.SYNOPSIS
    Run exactly ONE Pester suite in this process and write its NUnit result
    file. Spawned per suite by framework/tools/Invoke-TestSuite.ps1.
.DESCRIPTION
    The suite is invoked with the call operator (`& $Suite`), NOT with
    `Invoke-Pester -Path`. The two are not interchangeable in this repo: a
    suite that assigns its fixtures at file scope is discovered and run in one
    pass by the standalone path, while `Invoke-Pester -Path` splits discovery
    from run and the fixtures are empty by the time an It body executes. Three
    suites depend on that difference and fail 73 tests under the other form.

    Setting $PesterPreference here rather than inside each suite is what lets
    the standalone path still emit a machine-readable result: the preference is
    read from this scope when the suite's first Describe triggers the run.
    It is the only variable of this script a suite can see. The suite runs in
    a child scope, where a mock body or a -ParameterFilter that reads an
    unbound name resolves it by dynamic scope; every other variable here is
    private, so a name this script uses (and sets only when run directly,
    without the runner's temp folder) never answers for the suite's own.

    This script's exit code reports whether the suite returned with readable
    NUnit results, never whether its tests passed. Pester's standalone path
    does not propagate a failing run through the call operator: a suite whose
    tests fail still returns 0 here. The result file is the authority on
    pass/fail. The caller must also validate it because a suite can terminate
    the process before this script checks the result.

.PARAMETER Suite
    Absolute path to the *.Tests.ps1 file to run.
.PARAMETER Xml
    Absolute path of the NUnit result file to write.
.EXAMPLE
    pwsh -NoProfile -File framework/tools/Invoke-SingleTestSuite.ps1 -Suite /repo/framework/runner/modules/Test.Backoff.Tests.ps1 -Xml /tmp/r.xml
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Suite,
    [Parameter(Mandatory)][string]$Xml
)

$ErrorActionPreference = 'Stop'
$private:suitePath = $Suite
$private:xmlPath = $Xml
Remove-Variable -Name Suite, Xml

# Under framework/tools/Invoke-TestSuite.ps1 the runner already gave this process a temp
# folder of its own and removes it after this process ends, killed or not. Run
# directly, this script does the same for itself: every process the suite
# starts inherits the folder, so whatever a test or a killed child leaves
# behind goes with it. Keep the same short, physical paths and
# DOTNET_EnableDiagnostics setting as Invoke-TestSuite.ps1.
$private:ownedTempRoot = $null
$private:savedTempEnvironment = @{}
if ([string]::IsNullOrWhiteSpace($env:YURUNA_TEST_TEMP_ROOT)) {
    # The loop temporaries live and die in this child scope.
    $private:ownedTempRoot = & {
        param([hashtable]$Saved)
        $tempBase = if ($IsWindows) { [IO.Path]::GetTempPath() }
                    elseif ($IsMacOS) { '/private/tmp' }
                    else { '/tmp' }
        $root = Join-Path $tempBase ('yrn-suite-' + [guid]::NewGuid().ToString('N').Substring(0, 12))
        $null = New-Item -ItemType Directory -Force -Path $root
        foreach ($name in 'TMPDIR', 'TMP', 'TEMP', 'YURUNA_TEST_TEMP_ROOT', 'DOTNET_EnableDiagnostics') {
            $Saved[$name] = [Environment]::GetEnvironmentVariable($name)
            $value = if ($name -eq 'DOTNET_EnableDiagnostics') { '0' } else { $root }
            [Environment]::SetEnvironmentVariable($name, $value)
        }
        $root
    } $savedTempEnvironment
}

# The coordinator sets this before worker startup. A directly invoked shim
# must also protect its descendants from the shared startup JIT profile race.
$private:savedStartupProfile = [Environment]::GetEnvironmentVariable('DOTNET_MultiCoreJitProfile')
[Environment]::SetEnvironmentVariable('DOTNET_MultiCoreJitProfile', '(D)')

try {
    $private:pesterModule = Get-Module -ListAvailable Pester |
        Where-Object { $_.Version -ge [version]'6.0.0' -and $_.Version -lt [version]'7.0.0' } |
        Sort-Object Version -Descending | Select-Object -First 1
    if (-not $pesterModule) { throw 'Pester 6.x is required. Run framework/tools/Install-TestModule.ps1 to install it.' }
    Import-Module $pesterModule.Path -Force -ErrorAction Stop

    # --- REGION: Record host exclusions
    # Standalone Pester discards PassThru. Its NUnit 2.5 exporter reads a
    # skipped case's FailureMessage but does not retain tags or parent guards.
    # Capture that evidence while the Pester 6 block tree is still available.
    & (Get-Module Pester) {
        $script:additionalPlugins = @(New-PluginObject -Name 'YurunaHostExclusions' -RunEnd {
            param($Context)
            $platform = if ($IsWindows) { 'windows' } elseif ($IsMacOS) { 'macos' } else { 'linux' }
            Fold-Block -Block $Context.Blocks -OnTest {
                param($test)
                if (-not $test.Skipped) { return }
                $item = $test
                while ($item) {
                    $tags = @($item.Tag | Where-Object { $_ -like 'Host:*' })
                    if ($tags.Count) {
                        if ($tags.Count -ne 1 -or $tags[0] -cnotmatch '^Host:(windows|linux|macos)(,(windows|linux|macos))*$' -or
                            $platform -in $tags[0].Substring(5).Split(',')) { return }
                        break
                    }

                    # Read only a literal OS guard on this declaration. A tool
                    # check, mixed expression or a plain -Skip stays chargeable.
                    $command = $item.ScriptBlock.Ast.Parent.Parent
                    if ($item.Skip -and $command -is [Management.Automation.Language.CommandAst] -and
                        $command.GetCommandName() -in 'Describe', 'Context', 'It') {
                        $guard = $command.CommandElements | Where-Object {
                            $_ -is [Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'Skip'
                        }
                        if ($guard.Argument.Extent.Text -match '^\(?\s*(-not\s+|!\s*)?\$Is(Windows|Linux|MacOS)\s*\)?$' -and
                            (($Matches[2] -eq $platform) -xor [bool]$Matches[1])) { break }
                    }
                    $item = if ($item -eq $test) { $test.Block } else { $item.Parent }
                }
                if ($item) {
                    $test | Add-Member -NotePropertyName FailureMessage -NotePropertyValue "Fixture excludes host $platform"
                }
            }
        })
    }

    $PesterPreference = New-PesterConfiguration
    $PesterPreference.Output.Verbosity      = 'None'
    $PesterPreference.TestResult.Enabled    = $true
    $PesterPreference.TestResult.OutputPath = $xmlPath
    # Pinned rather than defaulted: the coordinator parses the NUnit 2.5 schema.
    $PesterPreference.TestResult.OutputFormat = 'NUnitXml'
    # Left at its default ($false) deliberately: Run.Exit does not reach this
    # process through the call operator, so enabling it would only suggest an
    # exit-code contract that does not hold.

    # A suite that commits through a hook must never reach the network, the
    # Claude Code CLI a logged-in machine would draft through, or a
    # translation command set in the operator's environment.
    $env:YURUNA_TRANSLATE = '0'
    $env:YURUNA_TRANSLATE_CLI = '0'
    $env:YURUNA_TRANSLATE_COMMAND = '0'
    & $suitePath
    # Pester can catch an internal reporting failure, print it to stdout, and
    # return normally. Process survival alone must not claim a complete run.
    if (-not (Test-Path -LiteralPath $xmlPath -PathType Leaf)) {
        throw "Suite returned without writing its NUnit result file: $xmlPath"
    }
    $private:result = [xml](Get-Content -LiteralPath $xmlPath -Raw)
    # NUnit's name attribute shadows Name in PowerShell's XML adapter.
    if ($result.DocumentElement.LocalName -cne 'test-results') {
        throw "Suite produced an invalid NUnit result file: $xmlPath"
    }
    exit 0
} catch {
    # Invocation and reporting failures are distinct from failed assertions,
    # which still produce readable NUnit evidence for the caller to judge.
    Write-Error ("suite process failed: {0}" -f $_.Exception.Message) -ErrorAction Continue
    exit 2
} finally {
    [Environment]::SetEnvironmentVariable('DOTNET_MultiCoreJitProfile', $savedStartupProfile)
    if ($ownedTempRoot) {
        foreach ($name in $savedTempEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $savedTempEnvironment[$name]) }
        Remove-Item -LiteralPath $ownedTempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
