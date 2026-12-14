<#PSScriptInfo
.VERSION 2026.12.13
.GUID 42a84f20-f77b-4ef2-af1b-b680510b5013
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna state-file atomic-write sidecar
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

Import-Module (Join-Path $PSScriptRoot 'Yuruna.Globalization.psm1') -DisableNameChecking


<#
.SYNOPSIS
    Atomic write primitive for Yuruna state sidecars (pidfiles, JSON
    sidecars, runtime markers).
.DESCRIPTION
    Single source of truth for the temp-file + rename pattern used by
    every Yuruna state sidecar. Design notes (concurrent-reader
    guarantees, per-writer unique temp naming, boot-recovery contract)
    live at https://yuruna.link/42d38664-001d.
#>


function Write-YurunaStateFile {
    <#
    .SYNOPSIS
        Atomic temp-file + rename writer for a string payload.
    .PARAMETER Path
        Destination path. Parent directory MUST already exist.
    .PARAMETER Content
        String payload to write.
    .PARAMETER WithBom
        Write UTF-8 with BOM. Default is UTF-8 without BOM (matches
        what JSON / YAML / shell consumers expect; the BOM trips most
        non-PowerShell parsers).
    .PARAMETER WarnOnFailure
        Also report a write that did not happen as a warning naming the path and
        its cause. For a record whose absence a reader cannot tell from "nothing
        happened": a failure record, its history, a remediation decision.
    .PARAMETER ClearReadOnly
        Clear a Windows read-only destination attribute before replacing it.
    .PARAMETER RetryRename
        Retry an I/O or access error during rename for about two seconds.
    .PARAMETER Private
        Restrict the temporary file to the current user before writing content.
    .PARAMETER ThrowOnFailure
        Throw when the write cannot be published.
    .OUTPUTS
        [bool] $true on success, $false when temp write or rename fails.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions',
        '', Justification = 'ShouldProcess wraps the actual write below; attribute is on the function.')]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
        [switch]$WithBom,
        [switch]$WarnOnFailure,
        [switch]$ClearReadOnly,
        [switch]$RetryRename,
        [switch]$Private,
        [switch]$ThrowOnFailure
    )
    if (-not $PSCmdlet.ShouldProcess($Path, (Format-YurunaOperatorMessage -Key 'runner.operator_918cd3bc5faa52b6'))) { return $true }
    $encoding = if ($WithBom) {
        [System.Text.UTF8Encoding]::new($true)
    } else {
        [System.Text.UTF8Encoding]::new($false)
    }
    # Per-writer unique temp name. See https://yuruna.link/42d38664-001d
    # for why a fixed "$Path.tmp" is unsafe under concurrent writers.
    $tmp = "$Path.$PID-$([guid]::NewGuid().ToString('N')).tmp"
    $created = $false
    try {
        $stream = New-YurunaStateFileStream -Path $tmp -Private:$Private
        $created = $true
        try {
            if ($Private -and -not [OperatingSystem]::IsWindows()) {
                [IO.File]::SetUnixFileMode($stream.SafeFileHandle, [IO.UnixFileMode]'UserRead, UserWrite')
            }
            $writer = [IO.StreamWriter]::new($stream, $encoding, 4096, $true)
            try { $writer.Write($Content) } finally { $writer.Dispose() }
            # A power loss between the rename and the data reaching the disk
            # can leave an empty file. Publish only after flushing the data.
            $stream.Flush($true)
        } finally { $stream.Dispose() }
        if ($ClearReadOnly -and [OperatingSystem]::IsWindows() -and [IO.File]::Exists($Path)) {
            $attributes = [IO.File]::GetAttributes($Path)
            if ($attributes -band [IO.FileAttributes]::ReadOnly) {
                [IO.File]::SetAttributes($Path, $attributes -band -bnot [IO.FileAttributes]::ReadOnly)
            }
        }
        Move-YurunaStateFile -Source $tmp -Destination $Path -Retry:$RetryRename
        $created = $false
        return $true
    } catch {
        $message = $_.Exception.GetBaseException().Message
        Write-Verbose "Write-YurunaStateFile: '$Path' could not be replaced: $message"
        if ($WarnOnFailure) { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.state_file_write_failed' -Arguments @{ path = "$Path"; message = $message }) }
        if ($ThrowOnFailure) { throw "State file '$Path' could not be replaced: $message" }
        return $false
    } finally {
        if ($created) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function New-YurunaStateFileStream {
    <#
    .SYNOPSIS
        Open a new temporary file with its requested permissions from creation.
    #>
    [CmdletBinding()]
    [OutputType([IO.FileStream])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Only called after Write-YurunaStateFile confirms the write.')]
    param([string]$Path, [switch]$Private)
    if ($Private -and [OperatingSystem]::IsWindows()) {
        return [IO.FileSystemAclExtensions]::Create([IO.FileInfo]::new($Path), [IO.FileMode]::CreateNew,
            [Security.AccessControl.FileSystemRights]::Write, [IO.FileShare]::Read, 4096, [IO.FileOptions]::None,
            (Get-YurunaPrivateAcl))
    }
    $options = [IO.FileStreamOptions]@{ Mode = 'CreateNew'; Access = 'Write'; Share = 'Read' }
    if ($Private) { $options.UnixCreateMode = [IO.UnixFileMode]'UserRead, UserWrite' }
    return [IO.FileStream]::new($Path, $options)
}

function Move-YurunaStateFile {
    <#
    .SYNOPSIS
        Publish a temporary state file atomically, with an optional bounded retry.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Only called after Write-YurunaStateFile confirms the write.')]
    param([string]$Source, [string]$Destination, [switch]$Retry)
    # Move-Item -Force deletes before renaming, leaving a gap that a reader can see.
    for ($attempt = 1; ; $attempt++) {
        try {
            [IO.File]::Move($Source, $Destination, $true)
            return
        } catch [IO.IOException], [UnauthorizedAccessException] {
            if (-not $Retry -or $attempt -ge 20) { throw }
            Start-Sleep -Milliseconds 100
        }
    }
}

function Get-YurunaPrivateAcl {
    <#
    .SYNOPSIS
        Build an ACL for a file or directory accessible only to the current user.
    #>
    [CmdletBinding()]
    [OutputType([Security.AccessControl.FileSystemSecurity])]
    param([switch]$Directory)
    $owner = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl = if ($Directory) { [Security.AccessControl.DirectorySecurity]::new() } else { [Security.AccessControl.FileSecurity]::new() }
    $inheritance = if ($Directory) { [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit' } else { [Security.AccessControl.InheritanceFlags]::None }
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner($owner)
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            $owner, [Security.AccessControl.FileSystemRights]::FullControl, $inheritance,
            [Security.AccessControl.PropagationFlags]::None, [Security.AccessControl.AccessControlType]::Allow))
    return $acl
}

function Set-DirectoryPrivate {
    <#
    .SYNOPSIS
        Restrict a directory to the current user, before any secret is written into it.
    .PARAMETER Path
        Directory to protect. Create it if absent.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Path)
    if (-not $PSCmdlet.ShouldProcess($Path, (Format-YurunaOperatorMessage -Key 'runner.operator_258aa0a2968ed154'))) { return }
    if ([OperatingSystem]::IsWindows()) {
        $acl = Get-YurunaPrivateAcl -Directory
        if ([IO.Directory]::Exists($Path)) {
            [IO.FileSystemAclExtensions]::SetAccessControl([IO.DirectoryInfo]::new($Path), $acl)
        } else {
            $null = [IO.FileSystemAclExtensions]::CreateDirectory($acl, $Path)
        }
    } else {
        $mode = [IO.UnixFileMode]'UserRead, UserWrite, UserExecute'
        $null = [IO.Directory]::CreateDirectory($Path, $mode)
        [IO.File]::SetUnixFileMode($Path, $mode)
    }
}

function Use-YurunaVaultLock {
    <#
    .SYNOPSIS
        Hold the named cross-process vault mutex while invoking an action.
    .PARAMETER VaultPath
        Vault path identifying the mutex. The path need not exist.
    .PARAMETER Action
        Operation to execute under the lock.
    .PARAMETER CanonicalPath
        Canonicalize the path before hashing. Omit while sharing the mutex with
        hosts whose authentication module hashes the path as supplied.
    .OUTPUTS
        [object] The action's output.
    #>
    [CmdletBinding()]
    [OutputType([object])]
    param(
        [Parameter(Mandatory)][string]$VaultPath,
        [Parameter(Mandatory)][scriptblock]$Action,
        [switch]$CanonicalPath
    )
    if ($CanonicalPath) {
        Import-Module (Join-Path $PSScriptRoot 'Yuruna.Common.psm1') -DisableNameChecking
        $resolved = Resolve-YurunaCanonicalPath -Path $VaultPath
        $VaultPath = if ($resolved.Resolved) { $resolved.Path } else { [IO.Path]::GetFullPath($VaultPath) }
    }
    $bytes = [Text.Encoding]::UTF8.GetBytes($VaultPath.ToLowerInvariant())
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA1]::HashData($bytes)).ToLowerInvariant()
    $name = "Yuruna.Vault.$hash"
    try {
        $mutex = [Threading.Mutex]::new($false, $name)
    } catch {
        throw "config-lock-busy: Vault mutex '$name' could not be opened: $($_.Exception.GetBaseException().Message)"
    }
    $acquired = $false
    try {
        try {
            $acquired = $mutex.WaitOne([TimeSpan]::FromSeconds(30))
        } catch {
            if ($_.Exception.GetBaseException() -isnot [Threading.AbandonedMutexException]) { throw }
            # An abandoned mutex is granted to the waiter even though WaitOne throws.
            $acquired = $true
        }
        if (-not $acquired) { throw "config-lock-busy: Vault mutex '$name' could not be acquired within 30 s." }
        return & $Action
    } finally {
        if ($acquired) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Write-YurunaStateFileJson {
    <#
    .SYNOPSIS
        Convenience wrapper that serializes -InputObject to JSON via
        ConvertTo-Json + delegates to Write-YurunaStateFile.
    .PARAMETER Path
        Destination JSON file path.
    .PARAMETER InputObject
        Anything ConvertTo-Json accepts (typically a hashtable).
    .PARAMETER Depth
        ConvertTo-Json depth. Default 10 gives headroom over the deepest
        current sidecar. Objects nested deeper than -Depth serialize as
        "@{...}" strings with NO error (the silent JSON depth-truncation
        trap class), so keep this ahead of the payload's real nesting.
    .PARAMETER Compress
        Emit single-line JSON (default; matches the format on-wire
        consumers expect). Pass -Compress:$false for pretty-printed
        output during local debugging.
    .PARAMETER WithBom
        Write UTF-8 with a BOM. Default is no BOM (what JSON consumers
        expect). Pass-through to Write-YurunaStateFile for the rare reader
        that needs one.
    .PARAMETER WarnOnFailure
        Pass-through to Write-YurunaStateFile; a serialization failure is
        reported the same way.
    .OUTPUTS
        [bool] $true on success, $false on serialization or write failure.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions',
        '', Justification = 'Delegates to Write-YurunaStateFile which gates with ShouldProcess.')]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$InputObject,
        [int]$Depth = 10,
        [bool]$Compress = $true,
        [switch]$WithBom,
        [switch]$WarnOnFailure
    )
    $json = $null
    try {
        if ($Compress) {
            $json = $InputObject | ConvertTo-Json -Compress -Depth $Depth
        } else {
            $json = $InputObject | ConvertTo-Json -Depth $Depth
        }
    } catch {
        Write-Verbose "Write-YurunaStateFileJson: ConvertTo-Json failed for $Path : $($_.Exception.Message)"
        if ($WarnOnFailure) { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.state_file_write_failed' -Arguments @{ path = "$Path"; message = "$($_.Exception.Message)" }) }
        return $false
    }
    if (-not $PSCmdlet.ShouldProcess($Path, (Format-YurunaOperatorMessage -Key 'runner.operator_40eeaa317b25e65f'))) { return $true }
    return (Write-YurunaStateFile -Path $Path -Content $json -WithBom:$WithBom -WarnOnFailure:$WarnOnFailure -Confirm:$false)
}

Export-ModuleMember -Function Write-YurunaStateFile, Write-YurunaStateFileJson, Set-DirectoryPrivate, Use-YurunaVaultLock
