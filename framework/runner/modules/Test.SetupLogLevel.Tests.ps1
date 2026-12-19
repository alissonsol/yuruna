<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42bd03c8-a33c-4517-9a8b-e97307c8b49f
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test setup loglevel pester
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
    Structural Pester guard: install/Invoke-YurunaSetup.ps1 takes -LogLevel, and the level it
    resolves reaches every script it starts.
.DESCRIPTION
    A setup run is one parent and a dozen children in their own pwsh processes.
    PowerShell preference variables stop at the process boundary, so the level
    travels as $env:YURUNA_LOG_LEVEL (published by Resolve-LogLevel, applied by
    Use-LogLevelFromEnv) -- and as an explicit argument across the Windows
    elevated relaunch, which RunAs builds through the AppInfo service without
    carrying this process's environment.

    That makes the chain silently breakable from either end: a child that stops
    calling Use-LogLevelFromEnv goes quiet at -LogLevel Debug, and a relaunch
    that stops forwarding the argument drops the level at exactly the point a
    Windows run starts doing the work worth watching. Both failures look like
    "the flag did nothing", which is indistinguishable from a run that had
    nothing to say. Asserted here, on source text and AST, so neither needs a
    full bring-up to catch.

    See docs/loglevels.md for the cascade itself.
    Run: Invoke-Pester -Path framework/runner/modules/Test.SetupLogLevel.Tests.ps1
#>

BeforeAll {
$here     = Split-Path -Parent $PSCommandPath
$repoRoot = (Resolve-Path (Join-Path -Path $here -ChildPath '../../..')).Path
$setup    = Join-Path $repoRoot 'install/Invoke-YurunaSetup.ps1'

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

function Get-ScriptAst {
    [CmdletBinding()]
    [OutputType([System.Management.Automation.Language.ScriptBlockAst])]
    param([Parameter(Mandatory)][string]$Path)
    return Get-YurunaTestFileAst -Path $Path
}

$script:setupAst = Get-ScriptAst -Path $setup
$script:setupSrc = Get-Content -LiteralPath $setup -Raw

# Every repo script install/Invoke-YurunaSetup.ps1 starts in a child pwsh. Read from the
# Invoke-RepoScript / Invoke-ServiceVMReset call sites rather than listed by
# hand, so a step added to the setup is held to the same contract without
# anyone remembering to add it here.
function Get-SetupChildScriptName {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][System.Management.Automation.Language.ScriptBlockAst]$Ast)
    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($literal in $Ast.FindAll({
        param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst]
    }, $true)) {
        $value = $literal.Value
        if ($value -match '^[A-Za-z]+-[A-Za-z0-9]+\.ps1$' -and -not $names.Contains($value)) {
            $names.Add($value)
        }
    }
    return $names.ToArray()
}

}

Describe 'setup -LogLevel -- the parameter exists and carries the whole cascade' {

    It 'declares -LogLevel over the five canonical levels' {
        $param = $script:setupAst.ParamBlock.Parameters |
            Where-Object { $_.Name.VariablePath.UserPath -ceq 'LogLevel' }
        Assert-True ($null -ne $param) 'install/Invoke-YurunaSetup.ps1 must take -LogLevel'
        $validate = $param.Attributes |
            Where-Object { $_.TypeName.Name -match '^ValidateSet$' } | Select-Object -First 1
        Assert-True ($null -ne $validate) '-LogLevel must be constrained by a ValidateSet, so a typo fails at bind time'
        $values = @($validate.PositionalArguments | ForEach-Object { $_.Value })
        foreach ($level in 'Error', 'Warning', 'Information', 'Verbose', 'Debug') {
            Assert-True ($values -contains $level) "the ValidateSet must offer '$level'"
        }
    }

    It 'resolves through the shared cascade rather than its own preference edits' {
        Assert-True ($script:setupSrc -match 'Test\.LogLevel\\Resolve-LogLevel') `
            'the level must come from Test.LogLevel (which is what publishes $env:YURUNA_LOG_LEVEL); a private cascade would reach no child'
    }

    It 'forwards the resolved level across the Windows elevated relaunch' {
        # The relaunch is the one hop the environment does not survive: RunAs
        # builds the process through the AppInfo service.
        Assert-True ($script:setupSrc -match "relaunchArgs \+= @\('-LogLevel'") `
            'the elevated run must be given the level as an argument, like it is given -LogPath'
    }

    It 'records the level in the run log header' {
        Assert-True ($script:setupSrc -match "log level\s*:") `
            'a transcript missing what someone expected has to say which level produced it'
    }
}

Describe 'setup -LogLevel -- every script the setup starts honors the inherited level' {

    It 'each child script calls Use-LogLevelFromEnv' {
        $missing = [System.Collections.Generic.List[string]]::new()
        $checked = 0
        foreach ($name in (Get-SetupChildScriptName -Ast $script:setupAst)) {
            # Mirrors how the setup resolves these children: it names them bare and
            # joins them under operate/service, so a bare name is only ever found
            # there. The $checked floor below is what keeps a future move from
            # turning this guard into a silent no-op.
            $path = Join-Path $repoRoot (Join-Path 'operate/service' $name)
            if (-not (Test-Path -LiteralPath $path)) { continue }
            $checked++
            $text = Get-Content -LiteralPath $path -Raw
            # A wrapper that hands its work to the shared start or stop script is judged by that script.
            foreach ($sharedName in 'Start-ExtensionService.ps1', 'Stop-ExtensionService.ps1') {
                $shared = Join-Path (Split-Path -Parent $path) $sharedName
                if ($text -match [regex]::Escape($sharedName) -and (Test-Path -LiteralPath $shared)) { $text += "`n" + (Get-Content -LiteralPath $shared -Raw) }
            }
            if ($text -notmatch 'Use-LogLevelFromEnv') {
                $missing.Add($name)
            }
        }
        Assert-True ($checked -ge 8) "expected to find the setup's child scripts under operate/service/. Found $checked"
        Assert-True ($missing.Count -eq 0) `
            "these scripts run under Invoke-YurunaSetup.ps1 but ignore `$env:YURUNA_LOG_LEVEL, so -LogLevel Debug leaves them silent: $($missing -join ', ')"
    }
}

Describe 'setup elevated rebuild intent' {
    BeforeAll {
        $assignment = $script:setupAst.Find({
            param($node)
            $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$relaunchArgs' -and
            $node.Operator -eq [Management.Automation.Language.TokenKind]::Equals
        }, $true)
        $launch = $script:setupAst.Find({
            param($node)
            $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Start-Process' -and $node.Extent.Text -match '\$relaunchArgs'
        }, $true)
        $guard = $launch
        while ($guard -and $guard -isnot [Management.Automation.Language.TryStatementAst]) { $guard = $guard.Parent }
        Assert-NotNull $assignment
        Assert-NotNull $guard
    }

    It 'preserves an explicit rebuild across the elevated argument assembly' {
        $assembly = [scriptblock]::Create($script:setupSrc.Substring($assignment.Extent.StartOffset, $guard.Extent.StartOffset - $assignment.Extent.StartOffset))
        foreach ($rebuildRequested in @($false, $true)) {
            $forwarded = & {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Variables are the inputs read by the production argument-assembly scriptblock.')]
                param($Body, $Requested)
                $previousRebuild = $script:Rebuild
                $previousLogFile = $script:LogFile
                try {
                    $script:Rebuild = $Requested
                    $script:LogFile = ''
                    $AnswerFile = ''
                    $EffectiveLogLevel = 'Debug'
                    $null = $AnswerFile, $EffectiveLogLevel
                    . $Body
                    return $relaunchArgs
                } finally {
                    $script:Rebuild = $previousRebuild
                    $script:LogFile = $previousLogFile
                }
            } $assembly $rebuildRequested
            Assert-Equal $rebuildRequested ($forwarded -contains '-Rebuild') 'the elevated child must receive the same rebuild choice'
        }
    }

    It 'keeps the paths and options when the user name contains a space (<Case>)' -ForEach @(
        @{ Case = 'interactive'; Inputs = @(); ChildExit = 3 }
        @{ Case = 'answer file'; Inputs = @('-AnswerFile', 'lab answers.yml', '-LogPath', 'run log.log', '-Rebuild'); ChildExit = 0 }
        @{ Case = 'failure'; Inputs = @(); ChildExit = 17 }
    ) {
        $homeDir = Join-Path $TestDrive "Yuruna Test/$Case"
        $null = New-Item -ItemType Directory -Path $homeDir -Force
        Set-Content -LiteralPath (Join-Path $homeDir 'exit.txt') -Value $ChildExit
        $fixture = Join-Path $homeDir 'Invoke-YurunaSetup.ps1'
        $functions = foreach ($name in 'Import-SetupModule', 'Initialize-SetupLog') {
            $script:setupAst.Find({
                param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
            }, $true).Extent.Text
        }
        # Use the same command line without Windows elevation.
        $handoff = $script:setupSrc.Substring($assignment.Extent.StartOffset, $guard.Extent.EndOffset - $assignment.Extent.StartOffset)
        $handoff = $handoff.Replace('-Verb RunAs', '-NoNewWindow')
        $handoff | Should -Match '-NoNewWindow'
        $handoff | Should -Not -Match '-Verb'
        $parent = @'
param($TestRoot, $AnswerFile, $LogPath, $LogLevel, [switch]$Rebuild, [switch]$ReportRunnerReady)
$ErrorActionPreference = 'Stop'
if ($ReportRunnerReady) {
    $PSBoundParameters | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $PSScriptRoot 'received.json')
    exit [int](Get-Content -LiteralPath (Join-Path $PSScriptRoot 'exit.txt'))
}
Import-Module (Join-Path $TestRoot '../automation/Yuruna.Globalization.psm1') -DisableNameChecking
function Get-RepoRevisionLabel { 'fixture' }
function Get-CurrentPwshPath { [Environment]::ProcessPath }
function Write-SetupLogLine { }
function Write-SetupMessage($Message) { $Message }
function Write-SetupError($Message) { "error=$Message" }
function Write-SetupRunnerHandoff { 'runner-ready' }
function Exit-Setup($Code) { exit $Code }
$RepoRoot = $PSScriptRoot
$EffectiveLogLevel = 'Debug'
$Script:RunnerReadyExitCode = 3
Set-Location -LiteralPath $RepoRoot
Set-Content -LiteralPath 'lab answers.yml' -Value '{}'
'@
        Set-Content -LiteralPath $fixture -Value (@($parent) + $functions + 'Initialize-SetupLog -Path $LogPath' + $handoff)
        $output = (& ([Environment]::ProcessPath) -NoProfile -File $fixture -TestRoot (Split-Path $here) @Inputs 2>&1) -join "`n"
        if ($ChildExit -eq 17) {
            $LASTEXITCODE | Should -Be 17 -Because $output
            $output | Should -Match 'error=.*17'
        } else {
            $LASTEXITCODE | Should -Be 0 -Because $output
            $output | Should -Not -Match 'error='
        }
        ($output -match 'runner-ready') | Should -Be ($ChildExit -eq 3)
        $seen = Get-Content -Raw -LiteralPath (Join-Path $homeDir 'received.json') | ConvertFrom-Json
        $seen.LogLevel | Should -Be 'Debug'
        $seen.ReportRunnerReady.IsPresent | Should -BeTrue
        if ($Inputs.Count) {
            $seen.AnswerFile | Should -BeExactly (Join-Path $homeDir 'lab answers.yml')
            $seen.LogPath | Should -BeExactly (Join-Path $homeDir 'run log.log')
            $seen.Rebuild.IsPresent | Should -BeTrue
        } else {
            $seen.LogPath | Should -BeLike (Join-Path $homeDir 'data/log/setup.*.log')
            $seen.AnswerFile | Should -BeNullOrEmpty
            $seen.Rebuild | Should -BeNullOrEmpty
        }
        Test-Path -LiteralPath $seen.LogPath -PathType Leaf | Should -BeTrue
        if ($ChildExit -eq 17) { $output | Should -Match ([regex]::Escape($seen.LogPath)) }
    }
}
