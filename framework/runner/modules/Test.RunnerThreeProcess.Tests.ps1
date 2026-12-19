<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4227f6df-0fe0-4a7d-b85b-64c7c2f5ede7
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test runner integration host-operation pester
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
    The real runner chain -- Start-TestRunner.ps1, Invoke-CycleWorker.ps1
    and the inner -- across three real processes: every operator option
    reaching the inner, a handoff resume that keeps the operator's controls
    and admits only its preflight chain, the real inner's preflight, and
    faults fired inside the chain, each ending as a scored non-pass.
.DESCRIPTION
    Each case runs a copy of the working tree under a private directory, with
    a private HOME (so the private state root is the test's own), a private
    runtime and log directory, and stand-in git and sudo on a private PATH.
    Cases A, A2, B and D, and the chaos case whose cycle worker dies before
    any inner starts, replace the copy's inner with a capture stub whose param
    block is the real inner's own, so a drift in that block is caught; it
    records what it was given and parks until the test releases it. Case C and
    the other chaos cases run the unmodified inner: Case C ends the handoff as
    recovery-pending, and each chaos case ends the inner at a fault point
    inside its preamble, before it detects the host, so no ordinary cycle --
    and no VM command -- can start. The suite kills only the process trees it
    started.
#>

BeforeDiscovery {
    $script:CanRunChain = $IsLinux -and [bool](Get-Module -ListAvailable -Name powershell-yaml -ErrorAction SilentlyContinue)
    $script:KvmHost = $false
    if ($script:CanRunChain) {
        Import-Module (Join-Path $PSScriptRoot 'Test.HostDetection.psm1') -Force -DisableNameChecking -ErrorAction SilentlyContinue
        $script:KvmHost = ((Get-HostPlatform) -eq 'host.ubuntu.kvm') -and [bool](Get-Command virsh -CommandType Application -ErrorAction SilentlyContinue)
    }
}

BeforeAll {
    $script:Here = Split-Path -Parent $PSCommandPath
    Import-Module (Join-Path $script:Here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $script:Here '../../automation/Yuruna.Common.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $script:Here 'Test.StateFile.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $script:Here 'Test.SingleInstance.psm1') -Force -Global -DisableNameChecking
    $script:RepoRoot = Get-YurunaTestRepoRoot -SuiteDirectory $script:Here
    $script:Pwsh = [Environment]::ProcessPath
    $script:Started = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
    $script:RequestID = '6f1c2d3e-4a5b-4c6d-8e7f-0a1b2c3d4e5f'

    function New-ChainTree {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Test fixture: copies the working tree into a private temp directory.')]
        [CmdletBinding()]
        [OutputType([hashtable])]
        param([switch]$StubInner)
        $base = New-YurunaTestTempDir -Prefix 'yrn-chain'
        $tree = Join-Path $base 'tree'
        Push-Location -LiteralPath $script:RepoRoot
        try {
            $files = @(git ls-files --cached --others --exclude-standard -- framework/automation framework/localization framework/host 'config/template' 'framework/runner/modules' 'operate/*.ps1' 'operate/*.yml*' 'framework/runner/sequences' 'framework/runner/status' 'operate/service' VERSION 2>$null)
        } finally { Pop-Location }
        foreach ($relative in $files) {
            $source = Join-Path $script:RepoRoot $relative
            if (-not [System.IO.File]::Exists($source)) { continue }
            $target = Join-Path $tree $relative
            $null = [System.IO.Directory]::CreateDirectory((Split-Path -Parent $target))
            [System.IO.File]::Copy($source, $target, $true)
        }
        $f = @{
            Base = $base; Tree = $tree; Home = (Join-Path $base 'home'); Runtime = (Join-Path $base 'runtime'); Log = (Join-Path $base 'log')
            Bin = (Join-Path $base 'bin'); GitLog = (Join-Path $base 'git.log'); Config = (Join-Path $base 'custom.config.yml')
        }
        $null = New-Item -ItemType Directory -Path $f.Home, $f.Runtime, $f.Log, $f.Bin -Force
        Copy-Item -LiteralPath (Join-Path $tree 'config/template/test.config.yml.template') -Destination $f.Config
        [System.IO.File]::WriteAllText((Join-Path $f.Bin 'git'), @"
#!/bin/bash
printf '%s\n' "`$*" >> '$($f.GitLog)'
case " `$* " in
  *" rev-parse HEAD "*) printf '%s\n' 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' ;;
  *" remote get-url origin "*) printf '%s\n' 'https://github.com/fixture/framework' ;;
esac
exit 0
"@)
        [System.IO.File]::WriteAllText((Join-Path $f.Bin 'sudo'), "#!/bin/bash`nexit 0`n")
        [System.IO.File]::WriteAllText((Join-Path $f.Bin 'getent'), @'
#!/bin/bash
if [ "$1" = passwd ] && [ "$2" = "$(id -u)" ]; then
    entry=$("$YURUNA_TEST_REAL_GETENT" "$@") || exit $?
    IFS=: read -r name password uid gid gecos _ shell <<< "$entry"
    printf '%s:%s:%s:%s:%s:%s:%s\n' "$name" "$password" "$uid" "$gid" "$gecos" "$YURUNA_TEST_ACCOUNT_HOME" "$shell"
    exit 0
fi
exec "$YURUNA_TEST_REAL_GETENT" "$@"
'@)
        foreach ($name in @('getent', 'git', 'sudo')) { [IO.File]::SetUnixFileMode((Join-Path $f.Bin $name), [IO.UnixFileMode]'UserRead, UserWrite, UserExecute') }
        if ($StubInner) {
            $innerPath = Join-Path $tree 'framework/runner/modules/Invoke-InnerRunner.ps1'
            $real = Get-YurunaTestFileAst -Path (Join-Path $script:RepoRoot 'framework/runner/modules/Invoke-InnerRunner.ps1')
            $body = @'

$capture = Join-Path $env:YURUNA_RUNTIME_DIR ('stub-capture.' + [DateTime]::UtcNow.Ticks + '.json')
$bound = [ordered]@{}
foreach ($key in $PSBoundParameters.Keys) {
    $value = $PSBoundParameters[$key]
    $bound[$key] = if ($value -is [System.Management.Automation.SwitchParameter]) { $value.IsPresent } else { $value }
}
[ordered]@{
    bound          = $bound
    configPath     = $ConfigPath
    pid            = $PID
    parentPid      = (Get-Process -ID $PID).Parent.Id
    relaunch       = $env:YURUNA_RUNNER_RELAUNCH
    nonInteractive = $env:YURUNA_NONINTERACTIVE
    generation     = $env:YURUNA_CYCLE_GENERATION
    preflight      = $env:YURUNA_HANDOFF_PREFLIGHT
    token          = $env:YURUNA_HANDOFF_TOKEN
    barrier        = $env:YURUNA_HANDOFF_BARRIER
    commandLine    = @([Environment]::GetCommandLineArgs())
} | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $capture -Encoding utf8NoBOM
$release = Join-Path $env:YURUNA_RUNTIME_DIR 'stub.release'
$until = [DateTime]::UtcNow.AddSeconds(240)
while (-not (Test-Path -LiteralPath $release) -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 200 }
Remove-Item -LiteralPath $release -Force -ErrorAction SilentlyContinue
exit 0
'@
            [System.IO.File]::WriteAllText($innerPath, "#requires -version 7`n" + $real.ParamBlock.Extent.Text + "`n" + $body)
        }
        return $f
    }

    function Start-ChainRunner {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Test fixture: starts the copied runner under private state; the suite kills its tree.')]
        [CmdletBinding()]
        [OutputType([System.Diagnostics.Process])]
        param([hashtable]$F, [string[]]$Arguments, [switch]$Relative, [hashtable]$Environment = @{})
        # -Relative is the documented launch: from the checkout root, naming
        # the script by a relative path.
        $scriptArgument = if ($Relative) { 'operate/Start-TestRunner.ps1' } else { Join-Path $F.Tree 'operate/Start-TestRunner.ps1' }
        $psi = [System.Diagnostics.ProcessStartInfo]::new('/bin/bash')
        foreach ($a in @('-c', 'exec "$@" >"$CHAIN_OUT" 2>"$CHAIN_ERR" </dev/null', 'chain', $script:Pwsh, '-NoProfile', '-NonInteractive', '-File',
            $scriptArgument) + $Arguments) { $psi.ArgumentList.Add($a) }
        $psi.UseShellExecute = $false
        $psi.WorkingDirectory = if ($Relative) { $F.Tree } else { $F.Base }
        $psi.Environment['PATH'] = "$($F.Bin):$(Split-Path -Parent $script:Pwsh):$($env:PATH)"
        $psi.Environment['HOME'] = $F.Home
        $psi.Environment['PSModulePath'] = $env:PSModulePath
        $psi.Environment['YURUNA_TEST_ACCOUNT_HOME'] = $F.Home
        $psi.Environment['YURUNA_TEST_REAL_GETENT'] = (Get-Command getent -CommandType Application -ErrorAction Stop).Source
        $psi.Environment['YURUNA_SG_RELAUNCH'] = '1'
        $psi.Environment['YURUNA_RUNTIME_DIR'] = $F.Runtime
        $psi.Environment['YURUNA_LOG_DIR'] = $F.Log
        $psi.Environment['CHAIN_OUT'] = Join-Path $F.Base "runner.$([guid]::NewGuid().ToString('N')).out"
        $psi.Environment['CHAIN_ERR'] = Join-Path $F.Base "runner.$([guid]::NewGuid().ToString('N')).err"
        foreach ($name in @('YURUNA_CONFIG_PATH', 'YURUNA_RUNNER_RELAUNCH', 'YURUNA_CACHING_PROXY_SERVICE_IP', 'YURUNA_STATUS_PUBLIC_URL', 'YURUNA_FAULT_POINTS')) { [void]$psi.Environment.Remove($name) }
        foreach ($name in $Environment.Keys) { $psi.Environment[$name] = [string]$Environment[$name] }
        $process = [System.Diagnostics.Process]::Start($psi)
        $script:Started.Add($process)
        return $process
    }

    function Wait-Capture {
        [CmdletBinding()]
        [OutputType([pscustomobject])]
        param([hashtable]$F, [int]$Index = 0, [int]$Seconds = 180, [System.Diagnostics.Process]$Runner)
        $until = [DateTime]::UtcNow.AddSeconds($Seconds)
        while ([DateTime]::UtcNow -lt $until) {
            $files = @(Get-ChildItem -LiteralPath $F.Runtime -Filter 'stub-capture.*.json' -ErrorAction SilentlyContinue | Sort-Object Name)
            if ($files.Count -gt $Index) {
                Start-Sleep -Milliseconds 200
                return (Get-Content -LiteralPath $files[$Index].FullName -Raw | ConvertFrom-Json)
            }
            if ($Runner -and $Runner.HasExited) { break }
            Start-Sleep -Milliseconds 250
        }
        return $null
    }

    function Get-ChainDiagnostic {
        [CmdletBinding()]
        [OutputType([string])]
        param([hashtable]$F)
        $text = @(Get-ChildItem -LiteralPath $F.Base -Filter 'runner.*' -ErrorAction SilentlyContinue | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw -ErrorAction SilentlyContinue }) -join "`n"
        $outer = Join-Path $F.Runtime 'outer.log'
        if (Test-Path -LiteralPath $outer) { $text += "`n" + (Get-Content -LiteralPath $outer -Raw) }
        $plain = ($text -replace "`e\[[0-9;?]*[A-Za-z]", '') -replace '[\x00-\x08\x0B\x0C\x0E-\x1F]', ''
        if ($plain.Length -gt 3000) { $plain = $plain.Substring($plain.Length - 3000) }
        return $plain
    }

    function Read-ChainText {
        <#
        .SYNOPSIS
            A whole text file as one string, read while the chain's processes may still be appending to it.
        .DESCRIPTION
            Get-Content -Raw of a file that grows during the read returns several
            strings, one per chunk, and a [string] parameter refuses an array of
            more than one element ("Cannot process argument transformation on
            parameter 'Actual'"). A shared-read stream returns one string
            whatever the writers do, and a file that is not there yet reads as
            empty.
        #>
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][string]$Path)
        try {
            $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
            $stream = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
            $reader = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::UTF8)
            try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
        } catch [System.IO.IOException] { return '' } catch [System.UnauthorizedAccessException] { return '' }
    }

    function Wait-ChainCycleRow {
        <#
        .SYNOPSIS
            The resident's first 'cycle' phase row (perf/phases beside the
            chain's runtime folder), or $null when none appears in time.
        #>
        [CmdletBinding()]
        [OutputType([pscustomobject])]
        param([hashtable]$F, [int]$Seconds = 240, [System.Diagnostics.Process]$Runner)
        $dir = Join-Path $F.Base 'perf/phases'
        $until = [DateTime]::UtcNow.AddSeconds($Seconds)
        while ([DateTime]::UtcNow -lt $until) {
            foreach ($file in @(Get-ChildItem -LiteralPath $dir -Filter '*.jsonl' -ErrorAction SilentlyContinue)) {
                foreach ($line in @((Read-ChainText -Path $file.FullName) -split "`n")) {
                    if (-not $line.Trim()) { continue }
                    try { $row = $line | ConvertFrom-Json } catch { continue }
                    if ($row.phase -ceq 'cycle' -and $row.scope -ceq 'resident') { return $row }
                }
            }
            if ($Runner -and $Runner.HasExited) { break }
            Start-Sleep -Milliseconds 500
        }
        return $null
    }

    function Wait-ChainRunnerFault {
        <#
        .SYNOPSIS
            The chain's status.json once the resident has published the fault
            of the given cycle (its runnerFault names that cycle's generation,
            <runnerInstanceId>:<cycle>) or, with -FailureClass, the first fault
            of that class; $null when none appears in time.
        .DESCRIPTION
            The resident writes its cycle row first and the fault after the
            crash accounting, so a case that read the row cannot yet read the
            verdict; this waits for the later write. The row itself does not
            name the generation: only the cycle worker runs under it. The
            supervisor's record of an escaped exception names no attempt at
            all, which is what the class match is for.
        #>
        [CmdletBinding()]
        [OutputType([pscustomobject])]
        param([hashtable]$F, [int]$Cycle = 1, [string]$FailureClass, [int]$Seconds = 120, [System.Diagnostics.Process]$Runner)
        $path = Join-Path $F.Runtime 'status.json'
        $until = [DateTime]::UtcNow.AddSeconds($Seconds)
        while ([DateTime]::UtcNow -lt $until) {
            $text = Read-ChainText -Path $path
            if ($text.Trim()) {
                try {
                    $doc = $text | ConvertFrom-Json
                    $fault = $doc.runnerFault
                    if ($fault) {
                        $matched = if ($FailureClass) { [string]$fault.failureClass -ceq $FailureClass } else { [string]$fault.attemptGeneration -match "^[0-9a-f]{32}:$Cycle$" }
                        if ($matched) { return $doc }
                    }
                } catch { $null = $_ }
            }
            if ($Runner -and $Runner.HasExited) { break }
            Start-Sleep -Milliseconds 500
        }
        return $null
    }

    function Get-ChainFaultLogPid {
        <#
        .SYNOPSIS
            The process that fired the named fault point, read from the
            chain's fault-injection.log; 0 when no such line exists yet.
        #>
        [CmdletBinding()]
        [OutputType([int])]
        param([hashtable]$F, [string]$Point)
        $text = Read-ChainText -Path (Join-Path $F.Runtime 'fault-injection.log')
        $m = [regex]::Match($text, "pid=(\d+) point=$([regex]::Escape($Point)) action=")
        return $(if ($m.Success) { [int]$m.Groups[1].Value } else { 0 })
    }

    function Set-ChainStepTimeout {
        <#
        .SYNOPSIS
            Shrink cycle.stepTimeoutSeconds in the chain's private
            configuration: the bound the cycle worker arms its step
            watchdog with, read from that file at every spawn.
        #>
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Test fixture: rewrites the private configuration copy the chain reads.')]
        [CmdletBinding()]
        param([hashtable]$F, [int]$Seconds)
        $text = [System.IO.File]::ReadAllText($F.Config)
        $edited = [regex]::Replace($text, '(?m)^(\s*stepTimeoutSeconds:\s*)\d+', ('${1}' + $Seconds))
        if ($edited -ceq $text) { throw "cycle.stepTimeoutSeconds not found in $($F.Config)" }
        [System.IO.File]::WriteAllText($F.Config, $edited)
    }

    function Initialize-ChainPrivateRoot {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Test fixture: creates the private root under the test HOME with owner-only modes.')]
        [CmdletBinding()]
        [OutputType([string])]
        param([hashtable]$F)
        $root = Join-Path $F.Home '.yuruna/host-repair'
        $null = New-Item -ItemType Directory -Path $root -Force
        foreach ($dir in @((Join-Path $F.Home '.yuruna'), $root)) { [IO.File]::SetUnixFileMode($dir, [IO.UnixFileMode]'UserRead, UserWrite, UserExecute') }
        return $root
    }

    function New-ChainHandoff {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Test fixture: closes the test gate and issues a handoff on it.')]
        [CmdletBinding()]
        [OutputType([pscustomobject])]
        param([hashtable]$F, [string]$Root, [hashtable]$Reclaimed = @{})
        $gate = Get-YurunaRunnerGateState -RuntimeDir $F.Runtime -PrivateRoot $Root
        $closed = Set-YurunaRunnerGate -State closed -RequestID $script:RequestID -Attempt 1 -RuntimeDir $F.Runtime `
            -ExpectedGeneration ([string]$gate.Generation) -Reclaimed $Reclaimed -PrivateRoot $Root -Confirm:$false
        if (-not $closed.Written) { throw "gate not closed: $($closed.Reason)" }
        $token = New-YurunaRunnerHandoffToken -RequestID $script:RequestID -Attempt 1 -RuntimeDir $F.Runtime -Purpose new-outer `
            -ExpiresInMilliseconds 600000 -ExpectedGeneration $closed.Generation -Reclaimed $Reclaimed -PrivateRoot $Root -Confirm:$false
        if (-not $token.Issued) { throw "handoff not issued: $($token.Reason)" }
        return $token
    }

    function Start-PwshStandIn {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Test fixture: a disposable stand-in process the suite kills in AfterAll.')]
        [CmdletBinding()]
        [OutputType([System.Diagnostics.Process])]
        param([string]$Command)
        $psi = [System.Diagnostics.ProcessStartInfo]::new($script:Pwsh)
        foreach ($a in @('-NoProfile', '-NonInteractive', '-Command', $Command)) { $psi.ArgumentList.Add($a) }
        $psi.UseShellExecute = $false
        $process = [System.Diagnostics.Process]::Start($psi)
        $script:Started.Add($process)
        return $process
    }

    function Get-DeadProcessIdentity {
        [CmdletBinding()]
        [OutputType([hashtable])]
        param()
        $p = Start-PwshStandIn -Command 'Start-Sleep -Milliseconds 300'
        $start = $p.StartTime.ToUniversalTime()
        $p.WaitForExit()
        return @{ Pid = $p.Id; Start = $start }
    }
}

AfterAll {
    foreach ($p in @($script:Started)) { try { if (-not $p.HasExited) { $p.Kill($true) } } catch { $null = $_ } }
}

Describe 'Case A: every operator option crosses outer -> cycle -> inner' -Tag 'Host:linux' -Skip:(-not $script:CanRunChain) {
    It 'binds all six options in the real inner param block, with no pull and no host service' {
        $f = New-ChainTree -StubInner
        $runner = $null
        try {
            $runner = Start-ChainRunner -F $f -Arguments @('-ConfigPath', $f.Config, '-NoGitPull', '-NoHostService', '-SkipPreCycleConfigCheck', '-CycleDelaySeconds', '7', '-LogLevel', 'Debug')
            $seen = Wait-Capture -F $f -Runner $runner
            Assert-NotNull $seen (Get-ChainDiagnostic -F $f)
            Assert-Equal -Expected $f.Config -Actual $seen.configPath
            foreach ($name in @('NoGitPull', 'NoHostService', 'SkipPreCycleConfigCheck')) {
                Assert-True ([bool]$seen.bound.$name) "$name reached the inner"
            }
            Assert-Equal -Expected 7 -Actual ([int]$seen.bound.CycleDelaySeconds)
            Assert-Equal -Expected 'Debug' -Actual $seen.bound.LogLevel
            Assert-Equal -Expected '1' -Actual $seen.relaunch
            Assert-Equal -Expected '1' -Actual $seen.nonInteractive
            Assert-True (@($seen.commandLine) -contains '-NonInteractive') 'the inner runs -NonInteractive'
            Assert-Match -Pattern '^[0-9a-f]{32}:1$' -Actual ([string]$seen.generation)
            Assert-True ([string]::IsNullOrEmpty($seen.preflight)) 'an ordinary cycle carries no preflight'
            $cycleRecord = Get-Content -LiteralPath (Join-Path $f.Runtime 'runner.cycle.json') -Raw | ConvertFrom-Json
            Assert-Equal -Expected $seen.parentPid -Actual $cycleRecord.pid -Because 'runner.cycle.json names the inner''s parent'
            Assert-Equal -Expected $runner.Id -Actual $cycleRecord.outerPid
            Assert-Equal -Expected "$($runner.Id)" -Actual (Get-Content -LiteralPath (Join-Path $f.Runtime 'runner.pid') -Raw).Trim()
            $gitCalls = if (Test-Path -LiteralPath $f.GitLog) { Get-Content -LiteralPath $f.GitLog -Raw } else { '' }
            Assert-False ($gitCalls -match '(^|\s)(pull|fetch)(\s|$)') "no pull or fetch under -NoGitPull: $gitCalls"
            Assert-False (Test-Path -LiteralPath (Join-Path $f.Runtime 'server.pid')) 'no host service under -NoHostService'
            $launch = Read-YurunaRunnerLaunchRecord -RuntimeDir $f.Runtime -PrivateRoot (Join-Path $f.Home '.yuruna/host-repair')
            Assert-True $launch.Valid "launch record ($($launch.Reason))"
            $p = $launch.Record['parameters']
            Assert-Equal -Expected $f.Config -Actual $p['ConfigPath']
            Assert-True ($p['NoGitPull'] -and $p['NoHostService'] -and $p['SkipPreCycleConfigCheck']) 'switches recorded'
            Assert-Equal -Expected 7 -Actual $p['CycleDelaySeconds']
            Assert-Equal -Expected 'Debug' -Actual $p['LogLevel']
        } finally {
            if ($runner -and -not $runner.HasExited) { $runner.Kill($true) }
            Remove-YurunaTestTempDir $f.Base
        }
    }
}

Describe 'Case A2: a runner started by a relative path from its checkout is that checkout''s' -Tag 'Host:linux' -Skip:(-not $script:CanRunChain) {
    It 'classifies the documented `pwsh operate/Start-TestRunner.ps1` launch as AliveOwned and plans its reclaim' {
        $f = New-ChainTree -StubInner
        $runner = $null
        try {
            $root = Initialize-ChainPrivateRoot -F $f
            $runner = Start-ChainRunner -F $f -Relative -Arguments @('-ConfigPath', $f.Config, '-NoGitPull', '-NoHostService', '-SkipPreCycleConfigCheck')
            $seen = Wait-Capture -F $f -Runner $runner
            Assert-NotNull $seen (Get-ChainDiagnostic -F $f)
            $commandLine = ((Get-Content -LiteralPath "/proc/$($runner.Id)/cmdline" -Raw) -replace [char]0, ' ').Trim()
            Assert-Match -Pattern ' operate/Start-TestRunner\.ps1( |$)' -Actual $commandLine -Because 'the runner was started by a relative path'
            $snapshot = Get-YurunaRunnerSnapshot -RuntimeDir $f.Runtime -RepoRoot $f.Tree -PrivateRoot $root
            Assert-Equal -Expected 'AliveOwned' -Actual $snapshot.Outer.State -Because "outer: $($snapshot.Outer.Reason)"
            Assert-Equal -Expected 'AliveOwned' -Actual $snapshot.Cycle.State -Because "cycle: $($snapshot.Cycle.Reason)"
            $plan = New-YurunaRunnerReclaimPlan -Snapshot $snapshot
            Assert-True $plan.Reclaimable "no refusal ($(@($plan.Refusals | ForEach-Object { "$($_.Role):$($_.Reason)" }) -join ','))"
            Assert-True (@($plan.Roots | Where-Object { $_.Role -eq 'outer' -and $_.Pid -eq $runner.Id }).Count -eq 1) 'the outer is a reclaim root'
        } finally {
            if ($runner -and -not $runner.HasExited) { $runner.Kill($true) }
            Remove-YurunaTestTempDir $f.Base
        }
    }
}

Describe 'Case B: a handoff resume keeps the controls and admits only its preflight chain' -Tag 'Host:linux' -Skip:(-not $script:CanRunChain) {
    It 'removes only the reclaimed runner record, runs the preflight with the token, then the barrier cycle after release' {
        $f = New-ChainTree -StubInner
        $runner = $null
        try {
            $root = Initialize-ChainPrivateRoot -F $f
            $dead = Get-DeadProcessIdentity
            Set-Content -LiteralPath (Join-Path $f.Runtime 'runner.pid') -Value "$($dead.Pid)" -Encoding utf8NoBOM
            Set-Content -LiteralPath (Join-Path $f.Runtime 'runner.start') -Value $dead.Start.ToString('o') -Encoding utf8NoBOM
            foreach ($name in @('control.cycle-pause', 'control.lab-hold')) { Set-Content -LiteralPath (Join-Path $f.Runtime $name) -Value 'x' -Encoding utf8NoBOM }
            $token = New-ChainHandoff -F $f -Root $root -Reclaimed @{ outer = @{ pid = $dead.Pid; startTimeUnixMs = ([DateTimeOffset]$dead.Start).ToUnixTimeMilliseconds() } }
            $runner = Start-ChainRunner -F $f -Arguments @('-ConfigPath', $f.Config, '-NoGitPull', '-NoHostService', '-SkipPreCycleConfigCheck',
                '-HandoffResume', '-HandoffToken', $token.TokenId)
            $preflight = Wait-Capture -F $f -Runner $runner
            Assert-NotNull $preflight (Get-ChainDiagnostic -F $f)
            Assert-Equal -Expected '1' -Actual $preflight.preflight
            Assert-Equal -Expected $token.TokenId -Actual $preflight.token
            Assert-Equal -Expected "$($runner.Id)" -Actual (Get-Content -LiteralPath (Join-Path $f.Runtime 'runner.pid') -Raw).Trim() -Because 'the dead generation was removed and replaced'
            foreach ($name in @('control.cycle-pause', 'control.lab-hold')) {
                Assert-True (Test-Path -LiteralPath (Join-Path $f.Runtime $name)) "$name survived the resumed startup"
            }
            $gate = Get-YurunaRunnerGateState -RuntimeDir $f.Runtime -PrivateRoot $root
            $done = Complete-YurunaRunnerHandoff -TokenID $token.TokenId -Verdict released -ExpectedGeneration ([string]$gate.Generation) -PrivateRoot $root -Confirm:$false
            Assert-True $done.Completed "handoff completed ($($done.Reason))"
            Set-Content -LiteralPath (Join-Path $f.Runtime 'stub.release') -Value 'go' -Encoding utf8NoBOM
            $barrier = Wait-Capture -F $f -Index 1 -Runner $runner
            Assert-NotNull $barrier (Get-ChainDiagnostic -F $f)
            Assert-Equal -Expected $script:RequestID -Actual $barrier.barrier -Because 'the first ordinary cycle carries the barrier'
            Assert-True ([string]::IsNullOrEmpty($barrier.preflight)) 'no preflight after the release'
            foreach ($name in @('control.cycle-pause', 'control.lab-hold')) {
                Assert-True (Test-Path -LiteralPath (Join-Path $f.Runtime $name)) "$name is still left for its consumer"
            }
        } finally {
            if ($runner -and -not $runner.HasExited) { $runner.Kill($true) }
            Remove-YurunaTestTempDir $f.Base
        }
    }
    It 'refuses to take over a live runner record, acknowledging the failure, and leaves that runner alive' {
        $f = New-ChainTree -StubInner
        $standIn = $null
        $runner = $null
        try {
            $root = Initialize-ChainPrivateRoot -F $f
            $standIn = Start-PwshStandIn -Command 'Start-Sleep -Seconds 120'
            Start-Sleep -Milliseconds 500
            Set-Content -LiteralPath (Join-Path $f.Runtime 'runner.pid') -Value "$($standIn.Id)" -Encoding utf8NoBOM
            Set-Content -LiteralPath (Join-Path $f.Runtime 'runner.start') -Value $standIn.StartTime.ToUniversalTime().ToString('o') -Encoding utf8NoBOM
            # The live runner's own state, mid-cycle: a refused resume must not
            # rewrite it or narrate a crash it never had.
            $statePath = Join-Path $f.Runtime 'runner.state.json'
            $liveState = '{"current":"in-cycle","since":"2026-09-25T00:00:00Z","runID":"live-runner","writerPid":' + $standIn.Id + ',"history":[]}'
            [System.IO.File]::WriteAllText($statePath, $liveState)
            $token = New-ChainHandoff -F $f -Root $root
            $runner = Start-ChainRunner -F $f -Arguments @('-ConfigPath', $f.Config, '-NoGitPull', '-NoHostService', '-SkipPreCycleConfigCheck',
                '-HandoffResume', '-HandoffToken', $token.TokenId)
            Assert-True ($runner.WaitForExit(180000)) 'the resumed runner exits'
            Assert-Equal -Expected 1 -Actual $runner.ExitCode -Because (Get-ChainDiagnostic -F $f)
            $ack = Get-Content -LiteralPath (Join-Path $root "runner-handoff.$($token.TokenId).ack.json") -Raw | ConvertFrom-Json
            Assert-Equal -Expected 'failed' -Actual $ack.state
            Assert-Equal -Expected 'other-runner' -Actual $ack.failureReason
            Assert-False $standIn.HasExited 'the live runner was not touched'
            Assert-Equal -Expected "$($standIn.Id)" -Actual (Get-Content -LiteralPath (Join-Path $f.Runtime 'runner.pid') -Raw).Trim() -Because 'its record was not deleted'
            Assert-Equal -Expected $liveState -Actual ([System.IO.File]::ReadAllText($statePath)) -Because 'the live runner''s state was not reset'
        } finally {
            # A runner still alive after a failed wait keeps writing into the
            # tree the removal below is about to take away.
            if ($runner -and -not $runner.HasExited) { $runner.Kill($true); [void]$runner.WaitForExit(5000) }
            if ($standIn -and -not $standIn.HasExited) { $standIn.Kill(); [void]$standIn.WaitForExit(5000) }
            Remove-YurunaTestTempDir $f.Base -Attempts 5
        }
    }
}

Describe 'Case D: a startup refusal ends the launch record cleanly' -Tag 'Host:linux' -Skip:(-not $script:CanRunChain) {
    It 'marks the record ended with a clean exit when the pre-cycle configuration check refuses the start' {
        $f = New-ChainTree -StubInner
        $runner = $null
        try {
            $root = Initialize-ChainPrivateRoot -F $f
            # A stand-in gate script that refuses every configuration.
            [System.IO.File]::WriteAllText((Join-Path $f.Tree 'operate/Test-RunnerConfig.ps1'),
                "[CmdletBinding()]`nparam([switch]`$SkipSend, [string]`$ConfigPath, [switch]`$ExpectStorageConfigured)`nexit 1`n")
            $runner = Start-ChainRunner -F $f -Arguments @('-ConfigPath', $f.Config, '-NoGitPull', '-NoHostService')
            Assert-True ($runner.WaitForExit(180000)) 'the refused runner exits'
            Assert-Equal -Expected 1 -Actual $runner.ExitCode -Because (Get-ChainDiagnostic -F $f)
            $launch = Read-YurunaRunnerLaunchRecord -RuntimeDir $f.Runtime -PrivateRoot $root
            Assert-True $launch.Valid "launch record ($($launch.Reason))"
            Assert-Equal -Expected $runner.Id -Actual ([int]$launch.Record['runner']['pid']) -Because 'the record is this runner''s'
            Assert-True ([bool]$launch.Record['cleanExit']) 'a refusal is an orderly exit, not a crash to restart'
            Assert-NotNull $launch.Record['endedUtc']
            Assert-Equal -Expected 0 -Actual @(Get-ChildItem -LiteralPath $f.Runtime -Filter 'stub-capture.*.json' -ErrorAction SilentlyContinue).Count -Because 'no cycle ran'
        } finally {
            if ($runner -and -not $runner.HasExited) { $runner.Kill($true) }
            Remove-YurunaTestTempDir $f.Base
        }
    }
}

Describe 'Case C: the real inner runs only its preflight and acknowledges it' -Tag 'Host:linux' -Skip:(-not $script:KvmHost) {
    It 'acknowledges from the final ancestry, parks, and exits without any ordinary cycle work' {
        $f = New-ChainTree
        $runner = $null
        try {
            $root = Initialize-ChainPrivateRoot -F $f
            $token = New-ChainHandoff -F $f -Root $root
            $runner = Start-ChainRunner -F $f -Arguments @('-ConfigPath', $f.Config, '-NoGitPull', '-NoHostService', '-SkipPreCycleConfigCheck',
                '-HandoffResume', '-HandoffToken', $token.TokenId)
            $ready = Wait-YurunaRunnerReadiness -TokenID $token.TokenId -Deadline (New-YurunaDeadline -TotalMs 240000) -PrivateRoot $root
            Assert-True ($ready.State -in @('ready', 'failed')) "acknowledged: $($ready.State) $($ready.Reason) $(Get-ChainDiagnostic -F $f)"
            if ($ready.State -eq 'failed') {
                Assert-Match -Pattern '^probe-' -Actual ([string]$ready.Reason) -Because 'only the host probe itself may fail here'
            }
            # Recovery-pending, never released: the chain must not reach an
            # ordinary cycle on this host.
            $gate = Get-YurunaRunnerGateState -RuntimeDir $f.Runtime -PrivateRoot $root
            $null = Complete-YurunaRunnerHandoff -TokenID $token.TokenId -Verdict recovery-pending -ExpectedGeneration ([string]$gate.Generation) -PrivateRoot $root -Confirm:$false
            $outerLog = Join-Path $f.Runtime 'outer.log'
            $until = [DateTime]::UtcNow.AddSeconds(120)
            while ([DateTime]::UtcNow -lt $until -and (Read-ChainText -Path $outerLog) -notmatch 'handoff preflight finished') {
                Start-Sleep -Milliseconds 500
            }
            Assert-True ((Read-ChainText -Path $outerLog) -match 'handoff preflight finished') "the outer never logged the end of the preflight: $(Get-ChainDiagnostic -F $f)"
            Assert-False (Test-Path -LiteralPath (Join-Path $f.Runtime 'status.json')) 'a preflight writes no status document'
            Assert-False (Test-Path -LiteralPath (Join-Path $f.Runtime 'host.registration.json')) 'a preflight registers nothing'
            Assert-True (Test-Path -LiteralPath (Join-Path $f.Runtime 'inner.start')) 'the inner published its start record'
        } finally {
            if ($runner -and -not $runner.HasExited) { $runner.Kill($true) }
            Remove-YurunaTestTempDir $f.Base
        }
    }
}

# Only inject faults that stop the real inner process before host detection.
# See https://yuruna.link/42e220c4-0014
Describe 'Chaos: a fault inside the real chain ends as a scored non-pass and the runner survives it' -Tag 'Host:linux' -Skip:(-not $script:CanRunChain) {
    It 'scores a cycle process that dies after loading its modules, without starting an inner' {
        $f = New-ChainTree -StubInner
        $runner = $null
        try {
            $null = New-Item -ItemType File -Path (Join-Path $f.Runtime 'fault-injection.enabled')
            $runner = Start-ChainRunner -F $f -Environment @{ YURUNA_FAULT_POINTS = 'cycle-import' } `
                -Arguments @('-ConfigPath', $f.Config, '-NoGitPull', '-NoHostService', '-SkipPreCycleConfigCheck')
            $row = Wait-ChainCycleRow -F $f -Runner $runner
            Assert-NotNull $row (Get-ChainDiagnostic -F $f)
            Assert-True ($row.outcome -in @('cycle-aborted', 'outcome-unrecorded')) "a dead cycle process is never a pass: $($row.outcome)"
            Assert-Match -Pattern 'point=cycle-import action=throw' -Actual (Read-ChainText -Path (Join-Path $f.Runtime 'fault-injection.log'))
            Assert-Equal -Expected 0 -Actual @(Get-ChildItem -LiteralPath $f.Runtime -Filter 'stub-capture.*.json' -ErrorAction SilentlyContinue).Count -Because 'no inner was started'
            Start-Sleep -Seconds 2
            Assert-False $runner.HasExited "the resident keeps running: $(Get-ChainDiagnostic -F $f)"
            $health = Get-Content -LiteralPath (Join-Path $f.Runtime 'runner.framework-health.json') -Raw | ConvertFrom-Json
            Assert-True ([int]$health.streak -ge 1) 'the framework-health streak counts the dispatch that produced no outcome'
        } finally {
            if ($runner -and -not $runner.HasExited) { $runner.Kill($true) }
            Remove-YurunaTestTempDir $f.Base
        }
    }

    It 'scores a real inner that dies before it records itself, with the cycle process''s record naming it and nothing live behind it' {
        $f = New-ChainTree
        $runner = $null
        try {
            $null = New-Item -ItemType File -Path (Join-Path $f.Runtime 'fault-injection.enabled')
            $runner = Start-ChainRunner -F $f -Environment @{ YURUNA_FAULT_POINTS = 'before-inner-pid' } `
                -Arguments @('-ConfigPath', $f.Config, '-NoGitPull', '-NoHostService', '-SkipPreCycleConfigCheck')
            $row = Wait-ChainCycleRow -F $f -Runner $runner
            Assert-NotNull $row (Get-ChainDiagnostic -F $f)
            Assert-Equal -Expected 'fail' -Actual $row.outcome -Because "the cycle process recorded the inner's exit: $(Get-ChainDiagnostic -F $f)"
            $innerPid = Get-ChainFaultLogPid -F $f -Point 'before-inner-pid'
            Assert-True ($innerPid -gt 0) "the inner fired the point: $(Get-ChainDiagnostic -F $f)"
            Assert-Match -Pattern "pid=$innerPid point=before-inner-pid action=throw" -Actual (Read-ChainText -Path (Join-Path $f.Runtime 'fault-injection.log'))
            Assert-Null (Get-Process -ID $innerPid -ErrorAction SilentlyContinue) "inner $innerPid is gone"
            # The cycle worker records the inner it starts before that inner
            # can record itself, so the watchdog is armed from the spawn and the
            # record names the inner that died.
            Assert-True (Test-Path -LiteralPath (Join-Path $f.Runtime 'inner.start')) 'the cycle process wrote the start record'
            Assert-StringEqual ([string]$innerPid) (Read-ChainText -Path (Join-Path $f.Runtime 'inner.pid')).Trim() 'inner.pid names the inner that fired the point'
            $status = Wait-ChainRunnerFault -F $f -Runner $runner
            Assert-NotNull $status "the resident published the attempt's fault: $(Get-ChainDiagnostic -F $f)"
            Assert-Equal -Expected 'inner_exited' -Actual ([string]$status.runnerFault.failureClass)
            Assert-Match -Pattern 'inner exited 1\b' -Actual ([string]$status.runnerStateReason) -Because 'an unhandled throw ends the inner with code 1'
            $result = Get-Content -LiteralPath (Join-Path $f.Runtime 'recovery.result.json') -Raw | ConvertFrom-Json
            Assert-Equal -Expected 'failed' -Actual ([string]$result.outcome) -Because 'a recorded non-zero exit with no failure record is a failed cycle'
            Assert-Equal -Expected 'unknown' -Actual ([string]$result.failureClass) -Because 'the inner left no failure record to classify from'
            Assert-Equal -Expected ([string]$status.runnerFault.attemptGeneration) -Actual ([string]$result.cycleGeneration)
            $health = Get-Content -LiteralPath (Join-Path $f.Runtime 'runner.framework-health.json') -Raw | ConvertFrom-Json
            Assert-Equal -Expected 0 -Actual ([int]$health.streak) -Because 'a recorded inner failure is a verdict, not a cycle process that died'
            Assert-False $runner.HasExited "the resident keeps running: $(Get-ChainDiagnostic -F $f)"
        } finally {
            if ($runner -and -not $runner.HasExited) { $runner.Kill($true) }
            Remove-YurunaTestTempDir $f.Base
        }
    }

    It 'scores a real inner that dies once its modules loaded as a recorded inner exit, not a framework strike' {
        $f = New-ChainTree
        $runner = $null
        try {
            $null = New-Item -ItemType File -Path (Join-Path $f.Runtime 'fault-injection.enabled')
            $runner = Start-ChainRunner -F $f -Environment @{ YURUNA_FAULT_POINTS = 'inner-import' } `
                -Arguments @('-ConfigPath', $f.Config, '-NoGitPull', '-NoHostService', '-SkipPreCycleConfigCheck')
            $row = Wait-ChainCycleRow -F $f -Runner $runner
            Assert-NotNull $row (Get-ChainDiagnostic -F $f)
            # The cycle worker outlived its inner and recorded the exit, so the
            # resident scores the verdict from the record rather than guessing
            # from a dead cycle worker.
            Assert-Equal -Expected 'fail' -Actual $row.outcome -Because "the cycle process recorded the inner's exit: $(Get-ChainDiagnostic -F $f)"
            $innerPid = Get-ChainFaultLogPid -F $f -Point 'inner-import'
            Assert-True ($innerPid -gt 0) "the inner fired the point: $(Get-ChainDiagnostic -F $f)"
            Assert-Match -Pattern "pid=$innerPid point=inner-import action=throw" -Actual (Read-ChainText -Path (Join-Path $f.Runtime 'fault-injection.log'))
            Assert-Null (Get-Process -ID $innerPid -ErrorAction SilentlyContinue) "inner $innerPid is gone"
            $status = Wait-ChainRunnerFault -F $f -Runner $runner
            Assert-NotNull $status "the resident published the attempt's fault: $(Get-ChainDiagnostic -F $f)"
            Assert-True ($status.runnerState -in @('fault', 'paused')) "runner state after the fault: $($status.runnerState)"
            Assert-Equal -Expected 'inner_exited' -Actual ([string]$status.runnerFault.failureClass)
            Assert-Match -Pattern 'inner exited 1\b' -Actual ([string]$status.runnerStateReason) -Because 'an unhandled throw ends the inner with code 1'
            # The typed result the resident recorded before reacting to the cycle.
            $result = Get-Content -LiteralPath (Join-Path $f.Runtime 'recovery.result.json') -Raw | ConvertFrom-Json
            Assert-Equal -Expected 'failed' -Actual ([string]$result.outcome) -Because 'a recorded non-zero exit with no failure record is a failed cycle'
            Assert-Equal -Expected 'unknown' -Actual ([string]$result.failureClass) -Because 'the inner left no failure record to classify from'
            Assert-Equal -Expected ([string]$status.runnerFault.attemptGeneration) -Actual ([string]$result.cycleGeneration)
            Assert-Match -Pattern 'inner exited 1\b' -Actual ([string]$result.reason)
            $health = Get-Content -LiteralPath (Join-Path $f.Runtime 'runner.framework-health.json') -Raw | ConvertFrom-Json
            Assert-Equal -Expected 0 -Actual ([int]$health.streak) -Because 'a recorded inner failure is a verdict, not a cycle process that died'
            Assert-False $runner.HasExited "the resident keeps running: $(Get-ChainDiagnostic -F $f)"
        } finally {
            if ($runner -and -not $runner.HasExited) { $runner.Kill($true) }
            Remove-YurunaTestTempDir $f.Base
        }
    }

    It 'scores a real inner that ends at its first step heartbeat with the exit code the fault set' {
        $f = New-ChainTree
        $runner = $null
        try {
            $null = New-Item -ItemType File -Path (Join-Path $f.Runtime 'fault-injection.enabled')
            # The first heartbeat write follows inner.pid immediately, so the
            # inner leaves its record behind with nothing live to clean it up.
            $runner = Start-ChainRunner -F $f -Environment @{ YURUNA_FAULT_POINTS = 'step-heartbeat:exit' } `
                -Arguments @('-ConfigPath', $f.Config, '-NoGitPull', '-NoHostService', '-SkipPreCycleConfigCheck')
            $row = Wait-ChainCycleRow -F $f -Runner $runner
            Assert-NotNull $row (Get-ChainDiagnostic -F $f)
            Assert-Equal -Expected 'fail' -Actual $row.outcome -Because "an inner that ended before any work is never a pass: $(Get-ChainDiagnostic -F $f)"
            $innerPid = Get-ChainFaultLogPid -F $f -Point 'step-heartbeat'
            Assert-True ($innerPid -gt 0) "the inner fired the point: $(Get-ChainDiagnostic -F $f)"
            Assert-Match -Pattern "pid=$innerPid point=step-heartbeat action=exit" -Actual (Read-ChainText -Path (Join-Path $f.Runtime 'fault-injection.log'))
            Assert-Null (Get-Process -ID $innerPid -ErrorAction SilentlyContinue) "inner $innerPid is gone"
            $status = Wait-ChainRunnerFault -F $f -Runner $runner
            Assert-NotNull $status "the resident published the attempt's fault: $(Get-ChainDiagnostic -F $f)"
            Assert-Equal -Expected 'inner_exited' -Actual ([string]$status.runnerFault.failureClass)
            Assert-Match -Pattern 'inner exited 97\b' -Actual ([string]$status.runnerStateReason) -Because 'the exit code the fault set reaches the resident unchanged'
            $result = Get-Content -LiteralPath (Join-Path $f.Runtime 'recovery.result.json') -Raw | ConvertFrom-Json
            Assert-Equal -Expected 'failed' -Actual ([string]$result.outcome)
            Assert-Equal -Expected 'unknown' -Actual ([string]$result.failureClass) -Because 'the inner left no failure record to classify from'
            Assert-Equal -Expected 97 -Actual ([int]$result.exitCode)
            Assert-Equal -Expected ([string]$status.runnerFault.attemptGeneration) -Actual ([string]$result.cycleGeneration)
            Assert-False $runner.HasExited "the resident keeps running: $(Get-ChainDiagnostic -F $f)"
        } finally {
            if ($runner -and -not $runner.HasExited) { $runner.Kill($true) }
            Remove-YurunaTestTempDir $f.Base
        }
    }

    It 'kills a real inner whose step heartbeat hangs, scores the stop as wait_timeout, and the runner survives the stall' {
        $f = New-ChainTree
        $runner = $null
        try {
            $null = New-Item -ItemType File -Path (Join-Path $f.Runtime 'fault-injection.enabled')
            # The hang sits at the inner's first heartbeat write, before any
            # preamble phase is published, so the step bound is the one that
            # applies: the chain's own configuration shrinks it from an hour
            # to seconds, and the watchdog's poll interval sets the case's
            # floor. The hang outlasts the case, so only a kill can end it.
            Set-ChainStepTimeout -F $f -Seconds 10
            $runner = Start-ChainRunner -F $f -Environment @{ YURUNA_FAULT_POINTS = 'step-heartbeat:hang'; YURUNA_FAULT_HANG_SECONDS = '900' } `
                -Arguments @('-ConfigPath', $f.Config, '-NoGitPull', '-NoHostService', '-SkipPreCycleConfigCheck')
            $deadline = [DateTime]::UtcNow.AddSeconds(120)
            do {
                $innerPid = Get-ChainFaultLogPid -F $f -Point 'step-heartbeat'
                if ($innerPid -or $runner.HasExited) { break }
                Start-Sleep -Milliseconds 200
            } while ([DateTime]::UtcNow -lt $deadline)
            Assert-True ($innerPid -gt 0) (Get-ChainDiagnostic -F $f)
            $cycleRecord = Read-ChainText -Path (Join-Path $f.Runtime 'runner.cycle.json') | ConvertFrom-Json
            @{
                innerPid = $innerPid; attemptGeneration = $cycleRecord.cycleGeneration
                guestKey = 'guest.ubuntu.server.26'; vmName = 'test-guest.ubuntu.server.26-01'
                code = 'sequence_step_active'; sequenceName = 'start.guest.ubuntu.server.26.ssh'
                arguments = @{ index = 3; total = 17; action = 'waitForSeconds'; description = 'private-value' }
                updatedAt = [DateTime]::UtcNow.ToString('o')
            } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $f.Runtime 'current-action.json')
            $row = Wait-ChainCycleRow -F $f -Runner $runner
            Assert-NotNull $row (Get-ChainDiagnostic -F $f)
            Assert-Equal -Expected 'fail' -Actual $row.outcome -Because "a killed inner is never a pass: $(Get-ChainDiagnostic -F $f)"
            $innerPid = Get-ChainFaultLogPid -F $f -Point 'step-heartbeat'
            Assert-True ($innerPid -gt 0) "the inner fired the point: $(Get-ChainDiagnostic -F $f)"
            Assert-Match -Pattern "pid=$innerPid point=step-heartbeat action=hang" -Actual (Read-ChainText -Path (Join-Path $f.Runtime 'fault-injection.log'))
            # The watchdog's verdict, recorded while the armed identity was
            # still proven: no phase was published, so the stop is a step
            # timeout against the shrunken bound, and the kill reached the inner.
            $killPath = Join-Path $f.Runtime 'runner.watchdog-kill.json'
            Assert-True (Test-Path -LiteralPath $killPath) "the watchdog left its stop record: $(Get-ChainDiagnostic -F $f)"
            $kill = Get-Content -LiteralPath $killPath -Raw | ConvertFrom-Json
            Assert-Equal -Expected 'wait_timeout' -Actual ([string]$kill.failureClass) -Because 'no preamble phase was published before the hang'
            Assert-Equal -Expected '' -Actual ([string]$kill.phase)
            Assert-Equal -Expected $innerPid -Actual ([int]$kill.innerPid)
            Assert-Match -Pattern '^[0-9a-f]{32}:1$' -Actual ([string]$kill.attemptGeneration) -Because 'the stop names the first cycle'
            Assert-Equal -Expected 10 -Actual ([int]$kill.timeoutSeconds)
            Assert-True ([int]$kill.stepHeartbeatAgeSeconds -gt 10) "the heartbeat was stale past the bound: $($kill.stepHeartbeatAgeSeconds)s"
            Assert-Match -Pattern "\[watchdog\] step heartbeat stale \d+s > bound 10s; killing inner PID $innerPid" -Actual (Read-ChainText -Path (Join-Path $f.Runtime 'outer.log'))
            Assert-Null (Get-Process -ID $innerPid -ErrorAction SilentlyContinue) "the watchdog killed inner $innerPid"
            # The cycle worker turns the kill into the failure record the
            # dashboard reads, since the inner left none.
            $synthPath = Join-Path $f.Log 'last_failure.json'
            Assert-True (Test-Path -LiteralPath $synthPath) "the cycle process synthesized last_failure.json: $(Get-ChainDiagnostic -F $f)"
            $synth = Get-Content -LiteralPath $synthPath -Raw | ConvertFrom-Json
            Assert-Equal -Expected 'watchdog_kill' -Actual ([string]$synth.reason)
            Assert-Equal -Expected 'wait_timeout' -Actual ([string]$synth.failureClass)
            Assert-Equal -Expected 'outer-watchdog' -Actual ([string]$synth.synthesizedBy)
            Assert-Equal -Expected 3 -Actual ([int]$synth.stepNumber)
            Assert-Equal -Expected 17 -Actual ([int]$synth.totalSteps)
            Assert-Equal -Expected 'waitForSeconds' -Actual ([string]$synth.actionVerb)
            Assert-Equal -Expected 'start.guest.ubuntu.server.26.ssh' -Actual ([string]$synth.sequenceName)
            Assert-Equal -Expected 'guest.ubuntu.server.26' -Actual ([string]$synth.guestKey)
            Assert-Equal -Expected 'test-guest.ubuntu.server.26-01' -Actual ([string]$synth.vmName)
            Assert-Match -Pattern 'step=3/17 action=waitForSeconds' -Actual ([string]$synth.description)
            $status = Wait-ChainRunnerFault -F $f -Runner $runner
            Assert-NotNull $status "the resident published the attempt's fault: $(Get-ChainDiagnostic -F $f)"
            Assert-True ($status.runnerState -in @('fault', 'paused')) "runner state after the stop: $($status.runnerState)"
            Assert-Equal -Expected ([string]$kill.attemptGeneration) -Actual ([string]$status.runnerFault.attemptGeneration) -Because 'the fault is the stopped attempt''s'
            Assert-Equal -Expected 'wait_timeout' -Actual ([string]$status.runnerFault.failureClass) -Because 'the resident takes the class from the stop record'
            Assert-Match -Pattern "watchdog killing inner PID $innerPid" -Actual ([string]$status.runnerFault.errorMessage)
            Assert-Match -Pattern 'step=3/17 action=waitForSeconds' -Actual ([string]$status.runnerFault.errorMessage)
            Assert-Equal -Expected 'waitForSeconds' -Actual ([string]$status.runnerFault.stepName)
            # The typed result classifies from the synthesized record: a failed
            # cycle of class wait_timeout, not an infrastructure stage.
            $result = Get-Content -LiteralPath (Join-Path $f.Runtime 'recovery.result.json') -Raw | ConvertFrom-Json
            Assert-Equal -Expected 'failed' -Actual ([string]$result.outcome)
            Assert-Equal -Expected 'wait_timeout' -Actual ([string]$result.failureClass) -Because 'the typed result reads the class from the synthesized record'
            Assert-Equal -Expected ([string]$kill.attemptGeneration) -Actual ([string]$result.cycleGeneration)
            Assert-False $runner.HasExited "the resident keeps running: $(Get-ChainDiagnostic -F $f)"
        } finally {
            if ($runner -and -not $runner.HasExited) { $runner.Kill($true) }
            Remove-YurunaTestTempDir $f.Base
        }
    }

    It 'survives a ledger read that throws inside the resident''s failure pause, publishing it as a script error' {
        $f = New-ChainTree
        $runner = $null
        try {
            $null = New-Item -ItemType File -Path (Join-Path $f.Runtime 'fault-injection.enabled')
            # See https://yuruna.link/42e220c4-0014
            $runner = Start-ChainRunner -F $f -Environment @{ YURUNA_FAULT_POINTS = 'inner-import,ledger-read' } `
                -Arguments @('-ConfigPath', $f.Config, '-NoGitPull', '-NoHostService', '-SkipPreCycleConfigCheck')
            $row = Wait-ChainCycleRow -F $f -Runner $runner
            Assert-NotNull $row (Get-ChainDiagnostic -F $f)
            Assert-Equal -Expected 'fail' -Actual $row.outcome -Because "the inner's exit was recorded: $(Get-ChainDiagnostic -F $f)"
            Assert-True ((Get-ChainFaultLogPid -F $f -Point 'inner-import') -gt 0) "the inner fired its point: $(Get-ChainDiagnostic -F $f)"
            $status = Wait-ChainRunnerFault -F $f -Runner $runner -FailureClass 'script_error'
            Assert-NotNull $status "the supervisor published the escaped exception: $(Get-ChainDiagnostic -F $f)"
            Assert-Equal -Expected 'paused' -Actual ([string]$status.runnerState) -Because 'the supervisor holds before re-entering the loop'
            Assert-Match -Pattern 'YurunaFaultInjected: ledger-read' -Actual ([string]$status.runnerFault.errorMessage) -Because 'the fault names the point that escaped'
            Assert-Match -Pattern 'YurunaFaultInjected: ledger-read' -Actual (Read-ChainText -Path (Join-Path $f.Runtime 'outer.log')) -Because 'the escape is logged with its message'
            # Only the resident reads the ledger in this flow, so every firing
            # of the point carries its pid; another pid would be a new reader.
            $firings = [regex]::Matches((Read-ChainText -Path (Join-Path $f.Runtime 'fault-injection.log')), 'pid=(\d+) point=ledger-read action=throw')
            Assert-True ($firings.Count -ge 1) "the resident fired the point: $(Get-ChainDiagnostic -F $f)"
            foreach ($firing in $firings) { Assert-Equal -Expected $runner.Id -Actual ([int]$firing.Groups[1].Value) -Because 'a ledger read outside the resident' }
            Start-Sleep -Seconds 2
            Assert-False $runner.HasExited "the resident keeps running: $(Get-ChainDiagnostic -F $f)"
        } finally {
            if ($runner -and -not $runner.HasExited) { $runner.Kill($true) }
            Remove-YurunaTestTempDir $f.Base
        }
    }
}
