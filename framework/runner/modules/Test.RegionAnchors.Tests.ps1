<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42a1c8e3-5b47-4f60-9d2a-7e83b415cc09
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test docs anchors region pester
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
    Hold the REGION anchor gate to reaching a verdict, and to failing when
    a pointer names a heading that is not there.
.DESCRIPTION
    Every published `docs/` heading is a public address: a REGION pointer in
    the source names a slug and an anchor, and readers follow it from
    yuruna.link. Renaming a heading breaks those links silently, which is
    what framework/tools/Test-RegionAnchor.ps1 exists to catch.

    The gate reads its slug-to-document map from a sibling checkout, and for
    a long time it warned and exited 0 when that map was absent. On a host
    without the sibling clone -- which includes any fresh environment -- it
    therefore reported success over nothing at all, and a green run meant
    only that the map could not be found. It now exits 2 there: it has
    checked nothing and says so, so a caller that requires evidence can tell
    the difference between "the pointers resolve" and "no pointer was read".

    This suite pins the three outcomes apart. It builds its own fixture map
    rather than trusting the sibling checkout, because a suite that passes
    only where someone happens to have cloned a second repository is the
    same failure the gate itself had.

    Run: Invoke-Pester -Path framework/runner/modules/Test.RegionAnchors.Tests.ps1
#>

BeforeAll {
$here = Split-Path -Parent $PSCommandPath

Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking

$script:RepoRoot = Get-YurunaTestRepoRoot -SuiteDirectory $here
$script:Gate = Join-Path $script:RepoRoot 'framework/tools' | Join-Path -ChildPath 'Test-RegionAnchor.ps1'

function Copy-AnchorPrelude {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Copies runtime dependencies into a disposable anchor fixture.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Root)
    foreach ($relative in @('framework/runner/modules/Test.Prelude.psm1', 'framework/automation/Yuruna.Globalization.psm1',
            'framework/automation/Yuruna.Common.psm1', 'framework/automation/Yuruna.Configuration.psm1')) {
        $target = Join-Path $Root $relative
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot $relative) -Destination $target
    }
}

# A child pwsh, because the exit code is the whole contract here and only
# survives a process boundary.
function Invoke-Gate {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([string[]]$Argument)
    $argv = @('-NoProfile', '-File', $script:Gate) + $Argument
    $out = (& pwsh @argv 2>&1 | Out-String)
    # The gate colors its warnings; an escape sequence in an assertion message
    # is not a valid XML character, and the NUnit result file would end there.
    $out = $out -replace '\e\[[0-9;?]*[A-Za-z]', ''
    return @{ Output = $out; ExitCode = $LASTEXITCODE }
}

$script:Sandbox = New-YurunaTestTempDir -Prefix 'yuruna-anchors'

# The map shape is [ <slug or slug array>, <title>, <url or url array> ].
function New-LinkMap {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test fixture writer; touches only a temp dir removed in AfterAll.')]
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][object[]]$Entry)
    $path = Join-Path $script:Sandbox $Name
    Set-Content -LiteralPath $path -Value ($Entry | ConvertTo-Json -Depth 6 -AsArray) -Encoding utf8
    return $path
}

$script:RealMap = Join-Path (Split-Path -Parent $script:RepoRoot) 'yuruna.link/yuruna.link.json'
}

AfterAll {
    Remove-YurunaTestTempDir $script:Sandbox
}

Describe 'document anchor history survives partial updates and deletions' {
    It 'keeps title-first source and translation bytes and ids during Check and Update with <Ending>' -TestCases @(
        @{ Ending = 'LF'; Separator = "`n" },
        @{ Ending = 'CRLF'; Separator = "`r`n" }
    ) {
        param($Separator, $Ending)
        $fixture = Join-Path $script:Sandbox "title-first-$Ending/yuruna"
        foreach ($dir in @('framework/tools', 'framework/runner/modules', 'docs/pt-BR', 'framework/localization/manifests')) {
            $null = New-Item -ItemType Directory -Path (Join-Path $fixture $dir) -Force
        }
        $generator = Join-Path $fixture 'framework/tools/Sync-DocumentAnchor.ps1'
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'framework/tools/Sync-DocumentAnchor.ps1') -Destination $generator
        Copy-AnchorPrelude -Root $fixture
        $readme = Join-Path $fixture 'README.md'
        $translation = Join-Path $fixture 'docs/pt-BR/README.md'
        $sourceText = (@('# Title', '', '<a id="42aaaaaa-0001"></a>', '', 'Purpose.', '') -join $Separator)
        $translatedText = (@('# Titulo', '', '<a id="42aaaaaa-0001"></a>', '', 'Proposito.', '') -join $Separator)
        [IO.File]::WriteAllText($readme, $sourceText)
        [IO.File]::WriteAllText($translation, $translatedText)
        $manifest = Join-Path $fixture 'framework/localization/manifests/doc-anchors.json'
        $record = [ordered]@{
            id = '42aaaaaa'; repo = 'yuruna'; source = 'README.md'
            translations = [ordered]@{ 'pt-BR' = 'docs/pt-BR/README.md' }
            anchors = @([ordered]@{ id = '42aaaaaa-0001'; heading = 'Title'; slug = 'title' })
        }
        $manifestText = ([ordered]@{ schema = 'yuruna.doc-anchors/v1'; files = @($record) } |
            ConvertTo-Json -Depth 8).Replace("`r`n", "`n").TrimEnd() + "`n"
        [IO.File]::WriteAllText($manifest, $manifestText)

        foreach ($mode in 'Check', 'Update', 'Check') {
            $output = & pwsh -NoProfile -File $generator "-$mode" -Path README.md -Quiet 2>&1 | Out-String
            Assert-Equal 0 $LASTEXITCODE "title anchors must remain stable during ${mode}: $output"
            Assert-StringEqual $manifestText ([IO.File]::ReadAllText($manifest)) 'the existing title id stays registered'
            Assert-StringEqual $sourceText ([IO.File]::ReadAllText($readme)) 'the source title remains first'
            Assert-StringEqual $translatedText ([IO.File]::ReadAllText($translation)) 'the translated title remains first'
        }
    }

    It 'refuses repeated explicit ids in <Location> during <Mode> before changing the manifest' -TestCases @(
        @{ Location = 'source'; Mode = 'Check' }, @{ Location = 'source'; Mode = 'Update' },
        @{ Location = 'translation'; Mode = 'Check' }, @{ Location = 'translation'; Mode = 'Update' }
    ) {
        param($Location, $Mode)
        $fixture = Join-Path $script:Sandbox "duplicate-$Location-$Mode/yuruna"
        foreach ($dir in @('framework/tools', 'framework/runner/modules', 'docs/pt-BR', 'framework/localization/manifests')) {
            $null = New-Item -ItemType Directory -Path (Join-Path $fixture $dir) -Force
        }
        $generator = Join-Path $fixture 'framework/tools/Sync-DocumentAnchor.ps1'
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'framework/tools/Sync-DocumentAnchor.ps1') -Destination $generator
        Copy-AnchorPrelude -Root $fixture
        $readme = Join-Path $fixture 'README.md'
        $translation = Join-Path $fixture 'docs/pt-BR/README.md'
        $sourceSecond = if ($Location -eq 'source') { '0001' } else { '0002' }
        $translatedSecond = if ($Location -eq 'translation') { '0001' } else { '0002' }
        $sourceText = "<a id=`"42aaaaaa-0001`"></a>`r`n`r`n# First`r`n`r`n<a id=`"42aaaaaa-$sourceSecond`"></a>`r`n`r`n## Second`r`n"
        $translatedText = "<a id=`"42aaaaaa-0001`"></a>`r`n`r`n# Primeiro`r`n`r`n<a id=`"42aaaaaa-$translatedSecond`"></a>`r`n`r`n## Segundo`r`n"
        [IO.File]::WriteAllText($readme, $sourceText)
        [IO.File]::WriteAllText($translation, $translatedText)
        $manifest = Join-Path $fixture 'framework/localization/manifests/doc-anchors.json'
        $record = [ordered]@{
            id = '42aaaaaa'; repo = 'yuruna'; source = 'README.md'
            translations = [ordered]@{ 'pt-BR' = 'docs/pt-BR/README.md' }
            anchors = @(
                [ordered]@{ id = '42aaaaaa-0001'; heading = 'First'; slug = 'first' },
                [ordered]@{ id = '42aaaaaa-0002'; heading = 'Second'; slug = 'second' }
            )
            retiredAnchorIds = @('42aaaaaa-0003')
        }
        $manifestText = ([ordered]@{ schema = 'yuruna.doc-anchors/v1'; files = @($record) } |
            ConvertTo-Json -Depth 8).Replace("`r`n", "`n").TrimEnd() + "`n"
        [IO.File]::WriteAllText($manifest, $manifestText)

        $output = & pwsh -NoProfile -File $generator "-$Mode" -Path README.md -Quiet 2>&1 | Out-String
        Assert-Equal 2 $LASTEXITCODE $output
        Assert-Match 'repeat explicit anchor id 42aaaaaa-0001' $output
        Assert-Match 'lines 3 and 7' $output
        $document = if ($Location -eq 'source') { 'yuruna/README.md' } else { 'docs/pt-BR/README.md' }
        Assert-True ($output.Contains($document)) 'the error names the document with the ambiguous headings'
        Assert-StringEqual $manifestText ([IO.File]::ReadAllText($manifest)) 'a duplicate id cannot update the manifest'
        Assert-StringEqual $sourceText ([IO.File]::ReadAllText($readme)) 'the source is not rewritten after a collision'
        Assert-StringEqual $translatedText ([IO.File]::ReadAllText($translation)) 'the translation is not rewritten after a collision'
    }

    It 'preserves distinct-case explicit suffixes in the source and translation' {
        $fixture = Join-Path $script:Sandbox 'distinct-case/yuruna'
        foreach ($dir in @('framework/tools', 'framework/runner/modules', 'docs/pt-BR', 'framework/localization/manifests')) {
            $null = New-Item -ItemType Directory -Path (Join-Path $fixture $dir) -Force
        }
        $generator = Join-Path $fixture 'framework/tools/Sync-DocumentAnchor.ps1'
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'framework/tools/Sync-DocumentAnchor.ps1') -Destination $generator
        Copy-AnchorPrelude -Root $fixture
        $readme = Join-Path $fixture 'README.md'
        $translation = Join-Path $fixture 'docs/pt-BR/README.md'
        $sourceText = "<a id=`"42aaaaaa-000a`"></a>`n`n# First`n`n<a id=`"42aaaaaa-000A`"></a>`n`n## Second`n"
        $translatedText = "<a id=`"42aaaaaa-000a`"></a>`n`n# Primeiro`n`n<a id=`"42aaaaaa-000A`"></a>`n`n## Segundo`n"
        [IO.File]::WriteAllText($readme, $sourceText)
        [IO.File]::WriteAllText($translation, $translatedText)
        $manifest = Join-Path $fixture 'framework/localization/manifests/doc-anchors.json'
        $record = [ordered]@{
            id = '42aaaaaa'; repo = 'yuruna'; source = 'README.md'
            translations = [ordered]@{ 'pt-BR' = 'docs/pt-BR/README.md' }
            anchors = @(
                [ordered]@{ id = '42aaaaaa-000a'; heading = 'First'; slug = 'first' },
                [ordered]@{ id = '42aaaaaa-000A'; heading = 'Second'; slug = 'second' }
            )
        }
        $manifestText = ([ordered]@{ schema = 'yuruna.doc-anchors/v1'; files = @($record) } |
            ConvertTo-Json -Depth 8).Replace("`r`n", "`n").TrimEnd() + "`n"
        [IO.File]::WriteAllText($manifest, $manifestText)

        foreach ($mode in 'Check', 'Update') {
            $output = & pwsh -NoProfile -File $generator "-$mode" -Path README.md -Quiet 2>&1 | Out-String
            Assert-Equal 0 $LASTEXITCODE "case-sensitive ids must remain distinct during ${mode}: $output"
            Assert-StringEqual $manifestText ([IO.File]::ReadAllText($manifest)) 'both exact ids remain registered without a rewrite'
            Assert-StringEqual $sourceText ([IO.File]::ReadAllText($readme)) 'the source keeps its exact-case ids'
            Assert-StringEqual $translatedText ([IO.File]::ReadAllText($translation)) 'the translation keeps its exact-case ids'
        }
    }

    It 'preserves unavailable and unselected documents and never reissues a retired id' {
        $fixture = Join-Path $script:Sandbox 'history/yuruna'
        foreach ($dir in @('framework/tools', 'docs', 'framework/localization/manifests')) {
            $null = New-Item -ItemType Directory -Path (Join-Path $fixture $dir) -Force
        }
        $generator = Join-Path $fixture 'framework/tools/Sync-DocumentAnchor.ps1'
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'framework/tools/Sync-DocumentAnchor.ps1') -Destination $generator
        $null = New-Item -ItemType Directory -Path (Join-Path $fixture 'framework/runner/modules') -Force
        Copy-AnchorPrelude -Root $fixture
        $manifest = Join-Path $fixture 'framework/localization/manifests/doc-anchors.json'
        $readme = Join-Path $fixture 'README.md'
        $records = @(
            @{ id = '42aaaaaa'; repo = 'yuruna'; source = 'README.md'; translations = @{}; anchors = @(
                @{ id = '42aaaaaa-0001'; heading = 'First'; slug = 'first' },
                @{ id = '42aaaaaa-0002'; heading = 'Second'; slug = 'second' }) },
            @{ id = '42bbbbbb'; repo = 'yuruna'; source = 'docs/other.md'; translations = @{}; anchors = @() },
            @{ id = '42cccccc'; repo = 'yuruna-project'; source = 'README.md'; translations = @{}; anchors = @() })
        @{ schema = 'yuruna.doc-anchors/v1'; files = $records } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $manifest
        [IO.File]::WriteAllText($readme, "<a id=`"42aaaaaa-0002`"></a>`n`n# Second`n")
        $output = & pwsh -NoProfile -File $generator -Update -Path README.md -Quiet 2>&1 | Out-String
        Assert-Equal 1 $LASTEXITCODE $output
        $first = Get-Content -Raw -LiteralPath $manifest | ConvertFrom-Json
        Assert-Equal 3 @($first.files).Count 'a partial update retains other documents and absent sibling repositories'
        $entry = @($first.files | Where-Object { $_.id -eq '42aaaaaa' })[0]
        Assert-Equal '42aaaaaa-0001' $entry.retiredAnchorIds[0] 'deleted ids stay reserved after the manifest is rewritten'
        $output = & pwsh -NoProfile -File $generator -Update -Path README.md -Quiet 2>&1 | Out-String
        Assert-Equal 0 $LASTEXITCODE $output
        Add-Content -LiteralPath $readme -Value "`n# Third"
        $output = & pwsh -NoProfile -File $generator -Update -Path README.md -Quiet 2>&1 | Out-String
        Assert-Equal 1 $LASTEXITCODE $output
        $last = Get-Content -Raw -LiteralPath $manifest | ConvertFrom-Json
        $entry = @($last.files | Where-Object { $_.id -eq '42aaaaaa' })[0]
        Assert-Equal '42aaaaaa-0003' $entry.anchors[1].id 'a later invocation cannot give an old public link to unrelated text'
        Assert-Equal 1 @($entry.retiredAnchorIds).Count 'retired history remains separate from live link targets'
    }

    It 'preserves CRLF source and translation anchors across repeated updates' {
        $fixture = Join-Path $script:Sandbox 'crlf/yuruna'
        foreach ($dir in @('framework/tools', 'framework/runner/modules', 'docs/pt-BR', 'framework/localization/manifests')) {
            $null = New-Item -ItemType Directory -Path (Join-Path $fixture $dir) -Force
        }
        $generator = Join-Path $fixture 'framework/tools/Sync-DocumentAnchor.ps1'
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'framework/tools/Sync-DocumentAnchor.ps1') -Destination $generator
        Copy-AnchorPrelude -Root $fixture
        $readme = Join-Path $fixture 'README.md'
        $translation = Join-Path $fixture 'docs/pt-BR/README.md'
        $sourceText = "<a id=`"42dddddd-0007`"></a>`r`n`r`n<a id=`"legacy-heading`"></a>`r`n`r`n# Existing heading`r`n"
        $translatedText = "<a id=`"42dddddd-0007`"></a>`r`n`r`n# Titulo existente`r`n"
        [IO.File]::WriteAllText($readme, $sourceText)
        [IO.File]::WriteAllText($translation, $translatedText)
        $manifest = Join-Path $fixture 'framework/localization/manifests/doc-anchors.json'
        $record = [ordered]@{
            id = '42dddddd'; repo = 'yuruna'; source = 'README.md'
            translations = [ordered]@{ 'pt-BR' = 'docs/pt-BR/README.md' }
            anchors = @([ordered]@{ id = '42dddddd-0007'; heading = 'Existing heading'; slug = 'existing-heading' })
        }
        $manifestText = ([ordered]@{ schema = 'yuruna.doc-anchors/v1'; files = @($record) } |
            ConvertTo-Json -Depth 8).Replace("`r`n", "`n").TrimEnd() + "`n"
        [IO.File]::WriteAllText($manifest, $manifestText)

        foreach ($pass in 1..2) {
            $output = & pwsh -NoProfile -File $generator -Update -Path README.md -Quiet 2>&1 | Out-String
            Assert-Equal 0 $LASTEXITCODE "CRLF update $pass changed existing anchors: $output"
            Assert-Match 'Injected 0 anchor\(s\); wrote 0 file\(s\); 0 problem\(s\)' $output
            Assert-StringEqual $sourceText ([IO.File]::ReadAllText($readme)) 'source bytes, including CRLF and the legacy alias, remain unchanged'
            Assert-StringEqual $translatedText ([IO.File]::ReadAllText($translation)) 'translation bytes and its original stable id remain unchanged'
            Assert-StringEqual $manifestText ([IO.File]::ReadAllText($manifest)) 'the current anchor index remains unchanged'
            $entry = (Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json).files[0]
            Assert-Equal 1 @($entry.anchors).Count 'no duplicate anchor was injected'
            Assert-Equal '42dddddd-0007' $entry.anchors[0].id 'a noninitial suffix remains attached to its heading'
            Assert-False ($entry.PSObject.Properties.Name -contains 'retiredAnchorIds') 'an existing CRLF anchor must not become retired'
        }
    }
}

Describe 'the anchor gate says which of the three things happened' {

    BeforeAll {
        # The published map lives in a sibling repository, and the cases that
        # scan the framework tree are about the gate, not about that map. The
        # one thing such a scan needs a map for is the SBOM document: its ids
        # sit outside the generated index, so only a published row says where
        # they live. This map publishes that document under the file id the
        # document itself carries.
        $sbom = [IO.File]::ReadAllText((Join-Path $script:RepoRoot 'docs/sbom/README.md'))
        $fileID = [regex]::Match($sbom, '(?m)^<a id="(42[0-9a-f]{6})-[0-9a-f]{4}"></a>').Groups[1].Value
        Assert-True ([bool]$fileID) 'the framework SBOM document carries no stable anchor for the fixture map to publish'
        $script:FrameworkMap = New-LinkMap -Name 'framework-only.json' -Entry @(
            , @($fileID, 'SBOM',
                'https://github.com/alissonsol/yuruna/blob/main/docs/sbom/README.md'))
    }

    It 'rejects missing, headingless, and substring-only document targets' -ForEach @('missing', 'headingless', 'substring') {
        $project = Join-Path $script:Sandbox ('document-' + $_)
        $null = New-Item -ItemType Directory -Path $project -Force
        $null = & git -C $project init --quiet 2>&1
        Assert-Equal 0 $LASTEXITCODE 'the disposable project initializes'
        if ($_ -ne 'missing') {
            $content = if ($_ -eq 'substring') { '# Installation guide' } else { 'No headings here.' }
            [IO.File]::WriteAllText((Join-Path $project 'README.md'), $content)
        }
        [IO.File]::WriteAllText((Join-Path $project 'consumer.ps1'), '# https://yuruna.link/' + 'fixture-doc#install')
        $map = New-LinkMap -Name ('document-' + $_ + '.json') -Entry @(
            , @('fixture-doc', 'Fixture', 'https://github.com/alissonsol/yuruna-project/blob/main/README.md'))
        $run = Invoke-Gate -Argument @('-Quiet', '-ProjectRoot', $project, '-Path', $project, '-LinkMap', $map)
        Assert-Equal 1 $run.ExitCode $run.Output
        Assert-Match 'install' $run.Output
    }

    It 'exits 2 when the link map is absent, having checked nothing' {
        $missing = Join-Path $script:Sandbox 'no-such-map.json'
        $run = Invoke-Gate -Argument @('-Quiet', '-LinkMap', $missing)
        Assert-Equal -Expected 2 -Actual $run.ExitCode `
            -Because "a gate that read no map has proved nothing and must not report success:`n$($run.Output)"
        Assert-Match -Pattern 'link map not found' -Actual $run.Output `
            'the warning has to name the missing input'
    }

    It 'fails when a pointer names an anchor id that does not exist' {
        # Every pointer in the tree now addresses a heading by id, so the
        # defect this gate exists for is an id naming nothing -- a heading
        # deleted, or a pointer typed by hand. Handing it an index with no
        # ids at all makes every real pointer unresolvable at once, which is
        # the same condition one deleted heading produces for one pointer.
        $empty = Join-Path $script:Sandbox 'no-anchors.json'
        Set-Content -LiteralPath $empty -Value '{ "schema": "yuruna.doc-anchors/v1", "files": [] }' -Encoding utf8
        $run = Invoke-Gate -Argument @('-Quiet', '-AnchorManifest', $empty, '-LinkMap', $script:FrameworkMap)
        Assert-Equal -Expected 1 -Actual $run.ExitCode `
            -Because "an id that names no heading is the defect this gate exists for:`n$($run.Output)"
        Assert-Match -Pattern 'names no heading' -Actual $run.Output `
            'the report has to say the id resolves to nothing'
    }

    It 'fails when an id is recorded but the document no longer carries it' {
        # See https://yuruna.link/42e220c4-0014
        $real = ConvertFrom-Json -InputObject (Get-Content -Raw -LiteralPath (
            Join-Path $script:RepoRoot 'framework/localization/manifests/doc-anchors.json'))
        $victim = @($real.files | Where-Object { @($_.anchors).Count -gt 0 })[0]
        $moved = Join-Path $script:Sandbox 'moved-anchors.json'
        $payload = [ordered]@{
            schema = 'yuruna.doc-anchors/v1'
            files  = @(@($real.files) | ForEach-Object {
                [ordered]@{
                    id      = $_.id
                    repo    = $_.repo
                    # Every file claims a document that carries none of these ids.
                    source  = 'docs/accessibility.md'
                    anchors = @($_.anchors)
                }
            })
        }
        Set-Content -LiteralPath $moved -Value ($payload | ConvertTo-Json -Depth 8) -Encoding utf8
        Assert-True ($null -ne $victim) 'the real manifest carries no anchors to move'

        $run = Invoke-Gate -Argument @('-Quiet', '-AnchorManifest', $moved, '-LinkMap', $script:FrameworkMap)
        Assert-Equal -Expected 1 -Actual $run.ExitCode `
            -Because "an id the document does not carry has to fail, or a deleted heading goes unnoticed:`n$($run.Output)"
    }

    It 'accepts every anchor id the generator recorded' {
        # The other direction: with the real index, the ids actually written
        # into the documents all resolve. A gate that only ever failed would
        # be as useless as one that only ever passed.
        #
        # The scan is held to the framework tree. What the sibling checkouts
        # carry is the next case's subject, and this one has to answer the
        # same way in a workspace that has none of them.
        $run = Invoke-Gate -Argument @('-Quiet', '-Path', $script:RepoRoot, '-LinkMap', $script:FrameworkMap)
        Assert-Equal -Expected 0 -Actual $run.ExitCode `
            -Because "a pointer names an id the documents no longer carry:`n$($run.Output)"
    }

    It 'does not fail a slug it cannot resolve to a document in this repository' {
        # A slug whose target is an external site is outside what this gate
        # can see. Reporting it is right; failing on it would make every
        # external reference a build break.
        $map = New-LinkMap -Name 'external-only.json' -Entry @(
            , @('5whys', 'Why?', 'https://alissonsol.blogspot.com/2020/02/why.html'))
        $external = Join-Path $script:Sandbox 'external-slug'
        $null = New-Item -ItemType Directory -Path $external -Force
        $null = & git -C $external init --quiet 2>&1
        Assert-Equal 0 $LASTEXITCODE 'the disposable external-slug repository initializes'
        [IO.File]::WriteAllText((Join-Path $external 'consumer.ps1'),
            '# https://yuruna.link/' + '5whys#overview')
        $run = Invoke-Gate -Argument @('-Quiet', '-AdditionalSourceRoot', $external,
            '-Path', $external, '-LinkMap', $map)
        Assert-Equal -Expected 0 -Actual $run.ExitCode `
            -Because "an unresolvable slug is reported, not failed:`n$($run.Output)"
        Assert-Match 'UNRESOLVABLE' $run.Output
    }

    It 'resolves every pointer against the real map in the sibling checkout' {
        # The published map exists only in the sibling repository, so a
        # workspace without it cannot answer this. That has to read as a
        # failure: skipped, pointers nobody resolved would count as resolved.
        Assert-True (Test-Path -LiteralPath $script:RealMap -PathType Leaf) `
            "the yuruna.link checkout has to sit beside this one; there is no link map at '$script:RealMap'. Clone it there and run this suite again."
        $run = Invoke-Gate -Argument @('-Quiet', '-LinkMap', $script:RealMap)
        Assert-Equal -Expected 0 -Actual $run.ExitCode `
            -Because "a published heading was renamed without its pointers:`n$($run.Output)"
    }

    It 'rejects a broken pointer in the project candidate and accepts the valid one beside it' {
        # The candidate is written here, not copied from the sibling project:
        # the case is that the gate reads the tree it is handed, and a fixture
        # that needs a second checkout cannot run where there is none. Each
        # pointer is assembled from its prefix so that this file, which the
        # gate also scans, carries no pointer of its own.
        $sourceRelative = 'example/text-to-sql/components/frontend/text-to-sql-ui/Services/ClaudeLlmClient.cs'
        $documentRelative = 'example/text-to-sql/README.md'
        $project = Join-Path $script:Sandbox 'project-pointer-candidate'
        $sourcePath = Join-Path $project $sourceRelative
        New-Item -ItemType Directory -Path (Split-Path -Parent $sourcePath) -Force | Out-Null
        $pointerPrefix = '// https://yuruna.link/'
        [IO.File]::WriteAllText($sourcePath,
            ($pointerPrefix + "4286c679-0007`n" + $pointerPrefix + "4286c679-dead`n"),
            [Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllText((Join-Path $project $documentRelative),
            "<a id=`"4286c679-0007`"></a>`n`n# Configure the model`n", [Text.UTF8Encoding]::new($false))
        $null = & git -C $project init --quiet 2>&1
        Assert-Equal -Expected 0 -Actual $LASTEXITCODE 'could not initialize the project candidate fixture'

        $manifest = Join-Path $script:Sandbox 'project-pointer-anchors.json'
        $record = [ordered]@{
            id = '4286c679'; repo = 'yuruna-project'; source = $documentRelative
            anchors = @([ordered]@{ id = '4286c679-0007'; heading = 'Configure the model'; slug = 'configure-the-model' })
        }
        Set-Content -LiteralPath $manifest -Encoding utf8 -Value (
            [ordered]@{ schema = 'yuruna.doc-anchors/v1'; files = @($record) } | ConvertTo-Json -Depth 8)
        $map = New-LinkMap -Name 'project-local.json' -Entry @(
            , @('4286c679', 'Text-to-SQL',
                'https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/README.md'))
        $run = Invoke-Gate -Argument @(
            '-Quiet', '-ProjectRoot', $project, '-Path', $project, '-LinkMap', $map, '-AnchorManifest', $manifest)
        Assert-Equal -Expected 1 -Actual $run.ExitCode `
            -Because "a broken pointer in the staged project was invisible:`n$($run.Output)"
        Assert-Match -Pattern 'yuruna-project/.+ClaudeLlmClient\.cs' -Actual $run.Output
        Assert-Match -Pattern '4286c679-dead' -Actual $run.Output
        Assert-False ($run.Output.Contains('4286c679-0007')) `
            "the pointer the candidate document does carry was rejected:`n$($run.Output)"
        Assert-Match -Pattern '1 pointer\(s\) name an anchor id that does not exist' -Actual $run.Output
    }

    It 'passes the selected project root from cross-repository orchestration' {
        $crossRepo = [IO.File]::ReadAllText((Join-Path $script:RepoRoot 'framework/tools/Invoke-CrossRepositoryGate.ps1'))
        $pattern = '(?s)\$anchorArgs\s*=\s*@\(.*?''-ProjectRoot'',\s*\$ProjectRoot\)'
        Assert-Match -Pattern $pattern `
            -Actual $crossRepo `
            -Because 'the staged project checkout is not supplied to the region-anchor leaf'
    }

    It 'asks the region-anchor leaf for the heading check from cross-repository orchestration' {
        $ast = [Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $script:RepoRoot 'framework/tools/Invoke-CrossRepositoryGate.ps1'), [ref]$null, [ref]$null)
        $assignment = $ast.Find({ param($node)
                $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$anchorArgs' }, $true)
        Assert-True ($null -ne $assignment) 'the gate no longer builds the region-anchor arguments'
        $values = @($assignment.Right.FindAll({ param($node)
                    $node -is [Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object Value)
        Assert-True ($values -ccontains '-HeadingRegion') `
            'the region-anchor row does not ask for the heading check, so a heading left behind by moved code passes the gate'
    }
}

Describe 'the anchor gate inventories additional source repositories' {
    BeforeAll {
        $script:AdditionalMap = New-LinkMap -Name 'additional-source.json' -Entry @(
            , @('fixture-doc', 'Fixture', 'https://github.com/alissonsol/yuruna/blob/main/docs/source-consistency.md'))
        $script:PointerPrefix = '# See https://yuruna.link/'
    }

    BeforeEach {
        $script:AdditionalRepo = Join-Path $script:Sandbox ('extra-source-' + [Guid]::NewGuid().ToString('n'))
        $null = New-Item -ItemType Directory -Path $script:AdditionalRepo
        $null = & git -C $script:AdditionalRepo init --quiet 2>&1
        Assert-Equal 0 $LASTEXITCODE 'the disposable additional source repository initializes'
    }

    It 'rejects an invalid pointer in an additional repository included by default' {
        [IO.File]::WriteAllText((Join-Path $script:AdditionalRepo 'consumer.ps1'),
            $script:PointerPrefix + '42ffffff-dead')
        $run = Invoke-Gate -Argument @('-Quiet', '-AdditionalSourceRoot', $script:AdditionalRepo,
            '-LinkMap', $script:AdditionalMap)
        Assert-Equal 1 $run.ExitCode $run.Output
        Assert-Match 'extra-source-[^/]+/consumer\.ps1' $run.Output
        Assert-Match '42ffffff-dead' $run.Output
    }

    It 'checks and accepts a valid pointer in an explicitly selected additional repository' {
        [IO.File]::WriteAllText((Join-Path $script:AdditionalRepo 'consumer.ps1'),
            $script:PointerPrefix + '42e220c4-0003')
        $run = Invoke-Gate -Argument @('-AdditionalSourceRoot', $script:AdditionalRepo,
            '-Path', $script:AdditionalRepo, '-LinkMap', $script:AdditionalMap)
        Assert-Equal 0 $run.ExitCode $run.Output
        Assert-Match '1 pointer\(s\) checked' $run.Output
    }

    It 'keeps gitignored files outside an additional repository inventory' {
        [IO.File]::WriteAllText((Join-Path $script:AdditionalRepo '.gitignore'), 'ignored.ps1')
        [IO.File]::WriteAllText((Join-Path $script:AdditionalRepo 'ignored.ps1'),
            $script:PointerPrefix + '42ffffff-dead')
        [IO.File]::WriteAllText((Join-Path $script:AdditionalRepo 'consumer.ps1'),
            $script:PointerPrefix + '42e220c4-0003')
        $run = Invoke-Gate -Argument @('-AdditionalSourceRoot', $script:AdditionalRepo,
            '-Path', $script:AdditionalRepo, '-LinkMap', $script:AdditionalMap)
        Assert-Equal 0 $run.ExitCode $run.Output
        Assert-Match '1 pointer\(s\) checked' $run.Output
        Assert-False ($run.Output.Contains('ignored.ps1')) $run.Output
    }

    It 'applies explicit Path filtering inside an additional repository' {
        $selected = Join-Path $script:AdditionalRepo 'selected'
        $null = New-Item -ItemType Directory -Path $selected
        [IO.File]::WriteAllText((Join-Path $selected 'consumer.ps1'),
            $script:PointerPrefix + '42e220c4-0003')
        [IO.File]::WriteAllText((Join-Path $script:AdditionalRepo 'excluded.ps1'),
            $script:PointerPrefix + '42ffffff-dead')
        $run = Invoke-Gate -Argument @('-AdditionalSourceRoot', $script:AdditionalRepo,
            '-Path', $selected, '-LinkMap', $script:AdditionalMap)
        Assert-Equal 0 $run.ExitCode $run.Output
        Assert-Match '1 pointer\(s\) checked' $run.Output
    }

    It 'reports that a missing explicitly requested source repository cannot be checked' {
        $missing = Join-Path $script:Sandbox 'missing-source'
        $run = Invoke-Gate -Argument @('-Quiet', '-AdditionalSourceRoot', $missing,
            '-LinkMap', $script:AdditionalMap)
        Assert-Equal 2 $run.ExitCode $run.Output
        Assert-Match 'additional source checkout not found' $run.Output
    }
}

Describe 'the anchor gate discovers supported sibling layouts' {
    It 'checks <Scenario> in the <Layout> AmisAd layout' -TestCases @(
        foreach ($layout in @('direct', 'nested')) {
            foreach ($scenario in @('broken', 'valid', 'ignored', 'filtered', 'duplicate-explicit-root')) {
                @{ Layout = $layout; Scenario = $scenario }
            }
        }
    ) {
        param($Layout, $Scenario)
        $workspace = Join-Path $script:Sandbox ([Guid]::NewGuid().ToString('n'))
        $framework = Join-Path $workspace 'yuruna'
        foreach ($directory in @('framework/tools', 'framework/runner/modules', 'framework/automation', 'docs')) {
            $null = New-Item -ItemType Directory -Path (Join-Path $framework $directory) -Force
        }
        foreach ($relative in @('framework/tools/Test-RegionAnchor.ps1', 'framework/tools/Markdown.LocalAnchors.psm1')) {
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot $relative) -Destination (Join-Path $framework $relative)
        }
        Copy-AnchorPrelude -Root $framework
        $relativeRoot = if ($Layout -eq 'direct') { 'amisad.dev' } else { 'alius-git/amisad.dev' }
        $source = Join-Path $workspace $relativeRoot
        $null = New-Item -ItemType Directory -Path $source -Force
        foreach ($repository in @($framework, $source)) {
            $null = & git -C $repository init --quiet 2>&1
            Assert-Equal 0 $LASTEXITCODE 'the disposable workspace repository initializes'
        }
        [IO.File]::WriteAllText((Join-Path $framework 'docs/source-consistency.md'),
            "<a id=`"42e220c4-0003`"></a>`n`n# Image acquisition`n")
        $pointerPrefix = '# See https://yuruna.link/'
        $selected = $source
        if ($Scenario -eq 'filtered') {
            $selected = Join-Path $source 'selected'
            $null = New-Item -ItemType Directory -Path $selected
            [IO.File]::WriteAllText((Join-Path $source 'excluded.ps1'), $pointerPrefix + '42ffffff-dead')
        }
        [IO.File]::WriteAllText((Join-Path $selected 'consumer.ps1'),
            $pointerPrefix + $(if ($Scenario -eq 'broken') { '42ffffff-dead' } else { '42e220c4-0003' }))
        if ($Scenario -eq 'ignored') {
            [IO.File]::WriteAllText((Join-Path $source '.gitignore'), "ignored.ps1`n")
            [IO.File]::WriteAllText((Join-Path $source 'ignored.ps1'), $pointerPrefix + '42ffffff-dead')
        }
        $map = New-LinkMap -Name ([Guid]::NewGuid().ToString('n') + '.json') -Entry @(
            , @('fixture-doc', 'Fixture', 'https://github.com/alissonsol/yuruna/blob/main/docs/source-consistency.md'))
        $argv = @('-NoProfile', '-File', (Join-Path $framework 'framework/tools/Test-RegionAnchor.ps1'),
            '-Path', $selected, '-LinkMap', $map, '-AnchorManifest',
            (Join-Path $script:RepoRoot 'framework/localization/manifests/doc-anchors.json'))
        if ($Scenario -eq 'duplicate-explicit-root') { $argv += @('-AdditionalSourceRoot', $source) }
        $output = & pwsh @argv 2>&1 | Out-String
        if ($Scenario -eq 'broken') {
            Assert-Equal 1 $LASTEXITCODE $output
            Assert-Match 'amisad\.dev/consumer\.ps1' $output
        } else { Assert-Equal 0 $LASTEXITCODE $output }
        Assert-Match '1 pointer\(s\) checked' $output
        Assert-False ($output.Contains('ignored.ps1')) $output
        Assert-False ($output.Contains('excluded.ps1')) $output
    }
}

Describe 'local Markdown targets across workspace repositories' {
    It 'checks <Scenario> targets in <Repository> with query "<Query>"' -TestCases @(
        foreach ($repository in @('yuruna.link', 'amisad.dev')) {
            foreach ($scenario in @('valid', 'broken', 'missing')) {
                foreach ($query in @('', '?plain=1')) {
                    @{ Repository = $repository; Scenario = $scenario; Query = $query }
                }
            }
        }
    ) {
        param($Repository, $Scenario, $Query)
        $workspace = Join-Path $script:Sandbox ([Guid]::NewGuid().ToString('n'))
        $framework = Join-Path $workspace 'yuruna'
        foreach ($directory in @('framework/tools', 'framework/runner/modules', 'framework/automation')) {
            $null = New-Item -ItemType Directory -Path (Join-Path $framework $directory) -Force
        }
        foreach ($relative in @('framework/tools/Test-RegionAnchor.ps1', 'framework/tools/Markdown.LocalAnchors.psm1')) {
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot $relative) -Destination (Join-Path $framework $relative)
        }
        Copy-AnchorPrelude -Root $framework
        $source = Join-Path $workspace $Repository
        $null = New-Item -ItemType Directory -Path $source -Force
        foreach ($root in @($framework, $source)) {
            $null = & git -C $root init --quiet 2>&1
            Assert-Equal 0 $LASTEXITCODE 'the disposable workspace repository initializes'
        }
        if ($Scenario -ne 'missing') {
            $heading = if ($Scenario -eq 'valid') { '# Install' } else { '# Different heading' }
            [IO.File]::WriteAllText((Join-Path $source 'README.md'), $heading)
        }
        [IO.File]::WriteAllText((Join-Path $source 'consumer.ps1'),
            '# See https://yuruna.link/' + 'local-guide#install')
        $map = New-LinkMap -Name ([Guid]::NewGuid().ToString('n') + '.json') -Entry @(
            , @('local-guide', 'Local guide', "https://github.com/alissonsol/$Repository/blob/main/README.md$Query"))
        $output = & pwsh -NoProfile -File (Join-Path $framework 'framework/tools/Test-RegionAnchor.ps1') `
            -Path $source -LinkMap $map 2>&1 | Out-String
        $expected = if ($Scenario -eq 'valid') { 0 } else { 1 }
        Assert-Equal $expected $LASTEXITCODE $output
        Assert-False ($output.Contains('UNRESOLVABLE')) 'a local workspace target must be checked'
        Assert-Match '1 pointer\(s\) checked' $output
        if ($Scenario -ne 'valid') { Assert-Match 'README\.md has no heading' $output }
    }
}

Describe 'explicit Markdown anchors and Grafana fragment templates' {
    It 'checks <Scenario> without accepting missing static destinations' -TestCases @(
        @{ Scenario = 'table anchor'; Body = '| <a id="failure-class-network_timeout"></a>Network |'; Fragment = 'failure-class-network_timeout'; Expected = 0 },
        @{ Scenario = 'single quoted anchor'; Body = "<a id='Failure-Network'></a>"; Fragment = 'Failure-Network'; Expected = 0 },
        @{ Scenario = 'wrong case'; Body = '<a id="Failure-Network"></a>'; Fragment = 'failure-network'; Expected = 1 },
        @{ Scenario = 'missing anchor'; Body = '# Different'; Fragment = 'failure-class-network_timeout'; Expected = 1 },
        @{ Scenario = 'backtick example'; Body = "``````markdown`n<a id=`"failure-class-network_timeout`"></a>`n``````"; Fragment = 'failure-class-network_timeout'; Expected = 1 },
        @{ Scenario = 'tilde example'; Body = "~~~markdown`n<a id=`"failure-class-network_timeout`"></a>`n~~~"; Fragment = 'failure-class-network_timeout'; Expected = 1 },
        @{ Scenario = 'inline example'; Body = '`<a id="failure-class-network_timeout"></a>`'; Fragment = 'failure-class-network_timeout'; Expected = 1 },
        @{ Scenario = 'HTML comment'; Body = '<!-- <a id="failure-class-network_timeout"></a> -->'; Fragment = 'failure-class-network_timeout'; Expected = 1 },
        @{ Scenario = 'comment opener inside a fenced example'; Body = (@('```markdown', '<!--', '```', '<a id="failure-class-network_timeout"></a>') -join "`n"); Fragment = 'failure-class-network_timeout'; Expected = 0 },
        @{ Scenario = 'comment opener inside inline code'; Body = ('`<!--`' + "`n" + '<a id="failure-class-network_timeout"></a>'); Fragment = 'failure-class-network_timeout'; Expected = 0 },
        @{ Scenario = 'comment opener before a real heading'; Body = ('`<!--`' + "`n# Actual heading"); Fragment = 'actual-heading'; Expected = 0 },
        @{ Scenario = 'multiline HTML comment'; Body = (@('<!--', '<a id="failure-class-network_timeout"></a>', '-->', '# Actual heading') -join "`n"); Fragment = 'failure-class-network_timeout'; Expected = 1 },
        @{ Scenario = 'fence opener inside a real comment'; Body = (@('<!--', '```markdown', '-->', '<a id="failure-class-network_timeout"></a>') -join "`n"); Fragment = 'failure-class-network_timeout'; Expected = 0 },
        @{ Scenario = 'typed template'; Body = '<a id="failure-class-network_timeout"></a>'; Fragment = 'failure-class-${__value.raw}'; Expected = 0 },
        @{ Scenario = 'missing template prefix'; Body = '<a id="other-network_timeout"></a>'; Fragment = 'failure-class-${__value.raw}'; Expected = 1 },
        @{ Scenario = 'missing template suffix'; Body = '<a id="failure-class-network_timeout"></a>'; Fragment = 'failure-class-${__value.raw}-missing'; Expected = 1 },
        @{ Scenario = 'unknown template token'; Body = '<a id="failure-class-network_timeout"></a>'; Fragment = 'failure-class-${__value.typo}'; Expected = 1 },
        @{ Scenario = 'unterminated template token'; Body = '<a id="failure-class-"></a>'; Fragment = 'failure-class-${__value.raw'; Expected = 1 },
        @{ Scenario = 'template without static scope'; Body = '<a id="failure-class-network_timeout"></a>'; Fragment = '${__value.raw}'; Expected = 1 },
        @{ Scenario = 'template without a value'; Body = '<a id="failure-class-"></a>'; Fragment = 'failure-class-${__value.raw}'; Expected = 1 },
        @{ Scenario = 'broken static neighbor'; Body = '<a id="failure-class-network_timeout"></a>'; Fragment = 'failure-class-${__value.raw}'; Expected = 1 }
    ) {
        param($Scenario, $Body, $Fragment, $Expected)
        $project = Join-Path $script:Sandbox ([guid]::NewGuid().ToString('n'))
        $null = New-Item -ItemType Directory -Path $project
        $null = & git -C $project init --quiet 2>&1
        Assert-Equal 0 $LASTEXITCODE 'the disposable project initializes'
        [IO.File]::WriteAllText((Join-Path $project 'README.md'), $Body)
        $prefix = 'https://yuruna.link/' + 'fixture-doc#'
        $link = $prefix + $Fragment
        if ($Scenario -eq 'broken static neighbor') { $link += ' ' + $prefix + 'failure-class-absent' }
        [IO.File]::WriteAllText((Join-Path $project 'consumer.json'), (@{ url = $link } | ConvertTo-Json -Compress))
        $map = New-LinkMap -Name ([guid]::NewGuid().ToString('n') + '.json') -Entry @(
            , @('fixture-doc', 'Fixture', 'https://github.com/alissonsol/yuruna-project/blob/main/README.md'))
        $run = Invoke-Gate -Argument @('-ProjectRoot', $project, '-Path', $project, '-LinkMap', $map)
        Assert-Equal $Expected $run.ExitCode $run.Output
        if ($Scenario -eq 'typed template') {
            Assert-Match '1 template pointer\(s\).*runtime values require consumer validation' $run.Output
        }
        if ($Scenario -eq 'broken static neighbor') {
            Assert-Match '2 pointer\(s\) checked' $run.Output
            Assert-Match 'failure-class-absent' $run.Output
        }
    }
}

Describe 'published nonlocalized SBOM anchor authority' {
    BeforeEach {
        $workspace = Join-Path $script:Sandbox ('sbom-' + [Guid]::NewGuid().ToString('n'))
        $script:SbomRepo = Join-Path $workspace 'yuruna'
        $script:SbomProject = Join-Path $workspace 'yuruna-project'
        foreach ($directory in @('framework/tools', 'framework/runner/modules', 'framework/automation', 'docs/sbom', 'framework/localization/manifests')) {
            $null = New-Item -ItemType Directory -Path (Join-Path $script:SbomRepo $directory) -Force
        }
        $null = New-Item -ItemType Directory -Path (Join-Path $script:SbomProject 'docs/sbom') -Force
        foreach ($relative in @('framework/tools/Test-RegionAnchor.ps1', 'framework/tools/Update-LinkCatalog.ps1',
                'framework/tools/Markdown.LocalAnchors.psm1')) {
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot $relative) -Destination (Join-Path $script:SbomRepo $relative)
        }
        Copy-AnchorPrelude -Root $script:SbomRepo
        foreach ($repository in @($script:SbomRepo, $script:SbomProject)) {
            $null = & git -C $repository init --quiet 2>&1
            Assert-Equal 0 $LASTEXITCODE 'the disposable SBOM repository initializes'
        }
        $script:SbomDocument = Join-Path $script:SbomRepo 'docs/sbom/README.md'
        $script:SbomProjectDocument = Join-Path $script:SbomProject 'docs/sbom/README.md'
        [IO.File]::WriteAllText($script:SbomDocument, "<a id=`"42abcdef-0001`"></a>`n`n# Framework inventory`n")
        [IO.File]::WriteAllText($script:SbomProjectDocument, "<a id=`"42fedcba-0001`"></a>`n`n# Project inventory`n")
        $script:SbomConsumer = Join-Path $script:SbomRepo 'consumer.ps1'
        $script:SbomPointerPrefix = '# https://yuruna.link/'
        [IO.File]::WriteAllText($script:SbomConsumer, $script:SbomPointerPrefix + '42abcdef-0001')
        $script:SbomManifest = Join-Path $script:SbomRepo 'framework/localization/manifests/doc-anchors.json'
        [IO.File]::WriteAllText($script:SbomManifest, '{"schema":"yuruna.doc-anchors/v1","files":[]}')
        $script:SbomCatalog = New-LinkMap -Name ('sbom-' + [Guid]::NewGuid().ToString('n') + '.json') -Entry @(
            , @('42abcdef', 'Framework inventory', 'https://github.com/alissonsol/yuruna/blob/main/docs/sbom/README.md')
            , @('42fedcba', 'Project inventory', 'https://github.com/alissonsol/yuruna-project/blob/main/docs/sbom/README.md'))
    }

    It 'accepts published framework and project SBOM ids without adding them to the manifest' {
        [IO.File]::WriteAllText($script:SbomConsumer,
            $script:SbomPointerPrefix + '42abcdef-0001 and ' + $script:SbomPointerPrefix + '42fedcba-0001')
        $before = [IO.File]::ReadAllText($script:SbomManifest)
        $output = & pwsh -NoProfile -File (Join-Path $script:SbomRepo 'framework/tools/Test-RegionAnchor.ps1') `
            -ProjectRoot $script:SbomProject -Path $script:SbomConsumer -LinkMap $script:SbomCatalog -Quiet 2>&1 | Out-String
        Assert-Equal 0 $LASTEXITCODE $output
        Assert-StringEqual $before ([IO.File]::ReadAllText($script:SbomManifest)) 'local validation does not enroll SBOM documents'
    }

    It 'rejects missing, deleted, fenced, unpublished, and mismatched SBOM ids' -ForEach @(
        'missing', 'deleted', 'backtick-fenced', 'tilde-fenced', 'unpublished', 'mismatched', 'mismatched-prefix', 'conflicting-target') {
        switch ($_) {
            'missing' { Remove-Item -LiteralPath $script:SbomDocument }
            'deleted' { [IO.File]::WriteAllText($script:SbomDocument, '# Framework inventory') }
            'backtick-fenced' { [IO.File]::WriteAllText($script:SbomDocument, "````````markdown`n<a id=`"42abcdef-0001`"></a>`n````````") }
            'tilde-fenced' { [IO.File]::WriteAllText($script:SbomDocument, "~~~markdown`n<a id=`"42abcdef-0001`"></a>`n~~~") }
            'unpublished' { [IO.File]::WriteAllText($script:SbomCatalog, '[]') }
            'mismatched' { [IO.File]::WriteAllText($script:SbomConsumer, $script:SbomPointerPrefix + '42abcdef-0002') }
            'mismatched-prefix' { [IO.File]::WriteAllText($script:SbomDocument, '<a id="42aaaaaa-0001"></a>') }
            'conflicting-target' {
                $rows = ConvertFrom-Json -NoEnumerate -InputObject ([IO.File]::ReadAllText($script:SbomCatalog))
                $rows[0][2] = @($rows[0][2], 'https://example.com/elsewhere')
                [IO.File]::WriteAllText($script:SbomCatalog, (ConvertTo-Json -InputObject $rows -Depth 6))
            }
        }
        $output = & pwsh -NoProfile -File (Join-Path $script:SbomRepo 'framework/tools/Test-RegionAnchor.ps1') `
            -ProjectRoot $script:SbomProject -Path $script:SbomConsumer -LinkMap $script:SbomCatalog -Quiet 2>&1 | Out-String
        Assert-Equal 1 $LASTEXITCODE $output
        Assert-Match '42abcdef-000[12]' $output
        Assert-Match 'names no heading' $output
    }

    It 'preserves published SBOM rows, other file ids, and slug rows across generation' {
        $originalRows = ConvertFrom-Json -NoEnumerate -InputObject ([IO.File]::ReadAllText($script:SbomCatalog))
        $rows = @($originalRows) + @(
            , @('42aaaaaa', 'Unregistered public document', 'https://example.com/public.md')
            , @('legacy-doc', 'Legacy document', 'https://example.com/legacy'))
        [IO.File]::WriteAllText($script:SbomCatalog, (ConvertTo-Json -InputObject $rows -Depth 6))
        $expected = @($rows | ForEach-Object { ConvertTo-Json -InputObject $_ -Depth 6 -Compress })
        $output = & pwsh -NoProfile -File (Join-Path $script:SbomRepo 'framework/tools/Update-LinkCatalog.ps1') `
            -Catalog $script:SbomCatalog -Update 2>&1 | Out-String
        Assert-Equal 1 $LASTEXITCODE $output
        $actual = ConvertFrom-Json -NoEnumerate -InputObject ([IO.File]::ReadAllText($script:SbomCatalog))
        Assert-Equal 4 $actual.Count $output
        foreach ($row in $actual) {
            Assert-True ($expected -contains (ConvertTo-Json -InputObject $row -Depth 6 -Compress)) 'every published row retains its original identity'
        }
    }

    It 'rejects an invalid published SBOM row without changing the catalog' -ForEach @('missing', 'fenced', 'mismatched', 'conflicting-target') {
        switch ($_) {
            'missing' { Remove-Item -LiteralPath $script:SbomDocument }
            'fenced' { [IO.File]::WriteAllText($script:SbomDocument, "~~~`n<a id=`"42abcdef-0001`"></a>`n~~~") }
            'mismatched' { [IO.File]::WriteAllText($script:SbomDocument, '<a id="42aaaaaa-0001"></a>') }
            'conflicting-target' {
                $rows = ConvertFrom-Json -NoEnumerate -InputObject ([IO.File]::ReadAllText($script:SbomCatalog))
                $rows[0][2] = @($rows[0][2], 'https://example.com/elsewhere')
                [IO.File]::WriteAllText($script:SbomCatalog, (ConvertTo-Json -InputObject $rows -Depth 6))
            }
        }
        $before = [IO.File]::ReadAllText($script:SbomCatalog)
        $output = & pwsh -NoProfile -File (Join-Path $script:SbomRepo 'framework/tools/Update-LinkCatalog.ps1') `
            -Catalog $script:SbomCatalog -Update 2>&1 | Out-String
        Assert-Equal 2 $LASTEXITCODE $output
        Assert-StringEqual $before ([IO.File]::ReadAllText($script:SbomCatalog)) 'invalid local authority cannot rewrite published keys'
    }

    It 'rejects a manifest collision that would retarget a published file id' {
        $record = @{ id = '42abcdef'; repo = 'yuruna'; source = 'docs/other.md'; translations = @{}; anchors = @() }
        [IO.File]::WriteAllText($script:SbomManifest, (@{ schema = 'yuruna.doc-anchors/v1'; files = @($record) } | ConvertTo-Json -Depth 6))
        $before = [IO.File]::ReadAllText($script:SbomCatalog)
        $output = & pwsh -NoProfile -File (Join-Path $script:SbomRepo 'framework/tools/Update-LinkCatalog.ps1') `
            -Catalog $script:SbomCatalog -Update 2>&1 | Out-String
        Assert-Equal 2 $LASTEXITCODE $output
        Assert-Match 'would change its document target' $output
        Assert-StringEqual $before ([IO.File]::ReadAllText($script:SbomCatalog)) 'an existing file id cannot move to another document'
    }

    It 'rejects duplicate published keys with different targets before writing' {
        $rows = ConvertFrom-Json -NoEnumerate -InputObject ([IO.File]::ReadAllText($script:SbomCatalog))
        $rows = @($rows) + @(, @('42abcdef', 'Another target', 'https://example.com/other.md'))
        [IO.File]::WriteAllText($script:SbomCatalog, (ConvertTo-Json -InputObject $rows -Depth 6))
        $before = [IO.File]::ReadAllText($script:SbomCatalog)
        $output = & pwsh -NoProfile -File (Join-Path $script:SbomRepo 'framework/tools/Update-LinkCatalog.ps1') `
            -Catalog $script:SbomCatalog -Update 2>&1 | Out-String
        Assert-Equal 2 $LASTEXITCODE $output
        Assert-Match 'repeats published file id' $output
        Assert-StringEqual $before ([IO.File]::ReadAllText($script:SbomCatalog)) 'conflicting public keys cannot be silently retargeted'
    }

    It 'keeps slug aliases while refreshing a generated row for the same document' {
        $record = @{ id = '42aaaaaa'; repo = 'yuruna'; source = 'README.md'; translations = @{}; anchors = @() }
        [IO.File]::WriteAllText($script:SbomManifest, (@{ schema = 'yuruna.doc-anchors/v1'; files = @($record) } | ConvertTo-Json -Depth 6))
        $rows = ConvertFrom-Json -NoEnumerate -InputObject ([IO.File]::ReadAllText($script:SbomCatalog))
        $rows = @($rows) + @(, @(@('42aaaaaa', 'legacy-readme'), 'Existing title', 'https://github.com/alissonsol/yuruna/blob/main/README.md'))
        [IO.File]::WriteAllText($script:SbomCatalog, (ConvertTo-Json -InputObject $rows -Depth 6))
        $output = & pwsh -NoProfile -File (Join-Path $script:SbomRepo 'framework/tools/Update-LinkCatalog.ps1') `
            -Catalog $script:SbomCatalog -Update 2>&1 | Out-String
        Assert-Equal 1 $LASTEXITCODE $output
        $actual = ConvertFrom-Json -NoEnumerate -InputObject ([IO.File]::ReadAllText($script:SbomCatalog))
        $generated = @($actual | Where-Object { @($_[0]) -contains '42aaaaaa' })
        Assert-Equal 1 $generated.Count 'the generated id remains unique'
        Assert-True (@($generated[0][0]) -contains 'legacy-readme') 'the existing slug alias remains published'
    }
}

Describe 'implementation-note headings name the region their pointer sits in' {
    BeforeDiscovery {
        $script:FixtureLink = 'https://yuruna.link/'
    }

    BeforeAll {
        # Built by concatenation so the anchor gate, which scans this file, does not
        # read the fixture links as pointers into the real documents.
        $script:FixtureLink = 'https://yuruna.link/'
        $toolAst = [Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $script:RepoRoot 'framework/tools/Sync-DocumentAnchor.ps1'), [ref]$null, [ref]$null)
        foreach ($name in 'Get-HeadingHome', 'Get-PointerRegion', 'Find-HeadingRegionMismatch') {
            $definition = $toolAst.Find({ param($n)
                $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq $name }, $true)
            . ([scriptblock]::Create($definition.Extent.Text))
        }
        foreach ($variable in 'RegionMarkerPattern', 'CommentLinePattern') {
            $assignment = $toolAst.Find({ param($n)
                $n -is [Management.Automation.Language.AssignmentStatementAst] -and
                $n.Left.Extent.Text -ceq "`$$variable" }, $false)
            . ([scriptblock]::Create($assignment.Extent.Text))
        }
    }

    It 'reads a heading home from a <Form> heading' -TestCases @(
        @{ Form = 'path-prefixed'; Line = @('## framework/runner/modules/Run.ps1: Resolve paths', '', 'Body.'); Repo = $null; Path = 'framework/runner/modules/Run.ps1'; Name = 'Resolve paths' },
        @{ Form = 'root-file'; Line = @('## Invoke-YurunaSetup.ps1: 5. Storage'); Repo = $null; Path = 'Invoke-YurunaSetup.ps1'; Name = '5. Storage' },
        @{ Form = 'backticked path line'; Line = @('### Resolve paths', '', '`yuruna/test/Run.ps1`', '', 'Body.'); Repo = 'yuruna'; Path = 'test/Run.ps1'; Name = 'Resolve paths' }
    ) {
        param($Line, $Repo, $Path, $Name)
        $found = Get-HeadingHome -Line $Line -HeadingIndex 0
        $found.Repo | Should -Be $Repo
        $found.Path | Should -BeExactly $Path
        $found.Name | Should -BeExactly $Name
    }

    It 'gives no home to a heading that names no source file' {
        Get-HeadingHome -Line @('## Why the gate exists', '', 'Prose follows.') -HeadingIndex 0 | Should -BeNullOrEmpty
        Get-HeadingHome -Line @('### Section', '', 'Prose before `yuruna/test/Run.ps1`') -HeadingIndex 0 | Should -BeNullOrEmpty
    }

    It 'places a pointer in the region whose marker heads its comment block' {
        $lines = @('# --- REGION: Resolve paths', '# Why it is shaped this way.', ('# See ' + $script:FixtureLink + '42aaaaaa-0002'), '$a = 1')
        Get-PointerRegion -Line $lines -Index 2 | Should -BeExactly 'Resolve paths'
        $xml = @('<!-- --- REGION: Template body -->', ('<!-- See ' + $script:FixtureLink + '42aaaaaa-0003 -->'))
        Get-PointerRegion -Line $xml -Index 1 | Should -BeExactly 'Template body'
    }

    It 'does not judge a pointer under <Case>' -TestCases @(
        @{ Case = 'code between it and the marker'; Line = @('# --- REGION: Resolve paths', '$a = 1', ('# See ' + $script:FixtureLink + '42aaaaaa-0002')); Index = 2 },
        @{ Case = 'a blank line between it and the marker'; Line = @('# --- REGION: Resolve paths', '', ('# See ' + $script:FixtureLink + '42aaaaaa-0002')); Index = 2 },
        @{ Case = 'a marker that is itself a link'; Line = @(('# --- REGION: ' + $script:FixtureLink + '42bbbbbb-0001'), ('# See ' + $script:FixtureLink + '42aaaaaa-0002')); Index = 1 },
        @{ Case = 'no marker at all'; Line = @('# A comment.', ('# See ' + $script:FixtureLink + '42aaaaaa-0002')); Index = 1 },
        @{ Case = 'a code line of its own'; Line = @('# --- REGION: Resolve paths', ('$u = "' + $script:FixtureLink + '42aaaaaa-0002"')); Index = 1 }
    ) {
        param($Line, $Index)
        Get-PointerRegion -Line $Line -Index $Index | Should -BeNullOrEmpty
    }

    It 'reports a heading whose only pointer home differs, and spares a section shared by several regions' {
        $homes = @{
            '42aaaaaa-0002' = @{ Repo = $null; DocRepo = 'yuruna'; Path = 'src/run.ps1'; Name = 'Resolve paths'; Label = 'yuruna/docs/notes.md'; Heading = 'src/run.ps1: Resolve paths' }
            '42aaaaaa-0003' = @{ Repo = $null; DocRepo = 'yuruna'; Path = 'src/run.ps1'; Name = 'Old name'; Label = 'yuruna/docs/notes.md'; Heading = 'src/run.ps1: Old name' }
            '42aaaaaa-0005' = @{ Repo = $null; DocRepo = 'yuruna'; Path = 'src/run.ps1'; Name = 'Family'; Label = 'yuruna/docs/notes.md'; Heading = 'src/run.ps1: Family' }
            '42aaaaaa-0006' = @{ Repo = 'yuruna'; DocRepo = 'yuruna'; Path = 'src/run.ps1'; Name = 'Moved'; Label = 'yuruna/docs/notes.md'; Heading = 'Moved' }
        }
        $pointers = @(
            [pscustomobject]@{ Id = '42aaaaaa-0002'; Repo = 'yuruna'; Path = 'src/run.ps1'; Line = 2; Region = 'Resolve paths' }
            [pscustomobject]@{ Id = '42aaaaaa-0003'; Repo = 'yuruna'; Path = 'src/run.ps1'; Line = 7; Region = 'New name' }
            [pscustomobject]@{ Id = '42aaaaaa-0005'; Repo = 'yuruna'; Path = 'src/run.ps1'; Line = 9; Region = 'Family' }
            [pscustomobject]@{ Id = '42aaaaaa-0005'; Repo = 'yuruna'; Path = 'src/other.ps1'; Line = 4; Region = 'Family' }
            [pscustomobject]@{ Id = '42aaaaaa-0006'; Repo = 'yuruna'; Path = 'src/elsewhere.ps1'; Line = 3; Region = 'Moved' }
            [pscustomobject]@{ Id = '42ffffff-0001'; Repo = 'yuruna'; Path = 'src/run.ps1'; Line = 12; Region = 'Unregistered' }
        )
        $found = @(Find-HeadingRegionMismatch -HomeById $homes -Pointer $pointers)
        $found.Count | Should -Be 2
        ($found | Where-Object Id -eq '42aaaaaa-0003').Region | Should -BeExactly 'New name'
        ($found | Where-Object Id -eq '42aaaaaa-0006').Pointer | Should -BeExactly 'yuruna/src/elsewhere.ps1:3'
    }

    It 'fails on a heading that names another region than its pointer, and asks only that on its own' {
        $fixture = Join-Path $script:Sandbox 'heading-region/yuruna'
        foreach ($dir in @('framework/tools', 'framework/runner/modules', 'docs', 'framework/localization/manifests', 'src')) {
            $null = New-Item -ItemType Directory -Path (Join-Path $fixture $dir) -Force
        }
        $generator = Join-Path $fixture 'framework/tools/Sync-DocumentAnchor.ps1'
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'framework/tools/Sync-DocumentAnchor.ps1') -Destination $generator
        Copy-AnchorPrelude -Root $fixture
        [IO.File]::WriteAllText((Join-Path $fixture 'docs/notes.md'), ((@(
            '<a id="42aaaaaa-0001"></a>', '', '# Notes', '',
            '<a id="42aaaaaa-0002"></a>', '', '## src/run.ps1: Resolve paths', '', 'Body.', '',
            '<a id="42aaaaaa-0003"></a>', '', '## src/run.ps1: Old name', '', 'Body.', '',
            '<a id="42aaaaaa-0004"></a>', '', '## src/run.ps1: Family', '', 'Body.', '') -join "`n")))
        [IO.File]::WriteAllText((Join-Path $fixture 'src/run.ps1'), ((@(
            '# --- REGION: Resolve paths', ('# See ' + $script:FixtureLink + '42aaaaaa-0002'), '$a = 1', '',
            '# --- REGION: New name', '# Explains why.', ('# See ' + $script:FixtureLink + '42aaaaaa-0003'), '$b = 2', '',
            '# --- REGION: Family', ('# See ' + $script:FixtureLink + '42aaaaaa-0004'), '',
            'function Get-X {', ('    # See ' + $script:FixtureLink + '42aaaaaa-0002'), '}', '') -join "`n")))
        [IO.File]::WriteAllText((Join-Path $fixture 'src/other.ps1'), ((@(
            '# --- REGION: Family', ('# See ' + $script:FixtureLink + '42aaaaaa-0004'), '') -join "`n")))
        $record = [ordered]@{ id = '42aaaaaa'; repo = 'yuruna'; source = 'docs/notes.md'; translations = [ordered]@{}; anchors = @() }
        [IO.File]::WriteAllText((Join-Path $fixture 'framework/localization/manifests/doc-anchors.json'),
            (([ordered]@{ schema = 'yuruna.doc-anchors/v1'; files = @($record) } | ConvertTo-Json -Depth 8) + "`n"))
        & git init --quiet $fixture 2>&1 | Out-Null
        $null = & pwsh -NoProfile -File $generator -Update -Quiet 2>&1

        $plain = & pwsh -NoProfile -File $generator -Check -Quiet 2>&1 | Out-String
        Assert-Equal 0 $LASTEXITCODE $plain
        Assert-True ($plain -notmatch 'Heading check') 'the heading check runs only when asked for'

        $output = & pwsh -NoProfile -File $generator -Check -Quiet -HeadingRegion 2>&1 | Out-String
        Assert-Equal 1 $LASTEXITCODE "a heading that names another region than its pointer fails the check: $output"
        Assert-Match ([regex]::Escape("heading yuruna/docs/notes.md 42aaaaaa-0003 'src/run.ps1: Old name': its pointer yuruna/src/run.ps1:7 sits in region 'New name'")) $output
        Assert-Match 'Heading check: 1 heading pointer' $output
        Assert-True ($output -notmatch '42aaaaaa-0002''') 'a heading that names its pointer region is not reported'
        Assert-True ($output -notmatch '42aaaaaa-0004''') 'a section shared by several regions is not judged'

        $source = Join-Path $fixture 'src/run.ps1'
        [IO.File]::WriteAllText($source, ([IO.File]::ReadAllText($source).Replace('# --- REGION: New name', '# --- REGION: Old name')))
        $renamed = & pwsh -NoProfile -File $generator -HeadingRegion -Quiet 2>&1 | Out-String
        Assert-Equal 0 $LASTEXITCODE "a heading that names its pointer region again passes: $renamed"
        Assert-Match 'Heading check: 0 heading pointer' $renamed

        # A heading with no id yet is the anchor check's finding. The region-anchor
        # gate asks -HeadingRegion alone, so that finding must not decide its verdict.
        [IO.File]::AppendAllText((Join-Path $fixture 'docs/notes.md'), "`n## A heading with no id yet`n`nBody.`n")
        $anchors = & pwsh -NoProfile -File $generator -Check -Quiet 2>&1 | Out-String
        Assert-Equal 1 $LASTEXITCODE "the anchor check reports the heading with no id: $anchors"
        $headingOnly = & pwsh -NoProfile -File $generator -HeadingRegion -Quiet 2>&1 | Out-String
        Assert-Equal 0 $LASTEXITCODE "on its own, -HeadingRegion judges only where headings point: $headingOnly"
        Assert-True ($headingOnly -notmatch 'no anchor id') "the anchor finding is reported by -Check alone: $headingOnly"
        $both = & pwsh -NoProfile -File $generator -Check -HeadingRegion -Quiet 2>&1 | Out-String
        Assert-Equal 1 $LASTEXITCODE "with -Check, the anchor finding still fails the run: $both"
    }

    It 'judges a pointer in the amisad.dev checkout, named as an additional source root or found in its fallback folder' {
        $workspace = Join-Path $script:Sandbox 'heading-region-amisad'
        $fixture = Join-Path $workspace 'yuruna'
        foreach ($dir in @('framework/tools', 'framework/runner/modules', 'docs', 'framework/localization/manifests')) {
            $null = New-Item -ItemType Directory -Path (Join-Path $fixture $dir) -Force
        }
        $generator = Join-Path $fixture 'framework/tools/Sync-DocumentAnchor.ps1'
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'framework/tools/Sync-DocumentAnchor.ps1') -Destination $generator
        Copy-AnchorPrelude -Root $fixture
        # Headings whose home is amisad.dev code, in the backticked-path form.
        [IO.File]::WriteAllText((Join-Path $fixture 'docs/notes.md'), ((@(
            '<a id="42aaaaaa-0001"></a>', '', '# Notes', '',
            '<a id="42aaaaaa-0002"></a>', '', '### Resolve paths', '', '`amisad.dev/poc/run.ps1`', '', 'Body.', '',
            '<a id="42aaaaaa-0003"></a>', '', '### Old name', '', '`amisad.dev/poc/run.ps1`', '', 'Body.', '') -join "`n")))
        $record = [ordered]@{ id = '42aaaaaa'; repo = 'yuruna'; source = 'docs/notes.md'; translations = [ordered]@{}; anchors = @() }
        [IO.File]::WriteAllText((Join-Path $fixture 'framework/localization/manifests/doc-anchors.json'),
            (([ordered]@{ schema = 'yuruna.doc-anchors/v1'; files = @($record) } | ConvertTo-Json -Depth 8) + "`n"))
        & git init --quiet $fixture 2>&1 | Out-Null
        $null = & pwsh -NoProfile -File $generator -Update -Quiet 2>&1
        $writeCheckout = {
            param([string]$Root)
            $null = New-Item -ItemType Directory -Path (Join-Path $Root 'poc') -Force
            [IO.File]::WriteAllText((Join-Path $Root 'poc/run.ps1'), ((@(
                '# --- REGION: Resolve paths', ('# See ' + $script:FixtureLink + '42aaaaaa-0002'), '$a = 1', '',
                '# --- REGION: New name', ('# See ' + $script:FixtureLink + '42aaaaaa-0003'), '$b = 2', '') -join "`n")))
            & git init --quiet $Root 2>&1 | Out-Null
        }
        $finding = [regex]::Escape("heading yuruna/docs/notes.md 42aaaaaa-0003 'Old name': its pointer amisad.dev/poc/run.ps1:6 sits in region 'New name'")

        # A checkout the inventory cannot see is judged only when named.
        $elsewhere = Join-Path $script:Sandbox 'heading-region-elsewhere/amisad.dev'
        & $writeCheckout -Root $elsewhere
        $silent = & pwsh -NoProfile -File $generator -Check -Quiet -HeadingRegion 2>&1 | Out-String
        Assert-Equal 0 $LASTEXITCODE $silent
        Assert-Match 'Heading check: 0 heading pointer' $silent
        $named = & pwsh -NoProfile -File $generator -Check -Quiet -HeadingRegion -AdditionalSourceRoot $elsewhere 2>&1 | Out-String
        Assert-Equal 1 $LASTEXITCODE "a heading that names another region than its amisad.dev pointer fails the check: $named"
        Assert-Match $finding $named
        Assert-Match 'Heading check: 1 heading pointer' $named
        Assert-True ($named -notmatch '42aaaaaa-0002''') 'a heading that names its amisad.dev pointer region is not reported'
        $null = & pwsh -NoProfile -File $generator -Check -Quiet -HeadingRegion -AdditionalSourceRoot (Join-Path $script:Sandbox 'no-such-checkout') 2>&1 | Out-String
        Assert-Equal 2 $LASTEXITCODE 'a named checkout that is absent is no verdict'

        # The checkout is not a sibling of the framework: its fallback folder is alius-git/amisad.dev.
        & $writeCheckout -Root (Join-Path $workspace 'alius-git/amisad.dev')
        $output = & pwsh -NoProfile -File $generator -Check -Quiet -HeadingRegion 2>&1 | Out-String
        Assert-Equal 1 $LASTEXITCODE $output
        Assert-Match $finding $output
        Assert-Match 'Heading check: 1 heading pointer' $output
    }

    It 'judges a pointer in the amisad.dev checkout beside the framework ahead of its fallback folder' {
        $workspace = Join-Path $script:Sandbox 'heading-region-amisad-beside'
        $fixture = Join-Path $workspace 'yuruna'
        foreach ($dir in @('framework/tools', 'framework/runner/modules', 'docs', 'framework/localization/manifests')) {
            $null = New-Item -ItemType Directory -Path (Join-Path $fixture $dir) -Force
        }
        $generator = Join-Path $fixture 'framework/tools/Sync-DocumentAnchor.ps1'
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'framework/tools/Sync-DocumentAnchor.ps1') -Destination $generator
        Copy-AnchorPrelude -Root $fixture
        [IO.File]::WriteAllText((Join-Path $fixture 'docs/notes.md'), ((@(
            '<a id="42aaaaaa-0001"></a>', '', '# Notes', '',
            '<a id="42aaaaaa-0002"></a>', '', '### Old name', '', '`amisad.dev/poc/run.ps1`', '', 'Body.', '') -join "`n")))
        $record = [ordered]@{ id = '42aaaaaa'; repo = 'yuruna'; source = 'docs/notes.md'; translations = [ordered]@{}; anchors = @() }
        [IO.File]::WriteAllText((Join-Path $fixture 'framework/localization/manifests/doc-anchors.json'),
            (([ordered]@{ schema = 'yuruna.doc-anchors/v1'; files = @($record) } | ConvertTo-Json -Depth 8) + "`n"))
        & git init --quiet $fixture 2>&1 | Out-Null
        $null = & pwsh -NoProfile -File $generator -Update -Quiet 2>&1
        $writeCheckout = {
            param([string]$Root, [string]$Region)
            $null = New-Item -ItemType Directory -Path (Join-Path $Root 'poc') -Force
            [IO.File]::WriteAllText((Join-Path $Root 'poc/run.ps1'), ((@(
                "# --- REGION: $Region", ('# See ' + $script:FixtureLink + '42aaaaaa-0002'), '$a = 1', '') -join "`n")))
            & git init --quiet $Root 2>&1 | Out-Null
        }
        # The checkout beside the framework moved the pointer; the one in the
        # fallback folder did not. Were both read, the section would have two
        # homes and be spared, so the finding shows only the first was judged.
        & $writeCheckout -Root (Join-Path $workspace 'amisad.dev') -Region 'New name'
        & $writeCheckout -Root (Join-Path $workspace 'alius-git/amisad.dev') -Region 'Old name'
        $output = & pwsh -NoProfile -File $generator -HeadingRegion -Quiet 2>&1 | Out-String
        Assert-Equal 1 $LASTEXITCODE $output
        Assert-Match ([regex]::Escape("heading yuruna/docs/notes.md 42aaaaaa-0002 'Old name': its pointer amisad.dev/poc/run.ps1:2 sits in region 'New name'")) $output
        Assert-Match 'Heading check: 1 heading pointer' $output
    }

    It 'fails the region-anchor gate on a heading that names another region only when asked' {
        $framework = Join-Path $script:Sandbox ('heading-gate-' + [Guid]::NewGuid().ToString('n') + '/yuruna')
        foreach ($dir in @('framework/tools', 'framework/runner/modules', 'framework/automation', 'docs', 'framework/localization/manifests', 'src')) {
            $null = New-Item -ItemType Directory -Path (Join-Path $framework $dir) -Force
        }
        foreach ($relative in @('framework/tools/Test-RegionAnchor.ps1', 'framework/tools/Sync-DocumentAnchor.ps1', 'framework/tools/Markdown.LocalAnchors.psm1')) {
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot $relative) -Destination (Join-Path $framework $relative)
        }
        Copy-AnchorPrelude -Root $framework
        [IO.File]::WriteAllText((Join-Path $framework 'docs/notes.md'), ((@(
            '<a id="42aaaaaa-0001"></a>', '', '# Notes', '',
            '<a id="42aaaaaa-0002"></a>', '', '## src/run.ps1: Resolve paths', '', 'Body.', '') -join "`n")))
        $record = [ordered]@{ id = '42aaaaaa'; repo = 'yuruna'; source = 'docs/notes.md'; translations = [ordered]@{}; anchors = @() }
        [IO.File]::WriteAllText((Join-Path $framework 'framework/localization/manifests/doc-anchors.json'),
            (([ordered]@{ schema = 'yuruna.doc-anchors/v1'; files = @($record) } | ConvertTo-Json -Depth 8) + "`n"))
        & git init --quiet $framework 2>&1 | Out-Null
        $null = & pwsh -NoProfile -File (Join-Path $framework 'framework/tools/Sync-DocumentAnchor.ps1') -Update -Quiet 2>&1
        $map = New-LinkMap -Name ([Guid]::NewGuid().ToString('n') + '.json') -Entry @(
            , @('42aaaaaa', 'Notes', 'https://github.com/alissonsol/yuruna/blob/main/docs/notes.md'))
        $source = Join-Path $framework 'src/run.ps1'
        # Only the fixture source is scanned: the copied tools carry pointers into the real documents.
        $runGate = {
            param([string[]]$Extra)
            $argv = @('-NoProfile', '-File', (Join-Path $framework 'framework/tools/Test-RegionAnchor.ps1'),
                '-Path', (Join-Path $framework 'src'), '-LinkMap', $map) + $Extra
            $text = (& pwsh @argv 2>&1 | Out-String) -replace '\e\[[0-9;?]*[A-Za-z]', ''
            return @{ Output = $text; ExitCode = $LASTEXITCODE }
        }

        [IO.File]::WriteAllText($source, ((@('# --- REGION: Resolve paths', ('# See ' + $script:FixtureLink + '42aaaaaa-0002'), '$a = 1', '') -join "`n")))
        $agrees = & $runGate @('-HeadingRegion')
        Assert-Equal 0 $agrees.ExitCode $agrees.Output
        Assert-Match 'Heading check: 0 heading pointer' $agrees.Output

        [IO.File]::WriteAllText($source, ((@('# --- REGION: New name', ('# See ' + $script:FixtureLink + '42aaaaaa-0002'), '$a = 1', '') -join "`n")))
        $unasked = & $runGate @()
        Assert-Equal 0 $unasked.ExitCode "the pointer still resolves, and nothing asked where its heading points: $($unasked.Output)"
        $moved = & $runGate @('-HeadingRegion')
        Assert-Equal 1 $moved.ExitCode $moved.Output
        Assert-Match ([regex]::Escape("heading yuruna/docs/notes.md 42aaaaaa-0002 'src/run.ps1: Resolve paths': its pointer yuruna/src/run.ps1:2 sits in region 'New name'")) $moved.Output
    }

    It 'judges the project checkout it is given, and reports a heading check that could not run as such' {
        $framework = Join-Path $script:Sandbox ('heading-project-' + [Guid]::NewGuid().ToString('n') + '/yuruna')
        foreach ($dir in @('framework/tools', 'framework/runner/modules', 'framework/automation', 'docs', 'framework/localization/manifests', 'src')) {
            $null = New-Item -ItemType Directory -Path (Join-Path $framework $dir) -Force
        }
        foreach ($relative in @('framework/tools/Test-RegionAnchor.ps1', 'framework/tools/Sync-DocumentAnchor.ps1', 'framework/tools/Markdown.LocalAnchors.psm1')) {
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot $relative) -Destination (Join-Path $framework $relative)
        }
        Copy-AnchorPrelude -Root $framework
        # A heading whose home is a project file, named by its repository path.
        [IO.File]::WriteAllText((Join-Path $framework 'docs/notes.md'), ((@(
            '<a id="42aaaaaa-0001"></a>', '', '# Notes', '',
            '<a id="42aaaaaa-0002"></a>', '', '### Old name', '', '`yuruna-project/src/run.ps1`', '', 'Body.', '') -join "`n")))
        $record = [ordered]@{ id = '42aaaaaa'; repo = 'yuruna'; source = 'docs/notes.md'; translations = [ordered]@{}; anchors = @() }
        [IO.File]::WriteAllText((Join-Path $framework 'framework/localization/manifests/doc-anchors.json'),
            (([ordered]@{ schema = 'yuruna.doc-anchors/v1'; files = @($record) } | ConvertTo-Json -Depth 8) + "`n"))
        & git init --quiet $framework 2>&1 | Out-Null
        $generator = Join-Path $framework 'framework/tools/Sync-DocumentAnchor.ps1'
        $null = & pwsh -NoProfile -File $generator -Update -Quiet 2>&1
        # The project the gate is given, which is not the sibling of this framework.
        $project = Join-Path $script:Sandbox ('heading-elsewhere-' + [Guid]::NewGuid().ToString('n') + '/project')
        $null = New-Item -ItemType Directory -Path (Join-Path $project 'src') -Force
        [IO.File]::WriteAllText((Join-Path $project 'src/run.ps1'), ((@('# --- REGION: New name', ('# See ' + $script:FixtureLink + '42aaaaaa-0002'), '$a = 1', '') -join "`n")))
        & git init --quiet $project 2>&1 | Out-Null

        $sibling = & pwsh -NoProfile -File $generator -HeadingRegion -Quiet 2>&1 | Out-String
        Assert-Equal 0 $LASTEXITCODE "with no project checkout beside the framework there is no project pointer to judge: $sibling"
        $given = & pwsh -NoProfile -File $generator -HeadingRegion -Quiet -ProjectRoot $project 2>&1 | Out-String
        Assert-Equal 1 $LASTEXITCODE "the project named by -ProjectRoot is the one judged: $given"
        Assert-Match ([regex]::Escape("its pointer yuruna-project/src/run.ps1:2 sits in region 'New name'")) $given
        $absent = & pwsh -NoProfile -File $generator -HeadingRegion -Quiet -ProjectRoot (Join-Path $project 'missing') 2>&1 | Out-String
        Assert-Equal 2 $LASTEXITCODE "a named project that is not there is no verdict: $absent"

        $map = New-LinkMap -Name ([Guid]::NewGuid().ToString('n') + '.json') -Entry @(
            , @('42aaaaaa', 'Notes', 'https://github.com/alissonsol/yuruna/blob/main/docs/notes.md'))
        $argv = @('-NoProfile', '-File', (Join-Path $framework 'framework/tools/Test-RegionAnchor.ps1'),
            '-Path', (Join-Path $framework 'src'), '-LinkMap', $map, '-HeadingRegion', '-ProjectRoot', $project)
        $forwarded = (& pwsh @argv 2>&1 | Out-String) -replace '\e\[[0-9;?]*[A-Za-z]', ''
        Assert-Equal 1 $LASTEXITCODE "the region-anchor gate hands its project to the heading check: $forwarded"

        # A heading check that cannot start is no verdict, never a pass.
        Remove-Item -LiteralPath $generator -Force
        $missing = (& pwsh @argv 2>&1 | Out-String) -replace '\e\[[0-9;?]*[A-Za-z]', ''
        Assert-Equal 2 $LASTEXITCODE "a heading check that could not run must not pass the row: $missing"
    }
}
