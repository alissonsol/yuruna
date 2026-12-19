<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42cd7138-d97b-403f-ac2c-bb0672057fb5
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna lab Syzygy service VM pester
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

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'Test.Syzygy.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot 'Test.Lab.psm1') -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot 'Test.Assert.psm1') -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Configuration.psm1') -DisableNameChecking
}

Describe 'Syzygy storage deployment record' {
    BeforeEach {
        $script:savedStorageEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $script:storageRepo = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:YURUNA_RUNTIME_DIR = Join-Path $script:storageRepo 'runtime'
        [void][IO.Directory]::CreateDirectory((Join-Path $script:storageRepo 'config/current'))
        $script:storageConfig = Join-Path $script:storageRepo 'config/current/test.config.yml'
    }
    AfterEach { Restore-YurunaTestEnvironment -Saved $script:savedStorageEnvironment }

    It 'tracks the local backing parent even when both guest share paths stay the same' {
        $config = @'
networkStorage:
  labFolder: "syzygy/custom"
  labStorageRoot: "/storage/previous"
  poolStorageNetworkPath: "//ypool-nas/yuruna.pool"
  stashStorageNetworkPath: "//ystash-nas/yuruna.stash"
'@
        Set-Content -LiteralPath $script:storageConfig -Value $config
        $snapshot = Get-YurunaConfigContent -ID test-config -RepoRoot $script:storageRepo
        $deployed = Get-SyzygyStorageBinding -RepoRoot $script:storageRepo
        $deployed.Rebuild | Should -BeTrue
        $deployed.Recorded | Should -BeFalse
        Save-SyzygyStorageBinding -RepoRoot $script:storageRepo -Binding $deployed -Confirm:$false
        (Get-SyzygyStorageBinding -RepoRoot $script:storageRepo).Rebuild | Should -BeFalse

        Set-Content -LiteralPath $script:storageConfig -Value $config.Replace('/storage/previous', '/storage/new')
        $changed = Get-SyzygyStorageBinding -RepoRoot $script:storageRepo
        $changed.Rebuild | Should -BeTrue
        $changed.Recorded | Should -BeTrue
        (Get-SyzygyStorageBinding -RepoRoot $script:storageRepo -Config $snapshot).Rebuild | Should -BeFalse
        Save-SyzygyStorageBinding -RepoRoot $script:storageRepo -Binding $deployed -Confirm:$false 3>$null
        Get-Content -LiteralPath $changed.Path -Raw | Should -BeExactly $deployed.Fingerprint
    }

    It 'derives the Syzygy tag from the persisted identity of the host' {
        $null = [IO.Directory]::CreateDirectory($env:YURUNA_RUNTIME_DIR)
        $identity = Join-Path $env:YURUNA_RUNTIME_DIR 'host.uuid'
        [IO.File]::WriteAllText($identity, '4201234567894abc8def0123456789ab')
        Get-YurunaSyzygyHostTag | Should -BeExactly '05904565eca9c6806340d3a1a42b6cb6d48e1ad015406a15ada2051533842f9a'
        [IO.File]::WriteAllText($identity, '4201234567894abc8def0123456789ac')
        Get-YurunaSyzygyHostTag | Should -BeExactly '5eb4b3344c61e7d5765e59c2c90dde48c30d27837b0f6b091cb9c89c91b4713d'
    }

    It 'changes the download-agent binding when the image storage or limit changes' {
        $config = @'
networkStorage:
  labFolder: syzygy/ubuntu
  poolStorageNetworkPath: //ypool-nas/work/syzygy/ubuntu/yuruna.pool
  stashStorageNetworkPath: //ystash-nas/work/syzygy/ubuntu/yuruna.stash
  imageStorageNetworkPath: //images-nas/work/yuruna.images
  imageStorageSmbAccount: backup
  downloadHeadStartSeconds: 10800
'@
        [IO.File]::WriteAllText($script:storageConfig, $config)
        $lab = Get-SyzygyStorageBinding -RepoRoot $script:storageRepo
        $images = Get-SyzygyStorageBinding -RepoRoot $script:storageRepo -Images
        $images.Path | Should -Not -Be $lab.Path
        Save-SyzygyStorageBinding -RepoRoot $script:storageRepo -Binding $lab -Confirm:$false
        Save-SyzygyStorageBinding -RepoRoot $script:storageRepo -Binding $images -Confirm:$false
        (Get-SyzygyStorageBinding -RepoRoot $script:storageRepo -Images).Rebuild | Should -BeFalse
        [IO.File]::WriteAllText($script:storageConfig, $config.Replace('10800', '900'))
        (Get-SyzygyStorageBinding -RepoRoot $script:storageRepo -Images).Rebuild | Should -BeTrue
        (Get-SyzygyStorageBinding -RepoRoot $script:storageRepo).Rebuild | Should -BeFalse
    }

    It 'leaves the existing host workflow alone while a legacy lab keeps its settings' {
        Set-Content -LiteralPath $script:storageConfig -Value @'
networkStorage:
  poolStorageNetworkPath: "//ypool-nas/work/yuruna.pool"
  stashStorageNetworkPath: "//ystash-nas/work/yuruna.stash"
'@
        Get-SyzygyStorageBinding -RepoRoot $script:storageRepo | Should -BeNullOrEmpty
        Test-Path -LiteralPath $env:YURUNA_RUNTIME_DIR | Should -BeFalse
    }
}

Describe 'Recorded Syzygy service VM stop targets' {
    It 'selects only recorded Syzygy names that match their service' {
        Mock -ModuleName Test.Syzygy Get-YurunaServiceVMIdentitySet {
            @{ Rows = @(
                @{ Key = 'stash'; VMName = 'yuruna-stash-ab'; HostingMode = 'vm' }
                @{ Key = 'caching-proxy'; VMName = 'yuruna-caching-proxy-159'; HostingMode = 'vm' }
                @{ Key = 'download-agent'; VMName = 'my-download-agent'; HostingMode = 'vm' }
                @{ Key = 'pool-control'; VMName = 'yuruna-stash-42'; HostingMode = 'vm' }
            ) }
        }
        $targets = @(Get-SyzygyServiceVMStopTarget -RepoRoot $TestDrive)
        $targets.Key -join ',' | Should -BeExactly 'download-agent,pool-control,stash,caching-proxy'
        $targets.VMName -join ',' | Should -BeExactly ',,yuruna-stash-ab,yuruna-caching-proxy-159'
    }
}

Describe 'Active Syzygy service VMs' {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot 'Test.HostContract.psm1') -Global -DisableNameChecking
        function global:Get-VMName { throw 'The fixture must mock VM inventory.' }
    }
    AfterAll { Remove-Item -LiteralPath Function:/Get-VMName }
    BeforeEach {
        Mock -ModuleName Test.Syzygy Initialize-YurunaHost { }
        Mock -ModuleName Test.Syzygy Get-VMName {
            'yuruna-caching-proxy-a1', 'yuruna-stash-159', 'test-vm', 'yuruna-stash-101',
                'yuruna-download-agent-102', 'yuruna-pool-control-42', 'yuruna-stash-service'
        }
        Mock -ModuleName Test.Syzygy Get-VMPlatformState {
            $states = @{
                'yuruna-caching-proxy-a1'  = 'started'
                'yuruna-stash-159'         = 'paused'
                'yuruna-stash-101'         = 'running'
                'yuruna-download-agent-102' = 'stopped'
                'yuruna-pool-control-42'   = 'in shutdown'
            }
            if (-not $states.ContainsKey($VMName)) { throw "Unexpected state query for '$VMName'." }
            @{ state = $states[$VMName] }
        }
    }

    It 'finds active guests by registered names in reverse service order' {
        $active = @(Get-SyzygyActiveServiceVM -RepoRoot $TestDrive -HostPlatform 'host.macos.utm')
        $active.VMName -join ',' | Should -BeExactly 'yuruna-pool-control-42,yuruna-stash-101,yuruna-stash-159,yuruna-caching-proxy-a1'
        $active.StopScript -join ',' | Should -BeExactly 'Stop-PoolControlVM.ps1,Stop-StashVM.ps1,Stop-StashVM.ps1,Stop-CacheVM.ps1'
    }

    It 'refuses when the provider cannot list registered guests' {
        Mock -ModuleName Test.Syzygy Get-VMName { throw 'fixture provider offline' }
        { Get-SyzygyActiveServiceVM -RepoRoot $TestDrive -HostPlatform 'host.macos.utm' } | Should -Throw '*fixture provider offline*'
    }

    It 'refuses when a matching guest has unknown state' {
        Mock -ModuleName Test.Syzygy Get-VMPlatformState { @{ state = 'unknown'; reason = 'fixture timeout' } } `
            -ParameterFilter { $VMName -eq 'yuruna-pool-control-42' }
        { Get-SyzygyActiveServiceVM -RepoRoot $TestDrive -HostPlatform 'host.macos.utm' } | Should -Throw '*yuruna-pool-control-42*fixture timeout*'
    }

    It 'recognizes a catalog role in the deployment record and a blocked libvirt inventory' {
        Mock -ModuleName Test.Syzygy Get-YurunaServiceVMIdentitySet {
            @{ Rows = @(@{ Key = 'fixture'; VMName = 'yuruna-fixture-42'; HostingMode = 'vm' }) }
        }
        Mock -ModuleName Test.Syzygy Get-VMName { 'yuruna-fixture-42', 'yuruna-fixture-ABC', 'yuruna-fixture-12345' }
        Mock -ModuleName Test.Syzygy Get-VMPlatformState { @{ state = 'blocked' } } `
            -ParameterFilter { $VMName -ceq 'yuruna-fixture-42' }

        InModuleScope Test.Syzygy { $script:SyzygyStopScripts['fixture'] = 'Stop-FixtureServiceVM.ps1' }
        try {
            $recorded = Get-SyzygyServiceVMStopTarget -RepoRoot $TestDrive | Where-Object Key -eq 'fixture'
            $recorded.VMName | Should -BeExactly 'yuruna-fixture-42'
            $active = @(Get-SyzygyActiveServiceVM -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm')
            $active | Should -HaveCount 1
            $active[0].VMName | Should -BeExactly 'yuruna-fixture-42'
            $active[0].StopScript | Should -BeExactly $recorded.StopScript
        } finally { InModuleScope Test.Syzygy { $script:SyzygyStopScripts.Remove('fixture') } }
    }
}

Describe 'Shared Syzygy VM shutdown' {
    BeforeEach {
        $script:stopRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $services = Join-Path $script:stopRoot 'operate/service'
        [void][IO.Directory]::CreateDirectory($services)
        $script:stopCalls = Join-Path $services 'stopped.txt'
        $script:targets = @(
            [pscustomobject]@{ Key = 'stash'; VMName = 'yuruna-stash-155'; StopScript = 'Stop-StashVM.ps1' }
            [pscustomobject]@{ Key = 'caching-proxy'; VMName = 'yuruna-caching-proxy-42'; StopScript = 'Stop-CacheVM.ps1' }
        )
        $child = @'
[CmdletBinding(SupportsShouldProcess)]
param([string]$VMName)
Add-Content -LiteralPath (Join-Path $PSScriptRoot 'stopped.txt') -Value "$VMName|$($PSBoundParameters['Confirm'])"
if ($VMName -eq 'yuruna-stash-155' -and (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'fail')) ) { exit 7 }
exit 0
'@
        foreach ($target in $script:targets) { Set-Content -LiteralPath (Join-Path $services $target.StopScript) -Value $child }
    }

    It 'executes the approved targets in order with the forwarded confirmation preference' {
        Remove-SyzygyServiceVM -RepoRoot $script:stopRoot -Target $script:targets -StopParameters @{ Confirm = $false }
        (Get-Content -LiteralPath $script:stopCalls) -join ',' | Should -BeExactly 'yuruna-stash-155|False,yuruna-caching-proxy-42|False'
    }

    It 'reports a failed stop even when the later service stops successfully' {
        Set-Content -LiteralPath (Join-Path $script:stopRoot 'operate/service/fail') -Value ''
        { Remove-SyzygyServiceVM -RepoRoot $script:stopRoot -Target $script:targets -StopParameters @{ Confirm = $false } } |
            Should -Throw '*yuruna-stash-155*'
        (Get-Content -LiteralPath $script:stopCalls) -join ',' | Should -BeExactly 'yuruna-stash-155|False,yuruna-caching-proxy-42|False'
    }
}

Describe 'Syzygy host service shutdown' {
    BeforeEach {
        $script:savedHostEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $script:hostRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $services = Join-Path $script:hostRoot 'operate/service'
        $env:YURUNA_RUNTIME_DIR = Join-Path $script:hostRoot 'runtime'
        [void][IO.Directory]::CreateDirectory($services)
        [void][IO.Directory]::CreateDirectory($env:YURUNA_RUNTIME_DIR)
        $script:hostCalls = Join-Path $services 'stopped.txt'
        $script:beaconLock = Join-Path $env:YURUNA_RUNTIME_DIR 'hostaddress.beacon.lock'
        [IO.File]::WriteAllText($script:beaconLock, '')
        # Each stand-in records its name and forwarded preferences; the status
        # stop removes server.pid as the real one does once its process ends.
        $child = @'
[CmdletBinding(SupportsShouldProcess)]
param()
$name = [IO.Path]::GetFileNameWithoutExtension($PSCommandPath)
[IO.File]::AppendAllText((Join-Path $PSScriptRoot 'stopped.txt'), "$name|$($PSBoundParameters['Confirm'])|$([bool]$WhatIfPreference)`n")
if (Test-Path -LiteralPath (Join-Path $PSScriptRoot "$name.fail")) { exit 3 }
if ($name -eq 'Stop-HostService' -and -not $WhatIfPreference) {
    Remove-Item -LiteralPath (Join-Path $env:YURUNA_RUNTIME_DIR 'server.pid') -ErrorAction SilentlyContinue
}
'@
        foreach ($name in 'Stop-ConfigurationService', 'Stop-SyzygyService', 'Stop-HostService') {
            Set-Content -LiteralPath (Join-Path $services "$name.ps1") -Value $child
        }
        Set-Content -LiteralPath (Join-Path $env:YURUNA_RUNTIME_DIR 'server.pid') -Value '4242'
    }
    AfterEach { Restore-YurunaTestEnvironment -Saved $script:savedHostEnvironment }

    It 'stops the configuration service, then the Syzygy and host services, and returns once the beacon lock is free' {
        $warnings = $null
        Stop-SyzygyLocalService -RepoRoot $script:hostRoot -StopParameters @{ Confirm = $false } -BeaconWaitSeconds 30 -WarningVariable warnings -WarningAction SilentlyContinue
        (Get-Content -LiteralPath $script:hostCalls) -join ',' | Should -BeExactly 'Stop-ConfigurationService|False|False,Stop-SyzygyService|False|False,Stop-HostService|False|False'
        $warnings | Should -BeNullOrEmpty
    }

    It 'still stops the Syzygy and host services when the configuration service stop fails, and reports the failure' {
        Set-Content -LiteralPath (Join-Path $script:hostRoot 'operate/service/Stop-ConfigurationService.fail') -Value ''
        { Stop-SyzygyLocalService -RepoRoot $script:hostRoot -StopParameters @{ Confirm = $false } } | Should -Throw '*host configuration service*'
        (Get-Content -LiteralPath $script:hostCalls) -join ',' | Should -BeExactly 'Stop-ConfigurationService|False|False,Stop-SyzygyService|False|False,Stop-HostService|False|False'
    }

    It 'warns, naming the lock, when the beacon outlives the bounded wait' {
        $held = [IO.File]::Open($script:beaconLock, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $warnings = $null
            Stop-SyzygyLocalService -RepoRoot $script:hostRoot -StopParameters @{ Confirm = $false } -BeaconWaitSeconds 1 -WarningVariable warnings -WarningAction SilentlyContinue
        } finally { $held.Dispose() }
        $warnings | Should -HaveCount 1
        [string]$warnings[0] | Should -BeLike "*$script:beaconLock*Start-HostAddressBeacon.ps1*"
    }

    It 'previews every stop and does not wait for a beacon' {
        $held = [IO.File]::Open($script:beaconLock, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $warnings = $null
            $elapsed = Measure-Command {
                Stop-SyzygyLocalService -RepoRoot $script:hostRoot -StopParameters @{ WhatIf = $true; Confirm = $false } -BeaconWaitSeconds 30 -WarningVariable warnings -WarningAction SilentlyContinue
            }
        } finally { $held.Dispose() }
        (Get-Content -LiteralPath $script:hostCalls) -join ',' | Should -BeExactly 'Stop-ConfigurationService|False|True,Stop-SyzygyService|False|True,Stop-HostService|False|True'
        $warnings | Should -BeNullOrEmpty
        $elapsed.TotalSeconds | Should -BeLessThan 10
    }
}

Describe 'Syzygy service VM names' {
    BeforeEach {
        $script:hostArguments = @{ RepoRoot = $TestDrive; HostPlatform = 'host.ubuntu.kvm' }
        Mock -ModuleName Test.Syzygy Get-SyzygyPrimaryIP { '192.168.7.159' }
        Mock -ModuleName Test.Syzygy Get-SyzygyInterfaceIP { throw 'Interface lookup was unexpected' }
    }

    It 'uses the same final IPv4 octet for all four service names' {
        $names = Get-SyzygyServiceVMName @hostArguments
        $names.Count | Should -Be 4
        $names['caching-proxy'] | Should -BeExactly 'yuruna-caching-proxy-159'
        $names['stash'] | Should -BeExactly 'yuruna-stash-159'
        $names['pool-control'] | Should -BeExactly 'yuruna-pool-control-159'
        $names['download-agent'] | Should -BeExactly 'yuruna-download-agent-159'
        Should -Invoke -ModuleName Test.Syzygy Get-SyzygyPrimaryIP -Exactly -Times 1 -ParameterFilter {
            $RepoRoot -eq $TestDrive -and $HostPlatform -eq 'host.ubuntu.kvm'
        }
        Should -Invoke -ModuleName Test.Syzygy Get-SyzygyInterfaceIP -Exactly -Times 0
    }

    It 'uses a new suffix when the host obtains a different IPv4 address' {
        (Get-SyzygyServiceVMName @hostArguments)['stash'] | Should -BeExactly 'yuruna-stash-159'
        Mock -ModuleName Test.Syzygy Get-SyzygyPrimaryIP { '192.168.8.0' }
        (Get-SyzygyServiceVMName @hostArguments)['stash'] | Should -BeExactly 'yuruna-stash-0'
    }

    It 'uses the last IPv6 hextet from <Address> when the host is IPv6-only' -ForEach @(
        @{ Address = '2001:db8::00B4%12'; Suffix = 'b4' }
        @{ Address = '2001:db8:3::'; Suffix = '0' }
    ) {
        Mock -ModuleName Test.Syzygy Get-SyzygyPrimaryIP { '169.254.1.42' }
        Mock -ModuleName Test.Syzygy Get-SyzygyInterfaceIP {
            [Net.IPAddress]'::1'
            [Net.IPAddress]'fe80::42%12'
            [Net.IPAddress]$Address
        }
        (Get-SyzygyServiceVMName @hostArguments)['stash'] | Should -BeExactly "yuruna-stash-$Suffix"
    }

    It 'prefers a usable interface IPv4 address when the driver has no candidate' {
        Mock -ModuleName Test.Syzygy Get-SyzygyPrimaryIP { $null }
        Mock -ModuleName Test.Syzygy Get-SyzygyInterfaceIP {
            [Net.IPAddress]'2001:db8::ab'
            [Net.IPAddress]'192.168.7.42'
        }
        (Get-SyzygyServiceVMName @hostArguments)['stash'] | Should -BeExactly 'yuruna-stash-42'
    }

    It 'reports how to recover when no usable host address exists' {
        Mock -ModuleName Test.Syzygy Get-SyzygyPrimaryIP { '127.0.0.1' }
        Mock -ModuleName Test.Syzygy Get-SyzygyInterfaceIP {
            [Net.IPAddress]'::'
            [Net.IPAddress]'169.254.11.22'
            [Net.IPAddress]'fe80::42%12'
        }
        { Get-SyzygyServiceVMName @hostArguments } | Should -Throw '*Connect this host to the lab network*'
    }

    It 'names the <HostPlatform> Syzygy with its host platform word and the VM name suffix' -ForEach @(
        @{ HostPlatform = 'host.macos.utm'; Expected = 'syzygy-macos-159' }
        @{ HostPlatform = 'host.windows.hyper-v'; Expected = 'syzygy-windows-159' }
        @{ HostPlatform = 'host.ubuntu.kvm'; Expected = 'syzygy-ubuntu-159' }
    ) {
        $name = Get-SyzygyName -RepoRoot $TestDrive -HostPlatform $HostPlatform
        $name | Should -BeExactly $Expected
        $suffix = (Get-SyzygyServiceVMName -RepoRoot $TestDrive -HostPlatform $HostPlatform)['pool-control'] -replace '^yuruna-pool-control-', ''
        $name | Should -BeLikeExactly "*-$suffix"
    }

    It 'names an IPv6-only Syzygy with the hexadecimal suffix' {
        Mock -ModuleName Test.Syzygy Get-SyzygyPrimaryIP { '2001:db8::1a2b' }
        Get-SyzygyName @hostArguments | Should -BeExactly 'syzygy-ubuntu-1a2b'
    }

    It 'refuses a host platform that has no Syzygy name' {
        { Get-SyzygyName -RepoRoot $TestDrive -HostPlatform 'host.unknown' } | Should -Throw "*host platform 'host.unknown'*"
    }
}

Describe 'Syzygy start UTM network mode' {
    BeforeAll {
        $script:StartFixture = Join-Path $TestDrive 'start-fixture'
        $repo = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
        foreach ($directory in 'framework/automation', 'operate/lab', 'framework/runner/modules', 'operate/pool', 'operate/service') {
            $null = New-Item -ItemType Directory -Path (Join-Path $script:StartFixture $directory) -Force
        }
        Copy-Item (Join-Path $repo 'operate/lab/Start-Syzygy.ps1') (Join-Path $script:StartFixture 'operate/lab')
        Set-Content (Join-Path $script:StartFixture 'framework/automation/Yuruna.Common.psm1') 'function Test-AdministratorAccess { $true }'
        # The environment fallback serves a start launched with -File, which no caller can
        # hand a global variable.
        Set-Content (Join-Path $script:StartFixture 'framework/runner/modules/Test.HostDetection.psm1') 'function Get-HostPlatform { if ($global:SyzygyFixtureHostPlatform) { $global:SyzygyFixtureHostPlatform } else { $env:SYZYGY_FIXTURE_HOST_PLATFORM } }'
        Set-Content (Join-Path $script:StartFixture 'framework/runner/modules/Test.LabStorageSetup.psm1') @'
function Initialize-SyzygyConfiguration { $true }
function Test-YurunaCanPrompt { $false }
function Confirm-LabServiceStorage { Write-Host 'storage-check'; $true }
'@
        Set-Content (Join-Path $script:StartFixture 'framework/runner/modules/Test.Syzygy.psm1') @'
function Get-SyzygyServiceVMName { @{ 'caching-proxy' = 'cache'; stash = 'stash'; 'pool-control' = 'pool'; 'download-agent' = 'download' } }
function Get-SyzygyServiceVMStopTarget { if ($env:SYZYGY_FIXTURE_RETIRE) { [pscustomobject]@{ Key = 'stash'; VMName = 'old-stash'; StopScript = 'Stop-FixtureServiceVM.ps1' } } }
function Get-SyzygyStorageBinding {}
function Get-SyzygyName { param([string]$RepoRoot, [string]$HostPlatform) "syzygy-$($HostPlatform.Split('.')[1])-7" }
function Confirm-SyzygyGitHubToken { param([string]$RepoRoot) $false }
'@
        Set-Content (Join-Path $script:StartFixture 'framework/runner/modules/Test.CachingProxy.psm1') @'
function Get-CachingProxyStateIP { '192.0.2.7' }
function Set-CachingProxyGitMirrorEnrollment {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$ConfigPath, [string]$ProxyIP)
    $true
}
'@
        Set-Content (Join-Path $script:StartFixture 'framework/automation/Yuruna.Configuration.psm1') @'
function Get-YurunaConfigPath { param([string]$ID, [string]$RepoRoot) Join-Path $RepoRoot 'config/current/test.config.yml' }
function Get-YurunaConfigContent { param([string]$ID, [string]$RepoRoot, [string]$Path, [switch]$NoCache) @{ pool = @{ configurationRepositoryUrl = "$env:SYZYGY_FIXTURE_CONFIGURATION_GIT_URL" } } }
'@
        Set-Content (Join-Path $script:StartFixture 'framework/runner/modules/Test.PoolStorage.psm1') @'
function Get-YurunaPoolStorageConfig {
    [CmdletBinding()]
    param($Config)
    if (-not $env:SYZYGY_FIXTURE_NO_POOL_PATH) { [pscustomobject]@{ LocalPath = '/fixture/pool'; NetworkPath = '//nas/work/lab/yuruna.pool' } }
}
function Connect-YurunaPoolStorage {
    [CmdletBinding(SupportsShouldProcess)]
    param($Config)
    # A warning, so the marker reaches the merged output without becoming
    # part of the value the caller tests.
    Write-Warning "connect=$($Config.LocalPath)"
    -not $env:SYZYGY_FIXTURE_POOL_UNMOUNTED
}
function Repair-YurunaPoolStorageMount {
    [CmdletBinding(SupportsShouldProcess)]
    param($Config)
    Write-Information "pool-refresh=$($Config.LocalPath)|$($Config.NetworkPath)" -InformationAction Continue
    if ($global:SyzygyFixturePoolLock) { throw 'The failed attempt still holds its clone lock.' }
    if ($env:SYZYGY_FIXTURE_POOL_REFRESH_BLOCKED) { return @{ Ok = $false; Detail = 'the mount is in use by runner' } }
    return @{ Ok = $true; Detail = '' }
}
function Format-YurunaOperatorMessage {
    param($Key, $Arguments)
    "$Key $($Arguments.Values -join ' ')"
}
# Indexes the config it is given, so a caller passing anything but its own
# parsed config fails under the fixture's stop-on-error preference.
function Test-PoolStorageLabFolderLocation {
    param([string]$Location, $Config)
    $Config.pool.configurationRepositoryUrl.Contains($Location) -and $Location -notlike '*/outside/*'
}
'@
        # Like the real New-Pool, the stand-in holds its admin clone's lock file open beside
        # the clone until Unlock-YurunaPoolConfigurationClone releases it, so on Windows the
        # file can be removed only after that release.
        Set-Content (Join-Path $script:StartFixture 'operate/pool/New-Pool.ps1') @'
param([string]$PoolID, [switch]$IfMissing, [string]$ConfigurationGitUrl, [string]$ConfigurationDir)
"new-pool=$PoolID|$IfMissing|$($ConfigurationGitUrl.Replace('\', '/'))"
if ($ConfigurationDir) {
    $null = New-Item -ItemType Directory -Force -Path $ConfigurationDir
    $global:SyzygyFixturePoolLock = [IO.File]::Open("$ConfigurationDir.lock", 'OpenOrCreate', 'ReadWrite', 'None')
    "pool-clone=$ConfigurationDir"
}
function global:Unlock-YurunaPoolConfigurationClone {
    param([switch]$All)
    if ($global:SyzygyFixturePoolLock) { $global:SyzygyFixturePoolLock.Dispose(); $global:SyzygyFixturePoolLock = $null }
    "pool-unlock=$All"
}
if ($env:SYZYGY_FIXTURE_POOL_THROWS) { throw 'fixture-new-pool-throw' }
if ($env:SYZYGY_FIXTURE_POOL_ERROR) { Write-Error 'fixture-new-pool-error' -ErrorAction Continue; exit 1 }
if ($env:SYZYGY_FIXTURE_POOL_FAILS) { exit 1 }
$global:SyzygyFixturePoolAttempts++
if ($env:SYZYGY_FIXTURE_POOL_STALE -in 'always', 'other' -or
    ($env:SYZYGY_FIXTURE_POOL_STALE -eq 'once' -and $global:SyzygyFixturePoolAttempts -eq 1)) {
    # The recovery check matches the exact path passed to Git, including native separators.
    $store = $ConfigurationGitUrl
    if ($env:SYZYGY_FIXTURE_POOL_STALE -eq 'other') { $store += '.other' }
    Write-Error "git init --bare failed for '$store' (exit 128). fatal: cannot mkdir ${store}: Stale file handle" -ErrorAction Continue
    exit 1
}
'@
        Set-Content (Join-Path $script:StartFixture 'operate/service/Start-SyzygyService.ps1') 'param()'
        Set-Content (Join-Path $script:StartFixture 'operate/service/Stop-FixtureServiceVM.ps1') @'
param([string]$VMName)
"retire=$VMName"
if ($env:SYZYGY_FIXTURE_RETIRE -eq 'throw') { throw 'fixture-retire-throw' }
if ($env:SYZYGY_FIXTURE_RETIRE -eq 'bare') { Write-Error 'fixture-retire-bare'; exit 1 }
'@

        # A bare Write-Error is what a hosted script under the caller's Stop preference
        # turns into a terminating error; the refusal form is the non-terminating one.
        foreach ($service in 'Cache', 'Stash', 'PoolControl', 'DownloadAgent') {
            Set-Content (Join-Path $script:StartFixture "operate/service/Start-${service}VM.ps1") @'
param([string]$VMName)
if ($args -contains '-UtmNetworkMode') { throw 'A child received the wrapper parameter.' }
"$VMName=$env:YURUNA_UTM_SERVICE_NETWORK_MODE"
if ($args -contains 'fixture-start-failure') { throw 'fixture-start-failure' }
if ($VMName -eq 'cache' -and $env:SYZYGY_FIXTURE_SET_PREFERENCES) {
    $global:InformationPreference = 'Continue'
    $global:ProgressPreference = 'SilentlyContinue'
}
if ($env:SYZYGY_FIXTURE_THROW_SERVICE -eq $VMName) { throw "fixture-$VMName-throw" }
if ($env:SYZYGY_FIXTURE_BARE_SERVICE -eq $VMName) { Write-Error "fixture-$VMName-bare"; exit 1 }
if ($env:SYZYGY_FIXTURE_REFUSE_SERVICE -eq $VMName) { Write-Error "fixture-$VMName-refused" -ErrorAction Continue; exit 1 }
'@
        }
        $script:PreferenceHarness = Join-Path $script:StartFixture 'verify-preferences.ps1'
        Set-Content $script:PreferenceHarness @'
param([switch]$Preview, [switch]$Confirmation)
$global:SyzygyFixtureHostPlatform = 'host.ubuntu.kvm'
$global:InformationPreference = 'SilentlyContinue'
$global:ProgressPreference = 'Continue'
& (Join-Path $PSScriptRoot 'operate/lab/Start-Syzygy.ps1') -WhatIf:$Preview -Confirm:$Confirmation 3>$null 6>$null
"information=$global:InformationPreference"
"progress=$global:ProgressPreference"
'@
        function Invoke-SyzygyFixture {
            param([hashtable]$Environment = @{}, [switch]$File)
            $saved = Save-YurunaTestEnvironment -Name (@($Environment.Keys) + 'SYZYGY_FIXTURE_HOST_PLATFORM')
            try {
                foreach ($name in $Environment.Keys) { Set-Item -LiteralPath "Env:$name" -Value $Environment[$name] }
                $env:SYZYGY_FIXTURE_HOST_PLATFORM = 'host.ubuntu.kvm'
                $output = if ($File) {
                    & ([Environment]::ProcessPath) -NoProfile -NonInteractive -File (Join-Path $script:StartFixture 'operate/lab/Start-Syzygy.ps1') 2>&1
                } else {
                    & ([Environment]::ProcessPath) -NoProfile -NonInteractive -Command $script:StartPoolRun 2>&1
                }
                return [pscustomobject]@{ Code = $LASTEXITCODE; Lines = @($output | ForEach-Object { "$_" -replace "`e\[[0-9;]*m", '' }) }
            } finally { Restore-YurunaTestEnvironment -Saved $saved }
        }
        $script:StartHarness = Join-Path $script:StartFixture 'verify.ps1'
        # A run without -WhatIf, with warnings merged into the output.
        $script:StartPoolRun = "`$global:SyzygyFixtureHostPlatform = 'host.ubuntu.kvm'; & '$(Join-Path $script:StartFixture 'operate/lab/Start-Syzygy.ps1')' 3>&1"
        Set-Content $script:StartHarness @'
param([string]$FixtureHostPlatform = 'host.macos.utm', [string]$InitialMode, [string]$RequestedMode, [switch]$FailStart)
$global:SyzygyFixtureHostPlatform = $FixtureHostPlatform
$env:YURUNA_UTM_SERVICE_NETWORK_MODE = if ($InitialMode) { $InitialMode } else { $null }
$arguments = @{ WhatIf = $true }
if ($PSBoundParameters.ContainsKey('RequestedMode')) { $arguments.UtmNetworkMode = $RequestedMode }
if ($FailStart) { $arguments.MacAddress = 'fixture-start-failure' }
try {
    & (Join-Path $PSScriptRoot 'operate/lab/Start-Syzygy.ps1') @arguments
    'completed'
} catch {
    "caught=$($_.Exception.Message)"
}
if (Test-Path Env:YURUNA_UTM_SERVICE_NETWORK_MODE) { "after=$env:YURUNA_UTM_SERVICE_NETWORK_MODE" }
else { 'after-unset' }
'@
    }

    It 'scopes the network mode to all four service starts when <Case>' -ForEach @(
        @{ Case = 'macOS has no override'; FixtureArguments = @{}; ExpectedMode = 'Bridged'; After = 'after-unset' }
        @{ Case = 'macOS has an unrecognized environment value'; FixtureArguments = @{ InitialMode = 'invalid' }; ExpectedMode = 'Bridged'; After = 'after=invalid' }
        @{ Case = 'macOS inherits Shared'; FixtureArguments = @{ InitialMode = 'Shared' }; ExpectedMode = 'Shared'; After = 'after=Shared' }
        @{ Case = 'macOS explicitly requests Bridged'; FixtureArguments = @{ InitialMode = 'Shared'; RequestedMode = 'Bridged' }; ExpectedMode = 'Bridged'; After = 'after=Shared' }
        @{ Case = 'macOS explicitly requests Shared'; FixtureArguments = @{ InitialMode = 'Bridged'; RequestedMode = 'Shared' }; ExpectedMode = 'Shared'; After = 'after=Bridged' }
        @{ Case = 'Ubuntu has no override'; FixtureArguments = @{ FixtureHostPlatform = 'host.ubuntu.kvm' }; ExpectedMode = ''; After = 'after-unset' }
        @{ Case = 'Windows has no override'; FixtureArguments = @{ FixtureHostPlatform = 'host.windows.hyper-v' }; ExpectedMode = ''; After = 'after-unset' }
    ) {
        $result = & ([Environment]::ProcessPath) -NoProfile -File $script:StartHarness @FixtureArguments
        foreach ($service in 'cache', 'stash', 'pool', 'download') {
            $result | Should -Contain "$service=$ExpectedMode"
        }
        $result | Should -Contain 'completed'
        $result | Should -Contain $After
    }

    It 'creates the Syzygy pool before pool-control starts' {
        $result = & ([Environment]::ProcessPath) -NoProfile -Command $script:StartPoolRun | ForEach-Object { "$_" }
        $result | Should -Contain 'new-pool=syzygy-ubuntu-7|True|/fixture/pool/pool-configuration.git'
        $connect = @($result | Where-Object { $_ -like '*connect=/fixture/pool*' })
        $connect | Should -HaveCount 1
        [array]::IndexOf(@($result), $connect[0]) |
            Should -BeLessThan ([array]::IndexOf(@($result), 'new-pool=syzygy-ubuntu-7|True|/fixture/pool/pool-configuration.git'))
        [array]::IndexOf(@($result), 'new-pool=syzygy-ubuntu-7|True|/fixture/pool/pool-configuration.git') |
            Should -BeLessThan ([array]::IndexOf(@($result), 'pool='))
    }

    It 'warns and still starts pool-control when <Case>' -ForEach @(
        @{ Case = 'the pool storage has no local path'; Variable = 'SYZYGY_FIXTURE_NO_POOL_PATH'; Warning = '*no local path*' }
        @{ Case = 'the pool cannot be created'; Variable = 'SYZYGY_FIXTURE_POOL_FAILS'; Warning = '*could not be created*' }
        @{ Case = 'the pool storage does not map its share'; Variable = 'SYZYGY_FIXTURE_POOL_UNMOUNTED'; Warning = '*//nas/work/lab/yuruna.pool*' }
    ) {
        $savedEnvironment = Save-YurunaTestEnvironment -Name $Variable
        try {
            Set-Item -Path "Env:$Variable" -Value '1'
            $result = & ([Environment]::ProcessPath) -NoProfile -Command $script:StartPoolRun | ForEach-Object { "$_" }
        } finally { Restore-YurunaTestEnvironment -Saved $savedEnvironment }
        $result | Should -Contain 'pool='
        @($result | Where-Object { $_ -like "*pool 'syzygy-ubuntu-7'*" -and $_ -like $Warning }) | Should -HaveCount 1
    }

    It 'never writes the store through a drive that does not map the configured share' {
        # The store path is built from the local mount point, so when that
        # point holds another share (the NAS root, an older LabFolder) the
        # store would land outside this Syzygy's LabFolder.
        $savedEnvironment = Save-YurunaTestEnvironment -Name 'SYZYGY_FIXTURE_POOL_UNMOUNTED'
        try {
            $env:SYZYGY_FIXTURE_POOL_UNMOUNTED = '1'
            $result = & ([Environment]::ProcessPath) -NoProfile -Command $script:StartPoolRun | ForEach-Object { "$_" }
        } finally { Restore-YurunaTestEnvironment -Saved $savedEnvironment }
        @($result | Where-Object { $_ -like '*connect=/fixture/pool*' }) | Should -HaveCount 1
        @($result | Where-Object { $_ -like 'new-pool=*' }) | Should -HaveCount 0
    }

    It 'warns when pool.configurationRepositoryUrl names a store outside the LabFolder, and still creates the pool in the LabFolder' {
        $savedEnvironment = Save-YurunaTestEnvironment -Name 'SYZYGY_FIXTURE_CONFIGURATION_GIT_URL'
        try {
            $env:SYZYGY_FIXTURE_CONFIGURATION_GIT_URL = '  //nas/work/outside/pool-configuration.git  '
            $result = & ([Environment]::ProcessPath) -NoProfile -Command $script:StartPoolRun | ForEach-Object { "$_" }
        } finally { Restore-YurunaTestEnvironment -Saved $savedEnvironment }
        @($result | Where-Object { $_ -like "*pool.configurationRepositoryUrl*'//nas/work/outside/pool-configuration.git'*//nas/work/lab/yuruna.pool*" }) | Should -HaveCount 1
        $result | Should -Contain 'new-pool=syzygy-ubuntu-7|True|/fixture/pool/pool-configuration.git'
        $result | Should -Contain 'pool='
    }

    It 'warns about an outside store even when the pool storage does not map its share' {
        $savedEnvironment = Save-YurunaTestEnvironment -Name 'SYZYGY_FIXTURE_CONFIGURATION_GIT_URL', 'SYZYGY_FIXTURE_POOL_UNMOUNTED'
        try {
            $env:SYZYGY_FIXTURE_CONFIGURATION_GIT_URL = '//nas/work/outside/pool-configuration.git'
            $env:SYZYGY_FIXTURE_POOL_UNMOUNTED = '1'
            $result = & ([Environment]::ProcessPath) -NoProfile -Command $script:StartPoolRun | ForEach-Object { "$_" }
        } finally { Restore-YurunaTestEnvironment -Saved $savedEnvironment }
        @($result | Where-Object { $_ -like '*pool.configurationRepositoryUrl*' }) | Should -HaveCount 1
        @($result | Where-Object { $_ -like 'new-pool=*' }) | Should -HaveCount 0
    }

    It 'leaves credentials in an outside store URL out of the warning' {
        $savedEnvironment = Save-YurunaTestEnvironment -Name 'SYZYGY_FIXTURE_CONFIGURATION_GIT_URL'
        try {
            $env:SYZYGY_FIXTURE_CONFIGURATION_GIT_URL = 'https://operator:fixture-secret@example.test/outside/pool-configuration.git'
            $result = & ([Environment]::ProcessPath) -NoProfile -Command $script:StartPoolRun | ForEach-Object { "$_" }
        } finally { Restore-YurunaTestEnvironment -Saved $savedEnvironment }
        @($result | Where-Object { $_ -like "*pool.configurationRepositoryUrl*'https://example.test/outside/pool-configuration.git'*" }) | Should -HaveCount 1
        @($result | Where-Object { $_ -like '*fixture-secret*' -or $_ -like '*operator:*' }) | Should -HaveCount 0
    }

    # A wiring guard: a blank value skips the check, and Start-Syzygy passes
    # its own parsed config and the trimmed value. Which locations count as
    # inside is covered by the Test-PoolStorageLabFolderLocation tests.
    It 'does not warn when pool.configurationRepositoryUrl is <Case>' -ForEach @(
        @{ Case = 'blank'; Value = $null }
        @{ Case = 'a location inside the LabFolder'; Value = ' http://192.0.2.10/pool-configuration.git ' }
    ) {
        $savedEnvironment = Save-YurunaTestEnvironment -Name 'SYZYGY_FIXTURE_CONFIGURATION_GIT_URL'
        try {
            if ($Value) { $env:SYZYGY_FIXTURE_CONFIGURATION_GIT_URL = $Value } else { Remove-Item Env:SYZYGY_FIXTURE_CONFIGURATION_GIT_URL -ErrorAction SilentlyContinue }
            $result = & ([Environment]::ProcessPath) -NoProfile -Command $script:StartPoolRun | ForEach-Object { "$_" }
        } finally { Restore-YurunaTestEnvironment -Saved $savedEnvironment }
        @($result | Where-Object { $_ -like '*pool.configurationRepositoryUrl*' }) | Should -HaveCount 0
        $result | Should -Contain 'new-pool=syzygy-ubuntu-7|True|/fixture/pool/pool-configuration.git'
    }

    It 'restores the caller environment if startup throws when <Case>' -ForEach @(
        @{ Case = 'macOS uses the default'; FixtureArguments = @{}; After = 'after-unset' }
        @{ Case = 'macOS explicitly requests Bridged'; FixtureArguments = @{ InitialMode = 'Shared'; RequestedMode = 'Bridged' }; After = 'after=Shared' }
    ) {
        $result = & ([Environment]::ProcessPath) -NoProfile -File $script:StartHarness @FixtureArguments -FailStart
        $result | Should -Contain 'cache=Bridged'
        $result | Should -Contain "caught=Caching proxy startup or proxy CA recovery failed for 'cache'. Other service starts were not attempted. fixture-start-failure"
        $result | Should -Contain $After
    }

    It 'creates the pool through an admin clone of its own and removes it with its lock (<Launch>)' -ForEach @(
        @{ Launch = 'hosted' }
        @{ Launch = 'file' }
    ) {
        # The shared admin clone outlives the store it came from: after the LabFolder's
        # store is recreated it holds history the new store lacks, and every later
        # pool step would refuse to reset it.
        $first = Invoke-SyzygyFixture -File:($Launch -eq 'file')
        $second = Invoke-SyzygyFixture -File:($Launch -eq 'file')
        foreach ($run in $first, $second) {
            $clone = @($run.Lines | Where-Object { $_ -like 'pool-clone=*' })
            $clone | Should -HaveCount 1
            $path = $clone[0].Substring('pool-clone='.Length)
            $path | Should -Not -BeLike '*pool-configuration-admin*'
            Test-Path -LiteralPath $path | Should -BeFalse -Because 'the admin clone is removed after the pool step'
            Test-Path -LiteralPath "$path.lock" | Should -BeFalse -Because 'its lock file is released and removed too'
            $run.Lines | Should -Contain 'pool-unlock=True'
            $run.Code | Should -Be 0
        }
        @($first.Lines | Where-Object { $_ -like 'pool-clone=*' })[0] | Should -Not -Be @($second.Lines | Where-Object { $_ -like 'pool-clone=*' })[0]
    }

    It 'reports one warning with the reason and starts every service when New-Pool <Case> (<Launch>)' -ForEach @(
        @{ Case = 'throws'; Variable = 'SYZYGY_FIXTURE_POOL_THROWS'; Reason = 'fixture-new-pool-throw'; Launch = 'hosted' }
        @{ Case = 'throws'; Variable = 'SYZYGY_FIXTURE_POOL_THROWS'; Reason = 'fixture-new-pool-throw'; Launch = 'file' }
        @{ Case = 'writes an error and exits'; Variable = 'SYZYGY_FIXTURE_POOL_ERROR'; Reason = 'fixture-new-pool-error'; Launch = 'hosted' }
        @{ Case = 'writes an error and exits'; Variable = 'SYZYGY_FIXTURE_POOL_ERROR'; Reason = 'fixture-new-pool-error'; Launch = 'file' }
        @{ Case = 'exits without a message'; Variable = 'SYZYGY_FIXTURE_POOL_FAILS'; Reason = 'exited with code 1'; Launch = 'hosted' }
        @{ Case = 'exits without a message'; Variable = 'SYZYGY_FIXTURE_POOL_FAILS'; Reason = 'exited with code 1'; Launch = 'file' }
    ) {
        $run = Invoke-SyzygyFixture -Environment @{ $Variable = '1' } -File:($Launch -eq 'file')
        $warning = @($run.Lines | Where-Object { $_ -like "*pool 'syzygy-ubuntu-7' could not be created*" })
        $warning | Should -HaveCount 1
        $warning[0] | Should -BeLike "*$Reason*"
        @($run.Lines | Where-Object { $_ -like "*$Reason*" }) | Should -HaveCount 1 -Because 'the reason is reported once, inside the warning'
        foreach ($service in 'cache', 'stash', 'pool', 'download') { $run.Lines | Should -Contain "$service=" }
        $run.Lines | Should -Contain 'storage-check'
        $run.Lines | Should -Contain 'pool-unlock=True'
        $run.Code | Should -Be 0
    }

    It 'reopens the Linux pool mount and retries a stale store creation with a fresh clone' {
        $run = Invoke-SyzygyFixture -Environment @{ SYZYGY_FIXTURE_POOL_STALE = 'once' } -File
        $attempts = @(0..($run.Lines.Count - 1) | Where-Object { $run.Lines[$_] -like 'new-pool=*' })
        $attempts | Should -HaveCount 2
        $refresh = [array]::IndexOf($run.Lines, 'pool-refresh=/fixture/pool|//nas/work/lab/yuruna.pool')
        $refresh | Should -BeGreaterThan $attempts[0]
        $refresh | Should -BeLessThan $attempts[1]
        [array]::IndexOf($run.Lines, 'cache=') | Should -BeGreaterThan $attempts[1]
        $clones = @($run.Lines | Where-Object { $_ -like 'pool-clone=*' } | Select-Object -Unique)
        $clones | Should -HaveCount 2
        foreach ($clone in $clones) {
            $path = $clone.Substring('pool-clone='.Length)
            Test-Path -LiteralPath $path | Should -BeFalse
            Test-Path -LiteralPath "$path.lock" | Should -BeFalse
        }
        @($run.Lines | Where-Object { $_ -like '*could not be created*' }) | Should -HaveCount 0
        $run.Code | Should -Be 0
    }

    It 'reports the stale pool mount when recovery <Case>' -ForEach @(
        @{ Case = 'is blocked by a live user'; Blocked = '1'; Attempts = 1; Hint = '*in use by runner*' }
        @{ Case = 'also fails on the retry'; Blocked = ''; Attempts = 2; Hint = '*retry*' }
    ) {
        $run = Invoke-SyzygyFixture -Environment @{
            SYZYGY_FIXTURE_POOL_STALE = 'always'; SYZYGY_FIXTURE_POOL_REFRESH_BLOCKED = $Blocked
        } -File
        @($run.Lines | Where-Object { $_ -like 'new-pool=*' }) | Should -HaveCount $Attempts
        @($run.Lines | Where-Object { $_ -like 'pool-refresh=*' }) | Should -HaveCount 1
        $warning = @($run.Lines | Where-Object { $_ -like "*pool 'syzygy-ubuntu-7' could not be created*" })
        $warning | Should -HaveCount 1
        $warning[0] | Should -BeLike '*Stale file handle*'
        $warning[0] | Should -BeLike $Hint
        $warning[0] | Should -BeLike '*//nas/work/lab/yuruna.pool*'
        $run.Lines | Should -Contain 'pool='
        $run.Code | Should -Be 0
    }

    It 'does not reconnect the mount for a stale handle outside this pool store' {
        $run = Invoke-SyzygyFixture -Environment @{ SYZYGY_FIXTURE_POOL_STALE = 'other' } -File
        @($run.Lines | Where-Object { $_ -like 'new-pool=*' }) | Should -HaveCount 1
        @($run.Lines | Where-Object { $_ -like 'pool-refresh=*' }) | Should -HaveCount 0
        @($run.Lines | Where-Object { $_ -like '*could not be created*Stale file handle*' }) | Should -HaveCount 1
        $run.Lines | Should -Contain 'cache='
        $run.Code | Should -Be 0
    }

    It 'keeps starting the other services when the <Service> start <Case> (<Launch>)' -ForEach @(
        @{ Service = 'stash'; Case = 'throws'; Variable = 'SYZYGY_FIXTURE_THROW_SERVICE'; Reason = 'fixture-stash-throw'; Launch = 'hosted' }
        @{ Service = 'stash'; Case = 'throws'; Variable = 'SYZYGY_FIXTURE_THROW_SERVICE'; Reason = 'fixture-stash-throw'; Launch = 'file' }
        @{ Service = 'pool'; Case = 'throws'; Variable = 'SYZYGY_FIXTURE_THROW_SERVICE'; Reason = 'fixture-pool-throw'; Launch = 'hosted' }
        @{ Service = 'download'; Case = 'throws'; Variable = 'SYZYGY_FIXTURE_THROW_SERVICE'; Reason = 'fixture-download-throw'; Launch = 'file' }
        @{ Service = 'stash'; Case = 'refuses with a bare Write-Error'; Variable = 'SYZYGY_FIXTURE_BARE_SERVICE'; Reason = 'fixture-stash-bare'; Launch = 'hosted' }
        @{ Service = 'pool'; Case = 'refuses with a bare Write-Error'; Variable = 'SYZYGY_FIXTURE_BARE_SERVICE'; Reason = 'fixture-pool-bare'; Launch = 'file' }
        @{ Service = 'stash'; Case = 'refuses with a non-terminating error'; Variable = 'SYZYGY_FIXTURE_REFUSE_SERVICE'; Reason = 'fixture-stash-refused'; Launch = 'hosted' }
        @{ Service = 'download'; Case = 'refuses with a non-terminating error'; Variable = 'SYZYGY_FIXTURE_REFUSE_SERVICE'; Reason = 'fixture-download-refused'; Launch = 'file' }
    ) {
        $run = Invoke-SyzygyFixture -Environment @{ $Variable = $Service } -File:($Launch -eq 'file')
        @($run.Lines | Where-Object { $_ -like "*$Reason*" }) | Should -HaveCount 1 -Because 'the failed start is reported once'
        foreach ($other in @('cache', 'stash', 'pool', 'download') | Where-Object { $_ -ne $Service }) { $run.Lines | Should -Contain "$other=" }
        $run.Lines | Should -Contain 'storage-check' -Because 'the service storage check still runs'
        @($run.Lines | Where-Object { $_ -like 'caught=*' }) | Should -HaveCount 0
        $run.Code | Should -Be 0
    }

    It 'still stops before any service VM when the caching proxy start throws (<Launch>)' -ForEach @(
        @{ Launch = 'hosted' }
        @{ Launch = 'file' }
    ) {
        # The other services depend on the caching proxy, so its failure stays fatal.
        $run = Invoke-SyzygyFixture -Environment @{ SYZYGY_FIXTURE_THROW_SERVICE = 'cache' } -File:($Launch -eq 'file')
        @($run.Lines | Where-Object { $_ -like '*fixture-cache-throw*' }) | Should -Not -BeNullOrEmpty
        foreach ($service in 'stash', 'pool', 'download') { $run.Lines | Should -Not -Contain "$service=" }
        $run.Code | Should -Not -Be 0
    }

    It 'stops with the retirement message and its reason when the stop script <Case> (<Launch>)' -ForEach @(
        @{ Case = 'throws'; Value = 'throw'; Reason = 'fixture-retire-throw'; Launch = 'hosted' }
        @{ Case = 'throws'; Value = 'throw'; Reason = 'fixture-retire-throw'; Launch = 'file' }
        @{ Case = 'refuses with a bare Write-Error'; Value = 'bare'; Reason = 'fixture-retire-bare'; Launch = 'hosted' }
        @{ Case = 'refuses with a bare Write-Error'; Value = 'bare'; Reason = 'fixture-retire-bare'; Launch = 'file' }
    ) {
        $run = Invoke-SyzygyFixture -Environment @{ SYZYGY_FIXTURE_RETIRE = $Value } -File:($Launch -eq 'file')
        $run.Lines | Should -Contain 'retire=old-stash'
        $message = @($run.Lines | Where-Object { $_ -like "*Could not retire 'old-stash' for the previous host address*" })
        $message | Should -HaveCount 1
        # The error view wraps a long message at the console width onto '     | '
        # continuation lines, so the reason is looked for in the rejoined text.
        $text = ($run.Lines | ForEach-Object { $_ -replace '^\s*\|\s?', '' }) -join ' '
        $text | Should -BeLike "*Could not retire 'old-stash' for the previous host address.*$Reason*The new Syzygy service VMs were not started.*"
        foreach ($service in 'cache', 'stash', 'pool', 'download') { $run.Lines | Should -Not -Contain "$service=" }
        $run.Code | Should -Not -Be 0
    }

    It 'restores the session preferences a service start changed, without -Verbose (<Case>)' -ForEach @(
        @{ Case = 'a real run'; Arguments = @() }
        @{ Case = 'a preview'; Arguments = @('-Preview') }
        @{ Case = 'a confirmed run'; Arguments = @('-Confirmation') }
    ) {
        # Service starts set the global Information and Progress preferences; a session
        # that ran Start-Syzygy keeps its own afterwards. The restore itself neither
        # prompts nor shows up in a preview.
        $saved = Save-YurunaTestEnvironment -Name 'SYZYGY_FIXTURE_SET_PREFERENCES'
        try {
            $env:SYZYGY_FIXTURE_SET_PREFERENCES = '1'
            $result = & ([Environment]::ProcessPath) -NoProfile -NonInteractive -File $script:PreferenceHarness @Arguments 2>&1 | ForEach-Object { "$_" }
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
        $result | Should -Contain 'cache='
        $result | Should -Contain 'information=SilentlyContinue'
        $result | Should -Contain 'progress=Continue'
        @($result | Where-Object { $_ -like '*variable*' -or $_ -like '*NonInteractive*' }) | Should -HaveCount 0
        # The pool step's own clone is removed without a question too.
        foreach ($clone in @($result | Where-Object { $_ -like 'pool-clone=*' })) {
            Test-Path -LiteralPath $clone.Substring('pool-clone='.Length) | Should -BeFalse
        }
    }
}

Describe 'Assert-Elevation refuses in words that fit every command calling it' {
    BeforeAll {
        $script:HostDetectionPath = Join-Path $PSScriptRoot 'Test.HostDetection.psm1'
        Import-Module (Join-Path $PSScriptRoot 'Test.Catalog.psm1') -Force -DisableNameChecking
    }

    It 'names no particular script in <Locale>' -ForEach @(
        @{ Locale = 'en-US' }
        @{ Locale = 'pt-BR' }
        @{ Locale = 'zh-CN' }
        @{ Locale = 'he-IL' }
    ) {
        # Update-Syzygy, Invoke-ProjectCycle and Debug-TestSequence refuse with this
        # message too, so naming the test runner would send an administrator to the wrong script.
        $text = Format-CatalogMessage -Key 'runner.operator_29205489a1013ab0' -Locale $Locale
        $text | Should -Not -BeNullOrEmpty
        $text | Should -Not -Be 'runner.operator_29205489a1013ab0'
        $text | Should -Not -BeLike '*Start-TestRunner*'
        $text | Should -BeLike '*host.windows.hyper-v*'
    }

    It 'returns its refusal instead of throwing it under a caller that stops on errors' {
        # Update-Syzygy runs with pwsh -File, which makes its Stop preference global,
        # and a bare Write-Error in a module function then throws before the caller's exit.
        $function = Get-YurunaTestFunctionAst -Path $script:HostDetectionPath -FunctionName 'Assert-Elevation'
        $writes = @($function.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Write-Error' }, $true))
        $writes.Count | Should -BeGreaterOrEqual 1
        foreach ($write in $writes) {
            $write.Extent.Text | Should -Match '-ErrorAction\s+Continue'
        }
    }
}

Describe 'The proxy builder''s key warnings give the whole enrollment command' {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot 'Test.Catalog.psm1') -Force -DisableNameChecking
    }

    It 'gives the other hosts the code and the proxy address, and this host both starts, in the mint warning (<Locale>)' -ForEach @(
        @{ Locale = 'en-US' }, @{ Locale = 'pt-BR' }, @{ Locale = 'zh-CN' }, @{ Locale = 'he-IL' }
    ) {
        # A builder whose vault holds no key mints the lab's key; every other host then
        # re-enrolls with the code and the address of this proxy. Without them the
        # command only prompts, or enrolls against the proxy that host knew before. A
        # proxy is rebuilt by the start that built it, a Syzygy's or a plain proxy's.
        $text = Format-CatalogMessage -Key 'host.operator_2098089a9d722ad9' -Arguments @{ vaultKey = 'internal-auth-key' } -Locale $Locale
        $text | Should -BeLike '*pwsh operate/lab/Register-LabHost.ps1 -LabToken <dashboard-code> -CachingProxyAddress <proxy-address> -RestartHostService*'
        $text | Should -BeLike '*pwsh operate/lab/Start-Syzygy.ps1*'
        $text | Should -BeLike '*pwsh operate/service/Start-CacheVM.ps1*'
    }
    It 'keeps the builder on its own proxy in the unusable-key warning (<Locale>)' -ForEach @(
        @{ Locale = 'en-US' }, @{ Locale = 'pt-BR' }, @{ Locale = 'zh-CN' }, @{ Locale = 'he-IL' }
    ) {
        # Enrolling the builder through another proxy would point its configuration at
        # that proxy; the fix is a clean copy of the key in its own vault.
        $text = Format-CatalogMessage -Key 'host.operator_714943b9011e0bbd' -Locale $Locale
        $text | Should -Not -BeLike '*Register-LabHost*'
        $text | Should -BeLike '*pwsh operate/lab/Start-Syzygy.ps1*'
        $text | Should -BeLike '*pwsh operate/service/Start-CacheVM.ps1*'
    }
}

Describe 'Syzygy GitHub token check' {
    BeforeAll {
        # The token check imports these on its own; loading them first lets the
        # vault and extension calls be replaced in the Test.Syzygy scope.
        foreach ($name in 'Test.CachingProxy', 'Test.Extension', 'Test.Config') {
            Import-Module (Join-Path $PSScriptRoot "$name.psm1") -Global -DisableNameChecking -Verbose:$false
        }
        # The authentication extension's vault commands, which the check reaches
        # through Import-Extension; stand-ins here, replaced by the mocks below.
        function global:Get-EffectiveUser { param([string]$LogicalUser) @{ vaultKey = $LogicalUser } }
        function global:Test-VaultEntry { param([string]$VaultKey) $null = $VaultKey; $false }
        function global:Get-Password { param([string]$Username) $null = $Username; '' }
        function global:Remove-VaultEntry {
            [CmdletBinding(SupportsShouldProcess)]
            [OutputType([bool])]
            param([string]$VaultKey)
            $PSCmdlet.ShouldProcess($VaultKey, 'Remove the vault entry')
        }
    }
    AfterAll {
        Remove-Item Function:\Get-EffectiveUser, Function:\Test-VaultEntry, Function:\Get-Password, Function:\Remove-VaultEntry -ErrorAction SilentlyContinue
    }
    BeforeEach {
        $script:tokenRepo = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory((Join-Path $script:tokenRepo 'config/current'))
        $script:tokenConfig = Join-Path $script:tokenRepo 'config/current/test.config.yml'
        [void][IO.Directory]::CreateDirectory((Join-Path $script:tokenRepo 'config/template'))
        $framework = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
        Copy-Item -LiteralPath (Join-Path $framework 'config/template/test.config.yml.template') -Destination (Join-Path $script:tokenRepo 'config/template')
        # Operator values the defaults would never produce, so a write that
        # rebuilt the file from defaults shows up as a lost value.
        Set-Content -LiteralPath $script:tokenConfig -Value @'
repositories:
  frameworkUrl: file:///srv/operator/framework.git
  projectUrl: file:///srv/operator/project.git
  gitHubToken: ghp_operatorToken0000000000000000000000
hostService:
  enabled: true
  port: 9180
'@
        $script:tokenBefore = Get-Content -Raw -LiteralPath $script:tokenConfig
        $script:tokenPrevious = Get-YurunaConfigPath -ID test-config -Previous -RepoRoot $script:tokenRepo
        $script:tokenVault = Get-YurunaConfigPath -ID vault -RepoRoot $script:tokenRepo
        $authRelative = 'framework/runner/extension/authentication/default.psm1'
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent (Join-Path $script:tokenRepo $authRelative)))
        [void][IO.Directory]::CreateDirectory((Join-Path $script:tokenRepo 'framework/automation'))
        Copy-Item -LiteralPath (Join-Path $framework $authRelative) -Destination (Join-Path $script:tokenRepo $authRelative)
        foreach ($name in 'Yuruna.Configuration', 'Yuruna.Globalization', 'Yuruna.StateFile', 'Yuruna.Common') {
            Copy-Item -LiteralPath (Join-Path $framework "framework/automation/$name.psm1") -Destination (Join-Path $script:tokenRepo 'framework/automation')
        }
        [void][IO.Directory]::CreateDirectory((Join-Path $script:tokenRepo 'framework/runner/modules'))
        foreach ($name in 'Test.Catalog', 'Test.Locale') {
            Copy-Item -LiteralPath (Join-Path $framework "framework/runner/modules/$name.psm1") -Destination (Join-Path $script:tokenRepo 'framework/runner/modules')
        }
        [void][IO.Directory]::CreateDirectory((Join-Path $script:tokenRepo 'framework/localization/generated/powershell'))
        Copy-Item -LiteralPath (Join-Path $framework 'framework/localization/locale-manifest.json') -Destination (Join-Path $script:tokenRepo 'framework/localization')
        Copy-Item -LiteralPath (Join-Path $framework 'framework/localization/generated/powershell/en-US.runner.psd1') -Destination (Join-Path $script:tokenRepo 'framework/localization/generated/powershell')
        Set-Content -LiteralPath (Join-Path $script:tokenRepo 'config/template/authentication.config.yml.template') -Value 'active: default'

        Mock -ModuleName Test.Syzygy Import-Extension {}
        Mock -ModuleName Test.Syzygy Get-CachingProxyGitMirrorTokenStatus { @{ Configured = $false; Path = '/fixture/vault.yml' } }
        Mock -ModuleName Test.Syzygy Test-VaultEntry { $false }
    }

    It 'reads <State> from a GitHub answer of <Answer>' -ForEach @(
        @{ Answer = '200'; State = 'valid'; Login = 'octo' }
        @{ Answer = '401'; State = 'invalid'; Login = '' }
        @{ Answer = '403'; State = 'unknown'; Login = '' }
        @{ Answer = 'no answer'; State = 'unknown'; Login = '' }
    ) {
        Mock -ModuleName Test.Syzygy Invoke-SyzygyGitHubUserRequest {
            if ($Answer -eq 'no answer') { throw 'connection refused' }
            [pscustomobject]@{ StatusCode = [int]$Answer; Content = '{"login":"octo"}' }
        }
        $check = Get-SyzygyGitHubTokenState -Token 'ghp_fixture'
        $check.State | Should -BeExactly $State
        $check.Login | Should -BeExactly $Login
    }

    It 'stops a start that cannot ask, naming the file, and leaves the config as it was' {
        Mock -ModuleName Test.Syzygy Get-SyzygyGitHubTokenState { [pscustomobject]@{ State = 'invalid'; Login = ''; Detail = 'GitHub answered 401 Unauthorized' } }
        Mock -ModuleName Test.Syzygy Test-YurunaCanPrompt { $false }
        { Confirm-SyzygyGitHubToken -RepoRoot $script:tokenRepo 6>$null } | Should -Throw "*repositories.gitHubToken of $($script:tokenConfig)*Nothing was started*"
        Get-Content -Raw -LiteralPath $script:tokenConfig | Should -BeExactly $script:tokenBefore
    }

    It 'stops on a refused mirror PAT that nobody can replace, naming the vault' {
        Mock -ModuleName Test.Syzygy Test-VaultEntry { $true }
        Mock -ModuleName Test.Syzygy Get-Password { 'ghp_mirrorFixture' }
        Mock -ModuleName Test.Syzygy Get-SyzygyGitHubTokenState { [pscustomobject]@{ State = 'invalid'; Login = ''; Detail = 'GitHub answered 401 Unauthorized' } }
        Mock -ModuleName Test.Syzygy Test-YurunaCanPrompt { $false }
        Mock -ModuleName Test.Syzygy Remove-VaultEntry { $true }
        { Confirm-SyzygyGitHubToken -RepoRoot $script:tokenRepo 6>$null } | Should -Throw '*Git mirror PAT stored in /fixture/vault.yml*Nothing was started*'
        Should -Invoke -ModuleName Test.Syzygy Remove-VaultEntry -Times 0
    }

    It 'continues with a warning when GitHub cannot be asked, keeping the token' {
        Mock -ModuleName Test.Syzygy Get-SyzygyGitHubTokenState { [pscustomobject]@{ State = 'unknown'; Login = ''; Detail = 'GitHub did not answer: offline' } }
        $warnings = $null
        Confirm-SyzygyGitHubToken -RepoRoot $script:tokenRepo -WarningVariable warnings -WarningAction SilentlyContinue 6>$null | Should -BeFalse
        @($warnings) -join "`n" | Should -BeLike '*could not be checked*the start continues with it*'
        Get-Content -Raw -LiteralPath $script:tokenConfig | Should -BeExactly $script:tokenBefore
    }

    It 'removes a refused token on request, keeping every other operator value and reporting previous -> new' {
        Mock -ModuleName Test.Syzygy Get-SyzygyGitHubTokenState { [pscustomobject]@{ State = 'invalid'; Login = ''; Detail = 'GitHub answered 401 Unauthorized' } }
        Mock -ModuleName Test.Syzygy Test-YurunaCanPrompt { $true }
        Mock -ModuleName Test.Syzygy Read-SyzygyInvalidTokenChoice { 'remove' }
        $report = @(Confirm-SyzygyGitHubToken -RepoRoot $script:tokenRepo 3>&1 6>&1 | ForEach-Object { "$_" })
        $report -join "`n" | Should -BeLike '*repositories.gitHubToken: <set> -> <unset>*'
        $report -join "`n" | Should -BeLike "*previous version: $($script:tokenPrevious)*"
        $after = Get-Content -Raw -LiteralPath $script:tokenConfig | ConvertFrom-Yaml
        [string]$after.repositories.gitHubToken | Should -BeExactly ''
        $after.repositories.frameworkUrl | Should -BeExactly 'file:///srv/operator/framework.git'
        $after.repositories.projectUrl | Should -BeExactly 'file:///srv/operator/project.git'
        $after.hostService.port | Should -Be 9180
        $report -join "`n" | Should -Not -BeLike '*ghp_operatorToken*'
        # The replaced bytes, token included, stay recoverable in the previous directory.
        $journal = @(Get-ChildItem -LiteralPath $script:tokenPrevious -Filter '*.yml')
        $journal.Count | Should -Be 1
        Get-Content -Raw -LiteralPath $journal[0].FullName | Should -BeExactly $script:tokenBefore
    }

    It 'checks a referenced token and clears the configuration before removing its raw entry' {
        Set-SyzygyGitHubToken -RepoRoot $script:tokenRepo -ConfigPath $script:tokenConfig -Token 'ghp_fixtureSeed' -Confirm:$false 3>$null | Should -BeTrue
        Mock -ModuleName Test.Syzygy Get-SyzygyGitHubTokenState {
            [pscustomobject]@{ State = 'invalid'; Login = ''; Detail = 'GitHub answered 401 Unauthorized' }
        } -ParameterFilter { $Token -ceq 'ghp_fixtureSeed' }
        Mock -ModuleName Test.Syzygy Test-YurunaCanPrompt { $true }
        Mock -ModuleName Test.Syzygy Read-SyzygyInvalidTokenChoice { 'remove' }

        Confirm-SyzygyGitHubToken -RepoRoot $script:tokenRepo 3>$null 6>$null | Should -BeFalse

        Should -Invoke -ModuleName Test.Syzygy Get-SyzygyGitHubTokenState -Times 1 -Exactly -ParameterFilter { $Token -ceq 'ghp_fixtureSeed' }
        $after = Get-Content -Raw -LiteralPath $script:tokenConfig | ConvertFrom-Yaml
        [string]$after.repositories.gitHubToken | Should -BeExactly ''
        $after.repositories.projectUrl | Should -BeExactly 'file:///srv/operator/project.git'
        $vault = Get-Content -Raw -LiteralPath $script:tokenVault | ConvertFrom-Yaml
        $vault.users.ContainsKey('github-token') | Should -BeFalse
    }

    It 'reports a dangling entry without checking GitHub or creating the vault' {
        (Get-Content -Raw -LiteralPath $script:tokenConfig).Replace('ghp_operatorToken0000000000000000000000', 'vault:github-token') |
            Set-Content -LiteralPath $script:tokenConfig -NoNewline
        Mock -ModuleName Test.Syzygy Get-SyzygyGitHubTokenState {}

        Confirm-SyzygyGitHubToken -RepoRoot $script:tokenRepo -WarningVariable warnings -WarningAction SilentlyContinue 6>$null | Should -BeFalse

        $warnings -join "`n" | Should -BeLike '*dangling vault entry*github-token*Set-Password*'
        Should -Invoke -ModuleName Test.Syzygy Get-SyzygyGitHubTokenState -Times 0 -Exactly
        Test-Path -LiteralPath $script:tokenVault | Should -BeFalse
    }

    It 'replaces a token with a new one and keeps the other operator values' {
        $newToken = 'ghp_' + ('n' * 36)
        $script:answers = [Collections.Generic.Queue[object]]::new()
        $script:answers.Enqueue([pscustomobject]@{ State = 'invalid'; Login = ''; Detail = 'GitHub answered 401 Unauthorized' })
        $script:answers.Enqueue([pscustomobject]@{ State = 'valid'; Login = 'octo'; Detail = 'GitHub accepted it' })
        $answers = $script:answers
        Mock -ModuleName Test.Syzygy Get-SyzygyGitHubTokenState { $answers.Dequeue() }.GetNewClosure()
        Mock -ModuleName Test.Syzygy Test-YurunaCanPrompt { $true }
        Mock -ModuleName Test.Syzygy Read-SyzygyInvalidTokenChoice { 'replace' }
        Mock -ModuleName Test.Syzygy Read-SyzygySecretText { $newToken }.GetNewClosure()
        $report = @(Confirm-SyzygyGitHubToken -RepoRoot $script:tokenRepo 3>&1 6>&1 | ForEach-Object { "$_" })
        $report -join "`n" | Should -BeLike '*repositories.gitHubToken: <set> -> <set>*'
        $report -join "`n" | Should -BeLike "*valid for GitHub user 'octo'*"
        $after = Get-Content -Raw -LiteralPath $script:tokenConfig | ConvertFrom-Yaml
        $after.repositories.gitHubToken | Should -BeExactly 'vault:github-token'
        $report -join "`n" | Should -Not -BeLike "*$newToken*"
        $vault = Get-Content -Raw -LiteralPath $script:tokenVault | ConvertFrom-Yaml
        $vault.users['github-token'].password | Should -BeExactly $newToken
        $after.repositories.projectUrl | Should -BeExactly 'file:///srv/operator/project.git'
        $after.hostService.port | Should -Be 9180
    }
}
