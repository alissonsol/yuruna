<#PSScriptInfo
.VERSION 2026.12.14
.GUID 421a9ea0-8a3a-4785-ba40-4c509bf9d976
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

# See https://yuruna.link/4213a0b3-0168
$script:DollarSentinel = [char]0xE000

# See https://yuruna.link/4213a0b3-0169
function Invoke-ExtensionExpression {
    <#
    .SYNOPSIS
        Invokes a single extension method and returns its value.
    .DESCRIPTION
        Lazily imports Test.Extension, resolves the active extension for
        the given area, locates the named method, and dispatches it with
        ArgList. Each call runs fresh with no caching, so value-producing
        reads such as ${ext:authentication.NewRandomPassword()} return a
        new value every time.
    #>
    param(
        [Parameter(Mandatory)][string]$Area,
        [Parameter(Mandatory)][string]$Method,
        [string[]]$ArgList = @()
    )
    $loaderPath = Join-Path $PSScriptRoot 'Test.Extension.psm1'
    if (Test-Path $loaderPath) {
        Import-Module $loaderPath -Global -Force -Verbose:$false
    }
    $names = @(Get-ActiveExtensionName -Area $Area)
    $extName = $names[0]
    [void](Import-Extension -Area $Area)
    $cmd = Resolve-ExtensionMethod -Area $Area -ExtensionName $extName -Method $Method
    if ($ArgList.Count -eq 0) { return (& $cmd) }
    return (& $cmd @ArgList)
}

# Resolves `${ext:area.Method(arg1, arg2)}` occurrences in $Text. Nested
# `${var}` inside args are expanded first, then the call is invoked
# fresh on every match. Plain `${var}` substitution remains the
# responsibility of the surrounding regex pass.
function Expand-ExtensionExpression {
    <#
    .SYNOPSIS
        Resolves ${ext:area.Method(args)} expressions in a text string.
    .DESCRIPTION
        Matches each inline extension expression, expands any nested
        ${var} placeholders inside its argument list against the supplied
        Variables table, restores escaped dollars, then invokes the
        extension fresh per match. Text without an ${ext: marker is
        returned unchanged.
    #>
    param([string]$Text, [hashtable]$Variables)
    if (-not $Text -or -not $Text.Contains('${ext:')) { return $Text }
    # Pre-materialize the variable map keys for the MatchEvaluator closure
    # below -- the analyzer cannot see references through [regex]::Replace's
    # script block, so binding $vars here keeps the parameter explicitly used.
    $vars = $Variables
    $sentinel = $script:DollarSentinel
    # Area name allows hyphens (e.g. stash-service, caching-proxy-parser-service) --
    # extension directories are hyphenated, so [A-Za-z0-9_] alone would leave
    # ${ext:stash-service.Method()} unmatched and pass through verbatim.
    $pattern = '\$\{ext:([A-Za-z0-9_-]+)\.([A-Za-z][A-Za-z0-9_-]*)\(([^)]*)\)\}'
    return [regex]::Replace($Text, $pattern, {
        param($m)
        $area    = $m.Groups[1].Value
        $method  = $m.Groups[2].Value
        $rawArgs = $m.Groups[3].Value
        $argList = @()
        if ($rawArgs.Trim() -ne '') {
            foreach ($raw in ($rawArgs -split ',')) {
                $a = $raw.Trim()
                # Expand inner ${var} so e.g. ${ext:authentication.GetPassword(${username})}
                # resolves to GetPassword('yauser1') before the call.
                $a = Expand-VarPlaceholder -Text $a -Variables $vars
                # Restore any $$ escapes the caller had in the arg text
                # so the extension sees the user's intended literal `$`,
                # not the internal sentinel.
                $argList += $a.Replace($sentinel, '$')
            }
        }
        $value = [string](Invoke-ExtensionExpression -Area $area -Method $method -ArgList $argList)
        if (Get-Command Register-SequenceSecretFromExtension -ErrorAction SilentlyContinue) {
            $null = Register-SequenceSecretFromExtension -Area $area -Value $value
        }
        return $value
    })
}

# Resolve each ${name} placeholder against $Variables in a single regex pass: the
# MatchEvaluator returns the value literally (no -replace $1-backreference surprise)
# and substituted text is not re-scanned, so a value containing "${other}" is never
# re-expanded and the result is order-independent. Unknown names are left verbatim.
# Shared by Expand-Variable and the ${ext:...} argument expansion in Expand-ExtensionExpression.
function Expand-VarPlaceholder {
    param([string]$Text, [hashtable]$Variables)
    # Bind to a local the MatchEvaluator closure below captures; the analyzer cannot
    # see references through [regex]::Replace's script block, so this keeps $Variables used.
    $vars = $Variables
    return [regex]::Replace($Text, '\$\{([^}]+)\}', {
            param($m)
            $name = $m.Groups[1].Value
            if ($vars.ContainsKey($name)) { [string]$vars[$name] } else { $m.Value }
        })
}

function Expand-Variable {
    <#
    .SYNOPSIS
        Substitutes ${var} and ${ext:...} placeholders in step text.
    .DESCRIPTION
        Hides $$-escaped dollars behind a sentinel, resolves ${ext:...}
        expressions first so their arguments see the current Variables
        table, then literally replaces each ${var} placeholder with its
        value, and finally restores the escaped dollars as plain $
        characters.
    #>
    param([string]$Text, [hashtable]$Variables)
    if ($null -eq $Text) { return $Text }
    # Escape pass: $$ -> sentinel hides escaped dollars from both the
    # ${ext:...} regex and the ${var} text replacement below. The
    # closing sentinel -> $ pass at the end restores them. So $${foo}
    # survives as literal "${foo}", and $$$${foo} survives as "$${foo}".
    $result = $Text.Replace('$$', $script:DollarSentinel)
    # ${ext:...} expressions are resolved first so any ${var} placeholders
    # inside their args see the current Variables table.
    $result = Expand-ExtensionExpression -Text $result -Variables $Variables
    $result = Expand-VarPlaceholder -Text $result -Variables $Variables
    return $result.Replace($script:DollarSentinel, '$')
}

Export-ModuleMember -Function Expand-Variable, Expand-ExtensionExpression, Invoke-ExtensionExpression
