<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42871662-c8fc-4b5a-9380-fa9ff5c48ae5
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test config preflight gate pester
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
    Pester coverage for Test.ConfigPreflight.psm1: the pre-cycle gate that
    spawns Test-RunnerConfig.ps1 and decides whether the cycle may start.
.DESCRIPTION
    The gate is exercised against a STUB Test-RunnerConfig.ps1 written into a temp
    dir; no real config is validated and no cycle is started. The stub reads
    its own script (stdout lines / stderr lines / exit code) from the JSON
    file handed to it as -ConfigPath, and records the parameters it was
    invoked with, so the tests can assert both what the gate does with the
    child's transcript and that the child was (or was not) spawned at all.
    Covered: the two bypass paths (no Test-RunnerConfig.ps1, -Skip), the mandatory
    -SkipSend contract, silence on a green gate, exit-code propagation,
    the FAILURES-block excerpt (including a block written to stderr and a
    block whose footer never arrives), the last-N-lines fallback when there
    is no FAILURES block, and a child that fails with no output at all.
    Throw-based assertions so the file runs under Pester 5+. Run: Invoke-Pester -Path framework/runner/modules/Test.ConfigPreflight.Tests.ps1
#>

BeforeAll {
$here = Split-Path -Parent $PSCommandPath
Import-Module (Join-Path $here 'Test.ConfigPreflight.psm1') -Force -DisableNameChecking

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

# One root for the whole suite. Each Describe builds the folders and the stub
# script it needs under it in its BeforeAll and removes the tree in its
# AfterAll, so a later Describe rebuilds them under the same root.
$preflightRoot = New-YurunaTestTempDir -Prefix 'yuruna-configpreflight'
$script:operateRoot   = Join-Path $preflightRoot 'testroot-with-gate/operate'
$script:gateRoot      = Join-Path $preflightRoot 'testroot-with-gate/framework/runner'     # TestRoot that HAS Test-RunnerConfig.ps1
$script:emptyRoot     = Join-Path $preflightRoot 'testroot-without-gate/framework/runner'  # TestRoot that does NOT
$script:planRoot      = Join-Path $preflightRoot 'plans'                  # the per-test stub scripts

# The stand-in for operate/Test-RunnerConfig.ps1. Invoke-PreCycleConfigCheck spawns it as
#   pwsh -NoProfile -ExecutionPolicy Bypass -File <gate> -SkipSend -ConfigPath <cfg>
# so it must accept exactly those two parameters. It replays a scripted
# transcript and exit code out of the JSON at -ConfigPath, and records how it
# was called so a test can prove the spawn happened (or did not).
$script:stubGateBody = @'
[CmdletBinding()]
param(
    [switch]$SkipSend,
    [string]$ConfigPath
)
$plan = Get-Content -Raw -LiteralPath $ConfigPath | ConvertFrom-Json
if ($plan.recordPath) {
    $record = [ordered]@{ skipSend = [bool]$SkipSend; configPath = $ConfigPath }
    Set-Content -LiteralPath $plan.recordPath -Value ($record | ConvertTo-Json)
}
if ($plan.sidecar -and $env:YURUNA_FAILURE_SIDECAR) {
    Set-Content -LiteralPath $env:YURUNA_FAILURE_SIDECAR -Value ($plan.sidecar | ConvertTo-Json -Depth 6)
}
if ($null -ne $plan.stdout) { foreach ($line in @($plan.stdout)) { Write-Output $line } }
if ($null -ne $plan.stderr) { foreach ($line in @($plan.stderr)) { [Console]::Error.WriteLine($line) } }
exit ([int]$plan.exit)
'@

# Writes the JSON the stub gate replays, and returns the ConfigPath to hand
# Invoke-PreCycleConfigCheck plus the RecordPath that proves whether it ran.
function New-GatePlan {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test fixture writer; touches only a temp dir removed in AfterAll.')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Name,
        [string[]]$Stdout = @(),
        [string[]]$Stderr = @(),
        [int]$ExitCode = 0,
        $Sidecar = $null
    )
    $recordPath = Join-Path $Root "$Name.invocation.json"
    $configPath = Join-Path $Root "$Name.config.json"
    if (Test-Path -LiteralPath $recordPath) { Remove-Item -LiteralPath $recordPath -Force }
    $plan = [ordered]@{ recordPath = $recordPath; stdout = $Stdout; stderr = $Stderr; exit = $ExitCode; sidecar = $Sidecar }
    Set-Content -LiteralPath $configPath -Value ($plan | ConvertTo-Json -Depth 5)
    return @{ ConfigPath = $configPath; RecordPath = $recordPath }
}

# Runs the gate with its warning (3) and information (6) streams merged into
# the success stream, then separates the returned hashtable from everything the
# operator would have seen on the console.
function Get-GateOutcome {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$TestRoot,
        [Parameter(Mandatory)][string]$ConfigPath,
        [switch]$Skip,
        [string]$SkipReason,
        [string]$CallerName = 'UnitTest'
    )
    $result = $null
    $shown  = [System.Collections.Generic.List[string]]::new()
    $gateArgument = @{ TestRoot = $TestRoot; ConfigPath = $ConfigPath; Skip = $Skip; CallerName = $CallerName }
    if ($PSBoundParameters.ContainsKey('SkipReason')) { $gateArgument['SkipReason'] = $SkipReason }
    $emitted = @(Invoke-PreCycleConfigCheck @gateArgument 3>&1 6>&1)
    foreach ($item in $emitted) {
        if ($item -is [hashtable]) { $result = $item } else { [void]$shown.Add("$item") }
    }
    return @{ Result = $result; Text = ($shown -join "`n") }
}

# The shape Test.Output's Write-Summary prints when Test-RunnerConfig fails: an
# "=" banner, the FAILURES header, the per-failure detail, then the matching
# END OF FAILURES footer between two more banners. The gate's excerpt logic
# keys off exactly this, so the stub reproduces it verbatim.
$script:failuresTranscript = @(
    'Checking config files...',
    'UNRELATED-CHATTER-BEFORE',
    '',
    '========',
    '  FAILURES (2) -- the cycle gate refuses to start until these are resolved:',
    '========',
    '',
    '  [1/2] in section: networkStorage',
    '        poolStorageNetworkPath is not reachable',
    '',
    '  [2/2] in section: repositories',
    '        projectUrl is empty',
    '',
    '========',
    '  END OF FAILURES (2)',
    '========',
    'UNRELATED-CHATTER-AFTER'
)

}

Describe 'Invoke-PreCycleConfigCheck' {

    BeforeAll {
        foreach ($d in @($script:operateRoot, $script:gateRoot, $script:emptyRoot, $script:planRoot)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
        Set-Content -LiteralPath (Join-Path $script:operateRoot 'Test-RunnerConfig.ps1') -Value $script:stubGateBody
    }

    AfterAll {
        Remove-YurunaTestTempDir $preflightRoot
    }

    Context 'bypass paths' {

        It 'passes and reports skipped when TestRoot has no Test-RunnerConfig.ps1' {
            $plan = New-GatePlan -Root $script:planRoot -Name 'absent-gate' -Stdout @('must not run') -ExitCode 9
            $o    = Get-GateOutcome -TestRoot $script:emptyRoot -ConfigPath $plan.ConfigPath
            Assert-Equal -Expected $true -Actual $o.Result.passed  -Because 'a harness without the gate script must not be blocked from cycling'
            Assert-Equal -Expected $true -Actual $o.Result.skipped
            Assert-Equal -Expected 0     -Actual $o.Result.exitCode
            Assert-True  ($o.Text -match 'configuration check skipped') 'the operator is told the gate did not run'
            Assert-True  (-not (Test-Path -LiteralPath $plan.RecordPath)) 'nothing can be spawned when the gate script is missing'
        }

        It 'passes and reports skipped for -Skip, without spawning Test-RunnerConfig.ps1 at all' {
            $plan = New-GatePlan -Root $script:planRoot -Name 'skip' -Stdout @('must not run') -ExitCode 9
            $o    = Get-GateOutcome -TestRoot $script:gateRoot -ConfigPath $plan.ConfigPath -Skip
            Assert-Equal -Expected $true -Actual $o.Result.passed
            Assert-Equal -Expected $true -Actual $o.Result.skipped
            Assert-Equal -Expected 0     -Actual $o.Result.exitCode -Because 'a bypassed gate never carries a child exit code'
            Assert-True  ($o.Text -match 'SKIPPED') 'the bypass is announced, so a green cycle is never mistaken for a validated one'
            Assert-True  (-not (Test-Path -LiteralPath $plan.RecordPath)) '-SkipPreCycleConfigCheck must not pay the cost of a child pwsh'
        }
    }

    Context 'green gate' {

        It 'spawns Test-RunnerConfig.ps1 with -SkipSend and the caller ConfigPath, then says nothing' {
            $plan = New-GatePlan -Root $script:planRoot -Name 'green' -Stdout @('  PASS:  12   WARN:   0   FAIL:   0') -ExitCode 0
            $o    = Get-GateOutcome -TestRoot $script:gateRoot -ConfigPath $plan.ConfigPath
            Assert-Equal -Expected $true  -Actual $o.Result.passed
            Assert-Equal -Expected $false -Actual $o.Result.skipped -Because 'the gate really ran'
            Assert-Equal -Expected 0      -Actual $o.Result.exitCode
            Assert-Equal -Expected ''     -Actual $o.Text -Because 'a green gate is silent: the child transcript is captured, never printed'

            Assert-True (Test-Path -LiteralPath $plan.RecordPath) 'the child pwsh must actually have been spawned'
            $record = Get-Content -Raw -LiteralPath $plan.RecordPath | ConvertFrom-Json
            Assert-Equal -Expected $true -Actual $record.skipSend `
                -Because '-SkipSend is mandatory here: without it every outer relaunch would email the config.smoke subscribers'
            Assert-Equal -Expected $plan.ConfigPath -Actual $record.configPath `
                -Because 'the gate validates the config the caller named, not a default'
        }
    }

    It 'returns run-level advisories once for a gate exit of <exitCode>' -ForEach @(
        @{ exitCode = 0 }
        @{ exitCode = 1 }
    ) {
        $advisory = 'transports.yml is missing and the host sends no notifications'
        $failureRows = @(
            if ($exitCode) {
                @{ section = 'Extension configs'; message = 'an extension config failed schema validation'; warnings = @() }
                @{ section = 'Extension configs'; message = 'another extension config failed schema validation'; warnings = @() }
            }
        )
        $sidecar = @{
            schema = 'yuruna.preflight-failures/v1'; failCount = $failureRows.Count; warnCount = 1
            failures = $failureRows; warnings = @($advisory)
        }
        $plan = New-GatePlan -Root $script:planRoot -Name "advisory-$exitCode" -Stdout @("[WARN] $advisory") -ExitCode $exitCode -Sidecar $sidecar
        $outcome = Get-GateOutcome -TestRoot $script:gateRoot -ConfigPath $plan.ConfigPath

        $outcome.Result.passed | Should -Be ($exitCode -eq 0)
        @($outcome.Result.warningLines | Where-Object { $_ }).Count | Should -Be 1
        $outcome.Result.warningLines | Should -BeExactly $advisory
        $outcome.Result.failureLines | Should -Not -Contain $advisory
        $outcome.Text | Should -Not -Match ([regex]::Escape($advisory))
    }

    Context 'red gate' {

        It 'fails, propagates the child exit code, and repeats only the FAILURES block' {
            $plan = New-GatePlan -Root $script:planRoot -Name 'red' -Stdout $script:failuresTranscript -ExitCode 7
            $o    = Get-GateOutcome -TestRoot $script:gateRoot -ConfigPath $plan.ConfigPath -CallerName 'Start-TestRunner'
            Assert-Equal -Expected $false -Actual $o.Result.passed
            Assert-Equal -Expected 7      -Actual $o.Result.exitCode -Because 'the caller reports the child exit code, not a generic 1'
            Assert-Equal -Expected $false -Actual $o.Result.skipped

            Assert-True ($o.Text -match 'Start-TestRunner\] Pre-cycle configuration check FAILED') 'the banner names the entry point that owned the failure'
            Assert-True ($o.Text -match 'Test-RunnerConfig\.ps1 exit 7')
            Assert-True ($o.Text -match 'poolStorageNetworkPath is not reachable') 'the FAILURES detail is repeated under the banner'
            Assert-True ($o.Text -match 'projectUrl is empty')
            Assert-True ($o.Text -match 'END OF FAILURES \(2\)') 'the excerpt runs through the closing footer'
            Assert-True ($o.Text -notmatch 'UNRELATED-CHATTER') 'only the FAILURES block is repeated, not the whole ~80-line child transcript'
            Assert-True ($o.Text -match '-SkipPreCycleConfigCheck') 'the bypass hint tells the operator how to proceed on an in-progress edit'
        }

        It 'reads the failures as data when the child reports them that way' {
            # The property this exists for: what the parent recovers no longer
            # depends on a sentence in the child's output surviving unchanged.
            $sidecar = [ordered]@{
                schema    = 'yuruna.preflight-failures/v1'
                failCount = 2
                warnCount = 1
                failures  = @(
                    [ordered]@{ section = 'storage'; message = 'poolStorageNetworkPath is not reachable'
                                fullPath = '/mnt/ypool-nas'; warnings = @('share responded slowly')
                                cause = 'git-transport-failed'; class = 'network_timeout' }
                    [ordered]@{ section = 'project'; message = 'projectUrl is empty'; fullPath = ''; warnings = @() }
                )
            }
            # The printed block is deliberately in another language, and says
            # nothing this assertion looks for. A parent still matching English
            # would report no failures at all for a child that failed.
            $foreign = @('========', '  FALHAS (2) -- o portao recusa:', '========',
                         '  [1/2] secao: storage', '        caminho inacessivel',
                         '========', '  FIM DAS FALHAS (2)', '========')
            $plan = New-GatePlan -Root $script:planRoot -Name 'red-sidecar' -Stdout $foreign -ExitCode 5 -Sidecar $sidecar
            $o = Get-GateOutcome -TestRoot $script:gateRoot -ConfigPath $plan.ConfigPath -CallerName 'Start-TestRunner'

            Assert-Equal -Expected $false -Actual $o.Result.passed
            Assert-Equal -Expected 5 -Actual $o.Result.exitCode
            $o.Result.structuredResult.failures[0].cause | Should -Be 'git-transport-failed'
            $o.Result.structuredResult.failures[0].class | Should -Be 'network_timeout'
            $o.Result.structuredResult.failures[1].class | Should -BeNullOrEmpty
            Assert-True ($o.Text -match 'poolStorageNetworkPath is not reachable') 'the first failure is reported'
            Assert-True ($o.Text -match 'projectUrl is empty') 'the second failure is reported'
            Assert-True ($o.Text -match 'share responded slowly') 'the warning the failure pointed at travels with it'
            Assert-True ($o.Text -match '/mnt/ypool-nas') 'the path the operator has to look at is reported'
            Assert-True ((@($o.Result.failureLines) -join "`n") -match 'projectUrl is empty') `
                'the returned failure lines come from the data, not from the printed text'
        }

        It 'still reads the printed block from a gate that reports no data' {
            # The bounded fallback. A gate built before the sidecar, and every
            # stand-in a test substitutes for one, reports only what it prints.
            $plan = New-GatePlan -Root $script:planRoot -Name 'red-nosidecar' -Stdout $script:failuresTranscript -ExitCode 7
            $o = Get-GateOutcome -TestRoot $script:gateRoot -ConfigPath $plan.ConfigPath -CallerName 'Start-TestRunner'
            Assert-Equal -Expected $false -Actual $o.Result.passed
            Assert-True ($o.Text -match 'poolStorageNetworkPath is not reachable') 'the printed block is still recovered'
            Assert-True ($o.Text -match 'N-1 stdout compatibility reader') 'using the fallback must be visible'
            Assert-True ($o.Text -match 'release 2026\.11 by 2026-11-30') 'the compatibility reader needs an executable release and calendar deadline'
        }

        It 'finds the FAILURES block even when the child wrote it to stderr' {
            $plan = New-GatePlan -Root $script:planRoot -Name 'red-stderr' -Stderr $script:failuresTranscript -ExitCode 2
            $o    = Get-GateOutcome -TestRoot $script:gateRoot -ConfigPath $plan.ConfigPath
            Assert-Equal -Expected $false -Actual $o.Result.passed
            Assert-Equal -Expected 2      -Actual $o.Result.exitCode
            Assert-True  ($o.Text -match 'poolStorageNetworkPath is not reachable') `
                'the 2>&1 capture is what makes the extractor stream-agnostic'
            Assert-True  ($o.Text -notmatch 'did not emit a FAILURES block') 'the block was found, so the tail fallback must not fire'
        }

        It 'surfaces the block through to the end of capture when the footer never arrives' {
            $truncated = @(
                '========',
                '  FAILURES (1) -- the cycle gate refuses to start until these are resolved:',
                '========',
                '',
                '  [1/1] in section: transports',
                '        ssh transport unreachable',
                'TRUNCATED-TAIL-AFTER-CRASH'
            )
            $plan = New-GatePlan -Root $script:planRoot -Name 'red-truncated' -Stdout $truncated -ExitCode 1
            $o    = Get-GateOutcome -TestRoot $script:gateRoot -ConfigPath $plan.ConfigPath
            Assert-Equal -Expected $false -Actual $o.Result.passed
            Assert-True  ($o.Text -match 'ssh transport unreachable') 'a partial block is surfaced, not swallowed'
            Assert-True  ($o.Text -match 'TRUNCATED-TAIL-AFTER-CRASH') 'with no footer the excerpt runs to the end of the capture'
        }

        It 'falls back to the last lines of output when the child fails without a FAILURES block' {
            $crash = @('Loading config...', 'System.Exception: the yaml blew up', 'at <ScriptBlock>, line 12')
            $plan  = New-GatePlan -Root $script:planRoot -Name 'red-crash' -Stdout $crash -ExitCode 3
            $o     = Get-GateOutcome -TestRoot $script:gateRoot -ConfigPath $plan.ConfigPath
            Assert-Equal -Expected $false -Actual $o.Result.passed
            Assert-Equal -Expected 3      -Actual $o.Result.exitCode
            Assert-True  ($o.Text -match 'did not emit a FAILURES block') 'the operator is told why there is no excerpt'
            Assert-True  ($o.Text -match 'Last 3 lines')
            Assert-True  ($o.Text -match 'the yaml blew up') 'a crash before Exit-WithSummary still leaves a starting point'
        }

        It 'still reports the failure when the child produces no output at all' {
            $plan = New-GatePlan -Root $script:planRoot -Name 'red-silent' -ExitCode 4
            $o    = Get-GateOutcome -TestRoot $script:gateRoot -ConfigPath $plan.ConfigPath
            Assert-Equal -Expected $false -Actual $o.Result.passed
            Assert-Equal -Expected 4      -Actual $o.Result.exitCode
            Assert-True  ($o.Text -match 'Pre-cycle configuration check FAILED') 'an opaque child failure still stops the cycle with a banner'
            Assert-True  ($o.Text -notmatch 'Last \d+ lines') 'there is no tail to print, and printing an empty one would be noise'
        }
    }
}

Describe 'One gate per cycle, at the front of it' {
    # The gate reaches the network. Re-running it per nested stage means a
    # remote that stops answering partway through a cycle aborts work that was
    # already succeeding and discards every stage already built -- while a
    # runner that only gates at startup can go on for days without ever
    # re-checking. Once, at the front of each cycle, is the placement that
    # catches a broken config or credential before it costs anything.
    BeforeAll {
        # Owns its own copy of the stub tree: the Describe above removes the
        # shared one in its AfterAll, which runs before this Describe starts.
        foreach ($d in @($script:operateRoot, $script:gateRoot, $script:planRoot)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
        Set-Content -LiteralPath (Join-Path $script:operateRoot 'Test-RunnerConfig.ps1') -Value $script:stubGateBody

        $repo = Get-YurunaTestRepoRoot -SuiteDirectory $PSScriptRoot
        $script:innerText = Get-Content -Raw (Join-Path $repo 'framework/runner/modules/Invoke-InnerRunner.ps1')
        $script:seqText   = Get-Content -Raw (Join-Path $repo 'operate/Debug-TestSequence.ps1')
        $script:outerText = Get-Content -Raw (Join-Path $repo 'operate/Start-TestRunner.ps1')
        $script:projText  = Get-Content -Raw (Join-Path $repo 'operate/Invoke-ProjectCycle.ps1')
    }

    AfterAll {
        Remove-YurunaTestTempDir $preflightRoot
    }

    It 'the cycle gates itself, before it touches the host' {
        Assert-True ($script:innerText -match 'Invoke-PreCycleConfigCheck') `
            'a startup-only gate says nothing about hour nine of an eternal loop'
        $gateAt  = $script:innerText.IndexOf('Invoke-PreCycleConfigCheck')
        $hostAt  = $script:innerText.IndexOf('$HostPlatform = Get-HostPlatform')
        Assert-True ($gateAt -gt 0 -and $hostAt -gt $gateAt) `
            'gating after the host work has begun is not a pre-flight'
    }

    It 'a nested stage inherits the cycle owner verdict instead of re-gating' {
        Assert-True ($script:seqText -match '\$isNested') `
            'a nested run is one stage of a cycle that already gated this config'
        Assert-True ($script:seqText -match 'Skip:\$gateSkip') `
            'the skip must cover the nested case, not only the operator bypass'
        Assert-True ($script:seqText -match 'SkipReason') `
            'a structural bypass and a deliberate -SkipPreCycleConfigCheck must not read alike'
    }

    It 'the bypass reaches the layer that now gates' {
        Assert-True ($script:outerText -notmatch 'OuterOnlyParams') `
            '-SkipPreCycleConfigCheck withheld from the inner would re-impose the gate the operator bypassed'
        Assert-True ($script:projText -notmatch 'PreCycleConfigChecked') `
            'a one-shot run is a runner cycle, whose inner gates the configuration itself'
        Assert-True ($script:projText -match 'SkipPreCycleConfigCheck\s+= \[bool\]\$SkipPreCycleConfigCheck') `
            'only the operator bypass suppresses the cycle''s gate'
    }

    # A start that refused after stopping the runner it would replace left the
    # host with no runner at all, and the old one's runtime state cleared.
    It 'a fresh start refuses before it stops another runner or clears runtime state' {
        $refuseAt = $script:outerText.IndexOf('if (-not $HandoffResume) { . $refuseStart }')
        $recoverAt = $script:outerText.IndexOf('if (-not $HandoffResume) { & $runStartupRecovery }')
        $stopAt = $script:outerText.IndexOf('Stop-StaleRunner -ProcessID')
        $launchAt = $script:outerText.IndexOf('$launchRecord = & $writeLaunchRecord')
        Assert-True ($refuseAt -gt 0) 'the refusals must run on a fresh start'
        Assert-True ($recoverAt -gt $refuseAt) 'startup recovery clears runtime state, so it follows the refusals'
        Assert-True ($stopAt -gt $refuseAt) 'stopping the other runner follows the refusals'
        Assert-True ($launchAt -gt $refuseAt) 'the launch record is the owning runner''s, so it follows the refusals'
        $block = $script:outerText.Substring($script:outerText.IndexOf('$refuseStart = {'), $refuseAt - $script:outerText.IndexOf('$refuseStart = {'))
        foreach ($check in 'powershell-yaml', 'Assert-RunnerElevation', 'Invoke-PreCycleConfigCheck') {
            Assert-True ($block -match [regex]::Escape($check)) "the startup refusals include $check"
        }
    }

    It 'names a structural bypass as itself' {
        $plan = New-GatePlan -Root $script:planRoot -Name 'skip-nested' -ExitCode 0
        $o    = Get-GateOutcome -TestRoot $script:gateRoot -ConfigPath $plan.ConfigPath -Skip -SkipReason 'nested run -- the owner cycle already gated it'
        Assert-Equal -Expected $true -Actual $o.Result.skipped
        Assert-True  ($o.Text -match 'nested run') 'a reader must be able to tell WHY nothing was validated here'
        Assert-True  ($o.Text -notmatch '-SkipPreCycleConfigCheck') 'reporting an inherited verdict as an operator bypass is a false trail'
    }

    It 'still defaults to naming the operator bypass' {
        $plan = New-GatePlan -Root $script:planRoot -Name 'skip-default' -ExitCode 0
        $o    = Get-GateOutcome -TestRoot $script:gateRoot -ConfigPath $plan.ConfigPath -Skip
        Assert-True ($o.Text -match '-SkipPreCycleConfigCheck') 'the unqualified skip is still the operator opting out'
    }
}

Describe 'Configuration gate evidence survives the attempt' {
    BeforeAll {
        foreach ($dir in @($script:operateRoot, $script:gateRoot, $script:planRoot)) { $null = New-Item -ItemType Directory -Path $dir -Force }
        Set-Content -LiteralPath (Join-Path $script:operateRoot 'Test-RunnerConfig.ps1') -Value $script:stubGateBody
    }
    # The earlier Describes' teardowns have already run, so this one rebuilds
    # the tree and has to remove it itself.
    AfterAll {
        Remove-YurunaTestTempDir $preflightRoot
    }

    It 'preserves the full transcript and structured findings with current provenance' {
        $dir = Join-Path $TestDrive 'gate-evidence'
        $plan = New-GatePlan -Root $script:planRoot -Name 'persistent-failure' -ExitCode 1 `
            -Stdout @('first line', 'last line') -Sidecar @{ schema = 'yuruna.preflight-failures/v1'; failures = @(@{ section = 'pool'; message = 'configuration URL missing' }) }
        $gate = (Get-GateOutcome -TestRoot $script:gateRoot -ConfigPath $plan.ConfigPath).Result
        $artifact = Write-PreCycleConfigReport -RuntimeDir $dir -Gate $gate -AttemptGeneration 'runner:9' -FrameworkCommitSha 'new-sha' -Confirm:$false
        $record = Get-Content -LiteralPath (Join-Path $dir $artifact.recordPath) -Raw | ConvertFrom-Json
        $record.failureClass | Should -Be 'config_gate_failed'
        $record.frameworkCommitSha | Should -Be 'new-sha'
        $record.attemptGeneration | Should -Be 'runner:9'
        $record.structuredResult.failures[0].message | Should -Be 'configuration URL missing'
        @(Get-Content -LiteralPath (Join-Path $dir $artifact.transcriptPath)) | Should -Be @('first line', 'last line')
        (Get-Content -Raw -LiteralPath (Join-Path $dir 'runner.configGate.json') | ConvertFrom-Json).recordPath | Should -Be $artifact.recordPath
    }

    It 'bounds retries and clears a previous fault only when the gate passes' {
        $dir = Join-Path $TestDrive 'gate-retention'
        $null = New-Item -ItemType Directory -Path $dir -Force
        $statusPath = Join-Path $dir 'status.json'
        Set-Content -LiteralPath $statusPath -Value (@{ overallStatus = 'pass'; cycle = 7; runnerFault = @{ failureClass = 'config_gate_failed' }; runnerState = 'paused' } | ConvertTo-Json)
        $gate = @{ passed = $false; skipped = $false; exitCode = 1; startedAtUtc = [DateTime]::UtcNow.ToString('o'); lines = @('bad config'); failureLines = @(); structuredResult = $null }
        foreach ($n in 1..4) { $null = Write-PreCycleConfigReport -RuntimeDir $dir -Gate $gate -AttemptGeneration "runner:$n" -MaxAttempts 2 -Confirm:$false }
        @(Get-ChildItem -LiteralPath (Join-Path $dir 'runner-attempts') -Directory).Count | Should -Be 2
        (Get-Content -Raw -LiteralPath $statusPath | ConvertFrom-Json).runnerFault.failureClass | Should -Be 'config_gate_failed'
        $gate.passed = $true; $gate.exitCode = 0
        $null = Write-PreCycleConfigReport -RuntimeDir $dir -Gate $gate -AttemptGeneration 'runner:5' -MaxAttempts 2 -Confirm:$false
        $status = Get-Content -Raw -LiteralPath $statusPath | ConvertFrom-Json
        $status.runnerFault | Should -BeNullOrEmpty
        $status.overallStatus | Should -Be 'pass'
        $status.cycle | Should -Be 7
        $status.runnerState | Should -Be 'in-cycle'
    }

    It 'keeps a failed attempt discoverable after a passing preflight clears the current fault' {
        $dir = Join-Path $TestDrive 'gate-history'
        $gate = @{ passed = $false; skipped = $false; exitCode = 1; startedAtUtc = [DateTime]::UtcNow.AddMinutes(-1).ToString('o'); lines = @('network unavailable'); failureLines = @('connection refused'); structuredResult = $null }
        $failed = Write-PreCycleConfigReport -RuntimeDir $dir -Gate $gate -AttemptGeneration 'runner:failed' -FrameworkCommitSha 'source-sha' -Confirm:$false
        $gate.passed = $true; $gate.exitCode = 0; $gate.failureLines = @(); $gate.startedAtUtc = [DateTime]::UtcNow.ToString('o')
        $null = Write-PreCycleConfigReport -RuntimeDir $dir -Gate $gate -AttemptGeneration 'runner:recovered' -Confirm:$false
        $index = Get-Content -LiteralPath (Join-Path $dir 'runner-attempts/index.json') -Raw | ConvertFrom-Json
        $index.schemaVersion | Should -Be 1
        @($index.attempts).Count | Should -Be 2
        $index.attempts[0].attemptGeneration | Should -Be 'runner:recovered'
        $index.attempts[0].passed | Should -BeTrue
        $index.attempts[1].attemptGeneration | Should -Be 'runner:failed'
        $index.attempts[1].passed | Should -BeFalse
        $index.attempts[1].description | Should -Be 'connection refused'
        $index.attempts[1].frameworkCommitSha | Should -Be 'source-sha'
        $index.attempts[1].recordPath | Should -Be $failed.recordPath
        Test-Path -LiteralPath (Join-Path $dir $index.attempts[1].transcriptPath) | Should -BeTrue
    }

    It 'rebuilds absent or corrupt history from retained gate artifacts and keeps retained links valid' {
        $dir = Join-Path $TestDrive 'gate-history-rebuild'
        $gate = @{ passed = $false; skipped = $false; exitCode = 1; startedAtUtc = [DateTime]::UtcNow.AddMinutes(-1).ToString('o'); lines = @('unavailable'); failureLines = @(); structuredResult = $null }
        $first = Write-PreCycleConfigReport -RuntimeDir $dir -Gate $gate -AttemptGeneration 'runner:1' -Confirm:$false
        $indexPath = Join-Path $dir 'runner-attempts/index.json'
        Remove-Item -LiteralPath $indexPath -Force -ErrorAction SilentlyContinue
        $null = Write-PreCycleConfigReport -RuntimeDir $dir -Gate $gate -AttemptGeneration 'runner:2' -MaxAttempts 2 -Confirm:$false
        @((Get-Content -Raw -LiteralPath $indexPath | ConvertFrom-Json).attempts).Count | Should -Be 2
        Set-Content -LiteralPath $indexPath -Value '{partial'
        $null = Write-PreCycleConfigReport -RuntimeDir $dir -Gate $gate -AttemptGeneration 'runner:3' -MaxAttempts 2 -Confirm:$false
        $index = Get-Content -Raw -LiteralPath $indexPath | ConvertFrom-Json
        @($index.attempts).Count | Should -Be 2
        $index.attempts[0].attemptGeneration | Should -Be 'runner:3'
        Test-Path -LiteralPath (Join-Path $dir $first.recordPath) | Should -BeFalse
        foreach ($attempt in $index.attempts) {
            Test-Path -LiteralPath (Join-Path $dir $attempt.recordPath) | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $dir $attempt.transcriptPath) | Should -BeTrue
        }
    }

    It 'does not trust recorded paths when rebuilding or retiring attempt evidence' {
        $dir = Join-Path $TestDrive 'gate-history-paths'
        $gate = @{ passed = $false; skipped = $false; exitCode = 1; startedAtUtc = [DateTime]::UtcNow.AddMinutes(-1).ToString('o'); lines = @('unavailable'); failureLines = @(); structuredResult = $null }
        $artifact = Write-PreCycleConfigReport -RuntimeDir $dir -Gate $gate -AttemptGeneration 'runner:old' -Confirm:$false
        $recordFile = Join-Path $dir $artifact.recordPath
        $record = Get-Content -Raw -LiteralPath $recordFile | ConvertFrom-Json -AsHashtable
        $record['recordPath'] = '../../unrelated/important.json'
        $record['transcriptPath'] = '../../unrelated/important.log'
        Set-Content -LiteralPath $recordFile -Value ($record | ConvertTo-Json -Depth 32)
        $unrelated = Join-Path $dir 'unrelated'
        $null = New-Item -ItemType Directory -Path $unrelated
        Set-Content -LiteralPath (Join-Path $unrelated 'important.json') -Value 'keep'
        $null = Write-PreCycleConfigReport -RuntimeDir $dir -Gate $gate -AttemptGeneration 'runner:new' -MaxAttempts 1 -Confirm:$false
        Get-Content -LiteralPath (Join-Path $unrelated 'important.json') | Should -Be 'keep'
        Test-Path -LiteralPath $recordFile | Should -BeFalse
        $index = Get-Content -Raw -LiteralPath (Join-Path $dir 'runner-attempts/index.json') | ConvertFrom-Json
        @($index.attempts).Count | Should -Be 1
        $index.attempts[0].recordPath | Should -Match '^runner-attempts/[0-9a-f]{24}/config-gate.json$'
    }

    It 'keeps indexed evidence when publishing the replacement index fails' {
        $dir = Join-Path $TestDrive 'gate-history-write-failure'
        $gate = @{ passed = $false; skipped = $false; exitCode = 1; startedAtUtc = [DateTime]::UtcNow.AddMinutes(-1).ToString('o'); lines = @('unavailable'); failureLines = @(); structuredResult = $null }
        $artifact = Write-PreCycleConfigReport -RuntimeDir $dir -Gate $gate -AttemptGeneration 'runner:old' -Confirm:$false
        $indexPath = Join-Path $dir 'runner-attempts/index.json'
        $original = Get-Content -Raw -LiteralPath $indexPath
        Mock -ModuleName Test.RunnerAttemptHistory Write-YurunaStateFileJson { $false }
        { Write-PreCycleConfigReport -RuntimeDir $dir -Gate $gate -AttemptGeneration 'runner:new' -MaxAttempts 1 -Confirm:$false } | Should -Throw '*history index*'
        Get-Content -Raw -LiteralPath $indexPath | Should -BeExactly $original
        Test-Path -LiteralPath (Join-Path $dir $artifact.recordPath) | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $dir $artifact.transcriptPath) | Should -BeTrue
    }
}

Describe 'Configuration refusal survives evidence write failure' {
    It 'reports a failed latest-pointer write instead of silently returning success' {
        $dir = Join-Path $TestDrive 'gate-pointer-failure'
        $gate = @{ passed = $false; skipped = $false; exitCode = 1; startedAtUtc = [DateTime]::UtcNow.ToString('o'); lines = @('invalid configuration'); failureLines = @(); structuredResult = $null }
        Mock -ModuleName Test.ConfigPreflight Write-YurunaStateFileJson { $false }
        { Write-PreCycleConfigReport -RuntimeDir $dir -Gate $gate -AttemptGeneration 'runner:9' -Confirm:$false } | Should -Throw '*latest verdict*'
        @(Get-ChildItem -LiteralPath (Join-Path $dir 'runner-attempts') -Recurse -Filter config-gate.log).Count | Should -Be 1
    }

    It 'the inner wrapper returns the dedicated refusal code even when artifact writing throws' {
        $dir = Join-Path $TestDrive 'gate-wrapper-failure'
        $null = New-Item -ItemType Directory -Path (Join-Path $dir 'operate'), (Join-Path $dir 'framework/runner') -Force
        Set-Content -LiteralPath (Join-Path $dir 'operate/Test-RunnerConfig.ps1') -Value $script:stubGateBody
        $plan = New-GatePlan -Root $dir -Name 'wrapper' -ExitCode 1
        $moduleRoot = Split-Path -Parent $PSCommandPath
        $repo = Get-YurunaTestRepoRoot -SuiteDirectory $moduleRoot
        $innerPath = Join-Path $moduleRoot 'Invoke-InnerRunner.ps1'
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($innerPath, [ref]$null, [ref]$null)
        $block = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.IfStatementAst] -and $node.Extent.Text -match '\$gate = Invoke-PreCycleConfigCheck' }, $true) | Select-Object -First 1
        $stubPath = Join-Path $dir 'inner-gate.ps1'
        $stub = @'
param($ModuleRoot, $RepoRoot, $TestRoot, $ConfigPath, $RuntimeDir)
Import-Module (Join-Path $ModuleRoot 'Test.ConfigPreflight.psm1') -DisableNameChecking
Import-Module (Join-Path $ModuleRoot 'Test.RecoveryContract.psm1') -DisableNameChecking
function Write-PreCycleConfigReport { throw 'artifact storage is unavailable' }
function Write-RunnerPhase { param($Phase) Set-Content -LiteralPath (Join-Path $env:YURUNA_RUNTIME_DIR 'runner.phase') -Value $Phase }
$env:YURUNA_RUNTIME_DIR = $RuntimeDir
$HandoffMode = @{ Mode = 'ordinary' }
$SkipPreCycleConfigCheck = $false
'@
        Set-Content -LiteralPath $stubPath -Value ($stub + "`n" + $block.Extent.Text)
        $null = & ([Environment]::ProcessPath) -NoProfile -NonInteractive -File $stubPath -ModuleRoot $moduleRoot -RepoRoot $repo -TestRoot (Join-Path $dir "framework/runner") -ConfigPath $plan.ConfigPath -RuntimeDir $dir 2>&1
        $LASTEXITCODE | Should -Be 78
        Test-Path -LiteralPath (Join-Path $dir 'runner.configGate.json') | Should -BeFalse
        (Get-Content -Raw -LiteralPath (Join-Path $dir 'runner.phase')).Trim() | Should -Be 'config-gate'
    }
}

Describe 'Storage admission after project synchronization' {
    BeforeAll {
        Import-Module (Join-Path $here 'Test.ConfigValidator.psm1') -DisableNameChecking -Global
    }

    It 'reads the refreshed project declaration instead of retaining an earlier absent policy' {
        $repo = Join-Path $TestDrive 'fresh-project'
        $project = Join-Path $repo 'data/work/project'
        $null = New-Item -ItemType Directory -Path (Join-Path $project 'test') -Force
        $before = Invoke-ProjectStorageGate -RepoRoot $repo -HostPlatform 'host.windows.hyper-v'
        $before.passed | Should -BeTrue
        Set-Content -LiteralPath (Join-Path $project 'test/host-storage.requirements.json') -Value '{broken'
        $after = Invoke-ProjectStorageGate -RepoRoot $repo -HostPlatform 'host.windows.hyper-v'
        $after.passed | Should -BeFalse
        $after.exitCode | Should -Be 78
        $after.structuredResult.storageAdmission.status | Should -Be 'invalid'
        $after.failureLines[0] | Should -Match 'host-storage.requirements.json'
    }

    It 'honors an explicit bypass without reading or probing the project policy' {
        $repo = Join-Path $TestDrive 'bypassed-project'
        $null = New-Item -ItemType Directory -Path (Join-Path $repo 'data/work/project/test') -Force
        Set-Content -LiteralPath (Join-Path $repo 'data/work/project/test/host-storage.requirements.json') -Value '{broken'
        $result = Invoke-ProjectStorageGate -RepoRoot $repo -HostPlatform 'host.windows.hyper-v' -Skip
        $result.passed | Should -BeTrue
        $result.skipped | Should -BeTrue
        $result.structuredResult | Should -BeNullOrEmpty
    }

    It 'retains unknown probe diagnostics without treating them as measured shortages' {
        Mock -ModuleName Test.ConfigPreflight Test-ProjectHostStorage {
            @{ allowed=$true; status='unknown'; reason='volume probe unavailable'; path='data/work/project/test/host-storage.requirements.json'; hostStorage=@{status='unknown'} }
        }
        $result = Invoke-ProjectStorageGate -RepoRoot $TestDrive -HostPlatform 'host.windows.hyper-v'
        $result.passed | Should -BeTrue
        $result.lines[0] | Should -Match 'volume probe unavailable'
        $result.structuredResult.storageAdmission.hostStorage.status | Should -Be 'unknown'
    }

    It 'keeps the initial gate evidence while publishing the current refusal for the same attempt' {
        $dir = Join-Path $TestDrive 'post-sync-evidence'
        $null = New-Item -ItemType Directory -Path $dir -Force
        $statusPath = Join-Path $dir 'status.json'
        $lastFailurePath = Join-Path $dir 'last_failure.json'
        $status = '{"overallStatus":"pass","cycle":41,"history":[{"cycle":40,"status":"pass"}]}'
        [IO.File]::WriteAllText($statusPath, $status)
        [IO.File]::WriteAllText($lastFailurePath, '{"preserve":"previous failure"}')
        $gate = @{ passed=$true; skipped=$false; exitCode=0; startedAtUtc=[datetime]::UtcNow.ToString('o'); lines=@('initial config passed'); failureLines=@(); structuredResult=@{initial='config'} }
        $null = Write-PreCycleConfigReport -RuntimeDir $dir -Gate $gate -AttemptGeneration 'runner:storage' -Confirm:$false
        $gate = @{ passed=$false; skipped=$false; exitCode=78; startedAtUtc=[datetime]::UtcNow.ToString('o'); lines=@('Host storage: measured shortage'); failureLines=@('measured shortage'); structuredResult=@{storageAdmission=@{status='insufficient'}} }
        $artifact = Write-PreCycleConfigReport -RuntimeDir $dir -Gate $gate -AttemptGeneration 'runner:storage' -PreservePrevious -Confirm:$false
        $record = Get-Content -Raw (Join-Path $dir 'runner.configGate.json') | ConvertFrom-Json
        $record.failureClass | Should -Be 'config_gate_failed'
        $record.attemptGeneration | Should -Be 'runner:storage'
        $record.priorConfigGate.structuredResult.initial | Should -Be 'config'
        @(Get-Content (Join-Path $dir $artifact.transcriptPath)) | Should -Be @('initial config passed','Host storage: measured shortage')
        (Get-Content -Raw (Join-Path $dir 'runner-attempts/index.json') | ConvertFrom-Json).attempts[0].failureClass | Should -Be 'config_gate_failed'
        [IO.File]::ReadAllText($statusPath) | Should -BeExactly $status
        [IO.File]::ReadAllText($lastFailurePath) | Should -BeExactly '{"preserve":"previous failure"}'
    }
}

Describe 'Project runner gate arguments' {
    It 'hands the cycle both values of the explicit bypass and never an inherited gate' {
        Import-Module (Join-Path $here 'Test.InnerSpawn.psm1') -DisableNameChecking
        $path = Join-Path $here '../../../operate/Invoke-ProjectCycle.ps1'
        $ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
        $assignment = $ast.Find({param($node) $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$cycleState'}, $true)
        $ModulesDir = 'fixture-modules'; $RepoRoot = 'fixture-repo'; $ConfigPath = 'fixture.yml'; $NoHostService = $false
        $script:CancelState = @{ Requested = $false }
        $null = @($ModulesDir, $RepoRoot, $ConfigPath, $NoHostService) # Read by the production state expression below.
        foreach ($SkipPreCycleConfigCheck in @($false,$true)) {
            . ([scriptblock]::Create($assignment.Extent.Text))
            $cycleState.SkipPreCycleConfigCheck | Should -Be $SkipPreCycleConfigCheck
            $cycleState.NoGitPull | Should -BeTrue
            $cycleState.ContainsKey('PreCycleConfigChecked') | Should -BeFalse
        }
    }

    It 'loads the storage validator when no earlier command imported it' {
        $repo = Join-Path $TestDrive 'isolated-gate'
        $null = New-Item -ItemType Directory -Path (Join-Path $repo 'data/work/project/test') -Force
        Set-Content -LiteralPath (Join-Path $repo 'data/work/project/test/host-storage.requirements.json') -Value '{broken'
        $probe = Join-Path $TestDrive 'isolated-storage.ps1'
        @'
param($ModulePath,$RepoRoot)
Import-Module $ModulePath -DisableNameChecking
$result = Invoke-ProjectStorageGate -RepoRoot $RepoRoot -HostPlatform host.windows.hyper-v
if ($result.passed -or $result.structuredResult.storageAdmission.status -ne 'invalid') { exit 1 }
exit 0
'@ | Set-Content -LiteralPath $probe
        & (Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')) -NoProfile -File $probe -ModulePath (Join-Path $here 'Test.ConfigPreflight.psm1') -RepoRoot $repo
        $LASTEXITCODE | Should -Be 0
    }
}
