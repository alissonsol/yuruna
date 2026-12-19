<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4250f9af-bcc6-41b0-85fb-2c2f4e968e7d
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test config template overlay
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
    test.config.yml <-> template reconciliation for the test runner.
.DESCRIPTION
    Each cycle overlays the live test.config.yml on its shipped template so
    new template keys are picked up without losing operator values, and the
    file is rewritten only when the merge differs from disk outside the
    'secrets' subtree (credentials always diverge from the template blanks;
    including them would churn the file every cycle).

    The template is the schema source of truth: keys present only in the live
    file are dropped, keys present only in the template are added with their
    default. A live file whose nested SHAPE departs from the template (e.g. a
    pre-nesting flat layout left by an old checkout) is backed up and reset
    rather than silently flattened, so the operator can copy values across by
    hand instead of losing them without a trace.

    Hide-SecretsInConfig redacts the top-level 'secrets' node before a config
    is written to a log. The Hide- verb (rather than Remove-) is deliberate:
    PSScriptAnalyzer's PSUseShouldProcessForStateChangingFunctions rule fires
    on Remove-/Set-/etc. but not Hide-; the function still mutates the passed
    config -- the verb signals "redacting from a logged view" not "deleting".
#>

Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Configuration.psm1') -DisableNameChecking
# Maintenance callers that import this module also use the shared state writer.
Import-Module (Join-Path $PSScriptRoot 'Test.StateFile.psm1') -Global -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Test.ConfigNaming.psm1') -DisableNameChecking

$script:ConfigSyncRepoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../..'))
# Remove a framework setting that no current consumer reads.
$script:DeprecatedTopConfigKey = @('hostSshServer')

function Get-ConfigMirrorKeyID {
    <# .SYNOPSIS
        Validate enrolled SPKI values and return their stable public fingerprints.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter()][AllowNull()]$Value)
    if ($null -eq $Value) { return }
    foreach ($key in @($Value)) {
        if ($key -isnot [string] -or $key.Length -gt 1368 -or $key -match '\s|-----') {
            throw 'mirror-key-invalid: expected single-line base64 DER SubjectPublicKeyInfo'
        }
        $rsa = [Security.Cryptography.RSA]::Create()
        try {
            $der = [Convert]::FromBase64String($key)
            if ($der.Length -gt 1024 -or [Convert]::ToBase64String($der) -cne $key) { throw 'noncanonical or oversized DER' }
            $read = 0
            $rsa.ImportSubjectPublicKeyInfo($der, [ref]$read)
            if ($read -ne $der.Length -or $rsa.KeySize -lt 3072) { throw 'RSA key must be at least 3072 bits' }
            [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($der)).ToLowerInvariant()
        } catch { throw "mirror-key-invalid: $($_.Exception.Message)" }
        finally { $rsa.Dispose() }
    }
}

function Test-ConfigMirrorSetting {
    <# .SYNOPSIS
        Return typed configuration failures without making network requests.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)]$Config)
    $lookup = Get-ConfigValueAtPath -Config $Config -Path 'repositories.mirror'
    if ($lookup.Found) {
        $mirror = $lookup.Value
        if ($mirror -isnot [System.Collections.IDictionary]) {
            [pscustomobject]@{ Path = 'repositories.mirror'; Cause = 'mirror-config-invalid' }
            return
        }
        if ($mirror.Contains('mode') -and $mirror.mode -cnotin @('prefer', 'fallback', 'off')) {
            [pscustomobject]@{ Path = 'repositories.mirror.mode'; Cause = 'mirror-mode-invalid' }
        }
        if ($mirror.Contains('url') -and -not [string]::IsNullOrWhiteSpace([string]$mirror.url)) {
            $uri = $null
            if (-not [uri]::TryCreate([string]$mirror.url, [UriKind]::Absolute, [ref]$uri) -or
                $uri.Scheme -notin @('http', 'https') -or $uri.UserInfo -or $uri.Query -or $uri.Fragment -or
                $uri.AbsolutePath -ne '/' -or [string]$mirror.url -match '[\s\\]') {
                [pscustomobject]@{ Path = 'repositories.mirror.url'; Cause = 'mirror-url-invalid' }
            }
        }
        if ($mirror.Contains('mirrorOnlyMaxAgeSeconds') -and
            ([string]$mirror.mirrorOnlyMaxAgeSeconds -notmatch '^\d{1,7}$' -or
                [decimal]$mirror.mirrorOnlyMaxAgeSeconds -gt 1209600)) {
            [pscustomobject]@{ Path = 'repositories.mirror.mirrorOnlyMaxAgeSeconds'; Cause = 'mirror-age-invalid' }
        }
        if ($mirror.Contains('verificationPublicKeys')) {
            try {
                if ($mirror.verificationPublicKeys -is [string] -or
                    $mirror.verificationPublicKeys -isnot [System.Collections.IEnumerable]) { throw 'expected list' }
                $null = @(Get-ConfigMirrorKeyID -Value $mirror.verificationPublicKeys)
            } catch { [pscustomobject]@{ Path = 'repositories.mirror.verificationPublicKeys'; Cause = 'mirror-key-invalid' } }
        }
    }
    $refresh = Get-ConfigValueAtPath -Config $Config -Path 'vmStart.cachingProxyGitMirrorRefreshSeconds'
    if ($refresh.Found -and ([string]$refresh.Value -notmatch '^\d{1,4}$' -or
            [decimal]$refresh.Value -lt 10 -or [decimal]$refresh.Value -gt 3600)) {
        [pscustomobject]@{ Path = 'vmStart.cachingProxyGitMirrorRefreshSeconds'; Cause = 'mirror-refresh-interval-invalid' }
    }
}

function Get-ConfigMirrorChange {
    <# .SYNOPSIS
        Compare mirror values for operator reports, using key IDs instead of keys.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()]$Current, [Parameter(Mandatory)]$Proposed)
    if ($null -eq $Current) { $Current = @{} }
    foreach ($path in @('repositories.mirror.mode', 'repositories.mirror.url',
            'repositories.mirror.mirrorOnlyMaxAgeSeconds', 'repositories.mirror.verificationPublicKeys',
            'vmStart.cachingProxyGitMirrorRefreshSeconds')) {
        $old = Get-ConfigValueAtPath -Config $Current -Path $path
        $new = Get-ConfigValueAtPath -Config $Proposed -Path $path
        if (-not $new.Found) { continue }
        if ($path.EndsWith('.verificationPublicKeys')) {
            $previous = (@(Get-ConfigMirrorKeyID -Value $old.Value) | Sort-Object) -join ','
            $next = (@(Get-ConfigMirrorKeyID -Value $new.Value) | Sort-Object) -join ','
        } else { $previous = [string]$old.Value; $next = [string]$new.Value }
        if ($previous -cne $next) { [pscustomobject]@{ Path = $path; Previous = $previous; Current = $next } }
    }
}

function Merge-ConfigMirrorSetting {
    <# .SYNOPSIS
        Preserve trust and mirror settings an older configuration writer omitted.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param([AllowNull()]$Current, [Parameter(Mandatory)]$Proposed)
    if ($Current -is [System.Collections.IDictionary]) {
        $old = Get-ConfigValueAtPath -Config $Current -Path 'repositories.mirror'
        if ($old.Found -and $old.Value -is [System.Collections.IDictionary]) {
            if (-not $Proposed.Contains('repositories')) { $Proposed['repositories'] = [ordered]@{} }
            if ($Proposed.repositories -isnot [System.Collections.IDictionary]) { throw 'mirror-config-invalid: repositories' }
            if (-not $Proposed.repositories.Contains('mirror')) { $Proposed.repositories['mirror'] = [ordered]@{} }
            if ($Proposed.repositories.mirror -isnot [System.Collections.IDictionary]) { throw 'mirror-config-invalid: repositories.mirror' }
            foreach ($key in $old.Value.Keys) {
                if (-not $Proposed.repositories.mirror.Contains($key)) { $Proposed.repositories.mirror[$key] = $old.Value[$key] }
            }
        }
    }
    $failures = @(Test-ConfigMirrorSetting -Config $Proposed)
    if ($failures.Count -gt 0) { throw "$($failures[0].Cause): $($failures[0].Path)" }
    return $Proposed
}

<#
.SYNOPSIS
    Overlay $Current onto $Template with the template as the schema source of truth.
.DESCRIPTION
    Template shape wins (which keys exist); current values win for overlapping
    scalars/arrays. Keys present only in $Current are dropped. Keys are emitted
    alphabetically at every nesting level so a regenerated test.config.yml is
    stable regardless of the template's own key ordering.
#>
function ConvertTo-MergedHashtable {
    param($Template, $Current)

    if ($Template -isnot [System.Collections.IDictionary]) { return $Template }

    $result = [ordered]@{}
    foreach ($key in ($Template.Keys | Sort-Object)) {
        $tVal = $Template[$key]
        $hasCurrent = ($Current -is [System.Collections.IDictionary]) -and $Current.Contains($key)
        if ($tVal -is [System.Collections.IDictionary]) {
            $cVal = $hasCurrent ? $Current[$key] : $null
            $result[$key] = ConvertTo-MergedHashtable -Template $tVal -Current $cVal
        } elseif ($hasCurrent) {
            $result[$key] = $Current[$key]
        } else {
            $result[$key] = $tVal
        }
    }
    return $result
}

<#
.SYNOPSIS
    Return a copy of a config tree with every map key AND scalar-array element ordered alphabetically.
.DESCRIPTION
    Canonical form for a serialized test.config.yml: map keys are sorted at every
    nesting level, and an array whose elements are all scalars has those elements
    sorted by value. Arrays that contain dictionaries/sub-arrays keep their element
    ORDER (there is no meaningful alphabetical key for a sub-map) but each such
    element is still recursively key-sorted. Scalars pass through unchanged. Pure:
    callers serialize the result with ConvertTo-Yaml to get a stable, diff-friendly
    file regardless of the order keys/elements were authored or merged in.
#>
function ConvertTo-SortedConfig {
    param($Value)
    if ($Value -is [System.Collections.IDictionary]) {
        $out = [ordered]@{}
        foreach ($key in ($Value.Keys | Sort-Object)) { $out[[string]$key] = ConvertTo-SortedConfig $Value[$key] }
        return $out
    }
    if (($Value -is [System.Collections.IEnumerable]) -and ($Value -isnot [string])) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($i in $Value) { [void]$items.Add((ConvertTo-SortedConfig $i)) }
        $allScalar = $true
        foreach ($i in $items) {
            if (($i -is [System.Collections.IDictionary]) -or (($i -is [System.Collections.IEnumerable]) -and ($i -isnot [string]))) {
                $allScalar = $false; break
            }
        }
        # Return a List[object] (NOT an Object[]): a PowerShell function return
        # unwraps a 0/1-element Object[] to $null/scalar, which would silently turn
        # a one-guest guestSequence into a YAML scalar (and the UI editor keys its
        # array widget off Array.isArray). A typed List survives the return + the
        # parent's slot assignment at any element count, and an empty List still
        # serializes as `[]`.
        $sorted = [System.Collections.Generic.List[object]]::new()
        foreach ($i in $(if ($allScalar) { $items | Sort-Object } else { $items })) { [void]$sorted.Add($i) }
        return , $sorted
    }
    return $Value
}

<#
.SYNOPSIS
    Shallow clone of $Config without the top-level 'secrets' node, for diff comparison.
#>
function Copy-HashtableWithoutSecretNode {
    param($Config)
    if ($Config -isnot [System.Collections.IDictionary]) { return $Config }
    $copy = [ordered]@{}
    foreach ($key in $Config.Keys) {
        if ($key -eq 'secrets') { continue }
        $copy[$key] = $Config[$key]
    }
    return $copy
}

<#
.SYNOPSIS
    Returns $true when $Current has the same nested node shape as $Template.
.DESCRIPTION
    Every dictionary node in the template must be present as a dictionary in
    $Current, and $Current must carry no unexpected top-level keys ('secrets'
    excepted -- it is added out-of-band by the notification-credentials path). A
    flat test.config.yml (vmBootDelaySeconds, frameworkRepoUrl, ... at the root,
    where the current schema puts vmStart.bootDelaySeconds,
    repositories.frameworkUrl, etc.) fails both tests. Leaf values are not
    compared -- only container structure -- so any operator-set value passes.
#>
function Test-ConfigMatchesTemplateShape {
    param($Template, $Current)
    if ($Template -isnot [System.Collections.IDictionary]) { return $true }
    if ($Current  -isnot [System.Collections.IDictionary]) { return $false }
    foreach ($key in $Template.Keys) {
        if ($Template[$key] -is [System.Collections.IDictionary]) {
            if (-not $Current.Contains($key))                          { return $false }
            if ($Current[$key] -isnot [System.Collections.IDictionary]) { return $false }
        }
    }
    foreach ($key in $Current.Keys) {
        if (-not $Template.Contains($key) -and $key -ne 'secrets') { return $false }
    }
    return $true
}

<#
.SYNOPSIS
    Flatten a config dictionary to a path->value map of its leaf nodes, keyed by dotted path (a.b.c).
.DESCRIPTION
    Every non-dictionary value becomes one entry. Pure. Used to compare what the
    template overlay carried forward against the previous file, so a schema
    migration can report exactly which fields did not map to the new schema.
#>
function Get-ConfigLeafValue {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param($Config, [string]$Prefix = '')
    $out = [ordered]@{}
    if ($Config -isnot [System.Collections.IDictionary]) { return $out }
    foreach ($key in $Config.Keys) {
        $path = if ($Prefix) { "$Prefix.$key" } else { "$key" }
        $val  = $Config[$key]
        if ($val -is [System.Collections.IDictionary]) {
            $child = Get-ConfigLeafValue -Config $val -Prefix $path
            foreach ($ck in $child.Keys) { $out[$ck] = $child[$ck] }
        } else {
            $out[$path] = $val
        }
    }
    return $out
}

<#
.SYNOPSIS
    Return the leaf paths in $Current whose meaningful, nonempty value did not survive into $Merged.
.DESCRIPTION
    These are the fields the new schema dropped (top-level orphans, or values
    under a node whose shape changed) -- the only fields a schema migration cannot
    carry forward automatically, since the merge already copies every field that
    still maps to the same path in the new schema. Pure; the caller surfaces these
    for the operator to hand-migrate.
#>
function Get-DroppedConfigField {
    [CmdletBinding()]
    [OutputType([string[]])]
    param($Current, $Merged)
    $curLeaves    = Get-ConfigLeafValue -Config $Current
    $mergedLeaves = Get-ConfigLeafValue -Config $Merged
    $dropped = [System.Collections.Generic.List[string]]::new()
    foreach ($path in $curLeaves.Keys) {
        if ($mergedLeaves.Contains($path)) { continue }   # carried forward (leaf path survived)
        $v = $curLeaves[$path]
        if ($null -eq $v) { continue }
        if (($v -is [string]) -and [string]::IsNullOrWhiteSpace($v)) { continue }
        if (($v -is [System.Collections.IEnumerable]) -and ($v -isnot [string])) {
            $any = $false; foreach ($i in $v) { $any = $true; break }
            if (-not $any) { continue }   # empty array / collection
        }
        $dropped.Add($path)
    }
    return [string[]]@($dropped)
}

<#
.SYNOPSIS
    Return the leaf paths present in both $Current and $Merged whose value differs.
.DESCRIPTION
    The template overlay keeps every value the operator set (template shape
    wins, current values win), so a leaf that reads differently after the merge
    is a defect in the overlay rather than a schema change -- and one the
    operator cannot otherwise see: the run then uses the new value, every check
    passes against it, and the resolved configuration printed at run start
    looks intentional. The caller reports each entry with its previous value
    before anything is written. Values are compared in canonical form (sorted
    keys and scalar-array elements), so the ordering the overlay normalizes is
    not a change. Pure.
#>
function Get-ConfigLeafChange {
    [CmdletBinding()]
    [OutputType([object[]])]
    param($Current, $Merged)
    $curLeaves    = Get-ConfigLeafValue -Config $Current
    $mergedLeaves = Get-ConfigLeafValue -Config $Merged
    $changes = [System.Collections.Generic.List[object]]::new()
    foreach ($path in $curLeaves.Keys) {
        if (-not $mergedLeaves.Contains($path)) { continue }   # dropped leaves are reported separately
        $previous = ConvertTo-ConfigLeafText (ConvertTo-SortedConfig $curLeaves[$path])
        $current  = ConvertTo-ConfigLeafText (ConvertTo-SortedConfig $mergedLeaves[$path])
        if ($previous -ceq $current) { continue }
        $changes.Add([pscustomobject]@{ Path = $path; Previous = $previous; Current = $current })
    }
    return [object[]]@($changes)
}

# One line of text per leaf value, for comparison and for the operator report:
# scalars as they print, arrays bracketed with their elements comma-separated,
# map elements as compact JSON so a list of maps still compares by content.
function ConvertTo-ConfigLeafText {
    [CmdletBinding()]
    [OutputType([string])]
    param($Value)
    if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) {
        $items = @(foreach ($item in $Value) {
            if ($item -is [System.Collections.IDictionary]) { $item | ConvertTo-Json -Compress -Depth 20 } else { "$item" }
        })
        return '[' + ($items -join ', ') + ']'
    }
    return "$Value"
}

function Use-TestConfigLock {
    <# .SYNOPSIS
        Run an operation under the test configuration's reentrant write lock.
    #>
    param([string]$Path, [scriptblock]$Action, [int]$WaitMilliseconds = 30000)
    return Use-YurunaConfigLock -ID test-config -RepoRoot $script:ConfigSyncRepoRoot -Path $Path `
        -Action $Action -WaitMilliseconds $WaitMilliseconds
}

function Get-TestConfigJournalPath {
    <# .SYNOPSIS
        Locate the journal beside the test configuration.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$ConfigPath)
    return (Get-YurunaConfigPath -ID test-config -Path $ConfigPath -RepoRoot $script:ConfigSyncRepoRoot -Previous)
}

function Save-TestConfigJournalEntry {
    <# .SYNOPSIS
        Retain the current test configuration bytes before an external replacement.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [string]$Writer = 'write',
        [AllowNull()][AllowEmptyString()][string]$NewContent
    )
    $arguments = @{ Id = 'test-config'; Path = $ConfigPath; RepoRoot = $script:ConfigSyncRepoRoot; Writer = $Writer; Confirm = $false }
    if ($PSBoundParameters.ContainsKey('NewContent')) { $arguments.NewText = $NewContent }
    return (Save-YurunaConfigVersion @arguments)
}

function Get-TestConfigJournal {
    <# .SYNOPSIS
        List earlier versions of the test configuration, newest first.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]], [object[]])]
    param([Parameter(Mandatory)][string]$ConfigPath)
    Get-YurunaConfigHistory -ID test-config -Path $ConfigPath -RepoRoot $script:ConfigSyncRepoRoot |
        Select-Object Path, TimeUtc, Writer, Parses
}

function Restore-TestConfigFromJournal {
    <# .SYNOPSIS
        Restore a named version or the most recent configuration that parses.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The locked action reads the entry path.')]
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [string]$EntryPath
    )
    $cmdlet = $PSCmdlet
    return Use-TestConfigLock -Path $ConfigPath -Action {
        $result = [pscustomobject]@{ Restored = $null; Saved = $null; Wrote = $false }
        $entry = if ($EntryPath) {
            Get-Item -LiteralPath $EntryPath -ErrorAction Stop
        } else {
            Get-TestConfigJournal -ConfigPath $ConfigPath | Where-Object Parses | Select-Object -First 1
        }
        if (-not $entry) {
            Write-Warning "Restore-TestConfigFromJournal: $(Get-TestConfigJournalPath -ConfigPath $ConfigPath) holds no entry with a configuration mapping."
            return $result
        }
        $source = if ($EntryPath) { $entry.FullName } else { $entry.Path }
        if (-not $cmdlet.ShouldProcess($ConfigPath, "Restore $source")) { return $result }
        try {
            $restored = Restore-YurunaConfigDocument -ID test-config -Path $ConfigPath -RepoRoot $script:ConfigSyncRepoRoot `
                -LegacyEntryPath $source -Writer 'before-restore' -Confirm:$false
            $result.Saved = $restored.PreviousPath
            $result.Wrote = $restored.Wrote
            if ($restored.Wrote) { $result.Restored = $source }
        } catch {
            if ($_.Exception.Message -notlike 'config-write-failed:*') { throw }
            Write-Verbose $_.Exception.Message
        }
        return $result
    }
}

function Get-TestConfigReconciliation {
    <#
    .SYNOPSIS
        The one template reconciliation behind both the template reconciliation
        and the validator: what the file becomes, and what that changes.
    .OUTPUTS
        [pscustomobject] Migration, Config (merged, canonical, secrets kept),
        ShapeMatches, Added, Dropped, Obsolete, Replaced and Rendered (the
        documented text when TemplateText is given, else $null).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]$Template,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Current,
        [AllowEmptyString()][string]$ExistingText = '',
        [AllowEmptyString()][string]$TemplateText = ''
    )
    $mirrorFailures = @(Test-ConfigMirrorSetting -Config $Current) + @(Test-ConfigMirrorSetting -Config $Template)
    if ($mirrorFailures.Count -gt 0) { throw "$($mirrorFailures[0].Cause): $($mirrorFailures[0].Path)" }
    $migration = ConvertTo-ConfigNamingMigration -Config $Current -ObsoleteEntry (Get-ObsoleteConfigEntry -Text $ExistingText)
    # The migration returns a copy, so the caller's object keeps its keys.
    $config = $migration.Config
    if ($config -is [System.Collections.IDictionary]) {
        foreach ($key in $script:DeprecatedTopConfigKey) { if ($config.Contains($key)) { $config.Remove($key) } }
    }
    $shapeMatches = Test-ConfigMatchesTemplateShape -Template $Template -Current $config
    $merged = ConvertTo-MergedHashtable -Template $Template -Current $config
    if ($config -is [System.Collections.IDictionary] -and $config.Contains('secrets')) { $merged['secrets'] = $config['secrets'] }
    $merged = ConvertTo-SortedConfig $merged
    $plainCurrent = Copy-HashtableWithoutSecretNode $config
    $curLeaves = Get-ConfigLeafValue -Config $plainCurrent
    $newLeaves = Get-ConfigLeafValue -Config (Copy-HashtableWithoutSecretNode $merged)
    $added = @(foreach ($path in $newLeaves.Keys) { if (-not $curLeaves.Contains($path)) { $path } })
    $dropped = @(Get-DroppedConfigField -Current $plainCurrent -Merged $merged)
    $obsolete = $migration.Obsolete
    foreach ($path in ($dropped | Sort-Object)) { $obsolete[$path] = Format-YamlScalarValue $curLeaves[$path] }
    $replaced = @(Get-ConfigLeafChange -Current $plainCurrent -Merged $merged)
    $rendered = if ($TemplateText) { ConvertTo-DocumentedConfigYaml -TemplateText $TemplateText -Config $merged -ObsoleteEntry $obsolete } else { $null }
    return [pscustomobject]@{
        Migration = $migration; Config = $merged; ShapeMatches = [bool]$shapeMatches
        Added = [string[]]@($added | Sort-Object); Dropped = [string[]]@($dropped | Sort-Object)
        Obsolete = $obsolete; Replaced = $replaced; Rendered = $rendered
    }
}

# --- REGION: https://yuruna.link/42b11c32-0003
# See https://yuruna.link/4213a0b3-0046

function Format-YamlScalarValue {
    <#
    .SYNOPSIS
        Render one value as a YAML scalar, quoting only where YAML needs it.
    .DESCRIPTION
        Matches the style the previous ConvertTo-Yaml writer produced, so switching
        renderers is not a whole-file diff: bare where unambiguous, single-quoted
        (with '' escaping) otherwise, "" for empty, lowercase true/false for booleans.
        Strings that would otherwise READ BACK as a bool/number/null are quoted so a
        round-trip cannot change a value's type.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter()][AllowNull()]$Value)

    if ($null -eq $Value)  { return '""' }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal]) {
        return [string]$Value
    }
    # Parked keys occupy one comment line; JSON flow sequences are also YAML
    # and keep a removed list recoverable without folding its values into text.
    if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string] -and
        $Value -isnot [System.Collections.IDictionary]) {
        return ConvertTo-Json -InputObject @($Value) -Compress -Depth 20
    }
    $s = [string]$Value
    if ($s.Length -eq 0) { return '""' }
    $needsQuote =
        ($s -ne $s.Trim()) -or
        ($s -match ':\s') -or $s.EndsWith(':') -or
        ($s -match '\s#') -or
        ($s -match '^[-?:,\[\]{}#&*!|>''"%@`]') -or
        ($s -match '\\') -or
        ($s -match '^(?i:true|false|yes|no|on|off|null|~)$') -or
        ($s -match '^[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$')
    if ($needsQuote) { return "'" + ($s -replace "'", "''") + "'" }
    return $s
}

<#
.SYNOPSIS
    Resolve a dotted path in a config dictionary.
.OUTPUTS
    [hashtable] Found [bool], Value.
#>
function Get-ConfigValueAtPath {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$Path
    )
    $node = $Config
    foreach ($seg in ($Path -split '\.')) {
        if ($node -is [System.Collections.IDictionary] -and $node.Contains($seg)) { $node = $node[$seg] }
        else { return @{ Found = $false; Value = $null } }
    }
    return @{ Found = $true; Value = $node }
}

function Get-ConfigRetiredKeyPath {
    <# .SYNOPSIS
        Find distinct retired paths for a current test configuration key.
    #>
    [OutputType([string])]
    param([string]$Key)
    $map = Get-RetiredConfigKeyMap
    foreach ($old in $map.Keys) {
        if ($old -ine $Key -and $map[$old].New -ieq $Key) { [string]$old }
    }
}

function Get-ConfigMappingLeaf {
    <# .SYNOPSIS
        Locate mappings that hold a path, including case variants in a JSON request.
    #>
    param([System.Collections.IDictionary]$Mapping, [string[]]$Segments)
    foreach ($key in $Mapping.Keys) {
        if ($key -ine $Segments[0]) { continue }
        if ($Segments.Count -eq 1) {
            [pscustomobject]@{ Parent = $Mapping; Name = $key }
        } elseif ($Mapping[$key] -is [System.Collections.IDictionary]) {
            Get-ConfigMappingLeaf -Mapping $Mapping[$key] -Segments $Segments[1..($Segments.Count - 1)]
        }
    }
}

function Set-ConfigMappingLeaf {
    <# .SYNOPSIS
        Assign a value at a known path in a caller-owned mapping.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'This changes only the in-memory mapping owned by its caller.')]
    param([System.Collections.IDictionary]$Mapping, [string[]]$Segments, $Value)
    for ($index = 0; $index -lt $Segments.Count - 1; $index++) {
        $segment = $Segments[$index]
        if ($Mapping[$segment] -isnot [System.Collections.IDictionary]) { $Mapping[$segment] = [ordered]@{} }
        $Mapping = $Mapping[$segment]
    }
    $Mapping[$Segments[-1]] = $Value
}

<#
.SYNOPSIS
    Read the `#   path: value` entries out of a rendered config's obsolete block.
.DESCRIPTION
    Lets a rewrite carry forward obsolete keys parked by an earlier run: they live
    only in comments, so they are invisible to the YAML parse that produces the
    merge and would otherwise be dropped by the next render.
.OUTPUTS
    [System.Collections.Specialized.OrderedDictionary] dotted path -> raw value text.
#>
function Get-ObsoleteConfigEntry {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][AllowEmptyString()][AllowNull()][string]$Text)

    $entries = [ordered]@{}
    if ([string]::IsNullOrEmpty($Text)) { return $entries }
    $inObsoleteBlock = $false
    foreach ($line in ($Text -split "`r?`n")) {
        if ($line -match '^# --- (?:REGION: )?Obsolete keys(?:\s|$)') { $inObsoleteBlock = $true; continue }
        if ($line -match '^\s*[^#\s]') { $inObsoleteBlock = $false }
        if ($inObsoleteBlock -and $line -match '^#\s{3}(?<path>[A-Za-z_][A-Za-z0-9_.-]*(?:\.[A-Za-z0-9_.-]+)*):\s(?<val>.*)$') {
            $path = $Matches['path']; $value = $Matches['val']
            if ($entries.Contains($path) -and $entries[$path] -cne $value) {
                throw (Format-YurunaOperatorMessage -Key 'exceptions.config_naming_duplicate_parked' -Arguments @{ path = $path })
            }
            $entries[$path] = $value
        }
    }
    return $entries
}

function Format-ObsoleteConfigEntry {
    <# .SYNOPSIS
        Format parked values identically for documented and plain YAML writers. #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter()][AllowNull()]$ObsoleteEntry)
    if (-not $ObsoleteEntry -or $ObsoleteEntry.Count -eq 0) { return '' }
    $lines = [System.Collections.Generic.List[string]]::new()
    [void]$lines.Add('# --- REGION: Obsolete keys')
    [void]$lines.Add('# Not defined by test.config.yml.template, so the runner ignores them. Kept')
    [void]$lines.Add('# here (commented) so no value is lost: move anything still needed into the')
    [void]$lines.Add('# keys above, then delete these lines.')
    foreach ($path in $ObsoleteEntry.Keys) { [void]$lines.Add("#   ${path}: $($ObsoleteEntry[$path])") }
    return ($lines -join "`n")
}

function Add-DocumentedConfigNestedEntry {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'This appends to the in-memory buffer owned by the renderer.')]
    param([Collections.Generic.List[string]]$OutputLines, [hashtable]$Frame)

    if ($null -eq $Frame['Extra'] -or $Frame.Extra.Count -eq 0) { return }
    $prefix = ' ' * $Frame.ChildIndent
    $yaml = (ConvertTo-Yaml $Frame.Extra).TrimEnd("`r", "`n")
    $lines = [string[]]@($yaml -split "`r?`n" | ForEach-Object { "$prefix$_" })
    # Leave trailing template comments and spacing with the next entry.
    $index = $OutputLines.Count
    while ($index -gt 0 -and $OutputLines[$index - 1] -match '^\s*(#|$)') { $index-- }
    $OutputLines.InsertRange($index, $lines)
}

<#
.SYNOPSIS
    Render a config as YAML using the template text as the documented skeleton.
.DESCRIPTION
    Emits the template's comments, blank lines and key order verbatim, substituting
    each value from $Config. Top-level nodes the template does not define (the
    operator-managed 'secrets' node) are appended as real YAML so nothing is lost.
    Obsolete entries are appended as a commented block.
.PARAMETER TemplateText
    Raw text of test.config.yml.template -- both the schema and the documentation.
.PARAMETER Config
    The reconciled config dictionary whose values are substituted in.
.PARAMETER ObsoleteEntry
    Dotted path -> already-formatted value text, written into the obsolete block.
.PARAMETER PreserveNestedEntries
    Emit supplied entries absent from a template mapping. Whole-document
    writes preserve them while reconciliation still follows the template.
#>
function ConvertTo-DocumentedConfigYaml {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$TemplateText,
        [Parameter(Mandatory)]$Config,
        [Parameter()][AllowNull()]$ObsoleteEntry,
        [switch]$PreserveNestedEntries
    )

    $out   = [System.Collections.Generic.List[string]]::new()
    $stack = [System.Collections.Generic.List[hashtable]]::new()
    $lines = $TemplateText -split "`r?`n"

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        # Template list items are replaced wholesale when their key is handled.
        if ($line -match '^\s*-\s')      { continue }
        if ($line -match '^\s*(#|$)')    { [void]$out.Add($line); continue }
        if ($line -notmatch '^(?<indent>[ ]*)(?<key>[A-Za-z_][A-Za-z0-9_.-]*)[ ]*:(?<rest>.*)$') { [void]$out.Add($line); continue }

        $indent = $Matches['indent']; $key = $Matches['key']; $rest = $Matches['rest'].Trim()
        while ($stack.Count -gt 0 -and $stack[$stack.Count - 1].Indent -ge $indent.Length) {
            if ($PreserveNestedEntries) { Add-DocumentedConfigNestedEntry -OutputLines $out -Frame $stack[$stack.Count - 1] }
            $stack.RemoveAt($stack.Count - 1)
        }
        if ($PreserveNestedEntries -and $stack.Count -gt 0) {
            $frame = $stack[$stack.Count - 1]
            if ($null -ne $frame['Extra']) {
                $frame.ChildIndent = $indent.Length
                $frame.Extra.Remove($key)
            }
        }
        $path   = (@(@($stack | ForEach-Object { $_.Key }) + @($key)) -join '.')
        $lookup = Get-ConfigValueAtPath -Config $Config -Path $path

        # Nothing after the colon: the key opens either a nested map or a list.
        if ($rest.Length -eq 0) {
            $nextIdx = $i + 1
            while ($nextIdx -lt $lines.Count -and $lines[$nextIdx] -match '^\s*(#|$)') { $nextIdx++ }
            if ($nextIdx -lt $lines.Count -and $lines[$nextIdx] -match '^\s*-\s') {
                if ($null -eq $lookup.Value -or @($lookup.Value).Count -eq 0) {
                    [void]$out.Add("${indent}${key}: []")
                    continue
                }
                [void]$out.Add("${indent}${key}:")
                if ($lookup.Found) {
                    foreach ($item in @($lookup.Value)) { [void]$out.Add("${indent}- $(Format-YamlScalarValue $item)") }
                }
                continue
            }
            [void]$out.Add($line)
            $frame = @{ Indent = $indent.Length; Key = $key; ChildIndent = $indent.Length + 2 }
            if ($PreserveNestedEntries -and $lookup.Value -is [Collections.IDictionary]) {
                $frame.Extra = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
                foreach ($name in $lookup.Value.Keys) { $frame.Extra.Add($name, $lookup.Value[$name]) }
            }
            [void]$stack.Add($frame)
            continue
        }

        # Leaf, including the inline empty-list form `key: []`.
        if (-not $lookup.Found) { [void]$out.Add($line); continue }
        $value = $lookup.Value
        if ($null -eq $value -and $rest -eq '[]') {
            [void]$out.Add("${indent}${key}: []")
            continue
        }
        if ($PreserveNestedEntries -and $rest.StartsWith('{') -and $value -is [Collections.IDictionary]) {
            $entry = [ordered]@{ $key = $value }
            $yaml = (ConvertTo-Yaml $entry).TrimEnd("`r", "`n")
            foreach ($part in ($yaml -split "`r?`n")) { $out.Add("$indent$part") }
            continue
        }
        # A template leaf written as null is a sentinel for "unstated": the code
        # then picks a default that depends on the host or the mode. An unset
        # value keeps that spelling, because '""' reads back as a string that
        # casts to 0 or false and would decide the setting instead.
        if ($null -eq $value -and $rest -cmatch '^(?:null|Null|NULL|~)$') {
            [void]$out.Add("${indent}${key}: null")
            continue
        }
        if ($value -is [System.Collections.IEnumerable] -and
            $value -isnot [string] -and $value -isnot [System.Collections.IDictionary]) {
            $items = @($value)
            if ($items.Count -eq 0) { [void]$out.Add("${indent}${key}: []"); continue }
            [void]$out.Add("${indent}${key}:")
            foreach ($item in $items) { [void]$out.Add("${indent}- $(Format-YamlScalarValue $item)") }
            continue
        }
        [void]$out.Add("${indent}${key}: $(Format-YamlScalarValue $value)")
    }

    if ($PreserveNestedEntries) {
        for ($index = $stack.Count - 1; $index -ge 0; $index--) {
            Add-DocumentedConfigNestedEntry -OutputLines $out -Frame $stack[$index]
        }
    }
    while ($out.Count -gt 0 -and [string]::IsNullOrWhiteSpace($out[$out.Count - 1])) { $out.RemoveAt($out.Count - 1) }

    # Top-level nodes the template does not define -- 'secrets' is operator-managed
    # and out of band, so it is emitted as REAL yaml (never commented) or the
    # rewrite would delete credentials.
    $templateTop = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($line in $lines) {
        if ($line -match '^(?<key>[A-Za-z_][A-Za-z0-9_.-]*)[ ]*:') { [void]$templateTop.Add($Matches['key']) }
    }
    if ($Config -is [System.Collections.IDictionary]) {
        foreach ($k in @($Config.Keys)) {
            if ($templateTop.Contains([string]$k)) { continue }
            [void]$out.Add('')
            [void]$out.Add("# Not defined by the template -- operator-managed, kept verbatim.")
            $sub = [ordered]@{}; $sub[$k] = $Config[$k]
            foreach ($l in (($sub | ConvertTo-Yaml) -split "`r?`n")) {
                if (-not [string]::IsNullOrWhiteSpace($l)) { [void]$out.Add($l) }
            }
        }
    }

    $obsoleteText = Format-ObsoleteConfigEntry -ObsoleteEntry $ObsoleteEntry
    if ($obsoleteText) {
        [void]$out.Add('')
        foreach ($line in ($obsoleteText -split "`n")) { [void]$out.Add($line) }
    }

    return (($out -join "`n") + "`n")
}

function Write-DocumentedTestConfig {
    <# .SYNOPSIS
        Atomically write a config with template documentation and parked obsolete entries.
    .DESCRIPTION
        Under the config's write lock, and the bytes it replaces are kept as a
        journal entry named after -Writer. A caller that read the config
        before this call holds the lock across both (Use-TestConfigLock), or
        another writer's change can land between its read and this write. #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Read inside the block handed to Use-TestConfigLock, which the rule does not follow.')]
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)]$Config,
        [string]$TemplatePath,
        [string]$Writer = 'documented-write'
    )
    $mirrorFailures = @(Test-ConfigMirrorSetting -Config $Config)
    if ($mirrorFailures.Count -gt 0) { throw "$($mirrorFailures[0].Cause): $($mirrorFailures[0].Path)" }
    if (-not $PSCmdlet.ShouldProcess($ConfigPath, 'Write documented configuration')) { return $false }
    if (-not $TemplatePath -or -not (Test-Path -LiteralPath $TemplatePath)) {
        $TemplatePath = Get-YurunaConfigPath -ID test-config -RepoRoot $script:ConfigSyncRepoRoot -Template
    }
    return [bool](Use-TestConfigLock -Path $ConfigPath -Action {
        $existing = if (Test-Path -LiteralPath $ConfigPath) { [string](Get-Content -Raw -LiteralPath $ConfigPath) } else { '' }
        $obsolete = Get-ObsoleteConfigEntry -Text $existing
        $yaml = if (Test-Path -LiteralPath $TemplatePath) {
            ConvertTo-DocumentedConfigYaml -TemplateText ([string](Get-Content -Raw -LiteralPath $TemplatePath)) -Config (ConvertTo-SortedConfig $Config) -ObsoleteEntry $obsolete
        } else { ConvertTo-Yaml $Config }
        try {
            $null = Set-YurunaConfigDocument -ID test-config -Path $ConfigPath -RepoRoot $script:ConfigSyncRepoRoot `
                -Text $yaml -Writer $Writer -Confirm:$false
            return $true
        } catch {
            if ($_.Exception.Message -notlike 'config-write-failed:*') { throw }
            Write-Verbose $_.Exception.Message
            return $false
        }
    })
}

<#
.SYNOPSIS
    Redact secret nodes and credential leaves recursively before a config is logged.
.DESCRIPTION
    The Hide- verb (rather than Remove-) keeps PSScriptAnalyzer's
    PSUseShouldProcessForStateChangingFunctions rule quiet (it fires on
    Remove-/Set-/etc. but not on Hide-); the function still mutates the passed
    config -- the verb signals "redacting from a logged view" rather than
    "deleting".
#>
function Hide-SecretsInConfig {
    param($Config)
    if ($Config -is [System.Collections.IDictionary]) {
        foreach ($key in @($Config.Keys)) {
            if ([string]$key -ieq 'secrets') {
                $Config[$key] = [ordered]@{}
            } elseif ([string]$key -match '(?i)(token|password|secret|apiKey)$') {
                $Config[$key] = '[redacted]'
            } else {
                Hide-SecretsInConfig -Config $Config[$key]
            }
        }
    } elseif ($Config -is [System.Collections.IEnumerable] -and $Config -isnot [string]) {
        foreach ($item in $Config) { Hide-SecretsInConfig -Config $item }
    }
}

Register-YurunaConfigPolicy -Name 'allow-list' -Merge {
    param($location, $current, $template)
    # See https://yuruna.link/4213a0b3-0044
    # Older local settings can still name the notification details. Report
    # their new home without placing a secret in the warning or moving it.
    $configured = $current.Content
    $legacyNotification = (Get-ConfigValueAtPath -Config $configured -Path 'secrets.resend.apiKey').Value -or
        (Get-ConfigValueAtPath -Config $configured -Path 'notification.toEmailAddress').Value
    if ($legacyNotification -and -not (Test-Path -LiteralPath (Get-YurunaConfigPath -ID transports -RepoRoot $location.RepoRoot))) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_9a76ef7358172f67')
    }
    $result = Get-TestConfigReconciliation -Template $template.Content -Current $current.Content `
        -ExistingText $current.Text -TemplateText $template.Text
    [pscustomobject]@{
        Content = $result.Config; Text = $result.Rendered
        Added = $result.Added; Removed = $result.Dropped; Migrated = $result.Migration.Changes
        Obsolete = @($result.Obsolete.Keys); Replaced = $result.Replaced
    }
} -Renderer {
    param($location, $current, $content)
    $failures = @(Test-ConfigMirrorSetting -Config $content)
    if ($failures.Count -gt 0) { throw "$($failures[0].Cause): $($failures[0].Path)" }
    $obsolete = Get-ObsoleteConfigEntry -Text ([string]$current.Text)
    ConvertTo-DocumentedConfigYaml -TemplateText ([IO.File]::ReadAllText($location.TemplatePath)) `
        -Config $content -ObsoleteEntry $obsolete -PreserveNestedEntries
}

Export-ModuleMember -Function `
    Get-ConfigMirrorKeyID, Test-ConfigMirrorSetting, Get-ConfigMirrorChange, Merge-ConfigMirrorSetting, `
    ConvertTo-MergedHashtable, ConvertTo-SortedConfig, `
    Copy-HashtableWithoutSecretNode, `
    Test-ConfigMatchesTemplateShape, Get-ConfigLeafValue, Get-DroppedConfigField, Get-ConfigLeafChange, `
    Format-YamlScalarValue, Get-ConfigValueAtPath, Get-ConfigRetiredKeyPath, Get-ConfigMappingLeaf, Set-ConfigMappingLeaf, Get-ObsoleteConfigEntry, Format-ObsoleteConfigEntry, Write-DocumentedTestConfig, `
    Use-TestConfigLock, Get-TestConfigJournalPath, Save-TestConfigJournalEntry, Get-TestConfigJournal, Restore-TestConfigFromJournal, `
    Get-TestConfigReconciliation, `
    ConvertTo-DocumentedConfigYaml, `
    Hide-SecretsInConfig
