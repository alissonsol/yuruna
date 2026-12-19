<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42697c34-7060-4995-8ce1-baeb7bd4bbd6
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test pool storage smb pester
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
    Pester coverage for the pure (no-I/O) parts of Test.PoolStorage.psm1: the
    config accessor (off/on cases), SMB path normalization, and the Linux
    credentials-file body. The actual mount/copy are integration-verified on a
    real share (they touch the OS network stack).
#>

BeforeAll {
$here       = Split-Path -Parent $PSCommandPath
$modulePath = Join-Path $here 'Test.PoolStorage.psm1'
Import-Module $modulePath -Force -DisableNameChecking -ErrorAction SilentlyContinue

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking
# Operator messages are compared with the formatter's own rendering, so an
# assertion holds in whichever language the configuration selects.
Import-Module (Join-Path $here '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking

# Build a ledger object the way Read-PoolStorageLedger would (replicated map +
# scalar status), for the pure pending/merge tests.
function Get-TestLedger { param([string[]]$Replicated = @()) $r = [ordered]@{}; foreach ($n in $Replicated) { $r[$n] = '2026-06-10T00:00:00Z' }; return [ordered]@{ replicated = $r } }

# The fixture helpers below sit at file scope, above the first Describe, because that
# is the only region an It block can still reach at run time: a Describe body is
# executed during the discovery pass and everything it declares -- functions included --
# is discarded before the first It runs, so a helper defined inside one would surface
# as a CommandNotFoundException in the assertion rather than as a real failure.

# A pscustomobject of the shape Get-YurunaPoolStorageConfig returns.
function Get-TestPoolConfig { param([string]$LocalPath = '/mnt/ypool-nas') [pscustomobject]@{ MoveLogs = $false; NetworkPath = '//srv/work'; NetworkUser = 'u'; LocalPath = $LocalPath } }

# N cycles, oldest-first (zero-padded so lexical == chronological).
function Get-NSeq { param([int]$N) 1..$N | ForEach-Object { '{0:D6}.d.t.h' -f $_ } }

}

Describe 'Get-ImageStorageConfig' {
    BeforeEach {
        $script:ImagesConfig = @{ networkStorage = @{
                labFolder = 'labs/green'
                imageStorageNetworkPath = '//nas-a/media/yuruna.images'
                imageStorageSmbAccount = 'backup'
                imageStorageMountPoint = '/mnt/yuruna-images'
            } }
    }

    It 'uses an authority-scoped vault credential and a three-hour default for NAS' {
        $first = Get-ImageStorageConfig -Config $script:ImagesConfig
        $script:ImagesConfig.networkStorage.imageStorageNetworkPath = '\\nas-b\media\yuruna.images'
        $second = Get-ImageStorageConfig -Config $script:ImagesConfig
        $first.SharedNas | Should -BeTrue
        $first.SingleDownloadLimit | Should -Be 10800
        $first.CredentialKey | Should -Not -Be 'backup'
        $second.CredentialKey | Should -Not -Be $first.CredentialKey
    }

    It 'keeps the local account and the selected limit' {
        $script:ImagesConfig.networkStorage.labStorageRoot = '/srv/labs'
        $script:ImagesConfig.networkStorage.imageStorageNetworkPath = '//yimages-nas/yuruna.images'
        $script:ImagesConfig.networkStorage.imageStorageSmbAccount = 'yuruna-images'
        $script:ImagesConfig.networkStorage['downloadHeadStartSeconds'] = 90
        $result = Get-ImageStorageConfig -Config $script:ImagesConfig
        $result.SharedNas | Should -BeFalse
        $result.CredentialKey | Should -Be 'yuruna-images'
        $result.SingleDownloadLimit | Should -Be 90
    }

    It 'rejects a nested NAS path, an overlapping LabFolder, and an invalid limit' {
        $script:ImagesConfig.networkStorage.imageStorageNetworkPath = '//nas-a/media/green/yuruna.images'
        { Get-ImageStorageConfig -Config $script:ImagesConfig } | Should -Throw '*share root*'
        $script:ImagesConfig.networkStorage.imageStorageNetworkPath = '//nas-a/media/yuruna.images'
        $script:ImagesConfig.networkStorage.labFolder = 'yuruna.images/green'
        $script:ImagesConfig.networkStorage.poolStorageNetworkPath = '//NAS-A/media/yuruna.images/green/yuruna.pool'
        { Get-ImageStorageConfig -Config $script:ImagesConfig } | Should -Throw '*overlap*'
        $script:ImagesConfig.networkStorage['downloadHeadStartSeconds'] = 0
        { Get-ImageStorageConfig -Config $script:ImagesConfig } | Should -Throw '*downloadHeadStartSeconds*'
        $script:ImagesConfig.networkStorage['downloadHeadStartSeconds'] = 10800.0
        { Get-ImageStorageConfig -Config $script:ImagesConfig } | Should -Throw '*downloadHeadStartSeconds*'
    }
}

Describe 'Get-PoolStorageUncPath (SMB path normalization)' {
    It 'normalizes a Windows UNC input to either style' {
        Assert-Equal -Expected '\\srv\work' -Actual (Get-PoolStorageUncPath -Path '\\srv\work' -Style windows) -Because 'win<-win'
        Assert-Equal -Expected '//srv/work' -Actual (Get-PoolStorageUncPath -Path '\\srv\work' -Style unix) -Because 'unix<-win'
    }
    It 'normalizes a unix //share input to either style' {
        Assert-Equal -Expected '\\srv\work' -Actual (Get-PoolStorageUncPath -Path '//srv/work' -Style windows) -Because 'win<-unix'
        Assert-Equal -Expected '//srv/work' -Actual (Get-PoolStorageUncPath -Path '//srv/work' -Style unix) -Because 'unix<-unix'
    }
    It 'handles a multi-segment share path' {
        Assert-Equal -Expected '\\srv\work\sub' -Actual (Get-PoolStorageUncPath -Path '//srv/work/sub' -Style windows) -Because 'multi win'
        Assert-Equal -Expected '//srv/work/sub' -Actual (Get-PoolStorageUncPath -Path '\\srv\work\sub' -Style unix) -Because 'multi unix'
    }
    It 'keeps a trailing separator and spaces in a share path, so each caller decides how to compare them' {
        Get-PoolStorageUncPath -Path '//srv/work/sub/' -Style windows | Should -BeExactly '\\srv\work\sub\'
        Get-PoolStorageUncPath -Path '\\srv\work\sub\' -Style unix | Should -BeExactly '//srv/work/sub/'
        Get-PoolStorageUncPath -Path '//srv/work/sub//' -Style windows | Should -BeExactly '\\srv\work\sub\'
        Get-PoolStorageUncPath -Path '//nas/My Share/lab folder/yuruna.pool' -Style windows | Should -BeExactly '\\nas\My Share\lab folder\yuruna.pool'
    }
}

Describe 'Test-PoolStorageMountMatch (anchored mount detection)' {
    It 'matches our share at our exact mount point (Linux)' {
        $l = '//srv/work on /mnt/ypool-nas type cifs (rw,relatime,vers=3.0)'
        Assert-True (Test-PoolStorageMountMatch -MountLines @($l) -LocalPath '/mnt/ypool-nas' -NetworkPath '//srv/work') 'linux exact'
    }
    It 'matches our share at our exact mount point (macOS, strips user@)' {
        $l = '//yurunanet@srv/work on /Users/u/Shares/ypool-nas (smbfs, nodev, nosuid)'
        Assert-True (Test-PoolStorageMountMatch -MountLines @($l) -LocalPath '/Users/u/Shares/ypool-nas' -NetworkPath '//srv/work') 'macos exact'
    }
    It 'rejects a DIFFERENT share at the same mount point (share-suffix collision)' {
        $l = '//srv/work2 on /mnt/ypool-nas type cifs (rw)'
        Assert-True (-not (Test-PoolStorageMountMatch -MountLines @($l) -LocalPath '/mnt/ypool-nas' -NetworkPath '//srv/work')) 'work2 != work'
    }
    It 'rejects a target with an additional <Kind> mount row in either order' -ForEach @(
        @{ Kind = 'SMB'; Additional = '//other/work on /tmp/ypool-nas type cifs (rw)' }
        @{ Kind = 'ordinary'; Additional = 'tmpfs on /tmp/ypool-nas type tmpfs (rw)' }
        @{ Kind = 'same-share'; Additional = '//srv/work on /tmp/ypool-nas (smbfs, nodev)' }
    ) {
        $approved = '//user@srv/work on /private/tmp/ypool-nas (smbfs, nodev)'
        $target = @{ LocalPath = '/tmp/ypool-nas/'; NetworkPath = '//srv/work' }
        Test-PoolStorageMountMatch @target -MountLines @($approved, $Additional) | Should -BeFalse
        Test-PoolStorageMountMatch @target -MountLines @($Additional, $approved) | Should -BeFalse
    }
    It 'rejects a server-name-suffix collision' {
        $l = '//other-srv/work on /mnt/ypool-nas type cifs (rw)'
        Assert-True (-not (Test-PoolStorageMountMatch -MountLines @($l) -LocalPath '/mnt/ypool-nas' -NetworkPath '//srv/work')) 'other-srv != srv'
    }
    It 'rejects our share at a DIFFERENT mount point' {
        $l = '//srv/work on /mnt/ypool-nas type cifs (rw)'
        Assert-True (-not (Test-PoolStorageMountMatch -MountLines @($l) -LocalPath '/mnt/other' -NetworkPath '//srv/work')) 'point mismatch'
    }
    It 'rejects a mount-point prefix collision' {
        $l = '//srv/work on /mnt/ypool-nas2 type cifs (rw)'
        Assert-True (-not (Test-PoolStorageMountMatch -MountLines @($l) -LocalPath '/mnt/ypool-nas' -NetworkPath '//srv/work')) 'ypool-nas2 != ypool-nas'
    }
    It 'accepts a Windows-style NetworkPath form (normalized)' {
        $l = '//srv/work on /mnt/ypool-nas type cifs (rw)'
        Assert-True (Test-PoolStorageMountMatch -MountLines @($l) -LocalPath '/mnt/ypool-nas' -NetworkPath '\\srv\work') 'win-form normalized'
    }
    It 'returns false on empty or null mount output' {
        Assert-True (-not (Test-PoolStorageMountMatch -MountLines @() -LocalPath '/mnt/ypool-nas' -NetworkPath '//srv/work')) 'empty'
        Assert-True (-not (Test-PoolStorageMountMatch -MountLines $null -LocalPath '/mnt/ypool-nas' -NetworkPath '//srv/work')) 'null'
    }
}

Describe 'ConvertFrom-PoolStorageMountLine (mount-line parser)' {
    It 'splits a macOS smbfs line into remote/point/host/share-sub (strips user@)' {
        $p = ConvertFrom-PoolStorageMountLine -MountLine '//pooluser@srv/work/sub on /Users/u/Shares/x (smbfs, nodev, nosuid)'
        Assert-Equal -Expected '/Users/u/Shares/x' -Actual $p.MountPoint -Because 'point'
        Assert-Equal -Expected 'srv' -Actual $p.HostName -Because 'host'
        Assert-Equal -Expected 'work/sub' -Actual $p.ShareSub -Because 'share-sub'
    }
    It 'splits a Linux cifs line (type-delimited point)' {
        $p = ConvertFrom-PoolStorageMountLine -MountLine '//srv/work on /mnt/x type cifs (rw,relatime)'
        Assert-Equal -Expected '/mnt/x' -Actual $p.MountPoint -Because 'point'
        Assert-Equal -Expected 'work' -Actual $p.ShareSub -Because 'share-sub'
    }
    It 'parses a hostless mount to an empty share-sub (filtered out downstream)' {
        $p = ConvertFrom-PoolStorageMountLine -MountLine 'map auto_home on /System/Volumes/Data/home'
        Assert-Equal -Expected '' -Actual $p.ShareSub -Because 'no share component'
    }
    It 'returns null for a line with no separator, empty, or null' {
        Assert-Null (ConvertFrom-PoolStorageMountLine -MountLine 'garbage line') 'no separator'
        Assert-Null (ConvertFrom-PoolStorageMountLine -MountLine '') 'empty'
        Assert-Null (ConvertFrom-PoolStorageMountLine -MountLine $null) 'null'
    }
}

Describe 'Get-PoolStorageComparableMountPoint (macOS /private fold)' {
    It 'folds the /private prefix macOS reports for /var, /tmp and /etc' {
        Assert-Equal -Expected '/var/root/Shares/x' -Actual (Get-PoolStorageComparableMountPoint -Path '/private/var/root/Shares/x') -Because 'var'
        Assert-Equal -Expected '/tmp/x'             -Actual (Get-PoolStorageComparableMountPoint -Path '/private/tmp/x')             -Because 'tmp'
        Assert-Equal -Expected '/etc/x'             -Actual (Get-PoolStorageComparableMountPoint -Path '/private/etc/x')             -Because 'etc'
    }
    It 'leaves a path that merely starts with /private alone' {
        Assert-Equal -Expected '/private/data/x' -Actual (Get-PoolStorageComparableMountPoint -Path '/private/data/x') -Because 'not one of the symlinked roots'
        Assert-Equal -Expected '/privateer/x'    -Actual (Get-PoolStorageComparableMountPoint -Path '/privateer/x')    -Because 'prefix must be a whole segment'
    }
    It 'drops a trailing slash but never reduces the root to empty' {
        Assert-Equal -Expected '/mnt/x' -Actual (Get-PoolStorageComparableMountPoint -Path '/mnt/x/') -Because 'trailing slash'
        Assert-Equal -Expected '/'      -Actual (Get-PoolStorageComparableMountPoint -Path '/')      -Because 'root stays root'
        Assert-Equal -Expected ''       -Actual (Get-PoolStorageComparableMountPoint -Path $null)    -Because 'null'
    }
}

Describe 'Test-PoolStorageMountMatch (live-mount detection)' {
    It 'matches a macOS mount reported through /private against the path we asked for' {
        # The root-run case: LocalPath resolves under /var/root, macOS answers
        # /private/var/root. A string compare here reads "not mounted", the
        # remount fails EEXIST, and the caller blames the credential.
        $l = '//yuruna-stash@ystash-nas/yuruna.stash on /private/var/root/Shares/ystash-nas (smbfs, nodev, nosuid)'
        Assert-True (Test-PoolStorageMountMatch -MountLines @($l) -LocalPath '/var/root/Shares/ystash-nas' -NetworkPath '//ystash-nas/yuruna.stash') 'mounted'
    }
    It 'still refuses a different share at the same point' {
        $l = '//yuruna-pool@ypool-nas/yuruna.pool on /private/var/root/Shares/ystash-nas (smbfs)'
        Assert-True (-not (Test-PoolStorageMountMatch -MountLines @($l) -LocalPath '/var/root/Shares/ystash-nas' -NetworkPath '//ystash-nas/yuruna.stash')) 'other share'
    }
    It 'still refuses our share at a different point' {
        $l = '//yuruna-stash@ystash-nas/yuruna.stash on /Users/u/Shares/ystash-nas (smbfs)'
        Assert-True (-not (Test-PoolStorageMountMatch -MountLines @($l) -LocalPath '/var/root/Shares/ystash-nas' -NetworkPath '//ystash-nas/yuruna.stash')) 'other point'
    }
}

Describe 'Get-PoolStorageProcessErrorDetail (credential redaction)' {
    It 'redacts the password mount_smbfs echoes back from the URL it was handed' {
        $raw = 'mount_smbfs: mount error: //yuruna-stash:A%26%5E-Zd5%3D%25wQ@ystash-nas/yuruna.stash: File exists'
        $out = Get-PoolStorageProcessErrorDetail -StdErr $raw
        Assert-True ($out -notmatch 'A%26%5E') 'password gone'
        Assert-True ($out -match '//yuruna-stash:\*\*\*@ystash-nas/yuruna\.stash') 'user + share still readable'
        Assert-True ($out -match 'File exists') 'diagnosis preserved'
    }
    It 'leaves a message with no credential untouched' {
        $out = Get-PoolStorageProcessErrorDetail -StdErr 'mount_smbfs: server connection failed: No route to host'
        Assert-Equal -Expected ': mount_smbfs: server connection failed: No route to host' -Actual $out -Because 'unchanged'
    }
}

Describe 'Test-PoolStorageSudoRefusal (sudo would not run it vs the mount failed)' {
    It 'recognizes a refusal from either sudo implementation' {
        # Both spellings are load-bearing: the C sudo and sudo-rs (Ubuntu's
        # default from 25.10 on) describe the same refusal in different words,
        # and the same script runs on hosts of both kinds. Missing one does not
        # break loudly -- it turns "sudo would not run mount" into "the NAS
        # rejected the credential", which sends the operator to reset a password
        # that was never wrong.
        foreach ($text in @(
            'sudo: a password is required',
            'sudo: a terminal is required to read the password',
            'sudo: no tty present and no askpass program specified',
            'sudo: interactive authentication is required',
            'Sorry, user ytest may not run sudo on syzor202607a.',
            'ytest is not in the sudoers file.')) {
            Assert-True (Test-PoolStorageSudoRefusal -StdErr $text) "refusal recognized: $text"
        }
    }
    It 'does not call a real mount failure a refusal' {
        # These come back on the SAME exit code as a refusal, so a matcher that
        # over-reaches sends the operator to edit sudoers for a share that is
        # simply offline or misnamed.
        foreach ($text in @(
            'mount error(13): Permission denied',
            'mount error(2): No such file or directory',
            'mount error: could not resolve address for ypool-nas: Unknown error',
            'Unable to find suitable address.',
            '')) {
            Assert-True (-not (Test-PoolStorageSudoRefusal -StdErr $text)) "not a refusal: $text"
        }
    }
}

Describe 'Get-PoolStorageLastMountError (the reason travels with the bool)' {
    It 'reports nothing before any mount attempt has failed in this session' {
        # Connect returns a bare bool, so a caller that cannot read the reason
        # states one instead. The accessor exists so it can report one.
        Assert-True ((Get-PoolStorageLastMountError) -is [string]) 'always a string, never $null'
    }
}

Describe 'Dismount-PoolStorageShare on Linux' {
    BeforeEach {
        # The native calls are mocked, so exercise the Linux branch on every host.
        InModuleScope Test.PoolStorage {
            Set-Variable -Name IsWindows -Value $false -Scope Script
            Set-Variable -Name IsMacOS -Value $false -Scope Script
            Set-Variable -Name IsLinux -Value $true -Scope Script
        }
    }

    AfterEach {
        InModuleScope Test.PoolStorage { Remove-Variable -Name IsWindows, IsMacOS, IsLinux -Scope Script }
    }

    It 'names temporary lab mounts when renewing authorization before dismounting' {
        Mock Invoke-YurunaSudo -ModuleName Test.PoolStorage { @{ ExitCode = 0 } }
        Mock Dismount-PoolStorageShare -ModuleName Test.PoolStorage { @{ Ok = $true } }
        $mount = [pscustomobject]@{ LocalPath = '/mnt/fixture'; Mounted = $true }
        Dismount-PoolStorageLabMount -Config $mount
        $mount.Mounted | Should -BeFalse
        Should -Invoke Invoke-YurunaSudo -ModuleName Test.PoolStorage -Times 1 -Exactly -ParameterFilter {
            ($Argument -join ' ') -eq '-v' -and $Reason -match 'temporary lab mounts'
        }
    }

    It 'reports a busy privileged unmount without retrying as an unprivileged user' {
        Mock Invoke-PoolStorageProcessResult -ModuleName Test.PoolStorage {
            if ($FilePath -eq 'sudo') {
                return @{ ExitCode = 32; StdOut = ''; StdErr = 'umount: /mnt/fixture: target is busy.' }
            }
            return @{ ExitCode = 32; StdOut = ''; StdErr = 'umount: /mnt/fixture: must be superuser to unmount.' }
        }

        $released = Dismount-PoolStorageShare -MountPoint '/mnt/fixture'

        $released.Ok | Should -BeFalse
        $released.Busy | Should -BeTrue
        $released.Detail | Should -BeExactly 'sudo: umount: /mnt/fixture: target is busy.'
        Should -Invoke Invoke-PoolStorageProcessResult -ModuleName Test.PoolStorage -Times 0 -Exactly -ParameterFilter {
            $FilePath -eq 'umount'
        }
    }
}

Describe 'Repair-YurunaPoolStorageMount' {
    BeforeEach {
        InModuleScope Test.PoolStorage { Set-Variable -Name IsLinux -Value $true -Scope Script }
        $script:RefreshRuntime = New-YurunaTestTempDir -Prefix 'yuruna-refresh-mount'
        $script:RefreshConfig = [pscustomobject]@{
            NetworkPath = '//nas/work/lab/yuruna.pool'; NetworkUser = 'pool-user'; LocalPath = '/mnt/fixture-pool'
        }
        $script:RefreshMounts = @{
            '/mnt/fixture-pool' = '//nas/work/lab/yuruna.pool'
            '/mnt/fixture-stash' = '//nas/work/lab/yuruna.stash'
        }
        $script:RefreshOperations = [Collections.Generic.List[string]]::new()
        Mock Get-PoolStorageRuntimeDirectory -ModuleName Test.PoolStorage { $script:RefreshRuntime }
        Mock Test-PoolStorageMountEntry -ModuleName Test.PoolStorage { $script:RefreshMounts[$Config.LocalPath] -ceq $Config.NetworkPath }
        Mock Get-PoolStorageTierMount -ModuleName Test.PoolStorage {
            if ($script:RefreshMounts.ContainsKey($Config.LocalPath)) {
                [pscustomobject]@{ Reason = 'mount-point' }
            }
        }
        Mock Dismount-PoolStorageShare -ModuleName Test.PoolStorage {
            $script:RefreshOperations.Add("release $MountPoint")
            $script:RefreshMounts.Remove($MountPoint)
            @{ Ok = $true; Busy = $false; Detail = '' }
        }
        Mock Connect-YurunaPoolStorage -ModuleName Test.PoolStorage {
            $script:RefreshOperations.Add("mount $($Config.LocalPath)")
            $script:RefreshMounts[$Config.LocalPath] = $Config.NetworkPath
            $true
        }
    }

    AfterEach {
        InModuleScope Test.PoolStorage { Remove-Variable -Name IsLinux -Scope Script }
        Remove-YurunaTestTempDir $script:RefreshRuntime
    }

    It 'releases and reconnects only the configured pool mount' {
        $result = Repair-YurunaPoolStorageMount -Config $script:RefreshConfig -Confirm:$false

        $result.Ok | Should -BeTrue
        $result.Detail | Should -BeExactly ''
        $script:RefreshOperations | Should -Be @('release /mnt/fixture-pool', 'mount /mnt/fixture-pool')
        $script:RefreshMounts['/mnt/fixture-stash'] | Should -BeExactly '//nas/work/lab/yuruna.stash'
    }

    It 'keeps a mount that another live lease is using' {
        Enter-PoolStorageMount -Config $script:RefreshConfig -Holder 'runner' -NoMount -Confirm:$false | Should -BeTrue
        $result = Repair-YurunaPoolStorageMount -Config $script:RefreshConfig -Confirm:$false

        $result.Ok | Should -BeFalse
        $result.Detail | Should -BeLike '*runner*'
        $script:RefreshOperations | Should -HaveCount 0
    }

    It 'leaves a different share at the configured mount point' {
        $script:RefreshMounts['/mnt/fixture-pool'] = '//nas/work/another-lab/yuruna.pool'
        $result = Repair-YurunaPoolStorageMount -Config $script:RefreshConfig -Confirm:$false

        $result.Ok | Should -BeFalse
        $result.Detail | Should -BeLike '*does not hold the configured pool share*'
        $script:RefreshOperations | Should -HaveCount 0
    }

    It 'reports a busy unmount and does not reconnect over it' {
        Mock Dismount-PoolStorageShare -ModuleName Test.PoolStorage {
            @{ Ok = $false; Busy = $true; Detail = 'umount: target is busy' }
        }
        $result = Repair-YurunaPoolStorageMount -Config $script:RefreshConfig -Confirm:$false

        $result.Ok | Should -BeFalse
        $result.Detail | Should -BeLike '*target is busy*'
        Should -Invoke Connect-YurunaPoolStorage -ModuleName Test.PoolStorage -Times 0 -Exactly
    }

    It 'leaves a mount that occupies the path after release' {
        Mock Dismount-PoolStorageShare -ModuleName Test.PoolStorage {
            $script:RefreshMounts[$MountPoint] = '//nas/work/another-lab/yuruna.pool'
            @{ Ok = $true; Busy = $false; Detail = '' }
        }
        $result = Repair-YurunaPoolStorageMount -Config $script:RefreshConfig -Confirm:$false

        $result.Ok | Should -BeFalse
        $result.Detail | Should -BeLike '*still occupies*'
        Should -Invoke Connect-YurunaPoolStorage -ModuleName Test.PoolStorage -Times 0 -Exactly
    }

    It 'reports a failed reconnect without exposing a password in the native detail' {
        Mock Connect-YurunaPoolStorage -ModuleName Test.PoolStorage { $false }
        Mock Get-PoolStorageLastMountError -ModuleName Test.PoolStorage { 'Cannot mount //pool-user:fixture-password@nas/work' }
        $result = Repair-YurunaPoolStorageMount -Config $script:RefreshConfig -Confirm:$false

        $result.Ok | Should -BeFalse
        $result.Detail | Should -BeLike '*Cannot mount*//pool-user:***@nas/work*'
        $result.Detail | Should -Not -BeLike '*fixture-password*'
        Should -Invoke Connect-YurunaPoolStorage -ModuleName Test.PoolStorage -Times 1 -Exactly
    }
}

Describe 'Connect-YurunaPoolStorage -SecurePassword (a typed password is proven before it is stored)' -Skip:(-not $IsLinux) {
    BeforeAll {
        # The vault reader the mount falls back to; mocked below so each case
        # can count whether the vault was read.
        function global:Get-Password { param([string]$Username) $null = $Username; 'vault-secret' }
    }
    AfterAll { Remove-Item -LiteralPath function:global:Get-Password -ErrorAction SilentlyContinue }
    BeforeEach {
        $script:MountPoint = Join-Path $TestDrive "mnt-$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $script:MountPoint -Force | Out-Null
        $script:CredFile = Join-Path $TestDrive 'fixture.cred'
        $script:MountedWith = [Collections.Generic.List[string]]::new()
        Mock Get-Password -ModuleName Test.PoolStorage { 'vault-secret' }
        Mock Test-PoolStorageMountEntry -ModuleName Test.PoolStorage { $false }
        Mock Test-PoolStorageCifsHelper -ModuleName Test.PoolStorage { $true }
        Mock Test-PoolStorageWriteProbe -ModuleName Test.PoolStorage { @{ Ok = $true; Error = '' } }
        Mock Get-PoolStorageMountCommand -ModuleName Test.PoolStorage {
            @{ CredentialFile = $script:CredFile; Argument = @('-t', 'cifs', '//srv/work', $script:MountPoint, '-o', "credentials=$script:CredFile") }
        }
        # The mount reads the password from the credentials file it is handed,
        # which exists only for the length of the mount call.
        Mock Invoke-PoolStorageProcessResult -ModuleName Test.PoolStorage {
            param($FilePath, $ArgumentList)
            if ($FilePath -ne 'sudo' -or $ArgumentList[1] -ne 'mount') { throw "Unexpected fixture command: $FilePath $($ArgumentList -join ' ')" }
            $line = [IO.File]::ReadAllLines($script:CredFile) | Where-Object { $_ -like 'password=*' }
            $script:MountedWith.Add($line.Substring('password='.Length))
            @{ ExitCode = 0; StdErr = '' }
        }
    }
    It 'mounts with the typed password and never reads the vault' {
        $typed = [securestring]::new()
        foreach ($c in 'typed-secret'.ToCharArray()) { $typed.AppendChar($c) }
        Connect-YurunaPoolStorage -Config (Get-TestPoolConfig -LocalPath $script:MountPoint) -SecurePassword $typed -Confirm:$false 6>$null | Should -BeTrue
        $script:MountedWith | Should -Be @('typed-secret')
        Should -Invoke Get-Password -ModuleName Test.PoolStorage -Times 0
        Test-Path -LiteralPath $script:CredFile | Should -BeFalse -Because 'the credentials file is removed after the mount'
    }
    It 'mounts with the stored password when none is typed' {
        Connect-YurunaPoolStorage -Config (Get-TestPoolConfig -LocalPath $script:MountPoint) -Confirm:$false 6>$null | Should -BeTrue
        $script:MountedWith | Should -Be @('vault-secret')
        Should -Invoke Get-Password -ModuleName Test.PoolStorage -Times 1 -Exactly -ParameterFilter { $Username -ceq 'u' }
    }
}

Describe 'Connect-YurunaPoolStorage macOS SMB sessions' {
    BeforeEach {
        InModuleScope Test.PoolStorage {
            Set-Variable -Name IsWindows -Value $false -Scope Script
            Set-Variable -Name IsMacOS -Value $true -Scope Script
        }
        $script:MacMountedShares = @{}
        Mock Test-PoolStorageMountEntry -ModuleName Test.PoolStorage {
            $script:MacMountedShares.ContainsKey($Config.LocalPath)
        }
        Mock Test-PoolStorageWriteProbe -ModuleName Test.PoolStorage {
            @{ Ok = $script:MacMountedShares.ContainsKey($Path); Error = 'The fixture share is not mounted.' }
        }
        Mock Invoke-PoolStorageProcessResult -ModuleName Test.PoolStorage {
            if ($FilePath -ne 'mount_smbfs') { throw "Unexpected fixture command: $FilePath" }
            $remote = $ArgumentList[-2]
            if ($ArgumentList -notcontains '-s' -and $remote -like '*/work' -and ($script:MacMountedShares.Values -like '*/work')) {
                return @{ ExitCode = 64; StdErr = 'mount_smbfs: mount error: File exists' }
            }
            $script:MacMountedShares[$ArgumentList[-1]] = $remote
            return @{ ExitCode = 0; StdErr = '' }
        }
    }

    AfterEach {
        InModuleScope Test.PoolStorage { Remove-Variable -Name IsWindows, IsMacOS -Scope Script }
    }

    It 'opens separate temporary sessions for both NAS accounts <InitialState>' -ForEach @(
        @{ InitialState = 'without an existing mapping'; HasExistingShare = $false }
        @{ InitialState = 'and preserves an existing mapping'; HasExistingShare = $true }
    ) {
        $existingPoint = Join-Path $TestDrive 'finder-work'
        $existingRemote = '//finder-user@nas/work'
        if ($HasExistingShare) { $script:MacMountedShares[$existingPoint] = $existingRemote }
        foreach ($kind in 'pool', 'stash') {
            $config = [pscustomobject]@{
                NetworkPath = "//y$kind-nas/work"; NetworkUser = "$kind-user"; LocalPath = (Join-Path $TestDrive "$kind-temporary")
            }
            $credential = [Net.NetworkCredential]::new('', "$kind-fixture").SecurePassword
            try {
                $mounted = Connect-YurunaPoolStorage -Config $config -SecurePassword $credential -Temporary -Confirm:$false 6>$null
                $mounted | Should -BeTrue -Because (Get-PoolStorageLastMountError)
                $script:MacMountedShares[$config.LocalPath] | Should -BeExactly "//${kind}-user:${kind}-fixture@y${kind}-nas/work"
            } finally { $credential.Dispose() }
        }
        $script:MacMountedShares.Count | Should -Be (2 + [int]$HasExistingShare)
        if ($HasExistingShare) { $script:MacMountedShares[$existingPoint] | Should -BeExactly $existingRemote }
        Should -Invoke Invoke-PoolStorageProcessResult -ModuleName Test.PoolStorage -Times 2 -Exactly
    }

    It 'keeps the configured mount command on the normal SMB session path' {
        $config = Get-TestPoolConfig -LocalPath (Join-Path $TestDrive 'configured-mount')
        $credential = [Net.NetworkCredential]::new('', 'fixture').SecurePassword
        try {
            $mounted = Connect-YurunaPoolStorage -Config $config -SecurePassword $credential -Confirm:$false 6>$null
            $mounted | Should -BeTrue -Because (Get-PoolStorageLastMountError)
        } finally { $credential.Dispose() }
        Should -Invoke Invoke-PoolStorageProcessResult -ModuleName Test.PoolStorage -Times 1 -Exactly -ParameterFilter {
            $FilePath -eq 'mount_smbfs' -and $ArgumentList.Count -eq 3 -and
            $ArgumentList[0] -ceq '-N' -and $ArgumentList[1] -ceq '//u:fixture@srv/work' -and
            $ArgumentList[2] -eq $config.LocalPath
        }
    }

    It 'reports a configured mount on the console and a temporary mount only on the verbose stream' {
        # The configured share is mounted first: the fixture refuses a second
        # session mount of the same share after it.
        $configured = Get-TestPoolConfig -LocalPath (Join-Path $TestDrive 'announced-mount')
        $temporary = Get-TestPoolConfig -LocalPath (Join-Path $TestDrive 'temporary-mount')
        $credential = [Net.NetworkCredential]::new('', 'fixture').SecurePassword
        try {
            Connect-YurunaPoolStorage -Config $configured -SecurePassword $credential -Confirm:$false -InformationVariable told 6>$null | Should -BeTrue
            $records = @(Connect-YurunaPoolStorage -Config $temporary -SecurePassword $credential -Temporary -Confirm:$false `
                    -InformationVariable quiet -Verbose 4>&1 6>$null)
        } finally { $credential.Dispose() }
        @($told | ForEach-Object { [string]$_.MessageData }) | Should -Be @(
            Format-YurunaOperatorMessage -Key 'runner.operator_db4097cfaa3c91f0' -Arguments @{ networkPath = '//srv/work'; localPath = $configured.LocalPath })
        @($quiet) | Should -HaveCount 0
        @($records | Where-Object { $_ -is [bool] }) | Should -Be @($true)
        $verbose = Format-YurunaOperatorMessage -Key 'runner.operator_db4097cfaa3c91f0' -Arguments @{ networkPath = '//srv/work'; localPath = $temporary.LocalPath }
        @($records | Where-Object { $_ -is [Management.Automation.VerboseRecord] -and $_.Message -ceq $verbose }) | Should -HaveCount 1
    }
}

Describe 'Connect-YurunaPoolStorage replaces remembered Windows drive mappings' {
    BeforeAll {
        # Stand in for the Windows network provider at the native call boundary.
        # Its remembered profile and visible mappings are separate, as they can
        # be when setup runs in an elevated Windows logon session.
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;

namespace Yuruna {
    public static class PoolStorageNetworkDrive {
        public static readonly Dictionary<string, string> Remembered = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        public static readonly Dictionary<string, string> Visible = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        public static readonly List<string> Cancellations = new List<string>();
        public static readonly List<string> Mappings = new List<string>();
        public static readonly Queue<int> CancelResults = new Queue<int>();
        public static int CancelError;
        public static int MountAttempts;

        public static int WNetCancelConnection2W(string drive, uint flags, bool force) {
            Cancellations.Add($"{drive}|{flags}|{force}");
            // A queued result answers one call, and 0 releases as usual. Once
            // the queue is empty, CancelError answers every call.
            if (CancelResults.Count > 0) {
                int queued = CancelResults.Dequeue();
                if (queued != 0) return queued;
            } else if (CancelError != 0) return CancelError;
            bool removed = Visible.Remove(drive);
            if (flags == 1) removed = Remembered.Remove(drive) || removed;
            return removed ? 0 : 2250;
        }
    }
}
'@
        $script:WindowsMappingCommands = [Collections.Generic.Dictionary[string, scriptblock]]::new()
        $script:WindowsMappingCommands['Get-SmbMapping'] = {
            [CmdletBinding()]
            param([string]$LocalPath)
            # Without -LocalPath it lists every live mapping, as the spare-drive
            # picker reads them.
            $visible = [Yuruna.PoolStorageNetworkDrive]::Visible
            $points = if ($PSBoundParameters.ContainsKey('LocalPath')) { @($LocalPath) } else { @($visible.Keys) }
            foreach ($point in $points) {
                if ($visible.ContainsKey($point)) { [pscustomobject]@{ LocalPath = $point; RemotePath = $visible[$point] } }
            }
        }
        $script:WindowsMappingCommands['Remove-SmbMapping'] = {
            [CmdletBinding()]
            param([string]$LocalPath, [switch]$Force, [switch]$UpdateProfile)
            $null = $Force
            $null = [Yuruna.PoolStorageNetworkDrive]::Visible.Remove($LocalPath)
            if ($UpdateProfile) { $null = [Yuruna.PoolStorageNetworkDrive]::Remembered.Remove($LocalPath) }
        }
        function New-FixtureSmbMapping {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', '', Justification = 'Matches the SMB cmdlet signature using synthetic values.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingUsernameAndPasswordParams', '', Justification = 'Matches the SMB cmdlet signature using synthetic values.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Changes only in-memory fixture mappings.')]
            [CmdletBinding()]
            param([string]$LocalPath, [string]$RemotePath, [string]$UserName, [string]$Password, [bool]$Persistent)
            $null = $UserName, $Password
            [Yuruna.PoolStorageNetworkDrive]::MountAttempts++
            [Yuruna.PoolStorageNetworkDrive]::Mappings.Add("$LocalPath=$RemotePath|$Persistent")
            $rememberedMappings = [Yuruna.PoolStorageNetworkDrive]::Remembered
            if ($rememberedMappings.ContainsKey($LocalPath) -and $rememberedMappings[$LocalPath] -ne $RemotePath) {
                throw [ComponentModel.Win32Exception]::new(1202, 'The local device name has a remembered connection to another network resource.')
            }
            [Yuruna.PoolStorageNetworkDrive]::Visible[$LocalPath] = $RemotePath
            if ($Persistent) { $rememberedMappings[$LocalPath] = $RemotePath }
        }
        $script:WindowsMappingCommands['New-SmbMapping'] = ${function:New-FixtureSmbMapping}
        $script:WindowsMappingCommands['Test-Path'] = {
            param([string]$LiteralPath)
            if ($LiteralPath -notmatch '^(?<drive>[A-Z]:)[\\/]+yuruna\.pool$' -or [Yuruna.PoolStorageNetworkDrive]::Visible[$Matches.drive] -ne '\\srv\work') {
                throw "Unexpected path probe '$LiteralPath' without the mounted parent share."
            }
            $true
        }
        function global:Get-Password { param([string]$Username) $null = $Username; 'vault-secret' }
    }
    AfterAll { Remove-Item -LiteralPath function:global:Get-Password -ErrorAction SilentlyContinue }
    BeforeEach {
        $script:ActualIsWindows = $IsWindows
        Set-Variable -Name IsWindows -Value $true -Scope Global -Force
        [Yuruna.PoolStorageNetworkDrive]::Remembered.Clear()
        [Yuruna.PoolStorageNetworkDrive]::Visible.Clear()
        [Yuruna.PoolStorageNetworkDrive]::Cancellations.Clear()
        [Yuruna.PoolStorageNetworkDrive]::Mappings.Clear()
        [Yuruna.PoolStorageNetworkDrive]::CancelError = 0
        [Yuruna.PoolStorageNetworkDrive]::CancelResults.Clear()
        [Yuruna.PoolStorageNetworkDrive]::MountAttempts = 0
        $script:TypedPassword = [securestring]::new()
        foreach ($character in 'typed-secret'.ToCharArray()) { $script:TypedPassword.AppendChar($character) }
        Mock Test-PoolStorageWriteProbe -ModuleName Test.PoolStorage { @{ Ok = $true; Error = '' } }
        Mock Get-ChildItem -ModuleName Test.PoolStorage -ParameterFilter { $LiteralPath -eq 'Registry::HKEY_CURRENT_USER\Network' } {
            foreach ($drive in [Yuruna.PoolStorageNetworkDrive]::Remembered.Keys) {
                [pscustomobject]@{ PSChildName = $drive.Substring(0, 1) }
            }
        }
        Mock Invoke-PoolStorageBoundedScript -ModuleName Test.PoolStorage {
            param($ScriptBlock, $ArgumentList)
            try {
                $result = @($ScriptBlock.InvokeWithContext($script:WindowsMappingCommands, $null, $ArgumentList))
                @{ TimedOut = $false; Result = if ($result.Count -eq 1) { $result[0] } else { $result }; Error = $null }
            } catch {
                @{ TimedOut = $false; Result = $null; Error = $_.Exception.Message }
            }
        }
    }
    AfterEach {
        Set-Variable -Name IsWindows -Value $script:ActualIsWindows -Scope Global -Force
        $script:TypedPassword.Dispose()
    }
    It 'clears only the configured drive from the profile before mounting the NAS' {
        [Yuruna.PoolStorageNetworkDrive]::Remembered['Y:'] = '\\old-server\work'
        [Yuruna.PoolStorageNetworkDrive]::Remembered['Z:'] = '\\other-server\data'
        [Yuruna.PoolStorageNetworkDrive]::Visible['Z:'] = '\\other-server\data'
        $mounted = Connect-YurunaPoolStorage -Config (Get-TestPoolConfig -LocalPath 'Y:') -SecurePassword $script:TypedPassword -Confirm:$false 6>$null
        $mounted | Should -BeTrue -Because (Get-PoolStorageLastMountError)
        [Yuruna.PoolStorageNetworkDrive]::Cancellations | Should -Be @('Y:|1|False')
        [Yuruna.PoolStorageNetworkDrive]::Remembered['Y:'] | Should -BeExactly '\\srv\work'
        [Yuruna.PoolStorageNetworkDrive]::Remembered['Z:'] | Should -BeExactly '\\other-server\data'
        [Yuruna.PoolStorageNetworkDrive]::Visible['Z:'] | Should -BeExactly '\\other-server\data'
    }
    It 'binds a fresh drive when Windows reports that it has no connection' {
        Connect-YurunaPoolStorage -Config (Get-TestPoolConfig -LocalPath 'Y:') -SecurePassword $script:TypedPassword -Confirm:$false 6>$null | Should -BeTrue
        [Yuruna.PoolStorageNetworkDrive]::Remembered['Y:'] | Should -BeExactly '\\srv\work'
    }
    It 'leaves a healthy matching drive connected' {
        [Yuruna.PoolStorageNetworkDrive]::Remembered['Y:'] = '\\srv\work'
        [Yuruna.PoolStorageNetworkDrive]::Visible['Y:'] = '\\srv\work'
        Connect-YurunaPoolStorage -Config (Get-TestPoolConfig -LocalPath 'Y:') -SecurePassword $script:TypedPassword -Confirm:$false 6>$null | Should -BeTrue
        [Yuruna.PoolStorageNetworkDrive]::Cancellations.Count | Should -Be 0
        [Yuruna.PoolStorageNetworkDrive]::MountAttempts | Should -Be 0
    }
    It 'keeps the previous mapping when Windows reports open files' {
        [Yuruna.PoolStorageNetworkDrive]::Remembered['Y:'] = '\\old-server\work'
        [Yuruna.PoolStorageNetworkDrive]::CancelError = 2401
        Connect-YurunaPoolStorage -Config (Get-TestPoolConfig -LocalPath 'Y:') -SecurePassword $script:TypedPassword -Confirm:$false | Should -BeFalse
        [Yuruna.PoolStorageNetworkDrive]::MountAttempts | Should -Be 0
        [Yuruna.PoolStorageNetworkDrive]::Remembered['Y:'] | Should -BeExactly '\\old-server\work'
    }
    It 'releases the temporary parent mapping before binding the target folder' {
        $config = Get-TestPoolConfig -LocalPath 'Y:'
        $config.NetworkPath = '//srv/work/yuruna.pool'
        $result = Initialize-PoolStorageTargetFolder -Config $config -Confirm:$false 6>$null
        $result.ok | Should -BeTrue -Because $result.error
        [Yuruna.PoolStorageNetworkDrive]::Visible.ContainsKey('Y:') | Should -BeFalse
        [Yuruna.PoolStorageNetworkDrive]::Remembered.ContainsKey('Y:') | Should -BeFalse
        Connect-YurunaPoolStorage -Config $config -SecurePassword $script:TypedPassword -Confirm:$false 6>$null | Should -BeTrue
        [Yuruna.PoolStorageNetworkDrive]::Remembered['Y:'] | Should -BeExactly '\\srv\work\yuruna.pool'
    }
    It 'maps the share root only on a spare drive for the session and writes nothing at the root' {
        # The configured drive is where every later write lands. Mapping the
        # NAS root there, even briefly, risks files outside the target folder
        # when the release fails, and a remembered root mapping returns at
        # the next logon.
        Mock Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage { 'X:' }
        $config = Get-TestPoolConfig -LocalPath 'Y:'
        $config.NetworkPath = '//srv/work/yuruna.pool'
        $result = Initialize-PoolStorageTargetFolder -Config $config -Confirm:$false 6>$null
        $result.ok | Should -BeTrue -Because $result.error
        [Yuruna.PoolStorageNetworkDrive]::Mappings | Should -Be @('X:=\\srv\work|False')
        [Yuruna.PoolStorageNetworkDrive]::Visible.Count | Should -Be 0
        [Yuruna.PoolStorageNetworkDrive]::Remembered.Count | Should -Be 0
        Should -Invoke Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage -Times 1 -Exactly -ParameterFilter { $Exclude -contains 'Y:' }
        Should -Invoke Test-PoolStorageWriteProbe -ModuleName Test.PoolStorage -Times 0 -Exactly
    }
    It 'uses a spare drive for the share root when the first drive has a disconnected remembered mapping' {
        $rememberedDrive = Get-PoolStorageLabMountPoint -Exclude @('Y:', 'Z:')
        $spareDrive = Get-PoolStorageLabMountPoint -Exclude @('Y:', 'Z:', $rememberedDrive)
        [Yuruna.PoolStorageNetworkDrive]::Remembered[$rememberedDrive] = '\\fileserver\home'
        $config = Get-TestPoolConfig -LocalPath 'Y:'
        $config.NetworkPath = '//srv/work/yuruna.pool'

        $result = Initialize-PoolStorageTargetFolder -Config $config -ReservedLocalPath 'Z:' -Confirm:$false 6>$null

        $result.ok | Should -BeTrue -Because $result.error
        [Yuruna.PoolStorageNetworkDrive]::Mappings | Should -Be @("${spareDrive}=\\srv\work|False")
        [Yuruna.PoolStorageNetworkDrive]::Cancellations | Should -Be @("$spareDrive|1|False")
        [Yuruna.PoolStorageNetworkDrive]::Remembered.Count | Should -Be 1
        [Yuruna.PoolStorageNetworkDrive]::Remembered[$rememberedDrive] | Should -BeExactly '\\fileserver\home'
    }
    It 'maps nothing and reports the share when no spare drive is free' {
        Mock Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage { throw 'No spare drive letter is available.' }
        $config = Get-TestPoolConfig -LocalPath 'Y:'
        $config.NetworkPath = '//srv/work/yuruna.pool'
        $result = Initialize-PoolStorageTargetFolder -Config $config -Confirm:$false 6>$null
        $result.ok | Should -BeFalse
        $result.error | Should -BeLike "*//srv/work*yuruna.pool*No spare drive letter*"
        [Yuruna.PoolStorageNetworkDrive]::MountAttempts | Should -Be 0
    }
    It 'reports a share root mapping it could not release, which no later logon restores' {
        Mock Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage { 'X:' }
        [Yuruna.PoolStorageNetworkDrive]::CancelError = 2401
        $config = Get-TestPoolConfig -LocalPath 'Y:'
        $config.NetworkPath = '//srv/work/yuruna.pool'
        $result = Initialize-PoolStorageTargetFolder -Config $config -Confirm:$false 6>$null
        $result.ok | Should -BeFalse
        $result.error | Should -BeLike "*'X:'*2401*"
        [Yuruna.PoolStorageNetworkDrive]::Remembered.Count | Should -Be 0
        [Yuruna.PoolStorageNetworkDrive]::Visible.ContainsKey('Y:') | Should -BeFalse
    }
    It 'writes the probe file only when the caller does not skip it' -ForEach @(
        @{ Skip = $false; Probes = 1 }
        @{ Skip = $true; Probes = 0 }
    ) {
        $mounted = Connect-YurunaPoolStorage -Config (Get-TestPoolConfig -LocalPath 'X:') -SecurePassword $script:TypedPassword -Temporary -SkipWriteProbe:$Skip -Confirm:$false 6>$null
        $mounted | Should -BeTrue -Because (Get-PoolStorageLastMountError)
        Should -Invoke Test-PoolStorageWriteProbe -ModuleName Test.PoolStorage -Times $Probes -Exactly
    }

    It 'reports a configured mount once on the console' {
        $expected = Format-YurunaOperatorMessage -Key 'runner.operator_db4097cfaa3c91f0' -Arguments @{ networkPath = '//srv/work'; localPath = 'Y:' }
        Connect-YurunaPoolStorage -Config (Get-TestPoolConfig -LocalPath 'Y:') -SecurePassword $script:TypedPassword -Confirm:$false `
            -InformationVariable told 6>$null | Should -BeTrue
        @($told | ForEach-Object { [string]$_.MessageData }) | Should -Be @($expected)
    }
    It 'says nothing on the console when the configured drive already holds the share' {
        [Yuruna.PoolStorageNetworkDrive]::Remembered['Y:'] = '\\srv\work'
        [Yuruna.PoolStorageNetworkDrive]::Visible['Y:'] = '\\srv\work'
        Connect-YurunaPoolStorage -Config (Get-TestPoolConfig -LocalPath 'y:') -SecurePassword $script:TypedPassword -Confirm:$false `
            -InformationVariable told 6>$null | Should -BeTrue
        @($told) | Should -HaveCount 0
        [Yuruna.PoolStorageNetworkDrive]::MountAttempts | Should -Be 0
    }
    It 'reports a temporary mount only on the verbose stream' {
        $expected = Format-YurunaOperatorMessage -Key 'runner.operator_db4097cfaa3c91f0' -Arguments @{ networkPath = '//srv/work'; localPath = 'X:' }
        $records = @(Connect-YurunaPoolStorage -Config (Get-TestPoolConfig -LocalPath 'X:') -SecurePassword $script:TypedPassword -Temporary -SkipWriteProbe `
                -Confirm:$false -InformationVariable told -Verbose 4>&1 6>$null)
        @($records | Where-Object { $_ -is [bool] }) | Should -Be @($true)
        @($told) | Should -HaveCount 0
        @($records | Where-Object { $_ -is [Management.Automation.VerboseRecord] -and $_.Message -ceq $expected }) | Should -HaveCount 1
    }
    It 'warns with the share, the drive and the reason when Windows refuses the mapping' {
        [Yuruna.PoolStorageNetworkDrive]::Remembered['X:'] = '\\fileserver\home'
        Connect-YurunaPoolStorage -Config (Get-TestPoolConfig -LocalPath 'X:') -SecurePassword $script:TypedPassword -Temporary -Confirm:$false `
            -WarningVariable warned 3>$null | Should -BeFalse
        $reason = Get-PoolStorageLastMountError
        $reason | Should -BeLike '*remembered connection to another network resource*'
        @($warned | ForEach-Object { "$_" }) | Should -Be @(
            Format-YurunaOperatorMessage -Key 'runner.operator_e72d4f99a676e7f8' -Arguments @{ networkPath = '//srv/work'; localPath = 'X:'; message = $reason })
        [Yuruna.PoolStorageNetworkDrive]::Remembered['X:'] | Should -BeExactly '\\fileserver\home'
    }
    It 'warns that no password is stored for the account and maps nothing' {
        Mock Get-Password -ModuleName Test.PoolStorage { '' }
        Connect-YurunaPoolStorage -Config (Get-TestPoolConfig -LocalPath 'Y:') -Confirm:$false -WarningVariable warned 3>$null | Should -BeFalse
        @($warned | ForEach-Object { "$_" }) | Should -Be @(Format-YurunaOperatorMessage -Key 'runner.operator_26dda5a61641423a' -Arguments @{ networkUser = 'u' })
        Get-PoolStorageLastMountError | Should -BeExactly "no password is stored in the vault for 'u'"
        [Yuruna.PoolStorageNetworkDrive]::MountAttempts | Should -Be 0
    }
    It 'warns that the share is not writable by the account and leaves the mapping in place' {
        Mock Test-PoolStorageWriteProbe -ModuleName Test.PoolStorage { @{ Ok = $false; Error = 'Access is denied.' } }
        Connect-YurunaPoolStorage -Config (Get-TestPoolConfig -LocalPath 'Y:') -SecurePassword $script:TypedPassword -Confirm:$false `
            -WarningVariable warned 3>$null | Should -BeFalse
        @($warned | ForEach-Object { "$_" }) | Should -Be @(Format-YurunaOperatorMessage -Key 'runner.operator_9b9e7a8e3088e064' -Arguments @{
                networkPath = '//srv/work'; localPath = 'Y:'; networkUser = 'u'; error = 'Access is denied.' })
        [Yuruna.PoolStorageNetworkDrive]::Visible['Y:'] | Should -BeExactly '\\srv\work'
    }
    It 'maps the configured share path <Path> without its trailing separator' -ForEach @(
        @{ Path = '//srv/work/sub/'; Remote = '\\srv\work\sub' }
        @{ Path = '\\srv\work\sub\'; Remote = '\\srv\work\sub' }
        @{ Path = '//srv/work/sub//'; Remote = '\\srv\work\sub' }
        @{ Path = '//srv/work/'; Remote = '\\srv\work' }
    ) {
        $config = Get-TestPoolConfig -LocalPath 'Y:'
        $config.NetworkPath = $Path
        Connect-YurunaPoolStorage -Config $config -SecurePassword $script:TypedPassword -Confirm:$false 6>$null | Should -BeTrue
        [Yuruna.PoolStorageNetworkDrive]::Mappings | Should -Be @("Y:=$Remote|True")
        Test-PoolStorageMountEntry -Config $config | Should -BeTrue
        # The next start finds the drive it mapped and maps nothing again.
        Connect-YurunaPoolStorage -Config $config -Confirm:$false 6>$null | Should -BeTrue
        [Yuruna.PoolStorageNetworkDrive]::MountAttempts | Should -Be 1
    }
    It 'maps the configured share path <Path> as written when it has no trailing separator' -ForEach @(
        @{ Path = '//srv/work'; Remote = '\\srv\work' }
        @{ Path = '//nas/My Share/lab folder/yuruna.pool'; Remote = '\\nas\My Share\lab folder\yuruna.pool' }
    ) {
        $config = Get-TestPoolConfig -LocalPath 'Y:'
        $config.NetworkPath = $Path
        Connect-YurunaPoolStorage -Config $config -SecurePassword $script:TypedPassword -Confirm:$false 6>$null | Should -BeTrue
        [Yuruna.PoolStorageNetworkDrive]::Mappings | Should -Be @("Y:=$Remote|True")
    }
    It 'announces the share root mapping only on the verbose stream' {
        Mock Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage { 'X:' }
        $config = Get-TestPoolConfig -LocalPath 'Y:'
        $config.NetworkPath = '//srv/work/yuruna.pool'
        $result = Initialize-PoolStorageTargetFolder -Config $config -Confirm:$false -InformationVariable told 6>$null
        $result.ok | Should -BeTrue -Because $result.error
        @($told) | Should -HaveCount 0
    }
    It 'reserves the other tier''s drive for the share root mapping' {
        Mock Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage { 'X:' }
        $config = Get-TestPoolConfig -LocalPath 'Y:'
        $config.NetworkPath = '//srv/work/yuruna.pool'
        $result = Initialize-PoolStorageTargetFolder -Config $config -ReservedLocalPath 'z:' -Confirm:$false 6>$null
        $result.ok | Should -BeTrue -Because $result.error
        Should -Invoke Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage -Times 1 -Exactly -ParameterFilter {
            $Exclude -contains 'Y:' -and $Exclude -contains 'z:' }
    }
    It 'picks a spare drive that is not excluded and holds no live mapping, with <Mapped> mapped and <Excluded> excluded' -ForEach @(
        @{ Mapped = 'Z:'; Excluded = 'y:' }
        @{ Mapped = 'y:'; Excluded = 'z:' }
    ) {
        [Yuruna.PoolStorageNetworkDrive]::Visible[$Mapped] = '\\srv\work'
        $taken = @([Environment]::GetLogicalDrives() | ForEach-Object { $_.TrimEnd([char[]]'\/') })
        $picked = Get-PoolStorageLabMountPoint -Exclude $Excluded
        $picked | Should -Match '^[D-X]:$'
        $picked | Should -Not -BeIn $taken
    }
    It 'stops when every drive from D: to Z: is taken' {
        $every = @(68..90 | ForEach-Object { "$([char]$_):".ToLowerInvariant() })
        { Get-PoolStorageLabMountPoint -Exclude $every } | Should -Throw -ExpectedMessage 'No spare drive letter is available*'
    }

    Context 'Dismount-PoolStorageShare' {
        BeforeEach {
            [Yuruna.PoolStorageNetworkDrive]::Visible['Y:'] = '\\srv\work\lab\yuruna.pool'
            [Yuruna.PoolStorageNetworkDrive]::Remembered['Y:'] = '\\srv\work\lab\yuruna.pool'
        }
        AfterEach { $null = $script:WindowsMappingCommands.Remove('Get-SmbConnection') }
        It 'releases a drive that nothing holds while the same share counts a file open through another drive' {
            # Remove-Syzygy maps the share root on a spare drive to check the
            # LabFolder. The SMB client counts opens per server and share, so a
            # directory read through that drive shows on the configured drive's
            # share too, and must not hold the configured drive.
            [Yuruna.PoolStorageNetworkDrive]::Visible['X:'] = '\\srv\work'
            $script:WindowsMappingCommands['Get-SmbConnection'] = {
                [CmdletBinding()] param()
                [pscustomobject]@{ ServerName = 'srv'; ShareName = 'work'; NumOpens = 1 }
            }
            $released = Dismount-PoolStorageShare -MountPoint 'Y:'
            $released.Ok | Should -BeTrue -Because $released.Detail
            [Yuruna.PoolStorageNetworkDrive]::Cancellations | Should -Be @('Y:|1|False')
            [Yuruna.PoolStorageNetworkDrive]::Visible.ContainsKey('Y:') | Should -BeFalse
            [Yuruna.PoolStorageNetworkDrive]::Remembered.ContainsKey('Y:') | Should -BeFalse -Because 'a remembered mapping returns at the next logon'
            [Yuruna.PoolStorageNetworkDrive]::Visible['X:'] | Should -BeExactly '\\srv\work'
        }
        It 'keeps a drive that Windows reports in use (<Code>) and reports it as busy, never forcing it' -ForEach @(
            @{ Code = 2401 }
            @{ Code = 2404 }
        ) {
            [Yuruna.PoolStorageNetworkDrive]::CancelError = $Code
            $released = Dismount-PoolStorageShare -MountPoint 'Y:'
            $released.Ok | Should -BeFalse
            $released.Busy | Should -BeTrue
            $released.Detail | Should -BeLike "*'Y:' (Windows error $Code)*"
            [Yuruna.PoolStorageNetworkDrive]::Cancellations | Should -Be @('Y:|1|False')
            [Yuruna.PoolStorageNetworkDrive]::Visible['Y:'] | Should -BeExactly '\\srv\work\lab\yuruna.pool'
        }
        It 'reports another Windows refusal as a failure that is not busy' {
            [Yuruna.PoolStorageNetworkDrive]::CancelError = 5
            $released = Dismount-PoolStorageShare -MountPoint 'Y:'
            $released.Ok | Should -BeFalse
            $released.Busy | Should -BeFalse
            $released.Detail | Should -BeLike "*'Y:' (Windows error 5)*"
        }
        It 'counts a drive that is already disconnected as released' {
            [Yuruna.PoolStorageNetworkDrive]::Visible.Clear()
            [Yuruna.PoolStorageNetworkDrive]::Remembered.Clear()
            $released = Dismount-PoolStorageShare -MountPoint 'Y:'
            $released.Ok | Should -BeTrue -Because $released.Detail
        }
        It 'reports a release the SMB client did not answer in time' {
            Mock Invoke-PoolStorageBoundedScript -ModuleName Test.PoolStorage { @{ TimedOut = $true; Result = $null; Error = $null } }
            $released = Dismount-PoolStorageShare -MountPoint 'Y:'
            $released.Ok | Should -BeFalse
            $released.Busy | Should -BeFalse
            $released.Detail | Should -BeExactly (Format-YurunaOperatorMessage -Key 'runner.operator_66aa988d9b33c94c')
        }
    }

    Context 'a LabFolder tier prepared on a spare drive' {
        BeforeEach {
            # Linux sudo authorization, the directories created on the share
            # and the pause before a second release attempt stay out of the
            # fixture; every drive mapping goes through it.
            Mock Initialize-PoolStorageLabMountAuthorization -ModuleName Test.PoolStorage { }
            Mock Start-Sleep -ModuleName Test.PoolStorage { }
            Mock Invoke-PoolStorageBoundedScript -ModuleName Test.PoolStorage { @{ TimedOut = $false; Result = @{ Created = $true; TagError = '' }; Error = $null } } -ParameterFilter {
                "$ScriptBlock" -match 'CreateDirectory'
            }
            $script:LabTier = Get-TestPoolConfig -LocalPath 'y:'
            $script:LabTier.NetworkPath = '//srv/work/lab/yuruna.pool'
        }
        It 'reserves the other tier''s drive for every temporary mount' {
            Mock Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage { 'X:' }
            $result = Initialize-PoolStorageTargetFolder -Config $script:LabTier -SecurePassword $script:TypedPassword -ReservedLocalPath 'z:' `
                -ProvisionLabFolder -Confirm:$false 6>$null
            $result.ok | Should -BeTrue -Because $result.error
            Should -Invoke Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage -Times 1 -Exactly -ParameterFilter {
                $Exclude -contains 'y:' -and $Exclude -contains 'z:' }
            [Yuruna.PoolStorageNetworkDrive]::Mappings | Should -Be @('X:=\\srv\work|False', 'X:=\\srv\work\lab\yuruna.pool|False')
            [Yuruna.PoolStorageNetworkDrive]::Visible.Count | Should -Be 0
            [Yuruna.PoolStorageNetworkDrive]::Remembered.Count | Should -Be 0
        }
        It 'excludes only its own drive when the caller reserves none' {
            Mock Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage { 'X:' }
            $result = Initialize-PoolStorageTargetFolder -Config $script:LabTier -SecurePassword $script:TypedPassword -ProvisionLabFolder -Confirm:$false 6>$null
            $result.ok | Should -BeTrue -Because $result.error
            Should -Invoke Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage -Times 1 -Exactly -ParameterFilter {
                @($Exclude).Count -eq 1 -and $Exclude[0] -eq 'y:' }
        }
        It 'maps no temporary mount on the <Kind> drive or the other tier''s drive' -ForEach @(
            @{ Kind = 'pool'; Configured = 'y:'; Reserved = 'z:' }
            @{ Kind = 'stash'; Configured = 'z:'; Reserved = 'y:' }
        ) {
            $tier = Get-TestPoolConfig -LocalPath $Configured
            $tier.NetworkPath = "//srv/work/lab/yuruna.$Kind"
            $result = Initialize-PoolStorageTargetFolder -Config $tier -SecurePassword $script:TypedPassword -ReservedLocalPath $Reserved `
                -ProvisionLabFolder -Confirm:$false 6>$null
            $result.ok | Should -BeTrue -Because $result.error
            [Yuruna.PoolStorageNetworkDrive]::Mappings | Should -HaveCount 2
            $drives = @([Yuruna.PoolStorageNetworkDrive]::Mappings | ForEach-Object { $_.Substring(0, 2) } | Select-Object -Unique)
            $drives | Should -HaveCount 1
            $drives[0] | Should -Not -BeIn @('Y:', 'Z:')
            [Yuruna.PoolStorageNetworkDrive]::Visible.Count | Should -Be 0
        }
        It 'announces neither temporary mount on the console' {
            Mock Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage { 'X:' }
            $records = @(Initialize-PoolStorageTargetFolder -Config $script:LabTier -SecurePassword $script:TypedPassword -ProvisionLabFolder `
                    -Confirm:$false -InformationVariable told -Verbose 4>&1 6>$null)
            $result = @($records | Where-Object { $_ -is [hashtable] })
            $result | Should -HaveCount 1
            $result[0].ok | Should -BeTrue -Because $result[0].error
            @($told) | Should -HaveCount 0
            $said = @($records | Where-Object { $_ -is [Management.Automation.VerboseRecord] } | ForEach-Object { $_.Message })
            foreach ($share in '//srv/work', '//srv/work/lab/yuruna.pool') {
                $said | Should -Contain (Format-YurunaOperatorMessage -Key 'runner.operator_db4097cfaa3c91f0' -Arguments @{ networkPath = $share; localPath = 'X:' })
            }
        }
        It 'returns the parent share rejection for the setup prompt without a second warning' {
            Mock Invoke-PoolStorageBoundedScript -ModuleName Test.PoolStorage {
                @{ TimedOut = $false; Result = $null; Error = 'Permission denied' }
            } -ParameterFilter { "$ScriptBlock" -match 'New-SmbMapping' }
            $records = @(Initialize-PoolStorageTargetFolder -Config $script:LabTier -SecurePassword $script:TypedPassword `
                    -ProvisionLabFolder -Confirm:$false 3>&1 6>$null)
            $records | Should -HaveCount 1
            $records[0].ok | Should -BeFalse
            $records[0].error | Should -BeExactly "Could not mount the parent share '//srv/work' to prepare 'lab/yuruna.pool'. Permission denied"
        }
        It 'reports a temporary mapping it could not release once, as a release failure, and carries it for a later release' {
            Mock Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage { 'X:' }
            [Yuruna.PoolStorageNetworkDrive]::CancelError = 2401
            $result = Initialize-PoolStorageTargetFolder -Config $script:LabTier -SecurePassword $script:TypedPassword -ProvisionLabFolder -Confirm:$false 6>$null
            $result.ok | Should -BeFalse
            $result.created | Should -BeTrue
            $result.stage | Should -BeExactly 'unmount'
            [regex]::Matches($result.error, [regex]::Escape("Could not release network drive 'X:'")).Count | Should -Be 1
            [Yuruna.PoolStorageNetworkDrive]::Cancellations | Should -Be @('X:|1|False', 'X:|1|False')
            [Yuruna.PoolStorageNetworkDrive]::Mappings | Should -Be @('X:=\\srv\work|False')
            @($result.unreleased | ForEach-Object { "$($_.LocalPath)=$($_.NetworkPath)" }) | Should -Be @('X:=//srv/work')
            # Once nothing holds it, the exported release takes the carried mount as it is.
            [Yuruna.PoolStorageNetworkDrive]::CancelError = 0
            foreach ($held in $result.unreleased) { Dismount-PoolStorageLabMount -Config $held }
            [Yuruna.PoolStorageNetworkDrive]::Visible.Count | Should -Be 0
        }
        It 'verifies the tier when a second attempt releases the temporary mapping' {
            Mock Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage { 'X:' }
            [Yuruna.PoolStorageNetworkDrive]::CancelResults.Enqueue(2401)
            $result = Initialize-PoolStorageTargetFolder -Config $script:LabTier -SecurePassword $script:TypedPassword -ProvisionLabFolder -Confirm:$false 6>$null
            $result.ok | Should -BeTrue -Because $result.error
            $result.error | Should -BeExactly ''
            $result.stage | Should -BeExactly ''
            $result.unreleased.Count | Should -Be 0
            [Yuruna.PoolStorageNetworkDrive]::Mappings | Should -Be @('X:=\\srv\work|False', 'X:=\\srv\work\lab\yuruna.pool|False')
            [Yuruna.PoolStorageNetworkDrive]::Visible.Count | Should -Be 0
            Should -Invoke Start-Sleep -ModuleName Test.PoolStorage -Times 1 -Exactly
        }
        It 'reports a verified tier whose mapping could not be released as a release failure' {
            Mock Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage { 'X:' }
            [Yuruna.PoolStorageNetworkDrive]::CancelResults.Enqueue(0)
            [Yuruna.PoolStorageNetworkDrive]::CancelError = 2401
            $result = Initialize-PoolStorageTargetFolder -Config $script:LabTier -SecurePassword $script:TypedPassword -ProvisionLabFolder -Confirm:$false 6>$null
            $result.ok | Should -BeFalse
            $result.stage | Should -BeExactly 'unmount'
            [regex]::Matches($result.error, [regex]::Escape("Could not release network drive 'X:'")).Count | Should -Be 1
            [Yuruna.PoolStorageNetworkDrive]::Visible['X:'] | Should -BeExactly '\\srv\work\lab\yuruna.pool'
            @($result.unreleased | ForEach-Object { "$($_.LocalPath)=$($_.NetworkPath)" }) | Should -Be @('X:=//srv/work/lab/yuruna.pool')
        }
        It 'keeps a refused share as the failure when its mapping also stays, and carries that mapping' {
            Mock Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage { 'X:' }
            Mock Test-PoolStorageWriteProbe -ModuleName Test.PoolStorage { @{ Ok = $false; Error = 'Access is denied.' } }
            [Yuruna.PoolStorageNetworkDrive]::CancelResults.Enqueue(0)
            [Yuruna.PoolStorageNetworkDrive]::CancelError = 2401
            $records = @(Initialize-PoolStorageTargetFolder -Config $script:LabTier -SecurePassword $script:TypedPassword `
                    -ProvisionLabFolder -Confirm:$false 3>&1 6>$null)
            $records | Should -HaveCount 1
            $result = $records[0]
            $result.ok | Should -BeFalse
            $result.stage | Should -BeExactly ''
            $result.error | Should -BeLike "Could not verify the selected share '//srv/work/lab/yuruna.pool'.*Access is denied.*Could not release network drive 'X:'*"
            [regex]::Matches($result.error, [regex]::Escape("Could not release network drive 'X:'")).Count | Should -Be 1
            @($result.unreleased | ForEach-Object { "$($_.LocalPath)=$($_.NetworkPath)" }) | Should -Be @('X:=//srv/work/lab/yuruna.pool')
        }
        It 'still releases the previous share''s mapping when the share root stays mapped' {
            # The previous share is read on a second spare drive. A share root
            # that stays mapped must not keep that drive mapped too.
            Mock Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage { if ($Exclude -contains 'X:') { 'W:' } else { 'X:' } }
            Mock Confirm-YurunaLabStorageCopy -ModuleName Test.PoolStorage { $false }
            $previous = Get-TestPoolConfig -LocalPath 'q:'
            $previous.NetworkPath = '//old/share/yuruna.pool'
            [Yuruna.PoolStorageNetworkDrive]::CancelResults.Enqueue(2401)
            [Yuruna.PoolStorageNetworkDrive]::CancelResults.Enqueue(2401)
            $result = Initialize-PoolStorageTargetFolder -Config $script:LabTier -PreviousConfig $previous -SecurePassword $script:TypedPassword `
                -ProvisionLabFolder -Confirm:$false 3>$null 6>$null
            $result.ok | Should -BeFalse
            $result.created | Should -BeTrue
            $result.stage | Should -BeExactly 'unmount'
            [regex]::Matches($result.error, [regex]::Escape("Could not release network drive 'X:'")).Count | Should -Be 1
            [Yuruna.PoolStorageNetworkDrive]::Mappings | Should -Be @('X:=\\srv\work|False', 'W:=\\old\share\yuruna.pool|False')
            [Yuruna.PoolStorageNetworkDrive]::Cancellations | Should -Be @('X:|1|False', 'X:|1|False', 'W:|1|False')
            [Yuruna.PoolStorageNetworkDrive]::Visible.Keys | Should -Be @('X:')
            @($result.unreleased | ForEach-Object { "$($_.LocalPath)=$($_.NetworkPath)" }) | Should -Be @('X:=//srv/work')
        }
        It 'carries every temporary mapping it could not release' {
            Mock Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage { if ($Exclude -contains 'X:') { 'W:' } else { 'X:' } }
            Mock Confirm-YurunaLabStorageCopy -ModuleName Test.PoolStorage { $false }
            $previous = Get-TestPoolConfig -LocalPath 'q:'
            $previous.NetworkPath = '//old/share/yuruna.pool'
            [Yuruna.PoolStorageNetworkDrive]::CancelError = 2401
            $result = Initialize-PoolStorageTargetFolder -Config $script:LabTier -PreviousConfig $previous -SecurePassword $script:TypedPassword `
                -ProvisionLabFolder -Confirm:$false 3>$null 6>$null
            $result.ok | Should -BeFalse
            $result.stage | Should -BeExactly 'unmount'
            @($result.unreleased | ForEach-Object { "$($_.LocalPath)=$($_.NetworkPath)" }) | Should -Be @('X:=//srv/work', 'W:=//old/share/yuruna.pool')
            @([Yuruna.PoolStorageNetworkDrive]::Visible.Keys | Sort-Object) | Should -Be @('W:', 'X:')
        }
    }
}

Describe 'the mount messages name no storage tier' {
    BeforeAll {
        Import-Module (Join-Path $here 'Test.Catalog.psm1') -DisableNameChecking
    }
    # One function mounts the pool and the stash, so its messages fit both.
    It 'renders <Key> in <Locale> with every argument and without the pool tag' -ForEach @(
        foreach ($locale in 'en-US', 'pt-BR', 'zh-CN', 'he-IL') {
            @{ Locale = $locale; Key = 'runner.operator_db4097cfaa3c91f0'; Arguments = @{ networkPath = '//ystash-nas/work/lab/yuruna.stash'; localPath = 'z:' } }
            @{ Locale = $locale; Key = 'runner.operator_e72d4f99a676e7f8'; Arguments = @{ networkPath = '//ystash-nas/work/lab/yuruna.stash'; localPath = 'z:'; message = 'Access is denied.' } }
            @{ Locale = $locale; Key = 'runner.operator_26dda5a61641423a'; Arguments = @{ networkUser = 'yuruna-stash' } }
            @{ Locale = $locale; Key = 'runner.operator_9b9e7a8e3088e064'; Arguments = @{
                    networkPath = '//ystash-nas/work/lab/yuruna.stash'; localPath = 'z:'; networkUser = 'yuruna-stash'; error = 'Access is denied.' } }
        }
    ) {
        $text = Format-CatalogMessage -Key $Key -Arguments $Arguments -Locale $Locale
        $text | Should -Not -Match 'poolStorage'
        foreach ($value in $Arguments.Values) { $text.Contains([string]$value) | Should -BeTrue -Because "the $Locale text names '$value'" }
    }
}

Describe 'Initialize-PoolStorageTargetFolder on Linux and macOS' {
    BeforeEach {
        # The passwordless mount rule names the configured mount point, so the
        # share root is mounted there, briefly, and released.
        $script:ActualIsWindows = $IsWindows
        Set-Variable -Name IsWindows -Value $false -Scope Global -Force
        $script:UnixTargetPoint = Join-Path $TestDrive 'ypool-nas'
        Mock Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage { throw 'a spare point was requested' }
        Mock Connect-YurunaPoolStorage -ModuleName Test.PoolStorage { $true }
        Mock Dismount-PoolStoragePoint -ModuleName Test.PoolStorage { $true }
        Mock Invoke-PoolStorageBoundedScript -ModuleName Test.PoolStorage {
            @{ TimedOut = $false; Result = [pscustomobject]@{ Existed = $false; Present = $true }; Error = $null }
        }
    }
    AfterEach { Set-Variable -Name IsWindows -Value $script:ActualIsWindows -Scope Global -Force }
    It 'mounts the share root at the configured point without a probe file and releases it' {
        $config = [pscustomobject]@{ NetworkPath = '//srv/work/yuruna.pool'; NetworkUser = 'u'; LocalPath = $script:UnixTargetPoint }
        $result = Initialize-PoolStorageTargetFolder -Config $config -Confirm:$false
        $result.ok | Should -BeTrue -Because $result.error
        $result.created | Should -BeTrue
        Should -Invoke Connect-YurunaPoolStorage -ModuleName Test.PoolStorage -Times 1 -Exactly -ParameterFilter {
            $Config.NetworkPath -eq '//srv/work' -and $Config.LocalPath -eq $script:UnixTargetPoint -and $SkipWriteProbe -and -not $Temporary
        }
        Should -Invoke Dismount-PoolStoragePoint -ModuleName Test.PoolStorage -Times 1 -Exactly -ParameterFilter { $MountPoint -eq $script:UnixTargetPoint }
        Should -Invoke Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage -Times 0 -Exactly
    }
}

Describe 'Find-PoolStorageConflictingMount (same share, other point -> macOS "File exists")' {
    It 'flags a stale mount of the same share under a RETIRED host alias' {
        # The real ypsp->ypool-nas case: same share/sub, different (now-dead) host
        # alias, different mount point -> macOS rejects the new mount with EEXIST.
        $l = '//pooluser@ypsp/work/yuruna.pool on /Users/u/Shares/ypsp (smbfs, nodev, nosuid)'
        $c = @(Find-PoolStorageConflictingMount -MountLines @($l) -LocalPath '/Users/u/Shares/ypool-nas' -NetworkPath '//ypool-nas/work/yuruna.pool')
        Assert-Equal -Expected 1 -Actual $c.Count -Because 'one conflict'
        Assert-Equal -Expected '/Users/u/Shares/ypsp' -Actual $c[0].MountPoint -Because 'stale point'
        Assert-True (-not $c[0].HostMatches) 'host differs (ypsp != ypool-nas)'
    }
    It 'flags a same-host duplicate at a different point and reports HostMatches' {
        $l = '//pooluser@ypool-nas/work/yuruna.pool on /Users/u/Shares/dup (smbfs)'
        $c = @(Find-PoolStorageConflictingMount -MountLines @($l) -LocalPath '/Users/u/Shares/ypool-nas' -NetworkPath '//ypool-nas/work/yuruna.pool')
        Assert-Equal -Expected 1 -Actual $c.Count -Because 'one conflict'
        Assert-True $c[0].HostMatches 'same host'
    }
    It 'does NOT flag OUR own mount at LocalPath (not a blocker)' {
        $l = '//pooluser@ypool-nas/work/yuruna.pool on /Users/u/Shares/ypool-nas (smbfs)'
        $c = @(Find-PoolStorageConflictingMount -MountLines @($l) -LocalPath '/Users/u/Shares/ypool-nas' -NetworkPath '//ypool-nas/work/yuruna.pool')
        Assert-Equal -Expected 0 -Actual $c.Count -Because 'our own point is fine'
    }
    It 'does NOT flag a DIFFERENT share path (share-suffix collision)' {
        $l = '//pooluser@ypool-nas/work/yuruna.pool2 on /Users/u/Shares/other (smbfs)'
        $c = @(Find-PoolStorageConflictingMount -MountLines @($l) -LocalPath '/Users/u/Shares/ypool-nas' -NetworkPath '//ypool-nas/work/yuruna.pool')
        Assert-Equal -Expected 0 -Actual $c.Count -Because 'pool2 != pool'
    }
    It 'returns an empty set on empty or null mount output' {
        Assert-Equal -Expected 0 -Actual (@(Find-PoolStorageConflictingMount -MountLines @() -LocalPath '/x' -NetworkPath '//srv/work/sub')).Count -Because 'empty'
        Assert-Equal -Expected 0 -Actual (@(Find-PoolStorageConflictingMount -MountLines $null -LocalPath '/x' -NetworkPath '//srv/work/sub')).Count -Because 'null'
    }
}

Describe 'Get-YurunaPoolStorageConfig (feature on/off)' {
    It 'returns the object whenever the three paths are set -- the paths ARE the opt-in' {
        $cfg = [ordered]@{ networkStorage = [ordered]@{ poolStorageNetworkPath = '//srv/work'; poolStorageSmbAccount = 'u'; poolStorageMountPoint = '/mnt/ypool-nas' } }
        $r = Get-YurunaPoolStorageConfig -Config $cfg
        Assert-True ($null -ne $r) 'paths set -> archiving on'
        Assert-Equal -Expected $false -Actual $r.MoveLogs -Because 'absent moveLogsToPoolStorage -> copy mode'
        Assert-Equal -Expected '//srv/work' -Actual $r.NetworkPath -Because 'paths normalized'
    }
    It 'IGNORES a leftover pool.networkReplicate, whatever its value' {
        # The key is retired. Honoring a stale 'false' would leave a host silently
        # not archiving after an upgrade, with nothing in the config that still
        # means anything pointing at why.
        foreach ($legacy in @($true, $false)) {
            $cfg = [ordered]@{ pool = [ordered]@{ networkReplicate = $legacy }; networkStorage = [ordered]@{ poolStorageNetworkPath = '//srv/work'; poolStorageSmbAccount = 'u'; poolStorageMountPoint = '/mnt/ypool-nas' } }
            Assert-True ($null -ne (Get-YurunaPoolStorageConfig -Config $cfg)) "legacy networkReplicate=$legacy is ignored"
        }
    }
    It 'reads moveLogsToPoolStorage, tolerating the YAML string forms' {
        # [bool]'false' is $true in PowerShell, and this flag gates deleting the
        # only local copy of a cycle's results -- so a quoted 'false' must not
        # read as ON.
        $mk = {
            param($v)
            $ns = [ordered]@{ poolStorageNetworkPath = '//srv/work'; poolStorageSmbAccount = 'u'; poolStorageMountPoint = '/mnt/ypool-nas' }
            if ($null -ne $v) { $ns['moveLogsToPoolStorage'] = $v }
            return [ordered]@{ networkStorage = $ns }
        }
        foreach ($on in @($true, 'true', 'True', 'yes', 'on', '1')) {
            Assert-True (Get-YurunaPoolStorageConfig -Config (& $mk $on)).MoveLogs "'$on' -> move mode"
        }
        foreach ($off in @($false, 'false', 'False', 'no', 'off', '0', '', $null)) {
            Assert-Equal -Expected $false -Actual (Get-YurunaPoolStorageConfig -Config (& $mk $off)).MoveLogs -Because "'$off' -> copy mode"
        }
    }
    It 'returns null when a path is empty even with moveLogsToPoolStorage true' {
        $cfg = [ordered]@{ networkStorage = [ordered]@{ poolStorageNetworkPath = '//srv/work'; poolStorageSmbAccount = 'u'; poolStorageMountPoint = ''; moveLogsToPoolStorage = $true } }
        Assert-Null (Get-YurunaPoolStorageConfig -Config $cfg -WarningAction SilentlyContinue) 'incomplete -> still null'
    }
    It 'returns null when the networkStorage section is absent' {
        Assert-Null (Get-YurunaPoolStorageConfig -Config ([ordered]@{ hostService = [ordered]@{ port = 8080 } })) 'no section -> off'
    }
    It 'returns null when a required path is empty' {
        $cfg = [ordered]@{ networkStorage = [ordered]@{ poolStorageNetworkPath = '//srv/work'; poolStorageSmbAccount = 'u'; poolStorageMountPoint = '' } }
        Assert-Null (Get-YurunaPoolStorageConfig -Config $cfg) 'empty localPath -> off'
    }
    It 'returns the trimmed config object when fully set' {
        $cfg = [ordered]@{ networkStorage = [ordered]@{ poolStorageNetworkPath = ' //srv/work '; poolStorageSmbAccount = ' yurunanet '; poolStorageMountPoint = ' /mnt/ypool-nas '; moveLogsToPoolStorage = $true } }
        $r = Get-YurunaPoolStorageConfig -Config $cfg
        Assert-True ($null -ne $r) 'object returned'
        Assert-Equal -Expected '//srv/work' -Actual $r.NetworkPath -Because 'networkPath trimmed'
        Assert-Equal -Expected 'yurunanet'  -Actual $r.NetworkUser -Because 'networkUser trimmed'
        Assert-Equal -Expected '/mnt/ypool-nas'  -Actual $r.LocalPath   -Because 'localPath trimmed'
        Assert-True $r.MoveLogs 'moveLogsToPoolStorage true'
    }
    It 'expands a leading ~ in localPath to $HOME' {
        $cfg = [ordered]@{ networkStorage = [ordered]@{ poolStorageNetworkPath = '//srv/work'; poolStorageSmbAccount = 'u'; poolStorageMountPoint = '~/Shares/ypool-nas' } }
        $r = Get-YurunaPoolStorageConfig -Config $cfg
        Assert-Equal -Expected (Join-Path $HOME 'Shares/ypool-nas') -Actual $r.LocalPath -Because '~ -> $HOME'
    }
    It 'leaves a non-tilde path untouched (a bare ~ in the middle is not expanded)' {
        $cfg = [ordered]@{ networkStorage = [ordered]@{ poolStorageNetworkPath = '//srv/work'; poolStorageSmbAccount = 'u'; poolStorageMountPoint = '/mnt/a~b' } }
        $r = Get-YurunaPoolStorageConfig -Config $cfg
        Assert-Equal -Expected '/mnt/a~b' -Actual $r.LocalPath -Because 'mid-path ~ untouched'
    }
    It 'returns null (never hangs on a Mandatory-param prompt) with no -Config and no YURUNA_CONFIG_PATH' {
        # Regression: the no-Config fallback must resolve a concrete path before
        # calling Read-TestConfig, never invoke it by-name with $Path omitted.
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_CONFIG_PATH'
        try {
            $env:YURUNA_CONFIG_PATH = ''
            Assert-Null (Get-YurunaPoolStorageConfig) 'no path -> off, not a prompt'
        } finally {
            Restore-YurunaTestEnvironment -Saved $saved
        }
    }
    It 'ignores a legacy poolStorage node (clean break)' {
        $cfg = [ordered]@{ poolStorage = [ordered]@{ replicate = $true; networkPath = '//srv/work'; networkUser = 'u'; localPath = '/mnt/ypool-nas' } }
        Assert-Null (Get-YurunaPoolStorageConfig -Config $cfg) 'legacy poolStorage is not read'
    }
}

Describe 'Get-YurunaStashStorageConfig (isolated stash storage)' {
    It 'returns the stash record from networkStorage.stash* (independent of the pool)' {
        $cfg = [ordered]@{ networkStorage = [ordered]@{
            poolStorageNetworkPath = '//srv/work/pool'; poolStorageSmbAccount = 'u-pool'; poolStorageMountPoint = 'y:'
            stashStorageNetworkPath = ' //srv/work/stash '; stashStorageSmbAccount = ' u-stash '; stashStorageMountPoint = ' z: '
        } }
        $r = Get-YurunaStashStorageConfig -Config $cfg
        Assert-True ($null -ne $r) 'object returned'
        Assert-Equal -Expected '//srv/work/stash' -Actual $r.NetworkPath -Because 'stashStorageNetworkPath trimmed'
        Assert-Equal -Expected 'u-stash'           -Actual $r.NetworkUser -Because 'stashStorageSmbAccount trimmed'
        Assert-Equal -Expected 'z:'                -Actual $r.LocalPath   -Because 'stashStorageMountPoint trimmed'
        Assert-Equal -Expected $false              -Actual $r.MoveLogs    -Because 'the stash tier has no archiving mode'
    }
    It 'returns null when any stash field is unset' {
        $cfg = [ordered]@{ networkStorage = [ordered]@{ stashStorageNetworkPath = '//srv/work/stash'; stashStorageSmbAccount = 'u-stash'; stashStorageMountPoint = '' } }
        Assert-Null (Get-YurunaStashStorageConfig -Config $cfg) 'incomplete -> null'
    }
    It 'returns null when networkStorage is absent' {
        Assert-Null (Get-YurunaStashStorageConfig -Config ([ordered]@{ hostService = [ordered]@{ port = 8080 } })) 'no section -> null'
    }
    It 'expands a leading ~ in stashStorageMountPoint to $HOME' {
        $cfg = [ordered]@{ networkStorage = [ordered]@{ stashStorageNetworkPath = '//srv/work/stash'; stashStorageSmbAccount = 'u'; stashStorageMountPoint = '~/Shares/stash' } }
        $r = Get-YurunaStashStorageConfig -Config $cfg
        Assert-Equal -Expected (Join-Path $HOME 'Shares/stash') -Actual $r.LocalPath -Because '~ -> $HOME'
    }
}

Describe 'Test-PoolStorageLabFolderLocation (explicit configuration store inside the LabFolder)' {
    BeforeAll {
        $script:LinuxLab = [ordered]@{ networkStorage = [ordered]@{
            labFolder = 'lab7'
            poolStorageNetworkPath = '//ypool-nas/work/lab7/yuruna.pool'; poolStorageSmbAccount = 'u'; poolStorageMountPoint = '/mnt/ypool-nas'
            stashStorageNetworkPath = '//ystash-nas/work/lab7/yuruna.stash'; stashStorageSmbAccount = 'u'; stashStorageMountPoint = '/mnt/ystash-nas'
        } }
        $script:WindowsLab = [ordered]@{ networkStorage = [ordered]@{
            labFolder = 'lab7'
            poolStorageNetworkPath = '\\ypool-nas\work\lab7\yuruna.pool'; poolStorageSmbAccount = 'u'; poolStorageMountPoint = 'y:'
            stashStorageNetworkPath = '\\ystash-nas\work\lab7\yuruna.stash'; stashStorageSmbAccount = 'u'; stashStorageMountPoint = 'z:'
        } }
        $script:LocalLab = [ordered]@{ networkStorage = [ordered]@{
            labFolder = 'lab7'; labStorageRoot = '/srv/yuruna'
            poolStorageNetworkPath = '//192.0.2.5/yuruna.pool'; poolStorageSmbAccount = 'u'; poolStorageMountPoint = '/mnt/192.0.2.5'
        } }
        $script:LocalWindowsLab = [ordered]@{ networkStorage = [ordered]@{
            labFolder = 'lab7'; labStorageRoot = 'D:\Yuruna\'
            poolStorageNetworkPath = '//192.0.2.5/yuruna.pool'; poolStorageSmbAccount = 'u'; poolStorageMountPoint = 'y:'
        } }
        $script:LocalLabNoRoot = [ordered]@{ networkStorage = [ordered]@{
            labFolder = 'lab7'
            poolStorageNetworkPath = '//192.0.2.5/yuruna.pool'; poolStorageSmbAccount = 'u'; poolStorageMountPoint = '/mnt/192.0.2.5'
        } }
        $script:NoLabFolder = [ordered]@{ networkStorage = [ordered]@{
            poolStorageNetworkPath = '//ypool-nas/work/yuruna.pool'; poolStorageSmbAccount = 'u'; poolStorageMountPoint = '/mnt/ypool-nas'
        } }
    }

    It 'accepts the caching proxy route <Location> under any host, with or without a config' -ForEach @(
        @{ Location = 'http://192.0.2.10/pool-configuration.git' }
        @{ Location = 'https://cache.example:8443/pool-configuration.git' }
        @{ Location = 'http://192.0.2.10/pool-intent.git' }
        @{ Location = 'http://[fd00::5]/pool-configuration.git' }
    ) {
        Test-PoolStorageLabFolderLocation -Location $Location -Config $script:LinuxLab | Should -BeTrue
        Test-PoolStorageLabFolderLocation -Location $Location -Config $null | Should -BeTrue
    }

    It 'accepts <Location> as inside the LabFolder storage' -ForEach @(
        @{ Location = '\\YPOOL-NAS\Work\Lab7\yuruna.pool\pool-configuration.git' }
        @{ Location = 'file://ypool-nas/work/lab7/yuruna.pool/pool-configuration.git' }
        @{ Location = 'file:////ypool-nas/work/lab7/yuruna.pool/pool-configuration.git' }
        @{ Location = '//ypool-nas/work/lab7/custom/pool-configuration.git' }
        @{ Location = '/mnt/ypool-nas/pool-configuration.git' }
        @{ Location = '/mnt/ypool-nas/pool-configuration.git/' }
        @{ Location = 'file:///mnt/ypool-nas/pool-configuration.git' }
        @{ Location = 'file://localhost/mnt/ypool-nas/a.git' }
        @{ Location = '/mnt/ystash-nas/x.git' }
        @{ Location = '//ystash-nas/work/lab7/yuruna.stash/x.git' }
        @{ Location = '/mnt/yuruna-pool/pool-configuration.git' }
    ) {
        Test-PoolStorageLabFolderLocation -Location $Location -Config $script:LinuxLab -PosixComparison Ordinal | Should -BeTrue
    }

    It 'reports <Location> as outside the LabFolder storage' -ForEach @(
        @{ Location = '//ypool-nas/work/pool-configuration.git' }
        @{ Location = '//ypool-nas/work/lab6/yuruna.pool/x.git' }
        @{ Location = '//ypool-nas/work/yuruna.pool/x.git' }
        @{ Location = '//ypool-nas/work/lab70/x.git' }
        @{ Location = 'file:///old-pool-config' }
        @{ Location = '/var/lib/yuruna/pool-configuration.git' }
        @{ Location = '/mnt/ypool-nas-old/x.git' }
        @{ Location = '/mnt/ypool-nas/../elsewhere/x.git' }
        @{ Location = 'file:///mnt/ypool-nas/%2E%2E/x' }
        @{ Location = 'pool-configuration.git' }
        @{ Location = 'https://github.com/org/pool-configuration.git' }
        @{ Location = 'http://192.0.2.10/git/pool-configuration.git' }
        @{ Location = 'ssh://git@example/pool-configuration.git' }
        @{ Location = 'git@example:pool-configuration.git' }
        @{ Location = 'smb://ypool-nas/work/lab7/yuruna.pool/x.git' }
        @{ Location = '/mnt/yuruna-pool-old/x.git' }
    ) {
        Test-PoolStorageLabFolderLocation -Location $Location -Config $script:LinuxLab -PosixComparison Ordinal | Should -BeFalse
    }

    It 'reports a local path as outside when there is no config to compare with' {
        Test-PoolStorageLabFolderLocation -Location '/mnt/ypool-nas/a.git' -Config $null | Should -BeFalse
    }

    It 'compares Windows drive and UNC paths without case' {
        foreach ($inside in 'Y:\pool-configuration.git', 'y:/pool-configuration.git', 'file:///Y:/pool-configuration.git', 'z:\a.git', '\\ypool-nas\work\lab7\yuruna.pool\a.git') {
            Test-PoolStorageLabFolderLocation -Location $inside -Config $script:WindowsLab | Should -BeTrue -Because "$inside is inside"
        }
        foreach ($outside in 'x:\pool-configuration.git', 'y:pool-configuration.git', '/mnt/ypool-nas/a.git') {
            Test-PoolStorageLabFolderLocation -Location $outside -Config $script:WindowsLab | Should -BeFalse -Because "$outside is outside"
        }
    }

    It 'accepts the local lab storage backing directory of this LabFolder only' {
        Test-PoolStorageLabFolderLocation -Location '/srv/yuruna/lab7/yuruna.pool/pool-configuration.git' -Config $script:LocalLab -PosixComparison Ordinal | Should -BeTrue
        Test-PoolStorageLabFolderLocation -Location '/srv/yuruna/lab6/yuruna.pool/pool-configuration.git' -Config $script:LocalLab -PosixComparison Ordinal | Should -BeFalse
        Test-PoolStorageLabFolderLocation -Location '/srv/yuruna/pool-configuration.git' -Config $script:LocalLab -PosixComparison Ordinal | Should -BeFalse
        Test-PoolStorageLabFolderLocation -Location 'd:\yuruna\LAB7\yuruna.pool\pool-configuration.git' -Config $script:LocalWindowsLab | Should -BeTrue
        Test-PoolStorageLabFolderLocation -Location 'file:///D:/Yuruna/lab7/yuruna.pool/pool-configuration.git' -Config $script:LocalWindowsLab | Should -BeTrue
        Test-PoolStorageLabFolderLocation -Location '/srv/yuruna/lab7/yuruna.pool/pool-configuration.git' -Config $script:LocalLabNoRoot -PosixComparison Ordinal | Should -BeFalse
    }

    It 'compares host POSIX paths by the requested case rule and the guest mount always by case' {
        Test-PoolStorageLabFolderLocation -Location '/MNT/YPOOL-NAS/pool-configuration.git' -Config $script:LinuxLab -PosixComparison Ordinal | Should -BeFalse
        Test-PoolStorageLabFolderLocation -Location '/MNT/YPOOL-NAS/pool-configuration.git' -Config $script:LinuxLab -PosixComparison OrdinalIgnoreCase | Should -BeTrue
        Test-PoolStorageLabFolderLocation -Location '/MNT/YURUNA-POOL/x.git' -Config $script:LinuxLab -PosixComparison OrdinalIgnoreCase | Should -BeFalse
    }

    It 'folds the macOS /private prefix and expands a leading ~' {
        $privateLab = [ordered]@{ networkStorage = [ordered]@{ poolStorageNetworkPath = '//ypool-nas/work/yuruna.pool'; poolStorageSmbAccount = 'u'; poolStorageMountPoint = '/var/root/Shares/ypool-nas' } }
        Test-PoolStorageLabFolderLocation -Location '/private/var/root/Shares/ypool-nas/a.git' -Config $privateLab -PosixComparison Ordinal | Should -BeTrue
        $homeLab = [ordered]@{ networkStorage = [ordered]@{ poolStorageNetworkPath = '//ypool-nas/work/yuruna.pool'; poolStorageSmbAccount = 'u'; poolStorageMountPoint = '~/Shares/ypool-nas' } }
        Test-PoolStorageLabFolderLocation -Location '~/Shares/ypool-nas/pool-configuration.git' -Config $homeLab -PosixComparison Ordinal | Should -BeTrue
    }

    It 'compares against the configured share when there is no LabFolder' {
        Test-PoolStorageLabFolderLocation -Location '//ypool-nas/work/yuruna.pool/pool-configuration.git' -Config $script:NoLabFolder | Should -BeTrue
        Test-PoolStorageLabFolderLocation -Location '//ypool-nas/work/other/x.git' -Config $script:NoLabFolder | Should -BeFalse
    }

    It 'never reads test.config.yml itself' {
        Mock Resolve-YurunaConfigDoc -ModuleName Test.PoolStorage { throw 'the helper read the configuration' }
        Test-PoolStorageLabFolderLocation -Location '/mnt/ypool-nas/a.git' -Config $null | Should -BeFalse
        Should -Invoke Resolve-YurunaConfigDoc -ModuleName Test.PoolStorage -Times 0 -Exactly
    }
}

Describe 'Get-PoolStorageServerName (server extraction)' {
    It 'extracts the host from a Windows UNC path' {
        Assert-Equal -Expected 'srv' -Actual (Get-PoolStorageServerName -NetworkPath '\\srv\work') -Because 'win UNC'
        Assert-Equal -Expected 'srv' -Actual (Get-PoolStorageServerName -NetworkPath '\\srv\work\sub') -Because 'win UNC multi'
    }
    It 'extracts the host from a unix //share path' {
        Assert-Equal -Expected 'srv' -Actual (Get-PoolStorageServerName -NetworkPath '//srv/work') -Because 'unix'
        Assert-Equal -Expected '192.168.1.5' -Actual (Get-PoolStorageServerName -NetworkPath '//192.168.1.5/work') -Because 'ip'
    }
    It 'strips a user@ prefix (macOS smbfs form)' {
        Assert-Equal -Expected 'srv' -Actual (Get-PoolStorageServerName -NetworkPath '//yurunanet@srv/work') -Because 'user@host'
    }
    It 'returns empty for a path with no server' {
        Assert-Equal -Expected '' -Actual (Get-PoolStorageServerName -NetworkPath '//') -Because 'no host'
    }
}

Describe 'Test-PoolStorageHostResolvable (dead-alias guard)' {
    It 'returns false for an empty, whitespace, or null server name' {
        Assert-True (-not (Test-PoolStorageHostResolvable -ServerName '')) 'empty -> false'
        Assert-True (-not (Test-PoolStorageHostResolvable -ServerName '   ')) 'whitespace -> false'
        Assert-True (-not (Test-PoolStorageHostResolvable -ServerName $null)) 'null -> false'
    }
    It 'returns false for a name that cannot resolve (no DNS/hosts/NetBIOS entry)' {
        # A syntactically valid but deliberately non-existent name: GetHostAddresses
        # throws "No such host is known.", which the guard maps to $false. (The
        # positive case -- a name that DOES resolve -- is environment-dependent and
        # covered by the live mount integration path.)
        Assert-True (-not (Test-PoolStorageHostResolvable -ServerName 'no-such-host-yuruna-3f9c1a2b')) 'unresolvable -> false'
    }
}

Describe 'Test-PoolStorageServerIsLocal (is this storage served by this machine?)' {
    It 'returns false for an empty, whitespace, or null share path' {
        Assert-True (-not (Test-PoolStorageServerIsLocal -NetworkPath '')) 'empty -> false'
        Assert-True (-not (Test-PoolStorageServerIsLocal -NetworkPath '   ')) 'whitespace -> false'
        Assert-True (-not (Test-PoolStorageServerIsLocal -NetworkPath $null)) 'null -> false'
    }
    It 'returns false for a name that cannot resolve (an unreachable NAS is not local storage)' {
        Assert-True (-not (Test-PoolStorageServerIsLocal -NetworkPath '//no-such-host-yuruna-3f9c1a2b/work/yuruna.pool')) 'unresolvable -> false'
    }
    It 'recognizes a loopback-resolving alias, including the macOS user@ form' {
        # 'localhost' is the one name every platform resolves to loopback and to
        # nothing else, so it stands in for the host alias New-LocalLabStorage
        # writes. A real ypool-nas is environment-dependent and belongs to the
        # live mount integration path.
        Assert-True (Test-PoolStorageServerIsLocal -NetworkPath '//localhost/yuruna.pool') 'unix form'
        Assert-True (Test-PoolStorageServerIsLocal -NetworkPath '//yuruna-pool@localhost/yuruna.pool') 'user@ stripped'
        Assert-True (Test-PoolStorageServerIsLocal -NetworkPath '\\localhost\yuruna.pool') 'windows UNC form'
    }
}

Describe 'Get-PoolStorageLinuxSudoHint (Linux sudo precondition hint)' {
    It 'returns the sudoers rule + install commands for the given user/paths' {
        $tier = [pscustomobject]@{ NetworkPath = '//nas/pool'; LocalPath = '/mnt/pool' }
        $h = @(Get-PoolStorageLinuxSudoHint -User 'test' -MkdirPath '/usr/bin/mkdir' -MountPath '/usr/bin/mount' -UmountPath '/usr/bin/umount' -Tier @($tier))
        Assert-True ($h.Count -ge 2) 'at least the two command lines'
        $joined = $h -join "`n"
        Assert-True ($joined -match 'test ALL=\(root\) NOPASSWD: /usr/bin/mkdir -p /mnt/pool, /usr/bin/mount -t cifs //nas/pool /mnt/pool') 'rule line present'
        Assert-True ($joined -match '/etc/sudoers\.d/yuruna-poolstorage') 'drop-in path present'
        Assert-True ($joined -match [regex]::Escape("printf '%s\n' '")) 'the rule is written with printf, which leaves its backslashes alone'
        Assert-True ($joined -match 'sudo tee') 'install command present'
    }
    It 'returns an empty array for a blank user (nothing actionable)' {
        Assert-Equal -Expected 0 -Actual (@(Get-PoolStorageLinuxSudoHint -User '').Count) -Because 'blank user -> empty'
    }
}

Describe 'Get-PoolStorageSudoSpec (shared rule/file spec)' {
    BeforeAll {
        $script:SudoTier = @(
            [pscustomobject]@{ NetworkPath = '\\192.168.1.10\pool'; LocalPath = '/mnt/yuruna.pool' }
            [pscustomobject]@{ NetworkPath = '//nas/stash'; LocalPath = '/mnt/yuruna.stash' }
        )
        $script:SudoArgs = @{ User = 'ytest'; MkdirPath = '/usr/bin/mkdir'; MountPath = '/usr/bin/mount'; UmountPath = '/usr/bin/umount'
            TruePath = '/usr/bin/true'; Uid = '1000'; Gid = '1001'; RuntimeDirectory = '/home/ytest/yuruna/data/runtime' }
    }

    It 'grants the exact mkdir, mount and umount lines of each tier and no bare binary' {
        $spec = Get-PoolStorageSudoSpec @script:SudoArgs -Tier $script:SudoTier
        $grants = @(($spec.Rule -replace '^ytest ALL=\(root\) NOPASSWD: ', '') -split '(?<!\\), ')
        $grants | Should -Contain '/usr/bin/mkdir -p /mnt/yuruna.pool'
        $grants | Should -Contain '/usr/bin/umount /mnt/yuruna.stash'
        $credentialFile = Join-Path $script:SudoArgs.RuntimeDirectory 'poolstorage.*.cifs.cred'
        $credentialFile = $credentialFile -replace '([\\,:=])', '\$1'
        @($grants | Where-Object { $_ -like "/usr/bin/mount -t cifs //192.168.1.10/pool /mnt/yuruna.pool -o credentials\=$credentialFile\,vers\=3.0\,uid\=1000\,gid\=1001\,iocharset\=utf8\,nofail" }) | Should -HaveCount 1
        foreach ($bare in @('/usr/bin/mkdir', '/usr/bin/mount', '/usr/bin/umount')) {
            $grants | Should -Not -Contain $bare -Because 'a bare binary grant lets the account mount anything anywhere'
        }
        $grants | Should -Contain '/usr/bin/mount --version'
        $spec.File | Should -Be '/etc/sudoers.d/yuruna-poolstorage'
    }

    It 'grants word for word the mount command line the mount path runs' {
        $spec = Get-PoolStorageSudoSpec @script:SudoArgs -Tier $script:SudoTier
        $command = Get-PoolStorageMountCommand -Config $script:SudoTier[0] -Uid '1000' -Gid '1001' -RuntimeDirectory '/home/ytest/yuruna/data/runtime'
        $line = '/usr/bin/mount ' + (($command.Argument | ForEach-Object { $_ -replace '([\\,:=])', '\$1' }) -join ' ')
        $spec.Rule.Contains($line) | Should -BeTrue
        $command.Argument[2] | Should -Be '//192.168.1.10/pool'
        $command.CredentialFile | Should -BeExactly (Get-PoolStorageMountCommand -Config $script:SudoTier[0] -Uid 1 -Gid 1 -RuntimeDirectory '/home/ytest/yuruna/data/runtime').CredentialFile -Because 'the file depends on the mount point alone'
    }

    It 'grants the default mount command line from a shell whose effective group is not the primary group' {
        # sg libvirt: the effective group (135) differs from the account's primary group (1001).
        $script:PrimaryGroup = '1001'
        Mock id -ModuleName Test.PoolStorage {
            switch ($args -join ' ') {
                '-un' { 'ytest' }
                '-u' { '1000' }
                '-u ytest' { '1000' }
                '-g' { '135' }
                '-g ytest' { $script:PrimaryGroup }
                default { throw "Unexpected fixture id arguments: $($args -join ' ')" }
            }
        }
        $defaults = @{} + $script:SudoArgs
        $defaults.Remove('Uid'); $defaults.Remove('Gid')
        $spec = Get-PoolStorageSudoSpec @defaults -Tier $script:SudoTier
        $command = Get-PoolStorageMountCommand -Config $script:SudoTier[0] -RuntimeDirectory $script:SudoArgs.RuntimeDirectory
        $command.Argument[-1] | Should -Match '(^|,)gid=1001(,|$)'
        $line = '/usr/bin/mount ' + (($command.Argument | ForEach-Object { $_ -replace '([\\,:=])', '\$1' }) -join ' ')
        $spec.Rule.Contains($line) | Should -BeTrue -Because 'sudo -n matches the rule word for word'
    }

    It 'uses the effective group when the account name does not resolve' {
        Mock id -ModuleName Test.PoolStorage {
            switch ($args -join ' ') {
                '-un' { '' }
                '-u' { '1000' }
                '-g' { '1001' }
                default { '' }
            }
        }
        $command = Get-PoolStorageMountCommand -Config $script:SudoTier[0] -RuntimeDirectory $script:SudoArgs.RuntimeDirectory
        $command.Argument[-1] | Should -Match '(^|,)gid=1001(,|$)'
    }

    It 'proves the rule with a marker that changes with the configuration' {
        $a = Get-PoolStorageSudoSpec @script:SudoArgs -Tier $script:SudoTier
        $b = Get-PoolStorageSudoSpec @script:SudoArgs -Tier $script:SudoTier
        $moved = @([pscustomobject]@{ NetworkPath = '//nas/pool'; LocalPath = '/srv/pool' })
        $c = Get-PoolStorageSudoSpec @script:SudoArgs -Tier $moved
        ($a.Marker -join ' ') | Should -Be ($b.Marker -join ' ')
        ($a.Marker -join ' ') | Should -Not -Be ($c.Marker -join ' ')
        $a.Rule | Should -Match ([regex]::Escape(($a.Marker -join ' ')) + '$')
        @($a.Probe | ForEach-Object { $_ -join ' ' }) | Should -Be @('/usr/bin/mkdir --version', '/usr/bin/mount --version', '/usr/bin/umount --version', ($a.Marker -join ' '))
    }

    It 'grants both configured tiers when the tiers are read from the configuration' {
        Mock Get-YurunaPoolStorageConfig -ModuleName Test.PoolStorage { $script:SudoTier[0] }
        Mock Get-YurunaStashStorageConfig -ModuleName Test.PoolStorage { $script:SudoTier[1] }
        $read = Get-PoolStorageSudoSpec @script:SudoArgs
        $read.Rule | Should -BeExactly (Get-PoolStorageSudoSpec @script:SudoArgs -Tier $script:SudoTier).Rule
        $read.Rule | Should -Match ([regex]::Escape('/usr/bin/umount /mnt/yuruna.stash'))
    }

    It 'refuses a path sudoers cannot match exactly' {
        $spaced = @([pscustomobject]@{ NetworkPath = '//nas/pool'; LocalPath = '/mnt/my pool' })
        { Get-PoolStorageSudoSpec @script:SudoArgs -Tier $spaced } | Should -Throw -ExpectedMessage "*'/mnt/my pool' cannot be written into the sudoers rule exactly*"
    }

    It 'is the single source of truth behind the operator hint (rule text matches)' {
        $spec = Get-PoolStorageSudoSpec -User 'ytest' -Tier $script:SudoTier
        $hint = (Get-PoolStorageLinuxSudoHint -User 'ytest' -Tier $script:SudoTier) -join "`n"
        Assert-True ($hint -match [regex]::Escape($spec.Rule)) 'the hint quotes the spec rule verbatim'
        Assert-True ($hint -match [regex]::Escape($spec.File)) 'the hint quotes the spec drop-in path'
    }

    It 'yields an empty rule for a blank user' {
        $spec = Get-PoolStorageSudoSpec -User ''
        Assert-Equal -Expected '' -Actual $spec.Rule
        Assert-Equal -Expected 0 -Actual (@($spec.Probe).Count)
    }
}

Describe 'Set-PoolStorageSudoers (interactive drop-in installer)' {
    It 'is a no-op on non-Linux platforms (macOS/Windows mounts need no sudo)' -Tag 'Host:macos,windows' {
        # This guard is specifically about the non-Linux path; on Linux the
        # behavior is environment-dependent (probe + ShouldProcess) and is
        # covered by the -WhatIf test below.
        if ($IsLinux) { Set-ItResult -Skipped -Because 'requires the non-Linux unsupported branch'; return }
        $r = Set-PoolStorageSudoers
        Assert-Equal -Expected 'unsupported' -Actual $r.Action -Because 'only Linux needs the sudo mount drop-in'
    }
    It 'never prompts and never writes under -WhatIf' {
        # -WhatIf must not reach the sudo tee write. On Linux ShouldProcess returns
        # the whatif verdict; on other platforms it short-circuits as unsupported.
        # Either way the Action is never "installed" and nothing is written.
        $r = Set-PoolStorageSudoers -WhatIf
        Assert-True ($r.Action -in @('whatif', 'unsupported', 'present')) "WhatIf must not install (got '$($r.Action)')"
    }
}

Describe 'pool storage requires durable sudo authorization' -Skip:(-not $IsLinux) {
    It 'rejects list-only permission even when cached credentials would work' {
        Mock Invoke-PoolStorageProcess -ModuleName Test.PoolStorage {
            param($ArgumentList)
            if ($ArgumentList -contains '-l' -or $ArgumentList -notcontains '-k') { return 0 }
            return 1
        }
        Test-PoolStorageSudoReady -Commands @('/fixture/mount') | Should -BeFalse
    }
    It 'executes harmless uncached probes for every mount command' {
        Mock Invoke-PoolStorageProcess -ModuleName Test.PoolStorage { 0 }
        Test-PoolStorageSudoReady -Commands @('/fixture/mkdir', '/fixture/mount', '/fixture/umount') | Should -BeTrue
        Should -Invoke Invoke-PoolStorageProcess -ModuleName Test.PoolStorage -Times 3 -Exactly -ParameterFilter {
            $FilePath -eq 'sudo' -and $ArgumentList[0] -eq '-n' -and $ArgumentList[1] -eq '-k' -and
            $ArgumentList[-1] -eq '--version' -and $TimeoutSeconds -eq 15
        }
    }
    It 'runs whole probe lines, the drop-in marker included, without the timestamp' {
        Mock Invoke-PoolStorageProcess -ModuleName Test.PoolStorage { 0 }
        Test-PoolStorageSudoReady -Probe (@(, @('/usr/bin/mount', '--version')) + @(, @('/usr/bin/true', 'yuruna-poolstorage-0123456789abcdef'))) | Should -BeTrue
        Should -Invoke Invoke-PoolStorageProcess -ModuleName Test.PoolStorage -Times 1 -Exactly -ParameterFilter {
            ($ArgumentList -join ' ') -eq '-n -k /usr/bin/true yuruna-poolstorage-0123456789abcdef'
        }
    }
    It 'stops as soon as one required command lacks passwordless permission' {
        Mock Invoke-PoolStorageProcess -ModuleName Test.PoolStorage {
            param($ArgumentList)
            if ($ArgumentList -contains '/fixture/mount') { return 1 }
            return 0
        }
        Test-PoolStorageSudoReady -Commands @('/fixture/mkdir', '/fixture/mount', '/fixture/umount') | Should -BeFalse
        Should -Invoke Invoke-PoolStorageProcess -ModuleName Test.PoolStorage -Times 2 -Exactly
    }
}

Describe 'noninteractive pool sudo repair uses existing authorization' -Skip:(-not $IsLinux) {
    BeforeEach {
        $script:PoolSudoInstalled = $false
        $script:PoolSudoCold = $false
        $script:PoolSudoIneffective = $false
        $script:PoolSudoValidationExit = 0
        $script:PoolSudoInstallExit = 0
        $script:PoolSudoRuleSource = ''
        $script:PoolSudoRuleText = ''
        Mock Get-PoolStorageSudoCommandPath -ModuleName Test.PoolStorage {
            @{ Mkdir = '/fixture/mkdir'; Mount = '/fixture/mount'; Umount = '/fixture/umount'; True = '/fixture/true' }
        }
        Mock Get-PoolStorageMountTier -ModuleName Test.PoolStorage { , @([pscustomobject]@{ NetworkPath = '//nas/pool'; LocalPath = '/mnt/pool' }) }
        Mock Get-PoolStorageMountCommand -ModuleName Test.PoolStorage {
            @{ Remote = '//nas/pool'; LocalPath = '/mnt/pool'; CredentialFile = '/run/c.cred'; Argument = @('-t', 'cifs', '//nas/pool', '/mnt/pool', '-o', 'credentials=/run/c.cred,vers=3.0') }
        }
        # Only the native boundary is replaced: readiness, the installer and
        # its final permission proof all execute their production behavior.
        Mock Invoke-PoolStorageProcessResult -ModuleName Test.PoolStorage {
            param($FilePath, $ArgumentList)
            if ($FilePath -ne 'sudo') { throw "Unexpected fixture command: $FilePath" }
            if ($ArgumentList -contains '-l') { return @{ ExitCode = 1; StdErr = ''; StdOut = '' } }
            if ($ArgumentList -contains '-k') {
                return @{ ExitCode = $(if ($script:PoolSudoInstalled -and -not $script:PoolSudoIneffective) { 0 } else { 1 }); StdErr = ''; StdOut = '' }
            }
            if ($ArgumentList -contains '-v') {
                return @{ ExitCode = $(if ($script:PoolSudoCold) { 1 } else { 0 }); StdErr = 'sudo: a password is required'; StdOut = '' }
            }
            if ($ArgumentList -contains 'install') {
                $script:PoolSudoRuleSource = $ArgumentList[-2]
                $script:PoolSudoRuleText = [IO.File]::ReadAllText($script:PoolSudoRuleSource)
                $script:PoolSudoInstalled = $script:PoolSudoInstallExit -eq 0
                return @{ ExitCode = $script:PoolSudoInstallExit; StdErr = ''; StdOut = '' }
            }
            if ($ArgumentList -contains 'visudo') {
                return @{ ExitCode = $script:PoolSudoValidationExit; StdErr = 'fixture validation detail'; StdOut = '' }
            }
            if ($ArgumentList -contains 'rm') {
                $script:PoolSudoInstalled = $false
                return @{ ExitCode = 0; StdErr = ''; StdOut = '' }
            }
            throw "Unexpected fixture sudo arguments: $($ArgumentList -join ' ')"
        }
    }
    It 'installs and proves durable permissions without another password prompt' {
        $r = Set-PoolStorageSudoers -User fixture -NonInteractive -Confirm:$false
        $r.Action | Should -Be 'installed'
        $script:PoolSudoRuleText | Should -Match ('^fixture ALL=\(root\) NOPASSWD: /fixture/mkdir -p /mnt/pool, /fixture/mount -t cifs //nas/pool /mnt/pool -o credentials\\=/run/c\.cred\\,vers\\=3\.0, /fixture/umount /mnt/pool, ' +
            '/fixture/mkdir --version, /fixture/mount --version, /fixture/umount --version, /fixture/true yuruna-poolstorage-[0-9a-f]{16}\n$')
        Test-Path -LiteralPath $script:PoolSudoRuleSource | Should -BeFalse
        Should -Invoke Invoke-PoolStorageProcessResult -ModuleName Test.PoolStorage -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq '-n' -and $ArgumentList[1] -eq 'install' -and
            $ArgumentList[2] -eq '-m' -and $ArgumentList[3] -eq '0440' -and $ArgumentList[-1] -eq '/etc/sudoers.d/yuruna-poolstorage'
        }
        Should -Invoke Invoke-PoolStorageProcessResult -ModuleName Test.PoolStorage -Times 0 -Exactly -ParameterFilter { $ArgumentList[0] -ne '-n' }
        Should -Invoke Invoke-PoolStorageProcessResult -ModuleName Test.PoolStorage -Times 5 -Exactly -ParameterFilter { $ArgumentList -contains '-k' }
    }
    It 'reports the manual remedy when the credential cache is cold' {
        $script:PoolSudoCold = $true
        $r = Set-PoolStorageSudoers -User fixture -NonInteractive -Confirm:$false
        $r.Action | Should -Be 'skipped'
        $r.Message | Should -Match 'sudoers.d/yuruna-poolstorage'
        Should -Invoke Invoke-PoolStorageProcessResult -ModuleName Test.PoolStorage -Times 0 -Exactly -ParameterFilter {
            $ArgumentList -contains 'install' -or $ArgumentList -contains 'visudo' -or $ArgumentList -contains 'rm'
        }
    }
    It 'does not write a drop-in for a preview with an authorized cache' {
        $r = Set-PoolStorageSudoers -User fixture -NonInteractive -WhatIf
        $r.Action | Should -Be 'whatif'
        Should -Invoke Invoke-PoolStorageProcessResult -ModuleName Test.PoolStorage -Times 0 -Exactly -ParameterFilter {
            $ArgumentList -contains 'install' -or $ArgumentList -contains 'visudo' -or $ArgumentList -contains 'rm'
        }
    }
    It 'does not mistake a validated but overridden drop-in for working permission' {
        $script:PoolSudoIneffective = $true
        $r = Set-PoolStorageSudoers -User fixture -NonInteractive -Confirm:$false
        $r.Action | Should -Be 'failed'
        $r.Message | Should -Match 'NOPASSWD|passwordless'
        Test-Path -LiteralPath $script:PoolSudoRuleSource | Should -BeFalse
    }
    It 'removes a drop-in that fails validation without prompting' {
        $script:PoolSudoValidationExit = 2
        $r = Set-PoolStorageSudoers -User fixture -NonInteractive -Confirm:$false
        $r.Action | Should -Be 'failed'
        Should -Invoke Invoke-PoolStorageProcessResult -ModuleName Test.PoolStorage -Times 1 -Exactly -ParameterFilter {
            ($ArgumentList -join ' ') -eq '-n rm -f /etc/sudoers.d/yuruna-poolstorage'
        }
        Test-Path -LiteralPath $script:PoolSudoRuleSource | Should -BeFalse
    }
    It 'reports a write failure and removes its temporary rule source' {
        $script:PoolSudoInstallExit = 1
        $r = Set-PoolStorageSudoers -User fixture -NonInteractive -Confirm:$false
        $r.Action | Should -Be 'failed'
        Test-Path -LiteralPath $script:PoolSudoRuleSource | Should -BeFalse
        Should -Invoke Invoke-PoolStorageProcessResult -ModuleName Test.PoolStorage -Times 0 -Exactly -ParameterFilter { $ArgumentList -contains 'visudo' }
    }
    It 'leaves existing durable permissions unchanged' {
        $script:PoolSudoInstalled = $true
        $r = Set-PoolStorageSudoers -User fixture -NonInteractive -Confirm:$false
        $r.Action | Should -Be 'present'
        Should -Invoke Invoke-PoolStorageProcessResult -ModuleName Test.PoolStorage -Times 0 -Exactly -ParameterFilter { $ArgumentList -notcontains '-k' }
    }
    It 'writes the rule for the tiers a caller supplies instead of reading the configuration' {
        $supplied = @(
            [pscustomobject]@{ NetworkPath = '//nas/lab/yuruna.pool'; LocalPath = '/mnt/supplied-pool' }
            [pscustomobject]@{ NetworkPath = '//nas/lab/yuruna.stash'; LocalPath = '/mnt/supplied-stash' })
        $r = Set-PoolStorageSudoers -User fixture -NonInteractive -Confirm:$false -Tier $supplied
        $r.Action | Should -Be 'installed'
        Should -Invoke Get-PoolStorageMountTier -ModuleName Test.PoolStorage -Times 0 -Exactly
        foreach ($point in '/mnt/supplied-pool', '/mnt/supplied-stash') {
            Should -Invoke Get-PoolStorageMountCommand -ModuleName Test.PoolStorage -Times 1 -Exactly -ParameterFilter { $Config.LocalPath -ceq $point }
        }
    }
    It 'keeps interactive authentication on the terminal and verifies the installed rule' {
        Mock sudo -ModuleName Test.PoolStorage {
            if ($args -contains 'tee') { $script:PoolSudoInstalled = $true }
            $global:LASTEXITCODE = 0
        }
        $r = Set-PoolStorageSudoers -User fixture -Confirm:$false -InformationVariable notice 6>$null
        ($notice -join ' ') | Should -Match 'This script needs sudo for:.*yuruna-poolstorage'
        $r.Action | Should -Be 'installed'
        Should -Invoke sudo -ModuleName Test.PoolStorage -Times 3 -Exactly
        Should -Invoke sudo -ModuleName Test.PoolStorage -Times 1 -Exactly -ParameterFilter {
            $args[0] -eq '-p' -and $args[1] -match 'necessary to install /etc/sudoers\.d/yuruna-poolstorage so the pool share mounts run without a password\.' -and
                $args[1].Contains("on this machine.`nPassword: ") -and
                ($args[2..($args.Count - 1)] -join ' ') -eq 'tee /etc/sudoers.d/yuruna-poolstorage'
        }
        Should -Invoke Invoke-PoolStorageProcessResult -ModuleName Test.PoolStorage -Times 5 -Exactly -ParameterFilter { $ArgumentList -contains '-k' }
    }
}

Describe 'Initialize-PoolStorageTargetFolder (subfolder ensure)' {
    It 'is a no-op (ok) for a bare share root -- no subfolder to create over SMB' {
        # NetworkPath = '\\srv\share' has no leaf: nothing is provisioned over SMB,
        # so the function returns ok without attempting any mount.
        $cfg = [pscustomobject]@{ Replicate = $false; NetworkPath = '\\srv\work'; NetworkUser = 'u'; LocalPath = 'z:' }
        $r = Initialize-PoolStorageTargetFolder -Config $cfg
        Assert-True ($r.ok) 'share root -> ok'
        Assert-True (-not $r.created) 'share root -> nothing created'
    }
    It 'neither mounts nor creates under -WhatIf (returns before any I/O)' {
        $fake = Join-Path ([System.IO.Path]::GetTempPath()) 'stash-target-whatif-should-not-exist'
        $cfg  = [pscustomobject]@{ Replicate = $false; NetworkPath = '//srv/work/yuruna.stash'; NetworkUser = 'u'; LocalPath = $fake }
        $r = Initialize-PoolStorageTargetFolder -Config $cfg -WhatIf
        Assert-True (-not $r.ok) 'whatif -> not ok'
        Assert-Equal -Expected 'skipped (WhatIf)' -Actual $r.error -Because 'whatif -> skipped before mount'
        Assert-True (-not (Test-Path -LiteralPath $fake)) 'whatif created nothing on disk'
    }

    It 'does not mount, verify or copy a lab folder during preview' {
        $cfg = [pscustomobject]@{ NetworkPath = '//srv/work/syzygy/ubuntu/yuruna.pool'; NetworkUser = 'u'; LocalPath = $TestDrive }
        Mock Connect-YurunaPoolStorage -ModuleName Test.PoolStorage { throw 'preview reached a mount' }
        $r = Initialize-PoolStorageTargetFolder -Config $cfg -ProvisionLabFolder -WhatIf
        $r.ok | Should -BeFalse
        $r.error | Should -Be 'skipped (WhatIf)'
        Should -Invoke Connect-YurunaPoolStorage -ModuleName Test.PoolStorage -Times 0 -Exactly
    }
}

Describe 'LabFolder share provisioning and migration' {
    BeforeEach {
        $fixture = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N'))
        $script:LabNasFixture = Join-Path $fixture 'nas'
        $script:LabSetupMount = Join-Path $fixture 'temporary-mount'
        $script:LabNewShare = '//srv/work/syzygy/ubuntu/yuruna.pool'
        $script:LabSetupPassword = [securestring]::new()
        $script:LabSetupPassword.AppendChar([char]'x')
        $script:LabFinalLogin = $true
        $script:LabSavedEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $env:YURUNA_RUNTIME_DIR = Join-Path $fixture 'runtime'
        [void][IO.Directory]::CreateDirectory($env:YURUNA_RUNTIME_DIR)
        $hostID = '42' + ('9' * 30)
        [IO.File]::WriteAllText((Join-Path $env:YURUNA_RUNTIME_DIR 'host.uuid'), $hostID)
        $script:LabExpectedTag = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($hostID))).ToLowerInvariant()
        [void][IO.Directory]::CreateDirectory((Join-Path $script:LabNasFixture 'yuruna.pool'))
        [IO.File]::WriteAllText((Join-Path $script:LabNasFixture 'yuruna.pool/history.txt'), 'lab data')
        Mock Initialize-PoolStorageLabMountAuthorization -ModuleName Test.PoolStorage {}
        Mock Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage { $script:LabSetupMount }
        Mock Test-PoolStorageMountEntry -ModuleName Test.PoolStorage { $false }
        Mock Test-YurunaCanPrompt -ModuleName Test.PoolStorage { $true }
        Mock Read-Host -ModuleName Yuruna.Globalization { '' }
        Mock Write-YurunaPromptLine -ModuleName Yuruna.Globalization {}
        Mock Connect-YurunaPoolStorage -ModuleName Test.PoolStorage {
            if ($Config.NetworkPath -eq '//srv/work') {
                [IO.Directory]::Move($script:LabNasFixture, $Config.LocalPath)
                return $true
            }
            if ($Config.NetworkPath -ne $script:LabNewShare) { return $false }
            $target = Join-Path $script:LabNasFixture 'syzygy/ubuntu/yuruna.pool'
            return $script:LabFinalLogin -and [IO.Directory]::Exists($target)
        }
        Mock Dismount-PoolStorageLabMount -ModuleName Test.PoolStorage {
            if ($Config.NetworkPath -eq '//srv/work' -and [IO.Directory]::Exists($Config.LocalPath)) {
                [IO.Directory]::Move($Config.LocalPath, $script:LabNasFixture)
            }
        }
        Mock Get-PoolStorageLastMountError -ModuleName Test.PoolStorage { 'fixture rejected login' }
    }
    AfterEach {
        $script:LabSetupPassword.Dispose()
        Restore-YurunaTestEnvironment -Saved $script:LabSavedEnvironment
    }

    It 'copies the old same-share leaf and verifies the final UNC using the typed credential' {
        Mock Read-Host -ModuleName Yuruna.Globalization { '1' }
        $previous = [pscustomobject]@{ NetworkPath = '//srv/work/yuruna.pool'; NetworkUser = 'u'; LocalPath = 'y:' }
        $selected = [pscustomobject]@{ NetworkPath = $script:LabNewShare; NetworkUser = 'u'; LocalPath = 'y:' }
        $oldTag = 'a' * 64
        [IO.File]::WriteAllText((Join-Path $script:LabNasFixture 'yuruna.pool/syzygy.tag'), $oldTag)
        $result = Initialize-PoolStorageTargetFolder -Config $selected -PreviousConfig $previous `
            -SecurePassword $script:LabSetupPassword -ProvisionLabFolder -Confirm:$false
        $result.ok | Should -BeTrue -Because $result.error
        $result.created | Should -BeTrue
        $result.copied | Should -BeTrue
        Should -Invoke Read-Host -ModuleName Yuruna.Globalization -Times 1 -Exactly
        Should -Invoke Write-YurunaPromptLine -ModuleName Yuruna.Globalization -Times 1 -Exactly -ParameterFilter {
            $Text -like '*//srv/work/yuruna.pool*' -and $Text -like "*$script:LabNewShare*"
        }
        [IO.File]::ReadAllText((Join-Path $script:LabNasFixture 'yuruna.pool/history.txt')) | Should -BeExactly 'lab data'
        [IO.File]::ReadAllText((Join-Path $script:LabNasFixture 'syzygy/ubuntu/yuruna.pool/history.txt')) | Should -BeExactly 'lab data'
        [IO.File]::ReadAllText((Join-Path $script:LabNasFixture 'yuruna.pool/syzygy.tag')) | Should -BeExactly $oldTag
        $newTag = [IO.File]::ReadAllText((Join-Path $script:LabNasFixture 'syzygy/ubuntu/yuruna.pool/syzygy.tag'))
        $newTag | Should -BeExactly $script:LabExpectedTag
        Should -Invoke Connect-YurunaPoolStorage -ModuleName Test.PoolStorage -Times 2 -Exactly -ParameterFilter {
            $Temporary -and $Config.LocalPath -eq $script:LabSetupMount -and $SecurePassword -eq $script:LabSetupPassword
        }
        Should -Invoke Connect-YurunaPoolStorage -ModuleName Test.PoolStorage -Times 1 -Exactly -ParameterFilter {
            $Config.NetworkPath -eq $script:LabNewShare
        }
        # Only the selected LabFolder share is probed with a write; the NAS
        # root mounted to create it receives no file.
        Should -Invoke Connect-YurunaPoolStorage -ModuleName Test.PoolStorage -Times 1 -Exactly -ParameterFilter {
            $Config.NetworkPath -eq '//srv/work' -and $SkipWriteProbe
        }
        Should -Invoke Connect-YurunaPoolStorage -ModuleName Test.PoolStorage -Times 1 -Exactly -ParameterFilter {
            $Config.NetworkPath -eq $script:LabNewShare -and -not $SkipWriteProbe
        }
    }

    It 'creates and verifies a new tier without asking to copy when the previous directory is missing' {
        $previous = [pscustomobject]@{ NetworkPath = '//srv/work/missing/yuruna.pool'; NetworkUser = 'u'; LocalPath = 'y:' }
        $selected = [pscustomobject]@{ NetworkPath = $script:LabNewShare; NetworkUser = 'u'; LocalPath = 'y:' }
        $result = Initialize-PoolStorageTargetFolder -Config $selected -PreviousConfig $previous `
            -SecurePassword $script:LabSetupPassword -ProvisionLabFolder -Confirm:$false
        $result.ok | Should -BeTrue -Because $result.error
        $result.created | Should -BeTrue
        $result.copied | Should -BeFalse
        Should -Invoke Read-Host -ModuleName Yuruna.Globalization -Times 0 -Exactly
        Should -Invoke Connect-YurunaPoolStorage -ModuleName Test.PoolStorage -Times 1 -Exactly -ParameterFilter {
            $Config.NetworkPath -eq $script:LabNewShare
        }
    }

    It 'creates an empty tier and preserves the previous data when the operator presses Enter' {
        $previous = [pscustomobject]@{ NetworkPath = '//srv/work/yuruna.pool'; NetworkUser = 'u'; LocalPath = 'y:' }
        $selected = [pscustomobject]@{ NetworkPath = $script:LabNewShare; NetworkUser = 'u'; LocalPath = 'y:' }
        $result = Initialize-PoolStorageTargetFolder -Config $selected -PreviousConfig $previous `
            -SecurePassword $script:LabSetupPassword -ProvisionLabFolder -Confirm:$false
        $result.ok | Should -BeTrue -Because $result.error
        $result.created | Should -BeTrue
        $result.copied | Should -BeFalse
        @(Get-ChildItem -LiteralPath (Join-Path $script:LabNasFixture 'syzygy/ubuntu/yuruna.pool') -Force).Name | Should -BeExactly 'syzygy.tag'
        [IO.File]::ReadAllText((Join-Path $script:LabNasFixture 'yuruna.pool/history.txt')) | Should -BeExactly 'lab data'
        Should -Invoke Read-Host -ModuleName Yuruna.Globalization -Times 1 -Exactly
    }

    It 'warns and verifies the new tier when the previous share cannot be checked because <Reason>' -ForEach @(
        @{ Reason = 'its mount fails'; NoFreeMountPoint = $false; Detail = 'fixture rejected login' }
        @{ Reason = 'no additional mount point is free'; NoFreeMountPoint = $true; Detail = 'no additional mount point' }
    ) {
        if ($NoFreeMountPoint) {
            Mock Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage { throw 'no additional mount point' } -ParameterFilter {
                $Exclude -contains $script:LabSetupMount
            }
        }
        $previous = [pscustomobject]@{ NetworkPath = '//retired/share/yuruna.pool'; NetworkUser = 'u'; LocalPath = 'y:' }
        $selected = [pscustomobject]@{ NetworkPath = $script:LabNewShare; NetworkUser = 'u'; LocalPath = 'y:' }
        $result = Initialize-PoolStorageTargetFolder -Config $selected -PreviousConfig $previous `
            -SecurePassword $script:LabSetupPassword -ProvisionLabFolder -Confirm:$false -WarningVariable warned 3>$null
        $result.ok | Should -BeTrue -Because $result.error
        $result.created | Should -BeTrue
        $result.copied | Should -BeFalse
        ($warned -join ' ') | Should -BeLike "*//retired/share/yuruna.pool*$Detail*"
        Should -Invoke Read-Host -ModuleName Yuruna.Globalization -Times 0 -Exactly
        # The previous share is only read from, so no probe file is written there.
        Should -Invoke Connect-YurunaPoolStorage -ModuleName Test.PoolStorage -Times ([int](-not $NoFreeMountPoint)) -Exactly -ParameterFilter {
            $Config.NetworkPath -eq '//retired/share/yuruna.pool' -and $SkipWriteProbe
        }
    }

    It 'keeps the original data recoverable when the final UNC cannot be mounted' {
        $script:LabFinalLogin = $false
        $previous = [pscustomobject]@{ NetworkPath = '//srv/work/yuruna.pool'; NetworkUser = 'u'; LocalPath = 'y:' }
        $selected = [pscustomobject]@{ NetworkPath = $script:LabNewShare; NetworkUser = 'u'; LocalPath = 'y:' }
        $result = Initialize-PoolStorageTargetFolder -Config $selected -PreviousConfig $previous `
            -SecurePassword $script:LabSetupPassword -ProvisionLabFolder -Confirm:$false
        $result.ok | Should -BeFalse
        $result.error | Should -BeLike '*Could not verify the selected share*fixture rejected login*'
        [IO.File]::ReadAllText((Join-Path $script:LabNasFixture 'yuruna.pool/history.txt')) | Should -BeExactly 'lab data'
        [IO.Directory]::Exists($script:LabSetupMount) | Should -BeFalse
        $tagPath = Join-Path $script:LabNasFixture 'syzygy/ubuntu/yuruna.pool/syzygy.tag'
        [IO.File]::ReadAllText($tagPath) | Should -BeExactly $script:LabExpectedTag

        $script:LabFinalLogin = $true
        $retried = Initialize-PoolStorageTargetFolder -Config $selected -SecurePassword $script:LabSetupPassword -ProvisionLabFolder -Confirm:$false
        $retried.ok | Should -BeTrue -Because $retried.error
        $retried.created | Should -BeFalse
        [IO.File]::ReadAllText($tagPath) | Should -BeExactly $script:LabExpectedTag
    }

    It 'reuses an existing NAS tier with <Description> without assigning ownership' -ForEach @(
        @{ Description = 'no tag'; PreviousTag = '' }
        @{ Description = 'another host tag'; PreviousTag = 'b' * 64 }
    ) {
        $tierPath = Join-Path $script:LabNasFixture 'syzygy/ubuntu/yuruna.pool'
        $tagPath = Join-Path $tierPath 'syzygy.tag'
        [void][IO.Directory]::CreateDirectory($tierPath)
        if ($PreviousTag) { [IO.File]::WriteAllText($tagPath, $PreviousTag) }
        $selected = [pscustomobject]@{ NetworkPath = $script:LabNewShare; NetworkUser = 'u'; LocalPath = 'y:' }
        $result = Initialize-PoolStorageTargetFolder -Config $selected -SecurePassword $script:LabSetupPassword -ProvisionLabFolder -Confirm:$false
        $result.ok | Should -BeTrue -Because $result.error
        $result.created | Should -BeFalse
        if ($PreviousTag) { [IO.File]::ReadAllText($tagPath) | Should -BeExactly $PreviousTag }
        else { [IO.File]::Exists($tagPath) | Should -BeFalse }
    }

    It 'refuses to copy into a destination inside the previous bare share' {
        Mock Read-Host -ModuleName Yuruna.Globalization { '1' }
        $previous = [pscustomobject]@{ NetworkPath = '//srv/work'; NetworkUser = 'u'; LocalPath = 'y:' }
        $selected = [pscustomobject]@{ NetworkPath = $script:LabNewShare; NetworkUser = 'u'; LocalPath = 'y:' }
        $result = Initialize-PoolStorageTargetFolder -Config $selected -PreviousConfig $previous `
            -SecurePassword $script:LabSetupPassword -ProvisionLabFolder -Confirm:$false
        $result.ok | Should -BeFalse
        $result.error | Should -BeLike '*must not contain each other*'
        [IO.Directory]::Exists((Join-Path $script:LabNasFixture 'syzygy/ubuntu/yuruna.pool')) | Should -BeFalse
        Should -Invoke Read-Host -ModuleName Yuruna.Globalization -Times 1 -Exactly
    }

    It 'allows fresh setup inside a previously selected bare share' {
        $previous = [pscustomobject]@{ NetworkPath = '//srv/work'; NetworkUser = 'u'; LocalPath = 'y:' }
        $selected = [pscustomobject]@{ NetworkPath = $script:LabNewShare; NetworkUser = 'u'; LocalPath = 'y:' }
        Mock Test-PoolStorageMountEntry -ModuleName Test.PoolStorage { $true } -ParameterFilter { $Config.LocalPath -eq 'y:' }
        Mock Dismount-PoolStorageShare -ModuleName Test.PoolStorage { @{ Ok = $true } }
        Mock Connect-YurunaPoolStorage -ModuleName Test.PoolStorage { $true } -ParameterFilter {
            $Config.NetworkPath -eq '//srv/work' -and -not $Temporary
        }
        $result = Initialize-PoolStorageTargetFolder -Config $selected -PreviousConfig $previous `
            -SecurePassword $script:LabSetupPassword -ProvisionLabFolder -Confirm:$false
        $result.ok | Should -BeTrue -Because $result.error
        $result.created | Should -BeTrue
        $result.copied | Should -BeFalse
        Should -Invoke Read-Host -ModuleName Yuruna.Globalization -Times 1 -Exactly
        Should -Invoke Dismount-PoolStorageShare -ModuleName Test.PoolStorage -Times ([int]$IsMacOS) -Exactly
        Should -Invoke Connect-YurunaPoolStorage -ModuleName Test.PoolStorage -Times ([int]$IsMacOS) -Exactly -ParameterFilter {
            $Config.NetworkPath -eq '//srv/work' -and -not $Temporary
        }
    }

    It 'verifies the tier when the share root is released at the second attempt' {
        Mock Start-Sleep -ModuleName Test.PoolStorage { }
        $script:LabReleaseRefusals = 1
        Mock Dismount-PoolStorageLabMount -ModuleName Test.PoolStorage {
            if ($Config.NetworkPath -ne '//srv/work') { return }
            if ($script:LabReleaseRefusals -gt 0) {
                $script:LabReleaseRefusals--
                throw "Could not release the temporary lab mount at '$($Config.LocalPath)'. umount: target is busy."
            }
            if ([IO.Directory]::Exists($Config.LocalPath)) { [IO.Directory]::Move($Config.LocalPath, $script:LabNasFixture) }
        }
        $selected = [pscustomobject]@{ NetworkPath = $script:LabNewShare; NetworkUser = 'u'; LocalPath = 'y:' }
        $result = Initialize-PoolStorageTargetFolder -Config $selected -SecurePassword $script:LabSetupPassword -ProvisionLabFolder -Confirm:$false
        $result.ok | Should -BeTrue -Because $result.error
        $result.error | Should -BeExactly ''
        $result.created | Should -BeTrue
        Should -Invoke Start-Sleep -ModuleName Test.PoolStorage -Times 1 -Exactly
        Should -Invoke Dismount-PoolStorageLabMount -ModuleName Test.PoolStorage -Times 2 -Exactly -ParameterFilter { $Config.NetworkPath -eq '//srv/work' }
        Should -Invoke Connect-YurunaPoolStorage -ModuleName Test.PoolStorage -Times 1 -Exactly -ParameterFilter { $Config.NetworkPath -eq $script:LabNewShare }
    }

    It 'reports a share root that stays mounted once, as a release failure, and does not go on to the final share' {
        Mock Start-Sleep -ModuleName Test.PoolStorage { }
        Mock Dismount-PoolStorageLabMount -ModuleName Test.PoolStorage {
            if ($Config.NetworkPath -eq '//srv/work') { throw "Could not release the temporary lab mount at '$($Config.LocalPath)'. umount: target is busy." }
        }
        $selected = [pscustomobject]@{ NetworkPath = $script:LabNewShare; NetworkUser = 'u'; LocalPath = 'y:' }
        $result = Initialize-PoolStorageTargetFolder -Config $selected -SecurePassword $script:LabSetupPassword -ProvisionLabFolder -Confirm:$false
        $result.ok | Should -BeFalse
        $result.created | Should -BeTrue
        $result.stage | Should -BeExactly 'unmount'
        [regex]::Matches($result.error, [regex]::Escape('umount: target is busy.')).Count | Should -Be 1
        Should -Invoke Dismount-PoolStorageLabMount -ModuleName Test.PoolStorage -Times 2 -Exactly
        Should -Invoke Connect-YurunaPoolStorage -ModuleName Test.PoolStorage -Times 0 -Exactly -ParameterFilter { $Config.NetworkPath -eq $script:LabNewShare }
    }

    It 'leaves the folder of a share root that stays mounted on Linux and macOS to the caller, which releases the mount later' {
        Mock Start-Sleep -ModuleName Test.PoolStorage { }
        Mock Dismount-PoolStorageLabMount -ModuleName Test.PoolStorage {
            if ($Config.NetworkPath -eq '//srv/work') { throw "Could not release the temporary lab mount at '$($Config.LocalPath)'. umount: target is busy." }
        }
        $selected = [pscustomobject]@{ NetworkPath = $script:LabNewShare; NetworkUser = 'u'; LocalPath = 'y:' }
        $actualIsWindows = $IsWindows
        Set-Variable -Name IsWindows -Value $false -Scope Global -Force
        try {
            $result = Initialize-PoolStorageTargetFolder -Config $selected -SecurePassword $script:LabSetupPassword -ProvisionLabFolder -Confirm:$false
        } finally { Set-Variable -Name IsWindows -Value $actualIsWindows -Scope Global -Force }
        $result.ok | Should -BeFalse
        $result.stage | Should -BeExactly 'unmount'
        # Removing a folder that still holds a mount cannot succeed, so the
        # release failure is the whole report.
        $result.error | Should -BeExactly "Could not release the temporary lab mount at '$script:LabSetupMount'. umount: target is busy."
        @($result.unreleased | ForEach-Object { "$($_.LocalPath)=$($_.NetworkPath)" }) | Should -Be @("$script:LabSetupMount=//srv/work")
        [IO.Directory]::Exists($script:LabSetupMount) | Should -BeTrue
    }

    It 'leaves the reserved mount points free for the previous share''s temporary mount too' {
        $previous = [pscustomobject]@{ NetworkPath = '//retired/share/yuruna.pool'; NetworkUser = 'u'; LocalPath = 'y:' }
        $selected = [pscustomobject]@{ NetworkPath = $script:LabNewShare; NetworkUser = 'u'; LocalPath = 'y:' }
        $result = Initialize-PoolStorageTargetFolder -Config $selected -PreviousConfig $previous -ReservedLocalPath 'z:' `
            -SecurePassword $script:LabSetupPassword -ProvisionLabFolder -Confirm:$false 3>$null
        $result.ok | Should -BeTrue -Because $result.error
        Should -Invoke Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage -Times 2 -Exactly -ParameterFilter {
            $Exclude -contains 'y:' -and $Exclude -contains 'z:' }
        Should -Invoke Get-PoolStorageLabMountPoint -ModuleName Test.PoolStorage -Times 1 -Exactly -ParameterFilter {
            $Exclude -contains $script:LabSetupMount }
    }
}

Describe 'Copy-YurunaLabStorageDirectory' {
    BeforeEach {
        $fixture = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N'))
        $source = Join-Path $fixture 'previous'
        $script:LabCopyTarget = Join-Path $fixture 'selected'
        [void][IO.Directory]::CreateDirectory((Join-Path $source 'empty'))
        [void][IO.Directory]::CreateDirectory((Join-Path $source 'nested'))
        [IO.File]::WriteAllText((Join-Path $source 'nested/.state'), 'previous lab state')
    }

    It 'copies nested and hidden data and empty folders while retaining the source' {
        Copy-YurunaLabStorageDirectory -Source $source -Destination $script:LabCopyTarget -Confirm:$false
        [IO.File]::ReadAllText((Join-Path $script:LabCopyTarget 'nested/.state')) | Should -BeExactly 'previous lab state'
        [IO.File]::ReadAllText((Join-Path $source 'nested/.state')) | Should -BeExactly 'previous lab state'
        [IO.Directory]::Exists((Join-Path $script:LabCopyTarget 'empty')) | Should -BeTrue
    }

    It 'resumes when existing files match and keeps unrelated data' {
        Copy-YurunaLabStorageDirectory -Source $source -Destination $script:LabCopyTarget -Confirm:$false
        [IO.File]::WriteAllText((Join-Path $script:LabCopyTarget 'other-lab.txt'), 'destination only')
        [IO.File]::WriteAllText((Join-Path $source 'next.txt'), 'new source data')
        Copy-YurunaLabStorageDirectory -Source $source -Destination $script:LabCopyTarget -Confirm:$false
        [IO.File]::ReadAllText((Join-Path $script:LabCopyTarget 'other-lab.txt')) | Should -BeExactly 'destination only'
        [IO.File]::ReadAllText((Join-Path $script:LabCopyTarget 'next.txt')) | Should -BeExactly 'new source data'
    }

    It 'reports a conflicting file without overwriting either lab' {
        [void][IO.Directory]::CreateDirectory((Join-Path $script:LabCopyTarget 'nested'))
        [IO.File]::WriteAllText((Join-Path $script:LabCopyTarget 'nested/.state'), 'different lab state')
        { Copy-YurunaLabStorageDirectory -Source $source -Destination $script:LabCopyTarget -Confirm:$false } |
            Should -Throw -ExpectedMessage '*different file already exists*'
        [IO.File]::ReadAllText((Join-Path $script:LabCopyTarget 'nested/.state')) | Should -BeExactly 'different lab state'
        [IO.File]::ReadAllText((Join-Path $source 'nested/.state')) | Should -BeExactly 'previous lab state'
    }

    It 'detects a source file changing while confirming a matching destination' {
        Copy-YurunaLabStorageDirectory -Source $source -Destination $script:LabCopyTarget -Confirm:$false
        $script:LabCopyChangingFile = Join-Path $source 'nested/.state'
        Mock Get-FileHash -ModuleName Test.PoolStorage {
            if ($LiteralPath -eq $script:LabCopyChangingFile) {
                [IO.File]::AppendAllText($script:LabCopyChangingFile, ' appended during copy')
            }
            return [pscustomobject]@{ Hash = 'matching' }
        }
        { Copy-YurunaLabStorageDirectory -Source $source -Destination $script:LabCopyTarget -Confirm:$false } |
            Should -Throw -ExpectedMessage '*changed during the copy*'
        [IO.File]::ReadAllText((Join-Path $script:LabCopyTarget 'nested/.state')) | Should -BeExactly 'previous lab state'
    }

    It 'rejects a nested destination before copying into the source' {
        $nested = Join-Path $source 'forbidden-target'
        { Copy-YurunaLabStorageDirectory -Source $source -Destination $nested -Confirm:$false } |
            Should -Throw -ExpectedMessage '*must not contain each other*'
        [IO.Directory]::Exists($nested) | Should -BeFalse
    }
}

Describe 'Get-PoolStorageCycleIdentity (stable identity, no duplicate replication)' {
    It 'strips the .incomplete suffix' {
        Assert-Equal -Expected '000001.2026-06-10.12-00-00.42abc' -Actual (Get-PoolStorageCycleIdentity -Name '000001.2026-06-10.12-00-00.42abc.incomplete') -Because 'incomplete -> base'
    }
    It 'strips the .aborted.`<UTC`> suffix' {
        Assert-Equal -Expected '000001.2026-06-10.12-00-00.42abc' -Actual (Get-PoolStorageCycleIdentity -Name '000001.2026-06-10.12-00-00.42abc.aborted.2026-06-10T13-00-00Z') -Because 'aborted -> base'
    }
    It 'leaves a bare base name unchanged' {
        Assert-Equal -Expected '000001.2026-06-10.12-00-00.42abc' -Actual (Get-PoolStorageCycleIdentity -Name '000001.2026-06-10.12-00-00.42abc') -Because 'bare unchanged'
    }
    It 'all three lifecycle forms collapse to ONE identity (no duplicate)' {
        $a = Get-PoolStorageCycleIdentity -Name '000007.d.t.h.incomplete'
        $b = Get-PoolStorageCycleIdentity -Name '000007.d.t.h'
        $c = Get-PoolStorageCycleIdentity -Name '000007.d.t.h.aborted.2026-06-10T13-00-00Z'
        Assert-True (($a -eq $b) -and ($b -eq $c)) 'one identity across the lifecycle'
    }
    It 'accepts a full path leaf' {
        Assert-Equal -Expected '000002.d.t.h' -Actual (Get-PoolStorageCycleIdentity -Name '/var/log/000002.d.t.h.incomplete') -Because 'path leaf stripped'
    }
}

Describe 'Get-PoolStoragePendingSet (backlog, oldest-first)' {
    It 'returns all local cycles when the ledger is empty, oldest-first' {
        $names = @('000003.d.t.h', '000001.d.t.h', '000002.d.t.h')
        $p = Get-PoolStoragePendingSet -LocalNames $names -Ledger (Get-TestLedger)
        Assert-Equal -Expected '000001.d.t.h,000002.d.t.h,000003.d.t.h' -Actual ($p -join ',') -Because 'sorted ascending'
    }
    It 'excludes cycles already in the ledger' {
        $names = @('000001.d.t.h', '000002.d.t.h', '000003.d.t.h')
        $p = Get-PoolStoragePendingSet -LocalNames $names -Ledger (Get-TestLedger -Replicated @('000001.d.t.h', '000002.d.t.h'))
        Assert-Equal -Expected '000003.d.t.h' -Actual ($p -join ',') -Because 'only the un-replicated one'
    }
    It 'filters non-cycle names and dedupes' {
        $names = @('000001.d.t.h', 'history.2026-06-10', '000001.d.t.h', 'notacycle')
        $p = Get-PoolStoragePendingSet -LocalNames $names -Ledger (Get-TestLedger)
        Assert-Equal -Expected '000001.d.t.h' -Actual ($p -join ',') -Because 'regex-filtered + deduped'
    }
    It 'returns empty for empty or null input' {
        Assert-Equal -Expected 0 -Actual (@(Get-PoolStoragePendingSet -LocalNames @() -Ledger (Get-TestLedger)).Count) -Because 'empty'
        Assert-Equal -Expected 0 -Actual (@(Get-PoolStoragePendingSet -LocalNames $null -Ledger (Get-TestLedger)).Count) -Because 'null'
    }
}

Describe 'Merge-PoolStorageLedger (commit + prune + status)' {
    It 'adds newly committed cycles with the timestamp' {
        $m = Merge-PoolStorageLedger -Ledger (Get-TestLedger) -Committed @('000001.d.t.h') -NowUtc '2026-06-10T12:00:00Z'
        Assert-Equal -Expected '2026-06-10T12:00:00Z' -Actual $m.replicated['000001.d.t.h'] -Because 'committed with utc'
    }
    It 'is idempotent re-adding an existing cycle' {
        $base = Get-TestLedger -Replicated @('000001.d.t.h')
        $m = Merge-PoolStorageLedger -Ledger $base -Committed @('000001.d.t.h') -NowUtc '2026-06-10T13:00:00Z'
        Assert-Equal -Expected 1 -Actual $m.replicated.Count -Because 'still one entry'
    }
    It 'prunes replicated entries no longer present locally' {
        $base = Get-TestLedger -Replicated @('000001.d.t.h', '000002.d.t.h')
        $m = Merge-PoolStorageLedger -Ledger $base -LocalNames @('000002.d.t.h')
        Assert-Equal -Expected '000002.d.t.h' -Actual (($m.replicated.Keys) -join ',') -Because 'gone-local pruned'
    }
    It 'merges scalar status fields' {
        $m = Merge-PoolStorageLedger -Ledger (Get-TestLedger) -Status @{ lastConnectOk = $false; lastError = 'x' }
        Assert-Equal -Expected $false -Actual $m['lastConnectOk'] -Because 'status carried'
        Assert-Equal -Expected 'x' -Actual $m['lastError'] -Because 'status carried'
    }
    It 'carries forward a prior scalar when a failure-run $Status omits it' {
        # A failure run's $Status has no lastCopied (only a successful copy sets it);
        # the prior run's lastCopied must survive rather than being dropped.
        $ledger = @{ replicated = ([ordered]@{ 'cycleA' = 't' }); lastCopied = 5; lastConnectOk = $true }
        $m = Merge-PoolStorageLedger -Ledger $ledger -Status @{ lastConnectOk = $false; lastError = 'boom'; pendingCount = 3 } -LocalNames @('cycleA')
        Assert-Equal -Expected 5 -Actual $m['lastCopied'] -Because 'lastCopied is carried forward, not dropped, when $Status omits it'
        Assert-Equal -Expected $false -Actual $m['lastConnectOk'] -Because '$Status still overwrites the keys it supplies'
    }
    It 'lets a present $Status key overwrite the carried-forward value' {
        $ledger = @{ replicated = ([ordered]@{}); lastCopied = 5 }
        $m = Merge-PoolStorageLedger -Ledger $ledger -Status @{ lastCopied = 3; pendingCount = 0 }
        Assert-Equal -Expected 3 -Actual $m['lastCopied'] -Because 'a present $Status key wins over the carried-forward value'
    }
}

Describe 'Test-PoolStorageVaultDecision (loud-fail gate)' {
    It 'proceeds when a non-empty vaultKey is mapped (no auto-gen)' {
        Assert-True (Test-PoolStorageVaultDecision -VaultKey 'smb.x' -EntryExists $false) 'vaultKey set'
    }
    It 'proceeds when an entry already exists under the empty-vaultKey path' {
        Assert-True (Test-PoolStorageVaultDecision -VaultKey '' -EntryExists $true) 'entry exists'
    }
    It 'bails when empty vaultKey AND no entry (would mint junk)' {
        Assert-True (-not (Test-PoolStorageVaultDecision -VaultKey '' -EntryExists $false)) 'would auto-gen -> bail'
    }
}

Describe 'Get-PoolStorageHostFolderPath / Get-PoolStorageCycleRootPath (on-share layout)' {
    It 'puts the host root under hosts/, beside the info.`<hostID`>.yml registry records' {
        $cfg = Get-TestPoolConfig
        Assert-Equal -Expected (Join-Path '/mnt/ypool-nas' (Join-Path 'hosts' '4212abc')) -Actual (Get-PoolStorageHostFolderPath -Config $cfg -HostID '4212abc') -Because 'host root = localPath/hosts/hostID'
    }
    It 'puts archived cycles under the host root in cycles/' {
        $cfg = Get-TestPoolConfig
        $expected = Join-Path '/mnt/ypool-nas' (Join-Path 'hosts' (Join-Path '4212abc' 'cycles'))
        Assert-Equal -Expected $expected -Actual (Get-PoolStorageCycleRootPath -Config $cfg -HostID '4212abc') -Because 'cycle root = <hostRoot>/cycles'
    }
    It 'keeps the cycle root a CHILD of the host root the gate pre-flights (no drift)' {
        # The gate creates/verifies the host root; the copy writes under the cycle
        # root. If these ever diverged the gate would pass against a folder the
        # real copy never touches.
        $cfg      = Get-TestPoolConfig
        $hostRoot = Get-PoolStorageHostFolderPath -Config $cfg -HostID '4212abc'
        $cycleRoot = Get-PoolStorageCycleRootPath -Config $cfg -HostID '4212abc'
        Assert-Equal -Expected $hostRoot -Actual (Split-Path -Parent $cycleRoot) -Because 'host root is the cycle root parent'
    }
    It 'composes a bare Windows drive-letter localPath without a DriveNotFound throw' -Skip:(-not $IsWindows) {
        # Join-Path resolves the 'y:' qualifier against the PSDrive table and
        # throws DriveNotFoundException when the SMB mapping has not been
        # enumerated in this runspace (this helper runs before the mount); the
        # roots must compose by string so an unmounted drive letter still yields a
        # usable path instead of $null.
        $cfg = Get-TestPoolConfig -LocalPath 'y:'
        Assert-Equal -Expected 'y:\hosts\4212abc' -Actual (Get-PoolStorageHostFolderPath -Config $cfg -HostID '4212abc') -Because 'bare drive -> y:\hosts\hostID'
        Assert-Equal -Expected 'y:\hosts\4212abc\cycles' -Actual (Get-PoolStorageCycleRootPath -Config $cfg -HostID '4212abc') -Because 'bare drive -> cycle root'
    }
}

Describe 'Initialize-PoolStorageHostFolder (-WhatIf is a no-I/O no-op)' {
    It 'neither mounts nor creates the folder under -WhatIf' {
        # A localPath that does not exist: under -WhatIf the function must return
        # before any mount/create, so the path is never brought into being.
        $fake = Join-Path ([System.IO.Path]::GetTempPath()) 'ypool-nas-whatif-should-not-exist'
        $cfg  = [pscustomobject]@{ Replicate = $true; NetworkPath = '//srv/work'; NetworkUser = 'u'; LocalPath = $fake }
        $r = Initialize-PoolStorageHostFolder -Config $cfg -HostID '4212abc' -WhatIf
        Assert-True (-not $r.ok) 'whatif -> not ok'
        Assert-True (-not (Test-Path -LiteralPath $fake)) 'whatif created nothing on disk'
    }
}

Describe 'Get-PoolStorageReplicationOrder (hybrid newest + oldest, recency)' {
    It 'returns the list unchanged when it fits in one run' {
        $p = @(Get-NSeq 5)
        Assert-Equal -Expected ($p -join ',') -Actual ((Get-PoolStorageReplicationOrder -PendingOldestFirst $p -Max 100) -join ',') -Because 'fits -> unchanged'
    }
    It 'includes the NEWEST cycles when the backlog exceeds Max (recency win)' {
        $p = @(Get-NSeq 30)                                   # 000001..000030
        $order = @(Get-PoolStorageReplicationOrder -PendingOldestFirst $p -Max 10 -NewestShare 3)
        Assert-Equal -Expected 10 -Actual $order.Count -Because 'copies exactly Max'
        Assert-True ($order -contains '000030.d.t.h') 'newest is scheduled this run'
        Assert-True ($order -contains '000001.d.t.h') 'oldest still backfills'
        # 7 oldest (000001..000007) + 3 newest (000028..000030); no overlap.
        Assert-True ($order -contains '000007.d.t.h') 'oldest window = Max - NewestShare'
        Assert-True (-not ($order -contains '000008.d.t.h')) 'gap between the two windows'
        # Newest come FIRST so they commit before a later old-cycle stall.
        Assert-Equal -Expected '000028.d.t.h' -Actual $order[0] -Because 'newest batch leads the run'
        Assert-Equal -Expected '000001.d.t.h' -Actual $order[3] -Because 'oldest backfill follows the newest batch'
    }
    It 'never overlaps the head/tail windows (no duplicates)' {
        $p = @(Get-NSeq 12)
        $order = @(Get-PoolStorageReplicationOrder -PendingOldestFirst $p -Max 12 -NewestShare 5)
        Assert-Equal -Expected 12 -Actual $order.Count -Because 'all 12 (fits) -> unchanged, no dup'
        $order = @(Get-PoolStorageReplicationOrder -PendingOldestFirst $p -Max 11 -NewestShare 5)
        Assert-Equal -Expected 11 -Actual ($order | Sort-Object -Unique).Count -Because 'no duplicates across windows'
    }
    It 'returns distinct well-formed names when NewestShare is 1 (single-element slice)' {
        # Regression: a single-element newest/oldest slice must NOT unwrap to a
        # scalar and string-concatenate (which would fuse 000030+000001 and drop a
        # real cycle). Exercises newestCount==1 over a backlog > Max.
        $p = @(Get-NSeq 30)
        $order = @(Get-PoolStorageReplicationOrder -PendingOldestFirst $p -Max 5 -NewestShare 1)
        Assert-Equal -Expected 5 -Actual $order.Count -Because 'exactly Max distinct entries'
        Assert-Equal -Expected 5 -Actual ($order | Sort-Object -Unique).Count -Because 'all distinct, none fused'
        foreach ($n in $order) { Assert-True ($n -match '^\d{6}\.d\.t\.h$') "well-formed name: $n" }
        Assert-Equal -Expected '000030.d.t.h' -Actual $order[0] -Because 'the single newest leads the run'
        Assert-Equal -Expected '000001.d.t.h' -Actual $order[1] -Because 'oldest backfill follows'
    }
    It 'handles NewestShare >= Max (oldest window empty, no $null fusion)' {
        $p = @(Get-NSeq 30)
        $order = @(Get-PoolStorageReplicationOrder -PendingOldestFirst $p -Max 3 -NewestShare 10)
        Assert-Equal -Expected 3 -Actual $order.Count -Because 'all 3 from the newest window'
        Assert-Equal -Expected '000028.d.t.h,000029.d.t.h,000030.d.t.h' -Actual (($order | Sort-Object) -join ',') -Because 'the 3 newest'
    }
    It 'handles empty / null / zero Max safely' {
        Assert-Equal -Expected 0 -Actual (@(Get-PoolStorageReplicationOrder -PendingOldestFirst @() -Max 10).Count) -Because 'empty'
        Assert-Equal -Expected 0 -Actual (@(Get-PoolStorageReplicationOrder -PendingOldestFirst $null -Max 10).Count) -Because 'null'
        Assert-Equal -Expected 0 -Actual (@(Get-PoolStorageReplicationOrder -PendingOldestFirst (Get-NSeq 5) -Max 0).Count) -Because 'max 0'
    }
}

Describe 'Get-PoolStorageHealthWarning (loud-fail surfacing logic)' {
    It 'returns null for a ledger that is not a dictionary (nothing recorded at all)' {
        Assert-Null (Get-PoolStorageHealthWarning -Ledger $null) 'no ledger -> silent'
    }
    It 'returns null for a fresh ledger with no recorded attempt' {
        Assert-Null (Get-PoolStorageHealthWarning -Ledger ([ordered]@{ replicated = [ordered]@{} })) 'no attempt yet -> null'
    }
    It 'warns when the last drain could not connect' {
        $led = [ordered]@{ lastConnectOk = $false; pendingCount = 12; lastError = 'server unreachable: nas:445' }
        $w = Get-PoolStorageHealthWarning -Ledger $led
        Assert-True ($w -match 'FAILING' -and $w -match '12' -and $w -match 'unreachable') 'connect-fail warning carries count + cause'
    }
    It 'warns when connected but copied 0 with a backlog (write/permission stall)' {
        $led = [ordered]@{ lastConnectOk = $true; lastCopied = 0; pendingCount = 30; lastError = '' }
        $w = Get-PoolStorageHealthWarning -Ledger $led
        Assert-True ($w -match 'archived 0' -and $w -match '30') 'stall warning'
    }
    It 'is SILENT on a healthy mid-backlog drain (copied > 0)' {
        $led = [ordered]@{ lastConnectOk = $true; lastCopied = 100; pendingCount = 524; lastError = '' }
        Assert-Null (Get-PoolStorageHealthWarning -Ledger $led) 'draining normally -> no noise'
    }
    It 'is SILENT when fully caught up (pending 0, copied 0)' {
        $led = [ordered]@{ lastConnectOk = $true; lastCopied = 0; pendingCount = 0; lastError = '' }
        Assert-Null (Get-PoolStorageHealthWarning -Ledger $led) 'caught up -> no noise'
    }
}


Describe 'Remove-PoolStorageTree (retry-tolerant recursive delete)' {
    BeforeAll { $script:RmTreeBase = New-YurunaTestTempDir -Prefix 'yrn-rmtree' }
    AfterAll { Remove-YurunaTestTempDir $script:RmTreeBase }
    It 'deletes a nested tree and reports success' {
        $root = Join-Path $script:RmTreeBase 'nested'
        try {
            $leaf = Join-Path $root 'a/b/c'
            $null = New-Item -ItemType Directory -Force -Path $leaf
            Set-Content (Join-Path $leaf 'f.txt') 'x'
            Assert-True (Remove-PoolStorageTree -Path $root -Confirm:$false) 'deep tree deleted'
            Assert-True (-not (Test-Path -LiteralPath $root)) 'root is gone'
        } finally { Remove-YurunaTestTempDir $root }
    }
    It 'deletes a wide tree without a per-item Remove-Item and leaves linked targets alone' {
        $root = Join-Path $script:RmTreeBase 'wide'
        $outside = Join-Path $script:RmTreeBase 'outside'
        try {
            foreach ($h in 1..4) {
                foreach ($c in 1..6) {
                    $leaf = Join-Path $root "hosts/h$h/cycles/c$c"
                    $null = New-Item -ItemType Directory -Force -Path $leaf
                    foreach ($f in 1..3) { Set-Content -LiteralPath (Join-Path $leaf "f$f.txt") -Value 'x' }
                }
            }
            $null = New-Item -ItemType Directory -Force -Path $outside
            Set-Content -LiteralPath (Join-Path $outside 'keep.txt') -Value 'outside data'
            $linkType = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
            $null = New-Item -ItemType $linkType -Path (Join-Path $root 'hosts/h1/linked') -Target $outside
            $null = New-Item -ItemType $linkType -Path (Join-Path $root 'top-link') -Target $outside
            # Remove-Item spends several round trips per file on a share; the fast pass must not need it.
            Mock Remove-Item -ModuleName Test.PoolStorage { throw 'per-item Remove-Item used' }
            Assert-True (Remove-PoolStorageTree -Path $root -Confirm:$false -WarningAction SilentlyContinue) 'wide tree deleted'
            Assert-True (-not (Test-Path -LiteralPath $root)) 'root is gone'
            Assert-True (Test-Path -LiteralPath (Join-Path $outside 'keep.txt')) 'a linked target keeps its files'
            Should -Invoke Remove-Item -ModuleName Test.PoolStorage -Times 0 -Exactly
        } finally {
            Remove-YurunaTestTempDir $root
            Remove-YurunaTestTempDir $outside
        }
    }
    It 'starts the retry budget after the first pass, however long that pass took' {
        $root = Join-Path $script:RmTreeBase 'slow-first-pass'
        try {
            $null = New-Item -ItemType Directory -Force -Path (Join-Path $root 'a')
            Set-Content -LiteralPath (Join-Path $root 'a/f.txt') -Value 'x'
            # A first pass that outlasts the budget and leaves the tree for the retry.
            Mock Remove-PoolStorageTreeFast -ModuleName Test.PoolStorage { Start-Sleep -Milliseconds 1500 }
            Assert-True (Remove-PoolStorageTree -Path $root -BudgetSeconds 1 -DelayMs 100 -Confirm:$false) 'the retry still runs'
            Assert-True (-not (Test-Path -LiteralPath $root)) 'root is gone'
        } finally { Remove-YurunaTestTempDir $root }
    }
    It 'treats an already-absent path as success (idempotent)' {
        $gone = Join-Path $script:RmTreeBase 'absent'
        Assert-True (Remove-PoolStorageTree -Path $gone -Confirm:$false) 'missing path -> true'
    }
    It 'gives up on its budget and returns false rather than throwing' {
        # The tree has to fail to delete the same way on every retry, which is the
        # branch that must surface as a warning + $false instead of a terminating
        # error. What makes a delete fail is platform-specific: Windows enforces the
        # share mode of an open handle, while POSIX unlinks a file that still has
        # open handles and instead refuses when the CONTAINING directory is not
        # writable -- so an open handle alone leaves the tree deletable here.
        $root = Join-Path $script:RmTreeBase 'held'
        $hold = Join-Path $root 'held'
        $null = New-Item -ItemType Directory -Force -Path $hold
        $held = Join-Path $hold 'locked.bin'
        $fs   = $null
        if ($IsWindows) {
            $fs = [System.IO.File]::Open($held, 'CreateNew', 'Write', 'None')
        } else {
            Set-Content -LiteralPath $held -Value 'x'
            & chmod 'a-w' $hold
        }
        try {
            $r = Remove-PoolStorageTree -Path $root -BudgetSeconds 1 -DelayMs 100 -Confirm:$false -WarningAction SilentlyContinue
            Assert-True (-not $r) 'undeletable tree -> false'
            Assert-True (Test-Path -LiteralPath $root) 'the tree survives'
        } finally {
            if ($fs) { $fs.Dispose() }
            if (-not $IsWindows) { & chmod 'u+w' $hold }
            Remove-YurunaTestTempDir $root
        }
    }
    It 'honors -WhatIf' {
        $root = Join-Path $script:RmTreeBase 'whatif'
        try {
            $null = New-Item -ItemType Directory -Force -Path $root
            $null = Remove-PoolStorageTree -Path $root -WhatIf
            Assert-True (Test-Path -LiteralPath $root) '-WhatIf deletes nothing'
        } finally { Remove-YurunaTestTempDir $root }
    }
}

Describe 'Test-PoolStorageRoutableAddress' {
    It 'accepts a routable LAN address' {
        Assert-True (Test-PoolStorageRoutableAddress -Address '192.168.7.20')
    }
    It 'accepts the UTM shared-NAT gateway' {
        Assert-True (Test-PoolStorageRoutableAddress -Address '192.168.64.1')
    }
    It 'rejects loopback' {
        # What a local-lab hosts-file alias resolves to on the host. Baking it
        # into a guest sends the guest to its OWN loopback: cifs_mount -111.
        Assert-Equal $false (Test-PoolStorageRoutableAddress -Address '127.0.0.1')
    }
    It 'rejects the whole 127/8 block, not just 127.0.0.1' {
        Assert-Equal $false (Test-PoolStorageRoutableAddress -Address '127.1.2.3')
    }
    It 'rejects link-local' {
        Assert-Equal $false (Test-PoolStorageRoutableAddress -Address '169.254.10.5')
    }
    It 'rejects empty and unparseable input' {
        Assert-Equal $false (Test-PoolStorageRoutableAddress -Address '')
        Assert-Equal $false (Test-PoolStorageRoutableAddress -Address 'ypool-nas')
    }
}

Describe 'Select-PoolStorageSeedAddress' {
    It 'keeps a routable resolved address (a real NAS) and ignores the fallback' {
        Assert-Equal '10.0.0.9' (Select-PoolStorageSeedAddress -ResolvedAddress '10.0.0.9' -GuestReachableAddress '192.168.64.1')
    }
    It 'substitutes the guest-reachable host address when the name resolved to loopback' {
        Assert-Equal '192.168.64.1' (Select-PoolStorageSeedAddress -ResolvedAddress '127.0.0.1' -GuestReachableAddress '192.168.64.1')
    }
    It 'substitutes when the name resolved to link-local' {
        Assert-Equal '192.168.7.20' (Select-PoolStorageSeedAddress -ResolvedAddress '169.254.3.4' -GuestReachableAddress '192.168.7.20')
    }
    It 'returns empty when neither address is usable, so the guest falls back to name resolution' {
        Assert-Equal '' (Select-PoolStorageSeedAddress -ResolvedAddress '127.0.0.1' -GuestReachableAddress '')
    }
    It 'never returns a loopback fallback either' {
        # Both ends of the channel must apply the same rule; a fallback that is
        # itself loopback is no better than the value it replaces.
        Assert-Equal '' (Select-PoolStorageSeedAddress -ResolvedAddress '127.0.0.1' -GuestReachableAddress '127.0.0.1')
    }
    It 'uses the fallback when the name did not resolve at all' {
        Assert-Equal '192.168.64.1' (Select-PoolStorageSeedAddress -ResolvedAddress '' -GuestReachableAddress '192.168.64.1')
    }
}

Describe 'Test-PoolStorageWriteProbe (a mount-table entry is not proof the mount works)' {
    It 'passes on a writable directory and leaves nothing behind' {
        $dir = New-YurunaTestTempDir -Prefix 'yrn-probe'
        try {
            $before = @(Get-ChildItem -LiteralPath $dir -Force).Count
            $r = Test-PoolStorageWriteProbe -Path $dir
            Assert-True $r.Ok "writable dir probes OK (error: $($r.Error))"
            Assert-Equal '' "$($r.Error)" -Because 'no error text on success'
            # The probe file must not survive: this share is replicated, so litter
            # from a health check would be copied around the pool.
            Assert-Equal $before @(Get-ChildItem -LiteralPath $dir -Force).Count -Because 'probe file removed'
        } finally { Remove-YurunaTestTempDir $dir }
    }
    It 'fails, with a reason, when the mount point is not there' {
        # The shape a dead mount leaves once its point is gone; also the shape a
        # never-created localPath has.
        $base = New-YurunaTestTempDir -Prefix 'yrn-probe-absent'
        try {
            $r = Test-PoolStorageWriteProbe -Path (Join-Path $base 'mount')
            Assert-True (-not $r.Ok) 'an absent mount point is not usable'
            Assert-True ([bool]"$($r.Error)") 'carries a reason the caller can surface'
        } finally { Remove-YurunaTestTempDir $base }
    }
    It 'reports a blank path rather than probing the current directory' {
        foreach ($bad in @('', '   ')) {
            $r = Test-PoolStorageWriteProbe -Path $bad
            Assert-True (-not $r.Ok) "blank path rejected: [$bad]"
        }
    }
    It 'treats an unresponsive share as unusable rather than waiting on it' {
        Mock Invoke-PoolStorageBoundedScript -ModuleName Test.PoolStorage { @{ TimedOut = $true; ExitCode = 124; Stdout = ''; Stderr = '' } }
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $result = Test-PoolStorageWriteProbe -Path $TestDrive -TimeoutSeconds 1
        Assert-False $result.Ok 'a timed out write probe is unusable'
        Assert-True ($timer.Elapsed.TotalSeconds -lt 2) 'timeout classification itself must return promptly'
        Should -Invoke Invoke-PoolStorageBoundedScript -ModuleName Test.PoolStorage -Times 1 -Exactly
    }
}
