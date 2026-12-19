<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4213717a-c9d8-4963-a773-bbe6c4201235
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna globalization reference fixture parity en-US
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
    Capture and compare the stable en-US text of every reference surface.
.DESCRIPTION
    Translation begins by freezing what the English actually says. Without a
    recorded reference, an edit to a message reaches the translated catalogs as
    a silent divergence: the pt-BR text still renders, still passes its schema,
    and now answers a question the English no longer asks.

    This records one normalized capture per row and compares later runs against
    it. Every row comes from a shipping producer -- the real tools, the real
    generated-page exporter, the real message adapter -- so a fixture cannot
    drift from the code by being a transcription of it.

    Normalization removes only what changes between two runs of unchanged
    code: clock readings, hostnames and addresses, absolute paths, generated
    identifiers, terminal color, and line endings. It deliberately does not
    touch words. A value becomes a token; a sentence stays a sentence, so a
    reworded message is drift and is reported as drift.

    Row ordering inside a capture is preserved unless the row declares
    `sortLines`, which is for producers whose output order is a scheduling
    accident rather than content.
.PARAMETER Root
    The default is the root of this repository.
.PARAMETER ProjectRoot
    The paired project checkout. Defaults to the sibling yuruna-project.
.PARAMETER ID
    Limit the run to these row identifiers. Every row runs by default.
.PARAMETER Update
    Rewrite the recorded captures from the current producers instead of
    comparing against them.
.PARAMETER FixtureRoot
    Where the recorded captures live. Defaults to the tracked location; a copy
    elsewhere lets a caller test the comparison itself.
.PARAMETER Quiet
    Report only the summary line and any drift.
.OUTPUTS
    A summary line. Exit 0 when every row matches, 2 on drift or a missing
    capture, 1 when a producer could not run.
.EXAMPLE
    pwsh framework/tools/Invoke-ReferenceFixture.ps1
.EXAMPLE
    pwsh framework/tools/Invoke-ReferenceFixture.ps1 -Update
#>

[CmdletBinding()]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
    Justification = 'Quiet is read by the private Write-Line helper; ScriptAnalyzer does not follow that dynamic script scope.')]
param(
    [string]$Root,
    [string[]]$ID,
    [switch]$Update,
    [string]$FixtureRoot,
    [switch]$Quiet,
    [string]$ProjectRoot
)

$ErrorActionPreference = 'Stop'

if (-not $Root) { $Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot) }
$Root = [IO.Path]::GetFullPath($Root)
if (-not $ProjectRoot) { $ProjectRoot = Join-Path (Split-Path -Parent $Root) 'yuruna-project' }
$ProjectRoot = [IO.Path]::GetFullPath($ProjectRoot)
if (-not $FixtureRoot) { $FixtureRoot = Join-Path $Root 'framework/localization/fixtures/reference' }
$FixtureRoot = [IO.Path]::GetFullPath($FixtureRoot)

$script:ManifestPath = Join-Path $FixtureRoot 'manifest.json'
$script:PowerShellPath = (Get-Process -ID $PID).Path
$script:Problem = [Collections.Generic.List[string]]::new()

function Write-Line {
    param([string]$Text = '')
    if (-not $Quiet) { Write-Information $Text -InformationAction Continue }
}

function New-ReferenceDocumentReviewFixture {
    <#
    .SYNOPSIS
        Build private document roots for the shipping review producer.
    .OUTPUTS
        [hashtable] Root, ProjectRoot and Manifest for the disposable fixture.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Builds only the disposable reference fixture requested by its caller.')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$SourceRoot, [Parameter(Mandatory)][string]$Directory)

    $base = [IO.Path]::GetFullPath($Directory)
    $sourceBase = [IO.Path]::GetFullPath($SourceRoot).TrimEnd([IO.Path]::DirectorySeparatorChar)
    $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    if ($base.Equals($sourceBase, $comparison) -or $base.StartsWith($sourceBase + [IO.Path]::DirectorySeparatorChar, $comparison)) {
        throw 'The document review fixture must be outside the source repository.'
    }
    $documentRoot = Join-Path $base 'yuruna'
    $projectRoot = Join-Path $base 'yuruna-project'
    $null = New-Item -ItemType Directory -Path $documentRoot, $projectRoot -Force
    foreach ($relative in @('framework/tools/Test-DocTranslation.ps1', 'framework/runner/modules/Test.LocalizationExchange.psm1', 'framework/runner/modules/Test.CanonicalJson.psm1')) {
        $destination = Join-Path $documentRoot $relative
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force
        [IO.File]::Copy((Join-Path $SourceRoot $relative), $destination, $true)
    }
    Import-Module (Join-Path $SourceRoot 'framework/runner/modules/Test.LocalizationExchange.psm1') -Force -Global -DisableNameChecking
    $loaded = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText((Join-Path $SourceRoot 'framework/localization/manifests/doc-translations.json')))
    # The recorded capture fixes this fixture's subset and synthetic review states.
    $captured = [IO.File]::ReadAllLines((Join-Path $SourceRoot 'framework/localization/fixtures/reference/en-US/cli-document-review-clean.txt'))
    $expected = [ordered]@{}
    foreach ($line in $captured) {
        if ($line -match '^ok\s+(?<repo>yuruna|yuruna-project)/(?<source>.+) \(pt-BR, (?<state>accepted|machine translation)\)$') {
            $key = "$($Matches['repo'])|$($Matches['source'])|pt-BR"
            $expected[$key] = if ($Matches['state'] -ceq 'machine translation') { 'machine' } else { '' }
        }
    }
    if ($expected.Count -ne 13) { throw 'The document reference capture must name exactly 13 fixture sources.' }
    $selected = @($loaded.documents | Where-Object { $expected.Contains("$($_.repo)|$($_.source)|$($_.locale)") })
    if ($selected.Count -ne $expected.Count) { throw 'An original document reference source is absent from the real manifest.' }
    $rows = @(foreach ($document in $selected) {
        $ownerRoot = switch ([string]$document.repo) {
            'yuruna' { $documentRoot }
            'yuruna-project' { $projectRoot }
            default { throw "Unknown document fixture repository: $($document.repo)" }
        }
        $files = @([string]$document.source, [string]$document.translated)
        foreach ($relative in $files) {
            $full = [IO.Path]::GetFullPath((Join-Path $ownerRoot $relative))
            if (-not $full.StartsWith($ownerRoot + [IO.Path]::DirectorySeparatorChar, $comparison)) {
                throw 'A document fixture path escaped its private repository.'
            }
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $full) -Force
            $text = if ($relative -ceq [string]$document.source) {
                "# Reference source for $($document.repo)/$($document.source)`n"
            } else { "# Documento de referencia para $($document.repo)/$($document.source)`n" }
            [IO.File]::WriteAllText($full, $text, [Text.UTF8Encoding]::new($false))
        }
        # Synthetic review states stay fixed when real review provenance advances;
        # they describe these fixture texts and never accept a real translation.
        $row = [ordered]@{
            repo = [string]$document.repo
            source = [string]$document.source
            locale = [string]$document.locale
            translated = [string]$document.translated
            sourceHash = Get-LocalizationDocumentHash -FullPath (Join-Path $ownerRoot ([string]$document.source))
        }
        if ($expected["$($document.repo)|$($document.source)|$($document.locale)"] -ceq 'machine') {
            $row['origin'] = 'machine'
        }
        $row
    })
    $manifestPath = Join-Path $base 'doc-translations.json'
    $json = ConvertTo-Json -InputObject ([ordered]@{ schema = $loaded.schema; documents = $rows }) -Depth 8
    [IO.File]::WriteAllText($manifestPath, $json + "`n", [Text.UTF8Encoding]::new($false))
    $paths = [string[]]@($selected | ForEach-Object { "$($_.repo):$($_.source)" })
    return @{ Root = $documentRoot; ProjectRoot = $projectRoot; Manifest = $manifestPath; Paths = $paths }
}

function ConvertTo-ReferenceDocumentReviewCommand {
    <# .SYNOPSIS
    Bind the private reference subset through the shipping checker's Path array.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][hashtable]$Fixture)
    $quote = { param([string]$Value) "'" + $Value.Replace("'", "''") + "'" }
    $tool = & $quote (Join-Path $Fixture.Root 'framework/tools/Test-DocTranslation.ps1')
    $manifest = & $quote ([string]$Fixture.Manifest)
    $project = & $quote ([string]$Fixture.ProjectRoot)
    $paths = @($Fixture.Paths | ForEach-Object { & $quote ([string]$_) }) -join ', '
    # -File cannot bind this string array without flattening it to one pattern.
    return "& $tool -Manifest $manifest -ProjectRoot $project -Path @($paths); exit `$LASTEXITCODE"
}

function ConvertTo-NormalizedFixtureText {
    <#
    .SYNOPSIS
        One producer's output, with everything that varies between two runs of
        unchanged code replaced by a token.
    .DESCRIPTION
        The substitutions are value-shaped, never word-shaped: a clock reading,
        an address, a generated identifier, a file system root. Prose is left
        exactly as the producer emitted it, which is the whole point -- a
        normalizer that could absorb a reworded sentence would certify English
        nobody has read.

        Known roots are replaced before the general patterns and longest first,
        so a nested path cannot be half-tokenized by its own parent.
    .OUTPUTS
        [string]
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Collections.IDictionary]$Root = @{},
        [switch]$SortLines
    )

    $value = $Text.Replace("`r`n", "`n").Replace("`r", "`n")

    # Terminal color is a property of the terminal, not of the message, and it
    # also corrupts the XML a test runner writes its results into.
    $value = [regex]::Replace($value, "$([char]27)\[[0-9;?]*[ -/]*[@-~]", '')

    foreach ($literal in @($Root.Keys | Sort-Object -Property Length -Descending)) {
        if (-not $literal) { continue }
        $value = $value.Replace([string]$literal, [string]$Root[$literal])
    }

    # What follows a root token is a path: Windows spells its separators with a
    # backslash, and the recorded captures spell them with a slash.
    $value = [regex]::Replace($value, '(<(?:work|root|project|temp|home)>)([^\s"''<>]*)', {
        param($match)
        $match.Groups[1].Value + $match.Groups[2].Value.Replace([char]92, [char]47)
    })

    $value = [regex]::Replace($value, '\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})?', '<timestamp>')
    $value = [regex]::Replace($value, '\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}', '<datetime>')
    $value = [regex]::Replace($value, '\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b', '<id>')
    $value = [regex]::Replace($value, '\b[0-9a-f]{64}\b', '<sha256>')
    $value = [regex]::Replace($value, '\b[0-9a-f]{32}\b', '<id>')
    $value = [regex]::Replace($value, '\b(?:\d{1,3}\.){3}\d{1,3}\b', '<address>')

    $lines = @($value -split "`n" | ForEach-Object { $_.TrimEnd() })
    if ($SortLines) { $lines = @(Get-OrdinalSortedLine -Line $lines) }
    return (($lines -join "`n").TrimEnd() + "`n")
}

function Get-OrdinalSortedLine {
    <#
    .SYNOPSIS
        Lines in ordinal order, whatever culture the host is running in.
    .DESCRIPTION
        Sort-Object collates by culture even with -CaseSensitive, so the same
        capture would order differently on a Turkish or Swedish host and every
        comparison against it would report drift that is not there.
    .OUTPUTS
        [string[]]
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    # A capture has blank lines in it, and a mandatory string array rejects an
    # empty element unless it is told not to.
    param([Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Line)

    $sorted = [string[]]::new($Line.Length)
    [Array]::Copy($Line, $sorted, $Line.Length)
    [Array]::Sort($sorted, [StringComparer]::Ordinal)
    # Emitted rather than wrapped: every caller re-collects this, and a wrapper
    # would make the declared element type a lie.
    return $sorted
}

function Get-CatalogMessage {
    <#
    .SYNOPSIS
        One en-US catalog entry, rendered with the arguments a caller supplies.
    .OUTPUTS
        [string]
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Domain,
        [Parameter(Mandatory)][string]$Code,
        [Collections.IDictionary]$Argument = @{}
    )

    $path = Join-Path $Root ('framework/localization/catalogs/en-US/{0}.json' -f $Domain)
    $catalog = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($path))
    $names = @($catalog.messages.PSObject.Properties.Name)
    if ($names -notcontains $Code) { throw "the en-US $Domain catalog has no '$Code'" }
    $entry = $catalog.messages.$Code
    $text = if (@($entry.PSObject.Properties.Name) -contains 'message') { [string]$entry.message } else { '' }
    foreach ($name in @($Argument.Keys)) {
        $text = $text.Replace(('{0}{1}{2}' -f '{', $name, '}'), [string]$Argument[$name])
    }
    return $text
}

function Get-RowCapture {
    <#
    .SYNOPSIS
        The raw text one row's producer emits, before normalization.
    .DESCRIPTION
        Each producer kind runs the code that ships. The command rows run the
        real tools; the page rows read what the generated-page exporter wrote
        from the shipping constants and templates; the envelope rows build a
        real message through the shipping adapter and render it from the
        checked-in en-US catalog.
    .OUTPUTS
        [string]
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]$Row,
        [Parameter(Mandatory)][Collections.IDictionary]$Context
    )

    switch ([string]$Row.producer) {
        'command' {
            $arguments = [Collections.Generic.List[string]]::new()
            $arguments.Add('-NoProfile')
            $isDocumentReview = [string]$Row.tool -ceq 'framework/tools/Test-DocTranslation.ps1'
            $producerRoot = if ($isDocumentReview) { [string]$Context['documentReviewRoot'] } else { $Root }
            if ([string]$Row.id -ceq 'cli-document-review-clean' -and [string]$Row.tool -ceq 'framework/tools/Test-DocTranslation.ps1') {
                $arguments.Add('-Command')
                $arguments.Add((ConvertTo-ReferenceDocumentReviewCommand -Fixture @{
                    Root = $producerRoot; Manifest = $Context['manifestCopy']; ProjectRoot = $Context['documentReviewProjectRoot']; Paths = $Context['documentReviewPaths']
                }))
            } else {
                $arguments.Add('-File')
                $arguments.Add((Join-Path $producerRoot ([string]$Row.tool)))
                foreach ($argument in @($Row.arguments)) {
                    $text = [string]$argument
                    foreach ($token in @($Context.Keys)) {
                        $value = if ($isDocumentReview -and $token -ceq 'projectRoot') { $Context['documentReviewProjectRoot'] } else { $Context[$token] }
                        $text = $text.Replace(('{0}{1}{2}' -f '{', $token, '}'), [string]$value)
                    }
                    $arguments.Add($text)
                }
            }
            $global:LASTEXITCODE = 0
            $output = (& $script:PowerShellPath @arguments 2>&1 | Out-String)
            $code = $LASTEXITCODE
            $expected = [int]$Row.exitCode
            if ($code -ne $expected) {
                $script:Problem.Add(('{0}: the producer exited {1}, and the row records {2}' -f
                    $Row.id, $code, $expected))
            }
            return ("exit: {0}`n{1}" -f $expected, $output)
        }
        'generated-page' {
            $path = Join-Path $Context['generatedPages'] ([string]$Row.file)
            if (-not [IO.File]::Exists($path)) { throw "the exporter wrote no $([string]$Row.file)" }
            return [IO.File]::ReadAllText($path)
        }
        'message-envelope' {
            $spec = $Row.envelope
            $names = @($spec.PSObject.Properties.Name)
            $arguments = @{}
            $types = @{}
            if ($names -contains 'arguments') {
                # An object with no members yields a single null name rather
                # than an empty set, so the loop has to reject it by value.
                foreach ($name in @($spec.arguments.PSObject.Properties.Name | Where-Object { $_ })) {
                    $arguments[$name] = $spec.arguments.$name
                    $types[$name] = [string]$spec.argumentTypes.$name
                }
            }
            # The envelope carries the machine value and the rendered text
            # carries the formatted English. A duration travels as milliseconds
            # and reads as a phrase, and only the phrase is what a translator
            # ever sees, so both belong in the recorded shape.
            $renderArguments = $arguments
            if ($names -contains 'renderArguments') {
                $renderArguments = @{}
                foreach ($name in @($spec.renderArguments.PSObject.Properties.Name | Where-Object { $_ })) {
                    $renderArguments[$name] = $spec.renderArguments.$name
                }
            }
            $catalogPath = Join-Path $Root ('framework/localization/catalogs/en-US/{0}.json' -f [string]$spec.domain)
            $catalogHash = (Get-FileHash -LiteralPath $catalogPath -Algorithm SHA256).Hash.ToLowerInvariant()
            $rendered = @{
                text = Get-CatalogMessage -Domain ([string]$spec.domain) -Code ([string]$spec.code) -Argument $renderArguments
                messageKey = [string]$spec.code
                locale = 'en-US'
                # The provenance hash covers the whole catalog file, so an edit
                # to any description would move it. Normalization tokenizes it
                # and the rendered text carries the prose this row is about.
                catalogHash = $catalogHash
            }
            $envelopeArguments = @{
                Code = [string]$spec.code
                Arguments = $arguments
                ArgumentTypes = $types
                Rendered = $rendered
            }
            if ($names -contains 'detailText') {
                $envelopeArguments['DetailText'] = [string]$spec.detailText
                $envelopeArguments['DetailSource'] = [string]$spec.detailSource
            }
            $envelope = New-MessageEnvelope @envelopeArguments
            return ((ConvertTo-Json -InputObject $envelope -Depth 20) + "`n")
        }
        default { throw "row '$($Row.id)' declares an unknown producer '$($Row.producer)'" }
    }
}

if (-not [IO.File]::Exists($script:ManifestPath)) {
    Write-Error "the reference-fixture registry is missing: $script:ManifestPath"
    exit 2
}
$manifest = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($script:ManifestPath))
$rows = @($manifest.rows)
if ($ID) { $rows = @($rows | Where-Object { $ID -contains [string]$_.id }) }
if ($rows.Count -eq 0) {
    Write-Error 'no reference-fixture row matched'
    exit 2
}

Import-Module (Join-Path $Root 'framework/runner/modules/Test.Message.psm1') -Force -Global -DisableNameChecking

$work = Join-Path ([IO.Path]::GetTempPath()) ('yuruna-reference-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -ItemType Directory -Path $work -Force
$work = (Resolve-Path -LiteralPath $work).Path
$captureRoot = Join-Path $FixtureRoot ([string]$manifest.locale)
$drift = [Collections.Generic.List[string]]::new()
$written = 0
$matched = 0

try {
    # Every row's setup is built once, so a run captures one consistent state
    # rather than a different one per row.
    $emptyRoot = Join-Path $work 'empty-root'
    $null = New-Item -ItemType Directory -Path $emptyRoot -Force
    $documentReview = $null
    if (@($rows | Where-Object { [string]$_.producer -ceq 'command' -and [string]$_.tool -ceq 'framework/tools/Test-DocTranslation.ps1' }).Count -gt 0) {
        $documentReview = New-ReferenceDocumentReviewFixture -SourceRoot $Root -Directory (Join-Path $work 'document-review')
    }
    $generated = Join-Path $work 'generated'
    $null = & (Join-Path $Root 'framework/tools/Export-GeneratedPage.ps1') -OutputDirectory $generated -Quiet

    $context = @{
        emptyRoot = $emptyRoot
        projectRoot = $ProjectRoot
        generatedPages = $generated
    }
    if ($documentReview) {
        $context['manifestCopy'] = $documentReview.Manifest
        $context['documentReviewRoot'] = $documentReview.Root
        $context['documentReviewProjectRoot'] = $documentReview.ProjectRoot
        $context['documentReviewPaths'] = $documentReview.Paths
    }
    # Longest first is handled inside the normalizer; these are the roots whose
    # spelling differs per host and would otherwise be recorded as content.
    $rootToken = [ordered]@{}
    $rootToken[$work] = '<work>'
    $rootToken[$Root] = '<root>'
    $rootToken[$ProjectRoot] = '<project>'
    if ($documentReview) { $rootToken[[string]$documentReview.ProjectRoot] = '<project>' }
    $rootToken[([IO.Path]::GetTempPath().TrimEnd([IO.Path]::DirectorySeparatorChar))] = '<temp>'
    $rootToken[[Environment]::GetFolderPath('UserProfile')] = '<home>'
    $rootToken[[Environment]::MachineName] = '<host>'
    # The generated notification page names a fixed lab host, which is the
    # recording machine's own name only where the capture was made.
    $rootToken['syzor202607a'] = '<host>'

    if ($Update) { $null = New-Item -ItemType Directory -Path $captureRoot -Force }

    foreach ($row in $rows) {
        $rowID = [string]$row.id
        $raw = Get-RowCapture -Row $row -Context $context
        $sort = (@($row.PSObject.Properties.Name) -contains 'sortLines') -and [bool]$row.sortLines
        $text = ConvertTo-NormalizedFixtureText -Text $raw -Root $rootToken -SortLines:$sort
        $path = Join-Path $captureRoot ($rowID + '.txt')

        if ($Update) {
            [IO.File]::WriteAllText($path, $text, [Text.UTF8Encoding]::new($false))
            $written++
            Write-Line ('recorded  {0,-40} {1} {2}' -f $rowID, $row.surface, $row.outcome)
            continue
        }
        if (-not [IO.File]::Exists($path)) {
            $drift.Add("${rowID}: no recorded capture; run -Update after reviewing the new surface")
            continue
        }
        $recorded = [IO.File]::ReadAllText($path).Replace("`r`n", "`n")
        if ([string]::Equals($recorded, $text, [StringComparison]::Ordinal)) {
            $matched++
            Write-Line ('ok        {0,-40} {1} {2}' -f $rowID, $row.surface, $row.outcome)
            continue
        }
        $recordedLine = @($recorded -split "`n")
        $currentLine = @($text -split "`n")
        $limit = [Math]::Max($recordedLine.Count, $currentLine.Count)
        $first = ''
        for ($index = 0; $index -lt $limit; $index++) {
            $was = if ($index -lt $recordedLine.Count) { $recordedLine[$index] } else { '<end of capture>' }
            $now = if ($index -lt $currentLine.Count) { $currentLine[$index] } else { '<end of capture>' }
            if (-not [string]::Equals($was, $now, [StringComparison]::Ordinal)) {
                $first = "line $($index + 1): recorded '$was' but produced '$now'"
                break
            }
        }
        $drift.Add("${rowID}: $first")
    }
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

foreach ($problem in $script:Problem) { Write-Warning $problem }
if ($Update) {
    Write-Output ('Invoke-ReferenceFixture: recorded {0} row(s) for {1}.' -f $written, $manifest.locale)
    if ($script:Problem.Count -gt 0) { exit 2 }
    exit 0
}
foreach ($entry in $drift) { Write-Warning $entry }
Write-Output ('Invoke-ReferenceFixture: {0} row(s), {1} matched, {2} drifted.' -f
    $rows.Count, $matched, $drift.Count)
if ($drift.Count -gt 0 -or $script:Problem.Count -gt 0) { exit 2 }
exit 0
