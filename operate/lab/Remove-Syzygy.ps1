<#PSScriptInfo
.VERSION 2026.12.18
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
    Stop a Syzygy and remove its saved lab-owned storage.
.DESCRIPTION
    Lists the saved storage paths and active local Syzygy service VMs. The
    destructive confirmation covers these VMs and their files, the host
    services, and the listed storage. After confirmation, it opens the
    lab-owned storage and checks syzygy.tag in each existing tier. A missing
    tag or a tag from another host needs a second destructive confirmation.
    In NAS mode it reports the location of yuruna.images for manual removal.
    Releases affected mounts without forcing files closed. Removes an approved
    tier's LabFolder if empty. Its parents, sibling content, configuration and
    credentials are kept. WhatIf lists the saved paths without mounting them.
.PARAMETER LabFolder
    If specified, must match the saved relative LabFolder.
.EXAMPLE
    pwsh operate/lab/Remove-Syzygy.ps1
.EXAMPLE
    pwsh operate/lab/Remove-Syzygy.ps1 -LabFolder syzygy/ubuntu -WhatIf
#>

[CmdletBinding(SupportsShouldProcess)]
param([string]$LabFolder)

$ErrorActionPreference = 'Stop'
$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
$modules = Join-Path $repoRoot 'framework/runner/modules'
Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.Common.psm1') -Global -DisableNameChecking -Verbose:$false
Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.Globalization.psm1') -DisableNameChecking -Verbose:$false
Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.Configuration.psm1') -DisableNameChecking -Verbose:$false
Import-Module (Join-Path $modules 'Test.HostDetection.psm1') -Global -DisableNameChecking -Verbose:$false
Import-Module (Join-Path $modules 'Test.Lab.psm1') -Global -DisableNameChecking -Verbose:$false
# A long-lived console can retain the workflow commands loaded before a checkout update.
Import-Module (Join-Path $modules 'Test.LabStorageSetup.psm1') -Global -Force -DisableNameChecking -Verbose:$false
Import-Module (Join-Path $modules 'Test.PoolStorage.psm1') -Global -Force -DisableNameChecking -Verbose:$false
Import-Module (Join-Path $modules 'Test.Syzygy.psm1') -Global -Force -DisableNameChecking -Verbose:$false

function Get-SyzygyRemovalTier {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][Collections.IDictionary]$Storage, [Parameter(Mandatory)][string]$Folder,
        [string]$LocalParent)

    $kinds = @('pool', 'stash')
    if ($LocalParent -and $Storage['imageStorageNetworkPath']) { $kinds += 'images' }
    foreach ($kind in $kinds) {
        $leaf = "yuruna.$kind"
        $prefix = if ($kind -eq 'images') { 'imageStorage' } else { "${kind}Storage" }
        $raw = ([string]$Storage["${prefix}NetworkPath"]).Trim()
        if ($LocalParent) {
            $lab = [IO.Path]::GetFullPath([IO.Path]::Combine($LocalParent, $Folder))
            [pscustomobject]@{ Kind = $kind; Leaf = $leaf; Parent = $LocalParent; LabTarget = $lab
                Target = Join-Path $lab $leaf; PublishedPath = $raw; Config = $null; ApprovedState = $null }
            continue
        }

        $suffix = "/$Folder/$leaf"
        if ($raw -notmatch '^(?://|\\\\)') { throw "The saved $kind NAS path must be an SMB path ending in '$suffix'." }
        $target = (Get-PoolStorageUncPath -Path $raw -Style unix).TrimEnd('/')
        if ($target -notmatch '^//[^/@]+/[^/]+(?:/[^/]+)*$' -or $target -match '(?:^|/)\.{1,2}(?:/|$)' -or
            -not $target.EndsWith($suffix, [StringComparison]::Ordinal)) {
            throw "The saved $kind NAS path must be an SMB path ending in '$suffix'."
        }
        $parent = $target.Substring(0, $target.Length - $suffix.Length)
        if ($parent -notmatch '^//[^/@]+/[^/]+(?:/[^/]+)*$') { throw "The saved $kind NAS path has no parent share before '$suffix'." }
        $user = ([string]$Storage["${prefix}SmbAccount"]).Trim()
        if (-not $user) { throw "The saved $kind NAS account is missing. Configure the account before running Remove-Syzygy.ps1." }
        $parts = $parent.TrimStart('/').Split('/', 3)
        [pscustomobject]@{ Kind = $kind; Leaf = $leaf; Parent = $parent; LabTarget = "$parent/$Folder"; Target = $target
            ShareRoot = "//$($parts[0])/$($parts[1])"; RelativeParent = $(if ($parts.Count -eq 3) { $parts[2] } else { '' })
            User = $user; PublishedPath = ''; Config = $null; ApprovedState = $null }
    }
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

function Get-SyzygyMountPoint {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if ($IsLinux) {
        # The kernel table includes bind mounts. Its escaped fields also keep
        # spaces and mount-output delimiters in paths from changing the parse.
        foreach ($line in Get-Content -LiteralPath '/proc/self/mountinfo' -ErrorAction Stop) {
            $fields = $line.Split(' ', 6)
            if ($fields.Count -lt 6 -or -not $fields[4].StartsWith('/')) { throw 'Could not read the Linux mount table for Syzygy removal.' }
            $fields[4] -replace '\\(040|011|012|134)', { [string][char][Convert]::ToInt32($_.Groups[1].Value, 8) }
        }
    } elseif ($IsMacOS) {
        [IO.DriveInfo]::GetDrives().Name
    }
}

function Assert-SyzygyMountBoundary {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Base, [Parameter(Mandatory)][string]$Target)

    # Windows volume mount points are reparse points. The path checks reject
    # them before reaching the tier, and the recursive delete does not follow them.
    if ($IsWindows) { return }
    $points = @(Get-SyzygyMountPoint)
    if (-not $points.Count) { throw 'Could not read the mount table for Syzygy removal.' }

    $comparison = [StringComparison]::Ordinal
    if ($IsMacOS) {
        $Base = Get-PoolStorageComparableMountPoint -Path $Base
        $Target = Get-PoolStorageComparableMountPoint -Path $Target
        $points = @($points | ForEach-Object { Get-PoolStorageComparableMountPoint -Path $_ })
        $comparison = [StringComparison]::OrdinalIgnoreCase
    }
    $basePrefix = $Base.TrimEnd('/') + '/'
    $targetPrefix = $Target.TrimEnd('/') + '/'
    foreach ($point in $points) {
        $prefix = $point.TrimEnd('/') + '/'
        if ($prefix.Equals($basePrefix, $comparison) -or -not $prefix.StartsWith($basePrefix, $comparison)) { continue }
        if ($targetPrefix.StartsWith($prefix, $comparison) -or $prefix.StartsWith($targetPrefix, $comparison)) {
            throw "Refusing to remove '$Target': a separate file system is mounted at '$point'."
        }
    }
}

function Resolve-SyzygyRemovalLabPath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Entry, [Parameter(Mandatory)][string]$Folder)

    if ($Entry.Config) {
        if (-not (Test-PoolStorageMountEntry -Config $Entry.Config)) {
            throw "The $($Entry.Kind) NAS share '$($Entry.ShareRoot)' is no longer mounted at '$($Entry.Config.LocalPath)'."
        }
        $base = $Entry.Config.LocalPath
        $parent = Resolve-SyzygyCheckedPath -MountPoint $base -RelativePath $Entry.RelativeParent
    } else {
        $parent = $Entry.Parent
        # macOS publishes these system aliases for the same directories under /private.
        if ($IsMacOS -and $parent -cmatch '^/(var|tmp|etc)(?:/|$)') {
            $alias = "/$($Matches[1])"
            $item = Get-SyzygyExistingItem -Path $alias
            if ($item -and $item.LinkTarget -and $item.ResolveLinkTarget($false).FullName -ceq "/private$alias") {
                $parent = "/private$parent"
            }
        }
        $root = [IO.Path]::GetPathRoot($parent)
        [void](Test-SyzygyDirectoryComponent -Path $root)
        $relative = $parent.Substring($root.Length).Replace([IO.Path]::DirectorySeparatorChar, [char]'/').TrimEnd('/')
        $parent = Resolve-SyzygyCheckedPath -MountPoint $root -RelativePath $relative
        $base = $parent
    }
    $lab = Resolve-SyzygyCheckedPath -MountPoint $parent -RelativePath $Folder
    Assert-SyzygyMountBoundary -Base $base -Target (Join-Path $lab $Entry.Leaf)
    return $lab
}

function Get-SyzygyVerifiedTag {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)

    $tagPath = Join-Path $Path 'syzygy.tag'
    try {
        $item = Get-SyzygyExistingItem -Path $tagPath
        if (-not $item) { return '' }
        if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $item.LinkTarget -or
            $item.Name -cne 'syzygy.tag' -or ($item.PSObject.Properties['UnixStat'] -and $item.UnixStat.ItemType -ne 'File')) {
            throw 'syzygy.tag must be a regular file.'
        }
        $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($tagPath))
        try { $bytes = $reader.ReadBytes(129) } finally { $reader.Dispose() }
        if ($bytes.Length -gt 128) { throw 'syzygy.tag is too large.' }
        $tag = [Text.Encoding]::ASCII.GetString($bytes).TrimEnd()
        if ($tag -cnotmatch '\A[0-9a-f]{64}\z') { throw 'syzygy.tag must contain a lowercase SHA-256 hash.' }
        return $tag
    } catch {
        throw "Refusing to remove '$Path': $($_.Exception.Message)"
    }
}

function Get-SyzygyRemovalState {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Entry, [Parameter(Mandatory)][string]$Folder,
        [switch]$Revalidate)

    $lab = Resolve-SyzygyRemovalLabPath -Entry $Entry -Folder $Folder
    $labExists = Test-SyzygyDirectoryComponent -Path $lab
    $tree = Join-Path $lab $Entry.Leaf
    $treeExists = $labExists -and (Test-SyzygyDirectoryComponent -Path $tree)
    if ($Entry.Kind -eq 'images') {
        $platform = Get-LocalLabStorageOS
        if ((Get-LocalLabStorageShareName -NetworkPath $Entry.PublishedPath) -ine $Entry.Leaf) {
            throw "The saved local images path '$($Entry.PublishedPath)' does not name the $($Entry.Leaf) share."
        }
        $published = Get-LocalLabStorageSharePath -ShareName $Entry.Leaf -Platform $platform
        $comparison = if ($platform -eq 'windows') { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
        if ($published -and -not [string]::Equals($published, $Entry.Target, $comparison)) {
            throw "Local image storage '$($Entry.PublishedPath)' publishes '$published' instead of the approved path '$($Entry.Target)'."
        }
    }
    $tag = if ($treeExists) { Get-SyzygyVerifiedTag -Path $tree }
    if ($Revalidate -and (($labExists -and -not $Entry.ApprovedState.LabExists) -or
            ($treeExists -and (-not $Entry.ApprovedState.TreeExists -or $tag -cne $Entry.ApprovedState.Tag)))) {
        throw "The storage identity at '$($Entry.Target)' changed during confirmation. Review the saved settings and rerun Remove-Syzygy.ps1."
    }
    return [pscustomobject]@{ LabExists = $labExists; Tree = $tree; TreeExists = $treeExists; Tag = $tag }
}

function Assert-SyzygyGuestsStopped {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$HostPlatform)

    $active = @(Get-SyzygyActiveServiceVM -RepoRoot $RepoRoot -HostPlatform $HostPlatform)
    if ($active.Count) {
        throw "Syzygy service VMs are still active: $($active.VMName -join ', '). No LabFolder was removed."
    }
}

function Remove-SyzygyShareEntry {
    <# .SYNOPSIS
    Delete one entry without recursion; an entry the share reports as already gone is not an error.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Remove-SyzygyLabTree owns confirmation and reaches this only after ShouldProcess approves the delete.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    try {
        if ([IO.Directory]::Exists($Path) -and -not ([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint)) {
            [IO.Directory]::Delete($Path, $false)
        } else { [IO.File]::Delete($Path) }
    } catch [IO.DirectoryNotFoundException], [IO.FileNotFoundException] {
        Write-Verbose "'$Path' reports as already gone: $($_.Exception.Message)"
    }
}

function Invoke-SyzygyRemainderWalk {
    <# .SYNOPSIS
    Delete one directory's emptied folders and entries that no longer open, children first, adding to Held each one the directory still lists after its delete; false when anything else is left.
    .DESCRIPTION
    A file that still opens is content the tree delete could not remove, and is
    left for the caller to report rather than deleted here.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.List[string]]$Held,
        [Parameter(Mandatory)][hashtable]$Budget,
        [string]$KeepRootEntry
    )
    try { $entries = [IO.Directory]::GetFileSystemEntries($Directory) }
    catch [IO.DirectoryNotFoundException] { return $true }
    catch { return $false }
    foreach ($entry in $entries) {
        if ($KeepRootEntry -and [IO.Path]::GetFileName($entry) -ceq $KeepRootEntry) { continue }
        if (--$Budget.Left -lt 0) { return $false }
        $heldBefore = $Held.Count
        $isDirectory = $false
        try { $isDirectory = [IO.Directory]::Exists($entry) -and -not ([IO.File]::GetAttributes($entry) -band [IO.FileAttributes]::ReparsePoint) }
        catch [IO.DirectoryNotFoundException], [IO.FileNotFoundException] { $isDirectory = $false }
        if ($isDirectory) {
            if (-not (Invoke-SyzygyRemainderWalk -Directory $entry -Held $Held -Budget $Budget)) { return $false }
            # A directory that holds a held entry cannot go either.
            if ($Held.Count -gt $heldBefore) { continue }
        } elseif ([IO.Path]::Exists($entry)) { return $false }
        try {
            Remove-SyzygyShareEntry -Path $entry
            $listed = [IO.Directory]::GetFileSystemEntries($Directory) -contains $entry
        } catch { return $false }
        if ($listed) { $Held.Add($entry) }
    }
    return $true
}

function Remove-SyzygyHeldRemainder {
    <# .SYNOPSIS
    Delete the emptied folders a failed tree delete left, and report the entries the share still lists afterwards.
    .DESCRIPTION
    An SMB server keeps a deleted entry listed as delete pending while another
    client holds it open, such as a Pool host with that folder mounted, and
    Linux and macOS clients report it as not found. Such a client can also
    answer an existence check from attributes the listing cached, so only a
    delete followed by a fresh listing tells that entry apart. OnlyHeld is
    false when anything else is left: a file that still opens, an entry whose
    delete fails for another reason, a directory that cannot be listed, or more
    than Limit entries.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Remove-SyzygyLabTree owns confirmation and reaches this only after ShouldProcess approves the delete.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Path, [int]$Limit = 1000, [string]$KeepRootEntry)
    $held = [Collections.Generic.List[string]]::new()
    $onlyHeld = Invoke-SyzygyRemainderWalk -Directory $Path -Held $held -Budget @{ Left = $Limit } -KeepRootEntry $KeepRootEntry
    return [pscustomobject]@{ OnlyHeld = $onlyHeld; Held = $held.ToArray() }
}

function Get-SyzygyStorageMount {
    <# .SYNOPSIS
    This host's live SMB mounts of the servers named in NetworkPath, other than the excluded mount points.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][string[]]$NetworkPath, [string[]]$Exclude = @())
    $servers = @($NetworkPath | ForEach-Object { (Get-PoolStorageUncPath -Path $_ -Style unix).TrimStart('/').Split('/')[0] })
    $skip = @($Exclude | Where-Object { $_ } | ForEach-Object { Get-PoolStorageComparableMountPoint -Path $_ })
    foreach ($line in @(Get-PoolStorageMountLine)) {
        $mount = ConvertFrom-PoolStorageMountLine -MountLine $line
        if (-not $mount -or -not ($servers -icontains $mount.HostName)) { continue }
        $point = Get-PoolStorageComparableMountPoint -Path $mount.MountPoint
        $excluded = if ($IsWindows) { $skip -icontains $point } else { $skip -ccontains $point }
        if ($excluded) { continue }
        [pscustomobject]@{ Remote = $mount.Remote; RemoteBare = $mount.RemoteBare; MountPoint = $mount.MountPoint }
    }
}

function Dismount-SyzygyTreeMount {
    <# .SYNOPSIS
    Release every other mount this host has inside the approved storage tiers.
    .DESCRIPTION
    A mount inside a tree holds that folder open on the server, and the server
    then cannot finish deleting it. Mounts of a share root or a storage parent
    are kept, because other labs can use them. Released without forcing open
    files closed.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string[]]$Target, [string[]]$Exclude = @())
    $trees = @($Target | ForEach-Object { (Get-PoolStorageUncPath -Path $_ -Style unix).Trim('/') })
    foreach ($mount in @(Get-SyzygyStorageMount -NetworkPath $Target -Exclude $Exclude)) {
        $inside = $trees | Where-Object { $mount.RemoteBare -ieq $_ -or $mount.RemoteBare.StartsWith("$_/", [StringComparison]::OrdinalIgnoreCase) }
        if (-not $inside -or -not $mount.MountPoint) { continue }
        if (-not $PSCmdlet.ShouldProcess($mount.MountPoint, "Release this host's mount of $($mount.Remote) before removing lab storage")) { continue }
        $released = Dismount-PoolStorageShare -MountPoint $mount.MountPoint
        if (-not $released.Ok) {
            throw "Could not release this host's mount of '$($mount.Remote)' at '$($mount.MountPoint)'. $($released.Detail) Close any files using the mount and retry. No lab folders were removed."
        }
        Write-Information "Released this host's mount of $($mount.Remote) at $($mount.MountPoint)." -InformationAction Continue
    }
}

function Format-SyzygyHeldWarning {
    <# .SYNOPSIS
    The warning for a tree whose deletion the share cannot finish, with what this host can tell about who holds it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$Target,
        [Parameter(Mandatory)][string[]]$Held,
        [object[]]$OtherMount = @()
    )
    if ($OtherMount.Count -gt 0) {
        $list = @($OtherMount | ForEach-Object { if ($_.MountPoint) { "$($_.Remote) at $($_.MountPoint)" } else { "$($_.Remote)" } }) -join '; '
    }
    if ($Held.Count -eq 1 -and $Held[0] -ceq $Target) {
        $text = "The $Kind directory '$Target' is empty. The NAS has an entry for it. An SMB client can keep the directory open."
        if ($OtherMount.Count) {
            $text += " Examine the mounts on this host ($list)."
        }
        return "$text On a Samba server, use 'smbstatus -L' and 'smbstatus -b' to identify the client. Release the mount on that client. Run Remove-Syzygy.ps1 again."
    }
    $text = "The $Kind data in $Target is deleted, but the NAS keeps $($Held -join ', ') while another SMB connection holds it open."
    if ($OtherMount.Count -gt 0) {
        return "$text This host still has these mounts of the storage server, and one of them can be holding it: $list. Release them, then run Remove-Syzygy.ps1 again."
    }
    return "$text This host has no other mount of the storage server, so another computer holds it, usually a Pool host that still has the pool share mounted. " +
        "On the NAS, as root, 'smbstatus -L' lists the folder with the process that holds it, and 'smbstatus -b' gives that process's computer address. " +
        'Once that computer releases its mount, run Remove-Syzygy.ps1 again to finish removing the tier and its empty LabFolder.'
}

function Get-SyzygyRecentPoolHost {
    <# .SYNOPSIS
    The Pool hosts whose identity record in the approved pool tier was recently refreshed.
    .DESCRIPTION
    A Pool host rewrites <tier>/hosts/info.<hostID>.yml after each cycle it
    copies to the share. Best-effort: a record that cannot be read is skipped.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][string]$Tree, [int]$Hours = 24, [datetime]$NowUtc = [datetime]::UtcNow)

    $found = @{}
    $hostsDir = Join-Path $Tree 'hosts'
    try { $records = [IO.Directory]::GetFiles($hostsDir, 'info.*.yml') }
    catch { Write-Verbose "Could not list '$hostsDir': $($_.Exception.Message)"; return }
    foreach ($record in $records) {
        try { $text = [IO.File]::ReadAllText($record) } catch { Write-Verbose "Could not read '$record': $($_.Exception.Message)"; continue }
        $value = @{}
        foreach ($key in 'hostUuid', 'hostname', 'lastSeenUtc') {
            $value[$key] = [regex]::Match($text, "(?m)^${key}:[ \t]*['""]?([^'""\r\n]*?)['""]?[ \t]*\r?$").Groups[1].Value
        }
        $seen = [datetime]::MinValue
        if (-not [datetime]::TryParse($value.lastSeenUtc, [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$seen)) { continue }
        if (($NowUtc - $seen).TotalHours -gt $Hours) { continue }
        $id = if ($value.hostUuid) { $value.hostUuid } else { [IO.Path]::GetFileName($record) -replace '^info\.|\.yml$', '' }
        if (-not $found.ContainsKey($id) -or $found[$id].LastSeenUtc -lt $seen) {
            $found[$id] = [pscustomobject]@{ HostID = $id; Hostname = $value.hostname; LastSeenUtc = $seen }
        }
    }
    return @($found.Values | Sort-Object LastSeenUtc -Descending)
}

function Remove-SyzygyLabTree {
    <# .SYNOPSIS
    Remove one approved storage tier; return the entries another SMB client still holds, if that is all that remains.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$Target, [Parameter(Mandatory)][AllowEmptyString()][string]$Tag,
        [switch]$Elevated, [string]$NasTier)

    if (-not (Test-SyzygyDirectoryComponent -Path $Target)) { return }
    if (-not $PSCmdlet.ShouldProcess($Target, 'Remove the Syzygy storage tier')) { return }
    if ((Get-SyzygyVerifiedTag -Path $Target) -cne $Tag) { throw "The storage identity at '$Target' changed during removal." }
    $tagPath = Join-Path $Target 'syzygy.tag'
    # Keep any tag until the other entries are gone so an interrupted removal
    # can validate the same tier before retrying.
    $treeWarning = @()
    $remaining = @([IO.Directory]::GetFileSystemEntries($Target) | Where-Object { $_ -cne $tagPath })
    if ($Elevated) {
        # The operator owns the tier root but its SMB account can own files
        # beneath it. rm unlinks child symlinks without following them.
        foreach ($child in $remaining) {
            $removal = Invoke-YurunaSudo -Argument @('rm', '-rf', '--', $child) -Reason 'remove the storage tier contents the share account wrote'
            if ($removal.ExitCode -ne 0) { throw "Could not remove '$child': $($removal.Output.Trim())" }
        }
    } else {
        foreach ($budget in 15, 45) {
            if (-not $remaining.Count) { break }
            if ($budget -eq 45) {
                Write-Information "The share has not finished deleting '$Target'; retrying for up to $budget seconds." -InformationAction Continue
            }
            $deadline = [datetime]::UtcNow.AddSeconds($budget)
            foreach ($child in $remaining) {
                $seconds = [Math]::Max(1, [int][Math]::Ceiling(($deadline - [datetime]::UtcNow).TotalSeconds))
                $removed = Remove-PoolStorageTree -Path $child -BudgetSeconds $seconds -WarningAction SilentlyContinue -WarningVariable treeWarning -Confirm:$false
                if (-not $removed -and [datetime]::UtcNow -ge $deadline) { break }
            }
            $remaining = @([IO.Directory]::GetFileSystemEntries($Target) | Where-Object { $_ -cne $tagPath })
            if (-not $remaining.Count) { break }
            $remainder = Remove-SyzygyHeldRemainder -Path $Target -KeepRootEntry 'syzygy.tag'
            if ($remainder.OnlyHeld -and $remainder.Held.Count -gt 0) { return $remainder.Held }
            $remaining = @([IO.Directory]::GetFileSystemEntries($Target) | Where-Object { $_ -cne $tagPath })
        }
    }
    $remaining = @([IO.Directory]::GetFileSystemEntries($Target) | Where-Object { $_ -cne $tagPath })
    if ($remaining.Count) { throw "Could not remove all contents of '$Target'. $(@($treeWarning)[-1])".TrimEnd() }
    if ((Get-SyzygyVerifiedTag -Path $Target) -cne $Tag) { throw "The storage identity at '$Target' changed during removal." }
    if ($Tag) { Remove-Item -LiteralPath $tagPath -Force -Confirm:$false }

    # Deleting the final empty directory is separate from deleting its tag.
    # Never recapture an identity if the NAS retains or replaces that directory.
    try {
        Remove-SyzygyEmptyDirectory -Path $Target -Elevated:$Elevated -NasTier $NasTier -Confirm:$false
        if (Test-SyzygyDirectoryComponent -Path $Target) {
            if ($NasTier -and -not (Test-SyzygyDirectoryHasEntry -Path $Target)) { return $Target }
            throw "The directory is still present."
        }
        # An SMB server can show a directory that the client can no longer open.
        if ($NasTier) {
            $parent = [IO.Path]::GetDirectoryName($Target)
            try {
                if ([IO.Directory]::GetFileSystemEntries($parent) -ccontains $Target) { return $Target }
            } catch [IO.DirectoryNotFoundException] { return }
        }
    } catch {
        throw "Cleared the contents of '$Target', but could not remove the tier directory: $($_.Exception.Message) Check the NAS and release any mounts holding this directory."
    }
}

function Remove-SyzygyEmptyDirectory {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Path, [switch]$Elevated, [string]$NasTier)

    if (-not $PSCmdlet.ShouldProcess($Path, 'Remove the empty Syzygy storage directory')) { return }
    # A nonrecursive delete preserves any sibling a concurrent writer adds.
    $delays = @(1, 2, 4, 8, 15)
    for ($attempt = 0; ; $attempt++) {
        $deleting = $false
        try {
            if (-not (Test-SyzygyDirectoryComponent -Path $Path) -or (Test-SyzygyDirectoryHasEntry -Path $Path)) { return }
            if ($Elevated) {
                $pruned = Invoke-YurunaSudo -Argument @('rmdir', '--', $Path) -Reason 'remove the empty Syzygy storage directory'
                if ($pruned.ExitCode -ne 0) { throw [IO.IOException]::new($pruned.Output.Trim()) }
            } else {
                $deleting = $true
                [IO.Directory]::Delete($Path, $false)
            }
            return
        } catch [IO.DirectoryNotFoundException] {
            Write-Verbose "The directory '$Path' is already gone."
            return
        } catch {
            if ($attempt -lt 19) { Start-Sleep -Milliseconds 250; continue }
            # The inner exception has the Unix EBUSY code or the Windows code for a sharing or lock violation.
            $cause = $_.Exception.GetBaseException()
            $busy = if ($IsWindows) { $cause.HResult -in 0x80070020, 0x80070021 } else { $cause.HResult -eq 16 }
            if (-not $NasTier -or -not $deleting -or $cause -isnot [IO.IOException] -or -not $busy) {
                throw "Could not remove empty directory '$Path': $($_.Exception.Message)"
            }
            $retry = $attempt - 19
            if ($retry -eq 0) {
                Write-Information "The NAS directory '$NasTier' is busy. The script will wait up to 30 more seconds." -InformationAction Continue
            }
            # The caller must make sure that the directory is empty before it shows a warning.
            if ($retry -ge $delays.Count) { return }
            Start-Sleep -Seconds $delays[$retry]
        }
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

function Assert-SyzygySavedStorage {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][Collections.IDictionary]$Storage)

    $current = Get-YurunaConfigContent -ID test-config -RepoRoot $RepoRoot -Path $Path -NoCache -ThrowOnError
    if ($current['networkStorage'] -isnot [Collections.IDictionary]) { throw 'The saved Syzygy storage settings changed during removal.' }
    foreach ($key in 'labFolder', 'labStorageRoot', 'poolStorageNetworkPath', 'poolStorageSmbAccount', 'poolStorageMountPoint',
        'stashStorageNetworkPath', 'stashStorageSmbAccount', 'stashStorageMountPoint',
        'imageStorageNetworkPath', 'imageStorageSmbAccount', 'imageStorageMountPoint') {
        if ([string]$current['networkStorage'][$key] -cne [string]$Storage[$key]) {
            throw "The saved Syzygy storage setting networkStorage.$key changed during removal. Review the settings and rerun Remove-Syzygy.ps1."
        }
    }
}

# --- REGION: Configuration
$configPath = Get-YurunaConfigPath -ID test-config -RepoRoot $repoRoot
$config = Get-YurunaConfigContent -ID test-config -RepoRoot $repoRoot -Path $configPath -NoCache -ThrowOnError
$storage = $config['networkStorage']
if ($storage -isnot [Collections.IDictionary] -or [string]::IsNullOrWhiteSpace($storage['labFolder'])) {
    throw "No LabFolder is saved in '$configPath'. Configure the lab storage before running Remove-Syzygy.ps1."
}
$folder = Resolve-YurunaLabFolder -LabFolder $storage['labFolder']
if ($PSBoundParameters.ContainsKey('LabFolder') -and (Resolve-YurunaLabFolder -LabFolder $LabFolder) -cne $folder) {
    throw "The requested LabFolder '$LabFolder' differs from the saved LabFolder '$folder'."
}
$binding = Get-SyzygyStorageBinding -RepoRoot $repoRoot -Config $config
if ($binding.Recorded -and $binding.Rebuild) {
    throw "The storage settings in '$configPath' differ from the last successful Syzygy start. Review the saved settings before removal."
}
$localParent = ([string]$storage['labStorageRoot']).Trim()
if ($localParent) {
    if (-not [IO.Path]::IsPathFullyQualified($localParent)) { throw 'The saved local lab storage parent must be an absolute path.' }
    if (-not $IsWindows -and $localParent.Contains('\')) { throw 'The saved local lab storage parent cannot contain a backslash on this platform.' }
    $localParent = [IO.Path]::GetFullPath($localParent)
}
$sharedImages = if (-not $localParent) { ([string]$storage['imageStorageNetworkPath']).Trim() }
if ($sharedImages) {
    Assert-YurunaImagesNasPath -NetworkPath $sharedImages -Storage $storage
}
$tiers = @(Get-SyzygyRemovalTier -Storage $storage -Folder $folder -LocalParent $localParent)
$targetPaths = @($tiers.Target)
$labTargets = @($tiers.LabTarget | Sort-Object -CaseSensitive -Unique)
$targetDescriptions = foreach ($entry in $tiers) {
    $published = if ($entry.PublishedPath) { " (published SMB path: $($entry.PublishedPath))" }
    "$($entry.Kind): $($entry.Target)$published"
}

# --- REGION: Preview the removal
if ($sharedImages) {
    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.syzygy.images_retained' -Arguments @{ networkPath = $sharedImages })
    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.syzygy.images_manual_delete')
}
if ($WhatIfPreference) {
    foreach ($description in $targetDescriptions) { Write-Information "What if: remove $description if present and approved." -InformationAction Continue }
    foreach ($lab in $labTargets) { Write-Information "What if: remove LabFolder $lab if empty and a tier is approved." -InformationAction Continue }
    Write-Information 'A removal run lists active local Syzygy service VMs before confirmation, then checks the storage tags.' -InformationAction Continue
    return
}

# --- REGION: Elevation check
if (-not (Test-YurunaCanPrompt)) { throw 'Removing Syzygy storage requires an interactive terminal.' }
if ($IsWindows) {
    if (-not (Yuruna.Common\Test-AdministratorAccess)) { throw 'Remove-Syzygy.ps1 requires Administrator rights on Windows. Open PowerShell with Run as Administrator and rerun the command.' }
} elseif (-not (Initialize-SudoCache -ShowWhenAuthorized -Reasons @('stop the Syzygy service VMs, mount lab storage, and remove local LabFolder trees'))) {
    throw 'Sudo authorization is required for Syzygy teardown.'
}

# --- REGION: Confirm removal
# An unattended libvirt group relaunch cannot collect the destructive confirmation.
$hostPlatform = Get-HostPlatform
$active = @(Get-SyzygyActiveServiceVM -RepoRoot $repoRoot -HostPlatform $hostPlatform)
if ($active.Count) {
    Write-Information 'Active Syzygy service VMs and their files to remove:' -InformationAction Continue
    foreach ($vm in $active) { Write-Information "  $($vm.VMName)" -InformationAction Continue }
    Write-Information 'The Syzygy host services will also stop.' -InformationAction Continue
}
Write-Information 'Storage tiers to remove if present:' -InformationAction Continue
foreach ($description in $targetDescriptions) { Write-Information "  $description" -InformationAction Continue }
foreach ($lab in $labTargets) { Write-Information "  LabFolder: $lab (if empty and a tier is approved)" -InformationAction Continue }
$question = if ($active.Count) { 'Permanently remove the listed Syzygy VMs and storage?' } else { 'Permanently remove the listed Syzygy storage?' }
$planTargets = @($active.VMName) + $targetPaths + $labTargets
if (-not $PSCmdlet.ShouldProcess(($planTargets -join ', '), 'Remove the listed Syzygy VMs and storage') -or
    -not (Read-YurunaYesNo -Question $question -Destructive)) {
    Write-Information 'Removal canceled. No Syzygy VMs or storage were removed.' -InformationAction Continue
    return
}

# --- REGION: Verify the removal targets
Assert-SyzygySavedStorage -RepoRoot $repoRoot -Path $configPath -Storage $storage
$hostTag = Get-YurunaSyzygyHostTag
if ($hostTag -cnotmatch '\A[0-9a-f]{64}\z') { throw 'Could not determine the local Syzygy host tag.' }
$mounts = [Collections.Generic.List[object]]::new()
$passwords = @{}
try {
    if ($localParent) {
        Import-Module (Join-Path $modules 'Test.LocalLabStorage.psm1') -Global -DisableNameChecking -Verbose:$false
    } else {
        Import-Module (Join-Path $modules 'Test.Extension.psm1') -Global -DisableNameChecking -Verbose:$false
        $null = @(Import-Extension -Area authentication -RequireSingle)
        $getter = Get-Command -Name Get-Password -ErrorAction SilentlyContinue
        if (-not $getter -or -not $getter.Parameters.ContainsKey('ReadOnly')) {
            throw 'The authentication provider must support reading saved NAS passwords without changing the vault.'
        }
        foreach ($user in @($tiers.User | Sort-Object -Unique)) {
            $password = Get-Password -Username $user -ReadOnly
            if ([string]::IsNullOrEmpty($password)) {
                throw "No password is saved for NAS account '$user'. Configure the account before running Remove-Syzygy.ps1."
            }
            $passwords[$user] = [Net.NetworkCredential]::new('', $password).SecurePassword
            $password = $null
        }
        foreach ($entry in $tiers) {
            $point = Get-PoolStorageLabMountPoint -Exclude @($mounts | ForEach-Object LocalPath)
            # Inspect nested parents from the share root to detect links in those paths.
            # Verification need not write a probe in the retained share root.
            $mount = [pscustomobject]@{ NetworkPath = $entry.ShareRoot; NetworkUser = $entry.User; LocalPath = $point; Mounted = $false }
            $mounts.Add($mount)
            $entry.Config = $mount
            if (-not (Connect-YurunaPoolStorage -Config $mount -SecurePassword $passwords[$entry.User] -Temporary -SkipWriteProbe -Confirm:$false)) {
                throw "Could not mount the $($entry.Kind) NAS share '$($entry.ShareRoot)' for parent '$($entry.Parent)' as '$($entry.User)': $(Get-PoolStorageLastMountError)"
            }
        }
    }
    foreach ($entry in $tiers) { $entry.ApprovedState = Get-SyzygyRemovalState -Entry $entry -Folder $folder }
    $foreign = @($tiers | Where-Object { $_.ApprovedState.Tag -and $_.ApprovedState.Tag -cne $hostTag })
    $untagged = @($tiers | Where-Object { $_.ApprovedState.TreeExists -and -not $_.ApprovedState.Tag })

    if ($tiers[0].ApprovedState.TreeExists) {
        $poolHosts = @(Get-SyzygyRecentPoolHost -Tree $tiers[0].ApprovedState.Tree)
        if ($poolHosts.Count) {
            Write-Warning ('These Pool hosts used this LabFolder in the last 24 hours. A host that still has the pool share mounted ' +
                'keeps the pool folder on the storage server until it releases the mount, so unmount the share on them first:')
            foreach ($poolHost in $poolHosts) {
                Write-Information ("  {0} ({1}), last seen {2:yyyy-MM-dd HH:mm} UTC" -f $poolHost.Hostname, $poolHost.HostID, $poolHost.LastSeenUtc) -InformationAction Continue
            }
        }
    }
    if ($foreign.Count) {
        Write-Warning 'The following storage tiers are tagged by another Syzygy host:'
        foreach ($entry in $foreign) { Write-Information "  $($entry.Target) ($($entry.ApprovedState.Tag))" -InformationAction Continue }
    }
    if ($untagged.Count) {
        Write-Warning 'The creating host could not be verified for these storage tiers because syzygy.tag is missing:'
        foreach ($entry in $untagged) { Write-Information "  $($entry.Target)" -InformationAction Continue }
    }
    if ($foreign.Count -or $untagged.Count) {
        $ownershipQuestion = if ($foreign.Count -and $untagged.Count) {
            'Permanently remove storage tagged by another Syzygy host or without a syzygy.tag?'
        } elseif ($foreign.Count) {
            'Permanently remove storage tagged by another Syzygy host?'
        } else {
            'Permanently remove storage without a syzygy.tag?'
        }
        if (-not (Read-YurunaYesNo -Question $ownershipQuestion -Destructive)) {
            Write-Information 'Removal canceled. No Syzygy VMs or storage were removed.' -InformationAction Continue
            return
        }
    }

    # --- REGION: Stop the active Syzygy service VMs
    Assert-SyzygySavedStorage -RepoRoot $repoRoot -Path $configPath -Storage $storage
    foreach ($entry in $tiers) { $null = Get-SyzygyRemovalState -Entry $entry -Folder $folder -Revalidate }
    $currentActive = @(Get-SyzygyActiveServiceVM -RepoRoot $repoRoot -HostPlatform $hostPlatform)
    $unapproved = @($currentActive | Where-Object { $_.VMName -cnotin $active.VMName })
    if ($unapproved.Count) {
        throw "Unapproved Syzygy service VMs became active during confirmation: $($unapproved.VMName -join ', '). No Syzygy VMs or storage were removed."
    }
    if ($currentActive.Count) {
        Remove-SyzygyServiceVM -RepoRoot $repoRoot -Target $currentActive -StopParameters @{ Confirm = $false }
    }
    Assert-SyzygyGuestsStopped -RepoRoot $repoRoot -HostPlatform $hostPlatform
    if ($active.Count) { Stop-SyzygyLocalService -RepoRoot $repoRoot -StopParameters @{ Confirm = $false } }

    # --- REGION: Release the affected mounts
    Assert-SyzygySavedStorage -RepoRoot $repoRoot -Path $configPath -Storage $storage
    foreach ($entry in $tiers) { $null = Get-SyzygyRemovalState -Entry $entry -Folder $folder -Revalidate }
    Write-Information "Releasing this host's mounts of the approved storage tiers." -InformationAction Continue
    if ($localParent) {
        foreach ($target in $targetPaths) { Dismount-SyzygyLabStorage -Config $config -LocalTarget $target -Confirm:$false }
    } else {
        Dismount-SyzygyLabStorage -Config $config -NasTarget $targetPaths -Confirm:$false
        Dismount-SyzygyTreeMount -Target $targetPaths -Exclude @($mounts | ForEach-Object LocalPath) -Confirm:$false
    }

    # --- REGION: Remove the storage tiers
    Assert-SyzygySavedStorage -RepoRoot $repoRoot -Path $configPath -Storage $storage
    foreach ($entry in $tiers) { $null = Get-SyzygyRemovalState -Entry $entry -Folder $folder -Revalidate }
    $deleteFailures = [Collections.Generic.List[string]]::new()
    $elevated = (-not $IsWindows -and [bool]$localParent)
    foreach ($entry in $tiers) {
        Assert-SyzygySavedStorage -RepoRoot $repoRoot -Path $configPath -Storage $storage
        Assert-SyzygyGuestsStopped -RepoRoot $repoRoot -HostPlatform $hostPlatform
        $state = Get-SyzygyRemovalState -Entry $entry -Folder $folder -Revalidate
        try {
            if ($entry.Kind -eq 'images') {
                $null = Remove-LocalLabStorageShare -ShareName $entry.Leaf -ExpectedPath @{ $entry.Leaf = $entry.Target } -Confirm:$false
            }
            if (-not $state.TreeExists) { continue }
            Write-Information "Removing $($entry.Target); a large tree can take several minutes." -InformationAction Continue
            $nasTier = if ($entry.Config) { $entry.Target }
            $held = @(Remove-SyzygyLabTree -Target $state.Tree -Tag $state.Tag -Elevated:$elevated -NasTier $nasTier -Confirm:$false)
            if ($held.Count -eq 0) {
                Write-Information "Removed $($entry.Target)." -InformationAction Continue
                continue
            }
            $names = @($held | ForEach-Object {
                if ($_ -ceq $state.Tree) { $entry.Target }
                else { "$($entry.Target)/$([IO.Path]::GetRelativePath($state.Tree, $_).Replace('\', '/'))" }
            })
            $otherMounts = @(if ($nasTier) { Get-SyzygyStorageMount -NetworkPath $nasTier -Exclude @($mounts | ForEach-Object LocalPath) })
            Write-Warning (Format-SyzygyHeldWarning -Kind $entry.Kind -Target $entry.Target -Held $names -OtherMount $otherMounts)
        } catch {
            $deleteFailures.Add("$($entry.Kind) $($entry.Target): $($_.Exception.Message)")
        }
    }
    foreach ($labTarget in $labTargets) {
        $entry = $tiers | Where-Object { $_.LabTarget -ceq $labTarget -and $_.ApprovedState.TreeExists } | Select-Object -First 1
        if (-not $entry) { continue }
        Assert-SyzygyGuestsStopped -RepoRoot $repoRoot -HostPlatform $hostPlatform
        try {
            $lab = Resolve-SyzygyRemovalLabPath -Entry $entry -Folder $folder
            if (Test-SyzygyDirectoryComponent -Path $lab) {
                Remove-SyzygyEmptyDirectory -Path $lab -Elevated:$elevated -Confirm:$false
                if (-not (Get-SyzygyExistingItem -Path $lab)) {
                    Write-Information "Removed empty LabFolder '$labTarget'." -InformationAction Continue
                }
            }
        } catch {
            $deleteFailures.Add("$($entry.LabTarget): $($_.Exception.Message)")
        }
    }
    if ($deleteFailures.Count) { throw "LabFolder removal was incomplete: $($deleteFailures -join '; ')" }
} finally {
    if ($mounts.Count) { Write-Information 'Releasing the temporary NAS mounts.' -InformationAction Continue }
    foreach ($mount in $mounts) {
        $warning = Dismount-SyzygyTemporaryMount -Config $mount
        if ($warning) { Write-Warning $warning }
    }
    foreach ($password in $passwords.Values) { $password.Dispose() }
}
