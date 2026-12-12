<#PSScriptInfo
.VERSION 2026.12.11
.GUID 4236c7a4-0e24-4a2c-beef-a19ebb5235fa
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

# Default authentication extension: file-backed plaintext vault simulating
# an EXTERNAL authentication provider. Vault read-modify-write is serialized
# by a named system mutex so parallel guest provisioning cannot race.
# Threat model and full rationale: https://yuruna.link/427ac634

# Module file lives at test/extension/authentication/default.psm1; three
# Split-Path -Parent calls reach the repo root.
$script:ExtensionDir   = $PSScriptRoot
$script:RepoRoot       = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $script:ExtensionDir))
Import-Module (Join-Path $script:RepoRoot 'automation/Yuruna.Configuration.psm1') -DisableNameChecking
$script:VaultDir       = Join-Path -Path $script:RepoRoot -ChildPath 'test' `
                            -AdditionalChildPath 'status', 'extension', 'authentication'
$script:VaultPath      = Get-YurunaConfigPath -Id vault -RepoRoot $script:RepoRoot
$script:LogPath        = Join-Path $script:VaultDir 'events.log'
# Read-UsersConfig seeds the host's local mapping from the registered template.
$script:UsersPath      = Get-YurunaConfigPath -Id users -RepoRoot $script:RepoRoot
$script:UsersTemplate  = Get-YurunaConfigPath -Id users -Template -RepoRoot $script:RepoRoot
# Cached users.yml parse. Cleared by Reset-UsersConfigCache when callers
# (Test-Config.ps1) want to re-read after editing the file.
$script:UsersConfig    = $null
$script:Alphabet       = [char[]]('abcdefghijklmnopqrstuvwxyz' +
                                  'ABCDEFGHIJKLMNOPQRSTUVWXYZ' +
                                  '0123456789' +
                                  '!@#$%^&*()-_=+')
# See https://yuruna.link/42e220c4-0013
$script:AlphabetLeading = [char[]]('abcdefghijklmnopqrstuvwxyz' +
                                   'ABCDEFGHIJKLMNOPQRSTUVWXYZ' +
                                   '0123456789')

function Get-VaultLogPath {
    if (-not (Test-Path -LiteralPath $script:VaultDir)) {
        New-Item -ItemType Directory -Path $script:VaultDir -Force | Out-Null
    }
    return $script:LogPath
}

# Append one JSON-line event. Never logs password values. Parameter is
# named EventName because $Event is a PowerShell automatic variable.
function Write-VaultEvent {
    param(
        [Parameter(Mandatory)][ValidateSet('init','get','generate','set','vaultkey','remove')][string]$EventName,
        [Parameter(Mandatory)][ValidateSet('hit','miss','ok','error')][string]$Outcome,
        [string]$Username,
        [string]$Detail
    )
    try {
        $rec = [ordered]@{
            ts      = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
            event   = $EventName
            outcome = $Outcome
        }
        if ($Username) { $rec.username = $Username }
        if ($Detail)   { $rec.detail   = $Detail }
        $logPath = Get-VaultLogPath
        # Byte-bounded rotation: caps the live file at LOG_BYTE_LIMIT (1 MB)
        # and keeps .1..10 archives. Test-LogRotationDue throttles the check
        # to a 60 s window, so a tight Write-VaultEvent loop skips the Get-Item.
        if (Get-Command Invoke-LogRotation -ErrorAction SilentlyContinue) {
            $null = Invoke-LogRotation -Path $logPath -Confirm:$false
        }
        Add-Content -LiteralPath $logPath -Value ($rec | ConvertTo-Json -Compress -Depth 3) -Encoding utf8
    } catch {
        Write-Verbose "Vault log write failed: $($_.Exception.Message)"
    }
}

# Read+parse vault.yml, or return the empty shape when the file does not
# exist. An existing file that cannot be opened or parsed throws, also for a
# caller whose error preference is Continue (module functions see the
# session's preference, not the Stop a calling script sets for itself),
# because an empty answer for it would let the next write replace every entry
# the file still holds. A writer holds the lock around this read and its
# write; a preview reads without it.
function Read-VaultUnlocked {
    param([string]$Path = $script:VaultPath, [string]$RepoRoot = $script:RepoRoot)

    try {
        if (-not (Test-Path -LiteralPath $Path -ErrorAction Stop)) {
            return [ordered]@{ users = [ordered]@{} }
        }
        $content = Get-YurunaConfigContent -Id vault -Path $Path -RepoRoot $RepoRoot -ThrowOnError
        if ($content.Count -eq 0) { return [ordered]@{ users = [ordered]@{} } }
        return $content
    } catch {
        throw "Authentication vault '$Path' could not be read: $($_.Exception.GetBaseException().Message)"
    }
}

function Get-VaultSecret {
    <#
    .SYNOPSIS
        Read the secret at a raw vault key without creating an entry.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][ValidatePattern('\A[A-Za-z0-9._-]+\z')][string]$VaultKey,
        [string]$RepoRoot = $script:RepoRoot
    )

    $key = $VaultKey
    $path = Get-YurunaConfigPath -Id vault -RepoRoot $RepoRoot
    Use-YurunaConfigLock -Id vault -Path $path -RepoRoot $RepoRoot -Action {
        $vault = Read-VaultUnlocked -Path $path -RepoRoot $RepoRoot
        $users = $vault['users']
        if ($null -eq $users) { return }
        if ($users -isnot [Collections.IDictionary]) {
            throw "Authentication vault '$path' has an invalid users mapping."
        }
        if (-not $users.Contains($key)) { return }
        $credential = $users[$key]
        if ($credential -isnot [Collections.IDictionary]) {
            throw "Authentication vault '$path' has an invalid credential."
        }
        $password = $credential['password']
        if ($null -ne $password -and $password -isnot [string]) {
            throw "Authentication vault '$path' has an invalid password value."
        }
        return $password
    }
}

# The caller holds the lock.
function Write-VaultUnlocked {
    param([System.Collections.IDictionary]$Vault)
    $null = Set-YurunaConfigDocument -Id vault -Path $script:VaultPath -RepoRoot $script:RepoRoot `
        -Content $Vault -Writer 'authentication-vault' -Confirm:$false
}

# --- REGION: users.yml -- logical -> corporate-identity mapping
function Merge-UsersTemplateEntry {
    <#
    .SYNOPSIS
        Adds template-declared, credential-free logical users that a
        pre-existing runtime users.yml has never seen.
    .DESCRIPTION
        The template is copied exactly once -- on the first call that finds no
        runtime file. A host provisioned before a logical user was added to the
        template therefore never learns that name, and strict mode refuses the
        cycle over a name the operator was never asked about. Service VMs hit
        this first, because each one arrives with its own administrator.

        Only entries carrying no operator meaning are merged: empty vaultKey,
        empty localOsPasswordRef, empty corporate fields. Anything an operator
        could have curated is left alone, so this can neither overwrite a
        mapping nor introduce a secret -- an entry whose template default is
        inert (internal-auth-key with no vaultKey names an un-enrolled host)
        arrives just as inert.

        The append is textual rather than a YAML round-trip because the runtime
        file is operator-editable and a re-render would discard its comments and
        ordering. It is skipped unless 'users:' is the last top-level key, the
        only shape in which appending at end-of-file lands inside that map.
    .OUTPUTS
        None. Best-effort: any failure leaves the file untouched.
    #>
    [CmdletBinding()]
    param()
    if (-not (Test-Path -LiteralPath $script:UsersPath)) { return }
    if (-not (Test-Path -LiteralPath $script:UsersTemplate)) { return }
    try {
        $merge = Update-YurunaConfigDocument -Id users -Path $script:UsersPath -RepoRoot $script:RepoRoot `
            -Writer 'authentication-template' -Confirm:$false
        if ($merge.Wrote -and $merge.Added) {
            Write-VaultEvent -EventName 'init' -Outcome 'ok' -Detail "users.yml gained template entries: $($merge.Added -join ', ')"
        }
    } catch {
        Write-Verbose "users.yml template merge skipped: $($_.Exception.Message)"
    }
}

function Get-UsersTemplateAppend {
    <#
    .SYNOPSIS
        Build a comment-preserving append of new, credential-free users.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$LiveText, $Live, $Template)
    if ($Live -isnot [System.Collections.IDictionary] -or $Template -isnot [System.Collections.IDictionary]) { return }
    if (-not $Template.Contains('users') -or $Template['users'] -isnot [System.Collections.IDictionary]) { return }
    if (-not $Live.Contains('users') -or $Live['users'] -isnot [System.Collections.IDictionary]) { return }
    $liveUsers = $Live['users']

    $lines = $LiveText -split "`r?`n"
    $usersLine = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^users:\s*$') { $usersLine = $i; break }
    }
    if ($usersLine -lt 0) { return }
    for ($i = $usersLine + 1; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^[^\s#]') { return }
    }

    $added = New-Object System.Collections.Generic.List[string]
    $block = New-Object System.Collections.Generic.List[string]
    foreach ($name in $Template['users'].Keys) {
        if ($liveUsers.Contains($name)) { continue }
        $rec = $Template['users'][$name]
        if ($rec -isnot [System.Collections.IDictionary]) { continue }
        $vk = if ($rec.Contains('vaultKey')) { "$($rec['vaultKey'])".Trim() } else { '' }
        $ref = if ($rec.Contains('localOsPasswordRef')) { "$($rec['localOsPasswordRef'])".Trim() } else { '' }
        if ($vk -or $ref) { continue }
        $corp = if ($rec.Contains('corporate')) { $rec['corporate'] } else { $null }
        if ($corp -is [System.Collections.IDictionary]) {
            $curated = @('domain', 'sam', 'upn') | Where-Object { $corp.Contains($_) -and "$($corp[$_])".Trim() }
            if ($curated) { continue }
        }
        $osUser = if ($rec.Contains('localOsUser')) { "$($rec['localOsUser'])" } else { '' }
        [void]$added.Add([string]$name)
        [void]$block.Add("  ${name}:")
        [void]$block.Add("    localOsUser: `"$osUser`"")
        [void]$block.Add('    corporate:')
        [void]$block.Add('      domain: ""')
        [void]$block.Add('      sam: ""')
        [void]$block.Add('      upn: ""')
        [void]$block.Add('    vaultKey: ""')
        [void]$block.Add('    localOsPasswordRef: ""')
    }
    if ($added.Count -eq 0) { return }
    $prefix = if ($LiveText.EndsWith("`n")) { '' } else { [Environment]::NewLine }
    return [pscustomobject]@{
        Added = $added.ToArray()
        Text = $prefix + ($block -join [Environment]::NewLine) + [Environment]::NewLine
    }
}

Register-YurunaConfigPolicy -Name 'append-template-entries' -Merge {
    param($location, $snapshot, $template)
    $null = $location # The merge depends only on the two document snapshots.
    $result = [pscustomobject]@{
        Content = $snapshot.Content; Text = $snapshot.Text; Added = @()
        Removed = @(); Migrated = @(); Obsolete = @(); Replaced = @()
    }
    $append = Get-UsersTemplateAppend -LiveText $snapshot.Text -Live $snapshot.Content -Template $template.Content
    if ($null -ne $append) {
        $result.Text += $append.Text
        $result.Content = ConvertFrom-Yaml -Yaml $result.Text -Ordered -ErrorAction Stop
        $result.Added = $append.Added
    }
    return $result
} -SecretResolver {
    param($entry, $repoRoot)
    Get-VaultSecret -VaultKey $entry -RepoRoot $repoRoot
}

function Read-UsersConfig {
<#
.SYNOPSIS
    Returns the parsed users.yml content (cached). On first call,
    bootstraps users.yml from the committed users.yml.template if the
    runtime file is missing.
.DESCRIPTION
    users.yml maps logical (sequence-level) usernames onto corporate
    identities (Active Directory / Entra / etc.) and onto the vault
    keys that hold the corresponding passwords. The mapping is operator-
    curated; the template ships pre-seeded with the four bundled Yuruna
    logical users (yuuser24, yuuser26, yauser1, ywuser1) plus the four
    service-VM administrators (caching-proxy-service-admin, pool-control-service-admin,
    stash-admin, download-agent-service-admin), all with empty corporate
    fields so the out-of-the-box behavior stays local-only.

    A runtime file that predates an entry gains it through
    Merge-UsersTemplateEntry: the template copy happens only once, so later
    additions would otherwise never reach a host that already has the file.

    The return shape:
        @{ strict = $true; users = @{ <name> = @{ ... } } }
    A missing or malformed file degrades to @{ strict = $true; users = @{} }
    so callers don't have to null-guard; Test-Config.ps1 surfaces the
    parse error separately.
.PARAMETER ReadOnly
    Read the current runtime mapping, or its template when absent, without
    bootstrapping, merging or changing the normal cache. Invalid data throws.
.OUTPUTS
    [hashtable]
#>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([switch]$ReadOnly)
    if ($script:UsersConfig -and -not $ReadOnly) { return $script:UsersConfig }
    # Bootstrap from the committed template on first call.
    if (-not $ReadOnly -and -not (Test-Path -LiteralPath $script:UsersPath)) {
        if (Test-Path -LiteralPath $script:UsersTemplate) {
            try {
                $null = New-YurunaConfigDocument -Id users -Path $script:UsersPath -RepoRoot $script:RepoRoot `
                    -Writer 'authentication-bootstrap' -Confirm:$false
                Write-VaultEvent -EventName 'init' -Outcome 'ok' -Detail 'users.yml bootstrapped from template'
            } catch {
                Write-Warning "Could not bootstrap users.yml from template: $($_.Exception.Message)"
            }
        }
    }
    if (-not $ReadOnly) { Merge-UsersTemplateEntry }
    $path = $script:UsersPath
    if ($ReadOnly -and -not (Test-Path -LiteralPath $path -ErrorAction Stop)) { $path = $script:UsersTemplate }
    $cfg = [ordered]@{ strict = $true; users = [ordered]@{} }
    $exists = if ($ReadOnly) { Test-Path -LiteralPath $path -ErrorAction Stop }
        else { Test-Path -LiteralPath $path }
    if ($exists) {
        try {
            $parsed = Get-YurunaConfigContent -Id users -Path $path -RepoRoot $script:RepoRoot -ThrowOnError
            if ($ReadOnly -and $parsed.Contains('users') -and $parsed['users'] -isnot [System.Collections.IDictionary]) {
                throw 'The user mapping is not an object with a users map.'
            }
            if ($parsed.Contains('strict')) { $cfg.strict = [bool]$parsed['strict'] }
            if ($parsed['users'] -is [System.Collections.IDictionary]) { $cfg.users = $parsed['users'] }
        } catch {
            if ($ReadOnly) { throw "Authentication user mapping '$path' could not be read as a valid users map." }
            Write-Warning "users.yml parse failed ($($_.Exception.Message)); proceeding with empty mapping."
        }
    }
    if (-not $ReadOnly) { $script:UsersConfig = $cfg }
    return $cfg
}

<#
.SYNOPSIS
    Clears the in-process users.yml cache. Use after editing the file
    in a long-running process (host service / dev REPL).
#>
function Reset-UsersConfigCache {
    [CmdletBinding(SupportsShouldProcess)]
    param()
    if (-not $PSCmdlet.ShouldProcess('users.yml cache', 'Reset')) { return }
    $script:UsersConfig = $null
}

# --- REGION: Unreadable state files
# Why this text cannot serve as a state file, or '' when it can. Every
# reader of these files wants a mapping at the root, so anything else -- an
# empty file included -- is the same failure to them.
function Get-AuthStateFileProblem {
    param([AllowNull()][string]$Text)
    $text = "$Text".TrimStart([char]0xFEFF)
    if (-not $text.Trim()) { return 'empty' }
    try { $doc = ConvertFrom-Yaml -Yaml $text -Ordered -ErrorAction Stop } catch { return 'unparseable' }
    if ($doc -isnot [System.Collections.IDictionary]) { return 'not-a-mapping' }
    return ''
}

function Repair-AuthenticationStateFile {
<#
.SYNOPSIS
    Retains an unreadable vault or user mapping in configuration history
    before restarting its current copy.
.DESCRIPTION
    An empty or unparseable state file holds nothing any reader can use: the
    vault and the user mapping read it as no data, and the config gate refuses
    every cycle over it. An interrupted copy can leave zero-byte files under
    their usual names.

    The exact bytes are retained as a previous version, and then:
      users.yml  is recreated from users.yml.template, the local-only mapping
                 a fresh host starts with;
      vault.yml  stays absent, so the vault starts empty and every password it
                 held has to be set again with Set-Password.
    A readable file is never touched. The vault mutex is held throughout, and a
    file counts as damaged only when two reads a moment apart return the same
    bytes, so an editor saving the file concurrently does not cause repair
    to replace a valid mapping.
.OUTPUTS
    [pscustomobject[]] one per repaired file: Name, Path, Problem (empty,
    unparseable or not-a-mapping), BackupPath, Recreated.
#>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject[]], [object[]])]
    param()
    if (-not (Get-Command ConvertFrom-Yaml -ErrorAction SilentlyContinue)) {
        throw 'config-parser-unavailable: powershell-yaml is required to repair authentication state.'
    }
    $cmdlet = $PSCmdlet
    return @(Use-YurunaConfigLock -Id vault -RepoRoot $script:RepoRoot -Path $script:VaultPath -Action {
        $documents = [ordered]@{ vault = $script:VaultPath; users = $script:UsersPath }
        foreach ($id in $documents.Keys) {
            $path = $documents[$id]
            $arguments = @{ Id = $id; Path = $path; RepoRoot = $script:RepoRoot }
            $before = Get-YurunaConfigDocument @arguments -SkipParse
            if (-not $before.Exists) { continue }
            $problem = Get-AuthStateFileProblem -Text $before.Text
            if (-not $problem) { continue }
            Start-Sleep -Milliseconds 500
            $observed = Get-YurunaConfigDocument @arguments -SkipParse
            if ($observed.Revision -cne $before.Revision) { continue }
            if (-not $cmdlet.ShouldProcess($path, "Retain and remove the $problem file")) { continue }
            $removed = Remove-YurunaConfigDocument @arguments -ExpectedRevision $before.Revision `
                -Writer 'authentication-repair' -Confirm:$false
            if (-not $removed.Wrote) { continue }
            $name = [IO.Path]::GetFileName($path)
            $recreated = $false
            if ($id -eq 'users') {
                $script:UsersConfig = $null
                if ([IO.File]::Exists($script:UsersTemplate)) {
                    $seed = New-YurunaConfigDocument @arguments -Writer 'authentication-repair' -Confirm:$false
                    $recreated = [bool]$seed.Wrote
                }
            }
            $backup = $removed.PreviousPath
            Write-VaultEvent -EventName 'init' -Outcome 'ok' -Detail "$name was $problem; retained at $backup"
            [pscustomobject]@{ Name = $name; Path = $path; Problem = $problem; BackupPath = $backup; Recreated = $recreated }
        }
    })
}

# Internal: resolve a logical user to its mapping entry. Returns a normalized
# hashtable with every field present (empty string when unset), so callers
# never null-guard. An undeclared logical user yields a lenient "local-only"
# entry (localOsUser = logical name, no corporate, no vault overrides).
# Strict-mode enforcement happens in Test-Config; this never throws.
function Resolve-UserMapping {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$LogicalUser, [switch]$ReadOnly)
    $cfg = Read-UsersConfig -ReadOnly:$ReadOnly
    $entry = $null
    if ($cfg.users -and $cfg.users.Contains($LogicalUser)) {
        $entry = $cfg.users[$LogicalUser]
        if ($ReadOnly -and $entry -isnot [System.Collections.IDictionary]) {
            throw "Authentication user mapping for '$LogicalUser' is not a valid object."
        }
    }
    $localOsUser = $LogicalUser
    $corpDomain  = ''
    $corpSam     = ''
    $corpUpn     = ''
    $vaultKey    = ''
    $localRef    = ''
    if ($entry -is [System.Collections.IDictionary]) {
        if ($entry.Contains('localOsUser') -and "$($entry['localOsUser'])".Trim()) {
            $localOsUser = [string]$entry['localOsUser']
        }
        if ($entry.Contains('corporate') -and $entry['corporate'] -is [System.Collections.IDictionary]) {
            $c = $entry['corporate']
            if ($c.Contains('domain')) { $corpDomain = [string]$c['domain'] }
            if ($c.Contains('sam'))    { $corpSam    = [string]$c['sam'] }
            if ($c.Contains('upn'))    { $corpUpn    = [string]$c['upn'] }
        }
        if ($entry.Contains('vaultKey'))           { $vaultKey = [string]$entry['vaultKey'] }
        if ($entry.Contains('localOsPasswordRef')) { $localRef = [string]$entry['localOsPasswordRef'] }
    }
    # Render loginUser. DOMAIN\sam wins over UPN when both are populated
    # (what Windows login prompts expect). With no corporate identity,
    # loginUser is localOsUser, keeping the local-only behavior where
    # ${loginUser} renders as e.g. "yuuser26".
    if ($corpDomain -and $corpSam) {
        $loginUser = "$corpDomain\$corpSam"
    } elseif ($corpSam) {
        $loginUser = $corpSam
    } elseif ($corpUpn) {
        $loginUser = $corpUpn
    } else {
        $loginUser = $localOsUser
    }
    return @{
        logicalUser        = $LogicalUser
        localOsUser        = $localOsUser
        loginUser          = $loginUser
        corporateDomain    = $corpDomain
        corporateSam       = $corpSam
        corporateUpn       = $corpUpn
        vaultKey           = $vaultKey
        localOsPasswordRef = $localRef
        declared           = [bool]$entry
    }
}

<#
.SYNOPSIS
    Returns the effective identity for a logical user as a hashtable.
.DESCRIPTION
    Sequences call this via the ${ext:authentication.GetEffectiveUser(...)}
    substitution form when they need any individual field (loginUser,
    localOsUser, ...) by itself. For the common case of "give me the
    login string and the password together", prefer Get-LoginCredential.
.OUTPUTS
    [hashtable] with keys: logicalUser, localOsUser, loginUser,
    corporateDomain, corporateSam, corporateUpn, vaultKey,
    localOsPasswordRef, declared.
#>
function Get-EffectiveUser {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$LogicalUser)
    return (Resolve-UserMapping -LogicalUser $LogicalUser)
}

<#
.SYNOPSIS
    Ensures vault.yml exists. Idempotent: a no-op when the file is
    already present.
.DESCRIPTION
    External-auth simulation requires user state to persist across
    cycles -- the harness must never silently delete users or rotate
    passwords without an explicit Set-Password call. This function
    therefore only creates the file when it is absent; an existing
    vault is left untouched and its contents are reused as-is.

    The 'init' event log distinguishes the two cases via Detail:
      'created'  -- no prior vault file existed, an empty one is written
      'reused'   -- vault file was already present; left untouched
#>
function Initialize-VaultConnection {
    Use-YurunaConfigLock -Id vault -RepoRoot $script:RepoRoot -Path $script:VaultPath -Action {
        # A probe that fails throws: read as absent, it would start an empty
        # vault over the existing one.
        if (Test-Path -LiteralPath $script:VaultPath -ErrorAction Stop) {
            Write-VaultEvent -EventName 'init' -Outcome 'ok' -Detail 'reused'
            return
        }
        Write-VaultUnlocked -Vault @{ users = @{} }
        Write-VaultEvent -EventName 'init' -Outcome 'ok' -Detail 'created'
    }
}

<#
.SYNOPSIS
    Returns a fresh random password drawn from the full mixed-case
    alphanumeric + symbol alphabet. Pure helper, does not touch
    storage.
.DESCRIPTION
    Alphabet covers a-z, A-Z, 0-9, and the common shifted-symbol set
    `!@#$%^&*()-_=+`. Symbols are limited to characters that survive
    every typing back-end (Hyper-V PS/2 scancodes, KVM libvirt
    send-key, VNC/X11 keysyms) and that don't snag YAML scalar
    quoting in vault.yml or cloud-init user-data. Excluded on
    purpose: quoting characters (`'` `"`), backslash, and YAML/shell
    separators (`:` `,` `<` `>` `|` `;` `~` `` ` ``).

    The FIRST character is drawn from alphanumerics only
    ($script:AlphabetLeading): a symbol there -- notably a YAML
    indicator (! @ # % & *) -- makes the serialized vault value need
    single-quote wrapping, which the literal-.Replace cloud-init bake
    then substitutes UNQUOTED into `password: <value>`, mangling
    chpasswd (login impossible) and stalling cloud-init (no guest IP).
    Interior positions keep the full symbol set.

    The 'New-' verb is intentional even though nothing system-level
    mutates: this constructs a fresh value, matching the PowerShell
    convention for object-creation helpers (New-Guid, New-Object),
    which is why PSUseShouldProcessForStateChangingFunctions is
    suppressed.
#>
function New-RandomPassword {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Pure value constructor; does not mutate state.')]
    param([int]$Length = 10)
    if ($Length -lt 1) { throw "Length must be >= 1." }
    $sb = [System.Text.StringBuilder]::new($Length)
    for ($i = 0; $i -lt $Length; $i++) {
        # Position 0 draws from alphanumerics only so the value never needs YAML
        # quoting (see the alphabet comment); interior positions use the full set.
        $pool = if ($i -eq 0) { $script:AlphabetLeading } else { $script:Alphabet }
        $idx = [System.Security.Cryptography.RandomNumberGenerator]::GetInt32(0, $pool.Length)
        [void]$sb.Append($pool[$idx])
    }
    Write-VaultEvent -EventName 'generate' -Outcome 'ok' -Detail "len=$Length"
    return $sb.ToString()
}

# Internal: vault lookup keyed by an explicit vault key (NOT the logical user
# name). Get-Password and Get-LocalOsPassword call it after resolving the key
# via users.yml. AutoGenerate decides what a missing entry means: $true (the
# logical/local-OS path) mints and stores a fresh random password; $false (the
# corporate / operator-supplied path) throws, so Test-Config.ps1 surfaces the
# unpopulated vault key instead of the cycle inventing a password AD rejects.
function Get-PasswordByVaultKey {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$VaultKey,
        [Parameter(Mandatory)][string]$LogicalUser,
        [bool]$AutoGenerate = $true
    )
    $key = $VaultKey
    # $LogicalUser and $AutoGenerate are consumed inside the -Action scriptblock
    # below via closure capture. PSReviewUnusedParameter doesn't follow
    # scriptblock arguments back to the param block, so touch them here.
    $null = $LogicalUser
    $null = $AutoGenerate
    return (Use-YurunaConfigLock -Id vault -RepoRoot $script:RepoRoot -Path $script:VaultPath -Action {
        $vault = Read-VaultUnlocked
        if (-not $vault.Contains('users')) { $vault.users = [ordered]@{} }
        if ($vault.users.Contains($key)) {
            Write-VaultEvent -EventName 'get' -Outcome 'hit' -Username $LogicalUser -Detail "vaultKey=$key"
            return [string]$vault.users[$key].password
        }
        if (-not $AutoGenerate) {
            Write-VaultEvent -EventName 'get' -Outcome 'error' -Username $LogicalUser -Detail "vaultKey=$key missing; operator-supplied entry required"
            throw "Authentication vault has no entry for key '$key' (resolved from logical user '$LogicalUser' via users.yml vaultKey). The vault NEVER auto-generates for an operator-supplied vaultKey -- populate vault.yml[users][$key].password manually with the real corporate password before re-running the cycle."
        }
        $pw = New-RandomPassword
        $vault.users[$key] = [ordered]@{
            password         = $pw
            previousPassword = ''
            updatedUtc       = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
        }
        Write-VaultUnlocked -Vault $vault
        Write-VaultEvent -EventName 'get' -Outcome 'miss' -Username $LogicalUser -Detail "vaultKey=$key"
        return $pw
    })
}

function Get-Password {
<#
.SYNOPSIS
    Returns the password used at the sequence-login prompt for the
    logical user. Routes through users.yml's `vaultKey` indirection.
.DESCRIPTION
    For a logical user X:
      * users.yml entry missing OR empty vaultKey      -> vault[X]
        (today's behavior: auto-generated on first reference)
      * users.yml entry with non-empty vaultKey K      -> vault[K]
        (NEVER auto-generated; throws if the operator hasn't pre-
        populated the entry, so a missing corporate password is a
        cycle-fatal error rather than a silent random-password mint)

    Cloud-init / New-VM.ps1 callers want a DIFFERENT password (the
    one set on the local OS account at provisioning time, independent
    of any corporate identity). Those call Get-LocalOsPassword which
    routes through `localOsPasswordRef` instead.
.PARAMETER Username
    Logical user whose vaultKey mapping selects the credential.
.PARAMETER ReadOnly
    Read without file initialization, password generation or audit writes.
    A missing automatic credential returns null as a planned creation; an
    explicitly mapped missing credential or unusable stored value throws.
.PARAMETER ProposedSecret
    With ReadOnly, simulate Set-Password writing this nonempty value to the
    raw logical slot. A getter mapped to another slot still reads that slot.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Username,
        [switch]$ReadOnly,
        [string]$ProposedSecret
    )
    $proposed = $PSBoundParameters.ContainsKey('ProposedSecret')
    if ($proposed -and (-not $ReadOnly -or [string]::IsNullOrEmpty($ProposedSecret))) {
        throw 'ProposedSecret requires ReadOnly and a nonempty proposed value.'
    }
    $m = Resolve-UserMapping -LogicalUser $Username -ReadOnly:$ReadOnly
    $key = if ($m.vaultKey) { $m.vaultKey } else { $Username }
    $autoGen = -not $m.vaultKey   # empty vaultKey == legacy auto-gen path
    if ($ReadOnly) {
        # Writers replace the vault atomically. A preview reads its snapshot
        # without creating mutex state, mapping files or audit records.
        try { $vault = Read-VaultUnlocked }
        catch { throw 'Authentication vault could not be read as valid YAML.' }
        if ($vault -isnot [System.Collections.IDictionary] -or
            ($vault.Contains('users') -and $vault.users -isnot [System.Collections.IDictionary])) {
            throw 'Authentication vault does not contain a valid users map.'
        }
        # Set-Password writes the raw logical slot; a mapped getter can still
        # read another slot after that proposed write.
        if ($proposed -and $key -eq $Username) { return $ProposedSecret }
        if ($vault.Contains('users') -and $vault.users.Contains($key)) {
            $entry = $vault.users[$key]
            if ($entry -isnot [System.Collections.IDictionary] -or $entry['password'] -isnot [string] -or
                [string]::IsNullOrEmpty($entry['password'])) {
                throw "Authentication vault contains an unusable credential for key '$key'."
            }
            return $entry['password']
        }
        if (-not $autoGen) {
            throw "Authentication vault has no entry for key '$key' (resolved from logical user '$Username' via users.yml vaultKey)."
        }
        return $null
    }
    return (Get-PasswordByVaultKey -VaultKey $key -LogicalUser $Username -AutoGenerate $autoGen)
}

<#
.SYNOPSIS
    Returns the password to set on the LOCAL OS account during
    cloud-init provisioning. Routes through users.yml's
    `localOsPasswordRef` indirection.
.DESCRIPTION
    Default decoupled behavior:
    `localOsPasswordRef` empty -> vault[logicalUser] auto-generated.
    The local OS account on the transient test VM receives a fresh
    random secret that nobody needs to know; sequence-login uses the
    SEPARATE `vaultKey` indirection so corporate plaintext never lands
    in the local /etc/shadow.

    Operator-coupled behavior: set
    `localOsPasswordRef` = same value as `vaultKey` in users.yml when
    you want the local OS account to share its password with the
    corporate identity (e.g. for emergency console access using the
    operator's known corporate password).
#>
function Get-LocalOsPassword {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Username)
    $m = Resolve-UserMapping -LogicalUser $Username
    $key = if ($m.localOsPasswordRef) { $m.localOsPasswordRef } else { $Username }
    # The local OS account always auto-generates: a named-but-unpopulated
    # vault key still mints one. The asymmetry vs Get-Password is intentional
    # -- this password is ours to own, not one to align with a directory.
    return (Get-PasswordByVaultKey -VaultKey $key -LogicalUser $Username -AutoGenerate $true)
}

<#
.SYNOPSIS
    Returns @{ Username; Password } resolved through users.yml so a
    single substitution covers both the login text and the password.
.DESCRIPTION
    Sequence-side convenience for AD-joined scenarios: the login
    prompt receives the corporate identity (DOMAIN\sam or UPN) and
    the matching password in one resolution call.
#>
function Get-LoginCredential {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$LogicalUser)
    $m = Resolve-UserMapping -LogicalUser $LogicalUser
    $pw = Get-Password -Username $LogicalUser
    return @{ Username = $m.loginUser; Password = $pw }
}

<#
.SYNOPSIS
    Commits a new password as the stored current value for $Username.
.DESCRIPTION
    Plaintext NewPassword is intentional: this vault is the per-cycle
    plaintext store from which cloud-init seeds, console rotation, and
    SSH workloads derive credentials, and SecureString cannot survive
    serialization to vault.yml on disk. The harness runs in a private
    development context (RFC1918 only, gitignored vault, no remote
    serving). The body is a single atomic write under a mutex, and no
    -WhatIf is offered: the caller (sequence runner) cannot cancel
    once the OS has already rotated the password.
#>
function Set-Password {
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Single atomic write; no actionable -WhatIf path for the caller.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSAvoidUsingPlainTextForPassword', '',
        Justification = 'Vault stores plaintext on disk by design; SecureString round-trip would defeat the persistence model.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSAvoidUsingUsernameAndPasswordParams', '',
        Justification = 'Identifier+secret pair stored as a vault entry; PSCredential is not appropriate for a YAML-on-disk vault.')]
    param(
        [Parameter(Mandatory)][string]$Username,
        [Parameter(Mandatory)][string]$NewPassword
    )
    $user = $Username
    $pw   = $NewPassword
    Use-YurunaConfigLock -Id vault -RepoRoot $script:RepoRoot -Path $script:VaultPath -Action {
        $vault = Read-VaultUnlocked
        if (-not $vault.Contains('users')) { $vault.users = [ordered]@{} }
        # Carry the outgoing password into previousPassword before overwriting.
        # A failed cycle leaves vault.yml on disk, where that field shows
        # whether -- and from what -- the password rotated after New-VM created
        # the entry. Empty the first time a user is written.
        $priorPassword = ''
        if ($vault.users.Contains($user)) {
            $priorPassword = [string]$vault.users[$user].password
        }
        $vault.users[$user] = [ordered]@{
            password         = $pw
            previousPassword = $priorPassword
            updatedUtc       = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
        }
        Write-VaultUnlocked -Vault $vault
        $setDetail = if ($priorPassword) { 'rotated' } else { 'created' }
        Write-VaultEvent -EventName 'set' -Outcome 'ok' -Username $user -Detail $setDetail
    }
}

<#
.SYNOPSIS
    Read-only: does vault.yml already hold a non-empty password under VaultKey?
.DESCRIPTION
    Peeks the vault WITHOUT auto-generating or creating anything, so a caller can
    distinguish "a real credential is already stored" from "calling Get-Password
    here would silently mint a junk random password". poolStorage's loud-fail
    pre-check uses this to refuse mounting an SMB share with an auto-generated
    password the NAS would reject. Never writes; returns $false for a missing
    vault, missing key, or empty password, and throws for a vault.yml that
    exists but cannot be read.
#>
function Test-VaultEntry {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$VaultKey)
    $key = $VaultKey
    return (Use-YurunaConfigLock -Id vault -RepoRoot $script:RepoRoot -Path $script:VaultPath -Action {
        $vault = Read-VaultUnlocked
        if (-not $vault.Contains('users')) { return $false }
        if (-not $vault.users.Contains($key)) { return $false }
        $entry = $vault.users[$key]
        if (-not ($entry -is [System.Collections.IDictionary])) { return $false }
        return -not [string]::IsNullOrEmpty([string]$entry['password'])
    })
}

<#
.SYNOPSIS
    Report the vault path and presence of an explicitly mapped credential.
.DESCRIPTION
    Reads the atomically replaced vault and the current user mapping without
    initializing files, writing audit entries, or returning credential values.
#>
function Get-StoredCredentialStatus {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$LogicalUser)

    $mapping = Resolve-UserMapping -LogicalUser $LogicalUser -ReadOnly
    $configured = $false
    if ($mapping.vaultKey) {
        try { $vault = Read-VaultUnlocked }
        catch { throw 'Authentication vault could not be read as valid YAML.' }
        if ($vault -isnot [System.Collections.IDictionary] -or
            ($vault.Contains('users') -and $vault.users -isnot [System.Collections.IDictionary])) {
            throw 'Authentication vault does not contain a valid users map.'
        }
        if ($vault.Contains('users')) {
            $entry = $vault.users[$mapping.vaultKey]
            $configured = $entry -is [System.Collections.IDictionary] -and -not [string]::IsNullOrEmpty([string]$entry['password'])
        }
    }
    return @{ Configured = $configured; Path = $script:VaultPath }
}

<#
.SYNOPSIS
    Set (or create) the vaultKey for a logical user in users.yml. Returns
    $true when the file changed, $false when it was already at $VaultKey (or
    under -WhatIf).
.DESCRIPTION
    Idempotent, structured edit of the runtime users.yml this module reads
    ($script:UsersPath), so the mapping the process resolves and this write
    can never diverge on path. Creates a minimal entry when the logical user
    is absent. Clears the in-process users.yml cache so a later resolve in
    THIS runspace sees the change; a SEPARATE long-running process (the
    host service) keeps its own cached copy until restarted, because
    Import-Extension skips re-import once a module is loaded.

    A non-empty vaultKey is the switch that moves an operator-supplied
    credential (e.g. internal-auth-key) off the auto-generate-junk path onto
    the operator-owned path Get-Password/Test-VaultEntry require.

    An existing users.yml that cannot be read or parsed is refused, never
    replaced by a mapping that holds only this entry.
#>
function Set-UserVaultKey {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$LogicalUser,
        [Parameter(Mandatory)][string]$VaultKey
    )
    # Bootstrap users.yml from the template when the runtime file is absent.
    $null = Read-UsersConfig
    $doc = [ordered]@{ strict = $true; users = [ordered]@{} }
    # An existing mapping that cannot be opened or parsed throws rather than
    # being replaced by a file that holds only this entry.
    $mappingRead = $false
    try {
        $snapshot = Get-YurunaConfigDocument -Id users -Path $script:UsersPath -RepoRoot $script:RepoRoot -NoCache
        $mappingRead = $true
    } catch {
        throw "Authentication user mapping '$($script:UsersPath)' could not be read: $($_.Exception.GetBaseException().Message)"
    }
    # A session preference of SilentlyContinue or Ignore discards that throw
    # when no try/catch above this call catches it, and execution reaches this
    # line; the mapping must still not be replaced. The vault writers need no
    # such check: they read inside Use-YurunaConfigLock, and a throw inside its
    # try/finally leaves the whole locked block, write included.
    if (-not $mappingRead) { return $false }
    if ($snapshot.Exists -and $snapshot.Content.Count -gt 0) { $doc = $snapshot.Content }
    if (-not $doc.Contains('users') -or -not ($doc['users'] -is [System.Collections.IDictionary])) {
        $doc['users'] = [ordered]@{}
    }
    $users = $doc['users']
    if (-not $users.Contains($LogicalUser) -or -not ($users[$LogicalUser] -is [System.Collections.IDictionary])) {
        $users[$LogicalUser] = [ordered]@{
            localOsUser        = ''
            corporate          = [ordered]@{ domain = ''; sam = ''; upn = '' }
            vaultKey           = ''
            localOsPasswordRef = ''
        }
    }
    $entry = $users[$LogicalUser]
    $current = if ($entry.Contains('vaultKey')) { [string]$entry['vaultKey'] } else { '' }
    if ($current -eq $VaultKey) { return $false }
    if (-not $PSCmdlet.ShouldProcess("$script:UsersPath [$LogicalUser].vaultKey", "Set to '$VaultKey'")) {
        return $false
    }
    $entry['vaultKey'] = $VaultKey
    # Replaced under the vault lock, so a reader sees the previous mapping or
    # the new one and never a truncated file. A write that fails throws; under a
    # session preference of SilentlyContinue or Ignore with no try/catch above
    # this call, that throw is discarded at the assignment below and execution
    # goes on. $write then keeps the $null set first, never a same-named
    # variable of an outer scope, and the call records and reports no change.
    $write = $null
    $write = Use-YurunaConfigLock -Id vault -RepoRoot $script:RepoRoot -Path $script:VaultPath -Action {
        Set-YurunaConfigDocument -Id users -Path $script:UsersPath -RepoRoot $script:RepoRoot `
            -Content $doc -ExpectedRevision $snapshot.Revision -Writer 'authentication-vault-key' -Confirm:$false
    }
    if (-not $write.Wrote) { return $false }
    $null = Write-VaultEvent -EventName 'vaultkey' -Outcome 'ok' -Username $LogicalUser -Detail "vaultKey=$VaultKey"
    Reset-UsersConfigCache -Confirm:$false
    return $true
}

<#
.SYNOPSIS
    Delete a vault.yml entry outright. Returns $true when an entry was
    removed, $false when there was nothing to remove (or under -WhatIf).
.DESCRIPTION
    The counterpart to Set-Password for a credential that must not merely be
    overwritten but must stop existing -- a secret migrated to a new key name
    leaves its old copy readable on disk, and two live copies of one secret is
    one more than the vault should hold.

    Removal is not the same as storing an empty password: Test-VaultEntry
    reports $false for both, but an entry left present with an empty password
    still shadows the auto-generate path, so the name resolves to a credential
    that exists and cannot work. Deleting the key restores the honest answer.
.OUTPUTS
    [bool] $true when vault.yml changed.
#>
function Remove-VaultEntry {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$VaultKey)
    # ShouldProcess is asked BEFORE the lock: a confirmation prompt waits on a
    # human, and the vault lock gives up on the named mutex after 30 s.
    if (-not $PSCmdlet.ShouldProcess("vault entry '$VaultKey'", 'Remove')) { return $false }
    # Copied out of the param block because the scriptblock below closes over
    # the defining scope; static analysis does not follow that capture and
    # reads $VaultKey as unused.
    $key = $VaultKey
    return (Use-YurunaConfigLock -Id vault -RepoRoot $script:RepoRoot -Path $script:VaultPath -Action {
        $vault = Read-VaultUnlocked
        if (-not $vault.Contains('users')) { return $false }
        if (-not $vault.users.Contains($key)) { return $false }
        $vault.users.Remove($key)
        Write-VaultUnlocked -Vault $vault
        $null = Write-VaultEvent -EventName 'remove' -Outcome 'ok' -Username $key
        return $true
    })
}

<#
.SYNOPSIS
    Delete a logical user from users.yml. Returns $true when the file changed.
.DESCRIPTION
    Retiring a logical name takes both this and Remove-VaultEntry: the vault
    holds the secret, users.yml holds the name that resolves to it.

    Blanking vaultKey is not a substitute. Get-Password treats an empty
    vaultKey as permission to MINT a random credential under the logical name,
    so a retired entry left behind at vaultKey: "" turns every later resolve of
    that name into a silently auto-generated password -- the failure mode the
    non-empty vaultKey exists to prevent.

    A name still declared in users.yml.template comes back on the next
    Read-UsersConfig, which merges template-declared entries the runtime file
    has never seen. Retiring a name therefore means retiring it from the
    template in the same change, or this write is undone by the next read.
.OUTPUTS
    [bool] $true when users.yml changed.
#>
function Remove-UserEntry {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$LogicalUser)
    # Bootstraps users.yml from the template when the runtime file is absent,
    # so the parse below reads the same file the module resolves against.
    $null = Read-UsersConfig
    try {
        $snapshot = Get-YurunaConfigDocument -Id users -Path $script:UsersPath -RepoRoot $script:RepoRoot -NoCache
    } catch {
        Write-Verbose "Authentication user mapping could not be read: $($_.Exception.Message)"
        return $false
    }
    if (-not $snapshot.Exists) { return $false }
    $doc = $snapshot.Content
    if (-not $doc.Contains('users') -or -not ($doc['users'] -is [System.Collections.IDictionary])) { return $false }
    if (-not $doc['users'].Contains($LogicalUser)) { return $false }
    if (-not $PSCmdlet.ShouldProcess("$script:UsersPath [$LogicalUser]", 'Remove')) { return $false }
    $doc['users'].Remove($LogicalUser)
    # A discarded write error still leaves no success result to audit.
    $write = $null
    $write = Use-YurunaConfigLock -Id vault -RepoRoot $script:RepoRoot -Path $script:VaultPath -Action {
        Set-YurunaConfigDocument -Id users -Path $script:UsersPath -RepoRoot $script:RepoRoot `
            -Content $doc -ExpectedRevision $snapshot.Revision -Writer 'authentication-remove-user' -Confirm:$false
    }
    if (-not $write.Wrote) { return $false }
    $null = Write-VaultEvent -EventName 'remove' -Outcome 'ok' -Username $LogicalUser -Detail 'users.yml entry'
    Reset-UsersConfigCache -Confirm:$false
    return $true
}

Export-ModuleMember -Function `
    Initialize-VaultConnection, `
    New-RandomPassword, `
    Get-Password, `
    Get-VaultSecret, `
    Get-LocalOsPassword, `
    Get-LoginCredential, `
    Get-EffectiveUser, `
    Test-VaultEntry, `
    Get-StoredCredentialStatus, `
    Read-UsersConfig, `
    Reset-UsersConfigCache, `
    Repair-AuthenticationStateFile, `
    Set-Password, `
    Set-UserVaultKey, `
    Remove-VaultEntry, `
    Remove-UserEntry
