<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42bb2613-9d4e-4ac0-aeb2-0784a83e7a8a
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test host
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

# Git and project-clone helpers: ../../../docs/test-harness.md#module-responsibilities.

Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Common.psm1') -DisableNameChecking
function Get-GitUpstreamStatus {
    <#
    .SYNOPSIS
        Classify a git working tree vs its upstream: no-tree / no-upstream /
        up-to-date / ahead / behind / diverged.
    .DESCRIPTION
        Pure read-only -- does NOT fetch, so the result reflects whatever the
        local refs currently say. Test-RepoFreshness (Test.ConfigValidator) maps
        this diagnostic state to a PASS/WARN row. Framework updates resolve an
        exact upstream snapshot independently of this ancestry classification.
    .OUTPUTS
        [hashtable] @{ State; Ahead; Behind; Local; Remote }
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path (Join-Path $Path '.git'))) {
        return @{ State = 'no-tree'; Ahead = 0; Behind = 0; Local = $null; Remote = $null }
    }
    $local = & git -C $Path rev-parse HEAD 2>$null
    if ($local) { $local = "$local".Trim() }
    $remote = & git -C $Path rev-parse '@{u}' 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $remote) {
        return @{ State = 'no-upstream'; Ahead = 0; Behind = 0; Local = $local; Remote = $null }
    }
    $remote = "$remote".Trim()
    if ($local -eq $remote) {
        return @{ State = 'up-to-date'; Ahead = 0; Behind = 0; Local = $local; Remote = $remote }
    }
    # Count-based classification is equivalent to merge-base: behind == 0 iff
    # remote is an ancestor of local (ahead), ahead == 0 iff local is an
    # ancestor of remote (behind), both > 0 iff the histories diverged.
    $behind = 0; $ahead = 0
    $behindRaw = & git -C $Path rev-list --count "$local..$remote" 2>$null
    $behindExit = $LASTEXITCODE
    $aheadRaw = & git -C $Path rev-list --count "$remote..$local" 2>$null
    $aheadExit = $LASTEXITCODE
    if ($behindExit -ne 0 -or $aheadExit -ne 0 -or
        -not [int]::TryParse("$behindRaw".Trim(), [ref]$behind) -or
        -not [int]::TryParse("$aheadRaw".Trim(), [ref]$ahead)) {
        # A failed / unparseable rev-list count must NOT collapse to 'up-to-date' (a false
        # healthy). Report 'unknown' so callers treat it as WARN/skip rather than clean.
        return @{ State = 'unknown'; Ahead = 0; Behind = 0; Local = $local; Remote = $remote }
    }
    $state = if ($behind -gt 0 -and $ahead -eq 0) { 'behind' }
             elseif ($ahead -gt 0 -and $behind -eq 0) { 'ahead' }
             elseif ($ahead -gt 0 -and $behind -gt 0) { 'diverged' }
             else { 'up-to-date' }
    return @{ State = $state; Ahead = $ahead; Behind = $behind; Local = $local; Remote = $remote }
}

function Test-GitRemoteAuthFailure {
    <#
    .SYNOPSIS
        Pure text classifier: does this git fetch/pull/ls-remote output carry a
        credential / authorization signature (a stale or missing GitHub login),
        as opposed to a network outage or a local-branch condition?
    .DESCRIPTION
        Lets the pull path fail FAST with an actionable "refresh GitHub access"
        message instead of a runner blocking on git's interactive username /
        password prompt. With the credential-prompt env neutralized
        (GIT_TERMINAL_PROMPT=0), a missing credential surfaces as "terminal
        prompts disabled"; an expired / wrong one as "Authentication failed" or
        "Invalid username or password"; a private repo the current identity can
        no longer see as "Repository not found"; an expired PAT / unauthorized
        SSO as an HTTPS "returned error: 401|403"; an SSH key that is not loaded
        as "Permission denied (publickey)". Every one is fixed by refreshing the
        login, not by retrying -- so the caller stops rather than burning its
        retry budget.
    .OUTPUTS
        [bool] $true when the output matches an auth/authorization signature.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter()][AllowNull()][AllowEmptyString()][string]$Output)
    if ([string]::IsNullOrWhiteSpace($Output)) { return $false }
    return [bool]($Output -match '(?i)(terminal prompts disabled|could not read (Username|Password)|Authentication failed|Invalid username or password|Permission denied \(publickey\)|Repository not found|returned error: 40[13])')
}

function Get-YurunaGitCredentialArg {
    <#
    .SYNOPSIS
        The `git -c ...` arguments that make git authenticate to github.com with
        $env:GH_TOKEN, or an empty array when GH_TOKEN is unset. Pure (reads only
        the environment variable).
    .DESCRIPTION
        Plain `git` does NOT read GH_TOKEN -- only the GitHub CLI (`gh`) does --
        so a host whose only GitHub credential is GH_TOKEN (a headless runner, a
        freshly-imaged pool host, a CI box) fails every https fetch/pull/clone with
        "could not read Username", even though the operator set the token
        expecting git to use it. This returns an inline credential helper, SCOPED
        to https://github.com, that answers git's credential request with the token
        as the password for an x-access-token user.

        Two properties matter:
          * SCOPED to github.com, so the token is never offered to any other
            remote (a private mirror, the LAN pool configuration repository, a file:// URL).
          * The helper reads $GH_TOKEN at RUN TIME from the environment git passes
            it, so the token value never appears on a command line (visible to
            `ps`), in git config, or in a log -- only the fixed helper string and
            the literal variable name `$GH_TOKEN` do.

        GitHub tokens are `[A-Za-z0-9_]` (classic) or `github_pat_[A-Za-z0-9_]`
        (fine-grained), so the unquoted `$GH_TOKEN` expansion in the POSIX-sh
        helper is shell-safe. The `!`-prefixed helper runs under git's shell
        (`/bin/sh`, or Git-for-Windows' bundled sh), so it is cross-platform.
    .OUTPUTS
        [string[]] -- the -c argument pairs, or an empty array when no token.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseOutputTypeCorrectly', '',
        Justification = 'Returns a [string[]] of git -c args; callers always wrap with @(...), so the pipeline unroll into object[] is harmless and re-collected.')]
    [CmdletBinding()]
    [OutputType([string[]])]
    param()
    if ([string]::IsNullOrWhiteSpace($env:GH_TOKEN)) { return @() }
    # First value '' resets any inherited helper FOR github.com so only ours
    # answers; the second installs the inline helper. Single-quoted so PowerShell
    # keeps $GH_TOKEN literal for git's shell to expand at run time.
    $reset  = 'credential.https://github.com.helper='
    $helper = 'credential.https://github.com.helper=!f() { echo username=x-access-token; echo password=$GH_TOKEN; }; f'
    return [string[]]@('-c', $reset, '-c', $helper)
}

function Get-GitHubCliCredentialArgument {
    <#
    .SYNOPSIS
        The `git -c ...` arguments that make git authenticate to github.com
        through the GitHub CLI's stored login (`gh auth git-credential`), or an
        empty array when gh is not on PATH.
    .DESCRIPTION
        `gh auth login` stores its credential in gh's own config/keyring --
        plain git never sees it unless `gh auth setup-git` also wrote gh into
        the user's gitconfig, a step the login flow only offers on the
        interactive HTTPS path (and `gh repo clone` injects only for the clone
        itself). On Linux git has no default credential store at all, so a host
        bootstrapped with `gh auth login` + `gh repo clone` authenticates the
        clone and then fails every later fetch/pull with "could not read
        Username". This returns the same per-invocation injection gh itself
        uses: gh's credential-helper plumbing, SCOPED to https://github.com so
        the login is never offered to any other remote.

        `gh auth git-credential` speaks git's credential protocol and never
        prompts; when gh holds no login it simply answers nothing, which
        surfaces as a normal auth failure for the caller's fallback chain.
        The helper says bare `gh` (not a resolved absolute path): git runs
        helpers through its shell, which inherits this process's PATH -- the
        same PATH that just resolved gh -- and an absolute Windows path
        ('Program Files' spaces) would need sh-side quoting.
    .OUTPUTS
        [string[]] -- the -c argument pairs, or an empty array when gh is absent.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseOutputTypeCorrectly', '',
        Justification = 'Returns a [string[]] of git -c args; callers always wrap with @(...), so the pipeline unroll into object[] is harmless and re-collected.')]
    [CmdletBinding()]
    [OutputType([string[]])]
    param()
    if (-not (Get-Command -Name 'gh' -CommandType Application -ErrorAction SilentlyContinue)) { return @() }
    # Same reset-then-install shape as Get-YurunaGitCredentialArg: the '' value
    # clears inherited helpers FOR github.com so only gh answers this attempt.
    $reset  = 'credential.https://github.com.helper='
    $helper = 'credential.https://github.com.helper=!gh auth git-credential'
    return [string[]]@('-c', $reset, '-c', $helper)
}

function Get-YurunaGitAuthAttemptList {
    <#
    .SYNOPSIS
        The ordered credentialed attempts for a network git call against
        github.com: the explicit GH_TOKEN first, then the gh CLI's stored
        login. Empty when the host has neither source.
    .DESCRIPTION
        One place owns the source ORDER so every network-git path (the inner
        runner's Invoke-GitNetworkCommand, the outer runner's bounded runner)
        chains identically. GH_TOKEN outranks the gh login because an explicit
        environment token is deliberate operator intent -- the same precedence
        gh itself applies. Callers run these before a plain (unmodified) git
        attempt, which stays the last resort so the machine's own credential
        manager / SSH agent can still win.

        Descriptors are hashtables, never nested bare arrays: a nested array
        return unrolls one level on the pipeline and an empty inner array
        vanishes entirely.
    .OUTPUTS
        [hashtable[]] -- @{ Source = <label for logs>; Args = [string[]] git -c pairs },
        in the order the attempts should run.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseOutputTypeCorrectly', '',
        Justification = 'Returns a [hashtable[]]; callers always wrap with @(...), so the pipeline unroll into object[] is harmless and re-collected.')]
    [CmdletBinding()]
    [OutputType([hashtable[]])]
    param()
    $attempts = [System.Collections.Generic.List[hashtable]]::new()
    $token = @(Get-YurunaGitCredentialArg)
    if ($token.Count -gt 0) { $attempts.Add(@{ Source = 'GH_TOKEN'; Args = [string[]]$token }) }
    $ghCli = @(Get-GitHubCliCredentialArgument)
    if ($ghCli.Count -gt 0) { $attempts.Add(@{ Source = 'gh CLI login'; Args = [string[]]$ghCli }) }
    return $attempts.ToArray()
}

function Invoke-GitNetworkCommandOnce {
    <#
    .SYNOPSIS
        One prompt-proof network-git run (see Invoke-GitNetworkCommand). Prefers
        the bounded, process-tree-killing pool-sync runner when it is loaded;
        otherwise uses the same bounded native runner directly. Child-only
        environment overrides never change the caller's locale or credentials.
    .OUTPUTS
        [hashtable] @{ ExitCode; Output }.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string[]]$GitArgs,
        [Parameter()][int]$TimeoutSeconds = 60
    )
    if (Get-Command Invoke-PoolSyncGitCapture -ErrorAction SilentlyContinue) {
        $r = Invoke-PoolSyncGitCapture -ArgumentList $GitArgs -TimeoutSeconds $TimeoutSeconds
        $text = ((@($r.StdOut, $r.StdErr) | Where-Object { $_ }) -join "`n").Trim()
        return @{ ExitCode = [int]$r.ExitCode; Output = $text }
    }
    $r = Invoke-BoundedNativeCommand -FilePath 'git' -ArgumentList $GitArgs -TimeoutSeconds $TimeoutSeconds -Environment @{ LC_ALL = 'C'; LANG = 'C'; LANGUAGE = 'C'; GIT_TERMINAL_PROMPT = '0'; GIT_ASKPASS = ''; SSH_ASKPASS = ''; GCM_INTERACTIVE = 'never' } -MaxCapturedChars 262144
    $exitCode = if (-not $r.Started -or (Test-BoundedNativeResultComplete -Result $r)) { [int]$r.ExitCode } else { 124 }
    $text = ((@($r.StdOut, $r.StdErr) | Where-Object { $_ }) -join "`n").Trim()
    if (-not $text -and $exitCode -eq -1) { $text = "Git could not be started. $($r.StartError)".Trim() }
    if (-not $text -and $exitCode -eq 124) { $text = 'Git timed out or returned incomplete output.' }
    return @{ ExitCode = $exitCode; Output = $text }
}

function Invoke-GitNetworkCommand {
    <#
    .SYNOPSIS
        Run a network-touching git command (fetch / pull / ls-remote / clone) so
        it can NEVER block on an interactive credential prompt, never hang the
        runner, AND authenticate to github.com with every credential source the
        host actually has.
    .DESCRIPTION
        An unattended runner -- and, on the bare-pwsh path, the INTERACTIVE outer
        loop -- would otherwise stall forever inside git the moment a stale or
        missing GitHub credential makes git prompt for a username (the block is
        inside the git child, so a wall-clock check in the caller can't catch it).
        Prompt-proofing is handled by Invoke-GitNetworkCommandOnce.

        On top of that this is the ONE place the inner runner's git talks to a
        remote, so it is where the host's GitHub credential sources are chained
        (order owned by Get-YurunaGitAuthAttemptList): a github.com-scoped
        GH_TOKEN helper first, then the gh CLI's stored login -- so `gh auth
        login` alone is enough, no `gh auth setup-git` / gitconfig edit needed
        -- and always a plain run last (the machine's credential manager or SSH
        agent may hold a credential the other sources do not). A failed attempt
        falls through to the next source only when the failure is
        credential-shaped (Test-GitRemoteAuthFailure); a network outage fails
        identically for every source, so it is returned immediately instead of
        burning another bounded timeout per source. With no token and no gh, a
        single plain run happens exactly as before.
    .OUTPUTS
        [hashtable] @{ ExitCode; Output }. ExitCode is 124 on a pool-sync timeout,
        -1 when git could not be started.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string[]]$GitArgs,
        [Parameter()][int]$TimeoutSeconds = 60,
        [DateTimeOffset]$DeadlineUtc = [DateTimeOffset]::MaxValue
    )
    $bounded = $PSBoundParameters.ContainsKey('DeadlineUtc')
    if ($bounded) { $DeadlineUtc = [DateTimeOffset]::new([Math]::Min($DeadlineUtc.UtcTicks, [DateTimeOffset]::UtcNow.AddSeconds($TimeoutSeconds).UtcTicks), [TimeSpan]::Zero) }
    foreach ($attempt in @(Get-YurunaGitAuthAttemptList)) {
        $remaining = if ($bounded) { [int][Math]::Floor(($DeadlineUtc - [DateTimeOffset]::UtcNow).TotalSeconds) } else { $TimeoutSeconds }
        if ($remaining -lt 1) { return @{ ExitCode = 124; Output = 'Git exceeded the enclosing deadline.' } }
        # The -c auth args are git GLOBAL options, so they must precede the
        # subcommand -- prepend them to whatever the caller passed (which starts
        # with a global like -C or the subcommand itself).
        $r = Invoke-GitNetworkCommandOnce -GitArgs (@($attempt.Args) + @($GitArgs)) -TimeoutSeconds $remaining
        if ($r.ExitCode -eq 0) { return $r }
        if (-not (Test-GitRemoteAuthFailure -Output $r.Output)) { return $r }
        Write-Verbose "Invoke-GitNetworkCommand: the $($attempt.Source) attempt was rejected as unauthorized; trying the next credential source."
    }
    $remaining = if ($bounded) { [int][Math]::Floor(($DeadlineUtc - [DateTimeOffset]::UtcNow).TotalSeconds) } else { $TimeoutSeconds }
    if ($remaining -lt 1) { return @{ ExitCode = 124; Output = 'Git exceeded the enclosing deadline.' } }
    return Invoke-GitNetworkCommandOnce -GitArgs $GitArgs -TimeoutSeconds $remaining
}

function Get-GitFirstOutputLine {
    <#
    .SYNOPSIS
        The first nonblank line of a git command's captured output, trimmed, or
        an empty string when there is none.
    .DESCRIPTION
        git puts the sentence a human needs first ("remote: Invalid username or
        token", "Repository not found") and follows it with the "fatal:" restating
        of the same thing, so a one-line quote is what belongs in a report line
        that already carries its own explanation.
    .OUTPUTS
        [string]
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter()][AllowNull()][AllowEmptyString()][string]$Output)
    if ([string]::IsNullOrWhiteSpace($Output)) { return '' }
    $line = (($Output -split "`r?`n") | Where-Object { $_ -match '\S' } | Select-Object -First 1)
    if (-not $line) { return '' }
    return ([string]$line).Trim()
}

function Get-GitAuthRefreshRemedy {
    <#
    .SYNOPSIS
        The ways an operator can restore a working github.com credential on this
        host, one option per element, ordered the way the runner tries them.
    .DESCRIPTION
        An auth-shaped git failure (Test-GitRemoteAuthFailure) has exactly one
        remedy no matter which check tripped over it, and a reader who is handed
        a different wording per call site has to work out whether they are
        looking at the same problem twice. Owning the list here keeps the
        interactive banner and the pre-cycle gate's FAIL text saying the same
        thing, and adding a credential source updates both at once.

        Returned unformatted -- no bullets, no leading spaces -- because callers
        render it differently: a multi-line banner has room for a list, a single
        FAIL line embedded in a report does not.
    .OUTPUTS
        [string[]] -- the remedies, most-preferred first.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseOutputTypeCorrectly', '',
        Justification = 'Returns a [string[]]; callers always wrap with @(...), so the pipeline unroll into object[] is harmless and re-collected.')]
    [CmdletBinding()]
    [OutputType([string[]])]
    param()
    return [string[]]@(
        "gh auth login   (the runner picks up the gh CLI's stored login by itself)",
        'export GH_TOKEN=<valid token for GitHub>',
        'refresh your git credential helper / re-enter the personal access token'
    )
}

function Write-GitAuthRefreshBanner {
    <#
    .SYNOPSIS
        Emit the actionable "GitHub access needs refreshing" message when a git
        fetch/pull failed because the cached credential is missing or expired
        (classified by Test-GitRemoteAuthFailure), so the operator refreshes the
        login in one step instead of debugging a silent hang.
    #>
    [CmdletBinding()]
    param(
        [Parameter()][AllowEmptyString()][string]$RemoteUrl,
        [Parameter()][AllowEmptyString()][string]$GitOutput
    )
    $remote = if ([string]::IsNullOrWhiteSpace($RemoteUrl)) { 'origin' } else { $RemoteUrl.Trim() }
    $first  = Get-GitFirstOutputLine -Output $GitOutput
    $said   = if ($first) { "`n  git said: $first" } else { '' }
    $options = ((@(Get-GitAuthRefreshRemedy) | ForEach-Object { "    * $_" }) -join "`n")
    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_def404610b1df98a' -Arguments @{ remote = "$remote"; options = "$options"; said = "$said" })
}

function ConvertFrom-GitMirrorJson {
    <# .SYNOPSIS
        Decode a bounded protocol object without accepting duplicate keys.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][byte[]]$Bytes, [int]$MaximumBytes = 65536)
    if ($Bytes.Length -eq 0 -or $Bytes.Length -gt $MaximumBytes) { throw 'mirror-invalid-response' }
    $text = [Text.UTF8Encoding]::new($false, $true).GetString($Bytes)
    $options = [System.Text.Json.JsonDocumentOptions]::new()
    $options.MaxDepth = 8
    $document = [System.Text.Json.JsonDocument]::Parse($text, $options)
    try {
        if ($document.RootElement.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { throw 'mirror-invalid-response' }
        $visit = {
            param($Element)
            if ($Element.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) {
                $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
                foreach ($property in $Element.EnumerateObject()) {
                    if (-not $names.Add($property.Name)) { throw 'mirror-invalid-response' }
                    & $visit $property.Value
                }
            } elseif ($Element.ValueKind -eq [System.Text.Json.JsonValueKind]::Array) {
                foreach ($item in $Element.EnumerateArray()) { & $visit $item }
            }
        }
        & $visit $document.RootElement
        $values = ConvertFrom-Json -InputObject $text -AsHashtable -Depth 8
        # PowerShell versions differ in automatic ISO timestamp conversion.
        # Protocol strings must retain their exact spelling on every host.
        foreach ($property in $document.RootElement.EnumerateObject()) {
            if ($property.Value.ValueKind -eq [System.Text.Json.JsonValueKind]::String) {
                $values[$property.Name] = $property.Value.GetString()
            }
        }
        return $values
    } finally { $document.Dispose() }
}

function Get-GitMirrorVerificationKey {
    <# .SYNOPSIS
        Validate operator-enrolled SPKI keys before any mirror request.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowEmptyCollection()][object[]]$PublicKeys = @())
    $keys = @{}
    foreach ($encoded in $PublicKeys) {
        if ($encoded -isnot [string] -or $encoded -cnotmatch '^[A-Za-z0-9+/]+={0,2}$') { throw 'Invalid Git mirror verification key.' }
        $bytes = [Convert]::FromBase64String($encoded)
        if ($bytes.Length -gt 1024) { throw 'Invalid Git mirror verification key size.' }
        $rsa = [Security.Cryptography.RSA]::Create()
        try {
            $read = 0
            $rsa.ImportSubjectPublicKeyInfo($bytes, [ref]$read)
            if ($read -ne $bytes.Length -or $rsa.KeySize -lt 3072) { throw 'Invalid Git mirror verification key strength.' }
            $id = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
            $keys[$id] = $bytes
        } finally { $rsa.Dispose() }
    }
    return $keys
}

function Test-GitMirrorReceipt {
    <# .SYNOPSIS
        Authenticate exact payload bytes, then bind their repository, ref and nonce.
    .DESCRIPTION
        A receipt is authority only with a currently enrolled key. The outer
        key ID selects a key; its untrusted fields never select source content.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][byte[]]$Bytes,
        [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][string]$Ref,
        [Parameter(Mandatory)][string]$Nonce,
        [Parameter(Mandatory)][hashtable]$VerificationKeys,
        [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow
    )
    $result = @{ success = $false; reason = 'mirror-receipt-invalid'; payload = $null }
    try {
        $envelope = ConvertFrom-GitMirrorJson -Bytes $Bytes
        if ($envelope.Count -ne 3 -or $envelope.keyId -isnot [string] -or $envelope.keyId -cnotmatch '^[0-9a-f]{64}$' -or
            $envelope.payload -isnot [string] -or $envelope.signature -isnot [string]) { return $result }
        if (-not $VerificationKeys.ContainsKey($envelope.keyId)) { $result.reason = 'mirror-key-not-enrolled'; return $result }
        if ($envelope.payload -cnotmatch '^[A-Za-z0-9+/]+={0,2}$' -or $envelope.signature -cnotmatch '^[A-Za-z0-9+/]+={0,2}$') { return $result }
        $payloadBytes = [Convert]::FromBase64String($envelope.payload)
        $signature = [Convert]::FromBase64String($envelope.signature)
        if ($payloadBytes.Length -gt 32768 -or $signature.Length -gt 1024) { return $result }
        $rsa = [Security.Cryptography.RSA]::Create()
        try {
            $read = 0
            $rsa.ImportSubjectPublicKeyInfo($VerificationKeys[$envelope.keyId], [ref]$read)
            if (-not $rsa.VerifyData($payloadBytes, $signature, [Security.Cryptography.HashAlgorithmName]::SHA256,
                    [Security.Cryptography.RSASignaturePadding]::Pkcs1)) {
                return $result
            }
        } finally { $rsa.Dispose() }
        $payload = ConvertFrom-GitMirrorJson -Bytes $payloadBytes -MaximumBytes 32768
        $allowed = @('schemaVersion', 'keyId', 'nonce', 'repository', 'ref', 'resolvedDefaultBranch', 'selectedSha', 'fetchRef',
            'objectReady', 'upstreamOutcome', 'originCheckedAt', 'issuedAt', 'expiresAt', 'status', 'reason', 'detail', 'operationId', 'operationExpiresAt')
        foreach ($name in $payload.Keys) { if ($allowed -cnotcontains $name) { return $result } }
        if ($payload.ContainsKey('detail') -and $payload.detail -isnot [string]) { return $result }
        if ($payload.schemaVersion -isnot [long] -and $payload.schemaVersion -isnot [int]) { return $result }
        if ($payload.schemaVersion -ne 1) { $result.reason = 'mirror-unsupported'; return $result }
        foreach ($name in @('keyId', 'nonce', 'repository', 'ref', 'resolvedDefaultBranch', 'selectedSha', 'fetchRef',
                'upstreamOutcome', 'originCheckedAt', 'issuedAt', 'expiresAt', 'status', 'reason')) {
            if (-not $payload.ContainsKey($name) -or $payload[$name] -isnot [string]) { return $result }
        }
        if ($payload.objectReady -isnot [bool] -or $payload.keyId -cne $envelope.keyId -or
            $payload.repository -cne $Repository -or $payload.ref -cne $Ref -or $payload.nonce -cne $Nonce) {
            return $result
        }
        if ($payload.status -cnotin @('ready', 'stale', 'pending', 'error')) { return $result }
        if ($payload.upstreamOutcome -cnotin @('confirmed', 'transport', 'auth-denied', 'ref-missing', 'not-checked') -and
            -not ($payload.status -eq 'error' -and -not $payload.objectReady -and $payload.upstreamOutcome -cin @('capacity', 'local-error'))) { return $result }
        $dates = @{}
        foreach ($name in @('issuedAt', 'expiresAt', 'originCheckedAt')) {
            if ($name -eq 'originCheckedAt' -and -not $payload[$name] -and -not $payload.objectReady) { continue }
            if ($payload[$name] -cnotmatch '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,9})?Z$') { return $result }
            $dates[$name] = [DateTimeOffset]::Parse($payload[$name], [Globalization.CultureInfo]::InvariantCulture)
        }
        if ($dates.issuedAt -gt $Now.AddSeconds(60) -or $dates.expiresAt -lt $Now.AddSeconds(-60) -or
            $dates.expiresAt -le $dates.issuedAt -or ($dates.expiresAt - $dates.issuedAt).TotalSeconds -gt 300 -or
            ($dates.ContainsKey('originCheckedAt') -and $dates.originCheckedAt -gt $dates.issuedAt.AddSeconds(60))) {
            $result.reason = 'mirror-receipt-time-invalid'; return $result
        }
        if ($payload.objectReady) {
            if ($payload.selectedSha -cnotmatch '^[0-9a-f]{40}$' -or $payload.fetchRef -cne "refs/yuruna/pins/$($payload.selectedSha)" -or
                ($payload.resolvedDefaultBranch -and $payload.resolvedDefaultBranch -cnotmatch '^refs/heads/[^\s~^:?*\[\\]+$')) { return $result }
        } elseif ($payload.selectedSha -or $payload.fetchRef) { return $result }
        if (($payload.status -eq 'ready' -and ($payload.upstreamOutcome -ne 'confirmed' -or -not $payload.objectReady)) -or
            ($payload.status -eq 'stale' -and ($payload.upstreamOutcome -ne 'transport' -or -not $payload.objectReady))) { return $result }
        if ($payload.status -eq 'pending') {
            if ($payload.operationId -isnot [string] -or $payload.operationId -cnotmatch '^[A-Za-z0-9_-]{1,128}$' -or
                $payload.operationExpiresAt -isnot [string] -or $payload.operationExpiresAt -cnotmatch '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,9})?Z$') { return $result }
            if ([DateTimeOffset]::Parse($payload.operationExpiresAt, [Globalization.CultureInfo]::InvariantCulture) -le $Now) {
                $result.reason = 'mirror-budget-exhausted'; return $result
            }
        }
        $result.success = $true; $result.reason = ''; $result.payload = $payload
    } catch { Write-Verbose "Mirror receipt rejected: $($_.Exception.GetType().Name)" }
    return $result
}

function Get-GitMirrorRepository {
    <# .SYNOPSIS
        Recognize canonical GitHub sources without changing other repository URLs.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Url)
    $path = ''
    if ($Url -cmatch '^git@github\.com:([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?$') { $path = $Matches[1] }
    elseif ($Url -cmatch '^(?:https://github\.com/|ssh://git@github\.com/)([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?/?$') { $path = $Matches[1] }
    if ($path -and @($path.Split('/') | Where-Object { $_ -in @('.', '..') }).Count -eq 0) { return $path.ToLowerInvariant() }
    return ''
}

function Test-GitCredentialedUrl {
    <# .SYNOPSIS
        Keep legacy URLs with embedded HTTP credentials outside mirror provenance.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([string]$Url)
    $uri = $null
    return [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri) -and $uri.Scheme -in @('http', 'https') -and [bool]$uri.UserInfo
}

function Invoke-GitMirrorHttpRequest {
    <# .SYNOPSIS
        Read a small mirror response directly, without proxy credentials or redirects.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$Url, [string]$Body = '', [double]$TimeoutSeconds = 20)
    $result = @{ success = $false; statusCode = 0; bytes = [byte[]]@(); reason = 'mirror-unavailable' }
    if ($TimeoutSeconds -le 0) { $result.reason = 'mirror-budget-exhausted'; return $result }
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.UseProxy = $false; $handler.AllowAutoRedirect = $false; $handler.UseCookies = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $cancel = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($TimeoutSeconds))
    $request = [Net.Http.HttpRequestMessage]::new($(if ($Body) { [Net.Http.HttpMethod]::Post } else { [Net.Http.HttpMethod]::Get }), $Url)
    if ($Body) { $request.Content = [Net.Http.StringContent]::new($Body, [Text.Encoding]::UTF8, 'application/json') }
    $response = $null; $stream = $null; $memory = [IO.MemoryStream]::new()
    try {
        $response = $client.SendAsync($request, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cancel.Token).GetAwaiter().GetResult()
        $result.statusCode = [int]$response.StatusCode
        if ($response.Content.Headers.ContentLength -gt 65536) { $result.reason = 'mirror-receipt-invalid'; return $result }
        $stream = $response.Content.ReadAsStreamAsync($cancel.Token).GetAwaiter().GetResult()
        $buffer = [byte[]]::new(4096)
        while (($count = $stream.ReadAsync($buffer, 0, $buffer.Length, $cancel.Token).GetAwaiter().GetResult()) -gt 0) {
            if ($memory.Length + $count -gt 65536) { $result.reason = 'mirror-receipt-invalid'; return $result }
            $memory.Write($buffer, 0, $count)
        }
        $result.bytes = $memory.ToArray()
        $result.success = $response.IsSuccessStatusCode
        if ($result.success) { $result.reason = '' }
    } catch { if ($cancel.IsCancellationRequested) { $result.reason = 'mirror-budget-exhausted' } }
    finally {
        if ($stream) { $stream.Dispose() }; if ($response) { $response.Dispose() }
        $memory.Dispose(); $request.Dispose(); $cancel.Dispose(); $client.Dispose()
    }
    return $result
}

function Resolve-GitOriginSelection {
    <# .SYNOPSIS
        Confirm a requested origin ref without guessing a branch or accepting another ref.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([string]$RepositoryUrl, [string]$Ref, [DateTimeOffset]$DeadlineUtc, [scriptblock]$Clock = { [DateTimeOffset]::UtcNow })
    $result = @{ success = $false; selectedSha = ''; resolvedDefaultBranch = ''; failureClass = 'bootstrap_sync'; reason = 'origin-error' }
    $seconds = [Math]::Floor(($DeadlineUtc - [DateTimeOffset](& $Clock)).TotalSeconds)
    if ($seconds -lt 1) { $result.failureClass = 'network_timeout'; $result.reason = 'origin-transport'; return $result }
    $requested = @($Ref)
    if ($Ref.StartsWith('refs/tags/', [StringComparison]::Ordinal)) { $requested += "$Ref^{}" }
    $probe = Invoke-GitNetworkCommand -GitArgs (@('ls-remote', '--symref', '--exit-code', '--', $RepositoryUrl) + $requested) -TimeoutSeconds ([int][Math]::Min(30, $seconds)) -DeadlineUtc $DeadlineUtc
    if ($probe.ExitCode -eq 0) {
        foreach ($line in ([string]$probe.Output).Split("`n")) {
            if ($line.TrimEnd("`r") -cmatch '^ref: (refs/heads/[^\s]+)\tHEAD$') { $result.resolvedDefaultBranch = $Matches[1] }
            elseif ($line.TrimEnd("`r") -cmatch '^([0-9a-f]{40})\t(.+)$') {
                if ($Matches[2] -ceq $Ref -or $Matches[2] -ceq "$Ref^{}") { $result.selectedSha = $Matches[1] }
            }
        }
        if ($result.selectedSha) { $result.success = $true; $result.failureClass = ''; $result.reason = ''; return $result }
    }
    if ($probe.ExitCode -eq 2) { $result.failureClass = 'project_access_denied'; $result.reason = 'ref-missing-confirmed' }
    elseif (Test-GitRemoteAuthFailure -Output $probe.Output) { $result.failureClass = 'project_access_denied'; $result.reason = 'mirror-auth-denied' }
    elseif ($probe.ExitCode -eq 124 -or [string]$probe.Output -match '(?i)could not resolve|couldn.t resolve|failed to connect|connection (?:timed out|refused|reset)|network is unreachable|operation (?:timed out|too slow)|connection closed|temporary failure in name resolution|TLS connection was non-properly terminated|SSL_ERROR_SYSCALL|unexpected eof while reading|unexpected disconnect|remote end hung up') {
        $result.failureClass = 'network_timeout'; $result.reason = 'origin-transport'
    }
    return $result
}

$script:GitMirrorCapabilityCache = @{}

function Get-GitMirrorNonce {
    <# .SYNOPSIS
        Generate an independent challenge for each source-selection operation.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    return [Convert]::ToBase64String([Security.Cryptography.RandomNumberGenerator]::GetBytes(16)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function Test-GitStaleReplacement {
    <# .SYNOPSIS
        Permit stale replacement only when installed provenance proves it is older.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [System.Collections.IDictionary]$Selection,
        [string]$InstalledRevision,
        [System.Collections.IDictionary]$InstalledProvenance
    )
    if ($Selection.verification -ne 'mirror-stale' -or -not $InstalledRevision -or $InstalledRevision -ceq $Selection.selectedSha) { return $true }
    if (-not $InstalledProvenance -or $InstalledProvenance.selectedSha -cne $InstalledRevision -or
        $InstalledProvenance.repository -cne $Selection.repository -or $InstalledProvenance.ref -cne $Selection.ref -or
        $InstalledProvenance.verification -cnotin @('mirror-confirmed', 'origin-direct') -or -not $InstalledProvenance.originCheckedAt) { return $false }
    try {
        return [DateTimeOffset]::Parse($InstalledProvenance.originCheckedAt, [Globalization.CultureInfo]::InvariantCulture) -lt
            [DateTimeOffset]::Parse($Selection.originCheckedAt, [Globalization.CultureInfo]::InvariantCulture)
    } catch { return $false }
}

function Resolve-GitSourceSelection {
    <# .SYNOPSIS
        Select an immutable source using enrolled mirror proofs and bounded origin fallback.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$RepositoryUrl,
        [string]$Ref = 'HEAD',
        [System.Collections.IDictionary]$SourceContext,
        [DateTimeOffset]$DeadlineUtc = [DateTimeOffset]::UtcNow.AddSeconds(130),
        [ValidateSet('Framework', 'Gate', 'Project', 'Poll')][string]$Operation = 'Gate',
        [string]$InstalledRevision = '',
        [System.Collections.IDictionary]$InstalledProvenance,
        [scriptblock]$Clock = { [DateTimeOffset]::UtcNow }
    )
    $now = [DateTimeOffset](& $Clock)
    $repository = Get-GitMirrorRepository -Url $RepositoryUrl
    $mode = if ($SourceContext -and $SourceContext.mode) { [string]$SourceContext.mode } else { 'off' }
    $result = @{ success = $false; repository = $(if ($repository) { $repository } else { $RepositoryUrl }); ref = $Ref;
        selectedSha = ''; fetchRef = ''; fetchUrl = ''; source = ''; verification = ''; originCheckedAt = '';
        refreshAgeSeconds = 0; mirrorVersion = ''; keyId = ''; fallbackReason = ''; failureClass = ''; detail = '';
        resolvedDefaultBranch = ''; attempts = @(); proof = $null; acceptedAt = '' }
    if ($Ref -cne 'HEAD' -and $Ref -cnotmatch '^refs/(heads|tags)/[^\s~^:?*\[\\]+$') {
        $result.failureClass = 'bootstrap_sync'; $result.detail = 'Invalid requested Git ref.'; return $result
    }
    if ($mode -cnotin @('off', 'prefer', 'fallback')) {
        $result.failureClass = 'bootstrap_sync'; $result.detail = 'Invalid mirror mode.'; return $result
    }
    if ($Operation -eq 'Poll') { $DeadlineUtc = [DateTimeOffset]::new([Math]::Min($DeadlineUtc.UtcTicks, $now.AddSeconds(30).UtcTicks), [TimeSpan]::Zero) }
    $origin = $null; $receipt = $null; $receiptBytes = $null; $receiptAcceptedAt = $null; $nonce = ''; $keys = @{}; $base = ''
    $enabled = $mode -ne 'off' -and [bool]$repository
    if ($enabled) {
        try { $keys = Get-GitMirrorVerificationKey -PublicKeys $(if ($SourceContext.verificationPublicKeys) { @($SourceContext.verificationPublicKeys) } else { @() }) }
        catch { $result.failureClass = 'bootstrap_sync'; $result.detail = 'Invalid repositories.mirror.verificationPublicKeys value.'; return $result }
        if ($keys.Count -eq 0) { $result.fallbackReason = 'mirror-untrusted'; $enabled = $false }
        elseif (-not $SourceContext.url) { $result.fallbackReason = 'mirror-unavailable'; $enabled = $false }
        else {
            $uri = $null
            if (-not [Uri]::TryCreate([string]$SourceContext.url, [UriKind]::Absolute, [ref]$uri) -or
                $uri.Scheme -notin @('http', 'https') -or $uri.UserInfo -or $uri.Query -or $uri.Fragment -or $uri.AbsolutePath -ne '/') {
                $result.failureClass = 'bootstrap_sync'; $result.detail = 'Invalid mirror endpoint configuration.'; return $result
            }
            $base = $uri.AbsoluteUri.TrimEnd('/')
        }
    }
    if ($mode -eq 'fallback' -and $enabled) {
        $origin = Resolve-GitOriginSelection -RepositoryUrl $RepositoryUrl -Ref $Ref -DeadlineUtc $DeadlineUtc -Clock $Clock
        $result.attempts += @{ source = 'origin'; success = $origin.success; reason = $origin.reason }
        if ($origin.success -or $origin.failureClass -ne 'network_timeout') { $enabled = $false }
    }
    if ($enabled -and [DateTimeOffset](& $Clock) -lt $DeadlineUtc) {
        $mirrorStart = [DateTimeOffset](& $Clock)
        $budget = switch ($Operation) { 'Gate' { 45 }; 'Poll' { 23 }; default { 43 } }
        $mirrorDeadline = [DateTimeOffset]::new([Math]::Min($DeadlineUtc.UtcTicks, $mirrorStart.AddSeconds($budget).UtcTicks), [TimeSpan]::Zero)
        $cacheKey = "$base|$mode|$($SourceContext.mirrorOnlyMaxAgeSeconds)|$(@($keys.Keys | Sort-Object) -join ',')"
        $cached = $script:GitMirrorCapabilityCache[$cacheKey]
        $capability = $null
        if ($cached -and $cached.expires -gt $now) { $capability = $cached.value }
        else {
            $cap = Invoke-GitMirrorHttpRequest -Url "$base/git-mirror/status.json" -TimeoutSeconds ([Math]::Min(3.0, ($mirrorDeadline - [DateTimeOffset](& $Clock)).TotalSeconds))
            if ($cap.success) {
                try { $capability = ConvertFrom-GitMirrorJson -Bytes $cap.bytes } catch { $capability = $null }
            }
            $ttl = if ($capability -and $capability.apiVersion -eq 1 -and $capability.capabilities -ccontains 'resolve') { 30 } else { 5 }
            if ($script:GitMirrorCapabilityCache.Count -gt 64) { $script:GitMirrorCapabilityCache.Clear() }
            $script:GitMirrorCapabilityCache[$cacheKey] = @{ value = $capability; expires = $now.AddSeconds($ttl) }
        }
        if ($capability -and $capability.apiVersion -eq 1 -and $capability.capabilities -ccontains 'resolve') {
            $result.mirrorVersion = [string]$capability.version
            $nonce = Get-GitMirrorNonce
            $request = @{ repository = $repository; ref = $Ref; nonce = $nonce }
            do {
                $http = Invoke-GitMirrorHttpRequest -Url "$base/git-mirror/v1/resolve" -Body (ConvertTo-Json $request -Compress) -TimeoutSeconds ([Math]::Min(20.0, ($mirrorDeadline - [DateTimeOffset](& $Clock)).TotalSeconds))
                $result.fallbackReason = $http.reason
                $receipt = $null
                # Proxy errors and older services can return HTML here. Only a
                # successful protocol response can carry authoritative receipts.
                if (-not $http.success -or $http.bytes.Length -eq 0) { break }
                $receiptAcceptedAt = [DateTimeOffset](& $Clock)
                $verified = Test-GitMirrorReceipt -Bytes $http.bytes -Repository $repository -Ref $Ref -Nonce $nonce -VerificationKeys $keys -Now $receiptAcceptedAt
                if (-not $verified.success) {
                    $result.fallbackReason = $verified.reason
                    if ($verified.reason -in @('mirror-receipt-invalid', 'mirror-receipt-time-invalid')) { $result.failureClass = 'source_integrity' }
                    break
                }
                $receipt = $verified.payload; $receiptBytes = $http.bytes
                if ($receipt.status -ne 'pending') { break }
                $result.fallbackReason = 'mirror-populating'
                if ($Operation -eq 'Poll') { break }
                if ($Operation -eq 'Framework') {
                    $mirrorDeadline = [DateTimeOffset]::new([Math]::Min($DeadlineUtc.UtcTicks, $mirrorStart.AddSeconds(130).UtcTicks), [TimeSpan]::Zero)
                }
                $jobDeadline = [DateTimeOffset]::Parse($receipt.operationExpiresAt, [Globalization.CultureInfo]::InvariantCulture)
                if ($jobDeadline -lt $mirrorDeadline) { $mirrorDeadline = $jobDeadline }
                $request.operationId = $receipt.operationId
                $remaining = ($mirrorDeadline - [DateTimeOffset](& $Clock)).TotalMilliseconds
                if ($remaining -gt 0) { Start-Sleep -Milliseconds ([int][Math]::Min(250, $remaining)) }
            } while ([DateTimeOffset](& $Clock) -lt $mirrorDeadline)
            if ($receipt -and $receipt.status -eq 'pending' -and $Operation -ne 'Poll' -and [DateTimeOffset](& $Clock) -ge $mirrorDeadline) {
                $result.fallbackReason = 'mirror-budget-exhausted'
            }
        } else { $result.fallbackReason = if ($capability) { 'mirror-unsupported' } else { 'mirror-unavailable' } }
        if ($receipt -and $receipt.status -eq 'ready') {
            $result.success = $true; $result.source = 'mirror'; $result.verification = 'mirror-confirmed'; $result.fallbackReason = ''
        } elseif ($receipt -and $receipt.upstreamOutcome -in @('auth-denied', 'ref-missing')) {
            $result.failureClass = 'project_access_denied'
            $result.fallbackReason = if ($receipt.upstreamOutcome -eq 'ref-missing') { 'ref-missing-confirmed' } else { 'mirror-auth-denied' }
        } elseif ($receipt -and $receipt.status -eq 'stale') {
            $result.fallbackReason = 'mirror-upstream-unreachable'
        } elseif ($receipt -and $receipt.status -eq 'error') {
            $result.fallbackReason = if ($receipt.reason -cin @('repository-not-registered', 'mirror-populating', 'mirror-budget-exhausted',
                    'mirror-capacity-exhausted', 'mirror-unavailable', 'mirror-unsupported', 'mirror-stale-expired')) { $receipt.reason } else { 'mirror-unavailable' }
        }
        $result.attempts += @{ source = 'mirror'; success = [bool]($receipt -and $receipt.status -eq 'ready'); reason = $result.fallbackReason; failureClass = $result.failureClass }
    }
    $staleRefusal = ''
    if (-not $result.success -and -not $result.failureClass -and $receipt -and $receipt.status -eq 'stale') {
        # A stale receipt still names the pin the mirror last confirmed. Using it
        # without a host GitHub check keeps a GitHub outage away from every host
        # the mirror serves. Only fallback mode asked GitHub first, so only there
        # is the host's own route known to have failed.
        $maximumAge = if ($SourceContext.Contains('mirrorOnlyMaxAgeSeconds')) { [double]$SourceContext.mirrorOnlyMaxAgeSeconds } else { 604800 }
        $age = ($now - [DateTimeOffset]::Parse($receipt.originCheckedAt, [Globalization.CultureInfo]::InvariantCulture)).TotalSeconds
        if ($maximumAge -gt 0 -and $maximumAge -le 1209600 -and $age -ge -60 -and $age -le $maximumAge) {
            $candidate = @{ verification = 'mirror-stale'; selectedSha = $receipt.selectedSha; repository = $repository; ref = $Ref; originCheckedAt = $receipt.originCheckedAt }
            if (-not (Test-GitStaleReplacement -Selection $candidate -InstalledRevision $InstalledRevision -InstalledProvenance $InstalledProvenance)) { $staleRefusal = 'mirror-stale-rollback-blocked' }
            else {
                $result.success = $true; $result.source = 'mirror'; $result.verification = 'mirror-stale'; $result.fallbackReason = 'mirror-upstream-unreachable'
                $result.failureClass = if ($origin) { 'host_network_degraded' } else { '' }
            }
        } else { $staleRefusal = 'mirror-stale-expired' }
    }
    if (-not $result.success -and -not $origin) {
        $origin = Resolve-GitOriginSelection -RepositoryUrl $RepositoryUrl -Ref $Ref -DeadlineUtc $DeadlineUtc -Clock $Clock
        $result.attempts += @{ source = 'origin'; success = $origin.success; reason = $origin.reason }
    }
    if (-not $result.success -and $origin.success) {
        $result.success = $true; $result.source = 'origin'
        $result.verification = if ($mode -eq 'off' -or -not $repository) { 'not-applicable' } else { 'origin-direct' }
        $result.selectedSha = $origin.selectedSha; $result.fetchRef = $origin.selectedSha; $result.fetchUrl = $RepositoryUrl
        $result.resolvedDefaultBranch = $origin.resolvedDefaultBranch; $result.originCheckedAt = ([DateTimeOffset](& $Clock)).ToUniversalTime().ToString('o')
        $result.acceptedAt = $result.originCheckedAt
        if ($receipt -and $receipt.objectReady -and $receipt.selectedSha -ceq $origin.selectedSha) { $result.source = 'mirror' }
        if ($result.failureClass -ne 'source_integrity') { $result.failureClass = '' }
    } elseif (-not $result.success -and $staleRefusal -and $origin.failureClass -eq 'network_timeout') {
        $result.fallbackReason = $staleRefusal
    }
    if ($result.success -and $result.source -eq 'mirror') {
        $result.selectedSha = $receipt.selectedSha; $result.fetchRef = $receipt.fetchRef; $result.fetchUrl = "$base/git/$repository.git"
        $result.resolvedDefaultBranch = $receipt.resolvedDefaultBranch; $result.keyId = $receipt.keyId
        if ($result.verification -ne 'origin-direct') { $result.originCheckedAt = $receipt.originCheckedAt }
        $result.refreshAgeSeconds = [Math]::Max(0, [Math]::Floor((([DateTimeOffset](& $Clock)) - [DateTimeOffset]::Parse($result.originCheckedAt, [Globalization.CultureInfo]::InvariantCulture)).TotalSeconds))
        $result.proof = @{ nonce = $nonce; receipt = [Convert]::ToBase64String($receiptBytes) }
        $result.acceptedAt = $receiptAcceptedAt.ToUniversalTime().ToString('o')
    } elseif (-not $result.success) {
        if (-not $result.failureClass) { $result.failureClass = $origin.failureClass }
        if ($origin.failureClass -eq 'project_access_denied') { $result.fallbackReason = $origin.reason }
        elseif (-not $result.fallbackReason -and $origin.failureClass -eq 'network_timeout') { $result.fallbackReason = 'mirror-stale-expired' }
        $result.detail = "Git source selection failed: $($result.fallbackReason)."
    }
    return $result
}

function Test-GitSourceSelection {
    <# .SYNOPSIS
        Revalidate a handed-off selection against current trust and its exact source.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Selection,
        [Parameter(Mandatory)][string]$RepositoryUrl,
        [Parameter(Mandatory)][string]$Ref,
        [System.Collections.IDictionary]$SourceContext,
        [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow,
        [DateTimeOffset]$AcceptedAt = [DateTimeOffset]::MinValue
    )
    $result = @{ success = $false; reason = 'mirror-receipt-invalid'; failureClass = 'source_integrity' }
    $allowedReasons = @('', 'mirror-upstream-unreachable', 'mirror-unavailable', 'mirror-unsupported',
        'mirror-untrusted', 'mirror-key-not-enrolled', 'repository-not-registered', 'mirror-populating',
        'mirror-budget-exhausted', 'mirror-capacity-exhausted', 'mirror-auth-denied', 'ref-missing-confirmed',
        'mirror-stale-expired', 'mirror-stale-rollback-blocked', 'mirror-receipt-invalid',
        'mirror-receipt-time-invalid', 'mirror-content-mismatch')
    if ($Selection.Contains('fallbackReason') -and $Selection.fallbackReason -cnotin $allowedReasons) { return $result }
    $repository = Get-GitMirrorRepository -Url $RepositoryUrl
    $identity = if ($repository) { $repository } else { $RepositoryUrl }
    if (-not $Selection.success -or $Selection.repository -cne $identity -or $Selection.ref -cne $Ref -or
        $Selection.selectedSha -cnotmatch '^[0-9a-f]{40}$' -or $Selection.source -cnotin @('mirror', 'origin') -or
        $Selection.verification -cnotin @('mirror-confirmed', 'mirror-stale', 'origin-direct', 'not-applicable')) { return $result }
    if ($Selection.source -eq 'origin' -and ($Selection.fetchUrl -cne $RepositoryUrl -or $Selection.fetchRef -cne $Selection.selectedSha)) { return $result }
    if ($Selection.source -eq 'mirror' -or $Selection.verification -in @('mirror-confirmed', 'mirror-stale')) {
        if (-not $repository -or -not $SourceContext -or $SourceContext.mode -eq 'off' -or -not $Selection.proof) { return $result }
        try {
            $keys = Get-GitMirrorVerificationKey -PublicKeys @($SourceContext.verificationPublicKeys)
            # Only the validated generation handoff may supply first acceptance.
            # Direct callers must authenticate a receipt that is still current.
            if ($AcceptedAt -gt $Now) { return $result }
            $verificationTime = if ($AcceptedAt -eq [DateTimeOffset]::MinValue) { $Now } else { $AcceptedAt }
            $receipt = Test-GitMirrorReceipt -Bytes ([Convert]::FromBase64String($Selection.proof.receipt)) -Repository $repository -Ref $Ref -Nonce $Selection.proof.nonce -VerificationKeys $keys -Now $verificationTime
        } catch { return $result }
        if (-not $receipt.success) { $result.reason = $receipt.reason; return $result }
        $payload = $receipt.payload
        if ($payload.selectedSha -cne $Selection.selectedSha -or $payload.keyId -cne $Selection.keyId -or
            $payload.originCheckedAt -cne $Selection.originCheckedAt -and $Selection.verification -ne 'origin-direct' -or
            $payload.resolvedDefaultBranch -cne $Selection.resolvedDefaultBranch) { return $result }
        if ($Selection.source -eq 'mirror' -and ($Selection.fetchRef -cne $payload.fetchRef -or
                $Selection.fetchUrl -cne "$(([string]$SourceContext.url).TrimEnd('/'))/git/$repository.git")) { return $result }
        if ($Selection.verification -eq 'mirror-confirmed' -and $payload.status -ne 'ready') { return $result }
        if ($Selection.verification -eq 'mirror-stale') {
            $age = ($Now - [DateTimeOffset]::Parse($payload.originCheckedAt, [Globalization.CultureInfo]::InvariantCulture)).TotalSeconds
            $maximum = if ($SourceContext.Contains('mirrorOnlyMaxAgeSeconds')) { [double]$SourceContext.mirrorOnlyMaxAgeSeconds } else { 604800 }
            if ($payload.status -ne 'stale' -or $maximum -le 0 -or $maximum -gt 1209600 -or $age -gt $maximum -or $age -lt -60) {
                $result.reason = 'mirror-stale-expired'; $result.failureClass = 'network_timeout'; return $result
            }
        }
    }
    $result.success = $true; $result.reason = ''; $result.failureClass = ''
    return $result
}

function Invoke-GitMirrorNetworkCommand {
    <# .SYNOPSIS
        Fetch signed mirror pins without forwarding host credentials or using a proxy.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseLiteralInitializerForHashtable', '',
        Justification = 'Unix proxy environment names are case-sensitive; both uppercase and lowercase inherited values must be cleared.')]
    [OutputType([hashtable])]
    param([string[]]$GitArgs, [string]$Url, [int]$TimeoutSeconds)
    $arguments = @('-c', 'credential.helper=', '-c', "credential.$Url.helper=", '-c', 'http.extraHeader=',
        '-c', "http.$Url.extraHeader=", '-c', 'http.proxy=', '-c', "http.$Url.proxy=",
        '-c', 'core.askPass=', '-c', 'http.followRedirects=false', '-c', "http.$Url.followRedirects=false") + $GitArgs
    $environment = [hashtable]::new([StringComparer]::Ordinal)
    $removeVariables = @([Environment]::GetEnvironmentVariables().Keys | Where-Object {
        $_ -like 'GIT_*' -or $_ -like '*_PROXY' -or $_ -in @('GH_TOKEN', 'GITHUB_TOKEN', 'SSH_ASKPASS')
    })
    foreach ($entry in (@{ LC_ALL = 'C'; LANG = 'C'; LANGUAGE = 'C'; GIT_TERMINAL_PROMPT = '0';
                GIT_ASKPASS = ''; SSH_ASKPASS = ''; GCM_INTERACTIVE = 'never' }).GetEnumerator()) { $environment[$entry.Key] = $entry.Value }
    foreach ($name in @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy')) { $environment[$name] = '' }
    $environment.NO_PROXY = '*'; $environment.no_proxy = '*'
    # Git/curl may read netrc and URL rewrites without a credential helper.
    # A private empty home keeps LAN object transport independent of both.
    $privateHome = Join-Path ([IO.Path]::GetTempPath()) ('yuruna-mirror-git-' + [Guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($privateHome) | Out-Null
    foreach ($name in @('HOME', 'USERPROFILE', 'XDG_CONFIG_HOME')) { $environment[$name] = $privateHome }
    $environment.GIT_CONFIG_COUNT = '0'; $environment.GIT_CONFIG_NOSYSTEM = '1'
    $environment.GIT_CONFIG_GLOBAL = '/dev/null'; $environment.GIT_CONFIG_SYSTEM = '/dev/null'
    try {
        $native = Invoke-BoundedNativeCommand -FilePath git -ArgumentList $arguments -TimeoutSeconds $TimeoutSeconds -Environment $environment `
            -RemoveEnvironmentVariable $removeVariables -MaxCapturedChars 262144
    } finally { Remove-Item -LiteralPath $privateHome -Recurse -Force -ErrorAction SilentlyContinue }
    $code = if (-not $native.Started -or (Test-BoundedNativeResultComplete -Result $native)) { [int]$native.ExitCode } else { 124 }
    return @{ ExitCode = $code; Output = "$($native.StdOut)`n$($native.StdErr)".Trim() }
}

function Invoke-GitSelectedFetch {
    <# .SYNOPSIS
        Fetch a frozen selection, checking its commit before exposing any tracking ref.
    .DESCRIPTION
        Origin fallback changes object transport only. It cannot resolve a newer
        branch tip or convert an earlier signed observation into a new one.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$RepositoryUrl,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Selection,
        [System.Collections.IDictionary]$SourceContext,
        [Parameter(Mandatory)][string]$DestinationRef,
        [DateTimeOffset]$DeadlineUtc = [DateTimeOffset]::UtcNow.AddSeconds(660),
        [DateTimeOffset]$SelectionAcceptedAt = [DateTimeOffset]::MinValue,
        [int]$TimeoutSeconds = 60,
        [switch]$Shallow
    )
    $selected = @{}; foreach ($entry in $Selection.GetEnumerator()) { $selected[$entry.Key] = $entry.Value }
    $result = @{ success = $false; errorMessage = ''; sourceSelection = $selected; revision = ''; failureClass = '' }
    $valid = Test-GitSourceSelection -Selection $selected -RepositoryUrl $RepositoryUrl -Ref $selected.ref -SourceContext $SourceContext -AcceptedAt $SelectionAcceptedAt
    if (-not $valid.success) {
        $result.errorMessage = "Git selection rejected: $($valid.reason)."; $result.failureClass = $valid.failureClass
        return $result
    }
    $transports = @($selected.source)
    if ($selected.source -eq 'mirror') { $transports += 'origin' }
    foreach ($transport in $transports) {
        $seconds = [int][Math]::Min($TimeoutSeconds, [Math]::Floor(($DeadlineUtc - [DateTimeOffset]::UtcNow).TotalSeconds))
        if ($seconds -lt 1) { $result.errorMessage = 'Git fetch exceeded the enclosing deadline.'; $result.failureClass = 'network_timeout'; break }
        $url = if ($transport -eq 'mirror') { $selected.fetchUrl } else { $RepositoryUrl }
        $ref = if ($transport -eq 'mirror') { $selected.fetchRef } else { $selected.selectedSha }
        $arguments = @('-C', $RepoRoot, 'fetch', '--no-tags', '--no-recurse-submodules', '--refmap=')
        if ($Shallow) { $arguments += @('--depth', '1') }
        $arguments += @('--', $url, "+${ref}:${DestinationRef}")
        $fetch = if ($transport -eq 'mirror') {
            Invoke-GitMirrorNetworkCommand -GitArgs $arguments -Url $url -TimeoutSeconds $seconds
        } else { Invoke-GitNetworkCommand -GitArgs $arguments -TimeoutSeconds $seconds -DeadlineUtc $DeadlineUtc }
        if ($fetch.ExitCode -ne 0) {
            $selected.attempts += @{ source = $transport; success = $false; reason = 'object-fetch-failed' }
            $result.errorMessage = "Selected Git object fetch failed (exit $($fetch.ExitCode))."
            $result.failureClass = if (Test-GitRemoteAuthFailure -Output $fetch.Output) { 'project_access_denied' } else { 'network_timeout' }
            continue
        }
        $commit = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('rev-parse', '--verify', "${DestinationRef}^{commit}")
        if ($commit.ExitCode -ne 0 -or $commit.Output.Trim() -cne $selected.selectedSha) {
            $selected.attempts += @{ source = $transport; success = $false; reason = 'mirror-content-mismatch' }
            $selected.fallbackReason = 'mirror-content-mismatch'; $selected.failureClass = 'source_integrity'
            $result.errorMessage = 'Fetched Git content does not match the selected commit.'; $result.failureClass = 'source_integrity'
            continue
        }
        $selected.source = $transport; $selected.fetchUrl = $url; $selected.fetchRef = $ref
        $selected.attempts += @{ source = $transport; success = $true; reason = 'object-fetched' }
        $result.success = $true; $result.revision = $selected.selectedSha; $result.errorMessage = ''
        $result.failureClass = $selected.failureClass
        return $result
    }
    return $result
}

function Invoke-GitUpdateCommand {
    <#
    .SYNOPSIS
        Run a local update probe or mutation without truncating path lists or
        allowing an external Git helper to block the cycle indefinitely.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string[]]$ArgumentList,
        [DateTimeOffset]$DeadlineUtc = [DateTimeOffset]::MaxValue
    )
    $seconds = [int][Math]::Min(60.0, [Math]::Floor(($DeadlineUtc - [DateTimeOffset]::UtcNow).TotalSeconds))
    if ($seconds -lt 1) { return @{ ExitCode = 124; Output = ''; Error = 'Git exceeded the enclosing deadline.' } }
    $r = Invoke-BoundedNativeCommand -FilePath 'git' -ArgumentList (@('-C', $RepoRoot) + $ArgumentList) -TimeoutSeconds $seconds -Environment @{ LC_ALL = 'C'; LANG = 'C'; LANGUAGE = 'C'; GIT_TERMINAL_PROMPT = '0' } -MaxCapturedChars 8388608
    $exitCode = if (-not $r.Started -or (Test-BoundedNativeResultComplete -Result $r)) { [int]$r.ExitCode } else { 124 }
    $detail = [string]$r.StdErr
    if (-not $detail -and $exitCode -eq -1) { $detail = "Git could not be started. $($r.StartError)".Trim() }
    if (-not $detail -and $exitCode -eq 124) { $detail = 'Git timed out or returned incomplete output.' }
    return @{ ExitCode = $exitCode; Output = [string]$r.StdOut; Error = $detail }
}

function Get-GitRepositoryUpdateTarget {
    <#
    .SYNOPSIS
        Fetch the configured upstream and resolve one immutable update target.
    .DESCRIPTION
        Detached checkouts are release pins. An attached branch without an
        upstream is an operator configuration error; guessing origin/main could
        replace a deliberately selected source. Only a remote-tracking ref may
        be force-updated, so rewritten public history never rewrites a local
        branch during the fetch. No working-tree files are changed here.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [System.Collections.IDictionary]$SourceContext,
        [System.Collections.IDictionary]$SourceSelection,
        [System.Collections.IDictionary]$InstalledProvenance,
        [DateTimeOffset]$DeadlineUtc = [DateTimeOffset]::UtcNow.AddSeconds(280),
        [DateTimeOffset]$SelectionAcceptedAt = [DateTimeOffset]::MinValue,
        [switch]$NoFetch,
        [ValidateSet('Framework', 'Gate', 'Poll')][string]$Operation = 'Framework'
    )
    $result = @{ Success = $false; Skipped = $false; PreviousRevision = ''; Revision = ''; ErrorMessage = ''; RemoteUrl = ''; SourceSelection = $null; FailureClass = '' }
    $head = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('rev-parse', '--verify', 'HEAD^{commit}') -DeadlineUtc $DeadlineUtc
    if ($head.ExitCode -ne 0) { $result.ErrorMessage = "Cannot resolve the framework commit: $($head.Error)"; return $result }
    $result.PreviousRevision = $head.Output.Trim()
    $branch = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('symbolic-ref', '--quiet', 'HEAD') -DeadlineUtc $DeadlineUtc
    if ($branch.ExitCode -eq 1) {
        $result.Success = $true; $result.Skipped = $true; $result.Revision = $result.PreviousRevision
        return $result
    }
    if ($branch.ExitCode -ne 0) { $result.ErrorMessage = "Cannot resolve the framework branch: $($branch.Error)"; return $result }
    $tracking = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('for-each-ref', '--format=%(upstream:remotename)%09%(upstream:remoteref)%09%(upstream)', $branch.Output.Trim()) -DeadlineUtc $DeadlineUtc
    $parts = $tracking.Output.TrimEnd("`r", "`n").Split("`t")
    if ($tracking.ExitCode -ne 0 -or $parts.Count -ne 3 -or -not $parts[0] -or $parts[0] -eq '.' -or
        -not $parts[1].StartsWith('refs/heads/', [StringComparison]::Ordinal) -or
        -not $parts[2].StartsWith('refs/remotes/', [StringComparison]::Ordinal)) {
        $result.ErrorMessage = 'The framework branch has no supported remote upstream. Configure its intended upstream or pin a detached release before retrying.'
        return $result
    }
    $remote = $parts[0]; $remoteRef = $parts[1]; $trackingRef = $parts[2]
    $url = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('remote', 'get-url', $remote) -DeadlineUtc $DeadlineUtc
    if ($url.ExitCode -ne 0) { $result.ErrorMessage = "Cannot read the configured framework remote: $($url.Error)"; return $result }
    $result.RemoteUrl = $url.Output.Trim()
    $credentialed = Test-GitCredentialedUrl -Url $result.RemoteUrl
    if ($NoFetch -and $credentialed) {
        $result.Success = $true; $result.Skipped = $true; $result.Revision = $result.PreviousRevision
        return $result
    }
    if (($SourceContext -or $SourceSelection -or $NoFetch) -and -not $credentialed) {
        if (-not $PSBoundParameters.ContainsKey('Operation') -and $NoFetch) { $Operation = 'Gate' }
        $selection = if ($SourceSelection) { $SourceSelection } else {
            Resolve-GitSourceSelection -RepositoryUrl $result.RemoteUrl -Ref $remoteRef -SourceContext $SourceContext -Operation $Operation -DeadlineUtc $DeadlineUtc -InstalledRevision $result.PreviousRevision -InstalledProvenance $InstalledProvenance
        }
        $result.SourceSelection = $selection; $result.FailureClass = $selection.failureClass
        if (-not $selection.success) { $result.ErrorMessage = $selection.detail; return $result }
        $valid = Test-GitSourceSelection -Selection $selection -RepositoryUrl $result.RemoteUrl -Ref $remoteRef -SourceContext $SourceContext -AcceptedAt $SelectionAcceptedAt
        if (-not $valid.success) { $result.ErrorMessage = "Framework selection rejected: $($valid.reason)."; $result.FailureClass = $valid.failureClass; return $result }
        if (-not (Test-GitStaleReplacement -Selection $selection -InstalledRevision $result.PreviousRevision -InstalledProvenance $InstalledProvenance)) {
            $result.ErrorMessage = 'Framework selection rejected: mirror-stale-rollback-blocked.'; $result.FailureClass = 'network_timeout'; return $result
        }
        if ($NoFetch) { $result.Success = $true; $result.Revision = $selection.selectedSha; return $result }
        $candidate = 'refs/yuruna/source-candidates/' + [Guid]::NewGuid().ToString('N')
        try {
            $fetch = Invoke-GitSelectedFetch -RepoRoot $RepoRoot -RepositoryUrl $result.RemoteUrl -Selection $selection -SourceContext $SourceContext -DestinationRef $candidate -DeadlineUtc $DeadlineUtc -SelectionAcceptedAt $SelectionAcceptedAt
            $result.SourceSelection = $fetch.sourceSelection; $result.FailureClass = $fetch.failureClass
            if (-not $fetch.success) { $result.ErrorMessage = $fetch.errorMessage; return $result }
            $track = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('update-ref', $trackingRef, $fetch.revision)
            if ($track.ExitCode -ne 0) { $result.ErrorMessage = "Cannot retain the selected framework commit: $($track.Error)"; return $result }
            $result.Revision = $fetch.revision; $result.Success = $true
            return $result
        } finally {
            $null = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('update-ref', '-d', $candidate)
        }
    }
    $fetch = Invoke-GitNetworkCommand -GitArgs @('-C', $RepoRoot, 'fetch', '--no-tags', '--no-recurse-submodules', '--refmap=', '--', $remote, "+${remoteRef}:${trackingRef}") -TimeoutSeconds 60
    if ($fetch.ExitCode -ne 0) {
        $result.ErrorMessage = "Framework fetch failed (exit $($fetch.ExitCode)): $($fetch.Output)"
        if (Test-GitRemoteAuthFailure -Output $fetch.Output) {
            # The caller redacts this result before publishing it. Printing a
            # banner here would expose credentialed URLs before that boundary.
            $remedies = @(Get-GitAuthRefreshRemedy) -join '; '
            $result.ErrorMessage = "Framework authentication failed (exit $($fetch.ExitCode)). Refresh credentials: $remedies. Git: $($fetch.Output)"
        }
        return $result
    }
    $target = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('rev-parse', '--verify', "${trackingRef}^{commit}")
    if ($target.ExitCode -ne 0) { $result.ErrorMessage = "Cannot resolve the fetched framework commit: $($target.Error)"; return $result }
    $result.Revision = $target.Output.Trim()
    $result.Success = $true
    return $result
}

function Resolve-GitRingRevision {
    <#
    .SYNOPSIS
        Choose what a canary-ring follower installs: the qualifying revision when it
        is in the fetched tip's history and newer than what is installed, otherwise
        the installed revision.
    .DESCRIPTION
        The tip was selected and fetched through the host's own trusted source, so a
        revision in its history is authenticated by the commit chain; the pool only
        chooses among those ancestors and can never introduce other code. A follower
        never moves back: a qualifying revision that the installed one already
        contains leaves the checkout as it is. A revision the fetched history does
        not contain (another upstream, rewritten history) cannot be installed from
        this source and also leaves it as it is.
    .OUTPUTS
        [hashtable] Revision, and Outcome: 'installed' (Revision is the qualifying
        revision), 'current' (already installed), 'held-newer' or 'held-not-in-history'.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$TipRevision,
        [Parameter(Mandatory)][string]$CurrentRevision,
        [Parameter(Mandatory)][string]$RingRevision
    )
    if ($RingRevision -cnotmatch '^[0-9a-f]{40}$') { return @{ Revision = $CurrentRevision; Outcome = 'held-not-in-history' } }
    if ($RingRevision -ceq $CurrentRevision) { return @{ Revision = $CurrentRevision; Outcome = 'current' } }
    $inTip = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('merge-base', '--is-ancestor', $RingRevision, $TipRevision)
    if ($inTip.ExitCode -ne 0) { return @{ Revision = $CurrentRevision; Outcome = 'held-not-in-history' } }
    $older = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('merge-base', '--is-ancestor', $RingRevision, $CurrentRevision)
    if ($older.ExitCode -eq 0) { return @{ Revision = $CurrentRevision; Outcome = 'held-newer' } }
    return @{ Revision = $RingRevision; Outcome = 'installed' }
}

function Invoke-GitRepositoryUpdate {
    <#
    .SYNOPSIS
        Install the configured upstream snapshot without requiring shared history.
    .DESCRIPTION
        Only clean tracked sources are replaced. Ignored and untracked operator
        files are preserved, including paths Git's reset could otherwise replace.
        The previous commit remains reachable under a durable backup ref before
        reset --keep starts. Git's index locking and keep semantics guard the
        application; an interrupted application is refused as dirty on the next
        attempt, leaving the backup available for an operator to recover.
        Callers serialize this operation through the runner's cycle gate.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [System.Collections.IDictionary]$SourceContext,
        [System.Collections.IDictionary]$SourceSelection,
        [System.Collections.IDictionary]$InstalledProvenance,
        [DateTimeOffset]$DeadlineUtc = [DateTimeOffset]::UtcNow.AddSeconds(280),
        [DateTimeOffset]$SelectionAcceptedAt = [DateTimeOffset]::MinValue,
        # A canary-ring follower installs this revision instead of the tip, within
        # the rules of Resolve-GitRingRevision; empty installs the tip.
        [string]$RingRevision = ''
    )
    $result = @{ Success = $false; Skipped = $false; Changed = $false; PreviousRevision = ''; Revision = ''; BackupRef = ''; ErrorMessage = ''; SourceSelection = $null; FailureClass = ''; RingOutcome = '' }
    if (-not $PSCmdlet.ShouldProcess($RepoRoot, 'Update clean framework sources to the configured upstream snapshot')) {
        $result.Success = $true; $result.Skipped = $true
        return $result
    }
    try {
        # A detached release is outside automatic updates, including its local
        # edits. Inspecting its cleanliness must not turn an intentional pin
        # into a failed preflight or require remote access.
        $branch = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('symbolic-ref', '--quiet', 'HEAD')
        if ($branch.ExitCode -eq 1) {
            $pin = Get-GitRepositoryUpdateTarget -RepoRoot $RepoRoot
            $result.Success = $pin.Success; $result.Skipped = $pin.Skipped
            $result.PreviousRevision = $pin.PreviousRevision; $result.Revision = $pin.Revision
            $result.ErrorMessage = $pin.ErrorMessage
            return $result
        }
        if ($branch.ExitCode -ne 0) { throw "Cannot inspect the framework branch: $($branch.Error)" }
        $gitDir = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('rev-parse', '--absolute-git-dir')
        if ($gitDir.ExitCode -ne 0) { throw "Cannot inspect the framework checkout: $($gitDir.Error)" }
        foreach ($marker in @('MERGE_HEAD', 'rebase-merge', 'rebase-apply', 'CHERRY_PICK_HEAD', 'REVERT_HEAD', 'sequencer', 'BISECT_LOG')) {
            if (Test-Path -LiteralPath (Join-Path $gitDir.Output.Trim() $marker)) { throw "An unfinished Git operation ($marker) needs an operator decision before framework updates can resume." }
        }
        $dirty = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('status', '--porcelain=v1', '--untracked-files=no')
        if ($dirty.ExitCode -ne 0) { throw "Cannot inspect tracked framework files: $($dirty.Error)" }
        if ($dirty.Output) { throw "Tracked framework files have local changes. Preserve or finish those edits before retrying; no files were replaced. $($dirty.Output.Trim())" }
        $tracked = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('ls-files', '-v', '-z')
        if ($tracked.ExitCode -ne 0) { throw "Cannot inspect the framework index: $($tracked.Error)" }
        $trackedPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($entry in $tracked.Output.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)) {
            if ($entry -cmatch '^[a-zS] ') { throw 'Sparse or assume-unchanged framework files require an operator decision; their local contents cannot be proven clean.' }
            $null = $trackedPaths.Add($entry.Substring(2))
        }
        $selectionArguments = @{}
        foreach ($name in @('SourceContext', 'SourceSelection', 'InstalledProvenance', 'DeadlineUtc', 'SelectionAcceptedAt')) {
            if ($PSBoundParameters.ContainsKey($name)) { $selectionArguments[$name] = $PSBoundParameters[$name] }
        }
        $target = Get-GitRepositoryUpdateTarget -RepoRoot $RepoRoot @selectionArguments
        if ($target.ContainsKey('SourceSelection')) { $result.SourceSelection = $target.SourceSelection; $result.FailureClass = $target.FailureClass }
        $result.PreviousRevision = $target.PreviousRevision; $result.Revision = $target.Revision
        if (-not $target.Success) { throw $target.ErrorMessage }
        if ($RingRevision -and -not $target.Skipped) {
            $ring = Resolve-GitRingRevision -RepoRoot $RepoRoot -TipRevision $target.Revision -CurrentRevision $target.PreviousRevision -RingRevision $RingRevision
            $result.RingOutcome = $ring.Outcome
            if ($ring.Revision -cne $target.Revision) {
                # The selection attests the tip, not the revision installed here, so
                # it is not retained as this checkout's provenance.
                $target.Revision = $ring.Revision; $result.Revision = $ring.Revision; $result.SourceSelection = $null
            }
        }
        if ($target.Skipped -or $target.Revision -eq $target.PreviousRevision) {
            $result.Success = $true; $result.Skipped = $target.Skipped
            return $result
        }
        $files = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('ls-tree', '-r', '--name-only', '-z', $target.Revision)
        $others = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('ls-files', '--others', '--directory', '-z')
        if ($files.ExitCode -ne 0 -or $others.ExitCode -ne 0) { throw "Cannot prove that operator files are safe: $($files.Error) $($others.Error)" }
        # No exclude rules: ignored runtime/configuration paths need exactly the
        # same protection as ordinary untracked files. Collapsed directories keep
        # this bounded even when a project checkout or log archive is large.
        $comparison = if ($IsWindows -or $IsMacOS) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
        $protected = @($others.Output.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries))
        foreach ($relative in $files.Output.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)) {
            foreach ($entry in $protected) {
                $directory = $entry.EndsWith('/', [StringComparison]::Ordinal)
                $local = $entry.TrimEnd('/')
                if ($relative.Equals($local, $comparison) -or $local.StartsWith($relative + '/', $comparison) -or
                    (-not $directory -and $relative.StartsWith($local + '/', $comparison))) {
                    throw "Framework update would replace operator path '$local' with tracked path '$relative'. Move or reconcile that path explicitly before retrying; no files were replaced."
                }
            }
            # A collapsed untracked directory may safely hold siblings of a new
            # source file. Inspect the destination and its ancestors instead of
            # rejecting that whole directory or traversing a large log archive.
            # Linked ancestors must never redirect writes outside the checkout.
            $prefix = ''
            foreach ($part in $relative.Split('/')) {
                $prefix = if ($prefix) { "$prefix/$part" } else { $part }
                $item = Get-Item -LiteralPath (Join-Path $RepoRoot $prefix) -Force -ErrorAction SilentlyContinue
                if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
                    ($prefix -ne $relative -or -not $trackedPaths.Contains($prefix))) {
                    throw "Framework update is blocked by linked operator path '$prefix'. Resolve that path before retrying; no files were replaced."
                }
                if ($item -and -not $trackedPaths.Contains($prefix)) {
                    $trackedDirectory = $false
                    if ($item.PSIsContainer -and $prefix -eq $relative) {
                        foreach ($trackedPath in $trackedPaths) {
                            if ($trackedPath.StartsWith($prefix + '/', $comparison)) { $trackedDirectory = $true; break }
                        }
                    }
                    if (-not $item.PSIsContainer -or ($prefix -eq $relative -and -not $trackedDirectory)) {
                        throw "Framework update would replace operator path '$prefix'. Move or reconcile that path explicitly before retrying; no files were replaced."
                    }
                }
            }
        }
        $headNow = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('rev-parse', '--verify', 'HEAD^{commit}')
        if ($headNow.ExitCode -ne 0 -or $headNow.Output.Trim() -ne $target.PreviousRevision) { throw 'The framework commit changed during update preparation. Retry after the other Git operation finishes.' }
        $result.BackupRef = "refs/yuruna/update-backups/$($target.PreviousRevision)"
        $backup = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('update-ref', $result.BackupRef, $target.PreviousRevision)
        if ($backup.ExitCode -ne 0) { throw "Cannot preserve the previous framework commit: $($backup.Error)" }
        $apply = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('reset', '--keep', $target.Revision)
        if ($apply.ExitCode -ne 0) { throw "Framework update could not be applied (exit $($apply.ExitCode)): $($apply.Error) $($apply.Output). Previous revision is preserved at $($result.BackupRef); inspect the checkout before retrying." }
        $after = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('rev-parse', '--verify', 'HEAD^{commit}')
        $clean = Invoke-GitUpdateCommand -RepoRoot $RepoRoot -ArgumentList @('status', '--porcelain=v1', '--untracked-files=no')
        if ($after.ExitCode -ne 0 -or $after.Output.Trim() -ne $target.Revision -or $clean.ExitCode -ne 0 -or $clean.Output) {
            throw "Framework update did not leave a verified clean target. Inspect the checkout; the previous revision remains at $($result.BackupRef)."
        }
        $result.Success = $true; $result.Changed = $true
    } catch {
        $result.ErrorMessage = $_.Exception.Message
    }
    return $result
}

$script:LastGitUpdateFailure = ''

function Get-LastGitUpdateFailure {
    <# .SYNOPSIS
        Return the latest inner framework update failure, or an empty string.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    return $script:LastGitUpdateFailure
}

function Invoke-GitPull {
    <#
    .SYNOPSIS
        Compatibility wrapper for the runner's configured-upstream update.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [System.Collections.IDictionary]$SourceContext,
        [System.Collections.IDictionary]$SourceSelection,
        [System.Collections.IDictionary]$InstalledProvenance,
        [DateTimeOffset]$DeadlineUtc = [DateTimeOffset]::UtcNow.AddSeconds(280),
        [DateTimeOffset]$SelectionAcceptedAt = [DateTimeOffset]::MinValue
    )
    $result = Invoke-GitRepositoryUpdate @PSBoundParameters -Confirm:$false
    $script:LastGitUpdateFailure = [string]$result.ErrorMessage
    # The caller publishes this detail through its redacted failure banner and
    # recovery record. Keeping it off this pipeline also preserves one boolean.
    return [bool]$result.Success
}

function Get-GitUnmergedPath {
    <#
    .SYNOPSIS
    Paths left in a conflicted (unmerged) state in the worktree at $RepoRoot.
    .DESCRIPTION
    A pull can report success on a conflict it created itself. Every yuruna
    clone runs with rebase.autoStash on (.gitconfig.yuruna), so a pull against
    a dirty worktree stashes, fast-forwards, then fails to re-apply the stash:
    git prints "Applying autostash resulted in conflicts", writes '<<<<<<<'
    markers into the working copy, and still exits 0. An exit-code-only check
    reads that as a clean sync, and the cycle goes on to execute .ps1/.psm1/.sh
    sources with conflict markers in them.

    The unmerged index is the durable evidence: it outlives the exit code and
    names exactly which files are unusable.
    .OUTPUTS
    [string[]] conflicted paths, empty when there are none.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$RepoRoot)
    $out = & git -C $RepoRoot ls-files --unmerged 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $out) { return [string[]]@() }
    # `ls-files --unmerged` prints one line per stage: "<mode> <sha> <stage>\t<path>".
    return [string[]]@(@($out) |
        ForEach-Object { ($_ -split "`t", 2)[-1] } |
        Where-Object { $_ } |
        Sort-Object -Unique)
}

function Test-GitWorktreeMerged {
    <#
    .SYNOPSIS
    $true when the worktree at $RepoRoot carries no conflicted paths.
    .DESCRIPTION
    The guard a pull's exit code cannot provide (see Get-GitUnmergedPath).
    Reports the conflicted paths and the recovery, because the state does not
    clear itself: the next pull refuses to run against a conflicted index, so
    an unattended host stays wedged until an operator resolves it.
    .OUTPUTS
    [bool] $true when clean.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [string]$Label = 'repository'
    )
    $conflicted = @(Get-GitUnmergedPath -RepoRoot $RepoRoot)
    if ($conflicted.Count -eq 0) { return $true }
    Write-Warning ((Format-YurunaOperatorMessage -Key 'runner.operator_0fa2a8400f3de23f' -Arguments @{ label = "${Label}"; repoRoot = "$RepoRoot"; count = "$($conflicted.Count)"; join = [string](($conflicted -join ', ')) }))
    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.git_recovery_command' -Arguments @{ repoRoot = "$RepoRoot"; upstreamReference = '@{u}' })
    return $false
}

function Get-CurrentGitCommit {
    <#
    .SYNOPSIS
    Returns the short git commit hash of HEAD.
    #>
    param([string]$RepoRoot)
    $hash = & git -C $RepoRoot rev-parse --short HEAD 2>$null
    if ($LASTEXITCODE -ne 0) { return "unknown" }
    return $hash.Trim()
}

function Get-FileLockingProcess {
    <#
    .SYNOPSIS
    Returns processes that currently hold an open handle to $Path (file or directory).
    .DESCRIPTION
    Two Windows mechanisms layered together, because no single API covers
    every "in use by another process" cause:

      1. Restart Manager (rstrtmgr.dll) -- the same API behind File
         Explorer's "open in <App>" dialog. Catches *file-handle* lockers
         (antivirus mid-scan, file watchers, .git/index, dll loaded from
         the tree, etc). Registers the path plus every file underneath.
      2. PEB-based cwd scan -- enumerates every accessible process and
         reads its RTL_USER_PROCESS_PARAMETERS.CurrentDirectory via
         NtQueryInformationProcess + ReadProcessMemory. Catches the
         *directory-cwd* lockers Restart Manager misses (a stale pwsh /
         cmd terminal sitting in <RepoRoot>/project, which is the typical
         cause of "empty folder won't delete").

    Diagnostic only: turns the generic "being used by another process"
    Win32 error into PID + process name so the operator can decide
    whether to close the holder or ignore it.

    Non-Windows: returns an empty array (no equivalent stable API; lsof
    is out-of-process and outside this helper's scope).
    Failure modes: any API failure (Restart Manager rc, OpenProcess
    access denied, 32-bit target with mismatched PEB layout) is swallowed
    -- this is best-effort diagnostic, not a control-flow decision the
    caller should branch on.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][string]$Path
    )
    if (-not $IsWindows) { return @() }
    if (-not ('Yuruna.RestartManager' -as [type])) {
        # Add-Type once per process; the type stays loaded so re-invocations
        # skip the C# compile. Keep the type name namespaced so it doesn't
        # collide with anything else added later.
        $source = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

namespace Yuruna {
    public static class RestartManager {
        // --- REGION: Restart Manager file-handle lockers
        [StructLayout(LayoutKind.Sequential)]
        private struct RM_UNIQUE_PROCESS {
            public int dwProcessId;
            public System.Runtime.InteropServices.ComTypes.FILETIME ProcessStartTime;
        }
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct RM_PROCESS_INFO {
            public RM_UNIQUE_PROCESS Process;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string strAppName;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)]  public string strServiceShortName;
            public uint ApplicationType;
            public uint AppStatus;
            public uint TSSessionId;
            [MarshalAs(UnmanagedType.Bool)] public bool bRestartable;
        }
        [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
        private static extern int RmStartSession(out uint pSessionHandle, int dwSessionFlags, string strSessionKey);
        [DllImport("rstrtmgr.dll")]
        private static extern int RmEndSession(uint pSessionHandle);
        [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
        private static extern int RmRegisterResources(uint pSessionHandle, uint nFiles, string[] rgsFilenames, uint nApplications, RM_UNIQUE_PROCESS[] rgApplications, uint nServices, string[] rgsServiceNames);
        [DllImport("rstrtmgr.dll")]
        private static extern int RmGetList(uint dwSessionHandle, out uint pnProcInfoNeeded, ref uint pnProcInfo, [In, Out] RM_PROCESS_INFO[] rgAffectedApps, ref uint lpdwRebootReasons);

        public class Holder {
            public int Pid;
            public string Name;
            public bool Restartable;
            public string Reason; // "file-handle" or "cwd"
        }

        public static List<Holder> GetLockers(string[] paths) {
            var result = new List<Holder>();
            uint session;
            string key = Guid.NewGuid().ToString();
            int rc = RmStartSession(out session, 0, key);
            if (rc != 0) return result;
            try {
                rc = RmRegisterResources(session, (uint)paths.Length, paths, 0, null, 0, null);
                if (rc != 0) return result;
                uint needed = 0;
                uint count  = 0;
                uint reason = 0;
                rc = RmGetList(session, out needed, ref count, null, ref reason);
                if (needed == 0) return result;
                var arr = new RM_PROCESS_INFO[needed];
                count = needed;
                rc = RmGetList(session, out needed, ref count, arr, ref reason);
                if (rc != 0) return result;
                for (int i = 0; i < count; i++) {
                    result.Add(new Holder {
                        Pid         = arr[i].Process.dwProcessId,
                        Name        = arr[i].strAppName,
                        Restartable = arr[i].bRestartable,
                        Reason      = "file-handle"
                    });
                }
            }
            finally {
                RmEndSession(session);
            }
            return result;
        }

        // --- REGION: PEB current-directory scan
        // Catches processes whose current directory is
        // the locked folder. Restart Manager doesn't see these because no
        // file handle is open, only a directory handle from SetCurrentDirectory.
        [StructLayout(LayoutKind.Sequential)]
        private struct PROCESS_BASIC_INFORMATION {
            public IntPtr Reserved1;
            public IntPtr PebBaseAddress;
            public IntPtr Reserved2_0;
            public IntPtr Reserved2_1;
            public IntPtr UniqueProcessId;
            public IntPtr Reserved3;
        }
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr h);
        [DllImport("ntdll.dll")]
        private static extern int NtQueryInformationProcess(IntPtr h, int infoClass, ref PROCESS_BASIC_INFORMATION pbi, int size, out int retLen);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool ReadProcessMemory(IntPtr h, IntPtr addr, byte[] buf, IntPtr size, out IntPtr nRead);

        private const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
        private const uint PROCESS_VM_READ = 0x10;

        // PEB offsets are stable across modern Windows but technically
        // undocumented. x86 hosts aren't supported (this would require
        // the 32-bit layout); helper returns empty if we ever run there.
        private const int PEB_PROCESS_PARAMETERS_OFFSET_X64 = 0x20;
        private const int RTL_USER_CURRENT_DIRECTORY_OFFSET_X64 = 0x38;

        public static List<Holder> GetCwdHolders(string targetPath) {
            var result = new List<Holder>();
            if (IntPtr.Size != 8) return result;
            string target = NormalizePath(targetPath);
            foreach (var proc in System.Diagnostics.Process.GetProcesses()) {
                try {
                    IntPtr h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_VM_READ, false, proc.Id);
                    if (h == IntPtr.Zero) continue;
                    try {
                        var pbi = new PROCESS_BASIC_INFORMATION();
                        int len;
                        if (NtQueryInformationProcess(h, 0, ref pbi, Marshal.SizeOf(pbi), out len) != 0) continue;
                        if (pbi.PebBaseAddress == IntPtr.Zero) continue;

                        byte[] ptrBuf = new byte[8];
                        IntPtr nRead;
                        if (!ReadProcessMemory(h, new IntPtr(pbi.PebBaseAddress.ToInt64() + PEB_PROCESS_PARAMETERS_OFFSET_X64), ptrBuf, new IntPtr(8), out nRead)) continue;
                        long pp = BitConverter.ToInt64(ptrBuf, 0);
                        if (pp == 0) continue;

                        byte[] usBuf = new byte[16];
                        if (!ReadProcessMemory(h, new IntPtr(pp + RTL_USER_CURRENT_DIRECTORY_OFFSET_X64), usBuf, new IntPtr(16), out nRead)) continue;
                        ushort length = BitConverter.ToUInt16(usBuf, 0);
                        long bufferAddr = BitConverter.ToInt64(usBuf, 8);
                        if (length == 0 || bufferAddr == 0) continue;

                        byte[] strBuf = new byte[length];
                        if (!ReadProcessMemory(h, new IntPtr(bufferAddr), strBuf, new IntPtr(length), out nRead)) continue;
                        string cwd = NormalizePath(Encoding.Unicode.GetString(strBuf, 0, (int)nRead));
                        if (cwd == target) {
                            string name = null;
                            try { name = proc.ProcessName; } catch { }
                            result.Add(new Holder {
                                Pid         = proc.Id,
                                Name        = name ?? "(unknown)",
                                Restartable = false,
                                Reason      = "cwd"
                            });
                        }
                    } finally {
                        CloseHandle(h);
                    }
                } catch {
                    // skip protected/exited/foreign-arch processes
                } finally {
                    try { proc.Dispose(); } catch { }
                }
            }
            return result;
        }

        private static string NormalizePath(string p) {
            if (string.IsNullOrEmpty(p)) return string.Empty;
            return p.TrimEnd('\0','\\','/').Replace('/','\\').ToLowerInvariant();
        }
    }
}
'@
        Add-Type -TypeDefinition $source -Language CSharp -ErrorAction SilentlyContinue
    }
    if (-not ('Yuruna.RestartManager' -as [type])) { return @() }
    # Restart Manager only accepts FILE paths -- registering a directory
    # path fails with ACCESS_DENIED (rc=5) and a single bad resource aborts
    # the whole call, so build the resource list from file paths only.
    # For a directory target, enumerate files inside it (capped so a giant
    # tree doesn't stall the error path); cwd-only directory locks are
    # caught separately by the PEB scan below.
    $resources = @()
    if (Test-Path -LiteralPath $Path -PathType Container) {
        try {
            $resources = @(Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue |
                Select-Object -First 256 | ForEach-Object { $_.FullName })
        } catch { $null = $_ }
    } elseif (Test-Path -LiteralPath $Path -PathType Leaf) {
        $resources = @($Path)
    }
    $rmHolders = @()
    if ($resources.Count -gt 0) {
        try { $rmHolders = [Yuruna.RestartManager]::GetLockers($resources) } catch { $null = $_ }
    }
    # Restart Manager misses processes that lock the directory only via
    # cwd (SetCurrentDirectory). Fall through to the PEB scan in those
    # cases -- it's the typical "empty folder won't delete" cause.
    $cwdHolders = @()
    try { $cwdHolders = [Yuruna.RestartManager]::GetCwdHolders($Path) } catch { $null = $_ }

    $all = @($rmHolders) + @($cwdHolders)
    if ($all.Count -eq 0) { return @() }
    # De-dupe by PID: a process can show up via both mechanisms. Prefer
    # Restart Manager's reason ("file-handle" is more specific than "cwd"
    # if both apply). Group-Object would re-sort; preserve discovery order.
    $seen = [System.Collections.Generic.HashSet[int]]::new()
    $unique = foreach ($h in $all) {
        if ($seen.Add($h.Pid)) { $h }
    }
    $enriched = foreach ($h in $unique) {
        $proc = $null
        try { $proc = Get-Process -ID $h.Pid -ErrorAction Stop } catch { $null = $_ }
        [pscustomobject]@{
            Pid         = $h.Pid
            Name        = $h.Name
            Image       = if ($proc) { $proc.ProcessName } else { $null }
            Reason      = $h.Reason
            Restartable = $h.Restartable
        }
    }
    return @($enriched)
}

function Move-ProjectCloneDirectory {
    <#
    .SYNOPSIS
    Renames one directory in a single operation, or throws and changes nothing.
    .DESCRIPTION
    Move-Item is not a rename: when the rename is refused it falls back to
    moving the directory's children one at a time, and a failure part way
    leaves the tree split between the source and the destination -- the one
    shape the swap must never leave behind. [System.IO.Directory]::Move is one
    call, so the tree moves whole or not at all.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Destination
    )
    [System.IO.Directory]::Move($Path, $Destination)
}

function Copy-ProjectCloneDirectory {
    <#
    .SYNOPSIS
    Installs a verified clone by copying it, for when it cannot be renamed into place.
    .DESCRIPTION
    The same refusal that blocks renaming the old checkout blocks renaming the new
    one: a language server that notices a project in a fresh clone watches its
    build output folder within a second, and that watch outlives any retry.
    Copying reads the tree and writes a new one, which a watcher does not stop.
    The copy counts only when it passes the same health check the clone did; any
    other outcome removes it, so a half copy never stands where a checkout
    belongs. Never merges into an existing tree.
    .OUTPUTS
    [bool] $true when the destination now holds a healthy copy.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Destination
    )
    if (Test-Path -LiteralPath $Destination) { return $false }
    try {
        Copy-Item -LiteralPath $Path -Destination $Destination -Recurse -Force -ErrorAction Stop
        $health = Get-ProjectCloneHealth -Path $Destination
        if ($health.Healthy) { return $true }
        Write-Verbose "Copy-ProjectCloneDirectory: the copy at ${Destination} is not usable ($($health.Reason))."
    } catch {
        Write-Verbose "Copy-ProjectCloneDirectory: could not copy ${Path} to ${Destination}: $($_.Exception.Message)"
    }
    $null = Remove-ProjectCloneDirectory -Path $Destination -Confirm:$false
    return $false
}

function Remove-ProjectCloneDirectory {
    <#
    .SYNOPSIS
    Deletes one of the directories a project refresh creates beside the checkout.
    .DESCRIPTION
    -Force chases hidden and read-only entries (.git/objects/pack files arrive
    read-only on Windows after a clone). Returns $false instead of throwing: every
    caller is cleaning up after something else and has a more useful failure to
    report than this one.
    .OUTPUTS
    [bool] $true when the directory is gone afterwards.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $true }
    if (-not $PSCmdlet.ShouldProcess($Path, 'Remove project clone directory')) { return $true }
    try {
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
        return $true
    } catch {
        Write-Verbose "Remove-ProjectCloneDirectory: could not remove ${Path}: $($_.Exception.Message)"
        return (-not (Test-Path -LiteralPath $Path))
    }
}

function Test-ProjectCloneParent {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$RepoRoot)

    $path = $RepoRoot
    foreach ($name in 'data', 'work') {
        $path = Join-Path $path $name
        try {
            $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        } catch [System.Management.Automation.ItemNotFoundException] {
            # The first clone makes the missing directories.
            return $true
        }
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
    }
    return $true
}

function Restore-ProjectCloneSwap {
    <#
    .SYNOPSIS
    Puts <RepoRoot>/data/work/project/ back in a usable state after a refresh that was
    interrupted, and clears what such a refresh leaves beside it.
    .DESCRIPTION
    A refresh clones into data/work/project.incoming/, sets the current checkout aside as
    data/work/project.previous/, moves the clone into place, then deletes the displaced
    copy. A crash or power loss between those renames leaves one of three
    shapes, each with a single safe answer:

      - data/work/project/ is missing and data/work/project.previous/ exists: the refresh stopped
        after setting the checkout aside and before the replacement arrived.
        The set-aside copy is the last known good one, so it goes back.
      - If data/work/project/ and data/work/project.previous/ both exist, the
        function usually removes the previous copy. A move between file systems
        can leave an incomplete replacement after an interruption. If only the
        previous checkout is complete, the function restores it and removes the
        incomplete replacement. If both copies are incomplete, it keeps the newer
        one.
      - data/work/project.incoming/ exists: a clone that never finished. It is deleted,
        because nothing proved it complete.

    The function does not use an incomplete incoming clone, so it needs no marker.
    It keeps a usable data/work/project/ if one was available. The caller then
    gets a new copy from the remote repository.
    .OUTPUTS
    [string[]] The actions taken, in order: restored-previous, removed-previous,
    removed-incoming. Empty when nothing needed doing.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$RepoRoot)
    $root     = (Resolve-Path -LiteralPath $RepoRoot).Path
    $project  = Join-Path $root 'data/work/project'
    $incoming = Join-Path $root 'data/work/project.incoming'
    $previous = Join-Path $root 'data/work/project.previous'
    $actions  = [System.Collections.Generic.List[string]]::new()
    if (-not $PSCmdlet.ShouldProcess($root, 'Recover an interrupted project refresh')) { return [string[]]@() }
    if (-not (Test-ProjectCloneParent -RepoRoot $root)) {
        throw (Format-YurunaOperatorMessage -Key 'runner.operator_7c4b977d87fe98d6' -Arguments @{ projectDirNormalized = $project })
    }
    if (-not (Test-Path -LiteralPath $project) -and (Test-Path -LiteralPath $previous)) {
        try {
            Move-ProjectCloneDirectory -Path $previous -Destination $project
            $actions.Add('restored-previous')
        } catch {
            Write-Verbose "Restore-ProjectCloneSwap: could not put $previous back: $($_.Exception.Message)"
        }
    }
    if (Test-Path -LiteralPath $previous) {
        if (Test-Path -LiteralPath $project) {
            if (-not (Get-ProjectCloneHealth -Path $project).Healthy -and (Get-ProjectCloneHealth -Path $previous).Healthy) {
                try {
                    if (Test-Path -LiteralPath $incoming) { $null = Remove-ProjectCloneDirectory -Path $incoming -Confirm:$false }
                    Move-ProjectCloneDirectory -Path $project -Destination $incoming
                    Move-ProjectCloneDirectory -Path $previous -Destination $project
                    $actions.Add('restored-previous')
                } catch {
                    Write-Verbose "Restore-ProjectCloneSwap: could not put the complete $previous back over a partial checkout: $($_.Exception.Message)"
                }
            } elseif (Remove-ProjectCloneDirectory -Path $previous -Confirm:$false) {
                $actions.Add('removed-previous')
            }
        }
    }
    if (Test-Path -LiteralPath $incoming) {
        if (Remove-ProjectCloneDirectory -Path $incoming -Confirm:$false) { $actions.Add('removed-incoming') }
    }
    return [string[]]$actions.ToArray()
}

function Get-ProjectCloneHealth {
    <#
    .SYNOPSIS
    Whether a freshly cloned directory is a complete checkout of a revision.
    .DESCRIPTION
    Two things must hold before a clone may replace the working checkout: HEAD
    resolves to a commit, and every file git tracks is present on disk. The second
    is what a clone cut short by a full disk or a killed process fails -- the
    objects arrived and the working tree did not.

    The check deliberately stops short of `git status`: a fresh checkout of a
    repository with mixed line endings can list files as modified under some
    autocrlf settings, and rejecting every such clone would stall every cycle for
    a difference that harms nothing. Missing files are the corruption that
    matters here.

    The revision is the clone's own HEAD. It is not compared with the remote's,
    because the remote may advance during the clone and a lost race is not a bad
    checkout.
    .OUTPUTS
    [pscustomobject] Healthy [bool], Revision [string], Reason [string].
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Path)
    $verdict = { param([bool]$Healthy, [string]$Revision, [string]$Reason) [pscustomobject]@{ Healthy = $Healthy; Revision = $Revision; Reason = $Reason } }
    if (-not (Test-Path -LiteralPath (Join-Path $Path '.git'))) {
        return (& $verdict $false '' 'the directory is not a git checkout')
    }
    $head = (& git -C $Path rev-parse --verify 'HEAD^{commit}' 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or $head -notmatch '^[0-9a-f]{40,64}$') {
        return (& $verdict $false '' "HEAD does not resolve to a commit: $head")
    }
    $missing = @(& git -C $Path ls-files --deleted 2>&1)
    if ($LASTEXITCODE -ne 0) {
        return (& $verdict $false $head "git could not list the checkout: $($missing -join ' ')")
    }
    if ($missing.Count -gt 0) {
        $sample = ($missing | Select-Object -First 3) -join ', '
        return (& $verdict $false $head "$($missing.Count) tracked file(s) are missing from the working tree (for example $sample)")
    }
    return (& $verdict $true $head '')
}

function Update-ProjectClone {
    <#
    .SYNOPSIS
    At cycle start, refresh <RepoRoot>/data/work/project/ from test.config.yml's repositories.projectUrl.
    .DESCRIPTION
    The project under verification lives in a separate Git repository
    (configured via test.config.yml `repositories.projectUrl`). Each cycle
    replaces <RepoRoot>/data/work/project/ with a fresh clone so previous cycle output
    cannot leak forward. Returns @{ success; skipped; errorMessage; revision }.

    The function clones the project into data/work/project.incoming/ and verifies
    the clone. It moves the current checkout to data/work/project.previous/ and
    puts the new clone in its place. It then removes the previous checkout.

    If the clone fails, the previous checkout stays in place. If the replacement
    fails, the function restores the previous checkout. The function renames one
    directory at a time. If the process stops between them,
    Restore-ProjectCloneSwap recovers the checkout at the next refresh.

    If `repositories.projectUrl` is empty or missing, the function skips the
    refresh. The runner uses the local copy in data/work/project/.

    Safety: the directories this touches are derived from the resolved RepoRoot
    and are strictly under it. A misconfigured RepoRoot or project path could
    otherwise scrub something unrelated.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [string]$ProjectUrl,
        [System.Collections.IDictionary]$SourceContext,
        [System.Collections.IDictionary]$SourceSelection,
        [System.Collections.IDictionary]$InstalledProvenance,
        [DateTimeOffset]$DeadlineUtc = [DateTimeOffset]::UtcNow.AddSeconds(700),
        [DateTimeOffset]$SelectionAcceptedAt = [DateTimeOffset]::MinValue
    )
    if ([string]::IsNullOrWhiteSpace($ProjectUrl)) {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_eae57e0cb1c43db1') -InformationAction Continue
        return @{ success = $true; skipped = $true; errorMessage = $null; revision = $null }
    }

    $projectDir = Join-Path $RepoRoot 'data/work/project'
    $resolvedRoot = (Resolve-Path -LiteralPath $RepoRoot).Path
    # Build the path from the repository root. The safety check must work if
    # data/work/project/ is missing during a cycle.
    $resolvedProjectParent = Join-Path $resolvedRoot 'data/work'
    $projectDirNormalized  = [System.IO.Path]::GetFullPath((Join-Path $resolvedProjectParent 'project'))
    if (-not $projectDirNormalized.StartsWith($resolvedRoot, [System.StringComparison]::OrdinalIgnoreCase) -or
        -not (Test-ProjectCloneParent -RepoRoot $resolvedRoot)) {
        return @{ success = $false; skipped = $false; errorMessage = (Format-YurunaOperatorMessage -Key 'runner.operator_7c4b977d87fe98d6' -Arguments @{ projectDirNormalized = "$projectDirNormalized" }); revision = $null }
    }
    $incomingDir = Join-Path $resolvedRoot 'data/work/project.incoming'
    $previousDir = Join-Path $resolvedRoot 'data/work/project.previous'

    $revision = $null; $selection = $null; $fetched = $null
    if ($PSCmdlet.ShouldProcess($projectDir, (Format-YurunaOperatorMessage -Key 'runner.operator_f2604472b39532f2' -Arguments @{ projectUrl = "$ProjectUrl" }))) {
        [void][System.IO.Directory]::CreateDirectory($resolvedProjectParent)
        if (($SourceContext -or $SourceSelection) -and -not (Test-GitCredentialedUrl -Url $ProjectUrl)) {
            # Recovery may reveal a newer protected checkout in project.previous.
            # Restore it before deciding whether a stale pin can replace it.
            foreach ($action in @(Restore-ProjectCloneSwap -RepoRoot $resolvedRoot -Confirm:$false)) {
                Write-Information (Format-YurunaOperatorMessage -Key 'runner.project_swap_recovered' -Arguments @{ action = "$action"; repoRoot = "$resolvedRoot" }) -InformationAction Continue
            }
            $installed = ''
            if (Test-Path -LiteralPath (Join-Path $projectDir '.git')) {
                $current = Invoke-GitUpdateCommand -RepoRoot $projectDir -ArgumentList @('rev-parse', '--verify', 'HEAD^{commit}')
                if ($current.ExitCode -eq 0) { $installed = $current.Output.Trim() }
            }
            $selection = if ($SourceSelection) { $SourceSelection } else {
                Resolve-GitSourceSelection -RepositoryUrl $ProjectUrl -Ref HEAD -SourceContext $SourceContext -Operation Project -DeadlineUtc $DeadlineUtc -InstalledRevision $installed -InstalledProvenance $InstalledProvenance
            }
            if (-not $selection.success) {
                return @{ success = $false; skipped = $false; errorMessage = $selection.detail; revision = $null; sourceSelection = $selection; failureClass = $selection.failureClass }
            }
            $valid = Test-GitSourceSelection -Selection $selection -RepositoryUrl $ProjectUrl -Ref HEAD -SourceContext $SourceContext -AcceptedAt $SelectionAcceptedAt
            if (-not $valid.success) {
                return @{ success = $false; skipped = $false; errorMessage = "Project selection rejected: $($valid.reason)."; revision = $null; sourceSelection = $selection; failureClass = $valid.failureClass }
            }
            if (-not (Test-GitStaleReplacement -Selection $selection -InstalledRevision $installed -InstalledProvenance $InstalledProvenance)) {
                return @{ success = $false; skipped = $false; errorMessage = 'Project selection rejected: mirror-stale-rollback-blocked.'; revision = $null; sourceSelection = $selection; failureClass = 'network_timeout' }
            }
        } else {
            # Preflight the project remote BEFORE touching the checkout: a private
            # projectUrl with a stale/expired GitHub credential would otherwise block
            # the clone on an interactive username prompt (an uncatchable runner hang).
            # ls-remote is credential-prompt-proof + bounded; only an auth signature
            # short-circuits (a network blip / non-git path falls through to the
            # clone, which reports it). Leave the existing clone in place and fail
            # fast with clear guidance.
            $pre = Invoke-GitNetworkCommand -GitArgs @('ls-remote', '--exit-code', '--quiet', $ProjectUrl, 'HEAD') -TimeoutSeconds 30
            if ($pre.ExitCode -ne 0 -and (Test-GitRemoteAuthFailure -Output $pre.Output)) {
                Write-GitAuthRefreshBanner -RemoteUrl $ProjectUrl -GitOutput $pre.Output
                return @{ success = $false; skipped = $false; errorMessage = (Format-YurunaOperatorMessage -Key 'runner.operator_a090efbddc458c44' -Arguments @{ projectUrl = "$ProjectUrl"; output = "$($pre.Output)" }); revision = $null }
            }
        }

        # An interruption can leave data/work/project/ missing or an extra copy
        # beside it. Recover the checkout before the next clone.
        foreach ($action in @(Restore-ProjectCloneSwap -RepoRoot $resolvedRoot -Confirm:$false)) {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.project_swap_recovered' -Arguments @{ action = "$action"; repoRoot = "$resolvedRoot" }) -InformationAction Continue
        }

        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_9b1d71aa576b45f6' -Arguments @{ projectUrl = "$ProjectUrl"; projectDir = "$incomingDir" }) -InformationAction Continue
        # Prompt-proof (and bounded, when the pool-sync runner is loaded) so a
        # credential that expired between the preflight and here can't hang the clone.
        $clone = if ($selection) {
            $prepared = Invoke-GitUpdateCommand -RepoRoot $resolvedRoot -ArgumentList @('init', '--quiet', '--', $incomingDir)
            if ($prepared.ExitCode -ne 0) { @{ ExitCode = $prepared.ExitCode; Output = $prepared.Error } }
            else {
                $candidate = 'refs/yuruna/source-candidates/' + [Guid]::NewGuid().ToString('N')
                $fetched = Invoke-GitSelectedFetch -RepoRoot $incomingDir -RepositoryUrl $ProjectUrl -Selection $selection -SourceContext $SourceContext -DestinationRef $candidate -DeadlineUtc $DeadlineUtc -SelectionAcceptedAt $SelectionAcceptedAt -TimeoutSeconds 600 -Shallow
                $selection = $fetched.sourceSelection
                if (-not $fetched.success) { @{ ExitCode = 1; Output = $fetched.errorMessage } }
                else {
                    $commands = ,@('remote', 'add', 'origin', $ProjectUrl)
                    if ($selection.resolvedDefaultBranch) {
                        $branchName = $selection.resolvedDefaultBranch.Substring(11)
                        $commands += ,@('checkout', '--quiet', '-b', $branchName, $selection.selectedSha)
                        $commands += ,@('update-ref', "refs/remotes/origin/$branchName", $selection.selectedSha)
                        $commands += ,@('config', "branch.$branchName.remote", 'origin')
                        $commands += ,@('config', "branch.$branchName.merge", $selection.resolvedDefaultBranch)
                    } else { $commands += ,@('checkout', '--quiet', '--detach', $selection.selectedSha) }
                    $commands += ,@('update-ref', '-d', $candidate)
                    $installedClone = @{ ExitCode = 0; Output = '' }
                    foreach ($arguments in $commands) {
                        $command = Invoke-GitUpdateCommand -RepoRoot $incomingDir -ArgumentList $arguments
                        if ($command.ExitCode -ne 0) { $installedClone = @{ ExitCode = $command.ExitCode; Output = $command.Error }; break }
                    }
                    $installedClone
                }
            }
        } else { Invoke-GitNetworkCommand -GitArgs @('clone', '--depth', '1', $ProjectUrl, $incomingDir) -TimeoutSeconds 600 }
        if ($clone.ExitCode -ne 0) {
            $null = Remove-ProjectCloneDirectory -Path $incomingDir -Confirm:$false
            if (Test-GitRemoteAuthFailure -Output $clone.Output) {
                Write-GitAuthRefreshBanner -RemoteUrl $ProjectUrl -GitOutput $clone.Output
            }
            return @{ success = $false; skipped = $false; errorMessage = "git clone failed (exit $($clone.ExitCode)): $($clone.Output)"; revision = $null; sourceSelection = $selection; failureClass = $(if ($fetched) { $fetched.failureClass } else { 'bootstrap_sync' }) }
        }
        $health = Get-ProjectCloneHealth -Path $incomingDir
        if (-not $health.Healthy) {
            $null = Remove-ProjectCloneDirectory -Path $incomingDir -Confirm:$false
            return @{ success = $false; skipped = $false; errorMessage = "The fresh project clone is not usable ($($health.Reason)); the previous checkout was left in place."; revision = $null }
        }
        $revision = $health.Revision

        $hadPrevious = Test-Path -LiteralPath $projectDir
        $setAside = $false
        $replacedInPlace = $false
        $renameError = ''
        if ($hadPrevious) {
            try {
                Move-ProjectCloneDirectory -Path $projectDir -Destination $previousDir
                $setAside = $true
            } catch {
                $renameError = $_.Exception.Message
                # Windows refuses to rename a directory while anything holds a handle
                # on it or below it, and an editor's or build tool's file watcher on a
                # build output folder is enough -- a C# language server that found the
                # checkout's projects does exactly that. The same handles do not stop a
                # delete, and the replacement is already proven complete, so nothing is
                # lost by removing the old checkout and moving the new one in.
                Write-Verbose "Update-ProjectClone: could not rename ${projectDir} ($renameError); replacing it in place."
                $replacedInPlace = Remove-ProjectCloneDirectory -Path $projectDir -Confirm:$false
            }
            if (-not $setAside -and -not $replacedInPlace) {
                # Windows "being used by another process" never names the
                # holder -- it's almost always a stale pwsh/VSCode with
                # the dir as cwd, or AV mid-scan. Resolve PIDs via Restart
                # Manager so the operator knows what to close instead of
                # retrying forever and trusting the next cycle to be luckier.
                $msg = "Failed to set aside the previous project clone ($projectDir): $renameError"
                $holders = Get-FileLockingProcess -Path $projectDir
                if ($holders.Count -gt 0) {
                    $lines = $holders | ForEach-Object {
                        $imgPart = if ($_.Image) { " ($($_.Image).exe)" } else { '' }
                        "  PID $($_.Pid) [$($_.Reason)] - $($_.Name)$imgPart"
                    }
                    $msg = "$msg`nProcess(es) holding the folder:`n$($lines -join "`n")"
                } else {
                    $msg = "$msg`n(No holder identified by Restart Manager or PEB cwd scan -- on Windows this can mean an antivirus scan, a transient handle, an elevated/protected process, or a 32-bit holder we can't introspect.)"
                }
                $null = Remove-ProjectCloneDirectory -Path $incomingDir -Confirm:$false
                return @{ success = $false; skipped = $false; errorMessage = $msg; revision = $null }
            }
        }
        $installed = $true
        $installError = ''
        try {
            Move-ProjectCloneDirectory -Path $incomingDir -Destination $projectDir
        } catch {
            $installError = $_.Exception.Message
            Write-Verbose "Update-ProjectClone: could not rename ${incomingDir} ($installError); copying it into place."
            $installed = Copy-ProjectCloneDirectory -Path $incomingDir -Destination $projectDir
        }
        if (-not $installed) {
            $msg = "Failed to move the fresh project clone into place ($projectDir): $installError"
            if ($setAside) {
                try {
                    Move-ProjectCloneDirectory -Path $previousDir -Destination $projectDir
                    $msg = "$msg`nThe previous checkout was put back."
                } catch {
                    $msg = "$msg`nThe previous checkout could not be put back and is at $previousDir; the next refresh restores it."
                }
            }
            $null = Remove-ProjectCloneDirectory -Path $incomingDir -Confirm:$false
            return @{ success = $false; skipped = $false; errorMessage = $msg; revision = $null }
        }
        # A rename consumed the clone; a copy left it behind.
        if (Test-Path -LiteralPath $incomingDir) { $null = Remove-ProjectCloneDirectory -Path $incomingDir -Confirm:$false }
        if ($setAside) {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_e5f2d5f15a8e668a' -Arguments @{ projectDir = "$previousDir" }) -InformationAction Continue
            if (-not (Remove-ProjectCloneDirectory -Path $previousDir -Confirm:$false)) {
                # The swap itself succeeded; a copy that will not delete yet is
                # cleaned by the next refresh, so it must not fail this one.
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.project_previous_cleanup_failed' -Arguments @{ previousDir = "$previousDir" })
            }
        }
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_99afc5f5196cb53c') -InformationAction Continue
    }
    return @{ success = $true; skipped = $false; errorMessage = $null; revision = $revision; sourceSelection = $selection; failureClass = $(if ($selection) { $selection.failureClass } else { '' }) }
}

function Resolve-GitRemoteLink {
    <#
    .SYNOPSIS
    One git remote value as a location a browser can be pointed at:
    [pscustomobject] @{ Url; Kind }.
    .DESCRIPTION
    Pure string work -- no file system, no network -- so it answers for a remote
    this machine cannot reach as readily as for one it just cloned, and it never
    leaves the value it was given for a different one: a remote naming a local
    copy stays that local copy.

    Every clone form is normalized to something addressable:

      - https/http keeps its scheme, minus any embedded `user:password@`
        userinfo (the result reaches unauthenticated surfaces, so a credential
        written into a remote must not travel with it) and minus a trailing
        `.git` (the web route is not served under the repository path).
      - ssh:// and the scp-like `git@host:owner/repo.git` are the same
        repository reached over a different transport, so both rewrite to the
        https location that serves it in a browser.
      - a rooted local path becomes a file: URL, drive letters and UNC shares
        included. A trailing `.git` is kept here: a bare clone's directory is
        literally named that.
      - any other scheme keeps its spelling and path, with URI userinfo
        removed. The consumer decides which schemes may become a link.

    Kind names which of those answered -- 'web', 'file', 'other', or '' when
    the input names nothing -- so a caller that needs specifically a web URL
    can tell one from a local path without re-parsing the grammar.

    A RELATIVE path ('../sibling.git') yields nothing: it has no meaning away
    from the repository that holds it, and this helper is deliberately given no
    directory to resolve it against.
    .OUTPUTS
    [pscustomobject] @{ Url = [string]; Kind = 'web'|'file'|'other'|'' }
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter()][AllowNull()][AllowEmptyString()][string]$Url)

    $s = "$Url".Trim()
    if (-not $s) { return [pscustomobject]@{ Url = ''; Kind = '' } }

    # Userinfo belongs to the transport, never to a published repository link.
    # Limit removal to the URI authority; @ in a path, query or fragment is data.
    $s = $s -replace '^([A-Za-z][A-Za-z0-9+.-]*://)[^/?#]*@', '$1'

    # https is matched FIRST because its optional userinfo (`https://user@host/`)
    # would otherwise read as the scp-like form's `user@host:`.
    $web = ''
    if ($s -match '^(?<scheme>https?://)(?:[^/@]+@)?(?<rest>.+)$') {
        $web = $Matches['scheme'] + $Matches['rest']
    } elseif ($s -match '^ssh://(?:[^@/]+@)?(?<hostname>[^/:]+)(?::\d+)?/(?<path>.+)$') {
        $web = 'https://' + $Matches['hostname'] + '/' + ($Matches['path'] -replace '^/+', '')
    } elseif ($s -match '^[^@/\\]+@(?<hostname>[^:/\\]+):(?<path>.+)$') {
        # scp-like remote. The user@ prefix is required so a Windows drive
        # path (C:/git/...) can never match as host:path.
        $web = 'https://' + $Matches['hostname'] + '/' + ($Matches['path'] -replace '^/+', '')
    }
    if ($web) { return [pscustomobject]@{ Url = ($web -replace '/+$', '' -replace '\.git$', ''); Kind = 'web' } }

    if ($s -match '^file://') { return [pscustomobject]@{ Url = $s; Kind = 'file' } }
    if ($s -match '^[A-Za-z][A-Za-z0-9+.-]*://') { return [pscustomobject]@{ Url = $s; Kind = 'other' } }

    # A path. Separators are normalized before escaping so one branch serves
    # both platforms; '%' goes first, or it would re-escape the escapes.
    $p = $s -replace '\\', '/'
    $esc = $p -replace '%', '%25' -replace ' ', '%20' -replace '#', '%23' -replace '\?', '%3F'
    if ($p -match '^//[^/]') {
        # UNC share: the server takes the authority position (file://server/share).
        return [pscustomobject]@{ Url = ('file:' + $esc); Kind = 'file' }
    }
    if ($p -match '^[A-Za-z]:/') { return [pscustomobject]@{ Url = ('file:///' + $esc); Kind = 'file' } }
    if ($p.StartsWith('/'))      { return [pscustomobject]@{ Url = ('file://' + $esc); Kind = 'file' } }
    return [pscustomobject]@{ Url = ''; Kind = '' }
}

function Resolve-GitRepositoryWebUrl {
    <#
    .SYNOPSIS
    Resolve a configured repository URL/path to a browser-routable https URL, or $null.
    .DESCRIPTION
    The status document's gitCommits[].repoUrl is a deep-link base: the status
    page and the Yuruna hosts dashboard build <repoUrl>/commit/<sha> anchors from it,
    and both only link when the value is http(s). A repository setting may
    legitimately be something a browser cannot open:

      - a local clone path (a host cloning the project under test from a
        sibling checkout instead of over the network),
      - an scp-like ssh remote (git@github.com:owner/repo.git),
      - an ssh:// remote.

    This helper walks those forms back to the underlying web remote:
    Resolve-GitRemoteLink normalizes the direct forms (ssh rewritten to https,
    userinfo credentials stripped, trailing .git removed), and anything it does
    not answer with a web URL is followed through the clone chain's
    remote.origin.url instead (bounded hops, so an origin cycle cannot loop).

    Returns $null when no web URL can be derived; callers keep their raw
    value so a non-linkable repo still renders as plain text.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][AllowEmptyString()][string]$Url,
        [int]$MaxHops = 3
    )
    $current = $Url
    for ($hop = 0; $hop -le $MaxHops; $hop++) {
        if ([string]::IsNullOrWhiteSpace($current)) { return $null }
        $current = $current.Trim()

        $link = Resolve-GitRemoteLink -Url $current
        if ($link.Kind -eq 'web') { return $link.Url }

        # Local clone path: follow its origin one hop and re-classify. A file:
        # URL is a location, not a link base a /commit/<sha> route can be built
        # on, so it takes this branch too rather than being returned.
        if ($current -match '^file:') {
            try { $current = ([uri]$current).LocalPath } catch { return $null }
        }
        if (-not (Test-Path -LiteralPath $current)) { return $null }
        $originUrl = $null
        try {
            $originUrl = & git -C $current config --get remote.origin.url 2>$null
            if ([int]$LASTEXITCODE -ne 0) { $originUrl = $null }
        } catch { $originUrl = $null }
        if ([string]::IsNullOrWhiteSpace($originUrl)) { return $null }
        $originUrl = @($originUrl)[0].Trim()
        # An origin pointing back at the same path would spin until the hop
        # cap; cut the obvious self-cycle immediately.
        if ($originUrl -eq $current) { return $null }
        $current = $originUrl
    }
    return $null
}

function Get-ProjectGitCommitReference {
    <#
    .SYNOPSIS
        The checked-out project's revision and safe commit-link base for a cycle.
    .DESCRIPTION
        Every cycle owner publishes the same project provenance. Require the
        project's own .git entry and bind Git to it when querying HEAD: Git
        otherwise walks up from an in-tree or invalid project checkout and
        returns the enclosing framework revision.
        A local or SSH clone source is resolved to its web origin when possible;
        other sources remain visible as unlinked provenance without credentials.
        Missing project metadata is best-effort and returns null.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [AllowNull()][AllowEmptyString()][string]$ProjectUrl
    )
    if ([string]::IsNullOrWhiteSpace($ProjectUrl)) { return $null }
    $projectDir = Join-Path $RepoRoot 'data/work/project'
    if (-not (Test-Path -LiteralPath (Join-Path $projectDir '.git'))) { return $null }
    try {
        $sha = & git -C $projectDir --git-dir=.git rev-parse --short HEAD 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $sha) { return $null }
        $sha = "$sha".Trim()
        $repoUrl = Resolve-GitRepositoryWebUrl -Url $ProjectUrl
        if (-not $repoUrl) {
            $repoUrl = (Resolve-GitRemoteLink -Url $ProjectUrl).Url
            if (-not $repoUrl) { $repoUrl = $ProjectUrl }
        }
        return [ordered]@{ sha = [string]$sha; repoUrl = $repoUrl }
    } catch {
        Write-Verbose "Project commit metadata unavailable: $($_.Exception.Message)"
        return $null
    }
}

function Get-GitRepositoryName {
    <#
    .SYNOPSIS
        The repository name at the end of a clone URL or path
        ('https://github.com/alius-git/amisad.dev' -> 'amisad.dev'), or '' when
        the input names nothing.
    .DESCRIPTION
        Pure string work -- no file system, no network, so it answers for a URL
        this machine cannot reach as readily as for one it just cloned.

        Every clone form ends in the same thing: the name after the last
        separator. https and ssh:// separate with '/', the scp-like form
        (git@github.com:owner/repo.git) may end its host with ':', and a local
        clone path uses the platform separator -- so all three are cut at once
        rather than by parsing each grammar. A trailing '.git' and trailing
        slashes are dropped: a remote written either way is the same repository
        and must not read as two different names.
    .OUTPUTS
        [string] the name, or '' when none can be read.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter()][AllowNull()][AllowEmptyString()][string]$Url)

    if ([string]::IsNullOrWhiteSpace($Url)) { return '' }
    $s = $Url.Trim() -replace '[\\/]+$', ''
    $s = $s -replace '\.git$', ''
    # Strip a query string / fragment before cutting: a browser-copied URL can
    # carry one, and it is not part of the name.
    $s = ($s -split '[?#]')[0] -replace '[\\/]+$', ''
    if ([string]::IsNullOrWhiteSpace($s)) { return '' }
    $name = ($s -split '[\\/:]')[-1]
    return "$name".Trim()
}

function Test-GitRemoteAccess {
    <#
    .SYNOPSIS
        Can this host read the repository at $Url right now? One bounded,
        prompt-proof `git ls-remote` through the host's own credential chain.
    .DESCRIPTION
        Answers the question a clone would answer, without cloning: whether the
        credential and the network this machine actually has can reach the
        repository someone configured for it. Reaches the remote through
        Invoke-GitNetworkCommand, so it can never block on an interactive
        credential prompt and it tries the same credential sources a cycle's
        clone would.

        The auth/network split is kept because the two need different answers
        from an operator (grant the token access vs. wait), even where the
        caller collapses them into one word for display.
    .OUTPUTS
        [pscustomobject] @{ Reachable = [bool]; Reason = 'ok'|'denied'|'unreachable';
                            Detail = [string] }
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Url,
        [Parameter()][int]$TimeoutSeconds = 20,
        [System.Collections.IDictionary]$SourceContext,
        [System.Collections.IDictionary]$SourceSelection,
        [DateTimeOffset]$DeadlineUtc = [DateTimeOffset]::UtcNow.AddSeconds(45),
        [DateTimeOffset]$SelectionAcceptedAt = [DateTimeOffset]::MinValue
    )
    if ([string]::IsNullOrWhiteSpace($Url)) {
        return [pscustomobject]@{ Reachable = $false; Reason = 'unreachable'; Detail = (Format-YurunaOperatorMessage -Key 'runner.operator_6bd2246f82ada32b') }
    }
    if ($SourceContext -or $SourceSelection) {
        $selection = if ($SourceSelection) { $SourceSelection } else {
            Resolve-GitSourceSelection -RepositoryUrl $Url -Ref HEAD -SourceContext $SourceContext -Operation Gate -DeadlineUtc $DeadlineUtc
        }
        if ($selection.success) {
            $valid = Test-GitSourceSelection -Selection $selection -RepositoryUrl $Url -Ref HEAD -SourceContext $SourceContext -AcceptedAt $SelectionAcceptedAt
            if ($valid.success) { return [pscustomobject]@{ Reachable = $true; Reason = 'ok'; Detail = ''; SourceSelection = $selection } }
            return [pscustomobject]@{ Reachable = $false; Reason = 'denied'; Detail = $valid.reason; SourceSelection = $selection }
        }
        $reason = if ($selection.failureClass -in @('project_access_denied', 'source_integrity', 'bootstrap_sync')) { 'denied' } else { 'unreachable' }
        return [pscustomobject]@{ Reachable = $false; Reason = $reason; Detail = $selection.detail; SourceSelection = $selection }
    }
    $probe = Invoke-GitNetworkCommand -GitArgs @('ls-remote', '--exit-code', '--quiet', $Url.Trim(), 'HEAD') -TimeoutSeconds $TimeoutSeconds
    if ($probe.ExitCode -eq 0) {
        return [pscustomobject]@{ Reachable = $true; Reason = 'ok'; Detail = '' }
    }
    $reason = if (Test-GitRemoteAuthFailure -Output $probe.Output) { 'denied' } else { 'unreachable' }
    return [pscustomobject]@{ Reachable = $false; Reason = $reason; Detail = "$($probe.Output)".Trim() }
}

function Get-HostRepositoryAccess {
    <#
    .SYNOPSIS
        What this host can say about one of its two repositories (framework or
        project): the repository name it holds, or that it has no access to the
        one it was configured with.
    .DESCRIPTION
        Answers for the pool UI's repository columns, where an operator is
        asking one question of a whole lab at once: does this host have the
        repository I think it has? So the answer is a NAME when the host can
        produce one, and a typed denied state when it was pointed at a
        repository it cannot get to. Display labels belong to the caller.

        The clone this host already holds is the cheap and truthful source: its
        remote.origin.url is what the host actually tracks, which is not always
        the configured URL (a pool assignment overrides it for a cycle). Only
        when there is no readable clone is the configured URL probed, and that
        probe is what separates a host that cannot reach the repository from
        one that simply has not cloned it yet.

        A host with neither a clone nor a configured URL reports NOTHING (an
        empty Access): the in-tree project layout is a legitimate setup, not a
        failure, and the caller renders a blank rather than an alarm.

        The probe is opt-in (-Probe) because it is the only branch that touches
        the network: a caller answering a request under a deadline runs the
        local read inline and defers the probe.
    .OUTPUTS
        [pscustomobject] @{ Access; AccessState; Source; Url }.
          Access -- the repository name when readable, or '' otherwise.
          AccessState -- 'readable' | 'denied' | 'unconfigured' | 'unprobed'.
                   The condition, as a stable repository_access token.
                   Consumers choose localized labels from this value.
          Source -- 'clone' | 'probe' | 'denied' | 'unreachable' | 'unconfigured'
                   | 'unprobed', which is the reason behind Access.
          Url    -- where that repository lives, normalized for linking by
                   Resolve-GitRemoteLink: the clone's own origin, or the
                   configured url when the answer came from a probe (including
                   the one that failed -- an operator checking a denied
                   row wants the url it could not read). Empty when the name
                   came from a remote form nothing can be addressed at.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter()][AllowNull()][AllowEmptyString()][string]$RepoDir,
        [Parameter()][AllowNull()][AllowEmptyString()][string]$ConfiguredUrl,
        [Parameter()][switch]$Probe,
        [Parameter()][int]$TimeoutSeconds = 20,
        [System.Collections.IDictionary]$SourceContext,
        [System.Collections.IDictionary]$SourceSelection,
        [DateTimeOffset]$DeadlineUtc = [DateTimeOffset]::UtcNow.AddSeconds(45),
        [DateTimeOffset]$SelectionAcceptedAt = [DateTimeOffset]::MinValue
    )
    $originUrl = ''
    if (-not [string]::IsNullOrWhiteSpace($RepoDir) -and (Test-Path -LiteralPath (Join-Path $RepoDir '.git'))) {
        try {
            $raw = & git -C $RepoDir config --get remote.origin.url 2>$null
            if ([int]$LASTEXITCODE -eq 0 -and $raw) { $originUrl = "$(@($raw)[0])".Trim() }
        } catch { Write-Verbose "Get-HostRepositoryAccess: remote.origin.url read failed: $($_.Exception.Message)" }
    }
    $name = Get-GitRepositoryName -Url $originUrl
    if ($name) {
        return [pscustomobject]@{ Access = $name; AccessState = 'readable'; Source = 'clone'; Url = (Resolve-GitRemoteLink -Url $originUrl).Url }
    }

    $url = "$ConfiguredUrl".Trim()
    if (-not $url) { return [pscustomobject]@{ Access = ''; AccessState = 'unconfigured'; Source = 'unconfigured'; Url = '' } }
    # Nothing to point at while the answer is still pending: the caller renders
    # a blank for this, and a link under a blank name leads somewhere the
    # operator has not been told about yet.
    if (-not $Probe) { return [pscustomobject]@{ Access = ''; AccessState = 'unprobed'; Source = 'unprobed'; Url = '' } }

    $link = (Resolve-GitRemoteLink -Url $url).Url
    $selectionArguments = @{}
    foreach ($parameterName in @('SourceContext', 'SourceSelection', 'DeadlineUtc', 'SelectionAcceptedAt')) {
        if ($PSBoundParameters.ContainsKey($parameterName)) { $selectionArguments[$parameterName] = $PSBoundParameters[$parameterName] }
    }
    $result = Test-GitRemoteAccess -Url $url -TimeoutSeconds $TimeoutSeconds @selectionArguments
    if ($result.Reachable) {
        # Reachable but not cloned: the configured URL names the repository this
        # host is about to hold, and it is the same name the clone will report.
        return [pscustomobject]@{ Access = (Get-GitRepositoryName -Url $url); AccessState = 'readable'; Source = 'probe'; Url = $link }
    }
    return [pscustomobject]@{ Access = ''; AccessState = 'denied'; Source = $result.Reason; Url = $link }
}

# PSGallery modules the host installs, pinned by version and by the SHA-512 the
# gallery publishes for that version's package (PackageHash, base64). The host
# installers and framework/tools/Install-TestModule.ps1 carry their own copies, which
# Test.HostGitInstall keeps equal to this table.
# See https://yuruna.link/429fb30b-0016
$script:YurunaGalleryModulePin = @{
    'powershell-yaml'  = @{ Version = '0.4.12'; Sha512 = 'Vc5DLyw7hLsCL6yFlSvzsdUUWmgfqoM35XmRavtKOz37GHBg3p+vWxaO/9wS8MbptzWspdUBcVRGSqAdlJmtUg==' }
    'PSScriptAnalyzer' = @{ Version = '1.25.0'; Sha512 = '5/tXMmLmBLqymRSuYpIdJLl8L4i1GbQSd7QD72zhY/FLfRs23HNEmmjlrlqNlQKJGxDCZBMf0YE63ym/ExwWYw==' }
}

function Get-YurunaUserModuleRoot {
    # PowerShell's CurrentUser module directory: Documents on Windows, the XDG data
    # directory elsewhere. .NET's LocalApplicationData is not used because on macOS
    # it names Library/Application Support, which PowerShell does not search.
    [CmdletBinding()]
    [OutputType([string])]
    param()
    if ($IsWindows) { return (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'PowerShell/Modules') }
    $data = if ($env:XDG_DATA_HOME) { $env:XDG_DATA_HOME } else { Join-Path $HOME '.local/share' }
    return (Join-Path $data 'powershell/Modules')
}

function Get-YurunaGalleryPackage {
    # Downloads one gallery package. Separate so tests can hand the installer a
    # local file instead of the network.
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$OutFile
    )
    $uri = "https://www.powershellgallery.com/api/v2/package/$([uri]::EscapeDataString($Name))/$([uri]::EscapeDataString($Version))"
    Invoke-WebRequest -Uri $uri -OutFile $OutFile -TimeoutSec 300 -MaximumRedirection 5 -ErrorAction Stop | Out-Null
}

function Install-YurunaGalleryPackage {
    # Installs a verified .nupkg the way PowerShellGet lays a module out
    # (<root>/<Name>/<Version>/...), without the NuGet packaging entries. The
    # files land in a sibling staging directory first and move into place in
    # one rename, so an interrupted install never leaves a half module that
    # Get-Module -ListAvailable would report as installed.
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][string]$PackagePath,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$ModuleRoot
    )
    $nameDir = Join-Path $ModuleRoot $Name
    $target = Join-Path $nameDir $Version
    if (-not $PSCmdlet.ShouldProcess($target, (Format-YurunaOperatorMessage -Key 'runner.operator_d1cad15ad73fa685'))) { return }
    [void][IO.Directory]::CreateDirectory($nameDir)
    $staging = Join-Path $nameDir (".$Version." + [guid]::NewGuid().ToString('N') + '.staging')
    $stagingFull = [IO.Path]::GetFullPath($staging) + [IO.Path]::DirectorySeparatorChar
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($PackagePath)
    try {
        foreach ($entry in $zip.Entries) {
            $relative = [uri]::UnescapeDataString($entry.FullName)
            if (-not $entry.Name) { continue }
            if ($relative -eq '[Content_Types].xml' -or $relative -like '_rels/*' -or $relative -like 'package/*' -or
                ($relative -notmatch '/' -and $relative -like '*.nuspec')) { continue }
            $destination = [IO.Path]::GetFullPath((Join-Path $staging $relative))
            if (-not $destination.StartsWith($stagingFull, [StringComparison]::Ordinal)) {
                throw "package entry '$($entry.FullName)' escapes the module directory"
            }
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination))
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $destination, $false)
        }
    } catch {
        Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
        throw
    } finally { $zip.Dispose() }
    if (-not (Test-Path -LiteralPath (Join-Path $staging "$Name.psd1") -PathType Leaf)) {
        Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
        throw "package carries no $Name.psd1 manifest"
    }
    if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Recurse -Force }
    [IO.Directory]::Move($staging, $target)
}

# Shared PSGallery module-install policy for the two dependency bootstrappers below:
# return $true when the module is already discoverable (whatever version the
# operator installed stays), honor -WhatIf via ShouldProcess, else download the
# pinned version, refuse it unless its SHA-512 matches the pin, and install it at
# CurrentUser scope; warn + return $false on failure. Every message derives from
# $Name, so the two public wrappers below need no message text of their own.
function Install-YurunaGalleryModuleIfMissing {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Name)

    if (Get-Module -ListAvailable -Name $Name -ErrorAction SilentlyContinue) {
        Write-Verbose "$Name already installed."
        return $true
    }
    $pin = $script:YurunaGalleryModulePin[$Name]
    $spec = "$Name -RequiredVersion $($pin.Version)"
    if (-not $PSCmdlet.ShouldProcess($Name, (Format-YurunaOperatorMessage -Key 'runner.operator_d1cad15ad73fa685'))) {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_edb2828b379baee5' -Arguments @{ name = "$spec" }) -InformationAction Continue
        return $false
    }
    $package = Join-Path ([IO.Path]::GetTempPath()) ("yuruna-$Name-$($pin.Version)-" + [guid]::NewGuid().ToString('N') + '.nupkg')
    try {
        Get-YurunaGalleryPackage -Name $Name -Version $pin.Version -OutFile $package
        $sha = [System.Security.Cryptography.SHA512]::Create()
        try {
            $stream = [IO.File]::OpenRead($package)
            try { $actual = [Convert]::ToBase64String($sha.ComputeHash($stream)) } finally { $stream.Dispose() }
        } finally { $sha.Dispose() }
        if ($actual -cne $pin.Sha512) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.gallery_package_digest_mismatch' -Arguments @{ name = "$Name"; version = "$($pin.Version)"; expected = "$($pin.Sha512)"; actual = "$actual" })
            return $false
        }
        Install-YurunaGalleryPackage -PackagePath $package -Name $Name -Version $pin.Version -ModuleRoot (Get-YurunaUserModuleRoot) -Confirm:$false
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_28dfcee33e40b77b' -Arguments @{ name = "$Name $($pin.Version)" }) -InformationAction Continue
        return $true
    } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_67a649b2f9792d49' -Arguments @{ name = "${Name}"; message = "$($_.Exception.Message)"; name2 = "$spec" })
        return $false
    } finally {
        if (Test-Path -LiteralPath $package) { Remove-Item -LiteralPath $package -Force -ErrorAction SilentlyContinue }
    }
}

function Install-PowerShellYamlIfMissing {
<#
.SYNOPSIS
    Ensure the powershell-yaml module is available to the runner.
.DESCRIPTION
    Test.SequencePlanner.Resolve-CyclePlan reads data/work/project/test/
    test.runner.yml and every sequence file via
    Read-SequenceFile, which imports powershell-yaml on demand.
    pwsh 7 doesn't ship it, so on a freshly-imaged host the planner
    throws -- the inner runner's try/catch then falls back to the
    legacy guestSequence list, which leaves Invoke-GuestOSSequence with an
    empty sequence array and records every guest as "skipped" in
    status.json with no log line. Installing here at host-prep time
    keeps that silent-skip trap out of the cycle.

    Idempotent: returns $true immediately when the module is already
    discoverable on PSModulePath. CurrentUser scope, so no elevation
    is required. -Force suppresses the PSGallery "untrusted repository"
    prompt that would otherwise hang an unattended Enable-TestAutomation
    run.
.OUTPUTS
    [bool] $true when the module is available afterwards (already
    installed or just installed); $false on install failure.
#>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param()
    return Install-YurunaGalleryModuleIfMissing -Name 'powershell-yaml' @PSBoundParameters
}

function Install-PSScriptAnalyzerIfMissing {
<#
.SYNOPSIS
    Ensure the PSScriptAnalyzer module is available to the harness and to
    editor / CI lint flows.
.DESCRIPTION
    PSScriptAnalyzer surfaces rule violations across the harness's
    PowerShell sources (`.ps1` and `.psm1`). pwsh 7 does not ship it,
    so install it once per host (re-runs are no-ops). Installed right
    after powershell-yaml so the "install PowerShell + Yaml support,
    then add PSScriptAnalyzer" ordering is honored on a fresh box.

    Idempotent: returns $true immediately when the module is already
    discoverable on PSModulePath. CurrentUser scope, so no elevation
    is required. -Force suppresses the PSGallery "untrusted repository"
    prompt that would otherwise hang an unattended Enable-TestAutomation
    run.
.OUTPUTS
    [bool] $true when the module is available afterwards (already
    installed or just installed); $false on install failure.
#>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param()
    return Install-YurunaGalleryModuleIfMissing -Name 'PSScriptAnalyzer' @PSBoundParameters
}

function Get-YurunaFrameworkArchiveExcludePath {
    <#
    .SYNOPSIS
        The paths the framework archive leaves out, shared by the host
        service's /yuruna-archive.tar.gz route and the seed renderer's digest
        so both describe the same bytes.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()
    return [string[]]@('dev-only', 'docs')
}

function Export-YurunaGitArchive {
    <#
    .SYNOPSIS
        Write the committed content of one commit as a tar.gz with its origin
        and revision sidecars. Returns @{ Ok; Commit; Error }.
    .DESCRIPTION
        The one construction of a framework or project archive. The host
        service streams what it writes, and Get-YurunaGitArchiveDigest hashes
        it, so a digest seeded into a service VM matches the bytes the host
        later serves for that commit: git archive is deterministic for a commit
        (entries carry the commit time, and gzip runs with -n), and the
        sidecars hold only the commit and the public origin URL.
    .PARAMETER Commit
        A 40-character commit id, or empty for the checkout's HEAD.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$RepoDir,
        [AllowEmptyString()][string]$Commit = '',
        [string[]]$ExcludePath = @(),
        [Parameter(Mandatory)][string]$OutFile
    )
    if (-not $Commit) {
        $head = & git -C $RepoDir rev-parse HEAD 2>$null
        $Commit = if ($LASTEXITCODE -eq 0) { ([string]$head).Trim() } else { '' }
    }
    if ($Commit -cnotmatch '^[0-9a-f]{40}$') { return @{ Ok = $false; Commit = ''; Error = 'no commit to archive' } }
    & git -C $RepoDir cat-file -e "$Commit^{commit}" 2>$null
    if ($LASTEXITCODE -ne 0) { return @{ Ok = $false; Commit = $Commit; Error = "commit $Commit is not in $RepoDir" } }
    if (-not $PSCmdlet.ShouldProcess($OutFile, "Write the archive of $Commit")) { return @{ Ok = $false; Commit = $Commit; Error = 'declined' } }
    $sidecars = [ordered]@{}
    $originUrl = & git -C $RepoDir config --get remote.origin.url 2>$null
    if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($originUrl)) {
        $publicOrigin = (Resolve-GitRemoteLink -Url ([string]$originUrl)).Url
        if ($publicOrigin) { $sidecars['.yuruna-origin'] = $publicOrigin }
    }
    $sidecars['.yuruna-revision'] = $Commit
    $sidecarDir = Join-Path ([IO.Path]::GetTempPath()) ('yuruna-archive-' + [Guid]::NewGuid().ToString('N'))
    try {
        $null = New-Item -ItemType Directory -Path $sidecarDir -Force
        $archiveArgs = @('-C', $RepoDir, 'archive', '--format=tar.gz')
        foreach ($name in @($sidecars.Keys)) {
            $file = Join-Path $sidecarDir $name
            [IO.File]::WriteAllText($file, [string]$sidecars[$name])
            $archiveArgs += ('--add-file=' + $file)
        }
        $archiveArgs += @('-o', $OutFile, $Commit)
        if ($ExcludePath.Count) {
            $archiveArgs += @('--', '.')
            foreach ($excluded in $ExcludePath) { $archiveArgs += (':(exclude)' + $excluded) }
        }
        & git @archiveArgs 2>$null
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $OutFile)) { return @{ Ok = $false; Commit = $Commit; Error = 'git archive failed' } }
        return @{ Ok = $true; Commit = $Commit; Error = '' }
    } finally {
        Remove-Item -LiteralPath $sidecarDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Get-YurunaGitArchiveDigest {
    <#
    .SYNOPSIS
        Lowercase SHA-256 of the archive Export-YurunaGitArchive writes for a
        commit, or '' when it cannot be built.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$RepoDir,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Commit,
        [string[]]$ExcludePath = @()
    )
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('yuruna-archive-' + [Guid]::NewGuid().ToString('N') + '.tar.gz')
    try {
        $made = Export-YurunaGitArchive -RepoDir $RepoDir -Commit $Commit -ExcludePath $ExcludePath -OutFile $tmp -Confirm:$false
        if (-not $made.Ok) { Write-Verbose "framework archive digest: $($made.Error)"; return '' }
        return (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash.ToLowerInvariant()
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

Export-ModuleMember -Function Get-YurunaFrameworkArchiveExcludePath, Export-YurunaGitArchive, Get-YurunaGitArchiveDigest, Get-GitMirrorRepository, Get-GitMirrorVerificationKey, Resolve-GitSourceSelection, Test-GitSourceSelection, Test-GitMirrorReceipt, Invoke-GitPull, Invoke-GitRepositoryUpdate, Resolve-GitRingRevision, Get-GitRepositoryUpdateTarget, Get-LastGitUpdateFailure, Get-GitUpstreamStatus, Get-GitUnmergedPath, Test-GitWorktreeMerged, Get-CurrentGitCommit, Get-FileLockingProcess, Update-ProjectClone, Restore-ProjectCloneSwap, Get-ProjectCloneHealth, Remove-ProjectCloneDirectory, Resolve-GitRepositoryWebUrl, Resolve-GitRemoteLink, Get-ProjectGitCommitReference, Get-GitRepositoryName, Test-GitRemoteAccess, Get-HostRepositoryAccess, Install-PowerShellYamlIfMissing, Install-PSScriptAnalyzerIfMissing, Test-GitRemoteAuthFailure, Get-GitFirstOutputLine, Get-GitAuthRefreshRemedy, Write-GitAuthRefreshBanner, Invoke-GitNetworkCommand, Get-YurunaGitCredentialArg, Get-GitHubCliCredentialArgument, Get-YurunaGitAuthAttemptList
