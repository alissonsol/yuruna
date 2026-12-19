<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4208c0a7-cacd-4e3f-a54a-dc38c6dcd0b3
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna lab vault credential storage
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
.ICONURI
.EXTERNALMODULEDEPENDENCIES powershell-yaml
.REQUIREDSCRIPTS
.EXTERNALSCRIPTDEPENDENCIES
.RELEASENOTES
.PRIVATEDATA
#>

#requires -version 7

# See https://yuruna.link/4213a0b3-0090

Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Configuration.psm1') -DisableNameChecking

function Resolve-YurunaLabFolder {
<#
.SYNOPSIS
    Validate a relative lab folder that can be used by the SMB clients and guests.
.PARAMETER LabFolder
    Slash-separated folder names. Each starts with a letter or digit and can
    also contain dots, underscores, and hyphens.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$LabFolder)

    $folder = $LabFolder.Trim()
    if ($folder -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._-]*(?:/[A-Za-z0-9][A-Za-z0-9._-]*)*\z') {
        throw 'LabFolder must be a relative path such as syzygy/macos, with letters, digits, dots, underscores, or hyphens in each folder name.'
    }
    foreach ($part in $folder.Split('/')) {
        if ($part.EndsWith('.') -or $part -match '^(?:AUX|CON|PRN|NUL|COM[1-9]|LPT[1-9])(?:\.|$)') {
            throw "The LabFolder component '$part' cannot be used on all storage platforms."
        }
    }
    return $folder
}

# --- REGION: Get-YurunaSyzygyHostTag
function Get-YurunaSyzygyHostTag {
    <#
    .SYNOPSIS
        Return the SHA-256 owner tag for this host's Syzygy storage.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    Import-Module (Join-Path $PSScriptRoot 'Test.YurunaDirectory.psm1') -DisableNameChecking
    $hostID = Get-YurunaHostID
    if ([string]::IsNullOrWhiteSpace($hostID)) {
        throw 'The stable host ID could not be read for the Syzygy storage tag.'
    }
    $bytes = [Text.Encoding]::UTF8.GetBytes($hostID)
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
}

# Check both separators because the vault may have been copied from a host
# whose path syntax Split-Path on this machine does not recognize.
function Get-LabRootFromPoolPath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter()][AllowNull()][AllowEmptyString()][string]$PoolPath)
    $p = "$PoolPath".Trim().TrimEnd('\', '/')
    if ([string]::IsNullOrWhiteSpace($p)) { return '' }
    $idx = [Math]::Max($p.LastIndexOf('/'), $p.LastIndexOf('\'))
    if ($idx -lt 0) { return '' }        # bare name, no parent to report
    if ($idx -eq 0) { return '/' }       # '/yuruna.pool' -> the file system root
    return $p.Substring(0, $idx)
}

<#
.SYNOPSIS
Reduces the pool paths recorded by the labs on a machine to the DISTINCT storage roots they imply. Pure: the caller supplies the paths, so the agreement rule is testable without lab vaults on disk.
.DESCRIPTION
Returns 0, 1, or several roots, and the count is the answer the caller acts on: exactly one means every lab agrees and a new lab can adopt it; several means the machine's labs disagree and the operator has to say which one applies; none means there is nothing to adopt.

Disagreement is reported rather than resolved. Picking one would put a new lab's folders somewhere its siblings are not, which is precisely the mistake an inferred root is supposed to prevent.

WRAP THE CALL IN @(). PowerShell unrolls a single-element array on return, so the common one-lab case arrives as a bare string; an unwrapped `(Select-...)[0]` then indexes the first CHARACTER of the root ('/' or a drive letter) rather than the first root, and `.Count` reads as the string length.
#>
function Select-YurunaLabStorageRoot {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter()][AllowNull()][string[]]$PoolPath)
    $roots = [System.Collections.Generic.List[string]]::new()
    foreach ($p in @($PoolPath)) {
        $root = Get-LabRootFromPoolPath -PoolPath $p
        if ($root -and -not $roots.Contains($root)) { $roots.Add($root) }
    }
    return $roots.ToArray()
}

<#
.SYNOPSIS
Resolves the vault key a logical user's password is stored under: the users.yml `vaultKey` when it is set, else the user name itself. Pure.
.DESCRIPTION
Mirrors the rule Get-Password applies, so a caller reading the vault directly addresses the very slot the mount path will later read. A blank or whitespace-only mapping counts as unset -- that is the legacy shape where the user name IS its own key.
#>
function Resolve-YurunaLabVaultKey {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$LogicalUser,
        [Parameter()][AllowNull()][AllowEmptyString()][string]$MappedVaultKey
    )
    if ([string]::IsNullOrWhiteSpace($MappedVaultKey)) { return $LogicalUser }
    return $MappedVaultKey.Trim()
}

<#
.SYNOPSIS
Returns the storage root recorded by a lab already on this machine, or '' when there is none or the machine's labs disagree about it. Warns on disagreement.
.DESCRIPTION
Lets a second lab on a storage machine skip -Root instead of re-deriving a path the first lab already fixed -- where a typo would silently create a second, unshared set of folders beside the shared ones. Unreadable settings files are skipped: one corrupt file must not block a machine whose other labs answer the question.
#>
function Get-YurunaLabStorageRoot {
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$RepoRoot = (Join-Path $PSScriptRoot '../../..'))
    # Creating a lab needs no YAML at all -- only reading one back does. Without
    # powershell-yaml the discovery is simply unavailable and -Root stays
    # required, which the caller reports; it is not a per-file read failure.
    if (-not (Get-Command ConvertFrom-Yaml -ErrorAction SilentlyContinue)) { return '' }
    $poolPaths = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in (Get-YurunaConfigDocumentList -Family lab -RepoRoot $RepoRoot)) {
        try {
            $doc = Get-YurunaConfigContent -ID $entry.Id -RepoRoot $RepoRoot -ThrowOnError
            if ($doc['schemaVersion'] -ne 3 -or $doc['lab'] -isnot [System.Collections.IDictionary]) { continue }
            $poolPaths.Add([string]$doc['lab']['poolPath'])
        } catch {
            Write-Verbose "Skipping unreadable lab settings $($entry.FileName): $($_.Exception.Message)"
        }
    }
    $roots = @(Select-YurunaLabStorageRoot -PoolPath $poolPaths.ToArray())
    if ($roots.Count -eq 1) { return $roots[0] }
    if ($roots.Count -gt 1) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_2848178790453038' -Arguments @{ join = "$($roots -join ', ')" })
    }
    return ''
}

<#
.SYNOPSIS
Reads a lab vault written by New-Lab.ps1 and returns its credential name to password map. Returns an empty map when the file is missing or unreadable.
.DESCRIPTION
The lab vault is the copyable half of the credential story: the same passwords have to reach every other machine in the lab, and a DPAPI-bound store would not decrypt after the copy. Reading it is how a caller adopts the values a lab already has instead of minting new ones the rest of the lab has never seen.
#>
function Get-YurunaLabVaultPassword {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][string]$Path, [string]$RepoRoot = (Join-Path $PSScriptRoot '../../..'))
    $out = [ordered]@{}
    if (-not (Test-Path -LiteralPath $Path)) { return $out }
    if (-not (Get-Command ConvertFrom-Yaml -ErrorAction SilentlyContinue)) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_b1bbc380b4eaed4e' -Arguments @{ path = "$Path" })
        return $out
    }
    try {
        $name = [IO.Path]::GetFileName($Path)
        if ($name -notmatch '^lab\.([A-Za-z0-9][A-Za-z0-9._-]{0,63})\.vault\.yml$') { return $out }
        $id = "lab-vault:$($Matches[1])"
        $doc = Get-YurunaConfigContent -ID $id -Path $Path -RepoRoot $RepoRoot -ThrowOnError
        if ($doc['schemaVersion'] -ne 3 -or $doc['users'] -isnot [System.Collections.IDictionary]) { return $out }
        foreach ($k in $doc['users'].Keys) {
            $entry = $doc['users'][$k]
            if ($entry -is [System.Collections.IDictionary]) { $out[[string]$k] = [string]$entry['password'] }
        }
    } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_d324b8010c447f24' -Arguments @{ path = "${Path}"; message = "$($_.Exception.Message)" })
    }
    return $out
}

<#
.SYNOPSIS
Returns the password this machine already holds for a logical user, or '' when it holds none. Strictly read-only -- it never generates, stores, or overwrites anything.
.DESCRIPTION
The share accounts are machine-wide: one `yuruna-pool` OS account serves every lab whose storage lives here. Minting a second password for it would put a value in a new lab vault that the OS account, the SMB server, and the lab's other machines have never seen, and every mount driven from that vault would fail against a share that never had it.

The lookup goes through the same users.yml vaultKey indirection Get-Password uses, so it reads the very slot the mount path later reads. Test-VaultEntry is checked FIRST because Get-Password on a vaultKey-less user with no entry would auto-generate one as a side effect -- silently creating the credential this function is only supposed to report on.

Returns '' when the authentication extension is not loaded, so a caller that runs before (or without) it degrades to generating rather than failing.
#>
function Get-YurunaMachineCredential {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$LogicalUser)
    if (-not (Get-Command Test-VaultEntry -ErrorAction SilentlyContinue) -or
        -not (Get-Command Get-Password -ErrorAction SilentlyContinue)) {
        Write-Verbose "Authentication extension not loaded; no stored credential can be read for '$LogicalUser'."
        return ''
    }
    $mapped = ''
    if (Get-Command Get-EffectiveUser -ErrorAction SilentlyContinue) {
        try {
            $mapped = [string](Get-EffectiveUser -LogicalUser $LogicalUser).vaultKey
        } catch {
            Write-Verbose "Get-EffectiveUser('$LogicalUser') failed: $($_.Exception.Message)"
        }
    }
    $key = Resolve-YurunaLabVaultKey -LogicalUser $LogicalUser -MappedVaultKey $mapped
    try {
        if (-not (Test-VaultEntry -VaultKey $key)) { return '' }
        return [string](Get-Password -Username $LogicalUser)
    } catch {
        Write-Verbose "Reading the stored credential for '$LogicalUser' failed: $($_.Exception.Message)"
        return ''
    }
}

Export-ModuleMember -Function `
    Select-YurunaLabStorageRoot, Resolve-YurunaLabVaultKey, Resolve-YurunaLabFolder, `
    Get-YurunaLabStorageRoot, Get-YurunaLabVaultPassword, Get-YurunaMachineCredential, Get-YurunaSyzygyHostTag
