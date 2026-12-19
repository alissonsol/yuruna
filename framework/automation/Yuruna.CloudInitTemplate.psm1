<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4234ea6a-ddae-4da7-be02-26d47d418045
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna cloud-init template overlay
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

Import-Module (Join-Path $PSScriptRoot 'Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Yuruna.Common.psm1') -DisableNameChecking


# Get-YurunaGitHubSource: which repository/commit this host serves, and the token
# that opens it. New-CloudInitUserData bakes those into every guest seed.
Import-Module (Join-Path $PSScriptRoot 'Yuruna.GitHubSource.psm1') -Force -DisableNameChecking

<#
.SYNOPSIS
    Merge a shared cloud-init user-data base file with a per-host overlay.
.DESCRIPTION
    Three host platforms (Hyper-V, KVM, UTM) otherwise need three
    near-identical autoinstall user-data files per guest, which drift
    whenever a fix lands in one copy and not the others. This module
    shares one base file across hosts and applies a per-host overlay at
    New-YurunaVM time.

    The substitution is line-based (not YAML deep-merge) so comments and
    indentation -- which the autoinstall installer relies on for readability
    when uploading via error-commands -- survive a round-trip. The base
    file embeds anchor lines that are YAML comments, so the base file
    itself remains a valid cloud-init template (it round-trips through a
    YAML parser, ignoring the anchor comments) and CI can syntax-check it
    in isolation.

    Anchor contract: each anchor line in the base file looks like
    `# === YURUNA_OVERLAY_<NAME> ===` (case-sensitive ASCII). The overlay
    file uses the same line format as section headers; the lines between
    one header and the next (or end-of-file) are the substitution payload
    for that anchor. An empty payload deletes the anchor line outright.
    Anchors not represented in the overlay are a hard error -- a silent
    miss would let a removed anchor leak the literal marker into the
    final user-data and confuse cloud-init.
#>


function Read-OverlaySection {
    <#
    .SYNOPSIS
        Parse an overlay file into an ordered hashtable of anchor name -> lines.
    .OUTPUTS
        [System.Collections.Specialized.OrderedDictionary]
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'Section is a kind of object (overlay-section dict); the parsed result is one dict, not a collection.')]
    param(
        [Parameter(Mandatory)][string]$OverlayPath
    )
    if (-not (Test-Path -LiteralPath $OverlayPath)) {
        throw (Format-YurunaOperatorMessage -Key 'automation.operator_8b8f2d24872ecf9a' -Arguments @{ overlayPath = "$OverlayPath" })
    }
    $sections   = [ordered]@{}
    $currentKey = $null
    $current    = New-Object System.Collections.Generic.List[string]
    foreach ($line in (Get-Content -LiteralPath $OverlayPath)) {
        if ($line -match '^\s*#\s*===\s*YURUNA_OVERLAY_([A-Z0-9_]+)\s*===\s*$') {
            if ($null -ne $currentKey) {
                $sections[$currentKey] = $current.ToArray()
            }
            $currentKey = $Matches[1]
            # A repeated header would silently overwrite the earlier payload (and the merge-time
            # consumed/orphan validation cannot see the loss); fail loudly instead.
            if ($sections.Contains($currentKey)) {
                throw (Format-YurunaOperatorMessage -Key 'automation.operator_607a7ca5cfe89be1' -Arguments @{ currentKey = "$currentKey"; overlayPath = "${OverlayPath}" })
            }
            $current    = New-Object System.Collections.Generic.List[string]
            continue
        }
        if ($null -ne $currentKey) {
            $current.Add($line)
        }
    }
    if ($null -ne $currentKey) {
        $sections[$currentKey] = $current.ToArray()
    }
    return $sections
}

function Merge-CloudInitUserData {
    <#
    .SYNOPSIS
        Render a cloud-init user-data file from a shared base + per-host overlay.
    .DESCRIPTION
        Walks the base file line by line. Each line matching the anchor
        pattern is replaced with the corresponding section from the
        overlay file. All other lines pass through unchanged.
    .PARAMETER BasePath
        Absolute path to the shared base user-data template.
    .PARAMETER OverlayPath
        Absolute path to the per-host overlay file.
    .PARAMETER OutputPath
        Optional. When set, write the merged result here (UTF-8 without
        BOM, LF line endings -- cloud-init parses LF reliably across
        UTM/KVM/Hyper-V seed mounts).
    .OUTPUTS
        [string] The merged user-data content. When -OutputPath is set,
        the same string is also written to disk.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'ShouldProcess gates the on-disk write; the in-memory merge is side-effect free and always returns the string.')]
    param(
        [Parameter(Mandatory)][string]$BasePath,
        [Parameter(Mandatory)][string]$OverlayPath,
        [string]$OutputPath
    )
    if (-not (Test-Path -LiteralPath $BasePath)) {
        throw (Format-YurunaOperatorMessage -Key 'automation.operator_54ad31700e7323b1' -Arguments @{ basePath = "$BasePath" })
    }
    $sections     = Read-OverlaySection -OverlayPath $OverlayPath
    $baseLines    = Get-Content -LiteralPath $BasePath
    $result       = New-Object System.Collections.Generic.List[string]
    $anchorRegex  = '^\s*#\s*===\s*YURUNA_OVERLAY_([A-Z0-9_]+)\s*===\s*$'
    $consumed     = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($line in $baseLines) {
        if ($line -match $anchorRegex) {
            $key = $Matches[1]
            if (-not $sections.Contains($key)) {
                throw (Format-YurunaOperatorMessage -Key 'automation.operator_77efb8119a26e1df' -Arguments @{ basePath = "$BasePath"; key = "$key"; overlayPath = "$OverlayPath" })
            }
            foreach ($payloadLine in $sections[$key]) {
                $result.Add($payloadLine)
            }
            [void]$consumed.Add($key)
            continue
        }
        $result.Add($line)
    }
    # Overlay-only keys (defined in the overlay but never referenced by
    # the base) are almost always typos -- catch them at merge time so a
    # silent miss does not ship a guest install that the operator thinks
    # is host-tuned but is actually running on the base.
    $orphan = @($sections.Keys | Where-Object { -not $consumed.Contains($_) })
    if ($orphan.Count -gt 0) {
        throw (Format-YurunaOperatorMessage -Key 'automation.operator_0a82e1007f732858' -Arguments @{ overlayPath = "$OverlayPath"; join = "$($orphan -join ', ')" })
    }
    # Cloud-init reads YAML; LF terminators are universally portable.
    # \r\n is tolerated by cloud-init >= 22 but trips older guests on
    # CR-sensitive shell heredocs in the rendered late-commands.
    $merged = ($result -join "`n") + "`n"
    if ($OutputPath) {
        if ($PSCmdlet.ShouldProcess($OutputPath, 'Write merged cloud-init user-data')) {
            [System.IO.File]::WriteAllText($OutputPath, $merged, [System.Text.UTF8Encoding]::new($false))
        }
    }
    return $merged
}

function Get-YurunaGuestScriptBase64 {
    <#
    .SYNOPSIS
        Read the guest-side shell scripts every cloud-init seed bakes in via
        base64 -- yuruna-retry.sh, yuruna-versions.sh, fetch-and-execute.sh,
        yuruna-fetch-context.sh, yuruna-network.sh, yuruna-host-locate.sh and
        yuruna-nas-credential.sh -- and return them as a hashtable keyed by purpose.
    .DESCRIPTION
        Centralizes the `[Convert]::ToBase64String([File]::ReadAllBytes(...))`
        read otherwise duplicated in every per-guest New-GuestVM.ps1 that
        bakes a cloud-init seed, so the eventual swap to a signed-bundle
        distribution (or another guest-side script) is one edit.
    .PARAMETER RepoRoot
        Absolute path to the repository root. The scripts live under
        $RepoRoot/framework/automation/.
    .OUTPUTS
        [hashtable] @{ RetryLib = '<base64>'; VersionsLib = '<base64>'; FetchAndExecute = '<base64>'; FetchContext = '<base64>'; NetworkLib = '<base64>'; HostLocate = '<base64>' }
        The Windows peer is NOT here: no cloud-init seed installs it, and the
        Windows bootstrap builder (Yuruna.GuestSeed) reads it directly.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$RepoRoot)
    $automationDir = Join-Path $RepoRoot 'framework/automation'
    $retryPath     = Join-Path $automationDir 'yuruna-retry.sh'
    $versionsPath  = Join-Path $automationDir 'yuruna-versions.sh'
    $faePath       = Join-Path $automationDir 'fetch-and-execute.sh'
    $fetchContextPath = Join-Path $automationDir 'yuruna-fetch-context.sh'
    $networkPath   = Join-Path $automationDir 'yuruna-network.sh'
    # Seeded, never fetched -- which is the whole reason it needs no digest of
    # its own the way the retry lib does. This script decides WHERE the guest
    # fetches code from, so it must arrive over the same trusted channel as
    # the seed itself rather than over the network it is meant to repair.
    $locatePath    = Join-Path $automationDir 'yuruna-host-locate.sh'
    # Seeded for the same reason: it fetches the NAS credential, which the seed
    # does not carry, over mutual TLS from the building host.
    $nasCredentialPath = Join-Path $automationDir 'yuruna-nas-credential.sh'
    foreach ($p in @($retryPath, $versionsPath, $faePath, $fetchContextPath, $networkPath, $locatePath, $nasCredentialPath)) {
        if (-not (Test-Path -LiteralPath $p)) {
            throw (Format-YurunaOperatorMessage -Key 'automation.operator_ed6c4bcd982b86b4' -Arguments @{ p = "$p" })
        }
    }
    return @{
        RetryLib        = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($retryPath))
        VersionsLib     = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($versionsPath))
        FetchAndExecute = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($faePath))
        FetchContext    = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($fetchContextPath))
        NetworkLib      = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($networkPath))
        HostLocate      = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($locatePath))
        NasCredential   = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($nasCredentialPath))
    }
}

function Get-CloudInitValueContextViolation {
    <#
    .SYNOPSIS
        The placeholders whose values cannot stand where the template puts them.
    .DESCRIPTION
        Substitution is a literal replace, so a value carries its characters into
        whatever syntax surrounds the token: a quote closes a shell string early,
        a newline starts a new YAML key or shell command, and an unquoted
        KEY=VALUE line in an env file the guest sources runs anything a value
        spells after a space or a metacharacter. Each occurrence is judged by the
        template line around it:
          * a token alone on its line is a caller-built block (the apt proxy
            block is several YAML lines) and is not restricted;
          * every other occurrence refuses control characters;
          * inside single quotes, a single quote;
          * inside a YAML double-quoted value (key: "..."), a double quote or a
            backslash; inside other double quotes (shell or JSON that a shell
            may expand), also $ and a backtick;
          * as the whole value of an unquoted KEY=VALUE line, whitespace and
            the shell metacharacters ; & | < > ( ) $ ` ' ";
          * as the whole value of a YAML key, what makes a plain scalar mean
            something else: a leading indicator character, ": ", " #", or
            surrounding whitespace.
        Comment lines are held only to the control-character rule. The result
        names placeholders, contexts and line numbers, never values, which are
        often secrets.
    .OUTPUTS
        [object[]] of objects with Placeholder, Context, Line and Reason.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][string]$TemplateContent,
        [Parameter(Mandatory)][hashtable]$Replacement
    )
    $violations = [System.Collections.Generic.List[object]]::new()
    $lines = $TemplateContent -split "`r?`n"
    $token = [regex]'\b[A-Z][A-Z0-9_]*_PLACEHOLDER\b'
    for ($n = 0; $n -lt $lines.Count; $n++) {
        $line = $lines[$n]
        foreach ($m in $token.Matches($line)) {
            $name = $m.Value
            if (-not $Replacement.ContainsKey($name) -or $null -eq $Replacement[$name]) { continue }
            $value = [string]$Replacement[$name]
            if ($value.Length -eq 0) { continue }
            $before = $line.Substring(0, $m.Index)
            $after = $line.Substring($m.Index + $m.Length)
            if ($line.Trim() -ceq $name) { continue }
            $reason = ''
            $context = 'inline'
            if ($value -match '[\x00-\x1F\x7F]') {
                $reason = 'a control character (such as a newline)'
            } elseif ($line.TrimStart().StartsWith('#')) {
                $context = 'comment'
            } elseif ((($before.ToCharArray() | Where-Object { $_ -eq "'" }) | Measure-Object).Count % 2 -eq 1) {
                $context = 'single-quoted'
                if ($value.Contains("'")) { $reason = 'a single quote' }
            } elseif ((($before.ToCharArray() | Where-Object { $_ -eq '"' }) | Measure-Object).Count % 2 -eq 1) {
                if ($before -match '^\s*(-\s+)?[A-Za-z_][A-Za-z0-9_.-]*:\s+"[^"]*$') {
                    $context = 'YAML double-quoted'
                    if ($value -match '["\\]') { $reason = 'a double quote or a backslash' }
                } else {
                    $context = 'double-quoted'
                    if ($value -match '["\\$`]') { $reason = 'a double quote, a backslash, $ or a backtick' }
                }
            } elseif ($before -match '^\s*[A-Za-z_][A-Za-z0-9_]*=$' -and $after.Trim().Length -eq 0) {
                $context = 'unquoted KEY=VALUE'
                if ($value -match '[\s;&|<>()$`''"]') { $reason = 'whitespace or a shell metacharacter' }
            } elseif ($before -match '^\s*(-\s+)?[A-Za-z_][A-Za-z0-9_.-]*:\s+$' -and $after.Trim().Length -eq 0) {
                $context = 'YAML value'
                if ($value -ne $value.Trim() -or $value -match '^[-?:,\[\]{}#&*!|>''"%@`]' -or $value.Contains(': ') -or $value.Contains(' #') -or $value.EndsWith(':')) {
                    $reason = 'a leading YAML indicator, ": ", " #", a trailing colon or surrounding whitespace'
                }
            }
            if ($reason) {
                $violations.Add([pscustomobject]@{ Placeholder = $name; Context = $context; Line = $n + 1; Reason = $reason })
            }
        }
    }
    return , $violations.ToArray()
}

function Resolve-CloudInitPlaceholder {
    <#
    .SYNOPSIS
        Substitute every `<NAME>_PLACEHOLDER` token in a cloud-init
        template with the matching value from -Replacement.
    .DESCRIPTION
        Centralizes the placeholder iteration otherwise spelled as a
        600-character `.Replace(...).Replace(...)...` chain in every
        per-guest New-GuestVM.ps1, which buried the placeholder list
        in one line. Pulling the iteration here lets each caller
        spell out the substitution map line-by-line, AND adds an
        unresolved-placeholder safety net: after the substitution, any
        `*_PLACEHOLDER` token left in the result throws -- a typo in
        the base / overlay file or a forgotten entry in the caller's
        -Replacement aborts at New-YurunaVM time instead of failing
        mid-autoinstall when the guest sees a literal placeholder
        string in its environment.
    .PARAMETER TemplateContent
        Merged user-data string (typically the return of
        Merge-CloudInitUserData).
    .PARAMETER Replacement
        Hashtable keyed by placeholder name (`HOSTNAME_PLACEHOLDER`,
        `USERNAME_PLACEHOLDER`, ...) mapping to the string value to
        substitute. $null values are coerced to '' so the caller can
        pass an optional setting without a guard.
    .PARAMETER AllowedUnresolved
        Placeholder names that are intentionally left in the output
        (rare; reserved for templates that bake a placeholder for a
        downstream tool to fill in). The unresolved-placeholder safety
        net ignores tokens in this list.
    .OUTPUTS
        [string] resolved template.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$TemplateContent,
        [Parameter(Mandatory)][hashtable]$Replacement,
        [string[]]$AllowedUnresolved = @()
    )
    $violations = Get-CloudInitValueContextViolation -TemplateContent $TemplateContent -Replacement $Replacement
    if ($violations.Count -gt 0) {
        $first = $violations[0]
        throw (Format-YurunaOperatorMessage -Key 'automation.seed_value_unsafe' -Arguments @{
                placeholder = "$($first.Placeholder)"; context = "$($first.Context)"; line = "$($first.Line)"; reason = "$($first.Reason)"
                count = "$($violations.Count)" })
    }
    $result = $TemplateContent
    # Replace longer placeholder names first. A shorter name that is a tail-substring of a
    # longer one (e.g. PASSWORD_PLACEHOLDER inside YSTASH_NAS_PASSWORD_PLACEHOLDER) would
    # otherwise rewrite the inside of the longer token and silently bake in the wrong value;
    # hashtable key order is unspecified, so the ordering must be made explicit here.
    foreach ($key in ($Replacement.Keys | Sort-Object -Property Length -Descending)) {
        $value = if ($null -eq $Replacement[$key]) { '' } else { [string]$Replacement[$key] }
        $result = $result.Replace([string]$key, $value)
    }
    $remainingTokens = @(
        [regex]::Matches($result, '\b[A-Z][A-Z0-9_]*_PLACEHOLDER\b') |
            ForEach-Object { $_.Value } |
            Sort-Object -Unique
    )
    $unexpected = @($remainingTokens | Where-Object { $AllowedUnresolved -notcontains $_ })
    if ($unexpected.Count -gt 0) {
        throw (Format-YurunaOperatorMessage -Key 'automation.operator_ad9c42ff8e5e7995' -Arguments @{ join = "$($unexpected -join ', ')" })
    }
    return $result
}

function ConvertTo-ProvisionedCatalogHtml {
    <#
    .SYNOPSIS
        Localize marked static guest HTML using the deployment's fixed locale.
    .DESCRIPTION
        Static Squid templates have no application request boundary. Their language
        is fixed when the VM is provisioned; Squid retains ownership of URL macros.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
        Justification = 'The regex evaluator captures the resolved deployment locale.')]
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Content, [Parameter(Mandatory)][string]$RepoRoot,
        [string]$Language = 'auto', [switch]$AllowPseudoLocale)
    if (-not $Content.Contains('data-yuruna-static-locale')) { return $Content }
    Import-Module (Join-Path $RepoRoot 'framework/runner/modules/Test.Catalog.psm1') -DisableNameChecking
    Import-Module (Join-Path $RepoRoot 'framework/runner/modules/Test.Locale.psm1') -DisableNameChecking
    $manifest = (Get-LocaleManifest).Clone()
    if ($AllowPseudoLocale) {
        $declared = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText((Join-Path $RepoRoot 'framework/localization/locale-manifest.json'))) -AsHashtable
        $manifest.Supported = @($manifest.Supported) + @($declared.locales.Keys | Where-Object { $declared.locales[$_].status -eq 'pseudo' })
    }
    $locale = New-LocaleContext -ConfigLanguage $Language -Manifest $manifest
    # A regex closure has its own module scope; retain the imported command.
    $renderCatalogHtml = Get-Command ConvertTo-CatalogHtml -ErrorAction Stop
    return [regex]::Replace($Content, '(?s)<html lang="en" data-yuruna-static-locale>.*?</html>', [Text.RegularExpressions.MatchEvaluator]{
        param($match)
        $html = & $renderCatalogHtml -Html $match.Value -Locale $locale.ResolvedTag
        $html = $html.Replace('<html lang="en" data-yuruna-static-locale>', ('<html lang="' + $locale.ResolvedTag + '" dir="' + $locale.Direction + '">'))
        # Keep a translated newline from escaping the YAML block scalar. HTML
        # collapses prose whitespace; CSS declarations remain intact on one line.
        return [regex]::Replace($html, '\r?\n\s*', ' ')
    }.GetNewClosure())
}

function Get-YurunaSourceDigestManifest {
    <#
    .SYNOPSIS
        "<sha256>  <repo-relative path>" lines, ordinally sorted, for every file
        under -Path that a service build fetches.
    .DESCRIPTION
        A service VM that builds from the host's working tree (/yuruna-repo/) or
        from GitHub checks each fetched file against this list before it
        compiles anything, so neither the LAN nor a stale or substituted file
        reaches a root-owned binary. The working tree is hashed because that is
        what /yuruna-repo/ serves. Go tests, testdata and files above 4 MB are
        left out: no build fetches them.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string[]]$Path
    )
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($rel in $Path) {
        $full = Join-Path $RepoRoot $rel
        $files = if (Test-Path -LiteralPath $full -PathType Leaf) { @(Get-Item -LiteralPath $full) }
                 elseif (Test-Path -LiteralPath $full -PathType Container) { @(Get-ChildItem -LiteralPath $full -Recurse -File) }
                 else { @() }
        foreach ($file in $files) {
            $relative = [System.IO.Path]::GetRelativePath($RepoRoot, $file.FullName) -replace '\\', '/'
            if ($relative -like '*_test.go' -or $relative -match '(^|/)testdata/' -or $file.Length -gt 4MB) { continue }
            $lines.Add(('{0}  {1}' -f (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant(), $relative))
        }
    }
    $sorted = $lines.ToArray()
    [Array]::Sort($sorted, [StringComparer]::Ordinal)
    return (($sorted -join "`n") + "`n")
}

function ConvertTo-CloudInitServiceSeed {
    <#
    .SYNOPSIS
        Set the cloud-init hostname for a service named by its Syzygy host.
    .DESCRIPTION
        The seed's hostname and local-hostname must agree on the guest name.
        Only replace a hostname for the matching service so standalone names
        retain their defaults. The NoCloud instance ID stays stable.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$TemplateContent,
        [Parameter(Mandatory)][string]$VMName
    )
    if (-not (Test-YurunaSyzygyServiceVMName -VMName $VMName)) {
        return $TemplateContent
    }

    $legacyName = $VMName.Substring(0, $VMName.LastIndexOf('-')) + '-service'
    return [regex]::Replace($TemplateContent, "(?m)^(?<key>(?:local-)?hostname): $legacyName(?=\r?$)", ('${key}: ' + $VMName))
}

function New-CloudInitUserData {
    <#
    .SYNOPSIS
        The function merges the common cloud-init user-data with the host overlay.
        It sets the base64 placeholders from the guest scripts in
        $RepoRoot/framework/automation/. It gets the other values from
        -Replacement.
    .DESCRIPTION
        High-level helper every per-guest New-GuestVM.ps1 calls. Wraps
        Merge-CloudInitUserData + Get-YurunaGuestScriptBase64 +
        Resolve-CloudInitPlaceholder so the caller does not have to
        chain them by hand. Caller still owns the per-platform
        $BasePath / $OverlayPath choice and the per-cycle replacement
        values (VMName, Username, password hash, host IP / port, ...).

        The function sets these entries automatically. It uses the guest scripts
        in $RepoRoot/framework/automation/, the environment and the checkout at
        $RepoRoot.
          YURUNA_RETRY_LIB_BASE64_PLACEHOLDER, YURUNA_VERSIONS_BASE64_PLACEHOLDER,
          YURUNA_FAE_BASE64_PLACEHOLDER, YURUNA_FETCH_CONTEXT_BASE64_PLACEHOLDER,
          YURUNA_NETWORK_BASE64_PLACEHOLDER, YURUNA_NAS_CREDENTIAL_BASE64_PLACEHOLDER,
          YURUNA_HOST_LOCATE_BASE64_PLACEHOLDER, YURUNA_HOST_ID_PLACEHOLDER,
          YURUNA_CACHING_PROXY_SERVICE_IP_PLACEHOLDER, YURUNA_GITHUB_REPO_PLACEHOLDER,
          YURUNA_GITHUB_REF_PLACEHOLDER, GH_TOKEN_PLACEHOLDER,
          YURUNA_FRAMEWORK_URL_PLACEHOLDER, YURUNA_PROJECT_URL_PLACEHOLDER,
          YURUNA_GUEST_CHANNEL_KEY_PLACEHOLDER, YURUNA_SERVICE_HOST_NAMES_PLACEHOLDER.
        A caller that passes any of them in -Replacement overrides the
        auto-populated value. That is right only when the caller has a better
        answer than the ambient one -- the service-VM seeds pass a hostID they
        already resolved, and the service hostnames their build plan checked --
        and is otherwise rarely what you want.
    .PARAMETER BasePath
        Absolute path to the shared base user-data template (e.g.
        $RepoRoot/framework/host/vmconfig/ubuntu.server.base.user-data).
    .PARAMETER OverlayPath
        Absolute path to the per-host overlay (e.g. ubuntu.server.hyperv.overlay.yml).
    .PARAMETER RepoRoot
        Absolute path to the repository root. Used to locate the
        guest-side shell scripts under $RepoRoot/framework/automation/.
    .PARAMETER Replacement
        Hashtable keyed by placeholder name. The caller spells out
        every placeholder it cares about; missing tokens (a placeholder
        in the template that the caller forgot) throw via the
        Resolve-CloudInitPlaceholder safety net.
    .PARAMETER ServiceVMName
        Optional. For a matching Syzygy service seed, use this guest name
        as the hostname.
    .PARAMETER AllowedUnresolved
        Placeholder names the template intentionally leaves unresolved for
        a downstream consumer to fill in (e.g. AGGREGATOR_BASE_PLACEHOLDER,
        which the caching-proxy-service guest resolves at boot via sed once its
        DHCP IP is known). Forwarded to Resolve-CloudInitPlaceholder so the
        unresolved-placeholder safety net ignores these tokens.
    .PARAMETER OutputPath
        Optional. When set, also write the resolved user-data to this
        path (UTF-8 without BOM, LF line endings).
    .OUTPUTS
        [string] resolved user-data.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'ShouldProcess gates the optional on-disk write; the in-memory render is side-effect free.')]
    param(
        [Parameter(Mandatory)][string]$BasePath,
        [Parameter(Mandatory)][string]$OverlayPath,
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][hashtable]$Replacement,
        [string[]]$AllowedUnresolved = @(),
        [string]$OutputPath,
        [string]$ServiceVMName
    )
    $merged = Merge-CloudInitUserData -BasePath $BasePath -OverlayPath $OverlayPath
    $b64    = Get-YurunaGuestScriptBase64 -RepoRoot $RepoRoot
    # Clone the caller's hashtable so we do not mutate it; auto-populate
    # the base64 placeholders only when the caller did not supply them.
    $fullReplacement = @{}
    foreach ($key in $Replacement.Keys) { $fullReplacement[$key] = $Replacement[$key] }
    if (-not $fullReplacement.ContainsKey('YURUNA_RETRY_LIB_BASE64_PLACEHOLDER')) {
        $fullReplacement['YURUNA_RETRY_LIB_BASE64_PLACEHOLDER'] = $b64.RetryLib
    }
    if (-not $fullReplacement.ContainsKey('YURUNA_VERSIONS_BASE64_PLACEHOLDER')) {
        $fullReplacement['YURUNA_VERSIONS_BASE64_PLACEHOLDER'] = $b64.VersionsLib
    }
    if (-not $fullReplacement.ContainsKey('YURUNA_FAE_BASE64_PLACEHOLDER')) {
        $fullReplacement['YURUNA_FAE_BASE64_PLACEHOLDER'] = $b64.FetchAndExecute
    }
    if (-not $fullReplacement.ContainsKey('YURUNA_FETCH_CONTEXT_BASE64_PLACEHOLDER')) {
        $fullReplacement['YURUNA_FETCH_CONTEXT_BASE64_PLACEHOLDER'] = $b64.FetchContext
    }
    if (-not $fullReplacement.ContainsKey('YURUNA_NETWORK_BASE64_PLACEHOLDER')) {
        $fullReplacement['YURUNA_NETWORK_BASE64_PLACEHOLDER'] = $b64.NetworkLib
    }
    if (-not $fullReplacement.ContainsKey('YURUNA_HOST_LOCATE_BASE64_PLACEHOLDER')) {
        $fullReplacement['YURUNA_HOST_LOCATE_BASE64_PLACEHOLDER'] = $b64.HostLocate
    }
    if (-not $fullReplacement.ContainsKey('YURUNA_NAS_CREDENTIAL_BASE64_PLACEHOLDER')) {
        $fullReplacement['YURUNA_NAS_CREDENTIAL_BASE64_PLACEHOLDER'] = $b64.NasCredential
    }
    # --- REGION: https://yuruna.link/4220a755-002d
    # See https://yuruna.link/4213a0b3-0009
    if (-not $fullReplacement.ContainsKey('YURUNA_HOST_ID_PLACEHOLDER')) {
        $hostUuid = ''
        if ($env:YURUNA_RUNTIME_DIR) {
            $uuidPath = Join-Path $env:YURUNA_RUNTIME_DIR 'host.uuid'
            if (Test-Path -LiteralPath $uuidPath -PathType Leaf) {
                $hostUuid = ([string](Get-Content -LiteralPath $uuidPath -Raw -ErrorAction SilentlyContinue)).Trim()
            }
        }
        $fullReplacement['YURUNA_HOST_ID_PLACEHOLDER'] = $hostUuid
    }
    if (-not $fullReplacement.ContainsKey('YURUNA_CACHING_PROXY_SERVICE_IP_PLACEHOLDER')) {
        $fullReplacement['YURUNA_CACHING_PROXY_SERVICE_IP_PLACEHOLDER'] = "$($env:YURUNA_CACHING_PROXY_SERVICE_IP)".Trim()
    }
    # The guest's GitHub coordinates: which repository this host is serving, the
    # commit it is at, and the token that opens it when it is private. Resolved
    # here, from $RepoRoot, for the same reason the base64 script bodies are --
    # every New-GuestVM.ps1 needs the identical answer, and a per-caller copy is a
    # per-caller chance to name a different repository than the one the runner
    # types at fetch time. Service seeds also retain this immutable identity for
    # mirror and GitHub fallback when the host service is unavailable.
    $ghSource = Get-YurunaGitHubSource -RepoRoot $RepoRoot
    if (-not $fullReplacement.ContainsKey('YURUNA_GITHUB_REPO_PLACEHOLDER')) {
        $fullReplacement['YURUNA_GITHUB_REPO_PLACEHOLDER'] = $ghSource.Repo
    }
    if (-not $fullReplacement.ContainsKey('YURUNA_GITHUB_REF_PLACEHOLDER')) {
        $fullReplacement['YURUNA_GITHUB_REF_PLACEHOLDER'] = $ghSource.Ref
    }
    if (-not $fullReplacement.ContainsKey('GH_TOKEN_PLACEHOLDER')) {
        $fullReplacement['GH_TOKEN_PLACEHOLDER'] = $ghSource.Token
    }
    if (-not $fullReplacement.ContainsKey('YURUNA_FRAMEWORK_URL_PLACEHOLDER')) {
        $fullReplacement['YURUNA_FRAMEWORK_URL_PLACEHOLDER'] = $ghSource.FrameworkUrl
    }
    if (-not $fullReplacement.ContainsKey('YURUNA_PROJECT_URL_PLACEHOLDER')) {
        $fullReplacement['YURUNA_PROJECT_URL_PLACEHOLDER'] = $ghSource.ProjectUrl
    }
    # A service seed names the commit its framework comes from (YURUNA_GITHUB_REF);
    # the digest of that commit's archive is what the guest checks the host's
    # answer against before it extracts anything.
    if ($merged.Contains('YURUNA_FRAMEWORK_ARCHIVE_SHA256_PLACEHOLDER') -and -not $fullReplacement.ContainsKey('YURUNA_FRAMEWORK_ARCHIVE_SHA256_PLACEHOLDER')) {
        $archiveDigest = ''
        try {
            Import-Module (Join-Path $RepoRoot 'framework/runner/modules/Test.HostGit.psm1') -DisableNameChecking
            $archiveDigest = Get-YurunaGitArchiveDigest -RepoDir $RepoRoot -Commit ([string]$fullReplacement['YURUNA_GITHUB_REF_PLACEHOLDER']) -ExcludePath (Get-YurunaFrameworkArchiveExcludePath)
        } catch { Write-Verbose "framework archive digest: $($_.Exception.Message)" }
        $fullReplacement['YURUNA_FRAMEWORK_ARCHIVE_SHA256_PLACEHOLDER'] = $archiveDigest
    }
    # The fingerprint of the proxy CA this guest trusts, from the CA the builder
    # seeds (the proxy's own bump CA, or the proxy CA a guest is given) or, for a
    # seed that carries none, the CA this host has pinned for its proxy. The
    # guest's CA self-heal installs only a certificate that matches it.
    if ($merged.Contains('YURUNA_CA_SHA256_PLACEHOLDER') -and -not $fullReplacement.ContainsKey('YURUNA_CA_SHA256_PLACEHOLDER')) {
        $caSha = ''
        try {
            Import-Module (Join-Path $RepoRoot 'framework/runner/modules/Test.CachingProxy.psm1') -DisableNameChecking -WarningAction SilentlyContinue
            $caB64 = [string]$fullReplacement['YURUNA_BUMP_CA_CERT_BASE64_PLACEHOLDER']
            if (-not $caB64) { $caB64 = [string]$fullReplacement['CA_CERT_BASE64_PLACEHOLDER'] }
            if (-not $caB64) { $caB64 = [string]$fullReplacement['YURUNA_CACHE_CA_CERT_BASE64_PLACEHOLDER'] }
            $cacheIP = [string]$fullReplacement['YURUNA_CACHING_PROXY_SERVICE_IP_PLACEHOLDER']
            if (-not $caB64 -and $cacheIP) {
                $urlHost = if ($cacheIP.Contains(':')) { "[$cacheIP]" } else { $cacheIP }
                $caB64 = (Get-CachingProxyServiceCACertBase64 -CacheCAUrl "http://$urlHost/yuruna-squid-ca.crt" -CacheHost $cacheIP -MaxAttempts 2).CaCertBase64
            }
            if ($caB64) { $caSha = Get-YurunaCertificateSha256 -Pem ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($caB64))) }
        } catch { Write-Verbose "proxy CA fingerprint: $($_.Exception.Message)" }
        $fullReplacement['YURUNA_CA_SHA256_PLACEHOLDER'] = $caSha
    }
    # The host's guest-channel key, created on first use: a guest built from this
    # seed accepts a host service only when it proves the key.
    if ($merged.Contains('YURUNA_GUEST_CHANNEL_KEY_PLACEHOLDER') -and -not $fullReplacement.ContainsKey('YURUNA_GUEST_CHANNEL_KEY_PLACEHOLDER')) {
        $channelKey = ''
        try {
            $channelKey = Get-YurunaGuestChannelKey -Create -Confirm:$false
        } catch { Write-Verbose "guest-channel key: $($_.Exception.Message)" }
        $fullReplacement['YURUNA_GUEST_CHANNEL_KEY_PLACEHOLDER'] = $channelKey
    }
    # The names a service VM answers to besides its addresses, hostname and
    # localhost, from this host's configuration. The service builders read them
    # in their build plan and pass them in, so an entry that is neither a name
    # nor an address refuses the build before a Start tears anything down. This
    # fills them for any other caller, and is not caught: the same entry refuses
    # that render.
    if ($merged.Contains('YURUNA_SERVICE_HOST_NAMES_PLACEHOLDER') -and -not $fullReplacement.ContainsKey('YURUNA_SERVICE_HOST_NAMES_PLACEHOLDER')) {
        if (-not (Get-Command Get-ServiceHostnameSeed -ErrorAction SilentlyContinue)) {
            Import-Module (Join-Path $RepoRoot 'framework/runner/modules/Test.ExtensionService.psm1') -DisableNameChecking -Verbose:$false
        }
        $fullReplacement['YURUNA_SERVICE_HOST_NAMES_PLACEHOLDER'] = Get-ServiceHostnameSeed -RepoRoot $RepoRoot
    }
    # The caching proxy compiles Go sources it fetches file by file.
    if ($merged.Contains('YURUNA_SOURCE_MANIFEST_BASE64_PLACEHOLDER') -and -not $fullReplacement.ContainsKey('YURUNA_SOURCE_MANIFEST_BASE64_PLACEHOLDER')) {
        $manifest = Get-YurunaSourceDigestManifest -RepoRoot $RepoRoot -Path @('VERSION', 'framework/runner/extension/extension-sdk',
            'framework/runner/extension/pool-aggregator-service', 'framework/runner/extension/caching-proxy-parser-service', 'framework/runner/extension/caching-proxy-service')
        $fullReplacement['YURUNA_SOURCE_MANIFEST_BASE64_PLACEHOLDER'] = [Convert]::ToBase64String([System.Text.UTF8Encoding]::new($false).GetBytes($manifest))
    }
    $resolved = Resolve-CloudInitPlaceholder -TemplateContent $merged -Replacement $fullReplacement -AllowedUnresolved $AllowedUnresolved
    if ($ServiceVMName) {
        $resolved = ConvertTo-CloudInitServiceSeed -TemplateContent $resolved -VMName $ServiceVMName
    }
    if ($resolved.Contains('data-yuruna-static-locale')) {
        $resolved = ConvertTo-ProvisionedCatalogHtml -Content $resolved -RepoRoot $RepoRoot `
            -Language ([string]$fullReplacement['YURUNA_LANGUAGE_PLACEHOLDER']) `
            -AllowPseudoLocale:($fullReplacement['YURUNA_ALLOW_PSEUDO_LOCALE_PLACEHOLDER'] -eq 'true')
    }
    if ($OutputPath) {
        if ($PSCmdlet.ShouldProcess($OutputPath, 'Write resolved cloud-init user-data')) {
            [System.IO.File]::WriteAllText($OutputPath, $resolved, [System.Text.UTF8Encoding]::new($false))
        }
    }
    return $resolved
}

Export-ModuleMember -Function ConvertTo-ProvisionedCatalogHtml, Merge-CloudInitUserData, Read-OverlaySection, Get-YurunaGuestScriptBase64, Get-YurunaSourceDigestManifest, Resolve-CloudInitPlaceholder, ConvertTo-CloudInitServiceSeed, New-CloudInitUserData
