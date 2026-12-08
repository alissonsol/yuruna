<#PSScriptInfo
.VERSION 2026.12.05
.GUID 42e203a2-8fd4-4a0e-b7dd-566ba08ff0b1
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna lab syzygy remove nas pester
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

<#
.SYNOPSIS
    Exercise Remove-Syzygy against disposable NAS and configuration fixtures.
.DESCRIPTION
    The entry script runs from a fixture checkout whose module exports and VM
    stop scripts are stand-ins. Each temporary NAS mount resolves to a TestDrive
    directory, so deletion tests observe real filesystem effects without a
    network mount or a service VM.
#>

BeforeAll {
    $script:RepoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
    $script:RemoveSource = Join-Path $script:RepoRoot 'test/lab/Remove-Syzygy.ps1'
    Import-Module (Join-Path $PSScriptRoot 'Test.Assert.psm1') -Force -Global -DisableNameChecking

    function New-RemoveSyzygyFixture {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Creates only disposable files below Pester TestDrive.')]
        [CmdletBinding()]
        [OutputType([pscustomobject])]
        param([Parameter(Mandatory)][string]$TestRoot)

        $root = Join-Path $TestRoot ('remove-' + [guid]::NewGuid().ToString('N'))
        foreach ($path in 'test/lab', 'test/modules', 'test/service', 'test/status/extension/authentication',
            'automation', 'pool-backing/syzygy/ubuntu', 'stash-backing/syzygy/ubuntu', 'stash-backing/syzygy/other',
            'local-backing/syzygy/ubuntu/yuruna.pool', 'local-backing/syzygy/ubuntu/yuruna.stash', 'local-backing/syzygy/other') {
            $null = New-Item -ItemType Directory -Path (Join-Path $root $path) -Force
        }
        Copy-Item -LiteralPath $script:RemoveSource -Destination (Join-Path $root 'test/lab/Remove-Syzygy.ps1')
        Set-Content -LiteralPath (Join-Path $root 'test/test.config.yml') -NoNewline -Value @'
networkStorage:
  labFolder: syzygy/ubuntu
  poolStorageNetworkPath: //ypool-nas/work/syzygy/ubuntu/yuruna.pool
  poolStorageNetworkUser: pool-user
  stashStorageNetworkPath: //ystash-nas/work/syzygy/ubuntu/yuruna.stash
  stashStorageNetworkUser: stash-user
repositories:
  projectUrl: file:///operator/project
'@
        Set-Content -LiteralPath (Join-Path $root 'test/status/extension/authentication/vault.yml') -NoNewline -Value 'operator-vault-fixture'
        Set-Content -LiteralPath (Join-Path $root 'pool-backing/syzygy/ubuntu/pool.txt') -Value 'pool data'
        Set-Content -LiteralPath (Join-Path $root 'stash-backing/syzygy/ubuntu/stash.txt') -Value 'stash data'
        Set-Content -LiteralPath (Join-Path $root 'stash-backing/syzygy/other/keep.txt') -Value 'other lab'
        Set-Content -LiteralPath (Join-Path $root 'local-backing/syzygy/ubuntu/yuruna.pool/pool.txt') -Value 'local pool data'
        Set-Content -LiteralPath (Join-Path $root 'local-backing/syzygy/ubuntu/yuruna.stash/stash.txt') -Value 'local stash data'
        Set-Content -LiteralPath (Join-Path $root 'local-backing/syzygy/other/keep.txt') -Value 'other local lab'
        Set-Content -LiteralPath (Join-Path $root 'mount-count.txt') -NoNewline -Value '0'

        $config = @'
function Read-TestConfig {
    param([string]$Path, [switch]$NoCache)
    $storage = @{
        labFolder = 'syzygy/ubuntu'
        poolStorageNetworkPath = '//ypool-nas/work/syzygy/ubuntu/yuruna.pool'
        poolStorageNetworkUser = 'pool-user'
        stashStorageNetworkPath = '//ystash-nas/work/syzygy/ubuntu/yuruna.stash'
        stashStorageNetworkUser = 'stash-user'
    }
    $localRoot = [regex]::Match([IO.File]::ReadAllText($Path), '(?m)^  labStorageRoot: ([^\r\n]+)').Groups[1].Value
    if ($localRoot) { $storage.labStorageRoot = $localRoot }
    return @{ networkStorage = $storage }
}
Export-ModuleMember -Function Read-TestConfig
'@
        Set-Content -LiteralPath (Join-Path $root 'test/modules/Test.Config.psm1') -Value $config

        $lab = @'
function Resolve-YurunaLabFolder {
    param([string]$LabFolder)
    if ($LabFolder -notmatch '\A[A-Za-z0-9][A-Za-z0-9._-]*(?:/[A-Za-z0-9][A-Za-z0-9._-]*)*\z' -or
        $LabFolder.Split('/') -contains '..') { throw 'Invalid LabFolder.' }
    return $LabFolder
}
Export-ModuleMember -Function Resolve-YurunaLabFolder
'@
        Set-Content -LiteralPath (Join-Path $root 'test/modules/Test.Lab.psm1') -Value $lab

        $setup = @'
function Write-FixtureCall {
    param([string]$Name, [string]$Value)
    $row = @{ Name = $Name; Value = $Value }
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot '../calls.jsonl'), ($row | ConvertTo-Json -Compress) + "`n")
}
function Read-LabFolder {
    param([string]$HostType, [string]$ExistingLabFolder)
    Write-FixtureCall 'Read-LabFolder' "$HostType|$ExistingLabFolder"
    return 'syzygy/ubuntu'
}
function Get-LabFolderDefault {
    param([string]$HostType, [string]$ExistingLabFolder)
    if ($ExistingLabFolder) { return $ExistingLabFolder }
    return 'syzygy/ubuntu'
}
function Get-LabNasParentDefault {
    param([string]$Kind, [string]$NetworkPath, [string]$ExistingLabFolder)
    if ($env:YURUNA_REMOVE_FIXTURE_NESTED_PARENT -and $Kind -eq 'pool') { return '//ypool-nas/work/nested' }
    return "//y$Kind-nas/work"
}
function Read-LabStorageText {
    param([string]$Question, [string]$Default)
    Write-FixtureCall 'Read-LabStorageText' "$Question|$Default"
    return $Default
}
function Read-LabNasPassword {
    param([string]$User, [securestring]$Typed)
    Write-FixtureCall 'Read-LabNasPassword' $User
    return ConvertTo-SecureString 'fixture-password' -AsPlainText -Force
}
function Dismount-SyzygyLabStorage {
    [CmdletBinding(SupportsShouldProcess)]
    param($Config, [string[]]$NasTarget, [string]$LocalTarget)
    $target = if ($LocalTarget) { $LocalTarget } else { $NasTarget -join '|' }
    Write-FixtureCall 'Dismount-SyzygyLabStorage' $target
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../release-fail')) { throw 'fixture storage mount is busy' }
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../replace-stash-mount-on-release')) {
        [IO.File]::WriteAllText((Join-Path $PSScriptRoot '../stash-mount-replaced'), '')
    }
}
Export-ModuleMember -Function Read-LabFolder, Get-LabFolderDefault, Get-LabNasParentDefault, Read-LabStorageText, Read-LabNasPassword, Dismount-SyzygyLabStorage
'@
        Set-Content -LiteralPath (Join-Path $root 'test/modules/Test.LabStorageSetup.psm1') -Value $setup
        Set-Content -LiteralPath (Join-Path $root 'test/modules/Test.LocalLabStorage.psm1') -Value '# Local share actions are simulated by the setup fixture.'

        $pool = @'
$script:Mounted = @{}
function Write-FixtureCall {
    param([string]$Name, [string]$Value)
    $row = @{ Name = $Name; Value = $Value }
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot '../calls.jsonl'), ($row | ConvertTo-Json -Compress) + "`n")
}
function Get-PoolStorageUncPath {
    param([string]$Path, [string]$Style)
    return $Path.Replace('\', '/').TrimEnd('/')
}
function Get-PoolStorageLabMountPoint {
    param([string[]]$Exclude)
    $counter = Join-Path $PSScriptRoot '../../mount-count.txt'
    $number = [int][IO.File]::ReadAllText($counter)
    [IO.File]::WriteAllText($counter, [string]($number + 1))
    if ($number -eq 0) { return (Join-Path $PSScriptRoot '../../pool-mount') }
    return (Join-Path $PSScriptRoot '../../stash-mount')
}
function Connect-YurunaPoolStorage {
    [CmdletBinding(SupportsShouldProcess)]
    param([pscustomobject]$Config, [securestring]$SecurePassword, [switch]$Temporary)
    Write-FixtureCall 'Connect-YurunaPoolStorage' "$($Config.NetworkPath)|$($Config.NetworkUser)|$($Config.LocalPath)|$Temporary"
    if ($env:YURUNA_REMOVE_FIXTURE_FAIL -and $Config.NetworkPath -eq $env:YURUNA_REMOVE_FIXTURE_FAIL) { return $false }
    if ($env:YURUNA_REMOVE_FIXTURE_NESTED_PARENT -and $Config.NetworkPath -like '//ypool-nas/work*') {
        $null = New-Item -ItemType Directory -Path $Config.LocalPath -Force
        if ($Config.NetworkPath -eq '//ypool-nas/work/nested') {
            $source = if ($env:YURUNA_REMOVE_FIXTURE_NESTED_PARENT -eq 'link') {
                Join-Path $PSScriptRoot '../../nested-outside'
            } else { Join-Path $PSScriptRoot '../../pool-backing/nested' }
            foreach ($child in @(Get-ChildItem -LiteralPath $source -Force)) {
                Copy-Item -LiteralPath $child.FullName -Destination $Config.LocalPath -Recurse -Force
            }
        } elseif ($env:YURUNA_REMOVE_FIXTURE_NESTED_PARENT -eq 'link') {
            $linkType = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
            $null = New-Item -ItemType $linkType -Path (Join-Path $Config.LocalPath 'nested') -Target (Join-Path $PSScriptRoot '../../nested-outside')
        } else {
            foreach ($child in @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot '../../pool-backing') -Force)) {
                Copy-Item -LiteralPath $child.FullName -Destination $Config.LocalPath -Recurse -Force
            }
        }
        $script:Mounted[$Config.LocalPath] = $Config.NetworkPath
        return $true
    }
    $backing = if ($env:YURUNA_REMOVE_FIXTURE_SAME_SHARE) {
        $Config.LocalPath.Replace('stash-mount', 'pool-backing').Replace('pool-mount', 'pool-backing')
    } else { $Config.LocalPath.Replace('-mount', '-backing') }
    $null = New-Item -ItemType Directory -Path $Config.LocalPath -Force
    foreach ($child in @(Get-ChildItem -LiteralPath $backing -Force)) {
        Copy-Item -LiteralPath $child.FullName -Destination $Config.LocalPath -Recurse -Force
    }
    if ($env:YURUNA_REMOVE_FIXTURE_LINK_COMPONENT -and
        $Config.NetworkPath -eq "//y$($env:YURUNA_REMOVE_FIXTURE_LINK_COMPONENT)-nas/work") {
        Remove-Item -LiteralPath (Join-Path $Config.LocalPath 'syzygy') -Recurse -Force
        $outside = Join-Path $PSScriptRoot '../../outside'
        $null = New-Item -ItemType Directory -Path $outside -Force
        Set-Content -LiteralPath (Join-Path $outside 'survivor.txt') -Value 'outside data'
        $linkType = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
        $null = New-Item -ItemType $linkType -Path (Join-Path $Config.LocalPath 'syzygy') -Target $outside
    }
    $script:Mounted[$Config.LocalPath] = $Config.NetworkPath
    return $true
}
function Get-PoolStorageLastMountError { return 'fixture mount refused' }
function Test-PoolStorageMountEntry {
    param([pscustomobject]$Config, [string]$LocalPath, [string]$NetworkPath)
    $path = if ($Config) { $Config.LocalPath } else { $LocalPath }
    if ($path -like '*stash-mount' -and (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../stash-mount-replaced'))) {
        return $false
    }
    $expected = if ($Config) { $Config.NetworkPath } else { $NetworkPath }
    return [bool]($script:Mounted[$path] -and $script:Mounted[$path] -eq $expected)
}
function Dismount-PoolStorageShare {
    param([string]$MountPoint)
    Write-FixtureCall 'Dismount-PoolStorageShare' $MountPoint
    # The marker holds how many releases still report open handles; -1 keeps every release busy.
    $busy = Join-Path $PSScriptRoot '../temp-release-busy'
    if (Test-Path -LiteralPath $busy) {
        $left = [int][IO.File]::ReadAllText($busy)
        if ($left -ne 0) {
            if ($left -gt 0) { [IO.File]::WriteAllText($busy, [string]($left - 1)) }
            return @{ Ok = $false; Busy = $true; Detail = 'the SMB client reports 2 open handle(s) on it' }
        }
    }
    if ($env:YURUNA_REMOVE_FIXTURE_NESTED_PARENT -and $script:Mounted[$MountPoint] -like '//ypool-nas/work*') {
        if ($env:YURUNA_REMOVE_FIXTURE_NESTED_PARENT -eq 'link' -and $script:Mounted[$MountPoint] -eq '//ypool-nas/work') {
            Remove-Item -LiteralPath (Join-Path $MountPoint 'nested') -Force
        } else {
            $backing = if ($env:YURUNA_REMOVE_FIXTURE_NESTED_PARENT -eq 'link') {
                Join-Path $PSScriptRoot '../../nested-outside'
            } elseif ($script:Mounted[$MountPoint] -eq '//ypool-nas/work/nested') {
                Join-Path $PSScriptRoot '../../pool-backing/nested'
            } else { Join-Path $PSScriptRoot '../../pool-backing' }
            foreach ($child in @(Get-ChildItem -LiteralPath $backing -Force)) {
                Remove-Item -LiteralPath $child.FullName -Recurse -Force
            }
            foreach ($child in @(Get-ChildItem -LiteralPath $MountPoint -Force)) {
                Copy-Item -LiteralPath $child.FullName -Destination $backing -Recurse -Force
                Remove-Item -LiteralPath $child.FullName -Recurse -Force
            }
        }
        $script:Mounted.Remove($MountPoint)
        return @{ Ok = $true; Detail = '' }
    }
    if ($env:YURUNA_REMOVE_FIXTURE_LINK_COMPONENT -and
        $MountPoint -like "*$($env:YURUNA_REMOVE_FIXTURE_LINK_COMPONENT)-mount") {
        Remove-Item -LiteralPath (Join-Path $MountPoint 'syzygy') -Force
        $script:Mounted.Remove($MountPoint)
        return @{ Ok = $true; Detail = '' }
    }
    $backing = if ($env:YURUNA_REMOVE_FIXTURE_SAME_SHARE) {
        $MountPoint.Replace('stash-mount', 'pool-backing').Replace('pool-mount', 'pool-backing')
    } else { $MountPoint.Replace('-mount', '-backing') }
    foreach ($child in @(Get-ChildItem -LiteralPath $backing -Force)) {
        Remove-Item -LiteralPath $child.FullName -Recurse -Force
    }
    foreach ($child in @(Get-ChildItem -LiteralPath $MountPoint -Force)) {
        Copy-Item -LiteralPath $child.FullName -Destination $backing -Recurse -Force
        Remove-Item -LiteralPath $child.FullName -Recurse -Force
    }
    $script:Mounted.Remove($MountPoint)
    return @{ Ok = $true; Detail = '' }
}
function Dismount-PoolStorageLabMount {
    param([pscustomobject]$Config)
    if (-not $Config.Mounted -and -not (Test-PoolStorageMountEntry -Config $Config)) { return }
    $released = Dismount-PoolStorageShare -MountPoint $Config.LocalPath
    if (-not $released.Ok) { throw "Could not release the temporary lab mount at '$($Config.LocalPath)'. $($released.Detail)" }
    $Config.Mounted = $false
}
function Remove-PoolStorageTree {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$Path)
    Write-FixtureCall 'Remove-PoolStorageTree' $Path
    if (-not $PSCmdlet.ShouldProcess($Path, 'Remove fixture tree')) { return $false }
    if ($env:YURUNA_REMOVE_FIXTURE_DELETE_FAIL -and $Path -like "*$env:YURUNA_REMOVE_FIXTURE_DELETE_FAIL*") {
        return $false
    }
    Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
    if ($env:YURUNA_REMOVE_FIXTURE_SAME_SHARE) {
        $other = $Path.Replace('pool-mount', 'stash-mount')
        if ($other -eq $Path) { $other = $Path.Replace('stash-mount', 'pool-mount') }
        if (Test-Path -LiteralPath $other) { Remove-Item -LiteralPath $other -Recurse -Force -ErrorAction Stop }
    }
    return $true
}
function Test-PoolStorageCifsHelper { return $true }
function Set-PoolStorageSudoers { return @{ Action = 'present'; Message = '' } }
Export-ModuleMember -Function Get-PoolStorageUncPath, Get-PoolStorageLabMountPoint, Connect-YurunaPoolStorage, Get-PoolStorageLastMountError, Test-PoolStorageMountEntry, Dismount-PoolStorageShare, Dismount-PoolStorageLabMount, Remove-PoolStorageTree, Test-PoolStorageCifsHelper, Set-PoolStorageSudoers
'@
        Set-Content -LiteralPath (Join-Path $root 'test/modules/Test.PoolStorage.psm1') -Value $pool

        $syzygy = @'
function Write-FixtureCall {
    param([string]$Name, [string]$Value)
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot '../calls.jsonl'), (@{ Name = $Name; Value = $Value } | ConvertTo-Json -Compress) + "`n")
}
function Get-SyzygyServiceVmStopTarget {
    param([string]$RepoRoot)
    $roles = [ordered]@{ 'download-agent' = 'DownloadAgent'; 'pool-control' = 'PoolControl'; stash = 'Stash'; 'caching-proxy' = 'CachingProxy' }
    foreach ($key in $roles.Keys) {
        [pscustomobject]@{ Key = $key; StopScript = "Stop-$($roles[$key])ServiceVM.ps1"; VMName = "yuruna-$key-42"; State = 'running' }
    }
}
function Get-SyzygyActiveServiceVm {
    param([string]$RepoRoot, [string]$HostType)
    Write-FixtureCall 'Get-SyzygyActiveServiceVm' $HostType
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../inventory-fail')) { throw 'fixture VM inventory unavailable' }
    $targets = @(Get-SyzygyServiceVmStopTarget -RepoRoot $RepoRoot)
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../vm-restarted')) { return $targets[0] }
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../vms-stopped')) { return }
    $activeKeys = Join-Path $PSScriptRoot '../active-vms.txt'
    if (Test-Path -LiteralPath $activeKeys) {
        $keys = @(Get-Content -LiteralPath $activeKeys)
        return $targets | Where-Object Key -In $keys
    }
    return $targets
}
function Invoke-SyzygyServiceVmStop {
    param([string]$RepoRoot, [object[]]$Target, [hashtable]$StopParameters)
    Write-FixtureCall 'Invoke-SyzygyServiceVmStop' ($Target.VMName -join '|')
    foreach ($deployment in $Target) {
        & (Join-Path $RepoRoot "test/service/$($deployment.StopScript)") -VMName $deployment.VMName -Confirm:$false
    }
    if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../stop-no-effect'))) {
        [IO.File]::WriteAllText((Join-Path $PSScriptRoot '../vms-stopped'), '')
    }
}
function Stop-SyzygyHostService {
    param([string]$RepoRoot, [hashtable]$StopParameters)
    Write-FixtureCall 'Stop-SyzygyHostService' "Confirm=$($StopParameters['Confirm'])"
}
Export-ModuleMember -Function Get-SyzygyServiceVmStopTarget, Get-SyzygyActiveServiceVm, Invoke-SyzygyServiceVmStop, Stop-SyzygyHostService
'@
        Set-Content -LiteralPath (Join-Path $root 'test/modules/Test.Syzygy.psm1') -Value $syzygy
        $hostDetection = @'
function Get-HostType {
    if ($env:YURUNA_REMOVE_FIXTURE_HOST_TYPE) { return $env:YURUNA_REMOVE_FIXTURE_HOST_TYPE }
    return 'host.ubuntu.kvm'
}
function Test-YurunaCanPrompt { return $true }
function Initialize-SudoCache {
    param([string[]]$Reasons)
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot '../calls.jsonl'), (@{ Name = 'Initialize-SudoCache'; Value = ($Reasons -join ',') } | ConvertTo-Json -Compress) + "`n")
    return $true
}
Export-ModuleMember -Function Get-HostType, Test-YurunaCanPrompt, Initialize-SudoCache
'@
        Set-Content -LiteralPath (Join-Path $root 'test/modules/Test.HostDetection.psm1') -Value $hostDetection
        $extension = @'
function Get-YurunaMachineCredential { return 'stored-fixture' }
function Import-Extension { param([string]$Area, [switch]$RequireSingle) }
Export-ModuleMember -Function Get-YurunaMachineCredential, Import-Extension
'@
        Set-Content -LiteralPath (Join-Path $root 'test/modules/Test.Extension.psm1') -Value $extension

        $common = @'
function Test-YurunaCanPrompt { return $true }
function Test-IsAdministrator { return $true }
function Initialize-SudoCache {
    param([string[]]$Reasons)
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot '../test/calls.jsonl'), (@{ Name = 'Initialize-SudoCache'; Value = ($Reasons -join ',') } | ConvertTo-Json -Compress) + "`n")
    return $true
}
Export-ModuleMember -Function Test-YurunaCanPrompt, Test-IsAdministrator, Initialize-SudoCache
'@
        Set-Content -LiteralPath (Join-Path $root 'automation/Yuruna.Common.psm1') -Value $common

        $stop = @'
[CmdletBinding(SupportsShouldProcess)]
param([string]$VMName)
[IO.File]::AppendAllText((Join-Path $PSScriptRoot '../calls.jsonl'), (@{ Name = [IO.Path]::GetFileName($PSCommandPath); Value = $VMName } | ConvertTo-Json -Compress) + "`n")
if (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../stop-fail')) { throw 'fixture VM stop refused' }
'@
        foreach ($role in 'DownloadAgent', 'PoolControl', 'Stash', 'CachingProxy') {
            Set-Content -LiteralPath (Join-Path $root "test/service/Stop-${role}ServiceVM.ps1") -Value $stop
        }

        return [pscustomobject]@{
            Root = $root
            Script = Join-Path $root 'test/lab/Remove-Syzygy.ps1'
            Config = Join-Path $root 'test/test.config.yml'
            Vault = Join-Path $root 'test/status/extension/authentication/vault.yml'
            Pool = Join-Path $root 'pool-backing'
            Stash = Join-Path $root 'stash-backing'
            Local = Join-Path $root 'local-backing'
            Calls = Join-Path $root 'test/calls.jsonl'
        }
    }

    function Read-RemoveSyzygyCallLog {
        param([Parameter(Mandatory)][string]$Path)
        if (-not (Test-Path -LiteralPath $Path)) { return @() }
        return @(Get-Content -LiteralPath $Path | ConvertFrom-Json)
    }
}

Describe 'Remove-Syzygy lab deletion' {
    BeforeEach {
        $script:SavedEnvironment = Save-YurunaTestEnvironment -Name @(
            'YURUNA_REMOVE_FIXTURE_FAIL', 'YURUNA_REMOVE_FIXTURE_SAME_SHARE',
            'YURUNA_REMOVE_FIXTURE_LINK_COMPONENT', 'YURUNA_REMOVE_FIXTURE_DELETE_FAIL',
            'YURUNA_REMOVE_FIXTURE_NESTED_PARENT', 'YURUNA_REMOVE_FIXTURE_HOST_TYPE', 'YURUNA_REMOVE_FIXTURE_CALLS')
        $script:Fixture = New-RemoveSyzygyFixture -TestRoot $TestDrive
        $script:SavedConfig = [IO.File]::ReadAllText($script:Fixture.Config)
        $script:SavedVault = [IO.File]::ReadAllText($script:Fixture.Vault)
        $env:YURUNA_REMOVE_FIXTURE_FAIL = $null
        $env:YURUNA_REMOVE_FIXTURE_SAME_SHARE = $null
        $env:YURUNA_REMOVE_FIXTURE_LINK_COMPONENT = $null
        $env:YURUNA_REMOVE_FIXTURE_DELETE_FAIL = $null
        $env:YURUNA_REMOVE_FIXTURE_NESTED_PARENT = $null
        $env:YURUNA_REMOVE_FIXTURE_HOST_TYPE = $null
        $env:YURUNA_REMOVE_FIXTURE_CALLS = $script:Fixture.Calls
        Mock Read-Host {
            $answer = if ($Prompt -cmatch '\bSTOP\b') { 'STOP' } else { 'DELETE' }
            [IO.File]::AppendAllText($env:YURUNA_REMOVE_FIXTURE_CALLS, (@{ Name = 'Read-Host'; Value = $answer } | ConvertTo-Json -Compress) + "`n")
            Write-Information "Fixture prompt: $answer" -InformationAction Continue
            return $answer
        }
    }
    AfterEach {
        Restore-YurunaTestEnvironment -Saved $script:SavedEnvironment
    }

    It 'deletes both complete LabFolder trees, prunes only empty ancestors, and retains configuration' {
        $records = @(& $script:Fixture.Script -Confirm:$false 6>&1)
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/other/keep.txt') | Should -BeTrue
        Test-Path -LiteralPath $script:Fixture.Pool | Should -BeTrue
        Test-Path -LiteralPath $script:Fixture.Stash | Should -BeTrue
        [IO.File]::ReadAllText($script:Fixture.Config) | Should -BeExactly $script:SavedConfig
        [IO.File]::ReadAllText($script:Fixture.Vault) | Should -BeExactly $script:SavedVault
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        if (-not $IsWindows) { $calls[0].Name | Should -BeExactly 'Initialize-SudoCache' }
        @($calls | Where-Object Name -eq 'Read-LabFolder').Count | Should -Be 1
        @($calls | Where-Object Name -eq 'Read-LabStorageText').Value -join ',' |
            Should -BeExactly 'NAS parent directory for the pool|//ypool-nas/work,Pool NAS account|pool-user,NAS parent directory for the stash|//ystash-nas/work,Stash NAS account|stash-user'
        @($calls | Where-Object Name -eq 'Read-LabNasPassword').Value -join ',' | Should -BeExactly 'pool-user,stash-user'
        @($calls | Where-Object Name -like 'Stop-*ServiceVM.ps1').Count | Should -Be 4
        @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 2
        ($records -join "`n") | Should -Match ([regex]::Escape('//ypool-nas/work/syzygy/ubuntu'))
        ($records -join "`n") | Should -Match ([regex]::Escape('//ystash-nas/work/syzygy/ubuntu'))
    }

    It 'ends before any storage question or mount when stopping the guests is declined' {
        Mock Read-Host { return 'stop' }
        $records = @(& $script:Fixture.Script -Confirm:$false 6>&1)
        ($records -join "`n") | Should -Match 'Removal canceled\. No lab data was deleted\.'
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -in 'Read-LabFolder', 'Read-LabStorageText', 'Read-LabNasPassword', 'Connect-YurunaPoolStorage').Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/stash.txt') | Should -BeTrue
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -like 'Stop-*ServiceVM.ps1').Count | Should -Be 0
        @($calls | Where-Object Name -in 'Dismount-SyzygyLabStorage', 'Remove-PoolStorageTree').Count | Should -Be 0
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -cmatch '\bSTOP\b' }
        Should -Invoke Read-Host -Times 0 -Exactly -ParameterFilter { $Prompt -cmatch '\bDELETE\b' }
        [IO.File]::ReadAllText($script:Fixture.Config) | Should -BeExactly $script:SavedConfig
    }

    It 'checks and stops the running guests before deleting <Storage> storage on <FixtureHost>' -ForEach @(
        @{ FixtureHost = 'host.macos.utm'; Storage = 'NAS' }
        @{ FixtureHost = 'host.windows.hyper-v'; Storage = 'NAS' }
        @{ FixtureHost = 'host.ubuntu.kvm'; Storage = 'NAS' }
        @{ FixtureHost = 'host.macos.utm'; Storage = 'local' }
        @{ FixtureHost = 'host.windows.hyper-v'; Storage = 'local' }
        @{ FixtureHost = 'host.ubuntu.kvm'; Storage = 'local' }
    ) {
        $env:YURUNA_REMOVE_FIXTURE_HOST_TYPE = $FixtureHost
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'test/active-vms.txt') -Value @('stash', 'download-agent')
        if ($Storage -eq 'local') {
            $script:SavedConfig = $script:SavedConfig.Replace('  labFolder: syzygy/ubuntu', "  labFolder: syzygy/ubuntu`n  labStorageRoot: $($script:Fixture.Local)")
            [IO.File]::WriteAllText($script:Fixture.Config, $script:SavedConfig)
        }

        $records = @(& $script:Fixture.Script -Confirm:$false 6>&1)
        $output = $records -join "`n"
        $output | Should -Match 'yuruna-download-agent-42'
        $output | Should -Match 'yuruna-stash-42'
        $output | Should -Not -Match 'yuruna-(pool-control|caching-proxy)-42'
        $stopPrompt = $output.IndexOf('Fixture prompt: STOP', [StringComparison]::Ordinal)
        $stopPrompt | Should -BeGreaterThan ($output.IndexOf('yuruna-download-agent-42', [StringComparison]::Ordinal))
        $stopPrompt | Should -BeGreaterThan ($output.IndexOf('yuruna-stash-42', [StringComparison]::Ordinal))
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Get-SyzygyActiveServiceVm').Value | Should -Be @($FixtureHost, $FixtureHost, $FixtureHost)
        @($calls | Where-Object Name -eq 'Invoke-SyzygyServiceVmStop').Value | Should -Be @('yuruna-download-agent-42|yuruna-stash-42')
        @($calls | Where-Object Name -like 'Stop-*ServiceVM.ps1').Value | Should -Be @('yuruna-download-agent-42', 'yuruna-stash-42')
        $operations = @($calls | ForEach-Object {
            if ($_.Name -eq 'Read-Host') { $_.Value }
            elseif ($_.Name -in 'Invoke-SyzygyServiceVmStop', 'Stop-SyzygyHostService', 'Dismount-SyzygyLabStorage', 'Remove-PoolStorageTree') { $_.Name }
        })
        $expected = @('STOP', 'Invoke-SyzygyServiceVmStop', 'Stop-SyzygyHostService', 'DELETE', 'Dismount-SyzygyLabStorage', 'Remove-PoolStorageTree')
        @($calls | Where-Object Name -eq 'Stop-SyzygyHostService').Value | Should -Be @('Confirm=False')
        if ($Storage -eq 'local') {
            $localTarget = Join-Path $script:Fixture.Local 'syzygy/ubuntu'
            @($calls | Where-Object Name -in 'Read-LabNasPassword', 'Connect-YurunaPoolStorage').Count | Should -Be 0
            [IO.Path]::GetFullPath(($calls | Where-Object Name -eq 'Dismount-SyzygyLabStorage').Value) | Should -BeExactly ([IO.Path]::GetFullPath($localTarget))
            Test-Path -LiteralPath $localTarget | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $script:Fixture.Local 'syzygy/other/keep.txt') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/pool.txt') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/stash.txt') | Should -BeTrue
        } else {
            $expected += 'Remove-PoolStorageTree'
            @($calls | Where-Object Name -eq 'Dismount-SyzygyLabStorage').Value |
                Should -Be @('//ypool-nas/work/syzygy/ubuntu|//ystash-nas/work/syzygy/ubuntu')
            Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu') | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu') | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/other/keep.txt') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $script:Fixture.Local 'syzygy/ubuntu/yuruna.pool/pool.txt') | Should -BeTrue
        }
        $operations | Should -Be $expected
        $names = @($calls.Name)
        $stopped = [Array]::IndexOf($names, 'Invoke-SyzygyServiceVmStop')
        $firstStorage = @(for ($i = 0; $i -lt $names.Count; $i++) {
                if ($names[$i] -in 'Read-LabFolder', 'Read-LabStorageText', 'Read-LabNasPassword', 'Connect-YurunaPoolStorage') { $i }
            })[0]
        $firstStorage | Should -BeGreaterThan $stopped -Because 'running guests are stopped before any storage question or mount'
        [IO.File]::ReadAllText($script:Fixture.Config) | Should -BeExactly $script:SavedConfig
        [IO.File]::ReadAllText($script:Fixture.Vault) | Should -BeExactly $script:SavedVault
    }

    It 'asks only to delete when no Syzygy guest is active' {
        [IO.File]::WriteAllText((Join-Path $script:Fixture.Root 'test/active-vms.txt'), '')
        & $script:Fixture.Script -Confirm:$false 6>$null
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Read-Host').Value | Should -Be @('DELETE')
        @($calls | Where-Object Name -eq 'Invoke-SyzygyServiceVmStop').Count | Should -Be 0
        @($calls | Where-Object Name -like 'Stop-*ServiceVM.ps1').Count | Should -Be 0
        @($calls | Where-Object Name -eq 'Stop-SyzygyHostService').Count | Should -Be 0
        @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 2
    }

    It 'leaves both trees and host mappings intact when deletion is declined after stopping the guests' {
        Mock Read-Host { return 'delete' } -ParameterFilter { $Prompt -cmatch '\bDELETE\b' }
        & $script:Fixture.Script -Confirm:$false 6>$null
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -like 'Stop-*ServiceVM.ps1').Count | Should -Be 4
        @($calls | Where-Object Name -in 'Dismount-SyzygyLabStorage', 'Remove-PoolStorageTree').Count | Should -Be 0
        @($calls | Where-Object Name -eq 'Dismount-PoolStorageShare').Count | Should -Be 2
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/stash.txt') | Should -BeTrue
    }

    It 'preserves storage when the host cannot verify whether Syzygy guests are active' {
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'test/inventory-fail') -Value ''
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*fixture VM inventory unavailable*'
        Should -Invoke Read-Host -Times 0 -Exactly
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -in 'Read-LabFolder', 'Connect-YurunaPoolStorage').Count | Should -Be 0
        @($calls | Where-Object Name -in 'Invoke-SyzygyServiceVmStop', 'Dismount-SyzygyLabStorage', 'Remove-PoolStorageTree').Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/stash.txt') | Should -BeTrue
    }

    It 'refuses deletion when a guest remains active after the stop workflow' {
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'test/stop-no-effect') -Value ''
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*yuruna-download-agent-42*'
        Should -Invoke Read-Host -Times 0 -Exactly -ParameterFilter { $Prompt -cmatch '\bDELETE\b' }
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -like 'Stop-*ServiceVM.ps1').Count | Should -Be 4
        @($calls | Where-Object Name -in 'Stop-SyzygyHostService', 'Dismount-SyzygyLabStorage', 'Remove-PoolStorageTree').Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/stash.txt') | Should -BeTrue
    }

    It 'refuses host mount release and deletion when a guest starts during final confirmation' {
        Mock Read-Host {
            [IO.File]::WriteAllText((Join-Path ([IO.Path]::GetDirectoryName($env:YURUNA_REMOVE_FIXTURE_CALLS)) 'vm-restarted'), '')
            return 'DELETE'
        } -ParameterFilter { $Prompt -cmatch '\bDELETE\b' }
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*yuruna-download-agent-42*'
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -in 'Dismount-SyzygyLabStorage', 'Remove-PoolStorageTree').Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/stash.txt') | Should -BeTrue
    }

    It 'preserves both trees when an affected host mount is busy' {
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'test/release-fail') -Value ''
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*fixture storage mount is busy*'
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Dismount-SyzygyLabStorage').Count | Should -Be 1
        @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/stash.txt') | Should -BeTrue
    }

    It 'loads the updated NAS helper already imported in this PowerShell session' {
        $modulePath = Join-Path $script:Fixture.Root 'test/modules/Test.PoolStorage.psm1'
        $updatedModule = [IO.File]::ReadAllText($modulePath)
        $oldModule = $updatedModule.Replace('    Write-FixtureCall ''Connect-YurunaPoolStorage''', '    throw ''stale fixture NAS helper'' #')
        try {
            try {
                [IO.File]::WriteAllText($modulePath, $oldModule)
                Import-Module $modulePath -Global -Force -DisableNameChecking
            } finally { [IO.File]::WriteAllText($modulePath, $updatedModule) }

            Mock Read-Host { return 'cancel' } -ParameterFilter { $Prompt -cmatch '\bDELETE\b' }
            & $script:Fixture.Script -Confirm:$false 6>$null

            $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
            @($calls | Where-Object Name -eq 'Connect-YurunaPoolStorage').Count | Should -Be 2
            @($calls | Where-Object Name -eq 'Dismount-PoolStorageShare').Count | Should -Be 2
            @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 0
            Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -cmatch '\bDELETE\b' }
            Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'pool-mount') | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'stash-mount') | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/pool.txt') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/stash.txt') | Should -BeTrue
        } finally {
            Get-Module Test.PoolStorage | Where-Object Path -EQ $modulePath | Remove-Module
        }
    }

    It 'handles two aliases of the same NAS share when the second tree has already disappeared' {
        $env:YURUNA_REMOVE_FIXTURE_SAME_SHARE = '1'
        Set-Content -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/stash.txt') -Value 'same share stash data'
        & $script:Fixture.Script -Confirm:$false 6>$null
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu') | Should -BeFalse
        Test-Path -LiteralPath $script:Fixture.Pool | Should -BeTrue
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Connect-YurunaPoolStorage').Count | Should -Be 2
        @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 1
    }

    It 'refuses a linked LabFolder component without touching its outside target' {
        $env:YURUNA_REMOVE_FIXTURE_LINK_COMPONENT = 'pool'
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*linked directory*'
        Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'outside/survivor.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/pool.txt') | Should -BeTrue
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object { $_.Name -eq 'Remove-PoolStorageTree' -and $_.Value -like '*pool-mount*' }).Count | Should -Be 0
    }

    It 'validates a linked second LabFolder before deleting the first tree' {
        $env:YURUNA_REMOVE_FIXTURE_LINK_COMPONENT = 'stash'
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*linked directory*'
        Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'outside/survivor.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/stash.txt') | Should -BeTrue
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 0
        Should -Invoke Read-Host -Times 0 -Exactly -ParameterFilter { $Prompt -cmatch '\bDELETE\b' }
    }

    It 'refuses a linked directory in the selected NAS parent before deleting' {
        $env:YURUNA_REMOVE_FIXTURE_NESTED_PARENT = 'link'
        $null = New-Item -ItemType Directory -Path (Join-Path $script:Fixture.Root 'nested-outside/syzygy/ubuntu') -Force
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'nested-outside/syzygy/ubuntu/pool.txt') -Value 'outside pool data'
        $failure = $null
        try { & $script:Fixture.Script -Confirm:$false 6>$null } catch { $failure = $_.Exception.Message }
        Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'nested-outside/syzygy/ubuntu/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/stash.txt') | Should -BeTrue
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 0
        Should -Invoke Read-Host -Times 0 -Exactly -ParameterFilter { $Prompt -cmatch '\bDELETE\b' }
        $failure | Should -Match 'linked directory'
    }

    It 'removes a LabFolder under an ordinary nested NAS parent while retaining the parent and siblings' {
        $env:YURUNA_REMOVE_FIXTURE_NESTED_PARENT = 'plain'
        Remove-Item -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy') -Recurse -Force
        $null = New-Item -ItemType Directory -Path (Join-Path $script:Fixture.Pool 'nested/syzygy/ubuntu') -Force
        $null = New-Item -ItemType Directory -Path (Join-Path $script:Fixture.Pool 'outside') -Force
        Set-Content -LiteralPath (Join-Path $script:Fixture.Pool 'nested/syzygy/ubuntu/pool.txt') -Value 'nested pool data'
        Set-Content -LiteralPath (Join-Path $script:Fixture.Pool 'outside/keep.txt') -Value 'sibling data'
        & $script:Fixture.Script -Confirm:$false 6>$null
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'nested') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'nested/syzygy') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'outside/keep.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu') | Should -BeFalse
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object { $_.Name -eq 'Remove-PoolStorageTree' -and $_.Value.Replace('\', '/') -like '*/pool-mount/nested/syzygy/ubuntu' }).Count |
            Should -Be 1
    }

    It 'leaves both trees intact when a recorded service VM cannot stop' {
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'test/stop-fail') -Value ''
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*fixture VM stop refused*'
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/stash.txt') | Should -BeTrue
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 0
    }

    It 'revalidates both mounts after <Stage> before deleting either tree' -ForEach @(
        @{ Stage = 'the final confirmation'; Marker = ''; ReleaseCount = 0 }
        @{ Stage = 'releasing the host mounts'; Marker = 'replace-stash-mount-on-release'; ReleaseCount = 1 }
    ) {
        if ($Marker) {
            Set-Content -LiteralPath (Join-Path $script:Fixture.Root "test/$Marker") -Value ''
        } else {
            Mock Read-Host {
                [IO.File]::WriteAllText((Join-Path ([IO.Path]::GetDirectoryName($env:YURUNA_REMOVE_FIXTURE_CALLS)) 'stash-mount-replaced'), '')
                return 'DELETE'
            } -ParameterFilter { $Prompt -cmatch '\bDELETE\b' }
        }
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*stash*mount*'
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -like 'Stop-*ServiceVM.ps1').Count | Should -Be 4
        @($calls | Where-Object Name -eq 'Dismount-SyzygyLabStorage').Count | Should -Be $ReleaseCount
        @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 0
        @($calls | Where-Object Name -eq 'Dismount-PoolStorageShare' | ForEach-Object { [IO.Path]::GetFullPath($_.Value) }) |
            Should -Be @(Join-Path $script:Fixture.Root 'pool-mount')
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/stash.txt') | Should -BeTrue
    }

    It 'attempts the other tier and reports partial removal when one tree fails to delete' {
        $env:YURUNA_REMOVE_FIXTURE_DELETE_FAIL = 'pool-mount'
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*LabFolder removal was incomplete*'
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu') | Should -BeFalse
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 2
        [IO.File]::ReadAllText($script:Fixture.Config) | Should -BeExactly $script:SavedConfig
    }

    It 'retries a temporary mount that is still busy after the deletion and then releases it' {
        Mock Start-Sleep {}
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'test/temp-release-busy') -NoNewline -Value '2'
        & $script:Fixture.Script -Confirm:$false 6>$null 3>$null
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'pool-mount') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'stash-mount') | Should -BeFalse
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Dismount-PoolStorageShare').Count | Should -Be 4
    }

    It 'warns with the release command instead of failing when a temporary mount stays busy after the deletion' {
        Mock Start-Sleep {}
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'test/temp-release-busy') -NoNewline -Value '-1'
        $warnings = @(& $script:Fixture.Script -Confirm:$false 6>$null 3>&1 | Where-Object { $_ -is [Management.Automation.WarningRecord] })
        # The fixture writes a mount back to its backing folder only on release, so the
        # deletion is observed through the mounts that stayed in place.
        Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'pool-mount/syzygy/ubuntu') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'stash-mount/syzygy/ubuntu') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'stash-mount/syzygy/other/keep.txt') | Should -BeTrue
        $warnings.Count | Should -Be 2
        $warnings[0].Message | Should -BeLike "*temporary NAS mount at '*pool-mount'*open handle*Release it with:*"
        $warnings[1].Message | Should -BeLike "*temporary NAS mount at '*stash-mount'*"
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Dismount-PoolStorageShare').Count | Should -Be 12
        Should -Invoke Start-Sleep -Times 10 -Exactly
    }

    It 'reports a failed deletion and warns about a temporary mount it could not release' {
        Mock Start-Sleep {}
        $env:YURUNA_REMOVE_FIXTURE_DELETE_FAIL = 'pool-mount'
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'test/temp-release-busy') -NoNewline -Value '-1'
        $warnings = [Collections.Generic.List[object]]::new()
        { & $script:Fixture.Script -Confirm:$false 6>$null 3>&1 | ForEach-Object { $warnings.Add($_) } } |
            Should -Throw '*LabFolder removal was incomplete*'
        @($warnings | Where-Object { $_ -is [Management.Automation.WarningRecord] -and $_.Message -like '*temporary NAS mount*' }).Count | Should -Be 2
        Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'pool-mount/syzygy/ubuntu/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'stash-mount/syzygy/ubuntu') | Should -BeFalse
    }

    It 'makes a WhatIf preview without prompting, mounting, stopping, or deleting' {
        & $script:Fixture.Script -WhatIf -Confirm:$false 6>$null
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/stash.txt') | Should -BeTrue
        Should -Invoke Read-Host -Times 0
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object { $_.Name -in 'Connect-YurunaPoolStorage', 'Remove-PoolStorageTree' -or
                $_.Name -like 'Stop-*ServiceVM.ps1' }).Count | Should -Be 0
        [IO.File]::ReadAllText($script:Fixture.Config) | Should -BeExactly $script:SavedConfig
    }

    It 'stops before confirmation or deletion when a NAS parent cannot mount' {
        $env:YURUNA_REMOVE_FIXTURE_FAIL = '//ystash-nas/work'
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*fixture mount refused*'
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/stash.txt') | Should -BeTrue
        Should -Invoke Read-Host -Times 0 -Exactly -ParameterFilter { $Prompt -cmatch '\bDELETE\b' }
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Dismount-PoolStorageShare' | ForEach-Object { [IO.Path]::GetFullPath($_.Value) }) |
            Should -Be @(Join-Path $script:Fixture.Root 'pool-mount')
        @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 0
        [IO.File]::ReadAllText($script:Fixture.Config) | Should -BeExactly $script:SavedConfig
    }

    It 'rejects a LabFolder escape before stopping a VM, mounting, or deleting' {
        { & $script:Fixture.Script -LabFolder '../elsewhere' -Confirm:$false 6>$null } | Should -Throw '*LabFolder*'
        Should -Invoke Read-Host -Times 0 -Exactly
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object { $_.Name -in 'Connect-YurunaPoolStorage', 'Remove-PoolStorageTree' -or $_.Name -like 'Stop-*ServiceVM.ps1' }).Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/pool.txt') | Should -BeTrue
    }
}

Describe 'Remove-Syzygy module contract' {
    It 'calls only module functions that the modules it imports export' {
        # The lab tests replace these modules with stand-ins, so a function the
        # real module keeps private would pass there and fail on a host.
        $tokens = $null
        $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile($script:RemoveSource, [ref]$tokens, [ref]$errors)
        $errors | Should -HaveCount 0
        $local = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $true).Name)
        $called = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] }, $true) |
                ForEach-Object { $_.GetCommandName() } | Where-Object { $_ -and $_ -notin $local } | Sort-Object -Unique)
        $modulePaths = @($ast.FindAll({ param($node)
                    $node -is [Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -like '*.psm1' }, $true) |
                ForEach-Object {
                    if ($_.Value.Contains('/')) { Join-Path $script:RepoRoot $_.Value } else { Join-Path $script:RepoRoot "test/modules/$($_.Value)" }
                } | Sort-Object -Unique)
        $modulePaths.Count | Should -BeGreaterThan 0
        $defined = @{}
        foreach ($path in $modulePaths) {
            $moduleAst = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
            foreach ($name in @($moduleAst.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $false).Name)) {
                if ($name -in $called) { $defined[$name] = $path }
            }
        }
        $defined.Count | Should -BeGreaterThan 0
        $exported = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($path in @($defined.Values | Sort-Object -Unique)) {
            $shell = [powershell]::Create()
            try {
                [void]$shell.AddScript({
                        param($ModulePath)
                        $null = Import-Module -Name $ModulePath -Force -DisableNameChecking -ErrorAction Stop
                        @((Get-Module -Name ([IO.Path]::GetFileNameWithoutExtension($ModulePath))).ExportedFunctions.Keys)
                    }).AddArgument($path)
                $names = @($shell.Invoke())
                if ($shell.HadErrors) { throw "Importing '$path' failed: $($shell.Streams.Error[0])" }
                foreach ($name in $names) { [void]$exported.Add([string]$name) }
            } finally { $shell.Dispose() }
        }
        @($defined.Keys | Where-Object { -not $exported.Contains($_) } | ForEach-Object { "$_ ($([IO.Path]::GetFileName($defined[$_])))" } | Sort-Object) |
            Should -BeNullOrEmpty -Because 'a module function the script calls must be exported by that module'
    }
}

Describe 'Remove-Syzygy directory handles' {
    BeforeAll {
        function Get-OpenHandleUnder {
            param([Parameter(Mandatory)][string]$Marker)
            if ($IsLinux) {
                return @(Get-ChildItem -LiteralPath "/proc/$PID/fd" -ErrorAction SilentlyContinue |
                        ForEach-Object { [string]$_.LinkTarget } | Where-Object { $_ -like "*$Marker*" })
            }
            return @(& lsof -n -p $PID 2>$null | Where-Object { $_ -like "*$Marker*" })
        }
    }

    It 'closes the directories it reads while pruning, so the share can be unmounted' -Skip:($IsWindows -or
        (-not $IsLinux -and -not (Get-Command lsof -ErrorAction SilentlyContinue))) {
        # An open handle on a mounted share makes the release that follows the
        # deletion fail as busy.
        $tokens = $null
        $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile($script:RemoveSource, [ref]$tokens, [ref]$errors)
        foreach ($definition in $ast.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
            . ([scriptblock]::Create($definition.Extent.Text))
        }
        function Remove-PoolStorageTree {
            [CmdletBinding(SupportsShouldProcess)]
            param([string]$Path)
            if (-not $PSCmdlet.ShouldProcess($Path, 'Remove fixture tree')) { return $false }
            Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
            return $true
        }
        $marker = 'handles-' + [guid]::NewGuid().ToString('N')
        $root = Join-Path $TestDrive $marker
        foreach ($path in 'syzygy/macos/yuruna.pool', 'syzygy/windows') {
            $null = New-Item -ItemType Directory -Path (Join-Path $root $path) -Force
        }
        Set-Content -LiteralPath (Join-Path $root 'syzygy/windows/keep.txt') -Value 'sibling data'
        @(Get-OpenHandleUnder -Marker $marker) | Should -BeNullOrEmpty -Because 'the fixture starts with no open handles'

        Remove-SyzygyLabTree -MountPoint $root -Folder 'syzygy/macos' -Confirm:$false

        Test-Path -LiteralPath (Join-Path $root 'syzygy/macos') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $root 'syzygy/windows/keep.txt') | Should -BeTrue
        @(Get-OpenHandleUnder -Marker $marker) | Should -BeNullOrEmpty -Because 'the release that follows needs every handle closed'
    }
}
