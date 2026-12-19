<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42771d17-19c8-478e-adde-9418cf0f9f10
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna pool administrator configuration git yaml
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
Import-Module (Join-Path $PSScriptRoot 'Test.PoolSync.psm1') -Global -DisableNameChecking
# Get-YurunaJsonSchemaError names the violation Test-Json reports without a record.
Import-Module (Join-Path $PSScriptRoot 'Test.LocalizationExchange.psm1') -DisableNameChecking


# Shared helpers for the pool administrator CLI (New-Pool / Add-PoolMembership / ... /
# Test-PoolConfiguration). See ../../../docs/pool-admin.md#before-you-start for the
# write path vs the runner's read-only pull path. -- Test.PoolAdmin.psm1

$script:PoolAdminGitTimeoutSeconds = 60
# Idempotent network git ops (fetch/clone/push) retry within one overall
# wall-clock budget so a single transient blip (a proxy hiccup, a momentary
# DNS/TLS failure) does not abort the operator action or leave configuration
# committed-but-unpushed. Kept short so an interactive admin command fails in
# bounded time rather than hanging.
$script:PoolAdminRetryBudgetSeconds = 90
$script:PoolAdminRetryDelaySeconds  = 3

<#
.SYNOPSIS
Runs an idempotent network git op (fetch/clone/push) via Invoke-PoolSyncGit, retrying within one
overall wall-clock budget. Returns the final git exit code (0 = success).
.DESCRIPTION
Only fetch/clone/push route through here -- they are safe to repeat and the failures worth
surviving are transient (network/proxy). Local ops (add/reset/commit/diff) are NOT retried: a
retry there cannot clear a real repo-state error and would only mask it. The budget is a deadline
(UtcNow-based), not an attempt count, so a slow attempt shrinks the remaining retries rather than
extending the total; each git child is additionally capped at the smaller of the per-call timeout
and the time left to the deadline. The shared Invoke-WithYurunaRetry policy is not reused here: it
classifies transient failures on command OUTPUT text, whereas Invoke-PoolSyncGit exposes only an
exit code, so that policy would degrade to retry-on-any-non-zero and carries no wall-clock budget.
#>
function Invoke-PoolAdminGitWithRetry {
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][string[]]$ArgumentList,
        [Parameter(Mandatory)][string]$Label,
        [int]$TimeoutSeconds = $script:PoolAdminGitTimeoutSeconds,
        [int]$BudgetSeconds  = $script:PoolAdminRetryBudgetSeconds,
        [int]$DelaySeconds   = $script:PoolAdminRetryDelaySeconds
    )
    $deadlineUtc = [DateTime]::UtcNow.AddSeconds([Math]::Max(1, $BudgetSeconds))
    $rc = -1
    while ($true) {
        $remaining   = [int][Math]::Ceiling(($deadlineUtc - [DateTime]::UtcNow).TotalSeconds)
        if ($remaining -lt 1) { $remaining = 1 }
        $callTimeout = [Math]::Min($TimeoutSeconds, $remaining)
        $rc = Invoke-PoolSyncGit -ArgumentList $ArgumentList -TimeoutSeconds $callTimeout
        if ($rc -eq 0) { return 0 }
        # Stop if another attempt (plus its backoff) would not finish inside the budget.
        if ([DateTime]::UtcNow.AddSeconds($DelaySeconds) -ge $deadlineUtc) { break }
        Write-Verbose "${Label}: git exit ${rc}; retrying within the ${BudgetSeconds}s budget"
        Start-Sleep -Seconds $DelaySeconds
    }
    return $rc
}

<#
.SYNOPSIS
Maps a schema file name to its path under framework/runner/schemas/ (this module lives in framework/runner/modules/).
#>
function Resolve-YurunaPoolSchemaPath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name)
    return (Join-Path (Split-Path -Parent $PSScriptRoot) (Join-Path 'schemas' $Name))
}

<#
.SYNOPSIS
Validates an in-memory doc (IDictionary) against a framework/runner/schemas/*.yml JSON-Schema via Test-Json.
.DESCRIPTION
Returns @{ Ok; Errors }. When Test-Json is unavailable it degrades to an Ok parse-only pass (the
doc already parsed) so the CLI still works on older PowerShell, just without enforcement.
#>
function Test-YurunaPoolDocValid {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]$Doc,
        [Parameter(Mandatory)][string]$SchemaName
    )
    $schemaPath = Resolve-YurunaPoolSchemaPath -Name $SchemaName
    if (-not (Test-Path -LiteralPath $schemaPath)) { return @{ Ok = $false; Errors = @("schema not found: $schemaPath") } }
    if (-not (Get-Command Test-Json -ErrorAction SilentlyContinue)) { return @{ Ok = $true; Errors = @() } }
    try {
        $schemaJson = Get-Content -Raw -LiteralPath $schemaPath | ConvertFrom-Yaml -Ordered | ConvertTo-Json -Depth 20
        $docJson    = $Doc | ConvertTo-Json -Depth 20
        $je = $null
        $ok = Test-Json -Json $docJson -Schema $schemaJson -ErrorVariable je -ErrorAction SilentlyContinue
        if ($ok) { return @{ Ok = $true; Errors = @() } }
        $errors = @($je | ForEach-Object { [string]$_ })
        # PowerShell 7.6.7 answers $false with no error record for a violation
        # nested below the document's first level.
        if ($errors.Count -eq 0) { $errors = @(Get-YurunaJsonSchemaError -Json $docJson -Schema $schemaJson) }
        return @{ Ok = $false; Errors = $errors }
    } catch {
        return @{ Ok = $false; Errors = @($_.Exception.Message) }
    }
}

<#
.SYNOPSIS
Validates one pool-configuration file against its schema, returning $true when the file is acceptable.
.DESCRIPTION
A -Required file that is absent FAILS (returns $false): pools.yml is the pool's identity and the
runners pull whatever is committed, so a missing pools.yml would silently leave the pool
unconfigured -- it must not read as success. A non-required file that is absent is a SKIP
(returns $true) -- guests.compatibility.yml is genuinely optional. A present
file is parsed and schema-checked via Test-YurunaPoolDocValid. Emits PASS/FAIL/SKIP breadcrumbs.
#>
function Test-YurunaPoolConfigurationFile {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$SchemaName,
        [Parameter(Mandatory)][string]$Label,
        [switch]$Required
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        if ($Required) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_c1ccd779c5d89baf' -Arguments @{ label = "${Label}"; path = "$Path" })
            return $false
        }
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_c13dcea8b437ce0f' -Arguments @{ label = "${Label}"; path = "$Path" }) -InformationAction Continue
        return $true
    }
    $doc = $null
    try { $doc = Get-Content -Raw -LiteralPath $Path | ConvertFrom-Yaml -Ordered } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_e0674b7efa2de0b5' -Arguments @{ label = "${Label}"; message = "$($_.Exception.Message)" })
        return $false
    }
    $v = Test-YurunaPoolDocValid -Doc $doc -SchemaName $SchemaName
    if ($v.Ok) { Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_9002006fe4b250e9' -Arguments @{ label = "${Label}"; path = "$Path" }) -InformationAction Continue; return $true }
    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_804e070f07e0a11f' -Arguments @{ label = "${Label}"; join = "$($v.Errors -join '; ')" })
    return $false
}

# See https://yuruna.link/4213a0b3-00bc
$script:PoolAdminLockWaitSeconds = 120
$script:PoolAdminHeldLocks = [System.Collections.Generic.Dictionary[string, System.IO.FileStream]]::new(
    $(if ($IsLinux) { [StringComparer]::Ordinal } else { [StringComparer]::OrdinalIgnoreCase }))

<#
.SYNOPSIS
Takes the cross-process lock for an admin clone, waiting up to $WaitSeconds for another command.
.DESCRIPTION
The lock is an exclusively opened file NEXT TO the clone (<ConfigurationDir>.lock), never inside it, so
`git add -A` cannot stage it and a clone that does not exist yet can still be locked. Re-entrant
within a process: a second call for the same clone returns at once. Returns @{ Ok; Error }; Ok=$false
only when another command still holds the clone after the wait. A lock that cannot be created for
any other reason (an unwritable directory, a file system without file locking) is skipped, not
fatal: the caller's own clone or fetch reports the real problem, and this guard must not become a
new way for an admin command to fail.
.PARAMETER ConfigurationDir
The clone directory. A PowerShell path (a drive such as TestDrive:, a relative path) is resolved,
because other processes must land on the same file.
.PARAMETER WaitSeconds
How long to wait for a command that holds the clone.
#>
function Lock-YurunaPoolConfigurationClone {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$ConfigurationDir,
        [int]$WaitSeconds = $script:PoolAdminLockWaitSeconds
    )
    $cloneFull = [System.IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ConfigurationDir))
    $lockPath = $cloneFull.TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar) + '.lock'
    if ($script:PoolAdminHeldLocks.ContainsKey($lockPath)) { return @{ Ok = $true; Error = ''; ClonePath = $cloneFull } }
    $deadlineUtc = [DateTime]::UtcNow.AddSeconds([Math]::Max(0, $WaitSeconds))
    while ($true) {
        try {
            [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($lockPath))
            $script:PoolAdminHeldLocks[$lockPath] = [System.IO.FileStream]::new($lockPath, [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            return @{ Ok = $true; Error = ''; ClonePath = $cloneFull }
        } catch {
            # A held lock is an IOException (a sharing violation). Only PowerShell's own method-call
            # wrapper is unwrapped: an UnauthorizedAccessException also carries an IOException
            # inside it, and that one is a permissions problem, not another command.
            $cause = $_.Exception
            if ($cause -is [System.Management.Automation.RuntimeException] -and $cause.InnerException) { $cause = $cause.InnerException }
            if ($cause -isnot [System.IO.IOException]) {
                Write-Verbose "admin clone lock skipped: $($cause.Message)"
                return @{ Ok = $true; Error = '' }
            }
            if ([DateTime]::UtcNow -ge $deadlineUtc) {
                return @{ Ok = $false; Error = "another pool admin command is still using the admin clone at $ConfigurationDir (waited $WaitSeconds s for $lockPath); run this command again when it finishes." }
            }
            Start-Sleep -Milliseconds 250
        }
    }
}

<#
.SYNOPSIS
Releases the lock Lock-YurunaPoolConfigurationClone took for one admin clone, or for every clone with -All.
.DESCRIPTION
An admin command need not call this: it holds the clone for its whole run and the operating system
frees the lock when the process ends. It exists for a long-lived caller and for tests that delete
the clone's directory, which Windows refuses while the lock file is open.
#>
function Unlock-YurunaPoolConfigurationClone {
    [CmdletBinding(DefaultParameterSetName = 'One')]
    [OutputType([void])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'One')][string]$ConfigurationDir,
        [Parameter(Mandatory, ParameterSetName = 'All')][switch]$All
    )
    $held = if ($All) { @($script:PoolAdminHeldLocks.Keys) } else {
        $cloneFull = [System.IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ConfigurationDir))
        @($cloneFull.TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar) + '.lock')
    }
    foreach ($lockPath in $held) {
        $stream = $null
        if ($script:PoolAdminHeldLocks.TryGetValue($lockPath, [ref]$stream)) {
            [void]$script:PoolAdminHeldLocks.Remove($lockPath)
            $stream.Dispose()
        }
    }
}

function Test-PoolStoreReplacement {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$ClonePath)

    # A shallow clone can hide a common ancestor. A linked directory can point outside the runtime directory.
    $gitDir = Join-Path $ClonePath '.git'
    if ((Get-Item -LiteralPath $ClonePath -Force).LinkType -or
        -not [IO.Directory]::Exists($gitDir) -or (Get-Item -LiteralPath $gitDir -Force).LinkType -or
        (Test-Path -LiteralPath (Join-Path $gitDir 'shallow'))) { return $false }
    # A failed push in the same lab also fails --is-ancestor. Only exit code 1 from merge-base
    # without that option shows that the two histories have no common ancestor.
    $rc = Invoke-PoolSyncGit -ArgumentList @('-C', $ClonePath, 'merge-base', 'HEAD', 'FETCH_HEAD') -TimeoutSeconds $script:PoolAdminGitTimeoutSeconds
    return $rc -eq 1
}

<#
.SYNOPSIS
Ensures a working clone of the WRITABLE configuration repo at $ConfigurationDir.
.DESCRIPTION
Clones when absent, else fetches + reset --hard origin/HEAD so the edit is based on the latest
remote state. Bounded + prompt-proof. Returns @{ Ok; Error }. Takes the clone's cross-process lock
first (see Lock-YurunaPoolConfigurationClone) and keeps it until the process exits, so no other admin
command can clone, reset or commit in the clone while this one edits it.
.PARAMETER AutomaticClone
The caller selected the default directory. If the local store has a new history, keep the previous clone beside the new one.
#>
function Open-YurunaPoolConfiguration {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$ConfigurationGitUrl,
        [Parameter(Mandatory)][string]$ConfigurationDir,
        [switch]$AutomaticClone
    )
    if (-not (Get-Command Invoke-PoolSyncGit -ErrorAction SilentlyContinue)) {
        return @{ Ok = $false; Error = 'Test.PoolSync (Invoke-PoolSyncGit) not loaded.' }
    }
    if (-not $PSCmdlet.ShouldProcess($ConfigurationDir, (Format-YurunaOperatorMessage -Key 'runner.operator_811a9975fa1a2df7' -Arguments @{ configurationRepositoryUrl = "$ConfigurationGitUrl" }))) { return @{ Ok = $true; Error = '' } }
    $locked = Lock-YurunaPoolConfigurationClone -ConfigurationDir $ConfigurationDir -WaitSeconds $script:PoolAdminLockWaitSeconds
    if (-not $locked.Ok) { return @{ Ok = $false; Error = $locked.Error } }
    try { $storeArguments = Get-PoolConfigurationStoreGitArgument -ConfigurationGitUrl $ConfigurationGitUrl }
    catch { return @{ Ok = $false; Error = $_.Exception.Message } }
    # A relative store path is cloned by its absolute spelling, so the clone's origin keeps
    # naming the same store wherever a later command runs from.
    $cloneSource = if ($storeArguments.StorePath -and $ConfigurationGitUrl.Trim() -notmatch '^file://') { $storeArguments.StorePath } else { $ConfigurationGitUrl }
    $gitDir = Join-Path $ConfigurationDir '.git'
    if (Test-Path -LiteralPath $gitDir) {
        # The clone is the operator's write path and may hold unpushed configuration, so a
        # different origin is refused rather than rewritten or re-cloned over it.
        if ((Get-Command Test-PoolConfigurationCloneOrigin -ErrorAction SilentlyContinue) -and -not (Test-PoolConfigurationCloneOrigin -Path $ConfigurationDir -Url $cloneSource)) {
            return @{ Ok = $false; Error = "the admin clone at $ConfigurationDir has a different origin than the requested $ConfigurationGitUrl; refusing to fetch or push it. Use another -ConfigurationDir, or delete $ConfigurationDir to re-clone from $ConfigurationGitUrl." }
        }
        $rc = Invoke-PoolAdminGitWithRetry -ArgumentList @('-C', $ConfigurationDir, 'fetch', '--quiet', 'origin') -Label 'git fetch'
        if ($rc -ne 0) { return @{ Ok = $false; Error = "git fetch failed (exit $rc) from $ConfigurationGitUrl" } }
        # A clone left mid-rebase (an interrupted Publish rebase-retry) holds an
        # in-flight unpushed commit while its branch tip has already moved onto the
        # remote's -- so the merge-base probe below would read it as a safe
        # fast-forward and reset --hard would discard it. Detect the
        # rebase-in-progress state first and refuse.
        if ((Test-Path -LiteralPath (Join-Path $gitDir 'rebase-merge')) -or (Test-Path -LiteralPath (Join-Path $gitDir 'rebase-apply'))) {
            return @{ Ok = $false; Error = "the admin clone at $ConfigurationDir has an unfinished rebase (unpushed pool configuration in flight); refusing to reset --hard. Finish or abort it (git -C '$ConfigurationDir' rebase --abort) and push from a writable location, or delete $ConfigurationDir to discard and re-clone from $ConfigurationGitUrl." }
        }
        # See https://yuruna.link/4213a0b3-00bd
        $rcAncestor = Invoke-PoolSyncGit -ArgumentList @('-C', $ConfigurationDir, 'merge-base', '--is-ancestor', 'HEAD', 'FETCH_HEAD') -TimeoutSeconds $script:PoolAdminGitTimeoutSeconds
        if ($rcAncestor -eq 1 -and $AutomaticClone -and $storeArguments.StorePath -and $locked.ClonePath -and
            (Test-PoolStoreReplacement -ClonePath $locked.ClonePath)) {
            # A Syzygy VM can outlive the store on its share. Keep the lock during the change.
            # Prepare a full clone first. Do not reset the previous clone or publish its contents.
            $path = $locked.ClonePath
            $id = [guid]::NewGuid().ToString('N')
            $incoming = "$path.incoming-$id"
            $previous = "$path.previous-$id"
            $fetched = Invoke-PoolSyncGitCapture -ArgumentList @('-C', $path, 'rev-parse', '--verify', 'FETCH_HEAD') -TimeoutSeconds $script:PoolAdminGitTimeoutSeconds
            if ($fetched.ExitCode -ne 0) { return @{ Ok = $false; Error = 'Cannot identify the commit from the pool store.' } }
            try {
                $rc = Invoke-PoolAdminGitWithRetry -ArgumentList (@($storeArguments.Clone) + @('clone', '--quiet', $cloneSource, $incoming)) -Label 'git clone'
                if ($rc -ne 0) { return @{ Ok = $false; Error = "git clone failed (exit $rc). The previous clone is intact." } }
                $head = Invoke-PoolSyncGitCapture -ArgumentList @('-C', $incoming, 'rev-parse', '--verify', 'HEAD') -TimeoutSeconds $script:PoolAdminGitTimeoutSeconds
                $pools = Join-Path $incoming 'pools.yml'
                if ($head.ExitCode -ne 0 -or $head.StdOut.Trim() -cne $fetched.StdOut.Trim() -or
                    -not [IO.File]::Exists($pools) -or (Get-Item -LiteralPath $pools -Force).LinkType) {
                    return @{ Ok = $false; Error = 'Cannot verify pools.yml at the expected commit. The previous clone is intact.' }
                }
                [IO.Directory]::Move($path, $previous)
                try { [IO.Directory]::Move($incoming, $path) }
                catch {
                    [IO.Directory]::Move($previous, $path)
                    throw
                }
                # The service reads one JSON document from stdout.
                [Console]::Error.WriteLine("The pool store has a new Git history. The previous clone is at $previous.")
                return @{ Ok = $true; Error = '' }
            } catch {
                return @{ Ok = $false; Error = "Cannot replace the pool clone at $path. $($_.Exception.Message)" }
            } finally {
                if ([IO.Directory]::Exists($incoming)) { Remove-Item -LiteralPath $incoming -Recurse -Force -Confirm:$false -ErrorAction SilentlyContinue }
            }
        }
        if ($rcAncestor -ne 0 -and $rcAncestor -ne 128) {
            return @{ Ok = $false; Error = "cannot confirm the admin clone at $ConfigurationDir is safe to reset (merge-base rc=$rcAncestor; likely local commit(s) the remote does not have); refusing to reset --hard. Push them from a writable location, or delete $ConfigurationDir to discard and re-clone from $ConfigurationGitUrl." }
        }
        # Reset to FETCH_HEAD (origin's default branch) rather than the origin/HEAD
        # symbolic ref, which a plain clone does not always populate.
        $rc = Invoke-PoolSyncGit -ArgumentList @('-C', $ConfigurationDir, 'reset', '--hard', '--quiet', 'FETCH_HEAD') -TimeoutSeconds $script:PoolAdminGitTimeoutSeconds
        if ($rc -ne 0) { return @{ Ok = $false; Error = "git reset failed (exit $rc)" } }
        return @{ Ok = $true; Error = '' }
    }
    $parent = Split-Path -Parent $ConfigurationDir
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    # Clone retry is idempotent for the common transient case: git removes a target
    # dir it created on a connect-stage failure, so a network/proxy blip re-clones
    # cleanly. A timeout process-kill mid-transfer can leave a partial dir a later
    # run must clear -- no worse than a single attempt, and the store is authored
    # here, not read, so a leftover partial loses no data.
    $rc = Invoke-PoolAdminGitWithRetry -ArgumentList (@($storeArguments.Clone) + @('clone', '--quiet', $cloneSource, $ConfigurationDir)) -Label 'git clone'
    if ($rc -ne 0) { return @{ Ok = $false; Error = "git clone failed (exit $rc) from $ConfigurationGitUrl" } }
    return @{ Ok = $true; Error = '' }
}

<#
.SYNOPSIS
Parses <ConfigurationDir>/pools.yml into an ordered dictionary upgraded to schemaVersion 4, or returns a
fresh empty doc ({schemaVersion:4, pools:[]}) when the file is absent or not a mapping.
.DESCRIPTION
Every pool-admin CLI reads through here, so ConvertTo-PoolConfigurationSchemaV4 runs on every admin
read and the next admin write persists the upgrade. Test-PoolConfiguration.ps1 and
Update-PoolConfigurationSchema.ps1 read pools.yml raw instead: they must see the version as stored.
#>
function Read-YurunaPoolsDoc {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param([Parameter(Mandatory)][string]$ConfigurationDir)
    $path = Join-Path $ConfigurationDir 'pools.yml'
    $doc = $null
    if (Test-Path -LiteralPath $path) { $doc = Get-Content -Raw -LiteralPath $path | ConvertFrom-Yaml -Ordered }
    if ($doc -isnot [System.Collections.IDictionary]) { $doc = [ordered]@{ schemaVersion = 4; pools = @() } }
    if (-not $doc.Contains('pools') -or $null -eq $doc['pools']) { $doc['pools'] = @() }
    return (ConvertTo-PoolConfigurationSchemaV4 -Doc $doc)
}

<#
.SYNOPSIS
Validates $Doc against $SchemaName then writes it to <ConfigurationDir>/<RelPath> as BOM-less UTF-8.
.DESCRIPTION
ConvertTo-Yaml can emit a BOM; the bare-repo + git consumers must stay BOM-free. Returns
@{ Ok; Error }. Does NOT commit -- Publish-YurunaPoolConfiguration does.
#>
function Save-YurunaPoolDoc {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$ConfigurationDir,
        [Parameter(Mandatory)][string]$RelPath,
        [Parameter(Mandatory)]$Doc,
        [Parameter(Mandatory)][string]$SchemaName
    )
    $v = Test-YurunaPoolDocValid -Doc $Doc -SchemaName $SchemaName
    if (-not $v.Ok) { return @{ Ok = $false; Error = "schema validation failed against $SchemaName -- $($v.Errors -join '; ')" } }
    $path = Join-Path $ConfigurationDir $RelPath
    if (-not $PSCmdlet.ShouldProcess($path, (Format-YurunaOperatorMessage -Key 'runner.operator_4f719f0639145301'))) { return @{ Ok = $true; Error = '' } }
    try {
        $dir = Split-Path -Parent $path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $yaml = ConvertTo-Yaml $Doc
        [System.IO.File]::WriteAllText($path, $yaml, [System.Text.UTF8Encoding]::new($false))
        return @{ Ok = $true; Error = '' }
    } catch { return @{ Ok = $false; Error = $_.Exception.Message } }
}

<#
.SYNOPSIS
Returns the push arguments the admin clone's origin needs: the per-store ownership exception
when origin is a file system path (see Get-PoolConfigurationStoreGitArgument), else none.
.DESCRIPTION
An origin that cannot be read, or that names a drive this session lacks, adds nothing; the
push itself then reports the real problem.
#>
function Get-PoolAdminOriginPushArgument {
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][string]$ConfigurationDir)
    $origin = Invoke-PoolSyncGitCapture -ArgumentList @('-C', $ConfigurationDir, 'remote', 'get-url', 'origin') -TimeoutSeconds 15
    if ($origin.ExitCode -ne 0) { return @() }
    try { return @((Get-PoolConfigurationStoreGitArgument -ConfigurationGitUrl "$($origin.StdOut)".Trim()).Push) }
    catch {
        Write-Verbose "push without a store exception: $($_.Exception.Message)"
        return @()
    }
}

<#
.SYNOPSIS
Commits everything under $ConfigurationDir and pushes to the writable origin (bounded).
.DESCRIPTION
A commit identity is passed inline so a fresh proxy clone with no configured user.name/email still
commits. Returns @{ Ok; Pushed; Error }: Ok=committed locally, Pushed=reached the remote (a
read-only/offline remote leaves Pushed=$false with a hint -- the function itself does not throw).
If Pushed is false, the admin command returns an exit code other than zero.
The local clone keeps the unpublished commit.
#>
function Publish-YurunaPoolConfiguration {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$ConfigurationDir,
        [Parameter(Mandatory)][string]$Message
    )
    if (-not $PSCmdlet.ShouldProcess($ConfigurationDir, (Format-YurunaOperatorMessage -Key 'runner.operator_efd4f169b13d993c' -Arguments @{ message = "$Message" }))) { return @{ Ok = $true; Pushed = $true; Error = '' } }
    $rc = Invoke-PoolSyncGit -ArgumentList @('-C', $ConfigurationDir, 'add', '-A') -TimeoutSeconds $script:PoolAdminGitTimeoutSeconds
    if ($rc -ne 0) { return @{ Ok = $false; Pushed = $false; Error = "git add failed (exit $rc)" } }
    # Nothing staged -> no-op success (idempotent re-run).
    $rcDiff = Invoke-PoolSyncGit -ArgumentList @('-C', $ConfigurationDir, 'diff', '--cached', '--quiet') -TimeoutSeconds $script:PoolAdminGitTimeoutSeconds
    if ($rcDiff -eq 0) { return @{ Ok = $true; Pushed = $true; Error = 'no changes' } }
    $rc = Invoke-PoolSyncGit -ArgumentList @(
        '-C', $ConfigurationDir,
        '-c', 'user.name=yuruna-pool-admin', '-c', 'user.email=pool-admin@yuruna.local',
        'commit', '--quiet', '-m', $Message) -TimeoutSeconds $script:PoolAdminGitTimeoutSeconds
    if ($rc -ne 0) { return @{ Ok = $false; Pushed = $false; Error = "git commit failed (exit $rc)" } }
    # Push to origin's 'main' explicitly (HEAD:main). The yuruna configuration repo is
    # always 'main' (the proxy seeds it with --initial-branch=main); pinning the
    # destination branch makes the push deterministic even when a fresh clone of
    # an empty repo left the local branch named 'master', so a later clone reading
    # the bare repo's HEAD (main) always sees the pushed commit.
    $pushArguments = @(Get-PoolAdminOriginPushArgument -ConfigurationDir $ConfigurationDir)
    $rc = Invoke-PoolAdminGitWithRetry -ArgumentList (@('-C', $ConfigurationDir, 'push') + $pushArguments + @('--quiet', 'origin', 'HEAD:main')) -Label 'git push'
    if ($rc -ne 0) {
        # A reachable remote that rejects the push is most likely a non-fast-
        # forward: a concurrent admin pushed between our Open and here. Fetch,
        # rebase our commit onto the new tip, and retry the push once. A content
        # conflict (both edited pools.yml) aborts the rebase and leaves the local
        # commit intact for the caller to surface (Open refuses to reset over it).
        # A fetch that also fails means the remote is offline/read-only -- surface
        # Pushed=$false without disturbing the clone.
        $rcFetch = Invoke-PoolAdminGitWithRetry -ArgumentList @('-C', $ConfigurationDir, 'fetch', '--quiet', 'origin') -Label 'git fetch (rebase retry)'
        if ($rcFetch -eq 0) {
            $rcRebase = Invoke-PoolSyncGit -ArgumentList @('-C', $ConfigurationDir, '-c', 'user.name=yuruna-pool-admin', '-c', 'user.email=pool-admin@yuruna.local', 'rebase', 'FETCH_HEAD') -TimeoutSeconds $script:PoolAdminGitTimeoutSeconds
            if ($rcRebase -eq 0) {
                $rc2 = Invoke-PoolAdminGitWithRetry -ArgumentList (@('-C', $ConfigurationDir, 'push') + $pushArguments + @('--quiet', 'origin', 'HEAD:main')) -Label 'git push (after rebase)'
                if ($rc2 -eq 0) { return @{ Ok = $true; Pushed = $true; Error = '' } }
                $rc = $rc2
            } else {
                $null = Invoke-PoolSyncGit -ArgumentList @('-C', $ConfigurationDir, 'rebase', '--abort') -TimeoutSeconds $script:PoolAdminGitTimeoutSeconds
            }
        }
        return @{ Ok = $true; Pushed = $false; Error = "committed locally but push failed (exit $rc) -- push from a writable location (e.g. on the proxy: a file:// or local path to the bare repo)" }
    }
    return @{ Ok = $true; Pushed = $true; Error = '' }
}

<#
.SYNOPSIS
Fills the WRITABLE configuration url + the admin working clone dir with sensible defaults.
.DESCRIPTION
The url falls back to pool.configurationRepositoryUrl from test.config.yml; the clone dir defaults to
<runtime>/pool-configuration-admin (kept separate from the runner's read-only pool-configuration clone so admin
edits never race the runner's reset --hard).
#>
function Resolve-YurunaPoolAdminTarget {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([string]$ConfigurationGitUrl, [string]$ConfigurationDir)
    if ([string]::IsNullOrWhiteSpace($ConfigurationGitUrl) -and (Get-Command Get-YurunaPoolConfig -ErrorAction SilentlyContinue)) {
        $pc = Get-YurunaPoolConfig -IgnoreEnabled -WarningAction SilentlyContinue
        if ($pc) { $ConfigurationGitUrl = $pc.ConfigurationGitUrl }
    }
    if ([string]::IsNullOrWhiteSpace($ConfigurationDir)) {
        $rt = if (Get-Command Initialize-YurunaRuntimeDir -ErrorAction SilentlyContinue) { Initialize-YurunaRuntimeDir }
              elseif ($env:YURUNA_RUNTIME_DIR) { $env:YURUNA_RUNTIME_DIR }
              else { [System.IO.Path]::GetTempPath() }
        $ConfigurationDir = Join-Path $rt 'pool-configuration-admin'
    }
    return @{ ConfigurationGitUrl = $ConfigurationGitUrl; ConfigurationDir = $ConfigurationDir }
}

<#
.SYNOPSIS
Returns the pool object with $PoolID from $Doc, or $null.
#>
function Get-YurunaPoolFromDoc {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)]$Doc,
        [Parameter(Mandatory)][string]$PoolID
    )
    foreach ($p in @($Doc['pools'])) {
        if (($p -is [System.Collections.IDictionary]) -and ([string]$p['poolID'] -eq $PoolID)) { return $p }
    }
    return $null
}

<#
.SYNOPSIS
Keeps a pool's canaryRing.canaryMembers in step with a change to its members[]:
-NewHostID replaces $HostID, its absence removes it. Returns $true when the list changed.
.DESCRIPTION
A canary that left the pool, or kept a retired id, would leave the ring waiting on
passes no member can produce. Removing the last canary leaves an empty list, which
freezes the followers; the block itself is the operator's and is never deleted here.
#>
function Update-YurunaPoolRingCanary {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Edits only the in-memory pools document; the caller validates, previews and publishes it.')]
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Pool,
        [Parameter(Mandatory)][string]$HostID,
        [string]$NewHostID = ''
    )
    $ring = $Pool['canaryRing']
    if ($ring -isnot [System.Collections.IDictionary] -or -not $ring.Contains('canaryMembers')) { return $false }
    $current = @($ring['canaryMembers'] | Where-Object { $null -ne $_ })
    if ($current -notcontains $HostID) { return $false }
    $next = foreach ($id in $current) {
        if ($id -ne $HostID) { $id }
        elseif ($NewHostID -and $current -notcontains $NewHostID) { $NewHostID }
    }
    $ring['canaryMembers'] = @($next)
    return $true
}

<#
.SYNOPSIS
Normalizes an operator-typed hostID to its canonical form (42-prefixed 32-hex, no
separators). Returns $null when the value is not a host uuid in any accepted form.
.DESCRIPTION
The stored and on-wire form is always the bare 32 hex chars, but every surface that
shows an operator a FULL id spells it GUID-formatted (8-4-4-4-12, what
Format-YurunaHostID renders) because a dozen near-identical 42-prefixed ids are not
tellable apart without the dashes -- the Grafana Yuruna hosts dashboard reveals one that way
from its Host ID column, and so does the pool-control UI. An operator copying a
hostID off either therefore pastes a hyphenated string that no store ever contains,
so accept it here and hand callers the canonical form. This is the inverse of
Format-YurunaHostID; the pair is what makes an id readable in one place and usable
in the other. Braces and surrounding whitespace are
tolerated for the same reason -- they come free with a copy from other tooling. Case
is preserved as lowercase: hex comparisons against pools.yml members[] and the NAS
record filenames are ordinal, and every producer writes lowercase.
.OUTPUTS
System.String -- the canonical hostID, or $null if $Value is not one.
#>
function ConvertTo-YurunaHostID {
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $v = $Value.Trim().Trim('{', '}').Replace('-', '')
    if ($v -notmatch '^42[0-9a-fA-F]{30}$') { return $null }
    return $v.ToLowerInvariant()
}

<#
.SYNOPSIS
    Create a bare pool configuration repository, seeded with an empty schema-valid pools.yml.
.DESCRIPTION
    The only other implementations live in shell, inside the caching-proxy-service
    and pool-control-service cloud-init, so this is the host side's way to create a
    store. Three details are load-bearing and are the reason this is a shared
    function rather than a fresh `git init` at each call site:

      * `core.fileMode false` -- a NAS mount maps modes from the mount options, so
        git would otherwise see a permission change on every file it writes back.
      * `receive.updateServerInfo true` -- keeps the dumb-HTTP indexes current after
        each push. The usual post-update hook never becomes executable on a CIFS
        mount, so info/refs would go stale the moment configuration was written and readers
        would keep being served the old refs.
      * `schemaVersion: 4` -- new stores use the canonical configuredState shape;
        readers normalize older stores in memory before the next admin write.

    A store with branches is left untouched. A store that git init created but
    whose seed never arrived, as when an earlier run was refused, is completed.
    Every git step is bounded, prompt-proof and checked: a failure throws, naming
    the step, the store and git's own reason. A store on a share another account
    owns works too (see Get-PoolConfigurationStoreGitArgument).
.PARAMETER Path
    File system path of the bare repository to create. A relative path is resolved
    against the PowerShell location.
.PARAMETER Force
    Also apply the two settings and refresh info/refs on a store that already has
    branches. History is never rewritten and no seed is pushed over existing branches.
#>
function New-YurunaPoolConfigurationStore {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$Force
    )
    # git resolves a relative path against the process directory, which the PowerShell
    # location does not move, and every step below must name the same folder.
    $store = Resolve-PoolConfigurationStorePath -ConfigurationGitUrl $Path
    if (-not $store) { $store = $Path }
    $state = Get-PoolAdminStoreState -Path $store
    if ($state.State -eq 'unreadable') { throw $state.Message }
    $hasBranches = $state.State -in 'ready', 'other'
    if ($hasBranches -and -not $Force) {
        return [pscustomobject]@{ Path = $store; Created = $false; Reason = 'already a repository' }
    }
    if (-not $PSCmdlet.ShouldProcess($store, (Format-YurunaOperatorMessage -Key 'runner.operator_4f741864aba4d1fd'))) {
        return [pscustomobject]@{ Path = $store; Created = $false; Reason = 'WhatIf' }
    }

    $timeout = $script:PoolAdminGitTimeoutSeconds
    if ($state.State -eq 'absent') {
        $parent = Split-Path -Parent $store
        if ($parent -and -not [System.IO.Directory]::Exists($parent)) {
            $null = New-Item -ItemType Directory -Path $parent -Force -ErrorAction Stop
        }
        $init = Invoke-PoolSyncGitCapture -ArgumentList @('init', '--quiet', '--bare', '--initial-branch=main', '--', $store) -TimeoutSeconds $timeout
        if ($init.ExitCode -ne 0) { throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_d3b174912efd30ac' -Arguments @{ path = "$store"; lastExitCode = "$($init.ExitCode)"; detail = (Get-PoolAdminGitReason -Result $init) }) }
    }
    foreach ($setting in @(@('core.fileMode', 'false'), @('receive.updateServerInfo', 'true'))) {
        $set = Invoke-PoolSyncGitCapture -ArgumentList (@("--git-dir=$store", 'config') + $setting) -TimeoutSeconds $timeout
        if ($set.ExitCode -ne 0) { throw (Format-YurunaOperatorMessage -Key 'runner.pool_configuration_store_step_failed' -Arguments @{ path = "$store"; step = "config $($setting -join ' ')"; exitCode = $set.ExitCode; detail = (Get-PoolAdminGitReason -Result $set) }) }
    }

    $created = -not $hasBranches
    if ($created) {
        $seed = Join-Path ([IO.Path]::GetTempPath()) ('yuruna-configuration-seed-' + [Guid]::NewGuid().ToString('N'))
        $seedGit = Join-Path $seed '.git'
        $null = New-Item -ItemType Directory -Path $seed -Force
        try {
            # LF, no BOM: the file is read by git and by ConvertFrom-Yaml on three platforms.
            [IO.File]::WriteAllText((Join-Path $seed 'pools.yml'), "schemaVersion: 4`npools: []`n",
                (New-Object System.Text.UTF8Encoding($false)))
            # The seed's directories are named explicitly as well, so neither an ownership
            # check nor an enclosing repository changes what these steps act on. Identity
            # is supplied inline so this works on a host with no git user configured.
            foreach ($step in @(
                    @{ Name = 'init'; Arguments = @('init', '--quiet', '--initial-branch=main', '--', $seed) },
                    @{ Name = 'add -A'; Arguments = @("--git-dir=$seedGit", "--work-tree=$seed", 'add', '-A') },
                    @{ Name = 'commit'; Arguments = @("--git-dir=$seedGit", "--work-tree=$seed", '-c', 'user.name=yuruna', '-c', 'user.email=pool@yuruna.local', 'commit', '--quiet', '-m', 'seed pool configuration') })) {
                $result = Invoke-PoolSyncGitCapture -ArgumentList $step.Arguments -TimeoutSeconds $timeout
                if ($result.ExitCode -ne 0) { throw (Format-YurunaOperatorMessage -Key 'runner.pool_configuration_store_step_failed' -Arguments @{ path = "$store"; step = $step.Name; exitCode = $result.ExitCode; detail = (Get-PoolAdminGitReason -Result $result) }) }
            }
            $pushArguments = @((Get-PoolConfigurationStoreGitArgument -ConfigurationGitUrl $store).Push)
            $push = Invoke-PoolSyncGitCapture -ArgumentList (@("--git-dir=$seedGit", 'push', '--quiet') + $pushArguments + @('--', $store, 'HEAD:main')) -TimeoutSeconds $timeout
            if ($push.ExitCode -ne 0) {
                # Another writer may have seeded the store meanwhile (the pool control VM
                # seeds the same share); its main is kept as it is.
                if ((Get-PoolAdminStoreState -Path $store).State -ne 'ready') {
                    throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_a4fb11bebe1b1114' -Arguments @{ path = "$store"; lastExitCode = "$($push.ExitCode)"; detail = (Get-PoolAdminGitReason -Result $push) })
                }
                $created = $false
            }
        } finally {
            Remove-Item -LiteralPath $seed -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    $info = Invoke-PoolSyncGitCapture -ArgumentList @("--git-dir=$store", 'update-server-info') -TimeoutSeconds $timeout
    if ($info.ExitCode -ne 0) { throw (Format-YurunaOperatorMessage -Key 'runner.pool_configuration_store_step_failed' -Arguments @{ path = "$store"; step = 'update-server-info'; exitCode = $info.ExitCode; detail = (Get-PoolAdminGitReason -Result $info) }) }
    $reason = if ($created) { 'seeded' } else { 'already a repository' }
    return [pscustomobject]@{ Path = $store; Created = $created; Reason = $reason }
}

<#
.SYNOPSIS
Returns git's own explanation of a failed bounded git call: that it was stopped at the time
limit, else its first fatal: line, else its first error: line, else its first line that is
not advice, else why git did not start.
.DESCRIPTION
For a repository another account owns, git's fatal: line is followed by untagged lines
advising a global safe.directory entry, which this module deliberately never writes. Keeping
only the first fatal: or error: line leaves that advice out, as it does git's hint: lines.
A git stopped at the time limit has no exit code or complete output of its own.
#>
function Get-PoolAdminGitReason {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)]$Result)
    if ($Result.TimedOut) {
        return (Format-YurunaOperatorMessage -Key 'runner.pool_configuration_store_git_timed_out' -Arguments @{ seconds = $script:PoolAdminGitTimeoutSeconds })
    }
    $lines = @("$($Result.StdErr)" -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    foreach ($pattern in '^fatal:', '^error:', '^(?!hint:)') {
        $line = @($lines | Where-Object { $_ -match $pattern })
        if ($line.Count) { return $line[0] }
    }
    return "$($Result.StartError)".Trim()
}

<#
.SYNOPSIS
Classifies the path of a pool configuration repository: absent (no refs folder), empty (a
repository without a branch: git init ran but the seed never arrived), ready (main exists),
other (branches, none of them main) or unreadable (git cannot read it as a repository).
Returns @{ State; Message }; Message names the store and git's reason when unreadable.
.DESCRIPTION
The store is named with --git-dir, which git does not ownership-check and which never walks
up into an enclosing repository.
#>
function Get-PoolAdminStoreState {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$Path)
    if (-not [System.IO.Directory]::Exists([System.IO.Path]::Combine($Path, 'refs'))) { return @{ State = 'absent'; Message = '' } }
    $probe = Invoke-PoolSyncGitCapture -ArgumentList @("--git-dir=$Path", 'show-ref', '--verify', '--quiet', 'refs/heads/main') -TimeoutSeconds $script:PoolAdminGitTimeoutSeconds
    if ($probe.ExitCode -eq 0) { return @{ State = 'ready'; Message = '' } }
    $step = 'show-ref'
    if ($probe.ExitCode -eq 1) {
        $probe = Invoke-PoolSyncGitCapture -ArgumentList @("--git-dir=$Path", 'for-each-ref', '--count=1', '--format=%(refname)') -TimeoutSeconds $script:PoolAdminGitTimeoutSeconds
        $step = 'for-each-ref'
        if ($probe.ExitCode -eq 0) {
            $state = if ([string]::IsNullOrWhiteSpace("$($probe.StdOut)")) { 'empty' } else { 'other' }
            return @{ State = $state; Message = '' }
        }
    }
    return @{ State = 'unreadable'; Message = (Format-YurunaOperatorMessage -Key 'runner.pool_configuration_store_step_failed' -Arguments @{ path = "$Path"; step = $step; exitCode = $probe.ExitCode; detail = (Get-PoolAdminGitReason -Result $probe) }) }
}

<#
.SYNOPSIS
    Make a WRITABLE file system configuration target openable: seed the bare repository
    when the path carries none yet. Returns @{ Ok; Created; Exists; Reason }; Exists says
    whether a failure concerns a store that is already there.
.DESCRIPTION
    Open-YurunaPoolConfiguration can only clone a store that already exists, so every
    authoring command against a path that was never seeded dies on the same
    opaque `git clone failed (exit 128)`. The store is an implementation detail of
    the pool, not something an operator creates by hand, and the only thing that
    ever seeded it was a lab bring-up running New-Lab. Any other route to a fresh
    pool folder (a NAS tier mounted straight into networkStorage, a share rebuilt
    under a new root, a beacon whose pool folder was replaced) reaches an
    authoring command with nothing to open and no hint of what is missing.

    Only for CREATE/UPDATE paths. The read-only consumers (Get-PoolConfiguration,
    Get-PoolStatus, Test-PoolConfiguration) must keep failing on an absent store: for
    them a wrong url and an empty pool are different answers, and seeding one
    here would turn "you are pointed at nothing" into a healthy-looking empty
    pool that reports every host as unenrolled.

    A remote url (http, https, ssh, git, or an scp-like [user@]host:path) is left
    alone -- nothing on this side can create a repository over there, and the
    caller's own clone failure is the honest report. A local or UNC path is seeded
    when it holds no repository, and completed when an earlier creation stopped
    before its seed arrived; file:// is unwrapped to the path it names, and a
    relative path is resolved against the PowerShell location. A store with
    branches is never touched, and a folder git cannot read as a repository, or a
    drive this session does not have, is reported rather than written to.
.PARAMETER ConfigurationGitUrl
    The writable target Resolve-YurunaPoolAdminTarget produced.
#>
function Initialize-YurunaPoolConfigurationStorePath {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$ConfigurationGitUrl)

    if ([string]::IsNullOrWhiteSpace($ConfigurationGitUrl)) { return @{ Ok = $false; Created = $false; Reason = (Format-YurunaOperatorMessage -Key 'runner.operator_b225367bfb565d80') } }
    # A scheme means "somewhere else". file:// is the one scheme that still names
    # a local path, so it is unwrapped rather than skipped -- an operator writing
    # the writable target as a file:// url means the same store as the bare path.
    try { $target = Resolve-PoolConfigurationStorePath -ConfigurationGitUrl $ConfigurationGitUrl }
    catch { return @{ Ok = $false; Created = $false; Exists = $false; Reason = $_.Exception.Message } }
    if (-not $target) {
        return @{ Ok = $true; Created = $false; Reason = (Format-YurunaOperatorMessage -Key 'runner.operator_e314b5fed409feed') }
    }

    $state = Get-PoolAdminStoreState -Path $target
    if ($state.State -eq 'unreadable') { return @{ Ok = $false; Created = $false; Exists = $true; Reason = $state.Message } }
    if ($state.State -in 'ready', 'other') {
        return @{ Ok = $true; Created = $false; Reason = 'already a repository' }
    }
    if (-not $PSCmdlet.ShouldProcess($target, (Format-YurunaOperatorMessage -Key 'runner.operator_37c6d3d1e44ac68b'))) {
        return @{ Ok = $true; Created = $false; Reason = 'WhatIf' }
    }
    try {
        $store = New-YurunaPoolConfigurationStore -Path $target -Confirm:$false
        return @{ Ok = $true; Created = [bool]$store.Created; Reason = $store.Reason }
    } catch {
        # Surfaced, not swallowed: the caller's clone is about to fail anyway, and
        # "the store could not be created, or completed, because <reason>" is the
        # message that names the real blocker (an unwritable mount, a NAS credential
        # that authenticated read-only).
        return @{ Ok = $false; Created = $false; Exists = ($state.State -ne 'absent'); Reason = $_.Exception.Message }
    }
}

function Open-YurunaPoolAdminStore {
    <#
    .SYNOPSIS
        Resolve and open the pool configuration repository with one consistent error contract.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param([string]$ConfigurationGitUrl, [string]$ConfigurationDir)
    $target = Resolve-YurunaPoolAdminTarget -ConfigurationGitUrl $ConfigurationGitUrl -ConfigurationDir $ConfigurationDir
    if ([string]::IsNullOrWhiteSpace($target.ConfigurationGitUrl)) {
        return @{ Ok = $false; Target = $target; Error = (Format-YurunaOperatorMessage -Key 'runner.operator_7dd0aa845d3a93ea') }
    }
    if (-not $PSCmdlet.ShouldProcess($target.ConfigurationDir, 'Open pool configuration repository')) { return @{ Ok = $false; Target = $target; Error = 'Open declined.' } }
    $opened = Open-YurunaPoolConfiguration -ConfigurationGitUrl $target.ConfigurationGitUrl -ConfigurationDir $target.ConfigurationDir `
        -AutomaticClone:([string]::IsNullOrWhiteSpace($ConfigurationDir)) -Confirm:$false
    $errorText = if ($opened.Ok) { '' } else { Format-YurunaOperatorMessage -Key 'runner.operator_5080fa98b3c9b51c' -Arguments @{ configurationRepositoryUrl = "$($target.ConfigurationGitUrl)"; error = "$($opened.Error)" } }
    return @{ Ok = [bool]$opened.Ok; Target = $target; Error = $errorText }
}

function Publish-YurunaPoolDocChange {
    <#
    .SYNOPSIS
        Save a validated document and require successful configuration publication.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$ConfigurationDir, [Parameter(Mandatory)][string]$RelPath,
        [Parameter(Mandatory)]$Doc, [Parameter(Mandatory)][string]$SchemaName,
        [Parameter(Mandatory)][string]$Message)
    if (-not $PSCmdlet.ShouldProcess($ConfigurationDir, $Message)) { return @{ Ok = $false; Pushed = $false; Error = 'Publication declined.' } }
    $saved = Save-YurunaPoolDoc -ConfigurationDir $ConfigurationDir -RelPath $RelPath -Doc $Doc -SchemaName $SchemaName -Confirm:$false
    if (-not $saved.Ok) { return @{ Ok = $false; Pushed = $false; Error = (Format-YurunaOperatorMessage -Key 'runner.operator_9c27a25b6843707d' -Arguments @{ error = "$($saved.Error)" }) } }
    $published = Publish-YurunaPoolConfiguration -ConfigurationDir $ConfigurationDir -Message $Message -Confirm:$false
    $key = if (-not $published.Ok) { 'runner.operator_493d8875345272bb' } else { 'runner.operator_d7dcddaba0a5b0ef' }
    $errorText = if ($published.Ok -and $published.Pushed) { '' } else { Format-YurunaOperatorMessage -Key $key -Arguments @{ error = "$($published.Error)" } }
    return @{ Ok = [bool]($published.Ok -and $published.Pushed); Pushed = [bool]$published.Pushed; Error = $errorText }
}

# A re-import (Import-Module -Force) drops this table, and a lock whose stream was dropped with it
# would stay held by this process and block the next Open of the same clone until the process ends.
$ExecutionContext.SessionState.Module.OnRemove = { Unlock-YurunaPoolConfigurationClone -All }

Export-ModuleMember -Function Open-YurunaPoolAdminStore, Publish-YurunaPoolDocChange, `
    Resolve-YurunaPoolSchemaPath, Test-YurunaPoolDocValid, Test-YurunaPoolConfigurationFile, `
    Lock-YurunaPoolConfigurationClone, Unlock-YurunaPoolConfigurationClone, `
    Open-YurunaPoolConfiguration, Read-YurunaPoolsDoc, Save-YurunaPoolDoc, Publish-YurunaPoolConfiguration, `
    Get-YurunaPoolFromDoc, Update-YurunaPoolRingCanary, Resolve-YurunaPoolAdminTarget, ConvertTo-YurunaHostID, `
    New-YurunaPoolConfigurationStore, Initialize-YurunaPoolConfigurationStorePath
