<#PSScriptInfo
.VERSION 2026.12.11
.GUID 42c1e552-e3c2-4c54-b73a-ac2577a100fc
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS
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

Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Configuration.psm1') -DisableNameChecking


# ConvertTo-LowerHex (SHA-256 -> lowercase-hex) lives in the leaf Test.Hash module
# so every hashing caller shares one definition; import it -Global so the bare-name
# calls below resolve wherever Test.Config is loaded (including its ad-hoc importers).
Import-Module (Join-Path $PSScriptRoot 'Test.Hash.psm1') -Global -Force

# --- REGION: https://yuruna.link/42d69dfa-0017
# Shared YAML reader for files outside the configuration registry. Cache key is path +
# mtime + SHA-256 of the first 64 KB; -NoCache forces a fresh read.

# Ordinal (case-sensitive) key comparer: the cache is keyed by the resolved absolute
# path, and on a case-sensitive filesystem two paths differing only in case are
# DIFFERENT files that must not share a slot (the default @{} literal is case-
# insensitive). Bounded by a small FIFO cap -- the resolved-config-path set is normally
# small (the sequence files and snippet libraries Test-Config scans), so the cap is a
# safety net against unbounded growth, not a hot path.
$script:TestConfigCacheMax = 64
function Initialize-TestConfigCacheStore {
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseLiteralInitializerForHashtable', '',
        Justification = 'A case-SENSITIVE Ordinal comparer is required so case-distinct paths on a case-sensitive filesystem do not share a cache slot; the @{} literal PSSA prefers here is case-insensitive, so the literal initializer is unusable.')]
    param()
    $script:TestConfigCache      = [System.Collections.Hashtable]::new([System.StringComparer]::Ordinal)
    $script:TestConfigCacheOrder = [System.Collections.Generic.List[string]]::new()
    # The last parse that succeeded per path, kept apart from the freshness
    # cache, and the broken contents already warned about.
    $script:TestConfigLastGood   = [System.Collections.Hashtable]::new([System.StringComparer]::Ordinal)
    $script:TestConfigLastGoodWarned = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
}
Initialize-TestConfigCacheStore

function Get-TestConfigContentHash {
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $cap   = 65536
            $buf   = New-Object byte[] $cap
            $read  = $fs.Read($buf, 0, $cap)
            $sha   = [System.Security.Cryptography.SHA256]::Create()
            try {
                $hash = $sha.ComputeHash($buf, 0, $read)
                return (ConvertTo-LowerHex $hash)
            } finally { $sha.Dispose() }
        } finally { $fs.Dispose() }
    } catch {
        Write-Verbose "Read-TestConfig: content hash compute failed on $Path : $($_.Exception.Message)"
        return ''
    }
}

function Get-TestConfigFreshnessTriple {
    <#
    .SYNOPSIS
        Resolve a config path to its canonical (path, mtime, hash) freshness
        triple used to key the parse cache and validate snapshots.
    .DESCRIPTION
        Returns a hashtable with Path (resolved absolute path), Mtime
        (LastWriteTimeUtc) and Hash (64 KB SHA-256). Caller must have already
        confirmed the file exists; the resolve step below tolerates a null
        Resolve-Path result but the file must be present for Get-Item to succeed.
    .PARAMETER Path
        Absolute or relative path to an existing YAML file.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Hashtable])]
    param([Parameter(Mandatory)][string]$Path)
    # Resolve-Path can return $null for a path the caller's Test-Path confirmed
    # exists -- observed on macOS. Fall back to the input path (already absolute
    # and existing) so the hash + read never receive a null Path, which would
    # otherwise fail Get-TestConfigContentHash's Mandatory -Path bind with a
    # cryptic "Cannot bind argument to parameter 'Path'" that masquerades as a
    # YAML parse error at the call site.
    $resolved = (Resolve-Path -LiteralPath $Path -ErrorAction SilentlyContinue).Path
    if ([string]::IsNullOrEmpty($resolved)) { $resolved = $Path }
    $mtime = (Get-Item -LiteralPath $resolved).LastWriteTimeUtc
    $hash  = Get-TestConfigContentHash -Path $resolved
    return @{ Path = $resolved; Mtime = $mtime; Hash = $hash }
}

function Read-TestConfig {
    <#
    .SYNOPSIS
        Load and parse a YAML config file. Returns an ordered dictionary
        or $null on parse / missing-file errors.
    .DESCRIPTION
        Wraps `Get-Content -Raw | ConvertFrom-Yaml -Ordered` with a
        unified error path and an mtime-keyed cache.
    .PARAMETER Path
        Absolute or relative path to the YAML file.
    .PARAMETER NoCache
        Force a fresh read even when the cache holds an unchanged copy.
        Use for diagnostic / probe call sites where the cost of re-parsing
        is acceptable.
    .PARAMETER ThrowOnError
        Re-throw parse exceptions instead of returning $null. Use when the
        caller cannot tolerate a silent missing/broken config (e.g. the
        outer runner's startup gate).
    .PARAMETER LastGoodOnError
        When the file does not parse or its root is not a mapping, return the
        last configuration this process parsed from the same path, with one
        warning per broken content. A long-lived process that decides from
        the file -- the resident runner -- would otherwise read a half-saved
        edit as no configuration and fall back to defaults, automatic recovery
        off among them. Without a good parse to fall back on it returns $null,
        as without the switch.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$NoCache,
        [switch]$ThrowOnError,
        [switch]$LastGoodOnError,
        # Callers that already computed freshness can pass the triple to avoid
        # hashing the file again.
        [string]$KnownResolvedPath,
        [object]$KnownMtime,
        [string]$KnownHash
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        if ($ThrowOnError) { throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_28b94cd32cbaf4b1' -Arguments @{ path = "$Path" }) }
        return $null
    }
    if ($KnownResolvedPath -and $KnownMtime -and $KnownHash) {
        $resolved = $KnownResolvedPath
        $mtime    = [datetime]$KnownMtime
        $hash     = $KnownHash
    } else {
        $triple   = Get-TestConfigFreshnessTriple -Path $Path
        $resolved = $triple.Path
        $mtime    = $triple.Mtime
        $hash     = $triple.Hash
    }
    if (-not $NoCache -and $script:TestConfigCache.ContainsKey($resolved)) {
        $entry = $script:TestConfigCache[$resolved]
        if ($entry.Mtime -eq $mtime -and $entry.Hash -eq $hash) { return $entry.Config }
    }
    try {
        $parsed = Get-Content -Raw -LiteralPath $resolved -ErrorAction Stop |
            ConvertFrom-Yaml -Ordered -ErrorAction Stop
    } catch {
        if ($ThrowOnError) { throw }
        Write-Verbose "Read-TestConfig: could not parse $resolved : $($_.Exception.Message)"
        if ($LastGoodOnError) { return (Get-TestConfigLastGood -ResolvedPath $resolved -Hash $hash -Problem $_.Exception.Message) }
        return $null
    }
    if ($parsed -isnot [System.Collections.IDictionary]) {
        if ($ThrowOnError) { throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_192d44cf22fa5b5c' -Arguments @{ resolved = "$resolved" }) }
        Write-Verbose "Read-TestConfig: root of $resolved is not a mapping; returning `$null."
        if ($LastGoodOnError) { return (Get-TestConfigLastGood -ResolvedPath $resolved -Hash $hash -Problem 'its root is not a mapping') }
        return $null
    }
    $script:TestConfigLastGood[$resolved] = $parsed
    $script:TestConfigCache[$resolved] = @{ Mtime = $mtime; Hash = $hash; Config = $parsed }
    if (-not $script:TestConfigCacheOrder.Contains($resolved)) { $script:TestConfigCacheOrder.Add($resolved) }
    while ($script:TestConfigCacheOrder.Count -gt $script:TestConfigCacheMax) {
        $evict = $script:TestConfigCacheOrder[0]
        $script:TestConfigCacheOrder.RemoveAt(0)
        [void]$script:TestConfigCache.Remove($evict)
    }
    # A parsed config can contain repository tokens and other credentials.
    # Keep this read in memory; it must not create another credential file.
    return $parsed
}

function Get-TestConfigLastGood {
    <#
    .SYNOPSIS
        The last configuration parsed from a path, for a reader that asked to
        keep it over a file that does not parse; warns once per broken content.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)][string]$ResolvedPath,
        [AllowEmptyString()][string]$Hash = '',
        [AllowEmptyString()][string]$Problem = ''
    )
    if (-not $script:TestConfigLastGood.ContainsKey($ResolvedPath)) { return $null }
    if ($script:TestConfigLastGoodWarned.Add("$ResolvedPath|$Hash")) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.config_last_good_used' -Arguments @{ path = $ResolvedPath; problem = $Problem })
    }
    return $script:TestConfigLastGood[$ResolvedPath]
}

function Clear-TestConfigCache {
    <#
    .SYNOPSIS
        Drop all cached parses. Used by tests; production code should
        rely on the mtime-keyed invalidation instead.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param()
    if ($PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_8f30e6a5ba1ca262'), 'Clear')) {
        Initialize-TestConfigCacheStore
    }
}

function Get-TestConfigValue {
    <#
    .SYNOPSIS
        Read a dotted key path out of a parsed config; returns $null when
        any segment is missing. Removes the repetitive
        `if ($cfg -is [IDictionary] -and $cfg.foo -is [IDictionary] -and ...)`
        chain from call sites.
    .EXAMPLE
        Get-TestConfigValue -Config $cfg -Path 'repositories.projectUrl'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowNull()]$Config,
        [Parameter(Mandatory)][string]$Path
    )
    $node = $Config
    foreach ($segment in ($Path -split '\.')) {
        if ($node -is [System.Collections.IDictionary] -and $node.Contains($segment)) {
            $node = $node[$segment]
        } else {
            return $null
        }
    }
    return $node
}

function Resolve-CleanupVmNamePrefix {
    <#
    .SYNOPSIS
        Return every VM-name prefix the framework may stop and remove.
    .DESCRIPTION
        Single source of truth for "which VMs are disposable", consumed by
        the cycle-start sweep, the teardown sweep and Remove-TestVMFiles.

        The test-VM prefix (vmStart.testVmNamePrefix, default "test-") is
        ALWAYS included, whatever else is configured. A project adds its own
        names through vmStart.cleanupVmNamePrefixes; if that list replaced
        the test prefix instead of extending it, an operator who set it
        would stop sweeping the framework's own guests and they would
        accumulate every cycle -- the exact regression the sweep exists to
        prevent.

        cleanupVmNamePrefixes accepts a list or a bare string, because a
        single-entry YAML list is easy to write as a scalar and silently
        matching nothing would be worse than accepting both.
    .PARAMETER VmStart
        The config's vmStart block. $null or a non-mapping yields the
        default prefix set.
    .OUTPUTS
        [string[]] de-duplicated prefixes, test-VM prefix first.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()]$VmStart)

    $testPrefix = 'test-'
    $extra = @()
    if ($VmStart -is [System.Collections.IDictionary]) {
        if ($VmStart.Contains('testVmNamePrefix') -and $VmStart['testVmNamePrefix']) {
            $testPrefix = [string]$VmStart['testVmNamePrefix']
        }
        if ($VmStart.Contains('cleanupVmNamePrefixes') -and $VmStart['cleanupVmNamePrefixes']) {
            $extra = @($VmStart['cleanupVmNamePrefixes'])
        }
    }
    $ordered = [System.Collections.Generic.List[string]]::new()
    foreach ($p in (@($testPrefix) + $extra)) {
        $value = "$p".Trim()
        # Skip blanks: an empty prefix matches every VM on the host, so a
        # stray "- " in the YAML list must not widen the sweep to include
        # the caching-proxy service and every unrelated guest.
        if (-not $value) { continue }
        if ($ordered -notcontains $value) { [void]$ordered.Add($value) }
    }
    return $ordered.ToArray()
}

function Get-YurunaHostServiceSeed {
    <#
    .SYNOPSIS
        Host-service port for a guest seed, plus the parsed config the
        caller almost always needs next.
    .DESCRIPTION
        Every New-VM.ps1 bakes the host-service address into its guest
        seed. Resolve the runner's selected configuration and read the
        corresponding host or Syzygy service port from it.

        Config is returned alongside Port because the caller that needs the
        port usually needs the document too -- pool storage, brand identity
        and the config-service port all read it. Returning only the port would
        have left those callers parsing the same file a second time, which is
        the duplication this removes rather than a smaller version of it.

        A missing or unparseable config yields DefaultPort and a $null Config.
        That is deliberate: a guest that cannot read the config still boots and
        self-heals its host coordinates, so refusing to build here would turn a
        recoverable condition into a failed cycle.
    .PARAMETER RepoRoot
        Framework repo root for resolving the configuration document.
    .PARAMETER Service
        Host (the default) reads hostService.port. Syzygy reads
        syzygyService.port: the service VMs build from the Syzygy service,
        not from the host service a test guest uses.
    .PARAMETER DefaultPort
        Port to use when the config is absent, unparseable, or silent about
        the port. Defaults to the service's own default: 8080 for the host
        service, 8081 for the Syzygy service.
    .OUTPUTS
        [hashtable] Port (string), Config (IDictionary or $null), ConfigPath.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [ValidateSet('Host', 'Syzygy')][string]$Service = 'Host',
        [string]$DefaultPort
    )

    $configPath = Get-YurunaConfigPath -Id test-config -RepoRoot $RepoRoot
    $config = Get-YurunaConfigContent -Id test-config -RepoRoot $RepoRoot -Path $configPath

    $key = if ($Service -eq 'Syzygy') { 'syzygyService' } else { 'hostService' }
    $port = if ($DefaultPort) { $DefaultPort } elseif ($Service -eq 'Syzygy') { '8081' } else { '8080' }
    if ($config -and $config[$key] -and $config[$key].port) {
        $port = "$($config[$key].port)"
    }

    return @{ Port = $port; Config = $config; ConfigPath = $configPath }
}

Export-ModuleMember -Function Read-TestConfig, Clear-TestConfigCache, Get-TestConfigValue, Get-TestConfigFreshnessTriple, Resolve-CleanupVmNamePrefix, `
    Get-YurunaHostServiceSeed
