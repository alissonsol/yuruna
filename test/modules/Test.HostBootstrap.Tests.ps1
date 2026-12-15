<#PSScriptInfo
.VERSION 2026.12.14
.GUID 424634a3-2e75-44bb-9daf-24331e800d3a
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test host bootstrap pester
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
    Pester coverage for Test.HostBootstrap.psm1: Initialize-YurunaHost, the
    step that imports the matching host driver into the runner's session.
.DESCRIPTION
    Every host driver here is a STUB written into a temp repo tree -- no real
    Yuruna.Host.psm1 is loaded, no VM is touched. Covered: the
    host/<short-host>/modules/Yuruna.Host.psm1 lookup for each of the three
    host platforms, the -Global import (the driver must be callable from the
    caller's session, not just inside the module), the HostPlatform default via
    Get-HostPlatform, the -Force reload of a changed driver, the hard failure
    when a driver is missing (including an unknown host platform), the
    Test.VMUtility co-import, and the documented "importing this module alone
    gives the full Test.Host* surface" sibling contract.
    Throw-based assertions so the file runs under Pester 5+. Run: Invoke-Pester -Path test/modules/Test.HostBootstrap.Tests.ps1
#>

BeforeAll {
$here = Split-Path -Parent $PSCommandPath
Import-Module (Join-Path $here 'Test.HostBootstrap.psm1') -Force -DisableNameChecking

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

# One root for the suite; the temp repo trees under it are built in the
# Describe's BeforeAll and removed with it in AfterAll.
$script:bootRoot = New-YurunaTestTempDir -Prefix 'yuruna-hostbootstrap'

# Builds <Root>/host/<short-host>/modules/Yuruna.Host.psm1 -- the layout
# Initialize-YurunaHost searches -- spelled out literally rather than through
# Get-HostDriverPath, so the test is an independent oracle for the path contract.
# The stub exports a marker so a test can prove WHICH driver got imported and
# that it landed in the caller's session.
function New-HostDriverStub {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test fixture writer; touches only a temp dir removed in AfterAll.')]
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$HostPlatform,
        [Parameter(Mandatory)][string]$Marker
    )
    $shortHost = $HostPlatform -replace '^host\.', ''
    $folder    = Join-Path (Join-Path (Join-Path $Root 'host') $shortHost) 'modules'
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    $driverPath = Join-Path $folder 'Yuruna.Host.psm1'
    Set-Content -LiteralPath $driverPath -Value @(
        "function Get-YurunaHostStubMarker { return '$Marker' }",
        'Export-ModuleMember -Function Get-YurunaHostStubMarker'
    )
    return $driverPath
}

# Same idea for the Test.VMUtility co-import: <Root>/test/modules/Test.VMUtility.psm1.
function New-VMUtilityStub {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test fixture writer; touches only a temp dir removed in AfterAll.')]
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Marker
    )
    $folder = Join-Path (Join-Path $Root 'test') 'modules'
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    $stubPath = Join-Path $folder 'Test.VMUtility.psm1'
    Set-Content -LiteralPath $stubPath -Value @(
        "function Get-YurunaVMUtilityStubMarker { return '$Marker' }",
        'Export-ModuleMember -Function Get-YurunaVMUtilityStubMarker'
    )
    return $stubPath
}

function Get-ThrownMessage {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][scriptblock]$Action)
    try { & $Action | Out-Null } catch { return "$($_.Exception.Message)" }
    return ''
}

}

Describe 'Initialize-YurunaHost' {

    BeforeAll {
        New-Item -ItemType Directory -Path $script:bootRoot -Force | Out-Null
    }

    AfterAll {
        Remove-Module -Name 'Yuruna.Host' -Force -ErrorAction SilentlyContinue
        Remove-YurunaTestTempDir $script:bootRoot
    }

    Context 'driver resolution and import' {

        It 'imports host/<shortHost>/modules/Yuruna.Host.psm1 and returns its path' -TestCases @(
            @{ hostPlatform = 'host.windows.hyper-v'; shortHost = 'windows.hyper-v' }
            @{ hostPlatform = 'host.ubuntu.kvm';      shortHost = 'ubuntu.kvm' }
            @{ hostPlatform = 'host.macos.utm';       shortHost = 'macos.utm' }
        ) {
            param($hostPlatform, $shortHost)
            $repoRoot = Join-Path $script:bootRoot ("repo-" + ($shortHost -replace '\.', '-'))
            $expected = New-HostDriverStub -Root $repoRoot -HostPlatform $hostPlatform -Marker "driver-$shortHost"

            $returned = Initialize-YurunaHost -RepoRoot $repoRoot -HostPlatform $hostPlatform

            Assert-True (Test-Path -LiteralPath $returned) "the returned path must be the driver that was imported"
            Assert-Equal -Expected (Resolve-Path -LiteralPath $expected).Path -Actual (Resolve-Path -LiteralPath $returned).Path `
                -Because 'the driver lives under host/<shortHost>/modules, keyed off the HostPlatform with the "host." prefix stripped'
            Assert-Equal -Expected "driver-$shortHost" -Actual (Get-YurunaHostStubMarker) `
                -Because 'the driver is imported -Global: every test/ caller must resolve the contract without a HostPlatform branch'
        }

        It 'defaults HostPlatform to Get-HostPlatform when the parameter is omitted' {
            $currentHost = Get-HostPlatform
            Assert-True ([bool]$currentHost) 'Get-HostPlatform must identify this platform, or the default is meaningless'

            $repoRoot = Join-Path $script:bootRoot 'repo-default-hostplatform'
            $expected = New-HostDriverStub -Root $repoRoot -HostPlatform $currentHost -Marker 'driver-from-default'

            $returned = Initialize-YurunaHost -RepoRoot $repoRoot

            Assert-Equal -Expected (Resolve-Path -LiteralPath $expected).Path -Actual (Resolve-Path -LiteralPath $returned).Path
            Assert-Equal -Expected 'driver-from-default' -Actual (Get-YurunaHostStubMarker)
        }

        It 'reloads the driver when the file has changed' {
            $repoRoot = Join-Path $script:bootRoot 'repo-reload'
            $null = New-HostDriverStub -Root $repoRoot -HostPlatform 'host.windows.hyper-v' -Marker 'driver-v1'
            $null = Initialize-YurunaHost -RepoRoot $repoRoot -HostPlatform 'host.windows.hyper-v'
            Assert-Equal -Expected 'driver-v1' -Actual (Get-YurunaHostStubMarker)

            $null = New-HostDriverStub -Root $repoRoot -HostPlatform 'host.windows.hyper-v' -Marker 'driver-v2'
            $null = Initialize-YurunaHost -RepoRoot $repoRoot -HostPlatform 'host.windows.hyper-v'
            Assert-Equal -Expected 'driver-v2' -Actual (Get-YurunaHostStubMarker) `
                -Because 'the -Force re-import is what makes the bootstrap idempotent AND edit-aware; a stale driver would silently keep running'
        }
    }

    Context 'missing driver' {

        It 'throws, naming the host platform and the path it searched, when the driver is absent' {
            $repoRoot = Join-Path $script:bootRoot 'repo-no-driver'
            New-Item -ItemType Directory -Path $repoRoot -Force | Out-Null

            $message = Get-ThrownMessage { Initialize-YurunaHost -RepoRoot $repoRoot -HostPlatform 'host.ubuntu.kvm' }

            Assert-True ($message -match 'Yuruna\.Host\.psm1 not found') 'a missing driver must fail loudly, not dispatch into nothing'
            Assert-True ($message -match 'host\.ubuntu\.kvm') 'the message names the host it looked for'
            Assert-True ($message -match 'ubuntu\.kvm') 'the message shows the path it searched, so the operator can see the layout it expected'
            Assert-True ($message -match 'Cannot dispatch host operations')
        }

        It 'throws for a host platform the repo has no folder for' {
            $repoRoot = Join-Path $script:bootRoot 'repo-unknown-host'
            New-Item -ItemType Directory -Path $repoRoot -Force | Out-Null

            $message = Get-ThrownMessage { Initialize-YurunaHost -RepoRoot $repoRoot -HostPlatform 'host.freebsd.bhyve' }

            Assert-True ($message -match 'host\.freebsd\.bhyve') 'an unsupported host fails at the driver lookup rather than importing some other host driver'
            Assert-True ($message -match 'freebsd\.bhyve') 'the derived folder appears in the message'
        }

        It 'stops a script that loads a driver which refuses to load' {
            $repoRoot = Join-Path $script:bootRoot 'repo-refused-driver'
            $driverPath = New-HostDriverStub -Root $repoRoot -HostPlatform 'host.ubuntu.kvm' -Marker 'driver-refused'
            Add-Content -LiteralPath $driverPath -Value "throw 'driver refused: 2 contract verb(s) missing'"
            # The runner's shape, in a process of its own: the inner runner loads
            # the driver at its top level with no try around the call. A module
            # that throws while it loads stops its caller only when a try is
            # somewhere on the call stack, and every Pester test runs inside
            # one, so the call is made outside Pester.
            $entry = Join-Path $repoRoot 'load-driver.ps1'
            Set-Content -LiteralPath $entry -Value @(
                "Import-Module '$((Join-Path $here 'Test.HostBootstrap.psm1') -replace "'", "''")' -DisableNameChecking"
                "[void](Initialize-YurunaHost -RepoRoot '$($repoRoot -replace "'", "''")' -HostPlatform 'host.ubuntu.kvm')"
                "Write-Output 'continued past the driver load'"
            )
            $run = Invoke-BoundedNativeCommand -FilePath (Get-PwshApplicationPath) -TimeoutSeconds 120 `
                -ArgumentList @('-NoProfile', '-NonInteractive', '-File', $entry)

            Assert-True (Test-BoundedNativeResultComplete -Result $run) "the child must finish inside its cap: $($run | ConvertTo-Json -Compress)"
            Assert-True ($run.StdOut -notmatch 'continued past the driver load') `
                "a driver whose import throws, such as one missing contract verbs, must stop the script that loads it, not leave it running without a driver (stdout: $($run.StdOut))"
            Assert-True ($run.ExitCode -ne 0) 'the stopped script reports a failure'
            Assert-True ("$($run.StdOut)$($run.StdErr)" -match 'driver refused') 'the error names why the driver refused to load'
        }
    }

    Context 'sibling surface' {

        # Documented contract: importing Test.HostBootstrap alone must give a
        # caller the whole Test.Host* surface, because the module pulls in the
        # detection / condition / git siblings with -Global.
        It 'lands the Test.Host* siblings in the caller session' -TestCases @(
            @{ name = 'Get-HostPlatform' }
            @{ name = 'Get-HostDriverPath' }
            @{ name = 'Get-TestVMName' }
            @{ name = 'Test-GuestFolder' }
            @{ name = 'Assert-HostConditionSet' }
            @{ name = 'Invoke-GitPull' }
            @{ name = 'Update-ProjectClone' }
        ) {
            param($name)
            $cmd = Get-Command -Name $name -ErrorAction SilentlyContinue
            Assert-True ([bool]$cmd) "importing Test.HostBootstrap alone must make '$name' resolvable"
            Assert-True ($cmd.ModuleName -like 'Test.Host*') "'$name' resolved to '$($cmd.ModuleName)', which is not a Test.Host* sibling"
        }
    }

    # Ordered last: it evicts the real Test.VMUtility to exercise the
    # not-yet-loaded branch, and restores it afterwards.
    Context 'Test.VMUtility co-import' {

        BeforeAll {
            $vmUtilRepo = Join-Path $script:bootRoot 'repo-vmutility'
            $null = New-HostDriverStub -Root $vmUtilRepo -HostPlatform 'host.windows.hyper-v' -Marker 'driver-with-vmutility'
            $null = New-VMUtilityStub  -Root $vmUtilRepo -Marker 'vmutility-stub'
            Remove-Module -Name 'Test.VMUtility' -Force -ErrorAction SilentlyContinue
        }

        AfterAll {
            Remove-Module -Name 'Test.VMUtility' -Force -ErrorAction SilentlyContinue
            Import-Module (Join-Path $here 'Test.VMUtility.psm1') -Global -Force -DisableNameChecking -ErrorAction SilentlyContinue
        }

        It 'imports test/modules/Test.VMUtility.psm1 from the repo root alongside the driver when it is not already loaded' {
            Assert-True (-not (Get-Module -Name 'Test.VMUtility')) 'precondition: the not-loaded branch is the one under test'

            $null = Initialize-YurunaHost -RepoRoot $vmUtilRepo -HostPlatform 'host.windows.hyper-v'

            Assert-True ([bool](Get-Module -Name 'Test.VMUtility')) `
                'the host-agnostic helpers (Wait-VMRunning, ...) must arrive with the driver, or the first New-YurunaVM step dies on a missing command'
            Assert-Equal -Expected 'vmutility-stub' -Actual (Get-YurunaVMUtilityStubMarker) `
                -Because 'Test.VMUtility is imported -Global too, so the runner session resolves it directly'
        }
    }
}
