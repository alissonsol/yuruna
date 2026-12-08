<#PSScriptInfo
.VERSION 2026.12.05
.GUID 42c44c90-c97c-4429-b655-9325c8a6aa34
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna lab syzygy storage removal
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
    Permanently remove a Syzygy lab folder from local storage or its NAS parents.
.DESCRIPTION
    Lists active local Syzygy service VMs first, if any. Typing STOP authorizes
    their normal Syzygy teardown, including removal of their VM files and the
    stop of the host config and status services, as Stop-Syzygy.ps1 does; any
    other answer ends the run before a storage question or mount. Then asks for
    the LabFolder, uses the saved local parent or asks for each NAS parent and
    credential, and checks the trees. Typing DELETE separately authorizes
    releasing this host's affected storage mounts, removing the LabFolder trees,
    and pruning empty ancestors. Storage parents, configuration, and credentials
    are kept. Mounts are released without forcing open files closed.
.PARAMETER LabFolder
    Relative lab folder to remove. Omit it to be asked, with the saved folder
    as the default.
.EXAMPLE
    pwsh test/lab/Remove-Syzygy.ps1
.EXAMPLE
    pwsh test/lab/Remove-Syzygy.ps1 -LabFolder syzygy/ubuntu -WhatIf
#>

[CmdletBinding(SupportsShouldProcess)]
param([string]$LabFolder)

$ErrorActionPreference = 'Stop'
$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
$modules = Join-Path $repoRoot 'test/modules'
Import-Module (Join-Path $repoRoot 'automation/Yuruna.Common.psm1') -Global -DisableNameChecking -Verbose:$false
Import-Module (Join-Path $modules 'Test.HostDetection.psm1') -Global -DisableNameChecking -Verbose:$false
Import-Module (Join-Path $modules 'Test.Config.psm1') -Global -DisableNameChecking -Verbose:$false
Import-Module (Join-Path $modules 'Test.Lab.psm1') -Global -DisableNameChecking -Verbose:$false
# A long-lived console can retain the workflow commands loaded before a checkout update.
Import-Module (Join-Path $modules 'Test.LabStorageSetup.psm1') -Global -Force -DisableNameChecking -Verbose:$false
Import-Module (Join-Path $modules 'Test.PoolStorage.psm1') -Global -Force -DisableNameChecking -Verbose:$false
Import-Module (Join-Path $modules 'Test.Syzygy.psm1') -Global -Force -DisableNameChecking -Verbose:$false

function Resolve-SyzygyNasParent {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)

    $raw = $Path.Trim()
    $parent = (Get-PoolStorageUncPath -Path $raw -Style unix).TrimEnd('/')
    if ($raw -notmatch '^(?://|\\\\)' -or $parent -notmatch '^//[^/@]+/[^/]+(?:/[^/]+)*$' -or
        $parent -match '(?:^|/)\.{1,2}(?:/|$)') {
        throw 'Enter an SMB share or a directory within a share, such as //ypool-nas/work.'
    }
    return $parent
}

function Get-SyzygyExistingItem {
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][string]$Path)
    try { return Get-Item -LiteralPath $Path -Force -ErrorAction Stop }
    catch [Management.Automation.ItemNotFoundException] { return $null }
}

function Test-SyzygyDirectoryComponent {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Path)
    $item = Get-SyzygyExistingItem -Path $Path
    if (-not $item) { return $false }
    if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $item.LinkTarget) {
        throw "Refusing to remove '$Path': a LabFolder component is a file or linked directory."
    }
    return $true
}

function Test-SyzygyDirectoryHasEntry {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Path)
    # A Get-ChildItem pipeline stopped after its first entry keeps the directory
    # handle open until garbage collection, and that handle makes the unmount
    # that follows fail as busy. The enumerator is closed before returning.
    $entries = [IO.Directory]::EnumerateFileSystemEntries($Path).GetEnumerator()
    try { return $entries.MoveNext() } finally { $entries.Dispose() }
}

function Resolve-SyzygyCheckedPath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$MountPoint, [AllowEmptyString()][string]$RelativePath)

    $path = $MountPoint
    if ($RelativePath) {
        foreach ($component in $RelativePath.Split('/')) {
            $path = Join-Path $path $component
            [void](Test-SyzygyDirectoryComponent -Path $path)
        }
    }
    return $path
}

function Resolve-SyzygyRemovalParent {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Entry, [string]$Folder)

    if ($Entry.Config) {
        if (-not (Test-PoolStorageMountEntry -Config $Entry.Config)) {
            throw "The $($Entry.Tier.Kind) NAS share '$($Entry.Tier.ShareRoot)' is no longer mounted at '$($Entry.Config.LocalPath)'."
        }
        $parent = Resolve-SyzygyCheckedPath -MountPoint $Entry.Config.LocalPath -RelativePath $Entry.Tier.RelativeParent
    } else {
        $parent = $Entry.Tier.Parent
        [void](Test-SyzygyDirectoryComponent -Path $parent)
    }
    if ($Folder) { $null = Resolve-SyzygyCheckedPath -MountPoint $parent -RelativePath $Folder }
    return $parent
}

function Assert-SyzygyGuestsStopped {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$HostType)

    $active = @(Get-SyzygyActiveServiceVm -RepoRoot $RepoRoot -HostType $HostType)
    if ($active.Count) {
        throw "Syzygy service VMs are still active: $($active.VMName -join ', '). No LabFolder was removed."
    }
}

function Remove-SyzygyLabTree {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$MountPoint, [Parameter(Mandatory)][string]$Folder)

    if (-not $PSCmdlet.ShouldProcess((Join-Path $MountPoint $Folder), 'Remove the LabFolder tree and empty ancestors')) { return }
    $parts = $Folder.Split('/')
    $paths = [Collections.Generic.List[string]]::new()
    $path = $MountPoint
    foreach ($part in $parts) {
        $path = Join-Path $path $part
        $paths.Add($path)
        [void](Test-SyzygyDirectoryComponent -Path $path)
    }
    $target = $paths[$paths.Count - 1]
    if ((Get-SyzygyExistingItem -Path $target) -and -not (Remove-PoolStorageTree -Path $target -Confirm:$false)) {
        throw "Could not remove the LabFolder tree at '$target'."
    }
    if (Get-SyzygyExistingItem -Path $target) {
        throw "The LabFolder tree at '$target' still exists after removal."
    }

    # A nonrecursive delete prevents a concurrent sibling from being removed
    # while pruning. Retry only an ancestor that still enumerates as empty.
    for ($index = $paths.Count - 2; $index -ge 0; $index--) {
        $ancestor = $paths[$index]
        if (-not (Test-SyzygyDirectoryComponent -Path $ancestor)) { continue }
        $removed = $false
        for ($attempt = 0; $attempt -lt 20; $attempt++) {
            if (Test-SyzygyDirectoryHasEntry -Path $ancestor) { return }
            try {
                [IO.Directory]::Delete($ancestor, $false)
                $removed = $true
                break
            } catch [IO.DirectoryNotFoundException] {
                break
            } catch {
                if (Test-SyzygyDirectoryHasEntry -Path $ancestor) { return }
                if ($attempt -eq 19) { throw "Could not remove empty LabFolder ancestor '$ancestor': $($_.Exception.Message)" }
                Start-Sleep -Milliseconds 250
            }
        }
        if ($removed) { Write-Information "Removed empty LabFolder ancestor '$ancestor'." -InformationAction Continue }
    }
}

function Dismount-SyzygyTemporaryMount {
    <# .SYNOPSIS
    Release one temporary NAS mount; return '' or the warning that names what is left.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Config)

    $point = $Config.LocalPath
    # Handles from the deletion can stay open briefly after it ends, and the
    # release refuses while any are open rather than forcing them closed.
    $delays = @(1, 2, 4, 8, 15)
    for ($attempt = 0; ; $attempt++) {
        try { Dismount-PoolStorageLabMount -Config $Config; break }
        catch {
            if ($attempt -ge $delays.Count) {
                $command = if ($IsWindows) { "net use $point /delete" } elseif ($IsMacOS) { "diskutil unmount '$point'" } else { "sudo umount '$point'" }
                return "Could not release the temporary NAS mount at '$point': $($_.Exception.Message) Release it with: $command"
            }
            Start-Sleep -Seconds $delays[$attempt]
        }
    }
    try {
        if ($point -notmatch '^[A-Za-z]:[\\/]*$' -and (Test-SyzygyDirectoryComponent -Path $point) -and
            -not (Test-SyzygyDirectoryHasEntry -Path $point)) {
            [IO.Directory]::Delete($point, $false)
        }
    } catch { return "Could not remove the empty temporary mount directory '$point': $($_.Exception.Message)" }
    return ''
}

$configPath = Join-Path $repoRoot 'test/test.config.yml'
$config = if (Test-Path -LiteralPath $configPath) { Read-TestConfig -Path $configPath -NoCache } else { @{} }
$storage = if ($config -is [Collections.IDictionary] -and $config['networkStorage'] -is [Collections.IDictionary]) {
    $config['networkStorage']
} else { @{} }
$localParent = ([string]$storage['labStorageRoot']).Trim()
if ($localParent) {
    if (-not [IO.Path]::IsPathFullyQualified($localParent)) { throw 'The saved local lab storage parent must be an absolute path.' }
    $localParent = [IO.Path]::GetFullPath($localParent)
}
$hostType = Get-HostType
if ($WhatIfPreference) {
    $folder = if ($PSBoundParameters.ContainsKey('LabFolder')) { $LabFolder } else {
        Get-LabFolderDefault -HostType $hostType -ExistingLabFolder ([string]$storage['labFolder'])
    }
    $folder = Resolve-YurunaLabFolder -LabFolder $folder
    if ($localParent) {
        $localTarget = [IO.Path]::GetFullPath([IO.Path]::Combine($localParent, $folder))
        Write-Information "What if: remove $localTarget and its empty LabFolder ancestors; keep $localParent." -InformationAction Continue
        return
    }
    foreach ($kind in 'pool', 'stash') {
        $path = [string]$storage["${kind}StorageNetworkPath"]
        $parent = Resolve-SyzygyNasParent -Path (Get-LabNasParentDefault -Kind $kind -NetworkPath $path -ExistingLabFolder ([string]$storage['labFolder']))
        Write-Information "What if: remove $parent/$folder and its empty LabFolder ancestors; keep $parent." -InformationAction Continue
    }
    return
}
if (-not (Test-YurunaCanPrompt)) { throw 'Removing Syzygy storage requires an interactive terminal.' }
if ($IsWindows) {
    if (-not (Yuruna.Common\Test-IsAdministrator)) { throw 'Remove-Syzygy.ps1 requires Administrator rights on Windows.' }
} elseif (-not (Initialize-SudoCache -Reasons @('stop the Syzygy service VMs and mount lab storage'))) {
    throw 'Sudo authorization is required for Syzygy teardown.'
}

# Running guests hold the lab storage open, so they are stopped before any
# storage question or mount. An explicit LabFolder is still checked first.
# No libvirt group relaunch: it runs the script non-interactively, and the
# STOP and DELETE answers need this console. On KVM, a shell without the
# libvirt group fails the inventory read below before anything changes.
if ($PSBoundParameters.ContainsKey('LabFolder')) { $folder = Resolve-YurunaLabFolder -LabFolder $LabFolder }
$active = @(Get-SyzygyActiveServiceVm -RepoRoot $repoRoot -HostType $hostType)
if ($active.Count) {
    Write-Information 'Stop the following active Syzygy service VMs, remove their VM files, and stop the host config and status services:' -InformationAction Continue
    foreach ($vm in $active) { Write-Information "  $($vm.VMName)" -InformationAction Continue }
    if (([string](Read-Host -Prompt 'Type STOP to stop the listed Syzygy service VMs')).Trim() -cne 'STOP') {
        Write-Information 'Removal canceled. No lab data was deleted.' -InformationAction Continue
        return
    }
    Invoke-SyzygyServiceVmStop -RepoRoot $repoRoot -Target $active -StopParameters @{ Confirm = $false }
    Assert-SyzygyGuestsStopped -RepoRoot $repoRoot -HostType $hostType
    Stop-SyzygyHostService -RepoRoot $repoRoot -StopParameters @{ Confirm = $false }
}

if (-not $PSBoundParameters.ContainsKey('LabFolder')) {
    $folder = Read-LabFolder -HostType $hostType -ExistingLabFolder ([string]$storage['labFolder'])
}
$tiers = [Collections.Generic.List[object]]::new()
$mounts = [Collections.Generic.List[object]]::new()
$cleanupFailures = [Collections.Generic.List[string]]::new()
$failure = $null
try {
    if ($localParent) {
        Import-Module (Join-Path $modules 'Test.LocalLabStorage.psm1') -Global -DisableNameChecking -Verbose:$false
        # On local storage both SMB exports are backed by one LabFolder tree.
        $localTarget = [IO.Path]::GetFullPath([IO.Path]::Combine($localParent, $folder))
        $targets = @([pscustomobject]@{
                Tier = @{ Kind = 'local'; Parent = $localParent; Target = $localTarget }
                Config = $null
            })
    } else {
        Import-Module (Join-Path $modules 'Test.Extension.psm1') -Global -DisableNameChecking -Verbose:$false
        $null = @(Import-Extension -Area authentication -RequireSingle)
        foreach ($kind in 'pool', 'stash') {
            $path = [string]$storage["${kind}StorageNetworkPath"]
            $default = Get-LabNasParentDefault -Kind $kind -NetworkPath $path -ExistingLabFolder ([string]$storage['labFolder'])
            $question = "NAS parent directory for the $kind"
            while ($true) {
                $answer = Read-LabStorageText -Question $question -Default $default
                try { $parent = Resolve-SyzygyNasParent -Path $answer; break }
                catch { Write-Warning $_.Exception.Message }
            }
            $accountQuestion = if ($kind -eq 'pool') { 'Pool NAS account' } else { 'Stash NAS account' }
            $user = Read-LabStorageText -Question $accountQuestion -Default $(if ($storage["${kind}StorageNetworkUser"]) {
                    [string]$storage["${kind}StorageNetworkUser"]
                } else { "yuruna-$kind" })
            $password = Read-LabNasPassword -User $user
            $parts = $parent.TrimStart('/').Split('/', 3)
            $shareRoot = "//$($parts[0])/$($parts[1])"
            $relativeParent = if ($parts.Count -eq 3) { $parts[2] } else { '' }
            $tiers.Add([pscustomobject]@{
                    Kind = $kind; Parent = $parent; ShareRoot = $shareRoot; RelativeParent = $relativeParent
                    User = $user; Password = $password; Target = "$parent/$folder"
                })
        }

        foreach ($tier in $tiers) {
            $point = Get-PoolStorageLabMountPoint -Exclude @($mounts | ForEach-Object { $_.Config.LocalPath })
            # Mount the share root so links in the entered parent are visible.
            # Mounted stays false: the release checks that the share is still the one mounted there.
            $mount = [pscustomobject]@{ NetworkPath = $tier.ShareRoot; NetworkUser = $tier.User; LocalPath = $point; Mounted = $false }
            $mounts.Add([pscustomobject]@{ Tier = $tier; Config = $mount })
            if (-not (Connect-YurunaPoolStorage -Config $mount -SecurePassword $tier.Password -Temporary -Confirm:$false)) {
                throw "Could not mount the $($tier.Kind) NAS share '$($tier.ShareRoot)' for parent '$($tier.Parent)' as '$($tier.User)': $(Get-PoolStorageLastMountError)"
            }
            if (-not (Test-PoolStorageMountEntry -Config $mount)) {
                throw "The $($tier.Kind) NAS share '$($tier.ShareRoot)' did not remain mounted at '$point'."
            }
        }
        $targets = $mounts.ToArray()
    }

    foreach ($entry in $targets) {
        $null = Resolve-SyzygyRemovalParent -Entry $entry -Folder $folder
    }

    $targetPaths = @($targets | ForEach-Object { $_.Tier.Target })
    Write-Information "Remove the entire LabFolder '$folder' at the following locations:" -InformationAction Continue
    foreach ($entry in $targets) { Write-Information "  $($entry.Tier.Kind): $($entry.Tier.Target)" -InformationAction Continue }
    Write-Information 'Configured host mounts for these trees will be released. Empty ancestors will be pruned within the storage parents.' -InformationAction Continue
    $approved = $PSCmdlet.ShouldProcess(($targetPaths -join ', '), 'Permanently remove the Syzygy LabFolder trees')
    if ($approved) {
        $approved = ([string](Read-Host -Prompt 'Type DELETE to permanently remove these LabFolder trees')).Trim() -ceq 'DELETE'
        if (-not $approved) { Write-Information 'Removal canceled. No lab data was deleted.' -InformationAction Continue }
    }
    if ($approved) {
        # A guest can restart or a mount can change while the operator answers.
        Assert-SyzygyGuestsStopped -RepoRoot $repoRoot -HostType $hostType
        foreach ($entry in $targets) { $null = Resolve-SyzygyRemovalParent -Entry $entry -Folder $folder }
        if ($localParent) {
            Dismount-SyzygyLabStorage -Config $config -LocalTarget $localTarget -Confirm:$false
        } else {
            Dismount-SyzygyLabStorage -Config $config -NasTarget $targetPaths -Confirm:$false
        }
        foreach ($entry in $targets) { $null = Resolve-SyzygyRemovalParent -Entry $entry -Folder $folder }

        $deleteFailures = [Collections.Generic.List[string]]::new()
        foreach ($entry in $targets) {
            try {
                $parentPoint = Resolve-SyzygyRemovalParent -Entry $entry
                Remove-SyzygyLabTree -MountPoint $parentPoint -Folder $folder -Confirm:$false
                Write-Information "Removed $($entry.Tier.Target)." -InformationAction Continue
            } catch {
                $deleteFailures.Add("$($entry.Tier.Kind) $($entry.Tier.Target): $($_.Exception.Message)")
            }
        }
        if ($deleteFailures.Count -gt 0) {
            throw "LabFolder removal was incomplete: $($deleteFailures -join '; ')"
        }
    }
} catch { $failure = $_ }
finally {
    foreach ($entry in $mounts) {
        $released = Dismount-SyzygyTemporaryMount -Config $entry.Config
        if ($released) { $cleanupFailures.Add($released) }
    }
    foreach ($tier in $tiers) { if ($tier.Password) { $tier.Password.Dispose() } }
}
# A temporary mount left behind holds no lab data, so it is reported with
# the command that releases it instead of failing a completed removal.
foreach ($cleanup in $cleanupFailures) { Write-Warning $cleanup }
if ($failure) { throw $failure }
