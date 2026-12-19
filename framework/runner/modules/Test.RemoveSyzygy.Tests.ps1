<#PSScriptInfo
.VERSION 2026.12.18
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
    directory, so deletion tests observe real file system effects without a
    network mount or a service VM.
#>

BeforeAll {
    $script:RepoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../..'))
    $script:RemoveSource = Join-Path $script:RepoRoot 'operate/lab/Remove-Syzygy.ps1'
    $script:LocalHostTag = 'a' * 64
    $script:ForeignHostTag = 'b' * 64
    Import-Module (Join-Path $PSScriptRoot 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    $script:ReadFixtureContent = {
        # Pester intercepts module-qualified Get-Content calls too.
        if ($Raw) { return [IO.File]::ReadAllText(@($LiteralPath)[0]) }
        return [IO.File]::ReadAllLines(@($LiteralPath)[0])
    }

    function New-RemoveSyzygyFixture {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Creates only disposable files below Pester TestDrive.')]
        [CmdletBinding()]
        [OutputType([pscustomobject])]
        param([Parameter(Mandatory)][string]$TestRoot)

        $root = Join-Path $TestRoot ('remove-' + [guid]::NewGuid().ToString('N'))
        foreach ($path in 'operate/lab', 'framework/runner/modules', 'operate/service', 'data/extension/authentication',
            'framework/automation', 'pool-backing/syzygy/ubuntu/yuruna.pool', 'stash-backing/syzygy/ubuntu/yuruna.stash', 'stash-backing/syzygy/other',
            'local-backing/syzygy/ubuntu/yuruna.pool', 'local-backing/syzygy/ubuntu/yuruna.stash', 'local-backing/syzygy/other') {
            $null = New-Item -ItemType Directory -Path (Join-Path $root $path) -Force
        }
        Copy-Item -LiteralPath $script:RemoveSource -Destination (Join-Path $root 'operate/lab/Remove-Syzygy.ps1')
        Set-Content -LiteralPath (Join-Path $root 'operate/test.config.yml') -NoNewline -Value @'
networkStorage:
  labFolder: syzygy/ubuntu
  poolStorageNetworkPath: //ypool-nas/work/syzygy/ubuntu/yuruna.pool
  poolStorageSmbAccount: pool-user
  stashStorageNetworkPath: //ystash-nas/work/syzygy/ubuntu/yuruna.stash
  stashStorageSmbAccount: stash-user
repositories:
  projectUrl: file:///operator/project
'@
        Set-Content -LiteralPath (Join-Path $root 'data/extension/authentication/vault.yml') -NoNewline -Value 'operator-vault-fixture'
        Set-Content -LiteralPath (Join-Path $root 'pool-backing/syzygy/ubuntu/yuruna.pool/pool.txt') -Value 'pool data'
        Set-Content -LiteralPath (Join-Path $root 'stash-backing/syzygy/ubuntu/yuruna.stash/stash.txt') -Value 'stash data'
        Set-Content -LiteralPath (Join-Path $root 'stash-backing/syzygy/other/keep.txt') -Value 'other lab'
        Set-Content -LiteralPath (Join-Path $root 'local-backing/syzygy/ubuntu/yuruna.pool/pool.txt') -Value 'local pool data'
        Set-Content -LiteralPath (Join-Path $root 'local-backing/syzygy/ubuntu/yuruna.stash/stash.txt') -Value 'local stash data'
        Set-Content -LiteralPath (Join-Path $root 'local-backing/syzygy/other/keep.txt') -Value 'other local lab'
        foreach ($tier in 'pool-backing/syzygy/ubuntu/yuruna.pool', 'stash-backing/syzygy/ubuntu/yuruna.stash',
            'local-backing/syzygy/ubuntu/yuruna.pool', 'local-backing/syzygy/ubuntu/yuruna.stash') {
            Set-Content -LiteralPath (Join-Path $root "$tier/syzygy.tag") -Value $script:LocalHostTag
        }
        Set-Content -LiteralPath (Join-Path $root 'mount-count.txt') -NoNewline -Value '0'

        $config = @'
function Get-YurunaConfigPath { param([string]$ID, [string]$RepoRoot) Join-Path $RepoRoot 'operate/test.config.yml' }
function Get-YurunaConfigContent {
    param([string]$ID, [string]$Path, [string]$RepoRoot, [switch]$NoCache, [switch]$ThrowOnError)
    if (-not $Path) { $Path = Get-YurunaConfigPath -ID $ID -RepoRoot $RepoRoot }
    $storage = @{}
    $body = [regex]::Match([IO.File]::ReadAllText($Path), '(?m)^networkStorage:\r?\n(?:  [^\r\n]+\r?\n?)*').Value
    foreach ($row in [regex]::Matches($body, '(?m)^  (?<key>\w+): (?<value>[^\r\n]*)')) {
        $storage[$row.Groups['key'].Value] = $row.Groups['value'].Value
    }
    return @{ networkStorage = $storage }
}
Export-ModuleMember -Function Get-YurunaConfigPath, Get-YurunaConfigContent
'@
        Set-Content -LiteralPath (Join-Path $root 'framework/automation/Yuruna.Configuration.psm1') -Value $config

        $lab = @'
function Resolve-YurunaLabFolder {
    param([string]$LabFolder)
    if ($LabFolder -notmatch '\A[A-Za-z0-9][A-Za-z0-9._-]*(?:/[A-Za-z0-9][A-Za-z0-9._-]*)*\z' -or
        $LabFolder.Split('/') -contains '..') { throw 'Invalid LabFolder.' }
    return $LabFolder
}
function Get-YurunaSyzygyHostTag { return 'a' * 64 }
Export-ModuleMember -Function Resolve-YurunaLabFolder, Get-YurunaSyzygyHostTag
'@
        Set-Content -LiteralPath (Join-Path $root 'framework/runner/modules/Test.Lab.psm1') -Value $lab

        $setup = @'
function Write-FixtureCall {
    param([string]$Name, [string]$Value)
    $row = @{ Name = $Name; Value = $Value }
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot '../calls.jsonl'), ($row | ConvertTo-Json -Compress) + "`n")
}
function Read-LabFolder {
    param([string]$HostPlatform, [string]$ExistingLabFolder)
    Write-FixtureCall 'Read-LabFolder' "$HostPlatform|$ExistingLabFolder"
    return 'syzygy/ubuntu'
}
function Get-LabFolderDefault {
    param([string]$HostPlatform, [string]$ExistingLabFolder)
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
        Set-Content -LiteralPath (Join-Path $root 'framework/runner/modules/Test.LabStorageSetup.psm1') -Value $setup
        $localStorage = @'
function Get-LocalLabStorageOS {
    if ($IsWindows) { return 'windows' }
    if ($IsMacOS) { return 'macos' }
    return 'linux'
}
function Get-LocalLabStorageShareName {
    param([string]$NetworkPath)
    return ($NetworkPath -split '/')[-1]
}
function Get-LocalLabStorageSharePath {
    param([string]$ShareName, [string]$Platform)
    if ($ShareName -ne 'yuruna.images' -or -not $Platform) { throw 'The fixture only exposes the local image storage.' }
    $path = Join-Path $PSScriptRoot '../../../image-export.txt'
    if (Test-Path -LiteralPath $path) { return [IO.File]::ReadAllText($path) }
}
function Remove-LocalLabStorageShare {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$ShareName, [hashtable]$ExpectedPath)
    $path = Join-Path $PSScriptRoot '../../../image-export.txt'
    if ($ExpectedPath[$ShareName] -cne [IO.File]::ReadAllText($path)) { throw 'Unexpected image export target.' }
    if ($PSCmdlet.ShouldProcess($ShareName, 'Remove the fixture export')) { [IO.File]::Delete($path) }
    return @{ $ShareName = 'removed' }
}
Export-ModuleMember -Function Get-LocalLabStorageOS, Get-LocalLabStorageShareName, Get-LocalLabStorageSharePath, Remove-LocalLabStorageShare
'@
        Set-Content -LiteralPath (Join-Path $root 'framework/runner/modules/Test.LocalLabStorage.psm1') -Value $localStorage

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
function Assert-YurunaImagesNasPath {
    param([string]$NetworkPath, [hashtable]$Storage)
    if ($NetworkPath -notmatch '^//[^/]+/[^/]+/yuruna\.images$' -or -not $Storage['labFolder']) { throw 'Invalid shared images path.' }
}
function Get-PoolStorageLabMountPoint {
    param([string[]]$Exclude)
    $counter = Join-Path $PSScriptRoot '../../../mount-count.txt'
    $number = [int][IO.File]::ReadAllText($counter)
    [IO.File]::WriteAllText($counter, [string]($number + 1))
    $name = if ($number -eq 0) { 'pool-mount' } else { 'stash-mount' }
    return [IO.Path]::GetFullPath((Join-Path $PSScriptRoot "../../../$name"))
}
function Connect-YurunaPoolStorage {
    [CmdletBinding(SupportsShouldProcess)]
    param([pscustomobject]$Config, [securestring]$SecurePassword, [switch]$Temporary, [switch]$SkipWriteProbe)
    Write-FixtureCall 'Connect-YurunaPoolStorage' "$($Config.NetworkPath)|$($Config.NetworkUser)|$($Config.LocalPath)|$Temporary"
    if (-not $Temporary -or -not $SkipWriteProbe -or $SecurePassword.Length -eq 0) { throw 'Expected a temporary inspection mount with saved credentials and no write probe.' }
    if ($env:YURUNA_REMOVE_FIXTURE_FAIL -and $Config.NetworkPath -eq $env:YURUNA_REMOVE_FIXTURE_FAIL) { return $false }
    if ($env:YURUNA_REMOVE_FIXTURE_NESTED_PARENT -and $Config.NetworkPath -like '//ypool-nas/work*') {
        $null = New-Item -ItemType Directory -Path $Config.LocalPath -Force
        if ($Config.NetworkPath -eq '//ypool-nas/work/nested') {
            $source = if ($env:YURUNA_REMOVE_FIXTURE_NESTED_PARENT -eq 'link') {
                Join-Path $PSScriptRoot '../../../nested-outside'
            } else { Join-Path $PSScriptRoot '../../../pool-backing/nested' }
            foreach ($child in @(Get-ChildItem -LiteralPath $source -Force)) {
                Copy-Item -LiteralPath $child.FullName -Destination $Config.LocalPath -Recurse -Force
            }
        } elseif ($env:YURUNA_REMOVE_FIXTURE_NESTED_PARENT -eq 'link') {
            $linkType = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
            $null = New-Item -ItemType $linkType -Path (Join-Path $Config.LocalPath 'nested') -Target (Join-Path $PSScriptRoot '../../../nested-outside')
        } else {
            foreach ($child in @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot '../../../pool-backing') -Force)) {
                Copy-Item -LiteralPath $child.FullName -Destination $Config.LocalPath -Recurse -Force
            }
        }
        $script:Mounted[$Config.LocalPath] = $Config.NetworkPath
        return $true
    }
    if ($env:YURUNA_REMOVE_FIXTURE_SAME_SHARE) {
        # Both aliases must see the same live directory, including tag and empty folder removals.
        $linkType = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
        $backing = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../../pool-backing'))
        $null = New-Item -ItemType $linkType -Path $Config.LocalPath -Target $backing
        $script:Mounted[$Config.LocalPath] = $Config.NetworkPath
        return $true
    }
    $backing = $Config.LocalPath.Replace('-mount', '-backing')
    $null = New-Item -ItemType Directory -Path $Config.LocalPath -Force
    foreach ($child in @(Get-ChildItem -LiteralPath $backing -Force)) {
        Copy-Item -LiteralPath $child.FullName -Destination $Config.LocalPath -Recurse -Force
    }
    if ($env:YURUNA_REMOVE_FIXTURE_LINK_COMPONENT -and
        $Config.NetworkPath -eq "//y$($env:YURUNA_REMOVE_FIXTURE_LINK_COMPONENT)-nas/work") {
        Remove-Item -LiteralPath (Join-Path $Config.LocalPath 'syzygy') -Recurse -Force
        $outside = Join-Path $PSScriptRoot '../../../outside'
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
    # A mount listed only in the fixture's mount table has no backing tree.
    if ($MountPoint -notlike '*-mount') { return @{ Ok = $true; Detail = '' } }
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
                Join-Path $PSScriptRoot '../../../nested-outside'
            } elseif ($script:Mounted[$MountPoint] -eq '//ypool-nas/work/nested') {
                Join-Path $PSScriptRoot '../../../pool-backing/nested'
            } else { Join-Path $PSScriptRoot '../../../pool-backing' }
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
    if ($env:YURUNA_REMOVE_FIXTURE_SAME_SHARE) {
        [IO.Directory]::Delete($MountPoint, $false)
        $script:Mounted.Remove($MountPoint)
        return @{ Ok = $true; Detail = '' }
    }
    $backing = $MountPoint.Replace('-mount', '-backing')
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
    param([string]$Path, [int]$BudgetSeconds = 60)
    Write-FixtureCall 'Remove-PoolStorageTree' $Path
    if (-not $PSCmdlet.ShouldProcess($Path, 'Remove fixture tree')) { return $false }
    if ($env:YURUNA_REMOVE_FIXTURE_DELETE_FAIL -and $Path -like "*$env:YURUNA_REMOVE_FIXTURE_DELETE_FAIL*") {
        return $false
    }
    Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
    return $true
}
function Test-PoolStorageCifsHelper { return $true }
function Set-PoolStorageSudoers { return @{ Action = 'present'; Message = '' } }
function Get-PoolStorageMountLine {
    $lines = Join-Path $PSScriptRoot '../mount-lines.txt'
    if (Test-Path -LiteralPath $lines) { return @(Get-Content -LiteralPath $lines) }
    return @()
}
function ConvertFrom-PoolStorageMountLine {
    param([string]$MountLine)
    $m = [regex]::Match($MountLine, '^(?<remote>\S+) on (?<point>.+?) type ')
    if (-not $m.Success) { return $null }
    $bare = $m.Groups['remote'].Value.TrimStart('/') -replace '^[^@/]+@', ''
    return @{ Remote = $m.Groups['remote'].Value; RemoteBare = $bare; MountPoint = $m.Groups['point'].Value; HostName = $bare.Split('/')[0] }
}
function Get-PoolStorageComparableMountPoint { param([string]$Path) return "$Path".TrimEnd('/', '\') }
Export-ModuleMember -Function Get-PoolStorageUncPath, Assert-YurunaImagesNasPath, Get-PoolStorageLabMountPoint, Connect-YurunaPoolStorage, Get-PoolStorageLastMountError, Test-PoolStorageMountEntry, Dismount-PoolStorageShare, Dismount-PoolStorageLabMount, Remove-PoolStorageTree, Test-PoolStorageCifsHelper, Set-PoolStorageSudoers, Get-PoolStorageMountLine, ConvertFrom-PoolStorageMountLine, Get-PoolStorageComparableMountPoint
'@
        Set-Content -LiteralPath (Join-Path $root 'framework/runner/modules/Test.PoolStorage.psm1') -Value $pool

        $syzygy = @'
function Write-FixtureCall {
    param([string]$Name, [string]$Value)
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot '../calls.jsonl'), (@{ Name = $Name; Value = $Value } | ConvertTo-Json -Compress) + "`n")
}
function Get-SyzygyServiceVMStopTarget {
    param([string]$RepoRoot)
    $roles = [ordered]@{ 'download-agent' = 'DownloadAgent'; 'pool-control' = 'PoolControl'; stash = 'Stash'; 'caching-proxy' = 'Cache' }
    foreach ($key in $roles.Keys) {
        [pscustomobject]@{ Key = $key; StopScript = "Stop-$($roles[$key])VM.ps1"; VMName = "yuruna-$key-42"; State = 'running' }
    }
}
function Get-SyzygyActiveServiceVM {
    param([string]$RepoRoot, [string]$HostPlatform)
    Write-FixtureCall 'Get-SyzygyActiveServiceVM' $HostPlatform
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../inventory-fail')) { throw 'fixture VM inventory unavailable' }
    $targets = @(Get-SyzygyServiceVMStopTarget -RepoRoot $RepoRoot)
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../vm-restarted')) { return $targets[0] }
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../vms-stopped')) { return }
    $activeKeys = Join-Path $PSScriptRoot '../active-vms.txt'
    if (Test-Path -LiteralPath $activeKeys) {
        $keys = @(Get-Content -LiteralPath $activeKeys)
        return $targets | Where-Object Key -In $keys
    }
    return $targets
}
function Remove-SyzygyServiceVM {
    param([string]$RepoRoot, [object[]]$Target, [hashtable]$StopParameters)
    Write-FixtureCall 'Remove-SyzygyServiceVM' ($Target.VMName -join '|')
    foreach ($deployment in $Target) {
        & (Join-Path $RepoRoot "operate/service/$($deployment.StopScript)") -VMName $deployment.VMName -Confirm:$false
    }
    if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../stop-no-effect'))) {
        [IO.File]::WriteAllText((Join-Path $PSScriptRoot '../vms-stopped'), '')
    }
}
function Stop-SyzygyLocalService {
    param([string]$RepoRoot, [hashtable]$StopParameters)
    Write-FixtureCall 'Stop-SyzygyLocalService' "Confirm=$($StopParameters['Confirm'])"
}
function Get-SyzygyStorageBinding {
    param([string]$RepoRoot, $Config)
    $conflict = Test-Path -LiteralPath (Join-Path $PSScriptRoot '../storage-binding-conflict')
    return [pscustomobject]@{ Recorded = $conflict; Rebuild = $conflict }
}
Export-ModuleMember -Function Get-SyzygyServiceVMStopTarget, Get-SyzygyActiveServiceVM, Remove-SyzygyServiceVM, Stop-SyzygyLocalService, Get-SyzygyStorageBinding
'@
        Set-Content -LiteralPath (Join-Path $root 'framework/runner/modules/Test.Syzygy.psm1') -Value $syzygy
        $hostDetection = @'
function Get-HostPlatform {
    if ($env:YURUNA_REMOVE_FIXTURE_HOST_PLATFORM) { return $env:YURUNA_REMOVE_FIXTURE_HOST_PLATFORM }
    return 'host.ubuntu.kvm'
}
function Test-YurunaCanPrompt { return $true }
function Initialize-SudoCache {
    param([string[]]$Reasons)
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot '../calls.jsonl'), (@{ Name = 'Initialize-SudoCache'; Value = ($Reasons -join ',') } | ConvertTo-Json -Compress) + "`n")
    return $true
}
Export-ModuleMember -Function Get-HostPlatform, Test-YurunaCanPrompt, Initialize-SudoCache
'@
        Set-Content -LiteralPath (Join-Path $root 'framework/runner/modules/Test.HostDetection.psm1') -Value $hostDetection
        $extension = @'
function Get-YurunaMachineCredential { return 'stored-fixture' }
function Import-Extension { param([string]$Area, [switch]$RequireSingle) }
function Get-Password {
    param([string]$Username, [switch]$ReadOnly, [switch]$AsSecureString)
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot '../calls.jsonl'), (@{ Name = 'Get-Password'; Value = "$Username|$ReadOnly" } | ConvertTo-Json -Compress) + "`n")
    if (-not $ReadOnly) { throw 'Expected a read-only credential lookup.' }
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot "../missing-$Username")) { return $null }
    if ($AsSecureString) { return ConvertTo-SecureString 'fixture-password' -AsPlainText -Force }
    return 'fixture-password'
}
Export-ModuleMember -Function Get-YurunaMachineCredential, Get-Password, Import-Extension
'@
        Set-Content -LiteralPath (Join-Path $root 'framework/runner/modules/Test.Extension.psm1') -Value $extension

        $common = @'
function Test-YurunaCanPrompt { return $true }
function Test-AdministratorAccess { return $true }
function Initialize-SudoCache {
    param([string[]]$Reasons)
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot '../runner/calls.jsonl'), (@{ Name = 'Initialize-SudoCache'; Value = ($Reasons -join ',') } | ConvertTo-Json -Compress) + "`n")
    return $true
}
function Invoke-YurunaSudo {
    param([string[]]$Argument, [string]$Reason)
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot '../runner/calls.jsonl'), (@{ Name = 'Invoke-YurunaSudo'; Value = "$($Argument -join ' ')|$Reason" } | ConvertTo-Json -Compress) + "`n")
    $path = $Argument[-1]
    switch ($Argument[0]) {
        'rm' { Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction Stop }
        'rmdir' { [IO.Directory]::Delete($path, $false) }
        default { throw "fixture sudo has no stand-in for '$($Argument[0])'" }
    }
    return @{ ExitCode = 0; Output = ''; Blocked = $false }
}
Export-ModuleMember -Function Test-YurunaCanPrompt, Test-AdministratorAccess, Initialize-SudoCache, Invoke-YurunaSudo
'@
        Set-Content -LiteralPath (Join-Path $root 'framework/automation/Yuruna.Common.psm1') -Value $common
        # Read-YurunaYesNo is mocked in the suite's scope, which the script's
        # calls resolve to; the module only has to exist for the import.
        $globalization = @'
function Format-YurunaOperatorMessage {
    param([string]$Key, [hashtable]$Arguments)
    switch ($Key) {
        'runner.syzygy.images_retained' { "The shared images folder at $($Arguments.networkPath) will remain." }
        'runner.syzygy.images_manual_delete' { 'Delete it manually on the NAS server or through its network share.' }
        default { throw "Unknown fixture message $Key" }
    }
}
Export-ModuleMember -Function Format-YurunaOperatorMessage
'@
        Set-Content -LiteralPath (Join-Path $root 'framework/automation/Yuruna.Globalization.psm1') -Value $globalization

        $stop = @'
[CmdletBinding(SupportsShouldProcess)]
param([string]$VMName)
[IO.File]::AppendAllText((Join-Path $PSScriptRoot '../../framework/runner/calls.jsonl'), (@{ Name = [IO.Path]::GetFileName($PSCommandPath); Value = $VMName } | ConvertTo-Json -Compress) + "`n")
if (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../../framework/runner/stop-fail')) { throw 'fixture VM stop refused' }
'@
        foreach ($role in 'DownloadAgent', 'PoolControl', 'Stash', 'Cache') {
            Set-Content -LiteralPath (Join-Path $root "operate/service/Stop-${role}VM.ps1") -Value $stop
        }

        return [pscustomobject]@{
            Root = $root
            Script = Join-Path $root 'operate/lab/Remove-Syzygy.ps1'
            Config = Join-Path $root 'operate/test.config.yml'
            Vault = Join-Path $root 'data/extension/authentication/vault.yml'
            Pool = Join-Path $root 'pool-backing'
            Stash = Join-Path $root 'stash-backing'
            Local = Join-Path $root 'local-backing'
            Calls = Join-Path $root 'framework/runner/calls.jsonl'
        }
    }

    function Read-YurunaYesNo {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'The signature is what the mocks bind to; the body only refuses an unmocked call.')]
        param([string]$Question, [switch]$DefaultYes, [switch]$Destructive)
        throw 'Read-YurunaYesNo must be mocked.'
    }

    function Read-RemoveSyzygyCallLog {
        param([Parameter(Mandatory)][string]$Path)
        if (-not (Test-Path -LiteralPath $Path)) { return @() }
        return @(Get-Content -LiteralPath $Path | ConvertFrom-Json)
    }

    function Set-RemoveFixturePoolDelete {
        [CmdletBinding(SupportsShouldProcess)]
        param([scriptblock]$Action)
        # The local file system cannot simulate a remote SMB client.
        if (-not $PSCmdlet.ShouldProcess($script:Fixture.Script, 'Simulate the NAS response')) { return }
        $source = [IO.File]::ReadAllText($script:Fixture.Script)
        $delete = '[IO.Directory]::Delete($Path, $false)'
        $replacement = 'if ([IO.Path]::GetFileName($Path) -eq "yuruna.pool") { ' + $Action + ' } else { ' + $delete + ' }'
        $start = $source.IndexOf('function Remove-SyzygyEmptyDirectory')
        $call = $source.IndexOf($delete, $start)
        [IO.File]::WriteAllText($script:Fixture.Script, $source.Remove($call, $delete.Length).Insert($call, $replacement))
    }

    function Confirm-RemoveFixtureUnchanged {
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object { $_.Name -like 'Stop-*VM.ps1' -or
                $_.Name -in 'Remove-SyzygyServiceVM', 'Stop-SyzygyLocalService', 'Dismount-SyzygyLabStorage', 'Remove-PoolStorageTree', 'Invoke-YurunaSudo' }).Count | Should -Be 0
        @($calls | Where-Object { $_.Name -eq 'Dismount-PoolStorageShare' -and $_.Value -notin @(
                    (Join-Path $script:Fixture.Root 'pool-mount'), (Join-Path $script:Fixture.Root 'stash-mount')) }).Count | Should -Be 0
        [IO.File]::ReadAllText($script:Fixture.Config) | Should -BeExactly $script:SavedConfig
        [IO.File]::ReadAllText($script:Fixture.Vault) | Should -BeExactly $script:SavedVault
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash/stash.txt') | Should -BeTrue
    }
}

Describe 'Remove-Syzygy lab deletion' {
    BeforeEach {
        $script:SavedEnvironment = Save-YurunaTestEnvironment -Name @(
            'YURUNA_REMOVE_FIXTURE_FAIL', 'YURUNA_REMOVE_FIXTURE_SAME_SHARE',
            'YURUNA_REMOVE_FIXTURE_LINK_COMPONENT', 'YURUNA_REMOVE_FIXTURE_DELETE_FAIL',
            'YURUNA_REMOVE_FIXTURE_NESTED_PARENT', 'YURUNA_REMOVE_FIXTURE_HOST_PLATFORM', 'YURUNA_REMOVE_FIXTURE_CALLS')
        $script:Fixture = New-RemoveSyzygyFixture -TestRoot $TestDrive
        $script:SavedConfig = [IO.File]::ReadAllText($script:Fixture.Config)
        $script:SavedVault = [IO.File]::ReadAllText($script:Fixture.Vault)
        $env:YURUNA_REMOVE_FIXTURE_FAIL = $null
        $env:YURUNA_REMOVE_FIXTURE_SAME_SHARE = $null
        $env:YURUNA_REMOVE_FIXTURE_LINK_COMPONENT = $null
        $env:YURUNA_REMOVE_FIXTURE_DELETE_FAIL = $null
        $env:YURUNA_REMOVE_FIXTURE_NESTED_PARENT = $null
        $env:YURUNA_REMOVE_FIXTURE_HOST_PLATFORM = $null
        $env:YURUNA_REMOVE_FIXTURE_CALLS = $script:Fixture.Calls
        Mock Read-YurunaYesNo {
            if (-not $Destructive) { throw "A removal question must be asked as destructive: $Question" }
            $answer = if ($Question -like '*tagged by another*') { 'FOREIGN' }
                elseif ($Question -like '*without a syzygy.tag*') { 'UNTAGGED' }
                else { 'DELETE' }
            [IO.File]::AppendAllText($env:YURUNA_REMOVE_FIXTURE_CALLS, (@{ Name = 'Read-YurunaYesNo'; Value = $answer } | ConvertTo-Json -Compress) + "`n")
            Write-Information "Fixture prompt: $answer" -InformationAction Continue
            return $true
        }
    }
    AfterEach {
        Restore-YurunaTestEnvironment -Saved $script:SavedEnvironment
    }

    It 'deletes saved tier roots and empty LabFolders while preserving parents and configuration' {
        $records = @(& $script:Fixture.Script -Confirm:$false 6>&1)
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/other/keep.txt') | Should -BeTrue
        Test-Path -LiteralPath $script:Fixture.Pool | Should -BeTrue
        Test-Path -LiteralPath $script:Fixture.Stash | Should -BeTrue
        [IO.File]::ReadAllText($script:Fixture.Config) | Should -BeExactly $script:SavedConfig
        [IO.File]::ReadAllText($script:Fixture.Vault) | Should -BeExactly $script:SavedVault
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -in 'Read-LabFolder', 'Read-LabStorageText', 'Read-LabNasPassword').Count | Should -Be 0
        @($calls | Where-Object Name -eq 'Get-Password').Value | Should -Be @('pool-user|True', 'stash-user|True')
        @($calls | Where-Object Name -like 'Stop-*VM.ps1').Count | Should -Be 4
        @($calls | Where-Object Name -eq 'Remove-PoolStorageTree' | ForEach-Object { $_.Value.Replace('\', '/') }) | Should -Be @(
            (Join-Path $script:Fixture.Root 'pool-mount/syzygy/ubuntu/yuruna.pool/pool.txt').Replace('\', '/'),
            (Join-Path $script:Fixture.Root 'stash-mount/syzygy/ubuntu/yuruna.stash/stash.txt').Replace('\', '/'))
        @($calls | Where-Object Name -eq 'Read-YurunaYesNo').Value | Should -Be @('DELETE')
        ($records -join "`n") | Should -Match ([regex]::Escape('//ypool-nas/work/syzygy/ubuntu/yuruna.pool'))
        ($records -join "`n") | Should -Match ([regex]::Escape('//ystash-nas/work/syzygy/ubuntu/yuruna.stash'))
    }

    It 'preserves unrelated contents beside both verified tier roots' {
        Set-Content -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/keep.txt') -Value 'other pool data'
        Set-Content -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/keep.txt') -Value 'other stash data'
        & $script:Fixture.Script -Confirm:$false 6>$null
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash') | Should -BeFalse
        Get-Content -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/keep.txt') -Raw | Should -Match 'other pool data'
        Get-Content -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/keep.txt') -Raw | Should -Match 'other stash data'
    }

    It 'warns about the retained shared images without opening its NAS connection' {
        $networkPath = '//images-nas/work/yuruna.images'
        $backing = Join-Path $script:Fixture.Root 'images-backing/yuruna.images'
        [void][IO.Directory]::CreateDirectory($backing)
        $image = Join-Path $backing 'peer-image.iso'
        [IO.File]::WriteAllText($image, 'peer lab image')
        $script:SavedConfig = $script:SavedConfig.Replace('  labFolder: syzygy/ubuntu',
            "  labFolder: syzygy/ubuntu`n  imageStorageNetworkPath: $networkPath`n  imageStorageSmbAccount: nonexistent-images-account")
        [IO.File]::WriteAllText($script:Fixture.Config, $script:SavedConfig)

        $records = @(& $script:Fixture.Script -Confirm:$false 3>&1 6>&1)

        ($records -join "`n") | Should -Match ([regex]::Escape("The shared images folder at $networkPath will remain."))
        ($records -join "`n") | Should -Match ([regex]::Escape('Delete it manually on the NAS server or through its network share.'))
        [IO.File]::ReadAllText($image) | Should -BeExactly 'peer lab image'
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu') | Should -BeFalse
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object { $_.Value -match 'images-nas|nonexistent-images-account' }).Count | Should -Be 0
    }

    It 'withdraws the saved local image storage and deletes its sibling directory after tag confirmation' {
        $localTarget = Join-Path $script:Fixture.Local 'syzygy/ubuntu'
        $images = Join-Path $localTarget 'yuruna.images'
        [void][IO.Directory]::CreateDirectory($images)
        [IO.File]::WriteAllText((Join-Path $images 'local-image.iso'), 'local lab image')
        $export = Join-Path $script:Fixture.Root 'image-export.txt'
        [IO.File]::WriteAllText($export, $images)
        $script:SavedConfig = $script:SavedConfig.Replace('  labFolder: syzygy/ubuntu',
            "  labFolder: syzygy/ubuntu`n  labStorageRoot: $($script:Fixture.Local)`n  imageStorageNetworkPath: //yimages-nas/yuruna.images")
        [IO.File]::WriteAllText($script:Fixture.Config, $script:SavedConfig)

        & $script:Fixture.Script -Confirm:$false 3>$null 6>$null

        Test-Path -LiteralPath $images | Should -BeFalse
        Test-Path -LiteralPath $export | Should -BeFalse
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Read-YurunaYesNo').Value | Should -Be @('DELETE', 'UNTAGGED')
    }

    It 'preserves empty <Storage> LabFolders when no tier in them was verified' -ForEach @(
        @{ Storage = 'local' }
        @{ Storage = 'NAS' }
    ) {
        if ($Storage -eq 'local') {
            $script:SavedConfig = $script:SavedConfig.Replace('  labFolder: syzygy/ubuntu', "  labFolder: syzygy/ubuntu$([Environment]::NewLine)  labStorageRoot: $($script:Fixture.Local)")
            [IO.File]::WriteAllText($script:Fixture.Config, $script:SavedConfig)
            $labFolders = @(Join-Path $script:Fixture.Local 'syzygy/ubuntu')
            $pool = $labFolders[0]
            $stash = $labFolders[0]
        } else {
            $pool = Join-Path $script:Fixture.Pool 'syzygy/ubuntu'
            $stash = Join-Path $script:Fixture.Stash 'syzygy/ubuntu'
            $labFolders = @($pool, $stash)
        }
        Remove-Item -LiteralPath (Join-Path $pool 'yuruna.pool'), (Join-Path $stash 'yuruna.stash') -Recurse -Force
        & $script:Fixture.Script -Confirm:$false 6>$null
        foreach ($folder in $labFolders) {
            Test-Path -LiteralPath $folder -PathType Container | Should -BeTrue
            @(Get-ChildItem -LiteralPath $folder -Force).Count | Should -Be 0
        }
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -in 'Remove-PoolStorageTree', 'Invoke-YurunaSudo').Count | Should -Be 0
    }

    It 'refuses an existing <TagState> tier before any teardown' -ForEach @(
        @{ TagState = 'malformed-tag' }
        @{ TagState = 'directory-tag' }
    ) {
        $tagPath = Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash/syzygy.tag'
        switch ($TagState) {
            'malformed-tag' { [IO.File]::WriteAllText($tagPath, ('B' * 64)) }
            'directory-tag' {
                [IO.File]::Delete($tagPath)
                $null = New-Item -ItemType Directory -Path $tagPath
            }
        }
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*tag*'
        Should -Invoke Read-YurunaYesNo -Times 1 -Exactly -ParameterFilter { $Question -like 'Permanently remove the listed *' }
        Should -Invoke Read-YurunaYesNo -Times 1 -Exactly
        Confirm-RemoveFixtureUnchanged
    }

    It 'leaves the lab running and skips storage inspection when the first confirmation is declined' {
        Mock Read-YurunaYesNo { return $false }
        $records = @(& $script:Fixture.Script -Confirm:$false 6>&1)
        ($records -join "`n") | Should -Match 'Removal canceled'
        Should -Invoke Read-YurunaYesNo -Times 1 -Exactly -ParameterFilter { $Question -like 'Permanently remove the listed *' }
        Confirm-RemoveFixtureUnchanged
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -in 'Get-Password', 'Connect-YurunaPoolStorage', 'Dismount-PoolStorageShare').Count | Should -Be 0
    }

    It 'refuses changed storage covered by an existing successful binding without mounting or stopping' {
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'framework/runner/storage-binding-conflict') -Value ''
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*storage*'
        Should -Invoke Read-YurunaYesNo -Times 0 -Exactly
        Confirm-RemoveFixtureUnchanged
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -in 'Connect-YurunaPoolStorage', 'Get-Password').Count | Should -Be 0
    }

    It 'refuses a missing saved NAS credential without requesting new credentials' {
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'framework/runner/missing-stash-user') -Value ''
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*stash-user*'
        Should -Invoke Read-YurunaYesNo -Times 1 -Exactly
        Confirm-RemoveFixtureUnchanged
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -in 'Read-LabFolder', 'Read-LabStorageText', 'Read-LabNasPassword').Count | Should -Be 0
    }

    It 'refuses an unreadable tag even when the other local tier is verified' {
        $script:SavedConfig = $script:SavedConfig.Replace('  labFolder: syzygy/ubuntu', "  labFolder: syzygy/ubuntu`n  labStorageRoot: $($script:Fixture.Local)")
        [IO.File]::WriteAllText($script:Fixture.Config, $script:SavedConfig)
        $tag = Join-Path $script:Fixture.Local 'syzygy/ubuntu/yuruna.stash/syzygy.tag'
        $stream = [IO.File]::Open($tag, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try { { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*tag*' }
        finally { $stream.Dispose() }
        Should -Invoke Read-YurunaYesNo -Times 1 -Exactly
        Confirm-RemoveFixtureUnchanged
        Test-Path -LiteralPath (Join-Path $script:Fixture.Local 'syzygy/ubuntu/yuruna.pool/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Local 'syzygy/ubuntu/yuruna.stash/stash.txt') | Should -BeTrue
    }

    It 'checks and stops the running guests before deleting <Storage> storage on <FixtureHost>' -ForEach @(
        @{ FixtureHost = 'host.macos.utm'; Storage = 'NAS' }
        @{ FixtureHost = 'host.windows.hyper-v'; Storage = 'NAS' }
        @{ FixtureHost = 'host.ubuntu.kvm'; Storage = 'NAS' }
        @{ FixtureHost = 'host.macos.utm'; Storage = 'local' }
        @{ FixtureHost = 'host.windows.hyper-v'; Storage = 'local' }
        @{ FixtureHost = 'host.ubuntu.kvm'; Storage = 'local' }
    ) {
        $env:YURUNA_REMOVE_FIXTURE_HOST_PLATFORM = $FixtureHost
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'framework/runner/active-vms.txt') -Value @('stash', 'download-agent')
        if ($Storage -eq 'local' -and $IsLinux) {
            Mock Get-Content $script:ReadFixtureContent
            Mock Get-Content {
                $root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $env:YURUNA_REMOVE_FIXTURE_CALLS))
                $local = Join-Path $root 'local-backing'
                "41 21 0:30 / $local rw - ext4 /dev/fixture-local rw"
                $sibling = Join-Path $local 'syzygy/other'
                "42 41 0:31 / $sibling rw - tmpfs fixture-sibling rw"
            } -ParameterFilter { $LiteralPath -eq '/proc/self/mountinfo' }
        }
        if ($Storage -eq 'local') {
            $script:SavedConfig = $script:SavedConfig.Replace('  labFolder: syzygy/ubuntu', "  labFolder: syzygy/ubuntu`n  labStorageRoot: $($script:Fixture.Local)")
            [IO.File]::WriteAllText($script:Fixture.Config, $script:SavedConfig)
        }

        $records = @(& $script:Fixture.Script -Confirm:$false 6>&1)
        $output = $records -join "`n"
        $output | Should -Match 'yuruna-download-agent-42'
        $output | Should -Match 'yuruna-stash-42'
        $output | Should -Not -Match 'yuruna-(pool-control|caching-proxy)-42'
        $stopPrompt = $output.IndexOf('Fixture prompt: DELETE', [StringComparison]::Ordinal)
        $stopPrompt | Should -BeGreaterThan ($output.IndexOf('yuruna-download-agent-42', [StringComparison]::Ordinal))
        $stopPrompt | Should -BeGreaterThan ($output.IndexOf('yuruna-stash-42', [StringComparison]::Ordinal))
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Get-SyzygyActiveServiceVM').Value | Should -Contain $FixtureHost
        @($calls | Where-Object Name -eq 'Remove-SyzygyServiceVM').Value | Should -Be @('yuruna-download-agent-42|yuruna-stash-42')
        @($calls | Where-Object Name -like 'Stop-*VM.ps1').Value | Should -Be @('yuruna-download-agent-42', 'yuruna-stash-42')
        $operations = @($calls | ForEach-Object {
            if ($_.Name -eq 'Read-YurunaYesNo') { $_.Value }
            elseif ($_.Name -in 'Remove-SyzygyServiceVM', 'Stop-SyzygyLocalService', 'Dismount-SyzygyLabStorage', 'Remove-PoolStorageTree', 'Invoke-YurunaSudo') { $_.Name }
        })
        # The local tree holds files the share accounts own, so only an
        # Administrator or root can delete it.
        $treeRemoval = if ($Storage -eq 'local' -and -not $IsWindows) { 'Invoke-YurunaSudo' } else { 'Remove-PoolStorageTree' }
        @($calls | Where-Object Name -eq 'Stop-SyzygyLocalService').Value | Should -Be @('Confirm=False')
        $teardownPrefix = @('DELETE', 'Remove-SyzygyServiceVM', 'Stop-SyzygyLocalService')
        $operations[0..2] | Should -Be $teardownPrefix
        [Array]::LastIndexOf($operations, 'Dismount-SyzygyLabStorage') | Should -BeLessThan ([Array]::IndexOf($operations, $treeRemoval))
        if ($Storage -eq 'local') {
            $localTarget = Join-Path $script:Fixture.Local 'syzygy/ubuntu'
            @($calls | Where-Object Name -in 'Read-LabNasPassword', 'Get-Password', 'Connect-YurunaPoolStorage').Count | Should -Be 0
            @($calls | Where-Object Name -eq 'Dismount-SyzygyLabStorage' | ForEach-Object { [IO.Path]::GetFullPath($_.Value) }) | Should -Be @(
                (Join-Path $localTarget 'yuruna.pool'), (Join-Path $localTarget 'yuruna.stash'))
            Test-Path -LiteralPath $localTarget | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $script:Fixture.Local 'syzygy/other/keep.txt') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool/pool.txt') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash/stash.txt') | Should -BeTrue
        } else {
            @($calls | Where-Object Name -eq 'Dismount-SyzygyLabStorage').Value |
                Should -Be @('//ypool-nas/work/syzygy/ubuntu/yuruna.pool|//ystash-nas/work/syzygy/ubuntu/yuruna.stash')
            Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu') | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu') | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/other/keep.txt') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $script:Fixture.Local 'syzygy/ubuntu/yuruna.pool/pool.txt') | Should -BeTrue
        }
        [IO.File]::ReadAllText($script:Fixture.Config) | Should -BeExactly $script:SavedConfig
        [IO.File]::ReadAllText($script:Fixture.Vault) | Should -BeExactly $script:SavedVault
    }

    It 'removes the local tier roots and empty named LabFolder with sudo' -Skip:$IsWindows {
        # The fixture refuses the operator's own delete of the local tree, as
        # the file system does for files the pool and stash accounts own.
        $env:YURUNA_REMOVE_FIXTURE_DELETE_FAIL = 'local-backing'
        $script:SavedConfig = $script:SavedConfig.Replace('  labFolder: syzygy/ubuntu', "  labFolder: syzygy/ubuntu`n  labStorageRoot: $($script:Fixture.Local)")
        [IO.File]::WriteAllText($script:Fixture.Config, $script:SavedConfig)
        Remove-Item -LiteralPath (Join-Path $script:Fixture.Local 'syzygy/other') -Recurse -Force
        $localTarget = Join-Path $script:Fixture.Local 'syzygy/ubuntu'

        $records = @(& $script:Fixture.Script -Confirm:$false 6>&1)

        Test-Path -LiteralPath $localTarget | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Fixture.Local 'syzygy') | Should -BeTrue
        Test-Path -LiteralPath $script:Fixture.Local | Should -BeTrue
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 0
        @($calls | Where-Object Name -eq 'Invoke-YurunaSudo' | ForEach-Object { $_.Value.Split('|')[0] }) | Should -Be @(
            "rm -rf -- $(Join-Path $localTarget 'yuruna.pool/pool.txt')"
            "rmdir -- $(Join-Path $localTarget 'yuruna.pool')"
            "rm -rf -- $(Join-Path $localTarget 'yuruna.stash/stash.txt')"
            "rmdir -- $(Join-Path $localTarget 'yuruna.stash')"
            "rmdir -- $localTarget")
        @($calls | Where-Object Name -eq 'Initialize-SudoCache').Count | Should -BeGreaterThan 0
        ($records -join "`n") | Should -Match ([regex]::Escape((Join-Path $localTarget 'yuruna.pool')))
        [IO.File]::ReadAllText($script:Fixture.Config) | Should -BeExactly $script:SavedConfig
    }

    It 'asks only to delete when no Syzygy guest is active' {
        [IO.File]::WriteAllText((Join-Path $script:Fixture.Root 'framework/runner/active-vms.txt'), '')
        & $script:Fixture.Script -Confirm:$false 6>$null
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Read-YurunaYesNo').Value | Should -Be @('DELETE')
        @($calls | Where-Object Name -eq 'Remove-SyzygyServiceVM').Count | Should -Be 0
        @($calls | Where-Object Name -like 'Stop-*VM.ps1').Count | Should -Be 0
        @($calls | Where-Object Name -eq 'Stop-SyzygyLocalService').Count | Should -Be 0
        @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 2
    }

    It 'leaves both trees, VMs, services, and host mappings intact when foreign-tag approval is declined' {
        $foreignTag = Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash/syzygy.tag'
        Set-Content -LiteralPath $foreignTag -Value $script:ForeignHostTag
        Mock Read-YurunaYesNo { return $false } -ParameterFilter { $Question -like '*tagged by another*' }
        & $script:Fixture.Script -Confirm:$false 3>$null 6>$null
        Should -Invoke Read-YurunaYesNo -Times 1 -Exactly -ParameterFilter { $Question -like 'Permanently remove the listed *' }
        Should -Invoke Read-YurunaYesNo -Times 1 -Exactly -ParameterFilter { $Question -like '*tagged by another*' }
        Confirm-RemoveFixtureUnchanged
        Get-Content -LiteralPath $foreignTag | Should -BeExactly $script:ForeignHostTag
    }

    It 'requires both confirmations before any teardown with <Pool> pool and <Stash> stash tags' -ForEach @(
        @{ Pool = 'local'; Stash = 'foreign'; Second = 'FOREIGN' }
        @{ Pool = 'local'; Stash = 'missing'; Second = 'UNTAGGED' }
        @{ Pool = 'missing'; Stash = 'missing'; Second = 'UNTAGGED' }
        @{ Pool = 'foreign'; Stash = 'missing'; Second = 'FOREIGN' }
    ) {
        $poolTag = Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool/syzygy.tag'
        $stashTag = Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash/syzygy.tag'
        if ($Pool -eq 'missing') { [IO.File]::Delete($poolTag) }
        if ($Pool -eq 'foreign') { [IO.File]::WriteAllText($poolTag, $script:ForeignHostTag) }
        if ($Stash -eq 'missing') { [IO.File]::Delete($stashTag) }
        if ($Stash -eq 'foreign') { [IO.File]::WriteAllText($stashTag, $script:ForeignHostTag) }
        $records = @(& $script:Fixture.Script -Confirm:$false 3>&1 6>&1)
        $messages = $records -join "`n"
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        $effects = @($calls | ForEach-Object {
            if ($_.Name -eq 'Read-YurunaYesNo') { $_.Value }
            elseif ($_.Name -in 'Connect-YurunaPoolStorage', 'Remove-SyzygyServiceVM', 'Stop-SyzygyLocalService',
                'Dismount-SyzygyLabStorage', 'Remove-PoolStorageTree') { $_.Name }
        })
        $effects | Should -Be @('DELETE', 'Connect-YurunaPoolStorage', 'Connect-YurunaPoolStorage', $Second,
            'Remove-SyzygyServiceVM', 'Stop-SyzygyLocalService',
            'Dismount-SyzygyLabStorage', 'Remove-PoolStorageTree', 'Remove-PoolStorageTree')
        Should -Invoke Read-YurunaYesNo -Times 2 -Exactly -ParameterFilter { $Destructive -and -not $DefaultYes }
        $messages | Should -Match ([regex]::Escape('//ystash-nas/work/syzygy/ubuntu/yuruna.stash'))
        if ($Stash -eq 'missing') {
            $warnings = @($records | Where-Object { $_ -is [Management.Automation.WarningRecord] -and $_.Message -like '*syzygy.tag*' })
            $warnings.Count | Should -Be 1
            $warningStart = $messages.IndexOf($warnings[0].Message, [StringComparison]::Ordinal)
            $promptStart = $messages.IndexOf("Fixture prompt: $Second", [StringComparison]::Ordinal)
            $promptStart | Should -BeGreaterThan $warningStart
            $notice = $messages.Substring($warningStart, $promptStart - $warningStart)
            $notice | Should -Match ([regex]::Escape('//ystash-nas/work/syzygy/ubuntu/yuruna.stash'))
            if ($Pool -eq 'missing') {
                $notice | Should -Match ([regex]::Escape('//ypool-nas/work/syzygy/ubuntu/yuruna.pool'))
            }
            Should -Invoke Read-YurunaYesNo -Times 1 -Exactly -ParameterFilter { $Question -like '*without a syzygy.tag*' }
        }
        if ($Pool -eq 'foreign') {
            Should -Invoke Read-YurunaYesNo -Times 1 -Exactly -ParameterFilter { $Question -like '*tagged by another*' }
        }
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/other/keep.txt') | Should -BeTrue
        [IO.File]::ReadAllText($script:Fixture.Config) | Should -BeExactly $script:SavedConfig
        [IO.File]::ReadAllText($script:Fixture.Vault) | Should -BeExactly $script:SavedVault
    }

    It 'leaves both trees and the lab running when approval for an untagged tier is declined' {
        $tag = Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash/syzygy.tag'
        [IO.File]::Delete($tag)
        Mock Read-YurunaYesNo { return $false } -ParameterFilter { $Question -like '*without a syzygy.tag*' }
        $records = @(& $script:Fixture.Script -Confirm:$false 3>&1 6>&1)
        ($records -join "`n") | Should -Match 'Removal canceled'
        Should -Invoke Read-YurunaYesNo -Times 2 -Exactly -ParameterFilter { $Destructive -and -not $DefaultYes }
        Confirm-RemoveFixtureUnchanged
        Test-Path -LiteralPath $tag | Should -BeFalse
    }

    It 'refuses all teardown when a tier tag is <Change> during confirmation' -ForEach @(
        @{ Change = 'replaced' }
        @{ Change = 'removed' }
        @{ Change = 'added' }
    ) {
        $poolTag = Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool/syzygy.tag'
        $stashTag = Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash/syzygy.tag'
        [IO.File]::WriteAllText($poolTag, $script:ForeignHostTag)
        if ($Change -eq 'added') { [IO.File]::Delete($stashTag) }
        Mock Read-YurunaYesNo {
            $root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $env:YURUNA_REMOVE_FIXTURE_CALLS))
            $mountedTag = Join-Path $root 'stash-mount/syzygy/ubuntu/yuruna.stash/syzygy.tag'
            if ($Change -eq 'removed') { [IO.File]::Delete($mountedTag) }
            else { [IO.File]::WriteAllText($mountedTag, ('b' * 64)) }
            return $true
        } -ParameterFilter { $Question -like '*tagged by another*' }
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*storage identity*'
        Confirm-RemoveFixtureUnchanged
    }

    It 'preserves storage when the host cannot verify whether Syzygy guests are active' {
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'framework/runner/inventory-fail') -Value ''
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*fixture VM inventory unavailable*'
        Should -Invoke Read-YurunaYesNo -Times 0 -Exactly
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -in 'Read-LabFolder', 'Connect-YurunaPoolStorage').Count | Should -Be 0
        @($calls | Where-Object Name -in 'Remove-SyzygyServiceVM', 'Dismount-SyzygyLabStorage', 'Remove-PoolStorageTree').Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash/stash.txt') | Should -BeTrue
    }

    It 'refuses deletion when a guest remains active after the stop workflow' {
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'framework/runner/stop-no-effect') -Value ''
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*yuruna-download-agent-42*'
        Should -Invoke Read-YurunaYesNo -Times 1 -Exactly -ParameterFilter { $Question -like 'Permanently remove the listed *' }
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -like 'Stop-*VM.ps1').Count | Should -Be 4
        @($calls | Where-Object Name -in 'Stop-SyzygyLocalService', 'Dismount-SyzygyLabStorage', 'Remove-PoolStorageTree').Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash/stash.txt') | Should -BeTrue
    }

    It 'refuses all teardown when an unapproved guest starts during final confirmation' {
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'framework/runner/active-vms.txt') -Value @('stash')
        Mock Read-YurunaYesNo {
            [IO.File]::WriteAllText((Join-Path ([IO.Path]::GetDirectoryName($env:YURUNA_REMOVE_FIXTURE_CALLS)) 'vm-restarted'), '')
            return $true
        } -ParameterFilter { $Question -like 'Permanently remove *' }
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*yuruna-download-agent-42*'
        Confirm-RemoveFixtureUnchanged
    }

    It 'preserves both trees when an affected host mount is busy' {
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'framework/runner/release-fail') -Value ''
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*fixture storage mount is busy*'
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Dismount-SyzygyLabStorage').Count | Should -Be 1
        @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash/stash.txt') | Should -BeTrue
    }

    It 'loads the updated NAS helper already imported in this PowerShell session' {
        $modulePath = Join-Path $script:Fixture.Root 'framework/runner/modules/Test.PoolStorage.psm1'
        $updatedModule = [IO.File]::ReadAllText($modulePath)
        $oldModule = $updatedModule.Replace('    Write-FixtureCall ''Connect-YurunaPoolStorage''', '    throw ''stale fixture NAS helper'' #')
        try {
            try {
                [IO.File]::WriteAllText($modulePath, $oldModule)
                Import-Module $modulePath -Global -Force -DisableNameChecking
            } finally { [IO.File]::WriteAllText($modulePath, $updatedModule) }

            Set-Content -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash/syzygy.tag') -Value $script:ForeignHostTag
            Mock Read-YurunaYesNo { return $false } -ParameterFilter { $Question -like '*tagged by another*' }
            & $script:Fixture.Script -Confirm:$false 6>$null

            $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
            @($calls | Where-Object Name -eq 'Connect-YurunaPoolStorage').Count | Should -Be 2
            @($calls | Where-Object Name -eq 'Dismount-PoolStorageShare').Count | Should -Be 2
            @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 0
            Should -Invoke Read-YurunaYesNo -Times 1 -Exactly -ParameterFilter { $Question -like '*tagged by another*' }
            Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'pool-mount') | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'stash-mount') | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool/pool.txt') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash/stash.txt') | Should -BeTrue
        } finally {
            Get-Module Test.PoolStorage | Where-Object Path -EQ $modulePath | Remove-Module
        }
    }

    It 'removes both named tiers when the saved NAS paths use aliases of the same share' {
        $env:YURUNA_REMOVE_FIXTURE_SAME_SHARE = '1'
        $null = New-Item -ItemType Directory -Path (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.stash')
        Set-Content -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.stash/stash.txt') -Value 'same share stash data'
        Set-Content -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.stash/syzygy.tag') -Value $script:LocalHostTag
        & $script:Fixture.Script -Confirm:$false 6>$null
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu') | Should -BeFalse
        Test-Path -LiteralPath $script:Fixture.Pool | Should -BeTrue
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Connect-YurunaPoolStorage').Count | Should -Be 2
        @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 2
    }

    It 'refuses a linked LabFolder component without touching its outside target' {
        $env:YURUNA_REMOVE_FIXTURE_LINK_COMPONENT = 'pool'
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*linked directory*'
        Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'outside/survivor.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool/pool.txt') | Should -BeTrue
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object { $_.Name -eq 'Remove-PoolStorageTree' -and $_.Value -like '*pool-mount*' }).Count | Should -Be 0
    }

    It 'validates a linked second LabFolder before deleting the first tree' {
        $env:YURUNA_REMOVE_FIXTURE_LINK_COMPONENT = 'stash'
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*linked directory*'
        Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'outside/survivor.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash/stash.txt') | Should -BeTrue
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 0
        Should -Invoke Read-YurunaYesNo -Times 1 -Exactly -ParameterFilter { $Question -like 'Permanently remove the listed *' }
    }

    It 'refuses a linked directory in the selected NAS parent before deleting' {
        $env:YURUNA_REMOVE_FIXTURE_NESTED_PARENT = 'link'
        $script:SavedConfig = $script:SavedConfig.Replace('//ypool-nas/work/syzygy', '//ypool-nas/work/nested/syzygy')
        [IO.File]::WriteAllText($script:Fixture.Config, $script:SavedConfig)
        $null = New-Item -ItemType Directory -Path (Join-Path $script:Fixture.Root 'nested-outside/syzygy/ubuntu/yuruna.pool') -Force
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'nested-outside/syzygy/ubuntu/yuruna.pool/pool.txt') -Value 'outside pool data'
        $failure = $null
        try { & $script:Fixture.Script -Confirm:$false 6>$null } catch { $failure = $_.Exception.Message }
        Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'nested-outside/syzygy/ubuntu/yuruna.pool/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash/stash.txt') | Should -BeTrue
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 0
        Should -Invoke Read-YurunaYesNo -Times 1 -Exactly -ParameterFilter { $Question -like 'Permanently remove the listed *' }
        $failure | Should -Match 'linked directory'
    }

    It 'removes a LabFolder under an ordinary nested NAS parent while retaining the parent and siblings' {
        $env:YURUNA_REMOVE_FIXTURE_NESTED_PARENT = 'plain'
        $script:SavedConfig = $script:SavedConfig.Replace('//ypool-nas/work/syzygy', '//ypool-nas/work/nested/syzygy')
        [IO.File]::WriteAllText($script:Fixture.Config, $script:SavedConfig)
        $null = New-Item -ItemType Directory -Path (Join-Path $script:Fixture.Pool 'nested')
        Move-Item -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy') -Destination (Join-Path $script:Fixture.Pool 'nested')
        $null = New-Item -ItemType Directory -Path (Join-Path $script:Fixture.Pool 'outside') -Force
        Set-Content -LiteralPath (Join-Path $script:Fixture.Pool 'nested/syzygy/ubuntu/yuruna.pool/pool.txt') -Value 'nested pool data'
        Set-Content -LiteralPath (Join-Path $script:Fixture.Pool 'outside/keep.txt') -Value 'sibling data'
        & $script:Fixture.Script -Confirm:$false 6>$null
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'nested') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'nested/syzygy') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'nested/syzygy/ubuntu') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'outside/keep.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu') | Should -BeFalse
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object { $_.Name -eq 'Remove-PoolStorageTree' -and $_.Value.Replace('\', '/') -like '*/pool-mount/nested/syzygy/ubuntu/yuruna.pool/pool.txt' }).Count |
            Should -Be 1
    }

    It 'leaves both trees intact when a recorded service VM cannot stop' {
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'framework/runner/stop-fail') -Value ''
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*fixture VM stop refused*'
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash/stash.txt') | Should -BeTrue
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 0
    }

    It 'revalidates both mounts after <Stage> before deleting either tree' -ForEach @(
        @{ Stage = 'the final confirmation'; Marker = ''; ReleaseCount = 0; StopCount = 0 }
        @{ Stage = 'releasing the host mounts'; Marker = 'replace-stash-mount-on-release'; ReleaseCount = 1; StopCount = 4 }
    ) {
        if ($Marker) {
            Set-Content -LiteralPath (Join-Path $script:Fixture.Root "framework/runner/$Marker") -Value ''
        } else {
            Set-Content -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool/syzygy.tag') -Value $script:ForeignHostTag
            Mock Read-YurunaYesNo {
                [IO.File]::WriteAllText((Join-Path ([IO.Path]::GetDirectoryName($env:YURUNA_REMOVE_FIXTURE_CALLS)) 'stash-mount-replaced'), '')
                return $true
            } -ParameterFilter { $Question -like '*tagged by another*' }
        }
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*stash*mount*'
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -like 'Stop-*VM.ps1').Count | Should -Be $StopCount
        @($calls | Where-Object Name -eq 'Dismount-SyzygyLabStorage').Count | Should -Be $ReleaseCount
        @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 0
        @($calls | Where-Object Name -eq 'Dismount-PoolStorageShare' | ForEach-Object { [IO.Path]::GetFullPath($_.Value) }) |
            Should -Be @(Join-Path $script:Fixture.Root 'pool-mount')
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash/stash.txt') | Should -BeTrue
    }

    It 'attempts the other tier and preserves the failed tier tag for a retry' {
        $env:YURUNA_REMOVE_FIXTURE_DELETE_FAIL = 'pool-mount'
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*LabFolder removal was incomplete*'
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool/pool.txt') | Should -BeTrue
        Get-Content -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool/syzygy.tag') | Should -BeExactly $script:LocalHostTag
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu') | Should -BeFalse
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        # A tree that still has content after the short first pass gets the rest of the minute.
        @($calls | Where-Object { $_.Name -eq 'Remove-PoolStorageTree' -and $_.Value -like '*pool-mount*' }).Count | Should -Be 2
        @($calls | Where-Object { $_.Name -eq 'Remove-PoolStorageTree' -and $_.Value -like '*stash-mount*' }).Count | Should -Be 1
        [IO.File]::ReadAllText($script:Fixture.Config) | Should -BeExactly $script:SavedConfig

        $env:YURUNA_REMOVE_FIXTURE_DELETE_FAIL = $null
        [IO.File]::WriteAllText((Join-Path $script:Fixture.Root 'mount-count.txt'), '0')
        & $script:Fixture.Script -Confirm:$false 6>$null
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu') | Should -BeFalse
    }

    It 'shows a warning for a busy NAS directory and removes it after the client releases it' {
        Mock Start-Sleep {}
        Set-RemoveFixturePoolDelete {
            $code = if ($IsWindows) { 0x80070020 } else { 16 }
            $busy = [IO.IOException]::new("Resource busy : '$Path'", $code)
            throw [Management.Automation.MethodInvocationException]::new('Delete', $busy)
        }
        $pool = Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool'
        $unc = '//ypool-nas/work/syzygy/ubuntu/yuruna.pool'
        $records = @(& $script:Fixture.Script -Confirm:$false 3>&1 6>&1)
        $warnings = @($records | Where-Object { $_ -is [Management.Automation.WarningRecord] })
        $warnings.Count | Should -Be 1
        $warnings[0].Message | Should -BeLike "*$unc*empty*"
        $warnings[0].Message | Should -Not -Match 'pool-mount|yuruna[.]pool/[.]'
        $warnings[0].Message | Should -BeLike '*smbstatus -L*smbstatus -b*Remove-Syzygy.ps1*'
        ($records -join "`n") | Should -Not -Match ([regex]::Escape("Removed $unc."))
        Should -Invoke Start-Sleep -Times 5 -Exactly -ParameterFilter { $Seconds -gt 0 }
        [IO.Directory]::GetFileSystemEntries($pool) | Should -HaveCount 0
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'pool-mount') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'stash-mount') | Should -BeFalse

        Copy-Item -LiteralPath $script:RemoveSource -Destination $script:Fixture.Script -Force
        [IO.File]::WriteAllText((Join-Path $script:Fixture.Root 'mount-count.txt'), '0')
        & $script:Fixture.Script -Confirm:$false 6>$null 3>$null
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Read-YurunaYesNo').Value | Should -Be @('DELETE', 'DELETE', 'UNTAGGED')
        Test-Path -LiteralPath (Split-Path -Parent $pool) | Should -BeFalse
    }

    It 'removes the NAS directory when the client releases it during the wait' {
        Mock Start-Sleep {}
        Set-RemoveFixturePoolDelete {
            if ($attempt -lt 20) {
                $code = if ($IsWindows) { 0x80070020 } else { 16 }
                throw [IO.IOException]::new('EBUSY', $code)
            }
            [IO.Directory]::Delete($Path, $false)
        }
        $records = @(& $script:Fixture.Script -Confirm:$false 3>&1 6>&1)
        ($records -join "`n") | Should -Match ([regex]::Escape('Removed //ypool-nas/work/syzygy/ubuntu/yuruna.pool.'))
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu') | Should -BeFalse
    }

    It 'shows an access error when the message contains the word busy' {
        Mock Start-Sleep {}
        Set-RemoveFixturePoolDelete { throw [UnauthorizedAccessException]::new('Resource busy') }
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*LabFolder removal was incomplete*Resource busy*'
    }

    It 'shows a warning if the NAS keeps the directory after deletion' {
        Set-RemoveFixturePoolDelete { return }
        $sibling = Join-Path $script:Fixture.Pool 'syzygy/ubuntu/keep.txt'
        Set-Content -LiteralPath $sibling -Value 'other data'
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'framework/runner/mount-lines.txt') -Value @(
            '//ypool-nas/work on /mnt/pool type cifs (rw)'
            '//ystash-nas/work on /mnt/stash type cifs (rw)')
        $warnings = @(& $script:Fixture.Script -Confirm:$false 6>$null 3>&1)
        ($warnings -join "`n") | Should -BeLike '*//ypool-nas/work/syzygy/ubuntu/yuruna.pool*empty*'
        ($warnings -join "`n") | Should -BeLike '*//ypool-nas/work at /mnt/pool*'
        ($warnings -join "`n") | Should -Not -Match 'ystash-nas'
        Get-Content -LiteralPath $sibling | Should -BeExactly 'other data'
    }

    It 'keeps new content in the tier when a client writes during the wait' {
        Mock Start-Sleep {}
        Set-RemoveFixturePoolDelete {
            [IO.File]::WriteAllText((Join-Path $Path 'new.txt'), 'keep')
            $code = if ($IsWindows) { 0x80070020 } else { 16 }
            throw [IO.IOException]::new('Resource busy', $code)
        }
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*LabFolder removal was incomplete*'
        Get-Content -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool/new.txt') | Should -BeExactly 'keep'
    }

    It 'does not remove an empty file with the name of a tier' {
        $path = Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool'
        Remove-Item -LiteralPath $path -Recurse -Force
        [IO.File]::WriteAllText($path, '')
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*a LabFolder component is a file*'
        Test-Path -LiteralPath $path -PathType Leaf | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash/stash.txt') | Should -BeTrue
    }

    It 'releases this host''s mount inside an approved tier and keeps share-root and sibling mounts' {
        $stale = Join-Path $script:Fixture.Root 'stale'
        $shareRoot = Join-Path $script:Fixture.Root 'share-root'
        $sibling = Join-Path $script:Fixture.Root 'sibling'
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'framework/runner/mount-lines.txt') -Value @(
            "//yuruna-pool@ypool-nas/work/syzygy/ubuntu/yuruna.pool on $stale type cifs (rw)"
            "//ypool-nas/work on $shareRoot type cifs (rw)"
            "//ypool-nas/work/syzygy/ubuntu/sibling on $sibling type cifs (rw)"
            "//other-nas/work/syzygy/ubuntu on $(Join-Path $script:Fixture.Root 'other') type cifs (rw)")
        $records = @(& $script:Fixture.Script -Confirm:$false 6>&1)
        ($records -join "`n") | Should -Match ([regex]::Escape("Released this host's mount of //yuruna-pool@ypool-nas/work/syzygy/ubuntu/yuruna.pool at $stale."))
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        $names = @($calls.Name)
        @($calls | Where-Object Name -eq 'Dismount-PoolStorageShare' | ForEach-Object Value) | Should -Contain $stale
        @($calls | Where-Object Name -eq 'Dismount-PoolStorageShare' | ForEach-Object Value) | Should -Not -Contain $shareRoot
        @($calls | Where-Object Name -eq 'Dismount-PoolStorageShare' | ForEach-Object Value) | Should -Not -Contain $sibling
        [Array]::IndexOf($names, 'Dismount-PoolStorageShare') | Should -BeLessThan ([Array]::IndexOf($names, 'Remove-PoolStorageTree'))
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu') | Should -BeFalse
    }

    It 'names recent Pool hosts before the additional confirmation for foreign-tagged storage' {
        Set-Content -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash/syzygy.tag') -Value $script:ForeignHostTag
        $hosts = Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool/hosts'
        $null = New-Item -ItemType Directory -Path (Join-Path $hosts '423c7aabb6260c31c4032c08a60e35ec/cycles') -Force
        $recent = [datetime]::UtcNow.AddHours(-1).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
        $old = [datetime]::UtcNow.AddDays(-3).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
        Set-Content -LiteralPath (Join-Path $hosts 'info.423c7aabb6260c31c4032c08a60e35ec.yml') -Value @(
            'hostUuid: 423c7aabb6260c31c4032c08a60e35ec', 'hostname: Alius202608a.local', 'hostPlatform: host.macos.utm',
            "lastSeenUtc: $recent", 'hardware:', '  smbiosUuid: ""')
        Set-Content -LiteralPath (Join-Path $hosts 'info.4200000000000000000000000000beef.yml') -Value @(
            'hostUuid: 4200000000000000000000000000beef', 'hostname: retired-host', "lastSeenUtc: $old")

        $records = @(& $script:Fixture.Script -Confirm:$false 3>&1 6>&1)
        $output = $records -join "`n"
        $listed = $output.IndexOf('Alius202608a.local (423c7aabb6260c31c4032c08a60e35ec), last seen', [StringComparison]::Ordinal)
        $listed | Should -BeGreaterThan -1
        $listed | Should -BeLessThan ($output.IndexOf('Fixture prompt: FOREIGN', [StringComparison]::Ordinal))
        $output | Should -Match 'These Pool hosts used this LabFolder in the last 24 hours'
        $output | Should -Not -Match 'retired-host'
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu') | Should -BeFalse
    }

    It 'retries a temporary mount that is still busy after the deletion and then releases it' {
        Mock Start-Sleep {}
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'framework/runner/temp-release-busy') -NoNewline -Value '2'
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
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'framework/runner/temp-release-busy') -NoNewline -Value '-1'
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
        Set-Content -LiteralPath (Join-Path $script:Fixture.Root 'framework/runner/temp-release-busy') -NoNewline -Value '-1'
        $warnings = [Collections.Generic.List[object]]::new()
        { & $script:Fixture.Script -Confirm:$false 6>$null 3>&1 | ForEach-Object { $warnings.Add($_) } } |
            Should -Throw '*LabFolder removal was incomplete*'
        @($warnings | Where-Object { $_ -is [Management.Automation.WarningRecord] -and $_.Message -like '*temporary NAS mount*' }).Count | Should -Be 2
        Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'pool-mount/syzygy/ubuntu/yuruna.pool/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Root 'stash-mount/syzygy/ubuntu') | Should -BeFalse
    }

    if ($IsLinux) {
        It 'refuses teardown when another file system is mounted within an approved local tier' {
            $script:SavedConfig = $script:SavedConfig.Replace('  labFolder: syzygy/ubuntu', "  labFolder: syzygy/ubuntu`n  labStorageRoot: $($script:Fixture.Local)")
            [IO.File]::WriteAllText($script:Fixture.Config, $script:SavedConfig)
            $tier = Join-Path $script:Fixture.Local 'syzygy/ubuntu/yuruna.pool'
            $nested = Join-Path $tier 'foreign data'
            $null = New-Item -ItemType Directory -Path $nested
            $outsideData = Join-Path $nested 'keep.txt'
            Set-Content -LiteralPath $outsideData -Value 'another file system'
            Mock Get-Content $script:ReadFixtureContent
            Mock Get-Content {
                $root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $env:YURUNA_REMOVE_FIXTURE_CALLS))
                $local = Join-Path $root 'local-backing'
                "41 21 0:30 / $local rw - ext4 /dev/fixture-local rw"
                $point = (Join-Path $local 'syzygy/ubuntu/yuruna.pool/foreign data').Replace(' ', '\040')
                "42 41 0:31 / $point rw - tmpfs fixture-foreign rw"
            } -ParameterFilter { $LiteralPath -eq '/proc/self/mountinfo' }
            $failure = $null
            try { & $script:Fixture.Script -Confirm:$false 6>$null } catch { $failure = $_.Exception.Message }
            Test-Path -LiteralPath $outsideData | Should -BeTrue
            Confirm-RemoveFixtureUnchanged
            $failure | Should -BeLike '*separate file system is mounted at*foreign data*'
            Get-Content -LiteralPath $outsideData | Should -BeExactly 'another file system'
            Test-Path -LiteralPath (Join-Path $tier 'syzygy.tag') | Should -BeTrue
        }
    }

    if (-not $IsWindows) {
        It 'refuses to preview a POSIX local storage parent containing a literal backslash' {
            $invalidParent = $script:Fixture.Local + '/literal\backslash'
            $script:SavedConfig = $script:SavedConfig.Replace('  labFolder: syzygy/ubuntu',
                "  labFolder: syzygy/ubuntu$([Environment]::NewLine)  labStorageRoot: $invalidParent")
            [IO.File]::WriteAllText($script:Fixture.Config, $script:SavedConfig)
            { & $script:Fixture.Script -WhatIf -Confirm:$false 6>$null } | Should -Throw '*saved local lab storage parent cannot contain a backslash*'
            Should -Invoke Read-YurunaYesNo -Times 0 -Exactly
            Confirm-RemoveFixtureUnchanged
        }
    }

    It 'makes a <Storage> WhatIf preview without prompting, mounting, stopping, or deleting' -ForEach @(
        @{ Storage = 'NAS' }
        @{ Storage = 'local' }
    ) {
        if ($Storage -eq 'local') {
            $script:SavedConfig = $script:SavedConfig.Replace('  labFolder: syzygy/ubuntu', "  labFolder: syzygy/ubuntu`n  labStorageRoot: $($script:Fixture.Local)")
            [IO.File]::WriteAllText($script:Fixture.Config, $script:SavedConfig)
        }
        $records = @(& $script:Fixture.Script -LabFolder 'syzygy/ubuntu' -WhatIf -Confirm:$false 6>&1)
        $preview = $records -join "`n"
        $preview | Should -Match ([regex]::Escape('//ypool-nas/work/syzygy/ubuntu/yuruna.pool'))
        $preview | Should -Match ([regex]::Escape('//ystash-nas/work/syzygy/ubuntu/yuruna.stash'))
        if ($Storage -eq 'local') {
            $preview | Should -Match ([regex]::Escape((Join-Path $script:Fixture.Local 'syzygy/ubuntu/yuruna.pool') +
                    ' (published SMB path: //ypool-nas/work/syzygy/ubuntu/yuruna.pool)'))
            $preview | Should -Match ([regex]::Escape((Join-Path $script:Fixture.Local 'syzygy/ubuntu/yuruna.stash') +
                    ' (published SMB path: //ystash-nas/work/syzygy/ubuntu/yuruna.stash)'))
        }
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash/stash.txt') | Should -BeTrue
        Should -Invoke Read-YurunaYesNo -Times 0
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object { $_.Name -in 'Get-Password', 'Connect-YurunaPoolStorage', 'Remove-PoolStorageTree' -or
                $_.Name -like 'Stop-*VM.ps1' }).Count | Should -Be 0
        [IO.File]::ReadAllText($script:Fixture.Config) | Should -BeExactly $script:SavedConfig
    }

    It 'stops after the first confirmation without teardown when a NAS parent cannot mount' {
        $env:YURUNA_REMOVE_FIXTURE_FAIL = '//ystash-nas/work'
        { & $script:Fixture.Script -Confirm:$false 6>$null } | Should -Throw '*fixture mount refused*'
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool/pool.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/ubuntu/yuruna.stash/stash.txt') | Should -BeTrue
        Should -Invoke Read-YurunaYesNo -Times 1 -Exactly -ParameterFilter { $Question -like 'Permanently remove the listed *' }
        Confirm-RemoveFixtureUnchanged
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -eq 'Dismount-PoolStorageShare' | ForEach-Object { [IO.Path]::GetFullPath($_.Value) }) |
            Should -Be @(Join-Path $script:Fixture.Root 'pool-mount')
        @($calls | Where-Object Name -eq 'Remove-PoolStorageTree').Count | Should -Be 0
        [IO.File]::ReadAllText($script:Fixture.Config) | Should -BeExactly $script:SavedConfig
    }

    It 'rejects a LabFolder escape before stopping a VM, mounting, or deleting' {
        { & $script:Fixture.Script -LabFolder '../elsewhere' -Confirm:$false 6>$null } | Should -Throw '*LabFolder*'
        Should -Invoke Read-YurunaYesNo -Times 0 -Exactly
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object { $_.Name -in 'Connect-YurunaPoolStorage', 'Remove-PoolStorageTree' -or $_.Name -like 'Stop-*VM.ps1' }).Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $script:Fixture.Pool 'syzygy/ubuntu/yuruna.pool/pool.txt') | Should -BeTrue
    }

    It 'treats a different valid LabFolder argument as an assertion failure instead of a new target' {
        { & $script:Fixture.Script -LabFolder 'syzygy/other' -Confirm:$false 6>$null } | Should -Throw '*LabFolder*'
        Should -Invoke Read-YurunaYesNo -Times 0 -Exactly
        Confirm-RemoveFixtureUnchanged
        $calls = @(Read-RemoveSyzygyCallLog -Path $script:Fixture.Calls)
        @($calls | Where-Object Name -in 'Get-Password', 'Connect-YurunaPoolStorage').Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $script:Fixture.Stash 'syzygy/other/keep.txt') | Should -BeTrue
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
                    if ($_.Value.Contains('/')) { Join-Path $script:RepoRoot $_.Value } else { Join-Path $script:RepoRoot "framework/runner/modules/$($_.Value)" }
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

    It 'closes the directories it reads while pruning, so the share can be unmounted' -Tag 'Host:linux,macos' -Skip:($IsWindows -or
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
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'BudgetSeconds',
                Justification = 'The script passes a retry budget; this stand-in deletes at once.')]
            [CmdletBinding(SupportsShouldProcess)]
            param([string]$Path, [int]$BudgetSeconds = 60)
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
        $target = Join-Path $root 'syzygy/macos/yuruna.pool'
        Set-Content -LiteralPath (Join-Path $target 'syzygy.tag') -Value $script:LocalHostTag
        Set-Content -LiteralPath (Join-Path $target 'fixture.txt') -Value 'approved tier data'
        @(Get-OpenHandleUnder -Marker $marker) | Should -BeNullOrEmpty -Because 'the fixture starts with no open handles'

        Remove-SyzygyLabTree -Target $target -Tag $script:LocalHostTag -Confirm:$false
        Remove-SyzygyEmptyDirectory -Path (Join-Path $root 'syzygy/macos') -Confirm:$false

        Test-Path -LiteralPath (Join-Path $root 'syzygy/macos') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $root 'syzygy/windows/keep.txt') | Should -BeTrue
        @(Get-OpenHandleUnder -Marker $marker) | Should -BeNullOrEmpty -Because 'the release that follows needs every handle closed'
    }
}

Describe 'Remove-Syzygy folders the NAS still holds' {
    BeforeAll {
        $tokens = $null
        $errors = $null
        $script:RemoveAst = [Management.Automation.Language.Parser]::ParseFile($script:RemoveSource, [ref]$tokens, [ref]$errors)
    }

    BeforeEach {
        foreach ($definition in $script:RemoveAst.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
            . ([scriptblock]::Create($definition.Extent.Text))
        }
        # Stands in for the NAS: the delete of a held folder reports success, as
        # Linux and macOS clients report delete pending, while the folder stays listed.
        function Remove-SyzygyShareEntry {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Stands in for the script function of the same name, which has no ShouldProcess of its own.')]
            param([string]$Path)
            if ([IO.Path]::GetFileName($Path) -eq 'yuruna.pool') { return }
            if ([IO.Directory]::Exists($Path)) { [IO.Directory]::Delete($Path, $false) } else { [IO.File]::Delete($Path) }
        }
        $script:Root = Join-Path $TestDrive ('held-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path (Join-Path $script:Root 'syzygy/ubuntu/yuruna.pool') -Force
        $null = New-Item -ItemType Directory -Path (Join-Path $script:Root 'syzygy/ubuntu/yuruna.stash/cache') -Force
    }

    It 'deletes the emptied folders and reports only the entries the share still lists' {
        $result = Remove-SyzygyHeldRemainder -Path (Join-Path $script:Root 'syzygy/ubuntu')
        $result.OnlyHeld | Should -BeTrue
        $result.Held | Should -Be @(Join-Path $script:Root 'syzygy/ubuntu/yuruna.pool')
        Test-Path -LiteralPath (Join-Path $script:Root 'syzygy/ubuntu/yuruna.stash') | Should -BeFalse
    }

    It 'does not call a tree held when a file that still opens is left' {
        $blob = Join-Path $script:Root 'syzygy/ubuntu/yuruna.stash/cache/blob'
        Set-Content -LiteralPath $blob -Value 'stash data'
        $result = Remove-SyzygyHeldRemainder -Path (Join-Path $script:Root 'syzygy/ubuntu')
        $result.OnlyHeld | Should -BeFalse
        Test-Path -LiteralPath $blob | Should -BeTrue -Because 'content the tree delete left is reported, not deleted by the walk'
    }

    It 'does not call a tree held when a folder fails to delete for another reason' {
        function Remove-SyzygyShareEntry {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Stands in for the script function of the same name, which has no ShouldProcess of its own.')]
            param([string]$Path)
            if ([IO.Path]::GetFileName($Path) -eq 'cache') { throw [UnauthorizedAccessException]::new("Access to the path '$Path' is denied.") }
        }
        $result = Remove-SyzygyHeldRemainder -Path (Join-Path $script:Root 'syzygy/ubuntu')
        $result.OnlyHeld | Should -BeFalse
    }

    It 'returns the held folder after one short pass instead of retrying for a minute' {
        $script:Budgets = [Collections.Generic.List[int]]::new()
        function Remove-PoolStorageTree {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Path',
                Justification = 'Stands in for a share that refuses the whole tree; the walk does the deleting.')]
            [CmdletBinding(SupportsShouldProcess)]
            param([string]$Path, [int]$BudgetSeconds = 60)
            $script:Budgets.Add($BudgetSeconds)
            return $false
        }
        $target = Join-Path $script:Root 'syzygy/ubuntu'
        Remove-Item -LiteralPath (Join-Path $target 'yuruna.stash') -Recurse -Force
        Set-Content -LiteralPath (Join-Path $target 'syzygy.tag') -Value $script:LocalHostTag
        $held = @(Remove-SyzygyLabTree -Target $target -Tag $script:LocalHostTag -Confirm:$false 6>$null)
        $held | Should -Be @(Join-Path $target 'yuruna.pool')
        $script:Budgets | Should -Be @(15)
        Get-Content -LiteralPath (Join-Path $target 'syzygy.tag') | Should -BeExactly $script:LocalHostTag
        Test-Path -LiteralPath (Join-Path $script:Root 'syzygy') | Should -BeTrue -Because 'an ancestor of a held folder is not pruned'
    }

    It 'says where to look when no mount on this host can hold the folder' {
        $text = Format-SyzygyHeldWarning -Kind pool -Target '//ypool-nas/work/syzygy/ubuntu' -Held @('//ypool-nas/work/syzygy/ubuntu/yuruna.pool')
        $text | Should -BeLike 'The pool data in //ypool-nas/work/syzygy/ubuntu is deleted, but the NAS keeps //ypool-nas/work/syzygy/ubuntu/yuruna.pool *'
        $text | Should -BeLike '*This host has no other mount of the storage server*'
        $text | Should -BeLike "*'smbstatus -L'*'smbstatus -b'*"
        $text | Should -BeLike '*run Remove-Syzygy.ps1 again*'
    }

    It 'names the mounts this host still has of the storage server' {
        $other = [pscustomobject]@{ Remote = '//ypool-nas/work'; MountPoint = '/mnt/work' }
        $text = Format-SyzygyHeldWarning -Kind stash -Target '//ystash-nas/work/syzygy/ubuntu' -Held @('//ystash-nas/work/syzygy/ubuntu/yuruna.pool') -OtherMount @($other)
        $text | Should -BeLike '*This host still has these mounts of the storage server*//ypool-nas/work at /mnt/work. Release them*'
        $text | Should -Not -BeLike '*smbstatus*'
    }
}
