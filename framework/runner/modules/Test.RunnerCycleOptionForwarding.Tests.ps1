<#PSScriptInfo
.VERSION 2026.12.18
.GUID 421c8f6e-9b0a-4c1d-8e2f-3a4b5c6d7e8f
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test runner outer cycle option forwarding host-operation pester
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
    All six operator options (-ConfigPath, -NoGitPull, -NoHostService,
    -SkipPreCycleConfigCheck, -CycleDelaySeconds, -LogLevel) actually reach the
    per-cycle child process, not just -Cycle: an option the dispatch does
    not pass reverts to Invoke-CycleWorker.ps1's own default on every
    cycle, silently. The runner-issued cycle generation travels the same
    way, and only when the loop issued one.
#>

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    # The private state root and the runner gate resolve under $HOME; a scratch
    # home keeps this suite and every process it starts off the operator's own.
    $script:TestHome = Enter-YurunaTestHome
    # $script: prefix throughout, not a bare local: Pester 5 runs each It in
    # a scope that cannot see a plain variable assigned in BeforeAll.
    $script:Here     = Split-Path -Parent $PSCommandPath
    $script:RepoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $script:Here))
    Import-Module (Join-Path $script:Here 'Test.OuterRunner.psm1') -Force -DisableNameChecking -Global
    Import-Module (Join-Path $script:Here 'Test.StateFile.psm1')       -Force -DisableNameChecking -Global

    $script:TmpDir = New-YurunaTestTempDir -Prefix 'yrn-cycfwd'
}

AfterAll {
    Remove-YurunaTestTempDir $script:TmpDir
    Exit-YurunaTestHome $script:TestHome
}

Describe 'Invoke-OuterCycleDispatch -- forwards every operator option to the child argv (mocked spawn)' {
    BeforeEach {
        $script:CapturedArgs = $null
        $script:PriorRuntimeDir = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $env:YURUNA_RUNTIME_DIR = $script:TmpDir
        Mock -CommandName Start-Process -ModuleName Test.OuterRunner -MockWith {
            $script:CapturedArgs = $ArgumentList
            [pscustomobject]@{ Id = $PID; HasExited = $true; ExitCode = 0 }
        }
    }
    AfterEach {
        Restore-YurunaTestEnvironment -Saved $script:PriorRuntimeDir
    }

    It 'forwards -ConfigPath, -NoGitPull, -NoHostService, -SkipPreCycleConfigCheck, -CycleDelaySeconds and -LogLevel' {
        $state = @{
            CycleScript       = Join-Path $script:TmpDir 'fake-cycle.ps1'
            PwshExe           = 'pwsh'
            ShutdownState     = @{ Requested = $false }
            ConfigPath        = '/tmp/custom.config.yml'
            NoGitPull         = $true
            NoHostService   = $true
            SkipPreCycleConfigCheck      = $true
            CycleDelaySeconds = 5
            LogLevel          = 'Debug'
        }
        Set-Content -LiteralPath $state.CycleScript -Value '# fixture' -Encoding utf8
        $null = Invoke-OuterCycleDispatch -State $state -Cycle 7

        $capturedArgList = [string[]]$script:CapturedArgs
        $capturedArgList | Should -Contain '-ConfigPath'
        ($capturedArgList -join ' ') | Should -Match 'custom\.config\.yml'
        $capturedArgList | Should -Contain '-NoGitPull'
        $capturedArgList | Should -Contain '-NoHostService'
        $capturedArgList | Should -Contain '-SkipPreCycleConfigCheck'
        $capturedArgList | Should -Contain '-CycleDelaySeconds'
        $capturedArgList | Should -Contain '5'
        $capturedArgList | Should -Contain '-LogLevel'
        $capturedArgList | Should -Contain 'Debug'
        $capturedArgList | Should -Contain '-Cycle'
        $capturedArgList | Should -Contain '7'
    }

    It 'omits every switch when the State does not set it, rather than passing a false-y literal' {
        $state = @{
            CycleScript   = Join-Path $script:TmpDir 'fake-cycle2.ps1'
            PwshExe       = 'pwsh'
            ShutdownState = @{ Requested = $false }
        }
        Set-Content -LiteralPath $state.CycleScript -Value '# fixture' -Encoding utf8
        $null = Invoke-OuterCycleDispatch -State $state -Cycle 1

        $capturedArgList = [string[]]$script:CapturedArgs
        $capturedArgList | Should -Not -Contain '-NoGitPull'
        $capturedArgList | Should -Not -Contain '-NoHostService'
        $capturedArgList | Should -Not -Contain '-SkipPreCycleConfigCheck'
        $capturedArgList | Should -Not -Contain '-ConfigPath'
        $capturedArgList | Should -Not -Contain '-LogLevel'
        $capturedArgList | Should -Be @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', ('"' + $state.CycleScript + '"'), '-Cycle', '1')
    }
}

Describe 'Invoke-OuterCycleDispatch -- forwards the cycle generation' {
    BeforeEach {
        $script:CapturedArgs = $null
        $script:PriorRuntimeDir = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $env:YURUNA_RUNTIME_DIR = $script:TmpDir
        Mock -CommandName Start-Process -ModuleName Test.OuterRunner -MockWith {
            $script:CapturedArgs = $ArgumentList
            [pscustomobject]@{ Id = $PID; HasExited = $true; ExitCode = 0 }
        }
    }
    AfterEach {
        Restore-YurunaTestEnvironment -Saved $script:PriorRuntimeDir
    }

    It 'appends -CycleGeneration after the operator options when the loop issued one' {
        $state = @{
            CycleScript     = Join-Path $script:TmpDir 'fake-cycle3.ps1'
            PwshExe         = 'pwsh'
            ShutdownState   = @{ Requested = $false }
            NoGitPull       = $true
            CycleGeneration = ('9' * 32) + ':12'
        }
        Set-Content -LiteralPath $state.CycleScript -Value '# fixture' -Encoding utf8
        $null = Invoke-OuterCycleDispatch -State $state -Cycle 12
        $capturedArgList = [string[]]$script:CapturedArgs
        $capturedArgList[-2] | Should -Be '-CycleGeneration'
        $capturedArgList[-1] | Should -Be (('9' * 32) + ':12')
        $capturedArgList | Should -Contain '-NoGitPull'
    }
}

Describe 'Real three-process option propagation: outer dispatch -> cycle script -> inner argv' {
    It 'a real Invoke-CycleWorker.ps1-shaped script receives and re-forwards -SkipPreCycleConfigCheck through New-InnerRunnerArgumentList' {
        # Not a mock: spawns a real, minimal stand-in for Invoke-CycleWorker
        # .ps1 that imports the real Test.InnerSpawn.psm1 and writes out the
        # argv it would hand the inner, so this asserts the actual chain
        # (Invoke-OuterCycleDispatch's argv -> the child's own $PSBoundParameters
        # -> New-InnerRunnerArgumentList's forwarding) rather than any one link
        # in isolation.
        $priorRuntimeDir = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $env:YURUNA_RUNTIME_DIR = $script:TmpDir
        $captureFile = Join-Path $script:TmpDir 'inner-argv-capture.txt'
        Remove-Item -LiteralPath $captureFile -ErrorAction SilentlyContinue
        $stubCycleScript = Join-Path $script:TmpDir 'stub-cycle-runner.ps1'
        $innerSpawnModule = Join-Path $script:Here 'Test.InnerSpawn.psm1'
        $stubBody = @"
param(
    [int]`$Cycle = 1,
    [string]`$ConfigPath = `$null,
    [switch]`$NoGitPull,
    [switch]`$NoHostService,
    [switch]`$SkipPreCycleConfigCheck,
    [int]`$CycleDelaySeconds = 30,
    [string]`$LogLevel
)
Import-Module '$innerSpawnModule' -Force -DisableNameChecking
`$fakeInner = Join-Path (Split-Path -Parent '$captureFile') 'fake-inner.ps1'
`$argv = New-InnerRunnerArgumentList -ScriptPath `$fakeInner -Parameters `$PSBoundParameters -ExcludeParameter @('Cycle')
Set-Content -LiteralPath '$captureFile' -Value (`$argv -join "``n") -Encoding utf8
# The runner scores a cycle only from the record the cycle worker leaves, so
# the stand-in leaves one exactly as the real script does.
[ordered]@{ outcome = 'completed'; exitCode = 0; cycleGeneration = `$null } | ConvertTo-Json -Compress |
    Set-Content -LiteralPath (Join-Path `$env:YURUNA_RUNTIME_DIR 'runner.cycle.outcome.json') -Encoding utf8
exit 0
"@
        Set-Content -LiteralPath $stubCycleScript -Value $stubBody -Encoding utf8

        $state = @{
            CycleScript       = $stubCycleScript
            PwshExe           = (Get-Process -ID $PID).Path
            ShutdownState     = @{ Requested = $false }
            SkipPreCycleConfigCheck      = $true
            CycleDelaySeconds = 9
        }
        if (-not $state.PwshExe) { $state.PwshExe = 'pwsh' }
        $result = Invoke-OuterCycleDispatch -State $state -Cycle 42
        $result.Outcome | Should -Be 'completed'
        $result.ExitCode | Should -Be 0

        (Test-Path -LiteralPath $captureFile) | Should -Be $true -Because 'the stub cycle script must have actually run and captured what it would forward to the inner'
        $capturedArgv = Get-Content -Raw -LiteralPath $captureFile
        $capturedArgv | Should -Match '-SkipPreCycleConfigCheck' -Because 'the option travels outer dispatch -> cycle process $PSBoundParameters -> New-InnerRunnerArgumentList unbroken'
        $capturedArgv | Should -Match '-CycleDelaySeconds'
        # The value is its own token; the exit trailer follows it with ';'.
        $capturedArgv | Should -Match '(?m)(?:^|\s)-CycleDelaySeconds(?:\r?\n|\s+)9(?:\r?\n|\s|;|$)'
        Restore-YurunaTestEnvironment -Saved $priorRuntimeDir
    }
}
