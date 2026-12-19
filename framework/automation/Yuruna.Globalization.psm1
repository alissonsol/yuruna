<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42406825-22d1-45b2-a7ec-f513c4302535
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna globalization operator catalogs
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
#>
#requires -version 7
<#
.SYNOPSIS
    Render whole operator messages with the command's resolved locale, and ask
    the operator numbered questions in it.
.DESCRIPTION
    Importing the adapter reads no locale or catalog data. The first emission
    resolves the configured language lock and process UI culture, then delegates
    to the shared compiled renderer, whose domain tables are cached per runspace.
    Machine output and bootstrap scripts do not import this adapter.

    Questions are answered by number: Read-YurunaChoice for any set of options,
    Read-YurunaYesNo for [1] Yes and [2] No.
#>
$script:OperatorContext = $null
$script:OperatorRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)

function Format-YurunaOperatorMessage {
    <#
    .SYNOPSIS
        Render a stable message key with explicitly named argument values.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Key, [hashtable]$Arguments = @{},
        [AllowNull()][AllowEmptyCollection()][object[]]$FormatValues,
        [hashtable]$FormatBindings = @{})
    # Existing composite formats can align or format the same value in more
    # than one way. Evaluate the source values once, then give the translator
    # named display arguments while preserving each original value format.
    $context = Get-YurunaOperatorLocale
    $formatLocale = if ($context.ResolvedTag -like 'qps-*') { 'en-US' } else { $context.ResolvedTag }
    $culture = [Globalization.CultureInfo]::GetCultureInfo($formatLocale)
    foreach ($name in $FormatBindings.Keys) {
        $Arguments[$name] = [string]::Format($culture, ('{' + [string]$FormatBindings[$name] + '}'), [object[]]$FormatValues)
    }
    return Format-CatalogMessage -Key $Key -Arguments $Arguments -Locale $context.ResolvedTag
}

function Get-OperatorConfigPath {
    [OutputType([string])]
    param([AllowEmptyString()][string]$ModuleRoot)

    # A snapshot can carry its own catalogs even though the live configuration
    # belongs to the checkout that started it.
    $repo = if ($ModuleRoot -and [IO.File]::Exists((Join-Path $ModuleRoot 'operate/Start-TestRunner.ps1'))) {
        $ModuleRoot
    } else {
        $env:YURUNA_ROOT
    }
    if (-not $repo) { return '' }
    try {
        $repo = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($repo))
        $defaultPath = Join-Path $repo 'config/current/test.config.yml'
        if (-not $env:YURUNA_CONFIG_PATH) { return $defaultPath }
        $override = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($env:YURUNA_CONFIG_PATH))
    } catch {
        Write-Verbose 'The configuration path could not be resolved.'
        return ''
    }

    # Follow links in each target as well as in the path passed by the runner.
    function Resolve-OperatorConfigAlias {
        param([string]$FullPath)
        $separators = [char[]]@([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
        $root = [IO.Path]::GetPathRoot($FullPath)
        $pending = [Collections.Generic.List[string]]::new()
        $pending.AddRange($FullPath.Substring($root.Length).Split($separators))
        $current = $root
        $links = 0
        $missing = $false
        while ($pending.Count -gt 0) {
            $part = $pending[0]
            $pending.RemoveAt(0)
            if ($part -in '', '.') { continue }
            if ($part -eq '..') {
                $parent = [IO.Path]::GetDirectoryName($current)
                $current = if ($parent) { $parent } else { $root }
                continue
            }
            $candidate = [IO.Path]::Combine($current, $part)
            if (-not $missing) {
                $target = ([IO.FileInfo]::new($candidate)).LinkTarget
                if ($target) {
                    $links++
                    if ($links -gt 40) { throw 'Too many configuration path links.' }
                    $rest = $pending.ToArray()
                    $pending.Clear()
                    if ([IO.Path]::IsPathRooted($target)) {
                        $current = [IO.Path]::GetPathRoot($target)
                        $target = $target.Substring($current.Length)
                    }
                    $pending.AddRange($target.Split($separators))
                    $pending.AddRange($rest)
                    continue
                }
                $missing = -not ([IO.Directory]::Exists($candidate) -or [IO.File]::Exists($candidate))
            }
            $current = $candidate
        }
        return $current
    }

    $comparison = if ([OperatingSystem]::IsLinux()) { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
    if ([string]::Equals($override, $defaultPath, $comparison)) { return $override }
    try {
        $legacy = Resolve-OperatorConfigAlias -FullPath (Join-Path $repo 'operate/test.config.yml')
        $selected = Resolve-OperatorConfigAlias -FullPath $override
        if ([string]::Equals($selected, $legacy, $comparison)) { return $defaultPath }
    } catch {
        Write-Verbose 'The configuration override links could not be resolved.'
    }
    return $override
}

function Get-YurunaOperatorLocale {
    <#
    .SYNOPSIS
        Resolve the shared immutable locale context on first operator emission.
    #>
    [CmdletBinding()]
    param()
    if (-not $script:OperatorContext) {
        Import-Module (Join-Path $script:OperatorRoot 'framework/runner/modules/Test.Catalog.psm1') -DisableNameChecking
        Import-Module (Join-Path $script:OperatorRoot 'framework/runner/modules/Test.Locale.psm1') -DisableNameChecking
        $language = 'auto'
        $configuration = Get-OperatorConfigPath -ModuleRoot $script:OperatorRoot
        if ($configuration -and [IO.File]::Exists($configuration)) {
            try {
                $match = [regex]::Match([IO.File]::ReadAllText($configuration), '(?m)^language:\s*["'']?([A-Za-z0-9-]+)["'']?\s*(?:#.*)?$')
                if ($match.Success) { $language = $match.Groups[1].Value }
            } catch {
                Write-Verbose 'The configuration language could not be read.'
            }
        }
        $script:OperatorContext = New-LocaleContext -ConfigLanguage $language -ProcessCulture ([Globalization.CultureInfo]::CurrentUICulture.Name)
    }
    return $script:OperatorContext
}

function Resolve-YurunaOperatorProjectLabel {
    <#
    .SYNOPSIS
        Resolve optional project display metadata without changing its stable name.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)]$Entry, [ValidateSet('description', 'displayName')][string]$ScalarKey = 'description')
    $context = Get-YurunaOperatorLocale
    Import-Module (Join-Path $script:OperatorRoot 'framework/runner/modules/Test.SequencePlanner.psm1') -DisableNameChecking
    return Resolve-ProjectLabel -Entry $Entry -ScalarKey $ScalarKey -Locale $context.ResolvedTag
}

function Format-YurunaPasswordPrompt {
    <#
    .SYNOPSIS
        Put only the password label on the last line. Read-Host adds the colon.
    .PARAMETER Bootstrap
        If the language is unknown at module import, use English.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Context, [switch]$Bootstrap)
    if ($Bootstrap -and -not $script:OperatorContext) { return "$Context`nPassword" }
    return "$Context`n$(Format-YurunaOperatorMessage -Key 'automation.prompt_password')"
}

function Write-YurunaPromptLine {
    <#
    .SYNOPSIS
        Show one line of a question on the console, outside the output stream.
    .DESCRIPTION
        A question's lines must reach the operator whatever the caller's
        information preference, and must never join a function's return value.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $Host.UI.WriteLine($Text)
}

function Read-YurunaChoice {
    <#
    .SYNOPSIS
        Ask a question with numbered options; returns the chosen option's number.
    .DESCRIPTION
        Every answer is a number, on every locale. A letter shortcut changes
        with the language, so an operator answering in another one gets it
        wrong, while 1 and 2 read the same to every team. Enter takes the
        default. Any other answer says which numbers are valid and asks again.
        Digits typed in a full-width input mode count as the same digits.

        The caller decides first whether anybody can answer, with
        Test-YurunaCanPrompt or Assert-YurunaPromptable; Test.NoUngatedPrompt
        holds every call site to that.
    .OUTPUTS
        [int] The chosen option's number, from 1.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][string]$Question,
        [Parameter(Mandatory)][string[]]$Option,
        [ValidateRange(1, [int]::MaxValue)][int]$Default = 1
    )
    if ($Default -gt $Option.Count) { throw [ArgumentOutOfRangeException]::new('Default', "Default $Default names no option; there are $($Option.Count).") }
    Write-YurunaPromptLine -Text $Question
    for ($i = 0; $i -lt $Option.Count; $i++) {
        $label = if ($i + 1 -eq $Default) { Format-YurunaOperatorMessage -Key 'automation.prompt_default_option' -Arguments @{ label = $Option[$i] } } else { $Option[$i] }
        Write-YurunaPromptLine -Text ('  [{0}] {1}' -f ($i + 1), $label)
    }
    $choice = Format-YurunaOperatorMessage -Key 'automation.prompt_choice'
    while ($true) {
        $answer = Read-Host $choice
        if ($null -eq $answer) { throw [InvalidOperationException]::new("Input closed while asking: $Question") }
        $answer = $answer.Normalize([Text.NormalizationForm]::FormKC).Trim()
        if (-not $answer) { return $Default }
        $number = 0
        if ([int]::TryParse($answer, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$number) -and
            $number -ge 1 -and $number -le $Option.Count) { return $number }
        Write-YurunaPromptLine -Text (Format-YurunaOperatorMessage -Key 'automation.operator_19cd199193631c68' -Arguments @{ count = "$($Option.Count)" })
    }
}

function Read-YurunaYesNo {
    <#
    .SYNOPSIS
        Ask a yes/no question as [1] Yes and [2] No; returns $true for Yes.
    .DESCRIPTION
        The labels come from the operator's locale; the numbers never change.
        Enter takes the default, which is No unless -DefaultYes.

        -Destructive is for a question whose Yes deletes or stops something.
        Its default is always No, and a Yes counts only once the operator also
        types the confirmation word the prompt shows (CONFIRM in English, the
        same word every time in a locale). Anything else declines. A confirmed
        Yes is acknowledged on the console before the caller acts on it.
    .OUTPUTS
        [bool]
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Question,
        [switch]$DefaultYes,
        [switch]$Destructive
    )
    $option = @((Format-YurunaOperatorMessage -Key 'automation.prompt_yes'), (Format-YurunaOperatorMessage -Key 'automation.prompt_no'))
    $default = if ($DefaultYes -and -not $Destructive) { 1 } else { 2 }
    if ((Read-YurunaChoice -Question $Question -Option $option -Default $default) -ne 1) { return $false }
    if (-not $Destructive) { return $true }
    $word = (Format-YurunaOperatorMessage -Key 'automation.prompt_destructive_word').Normalize([Text.NormalizationForm]::FormKC)
    $typed = Read-Host (Format-YurunaOperatorMessage -Key 'automation.prompt_destructive_confirm' -Arguments @{ word = $word })
    if ($null -eq $typed) { return $false }
    $confirmed = [string]::Equals($typed.Normalize([Text.NormalizationForm]::FormKC).Trim(), $word, [StringComparison]::Ordinal)
    # A destructive action can run for minutes before its next line; saying it
    # started keeps the operator from taking the silence for a hang.
    if ($confirmed) { Write-YurunaPromptLine -Text (Format-YurunaOperatorMessage -Key 'automation.prompt_destructive_confirmed') }
    return $confirmed
}

Export-ModuleMember -Function Format-YurunaOperatorMessage, Format-YurunaPasswordPrompt, Get-YurunaOperatorLocale, Resolve-YurunaOperatorProjectLabel, Read-YurunaChoice, Read-YurunaYesNo
