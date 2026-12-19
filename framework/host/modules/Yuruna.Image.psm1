<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42b38afa-a30f-4806-9948-a381706b1765
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna image checksum download integrity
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
    General image-download integrity gateway. Generalizes the warn-only
    SHA-256 verification pattern Yuruna.UbuntuImage.psm1 ships for the
    Ubuntu live-server ISOs.

.DESCRIPTION
    Single integrity chokepoint for the guest-image sources outside the
    Ubuntu ISO pipeline (Windows, Amazon Linux 2023, caching-proxy-service,
    macOS). Without it those mirrors reach disk unchecked. Keep "the
    publisher lists no hash" apart from "the mirror was unreachable": they
    are different facts. The outcome policy is documented at
    https://yuruna.link/42fa6f45-0035.
#>

# Conventional checksum-file pattern. The cloud-images / releases.ubuntu.com /
# Microsoft Eval Center distributions all publish SHA256SUMS files in the
# `<sha256>  <filename>` shape (two spaces). Override -ChecksumPattern to
# match a different mirror layout.
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Common.psm1') -DisableNameChecking
$script:DefaultChecksumPattern = '^([0-9a-fA-F]{64})\s+\*?{0}\s*$'

# Pin Ubuntu primary signing keys; verify rotations before changing trust.
# See https://yuruna.link/42e220c4-0003
$script:UbuntuImageSignerFingerprint = @(
    '843938DF228D22F7B3742BC0D94AA3F0EFE21092'  # Ubuntu CD Image Automatic Signing Key (2012)
    'D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81'  # UEC Image Automatic Signing Key
)

function ConvertTo-ChecksumText {
    <#
    .SYNOPSIS
        Decode a published checksum body into text a regex can match.
    .DESCRIPTION
        cloud-images.ubuntu.com and releases.ubuntu.com serve SHA256SUMS with
        NO Content-Type header, so Invoke-WebRequest cannot infer text and
        hands `.Content` back as System.Byte[]; a retry wrapper that pipes that
        array unrolls it further into an object[] of individual bytes. Both
        shapes coerce to a string as the space-joined DECIMAL value of every
        byte -- a body no checksum pattern can ever match, which reads
        downstream as "the publisher lists no entry for this file". Decode by
        inspecting the type; never rely on the content-type guess.
    .OUTPUTS
        [string] UTF-8 text with any byte-order mark removed.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Position = 0)][AllowNull()]$Content)
    if ($null -eq $Content) { return '' }
    $text = ''
    if ($Content -is [byte[]]) {
        $text = [System.Text.Encoding]::UTF8.GetString($Content)
    } elseif ($Content -is [string]) {
        $text = $Content
    } elseif ($Content -is [System.Collections.IEnumerable]) {
        $items = @($Content)
        if ($items.Count -gt 0 -and $items[0] -is [byte]) {
            try { $text = [System.Text.Encoding]::UTF8.GetString([byte[]]$items) }
            catch { $text = ($items | ForEach-Object { [string]$_ }) -join "`n" }
        } else {
            $text = ($items | ForEach-Object { [string]$_ }) -join "`n"
        }
    } else {
        $text = [string]$Content
    }
    return $text.TrimStart([char]0xFEFF)
}

function Get-YurunaHttpErrorStatus {
    <#
    .SYNOPSIS
        HTTP status code carried by a failed HTTP request, 0 when unknown.
    .DESCRIPTION
        Invoke-WebRequest raises an exception carrying the .Response to read
        the code from. The squid SSL-bump path does not: it drives HttpClient
        directly and throws a plain message, so there the code survives only in
        the text. Reading both is what keeps a 404 arriving through the cache
        classified as "the mirror does not publish this" instead of blaming the
        network.
    .OUTPUTS
        [int] status code, or 0 when none could be read.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([AllowNull()]$ErrorRecord)
    if (-not $ErrorRecord) { return 0 }
    try {
        $response = $ErrorRecord.Exception.Response
        if ($response -and $response.StatusCode) { return [int]$response.StatusCode }
    } catch { $null = $_ }
    $message = ''
    try { $message = [string]$ErrorRecord.Exception.Message } catch { $message = '' }
    if ($message -match 'HTTP\s+(\d{3})\b') { return [int]$Matches[1] }
    return 0
}

function Get-ChecksumHttpStatus {
    param([AllowNull()]$ErrorRecord)
    Get-YurunaHttpErrorStatus -ErrorRecord $ErrorRecord
}

function Get-PublishedChecksumBody {
    <#
    .SYNOPSIS
        Fetch a published SHA256SUMS-style file to disk once and return its
        decoded text with the outcome classified.
    .DESCRIPTION
        The body lands on DISK rather than arriving through `.Content`, so one
        artifact serves both consumers: the detached-GPG check authenticates
        the exact bytes the hash is then parsed from. Two independent fetches
        leave a window in which the signed body and the parsed body are not the
        same file, which defeats the signature gate.

        Three outcomes, because "the publisher lists no checksum" and "we could
        not reach the publisher" call for different decisions:
          'fetched'     - Body holds the decoded text.
          'absent'      - HTTP 403/404/410; the file genuinely is not published.
          'unreachable' - anything else that survived the retry budget, plus a
                          success that produced no bytes (a captive portal or a
                          truncating proxy answers 200 with nothing).

        The fetch takes the SAME egress as the transfer it verifies: through
        Save-CachedHttpUri when the host driver supplies one. On a host whose
        only route out is the squid cache, a direct request fails every time
        and would masquerade as an unreachable publisher.
    .PARAMETER DestinationPath
        Where the fetched file lands. The caller owns its lifetime so the same
        file can be handed to the signature verifier.
    .OUTPUTS
        [hashtable] State / Body / Path / Status / Detail
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$ChecksumUrl,
        [Parameter(Mandatory)][string]$DestinationPath,
        [int]$TimeoutSeconds = 60,
        [int]$MaxAttempts = 4
    )
    # Invoke-WebRequest reads -TimeoutSec 0 as "wait forever", so a caller that
    # zeroes it out would hang a bring-up on a black-holed mirror rather than
    # falling into the classification below.
    if ($TimeoutSeconds -le 0) { $TimeoutSeconds = 60 }
    $destDir = Split-Path -Parent $DestinationPath
    if ($destDir -and -not (Test-Path -LiteralPath $destDir)) {
        New-Item -ItemType Directory -Path $destDir -Force -ErrorAction Stop | Out-Null
    }
    # Resolve the retry helper by path when no caller has imported it: without
    # it the verification fetch would be strictly less resilient than the
    # multi-hundred-MB transfer it verifies, which does get a retry budget.
    if (-not (Get-Command -Name Invoke-WithYurunaRetry -ErrorAction SilentlyContinue)) {
        $retryModule = [System.IO.Path]::GetFullPath((Join-Path -Path $PSScriptRoot -ChildPath '../../automation/Yuruna.Retry.psm1'))
        if (Test-Path -LiteralPath $retryModule) { Import-Module $retryModule -ErrorAction SilentlyContinue }
    }
    $fetch = {
        Remove-Item -LiteralPath $DestinationPath -Force -ErrorAction SilentlyContinue
        if (Get-Command -Name Save-CachedHttpUri -ErrorAction SilentlyContinue) {
            Save-CachedHttpUri -Uri $ChecksumUrl -OutFile $DestinationPath
        } else {
            Invoke-WebRequest -Uri $ChecksumUrl -OutFile $DestinationPath -TimeoutSec $TimeoutSeconds -ErrorAction Stop
        }
    }.GetNewClosure()
    $fetchError = $null
    if (Get-Command -Name Invoke-WithYurunaRetry -ErrorAction SilentlyContinue) {
        $attempted = Invoke-WithYurunaRetry -Label (Format-YurunaOperatorMessage -Key 'host.operator_c02ee678823c4a0e' -Arguments @{ checksumUrl = "$ChecksumUrl" }) -ScriptBlock $fetch `
            -MaxAttempts $MaxAttempts -InitialDelaySeconds 5 -MaxDelaySeconds 20 `
            -ShouldRetry {
                param($info)
                # 403/404/410 is the publisher's answer, not a fault: spending
                # the whole backoff budget on it only delays the same result.
                return -not ((Get-ChecksumHttpStatus -ErrorRecord $info.Error) -in 403, 404, 410)
            }
        if (-not $attempted.Success) { $fetchError = $attempted.LastError }
    } else {
        try { & $fetch } catch { $fetchError = $_ }
    }
    if ($fetchError) {
        $status = Get-ChecksumHttpStatus -ErrorRecord $fetchError
        $state  = if ($status -in 403, 404, 410) { 'absent' } else { 'unreachable' }
        Remove-Item -LiteralPath $DestinationPath -Force -ErrorAction SilentlyContinue
        return @{ State = $state; Body = ''; Path = $null; Status = $status; Detail = $fetchError.Exception.Message }
    }
    if (-not (Test-Path -LiteralPath $DestinationPath)) {
        return @{ State = 'unreachable'; Body = ''; Path = $null; Status = 0; Detail = (Format-YurunaOperatorMessage -Key 'host.operator_783644813e40d771' -Arguments @{ destinationPath = "$DestinationPath" }) }
    }
    $body = ConvertTo-ChecksumText -Content ([System.IO.File]::ReadAllBytes($DestinationPath))
    if (-not $body.Trim()) {
        return @{ State = 'unreachable'; Body = ''; Path = $null; Status = 0; Detail = (Format-YurunaOperatorMessage -Key 'host.operator_b9a5e1224438d1d2') }
    }
    return @{ State = 'fetched'; Body = $body; Path = $DestinationPath; Status = 0; Detail = '' }
}

function Get-ImageChecksumLine {
    <#
    .SYNOPSIS
        Pull the SHA-256 line for a target filename out of a published
        checksum file, classified as found / absent / unreachable.
    .DESCRIPTION
        Three outcomes rather than "the hash, or $null". A publisher that lists
        no entry and a publisher we could not reach are different facts;
        collapsing both into one $null makes a failed lookup print as the
        publisher's doing and passes the download through unverified.
    .PARAMETER ChecksumUrl
        URL of the SHA256SUMS-style file. Still required when -ChecksumBody
        supplies the content, so messages stay attributable to a source.
    .PARAMETER TargetFileName
        Filename to match. Embedded into the regex as a literal.
    .PARAMETER Pattern
        Regex with the literal token {0} marking where the escaped
        filename goes. {0} is substituted literally (NOT via -f), so
        regex quantifiers like {64} in the pattern are safe. Default
        works for the cloud-images / Ubuntu releases layout.
    .PARAMETER ChecksumBody
        Already-fetched body, raw bytes or text. Supplying it skips the fetch,
        which is how a caller that also needs the artifact for a signature
        check keeps both consumers on one download.
    .OUTPUTS
        [hashtable] State ('found' | 'absent' | 'unreachable') / Hash / Status / Detail
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$ChecksumUrl,
        [Parameter(Mandatory)][string]$TargetFileName,
        [string]$Pattern = $script:DefaultChecksumPattern,
        [AllowNull()]$ChecksumBody,
        [int]$TimeoutSeconds = 60
    )
    $body = ''
    if ($PSBoundParameters.ContainsKey('ChecksumBody')) {
        $body = ConvertTo-ChecksumText -Content $ChecksumBody
    } else {
        $work = Join-Path ([System.IO.Path]::GetTempPath()) ('yuruna-sums-' + [Guid]::NewGuid().ToString('N'))
        try {
            $fetched = Get-PublishedChecksumBody -ChecksumUrl $ChecksumUrl -DestinationPath (Join-Path $work 'SHA256SUMS') -TimeoutSeconds $TimeoutSeconds
            if ($fetched.State -ne 'fetched') {
                # Warning, not Verbose: runs log at Information, where a failed
                # fetch, a genuinely unpublished checksum and a lookup that
                # simply broke all read the same -- and a verification bypass
                # that says nothing is a bypass nobody notices.
                Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_6d1258b7e215fd7f' -Arguments @{ state = "$($fetched.State)"; checksumUrl = "$ChecksumUrl"; status = "$($fetched.Status)"; detail = "$($fetched.Detail)" })
                return @{ State = $fetched.State; Hash = ''; Status = $fetched.Status; Detail = $fetched.Detail }
            }
            $body = $fetched.Body
        } finally {
            Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    if (-not $body) {
        return @{ State = 'absent'; Hash = ''; Status = 0; Detail = (Format-YurunaOperatorMessage -Key 'host.operator_17f44b8d51c1771c') }
    }
    $escaped = [regex]::Escape($TargetFileName)
    # Substitute the filename token literally, NOT via -f: the pattern
    # carries regex quantifiers like {64}, which the -f operator misreads
    # as format placeholders (throwing "Index ... less than the size of
    # the argument list" and leaving $rx null). .Replace leaves every
    # other brace untouched so the quantifier survives into the regex.
    $rx = [regex]::new($Pattern.Replace('{0}', $escaped), 'Multiline')
    $m = $rx.Match($body)
    if (-not $m.Success) {
        return @{ State = 'absent'; Hash = ''; Status = 0; Detail = (Format-YurunaOperatorMessage -Key 'host.operator_be4294182f94a395' -Arguments @{ targetFileName = "$TargetFileName" }) }
    }
    return @{ State = 'found'; Hash = $m.Groups[1].Value; Status = 0; Detail = '' }
}

function Get-PublishedChecksumSignatureStatus {
    <#
    .SYNOPSIS
        Best-effort detached-GPG authentication of a published SHA256SUMS
        file against a pinned set of signing-key fingerprints.
    .DESCRIPTION
        Authenticates the SHA256SUMS that the hash check trusts. gpg is never
        a hard dependency: a host without gpg or the bundled keyring proceeds
        on the hash alone. Where both are present, a signature that cannot be
        fetched or checked is refused like a wrong one: whoever can make the
        signature unreachable could otherwise switch the check off.

          'unverified'  - gpg or the bundled keyring is absent. The caller
                          proceeds on the hash (with a warning).
          'unavailable' - gpg and the keyring are present, but the detached
                          signature could not be fetched or carried no valid
                          signature. The caller refuses it like 'bad'.
          'bad'         - signature present + key available but BAD, or a good
                          signature from a key OUTSIDE the pinned set (tamper).
          'good'        - a valid signature from a pinned key.

        The pinned public keys are imported from a repo-bundled keyring into a
        throwaway homedir (offline; no dirmngr/keyserver, which is unreliable
        under a custom --homedir on Windows). The pinned FINGERPRINT set is the
        trust anchor: a signature counts as 'good' only when VALIDSIG names one
        of the pinned fingerprints, so swapping the bundled key file alone
        cannot pass verification.
    .PARAMETER ChecksumFilePath
        Local copy of the SHA256SUMS the caller already fetched. Supplying it
        binds the signature and the parsed hash to ONE artifact; without it this
        function fetches its own copy and the two consumers can end up
        authenticating and parsing different bytes.
    .OUTPUTS
        [string] 'good' | 'bad' | 'unavailable' | 'unverified'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$ChecksumUrl,
        [string]$ChecksumFilePath,
        [string]$SignatureUrl,
        [string[]]$AllowedFingerprint = $script:UbuntuImageSignerFingerprint,
        [string]$KeyringPath = (Join-Path $PSScriptRoot 'keys/ubuntu-image-signing-keys.asc')
    )
    $gpgCmd = Get-Command gpg -ErrorAction SilentlyContinue
    if (-not $gpgCmd) { return 'unverified' }
    if (-not (Test-Path -LiteralPath $KeyringPath)) { return 'unverified' }
    if (-not $SignatureUrl) { $SignatureUrl = "$ChecksumUrl.gpg" }
    $allow = @($AllowedFingerprint | ForEach-Object { ($_ -replace '\s', '').ToUpperInvariant() })
    if ($allow.Count -eq 0) { return 'unverified' }

    $work = Join-Path ([System.IO.Path]::GetTempPath()) ('yuruna-gpg-' + [Guid]::NewGuid().ToString('N'))
    $sumsFile = Join-Path $work 'SHA256SUMS'
    $sigFile  = Join-Path $work 'SHA256SUMS.gpg'
    try {
        New-Item -ItemType Directory -Path $work -Force -ErrorAction Stop | Out-Null
        try {
            # Copy rather than verify in place: gpg is handed a path inside the
            # throwaway homedir, and the caller's copy stays untouched for the
            # hash parse that follows.
            if ($ChecksumFilePath -and (Test-Path -LiteralPath $ChecksumFilePath)) {
                Copy-Item -LiteralPath $ChecksumFilePath -Destination $sumsFile -Force -ErrorAction Stop
            } else {
                Invoke-WebRequest -Uri $ChecksumUrl -OutFile $sumsFile -ErrorAction Stop
            }
            Invoke-WebRequest -Uri $SignatureUrl -OutFile $sigFile -ErrorAction Stop
        } catch {
            return 'unavailable'
        }
        # Offline import of the bundled pinned public keys: no dirmngr/keyserver,
        # which is unreliable under a custom --homedir on Windows.
        & $gpgCmd.Source --homedir $work --batch --quiet --import $KeyringPath 2>$null
        $status = & $gpgCmd.Source --homedir $work --batch --status-fd 1 --verify $sigFile $sumsFile 2>$null
        if ($status | Where-Object { $_ -match '^\[GNUPG:\] BADSIG ' }) { return 'bad' }
        # VALIDSIG carries the signing-key fpr and (last field) the primary-key
        # fpr; collect every 40-hex token so a subkey signature still matches
        # via its primary, and intersect with the pinned set.
        $validFprs = @($status |
            Where-Object { $_ -match '^\[GNUPG:\] VALIDSIG ' } |
            ForEach-Object { [regex]::Matches($_, '[0-9A-Fa-f]{40}') } |
            ForEach-Object { $_.Value.ToUpperInvariant() })
        if ($validFprs.Count -eq 0) { return 'unavailable' }
        foreach ($f in $allow) { if ($validFprs -contains $f) { return 'good' } }
        return 'bad'
    } catch {
        return 'unavailable'
    } finally {
        # gpg can start keyboxd or gpg-agent for a fresh home; removing the home
        # does not stop them, and their sockets may live outside it.
        $gpgconf = Get-Command gpgconf -ErrorAction SilentlyContinue
        if ($gpgconf) {
            & $gpgconf.Source --homedir $work --kill all 2>$null | Out-Null
            & $gpgconf.Source --homedir $work --remove-socketdir 2>$null | Out-Null
        }
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Write-ImageFailureKind {
    <#
    .SYNOPSIS
        Tell the runner which kind of failure stopped an image download, when
        the host driver that runs the stage records provisioning results.
    .DESCRIPTION
        A download that never arrived and bytes that failed their checksum end
        the stage the same way, and only the first is one a retry can clear.
        The record writer arrives with the host driver's global import of
        Yuruna.HostProvision; without it (a caller with no driver) there is no
        runner to tell, and nothing is written.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('network', 'integrity', 'unsupported', 'tool')][string]$Kind,
        [AllowEmptyString()][string]$Message = '',
        [ValidateSet('agent','transfer','verify')][string]$ImagePhase
    )
    if (Get-Command Write-YurunaProvisionResult -ErrorAction SilentlyContinue) { Write-YurunaProvisionResult @PSBoundParameters }
}

function Invoke-UnverifiedDownloadPolicy {
    <#
    .SYNOPSIS
        Carry out the accept / delete / throw decision for a download that
        could not be hash-verified.
    .DESCRIPTION
        One implementation so the three not-verified outcomes -- no entry in
        the published list, no checksum source at all, and an unreachable
        checksum file -- cannot drift apart as each grows its own switch. The
        caller emits the banner that says WHICH outcome fired; this only
        executes the decision.
    .OUTPUTS
        [bool] $true to keep the file, $false once it has been deleted.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][ValidateSet('WarnAndContinue','WarnAndDelete','Throw')][string]$Policy,
        [Parameter(Mandatory)][string]$DestPath,
        [Parameter(Mandatory)][string]$Reason,
        # The failure kind to record when the policy refuses the file.
        [ValidateSet('network', 'integrity')][string]$Kind = 'integrity'
    )
    if ($Policy -ne 'WarnAndContinue') { Write-ImageFailureKind -Kind $Kind -Message $Reason }
    switch ($Policy) {
        'WarnAndDelete' {
            Remove-Item -LiteralPath $DestPath -Force -ErrorAction SilentlyContinue
            return $false
        }
        'Throw' { throw $Reason }
    }
    return $true
}

function Save-ImageWithChecksum {
    <#
    .SYNOPSIS
        Download an image to disk, optionally verify SHA-256 against a
        publisher checksum source, warn loudly on mismatch (default
        policy: keep the file and continue).
    .PARAMETER SourceUrl
        HTTP(S) URL of the image to download.
    .PARAMETER DestPath
        Local destination path. Parent directory created if absent.
    .PARAMETER ExpectedSha256
        Pre-computed SHA-256 (64 hex chars). Skips ChecksumUrl lookup
        when provided.
    .PARAMETER ChecksumUrl
        URL of a publisher SHA256SUMS file to parse. Only consulted
        when ExpectedSha256 is not provided.
    .PARAMETER ChecksumTargetFileName
        Filename to match inside the SHA256SUMS body. Defaults to
        the basename of SourceUrl.
    .PARAMETER ChecksumPattern
        Regex carrying the literal token {0}, which is replaced by the
        escaped target filename. Defaults to the cloud-images / Ubuntu
        format.
    .PARAMETER OnMismatch
        Policy when computed hash != expected hash:
          - 'WarnAndContinue'  (default) emit banner, return $true
          - 'WarnAndDelete'    emit banner, delete file, return $false
          - 'Throw'            emit banner, throw an exception
    .PARAMETER OnMissingChecksum
        Same three values, for the case where nothing was available to compare
        against: the publisher's list has no line for this file, the file is
        not published at all (HTTP 403/404/410), or the caller supplied no
        checksum source. Opt-in per call site and permissive by default,
        because a mirror that ships no hash is a publisher's choice rather than
        evidence of tampering -- and the no-source branch is the one every
        AL2023 bring-up takes when the release directory lists no sidecar.
    .PARAMETER OnUnreachableChecksum
        Same three values, for a checksum file that could not be fetched at all
        after the retry budget. Distinct from -OnMissingChecksum on purpose: an
        unreachable mirror says nothing about what the publisher ships, and the
        checksum fetch is the request most exposed to a half-built proxy.
    .PARAMETER VerifyUbuntuSignature
        When set and a -ChecksumUrl is used, best-effort authenticate the
        published SHA256SUMS via its detached GPG signature against the pinned
        Ubuntu signing keys (Get-PublishedChecksumSignatureStatus) before trusting
        the hash. A definitively bad/foreign signature is treated like a
        mismatch (subject to -OnMismatch); gpg/keyserver/signature-absent
        degrades to a warning and proceeds on the hash.
    .PARAMETER RetryBudgetSeconds
        Wall-clock budget for retrying a FAILED transfer. These images are
        hundreds of MB and routinely travel through a squid cache provisioned
        minutes earlier, so a mid-stream truncation ("The response ended
        prematurely, with at least N additional bytes expected") is transient,
        not a reason to abort a bring-up. Save-CachedHttpUri keeps the bytes of
        a failed attempt beside the destination (<DestPath>.partial), so a
        retry asks only for the rest; the fallback with no host driver
        (Invoke-WebRequest) restarts from zero. 0 disables retrying.
    .OUTPUTS
        [bool] $true when the download landed successfully (regardless
        of checksum outcome under WarnAndContinue); $false when the
        download itself failed or WarnAndDelete fired.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$SourceUrl,
        [Parameter(Mandatory)][string]$DestPath,
        [string]$ExpectedSha256,
        [string]$ChecksumUrl,
        [string]$ChecksumTargetFileName,
        [string]$ChecksumPattern = $script:DefaultChecksumPattern,
        [ValidateSet('WarnAndContinue','WarnAndDelete','Throw')]
        [string]$OnMismatch = 'WarnAndContinue',
        [ValidateSet('WarnAndContinue','WarnAndDelete','Throw')]
        [string]$OnMissingChecksum = 'WarnAndContinue',
        [ValidateSet('WarnAndContinue','WarnAndDelete','Throw')]
        [string]$OnUnreachableChecksum = 'WarnAndContinue',
        [switch]$VerifyUbuntuSignature,
        [int]$RetryBudgetSeconds = 600
    )
    if (-not $PSCmdlet.ShouldProcess($DestPath, (Format-YurunaOperatorMessage -Key 'host.operator_d3d8465072cfb2bb' -Arguments @{ sourceUrl = "$SourceUrl"; onMismatch = "$OnMismatch" }))) { return $true }
    $destDir = Split-Path -Parent $DestPath
    if ($destDir -and -not (Test-Path -LiteralPath $destDir)) {
        New-Item -ItemType Directory -Path $destDir -Force -ErrorAction Stop | Out-Null
    }
    Write-Information (Format-YurunaOperatorMessage -Key 'host.operator_2e8b800c04e6bb54' -Arguments @{ sourceUrl = "$SourceUrl"; destPath = "$DestPath" }) -InformationAction Continue
    # Every attempt starts from an absent destination, so a truncated file is
    # never mistaken for a complete one; Save-CachedHttpUri resumes from its own
    # partial file, which only a complete transfer renames into place.
    $fetch = {
        Remove-Item -LiteralPath $DestPath -Force -ErrorAction SilentlyContinue
        if (Get-Command -Name Save-CachedHttpUri -ErrorAction SilentlyContinue) {
            Save-CachedHttpUri -Uri $SourceUrl -OutFile $DestPath
        } else {
            Invoke-WebRequest -Uri $SourceUrl -OutFile $DestPath -ErrorAction Stop
        }
    }
    try {
        # Invoke-DownloadWithRetry arrives with the host driver's global import of
        # Yuruna.HostDownload; resolve it by name so a caller that has not loaded a
        # driver still gets the single-attempt behavior rather than an error.
        if ($RetryBudgetSeconds -gt 0 -and (Get-Command -Name Invoke-DownloadWithRetry -ErrorAction SilentlyContinue)) {
            Invoke-DownloadWithRetry -Download $fetch -TimeoutSeconds $RetryBudgetSeconds
        } else {
            & $fetch
        }
    } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_ba3dea3cf3e04883' -Arguments @{ sourceUrl = "$SourceUrl"; message = "$($_.Exception.Message)" })
        Write-ImageFailureKind -Kind network -Message "$SourceUrl : $($_.Exception.Message)"
        Remove-Item -LiteralPath $DestPath -Force -ErrorAction SilentlyContinue
        return $false
    }
    if (-not (Test-Path -LiteralPath $DestPath)) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_90da3eeded93b7ec' -Arguments @{ destPath = "$DestPath" })
        Write-ImageFailureKind -Kind network -Message "$SourceUrl served nothing to $DestPath"
        return $false
    }
    $expected = $ExpectedSha256
    # One fetch of the published checksum file feeds BOTH consumers below: the
    # signature check authenticates the bytes the hash is parsed from. It also
    # runs when the caller already knows the hash but asked for the signature,
    # which is the only way -VerifyUbuntuSignature means anything there.
    if ($ChecksumUrl -and ((-not $expected) -or $VerifyUbuntuSignature)) {
        $sumsWork = Join-Path ([System.IO.Path]::GetTempPath()) ('yuruna-sums-' + [Guid]::NewGuid().ToString('N'))
        try {
            $published = Get-PublishedChecksumBody -ChecksumUrl $ChecksumUrl -DestinationPath (Join-Path $sumsWork 'SHA256SUMS')
            if ($published.State -eq 'unreachable' -and $expected) {
                # A caller that already holds the hash loses only the signature
                # leg here. Routing it through the unreachable policy instead
                # would skip the comparison it explicitly asked for and accept
                # bytes it had everything it needed to reject.
                Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_1194223b2f7c1e7f' -Arguments @{ checksumUrl = "$ChecksumUrl"; detail = "$($published.Detail)" })
            }
            elseif ($published.State -eq 'unreachable') {
                Write-Warning ('=' * 72)
                Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_1547abec17d6db9b')
                Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_674e2bcb8e1b2df3' -Arguments @{ destPath = "$DestPath" })
                Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_3b56c54914ea034a' -Arguments @{ checksumUrl = "$ChecksumUrl" })
                Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_299fa20256a95104' -Arguments @{ detail = "$($published.Detail)" })
                Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_6342d8c95fdb3c13')
                Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_a99dc6eac87b11d7')
                Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_d902ad2cc7a838c6' -Arguments @{ onUnreachableChecksum = "$OnUnreachableChecksum" })
                Write-Warning ('=' * 72)
                return (Invoke-UnverifiedDownloadPolicy -Policy $OnUnreachableChecksum -DestPath $DestPath -Kind network `
                        -Reason "Publisher checksum unreachable at $ChecksumUrl : $($published.Detail)")
            }
            if ($published.State -eq 'fetched' -and $VerifyUbuntuSignature) {
                switch (Get-PublishedChecksumSignatureStatus -ChecksumUrl $ChecksumUrl -ChecksumFilePath $published.Path) {
                    'good'       { Write-Information (Format-YurunaOperatorMessage -Key 'host.operator_c61b131638a59bb2') -InformationAction Continue }
                    'unverified' { Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_f11ac5338e134c99') }
                    { $_ -in @('bad', 'unavailable') } {
                        $unchecked = ($_ -eq 'unavailable')
                        Write-Warning ('=' * 72)
                        if ($unchecked) {
                            Write-Warning (Format-YurunaOperatorMessage -Key 'host.signature_could_not_be_checked')
                            Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_3b56c54914ea034a' -Arguments @{ checksumUrl = "$ChecksumUrl" })
                            Write-Warning (Format-YurunaOperatorMessage -Key 'host.signature_could_not_be_checked_detail')
                        } else {
                            Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_ad8085714f2d476d')
                            Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_3b56c54914ea034a' -Arguments @{ checksumUrl = "$ChecksumUrl" })
                            Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_be2f6115e6fbd1d0')
                            Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_70d3814482fee27f')
                        }
                        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_ee1c5f4b650b2c16' -Arguments @{ onMismatch = "$OnMismatch" })
                        Write-Warning ('=' * 72)
                        # A signature that could not be fetched may come back;
                        # one that is wrong comes back wrong.
                        if ($OnMismatch -ne 'WarnAndContinue') {
                            Write-ImageFailureKind -Kind $(if ($unchecked) { 'network' } else { 'integrity' }) -Message "$ChecksumUrl : signature $_"
                        }
                        switch ($OnMismatch) {
                            'WarnAndContinue' { }
                            'WarnAndDelete'   { Remove-Item -LiteralPath $DestPath -Force -ErrorAction SilentlyContinue; return $false }
                            'Throw'           {
                                $exceptionKey = if ($unchecked) { 'exceptions.host_signature_could_not_be_checked' } else { 'exceptions.host_b0946878b754a138' }
                                throw (Format-YurunaOperatorMessage -Key $exceptionKey -Arguments @{ checksumUrl = "$ChecksumUrl" })
                            }
                        }
                    }
                }
            }
            if (-not $expected) {
                $targetName = if ($ChecksumTargetFileName) { $ChecksumTargetFileName } else { Split-Path -Leaf $SourceUrl }
                $line = Get-ImageChecksumLine -ChecksumUrl $ChecksumUrl -TargetFileName $targetName `
                    -Pattern $ChecksumPattern -ChecksumBody $published.Body
                if ($line.State -eq 'found') {
                    $expected = $line.Hash
                } else {
                    # Report what was actually observed: a 403 from a corporate
                    # proxy and a 404 from the mirror lead to different fixes,
                    # and neither is "the publisher lists no entry".
                    $why = if ($published.Status) { "the publisher answered HTTP $($published.Status)" } else { 'the published list has no line for it' }
                    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_1f06d94e5b3373da' -Arguments @{ targetName = "$targetName"; checksumUrl = "$ChecksumUrl"; why = "$why"; onMissingChecksum = "$OnMissingChecksum" })
                    return (Invoke-UnverifiedDownloadPolicy -Policy $OnMissingChecksum -DestPath $DestPath `
                            -Reason "No checksum entry for '$targetName' at $ChecksumUrl ($why)")
                }
            }
        } finally {
            Remove-Item -LiteralPath $sumsWork -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    if (-not $expected) {
        # No checksum source supplied at all -- the caller opted out of
        # verification rather than a publisher failing to provide one. Kept off
        # the warning stream under the permissive default so a mirror with no
        # sidecar does not add noise to every run, while still routed through
        # the policy so a strict caller can refuse the artifact.
        Write-Verbose "Save-ImageWithChecksum: no checksum source supplied for $DestPath ; policy $OnMissingChecksum."
        if ($OnMissingChecksum -ne 'WarnAndContinue') {
            Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_478b8153c4cd60bf' -Arguments @{ sourceUrl = "$SourceUrl"; onMissingChecksum = "$OnMissingChecksum" })
        }
        return (Invoke-UnverifiedDownloadPolicy -Policy $OnMissingChecksum -DestPath $DestPath `
                -Reason "No checksum source supplied for $DestPath")
    }
    Write-Information (Format-YurunaOperatorMessage -Key 'host.operator_2335b1b944e3bce8') -InformationAction Continue
    $actual = (Get-FileHash -Path $DestPath -Algorithm SHA256).Hash
    if ($actual -ieq $expected) {
        Write-Information (Format-YurunaOperatorMessage -Key 'host.operator_8077179580819d5a' -Arguments @{ actual = "$actual" }) -InformationAction Continue
        return $true
    }
    Write-Warning ('=' * 72)
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_0ae9e0059c4835bf')
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_674e2bcb8e1b2df3' -Arguments @{ destPath = "$DestPath" })
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_cca9aacb594e0955' -Arguments @{ sourceUrl = "$SourceUrl" })
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_ab4a5d9c5e556023' -Arguments @{ expected = "$expected" })
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_579fcb8248f9459d' -Arguments @{ actual = "$actual" })
    if ($ChecksumUrl)   { Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_3b56c54914ea034a' -Arguments @{ checksumUrl = "$ChecksumUrl" }) }
    Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_ee1c5f4b650b2c16' -Arguments @{ onMismatch = "$OnMismatch" })
    Write-Warning ('=' * 72)
    if ($OnMismatch -ne 'WarnAndContinue') { Write-ImageFailureKind -Kind integrity -Message "$SourceUrl : SHA-256 $actual, expected $expected" }
    switch ($OnMismatch) {
        'WarnAndContinue' { return $true }
        'WarnAndDelete'   {
            Remove-Item -LiteralPath $DestPath -Force -ErrorAction SilentlyContinue
            return $false
        }
        'Throw'           { throw (Format-YurunaOperatorMessage -Key 'exceptions.host_df96b1b9a83640ad' -Arguments @{ destPath = "$DestPath"; expected = "$expected"; actual = "$actual" }) }
    }
}

function Get-QemuImgVersion {
    <#
    .SYNOPSIS
        The version one qemu-img binary reports, or $null when it reports none.
    .DESCRIPTION
        Reads the first nonblank line of `--version`: "qemu-img version 11.1.0
        (v11.1.0-...)" from current builds, "qemu-img version 2.3.0, Copyright
        ..." from the old Windows port. A binary that cannot run, or prints no
        version, answers $null rather than throwing.
    .OUTPUTS
        [version] or $null.
    #>
    [CmdletBinding()]
    [OutputType([version])]
    param([Parameter(Mandatory)][string]$Path)
    $line = $null
    try {
        $line = @(& $Path --version 2>$null | ForEach-Object { "$_" } | Where-Object { $_.Trim() }) | Select-Object -First 1
    } catch {
        Write-Verbose "Get-QemuImgVersion: '$Path' did not run: $($_.Exception.Message)"
        return $null
    }
    if ("$line" -match 'version\s+(\d+(?:\.\d+){1,3})') { return [version]$Matches[1] }
    return $null
}

function Get-QemuImgCandidate {
    <#
    .SYNOPSIS
        Every qemu-img this host could run, in preference order.
    .DESCRIPTION
        Windows layout: the QEMU installer's own locations first, because that
        installer registers nothing on PATH, then every qemu-img PATH holds, in
        PATH order. Other packages that ship a qemu-img and DO put it on PATH
        are common there -- the Cloudbase port of qemu-img 2.3.0 is published
        as winget's cloudbase.qemu-img and Chocolatey's qemu-img -- so the PATH
        copy is a candidate to compare, never the answer by position alone.

        Elsewhere only what PATH resolves the name to: on macOS and Linux the
        drivers run qemu-img by name, and a package-manager link that is
        missing or points at an older copy is the installer's to repair, not
        something to work around here.
    .PARAMETER WindowsLayout
        Use the Windows layout. Default: whether this host is Windows.
    .PARAMETER InstallPath
        The QEMU installer's locations. Default: under Program Files and
        Program Files (x86).
    .OUTPUTS
        [string[]] paths, possibly empty.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [bool]$WindowsLayout = [bool]$IsWindows,
        [string[]]$InstallPath = @("$env:ProgramFiles\qemu\qemu-img.exe", "${env:ProgramFiles(x86)}\qemu\qemu-img.exe")
    )
    $found = [System.Collections.Generic.List[string]]::new()
    if (-not $WindowsLayout) {
        $first = Get-Command -Name qemu-img -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($first -and $first.Source) { $found.Add([string]$first.Source) }
        return [string[]]$found.ToArray()
    }
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($path in $InstallPath) {
        if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        if ($seen.Add($path)) { $found.Add($path) }
    }
    foreach ($command in @(Get-Command -Name qemu-img -CommandType Application -All -ErrorAction SilentlyContinue)) {
        if ($command.Source -and $seen.Add([string]$command.Source)) { $found.Add([string]$command.Source) }
    }
    return [string[]]$found.ToArray()
}

function Select-QemuImgCandidate {
    <#
    .SYNOPSIS
        The newest of the given qemu-img copies; on a tie, the earlier one.
    .DESCRIPTION
        Pure. A copy that reports a version beats one that does not; when none
        does, the first is kept, so a binary that runs but prints an unexpected
        banner is still used rather than reported missing.
    .PARAMETER Candidate
        Records with Path and Version ([version] or $null), in preference order.
    .OUTPUTS
        The chosen record, or $null when there is none.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][AllowEmptyCollection()][object[]]$Candidate)
    $best = $null
    foreach ($entry in @($Candidate | Where-Object { $null -ne $_ })) {
        if ($null -eq $best) { $best = $entry; continue }
        if ($null -ne $entry.Version -and ($null -eq $best.Version -or [version]$entry.Version -gt [version]$best.Version)) { $best = $entry }
    }
    return $best
}

function Resolve-QemuImgCommand {
    <#
    .SYNOPSIS
        Path to the qemu-img the harness should run, or $null when none is
        installed.
    .DESCRIPTION
        On Windows the newest of every copy the host carries (see
        Get-QemuImgCandidate). PATH order alone is the wrong rule there: the
        QEMU installer the Windows installer manages never joins PATH, so any
        other qemu-img that does -- typically the Cloudbase 2.3.0 port --
        would win every cloud-image conversion by being on PATH at all.
        Elsewhere what PATH resolves the name to, unchanged.

        Reading each copy's version costs one short process per candidate,
        once per conversion or resize.
    .PARAMETER Detailed
        Return a record instead of the path: Path and Version of the chosen
        copy, every Candidate with its Version, and NamePath/NameVersion for
        the copy a bare `qemu-img` resolves to, so a caller can say when the
        name answers with an older copy than the harness uses.
    .PARAMETER WindowsLayout
        Passed to Get-QemuImgCandidate.
    .PARAMETER InstallPath
        Passed to Get-QemuImgCandidate.
    .OUTPUTS
        [string] (or $null), or with -Detailed a [pscustomobject].
    #>
    [CmdletBinding()]
    [OutputType([string], [pscustomobject])]
    param(
        [switch]$Detailed,
        [bool]$WindowsLayout = [bool]$IsWindows,
        [string[]]$InstallPath
    )
    $candidateArguments = @{ WindowsLayout = $WindowsLayout }
    if ($PSBoundParameters.ContainsKey('InstallPath')) { $candidateArguments.InstallPath = $InstallPath }
    $paths = @(Get-QemuImgCandidate @candidateArguments)
    # Outside the Windows layout there is one candidate and nothing to rank,
    # so its version is read only when the caller asked for the record.
    if (-not $WindowsLayout -and -not $Detailed) {
        if ($paths.Count -gt 0) { return [string]$paths[0] }
        return $null
    }
    $records = @(foreach ($path in $paths) { [pscustomobject]@{ Path = $path; Version = (Get-QemuImgVersion -Path $path) } })
    $chosen = if ($WindowsLayout) { Select-QemuImgCandidate -Candidate $records } else { $records | Select-Object -First 1 }
    if (-not $Detailed) {
        if ($chosen) { return [string]$chosen.Path }
        return $null
    }
    $name = Get-Command -Name qemu-img -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $namePath = if ($name) { [string]$name.Source } else { $null }
    $nameRecord = @($records | Where-Object { $namePath -and $_.Path -eq $namePath }) | Select-Object -First 1
    return [pscustomobject]@{
        PSTypeName  = 'Yuruna.QemuImgResolution'
        Path        = if ($chosen) { [string]$chosen.Path } else { $null }
        Version     = if ($chosen) { $chosen.Version } else { $null }
        Candidate   = [object[]]$records
        NamePath    = $namePath
        NameVersion = if ($nameRecord) { $nameRecord.Version } elseif ($namePath) { Get-QemuImgVersion -Path $namePath } else { $null }
    }
}

function Convert-Qcow2ToVhdx {
    <#
    .SYNOPSIS
        Convert a qcow2/.img cloud image to a dynamic VHDX for Hyper-V and
        resize it, clearing the NTFS sparse flag qemu-img leaves behind.
    .DESCRIPTION
        Hyper-V boots VHDX; the Ubuntu / AL cloud images ship qcow2. qemu-img
        on Windows writes the VHDX through NTFS sparse files, leaving
        FILE_ATTRIBUTE_SPARSE_FILE set so Resize-VHD then fails with
        0xC03A001A ("must not be sparse").
        This clears the flag, then resizes via Resize-VHD with a qemu-img
        fallback. A convert failure, or a resize that fails on both paths,
        removes the partial DestPath and returns $false. Native qemu-img output
        is captured (never emitted) so it cannot pollute the [bool] return.
    .PARAMETER SizeBytes
        Target nominal size. Omit (or pass 0) to convert only and leave the
        VHDX at the cloud image's native capacity -- what a shared base image
        wants, because each consumer grows its OWN copy to the size that VM
        needs. Growing a per-VM copy is safe; a shared base pre-grown to the
        largest consumer would force the smaller ones to SHRINK, which
        Hyper-V refuses while the guest partition still spans the disk.
    .OUTPUTS
        [bool] $true when DestPath is a usable VHDX at the requested size;
        $false when qemu-img is missing or the convert or resize failed.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$DestPath,
        [long]$SizeBytes = 0
    )
    $qemuImg = Resolve-QemuImgCommand
    if (-not $qemuImg) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_2df007db68e91e6d')
        return $false
    }
    Remove-Item -LiteralPath $DestPath -Force -ErrorAction SilentlyContinue
    Write-Information (Format-YurunaOperatorMessage -Key 'host.operator_2362a852e62ea069') -InformationAction Continue
    $convertOut = & $qemuImg convert -f qcow2 -O vhdx -o subformat=dynamic $SourcePath $DestPath 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_2de7d46428ba0823' -Arguments @{ lastExitCode = "$LASTEXITCODE"; convertOut = "$convertOut" })
        Remove-Item -LiteralPath $DestPath -Force -ErrorAction SilentlyContinue
        return $false
    }
    # Clear the NTFS sparse flag qemu-img leaves set, else Resize-VHD fails
    # with 0xC03A001A.
    & fsutil sparse setflag $DestPath 0 2>&1 | Out-Null
    if ($SizeBytes -le 0) {
        Write-Information (Format-YurunaOperatorMessage -Key 'host.operator_37f19dd02679f7aa') -InformationAction Continue
        return $true
    }
    # See https://yuruna.link/42d69dfa-000b
    $sizeGb = [math]::Round($SizeBytes / 1GB)
    Write-Information (Format-YurunaOperatorMessage -Key 'host.operator_2e323024e58e4960' -Arguments @{ sizeGb = "${sizeGb}" }) -InformationAction Continue
    $resized = $false
    try {
        Resize-VHD -Path $DestPath -SizeBytes $SizeBytes -ErrorAction Stop
        $resized = $true
    } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_66927d6a35f745c9' -Arguments @{ message = "$($_.Exception.Message)" })
        $resizeOut = & $qemuImg resize $DestPath "${sizeGb}G" 2>&1
        if ($LASTEXITCODE -eq 0) { $resized = $true } else { Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_5470b2647c701ca1' -Arguments @{ resizeOut = "$resizeOut" }) }
    }
    if (-not $resized) {
        # Both resize paths failed, so the VHDX is only the base cloud-image
        # capacity. Refuse it as success -- a caller that proceeds would
        # provision an undersized disk (a 512 GB cache on a ~4 GB image) -- and
        # remove the stub so a retry cannot adopt it.
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_78f0c0477d8ec1d5')
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_4568dad83d9c1581' -Arguments @{ destPath = "$DestPath"; sizeBytes = "$SizeBytes" })
        Remove-Item -LiteralPath $DestPath -Force -ErrorAction SilentlyContinue
    }
    return $resized
}

# --- REGION: https://yuruna.link/42ec97cd-0014
# One shared cloud image for every extension-service VM; NOT the
# guest.ubuntu.server.26 installer ISO. Bump the codename and the stem together.
$script:UbuntuExtensionImageCodename = 'resolute'
$script:UbuntuExtensionImageStem     = 'ubuntu.extension.26'

function Get-UbuntuExtensionImageBaseName {
    <#
    .SYNOPSIS
        On-disk stem of the shared extension-service base image for a host
        platform, with no file system or hypervisor lookup.
    .DESCRIPTION
        Split out from Get-UbuntuExtensionImageInfo for callers that only need
        the name -- notably the orphan sweeps, which run this before they have
        established that the hypervisor is even usable.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$HostPlatform
    )
    return "host.$HostPlatform.$script:UbuntuExtensionImageStem"
}

function Get-UbuntuExtensionImageInfo {
    <#
    .SYNOPSIS
        Resolve where the shared extension-service base image lives for a host
        platform, and which publisher URL fills it.
    .DESCRIPTION
        Single source of truth for the release codename, the guest
        architecture, the on-disk stem and the artifact format, so the
        service Initialize-GuestImage.ps1 and New-GuestVM.ps1 scripts can never disagree about
        which file they are producing and consuming.
    .PARAMETER HostPlatform
        The name of the platform directory under framework/host/. The base image
        name uses the same value in the pattern "host.<host-platform>.*".
    .OUTPUTS
        [hashtable] HostPlatform, Arch, SourceUrl, ChecksumUrl, DownloadDir,
        BaseImageName, BaseImageFile, OriginFile, Format.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('macos.utm', 'ubuntu.kvm', 'windows.hyper-v')]
        [string]$HostPlatform
    )
    switch ($HostPlatform) {
        'macos.utm' {
            # UTM runs on Apple Silicon via Apple Virtualization / HVF.
            $arch   = 'arm64'
            # See https://yuruna.link/429f3d06-0092
            # Stays qcow2: a raw disk trips the macOS F_PUNCHHOLE 4 KiB-alignment
            # EINVAL under UTM's discard=unmap.
            $format = 'qcow2'
            $dir    = Join-Path $HOME ".yuruna/image/$script:UbuntuExtensionImageStem"
        }
        'ubuntu.kvm' {
            $machine = (& uname -m).Trim()
            switch ($machine) {
                'x86_64'  { $arch = 'amd64' }
                'aarch64' { $arch = 'arm64' }
                default   { throw (Format-YurunaOperatorMessage -Key 'exceptions.host_fec98f88ac3a6a73' -Arguments @{ machine = "$machine" }) }
            }
            # libvirt-qemu boots qcow2 natively; no conversion needed.
            $format = 'qcow2'
            $dir    = Join-Path (Get-YurunaHostDataRoot) "image/$script:UbuntuExtensionImageStem"
        }
        'windows.hyper-v' {
            # OSArchitecture, not $env:PROCESSOR_ARCHITECTURE: an x64 pwsh
            # running under emulation on an ARM64 Windows host reports AMD64 in
            # that variable, which would pick an image the hypervisor cannot
            # boot. Hyper-V has no cross-architecture emulation, so the host's
            # architecture is the guest's.
            $osArch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture
            switch ($osArch) {
                'X64'   { $arch = 'amd64' }
                'Arm64' { $arch = 'arm64' }
                default { throw (Format-YurunaOperatorMessage -Key 'exceptions.host_5fbd4e8bd8efc5cc' -Arguments @{ osArch = "$osArch" }) }
            }
            # Hyper-V boots VHDX, and it expects guest disks under the host's
            # own VirtualHardDiskPath (which the operator may have relocated).
            $format = 'vhdx'
            $dir    = (Get-VMHost -ErrorAction SilentlyContinue).VirtualHardDiskPath
            if (-not $dir) {
                throw (Format-YurunaOperatorMessage -Key 'exceptions.host_9e776665909b3868')
            }
            if (-not (Test-Path -LiteralPath $dir)) {
                throw (Format-YurunaOperatorMessage -Key 'exceptions.host_6a438f8f59faef03' -Arguments @{ dir = "$dir" })
            }
        }
    }
    $codename = $script:UbuntuExtensionImageCodename
    $sourceUrl = "https://cloud-images.ubuntu.com/$codename/current/$codename-server-cloudimg-$arch.img"
    $baseImageName = Get-UbuntuExtensionImageBaseName -HostPlatform $HostPlatform
    return @{
        HostPlatform      = $HostPlatform
        Arch          = $arch
        SourceUrl     = $sourceUrl
        ChecksumUrl   = "$($sourceUrl.Substring(0, $sourceUrl.LastIndexOf('/')))/SHA256SUMS"
        DownloadDir   = $dir
        BaseImageName = $baseImageName
        BaseImageFile = Join-Path $dir "$baseImageName.$format"
        OriginFile    = Join-Path $dir "$baseImageName.txt"
        Format        = $format
    }
}

function Save-UbuntuExtensionImage {
    <#
    .SYNOPSIS
        Download (and on Hyper-V convert) the shared extension-service base
        image described by Get-UbuntuExtensionImageInfo.
    .DESCRIPTION
        Full resolve-skip-download-verify-promote pipeline:
          * a download agent, when one is reachable, answers "you already
            hold the current artifact" or serves verified bytes with the
            origin never contacted
            (https://yuruna.link/42ec97cd-0004)
          * image reuse check on the 4-line sentinel, so the second
            and third service asking for the image cost one HEAD request
          * SHA-256 + pinned-key GPG verification of the publisher checksum
          * previous artifact preserved as <stem>.previous.<ext>
          * sentinel rewritten with the DOWNLOAD size (not the converted
            artifact's), which is what the guard compares next run

        Requires the caller to have imported its host's Yuruna.Host.psm1
        first: Test-DownloadAlreadyCurrent / Write-ImageSentinel arrive
        through that driver's global import of Yuruna.HostDownload, and the
        driver's cache-injecting Save-CachedHttpUri wrapper is what routes
        the download through the squid cache. Resolving them by name here
        rather than importing Yuruna.HostDownload directly is deliberate:
        a module-scope import would shadow that wrapper with the shared
        implementation and silently bypass the cache.
    .PARAMETER MinimumBytes
        Floor for the "did we get an error page instead of an image" check.
    .OUTPUTS
        [bool] $true when BaseImageFile is present and current.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][hashtable]$Image,
        [long]$MinimumBytes = 100MB,
        [switch]$ServiceBootstrap
    )
    foreach ($dependency in @('Test-DownloadAlreadyCurrent', 'Write-ImageSentinel')) {
        if (-not (Get-Command -Name $dependency -ErrorAction SilentlyContinue)) {
            $message = Format-YurunaOperatorMessage -Key 'host.operator_df4ea4bfb57c50d3' -Arguments @{ dependency = "$dependency" }
            Write-ImageFailureKind -Kind tool -Message $message
            Write-Error $message
            return $false
        }
    }

    New-Item -ItemType Directory -Force -Path $Image.DownloadDir | Out-Null

    # PID-suffixed staging names: every extension service resolves to this
    # one artifact, so two service builds running at once would otherwise
    # interleave writes into a single partial file.
    $downloadFile = Join-Path $Image.DownloadDir "$($Image.BaseImageName).downloading.$PID.img"

    # --- REGION: Try the download agent
    # See https://yuruna.link/42ec97cd-0004
    # Ask the agent first. The proxy and agent must be able to validate or
    # refresh their local base disk while bootstrapping without an agent.
    $agentServed       = $false
    $agentSourceUrl    = ''
    $agentLastModified = ''
    $agentProbe = Invoke-DownloadAgentFirst -HostPlatform $Image.HostPlatform -ImageKey 'ubuntu.extension.26' -Arch $Image.Arch -StagingPath $downloadFile -BaseImageFile $Image.BaseImageFile -OriginFile $Image.OriginFile -ServiceBootstrap:$ServiceBootstrap
    $agentBaseUrl = $agentProbe.BaseUrl
    $agentResult = $agentProbe.Result
    if ($agentResult -and $agentResult.outcome -eq 'skipped') {
        $msg = @(
            "Skipping download: the download agent at $agentBaseUrl confirms $($Image.BaseImageFile) is the current ubuntu.extension.26 artifact."
            "  Sentinel: $($Image.OriginFile)"
            "  To force a re-download, delete or rename: $($Image.BaseImageFile)"
        ) -join [Environment]::NewLine
        Write-Information $msg -InformationAction Continue
        return $true
    } elseif ($agentResult -and $agentResult.outcome -eq 'downloaded') {
        $agentServed       = $true
        $agentSourceUrl    = [string]$agentResult.sourceUrl
        $agentLastModified = [string]$agentResult.lastModified
        Write-Information (Format-YurunaOperatorMessage -Key 'host.operator_1050eecd3dbb16e4' -Arguments @{ agentBaseUrl = "$agentBaseUrl"; filename = "$($agentResult.filename)"; downloadFile = "$downloadFile" }) -InformationAction Continue
    } elseif ($agentResult) {
        $detail = if ($agentResult.error) { ": $($agentResult.error)" } else { '' }
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_eacd62147f05f2a6' -Arguments @{ agentBaseUrl = "$agentBaseUrl"; outcome = "$($agentResult.outcome)"; detail = "$detail" })
    }

    if (-not $agentServed) {
        # --- REGION: https://yuruna.link/42ec97cd-0006
        if (Test-DownloadAlreadyCurrent -SourceUrl $Image.SourceUrl -BaseImageFile $Image.BaseImageFile -OriginFile $Image.OriginFile -Verbose:($VerbosePreference -ne 'SilentlyContinue')) {
            $skipLines = @(Get-Content -LiteralPath $Image.OriginFile -ErrorAction SilentlyContinue)
            $msg = @(
                "Skipping download: source URL + size + Last-Modified all match the prior run for $($Image.BaseImageFile)."
                "  Sentinel: $($Image.OriginFile)"
                "    filename     : $($skipLines[0])"
                "    source URL   : $($skipLines[1])"
                "    byte count   : $($skipLines[2])"
                "    last-modified: $($skipLines[3])"
                "  To force a re-download, delete or rename: $($Image.BaseImageFile)"
            ) -join [Environment]::NewLine
            Write-Verbose $msg
            return $true
        }

        # --- REGION: Download the image
        Remove-Item -LiteralPath $downloadFile -Force -ErrorAction SilentlyContinue
        $sourceBaseName = $Image.SourceUrl.Substring($Image.SourceUrl.LastIndexOf('/') + 1)
        $downloaded = Save-ImageWithChecksum `
            -SourceUrl   $Image.SourceUrl `
            -DestPath    $downloadFile `
            -ChecksumUrl $Image.ChecksumUrl `
            -ChecksumTargetFileName $sourceBaseName `
            -OnMismatch  'WarnAndDelete' `
            -VerifyUbuntuSignature `
            -Confirm:$false
        if (-not $downloaded) {
            Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_4880208ccfe2334e' -Arguments @{ sourceUrl = "$($Image.SourceUrl)" })
            return $false
        }
    }
    # Capture the HTTP-download size BEFORE any conversion: the artifact at
    # BaseImageFile is the converted file, not the bytes the guard compares
    # against the publisher's Content-Length next run.
    $downloadedSize = (Get-Item -LiteralPath $downloadFile).Length
    if ($downloadedSize -lt $MinimumBytes) {
        # An error page or a cut transfer, which another attempt can replace.
        $message = Format-YurunaOperatorMessage -Key 'host.operator_9326163f5beaeed4' -Arguments @{ mB = "$([math]::Round($downloadedSize / 1MB, 1))" }
        Write-ImageFailureKind -Kind network -Message $message
        Write-Error $message
        Remove-Item -LiteralPath $downloadFile -Force -ErrorAction SilentlyContinue
        return $false
    }

    # --- REGION: Stage the final artifact
    # Left at the cloud image's native capacity on purpose; each New-GuestVM.ps1
    # grows its own copy (Expand-ExtensionVMDisk) to the size that service needs.
    $stagedFile = Join-Path $Image.DownloadDir "$($Image.BaseImageName).staging.$PID.$($Image.Format)"
    Remove-Item -LiteralPath $stagedFile -Force -ErrorAction SilentlyContinue
    if ($Image.Format -eq 'vhdx') {
        # --- REGION: Convert qcow2 to VHDX
        # Convert-Qcow2ToVhdx owns qemu-img discovery and the NTFS sparse-flag
        # clear, so the Resize-VHD sparse-file fix lives in one place.
        if (-not (Convert-Qcow2ToVhdx -SourcePath $downloadFile -DestPath $stagedFile)) {
            $message = Format-YurunaOperatorMessage -Key 'host.operator_e7460979e261a022'
            Write-ImageFailureKind -Kind tool -Message $message
            Write-Error $message
            Remove-Item -LiteralPath $downloadFile -Force -ErrorAction SilentlyContinue
            return $false
        }
        Remove-Item -LiteralPath $downloadFile -Force -ErrorAction SilentlyContinue
    } else {
        # The cloud image already IS qcow2; the .img extension is the
        # publisher's naming, not a different format.
        Move-Item -LiteralPath $downloadFile -Destination $stagedFile
    }

    # --- REGION: Preserve previous and finalize
    $previousFile = Join-Path $Image.DownloadDir "$($Image.BaseImageName).previous.$($Image.Format)"
    # The sentinel below vouches for the base image, so it follows only a swap
    # that is proven to have put the staged artifact there.
    try {
        $stagedSize = (Get-Item -LiteralPath $stagedFile -ErrorAction Stop).Length
        $keptPrevious = Publish-YurunaBaseImage -DownloadFile $stagedFile -BaseImageFile $Image.BaseImageFile -PreviousFile $previousFile -ExpectedSize $stagedSize -Confirm:$false
    } catch {
        $message = Format-YurunaOperatorMessage -Key 'host.base_image_publish_failed' -Arguments @{ baseImageFile = "$($Image.BaseImageFile)"; message = "$($_.Exception.Message)" }
        Write-ImageFailureKind -Kind tool -Message $message
        Remove-Item -LiteralPath $stagedFile -Force -ErrorAction SilentlyContinue
        Write-Error $message
        return $false
    }
    if ($keptPrevious) {
        Write-Information (Format-YurunaOperatorMessage -Key 'host.operator_05027812540d620c' -Arguments @{ previousFile = "$previousFile" }) -InformationAction Continue
    }

    # --- REGION: https://yuruna.link/42ec97cd-0006
    if ($agentServed) {
        # Describe the bytes that actually landed: the agent reports the origin
        # URL and Last-Modified it downloaded from, and HEAD-ing the origin here
        # would re-touch the server the agent path exists to spare. A URL that
        # ever drifts from Get-UbuntuExtensionImageInfo's fixed one simply makes
        # the next run's guard re-download, which is the safe direction.
        Write-ImageSentinel -SourceUrl $agentSourceUrl -OriginFile $Image.OriginFile -SizeBytes $downloadedSize -LastModified $agentLastModified -Confirm:$false
    } else {
        Write-ImageSentinel -SourceUrl $Image.SourceUrl -OriginFile $Image.OriginFile -SizeBytes $downloadedSize -Confirm:$false
    }
    Write-Information (Format-YurunaOperatorMessage -Key 'host.operator_e3b5217631d5fe3a' -Arguments @{ originFile = "$($Image.OriginFile)" }) -InformationAction Continue
    Write-Information (Format-YurunaOperatorMessage -Key 'host.operator_792874fab1f72f85' -Arguments @{ baseImageFile = "$($Image.BaseImageFile)" }) -InformationAction Continue
    return $true
}

# --- REGION: Expand-ExtensionVMDisk
function Expand-ExtensionVMDisk {
    <#
    .SYNOPSIS
        Grow a per-VM copy of the shared extension-service base image to the
        nominal size that service needs.
    .DESCRIPTION
        The base image stays at the cloud image's native capacity so one
        artifact can serve services with different disk budgets; growth
        happens here, on the copy, before first boot, and cloud-init's
        growpart then expands the root partition into it.

        qcow2 and dynamic VHDX both grow as metadata, so this is fast and
        consumes no additional disk until the guest writes.
    .OUTPUTS
        [bool] $true when the disk reached the requested size.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][long]$SizeBytes,
        [ValidateSet('qcow2', 'vhdx')][string]$Format = 'qcow2'
    )
    $sizeGb = [math]::Round($SizeBytes / 1GB)
    Write-Information (Format-YurunaOperatorMessage -Key 'host.operator_44c647cd2746b1f3' -Arguments @{ format = "$Format"; sizeGb = "${sizeGb}" }) -InformationAction Continue
    if ($Format -eq 'vhdx') {
        # Copying a VHDX can carry the NTFS sparse attribute along, and
        # Resize-VHD refuses a sparse file with 0xC03A001A.
        & fsutil sparse setflag $Path 0 2>&1 | Out-Null
        # See https://yuruna.link/42d69dfa-000b
        try {
            Resize-VHD -Path $Path -SizeBytes $SizeBytes -ErrorAction Stop
            return $true
        } catch {
            Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_66927d6a35f745c9' -Arguments @{ message = "$($_.Exception.Message)" })
        }
    }
    $qemuImg = Resolve-QemuImgCommand
    if (-not $qemuImg) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_a943d79451176edc' -Arguments @{ path = "$Path" })
        return $false
    }
    $resizeArgs = @('resize')
    if ($Format -eq 'qcow2') { $resizeArgs += @('-f', 'qcow2') }
    $resizeOut = & $qemuImg @resizeArgs $Path "${sizeGb}G" 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_5470b2647c701ca1' -Arguments @{ resizeOut = "$resizeOut" })
        return $false
    }
    return $true
}

# --- REGION: Assert-YurunaBaseImage
function Assert-YurunaBaseImage {
    <#
    .SYNOPSIS
        Confirm the base image a New-GuestVM.ps1 is about to clone is on disk,
        fetching it once through the guest's own Initialize-GuestImage.ps1 if it is not.
    .DESCRIPTION
        A New-GuestVM.ps1 needs its base artifact present before it touches the
        hypervisor. Operators reach New-YurunaVM without having run Save-YurunaVMImage often
        enough that refusing outright just costs a round trip, so this makes
        exactly one fetch attempt and rechecks; still missing means the caller
        genuinely cannot proceed.

        The fetch runs in a child pwsh rather than being dot-sourced. A
        Initialize-GuestImage.ps1 that calls exit would otherwise terminate the New-GuestVM.ps1
        that invoked it, and its exit code would be unreadable.

        Failure returns $false instead of throwing. Guests set
        $ErrorActionPreference inconsistently and a module function does not
        see a caller's script-scope value, so a throw here would be a
        terminating error in some guests and a non-terminating one in others.
        Returning a value keeps the exit decision beside the rest of that
        script's failure handling, where its exit code is the one that runs.

        Operator progress goes to the information stream: the success stream
        carries this function's return value, and text written there would be
        collected into it.
    .PARAMETER BaseImageFile
        Full path to each artifact the guest needs present. Most guests pass
        one; a guest that boots from several (an installer ISO plus a driver
        ISO) passes them together, because a single Initialize-GuestImage.ps1 run fetches
        the whole set and checking them one at a time would re-run it per
        missing file. Matched literally -- base image names are fixed stems,
        never patterns, so a bracket in an operator's image directory must not
        be read as a character class.
    .PARAMETER GuestFolder
        Directory holding the guest's Initialize-GuestImage.ps1, i.e. $PSScriptRoot at the
        call site. It cannot be inferred here: $PSScriptRoot inside a module
        resolves to the module's own directory, not the caller's.
    .PARAMETER ArtifactLabel
        Noun for the artifact in operator-facing text. An IPSW restore bundle
        is not a "base image" to whoever is watching the download.
    .PARAMETER ManualHint
        Closing sentence of the not-found message. Guests whose artifact
        cannot be fetched unattended send the operator to the instructions
        Initialize-GuestImage.ps1 prints rather than asking them to just run it again.
    .OUTPUTS
        [bool] $true when the artifact is present and the caller may proceed.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string[]]$BaseImageFile,
        [Parameter(Mandatory)][string]$GuestFolder,
        [string]$ArtifactLabel = 'Base image',
        [string]$ManualHint = 'Run Initialize-GuestImage.ps1 manually.'
    )

    $missing = @($BaseImageFile | Where-Object { -not (Test-Path -LiteralPath $_) })
    if ($missing.Count -eq 0) { return $true }

    $getImageScript = Join-Path $GuestFolder 'Initialize-GuestImage.ps1'
    if (Test-Path -LiteralPath $getImageScript) {
        Write-Information (Format-YurunaOperatorMessage -Key 'host.operator_0a493b2ca3956f0e' -Arguments @{ artifactLabel = "$ArtifactLabel"; join = "$($missing -join ', ')" }) -InformationAction Continue
        Write-Information (Format-YurunaOperatorMessage -Key 'host.operator_89de245b64be3673' -Arguments @{ getImageScript = "$getImageScript" }) -InformationAction Continue
        & pwsh -NoProfile -File $getImageScript | Out-Host
        $getImageExit = $LASTEXITCODE
        if ($getImageExit -ne 0) {
            Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_5d14282cecc17295' -Arguments @{ getImageExit = "$getImageExit" })
            return $false
        }
        $missing = @($BaseImageFile | Where-Object { -not (Test-Path -LiteralPath $_) })
    }

    if ($missing.Count -eq 0) { return $true }

    Write-Error (Format-YurunaOperatorMessage -Key 'host.operator_a234be2018e96095' -Arguments @{ artifactLabel = "$ArtifactLabel"; join = "$($missing -join ', ')"; manualHint = "$ManualHint" })
    return $false
}

# --- REGION: Get-DownloadAgentStorageMode
function Get-DownloadAgentStorageMode {
    <#
    .SYNOPSIS
        Resolve the host's images binding before contacting a download agent.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $root = Join-Path $PSScriptRoot '../../..'
    $configurationModule = Join-Path $root 'framework/automation/Yuruna.Configuration.psm1'
    if (-not (Test-Path -LiteralPath $configurationModule -PathType Leaf)) { return '' }
    try {
        if (-not (Get-Command Get-YurunaConfigContent -ErrorAction SilentlyContinue)) {
            Import-Module $configurationModule -DisableNameChecking -ErrorAction Stop
        }
        $path = Get-YurunaConfigPath -ID test-config -RepoRoot $root
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return '' }
        $config = Get-YurunaConfigContent -ID test-config -RepoRoot $root -Path $path -ThrowOnError
    } catch {
        Write-Verbose "Cannot read the image storage mode: $($_.Exception.Message)"
        return 'unknown'
    }

    $hasLocalBinding = [bool]$config.networkStorage.imageStorageNetworkPath
    $enrolled = $config.pool.enabled -eq $true
    $enrolledMode = if ($enrolled) { [string]$config.downloadAgentService.imageStorageMode }
    # A host can retain its own storage settings after joining another lab.
    # Honor a NAS limit from either binding until its role is clear.
    if ($enrolledMode -ceq 'nas' -or ($hasLocalBinding -and -not $config.networkStorage.labStorageRoot)) { return 'nas' }
    if ($enrolledMode -ceq 'local' -or $hasLocalBinding) { return 'local' }
    if ($enrolled) { return 'unknown' }
    return ''
}

# --- REGION: Invoke-DownloadAgentFirst
function Invoke-DownloadAgentFirst {
    <#
    .SYNOPSIS
        Consult the image agent once, carrying the local download fingerprint.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([string]$HostPlatform, [string]$ImageKey, [string]$Arch, [string]$Variant = 'stable',
        [Parameter(Mandatory)][string]$StagingPath, [string]$BaseImageFile, [string]$OriginFile,
        [string]$ExpectedFilenamePattern, [switch]$ServiceBootstrap)
    $reply = @{ BaseUrl = ''; Result = $null }
    if (-not $HostPlatform -or -not $ImageKey -or
        -not (Get-Command Resolve-DownloadAgentEndpoint -ErrorAction SilentlyContinue) -or
        -not (Get-Command Request-DownloadAgentImage -ErrorAction SilentlyContinue)) { return $reply }
    $mode = if ($ImageKey -cin @('guest.ubuntu.server.24', 'guest.ubuntu.server.26', 'ubuntu.extension.26', 'guest.amazon.linux.2023', 'guest.windows.11', 'virtio-win') -and
        (Get-Command Get-DownloadAgentStorageMode -ErrorAction SilentlyContinue)) { Get-DownloadAgentStorageMode }
    try { $reply.BaseUrl = [string](Resolve-DownloadAgentEndpoint) } catch { Write-Verbose $_.Exception.Message }
    if (-not $reply.BaseUrl) {
        # The VMs needed to bring up the agent can bootstrap before it is reachable.
        if ($mode -and -not $ServiceBootstrap) { Assert-DownloadAgentFallback -Mode $mode -ImageKey $ImageKey }
        return $reply
    }
    $request = @{ BaseUrl = $reply.BaseUrl; HostPlatform = $HostPlatform; ImageKey = $ImageKey; Arch = $Arch;
        Variant = $Variant; StagingPath = $StagingPath; DeadlineSeconds = 7200 }
    if ($ExpectedFilenamePattern) { $request.ExpectedFilenamePattern = $ExpectedFilenamePattern }
    # The image metadata file has a filename and byte count, not a verified
    # SHA-256. Send only that fingerprint; the agent checks its own artifact.
    if ($BaseImageFile -and $OriginFile -and (Test-Path -LiteralPath $BaseImageFile) -and (Test-Path -LiteralPath $OriginFile)) {
        $lines = @(Get-Content -LiteralPath $OriginFile -ErrorAction SilentlyContinue)
        $bytes = 0L
        if ($lines.Count -ge 3 -and [int64]::TryParse($lines[2].Trim(), [ref]$bytes) -and $bytes -gt 0) {
            $request.LocalFilename = $lines[0].Trim()
            $request.LocalByteCount = $bytes
        }
    }
    try {
        $parent = Split-Path -Parent $StagingPath
        if ($parent) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
        Remove-Item -LiteralPath $StagingPath -Force -ErrorAction SilentlyContinue
        $reply.Result = Request-DownloadAgentImage @request
        if ($reply.Result -and $reply.Result.outcome -eq 'downloaded' -and
            [string]::IsNullOrWhiteSpace([string]$reply.Result.sourceUrl)) {
            # Preserve the artifact filename in the local fingerprint even when
            # the agent has no origin URL; no origin probe is needed for its bytes.
            $filename = [Uri]::EscapeDataString([string]$reply.Result.filename)
            $reply.Result.sourceUrl = "agent:$($reply.BaseUrl.TrimEnd('/'))/$filename"
        }
    } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_57234ab9582f912d' -Arguments @{ agentBaseUrl = "$($reply.BaseUrl)"; message = "$($_.Exception.Message)" })
    }
    if ($mode) { Assert-DownloadAgentFallback -Mode $mode -ImageKey $ImageKey -Result $reply.Result }
    return $reply
}

# --- REGION: Assert-DownloadAgentFallback
function Assert-DownloadAgentFallback {
    [CmdletBinding()]
    param([string]$Mode, [string]$ImageKey, [System.Collections.IDictionary]$Result)

    if (-not $Mode -or $Result.outcome -in 'downloaded', 'skipped') { return }
    if ($Mode -eq 'local' -and $Result.imageStorageMode -ne 'nas') { return }
    if ($Mode -eq 'unknown' -and $Result.imageStorageMode -eq 'local') { return }
    if ($ImageKey -eq 'guest.windows.11' -and $Result.unsupported) { return }

    # An origin fallback would open a stream outside the share's admission slots.
    $phase = if ($Result.imagePhase -cin 'agent','transfer','verify') { $Result.imagePhase } else { 'agent' }
    $kind = if ($Result.failureClass -ceq 'source_integrity') { 'integrity' } else { 'network' }
    $message = if ($kind -eq 'integrity') {
        Format-YurunaOperatorMessage -Key 'host.image_integrity' -Arguments @{ phase = $phase }
    } else {
        (Format-YurunaOperatorMessage -Key 'host.shared_images_retry' -Arguments @{
            imageKey = $ImageKey; detail = [string]$Result.error
        }).Trim()
    }
    Write-ImageFailureKind -Kind $kind -Message $message -ImagePhase $phase
    throw $message
}

# --- REGION: Get-WindowsImageMediaMessage
function Get-WindowsImageMediaMessage {
    <#
    .SYNOPSIS
        Give the runner actionable ISO recovery steps without forwarding raw
        resolver output or a short-lived signed URL into the status page.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][ValidateSet('amd64', 'arm64')][string]$Arch,
        [Parameter(Mandatory)][string]$Page,
        [Parameter(Mandatory)][string]$File,
        [string]$ManualFolder = '',
        [string]$ResolverDetail,
        [switch]$Refused
    )
    $label = if ($Arch -eq 'arm64') { 'ARM64' } else { 'x64' }
    $values = @{ arch = $label; page = $Page; file = $File }
    $message = if ($Refused) {
        Format-YurunaOperatorMessage -Key 'host.windows_iso_refused' -Arguments $values
    } else {
        Format-YurunaOperatorMessage -Key 'host.windows_iso_required' -Arguments $values
    }
    # Report a code or exception type, never a third-party exception message.
    if (-not $Refused -and $ResolverDetail -cmatch '^(?:Fido \d{1,3}|[A-Za-z]+Exception)$') {
        $message += ' ' + (Format-YurunaOperatorMessage -Key 'host.windows_iso_resolver_detail' -Arguments @{ detail = $ResolverDetail })
    }
    # Trust only an absolute drop path for this architecture. A resolver's
    # signed link or a folder for different media is never a place to copy to.
    $folder = $ManualFolder.Replace('\', '/').TrimEnd('/')
    if ($folder.StartsWith('/') -and $folder -notmatch '[\p{C}:?#@]|(?:^|/)\.\.(/|$)' -and
        $folder.EndsWith("/guest.windows.11/manual/$Arch.stable", [StringComparison]::Ordinal)) {
        $message += ' ' + (Format-YurunaOperatorMessage -Key 'host.windows_iso_agent_manual_folder' -Arguments @{ folder = $folder }).Trim()
    }
    return $message
}

# --- REGION: Publish-YurunaBaseImage
function Publish-YurunaBaseImage {
    <#
    .SYNOPSIS
        Swap a verified download into place as the base image, keeping the old
        one as the previous image, and prove the swap before the caller writes
        the sentinel that vouches for it.
    .DESCRIPTION
        Check the published size before the caller records the download sentinel.
        Restore the previous image on a failed swap. When available, the
        PID-file lock serializes publishers of the same image.
    .OUTPUTS
        [bool] $true when an earlier base image was kept as the previous image.
    .LINK
        https://yuruna.link/42e220c4-0003
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$DownloadFile,
        [Parameter(Mandatory)][string]$BaseImageFile,
        [Parameter(Mandatory)][string]$PreviousFile,
        [Parameter(Mandatory)][long]$ExpectedSize
    )
    if (-not $PSCmdlet.ShouldProcess($BaseImageFile, (Format-YurunaOperatorMessage -Key 'host.operator_5745d88e0f9ad1e5'))) { return $false }
    $lock = "$BaseImageFile.publish.lock"
    $locked = $false
    if (Get-Command Enter-YurunaPidFileLock -ErrorAction SilentlyContinue) {
        if (-not (Enter-YurunaPidFileLock -Path $lock)) { throw "Another process is publishing $BaseImageFile; its swap was left alone." }
        $locked = $true
    }
    try {
        $hadBase = Test-Path -LiteralPath $BaseImageFile
        if ($hadBase) {
            Remove-Item -LiteralPath $PreviousFile -Force -ErrorAction SilentlyContinue
            Move-Item -LiteralPath $BaseImageFile -Destination $PreviousFile -ErrorAction Stop
        }
        try {
            Move-Item -LiteralPath $DownloadFile -Destination $BaseImageFile -ErrorAction Stop
        } catch {
            if ($hadBase -and -not (Test-Path -LiteralPath $BaseImageFile)) { Move-Item -LiteralPath $PreviousFile -Destination $BaseImageFile -ErrorAction SilentlyContinue }
            throw
        }
        $publishedSize = (Get-Item -LiteralPath $BaseImageFile -ErrorAction Stop).Length
        if ($publishedSize -ne $ExpectedSize) {
            Remove-Item -LiteralPath $BaseImageFile -Force -ErrorAction Stop
            if ($hadBase) { Move-Item -LiteralPath $PreviousFile -Destination $BaseImageFile -ErrorAction SilentlyContinue }
            throw "The published $BaseImageFile held $publishedSize bytes, not the $ExpectedSize downloaded; it was removed and any previous image put back."
        }
        return $hadBase
    } finally {
        if ($locked) { $null = Exit-YurunaPidFileLock -Path $lock }
    }
}

# --- REGION: Exports
Export-ModuleMember -Function Get-YurunaHttpErrorStatus, Invoke-DownloadAgentFirst, Save-ImageWithChecksum, Get-ImageChecksumLine, Get-PublishedChecksumBody, ConvertTo-ChecksumText, `
    Convert-Qcow2ToVhdx, Get-PublishedChecksumSignatureStatus, `
    Resolve-QemuImgCommand, Get-QemuImgVersion, Get-QemuImgCandidate, Select-QemuImgCandidate, Get-UbuntuExtensionImageBaseName, Get-UbuntuExtensionImageInfo, Save-UbuntuExtensionImage, Expand-ExtensionVMDisk, `
    Assert-YurunaBaseImage, Publish-YurunaBaseImage, Get-WindowsImageMediaMessage
