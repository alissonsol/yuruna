<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42305b75-dbdd-448e-8c59-ffaf93235629
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test runner outer-loop pester
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
.ICONURI
.EXTERNALMODULEDEPENDENCIES powershell-yaml
.REQUIREDSCRIPTS
.EXTERNALSCRIPTDEPENDENCIES
.RELEASENOTES
.PRIVATEDATA
#>

#requires -version 7

<#
.SYNOPSIS
    Pester coverage for the per-pool cycle override merge in Test.OuterRunner.psm1:
    Get-OuterPoolCycleOverride (pure extraction) and the override-WINS precedence in
    Get-OuterAutomaticRepair / Get-OuterStepTimeoutSeconds (pool > test.config.yml > default).
    Also the runner gate at the dispatch and cycle sites, the gate
    outcomes of the loop, and its automatic-repair call sites.
#>

# The loop resolves Set-RunnerState and the automatic-repair trigger commands
# from the global command table at call time (Get-Command-guarded), so their
# stubs, and the lists those stubs record into, must live in the global scope.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
    Justification = 'The global command table is the resolution contract under test: the loop finds Set-RunnerState and the trigger commands there, so the recording stubs and their lists straddle that scope.')]
param()

BeforeAll {
$here = Split-Path -Parent $PSCommandPath
Import-Module (Join-Path $here 'Test.Config.psm1')          -Force -DisableNameChecking -ErrorAction SilentlyContinue
Import-Module (Join-Path $here 'Test.OuterRunner.psm1') -Force -DisableNameChecking -ErrorAction SilentlyContinue
Import-Module (Join-Path $here 'Test.InnerSpawn.psm1')      -Force -DisableNameChecking -ErrorAction SilentlyContinue
Import-Module (Join-Path $here 'Test.PoolSync.psm1')        -Force -DisableNameChecking -ErrorAction SilentlyContinue
# Loaded because the outer entry point loads it too: Get-OuterStatusBaseUrl
# resolves the host-service gate + port through it.
Import-Module (Join-Path $here 'Test.Prelude.psm1')         -Force -DisableNameChecking -ErrorAction SilentlyContinue
try { Import-Module powershell-yaml -Force -ErrorAction Stop } catch { Write-Warning 'powershell-yaml unavailable.' }

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking
# The private state root and the runner gate resolve under $HOME; a scratch
# home keeps this suite and every process it starts off the operator's own.
$script:TestHome = Enter-YurunaTestHome

$script:ConfigFileDir = New-YurunaTestTempDir -Prefix 'ol-config'

function New-TempConfig {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test fixture: writes a throwaway config file under the suite temp folder; not user-facing state.')]
    [CmdletBinding()]
    param([string]$Yaml)
    $p = Join-Path $script:ConfigFileDir ([guid]::NewGuid().ToString('N') + '.yml')
    Set-Content -LiteralPath $p -Value $Yaml -Encoding utf8
    return $p
}

# Pure value fixtures belong at file scope, above the first Describe: a Describe body is
# evaluated during the discovery pass and everything it declares is torn down before the
# first It runs, so a path declared inside one reaches the assertion as $null. Fixtures
# that write temp files go in BeforeAll/AfterAll instead (see below), which run in the
# run phase and so are still standing when the It executes.
$script:InnerScriptPath = 'C:\repo\framework\runner\modules\Invoke-InnerRunner.ps1'

}

Describe 'Test-OuterNoHostServiceForwarded (embedded -NoHostService detection)' {
    It 'is TRUE when -NoHostService is forwarded (real New-InnerRunnerArgumentList shape)' {
        $al = New-InnerRunnerArgumentList -ScriptPath $script:InnerScriptPath -Parameters ([ordered]@{ ConfigPath = 'C:\x.yml'; NoHostService = ([switch]$true); HostPlatform = 'host.windows.hyper-v' })
        Assert-True (Test-OuterNoHostServiceForwarded -ArgList $al) 'the embedded -NoHostService token in the combined -Command element is detected'
    }
    It 'is FALSE when -NoHostService is NOT forwarded' {
        $al = New-InnerRunnerArgumentList -ScriptPath $script:InnerScriptPath -Parameters ([ordered]@{ ConfigPath = 'C:\x.yml'; HostPlatform = 'host.windows.hyper-v' })
        Assert-False (Test-OuterNoHostServiceForwarded -ArgList $al) 'no -NoHostService forwarded'
    }
    It 'does not false-match a longer -NoHostServiceFoo token' {
        Assert-False (Test-OuterNoHostServiceForwarded -ArgList @('-NoLogo', '-Command', "& 'x' -NoHostServiceFoo 'bar'")) 'whole-token match only'
    }
    It 'is FALSE for null or empty ArgList' {
        Assert-False (Test-OuterNoHostServiceForwarded -ArgList $null) 'null'
        Assert-False (Test-OuterNoHostServiceForwarded -ArgList @())   'empty'
    }
}

Describe 'Get-OuterRemoteSha (bounded source resolution)' {
    BeforeEach {
        Mock -ModuleName Test.OuterRunner Get-GitSourceConfiguration { @{context=@{mode='prefer'}} }
    }
    It 'returns the immutable SHA selected through the shared resolver' {
        Mock -ModuleName Test.OuterRunner Resolve-GitSourceSelection { @{success=$true;selectedSha=('a'*40)} }
        Assert-Equal ('a'*40) (Get-OuterRemoteSha -RemoteUrl 'https://example/repo.git')
        Should -Invoke -ModuleName Test.OuterRunner Resolve-GitSourceSelection -Times 1 -Exactly -ParameterFilter { $Operation -eq 'Poll' -and $SourceContext.mode -eq 'prefer' }
    }
    It 'returns $null on a non-zero exit (timeout/failure/no-git)' {
        Mock -ModuleName Test.OuterRunner Resolve-GitSourceSelection { @{success=$false;failureClass='network_timeout'} }
        Assert-Equal $null (Get-OuterRemoteSha -RemoteUrl 'https://example/repo.git')
    }
    It 'returns $null for an empty remote URL without invoking git' {
        Mock -ModuleName Test.OuterRunner Resolve-GitSourceSelection { throw 'resolution must not run for an empty URL' }
        Assert-Equal $null (Get-OuterRemoteSha -RemoteUrl '')
    }
}

Describe 'Invoke-OuterNetworkGit (bounded, credential-chained runner)' {
    # Execution must stay on Invoke-PoolSyncGitCapture (wall-clock cap +
    # process-tree kill), whatever credential sources are loaded -- these pin
    # that, plus the immediate surfacing of credential-independent failures.
    It 'returns the bounded runner result with a combined Output' {
        Mock -ModuleName Test.OuterRunner Invoke-PoolSyncGitCapture { @{ ExitCode = 0; StdOut = "ok`n"; StdErr = '' } }
        $r = Invoke-OuterNetworkGit -ArgumentList @('fetch')
        Assert-Equal -Expected 0 -Actual $r.ExitCode -Because 'the bounded runner exit code is surfaced'
        Assert-Equal -Expected 'ok' -Actual $r.Output -Because 'StdOut+StdErr are combined and trimmed into Output'
    }
    It 'surfaces a credential-independent failure (timeout) from a single bounded run' {
        Mock -ModuleName Test.OuterRunner Invoke-PoolSyncGitCapture { @{ ExitCode = 124; StdOut = ''; StdErr = '' } }
        $r = Invoke-OuterNetworkGit -ArgumentList @('fetch') -TimeoutSeconds 5
        Assert-Equal -Expected 124 -Actual $r.ExitCode -Because 'the timeout exit code is surfaced as-is'
        Should -Invoke -ModuleName Test.OuterRunner Invoke-PoolSyncGitCapture -Exactly -Times 1 -Scope It
    }
}

Describe 'Get-OuterPoolCycleOverride (pure extraction)' {
    It 'returns an empty map for null / no-config / no-cycle pools' {
        Assert-Equal -Expected 0 -Actual (Get-OuterPoolCycleOverride -Pool $null).Count -Because 'null -> empty'
        Assert-Equal -Expected 0 -Actual (Get-OuterPoolCycleOverride -Pool ([ordered]@{ poolID = 'lab' })).Count -Because 'no config -> empty'
        Assert-Equal -Expected 0 -Actual (Get-OuterPoolCycleOverride -Pool ([ordered]@{ config = [ordered]@{} })).Count -Because 'no cycle -> empty'
    }
    It 'returns the cycle map when present' {
        $pool = [ordered]@{ config = [ordered]@{ cycle = [ordered]@{ automaticRepair = [ordered]@{ enabled = $true }; stepTimeoutSeconds = 12 } } }
        $tc = Get-OuterPoolCycleOverride -Pool $pool
        Assert-True  $tc['automaticRepair']['enabled'] 'nested block carried'
        Assert-Equal -Expected 12 -Actual $tc['stepTimeoutSeconds'] -Because 'value carried'
    }
}

Describe 'Get-OuterAutomaticRepair (pool override WINS over config > default)' {
    # As a try/finally around the It blocks, these temp configs were written AND deleted
    # during the discovery pass, so every It below then read a config path that no longer
    # existed -- the override precedence would silently resolve against defaults instead of
    # the authored file. BeforeAll/AfterAll run in the run phase, which keeps them alive.
    BeforeAll {
        $script:CfgRemediationOn  = New-TempConfig "cycle:`n  automaticRepair:`n    enabled: true`n    repairAttemptLimit: 4`n"
        $script:CfgRemediationOff = New-TempConfig "cycle:`n  automaticRepair:`n    enabled: false`n"
    }
    AfterAll { Remove-Item -LiteralPath $script:CfgRemediationOn, $script:CfgRemediationOff -Force -ErrorAction SilentlyContinue }

    It 'reads the local config when there is no pool override' {
        $r = Get-OuterAutomaticRepair -ConfigPath $script:CfgRemediationOn
        Assert-True  $r.Enabled 'config enabled'
        Assert-Equal -Expected 4 -Actual $r.MaxAttempts -Because 'config maxAttempts'
    }
    It 'defaults to off / 2 when the config omits the keys' {
        $r = Get-OuterAutomaticRepair -ConfigPath $script:CfgRemediationOff
        Assert-False $r.Enabled 'config off'
        Assert-Equal -Expected 2 -Actual $r.MaxAttempts -Because 'default maxAttempts'
    }
    It 'lets a pool override ENGAGE remediation over a config that is off' {
        $r = Get-OuterAutomaticRepair -ConfigPath $script:CfgRemediationOff -PoolCycleOverride @{ automaticRepair = @{ enabled = $true; repairAttemptLimit = 3 } }
        Assert-True  $r.Enabled 'override engages'
        Assert-Equal -Expected 3 -Actual $r.MaxAttempts -Because 'override maxAttempts wins'
    }
    It 'lets a pool override DISABLE remediation over a config that is on' {
        $r = Get-OuterAutomaticRepair -ConfigPath $script:CfgRemediationOn -PoolCycleOverride @{ automaticRepair = @{ enabled = $false } }
        Assert-False $r.Enabled 'override disables'
    }
    # A half-saved edit read as no configuration turned recovery off on every
    # host that was in the middle of a failure pause.
    It 'keeps the last configuration that parsed while an edit leaves the file broken' {
        $path = New-TempConfig "cycle:`n  automaticRepair:`n    enabled: true`n    repairAttemptLimit: 4`n"
        try {
            Assert-True (Get-OuterAutomaticRepair -ConfigPath $path).Enabled 'fixture sanity: on'
            Set-Content -LiteralPath $path -Value "cycle:`n  automaticRepair: [unclosed" -Encoding utf8
            $r = Get-OuterAutomaticRepair -ConfigPath $path -WarningAction SilentlyContinue
            Assert-True $r.Enabled 'the broken edit does not turn recovery off'
            Assert-Equal -Expected 4 -Actual $r.MaxAttempts -Because 'the last good budget'
        } finally { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
    }
}

# The outer runner decides from test.config.yml for its whole life, so one
# read that drops -LastGoodOnError turns a half-saved edit back into "no
# configuration" for that decision alone, and every case above still passes.
Describe 'Every configuration read of the resident runner keeps the last configuration that parsed' {
    It 'passes -LastGoodOnError at every Get-YurunaConfigContent call in the outer runner and the host-repair threshold' {
        $here = Split-Path -Parent $PSCommandPath
        # The floors are the reads that exist; a count under one means the
        # scan stopped finding them, which must not pass as "none is missing".
        $missing = [System.Collections.Generic.List[string]]::new()
        foreach ($file in @(@{ Name = 'Test.OuterRunner.psm1'; Floor = 13 }, @{ Name = 'Test.HostRepairTrigger.psm1'; Floor = 1 })) {
            $ast = Get-YurunaTestFileAst -Path (Join-Path $here $file.Name)
            $reads = @($ast.FindAll({ param($n)
                $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Get-YurunaConfigContent' }, $true))
            Assert-True ($reads.Count -ge $file.Floor) "$($file.Name): found $($reads.Count) Get-YurunaConfigContent call(s), expected at least $($file.Floor)"
            foreach ($read in $reads) {
                $switches = @($read.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object ParameterName)
                if ($switches -notcontains 'LastGoodOnError') {
                    $owner = $read.Parent
                    while ($owner -and $owner -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $owner = $owner.Parent }
                    $missing.Add(('{0}:{1} in {2}' -f $file.Name, $read.Extent.StartLineNumber, $(if ($owner) { $owner.Name } else { '<script>' })))
                }
            }
        }
        Assert-Equal -Expected 0 -Actual $missing.Count -Because "these reads fall back to defaults on a half-saved edit: $($missing -join '; ')"
    }
    It 'keeps the failure pause polling the last project remote while an edit leaves the file broken' {
        $path = New-TempConfig "repositories:`n  projectUrl: https://example.test/project.git`n"
        try {
            Assert-Equal -Expected 'https://example.test/project.git' -Actual (Get-OuterProjectUrl -ConfigPath $path) -Because 'fixture sanity'
            Set-Content -LiteralPath $path -Value "repositories: [unclosed" -Encoding utf8
            Assert-Equal -Expected 'https://example.test/project.git' -Actual (Get-OuterProjectUrl -ConfigPath $path -WarningAction SilentlyContinue) `
                -Because 'a broken save must not stop the pause from watching the project for a new commit'
        } finally { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Get-OuterCycleSummaryLine (per-cycle console line + shareable transcript link)' {
    BeforeAll {
        $script:SummaryDir = New-YurunaTestTempDir -Prefix 'ol-sum'
        $script:SavedSummaryRuntime = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $script:SavedPublicUrl = Save-YurunaTestEnvironment -Name 'YURUNA_STATUS_PUBLIC_URL'
        $env:YURUNA_RUNTIME_DIR = $script:SummaryDir
        # Pinning the published base keeps the assertions off this machine's
        # live interface list; the address-discovery branch is covered below.
        $env:YURUNA_STATUS_PUBLIC_URL = 'http://10.1.2.3:8080/'
        $script:SummaryCfg = New-TempConfig "hostService:`n  port: 8080`n"
    }
    AfterAll {
        Restore-YurunaTestEnvironment -Saved $script:SavedSummaryRuntime
        Restore-YurunaTestEnvironment -Saved $script:SavedPublicUrl
        Remove-Item -LiteralPath $script:SummaryCfg -Force -ErrorAction SilentlyContinue
        Remove-YurunaTestTempDir $script:SummaryDir
    }

    It 'names the cycle, the verdict, and the short /cycle/`<number`> link' {
        Set-Content -LiteralPath (Join-Path $script:SummaryDir 'status.json') -Encoding utf8 `
            -Value '{"cycle":4062,"cycleFolderUrl":"log/004062.2026-07-27.16-55-00.4287d16ff2c346a98ea90fd3a0c307da/"}'
        Assert-Equal -Expected 'Cycle 004062 - FAIL: http://10.1.2.3:8080/cycle/004062' `
            -Actual (Get-OuterCycleSummaryLine -ConfigPath $script:SummaryCfg -ExitCode 1) `
            -Because 'a non-zero inner exit reads FAIL'
        Assert-Equal -Expected 'Cycle 004062 - PASS: http://10.1.2.3:8080/cycle/004062' `
            -Actual (Get-OuterCycleSummaryLine -ConfigPath $script:SummaryCfg -ExitCode 0) `
            -Because 'exit 0 reads PASS'
    }
    It 'links by number alone, so a folder left mid-lifecycle still resolves' {
        # A killed cycle keeps its .incomplete folder name; the number in the
        # link is suffix-free, so the server resolves whatever is on disk.
        Set-Content -LiteralPath (Join-Path $script:SummaryDir 'status.json') -Encoding utf8 `
            -Value '{"cycle":4052,"cycleFolderUrl":"log/004052.2026-07-27.00-13-06.4287d16ff2c346a98ea90fd3a0c307da.incomplete/"}'
        Assert-Equal -Expected 'Cycle 004052 - FAIL: http://10.1.2.3:8080/cycle/004052' `
            -Actual (Get-OuterCycleSummaryLine -ConfigPath $script:SummaryCfg -ExitCode 1) `
            -Because 'the lifecycle suffix never reaches the link'
    }
    It 'still names the cycle when there is no server to link to' {
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_STATUS_PUBLIC_URL'
        $cfgOff = New-TempConfig "hostService:`n  enabled: false`n"
        try {
            Remove-Item Env:\YURUNA_STATUS_PUBLIC_URL -ErrorAction SilentlyContinue
            Set-Content -LiteralPath (Join-Path $script:SummaryDir 'status.json') -Value '{"cycle":7}' -Encoding utf8
            Assert-Equal -Expected 'Cycle 000007 - PASS' `
                -Actual (Get-OuterCycleSummaryLine -ConfigPath $cfgOff -ExitCode 0) `
                -Because 'the verdict is still worth printing without a link'
        } finally {
            Restore-YurunaTestEnvironment -Saved $saved
            Remove-Item -LiteralPath $cfgOff -Force -ErrorAction SilentlyContinue
        }
    }
    It 'returns an empty string when the cycle left no status document' {
        Remove-Item -LiteralPath (Join-Path $script:SummaryDir 'status.json') -Force -ErrorAction SilentlyContinue
        Assert-Equal -Expected '' -Actual (Get-OuterCycleSummaryLine -ConfigPath $script:SummaryCfg -ExitCode 1) `
            -Because 'nothing to name means no line, not a broken one'
    }
    It 'returns an empty string when the status document is unparseable' {
        Set-Content -LiteralPath (Join-Path $script:SummaryDir 'status.json') -Value '{not json' -Encoding utf8
        Assert-Equal -Expected '' -Actual (Get-OuterCycleSummaryLine -ConfigPath $script:SummaryCfg -ExitCode 1) `
            -Because 'a half-written status document must not take the loop down'
    }
    It 'returns an empty string when the status document carries no cycle number' {
        Set-Content -LiteralPath (Join-Path $script:SummaryDir 'status.json') -Value '{"cycle":0}' -Encoding utf8
        Assert-Equal -Expected '' -Actual (Get-OuterCycleSummaryLine -ConfigPath $script:SummaryCfg -ExitCode 1) `
            -Because 'a one-shot run has no cycle to name'
    }
}

Describe 'Get-OuterStatusBaseUrl (never localhost)' {
    It 'honors an operator-published base URL and drops its trailing slash' {
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_STATUS_PUBLIC_URL'
        try {
            $env:YURUNA_STATUS_PUBLIC_URL = 'https://dash.example/yuruna/'
            Assert-Equal -Expected 'https://dash.example/yuruna' `
                -Actual (Get-OuterStatusBaseUrl -ConfigPath 'nonexistent.yml') `
                -Because 'a reverse proxy is not discoverable from this process'
        } finally {
            Restore-YurunaTestEnvironment -Saved $saved
        }
    }
    It 'yields no base URL when the host service is gated off' {
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_STATUS_PUBLIC_URL'
        $cfgOn = New-TempConfig "hostService:`n  enabled: true`n  port: 8080`n"
        $cfgOff = New-TempConfig "hostService:`n  enabled: false`n"
        try {
            Remove-Item Env:\YURUNA_STATUS_PUBLIC_URL -ErrorAction SilentlyContinue
            Assert-Equal -Expected '' -Actual (Get-OuterStatusBaseUrl -ConfigPath $cfgOff) `
                -Because 'hostService.enabled false means there is nothing to link to'
            $al = New-InnerRunnerArgumentList -ScriptPath $script:InnerScriptPath -Parameters ([ordered]@{ NoHostService = ([switch]$true) })
            Assert-Equal -Expected '' -Actual (Get-OuterStatusBaseUrl -ConfigPath $cfgOn -ArgList $al) `
                -Because 'a forwarded -NoHostService means no server was started'
        } finally {
            Restore-YurunaTestEnvironment -Saved $saved
            Remove-Item -LiteralPath $cfgOn, $cfgOff -Force -ErrorAction SilentlyContinue
        }
    }
    It 'discovers a routable address rather than loopback' {
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_STATUS_PUBLIC_URL'
        try {
            Remove-Item Env:\YURUNA_STATUS_PUBLIC_URL -ErrorAction SilentlyContinue
            $url = Get-OuterStatusBaseUrl -ConfigPath 'nonexistent.yml'
            # A host with no default route legitimately yields '' -- what must
            # never happen is a link that resolves to the reader's own machine.
            Assert-False ($url -match 'localhost|127\.0\.0\.1') 'a shared link must not point at the reader'
            if ($url) { Assert-True ($url -match '^http://\d+\.\d+\.\d+\.\d+:\d+$') "shape was '$url'" }
        } finally {
            Restore-YurunaTestEnvironment -Saved $saved
        }
    }
}

Describe 'Start-OuterRunner failure pause (automatic repair trigger is reachable)' {
    # The pause runs in the parent process; the per-cycle body runs in its own. Naming
    # one of the body's variables in the pause binds $null over a parameter default,
    # which throws inside the callee and leaves the gate below reading a null result --
    # the trigger then never fires and the only symptom is an error every poll tick.
    BeforeAll {
        $script:CfgAutoRem   = New-TempConfig "cycle:`n  automaticRepair:`n    enabled: true`n"
        $script:PauseTempDir = New-YurunaTestTempDir -Prefix 'ol-rt'
        Set-Content -LiteralPath (Join-Path $script:PauseTempDir 'last_failure.json') `
            -Value '{"failureClass":"wait_timeout"}' -Encoding utf8
        # Both are joined unguarded on the pause path: the restart-flag probe reads
        # the runtime dir, Get-OuterLastFailureClass reads the log dir. Sandboxed so
        # the suite never touches the operator's live runtime.
        $script:SavedRuntimeDir = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $script:SavedLogDir = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR'
        $env:YURUNA_RUNTIME_DIR = $script:PauseTempDir
        $env:YURUNA_LOG_DIR     = $script:PauseTempDir
    }
    AfterAll {
        Restore-YurunaTestEnvironment -Saved $script:SavedRuntimeDir
        Restore-YurunaTestEnvironment -Saved $script:SavedLogDir
        Remove-Item -LiteralPath $script:CfgAutoRem -Force -ErrorAction SilentlyContinue
        Remove-YurunaTestTempDir $script:PauseTempDir
    }

    It 'ends the pause early on a transient failure class when the config ENGAGES remediation' {
        Mock -ModuleName Test.OuterRunner Write-OuterLog                { }
        # The automatic host-repair calls read and write per-user private
        # state; this case is about the failure pause, so they stay off.
        Mock -ModuleName Test.OuterRunner Import-OuterRepairTriggerModule { $false }
        Mock -ModuleName Test.OuterRunner Get-OuterCommitSha            { 'sha0' }
        Mock -ModuleName Test.OuterRunner Get-OuterProjectUrl           { '' }
        Mock -ModuleName Test.OuterRunner Get-OuterConfigMtime          { $null }
        Mock -ModuleName Test.OuterRunner Test-OuterNewCommitsAvailable { $false }
        # First cycle fails, which drives the pause; the second ends the loop. The
        # marker rides on ShutdownState because that is the one hashtable shared by
        # reference between this test and the loop.
        Mock -ModuleName Test.OuterRunner Invoke-OuterCycleDispatch {
            if ($State.ShutdownState.ContainsKey('Paused')) {
                $State.ShutdownState['Requested'] = $true
                return [pscustomobject]@{ Outcome = 'completed'; ExitCode = 0 }
            }
            $State.ShutdownState['Paused'] = $true
            return [pscustomobject]@{ Outcome = 'completed'; ExitCode = 1 }
        }

        $spoken = @(Start-OuterRunner -State @{
            CycleScript               = ''
            RepoRoot                  = $here
            ConfigPath                = $script:CfgAutoRem
            InnerScript               = 'x'
            PwshExe                   = 'pwsh'
            ArgList                   = @()
            ForwardEnvSnapshot        = @{}
            ShutdownState             = @{ Requested = $false }
            NoGitPull                 = $true
            FailurePauseMaxSeconds    = 1
            FailureCommitPollSeconds  = 1
            OuterPullErrorSleepSeconds    = 1
            InnerSpawnErrorSleepSeconds   = 1
            StepTimeoutSecondsDefault = 1
            WatchdogPollSeconds       = 1
        } 3>$null) -join "`n"

        Assert-True ($spoken -match "automatic repair: transient 'wait_timeout'") `
            'the gate read a real result, so the transient class ended the pause early'
    }
}

Describe 'Typed configuration failures and network recovery holds' {
    BeforeAll {
        function Invoke-NetworkPauseFixture {
            param([object[]]$Failures, [int]$RecoverOnPoll = 0, [int]$BaseSeconds = 1, [switch]$JumpWallClock)
            $control = @{
                Requested = $false; Clock = [datetime]'2026-10-20T12:00:00Z'
                WallSkewSeconds = 0; JumpWall = [bool]$JumpWallClock
                Holds = [System.Collections.Generic.List[int]]::new()
                CycleIndex = 0; Slept = 0; Polls = 0; RecoverOnPoll = $RecoverOnPoll
                Failures = $Failures
            }
            $state = @{
                RepoRoot = $here; ConfigPath = 'unused'; InnerScript = 'unused'; PwshExe = 'pwsh'
                ArgList = @(); ForwardEnvSnapshot = @{}; ShutdownState = $control; NoGitPull = $true
                FailurePauseMaxSeconds = 10; FailureCommitPollSeconds = 1
                OuterPullErrorSleepSeconds = 1; InnerSpawnErrorSleepSeconds = 1
                StepTimeoutSecondsDefault = 1; WatchdogPollSeconds = 1
                OuterNetworkGateRetrySeconds = $BaseSeconds; OuterNetworkGateRetryMaxSeconds = 4
                OuterNetworkGateRecoveryPollSeconds = 1
            }
            $null = Start-OuterRunner -State $state 3>$null
            return $control
        }
    }
    BeforeEach {
        $script:NetworkPriorRuntime = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $env:YURUNA_RUNTIME_DIR = Join-Path $TestDrive 'network-pause'
        $null = New-Item -ItemType Directory -Force $env:YURUNA_RUNTIME_DIR
        Mock -ModuleName Test.OuterRunner Import-OuterRepairTriggerModule { $false }
        Mock -ModuleName Test.OuterRunner Wait-DiagnosticVMPreservation { '' }
        Mock -ModuleName Test.OuterRunner Publish-OuterRecoveryResult { $null }
        Mock -ModuleName Test.OuterRunner Get-OuterCycleSummaryLine { '' }
        Mock -ModuleName Test.OuterRunner Write-OuterLog {}
        Mock -ModuleName Test.OuterRunner Update-RunnerCrashGating { @{ Updated = $false } }
        Mock -ModuleName Test.OuterRunner Update-RunnerFaultStatus { $true }
        Mock -ModuleName Test.OuterRunner Test-OuterNoHostServiceForwarded { $true }
        Mock -ModuleName Test.OuterRunner Get-OuterCommitSha { 'unchanged' }
        Mock -ModuleName Test.OuterRunner Get-OuterProjectUrl { '' }
        Mock -ModuleName Test.OuterRunner Get-OuterConfigMtime { $null }
        Mock -ModuleName Test.OuterRunner Test-OuterNewCommitsAvailable { $false }
        # The wall clock can be moved apart from elapsed time; the pause must run
        # on the monotonic one.
        Mock -ModuleName Test.OuterRunner Get-Date { $State.ShutdownState.Clock.AddSeconds($State.ShutdownState.WallSkewSeconds) }
        Mock -ModuleName Test.OuterRunner Get-OuterMonotonicTime { $State.ShutdownState.Clock.Ticks / 1e7 }
        Mock -ModuleName Test.OuterRunner Test-OuterRepositoryAccess {
            $State.ShutdownState.Polls++
            return $State.ShutdownState.RecoverOnPoll -eq $State.ShutdownState.Polls
        }
        Mock -ModuleName Test.OuterRunner Start-Sleep {
            $State.ShutdownState.Clock = $State.ShutdownState.Clock.AddSeconds($Seconds)
            if ($State.ShutdownState.JumpWall) { $State.ShutdownState.WallSkewSeconds = 3600 }
            $State.ShutdownState.Slept += $Seconds
            if ($State.ShutdownState.Slept -gt 20) { $State.ShutdownState.Requested = $true }
        }
        Mock -ModuleName Test.OuterRunner Invoke-OuterCycleDispatch {
            $control = $State.ShutdownState
            if ($control.CycleIndex -gt 0) { $control.Holds.Add($control.Slept) }
            $control.Slept = 0
            if ($control.CycleIndex -eq $control.Failures.Count) {
                $control.Requested = $true
                return [pscustomobject]@{ Outcome = 'completed'; ExitCode = 0 }
            }
            $control.CycleIndex++
            return [pscustomobject]@{ Outcome = 'config-gate-failed'; ExitCode = 78 }
        }
        Mock -ModuleName Test.OuterRunner Get-RunnerAttemptFault {
            $rows = $State.ShutdownState.Failures[$State.ShutdownState.CycleIndex - 1]
            return @{
                FailureClass = 'config_gate_failed'; StalledPhase = ''; IsCrash = $false
                Evidence = @{ structuredResult = @{ failures = @($rows) } }
            }
        }
    }
    AfterEach { Restore-YurunaTestEnvironment -Saved $script:NetworkPriorRuntime }

    It 'classifies failures after importing only the outer module in a fresh process' {
        $modulePath = (Join-Path $PSScriptRoot 'Test.OuterRunner.psm1').Replace("'", "''")
        $command = @'
$ErrorActionPreference = 'Stop'
Import-Module '__MODULE__' -DisableNameChecking
[ordered]@{
    network = Test-RunnerConfigGateNetworkOnly -Gate @{ failures = @(@{ class = 'network_timeout' }) }
    authentication = Test-RunnerConfigGateNetworkOnly -Gate @{ failures = @(@{ class = 'project_access_denied' }) }
} | ConvertTo-Json -Compress
'@.Replace('__MODULE__', $modulePath)
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
        $output = @(& (Get-PwshExePath) -NoProfile -NonInteractive -EncodedCommand $encoded 2>&1)
        $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
        $record = ($output -join "`n") | ConvertFrom-Json
        $record.network | Should -BeTrue
        $record.authentication | Should -BeFalse
    }

    It 'requires nonempty failure data and every explicit class to be network transient' {
        Test-RunnerConfigGateNetworkOnly -Gate @{ failures = @(@{ class = 'network_timeout' }, @{ class = 'host_network_degraded' }) } | Should -BeTrue
        foreach ($gate in @(
            $null, @{ failures = @() }, @{ failures = @(@{ message = 'network timed out' }) },
            @{ failures = @(@{ class = 'network_timeout' }, @{ class = 'project_access_denied' }) },
            @{ failures = @(@{ class = 'network_timeout' }, @{ message = 'missing class' }) }
        )) { Test-RunnerConfigGateNetworkOnly -Gate $gate | Should -BeFalse }
    }

    It 'doubles network-only holds to the cap without requiring a new commit' {
        $rows = @(@{ class = 'network_timeout' })
        $control = Invoke-NetworkPauseFixture -Failures @($rows, $rows, $rows, $rows)
        @($control.Holds) | Should -Be @(1, 2, 4, 4)
    }

    It 'keeps the pause without a progress bar when the runner cannot use the terminal' {
        Mock -ModuleName Test.OuterRunner Write-Progress { }
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_NONINTERACTIVE'
        try {
            $env:YURUNA_NONINTERACTIVE = '1'
            $control = Invoke-NetworkPauseFixture -Failures @(, @(@{ class = 'network_timeout' }))
            @($control.Holds) | Should -Be @(1)
            Should -Invoke -ModuleName Test.OuterRunner Write-Progress -Times 0 -Exactly -Scope It
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
    }

    It 'preserves the ordinary hold for mixed and legacy failures' {
        $control = Invoke-NetworkPauseFixture -Failures @(
            @(@{ class = 'network_timeout' }, @{ class = 'bootstrap_sync' }),
            @(@{ message = 'connection timed out' })
        )
        @($control.Holds) | Should -Be @(10, 10)
    }

    # A daylight-saving change moves the local clock an hour in the middle of a
    # pause; a pause timed on it ended at once (spring) or ran an hour long (fall).
    It 'holds the whole pause when the wall clock jumps an hour' {
        $control = Invoke-NetworkPauseFixture -Failures @(, @(@{ message = 'connection timed out' })) -JumpWallClock
        @($control.Holds) | Should -Be @(10)
    }

    It 'ends the hold on unchanged-source recovery and resets the next backoff' {
        $rows = @(@{ class = 'network_timeout' })
        $control = Invoke-NetworkPauseFixture -Failures @($rows, $rows) -RecoverOnPoll 1 -BaseSeconds 2
        @($control.Holds) | Should -Be @(1, 2)
        Should -Invoke -ModuleName Test.OuterRunner Test-OuterNewCommitsAvailable -Times 0 -Exactly
    }

    It 'clears a prior preamble stall after a passing cycle' {
        $streakPath = Join-Path $env:YURUNA_RUNTIME_DIR 'runner.preambleStall.json'
        [IO.File]::WriteAllText($streakPath, '{"phase":"host-detect","streak":3}')
        $null = Invoke-NetworkPauseFixture -Failures @()
        Test-Path -LiteralPath $streakPath | Should -BeFalse
        $next = Get-RunnerPreambleStallStreak -RuntimeDir $env:YURUNA_RUNTIME_DIR -StalledPhase 'host-detect' -Confirm:$false
        $next.Streak | Should -Be 1
    }
}

Describe 'Bounded repository recovery without a new commit' {
    BeforeEach {
        Mock -ModuleName Test.OuterRunner Get-GitSourceConfiguration { @{context=@{mode='prefer';url='http://192.168.50.1'};projectUrl='file:///operator/project'} }
        Mock -ModuleName Test.OuterRunner Read-InstalledGitSource { @{} }
        Mock -ModuleName Test.OuterRunner Get-GitRepositoryUpdateTarget { @{Success=$true;Skipped=$false;Revision=('a'*40)} }
        Mock -ModuleName Test.OuterRunner Resolve-GitSourceSelection { @{success=$true;selectedSha=('a'*40)} }
    }
    It 'accepts unchanged refs using the configured upstream and project URL without fetching' {
        Test-OuterRepositoryAccess -RepoRoot $TestDrive -ConfigPath 'unused' -DeadlineUtc ([datetime]::UtcNow.AddSeconds(20)) | Should -BeTrue
        Should -Invoke -ModuleName Test.OuterRunner Get-GitRepositoryUpdateTarget -Times 1 -Exactly -ParameterFilter {
            $NoFetch -and $Operation -eq 'Poll' -and $SourceContext.mode -eq 'prefer' -and $DeadlineUtc -gt [datetime]::UtcNow
        }
        Should -Invoke -ModuleName Test.OuterRunner Resolve-GitSourceSelection -Times 1 -Exactly -ParameterFilter {
            $RepositoryUrl -eq 'file:///operator/project' -and $Operation -eq 'Poll'
        }
    }
    It 'does not report recovery when any required repository remains inaccessible' {
        Mock -ModuleName Test.OuterRunner Resolve-GitSourceSelection { @{success=$false;failureClass='network_timeout'} }
        Test-OuterRepositoryAccess -RepoRoot $TestDrive -ConfigPath 'unused' -DeadlineUtc ([datetime]::UtcNow.AddSeconds(20)) | Should -BeFalse
    }
    It 'does not begin a command after the shared deadline' {
        Test-OuterRepositoryAccess -RepoRoot $TestDrive -ConfigPath 'unused' -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-1)) | Should -BeFalse
        Should -Invoke -ModuleName Test.OuterRunner Get-GitRepositoryUpdateTarget -Times 0 -Exactly
        Should -Invoke -ModuleName Test.OuterRunner Resolve-GitSourceSelection -Times 0 -Exactly
    }
    It 'keeps the hold when a repository probe throws' {
        Mock -ModuleName Test.OuterRunner Resolve-GitSourceSelection { throw 'source unavailable' }
        Test-OuterRepositoryAccess -RepoRoot $TestDrive -ConfigPath 'unused' -DeadlineUtc ([datetime]::UtcNow.AddSeconds(20)) | Should -BeFalse
    }
}

Describe 'Get-OuterStepTimeoutSeconds (pool override WINS over config > default)' {
    BeforeAll {
        $script:CfgTimeout     = New-TempConfig "cycle:`n  stepTimeoutSeconds: 20`n"
        $script:CfgTimeoutBare = New-TempConfig "cycle: {}`n"
    }
    AfterAll { Remove-Item -LiteralPath $script:CfgTimeout, $script:CfgTimeoutBare -Force -ErrorAction SilentlyContinue }

    It 'reads the config value when there is no override' {
        Assert-Equal -Expected 20 -Actual (Get-OuterStepTimeoutSeconds -ConfigPath $script:CfgTimeout -DefaultSeconds 90) -Because 'config value'
    }
    It 'falls back to the default when the config omits the key' {
        Assert-Equal -Expected 90 -Actual (Get-OuterStepTimeoutSeconds -ConfigPath $script:CfgTimeoutBare -DefaultSeconds 90) -Because 'default'
    }
    It 'keeps the pool timeout separate from the local cycle settings' {
        $path = New-TempConfig "cycle:`n  stepTimeoutSeconds: 47`n"
        try {
            $pool = @{ config = @{ cycle = @{ stepTimeoutSeconds = 31 } } }
            $override = Get-OuterPoolCycleOverride -Pool $pool
            Assert-Equal -Expected 31 -Actual (Get-OuterStepTimeoutSeconds -ConfigPath $path -DefaultSeconds 90 -PoolCycleOverride $override)
            Assert-Equal -Expected 47 -Actual (Get-OuterStepTimeoutSeconds -ConfigPath $path -DefaultSeconds 90)
        } finally {
            Remove-Item -LiteralPath $path -Force
        }
    }
    It 'lets a pool override win over both config and default' {
        Assert-Equal -Expected 7 -Actual (Get-OuterStepTimeoutSeconds -ConfigPath $script:CfgTimeout -DefaultSeconds 90 -PoolCycleOverride @{ stepTimeoutSeconds = 7 }) -Because 'override wins'
    }
    It 'ignores a non-positive override (keeps the config value)' {
        Assert-Equal -Expected 20 -Actual (Get-OuterStepTimeoutSeconds -ConfigPath $script:CfgTimeout -DefaultSeconds 90 -PoolCycleOverride @{ stepTimeoutSeconds = 0 }) -Because 'zero override ignored'
    }
}

Describe 'Terminal input on Linux and macOS' -Tag 'Host:linux,macos' -Skip:$IsWindows {
    It 'lets only the outer runner read Ctrl+C while the worker writes progress' {
        $worker = Join-Path $TestDrive 'cycle worker.ps1'
        Set-Content -LiteralPath $worker -Value @'
param($Cycle, $CycleGeneration)
[Console]::WriteLine("inputRedirected=$([Console]::IsInputRedirected)")
Write-Progress -Activity 'Sequence' -Status 'waitForSeconds' -PercentComplete 50
[Console]::WriteLine('worker-ready')
$request = Join-Path $PSScriptRoot 'runner.cycle-shutdown'
$timer = [Diagnostics.Stopwatch]::StartNew()
while ($timer.Elapsed.TotalSeconds -lt 15) {
    if ([IO.File]::Exists($request) -and [IO.File]::ReadAllText($request) -ceq $CycleGeneration) {
        [Console]::WriteLine("cleanup=$Cycle")
        exit 0
    }
    Start-Sleep -Milliseconds 50
}
exit 1
'@
        $caller = Join-Path $TestDrive 'outer.ps1'
        Set-Content -LiteralPath $caller -Value @'
param($Module, $Worker)
$ErrorActionPreference = 'Stop'
$env:YURUNA_RUNTIME_DIR = $PSScriptRoot
Import-Module $Module -DisableNameChecking
$before = [Console]::TreatControlCAsInput
$state = @{ CycleScript = $Worker; PwshExe = [Environment]::ProcessPath
    CycleGeneration = ('a' * 32) + ':7'; ShutdownState = @{ Requested = $false } }
$result = Invoke-OuterCycleDispatch -State $state -Cycle 7
[Console]::WriteLine("outcome=$($result.Outcome),restored=$($before -eq [Console]::TreatControlCAsInput)")
'@
        # The terminal gives no response to a cursor query.
        $terminal = @'
import os, pty, select, signal, sys, time
pid, fd = pty.fork()
if not pid:
    os.environ["TERM"] = "xterm-256color"
    os.execv(sys.argv[1], sys.argv[1:])
data, sent = b"", False
deadline = time.monotonic() + 40
try:
    while time.monotonic() < deadline:
        if not select.select([fd], [], [], .2)[0]:
            continue
        try:
            part = os.read(fd, 8192)
        except OSError:
            break
        if not part:
            break
        data += part
        if b"\x1b[6n" in data:
            raise RuntimeError("cursor query")
        if not sent and b"worker-ready" in data:
            os.write(fd, b"\x03")
            sent = True
    else:
        raise TimeoutError("Ctrl+C")
finally:
    os.close(fd)
    print(repr(data))
    if not os.waitpid(pid, os.WNOHANG)[0]:
        os.killpg(pid, signal.SIGKILL)
        os.waitpid(pid, 0)
'@
        $output = (& python3 -c $terminal ([Environment]::ProcessPath) -NoProfile -File $caller (Join-Path $here 'Test.OuterRunner.psm1') $worker 2>&1) -join "`n"
        $LASTEXITCODE | Should -Be 0 -Because $output
        $output | Should -Match 'inputRedirected=True'
        $output | Should -Match 'cleanup=7'
        $output | Should -Match 'outcome=shutdown,restored=True'
        Test-Path (Join-Path $TestDrive 'runner.cycle-shutdown') | Should -BeFalse
    }
}

Describe 'Runner gate at the cycle dispatch (mocked spawn)' {
    BeforeAll {
        Import-Module (Join-Path $here '../../automation/Yuruna.Common.psm1') -Force -Global -DisableNameChecking
        Import-Module (Join-Path $here 'Test.StateFile.psm1') -Force -Global -DisableNameChecking
    }
    BeforeEach {
        $script:DispatchDir = New-YurunaTestTempDir -Prefix 'ol-dispatch'
        $script:SavedRuntime = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $env:YURUNA_RUNTIME_DIR = $script:DispatchDir
        $script:CycleScriptPath = Join-Path $script:DispatchDir 'cycle.ps1'
        Set-Content -LiteralPath $script:CycleScriptPath -Value '# fixture' -Encoding utf8
        $script:Seen = @{}
        Mock -ModuleName Test.OuterRunner Start-Process {
            $script:Seen.Args = [string[]]$ArgumentList
            $script:Seen.Token = $env:YURUNA_HANDOFF_TOKEN
            $script:Seen.Preflight = $env:YURUNA_HANDOFF_PREFLIGHT
            $script:Seen.Barrier = $env:YURUNA_HANDOFF_BARRIER
            [pscustomobject]@{ Id = $PID; HasExited = $true; ExitCode = 0 }
        }
        Mock -ModuleName Test.OuterRunner Write-OuterLog { }
    }
    AfterEach {
        Restore-YurunaTestEnvironment -Saved $script:SavedRuntime
        Remove-YurunaTestTempDir $script:DispatchDir
    }

    It 'gives the worker time for VM removal (timeout = <Timeout>, interrupt = <Interrupt>)' -ForEach @(
        @{ Timeout = $false; Interrupt = '' }
        @{ Timeout = $true; Interrupt = '' }
        @{ Timeout = $false; Interrupt = 'after-event' }
        @{ Timeout = $false; Interrupt = 'before-event' }
    ) {
        $script:Worker = [pscustomobject]@{
            Id = 424242
            HasExited = $false
            Timeout = $Timeout
            Interrupt = $Interrupt
            ShutdownState = @{ Requested = -not $Interrupt }
            Request = ''
            Waits = [Collections.Generic.List[int]]::new()
        }
        $script:Worker | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value {
            param([int]$Milliseconds)
            if ($this.Interrupt -and $Milliseconds -eq 1000) {
                $this.ShutdownState.Requested = $this.Interrupt -eq 'after-event'
                throw 'Interrupted'
            }
            $this.Waits.Add($Milliseconds)
            if ($this.Waits.Count -eq 1) {
                $path = Join-Path $env:YURUNA_RUNTIME_DIR 'runner.cycle-shutdown'
                if ([IO.File]::Exists($path)) { $this.Request = [IO.File]::ReadAllText($path) }
                $this.HasExited = -not $this.Timeout
            }
            return $this.HasExited
        }
        Mock -ModuleName Test.OuterRunner Start-Process { $script:Worker }
        Mock -ModuleName Test.OuterRunner Stop-YurunaProcessTree { $script:Worker.HasExited = $true }
        $state = @{ CycleScript = $script:CycleScriptPath; PwshExe = 'pwsh'; ShutdownState = $script:Worker.ShutdownState
            CycleGeneration = ('a' * 32) + ':7' }
        if ($Interrupt) {
            { Invoke-OuterCycleDispatch -State $state -Cycle 7 } | Should -Throw '*Interrupted*'
        } else {
            $r = Invoke-OuterCycleDispatch -State $state -Cycle 7
            $r.Outcome | Should -Be 'shutdown'
        }
        $script:Worker.Request | Should -BeExactly $state.CycleGeneration
        $script:Worker.Waits[0] | Should -Be 300000
        Should -Invoke -ModuleName Test.OuterRunner Stop-YurunaProcessTree -Times ([int]$Timeout) -Exactly -ParameterFilter { $ProcessID -eq 424242 }
        Test-Path -LiteralPath (Join-Path $script:DispatchDir 'runner.cycle-shutdown') | Should -BeFalse
    }

    It 'spawns the preflight chain with its token in the child environment only, and clears it afterwards' {
        Mock -ModuleName Test.OuterRunner Test-YurunaRunnerHandoffToken { [pscustomobject]@{ Valid = $true; RequestID = 'r-1'; Purpose = 'new-outer'; Generation = 'g' } }
        $state = @{ CycleScript = $script:CycleScriptPath; PwshExe = 'pwsh'; ShutdownState = @{ Requested = $false }
            RunnerHandoff = @{ TokenId = ('a' * 32); RequestID = 'r-1'; Purpose = 'new-outer' } }
        $r = Invoke-OuterCycleDispatch -State $state -Cycle 4
        Assert-Equal -Expected 'preflight' -Actual $r.GateMode
        Assert-Equal -Expected ('a' * 32) -Actual $script:Seen.Token
        Assert-Equal -Expected '1' -Actual $script:Seen.Preflight
        Assert-True ([string]::IsNullOrEmpty($script:Seen.Barrier)) 'no barrier on the preflight'
        Assert-True ([string]::IsNullOrEmpty($env:YURUNA_HANDOFF_TOKEN)) 'the token does not outlive the spawn'
        Assert-True ([string]::IsNullOrEmpty($env:YURUNA_HANDOFF_PREFLIGHT)) 'the preflight flag does not outlive the spawn'
        Assert-False (Test-Path -LiteralPath (Join-Path $script:DispatchDir 'runner.cycle.json')) 'the cycle record goes when the cycle exits'
        Assert-Equal -Expected $PID -Actual $r.Cycle.Pid -Because 'the spawned cycle identity is returned for the resident-outer check'
        Assert-Equal -Expected ('a' * 32) -Actual $r.Handoff.TokenId
        Assert-Equal -Expected 'new-outer' -Actual $r.Handoff.Purpose
    }
    It 'returns the purpose the gate validated, not the one the handoff record carries' {
        Mock -ModuleName Test.OuterRunner Test-YurunaRunnerHandoffToken { [pscustomobject]@{ Valid = $true; RequestID = 'r-6'; Purpose = 'resident-outer'; Generation = 'g' } }
        $state = @{ CycleScript = $script:CycleScriptPath; PwshExe = 'pwsh'; ShutdownState = @{ Requested = $false }
            RunnerHandoff = @{ tokenId = ('e' * 32) } }
        $r = Invoke-OuterCycleDispatch -State $state -Cycle 5
        Assert-Equal -Expected 'preflight' -Actual $r.GateMode
        Assert-Equal -Expected 'resident-outer' -Actual $r.Handoff.Purpose -Because 'a handoff record without a purpose still dispatches as the gate recorded it'
        Assert-Equal -Expected 'r-6' -Actual $r.Handoff.RequestID
    }
    It 'holds without spawning while the gate is closed, with or without a stale handoff' {
        Mock -ModuleName Test.OuterRunner Test-YurunaRunnerHandoffToken { [pscustomobject]@{ Valid = $false; Reason = 'not-handoff' } }
        Mock -ModuleName Test.OuterRunner Get-YurunaRunnerGateState { [pscustomobject]@{ State = 'closed'; SpawnAllowed = $false; RequestID = 'r-2'; Orphaned = $false; Reason = 'closed' } }
        foreach ($handoff in @($null, @{ TokenId = ('b' * 32); RequestID = 'r-2'; Purpose = 'new-outer' })) {
            $state = @{ CycleScript = $script:CycleScriptPath; PwshExe = 'pwsh'; ShutdownState = @{ Requested = $false }; RunnerHandoff = $handoff }
            $r = Invoke-OuterCycleDispatch -State $state -Cycle 1
            Assert-Equal -Expected 'gate-held' -Actual $r.Outcome
            Assert-Equal -Expected 'closed' -Actual $r.Gate.State
            Assert-Null $r.Handoff
        }
        Should -Invoke -CommandName Start-Process -ModuleName Test.OuterRunner -Times 0 -Exactly -Scope It
    }
    It 'turns a stale handoff into the barrier once the gate is open, and forwards the cycle generation' {
        Mock -ModuleName Test.OuterRunner Test-YurunaRunnerHandoffToken { [pscustomobject]@{ Valid = $false; Reason = 'not-handoff' } }
        Mock -ModuleName Test.OuterRunner Get-YurunaRunnerGateState { [pscustomobject]@{ State = 'open'; SpawnAllowed = $true; RequestID = 'r-3' } }
        $generation = ('c' * 32) + ':9'
        $state = @{ CycleScript = $script:CycleScriptPath; PwshExe = 'pwsh'; ShutdownState = @{ Requested = $false }
            RunnerHandoff = @{ TokenId = ('c' * 32); RequestID = 'r-3'; Purpose = 'new-outer' }; CycleGeneration = $generation }
        $r = Invoke-OuterCycleDispatch -State $state -Cycle 9
        Assert-Equal -Expected 'barrier' -Actual $r.GateMode
        Assert-Equal -Expected 'r-3' -Actual $script:Seen.Barrier
        Assert-Null $state.RunnerHandoff
        Assert-Equal -Expected 'r-3' -Actual $state.HandoffBarrierRequestId
        $i = [array]::IndexOf($script:Seen.Args, '-CycleGeneration')
        Assert-True ($i -ge 0 -and $script:Seen.Args[$i + 1] -eq $generation) 'the generation reaches the cycle process argv'
        Assert-Equal -Expected $generation -Actual $r.CycleGeneration
    }
}

Describe 'Invoke-RunnerOuterCycle at its runner-gate sites (in-process, stand-in inner)' {
    BeforeAll {
        Import-Module (Join-Path $here '../../automation/Yuruna.Common.psm1') -Force -Global -DisableNameChecking
        Import-Module (Join-Path $here 'Test.StateFile.psm1') -Force -Global -DisableNameChecking
        Import-Module (Join-Path $here 'Test.RunnerWatchdog.psm1') -Force -Global -DisableNameChecking
        function New-CycleFixture {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test fixture: throwaway runtime and log directories with sentinel files.')]
            param([string]$InnerScript)
            $root = New-YurunaTestTempDir -Prefix 'ol-site'
            $runtime = Join-Path $root 'runtime'; $log = Join-Path $root 'log'
            New-Item -ItemType Directory -Path $runtime, $log -Force | Out-Null
            foreach ($name in @('inner.pid', 'inner.start', 'break-active.json')) { Set-Content -LiteralPath (Join-Path $runtime $name) -Value 'x' -Encoding utf8 }
            Set-Content -LiteralPath (Join-Path $log 'last_failure.json') -Value '{}' -Encoding utf8
            $envFile = Join-Path $root 'inner-env.json'
            $inner = $InnerScript.Replace('ENVFILE', $envFile.Replace("'", "''")).Replace('RUNTIME', $runtime.Replace("'", "''"))
            $state = @{
                RepoRoot = $root; ConfigPath = (Join-Path $root 'missing.yml'); InnerScript = 'x'; PwshExe = [Environment]::ProcessPath
                ArgList = @('-NoProfile', '-NonInteractive', '-Command', $inner); ForwardEnvSnapshot = @{}; ShutdownState = @{ Requested = $false }
                NoGitPull = $false; FailurePauseMaxSeconds = 1; FailureCommitPollSeconds = 1; OuterPullErrorSleepSeconds = 1
                InnerSpawnErrorSleepSeconds = 1; StepTimeoutSecondsDefault = 60; WatchdogPollSeconds = 30
            }
            return @{ Root = $root; Runtime = $runtime; Log = $log; EnvFile = $envFile; State = $state }
        }
        $script:EnvInner = "[ordered]@{ preflight = `$env:YURUNA_HANDOFF_PREFLIGHT; token = `$env:YURUNA_HANDOFF_TOKEN; generation = `$env:YURUNA_CYCLE_GENERATION; barrier = `$env:YURUNA_HANDOFF_BARRIER } | ConvertTo-Json | Set-Content -LiteralPath 'ENVFILE'; exit 0"
    }
    BeforeEach {
        $script:SavedRuntime = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR', 'YURUNA_LOG_DIR'
        Mock -ModuleName Test.OuterRunner Start-Watchdog { [pscustomobject]@{ State = 'Running' } }
        Mock -ModuleName Test.OuterRunner Stop-Watchdog { }
        Mock -ModuleName Test.OuterRunner Invoke-OuterGitPull { $true }
        Mock -ModuleName Test.OuterRunner Get-InstalledGitSourceSelection { @{success=$true;selectedSha=('a'*40);verification='not-applicable'} }
        Mock -ModuleName Test.OuterRunner Write-GitSourceHandoff { $true }
        Mock -ModuleName Test.OuterRunner Write-OuterLog { }
    }
    AfterEach {
        Restore-YurunaTestEnvironment -Saved $script:SavedRuntime
    }

    It 'runs a preflight cycle: no pull, failure record and break marker kept, inner records wiped, token and generation handed to the inner' {
        $f = New-CycleFixture -InnerScript $script:EnvInner
        try {
            $env:YURUNA_RUNTIME_DIR = $f.Runtime; $env:YURUNA_LOG_DIR = $f.Log
            Mock -ModuleName Test.OuterRunner Get-YurunaRunnerGateState { [pscustomobject]@{ State = 'handoff'; SpawnAllowed = $false; PreflightAllowed = $true; RequestID = 'r' } }
            $f.State.HandoffPreflightTokenId = ('d' * 32); $f.State.HandoffPreflightRequested = $true
            $f.State.CycleGeneration = ('e' * 32) + ':2'
            $r = Invoke-RunnerOuterCycle -State $f.State -Cycle 2 | Select-Object -Last 1
            Assert-Equal -Expected 'handoff-preflight' -Actual $r.Outcome
            Assert-Equal -Expected 0 -Actual $r.ExitCode
            Should -Invoke -CommandName Invoke-OuterGitPull -ModuleName Test.OuterRunner -Times 0 -Exactly -Scope It
            Assert-True (Test-Path -LiteralPath (Join-Path $f.Log 'last_failure.json')) 'the last failure record is kept'
            Assert-True (Test-Path -LiteralPath (Join-Path $f.Runtime 'break-active.json')) 'the break marker is kept'
            # The cycle worker records the inner it starts, so the files hold the
            # stand-in's identity now; the stale 'x' records must not survive.
            foreach ($name in 'inner.pid', 'inner.start') {
                $record = Join-Path $f.Runtime $name
                $kept = if (Test-Path -LiteralPath $record) { (Get-Content -LiteralPath $record -Raw).Trim() } else { '' }
                Assert-True ($kept -ne 'x') "$name wiped"
            }
            $seen = Get-Content -LiteralPath $f.EnvFile -Raw | ConvertFrom-Json
            Assert-Equal -Expected '1' -Actual $seen.preflight
            Assert-Equal -Expected ('d' * 32) -Actual $seen.token
            Assert-Equal -Expected (('e' * 32) + ':2') -Actual $seen.generation
            Assert-True ([string]::IsNullOrEmpty($env:YURUNA_CYCLE_GENERATION)) 'cleared after the spawn'
        } finally { Remove-YurunaTestTempDir $f.Root }
    }
    It 'does not start an inner runner if the operator stops the worker before startup' {
        $f = New-CycleFixture -InnerScript $script:EnvInner
        try {
            $env:YURUNA_RUNTIME_DIR = $f.Runtime; $env:YURUNA_LOG_DIR = $f.Log
            $f.State.NoGitPull = $true
            $f.State.CycleGeneration = ('b' * 32) + ':3'
            [IO.File]::WriteAllText((Join-Path $f.Runtime 'runner.cycle-shutdown'), $f.State.CycleGeneration)
            $r = Invoke-RunnerOuterCycle -State $f.State -Cycle 3 | Select-Object -Last 1
            $r.Outcome | Should -Be 'shutdown'
            Test-Path -LiteralPath $f.EnvFile | Should -BeFalse
        } finally { Remove-YurunaTestTempDir $f.Root }
    }
    It 'holds a cycle before the pull and changes nothing while the gate is closed' {
        $f = New-CycleFixture -InnerScript $script:EnvInner
        try {
            $env:YURUNA_RUNTIME_DIR = $f.Runtime; $env:YURUNA_LOG_DIR = $f.Log
            Mock -ModuleName Test.OuterRunner Get-YurunaRunnerGateState { [pscustomobject]@{ State = 'closed'; SpawnAllowed = $false; PreflightAllowed = $false } }
            $r = Invoke-RunnerOuterCycle -State $f.State -Cycle 3 | Select-Object -Last 1
            Assert-Equal -Expected 'gate-held' -Actual $r.Outcome
            Should -Invoke -CommandName Invoke-OuterGitPull -ModuleName Test.OuterRunner -Times 0 -Exactly -Scope It
            foreach ($name in @('inner.pid', 'inner.start', 'break-active.json')) {
                Assert-True (Test-Path -LiteralPath (Join-Path $f.Runtime $name)) "$name untouched"
            }
            Assert-True (Test-Path -LiteralPath (Join-Path $f.Log 'last_failure.json')) 'the failure record is untouched'
            Assert-False (Test-Path -LiteralPath $f.EnvFile) 'no inner ran'
        } finally { Remove-YurunaTestTempDir $f.Root }
    }
    It 'reports gate-held when its own inner was held at an inner site, and carries the barrier to the inner' {
        $gatedInner = "`$parent = (Get-Process -ID `$PID).Parent.Id; [ordered]@{ schemaVersion = 1; site = 'git-pull'; innerParentPid = `$parent; observedUtc = [DateTime]::UtcNow.ToString('o') } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path 'RUNTIME' 'runner.gate-held.json'); " + $script:EnvInner
        $f = New-CycleFixture -InnerScript $gatedInner
        try {
            $env:YURUNA_RUNTIME_DIR = $f.Runtime; $env:YURUNA_LOG_DIR = $f.Log
            Mock -ModuleName Test.OuterRunner Get-YurunaRunnerGateState { [pscustomobject]@{ State = 'open'; SpawnAllowed = $true; PreflightAllowed = $false } }
            $f.State.NoGitPull = $true
            $f.State.HandoffBarrierRequestId = 'r-9'
            $r = Invoke-RunnerOuterCycle -State $f.State -Cycle 5 | Select-Object -Last 1
            Assert-Equal -Expected 'gate-held' -Actual $r.Outcome
            Assert-False (Test-Path -LiteralPath (Join-Path $f.Runtime 'runner.gate-held.json')) 'the sidecar is consumed'
            Assert-Equal -Expected 'r-9' -Actual (Get-Content -LiteralPath $f.EnvFile -Raw | ConvertFrom-Json).barrier
            Assert-False (Test-Path -LiteralPath (Join-Path $f.Runtime 'break-active.json')) 'an ordinary cycle still clears a stale break marker'
        } finally { Remove-YurunaTestTempDir $f.Root }
    }
    It 'returns a gate refusal before running cycle-end hooks or reusing old results' {
        $gateInner = "[ordered]@{ attemptGeneration = `$env:YURUNA_CYCLE_GENERATION; startedAtUtc = [DateTime]::UtcNow.ToString('o'); passed = `$false; exitCode = 1; frameworkCommitSha = 'new-sha' } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path 'RUNTIME' 'runner.configGate.json'); Set-Content -LiteralPath (Join-Path 'RUNTIME' 'runner.phase') -Value 'config-gate'; exit 1"
        $f = New-CycleFixture -InnerScript $gateInner
        try {
            $env:YURUNA_RUNTIME_DIR = $f.Runtime; $env:YURUNA_LOG_DIR = $f.Log
            $f.State.NoGitPull = $true; $f.State.CycleGeneration = ('e' * 32) + ':2'
            Mock -ModuleName Test.OuterRunner Get-YurunaRunnerGateState { [pscustomobject]@{ State = 'open'; SpawnAllowed = $true; PreflightAllowed = $false } }
            Mock -ModuleName Test.OuterRunner Get-OuterPoolStorageMoveMode { throw 'cycle-end hooks must not run' }
            $r = Invoke-RunnerOuterCycle -State $f.State -Cycle 2 | Select-Object -Last 1
            $r.Outcome | Should -Be 'config-gate-failed'
            $r.ExitCode | Should -Be 1
            Should -Invoke -CommandName Get-OuterPoolStorageMoveMode -ModuleName Test.OuterRunner -Times 0 -Exactly -Scope It
            (Get-RunnerAttemptFault -RuntimeDir $f.Runtime -AttemptGeneration $f.State.CycleGeneration).IsCrash | Should -BeFalse
        } finally { Remove-YurunaTestTempDir $f.Root }
    }

}

Describe 'Start-OuterRunner runner-gate outcomes and automatic-repair call sites (mocked dispatch)' {
    BeforeAll {
        function New-LoopState {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test fixture: builds an in-memory State hashtable; no system state.')]
            param([hashtable]$Extra = @{})
            $state = @{
                CycleScript = ''; RepoRoot = $here; ConfigPath = (Join-Path $here 'missing.yml'); InnerScript = 'x'; PwshExe = 'pwsh'
                ArgList = @(); ForwardEnvSnapshot = @{}; ShutdownState = @{ Requested = $false }; NoGitPull = $true
                FailurePauseMaxSeconds = 1; FailureCommitPollSeconds = 1; OuterPullErrorSleepSeconds = 1; InnerSpawnErrorSleepSeconds = 1
                StepTimeoutSecondsDefault = 1; WatchdogPollSeconds = 1
            }
            foreach ($key in $Extra.Keys) { $state[$key] = $Extra[$key] }
            return $state
        }
    }
    BeforeEach {
        $script:LoopDir = New-YurunaTestTempDir -Prefix 'ol-loop'
        $script:SavedRuntime = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR', 'YURUNA_LOG_DIR'
        $env:YURUNA_RUNTIME_DIR = $script:LoopDir; $env:YURUNA_LOG_DIR = $script:LoopDir
        $script:Logged = [System.Collections.Generic.List[string]]::new()
        $script:Dispatches = [System.Collections.Generic.List[hashtable]]::new()
        $script:Outcomes = [System.Collections.Generic.Queue[object]]::new()
        Mock -ModuleName Test.OuterRunner Format-YurunaOperatorMessage { "KEY:$Key" }
        Mock -ModuleName Test.OuterRunner Write-OuterLog { $script:Logged.Add($Message) }
        Mock -ModuleName Test.OuterRunner Wait-OuterInterruptible { $false }
        Mock -ModuleName Test.OuterRunner Import-OuterRepairTriggerModule { $false }
        Mock -ModuleName Test.OuterRunner Get-OuterCommitSha { 'sha' }
        Mock -ModuleName Test.OuterRunner Update-RunnerCrashGating { [pscustomobject]@{ Updated = $false } }
        Mock -ModuleName Test.OuterRunner Update-RunnerFaultStatus { $true }
        Mock -ModuleName Test.OuterRunner Invoke-OuterCycleDispatch {
            $script:Dispatches.Add(@{ Generation = $State['CycleGeneration']; Barrier = $State['HandoffBarrierRequestId']; Handoff = $State['RunnerHandoff'] })
            $next = $script:Outcomes.Dequeue()
            if ($script:Outcomes.Count -eq 0) { $State.ShutdownState['Requested'] = $true }
            return $next
        }
        $global:__loopStates = [System.Collections.Generic.List[string]]::new()
        function global:Set-RunnerState { [CmdletBinding(SupportsShouldProcess)] param($To, $Reason) if ($PSCmdlet.ShouldProcess("$To ($Reason)")) { $global:__loopStates.Add($To) } }
    }
    AfterEach {
        Restore-YurunaTestEnvironment -Saved $script:SavedRuntime
        Remove-YurunaTestTempDir $script:LoopDir
        Remove-Item function:Set-RunnerState, function:global:Update-HostRepairAutoEvidence, function:global:Invoke-HostRepairAutoDecision, `
            function:global:Stop-HostRepairAutoQueuedRequest, function:global:Set-HostRepairCallerAck, function:global:Resolve-HostServiceStart -ErrorAction SilentlyContinue
        Remove-Variable __loopStates, __trigger -Scope Global -ErrorAction SilentlyContinue
    }

    It 'does not count a pre-spawn storage refusal as an inner crash' {
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'storage-full'; ExitCode = 1 })
        $null = Start-OuterRunner -State (New-LoopState) 3>$null 6>$null
        Should -Invoke -CommandName Update-RunnerCrashGating -ModuleName Test.OuterRunner -Times 0 -Exactly -Scope It
    }
    It 'keeps the VM for a check after a stop by the outer runner (<_>)' -ForEach @('resident-watchdog', 'cycle-ceiling') {
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'outcome-unrecorded'; ExitCode = 143; OutcomeReason = $_ })
        $state = New-LoopState @{ ConfigPath = New-TempConfig "cycle:`n  stopOnFailure: true" }
        $null = Start-OuterRunner -State $state 3>$null 6>$null
        Test-Path -LiteralPath (Join-Path $script:LoopDir 'diagnostic-preserve.json') | Should -BeTrue
    }
    It 'scores an unrecorded outcome as a fault of its own and never as a pass' {
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'outcome-unrecorded'; ExitCode = 70; OutcomeReason = 'missing' })
        $null = Start-OuterRunner -State (New-LoopState) 3>$null 6>$null
        Assert-True ($global:__loopStates -contains 'fault') 'the cycle is a fault'
        Assert-False ($global:__loopStates -contains 'cycle-end') 'it is never closed as a completed cycle'
        foreach ($state in 'fault', 'paused') {
            Should -Invoke -CommandName Update-RunnerFaultStatus -ModuleName Test.OuterRunner -Times 1 -Exactly -Scope It -ParameterFilter {
                $RunnerState -eq $state -and $FailureClass -eq 'outcome_unrecorded' -and $Reason -like '*cycle outcome unrecorded (missing)*' }
        }
    }
    It 'names a cycle that returned no result instead of reporting a bare exit code' {
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'no-cycle-result'; ExitCode = 1 })
        $null = Start-OuterRunner -State (New-LoopState) 3>$null 6>$null
        Should -Invoke -CommandName Update-RunnerFaultStatus -ModuleName Test.OuterRunner -Times 1 -Exactly -Scope It -ParameterFilter {
            $RunnerState -eq 'fault' -and $FailureClass -eq 'outcome_unrecorded' -and $Reason -like '*returned no result*' }
    }
    It 'names a VM-admission refusal instead of reporting a bare exit code' {
        $stamp = [datetime]::UtcNow.AddSeconds(5).ToString('o', [Globalization.CultureInfo]::InvariantCulture)
        Set-Content -LiteralPath (Join-Path $script:LoopDir 'vm-admission.json') -Encoding utf8 -Value (@{
            state = 'unknown'; reason = 'inventory-failed'; detail = 'utmctl did not answer'; occupants = @(); observedUtc = $stamp } | ConvertTo-Json)
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'completed'; ExitCode = 2 })
        $null = Start-OuterRunner -State (New-LoopState) 3>$null 6>$null
        Should -Invoke -CommandName Update-RunnerFaultStatus -ModuleName Test.OuterRunner -Times 1 -Exactly -Scope It -ParameterFilter {
            $RunnerState -eq 'fault' -and $FailureClass -eq 'vm_admission_unknown' -and $Reason -like '*VM admission unknown (inventory-failed)*' }
    }
    It 'does not blame an earlier refusal for a later failure' {
        $stamp = [datetime]::UtcNow.AddHours(-3).ToString('o', [Globalization.CultureInfo]::InvariantCulture)
        Set-Content -LiteralPath (Join-Path $script:LoopDir 'vm-admission.json') -Encoding utf8 -Value (@{
            state = 'occupied'; reason = 'running-vm'; occupants = @('x'); observedUtc = $stamp } | ConvertTo-Json)
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'completed'; ExitCode = 1 })
        $null = Start-OuterRunner -State (New-LoopState) 3>$null 6>$null
        Should -Invoke -CommandName Update-RunnerFaultStatus -ModuleName Test.OuterRunner -Times 1 -Exactly -Scope It -ParameterFilter {
            $RunnerState -eq 'fault' -and $FailureClass -eq 'inner_exited' -and $Reason -eq 'inner exited 1' }
    }
    It 'keeps naming a recorded failure by the inner''s exit code' {
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'completed'; ExitCode = 3 })
        $null = Start-OuterRunner -State (New-LoopState) 3>$null 6>$null
        Should -Invoke -CommandName Update-RunnerFaultStatus -ModuleName Test.OuterRunner -Times 1 -Exactly -Scope It -ParameterFilter {
            $RunnerState -eq 'fault' -and $FailureClass -eq 'inner_exited' -and $Reason -eq 'inner exited 3' }
    }
    It 'closes a recorded clean cycle as a pass' {
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'completed'; ExitCode = 0 })
        $null = Start-OuterRunner -State (New-LoopState) 3>$null 6>$null
        Assert-True ($global:__loopStates -contains 'cycle-end') 'a recorded clean cycle is the one thing that closes as a pass'
        Assert-False ($global:__loopStates -contains 'fault') 'and it is not a fault'
    }
    It 'holds a gated runner without fault accounting, logging the hold once and the release once' {
        $gate = [pscustomobject]@{ State = 'closed'; RequestID = 'r1'; Orphaned = $false; SpawnAllowed = $false; Reason = 'closed' }
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'gate-held'; ExitCode = 0; Gate = $gate })
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'gate-held'; ExitCode = 0; Gate = $gate })
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'completed'; ExitCode = 0 })
        $null = Start-OuterRunner -State (New-LoopState) 3>$null
        Assert-Equal -Expected 1 -Actual @($script:Logged | Where-Object { $_ -eq 'KEY:runner.runner_gate_hold' }).Count -Because 'once per transition'
        Assert-Equal -Expected 1 -Actual @($script:Logged | Where-Object { $_ -eq 'KEY:runner.runner_gate_released' }).Count
        Should -Invoke -CommandName Wait-OuterInterruptible -ModuleName Test.OuterRunner -Times 2 -Exactly -Scope It
        Should -Invoke -CommandName Update-RunnerCrashGating -ModuleName Test.OuterRunner -Times 0 -Exactly -Scope It
        Should -Invoke -CommandName Update-RunnerFaultStatus -ModuleName Test.OuterRunner -Times 0 -Exactly -Scope It
        Assert-False ($global:__loopStates -contains 'fault') 'a held cycle is not a fault'
    }
    It 'arms the barrier for exactly one ordinary cycle after a new-outer preflight, and keeps the handoff when the preflight fails' {
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'handoff-preflight'; ExitCode = 0; Handoff = @{ TokenId = ('a' * 32); RequestID = 'r2'; Purpose = 'new-outer' } })
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'completed'; ExitCode = 0 })
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'completed'; ExitCode = 0 })
        $state = New-LoopState -Extra @{ RunnerHandoff = @{ TokenId = ('a' * 32); RequestID = 'r2'; Purpose = 'new-outer' } }
        $null = Start-OuterRunner -State $state 3>$null
        Assert-Equal -Expected 'r2' -Actual $script:Dispatches[1].Barrier
        Assert-Null $script:Dispatches[2].Barrier
        Assert-Null $state.RunnerHandoff
        $script:Dispatches.Clear()
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'handoff-preflight'; ExitCode = 1; Handoff = @{ TokenId = ('b' * 32); RequestID = 'r3'; Purpose = 'new-outer' } })
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'gate-held'; ExitCode = 0 })
        $failed = New-LoopState -Extra @{ RunnerHandoff = @{ TokenId = ('b' * 32); RequestID = 'r3'; Purpose = 'new-outer' } }
        $null = Start-OuterRunner -State $failed 3>$null
        Assert-NotNull $failed.RunnerHandoff
        Assert-Null $script:Dispatches[1].Barrier
    }
    It 'verifies a resident-outer preflight itself, completes the handoff as the designated outer and reports readiness' {
        Mock -ModuleName Test.OuterRunner Wait-YurunaRunnerReadiness { [pscustomobject]@{ State = 'ready'; Reason = 'ok' } }
        Mock -ModuleName Test.OuterRunner Test-YurunaRunnerHandoffToken { [pscustomobject]@{ Valid = $false; Generation = 'gen-1' } }
        Mock -ModuleName Test.OuterRunner Complete-YurunaRunnerHandoff { [pscustomobject]@{ Completed = $true; State = 'released'; Reason = 'completed' } }
        $global:__trigger = [System.Collections.Generic.List[string]]::new()
        function global:Set-HostRepairCallerAck { [CmdletBinding(SupportsShouldProcess)] param($RequestID, $Readiness, $CallerPid, $CallerStartTimeUnixMs, $Reason) $null = $CallerPid, $CallerStartTimeUnixMs, $Reason; if ($PSCmdlet.ShouldProcess($RequestID)) { $global:__trigger.Add("$RequestID|$Readiness") } }
        # The handoff record the trigger returned carries no purpose; the
        # purpose the gate validated at dispatch is what decides.
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'handoff-preflight'; ExitCode = 0; Cycle = [pscustomobject]@{ Pid = 5; StartTimeUnixMs = [long]6 }
            Handoff = @{ TokenId = ('c' * 32); RequestID = 'r4'; Purpose = 'resident-outer' } })
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'completed'; ExitCode = 0 })
        $state = New-LoopState -Extra @{ RunnerHandoff = @{ tokenId = ('c' * 32); requestId = 'r4' } }
        $null = Start-OuterRunner -State $state 3>$null 6>$null
        Should -Invoke -CommandName Complete-YurunaRunnerHandoff -ModuleName Test.OuterRunner -Times 1 -Exactly -Scope It -ParameterFilter {
            $AsDesignatedOuter -and $Verdict -eq 'released' -and $ExpectedGeneration -eq 'gen-1' -and $TokenID -eq ('c' * 32) }
        Should -Invoke -CommandName Wait-YurunaRunnerReadiness -ModuleName Test.OuterRunner -Times 1 -Exactly -Scope It -ParameterFilter { $ExpectedCycle.Pid -eq 5 }
        Assert-Equal -Expected 'r4|ready' -Actual ($global:__trigger -join ',')
        Assert-Equal -Expected 'r4' -Actual $script:Dispatches[1].Barrier
    }
    It 'completes an unverifiable resident-outer preflight as recovery-pending and holds' {
        Mock -ModuleName Test.OuterRunner Wait-YurunaRunnerReadiness { [pscustomobject]@{ State = 'identity-mismatch'; Reason = 'cycle-mismatch' } }
        Mock -ModuleName Test.OuterRunner Test-YurunaRunnerHandoffToken { [pscustomobject]@{ Valid = $false; Generation = 'gen-2' } }
        Mock -ModuleName Test.OuterRunner Complete-YurunaRunnerHandoff { [pscustomobject]@{ Completed = $true; State = 'recovery-pending'; Reason = 'completed' } }
        $global:__trigger = [System.Collections.Generic.List[string]]::new()
        function global:Set-HostRepairCallerAck { [CmdletBinding(SupportsShouldProcess)] param($RequestID, $Readiness, $CallerPid, $CallerStartTimeUnixMs, $Reason) $null = $CallerPid, $CallerStartTimeUnixMs; if ($PSCmdlet.ShouldProcess($RequestID)) { $global:__trigger.Add("$RequestID|$Readiness|$Reason") } }
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'handoff-preflight'; ExitCode = 0; Cycle = [pscustomobject]@{ Pid = 5; StartTimeUnixMs = [long]6 }
            Handoff = @{ TokenId = ('d' * 32); RequestID = 'r5'; Purpose = 'resident-outer' } })
        $state = New-LoopState -Extra @{ RunnerHandoff = @{ TokenId = ('d' * 32); RequestID = 'r5'; Purpose = 'resident-outer' } }
        $null = Start-OuterRunner -State $state 3>$null
        Should -Invoke -CommandName Complete-YurunaRunnerHandoff -ModuleName Test.OuterRunner -Times 1 -Exactly -Scope It -ParameterFilter { $Verdict -eq 'recovery-pending' -and $AsDesignatedOuter }
        Assert-Equal -Expected 'r5|failed|cycle-mismatch' -Actual ($global:__trigger -join ',')
        Should -Invoke -CommandName Wait-OuterInterruptible -ModuleName Test.OuterRunner -Times 1 -Exactly -Scope It
        Assert-True (@($script:Logged) -contains 'KEY:runner.handoff_unverified') 'logged'
    }
    It 'ends an expired resident-outer handoff designating this outer, reports it failed, and names the resume path' {
        Mock -ModuleName Test.OuterRunner Complete-YurunaRunnerExpiredHandoff { [pscustomobject]@{ Completed = $true; Reason = 'completed'; RequestID = 'r7'; State = 'recovery-pending' } }
        Mock -ModuleName Test.OuterRunner Get-YurunaRunnerGateState {
            [pscustomobject]@{ State = 'recovery-pending'; RequestID = 'r7'; Orphaned = $false; SpawnAllowed = $false; Reason = 'recovery-pending'
                Owner = @{ pid = $PID; startTimeUnixMs = [long]12345; role = 'resident-outer' } }
        }
        $global:__trigger = [System.Collections.Generic.List[string]]::new()
        function global:Set-HostRepairCallerAck { [CmdletBinding(SupportsShouldProcess)] param($RequestID, $Readiness, $CallerPid, $CallerStartTimeUnixMs, $Reason) $null = $CallerPid, $CallerStartTimeUnixMs; if ($PSCmdlet.ShouldProcess($RequestID)) { $global:__trigger.Add("$RequestID|$Readiness|$Reason") } }
        $expired = [pscustomobject]@{ State = 'handoff'; Purpose = 'resident-outer'; RequestID = 'r7'; Orphaned = $false; SpawnAllowed = $false; Reason = 'handoff'
            DesignatedOuter = @{ pid = $PID; startTimeUnixMs = [long]12345 } }
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'gate-held'; ExitCode = 0; Gate = $expired })
        $state = New-LoopState -Extra @{ RunnerHandoff = @{ tokenId = ('f' * 32); requestId = 'r7'; purpose = 'resident-outer' }; OuterStartTimeUnixMs = [long]12345 }
        $null = Start-OuterRunner -State $state 3>$null
        Should -Invoke -CommandName Complete-YurunaRunnerExpiredHandoff -ModuleName Test.OuterRunner -Times 1 -Exactly -Scope It
        Assert-Null $state.RunnerHandoff
        Assert-Equal -Expected 'r7|failed|handoff-expired' -Actual ($global:__trigger -join ',')
        Assert-True (@($script:Logged) -contains 'KEY:runner.handoff_unverified') 'the expired handoff is logged'
        Assert-True (@($script:Logged) -contains 'KEY:runner.runner_gate_orphaned') 'the hold names the resume path, not a plain hold'
        Assert-False (@($script:Logged) -contains 'KEY:runner.runner_gate_hold') 'no plain hold line'
    }
    It 'leaves a live resident-outer handoff alone and holds' {
        Mock -ModuleName Test.OuterRunner Complete-YurunaRunnerExpiredHandoff { [pscustomobject]@{ Completed = $false; Reason = 'token-live' } }
        $live = [pscustomobject]@{ State = 'handoff'; Purpose = 'resident-outer'; RequestID = 'r8'; Orphaned = $false; SpawnAllowed = $false; Reason = 'handoff'
            DesignatedOuter = @{ pid = $PID; startTimeUnixMs = [long]12345 }; Owner = @{ pid = $PID; startTimeUnixMs = [long]12345 } }
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'gate-held'; ExitCode = 0; Gate = $live })
        $handoff = @{ tokenId = ('9' * 32); requestId = 'r8'; purpose = 'resident-outer' }
        $state = New-LoopState -Extra @{ RunnerHandoff = $handoff; OuterStartTimeUnixMs = [long]12345 }
        $null = Start-OuterRunner -State $state 3>$null
        Should -Invoke -CommandName Complete-YurunaRunnerExpiredHandoff -ModuleName Test.OuterRunner -Times 1 -Exactly -Scope It
        Assert-Equal -Expected ('9' * 32) -Actual $state.RunnerHandoff.tokenId -Because 'a usable handoff is kept'
        Assert-True (@($script:Logged) -contains 'KEY:runner.runner_gate_hold') 'a handoff in flight is a plain hold'
    }
    It 'never completes a handoff designating another outer, or a new-outer handoff' {
        Mock -ModuleName Test.OuterRunner Complete-YurunaRunnerExpiredHandoff { [pscustomobject]@{ Completed = $true; Reason = 'completed' } }
        $other = [pscustomobject]@{ State = 'handoff'; Purpose = 'resident-outer'; RequestID = 'r9'; Orphaned = $false; DesignatedOuter = @{ pid = ($PID + 1); startTimeUnixMs = [long]1 } }
        $newOuter = [pscustomobject]@{ State = 'handoff'; Purpose = 'new-outer'; RequestID = 'r9'; Orphaned = $false; DesignatedOuter = $null }
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'gate-held'; ExitCode = 0; Gate = $other })
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'gate-held'; ExitCode = 0; Gate = $newOuter })
        $null = Start-OuterRunner -State (New-LoopState) 3>$null
        Should -Invoke -CommandName Complete-YurunaRunnerExpiredHandoff -ModuleName Test.OuterRunner -Times 0 -Exactly -Scope It
    }
    It 'reports a gate this outer owns itself as orphaned, and another owner''s as a hold' {
        $own = [pscustomobject]@{ State = 'recovery-pending'; RequestID = 'r10'; Orphaned = $false; SpawnAllowed = $false; Reason = 'recovery-pending'
            Owner = @{ pid = $PID; startTimeUnixMs = [long]12345; role = 'resident-outer' } }
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'gate-held'; ExitCode = 0; Gate = $own })
        $null = Start-OuterRunner -State (New-LoopState -Extra @{ OuterStartTimeUnixMs = [long]12345 }) 3>$null
        Assert-Equal -Expected 'KEY:runner.runner_gate_orphaned' -Actual (@($script:Logged) -join ',')
        $script:Logged.Clear()
        $recycled = [pscustomobject]@{ State = 'recovery-pending'; RequestID = 'r11'; Orphaned = $false; SpawnAllowed = $false; Reason = 'recovery-pending'
            Owner = @{ pid = $PID; startTimeUnixMs = [long]99999999; role = 'resident-outer' } }
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'gate-held'; ExitCode = 0; Gate = $recycled })
        $null = Start-OuterRunner -State (New-LoopState -Extra @{ OuterStartTimeUnixMs = [long]12345 }) 3>$null
        Assert-Equal -Expected 'KEY:runner.runner_gate_hold' -Actual (@($script:Logged) -join ',') -Because 'an owner with this PID but another start time is not this outer'
    }
    It 'issues one generation per cycle and runs each automatic-repair call site' {
        Mock -ModuleName Test.OuterRunner Import-OuterRepairTriggerModule { $true }
        $global:__trigger = [System.Collections.Generic.List[string]]::new()
        function global:Update-HostRepairAutoEvidence { [CmdletBinding(SupportsShouldProcess)] param($RuntimeDir, $Generation, $Outcome) if ($PSCmdlet.ShouldProcess($RuntimeDir)) { $global:__trigger.Add("evidence|$Generation|$Outcome") }; [pscustomobject]@{ Counted = $false } }
        function global:Invoke-HostRepairAutoDecision { [CmdletBinding(SupportsShouldProcess)] param($State, $Cycle, $Branch, $Accounting) $null = $State, $Accounting; if ($PSCmdlet.ShouldProcess("$Cycle")) { $global:__trigger.Add("decision|$Cycle|$Branch") }; [pscustomobject]@{ Action = 'none' } }
        function global:Stop-HostRepairAutoQueuedRequest { [CmdletBinding(SupportsShouldProcess)] param($Reason, $Cycle) if ($PSCmdlet.ShouldProcess("$Cycle")) { $global:__trigger.Add("stop|$Cycle|$Reason") }; $true }
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'completed'; ExitCode = 0 })
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'gate-held'; ExitCode = 0 })
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'drain'; ExitCode = 0 })
        $state = New-LoopState -Extra @{ RunnerInstanceId = 'not-valid' }
        $null = Start-OuterRunner -State $state 3>$null
        Assert-Match -Pattern '^[0-9a-f]{32}$' -Actual $state.RunnerInstanceId
        Assert-Equal -Expected "$($state.RunnerInstanceId):1,$($state.RunnerInstanceId):2,$($state.RunnerInstanceId):3" -Actual (($script:Dispatches | ForEach-Object { $_.Generation }) -join ',')
        $calls = @($global:__trigger)
        Assert-Equal -Expected "evidence|$($state.RunnerInstanceId):1|completed" -Actual $calls[0]
        Assert-Equal -Expected 'decision|1|success' -Actual $calls[1]
        Assert-Equal -Expected "evidence|$($state.RunnerInstanceId):2|gate-held" -Actual $calls[2]
        Assert-Equal -Expected 'decision|2|gated' -Actual $calls[3]
        Assert-Equal -Expected "evidence|$($state.RunnerInstanceId):3|drain" -Actual $calls[4]
        Assert-Equal -Expected 'stop|3|pool-drain' -Actual $calls[5]
        Assert-Equal -Expected 6 -Actual $calls.Count
        $kept = New-LoopState -Extra @{ RunnerInstanceId = ('f' * 32) }
        $script:Dispatches.Clear()
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'shutdown'; ExitCode = 0 })
        $null = Start-OuterRunner -State $kept 3>$null
        Assert-Equal -Expected (('f' * 32) + ':1') -Actual $script:Dispatches[0].Generation -Because 'a valid instance id is kept'
    }
    It 'continues straight to the preflight on a handoff, skips the failure pause on a repair, and skips the status re-ensure while the gate holds' {
        Mock -ModuleName Test.OuterRunner Import-OuterRepairTriggerModule { $true }
        Mock -ModuleName Test.OuterRunner Test-YurunaRunnerSpawnAllowed { $false }
        Mock -ModuleName Test.OuterRunner Get-YurunaRunnerGateState { [pscustomobject]@{ Orphaned = $false; RequestID = 'req-live'; State = 'closed' } }
        $global:__trigger = [System.Collections.Generic.List[string]]::new()
        function global:Update-HostRepairAutoEvidence { [CmdletBinding(SupportsShouldProcess)] param($RuntimeDir, $Generation, $Outcome) $null = $Generation, $Outcome; if ($PSCmdlet.ShouldProcess($RuntimeDir)) { $null } }
        function global:Invoke-HostRepairAutoDecision {
            [CmdletBinding(SupportsShouldProcess)] param($State, $Cycle, $Branch, $Accounting) $null = $State, $Accounting, $Branch
            if (-not $PSCmdlet.ShouldProcess("$Cycle")) { return $null }
            if ($Cycle -eq 1) { return [pscustomobject]@{ Action = 'attempted'; Handoff = @{ tokenId = ('a' * 32); purpose = 'resident-outer' } } }
            if ($Cycle -eq 2) { return [pscustomobject]@{ Action = 'attempted'; SkipFailurePause = $true } }
            return [pscustomobject]@{ Action = 'none' }
        }
        function global:Resolve-HostServiceStart { param($Config) $null = $Config; $global:__trigger.Add('status-start'); @{ ShouldStart = $false } }
        Mock -ModuleName Test.OuterRunner Get-OuterProjectUrl { '' }
        Mock -ModuleName Test.OuterRunner Get-OuterConfigMtime { $null }
        Mock -ModuleName Test.OuterRunner Test-OuterNewCommitsAvailable { $false }
        Mock -ModuleName Test.OuterRunner Get-OuterAutomaticRepair { [pscustomobject]@{ Enabled = $false; MaxAttempts = 0 } }
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'completed'; ExitCode = 1 })
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'completed'; ExitCode = 1 })
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'completed'; ExitCode = 1 })
        $state = New-LoopState
        $null = Start-OuterRunner -State $state 3>$null 6>$null
        Assert-Equal -Expected ('a' * 32) -Actual $script:Dispatches[1].Handoff.tokenId -Because 'the handoff reaches the next dispatch'
        Should -Invoke -CommandName Get-OuterCommitSha -ModuleName Test.OuterRunner -Times 4 -Exactly -Scope It
        Assert-True (@($script:Logged) -contains 'KEY:runner.host_repair_auto_pause_skipped') 'the skipped pause is logged'
        Assert-True (@($script:Logged) -contains 'KEY:runner.runner_gate_status_ensure_skipped') 'the re-ensure was skipped'
        Assert-False ($global:__trigger -contains 'status-start') 'the status starter was not consulted'
    }
    It 'still re-ensures the host service when the held gate is orphaned' {
        Mock -ModuleName Test.OuterRunner Import-OuterRepairTriggerModule { $false }
        Mock -ModuleName Test.OuterRunner Test-YurunaRunnerSpawnAllowed { $false }
        Mock -ModuleName Test.OuterRunner Get-YurunaRunnerGateState { [pscustomobject]@{ Orphaned = $true; RequestID = 'req-orphan'; State = 'recovery-pending' } }
        Mock -ModuleName Test.OuterRunner Get-YurunaConfigContent { @{} }
        $global:__trigger = [System.Collections.Generic.List[string]]::new()
        function global:Resolve-HostServiceStart { param($Config) $null = $Config; $global:__trigger.Add('status-start'); @{ ShouldStart = $false } }
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'completed'; ExitCode = 1 })
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'completed'; ExitCode = 1 })
        $state = New-LoopState -Extra @{ RepoRoot = (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $here))) }
        $null = Start-OuterRunner -State $state 3>$null 6>$null
        Assert-True (@($script:Logged) -contains 'KEY:runner.runner_gate_status_ensure_orphaned') 'the orphaned ensure is logged'
        Assert-False (@($script:Logged) -contains 'KEY:runner.runner_gate_status_ensure_skipped') 'the ensure is not skipped'
        Assert-True ($global:__trigger -contains 'status-start') 'the status starter was consulted'
    }
    It 'logs a failing trigger call and carries on unchanged' {
        Mock -ModuleName Test.OuterRunner Import-OuterRepairTriggerModule { $true }
        function global:Update-HostRepairAutoEvidence { [CmdletBinding(SupportsShouldProcess)] param($RuntimeDir, $Generation, $Outcome) $null = $Generation, $Outcome; if ($PSCmdlet.ShouldProcess($RuntimeDir)) { throw 'evidence store unavailable' } }
        function global:Invoke-HostRepairAutoDecision { [CmdletBinding(SupportsShouldProcess)] param($State, $Cycle, $Branch, $Accounting) $null = $State, $Branch, $Accounting; if ($PSCmdlet.ShouldProcess("$Cycle")) { throw 'decision failed' } }
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'completed'; ExitCode = 0 })
        $script:Outcomes.Enqueue([pscustomobject]@{ Outcome = 'completed'; ExitCode = 0 })
        $null = Start-OuterRunner -State (New-LoopState) 3>$null
        Assert-Equal -Expected 2 -Actual $script:Dispatches.Count -Because 'the loop kept dispatching'
        Assert-True (@($script:Logged | Where-Object { $_ -eq 'KEY:runner.host_repair_trigger_call_failed' }).Count -ge 2) 'each failure is logged'
    }
}

Describe 'Notifier job isolation' {
    It 'loads its dependencies in a fresh thread runspace and returns a no-op summary without configured storage' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $here 'Test.OuterRunner.psm1'), [ref]$null, [ref]$null)
        $command = $ast.Find({param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Start-ThreadJob' -and $n.Extent.Text.Contains('pool-notifier-')}, $true)
        $body = @($command.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.ScriptBlockExpressionAst] })[0]
        $notifierModulesDir = $here
        $notifierCfg = @{ poolStorage = @{ enabled = $false } }
        $null = $notifierModulesDir, $notifierCfg # Captured by the extracted production job.
        $job = Start-ThreadJob -ScriptBlock $body.ScriptBlock.GetScriptBlock()
        try {
            Assert-NotNull (Wait-Job -Job $job -Timeout 20) 'notifier completed within its budget'
            $result = Receive-Job -Job $job -ErrorAction Stop
            Assert-NotNull $result
            Assert-False $result.ran
            Assert-Equal 0 $result.delivered
        } finally { Remove-Job -Job $job -Force }
    }
}

Describe 'Invoke-OuterPoolStorageMove times the move on the monotonic clock' {
    BeforeAll {
        # Commands the move resolves at call time from other modules: a mock
        # needs one, with the real parameter names, to exist before it can
        # replace it. Every call is mocked, so they are declarations built from
        # text rather than functions whose parameters go unused.
        if (-not (Get-Command Invoke-PoolStorageReplication -ErrorAction SilentlyContinue)) {
            . ([scriptblock]::Create('function global:Invoke-PoolStorageReplication { [CmdletBinding(SupportsShouldProcess)] param($HostID, $LogDir, $RuntimeDir, [switch]$MoveLogs, [switch]$SpaceCheck) }'))
            $script:DrainShim = $true
        }
        if (-not (Get-Command Get-YurunaHostID -ErrorAction SilentlyContinue)) {
            . ([scriptblock]::Create('function global:Get-YurunaHostID { param([string]$RuntimeDir) }'))
            $script:HostIDShim = $true
        }
    }
    AfterAll {
        if ($script:DrainShim) { Remove-Item Function:\Invoke-PoolStorageReplication -Force -ErrorAction SilentlyContinue }
        if ($script:HostIDShim) { Remove-Item Function:\Get-YurunaHostID -Force -ErrorAction SilentlyContinue }
    }
    It 'reports the elapsed time even when the wall clock jumps during the move' {
        $script:MoveClock = @{ Monotonic = 1000.0; Wall = [datetime]'2026-10-26T01:00:00Z'; Lines = [System.Collections.Generic.List[string]]::new() }
        Mock -ModuleName Test.OuterRunner Import-OuterPoolStorageModuleSet { $true }
        Mock -ModuleName Test.OuterRunner Get-YurunaHostID { 'host-a' }
        Mock -ModuleName Test.OuterRunner Get-OuterMonotonicTime { $script:MoveClock.Monotonic }
        Mock -ModuleName Test.OuterRunner Get-Date { $script:MoveClock.Wall }
        Mock -ModuleName Test.OuterRunner Write-OuterLog { $script:MoveClock.Lines.Add([string]$Message) }
        Mock -ModuleName Test.OuterRunner Invoke-PoolStorageReplication {
            # 42 s pass while the clock is corrected back by an hour.
            $script:MoveClock.Monotonic += 42
            $script:MoveClock.Wall = $script:MoveClock.Wall.AddHours(-1)
            @{ moved = 1; deleted = 1; pending = 0; spaceShort = $false; lockBusy = $false; error = '' }
        }
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR', 'YURUNA_RUNTIME_DIR'
        try {
            $env:YURUNA_LOG_DIR = Join-Path $TestDrive 'log'
            $env:YURUNA_RUNTIME_DIR = Join-Path $TestDrive 'runtime'
            $summary = Invoke-OuterPoolStorageMove -Cycle 7 -InformationAction SilentlyContinue
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
        Assert-NotNull $summary
        $line = @($script:MoveClock.Lines | Where-Object { $_ -like '*poolStorage move:*' })
        Assert-Equal 1 $line.Count 'one move line'
        Assert-True ($line[0].EndsWith('in 42s')) "the line reports the elapsed move time: $($line[0])"
    }
}

Describe 'A cycle holds the pool share only while it runs' {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot 'Test.PoolStorage.psm1') -Global -DisableNameChecking
        $script:CycleState = @{ ConfigPath = (Join-Path $TestDrive 'test.config.yml') }
    }
    It 'releases the share when the cycle throws after mounting it' {
        Mock -ModuleName Test.OuterRunner Invoke-RunnerOuterCycleBody {
            & (Get-Module Test.OuterRunner) { $script:OuterCycleMount = [pscustomobject]@{ LocalPath = '/mnt/pool' } }
            throw 'cycle failed'
        }
        Mock -ModuleName Test.OuterRunner Exit-OuterPoolStorageCycleMount { }
        $threw = $false
        try { Invoke-RunnerOuterCycle -State $script:CycleState -Cycle 4 } catch { $threw = $true }
        Assert-True $threw 'the cycle''s own failure still reaches the caller'
        Should -Invoke -ModuleName Test.OuterRunner Exit-OuterPoolStorageCycleMount -Times 1 -Exactly -ParameterFilter { $Label -eq '4' }
    }
    It 'releases the share when the cycle returns early after mounting it' {
        Mock -ModuleName Test.OuterRunner Invoke-RunnerOuterCycleBody {
            & (Get-Module Test.OuterRunner) { $script:OuterCycleMount = [pscustomobject]@{ LocalPath = '/mnt/pool' } }
            [pscustomobject]@{ Outcome = 'storage-full'; ExitCode = 1 }
        }
        Mock -ModuleName Test.OuterRunner Exit-OuterPoolStorageCycleMount { }
        $r = Invoke-RunnerOuterCycle -State $script:CycleState -Cycle 5 | Select-Object -Last 1
        Assert-StringEqual 'storage-full' $r.Outcome 'the cycle''s result is returned unchanged'
        Should -Invoke -ModuleName Test.OuterRunner Exit-OuterPoolStorageCycleMount -Times 1 -Exactly
    }
    It 'leaves the share alone for a cycle that never mounted it, such as a paused one' {
        Mock -ModuleName Test.OuterRunner Invoke-RunnerOuterCycleBody { [pscustomobject]@{ Outcome = 'paused'; ExitCode = 0 } }
        Mock -ModuleName Test.OuterRunner Exit-OuterPoolStorageCycleMount { }
        $null = Invoke-RunnerOuterCycle -State $script:CycleState -Cycle 6
        Should -Invoke -ModuleName Test.OuterRunner Exit-OuterPoolStorageCycleMount -Times 0 -Exactly
    }
    It 'releases the pool share and the stash share, and reports each release' {
        $lines = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName Test.OuterRunner Get-OuterPoolStorageTier {
            @{ Pool  = [pscustomobject]@{ NetworkPath = '//nas/work/yuruna.pool'; LocalPath = '/mnt/pool' }
               Stash = [pscustomobject]@{ NetworkPath = '//nas/work/yuruna.stash'; LocalPath = '/mnt/stash' } }
        }
        Mock -ModuleName Test.OuterRunner Exit-PoolStorageMount { @{ Released = $true; Kept = $false; Busy = $false; Holders = @(); Detail = '' } }
        Mock -ModuleName Test.OuterRunner Write-OuterLog { $lines.Add([string]$Message) }
        Exit-OuterPoolStorageCycleMount -ConfigPath $script:CycleState.ConfigPath -Label '7' -InformationAction SilentlyContinue
        Should -Invoke -ModuleName Test.OuterRunner Exit-PoolStorageMount -Times 1 -Exactly -ParameterFilter { $Holder -eq 'runner' -and $Config.LocalPath -eq '/mnt/pool' }
        Should -Invoke -ModuleName Test.OuterRunner Exit-PoolStorageMount -Times 1 -Exactly -ParameterFilter { $Holder -eq 'runner' -and $Config.LocalPath -eq '/mnt/stash' }
        Assert-Equal 2 @($lines | Where-Object { $_ -like '*/mnt/*' }).Count "one report per released share: $($lines -join ' | ')"
    }
    It 'warns when a share it released stays mounted' {
        Mock -ModuleName Test.OuterRunner Get-OuterPoolStorageTier { @{ Pool = [pscustomobject]@{ NetworkPath = '//nas/work/yuruna.pool'; LocalPath = '/mnt/pool' }; Stash = $null } }
        Mock -ModuleName Test.OuterRunner Exit-PoolStorageMount { @{ Released = $false; Kept = $false; Busy = $true; Holders = @(); Detail = 'umount: target is busy' } }
        Mock -ModuleName Test.OuterRunner Write-OuterLog { }
        $warnings = @(Exit-OuterPoolStorageCycleMount -ConfigPath $script:CycleState.ConfigPath -Label '8' 3>&1)
        Assert-True (@($warnings | Where-Object { "$_" -like '*target is busy*' }).Count -eq 1) "the busy share is reported: $($warnings -join ' | ')"
    }
}

Describe 'Copy mode copies inside the cycle, within its time budget' {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot 'Test.PoolStorage.psm1') -Global -DisableNameChecking
        if (-not (Get-Command Get-YurunaHostID -ErrorAction SilentlyContinue)) {
            . ([scriptblock]::Create('function global:Get-YurunaHostID { param([string]$RuntimeDir) }'))
            $script:CopyHostIDShim = $true
        }
    }
    AfterAll {
        if ($script:CopyHostIDShim) { Remove-Item Function:\Get-YurunaHostID -Force -ErrorAction SilentlyContinue }
    }
    It 'runs the drain in copy mode with the budget, and reports the cycles the budget left' {
        $lines = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName Test.OuterRunner Import-OuterPoolStorageModuleSet { $true }
        Mock -ModuleName Test.OuterRunner Get-YurunaHostID { 'host-a' }
        Mock -ModuleName Test.OuterRunner Write-OuterLog { $lines.Add([string]$Message) }
        Mock -ModuleName Test.OuterRunner Invoke-PoolStorageReplication {
            @{ copied = 2; pending = 5; moved = 0; deleted = 0; spaceShort = $false; lockBusy = $false; deadlineReached = $true; error = '' }
        }
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR', 'YURUNA_RUNTIME_DIR'
        try {
            $env:YURUNA_LOG_DIR = Join-Path $TestDrive 'log'
            $env:YURUNA_RUNTIME_DIR = Join-Path $TestDrive 'runtime'
            $summary = Invoke-OuterPoolStorageCopy -Cycle 9 -InformationAction SilentlyContinue
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
        Assert-NotNull $summary
        Should -Invoke -ModuleName Test.OuterRunner Invoke-PoolStorageReplication -Times 1 -Exactly -ParameterFilter { $DeadlineSeconds -eq 600 -and -not $MoveLogs }
        Assert-Equal 1 @($lines | Where-Object { $_ -like '*poolStorage copy: copied=2*' }).Count "one copy line: $($lines -join ' | ')"
        Assert-Equal 1 @($lines | Where-Object { $_ -like '*600*3*' }).Count "the budget line names the budget and the three cycles left: $($lines -join ' | ')"
    }
}

AfterAll {
    Remove-YurunaTestTempDir $script:ConfigFileDir
    Exit-YurunaTestHome $script:TestHome
}
