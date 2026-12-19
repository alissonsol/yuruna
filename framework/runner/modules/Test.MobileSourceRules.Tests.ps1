<#PSScriptInfo
.VERSION 2026.12.18
.GUID 424025fc-72c7-4d6f-8266-32ee055a88e0
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test mobile responsive rtl touch css html pester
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
    Source-level rules that keep the web UIs usable on a phone, checked without
    a browser.
.DESCRIPTION
    The paint-based gate measures a desktop window and never evaluates a rule
    under (pointer: coarse), so a regression on a phone passes every other
    check. These read the page sources the browsers read: the viewport meta on
    every page, a mirrored side for every one-sided panel anchor, the 16px text
    pin under a coarse pointer, a measured footer height, 100dvh beside every
    100vh, every service table inside a scroll region, an identifier input a
    phone keyboard cannot capitalize, state colors drawn from tokens, a PDF
    preview embedded only where the browser has an inline viewer, a phone
    rule lifting every control a stylesheet sizes under the touch minimum, and
    the menu, footer, config, share and extension controls (including host
    update links) at that minimum on all screens.
#>

BeforeDiscovery {
    $root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    $serviceWeb = @('pool-control-service', 'download-agent-service', 'stash-service') |
        ForEach-Object { Join-Path $root "framework/runner/extension/$_/server/internal/httpsrv/web" }
    $script:PageCases = @(@(Get-ChildItem -LiteralPath (Join-Path $root 'framework/runner/status') -Filter '*.html' -File) +
        @($serviceWeb | ForEach-Object { Get-ChildItem -LiteralPath $_ -Filter '*.html' -File }) |
        ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } })
    $script:SheetCases = @(@((Join-Path $root 'framework/runner/status/yuruna.common.css')) + @($serviceWeb | ForEach-Object { Join-Path $_ 'assets/style.css' }) |
        ForEach-Object { @{ Name = ($_ -replace '^.*/test/', 'test/'); Path = $_ } })
    # The sheets behind the pages whose runtime draws Yuruna.explain's inline
    # forms: the host status pages and pool-control's hosts page.
    $script:ExplainSheetCases = @((Join-Path $root 'framework/runner/status/yuruna.common.css'), (Join-Path $root 'framework/runner/extension/pool-control-service/server/internal/httpsrv/web/assets/style.css') |
        ForEach-Object { @{ Name = ($_ -replace '^.*/test/', 'test/'); Path = $_ } })
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'Test.Assert.psm1') -DisableNameChecking
    $script:Root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    $script:ServiceWeb = @('pool-control-service', 'download-agent-service', 'stash-service') |
        ForEach-Object { Join-Path $script:Root "framework/runner/extension/$_/server/internal/httpsrv/web" }
    $script:Pages = @(Get-ChildItem -LiteralPath (Join-Path $script:Root 'framework/runner/status') -Filter '*.html' -File) +
        @($script:ServiceWeb | ForEach-Object { Get-ChildItem -LiteralPath $_ -Filter '*.html' -File })
    $script:ChromeSheets = @((Join-Path $script:Root 'framework/runner/status/yuruna.common.css')) +
        @($script:ServiceWeb | ForEach-Object { Join-Path $_ 'assets/style.css' })
    function Get-CssRule {
        param([string]$Css)
        $text = [regex]::Replace($Css, '(?s)/\*.*?\*/', '')
        return @([regex]::Matches($text, '([^{}]+)\{([^{}]*)\}') | ForEach-Object {
            [pscustomobject]@{ Selector = $_.Groups[1].Value.Trim(); Body = $_.Groups[2].Value }
        })
    }
    # Get-CssRule drops the @media a rule sits under, and the touch-floor rule
    # is about that: the same selector at the base and inside a phone block.
    # This walk keeps every enclosing at-rule prelude with the rule.
    function Get-CssRuleInMedia {
        param([string]$Css)
        $text = [regex]::Replace($Css, '(?s)/\*.*?\*/', '')
        $rules = [Collections.Generic.List[object]]::new()
        $open = [Collections.Generic.List[string]]::new()
        $start = 0
        for ($i = 0; $i -lt $text.Length; $i++) {
            $c = $text[$i]
            if ($c -eq ';') { $start = $i + 1; continue }
            if ($c -eq '}') { if ($open.Count -gt 0) { $open.RemoveAt($open.Count - 1) }; $start = $i + 1; continue }
            if ($c -ne '{') { continue }
            $prelude = $text.Substring($start, $i - $start).Trim()
            if ($prelude.StartsWith('@')) { $open.Add($prelude); $start = $i + 1; continue }
            $end = $text.IndexOf('}', $i)
            $rules.Add([pscustomobject]@{ Media = ($open -join ' '); Selector = $prelude; Body = $text.Substring($i + 1, $end - $i - 1) })
            $i = $end; $start = $i + 1
        }
        return $rules
    }
    function Get-CssDeclaration {
        param([string]$Body, [string]$Property)
        $found = [regex]::Matches($Body, '(?:^|;)\s*' + [regex]::Escape($Property) + '\s*:\s*([^;]+)')
        if ($found.Count -eq 0) { return $null }
        return $found[$found.Count - 1].Groups[1].Value.Trim()
    }
    # A literal length in CSS px, or $null for what a parser cannot resolve (a
    # token, calc(), auto). 1rem is 16px: no sheet here changes the root size.
    function Get-CssLengthPx {
        param([string]$Value)
        $m = [regex]::Match([string]$Value, '^(\d*\.?\d+)(px|rem|em)$')
        if (-not $m.Success) { return $null }
        if ($m.Groups[2].Value -eq 'px') { return [double]$m.Groups[1].Value }
        return 16 * [double]$m.Groups[1].Value
    }
    function Split-CssSelector {
        param([string]$Selector)
        return @($Selector -split ',' | ForEach-Object { ($_ -replace '\s+', ' ').Trim() })
    }
    function Get-TargetSizeFinding {
        param([string]$Css, [string[]]$Selectors, [string[]]$Overrides = @())
        $rules = Get-CssRuleInMedia -Css $Css
        # A compact variant can inherit the control's minimum or raise it.
        foreach ($selector in $Selectors + $Overrides) {
            $matching = @($rules | Where-Object { (Split-CssSelector $_.Selector) -contains $selector })
            foreach ($property in 'min-height', 'min-width') {
                $base = $false
                foreach ($rule in $matching) {
                    $value = Get-CssDeclaration -Body $rule.Body -Property $property
                    if (-not $value) { continue }
                    if (-not $rule.Media) { $base = $true }
                    if ($value -ne 'var(--touch-min)' -and (Get-CssLengthPx $value) -lt 44) {
                        "$($rule.Media) $selector sets $property to $value instead of at least 44px"
                    }
                }
                if ($selector -in $Selectors -and -not $base) {
                    "$selector has no $property outside media queries"
                }
            }
        }
    }
}

Describe 'Every page renders at the device width' {
    It 'declares the viewport on <Name>' -TestCases $script:PageCases {
        param($Name, $Path)
        $null = $Name
        [IO.File]::ReadAllText($Path) | Should -Match '<meta name="viewport" content="width=device-width'
    }
}

Describe 'Phone rules in the shared chrome' {
    It 'mirrors every one-sided panel anchor for right-to-left pages, pins text controls to 16px under a coarse pointer, and reserves the measured footer in <Name>' -TestCases $script:SheetCases {
        param($Name, $Path)
        $null = $Name
        $css = [IO.File]::ReadAllText($Path)
        foreach ($rule in (Get-CssRule -Css $css)) {
            if ($rule.Body -notmatch 'position:\s*absolute') { continue }
            $right = $rule.Body -match '(^|;|\s)right:\s*0'
            $left = $rule.Body -match '(^|;|\s)left:\s*0'
            if ($right -eq $left) { continue }
            $selector = ($rule.Selector -split '\n')[-1].Trim()
            $css.Contains('[dir="rtl"] ' + $selector + ' {') | Should -BeTrue -Because "$selector is anchored to one side only, which is off-screen in a right-to-left page"
        }
        $css | Should -Match '(?s)@media \(pointer: coarse\) \{[^@]*select, textarea[^{]*\{ font-size: 16px; \}' -Because 'iOS zooms into a smaller control on focus, at any width'
        $css | Should -Match 'var\(--footer-h,' -Because 'the fixed footer reserves its measured height'
    }
    It 'lifts every control sized under the touch minimum to the floor on phones in <Name>' -TestCases $script:SheetCases {
        param($Name, $Path)
        $null = $Name
        # See https://yuruna.link/42e220c4-0014
        $floorPx = 44
        $floorValue = '^(var\(--touch-min\)|44px|2\.75rem)$'
        $control = '(^|[\s>+~])(button|input|select|textarea|summary|a)(?![\w-])|\[role="(button|link)"\]'
        $rules = Get-CssRuleInMedia -Css ([IO.File]::ReadAllText($Path))
        foreach ($rule in @($rules | Where-Object { -not $_.Media })) {
            $minHeight = Get-CssDeclaration -Body $rule.Body -Property 'min-height'
            $sized = if ($null -ne $minHeight) { Get-CssLengthPx $minHeight } else { Get-CssLengthPx (Get-CssDeclaration -Body $rule.Body -Property 'height') }
            if ($null -eq $sized -or $sized -ge $floorPx) { continue }
            $compounds = Split-CssSelector $rule.Selector
            $acts = ((Get-CssDeclaration -Body $rule.Body -Property 'cursor') -eq 'pointer') -or
                [bool]@($compounds | Where-Object { $_ -match $control })
            if (-not $acts) { continue }
            foreach ($compound in $compounds) {
                foreach ($phone in @('max-width:\s*600px', 'any-pointer:\s*coarse')) {
                    $lifted = @($rules | Where-Object {
                        $_.Media -match $phone -and $_.Media -notmatch 'min-width' -and
                        (Split-CssSelector $_.Selector) -contains $compound -and
                        ((Get-CssDeclaration -Body $_.Body -Property 'min-height') -match $floorValue -or
                            (Get-CssDeclaration -Body $_.Body -Property 'height') -match $floorValue)
                    })
                    $lifted.Count | Should -BeGreaterThan 0 -Because "$compound is ${sized}px tall for a pointer device and no ($phone) rule lifts it to the ${floorPx}px touch minimum"
                }
            }
        }
    }
    It 'gives the explanation controls the touch minimum on phones in <Name>' -TestCases $script:ExplainSheetCases {
        param($Name, $Path)
        $null = $Name
        # Y.explain and Yuruna.explain turn a plain value into a span with a
        # button role (.explain-target) and put a "?" button (.explain-toggle)
        # beside a link. The rule above checks only a control a sheet sizes
        # under the floor, so a sheet that sizes neither passes it and leaves
        # the span as short as its text on a phone.
        $floorValue = '^(var\(--touch-min\)|44px|2\.75rem)$'
        $rules = Get-CssRuleInMedia -Css ([IO.File]::ReadAllText($Path))
        foreach ($selector in '.explain-target', '.explain-toggle') {
            $naming = @($rules | Where-Object { (Split-CssSelector $_.Selector) -contains $selector })
            foreach ($phone in @('max-width:\s*600px', 'pointer:\s*coarse')) {
                $applies = @($naming | Where-Object { -not $_.Media -or ($_.Media -match $phone -and $_.Media -notmatch 'min-width') })
                foreach ($property in 'min-height', 'min-width') {
                    @($applies | Where-Object { (Get-CssDeclaration -Body $_.Body -Property $property) -match $floorValue }).Count |
                        Should -BeGreaterThan 0 -Because "$selector needs a $property at the touch minimum where ($phone) holds"
                }
            }
        }
        # A span takes a min-height only with a display that has one.
        $displays = @($rules | Where-Object { (Split-CssSelector $_.Selector) -contains '.explain-target' } |
            ForEach-Object { Get-CssDeclaration -Body $_.Body -Property 'display' } | Where-Object { $_ })
        @($displays | Where-Object { $_ -match '^(inline-block|inline-flex|inline-grid|block|flex|grid)$' }).Count |
            Should -BeGreaterThan 0 -Because 'an inline span ignores min-height'
    }
    It 'keeps the menu and footer controls at least 44px in both dimensions on every screen in <Name>' -TestCases $script:SheetCases {
        param($Name, $Path)
        $null = $Name
        $css = [IO.File]::ReadAllText($Path)
        $css | Should -Match '--touch-min:\s*44px;'
        Assert-NoFinding @(Get-TargetSizeFinding -Css $css -Selectors '.menu-button', '.menu-panel a', 'textarea#footer-ip-list', '#footer-bar .linkish') $Path
    }
    It 'keeps the configuration and share controls at least 44px in both dimensions on every screen' {
        $config = [IO.File]::ReadAllText((Join-Path $script:Root 'framework/runner/status/config.html'))
        $share = [IO.File]::ReadAllText((Join-Path $script:Root 'framework/runner/status/share-cycle.html'))
        Assert-NoFinding @(Get-TargetSizeFinding -Css $config -Selectors '.tree-toggle', '.tree-input', '.tree-bool-switch', '.ydd', '.ydd-item') 'config.html'
        Assert-NoFinding @(Get-TargetSizeFinding -Css $share -Selectors '#share-steps a') 'share-cycle.html'
    }
    It 'keeps extension controls at least 44px in both dimensions on every screen' {
        foreach ($web in $script:ServiceWeb) {
            $css = [IO.File]::ReadAllText((Join-Path $web 'assets/style.css'))
            $selectors = @('button', 'input', 'select', 'textarea')
            if ($web -match 'pool-control-service') { $selectors += '.explain-target', '.explain-toggle' }
            if ($web -match 'stash-service') { $selectors += '.btn' }
            Assert-NoFinding @(Get-TargetSizeFinding -Css $css -Selectors $selectors -Overrides '.row > input',
                'th button.th-sort', 'th > button.sort', '.id-toggle', '.btn.compact', 'table.stashes th button.sort',
                'table.stashes th.pick input', 'table.stashes td.pick input', '.tab') $web
        }
    }
    It 'gives the host update links the touch minimum on every screen' {
        # Both are plain links the host-update flow adds: the host table's
        # per-host update link and the update page's Cancel beside its submit
        # button. The host table's link sits inline in a cell and needs a
        # display that takes a min-height; the Cancel is already a flex item
        # of .row, and its display keeps the label centered in the taller box.
        $displayReason = @{
            'a.host-update'      = 'a.host-update is an inline link in a table cell, and an inline box ignores min-height'
            '.row > a.secondary' = '.row > a.secondary needs a flex box to center its label in the taller box'
        }
        $sheet = Join-Path $script:Root 'framework/runner/extension/pool-control-service/server/internal/httpsrv/web/assets/style.css'
        $css = [IO.File]::ReadAllText($sheet)
        Assert-NoFinding @(Get-TargetSizeFinding -Css $css -Selectors 'a.host-update', '.row > a.secondary') $sheet
        $rules = @(Get-CssRuleInMedia -Css $css | Where-Object { -not $_.Media })
        foreach ($selector in 'a.host-update', '.row > a.secondary') {
            $naming = @($rules | Where-Object { (Split-CssSelector $_.Selector) -contains $selector })
            @($naming | Where-Object { (Get-CssDeclaration -Body $_.Body -Property 'display') -match '^(inline-block|inline-flex)$' }).Count |
                Should -BeGreaterThan 0 -Because $displayReason[$selector]
        }
        # The selectors above must still name what the pages render.
        $web = 'framework/runner/extension/pool-control-service/server/internal/httpsrv/web'
        [IO.File]::ReadAllText((Join-Path $script:Root "$web/assets/hosts.js")) | Should -Match "Y\.el\('a', \{ class: 'host-update'"
        [IO.File]::ReadAllText((Join-Path $script:Root "$web/hostupdate.html")) | Should -Match '(?s)<div class="row">\s*<button type="submit"[^\n]*\n\s*<a href="/hosts" class="secondary"'
    }
    It 'measures the footer in every page script' {
        foreach ($file in @('framework/runner/status/yuruna.common.js', 'framework/runner/extension/extension-sdk/webui/assets/yuruna.core.js')) {
            $src = [IO.File]::ReadAllText((Join-Path $script:Root $file))
            $src | Should -Match "setProperty\('--footer-h'" -Because "$file keeps the stylesheet's reserve equal to the footer"
            $src | Should -Match 'ResizeObserver'
        }
    }
}

Describe 'Viewport heights and scroll regions' {
    It 'pairs every 100vh with 100dvh' {
        foreach ($file in @($script:Pages.FullName) + @($script:ChromeSheets)) {
            $text = [IO.File]::ReadAllText($file)
            foreach ($rule in (Get-CssRule -Css $text)) {
                if ($rule.Body -match '\b100vh\b') {
                    $rule.Body | Should -Match '\b100dvh\b' -Because "$(Split-Path -Leaf $file) sizes $($rule.Selector) by the large viewport, which hides the bottom of the page under the iOS toolbar"
                }
            }
        }
    }
    It 'puts every service table inside a scroll region' {
        foreach ($dir in $script:ServiceWeb) {
            foreach ($page in (Get-ChildItem -LiteralPath $dir -Filter '*.html' -File)) {
                $lines = [IO.File]::ReadAllLines($page.FullName)
                for ($i = 0; $i -lt $lines.Count; $i++) {
                    if ($lines[$i] -notmatch '<table[\s>]') { continue }
                    $here = $lines[$i].Contains('class="table-wrap"')
                    $before = ($i -gt 0) -and $lines[$i - 1].Contains('class="table-wrap"')
                    ($here -or $before) | Should -BeTrue -Because "$($page.Name):$($i + 1) would scroll the whole page on a phone"
                }
            }
        }
    }
    It 'keeps the config action bar on screen by pinning the body to the viewport' {
        [IO.File]::ReadAllText((Join-Path $script:Root 'framework/runner/status/config.html')) | Should -Match 'body \{ height: 100vh; height: 100dvh;'
    }
}

Describe 'Inputs and state colors' {
    It 'keeps a phone keyboard from capitalizing the pool id' {
        $page = [IO.File]::ReadAllText((Join-Path $script:Root 'framework/runner/extension/pool-control-service/server/internal/httpsrv/web/pools.html'))
        $field = [regex]::Match($page, '<input id="new-poolid"[^>]*>').Value
        $field | Should -Match 'autocapitalize="none"'
        $field | Should -Match 'pattern="\[a-z0-9\]\[a-z0-9-\]\{0,62\}"'
        [IO.File]::ReadAllText((Join-Path $script:Root 'framework/runner/extension/pool-control-service/server/internal/httpsrv/web/assets/pools.js')) |
            Should -Match "getElementById\('new-poolid'\)\.value\.trim\(\)\.toLowerCase\(\)"
        [IO.File]::ReadAllText((Join-Path $script:Root 'operate/pool/New-Pool.ps1')) | Should -Match '\$PoolID -cnotmatch'
    }
    It 'draws status markup colors from tokens, not fixed values' {
        $src = [IO.File]::ReadAllText((Join-Path $script:Root 'framework/runner/status/yuruna.common.js'))
        $src | Should -Not -Match 'style="[^"]*(color|background):\s*#[0-9a-fA-F]{3,6}'
        $css = [IO.File]::ReadAllText((Join-Path $script:Root 'framework/runner/status/yuruna.common.css'))
        $css | Should -Match '\.badge\.quarantined \{ background: var\(--warn-bg\); color: var\(--warn-fg\); \}'
    }
    It 'embeds a PDF preview only where the browser has an inline viewer' {
        $stash = Get-Content -LiteralPath (Join-Path $script:Root 'framework/runner/extension/stash-service/server/internal/httpsrv/web/assets/stash.js') -Raw
        $case = [regex]::Match($stash, "(?s)case 'pdf':(.*?)(?=case ')").Groups[1].Value
        $case | Should -Match "(?s)navigator\.pdfViewerEnabled !== false\)\s*\{\s*Y\.append\(wrap, Y\.el\('embed'" -Because 'an empty embed pushes the open link below the fold on a phone'
        $case | Should -Match "Y\.el\('a', \{ href: raw" -Because 'the open link is always offered'
    }

    It 'outlines the unlock field with the control edge, not the divider' {
        $css = [IO.File]::ReadAllText((Join-Path $script:Root 'framework/runner/extension/pool-control-service/server/internal/httpsrv/web/assets/style.css'))
        $css | Should -Match '(?s)\.unlock-overlay \.login input \{[^}]*border: 1px solid var\(--control-edge\)'
    }
}
