<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4292b140-f5e0-474e-8de4-bb7e802db56d
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS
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

# SSH-based guest driver, a parallel path to the GUI keystroke flow. See
# ../../../docs/host-io.md#backends-today for the keystrokeMechanism config
# knob and how guest host keys are pinned per VM. -- Test.Ssh.psm1

# -Global is load-bearing: without it, -Force evicts Test.VMUtility from
# the runner's session mid-cycle (Invoke-GuestOSSequence triggers this re-import)
# and the next New-YurunaVM.Resource step crashes on missing Wait-VMRunning.
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Test.VMUtility.psm1') -Force -DisableNameChecking -Global

# The parent of the module directory is framework/runner/. Keep the SSH keys in
# data/ssh/ with the other runtime files that Git ignores.
$script:SshKeyDir  = Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))) 'data/ssh'
$script:SshKeyPath = Join-Path $script:SshKeyDir "yuruna_ed25519"
$script:SshPubPath = "$script:SshKeyPath.pub"
# One known_hosts file per guest name, holding the host key that guest presented
# at first contact (see Get-YurunaSshHostKeyOption).
$script:HostKeyPinDir = Join-Path $script:SshKeyDir 'known_hosts.d'
# How long a transport-loss reconnect waits for the guest's sshd to give up on
# the dead session and SIGHUP what it was running. Sized off the ClientAlive
# bound the guest seed installs (15s x 4), with margin for the guest to act on
# it, so the re-run starts against a guest that is no longer running the
# previous copy.
$script:TransportReapSeconds = 75
# Set to $script:SshKeyPath after the first successful Initialize-YurunaSshKey.
# Get-YurunaSshPrivateKeyPath short-circuits the full re-init (ssh-keygen
# probe + icacls) when the cached path still resolves to an on-disk file.
$script:CachedSshKey = $null

# --- REGION: https://yuruna.link/42d69dfa-0016
# Per-cycle overrides for Get-GuestSshUser. Global scope survives the defensive
# -Force re-imports that would otherwise wipe the cascade mid-cycle.
if (-not (Get-Variable -Name 'YurunaGuestSshUserOverrides' -Scope Global -ErrorAction SilentlyContinue)) {
    # Process memory: built even under an entry point's -WhatIf.
    Set-Variable -Name 'YurunaGuestSshUserOverrides' -Scope Global -Value @{} -WhatIf:$false -Confirm:$false
}
$script:GuestSshUserOverrides = Get-Variable -Name 'YurunaGuestSshUserOverrides' -Scope Global -ValueOnly

# --- REGION: https://yuruna.link/4220a755-003d
# See https://yuruna.link/4213a0b3-016e
if (-not (Get-Variable -Name 'YurunaProvenGuestAddress' -Scope Global -ErrorAction SilentlyContinue)) {
    Set-Variable -Name 'YurunaProvenGuestAddress' -Scope Global -Value @{} -WhatIf:$false -Confirm:$false
}
$script:ProvenGuestAddress = Get-Variable -Name 'YurunaProvenGuestAddress' -Scope Global -ValueOnly

# Pin file path -> its last write time when a login authenticated against it.
# Global for the same reason as the overrides above: a -Force re-import must
# not turn a pin a login already confirmed back into an unconfirmed one.
if (-not (Get-Variable -Name 'YurunaConfirmedHostKeyPin' -Scope Global -ErrorAction SilentlyContinue)) {
    Set-Variable -Name 'YurunaConfirmedHostKeyPin' -Scope Global -Value @{} -WhatIf:$false -Confirm:$false
}
$script:ConfirmedHostKeyPin = Get-Variable -Name 'YurunaConfirmedHostKeyPin' -Scope Global -ValueOnly
# How many unconfirmed pins one readiness scope may forget. A guest whose key
# keeps changing is not a guest finishing its install, and must still fail.
$script:UnconfirmedPinResetLimit = 3

function Set-ProvenGuestAddress {
<#
.SYNOPSIS
Record that ssh authenticated to this guest at this address.
.PARAMETER VMName
Guest the address belongs to.
.PARAMETER Address
The address the successful handshake used.
#>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [Parameter(Mandatory)][string]$Address
    )
    if (-not (Test-IPAddress $Address)) { return }
    if (-not $PSCmdlet.ShouldProcess($VMName, (Format-YurunaOperatorMessage -Key 'runner.operator_f9b3416b76c9c449' -Arguments @{ address = "$Address" }))) { return }
    $script:ProvenGuestAddress[$VMName] = @{ Address = $Address; AtUtc = (Get-Date).ToUniversalTime() }
}

function Get-ProvenGuestAddress {
<#
.SYNOPSIS
The last address ssh authenticated to for this guest, if it is recent enough.
.DESCRIPTION
Age-bounded on purpose. A memo with no expiry would keep offering an address
from a guest generation ago -- the VM names here are reused every cycle -- and
the whole value of the entry is that it was true recently.
.PARAMETER VMName
Guest to look up.
.PARAMETER MaxAgeSeconds
How old an entry may be and still be offered.
.OUTPUTS
System.String, or empty when nothing recent enough is remembered.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [int]$MaxAgeSeconds = 1800
    )
    $entry = $script:ProvenGuestAddress[$VMName]
    if (-not $entry) { return '' }
    if (((Get-Date).ToUniversalTime() - $entry.AtUtc).TotalSeconds -gt $MaxAgeSeconds) { return '' }
    return [string]$entry.Address
}

function Clear-ProvenGuestAddress {
<#
.SYNOPSIS
Forget the proven address for a guest, or for every guest.
.DESCRIPTION
Called where the guest's identity-to-address binding is known to have been
broken rather than merely suspected -- a snapshot restore, which boots the guest
again and sends it back for a fresh lease. Suspicion is handled by the age bound
and by the connect failing; this is for the cases that are certain.
.PARAMETER VMName
Guest to forget. Omit to forget all.
#>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param([string]$VMName = '')
    if (-not $PSCmdlet.ShouldProcess(($VMName ? $VMName : (Format-YurunaOperatorMessage -Key 'runner.operator_1caefd7b465819d0')), (Format-YurunaOperatorMessage -Key 'runner.operator_1340687148474f48'))) { return }
    if ($VMName) { $script:ProvenGuestAddress.Remove($VMName) | Out-Null }
    else { $script:ProvenGuestAddress.Clear() }
}

function Set-YurunaSshPrivateKeyAcl {
<#
.SYNOPSIS
Restricts a Windows private key to the current account, sets its owner, and
verifies the result.
.DESCRIPTION
Builds the DACL from security identifiers, never localized account display
names. Any read, write, or verification failure is terminating: continuing
with an ACL we did not prove would leave OpenSSH credentials exposed or make
authentication fail later with a misleading transport error.
#>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Path)

    if (-not $IsWindows) { return }

    try {
        $currentSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        if ($null -eq $currentSid) { throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_6b875a73f815e66a') }

        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        # Protect without preserving inherited rules, then remove every
        # remaining explicit rule. This is a private key, so an allowlist is
        # safer and more auditable than trying to name every group to remove.
        $acl.SetAccessRuleProtection($true, $false)
        foreach ($rule in @($acl.Access)) {
            $acl.RemoveAccessRuleSpecific($rule)
        }
        # OpenSSH checks ownership as well as access rules. A copied or
        # restored key can retain another account as owner even after its DACL
        # is rebuilt, so make both decisions from the same stable SID.
        # Rewriting an already-correct owner needlessly requests WRITE_OWNER.
        $existingOwner = $acl.GetOwner([System.Security.Principal.SecurityIdentifier])
        $repairOwner = $null -eq $existingOwner -or $existingOwner.Value -ne $currentSid.Value
        if ($repairOwner) {
            $acl.SetOwner($currentSid)
        }
        $allow = [System.Security.AccessControl.FileSystemAccessRule]::new(
            $currentSid,
            [System.Security.AccessControl.FileSystemRights]::FullControl,
            [System.Security.AccessControl.AccessControlType]::Allow)
        $acl.AddAccessRule($allow)

        if (-not $PSCmdlet.ShouldProcess($Path, (Format-YurunaOperatorMessage -Key 'runner.operator_5d665dd5ea6989aa'))) { return }
        if ($repairOwner) {
            # Preserve the provider's privilege handling for ownership restoration.
            Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
        } else {
            # FileSystemProvider.SetSecurityDescriptor's privilege fallback compares
            # audit protection with DACL protection, so a protected key can still
            # require SeSecurityPrivilege. Persist only modified sections, never SACL:
            # https://github.com/PowerShell/PowerShell/blob/master/src/System.Management.Automation/namespaces/FileSystemSecurity.cs
            $keyFile = [System.IO.FileInfo]::new((Convert-Path -LiteralPath $Path -ErrorAction Stop))
            [System.IO.FileSystemAclExtensions]::SetAccessControl($keyFile, $acl)
        }

        $written = Get-Acl -LiteralPath $Path -ErrorAction Stop
        if (-not $written.AreAccessRulesProtected) {
            throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_486dd5400df4805b')
        }
        $writtenOwner = $written.GetOwner([System.Security.Principal.SecurityIdentifier])
        if ($null -eq $writtenOwner -or $writtenOwner.Value -ne $currentSid.Value) {
            $ownerValue = if ($null -eq $writtenOwner) { '<none>' } else { $writtenOwner.Value }
            throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_249290e3cb220e63' -Arguments @{ ownerValue = "$ownerValue"; value = "$($currentSid.Value)" })
        }
        $rules = @($written.Access)
        if ($rules.Count -eq 0) { throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_23c851299b3a4f8f') }
        foreach ($rule in $rules) {
            $sid = if ($rule.IdentityReference -is [System.Security.Principal.SecurityIdentifier]) {
                $rule.IdentityReference
            } else {
                $rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier])
            }
            if ($rule.IsInherited -or $sid.Value -ne $currentSid.Value -or
                $rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) {
                throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_4a5aa2a294fb3299' -Arguments @{ value = "$($sid.Value)" })
            }
            $fullControl = [System.Security.AccessControl.FileSystemRights]::FullControl
            if (($rule.FileSystemRights -band $fullControl) -ne $fullControl) {
                throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_956bc257626cca2e' -Arguments @{ value = "$($sid.Value)" })
            }
        }
    } catch {
        throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_4fc4598b71d43c23' -Arguments @{ path = "$Path"; message = "$($_.Exception.Message)" })
    }
}

function Initialize-YurunaSshKey {
<#
.SYNOPSIS
Ensures the per-host yuruna SSH key pair exists and returns the private key path.
.DESCRIPTION
Creates data/ssh/yuruna_ed25519 (and .pub) on first call via ssh-keygen,
tightens permissions so ssh will accept it, and is a no-op on subsequent calls.
Throws if ssh-keygen is not on PATH or key creation fails.
.OUTPUTS
System.String. Absolute path to the private key file.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if (-not (Test-Path $script:SshKeyDir)) {
        New-Item -ItemType Directory -Path $script:SshKeyDir -Force | Out-Null
    }

    $sshKeygen = (Get-Command ssh-keygen -ErrorAction SilentlyContinue)?.Source
    if (-not $sshKeygen) {
        throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_92362a2623a29d74')
    }

    # Reject keys carrying the legacy-quoting regression: -N '""' passed
    # to ssh-keygen on Windows PowerShell encrypts the key with the
    # literal 2-char passphrase "", which fails silently under
    # BatchMode=yes after "Server accepts key". If the existing key won't
    # load with an empty passphrase, regenerate.
    if (Test-Path $script:SshKeyPath -PathType Leaf) {
        $probe = & $sshKeygen -y -P '' -f $script:SshKeyPath 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_ab42c01570126a5f')
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_baf8514ce2f996c8' -Arguments @{ string = "$($probe | Out-String)" })
            Remove-Item -Force $script:SshKeyPath -ErrorAction SilentlyContinue
            Remove-Item -Force "$script:SshKeyPath.pub" -ErrorAction SilentlyContinue
        }
    }

    if (-not (Test-Path $script:SshKeyPath -PathType Leaf)) {
        # -N "" = empty passphrase (PowerShell 7 passes "" as a real empty arg).
        & $sshKeygen -t ed25519 -f $script:SshKeyPath -N "" -C "yuruna-test-harness@$env:COMPUTERNAME" -q 2>&1 | Out-Null
        if (-not (Test-Path $script:SshKeyPath -PathType Leaf)) {
            throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_d0e5e81b3dcaf9c7' -Arguments @{ sshKeyPath = "$script:SshKeyPath" })
        }
        # Probe the just-created key: catches the legacy quoting regression at creation.
        $probe = & $sshKeygen -y -P '' -f $script:SshKeyPath 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_636858bd74711c9e' -Arguments @{ string = "$($probe | Out-String)" })
        }
    }

    # Enforce strict private-key permissions on EVERY call: Windows OpenSSH
    # rejects keys readable by other principals, and a prior loose ACL would
    # silently break authentication.
    if ($IsWindows) {
        Set-YurunaSshPrivateKeyAcl -Path $script:SshKeyPath -Confirm:$false
    } else {
        $chmodText = & chmod 600 $script:SshKeyPath 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_0f52ca7e110a77a5' -Arguments @{ sshKeyPath = "$script:SshKeyPath"; lastExitCode = "$LASTEXITCODE"; join = "$($chmodText -join ' ')" })
        }
    }
    return $script:SshKeyPath
}

function Get-YurunaSshPublicKey {
<#
.SYNOPSIS
Returns the yuruna test-harness SSH public key as a single-line string.
.DESCRIPTION
Used by per-host New-GuestVM.ps1 scripts to substitute SSH_AUTHORIZED_KEY_PLACEHOLDER
in cloud-init user-data. Generates the key pair on first call.
.PARAMETER ReadOnly
Validate and return an existing matching key pair without changing files or
permissions. Return no key when both files are absent and creation can be planned.
Refuse incomplete or unusable existing material rather than repairing it.
.OUTPUTS
System.String. The public key with any trailing newline trimmed, or no value
when ReadOnly finds no existing pair.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param([switch]$ReadOnly)
    if ($ReadOnly) {
        $sshKeygen = (Get-Command ssh-keygen -ErrorAction SilentlyContinue)?.Source
        if (-not $sshKeygen) {
            throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_92362a2623a29d74')
        }
        # An absent key can be generated later, but an existing file anywhere
        # in its directory path is a blocked destination rather than a plan.
        $directory = $script:SshKeyDir
        while (-not (Test-Path -LiteralPath $directory)) {
            $parent = Split-Path -Parent $directory
            if (-not $parent -or $parent -eq $directory) { break }
            $directory = $parent
        }
        $reason = ''
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
            $reason = 'invalid-key-directory'
        }
        $privateExists = $false
        $publicExists = $false
        if (-not $reason) {
            try {
                $privateExists = Test-Path -LiteralPath $script:SshKeyPath -ErrorAction Stop
                $publicExists = Test-Path -LiteralPath $script:SshPubPath -ErrorAction Stop
            } catch { $reason = 'invalid-key-file' }
        }
        if (-not $reason -and ($privateExists -ne $publicExists)) {
            $reason = 'incomplete-key-pair'
        } elseif (-not $reason -and $privateExists -and
            (-not (Test-Path -LiteralPath $script:SshKeyPath -PathType Leaf) -or
                -not (Test-Path -LiteralPath $script:SshPubPath -PathType Leaf))) {
            $reason = 'invalid-key-file'
        }
        if (-not $reason -and $privateExists) {
            # Probe with an explicit empty passphrase so encrypted keys cannot
            # prompt. Reading must never call the initializer's repair or ACL path.
            $PSNativeCommandUseErrorActionPreference = $false
            $derived = @(& $sshKeygen -y -P '' -f $script:SshKeyPath 2>$null)
            if ($LASTEXITCODE -ne 0 -or $derived.Count -ne 1) {
                $reason = 'private-key-unusable'
            } else {
                $public = ''
                try { $public = (Get-Content -LiteralPath $script:SshPubPath -Raw -ErrorAction Stop).Trim() }
                catch { $reason = 'public-key-invalid-or-mismatched' }
                $declaredParts = @($public -split '\s+', 3)
                $derivedParts = @(([string]$derived[0]).Trim() -split '\s+', 3)
                if ($public.Contains("`n") -or $public.Contains("`r") -or
                    $declaredParts.Count -lt 2 -or $derivedParts.Count -lt 2 -or
                    $declaredParts[0] -cne $derivedParts[0] -or $declaredParts[1] -cne $derivedParts[1]) {
                    $reason = 'public-key-invalid-or-mismatched'
                }
            }
        }
        if ($reason) {
            throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_ssh_key_read_only_invalid' -Arguments @{
                path = $script:SshKeyPath; reason = $reason
            })
        }
        if ($privateExists) { return $public }
        return $null
    }
    Initialize-YurunaSshKey | Out-Null
    return (Get-Content -Raw $script:SshPubPath).Trim()
}

function Get-YurunaSshPrivateKeyPath {
<#
.SYNOPSIS
Returns the absolute path to the yuruna test-harness SSH private key.
.DESCRIPTION
Generates the key pair on first call. Returned path is suitable for `ssh -i`.
Subsequent calls in the same process skip the Initialize-YurunaSshKey re-probe
(ssh-keygen + icacls) when the cached path still resolves to an on-disk file;
the cache is invalidated automatically if the file is deleted.
.OUTPUTS
System.String. Absolute path to the private key file.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    if ($script:CachedSshKey -and (Test-Path -LiteralPath $script:CachedSshKey -PathType Leaf)) {
        return $script:CachedSshKey
    }
    Initialize-YurunaSshKey | Out-Null
    $script:CachedSshKey = $script:SshKeyPath
    return $script:SshKeyPath
}

function Get-GuestHostKeyPinPath {
<#
.SYNOPSIS
Returns the known_hosts file that pins one guest's SSH host key, or '' when the
target carries no guest identity.
.DESCRIPTION
The pin is keyed by guest name. An address literal is not an identity -- NAT
and DHCP hand the same address to a different machine later -- so an address
target gets '' and keeps unpinned checking. A name that is not a plain file
name is hashed into one.
.PARAMETER VMName
Guest name or address, as the SSH helpers receive it.
.OUTPUTS
System.String.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$VMName)
    if ([string]::IsNullOrWhiteSpace($VMName) -or (Test-IPAddress $VMName)) { return '' }
    $leaf = if ($VMName -match '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$') { $VMName } else {
        'sha256-' + [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($VMName)), 0, 16).ToLowerInvariant()
    }
    return (Join-Path $script:HostKeyPinDir $leaf)
}

function Reset-GuestHostKeyPin {
<#
.SYNOPSIS
Forgets the host key pinned for a guest, so the next connection learns the key
of the guest now behind that name.
.DESCRIPTION
Called where a guest of that name is (re)built: a new guest generates new SSH
host keys, and the key pinned for the previous one would refuse it. Also the
operator's remedy for a guest rebuilt outside the runner.
.PARAMETER VMName
Guest name.
#>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param([Parameter(Mandatory)][string]$VMName)
    $pin = Get-GuestHostKeyPinPath -VMName $VMName
    if (-not $pin -or -not (Test-Path -LiteralPath $pin)) { return }
    if (-not $PSCmdlet.ShouldProcess($pin, 'Remove pinned SSH host key')) { return }
    Remove-Item -LiteralPath $pin -Force -ErrorAction SilentlyContinue
}

function Get-GuestHostKeyPinWriteTime {
    # Private: the pin file's last write time (UTC), or $null when there is none.
    [OutputType([Nullable[datetime]])]
    param([AllowEmptyString()][string]$Pin)
    if (-not $Pin -or -not (Test-Path -LiteralPath $Pin -PathType Leaf)) { return $null }
    return [IO.File]::GetLastWriteTimeUtc($Pin)
}

function Confirm-GuestHostKeyPin {
    # Private: records that a login authenticated against the guest's pin as it
    # is now, so a later key change is never mistaken for an unconfirmed pin.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Writes one in-memory record; nothing outside the process changes.')]
    param([string]$VMName)
    $pin = Get-GuestHostKeyPinPath -VMName $VMName
    $written = Get-GuestHostKeyPinWriteTime -Pin $pin
    if ($null -ne $written) { $script:ConfirmedHostKeyPin[$pin] = $written }
}

function Test-GuestHostKeyPinUnconfirmed {
    # Private: $true when the guest's pin was written at or after SinceUtc and
    # no login has authenticated against it since it was written.
    [OutputType([bool])]
    param([string]$VMName, [datetime]$SinceUtc)
    $pin = Get-GuestHostKeyPinPath -VMName $VMName
    $written = Get-GuestHostKeyPinWriteTime -Pin $pin
    if ($null -eq $written -or $written -lt $SinceUtc) { return $false }
    return -not ($script:ConfirmedHostKeyPin.ContainsKey($pin) -and $script:ConfirmedHostKeyPin[$pin] -eq $written)
}

function Move-GuestHostKeyPin {
<#
.SYNOPSIS
Moves the host key pinned for a guest to the name the guest was renamed to.
.DESCRIPTION
saveDiskSnapshot renames the working VM to the snapshot id, so the guest pinned
under its build name answers under the id from then on, while the pin already
under the id belongs to whichever guest held that name before -- one built in
an earlier cycle -- and would refuse it. The key moves instead of being
forgotten, so the renamed guest stays pinned through the restore that follows.
The host field is replaced, not edited, because ssh may have stored it hashed
(HashKnownHosts). When the old name holds no pin, the new name's pin is
forgotten and the next connection learns the key.
.PARAMETER VMName
Guest name before the rename.
.PARAMETER NewVMName
Guest name after the rename.
#>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param([Parameter(Mandatory)][string]$VMName, [Parameter(Mandatory)][string]$NewVMName)
    $from = Get-GuestHostKeyPinPath -VMName $VMName
    $to = Get-GuestHostKeyPinPath -VMName $NewVMName
    if (-not $to -or $from -eq $to) { return }
    if (-not $PSCmdlet.ShouldProcess($to, 'Move pinned SSH host key')) { return }
    $alias = "yuruna-guest-$(Split-Path -Leaf $to)"
    $lines = @()
    if ($from -and (Test-Path -LiteralPath $from -PathType Leaf)) {
        $lines = @(foreach ($line in [IO.File]::ReadAllLines($from)) {
                $fields = @(-split $line)
                if ($fields.Count -eq 0 -or $fields[0].StartsWith('#')) { continue }
                # An @cert-authority or @revoked marker comes before the host field.
                $marker = @()
                if ($fields[0].StartsWith('@')) { $marker = @($fields[0]); $fields = @($fields | Select-Object -Skip 1) }
                if ($fields.Count -lt 3) { continue }
                (@($marker) + @($alias) + @($fields | Select-Object -Skip 1)) -join ' '
            })
    }
    if ($lines.Count -eq 0) {
        Remove-Item -LiteralPath $to -Force -ErrorAction SilentlyContinue
        return
    }
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
    $temp = "$to.$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($temp, (($lines -join "`n") + "`n"))
    [IO.File]::Move($temp, $to, $true)
    if ($from) { Remove-Item -LiteralPath $from -Force -ErrorAction SilentlyContinue }
}

function Get-YurunaSshHostKeyOption {
<#
.SYNOPSIS
Returns the host-key ssh -o options every yuruna ssh call site must pass.
.DESCRIPTION
For a named guest the host key is pinned: the first connection records the key
the guest presents (StrictHostKeyChecking=accept-new) in that guest's own
known_hosts file, under an alias of the guest name rather than its address, and
every later connection must present the same key. A different responder at the
guest's address -- a stale lease handed to another machine, another host's
guest on a bridged LAN -- is refused with "Host key verification failed"
instead of running the command. yuruna recreates guests and reuses their
names, so the pin is forgotten wherever a guest is built
(Reset-GuestHostKeyPin).

An address target has no identity to pin, and neither does a call without a
guest name: they keep the unpinned options (no checking, no recording), as a
NAT address is reused by different guests over time.

Returned as a flat -o/value sequence so it drops straight into a
ProcessStartInfo.ArgumentList or a native-ssh argument array; divergent per-call
options (ConnectTimeout / ServerAlive / LogLevel) stay caller-appended.
.PARAMETER VMName
Guest name (or address) the connection is for.
.OUTPUTS
System.String[].
#>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([string]$VMName = '')
    $pin = Get-GuestHostKeyPinPath -VMName $VMName
    if (-not $pin) {
        return [string[]]@(
            '-o', 'StrictHostKeyChecking=no',
            '-o', 'UserKnownHostsFile=/dev/null',
            '-o', 'GlobalKnownHostsFile=/dev/null'
        )
    }
    [void][System.IO.Directory]::CreateDirectory((Split-Path -Parent $pin))
    return [string[]]@(
        '-o', 'StrictHostKeyChecking=accept-new',
        '-o', "UserKnownHostsFile=`"$pin`"",
        '-o', 'GlobalKnownHostsFile=/dev/null',
        '-o', "HostKeyAlias=yuruna-guest-$(Split-Path -Leaf $pin)",
        '-o', 'CheckHostIP=no'
    )
}

function Get-GuestAddressFromUtmctl {
<#
.SYNOPSIS
The routable address `utmctl ip-address` reports for a guest, or $null.
.DESCRIPTION
utmctl is an Apple Events client with no timeout of its own, and this
lookup sits inside Wait-GuestIP's poll: an unanswered call would hold that
poll past its own budget instead of falling through to the lease file. The
call is bounded -- through the macOS driver's Invoke-UtmctlProbe when the
driver is loaded, through Invoke-BoundedNativeCommand otherwise -- and an
answer that did not finish, or a non-zero exit, is no answer.
.PARAMETER VMName
The guest to ask about.
.PARAMETER TimeoutSeconds
The wall-clock cap for the call.
.OUTPUTS
System.String, or $null.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [ValidateRange(1, 600)][int]$TimeoutSeconds = 20
    )
    $utmctl = @(Get-Command -Name utmctl -CommandType Application -ErrorAction SilentlyContinue) | Select-Object -First 1
    if (-not $utmctl) { return $null }
    $arguments = @('ip-address', $VMName)
    $result = if (Get-Command -Name Invoke-UtmctlProbe -ErrorAction SilentlyContinue) {
        Invoke-UtmctlProbe -Arguments $arguments -TimeoutSeconds $TimeoutSeconds -UtmctlPath $utmctl.Source -Quiet
    } else {
        Invoke-BoundedNativeCommand -FilePath $utmctl.Source -ArgumentList $arguments -TimeoutSeconds $TimeoutSeconds
    }
    if (-not (Test-BoundedNativeResultComplete -Result $result) -or $result.ExitCode -ne 0) {
        Write-Debug "utmctl ip-address for ${VMName} gave no answer (exit $($result.ExitCode), timed out $($result.TimedOut))."
        return $null
    }
    $ipPick = Select-YurunaRoutableAddress -Address @("$($result.StdOut)`n$($result.StdErr)" -split "`r?`n")
    if ($ipPick) { return [string]$ipPick }
    return $null
}

function Get-GuestAddress {
<#
.SYNOPSIS
Resolves a yuruna VM name to an address that ssh can actually reach.
.DESCRIPTION
VM names are not registered in the host's DNS resolver on Hyper-V Default
Switch, UTM on macOS, or libvirt/KVM, so `ssh user@vm-name` fails with "could
not resolve hostname". This helper returns an IPv4 when discoverable, or the
VMName as a sentinel meaning "nothing answered".

That sentinel is truthy and shaped like a hostname, so it is indistinguishable
from a real answer unless the caller tests for it. Every caller must, and the
test needs both halves -- `-eq $VMName` AND `-not (Test-IPAddress ...)` --
because a caller is allowed to pass an address as the VMName, and for that
caller the name comparison alone reports a good address as unresolved.
Wait-GuestIP wraps this function with exactly that test on a bounded poll and
is the intended entry point for anyone who can afford to wait.

The authoritative IP-discovery logic lives in the host driver's
`Get-VMIP` (framework/host/<host>/modules/Yuruna.Host.psm1). This function
delegates there when available; otherwise it falls back to the
inline host-conditional probe so standalone Test.Ssh consumers
still work without a fully-initialized Yuruna.Host session.
.PARAMETER AddressEvidence
Optional table for the results of the host checks.
.OUTPUTS
System.String. An IPv4 address if one was discovered, otherwise the VMName.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$VMName, [hashtable]$AddressEvidence)

    # Prefer the host driver's Get-VMIP -- it has the most up-to-date
    # discovery (External-vSwitch ARP probes, dhcpd_leases fallback, etc.).
    $driverAddress = Get-Command Get-VMIP -ErrorAction SilentlyContinue
    if ($driverAddress) {
        try {
            $options = @{}
            if ($AddressEvidence -and $driverAddress.Parameters -and $driverAddress.Parameters.ContainsKey('AddressEvidence')) {
                $options.AddressEvidence = $AddressEvidence
            }
            $ip = Get-VMIP -VMName $VMName @options
            if ($ip) { return [string]$ip }
        } catch {
            if ($AddressEvidence) { $AddressEvidence.driverErrors++ }
            Write-Debug "Get-VMIP failed for ${VMName}: $_"
        }
    }

    # See https://yuruna.link/4213a0b3-016f
    # Only without the driver: its Get-VMIP read these addresses under its cap,
    # and an uncapped second read would hold the caller when the service is
    # what failed to answer.
    if ($IsWindows -and -not $driverAddress -and (Get-Command Get-VMNetworkAdapter -ErrorAction SilentlyContinue)) {
        try {
            $addrs = (Get-VMNetworkAdapter -VMName $VMName -ErrorAction Stop).IPAddresses
            # Accept v4 or v6 from KVP -- ssh handles either. The shared selector
            # owns which one wins and which are provably not the guest, so this
            # site does not carry its own copy of that rule.
            $ipPick = Select-YurunaRoutableAddress -Address @($addrs)
            if ($ipPick) { return [string]$ipPick }
        } catch {
            Write-Debug "Get-VMNetworkAdapter failed for ${VMName}: $_"
        }
    }
    if ($IsMacOS) {
        try {
            $agentAddress = Get-GuestAddressFromUtmctl -VMName $VMName
            if ($agentAddress) { return [string]$agentAddress }
        } catch {
            Write-Debug "utmctl ip-address failed for ${VMName}: $_"
        }
    }
    if ($IsMacOS) {
        $leaseFile = '/var/db/dhcpd_leases'
        if (Test-Path $leaseFile) {
            try {
                $content = Get-Content $leaseFile -Raw -ErrorAction Stop
                # The DHCP server keys each block on the name the GUEST sent.
                # A sequence that pins variables.hostname makes that differ
                # from the VM name, and blocks still filed under the VM name
                # then belong to predecessors -- they match and return a dead
                # address rather than missing. Try the seeded hostname first,
                # then the VM name; the shared selector applies the
                # live-subnet and lease-expiry rules to both.
                $pinnedHostname = Get-UtmGuestSeedHostname -VMName $VMName
                $leaseNames = @($pinnedHostname)
                if ($pinnedHostname -ne $VMName) { $leaseNames += $VMName }
                $bestIP = Select-DhcpLeaseIPAddress -LeaseText $content -Name $leaseNames
                if ($bestIP) { return $bestIP }
            } catch {
                Write-Debug "dhcpd_leases lookup failed for ${VMName}: $_"
            }
        }
    }

    return $VMName
}

function Get-GuestSshUser {
<#
.SYNOPSIS
Maps a yuruna guest key to its default SSH login user.
.DESCRIPTION
Returns the test user name for each guest. The names identify the guests in the
system logs. The suffix for an Ubuntu guest gives the major version.

  guest.amazon.linux.2023 -> yauser1 (in addition to ec2-user)
  guest.ubuntu.server.24 -> yuuser24 (autoinstall replaces ubuntu)
  guest.ubuntu.server.26 -> yuuser26 (autoinstall replaces ubuntu)
  guest.windows.11 -> ywuser1 (autounattend.xml creates this user)

Use a different administrator name for each service VM. The vault keeps one
password for each name. If two VMs use the same name, a new password for one VM
replaces the password for the other VM.

  guest.caching-proxy-service -> caching-proxy-service-admin
  guest.pool-control-service -> pool-control-service-admin
  guest.stash-service -> stash-admin
  guest.download-agent-service -> download-agent-service-admin

Each name must agree with the `username:` variable in the applicable
framework/runner/sequences/**/*.<guest>.yml file.
.PARAMETER GuestKey
The guest identifier used throughout the harness (e.g. guest.ubuntu.server.24).
.OUTPUTS
System.String. Username to log in as over SSH.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$GuestKey)
    # Per-cycle cascade override wins over the per-guest default.
    # Set by Set-GuestSshUserOverride at cycle-plan resolution time.
    if ($GuestKey -and $script:GuestSshUserOverrides.ContainsKey($GuestKey)) {
        return [string]$script:GuestSshUserOverrides[$GuestKey]
    }
    switch ($GuestKey) {
        "guest.ubuntu.server.24"  { return "yuuser24" }
        "guest.ubuntu.server.26"  { return "yuuser26" }
        "guest.amazon.linux.2023"   { return "yauser1" }
        "guest.windows.11"     { return "ywuser1" }
        "guest.caching-proxy-service"  { return "caching-proxy-service-admin" }
        "guest.pool-control-service"   { return "pool-control-service-admin" }
        "guest.stash-service"  { return "stash-admin" }
        "guest.download-agent-service" { return "download-agent-service-admin" }
        default { return "root" }
    }
}

function Set-GuestSshUserOverride {
<#
.SYNOPSIS
    Registers a per-cycle SSH-user override for one guest. Get-GuestSshUser
    returns the override (if set) before falling through to the per-guest
    hard-coded default.
.DESCRIPTION
    Called from the runner immediately after the cycle plan is resolved,
    once per guest present in the plan. The Username argument is the
    cascade-walked `variables.username:` value the planner already
    computed (effectiveUsername on each plan entry), so this function
    just files it where every downstream SSH lookup can see it.

    An empty Username drops the override for that GuestKey -- useful for
    a test harness that registers conditionally.
.PARAMETER GuestKey
    The guest identifier whose lookup should be overridden
    (e.g. guest.ubuntu.server.24).
.PARAMETER Username
    The cascaded login user. Empty value removes the override.
#>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions',
        '', Justification = 'In-memory hashtable mutation in a runtime-only registration helper; operator has no -WhatIf intent here. Same justification as Test.Prelude\Initialize-YurunaEntryPointModuleSet.')]
    param(
        [Parameter(Mandatory)][string]$GuestKey,
        [string]$Username
    )
    if ([string]::IsNullOrEmpty($Username)) {
        $script:GuestSshUserOverrides.Remove($GuestKey)
        return
    }
    if ($script:GuestSshUserOverrides.ContainsKey($GuestKey) -and
        $script:GuestSshUserOverrides[$GuestKey] -eq $Username) {
        return
    }
    $script:GuestSshUserOverrides[$GuestKey] = $Username
    Write-Verbose "Get-GuestSshUser override: ${GuestKey} -> ${Username}"
}

function Clear-GuestSshUserOverride {
<#
.SYNOPSIS
    Drops every registered SSH-user override. Used at the top of a new
    cycle so a fresh plan resolution starts from a known empty state.
.DESCRIPTION
    The Inner runner is spawned fresh per cycle, so the script-scoped
    map is already empty in practice. Debug-TestSequence (and any future
    long-lived runner) reuses the same process across multiple plans,
    so an explicit reset prevents a prior run's override from leaking
    into the next one.
#>
    [CmdletBinding()]
    param()
    if ($script:GuestSshUserOverrides.Count -gt 0) {
        Write-Verbose "Clearing $($script:GuestSshUserOverrides.Count) Get-GuestSshUser override(s)."
        $script:GuestSshUserOverrides.Clear()
    }
}

function Get-SshReadinessFailureCause {
<#
.SYNOPSIS
Classifies why Wait-SshReady exhausted its budget into one discriminator the
operator (and any remediator) can route on, instead of a single generic
network_timeout.
.DESCRIPTION
Pure: derives the cause from the final probe error text and whether a real
guest IP was ever discovered. "Reached-sshd" evidence in the error (Permission
denied / Connection refused / host-key) ranks ABOVE the IP-discovery signal:
on a host where the bare VM name resolves, ssh reaches sshd without
Get-GuestAddress ever returning a discovered IP, so there the auth/refused
reason is the true cause -- not "ip_not_discovered".
.PARAMETER IPDiscovered
$true if Get-GuestAddress returned a real, validated IPv4 during the wait.
.PARAMETER LastError
The final probe's combined stdout+stderr (or the probe-timeout note).
.OUTPUTS
System.String -- one of: auth_denied, password_expired, connection_refused,
host_key_changed, probe_timeout, ip_not_discovered, ip_never_answered,
name_unresolved, network_unreachable, handshake_failed.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [bool]$IPDiscovered,
        [string]$LastError,
        # $true once anything at the discovered address answered: a handshake, a
        # refusal, an auth denial, a host-key complaint. Any of them proves the
        # address belongs to something that is listening. Discovery producing an
        # address proves only that a record of one exists.
        [bool]$IPAnswered
    )
    $e = if ($LastError) { $LastError } else { '' }
    # 1. Evidence we reached sshd -- the true cause regardless of IP discovery.
    # An expired account outranks the generic auth refusal it usually arrives
    # beside: both texts can land in one probe, and only this one names a fault
    # that no key, no route and no amount of waiting can clear. It is also the
    # only cause here whose repair is a password rotation rather than anything
    # on the network path.
    if ($e -match 'password has expired|Password change required|account has expired') { return 'password_expired' }
    if ($e -match 'Permission denied|publickey|Too many authentication')     { return 'auth_denied' }
    if ($e -match 'Connection refused')                                      { return 'connection_refused' }
    if ($e -match 'Host key verification failed|REMOTE HOST IDENTIFICATION') { return 'host_key_changed' }
    # TCP connected, but the SSH banner did not arrive before the client's
    # deadline. The name may have resolved without host-side IP discovery.
    if ($e -match 'timed out during banner exchange')                       { return 'probe_timeout' }
    # A killed probe supplies no target verdict. With no discovered IP or
    # explicit SSH exchange evidence, retain the discovery-lateness cause
    # rather than attributing the wait to an established connection.
    if ($IPDiscovered -and $e -match 'probe timed out')                      { return 'probe_timeout' }
    # 2. Never reached sshd. No discovered IP => the host-side discovery layer
    #    (KVP integration services / DHCP lease / utmctl ip-address) never
    #    answered -- the recoverable lateness class, distinct from an sshd or
    #    auth fault.
    if (-not $IPDiscovered)                                                  { return 'ip_not_discovered' }
    # 3. A real IP, but the network path to it never came up.
    if ($e -match 'Could not resolve|Name or service not known|nodename nor servname') { return 'name_unresolved' }
    # See https://yuruna.link/4213a0b3-0170
    if (-not $IPAnswered -and $e -match 'No route to host|Network is unreachable|Connection timed out|Operation timed out|timed out') {
        return 'ip_never_answered'
    }
    if ($e -match 'No route to host|Connection timed out|Operation timed out|timed out') { return 'network_unreachable' }
    return 'handshake_failed'
}

function Test-SshEndpointAnswered {
<#
.SYNOPSIS
$true when an ssh probe's output proves something at the target address spoke
the SSH protocol back, whatever it then said.
.DESCRIPTION
The question is only "did a server answer", never "did the login succeed". A
refusal, an expired account, a rejected host key, a failed algorithm
negotiation and a post-banner disconnect are all answers: every one of them
requires an sshd on the other end to have read the client's bytes and replied.
Only the transport failing -- no listener, no route, no name, no reply at all
-- leaves the far end unproven.

The predicate lists the answers rather than the silences. Inverting it, so that
anything which is not a known transport failure counts as an answer, would turn
every unrecognized string -- including faults that never left this machine,
such as an unreadable private key or a probe killed at its own cap -- into
evidence that a remote host replied. That direction of error is the expensive
one: the caller uses a negative here to warn that a discovered address may
belong to no live machine, and a false positive silently retires exactly that
warning, while a missed answer only costs a coarser diagnosis.

Local client faults are dropped line by line before the match, because some of
them borrow a remote refusal's words: `Load key "...": Permission denied` is a
file ACL on this machine, and it can print in the same probe as a genuine
`Permission denied (publickey)` from sshd. Judging whole lines keeps one of
those from answering for the other.
.PARAMETER ProbeOutput
Combined stdout+stderr of one ssh probe that ran to exit. A probe killed at its
cap produced no verdict and must not be judged here.
.OUTPUTS
System.Boolean
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][AllowEmptyString()][string]$ProbeOutput
    )
    if ([string]::IsNullOrWhiteSpace($ProbeOutput)) { return $false }
    # Faults the local ssh client raises before (or regardless of) any exchange
    # with the target. They prove nothing about the far end.
    $localFaultPattern = @(
        'Load key '
        'UNPROTECTED PRIVATE KEY'
        'Bad permissions'
        'Bad configuration option'
        'no such identity'
        'Could not create directory'
        'Process\.Start'
    )
    # Matched case-insensitively against the OpenSSH client's own wording.
    $answeredPattern = @(
        # Authentication reached the server and was refused there.
        'Permission denied'
        'publickey'
        'Too many authentication'
        'Authentication failed'
        'Received disconnect'
        # The account itself is the objection. sshd raises these only after
        # reading the account's state, which it cannot do without answering.
        'password has expired'
        'Password change required'
        'account has expired'
        # Host identity: the target presented a key for us to object to.
        'Host key verification failed'
        'REMOTE HOST IDENTIFICATION'
        'Offending .*key'
        # Version and algorithm negotiation: both sides exchanged banners.
        'Unable to negotiate'
        'no matching '
        'remote protocol version'
        'Banner exchange'
        'kex_exchange_identification'
        # A listener that took the connection and then declined or hung up.
        'Connection refused'
        'Connection closed by'
        'Connection reset by'
        'Remote host closed connection'
    )
    foreach ($line in ($ProbeOutput -split "`r?`n")) {
        $isLocalFault = $false
        foreach ($pattern in $localFaultPattern) {
            if ($line -match $pattern) { $isLocalFault = $true; break }
        }
        if ($isLocalFault) { continue }
        foreach ($pattern in $answeredPattern) {
            if ($line -match $pattern) { return $true }
        }
    }
    return $false
}

function Select-SshReadinessEvidence {
<#
.SYNOPSIS
Picks which probe output the cause is read from: the last probe's, or the last
one that carried a verdict about the far end.
.DESCRIPTION
A wait's final probe is routinely its least informative. Each probe is capped
at the smaller of the per-probe cap and whatever budget remains, so the last
attempt is usually the one killed rather than answered, and a killed probe
carries a note this module minted -- not anything the target said. Reading that
note discards every earlier probe where sshd did answer, which is how a guest
that plainly reported an expired account gets filed as a transport timeout.

Precedence, and why in this direction:
1. A final probe that carried a verdict always wins, whether or not it is an
   "answer". `No route to host` on the last attempt is a fresh fact about the
   path and it outranks anything older: a guest can report an expired account
   and then vanish, and the vanishing is what has to be acted on.
2. Only a final probe carrying NO verdict yields to the retained answer. A
   killed probe, and one that never started, say nothing whatever about the
   target -- so an older answer is not merely the better evidence, it is the
   only evidence in hand.
There is deliberately no recency window on the retained answer. A window would
reopen the same hole for precisely the slowest waits, where the gap between the
last answer and the deadline is longest and an unexplained timeout helps least.
.PARAMETER FinalError
The last probe's combined stdout+stderr, or the note left behind when that
probe was killed or never started.
.PARAMETER AnsweredError
Output of the most recent completed probe Test-SshEndpointAnswered judged an
answer; empty when nothing ever answered.
.OUTPUTS
System.Collections.Hashtable -- `text` (what to classify) and `source`
('final_probe' or 'answered_probe').
#>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [AllowNull()][AllowEmptyString()][string]$FinalError,
        [AllowNull()][AllowEmptyString()][string]$AnsweredError
    )
    # The notes a probe leaves when it produced nothing to read: killed at its
    # cap or at the overall deadline, or never launched at all. Recognized by
    # text rather than tracked with a flag so the whole rule stays in one pure
    # place; both strings are minted by Wait-SshReady and never by ssh.
    $noVerdict = [string]::IsNullOrWhiteSpace($FinalError) -or
                 ($FinalError -match '^\s*probe timed out') -or
                 ($FinalError -match "^\s*Process\.Start\('ssh'\) threw")
    if ($noVerdict -and -not [string]::IsNullOrWhiteSpace($AnsweredError)) {
        return @{ text = [string]$AnsweredError; source = 'answered_probe' }
    }
    return @{ text = [string]$FinalError; source = 'final_probe' }
}

# --- REGION: Get-LastSshReadiness
# Wait-SshReady answers a boolean; its caller usually needs the reason as
# well (no address found, an address that never answered, sshd refusing), so
# the last verdict is kept here for a diagnostic to record beside its capture.
$script:LastSshReadiness = $null
function Get-LastSshReadiness {
    <#
    .SYNOPSIS
        The cause, target, and attempt count recorded by the most recent Wait-SshReady, or $null before any ran.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    if ($null -eq $script:LastSshReadiness) { return $null }
    $copy = $script:LastSshReadiness.Clone()
    $copy.addressDiscovery = $copy.addressDiscovery.Clone()
    return $copy
}

function Wait-SshReady {
<#
.SYNOPSIS
Polls a guest until it accepts an SSH connection with the yuruna harness key.
.DESCRIPTION
Handshakes all the way to an authenticated shell (not just TCP/22) by running a
trivial `echo` and matching its output. Returns $false if the deadline elapses.

When a host driver is loaded (Get-VMState resolvable) the wait also samples the
VM's run state: a definitive 'stopped' fails fast with cause 'vm_not_running'
instead of burning the whole budget to conclude 'ip_not_discovered' -- a VM
that is not running cannot answer ssh, and the stopped state (hypervisor died,
forced stop, never started) is the finding the operator needs, not a discovery
timeout. 'absent' and 'unknown' do NOT short-circuit: 'absent' is what the
local driver reports for a plain hostname/IP target or a VM living on another
pool host, and 'unknown' is an unevaluable probe -- both proceed normally.
.PARAMETER VMName
Hostname or IP the VM is reachable by from this host.
.PARAMETER GuestKey
Guest identifier (e.g. guest.amazon.linux.2023); determines the SSH login user.
.PARAMETER TimeoutSeconds
Maximum total seconds to keep retrying. Default 300.
.PARAMETER PollSeconds
Seconds between connection attempts. Default 5. The first 3 attempts use a
1-second backoff regardless of this value, so a sshd that comes up in its
typical 1-2 s window is caught without waiting the full poll interval.
.PARAMETER AdvisoryOnly
Marks a failed diagnostic wait as advisory evidence. After a CPU restart,
the closing handshake can still prove a login if the first probe timed out.
.PARAMETER Phase
Optional diagnostic phase carried on a failure event.
.PARAMETER StepInvocationID
Optional caller step identity carried on a failure event.
.PARAMETER SequenceInvocationID
Optional caller sequence identity carried on a failure event.
.PARAMETER OnExpiredLogin
What a probe answered with an expired password does to the wait. 'Wait', the
default, keeps polling until the budget is spent, as for any other answer.
'Return' ends the wait at once and returns $false with cause password_expired
in Get-LastSshReadiness, and reports nothing: the caller is about to repair
the account, so the expiry is not yet a failure. 'Fail' ends the wait at once
and reports the failure as a timeout would, with the event and the
diagnostics. Waiting longer never clears an expired password.
.PARAMETER HostKeyPinScope
@{ SinceUtc = <datetime>; Resets = <int> }: the span within which a host key
pin no login has confirmed may be forgotten, and how many this span already
forgot. A caller that waits in several calls passes one table to all of them;
omitted, the span is this call. A fresh guest's live installer runs its own
sshd and answers before the installed system does, and accept-new pins the key
at the handshake, before authentication, so the first key pinned can be the
installer's. A pin written in the span that no login ever authenticated
against is therefore forgotten when the guest presents another key, and the
wait goes on, at most three times per span. A pin from before the span, or one
a login has authenticated against, keeps failing as host_key_changed.
.OUTPUTS
System.Boolean. $true if SSH became ready, $false on timeout.
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [string]$VMName,
        [string]$GuestKey,
        [int]$TimeoutSeconds = 300,
        [int]$PollSeconds = 5,
        [switch]$AdvisoryOnly,
        [string]$Phase,
        [string]$StepInvocationID,
        [string]$SequenceInvocationID,
        [ValidateSet('Wait', 'Return', 'Fail')][string]$OnExpiredLogin = 'Wait',
        [hashtable]$HostKeyPinScope
    )
    if ($null -eq $HostKeyPinScope) { $HostKeyPinScope = @{ SinceUtc = [DateTime]::UtcNow; Resets = 0 } }
    $user = Get-GuestSshUser -GuestKey $GuestKey
    $key  = Get-YurunaSshPrivateKeyPath
    $waitClock = [Diagnostics.Stopwatch]::StartNew()
    $lookupClock = [Diagnostics.Stopwatch]::new()
    $addressDiscovery = @{ attempts = 0; elapsedMs = 0 }
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $lastError  = ''
    $attempts   = 0
    $lastTarget = ''
    # Did host-side discovery ever hand us a real IP? Separates the recoverable
    # "KVP/DHCP/utmctl never reported an address" wait from a genuine sshd/auth
    # fault when the gate fails (drives Get-SshReadinessFailureCause below).
    $ipEverDiscovered = $false
    # Set the first time anything replies at the discovered address. Discovery
    # producing an address and something owning that address are different
    # facts, and only this one narrows a dead dial to the network rather than
    # to where the address came from.
    $ipEverAnswered = $false
    # That answering probe's own words. Kept because the LAST probe's are
    # routinely worthless: probes are capped at whatever budget remains, so the
    # final one is usually killed rather than answered, and a killed probe
    # reports only that it was killed.
    $lastAnsweredError = ''
    # --- REGION: https://yuruna.link/42d69dfa-0019
    # Per-probe wall-clock cap; ssh has no timeout of its own past TCP setup.
    $probeCapSeconds = 15
    # Adaptive backoff: first 3 attempts at 1 s catch the typical sshd-
    # becomes-ready window (1-2 s on a healthy guest) without sleeping
    # through it. After that the configured $PollSeconds takes over for
    # the longer wait on a slow guest.
    $earlyPollSeconds = 1
    $earlyAttemptThreshold = 3
    # Host-driver run-state gate (see .DESCRIPTION). Sampled on entry and then
    # every $vmStatePollSeconds so a VM that dies mid-wait is caught too; the
    # cadence keeps the driver query (utmctl / virsh / Get-VM) off the hot
    # 1-second early-poll path.
    $vmStateCmd         = Get-Command Get-VMState -ErrorAction SilentlyContinue
    $vmState            = ''
    $vmStatePollSeconds = 30
    $vmStateCheckAt     = Get-Date
    while ((Get-Date) -lt $deadline) {
        if ($vmStateCmd -and (Get-Date) -ge $vmStateCheckAt) {
            $vmStateCheckAt = (Get-Date).AddSeconds($vmStatePollSeconds)
            try { $vmState = [string](& $vmStateCmd -VMName $VMName) } catch { $vmState = '' }
            if ($vmState -eq 'stopped') { break }
        }
        $attempts++
        $thisPollSeconds = if ($attempts -le $earlyAttemptThreshold) { $earlyPollSeconds } else { $PollSeconds }
        # Re-resolve each iteration: on Hyper-V the IP may not be reported
        # until integration services come up a few seconds into boot.
        $lookupClock.Start()
        $target = Get-GuestAddress -VMName $VMName -AddressEvidence $addressDiscovery
        $lookupClock.Stop()
        $addressDiscovery.attempts++
        $addressDiscovery.elapsedMs = $lookupClock.ElapsedMilliseconds
        if ($target -ne $lastTarget) {
            Write-Debug "  sshWaitReady target: $user@$target (from VMName '$VMName')"
            $lastTarget = $target
        }
        # A real discovered IP (not the Get-GuestAddress VMName fallback).
        if (-not $ipEverDiscovered -and $target -and $target -ne $VMName -and (Test-IPAddress $target)) {
            $ipEverDiscovered = $true
        }
        $probeArguments = @('-i', $key, '-o', 'BatchMode=yes') + @(Get-YurunaSshHostKeyOption -VMName $VMName) +
            @('-o', 'ConnectTimeout=5', '-o', 'ServerAliveInterval=3', '-o', 'ServerAliveCountMax=2',
                '-o', 'LogLevel=ERROR', "$user@$target", 'echo yuruna-ssh-ready')
        $probeMs = [int][Math]::Max([double]0, [Math]::Min([double]($probeCapSeconds * 1000), ($deadline - (Get-Date)).TotalMilliseconds))
        $probeDeadline = New-YurunaDeadline -TotalMs $probeMs
        $probe = Invoke-BoundedNativeCommand -FilePath 'ssh' -ArgumentList $probeArguments -TimeoutSeconds $probeCapSeconds -Deadline $probeDeadline
        $completed = Test-BoundedNativeResultComplete -Result $probe
        $stdoutText = [string]$probe.StdOut
        $stderrText = [string]$probe.StdErr
        $exit = [int]$probe.ExitCode
        if (-not $probe.Started -and -not $probe.DeadlineExhausted) {
            $lastError = "Process.Start('ssh') threw: $($probe.StartError)"
        } elseif (-not $completed) {
            $probeSeconds = [Math]::Round($probeMs / 1000.0, 1)
            $lastError = "probe timed out after ${probeSeconds}s (bounded process or pipe drain; overall ${TimeoutSeconds}s deadline)"
        }
        if ($completed) {
            $resultText = ($stdoutText + $stderrText)
            if ($exit -eq 0 -and $resultText -match "yuruna-ssh-ready") {
                Write-Debug "SSH ready after $attempts attempt(s): $user@$target"
                # Bank the address the handshake actually used. Every amisad
                # sequence follows sshWaitReady immediately with a step that has
                # to resolve the same guest again, and this is the one moment in
                # that pair where the answer is known rather than reported.
                Set-ProvenGuestAddress -VMName $VMName -Address $target
                Confirm-GuestHostKeyPin -VMName $VMName
                $script:LastSshReadiness = @{ vmName=$VMName; cause='ready'; target=[string]$target; attempts=$attempts
                    elapsedMs=$waitClock.ElapsedMilliseconds; addressDiscovery=$addressDiscovery
                    ipDiscovered=$ipEverDiscovered; ipAnswered=$true; lastError=''; evidenceSource='handshake'
                    vmState=[string]$vmState; timeoutSeconds=$TimeoutSeconds; atUtc=[DateTime]::UtcNow.ToString('o') }
                return $true
            }
            $lastError = $resultText.Trim()
            # Anything sshd says back -- a refusal, an expired account, a
            # host-key complaint, a failed negotiation, a hang-up after the
            # banner -- proves the address is owned by a live machine just as
            # firmly as a handshake does. Only a completed probe is judged: a
            # probe killed at its cap produced no verdict to read.
            if (Test-SshEndpointAnswered -ProbeOutput $lastError) {
                $ipEverAnswered = $true
                $lastAnsweredError = $lastError
            }
            $probeCause = Get-SshReadinessFailureCause -IPDiscovered $ipEverDiscovered -LastError $lastError -IPAnswered $ipEverAnswered
            # An expired password is reported only after the key authenticated,
            # so it confirms the pin as firmly as a shell does.
            if ($probeCause -eq 'password_expired') { Confirm-GuestHostKeyPin -VMName $VMName }
            if ($OnExpiredLogin -ne 'Wait' -and $probeCause -eq 'password_expired') {
                break
            }
            # See HostKeyPinScope: a pin no login confirmed is worth no more than
            # the key the guest presents now.
            if ($probeCause -eq 'host_key_changed' -and [int]$HostKeyPinScope.Resets -lt $script:UnconfirmedPinResetLimit -and
                (Test-GuestHostKeyPinUnconfirmed -VMName $VMName -SinceUtc ([datetime]$HostKeyPinScope.SinceUtc))) {
                $HostKeyPinScope.Resets = [int]$HostKeyPinScope.Resets + 1
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.ssh_host_key_pin_unconfirmed_reset' -Arguments @{
                        vmName = "$VMName"; address = "$target"; pin = "$(Get-GuestHostKeyPinPath -VMName $VMName)"
                        count = [int]$HostKeyPinScope.Resets; limit = [int]$script:UnconfirmedPinResetLimit })
                Reset-GuestHostKeyPin -VMName $VMName -Confirm:$false
            }
        }
        # Poll before the next attempt, but never sleep past the deadline:
        # TimeoutSeconds is a hard wall-clock bound, so clamp the sleep to the
        # time left (and skip it entirely once the budget is spent).
        $remainingSeconds = ($deadline - (Get-Date)).TotalSeconds
        if ($remainingSeconds -gt 0) {
            Start-Sleep -Seconds ([Math]::Min([double]$thisPollSeconds, $remainingSeconds))
        }
    }

    # See https://yuruna.link/4213a0b3-0171
    $evidence = @{ text = [string]$lastError; source = 'host_driver_vm_state' }
    if ($vmState -eq 'stopped') {
        $cause = 'vm_not_running'
        if (-not $lastError) { $lastError = "host driver reports VM state 'stopped'" }
    } else {
        $evidence = Select-SshReadinessEvidence -FinalError $lastError -AnsweredError $lastAnsweredError
        $cause = Get-SshReadinessFailureCause -IPDiscovered $ipEverDiscovered -LastError $evidence.text -IPAnswered $ipEverAnswered
    }
    $script:LastSshReadiness = @{ vmName=$VMName; cause=[string]$cause; target=[string]$lastTarget; attempts=$attempts
        elapsedMs=$waitClock.ElapsedMilliseconds; addressDiscovery=$addressDiscovery
        ipDiscovered=$ipEverDiscovered; ipAnswered=$ipEverAnswered; lastError=[string]$lastError; evidenceSource=[string]$evidence.source
        vmState=[string]$vmState; timeoutSeconds=$TimeoutSeconds; atUtc=[DateTime]::UtcNow.ToString('o') }
    if ($cause -eq 'password_expired' -and $OnExpiredLogin -eq 'Return') {
        Write-Verbose "SSH reached $user@$lastTarget after ${attempts} attempt(s); the account's password has expired, so the wait returns to its caller."
        return $false
    }
    Write-Verbose "SSH did not become ready within ${TimeoutSeconds}s (${attempts} attempts): $user@$lastTarget"
    Write-Verbose "  cause         : $cause (ipDiscovered=$ipEverDiscovered, ipAnswered=$ipEverAnswered)"
    Write-Verbose "  last ssh error: $lastError"
    if ($evidence.source -eq 'answered_probe') {
        Write-Verbose "  the last probe carried no verdict, so the cause was read from the most"
        Write-Verbose "  recent probe the target answered: $lastAnsweredError"
    }
    Write-Verbose "  private key   : $key"

    if ($cause -eq 'host_key_changed' -and (Get-GuestHostKeyPinPath -VMName $VMName)) {
        Write-Verbose "  $(Format-YurunaOperatorMessage -Key 'runner.ssh_host_key_pin_mismatch' -Arguments @{ vmName = "$VMName"; address = "$lastTarget"; pin = "$(Get-GuestHostKeyPinPath -VMName $VMName)" })"
    }
    if ($cause -eq 'vm_not_running') {
        # The VM is not running, so sshd/auth/discovery dumps would all
        # re-document the same absence. Point at the machine-level fact.
        Write-Verbose "  the host driver reports this VM 'stopped' -- sshd cannot answer while"
        Write-Verbose "  the VM is down. Start (or resume) the VM and look at WHY it stopped"
        Write-Verbose "  (hypervisor app crash, forced stop, never started) before debugging ssh."
    } elseif ($cause -eq 'ip_not_discovered') {
        # Never resolved a guest IP and never reached sshd: a host-side
        # discovery wait (KVP integration services / DHCP lease / utmctl
        # ip-address still empty), not an sshd or auth fault. The pubkey / ACL
        # / verbose-handshake dumps below diagnose sshd+auth, so against the
        # bare VM-name fallback they would only echo DNS failures -- skip them
        # and point at the real fix instead.
        Write-Verbose "  guest IP was never discovered within the budget -- the host-side"
        Write-Verbose "  discovery layer (KVP / DHCP lease / utmctl) did not report an"
        Write-Verbose "  address. This is a discovery wait, not an sshd/auth failure:"
        Write-Verbose "  extend the budget or repair discovery (e.g. active ARP probe on a"
        Write-Verbose "  Hyper-V external switch) before debugging sshd."
    } else {
        # We reached (or could resolve) a host: dump the sshd/auth diagnostics.
        # 1. Local public key + fingerprint
        try {
            $pubPath = "$key.pub"
            if (Test-Path $pubPath) {
                $pubLine = (Get-Content -Raw $pubPath).Trim()
                Write-Verbose "  local pubkey  : $pubLine"
                $fp = & ssh-keygen -lf $pubPath 2>&1
                Write-Verbose "  fingerprint   : $fp"
            }
        } catch { Write-Verbose "  pubkey dump failed: $_" }

        # 2. Private-key ACL (Windows OpenSSH strict-mode rejection diagnostic)
        if ($IsWindows) {
            try {
                $aclLines = (& icacls $key 2>&1) -split "`r?`n" | Where-Object { $_.Trim() }
                foreach ($l in $aclLines) { Write-Verbose "  acl: $l" }
            } catch { Write-Verbose "  icacls failed: $_" }
        }

        # 3. One verbose handshake so the actual reason is in the log. Bounded
        # by the same Process.Start + WaitForExit + Kill($true) harness as the
        # probe loop: `ssh -v` reintroduces a foreground ssh, so a guest that
        # accepts TCP then stalls in banner/kex would otherwise hang the runner
        # during the failure/diagnostics phase (saveDiagnostics is downstream --
        # the worst place to block).
        Write-Verbose "  --- verbose handshake follows ---"
        $verboseProbe = $null
        $verboseComplete = $false
        try {
            $verboseArguments = @('-v', '-i', $key, '-o', 'BatchMode=yes') + @(Get-YurunaSshHostKeyOption -VMName $VMName) +
                @('-o', 'ConnectTimeout=5', "$user@$lastTarget", 'echo yuruna-ssh-ready')
            $verboseProbe = Invoke-BoundedNativeCommand -FilePath 'ssh' -ArgumentList $verboseArguments -TimeoutSeconds $probeCapSeconds
            $verboseComplete = Test-BoundedNativeResultComplete -Result $verboseProbe
            if ($verboseComplete) {
                foreach ($line in (([string]$verboseProbe.StdOut + [string]$verboseProbe.StdErr) -split "`r?`n")) {
                    if ($line.Trim()) { Write-Verbose "    [ssh -v] $($line.TrimEnd())" }
                }
            } else {
                Write-Verbose "    [ssh -v] verbose handshake exceeded its bounded process/pipe budget (${probeCapSeconds}s)."
            }
        } catch { Write-Verbose "  verbose dump failed: $($_.Exception.Message)" }
        Write-Verbose "  --- end verbose handshake ---"
        # A slow first login can finish during the already bounded diagnostic.
        # OpenSSH echoes the command and authentication methods to stderr in
        # verbose mode. Only the guest's stdout proves its shell ran the echo.
        if ($AdvisoryOnly -and $Phase -eq 'after-cpu-restart' -and $cause -eq 'probe_timeout' -and
            $verboseProbe -and (Test-IPAddress $lastTarget)) {
            $attempts++
            $script:LastSshReadiness.attempts = $attempts
            $script:LastSshReadiness.elapsedMs = $waitClock.ElapsedMilliseconds
            $script:LastSshReadiness.closingHandshakeSeconds = $verboseProbe.ElapsedMs / 1000.0
            $script:LastSshReadiness.atUtc = [datetime]::UtcNow.ToString('o')
            if ($verboseComplete -and $verboseProbe.ExitCode -eq 0 -and $verboseProbe.StdOut -cmatch '(?m)^yuruna-ssh-ready\r?$') {
                Set-ProvenGuestAddress -VMName $VMName -Address $lastTarget
                Confirm-GuestHostKeyPin -VMName $VMName
                $script:LastSshReadiness.cause = 'ready'
                $script:LastSshReadiness.ipAnswered = $true
                $script:LastSshReadiness.lastError = ''
                $script:LastSshReadiness.evidenceSource = 'handshake'
                return $true
            }
            if ($verboseComplete) {
                $clientError = ([regex]::Replace([string]$verboseProbe.StdErr, '(?m)^debug\d+:.*$', '')).Trim()
                if (Test-SshEndpointAnswered -ProbeOutput $clientError) {
                    $cause = Get-SshReadinessFailureCause -IPDiscovered $ipEverDiscovered -LastError $clientError -IPAnswered $true
                    if ($cause -eq 'password_expired') { Confirm-GuestHostKeyPin -VMName $VMName }
                    $ipEverAnswered = $true
                    $lastAnsweredError = $lastError = $clientError
                    $script:LastSshReadiness.cause = $cause
                    $script:LastSshReadiness.ipAnswered = $true
                    $script:LastSshReadiness.lastError = $lastError
                }
            }
        }
    }

    # See https://yuruna.link/4213a0b3-0172
    $failureClass = if ($cause -eq 'password_expired') { 'credential_expired' } else { 'network_timeout' }
    $severity     = if ($cause -eq 'password_expired') { 'hard' } else { 'soft' }
    # The diagnostic worker runs in its own process without Test.Log, and this
    # path is exactly where it lands when the guest never got an address. An
    # unguarded call throws there and aborts the whole diagnostic ladder, so the
    # event is best-effort and the $false return stays the real signal.
    if (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue) {
        $eventRecord = @{
            timestamp        = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
            event            = 'ssh_handshake_failed'
            vmName           = [string]$VMName
            guestKey         = [string]$GuestKey
            advisoryOnly     = [bool]$AdvisoryOnly
            target           = [string]$lastTarget
            user             = [string]$user
            privateKey       = [string]$key
            attempts         = [int]$attempts
            elapsedMs        = $script:LastSshReadiness.elapsedMs
            addressDiscovery = $addressDiscovery.Clone()
            timeoutSeconds   = [int]$TimeoutSeconds
            pollSeconds      = [int]$PollSeconds
            probeCapSeconds  = [int]$probeCapSeconds
            lastError        = [string]$lastError
            cause            = [string]$cause
            ipDiscovered     = [bool]$ipEverDiscovered
            # Whether anything ever replied at that address. An address that was
            # discovered and never answered is the shape where the address's
            # provenance is worth reading before the network is.
            ipAnswered       = [bool]$ipEverAnswered
            # Which probe's words the cause was read from, and those words. The
            # last probe is routinely the one killed at the deadline, and a killed
            # probe says nothing about the target; when that happens the cause
            # comes from the most recent probe the target answered, and carrying
            # that text here keeps the record readable on its own.
            causeReadFrom    = [string]$evidence.source
            answeredError    = [string]$lastAnsweredError
            # Host-driver run state at the last sample ('' when no driver is
            # loaded): lets a reader separate "VM down" from every network-shaped
            # cause without reconstructing it from host diagnostics.
            vmState          = [string]$vmState
            failureClass     = [string]$failureClass
            severity         = [string]$severity
        }
        if ($Phase) { $eventRecord.phase = $Phase }
        if ($StepInvocationID) { $eventRecord.stepInvocationId = $StepInvocationID }
        if ($SequenceInvocationID) { $eventRecord.sequenceInvocationId = $SequenceInvocationID }
        Send-CycleEventSafely -EventRecord $eventRecord
    }
    return $false
}

function Start-GuestSshRotationClient {
    # Private: starts the ssh client Invoke-GuestSshPasswordRotation and
    # Set-GuestSshPassword write passwords to, with all three streams
    # redirected; $null when this host has no ssh client. Kept apart so a suite
    # can stand a scripted client in for ssh.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Starts an ssh child process that its caller ends on every way out.')]
    [CmdletBinding()]
    [OutputType([System.Diagnostics.Process])]
    param([Parameter(Mandatory)][string[]]$ArgumentList)
    $sshCommand = Get-Command -Name ssh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $sshCommand) { return $null }
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new($sshCommand.Source)
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    # No byte-order mark: the first bytes the guest reads are a password.
    $startInfo.StandardInputEncoding = [System.Text.UTF8Encoding]::new($false)
    $startInfo.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $startInfo.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    foreach ($argument in $ArgumentList) { $startInfo.ArgumentList.Add([string]$argument) }
    return [System.Diagnostics.Process]::Start($startInfo)
}

function Invoke-GuestSshPasswordRotation {
<#
.SYNOPSIS
Change a guest account's expired password over SSH by answering the password
prompts on a forced terminal.
.DESCRIPTION
A key login to an account whose password has expired gets no shell: sshd runs
the password change first and needs a terminal to ask on, so a noninteractive
command fails with "Password change required but no TTY available". This opens
the guest's ordinary SSH connection (the harness key, the pinned host key) with
-tt, reads what the guest prints, and answers each prompt in turn: the current
password, the new one, the new one again. Ubuntu releases word them differently
("Current password:", "(current) UNIX password:", "New password:", "Enter new
UNIX password:", "Retype new password:", "Retype password:"), so they are
matched by pattern, ignoring case.

The change succeeded when the guest says so (passwd's "password updated
successfully"), or when the remote command, which sshd runs only after the
change went through, prints its marker. A session that ends after the third
answer without either is judged by one noninteractive probe: any answer there
other than an expired password means the change landed. A refusal from PAM, a
prompt asked again, and a prompt out of order end the attempt without another
answer, because answering again would type a password into whatever the guest
asked next.

Neither password is written anywhere except the client's standard input: not to
output, a log line, an event or an exception. The guest's own text kept in
Detail has both removed. TimeoutSeconds bounds the whole call, the probe
included, and the ssh client is ended with its process tree on every way out.
.PARAMETER VMName
Hostname or IP the VM is reachable by from this host.
.PARAMETER GuestKey
Guest identifier; determines the SSH login user unless Username is given.
.PARAMETER Username
Login user to force, bypassing the Get-GuestSshUser lookup.
.PARAMETER CurrentPassword
The account's password now, answered at the current-password prompt.
.PARAMETER NewPassword
The password to set, answered at the new and retype prompts.
.PARAMETER TimeoutSeconds
Wall-clock bound of the whole rotation. 0 means the caller's budget is already
spent: nothing is attempted, and the call reports and records a timeout.
.OUTPUTS
System.Collections.Hashtable: Ok, Code, Detail, Answered (prompts answered,
0 to 3) and Target (user@address). Code is '' on success, else one of
ssh-missing, launch-failed, timeout, refused, unexpected-prompt,
session-ended, not-expired, still-expired, unconfirmed.
#>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', '',
        Justification = 'The vault keeps guest passwords as plain text by design, and these are typed into the guest''s password prompts.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingUsernameAndPasswordParams', '',
        Justification = 'A guest account name and its vault passwords; PSCredential has no place for the second password.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Runs as a sequence step the engine already gates; the step is the confirmation.')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [Parameter(Mandatory)][string]$GuestKey,
        [string]$Username = '',
        [Parameter(Mandatory)][string]$CurrentPassword,
        [Parameter(Mandatory)][string]$NewPassword,
        [ValidateRange(0, 3600)][int]$TimeoutSeconds = 120
    )
    $result = @{ Ok = $false; Code = ''; Detail = ''; Answered = 0; Target = '' }
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $deadline = New-YurunaDeadline -TotalMs ([long]$TimeoutSeconds * 1000)
    $secrets = @($CurrentPassword, $NewPassword | Where-Object { -not [string]::IsNullOrEmpty($_) } | Sort-Object -Property Length -Descending)
    $scrub = {
        param([string]$Text)
        $clean = [string]$Text
        foreach ($secret in $secrets) { $clean = $clean.Replace($secret, '***', [StringComparison]::Ordinal) }
        return $clean
    }
    $loginUser = if ($Username) { $Username } else { Get-GuestSshUser -GuestKey $GuestKey }
    $address = [string](Get-GuestAddress -VMName $VMName)
    $result.Target = "$loginUser@$address"

    # Recorded once on every way out, the way Wait-SshReady records a failed
    # wait, so the event stream shows each rotation and its outcome.
    $report = {
        $result.Detail = & $scrub $result.Detail
        if ($result.Detail.Length -gt 2000) { $result.Detail = $result.Detail.Substring($result.Detail.Length - 2000) }
        if (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue) {
            $eventRecord = @{
                timestamp  = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                event      = 'ssh_password_rotation'
                vmName     = [string]$VMName
                guestKey   = [string]$GuestKey
                user       = [string]$loginUser
                target     = [string]$result.Target
                ok         = [bool]$result.Ok
                code       = [string]$result.Code
                answered   = [int]$result.Answered
                durationMs = [int]$clock.ElapsedMilliseconds
                detail     = [string]$result.Detail
            }
            if (-not $result.Ok) {
                $eventRecord.failureClass = 'credential_expired'
                $eventRecord.severity = 'hard'
            }
            $null = Send-CycleEventSafely -EventRecord $eventRecord
        }
        return $result
    }

    if ($TimeoutSeconds -eq 0) {
        $result.Code = 'timeout'
        return (& $report)
    }
    $keyPath = Get-YurunaSshPrivateKeyPath
    $hostKeyOptions = @(Get-YurunaSshHostKeyOption -VMName $VMName)
    # The remote command runs only once the change went through, so its marker
    # is the guest's own word that the new password is in place.
    $marker = 'yuruna-ssh-rotated'
    # ControlMaster=no and ControlPath=none keep a connection-sharing setting of
    # the user's ssh configuration from answering with a session that never
    # asked for the change.
    $sshArguments = @('-tt', '-i', $keyPath, '-o', 'BatchMode=yes') + $hostKeyOptions + @(
        '-o', 'ConnectTimeout=10',
        '-o', 'ServerAliveInterval=15',
        '-o', 'ServerAliveCountMax=4',
        '-o', 'LogLevel=ERROR',
        '-o', 'ControlMaster=no',
        '-o', 'ControlPath=none',
        $result.Target, "echo $marker")

    $currentPrompt = '(?i)(?:\(current\)\s*(?:unix\s+)?|current\s+(?:unix\s+)?)password:'
    $retypePrompt = '(?i)(?:retype|re-enter|repeat)\s+(?:new\s+)?(?:unix\s+)?password:'
    $newPrompt = '(?i)(?<!retype\s)(?<!re-enter\s)(?<!repeat\s)new\s+(?:unix\s+)?password:'
    $refusal = '(?i)authentication token manipulation error|passwords do not match|bad password|password unchanged|' +
        'exhausted maximum number of retries|sorry, try again|you must choose a longer password|authentication failure|pam_chauthtok'
    $updated = '(?i)password updated successfully|authentication tokens updated successfully'
    # The answer each stage gives, and the prompt that asks for it.
    $stages = @(
        @{ Prompt = 'current'; Answer = $CurrentPassword }
        @{ Prompt = 'new'; Answer = $NewPassword }
        @{ Prompt = 'retype'; Answer = $NewPassword }
    )

    $proc = $null
    $pending = [System.Text.StringBuilder]::new()
    $transcript = ''
    $errTask = $null
    $outcome = ''
    try {
        try {
            $proc = Start-GuestSshRotationClient -ArgumentList $sshArguments
        } catch {
            $result.Code = 'launch-failed'
            $result.Detail = [string]$_.Exception.Message
            return (& $report)
        }
        if (-not $proc) {
            $result.Code = 'ssh-missing'
            return (& $report)
        }
        $errTask = $proc.StandardError.ReadToEndAsync()
        $buffer = [char[]]::new(4096)
        $readTask = $proc.StandardOutput.ReadAsync($buffer, 0, $buffer.Length)
        $stage = 0
        while (-not $outcome) {
            if ($null -ne $readTask -and $readTask.IsCompleted) {
                $count = 0
                try {
                    $count = [int]$readTask.Result
                } catch {
                    Write-Verbose "Invoke-GuestSshPasswordRotation: reading the ssh client's output failed: $($_.Exception.GetBaseException().Message)"
                }
                if ($count -le 0) {
                    $readTask = $null
                    continue
                }
                $chunk = [string]::new($buffer, 0, $count)
                $readTask = $proc.StandardOutput.ReadAsync($buffer, 0, $buffer.Length)
                [void]$pending.Append($chunk)
                if ($pending.Length -gt 65536) { [void]$pending.Remove(0, $pending.Length - 65536) }
                $transcript += $chunk
                if ($transcript.Length -gt 4000) { $transcript = $transcript.Substring($transcript.Length - 4000) }
                # Judged on the scrubbed text: a guest that echoes an answer must
                # not have that echo read as a prompt or as the marker.
                $text = & $scrub $pending.ToString()
                $prompt = if ($text -match $retypePrompt) { 'retype' } elseif ($text -match $currentPrompt) { 'current' } elseif ($text -match $newPrompt) { 'new' } else { '' }
                if ($stage -ge $stages.Count) {
                    if ($text -match $refusal) { $outcome = 'refused' }
                    elseif ($text.Contains($marker) -or $text -match $updated) { $outcome = 'ok' }
                    elseif ($prompt) { $outcome = 'refused' }
                    continue
                }
                if ($text -match $refusal) { $outcome = 'refused'; continue }
                if ($text.Contains($marker)) { $outcome = if ($stage -eq 0) { 'not-expired' } else { 'unconfirmed' }; continue }
                if (-not $prompt) { continue }
                if ($prompt -ne $stages[$stage].Prompt) { $outcome = 'unexpected-prompt'; continue }
                try {
                    $proc.StandardInput.Write([string]$stages[$stage].Answer)
                    $proc.StandardInput.Write("`n")
                    $proc.StandardInput.Flush()
                } catch {
                    Write-Verbose "Invoke-GuestSshPasswordRotation: the ssh client stopped reading its input: $($_.Exception.GetBaseException().GetType().Name)"
                    $outcome = 'session-ended'
                    continue
                }
                $stage++
                $result.Answered = $stage
                [void]$pending.Clear()
                continue
            }
            if ($null -eq $readTask) {
                $outcome = if ($stage -ge $stages.Count) { 'probe' } else { 'session-ended' }
                continue
            }
            $leftMs = Get-YurunaDeadlineRemainingMs -Deadline $deadline
            if ($leftMs -le 0) { $outcome = 'timeout'; continue }
            try {
                [void]$readTask.Wait([int][Math]::Min(200, $leftMs))
            } catch {
                Write-Verbose "Invoke-GuestSshPasswordRotation: waiting for the ssh client's output failed: $($_.Exception.GetBaseException().Message)"
            }
        }
    } finally {
        if ($proc) {
            try { $proc.StandardInput.Close() } catch { Write-Verbose "Invoke-GuestSshPasswordRotation: closing the ssh client's input failed: $($_.Exception.GetBaseException().GetType().Name)" }
            try {
                $graceMs = [int][Math]::Max(0, [Math]::Min(2000, (Get-YurunaDeadlineRemainingMs -Deadline $deadline)))
                if (-not $proc.WaitForExit($graceMs)) {
                    try { $proc.Kill($true) } catch { Write-Verbose "Invoke-GuestSshPasswordRotation: ending ssh process $($proc.Id) failed: $($_.Exception.Message)" }
                    [void]$proc.WaitForExit(2000)
                }
            } catch {
                Write-Verbose "Invoke-GuestSshPasswordRotation: waiting for the ssh client to exit failed: $($_.Exception.Message)"
            }
            $errText = ''
            try {
                if ($errTask -and $errTask.Wait(1000)) { $errText = [string]$errTask.Result }
            } catch {
                Write-Verbose "Invoke-GuestSshPasswordRotation: the ssh client's error stream is unreadable: $($_.Exception.GetBaseException().Message)"
            }
            $transcript = ((@($transcript, $errText) | Where-Object { $_ }) -join "`n") -replace "`r", ''
            try { $proc.Dispose() } catch { Write-Verbose "Invoke-GuestSshPasswordRotation: disposing the ssh client failed: $($_.Exception.Message)" }
        }
    }
    $result.Detail = $transcript.Trim()

    if ($outcome -eq 'probe') {
        # The session ended after the last answer without saying how the change
        # went. One noninteractive login settles it: an expired password is the
        # only answer that means the change did not land.
        $probeArguments = @('-i', $keyPath, '-o', 'BatchMode=yes') + $hostKeyOptions +
            @('-o', 'ConnectTimeout=5', '-o', 'ServerAliveInterval=3', '-o', 'ServerAliveCountMax=2',
                '-o', 'LogLevel=ERROR', $result.Target, 'echo yuruna-ssh-ready')
        $probeMs = [long][Math]::Min(15000, (Get-YurunaDeadlineRemainingMs -Deadline $deadline))
        $outcome = 'unconfirmed'
        if ($probeMs -gt 0) {
            $probe = Invoke-BoundedNativeCommand -FilePath 'ssh' -ArgumentList $probeArguments -TimeoutSeconds 15 -Deadline (New-YurunaDeadline -TotalMs $probeMs)
            if (Test-BoundedNativeResultComplete -Result $probe) {
                $probeText = ([string]$probe.StdOut + [string]$probe.StdErr).Trim()
                $probeCause = Get-SshReadinessFailureCause -IPDiscovered $true -LastError $probeText -IPAnswered $true
                $outcome = if ($probeCause -eq 'password_expired') { 'still-expired' } else { 'ok' }
                if ($probeText) { $result.Detail = ("$($result.Detail)`nprobe: $probeText").Trim() }
            }
        }
    }
    if ($outcome -eq 'ok') {
        $result.Ok = $true
        $result.Code = ''
    } else {
        $result.Code = $outcome
    }
    return (& $report)
}

function Set-GuestSshPassword {
<#
.SYNOPSIS
Set a guest account's password over SSH with sudo chpasswd, the password given
only on the remote command's standard input.
.DESCRIPTION
An sshWaitReady step that carries a new password promises that the account has
it when the step passes, and a later step stores it in the vault. A login that
is not expired (the step replayed on a guest provisioned already, or after its
own rotation) leaves nothing to rotate, so without this set the vault would
commit a password the guest never received.

The guest's ordinary SSH connection (the harness key, the pinned host key) runs
`sudo -n chpasswd` with no terminal, so nothing echoes the input, and the
`user:password` line is written to the ssh client's standard input. The
password is never on a command line, local or remote, and never in output, a
log line, an event or an exception: the guest's own text kept in Detail has it
removed. `-n` makes sudo refuse rather than ask when the account lacks
passwordless sudo. The set succeeded when chpasswd exits 0 (the marker the
remote command prints only then) and nothing the guest printed names a failure.
TimeoutSeconds bounds the whole call, and the ssh client is ended with its
process tree on every way out.
.PARAMETER VMName
Hostname or IP the VM is reachable by from this host.
.PARAMETER GuestKey
Guest identifier; determines the SSH login user unless Username is given.
.PARAMETER Username
Login user to force, bypassing the Get-GuestSshUser lookup. The password set
is this account's.
.PARAMETER NewPassword
The password to set.
.PARAMETER TimeoutSeconds
Wall-clock bound of the whole call. 0 means the caller's budget is already
spent: nothing is attempted, and the call reports and records a timeout.
.OUTPUTS
System.Collections.Hashtable: Ok, Code, Detail, ExitCode, Target
(user@address) and Dispatched ($true once the ssh client started, after which
the guest may have received the password). Code is '' on success, else one of
ssh-missing, launch-failed, invalid-password, timeout, ssh-failed,
sudo-refused, chpasswd-failed.
#>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', '',
        Justification = 'The vault keeps guest passwords as plain text by design, and this one is written to the guest''s chpasswd.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingUsernameAndPasswordParams', '',
        Justification = 'A guest account name and its vault password, written as one chpasswd line.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Runs as a sequence step the engine already gates; the step is the confirmation.')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [Parameter(Mandatory)][string]$GuestKey,
        [string]$Username = '',
        [Parameter(Mandatory)][string]$NewPassword,
        [ValidateRange(0, 3600)][int]$TimeoutSeconds = 60
    )
    $result = @{ Ok = $false; Code = ''; Detail = ''; ExitCode = -1; Target = ''; Dispatched = $false }
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $deadline = New-YurunaDeadline -TotalMs ([long]$TimeoutSeconds * 1000)
    $loginUser = if ($Username) { $Username } else { Get-GuestSshUser -GuestKey $GuestKey }
    $address = [string](Get-GuestAddress -VMName $VMName)
    $result.Target = "$loginUser@$address"

    # Recorded once on every way out, like the rotation, so the event stream
    # shows each set and its outcome.
    $report = {
        if (-not [string]::IsNullOrEmpty($NewPassword)) { $result.Detail = ([string]$result.Detail).Replace($NewPassword, '***', [StringComparison]::Ordinal) }
        if ($result.Detail.Length -gt 2000) { $result.Detail = $result.Detail.Substring($result.Detail.Length - 2000) }
        if (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue) {
            $eventRecord = @{
                timestamp  = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                event      = 'ssh_password_set'
                vmName     = [string]$VMName
                guestKey   = [string]$GuestKey
                user       = [string]$loginUser
                target     = [string]$result.Target
                ok         = [bool]$result.Ok
                code       = [string]$result.Code
                exitCode   = [int]$result.ExitCode
                durationMs = [int]$clock.ElapsedMilliseconds
                detail     = [string]$result.Detail
            }
            if (-not $result.Ok) {
                $eventRecord.failureClass = 'provisioning_failure'
                $eventRecord.severity = 'hard'
            }
            $null = Send-CycleEventSafely -EventRecord $eventRecord
        }
        return $result
    }

    # chpasswd reads one account per line, so a line break would set a
    # truncated password and hand the rest to it as another account.
    if ($NewPassword -match '[\r\n]') {
        $result.Code = 'invalid-password'
        return (& $report)
    }
    if ($TimeoutSeconds -eq 0) {
        $result.Code = 'timeout'
        return (& $report)
    }
    $keyPath = Get-YurunaSshPrivateKeyPath
    # The marker runs only when chpasswd exits 0. -T asks for no terminal, so
    # the guest never echoes the input back. ControlMaster=no and
    # ControlPath=none keep a shared connection from the user's ssh
    # configuration out of it.
    $marker = 'yuruna-ssh-password-set'
    $sshArguments = @('-T', '-i', $keyPath, '-o', 'BatchMode=yes') + @(Get-YurunaSshHostKeyOption -VMName $VMName) + @(
        '-o', 'ConnectTimeout=10',
        '-o', 'ServerAliveInterval=15',
        '-o', 'ServerAliveCountMax=4',
        '-o', 'LogLevel=ERROR',
        '-o', 'ControlMaster=no',
        '-o', 'ControlPath=none',
        $result.Target, "sudo -n chpasswd && echo $marker")

    $proc = $null
    $outText = ''
    $errText = ''
    $exited = $false
    try {
        try {
            $proc = Start-GuestSshRotationClient -ArgumentList $sshArguments
        } catch {
            $result.Code = 'launch-failed'
            $result.Detail = [string]$_.Exception.Message
            return (& $report)
        }
        if (-not $proc) {
            $result.Code = 'ssh-missing'
            return (& $report)
        }
        # From here the guest may receive the password, so a failure no
        # longer proves the account unchanged.
        $result.Dispatched = $true
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        try {
            $proc.StandardInput.Write("${loginUser}:$NewPassword")
            $proc.StandardInput.Write("`n")
            $proc.StandardInput.Flush()
            $proc.StandardInput.Close()
        } catch {
            # A client that ended before reading its input says why through its
            # exit status and error stream, which are judged below.
            Write-Verbose "Set-GuestSshPassword: the ssh client stopped reading its input: $($_.Exception.GetBaseException().GetType().Name)"
        }
        $exited = $proc.WaitForExit([int][Math]::Max(0, (Get-YurunaDeadlineRemainingMs -Deadline $deadline)))
        if ($exited) {
            # The exit can precede the end of both pipes by a moment.
            try {
                if ($outTask.Wait(2000)) { $outText = [string]$outTask.Result }
                if ($errTask.Wait(2000)) { $errText = [string]$errTask.Result }
            } catch {
                Write-Verbose "Set-GuestSshPassword: reading the ssh client's output failed: $($_.Exception.GetBaseException().Message)"
            }
            $result.ExitCode = [int]$proc.ExitCode
        }
    } finally {
        if ($proc) {
            if (-not $exited) {
                try { $proc.Kill($true) } catch { Write-Verbose "Set-GuestSshPassword: ending ssh process $($proc.Id) failed: $($_.Exception.Message)" }
                try { [void]$proc.WaitForExit(2000) } catch { Write-Verbose "Set-GuestSshPassword: waiting for the ssh client to exit failed: $($_.Exception.Message)" }
            }
            try { $proc.Dispose() } catch { Write-Verbose "Set-GuestSshPassword: disposing the ssh client failed: $($_.Exception.Message)" }
        }
    }
    $text = ((@($outText, $errText) | Where-Object { $_ }) -join "`n") -replace "`r", ''
    $result.Detail = $text.Trim()
    $failureText = ($text.Replace($marker, '', [StringComparison]::Ordinal))
    if (-not $exited) {
        $result.Code = 'timeout'
    } elseif ($result.ExitCode -eq 255) {
        # ssh's own status: the session failed before the remote command could
        # report one.
        $result.Code = 'ssh-failed'
    } elseif ($result.ExitCode -ne 0 -and $text -match '(?i)\bsudo:') {
        $result.Code = 'sudo-refused'
    } elseif ($result.ExitCode -eq 0 -and $text.Contains($marker) -and
        $failureText -notmatch '(?i)\bsudo:|chpasswd:|failure|failed|error|unable|cannot') {
        $result.Ok = $true
    } else {
        $result.Code = 'chpasswd-failed'
    }
    return (& $report)
}

function Test-SshTransportLoss {
<#
.SYNOPSIS
$true when an ssh failure is the transport dying rather than the remote command
exiting non-zero.
.DESCRIPTION
ssh reports its OWN faults as exit 255 and passes anything else through as the
remote command's status, so 255 is the necessary condition. It is not the
sufficient one: authentication refusal, a rejected host key and an unresolvable
name are all 255 too, and none of them is worth reconnecting for. The stderr
text is what separates them, so both halves are required here.

The distinction decides a classification, not just a retry. A dropped transport
says nothing about whether the remote command succeeded, failed, or is still
running -- the harness simply stopped watching. Reporting that as the guest
script's failure sends an operator to read a script that may have been perfectly
healthy.

Losing the transport mid-command is what a host or guest DHCP renewal onto a
different address looks like from here, which is why the patterns below cover
the whole family: the keepalive giving up, the peer resetting, and the route
disappearing under an established session.
.PARAMETER ExitCode
The process exit status of the ssh client.
.PARAMETER Output
Combined stdout+stderr of the ssh invocation.
.OUTPUTS
System.Boolean
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [int]$ExitCode,
        [AllowNull()][AllowEmptyString()][string]$Output
    )
    if ($ExitCode -ne 255) { return $false }
    if ([string]::IsNullOrWhiteSpace($Output)) {
        # 255 with nothing on stderr is the shape of a session torn down after
        # the banner: an auth or host-key refusal always says which it was.
        return $true
    }
    # Matched case-insensitively against the OpenSSH client's own wording.
    $transportPattern = @(
        'Timeout, server .* not responding'
        'Connection to .* closed by remote host'
        'Connection closed by remote host'
        'Connection reset by peer'
        'Connection timed out'
        'Broken pipe'
        'client_loop: send disconnect'
        'packet_write_wait'
        'kex_exchange_identification'
        'No route to host'
        'Network is unreachable'
        'Host is down'
        'Software caused connection abort'
    )
    foreach ($pattern in $transportPattern) {
        if ($Output -match $pattern) { return $true }
    }
    return $false
}

function Get-GuestRunToken {
<#
.SYNOPSIS
Derive the stable run identity for a detached step.
.DESCRIPTION
Deterministic, not random, and that is the whole point: the token is what makes
a reconnect an ATTACH. Two invocations of the same step against the same guest
must agree on it or the second one starts a second copy of the payload -- so it
is derived from the coordinates that identify the step (sequence file, step
number, VM) rather than generated per call.

The readable prefix is for the operator reading /tmp on a guest; the hash suffix
is what actually distinguishes two steps whose prefixes collide after the
character class is enforced.
.OUTPUTS
System.String, matching ^[A-Za-z0-9._-]+$.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$SequencePath,
        [Parameter(Mandatory)][int]$StepNumber,
        [AllowEmptyString()][string]$VMName = ''
    )
    $identity = "$SequencePath|$StepNumber|$VMName"
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hashHex = [System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($identity))).Replace('-', '').Substring(0, 12)
    } finally {
        $sha.Dispose()
    }
    $leaf = if ($SequencePath) { [System.IO.Path]::GetFileNameWithoutExtension($SequencePath) } else { 'seq' }
    $leaf = ($leaf -replace '[^A-Za-z0-9._-]', '-')
    if ($leaf.Length -gt 48) { $leaf = $leaf.Substring($leaf.Length - 48) }
    # A leading dot would make the run directory hidden on the guest, which is
    # the opposite of what an operator wants from a directory they are meant to
    # go and read when a step is stuck.
    $leaf = $leaf.TrimStart('.', '-')
    if (-not $leaf) { $leaf = 'seq' }
    return "$leaf.s$StepNumber.$hashHex"
}

function Get-GuestRunWrapperCommand {
<#
.SYNOPSIS
Wrap a guest command so it runs under the detached start-or-attach supervisor
(framework/automation/yuruna-run.sh) instead of directly in the ssh session.
.DESCRIPTION
The supervisor is staged INLINE, base64 in the command line, rather than being
fetched or expected in the image. The guests this runs against are restored from
disk snapshots several times a cycle, so anything that must already be on disk is
only as current as the oldest snapshot; a supervisor carried in the command is
always the one that matches this harness.

The payload command is base64'd WHOLE, leading `VAR=value` assignments included.
Those prefixes carry the fetch-and-execute integrity envelope, so re-quoting them
would either break the digest check or silently change what it covers -- and
encoding the whole line makes every quoting hazard in the original command
disappear at the same time.
.PARAMETER Token
Run identity. Stable across reconnects for the same step; that is what makes a
reconnect an attach rather than a second run.
.PARAMETER FromLine
Number of complete output lines the caller already holds. The supervisor replays
from the next one.
.PARAMETER BudgetSeconds
Guest-side backstop after which the supervisor kills the payload's process group.
The host's own timeout governs the step; this only stops an abandoned run living
on a guest forever.
.PARAMETER Command
The original command line, verbatim.
.OUTPUTS
System.String. A single shell command line to hand to ssh.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Token,
        [int]$FromLine = 0,
        [int]$BudgetSeconds = 3600,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Command
    )
    if ($Token -notmatch '^[A-Za-z0-9._-]+$') {
        throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_7f5f244997a1c718' -Arguments @{ token = "$Token" })
    }
    if (-not $script:RunSupervisorPath) {
        # framework/runner/modules -> test -> repo root -> framework/automation/
        $script:RunSupervisorPath = Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))) 'framework/automation' -AdditionalChildPath 'yuruna-run.sh'
    }
    if (-not (Test-Path -LiteralPath $script:RunSupervisorPath -PathType Leaf)) {
        throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_2316b2b4214772a1' -Arguments @{ runSupervisorPath = "$script:RunSupervisorPath" })
    }
    if (-not $script:RunSupervisorB64) {
        $supervisorBytes = [System.IO.File]::ReadAllBytes($script:RunSupervisorPath)
        $script:RunSupervisorB64 = [System.Convert]::ToBase64String($supervisorBytes)
    }
    $commandB64 = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Command))
    # base64 alphabet only, so single-quoting the two payloads is airtight.
    # `bash -s --` takes the script on stdin and the arguments after it, which
    # keeps the supervisor off the guest's file system entirely.
    return ("printf '%s' '{0}' | base64 -d | bash -s -- --token '{1}' --from-line {2} --budget {3} --cmd-b64 '{4}'" -f
        $script:RunSupervisorB64, $Token, $FromLine, $BudgetSeconds, $commandB64)
}

function Test-DetachedRunInterrupted {
<#
.SYNOPSIS
$true when a detached step's session ended while its run was still going.
.DESCRIPTION
The supervisor announces itself before it streams anything and reports an exit
line when the payload finishes. A start or attach line with no exit line
therefore means one thing: the session ended while the run was live. That is a
lost transport by construction, whatever the ssh client did or did not say --
and it is the reliable signal, because with LogLevel=ERROR the client's own
explanation is frequently absent.

Classified on the supervisor's stream alone. Payload bytes arrive on stdout by
the supervisor's contract, so folding them in buries a one-line client message
under kilobytes of provisioning output, and the rule that catches a silent 255
can then never fire at all. Reading the wrong stream here is not a near miss: it
reports a step whose payload was merely mid-wait as the guest script failing,
and no reconnect is attempted.
.PARAMETER ExitCode
The ssh client's exit status.
.PARAMETER StdErr
The ssh invocation's stderr -- the supervisor's own stream, not the payload's.
.OUTPUTS
System.Boolean
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [int]$ExitCode,
        [AllowNull()][AllowEmptyString()][string]$StdErr
    )
    if ($ExitCode -eq 0) { return $false }
    if ([regex]::IsMatch([string]$StdErr, 'YURUNA_RUN_EXIT')) { return $false }
    if ([regex]::IsMatch([string]$StdErr, 'YURUNA_RUN_(START|ATTACH)')) { return $true }
    return (Test-SshTransportLoss -ExitCode $ExitCode -Output $StdErr)
}

function Invoke-GuestSsh {
<#
.SYNOPSIS
Runs a command on a guest over SSH, bounded by a total-runtime timeout.
.DESCRIPTION
Executes the command through the bounded native-process helper, including
output draining and cleanup (ssh's own ConnectTimeout only bounds TCP setup).
On timeout, exitCode is set to -1 and timedOut is true.
.PARAMETER VMName
Hostname or IP the VM is reachable by from this host.
.PARAMETER GuestKey
Guest identifier (e.g. guest.amazon.linux.2023); determines the SSH login user.
.PARAMETER Command
Shell command to run on the guest. Passed as a single argument to ssh.
.PARAMETER TimeoutSeconds
Maximum total seconds to let the command run. Default 900.
.PARAMETER User
Login user to force, bypassing the Get-GuestSshUser lookup. Empty (the
default) keeps the lookup. Use this for a guest whose account was created by
its cloud-init seed rather than by a sequence's `variables.username:` -- the
seed account is the only one that exists, so a per-cycle cascade override
registered for that guest key would send the login to an account the VM never
had. The overrides live in the global scope and outlive the module re-import a
standalone bring-up script performs, so an earlier cycle in the same shell
session can otherwise leak its username into this call.
.PARAMETER AddressWaitSeconds
How long to keep re-resolving when the first lookup produced no address. Host
address discovery rests on caches that age out and daemons that publish late,
so a lookup that misses now commonly answers a second or two later. 0 disables
the wait, which is what a caller already inside its own poll loop wants.
.PARAMETER TransportRetryCount
Extra attempts to spend when the SSH transport dies mid-command (see
Test-SshTransportLoss). The address is resolved again before each one, because
the reason the session died is frequently that one of the two endpoints now
answers somewhere else. 0, the default, re-runs nothing.

Only a caller whose command is safe to run twice may raise this. A dropped
transport leaves the remote command's fate unknown -- it may have completed,
and on a guest that outlives the session it may still be running -- so a retry
is sound exactly when re-running the command is.
.PARAMETER ResolvedAddress
Optional address already established by the caller's bounded discovery. Bypasses
the initial provider lookup; ordinary calls keep the existing discovery policy.
.PARAMETER PrivateKeyPath
Optional existing key path. Avoids key creation or permission convergence during
a short evidence capture; ordinary calls initialize the harness key as needed.
.PARAMETER PreservePartialOutputOnTimeout
Retain up to 524288 characters per stream from a timed-out client. Collection
and cleanup share the command timeout. Ordinary commands retain at most 64 MiB
per stream; incomplete output is explicitly reported instead of silently used.
.PARAMETER MaxCapturedChars
Characters to retain per stream, overriding both defaults above. A command
whose complete output is longer than the cap is reported as truncated and
unsuccessful, so a caller that expects large output must set a cap above it.
.PARAMETER EndOnGuestLivelock
If the host finds a guest livelock during a detached command, stop the SSH client.
.OUTPUTS
System.Collections.Hashtable with keys: success (bool), exitCode (int),
output (string), addressResolved (bool), transportLost (bool).
addressResolved is $false when every probe declined and the bare VM name was
dialed as the last route left; the caller needs it to tell "the guest command
failed" from "the guest was never reached", which look identical in exit status
alone. transportLost is $true when the final attempt ended with the session
dropping rather than the remote command reporting a status -- a different fault,
with a different owner, that is likewise invisible in the exit status.
#>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [string]$VMName,
        [string]$GuestKey,
        [string]$Command,
        [int]$TimeoutSeconds = 900,
        [string]$User,
        [int]$AddressWaitSeconds = 20,
        [ValidateRange(0, 10)][int]$TransportRetryCount = 0,
        [string]$DetachToken = '',
        [string]$ResolvedAddress,
        [string]$PrivateKeyPath,
        [switch]$PreservePartialOutputOnTimeout,
        [ValidateRange(4096, 67108864)][int]$MaxCapturedChars,
        [switch]$EndOnGuestLivelock
    )
    # Not $user: PowerShell variable names are case-insensitive, so that would
    # be the same storage as the $User parameter and read as a self-assignment.
    $loginUser = if ($User) { $User } else { Get-GuestSshUser -GuestKey $GuestKey }
    $keyPath = if ($PrivateKeyPath) { $PrivateKeyPath } else { Get-YurunaSshPrivateKeyPath }
    $address = if ($ResolvedAddress) { $ResolvedAddress } else { Get-GuestAddress -VMName $VMName }
    # See https://yuruna.link/4213a0b3-0173
    $addressResolved = -not ($address -eq $VMName -and -not (Test-IPAddress $address))
    if (-not $addressResolved -and $AddressWaitSeconds -gt 0) {
        Write-Debug "Invoke-GuestSsh: no address discovered for '$VMName'; re-resolving for up to ${AddressWaitSeconds}s"
        $resolved = Wait-GuestIP -VMName $VMName -TimeoutSeconds $AddressWaitSeconds -PollSeconds 2
        if ($resolved) {
            $address         = $resolved
            $addressResolved = $true
        }
    }
    # Every rung declined. Before falling back to the bare name, try the address
    # ssh last authenticated to for this guest: a renumbering host is exactly
    # where discovery goes quiet -- the neighbor sweep needs a host prefix the
    # host is in the middle of changing -- and on this path the alternative is a
    # getaddrinfo failure that names nothing about the real fault.
    if (-not $addressResolved) {
        $proven = Get-ProvenGuestAddress -VMName $VMName
        if ($proven) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_9dd1cd480bd67b50' -Arguments @{ vmName = "$VMName"; proven = "$proven" })
            $address         = $proven
            $addressResolved = $true
        }
    }
    # Still unresolved: dial the name anyway rather than failing here. On a host
    # whose guests share an L2 segment the name can still be answered by a
    # broadcast responder that this process cannot query directly, so the attempt
    # is occasionally the thing that works. What must not happen is reporting the
    # resulting resolver error as though the guest had run something.
    if (-not $addressResolved) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_723670a0cb757294' -Arguments @{ vmName = "$VMName" })
    }
    $cmd = [string]$Command
    # --- REGION: https://yuruna.link/4220a755-003e
    # See https://yuruna.link/4213a0b3-0174
    $detached      = -not [string]::IsNullOrWhiteSpace($DetachToken)
    $startedUtc    = (Get-Date).ToUniversalTime()
    $deadlineUtc   = $startedUtc.AddSeconds($TimeoutSeconds)
    $nativeOptions = @{}
    if ($detached -and $EndOnGuestLivelock) {
        if (Get-Command Get-GuestLivelockVerdict -ErrorAction SilentlyContinue) {
            # A blocked client and short SSH sessions must use the same start time.
            # The minimum time between checks of the processor data is 60 s.
            $probe = { param($Name, $Start) Get-GuestLivelockVerdict -VMName $Name -Since $Start }
            $watch = @{ NextUtc = $startedUtc.AddMinutes(1); Verdict = $null }
            $nativeOptions.StopWhen = {
                if ([datetime]::UtcNow -lt $watch.NextUtc) { return $false }
                $watch.NextUtc = [datetime]::UtcNow.AddMinutes(1)
                try {
                    $watch.Verdict = & $probe $VMName $startedUtc
                    return ($watch.Verdict.Verdict -eq 'livelocked' -and [int]$watch.Verdict.VirtualProcessors -gt 0)
                } catch {
                    Write-Verbose "Get-GuestLivelockVerdict ($VMName) $($_.Exception.Message)"
                    return $false
                }
            }.GetNewClosure()
        }
    }
    $maxAttempt    = if ($detached) { [int]::MaxValue } else { 1 + [Math]::Max(0, $TransportRetryCount) }
    $transportLost = $false
    $runLost       = $false
    $fromLine      = 0
    $attemptsMade  = 0
    $accumulated   = [System.Text.StringBuilder]::new()
    for ($attempt = 1; $attempt -le $maxAttempt; $attempt++) {
        if ($attempt -gt 1) {
            if ($detached) {
                $remainingMs = [int][math]::Max(0, ($deadlineUtc - [datetime]::UtcNow).TotalMilliseconds)
                if ($remainingMs -le 0) { break }
                Start-Sleep -Milliseconds ([math]::Min(1000, $remainingMs))
            } else {
                # See https://yuruna.link/4213a0b3-0175
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_39a418c70f35ba4d' -Arguments @{ vmName = "$VMName"; transportReapSeconds = "${script:TransportReapSeconds}"; attempt = "$attempt"; maxAttempt = "$maxAttempt" })
                Start-Sleep -Seconds $script:TransportReapSeconds
            }
            # Resolve again rather than reusing $address: an endpoint that
            # renumbered is the common reason the previous session died, and
            # redialing the old address would reproduce the same failure.
            $reResolved = Get-GuestAddress -VMName $VMName
            if ($reResolved -and -not ($reResolved -eq $VMName -and -not (Test-IPAddress $reResolved))) {
                if ($reResolved -ne $address) {
                    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_69b0df6a07af08a4' -Arguments @{ vmName = "$VMName"; reResolved = "$reResolved"; address = "$address" })
                }
                $address         = $reResolved
                $addressResolved = $true
            }
        }
        $remainingSeconds = [int][Math]::Ceiling(($deadlineUtc - (Get-Date).ToUniversalTime()).TotalSeconds)
        if ($detached -and $attempt -gt 1 -and $remainingSeconds -le 0) { break }
        if ($detached) {
            $cmd = Get-GuestRunWrapperCommand -Token $DetachToken -FromLine $fromLine `
                       -BudgetSeconds $TimeoutSeconds -Command $Command
        }
        $attemptTimeout = if ($detached) { [Math]::Max(30, $remainingSeconds) } else { $TimeoutSeconds }
        $target = "$loginUser@$address"
        $debugCommand = if ($Command.Contains('yfe --prepare ')) { '[YFE_CONTEXT_REDACTED]' } else { $Command }
        Write-Debug "Invoke-GuestSsh: target=$target command=$debugCommand timeout=${attemptTimeout}s attempt=$attempt detached=$detached fromLine=$fromLine"

        # See https://yuruna.link/4213a0b3-0176
        $sshArguments = @(
                '-i', $keyPath,
                '-o', 'BatchMode=yes') +
                (Get-YurunaSshHostKeyOption -VMName $VMName) +
                @('-o', 'ConnectTimeout=10',
                '-o', 'ServerAliveInterval=15',
                '-o', 'ServerAliveCountMax=4',
                '-o', 'TCPKeepAlive=yes',
                '-o', 'LogLevel=ERROR',
                $target, $cmd)
        if ($IsWindows) {
            # ProcessStartInfo quotes each argument. This conservative estimate
            # includes the executable and leaves headroom below CreateProcessW's
            # 32,767-character command-line limit for native quoting and paths.
            $nativeChars = 4
            foreach ($argument in $sshArguments) { $nativeChars += ([string]$argument).Length + 3 }
            if ($nativeChars -gt 30000) {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.fetch_context_ssh_command_too_long' -Arguments @{ length = "$nativeChars" })
                return @{
                    success = $false; exitCode = 125; output = 'YFE_SSH_COMMAND_TOO_LONG'
                    addressResolved = $addressResolved; transportLost = $false; runLost = $false
                    detachToken = $DetachToken; linesConsumed = $fromLine
                }
            }
        }
        $captureLimit = if ($PSBoundParameters.ContainsKey('MaxCapturedChars')) { $MaxCapturedChars }
            elseif ($PreservePartialOutputOnTimeout) { 524288 } else { 67108864 }
        # Count only calls to SSH after the time and address checks.
        $attemptsMade = $attempt
        $attemptSummary = "SSH attempts = $attemptsMade. Reattachments = $($attemptsMade - 1)."
        if ($detached -and $attempt -gt 1) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_6894dbd9a8e209ac' -Arguments @{ vmName = "$VMName"; detachToken = "$DetachToken"; fromLine = "$fromLine"; attempt = "$attempt" })
            if (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue) {
                Send-CycleEventSafely -EventRecord @{
                    timestamp   = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                    event       = 'guest_run_reattach'
                    stack       = 'ssh'
                    vmName      = [string]$VMName
                    detachToken = [string]$DetachToken
                    attempt     = [int]$attempt
                    fromLine    = [int]$fromLine
                    address     = [string]$address
                }
            }
        }
        $native = Invoke-BoundedNativeCommand -FilePath 'ssh' -ArgumentList $sshArguments `
            -TimeoutSeconds ([Math]::Max(1, $attemptTimeout)) -MaxCapturedChars $captureLimit -StreamEncoding ([Text.Encoding]::UTF8) @nativeOptions
        $stdoutText = [string]$native.StdOut
        $stderrText = [string]$native.StdErr
        if (-not $native.StoppedEarly -and -not (Test-BoundedNativeResultComplete -Result $native)) {
            $timeoutOutput = ''
            if (-not $native.Started) {
                $timeoutOutput = Format-YurunaOperatorMessage -Key 'runner.operator_2052ced41d626878' -Arguments @{ message = [string]$native.StartError }
                Write-Warning $timeoutOutput
            }
            if ($native.TimedOut -or $native.DrainTimedOut) {
                $timeoutOutput = Format-YurunaOperatorMessage -Key 'runner.operator_47fb5ca7e06b3e23' -Arguments @{ attemptTimeout = "${attemptTimeout}"; target = "$target" }
                Write-Warning $timeoutOutput
            }
            if ($PreservePartialOutputOnTimeout -or $native.OutputTruncated) {
                $partialOutput = "$stdoutText$stderrText"
                if ($partialOutput) { $timeoutOutput = "$partialOutput`n$timeoutOutput".TrimEnd() }
            }
            if ($detached -and $accumulated.Length -gt 0) {
                $timeoutOutput = "$($accumulated.ToString())`n$timeoutOutput".TrimEnd()
            }
            # A re-attach gets at least 30 s, and a session to a guest that
            # accepts connections but never answers lasts a minute or more
            # before ssh gives up, so the last re-attach of such a step usually
            # ends at its own cap. With no supervisor marker on stderr the guest
            # never answered this session: the lost transport the deadline
            # check above reports, not a command that ran out of time.
            $reattachCutOff = $detached -and $attempt -gt 1 -and ($native.TimedOut -or $native.DrainTimedOut) -and
                -not [regex]::IsMatch($stderrText, 'YURUNA_RUN_(START|ATTACH|EXIT)')
            if ($reattachCutOff) { $timeoutOutput = "$timeoutOutput`n$attemptSummary" }
            return @{
                success         = $false
                exitCode        = -1
                output          = $timeoutOutput
                detachToken     = $DetachToken
                linesConsumed   = $fromLine
                runLost         = $false
                addressResolved = $addressResolved
                transportLost   = [bool]$reattachCutOff
                timedOut        = [bool]($native.TimedOut -or $native.DrainTimedOut)
                drainTimedOut   = [bool]$native.DrainTimedOut
                outputTruncated = [bool]$native.OutputTruncated
                killFailed      = [bool]$native.KillFailed
                started         = [bool]$native.Started
                attempts        = $attempt
                reattachCount   = if ($detached) { $attempt - 1 } else { 0 }
            }
        }
        $exit = [int]$native.ExitCode
        $output = ("$stdoutText$stderrText").TrimEnd()
        # A failure with no address behind it gets its own exit code and says so in
        # the first line. ssh reports every one of these as 255, the same code it
        # uses for auth and host-key faults, so the code alone sends a reader toward
        # the guest. -1 is already the timeout above, hence -2. Only 255 is ssh's
        # own: any other status came from a far end the bare name did reach, so
        # the command ran and the status is the guest's to report.
        if (-not $addressResolved -and $exit -eq 255) {
            $preface = "No host-side probe discovered an address for '$VMName'; the bare VM name was dialed and could not be resolved. This is a host address-discovery failure, not a guest error -- the command never ran."
            return @{
                success         = $false
                exitCode        = -2
                output          = if ($output) { "$preface`n$output" } else { $preface }
                addressResolved = $false
                transportLost   = $false
                runLost         = $false
                detachToken     = $DetachToken
                linesConsumed   = $fromLine
            }
        }
        # A pinned guest name answered by a different host key: ssh refused it
        # (255) before running anything, and retrying the same address cannot
        # change the answer, so the result says what happened and where the pin is.
        if ($exit -eq 255 -and $output -match 'Host key verification failed|REMOTE HOST IDENTIFICATION HAS CHANGED') {
            $hostKeyPin = Get-GuestHostKeyPinPath -VMName $VMName
            if ($hostKeyPin) {
                $preface = Format-YurunaOperatorMessage -Key 'runner.ssh_host_key_pin_mismatch' -Arguments @{ vmName = "$VMName"; address = "$address"; pin = "$hostKeyPin" }
                return @{
                    success         = $false
                    exitCode        = 255
                    output          = "$preface`n$output"
                    addressResolved = $addressResolved
                    transportLost   = $false
                    runLost         = $false
                    detachToken     = $DetachToken
                    linesConsumed   = $fromLine
                    hostKeyMismatch = $true
                }
            }
        }
        # Any exit other than 255 came from the far end, which means the session
        # was established and this address is proven -- whether the command then
        # succeeded or failed is a separate question and not this one. Banking
        # only on success would forget the address precisely on the runs that go
        # on to need it.
        if ($addressResolved -and $exit -ne 255 -and -not $native.StoppedEarly) { Set-ProvenGuestAddress -VMName $VMName -Address $address }
        if (-not $detached) {
            $transportLost = (Test-SshTransportLoss -ExitCode $exit -Output $output)
            if ($exit -eq 0 -or -not $transportLost) {
                return @{
                    success         = ($exit -eq 0)
                    exitCode        = $exit
                    output          = $output
                    addressResolved = $addressResolved
                    transportLost   = $false
                    runLost         = $false
                    detachToken     = ''
                    linesConsumed   = 0
                }
            }
            continue
        }

        # --- REGION: https://yuruna.link/4220a755-003f
        # Detached accounting. The supervisor keeps stdout to payload bytes and
        # puts its own markers on stderr, so the two can be told apart here: only
        # COMPLETE lines of stdout are banked, and the resume offset advances by
        # exactly those. A partial trailing line is dropped and re-sent by the
        # next attach, which is what keeps the two ends from drifting.
        $chunk = [string]$stdoutText
        if ($chunk) {
            $lastNewline = $chunk.LastIndexOf("`n")
            if ($lastNewline -ge 0) {
                $completeLines = $chunk.Substring(0, $lastNewline + 1)
                # Reconnects share one capture budget; a fresh stream limit
                # for each attachment must not grow retained output forever.
                $captureRoom = 67108864 - $accumulated.Length
                if ($completeLines.Length -gt $captureRoom) {
                    [void]$accumulated.Append($completeLines, 0, $captureRoom)
                    return @{
                        success = $false; exitCode = -1; output = $accumulated.ToString()
                        addressResolved = $addressResolved; transportLost = $false
                        timedOut = $false; outputTruncated = $true; runLost = $false
                        detachToken = $DetachToken; linesConsumed = $fromLine
                    }
                }
                [void]$accumulated.Append($completeLines)
                $fromLine += ([regex]::Matches($completeLines, "`n")).Count
            }
        }
        # The supervisor's own exit line is the authority on how the PAYLOAD
        # ended. ssh's exit code describes the session, and the two disagree in
        # exactly the case that matters: a payload that genuinely exits 255 is
        # indistinguishable from a dropped transport by exit code alone. When
        # this marker is present, the question is settled and no reconnect is
        # owed, whatever ssh reported.
        $runExitMatch = [regex]::Match([string]$stderrText, 'YURUNA_RUN_EXIT rc=(\d+) lines=(\d+)')
        if ($runExitMatch.Success -and -not $native.OutputTruncated -and -not $native.DrainTimedOut) {
            $payloadRc = [int]$runExitMatch.Groups[1].Value
            $runLost   = ($payloadRc -eq 250)
            $finalText = $accumulated.ToString().TrimEnd()
            if ($runLost) {
                $finalText = ("The detached run '$DetachToken' on '$VMName' disappeared before it recorded an exit status; the output below is everything it produced.`n$finalText").TrimEnd()
            }
            return @{
                success         = (-not $runLost -and $payloadRc -eq 0)
                exitCode        = $payloadRc
                output          = $finalText
                addressResolved = $addressResolved
                transportLost   = $false
                runLost         = $runLost
                detachToken     = $DetachToken
                linesConsumed   = [int]$runExitMatch.Groups[2].Value
            }
        }
        # --- REGION: https://yuruna.link/4220a755-0040
        # See https://yuruna.link/4213a0b3-0177
        $transportLost = Test-DetachedRunInterrupted -ExitCode $exit -StdErr $stderrText
        if ($native.StoppedEarly -or ($transportLost -and $nativeOptions.StopWhen -and (& $nativeOptions.StopWhen))) {
            return @{
                success         = $false
                exitCode        = -1
                output          = "$($accumulated.ToString())$stderrText`n$($watch.Verdict.Detail)`n$attemptSummary".Trim()
                addressResolved = $addressResolved
                transportLost   = $false
                timedOut        = $false
                drainTimedOut   = [bool]$native.DrainTimedOut
                outputTruncated = [bool]$native.OutputTruncated
                killFailed      = [bool]$native.KillFailed
                runLost         = $false
                detachToken     = $DetachToken
                linesConsumed   = $fromLine
                attempts        = $attempt
                reattachCount   = $attempt - 1
                guestLivelock   = $watch.Verdict
                failureClass    = 'guest_kernel_stalled'
            }
        }
        if (-not $transportLost) {
            return @{
                success         = $false
                exitCode        = $exit
                output          = ("$($accumulated.ToString())`n$stderrText").Trim()
                addressResolved = $addressResolved
                transportLost   = $false
                runLost         = $false
                detachToken     = $DetachToken
                linesConsumed   = $fromLine
            }
        }
    }
    if ($detached) {
        $message = Format-YurunaOperatorMessage -Key 'runner.operator_73aea97df6aa7e4b' -Arguments @{ detachToken = "$DetachToken"; vmName = "$VMName"; timeoutSeconds = "${TimeoutSeconds}" }
        Write-Warning $message
        return @{
            success         = $false
            exitCode        = -1
            output          = "$($accumulated.ToString())$stderrText`n$message`n$attemptSummary".Trim()
            addressResolved = $addressResolved
            transportLost   = $true
            timedOut        = $true
            runLost         = $false
            detachToken     = $DetachToken
            linesConsumed   = $fromLine
            attempts        = $attemptsMade
            reattachCount   = $attemptsMade - 1
        }
    }
    # A transport failure can precede login or interrupt a running command;
    # neither outcome supplies an authoritative command status.
    $lostPreface = "The SSH transport to '$VMName' failed $maxAttempt time(s); no command status was received, so this result cannot determine whether the command started or completed."
    return @{
        success         = $false
        exitCode        = $exit
        output          = if ($output) { "$lostPreface`n$output" } else { $lostPreface }
        addressResolved = $addressResolved
        transportLost   = $true
        runLost         = $false
        detachToken     = ''
        linesConsumed   = 0
    }
}

function Start-GuestSshTunnel {
<#
.SYNOPSIS
Start an ssh client that runs a guest command and forwards a free loopback port
to a port of the guest.
.DESCRIPTION
The client is kept, not awaited: Invoke-BoundedNativeCommand waits for its child
to exit, and a tunnel must outlive the call. Its standard input stays open and
is the tie to its owner. Closing it (Stop-GuestSshTunnel) is the orderly end, and
an owner that dies closes it too, so the remote command reads the end of its
input and releases what it holds. For that reason there is no -N and no -n.

Returns only after the remote command printed a line that matches ReadyPattern
and, with ProbePath, the forwarded endpoint answered 200; otherwise it returns
a code and leaves no ssh child. The option list repeats the one Invoke-GuestSsh
builds; a change to either belongs in both. The function keeps no module state:
a forced re-import of this module must not lose a tunnel whose process lives on,
so the caller holds the returned table.
.PARAMETER RemotePort
The guest's loopback port the forward reaches.
.PARAMETER RemoteCommand
The command ssh runs in the guest; it must read its input to the end.
.PARAMETER ReadyPattern
A regular expression for the line the remote command prints once it holds.
.PARAMETER ProbePath
An HTTP path asked through the forward until it answers 200; empty skips it.
.PARAMETER Deadline
A deadline from New-YurunaDeadline that bounds the startup together with
StartupTimeoutSeconds; a suite passes one built on a scripted clock.
.PARAMETER Sleep
Injected sleeper for the probe interval; see Wait-YurunaDeadlineInterval.
.OUTPUTS
System.Collections.Hashtable: Ok, Code, Detail, Attempts, Attached,
OutputLines and Tunnel (the table Stop-GuestSshTunnel takes, or $null).
#>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Starts an ssh child process that the caller ends with Stop-GuestSshTunnel.')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [Parameter(Mandatory)][string]$GuestKey,
        [Parameter(Mandatory)][ValidateRange(1, 65535)][int]$RemotePort,
        [Parameter(Mandatory)][string]$RemoteCommand,
        [Parameter(Mandatory)][string]$ReadyPattern,
        [string]$ProbePath = '',
        [string]$Address = '',
        [string]$User = '',
        [string]$PrivateKeyPath = '',
        [ValidateRange(1, 600)][int]$StartupTimeoutSeconds = 30,
        [ValidateNotNull()][psobject]$Deadline,
        [scriptblock]$Sleep
    )
    $result = @{
        Ok          = $false
        Code        = ''
        Detail      = ''
        Attempts    = 0
        Attached    = $false
        OutputLines = [System.Collections.Generic.List[string]]::new()
        Tunnel      = $null
    }
    $limitDetail = { param([string]$Text) if ($Text.Length -gt 2000) { $Text.Substring(0, 2000) } else { $Text } }

    $loginUser = if ($User) { $User } else { Get-GuestSshUser -GuestKey $GuestKey }
    $keyPath = if ($PrivateKeyPath) { $PrivateKeyPath } else { Get-YurunaSshPrivateKeyPath }
    # The proven address comes before discovery: the launcher call that precedes a
    # tunnel has just authenticated there, so the tunnel dials the same guest.
    $dialAddress = $Address
    if (-not $dialAddress) { $dialAddress = [string](Get-ProvenGuestAddress -VMName $VMName) }
    if (-not $dialAddress) {
        $discovered = [string](Get-GuestAddress -VMName $VMName)
        if ($discovered -and -not ($discovered -eq $VMName -and -not (Test-IPAddress $discovered))) {
            $dialAddress = $discovered
        }
    }
    if (-not $dialAddress) {
        $result.Code = 'address-unresolved'
        $result.Detail = "no address is known for $VMName"
        return $result
    }
    $sshCommand = Get-Command -Name ssh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $sshCommand) {
        $result.Code = 'ssh-missing'
        $result.Detail = 'no ssh client on PATH'
        return $result
    }
    $startupMs = [long]$StartupTimeoutSeconds * 1000
    $startupDeadline = if ($PSBoundParameters.ContainsKey('Deadline')) {
        New-YurunaDeadline -Parent $Deadline -TotalMs $startupMs
    } else {
        New-YurunaDeadline -TotalMs $startupMs
    }
    $hostKeyOptions = @(Get-YurunaSshHostKeyOption -VMName $VMName)

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $result.Attempts = $attempt
        $result.Attached = $false
        $outputLines = [System.Collections.Generic.List[string]]::new()
        $result.OutputLines = $outputLines
        # A free port now may be taken before ssh binds it; ExitOnForwardFailure
        # turns that race into exit 255, and the next attempt takes another port.
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try {
            $localPort = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
        } finally {
            $listener.Stop()
        }
        # ControlMaster=no and ControlPath=none keep a connection-sharing setting of
        # the user's ssh configuration from binding the forward in a master process
        # that outlives this client.
        $sshArguments = @('-i', $keyPath, '-o', 'BatchMode=yes') + $hostKeyOptions + @(
            '-o', 'ConnectTimeout=10',
            '-o', 'ServerAliveInterval=15',
            '-o', 'ServerAliveCountMax=4',
            '-o', 'TCPKeepAlive=yes',
            '-o', 'LogLevel=ERROR',
            '-o', 'ExitOnForwardFailure=yes',
            '-o', 'ControlMaster=no',
            '-o', 'ControlPath=none',
            '-T',
            '-L', "127.0.0.1:${localPort}:127.0.0.1:$RemotePort",
            "$loginUser@$dialAddress",
            $RemoteCommand)
        if ($IsWindows) {
            # The same conservative estimate Invoke-GuestSsh applies below
            # CreateProcessW's command-line limit.
            $nativeChars = 4
            foreach ($argument in $sshArguments) { $nativeChars += ([string]$argument).Length + 3 }
            if ($nativeChars -gt 30000) {
                $result.Code = 'command-too-long'
                $result.Detail = "the ssh command line would hold $nativeChars characters"
                return $result
            }
        }
        $startInfo = [System.Diagnostics.ProcessStartInfo]::new($sshCommand.Source)
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardInput = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $startInfo.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $startInfo.StandardErrorEncoding = [System.Text.Encoding]::UTF8
        foreach ($argument in $sshArguments) { $startInfo.ArgumentList.Add([string]$argument) }
        try {
            $proc = [System.Diagnostics.Process]::Start($startInfo)
        } catch {
            $result.Code = 'launch-failed'
            $result.Detail = & $limitDetail ([string]$_.Exception.Message)
            return $result
        }
        $startTicks = [long]0
        try {
            $startTicks = [long]$proc.StartTime.ToUniversalTime().Ticks
        } catch {
            Write-Verbose "Start-GuestSshTunnel: the start time of ssh process $($proc.Id) is unreadable: $($_.Exception.Message)"
        }
        $tunnel = @{
            VMName        = $VMName
            User          = $loginUser
            Address       = $dialAddress
            LocalPort     = [int]$localPort
            RemotePort    = $RemotePort
            Process       = $proc
            ProcessID     = $proc.Id
            StartUtcTicks = $startTicks
            StartedUtc    = [datetime]::UtcNow
            ReadyLine     = ''
            ProbeBody     = ''
            OutputLines   = $outputLines
            StdOutTask    = $null
            StdErrTask    = $null
            StopResult    = $null
        }
        $succeeded = $false
        try {
            # Standard error is drained for the whole life of the tunnel, so a
            # chatty client never blocks on a full pipe.
            $tunnel.StdErrTask = $proc.StandardError.ReadToEndAsync()
            $lineTask = $proc.StandardOutput.ReadLineAsync()
            $tunnel.StdOutTask = $lineTask
            $outputEnded = $false
            $draining = $false
            while ($true) {
                if (-not $outputEnded -and $lineTask.IsCompleted) {
                    $line = $null
                    try {
                        $line = $lineTask.Result
                    } catch {
                        Write-Verbose "Start-GuestSshTunnel: reading the output of ssh process $($proc.Id) failed: $($_.Exception.GetBaseException().Message)"
                    }
                    if ($null -eq $line) {
                        $outputEnded = $true
                        $tunnel.StdOutTask = $null
                        continue
                    }
                    if (-not $result.Attached -and [regex]::IsMatch($line, $ReadyPattern)) {
                        $tunnel.ReadyLine = $line
                        $result.Attached = $true
                    } elseif ($outputLines.Count -lt 20) {
                        $outputLines.Add($line)
                    }
                    if ($result.Attached -and -not $draining) {
                        $tunnel.StdOutTask = $null
                        break
                    }
                    $lineTask = $proc.StandardOutput.ReadLineAsync()
                    $tunnel.StdOutTask = $lineTask
                    continue
                }
                if ($draining) {
                    # A client that prints one line and exits is often seen as
                    # exited before its line is read; drain before deciding.
                    if ($outputEnded) { break }
                    $gotLine = $true
                    try {
                        $gotLine = $lineTask.Wait(1000)
                    } catch {
                        Write-Verbose "Start-GuestSshTunnel: the last read of ssh process $($proc.Id) failed: $($_.Exception.GetBaseException().Message)"
                    }
                    if (-not $gotLine) { break }
                    continue
                }
                if ($proc.HasExited) {
                    $draining = $true
                    continue
                }
                $leftMs = Get-YurunaDeadlineRemainingMs -Deadline $startupDeadline
                if ($leftMs -le 0) { break }
                $slice = [int][Math]::Min(200, $leftMs)
                if ($outputEnded) {
                    [void]$proc.WaitForExit($slice)
                } else {
                    try {
                        [void]$lineTask.Wait($slice)
                    } catch {
                        Write-Verbose "Start-GuestSshTunnel: a read of ssh process $($proc.Id) failed: $($_.Exception.GetBaseException().Message)"
                    }
                }
            }

            if ($draining) {
                $errText = ''
                try {
                    if ($tunnel.StdErrTask.Wait(2000)) { $errText = [string]$tunnel.StdErrTask.Result }
                } catch {
                    Write-Verbose "Start-GuestSshTunnel: the standard error of ssh process $($proc.Id) is unreadable: $($_.Exception.GetBaseException().Message)"
                }
                $exitCode = $proc.ExitCode
                $exitDetail = & $limitDetail ((@("exit ${exitCode}:", $errText.Trim(), ($outputLines -join ' | ')) | Where-Object { $_ }) -join ' ')
                $result.Detail = $exitDetail
                if ($exitCode -eq 255 -and [regex]::IsMatch($errText, 'Address already in use|cannot listen to port|Could not request local forwarding')) {
                    Write-Verbose "Start-GuestSshTunnel: local port $localPort was taken before ssh bound it (attempt $attempt of 3)."
                    continue
                }
                $result.Code = 'exited-early'
                return $result
            }
            if (-not $result.Attached) {
                $stop = Stop-GuestSshTunnel -Tunnel $tunnel -GraceMilliseconds 1000
                $result.Code = 'not-attached'
                $result.Detail = & $limitDetail ((@('no ready line:', $stop.StdErr, $stop.StdOut) | Where-Object { $_ }) -join ' ')
                return $result
            }

            $tunnel.StdOutTask = $proc.StandardOutput.ReadToEndAsync()
            if ($ProbePath) {
                $lastStatus = 0
                $lastError = ''
                while ($true) {
                    if ($proc.HasExited) {
                        $errText = ''
                        try {
                            if ($tunnel.StdErrTask.Wait(2000)) { $errText = [string]$tunnel.StdErrTask.Result }
                        } catch {
                            Write-Verbose "Start-GuestSshTunnel: the standard error of ssh process $($proc.Id) is unreadable: $($_.Exception.GetBaseException().Message)"
                        }
                        $result.Code = 'exited-early'
                        $result.Detail = & $limitDetail ((@("exit $($proc.ExitCode):", $errText.Trim(), ($outputLines -join ' | ')) | Where-Object { $_ }) -join ' ')
                        return $result
                    }
                    $leftMs = Get-YurunaDeadlineRemainingMs -Deadline $startupDeadline
                    $probeMs = [int][Math]::Max(1, [Math]::Min(2000, $leftMs))
                    $probe = Invoke-GuestSshTunnelProbe -LocalPort $localPort -Path $ProbePath -TimeoutMs $probeMs
                    if ([int]$probe.StatusCode -eq 200) {
                        $tunnel.ProbeBody = [string]$probe.Body
                        break
                    }
                    $lastStatus = [int]$probe.StatusCode
                    $lastError = [string]$probe.Error
                    $waitArguments = @{ Deadline = $startupDeadline; Milliseconds = 200 }
                    if ($PSBoundParameters.ContainsKey('Sleep')) { $waitArguments['Sleep'] = $Sleep }
                    if (-not (Wait-YurunaDeadlineInterval @waitArguments)) {
                        $result.Code = 'endpoint-silent'
                        $result.Detail = & $limitDetail (('probe: {0} {1}' -f $lastStatus, $lastError).Trim())
                        return $result
                    }
                }
            }
            $succeeded = $true
            $result.Ok = $true
            $result.Code = ''
            $result.Detail = ''
            $result.Tunnel = $tunnel
            return $result
        } finally {
            if (-not $succeeded) { [void](Stop-GuestSshTunnel -Tunnel $tunnel -GraceMilliseconds 1000) }
        }
    }
    $result.Code = 'local-port-taken'
    return $result
}

function Invoke-GuestSshTunnelProbe {
<#
.SYNOPSIS
Ask one HTTP path through a tunnel's loopback port.
.DESCRIPTION
The proxy of the host's environment is never used: with http_proxy set and no
no_proxy, HttpClient sends a request for 127.0.0.1 to the proxy.
.OUTPUTS
System.Collections.Hashtable: StatusCode (0 when no answer came), Body, Error.
#>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][ValidateRange(1, 65535)][int]$LocalPort,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateRange(1, 600000)][int]$TimeoutMs
    )
    $probe = @{ StatusCode = 0; Body = ''; Error = '' }
    $handler = $null
    $client = $null
    $response = $null
    try {
        $handler = [System.Net.Http.HttpClientHandler]::new()
        $handler.UseProxy = $false
        $client = [System.Net.Http.HttpClient]::new($handler, $false)
        $client.Timeout = [TimeSpan]::FromMilliseconds($TimeoutMs)
        $response = $client.GetAsync("http://127.0.0.1:$LocalPort$Path").GetAwaiter().GetResult()
        $body = [string]$response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        if ($body.Length -gt 65536) { $body = $body.Substring(0, 65536) }
        $probe.StatusCode = [int]$response.StatusCode
        $probe.Body = $body
    } catch {
        $probe.StatusCode = 0
        $probe.Error = [string]$_.Exception.GetBaseException().Message
        Write-Verbose "Invoke-GuestSshTunnelProbe: 127.0.0.1:$LocalPort$Path did not answer: $($probe.Error)"
    } finally {
        if ($response) { $response.Dispose() }
        if ($client) { $client.Dispose() }
        if ($handler) { $handler.Dispose() }
    }
    return $probe
}

function Stop-GuestSshTunnel {
<#
.SYNOPSIS
End a tunnel from Start-GuestSshTunnel and collect what its client printed.
.DESCRIPTION
Closing the client's standard input is the orderly end: the remote command reads
the end of its input, finishes, and ssh exits with its status (0). A client still
running after the grace period is killed with its tree. Neither exit is an error.
A second call returns the first call's result and starts nothing. Never throws.
.PARAMETER Tunnel
The Tunnel table of Start-GuestSshTunnel, or $null.
.PARAMETER GraceMilliseconds
How long the client gets to exit after its input closed.
.OUTPUTS
System.Collections.Hashtable: Exited, ExitCode, Forced, StdOut, StdErr.
#>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Ends the ssh child process that Start-GuestSshTunnel started.')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][AllowNull()][System.Collections.IDictionary]$Tunnel,
        [ValidateRange(0, 600000)][int]$GraceMilliseconds = 5000
    )
    if ($null -eq $Tunnel -or $null -eq $Tunnel['Process']) {
        if ($null -ne $Tunnel -and $null -ne $Tunnel['StopResult']) { return $Tunnel['StopResult'] }
        return @{ Exited = $true; ExitCode = $null; Forced = $false; StdOut = ''; StdErr = '' }
    }
    $proc = $Tunnel['Process']
    $stop = @{ Exited = $false; ExitCode = $null; Forced = $false; StdOut = ''; StdErr = '' }
    try {
        $proc.StandardInput.Close()
    } catch {
        Write-Verbose "Stop-GuestSshTunnel: closing the input of ssh process $($Tunnel['ProcessID']) failed: $($_.Exception.Message)"
    }
    try {
        if (-not $proc.WaitForExit($GraceMilliseconds)) {
            try {
                $proc.Kill($true)
            } catch {
                Write-Verbose "Stop-GuestSshTunnel: killing ssh process $($Tunnel['ProcessID']) failed: $($_.Exception.Message)"
            }
            $stop.Forced = $true
            [void]$proc.WaitForExit(2000)
        }
        $stop.Exited = $proc.HasExited
        if ($stop.Exited) { $stop.ExitCode = $proc.ExitCode }
    } catch {
        Write-Verbose "Stop-GuestSshTunnel: waiting for ssh process $($Tunnel['ProcessID']) failed: $($_.Exception.Message)"
    }
    $outText = ''
    $errText = ''
    $outTask = $Tunnel['StdOutTask']
    if ($outTask) {
        try {
            if ($outTask.Wait(1000)) { $outText = [string]$outTask.Result }
        } catch {
            Write-Verbose "Stop-GuestSshTunnel: the output of ssh process $($Tunnel['ProcessID']) is unreadable: $($_.Exception.GetBaseException().Message)"
        }
    }
    $errTask = $Tunnel['StdErrTask']
    if ($errTask) {
        try {
            if ($errTask.Wait(1000)) { $errText = [string]$errTask.Result }
        } catch {
            Write-Verbose "Stop-GuestSshTunnel: the standard error of ssh process $($Tunnel['ProcessID']) is unreadable: $($_.Exception.GetBaseException().Message)"
        }
    }
    $earlier = if ($Tunnel['OutputLines']) { @($Tunnel['OutputLines']) -join "`n" } else { '' }
    $stop.StdOut = ("$earlier`n$outText").Trim()
    $stop.StdErr = $errText.Trim()
    try {
        $proc.Dispose()
    } catch {
        Write-Verbose "Stop-GuestSshTunnel: disposing ssh process $($Tunnel['ProcessID']) failed: $($_.Exception.Message)"
    }
    $Tunnel['Process'] = $null
    $Tunnel['StopResult'] = $stop
    return $stop
}

function Test-GuestSshTunnel {
<#
.SYNOPSIS
$true while a tunnel's ssh client still runs.
.OUTPUTS
System.Boolean
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][AllowNull()][System.Collections.IDictionary]$Tunnel)
    if ($null -eq $Tunnel -or $null -eq $Tunnel['Process']) { return $false }
    try {
        return (-not $Tunnel['Process'].HasExited)
    } catch {
        Write-Verbose "Test-GuestSshTunnel: the state of ssh process $($Tunnel['ProcessID']) is unreadable: $($_.Exception.Message)"
        return $false
    }
}

function Wait-GuestIP {
<#
.SYNOPSIS
Polls the host's virtualization stack for a guest's IPv4 address.
.DESCRIPTION
Wraps Get-GuestAddress with a bounded poll loop. Get-GuestAddress falls
back to returning $VMName when no host-side discovery answers (KVP
integration services not yet running on Hyper-V, utmctl ip-address still
empty on UTM, dhcpd_leases not yet written) -- that sentinel becomes
"keep waiting" here rather than "address found". Returns the IPv4 string
when discovered, or $null on timeout so callers can print "(pending)"
instead of guessing whether the VMName is real or fallback.
.PARAMETER VMName
Guest name as registered with the host hypervisor / cloud-init.
.PARAMETER TimeoutSeconds
Total time budget. Default 30 covers a warm-cache boot but bails before
the runner's own New-YurunaVM.Resource step starts so the cycle isn't double-blocked.
.PARAMETER PollSeconds
Interval between probes. Default 3 -- Get-GuestAddress is cheap on both
hosts, so polling more often than every couple of seconds adds noise
without improving latency.
.OUTPUTS
System.String IPv4 on success, $null on timeout.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [int]$TimeoutSeconds = 30,
        [int]$PollSeconds    = 3
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $candidate = Get-GuestAddress -VMName $VMName
        if ($candidate -and $candidate -ne $VMName -and (Test-IPAddress $candidate)) {
            return [string]$candidate
        }
        Start-Sleep -Seconds $PollSeconds
    }
    return $null
}

function Get-ServiceVMObservedState {
<#
.SYNOPSIS
Describes what is actually being OBSERVED of a service guest right now, or says
plainly that nothing is observable yet.
.DESCRIPTION
While a readiness wait runs, its progress line is the only thing an operator
has. Anything that line claims therefore has to be something a probe measured.
A fixed label such as "building the daemon" is a claim no probe supports: a
guest idling at a login prompt with cloud-init dead prints exactly the same text
as one mid-compile, so the whole budget is spent believing the second while the
first is what is on screen. A line that says only what was measured -- and says
"nothing observed yet" when that is the truth -- costs the operator nothing and
never sends them the wrong way.

Pure, so every state's wording is testable without a VM. The branches are
ordered by how much the evidence settles: the guest's own cloud-init answer
outranks a TCP probe from this host, which outranks having no address at all.
.PARAMETER Address
The address currently being probed. Empty means host-side discovery has not
answered yet, which is itself one of the states worth reporting.
.PARAMETER Port
The service port being waited on.
.PARAMETER ProbePort
The port used to ask "is this guest answering anything at all" (sshd's).
.PARAMETER Reachability
'reachable' / 'unreachable' from that probe, or 'unknown' when it has not run.
.PARAMETER CloudInitStatus
cloud-init's own status word, as the guest reported it over SSH.
.PARAMETER LastProgress
The last line cloud-init printed, as the guest reported it over SSH.
.OUTPUTS
System.String. One clause, suitable for appending to a progress line.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowEmptyString()][string]$Address = '',
        [int]$Port = 80,
        [int]$ProbePort = 22,
        [ValidateSet('unknown', 'reachable', 'unreachable')][string]$Reachability = 'unknown',
        [AllowEmptyString()][string]$CloudInitStatus = '',
        [AllowEmptyString()][string]$LastProgress = ''
    )
    if ([string]::IsNullOrWhiteSpace($Address)) {
        return 'no guest address discovered yet, so nothing has been probed'
    }
    if (-not [string]::IsNullOrWhiteSpace($CloudInitStatus)) {
        $tail = if ($LastProgress) { " (last step: $LastProgress)" } else { '' }
        switch -Regex ($CloudInitStatus) {
            '^(running|not started)$' { return "guest $Address says cloud-init is $CloudInitStatus$tail" }
            '^done$'                  { return "guest $Address says cloud-init FINISHED and nothing is listening on :$Port$tail" }
            '^error$'                 { return "guest $Address says cloud-init ERRORED and nothing is listening on :$Port$tail" }
            default                   { return "guest $Address reports cloud-init '$CloudInitStatus'; nothing on :$Port yet$tail" }
        }
    }
    switch ($Reachability) {
        'reachable'   { return "guest $Address accepts :$ProbePort but nothing is serving :$Port yet" }
        'unreachable' { return "guest $Address is not accepting :$ProbePort or :$Port from this host" }
        default       { return "guest $Address found; nothing observed from it yet" }
    }
}

function Get-ServiceVMReadinessVerdict {
<#
.SYNOPSIS
Turns a service VM readiness result into the bring-up's verdict, and states
which verdicts are failures.
.DESCRIPTION
A wait that ends with the daemon unbound, the guest not building and cloud-init
no longer running is a FAILED bring-up. Reporting it as a success is worse than
never waiting: the run summary then lists a working service, and the next thing
to break names a layer that never ran. So the verdict lives in one place, and
the entry point routes on it rather than each site deciding for itself.

Not every non-Ready outcome is a failure, and the difference is evidence the
guest supplied:
  * the guest confirmed the daemon is BOUND and only this host cannot open a
    socket to it -- the service is running and reaches the pool through its own
    announce, so the bring-up succeeded in every way the daemon controls;
  * cloud-init is still running -- the build is progressing and finishes on its
    own, so the honest report is "not yet", not "broken".
Everything else -- including a wait that never ran -- is a failure. A verdict
that was never taken is not a pass: nothing confirmed the daemon, so nothing
may claim it.
.PARAMETER Endpoint
The record returned by Wait-YurunaServiceVMDaemon / Wait-YurunaServiceVMEndpoint,
or $null when the wait did not run at all.
.OUTPUTS
[pscustomobject] Outcome (Ready|Unreachable|StillBuilding|NotServing),
IsFailure [bool], Summary [string].
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([psobject]$Endpoint)

    if (-not $Endpoint) {
        return [pscustomobject]@{
            Outcome   = 'NotServing'
            IsFailure = $true
            Summary   = (Format-YurunaOperatorMessage -Key 'runner.operator_73a2a2329ea0bccc')
        }
    }
    if ($Endpoint.Ready) {
        return [pscustomobject]@{
            Outcome   = 'Ready'
            IsFailure = $false
            Summary   = (Format-YurunaOperatorMessage -Key 'runner.operator_b85fb226033e3953')
        }
    }
    if ($Endpoint.Unreachable) {
        return [pscustomobject]@{
            Outcome   = 'Unreachable'
            IsFailure = $false
            Summary   = (Format-YurunaOperatorMessage -Key 'runner.operator_79c2c9d51ebdef1b')
        }
    }
    if ($Endpoint.StillBuilding) {
        return [pscustomobject]@{
            Outcome   = 'StillBuilding'
            IsFailure = $false
            Summary   = (Format-YurunaOperatorMessage -Key 'runner.operator_998384ffee8b4990')
        }
    }
    return [pscustomobject]@{
        Outcome   = 'NotServing'
        IsFailure = $true
        Summary   = (Format-YurunaOperatorMessage -Key 'runner.operator_57f65a2ea64a2589')
    }
}

function Format-GuestSshDiagnosticHint {
<#
.SYNOPSIS
An ssh command line the operator can paste -- or, when the guest's address is
unknown, how to find it instead of a command with a hole in it.
.DESCRIPTION
`ssh stash-admin@ 'sudo tail ...'` is not a diagnostic. Interpolating an address
that was never resolved yields a command whose only effect is to send the reader
hunting for a typo in the message, and it hides the fact that is actually
blocking them: this host does not know where the guest is. Naming that, plus the
two lookups that answer it, gets them moving; a broken command does not.
.PARAMETER User
Guest login account.
.PARAMETER Address
The resolved guest address. Empty (or equal to -VMName, which is what address
resolution falls back to when it discovers nothing) selects the "unknown" text.
.PARAMETER Command
The remote command to run.
.PARAMETER VMName
The VM name, used both to recognize the resolution fallback and to build the
lookup hints.
.OUTPUTS
System.String. Either one runnable ssh line, or a short block naming the guest
as unresolved and how to resolve it.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$User,
        [AllowEmptyString()][string]$Address = '',
        [Parameter(Mandatory)][string]$Command,
        [AllowEmptyString()][string]$VMName = ''
    )
    $addr = ([string]$Address).Trim()
    if ($addr -and $addr -ne $VMName) {
        return "ssh $User@$addr '$Command'"
    }
    $vm = if ($VMName) { $VMName } else { '<vm-name>' }
    $lines = @(
        "This host never resolved an address for '$vm', so there is no ssh command to give you."
        'Find it, then ssh to it:'
    )
    if ($IsMacOS) {
        # The bundle MAC is the guest's only stable identity on this host: the
        # DHCP lease file is keyed on a name a rebuilt VM reuses, so it hands
        # back predecessors' addresses, while an ARP entry carrying the bundle's
        # MAC is this VM and no other. `arp -an` prints each octet with leading
        # zeros stripped, so the two forms are compared by eye, not by grep.
        $lines += "  utmctl ip-address '$vm'       # answers only for guests running UTM integration services"
        $lines += "  plutil -extract MacAddress raw ~/.yuruna/guest.nosync/$vm.utm/config.plist"
        $lines += '  arp -an                       # the entry with that MAC (leading zeros dropped per octet) is the guest'
    } elseif ($IsWindows) {
        $lines += "  Get-VMNetworkAdapter -VMName '$vm' | Select-Object -ExpandProperty IPAddresses"
        $lines += "  Get-VM '$vm' | Get-VMNetworkAdapter | Select-Object -ExpandProperty MacAddress"
        $lines += '  Get-NetNeighbor -AddressFamily IPv4  # the entry with that MAC is the guest'
    } else {
        # Three lines rather than one, because the first two are silent by
        # construction on a bridged guest with no in-band agent: the lease source
        # needs libvirt to be the DHCP server, and the agent source needs
        # qemu-guest-agent inside the guest. When both say nothing, the MAC from
        # the domain XML matched in the host neighbor cache is the identity that
        # still holds -- and a FAILED entry there carries no address at all,
        # which is why it can look like the guest does not exist.
        $lines += "  virsh -c qemu:///system domifaddr --source agent '$vm'   # silent unless qemu-guest-agent is installed"
        $lines += "  virsh -c qemu:///system domifaddr --source arp '$vm'     # passive: only while the host has a neighbor entry"
        $lines += "  virsh -c qemu:///system dumpxml '$vm' | grep -o `"mac address='[^']*'`""
        $lines += '  ip -4 neigh show              # the entry with that MAC is the guest; FAILED/INCOMPLETE carry no address'
    }
    $lines += "  ssh $User@<the-address-you-found> '$Command'"
    return ($lines -join [Environment]::NewLine)
}

function Resolve-GuestDiagnosticAddress {
<#
.SYNOPSIS
Last-resort address discovery for a guest whose ordinary lookup came back empty:
match the VM bundle's MAC against the host ARP table.
.DESCRIPTION
Ordinary discovery -- Get-GuestAddress, i.e. guest agent, DHCP lease file,
hypervisor KVP -- can stay silent for a guest that is demonstrably on the
network. A bridged guest has no lease on this host and, without an in-band
agent, nothing to ask; a lease keyed on a name that a rebuilt VM reuses is
discarded rather than trusted. The MAC is the identity that stays true through
all of that: it is fixed when the VM is defined and is what the guest puts on
the wire, so a neighbor entry carrying it is this VM and no other.

Rungs, cheapest first: the ordinary lookup; then warming the host's neighbor
cache through the driver and repeating it, which is the portable rung and works
on all three hosts; then UTM's Shared-NAT subnet, which is the one candidate a
host-subnet sweep cannot reach.

Deliberately a DIAGNOSTIC path, not a poll: identifying the guest costs an ICMP
sweep of each candidate /24, which is far too expensive to repeat every few
seconds. It runs once, when a bring-up has already failed and the alternative is
handing the operator an ssh command with no host in it.

Returns an empty string -- never the VM name -- when the guest cannot be found,
so a caller can tell "unknown" apart from a resolvable name.
.PARAMETER VMName
The VM to locate.
.PARAMETER BundlePath
Path to the UTM bundle. Defaults to the harness location for this VM name.
.PARAMETER TimeoutMinutes
Outer bound per candidate subnet. Each subnet is swept ONCE regardless, so on a
host where the guest is absent this returns in the time the sweeps take rather
than spending the budget -- see the -MaxAttempt note at the call below.
.OUTPUTS
System.String. An IPv4 address, or '' when the guest could not be identified.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [string]$BundlePath = '',
        [int]$TimeoutMinutes = 1
    )
    # The cheap lookups first; the sweep below is only worth its cost when they
    # have nothing. Get-GuestAddress hands back the VM NAME when it discovers
    # no address, which is useful to ssh and useless as an answer here.
    $address = ''
    try { $address = [string](Get-GuestAddress -VMName $VMName) } catch { Write-Verbose "Resolve-GuestDiagnosticAddress: Get-GuestAddress: $($_.Exception.Message)" }
    if ($address -and $address -ne $VMName) { return $address }

    # See https://yuruna.link/4213a0b3-0178
    if (Get-Command Update-GuestNeighborCache -ErrorAction SilentlyContinue) {
        try {
            $null = Update-GuestNeighborCache -VMName $VMName -Confirm:$false
        } catch { Write-Verbose "Resolve-GuestDiagnosticAddress: Update-GuestNeighborCache: $($_.Exception.Message)" }
        try { $address = [string](Get-GuestAddress -VMName $VMName) } catch { Write-Verbose "Resolve-GuestDiagnosticAddress: post-warm Get-GuestAddress: $($_.Exception.Message)" }
        if ($address -and $address -ne $VMName -and (Test-IPAddress $address)) { return $address }
    }

    # UTM's Shared-NAT subnet is the one candidate no host-subnet sweep reaches,
    # because the guest is not on this host's LAN at all. That rung is
    # UTM-specific by nature, so it is tried last, and a host without it simply
    # has one rung fewer.
    $byMac = Get-Command Resolve-UtmGuestIPByMac -ErrorAction SilentlyContinue
    if (-not $byMac) { return '' }
    if (-not $BundlePath) { $BundlePath = "$HOME/.yuruna/guest.nosync/$VMName.utm" }
    $plistPath = Join-Path $BundlePath 'config.plist'
    if (-not (Test-Path -LiteralPath $plistPath)) {
        Write-Verbose "Resolve-GuestDiagnosticAddress: no bundle plist at $plistPath."
        return ''
    }

    # Both networking modes are tried because the bundle decides which one this
    # VM is on, and a failed bring-up is exactly the case where that is not
    # already known here: the host LAN /24 covers a Bridged guest, UTM's own
    # 192.168.64.0/24 covers Shared NAT.
    $hostIP = ''
    if (Get-Command Get-BestHostIP -ErrorAction SilentlyContinue) {
        try { $hostIP = [string](Get-BestHostIP) } catch { Write-Verbose "Resolve-GuestDiagnosticAddress: Get-BestHostIP: $($_.Exception.Message)" }
    }
    $prefixes = @()
    if ($hostIP -match '^(\d{1,3}\.\d{1,3}\.\d{1,3}\.)\d{1,3}$') { $prefixes += $Matches[1] }
    if ($prefixes -notcontains '192.168.64.') { $prefixes += '192.168.64.' }

    foreach ($prefix in $prefixes) {
        $found = ''
        try {
            # ONE sweep per subnet. Left uncapped, the resolver polls until its
            # whole -TimeoutMinutes elapses, and this is the FAILURE path: the
            # caller is already past its readiness budget and every second here
            # is added to a bring-up that has finished waiting. A guest that did
            # not answer the first sweep is not going to answer a re-sweep
            # seconds later either -- it is either not on this subnet or not up.
            $found = [string](& $byMac -PlistPath $plistPath -SubnetPrefix $prefix -HostIP $hostIP `
                -TimeoutMinutes ([Math]::Max(1, $TimeoutMinutes)) -PollSeconds 5 -MaxAttempt 1)
        } catch { Write-Verbose "Resolve-GuestDiagnosticAddress: MAC match on ${prefix}0/24: $($_.Exception.Message)" }
        if ($found) { return $found }
    }
    return ''
}

function New-ServiceVMRecoveredEndpoint {
    <#
    .SYNOPSIS
        Copies readiness observations into a new record for a confirmed address.
    .PARAMETER Endpoint
        The observations from the original readiness wait.
    .PARAMETER Address
        The newly confirmed address.
    .PARAMETER WaitedSeconds
        Fallback duration when the original record is absent.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Constructs an in-memory readiness record; no external state is changed.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param($Endpoint, [Parameter(Mandatory)][string]$Address, [int]$WaitedSeconds = 0)
    $values = [ordered]@{}
    if ($Endpoint) { foreach ($property in $Endpoint.PSObject.Properties) { $values[$property.Name] = $property.Value } }
    $values.Ready = $true; $values.Address = $Address; $values.Unreachable = $false; $values.StillBuilding = $false
    if (-not $values.Contains('WaitedSeconds')) { $values.WaitedSeconds = $WaitedSeconds }
    $values.AddressChanges = [int]$values.AddressChanges + 1
    $values.ObservedState = 'confirmed serving at the recovered guest address'
    return [pscustomobject]$values
}

function Confirm-ServiceVMAtRecoveredAddress {
<#
.SYNOPSIS
Second chance for a service bring-up whose readiness wait timed out: locate the
guest by a route the wait could not use, and probe the daemon's port THERE
before the bring-up is called failed.
.DESCRIPTION
The failure this exists for is a false negative, not a slow service. When the
wait probed an address the guest never had -- or never resolved one at all --
the daemon can be serving perfectly the whole time, and the bring-up reports it
dead. Finding the guest afterwards and printing where it is does not settle
that; only re-probing the port at the recovered address does.

Deliberately the failure path only. Locating a guest this way costs an ICMP
sweep per candidate subnet, far too much to repeat inside a poll loop, and the
question it answers -- "is the daemon actually serving somewhere this host never
looked?" -- only arises once the ordinary wait has given up.

The probe is a short wall-clock loop rather than a single connect: a guest whose
address only just became discoverable is frequently seconds away from binding,
and one refused connection is not evidence of a dead daemon.

Reports what it OBSERVED, never what it assumes. When no new address turns up,
or the port stays shut at the one that does, the record says so and the caller
fails the bring-up as it would have anyway.
.PARAMETER VMName
The service VM whose bring-up is about to be failed.
.PARAMETER Port
The daemon port to re-probe.
.PARAMETER KnownAddress
The address the readiness wait was already probing, if any. A recovered address
equal to this one is not a second chance -- it is the same probe again -- so it
is reported as Probed = $false rather than being re-tested.
.PARAMETER TimeoutSeconds
Wall-clock budget for the re-probe at the recovered address.
.PARAMETER PollSeconds
Gap between connect attempts inside that budget.
.PARAMETER TestPortOpen
The port probe, injectable so the loop can be exercised with no guest. Defaults
to Test-TcpEndpointOpen with a 1 s connect timeout, which is the same probe the
readiness wait uses -- sharing it is what keeps "the daemon answers" from
meaning two different things either side of this call.
.OUTPUTS
[pscustomobject] Address (the recovered address, or ''), Probed [bool] (whether
a re-probe actually happened), Ready [bool] (the daemon answered there),
Summary [string].
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [int]$Port = 80,
        [AllowEmptyString()][AllowNull()][string]$KnownAddress = '',
        [int]$TimeoutSeconds = 60,
        [int]$PollSeconds = 3,
        [scriptblock]$TestPortOpen
    )
    if (-not $TestPortOpen) { $TestPortOpen = { param($addr, $p) Test-TcpEndpointOpen -Address $addr -Port $p -TimeoutMs 1000 } }
    $result = [ordered]@{ Address = ''; Probed = $false; Ready = $false; Summary = '' }

    $recovered = ''
    try { $recovered = [string](Resolve-GuestDiagnosticAddress -VMName $VMName) }
    catch { Write-Verbose "Confirm-ServiceVMAtRecoveredAddress: $($_.Exception.Message)" }
    if (-not $recovered) {
        $result.Summary = (Format-YurunaOperatorMessage -Key 'runner.operator_bbda28200e67c553' -Arguments @{ vmName = "$VMName" })
        return [pscustomobject]$result
    }
    $result.Address = $recovered
    if ($KnownAddress -and $recovered -eq $KnownAddress) {
        $result.Summary = (Format-YurunaOperatorMessage -Key 'runner.operator_6f96728c3546b95a' -Arguments @{ vmName = "$VMName"; recovered = "$recovered" })
        return [pscustomobject]$result
    }

    $result.Probed = $true
    Write-Warning ((Format-YurunaOperatorMessage -Key 'runner.operator_2c902df97adc2687' -Arguments @{ vmName = "$VMName"; recovered = "$recovered"; port = "$Port" }))
    $deadline = (Get-Date).AddSeconds([Math]::Max(1, $TimeoutSeconds))
    while ((Get-Date) -lt $deadline) {
        $open = $false
        try { $open = [bool](& $TestPortOpen $recovered $Port) }
        catch { Write-Verbose "Confirm-ServiceVMAtRecoveredAddress: probe ${recovered}:${Port}: $($_.Exception.Message)" }
        if ($open) {
            $result.Ready   = $true
            $result.Summary = (Format-YurunaOperatorMessage -Key 'runner.operator_dccef796140b31b9' -Arguments @{ recovered = "${recovered}"; port = "$Port" })
            return [pscustomobject]$result
        }
        Start-Sleep -Seconds ([Math]::Max(1, $PollSeconds))
    }
    $result.Summary = (Format-YurunaOperatorMessage -Key 'runner.operator_8876d7b0f25e4076' -Arguments @{ recovered = "${recovered}"; port = "$Port"; timeoutSeconds = "${TimeoutSeconds}" })
    return [pscustomobject]$result
}

# Observation shared between a readiness wait's injected hooks and the progress
# line that reports it. Module-scoped rather than captured into the hooks: they
# run inside Wait-YurunaServiceVMEndpoint's call chain, where a local of the same
# name in that function would shadow a dynamically-scoped capture without a
# sound, and $script: resolves in THIS module regardless of who is calling.
$script:ServiceVMObservation = $null

function Wait-YurunaServiceVMDaemon {
<#
.SYNOPSIS
Wait for a service guest's daemon to answer, reporting on every poll what is
actually observed of the guest rather than asserting what it is doing.
.DESCRIPTION
Wraps Wait-YurunaServiceVMEndpoint, which takes a fixed -ProgressLabel and
prints it unchanged for the whole wait. That label is the one part of the wait
that is not measured, and it is the part the operator reads: a guest idle at a
login prompt with cloud-init dead prints the same "building the daemon" as one
mid-compile, for as long as the budget lasts, and the operator waits it out.

So the fixed label is suppressed and this function paints the line from the
observations the wait already makes -- which address resolved, whether the guest
accepts TCP at all, and, once SSH answers, cloud-init's own status and last
printed step. When none of that is available the line says exactly that.

The observations come from the SAME hooks the wait uses for its own decisions
(-ResolveAddress, -InvokeInGuest) rather than from extra probes of this
function's own. Two independent opinions about where the guest is and what it is
doing would eventually disagree, and a progress line that contradicts the
verdict is worse than no progress line.

One extra probe does exist -- a bounded TCP connect to sshd -- because nothing
else can tell "the guest is up and the daemon is not ready" from "the guest is
not answering at all", and those two need different actions. It is throttled:
against a dead address every attempt costs its full timeout.
.PARAMETER ServiceLabel
How the daemon is named in the progress line, e.g. 'stash service'.
.PARAMETER SshPort
Port used for the reachability probe. sshd's, because it is the one port a
service guest is expected to answer before its own daemon exists.
.PARAMETER ReachabilityEverySeconds
Minimum seconds between reachability probes.
.PARAMETER InGuestCheckAfterSeconds
.PARAMETER InGuestCheckEverySeconds
When the guest is first asked about itself over SSH, and how often afterwards.
Forwarded to the wait, which owns the round trip.
.PARAMETER ResolveAddress
.PARAMETER TestPortOpen
.PARAMETER InvokeInGuest
    The three outside effects -- resolve, probe, ask the guest -- as injectable
    script blocks, defaulting to the real ones and forwarded to the wait so both
    layers observe the same guest. Same reason Wait-YurunaServiceVMEndpoint takes
    them: they are the only parts that need a running VM, so injecting them is
    what lets the wording and the verdict be tested without one.
.OUTPUTS
[pscustomobject] Wait-YurunaServiceVMEndpoint's record, plus ObservedState (the
final observation, in words) and Reachability.
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [int]$Port = 80,
        [Parameter(Mandatory)][int]$TimeoutSeconds,
        [int]$MaxTimeoutSeconds = 0,
        [AllowEmptyString()][string]$Address = '',
        [AllowEmptyString()][string]$GuestKey = '',
        [AllowEmptyString()][string]$User = '',
        [string]$ServiceLabel = 'daemon',
        [int]$SshPort = 22,
        [int]$ReachabilityEverySeconds = 15,
        [int]$InGuestCheckAfterSeconds = 120,
        [int]$InGuestCheckEverySeconds = 60,
        [int]$PollSeconds = 3,
        [ValidateSet('auto', 'inplace', 'lines', 'none')][string]$ProgressMode = 'auto',
        [scriptblock]$OnAddressChanged,
        [scriptblock]$ResolveAddress,
        [scriptblock]$TestPortOpen,
        [scriptblock]$InvokeInGuest
    )
    if (-not $ResolveAddress) { $ResolveAddress = { param($name) [string](Get-GuestAddress -VMName $name) } }
    if (-not $TestPortOpen)   { $TestPortOpen   = { param($addr, $p) Test-TcpEndpointOpen -Address $addr -Port $p -TimeoutMs 1000 } }
    if (-not $InvokeInGuest)  { $InvokeInGuest  = { param($name, $key, $account, $cmd) Invoke-GuestSsh -VMName $name -GuestKey $key -User $account -TimeoutSeconds 30 -Command $cmd } }
    # Same normalization the wait applies, computed here too because the progress
    # line quotes the cap: a line promising a ceiling the wait does not honor is
    # the class of claim this function exists to remove.
    $capSeconds = if ($MaxTimeoutSeconds -le 0) { $TimeoutSeconds * 2 }
                  elseif ($MaxTimeoutSeconds -lt $TimeoutSeconds) { $TimeoutSeconds }
                  else { $MaxTimeoutSeconds }
    $script:ServiceVMObservation = @{
        VMName          = $VMName
        Address         = [string]$Address
        Reachability    = 'unknown'
        CloudInitStatus = ''
        LastProgress    = ''
        State           = ''
        LastReachCheck  = [datetime]::MinValue
        StartedAt       = Get-Date
        Port            = $Port
        SshPort         = $SshPort
        ReachEvery      = [Math]::Max(1, $ReachabilityEverySeconds)
        CapMinutes      = [int][Math]::Ceiling($capSeconds / 60)
        Label           = $ServiceLabel
        ProgressMode    = $ProgressMode
        Resolve         = $ResolveAddress
        PortOpen        = $TestPortOpen
        InGuest         = $InvokeInGuest
    }

    $paint = {
        $o = $script:ServiceVMObservation
        if (-not $o -or $o.ProgressMode -eq 'none') { return }
        $o.State = Get-ServiceVMObservedState -Address $o.Address -Port $o.Port -ProbePort $o.SshPort `
            -Reachability $o.Reachability -CloudInitStatus $o.CloudInitStatus -LastProgress $o.LastProgress
        $mode = $o.ProgressMode
        if ($mode -eq 'auto') { $mode = if (Test-YurunaProgressLineSupported) { 'inplace' } else { 'lines' } }
        $elapsed = [int]((Get-Date) - $o.StartedAt).TotalSeconds
        # Second resolution on a terminal is the liveness signal -- the line is
        # rewritten in place, so it costs nothing. Into a log it is noise: nobody
        # reading a file afterwards needs the seconds, and a minute-resolution
        # clock keeps consecutive entries legible next to each other.
        $clock = if ($mode -eq 'inplace') {
            '{0:D2}m{1:D2}s' -f [int][Math]::Floor($elapsed / 60), ($elapsed % 60)
        } else {
            "$([int][Math]::Floor($elapsed / 60))m"
        }
        # The OBSERVATION is the identity, not the rendered line: into a log this
        # emits the moment what is being reported changes, and otherwise once per
        # throttle interval however the clock moves underneath it. The wait's own
        # start time is in the key because the throttle state is module-scoped --
        # without it, a later wait whose first observation matches an earlier
        # wait's last one would print nothing at all until the interval elapsed.
        Write-YurunaWaitProgress -Mode $mode `
            -Message "$clock / up to $($o.CapMinutes)m  waiting for the $($o.Label) on :$($o.Port) -- $($o.State)" `
            -IdentityKey "$($o.VMName)|$($o.StartedAt.Ticks)|$($o.Label)|$($o.State)"
    }

    $resolveHook = {
        param($name)
        $o = $script:ServiceVMObservation
        $addr = ''
        try { $addr = [string](& $o.Resolve $name) } catch { Write-Verbose "Wait-YurunaServiceVMDaemon: address resolve: $($_.Exception.Message)" }
        # The VM-name fallback is not an address; passing it on would have the
        # wait dial a name that does not resolve.
        if ($addr -eq $name) { $addr = '' }
        # See https://yuruna.link/4213a0b3-0179
        if ($addr -and $addr -ne $o.Address) {
            $o.Address = $addr
            # A reading taken against the address the guest left proves nothing
            # about the one it moved to.
            $o.Reachability = 'unknown'
            $o.LastReachCheck = [datetime]::MinValue
        }
        # Probes the address in USE, which is the seeded one until discovery
        # answers differently. Gating this on the per-poll answer instead leaves
        # reachability 'unknown' for the whole wait on every host that seeds an
        # address, and reachability is the only thing separating "guest up,
        # daemon not ready" from "guest answering nothing".
        if ($o.Address -and ((Get-Date) - $o.LastReachCheck).TotalSeconds -ge $o.ReachEvery) {
            $o.LastReachCheck = Get-Date
            $reachable = $false
            try { $reachable = [bool](& $o.PortOpen $o.Address $o.SshPort) } catch { Write-Verbose "Wait-YurunaServiceVMDaemon: reachability probe: $($_.Exception.Message)" }
            $o.Reachability = if ($reachable) { 'reachable' } else { 'unreachable' }
        }
        & $paint
        return $addr
    }

    $inGuestHook = {
        param($name, $key, $account, $cmd)
        $o = $script:ServiceVMObservation
        $answer = $null
        try {
            $answer = & $o.InGuest $name $key $account $cmd
        } catch { Write-Verbose "Wait-YurunaServiceVMDaemon: in-guest probe: $($_.Exception.Message)" }
        # The wait parses this same output for its own decisions, but keeps the
        # readings to itself. Reading them again here is what lets the progress
        # line quote the guest instead of guessing at it.
        if ($answer) {
            $text = [string]$answer.output
            if ($text -match 'YURUNA_CLOUDINIT=(.*)') { $o.CloudInitStatus = $Matches[1].Trim() }
            if ($text -match 'YURUNA_PROGRESS=(.*)')  { $o.LastProgress    = $Matches[1].Trim() }
            if ($text -match 'YURUNA_(NOT_)?LISTENING') {
                # SSH completing IS reachability, measured more strongly than a
                # bare TCP connect could measure it.
                $o.Reachability   = 'reachable'
                $o.LastReachCheck = Get-Date
            }
        }
        return $answer
    }

    $waitArgs = @{
        VMName                   = $VMName
        Port                     = $Port
        TimeoutSeconds           = $TimeoutSeconds
        MaxTimeoutSeconds        = $capSeconds
        Address                  = $Address
        GuestKey                 = $GuestKey
        User                     = $User
        InGuestCheckAfterSeconds = $InGuestCheckAfterSeconds
        InGuestCheckEverySeconds = $InGuestCheckEverySeconds
        PollSeconds              = $PollSeconds
        # Empty on purpose: the fixed label is the thing this wrapper replaces,
        # and an empty one is what silences the wait's own painting so the two
        # do not both draw. -ProgressMode is still forwarded, so a caller that
        # asked for silence gets it from both layers rather than from this one
        # only.
        ProgressLabel            = ''
        ProgressMode             = $ProgressMode
        ResolveAddress           = $resolveHook
        TestPortOpen             = $TestPortOpen
        InvokeInGuest            = $inGuestHook
    }
    if ($OnAddressChanged) { $waitArgs.OnAddressChanged = $OnAddressChanged }

    try {
        $result = Wait-YurunaServiceVMEndpoint @waitArgs
        $o = $script:ServiceVMObservation
        # The returned record is the authority on what the wait concluded; the
        # running observation only fills the gaps it does not carry.
        if ($result) {
            if ($result.Address)         { $o.Address         = [string]$result.Address }
            if ($result.CloudInitStatus) { $o.CloudInitStatus = [string]$result.CloudInitStatus }
            if ($result.LastProgress)    { $o.LastProgress    = [string]$result.LastProgress }
            if ($result.Ready)           { $o.Reachability    = 'reachable' }
        }
        $finalState = if ($result -and $result.Ready) {
            "guest $($o.Address) is serving :$Port"
        } else {
            Get-ServiceVMObservedState -Address $o.Address -Port $Port -ProbePort $SshPort `
                -Reachability $o.Reachability -CloudInitStatus $o.CloudInitStatus -LastProgress $o.LastProgress
        }
        if ($result) {
            $result | Add-Member -NotePropertyName 'ObservedState' -NotePropertyValue $finalState -Force
            $result | Add-Member -NotePropertyName 'Reachability'  -NotePropertyValue $o.Reachability -Force
        }
        return $result
    } finally {
        Close-YurunaWaitProgress
        $script:ServiceVMObservation = $null
    }
}

Export-ModuleMember -Function New-ServiceVMRecoveredEndpoint, Initialize-YurunaSshKey, Get-YurunaSshPublicKey, Get-YurunaSshPrivateKeyPath, Get-YurunaSshHostKeyOption, Get-GuestHostKeyPinPath, Reset-GuestHostKeyPin, Move-GuestHostKeyPin, Wait-SshReady, Get-LastSshReadiness, Get-SshReadinessFailureCause, Test-SshEndpointAnswered, Select-SshReadinessEvidence, Invoke-GuestSshPasswordRotation, Set-GuestSshPassword, Test-SshTransportLoss, Test-DetachedRunInterrupted, Get-GuestRunToken, Get-GuestRunWrapperCommand, Invoke-GuestSsh,
    Start-GuestSshTunnel, Stop-GuestSshTunnel, Test-GuestSshTunnel,
    Set-ProvenGuestAddress, Get-ProvenGuestAddress, Clear-ProvenGuestAddress, Get-GuestSshUser, Set-GuestSshUserOverride, Clear-GuestSshUserOverride, Get-GuestAddress, Wait-GuestIP, Get-ServiceVMObservedState, Get-ServiceVMReadinessVerdict, Format-GuestSshDiagnosticHint, Resolve-GuestDiagnosticAddress, Confirm-ServiceVMAtRecoveredAddress, Wait-YurunaServiceVMDaemon
