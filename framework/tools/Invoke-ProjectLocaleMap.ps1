<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42d9c4d7-98cf-45ca-b32b-026a805da91a
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna globalization project locale map source hash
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

<#
.SYNOPSIS
    Validate project-authored display locale maps and their source hashes.
.DESCRIPTION
    The normal mode is read-only. It finds displayNameLocalized and
    descriptionLocalized beside their required English scalars, validates a
    normalized record with the checked-in JSON Schema, requires canonical
    bounded locale tags and values, and compares each translation with the
    scalar hash recorded by path, field path and locale.

    A source edit cannot bless its own translation. The only write mode is
    -AcceptTranslation, which requires an exact path/field/locale and
    advances only that sidecar row. An accepted row carries no origin; with
    -Machine the row is recorded as a machine translation ("origin": "machine").
.PARAMETER ProjectRoot
    Project checkout or staged public project tree.
.PARAMETER AcceptTranslation
    Explicitly accept one translation against its current English scalar.
.PARAMETER Machine
    With -AcceptTranslation, record the row as a machine translation.
.PARAMETER PseudoFixturePath
    Write a deterministic test-only fixture whose qps-Ploc and qps-Plocm map
    values are derived from the current official English scalars. The fixture
    is written only after the maps and source-hash sidecar pass validation; it
    never copies or promotes a project translation.
.EXAMPLE
    pwsh framework/tools/Invoke-ProjectLocaleMap.ps1 -ProjectRoot ../yuruna-project -Quiet
.EXAMPLE
    pwsh framework/tools/Invoke-ProjectLocaleMap.ps1 -ProjectRoot ../yuruna-project
      -AcceptTranslation -ProjectPath example/website/test/website.ubuntu26.warm.yml
      -FieldPath /description -Locale pt-BR
#>

[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Check')]
param(
    [string]$ProjectRoot,
    [string]$SidecarPath,
    [switch]$Quiet,
    [Parameter(ParameterSetName = 'Check')][string]$PseudoFixturePath,
    [Parameter(Mandatory, ParameterSetName = 'Accept')][switch]$AcceptTranslation,
    [Parameter(Mandatory, ParameterSetName = 'Accept')][string]$ProjectPath,
    [Parameter(Mandatory, ParameterSetName = 'Accept')][string]$FieldPath,
    [Parameter(Mandatory, ParameterSetName = 'Accept')][string]$Locale,
    [Parameter(ParameterSetName = 'Accept')][switch]$Machine
)

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
if (-not $ProjectRoot) { $ProjectRoot = Join-Path (Split-Path -Parent $RepoRoot) 'yuruna-project' }
if (-not (Test-Path -LiteralPath $ProjectRoot -PathType Container)) {
    Write-Output "Invoke-ProjectLocaleMap: project root not found: $ProjectRoot"
    exit 2
}
if (-not $SidecarPath) { $SidecarPath = Join-Path $ProjectRoot 'globalization/project-locale-source-hashes.json' }

$mapSchema = Join-Path $RepoRoot 'framework/localization/schema/project-locale-map.schema.json'
$sidecarSchema = Join-Path $RepoRoot 'framework/localization/schema/project-locale-source-hashes.schema.json'
foreach ($required in @($mapSchema, $sidecarSchema)) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
        Write-Output "Invoke-ProjectLocaleMap: required schema not found: $required"
        exit 2
    }
}

if (-not (Get-Command ConvertFrom-Yaml -ErrorAction SilentlyContinue)) {
    try { Import-Module powershell-yaml -ErrorAction Stop }
    catch {
        Write-Output 'Invoke-ProjectLocaleMap: powershell-yaml is unavailable; project YAML cannot be validated.'
        exit 2
    }
}
# The schema reporter is shared with the catalog compiler through the exchange
# module and names a violation on every PowerShell. A tree that carries this
# tool without the module keeps Test-Json's own answer, which on PowerShell
# 7.6.7 omits the location of a violation nested below the first level.
$exchangeModule = Join-Path $RepoRoot 'framework/runner/modules/Test.LocalizationExchange.psm1'
if (Test-Path -LiteralPath $exchangeModule) {
    Import-Module $exchangeModule -DisableNameChecking
} else {
    function Get-YurunaJsonSchemaError {
        param([Parameter(Mandatory)][string]$Json, [Parameter(Mandatory)][string]$SchemaFile)
        $reported = $null
        try {
            if (Test-Json -Json $Json -SchemaFile $SchemaFile -ErrorAction SilentlyContinue -ErrorVariable reported) { return $null }
        } catch { return [string]$_.Exception.Message }
        if (@($reported).Count -gt 0) { return [string]$reported[0].Exception.Message }
        return 'The JSON is not valid with the schema, and this PowerShell reported no location for the violation.'
    }
}

$script:Finding = [Collections.Generic.List[string]]::new()
$script:Map = [Collections.Generic.List[object]]::new()
$script:Expected = [ordered]@{}

function Add-MapFinding {
    param([Parameter(Mandatory)][string]$Message)
    $script:Finding.Add($Message)
}

function Test-Dictionary {
    param([AllowNull()]$Value)
    return $Value -is [System.Collections.IDictionary]
}

function Get-DictionaryValue {
    param([Parameter(Mandatory)]$Dictionary, [Parameter(Mandatory)][string]$Key)
    if ($Dictionary -is [System.Collections.IDictionary]) { return $Dictionary[$Key] }
    return $null
}

function Test-DictionaryKey {
    param([Parameter(Mandatory)]$Dictionary, [Parameter(Mandatory)][string]$Key)
    return ($Dictionary -is [System.Collections.IDictionary] -and $Dictionary.Contains($Key))
}

function Get-ProjectUnicodeScalarCount {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $count = 0
    foreach ($rune in $Text.EnumerateRunes()) { $count++ }
    return $count
}

function ConvertTo-CanonicalProjectTag {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Tag)
    $text = $Tag.Trim() -replace '_', '-'
    if (-not $text -or $text.Length -gt 35 -or $text -cnotmatch '^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$') { return '' }
    $parts = $text.Split('-')
    $out = $parts[0].ToLowerInvariant()
    for ($i = 1; $i -lt $parts.Count; $i++) {
        if ($parts[$i].Length -eq 2) { $out += '-' + $parts[$i].ToUpperInvariant() }
        elseif ($parts[$i].Length -eq 4) {
            $out += '-' + $parts[$i].Substring(0, 1).ToUpperInvariant() + $parts[$i].Substring(1).ToLowerInvariant()
        } else { $out += '-' + $parts[$i].ToLowerInvariant() }
    }
    return $out
}

function ConvertTo-PointerSegment {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)
    return $Value.Replace('~', '~0').Replace('/', '~1')
}

function Get-ScalarSourceHash {
    param([Parameter(Mandatory)][string]$Scalar)
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($Scalar.Normalize([Text.NormalizationForm]::FormC))
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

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

$script:PseudoProtected = [regex]::new(
    '^(?:\{[A-Za-z][A-Za-z0-9]*\}|<[^>]+>|https?://[^\s]+|(?:Ctrl|Alt|Shift|Cmd|Command|Option)(?:\+[A-Za-z0-9]+)+|(?:[A-Za-z0-9_-]+\.)+[A-Za-z0-9_-]+|/[A-Za-z0-9_./-]+)',
    [Text.RegularExpressions.RegexOptions]::CultureInvariant)

function ConvertTo-ProjectPseudoText {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text, [switch]$Mirrored)

    $out = [Text.StringBuilder]::new()
    $i = 0
    while ($i -lt $Text.Length) {
        $protected = $script:PseudoProtected.Match($Text.Substring($i))
        if ($protected.Success) {
            [void]$out.Append($protected.Value)
            $i += $protected.Length
            continue
        }
        $character = [string]$Text[$i]
        $lower = $character.ToLowerInvariant()
        if ($script:PseudoMap.ContainsKey($lower)) {
            $mapped = $script:PseudoMap[$lower]
            if ($character -cne $lower) { $mapped = $mapped.ToUpperInvariant() }
            [void]$out.Append($mapped)
        } else {
            [void]$out.Append($character)
        }
        $i++
    }

    $pad = '~' * [Math]::Max(1, [int][Math]::Ceiling($Text.Length * 0.4))
    if ($Mirrored) { return "[!$([char]0x202E)$out$([char]0x202C) $pad]" }
    return "[$out $pad]"
}

function Add-NormalizedMap {
    param(
        [Parameter(Mandatory)][string]$RelativePath,
        [Parameter(Mandatory)][AllowEmptyString()][string]$ObjectPath,
        [Parameter(Mandatory)]$Node,
        [Parameter(Mandatory)][ValidateSet('displayName', 'description')][string]$ScalarField
    )

    $mapKey = $ScalarField + 'Localized'
    if (-not (Test-DictionaryKey -Dictionary $Node -Key $mapKey)) { return }
    $fieldPath = $ObjectPath + '/' + (ConvertTo-PointerSegment $ScalarField)
    $label = "$RelativePath#$fieldPath"
    if (-not (Test-DictionaryKey -Dictionary $Node -Key $ScalarField)) {
        Add-MapFinding "$label has $mapKey without its required English scalar"
        return
    }
    $scalarValue = Get-DictionaryValue -Dictionary $Node -Key $ScalarField
    if ($scalarValue -isnot [string] -or [string]::IsNullOrWhiteSpace($scalarValue)) {
        Add-MapFinding "$label English scalar is not a non-empty string"
        return
    }
    $max = if ($ScalarField -eq 'displayName') { 160 } else { 2000 }
    $scalar = $scalarValue.Normalize([Text.NormalizationForm]::FormC)
    if ((Get-ProjectUnicodeScalarCount -Text $scalar) -gt $max) {
        Add-MapFinding "$label English scalar exceeds the $max Unicode-scalar bound"
        return
    }
    $localized = Get-DictionaryValue -Dictionary $Node -Key $mapKey
    if (-not (Test-Dictionary -Value $localized)) {
        Add-MapFinding "$label $mapKey is not a locale map"
        return
    }
    $keys = @($localized.Keys | ForEach-Object { [string]$_ } | Sort-Object)
    if ($keys.Count -lt 1 -or $keys.Count -gt 16) {
        Add-MapFinding "$label $mapKey has $($keys.Count) entries; the bound is 1..16"
        return
    }
    $normalized = [ordered]@{}
    foreach ($tag in $keys) {
        $canonical = ConvertTo-CanonicalProjectTag -Tag $tag
        if (-not $canonical) {
            Add-MapFinding "$label locale '$tag' is not a bounded BCP 47 tag"
            continue
        }
        if ($tag -cne $canonical) {
            Add-MapFinding "$label locale '$tag' is not canonical; write '$canonical'"
            continue
        }
        if ($canonical -ceq 'en-US') {
            Add-MapFinding "$label declares en-US in the map; English belongs only in the scalar"
            continue
        }
        $value = Get-DictionaryValue -Dictionary $localized -Key $tag
        if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value)) {
            Add-MapFinding "$label locale '$tag' is not a non-empty string within $max characters"
            continue
        }
        $normalizedValue = $value.Normalize([Text.NormalizationForm]::FormC)
        if ((Get-ProjectUnicodeScalarCount -Text $normalizedValue) -gt $max) {
            Add-MapFinding "$label locale '$tag' is not a non-empty string within $max Unicode scalars"
            continue
        }
        $normalized[$canonical] = $normalizedValue
        $identity = "$RelativePath|$fieldPath|$canonical"
        if ($script:Expected.Contains($identity)) {
            Add-MapFinding "$label locale '$canonical' has duplicate path/field/locale identity"
            continue
        }
        $script:Expected[$identity] = [ordered]@{
            path = $RelativePath
            fieldPath = $fieldPath
            locale = $canonical
            sourceHash = Get-ScalarSourceHash -Scalar $scalar
        }
    }

    $record = [ordered]@{
        schema = 'yuruna.project-locale-map/v1'
        path = $RelativePath
        fieldPath = $fieldPath
        scalarField = $ScalarField
        scalar = $scalar
        localized = $normalized
    }
    try {
        $json = $record | ConvertTo-Json -Depth 10 -Compress
        $schemaError = Get-YurunaJsonSchemaError -Json $json -SchemaFile $mapSchema
        if ($schemaError) { Add-MapFinding "$label does not satisfy project-locale-map.schema.json: $schemaError" }
    } catch {
        Add-MapFinding "$label does not satisfy project-locale-map.schema.json: $($_.Exception.Message)"
    }
    $script:Map.Add($record)
}

function Find-ProjectMap {
    param(
        [Parameter(Mandatory)][string]$RelativePath,
        [Parameter(Mandatory)][AllowEmptyString()][string]$ObjectPath,
        [AllowNull()]$Node
    )

    if ($Node -is [System.Collections.IDictionary]) {
        foreach ($field in @('displayName', 'description')) {
            Add-NormalizedMap -RelativePath $RelativePath -ObjectPath $ObjectPath -Node $Node -ScalarField $field
        }
        foreach ($key in @($Node.Keys | ForEach-Object { [string]$_ } | Sort-Object)) {
            if ($key -in @('displayNameLocalized', 'descriptionLocalized')) { continue }
            $child = $Node[$key]
            $path = $ObjectPath + '/' + (ConvertTo-PointerSegment $key)
            Find-ProjectMap -RelativePath $RelativePath -ObjectPath $path -Node $child
        }
        return
    }
    if ($Node -is [System.Collections.IEnumerable] -and $Node -isnot [string]) {
        $index = 0
        foreach ($child in @($Node)) {
            $segment = [string]$index
            if ($child -is [System.Collections.IDictionary] -and $child.Contains('name') -and $child['name']) {
                $segment = 'name=' + (ConvertTo-PointerSegment ([string]$child['name']))
            }
            Find-ProjectMap -RelativePath $RelativePath -ObjectPath ($ObjectPath + '/' + $segment) -Node $child
            $index++
        }
    }
}

$yamlFiles = @()
$gitDir = Join-Path $ProjectRoot '.git'
if (Test-Path -LiteralPath $gitDir) {
    Push-Location $ProjectRoot
    try {
        # A pre-commit gate must see the candidate a contributor has not added
        # yet. --exclude-standard still honors the project's explicit ignored
        # and generated-file policy, while -Unique prevents a staged/working
        # path from being visited twice.
        $yamlFiles = @(& git ls-files --cached --others --exclude-standard -- '*.yml' '*.yaml' |
            Sort-Object -Unique)
    }
    finally { Pop-Location }
} else {
    $yamlFiles = @(Get-ChildItem -LiteralPath $ProjectRoot -Recurse -File -Include '*.yml', '*.yaml' |
        Sort-Object FullName | ForEach-Object { ([IO.Path]::GetRelativePath($ProjectRoot, $_.FullName)) -replace '\\', '/' })
}

foreach ($relative in $yamlFiles) {
    $full = Join-Path $ProjectRoot $relative
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
    $text = [IO.File]::ReadAllText($full)
    # Some tracked YAML is a Helm template rather than a standalone YAML
    # document. Parse every candidate map, including quoted YAML keys, while
    # leaving unrelated template sources to their own renderer/validator.
    if ($text -notmatch '(?m)(?:^\s*|[,{]\s*)(?:["'']?(?:displayName|description)Localized["'']?)\s*:') { continue }
    try {
        $document = ConvertFrom-Yaml -Yaml $text -Ordered
        Find-ProjectMap -RelativePath ($relative -replace '\\', '/') -ObjectPath '' -Node $document
    } catch {
        Add-MapFinding "$relative cannot be parsed as YAML: $($_.Exception.Message)"
    }
}

$sidecar = $null
$acceptedSidecarJson = ''
$acceptedIdentity = ''
$acceptedRow = $null
if (-not (Test-Path -LiteralPath $SidecarPath -PathType Leaf)) {
    if ($script:Expected.Count -gt 0) {
        Add-MapFinding "required source-hash sidecar is missing: $SidecarPath"
    } else {
        $sidecar = [ordered]@{
            schema = 'yuruna.project-locale-source-hashes/v1'
            hashAlgorithm = 'sha256-utf8-nfc-scalar-v1'
            entries = @()
        }
    }
} else {
    try {
        $sidecarText = [IO.File]::ReadAllText($SidecarPath)
        $schemaError = Get-YurunaJsonSchemaError -Json $sidecarText -SchemaFile $sidecarSchema
        if ($schemaError) { throw $schemaError }
        $sidecar = ConvertFrom-Json -InputObject $sidecarText -AsHashtable
    } catch {
        Add-MapFinding "source-hash sidecar is invalid: $($_.Exception.Message)"
    }
}

if ($AcceptTranslation) {
    $ProjectPath = $ProjectPath -replace '\\', '/'
    $canonicalLocale = ConvertTo-CanonicalProjectTag -Tag $Locale
    if ($canonicalLocale -cne $Locale) {
        Add-MapFinding "accept locale '$Locale' is not canonical"
    }
    $identity = "$ProjectPath|$FieldPath|$canonicalLocale"
    if (-not $script:Expected.Contains($identity)) {
        Add-MapFinding "no project translation has identity $identity"
    } elseif (-not $sidecar) {
        Add-MapFinding 'the sidecar could not be read, so no translation can be accepted'
    } else {
        # The row is spelled the way the map spells it, and matched ordinally,
        # because the writer matches ordinally too: a lookup that folded case
        # here would validate a replacement the writer then appends as a second
        # row.
        $expectedRow = $script:Expected[$identity]
        $identity = "$($expectedRow.path)|$($expectedRow.fieldPath)|$($expectedRow.locale)"
        $replacement = [ordered]@{
            path = [string]$expectedRow.path
            fieldPath = [string]$expectedRow.fieldPath
            locale = [string]$expectedRow.locale
            sourceHash = $expectedRow.sourceHash
        }
        if ($Machine) { $replacement['origin'] = 'machine' }
        $newEntries = [Collections.Generic.List[object]]::new()
        $replaced = $false
        foreach ($entry in @($sidecar.entries)) {
            $entryIdentity = "$($entry.path)|$($entry.fieldPath)|$($entry.locale)"
            if ($entryIdentity -ceq $identity) {
                $newEntries.Add($replacement)
                $replaced = $true
            } else { $newEntries.Add($entry) }
        }
        if (-not $replaced) { $newEntries.Add($replacement) }
        $sidecar.entries = @($newEntries | Sort-Object { $_.path }, { $_.fieldPath }, { $_.locale })
        $json = ($sidecar | ConvertTo-Json -Depth 10).Replace("`r`n", "`n").TrimEnd() + "`n"
        $schemaError = Get-YurunaJsonSchemaError -Json $json -SchemaFile $sidecarSchema
        if ($schemaError) { Add-MapFinding "the candidate source-hash sidecar does not satisfy its schema: $schemaError" }
        if ($script:Finding.Count -eq 0) {
            # Hold the candidate in memory until the complete-sidecar pass
            # below proves uniqueness, no orphans, no missing rows and no stale
            # sibling. A failed acceptance must leave the authority bytes alone.
            $acceptedSidecarJson = $json
            $acceptedIdentity = $identity
            $acceptedRow = $replacement
        }
    }
}

if ($sidecar) {
    $seen = @{}
    foreach ($entry in @($sidecar.entries)) {
        $identity = "$($entry.path)|$($entry.fieldPath)|$($entry.locale)"
        if ($seen.ContainsKey($identity)) {
            Add-MapFinding "source-hash sidecar repeats $identity"
            continue
        }
        $seen[$identity] = $true
        if (-not $script:Expected.Contains($identity)) {
            Add-MapFinding "source-hash sidecar has no matching project map for $identity"
            continue
        }
        $expectedHash = [string]$script:Expected[$identity].sourceHash
        if ([string]$entry.sourceHash -cne $expectedHash) {
            Add-MapFinding "$identity is stale; expected sourceHash $expectedHash"
        }
    }
    foreach ($identity in $script:Expected.Keys) {
        if (-not $seen.ContainsKey($identity)) {
            Add-MapFinding "source-hash sidecar has no row for $identity"
        }
    }
}

if ($acceptedSidecarJson -and $script:Finding.Count -eq 0 -and
    $PSCmdlet.ShouldProcess($acceptedIdentity, 'accept translation against current English scalar')) {
    $parent = Split-Path -Parent $SidecarPath
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    # The sidecar row writer is shared with the localization exchange, so every
    # writer of a project row produces the same bytes. Imported globally here
    # for the writer; the read-only check tolerates a tree without the module.
    Import-Module (Join-Path $RepoRoot 'framework/runner/modules/Test.LocalizationExchange.psm1') -Force -Global -DisableNameChecking
    Set-ProjectSidecarRow -SidecarPath $SidecarPath -Path $acceptedRow.path -FieldPath $acceptedRow.fieldPath `
        -Locale $acceptedRow.locale -SourceHash $acceptedRow.sourceHash -Machine:$Machine
    if (-not $Quiet) { Write-Output ("ACCEPTED $acceptedIdentity" + $(if ($Machine) { ' as a machine translation' } else { '' })) }
}

if ($PseudoFixturePath -and $script:Finding.Count -eq 0) {
    $fixtureEntries = [Collections.Generic.List[object]]::new()
    foreach ($mapRecord in @($script:Map | Sort-Object { $_.path }, { $_.fieldPath })) {
        $localized = [ordered]@{
            'qps-Ploc' = ConvertTo-ProjectPseudoText -Text ([string]$mapRecord.scalar)
            'qps-Plocm' = ConvertTo-ProjectPseudoText -Text ([string]$mapRecord.scalar) -Mirrored
        }
        $normalized = [ordered]@{
            schema = 'yuruna.project-locale-map/v1'
            path = [string]$mapRecord.path
            fieldPath = [string]$mapRecord.fieldPath
            scalarField = [string]$mapRecord.scalarField
            scalar = [string]$mapRecord.scalar
            localized = $localized
        }
        try {
            $normalizedJson = $normalized | ConvertTo-Json -Depth 10 -Compress
            $schemaError = Get-YurunaJsonSchemaError -Json $normalizedJson -SchemaFile $mapSchema
            if ($schemaError) {
                Add-MapFinding "$($mapRecord.path)#$($mapRecord.fieldPath) produced an invalid pseudo locale map: $schemaError"
                continue
            }
        } catch {
            Add-MapFinding "$($mapRecord.path)#$($mapRecord.fieldPath) produced an invalid pseudo locale map: $($_.Exception.Message)"
            continue
        }
        $fixtureEntries.Add([ordered]@{
            path = $normalized.path
            fieldPath = $normalized.fieldPath
            scalarField = $normalized.scalarField
            scalar = $normalized.scalar
            sourceHash = Get-ScalarSourceHash -Scalar $normalized.scalar
            localized = $normalized.localized
        })
    }

    if ($script:Finding.Count -eq 0) {
        $fixture = [ordered]@{
            schema = 'yuruna.project-locale-pseudo-fixture/v1'
            hashAlgorithm = 'sha256-utf8-nfc-scalar-v1'
            locales = @('qps-Ploc', 'qps-Plocm')
            entries = @($fixtureEntries)
        }
        $fixtureJson = ($fixture | ConvertTo-Json -Depth 10).Replace("`r`n", "`n").TrimEnd() + "`n"
        if ($PSCmdlet.ShouldProcess($PseudoFixturePath, 'write ephemeral project pseudo-locale fixture')) {
            $fixtureParent = Split-Path -Parent $PseudoFixturePath
            if ($fixtureParent -and -not (Test-Path -LiteralPath $fixtureParent)) {
                New-Item -ItemType Directory -Path $fixtureParent -Force | Out-Null
            }
            $fixtureTemp = "$PseudoFixturePath.tmp"
            [IO.File]::WriteAllText($fixtureTemp, $fixtureJson, [Text.UTF8Encoding]::new($false))
            Move-Item -LiteralPath $fixtureTemp -Destination $PseudoFixturePath -Force
            if (-not $Quiet) { Write-Output "WROTE $PseudoFixturePath" }
        }
    }
}

foreach ($finding in $script:Finding) { Write-Output "FINDING: $finding" }
Write-Output "Invoke-ProjectLocaleMap: $($script:Map.Count) map(s), $($script:Expected.Count) translation(s), $($script:Finding.Count) finding(s)."
if ($script:Finding.Count -gt 0) { exit 1 }
exit 0
