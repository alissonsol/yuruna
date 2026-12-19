<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4210c746-5493-4e9e-84de-ee04117fd794
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna lab storage nas syzygy pester
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
.ICONURI
.EXTERNALMODULEDEPENDENCIES
.REQUIREDSCRIPTS
.EXTERNALSCRIPTDEPENDENCIES
.RELEASENOTES
.PRIVATEDATA
#>

<#
.SYNOPSIS
    The lab storage check a lab start runs before it builds any service VM,
    and the share check it runs after them.
.DESCRIPTION
    Get-LabStorageGap reads test.config.yml and the vault through the functions
    the service starts gate on. Initialize-LabStorage is driven with its prompts,
    the vault, the NAS functions and the local-storage child replaced, so the
    suite changes nothing on the host. Name resolution and the hosts-file writer
    are replaced too. The share check is driven with SSH, the service markers
    and the configuration service replaced. The lab scripts are read as text to prove
    the storage check runs before the first service start and the share check
    after the last.
#>

BeforeAll {
    $here = Split-Path -Parent $PSCommandPath
    Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    $script:RepoRoot = Get-YurunaTestRepoRoot -SuiteDirectory $here
    Import-Module (Join-Path $script:RepoRoot 'framework/automation/Yuruna.Globalization.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $script:RepoRoot 'framework/automation/Yuruna.Common.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $here 'Test.Config.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $here 'Test.TemplateReconciliation.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $here 'Test.PoolStorage.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $here 'Test.LocalLabStorage.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $here 'Test.LabStorageSetup.psm1') -Force -Global -DisableNameChecking

    function Resolve-StorageConfigHistoryDirectory {
    param([string]$ConfigPath)
    $configDirectory = Split-Path -Parent (Split-Path -Parent $ConfigPath)
    return Join-Path $configDirectory 'previous/test.config.yml'
}

function Write-StorageConfig {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Writes a fixture file under TestDrive.')]
        param([string]$Path, [hashtable]$Storage)
        $doc = [ordered]@{ networkStorage = $Storage; repositories = @{ projectUrl = 'file:///operator/project' } }
        Set-Content -LiteralPath $Path -Value (ConvertTo-Yaml $doc) -NoNewline
    }
    $script:Complete = @{
        poolStorageNetworkPath = '//nas/work/pool'; poolStorageSmbAccount = 'pool-user'; poolStorageMountPoint = '/mnt/fixture-pool'
        stashStorageNetworkPath = '//nas/work/stash'; stashStorageSmbAccount = 'stash-user'; stashStorageMountPoint = '/mnt/fixture-stash'
    }
}

Describe 'Syzygy releases configured mounts under the selected storage tree' {
    BeforeEach {
        $script:RemovalStorage = @{
            poolStorageNetworkPath = '//ypool-nas/work/syzygy/macos/yuruna.pool'
            poolStorageSmbAccount = 'pool-user'
            poolStorageMountPoint = '/mnt/fixture-pool'
            stashStorageNetworkPath = '\\ystash-nas\work\syzygy\macos\yuruna.stash'
            stashStorageSmbAccount = 'stash-user'
            stashStorageMountPoint = '/mnt/fixture-stash'
        }
        $script:RemovalConfig = @{ networkStorage = $script:RemovalStorage }
        $script:RemovalTargets = @('//ypool-nas/work/syzygy/macos', '//ystash-nas/work/syzygy/macos')
        $script:Mapped = @{'/mnt/fixture-pool' = $true; '/mnt/fixture-stash' = $true }
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageMountEntry { $script:Mapped[$Config.LocalPath] }
        Mock -ModuleName Test.LabStorageSetup Dismount-PoolStorageShare {
            $script:Mapped[$MountPoint] = $false
            @{ Ok = $true }
        }
    }

    It 'releases both exact configured leaf mounts when the selected NAS targets include them' {
        Dismount-SyzygyLabStorage -Config $script:RemovalConfig -NasTarget $script:RemovalTargets -Confirm:$false 6>$null

        Should -Invoke -ModuleName Test.LabStorageSetup Dismount-PoolStorageShare -Times 1 -Exactly -ParameterFilter { $MountPoint -eq '/mnt/fixture-pool' }
        Should -Invoke -ModuleName Test.LabStorageSetup Dismount-PoolStorageShare -Times 1 -Exactly -ParameterFilter { $MountPoint -eq '/mnt/fixture-stash' }
        Should -Invoke -ModuleName Test.LabStorageSetup Test-PoolStorageMountEntry -Times 2 -Exactly -ParameterFilter {
            $Config.NetworkPath -eq '//ypool-nas/work/syzygy/macos/yuruna.pool' -and $Config.LocalPath -eq '/mnt/fixture-pool'
        }
    }

    It 'leaves another NAS server and a look-alike sibling directory mounted' {
        $script:RemovalStorage.poolStorageNetworkPath = '//different-server/work/syzygy/macos/yuruna.pool'
        $script:RemovalStorage.stashStorageNetworkPath = '//ystash-nas/work/syzygy/macos-other/yuruna.stash'

        Dismount-SyzygyLabStorage -Config $script:RemovalConfig -NasTarget $script:RemovalTargets -Confirm:$false 6>$null

        Should -Invoke -ModuleName Test.LabStorageSetup Dismount-PoolStorageShare -Times 0 -Exactly
    }

    It 'leaves the mount point alone when it does not carry the configured UNC anymore' {
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageMountEntry { $false } -ParameterFilter { $Config.LocalPath -eq '/mnt/fixture-pool' }

        Dismount-SyzygyLabStorage -Config $script:RemovalConfig -NasTarget @($script:RemovalTargets[0]) -Confirm:$false 6>$null

        Should -Invoke -ModuleName Test.LabStorageSetup Dismount-PoolStorageShare -Times 0 -Exactly
    }

    It 'names the busy mount and stops before releasing the other tier' {
        Mock -ModuleName Test.LabStorageSetup Dismount-PoolStorageShare {
            @{ Ok = $false; Busy = $true; Detail = 'fixture has open files' }
        } -ParameterFilter { $MountPoint -eq '/mnt/fixture-pool' }

        { Dismount-SyzygyLabStorage -Config $script:RemovalConfig -NasTarget $script:RemovalTargets -Confirm:$false 6>$null } |
            Should -Throw -ExpectedMessage '*/mnt/fixture-pool*fixture has open files*'

        Should -Invoke -ModuleName Test.LabStorageSetup Dismount-PoolStorageShare -Times 0 -Exactly -ParameterFilter { $MountPoint -eq '/mnt/fixture-stash' }
    }

    It 'refuses to proceed when a reported release left the configured mount live' {
        Mock -ModuleName Test.LabStorageSetup Dismount-PoolStorageShare { @{ Ok = $true } }

        { Dismount-SyzygyLabStorage -Config $script:RemovalConfig -NasTarget $script:RemovalTargets -Confirm:$false 6>$null } |
            Should -Throw -ExpectedMessage '*still mounted*/mnt/fixture-pool*'

        Should -Invoke -ModuleName Test.LabStorageSetup Dismount-PoolStorageShare -Times 0 -Exactly -ParameterFilter { $MountPoint -eq '/mnt/fixture-stash' }
    }

    It 'permits manual NAS removal without saved storage settings' {
        Dismount-SyzygyLabStorage -Config $null -NasTarget $script:RemovalTargets -Confirm:$false 6>$null
        Should -Invoke -ModuleName Test.LabStorageSetup Dismount-PoolStorageShare -Times 0 -Exactly
    }

    It 'releases locally published backing paths only inside the selected lab and served by the live local peer' {
        $script:RemovalStorage.poolStorageNetworkPath = '//ypool-nas/yuruna.pool'
        $script:RemovalStorage.stashStorageNetworkPath = '//ystash-nas/yuruna.stash'
        $script:LocalRemovalRoot = Join-Path $TestDrive 'syzygy/macos'
        Mock -ModuleName Test.LabStorageSetup Get-PoolStorageHostAddress { '192.0.2.10' }
        Mock -ModuleName Test.LabStorageSetup Resolve-PoolStorageMountPeer { @{ Address = '192.0.2.10' } }
        Mock -ModuleName Test.LabStorageSetup Get-LocalLabStorageServedPath {
            Join-Path $script:LocalRemovalRoot 'yuruna.pool'
        } -ParameterFilter { $NetworkPath -like '*yuruna.pool' }
        Mock -ModuleName Test.LabStorageSetup Get-LocalLabStorageServedPath {
            Join-Path $TestDrive 'syzygy/macos-other/yuruna.stash'
        } -ParameterFilter { $NetworkPath -like '*yuruna.stash' }

        Dismount-SyzygyLabStorage -Config $script:RemovalConfig -LocalTarget $script:LocalRemovalRoot -Confirm:$false 6>$null

        Should -Invoke -ModuleName Test.LabStorageSetup Dismount-PoolStorageShare -Times 1 -Exactly -ParameterFilter { $MountPoint -eq '/mnt/fixture-pool' }
        Should -Invoke -ModuleName Test.LabStorageSetup Dismount-PoolStorageShare -Times 0 -Exactly -ParameterFilter { $MountPoint -eq '/mnt/fixture-stash' }
    }

    It 'compares the selected and published local paths using the macOS mount point fold' {
        $script:RemovalStorage.poolStorageNetworkPath = '//ypool-nas/yuruna.pool'
        $script:RemovalStorage.Remove('stashStorageNetworkPath')
        $script:LocalRemovalRoot = Join-Path $TestDrive 'selected'
        $script:PublishedRemovalRoot = Join-Path $TestDrive 'published'
        $script:ComparableRemovalRoot = Join-Path $TestDrive 'canonical'
        Mock -ModuleName Test.LabStorageSetup Get-LocalLabStorageOS { 'macos' }
        Mock -ModuleName Test.LabStorageSetup Get-PoolStorageComparableMountPoint {
            $canonical = $Path.Replace($script:LocalRemovalRoot, $script:ComparableRemovalRoot)
            $canonical.Replace($script:PublishedRemovalRoot, $script:ComparableRemovalRoot)
        }
        Mock -ModuleName Test.LabStorageSetup Get-LocalLabStorageServedPath {
            Join-Path $script:PublishedRemovalRoot 'yuruna.pool'
        } -ParameterFilter { $NetworkPath -eq '//ypool-nas/yuruna.pool' }
        Mock -ModuleName Test.LabStorageSetup Get-PoolStorageHostAddress { '192.0.2.10' }
        Mock -ModuleName Test.LabStorageSetup Resolve-PoolStorageMountPeer { @{ Address = '192.0.2.10' } }

        Dismount-SyzygyLabStorage -Config $script:RemovalConfig -LocalTarget $script:LocalRemovalRoot -Confirm:$false 6>$null

        Should -Invoke -ModuleName Test.LabStorageSetup Dismount-PoolStorageShare -Times 1 -Exactly -ParameterFilter { $MountPoint -eq '/mnt/fixture-pool' }
    }

    It 'leaves remote and unverified live peers mounted even if local shares have the same names' {
        $script:RemovalStorage.poolStorageNetworkPath = '//ypool-nas/yuruna.pool'
        $script:RemovalStorage.stashStorageNetworkPath = '//ystash-nas/yuruna.stash'
        $script:LocalRemovalRoot = Join-Path $TestDrive 'syzygy/macos'
        Mock -ModuleName Test.LabStorageSetup Get-LocalLabStorageServedPath { Join-Path $script:LocalRemovalRoot 'published' }
        Mock -ModuleName Test.LabStorageSetup Get-PoolStorageHostAddress { '192.0.2.10' }
        Mock -ModuleName Test.LabStorageSetup Resolve-PoolStorageMountPeer { @{ Address = '' } }
        Mock -ModuleName Test.LabStorageSetup Resolve-PoolStorageMountPeer { @{ Address = '192.0.2.20' } } -ParameterFilter { $ServerName -eq 'ypool-nas' }

        Dismount-SyzygyLabStorage -Config $script:RemovalConfig -LocalTarget $script:LocalRemovalRoot -Confirm:$false 6>$null

        Should -Invoke -ModuleName Test.LabStorageSetup Dismount-PoolStorageShare -Times 0 -Exactly
    }
}

Describe 'the storage a lab start requires' {
    BeforeEach {
        $script:ConfigPath = Join-Path $TestDrive "gap-$([guid]::NewGuid().ToString('N')).yml"
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageStoredCredential { $Config.NetworkUser -ne 'no-password' }
    }
    It 'reports nothing when both tiers are set and their passwords are stored' {
        Write-StorageConfig -Path $script:ConfigPath -Storage $script:Complete
        @(Get-LabStorageGap -ConfigPath $script:ConfigPath).Count | Should -Be 0
    }
    It 'names both tiers when test.config.yml does not exist yet' {
        $gaps = @(Get-LabStorageGap -ConfigPath (Join-Path $TestDrive 'absent.yml'))
        $gaps.Count | Should -Be 2
        ($gaps -join "`n") | Should -Match 'poolStorageNetworkPath'
        ($gaps -join "`n") | Should -Match 'stashStorageNetworkPath'
    }
    It 'names the stash tier the stash service needs when only the pool is set' {
        $storage = @{} + $script:Complete
        $storage.Remove('stashStorageNetworkPath')
        Write-StorageConfig -Path $script:ConfigPath -Storage $storage
        $gaps = @(Get-LabStorageGap -ConfigPath $script:ConfigPath)
        $gaps.Count | Should -Be 1
        $gaps[0] | Should -Match '^stash storage for the stash service'
    }
    It 'names an account whose password is not in the vault' {
        $storage = @{} + $script:Complete
        $storage.poolStorageSmbAccount = 'no-password'
        Write-StorageConfig -Path $script:ConfigPath -Storage $storage
        $gaps = @(Get-LabStorageGap -ConfigPath $script:ConfigPath)
        $gaps.Count | Should -Be 1
        $gaps[0] | Should -Match "account 'no-password' has no password"
    }
    It 'gates on the same functions the service starts gate on' {
        $start = [IO.File]::ReadAllText((Join-Path $script:RepoRoot 'operate/service/Start-ExtensionService.ps1'))
        foreach ($gate in @('Get-YurunaStashStorageConfig', 'Get-YurunaPoolStorageConfig', 'Test-PoolStorageStoredCredential')) {
            $start | Should -Match ([regex]::Escape($gate)) -Because "the service start gates on $gate, which the lab check reads too"
        }
    }
}

Describe 'a lab start asks for missing storage before any service VM' {
    BeforeEach {
        $script:Root = Join-Path $TestDrive "repo-$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $script:Root 'config/current') -Force | Out-Null
        $script:GapCalls = 0
        $script:GapAnswers = [Collections.Generic.Queue[object]]::new()
        Mock -ModuleName Test.LabStorageSetup Import-LabStorageDependency { }
        Mock -ModuleName Test.LabStorageSetup Get-LabStorageGap { $script:GapCalls++; $script:GapAnswers.Dequeue() }
        Mock -ModuleName Test.LabStorageSetup Test-YurunaCanPrompt { $true }
        Mock -ModuleName Test.LabStorageSetup Read-LabStorageChoice { 'nas' }
        Mock -ModuleName Test.LabStorageSetup Read-LabStorageText { $Default }
        Mock -ModuleName Test.LabStorageSetup Get-YurunaConfigContent { $null }
        Mock -ModuleName Test.LabStorageSetup Update-YurunaConfigDocument { [pscustomobject]@{ Seeded = $true; Removed = @() } }
        Mock -ModuleName Test.LabStorageSetup Resolve-LabNasStorageTier {
            @([pscustomobject]@{ Kind = 'pool'; ConfigPrefix = 'poolStorage'; NetworkPath = $(if ($NetworkPath) { $NetworkPath } else { '//nas/work/pool' }); NetworkUser = $(if ($NetworkUser) { $NetworkUser } else { 'yuruna-pool' }); LocalPath = '/mnt/pool' },
              [pscustomobject]@{ Kind = 'stash'; ConfigPrefix = 'stashStorage'; NetworkPath = $(if ($StashNetworkPath) { $StashNetworkPath } else { '//nas/work/stash' }); NetworkUser = $(if ($StashNetworkUser) { $StashNetworkUser } else { 'yuruna-stash' }); LocalPath = '/mnt/stash' })
        }
        $script:TierCalls = [Collections.Generic.List[string]]::new()
        Mock -ModuleName Test.LabStorageSetup Read-LabNasTier { $script:TierCalls.Add($Kind); [pscustomobject]@{ Kind = $Kind } }
        Mock -ModuleName Test.LabStorageSetup Set-LabNasStorageConfig { $true }
        Mock -ModuleName Test.LabStorageSetup Invoke-LabLocalStorageSetup { 0 }
        $script:NameAnswers = [Collections.Generic.Queue[object]]::new()
        Mock -ModuleName Test.LabStorageSetup Get-LabNasConfiguredTier { [pscustomobject]@{ Kind = 'pool'; NetworkPath = '//ypool-nas/work/pool' } }
        Mock -ModuleName Test.LabStorageSetup Get-LabNasUnresolvedServer { if ($script:NameAnswers.Count) { $script:NameAnswers.Dequeue() } }
        Mock -ModuleName Test.LabStorageSetup Read-LabNasAddress { [ordered]@{} }
        Mock -ModuleName Test.LabStorageSetup Set-LabNasHostAlias { }
    }
    It 'asks nothing and writes nothing when the storage is ready' {
        $script:GapAnswers.Enqueue(@())
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' | Should -BeTrue
        Should -Invoke -ModuleName Test.LabStorageSetup Read-LabStorageChoice -Times 0
        Should -Invoke -ModuleName Test.LabStorageSetup Set-LabNasStorageConfig -Times 0
    }
    It 'stops at once, naming every gap, when nobody can be asked' {
        $script:GapAnswers.Enqueue(@('pool gap fixture', 'stash gap fixture'))
        Mock -ModuleName Test.LabStorageSetup Test-YurunaCanPrompt { $false }
        { Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' } |
            Should -Throw -ExpectedMessage '*pool gap fixture*stash gap fixture*Nothing was started.'
        Should -Invoke -ModuleName Test.LabStorageSetup Read-LabStorageChoice -Times 0
        Should -Invoke -ModuleName Test.LabStorageSetup Set-LabNasStorageConfig -Times 0
        Should -Invoke -ModuleName Test.LabStorageSetup Invoke-LabLocalStorageSetup -Times 0
    }
    It 'reports the gaps under -WhatIf without asking or writing' {
        $script:GapAnswers.Enqueue(@('stash gap fixture'))
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' -WhatIf -WarningVariable warned 3>$null | Should -BeFalse
        ($warned -join ' ') | Should -Match 'stash gap fixture'
        Should -Invoke -ModuleName Test.LabStorageSetup Read-LabStorageChoice -Times 0
        Should -Invoke -ModuleName Test.LabStorageSetup Read-LabNasTier -Times 0
    }
    It 'creates the configuration, then asks and tests the pool share before the stash share, on a fresh checkout' {
        $script:GapAnswers.Enqueue(@('pool gap fixture', 'stash gap fixture'))
        $script:GapAnswers.Enqueue(@())
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' 6>$null | Should -BeTrue
        Should -Invoke -ModuleName Test.LabStorageSetup Update-YurunaConfigDocument -Times 1 -Exactly -ParameterFilter {
            $ID -eq 'test-config' -and $Writer -eq 'lab-storage-setup'
        }
        $script:TierCalls -join ',' | Should -BeExactly 'pool,stash'
        Should -Invoke -ModuleName Test.LabStorageSetup Read-LabNasTier -Times 2 -Exactly -ParameterFilter {
            $ConfigPath -eq (Join-Path $script:Root 'config/current/test.config.yml') -and $RepoRoot -eq $script:Root -and $HostPlatform -eq 'host.ubuntu.kvm' }
        $script:GapCalls | Should -Be 2 -Because 'the storage is checked again after it is configured'
    }
    It 'stops before the stash share and before any service when the pool share cannot be tested' {
        $script:GapAnswers.Enqueue(@('pool gap fixture', 'stash gap fixture'))
        Mock -ModuleName Test.LabStorageSetup Read-LabNasTier { $script:TierCalls.Add($Kind); throw 'This machine cannot mount the NAS shares to test them: fixture. Nothing was started.' }
        { Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' } | Should -Throw -ExpectedMessage '*cannot mount the NAS shares to test them*'
        $script:TierCalls -join ',' | Should -BeExactly 'pool'
        $script:GapCalls | Should -Be 1
    }
    It 'asks only for the address of a NAS name this machine does not resolve when the settings are complete' {
        $unresolved = [pscustomobject]@{ Server = 'ypool-nas'; Gap = 'pool name gap fixture' }
        $script:GapAnswers.Enqueue(@())
        $script:NameAnswers.Enqueue($unresolved)
        $script:GapAnswers.Enqueue(@())
        Mock -ModuleName Test.LabStorageSetup Read-LabNasAddress { [ordered]@{ 'ypool-nas' = '192.0.2.25' } }
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' | Should -BeTrue
        Should -Invoke -ModuleName Test.LabStorageSetup Read-LabStorageChoice -Times 0
        Should -Invoke -ModuleName Test.LabStorageSetup Set-LabNasStorageConfig -Times 0
        Should -Invoke -ModuleName Test.LabStorageSetup Read-LabNasAddress -Times 1 -Exactly -ParameterFilter { $Tier[0].NetworkPath -eq '//ypool-nas/work/pool' }
        Should -Invoke -ModuleName Test.LabStorageSetup Set-LabNasHostAlias -Times 1 -Exactly -ParameterFilter { $Address['ypool-nas'] -eq '192.0.2.25' -and $RepoRoot -eq $script:Root }
    }
    It 'stops, naming a NAS name it cannot resolve and the hosts-file fix, when nobody can be asked' {
        $script:GapAnswers.Enqueue(@())
        $script:NameAnswers.Enqueue([pscustomobject]@{ Server = 'ypool-nas'; Gap = 'pool name gap fixture' })
        Mock -ModuleName Test.LabStorageSetup Test-YurunaCanPrompt { $false }
        { Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' } |
            Should -Throw -ExpectedMessage '*pool name gap fixture*Set-HostAlias.ps1 -Hostname <name> -IPAddress <NAS address>*Nothing was started.'
        Should -Invoke -ModuleName Test.LabStorageSetup Set-LabNasHostAlias -Times 0
    }
    It 'stops when a NAS name still does not resolve after the questions' {
        $script:GapAnswers.Enqueue(@())
        $script:NameAnswers.Enqueue([pscustomobject]@{ Server = 'ypool-nas'; Gap = 'pool name gap fixture' })
        $script:GapAnswers.Enqueue(@())
        $script:NameAnswers.Enqueue([pscustomobject]@{ Server = 'ypool-nas'; Gap = 'pool name gap fixture' })
        { Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' } | Should -Throw -ExpectedMessage '*still not ready*pool name gap fixture*'
    }
    It 'sets up local shares through New-LocalLabStorage.ps1 and stops when it fails' {
        $script:GapAnswers.Enqueue(@('pool gap fixture'))
        $script:GapAnswers.Enqueue(@())
        Mock -ModuleName Test.LabStorageSetup Read-LabStorageChoice { 'local' }
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' | Should -BeTrue
        Should -Invoke -ModuleName Test.LabStorageSetup Invoke-LabLocalStorageSetup -Times 1 -Exactly
        Should -Invoke -ModuleName Test.LabStorageSetup Set-LabNasStorageConfig -Times 0

        $script:GapAnswers.Enqueue(@('pool gap fixture'))
        Mock -ModuleName Test.LabStorageSetup Invoke-LabLocalStorageSetup { 1 }
        { Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' } | Should -Throw -ExpectedMessage '*exited with code 1*'
    }
}

Describe 'redefining complete lab storage' {
    BeforeEach {
        $script:RedefineRoot = Join-Path $TestDrive "redefine-$([guid]::NewGuid().ToString('N'))"
        $null = New-Item -ItemType Directory -Path (Join-Path $script:RedefineRoot 'config/current') -Force
        $script:ConfigPath = Join-Path $script:RedefineRoot 'config/current/test.config.yml'
        Write-StorageConfig -Path $script:ConfigPath -Storage $script:Complete
        $script:Original = [IO.File]::ReadAllText($script:ConfigPath)
        Mock -ModuleName Test.LabStorageSetup Import-LabStorageDependency { }
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageStoredCredential { $true }
        Mock -ModuleName Test.LabStorageSetup Get-LabNasUnresolvedServer { }
        Mock -ModuleName Test.LabStorageSetup Test-YurunaCanPrompt { $true }
        Mock -ModuleName Test.LabStorageSetup Read-LabStorageChoice { throw 'Existing storage should go straight to both share questions.' }
        Mock -ModuleName Test.LabStorageSetup Read-LabStorageText { $Default }
        Mock -ModuleName Test.LabStorageSetup Read-LabNasPassword { }
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageHostResolvable { $true }
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageMountEntry { $false }
        Mock -ModuleName Test.LabStorageSetup Dismount-PoolStorageShare { @{ Ok = $true } }
        Mock -ModuleName Test.LabStorageSetup Invoke-LabNasLoginProbe { '' }
        Mock -ModuleName Test.LabStorageSetup Save-LabNasCredential { throw 'An unchanged password must not be rewritten.' }
    }
    It 'asks both share paths, accounts and passwords and preserves the file on Enter' {
        Initialize-LabStorage -RepoRoot $script:RedefineRoot -HostPlatform 'host.ubuntu.kvm' -Redefine -Confirm:$false 6>$null | Should -BeTrue
        Should -Invoke -ModuleName Test.LabStorageSetup Read-LabStorageText -Times 4 -Exactly
        Should -Invoke -ModuleName Test.LabStorageSetup Read-LabNasPassword -Times 1 -Exactly -ParameterFilter { $User -eq 'pool-user' }
        Should -Invoke -ModuleName Test.LabStorageSetup Read-LabNasPassword -Times 1 -Exactly -ParameterFilter { $User -eq 'stash-user' }
        [IO.File]::ReadAllText($script:ConfigPath) | Should -BeExactly $script:Original
        Test-Path -LiteralPath (Resolve-StorageConfigHistoryDirectory -ConfigPath $script:ConfigPath) | Should -BeFalse
    }
    It 'reports and backs up an explicit replacement while preserving the other settings' {
        Mock -ModuleName Test.LabStorageSetup Read-LabStorageText { '//replacement/work/pool' } -ParameterFilter { $Question -eq 'NAS share for the pool' }
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageMountEntry { $Config.LocalPath -eq '/mnt/fixture-pool' }
        Initialize-LabStorage -RepoRoot $script:RedefineRoot -HostPlatform 'host.ubuntu.kvm' -Redefine -Confirm:$false -InformationVariable told 6>$null | Should -BeTrue
        Should -Invoke -ModuleName Test.LabStorageSetup Dismount-PoolStorageShare -Times 1 -Exactly -ParameterFilter { $MountPoint -eq '/mnt/fixture-pool' }
        $doc = [IO.File]::ReadAllText($script:ConfigPath) | ConvertFrom-Yaml
        $doc.networkStorage.poolStorageNetworkPath | Should -BeExactly '//replacement/work/pool'
        $doc.networkStorage.poolStorageSmbAccount | Should -BeExactly 'pool-user'
        $doc.networkStorage.poolStorageMountPoint | Should -BeExactly '/mnt/fixture-pool'
        $doc.networkStorage.stashStorageNetworkPath | Should -BeExactly '//nas/work/stash'
        $doc.repositories.projectUrl | Should -BeExactly 'file:///operator/project'
        @($told | ForEach-Object { [string]$_.MessageData }) | Should -Contain 'networkStorage.poolStorageNetworkPath: //nas/work/pool -> //replacement/work/pool'
        $history = @(Get-ChildItem -LiteralPath (Resolve-StorageConfigHistoryDirectory -ConfigPath $script:ConfigPath) -File)
        $history.Count | Should -Be 1
        [IO.File]::ReadAllText($history[0].FullName) | Should -BeExactly $script:Original
    }
    It 'preserves the previous share configuration when the mounted share is busy' {
        Mock -ModuleName Test.LabStorageSetup Read-LabStorageText { '//replacement/work/pool' } -ParameterFilter { $Question -eq 'NAS share for the pool' }
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageMountEntry { $true }
        Mock -ModuleName Test.LabStorageSetup Dismount-PoolStorageShare { @{ Ok = $false; Busy = $true; Detail = 'busy' } }
        { Initialize-LabStorage -RepoRoot $script:RedefineRoot -HostPlatform 'host.ubuntu.kvm' -Redefine -Confirm:$false } | Should -Throw '*busy*'
        [IO.File]::ReadAllText($script:ConfigPath) | Should -BeExactly $script:Original
        Should -Invoke -ModuleName Test.LabStorageSetup Invoke-LabNasLoginProbe -Times 0 -Exactly
    }
}

Describe 'each NAS share is asked with its account and password and mounted at once' {
    BeforeAll {
        Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.HostConfigSync.psm1') -Force -Global -DisableNameChecking
        Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.Lab.psm1') -Force -Global -DisableNameChecking
    }
    BeforeEach {
        $script:Root = Join-Path $TestDrive "repo-$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path (Join-Path $script:Root 'config/current') -Force | Out-Null
        $script:GapAnswers = [Collections.Generic.Queue[object]]::new()
        $script:GapAnswers.Enqueue(@('pool gap fixture', 'stash gap fixture'))
        $script:GapAnswers.Enqueue(@())
        $script:ExistingConfig = $null
        $script:Stored = @{}
        $script:Resolvable = @('ypool-nas', 'ystash-nas', 'ypol-nas', 'operator-nas')
        $script:Replies = [Collections.Generic.Queue[string]]::new()
        $script:Logins = [Collections.Generic.Queue[string]]::new()
        # One ordered list of questions, writes, mount tests and stored
        # passwords, so each case proves when each happens, not only that it did.
        $script:Events = [Collections.Generic.List[string]]::new()
        Mock -ModuleName Test.LabStorageSetup Import-LabStorageDependency { }
        Mock -ModuleName Test.LabStorageSetup Get-LabStorageGap { $script:GapAnswers.Dequeue() }
        Mock -ModuleName Test.LabStorageSetup Get-LabNasConfiguredTier { }
        Mock -ModuleName Test.LabStorageSetup Get-LabNasUnresolvedServer { }
        Mock -ModuleName Test.LabStorageSetup Test-YurunaCanPrompt { $true }
        Mock -ModuleName Test.LabStorageSetup Assert-YurunaPromptable { }
        Mock -ModuleName Test.LabStorageSetup Read-LabStorageChoice { 'nas' }
        Mock -ModuleName Test.LabStorageSetup Get-YurunaConfigContent { $script:ExistingConfig }
        Mock -ModuleName Test.LabStorageSetup Update-YurunaConfigDocument { [pscustomobject]@{ Seeded = $true; Removed = @() } }
        Mock -ModuleName Test.LabStorageSetup Get-YurunaMachineCredential { [string]$script:Stored[$LogicalUser] }
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageHostResolvable { $script:Resolvable -contains $ServerName }
        # Running out of replies means a question was asked more often than the
        # case expects, which Dequeue reports by throwing.
        Mock -ModuleName Test.LabStorageSetup Read-Host {
            $script:Events.Add("ask $Prompt")
            $reply = $script:Replies.Dequeue()
            if (-not $AsSecureString) { return $reply }
            $Prompt | Should -MatchExactly '\nPassword\z'
            $secure = [securestring]::new()
            foreach ($c in $reply.ToCharArray()) { $secure.AppendChar($c) }
            $secure
        }
        Mock -ModuleName Test.LabStorageSetup Set-YurunaHostAlias { $script:Events.Add("alias $($Name -join ',') $IPAddress"); 1 }
        Mock -ModuleName Test.LabStorageSetup Set-LabNasStorageConfig { $script:Events.Add("config $(@($Tier.NetworkPath) -join ',') $(@($Tier.NetworkUser) -join ',')"); $true }
        Mock -ModuleName Test.LabStorageSetup Invoke-LabNasLoginProbe {
            $plain = if ($Password) { [Net.NetworkCredential]::new('', $Password).Password } else { '(stored)' }
            $script:Events.Add("login $($Tier.NetworkPath) $($Tier.NetworkUser) $plain")
            $script:Logins.Dequeue()
        }
        Mock -ModuleName Test.LabStorageSetup Save-LabNasCredential { $script:Events.Add("save $User $([Net.NetworkCredential]::new('', $Password).Password)") }
    }
    It 'puts only the password label on the input line during NAS setup' {
        $script:Stored = @{ 'stash-user' = 'stored-secret' }
        $script:Replies.Enqueue('new-secret')
        $script:Replies.Enqueue('')
        Initialize-LabNasCredential -Tier @(@{ NetworkUser = 'pool-user' }, @{ NetworkUser = 'stash-user' }) -Confirm:$false
        $script:Events | Should -BeExactly @(
            "ask NAS password for 'pool-user'`nPassword", 'save pool-user new-secret',
            "ask NAS password for 'stash-user'. To keep the saved password, push Enter.`nPassword"
        )
        Should -Invoke -ModuleName Test.LabStorageSetup Read-Host -Times 2 -Exactly -ParameterFilter { $AsSecureString }
    }
    It 'asks, writes and tests the pool share before it asks for the stash share, with the conventional values on a fresh checkout' {
        foreach ($reply in @('', '', 'pool-secret', '', '', 'stash-secret')) { $script:Replies.Enqueue($reply) }
        $script:Logins.Enqueue(''); $script:Logins.Enqueue('')
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' 6>$null | Should -BeTrue
        $script:Events | Should -Be @(
            'ask NAS share for the pool [//ypool-nas/work/yuruna.pool]', 'ask Pool NAS account [yuruna-pool]', "ask NAS password for 'yuruna-pool'`nPassword",
            'config //ypool-nas/work/yuruna.pool yuruna-pool', 'login //ypool-nas/work/yuruna.pool yuruna-pool pool-secret', 'save yuruna-pool pool-secret',
            'ask NAS share for the stash [//ystash-nas/work/yuruna.stash]', 'ask Stash NAS account [yuruna-stash]', "ask NAS password for 'yuruna-stash'`nPassword",
            'config //ystash-nas/work/yuruna.stash yuruna-stash', 'login //ystash-nas/work/yuruna.stash yuruna-stash stash-secret', 'save yuruna-stash stash-secret')
    }
    It 'shows and keeps the configured shares, accounts and stored passwords, and stores nothing' {
        $script:ExistingConfig = @{ networkStorage = @{
                poolStorageNetworkPath = '//operator-nas/share/pool'; poolStorageSmbAccount = 'operator-pool'; poolStorageMountPoint = '/mnt/operator-pool'
                stashStorageNetworkPath = '//operator-nas/share/stash'; stashStorageSmbAccount = 'operator-stash'; stashStorageMountPoint = '/mnt/operator-stash' } }
        $script:Stored = @{ 'operator-pool' = 'stored-pool'; 'operator-stash' = 'stored-stash' }
        foreach ($reply in @('', '', '', '', '', '')) { $script:Replies.Enqueue($reply) }
        $script:Logins.Enqueue(''); $script:Logins.Enqueue('')
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' 6>$null | Should -BeTrue
        $script:Events | Should -Be @(
            'ask NAS share for the pool [//operator-nas/share/pool]', 'ask Pool NAS account [operator-pool]',
            "ask NAS password for 'operator-pool'. To keep the saved password, push Enter.`nPassword",
            'config //operator-nas/share/pool operator-pool', 'login //operator-nas/share/pool operator-pool (stored)',
            'ask NAS share for the stash [//operator-nas/share/stash]', 'ask Stash NAS account [operator-stash]',
            "ask NAS password for 'operator-stash'. To keep the saved password, push Enter.`nPassword",
            'config //operator-nas/share/stash operator-stash', 'login //operator-nas/share/stash operator-stash (stored)')
        Should -Invoke -ModuleName Test.LabStorageSetup Set-LabNasStorageConfig -Times 1 -Exactly -ParameterFilter { $Tier[0].LocalPath -ceq '/mnt/operator-pool' }
    }
    It 'authorizes every configured tier when it tests one login' {
        $script:ExistingConfig = @{ networkStorage = @{
                poolStorageNetworkPath = '//operator-nas/share/pool'; poolStorageSmbAccount = 'operator-pool'; poolStorageMountPoint = '/mnt/operator-pool'
                stashStorageNetworkPath = '//operator-nas/share/stash'; stashStorageSmbAccount = 'operator-stash'; stashStorageMountPoint = '/mnt/operator-stash' } }
        $script:Stored = @{ 'operator-pool' = 'stored-pool'; 'operator-stash' = 'stored-stash' }
        foreach ($reply in @('', '', '', '', '', '')) { $script:Replies.Enqueue($reply) }
        $script:Logins.Enqueue(''); $script:Logins.Enqueue('')
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' 6>$null | Should -BeTrue
        Should -Invoke -ModuleName Test.LabStorageSetup Invoke-LabNasLoginProbe -Times 2 -Exactly -ParameterFilter {
            ($SudoTier.NetworkPath -join ',') -ceq '//operator-nas/share/pool,//operator-nas/share/stash' -and
            ($SudoTier.LocalPath -join ',') -ceq '/mnt/operator-pool,/mnt/operator-stash' }
    }
    It 'shows why a share did not mount and asks every value again, showing what was typed, and stores only the password that mounted' {
        foreach ($reply in @('//ypol-nas/work/yuruna.pool', 'yuruna-pol', 'wrong-secret',
                '//ypool-nas/work/yuruna.pool', 'yuruna-pool', 'pool-secret', '', '', 'stash-secret')) { $script:Replies.Enqueue($reply) }
        foreach ($login in @('mount error(13): Permission denied', '', '')) { $script:Logins.Enqueue($login) }
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' -WarningVariable warned 3>$null 6>$null | Should -BeTrue
        @($script:Events)[0..10] | Should -Be @(
            'ask NAS share for the pool [//ypool-nas/work/yuruna.pool]', 'ask Pool NAS account [yuruna-pool]', "ask NAS password for 'yuruna-pol'`nPassword",
            'config //ypol-nas/work/yuruna.pool yuruna-pol', 'login //ypol-nas/work/yuruna.pool yuruna-pol wrong-secret',
            'ask NAS share for the pool [//ypol-nas/work/yuruna.pool]', 'ask Pool NAS account [yuruna-pol]', "ask NAS password for 'yuruna-pool'`nPassword",
            'config //ypool-nas/work/yuruna.pool yuruna-pool', 'login //ypool-nas/work/yuruna.pool yuruna-pool pool-secret', 'save yuruna-pool pool-secret')
        @($script:Events -like 'save *') | Should -Be @('save yuruna-pool pool-secret', 'save yuruna-stash stash-secret') -Because 'a password the NAS refused is never stored'
        @($warned) | Should -HaveCount 1
        "$($warned[0])" | Should -BeExactly "The pool share '//ypol-nas/work/yuruna.pool' did not mount as 'yuruna-pol': mount error(13): Permission denied"
        # The mount point derived from the mistyped server name follows the correction.
        Should -Invoke -ModuleName Test.LabStorageSetup Set-LabNasStorageConfig -Times 1 -Exactly -ParameterFilter { $Tier[0].LocalPath -ceq '/mnt/ypol-nas' }
        Should -Invoke -ModuleName Test.LabStorageSetup Set-LabNasStorageConfig -Times 1 -Exactly -ParameterFilter { $Tier[0].LocalPath -ceq '/mnt/ypool-nas' }
    }
    It 'keeps the password just entered on Enter when only the share was mistyped' {
        foreach ($reply in @('//ypool-nas/work/yuruna.pol', '', 'pool-secret', '//ypool-nas/work/yuruna.pool', '', '', '', '', 'stash-secret')) { $script:Replies.Enqueue($reply) }
        foreach ($login in @('mount error(2): No such file or directory', '', '')) { $script:Logins.Enqueue($login) }
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' 3>$null 6>$null | Should -BeTrue
        @($script:Events -match "^(ask NAS password for 'yuruna-pool'|login //ypool|save yuruna-pool)") | Should -Be @(
            "ask NAS password for 'yuruna-pool'`nPassword", 'login //ypool-nas/work/yuruna.pol yuruna-pool pool-secret',
            "ask NAS password for 'yuruna-pool'. To keep the password you entered, push Enter.`nPassword", 'login //ypool-nas/work/yuruna.pool yuruna-pool pool-secret',
            'save yuruna-pool pool-secret')
    }
    It 'asks for the password again when Enter answers it for an account without one' {
        foreach ($reply in @('', '', '', 'pool-secret', '', '', 'stash-secret')) { $script:Replies.Enqueue($reply) }
        $script:Logins.Enqueue(''); $script:Logins.Enqueue('')
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' -WarningVariable warned 3>$null 6>$null | Should -BeTrue
        @($script:Events -like "ask NAS password for 'yuruna-pool'*") | Should -HaveCount 2
        "$($warned[0])" | Should -BeExactly 'A password is required.'
        $script:Events | Should -Contain 'login //ypool-nas/work/yuruna.pool yuruna-pool pool-secret'
    }
    It 'reuses the password typed for the pool when the stash uses the same account' {
        foreach ($reply in @('', 'nas-user', 'shared-secret', '', 'nas-user', '')) { $script:Replies.Enqueue($reply) }
        $script:Logins.Enqueue(''); $script:Logins.Enqueue('')
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' 6>$null | Should -BeTrue
        $script:Events | Should -Contain "ask NAS password for 'nas-user'. To keep the password you entered, push Enter.`nPassword"
        $script:Events | Should -Contain 'login //ystash-nas/work/yuruna.stash nas-user shared-secret'
    }
    It 'asks for the address of a NAS name this machine does not resolve before the test, and again with it shown after a failure' {
        $script:Resolvable = @('ystash-nas')
        foreach ($reply in @('', '', 'pool-secret', '192.0.2.24', '', '', '', '192.0.2.42', '', '', 'stash-secret')) { $script:Replies.Enqueue($reply) }
        foreach ($login in @('mount error(113): could not connect to ypool-nas', '', '')) { $script:Logins.Enqueue($login) }
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' -InformationVariable told 3>$null 6>$null | Should -BeTrue
        @($script:Events)[0..14] | Should -Be @(
            'ask NAS share for the pool [//ypool-nas/work/yuruna.pool]', 'ask Pool NAS account [yuruna-pool]', "ask NAS password for 'yuruna-pool'`nPassword",
            "ask IP address of the NAS 'ypool-nas'", 'alias ypool-nas 192.0.2.24',
            'config //ypool-nas/work/yuruna.pool yuruna-pool', 'login //ypool-nas/work/yuruna.pool yuruna-pool pool-secret',
            'ask NAS share for the pool [//ypool-nas/work/yuruna.pool]', 'ask Pool NAS account [yuruna-pool]',
            "ask NAS password for 'yuruna-pool'. To keep the password you entered, push Enter.`nPassword",
            "ask IP address of the NAS 'ypool-nas' [192.0.2.24]", 'alias ypool-nas 192.0.2.42',
            'config //ypool-nas/work/yuruna.pool yuruna-pool', 'login //ypool-nas/work/yuruna.pool yuruna-pool pool-secret', 'save yuruna-pool pool-secret')
        @($script:Events -like 'ask IP address*') | Should -HaveCount 2 -Because 'the stash NAS name resolves'
        $reports = @($told | ForEach-Object { "$($_.MessageData)" } | Where-Object { $_ -like 'hosts file *' })
        $reports | Should -Be @('hosts file ypool-nas: (does not resolve) -> 192.0.2.24', 'hosts file ypool-nas: 192.0.2.24 -> 192.0.2.42')
    }
}

Describe 'Syzygy invokes the local storage setup' {
    It 'passes the lab folder and reports only the child exit code' {
        $root = Join-Path $TestDrive 'local-launch'
        $lab = New-Item -ItemType Directory -Path (Join-Path $root 'operate/lab') -Force
        Set-Content -LiteralPath (Join-Path $lab.FullName 'New-LocalLabStorage.ps1') -Value @'
param([string]$LabFolder, [switch]$Redefine)
Write-Output 'The fixture created the storage folders.'
if ($LabFolder -eq 'labs/local' -and $Redefine) { exit 0 }
exit 19
'@
        $result = @(InModuleScope Test.LabStorageSetup -Parameters @{ FixtureRoot = $root } {
            Invoke-LabLocalStorageSetup -RepoRoot $FixtureRoot -LabFolder 'labs/local' -Redefine
        })
        $result | Should -HaveCount 1
        $result[0] | Should -Be 0
    }
}

Describe 'Syzygy provisions both NAS tiers beneath the lab folder' {
    BeforeAll {
        Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.HostConfigSync.psm1') -Force -Global -DisableNameChecking
        Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.Lab.psm1') -Force -Global -DisableNameChecking
    }
    BeforeEach {
        $script:Root = Join-Path $TestDrive "namespace-$([guid]::NewGuid().ToString('N'))"
        $null = New-Item -ItemType Directory -Path (Join-Path $script:Root 'config/current') -Force
        $script:ConfigPath = Join-Path $script:Root 'config/current/test.config.yml'
        $emptyStorage = @{}
        foreach ($key in $script:Complete.Keys) { $emptyStorage[$key] = '' }
        Write-StorageConfig -Path $script:ConfigPath -Storage $emptyStorage
        $script:Events = [Collections.Generic.List[string]]::new()
        $script:Targets = [Collections.Generic.List[object]]::new()
        $script:PriorTargets = [Collections.Generic.List[string]]::new()
        $script:Reserved = [Collections.Generic.List[string]]::new()
        $script:CreateResult = $true
        Mock -ModuleName Test.LabStorageSetup Import-LabStorageDependency { }
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageStoredCredential { $true }
        Mock -ModuleName Test.LabStorageSetup Test-YurunaCanPrompt { $true }
        Mock -ModuleName Test.LabStorageSetup Get-LabNasUnresolvedServer { }
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageHostResolvable { $true }
        Mock -ModuleName Test.LabStorageSetup Read-LabStorageChoice { 'nas' }
        Mock -ModuleName Test.LabStorageSetup Read-LabStorageText { $script:Events.Add("ask $Question [$Default]"); $Default }
        Mock -ModuleName Test.LabStorageSetup Read-LabNasPassword {
            $password = [securestring]::new()
            foreach ($char in 'fixture-password'.ToCharArray()) { $password.AppendChar($char) }
            $password
        }
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageMountEntry { $false }
        Mock -ModuleName Test.LabStorageSetup Invoke-LabNasStorage {
            $after = [IO.File]::ReadAllText($script:ConfigPath) | ConvertFrom-Yaml
            $after.networkStorage.poolStorageNetworkPath | Should -BeExactly $Tier[0].NetworkPath
            $after.networkStorage.stashStorageNetworkPath | Should -BeExactly $Tier[1].NetworkPath
            $script:Events.Add('mount configured tiers')
        }
        Mock -ModuleName Test.LabStorageSetup Save-LabNasCredential { $script:Events.Add("save $User") }
        Mock -ModuleName Test.LabStorageSetup Initialize-PoolStorageTargetFolder {
            $script:Events.Add("provision $($Config.NetworkPath)")
            $script:Targets.Add($Config)
            $script:PriorTargets.Add([string]$PreviousConfig.NetworkPath)
            $script:Reserved.Add("$($Config.NetworkPath) reserves $(@($ReservedLocalPath) -join ',')")
            $SecurePassword | Should -Not -BeNullOrEmpty
            $ProvisionLabFolder | Should -BeTrue
            @{ ok = $true; created = $script:CreateResult }
        }
    }

    It 'asks for the <Folder> default and verifies both newly scoped SMB paths' -ForEach @(
        @{ HostPlatform = 'host.macos.utm'; Folder = 'syzygy/macos' }
        @{ HostPlatform = 'host.windows.hyper-v'; Folder = 'syzygy/windows' }
        @{ HostPlatform = 'host.ubuntu.kvm'; Folder = 'syzygy/ubuntu' }
    ) {
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform $HostPlatform -DefineLabFolder -Confirm:$false 6>$null | Should -BeTrue
        $pool = "//ypool-nas/work/$Folder/yuruna.pool"
        $stash = "//ystash-nas/work/$Folder/yuruna.stash"
        @($script:Events)[0] | Should -BeExactly "ask LabFolder [$Folder]"
        @($script:Events -like 'ask NAS parent directory*') | Should -Be @(
            'ask NAS parent directory for the pool [//ypool-nas/work]', 'ask NAS parent directory for the stash [//ystash-nas/work]')
        @($script:Events -notlike 'ask *') | Should -Be @(
            "provision $pool", "provision $stash", 'save yuruna-pool', 'save yuruna-stash', 'mount configured tiers')
        $doc = [IO.File]::ReadAllText($script:ConfigPath) | ConvertFrom-Yaml
        $doc.networkStorage.labFolder | Should -BeExactly $Folder
        $doc.repositories.projectUrl | Should -BeExactly 'file:///operator/project'
    }

    It 'asks for all three NAS logins before any mounts with <Mode> settings' -ForEach @(
        @{ Mode = 'fresh'; Parent = '//yimages-nas/work'; Account = 'yuruna-images'; Mount = '/mnt/yimages-nas' }
        @{ Mode = 'saved'; Parent = '//archive-nas/media'; Account = 'archive-user'; Mount = '/mnt/operator-images' }
    ) {
        $script:KeepImagesPassword = $Mode -eq 'saved'
        $script:ImagesPasswordText = 'fixture-images-password'
        if ($script:KeepImagesPassword) {
            Import-Module (Join-Path $script:RepoRoot 'framework/runner/extension/authentication/default.psm1') -Global -DisableNameChecking
            $storage = @{
                labFolder = 'syzygy/ubuntu'; 'downloadHeadStartSeconds' = 301
                poolStorageNetworkPath = '//ypool-nas/work/syzygy/ubuntu/yuruna.pool'; poolStorageSmbAccount = 'yuruna-pool'; poolStorageMountPoint = '/mnt/ypool-nas'
                stashStorageNetworkPath = '//ystash-nas/work/syzygy/ubuntu/yuruna.stash'; stashStorageSmbAccount = 'yuruna-stash'; stashStorageMountPoint = '/mnt/ystash-nas'
                imageStorageNetworkPath = "$Parent/yuruna.images"; imageStorageSmbAccount = $Account; imageStorageMountPoint = $Mount
            }
            Write-StorageConfig -Path $script:ConfigPath -Storage $storage
            $original = [IO.File]::ReadAllText($script:ConfigPath)
            Mock -ModuleName Test.LabStorageSetup Get-Password {
                $Username | Should -Match '^smb\.images\.[0-9a-f]{64}$'
                $ReadOnly | Should -BeTrue
                $script:ImagesPasswordText
            }
        }
        Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.CachingProxy.psm1') -Global -DisableNameChecking
        Mock -ModuleName Test.LabStorageSetup Import-Module { } -ParameterFilter { $Name -like '*Test.CachingProxy.psm1' }
        Mock -ModuleName Test.LabStorageSetup Initialize-CachingProxyGitMirrorToken { $false }
        Mock -ModuleName Test.LabStorageSetup Get-CachingProxyGitMirrorTokenStatus { @{ Configured = $false } }
        Mock -ModuleName Test.LabStorageSetup Read-SyzygyContinueChoice { $false }
        Mock -ModuleName Yuruna.Common Test-YurunaCanPrompt { $true }
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageStoredCredential { $script:KeepImagesPassword } -ParameterFilter { $Config.NetworkPath -like '*/yuruna.images' }
        Mock -ModuleName Test.LabStorageSetup Read-LabNasPassword {
            $script:Events.Add("ask NAS password for '$User'")
            [Net.NetworkCredential]::new('', 'fixture-password').SecurePassword
        }
        Mock -ModuleName Test.LabStorageSetup Read-Host {
            $AsSecureString | Should -BeTrue
            $script:Events.Add("ask $Prompt")
            if ($script:KeepImagesPassword) { return [securestring]::new() }
            [Net.NetworkCredential]::new('', $script:ImagesPasswordText).SecurePassword
        }

        $imagesReady = $null
        Initialize-SyzygyConfiguration -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' -ImagesReady ([ref]$imagesReady) -Confirm:$false 6>$null | Should -BeFalse
        $passwordPrompt = "ask NAS password for '$Account'"
        if ($script:KeepImagesPassword) { $passwordPrompt += '. To keep the saved password, push Enter.' }
        $passwordPrompt += "`nPassword"
        @($script:Events)[0..9] | Should -BeExactly @(
            'ask LabFolder [syzygy/ubuntu]',
            'ask NAS parent directory for the pool [//ypool-nas/work]', 'ask Pool NAS account [yuruna-pool]', "ask NAS password for 'yuruna-pool'",
            'ask NAS parent directory for the stash [//ystash-nas/work]', 'ask Stash NAS account [yuruna-stash]', "ask NAS password for 'yuruna-stash'",
            "ask NAS parent directory for images [$Parent]", "ask Images NAS account [$Account]", $passwordPrompt
        )
        $imagesReady | Should -BeTrue
        @($script:Targets | ForEach-Object NetworkPath) | Should -Contain "$Parent/yuruna.images"
        $doc = [IO.File]::ReadAllText($script:ConfigPath) | ConvertFrom-Yaml
        $doc.networkStorage.imageStorageSmbAccount | Should -BeExactly $Account
        $doc.networkStorage.imageStorageMountPoint | Should -BeExactly $Mount
        $doc.repositories.projectUrl | Should -BeExactly 'file:///operator/project'
        if ($script:KeepImagesPassword) {
            [IO.File]::ReadAllText($script:ConfigPath) | Should -BeExactly $original
            Should -Invoke -ModuleName Test.LabStorageSetup Save-LabNasCredential -Times 0 -Exactly -ParameterFilter { $VaultKey -like 'smb.images.*' }
        }
    }

    It 'reserves the other tier''s known mount point on <HostPlatform> while it verifies each tier' -ForEach @(
        # The Windows defaults are fixed drive letters. On Linux and macOS a
        # default mount point follows the share's server, and the stash is
        # asked after the pool, so the pool's check has none to reserve yet.
        @{ HostPlatform = 'host.windows.hyper-v'; Folder = 'syzygy/windows'; PoolReserves = 'z:'; StashReserves = 'y:' }
        @{ HostPlatform = 'host.ubuntu.kvm'; Folder = 'syzygy/ubuntu'; PoolReserves = ''; StashReserves = '/mnt/ypool-nas' }
        @{ HostPlatform = 'host.macos.utm'; Folder = 'syzygy/macos'; PoolReserves = ''; StashReserves = '~/.yuruna/mounts/pool/ypool-nas' }
    ) {
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform $HostPlatform -DefineLabFolder -Confirm:$false 6>$null | Should -BeTrue
        $script:Reserved | Should -Be @(
            "//ypool-nas/work/$Folder/yuruna.pool reserves $PoolReserves", "//ystash-nas/work/$Folder/yuruna.stash reserves $StashReserves")
    }

    It 'keeps the operator''s drive letters and reserves each one for the other tier' {
        $storage = @{}
        foreach ($key in $script:Complete.Keys) { $storage[$key] = '' }
        $storage.poolStorageMountPoint = 'P:'
        $storage.stashStorageMountPoint = 'Q:'
        Write-StorageConfig -Path $script:ConfigPath -Storage $storage
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.windows.hyper-v' -DefineLabFolder -Confirm:$false 6>$null | Should -BeTrue
        $script:Reserved | Should -Be @(
            '//ypool-nas/work/syzygy/windows/yuruna.pool reserves Q:', '//ystash-nas/work/syzygy/windows/yuruna.stash reserves P:')
        $doc = [IO.File]::ReadAllText($script:ConfigPath) | ConvertFrom-Yaml
        $doc.networkStorage.poolStorageMountPoint | Should -BeExactly 'P:'
        $doc.networkStorage.stashStorageMountPoint | Should -BeExactly 'Q:'
        $doc.repositories.projectUrl | Should -BeExactly 'file:///operator/project'
    }

    It 'fills only the blank drive letter and reserves the operator''s letter for the other tier' {
        $storage = @{}
        foreach ($key in $script:Complete.Keys) { $storage[$key] = '' }
        $storage.poolStorageMountPoint = 'P:'
        Write-StorageConfig -Path $script:ConfigPath -Storage $storage
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.windows.hyper-v' -DefineLabFolder -Confirm:$false 6>$null | Should -BeTrue
        $script:Reserved | Should -Be @(
            '//ypool-nas/work/syzygy/windows/yuruna.pool reserves z:', '//ystash-nas/work/syzygy/windows/yuruna.stash reserves P:')
        $doc = [IO.File]::ReadAllText($script:ConfigPath) | ConvertFrom-Yaml
        $doc.networkStorage.poolStorageMountPoint | Should -BeExactly 'P:'
        $doc.networkStorage.stashStorageMountPoint | Should -BeExactly 'z:'
        $doc.repositories.projectUrl | Should -BeExactly 'file:///operator/project'
    }

    Context 'a pool check that could not release its temporary mount' {
        BeforeEach {
            $script:ProvisionCalls = 0
            $script:FirstCopied = $false
            $script:ReleaseError = "Could not release network drive 'X:' (Windows error 2401). This network connection has files open or requests pending."
            # The mount the first check leaves, as the pool storage routine
            # returns it, and whether the mount table still lists it.
            $script:HeldMount = [pscustomobject]@{ NetworkPath = '//ypool-nas/work'; NetworkUser = 'yuruna-pool'; LocalPath = 'X:'; Mounted = $true }
            $script:HeldListed = $true
            $script:Refusals = 0
            $script:Made = @{}
            Mock -ModuleName Test.LabStorageSetup Initialize-PoolStorageTargetFolder {
                $script:Events.Add("provision $($Config.NetworkPath)")
                $script:PriorTargets.Add([string]$PreviousConfig.NetworkPath)
                # A directory is new only to the first check that reaches it.
                $created = -not $script:Made.Contains($Config.NetworkPath)
                $script:Made[$Config.NetworkPath] = $true
                $script:ProvisionCalls++
                if ($script:ProvisionCalls -eq 1) {
                    return @{ ok = $false; created = $created; copied = $script:FirstCopied; stage = 'unmount'; error = $script:ReleaseError; unreleased = @($script:HeldMount) }
                }
                @{ ok = $true; created = $created }
            }
            Mock -ModuleName Test.LabStorageSetup Test-PoolStorageMountEntry { $script:HeldListed } -ParameterFilter { $Config.LocalPath -eq $script:HeldMount.LocalPath }
            Mock -ModuleName Test.LabStorageSetup Dismount-PoolStorageLabMount {
                $script:Events.Add("unmount $($Config.LocalPath)")
                if ($script:Refusals -gt 0) {
                    $script:Refusals--
                    throw $script:ReleaseError
                }
                $script:HeldListed = $false
            }
        }

        It 'names the temporary mount, not the answers, and releases it before it checks the share again' {
            Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.windows.hyper-v' -DefineLabFolder -Confirm:$false `
                -WarningVariable warned -InformationVariable told 3>$null 6>$null | Should -BeTrue
            # The pool folder the first check made is not reported as one that other labs share.
            @($warned | ForEach-Object { "$_" }) | Should -Be @(
                "Checking the pool share '//ypool-nas/work/syzygy/windows/yuruna.pool' as 'yuruna-pool' left a temporary mount that could not be released: $script:ReleaseError")
            $said = @($told | ForEach-Object { [string]$_.MessageData })
            $said | Should -Contain 'Close any program that uses that mount, then press Enter at each question to check the share again.'
            $said | Should -Not -Contain 'Check each value and correct any typo; Enter keeps the value shown, and the password just entered.'
            @($script:Events -notlike 'ask *') | Should -Be @(
                'provision //ypool-nas/work/syzygy/windows/yuruna.pool', 'unmount X:', 'provision //ypool-nas/work/syzygy/windows/yuruna.pool',
                'provision //ystash-nas/work/syzygy/windows/yuruna.stash', 'save yuruna-pool', 'save yuruna-stash', 'mount configured tiers')
        }

        It 'names the check that left the mount again, and checks nothing, until that mount is released' {
            $script:Refusals = 1
            # The operator names another parent at the second questions.
            $script:PoolParents = 0
            Mock -ModuleName Test.LabStorageSetup Read-LabStorageText {
                $script:Events.Add("ask $Question [$Default]")
                $script:PoolParents++
                if ($script:PoolParents -eq 2) { '//ypool-nas/other' } else { $Default }
            } -ParameterFilter { $Question -eq 'NAS parent directory for the pool' }
            Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.windows.hyper-v' -DefineLabFolder -Confirm:$false `
                -WarningVariable warned -InformationVariable told 3>$null 6>$null | Should -BeTrue
            $left = "Checking the pool share '//ypool-nas/work/syzygy/windows/yuruna.pool' as 'yuruna-pool' left a temporary mount that could not be released: $script:ReleaseError"
            @($warned | ForEach-Object { "$_" }) | Should -Be @($left, $left)
            @($told | Where-Object { [string]$_.MessageData -eq 'Close any program that uses that mount, then press Enter at each question to check the share again.' }) |
                Should -HaveCount 2
            @($script:Events -notlike 'ask *') | Should -Be @(
                'provision //ypool-nas/work/syzygy/windows/yuruna.pool', 'unmount X:', 'unmount X:', 'provision //ypool-nas/other/syzygy/windows/yuruna.pool',
                'provision //ystash-nas/work/syzygy/windows/yuruna.stash', 'save yuruna-pool', 'save yuruna-stash', 'mount configured tiers')
            @($script:Events -like 'ask NAS parent directory for the pool *') | Should -HaveCount 3
        }

        It 'neither offers the previous data again nor calls the folder another lab''s after the check that copied it' {
            $storage = @{
                labFolder = 'syzygy/old'
                poolStorageNetworkPath = '//ypool-nas/work/syzygy/old/yuruna.pool'; poolStorageSmbAccount = 'yuruna-pool'; poolStorageMountPoint = 'y:'
                stashStorageNetworkPath = '//ystash-nas/work/syzygy/old/yuruna.stash'; stashStorageSmbAccount = 'yuruna-stash'; stashStorageMountPoint = 'z:'
            }
            Write-StorageConfig -Path $script:ConfigPath -Storage $storage
            $script:FirstCopied = $true
            Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.windows.hyper-v' -DefineLabFolder -LabFolder 'syzygy/windows' -Redefine `
                -Confirm:$false -WarningVariable warned 3>$null 6>$null | Should -BeTrue
            $script:PriorTargets | Should -Be @('//ypool-nas/work/syzygy/old/yuruna.pool', '', '//ystash-nas/work/syzygy/old/yuruna.stash')
            @($warned | ForEach-Object { "$_" } | Where-Object { $_ -notlike 'test.config.yml:* (writer setup-storage,*' }) | Should -Be @(
                "Checking the pool share '//ypool-nas/work/syzygy/windows/yuruna.pool' as 'yuruna-pool' left a temporary mount that could not be released: $script:ReleaseError")
        }

        It 'removes the folder of a temporary mount <How> before it checks the share again' -ForEach @(
            @{ How = 'it releases'; Listed = $true; Releases = 1 }
            @{ How = 'released by hand'; Listed = $false; Releases = 0 }
        ) {
            # A Linux or macOS temporary mount point is a folder of its own.
            $point = Join-Path $script:Root 'temporary-mount'
            $null = New-Item -ItemType Directory -Path $point
            $script:HeldMount.LocalPath = $point
            $script:HeldListed = $Listed
            Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' -DefineLabFolder -Confirm:$false 3>$null 6>$null | Should -BeTrue
            Test-Path -LiteralPath $point | Should -BeFalse
            @($script:Events -like 'unmount *').Count | Should -Be $Releases
            @($script:Events -like 'provision *').Count | Should -Be 3
        }
    }

    It 'asks to correct the answers when the share did not mount' {
        $script:ProvisionCalls = 0
        Mock -ModuleName Test.LabStorageSetup Initialize-PoolStorageTargetFolder {
            $script:Events.Add("provision $($Config.NetworkPath)")
            $script:ProvisionCalls++
            if ($script:ProvisionCalls -eq 1) { return @{ ok = $false; created = $false; error = 'fixture rejected login' } }
            @{ ok = $true; created = $true }
        }
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.windows.hyper-v' -DefineLabFolder -Confirm:$false `
            -WarningVariable warned -InformationVariable told 3>$null 6>$null | Should -BeTrue
        @($warned | ForEach-Object { "$_" }) | Should -Be @(
            "The pool share '//ypool-nas/work/syzygy/windows/yuruna.pool' did not mount as 'yuruna-pool': fixture rejected login")
        @($told | ForEach-Object { [string]$_.MessageData }) | Should -Contain 'Check each value and correct any typo; Enter keeps the value shown, and the password just entered.'
    }

    It 'changes both paths together and supplies the previous tiers for optional copying' {
        $previous = @{} + $script:Complete
        $previous.labFolder = 'labs/old'
        $previous.poolStorageNetworkPath = '//nas/work/pools/labs/old/yuruna.pool'
        $previous.stashStorageNetworkPath = '//nas/work/labs/old/yuruna.stash'
        Write-StorageConfig -Path $script:ConfigPath -Storage $previous
        $before = [IO.File]::ReadAllText($script:ConfigPath)
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.macos.utm' -DefineLabFolder -LabFolder 'labs/new' `
            -Redefine -Confirm:$false -InformationVariable told 6>$null | Should -BeTrue
        @($script:Events -like 'ask NAS parent directory*') | Should -Be @(
            'ask NAS parent directory for the pool [//nas/work/pools]', 'ask NAS parent directory for the stash [//nas/work]')
        $script:PriorTargets | Should -Be @($previous.poolStorageNetworkPath, $previous.stashStorageNetworkPath)
        @($script:Targets.NetworkPath) | Should -Be @('//nas/work/pools/labs/new/yuruna.pool', '//nas/work/labs/new/yuruna.stash')
        @($script:Targets.LocalPath) | Should -Be @('/mnt/fixture-pool', '/mnt/fixture-stash')
        @($told | ForEach-Object { [string]$_.MessageData }) | Should -Contain 'networkStorage.labFolder: labs/old -> labs/new'
        $history = @(Get-ChildItem -LiteralPath (Resolve-StorageConfigHistoryDirectory -ConfigPath $script:ConfigPath) -File)
        $history.Count | Should -Be 1
        [IO.File]::ReadAllText($history[0].FullName) | Should -BeExactly $before
        Should -Invoke -ModuleName Test.LabStorageSetup Read-LabStorageText -Times 0 -Exactly -ParameterFilter { $Question -eq 'LabFolder' }
    }

    It 'leaves the existing configuration and credentials intact if the second tier cannot be provisioned' {
        Write-StorageConfig -Path $script:ConfigPath -Storage $script:Complete
        $before = [IO.File]::ReadAllText($script:ConfigPath)
        Mock -ModuleName Test.LabStorageSetup Initialize-PoolStorageTargetFolder {
            @{ ok = $false; error = 'the selected NAS is unavailable' }
        } -ParameterFilter { $Config.NetworkPath -like '*/yuruna.stash' }
        Mock -ModuleName Test.LabStorageSetup Read-LabStorageText {
            if ($script:Retried) { throw 'Operator canceled after the NAS error.' }
            $script:Retried = $true; $Default
        } -ParameterFilter { $Question -eq 'NAS parent directory for the stash' }
        $script:Retried = $false
        { Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.macos.utm' -DefineLabFolder -Redefine -Confirm:$false 6>$null } |
            Should -Throw -ExpectedMessage '*Operator canceled*'
        [IO.File]::ReadAllText($script:ConfigPath) | Should -BeExactly $before
        Test-Path -LiteralPath (Resolve-StorageConfigHistoryDirectory -ConfigPath $script:ConfigPath) | Should -BeFalse
        Should -Invoke -ModuleName Test.LabStorageSetup Save-LabNasCredential -Times 0 -Exactly
        Should -Invoke -ModuleName Test.LabStorageSetup Invoke-LabNasStorage -Times 0 -Exactly
    }

    It 'reports a copy failure without asking for the NAS settings again' {
        Write-StorageConfig -Path $script:ConfigPath -Storage $script:Complete
        $before = [IO.File]::ReadAllText($script:ConfigPath)
        Mock -ModuleName Test.LabStorageSetup Initialize-PoolStorageTargetFolder {
            @{ ok = $false; stage = 'copy'; error = 'A different file already exists.' }
        } -ParameterFilter { $Config.NetworkPath -like '*/yuruna.stash' }
        Mock -ModuleName Test.LabStorageSetup Read-LabStorageText {
            if ($script:Retried) { throw 'The setup asked for the NAS settings again.' }
            $script:Retried = $true; $Default
        } -ParameterFilter { $Question -eq 'NAS parent directory for the stash' }
        $script:Retried = $false
        { Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.macos.utm' -DefineLabFolder -Redefine -Confirm:$false 6>$null } |
            Should -Throw -ExpectedMessage '*Could not copy the previous stash data*A different file already exists*'
        [IO.File]::ReadAllText($script:ConfigPath) | Should -BeExactly $before
        Should -Invoke -ModuleName Test.LabStorageSetup Save-LabNasCredential -Times 0 -Exactly
    }

    It 'accepts the existing directory with a visible warning and distinct mount points on one NAS' {
        $script:CreateResult = $false
        Mock -ModuleName Test.LabStorageSetup Read-LabStorageText { '//nas/work' } -ParameterFilter { $Question -like 'NAS parent directory*' }
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.macos.utm' -DefineLabFolder -Confirm:$false `
            -WarningVariable warned 3>$null 6>$null | Should -BeTrue
        @($script:Targets.LocalPath | Select-Object -Unique) | Should -HaveCount 2
        @($warned) | Should -HaveCount 2
        ($warned -join ' ') | Should -Match 'other labs'
    }

    It 'keeps prior credentials when the configuration writer fails' {
        Write-StorageConfig -Path $script:ConfigPath -Storage $script:Complete
        $before = [IO.File]::ReadAllText($script:ConfigPath)
        Mock -ModuleName Test.LabStorageSetup Set-LabNasStorageConfig { throw 'Could not write the fixture configuration.' }
        { Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.macos.utm' -DefineLabFolder -Redefine -Confirm:$false 6>$null } |
            Should -Throw -ExpectedMessage '*Could not write the fixture configuration*'
        [IO.File]::ReadAllText($script:ConfigPath) | Should -BeExactly $before
        Should -Invoke -ModuleName Test.LabStorageSetup Save-LabNasCredential -Times 0 -Exactly
    }

    It 'retries a saved NAS mount without asking for a new namespace' {
        $storage = @{} + $script:Complete
        $storage.labFolder = 'syzygy/macos'
        $storage.poolStorageNetworkPath = '//nas/work/syzygy/macos/yuruna.pool'
        $storage.stashStorageNetworkPath = '//nas/work/syzygy/macos/yuruna.stash'
        Write-StorageConfig -Path $script:ConfigPath -Storage $storage
        $before = [IO.File]::ReadAllText($script:ConfigPath)
        Mock -ModuleName Test.LabStorageSetup Test-YurunaCanPrompt { $false }
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.macos.utm' -DefineLabFolder -Confirm:$false 6>$null | Should -BeTrue
        $script:Events | Should -Be @('mount configured tiers')
        [IO.File]::ReadAllText($script:ConfigPath) | Should -BeExactly $before
    }

    Context 'a saved LabFolder whose NAS directories were removed' {
        BeforeEach {
            $storage = @{} + $script:Complete
            $storage.labFolder = 'syzygy/ubuntu'
            $storage.poolStorageNetworkPath = '//nas/work/syzygy/ubuntu/yuruna.pool'
            $storage.stashStorageNetworkPath = '//nas/work/syzygy/ubuntu/yuruna.stash'
            Write-StorageConfig -Path $script:ConfigPath -Storage $storage
            $script:SavedConfig = [IO.File]::ReadAllText($script:ConfigPath)
            $script:MountAttempts = 0
            Mock -ModuleName Test.LabStorageSetup Test-YurunaCanPrompt { $false }
            Mock -ModuleName Test.LabStorageSetup Invoke-LabNasStorage {
                $script:MountAttempts++
                if ($script:MountAttempts -eq 1) {
                    $script:Events.Add('mount fails')
                    throw "pool share '//nas/work/syzygy/ubuntu/yuruna.pool' at '/mnt/fixture-pool': sudo mount -t cifs rc=32: mount error(2): No such file or directory"
                }
                $script:Events.Add('mount configured tiers')
            }
            Mock -ModuleName Test.LabStorageSetup Initialize-PoolStorageTargetFolder {
                $script:Events.Add("recreate $($Config.NetworkPath)")
                $script:Reserved.Add("$($Config.NetworkPath) reserves $(@($ReservedLocalPath) -join ',')")
                $SecurePassword | Should -BeNullOrEmpty -Because 'a kept configuration mounts with the stored password'
                $ProvisionLabFolder | Should -BeTrue
                $PreviousConfig | Should -BeNullOrEmpty -Because 'nothing is copied into a recreated directory'
                @{ ok = $true; created = $script:CreateResult }
            }
        }

        It 'recreates the missing directories and remounts the saved tiers' {
            Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' -DefineLabFolder -Confirm:$false `
                -InformationVariable told 6>$null | Should -BeTrue
            $script:Events | Should -Be @('mount fails', 'recreate //nas/work/syzygy/ubuntu/yuruna.pool',
                'recreate //nas/work/syzygy/ubuntu/yuruna.stash', 'mount configured tiers')
            @($told | ForEach-Object { [string]$_.MessageData }) | Should -Contain "Recreated the missing pool directory '//nas/work/syzygy/ubuntu/yuruna.pool'. It starts empty."
            [IO.File]::ReadAllText($script:ConfigPath) | Should -BeExactly $script:SavedConfig
        }

        It 'reports the original mount failure when every directory still exists' {
            $script:CreateResult = $false
            { Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' -DefineLabFolder -Confirm:$false 6>$null } |
                Should -Throw -ExpectedMessage '*mount error(2): No such file or directory'
            $script:MountAttempts | Should -Be 1
        }

        It 'names the directory it could not recreate' {
            Mock -ModuleName Test.LabStorageSetup Initialize-PoolStorageTargetFolder { @{ ok = $false; created = $false; error = 'the parent share refused the login' } }
            { Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' -DefineLabFolder -Confirm:$false 6>$null } |
                Should -Throw -ExpectedMessage "*No such file or directory Could not prepare the pool directory '//nas/work/syzygy/ubuntu/yuruna.pool': the parent share refused the login"
            $script:MountAttempts | Should -Be 1
        }

        Context 'a temporary mount the pool directory check could not release' {
            BeforeEach {
                $script:ReleaseError = "Could not release the temporary lab mount at '/tmp/yuruna-lab-storage-fixture'. umount: target is busy."
                $script:PoolCreated = $true
                $script:StashCreated = $true
                Mock -ModuleName Test.LabStorageSetup Initialize-PoolStorageTargetFolder {
                    $script:Events.Add("recreate $($Config.NetworkPath)")
                    if ($Config.NetworkPath -like '*/yuruna.pool') {
                        $held = [pscustomobject]@{ NetworkPath = '//nas/work'; NetworkUser = 'pool-user'; LocalPath = '/tmp/yuruna-lab-storage-fixture'; Mounted = $true }
                        return @{ ok = $false; created = $script:PoolCreated; stage = 'unmount'; error = $script:ReleaseError; unreleased = @($held) }
                    }
                    @{ ok = $true; created = $script:StashCreated }
                }
            }

            It 'warns, recreates the other directory and remounts both tiers when the pool directory was <State>' -ForEach @(
                @{ State = 'recreated'; PoolCreated = $true }
                @{ State = 'still there'; PoolCreated = $false }
            ) {
                $script:PoolCreated = $PoolCreated
                Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' -DefineLabFolder -Confirm:$false `
                    -WarningVariable warned -InformationVariable told 3>$null 6>$null | Should -BeTrue
                $script:Events | Should -Be @('mount fails', 'recreate //nas/work/syzygy/ubuntu/yuruna.pool',
                    'recreate //nas/work/syzygy/ubuntu/yuruna.stash', 'mount configured tiers')
                @($warned | ForEach-Object { "$_" }) | Should -Be @(
                    "Preparing the pool directory '//nas/work/syzygy/ubuntu/yuruna.pool' left a temporary mount that could not be released: $script:ReleaseError")
                @($told | ForEach-Object { [string]$_.MessageData }) | Should -Contain "Recreated the missing stash directory '//nas/work/syzygy/ubuntu/yuruna.stash'. It starts empty."
                [IO.File]::ReadAllText($script:ConfigPath) | Should -BeExactly $script:SavedConfig
            }

            It 'reports the original mount failure when it recreated nothing' {
                $script:PoolCreated = $false
                $script:StashCreated = $false
                { Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' -DefineLabFolder -Confirm:$false 3>$null 6>$null } |
                    Should -Throw -ExpectedMessage '*mount error(2): No such file or directory'
                $script:MountAttempts | Should -Be 1
            }
        }

        It 'reserves the other tier''s mount point while it recreates each directory' {
            Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' -DefineLabFolder -Confirm:$false 6>$null | Should -BeTrue
            $script:Reserved | Should -Be @(
                '//nas/work/syzygy/ubuntu/yuruna.pool reserves /mnt/fixture-stash', '//nas/work/syzygy/ubuntu/yuruna.stash reserves /mnt/fixture-pool')
        }
    }

    It 'moves complete NAS storage that records no LabFolder beneath the host default LabFolder, keeping the operator''s other settings' {
        Write-StorageConfig -Path $script:ConfigPath -Storage $script:Complete
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.ubuntu.kvm' -DefineLabFolder -Redefine -Confirm:$false `
            -InformationVariable told 6>$null | Should -BeTrue
        @($script:Events)[0] | Should -BeExactly 'ask LabFolder [syzygy/ubuntu]'
        @($script:Events -like 'ask NAS parent directory*') | Should -Be @(
            'ask NAS parent directory for the pool [//nas/work]', 'ask NAS parent directory for the stash [//nas/work]')
        @($script:Targets.NetworkPath) | Should -Be @('//nas/work/syzygy/ubuntu/yuruna.pool', '//nas/work/syzygy/ubuntu/yuruna.stash')
        $script:PriorTargets | Should -Be @('//nas/work/pool', '//nas/work/stash')
        $doc = [IO.File]::ReadAllText($script:ConfigPath) | ConvertFrom-Yaml
        $doc.networkStorage.labFolder | Should -BeExactly 'syzygy/ubuntu'
        $doc.repositories.projectUrl | Should -BeExactly 'file:///operator/project'
        @($told | ForEach-Object { [string]$_.MessageData }) |
            Should -Contain 'networkStorage.poolStorageNetworkPath: //nas/work/pool -> //nas/work/syzygy/ubuntu/yuruna.pool'
    }

    Context 'a share the service VMs could not mount, asked again under the saved LabFolder' {
        BeforeEach {
            $storage = @{} + $script:Complete
            $storage.labFolder = 'syzygy/ubuntu'
            $storage.poolStorageNetworkPath = '//nas/work/syzygy/ubuntu/yuruna.pool'
            $storage.stashStorageNetworkPath = '//nas/work/syzygy/ubuntu/yuruna.stash'
            Write-StorageConfig -Path $script:ConfigPath -Storage $storage
            $script:Reask = { param($ConfigPath, $Root, $Kind)
                Initialize-LabNasNamespace -ConfigPath $ConfigPath -RepoRoot $Root -HostPlatform 'host.ubuntu.kvm' -LabFolder 'syzygy/ubuntu' -Kind $Kind }
        }

        It 'asks only for the NAS parent of the stash, builds the share under the LabFolder, and keeps the pool settings' {
            Mock -ModuleName Test.LabStorageSetup Read-LabStorageText { $script:Events.Add("ask $Question [$Default]"); '//nas2/share' } `
                -ParameterFilter { $Question -eq 'NAS parent directory for the stash' }
            $out = @(InModuleScope Test.LabStorageSetup -ScriptBlock $script:Reask -ArgumentList $script:ConfigPath, $script:Root, @('stash') 6>&1)
            $script:Events | Should -Be @('ask NAS parent directory for the stash [//nas/work]', 'ask Stash NAS account [stash-user]',
                'provision //nas2/share/syzygy/ubuntu/yuruna.stash', 'save stash-user', 'mount configured tiers')
            $script:PriorTargets | Should -Be @('//nas/work/syzygy/ubuntu/yuruna.stash')
            $doc = [IO.File]::ReadAllText($script:ConfigPath) | ConvertFrom-Yaml
            $doc.networkStorage.stashStorageNetworkPath | Should -BeExactly '//nas2/share/syzygy/ubuntu/yuruna.stash'
            $doc.networkStorage.poolStorageNetworkPath | Should -BeExactly '//nas/work/syzygy/ubuntu/yuruna.pool'
            $doc.networkStorage.poolStorageSmbAccount | Should -BeExactly 'pool-user'
            $doc.networkStorage.poolStorageMountPoint | Should -BeExactly '/mnt/fixture-pool'
            $doc.networkStorage.labFolder | Should -BeExactly 'syzygy/ubuntu'
            $doc.repositories.projectUrl | Should -BeExactly 'file:///operator/project'
            @($out | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData }) |
                Should -Contain 'networkStorage.stashStorageNetworkPath: //nas/work/syzygy/ubuntu/yuruna.stash -> //nas2/share/syzygy/ubuntu/yuruna.stash'
        }

        It 'releases only the previous mount of the <Kind> tier it asks for again' -ForEach @(
            @{ Kind = 'pool'; Released = '/mnt/fixture-pool' }
            @{ Kind = 'stash'; Released = '/mnt/fixture-stash' }
        ) {
            Mock -ModuleName Test.LabStorageSetup Test-PoolStorageMountEntry { $true }
            Mock -ModuleName Test.LabStorageSetup Dismount-PoolStorageShare { $script:Events.Add("release $MountPoint"); [pscustomobject]@{ Ok = $true; Detail = '' } }
            $null = InModuleScope Test.LabStorageSetup -ScriptBlock $script:Reask -ArgumentList $script:ConfigPath, $script:Root, @($Kind) 6>$null
            @($script:Events -like 'release *') | Should -Be @("release $Released")
            @($script:Events -like 'ask NAS parent directory*') | Should -Be @("ask NAS parent directory for the $Kind [//nas/work]")
        }

        It 'keeps the configuration byte for byte when Enter keeps the pool parent, recreating the LabFolder path in place' {
            $before = [IO.File]::ReadAllText($script:ConfigPath)
            $null = InModuleScope Test.LabStorageSetup -ScriptBlock $script:Reask -ArgumentList $script:ConfigPath, $script:Root, @('pool') 6>$null
            @($script:Events -notlike 'ask *') | Should -Be @('provision //nas/work/syzygy/ubuntu/yuruna.pool', 'save pool-user', 'mount configured tiers')
            [IO.File]::ReadAllText($script:ConfigPath) | Should -BeExactly $before
            Test-Path -LiteralPath (Resolve-StorageConfigHistoryDirectory -ConfigPath $script:ConfigPath) | Should -BeFalse
            $script:PriorTargets | Should -Be @('//nas/work/syzygy/ubuntu/yuruna.pool') -Because 'an unchanged parent leaves nothing to copy'
        }

        It 'reserves the kept tier''s mount point when it asks for the <Kind> tier again' -ForEach @(
            @{ Kind = 'pool'; Share = '//nas/work/syzygy/ubuntu/yuruna.pool'; Kept = '/mnt/fixture-stash' }
            @{ Kind = 'stash'; Share = '//nas/work/syzygy/ubuntu/yuruna.stash'; Kept = '/mnt/fixture-pool' }
        ) {
            $null = InModuleScope Test.LabStorageSetup -ScriptBlock $script:Reask -ArgumentList $script:ConfigPath, $script:Root, @($Kind) 6>$null
            $script:Reserved | Should -Be @("$Share reserves $Kept")
        }
    }
}

Describe 'Syzygy releases the share root mapping a pool check left before it checks again' {
    BeforeAll {
        Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.HostConfigSync.psm1') -Force -Global -DisableNameChecking
        Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.Lab.psm1') -Force -Global -DisableNameChecking
    }
    BeforeEach {
        # The pool storage routine, its spare-drive picker and its release run
        # as on Windows on every host. Only the drive mappings are in memory.
        $script:ActualIsWindows = $IsWindows
        Set-Variable -Name IsWindows -Value $true -Scope Global -Force
        $script:Root = Join-Path $TestDrive "mapping-$([guid]::NewGuid().ToString('N'))"
        $null = New-Item -ItemType Directory -Path (Join-Path $script:Root 'config/current') -Force
        $script:ConfigPath = Join-Path $script:Root 'config/current/test.config.yml'
        $emptyStorage = @{}
        foreach ($key in $script:Complete.Keys) { $emptyStorage[$key] = '' }
        Write-StorageConfig -Path $script:ConfigPath -Storage $emptyStorage
        $script:Events = [Collections.Generic.List[string]]::new()
        $script:Mapped = @{}
        $script:Made = @{}
        # A program holds the first share root mapping through both release
        # attempts of the first check, and the operator closes it before
        # answering the questions again.
        $script:Refusals = 2
        Mock -ModuleName Test.LabStorageSetup Import-LabStorageDependency { }
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageStoredCredential { $true }
        Mock -ModuleName Test.LabStorageSetup Test-YurunaCanPrompt { $true }
        Mock -ModuleName Test.LabStorageSetup Get-LabNasUnresolvedServer { }
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageHostResolvable { $true }
        Mock -ModuleName Test.LabStorageSetup Read-LabStorageChoice { 'nas' }
        Mock -ModuleName Test.LabStorageSetup Read-LabStorageText { $Default }
        Mock -ModuleName Test.LabStorageSetup Read-LabNasPassword {
            $password = [securestring]::new()
            foreach ($char in 'fixture-password'.ToCharArray()) { $password.AppendChar($char) }
            $password
        }
        Mock -ModuleName Test.LabStorageSetup Save-LabNasCredential { }
        Mock -ModuleName Test.LabStorageSetup Invoke-LabNasStorage { $script:Events.Add('mount configured tiers') }
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageMountEntry { $script:Mapped.Contains($Config.LocalPath) }
        Mock -ModuleName Test.PoolStorage Test-PoolStorageMountEntry { $script:Mapped.Contains($Config.LocalPath) }
        Mock -ModuleName Test.PoolStorage Initialize-PoolStorageLabMountAuthorization { }
        Mock -ModuleName Test.PoolStorage Start-Sleep { }
        Mock -ModuleName Test.PoolStorage Get-PoolStorageMountLine { foreach ($point in @($script:Mapped.Keys)) { "$($script:Mapped[$point]) on $point" } }
        Mock -ModuleName Test.PoolStorage Connect-YurunaPoolStorage {
            $script:Events.Add("map $($Config.LocalPath) $($Config.NetworkPath)")
            $script:Mapped[$Config.LocalPath] = Get-PoolStorageUncPath -Path $Config.NetworkPath -Style windows
            $true
        }
        Mock -ModuleName Test.PoolStorage Disconnect-PoolStorageWindowsDrive {
            if ($script:Refusals -gt 0) {
                $script:Refusals--
                throw "Could not release network drive '$MountPoint' (Windows error 2401). This network connection has files open or requests pending."
            }
            $script:Events.Add("unmap $MountPoint")
            $script:Mapped.Remove($MountPoint)
        }
        # Nothing reaches a share: the directories are made in memory too, on
        # the share the drive maps, whichever drive that is.
        Mock -ModuleName Test.PoolStorage Invoke-PoolStorageBoundedScript { throw "Unexpected call that would reach a share: $ScriptBlock" }
        Mock -ModuleName Test.PoolStorage Invoke-PoolStorageBoundedScript {
            $directory = "$($script:Mapped[$ArgumentList[0]])|$($ArgumentList[1])"
            $made = -not $script:Made.Contains($directory)
            $script:Made[$directory] = $true
            @{ TimedOut = $false; Result = @{ Created = $made; TagError = '' }; Error = $null }
        } -ParameterFilter { "$ScriptBlock" -match 'CreateDirectory' }
    }
    AfterEach { Set-Variable -Name IsWindows -Value $script:ActualIsWindows -Scope Global -Force }

    It 'leaves no temporary mapping and reports only the release failure' {
        Initialize-LabStorage -RepoRoot $script:Root -HostPlatform 'host.windows.hyper-v' -DefineLabFolder -Confirm:$false `
            -WarningVariable warned 3>$null 6>$null | Should -BeTrue
        $left = @($script:Mapped.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" })
        $script:Mapped.Count | Should -Be 0 -Because "no temporary mapping may stay after setup, found: $($left -join ', ')"
        $runtimeWarnings = @($warned | ForEach-Object { "$_" } | Where-Object { $_ -notlike 'test.config.yml:* (writer setup-storage,*' })
        $runtimeWarnings | Should -HaveCount 1
        $runtimeWarnings[0] | Should -BeLike ("Checking the pool share '//ypool-nas/work/syzygy/windows/yuruna.pool' as 'yuruna-pool' left a temporary mount " +
            "that could not be released: Could not release network drive '?:' (Windows error 2401).*")
        @($script:Events)[-1] | Should -BeExactly 'mount configured tiers'
    }
}

Describe 'a NAS login test mounts the share as the account just named' {
    BeforeEach {
        $script:Tier = [pscustomobject]@{ Kind = 'pool'; NetworkPath = '//nas/work/pool'; NetworkUser = 'pool-user'; LocalPath = '/mnt/fixture-pool' }
        $script:MountResult = $true
        $script:MountedWith = [Collections.Generic.List[string]]::new()
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageCifsHelper { $true }
        Mock -ModuleName Test.LabStorageSetup Set-PoolStorageSudoers { [pscustomobject]@{ Action = 'present'; Message = 'The fixture rule is present.' } }
        Mock -ModuleName Test.LabStorageSetup Test-YurunaPoolStorageMounted { $false }
        Mock -ModuleName Test.LabStorageSetup Dismount-PoolStoragePoint { $true }
        Mock -ModuleName Test.LabStorageSetup Get-PoolStorageLastMountError { 'mount error(13): Permission denied' }
        Mock -ModuleName Test.LabStorageSetup Connect-YurunaPoolStorage {
            $script:MountedWith.Add($(if ($SecurePassword) { [Net.NetworkCredential]::new('', $SecurePassword).Password } else { '(stored)' }))
            $script:MountResult
        }
        $script:Login = { param($Tier, [securestring]$Password) Invoke-LabNasLoginProbe -Tier $Tier -Password $Password }
        $script:Secret = [securestring]::new()
        foreach ($c in 'typed-secret'.ToCharArray()) { $script:Secret.AppendChar($c) }
    }
    It 'mounts with the password just typed and reports nothing when the share mounts' {
        InModuleScope Test.LabStorageSetup -ScriptBlock $script:Login -Parameters @{ Tier = $script:Tier; Password = $script:Secret } | Should -BeExactly ''
        $script:MountedWith | Should -Be @('typed-secret')
        Should -Invoke -ModuleName Test.LabStorageSetup Connect-YurunaPoolStorage -Times 1 -Exactly -ParameterFilter {
            $Config.NetworkPath -ceq '//nas/work/pool' -and $Config.NetworkUser -ceq 'pool-user' }
    }
    It 'mounts with the stored password when none was typed' {
        InModuleScope Test.LabStorageSetup -ScriptBlock $script:Login -Parameters @{ Tier = $script:Tier; Password = $null } | Should -BeExactly ''
        $script:MountedWith | Should -Be @('(stored)')
    }
    It 'returns the reason the mount recorded when the share does not mount' {
        $script:MountResult = $false
        InModuleScope Test.LabStorageSetup -ScriptBlock $script:Login -Parameters @{ Tier = $script:Tier; Password = $script:Secret } |
            Should -BeExactly 'mount error(13): Permission denied'
    }
    It 'unmounts a share that is already mounted, so the login is really tested' {
        Mock -ModuleName Test.LabStorageSetup Test-YurunaPoolStorageMounted { $true }
        InModuleScope Test.LabStorageSetup -ScriptBlock $script:Login -Parameters @{ Tier = $script:Tier; Password = $script:Secret } | Should -BeExactly ''
        Should -Invoke -ModuleName Test.LabStorageSetup Dismount-PoolStoragePoint -Times 1 -Exactly
        $script:MountedWith | Should -Be @('typed-secret')
    }
    It 'stops, mounting nothing, when the mounted share cannot be unmounted' {
        Mock -ModuleName Test.LabStorageSetup Test-YurunaPoolStorageMounted { $true }
        Mock -ModuleName Test.LabStorageSetup Dismount-PoolStoragePoint { $false }
        { InModuleScope Test.LabStorageSetup -ScriptBlock $script:Login -Parameters @{ Tier = $script:Tier; Password = $script:Secret } } |
            Should -Throw -ExpectedMessage '*could not be unmounted to test this login*Nothing was started.'
        Should -Invoke -ModuleName Test.LabStorageSetup Connect-YurunaPoolStorage -Times 0
    }
    It 'stops, mounting nothing, when this machine <Case>' -Skip:(-not $IsLinux) -ForEach @(
        @{ Case = 'has no cifs-utils'; Cifs = $false; Action = 'present'; Expected = '*cifs-utils is not installed*Nothing was started.' },
        @{ Case = 'has no sudoers rule for the mount'; Cifs = $true; Action = 'failed'; Expected = '*cannot mount the NAS shares to test them: The fixture rule could not be installed.*' }
    ) {
        $script:CifsFixture = $Cifs
        $script:ActionFixture = $Action
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageCifsHelper { $script:CifsFixture }
        Mock -ModuleName Test.LabStorageSetup Set-PoolStorageSudoers { [pscustomobject]@{ Action = $script:ActionFixture; Message = 'The fixture rule could not be installed.' } }
        { InModuleScope Test.LabStorageSetup -ScriptBlock $script:Login -Parameters @{ Tier = $script:Tier; Password = $script:Secret } } |
            Should -Throw -ExpectedMessage $Expected
        Should -Invoke -ModuleName Test.LabStorageSetup Connect-YurunaPoolStorage -Times 0
    }
}

Describe 'Linux NAS mount authorization names the tiers being mounted' -Skip:(-not $IsLinux) {
    BeforeEach {
        Mock -ModuleName Test.LabStorageSetup Set-PoolStorageSudoers { [pscustomobject]@{ Action = 'present'; Message = 'The fixture rule is present.' } }
        Mock -ModuleName Test.LabStorageSetup Connect-YurunaPoolStorage { $true }
    }
    It 'passes both saved tiers to the sudoers rule before mounting them' {
        $tiers = @(
            [pscustomobject]@{ Kind = 'pool'; NetworkPath = '//nas/work/lab/yuruna.pool'; NetworkUser = 'pool-user'; LocalPath = '/mnt/fixture-pool' }
            [pscustomobject]@{ Kind = 'stash'; NetworkPath = '//nas/work/lab/yuruna.stash'; NetworkUser = 'stash-user'; LocalPath = '/mnt/fixture-stash' })
        Invoke-LabNasStorage -Tier $tiers -Confirm:$false
        Should -Invoke -ModuleName Test.LabStorageSetup Set-PoolStorageSudoers -Times 1 -Exactly -ParameterFilter {
            $NonInteractive -and ($Tier.NetworkPath -join ',') -ceq '//nas/work/lab/yuruna.pool,//nas/work/lab/yuruna.stash' -and
            ($Tier.LocalPath -join ',') -ceq '/mnt/fixture-pool,/mnt/fixture-stash' }
        Should -Invoke -ModuleName Test.LabStorageSetup Connect-YurunaPoolStorage -Times 2 -Exactly
    }
    It 'passes the tiers a login test supplies to the sudoers rule' {
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageCifsHelper { $true }
        Mock -ModuleName Test.LabStorageSetup Test-YurunaPoolStorageMounted { $false }
        $tier = [pscustomobject]@{ Kind = 'pool'; NetworkPath = '//nas/work/pool'; NetworkUser = 'pool-user'; LocalPath = '/mnt/fixture-pool' }
        $sudoTier = @(
            [pscustomobject]@{ NetworkPath = '//nas/work/pool'; NetworkUser = 'pool-user'; LocalPath = '/mnt/fixture-pool' }
            [pscustomobject]@{ NetworkPath = '//nas/work/stash'; NetworkUser = 'stash-user'; LocalPath = '/mnt/fixture-stash' })
        InModuleScope Test.LabStorageSetup -Parameters @{ Tier = $tier; SudoTier = $sudoTier } -ScriptBlock {
            param($Tier, $SudoTier) Invoke-LabNasLoginProbe -Tier $Tier -SudoTier $SudoTier
        } | Should -BeExactly ''
        Should -Invoke -ModuleName Test.LabStorageSetup Set-PoolStorageSudoers -Times 1 -Exactly -ParameterFilter {
            ($Tier.LocalPath -join ',') -ceq '/mnt/fixture-pool,/mnt/fixture-stash' }
    }
}

Describe 'NAS names this machine does not resolve' {
    BeforeEach {
        $script:Resolvable = @('ystash-nas')
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageHostResolvable { $script:Resolvable -contains $ServerName }
        $script:Tiers = @(
            [pscustomobject]@{ Kind = 'pool'; NetworkPath = '//ypool-nas/work/pool' },
            [pscustomobject]@{ Kind = 'stash'; NetworkPath = '//ystash-nas/work/stash' })
    }
    It 'names each unresolved server once, with every share that uses it' {
        $script:Resolvable = @()
        $tiers = @([pscustomobject]@{ Kind = 'pool'; NetworkPath = '//nas/work/pool' }, [pscustomobject]@{ Kind = 'stash'; NetworkPath = '\\nas\work\stash' })
        $unresolved = @(Get-LabNasUnresolvedServer -Tier $tiers)
        $unresolved.Count | Should -Be 1
        $unresolved[0].Server | Should -BeExactly 'nas'
        $unresolved[0].Gap | Should -Match "^the pool and stash share server 'nas' does not resolve on this machine"
    }
    It 'reports nothing for servers that resolve or tiers without a share' {
        $script:Resolvable = @('ypool-nas', 'ystash-nas')
        @(Get-LabNasUnresolvedServer -Tier ($script:Tiers + [pscustomobject]@{ Kind = 'pool'; NetworkPath = '' })).Count | Should -Be 0
    }
    It 'asks for the address of each unresolved name until it is an IP address' {
        $script:Typed = [Collections.Generic.Queue[string]]::new([string[]]@('25', 'ypool-nas', '192.0.2.25'))
        $script:Asked = [Collections.Generic.List[string]]::new()
        Mock -ModuleName Test.LabStorageSetup Test-YurunaCanPrompt { $true }
        Mock -ModuleName Test.LabStorageSetup Assert-YurunaPromptable { }
        Mock -ModuleName Test.LabStorageSetup Read-Host { $script:Asked.Add($Prompt); $script:Typed.Dequeue() }
        $address = Read-LabNasAddress -Tier $script:Tiers -WarningVariable warned 3>$null 6>$null
        @($address.Keys) | Should -Be @('ypool-nas')
        $address['ypool-nas'] | Should -BeExactly '192.0.2.25'
        $script:Asked.Count | Should -Be 3
        $script:Asked | ForEach-Object { $_ | Should -Match "'ypool-nas'" }
        @($warned).Count | Should -Be 2 -Because 'a shorthand number and a name are both refused'
    }
    It 'asks nothing when every name resolves' {
        $script:Resolvable = @('ypool-nas', 'ystash-nas')
        Mock -ModuleName Test.LabStorageSetup Read-Host { throw 'unexpected question' }
        (Read-LabNasAddress -Tier $script:Tiers).Count | Should -Be 0
    }
    It 'stops naming the hosts-file fix when <Case>' -ForEach @(
        @{ Case = 'the run is unattended'; Unattended = $true; CanPrompt = $true },
        @{ Case = 'nobody can answer'; Unattended = $false; CanPrompt = $false }
    ) {
        $script:CanPromptFixture = $CanPrompt
        Mock -ModuleName Test.LabStorageSetup Test-YurunaCanPrompt { $script:CanPromptFixture }
        Mock -ModuleName Test.LabStorageSetup Read-Host { throw 'unexpected question' }
        { Read-LabNasAddress -Tier $script:Tiers -Unattended $Unattended } |
            Should -Throw -ExpectedMessage "*'ypool-nas' does not resolve*Set-HostAlias.ps1 -Hostname <name> -IPAddress <NAS address>*"
    }
    It 'reports each hosts-file entry as previous -> new before it writes it' {
        $script:Events = [Collections.Generic.List[string]]::new()
        Mock -ModuleName Test.LabStorageSetup Set-YurunaHostAlias { $script:Events.Add("write $($Name -join ',') $IPAddress"); 1 }
        $report = { param([string]$Message) $script:Events.Add("report $Message") }
        Set-LabNasHostAlias -Address ([ordered]@{ 'ypool-nas' = '192.0.2.25' }) -RepoRoot $TestDrive -Report $report
        $script:Events | Should -Be @('report hosts file ypool-nas: (does not resolve) -> 192.0.2.25', 'write ypool-nas 192.0.2.25')
        Should -Invoke -ModuleName Test.LabStorageSetup Set-YurunaHostAlias -Times 1 -Exactly -ParameterFilter { $RepoRoot -eq $TestDrive }
    }
    It 'writes no hosts-file entry under -WhatIf' {
        Mock -ModuleName Test.LabStorageSetup Set-YurunaHostAlias { throw 'unexpected write' }
        Set-LabNasHostAlias -Address ([ordered]@{ 'ypool-nas' = '192.0.2.25' }) -RepoRoot $TestDrive -Report { } -WhatIf
        Should -Invoke -ModuleName Test.LabStorageSetup Set-YurunaHostAlias -Times 0
    }
    It 'reads the configured share paths of both tiers from test.config.yml' {
        $path = Join-Path $TestDrive "tiers-$([guid]::NewGuid().ToString('N')).yml"
        $storage = @{} + $script:Complete
        $storage.stashStorageNetworkPath = ''
        Write-StorageConfig -Path $path -Storage $storage
        $read = { param($Path) @(Get-LabNasConfiguredTier -ConfigPath $Path) }
        $tiers = @(InModuleScope Test.LabStorageSetup -ScriptBlock $read -ArgumentList $path)
        $tiers.Count | Should -Be 1
        $tiers[0].Kind | Should -BeExactly 'pool'
        $tiers[0].NetworkPath | Should -BeExactly '//nas/work/pool'
        @(InModuleScope Test.LabStorageSetup -ScriptBlock $read -ArgumentList (Join-Path $TestDrive 'absent.yml')).Count | Should -Be 0
    }
}

Describe 'why a service VM has not mounted its share' {
    It 'reads <Cause> from "<Line>"' -ForEach @(
        @{ Cause = 'login-refused'; Line = 'mount error(13): Permission denied' }
        @{ Cause = 'login-refused'; Line = 'CIFS: VFS: \\ypool-nas Send error in SessSetup = -13' }
        @{ Cause = 'share-missing'; Line = 'mount error(2): No such file or directory' }
        @{ Cause = 'share-missing'; Line = 'CIFS: VFS: cifs_mount failed w/return code = -2' }
        @{ Cause = 'nas-unreachable'; Line = 'mount error(113): could not connect to 192.0.2.24' }
        @{ Cause = 'nas-unreachable'; Line = 'CIFS: VFS: cifs_mount failed w/return code = -112' }
        @{ Cause = 'nas-unreachable'; Line = 'mount error: could not resolve address for ypool-nas: Unknown error' }
        @{ Cause = 'config-service-unreachable'; Line = 'yuruna-nas-credential: pool: the configuration service at 192.0.2.7:8443 did not answer' }
        @{ Cause = 'credential-unavailable'; Line = 'yuruna-nas-credential: pool: the configuration service returned no usable credential' }
        @{ Cause = 'seed-incomplete'; Line = 'yuruna-nas-credential: pool: no host address in /etc/yuruna/host.env' }
        @{ Cause = 'seed-incomplete'; Line = 'yuruna-nas-credential: stash: mutual-TLS material /etc/yuruna/config-client/client.key is absent' }
        @{ Cause = 'unrecognized'; Line = 'yuruna-nas-credential: pool: /mnt/yuruna-pool is not mounted and is not empty; move its contents away so the share can be mounted there' }
    ) {
        $found = InModuleScope Test.LabStorageSetup -Parameters @{ Line = $Line } { param($Line) Get-LabServiceShareCause -Evidence @('NAS mount failed; persistence disabled', $Line) }
        $found.Cause | Should -BeExactly $Cause
        $found.Line | Should -BeExactly $Line
    }
    It 'blames a share the guest released over the mount error logged before it' {
        $moved = 'yuruna-nas-credential: pool: the configured pool share is //nas/work/lab-b/yuruna.pool, but /mnt/yuruna-pool is set up for //nas/work/lab-a/yuruna.pool, which was unmounted; rebuild this VM to use the configured share'
        $found = InModuleScope Test.LabStorageSetup -Parameters @{ Moved = $moved } { param($Moved) Get-LabServiceShareCause -Evidence @('mount error(13): Permission denied', $Moved) }
        $found.Cause | Should -BeExactly 'share-moved'
        $found.Line | Should -BeExactly $moved
    }
    It 'names a rebuild, not a password or share fix, for a share the guest released' {
        $advice = InModuleScope Test.LabStorageSetup {
            Get-LabServiceShareAdvice -Cause 'share-moved' -RebuildCommand 'pwsh operate/service/Start-PoolControlVM.ps1 -ForceRebuild' -Share '//nas/work/lab-b/yuruna.pool' -User 'yuruna-pool'
        }
        $advice | Should -BeExactly 'The guest was built for a share the configuration no longer names, and it released that share. Only a rebuild sets it up for //nas/work/lab-b/yuruna.pool. Rebuild it: pwsh operate/service/Start-PoolControlVM.ps1 -ForceRebuild'
    }
    It 'blames a failed credential fetch over the mount error it left behind' {
        $found = InModuleScope Test.LabStorageSetup {
            Get-LabServiceShareCause -Evidence @('mount error(13): Permission denied', 'yuruna-nas-credential: pool: the configuration service at 192.0.2.7:8443 did not answer')
        }
        $found.Cause | Should -BeExactly 'config-service-unreachable'
    }
    It 'reads the mount point and credential refresh each service guest is built with' {
        $table = @(InModuleScope Test.LabStorageSetup { Get-LabServiceShareTable })
        $table | Should -HaveCount 3
        foreach ($service in $table) {
            $seed = [IO.File]::ReadAllText((Join-Path $script:RepoRoot "framework/host/vmconfig/$($service.Area).base.user-data"))
            $refresh = "yuruna-nas-credential.sh $($service.Kind) \S+ $([regex]::Escape($service.MountPoint)) /home/$([regex]::Escape($service.User))/"
            $seed | Should -Match $refresh -Because "$($service.Area) refreshes its $($service.Kind) share at that mount point as that account"
            $seed | Should -Match "(?m)^\s+- name: $([regex]::Escape($service.User))\s*$"
            Test-Path -LiteralPath (Join-Path $script:RepoRoot "operate/service/$($service.StartScript)") | Should -BeTrue
        }
        $stash = $table | Where-Object Area -eq 'stash-service'
        [IO.File]::ReadAllText((Join-Path $script:RepoRoot 'operate/service/Invoke-StashService.ps1')) |
            Should -Match "-MountPath '$([regex]::Escape($stash.MountPoint))'" -Because 'the stash failure diagnostic reads the share where the guest mounts it'
        [IO.File]::ReadAllText((Join-Path $script:RepoRoot 'framework/runner/extension/stash-service/server/internal/httpsrv/handlers.go')) |
            Should -Match ([regex]::Escape("`"GET $($stash.ShareRoute)`"")) -Because 'the stash service serves the route its share is read from'
        @($table | Where-Object { $_.ShareRoute -and $_.Area -ne 'stash-service' }) | Should -HaveCount 0 -Because 'every other guest is read over SSH'
    }
}

Describe 'a lab start checks that each service VM mounted its share' {
    BeforeAll {
        # The real modules, so each mock below takes the parameters the check
        # passes only if the command it replaces declares them.
        foreach ($name in @('Test.YurunaDirectory.psm1', 'Test.Prelude.psm1', 'Test.Ssh.psm1', 'Test.ExtensionService.psm1')) {
            Import-Module (Join-Path $script:RepoRoot "framework/runner/modules/$name") -Force -Global -DisableNameChecking
        }
    }
    BeforeEach {
        $script:Markers = @{
            'stash-service' = [pscustomobject]@{ active = $true; vmName = 'yuruna-stash-service'; baseUrl = 'http://192.0.2.40/' }
            'pool-control-service' = [pscustomobject]@{ active = $true; vmName = 'yuruna-pool-control-service'; baseUrl = 'http://192.0.2.60/' }
            'download-agent-service' = [pscustomobject]@{ active = $true; vmName = 'yuruna-download-agent-service'; baseUrl = 'http://192.0.2.143/' }
        }
        # Each guest answers its checks in order; $null stands for an SSH failure.
        $script:Guest = @{}
        foreach ($vm in @('yuruna-stash-service', 'yuruna-pool-control-service', 'yuruna-download-agent-service')) { $script:Guest[$vm] = [Collections.Generic.Queue[object]]::new() }
        $script:CanPrompt = $true
        # One ordered list of checks, questions and restarts, so each case proves
        # when each happens, not only that it did.
        $script:Events = [Collections.Generic.List[string]]::new()
        Mock -ModuleName Test.LabStorageSetup Import-LabServiceCheckDependency { }
        Mock -ModuleName Test.LabStorageSetup Read-ExtensionServiceMarker { $script:Markers[$Area] }
        Mock -ModuleName Test.LabStorageSetup Get-ExtensionServiceMarkerBaseUrl { [string]$Marker.baseUrl }
        Mock -ModuleName Test.LabStorageSetup Get-GuestAddress { $VMName }
        Mock -ModuleName Test.LabStorageSetup Start-Sleep { }
        # The stash service's share report; a 404 stands for a daemon without the route.
        $script:StashShare = [pscustomobject]@{ StatusCode = 200; Content = '{"ok":true,"folder":"/mnt/ystash-nas/stash/fixture","mounted":true}' }
        Mock -ModuleName Test.LabStorageSetup Invoke-WebRequest { $script:Events.Add("read $Uri"); $script:StashShare }
        Mock -ModuleName Test.LabStorageSetup Invoke-GuestSsh {
            $how = if ($Command -match '(?m)^sudo -n systemctl start yuruna-nas-credential-refresh\.service') { 'refresh' } else { 'check' }
            $script:Events.Add("$how $VMName at $ResolvedAddress as $User")
            $answer = $script:Guest[$VMName].Dequeue()
            if ($null -eq $answer) { throw 'ssh: connect to host: Connection refused' }
            @{ success = $true; exitCode = 0; output = $answer }
        }
        Mock -ModuleName Test.LabStorageSetup Test-YurunaCanPrompt { $script:CanPrompt }
        Mock -ModuleName Test.LabStorageSetup Read-LabNasTier { $script:Events.Add("ask $Kind"); [pscustomobject]@{ Kind = $Kind } }
        Mock -ModuleName Test.LabStorageSetup Start-YurunaConfigServiceIfEnabled { $script:Events.Add("restart config service $([bool]$Restart)"); $true }
        Mock -ModuleName Test.LabStorageSetup Get-YurunaConfigContent { @{} }
        Mock -ModuleName Test.LabStorageSetup Resolve-ConfigServiceStart { @{ ShouldStart = $true; Port = 8443 } }
        Mock -ModuleName Test.LabStorageSetup Format-GuestSshDiagnosticHint { "ssh $User@$Address $Command" }
        Mock -ModuleName Test.LabStorageSetup Resolve-LabNasStorageTier {
            @([pscustomobject]@{ Kind = 'pool'; NetworkPath = '//ypool-nas/work/yuruna.pool'; NetworkUser = 'yuruna-pool' },
              [pscustomobject]@{ Kind = 'stash'; NetworkPath = '//ystash-nas/work/yuruna.stash'; NetworkUser = 'yuruna-stash' })
        }
        $script:Mounted = 'yuruna-share: mounted'
        $script:Refused = "yuruna-share: not mounted`nCIFS: VFS: \\ypool-nas Send error in SessSetup = -13`nmount error(13): Permission denied`nNAS mount failed; persistence disabled"
        $script:Unanswered = "yuruna-share: not mounted`nyuruna-nas-credential: pool: the configuration service at 192.0.2.80:8443 did not answer`nmount error(13): Permission denied"
    }
    It 'reports every share mounted and repairs nothing, asking the stash service because it owns its SSH port' {
        foreach ($vm in @($script:Guest.Keys)) { $script:Guest[$vm].Enqueue($script:Mounted) }
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm' -InformationVariable told 6>$null | Should -BeTrue
        $script:Events | Should -Be @(
            'read http://192.0.2.40/api/share',
            'check yuruna-pool-control-service at 192.0.2.60 as pool-control-service-admin',
            'check yuruna-download-agent-service at 192.0.2.143 as download-agent-service-admin')
        @($told | ForEach-Object { "$($_.MessageData)" }) | Should -Be @('Every service VM has its NAS share mounted.')
    }
    It 'ensures the config service before a guest that could not reach it mounts its share again' {
        # The service a guest could not verify, such as one left from a removed
        # runtime tree, is replaced by the ensure; then the refresh mounts.
        $script:Guest['yuruna-pool-control-service'].Enqueue($script:Unanswered)
        $script:Guest['yuruna-pool-control-service'].Enqueue($script:Mounted)
        $script:Guest['yuruna-download-agent-service'].Enqueue($script:Mounted)
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm' -WarningVariable warned 3>$null 6>$null | Should -BeTrue
        @($script:Events)[3..4] | Should -Be @('restart config service False', 'refresh yuruna-pool-control-service at 192.0.2.60 as pool-control-service-admin')
        @($script:Events -like 'ask *') | Should -HaveCount 0
        @($warned | ForEach-Object { "$_" }) | Should -Be @("'yuruna-pool-control-service' (pool-control-service) had not mounted the pool share when it started, and has mounted it now. The guest had logged: yuruna-nas-credential: pool: the configuration service at 192.0.2.80:8443 did not answer") `
            -Because 'a share a new lab missed on its first boot is a fault, even when this check repairs it'
    }
    It 'asks the stash service at the VM''s own address when its marker withholds the URL' {
        # A marker withholds the URL of a VM off the pool's network, such as one
        # on UTM shared networking or a NAT network.
        $script:Markers['stash-service'] = [pscustomobject]@{ active = $true; vmName = 'yuruna-stash-service'; poolWithheld = $true }
        Mock -ModuleName Test.LabStorageSetup Get-GuestAddress { '192.168.64.5' }
        foreach ($vm in @('yuruna-pool-control-service', 'yuruna-download-agent-service')) { $script:Guest[$vm].Enqueue($script:Mounted) }
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.macos.utm' 6>$null | Should -BeTrue
        @($script:Events)[0] | Should -BeExactly 'read http://192.168.64.5/api/share'
    }
    It 'says no address is known, without asking anything, when the stash VM has none' {
        $script:Markers['stash-service'] = [pscustomobject]@{ active = $true; vmName = 'yuruna-stash-service'; poolWithheld = $true }
        Mock -ModuleName Test.LabStorageSetup Get-GuestAddress { $VMName }
        foreach ($vm in @('yuruna-pool-control-service', 'yuruna-download-agent-service')) { $script:Guest[$vm].Enqueue($script:Mounted) }
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.macos.utm' -WarningVariable warned 3>$null 6>$null | Should -BeFalse
        @($script:Events -like 'read *') | Should -HaveCount 0 -Because 'the VM name is the lookup''s answer for no address, not a host to dial'
        @($warned | ForEach-Object { "$_" }) | Should -Be @("Could not read whether 'yuruna-stash-service' (stash-service) has its stash share: no address of the VM is known on this machine.")
    }
    It 'fails, naming the route, when the stash service does not answer' {
        Mock -ModuleName Test.LabStorageSetup Invoke-WebRequest { $script:Events.Add("read $Uri"); throw 'connection refused' }
        foreach ($vm in @('yuruna-pool-control-service', 'yuruna-download-agent-service')) { $script:Guest[$vm].Enqueue($script:Mounted) }
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm' -WarningVariable warned 3>$null 6>$null | Should -BeFalse
        @($script:Events -like 'read http://192.0.2.40/api/share').Count | Should -BeGreaterThan 1
        @($script:Events -like 'read *').Count | Should -BeLessOrEqual 3
        @($script:Events -like 'restart *') | Should -HaveCount 0
        @($warned | ForEach-Object { "$_" }) -join "`n" | Should -Match 'Could not read whether.*http://192\.0\.2\.40/api/share.*connection refused'
    }
    It 'retries a transient stash HTTP timeout on the advertised address without attempting guest SSH or prompting' {
        Mock -ModuleName Test.LabStorageSetup Invoke-WebRequest {
            $script:Events.Add("read $Uri")
            if (@($script:Events -like 'read *').Count -eq 1) { throw 'fixture request timed out' }
            return $script:StashShare
        }
        foreach ($vm in @('yuruna-pool-control-service', 'yuruna-download-agent-service')) { $script:Guest[$vm].Enqueue($script:Mounted) }
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm' -SkipCredentialPrompt 6>$null | Should -BeTrue
        @($script:Events -like 'read *') | Should -Be @('read http://192.0.2.40/api/share', 'read http://192.0.2.40/api/share')
        @($script:Events -like 'restart *') | Should -HaveCount 0
        Should -Invoke Invoke-GuestSsh -ModuleName Test.LabStorageSetup -Times 0 -Exactly -ParameterFilter { $VMName -eq 'yuruna-stash-service' }
        Should -Invoke Read-LabNasTier -ModuleName Test.LabStorageSetup -Times 0 -Exactly
    }
    It 'uses a fresh IPv6 address when the stash marker address is <Address>' -ForEach @(
        @{ Address = 'stale and times out'; Advertised = $true; StaleReturns404 = $false }
        @{ Address = 'stale and serves ordinary HTTP 404 responses'; Advertised = $true; StaleReturns404 = $true }
        @{ Address = 'withheld'; Advertised = $false; StaleReturns404 = $false }
    ) {
        if (-not $Advertised) {
            $script:Markers['stash-service'] = [pscustomobject]@{ active = $true; vmName = 'yuruna-stash-service'; poolWithheld = $true }
        }
        $script:AdvertisedStashAddress = $Advertised
        $script:StaleStashReturns404 = $StaleReturns404
        Mock -ModuleName Test.LabStorageSetup Get-GuestAddress {
            $script:Events.Add("resolve $VMName")
            if (-not $script:AdvertisedStashAddress -and @($script:Events -like 'resolve *').Count -eq 1) { return $VMName }
            return '2001:db8::40'
        }
        Mock -ModuleName Test.LabStorageSetup Invoke-WebRequest {
            $script:Events.Add("read $Uri")
            if ("$Uri" -eq 'http://[2001:db8::40]/api/share') { return $script:StashShare }
            if ($script:StaleStashReturns404) { return [pscustomobject]@{ StatusCode = 404; Content = '404 page not found' } }
            throw 'fixture request timed out'
        }
        foreach ($vm in @('yuruna-pool-control-service', 'yuruna-download-agent-service')) { $script:Guest[$vm].Enqueue($script:Mounted) }
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.macos.utm' 6>$null | Should -BeTrue
        @($script:Events -like 'read *')[-1] | Should -BeExactly 'read http://[2001:db8::40]/api/share'
        if ($StaleReturns404) { @($script:Events -like 'read http://192.0.2.40/healthz').Count | Should -Be 1 }
        @($script:Events -like 'restart *') | Should -HaveCount 0
        @($script:Events -like 'ask *') | Should -HaveCount 0
    }
    It 'does not interpret <Report> as a mounted stash share' -ForEach @(
        @{ Report = 'a nonboolean status'; Content = '{"ok":true,"mounted":"false"}' }
        @{ Report = 'an array containing a valid status object'; Content = '[{"ok":true,"mounted":true}]' }
    ) {
        $script:StashShare = [pscustomobject]@{ StatusCode = 200; Content = $Content }
        foreach ($vm in @('yuruna-pool-control-service', 'yuruna-download-agent-service')) { $script:Guest[$vm].Enqueue($script:Mounted) }
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm' -WarningVariable warned 3>$null 6>$null | Should -BeFalse
        @($script:Events -like 'restart *') | Should -HaveCount 0
        @($warned | ForEach-Object { "$_" }) -join "`n" | Should -Match 'Could not read whether'
    }
    It 'ensures the config service and verifies the stash HTTP report again after a confirmed missing mount' {
        Mock -ModuleName Test.LabStorageSetup Invoke-WebRequest {
            $script:Events.Add("read $Uri")
            if ($script:Events -contains 'restart config service False') { return $script:StashShare }
            return [pscustomobject]@{ StatusCode = 200; Content = '{"ok":true,"mounted":false}' }
        }
        foreach ($vm in @('yuruna-pool-control-service', 'yuruna-download-agent-service')) { $script:Guest[$vm].Enqueue($script:Mounted) }
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm' -SkipCredentialPrompt 6>$null | Should -BeTrue
        @($script:Events | Where-Object { $_ -like 'read *' -or $_ -like 'restart *' }) | Should -Be @(
            'read http://192.0.2.40/api/share', 'restart config service False', 'read http://192.0.2.40/api/share')
        Should -Invoke Invoke-GuestSsh -ModuleName Test.LabStorageSetup -Times 0 -Exactly -ParameterFilter { $VMName -eq 'yuruna-stash-service' }
        Should -Invoke Read-LabNasTier -ModuleName Test.LabStorageSetup -Times 0 -Exactly
    }
    It 'retains the confirmed missing stash mount when subsequent HTTP checks return 404' {
        Mock -ModuleName Test.LabStorageSetup Invoke-WebRequest {
            $script:Events.Add("read $Uri")
            if ($script:Events -contains 'restart config service False') { return [pscustomobject]@{ StatusCode = 404; Content = '404 page not found' } }
            return [pscustomobject]@{ StatusCode = 200; Content = '{"ok":true,"mounted":false}' }
        }
        foreach ($vm in @('yuruna-pool-control-service', 'yuruna-download-agent-service')) { $script:Guest[$vm].Enqueue($script:Mounted) }
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm' -WarningVariable warned 3>$null 6>$null | Should -BeFalse
        @($script:Events -like 'read *').Count | Should -BeGreaterThan 1
        @($script:Events -like 'read */healthz') | Should -HaveCount 0
        @($warned | ForEach-Object { "$_" }) -join "`n" | Should -Match 'has not mounted the stash share'
    }
    Context 'UTM guest-agent fallback' {
        BeforeAll {
            InModuleScope Test.LabStorageSetup {
                function script:Invoke-UtmctlProbe {
                    [CmdletBinding()]
                    param([string[]]$Arguments, [int]$TimeoutSeconds, [switch]$Quiet)
                    $null = $Arguments, $TimeoutSeconds, $Quiet
                    throw 'The guest agent must be mocked in this fixture.'
                }
            }
        }
        AfterAll {
            InModuleScope Test.LabStorageSetup {
                $null = $ExecutionContext.InvokeCommand.InvokeScript($false, { Remove-Item -LiteralPath Function:Invoke-UtmctlProbe }, $null, @())
            }
        }
        BeforeEach {
            $script:Markers['stash-service'].vmName = 'yuruna-stash-42'
            foreach ($vm in @('yuruna-pool-control-service', 'yuruna-download-agent-service')) { $script:Guest[$vm].Enqueue($script:Mounted) }
        }

        It 'verifies the observed stash mount via the guest agent after the HTTP route times out' {
            Mock -ModuleName Test.LabStorageSetup Invoke-WebRequest { $script:Events.Add("read $Uri"); throw 'fixture request timed out' }
            Mock -ModuleName Test.LabStorageSetup Invoke-UtmctlProbe {
                $script:Events.Add('agent check')
                @{ Started = $true; ExitCode = 0; StdOut = 'yuruna-share: mounted'; StdErr = '' }
            }
            Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.macos.utm' 6>$null | Should -BeTrue
            @($script:Events -like 'read *').Count | Should -BeGreaterThan 1
            $script:Events[-1] | Should -BeExactly 'agent check'
            @($script:Events -like 'restart *') | Should -HaveCount 0
            Should -Invoke Invoke-UtmctlProbe -ModuleName Test.LabStorageSetup -Times 1 -Exactly -ParameterFilter {
                $Quiet -and $TimeoutSeconds -eq 10 -and $Arguments.Count -eq 6 -and
                ($Arguments[0..4] -join ' ') -ceq 'exec yuruna-stash-42 --cmd /bin/sh -c' -and
                $Arguments[5] -match 'findmnt .*--mountpoint .*?/mnt/ystash-nas.*--types cifs,smb3'
            }
            Should -Invoke Invoke-GuestSsh -ModuleName Test.LabStorageSetup -Times 0 -Exactly -ParameterFilter { $VMName -eq 'yuruna-stash-42' }
        }

        It 'ensures the config service and refreshes the stash mount through the guest agent' {
            $script:StashShare = [pscustomobject]@{ StatusCode = 200; Content = '{"ok":true,"mounted":false}' }
            Mock -ModuleName Test.LabStorageSetup Invoke-UtmctlProbe {
                if ($Arguments[-1] -match 'systemctl start yuruna-nas-credential-refresh\.service') {
                    $script:Events.Add('agent refresh')
                    return @{ Started = $true; ExitCode = 0; StdOut = 'yuruna-share: mounted'; StdErr = '' }
                }
                $script:Events.Add('agent check')
                @{ Started = $true; ExitCode = 0; StdOut = "yuruna-share: not mounted`nyuruna-nas-credential: stash: the config service did not answer"; StdErr = '' }
            }
            Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.macos.utm' -SkipCredentialPrompt 6>$null | Should -BeTrue
            @($script:Events | Where-Object { $_ -like 'agent *' -or $_ -like 'restart *' }) | Should -Be @(
                'agent check', 'restart config service False', 'agent refresh')
            Should -Invoke Invoke-UtmctlProbe -ModuleName Test.LabStorageSetup -Times 1 -Exactly -ParameterFilter {
                $Quiet -and $TimeoutSeconds -eq 600 -and $Arguments[-1] -match 'systemctl start yuruna-nas-credential-refresh\.service'
            }
            Should -Invoke Read-LabNasTier -ModuleName Test.LabStorageSetup -Times 0 -Exactly
            Should -Invoke Invoke-GuestSsh -ModuleName Test.LabStorageSetup -Times 0 -Exactly -ParameterFilter { $VMName -eq 'yuruna-stash-42' }
        }

        It 'verifies the mounted share with a read-only guest-agent check when the refresh command times out' {
            $script:StashShare = [pscustomobject]@{ StatusCode = 200; Content = '{"ok":true,"mounted":false}' }
            Mock -ModuleName Test.LabStorageSetup Invoke-UtmctlProbe {
                if ($Arguments[-1] -match 'systemctl start yuruna-nas-credential-refresh\.service') {
                    $script:Events.Add('agent refresh')
                    return @{ Started = $true; TimedOut = $true; ExitCode = 124; StdOut = ''; StdErr = '' }
                }
                if ($script:Events -contains 'agent refresh') {
                    $script:Events.Add('agent recheck')
                    return @{ Started = $true; ExitCode = 0; StdOut = 'yuruna-share: mounted'; StdErr = '' }
                }
                $script:Events.Add('agent check')
                @{ Started = $true; ExitCode = 0; StdOut = 'yuruna-share: not mounted'; StdErr = '' }
            }
            Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.macos.utm' -SkipCredentialPrompt 3>$null 6>$null | Should -BeTrue
            @($script:Events | Where-Object { $_ -like 'read *' -or $_ -like 'agent *' -or $_ -like 'restart *' }) | Should -Be @(
                'read http://192.0.2.40/api/share', 'agent check', 'restart config service False', 'agent refresh', 'agent recheck')
            Should -Invoke Invoke-UtmctlProbe -ModuleName Test.LabStorageSetup -Times 2 -Exactly -ParameterFilter {
                $Quiet -and $TimeoutSeconds -eq 10 -and $Arguments[-1] -notmatch 'systemctl start yuruna-nas-credential-refresh\.service'
            }
        }

        It 'does not verify the stash mount from <ResultName>' -ForEach @(
            @{ ResultName = 'partial output after a timeout'; AgentResult = @{ Started = $true; TimedOut = $true; ExitCode = 0; StdOut = 'yuruna-share: mounted'; StdErr = '' } }
            @{ ResultName = 'a successful exit with no standard output'; AgentResult = @{ Started = $true; ExitCode = 0; StdOut = ''; StdErr = 'yuruna-share: mounted' } }
            @{ ResultName = 'a partial match to the mount status line'; AgentResult = @{ Started = $true; ExitCode = 0; StdOut = 'reported yuruna-share: mounted'; StdErr = '' } }
        ) {
            Mock -ModuleName Test.LabStorageSetup Invoke-WebRequest { $script:Events.Add("read $Uri"); throw 'fixture request timed out' }
            $script:FixtureAgentResult = $AgentResult
            Mock -ModuleName Test.LabStorageSetup Invoke-UtmctlProbe { $script:FixtureAgentResult }
            Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.macos.utm' -WarningVariable warned 3>$null 6>$null | Should -BeFalse
            Should -Invoke Invoke-UtmctlProbe -ModuleName Test.LabStorageSetup -Times 1 -Exactly
            $warning = @($warned | ForEach-Object { "$_" }) -join "`n"
            $warning | Should -Match 'Could not read whether'
            $warning | Should -Match 'fixture request timed out'
            $warning | Should -Match 'guest[- ]agent'
            @($script:Events -like 'restart *') | Should -HaveCount 0
        }

        It 'leaves the guest agent unused when the stash mount is verified over HTTP' {
            Mock -ModuleName Test.LabStorageSetup Invoke-UtmctlProbe { throw 'The guest agent was not needed.' }
            Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.macos.utm' 6>$null | Should -BeTrue
            Should -Invoke Invoke-UtmctlProbe -ModuleName Test.LabStorageSetup -Times 0 -Exactly
        }

        It 'asks for both NAS parents in one namespace step when the UTM guest agent reports the stash refused too' {
            Mock -ModuleName Test.LabStorageSetup Get-YurunaConfigContent { @{ networkStorage = @{ labFolder = 'syzygy/macos'; labStorageRoot = '' } } }
            Mock -ModuleName Test.LabStorageSetup Initialize-LabNasNamespace { $script:Events.Add("ask $($Kind -join ',') parent under $LabFolder") }
            $script:StashShare = [pscustomobject]@{ StatusCode = 200; Content = '{"ok":true,"mounted":false}' }
            Mock -ModuleName Test.LabStorageSetup Invoke-UtmctlProbe {
                if ($Arguments[-1] -match 'systemctl start yuruna-nas-credential-refresh\.service') {
                    $script:Events.Add('agent refresh')
                    return @{ Started = $true; ExitCode = 0; StdOut = 'yuruna-share: mounted'; StdErr = '' }
                }
                $script:Events.Add('agent check')
                @{ Started = $true; ExitCode = 0; StdOut = $script:Refused; StdErr = '' }
            }
            foreach ($vm in @('yuruna-pool-control-service', 'yuruna-download-agent-service')) {
                $script:Guest[$vm].Clear(); $script:Guest[$vm].Enqueue($script:Refused); $script:Guest[$vm].Enqueue($script:Mounted)
            }
            Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.macos.utm' 3>$null 6>$null | Should -BeTrue
            @($script:Events -like 'ask *') | Should -Be @('ask pool,stash parent under syzygy/macos')
            Should -Invoke -ModuleName Test.LabStorageSetup Initialize-LabNasNamespace -Times 1 -Exactly -ParameterFilter { ($Kind -join ',') -ceq 'pool,stash' }
            Should -Invoke -ModuleName Test.LabStorageSetup Read-LabNasTier -Times 0 -Exactly
            @($script:Events -like 'restart *') | Should -Be @('restart config service True')
        }
    }
    It 'reports a stash without its share with the console check and the rebuild, after ensuring the config service' {
        $script:StashShare = [pscustomobject]@{ StatusCode = 200; Content = '{"ok":true,"folder":"/mnt/ystash-nas/stash/fixture","mounted":false}' }
        foreach ($vm in @('yuruna-pool-control-service', 'yuruna-download-agent-service')) { $script:Guest[$vm].Enqueue($script:Mounted) }
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm' -WarningVariable warned -InformationVariable told 3>$null 6>$null | Should -BeFalse
        @($script:Events -like 'restart *') | Should -Be @('restart config service False')
        @($script:Events -like 'refresh *') | Should -HaveCount 0 -Because 'the stash VM cannot be reached over SSH'
        @($warned | ForEach-Object { "$_" }) | Should -Be @("'yuruna-stash-service' (stash-service) has not mounted the stash share //ystash-nas/work/yuruna.stash: its daemon reports its folder on the VM's own disk")
        $lines = @($told | ForEach-Object { "$($_.MessageData)" })
        $lines | Should -Contain "  Fix: Its log cannot be read from here, because its daemon owns the VM's SSH port. On the VM's console, sudo journalctl -b | grep -E 'yuruna-nas-credential|mount error' shows the cause."
        $lines | Should -Contain '  Once that is fixed, the guest mounts the share within the hour by itself, or at once after pwsh operate/service/Start-StashVM.ps1 -ForceRebuild.'
    }
    It 'warns, without failing the run, about a stash service that does not report its share for <VMName>' -ForEach @(
        @{ VMName = 'yuruna-stash-service'; RebuildArgument = '' }
        @{ VMName = 'yuruna-stash-42'; RebuildArgument = ' -VMName yuruna-stash-42' }
    ) {
        $script:Markers['stash-service'].vmName = $VMName
        Mock -ModuleName Test.LabStorageSetup Invoke-WebRequest {
            $script:Events.Add("read $Uri")
            if ("$Uri" -eq 'http://192.0.2.40/healthz') { return [pscustomobject]@{ StatusCode = 200; Content = " ok`n" } }
            return [pscustomobject]@{ StatusCode = 404; Content = '404 page not found' }
        }
        foreach ($vm in @('yuruna-pool-control-service', 'yuruna-download-agent-service')) { $script:Guest[$vm].Enqueue($script:Mounted) }
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm' -WarningVariable warned -InformationVariable told 3>$null 6>$null | Should -BeTrue
        @($script:Events -like 'read *') | Should -Be @('read http://192.0.2.40/api/share', 'read http://192.0.2.40/healthz')
        @($warned | ForEach-Object { "$_" }) | Should -Be @("Could not check the stash share of '$VMName' (stash-service): its daemon does not report it. Rebuild the VM to get one that does: pwsh operate/service/Start-StashVM.ps1 -ForceRebuild$RebuildArgument")
        @($told) | Should -HaveCount 0 -Because 'not every share was seen mounted'
    }
    It 'skips a pool control that runs as a process of this machine' {
        $script:Markers['pool-control-service'] = [pscustomobject]@{ active = $true; hostingMode = 'host-process'; baseUrl = 'http://192.0.2.80:8085' }
        $script:Guest['yuruna-download-agent-service'].Enqueue($script:Mounted)
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm' 6>$null | Should -BeTrue
        @($script:Events -like '* yuruna-pool-control-service *') | Should -HaveCount 0
    }
    It 'reaches a guest behind a port forwarded through this machine by its VM name, not by the forward' {
        $script:Markers['pool-control-service'] = [pscustomobject]@{ active = $true; vmName = 'yuruna-pool-control-service'; baseUrl = 'http://192.0.2.10:8081' }
        foreach ($vm in @('yuruna-pool-control-service', 'yuruna-download-agent-service')) { $script:Guest[$vm].Enqueue($script:Mounted) }
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.macos.utm' 6>$null | Should -BeTrue
        @($script:Events)[1] | Should -BeExactly 'check yuruna-pool-control-service at  as pool-control-service-admin' -Because '192.0.2.10 is this machine, which forwards the port'
    }
    It 'asks once for a pool share the NAS refused, restarts the config service, and mounts it in each pool VM again' {
        foreach ($vm in @('yuruna-pool-control-service', 'yuruna-download-agent-service')) { $script:Guest[$vm].Enqueue($script:Refused); $script:Guest[$vm].Enqueue($script:Mounted) }
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm' -WarningVariable warned 3>$null 6>$null | Should -BeTrue
        @($script:Events)[3..6] | Should -Be @(
            'ask pool', 'restart config service True',
            'refresh yuruna-pool-control-service at 192.0.2.60 as pool-control-service-admin',
            'refresh yuruna-download-agent-service at 192.0.2.143 as download-agent-service-admin')
        $script:Events | Should -HaveCount 7
        "$($warned[0])" | Should -BeExactly 'The service VMs could not mount the pool share: mount error(13): Permission denied'
    }
    It 'asks only for the NAS parent of a refused pool share, under the saved LabFolder, then restarts the config service' {
        Mock -ModuleName Test.LabStorageSetup Get-YurunaConfigContent { @{ networkStorage = @{ labFolder = 'syzygy/ubuntu'; labStorageRoot = '' } } }
        Mock -ModuleName Test.LabStorageSetup Initialize-LabNasNamespace { $script:Events.Add("ask $($Kind -join ',') parent under $LabFolder") }
        foreach ($vm in @('yuruna-pool-control-service', 'yuruna-download-agent-service')) { $script:Guest[$vm].Enqueue($script:Refused); $script:Guest[$vm].Enqueue($script:Mounted) }
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm' 3>$null 6>$null | Should -BeTrue
        @($script:Events)[3..4] | Should -Be @('ask pool parent under syzygy/ubuntu', 'restart config service True')
        Should -Invoke -ModuleName Test.LabStorageSetup Read-LabNasTier -Times 0 -Exactly
    }
    It 'asks for the whole refused share when the lab has no LabFolder' {
        Mock -ModuleName Test.LabStorageSetup Get-YurunaConfigContent { @{ networkStorage = @{ labFolder = ''; labStorageRoot = '' } } }
        Mock -ModuleName Test.LabStorageSetup Initialize-LabNasNamespace { $script:Events.Add('ask parent') }
        foreach ($vm in @('yuruna-pool-control-service', 'yuruna-download-agent-service')) { $script:Guest[$vm].Enqueue($script:Refused); $script:Guest[$vm].Enqueue($script:Mounted) }
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm' 3>$null 6>$null | Should -BeTrue
        @($script:Events)[3..4] | Should -Be @('ask pool', 'restart config service True')
        Should -Invoke -ModuleName Test.LabStorageSetup Initialize-LabNasNamespace -Times 0 -Exactly
    }
    It 'asks nothing for a refused share on local lab storage, names New-LocalLabStorage.ps1, and restarts nothing' {
        Mock -ModuleName Test.LabStorageSetup Get-YurunaConfigContent { @{ networkStorage = @{ labFolder = 'syzygy/ubuntu'; labStorageRoot = '/srv/yuruna-lab' } } }
        Mock -ModuleName Test.LabStorageSetup Initialize-LabNasNamespace { $script:Events.Add('ask parent') }
        foreach ($vm in @('yuruna-pool-control-service', 'yuruna-download-agent-service')) { $script:Guest[$vm].Enqueue($script:Refused); $script:Guest[$vm].Enqueue($script:Refused) }
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm' -WarningVariable warned -InformationVariable told 3>$null 6>$null | Should -BeFalse
        $fixes = @($told | ForEach-Object { "$($_.MessageData)" } | Where-Object { $_ -like '  Fix: *' })
        $fixes | Should -HaveCount 2
        $fixes | ForEach-Object { $_ | Should -BeLike "  Fix: This machine's lab storage refused the account * Repair it with: pwsh operate/lab/New-LocalLabStorage.ps1 -LabFolder syzygy/ubuntu" -Because 'the final report names the same repair as the warning, not a lab start' }
        @($script:Events -like 'ask *') | Should -HaveCount 0
        @($script:Events -like 'restart *') | Should -HaveCount 0
        @($script:Events -like 'refresh *') | Should -HaveCount 2 -Because 'the repairs that need no answers still run'
        @($warned | ForEach-Object { "$_" })[0..1] | Should -Be @(
            'The service VMs could not mount the pool share: mount error(13): Permission denied',
            "The pool share is on this machine's lab storage, so it is not asked again. Repair it with: pwsh operate/lab/New-LocalLabStorage.ps1 -LabFolder syzygy/ubuntu")
    }
    It 'names the fix and fails, asking nothing, when <Mode>' -ForEach @(
        @{ Mode = 'nobody can be asked'; Interactive = $false; PromptOptions = @{} }
        @{ Mode = 'the operator kept the current settings'; Interactive = $true; PromptOptions = @{ SkipCredentialPrompt = $true } }
    ) {
        $script:CanPrompt = $Interactive
        foreach ($vm in @('yuruna-pool-control-service', 'yuruna-download-agent-service')) { $script:Guest[$vm].Enqueue($script:Refused); $script:Guest[$vm].Enqueue($script:Refused) }
        $out = @(Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm' @PromptOptions -Verbose -WarningVariable warned -InformationVariable told 4>&1 3>$null 6>$null)
        @($out | Where-Object { $_ -is [bool] }) | Should -Be @($false)
        $detail = @($out | Where-Object { $_ -is [Management.Automation.VerboseRecord] } | ForEach-Object { $_.Message })
        @($script:Events -like 'ask *') | Should -HaveCount 0
        @($script:Events -like 'restart *') | Should -HaveCount 0
        @($script:Events -like 'refresh *') | Should -HaveCount 2 -Because 'each guest tries the share again before the failure is reported'
        @($warned | ForEach-Object { "$_" }) | Should -Be @(
            "'yuruna-pool-control-service' (pool-control-service) has not mounted the pool share //ypool-nas/work/yuruna.pool: mount error(13): Permission denied",
            "'yuruna-download-agent-service' (download-agent-service) has not mounted the pool share //ypool-nas/work/yuruna.pool: mount error(13): Permission denied")
        $lines = @($told | ForEach-Object { "$($_.MessageData)" })
        $detail | Should -Contain '  guest: CIFS: VFS: \\ypool-nas Send error in SessSetup = -13'
        $lines | Should -Not -Contain '  guest: CIFS: VFS: \\ypool-nas Send error in SessSetup = -13' -Because 'the cause line already names a cause the check recognizes'
        $lines | Should -Contain "  Fix: The NAS refused the account 'yuruna-pool' for //ypool-nas/work/yuruna.pool. Run pwsh operate/lab/Start-Syzygy.ps1 from a terminal to correct the account or its password; the run tests them before it stores them."
    }
    It 'names a rebuild and promises no recovery by itself when a guest released a moved share' {
        $moved = "yuruna-share: not mounted`nmount error(13): Permission denied`nyuruna-nas-credential: pool: the configured pool share is //nas/work/lab-b/yuruna.pool, but /mnt/yuruna-pool is set up for //nas/work/lab-a/yuruna.pool, which was unmounted; rebuild this VM to use the configured share"
        foreach ($vm in @('yuruna-pool-control-service', 'yuruna-download-agent-service')) { $script:Guest[$vm].Enqueue($moved); $script:Guest[$vm].Enqueue($moved) }
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm' -SkipCredentialPrompt -InformationVariable told 3>$null 6>$null | Should -BeFalse
        $lines = @($told | ForEach-Object { "$($_.MessageData)" })
        @($lines -like '  Fix: The guest was built for a share the configuration no longer names, and it released that share. *Rebuild it: pwsh operate/service/Start-*VM.ps1 -ForceRebuild*') | Should -HaveCount 2
        @($lines -like '*within the hour by itself*') | Should -HaveCount 0 -Because 'a released share stays released until the guest is rebuilt'
        @($script:Events -like 'ask *') | Should -HaveCount 0
    }
    It 'restarts the config service, asking nothing, when it had no credential to hand out' {
        $script:Guest['yuruna-download-agent-service'].Enqueue($script:Mounted)
        $script:Guest['yuruna-pool-control-service'].Enqueue("yuruna-share: not mounted`nyuruna-nas-credential: pool: the configuration service returned no usable credential")
        $script:Guest['yuruna-pool-control-service'].Enqueue($script:Mounted)
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm' 6>$null | Should -BeTrue
        @($script:Events)[3..4] | Should -Be @('restart config service True', 'refresh yuruna-pool-control-service at 192.0.2.60 as pool-control-service-admin')
        @($script:Events -like 'ask *') | Should -HaveCount 0
    }
    It 'names the rebuild for a guest whose seed lacks the config service, without refreshing it' {
        $script:Guest['yuruna-download-agent-service'].Enqueue($script:Mounted)
        $script:Markers['pool-control-service'].vmName = 'yuruna-pool-control-42'
        $script:Guest['yuruna-pool-control-42'] = [Collections.Generic.Queue[object]]::new()
        $script:Guest['yuruna-pool-control-42'].Enqueue("yuruna-share: not mounted`nyuruna-nas-credential: pool: no host address in /etc/yuruna/host.env")
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm' -InformationVariable told 3>$null 6>$null | Should -BeFalse
        @($script:Events -like 'refresh *') | Should -HaveCount 0
        @($told | ForEach-Object { "$($_.MessageData)" }) | Should -Contain "  Fix: The guest has no address or certificate for this machine's configuration service. Rebuild it: pwsh operate/service/Start-PoolControlVM.ps1 -ForceRebuild -VMName yuruna-pool-control-42"
    }
    It 'checks only the services their starts advertised' {
        $script:Markers['stash-service'] = [pscustomobject]@{ active = $false; vmName = 'yuruna-stash-service'; baseUrl = 'http://192.0.2.40/' }
        $script:Markers['download-agent-service'] = $null
        $script:Markers['pool-control-service'] = [pscustomobject]@{ vmName = 'yuruna-pool-control-service'; baseUrl = 'http://192.0.2.60/' }
        $script:Guest['yuruna-pool-control-service'].Enqueue($script:Mounted)
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm' 6>$null | Should -BeTrue
        $script:Events | Should -Be @('check yuruna-pool-control-service at 192.0.2.60 as pool-control-service-admin') -Because 'a marker without active is a running service'
    }
    It 'fails with the command to check by hand when a guest cannot be read over SSH' {
        $script:Guest['yuruna-download-agent-service'].Enqueue($script:Mounted)
        $script:Guest['yuruna-pool-control-service'].Enqueue($null)
        Confirm-LabServiceStorage -RepoRoot $TestDrive -HostPlatform 'host.ubuntu.kvm' -WarningVariable warned -InformationVariable told 3>$null 6>$null | Should -BeFalse
        @($script:Events -like 'refresh *') | Should -HaveCount 0
        "$($warned[0])" | Should -BeExactly "Could not read 'yuruna-pool-control-service' (pool-control-service) over SSH to check its pool share. Check it by hand:"
        @($told | ForEach-Object { "$($_.MessageData)" }) | Should -Contain 'ssh pool-control-service-admin@192.0.2.60 findmnt /mnt/yuruna-pool'
    }
}

Describe 'the lab scripts check the storage before any service start' {
    It 'Start-Syzygy.ps1 checks the storage before it starts the caching proxy' {
        $text = [IO.File]::ReadAllText((Join-Path $script:RepoRoot 'operate/lab/Start-Syzygy.ps1'))
        $check = $text.IndexOf('Initialize-SyzygyConfiguration -RepoRoot')
        $check | Should -BeGreaterThan -1 -Because 'the lab start checks the storage'
        $check | Should -BeLessThan $text.IndexOf("'Start-CacheVM.ps1'") -Because 'it asks before the caching proxy is built'
    }
    It 'Update-Syzygy.ps1 checks the storage before its wait, where it can still ask' {
        $text = [IO.File]::ReadAllText((Join-Path $script:RepoRoot 'operate/lab/Update-Syzygy.ps1'))
        $check = $text.IndexOf('Initialize-SyzygyConfiguration -RepoRoot')
        $check | Should -BeGreaterThan -1 -Because 'the update asks what the unattended start cannot'
        $check | Should -BeLessThan $text.IndexOf('while ($true)') -Because 'it asks before the wait'
    }
    It 'Start-Syzygy.ps1 checks the service shares after the last service start and fails when one is missing' {
        $text = [IO.File]::ReadAllText((Join-Path $script:RepoRoot 'operate/lab/Start-Syzygy.ps1'))
        $check = $text.IndexOf('Confirm-LabServiceStorage -RepoRoot')
        $check | Should -BeGreaterThan $text.LastIndexOf('VM.ps1') -Because 'every service VM is up before its share is checked'
        $text | Should -Match '(?m)^\s*if \(-not \$WhatIfPreference -and -not \(Confirm-LabServiceStorage -RepoRoot \$repoRoot -HostPlatform \(Get-HostPlatform\) -SkipCredentialPrompt:\$keepSettings\)\) \{\r?\n\s+throw '
    }
}

Describe 'a Syzygy does not keep storage outside a LabFolder' {
    BeforeAll {
        Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.CachingProxy.psm1') -Global -DisableNameChecking
    }
    BeforeEach {
        $script:Storage = @{
            poolStorageNetworkPath = '//fixture/work/pool'; poolStorageSmbAccount = 'custom-pool-account'
            stashStorageNetworkPath = '//fixture/work/stash'; stashStorageSmbAccount = 'custom-stash-account'
        }
        Mock -ModuleName Test.LabStorageSetup Import-LabStorageDependency { }
        Mock -ModuleName Test.LabStorageSetup Get-LabStorageGap { }
        Mock -ModuleName Test.LabStorageSetup Get-YurunaConfigContent { @{ networkStorage = $script:Storage } }
        Mock -ModuleName Test.LabStorageSetup Test-YurunaCanPrompt { $true }
        Mock -ModuleName Test.LabStorageSetup Read-SyzygyContinueChoice { $true }
        Mock -ModuleName Test.LabStorageSetup Get-CachingProxyGitMirrorTokenStatus { @{ Configured = $true; Path = 'fixture' } }
        Mock -ModuleName Test.LabStorageSetup Initialize-CachingProxyGitMirrorToken { $false }
        Mock -ModuleName Test.LabStorageSetup Initialize-LabStorage { $true }
        Mock -ModuleName Test.LabStorageSetup Initialize-LabImageStorage { }
    }

    It 'asks for a LabFolder instead of offering to keep storage that has none' {
        $messages = @(Initialize-SyzygyConfiguration -RepoRoot $script:RepoRoot -HostPlatform 'host.ubuntu.kvm' -Confirm:$false 6>&1)
        $messages[-1] | Should -BeFalse
        @($messages | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData }) |
            Should -Contain 'This storage has no LabFolder. A Syzygy keeps its pool and stash under a LabFolder, so choose one now.'
        Should -Invoke -ModuleName Test.LabStorageSetup Read-SyzygyContinueChoice -Times 0 -Exactly
        Should -Invoke -ModuleName Test.LabStorageSetup Initialize-LabStorage -Times 1 -Exactly -ParameterFilter { $Redefine -and $DefineLabFolder }
    }

    It 'passes the LabFolder the operator named to the redefinition' {
        Initialize-SyzygyConfiguration -RepoRoot $script:RepoRoot -HostPlatform 'host.ubuntu.kvm' -LabFolder 'labs/x' -Confirm:$false 6>$null | Should -BeFalse
        Should -Invoke -ModuleName Test.LabStorageSetup Initialize-LabStorage -Times 1 -Exactly -ParameterFilter { $Redefine -and $LabFolder -ceq 'labs/x' }
    }

    It 'stops, naming the missing LabFolder, when nobody can be asked' {
        Mock -ModuleName Test.LabStorageSetup Test-YurunaCanPrompt { $false }
        { Initialize-SyzygyConfiguration -RepoRoot $script:RepoRoot -HostPlatform 'host.ubuntu.kvm' -Confirm:$false 6>$null } |
            Should -Throw -ExpectedMessage '*networkStorage.labFolder*Nothing was started.'
        Should -Invoke -ModuleName Test.LabStorageSetup Initialize-LabStorage -Times 0 -Exactly
        Should -Invoke -ModuleName Test.LabStorageSetup Read-SyzygyContinueChoice -Times 0 -Exactly
        Should -Invoke -ModuleName Test.LabStorageSetup Initialize-CachingProxyGitMirrorToken -Times 0 -Exactly
    }

    It 'still offers to keep storage that records a LabFolder' {
        $script:Storage.labFolder = 'syzygy/ubuntu'
        Initialize-SyzygyConfiguration -RepoRoot $script:RepoRoot -HostPlatform 'host.ubuntu.kvm' -Confirm:$false 6>$null | Should -BeTrue
        Should -Invoke -ModuleName Test.LabStorageSetup Read-SyzygyContinueChoice -Times 1 -Exactly
        Should -Invoke -ModuleName Test.LabStorageSetup Initialize-LabStorage -Times 1 -Exactly -ParameterFilter { -not $Redefine }
        Should -Invoke -ModuleName Test.LabStorageSetup Initialize-LabImageStorage -Times 1 -Exactly -ParameterFilter { -not $Redefine }
    }
}

Describe 'Syzygy provisions its shared images independently' {
    It 'records only the images answers that passed a fresh NAS access check with <Case>' -ForEach @(
        @{ Case = 'an explicit mount'; HostPlatform = 'host.ubuntu.kvm'; SelectedMount = '/mnt/operator-images'; ExpectedMount = '/mnt/operator-images' }
        @{ Case = 'the macOS default'; HostPlatform = 'host.macos.utm'; SelectedMount = ''; ExpectedMount = '~/.yuruna/mounts/images/nas' }
    ) {
        Mock -ModuleName Yuruna.Common Test-YurunaCanPrompt { $true }
        $path = Join-Path $TestDrive 'shared-images.yml'
        $storage = $script:Complete.Clone()
        $storage.labFolder = 'labs/green'
        $storage.poolStorageNetworkPath = '//pool/work/labs/green/yuruna.pool'
        $storage.stashStorageNetworkPath = '//stash/work/labs/green/yuruna.stash'
        $storage['downloadHeadStartSeconds'] = 301
        $storage.imageStorageMountPoint = $SelectedMount
        Write-StorageConfig -Path $path -Storage $storage
        $script:ImagesBefore = [IO.File]::ReadAllText($path)
        $script:ImagesPath = $path
        $script:ImagesName = Format-YurunaOperatorMessage -Key 'runner.syzygy.images_share'
        $script:ImagesChecks = 0
        Mock -ModuleName Test.LabStorageSetup Test-YurunaCanPrompt { $true }
        Mock -ModuleName Test.LabStorageSetup Read-LabStorageText {
            if ($Question -eq $script:ImagesName) { return '//nas/media' }
            return 'backup'
        }
        Mock -ModuleName Test.LabStorageSetup Read-Host {
            $AsSecureString | Should -BeTrue
            $Prompt | Should -BeExactly "NAS password for 'backup'`nPassword"
            $password = [securestring]::new()
            foreach ($character in 'fixture-password'.ToCharArray()) { $password.AppendChar($character) }
            $password
        }
        Mock -ModuleName Test.LabStorageSetup Test-PoolStorageStoredCredential { $false }
        Mock -ModuleName Test.LabStorageSetup Read-LabNasAddress { [ordered]@{} }
        Mock -ModuleName Test.LabStorageSetup Set-LabNasHostAlias { }
        Mock -ModuleName Test.LabStorageSetup Save-LabNasCredential {
            $script:ImagesChecks | Should -Be 2
            $User | Should -Be 'backup'
            $VaultKey | Should -Match '^smb\.images\.[0-9a-f]{64}$'
        }
        Mock -ModuleName Test.LabStorageSetup Initialize-PoolStorageTargetFolder {
            [IO.File]::ReadAllText($script:ImagesPath) | Should -BeExactly $script:ImagesBefore
            $SecurePassword | Should -Not -BeNullOrEmpty
            $Config.NetworkPath | Should -BeExactly '//nas/media/yuruna.images'
            $ProvisionLabFolder | Should -BeTrue
            $script:ImagesChecks++
            if ($script:ImagesChecks -eq 1) { return @{ ok = $false; error = 'fixture is read only'; unreleased = @() } }
            return @{ ok = $true }
        }
        InModuleScope Test.LabStorageSetup -Parameters @{ Root = $script:RepoRoot; File = $path; Platform = $HostPlatform } {
            param($Root, $File, $Platform)
            Initialize-LabImageStorage -RepoRoot $Root -ConfigPath $File -HostPlatform $Platform -Confirm:$false 3>$null 6>$null
        }

        Should -Invoke -ModuleName Test.LabStorageSetup Initialize-PoolStorageTargetFolder -Times 2 -Exactly
        Should -Invoke -ModuleName Test.LabStorageSetup Save-LabNasCredential -Times 1 -Exactly
        $after = [IO.File]::ReadAllText($path) | ConvertFrom-Yaml
        $after.networkStorage.imageStorageNetworkPath | Should -BeExactly '//nas/media/yuruna.images'
        $after.networkStorage.imageStorageSmbAccount | Should -BeExactly 'backup'
        $after.networkStorage.imageStorageMountPoint | Should -BeExactly $ExpectedMount
        $after.networkStorage['downloadHeadStartSeconds'] | Should -Be 301
        $after.networkStorage.poolStorageNetworkPath | Should -BeExactly $storage.poolStorageNetworkPath
        $after.networkStorage.stashStorageNetworkPath | Should -BeExactly $storage.stashStorageNetworkPath
        $after.repositories.projectUrl | Should -BeExactly 'file:///operator/project'
    }
}
