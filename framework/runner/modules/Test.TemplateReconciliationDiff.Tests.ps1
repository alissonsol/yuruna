<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42fca3ae-ff54-4779-a27e-25c44c02ade3
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test configsync pester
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
    Verifies that the runner, validator and setup share document reconciliation
    and the provider's write gate.
#>

BeforeAll {
$here       = Split-Path -Parent $PSCommandPath
$repoRoot   = (Resolve-Path (Join-Path -Path $here -ChildPath '../../..')).Path
$modulePath = Join-Path $repoRoot 'framework/runner/modules/Test.TemplateReconciliation.psm1'

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

function Get-ModuleAst {
    [CmdletBinding()]
    [OutputType([System.Management.Automation.Language.ScriptBlockAst])]
    param([Parameter(Mandatory)][string]$Path)
    return Get-YurunaTestFileAst -Path $Path
}

function Get-FunctionAst {
    [CmdletBinding()]
    [OutputType([System.Management.Automation.Language.FunctionDefinitionAst])]
    param([Parameter(Mandatory)]$RootAst, [Parameter(Mandatory)][string]$FunctionName)
    $f = Get-YurunaTestFunctionAst -Ast $RootAst -FunctionName $FunctionName
    if (-not $f) { throw "Function '$FunctionName' not found." }
    return $f
}

function Test-AstCallsCommand {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)]$Ast, [Parameter(Mandatory)][string]$CommandName)
    return ((Get-YurunaTestCommandCallCount -Ast $Ast -CommandName $CommandName) -gt 0)
}

$rootAst = Get-ModuleAst -Path $modulePath
$repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
}

Describe 'configuration writers share the reconciliation and write gate' {
    It 'the runner, validator and setup call the document-level operation' {
        foreach ($relativePath in @('framework/runner/modules/Invoke-InnerRunner.ps1', 'operate/Test-RunnerConfig.ps1', 'install/Invoke-YurunaSetup.ps1')) {
            $ast = Get-ModuleAst -Path (Join-Path $repoRoot $relativePath)
            Assert-True (Test-AstCallsCommand -Ast $ast -CommandName 'Update-YurunaConfigDocument') "$relativePath uses the document reconciliation"
        }
    }
    It 'the document operation uses registered policy and compares its rendered text before calling the provider' {
        $configModule = Join-Path $repoRoot 'framework/automation/Yuruna.Configuration.psm1'
        $update = Get-FunctionAst -RootAst (Get-ModuleAst -Path $configModule) -FunctionName 'Update-YurunaConfigDocument'
        Assert-True (Test-AstCallsCommand -Ast $update -CommandName 'Get-YurunaConfigPolicy') 'registered policy prepares the write'
        Assert-Match -Pattern '\$rendered\s+-cne\s+\$snapshot\.Text' -Actual $update.Extent.Text
        Assert-True (Test-AstCallsCommand -Ast $update -CommandName 'Invoke-YurunaConfigChange') 'the provider owns the write and versions'
    }
    It 'the template policy preserves the out-of-band secrets node' {
        $reconcile = Get-FunctionAst -RootAst $rootAst -FunctionName 'Get-TestConfigReconciliation'
        Assert-True (Test-AstCallsCommand -Ast $reconcile -CommandName 'Copy-HashtableWithoutSecretNode') 'change detection omits secrets'
        Assert-Match -Pattern '\$merged\[''secrets''\]\s*=' -Actual $reconcile.Extent.Text
    }
}

Describe 'the runner applies reconciliation outcomes at cycle start' {
    BeforeAll {
        $runnerSource = [IO.File]::ReadAllText((Join-Path $repoRoot 'framework/runner/modules/Invoke-InnerRunner.ps1'))
        $start = $runnerSource.IndexOf('# --- REGION: Read config')
        $end = $runnerSource.IndexOf('$script:Config = $Config', $start)
        $runnerConfigSection = $runnerSource.Substring($start, $end - $start)
        $child = Join-Path $TestDrive 'runner-config-probe.ps1'
        $driver = @'
param($RepoRoot, $FrameworkRoot, $Mode)
$ErrorActionPreference = 'Stop'
Import-Module powershell-yaml -ErrorAction Stop
Import-Module (Join-Path $FrameworkRoot 'framework/automation/Yuruna.Configuration.psm1') -DisableNameChecking
# Echo message arguments so assertions can inspect values independently of locale.
function Format-YurunaOperatorMessage {
    param($Key, $Arguments)
    "$Key $($Arguments | ConvertTo-Json -Compress)"
}
$TemplatePath = Get-YurunaConfigPath -ID test-config -Template -RepoRoot $RepoRoot
$ConfigPath = Get-YurunaConfigPath -ID test-config -RepoRoot $RepoRoot
$HandoffMode = @{ Mode = $Mode }
$ExitFailure = 1

'@
        [IO.File]::WriteAllText($child, $driver + $runnerConfigSection + "'runner-continued'`n")
    }

    BeforeEach {
        $script:ProbeRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:ProbeTemplate = Join-Path $script:ProbeRoot 'config/template/test.config.yml.template'
        $script:ProbeConfigPath = Join-Path $script:ProbeRoot 'config/current/test.config.yml'
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $script:ProbeTemplate))
        [IO.File]::WriteAllText($script:ProbeTemplate, "repositories:`n  projectUrl: https://framework.invalid/default`n")
    }

    It 'logs the seeded path once and continues when no copy existed' {
        $output = & pwsh -NoProfile -NonInteractive -File $child $script:ProbeRoot $repoRoot normal 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
        $seedLines = @($output | Where-Object { "$_" -match 'runner\.config_reconciliation_seeded' })
        $seedLines.Count | Should -Be 1
        $seedArguments = ([string]$seedLines[0]).Split(' ', 2)[1] | ConvertFrom-Json
        $seedArguments.path | Should -BeExactly $script:ProbeConfigPath
        $output | Should -Contain 'runner-continued'
        [IO.File]::ReadAllText($script:ProbeConfigPath) | Should -BeExactly ([IO.File]::ReadAllText($script:ProbeTemplate))
    }

    It 'leaves a missing document absent during handoff preflight' {
        $output = & pwsh -NoProfile -NonInteractive -File $child $script:ProbeRoot $repoRoot preflight 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
        $output | Should -Contain 'runner-continued'
        Test-Path -LiteralPath $script:ProbeConfigPath | Should -BeFalse
    }

    It 'stops after identifying dropped keys and preserves the operator value and prior bytes' {
        $original = "repositories:`n  projectUrl: file:///operator/project`nretiredKey: retained`n"
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $script:ProbeConfigPath))
        [IO.File]::WriteAllText($script:ProbeConfigPath, $original)
        $output = & pwsh -NoProfile -NonInteractive -File $child $script:ProbeRoot $repoRoot normal 2>&1
        $LASTEXITCODE | Should -Be 1
        $output | Should -Not -Contain 'runner-continued'
        ($output -join "`n") | Should -Match 'runner\.config_reconciliation_dropped.*retiredKey'
        [IO.File]::ReadAllText($script:ProbeConfigPath) | Should -Match 'file:///operator/project'
        $history = @(Get-ChildItem -LiteralPath (Join-Path $script:ProbeRoot 'config/previous/test.config.yml') -File)
        $history.Count | Should -Be 1
        [IO.File]::ReadAllText($history[0].FullName) | Should -BeExactly $original
    }
}

Describe 'setup reports drops and continues the configuration step' {
    It 'records an unmet condition and proceeds to the project update' {
        $fixtureRoot = Join-Path $TestDrive 'setup-config'
        $template = Join-Path $fixtureRoot 'config/template/test.config.yml.template'
        $configPath = Join-Path $fixtureRoot 'config/current/test.config.yml'
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $template))
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $configPath))
        [IO.File]::WriteAllText($template, "repositories:`n  projectUrl: https://framework.invalid/default`n")
        $original = "repositories:`n  projectUrl: file:///operator/project`nretiredKey: retained`n"
        [IO.File]::WriteAllText($configPath, $original)

        $setupSource = [IO.File]::ReadAllText((Join-Path $repoRoot 'install/Invoke-YurunaSetup.ps1'))
        $start = $setupSource.IndexOf('# --- REGION: 2. Config')
        $end = $setupSource.IndexOf('# --- REGION: 3. Folders', $start)
        $child = Join-Path $TestDrive 'setup-config-probe.ps1'
        $driver = @'
param($RepoRoot, $FrameworkRoot, $ConfigPath)
$ErrorActionPreference = 'Stop'
Import-Module powershell-yaml -ErrorAction Stop
Import-Module (Join-Path $FrameworkRoot 'framework/automation/Yuruna.Configuration.psm1') -DisableNameChecking
function Format-YurunaOperatorMessage { param($Key, $Arguments) "$Key $($Arguments.keys)" }
function Import-SetupModule { param($Path) }
function Add-UnmetCondition { param($Reason) Write-Host "unmet $Reason" }
function Set-SetupProjectUrl {
    param($ConfigPath, $ProjectUrl, [switch]$FromAnswerFile)
    Write-Host 'project update reached'
}
function Invoke-SetupStep {
    param($Name, [switch]$Critical, $AlreadyDone, $Action)
    if (-not (& $AlreadyDone)) { & $Action }
}
$TestRoot = Join-Path $FrameworkRoot 'framework/runner'
$projectUrl = 'file:///operator/project'
$storageKind = 'local'
$isWorker = $false
$projectUrlFromAnswer = $false

'@
        [IO.File]::WriteAllText($child, $driver + $setupSource.Substring($start, $end - $start))
        $output = & pwsh -NoProfile -NonInteractive -File $child $fixtureRoot $repoRoot $configPath 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
        $lines = $output -join "`n"
        $lines | Should -Match 'unmet runner\.config_reconciliation_dropped retiredKey'
        $lines | Should -Match 'project update reached'
        [IO.File]::ReadAllText($configPath) | Should -Match 'file:///operator/project'
        $history = @(Get-ChildItem -LiteralPath (Join-Path $fixtureRoot 'config/previous/test.config.yml') -File)
        $history.Count | Should -Be 1
        [IO.File]::ReadAllText($history[0].FullName) | Should -BeExactly $original
    }
}

Describe 'the function lookup behind these guards' {
    It 'throws for a function the module does not define' {
        # A guard reads what the lookup hands it. Were an absent function to come
        # back as nothing, a guard asserting that something is NOT in it would
        # pass against nothing.
        Assert-Throw { Get-FunctionAst -RootAst $rootAst -FunctionName 'Get-FunctionThatIsNotDefined' } 'not found' `
            'an absent function must stop the test that asked for it'
    }
}
