<#PSScriptInfo
.VERSION 2026.12.14
.GUID 42df6fd4-668c-4f4e-96c2-48e1a49e2f10
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna kvm storage access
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

Import-Module (Join-Path $PSScriptRoot '../../../automation/Yuruna.Common.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../../automation/Yuruna.Globalization.psm1') -DisableNameChecking

# --- REGION: Get-KvmStorageSearchDirectory
function Get-KvmStorageSearchDirectory {
    <# .SYNOPSIS
        Return each directory libvirt-qemu must traverse to reach the storage.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string[]]$Directory)

    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($path in $Directory) {
        $canonical = Resolve-YurunaCanonicalPath -Path $path
        if (-not $canonical.Resolved) {
            Write-Warning "Could not resolve the KVM storage path '$path'."
            continue
        }
        for ($item = [IO.DirectoryInfo]::new($canonical.Path); $item.Parent; $item = $item.Parent) {
            if ($seen.Add($item.FullName)) { $item.FullName }
        }
    }
}

# --- REGION: Get-KvmStorageSearchAcl
function Get-KvmStorageSearchAcl {
    <# .SYNOPSIS
        Read the named libvirt-qemu access entry, the mask, and public access.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Directory)

    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) {
        if (-not (Test-Path -LiteralPath $Directory)) {
            return [pscustomobject]@{ Missing = $true; Entry = ''; Mask = ''; Other = '' }
        }
        return
    }
    if (-not (Get-Command -Name 'getfacl' -ErrorAction SilentlyContinue)) { return }
    $entries = @(& getfacl -cp -- $Directory 2>$null)
    if ($LASTEXITCODE -ne 0) { return }

    $user = $entries -match '^user:libvirt-qemu:'
    $mask = $entries -match '^mask::'
    $other = $entries -match '^other::'
    [pscustomobject]@{
        Missing = $false
        Entry = ($user -replace '^user:libvirt-qemu:([rwx-]{3}).*$', '$1') -join ''
        Mask = ($mask -replace '^mask::([rwx-]{3}).*$', '$1') -join ''
        Other = ($other -replace '^other::([rwx-]{3}).*$', '$1') -join ''
    }
}

# --- REGION: Grant-KvmStorageSearchAccess
function Grant-KvmStorageSearchAccess {
    <#
    .SYNOPSIS
        Allow libvirt-qemu to traverse only the directories used by KVM storage.
    .DESCRIPTION
        A named-user ACL adds directory search permission while preserving
        listing and file permissions. Preserve any existing entry and mask.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string[]]$Directory)

    if (-not (Get-Command -Name 'setfacl' -ErrorAction SilentlyContinue)) { return }
    & getent passwd libvirt-qemu *> $null
    if ($LASTEXITCODE -ne 0) { return }
    $owner = Get-YurunaCurrentOwnerID
    foreach ($path in (Get-KvmStorageSearchDirectory -Directory $Directory)) {
        $acl = Get-KvmStorageSearchAcl -Directory $path
        if (-not $acl -or $acl.Missing) { continue }
        if ($acl.Entry) {
            if ($acl.Entry -notlike '*x' -or ($acl.Mask -and $acl.Mask -notlike '*x')) {
                Write-Warning "The existing ACL on '$path' denies libvirt-qemu search access."
            }
            continue
        }
        if ($acl.Other -like '*x') { continue }
        if ($acl.Mask -and $acl.Mask -notlike '*x') {
            Write-Warning "The existing ACL mask on '$path' denies libvirt-qemu search access."
            continue
        }
        $directoryOwner = Get-YurunaPathOwnerID -Path $path -Platform linux
        if (-not $owner.Resolved -or -not $directoryOwner.Resolved -or $directoryOwner.OwnerId -ne $owner.OwnerId) {
            Write-Warning "Cannot grant libvirt-qemu search access on '$path' from this account."
            continue
        }
        if ($PSCmdlet.ShouldProcess($path, 'Grant libvirt-qemu directory search access')) {
            $maskOption = @(if ($acl.Mask) { '-n' })
            & setfacl @maskOption -m 'u:libvirt-qemu:--x' -- $path 2>$null
            if ($LASTEXITCODE -ne 0) {
                Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_e66e5fac2f0dcb7f' -Arguments @{ home = "$path" })
            }
        }
    }
}

Export-ModuleMember -Function Get-KvmStorageSearchDirectory, Get-KvmStorageSearchAcl, Grant-KvmStorageSearchAccess
