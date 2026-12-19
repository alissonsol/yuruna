<#PSScriptInfo
.VERSION 2026.12.18
.GUID 423f54e6-56bb-471f-b619-23c0a5564178
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test host service cycle refresh pester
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
    Verify the per-cycle host-service refresh leaves relaunch decisions to the
    launcher and preserves the startup and debug callers' restart policies.
.DESCRIPTION
    Start-HostService.ps1 compares its persisted server.sha against the
    current framework HEAD and relaunches on a mismatch or an unanswered
    probe. That check picks up a mid-cycle Git pull. The runtime reads
    configuration, pages, logs and archives per request.
#>

if (-not (Get-Command -Name Describe -ErrorAction SilentlyContinue)) {
    Write-Error "Run this suite with Invoke-Pester -Path '$PSCommandPath'."
    exit 1
}

BeforeAll {
    $script:RepoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    Import-Module (Join-Path $PSScriptRoot 'Test.Assert.psm1') -Force -DisableNameChecking

    function Test-CommandBindsSwitch {
        param([Parameter(Mandatory)][Management.Automation.Language.CommandAst]$Command, [Parameter(Mandatory)][string]$Name)
        @($Command.CommandElements | Where-Object {
                $_ -is [Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq $Name
            }).Count -gt 0
    }
}

Describe 'the per-cycle host-service refresh no longer forces a relaunch' {
    It 'binds no Start-YurunaHostServiceIfEnabled call to -Restart' {
        $ast = Get-YurunaTestFileAst -Path (Join-Path $PSScriptRoot 'Test.InnerRunner.psm1')
        $calls = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Start-YurunaHostServiceIfEnabled' }, $true))
        $calls.Count | Should -BeGreaterThan 0
        foreach ($call in $calls) {
            Test-CommandBindsSwitch -Command $call -Name 'Restart' | Should -BeFalse -Because "$($call.Extent.Text) still forces a relaunch every cycle"
        }
    }
}

Describe 'the launcher still relaunches on stale code or a dead server, which is what makes dropping -Restart safe' {
    It 'still compares the persisted commit against the current framework HEAD' {
        $text = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'operate/service/Start-HostService.ps1')
        $text | Should -Match ([regex]::Escape('if ($currentSha -and $persistedSha -and ($currentSha -eq $persistedSha))'))
    }
    It 'still imports Test.Config.psm1, so an operator edit to test.config.yml needs no restart either' {
        $text = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'operate/service/Start-HostServiceListener.ps1')
        $text | Should -Match "Import-Module \(Join-Path .*RepoRoot 'framework/runner/modules/Test\.Config\.psm1'\)"
    }
}

Describe 'the other two callers keep their own relaunch flags' {
    It 'Debug-TestSequence still passes -Restart' {
        $ast = Get-YurunaTestFileAst -Path (Join-Path $script:RepoRoot 'operate/Debug-TestSequence.ps1')
        $calls = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Start-YurunaHostServiceIfEnabled' }, $true))
        $calls.Count | Should -Be 1
        Test-CommandBindsSwitch -Command $calls[0] -Name 'Restart' | Should -BeTrue
    }
    It 'the startup path still omits -Restart' {
        $ast = Get-YurunaTestFileAst -Path (Join-Path $script:RepoRoot 'framework/runner/modules/Invoke-InnerRunner.ps1')
        $calls = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Start-YurunaHostServiceIfEnabled' }, $true))
        $calls.Count | Should -Be 1
        Test-CommandBindsSwitch -Command $calls[0] -Name 'Restart' | Should -BeFalse
    }
}
