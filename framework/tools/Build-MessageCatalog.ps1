<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42b0f4a9-1c73-4e58-8d61-9a5207ebd3f4
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna globalization catalog compiler generate i18n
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
    Validate the source message catalogs and generate the per-runtime
    artifacts the PowerShell, browser and Go code load at run time.
.DESCRIPTION
    Source catalogs are raw UTF-8 JSON, one file per domain per locale, so a
    translator can read and edit them without a build step and without
    inspecting escape sequences. Nothing loads those files at run time. This
    script is the only thing that reads them, and it emits what each runtime
    actually needs:

      PowerShell  a data file holding one hashtable, loaded once per process
      Browser     a classic script asset that registers its domain on load
      Go          a package with the same table as package-level data

    Messages are emitted PRE-TOKENIZED. A message with arguments becomes an
    alternating list of literal text and argument descriptors, so rendering
    is a walk over that list -- no message grammar is parsed, and no format
    string is scanned, on any call. A literal message stays a plain string,
    which is the common case and costs one lookup.

    The compiler is deterministic: keys are sorted, output uses LF endings
    and a fixed layout, and nothing records a timestamp. Running it twice
    over unchanged sources produces identical bytes, which is what lets
    -Check be a gate rather than a suggestion.

    Two pseudo-locales are generated from en-US and are test-only. The
    expanded one accents and lengthens every letter and brackets the whole
    string, so text that never reached a catalog stands out unbracketed and
    a layout sized to English breaks visibly. The mirrored one marks the
    string right-to-left. Neither is ever shipped.

    A locale the manifest marks planned is validated like any other and
    emits no artifact. A stale sourceHash in a locale that is not supported
    prints a WARN line instead of failing the run, so an English wording edit
    never waits on a draft no reader is served. Every other translation
    problem fails the run whatever the locale's status, including a draft
    that no longer fits an English edit to its placeholders, variants, kind
    or lifecycle.

    Exit codes follow the entry-point contract, so a caller reads the outcome
    from the code and never from the text:
        0  Sources are valid, and the generated artifacts are current (-Check)
           or were brought up to date (-Update), whether or not anything was
           written. The WROTE and REMOVED lines name what changed.
        1  A source is invalid; nothing was compared or written.
        2  Nothing could be compiled: the catalog root, the locale manifest,
           the schema or the catalogs folder is missing, or the run failed
           before it finished.
        3  -Check only: the sources are valid and an artifact is stale or
           orphaned. -Update would rewrite it.

.PARAMETER Check
    Validate and compare against the generated artifacts without writing.
    The default when neither -Check nor -Update is given.
.PARAMETER Update
    Write the generated artifacts.
.PARAMETER Root
    The default is framework/localization/ in this repository.
.PARAMETER Quiet
    Print only failures, warnings and the summary.

.EXAMPLE
    pwsh framework/tools/Build-MessageCatalog.ps1
    Validates the sources and reports any generated artifact that is stale.

.EXAMPLE
    pwsh framework/tools/Build-MessageCatalog.ps1 -Update
    Regenerates every stale artifact and exits 0; the WROTE lines name them.
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseBOMForUnicodeEncodedFile', '',
    Justification = 'Catalog/compiler sources are repository-gated UTF-8 without BOM; PowerShell 7 is required.')]
[CmdletBinding()]
[OutputType([string])]
param(
    [switch]$Check,
    [switch]$Update,
    [string]$Root,
    [switch]$Quiet,
    [Parameter(DontShow)][switch]$ServerCollector
)

# The entries compile in parallel runspaces of one process, and the
# workstation collector stops all of them for every collection: under the
# server collector the shipped catalogs compile in about two thirds of the
# time, on less processor time in total. A process chooses its collector when
# it starts, so a run under the workstation collector hands its arguments to a
# process that starts under the server one. Four heaps bound the memory, and
# no affinity keeps compiles that run at once off each other's processors. The
# caller's environment is put back, for a caller that ran this in its session.
if (-not $ServerCollector -and -not [Runtime.GCSettings]::IsServerGC) {
    $relaunch = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-ServerCollector')
    if ($Check) { $relaunch += '-Check' }
    if ($Update) { $relaunch += '-Update' }
    if ($PSBoundParameters.ContainsKey('Root')) { $relaunch += @('-Root', $Root) }
    if ($Quiet) { $relaunch += '-Quiet' }
    $collector = [ordered]@{ DOTNET_gcServer = '1'; DOTNET_GCHeapCount = '4'; DOTNET_GCNoAffinitize = '1' }
    $saved = @{}
    foreach ($name in $collector.Keys) { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
    try {
        foreach ($name in $collector.Keys) { [Environment]::SetEnvironmentVariable($name, $collector[$name]) }
        & (Get-Process -ID $PID).Path @relaunch
    } finally {
        foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    }
    exit $LASTEXITCODE
}

# An error that stops the run leaves nothing compiled that a caller can trust,
# and must not read as an invalid source (1).
trap {
    Write-Error -ErrorRecord $_ -ErrorAction Continue
    exit 2
}

Import-Module (Join-Path $PSScriptRoot '../runner/modules/Test.LocalizationExchange.psm1') -DisableNameChecking

$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
if (-not $Root) { $Root = Join-Path $RepoRoot 'framework/localization' }
if (-not $Update) { $Check = $true }

$script:Problem = [System.Collections.Generic.List[string]]::new()
$script:Warning = [System.Collections.Generic.List[string]]::new()

# Character-at-a-time PowerShell pipelines dominate large pseudo catalogs.
# Keep the string transformations in one linear scan without changing their
# UTF-16 escaping, protected tokens, or invariant casing contracts.
if (-not ('Yuruna.CatalogTextV1' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections;
using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;
namespace Yuruna {
    public static class CatalogTextV1 {
        public static string QuoteJs(string value, bool asciiOnly) {
            var output = new StringBuilder(value.Length + 2);
            output.Append('\'');
            foreach (char c in value) {
                switch (c) {
                    case '\\': output.Append("\\\\"); break;
                    case '\'': output.Append("\\'"); break;
                    case '\n': output.Append("\\n"); break;
                    case '\r': output.Append("\\r"); break;
                    // Browser catalogs are also inlined into a <script> on the
                    // self-contained pages, where catalog text holding
                    // </script or <!-- would end or derail the script.
                    case '<': output.Append("\\x3c"); break;
                    case '>': output.Append("\\x3e"); break;
                    case '&': output.Append("\\x26"); break;
                    default:
                        if (asciiOnly ? c > 126 : char.IsControl(c) ||
                            c == '\u2028' || c == '\u2029' || char.GetUnicodeCategory(c) == UnicodeCategory.Format) {
                            output.Append("\\u").Append(((int)c).ToString("x4", CultureInfo.InvariantCulture));
                        } else output.Append(c);
                        break;
                }
            }
            return output.Append('\'').ToString();
        }
        public static string Accent(string value, IDictionary map, Regex protectedTokens) {
            var output = new StringBuilder(value.Length);
            for (int i = 0; i < value.Length;) {
                var token = protectedTokens.Match(value, i);
                if (token.Success && token.Index == i) {
                    output.Append(token.Value);
                    i += token.Length;
                    continue;
                }
                string character = value[i++].ToString();
                string lower = character.ToLowerInvariant();
                if (map.Contains(lower)) {
                    string mapped = (string)map[lower];
                    output.Append(character == lower ? mapped : mapped.ToUpperInvariant());
                } else output.Append(character);
            }
            return output.ToString();
        }
    }
}
'@
}

function Add-Problem {
    param([Parameter(Mandatory)][string]$Message)
    $script:Problem.Add($Message)
}

function Add-Warning {
    param([Parameter(Mandatory)][string]$Message)
    $script:Warning.Add($Message)
}

# Every problem is reported before anything is compared or written, so a run
# that fails leaves the generated tree exactly as it found it.
function Exit-OnProblem {
    if ($script:Problem.Count -eq 0) { return }
    foreach ($w in $script:Warning) { Write-Output "WARN  $w" }
    foreach ($p in $script:Problem) { Write-Output "  $p" }
    Write-Output ''
    Write-Output "Catalog validation failed with $($script:Problem.Count) problem(s)."
    exit 1
}

# --- REGION: Validation
# The argument names a message actually uses, in the order they appear.
function Get-PlaceholderReference {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($m in [regex]::Matches($Text, '\{([A-Za-z][A-Za-z0-9]*)\}')) {
        $names.Add($m.Groups[1].Value)
    }
    return , $names
}

# Every rendered form a message can take: its scalar sentence or each plural
# or select variant. Validation applies to all of them equally, because any
# one of them can reach a reader.
function Get-MessageForm {
    param([Parameter(Mandatory)]$Message)

    $forms = [System.Collections.Generic.List[hashtable]]::new()
    if ($null -ne $Message.message) { $forms.Add(@{ Label = 'message'; Text = [string]$Message.message }) }
    foreach ($kind in @('plural', 'select')) {
        $branch = $Message.$kind
        if ($null -eq $branch) { continue }
        foreach ($p in $branch.variants.PSObject.Properties) {
            $forms.Add(@{ Label = "$kind.$($p.Name)"; Text = [string]$p.Value })
        }
    }
    return , $forms
}

function Test-CatalogFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$Catalog,
        [Parameter(Mandatory)][string]$ExpectedLocale,
        [Parameter(Mandatory)][string[]]$PluralCategory,
        [Parameter(Mandatory)][bool]$IsSource
    )

    $label = [IO.Path]::GetFileName($Path)

    if ($Catalog.schema -ne 'yuruna.catalog/v1') {
        Add-Problem "$label declares schema '$($Catalog.schema)', not yuruna.catalog/v1"
        return
    }
    if ($Catalog.locale -ne $ExpectedLocale) {
        Add-Problem "$label declares locale '$($Catalog.locale)' but sits under $ExpectedLocale"
    }
    $domainFromName = [IO.Path]::GetFileNameWithoutExtension($Path)
    if ($Catalog.domain -ne $domainFromName) {
        Add-Problem "$label declares domain '$($Catalog.domain)' but is named for '$domainFromName'"
    }

    foreach ($prop in $Catalog.messages.PSObject.Properties) {
        $key = $prop.Name
        $msg = $prop.Value

        if (-not $key.StartsWith("$($Catalog.domain).")) {
            Add-Problem "$label`: key '$key' is not inside its own domain '$($Catalog.domain)'"
        }

        if (-not $IsSource) {
            # A translation owns wording and the hash of the English contract
            # it was reviewed against. Placeholder types, lifecycle and the
            # selector remain single-source in en-US and are merged back in
            # below before compilation.
            if (-not $msg.sourceHash) {
                Add-Problem "$label`: translated key '$key' has no sourceHash"
            }
            if ($null -ne $msg.plural -and $null -ne $msg.select) {
                Add-Problem "$label`: '$key' carries both plural and select; split it into two keys the caller chooses between"
            }
            foreach ($form in (Get-MessageForm -Message $msg)) {
                if ([string]::IsNullOrWhiteSpace($form.Text)) {
                    Add-Problem "$label`: translated '$key' has a blank $($form.Label) form"
                }
            }
            if ($null -ne $msg.select -and
                @($msg.select.variants.PSObject.Properties.Name) -notcontains 'other') {
                Add-Problem "$label`: translated '$key' has no 'other' select form"
            }
            continue
        }

        switch ($msg.lifecycle) {
            'tombstone' {
                if ($null -ne $msg.message) {
                    Add-Problem "$label`: tombstoned key '$key' still carries text; a retired key renders nothing"
                }
                continue
            }
            'deprecated' {
                if (-not $msg.replacedBy) {
                    Add-Problem "$label`: deprecated key '$key' names no replacement"
                }
            }
        }
        if ($msg.lifecycle -eq 'tombstone') { continue }

        if (-not $msg.description) {
            Add-Problem "$label`: '$key' has no description; a translator sees the sentence with no idea where it appears"
        }

        $declared = @()
        if ($msg.placeholders) { $declared = @($msg.placeholders.PSObject.Properties | ForEach-Object { $_.Name }) }

        $forms = Get-MessageForm -Message $msg
        if ($forms.Count -eq 0) {
            Add-Problem "$label`: '$key' has no message and no variants"
            continue
        }

        $used = [System.Collections.Generic.HashSet[string]]::new()
        # A selector is used by the selection itself, whether or not any form
        # renders it. A plural writes its count into the sentence and a select
        # usually does not -- "the framework repository" and "the project
        # repository" are whole sentences chosen BY the value, and neither
        # prints it. Requiring the selector to appear in the text would force a
        # word into a sentence that does not want one, which is exactly the
        # composed-from-a-noun shape a select exists to avoid.
        foreach ($kind in @('plural', 'select')) {
            if ($null -ne $msg.$kind -and $msg.$kind.selector) { [void]$used.Add([string]$msg.$kind.selector) }
        }
        foreach ($form in $forms) {
            if ([string]::IsNullOrWhiteSpace($form.Text)) {
                Add-Problem "$label`: '$key' has a blank $($form.Label) form"
            }
            foreach ($name in (Get-PlaceholderReference -Text $form.Text)) {
                [void]$used.Add($name)
                if ($declared -notcontains $name) {
                    Add-Problem "$label`: '$key' ($($form.Label)) uses {$name}, which it never declares"
                }
            }
        }
        foreach ($name in $declared) {
            if (-not $used.Contains($name)) {
                Add-Problem "$label`: '$key' declares placeholder '$name' that no form uses"
            }
        }

        if ($null -ne $msg.plural -and $null -ne $msg.select) {
            # One message, one branch. Carrying both would need a nested
            # form the compiled shape does not express, and emitting one of
            # them would silently drop the other's wording -- so it is
            # refused here rather than half-shipped.
            Add-Problem "$label`: '$key' carries both plural and select; split it into two keys the caller chooses between"
        }

        foreach ($kind in @('plural', 'select')) {
            $branch = $msg.$kind
            if ($null -eq $branch) { continue }
            if ($declared -notcontains $branch.selector) {
                Add-Problem "$label`: '$key' selects $kind on '$($branch.selector)', which it never declares"
            }
            if ($kind -eq 'select' -and
                @($branch.variants.PSObject.Properties.Name) -notcontains 'other') {
                Add-Problem "$label`: '$key' has no 'other' select form"
            }
            if ($kind -eq 'plural') {
                $have = @($branch.variants.PSObject.Properties.Name)
                foreach ($category in $PluralCategory) {
                    if ($have -notcontains $category) {
                        Add-Problem "$label`: '$key' has no '$category' plural form, which $ExpectedLocale requires"
                    }
                }
            }
        }
    }
}

# --- REGION: Compile
# Turn one rendered form into the alternating literal / argument list the
# runtimes walk. A form with no argument stays a plain string.
function ConvertTo-CompiledForm {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][AllowNull()]$Placeholders
    )

    if ($Text -notmatch '\{[A-Za-z]') { return $Text }

    $parts = [System.Collections.Generic.List[object]]::new()
    $cursor = 0
    foreach ($m in [regex]::Matches($Text, '\{([A-Za-z][A-Za-z0-9]*)\}')) {
        if ($m.Index -gt $cursor) { $parts.Add($Text.Substring($cursor, $m.Index - $cursor)) }
        $name = $m.Groups[1].Value
        $type = 'text'
        $trust = 'internal'
        if ($Placeholders -and $Placeholders.PSObject.Properties.Name -contains $name) {
            $type = [string]$Placeholders.$name.type
            $trust = [string]$Placeholders.$name.trust
        }
        $parts.Add([ordered]@{ arg = $name; type = $type; trust = $trust })
        $cursor = $m.Index + $m.Length
    }
    if ($cursor -lt $Text.Length) { $parts.Add($Text.Substring($cursor)) }
    # A one-argument message is still a segment array. PowerShell's pipeline
    # enumeration would otherwise turn it into an object that other runtimes
    # interpret as a plural/select entry.
    return ,@($parts)
}

function ConvertTo-CompiledMessage {
    param([Parameter(Mandatory)]$Message)

    $placeholders = $Message.placeholders
    foreach ($kind in @('plural', 'select')) {
        $branch = $Message.$kind
        if ($null -eq $branch) { continue }
        $variants = [ordered]@{}
        foreach ($p in ($branch.variants.PSObject.Properties | Sort-Object -Culture iv Name)) {
            $variants[$p.Name] = ConvertTo-CompiledForm -Text ([string]$p.Value) -Placeholders $placeholders
        }
        return [ordered]@{ kind = $kind; selector = $branch.selector; variants = $variants }
    }
    return ,(ConvertTo-CompiledForm -Text ([string]$Message.message) -Placeholders $placeholders)
}

# --- REGION: Pseudo-locales
$script:PseudoMap = @{
    'a' = ([char]0x00E1).ToString(); 'b' = ([char]0x0180).ToString(); 'c' = ([char]0x00E7).ToString()
    'd' = ([char]0x010F).ToString(); 'e' = ([char]0x00E9).ToString(); 'f' = ([char]0x0192).ToString()
    'g' = ([char]0x011F).ToString(); 'h' = ([char]0x0127).ToString(); 'i' = ([char]0x00ED).ToString()
    'j' = ([char]0x0135).ToString(); 'k' = ([char]0x0137).ToString(); 'l' = ([char]0x013C).ToString()
    'm' = ([char]0x0271).ToString(); 'n' = ([char]0x00F1).ToString(); 'o' = ([char]0x00F3).ToString()
    'p' = ([char]0x01A5).ToString(); 'q' = ([char]0x02A0).ToString(); 'r' = ([char]0x0159).ToString()
    's' = ([char]0x0161).ToString(); 't' = ([char]0x0163).ToString(); 'u' = ([char]0x00FA).ToString()
    'v' = ([char]0x1E7D).ToString(); 'w' = ([char]0x0175).ToString(); 'x' = ([char]0x1E8B).ToString()
    'y' = ([char]0x00FD).ToString(); 'z' = ([char]0x017E).ToString()
}

# Tokens whose spelling is a machine contract are copied around, not
# translated. The pseudo pass protects them for the same reason a real
# translation must: an URL, path, namespaced code or keyboard shortcut that is
# accented no longer works, and a pseudo run should expose UI layout rather
# than manufacture a broken link.
$script:PseudoProtected = [regex]::new(
    '\G(?:\{[A-Za-z][A-Za-z0-9]*\}|<[^>]+>|https?://[^\s]+|(?:Ctrl|Alt|Shift|Cmd|Command|Option)(?:\+[A-Za-z0-9]+)+|(?:[A-Za-z0-9_-]+\.)+[A-Za-z0-9_-]+|/[A-Za-z0-9_./-]+)',
    [Text.RegularExpressions.RegexOptions]::CultureInvariant)

# Accent the letters and pad the result, leaving every {argument} untouched.
# A string that reaches the screen unbracketed never came from a catalog.
function ConvertTo-PseudoText {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text, [switch]$Mirrored)

    $out = [Yuruna.CatalogTextV1]::Accent($Text, $script:PseudoMap, $script:PseudoProtected)

    # Roughly 40% growth, which is the expansion a Latin translation of short
    # English UI text reaches in practice.
    $padCount = [Math]::Max(1, [int][Math]::Ceiling($Text.Length * 0.4))
    $pad = '~' * $padCount
    if ($Mirrored) { return "[!$([char]0x202E)$out$([char]0x202C) $pad]" }
    return "[$out $pad]"
}

function ConvertTo-PseudoCatalog {
    param([Parameter(Mandatory)]$Catalog, [switch]$Mirrored)

    $messages = [ordered]@{}
    foreach ($prop in ($Catalog.messages.PSObject.Properties | Sort-Object -Culture iv Name)) {
        $msg = $prop.Value
        if ($msg.lifecycle -eq 'tombstone') { continue }
        $clone = [ordered]@{ lifecycle = $msg.lifecycle }
        if ($null -ne $msg.message) {
            $clone.message = ConvertTo-PseudoText -Text ([string]$msg.message) -Mirrored:$Mirrored
        }
        if ($msg.placeholders) { $clone.placeholders = $msg.placeholders }
        foreach ($kind in @('plural', 'select')) {
            $branch = $msg.$kind
            if ($null -eq $branch) { continue }
            $variants = [ordered]@{}
            foreach ($p in ($branch.variants.PSObject.Properties | Sort-Object -Culture iv Name)) {
                $variants[$p.Name] = ConvertTo-PseudoText -Text ([string]$p.Value) -Mirrored:$Mirrored
            }
            # The compile step reads these back through PSObject.Properties, so
            # every nested map has to be an object rather than a dictionary --
            # enumerating a dictionary that way yields Keys and Count, not the
            # entries, and the variants collapse into one unusable row.
            $clone[$kind] = [pscustomobject]@{
                selector = $branch.selector
                variants = [pscustomobject]$variants
            }
        }
        $messages[$prop.Name] = [pscustomobject]$clone
    }
    return [pscustomobject]([ordered]@{
        schema   = 'yuruna.catalog/v1'
        domain   = $Catalog.domain
        locale   = if ($Mirrored) { 'qps-Plocm' } else { 'qps-Ploc' }
        messages = [pscustomobject]$messages
    })
}

# --- REGION: Emitters
function ConvertTo-CanonicalJson {
    param([Parameter(Mandatory)]$Value)
    return (($Value | ConvertTo-Json -Depth 20).Replace("`r`n", "`n").TrimEnd() + "`n")
}

function Get-Sha256 {
    param([Parameter(Mandatory)][string]$Text)
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($Text)
    $hash = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($hash.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant() }
    finally { $hash.Dispose() }
}

function Get-MessageSourceHash {
    param(
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)]$Message
    )
    return (Get-LocalizationMessageHash -Key $Key -Message $Message)
}

function ConvertTo-PowerShellLiteral {
    param([Parameter(Mandatory)][AllowNull()]$Value, [int]$Indent = 0)

    $pad = ' ' * $Indent
    if ($Value -is [string]) {
        # PowerShell treats U+2018, U+2019, U+201A and U+201B as single quotes
        # and U+201C, U+201D and U+201E as double quotes, so any of them ends a
        # string literal unless escaped.
        if ($Value.Contains("`n") -or $Value.Contains("`r") -or $Value.Contains("`t") -or
            [regex]::IsMatch($Value, '[\u2018\u2019\u201a\u201b\u201c\u201d\u201e]')) {
            $escaped = $Value.Replace('`', '``').Replace('$', '`$').Replace('"', '`"').Replace("`r", '`r').Replace("`n", '`n').Replace("`t", '`t')
            foreach ($quote in @(0x2018, 0x2019, 0x201a, 0x201b, 0x201c, 0x201d, 0x201e)) {
                $character = [string][char]$quote
                $escaped = $escaped.Replace($character, ('`' + $character))
            }
            return '"' + $escaped + '"'
        }
        return "'" + $Value.Replace("'", "''") + "'"
    }
    if ($Value -is [System.Collections.IDictionary]) {
        # A key is a string literal too, so it takes the same quoting as a
        # value: a select variant name may hold a typographic quote.
        $lines = foreach ($k in $Value.Keys) {
            "$pad    " + (ConvertTo-PowerShellLiteral -Value ([string]$k)) + ' = ' + (ConvertTo-PowerShellLiteral -Value $Value[$k] -Indent ($Indent + 4))
        }
        return "@{`n" + ($lines -join "`n") + "`n$pad}"
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $lines = foreach ($v in $Value) {
            "$pad    " + (ConvertTo-PowerShellLiteral -Value $v -Indent ($Indent + 4))
        }
        return "@(`n" + ($lines -join "`n") + "`n$pad)"
    }
    return "'" + ([string]$Value).Replace("'", "''") + "'"
}

function ConvertTo-JavaScriptLiteral {
    param([Parameter(Mandatory)][AllowNull()]$Value, [switch]$Utf8)

    if ($Value -is [string]) {
        return [Yuruna.CatalogTextV1]::QuoteJs($Value, -not $Utf8)
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $parts = foreach ($k in $Value.Keys) {
            (ConvertTo-JavaScriptLiteral -Value ([string]$k) -Utf8:$Utf8) + ':' + (ConvertTo-JavaScriptLiteral -Value $Value[$k] -Utf8:$Utf8)
        }
        return '{' + ($parts -join ',') + '}'
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $parts = foreach ($v in $Value) { ConvertTo-JavaScriptLiteral -Value $v -Utf8:$Utf8 }
        return '[' + ($parts -join ',') + ']'
    }
    return "'" + ([string]$Value) + "'"
}

$script:Banner = @(
    '# Generated by framework/tools/Build-MessageCatalog.ps1 from framework/localization/catalogs.'
    '# Edit the source catalog and regenerate; changes made here are overwritten.'
) -join "`n"

# Every PowerShell file in the repository declares a PSScriptInfo GUID, and a
# generated data file is no exception. Deriving it from the locale and domain
# keeps it stable across runs -- a fresh GUID each time would make every
# regeneration look like a change -- while staying distinct per artifact.
function Get-DerivedGuid {
    param([Parameter(Mandatory)][string]$Seed)

    $digest = Get-Sha256 -Text "yuruna.catalog|$Seed"
    $body = $digest.Substring(2, 30)
    return '42' + $body.Substring(0, 6) + '-' + $body.Substring(6, 4) + '-' +
           $body.Substring(10, 4) + '-' + $body.Substring(14, 4) + '-' + $body.Substring(18, 12)
}

function Get-PowerShellArtifact {
    param([Parameter(Mandatory)][string]$Locale, [Parameter(Mandatory)][string]$Domain,
          [Parameter(Mandatory)][System.Collections.IDictionary]$Compiled)

    $body = ConvertTo-PowerShellLiteral -Value $Compiled
    $guid = Get-DerivedGuid -Seed "$Locale|$Domain"
    $header = @(
        '<#PSScriptInfo'
        '.VERSION 2026.12.18'
        ".GUID $guid"
        '.AUTHOR Alisson Sol et al.'
        '.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.'
        ".TAGS yuruna globalization catalog generated $Locale $Domain"
        '.LICENSEURI https://yuruna.link/license'
        '.PROJECTURI https://yuruna.com'
        '.ICONURI'
        '.EXTERNALMODULEDEPENDENCIES'
        '.REQUIREDSCRIPTS'
        '.EXTERNALSCRIPTDEPENDENCIES'
        '.RELEASENOTES'
        '.PRIVATEDATA'
        '#>'
    ) -join "`n"
    return "$header`n`n$script:Banner`n# locale: $Locale  domain: $Domain`n`n$body`n"
}

# Keep the 'Generated by' line above the license and copyright lines.
# Invoke-AffectedSliceMap.ps1 uses the first line to identify generated files.
# Update-EmbeddedCatalog.ps1 uses it to remove obsolete Go files for each locale.
function Get-BrowserArtifact {
    param([Parameter(Mandatory)][string]$Locale, [Parameter(Mandatory)][string]$Domain,
          [Parameter(Mandatory)][System.Collections.IDictionary]$Compiled)

    $registration = if ($Domain -ceq 'status') {
        # The status table also travels with service pages. Keep the namespaced
        # lookup contract while storing its common prefix once, in UTF-8 assets.
        # Grouping entries by shape keeps repeated argument descriptors close.
        $entries = @($Compiled.GetEnumerator() | Sort-Object -Stable -Property {
            if ($_.Value -is [string]) { 0 }
            elseif ($_.Value -is [Collections.IDictionary]) { 2 }
            else { 1 }
        })
        $keys = @(foreach ($entry in $entries) { $entry.Key.Substring($Domain.Length + 1) })
        $values = @(foreach ($entry in $entries) { ,$entry.Value })
@"
  var keys = $(ConvertTo-JavaScriptLiteral -Value $keys -Utf8);
  var values = $(ConvertTo-JavaScriptLiteral -Value $values -Utf8);
  var domain = byLocale['$Domain'] = {};
  for (var i = 0; i < keys.length; i++) { domain['$Domain.' + keys[i]] = values[i]; }
"@
    } else {
        "  byLocale['$Domain'] = $(ConvertTo-JavaScriptLiteral -Value $Compiled);"
    }
    $js = @"
// Generated by framework/tools/Build-MessageCatalog.ps1 from framework/localization/catalogs.
// Edit the source catalog and regenerate; changes made here are overwritten.
// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// locale: $Locale  domain: $Domain
(function (root) {
  'use strict';
  var registry = root.YurunaCatalog = root.YurunaCatalog || {};
  var byLocale = registry['$Locale'] = registry['$Locale'] || {};
$registration
}(this));
"@
    return ($js.Replace("`r`n", "`n").TrimEnd() + "`n")
}

function Get-GoArtifact {
    param([Parameter(Mandatory)][string]$Locale, [Parameter(Mandatory)][string]$Domain,
          [Parameter(Mandatory)][string]$Json)

    # A Go raw string literal takes every byte as written, backslashes
    # included, so the JSON goes in untouched: escaping it here would double
    # every `\"` and `\\` the encoder produced and the decoded catalog would
    # carry the wrong text. The one byte a raw literal cannot hold is the
    # backtick that ends it, so that is spliced in as an interpreted literal.
    $quoted = $Json.Replace('`', '` + "`" + `')
    $identifier = (($Locale -replace '[^A-Za-z0-9]', '') + ($Domain -replace '[^A-Za-z0-9]', ''))
    $go = @"
// Generated by framework/tools/Build-MessageCatalog.ps1 from framework/localization/catalogs.
// Edit the source catalog and regenerate; changes made here are overwritten.
// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// locale: $Locale  domain: $Domain

package catalog

// Data$identifier is the compiled catalog for this locale and domain. It is a
// string so the package carries no init cost until a caller decodes it.
const Data$identifier = ``$quoted``
"@
    return ($go.Replace("`r`n", "`n").TrimEnd() + "`n")
}

# --- REGION: Main
try {

if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
    $ErrorActionPreference = 'Continue'
    Write-Error "Catalog root not found: $Root"
    exit 2
}

$Root = (Resolve-Path -LiteralPath $Root -ErrorAction Stop).ProviderPath
$manifestPath = Join-Path $Root 'locale-manifest.json'
if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
    $ErrorActionPreference = 'Continue'
    Write-Error "Locale manifest not found: $manifestPath"
    exit 2
}

$schemaPath = Join-Path $Root 'schema/catalog.schema.json'
if (-not (Test-Path -LiteralPath $schemaPath -PathType Leaf)) {
    $ErrorActionPreference = 'Continue'
    Write-Error "Catalog schema not found: $schemaPath"
    exit 2
}

$manifest = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($manifestPath))
$defaultLocale = [string]$manifest.default
$catalogRoot = Join-Path $Root 'catalogs'
if (-not (Test-Path -LiteralPath $catalogRoot -PathType Container)) {
    $ErrorActionPreference = 'Continue'
    Write-Error "No catalogs directory under $Root"
    exit 2
}

# --- REGION: Read and validate source catalogs
# Dot-named entries are skipped by name, ordinally, not left to the platform:
# PowerShell hides them on Linux and macOS but not on Windows, where -Force
# also brings in Hidden and System files the other platforms never had.
$sourceLocale = @(Get-ChildItem -LiteralPath $catalogRoot -Directory -Force |
        Where-Object { -not $_.Name.StartsWith('.', [StringComparison]::Ordinal) } | Sort-Object -Culture iv Name)
$catalogs = [System.Collections.Generic.List[hashtable]]::new()
$seenKey = @{}

foreach ($dir in $sourceLocale) {
    $locale = $dir.Name
    $localeInfo = $manifest.locales.$locale
    if (-not $localeInfo) {
        Add-Problem "catalogs/$locale is not a locale the manifest declares"
        continue
    }
    $categories = @($localeInfo.pluralCategories)
    # The same dot-name rule: an editor's lock or draft file beside a catalog
    # must not compile into the artifacts on any platform.
    foreach ($file in (Get-ChildItem -LiteralPath $dir.FullName -Filter '*.json' -File -Force |
            Where-Object { -not $_.Name.StartsWith('.', [StringComparison]::Ordinal) } | Sort-Object -Culture iv Name)) {
        $text = [IO.File]::ReadAllText($file.FullName)
        $parsed = $null
        try { $parsed = ConvertFrom-Json -InputObject $text }
        catch {
            Add-Problem "$($file.Name) is not valid JSON: $($_.Exception.Message)"
            continue
        }
        # This is deliberately the checked-in schema file, not a handwritten
        # approximation of it. The semantic checks below add diagnostics that
        # JSON Schema cannot express (cross-file ownership and plural rules),
        # but they do not substitute for validating the source against its
        # declared schema.
        $schemaError = Get-YurunaJsonSchemaError -Json $text -SchemaFile $schemaPath
        if ($schemaError) { Add-Problem "$($file.Name) does not satisfy schema/catalog.schema.json: $schemaError" }
        Test-CatalogFile -Path $file.FullName -Catalog $parsed -ExpectedLocale $locale `
            -PluralCategory $categories -IsSource:($locale -eq [string]$manifest.default)
        foreach ($p in $parsed.messages.PSObject.Properties) {
            $owner = "$locale/$($parsed.domain)"
            if ($seenKey.ContainsKey("$locale|$($p.Name)")) {
                Add-Problem "key '$($p.Name)' is defined twice in $locale"
            }
            $seenKey["$locale|$($p.Name)"] = $owner
        }
        $relativeSource = ([IO.Path]::GetRelativePath($Root, $file.FullName)) -replace '\\', '/'
        $catalogs.Add(@{
            Locale = $locale; Domain = $parsed.domain; Parsed = $parsed; SourceText = $text
            SourcePath = $relativeSource; InputHash = Get-Sha256 -Text $text
        })
    }
}

if ($catalogs.Count -eq 0) { Add-Problem 'no source catalogs were found' }

# --- REGION: Translation ownership and staleness
$baseByDomain = @{}
$messageSourceHash = [ordered]@{}
$translationProvenance = [ordered]@{}
foreach ($entry in @($catalogs | Where-Object Locale -EQ $defaultLocale | Sort-Object -Culture iv Domain)) {
    $baseByDomain[$entry.Domain] = $entry
    foreach ($p in @($entry.Parsed.messages.PSObject.Properties | Sort-Object -Culture iv Name)) {
        $messageSourceHash[$p.Name] = Get-MessageSourceHash -Key $p.Name -Message $p.Value
    }
}

foreach ($entry in @($catalogs | Where-Object Locale -NE $defaultLocale)) {
    $baseEntry = $baseByDomain[$entry.Domain]
    if (-not $baseEntry) {
        Add-Problem "$($entry.SourcePath) translates domain '$($entry.Domain)', which $defaultLocale does not own"
        continue
    }
    $mergedMessages = [ordered]@{}
    foreach ($p in @($entry.Parsed.messages.PSObject.Properties | Sort-Object -Culture iv Name)) {
        $key = $p.Name
        $translation = $p.Value
        $sourceProperty = $baseEntry.Parsed.messages.PSObject.Properties[$key]
        if (-not $sourceProperty) {
            Add-Problem "$($entry.SourcePath) translates unknown key '$key'"
            continue
        }
        $source = $sourceProperty.Value
        if ($source.lifecycle -eq 'tombstone') {
            Add-Problem "$($entry.SourcePath) translates tombstoned key '$key'"
            continue
        }
        $expectedHash = [string]$messageSourceHash[$key]
        if ([string]$translation.sourceHash -cne $expectedHash) {
            # An English edit stales every translation of that key. Failing the
            # compile for a locale no reader is served would block the edit on
            # a draft; the stale entry is kept and reported, never shipped.
            if ([string]$manifest.locales.$($entry.Locale).status -eq 'supported') {
                Add-Problem "$($entry.SourcePath)`: '$key' sourceHash is stale; expected $expectedHash"
            } else {
                Add-Warning "$($entry.SourcePath)`: '$key' sourceHash is stale (planned locale; the entry is kept but not shipped)"
            }
        }
        # The origin is provenance only: the merged compile input below is
        # built from the source metadata and the translated text, so a machine
        # draft and accepted text compile to the same artifact.
        $translationProvenance["$($entry.Locale)/$key"] = [ordered]@{
            source     = $entry.SourcePath
            inputHash  = $entry.InputHash
            sourceHash = [string]$translation.sourceHash
            origin     = if ($translation.PSObject.Properties['origin']) { [string]$translation.origin } else { 'accepted' }
        }

        $sourceKind = if ($null -ne $source.plural) { 'plural' } elseif ($null -ne $source.select) { 'select' } else { 'message' }
        $translatedKind = if ($null -ne $translation.plural) { 'plural' } elseif ($null -ne $translation.select) { 'select' } else { 'message' }
        if ($translatedKind -ne $sourceKind) {
            Add-Problem "$($entry.SourcePath)`: '$key' translates $translatedKind but its source is $sourceKind"
            continue
        }

        $merged = [ordered]@{
            lifecycle = [string]$source.lifecycle
            description = [string]$source.description
        }
        if ($source.replacedBy) { $merged.replacedBy = [string]$source.replacedBy }
        if ($source.placeholders) { $merged.placeholders = $source.placeholders }
        if ($sourceKind -eq 'message') {
            $merged.message = [string]$translation.message
        } else {
            $sourceVariants = @($source.$sourceKind.variants.PSObject.Properties.Name | Sort-Object -Culture iv)
            if ($sourceKind -eq 'plural') {
                # Plural forms belong to the target language. Requiring English's
                # categories rejects a valid Portuguese 'many' form and cannot
                # express a locale with more grammatical forms than English.
                $sourceVariants = @($manifest.locales.$($entry.Locale).pluralCategories | Sort-Object -Culture iv)
            }
            $translatedVariants = @($translation.$sourceKind.variants.PSObject.Properties.Name | Sort-Object -Culture iv)
            foreach ($variant in $sourceVariants) {
                if ($translatedVariants -notcontains $variant) {
                    Add-Problem "$($entry.SourcePath)`: '$key' has no translated '$variant' $sourceKind form"
                }
            }
            foreach ($variant in $translatedVariants) {
                if ($sourceVariants -notcontains $variant) {
                    Add-Problem "$($entry.SourcePath)`: '$key' adds unknown '$variant' $sourceKind form"
                }
            }
            $merged[$sourceKind] = [pscustomobject]@{
                selector = [string]$source.$sourceKind.selector
                variants = $translation.$sourceKind.variants
            }
        }
        $mergedObject = [pscustomobject]$merged
        # Run the same placeholder/plural checks over the merged contract that
        # will actually be compiled. A translation cannot smuggle in or drop
        # an argument just because its sourceHash happens to be current.
        $oneMessageCatalog = [pscustomobject]@{
            schema = 'yuruna.catalog/v1'; domain = $entry.Domain; locale = $entry.Locale
            messages = [pscustomobject]([ordered]@{ $key = $mergedObject })
        }
        Test-CatalogFile -Path $entry.SourcePath -Catalog $oneMessageCatalog -ExpectedLocale $entry.Locale `
            -PluralCategory @($manifest.locales.$($entry.Locale).pluralCategories) -IsSource:$true
        $mergedMessages[$key] = $mergedObject
    }
    # Compilation consumes the source-owned metadata merged with translated
    # wording. SourceText/InputHash stay those of the translation file for
    # provenance in the set manifest.
    $entry.Parsed = [pscustomobject]@{
        schema = 'yuruna.catalog/v1'; domain = $entry.Domain; locale = $entry.Locale
        messages = [pscustomobject]$mergedMessages
    }
}

# --- REGION: Validate supported locales
# The manifest's status field decides which locales a reader can actually be
# served. Nothing enforced what that claim required, so a locale could be
# marked supported while carrying a fraction of the default's keys and no
# pinned plural rule, and every gate would stay green -- the compiler would
# emit its artifacts, the drift check would find them current, and a reader
# would get a page of key names in a language nobody reviewed.
#
# Two rules, checked here because this is the only place that has both the
# manifest and every source catalog in hand.
$keysByLocale = @{}
foreach ($entry in $catalogs) {
    if (-not $keysByLocale.ContainsKey($entry.Locale)) { $keysByLocale[$entry.Locale] = @{} }
    foreach ($p in $entry.Parsed.messages.PSObject.Properties) {
        # A tombstone is a key deliberately retired, not a gap in a translation.
        if ($p.Value.lifecycle -eq 'tombstone') { continue }
        $keysByLocale[$entry.Locale][$p.Name] = $true
    }
}

foreach ($p in $manifest.locales.PSObject.Properties) {
    $name = $p.Name
    if ([string]$p.Value.status -ne 'supported') { continue }

    # A supported locale needs a rule that says which form a count takes. There
    # is no safe default: English and Portuguese disagree about zero, so a
    # borrowed rule is fluent, confident and wrong to everyone who speaks the
    # language.
    if (-not $p.Value.pluralRule) {
        Add-Problem "locale '$name' is marked supported but pins no pluralRule; a runtime cannot choose a plural form for it"
    }

    if ($name -eq $defaultLocale) { continue }

    # A supported locale answers for every key the default answers for. A
    # partial catalog does not degrade gracefully: the missing keys render as
    # their own names, in the middle of otherwise translated text.
    if (-not $keysByLocale.ContainsKey($name)) {
        Add-Problem "locale '$name' is marked supported and has no source catalog at all"
        continue
    }
    $missing = @()
    foreach ($key in ($keysByLocale[$defaultLocale].Keys | Sort-Object -Culture iv)) {
        if (-not $keysByLocale[$name].ContainsKey($key)) { $missing += $key }
    }
    if ($missing.Count -gt 0) {
        $shown = ($missing | Select-Object -First 5) -join ', '
        $tail = if ($missing.Count -gt 5) { " (and $($missing.Count - 5) more)" } else { '' }
        Add-Problem "locale '$name' is marked supported but is missing $($missing.Count) key(s) the default declares: $shown$tail"
    }
}

Exit-OnProblem

# --- REGION: Add pseudo-locales
$base = @($catalogs | Where-Object { $_.Locale -eq $manifest.default })
foreach ($entry in $base) {
    foreach ($mirrored in @($false, $true)) {
        $pseudo = ConvertTo-PseudoCatalog -Catalog $entry.Parsed -Mirrored:$mirrored
        $catalogs.Add(@{
            Locale = $pseudo.locale; Domain = $pseudo.domain; Parsed = $pseudo; SourceText = $null
            SourcePath = $entry.SourcePath; InputHash = $entry.InputHash; GeneratedFrom = $entry.Locale
        })
    }
}

# --- REGION: Compile and emit
$generatedRoot = Join-Path $Root 'generated'
$wanted = [ordered]@{}
$inventory = [System.Collections.Generic.List[object]]::new()

# Each entry compiles from its own catalog alone, so the entries compile in
# parallel runspaces running these same functions, under this thread's
# cultures, and their results are taken back in the sorted order: the
# artifacts and the inventory are the bytes a one-at-a-time loop writes.
# A planned locale is validated above but emits nothing: no runtime can load
# it, and the orphan sweep below removes anything an earlier run left.
$emitEntries = @($catalogs | Sort-Object -Culture iv { $_.Locale }, { $_.Domain } |
        Where-Object { [string]$manifest.locales.$($_.Locale).status -ne 'planned' })
# Every function this script defines goes to the runspaces, not a list of the
# ones the emitters call today: a helper missing from such a list fails only
# inside a runspace, where it reads as a compile that produced too few files.
$emitFunctions = [ordered]@{}
foreach ($function in @(Get-ChildItem -LiteralPath 'function:' | Where-Object { $_.ScriptBlock.File -eq $PSCommandPath } | Sort-Object -Culture iv -Property Name)) {
    $emitFunctions[$function.Name] = $function.ScriptBlock.ToString()
}
$emitCulture = [Globalization.CultureInfo]::CurrentCulture
$emitUiCulture = [Globalization.CultureInfo]::CurrentUICulture
$emitBanner = $script:Banner
$emitted = @(@(0..($emitEntries.Count - 1)) | Where-Object { $emitEntries.Count } |
        ForEach-Object -ThrottleLimit ([Math]::Clamp([Environment]::ProcessorCount, 1, 32)) -Parallel {
            $ErrorActionPreference = 'Stop'
            [Globalization.CultureInfo]::CurrentCulture = $using:emitCulture
            [Globalization.CultureInfo]::CurrentUICulture = $using:emitUiCulture
            ($using:emitFunctions).GetEnumerator() | ForEach-Object {
                Set-Item -LiteralPath "function:$($_.Key)" -Value $_.Value
            }
            $script:Banner = $using:emitBanner
            $index = $_
            $entry = ($using:emitEntries)[$index]
            $compiled = [ordered]@{}
            $activeCount = 0
            foreach ($p in ($entry.Parsed.messages.PSObject.Properties | Sort-Object -Culture iv Name)) {
                if ($p.Value.lifecycle -eq 'tombstone') { continue }
                $compiled[$p.Name] = ConvertTo-CompiledMessage -Message $p.Value
                $activeCount++
            }
            $json = ConvertTo-CanonicalJson -Value $compiled
            $psText = Get-PowerShellArtifact -Locale $entry.Locale -Domain $entry.Domain -Compiled $compiled
            # Import-PowerShellDataFile rejects the whole file on one bad literal, so
            # a data file the parser refuses would break every lookup in its locale.
            $parseErrors = $null
            $null = [Management.Automation.Language.Parser]::ParseInput($psText, [ref]$null, [ref]$parseErrors)
            [pscustomobject]@{
                Index = $index; Json = $json; PowerShell = $psText; ActiveCount = $activeCount
                ParseError = if ($parseErrors.Count) { $parseErrors[0].Message } else { $null }
                Browser = Get-BrowserArtifact -Locale $entry.Locale -Domain $entry.Domain -Compiled $compiled
                Go = Get-GoArtifact -Locale $entry.Locale -Domain $entry.Domain -Json $json
                CompiledHash = Get-Sha256 -Text $json
            }
        } | Sort-Object -Culture iv Index)
if ($emitted.Count -ne $emitEntries.Count) { throw "Compiled $($emitted.Count) of $($emitEntries.Count) catalog entries." }

foreach ($result in $emitted) {
    $entry = $emitEntries[$result.Index]
    if ($result.ParseError) {
        Add-Problem "generated/powershell/$($entry.Locale).$($entry.Domain).psd1 does not parse: $($result.ParseError)"
    }
    $wanted[(Join-Path $generatedRoot "powershell/$($entry.Locale).$($entry.Domain).psd1")] = $result.PowerShell
    $wanted[(Join-Path $generatedRoot "browser/$($entry.Locale).$($entry.Domain).js")] = $result.Browser
    $wanted[(Join-Path $generatedRoot "go/catalog/$($entry.Locale -replace '[^A-Za-z0-9]', '')_$($entry.Domain).go")] = $result.Go

    $inventory.Add([ordered]@{
        locale       = $entry.Locale
        domain       = $entry.Domain
        source       = $entry.SourcePath
        inputHash    = $entry.InputHash
        generatedFrom = if ($entry.GeneratedFrom) { $entry.GeneratedFrom } else { $null }
        activeKeys   = $result.ActiveCount
        compiledHash = $result.CompiledHash
        bytes        = [Text.UTF8Encoding]::new($false).GetByteCount($result.Json)
    })
}

Exit-OnProblem

# Ordered, not a plain hashtable: an unordered map enumerates in whatever
# order the runtime chooses, so the same inputs would emit different bytes
# from one run to the next and every staleness check would be noise.
$inventoryJson = ConvertTo-CanonicalJson -Value ([ordered]@{
    schema  = 'yuruna.catalog-inventory/v1'
    entries = @($inventory)
})
$wanted[(Join-Path $Root 'manifests/inventory.json')] = $inventoryJson

# The set manifest names every artifact by content, so a rollback can restore
# one verified set and a consumer can prove which set it loaded. Its own hash
# is the identity carried at run time, so it is not stored inside itself.
$artifactHash = [ordered]@{}
$artifactBytes = [ordered]@{}
foreach ($k in ($wanted.Keys | Sort-Object -Culture iv)) {
    $rel = ([IO.Path]::GetRelativePath($RepoRoot, $k)) -replace '\\', '/'
    $artifactHash[$rel] = Get-Sha256 -Text $wanted[$k]
    $artifactBytes[$rel] = [Text.UTF8Encoding]::new($false).GetByteCount($wanted[$k])
}
$inputHash = [ordered]@{}
foreach ($path in @($schemaPath, $manifestPath)) {
    $rel = ([IO.Path]::GetRelativePath($RepoRoot, $path)) -replace '\\', '/'
    $inputHash[$rel] = Get-Sha256 -Text ([IO.File]::ReadAllText($path))
}
foreach ($entry in @($catalogs | Where-Object { -not $_.GeneratedFrom } | Sort-Object -Culture iv SourcePath)) {
    $path = Join-Path $Root $entry.SourcePath
    $rel = ([IO.Path]::GetRelativePath($RepoRoot, $path)) -replace '\\', '/'
    $inputHash[$rel] = $entry.InputHash
}
$sourceProvenance = [ordered]@{}
foreach ($entry in @($base | Sort-Object -Culture iv Domain)) {
    foreach ($p in @($entry.Parsed.messages.PSObject.Properties | Sort-Object -Culture iv Name)) {
        $sourceProvenance[$p.Name] = [ordered]@{
            domain     = $entry.Domain
            source     = $entry.SourcePath
            inputHash  = $entry.InputHash
            sourceHash = [string]$messageSourceHash[$p.Name]
        }
        # A tombstoned key keeps its record, and no locale may translate it,
        # so a reader counting open rows has to be able to leave it out.
        if ([string]$p.Value.lifecycle -eq 'tombstone') { $sourceProvenance[$p.Name]['lifecycle'] = 'tombstone' }
    }
}
$machineByLocale = [ordered]@{}
foreach ($translationKey in $translationProvenance.Keys) {
    if ($translationProvenance[$translationKey].origin -ne 'machine') { continue }
    $machineLocale = $translationKey.Substring(0, $translationKey.IndexOf('/'))
    $machineByLocale[$machineLocale] = 1 + $(if ($machineByLocale.Contains($machineLocale)) { $machineByLocale[$machineLocale] } else { 0 })
}
$setManifest = ConvertTo-CanonicalJson -Value ([ordered]@{
    schema          = 'yuruna.catalog-set/v1'
    compilerVersion = '2026.12.18'
    catalogSchema   = 'yuruna.catalog/v1'
    localeManifest  = Get-Sha256 -Text ([IO.File]::ReadAllText($manifestPath))
    inputs           = $inputHash
    messageSources   = $sourceProvenance
    translations     = $translationProvenance
    artifacts       = $artifactHash
    artifactBytes    = $artifactBytes
    counts           = [ordered]@{
        sourceCatalogs = @($catalogs | Where-Object { -not $_.GeneratedFrom }).Count
        sourceMessages = @($messageSourceHash.Keys).Count
        generatedArtifacts = @($artifactHash.Keys).Count
        generatedBytes = [long](($artifactBytes.Values | Measure-Object -Sum).Sum)
        machineTranslations = @($translationProvenance.Values | Where-Object { $_.origin -eq 'machine' }).Count
        machineByLocale = $machineByLocale
    }
})
$wanted[(Join-Path $Root 'manifests/catalog-set.json')] = $setManifest

# --- REGION: Compare or write
$utf8 = [Text.UTF8Encoding]::new($false)
$stale = [System.Collections.Generic.List[string]]::new()
$written = 0

foreach ($path in $wanted.Keys) {
    $rel = ([IO.Path]::GetRelativePath($RepoRoot, $path)) -replace '\\', '/'
    $current = if (Test-Path -LiteralPath $path -PathType Leaf) { [IO.File]::ReadAllText($path) } else { $null }
    # Case-sensitive: -eq would call a change of letter case current, leave the
    # artifact unwritten, and still record the hash of the text it never wrote.
    if ($current -ceq $wanted[$path]) {
        if (-not $Quiet) { Write-Output "PASS  $rel" }
        continue
    }
    $stale.Add($rel)
    if ($Update) {
        $dir = Split-Path -Parent $path
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        # Written beside the target and moved into place, so the artifact a
        # reader loads is never a partial one. A direct write that is
        # interrupted -- a full disk, a killed run, a machine losing power
        # mid-compile -- leaves a truncated catalog that still parses as far as
        # it got, and the drift check would then compare against the fragment.
        # Move is atomic within a directory on every file system this runs on.
        $temp = "$path.tmp"
        [IO.File]::WriteAllText($temp, $wanted[$path], $utf8)
        try {
            Move-Item -LiteralPath $temp -Destination $path -Force -ErrorAction Stop
        } catch {
            Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
            throw
        }
        $written++
        Write-Output "WROTE $rel"
    } else {
        Write-Output "STALE $rel"
    }
}

# An artifact left behind by a domain that no longer exists would keep being
# served, so it is reported as drift too.
foreach ($dir in @((Join-Path $generatedRoot 'powershell'), (Join-Path $generatedRoot 'browser'),
                   (Join-Path $generatedRoot 'go/catalog'))) {
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
    # The same name rule as the sources: a dot-named file is never swept. On
    # Windows -Force does sweep Hidden and System files such as desktop.ini.
    foreach ($file in (Get-ChildItem -LiteralPath $dir -File -Force |
            Where-Object { -not $_.Name.StartsWith('.', [StringComparison]::Ordinal) })) {
        if ($wanted.Keys -contains $file.FullName) { continue }
        $rel = ([IO.Path]::GetRelativePath($RepoRoot, $file.FullName)) -replace '\\', '/'
        $stale.Add($rel)
        if ($Update) {
            Remove-Item -LiteralPath $file.FullName -Force
            $written++
            Write-Output "REMOVED $rel"
        }
        else { Write-Output "ORPHAN $rel" }
    }
}

} catch {
    $ErrorActionPreference = 'Continue'
    Write-Error $_.Exception.Message
    exit 2
}

foreach ($w in $script:Warning) { Write-Output "WARN  $w" }
Write-Output ''
$domains = @($catalogs | ForEach-Object { $_.Domain } | Sort-Object -Culture iv -Unique).Count
$locales = @($catalogs | ForEach-Object { $_.Locale } | Sort-Object -Culture iv -Unique).Count
if ($Update) {
    Write-Output "Compiled $domains domain(s) in $locales locale(s); wrote $written artifact(s)."
    exit 0
}
Write-Output "Compiled $domains domain(s) in $locales locale(s); $($stale.Count) artifact(s) stale."
if ($stale.Count -gt 0) { exit 3 }
exit 0
