<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42e19a4c-5b73-4c81-9f26-3d0a8b7e6c15
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test globalization catalog browser pester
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
    Hold the browser catalog kernel to a single source, and hold every
    runtime that formats a value to one answer.
.DESCRIPTION
    Compare embedded kernels with their source and verify shared formatting
    fixtures without browser-provided locale formatters.
    See https://yuruna.link/420b66d2-0005 for the runtime agreement contract.

    Run: Invoke-Pester -Path framework/runner/modules/Test.BrowserCatalogKernel.Tests.ps1
#>

BeforeAll {
$here = Split-Path -Parent $PSCommandPath

Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
Import-Module (Join-Path $here 'Test.Catalog.psm1') -Force -Global -DisableNameChecking

$script:RepoRoot = Get-YurunaTestRepoRoot -SuiteDirectory $here
$script:KernelPath = Join-Path $script:RepoRoot 'framework/localization/kernel/yuruna.i18n.js'
$script:EmbedTool = Join-Path $script:RepoRoot 'framework/tools/Update-EmbeddedCatalog.ps1'
$script:Fixture = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText(
    (Join-Path $script:RepoRoot 'framework/localization/fixtures/format-agreement.json')))

# Every browser runtime that carries the kernel. A page loads exactly one
# script, so the kernel has to be inside whichever one that page loads.
$script:Runtimes = @(
    'framework/runner/status/yuruna.common.js'
    'framework/runner/extension/extension-sdk/webui/assets/yuruna.core.js'
)

$script:Chrome = Get-YurunaTestBrowser

$script:Sandbox = New-YurunaTestTempDir -Prefix 'yuruna-kernel'
}

AfterAll {
Remove-YurunaTestTempDir $script:Sandbox
}

Describe 'the kernel is one file, copied' {

    It 'is embedded in every runtime, unmodified' {
        $kernel = ([IO.File]::ReadAllText($script:KernelPath)).TrimEnd() -replace "`r`n", "`n"
        $findings = @()
        foreach ($rel in $script:Runtimes) {
            $path = Join-Path $script:RepoRoot $rel
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
                $findings += "$rel does not exist"
                continue
            }
            $text = [IO.File]::ReadAllText($path) -replace "`r`n", "`n"
            if ($text.IndexOf($kernel) -lt 0) {
                $findings += "$rel carries a kernel that is not the one in framework/localization/kernel"
            }
        }
        Assert-NoFinding $findings 'a runtime was edited in place rather than regenerated'
    }

    It 'reports nothing to do, so the shipped copies match their sources' {
        # The same check the gate runs. A failure here means the kernel or a
        # catalog changed and the runtimes were not regenerated.
        & pwsh -NoProfile -File $script:EmbedTool -Check -Quiet 2>&1 | Out-Null
        Assert-Equal -Expected 0 -Actual $LASTEXITCODE `
            'run framework/tools/Update-EmbeddedCatalog.ps1 to bring the runtimes back in line with the kernel and the catalogs'
    }

    It 'carries the default locale so no page waits on a request to render' {
        # The reason the kernel is embedded rather than fetched: a label that
        # arrives after the paint it belonged to is a flash of nothing.
        $findings = @()
        foreach ($rel in $script:Runtimes) {
            $text = [IO.File]::ReadAllText((Join-Path $script:RepoRoot $rel))
            if ($text -notmatch "registry\['en-US'\]") { $findings += "$rel has no resident en-US table" }
            if ($text -notmatch 'YurunaLocaleData') { $findings += "$rel has no locale data" }
        }
        Assert-NoFinding $findings 'a runtime would have to fetch before it could render its first label'
    }

    It 'separates selectable locale authority from planned formatting data' {
        foreach ($rel in $script:Runtimes) {
            $text = [IO.File]::ReadAllText((Join-Path $script:RepoRoot $rel))
            Assert-Match -Pattern 'YurunaEnabledLocales' -Actual $text `
                "$rel has no generated locale-selection authority"
        }
    }
}

# The check exited 1 both for a copy that only needed regenerating and for one
# that could not be embedded at all, so a caller read the difference from text.
Describe 'the embed check tells a copy that would change from one it cannot embed' {
    BeforeAll {
        # Use the files in this checkout. The previous commit can have a different directory structure.
        $script:EmbedTree = Join-Path $TestDrive 'embed-tree'
        foreach ($relative in (& git -C $script:RepoRoot ls-files --cached --others --exclude-standard -- framework)) {
            $source = Join-Path $script:RepoRoot $relative
            if (-not [IO.File]::Exists($source)) { continue }
            $target = Join-Path $script:EmbedTree $relative
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
            [IO.File]::Copy($source, $target)
        }
        $script:TreeEmbed = Join-Path $script:EmbedTree 'framework/tools/Update-EmbeddedCatalog.ps1'
        & pwsh -NoProfile -File $script:TreeEmbed -Quiet 2>&1 | Out-Null
        $script:TreeEmbedWrite = $LASTEXITCODE
    }

    It 'exits 0 for a tree that is current' {
        Assert-Equal -Expected 0 -Actual $script:TreeEmbedWrite 'the copy has to embed'
        $output = & pwsh -NoProfile -File $script:TreeEmbed -Check 2>&1 | Out-String
        Assert-Equal -Expected 0 -Actual $LASTEXITCODE $output
    }

    It 'replaces the legacy browser block in place without loading a second copy' {
        $runtime = Join-Path $script:EmbedTree 'framework/runner/status/yuruna.common.js'
        $current = [IO.File]::ReadAllText($runtime)
        $marker = '// >>> yuruna-i18n embedded block -- generated by framework/tools/Update-EmbeddedCatalog.ps1'
        $old = '// >>> yuruna-i18n embedded block -- generated by framework/tools/Invoke-CatalogEmbed.ps1'
        $legacy = $current.Replace($marker, $old)
        [IO.File]::WriteAllText($runtime, $legacy)
        $output = & pwsh -NoProfile -File $script:TreeEmbed -Check 2>&1 | Out-String
        Assert-Equal -Expected 3 -Actual $LASTEXITCODE $output
        Assert-True ([IO.File]::ReadAllText($runtime) -ceq $legacy) 'a drift check must not change the legacy block'
        $output = & pwsh -NoProfile -File $script:TreeEmbed 2>&1 | Out-String
        Assert-Equal -Expected 0 -Actual $LASTEXITCODE $output
        $updated = [IO.File]::ReadAllText($runtime)
        Assert-False ($updated.Contains($old)) 'the original embedded block still loads'
        Assert-True ($updated -ceq $current) 'the update changed content outside the original block'
    }

    It 'reports a per-locale Go copy as drift and removes it, keeping a hand-written file' {
        $package = Join-Path $script:EmbedTree 'framework/runner/extension/stash-service/server/internal/catalog'
        $retired = Join-Path $package 'enUS_status.go'
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'framework/localization/generated/go/catalog/enUS_status.go') -Destination $retired
        $legacy = Join-Path $package 'enUS_host.go'
        [IO.File]::WriteAllText($legacy, "// Generated by framework/tools/Invoke-CatalogCompile.ps1 from framework/localization/catalogs.`npackage catalog`n")
        $handWritten = Join-Path $package 'notes_kept.go'
        [IO.File]::WriteAllText($handWritten, "package catalog`n")
        $output = & pwsh -NoProfile -File $script:TreeEmbed -Check 2>&1 | Out-String
        Assert-Equal -Expected 3 -Actual $LASTEXITCODE $output
        Assert-Match -Pattern 'internal/catalog/enUS_status\.go: no longer generated' -Actual $output 'the retired copy is named'
        Assert-Match -Pattern 'internal/catalog/enUS_host\.go: no longer generated' -Actual $output 'the legacy copy is named'
        Assert-True (Test-Path -LiteralPath $retired) 'a check removed a file'
        Assert-True (Test-Path -LiteralPath $legacy) 'a check removed the legacy copy'
        $output = & pwsh -NoProfile -File $script:TreeEmbed 2>&1 | Out-String
        Assert-Equal -Expected 0 -Actual $LASTEXITCODE $output
        Assert-Match -Pattern 'internal/catalog/enUS_status\.go: removed' -Actual $output 'the removal is reported'
        Assert-False (Test-Path -LiteralPath $retired) 'the retired copy survived the embed'
        Assert-False (Test-Path -LiteralPath $legacy) 'the legacy copy survived the embed'
        Assert-True (Test-Path -LiteralPath $handWritten) 'the embed removed a file the compiler did not write'
        Remove-Item -LiteralPath $handWritten
        $output = & pwsh -NoProfile -File $script:TreeEmbed -Check 2>&1 | Out-String
        Assert-Equal -Expected 0 -Actual $LASTEXITCODE $output
    }

    It 'exits 3 for a runtime that would change, and 1 once one is missing' {
        $runtime = Join-Path $script:EmbedTree 'framework/runner/status/yuruna.common.js'
        $text = [IO.File]::ReadAllText($runtime)
        $marker = '// >>> yuruna-i18n embedded block -- generated by framework/tools/Update-EmbeddedCatalog.ps1'
        Assert-True ($text.Contains($marker)) 'the runtime carries the embedded block'
        [IO.File]::WriteAllText($runtime, $text.Replace($marker, $marker + "`n// changed by hand"))
        $output = & pwsh -NoProfile -File $script:TreeEmbed -Check 2>&1 | Out-String
        Assert-Equal -Expected 3 -Actual $LASTEXITCODE $output
        Assert-Match -Pattern 'yuruna\.common\.js: the embedded block does not match' -Actual $output 'the drift is named'
        Remove-Item -LiteralPath $runtime
        $output = & pwsh -NoProfile -File $script:TreeEmbed -Check 2>&1 | Out-String
        Assert-Equal -Expected 1 -Actual $LASTEXITCODE $output
        Assert-Match -Pattern 'yuruna\.common\.js: no such runtime' -Actual $output 'the defect is named'
    }
}

Describe 'each Go module carries one copy of each table' {
    BeforeAll {
        $script:GoModules = [ordered]@{
            'framework/runner/extension/extension-sdk'                  = @{ Browser = $false; Kernel = $false; Domain = '' }
            'framework/runner/extension/pool-control-service/server'    = @{ Browser = $false; Kernel = $false; Domain = 'pool' }
            'framework/runner/extension/stash-service/server'           = @{ Browser = $false; Kernel = $true; Domain = 'stash' }
            'framework/runner/extension/download-agent-service/server'  = @{ Browser = $false; Kernel = $true; Domain = 'download' }
            'framework/runner/extension/caching-proxy-service'          = @{ Browser = $true; Kernel = $true; Domain = '' }
            'framework/runner/extension/caching-proxy-parser-service'   = @{ Browser = $true; Kernel = $true; Domain = '' }
            'framework/runner/extension/pool-aggregator-service'        = @{ Browser = $true; Kernel = $true; Domain = '' }
        }
        $manifest = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText((Join-Path $script:RepoRoot 'framework/localization/locale-manifest.json')))
        $script:DefaultLocale = [string]$manifest.default
        $script:NonDefaultLocales = @($manifest.locales.PSObject.Properties |
            Where-Object { $_.Value.status -in @('supported', 'pseudo') -and $_.Name -cne $script:DefaultLocale } | ForEach-Object Name)
    }

    It 'gives every module its registry.go and nothing else' {
        foreach ($module in $script:GoModules.Keys) {
            $package = Join-Path $script:RepoRoot "$module/internal/catalog"
            $files = @(Get-ChildItem -LiteralPath $package -File -Filter '*.go' | Where-Object { $_.Name -notlike '*_test.go' } | ForEach-Object Name)
            Assert-Equal -Expected 'registry.go' -Actual ($files -join ', ') "$module carries a second copy of tables its registry already inlines"
        }
    }

    It 'carries browser tables and the kernel only where the module serves them from its registry' {
        foreach ($module in $script:GoModules.Keys) {
            $expected = $script:GoModules[$module]
            $text = [IO.File]::ReadAllText((Join-Path $script:RepoRoot "$module/internal/catalog/registry.go"))
            Assert-Equal -Expected $expected.Browser -Actual ($text -match '(?m)^var BrowserCatalogs = ') "$module BrowserCatalogs"
            Assert-Equal -Expected $expected.Kernel -Actual ($text -match '(?m)^const BrowserKernel = ') "$module BrowserKernel"
            if ($expected.Browser) {
                $browser = $text.Substring($text.IndexOf('var BrowserCatalogs = '))
                $browser = $browser.Substring(0, $browser.IndexOf("`n}") + 2)
                Assert-False ($browser -match ('(?m)^\t"' + [regex]::Escape($script:DefaultLocale) + '":')) `
                    "$module repeats the default locale's tables, which BrowserKernel already holds"
                foreach ($locale in $script:NonDefaultLocales) {
                    Assert-True ($browser -match ('(?m)^\t"' + [regex]::Escape($locale) + '":')) "$module has no browser tables for $locale"
                }
            }
            if ($expected.Domain) {
                # The service reads these instead; one per delivered locale.
                foreach ($locale in $script:NonDefaultLocales) {
                    $asset = Join-Path $script:RepoRoot "$module/internal/httpsrv/web/assets/$locale.$($expected.Domain).js"
                    Assert-True (Test-Path -LiteralPath $asset -PathType Leaf) "$module has no embedded catalog asset for $locale"
                }
            }
        }
    }
}

Describe 'the embed replaces a runtime in one step' {
    BeforeAll {
        $ast = [Management.Automation.Language.Parser]::ParseFile($script:EmbedTool, [ref]$null, [ref]$null)
        $definition = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Write-ReplacingFile' }, $true)
        if (-not $definition) { throw 'Write-ReplacingFile is absent from the embed tool.' }
        . ([scriptblock]::Create($definition.Extent.Text))
    }
    It 'leaves a reader of the old file the whole old file, and no temp file behind' -Skip:$IsWindows {
        $path = Join-Path $TestDrive 'runtime.js'
        [IO.File]::WriteAllText($path, ('old ' * 4096))
        [IO.File]::SetUnixFileMode($path, [IO.UnixFileMode]'UserRead, UserWrite, UserExecute, GroupRead, OtherRead')
        $reader = [IO.FileStream]::new($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
        try {
            Write-ReplacingFile -Path $path -Text 'new'
            $held = [IO.StreamReader]::new($reader).ReadToEnd()
        } finally { $reader.Dispose() }
        $held | Should -BeExactly ('old ' * 4096) -Because 'an in-place write would have truncated the file under the reader'
        [IO.File]::ReadAllText($path) | Should -BeExactly 'new'
        [IO.File]::GetUnixFileMode($path) | Should -Be ([IO.UnixFileMode]'UserRead, UserWrite, UserExecute, GroupRead, OtherRead')
        @(Get-ChildItem -LiteralPath $TestDrive -Filter 'runtime.js.*.tmp').Count | Should -Be 0
    }
}

Describe 'every runtime writes a value the same way' {

    It 'renders the shared fixture identically in PowerShell' {
        $findings = @()
        foreach ($case in $script:Fixture.cases) {
            $actual = Format-CatalogArgument -Value $case.value -Type $case.type -Locale $case.locale
            # Ordinal: a culture-aware compare ignores the bidi controls the
            # contract pins, so a missing or doubled isolate would pass.
            if (-not [string]::Equals($actual, [string]$case.expect, [StringComparison]::Ordinal)) {
                $findings += "$($case.name): PowerShell wrote '$actual', the contract says '$($case.expect)'"
            }
        }
        Assert-NoFinding $findings 'the PowerShell renderer disagrees with the shared formatting contract'
    }

    It 'renders the shared fixture identically without the engine formatters' {
        if (-not $script:Chrome) {
            Set-ItResult -Skipped -Because 'no Chrome or Chromium on this host to render with'
            return
        }

        # Take away the engine's own formatters and make toLocaleString answer
        # in the browser's locale whatever it is asked for. A kernel that leaned
        # on any of these would render whatever ICU tables that build happens to
        # carry, and the runtimes would disagree on the same value.
        $preamble = @'
(function () {
  try { delete window.Intl; } catch (e) { window.Intl = undefined; }
  try { delete String.prototype.normalize; } catch (e) {}
  Number.prototype.toLocaleString = function () { return String(this); };
  Date.prototype.toLocaleString = function () { return this.toString(); };
}());
'@

        $cases = ConvertTo-Json -InputObject @($script:Fixture.cases) -Depth 6
        $findings = @()

        foreach ($rel in $script:Runtimes) {
            $source = Join-Path $script:RepoRoot $rel
            $name = Split-Path -Leaf $source
            Copy-Item -LiteralPath $source -Destination (Join-Path $script:Sandbox $name) -Force

            $page = @"
<!doctype html><html lang="en-US"><head><meta charset="utf-8"><title>k</title>
<script>$preamble</script></head><body><pre id="out"></pre>
<script src="$name"></script>
<script>
(function () {
  var Y = window.YurunaI18n, cases = $cases, rows = [];
  if (!Y) { document.getElementById('out').textContent = 'NOKERNEL'; return; }
  for (var i = 0; i < cases.length; i++) {
    var c = cases[i];
    rows.push(c.name + '\t' + Y.formatArgument(c.value, c.type, c.locale));
  }
  document.getElementById('out').textContent = rows.join('\n');
}());
</script></body></html>
"@
            $pagePath = Join-Path $script:Sandbox "agree-$name.html"
            [IO.File]::WriteAllText($pagePath, $page)

            $m = Invoke-YurunaTestBrowserResult -Browser $script:Chrome -Path $pagePath
            if (-not $m.Success) {
                $findings += "$rel rendered no output at all, so its parse failed"
                continue
            }
            if ($m.Groups[1].Value.Trim() -eq 'NOKERNEL') {
                $findings += "$rel did not define the kernel when loaded as a page's only script"
                continue
            }
            $rendered = @{}
            # Out-String joins native output with the platform's line endings.
            foreach ($line in ($m.Groups[1].Value -split '\r?\n')) {
                $parts = $line -split "`t", 2
                if ($parts.Count -eq 2) {
                    # The DOM dump is HTML, so the text arrives entity-encoded.
                    $rendered[[Net.WebUtility]::HtmlDecode($parts[0].Trim())] = [Net.WebUtility]::HtmlDecode($parts[1])
                }
            }
            foreach ($case in $script:Fixture.cases) {
                if (-not $rendered.ContainsKey($case.name)) {
                    $findings += "${rel}: '$($case.name)' rendered nothing"
                    continue
                }
                if (-not [string]::Equals($rendered[$case.name], [string]$case.expect, [StringComparison]::Ordinal)) {
                    $findings += "${rel}: '$($case.name)' wrote '$($rendered[$case.name])', the contract says '$($case.expect)'"
                }
            }
        }
        Assert-NoFinding $findings 'a browser runtime disagrees with the shared formatting contract'
    }
}

Describe 'the kernel renders a page without the engine formatters' {

    It 'seals a pseudo context before its separately loaded catalog arrives' {
        if (-not $script:Chrome) {
            Set-ItResult -Skipped -Because 'no Chrome or Chromium on this host to render with'
            return
        }

        Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'framework/runner/extension/extension-sdk/webui/assets/yuruna.core.js') `
            -Destination (Join-Path $script:Sandbox 'late-runtime.js') -Force
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'framework/runner/status/qps-Ploc.status.js') `
            -Destination (Join-Path $script:Sandbox 'late-pseudo.js') -Force
        $page = @'
<!doctype html><html lang="qps-Ploc" dir="ltr" data-yuruna-requested-language="qps-Ploc" data-yuruna-locale-source="http"><head><meta charset="utf-8"><title>late</title></head>
<body><pre id="out">PENDING</pre>
<script src="late-runtime.js"></script>
<script>
window.beforePseudoAsset = {
  locale: window.YurunaI18n.context().resolvedTag,
  text: window.YurunaI18n.t('status.cycle_paused')
};
</script>
<script src="late-pseudo.js"></script>
<script>
(function () {
  var Y = window.YurunaI18n, after = Y.t('status.cycle_paused'), rows = [];
  rows.push('beforeLocale=' + window.beforePseudoAsset.locale);
  rows.push('beforeFallback=' + window.beforePseudoAsset.text);
  rows.push('afterPseudo=' + after);
  // Formatting data alone must not make a locale selectable. The tag is
  // synthetic so the check keeps testing that rule as locales are enabled.
  window.YurunaLocaleData['xx-XX'] = {group: ',', decimal: '.', groupSize: 3, plural: 'one-if-1', direction: 'ltr'};
  rows.push('unenabled=' + Y.resolve('xx-XX'));
  rows.push('enabled=' + Y.resolve('pt-BR'));
  document.getElementById('out').textContent = rows.join('\n');
}());
</script></body></html>
'@
        $path = Join-Path $script:Sandbox 'late-catalog.html'
        [IO.File]::WriteAllText($path, $page)
        $match = Invoke-YurunaTestBrowserResult -Browser $script:Chrome -Path $path
        Assert-True $match.Success 'the late-catalog page rendered no result'
        $text = [Net.WebUtility]::HtmlDecode($match.Groups[1].Value)
        Assert-True ($text.Contains('beforeLocale=qps-Ploc')) `
            'catalog script timing changed the server-owned page locale'
        Assert-True ($text.Contains('beforeFallback=Paused, waiting for resume.')) `
            'a not-yet-loaded pseudo table did not fall back to resident English'
        Assert-True ($text -match '(?m)^afterPseudo=\[' -and $text -notmatch '(?m)^afterPseudo=Paused,') `
            'the separately loaded pseudo table never became active'
        Assert-True ($text.Contains('unenabled=en-US')) `
            'a locale became selectable merely because localeData carries its formatting'
        Assert-True ($text.Contains('enabled=pt-BR')) `
            'a supported locale is not selectable'
    }

    It 'looks up, pluralizes and falls back with the engine formatters gone' {
        if (-not $script:Chrome) {
            Set-ItResult -Skipped -Because 'no Chrome or Chromium on this host to render with'
            return
        }

        $name = 'yuruna.common.js'
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'framework/runner/status/yuruna.common.js') `
            -Destination (Join-Path $script:Sandbox $name) -Force

        # The checks a page actually depends on: the resident table answers, a
        # count picks its form, an unsupported tag cannot select a catalog, and
        # a key nothing declares shows as itself rather than as blank text.
        $page = @"
<!doctype html><html lang="en-US" data-yuruna-requested-language="en-US" data-yuruna-locale-source="http"><head><meta charset="utf-8"><title>k</title>
<script>
(function () {
  try { delete window.Intl; } catch (e) { window.Intl = undefined; }
  try { delete String.prototype.normalize; } catch (e) {}
}());
</script></head><body><pre id="out"></pre>
<script src="$name"></script>
<script>
(function () {
  var Y = window.YurunaI18n, rows = [];
  function check(label, got, want) { rows.push((got === want ? 'OK' : 'FAIL') + '\t' + label + '\tgot=' + got + '\twant=' + want); }
  check('init reads the served lang', Y.init(document), 'en-US');
  check('a literal message', Y.t('status.cycle_paused'), 'Paused, waiting for resume.');
  check('one takes the singular', Y.t('status.host_online_count', {count: 1}), '1 host online.');
  check('four takes the plural', Y.t('status.host_online_count', {count: 4}), '4 hosts online.');
  check('zero is plural in English', Y.t('status.host_online_count', {count: 0}), '0 hosts online.');
  check('an argument is grouped', Y.t('status.host_online_count', {count: 1234567}), '1,234,567 hosts online.');
  check('a duration floors', Y.t('status.cycle_duration', {elapsed: 5400}), 'Duration: 1h 30m');
  check('external text is placed as given', Y.t('status.external_detail', {detail: 'Connection refused'}), 'The tool reported: Connection refused');
  check('a missing key shows as itself', Y.t('status.no_such_key'), 'status.no_such_key');
  check('a traversal cannot select a catalog', Y.resolve('../../etc'), 'en-US');
  check('an alias resolves to its enabled target', Y.resolve('pt'), 'pt-BR');
  window.YurunaLocaleData['xx-XX'] = {group: ',', decimal: '.', groupSize: 3, plural: 'one-if-1', direction: 'ltr'};
  check('formatting data alone is not selectable', Y.resolve('xx-XX'), 'en-US');
  check('case is not significant', Y.resolve('EN-us'), 'en-US');
  check('direction comes from the manifest', Y.direction(), 'ltr');
  var context = Y.context();
  check('context carries the request winner', context.requestedTag, 'en-US');
  check('context carries the server result', context.resolvedTag, 'en-US');
  check('context carries the selection source', context.source, 'http');
  check('context names the browser time policy', context.timeZone, 'local');
  check('context carries catalog version', context.catalogVersion.length > 0, true);
  check('context carries catalog hash', /^[0-9a-f]{64}$/.test(context.catalogHash), true);
  context.resolvedTag = 'qps-Ploc';
  check('context is immutable', context.resolvedTag, 'en-US');
  check('late locale changes are refused', Y.setLocale('qps-Ploc'), 'en-US');
  check('Intl really is gone', typeof window.Intl, 'undefined');
  document.getElementById('out').textContent = rows.join('\n');
}());
</script></body></html>
"@
        $pagePath = Join-Path $script:Sandbox 'no-formatters.html'
        [IO.File]::WriteAllText($pagePath, $page)

        $m = Invoke-YurunaTestBrowserResult -Browser $script:Chrome -Path $pagePath
        Assert-True $m.Success 'the page rendered nothing, so the runtime failed to parse'

        $findings = @()
        $seen = 0
        foreach ($line in ($m.Groups[1].Value -split "`n")) {
            $text = [Net.WebUtility]::HtmlDecode($line).Trim()
            if (-not $text) { continue }
            $seen++
            if ($text.StartsWith('FAIL')) { $findings += ($text -replace "`t", ' ') }
        }
        Assert-True ($seen -ge 22) "only $seen checks ran, so the page stopped partway"
        Assert-NoFinding $findings 'the kernel behaves differently once the engine formatters are gone'
    }
}

Describe 'Browser plural grammar' {
    It 'matches every pinned corpus PowerShell and Go read' {
        $output = & node (Join-Path $PSScriptRoot 'plurals.test.cjs') 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
        $fixtures = @(Get-ChildItem -LiteralPath (Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))) 'framework/localization/fixtures') -Filter '*-plurals.json')
        $fixtures.Count | Should -BeGreaterOrEqual 3
        foreach ($fixture in $fixtures) {
            $corpus = Get-Content -LiteralPath $fixture.FullName -Raw | ConvertFrom-Json
            ($output -join "`n") -match ('(?m)^' + [regex]::Escape($corpus.locale) + ' browser plural corpus: ' + $corpus.cases.Count + ' cases passed$') |
                Should -BeTrue -Because "the browser did not report the $($corpus.locale) corpus"
        }
    }
}
