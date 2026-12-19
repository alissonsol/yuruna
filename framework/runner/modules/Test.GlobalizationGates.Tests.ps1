<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42a4c7d2-1f58-4b93-8c07-5e6d2a91f374
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test globalization gates registry performance pester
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
    Run the globalization gates that only fail when something is actually wrong,
    and hold the one list they all read.
.DESCRIPTION
    Several tools have to agree about which files the project ships to a
    browser. When each kept its own list, a directory could appear in one and
    not another, and a file would then pass only the checks somebody remembered
    to point at it -- which is indistinguishable from passing all of them. They
    now read framework/localization/manifests/browser-sources.json, and this suite is
    what notices when the registry stops describing the tree.

    The performance rows here are the cheap deterministic ones: bytes and
    request counts, measured from the working tree, identical on any machine.
    That is what lets them sit in an ordinary suite. Timing is a different
    instrument with different failure modes and lives in its own harness.

    The generated-artifact and product-matrix cases are in
    Test.GlobalizationGatesArtifacts.Tests.ps1 and
    Test.GlobalizationGatesProduct.Tests.ps1, which run this file's setup, so
    the three files run at once.

    Run through framework/tools/Invoke-SingleTestSuite.ps1 and inspect its NUnit result file.
#>

BeforeAll {
$here = Split-Path -Parent $PSCommandPath

Import-Module (Join-Path $here 'Test.ProductGlobalization.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
Import-Module PSScriptAnalyzer -ErrorAction SilentlyContinue

$script:RepoRoot = Get-YurunaTestRepoRoot -SuiteDirectory $here
$script:PowerShell = (Get-Process -ID $PID).Path
$script:EnabledProductMatrixPassed = $false
$script:RegistryPath = Join-Path $script:RepoRoot 'framework/localization/manifests/browser-sources.json'
$script:Registry = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($script:RegistryPath))
$script:CrossRepoPath = Join-Path $script:RepoRoot 'framework/tools/Invoke-CrossRepositoryGate.ps1'
$script:CrossRepoAst = [Management.Automation.Language.Parser]::ParseFile(
    $script:CrossRepoPath, [ref]$null, [ref]$null)
$script:LintAst = [Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $script:RepoRoot 'framework/tools/Invoke-Lint.ps1'), [ref]$null, [ref]$null)

# The tests that call this read a sibling checkout itself. A workspace without
# it has nothing for them to check, and that has to fail: skipped, a project or
# a link map nobody read would count as passing its gates.
function Confirm-SiblingCheckout {
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateSet('yuruna-project', 'yuruna.link')][string[]]$Name)

    foreach ($checkout in $Name) {
        $path = Join-Path (Split-Path -Parent $script:RepoRoot) $checkout
        Assert-True (Test-Path -LiteralPath $path -PathType Container) `
            "the $checkout checkout has to sit beside this one; there is none at '$path'. Clone it there and run this suite again."
    }
}

function Get-CrossRepoFunction {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
        Justification = 'Name is used inside the AST predicate, which the analyzer does not follow.')]
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name)

    $function = $script:CrossRepoAst.FindAll({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
        }, $true) | Select-Object -First 1
    if (-not $function) { return '' }
    return $function.Extent.Text
}

function Get-LintFunction {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
        Justification = 'Name is used inside the AST predicate, which the analyzer does not follow.')]
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name)

    $function = $script:LintAst.FindAll({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
        }, $true) | Select-Object -First 1
    if (-not $function) { return '' }
    return $function.Extent.Text
}

function Get-InlineScriptBody {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Source, [switch]$GoSource)
    $candidates = [Collections.Generic.List[string]]::new()
    if ($GoSource) {
        # Go source is not one HTML document. Keep distinct literals separate;
        # concatenate only adjacent literal operands of the same expression.
        $tokens = [regex]::Matches($Source, '(?s)//[^\r\n]*|/\*.*?\*/|"(?:\\.|[^"\\])*"|`[^`]*`|''(?:\\.|[^''\\])*''')
        $lastEnd = -1
        foreach ($token in $tokens) {
            $value = $token.Value
            if ($value.StartsWith('//') -or $value.StartsWith('/*') -or $value.StartsWith("'")) { continue }
            $literal = $value.Substring(1, $value.Length - 2)
            if ($value.StartsWith('"')) {
                try { $literal = [regex]::Unescape($literal) } catch { $literal = $value.Substring(1, $value.Length - 2) }
            }
            $between = if ($lastEnd -ge 0) { $Source.Substring($lastEnd, $token.Index - $lastEnd) } else { '' }
            $between = [regex]::Replace($between, '(?s)//[^\r\n]*|/\*.*?\*/', '')
            if ($candidates.Count -gt 0 -and $between -match '^\s*\+\s*$') {
                $candidates[$candidates.Count - 1] += $literal
            } else { $candidates.Add($literal) }
            $lastEnd = $token.Index + $token.Length
        }
    } else { $candidates.Add($Source) }
    foreach ($candidate in $candidates) {
        foreach ($block in [regex]::Matches($candidate, '(?s)<script(?![^>]*\bsrc=)[^>]*>(.*?)</script>')) {
            if ($block.Groups[1].Value.Trim()) { $block.Groups[1].Value }
        }
    }
}

function Invoke-Gate {
    <#
    .SYNOPSIS
        Run one tool and return its exit code and output together.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$Script, [string[]]$Arguments = @())
    $path = Join-Path $script:RepoRoot $Script
    $key = $Script + '|' + (ConvertTo-Json -InputObject @($Arguments | Where-Object { $_ -ne '-Quiet' }) -Compress)
    if (-not (Get-Variable -Name ReadOnlyGateResults -Scope Script -ErrorAction SilentlyContinue)) { $script:ReadOnlyGateResults = @{} }
    if ($script:ReadOnlyGateResults.ContainsKey($key)) { return $script:ReadOnlyGateResults[$key] }
    $output = & $script:PowerShell -NoProfile -File $path @Arguments 2>&1 | Out-String
    $result = @{ Code = $LASTEXITCODE; Output = $output }
    if ($result.Code -eq 0 -and $Arguments.Count -eq @($Arguments | Where-Object { $_ -eq '-Quiet' }).Count) { $script:ReadOnlyGateResults[$key] = $result }
    return $result
}

function Get-PrivateNameOrigin {
    <#
    .SYNOPSIS
        Where a generated artifact picked a token up, as a source position.
    .DESCRIPTION
        A generator records the position it copied each literal from, so the
        artifact can name the source line that has to change rather than only
        the file that repeated it. An artifact that is not a record of
        positions, or whose matching record carries none, still has to report
        something actionable, so its own line number is the fallback.
    .OUTPUTS
        [string[]]
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][string]$Token
    )

    $origin = [Collections.Generic.List[string]]::new()
    try {
        $stack = [Collections.Generic.Stack[object]]::new()
        $stack.Push((ConvertFrom-Json -InputObject $Text))
        while ($stack.Count -gt 0) {
            $node = $stack.Pop()
            if ($null -eq $node -or $node -is [string] -or $node -is [ValueType]) { continue }
            if ($node -is [Collections.IEnumerable]) {
                foreach ($item in $node) { $stack.Push($item) }
                continue
            }
            $carries = $false
            foreach ($property in $node.PSObject.Properties) {
                $value = $property.Value
                if ($value -is [string] -and $value.Contains($Token)) { $carries = $true }
                else { $stack.Push($value) }
            }
            if (-not $carries -or -not $node.file) { continue }
            $where = [string]$node.file
            if ($node.line) { $where += ":$($node.line)" }
            $origin.Add($where)
        }
    } catch {
        # Not JSON, or a shape the walk cannot read. Either way the artifact
        # holds no position this can trust, so a partial answer is discarded
        # and the fallback below reports the token's own line.
        $origin.Clear()
    }
    if ($origin.Count -eq 0) {
        $line = @($Text -split "`n")
        for ($i = 0; $i -lt $line.Count; $i++) {
            if ($line[$i].Contains($Token)) { $origin.Add("its own line $($i + 1)"); break }
        }
    }
    return [string[]]@($origin | Select-Object -Unique)
}

function Invoke-EnabledProductMatrix {
    [CmdletBinding()]
    param()
    if ($script:EnabledProductMatrixPassed) { return }
    $matrixBefore = @{}
    foreach ($file in Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'framework/localization/generated') -File -Recurse) {
        $matrixBefore[$file.FullName] = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
    }
    # The product checks are separate processes with no shared output, so the
    # set runs them at once; the slowest one, not their sum, sets the time.
    Invoke-ProductGlobalizationCheckSet -Check @(
        @{ Kind = 'JsTest'; Path = 'framework/runner/status' }
        @{ Kind = 'JsTest'; Path = 'framework/runner/extension' }
        @{ Kind = 'Go'; Path = 'framework/runner/extension' }
        @{ Kind = 'Pester'; Path = 'framework/runner/modules/Test.CultureMatrix.Tests.ps1' }
        @{ Kind = 'Pester'; Path = 'framework/runner/modules/Test.HostServiceLocale.Tests.ps1' }
        @{ Kind = 'Pester'; Path = 'framework/runner/modules/Test.ProjectLocaleMap.Tests.ps1' }
    )
    foreach ($file in $matrixBefore.Keys) {
        Assert-True ([string]::Equals($matrixBefore[$file], (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash, [StringComparison]::Ordinal)) "runtime rendering mutated $file"
    }
    $script:ProductMatrixImmutableEvidence = $matrixBefore
    $script:EnabledProductMatrixPassed = $true
}

function New-PerfFixture {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Creates only disposable files and a disposable Git index below Pester TestDrive.')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $root = Join-Path $TestDrive ([Guid]::NewGuid().ToString('n'))
    $site = Join-Path $root 'site'
    New-Item -ItemType Directory -Path $site -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $site 'index.html'),
        '<!doctype html><script>var ready = true;</script>')
    & git -C $root init --quiet
    & git -C $root add -- 'site/index.html'
    $registryPath = Join-Path $root 'browser-sources.json'
    $baselinePath = Join-Path $root 'perf-baseline.json'
    $registry = [ordered]@{
        roots = @([ordered]@{ path = 'site' })
        excludeSuffixes = @('.test.js')
        pages = @([ordered]@{ path = 'site/index.html' })
    }
    [IO.File]::WriteAllText($registryPath, (ConvertTo-Json -InputObject $registry -Depth 8))
    $result = Invoke-Gate -Script 'framework/tools/Measure-PagePerformance.ps1' -Arguments @(
        '-Root', $root, '-RegistryPath', $registryPath, '-BaselinePath', $baselinePath,
        '-Update', '-Quiet')
    Assert-Equal -Expected 0 -Actual $result.Code -Because $result.Output
    return @{ Root = $root; Registry = $registryPath; Baseline = $baselinePath }
}

# --- REGION: New-LintScopeFixture
function New-LintScopeFixture {
    <#
    .SYNOPSIS
        Create an isolated Git tree whose lint findings and source set are known.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Creates only disposable source, tool copies, and a Git index below TestDrive.')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $root = Join-Path $TestDrive ('lint-' + [Guid]::NewGuid().ToString('n'))
    foreach ($directory in @('framework/tools', 'src', 'src-other', 'ignored', 'notes', 'empty')) {
        $null = New-Item -ItemType Directory -Path (Join-Path $root $directory) -Force
    }
    $tool = Join-Path $root 'framework/tools/Invoke-Lint.ps1'
    [IO.File]::Copy((Join-Path $script:RepoRoot 'framework/tools/Invoke-Lint.ps1'), $tool)
    [IO.File]::Copy((Join-Path $script:RepoRoot 'framework/tools/Gate.Scope.psm1'), (Join-Path $root 'framework/tools/Gate.Scope.psm1'))
    [IO.File]::WriteAllText((Join-Path $root 'PSScriptAnalyzerSettings.psd1'),
        "@{ IncludeRules = @('PSAvoidUsingWriteHost') }", [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText((Join-Path $root '.gitignore'),
        "ignored/`nframework/tools/`nPSScriptAnalyzerSettings.psd1`n", [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText((Join-Path $root 'src/tracked.ps1'), "Write-Output 'fixture'", [Text.UTF8Encoding]::new($false))
    foreach ($relative in @('src/new.ps1', 'src-other/neighbor.ps1', 'ignored/hidden.ps1')) {
        [IO.File]::WriteAllText((Join-Path $root $relative), "Write-Host 'fixture'", [Text.UTF8Encoding]::new($false))
    }
    [IO.File]::WriteAllText((Join-Path $root 'notes/readme.md'), '# Fixture notes', [Text.UTF8Encoding]::new($false))
    & git -C $root init --quiet
    Assert-Equal 0 $LASTEXITCODE 'the disposable lint Git tree could not be initialized'
    & git -C $root add -- 'src/tracked.ps1'
    Assert-Equal 0 $LASTEXITCODE 'the disposable tracked lint file could not be indexed'
    return @{ Root = $root; Tool = $tool }
}

# --- REGION: Invoke-FixtureLint
function Invoke-FixtureLint {
    <#
    .SYNOPSIS
        Run the copied real lint wrapper against only its disposable repository.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][hashtable]$Fixture, [AllowEmptyString()][string]$Scope)

    $arguments = @('-NoProfile', '-File', $Fixture.Tool)
    if ($PSBoundParameters.ContainsKey('Scope')) { $arguments += @('-Path', $Scope) }
    $output = & $script:PowerShell @arguments 2>&1 | Out-String
    return @{ Code = $LASTEXITCODE; Output = $output }
}
}

Describe 'one registry names every browser source' {

    It 'lists roots that all exist' {
        $findings = @()
        foreach ($root in $script:Registry.roots) {
            $path = Join-Path $script:RepoRoot ([string]$root.path)
            if (-not (Test-Path -LiteralPath $path -PathType Container)) {
                $findings += "$($root.path): the registry names a directory that is not in the tree"
            }
        }
        Assert-NoFinding $findings 'the registry describes a tree that no longer exists'
    }

    It 'accounts for every shipped browser asset in the tree' {
        # See https://yuruna.link/42e220c4-0014
        $known = @()
        foreach ($root in $script:Registry.roots) { $known += ([string]$root.path) -replace '\\', '/' }

        Push-Location $script:RepoRoot
        try { $tracked = @(& git ls-files --cached --others --exclude-standard) } finally { Pop-Location }
        Assert-True ($tracked.Count -gt 100) `
            'git listed almost nothing, so this gate is measuring the wrong tree'

        $findings = @()
        foreach ($relative in $tracked) {
            if ($relative -notmatch '\.(js|css)$') { continue }
            $skip = $false
            foreach ($suffix in @($script:Registry.excludeSuffixes)) {
                if ($relative.EndsWith([string]$suffix)) { $skip = $true; break }
            }
            if ($skip) { continue }
            $covered = $false
            foreach ($root in $known) { if ($relative.StartsWith("$root/")) { $covered = $true; break } }
            if (-not $covered) { $findings += "$relative is shipped to a browser and no registry root covers it" }
        }
        Assert-NoFinding $findings 'a browser source is outside every gate that reads the registry'
    }

    It 'claims every file that produces CSS a browser will apply' {
        # Same shape as the asset check above, and the same reason. Dropping a
        # producer from the registry does not fail the gates that read it --
        # they simply check one file fewer and report success over the gap. So
        # the tree is asked instead: anything that consumes a custom property
        # is a producer, and must be declared.
        #
        # Test files carry var(--) as fixture text, and nothing under framework/tools/ is
        # served to a browser. Neither ships to one.
        $declared = @($script:Registry.cssProducers | ForEach-Object { [string]$_.path })
        Assert-True ($declared.Count -ge 10) 'the registry declares too few CSS producers to describe the surface'

        Push-Location $script:RepoRoot
        try { $tracked = @(& git ls-files --cached --others --exclude-standard) } finally { Pop-Location }

        $findings = @()
        foreach ($relative in $tracked) {
            if ($relative -notmatch '\.(css|html|go|ps1|psm1|js)$') { continue }
            if ($relative -like 'dev-only/*' -or $relative -like 'framework/tools/*') { continue }
            if ($relative -match '(_test\.go|\.Tests\.ps1|\.test\.js)$') { continue }
            $full = Join-Path $script:RepoRoot $relative
            if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
            $text = [IO.File]::ReadAllText($full)
            # See https://yuruna.link/42e220c4-0014
            $carriesStyle = ($relative -match '\.css$') -or
                (($text -match '(?i)<style[\s>]') -and ($text -match '(?i)</style\s*>'))
            if (-not $carriesStyle -and $text.IndexOf('var(--') -lt 0) { continue }
            if ($declared -notcontains $relative) {
                $why = if ($text.IndexOf('var(--') -ge 0) { 'uses a custom property' } else { 'carries a stylesheet' }
                $findings += "$relative $why and is not a declared CSS producer"
            }
        }
        Assert-NoFinding $findings 'a file the floor has to render is outside the browser-source registry'
    }

    It 'recognizes Go script bodies without joining unrelated HTML literals' {
        $assembler = 'text = strings.Replace(text, "<script>", "<script>\n"+bundle, 1); marker := `<script src="/assets/common.js"></script>`'
        Assert-Equal 0 @(Get-InlineScriptBody -Source $assembler -GoSource).Count 'a variable assembler was mistaken for an authored script body'
        $inline = 'const page = "<script>" + "window.answer = 42;" + "</script>"'
        $found = @(Get-InlineScriptBody -Source $inline -GoSource)
        Assert-Equal 1 $found.Count 'adjacent authored script literals escaped registration'
        Assert-True ($found[0].Contains('window.answer = 42;')) 'the actual browser body was not retained'
        Assert-Equal 1 @(Get-InlineScriptBody -Source 'const page = `<script>var raw = true;</script>`' -GoSource).Count 'raw Go HTML escaped registration'
    }

    It 'claims every file that carries browser code inside something else' {
        # A page whose script lives in a Go string literal or an HTML block is
        # shipped JavaScript that a sweep for *.js never sees. Left undeclared
        # it reports a clean floor by not being looked at, which is the same
        # answer a genuinely clean file gives.
        $declared = @($script:Registry.inlineScriptProducers | ForEach-Object { [string]$_.path })

        Push-Location $script:RepoRoot
        try { $tracked = @(& git ls-files --cached --others --exclude-standard) } finally { Pop-Location }

        $findings = @()
        foreach ($relative in $tracked) {
            if ($relative -notmatch '\.(html|go|ps1|psm1)$') { continue }
            if ($relative -like 'dev-only/*' -or $relative -like 'framework/tools/*') { continue }
            if ($relative -match '(_test\.go|\.Tests\.ps1)$') { continue }
            $full = Join-Path $script:RepoRoot $relative
            if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
            $text = [IO.File]::ReadAllText($full)
            # A block naming a src is a reference to a file already checked.
            $blocks = @(Get-InlineScriptBody -Source $text -GoSource:($relative.EndsWith('.go')))
            if ($blocks.Count -eq 0) { continue }
            if ($declared -notcontains $relative) {
                $findings += "$relative carries an inline script and is not a declared producer"
            }
        }
        Assert-NoFinding $findings 'shipped browser code sits outside the floor check'
    }

    It 'claims every directory that holds a shipped page' {
        # Same shape as the other two coverage rules. A service UI missing from
        # the page-root list is never rendered for contrast, focus order or
        # reflow, and the accessibility gate reports a clean run over it --
        # which is the output an accessible UI also produces.
        $declared = @($script:Registry.pageRoots | ForEach-Object { ([string]$_.path) -replace '\\', '/' })
        Assert-True ($declared.Count -ge 3) 'the registry declares too few page roots to describe the surface'

        Push-Location $script:RepoRoot
        try { $tracked = @(& git ls-files --cached --others --exclude-standard) } finally { Pop-Location }

        $findings = @()
        foreach ($relative in $tracked) {
            if ($relative -notmatch '\.html$') { continue }
            if ($relative -like 'dev-only/*' -or $relative -like 'docs/*') { continue }
            $dir = ($relative -replace '/[^/]+$', '')
            $covered = $false
            foreach ($root in $declared) {
                if ($dir -eq $root -or $dir.StartsWith("$root/")) { $covered = $true; break }
            }
            if (-not $covered) { $findings += "$relative is a shipped page and no page root covers it" }
        }
        Assert-NoFinding $findings 'a page sits outside the accessibility sweep'
    }

    It 'claims every whole page a host writes into a guest' {
        # The reverse-discovery rules above all select by extension -- .html,
        # .go, .ps1, .css. A provisioning seed is none of those, so a page
        # written by one is invisible to every sweep in this file unless its
        # producer is named here. A page nothing sweeps is a page whose charset
        # and lang nothing checks, and it is served at the one moment a reader
        # is already looking at a failure.
        $declared = @($script:Registry.provisionedPageProducers |
            ForEach-Object { ([string]$_.path) -replace '\\', '/' })
        Assert-True ($declared.Count -ge 1) 'the registry names no provisioned page producer'

        Push-Location $script:RepoRoot
        try { $tracked = @(& git ls-files --cached --others --exclude-standard) } finally { Pop-Location }

        $findings = @()
        foreach ($relative in $tracked) {
            # Everything the rules above do not already claim by extension. A
            # hand-written list of provisioning extensions would only find the
            # kind of file someone already thought of, which is the failure this
            # rule exists to catch -- a page can just as easily be written by a
            # shell script or a YAML template.
            if ($relative -match '\.(html|go|ps1|psm1|js|css|json|md)$') { continue }
            if ($relative -like 'dev-only/*' -or $relative -like 'docs/*') { continue }
            # The recorded reference captures are frozen copies of what the
            # registered producers already emit, and nothing serves them. An
            # entry here would put a page in the registry that no host writes
            # anywhere, which is the same false claim from the other side.
            if ($relative -like 'framework/localization/fixtures/reference/*') { continue }
            $full = Join-Path $script:RepoRoot $relative
            if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
            # FileInfo rather than Get-Item: PowerShell treats a dot-prefixed
            # name as hidden on Unix, and Get-Item without -Force reports the
            # repository's own .gitattributes as missing.
            if ([IO.FileInfo]::new($full).Length -gt 2MB) { continue }
            $text = [IO.File]::ReadAllText($full)
            # A whole document, not a fragment someone mentioned: the opening
            # tag is what makes a browser parse the bytes as a page.
            if ($text -notmatch '(?i)<html\b') { continue }
            if ($declared -notcontains $relative) {
                $findings += "$relative writes a whole HTML document and no producer entry claims it"
            }
        }
        Assert-NoFinding $findings 'a provisioned page escapes the browser registry'
    }

    It 'materializes each provisioned page with a valid document shape' {
        # The registry entry alone proves nothing: the gate has to be able to
        # get the bytes back out of the seed and see a real document in them.
        $exported = Join-Path $TestDrive 'provisioned-pages'
        $run = & pwsh -NoProfile -File (Join-Path $script:RepoRoot 'framework/tools/Export-GeneratedPage.ps1') `
            -OutputDirectory $exported -Quiet 2>&1 | Out-String
        Assert-Equal -Expected 0 -Actual $LASTEXITCODE -Because $run
        $findings = @()
        foreach ($producer in $script:Registry.provisionedPageProducers) {
            $seedPath = Join-Path $script:RepoRoot ([string]$producer.path)
            if (-not (Test-Path -LiteralPath $seedPath -PathType Leaf)) {
                $findings += "$($producer.path): the registry names a producer that is not in the tree"
                continue
            }
            $seed = [IO.File]::ReadAllText($seedPath)
            if (-not $seed.Contains([string]$producer.marker)) {
                $findings += "$($producer.path): the marker '$($producer.marker)' names nothing in the seed"
                continue
            }
            $page = Join-Path $exported ([string]$producer.page)
            if (-not (Test-Path -LiteralPath $page -PathType Leaf)) {
                $findings += "$($producer.page): the exporter wrote no page for this producer"
                continue
            }
            $html = [IO.File]::ReadAllText($page)
            foreach ($required in @('<!doctype html>', '<html lang="', '<meta charset="utf-8">', '<title\b[^>]*>', '<h1\b[^>]*>')) {
                if (($required -like '*\b*' -and $html -notmatch $required) -or ($required -notlike '*\b*' -and -not $html.Contains($required))) {
                    $findings += "$($producer.page): the emitted document has no '$required'"
                }
            }
            # And that it is THIS seed's document. Checking only for a valid
            # shape would accept an exporter that had stopped reading the seed
            # and started writing a page of its own.
            $seedText = ($seed -replace "`r`n", "`n")
            $sample = @([regex]::Matches($html, '(?s)<(?:h1|title)\b[^>]*>(.*?)</(?:h1|title)>') |
                ForEach-Object { [Net.WebUtility]::HtmlDecode(($_.Groups[1].Value -replace '<[^>]+>', '')).Trim() } | Where-Object { $_ })
            if ($sample.Count -eq 0) {
                $findings += "$($producer.page): the emitted document carries no heading to trace to its seed"
            }
            foreach ($phrase in $sample) {
                if (-not $seedText.Contains($phrase)) {
                    $findings += "$($producer.page): '$phrase' is not in $($producer.path), so the page is not this seed's"
                }
            }
        }
        Assert-NoFinding $findings 'a provisioned page is registered but not a valid document'
    }

    It 'names pages that exist and load something' {
        $findings = @()
        foreach ($page in $script:Registry.pages) {
            $path = Join-Path $script:RepoRoot ([string]$page.path)
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
                $findings += "$($page.path): the registry names a page that is not in the tree"
                continue
            }
            $html = [IO.File]::ReadAllText($path)
            if ($html -notmatch '<script') { $findings += "$($page.path): loads no script, so it measures nothing" }
        }
        Assert-NoFinding $findings 'the page list does not describe the shipped pages'
    }

    It 'gives every tracked page exactly one performance disposition' {
        Push-Location $script:RepoRoot
        try { $tracked = @(& git ls-files --cached --others --exclude-standard -- '*.html') } finally { Pop-Location }
        $tracked = @($tracked | Where-Object {
                $_ -notlike 'dev-only/*' -and $_ -notlike 'docs/*'
            } | Sort-Object -Unique)
        $registered = @($script:Registry.pages | ForEach-Object { [string]$_.path })
        $findings = @()
        foreach ($page in $tracked) {
            $count = @($registered | Where-Object { $_ -ceq $page }).Count
            if ($count -ne 1) { $findings += "$page has $count performance dispositions, expected one" }
        }
        foreach ($page in $registered) {
            if ($tracked -notcontains $page) { $findings += "$page has a disposition but is not a tracked page" }
        }
        Assert-Equal -Expected 16 -Actual $tracked.Count `
            'the current shipped HTML census changed; classify the new surface deliberately'
        Assert-NoFinding $findings 'the performance manifest can become incomplete without failing'
    }
}

Describe 'a gate that cannot run is not reported as passing' {

    It 'names every tool a gate depends on, and what goes unchecked without it' {
        $result = Invoke-Gate -Script 'framework/tools/Invoke-Preflight.ps1'
        Assert-Equal -Expected 0 -Actual $result.Code `
            "a tool this project cannot be checked without is missing:`n$($result.Output)"
        # Each row has to say which gate needs it. A preflight that only
        # answered present/absent would tell an operator nothing about what a
        # missing tool costs them.
        foreach ($tool in @('pwsh', 'git', 'Pester', 'PSScriptAnalyzer', 'powershell-yaml',
                'go', 'node', 'shellcheck', 'chrome')) {
            Assert-True ($result.Output -match [regex]::Escape($tool)) "the preflight does not report on $tool"
        }
    }

    It 'refuses in release mode what it merely notes on a workstation' {
        # The distinction that matters. A missing browser on a laptop is an
        # inconvenience; in a run that speaks for the project it means a gate
        # was skipped, and a skipped gate reported green is a claim nobody
        # checked. This asserts the two modes actually differ -- if every tool
        # is present the run is green either way, which is also correct.
        $dev = Invoke-Gate -Script 'framework/tools/Invoke-Preflight.ps1' -Arguments @('-Quiet')
        $release = Invoke-Gate -Script 'framework/tools/Invoke-Preflight.ps1' -Arguments @('-Release', '-Quiet')

        Assert-Equal -Expected 0 -Actual $dev.Code 'the developer preflight should pass on a machine that can build'
        # Case-SENSITIVE, and anchored to a row. The summary line always ends
        # '<n> degraded.', and PowerShell's -match ignores case, so a plain match
        # takes the degraded branch on every host -- including a fully
        # provisioned one, where it then asserts that a green release run failed.
        if ($dev.Output -cmatch '(?m)^DEGRADED\s') {
            Assert-Equal -Expected 1 -Actual $release.Code `
                'a degraded row must block a release run, or "skipped" is being counted as green'
            Assert-True ($release.Output -match 'MISSING') 'the release run does not name the row it blocked on'
        } else {
            Assert-Equal -Expected 0 -Actual $release.Code `
                'nothing is degraded, so the release run should pass too'
        }
    }

    It 'fails release mode when a required prerequisite is taken away' {
        # The test above only compares the two modes as this host happens to be
        # provisioned; on a complete machine it takes the green branch and the
        # blocking behavior is never exercised at all. This removes a
        # prerequisite deliberately, which is the only way to show that a
        # missing tool blocks a release rather than being noted and passed over.
        #
        # PATH is narrowed rather than a tool deleted: the run must find pwsh
        # itself, and nothing outside this child process is disturbed.
        $pwshDirectory = Split-Path -Parent (Get-Process -ID $PID).Path
        $narrowed = if ($IsWindows) {
            @($pwshDirectory, "$env:SystemRoot\System32") -join ';'
        } else {
            @($pwshDirectory, '/usr/bin', '/bin') -join ':'
        }
        $preflight = Join-Path $script:RepoRoot 'framework/tools/Invoke-Preflight.ps1'

        $prior = Save-YurunaTestEnvironment -Name 'PATH'
        try {
            $env:PATH = $narrowed
            $output = & (Get-Process -ID $PID).Path -NoProfile -File $preflight -Release 2>&1 | Out-String
            $code = $LASTEXITCODE
        } finally {
            Restore-YurunaTestEnvironment -Saved $prior
        }

        # If the narrowed PATH still reaches every tool -- a host that installs
        # them all under /usr/bin -- there is nothing to have blocked on, and
        # asserting a failure would be asserting the shape of this machine.
        if ($output -cmatch '(?m)^MISSING\s') {
            Assert-Equal -Expected 1 -Actual $code `
                'a prerequisite the release cannot reach must block the run, not be noted and passed over'
            Assert-Match 'blocking' $output `
                'the run must say how many rows blocked it, not only that something was missing'
        } else {
            Set-ItResult -Skipped -Because 'every required tool is reachable even from a narrowed PATH here'
        }
    }
}

Describe 'the shipped surface stays inside its budget' {

    It 'has a recorded baseline' {
        $path = Join-Path $script:RepoRoot 'framework/localization/perf-baseline.json'
        Assert-True (Test-Path -LiteralPath $path -PathType Leaf) `
            'there is no checked performance baseline, so no byte or request growth can be noticed'
        $baseline = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($path))
        Assert-True ($baseline.assets.PSObject.Properties.Name.Count -ge 10) `
            'the baseline records too few assets to describe the shipped surface'
        Assert-Equal -Expected 16 -Actual $baseline.pages.PSObject.Properties.Name.Count `
            'each tracked page needs a budget row or an explicit exclusion'
        foreach ($asset in $baseline.assets.PSObject.Properties) {
            Assert-StringEqual -Expected 'deterministic-gzip-estimate' `
                -Actual $asset.Value.transferDisposition `
                "$($asset.Name) silently treats estimated gzip bytes as observed transport"
        }
        foreach ($page in $baseline.pages.PSObject.Properties) {
            Assert-StringEqual -Expected 'budgeted' -Actual $page.Value.disposition `
                "$($page.Name) has no explicit performance disposition"
        }
        Assert-StringEqual -Expected 'yuruna.perf-baseline/v2' -Actual $baseline.schema `
            'the baseline does not carry executable scenario budgets'
        foreach ($scenario in @('browserFloorColdFirstUsable', 'browserCapabilityOffFirstUsable',
                'browserSteadyRender', 'powershellCli', 'transcriptThroughput', 'goService', 'httpLatency')) {
            Assert-True ($baseline.executableBudgets.PSObject.Properties.Name -contains $scenario) `
                "the provisional executable budget '$scenario' is absent"
            $budget = $baseline.executableBudgets.$scenario
            Assert-True ([int]$budget.samples -ge $(if ($scenario -eq 'browserFloorColdFirstUsable') { 30 } else { 100 })) `
                "$scenario has too few samples for its declared statistic"
            Assert-True ([double]$budget.relativePercent -gt 0) "$scenario has no relative ceiling"
            Assert-True (@($budget.PSObject.Properties.Name | Where-Object {
                        $_ -like 'absoluteTolerance*'
                    }).Count -gt 0) "$scenario has no absolute-noise disposition"
        }
    }

    It 'measures within the declared tolerances' {
        $result = Invoke-Gate -Script 'framework/tools/Measure-PagePerformance.ps1' -Arguments @('-Quiet')
        Assert-Equal -Expected 0 -Actual $result.Code `
            "the shipped surface is outside its recorded budget:`n$($result.Output)"
    }

    It 'keeps the default path free of an extra request for its language' {
        # The reason the kernel and the default locale are compiled into the
        # runtime rather than fetched: a label that arrives after the paint it
        # belonged to is a flash of nothing.
        $baseline = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText(
                (Join-Path $script:RepoRoot 'framework/localization/perf-baseline.json')))
        $findings = @()
        foreach ($p in $baseline.pages.PSObject.Properties) {
            $html = [IO.File]::ReadAllText((Join-Path $script:RepoRoot $p.Name))
            foreach ($m in [regex]::Matches($html, '<script\b[^>]*\bsrc\s*=\s*["'']([^"'']+)["'']', 'IgnoreCase')) {
                if ($m.Groups[1].Value -match 'en-US\.|locale|catalog') {
                    $findings += "$($p.Name) fetches $($m.Groups[1].Value) for its default language"
                }
            }
        }
        Assert-NoFinding $findings 'a page spends a request on the language it already carries'
    }

    It 'fails when a tracked page loses its disposition' {
        $copy = Join-Path $TestDrive 'browser-sources-with-gap.json'
        $registry = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($script:RegistryPath))
        $registry.pages = @($registry.pages | Select-Object -Skip 1)
        [IO.File]::WriteAllText($copy, (ConvertTo-Json -InputObject $registry -Depth 12))
        $result = Invoke-Gate -Script 'framework/tools/Measure-PagePerformance.ps1' `
            -Arguments @('-Quiet', '-RegistryPath', $copy)
        Assert-Equal -Expected 1 -Actual $result.Code `
            'removing a page row made the measured surface smaller and still passed'
        Assert-True ($result.Output -match 'unregistered|incomplete') `
            "the failure does not name the manifest gap:`n$($result.Output)"
    }

    It 'fails when a shipped asset has no budget' {
        $copy = Join-Path $TestDrive 'perf-with-gap.json'
        $baseline = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText(
                (Join-Path $script:RepoRoot 'framework/localization/perf-baseline.json')))
        $first = $baseline.assets.PSObject.Properties.Name | Select-Object -First 1
        $baseline.assets.PSObject.Properties.Remove($first)
        [IO.File]::WriteAllText($copy, (ConvertTo-Json -InputObject $baseline -Depth 12))
        $result = Invoke-Gate -Script 'framework/tools/Measure-PagePerformance.ps1' `
            -Arguments @('-Quiet', '-BaselinePath', $copy)
        Assert-Equal -Expected 1 -Actual $result.Code 'an unbudgeted asset must fail, not print NEW and pass'
        Assert-True ($result.Output -match 'unbudgeted') `
            "the failure does not identify the missing budget:`n$($result.Output)"
    }

    It 'fails when a recorded size or page disposition is erased' {
        $copy = Join-Path $TestDrive 'perf-without-dispositions.json'
        $baseline = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText(
                (Join-Path $script:RepoRoot 'framework/localization/perf-baseline.json')))
        $asset = $baseline.assets.PSObject.Properties | Select-Object -First 1
        $page = $baseline.pages.PSObject.Properties | Select-Object -First 1
        $asset.Value.PSObject.Properties.Remove('transferDisposition')
        $page.Value.PSObject.Properties.Remove('disposition')
        [IO.File]::WriteAllText($copy, (ConvertTo-Json -InputObject $baseline -Depth 12))
        $result = Invoke-Gate -Script 'framework/tools/Measure-PagePerformance.ps1' `
            -Arguments @('-Quiet', '-BaselinePath', $copy)
        Assert-Equal -Expected 1 -Actual $result.Code `
            'an unclassified page or transfer estimate must not remain release-authoritative'
        Assert-True ($result.Output -match 'transfer-size disposition') `
            "the missing transfer-size classification is not named:`n$($result.Output)"
        Assert-True ($result.Output -match 'page performance disposition') `
            "the missing page classification is not named:`n$($result.Output)"
    }

    It 'fails highly compressible inline page growth on raw bytes' {
        $fixture = New-PerfFixture
        $page = Join-Path $fixture.Root 'site/index.html'
        [IO.File]::AppendAllText($page, '<script>/*' + ('a' * 4096) + '*/</script>')
        $result = Invoke-Gate -Script 'framework/tools/Measure-PagePerformance.ps1' -Arguments @(
            '-Root', $fixture.Root, '-RegistryPath', $fixture.Registry,
            '-BaselinePath', $fixture.Baseline, '-Quiet')
        Assert-Equal -Expected 1 -Actual $result.Code `
            'large raw inline growth compressed away and escaped the page budget'
        Assert-Match -Pattern 'site/index\.html raw' -Actual $result.Output
        Assert-False ($result.Output -match 'site/index\.html gzip') `
            'the fixture no longer isolates the raw-byte ceiling from gzip growth'
    }

    It 'discovers an untracked candidate page before commit' {
        $fixture = New-PerfFixture
        [IO.File]::WriteAllText((Join-Path $fixture.Root 'site/new.html'),
            '<!doctype html><script>var candidate = true;</script>')
        $result = Invoke-Gate -Script 'framework/tools/Measure-PagePerformance.ps1' -Arguments @(
            '-Root', $fixture.Root, '-RegistryPath', $fixture.Registry,
            '-BaselinePath', $fixture.Baseline, '-Quiet')
        Assert-Equal -Expected 1 -Actual $result.Code `
            'an untracked candidate page was invisible until commit'
        Assert-Match -Pattern 'unregistered: site/new\.html' -Actual $result.Output
    }
}

Describe 'generated pages substitute only the request seam' {

    It 'does not install a positive fetch global' {
        $exporter = [IO.File]::ReadAllText((Join-Path $script:RepoRoot 'framework/tools/Export-GeneratedPage.ps1'))
        Assert-False ($exporter -match 'window\.fetch\s*=\s*function') `
            'the fixture supplies its own transport, so the export measures the stand-in and not the page'
        Assert-True ($exporter -match 'window\.yurunaRequest\s*=\s*function') `
            'the fixture no longer injects data behind the canonical request seam'
    }

    It 'keeps the production adapter visible in every exported Go page' {
        $output = Join-Path $TestDrive 'generated-pages'
        $result = & pwsh -NoProfile -File (Join-Path $script:RepoRoot 'framework/tools/Export-GeneratedPage.ps1') `
            -OutputDirectory $output -Quiet 2>&1 | Out-String
        Assert-Equal -Expected 0 -Actual $LASTEXITCODE -Because $result
        foreach ($name in @('caching-proxy-ui.html', 'caching-proxy-parser-ui.html',
                'caching-proxy-ui-failed.html', 'caching-proxy-parser-ui-failed.html')) {
            $html = [IO.File]::ReadAllText((Join-Path $output $name))
            Assert-Equal -Expected 0 -Actual ([regex]::Matches($html,
                    'window\.fetch\s*=\s*function').Count) `
                "$name installs a fetch global instead of substituting the adapter's request seam"
            Assert-Equal -Expected 2 -Actual ([regex]::Matches($html,
                    'window\.yurunaRequest\s*=\s*function').Count) `
                "$name needs the real adapter followed by one fixture transport"
        }
    }
}

Describe 'the publisher validates the artifacts it is about to publish' {

    It 'exposes changed-domain, full, and release orchestration modes' {
        $gate = [IO.File]::ReadAllText((Join-Path $script:RepoRoot 'framework/tools/Invoke-CrossRepositoryGate.ps1'))
        foreach ($mode in @('changed-domain', 'full', 'release')) {
            Assert-True ($gate.IndexOf("'$mode'", [StringComparison]::Ordinal) -ge 0) `
                "the orchestrator has no $mode mode"
        }
        foreach ($required in @("Name = 'preflight'", "Name = 'js-test'", "Name = 'go-build'",
                "Name = 'globalization-authority'", "Name = 'framework-lint'",
                "Name = 'framework-shellcheck'", "Name = 'ascii-no-bom'",
                "Name = 'accessibility'", "Name = 'terminology'",
                "Name = 'suite-baseline'", "Name = 'config-locale-seed'",
                'Invoke-AffectedSliceMap.ps1',
                'Test.DocReachability.Tests.ps1', 'Test.HostServiceLocale.Tests.ps1',
                'Test.StatusPauseSlice.Tests.ps1', 'Test.PoolGlobalizationSlice.Tests.ps1',
                'Test.ReferenceSliceMatrix.Tests.ps1', 'Test.CodeRegistry.Tests.ps1',
                'Get-EngineeringOpenRow')) {
            Assert-True ($gate.IndexOf($required, [StringComparison]::Ordinal) -ge 0) `
                "full/release mode omits $required"
        }
        # The repair line for the suite-baseline row names the runner, because a
        # repair line that cannot name its command is not a repair. What must
        # not happen is this orchestrator RUNNING the suite: one full run would
        # become several, and a gate meant to answer in seconds would take
        # minutes. So the guard covers everything the file executes and skips
        # the text it only prints.
        $remediation = Get-CrossRepoFunction -Name 'Get-GateRemediation'
        $getSeedRemediation = [scriptblock]::Create($remediation + "`nGet-GateRemediation -Gate 'config-locale-seed' -State 'fail'")
        Assert-Match 'config/template/test\.config\.yml\.template' (& $getSeedRemediation).Action `
            'the locale seed failure identifies the bundled template'
        $executable = $gate.Replace($remediation, '')
        Assert-True ($executable.Length -lt $gate.Length) `
            'the remediation table was not found, so this guard is checking nothing'
        Assert-False ($executable -match 'Invoke-TestSuite') `
            'the cross-repository gate recursively launches the full suite instead of named leaf checks'
        Assert-True ($gate.IndexOf('Invoke-ProjectLocaleMap.ps1', [StringComparison]::Ordinal) -ge 0) `
            'the cross-repository path does not use the authoritative parsed project-map contract'
        Assert-False ($gate -match 'Localized:\\s\*\\n') `
            'a source regex is still competing with the parsed project-map contract'
        Assert-Equal -Expected 1 -Actual ([regex]::Matches($gate,
                'elseif \(-not \(Get-Module -ListAvailable PSScriptAnalyzer\)\)').Count) `
            'duplicate analyzer-unavailable branches can suppress the required cannot-run row'
    }

    It 'selects untracked project scripts but not ignored output before commit' {
        $function = Get-CrossRepoFunction -Name 'Get-GitCandidatePath'
        Assert-True ([bool]$function) 'the orchestrator has no shared candidate-file selector'
        $select = [scriptblock]::Create($function +
            "`nGet-GitCandidatePath -Root `$args[0] -Include `$args[1]")
        $root = Join-Path $TestDrive 'project-script-candidate'
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        & git -C $root init --quiet
        [IO.File]::WriteAllText((Join-Path $root '.gitignore'), "ignored.ps1`n")
        [IO.File]::WriteAllText((Join-Path $root 'candidate.ps1'), "Write-Output 'candidate'`n")
        [IO.File]::WriteAllText((Join-Path $root 'candidate.sh'), "#!/bin/sh`nexit 0`n")
        [IO.File]::WriteAllText((Join-Path $root 'ignored.ps1'), "Write-Output 'generated'`n")
        $powershell = @(& $select $root @('*.ps1', '*.psm1'))
        $shell = @(& $select $root @('*.sh'))
        Assert-Equal -Expected 1 -Actual $powershell.Count `
            'the project lint selector omitted an untracked candidate or included ignored output'
        Assert-StringEqual -Expected 'candidate.ps1' -Actual $powershell[0]
        Assert-Equal -Expected 1 -Actual $shell.Count `
            'the shellcheck selector omitted an untracked candidate'
        Assert-StringEqual -Expected 'candidate.sh' -Actual $shell[0]
    }

    It 'derives seed and W2 readiness only from checked rows and affected-slice evidence' {
        $function = Get-CrossRepoFunction -Name 'Get-EngineeringOpenRow'
        Assert-True ([bool]$function) 'the orchestrator has no mechanical engineering-open aggregate'
        $derive = [scriptblock]::Create($function +
            "`nGet-EngineeringOpenRow -GateRows `$args[0] -SliceEvidence `$args[1]")
        $common = @(
            'doc-translation', 'region-anchors', 'project-lint', 'project-shellcheck',
            'project-locale-map', 'project-utf8', 'affected-slice-map', 'preflight',
            'framework-lint', 'framework-shellcheck', 'ascii-no-bom',
            'suite-baseline', 'config-locale-seed',
            'domain-inventory', 'catalog-compile', 'catalog-embed', 'utf8-catalog',
            'globalization-authority', 'locale-support', 'terminology',
            'perf-baseline', 'js-test', 'go-build', 'accessibility',
            'doc-reachability', 'code-registry-contract', 'reference-slice-matrix',
            'status-slice-matrix', 'pool-slice-matrix'
        )
        $rows = @($common | ForEach-Object {
                [pscustomobject]@{ Gate = $_; State = 'pass'; Detail = '' }
            })
        $evidence = [pscustomobject]@{
            slices = @(
                [pscustomobject]@{ id = 'status-pause-generated'; seedOpen = $true; openBlockers = @() }
                [pscustomobject]@{ id = 'pool-repository-project'; seedOpen = $true; openBlockers = @() }
            )
            summary = [pscustomobject]@{ openBlockerCount = 0 }
        }

        $green = @(& $derive $rows $evidence)
        Assert-Equal -Expected 3 -Actual $green.Count 'the aggregate does not emit both seeds and W2-OPEN'
        Assert-True (@($green | Where-Object State -NE 'pass').Count -eq 0) `
            'fully green checked evidence did not open both continuations'

        $withoutLint = @($rows | Where-Object Gate -NE 'framework-lint')
        $missing = @(& $derive $withoutLint $evidence)
        Assert-True (@($missing | Where-Object State -NE 'cannot-run').Count -eq 0) `
            'deleting a required common leaf did not close both seeds and W2-OPEN'

        $registryFailed = @($rows | ForEach-Object {
                [pscustomobject]@{
                    Gate = $_.Gate
                    State = if ($_.Gate -eq 'code-registry-contract') { 'fail' } else { $_.State }
                    Detail = $_.Detail
                }
            })
        $closedByRegistry = @(& $derive $registryFailed $evidence)
        Assert-True (@($closedByRegistry | Where-Object State -NE 'fail').Count -eq 0) `
            'a failing code-registry contract did not close both seeds and W2-OPEN'

        $evidence.slices[0].seedOpen = $false
        $evidence.slices[0].openBlockers = @('P-01')
        $blocked = @(& $derive $rows $evidence)
        Assert-StringEqual -Expected 'fail' -Actual `
            ($blocked | Where-Object Gate -EQ 'SEED-OPEN(status)').State `
            'a reachable status blocker did not close the status seed'
        Assert-StringEqual -Expected 'pass' -Actual `
            ($blocked | Where-Object Gate -EQ 'SEED-OPEN(pool)').State `
            'a status-only blocker incorrectly closed the pool seed'
        Assert-StringEqual -Expected 'fail' -Actual ($blocked | Where-Object Gate -EQ 'W2-OPEN').State `
            'one closed seed did not close W2-OPEN'
    }

    It 'rejects a mismatched pair and records what it actually checked' {
        # Both expected hashes are wrong by construction, so the pair has to
        # be refused whatever the project holds. The project and the link map
        # are written here for that reason: the case is the binding, and it
        # has to be answered the same way in a workspace with no sibling
        # checkout beside it.
        $project = Join-Path $TestDrive 'mismatched-pair-project'
        New-Item -ItemType Directory -Path $project -Force | Out-Null
        $null = & git -C $project init --quiet 2>&1
        Assert-Equal -Expected 0 -Actual $LASTEXITCODE 'could not initialize the project fixture'
        $linkMap = Join-Path $TestDrive 'mismatched-pair-link-map.json'
        [IO.File]::WriteAllText($linkMap, '[["fixture-doc","Fixture","https://example.com/fixture"]]')
        $evidence = Join-Path $TestDrive 'cross-repo-evidence.json'
        $result = Invoke-Gate -Script 'framework/tools/Invoke-CrossRepositoryGate.ps1' -Arguments @(
            '-Release', '-ProjectRoot', $project, '-LinkMap', $linkMap,
            '-FrameworkTreeHash', ('0' * 40), '-ProjectTreeHash', ('0' * 40),
            '-EvidencePath', $evidence, '-Quiet')
        Assert-Equal -Expected 1 -Actual $result.Code 'a release result was not bound to its staged trees'
        Assert-True (Test-Path -LiteralPath $evidence -PathType Leaf) 'the failed pair wrote no evidence'
        $doc = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($evidence))
        Assert-StringEqual -Expected 'yuruna.cross-repo-gate/v1' -Actual $doc.schema 'the evidence schema changed'
        Assert-StringEqual -Expected 'release' -Actual $doc.mode 'the evidence does not name its orchestration mode'
        Assert-True ([bool]$doc.frameworkTree -and [bool]$doc.projectTree) `
            'the evidence does not name both actual staged hashes'
        foreach ($gate in @('staged-framework-hash', 'staged-project-hash')) {
            $row = $doc.rows | Where-Object gate -EQ $gate
            Assert-StringEqual -Expected 'fail' -Actual $row.state "$gate did not reject the mismatch"
        }
        $deferred = $doc.rows | Where-Object gate -EQ 'framework-gate-set'
        Assert-StringEqual -Expected 'not-applicable' -Actual $deferred.state `
            'an invalid tree pair did not stop before expensive framework leaves'
        Assert-False ([bool]($doc.rows | Where-Object gate -EQ 'accessibility')) `
            'the bad-hash mutation launched the browser matrix before rejecting its candidate'
    }
}

Describe 'an explicit lint scope actually selects source' {
    BeforeAll {
        Import-Module (Join-Path $script:RepoRoot 'framework/tools/Gate.Scope.psm1') -Force -Global -DisableNameChecking
    }

    It 'normalizes relative slash styles and dot components without turning file scope into directory scope' {
        foreach ($value in @('src/file.ps1', './src/file.ps1', '.\src\file.ps1', '././src//./file.ps1')) {
            Assert-StringEqual 'src/file.ps1' ([string](ConvertTo-GateScope -Value $value))
        }
        Assert-StringEqual 'src' ([string](ConvertTo-GateScope -Value './src/'))
        Assert-StringEqual '' ([string](ConvertTo-GateScope -Value '.'))
        Assert-StringEqual '' ([string](ConvertTo-GateScope -Value './'))
    }

    It 'the repository-relative normalizer rejects blank, rooted, or parent-traversing input' {
        foreach ($value in @('', ' ', '/src', '\src', 'C:\src', '../src', 'src/../other')) {
            Assert-Throw { ConvertTo-GateScope -Value $value } -Match 'scope' `
                -Because "invalid explicit scope '$value' must not silently become a whole-tree scan"
        }
    }

    It 'matches exact files or directory descendants but not prefix-collision siblings' {
        Assert-True ([bool](Test-GateScopeMatch -RelativePath 'src/file.ps1' -Scope 'src/file.ps1'))
        Assert-True ([bool](Test-GateScopeMatch -RelativePath 'src/nested/file.ps1' -Scope 'src'))
        Assert-True ([bool](Test-GateScopeMatch -RelativePath 'src/file.ps1' -Scope ''))
        Assert-False ([bool](Test-GateScopeMatch -RelativePath 'src-other/file.ps1' -Scope 'src'))
        Assert-False ([bool](Test-GateScopeMatch -RelativePath 'src/file.ps1.extra.ps1' -Scope 'src/file.ps1'))
    }

    It 'resolves an absolute path inside the repository to the same repository-relative scope' {
        $root = Join-Path $TestDrive ('resolve-' + [Guid]::NewGuid().ToString('n'))
        $null = New-Item -ItemType Directory -Path (Join-Path $root 'src') -Force
        $inside = Resolve-GateTarget -Value (Join-Path $root 'src/file.ps1') -RepoRoot $root
        Assert-StringEqual 'Repository' $inside.Kind
        Assert-StringEqual 'src/file.ps1' $inside.Scope
        $whole = Resolve-GateTarget -Value $root -RepoRoot $root
        Assert-StringEqual 'Repository' $whole.Kind
        Assert-StringEqual '' $whole.Scope
    }

    It 'treats an absolute file or directory outside the repository as an external target' {
        $root = Join-Path $TestDrive ('repo-' + [Guid]::NewGuid().ToString('n'))
        $outside = Join-Path $TestDrive ('outside-' + [Guid]::NewGuid().ToString('n'))
        $null = New-Item -ItemType Directory -Path $root, $outside -Force
        $file = Join-Path $outside 'probe.ps1'
        [IO.File]::WriteAllText($file, "Write-Output 'probe'", [Text.UTF8Encoding]::new($false))

        $fileTarget = Resolve-GateTarget -Value $file -RepoRoot $root
        Assert-StringEqual 'External' $fileTarget.Kind
        Assert-StringEqual $file $fileTarget.Path
        Assert-StringEqual $file (@(Get-GateExternalFile -Path $fileTarget.Path) -join '')

        $dirTarget = Resolve-GateTarget -Value $outside -RepoRoot $root
        Assert-StringEqual 'External' $dirTarget.Kind
        Assert-True (@(Get-GateExternalFile -Path $dirTarget.Path) -contains $file) 'the external directory did not list its PowerShell file'
    }

    It 'refuses an absolute scope that names nothing' {
        $root = Join-Path $TestDrive ('missing-' + [Guid]::NewGuid().ToString('n'))
        $null = New-Item -ItemType Directory -Path $root -Force
        $missing = Join-Path $TestDrive 'nowhere/absent.ps1'
        Assert-Throw { Resolve-GateTarget -Value $missing -RepoRoot $root } -Match 'does not exist'
    }

    It 'scans an exact tracked file and reports a real finding in an exact new file' {
        $fixture = New-LintScopeFixture
        $tracked = Invoke-FixtureLint -Fixture $fixture -Scope './src/tracked.ps1'
        Assert-Equal 0 $tracked.Code $tracked.Output
        Assert-Match '0 finding\(s\) across 1 tracked/new' $tracked.Output

        $untracked = Invoke-FixtureLint -Fixture $fixture -Scope '.\src\new.ps1'
        Assert-Equal 1 $untracked.Code 'the exact-file scan silently skipped a real analyzer finding'
        Assert-Match 'PSAvoidUsingWriteHost' $untracked.Output
        Assert-Match '1 finding\(s\) across 1 tracked/new' $untracked.Output
    }

    It 'limits directory scope to descendants without scanning a sibling with the same prefix' {
        $fixture = New-LintScopeFixture
        $result = Invoke-FixtureLint -Fixture $fixture -Scope './src/'

        Assert-Equal 1 $result.Code $result.Output
        Assert-Match '1 finding\(s\) across 2 tracked/new' $result.Output
        Assert-False ($result.Output -match 'neighbor\.ps1') 'the directory scan included a prefix-collision sibling'
    }

    It 'lints an absolute file outside the fixture repository with the fixture rules' {
        $fixture = New-LintScopeFixture
        $outside = Join-Path $TestDrive ('external-' + [Guid]::NewGuid().ToString('n'))
        $null = New-Item -ItemType Directory -Path $outside -Force
        $external = Join-Path $outside 'external.ps1'
        [IO.File]::WriteAllText($external, "Write-Host 'external'", [Text.UTF8Encoding]::new($false))
        $result = Invoke-FixtureLint -Fixture $fixture -Scope $external
        Assert-Equal 1 $result.Code $result.Output
        Assert-Match 'PSAvoidUsingWriteHost' $result.Output
        Assert-Match '1 finding\(s\) across 1 tracked/new' $result.Output
    }

    It 'fails explicit missing, ignored, non-PowerShell, and empty-directory scopes' {
        $fixture = New-LintScopeFixture
        foreach ($scope in @('typo.ps1', 'ignored/hidden.ps1', 'ignored', 'notes/readme.md', 'empty')) {
            $result = Invoke-FixtureLint -Fixture $fixture -Scope $scope
            Assert-Equal 2 $result.Code "scope '$scope' passed without analyzable source: $($result.Output)"
            Assert-Match 'No tracked/new, non-ignored PowerShell source matches explicit scope' $result.Output
        }
    }

    It 'keeps unscoped and explicit repository-root discovery on the same non-ignored source set' {
        $fixture = New-LintScopeFixture
        foreach ($result in @(
                (Invoke-FixtureLint -Fixture $fixture),
                (Invoke-FixtureLint -Fixture $fixture -Scope '.'))) {
            Assert-Equal 1 $result.Code $result.Output
            Assert-Match '2 finding\(s\) across 3 tracked/new' $result.Output
            Assert-False ($result.Output -match 'hidden\.ps1') 'an ignored PowerShell file entered source discovery'
        }
    }
}

Describe 'lint command-binding confirmation' {
    BeforeAll {
        . ([scriptblock]::Create((Get-LintFunction -Name 'Invoke-IsolatedLintAnalysis')))
        . ([scriptblock]::Create((Get-LintFunction -Name 'Confirm-LintCommandBindingFinding')))
        $script:BindingFinding = [pscustomobject]@{ RuleName = 'PSUseCmdletCorrectly'; Message = 'binding'; Line = 1 }
        $script:OtherFinding = [pscustomobject]@{ RuleName = 'PSAvoidUsingWriteHost'; Message = 'style'; Line = 2 }
    }

    It 'does not launch a confirmation for clean scans or unrelated findings' {
        Mock Invoke-IsolatedLintAnalysis { throw 'Unexpected confirmation' }
        @(Confirm-LintCommandBindingFinding -Finding @() -Path 'source.ps1' -ToolPath 'tool.ps1').Count | Should -Be 0
        $result = @(Confirm-LintCommandBindingFinding -Finding @($script:OtherFinding) -Path 'source.ps1' -ToolPath 'tool.ps1')
        $result.Count | Should -Be 1
        $result[0].RuleName | Should -Be 'PSAvoidUsingWriteHost'
        Should -Invoke Invoke-IsolatedLintAnalysis -Times 0 -Exactly
    }

    It 'removes unconfirmed binding findings while retaining unrelated diagnostics' {
        Mock Invoke-IsolatedLintAnalysis { [pscustomobject]@{ success = $true; findings = @() } }
        $result = @(Confirm-LintCommandBindingFinding -Finding @($script:BindingFinding, $script:OtherFinding, $script:BindingFinding) -Path 'source file.ps1' -ToolPath 'tool file.ps1')
        $result.Count | Should -Be 1
        $result[0].Message | Should -Be 'style'
        Should -Invoke Invoke-IsolatedLintAnalysis -Times 1 -Exactly -ParameterFilter {
            $Path -eq 'source file.ps1' -and $ToolPath -eq 'tool file.ps1' -and $CommandBindingOnly
        }
    }

    It 'retains confirmed binding errors and unrelated diagnostics' {
        Mock Invoke-IsolatedLintAnalysis { [pscustomobject]@{ success = $true; findings = @($script:BindingFinding) } }
        $result = @(Confirm-LintCommandBindingFinding -Finding @($script:BindingFinding, $script:OtherFinding) -Path 'source.ps1' -ToolPath 'tool.ps1')
        $result.Count | Should -Be 2
        @($result.RuleName) | Should -Contain 'PSUseCmdletCorrectly'
        @($result.RuleName) | Should -Contain 'PSAvoidUsingWriteHost'
    }

    It 'fails when confirmation cannot produce evidence' {
        Mock Invoke-IsolatedLintAnalysis { throw 'Analyzer unavailable' }
        { Confirm-LintCommandBindingFinding -Finding @($script:BindingFinding) -Path 'source.ps1' -ToolPath 'tool.ps1' } |
            Should -Throw '*Analyzer unavailable*'
    }

    It 'rejects unsuccessful or malformed child results: <Payload>, exit <Code>' -ForEach @(
        @{ Payload = 'not JSON'; Code = 0 }
        @{ Payload = '{"success":false,"findings":[]}'; Code = 0 }
        @{ Payload = '{"success":true,"findings":[]}'; Code = 2 }
        @{ Payload = '{"success":true}'; Code = 0 }
        @{ Payload = '{"success":true,"findings":null}'; Code = 0 }
        @{ Payload = '{"success":true,"findings":"not evidence"}'; Code = 0 }
        @{ Payload = '{"success":"true","findings":[]}'; Code = 0 }
    ) {
        $child = Join-Path $TestDrive 'child analyzer.ps1'
        [IO.File]::WriteAllText($child, "param(`$AnalyzerIsolatePath, [switch]`$AnalyzerCommandBindingOnly)`n'$Payload'`nexit $Code`n")
        { Invoke-IsolatedLintAnalysis -Path 'source file.ps1' -ToolPath $child -CommandBindingOnly } |
            Should -Throw '*Isolated analyzer*'
    }

    It 'accepts an explicitly successful empty child result' {
        $child = Join-Path $TestDrive 'clean analyzer.ps1'
        [IO.File]::WriteAllText($child, "param(`$AnalyzerIsolatePath)`n'{`"success`":true,`"findings`":[]}'`n")
        $result = Invoke-IsolatedLintAnalysis -Path 'source file.ps1' -ToolPath $child
        @($result.findings).Count | Should -Be 0
    }

    It 'checks valid and invalid cmdlets in a fresh process with paths containing spaces' {
        $fixture = New-LintScopeFixture
        $source = Join-Path $fixture.Root 'src/command binding.ps1'
        [IO.File]::WriteAllText($source, "Pop-Location`nWrite-Host 'style'`n")
        $result = Invoke-IsolatedLintAnalysis -Path $source -ToolPath $fixture.Tool -CommandBindingOnly
        @($result.findings).Count | Should -Be 0
        [IO.File]::WriteAllText($source, "ConvertFrom-Json`n")
        $result = Invoke-IsolatedLintAnalysis -Path $source -ToolPath $fixture.Tool -CommandBindingOnly
        @($result.findings).Count | Should -Be 1
        $result.findings[0].RuleName | Should -Be 'PSUseCmdletCorrectly'
    }

    It 'keeps the complete wrapper failing for genuine binding and style errors' {
        $fixture = New-LintScopeFixture
        [IO.File]::WriteAllText((Join-Path $fixture.Root 'PSScriptAnalyzerSettings.psd1'),
            "@{ IncludeRules = @('PSUseCmdletCorrectly', 'PSAvoidUsingWriteHost') }")
        [IO.File]::WriteAllText((Join-Path $fixture.Root 'src/tracked.ps1'), "ConvertFrom-Json`nWrite-Host 'style'`n")
        $result = Invoke-FixtureLint -Fixture $fixture -Scope 'src/tracked.ps1'
        $result.Code | Should -Be 1
        $result.Output | Should -Match 'PSUseCmdletCorrectly'
        $result.Output | Should -Match 'PSAvoidUsingWriteHost'
        $result.Output | Should -Match '2 finding\(s\) across 1 tracked/new'
    }
}

Describe 'the generated catalogs are lintable, with one bounded exception' {

    It 'bounds whole-repository lint classification to the generated PSD1 BOM conflict' {
        $function = Get-LintFunction -Name 'Test-IsGeneratedCatalogBomConflict'
        Assert-True ([bool]$function) 'whole-repository lint does not classify the deliberate BOM conflict'
        $classify = [scriptblock]::Create($function +
            "`nTest-IsGeneratedCatalogBomConflict -RelativePath `$args[0] -RuleName `$args[1]")
        Assert-True ([bool](& $classify 'framework/localization/generated/powershell/qps-Ploc.status.psd1' `
                'PSUseBOMForUnicodeEncodedFile')) `
            'the exact generated no-BOM conflict still blocks whole-repository lint'
        Assert-False ([bool](& $classify 'framework/runner/modules/handwritten.psd1' 'PSUseBOMForUnicodeEncodedFile')) `
            'a handwritten Unicode file escaped the BOM rule'
        Assert-False ([bool](& $classify 'framework/localization/generated/powershell/qps-Ploc.status.psd1' `
                'PSUseOutputTypeCorrectly')) `
            'the path exception swallowed an unrelated analyzer finding'
        Assert-False ([bool](& $classify 'framework/localization/generated/powershell/nested/qps-Ploc.status.psd1' `
                'PSUseBOMForUnicodeEncodedFile')) `
            'the generated-output exception expanded into an unreviewed subtree'
    }

    It 'produces nothing the analyzer objects to except the BOM it cannot have' {
        # See https://yuruna.link/42e220c4-0014
        $generated = Join-Path $script:RepoRoot 'framework/localization/generated/powershell'
        $files = @(Get-ChildItem -LiteralPath $generated -File -Filter '*.psd1')
        Assert-True ($files.Count -ge 3) 'the generated catalogs are missing, so this checks nothing'

        $settings = Join-Path $script:RepoRoot 'PSScriptAnalyzerSettings.psd1'
        $findings = @()
        # The settings name their custom rule by a path relative to the
        # repository root, and PSScriptAnalyzer resolves it against the current
        # location, whatever directory this suite was started from.
        Push-Location -LiteralPath $script:RepoRoot
        try {
            foreach ($file in $files) {
                foreach ($r in @(Invoke-ScriptAnalyzer -Path $file.FullName -Settings $settings)) {
                    if ($r.RuleName -eq 'PSUseBOMForUnicodeEncodedFile') { continue }
                    $findings += "$($file.Name):$($r.Line) $($r.RuleName) -- $($r.Message)"
                }
            }
        } finally { Pop-Location }
        Assert-NoFinding $findings 'the catalog emitter produces PowerShell the analyzer objects to'
    }

    It 'writes no byte-order mark, which is what the byte comparison depends on' {
        $generated = Join-Path $script:RepoRoot 'framework/localization/generated/powershell'
        $findings = @()
        foreach ($file in (Get-ChildItem -LiteralPath $generated -File -Filter '*.psd1')) {
            $bytes = [IO.File]::ReadAllBytes($file.FullName)
            if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
                $findings += "$($file.Name) starts with a byte-order mark"
            }
        }
        Assert-NoFinding $findings 'a mark here would change the bytes the staleness check compares'
    }
}

Describe 'the operator consoles can show every language' {

    It 'every operator entry point sets a UTF-8 console' {
        # A Windows console code page prints Chinese and Hebrew as question
        # marks; the entry points switch the process, never the shared module.
        foreach ($relative in 'operate/Debug-TestSequence.ps1', 'operate/Invoke-ProjectCycle.ps1', 'operate/New-LocalTestUser.ps1',
            'operate/Remove-TestVM.ps1', 'operate/Start-TestRunner.ps1', 'operate/Test-CachingProxy.ps1', 'operate/Test-RunnerConfig.ps1') {
            $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot $relative), [ref]$null, [ref]$null)
            $assignments = @($ast.FindAll({
                        param($node)
                        $node -is [Management.Automation.Language.AssignmentStatementAst] -and
                        $node.Left.Extent.Text -eq '[Console]::OutputEncoding' -and $node.Right.Extent.Text -match 'UTF8Encoding'
                    }, $true))
            Assert-Equal -Expected 1 -Actual $assignments.Count "$relative does not switch the console to UTF-8"
        }
    }
}

Describe 'the Go services carry what the catalog compiled' {

    It 'gives every Go consumer a module-local copy' {
        # Go cannot import across a module boundary the service does not own, so
        # a service that has no copy beside it has no catalog at all.
        $consumers = @('framework/runner/extension/pool-control-service/server/internal/catalog',
            'framework/runner/extension/stash-service/server/internal/catalog',
            'framework/runner/extension/download-agent-service/server/internal/catalog',
            'framework/runner/extension/caching-proxy-service/internal/catalog',
            'framework/runner/extension/caching-proxy-parser-service/internal/catalog',
            'framework/runner/extension/pool-aggregator-service/internal/catalog')
        $findings = @()
        foreach ($dir in $consumers) {
            $full = Join-Path $script:RepoRoot $dir
            if (-not (Test-Path -LiteralPath $full -PathType Container)) {
                $findings += "$dir does not exist, so that service embeds no catalog"
                continue
            }
            $files = @(Get-ChildItem -LiteralPath $full -File -Filter '*.go')
            if ($files.Count -eq 0) { $findings += "$dir carries no compiled catalog" }
            foreach ($f in $files) {
                $text = [IO.File]::ReadAllText($f.FullName)
                if ($text -notmatch '(?m)^package\s+catalog$') {
                    $findings += "$dir/$($f.Name) is not in the package its directory names"
                }
            }
        }
        Assert-NoFinding $findings 'a Go service cannot reach the catalog it is supposed to render'
    }

    It 'gives the shared SDK the locale table' {
        $path = Join-Path $script:RepoRoot 'framework/runner/extension/extension-sdk/i18n/localedata.go'
        Assert-True (Test-Path -LiteralPath $path -PathType Leaf) `
            'the Go SDK has no generated locale table, so it would have to consult its own locale database'
        $text = [IO.File]::ReadAllText($path)
        foreach ($symbol in @('generatedLocaleData', 'generatedSupported', 'generatedPseudo', 'generatedAliases')) {
            Assert-True ($text -match [regex]::Escape($symbol)) "the generated locale table has no $symbol"
        }
    }
}

Describe 'independent tool processes preserve complete gate evidence' {
    BeforeAll {
        # The ids a hung fixture recorded (its own and its child's) that still
        # run once the wait is over.
        function Wait-RecordedProcessExit {
            [CmdletBinding()]
            [OutputType([int[]])]
            param([Parameter(Mandatory)][string]$Record, [int]$Seconds = 20)
            if (-not [IO.File]::Exists($Record)) { throw "the hung fixture never recorded its processes in $Record" }
            $ids = @(ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($Record)))
            $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
            do {
                $running = @($ids | Where-Object { Get-Process -ID $_ -ErrorAction SilentlyContinue })
                if ($running.Count -eq 0) { break }
                Start-Sleep -Milliseconds 200
            } while ([DateTime]::UtcNow -lt $deadline)
            return [int[]]$running
        }

        function Stop-RecordedProcess {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test cleanup; stops only the processes a hung fixture recorded, so a failed case leaves none behind.')]
            [CmdletBinding()]
            param([Parameter(Mandatory)][string]$Record)
            if (-not [IO.File]::Exists($Record)) { return }
            foreach ($id in @(ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($Record)))) {
                Stop-Process -ID $id -Force -ErrorAction SilentlyContinue
            }
        }
    }

    BeforeEach {
        foreach ($name in @('Get-GateRemediation', 'Add-Row', 'Invoke-ToolGateBatch', 'Add-StageRow', 'Get-GateStartOrder')) {
            . ([scriptblock]::Create((Get-CrossRepoFunction -Name $name)))
        }
        $script:rows = [Collections.Generic.List[object]]::new()
        $script:BatchRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($script:BatchRoot)
        $script:BatchTool = Join-Path $script:BatchRoot 'tool.ps1'
        [IO.File]::WriteAllText($script:BatchTool, @'
param([string]$Root, [string]$Name, [int]$Peers = 1, [int]$Code = 0)
$ErrorActionPreference = 'Stop'
$start = [DateTime]::UtcNow.Ticks
[IO.File]::WriteAllText((Join-Path $Root ("ready-$Name")), 'ready')
if ($Peers -eq 2 -and $Name -in @('alpha', 'beta')) {
    $other = if ($Name -eq 'alpha') { 'beta' } else { 'alpha' }
    $deadline = [DateTime]::UtcNow.AddSeconds(10)
    while (-not [IO.File]::Exists((Join-Path $Root ("ready-$other")))) {
        if ([DateTime]::UtcNow -gt $deadline) { throw 'the second process did not start' }
        Start-Sleep -Milliseconds 20
    }
}
Start-Sleep -Milliseconds 150
[IO.File]::WriteAllText((Join-Path $Root ("$Name.json")), (@{
    pid = $PID; start = $start; finish = [DateTime]::UtcNow.Ticks
} | ConvertTo-Json))
Write-Output "fixture-$Name"
exit $Code
'@, [Text.UTF8Encoding]::new($false))
        # A tool that starts a process of its own, records both ids, and then
        # never finishes: what a wedged browser or interpreter looks like to the gate.
        $script:HangTool = Join-Path $script:BatchRoot 'hang.ps1'
        [IO.File]::WriteAllText($script:HangTool, @'
param([Parameter(Mandatory)][string]$Record)
$ErrorActionPreference = 'Stop'
$shell = (Get-Process -ID $PID).Path
$child = Start-Process -FilePath $shell -ArgumentList @('-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 300') -NoNewWindow -PassThru
[IO.File]::WriteAllText($Record, (ConvertTo-Json -Compress -InputObject @($PID, $child.Id)))
Write-Output 'waiting on its child'
Start-Sleep -Seconds 300
'@, [Text.UTF8Encoding]::new($false))
    }

    It 'honors throttle <Limit> while preserving ordered results and separate process identities' -ForEach @(
        @{ Limit = 1 }, @{ Limit = 2 }
    ) {
        $work = @(foreach ($name in @('alpha', 'beta', 'gamma')) {
            [pscustomobject]@{ Name = $name; Arguments = @('-NoProfile', '-File', $script:BatchTool,
                '-Root', $script:BatchRoot, '-Name', $name, '-Peers', [string]$Limit) }
        })
        Invoke-ToolGateBatch -Work $work -ThrottleLimit $Limit -TimeoutSeconds 120
        @($script:rows.Gate) | Should -Be @('alpha', 'beta', 'gamma')
        @($script:rows | Where-Object State -NE 'pass') | Should -HaveCount 0
        @($script:rows | Where-Object { $_.Seconds -le 0 }) | Should -HaveCount 0
        $events = @(foreach ($name in @('alpha', 'beta', 'gamma')) {
            Get-Content -LiteralPath (Join-Path $script:BatchRoot "$name.json") -Raw | ConvertFrom-Json
        })
        @($events.pid | Select-Object -Unique) | Should -HaveCount 3
        $active = $peak = 0
        $timeline = @(foreach ($processEvent in $events) {
            @{ Tick = $processEvent.start; Change = 1 }; @{ Tick = $processEvent.finish; Change = -1 }
        })
        foreach ($processEvent in $timeline | Sort-Object Tick) {
            $active += $processEvent.Change
            $peak = [Math]::Max($peak, $active)
        }
        $peak | Should -Be $Limit
        $active | Should -Be 0
    }

    It 'retains a failure and a cannot-run result without hiding the passing sibling' {
        $work = @(foreach ($case in @(@{ Name = 'alpha'; Code = 0 }, @{ Name = 'beta'; Code = 1 }, @{ Name = 'gamma'; Code = 2 })) {
            [pscustomobject]@{ Name = $case.Name; Arguments = @('-NoProfile', '-File', $script:BatchTool,
                '-Root', $script:BatchRoot, '-Name', $case.Name, '-Code', [string]$case.Code) }
        })
        Invoke-ToolGateBatch -Work $work -ThrottleLimit 2 -TimeoutSeconds 120
        @($script:rows.State) | Should -Be @('pass', 'fail', 'cannot-run')
        $script:rows[1].Detail | Should -BeExactly 'fixture-beta'
    }

    It 'reports every missing worker as cannot-run rather than shrinking the gate census' {
        Mock ForEach-Object {}
        $work = @([pscustomobject]@{ Name = 'alpha'; Arguments = @() },
            [pscustomobject]@{ Name = 'beta'; Arguments = @() })
        Invoke-ToolGateBatch -Work $work -ThrottleLimit 2 -TimeoutSeconds 120
        $script:rows | Should -HaveCount 2
        @($script:rows | Where-Object State -NE 'cannot-run') | Should -HaveCount 0
    }

    It 'stops a tool that outlives the stage ceiling together with every process it started' {
        $record = Join-Path $script:BatchRoot 'stuck.json'
        $work = @(
            [pscustomobject]@{ Name = 'alpha'; Arguments = @('-NoProfile', '-File', $script:BatchTool, '-Root', $script:BatchRoot, '-Name', 'alpha') }
            [pscustomobject]@{ Name = 'stuck'; Arguments = @('-NoProfile', '-File', $script:HangTool, '-Record', $record) })
        try {
            $clock = [Diagnostics.Stopwatch]::StartNew()
            Invoke-ToolGateBatch -Work $work -ThrottleLimit 2 -TimeoutSeconds 10
            $clock.Stop()
            @($script:rows.Gate) | Should -Be @('alpha', 'stuck')
            $script:rows[0].State | Should -Be 'pass' -Because 'a sibling that finished keeps its own verdict'
            $stuck = $script:rows[1]
            $stuck.State | Should -Be 'fail'
            $stuck.Detail | Should -Match '^timed out after 10 s'
            $stuck.Detail | Should -Match 'waiting on its child' -Because 'what the tool printed before it was stopped stays in the row'
            $stuck.RemediationCode | Should -Be 'stage-timeout'
            $stuck.Seconds | Should -BeGreaterOrEqual 10
            $stuck.Seconds | Should -BeLessThan 40
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 70
            @(Wait-RecordedProcessExit -Record $record) | Should -HaveCount 0 -Because 'the ceiling stops the tool together with the process it started'
        } finally {
            Stop-RecordedProcess -Record $record
        }
    }

    It 'records the rows a stage prints, and a stage that prints none under its own name' {
        $stage = Join-Path $script:BatchRoot 'stage.ps1'
        [IO.File]::WriteAllText($stage, @'
param([string]$Mode)
if ($Mode -eq 'report') {
    Write-Output 'stage diagnostics'
    Write-Output ('YURUNA_GATE_STAGE ' + (ConvertTo-Json -Compress -InputObject @([ordered]@{ gate = 'fixture-stage'; state = 'not-applicable'; detail = 'nothing to check' })))
    exit 0
}
Write-Output 'the stage stopped early'
exit 3
'@, [Text.UTF8Encoding]::new($false))
        $outcome = @(Invoke-ToolGateBatch -ThrottleLimit 2 -TimeoutSeconds 120 -ResultOnly -Work @(
                [pscustomobject]@{ Name = 'fixture-stage'; Arguments = @('-NoProfile', '-File', $stage, '-Mode', 'report') }
                [pscustomobject]@{ Name = 'silent-stage'; Arguments = @('-NoProfile', '-File', $stage, '-Mode', 'silent') }))
        $outcome | Should -HaveCount 2
        Add-StageRow -Name 'fixture-stage' -Result @($outcome | Where-Object Name -CEQ 'fixture-stage')[0]
        Add-StageRow -Name 'silent-stage' -Result @($outcome | Where-Object Name -CEQ 'silent-stage')[0]
        @($script:rows.Gate) | Should -Be @('fixture-stage', 'silent-stage')
        $script:rows[0].State | Should -Be 'not-applicable'
        $script:rows[0].Detail | Should -BeExactly 'nothing to check'
        $script:rows[0].Seconds | Should -BeGreaterThan 0
        $script:rows[1].State | Should -Be 'fail' -Because 'a stage that reports no row has not passed'
        $script:rows[1].Detail | Should -Match 'the stage stopped early'
    }

    It 'runs one stage in a process of its own and prints its rows on one line' {
        $project = Join-Path $TestDrive ('stage-' + [guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($project)
        $null = & git -C $project init --quiet 2>&1
        $output = & $script:PowerShell -NoProfile -File $script:CrossRepoPath -ProjectRoot $project `
            -Stage project-shellcheck 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0 -Because $output
        $line = @($output -split "`r?`n" | Where-Object { $_.StartsWith('YURUNA_GATE_STAGE ') })
        $line | Should -HaveCount 1 -Because $output
        $reported = @(ConvertFrom-Json -InputObject $line[0].Substring('YURUNA_GATE_STAGE '.Length))
        $reported | Should -HaveCount 1
        $reported[0].gate | Should -BeExactly 'project-shellcheck'
        $reported[0].state | Should -BeExactly 'not-applicable'
        $output | Should -Not -Match 'Invoke-CrossRepositoryGate \[' -Because 'a stage process reports its own rows, not a gate summary'
    }

    It 'names each failed amisad.dev case and the first line of its error in the stage row' {
        # The stage deletes the suite's result file once it has read it, so a row
        # that carries only counts leaves a failed case nameless in the gate's
        # table, its evidence file and the failure message of a suite that runs
        # the gate. The real shim runs a real nested suite here, so the row is
        # read from the NUnit file Pester writes.
        $workspace = Join-Path $TestDrive ('nested-' + [guid]::NewGuid().ToString('N'))
        $framework = Join-Path $workspace 'yuruna'
        $project = Join-Path $workspace 'data/work/project'
        foreach ($path in @((Join-Path $framework 'framework/tools'), (Join-Path $workspace 'amisad.dev/test'), $project)) {
            [void][IO.Directory]::CreateDirectory($path)
        }
        $gate = Join-Path $framework 'framework/tools/Invoke-CrossRepositoryGate.ps1'
        Copy-Item -LiteralPath $script:CrossRepoPath -Destination $gate
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'framework/tools/Invoke-SingleTestSuite.ps1') -Destination (Join-Path $framework 'framework/tools/Invoke-SingleTestSuite.ps1')
        [IO.File]::WriteAllText((Join-Path $workspace 'amisad.dev/test/AmisAd.Regression.Tests.ps1'), @'
Describe 'nested fixture' {
    It 'passes' { }
    It 'fails first' { throw "the first nested error`nand a second line the row leaves out" }
    It 'fails <Name>' -ForEach @(@{ Name = 'second' }, @{ Name = 'third' }, @{ Name = 'fourth' }, @{ Name = 'fifth' }, @{ Name = 'sixth' }) {
        throw "the $Name nested error"
    }
}
'@, [Text.UTF8Encoding]::new($false))
        $output = & $script:PowerShell -NoProfile -File $gate -ProjectRoot $project -Stage amisad-tests 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0 -Because $output
        $line = @($output -split "`r?`n" | Where-Object { $_.StartsWith('YURUNA_GATE_STAGE ') })
        $line | Should -HaveCount 1 -Because $output
        $reported = @(ConvertFrom-Json -InputObject $line[0].Substring('YURUNA_GATE_STAGE '.Length))
        $reported | Should -HaveCount 1
        $reported[0].gate | Should -BeExactly 'amisad-tests'
        $reported[0].state | Should -BeExactly 'fail'
        $detail = [string]$reported[0].detail
        $detail | Should -Match '^7 test\(s\), 6 failed, 0 skipped; failed: ' -Because 'the counts the row always carried stay first'
        # Pester may prefix a thrown message with the exception's type, so each
        # case's name is followed by its own message somewhere before the next.
        foreach ($name in @('first', 'second', 'third', 'fourth', 'fifth')) {
            $detail | Should -Match ("fails ${name}: [^;]*the $name nested error(;|$)")
        }
        $detail | Should -Not -Match 'sixth' -Because 'five failures are named and the rest are counted'
        $detail | Should -Match '; 1 more$'
        $detail | Should -Not -Match 'second line' -Because 'the gate table prints one line per row'
        $detail | Should -Not -Match "`n"
    }

    It 'starts every tool with the shared .NET startup profile disabled and leaves the caller unchanged' {
        $saved = Save-YurunaTestEnvironment -Name 'DOTNET_MultiCoreJitProfile'
        try {
            # The suite worker already carries the setting; the gate must supply it itself.
            [Environment]::SetEnvironmentVariable('DOTNET_MultiCoreJitProfile', $null)
            $tool = Join-Path $script:BatchRoot 'profile.ps1'
            [IO.File]::WriteAllText($tool, @'
if ($env:DOTNET_MultiCoreJitProfile -cne '(D)') { Write-Output "startup profile setting: '$env:DOTNET_MultiCoreJitProfile'"; exit 79 }
exit 0
'@, [Text.UTF8Encoding]::new($false))
            $outcome = @(Invoke-ToolGateBatch -ThrottleLimit 1 -TimeoutSeconds 120 -ResultOnly `
                    -Work @([pscustomobject]@{ Name = 'profile'; Arguments = @('-NoProfile', '-File', $tool) }))
            $outcome | Should -HaveCount 1
            $outcome[0].Code | Should -Be 0 -Because $outcome[0].Output
            [Environment]::GetEnvironmentVariable('DOTNET_MultiCoreJitProfile') | Should -BeNullOrEmpty -Because 'the setting belongs to the tool processes only'
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
    }

    It 'starts the named long gates first and keeps every other gate in its order' {
        $work = @('doc-translation', 'amisad-tests', 'region-anchors', 'accessibility', 'project-lint') |
            ForEach-Object { [pscustomobject]@{ Name = $_ } }
        $order = @(Get-GateStartOrder -Work $work -First @('accessibility', 'framework-lint', 'amisad-tests'))
        @($order.Name) | Should -Be @('accessibility', 'amisad-tests', 'doc-translation', 'region-anchors', 'project-lint') -Because 'a named gate with no item is skipped'
    }

    It 'runs the amisad.dev stage beside the other pooled tools' {
        $workspace = Join-Path $TestDrive ('overlap-' + [guid]::NewGuid().ToString('N'))
        $framework = Join-Path $workspace 'yuruna'
        $project = Join-Path $workspace 'data/work/project'
        foreach ($path in @((Join-Path $framework 'framework/tools'), (Join-Path $workspace 'amisad.dev/test'), $project)) {
            [void][IO.Directory]::CreateDirectory($path)
        }
        $null = & git -C $project init --quiet 2>&1
        $gate = Join-Path $framework 'framework/tools/Invoke-CrossRepositoryGate.ps1'
        Copy-Item -LiteralPath $script:CrossRepoPath -Destination $gate
        [IO.File]::WriteAllText((Join-Path $workspace 'amisad.dev/test/AmisAd.Regression.Tests.ps1'), "Describe 'fixture' { }`n")
        # Each stand-in announces itself and waits for the other. Only a stage
        # that runs while the translation check runs sees its marker.
        $standIn = @'
param([string]$Suite, [string]$Xml, [string]$ProjectRoot, [switch]$Quiet)
$markers = '{0}'
[IO.File]::WriteAllText((Join-Path $markers 'ready-{1}'), 'ready')
$deadline = [DateTime]::UtcNow.AddSeconds(30)
while ([DateTime]::UtcNow -lt $deadline) {{
    if ([IO.File]::Exists((Join-Path $markers 'ready-{2}'))) {{
        [IO.File]::WriteAllText((Join-Path $markers '{1}-saw-{2}'), 'seen')
        exit 0
    }}
    Start-Sleep -Milliseconds 50
}}
exit 0
'@
        [IO.File]::WriteAllText((Join-Path $framework 'framework/tools/Invoke-SingleTestSuite.ps1'), ($standIn -f $workspace, 'amisad', 'translation'))
        [IO.File]::WriteAllText((Join-Path $framework 'framework/tools/Test-DocTranslation.ps1'), ($standIn -f $workspace, 'translation', 'amisad'))
        $output = & $script:PowerShell -NoProfile -File $gate -ProjectRoot $project -GateThrottleLimit 4 -StageTimeoutSeconds 120 -Quiet 2>&1 | Out-String
        [IO.File]::Exists((Join-Path $workspace 'ready-amisad')) | Should -BeTrue -Because $output
        [IO.File]::Exists((Join-Path $workspace 'amisad-saw-translation')) | Should -BeTrue -Because 'the amisad.dev stage runs in the pool, not before it'
        [IO.File]::Exists((Join-Path $workspace 'translation-saw-amisad')) | Should -BeTrue -Because $output
    }

    It 'stops a stage and another pooled tool at the ceiling and still writes evidence its readers parse' {
        $workspace = Join-Path $TestDrive ('ceiling-' + [guid]::NewGuid().ToString('N'))
        $framework = Join-Path $workspace 'yuruna'
        $project = Join-Path $workspace 'data/work/project'
        foreach ($path in @((Join-Path $framework 'framework/tools'), (Join-Path $workspace 'amisad.dev/test'), $project)) {
            [void][IO.Directory]::CreateDirectory($path)
        }
        $null = & git -C $project init --quiet 2>&1
        $gate = Join-Path $framework 'framework/tools/Invoke-CrossRepositoryGate.ps1'
        Copy-Item -LiteralPath $script:CrossRepoPath -Destination $gate
        # The amisad.dev suite hangs in its stage and the translation check
        # hangs beside it. No other tool exists here, so every other row is
        # settled at once and only the two stopped stages cost time.
        $serialRecord = Join-Path $workspace 'serial.json'
        $poolRecord = Join-Path $workspace 'pool.json'
        [IO.File]::WriteAllText((Join-Path $workspace 'amisad.dev/test/AmisAd.Regression.Tests.ps1'), "Describe 'fixture' { }`n")
        [IO.File]::WriteAllText((Join-Path $framework 'framework/tools/Invoke-SingleTestSuite.ps1'),
            ("param([string]`$Suite, [string]`$Xml)`n& '{0}' -Record '{1}'`n" -f $script:HangTool, $serialRecord))
        [IO.File]::WriteAllText((Join-Path $framework 'framework/tools/Test-DocTranslation.ps1'),
            ("param([string]`$ProjectRoot, [switch]`$Quiet)`n& '{0}' -Record '{1}'`n" -f $script:HangTool, $poolRecord))
        $evidence = Join-Path $workspace 'evidence.json'
        try {
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $output = & $script:PowerShell -NoProfile -File $gate -ProjectRoot $project -StageTimeoutSeconds 10 `
                -EvidencePath $evidence -Quiet 2>&1 | Out-String
            $code = $LASTEXITCODE
            $clock.Stop()
            $code | Should -Be 1 -Because $output
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 180
            $doc = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($evidence))
            $doc.schema | Should -BeExactly 'yuruna.cross-repo-gate/v1'
            foreach ($name in @('amisad-tests', 'doc-translation')) {
                $row = @($doc.rows | Where-Object gate -EQ $name)
                $row | Should -HaveCount 1
                $row[0].state | Should -BeExactly 'fail'
                $row[0].detail | Should -Match '^timed out after 10 s'
                $row[0].remediationCode | Should -BeExactly 'stage-timeout'
                $row[0].seconds | Should -BeGreaterOrEqual 10
                $row[0].seconds | Should -BeLessThan 45
            }
            # The publisher quotes code, gates and action from this list.
            $action = @($doc.actions | Where-Object code -EQ 'stage-timeout')
            $action | Should -HaveCount 1
            @($action[0].gates) | Should -Contain 'amisad-tests'
            @($action[0].gates) | Should -Contain 'doc-translation'
            [string]$action[0].action | Should -Match 'StageTimeoutSeconds'
            $summary = @($output -split "`r?`n" | Where-Object { $_.StartsWith('Invoke-CrossRepositoryGate [') })
            $summary | Should -HaveCount 1 -Because $output
            $counted = [regex]::Match($summary[0],
                '^Invoke-CrossRepositoryGate \[changed-domain\]: (\d+) gate\(s\) -- \d+ pass, \d+ fail, \d+ cannot run, \d+ not applicable\.$')
            $counted.Success | Should -BeTrue -Because $summary[0]
            [int]$counted.Groups[1].Value | Should -Be @($doc.rows).Count
            foreach ($record in @($serialRecord, $poolRecord)) {
                @(Wait-RecordedProcessExit -Record $record) | Should -HaveCount 0 -Because "the stage in $record is stopped with every process it started"
            }
        } finally {
            Stop-RecordedProcess -Record $serialRecord
            Stop-RecordedProcess -Record $poolRecord
        }
    }
}

Describe 'the source-metadata row compares the four workspace repositories' {
    BeforeAll {
        . ([scriptblock]::Create((Get-CrossRepoFunction -Name 'Get-SourceMetadataRoot')))
    }

    It 'finds each checkout where the other cross-repository rows look and names the absent ones' {
        $workspace = Join-Path $TestDrive ('metadata-' + [guid]::NewGuid().ToString('N'))
        $framework = Join-Path $workspace 'yuruna'
        # -ProjectRoot may name a yuruna-project checkout anywhere, a staged
        # clone or a snapshot.
        $project = Join-Path (Join-Path $TestDrive ('snapshot-' + [guid]::NewGuid().ToString('N'))) 'yuruna-project'
        foreach ($path in @($framework, $project)) { [void][IO.Directory]::CreateDirectory($path) }

        $alone = Get-SourceMetadataRoot -FrameworkRoot $framework -ProjectRoot $project
        @($alone.Root) | Should -Be @($framework, $project)
        @($alone.Absent) | Should -Be @('yuruna.link', 'amisad.dev')

        $link = Join-Path $workspace 'yuruna.link'
        $nested = Join-Path $workspace 'alius-git/amisad.dev'
        foreach ($path in @($link, $nested)) { [void][IO.Directory]::CreateDirectory($path) }
        $found = Get-SourceMetadataRoot -FrameworkRoot $framework -ProjectRoot $project
        @($found.Root) | Should -Be @($framework, $project, $link, $nested)
        @($found.Absent) | Should -HaveCount 0

        $beside = Join-Path $workspace 'amisad.dev'
        [void][IO.Directory]::CreateDirectory($beside)
        @((Get-SourceMetadataRoot -FrameworkRoot $framework -ProjectRoot $project).Root)[3] | Should -Be $beside `
            -Because 'a checkout beside the framework comes before the organization folder'
    }

    It 'never holds a lab''s own project to the framework''s headers' {
        $workspace = Join-Path $TestDrive ('metadata-' + [guid]::NewGuid().ToString('N'))
        $framework = Join-Path $workspace 'yuruna'
        $labProject = Join-Path $workspace 'lab-project'
        foreach ($path in @($framework, $labProject, (Join-Path $workspace 'yuruna.link'), (Join-Path $workspace 'amisad.dev'))) {
            [void][IO.Directory]::CreateDirectory($path)
        }

        $without = Get-SourceMetadataRoot -FrameworkRoot $framework -ProjectRoot $labProject
        @($without.Root) | Should -Not -Contain $labProject -Because 'a project of another name is somebody else''s repository'
        @($without.Absent) | Should -Be @('yuruna-project') `
            -Because 'with no yuruna-project in the workspace the four repositories cannot be compared'

        $sibling = Join-Path $workspace 'yuruna-project'
        [void][IO.Directory]::CreateDirectory($sibling)
        $with = Get-SourceMetadataRoot -FrameworkRoot $framework -ProjectRoot $labProject
        @($with.Root) | Should -Be @($framework, $sibling, (Join-Path $workspace 'yuruna.link'), (Join-Path $workspace 'amisad.dev'))
        @($with.Absent) | Should -HaveCount 0
    }

    It 'runs the whole-tree check with -FailOnDebt over every root, and reports an absent root as not applicable' {
        $pool = @($script:CrossRepoAst.FindAll({ param($node)
                    $node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and
                    $node.Member.Extent.Text -ceq 'Add' -and $node.Extent.Text.Contains("Name = 'source-metadata'") }, $true))
        $pool | Should -HaveCount 1 -Because 'the gate adds exactly one source-metadata tool to its pool'
        foreach ($required in @('Test-SourceMetadata.ps1', "'-All'", "'-FailOnDebt'", "'-Root'")) {
            $pool[0].Extent.Text.Contains($required) | Should -BeTrue -Because "the source-metadata tool runs without $required"
        }
        $absent = @($script:CrossRepoAst.FindAll({ param($node)
                    $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Add-Row' -and
                    $node.Extent.Text.Contains("'source-metadata'") }, $true))
        $absent | Should -HaveCount 1
        $absent[0].Extent.Text | Should -Match "-State 'not-applicable'" -Because 'an absent sibling is not a finding in the repositories that are present'
    }
}

Describe 'local gate cache and immutable rendering regressions' {
    BeforeEach {
        $script:FixturePriorRoot = $script:RepoRoot
        $script:FixturePriorPowerShell = $script:PowerShell
        $script:FixturePriorCache = $script:ReadOnlyGateResults
        $script:FixturePriorMatrix = $script:EnabledProductMatrixPassed
        $script:RepoRoot = Join-Path $TestDrive 'fixture-root'
        [void][IO.Directory]::CreateDirectory((Join-Path $script:RepoRoot 'framework/localization/generated'))
        $script:ReadOnlyGateResults = @{}
        $script:EnabledProductMatrixPassed = $false
    }
    AfterEach {
        $script:RepoRoot = $script:FixturePriorRoot
        $script:PowerShell = $script:FixturePriorPowerShell
        $script:ReadOnlyGateResults = $script:FixturePriorCache
        $script:EnabledProductMatrixPassed = $script:FixturePriorMatrix
    }
    It 'caches only successful read-only gates and preserves argument identity' {
        $script:FixtureCalls = 0
        $script:FixtureCode = 0
        function Invoke-ReviewGateProcess { $script:FixtureCalls++; $global:LASTEXITCODE = $script:FixtureCode; 'fixture output' }
        $script:PowerShell = 'Invoke-ReviewGateProcess'
        $null = Invoke-Gate -Script fixture.ps1 -Arguments @('-Quiet')
        $null = Invoke-Gate -Script fixture.ps1
        $script:FixtureCalls | Should -Be 1
        $null = Invoke-Gate -Script fixture.ps1 -Arguments @('-Update')
        $null = Invoke-Gate -Script fixture.ps1 -Arguments @('-Update')
        $script:FixtureCalls | Should -Be 3
        $null = Invoke-Gate -Script fixture.ps1 -Arguments @('-Root', 'different')
        $script:FixtureCalls | Should -Be 4
        $script:FixtureCode = 23
        $null = Invoke-Gate -Script failed.ps1
        $null = Invoke-Gate -Script failed.ps1
        $script:FixtureCalls | Should -Be 6
    }
    It 'detects generated catalog mutation caused by product rendering' {
        $script:FixtureCatalog = Join-Path $script:RepoRoot 'framework/localization/generated/catalog.json'
        [IO.File]::WriteAllText($script:FixtureCatalog, '{"before":true}')
        function Invoke-ProductGlobalizationCheckSet { param($Check) [void]$Check; [IO.File]::WriteAllText($script:FixtureCatalog, '{"mutated":true}') }
        { Invoke-EnabledProductMatrix } | Should -Throw '*runtime rendering mutated*'
        $script:EnabledProductMatrixPassed | Should -BeFalse
    }
}
