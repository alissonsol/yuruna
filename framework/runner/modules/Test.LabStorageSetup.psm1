<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42282983-fe3e-4d13-9f88-6b2326f5449c
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna lab storage nas pool stash setup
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

# Prompts can run before storage initialization. Keep NAS dependencies
# in the caller's session so setup can supply its own commands.
# See https://yuruna.link/428405a0-0002
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Configuration.psm1') -DisableNameChecking

function Read-SyzygyContinueChoice {
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'The interactive countdown redraws one line without appending a newline.')]
    [OutputType([bool])]
    param([int]$TimeoutSeconds = 30)

    try { $null = [Console]::KeyAvailable } catch { return $true }

    # Answered by number like every other question: 1 continues, 2 stops.
    $yes = Format-YurunaOperatorMessage -Key 'automation.prompt_default_option' -Arguments @{ label = (Format-YurunaOperatorMessage -Key 'automation.prompt_yes') }
    $no = Format-YurunaOperatorMessage -Key 'automation.prompt_no'
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $answer = ''
    $previousPrompt = ''
    try {
        while ($true) {
            $remaining = [int][Math]::Ceiling($TimeoutSeconds - $clock.Elapsed.TotalSeconds)
            if ($remaining -le 0) { return $true }

            $unit = if ($remaining -eq 1) { 'second' } else { 'seconds' }
            $prompt = "Continue with current settings? [1] $yes  [2] $no (continuing in $remaining $unit)"
            if ($answer) { $prompt += " $answer" }
            if ($prompt -cne $previousPrompt) {
                Write-Host ("`r" + $prompt.PadRight($previousPrompt.Length)) -NoNewline
                $previousPrompt = $prompt
            }

            # The foreground reader only consumes keys that are ready, so the
            # timeout leaves no pending read to take input from the next prompt.
            try {
                $ready = [Console]::KeyAvailable
                if ($ready) { $key = [Console]::ReadKey($true) }
            } catch { return $true }
            if (-not $ready) {
                Start-Sleep -Milliseconds 100
                continue
            }

            if ($key.Key -eq [ConsoleKey]::Enter) { return $answer -ne '2' }
            if ($key.Key -eq [ConsoleKey]::Backspace) { $answer = '' }
            elseif ($key.KeyChar -in '1', '2') { $answer = [string]$key.KeyChar }
        }
    } finally {
        if ($previousPrompt) { Write-Host '' }
    }
}

function Resolve-LabNasStorageTier {
<#
.SYNOPSIS
    Resolve the independent NAS tiers while preserving this machine's mount paths.
.PARAMETER PreparedTier
    A tier already tested in this setup. Keep its chosen local path when
    choosing the other tier's independent mount point.
#>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [AllowNull()]$Config,
        [Parameter(Mandatory)][string]$HostPlatform,
        [string]$NetworkPath = '', [string]$NetworkUser = '',
        [string]$StashNetworkPath = '', [string]$StashNetworkUser = '',
        [pscustomobject]$PreparedTier
    )
    $storage = if ($Config -is [Collections.IDictionary] -and $Config['networkStorage'] -is [Collections.IDictionary]) {
        $Config['networkStorage']
    } else { @{} }
    $resolved = [Collections.Generic.List[object]]::new()
    $defaultLocal = @{}
    foreach ($tier in @(
        @{ Kind = 'pool'; Prefix = 'poolStorage'; Path = $NetworkPath; User = $NetworkUser },
        @{ Kind = 'stash'; Prefix = 'stashStorage'; Path = $StashNetworkPath; User = $StashNetworkUser }
    )) {
        if ($PreparedTier -and $PreparedTier.Kind -eq $tier.Kind) {
            $resolved.Add($PreparedTier)
            continue
        }
        $path = if ($tier.Path) { $tier.Path.Trim() } else { [string]$storage["$($tier.Prefix)NetworkPath"] }
        $user = if ($tier.User) { $tier.User.Trim() } else { [string]$storage["$($tier.Prefix)SmbAccount"] }
        $local = [string]$storage["$($tier.Prefix)MountPoint"]
        $defaultLocal[$tier.Kind] = [string]::IsNullOrWhiteSpace($local)
        if ($defaultLocal[$tier.Kind]) {
            $server = if ($path) { Get-PoolStorageServerName -NetworkPath $path } else { '' }
            $local = Get-ConfigSyncLocalPathDefault -HostPlatform $HostPlatform -Tier $tier.Kind `
                -ServerName $server
        }
        $resolved.Add([pscustomobject]@{ Kind = $tier.Kind; ConfigPrefix = $tier.Prefix; NetworkPath = $path.Trim(); NetworkUser = $user.Trim(); LocalPath = $local })
    }
    $comparison = if ($HostPlatform -like '*windows*') { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    if ($resolved[0].LocalPath -and [string]::Equals($resolved[0].LocalPath.TrimEnd('/', '\'), $resolved[1].LocalPath.TrimEnd('/', '\'), $comparison)) {
        # Two shares on one NAS need separate mount points. Use the established
        # tier aliases only for defaults; an operator's nonempty path wins.
        foreach ($item in $resolved) {
            if ($defaultLocal[$item.Kind]) {
                $server = if ($item.Kind -eq 'pool') { 'ypool-nas' } else { 'ystash-nas' }
                $item.LocalPath = Get-ConfigSyncLocalPathDefault -HostPlatform $HostPlatform -Tier $item.Kind -ServerName $server
            }
        }
        if ([string]::Equals($resolved[0].LocalPath.TrimEnd('/', '\'), $resolved[1].LocalPath.TrimEnd('/', '\'), $comparison)) {
            throw 'networkStorage.poolStorageMountPoint and networkStorage.stashStorageMountPoint must name distinct mount points.'
        }
    }
    return $resolved.ToArray()
}

function Set-LabNasStorageConfig {
<#
.SYNOPSIS
    Apply the selected NAS coordinates without rewriting unrelated YAML or comments.
.DESCRIPTION
    Only the six storage coordinates and explicitly selected lab folder are
    edited. The document lock serializes the read and write with runner and
    status edits. The previous -> new reports precede the atomic write, and
    the previous version stays recoverable under the writer name setup-storage.
.PARAMETER LabFolder
    The folder selected for this NAS lab. Records the folder and clears any
    local backing root in the same write as the two storage tiers.
.PARAMETER Detail
    Receives what replaces nothing: a blank value filled, and the backup's
    location when no value was replaced. Defaults to -Report when a caller
    passes one, and to the verbose stream otherwise.
#>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Read inside the block handed to Use-YurunaConfigLock, which the rule does not follow.')]
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][object[]]$Tier,
        [string]$RepoRoot = (Join-Path $PSScriptRoot '../../..'),
        [string]$LabFolder,
        [scriptblock]$Report = { param([string]$Message) Write-Information $Message -InformationAction Continue },
        [scriptblock]$Detail
    )
    $writeLabFolder = $PSBoundParameters.ContainsKey('LabFolder')
    if (-not $Detail) { $Detail = if ($PSBoundParameters.ContainsKey('Report')) { $Report } else { { param([string]$Message) Write-Verbose $Message } } }
    $cmdlet = $PSCmdlet
    return Use-YurunaConfigLock -ID test-config -Path $ConfigPath -RepoRoot $RepoRoot -Action {
        $snapshot = Get-YurunaConfigDocument -ID test-config -Path $ConfigPath -RepoRoot $RepoRoot -NoCache
        $text = [string]$snapshot.Text
        $doc = $snapshot.Content
        $storage = if ($doc -is [Collections.IDictionary] -and $doc['networkStorage'] -is [Collections.IDictionary]) {
            $doc['networkStorage']
        } else { @{} }
        $changes = [ordered]@{}
        foreach ($item in $Tier) {
            if ($item.Kind -eq 'images') {
                Assert-YurunaImagesNasPath -NetworkPath $item.NetworkPath -Storage $storage
            }
            foreach ($field in @('NetworkPath', 'NetworkUser', 'LocalPath')) {
                $suffix = if ($field -eq 'NetworkUser') { 'SmbAccount' }
                    elseif ($field -eq 'LocalPath') { 'MountPoint' }
                    else { $field }
                $key = "$($item.ConfigPrefix)$suffix"
                $value = [string]$item.$field
                if ([string]::IsNullOrWhiteSpace($value)) { throw "networkStorage.$key is empty; complete the NAS answers before mounting." }
                if ([string]$storage[$key] -cne $value) {
                    $changes[$key] = @{ Previous = [string]$storage[$key]; Value = $value }
                }
            }
        }
        if ($writeLabFolder) {
            if ([string]$storage['labFolder'] -cne $LabFolder) {
                $changes['labFolder'] = @{ Previous = [string]$storage['labFolder']; Value = $LabFolder }
            }
            if ($storage['labStorageRoot']) {
                $changes['labStorageRoot'] = @{ Previous = [string]$storage['labStorageRoot']; Value = '' }
            }
        }
        if ($changes.Count -eq 0) { return $true }
        $newline = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
        $lines = [Collections.Generic.List[string]]::new()
        $lines.AddRange([string[]]($text -split '\r?\n'))
        $section = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^networkStorage\s*:\s*(?:#.*)?$') { $section = $i; break }
        }
        if ($section -lt 0) {
            if ($doc -is [Collections.IDictionary] -and $doc.Contains('networkStorage')) {
                throw 'networkStorage must use an indented YAML mapping so setup can preserve the surrounding comments.'
            }
            $section = $lines.Count
            $lines.Add('networkStorage:')
        }
        foreach ($key in $changes.Keys) {
            $index = -1
            $end = $section + 1
            while ($end -lt $lines.Count -and $lines[$end] -notmatch '^[^\s#]') {
                if ($lines[$end] -match "^(\s+)$([regex]::Escape($key))\s*:") { $index = $end }
                $end++
            }
            $rendered = Format-YamlScalarValue -Value $changes[$key].Value
            if ($index -ge 0) {
                # A # inside a quoted path is data, while an unquoted # after
                # whitespace starts the inline comment that belongs to this key.
                $line = $lines[$index]
                $quote = [char]0
                $comment = ''
                for ($j = $line.IndexOf(':') + 1; $j -lt $line.Length; $j++) {
                    $c = $line[$j]
                    if ($quote -ne [char]0) {
                        if ($c -eq $quote) {
                            if ($quote -eq "'" -and $j + 1 -lt $line.Length -and $line[$j + 1] -eq "'") { $j++ }
                            elseif ($quote -ne '"' -or $j -eq 0 -or $line[$j - 1] -ne '\') { $quote = [char]0 }
                        }
                    } elseif ($c -in @([char]39, [char]34)) { $quote = $c }
                    elseif ($c -eq '#' -and $j -gt 0 -and [char]::IsWhiteSpace($line[$j - 1])) { $comment = ' ' + $line.Substring($j); break }
                }
                $indent = [regex]::Match($line, '^\s+').Value
                $lines[$index] = "${indent}${key}: $rendered$comment"
            } else { $lines.Insert($end, "  ${key}: $rendered") }
        }
        $updated = $lines -join $newline
        $check = $updated | ConvertFrom-Yaml -Ordered
        foreach ($key in $changes.Keys) {
            if ([string]$check['networkStorage'][$key] -cne $changes[$key].Value) { throw "NAS configuration did not round-trip for networkStorage.$key; no file was written." }
        }
        if ($cmdlet.ShouldProcess($ConfigPath, 'Apply the selected NAS storage coordinates')) {
            $replaced = $false
            foreach ($key in $changes.Keys) {
                if ($changes[$key].Previous) {
                    $replaced = $true
                    $value = if ($changes[$key].Value) { $changes[$key].Value } else { '(blank)' }
                    & $Report "networkStorage.${key}: $($changes[$key].Previous) -> $value"
                } else { & $Detail "networkStorage.${key}: (blank) -> $($changes[$key].Value)" }
            }
            if ($snapshot.Exists) {
                $previousDirectory = Get-YurunaConfigPath -ID test-config -RepoRoot $RepoRoot -Path $snapshot.Path -Previous
                $backupReport = if ($replaced) { $Report } else { $Detail }
                & $backupReport "Previous storage configuration is recoverable in $previousDirectory"
            }
            $null = Set-YurunaConfigDocument -ID test-config -Path $ConfigPath -RepoRoot $RepoRoot -Text $updated `
                -Writer 'setup-storage' -Confirm:$false
            if (Get-Command Clear-TestConfigCache -ErrorAction SilentlyContinue) { Clear-TestConfigCache }
        }
        return $true
    }
}

function Initialize-LabNasCredential {
<#
.SYNOPSIS
    Securely collect real NAS credentials before the run closes its prompt window.
.DESCRIPTION
    Enter reuses a stored credential. Missing credentials never call the vault's
    auto-generation path: only a password the operator supplies can create an
    entry for an existing NAS account. Passwords stay in-process and out of the
    setup log, answer document and child command lines.
#>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][object[]]$Tier,
        [bool]$Unattended = $false,
        [scriptblock]$Report = { param([string]$Message) Write-Information $Message -InformationAction Continue },
        [scriptblock]$Detail = { param([string]$Message) Write-Verbose $Message }
    )
    if ($WhatIfPreference) { return }
    $canPrompt = -not $Unattended -and (Test-YurunaCanPrompt)
    foreach ($user in @($Tier.NetworkUser | Sort-Object -Unique)) {
        if ([string]::IsNullOrWhiteSpace($user)) { throw 'A NAS account is missing from the storage answers.' }
        $existing = [string](Get-YurunaMachineCredential -LogicalUser $user)
        if (-not $canPrompt) {
            if (-not $existing) { throw "No NAS password is stored for '$user'. Run setup interactively to enter the real NAS password, or store it in the host vault before an unattended run." }
            & $Detail "NAS credential for '$user' reused from the host vault."
            continue
        }
        $stored = [bool]$existing
        $existing = $null
        $prompt = "NAS password for '$user'"
        if ($stored) { $prompt += '. To keep the saved password, push Enter.' }
        $secure = Read-Host -Prompt (Format-YurunaPasswordPrompt -Context $prompt) -AsSecureString
        try {
            if (-not $secure -or $secure.Length -eq 0) {
                if ($stored) { & $Detail "NAS credential for '$user' reused from the host vault."; continue }
                throw "No NAS password was supplied for '$user'; the real password is required before this share can be mounted."
            }
            Save-LabNasCredential -User $user -Password $secure -Report $Report -Confirm:$false
        } finally { if ($secure) { $secure.Dispose() } }
    }
}

function Save-LabNasCredential {
<#
.SYNOPSIS
    Store an operator-supplied NAS password under the vault key the mount path
    reads for the account.
.DESCRIPTION
    An account with a users.yml vaultKey keeps it, and one already stored under
    its own name keeps that. A new account is stored as smb.<account> and
    mapped there, which takes it off the vault's auto-generating path for good.
    A password equal to the stored one writes nothing. The previous password
    stays in the vault entry, and the change is reported before it is written.
.PARAMETER Detail
    Receives the report of a password stored where none was. Defaults to
    -Report when a caller passes one, and to the verbose stream otherwise.
.PARAMETER VaultKey
    Store a shared images credential under its authority-scoped vault key.
#>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$User,
        [Parameter(Mandatory)][securestring]$Password,
        [string]$VaultKey,
        [scriptblock]$Report = { param([string]$Message) Write-Information $Message -InformationAction Continue },
        [scriptblock]$Detail
    )
    if (-not $Detail) { $Detail = if ($PSBoundParameters.ContainsKey('Report')) { $Report } else { { param([string]$Message) Write-Verbose $Message } } }
    $existing = if ($VaultKey) { [string](Get-Password -Username $VaultKey -ReadOnly) }
        else { [string](Get-YurunaMachineCredential -LogicalUser $User) }
    $plain = [Net.NetworkCredential]::new('', $Password).Password
    try {
        if ($plain -ceq $existing) { return }
        $mapped = if (-not $VaultKey) { ([string](Get-EffectiveUser -LogicalUser $User).vaultKey).Trim() }
        $key = if ($VaultKey) { $VaultKey } elseif ($mapped) { $mapped } elseif ($existing) { $User } else { "smb.$User" }
        if (-not $PSCmdlet.ShouldProcess("NAS account '$User'", 'Store the operator-supplied password in the host vault')) { return }
        $previous = if ($existing) { '(stored credential)' } else { '(no stored credential)' }
        $changeReport = if ($existing) { $Report } else { $Detail }
        & $changeReport "NAS credential '$User': $previous -> (operator-supplied credential); the vault retains the previous password."
        try {
            Set-Password -Username $key -NewPassword $plain
            if (-not $VaultKey -and -not $mapped -and -not $existing) { [void](Set-UserVaultKey -LogicalUser $User -VaultKey $key -Confirm:$false) }
        } catch { throw "Could not store the NAS credential for '$User'; check the host vault permissions and configuration." }
        & $Report "NAS credential for '$User' stored in the host vault."
    } finally {
        $plain = $null
        $existing = $null
    }
}

function Invoke-LabNasStorage {
<#
.SYNOPSIS
    Establish Linux mount authorization, then verify both independent NAS tiers.
#>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][object[]]$Tier,
        [scriptblock]$Detail = { param([string]$Message) Write-Verbose $Message }
    )
    if (-not $PSCmdlet.ShouldProcess('pool and stash NAS storage', 'Mount and verify both shares')) { return }
    # Both tiers use the same mount shape. The exported normalizer also
    # expands '~' for the OS while the file retains the operator's spelling.
    $mounts = @(foreach ($item in $Tier) {
            [pscustomobject]@{ Item = $item; Mount = Get-YurunaPoolStorageConfig -Config @{ networkStorage = @{
                        poolStorageNetworkPath = $item.NetworkPath; poolStorageSmbAccount = $item.NetworkUser; poolStorageMountPoint = $item.LocalPath
                    } } }
        })
    if ($IsLinux) {
        $sudoers = Set-PoolStorageSudoers -Confirm:$false -NonInteractive -Tier @($mounts.Mount)
        & $Detail "NAS mount authorization: $($sudoers.Action) -- $($sudoers.Message)"
        if ($sudoers.Action -notin @('present', 'installed')) { throw "Linux NAS mount authorization is not ready: $($sudoers.Message)" }
    }
    $failures = [Collections.Generic.List[string]]::new()
    foreach ($entry in $mounts) {
        $item = $entry.Item
        $mount = $entry.Mount
        if (-not (Connect-YurunaPoolStorage -Config $mount -Confirm:$false)) {
            $reason = Get-PoolStorageLastMountError
            if (-not $reason) { $reason = 'the mount attempt recorded no reason; check NAS reachability and the share name' }
            $failures.Add("$($item.Kind) share '$($item.NetworkPath)' at '$($item.LocalPath)': $reason")
        }
    }
    if ($failures.Count -gt 0) { throw ($failures -join '; ') }
}

function Get-LabNasUnresolvedServer {
<#
.SYNOPSIS
    The NAS server names of the tiers' shares that this machine does not
    resolve, one object per name.
.DESCRIPTION
    This machine mounts the shares by name, and the service VMs mount them at
    the address this machine resolves for that name: their builders bake it
    into each seed, and the configuration service sends it again with every NAS
    credential. A lab's NAS names are often hosts-file aliases on the machines
    that already have them, so on a new machine the name can resolve nowhere,
    and every share mount fails, in each service VM too.
.OUTPUTS
    [pscustomobject] Server, the name; Gap, a sentence naming the shares that use it.
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Tier)
    $kinds = [ordered]@{}
    foreach ($item in $Tier) {
        $path = [string]$item.NetworkPath
        if ([string]::IsNullOrWhiteSpace($path)) { continue }
        $server = Get-PoolStorageServerName -NetworkPath $path
        if (-not $server) { continue }
        if (-not $kinds.Contains($server)) { $kinds[$server] = [Collections.Generic.List[string]]::new() }
        $kinds[$server].Add([string]$item.Kind)
    }
    foreach ($server in $kinds.Keys) {
        if (Test-PoolStorageHostResolvable -ServerName $server) { continue }
        [pscustomobject]@{
            Server = $server
            Gap    = "the $($kinds[$server] -join ' and ') share server '$server' does not resolve on this machine, so neither this machine nor the service VMs can reach the share"
        }
    }
}

function Read-LabNasAddress {
<#
.SYNOPSIS
    Ask for the address of each NAS server name this machine does not
    resolve; returns the answers by name, empty when every name resolves.
.DESCRIPTION
    Where nobody can answer, it throws one message naming every such name and
    the hosts-file entry that fixes it.
#>
    [CmdletBinding()]
    [OutputType([Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Tier,
        [bool]$Unattended = $false
    )
    $address = [ordered]@{}
    $unresolved = @(Get-LabNasUnresolvedServer -Tier $Tier)
    if ($unresolved.Count -eq 0) { return $address }
    if ($Unattended -or -not (Test-YurunaCanPrompt)) {
        throw ((@($unresolved | ForEach-Object { $_.Gap }) -join '; ') + '. Map each name to the NAS address in this machine''s hosts file, ' +
            'from an elevated shell: pwsh framework/automation/Set-HostAlias.ps1 -Hostname <name> -IPAddress <NAS address>.')
    }
    foreach ($entry in $unresolved) {
        Write-Information "The NAS name '$($entry.Server)' does not resolve on this machine; its address is written to the hosts file." -InformationAction Continue
        $address[$entry.Server] = Read-LabNasServerAddress -Server $entry.Server
    }
    return $address
}

function Read-LabNasServerAddress {
<#
.SYNOPSIS
    Ask for the IP address of one NAS server name until the answer is one;
    Enter keeps a displayed default.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Server, [string]$Default = '')
    $prompt = "IP address of the NAS '$Server'"
    Assert-YurunaPromptable -Question $prompt
    if ($Default) { $prompt += " [$Default]" }
    while ($true) {
        $typed = ([string](Read-Host -Prompt $prompt)).Trim()
        if (-not $typed) { $typed = $Default }
        $parsed = $null
        # TryParse alone accepts shorthand such as '25' for 0.0.0.25.
        if (($typed -match '^\d{1,3}(\.\d{1,3}){3}$' -or $typed.Contains(':')) -and [Net.IPAddress]::TryParse($typed, [ref]$parsed)) {
            return $parsed.ToString()
        }
        Write-Warning "'$typed' is not an IPv4 or IPv6 address."
    }
}

function Set-LabNasHostAlias {
<#
.SYNOPSIS
    Write a hosts-file alias for each NAS name Read-LabNasAddress answered.
.DESCRIPTION
    A name answered for the first time resolved to nothing before. One asked
    again in the same run replaces the address written for it then, which
    -Previous names. Each line is reported as previous -> new before it is
    written. Set-YurunaHostAlias does the platform's elevation and waits until
    this machine resolves the name that way.
#>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][Collections.IDictionary]$Address,
        [Parameter(Mandatory)][string]$RepoRoot,
        [scriptblock]$Report = { param([string]$Message) Write-Information $Message -InformationAction Continue },
        [Collections.IDictionary]$Previous = @{}
    )
    foreach ($name in @($Address.Keys)) {
        if (-not $PSCmdlet.ShouldProcess("the hosts file entry for '$name'", "Map it to $($Address[$name])")) { continue }
        $before = if ($Previous.Contains($name) -and $Previous[$name]) { $Previous[$name] } else { '(does not resolve)' }
        & $Report "hosts file ${name}: $before -> $($Address[$name])"
        $null = Set-YurunaHostAlias -RepoRoot $RepoRoot -Name @($name) -IPAddress $Address[$name] -Confirm:$false
    }
}

function Get-LabNasConfiguredTier {
<#
.SYNOPSIS
    The tiers test.config.yml names a share for, with their share paths.
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$ConfigPath)
    if (-not (Test-Path -LiteralPath $ConfigPath)) { return }
    # An unreadable file is reported by Get-LabStorageGap.
    try { $config = Get-YurunaConfigContent -ID test-config -Path $ConfigPath -NoCache } catch { return }
    $storage = if ($config -is [Collections.IDictionary] -and $config['networkStorage'] -is [Collections.IDictionary]) { $config['networkStorage'] } else { return }
    foreach ($tier in @(@{ Kind = 'pool'; Prefix = 'poolStorage' }, @{ Kind = 'stash'; Prefix = 'stashStorage' })) {
        $path = [string]$storage["$($tier.Prefix)NetworkPath"]
        if (-not [string]::IsNullOrWhiteSpace($path)) { [pscustomobject]@{ Kind = $tier.Kind; NetworkPath = $path.Trim() } }
    }
}

function Read-LabNasPassword {
<#
.SYNOPSIS
    Ask for an account's NAS password. Enter keeps the password typed for it
    earlier in this run, else the stored one; returns the typed password, or
    nothing when the stored one is kept.
#>
    [CmdletBinding()]
    [OutputType([securestring])]
    param([Parameter(Mandatory)][string]$User, [securestring]$Typed)
    Assert-YurunaPromptable -Question "NAS password for '$User'"
    $stored = (-not $Typed) -and [bool][string](Get-YurunaMachineCredential -LogicalUser $User)
    $prompt = "NAS password for '$User'"
    if ($Typed) { $prompt += '. To keep the password you entered, push Enter.' }
    elseif ($stored) { $prompt += '. To keep the saved password, push Enter.' }
    while ($true) {
        $secure = Read-Host -Prompt (Format-YurunaPasswordPrompt -Context $prompt) -AsSecureString
        if ($secure -and $secure.Length -gt 0) { return $secure }
        if ($secure) { $secure.Dispose() }
        if ($Typed) { return $Typed }
        if ($stored) { return }
        Write-Warning 'A password is required.'
    }
}

function Invoke-LabNasLoginProbe {
<#
.SYNOPSIS
    Mount one NAS share as its account, with the password just typed or else
    the stored one; returns '' when it mounts, else the reason it did not.
.DESCRIPTION
    A share already mounted would answer without a login, so it is unmounted
    first. Throws when this machine cannot mount the share at all, whatever the
    answers: on Linux without cifs-utils or without the sudoers rule for the
    mount, or when the share stays mounted.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Tier, [securestring]$Password, [object[]]$SudoTier)
    $mount = Get-YurunaPoolStorageConfig -Config @{ networkStorage = @{
        poolStorageNetworkPath = $Tier.NetworkPath; poolStorageSmbAccount = $Tier.NetworkUser; poolStorageMountPoint = $Tier.LocalPath
    } }
    if ($IsLinux) {
        if (-not (Test-PoolStorageCifsHelper)) { throw 'This machine cannot mount the NAS shares to test them: cifs-utils is not installed (sudo apt-get install -y cifs-utils). Nothing was started.' }
        $sudoArguments = @{}
        if ($PSBoundParameters.ContainsKey('SudoTier')) { $sudoArguments['Tier'] = $SudoTier }
        $sudoers = Set-PoolStorageSudoers -Confirm:$false @sudoArguments
        if ($sudoers.Action -notin @('present', 'installed')) { throw "This machine cannot mount the NAS shares to test them: $($sudoers.Message) Nothing was started." }
    }
    if ((Test-YurunaPoolStorageMounted -Config $mount) -and -not (Dismount-PoolStoragePoint -MountPoint $mount.LocalPath)) {
        throw "The $($Tier.Kind) share is mounted at $($mount.LocalPath) and could not be unmounted to test this login; unmount it and run again. Nothing was started."
    }
    if (Connect-YurunaPoolStorage -Config $mount -SecurePassword $Password -Confirm:$false) { return '' }
    $reason = Get-PoolStorageLastMountError
    if (-not $reason) { $reason = 'the mount attempt recorded no reason; check that the NAS is reachable and the share name is right' }
    return $reason
}

function Get-LabNasParentDefault {
<#
.SYNOPSIS
    Infer the parent from a configured tier's complete SMB path.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Kind,
        [string]$NetworkPath,
        [string]$ExistingLabFolder
    )
    if (-not $NetworkPath) { return "//y$Kind-nas/work" }
    $path = (Get-PoolStorageUncPath -Path $NetworkPath -Style unix).TrimEnd('/')
    $knownSuffix = "/$ExistingLabFolder/yuruna.$Kind"
    if ($ExistingLabFolder -and $path.EndsWith($knownSuffix, [StringComparison]::OrdinalIgnoreCase)) {
        return $path.Substring(0, $path.Length - $knownSuffix.Length)
    } else {
        $parts = $path.TrimStart('/').Split('/')
        if ($parts.Count -gt 2) { return $path.Substring(0, $path.LastIndexOf('/')) }
    }
    return $path
}

function Read-LabNasTier {
<#
.SYNOPSIS
    Ask for one NAS share, its account and its password, and test them at once
    by mounting the share; returns the tier once it mounts.
.DESCRIPTION
    A share name this machine does not resolve is asked for as an address and
    written to the hosts file before the test. The share settings are written
    to test.config.yml first too, because the mount takes its mount point, and
    on Linux its sudoers rule, from there. The password is tried before it is
    stored and stored only once the share mounts with it, so a password the NAS
    refused never reaches the vault.

    When the share does not mount, the reason is shown and every value is asked
    again, each showing what was typed, so a typo in any of them can be fixed:
    Enter keeps a value, the password included, and an address asked in this
    run is asked again. A mount point derived from a mistyped server name
    follows the corrected name, since the defaults come from the configuration
    read before the first question.
.PARAMETER Typed
    Account name to the password typed for it in this run, shared across the
    tiers, so two tiers on one account ask for its password once.
.PARAMETER Address
    NAS name to the address written to the hosts file in this run.
.PARAMETER Redefine
    Release the previously configured share, if mounted, before replacing its
    settings and testing the login. A busy mount keeps its configuration.
.PARAMETER LabFolder
    Ask for the NAS parent, then prepare and verify its namespaced storage tier.
    Offer to copy the previous tier when its directory is available.
    The caller records the settings together once both tiers are ready.
    A temporary mount that a check could not release is named instead of the
    answers, and the next check releases it first; while it stays, that check
    names it again and checks nothing. A directory an earlier check in this
    run made is not reported as shared with other labs, and data it copied
    is not offered again.
.PARAMETER PreparedTier
    The other tier whose account is already known during namespace setup.
.PARAMETER AnswersOnly
    Read the initial login without touching the share.
.PARAMETER InitialAnswer
    Try the previously collected login first, then ask again if it fails.
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('pool', 'stash')][string]$Kind,
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$HostPlatform,
        [Parameter(Mandatory)][AllowEmptyCollection()][Collections.IDictionary]$Typed,
        [Parameter(Mandatory)][AllowEmptyCollection()][Collections.IDictionary]$Address,
        [switch]$Redefine,
        [string]$LabFolder,
        [pscustomobject]$PreparedTier,
        [switch]$AnswersOnly,
        [pscustomobject]$InitialAnswer
    )
    $existing = Get-YurunaConfigContent -ID test-config -Path $ConfigPath -NoCache
    $current = @(Resolve-LabNasStorageTier -Config $existing -HostPlatform $HostPlatform) | Where-Object Kind -eq $Kind
    $previousMount = if (($Redefine -or $LabFolder) -and $existing) {
        if ($Kind -eq 'pool') { Get-YurunaPoolStorageConfig -Config $existing }
        else { Get-YurunaStashStorageConfig -Config $existing }
    }
    $share = if ($current.NetworkPath) { $current.NetworkPath } elseif ($Kind -eq 'pool') { '//ypool-nas/work/yuruna.pool' } else { '//ystash-nas/work/yuruna.stash' }
    $pathQuestion = "NAS share for the $Kind"
    $pathDefault = $share
    if ($LabFolder) {
        $pathQuestion = "NAS parent directory for the $Kind"
        $pathDefault = Get-LabNasParentDefault -Kind $Kind -NetworkPath $current.NetworkPath -ExistingLabFolder $existing.networkStorage.labFolder
    }
    $user = if ($current.NetworkUser) { $current.NetworkUser } else { "yuruna-$Kind" }
    $accountQuestion = if ($Kind -eq 'pool') { 'Pool NAS account' } else { 'Stash NAS account' }
    # A check that fails after it creates or fills the directory leaves it in
    # place, so the next check finds it existing although this run made it.
    $createdHere = @{}
    $copiedHere = @{}
    # Temporary mounts a check could not release. The next check releases
    # them first, once the operator has had the chance to close what holds them.
    $unreleased = [Collections.Generic.List[object]]::new()
    for ($attempt = 1; ; $attempt++) {
        if ($attempt -eq 1 -and $InitialAnswer) {
            $pathDefault = $InitialAnswer.PathDefault
            $share = $InitialAnswer.NetworkPath
            $user = $InitialAnswer.NetworkUser
            $password = $Typed[$user]
        } else {
            $pathDefault = Read-LabStorageText -Question $pathQuestion -Default $pathDefault
            $share = $pathDefault
            if ($LabFolder) {
                $parent = (Get-PoolStorageUncPath -Path $pathDefault -Style unix).TrimEnd('/')
                if ($pathDefault -notmatch '^(?://|\\\\)' -or $parent -notmatch '^//[^/@]+/[^/]+(?:/|$)' -or $parent -match '(?:^|/)\.{1,2}(?:/|$)') {
                    Write-Warning 'Enter an SMB share or a directory within a share, such as //ypool-nas/work.'
                    continue
                }
                $share = "$parent/$LabFolder/yuruna.$Kind"
            }
            $user = Read-LabStorageText -Question $accountQuestion -Default $user
            # Both tiers must be tested with the same credential when they use one account.
            $password = if ($LabFolder -and $PreparedTier -and $PreparedTier.NetworkUser -eq $user) { $Typed[$user] }
                else { Read-LabNasPassword -User $user -Typed $Typed[$user] }
            if ($password -and -not [object]::ReferenceEquals($password, $Typed[$user])) {
                if ($Typed[$user]) { $Typed[$user].Dispose() }
                $Typed[$user] = $password
            }
        }
        $answer = if ($Kind -eq 'pool') { @{ NetworkPath = $share; NetworkUser = $user } } else { @{ StashNetworkPath = $share; StashNetworkUser = $user } }
        $resolved = @(Resolve-LabNasStorageTier -Config $existing -HostPlatform $HostPlatform -PreparedTier $PreparedTier @answer)
        $tier = $resolved | Where-Object Kind -eq $Kind
        if ($AnswersOnly) {
            $tier | Add-Member -NotePropertyName PathDefault -NotePropertyValue $pathDefault
            return $tier
        }
        $server = Get-PoolStorageServerName -NetworkPath $share
        if ($server) {
            $askAgain = $attempt -gt 1 -and $Address.Contains($server)
            if ($askAgain -or -not (Test-PoolStorageHostResolvable -ServerName $server)) {
                if (-not $askAgain) { Write-Information "The NAS name '$server' does not resolve on this machine; its address is written to the hosts file." -InformationAction Continue }
                $previous = if ($Address.Contains($server)) { [string]$Address[$server] } else { '' }
                $typedAddress = Read-LabNasServerAddress -Server $server -Default $previous
                if ($typedAddress -cne $previous) {
                    Set-LabNasHostAlias -Address @{ $server = $typedAddress } -Previous @{ $server = $previous } -RepoRoot $RepoRoot -Confirm:$false
                    $Address[$server] = $typedAddress
                }
            }
        }
        # The new share can differ from the one already holding this mount
        # point. Release only the previous share and let any open files finish.
        $releaseFailed = $false
        if ($LabFolder) {
            $mount = Get-YurunaPoolStorageConfig -Config @{ networkStorage = @{
                poolStorageNetworkPath = $tier.NetworkPath; poolStorageSmbAccount = $tier.NetworkUser; poolStorageMountPoint = $tier.LocalPath
            } }
            # The other tier mounts at its own point once both are verified, so
            # a temporary mount must not take it.
            $reserved = @($resolved | Where-Object Kind -ne $Kind | ForEach-Object { $_.LocalPath } | Where-Object { $_ })
            # The operator may have released a mount by hand, and releasing it
            # again would then fail, so the mount table says whether it stays.
            # A mount point that is a folder rather than a drive letter is
            # removed with its mount.
            $failure = ''
            foreach ($held in @($unreleased)) {
                try {
                    if (Test-PoolStorageMountEntry -Config $held) { Dismount-PoolStorageLabMount -Config $held }
                    if ($held.LocalPath -notmatch '^[A-Za-z]:[\\/]*$' -and [IO.Directory]::Exists($held.LocalPath)) { [IO.Directory]::Delete($held.LocalPath) }
                    [void]$unreleased.Remove($held)
                } catch { $failure = "$failure $($_.Exception.Message)".Trim() }
            }
            $releaseFailed = $unreleased.Count -gt 0
            if (-not $releaseFailed) {
                # Data an earlier check copied here is not offered again.
                $copyFrom = if (-not $copiedHere[$share]) { $previousMount }
                $result = Initialize-PoolStorageTargetFolder -Config $mount -SecurePassword $password `
                    -PreviousConfig $copyFrom -ReservedLocalPath $reserved -ProvisionLabFolder -Confirm:$false
                if ($result.created) { $createdHere[$share] = $true }
                if ($result.copied) { $copiedHere[$share] = $true }
                if ($result.ok) {
                    $previousPath = if ($previousMount) { (Get-PoolStorageUncPath -Path $previousMount.NetworkPath -Style unix).TrimEnd('/') }
                    if (-not $createdHere[$share] -and $previousPath -ne $share) {
                        Write-Warning "The $Kind folder '$share' already exists. Other labs that use this LabFolder and NAS parent share its data."
                    }
                    return $tier
                }
                if ($result.stage -eq 'tag') { throw $result.error }
                if ($result.stage -eq 'copy') { throw "Could not copy the previous $Kind data to '$share'. $($result.error)" }
                $failure = $result.error
                $releaseFailed = $result.stage -eq 'unmount'
                foreach ($held in $result.unreleased) { $unreleased.Add($held) }
                # Until those mounts are released, no other check runs, so a
                # release failure names this check even if the answers change.
                $heldShare = $share
                $heldUser = $user
            }
        } else {
            if ($previousMount -and (Test-PoolStorageMountEntry -Config $previousMount)) {
                $released = Dismount-PoolStorageShare -MountPoint $previousMount.LocalPath
                if (-not $released.Ok) {
                    throw "Could not release the $Kind share at $($previousMount.LocalPath). Close any files on that share and try again. $($released.Detail)"
                }
            }
            [void](Set-LabNasStorageConfig -ConfigPath $ConfigPath -RepoRoot $RepoRoot -Tier @($tier) -Confirm:$false)
            # The sudoers rule grants every configured tier, not only the one tested.
            $saved = Get-YurunaConfigContent -ID test-config -Path $ConfigPath -NoCache
            if (-not $saved) { $saved = @{} }
            $sudoTier = @((Get-YurunaPoolStorageConfig -Config $saved), (Get-YurunaStashStorageConfig -Config $saved) | Where-Object { $_ })
            $failure = Invoke-LabNasLoginProbe -Tier $tier -Password $password -SudoTier $sudoTier
            if (-not $failure) {
                if ($password) { Save-LabNasCredential -User $user -Password $password -Confirm:$false }
                return $tier
            }
        }
        if ($releaseFailed) {
            # A release failure says nothing about the answers: something on
            # this machine still holds the temporary mount.
            Write-Warning "Checking the $Kind share '$heldShare' as '$heldUser' left a temporary mount that could not be released: $failure"
            Write-Information 'Close any program that uses that mount, then press Enter at each question to check the share again.' -InformationAction Continue
        } else {
            Write-Warning "The $Kind share '$share' did not mount as '$user': $failure"
            Write-Information 'Check each value and correct any typo; Enter keeps the value shown, and the password just entered.' -InformationAction Continue
        }
    }
}

function Get-LabServiceShareTable {
<#
.SYNOPSIS
    The lab services whose VM mounts a NAS share: the share's kind, the
    guest account and mount point, and the script that rebuilds the VM.
.DESCRIPTION
    ShareRoute names the daemon route that reports the share, for a service
    whose guest cannot be read over SSH: the stash service owns the guest's
    SSH port and takes only uploads there.
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()]$Images)
    [pscustomobject]@{ Area = 'stash-service'; Kind = 'stash'; GuestKey = 'guest.stash-service'; User = 'stash-admin'; MountPoint = '/mnt/ystash-nas'; StartScript = 'Start-StashVM.ps1'; ShareRoute = '/api/share' }
    [pscustomobject]@{ Area = 'pool-control-service'; Kind = 'pool'; GuestKey = 'guest.pool-control-service'; User = 'pool-control-service-admin'; MountPoint = '/mnt/yuruna-pool'; StartScript = 'Start-PoolControlVM.ps1'; ShareRoute = '' }
    [pscustomobject]@{ Area = 'download-agent-service'; Kind = 'pool'; GuestKey = 'guest.download-agent-service'; User = 'download-agent-service-admin'; MountPoint = '/mnt/yuruna-pool'; StartScript = 'Start-DownloadAgentVM.ps1'; ShareRoute = '' }
    if ($Images) {
        [pscustomobject]@{ Area = 'download-agent-service'; Kind = 'images'; GuestKey = 'guest.download-agent-service'; User = 'download-agent-service-admin'; MountPoint = '/mnt/yuruna-images'; StartScript = 'Start-DownloadAgentVM.ps1'; ShareRoute = ''
            ExpectedSource = (Get-PoolStorageUncPath -Path $Images.NetworkPath -Style unix).TrimEnd('/') }
    }
}

function Get-LabServiceShareCause {
<#
.SYNOPSIS
    Why a service guest has not mounted its share, read from the lines the
    guest logged: the cause and the line that shows it.
.DESCRIPTION
    The guest fetches the NAS password from this machine's configuration service
    before it mounts, so a failed fetch is the cause even when the mount
    then printed an error of its own. Mount errors are matched by errno, in
    mount.cifs's "mount error(13)" form and the kernel's "= -13" form. A
    guest whose share moved released it after the mount errors that may still
    be in its log, so the release is the cause.
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowEmptyCollection()][string[]]$Evidence = @())
    $rules = @(
        @{ Cause = 'share-moved'; Pattern = 'yuruna-nas-credential: .*is set up for .*rebuild this VM' },
        @{ Cause = 'config-service-unreachable'; Pattern = 'yuruna-nas-credential: .*did not answer' },
        @{ Cause = 'credential-unavailable'; Pattern = 'yuruna-nas-credential: .*returned no usable credential' },
        @{ Cause = 'seed-incomplete'; Pattern = 'yuruna-nas-credential: .*(no host address in|mutual-TLS material)' },
        @{ Cause = 'login-refused'; Pattern = 'error\(13\)|= -13\b|STATUS_LOGON_FAILURE' },
        @{ Cause = 'share-missing'; Pattern = 'error\(2\)|= -2\b|BAD_NETWORK_NAME' },
        @{ Cause = 'nas-unreachable'; Pattern = 'error\((101|110|111|112|113|115)\)|= -(101|110|111|112|113|115)\b|could not resolve' }
    )
    foreach ($rule in $rules) {
        $line = @($Evidence | Where-Object { $_ -match $rule.Pattern }) | Select-Object -Last 1
        if ($line) { return [pscustomobject]@{ Cause = $rule.Cause; Line = ([string]$line).Trim() } }
    }
    $last = @($Evidence | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) | Select-Object -Last 1
    return [pscustomobject]@{ Cause = 'unrecognized'; Line = $(if ($last) { ([string]$last).Trim() } else { '' }) }
}

function Get-LabServiceShareState {
<#
.SYNOPSIS
    Whether a service guest has its share mounted, with the cause the
    guest's own log gives when it has not.
.DESCRIPTION
    Mounted is $true or $false, or $null when the guest could not be read.
    A service with a ShareRoute is asked over HTTP and gives no cause; its
    Unreported is $true when an initial check confirms a healthy daemon
    without that route. Pool services are read over SSH.
.PARAMETER Address
    The guest's address for SSH; empty leaves the lookup to Invoke-GuestSsh.
.PARAMETER BaseUrl
    The base URL the service's marker advertises, for a service with a
    ShareRoute.
.PARAMETER CheckLegacyRoute
    Check the daemon health route before accepting that its share route is
    unavailable in an older build. A 404 alone could be a different server.
.PARAMETER UseGuestAgent
    Read the UTM guest's mount table and diagnostic logs without using its
    network. The stash service's SSH port accepts uploads only.
.PARAMETER Refresh
    Run the guest's NAS credential refresh first. It fetches the credential
    again, mounts the share the guest's fstab names, and runs the service's
    bring-up again so the service starts using the share.
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Service,
        [Parameter(Mandatory)][string]$VMName,
        [AllowEmptyString()][string]$Address = '',
        [AllowEmptyString()][string]$BaseUrl = '',
        [switch]$CheckLegacyRoute,
        [switch]$UseGuestAgent,
        [switch]$Refresh
    )
    if ($Service.ShareRoute -and -not $UseGuestAgent) {
        $mounted = $null
        $unreported = $false
        $cause = $null
        $failure = ''
        if ($BaseUrl) {
            $endpoint = $BaseUrl.TrimEnd('/')
            try {
                $response = Invoke-WebRequest -Uri ($endpoint + $Service.ShareRoute) -Method Get -NoProxy -UseBasicParsing `
                    -TimeoutSec 15 -MaximumRedirection 0 -SkipHttpErrorCheck -ErrorAction Stop -Verbose:$false
                $status = [int]$response.StatusCode
                if ($status -ne 200) {
                    $failure = "HTTP $status"
                    if ($status -eq 404 -and $CheckLegacyRoute) {
                        $health = Invoke-WebRequest -Uri "$endpoint/healthz" -Method Get -NoProxy -UseBasicParsing `
                            -TimeoutSec 3 -MaximumRedirection 0 -SkipHttpErrorCheck -ErrorAction Stop -Verbose:$false
                        $unreported = [int]$health.StatusCode -eq 200 -and ([string]$health.Content).Trim() -ceq 'ok'
                    }
                } else {
                    $report = [string]$response.Content | ConvertFrom-Json -AsHashtable -NoEnumerate -ErrorAction Stop
                    if ($report -is [System.Collections.IDictionary] -and $report['mounted'] -is [bool]) { $mounted = $report['mounted'] }
                    else { $failure = 'the response did not contain a Boolean mount status' }
                }
            } catch {
                $failure = $_.Exception.Message
                Write-Verbose "Reading the share of '$VMName' from $BaseUrl failed: $failure"
            }
        }
        if ($mounted -eq $false) { $cause = [pscustomobject]@{ Cause = 'guest-unreadable'; Line = 'its daemon reports its folder on the VM''s own disk' } }
        return [pscustomobject]@{ Mounted = $mounted; Evidence = @(); Cause = $cause; Unreported = $unreported; Failure = $failure }
    }
    $mount = "'" + $Service.MountPoint.Replace("'", "'\''") + "'"
    $script = [Collections.Generic.List[string]]::new()
    if ($Refresh) { $script.Add('sudo -n systemctl start yuruna-nas-credential-refresh.service >/dev/null 2>&1') }
    $mountTypes = if ($UseGuestAgent) { ' --types cifs,smb3' } else { '' }
    if ($Service.ExpectedSource) {
        $expected = "'" + $Service.ExpectedSource.Replace("'", "'\''") + "'"
        $script.Add("source=`$(findmnt --nocanonicalize --mountpoint $mount --types cifs,smb3 --nofsroot --noheadings --output SOURCE)")
        $script.Add("if [ `"`$source`" = $expected ] && timeout 5 stat -f $mount >/dev/null 2>&1; then echo 'yuruna-share: mounted'; exit 0; fi")
    } else {
        $script.Add("if findmnt --nocanonicalize --mountpoint $mount$mountTypes --noheadings >/dev/null 2>&1; then echo 'yuruna-share: mounted'; exit 0; fi")
    }
    $script.Add("echo 'yuruna-share: not mounted'")
    $script.Add("sudo -n dmesg 2>/dev/null | grep -i 'cifs' | tail -n 5")
    $script.Add("sudo -n journalctl -b --no-pager -o cat 2>/dev/null | grep -E 'yuruna-nas-credential|mount error' | tail -n 5")
    $script.Add("sudo -n grep -hE 'yuruna-nas-credential|mount error|NAS mount failed' /var/log/cloud-init-output.log 2>/dev/null | tail -n 5")
    $output = ''
    $failure = ''
    if ($UseGuestAgent) {
        # utmctl may report an Apple Events error without a useful exit code.
        # Only complete output from the guest command can verify a mount.
        $timeout = if ($Refresh) { 600 } else { 10 }
        try {
            $result = Invoke-UtmctlProbe -Arguments @('exec', $VMName, '--cmd', '/bin/sh', '-c', ($script -join "`n")) `
                -TimeoutSeconds $timeout -Quiet
            if ((Test-BoundedNativeResultComplete -Result $result) -and $result.ExitCode -eq 0) { $output = [string]$result.StdOut }
            $failure = if ($result.TimedOut) { 'the guest command timed out' } else { ([string]$result.StdErr).Trim() }
        } catch { $failure = $_.Exception.Message }
        if (-not $failure) { $failure = 'the guest command returned no mount status' }
    } else {
        $route = if ($Address) { @{ ResolvedAddress = $Address } } else { @{} }
        # The refresh runs the service's bring-up again, which builds its daemon.
        try {
            $result = Invoke-GuestSsh -VMName $VMName -GuestKey $Service.GuestKey -User $Service.User -Command ($script -join "`n") -TimeoutSeconds 900 @route
            if ($result) { $output = [string]$result.output }
        } catch { Write-Verbose "Reading the share of '$VMName' over SSH failed: $($_.Exception.Message)" }
    }
    $mounted = if ($output -match '(?m)^yuruna-share: mounted\s*$') { $true }
               elseif ($output -match '(?m)^yuruna-share: not mounted\s*$') { $false }
               else { $null }
    $evidence = @(($output -split "`r?`n") | Where-Object { $_ -and $_ -notmatch '^yuruna-share: ' })
    $cause = if ($mounted -eq $false) { Get-LabServiceShareCause -Evidence $evidence } else { $null }
    if ($null -ne $mounted) { $failure = '' }
    return [pscustomobject]@{ Mounted = $mounted; Evidence = $evidence; Cause = $cause; Unreported = $false; Failure = $failure }
}

function Get-LabStashShareUrl {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$VMName)

    if (-not $VMName) { return '' }
    $found = try { [string](Get-GuestAddress -VMName $VMName) } catch { '' }
    $parsed = $null
    if ($found -ne $VMName -and [Net.IPAddress]::TryParse($found, [ref]$parsed)) { return "http://$(Format-IPUrlHost $found)" }
    return ''
}

function Invoke-LabStashShareRecheck {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Entry)

    # A transient connect failure warrants another request on the same route.
    # If it still fails, the host driver can find a guest whose lease changed.
    $baseUrl = $Entry.BaseUrl
    $state = $Entry.State
    $missingAtStart = $state.Mounted -eq $false
    for ($attempt = 0; $attempt -lt 2; $attempt++) {
        Start-Sleep -Seconds 2
        if (-not $baseUrl -or ($attempt -gt 0 -and $null -eq $state.Mounted)) {
            $found = Get-LabStashShareUrl -VMName $Entry.VMName
            if ($found) { $baseUrl = $found }
        }
        if (-not $baseUrl) { continue }
        $state = Get-LabServiceShareState -Service $Entry.Service -VMName $Entry.VMName -BaseUrl $baseUrl
        # Preserve a confirmed missing mount if the guest goes silent during
        # recovery, even when a later response returns 404.
        if ($null -ne $state.Mounted -or $null -eq $Entry.State.Mounted) {
            $Entry.State = $state
            $Entry.BaseUrl = $baseUrl
        }
        if ($state.Mounted -eq $true) { return }
        if ($state.Mounted -eq $false -and -not $missingAtStart) { return }
    }
}

function Get-LabServiceShareAdvice {
<#
.SYNOPSIS
    What fixes a service guest's unmounted share, for the cause its log gave.
.PARAMETER LocalLabFolder
    The LabFolder of local lab storage (labStorageRoot). Its shares are
    repaired by the script that made them, not by the lab start's questions.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Cause,
        [Parameter(Mandatory)][string]$RebuildCommand,
        [AllowEmptyString()][string]$Share = '',
        [AllowEmptyString()][string]$User = '',
        [int]$ConfigPort = 8443,
        [AllowEmptyString()][string]$LocalLabFolder = ''
    )
    $start = 'pwsh operate/lab/Start-Syzygy.ps1 from a terminal'
    if ($LocalLabFolder -and $Cause -in @('login-refused', 'share-missing')) {
        $repair = "Repair it with: pwsh operate/lab/New-LocalLabStorage.ps1 -LabFolder $LocalLabFolder"
        if ($Cause -eq 'login-refused') { return "This machine's lab storage refused the account '$User' for $Share. $repair" }
        return "This machine's lab storage has no share $Share that '$User' can open. $repair"
    }
    switch ($Cause) {
        'config-service-unreachable' { return "The guest could not reach this machine's configuration service on TCP port $ConfigPort, which hands it the NAS password. Let the service VMs reach that port through this machine's firewall. A VM built before the service's certificate authority last changed cannot verify it; rebuild it: $RebuildCommand" }
        'guest-unreadable' { return "Its log cannot be read from here, because its daemon owns the VM's SSH port. On the VM's console, sudo journalctl -b | grep -E 'yuruna-nas-credential|mount error' shows the cause." }
        'credential-unavailable' { return "This machine's configuration service had no password to hand out for '$User'. Run $start to store it; the run tests it before it stores it." }
        'seed-incomplete' { return "The guest has no address or certificate for this machine's configuration service. Rebuild it: $RebuildCommand" }
        'share-moved' { return "The guest was built for a share the configuration no longer names, and it released that share. Only a rebuild sets it up for $Share. Rebuild it: $RebuildCommand" }
        'login-refused' { return "The NAS refused the account '$User' for $Share. Run $start to correct the account or its password; the run tests them before it stores them." }
        'share-missing' { return "The NAS has no share $Share that '$User' can open. Create it, or run $start to correct the share name." }
        'nas-unreachable' { return "The guest cannot reach the NAS that holds $Share. Check that the NAS is on and that the service VMs' network reaches it." }
        default { return 'The guest logged no mount error this check recognizes; its lines are shown above.' }
    }
}

function Import-LabServiceCheckDependency {
<#
.SYNOPSIS
    Load the modules the service storage check calls: SSH into the guests,
    the service markers and the configuration service start, besides those the NAS
    questions call.
#>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$RepoRoot)
    Import-LabStorageDependency -RepoRoot $RepoRoot
    $modules = Join-Path $RepoRoot 'framework/runner/modules'
    foreach ($name in @('Test.YurunaDirectory.psm1', 'Test.Prelude.psm1', 'Test.Ssh.psm1', 'Test.ExtensionService.psm1')) {
        Import-Module (Join-Path $modules $name) -Global -DisableNameChecking -Verbose:$false
    }
    if (-not $env:YURUNA_RUNTIME_DIR) { $null = Initialize-YurunaRuntimeDir }
}

function Confirm-LabServiceStorage {
<#
.SYNOPSIS
    Check that every started Syzygy service VM mounted its NAS share, repair
    what this machine can, and name the fix for the rest; $true when every
    share is mounted.
.DESCRIPTION
    A service VM that cannot mount its share still starts and answers, so its
    start reports it ready while the service does nothing useful: the pool
    control has no configuration store and the download agent serves no pool.
    This reads each guest over SSH: whether the share is mounted and, when it
    is not, the cause its credential fetch and mount logged. The stash service
    owns its guest's SSH port, so the stash is asked over HTTP instead, which
    tells whether its share is mounted but not why.

    In a run that can ask, a share the NAS refused or does not have is asked
    again, and the answers are tested on this machine before they are stored.
    Under a NAS lab's LabFolder only the NAS parent is asked
    (Initialize-LabNasNamespace), so the share stays
    <parent>/<LabFolder>/yuruna.<kind>; without a LabFolder the share itself
    is asked (Read-LabNasTier). Local lab storage (labStorageRoot) is not
    asked again: the warning names New-LocalLabStorage.ps1, which repairs it.
    A guest takes its share path from its seed, so keeping the parent repairs
    the guests in this run through their credential refresh, while a changed
    parent reaches them only when the next lab start rebuilds them.
    When a credential changed, or the configuration service had none
    to hand out, the configuration service is restarted so it serves the current one.
    When a guest could not reach it, or the stash has no share, it is ensured,
    which replaces an instance a guest seeded now cannot verify. Each guest
    read over SSH without its share then runs its credential refresh, which
    mounts the share and runs the service's bring-up again, and is checked
    again. The stash HTTP check retries transient failures and looks up the
    guest again if the first route stays unavailable. When the daemon confirms
    a missing mount, the check ensures the configuration service and polls the daemon
    again. On macOS, UTM's guest agent can verify and refresh the stash mount
    even when its HTTP route is unavailable.
.PARAMETER SkipCredentialPrompt
    Keep the share and account settings the operator accepted. Check and report
    mount failures and attempt repairs that require no new answers.
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$HostPlatform,
        [switch]$SkipCredentialPrompt
    )
    Import-LabServiceCheckDependency -RepoRoot $RepoRoot
    $configPath = Get-YurunaConfigPath -ID test-config -RepoRoot $RepoRoot
    $initialConfig = Get-YurunaConfigContent -ID test-config -Path $configPath -NoCache
    $images = if ($initialConfig.networkStorage.imageStorageNetworkPath) {
        try { Get-ImageStorageConfig -Config $initialConfig }
        catch { Write-Warning $_.Exception.Message }
    }
    $checked = [Collections.Generic.List[object]]::new()
    foreach ($service in @(Get-LabServiceShareTable -Images $images)) {
        $marker = Read-ExtensionServiceMarker -Area $service.Area
        # A service its start did not advertise was reported by that start.
        if (-not $marker -or ($null -ne $marker.active -and -not [bool]$marker.active)) { Write-Verbose "$($service.Area) is not running; its start reported why."; continue }
        if ([string]$marker.hostingMode -eq 'host-process') { Write-Verbose "$($service.Area) runs as a process of this machine, with no VM share."; continue }
        $vmName = [string]$marker.vmName
        $baseUrl = try { [string](Get-ExtensionServiceMarkerBaseUrl -Marker $marker -Area $service.Area) } catch { '' }
        # A marker withholds the URL of a VM off the pool's network (a host-only
        # or NAT network), which this machine still reaches at the VM's address.
        if ($service.ShareRoute -and -not $baseUrl) { $baseUrl = Get-LabStashShareUrl -VMName $vmName }
        # A base URL with a port of its own is a forward through this machine
        # (UTM shared networking), not the guest's address.
        $address = ''
        $uri = $null
        if ($baseUrl -and [uri]::TryCreate($baseUrl, [UriKind]::Absolute, [ref]$uri) -and $uri.IsDefaultPort) { $address = $uri.Host }
        $rebuild = "pwsh operate/service/$($service.StartScript) -ForceRebuild"
        if (Test-YurunaSyzygyServiceVMName -VMName $vmName) { $rebuild += " -VMName $vmName" }
        $checked.Add([pscustomobject]@{ Service = $service; VMName = $vmName; Address = $address; BaseUrl = $baseUrl; RebuildCommand = $rebuild
                UsesGuestAgent = $false; AgentFailure = ''
                State = (Get-LabServiceShareState -Service $service -VMName $vmName -Address $address -BaseUrl $baseUrl -CheckLegacyRoute) })
    }
    $unreported = @($checked | Where-Object { $_.State.Unreported })
    foreach ($entry in $unreported) {
        Write-Warning "Could not check the $($entry.Service.Kind) share of '$($entry.VMName)' ($($entry.Service.Area)): its daemon does not report it. Rebuild the VM to get one that does: $($entry.RebuildCommand)"
    }
    foreach ($entry in $checked) {
        if ((-not $entry.Service.ShareRoute -and -not $entry.Service.ExpectedSource) -or $entry.State.Unreported -or $entry.State.Mounted -eq $true) { continue }
        if ($entry.Service.ShareRoute -and $null -eq $entry.State.Mounted) {
            Write-Verbose "Retrying the $($entry.Service.Kind) share check for '$($entry.VMName)'."
            Invoke-LabStashShareRecheck -Entry $entry
        }
        if ($entry.State.Mounted -ne $true -and $HostPlatform -eq 'host.macos.utm' -and $entry.VMName -match '^[a-zA-Z0-9][a-zA-Z0-9._-]*$' -and
            (Get-Command Invoke-UtmctlProbe -ErrorAction SilentlyContinue)) {
            $viaAgent = Get-LabServiceShareState -Service $entry.Service -VMName $entry.VMName -UseGuestAgent
            if ($null -eq $viaAgent.Mounted) {
                $entry.AgentFailure = $viaAgent.Failure
            } else {
                $entry.UsesGuestAgent = $true
                $entry.State = $viaAgent
                if ($viaAgent.Mounted) {
                    Write-Information "Verified the $($entry.Service.Kind) mount in '$($entry.VMName)' through the UTM guest agent." -InformationAction Continue
                }
            }
        }
    }
    $everyMounted = 'Every service VM has its NAS share mounted.'
    $failed = @($checked | Where-Object { $_.State.Mounted -ne $true -and -not $_.State.Unreported })
    if ($failed.Count -eq 0) {
        if ($checked.Count -gt 0 -and $unreported.Count -eq 0) { Write-Information $everyMounted -InformationAction Continue }
        return $true
    }
    $restart = [bool]@($failed | Where-Object { $_.State.Cause.Cause -eq 'credential-unavailable' }).Count
    $reask = @($failed | Where-Object { $_.State.Cause.Cause -in @('login-refused', 'share-missing') } | ForEach-Object { $_.Service.Kind } | Sort-Object -Unique)
    if ($reask.Count -gt 0 -and -not $SkipCredentialPrompt -and (Test-YurunaCanPrompt)) {
        $current = Get-YurunaConfigContent -ID test-config -Path $configPath -NoCache
        $storage = if ($current -is [Collections.IDictionary] -and $current['networkStorage'] -is [Collections.IDictionary]) { $current['networkStorage'] } else { @{} }
        # A lab with a LabFolder keeps both shares under it. A NAS lab asks
        # only for the NAS parent again, as in its first setup. Local lab
        # storage (labStorageRoot) is repaired by the script that made it, so
        # nothing is asked. A lab without a LabFolder asks for the share.
        $labFolder = ([string]$storage['labFolder']).Trim()
        $localStorage = $labFolder -and -not [string]::IsNullOrWhiteSpace([string]$storage['labStorageRoot'])
        $typed = @{}
        $addresses = [ordered]@{}
        try {
            foreach ($kind in $reask) {
                $why = @($failed | Where-Object { $_.Service.Kind -eq $kind -and $_.State.Cause })[0].State.Cause.Line
                Write-Warning "The service VMs could not mount the $kind share: $why"
                if ($localStorage) {
                    Write-Warning "The $kind share is on this machine's lab storage, so it is not asked again. Repair it with: pwsh operate/lab/New-LocalLabStorage.ps1 -LabFolder $labFolder"
                    continue
                }
                Write-Information "Check the $kind share values; they are tested on this machine before they are stored." -InformationAction Continue
                if ($kind -eq 'images') {
                    $null = Initialize-LabImageStorage -ConfigPath $configPath -RepoRoot $RepoRoot -HostPlatform $HostPlatform -Redefine -Confirm:$false
                    continue
                }
                if (-not $labFolder) { [void](Read-LabNasTier -Kind $kind -ConfigPath $configPath -RepoRoot $RepoRoot -HostPlatform $HostPlatform -Typed $typed -Address $addresses) }
            }
        } finally {
            foreach ($secure in @($typed.Values)) { $secure.Dispose() }
        }
        if (-not $localStorage) {
            $labTiers = @($reask | Where-Object { $_ -ne 'images' })
            if ($labFolder -and $labTiers.Count) { $null = Initialize-LabNasNamespace -ConfigPath $configPath -RepoRoot $RepoRoot -HostPlatform $HostPlatform -LabFolder $labFolder -Kind $labTiers }
            $restart = $true
        }
    }
    # An ensure replaces a configuration service that a guest seeded now cannot verify,
    # such as one left running from a removed runtime tree.
    $ensure = [bool]@($failed | Where-Object { $_.State.Cause.Cause -eq 'config-service-unreachable' -or ($_.Service.ShareRoute -and $_.State.Mounted -eq $false) }).Count
    if ($restart -or $ensure) {
        [void](Start-YurunaConfigServiceIfEnabled -Config (Get-YurunaConfigContent -ID test-config -Path $configPath -NoCache) -StartScript (Join-Path $RepoRoot 'operate/service/Start-ConfigurationService.ps1') -Restart:$restart)
    }
    $remaining = foreach ($entry in $failed) {
        if ($entry.State.Mounted -eq $false -and $entry.Service.ShareRoute -and -not $entry.UsesGuestAgent) {
            Invoke-LabStashShareRecheck -Entry $entry
            if ($entry.State.Mounted -eq $true) {
                Write-Information "'$($entry.VMName)' has mounted its $($entry.Service.Kind) share after the configuration service check." -InformationAction Continue
            }
        } elseif ($entry.State.Mounted -eq $false -and $entry.State.Cause.Cause -ne 'seed-incomplete') {
            Write-Verbose "Mounting the $($entry.Service.Kind) share in '$($entry.VMName)' again."
            $first = $entry.State.Cause
            $refreshed = Get-LabServiceShareState -Service $entry.Service -VMName $entry.VMName -Address $entry.Address -Refresh -UseGuestAgent:$entry.UsesGuestAgent
            if ($entry.UsesGuestAgent -and $null -eq $refreshed.Mounted) {
                # The unit can mount CIFS before its service rebuild finishes.
                # A timed-out refresh may have left a usable mount in the VM.
                Write-Verbose "Rechecking the UTM guest's mount after the refresh returned no status. $($refreshed.Failure)"
                $refreshed = Get-LabServiceShareState -Service $entry.Service -VMName $entry.VMName -UseGuestAgent
            }
            if ($entry.UsesGuestAgent -and $null -eq $refreshed.Mounted) {
                $entry.AgentFailure = $refreshed.Failure
                Invoke-LabStashShareRecheck -Entry $entry
            } else { $entry.State = $refreshed }
            # Repaired, a share the guest's own start missed is still news: a new
            # lab mounts every share on its first boot.
            if ($entry.State.Mounted -eq $true) {
                Write-Warning "'$($entry.VMName)' ($($entry.Service.Area)) had not mounted the $($entry.Service.Kind) share when it started, and has mounted it now. The guest had logged: $($first.Line)"
            }
        }
        if ($entry.State.Mounted -ne $true) { $entry }
    }
    if (@($remaining).Count -eq 0) {
        if ($unreported.Count -eq 0) { Write-Information $everyMounted -InformationAction Continue }
        return $true
    }
    $config = Get-YurunaConfigContent -ID test-config -Path $configPath -NoCache
    $localLabFolder = ''
    if ($config -is [Collections.IDictionary] -and $config['networkStorage'] -is [Collections.IDictionary] -and
        -not [string]::IsNullOrWhiteSpace([string]$config['networkStorage']['labStorageRoot'])) {
        $localLabFolder = ([string]$config['networkStorage']['labFolder']).Trim()
    }
    $tiers = @(Resolve-LabNasStorageTier -Config $config -HostPlatform $HostPlatform)
    $port = Resolve-ConfigServiceStart -Config $config
    foreach ($entry in @($remaining)) {
        $tier = $tiers | Where-Object Kind -eq $entry.Service.Kind | Select-Object -First 1
        if ($entry.Service.Kind -eq 'images') { $tier = $images }
        if ($entry.AgentFailure) { Write-Warning "The UTM guest agent could not report the mount for '$($entry.VMName)'. $($entry.AgentFailure)" }
        if ($null -eq $entry.State.Mounted) {
            if ($entry.Service.ShareRoute) {
                $why = if ($entry.BaseUrl) { "$($entry.BaseUrl.TrimEnd('/'))$($entry.Service.ShareRoute) after retrying ($($entry.State.Failure))" } else { 'no address of the VM is known on this machine' }
                Write-Warning "Could not read whether '$($entry.VMName)' ($($entry.Service.Area)) has its $($entry.Service.Kind) share: $why."
                continue
            }
            Write-Warning "Could not read '$($entry.VMName)' ($($entry.Service.Area)) over SSH to check its $($entry.Service.Kind) share. Check it by hand:"
            Write-Information (Format-GuestSshDiagnosticHint -User $entry.Service.User -Address $entry.Address -VMName $entry.VMName -Command "findmnt $($entry.Service.MountPoint)") -InformationAction Continue
            continue
        }
        Write-Warning "'$($entry.VMName)' ($($entry.Service.Area)) has not mounted the $($entry.Service.Kind) share $($tier.NetworkPath): $($entry.State.Cause.Line)"
        # The guest's own lines are the only account of a cause this check does
        # not recognize; for the others the cause line above names it.
        $showEvidence = $entry.State.Cause.Cause -eq 'unrecognized'
        foreach ($line in $entry.State.Evidence) {
            if ($showEvidence) { Write-Information "  guest: $line" -InformationAction Continue } else { Write-Verbose "  guest: $line" }
        }
        Write-Information ('  Fix: ' + (Get-LabServiceShareAdvice -Cause $entry.State.Cause.Cause -RebuildCommand $entry.RebuildCommand -Share ([string]$tier.NetworkPath) -User ([string]$tier.NetworkUser) -ConfigPort ([int]$port.Port) -LocalLabFolder $localLabFolder)) -InformationAction Continue
        $atOnce = if ($entry.Service.ShareRoute -and -not $entry.UsesGuestAgent) { "after $($entry.RebuildCommand)" } else { 'when Start-Syzygy.ps1 runs again' }
        # A released share stays released until the rebuild named above.
        if ($entry.State.Cause.Cause -ne 'share-moved') {
            Write-Information "  Once that is fixed, the guest mounts the share within the hour by itself, or at once $atOnce." -InformationAction Continue
        }
    }
    return $false
}

function Import-LabStorageDependency {
<#
.SYNOPSIS
    Load the modules the storage check and the NAS functions call.
#>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$RepoRoot)
    $modules = Join-Path $RepoRoot 'framework/runner/modules'
    foreach ($path in @(
            (Join-Path $RepoRoot 'framework/automation/Yuruna.Common.psm1'),
            (Join-Path $modules 'Test.StateFile.psm1'),
            (Join-Path $modules 'Test.Config.psm1'),
            (Join-Path $modules 'Test.TemplateReconciliation.psm1'),
            (Join-Path $modules 'Test.HostConfigSync.psm1'),
            (Join-Path $modules 'Test.PoolStorage.psm1'),
            (Join-Path $modules 'Test.LocalLabStorage.psm1'),
            (Join-Path $modules 'Test.Lab.psm1'),
            (Join-Path $modules 'Test.Extension.psm1'))) {
        Import-Module $path -Global -DisableNameChecking -Verbose:$false
    }
    $null = @(Import-Extension -Area 'authentication' -RequireSingle)
}

function Dismount-SyzygyLabStorage {
<#
.SYNOPSIS
    Release this lab's live client mounts whose backing paths will be removed.
.DESCRIPTION
    Match the configured UNC and mount point before a non-forced release.
    When removing local storage, require the SMB share table to put the
    backing directory in the selected tree and the live peer to be this host.
#>
    [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Nas')]
    param(
        [AllowNull()][Collections.IDictionary]$Config,
        [Parameter(Mandatory, ParameterSetName = 'Nas')][string[]]$NasTarget,
        [Parameter(Mandatory, ParameterSetName = 'Local')][string]$LocalTarget
    )

    if (-not $Config) { return }
    $nasTrees = @(foreach ($target in $NasTarget) {
            $normalized = (Get-PoolStorageUncPath -Path $target -Style unix).TrimEnd('/')
            if ($normalized -match '^//[^/]+/[^/]+/[^/]') { $normalized }
        })
    if ($LocalTarget) {
        $platform = Get-LocalLabStorageOS
        $localTree = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($LocalTarget))
        if ($platform -eq 'macos') { $localTree = Get-PoolStorageComparableMountPoint -Path $localTree }
        $localPrefix = $localTree + [IO.Path]::DirectorySeparatorChar
        $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
        $localAddress = @(Get-PoolStorageHostAddress)
    }

    $mounts = @((Get-YurunaPoolStorageConfig -Config $Config), (Get-YurunaStashStorageConfig -Config $Config))
    if ($LocalTarget -and $Config['networkStorage'] -is [Collections.IDictionary] -and $Config['networkStorage']['imageStorageNetworkPath']) {
        $mounts += Get-ImageStorageConfig -Config $Config
    }
    foreach ($mount in $mounts) {
        if (-not $mount) { continue }
        if ($LocalTarget) {
            $served = Get-LocalLabStorageServedPath -NetworkPath $mount.NetworkPath -Platform $platform
            if (-not $served -or -not [IO.Path]::IsPathFullyQualified($served)) { continue }
            $backing = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($served))
            if ($platform -eq 'macos') { $backing = Get-PoolStorageComparableMountPoint -Path $backing }
            if (-not ($backing.Equals($localTree, $comparison) -or $backing.StartsWith($localPrefix, $comparison))) { continue }
            $peer = Resolve-PoolStorageMountPeer -MountPoint $mount.LocalPath -ServerName (Get-PoolStorageServerName -NetworkPath $mount.NetworkPath)
            if (-not (Test-PoolStorageAddressIsLocal -Address $peer.Address -LocalAddress $localAddress)) { continue }
        } else {
            $network = (Get-PoolStorageUncPath -Path $mount.NetworkPath -Style unix).TrimEnd('/')
            $inside = $nasTrees | Where-Object { $network -ieq $_ -or $network.StartsWith("$_/", [StringComparison]::OrdinalIgnoreCase) }
            if (-not $inside) { continue }
        }
        if (-not (Test-PoolStorageMountEntry -Config $mount)) { continue }
        if (-not $PSCmdlet.ShouldProcess($mount.LocalPath, 'Release the configured SMB mount before removing lab storage')) { continue }

        $released = Dismount-PoolStorageShare -MountPoint $mount.LocalPath
        if (-not $released.Ok) {
            throw "Could not release '$($mount.NetworkPath)' at '$($mount.LocalPath)'. $($released.Detail) Close any files using the mount and retry. No lab folders were removed."
        }
        if (Test-PoolStorageMountEntry -Config $mount) {
            throw "The storage share '$($mount.NetworkPath)' is still mounted at '$($mount.LocalPath)'. No lab folders were removed."
        }
        Write-Information "Released Syzygy storage mount '$($mount.LocalPath)'." -InformationAction Continue
    }
}

function Get-LabStorageGap {
<#
.SYNOPSIS
    What the lab's shared services still lack in pool and stash storage, one
    line per gap; nothing when the storage is ready.
.DESCRIPTION
    The stash service needs the stash tier and the pool control service and
    download agent need the pool tier: the share, account and mount
    point under networkStorage in test.config.yml, and a password stored for the
    account. These are the hard gates Start-ExtensionService.ps1 applies before
    it builds each of those VMs, read through the same functions, so a check that
    passes here is not refused there.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$ConfigPath)
    $config = $null
    if (Test-Path -LiteralPath $ConfigPath) {
        try { $config = Get-YurunaConfigContent -ID test-config -Path $ConfigPath -NoCache }
        catch { return "$ConfigPath could not be read: $($_.Exception.Message)" }
    }
    foreach ($tier in @(
            @{ Kind = 'pool'; Prefix = 'poolStorage'; Services = 'the pool control service and download agent' },
            @{ Kind = 'stash'; Prefix = 'stashStorage'; Services = 'the stash service' })) {
        $storage = $null
        if ($config) {
            try { $storage = if ($tier.Kind -eq 'stash') { Get-YurunaStashStorageConfig -Config $config } else { Get-YurunaPoolStorageConfig -Config $config } }
            catch { $storage = $null }
        }
        if (-not $storage) {
            "$($tier.Kind) storage for $($tier.Services): networkStorage.$($tier.Prefix)NetworkPath, $($tier.Prefix)SmbAccount and $($tier.Prefix)MountPoint are not all set in $ConfigPath"
        } elseif (-not (Test-PoolStorageStoredCredential -Config $storage)) {
            "$($tier.Kind) storage account '$($storage.NetworkUser)' has no password stored in the host vault"
        }
    }
}

function Read-LabStorageChoice {
<#
.SYNOPSIS
    Ask where the lab's pool and stash storage lives: 'local' or 'nas'.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    Assert-YurunaPromptable -Question 'Where should pool and stash storage live?' -ConfigKey 'networkStorage'
    $answer = Read-YurunaChoice -Question 'Where should pool and stash storage live?' -Default 2 -Option @(
        'This machine: stand up local SMB shares here (New-LocalLabStorage.ps1)'
        'An existing NAS share: name the pool and stash shares, their accounts and passwords')
    if ($answer -eq 1) { return 'local' }
    return 'nas'
}

function Read-LabStorageText {
<#
.SYNOPSIS
    Ask for one required value; Enter keeps the displayed default.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Question, [string]$Default = '')
    Assert-YurunaPromptable -Question $Question -ConfigKey 'networkStorage'
    while ($true) {
        $prompt = if ($Default) { "$Question [$Default]" } else { $Question }
        $value = ([string](Read-Host -Prompt $prompt)).Trim()
        if (-not $value) { $value = $Default }
        if ($value) { return $value }
        Write-Warning 'A value is required.'
    }
}

function Invoke-LabLocalStorageSetup {
<#
.SYNOPSIS
    Run New-LocalLabStorage.ps1 in its own process on this console, so it asks
    its own questions; returns its exit code.
.PARAMETER LabFolder
    Relative directory under the selected local storage parent.
.PARAMETER Redefine
    Replace the backing directories for the lab's established local shares.
.PARAMETER ImagesRoot
    Add images to the lab at its recorded local storage root.
#>
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][string]$RepoRoot, [string]$LabFolder, [switch]$Redefine, [string]$ImagesRoot)
    $arguments = @('-NoProfile', '-File', (Join-Path $RepoRoot 'operate/lab/New-LocalLabStorage.ps1'))
    if ($LabFolder) { $arguments += @('-LabFolder', $LabFolder) }
    if ($Redefine) { $arguments += '-Redefine' }
    if ($ImagesRoot) { $arguments += @('-Root', $ImagesRoot, '-ImagesOnly', '-Force') }
    # A pipeline redirects the child's stdout and disables its prompts. Let
    # the child inherit the console while returning only the native exit code.
    $start = [Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
    $start.UseShellExecute = $false
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    $child = [Diagnostics.Process]::Start($start)
    try {
        $child.WaitForExit()
        return $child.ExitCode
    } finally { $child.Dispose() }
}

function Get-LabFolderDefault {
<#
.SYNOPSIS
    Return the saved LabFolder, or the host platform's default namespace when none is saved.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$HostPlatform, [string]$ExistingLabFolder)
    if ($ExistingLabFolder) { return $ExistingLabFolder }
    switch ($HostPlatform) {
        'host.macos.utm' { 'syzygy/macos' }
        'host.windows.hyper-v' { 'syzygy/windows' }
        'host.ubuntu.kvm' { 'syzygy/ubuntu' }
        default { 'syzygy' }
    }
}

function Read-LabFolder {
<#
.SYNOPSIS
    Ask for the namespace, keeping the previously selected folder as the default.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$HostPlatform, [string]$ExistingLabFolder)
    $default = Get-LabFolderDefault -HostPlatform $HostPlatform -ExistingLabFolder $ExistingLabFolder
    Write-Information 'Choose a different LabFolder for each separate lab that uses the same storage parent. Reusing the same folder shares its data.' -InformationAction Continue
    while ($true) {
        $answer = Read-LabStorageText -Question 'LabFolder' -Default $default
        try { return Resolve-YurunaLabFolder -LabFolder $answer }
        catch { Write-Warning $_.Exception.Message }
    }
}

function Initialize-LabNasNamespace {
<#
.SYNOPSIS
    Prepare and test both tier directories before replacing the lab's settings.
.PARAMETER Kind
    The tiers to ask for. A tier not named keeps its configured share, account
    and mount, and is recorded and mounted with the others unchanged.
.PARAMETER ImagesReady
    Collect the images login with the other logins and report whether its share is ready.
#>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$HostPlatform,
        [Parameter(Mandatory)][string]$LabFolder,
        [ValidateSet('pool', 'stash')][string[]]$Kind = @('pool', 'stash'),
        [ref]$ImagesReady
    )
    $typed = @{}
    $addresses = [ordered]@{}
    $old = Get-YurunaConfigContent -ID test-config -Path $ConfigPath -NoCache
    $released = [Collections.Generic.List[object]]::new()
    $recorded = $false
    $poolAnswer = $null
    $stashAnswer = $null
    $imagesAnswer = $null
    try {
        $answers = @{ ConfigPath = $ConfigPath; RepoRoot = $RepoRoot; HostPlatform = $HostPlatform; Typed = $typed; Address = $addresses; LabFolder = $LabFolder }
        if ($ImagesReady) {
            # A login check can mount a temporary share. Collect all three logins first.
            $poolAnswer = Read-LabNasTier -Kind 'pool' @answers -AnswersOnly
            $stashAnswer = Read-LabNasTier -Kind 'stash' -PreparedTier $poolAnswer @answers -AnswersOnly
            $selectedStorage = @{}
            foreach ($key in $old.networkStorage.Keys) { $selectedStorage[$key] = $old.networkStorage[$key] }
            $selectedStorage.Remove('labStorageRoot')
            foreach ($tier in @($poolAnswer, $stashAnswer)) {
                $selectedStorage["$($tier.ConfigPrefix)NetworkPath"] = $tier.NetworkPath
                $selectedStorage["$($tier.ConfigPrefix)MountPoint"] = $tier.LocalPath
            }
            $imagesDefaults = if (-not $old.networkStorage.labStorageRoot) {
                @{ DefaultNetworkPath = [string]$selectedStorage.imageStorageNetworkPath; DefaultAccount = [string]$selectedStorage.imageStorageSmbAccount }
            } else { @{} }
            $imagesAnswer = Read-LabNasImagesAnswer -Storage $selectedStorage -HostPlatform $HostPlatform @imagesDefaults
        }
        # A tier not asked for is resolved together with the answered one, so
        # their default mount points are the ones the answered tier was checked
        # against.
        $pool = if ($Kind -contains 'pool') { Read-LabNasTier -Kind 'pool' @answers -InitialAnswer $poolAnswer }
        $stash = if ($Kind -contains 'stash') { Read-LabNasTier -Kind 'stash' -PreparedTier $pool @answers -InitialAnswer $stashAnswer }
            else { @(Resolve-LabNasStorageTier -Config $old -HostPlatform $HostPlatform -PreparedTier $pool) | Where-Object Kind -eq 'stash' }
        if (-not $pool) { $pool = @(Resolve-LabNasStorageTier -Config $old -HostPlatform $HostPlatform -PreparedTier $stash) | Where-Object Kind -eq 'pool' }

        # A busy previous mount must keep its configuration, even if the new
        # directories were already created and verified on temporary mounts.
        # A tier not asked again keeps its mount.
        $previousMount = @{ pool = Get-YurunaPoolStorageConfig -Config $old; stash = Get-YurunaStashStorageConfig -Config $old }
        foreach ($previous in @(@('pool', 'stash') | Where-Object { $Kind -contains $_ } | ForEach-Object { $previousMount[$_] })) {
            if (-not $previous -or -not (Test-PoolStorageMountEntry -Config $previous)) { continue }
            $dismount = Dismount-PoolStorageShare -MountPoint $previous.LocalPath
            if (-not $dismount.Ok) {
                throw "Could not release the previous share at $($previous.LocalPath). Close any files on that share and try again. $($dismount.Detail)"
            }
            $released.Add($previous)
        }
        $tiers = @($pool, $stash)
        $recorded = Set-LabNasStorageConfig -ConfigPath $ConfigPath -RepoRoot $RepoRoot -Tier $tiers -LabFolder $LabFolder -Confirm:$false
        if (-not $recorded) { throw 'The selected lab storage settings could not be recorded. Nothing was started.' }
        foreach ($user in @($pool.NetworkUser, $stash.NetworkUser) | Sort-Object -Unique) {
            if ($typed[$user]) { Save-LabNasCredential -User $user -Password $typed[$user] -Confirm:$false }
        }
        Invoke-LabNasStorage -Tier $tiers -Confirm:$false
        if ($imagesAnswer) {
            $ImagesReady.Value = Initialize-LabImageStorage -RepoRoot $RepoRoot -HostPlatform $HostPlatform -ConfigPath $ConfigPath `
                -Redefine -InitialAnswer $imagesAnswer -Confirm:$false
        }
    } finally {
        if (-not $recorded) {
            foreach ($previous in $released) {
                try {
                    if (-not (Connect-YurunaPoolStorage -Config $previous -Confirm:$false)) {
                        Write-Warning "The previous share at $($previous.LocalPath) could not be remounted."
                    }
                } catch { Write-Warning "The previous share at $($previous.LocalPath) could not be remounted. $($_.Exception.Message)" }
            }
        }
        foreach ($secure in @($typed.Values)) { $secure.Dispose() }
        if ($imagesAnswer) { $imagesAnswer.Password.Dispose() }
    }
}

function Confirm-LabNasNamespaceMount {
<#
.SYNOPSIS
    Reconnect saved, namespaced NAS storage after an interrupted setup or reboot.
#>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$ConfigPath, [Parameter(Mandatory)][string]$HostPlatform)
    if ($WhatIfPreference) { return }
    $current = Get-YurunaConfigContent -ID test-config -Path $ConfigPath -NoCache
    if (-not $current.networkStorage.labFolder -or $current.networkStorage.labStorageRoot) { return }
    $mounts = @((Get-YurunaPoolStorageConfig -Config $current), (Get-YurunaStashStorageConfig -Config $current))
    $missing = @($mounts | Where-Object { $_ -and -not (Test-PoolStorageMountEntry -Config $_) })
    if ($missing.Count -eq 0 -or -not $PSCmdlet.ShouldProcess('the configured pool and stash NAS storage', 'Remount both configured tiers')) { return }
    $tiers = @(Resolve-LabNasStorageTier -Config $current -HostPlatform $HostPlatform)
    try {
        Invoke-LabNasStorage -Tier $tiers -Confirm:$false
        return
    } catch { $failure = $_ }

    # Remove-Syzygy.ps1 deletes a LabFolder tree but keeps its settings, and a
    # share path whose directory is gone cannot be mounted. Recreate missing
    # tier directories only after a failed mount, so a routine remount needs
    # no temporary parent mount.
    $recreated = $false
    $kinds = @('pool', 'stash')
    for ($index = 0; $index -lt $mounts.Count; $index++) {
        $mount = $mounts[$index]
        if (-not $mount -or (Test-PoolStorageMountEntry -Config $mount)) { continue }
        # The other tier keeps its mount point, so a temporary mount must not take it.
        $reserved = @($mounts[1 - $index] | Where-Object { $_ } | ForEach-Object { $_.LocalPath })
        $folder = Initialize-PoolStorageTargetFolder -Config $mount -ReservedLocalPath $reserved -ProvisionLabFolder -Confirm:$false
        if (-not $folder.ok) {
            # A temporary mount that stays holds no lab data, and the remount
            # below proves the directory, so only a failure to prepare it stops.
            if ($folder.stage -ne 'unmount') {
                throw "$($failure.Exception.Message) Could not prepare the $($kinds[$index]) directory '$($mount.NetworkPath)': $($folder.error)"
            }
            Write-Warning "Preparing the $($kinds[$index]) directory '$($mount.NetworkPath)' left a temporary mount that could not be released: $($folder.error)"
        }
        if ($folder.created) {
            Write-Information "Recreated the missing $($kinds[$index]) directory '$($mount.NetworkPath)'. It starts empty." -InformationAction Continue
            $recreated = $true
        }
    }
    if (-not $recreated) { throw $failure }
    Invoke-LabNasStorage -Tier $tiers -Confirm:$false
}

function Initialize-LabStorage {
<#
.SYNOPSIS
    Make sure the lab's pool and stash storage is ready before its shared
    services start, asking for what is missing.
.DESCRIPTION
    Returns at once when the shares are ready unless -Redefine was supplied.
    When storage is missing, the operator can provision local shares through
    New-LocalLabStorage.ps1 or enter their existing shares. For redefinition,
    it goes straight to the share, account and password questions. Read-LabNasTier
    tests each login by mounting the share. A failed mount shows the cause and
    asks again. A NAS server name this machine does not resolve is a
    gap too: its address is asked for and written to the hosts file, because
    the service VMs mount the share at the address this machine resolves. It
    then checks again and throws if anything is still missing. Where nobody can
    answer (Test-YurunaCanPrompt), it throws one message naming every gap.
    Either way this happens before any service VM is built.
.PARAMETER RepoRoot
    The checkout whose config/current/test.config.yml the services read.
.PARAMETER HostPlatform
    This host's type, for the NAS mount points' defaults.
.PARAMETER Redefine
    Ask for both shares and their accounts even when the settings are complete.
    The existing settings are the defaults, and Enter keeps stored passwords.
.PARAMETER DefineLabFolder
    Use the Syzygy lab folder workflow when collecting storage settings.
.PARAMETER LabFolder
    Relative path to use when collecting settings, instead of asking for it.
.PARAMETER ImagesReady
    When defining or redefining a Syzygy NAS namespace, collect the images login
    with the pool and stash logins and report whether the image storage is ready.
.OUTPUTS
    [bool] $true when the storage is ready. When ShouldProcess declines (-WhatIf)
    the gaps are reported and $false is returned without asking or writing
    anything.
#>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$HostPlatform,
        [switch]$Redefine,
        [switch]$DefineLabFolder,
        [string]$LabFolder,
        [ref]$ImagesReady
    )
    Import-LabStorageDependency -RepoRoot $RepoRoot
    $configPath = Get-YurunaConfigPath -ID test-config -RepoRoot $RepoRoot
    $settingGaps = @(Get-LabStorageGap -ConfigPath $configPath)
    $gaps = @($settingGaps) + @(Get-LabNasUnresolvedServer -Tier @(Get-LabNasConfiguredTier -ConfigPath $configPath) | ForEach-Object { $_.Gap })
    $defineNamespace = $DefineLabFolder -or $PSBoundParameters.ContainsKey('LabFolder')
    if ($gaps.Count -eq 0 -and -not $Redefine) {
        if ($defineNamespace) { Confirm-LabNasNamespaceMount -ConfigPath $configPath -HostPlatform $HostPlatform }
        return $true
    }
    $list = ($gaps | ForEach-Object { "  - $_" }) -join [Environment]::NewLine
    $action = if ($Redefine) { 'Ask for both shares and apply the chosen settings' } else { 'Ask for the missing settings and configure them' }
    if (-not $PSCmdlet.ShouldProcess('the lab pool and stash storage', $action)) {
        if ($gaps.Count -gt 0) { Write-Warning "The lab's pool and stash storage is not ready; a run without -WhatIf asks for it:$([Environment]::NewLine)$list" }
        return $false
    }
    if (-not (Test-YurunaCanPrompt)) {
        if ($gaps.Count -eq 0) { throw 'Redefining the lab storage requires an interactive terminal.' }
        throw ("The lab's pool and stash storage is not ready, and this run cannot ask for it:$([Environment]::NewLine)$list$([Environment]::NewLine)" +
            'Run pwsh operate/lab/Start-Syzygy.ps1 from an interactive terminal to answer the questions, or set the storage up first: ' +
            'pwsh operate/lab/New-LocalLabStorage.ps1 for shares on this machine, or pwsh install/Invoke-YurunaSetup.ps1 (choose Lab) for a NAS. ' +
            'A NAS name this machine does not resolve needs a hosts-file entry, from an elevated shell: ' +
            'pwsh framework/automation/Set-HostAlias.ps1 -Hostname <name> -IPAddress <NAS address>. ' +
            'Nothing was started.')
    }
    if ($gaps.Count -gt 0) { Write-Information "The lab's pool and stash storage is not ready:$([Environment]::NewLine)$list" -InformationAction Continue }
    if (-not $Redefine -and $settingGaps.Count -eq 0) {
        Set-LabNasHostAlias -Address (Read-LabNasAddress -Tier @(Get-LabNasConfiguredTier -ConfigPath $configPath)) -RepoRoot $RepoRoot -Confirm:$false
    } elseif ($defineNamespace) {
        $folder = if ($PSBoundParameters.ContainsKey('LabFolder')) { Resolve-YurunaLabFolder -LabFolder $LabFolder } else {
            $current = Get-YurunaConfigContent -ID test-config -Path $configPath -NoCache
            Read-LabFolder -HostPlatform $HostPlatform -ExistingLabFolder $current.networkStorage.labFolder
        }
        if ((Read-LabStorageChoice) -eq 'local') {
            $exitCode = Invoke-LabLocalStorageSetup -RepoRoot $RepoRoot -LabFolder $folder -Redefine:$Redefine
            if ($exitCode -ne 0) { throw "New-LocalLabStorage.ps1 exited with code $exitCode; the lab's storage is not ready. Nothing was started." }
        } else {
            if (-not (Test-Path -LiteralPath $configPath)) {
                $null = Update-YurunaConfigDocument -ID test-config -Path $configPath -RepoRoot $RepoRoot -Writer 'lab-storage-setup' -Confirm:$false
            }
            $namespace = @{}
            if ($ImagesReady) { $namespace['ImagesReady'] = $ImagesReady }
            Initialize-LabNasNamespace -ConfigPath $configPath -RepoRoot $RepoRoot -HostPlatform $HostPlatform -LabFolder $folder @namespace
        }
    } elseif (-not $Redefine -and (Read-LabStorageChoice) -eq 'local') {
        $exitCode = Invoke-LabLocalStorageSetup -RepoRoot $RepoRoot
        if ($exitCode -ne 0) { throw "New-LocalLabStorage.ps1 exited with code $exitCode; the lab's storage is not ready. Nothing was started." }
    } else {
        if (-not (Test-Path -LiteralPath $configPath)) {
            $null = Update-YurunaConfigDocument -ID test-config -Path $configPath -RepoRoot $RepoRoot -Writer 'lab-storage-setup' -Confirm:$false
        }
        $typed = @{}
        $addresses = [ordered]@{}
        $tierArguments = @{ ConfigPath = $configPath; RepoRoot = $RepoRoot; HostPlatform = $HostPlatform; Typed = $typed; Address = $addresses; Redefine = $Redefine }
        try {
            [void](Read-LabNasTier -Kind 'pool' @tierArguments)
            Write-Information 'The stash needs its own existing NAS share. It may be on the same NAS as the pool; enter its actual share path, or press Enter to keep the one shown.' -InformationAction Continue
            [void](Read-LabNasTier -Kind 'stash' @tierArguments)
        } finally {
            foreach ($secure in @($typed.Values)) { $secure.Dispose() }
        }
    }
    $remaining = @(Get-LabStorageGap -ConfigPath $configPath) +
        @(Get-LabNasUnresolvedServer -Tier @(Get-LabNasConfiguredTier -ConfigPath $configPath) | ForEach-Object { $_.Gap })
    if ($remaining.Count -gt 0) {
        throw ("The lab's pool and stash storage is still not ready:$([Environment]::NewLine)" +
            (($remaining | ForEach-Object { "  - $_" }) -join [Environment]::NewLine) + "$([Environment]::NewLine)Nothing was started.")
    }
    if ($defineNamespace -and -not $Redefine -and $settingGaps.Count -eq 0) {
        Confirm-LabNasNamespaceMount -ConfigPath $configPath -HostPlatform $HostPlatform
    }
    return $true
}

# --- REGION: Get-LabNasImagesTier
function Get-LabNasImagesTier {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][Collections.IDictionary]$Storage,
        [Parameter(Mandatory)][string]$HostPlatform,
        [Parameter(Mandatory)][string]$NetworkPath,
        [Parameter(Mandatory)][string]$Account
    )
    $localPath = [string]$Storage['imageStorageMountPoint']
    if (-not $localPath) {
        $reserved = @($Storage['poolStorageMountPoint'], $Storage['stashStorageMountPoint'] | Where-Object { $_ })
        $localPath = switch -Wildcard ($HostPlatform) {
            '*windows*' { if ($IsWindows) { Get-PoolStorageLabMountPoint -Exclude $reserved } else { 'w:' } }
            '*macos*' { Get-ConfigSyncLocalPathDefault -HostPlatform $HostPlatform -Tier images -ServerName (Get-PoolStorageServerName -NetworkPath $NetworkPath) }
            default { '/mnt/yimages-nas' }
        }
    }
    $candidate = @{}
    foreach ($key in $Storage.Keys) { $candidate[$key] = $Storage[$key] }
    $candidate['imageStorageNetworkPath'] = $NetworkPath
    $candidate['imageStorageSmbAccount'] = $Account
    $candidate['imageStorageMountPoint'] = $localPath
    $tier = Get-ImageStorageConfig -Config @{ networkStorage = $candidate }
    $tier | Add-Member -NotePropertyMembers @{ ConfigPrefix = 'imageStorage'; Kind = 'images'; ConfiguredLocalPath = $localPath }
    return $tier
}

# --- REGION: Read-LabNasImagesAnswer
function Read-LabNasImagesAnswer {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][Collections.IDictionary]$Storage,
        [Parameter(Mandatory)][string]$HostPlatform,
        [string]$DefaultNetworkPath,
        [string]$DefaultAccount
    )
    $parent = Get-LabNasParentDefault -Kind 'images' -NetworkPath $DefaultNetworkPath
    $account = if ($DefaultAccount) { $DefaultAccount } else { 'yuruna-images' }
    while ($true) {
        $parent = Read-LabStorageText -Question (Format-YurunaOperatorMessage -Key 'runner.syzygy.images_share') -Default $parent
        if ($parent -notmatch '^(?://|\\\\)') {
            Write-Warning 'Enter a complete SMB share root, such as //nas/work.'
            continue
        }
        $networkPath = (Get-PoolStorageUncPath -Path $parent -Style unix).TrimEnd('/') + '/yuruna.images'
        try { Assert-YurunaImagesNasPath -NetworkPath $networkPath -Storage $Storage }
        catch { Write-Warning $_.Exception.Message; continue }
        $account = Read-LabStorageText -Question (Format-YurunaOperatorMessage -Key 'runner.syzygy.images_account') -Default $account
        if ($account -match "['\r\n]" -or $networkPath -match "['\r\n]") {
            Write-Warning 'The images NAS share and account cannot contain single quotes or line breaks.'
            continue
        }
        $tier = Get-LabNasImagesTier -Storage $Storage -HostPlatform $HostPlatform -NetworkPath $networkPath -Account $account
        $stored = if (Test-PoolStorageStoredCredential -Config $tier) { [string](Get-Password -Username $tier.CredentialKey -ReadOnly) }
        try {
            $prompt = Format-YurunaOperatorMessage -Key 'runner.syzygy.images_password' -Arguments @{ account = $account }
            if ($stored) { $prompt += '. To keep the saved password, push Enter.' }
            Assert-YurunaPromptable -Question $prompt -ConfigKey 'networkStorage'
            $typed = Read-Host -Prompt (Format-YurunaPasswordPrompt -Context $prompt) -AsSecureString
            if ($typed -and $typed.Length -gt 0) { return @{ Tier = $tier; Password = $typed; SavePassword = $true } }
            if ($typed) { $typed.Dispose() }
            if ($stored) {
                return @{ Tier = $tier; Password = [Net.NetworkCredential]::new('', $stored).SecurePassword; SavePassword = $false }
            }
            Write-Warning 'A password is required for the image storage.'
        } finally { $stored = $null }
    }
}

# --- REGION: Initialize-LabImageStorage
function Initialize-LabImageStorage {
    <# .SYNOPSIS
    Configure the images tier after the pool and stash settings have been accepted.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$HostPlatform,
        [Parameter(Mandatory)][string]$ConfigPath, [switch]$Redefine, [hashtable]$InitialAnswer)

    $config = Get-YurunaConfigContent -ID test-config -Path $ConfigPath -NoCache
    $storage = $config['networkStorage']
    if ($storage -isnot [Collections.IDictionary]) { return $false }
    $null = Get-ImageDownloadHeadStartSeconds -Storage $storage
    $images = try { Get-ImageStorageConfig -Config $config } catch { Write-Warning $_.Exception.Message }
    $passwordReady = $images -and (Test-PoolStorageStoredCredential -Config $images)
    if ($storage['labStorageRoot']) {
        try {
            $expected = Join-Path -Path $storage['labStorageRoot'] -ChildPath $storage['labFolder'] -AdditionalChildPath 'yuruna.images'
            $published = if ($images) { Get-LocalLabStorageServedPath -NetworkPath $images.NetworkPath -Platform (Get-LocalLabStorageOS) }
            if ($passwordReady -and $published -ieq $expected -and (Test-Path -LiteralPath $expected -PathType Container)) { return $true }
            if (-not $PSCmdlet.ShouldProcess($storage['labStorageRoot'], 'Prepare local lab image storage')) { return $false }
            $code = Invoke-LabLocalStorageSetup -RepoRoot $RepoRoot -LabFolder $storage['labFolder'] -ImagesRoot $storage['labStorageRoot']
            if ($code -ne 0) { throw "New-LocalLabStorage.ps1 exited $code." }
            return $true
        } catch {
            Write-Warning "Local image storage is unready: $($_.Exception.Message)"
            return $false
        }
    }
    $reserved = @($storage['poolStorageMountPoint'], $storage['stashStorageMountPoint'] | Where-Object { $_ })
    if ($passwordReady -and -not $Redefine) {
        try { Assert-YurunaImagesNasPath -NetworkPath $images.NetworkPath -Storage $storage -ResolveAlias }
        catch {
            Write-Warning "Could not verify the image storage '$($images.NetworkPath)': $($_.Exception.Message)"
            return $false
        }
        $binding = if (Get-Command Get-SyzygyStorageBinding -ErrorAction SilentlyContinue) { Get-SyzygyStorageBinding -RepoRoot $RepoRoot -Images }
        if ($binding -and $binding.Rebuild -and $PSCmdlet.ShouldProcess($images.NetworkPath, 'Verify preconfigured NAS image storage')) {
            $password = $null
            try {
                $storedPassword = Get-Password -Username $images.CredentialKey -ReadOnly
                if (-not $storedPassword) { throw 'The images account has no saved credential.' }
                $password = [Net.NetworkCredential]::new('', $storedPassword).SecurePassword
                $result = Initialize-PoolStorageTargetFolder -Config $images -SecurePassword $password -ProvisionLabFolder -ReservedLocalPath $reserved -Confirm:$false
                if (-not $result.ok) { throw $result.error }
            } catch {
                Write-Warning "Could not verify the image storage '$($images.NetworkPath)': $($_.Exception.Message)"
                return $false
            } finally {
                $storedPassword = $null
                if ($password) { $password.Dispose() }
            }
        }
        return $true
    }
    if (-not $PSCmdlet.ShouldProcess($ConfigPath, 'Prepare shared NAS image storage')) { return $false }
    if (-not (Test-YurunaCanPrompt)) {
        Write-Warning "Image storage is missing or incomplete in $ConfigPath. Run Start-Syzygy.ps1 from a terminal to configure the image storage."
        return $false
    }
    $networkPath = if ($images -and $images.SharedNas) { $images.NetworkPath }
    $account = if ($networkPath) { $images.NetworkUser }
    $answer = $InitialAnswer
    while ($true) {
        if (-not $answer) {
            $answer = Read-LabNasImagesAnswer -Storage $storage -HostPlatform $HostPlatform -DefaultNetworkPath $networkPath -DefaultAccount $account
        }
        $networkPath = $answer.Tier.NetworkPath
        $account = $answer.Tier.NetworkUser
        try {
            $tier = $answer.Tier
            if ([object]::ReferenceEquals($answer, $InitialAnswer)) {
                # A corrected pool or stash answer can have changed the available mount points.
                try { $tier = Get-LabNasImagesTier -Storage $storage -HostPlatform $HostPlatform -NetworkPath $networkPath -Account $account }
                catch { Write-Warning $_.Exception.Message; continue }
            }
            Set-LabNasHostAlias -Address (Read-LabNasAddress -Tier @($tier)) -RepoRoot $RepoRoot -Confirm:$false
            try { Assert-YurunaImagesNasPath -NetworkPath $networkPath -Storage $storage -ResolveAlias }
            catch { Write-Warning $_.Exception.Message; continue }
            Write-Information "Verifying image storage $networkPath as '$account'." -InformationAction Continue
            $result = Initialize-PoolStorageTargetFolder -Config $tier -SecurePassword $answer.Password -ProvisionLabFolder -ReservedLocalPath $reserved -Confirm:$false
            if (-not $result.ok) {
                $message = "Could not verify the image storage '$networkPath': $($result.error)"
                if ($result.unreleased.Count -gt 0) { throw $message }
                Write-Warning $message
                continue
            }
            if ($answer.SavePassword) {
                Save-LabNasCredential -User $account -Password $answer.Password -VaultKey $tier.CredentialKey -Confirm:$false
            }
            $tier.LocalPath = $tier.ConfiguredLocalPath
            if (-not (Set-LabNasStorageConfig -ConfigPath $ConfigPath -RepoRoot $RepoRoot -Tier @($tier) -Confirm:$false)) {
                throw "Could not record the verified image storage '$networkPath'."
            }
            return $true
        } finally {
            if (-not [object]::ReferenceEquals($answer, $InitialAnswer)) { $answer.Password.Dispose() }
            $answer = $null
        }
    }
}

function Initialize-SyzygyConfiguration {
<#
.SYNOPSIS
    Review a configured lab or collect its initial share and PAT settings.
.PARAMETER LabFolder
    Relative storage namespace for a new or redefined lab.
.PARAMETER ImagesReady
    Report whether the image storage is ready for the download agent VM.
.OUTPUTS
    True when the operator kept a complete configuration, so guest storage
    checks report failures without reopening the configuration prompts.
#>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='Passes common parameters through to the storage initializer that owns confirmation and honors WhatIf before any review or credential prompt.')]
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$HostPlatform, [string]$LabFolder,
        [ref]$ImagesReady)

    $storageArguments = @{} + $PSBoundParameters
    $storageArguments.Remove('ImagesReady')

    if ($WhatIfPreference) {
        $null = Initialize-LabStorage @storageArguments -DefineLabFolder
        return $false
    }

    Import-LabStorageDependency -RepoRoot $RepoRoot
    Import-Module (Join-Path $RepoRoot 'framework/runner/modules/Test.CachingProxy.psm1') -DisableNameChecking -Verbose:$false
    $configPath = Get-YurunaConfigPath -ID test-config -RepoRoot $RepoRoot
    $configured = @(Get-LabStorageGap -ConfigPath $configPath).Count -eq 0
    $keepSettings = $configured
    if ($configured) {
        $storage = (Get-YurunaConfigContent -ID test-config -Path $configPath -NoCache)['networkStorage']
        if ($storage['labFolder']) { Write-Information "LabFolder: $($storage['labFolder'])" -InformationAction Continue }
        Write-Information "Pool share: $($storage['poolStorageNetworkPath'])" -InformationAction Continue
        Write-Information "Pool share account: $($storage['poolStorageSmbAccount'])" -InformationAction Continue
        Write-Information "Stash share: $($storage['stashStorageNetworkPath'])" -InformationAction Continue
        Write-Information "Stash share account: $($storage['stashStorageSmbAccount'])" -InformationAction Continue
        if ($storage['imageStorageNetworkPath']) {
            Write-Information "Image storage: $($storage['imageStorageNetworkPath'])" -InformationAction Continue
            Write-Information "Image storage account: $($storage['imageStorageSmbAccount'])" -InformationAction Continue
        }
        $pat = Get-CachingProxyGitMirrorTokenStatus
        $patStatus = if ($pat.Configured) { "configured at $($pat.Path)" }
            elseif ($null -eq $pat.Configured) { 'status unavailable' }
            else { 'not configured' }
        Write-Information "GitHub PAT: $patStatus" -InformationAction Continue
        if ([string]::IsNullOrWhiteSpace([string]$storage['labFolder'])) {
            # A Syzygy scopes its pool and stash to its LabFolder, so storage
            # configured without one is defined again as a new Syzygy defines it.
            if (-not (Test-YurunaCanPrompt)) {
                throw ("The lab's pool and stash storage in $configPath has no networkStorage.labFolder, and this run cannot ask for one. " +
                    'A Syzygy keeps its pool and stash under a LabFolder. Run pwsh operate/lab/Start-Syzygy.ps1 from an interactive terminal to choose it. Nothing was started.')
            }
            Write-Information 'This storage has no LabFolder. A Syzygy keeps its pool and stash under a LabFolder, so choose one now.' -InformationAction Continue
            $keepSettings = $false
        } elseif (Test-YurunaCanPrompt) { $keepSettings = Read-SyzygyContinueChoice }
    }

    $redefine = $configured -and -not $keepSettings
    $preparedImages = $null
    $ready = Initialize-LabStorage @storageArguments -DefineLabFolder -Redefine:$redefine -ImagesReady ([ref]$preparedImages)
    if ($null -eq $preparedImages) {
        $preparedImages = $ready -and (Initialize-LabImageStorage -RepoRoot $RepoRoot -HostPlatform $HostPlatform -ConfigPath $configPath -Redefine:$redefine -Confirm:$false)
    }
    if ($ImagesReady) { $ImagesReady.Value = $preparedImages }
    if ($ready -and -not $keepSettings) { $null = Initialize-CachingProxyGitMirrorToken -Confirm:$false }
    return $keepSettings
}

Export-ModuleMember -Function Resolve-LabNasStorageTier, Set-LabNasStorageConfig, Initialize-LabNasCredential, Invoke-LabNasStorage, `
    Get-LabNasUnresolvedServer, Read-LabNasAddress, Set-LabNasHostAlias, Get-LabStorageGap, Initialize-LabStorage, Confirm-LabServiceStorage, Initialize-SyzygyConfiguration, `
    Read-LabFolder, Get-LabFolderDefault, Read-LabStorageText, Read-LabNasPassword, Get-LabNasParentDefault, Dismount-SyzygyLabStorage
