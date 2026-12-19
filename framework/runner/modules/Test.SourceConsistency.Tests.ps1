<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42e220c4-9472-4e35-bf37-59a7e003196b
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test consistency host guest seed pester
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
    Verify shared host, guest, and seed contracts without creating a VM.
.DESCRIPTION
    See https://yuruna.link/42e220c4-000a for family boundaries and exceptions.
#>

if (-not (Get-Command -Name Describe -ErrorAction SilentlyContinue)) {
    Write-Error "Run this suite with Invoke-Pester -Path '$PSCommandPath'."
    exit 1
}

BeforeAll {
    $script:RepoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    $script:ProjectRoot = Join-Path (Split-Path -Parent $script:RepoRoot) 'yuruna-project'
    $script:LinkRoot = Join-Path (Split-Path -Parent $script:RepoRoot) 'yuruna.link'
    $script:AmisadRoot = Join-Path (Split-Path -Parent $script:RepoRoot) 'amisad.dev'
    if (-not (Test-Path -LiteralPath $script:AmisadRoot -PathType Container)) {
        $script:AmisadRoot = Join-Path (Split-Path -Parent $script:RepoRoot) 'alius-git/amisad.dev'
    }
    $script:SeedRoot = Join-Path $script:RepoRoot 'framework/host/vmconfig'
    # SQL comments open with `--` and CSS comments with `/* */`, so the `#` and
    # `//` patterns elsewhere in this file never see them. A line that starts
    # a dash or equals run followed by whitespace, or ends with one, is a
    # decorative rule or title, and so is a bare rule that closes a comment;
    # the native REGION form is the replacement. A CSS custom property such as
    # `--fg-header` is not a rule, because no whitespace follows its dashes.
    $script:SqlCssDividerPattern = '(?m)^[ \t]*(?:--[ \t]*-{4,}[ \t]*$|--[ \t]+--+[ \t]+(?!REGION:)\S|--[ \t]+(?!REGION:)[^\r\n]*[ \t]-{5,}[ \t]*$|/\*[ \t]*(?:-{2,}|={2,})(?=[ \t]|$)|/\*[^\r\n]*[ \t](?:-{5,}|={5,})[ \t]*\*/|(?:-{5,}|={5,})[ \t]*\*/)'
    $script:SqlCssRegionBlankPattern = '(?m)^[ \t]*(?:--[ \t]+---[ \t]+REGION:[^\r\n]*|/\*[ \t]*REGION:[^\r\n]*)\r?\n[ \t]*\r?\n'
    Import-Module (Join-Path $script:RepoRoot 'framework/automation/Yuruna.CloudInitTemplate.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'framework/automation/Yuruna.GuestSeed.psm1') -Force
    # Aligned copies keep their own identities; the comparisons mask them the
    # way the metadata gate reads them.
    Import-Module (Join-Path $script:RepoRoot 'framework/tools/Source.Identity.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.DriverSource.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.ServiceStartSource.psm1') -Force -DisableNameChecking
    Import-Module powershell-yaml

    # The parity tests that call this read a sibling checkout itself. A
    # workspace without it has nothing to compare, and that has to fail:
    # skipped, files nobody read would count as aligned.
    function Confirm-SiblingCheckout {
        param([Parameter(Mandatory)][string]$Path)
        $Path | Should -Exist -Because "the $(Split-Path -Leaf $Path) checkout has to sit beside the framework checkout; clone it there and run this suite again"
    }

    function Resolve-ConsistencyWorkflowPath {
        param([string]$Path)
        $text = [IO.File]::ReadAllText($Path)
        if ($text.Contains('modules/New-UbuntuServerVM.ps1')) { return Join-Path (Split-Path (Split-Path $Path -Parent) -Parent) 'modules/New-UbuntuServerVM.ps1' }
        if ($text.Contains("'Stop-ExtensionService.ps1'")) { return Join-Path (Split-Path $Path -Parent) 'Stop-ExtensionService.ps1' }
        return $Path
    }

    # A start that forwards to the shared extension-service start reads as what
    # it runs: the shared pipeline with that service's readiness part in place.
    function Get-ConsistencyWorkflowSource {
        param([string]$Path)
        if ([IO.File]::ReadAllText($Path).Contains("'Start-ExtensionService.ps1'")) { return Get-YurunaServiceStartText -Path $Path }
        return [IO.File]::ReadAllText((Resolve-ConsistencyWorkflowPath $Path))
    }

    function Get-NormalizedSource {
        param([string]$Path)
        Hide-SourceIdentity -Text ((Get-Content -LiteralPath $Path -Raw) -replace '\r\n', "`n" -replace
            'ubuntu\.server\.(24|26)', 'ubuntu.server.VERSION')
    }

    function Get-NormalizedUbuntuSequence {
        param([string]$Path, [int]$VersionTimeout = 0, [int]$TimeoutIndent = 0, [switch]$AsObject)
        $text = Get-NormalizedSource -Path $Path
        $text = $text -replace '(?m)^sequenceRevision: .+$', 'sequenceRevision: REVISION'
        $text = $text -replace 'Ubuntu Server (?:24|26)\.04', 'Ubuntu Server VERSION'
        $text = $text -replace 'Ubuntu (?:24|26)', 'Ubuntu VERSION'
        $text = $text -replace '(yu(?:user|website|host))(?:24|26)', '${1}VERSION'
        $text = $text -replace 'ubuntu(?:24|26)', 'ubuntuVERSION'
        $text = $text -replace 'ubuntu-server-(?:24|26)-04-kubernetes-baseline-snapshot', 'ubuntu-server-VERSION-kubernetes-baseline-snapshot'
        if ($VersionTimeout -gt 0) {
            $indent = ' ' * $TimeoutIndent
            $text = $text -replace ('(?m)^(' + [regex]::Escape($indent) + 'timeoutSeconds: )' + $VersionTimeout + '$'), '${1}VERSION_TIMEOUT'
        }
        $document = ConvertFrom-Yaml $text -Ordered
        $structure = Copy-SequenceExecutionStructure -Node $document -SequenceRoot
        if ($AsObject) { return $structure }
        return ($structure | ConvertTo-Json -Depth 100 -Compress)
    }

    function Copy-SequenceExecutionStructure {
        param($Node, [switch]$SequenceRoot, [switch]$Step)
        if ($Node -is [Collections.IDictionary]) {
            $copy = [ordered]@{}
            foreach ($key in $Node.Keys) {
                # Descriptions belong to the sequence/step presentation layer.
                # A same-named key inside args or variables remains execution data.
                if (($SequenceRoot -or $Step) -and
                    $key -in @('description', 'descriptionLocalized')) { continue }
                $isStepList = ($SequenceRoot -and $key -in @('component', 'workload', 'steps')) -or
                    ($Step -and $key -in @('steps', 'stepsAfterVMRestart'))
                $copy[$key] = Copy-SequenceExecutionStructure -Node $Node[$key] -Step:$isStepList
            }
            return $copy
        }
        if ($Node -is [Collections.IEnumerable] -and $Node -isnot [string]) {
            $items = [Collections.Generic.List[object]]::new()
            foreach ($item in $Node) { $items.Add((Copy-SequenceExecutionStructure -Node $item -Step:$Step)) }
            return ,($items.ToArray())
        }
        return $Node
    }

    # --- REGION: Test-ConsistencySourcePath
    function Test-ConsistencySourcePath {
        <#
        .SYNOPSIS
            Include maintained source formats without enrolling generated runtime trees.
        #>
        param([Parameter(Mandatory)][string]$Path)
        $relative = $Path -replace '\\', '/'
        if ($relative -match '(^|/)(?:\.test-results|bin|obj|node_modules|vendor|runtime)(/|$)') { return $false }
        $leaf = [IO.Path]::GetFileName($relative)
        $extensions = @('.ps1', '.psm1', '.psd1', '.sh', '.bash', '.yml', '.yaml',
            '.user-data', '.xml', '.go', '.js', '.cjs', '.mjs', '.ts', '.tsx', '.jsx',
            '.cs', '.py', '.html', '.css', '.service', '.timer', '.cmd', '.plist',
            '.template', '.network-config', '.meta-data', '.ini', '.cfg', '.tf', '.tfvars', '.toml', '.sql')
        return [IO.Path]::GetExtension($leaf) -in $extensions -or
            $leaf -in @('Dockerfile', '.gitattributes', '.gitignore') -or
            $leaf.StartsWith('Dockerfile.', [StringComparison]::OrdinalIgnoreCase) -or
            $relative -match '(^|/)tools/githooks/[^/]+$'
    }

    function Get-ConsistencySourceFile {
        if (Get-Variable -Name ConsistencySourceFiles -Scope Script -ErrorAction SilentlyContinue) { return $script:ConsistencySourceFiles }
        $roots = @($script:RepoRoot, $script:ProjectRoot, $script:LinkRoot, $script:AmisadRoot |
            Where-Object { Test-Path -LiteralPath $_ -PathType Container })
        $script:ConsistencySourceFiles = @(foreach ($root in $roots) {
            $paths = @(& git -C $root ls-files --cached --others --exclude-standard)
            if ($LASTEXITCODE -ne 0) { throw "Could not inventory consistency sources in $root." }
            foreach ($relative in $paths | Sort-Object -Unique) {
                $path = Join-Path $root $relative
                if (-not (Test-ConsistencySourcePath -Path $relative) -or
                    -not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
                Get-Item -LiteralPath $path -Force
            }
        })
        return $script:ConsistencySourceFiles
    }

    function Get-ConsistencySourceText {
        param([string]$Path)
        if (-not (Get-Variable -Name ConsistencySourceText -Scope Script -ErrorAction SilentlyContinue)) { $script:ConsistencySourceText = @{} }
        if (-not $script:ConsistencySourceText.ContainsKey($Path)) { $script:ConsistencySourceText[$Path] = [IO.File]::ReadAllText($Path) }
        return $script:ConsistencySourceText[$Path]
    }

    function Get-SequenceRegionFinding {
        param([Parameter(Mandatory)][string]$Text)
        $lines = $Text -split '\r?\n'
        $allowed = @('guestPrerequisites', 'component', 'workload')
        for ($index = 0; $index -lt $lines.Count; $index++) {
            $line = $lines[$index]
            if ($line -match '^(?<indent>[ \t]*)# --- REGION: (?<name>[^\r\n]+)$') {
                $name = $Matches.name
                if ($Matches.indent -or $allowed -cnotcontains $name) {
                    "line $($index + 1): invalid sequence region '$name'"
                    continue
                }
                $next = $index + 1
                while ($next -lt $lines.Count -and $lines[$next] -match '^#(?! --- REGION:)(?:[ \t]|$)') { $next++ }
                if ($next -ge $lines.Count -or $lines[$next] -cnotmatch ('^' + $name + ':(?:[ \t].*)?$')) {
                    "line $($index + 1): '$name' must introduce '${name}:' without a blank line"
                }
            } elseif ($line -cmatch '^(guestPrerequisites|component|workload):(?:[ \t].*)?$') {
                $name = $Matches[1]
                $previous = $index - 1
                while ($previous -ge 0 -and $lines[$previous] -match '^#(?! --- REGION:)(?:[ \t]|$)') { $previous-- }
                if ($previous -lt 0 -or $lines[$previous] -cne "# --- REGION: $name") {
                    "line $($index + 1): '${name}:' requires its canonical REGION"
                }
            }
        }
    }

    function Get-DocumentationRegionViolation {
        param([Parameter(Mandatory)][string]$Text)
        $pattern = '(?m)^[ \t]*(?:#|//|--|<!--|/\*)[ \t]*(?:---[ \t]+)?REGION:[ \t]*(?<target>https?://[^\r\n]+?)[ \t]*(?:-->|\*/)?[ \t]*$'
        foreach ($match in [regex]::Matches($Text, $pattern)) {
            if ($match.Groups['target'].Value -cnotmatch '^https://yuruna\.link/42[0-9a-f]{6}-[0-9a-f]{4}$') {
                $match
            }
        }
    }

    function Get-StructuralRegionMatch {
        param([Parameter(Mandatory)][string]$Text, [ValidateSet('Yaml', 'Ini', 'Html', 'Xml')][string]$Kind)
        $patterns = @{
            Yaml = @'
(?m)^(?<indent>[ \t]*)# --- REGION: (?<name>[^\r\n]+)\r?\n(?:[ \t]*#(?![ \t]*---[ \t]+REGION:)[^\r\n]*\r?\n)*\k<indent>(?<key>'(?:[^'\r\n]|'')*'|"(?:[^"\\\r\n]|\\[^\r\n])*"|[A-Za-z0-9_.-]+)[ \t]*:
'@
            Ini = @'
(?m)^(?<indent>[ \t]*)# --- REGION: (?<name>[^\r\n]+)\r?\n(?:[ \t]*[#;](?![ \t]*---[ \t]+REGION:)[^\r\n]*\r?\n)*\k<indent>(?<marker>\[[A-Za-z][A-Za-z0-9_. -]*\])[ \t]*\r?$
'@
            Html = @'
(?m)^[ \t]*<!--[ \t]*REGION:[ \t]*(?<name>[^\r\n]*?)[ \t]*-->\r?\n(?:[ \t]*<!--(?![ \t]*REGION:)[^\r\n]*-->[ \t]*\r?\n)*[ \t]*<(?<marker>[A-Za-z][A-Za-z0-9:-]*)\b
'@
            Xml = @'
(?m)^[ \t]*<!--[ \t]*REGION:[ \t]*(?<name>[^\r\n]*?)[ \t]*-->\r?\n(?:[ \t]*<!--(?![ \t]*REGION:)[^\r\n]*-->[ \t]*\r?\n)*[ \t]*(?:<key>(?<marker>[^<]+)</key>|<(?<marker>[A-Za-z][A-Za-z0-9_.:-]*)\b)
'@
        }
        foreach ($match in [regex]::Matches($Text, $patterns[$Kind])) {
            $marker = $match.Groups['marker'].Value
            if ($Kind -eq 'Yaml') {
                $key = $match.Groups['key'].Value
                if ($key.StartsWith("'") -or $key.StartsWith('"')) {
                    $document = ConvertFrom-Yaml ($key + ': null') -Ordered
                    $marker = [string]@($document.Keys)[0]
                } else { $marker = $key }
            }
            [pscustomobject]@{ Name = $match.Groups['name'].Value; Marker = $marker; Match = $match }
        }
    }

    function Get-DuplicateDocumentationAnchorFinding {
        param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
        $visible = [Collections.Generic.List[string]]::new()
        $fenceCharacter = ''
        $fenceLength = 0
        foreach ($line in $Text -split '\r?\n') {
            if ($fenceCharacter) {
                $closing = '^ {0,3}' + [regex]::Escape($fenceCharacter) + '{' + $fenceLength + ',}[ \t]*$'
                if ($line -match $closing) { $fenceCharacter = '' }
                $visible.Add('')
                continue
            }
            $fence = [regex]::Match($line, '^ {0,3}(`{3,}|~{3,})(.*)$')
            if ($fence.Success -and -not ($fence.Groups[1].Value[0] -eq '`' -and
                    $fence.Groups[2].Value.Contains('`'))) {
                $fenceCharacter = [string]$fence.Groups[1].Value[0]
                $fenceLength = $fence.Groups[1].Length
                $visible.Add('')
                continue
            }
            $visible.Add($line)
        }
        $body = $visible -join "`n"
        # Examples and comments do not publish IDs; keep newlines for locations.
        $body = [regex]::Replace($body, '(?s)<!--.*?-->', {
            param($match)
            [regex]::Replace($match.Value, '[^\n]', ' ')
        })
        $body = [regex]::Replace($body, '(?<ticks>`+)(?!`)[^\n]*?\k<ticks>(?!`)', {
            param($match)
            ' ' * $match.Length
        })
        $htmlPattern = @'
(?i:<[a-z][a-z0-9:-]*\b(?:[^"'<>]|"[^"]*"|'[^']*')*?\s+id\s*=\s*)(?:"(?<id>[^"]+)"|'(?<id>[^']+)'|(?<id>[^\s"'=<>`]+))
'@
        $markdownPattern = '(?m)^ {0,3}#{1,6}[ \t]+[^\n]*?\{[ \t]*#(?<id>[^\s{}]+)(?:[ \t]+[^{}\n]*)?\}[ \t]*(?:#+[ \t]*)?$'
        $anchors = @(
            foreach ($match in [regex]::Matches($body, $htmlPattern)) {
                [pscustomobject]@{ Index = $match.Index; Id = [Net.WebUtility]::HtmlDecode($match.Groups['id'].Value) }
            }
            foreach ($match in [regex]::Matches($body, $markdownPattern)) {
                [pscustomobject]@{ Index = $match.Index; Id = $match.Groups['id'].Value }
            }
        )
        $firstLine = [Collections.Generic.Dictionary[string, int]]::new([StringComparer]::Ordinal)
        foreach ($anchor in $anchors | Sort-Object Index) {
            $lineNumber = 1 + [regex]::Matches($body.Substring(0, $anchor.Index), "`n").Count
            if ($firstLine.ContainsKey($anchor.Id)) {
                [pscustomobject]@{ Id = $anchor.Id; FirstLine = $firstLine[$anchor.Id]; Line = $lineNumber }
            } else { $firstLine.Add($anchor.Id, $lineNumber) }
        }
    }

    function Format-SourceMatch {
        param([IO.FileInfo]$File, [string]$Text, [Text.RegularExpressions.Match]$Match)
        $line = 1 + [regex]::Matches($Text.Substring(0, $Match.Index), "`n").Count
        $root = if ($File.FullName.StartsWith($script:ProjectRoot, [StringComparison]::Ordinal)) {
            $script:ProjectRoot
        } elseif ($File.FullName.StartsWith($script:LinkRoot, [StringComparison]::Ordinal)) {
            $script:LinkRoot
        } elseif ($File.FullName.StartsWith($script:AmisadRoot, [StringComparison]::Ordinal)) {
            $script:AmisadRoot
        } else {
            $script:RepoRoot
        }
        return "$(Split-Path -Leaf $root):$($File.FullName.Substring($root.Length + 1)):$line"
    }
}

Describe 'Ubuntu installer parity' {
    It 'keeps the shared <Workload> installer identical across Ubuntu releases' -TestCases @(
        @{ Workload = 'update' }, @{ Workload = 'code' }, @{ Workload = 'k8s' },
        @{ Workload = 'n8n' }, @{ Workload = 'openclaw' }, @{ Workload = 'postgresql' }
    ) {
        param($Workload)
        $first = Get-NormalizedSource (Join-Path $script:RepoRoot "framework/guest/ubuntu.server.24/ubuntu.server.24.$Workload.sh")
        $second = Get-NormalizedSource (Join-Path $script:RepoRoot "framework/guest/ubuntu.server.26/ubuntu.server.26.$Workload.sh")
        $second | Should -BeExactly $first
        $shared = Join-Path $script:RepoRoot "framework/guest/shared/ubuntu.$Workload.sh"
        $digest = (Get-FileHash -LiteralPath $shared -Algorithm SHA256).Hash.ToLowerInvariant()
        foreach ($release in '24', '26') {
            $entrypoint = Get-Content (Join-Path $script:RepoRoot "framework/guest/ubuntu.server.$release/ubuntu.server.$release.$Workload.sh") -Raw
            $entrypoint | Should -Match ([regex]::Escape('workload_script="framework/guest/shared/ubuntu.' + $Workload + '.sh"'))
            $entrypoint | Should -Match ([regex]::Escape('expected="' + $digest + '"'))
        }
        if ($Workload -eq 'k8s') {
            (Get-Content $shared -Raw) | Should -Not -Match '(?m)^[ \t]*build-essential(?:[ \t\\]|$)'
        }
    }
}

Describe 'Host installer phase parity' {
    It 'keeps the shared bootstrap phases in order' {
        $phases = @('Installation log', 'Machine-readable installation result', 'Preserve checkout state', 'Clone / update the repo')
        foreach ($installer in 'macos.utm.sh', 'ubuntu.kvm.sh', 'Install-YurunaHyperVHost.ps1') {
            $source = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot "install/$installer")
            $observed = @([regex]::Matches($source, '(?m)^# --- REGION: ([^\r\n]+)') | ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -cin $phases })
            ($observed -join '|') | Should -BeExactly ($phases -join '|') -Because $installer
        }
    }
}

Describe 'Guest updater parity' {
    BeforeAll { Import-Module (Join-Path $PSScriptRoot 'Test.Assert.psm1') -DisableNameChecking }

    It 'keeps the shared guest update phases in order for <Path>' -ForEach @(
        @{ Path = 'shared/ubuntu.update.sh' }
        @{ Path = 'amazon.linux.2023/amazon.linux.2023.update.sh' }
        @{ Path = 'macos.26/macos.26.update.sh' }
        @{ Path = 'windows.11/Update-WindowsGuest.ps1' }
    ) {
        $phases = @('Detect architecture', 'Ensure PowerShell is installed', 'Install powershell-yaml module',
            'Early yuruna framework extraction', 'Disable services that may suspend the machine',
            'Update system packages', 'Ensure Git is installed', 'Resolve framework and project URLs',
            'Use seeded repository URLs', 'Keep git non-interactive', 'Materialize the yuruna framework and project repos',
            'Fetch the framework', 'Fetch the project', 'Completion')
        $text = Get-ConsistencySourceText -Path (Join-Path $script:RepoRoot "framework/guest/$Path")
        $regions = [regex]::Matches($text, '(?m)^# --- REGION: ([^\r\n]+)') |
            ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -in $phases }
        ($regions -join '|') | Should -BeExactly ($phases -join '|')
    }

    It 'keeps the standalone Linux network waits aligned with the installed helper' {
        $library = Get-ConsistencyWorkflowSource -Path (Join-Path $script:RepoRoot 'framework/automation/yuruna-retry.sh')
        $helper = Get-YurunaTestShellFunction -Text $library -Name 'yuruna_wait_network'
        $body = $helper.Replace("`r`n", "`n") -replace '\A[^\n]+\n', '' -replace '\n\}\z', ''

        foreach ($path in 'framework/guest/shared/ubuntu.update.sh', 'framework/guest/amazon.linux.2023/amazon.linux.2023.update.sh') {
            $source = Get-ConsistencyWorkflowSource -Path (Join-Path $script:RepoRoot $path)
            $wait = [regex]::Match($source, '(?ms)^# --- REGION: Wait for network convergence\r?\n.*?^# --- REGION: Completion\r?\n')
            $wait.Success | Should -BeTrue -Because "$path names the same terminal phases"
            $wait.Value.Replace("`r`n", "`n").Contains("`nelse`n$body`nfi`n") | Should -BeTrue `
                -Because "$path runs the same network wait when the installed helper is unavailable"
        }
    }
}

Describe 'Ubuntu test-sequence parity' {
    It 'keeps the <Flow> structure aligned across Ubuntu releases' -TestCases @(
        @{ Flow = 'GUI workload'; Path24 = 'workload.guest.ubuntu.server.24.yml'; Path26 = 'workload.guest.ubuntu.server.26.yml'; Timeout24 = 1800; Timeout26 = 3000; TimeoutIndent = 4 },
        @{ Flow = 'SSH workload'; Path24 = 'workload.guest.ubuntu.server.24.ssh.yml'; Path26 = 'workload.guest.ubuntu.server.26.ssh.yml'; Timeout24 = 1800; Timeout26 = 3000; TimeoutIndent = 4 }
    ) {
        param($Flow, $Path24, $Path26, $Timeout24, $Timeout26, $TimeoutIndent)
        $null = $Flow
        $dir = Join-Path $script:RepoRoot 'framework/runner/sequences'
        # Install budgets differ by release; execution fields otherwise agree.
        $first = Get-NormalizedUbuntuSequence -Path (Join-Path $dir $Path24) -VersionTimeout $Timeout24 -TimeoutIndent $TimeoutIndent
        $second = Get-NormalizedUbuntuSequence -Path (Join-Path $dir $Path26) -VersionTimeout $Timeout26 -TimeoutIndent $TimeoutIndent
        $second | Should -BeExactly $first
    }

    It 'keeps <Flow> start steps aligned around the explicit power transition' -TestCases @(
        @{ Flow = 'GUI'; Suffix = '' },
        @{ Flow = 'SSH'; Suffix = '.ssh' }
    ) {
        param($Flow, $Suffix)
        $dir = Join-Path $script:RepoRoot 'framework/runner/sequences'
        $first = Get-NormalizedUbuntuSequence -Path (Join-Path $dir "start.guest.ubuntu.server.24$Suffix.yml") -AsObject
        $second = Get-NormalizedUbuntuSequence -Path (Join-Path $dir "start.guest.ubuntu.server.26$Suffix.yml") -AsObject
        # Ubuntu 26 alone changes processor count and needs advisory evidence
        # on both sides of that transition; preserve parity of workload steps.
        $clockSteps = @($second.workload | Where-Object action -EQ 'saveGuestClockSnapshot')
        $clockSteps.Count | Should -Be 2
        ($clockSteps.phase -join ',') | Should -BeExactly 'before-cpu-restart,after-cpu-restart'
        $beforeIndex = if ($Flow -eq 'GUI') { 2 } else { 1 }
        $second.workload[$beforeIndex].action | Should -BeExactly 'saveGuestClockSnapshot'
        $second.workload[-1].action | Should -BeExactly 'saveGuestClockSnapshot'
        $second['workload'] = @($second.workload | Where-Object action -NE 'saveGuestClockSnapshot')
        $start = [ordered]@{ action = 'startVM'; arm64HyperVProcessorCount = 2; timeoutSeconds = 180 }
        if ($Flow -eq 'GUI') {
            $second.component[0].action | Should -BeExactly 'retry'
            $second.component[0].restartVMBeforeRetry | Should -BeExactly 'arm64HyperVInstallerBoot'
            $second.component[0].maxAttempts | Should -Be 2
            $second.component[0].steps.Count | Should -Be 1
            # The boot-stall wrapper retains the same prompt and timeout on
            # every provider; only native ARM64 Hyper-V can make a second attempt.
            $second.component[0] = $second.component[0].steps[0]
            $first.component[1].steps[2].action | Should -BeExactly 'waitForTextWithNudge'
            $second.component[1].steps[2].action | Should -BeExactly 'waitForTextWithNudge'
            $first.component[1].restartVMBeforeRetry | Should -BeExactly 'coldPowerCycle'
            $second.component[1].restartVMBeforeRetry | Should -BeExactly 'coldPowerCycle'
            $first.workload[-1].restartVMBeforeRetry | Should -BeExactly 'coldPowerCycle'
            $second.workload[-1].restartVMBeforeRetry | Should -BeExactly 'coldPowerCycle'
            $first.component[1].steps[2].timeoutSeconds | Should -Be 1800
            $second.component[1].steps[2].timeoutSeconds | Should -Be 2400
            $second.component[1].steps[2]['timeoutSeconds'] = 1800
            $first.workload.Count | Should -Be 5
            $second.workload.Count | Should -Be 6
            ($first.workload[2] | ConvertTo-Json -Compress) | Should -BeExactly ([ordered]@{ action = 'typeTextAndPressEnter'; text = 'clear; sudo reboot now' } | ConvertTo-Json -Compress)
            ($second.workload[2] | ConvertTo-Json -Compress) | Should -BeExactly ([ordered]@{ action = 'stopVM'; timeoutSeconds = 120; forceOnTimeout = $true; frameIntervalSeconds = 30 } | ConvertTo-Json -Compress)
            ($second.workload[3] | ConvertTo-Json -Compress) | Should -BeExactly ($start | ConvertTo-Json -Compress)
            $second['workload'] = @($second.workload[0], $second.workload[1], $first.workload[2], $second.workload[4], $second.workload[5])
        } else {
            $first.workload.Count | Should -Be 2
            $second.workload.Count | Should -Be 4
            ($first.workload[1] | ConvertTo-Json -Compress) | Should -BeExactly ([ordered]@{ action = 'sshExec'; command = 'sudo reboot now && while :; do sleep 1; done'; timeoutSeconds = 60; allowFailure = $true } | ConvertTo-Json -Compress)
            ($second.workload[1] | ConvertTo-Json -Compress) | Should -BeExactly ([ordered]@{ action = 'stopVM'; timeoutSeconds = 120; forceOnTimeout = $true; frameIntervalSeconds = 30 } | ConvertTo-Json -Compress)
            ($second.workload[2] | ConvertTo-Json -Compress) | Should -BeExactly ($start | ConvertTo-Json -Compress)
            ($second.workload[3] | ConvertTo-Json -Compress) | Should -BeExactly ([ordered]@{ action = 'sshWaitReady'; timeoutSeconds = 600 } | ConvertTo-Json -Compress)
            $second['workload'] = @($second.workload[0], $first.workload[1])
        }
        ($second | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly ($first | ConvertTo-Json -Depth 100 -Compress)
    }

    # See https://yuruna.link/42885ada-0014
    It 'keeps the UTM Ubuntu <Version> start sequence equal to the generic one but for the install power-off wait' -TestCases @(
        @{ Version = '24' }, @{ Version = '26' }
    ) {
        param($Version)
        $dir = Join-Path $script:RepoRoot 'framework/runner/sequences'
        $utmPath = Join-Path $dir "start.guest.ubuntu.server.$Version.macos.utm.yml"
        $utmPath | Should -Exist
        $generic = Get-NormalizedUbuntuSequence -Path (Join-Path $dir "start.guest.ubuntu.server.$Version.yml") -AsObject
        $utm = Get-NormalizedUbuntuSequence -Path $utmPath -AsObject
        # The autoinstall answer stays first; the wait for the install's own
        # power-off and the cold start's settle follow it, outside any retry.
        ($utm.component[1] | ConvertTo-Json -Compress) | Should -BeExactly (
            [ordered]@{ action = 'startVM'; timeoutSeconds = 2400; frameIntervalSeconds = 30; installPowerOff = $true
                failurePatterns = @('install_fail.crash', 'Press enter to start a shell', 'An error occurred') } | ConvertTo-Json -Compress)
        ($utm.component[2] | ConvertTo-Json -Compress) | Should -BeExactly ([ordered]@{ action = 'waitForSeconds'; seconds = 15 } | ConvertTo-Json -Compress)
        $utm['component'] = @($utm.component[0]) + @($utm.component[3..($utm.component.Count - 1)])
        ($utm | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly ($generic | ConvertTo-Json -Depth 100 -Compress) `
            -Because "start.guest.ubuntu.server.$Version.macos.utm.yml is start.guest.ubuntu.server.$Version.yml plus the power-off wait; port every edit of the generic file into it"
    }

    It 'resolves the UTM Ubuntu <Version> start sequence only on macOS UTM: <HostPlatform>' -TestCases @(
        @{ Version = '24'; HostPlatform = 'host.macos.utm'; Leaf = 'start.guest.ubuntu.server.24.macos.utm.yml' },
        @{ Version = '24'; HostPlatform = 'host.ubuntu.kvm'; Leaf = 'start.guest.ubuntu.server.24.yml' },
        @{ Version = '24'; HostPlatform = 'host.windows.hyper-v'; Leaf = 'start.guest.ubuntu.server.24.yml' },
        @{ Version = '26'; HostPlatform = 'host.macos.utm'; Leaf = 'start.guest.ubuntu.server.26.macos.utm.yml' },
        @{ Version = '26'; HostPlatform = 'host.ubuntu.kvm'; Leaf = 'start.guest.ubuntu.server.26.yml' },
        @{ Version = '26'; HostPlatform = 'host.windows.hyper-v'; Leaf = 'start.guest.ubuntu.server.26.yml' }
    ) {
        param($Version, $HostPlatform, $Leaf)
        Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.SequenceResolve.psm1') -Force -DisableNameChecking
        $path = Resolve-SequencePath -SequencesDir (Join-Path $script:RepoRoot 'framework/runner/sequences') `
            -Name "start.guest.ubuntu.server.$Version" -HostPlatform $HostPlatform -RepoRoot $TestDrive
        Split-Path -Leaf $path | Should -BeExactly $Leaf -Because "the KVM and Hyper-V seeds keep the installer's reboot, so only UTM waits for a power-off"
    }

    It 'starts the Ubuntu <Version> VM on UTM before the first SSH connection' -TestCases @(
        @{ Version = '24' }, @{ Version = '26' }
    ) {
        param($Version)
        Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.SequenceResolve.psm1') -Force -DisableNameChecking
        $dir = Join-Path $script:RepoRoot 'framework/runner/sequences'
        $name = "start.guest.ubuntu.server.$Version.ssh"
        $path = Resolve-SequencePath -SequencesDir $dir -Name $name -HostPlatform 'host.macos.utm' -RepoRoot $TestDrive
        $sequence = Read-SequenceFile -Path $path -NoCache
        $firstSsh = [array]::IndexOf($sequence.steps.action, 'sshWaitReady')
        $firstSsh | Should -BeGreaterThan 2
        $sequence.steps[$firstSsh - 2].action | Should -BeExactly 'startVM'
        $sequence.steps[$firstSsh - 2].installPowerOff | Should -BeTrue
        $sequence.steps[$firstSsh - 1].action | Should -BeExactly 'waitForSeconds'
        $sequence.steps[$firstSsh - 1].seconds | Should -Be 15
        Split-Path -Leaf $path | Should -BeExactly "$name.macos.utm.yml"
    }

    It 'uses the same SSH sequence for Ubuntu <Version> on KVM and Hyper-V' -TestCases @(
        @{ Version = '24' }, @{ Version = '26' }
    ) {
        param($Version)
        Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.SequenceResolve.psm1') -Force -DisableNameChecking
        $dir = Join-Path $script:RepoRoot 'framework/runner/sequences'
        $name = "start.guest.ubuntu.server.$Version.ssh"
        foreach ($platform in 'host.ubuntu.kvm', 'host.windows.hyper-v') {
            $path = Resolve-SequencePath -SequencesDir $dir -Name $name -HostPlatform $platform -RepoRoot $TestDrive
            Split-Path -Leaf $path | Should -BeExactly "$name.yml"
        }
    }

    It 'keeps the Ubuntu <Version> steps for SSH and adds the UTM start after the second confirmation' -TestCases @(
        @{ Version = '24' }, @{ Version = '26' }
    ) {
        param($Version)
        $dir = Join-Path $script:RepoRoot 'framework/runner/sequences'
        $generic = Get-NormalizedUbuntuSequence -Path (Join-Path $dir "start.guest.ubuntu.server.$Version.ssh.yml") -AsObject
        $gui = Get-NormalizedUbuntuSequence -Path (Join-Path $dir "start.guest.ubuntu.server.$Version.macos.utm.yml") -AsObject
        $utm = Get-NormalizedUbuntuSequence -Path (Join-Path $dir "start.guest.ubuntu.server.$Version.ssh.macos.utm.yml") -AsObject
        $generic.component[7].action | Should -BeExactly 'typeTextAndPressEnter'
        $generic.component[7].text | Should -BeExactly 'yes'
        $generic.component[7]['skipIfStopped'] = $true
        $generic['component'] = $generic.component[0..7] + $gui.component[1..2] + $generic.component[8..($generic.component.Count - 1)]
        ($utm | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly ($generic | ConvertTo-Json -Depth 100 -Compress)
    }

    It 'ignores presentation changes while retaining action and argument drift' {
        $firstPath = Join-Path $TestDrive 'first.yml'
        $secondPath = Join-Path $TestDrive 'second.yml'
        $fixture = @'
description: First wording
descriptionLocalized:
  pt-BR: First translation
component:
  - action: callExtension
    description: Step wording
    descriptionLocalized:
      pt-BR: Step translation
    method: example.Run
    args:
      action: applicationAction
      description: Execution value
      values: [null, 1]
'@
        [IO.File]::WriteAllText($firstPath, $fixture)
        [IO.File]::WriteAllText($secondPath, $fixture.Replace('First wording', 'Other wording').Replace('translation', 'localization').Replace('Step wording', 'Other step wording'))
        $expected = Get-NormalizedUbuntuSequence -Path $firstPath
        (Get-NormalizedUbuntuSequence -Path $secondPath) | Should -BeExactly $expected
        [IO.File]::WriteAllText($secondPath, $fixture.Replace('callExtension', 'waitForText'))
        (Get-NormalizedUbuntuSequence -Path $secondPath) | Should -Not -BeExactly $expected
        [IO.File]::WriteAllText($secondPath, $fixture.Replace('Execution value', 'Changed execution value'))
        (Get-NormalizedUbuntuSequence -Path $secondPath) | Should -Not -BeExactly $expected
        [IO.File]::WriteAllText($secondPath, $fixture.Replace('[null, 1]', '[1]'))
        (Get-NormalizedUbuntuSequence -Path $secondPath) | Should -Not -BeExactly $expected
    }
}

Describe 'KVM replacement ordering' {
    It 'removes the old domain before replacing files for <Guest>' -TestCases @(
        @{ Guest = 'ubuntu.server.24' }, @{ Guest = 'ubuntu.server.26' },
        @{ Guest = 'amazon.linux.2023' }, @{ Guest = 'windows.11' },
        @{ Guest = 'caching-proxy-service' }, @{ Guest = 'stash-service' },
        @{ Guest = 'pool-control-service' }, @{ Guest = 'download-agent-service' }
    ) {
        param($Guest)
        $path = Join-Path $script:RepoRoot "framework/host/ubuntu.kvm/guest.$Guest/New-GuestVM.ps1"
        $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile((Resolve-ConsistencyWorkflowPath $path), [ref]$null, [ref]$errors)
        $errors | Should -BeNullOrEmpty
        $commands = @($ast.FindAll({ param($n)
            $n -is [Management.Automation.Language.CommandAst]
        }, $true))
        $gate = @($commands | Where-Object { $_.GetCommandName() -eq 'Assert-YurunaBaseImage' })[0]
        $remove = @($commands | Where-Object { $_.GetCommandName() -eq 'Remove-KvmDomainDefinition' })[0]
        $gate | Should -Not -BeNullOrEmpty
        $remove | Should -Not -BeNullOrEmpty
        $remove.Extent.StartOffset | Should -BeGreaterThan $gate.Extent.EndOffset
        $writes = @($commands | Where-Object {
            # Rendering user-data in memory writes nothing and belongs to the
            # plan, before teardown; only an -OutputPath render writes a file.
            $_.GetCommandName() -in @('Copy-Item', 'Set-Content') -or
            ($_.GetCommandName() -eq 'New-CloudInitUserData' -and $_.Extent.Text -match '-OutputPath') -or
            $_.Extent.Text -match '^&?\s*qemu-img (create|convert|resize)\b'
        })
        $writes.Count | Should -BeGreaterThan 0
        foreach ($write in $writes) {
            $write.Extent.StartOffset | Should -BeGreaterThan $remove.Extent.EndOffset
        }
        $driver = Get-YurunaDriverText -Driver ubuntu.kvm
        $driver | Should -Match "(?s)function Remove-KvmDomainDefinition.*?'destroy'.*?'undefine'.*?'list', '--all', '--name'"
        $driver | Should -Match '(?s)function Remove-KvmDomainDefinition.*?Test-DriverNativeResultComplete.*?ExitCode -ne 0.*?throw'

    }
}

Describe 'VM seed overlay contracts' {
    It 'names each authored Ubuntu autoinstall section at its key' {
        $basePath = Join-Path $script:SeedRoot 'ubuntu.server.base.user-data'
        $base = Get-ConsistencySourceText -Path $basePath
        $keys = @([regex]::Matches($base, '(?m)^  ([a-z][a-z-]*):') | ForEach-Object { $_.Groups[1].Value })
        $regions = @(Get-StructuralRegionMatch -Text $base -Kind Yaml |
            Where-Object { $_.Match.Value.StartsWith('  # --- REGION: ', [StringComparison]::Ordinal) })
        $keys.Count | Should -BeGreaterThan 0
        (@($regions.Name) -join ',') | Should -BeExactly ($keys -join ',')
    }

    It 'keeps the shared globalization seed in <Service>' -TestCases @(
        @{ Service = 'stash-service' }, @{ Service = 'pool-control-service' },
        @{ Service = 'download-agent-service' }, @{ Service = 'caching-proxy-service' }
    ) {
        param($Service)
        $seed = ConvertFrom-Yaml (Get-Content (Join-Path $script:SeedRoot "$Service.base.user-data") -Raw)
        $entry = @($seed.write_files | Where-Object { $_.path -eq '/etc/yuruna/globalization.env' })
        $entry.Count | Should -Be 1
        $entry[0].owner | Should -BeExactly 'root:root'
        $entry[0].permissions | Should -BeExactly '0644'
        $entry[0].content | Should -BeExactly (
            "YURUNA_LANGUAGE=YURUNA_LANGUAGE_PLACEHOLDER`n" +
            "YURUNA_ALLOW_PSEUDO_LOCALE=YURUNA_ALLOW_PSEUDO_LOCALE_PLACEHOLDER`n")
    }

    It 'keeps host.env key order identical across service guests' {
        $expected = $null
        foreach ($service in 'stash-service', 'pool-control-service', 'download-agent-service', 'caching-proxy-service') {
            $seed = ConvertFrom-Yaml (Get-Content (Join-Path $script:SeedRoot "$service.base.user-data") -Raw)
            $entry = @($seed.write_files | Where-Object { $_.path -eq '/etc/yuruna/host.env' })
            $entry.Count | Should -Be 1
            $text = [string]$entry[0].content
            $text = $text.Replace('YURUNA_CACHING_PROXY_SERVICE_IP=127.0.0.1',
                'YURUNA_CACHING_PROXY_SERVICE_IP=YURUNA_CACHING_PROXY_SERVICE_IP_PLACEHOLDER')
            if ($null -eq $expected) { $expected = $text }
            $text | Should -BeExactly $expected -Because "$service uses the shared host.env key order"
        }
    }

    It 'keeps the host.env coordinates and repository keys in order for <Guest>' -ForEach @(
        @{ Guest = 'ubuntu.server' }, @{ Guest = 'amazon.linux.2023' }, @{ Guest = 'windows.11' }
    ) {
        $keys = @('HOST_ID', 'HOST_SERVICE_IP', 'HOST_SERVICE_PORT', 'CACHING_PROXY_SERVICE_IP')
        if ($Guest -eq 'windows.11') {
            $source = Get-ConsistencySourceText -Path (Join-Path $script:RepoRoot 'framework/automation/Initialize-WindowsGuest.ps1')
            $block = [regex]::Match($source, '(?ms)^Set-Content [^\r\n]*host\.env[^\r\n]*\r?\n(.*?)^"@')
        } else {
            $keys += 'CA_SHA256'
            $source = Get-ConsistencySourceText -Path (Join-Path $script:SeedRoot "$Guest.base.user-data")
            $block = [regex]::Match($source, '(?ms)^[ \t]*cat > [^\r\n]*/host\.env [^\r\n]*\r?\n(.*?)^[ \t]*EOF')
        }
        $keys += 'GITHUB_REPO', 'GITHUB_REF', 'FRAMEWORK_URL', 'PROJECT_URL'
        $block.Success | Should -BeTrue
        $actual = [regex]::Matches($block.Groups[1].Value, '(?m)^[ \t]*YURUNA_([A-Z0-9_]+)=') |
            ForEach-Object { $_.Groups[1].Value }
        ($actual -join ',') | Should -BeExactly ($keys -join ',')
    }

    It 'orders every overlay like its base and renders valid YAML' {
        foreach ($base in Get-ChildItem -LiteralPath $script:SeedRoot -Filter '*.base.user-data') {
            $baseKeys = @([regex]::Matches((Get-Content $base.FullName -Raw),
                '(?m)^\s*# === YURUNA_OVERLAY_([A-Z0-9_]+) ===$') | ForEach-Object { $_.Groups[1].Value })
            foreach ($platform in 'hyperv', 'kvm', 'utm') {
                $overlay = Join-Path $script:SeedRoot ($base.Name.Replace('.base.user-data', ".$platform.overlay.yml"))
                $sections = Read-OverlaySection -OverlayPath $overlay
                (@($sections.Keys) -join ',') | Should -BeExactly ($baseKeys -join ',')
                $merged = Merge-CloudInitUserData -BasePath $base.FullName -OverlayPath $overlay
                $merged | Should -Not -Match 'YURUNA_OVERLAY_'
                # Substitute the builder's real output, not a single-line stand-in: the
                # value is multi-line, and only a multi-line value exposes a token that
                # was spliced into a comment instead of its own line.
                $merged = $merged.Replace('APT_PROXY_BLOCK_PLACEHOLDER', (New-AptProxyBlock `
                            -PrimaryUri 'http://archive.ubuntu.com/ubuntu' `
                            -CachingProxyUrl 'http://192.0.2.1:3128'))
                { ConvertFrom-Yaml $merged -ErrorAction Stop } | Should -Not -Throw
            }
        }
    }

    # See https://yuruna.link/42885ada-0014
    It 'ends only the UTM Ubuntu install with a power-off and keeps the KVM and Hyper-V templates byte-identical' {
        $basePath = Join-Path $script:SeedRoot 'ubuntu.server.base.user-data'
        $baseLines = @(Get-Content -LiteralPath $basePath)
        $anchor = '# === YURUNA_OVERLAY_SHUTDOWN ==='
        $at = @(0..($baseLines.Count - 1) | Where-Object { $baseLines[$_] -ceq $anchor })
        $at.Count | Should -Be 1 -Because 'the base names what the install does when it ends, once'
        $baseLines[$at[0] - 1] | Should -BeExactly '  interactive-sections: []' -Because 'the shutdown key is an autoinstall key like its neighbors'
        $baseLines[$at[0] + 1] | Should -BeExactly '# === YURUNA_OVERLAY_EARLY_COMMANDS ==='
        $aptBlock = New-AptProxyBlock -PrimaryUri 'http://archive.ubuntu.com/ubuntu' -CachingProxyUrl 'http://192.0.2.1:3128'
        $utm = Merge-CloudInitUserData -BasePath $basePath -OverlayPath (Join-Path $script:SeedRoot 'ubuntu.server.utm.overlay.yml')
        (ConvertFrom-Yaml $utm.Replace('APT_PROXY_BLOCK_PLACEHOLDER', $aptBlock)).autoinstall.shutdown |
            Should -BeExactly 'poweroff' -Because 'the runner cold-starts the installed system instead of letting the installer warm-reset UTM''s QEMU'
        # Rendering again without the anchor and the empty section proves the
        # section adds no byte to the other providers' seeds.
        $baseWithout = Join-Path $TestDrive 'base-without-shutdown.user-data'
        [IO.File]::WriteAllLines($baseWithout, [string[]]@($baseLines | Where-Object { $_ -cne $anchor }))
        foreach ($platform in 'kvm', 'hyperv') {
            $overlayPath = Join-Path $script:SeedRoot "ubuntu.server.$platform.overlay.yml"
            $sections = Read-OverlaySection -OverlayPath $overlayPath
            $sections.Contains('SHUTDOWN') | Should -BeTrue
            @($sections['SHUTDOWN']).Count | Should -Be 0 -Because "$platform keeps the installer's reboot, and any line of the section, a comment included, would be emitted into its seed"
            $overlayWithout = Join-Path $TestDrive "$platform-without-shutdown.overlay.yml"
            [IO.File]::WriteAllLines($overlayWithout, [string[]]@(Get-Content -LiteralPath $overlayPath | Where-Object { $_ -cne $anchor }))
            $merged = Merge-CloudInitUserData -BasePath $basePath -OverlayPath $overlayPath
            $merged | Should -BeExactly (Merge-CloudInitUserData -BasePath $baseWithout -OverlayPath $overlayWithout) `
                -Because "the $platform seed stays byte-identical to the one rendered without the anchor"
            (ConvertFrom-Yaml $merged.Replace('APT_PROXY_BLOCK_PLACEHOLDER', $aptBlock)).autoinstall.Contains('shutdown') | Should -BeFalse
        }
    }

    It 'never writes a substituted placeholder into a seed comment' {
        $findings = @()
        foreach ($file in Get-ChildItem -LiteralPath $script:SeedRoot -File) {
            $text = Get-ConsistencySourceText -Path $file.FullName
            foreach ($comment in [regex]::Matches($text, '(?m)^[ \t]*#[^\r\n]*$')) {
                $token = [regex]::Match($comment.Value, '\b[A-Z][A-Z0-9_]*_PLACEHOLDER\b')
                if (-not $token.Success) { continue }
                $location = Format-SourceMatch -File $file -Text $text -Match $comment
                $findings += "${location}: comment names the substituted token '$($token.Value)'"
            }
        }
        $findings | Should -BeNullOrEmpty -Because 'placeholder substitution is substring-based, so a token named in a comment is a second injection site and a multi-line value splices into the comment'
    }

    It 'pairs each persistent KVM service channel with a running guest agent' {
        foreach ($service in 'caching-proxy-service', 'stash-service', 'pool-control-service', 'download-agent-service') {
            $base = Join-Path $script:SeedRoot "$service.base.user-data"
            $overlay = Join-Path $script:SeedRoot "$service.kvm.overlay.yml"
            $seed = ConvertFrom-Yaml (Merge-CloudInitUserData -BasePath $base -OverlayPath $overlay)
            $seed.packages | Should -Contain 'qemu-guest-agent'
            $seed.runcmd | Should -Contain 'systemctl enable qemu-guest-agent.service || true'
            $seed.runcmd | Should -Contain 'systemctl start qemu-guest-agent.service || true'
            $builder = Get-Content (Join-Path $script:RepoRoot "framework/host/ubuntu.kvm/guest.$service/New-GuestVM.ps1") -Raw
            $builder | Should -Match 'New-KvmServiceDomain'
            $driver = Get-YurunaDriverText -Driver ubuntu.kvm
            $driver | Should -Match 'org\.qemu\.guest_agent\.0'
        }
    }

    It 'starts the guest agent so UTM can discover the address of <Service>' -TestCases @(
        @{ Service = 'caching-proxy-service' }, @{ Service = 'stash-service' },
        @{ Service = 'pool-control-service' }, @{ Service = 'download-agent-service' }
    ) {
        param($Service)
        $base = Join-Path $script:SeedRoot "$Service.base.user-data"
        $overlay = Join-Path $script:SeedRoot "$Service.utm.overlay.yml"
        $seed = ConvertFrom-Yaml (Merge-CloudInitUserData -BasePath $base -OverlayPath $overlay)
        $seed.packages | Should -Contain 'qemu-guest-agent'
        $seed.runcmd | Should -Contain 'systemctl enable qemu-guest-agent.service || true'
        $seed.runcmd | Should -Contain 'systemctl start qemu-guest-agent.service || true'
    }

    It 'keeps the shared service-agent overlays identical for each provider' {
        foreach ($platform in 'hyperv', 'kvm', 'utm') {
            $expected = $null
            foreach ($service in 'stash-service', 'pool-control-service', 'download-agent-service') {
                $text = Hide-SourceIdentity -Text (Get-Content (Join-Path $script:SeedRoot "$service.$platform.overlay.yml") -Raw).Replace($service, 'SERVICE')
                if ($null -eq $expected) { $expected = $text }
                $text | Should -BeExactly $expected
            }
        }
    }

    It 'keeps shared service seed files identical after the account name is normalized' {
        $paths = @('/etc/ssh/sshd_config.d/60-yuruna-keepalive.conf', '/etc/yuruna/host.env',
            '/usr/local/lib/yuruna/yuruna-host-locate.sh', '/etc/systemd/system/yuruna-host-locate.service',
            '/etc/systemd/system/yuruna-host-locate.timer')
        foreach ($path in $paths) {
            $expected = $null
            foreach ($service in 'stash-service', 'pool-control-service', 'download-agent-service') {
                $seed = ConvertFrom-Yaml (Merge-CloudInitUserData `
                    -BasePath (Join-Path $script:SeedRoot "$service.base.user-data") `
                    -OverlayPath (Join-Path $script:SeedRoot "$service.kvm.overlay.yml"))
                $entry = @($seed.write_files | Where-Object { $_.path -eq $path })
                $entry.Count | Should -Be 1
                $text = ($entry[0] | ConvertTo-Json -Depth 6 -Compress).Replace($service, 'SERVICE')
                if ($null -eq $expected) { $expected = $text }
                $text | Should -BeExactly $expected
            }
        }
    }
}

Describe 'Project workload parity' {
    It 'keeps Helm resource blocks aligned with the documented memory exception' {
        Confirm-SiblingCheckout -Path $script:ProjectRoot
        $templates = @(
            @{ Path = 'example/website/workloads/frontend/website/templates/01-website.yml'; Memory = '256Mi' },
            @{ Path = 'example/text-to-sql/workloads/frontend/text-to-sql-ui/templates/01-text-to-sql-ui.yml'; Memory = '128Mi' }
        )
        foreach ($template in $templates) {
            $text = Get-Content -LiteralPath (Join-Path $script:ProjectRoot $template.Path) -Raw
            $text | Should -Match '(?m)^        # --- REGION: resources\r?\n        # See https://yuruna\.link/42e220c4-0009\r?\n        resources:'
            foreach ($block in 'requests', 'limits') {
                $pattern = '(?m)^          ' + $block + ':\r?\n' +
                    '            ephemeral-storage: "(?<storage>[^"]+)"\r?\n' +
                    '            memory: "(?<memory>[^"]+)"\r?\n' +
                    '            cpu: "(?<cpu>[^"]+)"'
                $match = [regex]::Match($text, $pattern)
                $match.Success | Should -BeTrue -Because "$($template.Path) defines $block in the common order"
                $expectedStorage = if ($block -eq 'requests') { '256Mi' } else { '1Gi' }
                $match.Groups['storage'].Value | Should -Be $expectedStorage
                $match.Groups['memory'].Value | Should -Be $template.Memory
                $match.Groups['cpu'].Value | Should -Be '200m'
            }
        }
    }

    It 'keeps the website Ubuntu workload copies identical' {
        Confirm-SiblingCheckout -Path $script:ProjectRoot
        $first = Get-NormalizedSource (Join-Path $script:ProjectRoot 'example/website/test/ubuntu.server.24/ubuntu.server.24.workload.k8s.website.sh')
        $second = Get-NormalizedSource (Join-Path $script:ProjectRoot 'example/website/test/ubuntu.server.26/ubuntu.server.26.workload.k8s.website.sh')
        $second | Should -BeExactly $first
    }

    It 'keeps the website <Flow> sequence aligned across Ubuntu releases' -TestCases @(
        @{ Flow = 'managed baseline'; Path24 = 'workload.guest.ubuntu.server.24.k8s.website.baseline.ssh.yml'; Path26 = 'workload.guest.ubuntu.server.26.k8s.website.baseline.ssh.yml' },
        @{ Flow = 'SSH deployment'; Path24 = 'workload.guest.ubuntu.server.24.k8s.website.ssh.yml'; Path26 = 'workload.guest.ubuntu.server.26.k8s.website.ssh.yml' },
        @{ Flow = 'warm SSH deployment'; Path24 = 'workload.guest.ubuntu.server.24.k8s.website.warm.ssh.yml'; Path26 = 'workload.guest.ubuntu.server.26.k8s.website.warm.ssh.yml' },
        @{ Flow = 'GUI deployment'; Path24 = 'workload.guest.ubuntu.server.24.k8s.website.yml'; Path26 = 'workload.guest.ubuntu.server.26.k8s.website.yml' },
        @{ Flow = 'warm plan'; Path24 = 'website.ubuntu24.warm.yml'; Path26 = 'website.ubuntu26.warm.yml' }
    ) {
        param($Flow, $Path24, $Path26)
        Confirm-SiblingCheckout -Path $script:ProjectRoot
        $dir = Join-Path $script:ProjectRoot 'example/website/test'
        $first = Get-NormalizedUbuntuSequence -Path (Join-Path $dir $Path24) -AsObject
        $second = Get-NormalizedUbuntuSequence -Path (Join-Path $dir $Path26) -AsObject
        if ($Flow -in 'managed baseline', 'warm SSH deployment') {
            $first.snapshotPolicy.maxAgeHours | Should -Be 24
            $hours = $second.snapshotPolicy.maxAgeHours
            ($hours -is [string] -or $hours -is [bool]) | Should -BeFalse
            [double]::IsFinite($hours) | Should -BeTrue
            $hours | Should -BeGreaterThan 0
            $second.snapshotPolicy.maxAgeHours = $first.snapshotPolicy.maxAgeHours
        }
        ($second | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly ($first | ConvertTo-Json -Depth 100 -Compress)
    }

    It 'keeps the website and text-to-sql <Family> flow aligned' -TestCases @(
        @{ Family = 'application workload'; Website = 'test/ubuntu.server.24/ubuntu.server.24.workload.k8s.website.sh';
            TextToSql = 'test/ubuntu.server.24/ubuntu.server.24.workload.k8s.text-to-sql.sh' },
        @{ Family = 'certificate copy'; Website = 'components/frontend/website/Assert-DevelopmentTlsCertificate.ps1';
            TextToSql = 'components/frontend/text-to-sql-ui/Assert-DevelopmentTlsCertificate.ps1' },
        @{ Family = 'base-image seed'; Website = 'components/frontend/website/Publish-BaseContainerImage.ps1';
            TextToSql = 'components/frontend/text-to-sql-ui/Publish-BaseContainerImage.ps1' },
        @{ Family = 'bundled build module'; Website = 'components/frontend/website/Example.Build.psm1';
            TextToSql = 'components/frontend/text-to-sql-ui/Example.Build.psm1' }
    ) {
        param($Family, $Website, $TextToSql)
        Confirm-SiblingCheckout -Path $script:ProjectRoot
        $first = Get-Content (Join-Path $script:ProjectRoot "example/website/$Website") -Raw
        $second = Get-Content (Join-Path $script:ProjectRoot "example/text-to-sql/$TextToSql") -Raw
        $first = Hide-SourceIdentity -Text $first.Replace('website', 'PROJECT')
        $second = Hide-SourceIdentity -Text $second.Replace('text-to-sql-ui', 'PROJECT').Replace('text-to-sql', 'PROJECT')
        ($second -replace '\r\n', "`n") | Should -BeExactly ($first -replace '\r\n', "`n") -Because "$Family has the same contract in both examples"
    }

    It 'ships the canonical build module in each independent example context' {
        Confirm-SiblingCheckout -Path $script:ProjectRoot
        $canonical = Get-Content -LiteralPath (Join-Path $script:ProjectRoot 'tools/Example.Build.psm1') -Raw
        foreach ($context in 'example/website/components/frontend/website', 'example/text-to-sql/components/frontend/text-to-sql-ui') {
            $bundled = Get-Content -LiteralPath (Join-Path $script:ProjectRoot "$context/Example.Build.psm1") -Raw
            ($bundled -replace '\r\n', "`n") | Should -BeExactly ($canonical -replace '\r\n', "`n")
            foreach ($wrapper in 'Assert-DevelopmentTlsCertificate.ps1', 'Publish-BaseContainerImage.ps1') {
                Get-Content -LiteralPath (Join-Path $script:ProjectRoot "$context/$wrapper") -Raw |
                    Should -Match 'Join-Path \$PSScriptRoot ''Example\.Build\.psm1'''
            }
        }
    }

    It 'warms the exact registry release the example workload helper runs' {
        # A guest pulls the release the helper names, and the caching proxy
        # keeps a tag warm only by name, so both have to name the same one.
        Confirm-SiblingCheckout -Path $script:ProjectRoot
        $helper = Get-Content -LiteralPath (Join-Path $script:ProjectRoot 'tools/example-workload.sh') -Raw
        $tags = [regex]::Matches($helper, '(?m)^REGISTRY_TAG="(?<tag>[^"]*)"\r?$')
        $tags.Count | Should -Be 1 -Because 'the helper writes its registry release once, as REGISTRY_TAG'
        $tag = $tags[0].Groups['tag'].Value
        $tag | Should -Match '^\d+\.\d+\.\d+$' -Because 'the registry runs one exact release, not a floating line'
        $seed = Get-Content -LiteralPath (Join-Path $script:SeedRoot 'caching-proxy-service.base.user-data') -Raw
        $refs = [regex]::Matches($seed, "(?m)^[ \t]*WORKLOAD_REFS='(?<refs>[^']*)'\r?$")
        $refs.Count | Should -Be 1
        $refs[0].Groups['refs'].Value | Should -BeExactly "mirror.gcr.io/library/registry:$tag"
        Get-Content -LiteralPath (Join-Path $script:RepoRoot 'framework/deployment/resources/localhost/registry/localhost-registry-check.sh') -Raw |
            Should -Match ('--name registry registry:' + [regex]::Escape($tag) + '(?![\w.])')
    }
}

Describe 'Shared source regions' {
    It 'keeps the shared SBOM implementation identical across the three workspace projects' {
        foreach ($root in $script:ProjectRoot, $script:LinkRoot) {
            Confirm-SiblingCheckout -Path $root
            foreach ($relative in 'tools/Sync-Sbom.py', 'tools/sbom_dependencies.py', 'tools/sbom_provisioning.py') {
                $canonical = Get-FileHash -LiteralPath (Join-Path $script:RepoRoot "framework/$relative") -Algorithm SHA256
                $copy = Get-FileHash -LiteralPath (Join-Path $root $relative) -Algorithm SHA256
                $copy.Hash | Should -BeExactly $canonical.Hash -Because "$relative has the same contract in all three repositories"
            }
        }
    }

    It 'keeps the silent-catch analyzer rule identical in amisad.dev where that checkout is present' {
        $relative = 'tools/Analyzer.SilentCatch.psm1'
        $canonical = Get-FileHash -LiteralPath (Join-Path $script:RepoRoot "framework/$relative") -Algorithm SHA256
        foreach ($root in @($script:AmisadRoot | Where-Object { Test-Path -LiteralPath $_ -PathType Container })) {
            $copy = Get-FileHash -LiteralPath (Join-Path $root $relative) -Algorithm SHA256
            $copy.Hash | Should -BeExactly $canonical.Hash -Because 'amisad.dev declares the framework rule set in its analyzer settings'
        }
    }

    It 'keeps service image wrappers identical within each provider' {
        foreach ($hostKind in 'windows.hyper-v', 'macos.utm', 'ubuntu.kvm') {
            $expected = $null
            foreach ($service in 'stash-service', 'pool-control-service', 'download-agent-service', 'caching-proxy-service') {
                $path = Join-Path $script:RepoRoot "framework/host/$hostKind/guest.$service/Initialize-GuestImage.ps1"
                $text = Get-ConsistencyWorkflowSource -Path $path
                $bootstrapCall = 'Save-UbuntuExtensionImage -Image $image -ServiceBootstrap -Verbose:'
                $needsBootstrap = $service -in 'download-agent-service', 'caching-proxy-service'
                $text.Contains($bootstrapCall) | Should -Be $needsBootstrap -Because 'only these services can need origin media before the agent is available'
                $text = $text.Replace($bootstrapCall, 'Save-UbuntuExtensionImage -Image $image -Verbose:')
                $text = (Hide-SourceIdentity -Text $text) -replace '(?m)^\.TAGS.*$', '.TAGS'
                $text = $text -replace 'host\.operator_[0-9a-f]+', 'host.operator_KEY'
                foreach ($name in 'stash-service', 'pool-control-service', 'download-agent-service', 'caching-proxy-service') {
                    $text = $text.Replace($name, 'SERVICE')
                }
                foreach ($name in 'Stash', 'PoolControl', 'DownloadAgent', 'Cache') {
                    $text = $text.Replace($name, 'SERVICE')
                }
                $text = $text -replace '\r\n', "`n"
                if ($null -eq $expected) { $expected = $text }
                $text | Should -BeExactly $expected -Because "$hostKind service image wrappers share one acquisition contract"
            }
        }
    }

    It 'keeps VM replacement phases in the common order' {
        $phases = @('Log level from environment', 'Seek the base image',
            'Remove existing VM', 'Create copies and files for VM')
        foreach ($hostKind in 'windows.hyper-v', 'macos.utm', 'ubuntu.kvm') {
            foreach ($guest in 'stash-service', 'pool-control-service', 'download-agent-service',
                'caching-proxy-service', 'ubuntu.server.24', 'ubuntu.server.26',
                'amazon.linux.2023', 'windows.11') {
                $path = Join-Path $script:RepoRoot "framework/host/$hostKind/guest.$guest/New-GuestVM.ps1"
                # Indented markers count: a builder's seed-folder try/finally
                # encloses the later phases.
                $regions = @([regex]::Matches((Get-ConsistencyWorkflowSource -Path $path),
                        '(?m)^[ \t]*# --- REGION: ([^\r\n]+)') | ForEach-Object { $_.Groups[1].Value })
                $observed = @($regions | Where-Object { $_ -in $phases })
                ($observed -join '|') | Should -BeExactly ($phases -join '|') -Because "$hostKind/$guest shares the replacement order"
                $source = Get-ConsistencyWorkflowSource -Path $path
                if ($hostKind -eq 'ubuntu.kvm' -and $guest -ne 'windows.11') {
                    [regex]::Matches($source, '(?m)^[ \t]*\$guestBinding = Resolve-GuestHostBinding\r?$').Count | Should -Be 1
                    $source | Should -Not -Match '(?m)^[ \t]*\$(?:networkName|YurunaHostIp|hostIp)\s*=\s*Get-(?:ExternalNetwork|BestHostIp|GuestReachableHostIp)\b'
                }
                if ($guest -eq 'amazon.linux.2023') {
                    $seedPhases = @('Yuruna harness SSH key', 'Vault user password',
                        'Yuruna host coordinates', 'Render user-data / meta-data', 'Generate cloud-init seed ISO')
                    (($regions | Where-Object { $_ -in $seedPhases }) -join '|') | Should -BeExactly ($seedPhases -join '|')
                }
            }
        }
    }

    It 'keeps each provider service builder in its shared phase order' {
        $common = @('Log level from environment', 'Seek the base image',
            'Remove existing VM', 'Create copies and files for VM',
            'Copy base image -> per-VM disk', 'Grow the per-VM disk to 256 GB',
            'Stage the cloud-init seed directory',
            'Yuruna harness SSH key', 'Vault admin password',
            'Select the guest network', 'Yuruna host coordinates', 'Generate cloud-init seed ISO',
            'Clean up temporary files')
        $providerPhases = @{
            'windows.hyper-v' = @('Create and configure the Hyper-V VM', 'Start the VM', 'Wait for VM IP')
            'ubuntu.kvm' = @('KVM storage search ACL',
                'Render user-data / meta-data',
                'Create and configure the libvirt domain',
                'Wait for VM IP')
            'macos.utm' = @('Create and configure the UTM bundle',
                'Guidance', 'Restore operator file ownership')
        }
        foreach ($hostKind in 'windows.hyper-v', 'ubuntu.kvm', 'macos.utm') {
            $names = @($common + $providerPhases[$hostKind])
            $expected = $null
            foreach ($service in 'stash-service', 'pool-control-service', 'download-agent-service', 'caching-proxy-service') {
                $path = Join-Path $script:RepoRoot "framework/host/$hostKind/guest.$service/New-GuestVM.ps1"
                # Indented markers count: a builder's seed-folder try/finally
                # encloses the later phases. The disk size in the grow phase is
                # the service's own; the phase's place is shared.
                $regions = @([regex]::Matches((Get-ConsistencyWorkflowSource -Path $path),
                        '(?m)^[ \t]*# --- REGION: ([^\r\n]+)') | ForEach-Object {
                        $_.Groups[1].Value -replace '^Grow the per-VM disk to \d+ GB$', 'Grow the per-VM disk to 256 GB' })
                $observed = @($regions | Where-Object { $_ -in $names })
                if ($null -eq $expected) { $expected = $observed -join '|' }
                ($observed -join '|') | Should -BeExactly $expected -Because "$hostKind/$service shares the provider's service phases"
                $observed.Count | Should -Be $names.Count -Because "$hostKind/$service includes each shared phase once"
            }
        }
    }

    It 'starts every service lifecycle script with the common regions' {
        foreach ($verb in 'Start', 'Stop') {
            foreach ($service in 'Cache', 'Stash', 'PoolControl', 'DownloadAgent') {
                $path = Join-Path $script:RepoRoot "operate/service/${verb}-${service}VM.ps1"
                $text = Get-ConsistencyWorkflowSource -Path $path
                $confirm = $text.IndexOf('# --- REGION: Confirm the service operation', [StringComparison]::Ordinal)
                $runtime = $text.IndexOf('# --- REGION: Initialize service runtime', [StringComparison]::Ordinal)
                $confirm | Should -BeGreaterOrEqual 0
                $runtime | Should -BeGreaterThan $confirm
            }
        }
        $configStop = Get-ConsistencyWorkflowSource -Path (Join-Path $script:RepoRoot 'operate/service/Stop-ConfigurationService.ps1')
        $confirm = $configStop.IndexOf('# --- REGION: Confirm the service operation', [StringComparison]::Ordinal)
        $confirm | Should -BeGreaterOrEqual 0 -Because 'Stop-ConfigurationService.ps1 follows the same lifecycle opening'
        $configStop.IndexOf('# --- REGION: Initialize service runtime', [StringComparison]::Ordinal) | Should -BeGreaterThan $confirm
        $statusStop = Get-ConsistencyWorkflowSource -Path (Join-Path $script:RepoRoot 'operate/service/Stop-HostService.ps1')
        $confirm = $statusStop.IndexOf('# --- REGION: Confirm the service operation', [StringComparison]::Ordinal)
        $confirm | Should -BeGreaterOrEqual 0 -Because 'Stop-HostService.ps1 follows the same lifecycle opening'
        $statusStop.IndexOf('# --- REGION: Initialize service runtime', [StringComparison]::Ordinal) | Should -BeGreaterThan $confirm
        $statusStop.IndexOf('Remove-Item -LiteralPath $ServiceMarkerFile', [StringComparison]::Ordinal) | Should -BeGreaterThan $confirm -Because 'the marker is removed only after the stop is confirmed'
        foreach ($source in $configStop, $statusStop) {
            $source | Should -Match '(?m)^# --- REGION: Stop the service process\r?\nStop-YurunaPidFileService'
        }
    }

    It 'marks the shared controller restart phases in execution order' {
        $phases = @('Select the controller snapshot', 'Start the controller',
            'Handle the controller exit', 'Retry or reject the snapshot')
        foreach ($shim in 'Start-HostUpdateSupervisor.ps1', 'yuruna-host-controller-shim.sh') {
            $path = Join-Path $script:RepoRoot "operate/lab/$shim"
            $regions = [regex]::Matches([IO.File]::ReadAllText($path), '(?m)^[ \t]*# --- REGION: ([^\r\n]+)') |
                ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -in $phases }
            ($regions -join '|') | Should -BeExactly ($phases -join '|') -Because $path
        }
    }

    It 'keeps host and config service launch phases in the same order' {
        $phases = @('Initialize service runtime', 'Check for an existing server',
            'Launch the server as a detached process', 'Verify server started')
        foreach ($service in 'Host', 'Configuration') {
            $path = Join-Path $script:RepoRoot "operate/service/Start-${service}Service.ps1"
            $regions = [regex]::Matches([IO.File]::ReadAllText($path), '(?m)^[ \t]*# --- REGION: ([^\r\n]+)') |
                ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -in $phases }
            ($regions -join '|') | Should -BeExactly ($phases -join '|') -Because $path
        }
    }

    It 'labels dispatch consistently in the Syzygy service entry points' {
        foreach ($verb in 'Start', 'Stop') {
            $path = Join-Path $script:RepoRoot "operate/service/${verb}-SyzygyService.ps1"
            [IO.File]::ReadAllText($path) | Should -Match ("(?m)^# --- REGION: Dispatch the service operation\r?\n& .*'{0}-HostService.ps1'\) -Role Syzygy\b" -f $verb)
        }
    }

    It 'labels dispatch consistently in the extension service VM entry points' {
        foreach ($verb in 'Start', 'Stop') {
            foreach ($service in 'Stash', 'PoolControl', 'DownloadAgent') {
                $path = Join-Path $script:RepoRoot "operate/service/${verb}-${service}VM.ps1"
                $source = [IO.File]::ReadAllText($path)
                $region = $source.IndexOf('# --- REGION: Dispatch the service operation', [StringComparison]::Ordinal)
                $delegate = $source.IndexOf("'$verb-ExtensionService.ps1'", [StringComparison]::Ordinal)
                $region | Should -BeGreaterOrEqual 0 -Because $path
                $delegate | Should -BeGreaterThan $region -Because $path
            }
        }
    }

    It 'keeps the service VM bring-up phases in the common order' {
        # Service-specific regions may sit between these; the shared phases must
        # still appear once each, in this order, in every VM-backed service.
        $phases = @('Confirm the service operation', 'Initialize service runtime',
            'Storage preflight', 'Resolve the VM builder', 'Start the Syzygy service',
            'Verify the framework source', 'Adopt a running VM', 'Create the VM', 'Configure Shared NAT forwarding',
            'Probe service readiness', 'Recover the VM address', 'Evaluate service readiness',
            'Report the deployed source', 'Decide the start outcome',
            'Publish service readiness', 'Collect failure diagnostics')
        foreach ($service in 'Stash', 'PoolControl', 'DownloadAgent') {
            $path = Join-Path $script:RepoRoot "operate/service/Start-${service}VM.ps1"
            $regions = @([regex]::Matches((Get-ConsistencyWorkflowSource -Path $path),
                    '(?m)^[ \t]*# --- REGION: ([^\r\n]+)') | ForEach-Object { $_.Groups[1].Value })
            $observed = @($regions | Where-Object { $_ -in $phases })
            ($observed -join '|') | Should -BeExactly ($phases -join '|') -Because "Start-${service}VM.ps1 shares the service bring-up order"
            (Get-ConsistencyWorkflowSource -Path $path) | Should -Match 'Invoke-YurunaServiceVMBuild'
            $shared = [IO.File]::ReadAllText((Join-Path $script:RepoRoot 'framework/runner/modules/Test.ServiceGuest.psm1'))
            $shared | Should -Match '(?s)function Invoke-YurunaServiceVMBuild.*?Test-Path.*?Start-YurunaVM.*?Wait-VMRunning'
        }
    }

    It 'keeps service VM teardown phases in the common order for <Service>' -ForEach @(
        @{ Service = 'Cache' }, @{ Service = 'Stash' },
        @{ Service = 'PoolControl' }, @{ Service = 'DownloadAgent' }
    ) {
        $phases = @('Confirm the service operation', 'Initialize service runtime',
            'Initialize host access', 'Record the stop intent')
        if ($Service -eq 'Cache') {
            $phases += 'Clear the host proxy', 'Clear the cached service address'
        } else {
            $phases += 'Clear the service marker only after stopping a verified host process', 'Publish the service withdrawal'
        }
        $phases += 'Release the host port forwards', 'Stop the VM', 'Remove the VM and its files', 'Verify the final VM state'
        $path = Join-Path $script:RepoRoot "operate/service/Stop-${Service}VM.ps1"
        $regions = [regex]::Matches((Get-ConsistencyWorkflowSource -Path $path), '(?m)^[ \t]*# --- REGION: ([^\r\n]+)') |
            ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -in $phases }
        ($regions -join '|') | Should -BeExactly ($phases -join '|') -Because $path
    }

    It 'keeps service guest lifecycle regions in the common order' {
        $names = @('Initialize environment', 'Detect architecture', 'Load retry helpers',
            'Service user', 'Load service helpers', 'Service locale', 'Service tunables', 'Service coordinates',
            'Storage paths', 'Package dependencies',
            'Locate the daemon source', 'Build', 'Install the binary', 'Storage directories',
            'Environment file', 'systemd unit', 'Start the service and wait for readiness', 'Installation summary')
        foreach ($service in 'download-agent-service', 'pool-control-service', 'stash-service') {
            $path = Join-Path $script:RepoRoot "framework/guest/ubuntu.server.26/ubuntu.server.26.$service.sh"
            $text = Get-ConsistencyWorkflowSource -Path $path
            $allRegions = @([regex]::Matches($text, '(?m)^# --- REGION: ([^\r\n]+)') | ForEach-Object { $_.Groups[1].Value })
            $regions = @($allRegions | Where-Object { $_ -in $names })
            $regions.Count | Should -Be $names.Count
            ($regions -join ',') | Should -BeExactly ($names -join ',')
            # The summary is the script's final block, after the readiness gate has passed.
            ($allRegions[-2..-1] -join ',') | Should -BeExactly 'Start the service and wait for readiness,Installation summary' -Because $service
        }
    }

    It 'keeps the provider contract regions in the same order' {
        $names = @('Module setup', 'Image', 'VM lifecycle', 'VM I/O', 'Discovery',
            'Networking', 'Caching proxy', 'Host configuration', 'Exports')
        $expected = $null
        foreach ($hostKind in 'windows.hyper-v', 'macos.utm', 'ubuntu.kvm') {
            $text = Get-YurunaDriverText -Driver $hostKind
            $regions = @([regex]::Matches($text, '(?m)^# --- REGION: ([^\r\n]+)') |
                ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -in $names })
            $regions.Count | Should -Be $names.Count
            if ($null -eq $expected) { $expected = $regions -join ',' }
            ($regions -join ',') | Should -BeExactly $expected
        }
    }

    It 'leaves no blank line immediately after a REGION marker' {
        # A bare comment marker on the next line is an empty line too: the block
        # still starts one line late.
        $pattern = '(?m)^[ \t]*(?:(?:#|//)[ \t]*---[ \t]+REGION:[^\r\n]*|<!--[ \t]*(?:---[ \t]+)?REGION:[^\r\n]*-->)[ \t]*\r?\n[ \t]*(?:#|//)?[ \t]*\r?\n'
        $findings = @()
        foreach ($file in Get-ConsistencySourceFile) {
            $text = Get-ConsistencySourceText -Path $file.FullName
            foreach ($match in [regex]::Matches($text, $pattern)) {
                $findings += Format-SourceMatch -File $file -Text $text -Match $match
            }
        }
        $findings | Should -BeNullOrEmpty -Because 'a REGION marker belongs directly to the block it names'
    }

    It 'uses only canonical regions in test-sequence YAML' {
        $findings = @()
        $sequenceFiles = @(Get-ConsistencySourceFile | Where-Object {
            $_.Extension -in @('.yml', '.yaml') -and $_.FullName -match '[\\/]test[\\/]' -and
            (Get-ConsistencySourceText -Path $_.FullName) -match '(?m)^(?:sequenceGuid|sequenceRevision|guestPrerequisites|component|workload):'
        })
        foreach ($file in $sequenceFiles) {
            $text = Get-ConsistencySourceText -Path $file.FullName
            foreach ($finding in Get-SequenceRegionFinding -Text $text) {
                $findings += "$($file.FullName): $finding"
            }
        }
        $findings | Should -BeNullOrEmpty -Because 'sequence regions exist only at guestPrerequisites, component, and workload granularity'
    }

    It 'matches YAML REGION names to the same-indent keys they precede' {
        $findings = @()
        foreach ($file in Get-ConsistencySourceFile | Where-Object Extension -in @('.yml', '.yaml', '.user-data', '.network-config', '.meta-data')) {
            $text = Get-ConsistencySourceText -Path $file.FullName
            $markers = Get-StructuralRegionMatch -Text $text -Kind Yaml
            foreach ($marker in $markers) {
                $name = $marker.Name
                $key = $marker.Marker
                if ($name -cne $key) {
                    $location = Format-SourceMatch -File $file -Text $text -Match $marker.Match
                    $findings += "${location}: REGION '$name' precedes '$($key):'"
                }
            }
        }
        $findings | Should -BeNullOrEmpty -Because 'a REGION immediately before a same-indent YAML key uses that key exact name and case'
    }

    It 'matches systemd and INI REGION names to the bracketed sections they precede' {
        $findings = @()
        foreach ($file in Get-ConsistencySourceFile | Where-Object Extension -in @('.service', '.timer', '.ini', '.cfg', '.sh', '.user-data', '.template')) {
            $text = Get-ConsistencySourceText -Path $file.FullName
            $markers = Get-StructuralRegionMatch -Text $text -Kind Ini
            foreach ($marker in $markers) {
                if ($marker.Name -cne $marker.Marker) {
                    $location = Format-SourceMatch -File $file -Text $text -Match $marker.Match
                    $findings += "${location}: REGION '$($marker.Name)' precedes '$($marker.Marker)'"
                }
            }
        }
        $findings | Should -BeNullOrEmpty -Because 'systemd and INI structural regions use the following bracketed section exact name and case'
    }

    It 'matches native HTML REGION names to the elements they precede' {
        $findings = @()
        foreach ($file in Get-ConsistencySourceFile | Where-Object Extension -eq '.html') {
            $text = Get-ConsistencySourceText -Path $file.FullName
            $markers = Get-StructuralRegionMatch -Text $text -Kind Html
            foreach ($marker in $markers) {
                $name = $marker.Name
                $element = $marker.Marker
                if ($name -cne $element) {
                    $location = Format-SourceMatch -File $file -Text $text -Match $marker.Match
                    $findings += "${location}: REGION '$name' precedes '<$element>'"
                }
            }
        }
        $findings | Should -BeNullOrEmpty -Because 'native HTML structural regions use the following element exact name and case'
    }

    It 'matches XML REGION names to the elements they precede' {
        $findings = @()
        foreach ($file in Get-ConsistencySourceFile | Where-Object Extension -in @('.xml', '.plist', '.template')) {
            $text = Get-ConsistencySourceText -Path $file.FullName
            $markers = Get-StructuralRegionMatch -Text $text -Kind Xml
            foreach ($marker in $markers) {
                $name = $marker.Name
                $element = $marker.Marker
                if ($name -cne $element) {
                    $location = Format-SourceMatch -File $file -Text $text -Match $marker.Match
                    $findings += "${location}: REGION '$name' precedes '$element'"
                }
            }
        }
        $findings | Should -BeNullOrEmpty -Because 'XML structural regions use the following element exact name and case'
    }

    It 'uses stable short links rather than repository paths in REGION labels' {
        $findings = @()
        foreach ($file in Get-ConsistencySourceFile) {
            $text = Get-ConsistencySourceText -Path $file.FullName
            foreach ($match in [regex]::Matches($text,
                    '(?m)^[ \t]*(?:(?:#|//)[ \t]*---[ \t]+|<!--[ \t]*)REGION:[ \t]*(?:docs/|\.\./)[^\r\n]*')) {
                $findings += Format-SourceMatch -File $file -Text $text -Match $match
            }
        }
        $findings | Should -BeNullOrEmpty -Because 'a REGION rationale links to its stable yuruna.link heading'
    }

    It 'uses a heading-specific docid-number link for every documentation REGION' {
        $findings = @()
        foreach ($file in Get-ConsistencySourceFile) {
            $text = Get-ConsistencySourceText -Path $file.FullName
            foreach ($match in Get-DocumentationRegionViolation -Text $text) {
                $findings += Format-SourceMatch -File $file -Text $text -Match $match
            }
        }
        $findings | Should -BeNullOrEmpty -Because 'a documentation REGION points to a stable document heading, while header links remain ordinary comments'
    }

    It 'keeps documentation links as ordinary comments beside named regions' {
        $pattern = '(?m)^[ \t]*(?<comment>#|//)[ \t]*---[ \t]+REGION:[ \t]*(?:https://yuruna\.link/[^\r\n]+\r?\n[ \t]*\k<comment>[ \t]*---[ \t]+REGION:[ \t]*(?!https://)|(?!(?:https://))[^\r\n]+\r?\n[ \t]*\k<comment>[ \t]*---[ \t]+REGION:[ \t]*https://yuruna\.link/)'
        $findings = @()
        foreach ($file in Get-ConsistencySourceFile) {
            $text = Get-ConsistencySourceText -Path $file.FullName
            foreach ($match in [regex]::Matches($text, $pattern)) {
                $findings += Format-SourceMatch -File $file -Text $text -Match $match
            }
        }
        $findings | Should -BeNullOrEmpty -Because 'the named REGION is structural and nearby yuruna.link pointers use # See or // See'
    }

    It 'has no legacy decorative structural headers or decorative See markers' {
        $pattern = '(?m)^[ \t]*(?:(?:#|//)[ \t]*-{8,}[ \t]*|(?:#|//)[ \t]*-{2,}[ \t]+(?!REGION:|See\b)[^\r\n]*?[ \t]-{3,}[ \t]*|(?:#|//)[ \t]*---[ \t]+(?!REGION:|See\b)\S[^\r\n]*|(?:#|//)[ \t]*---[ \t]+See[ \t]+https://yuruna\.link/[^\r\n]*|//[ \t]*={2,}[^\r\n]*={2,}[ \t]*|//[ \t]*[\u2500\u2501\u2550]{2,}[^\r\n]*)$'
        $findings = @()
        foreach ($file in Get-ConsistencySourceFile) {
            $text = Get-ConsistencySourceText -Path $file.FullName
            foreach ($match in [regex]::Matches($text, $pattern)) {
                $findings += Format-SourceMatch -File $file -Text $text -Match $match
            }
        }
        $findings | Should -BeNullOrEmpty -Because 'structural headers use the canonical REGION syntax without decorative rules'
    }

    It 'has no legacy decorative dividers in SQL or CSS sources' {
        $findings = @()
        foreach ($file in Get-ConsistencySourceFile | Where-Object Extension -in @('.sql', '.css')) {
            $text = Get-ConsistencySourceText -Path $file.FullName
            foreach ($match in [regex]::Matches($text, $script:SqlCssDividerPattern)) {
                $findings += Format-SourceMatch -File $file -Text $text -Match $match
            }
        }
        $findings | Should -BeNullOrEmpty -Because 'SQL and CSS headers use the native REGION form, not decorative -- or /* */ rules'
    }

    It 'leaves no blank line immediately after a native SQL or CSS REGION marker' {
        $findings = @()
        foreach ($file in Get-ConsistencySourceFile | Where-Object Extension -in @('.sql', '.css')) {
            $text = Get-ConsistencySourceText -Path $file.FullName
            foreach ($match in [regex]::Matches($text, $script:SqlCssRegionBlankPattern)) {
                $findings += Format-SourceMatch -File $file -Text $text -Match $match
            }
        }
        $findings | Should -BeNullOrEmpty -Because 'a native SQL or CSS REGION marker belongs directly to the block it names'
    }

    It 'uses the canonical recurring REGION vocabulary' {
        $pattern = '(?m)^[ \t]*(?:#|//)[ \t]*---[ \t]+REGION:[ \t]*(?:Install logging|Storage dirs|Cleanup temporary files|Log level from the environment|Elevation notice|Newer versions report|Initialize|Single-instance lock[ \t]*\([^)\r\n]*\)|[^\r\n]*pointer transport[^\r\n]*)[ \t]*$'
        $findings = @()
        foreach ($file in Get-ConsistencySourceFile) {
            $text = Get-ConsistencySourceText -Path $file.FullName
            foreach ($match in [regex]::Matches($text, $pattern)) {
                $findings += Format-SourceMatch -File $file -Text $text -Match $match
            }
        }
        $findings | Should -BeNullOrEmpty -Because 'recurring blocks use the canonical names documented in source-consistency.md'
    }

    It 'uses native HTML REGION syntax' {
        $findings = @()
        foreach ($file in Get-ConsistencySourceFile | Where-Object Extension -eq '.html') {
            $text = Get-ConsistencySourceText -Path $file.FullName
            foreach ($match in [regex]::Matches($text, '(?m)^[ \t]*<!--[ \t]*---[ \t]+REGION:')) {
                $findings += Format-SourceMatch -File $file -Text $text -Match $match
            }
        }
        $findings | Should -BeNullOrEmpty -Because 'HTML comments use <!-- REGION: ... --> natively'
    }

    It 'keeps comment-based help inside a function when a REGION precedes it' {
        $pattern = '(?m)^[ \t]*# --- REGION:[^\r\n]+\r?\n(?:(?:[ \t]*#(?! --- REGION:)[^\r\n]*)?[ \t]*\r?\n)*[ \t]*<\#(?:(?!#>)[\s\S])*?#>[ \t]*\r?\n[ \t]*function[ \t]+'
        $findings = @()
        foreach ($file in Get-ConsistencySourceFile | Where-Object Extension -in @('.ps1', '.psm1')) {
            $text = Get-ConsistencySourceText -Path $file.FullName
            foreach ($match in [regex]::Matches($text, $pattern)) {
                $findings += Format-SourceMatch -File $file -Text $text -Match $match
            }
        }
        $findings | Should -BeNullOrEmpty -Because 'help discovery requires function help before attributes and param inside the function body'
    }

    It 'leaves no outside help block above a function that has its own help' {
        # A help block that ends within one blank line of a function becomes
        # that function's help even when the body opens with help of its own,
        # so a stray block silently replaces the real help. Two blank lines
        # end that association. Only the leading help of a body counts as its
        # own; a nested function's help does not.
        $helpPattern = '(?m)^[ \t]*(?:<#)?[ \t]*\.SYNOPSIS'
        $findings = @()
        foreach ($file in Get-ConsistencySourceFile | Where-Object Extension -in @('.ps1', '.psm1')) {
            $text = Get-ConsistencySourceText -Path $file.FullName
            if ($text -notmatch $helpPattern -or
                $text -notmatch '#>[ \t]*\r?\n(?:[ \t]*\r?\n)?[ \t]*(?:function|filter)[ \t]') { continue }
            $tokens = $null
            $parseErrors = $null
            $ast = [Management.Automation.Language.Parser]::ParseInput(
                $text, [ref]$tokens, [ref]$parseErrors)
            $blocks = @($tokens | Where-Object {
                $_.Kind -eq 'Comment' -and $_.Text.StartsWith('<#') -and $_.Text -match $helpPattern
            })
            if ($blocks.Count -eq 0) { continue }
            foreach ($function in $ast.FindAll({
                param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst]
            }, $true)) {
                $functionStart = $function.Extent.StartOffset
                $outside = @($blocks | Where-Object {
                    $blockEnd = $_.Extent.EndOffset
                    $_.Extent.EndLineNumber -ge $function.Extent.StartLineNumber - 2 -and
                    $_.Extent.EndLineNumber -lt $function.Extent.StartLineNumber -and
                    -not ($tokens | Where-Object {
                        $_.Extent.StartOffset -ge $blockEnd -and
                        $_.Extent.StartOffset -lt $functionStart -and
                        $_.Kind -ne 'NewLine'
                    })
                })
                if ($outside.Count -eq 0) { continue }
                $bodyStart = $function.Body.Extent.StartOffset
                $firstCode = $tokens | Where-Object {
                    $_.Extent.StartOffset -gt $bodyStart -and $_.Kind -notin @('Comment', 'NewLine', 'LineContinuation')
                } | Select-Object -First 1
                $inside = @($blocks | Where-Object {
                    $_.Extent.StartOffset -gt $bodyStart -and $_.Extent.StartOffset -lt $firstCode.Extent.StartOffset
                })
                if ($inside.Count -gt 0) {
                    $findings += "$($file.FullName):$($function.Extent.StartLineNumber): $($function.Name)"
                }
            }
        }
        $findings | Should -BeNullOrEmpty -Because 'Get-Help takes an adjacent outside block over the function''s own help'
    }

    It 'keeps parameter descriptions out of metadata and on their own help lines' {
        $findings = @()
        foreach ($file in Get-ConsistencySourceFile | Where-Object Extension -in @('.ps1', '.psm1')) {
            $text = Get-ConsistencySourceText -Path $file.FullName
            # Most files have neither form; parse only candidates to exclude
            # fixture strings without walking every function in the workspace.
            if ($text -notmatch '(?m)^[ \t]*\.PARAMETER[ \t]+\S+[ \t]+\S' -and
                $text -notmatch '(?is)<#PSScriptInfo\b(?:(?!#>)[\s\S])*?\n[ \t]*\.PARAMETER\b') { continue }
            $tokens = $null
            $parseErrors = $null
            $ast = [Management.Automation.Language.Parser]::ParseInput(
                $text, [ref]$tokens, [ref]$parseErrors)
            foreach ($token in $tokens | Where-Object Kind -EQ Comment) {
                if ($token.Text -match '(?is)^<#PSScriptInfo\b.*?\n[ \t]*\.PARAMETER\b') {
                    $findings += "$($file.FullName):$($token.Extent.StartLineNumber): parameter help inside PSScriptInfo"
                }
            }
            $helpBodies = @($ast) + @($ast.FindAll({
                param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst]
            }, $true) | ForEach-Object Body)
            foreach ($body in $helpBodies) {
                $help = $body.GetHelpContent()
                if ($null -eq $help) { continue }
                foreach ($name in $help.Parameters.Keys) {
                    if ($name -match '\s') {
                        $findings += "$($file.FullName):$($body.Extent.StartLineNumber): malformed parameter help '$name'"
                    }
                }
            }
        }
        $findings | Should -BeNullOrEmpty -Because 'PowerShell treats the entire .PARAMETER line as the parameter name and ignores metadata as command help'
    }

    It 'discovers documented parameters in <Path>' -TestCases @(
        @{ Path = 'operate/Debug-TestSequence.ps1' },
        @{ Path = 'operate/Invoke-ProjectCycle.ps1' },
        @{ Path = 'operate/Start-TestRunner.ps1' },
        @{ Path = 'operate/Test-CachingProxy.ps1' },
        @{ Path = 'framework/runner/modules/Invoke-InnerRunner.ps1' },
        @{ Path = 'operate/service/Start-CacheVM.ps1' },
        @{ Path = 'operate/service/Start-ExtensionService.ps1' },
        @{ Path = 'operate/service/Start-StashVM.ps1' },
        @{ Path = 'operate/service/Stop-CacheVM.ps1' },
        @{ Path = 'operate/service/Stop-StashVM.ps1' }
    ) {
        param($Path)
        $tokens = $null
        $parseErrors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $script:RepoRoot $Path), [ref]$tokens, [ref]$parseErrors)
        $parseErrors | Should -BeNullOrEmpty
        $help = $ast.GetHelpContent()
        $help | Should -Not -BeNullOrEmpty
        $help.Parameters.Count | Should -BeGreaterThan 0
        $declared = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        foreach ($name in $help.Parameters.Keys) {
            $declared | Should -Contain $name -Because 'every documented parameter must map to a callable parameter'
            $help.Parameters[$name] | Should -Not -BeNullOrEmpty
        }
    }

    It 'discovers pseudo-locale help in every service entrypoint' {
        $paths = @(foreach ($service in 'Cache', 'DownloadAgent', 'PoolControl', 'Stash') {
            Join-Path $script:RepoRoot "operate/service/Start-${service}VM.ps1"
        }) + @(foreach ($hostKind in 'windows.hyper-v', 'macos.utm', 'ubuntu.kvm') {
            foreach ($service in 'caching-proxy', 'download-agent', 'pool-control', 'stash') {
                Join-Path $script:RepoRoot "framework/host/$hostKind/guest.$service-service/New-GuestVM.ps1"
            }
        })
        foreach ($path in $paths) {
            $tokens = $null
            $parseErrors = $null
            $ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$parseErrors)
            $parseErrors | Should -BeNullOrEmpty
            $help = $ast.GetHelpContent()
            $help | Should -Not -BeNullOrEmpty -Because "$path needs discoverable script help"
            $help.Parameters['ALLOWPSEUDOLOCALE'] | Should -Not -BeNullOrEmpty -Because "$path documents its locale switch in command help"
        }
    }

    It 'keeps both short-link entry pages identical' {
        Confirm-SiblingCheckout -Path $script:LinkRoot
        (Get-Content (Join-Path $script:LinkRoot 'index.html') -Raw) |
            Should -BeExactly (Get-Content (Join-Path $script:LinkRoot '404.html') -Raw)
    }
}

Describe 'Host scripts keep the console to outcomes and hand each refusal to their caller' {
    BeforeAll {
        Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.Assert.psm1') -Force -Global -DisableNameChecking
        $script:HyperVRoot = Join-Path $script:RepoRoot 'framework/host/windows.hyper-v'
        $script:HyperVScript = @(Get-ChildItem -LiteralPath $script:HyperVRoot -Recurse -File -Include '*.ps1', '*.psm1' |
                ForEach-Object FullName | Sort-Object)

        # How a Hyper-V script says that it needs elevation: the catalog line,
        # or the literal English the workload builders write beside it.
        $script:ElevationRequirement = @('host.operator_3e3de8bf7b8f6ba1', 'This script requires elevation (Run as Administrator).')

        function Get-ElevationRequirementNode {
            param([Parameter(Mandatory)][Management.Automation.Language.Ast]$Ast)
            $wanted = $script:ElevationRequirement
            @($Ast.FindAll({
                        param($node)
                        ($node -is [Management.Automation.Language.StringConstantExpressionAst] -or
                        $node -is [Management.Automation.Language.ExpandableStringExpressionAst]) -and $node.Value -cin $wanted
                    }.GetNewClosure(), $true))
        }

        # The refusal that holds a node: the body of an if clause whose
        # condition negates the Administrator role test. $null means an
        # elevated run reaches the node too.
        function Get-NotElevatedBranch {
            param([Parameter(Mandatory)][Management.Automation.Language.Ast]$Node)
            for ($parent = $Node.Parent; $parent; $parent = $parent.Parent) {
                if ($parent -isnot [Management.Automation.Language.IfStatementAst]) { continue }
                foreach ($clause in $parent.Clauses) {
                    $body = $clause.Item2
                    if ($Node.Extent.StartOffset -lt $body.Extent.StartOffset -or $Node.Extent.EndOffset -gt $body.Extent.EndOffset) { continue }
                    $condition = $clause.Item1.Extent.Text
                    if ($condition -match '^\s*-not\b' -and $condition -match 'IsInRole|Test-AdministratorAccess') { return $body }
                }
            }
            return $null
        }

        # A Write-Error that its own block follows with exit reports a refusal,
        # and the exit code is what the caller reads. A launcher runs some of
        # these scripts in its own process, where an inherited 'Stop' turns a
        # plain Write-Error into a thrown error that skips the exit.
        function Get-RefusalWriteError {
            param([Parameter(Mandatory)][string]$Path)
            $ast = Get-YurunaTestFileAst -Path $Path
            $relative = [IO.Path]::GetRelativePath($script:RepoRoot, $Path).Replace('\', '/')
            $blocks = $ast.FindAll({
                    param($node)
                    $node -is [Management.Automation.Language.StatementBlockAst] -or $node -is [Management.Automation.Language.NamedBlockAst]
                }, $true)
            foreach ($block in $blocks) {
                $statements = @($block.Statements)
                for ($index = 0; $index -lt $statements.Count; $index++) {
                    $statement = $statements[$index]
                    if ($statement -isnot [Management.Automation.Language.PipelineAst] -or $statement.PipelineElements.Count -ne 1) { continue }
                    $command = $statement.PipelineElements[0]
                    if ($command -isnot [Management.Automation.Language.CommandAst] -or $command.GetCommandName() -ne 'Write-Error') { continue }
                    $exits = @($statements | Select-Object -Skip ($index + 1) | Where-Object { $_ -is [Management.Automation.Language.ExitStatementAst] })
                    if ($exits.Count -eq 0) { continue }
                    $action = Get-YurunaTestCommandArgumentAst -Command $command -Name 'ErrorAction'
                    [pscustomobject]@{
                        Site      = "${relative}:$($statement.Extent.StartLineNumber)"
                        Continues = $action -is [Management.Automation.Language.StringConstantExpressionAst] -and $action.Value -eq 'Continue'
                    }
                }
            }
        }
    }

    It 'states the elevation requirement of <Script> only as the opening of its refusal' -ForEach @(
        @{ Script = 'framework/host/windows.hyper-v/guest.caching-proxy-service/Initialize-GuestImage.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.stash-service/Initialize-GuestImage.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.pool-control-service/Initialize-GuestImage.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.download-agent-service/Initialize-GuestImage.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.caching-proxy-service/New-GuestVM.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.stash-service/New-GuestVM.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.pool-control-service/New-GuestVM.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.download-agent-service/New-GuestVM.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.windows.11/Initialize-GuestImage.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.windows.11/New-GuestVM.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.amazon.linux.2023/Initialize-GuestImage.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.amazon.linux.2023/New-GuestVM.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/modules/Initialize-UbuntuServerImage.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/modules/New-UbuntuServerVM.ps1' }
    ) {
        $nodes = Get-ElevationRequirementNode -Ast (Get-YurunaTestFileAst -Path (Join-Path $script:RepoRoot $Script))
        $nodes.Count | Should -BeGreaterThan 0 -Because "$Script tells a caller that is not elevated what it needs"
        foreach ($node in $nodes) {
            $branch = Get-NotElevatedBranch -Node $node
            $branch | Should -Not -BeNullOrEmpty -Because "$Script line $($node.Extent.StartLineNumber) runs before the role test, so an elevated run prints it"
            $first = @($branch.Statements)[0]
            ($node.Extent.StartOffset -ge $first.Extent.StartOffset -and $node.Extent.EndOffset -le $first.Extent.EndOffset) |
                Should -BeTrue -Because "$Script opens its refusal with the requirement, ahead of the remedy"
        }
    }

    It 'states the elevation requirement in no Hyper-V script where an elevated run reaches it' {
        $stated = 0
        $outside = @(foreach ($path in $script:HyperVScript) {
                foreach ($node in Get-ElevationRequirementNode -Ast (Get-YurunaTestFileAst -Path $path)) {
                    $stated++
                    if (-not (Get-NotElevatedBranch -Node $node)) {
                        '{0}:{1}' -f [IO.Path]::GetRelativePath($script:RepoRoot, $path).Replace('\', '/'), $node.Extent.StartLineNumber
                    }
                }
            })
        $stated | Should -BeGreaterOrEqual 14 -Because 'every Hyper-V script that requires elevation still says so when it refuses'
        $outside | Should -BeNullOrEmpty -Because 'a requirement printed outside the refusal reads as a failure on a run that succeeded'
    }

    It 'writes the Hyper-V disk folder of the <Service> image on the verbose stream' -ForEach @(
        @{ Service = 'caching-proxy-service' }, @{ Service = 'stash-service' },
        @{ Service = 'pool-control-service' }, @{ Service = 'download-agent-service' }
    ) {
        $ast = Get-YurunaTestFileAst -Path (Join-Path $script:RepoRoot "framework/host/windows.hyper-v/guest.$Service/Initialize-GuestImage.ps1")
        $key = $ast.Find({
                param($node)
                $node -is [Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -ceq 'host.operator_2dfa662521f0753f'
            }, $true)
        $key | Should -Not -BeNullOrEmpty -Because 'the wrapper still names the folder the image lands in'
        $writer = $key.Parent
        while ($writer -and -not ($writer -is [Management.Automation.Language.CommandAst] -and $writer.GetCommandName() -ne 'Format-YurunaOperatorMessage')) {
            $writer = $writer.Parent
        }
        $writer.GetCommandName() | Should -BeExactly 'Write-Verbose' -Because 'the launcher runs the wrapper in its own process, where the success stream reaches the console at every log level'
    }

    It 'writes to the success stream from the <HostKind> <Service> image wrapper only when it refuses' -ForEach @(
        foreach ($hostKind in 'windows.hyper-v', 'ubuntu.kvm', 'macos.utm') {
            foreach ($service in 'caching-proxy-service', 'stash-service', 'pool-control-service', 'download-agent-service') {
                @{ HostKind = $hostKind; Service = $service }
            }
        }
    ) {
        $path = Join-Path $script:RepoRoot "framework/host/$HostKind/guest.$Service/Initialize-GuestImage.ps1"
        $ast = Get-YurunaTestFileAst -Path $path
        $writes = @($ast.FindAll({
                    param($node)
                    $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Write-Output'
                }, $true))
        foreach ($write in $writes) {
            $block = $write.Parent
            while ($block -and $block -isnot [Management.Automation.Language.StatementBlockAst] -and $block -isnot [Management.Automation.Language.NamedBlockAst]) {
                $block = $block.Parent
            }
            $last = @($block.Statements)[-1]
            $refuses = $last -is [Management.Automation.Language.ExitStatementAst] -and $last.Pipeline -and $last.Pipeline.Extent.Text -ne '0'
            $refuses | Should -BeTrue -Because "line $($write.Extent.StartLineNumber) of $HostKind/guest.$Service/Initialize-GuestImage.ps1 prints on a fetch that succeeds"
        }
    }

    It 'lets every refusal of <Script> reach its exit under a caller that stops on errors' -ForEach @(
        @{ Script = 'framework/host/windows.hyper-v/guest.caching-proxy-service/Initialize-GuestImage.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.stash-service/Initialize-GuestImage.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.pool-control-service/Initialize-GuestImage.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.download-agent-service/Initialize-GuestImage.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.caching-proxy-service/New-GuestVM.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.stash-service/New-GuestVM.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.pool-control-service/New-GuestVM.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.download-agent-service/New-GuestVM.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.windows.11/Initialize-GuestImage.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.windows.11/New-GuestVM.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.amazon.linux.2023/Initialize-GuestImage.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/guest.amazon.linux.2023/New-GuestVM.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/modules/Initialize-UbuntuServerImage.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/modules/New-UbuntuServerVM.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/Enable-TestAutomation.ps1' }
        @{ Script = 'framework/host/windows.hyper-v/Disable-TestAutomation.ps1' }
    ) {
        $refusals = @(Get-RefusalWriteError -Path (Join-Path $script:RepoRoot $Script))
        $refusals.Count | Should -BeGreaterThan 0 -Because "$Script reports at least one refusal before it exits"
        @($refusals | Where-Object { -not $_.Continues } | ForEach-Object Site) |
            Should -BeNullOrEmpty -Because 'each Write-Error ahead of an exit binds -ErrorAction Continue, so the exit code still reaches the caller'
    }

    It 'binds -ErrorAction Continue to every Write-Error that a <HostKind> script follows with exit' -ForEach @(
        @{ HostKind = 'windows.hyper-v'; Floor = 70 }
        @{ HostKind = 'ubuntu.kvm'; Floor = 110 }
        @{ HostKind = 'macos.utm'; Floor = 110 }
    ) {
        $scripts = @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot "framework/host/$HostKind") -Recurse -File -Include '*.ps1', '*.psm1' |
                ForEach-Object FullName | Sort-Object)
        $refusals = @(foreach ($path in $scripts) { Get-RefusalWriteError -Path $path })
        $refusals.Count | Should -BeGreaterOrEqual $Floor -Because "the $HostKind scripts report their refusals before they exit"
        @($refusals | Where-Object { -not $_.Continues } | ForEach-Object Site) |
            Should -BeNullOrEmpty -Because 'a Write-Error that throws under a caller''s Stop preference skips the exit and the caller''s own failure handling'
    }
}

Describe 'Consistency source inventory' {
    It 'enrolls <Path>' -TestCases @(
        @{ Path = 'framework/tools/check.cjs' },
        @{ Path = 'framework/tools/check.test.cjs' },
        @{ Path = 'src/module.mjs' },
        @{ Path = 'src/component.tsx' },
        @{ Path = 'src/component.jsx' },
        @{ Path = 'src/config.ts' },
        @{ Path = 'framework/localization/generated/powershell/en-US.psd1' },
        @{ Path = 'framework/runner/status/yuruna.common.css' },
        @{ Path = 'example/text-to-sql/db/schema.sql' },
        @{ Path = 'db/migrations/001-init.sql' },
        @{ Path = 'components/site/Dockerfile' },
        @{ Path = 'components/site/Dockerfile.debug' },
        @{ Path = 'framework/tools/githooks/pre-commit' },
        @{ Path = 'framework/tools\githooks\pre-push' },
        @{ Path = '.gitattributes' },
        @{ Path = '.gitignore' },
        @{ Path = 'framework/deployment/resources/localhost/registry/localhost-registry.tf' },
        @{ Path = 'config/environment.tfvars' },
        @{ Path = 'config/settings.toml' },
        @{ Path = 'test/runtime.ps1' },
        @{ Path = 'test/binocular.ps1' }
    ) {
        param($Path)
        Test-ConsistencySourcePath -Path $Path | Should -BeTrue
    }

    It 'excludes <Path>' -TestCases @(
        @{ Path = 'docs/source-consistency.md' },
        @{ Path = 'fixtures/source.patch' },
        @{ Path = 'assets/image.png' },
        @{ Path = 'node_modules/example/script.cjs' },
        @{ Path = 'src/vendor/script.mjs' },
        @{ Path = 'src/bin/module.ps1' },
        @{ Path = 'src/obj/module.ps1' },
        @{ Path = 'data/runtime/generated.ps1' },
        @{ Path = '.test-results/generated.ps1' },
        @{ Path = '.test-results/generated.sql' },
        @{ Path = 'data\runtime\generated.ps1' }
    ) {
        param($Path)
        Test-ConsistencySourcePath -Path $Path | Should -BeFalse
    }

    It 'audits the maintained Dockerfile and Git hook blocks' {
        $paths = @(Get-ConsistencySourceFile | ForEach-Object FullName)
        $paths | Should -Contain (Join-Path $script:RepoRoot '.gitattributes')
        foreach ($relative in 'example/website/components/frontend/website/Dockerfile', 'tools/githooks/pre-commit') {
            $paths | Should -Contain (Join-Path $script:ProjectRoot $relative)
        }
    }
}

Describe 'SQL and CSS divider fixtures' {
    It 'flags <Name>' -ForEach @(
        @{ Name = 'a SQL legacy title'; Text = '-- -- Reference tables -----' },
        @{ Name = 'a SQL rule line'; Text = '-- ---------------------------------------------' },
        @{ Name = 'a SQL title with a trailing rule'; Text = '-- Core entities ------------------------' },
        @{ Name = 'a CSS legacy title'; Text = '/* -- Page header -------------------------------------------------------- */' },
        @{ Name = 'a CSS rule opener'; Text = '/* --------------------------------------------------------------------------' },
        @{ Name = 'a CSS trailing rule'; Text = '/* ---------- header chrome (both windows) ---------- */' },
        @{ Name = 'a CSS equals-rule banner'; Text = '/* ===========================================================================' },
        @{ Name = 'a CSS title with a trailing equals rule'; Text = '/* === end page chrome ====================================================== */' },
        @{ Name = 'a CSS rule that closes a comment'; Text = '   -------------------------------------------------------------------------- */' }
    ) {
        param($Name, $Text)
        $null = $Name
        [regex]::IsMatch($Text, $script:SqlCssDividerPattern) | Should -BeTrue
    }

    It 'leaves <Name> alone' -ForEach @(
        @{ Name = 'a SQL native region'; Text = '-- --- REGION: Reference tables' },
        @{ Name = 'a SQL prose comment'; Text = '-- Yuruna Text-to-SQL example schema: a small SaaS-style' },
        @{ Name = 'a CSS native region'; Text = '/* REGION: Page header */' },
        @{ Name = 'a CSS custom property in prose'; Text = '/* --fg-header is white and stays white here, in both color schemes */' },
        @{ Name = 'a CSS comment that closes on prose'; Text = '   same header direction. */' }
    ) {
        param($Name, $Text)
        $null = $Name
        [regex]::IsMatch($Text, $script:SqlCssDividerPattern) | Should -BeFalse
    }

    It 'flags a blank line after <Name>' -ForEach @(
        @{ Name = 'a SQL region'; Text = "-- --- REGION: Seed data`n`nINSERT INTO geography VALUES (1);" },
        @{ Name = 'a CSS region'; Text = "/* REGION: Page header */`r`n`r`n.page-header { color: red; }" }
    ) {
        param($Name, $Text)
        $null = $Name
        [regex]::IsMatch($Text, $script:SqlCssRegionBlankPattern) | Should -BeTrue
    }

    It 'accepts a region directly followed by content for <Name>' -ForEach @(
        @{ Name = 'a SQL region'; Text = "-- --- REGION: Seed data`nINSERT INTO geography VALUES (1);" },
        @{ Name = 'a CSS region'; Text = "/* REGION: Page header */`n.page-header { color: red; }" }
    ) {
        param($Name, $Text)
        $null = $Name
        [regex]::IsMatch($Text, $script:SqlCssRegionBlankPattern) | Should -BeFalse
    }
}

Describe 'Documentation region guard fixtures' {
    It 'accepts a heading-specific region in <Kind> comments' -ForEach @(
        @{ Kind='shell'; Text='# --- REGION: https://yuruna.link/42e220c4-000a' },
        @{ Kind='Go'; Text='// --- REGION: https://yuruna.link/42e220c4-000a' },
        @{ Kind='SQL'; Text='-- --- REGION: https://yuruna.link/42e220c4-000a' },
        @{ Kind='XML'; Text='<!-- REGION: https://yuruna.link/42e220c4-000a -->' },
        @{ Kind='CSS'; Text='/* REGION: https://yuruna.link/42e220c4-000a */' }
    ) {
        @(Get-DocumentationRegionViolation -Text $Text).Count | Should -Be 0
    }

    It 'rejects a documentation REGION using <Kind>' -ForEach @(
        @{ Kind='only a file id'; Text='# --- REGION: https://yuruna.link/42e220c4' },
        @{ Kind='a mnemonic alias'; Text='// --- REGION: https://yuruna.link/network' },
        @{ Kind='a title fragment'; Text='<!-- REGION: https://yuruna.link/42e220c4#region-conventions -->' },
        @{ Kind='an external URL'; Text='/* REGION: https://example.com/42e220c4-000a */' }
    ) {
        @(Get-DocumentationRegionViolation -Text $Text).Count | Should -Be 1
    }

    It 'leaves an ordinary header link outside documentation regions' {
        @(Get-DocumentationRegionViolation -Text '# See https://yuruna.link/42e220c4').Count | Should -Be 0
    }
}

Describe 'Sequence region guard fixtures' {
    It 'accepts <Name>' -TestCases @(
        @{ Name = 'a guestPrerequisites region'; Text = "# --- REGION: guestPrerequisites`nguestPrerequisites: {}" },
        @{ Name = 'ordinary documentation beside a component region'; Text = "# --- REGION: component`n# See https://yuruna.link/42e220c4-0011`n# Console readiness.`ncomponent: []" },
        @{ Name = 'CRLF and a workload region'; Text = "# --- REGION: workload`r`nworkload: []`r`n" }
    ) {
        param($Name, $Text)
        $null = $Name
        @(Get-SequenceRegionFinding -Text $Text) | Should -BeNullOrEmpty
    }

    It 'rejects <Name>' -TestCases @(
        @{ Name = 'an unmarked guestPrerequisites'; Text = 'guestPrerequisites: {}' },
        @{ Name = 'an unmarked component'; Text = 'component: []' },
        @{ Name = 'an unmarked workload'; Text = 'workload: []' },
        @{ Name = 'different marker case'; Text = "# --- REGION: GuestPrerequisites`nguestPrerequisites: {}" },
        @{ Name = 'a variable region'; Text = "# --- REGION: variables`nvariables: {}" },
        @{ Name = 'an action region'; Text = "# --- REGION: action`n- action: waitForText" },
        @{ Name = 'a nested component region'; Text = "  # --- REGION: component`n  component: []" },
        @{ Name = 'a documentation link as a structural region'; Text = "# --- REGION: https://yuruna.link/42e220c4-0011`ncomponent: []" },
        @{ Name = 'a blank line after the region'; Text = "# --- REGION: component`n`ncomponent: []" },
        @{ Name = 'a blank line after its documentation'; Text = "# --- REGION: component`n# See https://yuruna.link/42e220c4-0011`n`ncomponent: []" },
        @{ Name = 'a region introducing the wrong key'; Text = "# --- REGION: guestPrerequisites`ncomponent: []" },
        @{ Name = 'a region without a block'; Text = '# --- REGION: workload' }
    ) {
        param($Name, $Text)
        $null = $Name
        @(Get-SequenceRegionFinding -Text $Text).Count | Should -BeGreaterThan 0
    }
}

Describe 'Structural region guard fixtures' {
    It 'compares the exact marker across ordinary comments for <Name>' -TestCases @(
        @{ Name = 'YAML quoted key'; Kind = 'Yaml'; Region = 'network'; Marker = 'network'; Text = "# --- REGION: network`n# Inline constraint`n# See https://yuruna.link/42e220c4-0006`n'network' : {}" },
        @{ Name = 'YAML indented comment'; Kind = 'Yaml'; Region = 'Wrong'; Marker = 'network'; Text = "# --- REGION: Wrong`n  # Inline constraint`nnetwork: {}" },
        @{ Name = 'YAML quoted spaces and colon'; Kind = 'Yaml'; Region = 'network settings: local'; Marker = 'network settings: local'; Text = "# --- REGION: network settings: local`n  # Inline constraint`n'network settings: local': {}" },
        @{ Name = 'YAML escaped single quote'; Kind = 'Yaml'; Region = "user's settings"; Marker = "user's settings"; Text = "# --- REGION: user's settings`n'user''s settings': {}" },
        @{ Name = 'YAML escaped double quote'; Kind = 'Yaml'; Region = 'network "settings"'; Marker = 'network "settings"'; Text = ('# --- REGION: network "settings"' + "`n" + '"network \"settings\"": {}') },
        @{ Name = 'INI indented comment'; Kind = 'Ini'; Region = '[service]'; Marker = '[Service]'; Text = "# --- REGION: [service]`n  ; Inline constraint`n[Service]" },
        @{ Name = 'YAML case mismatch'; Kind = 'Yaml'; Region = 'Network'; Marker = 'network'; Text = "# --- REGION: Network`n# Inline constraint`nnetwork: {}" },
        @{ Name = 'YAML nested quoted key with CRLF'; Kind = 'Yaml'; Region = 'Network'; Marker = 'network'; Text = "  # --- REGION: Network`r`n  # Inline constraint`r`n  `"network`": {}" },
        @{ Name = 'INI semicolon comment'; Kind = 'Ini'; Region = '[service]'; Marker = '[Service]'; Text = "# --- REGION: [service]`n; Inline constraint`n[Service]" },
        @{ Name = 'INI hash comment'; Kind = 'Ini'; Region = '[Service]'; Marker = '[Service]'; Text = "# --- REGION: [Service]`n# Inline constraint`n[Service]" },
        @{ Name = 'HTML ordinary comment'; Kind = 'Html'; Region = 'Main'; Marker = 'main'; Text = "<!-- REGION: Main -->`n<!-- Inline constraint -->`n<main>" },
        @{ Name = 'HTML link and CRLF'; Kind = 'Html'; Region = 'main'; Marker = 'main'; Text = "<!-- REGION: main -->`r`n<!-- See https://yuruna.link/42e220c4-000a -->`r`n<main>" },
        @{ Name = 'plist key comment'; Kind = 'Xml'; Region = 'Name'; Marker = 'name'; Text = "<!-- REGION: Name -->`n<!-- Inline constraint -->`n<key>name</key>" },
        @{ Name = 'XML element comment'; Kind = 'Xml'; Region = 'settings'; Marker = 'settings'; Text = "<!-- REGION: settings -->`n<!-- Inline constraint -->`n<settings>" }
    ) {
        param($Kind, $Region, $Marker, $Text)
        $regionMatches = @(Get-StructuralRegionMatch -Text $Text -Kind $Kind)
        $regionMatches.Count | Should -Be 1
        $regionMatches[0].Name | Should -BeExactly $Region
        $regionMatches[0].Marker | Should -BeExactly $Marker
        ($regionMatches[0].Name -cne $regionMatches[0].Marker) | Should -Be ($Region -cne $Marker)
    }

    It 'does not bridge another block for <Name>' -TestCases @(
        @{ Name = 'YAML blank line'; Kind = 'Yaml'; ExpectedCount = 0; Text = "# --- REGION: Outer`n`nnetwork: {}" },
        @{ Name = 'YAML changed indentation'; Kind = 'Yaml'; ExpectedCount = 0; Text = "# --- REGION: Outer`n  network: {}" },
        @{ Name = 'YAML second region'; Kind = 'Yaml'; ExpectedCount = 1; Text = "# --- REGION: Outer`n# --- REGION: network`nnetwork: {}" },
        @{ Name = 'INI blank line'; Kind = 'Ini'; ExpectedCount = 0; Text = "# --- REGION: Outer`n`n[Service]" },
        @{ Name = 'INI second region'; Kind = 'Ini'; ExpectedCount = 1; Text = "# --- REGION: Outer`n# --- REGION: [Service]`n[Service]" },
        @{ Name = 'HTML blank line'; Kind = 'Html'; ExpectedCount = 0; Text = "<!-- REGION: Outer -->`n`n<main>" },
        @{ Name = 'HTML second region'; Kind = 'Html'; ExpectedCount = 1; Text = "<!-- REGION: Outer -->`n<!-- REGION: main -->`n<main>" },
        @{ Name = 'XML blank line'; Kind = 'Xml'; ExpectedCount = 0; Text = "<!-- REGION: Outer -->`n`n<key>Name</key>" },
        @{ Name = 'XML second region'; Kind = 'Xml'; ExpectedCount = 1; Text = "<!-- REGION: Outer -->`n<!-- REGION: Name -->`n<key>Name</key>" }
    ) {
        param($Kind, $Text, $ExpectedCount)
        $regionMatches = @(Get-StructuralRegionMatch -Text $Text -Kind $Kind)
        $regionMatches.Count | Should -Be $ExpectedCount
        foreach ($match in $regionMatches) {
            $match.Name | Should -Not -BeExactly 'Outer'
        }
    }
}

Describe 'Stable documentation anchors beside legacy aliases' {
    BeforeAll {
        $path = Join-Path $script:RepoRoot 'framework/tools/Sync-DocumentAnchor.ps1'
        $ast = [Management.Automation.Language.Parser]::ParseFile((Resolve-ConsistencyWorkflowPath $path), [ref]$null, [ref]$null)
        $definition = $ast.Find({ param($n)
            $n -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $n.Name -eq 'Get-ExistingAnchor'
        }, $true)
        . ([scriptblock]::Create($definition.Extent.Text))
        $script:AnchorPattern = '^<a id="(42[0-9a-f]{6})-([0-9a-f]{4})"></a>$'
    }

    It 'preserves the original id when a legacy alias precedes a heading' {
        $lines = @('<a id="42abcdef-0003"></a>', '', '<a id="old-heading"></a>', '', '## Current heading')
        $found = Get-ExistingAnchor -Line $lines -HeadingIndex 4
        $found.File | Should -Be '42abcdef'
        $found.Anchor | Should -Be '0003'
        $found.Index | Should -Be 0
    }

    It 'does not take an id across intervening document content' {
        $lines = @('<a id="42abcdef-0003"></a>', 'A paragraph.', '', '## New heading')
        Get-ExistingAnchor -Line $lines -HeadingIndex 3 | Should -BeNullOrEmpty
    }

    It 'preserves a title anchor below the first H1 with <Layout>' -TestCases @(
        @{ Layout = 'no blank lines'; Lines = @('# Title', '<a id="42abcdef-0001"></a>', 'Purpose.'); Index = 1 },
        @{ Layout = 'blank lines'; Lines = @('# Title', '', '<a id="42abcdef-0001"></a>', '', 'Purpose.'); Index = 2 },
        @{ Layout = 'a legacy title alias'; Lines = @('# Title', '', '<a id="42abcdef-0001"></a>', '<a id="old-title"></a>', '', 'Purpose.'); Index = 2 },
        @{ Layout = 'no introductory text'; Lines = @('# Title', '', '<a id="42abcdef-0001"></a>'); Index = 2 }
    ) {
        param($Lines, $Index)
        $found = Get-ExistingAnchor -Line $Lines -HeadingIndex 0
        $found.File | Should -BeExactly '42abcdef'
        $found.Anchor | Should -BeExactly '0001'
        $found.Index | Should -Be $Index
    }

    It 'does not borrow a following anchor for <Layout>' -TestCases @(
        @{ Layout = 'a subsection'; Lines = @('## Title', '', '<a id="42abcdef-0001"></a>', '', 'Purpose.'); HeadingIndex = 0 },
        @{ Layout = 'a later H1'; Lines = @('Introduction.', '# Title', '', '<a id="42abcdef-0001"></a>', '', 'Purpose.'); HeadingIndex = 1 },
        @{ Layout = 'intervening prose'; Lines = @('# Title', '', 'Purpose.', '', '<a id="42abcdef-0001"></a>'); HeadingIndex = 0 },
        @{ Layout = 'the next section'; Lines = @('# Title', '', '<a id="42abcdef-0002"></a>', '', '## Section'); HeadingIndex = 0 },
        @{ Layout = 'the next section with a legacy alias'; Lines = @('# Title', '', '<a id="42abcdef-0002"></a>', '<a id="old-section"></a>', '', '## Section'); HeadingIndex = 0 }
    ) {
        param($Lines, $HeadingIndex)
        Get-ExistingAnchor -Line $Lines -HeadingIndex $HeadingIndex | Should -BeNullOrEmpty
    }
}

Describe 'Documentation anchor enrollment' {
    BeforeAll {
        $path = Join-Path $script:RepoRoot 'framework/tools/Sync-DocumentAnchor.ps1'
        $ast = [Management.Automation.Language.Parser]::ParseFile((Resolve-ConsistencyWorkflowPath $path), [ref]$null, [ref]$null)
        $definition = $ast.Find({ param($n)
            $n -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $n.Name -eq 'Get-SourceDocument'
        }, $true)
        . ([scriptblock]::Create($definition.Extent.Text))
    }

    It 'enrolls the documents in docs/ but not the changelog' {
        # Get-SourceDocument reads $RepoRoot from the scope that calls it.
        $RepoRoot = Join-Path $TestDrive 'enrollment'
        $null = New-Item -ItemType Directory -Path (Join-Path $RepoRoot 'docs') -Force
        foreach ($name in @('CHANGELOG.md', 'guide.md')) {
            [IO.File]::WriteAllText((Join-Path $RepoRoot "docs/$name"), "# $name`n")
        }
        $sources = @(Get-SourceDocument | Where-Object { $_.Repo -eq 'yuruna' } | ForEach-Object { $_.Source })
        $sources | Should -Contain 'docs/guide.md'
        $sources | Should -Not -Contain 'docs/CHANGELOG.md'
    }
}

Describe 'Explicit documentation anchor uniqueness' {
    It 'keeps IDs unique within each enrolled Markdown document' {
        $roots = @{ yuruna = $script:RepoRoot; 'yuruna-project' = $script:ProjectRoot; 'yuruna.link' = $script:LinkRoot }
        $paths = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $registry = Get-Content (Join-Path $script:RepoRoot 'framework/localization/manifests/doc-anchors.json') -Raw | ConvertFrom-Json
        foreach ($document in $registry.files | Where-Object { $roots.ContainsKey($_.repo) }) {
            $null = $paths.Add((Join-Path $roots[$document.repo] $document.source))
            foreach ($translation in $document.translations.PSObject.Properties) {
                $null = $paths.Add((Join-Path $roots[$document.repo] ([string]$translation.Value)))
            }
        }
        $translations = Get-Content (Join-Path $script:RepoRoot 'framework/localization/manifests/doc-translations.json') -Raw | ConvertFrom-Json
        foreach ($document in $translations.documents | Where-Object { $roots.ContainsKey($_.repo) }) {
            $null = $paths.Add((Join-Path $roots[$document.repo] $document.source))
            $null = $paths.Add((Join-Path $roots[$document.repo] $document.translated))
        }
        $null = $paths.Add((Join-Path $script:RepoRoot 'docs/source-consistency.md'))
        $null = $paths.Add((Join-Path $script:LinkRoot 'README.md'))
        $findings = @()
        foreach ($path in $paths | Sort-Object) {
            $path | Should -Exist
            foreach ($finding in Get-DuplicateDocumentationAnchorFinding -Text ([IO.File]::ReadAllText($path))) {
                $findings += "${path}:$($finding.Line): duplicate id '$($finding.Id)' (first at line $($finding.FirstLine))"
            }
        }
        $findings | Should -BeNullOrEmpty -Because 'an explicit ID identifies exactly one location inside a document'
    }

    It 'accepts <Name>' -TestCases @(
        @{ Name = 'distinct stable and legacy aliases'; Text = "<a id=`"42abcdef-0003`"></a>`n<a id=`"old-heading`"></a>`n## Heading" },
        @{ Name = 'case-distinct HTML IDs'; Text = '<a id="Topic"></a><a id="topic"></a>' },
        @{ Name = 'backtick fenced examples'; Text = '<a id="topic"></a>' + "`n" + '```html' + "`n" + '<a id="topic"></a>' + "`n" + '```' },
        @{ Name = 'a longer tilde fence with a shorter interior fence'; Text = "~~~~html`n<a id=`"topic`"></a>`n~~~`n<a id=`"topic`"></a>`n~~~~`n<a id=`"topic`"></a>" },
        @{ Name = 'inline code examples'; Text = '`<a id="topic"></a>` and `<a id="topic"></a>`' },
        @{ Name = 'HTML comments'; Text = "<!--`n<a id=`"topic`"></a>`n<a id=`"topic`"></a>`n-->`n<a id=`"topic`"></a>" },
        @{ Name = 'ID-like text inside other attributes'; Text = '<a title=''id="topic"'' id="first"></a><div title=''id="topic"'' id="second"></div>' },
        @{ Name = 'data-id attributes'; Text = '<div data-id="topic"></div><div data-id="topic"></div>' },
        @{ Name = 'an empty document'; Text = '' }
    ) {
        param($Name, $Text)
        $null = $Name
        @(Get-DuplicateDocumentationAnchorFinding -Text $Text) | Should -BeNullOrEmpty
    }

    It 'rejects <Name> and reports both locations' -TestCases @(
        @{ Name = 'repeated stable IDs on separate headings'; Text = "<a id=`"topic`"></a>`n## First`n<a id=`"topic`"></a>`n## Second"; Id = 'topic'; First = 1; Repeat = 3 },
        @{ Name = 'repeated heading-adjacent IDs'; Text = "<a id=`"42abcdef-0003`"></a>`n`n<a id=`"42abcdef-0003`"></a>`n`n## Heading"; Id = '42abcdef-0003'; First = 1; Repeat = 3 },
        @{ Name = 'repeated legacy aliases'; Text = "<a id=`"old-heading`"></a>`n<a id=`"old-heading`"></a>"; Id = 'old-heading'; First = 1; Repeat = 2 },
        @{ Name = 'mixed HTML tag, attribute case and quoting'; Text = "<a ID='topic'></a>`n<div id=topic></div>"; Id = 'topic'; First = 1; Repeat = 2 },
        @{ Name = 'repeated explicit Markdown heading IDs'; Text = "## First {#topic}`n## Second {#topic}"; Id = 'topic'; First = 1; Repeat = 2 },
        @{ Name = 'a Markdown ID repeated by HTML'; Text = "## First {#topic}`n<a id=`"topic`"></a>"; Id = 'topic'; First = 1; Repeat = 2 },
        @{ Name = 'equivalent HTML entity IDs'; Text = "<a id='topic&#45;one'></a>`n<div id=topic-one></div>"; Id = 'topic-one'; First = 1; Repeat = 2 },
        @{ Name = 'CRLF locations'; Text = "<a id=`"topic`"></a>`r`nA paragraph.`r`n<a id=`"topic`"></a>"; Id = 'topic'; First = 1; Repeat = 3 }
    ) {
        param($Name, $Text, $ID, $First, $Repeat)
        $null = $Name
        $found = @(Get-DuplicateDocumentationAnchorFinding -Text $Text)
        $found.Count | Should -Be 1
        $found[0].Id | Should -BeExactly $ID
        $found[0].FirstLine | Should -Be $First
        $found[0].Line | Should -Be $Repeat
    }

    It 'allows separate documents to reuse an ID without retaining prior state' {
        $text = '<a id="42abcdef-0003"></a>'
        @(Get-DuplicateDocumentationAnchorFinding -Text $text) | Should -BeNullOrEmpty
        @(Get-DuplicateDocumentationAnchorFinding -Text $text) | Should -BeNullOrEmpty
    }
}
