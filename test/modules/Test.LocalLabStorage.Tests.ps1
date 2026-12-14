<#PSScriptInfo
.VERSION 2026.12.13
.GUID 42dda961-f475-4e81-85a3-3bc00118dd2d
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test lab storage smb share pester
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
    Pester coverage for the pure (no-I/O) parts of Test.LocalLabStorage.psm1:
    the default backing root, the tier descriptor, the parent access needed by local shares,
    the generated Samba config, the smb.conf include edit, and the
    BackConnectionHostNames merge. The OS calls (accounts, shares, registry,
    mount) are integration-verified, since they mutate the host.
#>

BeforeAll {
$here       = Split-Path -Parent $PSCommandPath
$modulePath = Join-Path $here 'Test.LocalLabStorage.psm1'
Import-Module $modulePath -Force -DisableNameChecking -ErrorAction SilentlyContinue

# Helpers sit at file scope, above the first Describe: a Describe body runs during
# the discovery pass and everything it declares is discarded before the first It,
# so a helper defined inside one surfaces as CommandNotFoundException.
Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

function Get-TestTier {
    param([string]$Platform = 'linux', [string]$Root = '/srv/yuruna', [string]$DriveLetter = 'y:')
    New-LocalLabStorageTier -Kind 'pool' -Root $Root -Account 'yuruna-pool' -Server 'ypool-nas' `
        -FolderName 'yuruna.pool' -ShareName 'yuruna.pool' -Platform $Platform -DriveLetter $DriveLetter
}

}

Describe 'Get-LocalLabStorageDefaultRoot' {
    It 'places new local lab storage within the selected checkout' {
        $checkout = Join-Path $TestDrive 'an-operator-checkout'
        Get-LocalLabStorageDefaultRoot -RepoRoot $checkout | Should -BeExactly (Join-Path $checkout 'host-data/lab-storage')
        Test-Path -LiteralPath $checkout | Should -BeFalse -Because 'the default lookup does not create directories'
    }
    It 'keeps the default <Kind> share inside its lab folder' -ForEach @(
        @{ Kind = 'pool' }
        @{ Kind = 'stash' }
        @{ Kind = 'images' }
    ) {
        $checkout = Join-Path $TestDrive 'host checkout'
        $root = Get-LocalLabStorageDefaultRoot -RepoRoot $checkout
        $tier = New-LocalLabStorageTier -Kind $Kind -Root $root -LabFolder 'syzygy/example' `
            -Account "yuruna-$Kind" -Server "$Kind-server" -FolderName "yuruna.$Kind" -ShareName "yuruna.$Kind" `
            -Platform (Get-LocalLabStoragePlatform) -DriveLetter 'w:'
        $expected = Join-Path -Path $root -ChildPath 'syzygy' -AdditionalChildPath @('example', "yuruna.$Kind")
        $tier.FolderPath | Should -BeExactly $expected
        $tier.ShareName | Should -BeExactly "yuruna.$Kind"
        $tier.Account | Should -BeExactly "yuruna-$Kind"
    }
}

Describe 'Get-LocalLabStorageSharePath' {
    It 'explains why the Linux share inventory needs sudo' {
        Mock Invoke-YurunaSudo -ModuleName Test.LocalLabStorage { @{ ExitCode = 0; Output = "[pool]`npath = /srv/pool" } }
        Get-LocalLabStorageSharePath -ShareName pool -Platform linux | Should -Be '/srv/pool'
        Should -Invoke Invoke-YurunaSudo -ModuleName Test.LocalLabStorage -Times 1 -Exactly -ParameterFilter {
            ($Argument -join ' ') -eq 'testparm -s' -and $Reason -match 'list the SMB shares'
        }
    }
}

Describe 'New-LocalLabStorageTier' {
    It 'places the <Platform> backing folder under LabFolder while retaining the share and account' -ForEach @(
        @{ Platform = 'macos'; Root = '/Users/Shared/yuruna'; LabFolder = 'syzygy/macos'; Folder = '/Users/Shared/yuruna/syzygy/macos/yuruna.pool'; Share = '//ypool-nas/yuruna.pool' }
        @{ Platform = 'linux'; Root = '/srv/yuruna'; LabFolder = 'syzygy/ubuntu'; Folder = '/srv/yuruna/syzygy/ubuntu/yuruna.pool'; Share = '//ypool-nas/yuruna.pool' }
        @{ Platform = 'windows'; Root = 'D:\Shares\yuruna'; LabFolder = 'syzygy/windows'; Folder = 'D:\Shares\yuruna\syzygy\windows\yuruna.pool'; Share = '\\ypool-nas\yuruna.pool' }
    ) {
        $tier = New-LocalLabStorageTier -Kind pool -Root $Root -LabFolder $LabFolder -Account 'yuruna-pool' -Server 'ypool-nas' `
            -FolderName 'yuruna.pool' -ShareName 'yuruna.pool' -Platform $Platform -DriveLetter 'y:'
        $tier.FolderPath | Should -BeExactly $Folder
        $tier.NetworkPath | Should -BeExactly $Share
        $tier.Account | Should -BeExactly 'yuruna-pool'
    }
    It 'composes the unix folder, share, and mount paths' {
        $t = Get-TestTier -Platform 'linux'
        Assert-Equal '/srv/yuruna/yuruna.pool' $t.FolderPath
        Assert-Equal '//ypool-nas/yuruna.pool' $t.NetworkPath
        Assert-Equal '/mnt/ypool-nas' $t.LocalPath
    }
    It 'composes the macOS mount point under the operator home' {
        $t = Get-TestTier -Platform 'macos' -Root '/Users/Shared/yuruna'
        Assert-Equal '/Users/Shared/yuruna/yuruna.pool' $t.FolderPath
        Assert-Equal '~/.yuruna/mounts/pool/ypool-nas' $t.LocalPath
    }
    It 'composes Windows paths with backslashes regardless of the running host' {
        # Join-Path would use the RUNNING platform's separator, so a Windows tier
        # evaluated on macOS/Linux would carry forward slashes into the config.
        $t = Get-TestTier -Platform 'windows' -Root 'D:\Shares\yuruna'
        Assert-Equal 'D:\Shares\yuruna\yuruna.pool' $t.FolderPath
        Assert-Equal '\\ypool-nas\yuruna.pool' $t.NetworkPath
        Assert-Equal 'y:' $t.LocalPath
    }
    It 'strips a trailing separator from the root' {
        $t = Get-TestTier -Platform 'linux' -Root '/srv/yuruna/'
        Assert-Equal '/srv/yuruna/yuruna.pool' $t.FolderPath
    }
    It 'namespaces the vault key so the credential never auto-generates' {
        Assert-Equal 'smb.yuruna-pool' (Get-TestTier).VaultKey
    }
    It 'maps the kind onto the test.config.yml key prefix' {
        Assert-Equal 'poolStorage' (Get-TestTier).ConfigPrefix
        $stash = New-LocalLabStorageTier -Kind 'stash' -Root '/srv/yuruna' -Account 'yuruna-stash' `
            -Server 'ystash-nas' -FolderName 'yuruna.stash' -ShareName 'yuruna.stash' -Platform 'linux'
        Assert-Equal 'stashStorage' $stash.ConfigPrefix
    }
}

Describe 'Set-LocalLabStorageFolderAccess' {
    BeforeEach {
        $parent = Join-Path $TestDrive 'private parent'
        $folder = Join-Path -Path $parent -ChildPath 'checkout' -AdditionalChildPath @('lab', 'yuruna.pool')
        $null = New-Item -Path $folder -ItemType Directory -Force
        $script:restrictedParent = (Resolve-YurunaCanonicalPath -Path $parent).Path
        $script:tier = [pscustomobject]@{ Account = 'yuruna-pool'; FolderPath = $folder }
        $script:storagePlatform = 'linux'
        $script:searchGranted = $false
        $script:refuseSearchGrant = $false
        $script:localStorageCalls = [Collections.Generic.List[string]]::new()
        Mock -ModuleName Test.LocalLabStorage Get-LocalLabStoragePlatform { $script:storagePlatform }
        Mock -ModuleName Test.LocalLabStorage Invoke-LocalLabStorageNative {
            $script:localStorageCalls.Add(($ArgumentList -join '|'))
            if ($ArgumentList[0] -eq '-u' -and $ArgumentList[-1] -eq $script:restrictedParent -and -not $script:searchGranted) {
                return @{ ExitCode = 1 }
            }
            if ($ArgumentList[0] -in 'setfacl', 'chmod' -and $ArgumentList[-1] -eq $script:restrictedParent) {
                $script:searchGranted = -not $script:refuseSearchGrant
            }
            return @{ ExitCode = 0 }
        }
    }

    It 'grants only search access on the inaccessible ancestor on <Platform>' -ForEach @(
        @{ Platform = 'linux'; Command = 'setfacl|-m|u:yuruna-pool:--x' }
        @{ Platform = 'macos'; Command = 'chmod|+a|user:yuruna-pool allow search' }
    ) {
        $script:storagePlatform = $Platform
        Set-LocalLabStorageFolderAccess -Tier $script:tier -GrantParentSearch -Confirm:$false | Should -BeTrue
        $expected = "$Command|$script:restrictedParent"
        @($script:localStorageCalls | Where-Object { $_ -match 'setfacl|allow search\|' -and $_ -notlike '*file_inherit*' }) | Should -BeExactly @($expected)
        @($script:localStorageCalls -like "-u|yuruna-pool|test|-x|$script:restrictedParent") | Should -HaveCount 2
    }

    It 'does not replace an existing effective search grant' {
        $script:searchGranted = $true
        Set-LocalLabStorageFolderAccess -Tier $script:tier -GrantParentSearch -Confirm:$false | Should -BeTrue
        @($script:localStorageCalls -like 'setfacl|*') | Should -HaveCount 0
    }

    It 'reports the blocked ancestor and account when a search grant does not take effect' {
        $script:refuseSearchGrant = $true
        { Set-LocalLabStorageFolderAccess -Tier $script:tier -GrantParentSearch -Confirm:$false } |
            Should -Throw "*yuruna-pool*cannot traverse*private parent*"
        @($script:localStorageCalls -like 'chgrp|*') | Should -HaveCount 0
    }

    It 'leaves parent access for an independently configured root alone' {
        Set-LocalLabStorageFolderAccess -Tier $script:tier -Confirm:$false | Should -BeTrue
        @($script:localStorageCalls -like '-u|*') | Should -HaveCount 0
    }

    It 'does not grant a storage account access to the private state directory' {
        $script:canonicalShare = (Resolve-YurunaCanonicalPath -Path $script:tier.FolderPath).Path
        Mock -ModuleName Test.LocalLabStorage Resolve-YurunaCanonicalPath {
            [pscustomobject]@{ Resolved = $true; Path = $script:canonicalShare }
        }
        Mock -ModuleName Test.LocalLabStorage Resolve-YurunaCanonicalPath {
            [pscustomobject]@{ Resolved = $true; Path = $script:restrictedParent }
        } -ParameterFilter { $Path -eq (Join-Path $HOME '.yuruna') }
        { Set-LocalLabStorageFolderAccess -Tier $script:tier -GrantParentSearch -Confirm:$false } |
            Should -Throw '*cannot traverse the private state directory*'
        @($script:localStorageCalls -like 'setfacl|*') | Should -HaveCount 0
    }

    It 'keeps Windows storage access confined to the published directory' {
        $script:storagePlatform = 'windows'
        Set-LocalLabStorageFolderAccess -Tier $script:tier -GrantParentSearch -Confirm:$false | Should -BeTrue
        $script:localStorageCalls | Should -BeExactly @("$($script:tier.FolderPath)|/grant|yuruna-pool:(OI)(CI)M")
    }
}

Describe 'Set-LocalLabStorageConfigValue for a namespaced lab' {
    It 'persists the namespace and local parent, preserving the project URL and the existing move setting' {
        Import-Module powershell-yaml
        $cfg = Join-Path $TestDrive 'local-storage.yml'
        @'
projectUrl: file:///Users/operator/independent-project
networkStorage:
  labFolder: syzygy/previous
  labStorageRoot: /previous
  moveLogsToPoolStorage: true
  poolStorageMountPoint: /mnt/operator-pool
'@ | Set-Content -LiteralPath $cfg
        $original = [IO.File]::ReadAllText($cfg)
        $messages = @()
        $tier = Get-TestTier
        $result = @(Set-LocalLabStorageConfigValue -ConfigPath $cfg -Tier @($tier) -LabFolder 'syzygy/ubuntu' `
            -LabStorageRoot '/srv/yuruna' -Confirm:$false -WarningVariable messages 3>$null)
        $result[-1] | Should -BeTrue
        $doc = Get-Content -LiteralPath $cfg -Raw | ConvertFrom-Yaml -Ordered
        $doc.projectUrl | Should -BeExactly 'file:///Users/operator/independent-project'
        $doc.networkStorage.labFolder | Should -BeExactly 'syzygy/ubuntu'
        $doc.networkStorage.labStorageRoot | Should -BeExactly '/srv/yuruna'
        $doc.networkStorage.moveLogsToPoolStorage | Should -BeTrue
        $doc.networkStorage.poolStorageMountPoint | Should -BeExactly '/mnt/operator-pool'
        ($messages -join "`n") | Should -Match 'networkStorage\.labFolder: syzygy/previous -> syzygy/ubuntu'
        ($messages -join "`n") | Should -Match 'networkStorage\.labStorageRoot: /previous -> /srv/yuruna'
        $history = @(Get-ChildItem -LiteralPath "$cfg.previous" -Filter '*-lab-storage.yml' -File)
        $history.Count | Should -Be 1
        [IO.File]::ReadAllText($history[0].FullName) | Should -BeExactly $original
    }
}

Describe 'Local lab redefinition selects which prior data reaches New-Lab' {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot 'Test.PoolStorage.psm1') -DisableNameChecking
        $path = Join-Path $PSScriptRoot '../lab/New-LocalLabStorage.ps1'
        $ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
        # Exercise the entry point's provisioning step without changing host accounts or shares.
        $definition = $ast.Find({
            param($node)
            $node -is [Management.Automation.Language.TryStatementAst] -and $node.Body.Extent.Text.Contains('& $newLab')
        }, $true)
        $script:LocalRedefinition = [scriptblock]::Create($definition.Extent.Text)

        function Get-LocalRedefinitionPlan {
            [CmdletBinding()]
            param([string]$Source, [switch]$AcceptCopy, [switch]$Remote, [switch]$FailProvisioning)

            $folder = 'labs/new'
            $platform = Get-LocalLabStoragePlatform
            $tier = New-LocalLabStorageTier -Kind 'pool' -Root $TestDrive -LabFolder $folder `
                -Account 'yuruna-pool' -Server 'ypool-nas' -FolderName 'yuruna.pool' -ShareName 'yuruna.pool' `
                -Platform $platform -DriveLetter 'y:'
            $previous = [pscustomobject]@{ LocalPath = $Source; NetworkPath = '//previous/work/yuruna.pool' }
            $fixture = @{
                priorMounts = [Collections.Generic.List[object]]::new()
                copyMounts = [Collections.Generic.List[object]]::new()
                copyParameters = @{}
                copyApproved = [bool]$AcceptCopy
                expectedPreviousPath = $(if ($Remote) { $previous.NetworkPath } else { $Source })
                tiers = @($tier)
                samePath = [StringComparison]::Ordinal
                previousStorage = @{ pool = @{ Config = $previous; ServedPath = $(if (-not $Remote) { $Source }) } }
                LabName = 'fixture'
                LabFolder = $folder
                storageRoot = $tier.StorageRoot
                PoolAccount = 'yuruna-pool'
                StashAccount = 'yuruna-stash'
                LASTEXITCODE = 0
                provisioningFailed = [bool]$FailProvisioning
                newLab = {
                    [CmdletBinding()]
                    param([string]$Name, [string]$Root, [string[]]$User, [string]$CopyPoolFrom, [string]$CopyStashFrom, [switch]$SyzygyStorage)

                    if ($provisioningFailed) { throw 'Fixture could not prepare the selected folder.' }
                    $SyzygyStorage | Should -BeTrue
                    [pscustomobject]@{ CopyParameters = $PSBoundParameters; PriorMounts = $priorMounts }
                }
            }
            foreach ($entry in $fixture.GetEnumerator()) { Set-Variable -Name $entry.Key -Value $entry.Value }
            function Confirm-YurunaLabStorageCopy {
                param([string]$Source, [string]$PreviousPath, [string]$Destination)
                $PreviousPath | Should -BeExactly $expectedPreviousPath
                $Destination | Should -BeExactly $tier.FolderPath
                return ($copyApproved -and (Test-Path -LiteralPath $Source -PathType Container))
            }

            . $script:LocalRedefinition
        }
    }

    BeforeEach {
        $script:localRedefinitionSource = Join-Path $TestDrive "previous-$([guid]::NewGuid().ToString('N'))"
        Mock Test-PoolStorageMountEntry { $false }
        Mock Connect-YurunaPoolStorage { $false }
        Mock Get-PoolStorageLastMountError { 'Previous share is unavailable.' }
    }

    It 'passes a <PriorData> previous directory to New-Lab only with consent' -ForEach @(
        @{ PriorData = 'missing'; Exists = $false; AcceptCopy = $true; CopyExpected = $false }
        @{ PriorData = 'declined'; Exists = $true; AcceptCopy = $false; CopyExpected = $false }
        @{ PriorData = 'accepted'; Exists = $true; AcceptCopy = $true; CopyExpected = $true }
    ) {
        if ($Exists) { $null = New-Item -ItemType Directory -Path $script:localRedefinitionSource }
        $plan = Get-LocalRedefinitionPlan -Source $script:localRedefinitionSource -AcceptCopy:$AcceptCopy
        $plan.CopyParameters.ContainsKey('CopyPoolFrom') | Should -Be $CopyExpected
        if ($CopyExpected) { $plan.CopyParameters.CopyPoolFrom | Should -BeExactly $script:localRedefinitionSource }
        $plan.PriorMounts | Should -HaveCount 1
    }

    It 'continues toward local provisioning when the previous NAS share cannot be mounted' {
        $plan = Get-LocalRedefinitionPlan -Source $script:localRedefinitionSource -Remote -WarningVariable messages 3>$null
        $messages -join ' ' | Should -BeLike '*previous*//previous/work/yuruna.pool*Previous share is unavailable.*'
        $plan.CopyParameters.ContainsKey('CopyPoolFrom') | Should -BeFalse
        $plan.PriorMounts | Should -HaveCount 1
    }

    It 'releases a declined NAS source only when setup opened its mount (already mounted: <AlreadyMounted>)' -ForEach @(
        @{ AlreadyMounted = $false; ReleaseCount = 1 }
        @{ AlreadyMounted = $true; ReleaseCount = 0 }
    ) {
        $script:previousNasMountPresent = $AlreadyMounted
        $null = New-Item -ItemType Directory -Path $script:localRedefinitionSource
        Mock Test-PoolStorageMountEntry { $script:previousNasMountPresent }
        Mock Connect-YurunaPoolStorage { $script:previousNasMountPresent = $true; $true }
        Mock Dismount-PoolStorageShare { @{ Ok = $true } }
        $plan = Get-LocalRedefinitionPlan -Source $script:localRedefinitionSource -Remote
        $plan.CopyParameters.ContainsKey('CopyPoolFrom') | Should -BeFalse
        $plan.PriorMounts | Should -HaveCount 1
        Should -Invoke Connect-YurunaPoolStorage -Exactly -Times $ReleaseCount -ParameterFilter { $Temporary }
        Should -Invoke Dismount-PoolStorageShare -Exactly -Times $ReleaseCount -ParameterFilter {
            $MountPoint -eq $script:localRedefinitionSource
        }
    }

    It 'releases the setup-owned source mount when an approved copy fails during provisioning' {
        $script:previousNasMountPresent = $false
        $null = New-Item -ItemType Directory -Path $script:localRedefinitionSource
        Mock Test-PoolStorageMountEntry { $script:previousNasMountPresent }
        Mock Connect-YurunaPoolStorage { $script:previousNasMountPresent = $true; $true }
        Mock Dismount-PoolStorageShare { @{ Ok = $true } }
        { Get-LocalRedefinitionPlan -Source $script:localRedefinitionSource -Remote -AcceptCopy -FailProvisioning } |
            Should -Throw -ExpectedMessage 'Fixture could not prepare the selected folder.'
        Should -Invoke Dismount-PoolStorageShare -Exactly -Times 1 -ParameterFilter { $MountPoint -eq $script:localRedefinitionSource }
    }

    It 'can copy an approved source when a read-only previous NAS mount remains after the write check' {
        $script:previousNasMountPresent = $false
        $null = New-Item -ItemType Directory -Path $script:localRedefinitionSource
        Mock Test-PoolStorageMountEntry { $script:previousNasMountPresent }
        Mock Connect-YurunaPoolStorage { $script:previousNasMountPresent = $true; $false }
        Mock Dismount-PoolStorageShare { @{ Ok = $true } }
        $plan = Get-LocalRedefinitionPlan -Source $script:localRedefinitionSource -Remote -AcceptCopy
        $plan.CopyParameters.CopyPoolFrom | Should -BeExactly $script:localRedefinitionSource
        Should -Invoke Dismount-PoolStorageShare -Exactly -Times 1 -ParameterFilter { $MountPoint -eq $script:localRedefinitionSource }
    }
}

Describe 'New-LocalLabStorageShare preview' {
    It 'previews the server without elevated discovery' {
        # Linux checks packages with an unelevated dpkg-query first. Report
        # them missing so the preview reaches the install decision.
        Mock -ModuleName Test.LocalLabStorage Invoke-LocalLabStorageNative { [pscustomobject]@{ ExitCode = 1; Output = '' } }
        Mock -ModuleName Test.LocalLabStorage Invoke-LocalLabStorageNative { throw 'A preview cannot require sudo.' } -ParameterFilter { $FilePath -eq 'sudo' }
        Enable-LocalLabStorageServer -WhatIf | Should -BeIn @('present', 'whatif')
        Should -Invoke -ModuleName Test.LocalLabStorage Invoke-LocalLabStorageNative -Times 0 -Exactly -ParameterFilter { $FilePath -eq 'sudo' }
    }
    It 'plans the local share without looking up the native macOS share table' {
        Mock -ModuleName Test.LocalLabStorage Get-LocalLabStorageMacShareListing { throw 'A preview cannot require sudo.' }
        $result = New-LocalLabStorageShare -Tier @((Get-TestTier)) -WhatIf
        $result['yuruna.pool'] | Should -BeExactly 'whatif'
        Should -Invoke -ModuleName Test.LocalLabStorage Get-LocalLabStorageMacShareListing -Times 0 -Exactly
    }
}

Describe 'Get-LocalLabStorageSambaConfig' {
    It 'scopes each share to its own account' {
        $text = Get-LocalLabStorageSambaConfig -Tier @((Get-TestTier))
        Assert-Match '(?m)^\[yuruna\.pool\]$' $text
        Assert-Match '(?m)^\s+path = /srv/yuruna/yuruna\.pool$' $text
        Assert-Match '(?m)^\s+valid users = yuruna-pool$' $text
    }
    It 'refuses guest access and read-only mode' {
        $text = Get-LocalLabStorageSambaConfig -Tier @((Get-TestTier))
        Assert-Match '(?m)^\s+guest ok = no$' $text
        Assert-Match '(?m)^\s+read only = no$' $text
    }
    It 'emits one section per tier' {
        $stash = New-LocalLabStorageTier -Kind 'stash' -Root '/srv/yuruna' -Account 'yuruna-stash' `
            -Server 'ystash-nas' -FolderName 'yuruna.stash' -ShareName 'yuruna.stash' -Platform 'linux'
        $text = Get-LocalLabStorageSambaConfig -Tier @((Get-TestTier), $stash)
        Assert-Equal 2 (@([regex]::Matches($text, '(?m)^\[')).Count)
    }
}

Describe 'Add-LocalLabStorageSambaInclude' {
    It 'appends the include line to a config that lacks it' {
        $out = Add-LocalLabStorageSambaInclude -Content "[global]`n   workgroup = WORKGROUP`n" -IncludePath '/etc/samba/yuruna.conf'
        Assert-Match '(?m)^include = /etc/samba/yuruna\.conf$' $out
    }
    It 'returns null when the include is already present, so nothing is rewritten' {
        $existing = "[global]`n   workgroup = WORKGROUP`ninclude = /etc/samba/yuruna.conf`n"
        Assert-Null (Add-LocalLabStorageSambaInclude -Content $existing -IncludePath '/etc/samba/yuruna.conf')
    }
    It 'recognizes an existing include written with different spacing' {
        $existing = "[global]`n   include   =   /etc/samba/yuruna.conf`n"
        Assert-Null (Add-LocalLabStorageSambaInclude -Content $existing -IncludePath '/etc/samba/yuruna.conf')
    }
    It 'handles an empty or missing smb.conf' {
        $out = Add-LocalLabStorageSambaInclude -Content '' -IncludePath '/etc/samba/yuruna.conf'
        Assert-Match '(?m)^include = /etc/samba/yuruna\.conf$' $out
    }
    It 'does not glue the include onto an unterminated last line' {
        $out = Add-LocalLabStorageSambaInclude -Content '[global]' -IncludePath '/etc/samba/yuruna.conf'
        Assert-Match '(?m)^\[global\]$' $out
    }
}

Describe 'Merge-LocalLabStorageBackConnectionName' {
    It 'adds the wanted names to an unset value' {
        $m = Merge-LocalLabStorageBackConnectionName -Existing @() -Wanted @('ypool-nas', 'ystash-nas')
        Assert-Equal 2 $m.Count
        Assert-Equal 'ypool-nas' $m[0]
    }
    It 'returns null when every name is already registered, so nothing is written' {
        Assert-Null (Merge-LocalLabStorageBackConnectionName -Existing @('ypool-nas', 'ystash-nas') -Wanted @('ypool-nas'))
    }
    It 'preserves entries another product registered' {
        $m = Merge-LocalLabStorageBackConnectionName -Existing @('sharepoint.local') -Wanted @('ypool-nas')
        Assert-Equal 2 $m.Count
        Assert-Equal 'sharepoint.local' $m[0]
        Assert-Equal 'ypool-nas' $m[1]
    }
    It 'matches existing entries case-insensitively' {
        Assert-Null (Merge-LocalLabStorageBackConnectionName -Existing @('YPOOL-NAS') -Wanted @('ypool-nas'))
    }
    It 'ignores blank entries left in the value' {
        $m = Merge-LocalLabStorageBackConnectionName -Existing @('', '  ') -Wanted @('ypool-nas')
        Assert-Equal 1 $m.Count
    }
}

Describe 'Remove-LocalLabStorageSambaInclude' {
    It 'drops the include line this module added' {
        $existing = "[global]`n   workgroup = WORKGROUP`n`n# Yuruna local lab storage shares.`ninclude = /etc/samba/yuruna.conf`n"
        $out = Remove-LocalLabStorageSambaInclude -Content $existing -IncludePath '/etc/samba/yuruna.conf'
        Assert-Match '(?m)^\[global\]$' $out
        if ($out -match 'yuruna\.conf') { throw "Expected the include to be gone, got [$out]." }
    }
    It 'returns null when there is no such include, so nothing is rewritten' {
        Assert-Null (Remove-LocalLabStorageSambaInclude -Content "[global]`n" -IncludePath '/etc/samba/yuruna.conf')
    }
    It 'recognizes an include written with different spacing' {
        $out = Remove-LocalLabStorageSambaInclude -Content "[global]`n   include   =   /etc/samba/yuruna.conf`n" -IncludePath '/etc/samba/yuruna.conf'
        if ($out -match 'yuruna\.conf') { throw "Expected the re-spaced include to be removed, got [$out]." }
    }
    It "preserves another product's include" {
        $existing = "[global]`ninclude = /etc/samba/other.conf`ninclude = /etc/samba/yuruna.conf`n"
        $out = Remove-LocalLabStorageSambaInclude -Content $existing -IncludePath '/etc/samba/yuruna.conf'
        Assert-Match '(?m)^include = /etc/samba/other\.conf$' $out
    }
    It 'round-trips with the adder without accumulating blank lines' {
        # The adder appends a blank separator before its comment; a teardown that
        # left it behind would grow smb.conf by one line per convert/rebuild cycle.
        $base  = "[global]`n   workgroup = WORKGROUP`n"
        $added = Add-LocalLabStorageSambaInclude -Content $base -IncludePath '/etc/samba/yuruna.conf'
        $back  = Remove-LocalLabStorageSambaInclude -Content $added -IncludePath '/etc/samba/yuruna.conf'
        Assert-Equal $base.TrimEnd("`n") $back.TrimEnd("`n")
    }
    It 'handles an empty smb.conf' {
        Assert-Null (Remove-LocalLabStorageSambaInclude -Content '' -IncludePath '/etc/samba/yuruna.conf')
    }
}

Describe 'Remove-LocalLabStorageBackConnectionName' {
    It 'drops the named aliases' {
        $k = Remove-LocalLabStorageBackConnectionName -Existing @('ypool-nas', 'ystash-nas') -Unwanted @('ypool-nas', 'ystash-nas')
        Assert-True ($k -is [array]) 'empty changed result must remain distinct from null'
        Assert-Equal 0 $k.Count
    }
    It 'returns null when none of them is registered, so no Server-service restart is spent' {
        Assert-Null (Remove-LocalLabStorageBackConnectionName -Existing @('sharepoint.local') -Unwanted @('ypool-nas'))
    }
    It "preserves entries another product registered" {
        $k = Remove-LocalLabStorageBackConnectionName -Existing @('sharepoint.local', 'ypool-nas') -Unwanted @('ypool-nas')
        Assert-True ($k -is [array]) 'one retained alias remains an array'
        Assert-Equal 1 $k.Count
        Assert-Equal 'sharepoint.local' $k[0]
    }
    It 'matches case-insensitively' {
        $k = Remove-LocalLabStorageBackConnectionName -Existing @('YPOOL-NAS') -Unwanted @('ypool-nas')
        Assert-True ($k -is [array]) 'empty changed result must remain distinct from null'
        Assert-Equal 0 $k.Count
    }
    It 'returns null for an unset value' {
        Assert-Null (Remove-LocalLabStorageBackConnectionName -Existing @() -Unwanted @('ypool-nas'))
    }
}

Describe 'Format-LocalLabStorageSize' {
    It 'reports bytes below a kilobyte' {
        Assert-Equal '512 B' (Format-LocalLabStorageSize -Bytes 512)
    }
    It 'scales to the largest unit that fits' {
        Assert-Equal '1.0 KB' (Format-LocalLabStorageSize -Bytes 1024)
        Assert-Equal '2.5 GB' (Format-LocalLabStorageSize -Bytes ([long](2.5 * 1GB)))
    }
    It 'reports zero without scaling' {
        Assert-Equal '0 B' (Format-LocalLabStorageSize -Bytes 0)
    }
}

Describe 'Get-LocalLabStorageSmbAuthVerdict' {
    It 'reports ok on exit 0' {
        Assert-Equal 'ok' (Get-LocalLabStorageSmbAuthVerdict -ExitCode 0 -Output 'Share  Type')
    }
    It 'classifies a refused credential as auth' {
        # The reported macOS failure: the account has no SMB-NT hash, so smbd
        # refuses a password that every other authority accepts.
        Assert-Equal 'auth' (Get-LocalLabStorageSmbAuthVerdict -ExitCode 1 -Output 'smbutil: server rejected the connection: Authentication error')
    }
    It 'classifies a refused connection as unreachable, not auth' {
        # Reporting this as an authentication problem is the misdiagnosis the
        # probe exists to prevent: nothing is wrong with the credential.
        Assert-Equal 'unreachable' (Get-LocalLabStorageSmbAuthVerdict -ExitCode 1 -Output 'smbutil: could not connect: Connection refused')
    }
    It 'falls back to unknown rather than guessing' {
        Assert-Equal 'unknown' (Get-LocalLabStorageSmbAuthVerdict -ExitCode 2 -Output 'something else entirely')
    }
}
