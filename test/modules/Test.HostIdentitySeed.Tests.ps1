<#PSScriptInfo
.VERSION 2026.12.14
.GUID 420a4a34-c1ef-485b-9c87-3ba17e1a4250
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna host identity seed pester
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

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    $script:PreviousRuntime = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
    $script:PreviousSeed = Save-YurunaTestEnvironment -Name 'YURUNA_HOST_ID_SEED'
    $env:YURUNA_HOST_ID_SEED = $null
    $script:SeedModule = Import-Module (Join-Path $PSScriptRoot 'Test.HostIdentitySeed.psm1') -PassThru -DisableNameChecking
    # Override only the hardware boundary in the real module. Neither caller
    # may import a second copy or bypass the shared lazy policy.
    & $script:SeedModule {
        $script:SeedCalls = 0
        $script:SeedFails = $false
        function script:Get-SeededHostID {
            param([switch]$AllowSudo)
            $script:SeedCalls++
            if (-not $AllowSudo) { throw 'The noninteractive sudo policy was omitted.' }
            if ($script:SeedFails) { throw 'Hardware key unavailable.' }
            return '42abcdef0123456789abcdef01234567'
        }
    }
    Import-Module (Join-Path $PSScriptRoot 'Test.Performance.psm1') -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot 'Test.YurunaDirectory.psm1') -DisableNameChecking
}

AfterAll {
    Restore-YurunaTestEnvironment -Saved $script:PreviousRuntime
    Restore-YurunaTestEnvironment -Saved $script:PreviousSeed
}

Describe 'Shared lazy host identity policy' {
    It 'imports both callers without reading hardware' {
        (& $script:SeedModule { $script:SeedCalls }) | Should -Be 0
    }

    It 'gives both identity writers the same seed and retains a persisted id' {
        foreach ($command in 'Get-PerformanceHostID', 'Get-YurunaHostID') {
            $env:YURUNA_RUNTIME_DIR = Join-Path $TestDrive $command
            & $command | Should -Be '42abcdef0123456789abcdef01234567'
            $file = Join-Path $env:YURUNA_RUNTIME_DIR 'host.uuid'
            [IO.File]::WriteAllText($file, '42ffffffffffffffffffffffffffffff')
            & $command | Should -Be '42ffffffffffffffffffffffffffffff'
        }
        (& $script:SeedModule { $script:SeedCalls }) | Should -Be 2
    }

    It 'honors random override without reading hardware' {
        $calls = & $script:SeedModule { $script:SeedCalls }
        $seed = Save-YurunaTestEnvironment -Name 'YURUNA_HOST_ID_SEED'
        $env:YURUNA_HOST_ID_SEED = 'random'
        try {
            Resolve-SeededHostID | Should -BeNullOrEmpty
            (& $script:SeedModule { $script:SeedCalls }) | Should -Be $calls
        } finally { Restore-YurunaTestEnvironment -Saved $seed }
    }

    It 'allows random fallback if hardware derivation throws' {
        & $script:SeedModule { $script:SeedFails = $true }
        try {
            Resolve-SeededHostID | Should -BeNullOrEmpty
            $env:YURUNA_RUNTIME_DIR = Join-Path $TestDrive 'unavailable'
            Get-YurunaHostID | Should -Match '^42[0-9a-f]{30}$'
        } finally { & $script:SeedModule { $script:SeedFails = $false } }
    }
}
