<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42e7a1d5-3b90-4c68-8f24-05c6b93e1a7d
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test globalization transcript outline structured pester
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
    Keep the transcript's structure from depending on the words it prints.
.DESCRIPTION
    A cycle transcript is tens of kilobytes inside one <pre>, and the step
    rules are its only landmarks. Those landmarks were produced by one module
    writing a line of dashes and recovered by another matching a regex against
    the rendered text -- two copies of one format, in different files, with
    nothing holding them together.

    That drifts, and it drifts silently in the worst available way. The
    transcript still renders; it simply stops having headings. A sighted reader
    scrolls further and a screen-reader user loses every landmark, and no gate
    reports anything, because nothing failed.

    Two things fix it, and they are different in kind. The shape now has one
    definition, so a builder and a recognizer cannot disagree. And the boundary
    is emitted as data on the event stream the aggregator already ships off the
    host, so a consumer building an outline never reads prose at all -- the
    rendered rule goes back to being what it always was, a line for a person.

    Run: Invoke-Pester -Path framework/runner/modules/Test.TranscriptStructure.Tests.ps1
#>

BeforeAll {
$here = Split-Path -Parent $PSCommandPath

Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking

$script:RepoRoot = Get-YurunaTestRepoRoot -SuiteDirectory $here
$script:LogModule = Join-Path $script:RepoRoot 'framework/automation/Yuruna.Log.psm1'
$script:Orchestrator = Join-Path $script:RepoRoot 'framework/runner/modules/Test.Orchestrator.psm1'

Import-Module $script:LogModule -Force -Global -DisableNameChecking

# The cycle-folder anchor is a global by design: Start-LogFile sets it and the
# log writers read it. A test that redirects the writer at a sandbox points it
# through this helper and restores it with Restore-YurunaTestGlobal.
function Set-CycleFolderAnchor {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Sets an in-process variable that the same test restores in its finally block.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][AllowNull()][string]$Path)
    Set-YurunaTestGlobal -Value @{ __YurunaCycleFolder = $Path }
}
}

Describe 'the transcript outline has one definition' {

    It 'recognizes exactly what the builder produces' {
        # The property that stops the drift: whatever shape the rule takes, the
        # thing that reads it is built from the same definition.
        $findings = @()
        $cases = @(
            @{ Index = 1;  Total = 1;   Name = 'workload.guest.example'; Outcome = '' }
            @{ Index = 2;  Total = 11;  Name = 'workload.guest.example'; Outcome = 'PASS' }
            @{ Index = 11; Total = 11;  Name = 'host.action.thing';      Outcome = 'FAIL' }
            @{ Index = 7;  Total = 120; Name = 'a.name.with.dots-and-dashes'; Outcome = 'SKIPPED' }
        )
        foreach ($c in $cases) {
            $line = New-YurunaStepRuleLine -Index $c.Index -Total $c.Total -Name $c.Name -Outcome $c.Outcome
            if (-not (Test-YurunaStepRuleLine -Text $line)) {
                $findings += "the recognizer does not see its own builder's output: '$line'"
            }
        }
        Assert-NoFinding $findings 'a step rule would render without becoming a heading'
    }

    It 'does not mistake ordinary output for a landmark' {
        # A transcript carries arbitrary tool output, and a line that merely
        # mentions a counter is not a section boundary. Promoting one would put
        # a false landmark in the outline, which is worse than a missing one:
        # a reader jumps to it and lands nowhere.
        $findings = @()
        foreach ($line in @(
                'ordinary output that happens to mention [2/11]',
                '----- not a step rule -----',
                '[2/11] no dashes at all',
                'note',
                '',
                '--- [2/11] trailing text after the dashes --- and more')) {
            if (Test-YurunaStepRuleLine -Text $line) { $findings += "promoted a non-boundary: '$line'" }
        }
        Assert-NoFinding $findings 'ordinary output is being turned into an outline entry'
    }

    It 'builds its rules through the shared definition, not a literal' {
        # The recognizer can only stay in step with lines the builder made.
        $text = [IO.File]::ReadAllText($script:Orchestrator)
        $literals = [regex]::Matches($text, '(?m)^\s*Write-OrchestratorLine\s+"-{3,}')
        Assert-True ($literals.Count -le 2) `
            "the orchestrator writes $($literals.Count) step rules as literals; each one is a copy of the format"
    }

    It 'derives the heading from the shared recognizer' {
        $text = [IO.File]::ReadAllText($script:LogModule)
        Assert-True ($text -match 'Test-YurunaStepRuleLine -Text \$Text') `
            'the tee still carries its own copy of the step-rule pattern'
        $addFn = [regex]::Match($text, '(?s)function Add-YurunaLogLine \{.*?\n\}')
        Assert-True $addFn.Success 'the tee has no Add-YurunaLogLine'
        Assert-True ($addFn.Value -notmatch "\^-\+ \\\[") `
            'the tee still matches the rule shape inline rather than through the definition'
    }
}

Describe 'a step boundary is available as data, not only as a line' {


    It 'emits a structured event at both ends of a step' {
        $text = [IO.File]::ReadAllText($script:Orchestrator)
        Assert-True ($text -match "Write-CycleStepEvent -Phase 'start'") 'no structured event marks a step starting'
        Assert-True ($text -match "Write-CycleStepEvent -Phase 'end'") 'no structured event marks a step ending'
    }

    It 'carries the outcome as a stable token, not the printed word' {
        # PASS and FAIL are what a reader sees. A consumer matching on them
        # would be reading a rendered value, which is the shape this exists to
        # stop -- so the event carries a lower-case token instead.
        $fn = [regex]::Match([IO.File]::ReadAllText($script:Orchestrator),
            '(?s)function Write-CycleStepEvent \{.*?\n\}')
        Assert-True $fn.Success 'the orchestrator has no Write-CycleStepEvent'
        Assert-True ($fn.Value -match 'ToLowerInvariant') `
            'the outcome is recorded as the word the transcript prints'
        # Whole literals, not composed at run time: a code assembled from a
        # fragment cannot be grepped for, and the registry cannot verify that
        # this file carries the code it claims to.
        Assert-True ($fn.Value -match "'step\.start'") 'the opening code is not written out whole'
        Assert-True ($fn.Value -match "'step\.end'") 'the closing code is not written out whole'
    }

    It 'never fails a cycle to record a boundary' {
        # Telemetry, not a verdict. A cycle that could not append a line must
        # still run, and a module set without the writer must not throw.
        $fn = [regex]::Match([IO.File]::ReadAllText($script:Orchestrator),
            '(?s)function Write-CycleStepEvent \{.*?\n\}')
        Assert-True ($fn.Value -match 'Get-Command Write-CycleNdjsonEvent -ErrorAction SilentlyContinue') `
            'the event writer is called without checking that it exists'
        Assert-True ($fn.Value -match 'try \{.*\} catch') `
            'a failed telemetry append could take the cycle down'
    }

    It 'writes an event a consumer can actually read back' {
        # The cycle-folder anchor is a global by design in Test.Log, and this
        # test has to point the writer at a sandbox rather than a real cycle.

        # Run the real writer against a temp cycle folder and parse what lands.
        Import-Module (Join-Path $here 'Test.Log.psm1') -Force -Global -DisableNameChecking
        Import-Module $script:Orchestrator -Force -Global -DisableNameChecking

        $sandbox = New-YurunaTestTempDir -Prefix 'yuruna-steps'
        $savedFolderGlobals = Save-YurunaTestGlobal -Name '__YurunaCycleFolder'
        try {
            Set-CycleFolderAnchor -Path $sandbox
            # A stamp is cut to whole seconds, so it can read up to a second
            # earlier than the instant it was taken.
            $before = [DateTime]::UtcNow.AddSeconds(-1)
            Write-CycleStepEvent -Phase 'start' -Index 2 -Total 11 -Name 'workload.guest.example' -Kind 'guest'
            Write-CycleStepEvent -Phase 'end' -Index 2 -Total 11 -Name 'workload.guest.example' -Kind 'guest' -Outcome 'FAIL'
            $after = [DateTime]::UtcNow.AddSeconds(1)

            $path = Join-Path $sandbox 'cycle.events.ndjson'
            Assert-True (Test-Path -LiteralPath $path -PathType Leaf) 'no event file was written'
            # Read from the raw line: ConvertFrom-Json turns an ISO time into a
            # DateTime, which would hide the format a consumer actually parses.
            $stepLines = @([IO.File]::ReadAllLines($path) | Where-Object { $_ -match '"event":"step\.(start|end)"' })
            Assert-Equal -Expected 2 -Actual $stepLines.Count 'both boundaries should be on the stream as raw lines'
            foreach ($line in $stepLines) {
                $stamp = [regex]::Match($line, '"timestamp":"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ)"')
                Assert-True $stamp.Success "a step boundary carries no UTC timestamp of its own: $line"
                $at = [DateTime]::ParseExact($stamp.Groups[1].Value, "yyyy-MM-dd'T'HH:mm:ss'Z'",
                    [Globalization.CultureInfo]::InvariantCulture,
                    [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
                Assert-True ($at -ge $before -and $at -le $after) "the boundary is stamped outside the moment it was written: $($stamp.Groups[1].Value)"
            }
            $records = @(
                foreach ($line in [IO.File]::ReadAllLines($path)) {
                    if ($line.Trim()) { ConvertFrom-Json -InputObject $line }
                })
            $steps = @($records | Where-Object { "$($_.event)" -like 'step.*' })
            Assert-Equal -Expected 2 -Actual $steps.Count 'both boundaries should be on the stream'
            Assert-StringEqual -Expected 'step.start' -Actual ([string]$steps[0].event) 'the opening event is misnamed'
            Assert-StringEqual -Expected 'step.end' -Actual ([string]$steps[1].event) 'the closing event is misnamed'
            Assert-Equal -Expected 2 -Actual ([int]$steps[0].index) 'the index did not survive'
            Assert-Equal -Expected 11 -Actual ([int]$steps[0].total) 'the total did not survive'
            Assert-StringEqual -Expected 'workload.guest.example' -Actual ([string]$steps[1].name) 'the name did not survive'
            Assert-StringEqual -Expected 'fail' -Actual ([string]$steps[1].outcome) `
                'the outcome should be a stable token, lower-case, not the printed word'
        } finally {
            Restore-YurunaTestGlobal -Saved $savedFolderGlobals
            Remove-YurunaTestTempDir $sandbox
        }
    }
}

Describe 'localized transcript notification and MCP boundaries' {
    BeforeAll {
        Import-Module (Join-Path $here 'Test.Notify.psm1') -DisableNameChecking
        Import-Module (Join-Path $here 'Test.Catalog.psm1') -DisableNameChecking
        $priorNoRun = Save-YurunaTestEnvironment -Name 'YURUNA_MCP_SERVER_NO_RUN'
        try { $env:YURUNA_MCP_SERVER_NO_RUN = '1'; . (Join-Path $script:RepoRoot 'operate/service/Start-FrameworkMcpServer.ps1') }
        finally { Restore-YurunaTestEnvironment -Saved $priorNoRun }
        Get-Module -Name 'default' -All | Remove-Module -Force -ErrorAction SilentlyContinue
        Import-Module (Join-Path $script:RepoRoot 'framework/runner/extension/notification/default.psm1') -DisableNameChecking
    }
    AfterAll { Remove-Module -Name 'default' -Force -ErrorAction SilentlyContinue }
    It 'globalization acceptance: transcript notification and MCP catalog coverage' {
        $tools = @(Get-McpToolTable)
        $tools.Count | Should -Be 10
        foreach ($tool in $tools) {
            $tool.Description | Should -BeExactly (Format-CatalogMessage -Key ('runner.mcp_' + $tool.Name) -Locale 'en-US')
            $run = @{ ExitCode = 126; Stdout = ''; Stderr = "`u{5916}`u{90e8}"; TranscriptPath = ''; Refused = $true }
            $result = ConvertTo-McpToolResult -Tool $tool -Run $run
            $result.ok | Should -BeFalse
            $result.noteCode | Should -BeExactly 'mcp_refused'
            $result.note | Should -BeExactly (Format-CatalogMessage -Key 'runner.mcp_refused' -Locale 'en-US')
            $result.stderr | Should -BeExactly "`u{5916}`u{90e8}"
        }
        $body = Format-FailureMessage -HostPlatform 'host.fixture' -Hostname 'vm.fixture' -GuestKey 'guest.fixture' -StepName 'step.fixture' -ErrorMessage "`u{5916}`u{90e8} <script>&" -CycleStartTimeUtc '2026-09-18T00:00:00Z' -GitCommit 'abc123' -EventData @{ failureClass = 'future_code'; severity = 'hard'; external = "`u{5916}`u{90e8} <script>&" }
        $body | Should -Match 'Yuruna Test Failure'
        $trailer = [regex]::Match($body, '(?s)--- yuruna-failure-json ---\s*(.*?)\s*--- end yuruna-failure-json ---')
        $trailer.Success | Should -BeTrue
        $data = $trailer.Groups[1].Value | ConvertFrom-Json
        $data.failureClass | Should -BeExactly 'future_code'
        $data.external | Should -BeExactly "`u{5916}`u{90e8} <script>&"
        $rule = New-YurunaStepRuleLine -Index 2 -Total 3 -Name "`u{5916}`u{90e8} <script>&" -Outcome 'FAIL'
        (Test-YurunaStepRuleLine -Text $rule) | Should -BeTrue
    }
    It 'globalization acceptance: generated accessibility and external detail escaping' {
        $hostile = "`u{5916}`u{90e8} <script>alert(`"x`")</script> & caf`u{e9}"
        Mock -ModuleName 'default' -CommandName 'Get-YurunaConfigValue' -MockWith {
            [pscustomobject]@{ Value = 're_fixture' }
        } -ParameterFilter { $ID -eq 'transports' -and $Key -eq 'transports.resend.apiKey' -and $ResolveSecret }
        Mock -ModuleName 'default' -CommandName Invoke-RestMethod -MockWith { $script:AcceptanceEmailBody = $Body }
        InModuleScope 'default' -Parameters @{ hostile = $hostile } {
            Send-EmailViaResend -ResendCfg @{ fromEmail = 'from@example.invalid' } -ToAddress 'to@example.invalid' -Subject 'fixture' -BodyText $hostile
        }
        $email = $script:AcceptanceEmailBody | ConvertFrom-Json
        $email.text | Should -BeExactly $hostile
        $email.html | Should -Match '<html lang="[A-Za-z]{2,3}(-[A-Za-z0-9]+)*" dir="(ltr|rtl)">'
        $email.html | Should -Not -Match '<script>'
        $email.html | Should -Match ([regex]::Escape([Net.WebUtility]::HtmlEncode($hostile)))
        $module = Get-Module Yuruna.Log
        $target = Join-Path $TestDrive 'acceptance-transcript.html'
        & $module {
            param($target, $hostile)
            function Invoke-TranscriptCapture {
                [CmdletBinding()]
                param($Destination, $Detail)
                $saved = Save-YurunaTestGlobal -Name '__YurunaLogFile'
                try {
                    Set-YurunaTestGlobal -Value @{ __YurunaLogFile = $Destination }
                    Add-YurunaLogLine (New-YurunaStepRuleLine -Index 1 -Total 2 -Name $Detail)
                } finally { Restore-YurunaTestGlobal -Saved $saved }
            }
            Invoke-TranscriptCapture -Destination $target -Detail $hostile
        } $target $hostile
        $html = Get-Content -LiteralPath $target -Raw
        $html | Should -Match 'role="heading" aria-level="2"'
        $html | Should -Not -Match '<script>'
        $html | Should -Match ([regex]::Escape([Net.WebUtility]::HtmlEncode($hostile)))
    }
}

Describe 'transcript document metadata follows the fixed log locale' {
    It 'renders its heading and language direction from the same immutable context' {
        Import-Module (Join-Path $script:RepoRoot 'framework/automation/Yuruna.Globalization.psm1') -DisableNameChecking
        Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.Log.psm1') -DisableNameChecking
        $adapter = Get-Module Yuruna.Globalization
        $priorContext = & $adapter { $script:OperatorContext }
        try {
            foreach ($locale in @(@{ tag = 'en-US'; direction = 'ltr' }, @{ tag = 'qps-Plocm'; direction = 'rtl' })) {
                & $adapter { param($tag, $direction) $script:OperatorContext = [pscustomobject]@{ ResolvedTag = $tag; Direction = $direction } } $locale.tag $locale.direction
                $html = Get-YurunaLogPreamble
                $html | Should -Match ([regex]::Escape('<html lang="' + $locale.tag + '" dir="' + $locale.direction + '">'))
                $title = [System.Net.WebUtility]::HtmlEncode((Format-CatalogMessage -Key 'runner.transcript_title' -Arguments @{} -Locale $locale.tag))
                $html | Should -Match ([regex]::Escape('<title>' + $title + '</title>'))
                $html | Should -Match ([regex]::Escape('<h1>' + $title + '</h1>'))
                $html | Should -Not -Match '__YURUNA_LOG_'
            }
        } finally {
            & $adapter { param($context) $script:OperatorContext = $context } $priorContext
        }
    }
}
