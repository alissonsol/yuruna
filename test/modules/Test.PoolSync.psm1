<#PSScriptInfo
.VERSION 2026.12.07
.GUID 4238dc49-0c94-4ba6-a7be-b24343a6ca42
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna pool configuration sync git configured-state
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

# yuruna pool configuration sync (the PULL spine for the multi-host pool harness).
# See ../../docs/pool-admin.md#what-a-pool-is for the reconciliation model
# and why every git call is bounded and credential-prompt-proof. -- Test.PoolSync.psm1

# Wall-clock backstops (seconds) for the git operations. A healthy LAN clone/fetch
# of a tiny configuration repo finishes well under a second; these only cap a wedged or
# unreachable remote. The clone (first run) gets the larger cap.
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Common.psm1') -Global -DisableNameChecking
$script:PoolSyncCloneTimeoutSeconds = 60
$script:PoolSyncFetchTimeoutSeconds = 30

# See https://yuruna.link/4213a0b3-00cc
function Invoke-PoolSyncGitCapture {
    <#
    .SYNOPSIS
        Runs a git command bounded by a wall-clock cap, killing the whole process tree on
        timeout, with stdin closed and every interactive credential path neutralized so a
        hung or prompting remote can never block the loop. Returns a hashtable
        @{ ExitCode; StdOut; StdErr } -- ExitCode is 124 on timeout, or -1 when git could
        not be started (StdOut/StdErr are empty in both of those cases).
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string[]]$ArgumentList,
        [Parameter()][int]$TimeoutSeconds = 30
    )
    $result = Invoke-BoundedNativeCommand -FilePath 'git' -ArgumentList $ArgumentList -TimeoutSeconds $TimeoutSeconds -Environment @{ LC_ALL = 'C'; LANG = 'C'; LANGUAGE = 'C'; GIT_TERMINAL_PROMPT = '0'; GIT_ASKPASS = ''; SSH_ASKPASS = ''; GCM_INTERACTIVE = 'never' } -MaxCapturedChars 262144
    if ($result.Started -and -not (Test-BoundedNativeResultComplete -Result $result)) { $result.ExitCode = 124 }
    return $result
}

function Invoke-PoolSyncGit {
    <#
    .SYNOPSIS
        Exit-code-only wrapper over Invoke-PoolSyncGitCapture (same bounded, credential-
        prompt-proof semantics). Returns the exit code, 124 on timeout, or -1 if git
        could not be started.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][string[]]$ArgumentList,
        [Parameter()][int]$TimeoutSeconds = 30
    )
    return (Invoke-PoolSyncGitCapture -ArgumentList $ArgumentList -TimeoutSeconds $TimeoutSeconds).ExitCode
}

function Test-PoolConfigurationCloneOrigin {
    <#
    .SYNOPSIS
        Returns $false only when the clone at -Path provably has an `origin` that differs
        from -Url. An unreadable origin (not a repository, git unrunnable, timeout) returns
        $true: the caller's own git step then reports the real failure. Without this check a
        clone left over from an earlier configurationGitUrl keeps being fetched and pushed while
        the operator's current URL is silently ignored.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Url
    )
    $r = Invoke-PoolSyncGitCapture -ArgumentList @('-C', $Path, 'remote', 'get-url', 'origin') -TimeoutSeconds 15
    if ($r.ExitCode -ne 0) { return $true }
    $normalize = {
        param([string]$Value)
        $v = ($Value.Trim() -replace '\\', '/').TrimEnd('/')
        if ($v.EndsWith('.git', [StringComparison]::OrdinalIgnoreCase)) { $v = $v.Substring(0, $v.Length - 4) }
        return $v.TrimEnd('/').ToLowerInvariant()
    }
    return ((& $normalize ([string]$r.StdOut)) -ceq (& $normalize $Url))
}

function Resolve-PoolConfigurationStorePath {
    <#
    .SYNOPSIS
        Returns the absolute filesystem path a pool configuration url names, or an empty
        string when the url names a store on another machine.
    .DESCRIPTION
        A scheme (http, https, ssh, git) or an scp-like [user@]host:path names a remote
        store, as git reads it: a colon before any slash, after more than a one-letter
        drive. file:// still names a path and is unwrapped to it. Anything else is a path:
        an absolute one is returned exactly as written, because git matches safe.directory
        against the spelling a store is reached by, and a relative one is resolved against
        the PowerShell location the operator typed it in, not the process directory git
        would use. A drive this session does not have throws, naming the drive.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$ConfigurationGitUrl)
    $target = $ConfigurationGitUrl.Trim()
    if (-not $target) { return '' }
    if ($target -match '^file://') { $target = ([uri]$target).LocalPath }
    elseif ($target -match '^[A-Za-z][A-Za-z0-9+.-]*://' -or $target -match '^[^/\\:]{2,}:') { return '' }
    # Resolved for an absolute path too, so a drive this session lacks fails here and not
    # after a clone's retries. The method call wraps PowerShell's own error; its message is
    # the one that names the drive.
    try { $resolved = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($target) }
    catch { throw $_.Exception.GetBaseException() }
    if ([System.IO.Path]::IsPathFullyQualified($target)) { return $target }
    return [System.IO.Path]::GetFullPath($resolved)
}

function Get-PoolConfigurationStoreGitArgument {
    <#
    .SYNOPSIS
        Returns @{ StorePath; Clone; Push }: the per-command git arguments that let this
        account clone from and push to a store reached as a filesystem path. Both argument
        lists are empty for a remote store.
    .DESCRIPTION
        git refuses a repository whose directory another account owns (safe.directory). A
        store on an SMB share mounted by Windows belongs to the share's account, so a clone
        of it or a push to it ends in exit 128 ('detected dubious ownership'); Linux and
        macOS mounts present the files as the mounting user's. The exception names exactly
        this store and lives only on the command line: nothing is written to any git
        configuration, and the trust it grants equals what Linux and macOS hosts, and the
        pool-control VM's own configuration, already give the share. A clone reads the store
        in its own process, so -c reaches it; a push runs receive-pack as a separate git
        process, so the exception travels in --receive-pack. A fetch needs none, because git
        does not ownership-check upload-pack, and commands that run inside the store name it
        with --git-dir, which git does not ownership-check either.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$ConfigurationGitUrl)
    $store = Resolve-PoolConfigurationStorePath -ConfigurationGitUrl $ConfigurationGitUrl
    if (-not $store) { return @{ StorePath = ''; Clone = @(); Push = @() } }
    # git runs the --receive-pack value through sh (Git for Windows ships its own), so the
    # path is single-quoted and an embedded quote is closed, escaped and reopened.
    $quoted = $store.Replace("'", "'\''")
    return @{
        StorePath = $store
        Clone     = @('-c', "safe.directory=$store")
        Push      = @("--receive-pack=git -c safe.directory='$quoted' receive-pack")
    }
}

function Get-YurunaPoolConfig {
    <#
    .SYNOPSIS
        Returns a normalized pool config object, or $null when the feature is off (no pool
        block, enabled:false unless -IgnoreEnabled, or an empty configurationGitUrl).
    .DESCRIPTION
        Accepts an already-parsed config; otherwise reads test.config.yml via
        the resolved YURUNA_CONFIG_PATH.
        When no parsed config is supplied, Read-TestConfig receives a resolved path;
        omitting its mandatory Path would prompt indefinitely in a headless runner.
        The pool config carries no poolId: membership lives in pools.yml members[].
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter()][AllowNull()]$Config,
        # Return the normalized object even when enabled is false, as long as
        # configurationGitUrl is set -- for pre-flight validation (Test-Config) of the
        # connection before an operator flips enabled to true. The returned
        # object's Enabled field still reflects the real flag. The runner never
        # passes this, so a false enabled stays a no-op there.
        [switch]$IgnoreEnabled
    )
    if (-not $Config) {
        $cfgPath = if ($env:YURUNA_CONFIG_PATH) { $env:YURUNA_CONFIG_PATH } else { $null }
        if (-not [string]::IsNullOrWhiteSpace($cfgPath) -and (Test-Path -LiteralPath $cfgPath) -and
            (Get-Command Read-TestConfig -ErrorAction SilentlyContinue)) {
            try { $Config = Read-TestConfig -Path $cfgPath } catch { Write-Verbose "Read-TestConfig failed: $($_.Exception.Message)" }
        } else {
            Write-Verbose 'Get-YurunaPoolConfig: no -Config and no resolvable YURUNA_CONFIG_PATH; feature off.'
            return $null
        }
    }
    if (-not ($Config -is [System.Collections.IDictionary]) -or -not $Config.Contains('pool')) { return $null }
    $p = $Config['pool']
    if (-not ($p -is [System.Collections.IDictionary])) { return $null }
    $enabled      = ([string]$p['enabled']).Trim() -in @('true', 'yes', 'on', '1')
    $configurationGitUrl = [string]$p['configurationGitUrl']
    $localClone   = [string]$p['localClonePath']
    $pullTimeout  = if ($p['pullTimeoutSeconds']) { [int]$p['pullTimeoutSeconds'] } else { $script:PoolSyncFetchTimeoutSeconds }
    if (-not $enabled -and -not $IgnoreEnabled) { return $null }
    if ([string]::IsNullOrWhiteSpace($configurationGitUrl)) {
        if ($enabled) { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_3ee74fe8c9b60225') }
        return $null
    }
    if ([string]::IsNullOrWhiteSpace($localClone)) {
        $runtimeDir = if ($env:YURUNA_RUNTIME_DIR) { $env:YURUNA_RUNTIME_DIR } else { Join-Path ([System.IO.Path]::GetTempPath()) 'yuruna-runtime' }
        $localClone = Join-Path $runtimeDir 'pool-configuration'
    }
    return [pscustomobject]@{
        Enabled        = $enabled
        ConfigurationGitUrl   = $configurationGitUrl.Trim()
        LocalClonePath = $localClone
        PullTimeoutSeconds = $pullTimeout
    }
}

# --- REGION: ConvertTo-PoolConfigurationSchemaV4
function ConvertTo-PoolConfigurationSchemaV4 {
    <#
    .SYNOPSIS
        Upgrade a pools document to schemaVersion 4 in place.
    .DESCRIPTION
        Converts v2 testSet pairs to repositories and v2/v3 desiredState to
        configuredState. Conflicting state fields fail before any mutation.
        Newer or non-integer versions remain unchanged for schema validation.
    .OUTPUTS
        System.Collections.IDictionary -- the same document instance.
    .LINK
        https://yuruna.link/42010605-0004
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Doc)
    $version = if ($Doc.Contains('schemaVersion')) { $Doc['schemaVersion'] } else { 2 }
    if (-not (($version -is [int]) -or ($version -is [long])) -or $version -gt 4) { return $Doc }
    foreach ($pool in @($Doc['pools'])) {
        if ($pool -isnot [System.Collections.IDictionary] -or -not $pool.Contains('desiredState')) { continue }
        if ($pool.Contains('configuredState') -and [string]$pool['desiredState'] -cne [string]$pool['configuredState']) {
            throw (Format-YurunaOperatorMessage -Key 'exceptions.pool_configuration_state_conflict' -Arguments @{ poolId = [string]$pool['poolId'] })
        }
        if ($version -eq 4) {
            throw (Format-YurunaOperatorMessage -Key 'exceptions.pool_configuration_legacy_state' -Arguments @{ poolId = [string]$pool['poolId'] })
        }
    }
    if ($version -eq 4) { return $Doc }
    foreach ($pool in @($Doc['pools'])) {
        if ($pool -isnot [System.Collections.IDictionary]) { continue }
        if ($version -lt 3) {
            $legacy = $pool['testSet']
            if (($legacy -is [System.Collections.IDictionary]) -and -not $pool.Contains('repositories')) {
                $frameworkUrl = ([string]$legacy['frameworkUrl']).Trim()
                $projectUrl = ([string]$legacy['projectUrl']).Trim()
                if ($frameworkUrl -and $projectUrl) {
                    $pair = [ordered]@{ frameworkUrl = $frameworkUrl; projectUrl = $projectUrl }
                    if ($pool -is [System.Collections.Specialized.OrderedDictionary]) {
                        $pool.Insert(@($pool.Keys).IndexOf('testSet'), 'repositories', $pair)
                    } else { $pool['repositories'] = $pair }
                }
            }
            if ($pool.Contains('testSet')) { $pool.Remove('testSet') }
            if ($pool.Contains('testSets')) { $pool.Remove('testSets') }
        }
        if ($pool.Contains('desiredState')) {
            if (-not $pool.Contains('configuredState')) {
                $configured = $pool['desiredState']
                if ($pool -is [System.Collections.Specialized.OrderedDictionary]) {
                    $pool.Insert(@($pool.Keys).IndexOf('desiredState'), 'configuredState', $configured)
                } else { $pool['configuredState'] = $configured }
            }
            $pool.Remove('desiredState')
        }
    }
    if (($Doc -is [System.Collections.Specialized.OrderedDictionary]) -and -not $Doc.Contains('schemaVersion')) {
        $Doc.Insert(0, 'schemaVersion', 4)
    } else { $Doc['schemaVersion'] = 4 }
    return $Doc
}

# Resolve-YurunaPoolForHost is the PURE core: given parsed pool configuration and this
# host's stable hostId, return the pool object whose members[] contains the hostId
# (the single-source-of-truth lookup), or $null. No I/O; unit-testable.
function Resolve-YurunaPoolForHost {
    <#
    .SYNOPSIS
        The pure core lookup: given parsed pool configuration and this host's stable hostId,
        returns the pool object whose members[] contains the hostId (the single source of
        truth), or $null. No I/O; unit-testable.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter()][AllowNull()]$Configuration,
        [Parameter(Mandatory)][AllowEmptyString()][string]$HostId
    )
    if ([string]::IsNullOrWhiteSpace($HostId)) { return $null }
    if (-not ($Configuration -is [System.Collections.IDictionary]) -or -not $Configuration.Contains('pools')) { return $null }
    # A host belongs to AT MOST one pool (enforced by Add-HostToPool /
    # Test-PoolConfiguration). Collect every pool that lists this hostId so a multi-pool
    # authoring slip is surfaced loudly instead of silently first-match-wins.
    # $poolMatches (NOT $matches -- that shadows PowerShell's automatic regex var).
    $poolMatches = New-Object System.Collections.Generic.List[object]
    foreach ($pool in @($Configuration['pools'])) {
        if (-not ($pool -is [System.Collections.IDictionary])) { continue }
        foreach ($member in @($pool['members'])) {
            # A member entry is either a bare hostId string or a mapping carrying a
            # hostId/name key; normalize to the identity string before comparing, so a
            # structured entry does not silently fail the bare-string assumption. Compare
            # ordinal-exact: hostId is a generated lowercase 42-prefixed hex string (32
            # chars), so an exact match is the correct identity test and a case/format
            # difference is a real authoring error, not a variant to accept.
            $memberId = if ($member -is [System.Collections.IDictionary]) {
                if ($member.Contains('hostId'))  { [string]$member['hostId'] }
                elseif ($member.Contains('name')) { [string]$member['name'] }
                else { '' }
            } else { [string]$member }
            if ([string]::Equals($memberId, $HostId, [System.StringComparison]::Ordinal)) { [void]$poolMatches.Add($pool); break }
        }
    }
    if ($poolMatches.Count -eq 0) { return $null }
    $winner = $poolMatches[0]
    if ($poolMatches.Count -gt 1) {
        $ids = @()
        foreach ($pm in $poolMatches) { $ids += [string]$pm['poolId'] }
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_5a025273229840cf' -Arguments @{ hostId = "$HostId"; join = "$($ids -join ', ')"; poolId = "$([string]$winner['poolId'])" })
    }
    return $winner
}

function Test-PoolConfigurationHasMember {
    <#
    .SYNOPSIS
        Pure: $true when the parsed pool configuration lists at least one member in any pool.
    .DESCRIPTION
        Lets the caller tell "this host is genuinely absent from a populated members[]"
        (a probable hostId authoring typo, worth a warning) apart from "the configuration lists
        no members at all". No I/O; unit-testable.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter()][AllowNull()]$Configuration)
    if (-not ($Configuration -is [System.Collections.IDictionary]) -or -not $Configuration.Contains('pools')) { return $false }
    foreach ($pool in @($Configuration['pools'])) {
        if (($pool -is [System.Collections.IDictionary]) -and @($pool['members']).Count -gt 0) { return $true }
    }
    return $false
}

# Resolve-YurunaPoolConfiguredState is PURE: returns run|paused|drain for a pool
# object, defaulting to 'run' when the pool is $null, the field is absent, or the
# value is unrecognized (fail-safe: an unknown configuration never silently pauses a host).
function Resolve-YurunaPoolConfiguredState {
    <#
    .SYNOPSIS
        Returns run|paused|drain for a pool object, defaulting to 'run' when the pool is
        $null, the field is absent, or the value is unrecognized (fail-safe: an unknown
        configuration never silently pauses a host). Pure; no I/O.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter()][AllowNull()]$Pool)
    if (-not ($Pool -is [System.Collections.IDictionary])) { return 'run' }
    $s = ([string]$Pool['configuredState']).Trim().ToLowerInvariant()
    if ($s -in @('run', 'paused', 'drain')) { return $s }
    return 'run'
}

# ConvertTo-PoolGatingRecord normalizes the operator-authored pools.yml `gating`
# block to the canonical shape carried to the aggregator (via pool.state.json ->
# host.registration.json). An EMPTY block (`gating: {}` or a bare `gating:`) yields
# an empty hashtable -- NOT $null -- so it still signals "alert me, with the schema
# defaults" downstream; the caller passes $null only when the pool authored no gating
# key at all (no alerts). Only the known numeric knobs are copied (extra keys dropped).
function ConvertTo-PoolGatingRecord {
    <#
    .SYNOPSIS
        Normalizes the operator-authored pools.yml gating block to the canonical record
        carried to the aggregator (only the known numeric knobs are copied, extra keys
        dropped). An empty block yields an empty ordered record (NOT $null) so it still
        signals "alert with the schema defaults"; the caller passes $null only when the
        pool authored no gating key at all.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary], [System.Collections.Specialized.OrderedDictionary])]
    param([Parameter()][AllowNull()]$Gating)
    $rec = [ordered]@{}
    if ($Gating -is [System.Collections.IDictionary]) {
        if ($Gating.Contains('failuresBeforeAlert'))  { $rec['failuresBeforeAlert']  = [int]$Gating['failuresBeforeAlert'] }
        if ($Gating.Contains('successesBeforeRearm')) { $rec['successesBeforeRearm'] = [int]$Gating['successesBeforeRearm'] }
        if ($Gating['quorum'] -is [System.Collections.IDictionary]) {
            $q = [ordered]@{}
            if ($Gating['quorum'].Contains('healthyThreshold'))     { $q['healthyThreshold']     = [double]$Gating['quorum']['healthyThreshold'] }
            if ($Gating['quorum'].Contains('degradedAfterSeconds')) { $q['degradedAfterSeconds'] = [int]$Gating['quorum']['degradedAfterSeconds'] }
            if ($q.Count -gt 0) { $rec['quorum'] = $q }
        }
    }
    return $rec
}

function ConvertTo-PoolFrameworkRingRecord {
    <#
    .SYNOPSIS
        Normalizes the operator-authored pools.yml frameworkRing block to the record
        pool.state.json carries to the framework update: lowercase canary hostIds and
        the required pass count. $null when the block is absent or not usable, so a
        malformed ring never changes how a host updates.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter()][AllowNull()]$Ring)
    if ($Ring -isnot [System.Collections.IDictionary] -or -not $Ring.Contains('requiredPasses') -or -not $Ring.Contains('canaryMembers')) { return $null }
    $passes = 0
    if (-not [int]::TryParse([string]$Ring['requiredPasses'], [ref]$passes) -or $passes -lt 1) { return $null }
    $canaries = [System.Collections.Generic.List[string]]::new()
    foreach ($member in @($Ring['canaryMembers'])) {
        $id = ([string]$member).Trim().ToLowerInvariant()
        if ($id -match '^42[0-9a-f]{30}$' -and -not $canaries.Contains($id)) { $canaries.Add($id) }
    }
    return [ordered]@{ canaryMembers = @($canaries); requiredPasses = $passes }
}

# Write-YurunaPoolState persists the per-cycle pull result to
# runtime/pool.state.json so the FRESH inner-runner process (which writes the host
# registration record) can stamp the derived poolId + gating without re-pulling --
# the filesystem is the cross-process channel (the inner process does not inherit the
# outer's $global). Atomic via Test.StateFile when available, else a direct write.
# Gating is null when the pool authored none (so registration carries no gating ->
# the aggregator observes the pool's gauges but never pages it).
function Write-YurunaPoolState {
    <#
    .SYNOPSIS
        Persists the per-cycle pull result to runtime/pool.state.json so the fresh
        inner-runner process can stamp the derived poolId + gating without re-pulling --
        the filesystem is the cross-process channel. Atomic via Test.StateFile when
        available, else a direct write. Returns $true on success. Gating is null when the
        pool authored none.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter()][AllowNull()][string]$PoolId,
        [Parameter(Mandatory)][string]$ConfiguredState,
        [Parameter(Mandatory)][bool]$ConfigurationOk,
        [Parameter()][AllowNull()]$Gating,
        [Parameter()][AllowNull()][string]$PoolGuid,
        # The normalized frameworkRing record, or $null when the pool authored none.
        [Parameter()][AllowNull()]$FrameworkRing
    )
    $runtimeDir = $env:YURUNA_RUNTIME_DIR
    if ([string]::IsNullOrWhiteSpace($runtimeDir)) { return $false }
    $path = Join-Path $runtimeDir 'pool.state.json'
    if (-not $PSCmdlet.ShouldProcess($path, (Format-YurunaOperatorMessage -Key 'runner.operator_566ac18cb90d8da9'))) { return $false }
    $state = [ordered]@{
        poolId       = $PoolId
        poolGuid     = $PoolGuid
        configuredState = $ConfiguredState
        configurationOk     = $ConfigurationOk
        gating       = $Gating
        lastSyncUtc  = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    }
    # Written only for a pool that authored a ring, so every other pool's state
    # file keeps its existing shape.
    if ($null -ne $FrameworkRing) { $state['frameworkRing'] = $FrameworkRing }
    if (Get-Command Write-YurunaStateFileJson -ErrorAction SilentlyContinue) {
        return [bool](Write-YurunaStateFileJson -Path $path -InputObject $state -Depth 4 -Confirm:$false)
    }
    try {
        [System.IO.File]::WriteAllText($path, ($state | ConvertTo-Json -Depth 4 -Compress), [System.Text.UTF8Encoding]::new($false))
        return $true
    } catch { Write-Verbose "Write-YurunaPoolState failed: $($_.Exception.Message)"; return $false }
}

# Write-YurunaPoolManifest persists the resolved pool's framework and project
# repositories to runtime/pool.manifest.json so the FRESH inner-runner process
# can override its repositories.frameworkUrl / repositories.projectUrl for the
# cycle. Atomic write, same cross-process channel as pool.state.json. When the
# pool is $null or does not carry both URLs, any stale manifest is DELETED so
# the inner falls back to the host's own repositories config. Best-effort.
function Write-YurunaPoolManifest {
    <#
    .SYNOPSIS
        Persists the resolved pool's repositories (frameworkUrl + projectUrl) to
        runtime/pool.manifest.json so the fresh inner-runner overrides its repo URLs for
        the cycle. When the pool is $null or does not carry both URLs, any stale manifest
        is deleted so the inner falls back to the host's own repositories config.
        Best-effort; returns $true only when a manifest was written.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter()][AllowNull()]$Pool,
        # autoEnrollment.targetPoolId from the configuration doc, when the store
        # declares one. Supplied by the caller because only it has read the
        # document; empty on every store that has not opted into auto-enrollment,
        # which makes the guard below inert.
        [Parameter()][AllowEmptyString()][string]$AutoEnrollTargetPoolId = ''
    )
    $runtimeDir = $env:YURUNA_RUNTIME_DIR
    if ([string]::IsNullOrWhiteSpace($runtimeDir)) { return $false }
    $path = Join-Path $runtimeDir 'pool.manifest.json'
    $repositories = if ($Pool -is [System.Collections.IDictionary]) { $Pool['repositories'] } else { $null }
    # Defense in depth for the target-pool rule. Test-PoolConfiguration and
    # Set-PoolRepository.ps1 both refuse repositories on the auto-enrollment
    # target pool, but neither runs on this host: a hand-edited store would
    # otherwise reach here and repoint the host. Ignore them loudly rather than
    # obey them -- a host that lands in the target pool automatically must keep
    # running its own project.
    if ($repositories -and $AutoEnrollTargetPoolId -and ([string]$Pool['poolId'] -eq $AutoEnrollTargetPoolId)) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_68f76316350291c3' -Arguments @{ poolId = "$($Pool['poolId'])" })
        $repositories = $null
    }
    # Both URLs must be non-blank. The runner never validates the store against
    # its schema, and a manifest without a usable pair would still mark the
    # cycle as pooled (host-scoped VM names) while the inner runner kept the
    # host's own repositories.
    $frameworkUrl = ''
    $projectUrl   = ''
    if ($repositories -is [System.Collections.IDictionary]) {
        $frameworkUrl = "$($repositories['frameworkUrl'])".Trim()
        $projectUrl   = "$($repositories['projectUrl'])".Trim()
    }
    if (-not $frameworkUrl -or -not $projectUrl) {
        if ((Test-Path -LiteralPath $path) -and $PSCmdlet.ShouldProcess($path, (Format-YurunaOperatorMessage -Key 'runner.operator_8c18f9a4318c42b8'))) {
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
        return $false
    }
    if (-not $PSCmdlet.ShouldProcess($path, (Format-YurunaOperatorMessage -Key 'runner.operator_6fc9e3d7a9f00bc4'))) { return $false }
    # The fresh inner-runner process reads this object and nothing else from
    # the configuration, so these key names are a contract with the "Pooled repos
    # override" region of Test.RunnerInnerLoop.psm1.
    $manifest = [ordered]@{
        poolId       = [string]$Pool['poolId']
        poolGuid     = [string]$Pool['poolGuid']
        repositories = [ordered]@{
            frameworkUrl = $frameworkUrl
            projectUrl   = $projectUrl
        }
        config       = if ($Pool['config'] -is [System.Collections.IDictionary]) { $Pool['config'] } else { @{} }
        writtenAtUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    }
    if (Get-Command Write-YurunaStateFileJson -ErrorAction SilentlyContinue) {
        return [bool](Write-YurunaStateFileJson -Path $path -InputObject $manifest -Depth 8 -Confirm:$false)
    }
    try {
        [System.IO.File]::WriteAllText($path, ($manifest | ConvertTo-Json -Depth 8 -Compress), [System.Text.UTF8Encoding]::new($false))
        return $true
    } catch { Write-Verbose "Write-YurunaPoolManifest failed: $($_.Exception.Message)"; return $false }
}

# Sync-YurunaPoolConfiguration is the per-cycle PULL, called IN-PROCESS at the outer
# loop's cycle start. Clone-or-fetch the bare configuration repo (bounded), parse
# pools.yml, find this host's pool by hostId, persist the derived poolId +
# configuredState to runtime/pool.state.json, and RETURN the pool object (or $null).
# Graceful degradation: a remote that is down/unreachable falls back to the
# last-good cloned pools.yml if present (stale-but-safe), else returns $null so the
# host cycles as a single host. Never throws.
function Sync-YurunaPoolConfiguration {
    <#
    .SYNOPSIS
        The per-cycle pull, called in-process at the outer loop's cycle start: clone-or-
        fetch the bare configuration repo (bounded), parse pools.yml, find this host's pool by
        hostId, persist the derived poolId + configuredState to runtime/pool.state.json, and
        return the pool object (or $null). Falls back to the last-good cached pools.yml
        when the remote is unreachable, else cycles as a single host. Never throws.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
        Justification = 'Reads $global:__YurunaHostId -- the cross-host identity channel the entry point sets -- to find this host in pools.yml members[].')]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter()][AllowNull()]$Config,
        [Parameter()][string]$HostId
    )
    $pcfg = Get-YurunaPoolConfig -Config $Config
    if (-not $pcfg -or -not $pcfg.Enabled) {
        $null = Write-YurunaPoolManifest -Pool $null -Confirm:$false   # clear any stale manifest -> inner runs single-host
        return $null   # default-off short-circuit
    }
    if (-not (Get-Command ConvertFrom-Yaml -ErrorAction SilentlyContinue)) {
        Write-Verbose 'Sync-YurunaPoolConfiguration: powershell-yaml not available; skipping.'
        $null = Write-YurunaPoolManifest -Pool $null -Confirm:$false   # clear stale manifest -> inner runs single-host
        return $null
    }
    if ([string]::IsNullOrWhiteSpace($HostId)) { $HostId = [string]$global:__YurunaHostId }

    $clone   = $pcfg.LocalClonePath
    $gitDir  = Join-Path $clone '.git'
    $pullOk  = $false
    $rc      = 0
    try {
        if (Test-Path -LiteralPath $gitDir) {
            # The clone is a disposable read-only cache: follow the configured URL when an
            # earlier configurationGitUrl left a different origin behind.
            if (-not (Test-PoolConfigurationCloneOrigin -Path $clone -Url $pcfg.ConfigurationGitUrl)) {
                $null = Invoke-PoolSyncGit -ArgumentList @('-C', $clone, 'remote', 'set-url', 'origin', $pcfg.ConfigurationGitUrl) -TimeoutSeconds 15
            }
            # One wall-clock budget for the whole fetch+reset pull: derive each call's
            # timeout from a single deadline so a slow fetch cannot hand the reset a fresh
            # full PullTimeoutSeconds and let the pair run to ~2x the intended bound.
            $deadlineUtc = [DateTime]::UtcNow.AddSeconds($pcfg.PullTimeoutSeconds)
            $fetchBudget = [Math]::Max(1, [int][Math]::Ceiling(($deadlineUtc - [DateTime]::UtcNow).TotalSeconds))
            $rc = Invoke-PoolSyncGit -ArgumentList @('-C', $clone, 'fetch', '--quiet', 'origin') -TimeoutSeconds $fetchBudget
            if ($rc -eq 0) {
                $resetBudget = [Math]::Max(1, [int][Math]::Ceiling(($deadlineUtc - [DateTime]::UtcNow).TotalSeconds))
                $rc = Invoke-PoolSyncGit -ArgumentList @('-C', $clone, 'reset', '--hard', '--quiet', 'FETCH_HEAD') -TimeoutSeconds $resetBudget
            }
            $pullOk = ($rc -eq 0)
        } else {
            $parent = Split-Path -Parent $clone
            if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
            # The proxy serves static Git files, whose transport cannot perform
            # shallow operations. This configuration repository is intentionally small.
            # A store this session cannot resolve gets no exception; the clone itself then
            # reports the failure the way every other unreachable store is reported.
            $cloneArguments = @()
            try { $cloneArguments = @((Get-PoolConfigurationStoreGitArgument -ConfigurationGitUrl $pcfg.ConfigurationGitUrl).Clone) }
            catch { Write-Verbose "Sync-YurunaPoolConfiguration: cloning without a store exception: $($_.Exception.Message)" }
            $rc = Invoke-PoolSyncGit -ArgumentList ($cloneArguments + @('clone', '--quiet', $pcfg.ConfigurationGitUrl, $clone)) -TimeoutSeconds $script:PoolSyncCloneTimeoutSeconds
            $pullOk = ($rc -eq 0)
        }
    } catch { $rc = -1; Write-Verbose "Sync-YurunaPoolConfiguration: git step threw: $($_.Exception.Message)" }

    $poolsPath = Join-Path $clone 'pools.yml'
    if (-not (Test-Path -LiteralPath $poolsPath)) {
        # No configuration available (first pull failed, nothing cached): behave single-host.
        $null = Write-YurunaPoolState -PoolId $null -ConfiguredState 'run' -ConfigurationOk:$pullOk -Confirm:$false
        $null = Write-YurunaPoolManifest -Pool $null -Confirm:$false   # clear stale manifest -> single-host
        if (-not $pullOk) {
            $why = if ($rc -eq 124) { 'timed out' } elseif ($rc -eq -1) { 'git not runnable' } else { "git rc=$rc" }
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_6a59b18694397dbf' -Arguments @{ configurationGitUrl = "$($pcfg.ConfigurationGitUrl)"; why = "$why" })
        }
        return $null
    }
    if (-not $pullOk) {
        # Surface WHY the pull failed so a real git error (a persistent 128/network
        # failure) is not indistinguishable from a transient timeout in the log.
        $why = if ($rc -eq 124) { 'timed out' } elseif ($rc -eq -1) { 'git not runnable' } else { "git rc=$rc" }
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_2d47f583d26c79d3' -Arguments @{ why = "$why"; poolsPath = "$poolsPath" })
    }

    $configuration = $null
    try {
        $configuration = Get-Content -Raw -LiteralPath $poolsPath | ConvertFrom-Yaml -Ordered
        if ($configuration -is [System.Collections.IDictionary]) {
            $configuration = ConvertTo-PoolConfigurationSchemaV4 -Doc $configuration
            $version = $configuration['schemaVersion']
            if (-not (($version -is [int]) -or ($version -is [long])) -or $version -ne 4) {
                throw (Format-YurunaOperatorMessage -Key 'runner.pool_configuration_schema_unsupported' -Arguments @{ version = $configuration['schemaVersion']; expected = 4 })
            }
        }
    } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_075bc59a36ee3ca1' -Arguments @{ message = "$($_.Exception.Message)" })
        $null = Write-YurunaPoolState -PoolId $null -ConfiguredState 'run' -ConfigurationOk:$false -Confirm:$false
        $null = Write-YurunaPoolManifest -Pool $null -Confirm:$false
        return $null
    }
    $pool = Resolve-YurunaPoolForHost -Configuration $configuration -HostId $HostId
    if (-not $pool -and (Test-PoolConfigurationHasMember -Configuration $configuration)) {
        # pools.yml parsed and lists members, but none is this host: almost always a
        # hostId spelling/case typo in the configuration repo rather than a deliberate exclusion.
        # Surface it so the authoring error is observable instead of silently single-host.
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_47955cec68775797' -Arguments @{ hostId = "$HostId" })
    }
    $poolId   = if ($pool) { [string]$pool['poolId'] } else { $null }
    $poolGuid = if ($pool) { [string]$pool['poolGuid'] } else { $null }
    $state  = Resolve-YurunaPoolConfiguredState -Pool $pool
    # Carry the authored gating policy (the advisory alert thresholds) to the
    # aggregator via pool.state.json -> host.registration.json. $null when the pool
    # authored no gating KEY (the aggregator then never pages it); an empty block is a
    # non-null empty record (alert with the schema defaults).
    $gating = if (($pool -is [System.Collections.IDictionary]) -and $pool.Contains('gating')) {
        ConvertTo-PoolGatingRecord -Gating $pool['gating']
    } else { $null }
    $ring = if (($pool -is [System.Collections.IDictionary]) -and $pool.Contains('frameworkRing')) {
        ConvertTo-PoolFrameworkRingRecord -Ring $pool['frameworkRing']
    } else { $null }
    $null = Write-YurunaPoolState -PoolId $poolId -PoolGuid $poolGuid -ConfiguredState $state -ConfigurationOk:$pullOk -Gating $gating -FrameworkRing $ring -Confirm:$false
    # Publish (or clear, when this host is unpooled or its pool carries no
    # repositories) the pool's framework and project repositories for the
    # inner runner. The target-pool id is read from the same parsed document so
    # the manifest writer can refuse repositories on it (defense in depth --
    # neither the admin CLI nor Test-PoolConfiguration runs on this host).
    $autoTarget = if (($configuration -is [System.Collections.IDictionary]) -and $configuration['autoEnrollment']) { [string]$configuration['autoEnrollment']['targetPoolId'] } else { '' }
    $null = Write-YurunaPoolManifest -Pool $pool -AutoEnrollTargetPoolId $autoTarget -Confirm:$false
    return $pool
}

Export-ModuleMember -Function `
    Get-YurunaPoolConfig, Sync-YurunaPoolConfiguration, Test-PoolConfigurationCloneOrigin, `
    Resolve-PoolConfigurationStorePath, Get-PoolConfigurationStoreGitArgument, `
    Resolve-YurunaPoolForHost, Resolve-YurunaPoolConfiguredState, `
    Test-PoolConfigurationHasMember, `
    Write-YurunaPoolState, Write-YurunaPoolManifest, Invoke-PoolSyncGit, Invoke-PoolSyncGitCapture, `
    ConvertTo-PoolGatingRecord, ConvertTo-PoolFrameworkRingRecord, ConvertTo-PoolConfigurationSchemaV4
