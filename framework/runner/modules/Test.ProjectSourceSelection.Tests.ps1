<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42adb3a3-d392-473c-9950-ce00a1d52620
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test project entrypoint source selection
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
#>
#requires -version 7

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'Test.Assert.psm1') -Force -DisableNameChecking
    $script:Root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    Import-Module (Join-Path $script:Root 'framework/automation/Yuruna.Globalization.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $script:Root 'framework/automation/Yuruna.Configuration.psm1') -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot 'Test.SourceSelection.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot 'Test.RecoveryContract.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot 'Test.HostGit.psm1') -Global -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot 'Test.InnerRunner.psm1') -Force -DisableNameChecking
    Import-Module powershell-yaml -Force
    $script:EntryAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Root 'operate/Invoke-ProjectCycle.ps1'), [ref]$null, [ref]$null)
    $guards = @($script:EntryAst.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -ceq '-not (Assert-Elevation -HostPlatform (Get-HostPlatform))'
    })
    if ($guards.Count -ne 1) { throw 'Expected one native elevation admission check in the project entry point.' }
    $script:ElevationGuard = $guards[0]

    # What a cycle does before its inner refreshes the project: the cycle
    # process binds the installed framework, then the inner's configuration
    # gate (unless bypassed) selects the project pin for the generation.
    function Initialize-CycleSourceFixture {
        param([bool]$Gate)
        $configPath = $script:FixtureConfigPath
        $installed = Get-InstalledGitSourceSelection -RepoRoot $script:FixtureRepo
        if (-not (Write-GitSourceHandoff -RepoRoot $script:FixtureRepo -ConfigPath $configPath -CycleGeneration $env:YURUNA_CYCLE_GENERATION -Framework $installed -Confirm:$false)) {
            throw 'fixture handoff write failed'
        }
        if ($Gate) { $null = Invoke-GitSourceGate -RepoRoot $script:FixtureRepo -ConfigPath $configPath -CycleGeneration $env:YURUNA_CYCLE_GENERATION }
        # Upstream advances after the gate has selected its commit.
        [IO.File]::WriteAllText((Join-Path $script:Origin 'VERSION'), "advanced`n")
        & git -C $script:Origin commit -qam advanced
        return (Read-GitSourceHandoff -RepoRoot $script:FixtureRepo -ConfigPath $configPath -CycleGeneration $env:YURUNA_CYCLE_GENERATION)
    }
    function Invoke-CycleRefreshFixture {
        param($Handoff)
        $installed = Read-InstalledGitSource -RepoRoot $script:FixtureRepo
        $acceptedAt = if ($Handoff.project) { $Handoff.projectAcceptedAt } else { $null }
        return (Invoke-CycleProjectRefresh -RepoRoot $script:FixtureRepo -ProjectUrl $script:ProjectUrl -SourceSelection $Handoff.project `
            -SelectionAcceptedAt $acceptedAt -SourceContext $script:Context -InstalledProvenance $installed.project)
    }
}

# A one-shot project run did its own gate and checkout and then spawned the
# inner with -NoProjectClone, outside the runner's watchdog, ceiling and
# cycle-end hooks. The run is now one runner cycle, whose inner refreshes the
# project the way every runner cycle does; these cases hold that refresh to
# the pin the cycle's gate selected.
Describe 'The cycle refreshes the project from the pin its gate selected' {
    BeforeEach {
        $script:FixtureRepo = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:Origin = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:RecordPath = Join-Path $TestDrive 'handoff.json'
        $script:InstalledPath = Join-Path $TestDrive 'installed.json'
        Remove-Item $script:RecordPath, $script:InstalledPath -Force -ErrorAction SilentlyContinue
        $script:FixtureConfigPath = Get-YurunaConfigPath -ID test-config -RepoRoot $script:FixtureRepo -Default
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $script:FixtureConfigPath), $script:Origin -Force
        foreach ($path in $script:FixtureRepo, $script:Origin) {
            $null = New-YurunaTestGitRepository -Path $path -File @{ VERSION = "selected`n" } -CommitMessage 'selected'
        }
        & git -C $script:FixtureRepo remote add origin https://github.com/fixture/framework.git
        $script:Pin = ([string](& git -C $script:Origin rev-parse HEAD)).Trim()
        $script:ProjectUrl = 'https://github.com/fixture/project.git'
        $script:Context = @{ mode='off'; url=''; verificationPublicKeys=@(); mirrorOnlyMaxAgeSeconds=604800 }
        @{ repositories=@{projectUrl=$script:ProjectUrl; mirror=@{mode='off'}} } | ConvertTo-Yaml |
            Set-Content -LiteralPath $script:FixtureConfigPath
        $script:PriorGeneration = Save-YurunaTestEnvironment -Name 'YURUNA_CYCLE_GENERATION'
        $env:YURUNA_CYCLE_GENERATION = ('f' * 32) + ':99'
        $script:ConfigIndex = if ($env:GIT_CONFIG_COUNT) { [int]$env:GIT_CONFIG_COUNT } else { 0 }
        $script:ConfigKey = "GIT_CONFIG_KEY_$($script:ConfigIndex)"
        $script:ConfigValue = "GIT_CONFIG_VALUE_$($script:ConfigIndex)"
        $script:SavedGitConfig = Save-YurunaTestEnvironment -Name 'GIT_CONFIG_COUNT', $script:ConfigKey, $script:ConfigValue
        [Environment]::SetEnvironmentVariable($script:ConfigKey, "url.$($script:Origin.Replace('\','/')).insteadOf")
        [Environment]::SetEnvironmentVariable($script:ConfigValue, $script:ProjectUrl)
        $env:GIT_CONFIG_COUNT = [string]($script:ConfigIndex + 1)
        Mock Get-YurunaPrivateStatePath -ModuleName Test.SourceSelection {
            param($Name)
            @{ Resolved=$true; Path=$(if ($Name -eq 'installed-sources.json') { $script:InstalledPath } else { $script:RecordPath }) }
        }
        Mock Get-GitSourceConfiguration -ModuleName Test.SourceSelection {
            @{ context=$script:Context; projectUrl=$script:ProjectUrl; frameworkUrl='https://github.com/fixture/framework.git' }
        }
        Mock Get-GitRepositoryUpdateTarget -ModuleName Test.SourceSelection { @{Success=$true;Skipped=$true;SourceSelection=$null} }
        Mock Resolve-GitSourceSelection -ModuleName Test.SourceSelection {
            @{
                success=$true; repository='fixture/project'; ref='HEAD'; selectedSha=$script:Pin
                fetchRef=$script:Pin; fetchUrl=$script:ProjectUrl; source='origin'; verification='not-applicable'
                fallbackReason=''; failureClass=''
                resolvedDefaultBranch='refs/heads/main'; acceptedAt=[DateTimeOffset]::UtcNow.ToString('O')
            }
        }
        Mock Format-YurunaOperatorMessage { '' }
    }
    AfterEach {
        Restore-YurunaTestEnvironment -Saved $script:PriorGeneration
        Restore-YurunaTestEnvironment -Saved $script:SavedGitConfig
    }
    It 'clones the gate''s pin after the tip moved and records the actual provenance' {
        $handoff = Initialize-CycleSourceFixture -Gate $true
        $step = Invoke-CycleRefreshFixture -Handoff $handoff
        $step.Ok | Should -BeTrue
        (Get-Content (Join-Path $script:FixtureRepo 'data/work/project/VERSION') -Raw).Trim() | Should -Be selected
        ([string](& git -C (Join-Path $script:FixtureRepo 'data/work/project') rev-parse HEAD)).Trim() | Should -BeExactly $script:Pin
        $record = Get-Content $script:RecordPath -Raw | ConvertFrom-Json -AsHashtable
        $record.framework.verification | Should -Be not-applicable
        $record.project.selectedSha | Should -BeExactly $script:Pin
        (Get-Content $script:InstalledPath -Raw | ConvertFrom-Json -AsHashtable).project.selectedSha | Should -BeExactly $script:Pin
        Should -Invoke Resolve-GitSourceSelection -ModuleName Test.SourceSelection -Times 1
    }
    It 'selects the tip once itself when the gate was bypassed' {
        Mock Resolve-GitSourceSelection -ModuleName Test.HostGit {
            @{
                success=$true; repository='fixture/project'; ref='HEAD'; selectedSha=$script:Pin
                fetchRef=$script:Pin; fetchUrl=$script:ProjectUrl; source='origin'; verification='not-applicable'
                fallbackReason=''; failureClass=''
                resolvedDefaultBranch='refs/heads/main'; acceptedAt=[DateTimeOffset]::UtcNow.ToString('O')
            }
        }
        $handoff = Initialize-CycleSourceFixture -Gate $false
        $handoff.project | Should -BeNullOrEmpty
        $step = Invoke-CycleRefreshFixture -Handoff $handoff
        $step.Ok | Should -BeTrue
        ([string](& git -C (Join-Path $script:FixtureRepo 'data/work/project') rev-parse HEAD)).Trim() | Should -BeExactly $script:Pin
        (Get-Content $script:InstalledPath -Raw | ConvertFrom-Json -AsHashtable).project.selectedSha | Should -BeExactly $script:Pin
        Should -Invoke Resolve-GitSourceSelection -ModuleName Test.HostGit -Times 1
        Should -Invoke Resolve-GitSourceSelection -ModuleName Test.SourceSelection -Times 0
    }
    It 'never records installed provenance when the checkout fails' {
        Mock Invoke-CycleCheckoutStep -ModuleName Test.InnerRunner { [pscustomobject]@{ Ok=$false; Skipped=$false; ErrorMessage='fixture failed'; SourceSelection=@{ selectedSha=$script:Pin } } }
        $handoff = Initialize-CycleSourceFixture -Gate $true
        $step = Invoke-CycleRefreshFixture -Handoff $handoff
        $step.Ok | Should -BeFalse
        $step.ErrorMessage | Should -Be 'fixture failed'
        Test-Path $script:InstalledPath | Should -BeFalse
    }
}

Describe 'Invoke-ProjectCycle -WhatIf' {
    It 'keeps native elevation admission before the preview when access is <Allowed>' -ForEach @(@{Allowed=$false}, @{Allowed=$true}) {
        $fixture = @'
$script:Allowed=$false
$script:Stopped=$null
$ExitFailure=1
function Get-HostPlatform { 'host.windows.hyper-v' }
function Assert-Elevation { param($HostPlatform) $null=$HostPlatform; return $script:Allowed }
function Stop-WithReason { param($Code,$Step,$Reason) $script:Stopped=@{Code=$Code;Step=$Step;Reason=$Reason}; throw 'fixture-elevation-stop' }
'@
        $module = New-Module -ScriptBlock ([scriptblock]::Create($fixture + "`nfunction Invoke-Admission {`n" + $script:ElevationGuard.Extent.Text + "`n}"))
        & $module { param($value) $script:Allowed=$value } $Allowed
        if ($Allowed) {
            & $module { Invoke-Admission }
            & $module { $script:Stopped } | Should -BeNullOrEmpty
        } else {
            { & $module { Invoke-Admission } } | Should -Throw '*fixture-elevation-stop*'
            $stopped = & $module { $script:Stopped }
            $stopped.Code | Should -Be 1
            $stopped.Step | Should -BeExactly 'Pre-flight (elevation)'
            $stopped.Reason | Should -Match 'before the runner replaces <RepoRoot>/data/work/project'
        }
        $preview = $script:EntryAst.Find({param($node)
            $node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member.Extent.Text -eq 'ShouldProcess'
        }, $true)
        $script:ElevationGuard.Extent.EndOffset | Should -BeLessThan $preview.Extent.StartOffset
    }

    It 'imports its modules and reports the replacement without an error, changing nothing' {
        $config = Join-Path $TestDrive 'whatif.test.config.yml'
        [IO.File]::WriteAllText($config, "repositories:`n  projectUrl: file:///nonexistent/yuruna-project`n")
        # Supply native platform admission in the disposable copy so every host
        # exercises the real imports and preview. Admission is tested separately.
        $source = [IO.File]::ReadAllText((Join-Path $script:Root 'operate/Invoke-ProjectCycle.ps1'))
        $source = $source.Remove($script:ElevationGuard.Extent.StartOffset, $script:ElevationGuard.Extent.Text.Length)
        $source = $source.Replace('$PSScriptRoot', "'" + (Join-Path $script:Root 'operate').Replace("'", "''") + "'")
        $entry = Join-Path $TestDrive 'Invoke-ProjectCycle.preview.ps1'
        [IO.File]::WriteAllText($entry, $source)
        $before = [IO.File]::ReadAllText($config)
        $stderrPath = Join-Path $TestDrive 'whatif.err'
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR', 'YURUNA_LOG_DIR'
        $runtime = Join-Path $TestDrive 'runtime'
        try {
            $env:YURUNA_RUNTIME_DIR = $runtime
            $env:YURUNA_LOG_DIR = Join-Path $TestDrive 'log'
            $out = & (Get-Process -ID $PID).Path -NoProfile -NonInteractive -File $entry -WhatIf -ConfigPath $config 2> $stderrPath
            $exit = $LASTEXITCODE
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
        [IO.File]::ReadAllText($stderrPath) | Should -BeNullOrEmpty -Because 'the preview raises no error while its modules import'
        [IO.File]::ReadAllText($config) | Should -Be $before
        Test-Path -LiteralPath $runtime | Should -BeFalse -Because 'the preview stops before it claims the runtime'
        $exit | Should -Be 0
        (@($out) -join "`n") | Should -Match 'file:///nonexistent/yuruna-project'
    }
}

Describe 'Invoke-ProjectCycle runs one runner cycle' {
    It 'dispatches through the runner and restores the caller''s generation on every outcome' {
        $commands = @($script:EntryAst.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] }, $true))
        $names = @($commands | ForEach-Object { $_.GetCommandName() })
        $names | Should -Contain 'Invoke-OuterCycleDispatch'
        $names | Should -Contain 'Get-OneShotCycleExitCode'
        foreach ($inline in 'Invoke-CycleCheckoutStep', 'Update-ProjectClone', 'Invoke-GitSourceGate', 'Invoke-PreCycleConfigCheck', 'Invoke-RunnerOuterCycle', 'New-InnerRunnerArgumentList') {
            $names | Should -Not -Contain $inline -Because "the cycle's own processes own $inline"
        }
        $dispatch = @($commands | Where-Object { $_.GetCommandName() -eq 'Invoke-OuterCycleDispatch' })[0]
        $owner = $dispatch.Parent
        while ($owner -and $owner -isnot [Management.Automation.Language.TryStatementAst]) { $owner = $owner.Parent }
        $owner | Should -Not -BeNullOrEmpty
        $owner.Finally.Extent.Text | Should -Match '\$env:YURUNA_CYCLE_GENERATION = \$previousGeneration'
        $state = $script:EntryAst.Find({ param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$cycleState' }, $true)
        $state.Right.Extent.Text | Should -Match 'CycleScript\s+= Join-Path \$ModulesDir ''Invoke-CycleWorker\.ps1'''
        $state.Right.Extent.Text | Should -Match 'NoGitPull\s+= \$true'
        $state.Right.Extent.Text | Should -Match 'CycleGeneration = \$env:YURUNA_CYCLE_GENERATION'
    }
}
