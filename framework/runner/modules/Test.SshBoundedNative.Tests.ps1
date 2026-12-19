<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42f71118-c871-4ce5-99f5-744301324e82
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test ssh timeout diagnostics pester
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
#>

#requires -version 7

<#
.SYNOPSIS
    Real native subprocess and SSH contract coverage for bounded diagnostics.
#>

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot 'Test.Ssh.psm1') -Force -DisableNameChecking
    $script:Pwsh = (Get-Process -ID $PID).Path
    # Compile outside tight timing assertions; compilation is charged to the
    # first caller's budget just like executable discovery and startup.
    $null = Invoke-BoundedNativeCommand -FilePath $script:Pwsh -ArgumentList @('-NoProfile', '-Command', 'exit 0') -TimeoutSeconds 10
}

Describe 'Native SSH subprocess lifecycle' {
    It 'removes selected child variables before explicit overrides without changing the parent' {
        $names = @('YURUNA_NATIVE_REMOVE', 'YURUNA_NATIVE_OVERRIDE', 'YURUNA_NATIVE_KEEP')
        $saved = Save-YurunaTestEnvironment -Name $names
        try {
            foreach ($name in $names) { [Environment]::SetEnvironmentVariable($name, 'parent') }
            $reader = '[ordered]@{ removedExists=[Environment]::GetEnvironmentVariables().Contains("YURUNA_NATIVE_REMOVE"); removed=[Environment]::GetEnvironmentVariable("YURUNA_NATIVE_REMOVE"); overridden=$env:YURUNA_NATIVE_OVERRIDE; retained=$env:YURUNA_NATIVE_KEEP } | ConvertTo-Json -Compress'
            $r = Invoke-BoundedNativeCommand -FilePath $script:Pwsh -ArgumentList @('-NoProfile', '-Command', $reader) -TimeoutSeconds 10 `
                -RemoveEnvironmentVariable @('YURUNA_NATIVE_REMOVE', 'YURUNA_NATIVE_OVERRIDE') -Environment @{ YURUNA_NATIVE_OVERRIDE = 'child' }
            $r.ExitCode | Should -Be 0
            (Test-BoundedNativeResultComplete -Result $r) | Should -BeTrue
            $answer = $r.StdOut | ConvertFrom-Json
            $answer.removedExists | Should -BeFalse
            $answer.removed | Should -BeNullOrEmpty
            $answer.overridden | Should -BeExactly child
            $answer.retained | Should -BeExactly parent
            foreach ($name in $names) { [Environment]::GetEnvironmentVariable($name) | Should -BeExactly parent }
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
    }

    It 'accepts long provisioning budgets without changing successful command completion' {
        $r = Invoke-BoundedNativeCommand -FilePath $script:Pwsh -ArgumentList @('-NoProfile', '-Command', 'exit 0') -TimeoutSeconds 7200
        $r.ExitCode | Should -Be 0
        (Test-BoundedNativeResultComplete -Result $r) | Should -BeTrue
    }

    It 'captures UTF-8 stdout and stderr independently of the host culture' {
        $writer = '[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false); [Console]::Write([string][char]0x00e9 + [char]0x4e2d); [Console]::Error.Write([string][char]0x05e9 + [char]0x03bb); exit 7'
        $before = [Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('tr-TR')
            $r = Invoke-BoundedNativeCommand -FilePath $script:Pwsh -ArgumentList @('-NoProfile', '-Command', $writer) -TimeoutSeconds 10 -StreamEncoding ([Text.Encoding]::UTF8)
            $r.ExitCode | Should -Be 7
            $r.StdOut | Should -Be ([string][char]0x00e9 + [char]0x4e2d)
            $r.StdErr | Should -Be ([string][char]0x05e9 + [char]0x03bb)
            (Test-BoundedNativeResultComplete -Result $r) | Should -BeTrue
        } finally { [Threading.Thread]::CurrentThread.CurrentCulture = $before }
    }

    It 'retains partial output and reaps each of several timed-out clients' {
        foreach ($attempt in 1..3) {
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-BoundedNativeCommand -FilePath $script:Pwsh -TimeoutSeconds 2 -ArgumentList @('-NoProfile', '-Command', '[Console]::Write("partial-out"); [Console]::Error.Write("partial-err"); Start-Sleep 30')
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 3
            $r.TimedOut | Should -BeTrue
            $r.KillFailed | Should -BeFalse
            $r.StdOut | Should -Be 'partial-out'
            $r.StdErr | Should -Be 'partial-err'
            Get-Process -ID $r.ProcessID -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        }
    }

    It 'retains completed reads when supervision resumes after its deadline' -Skip:($IsWindows) {
        # A scheduling pause can consume the remaining budget after one stream
        # was observed while the other stream's read has already completed.
        $handler = { param($Text, $Stream) $null = $Text; $null = $Stream; Start-Sleep -Milliseconds 1100 }
        $r = Invoke-BoundedNativeCommand -FilePath /bin/bash -TimeoutSeconds 1 `
            -ArgumentList @('-c', 'printf partial-out; printf partial-err >&2; sleep 30') -OutputHandler $handler
        $r.TimedOut | Should -BeTrue
        $r.StdOut | Should -Be 'partial-out'
        $r.StdErr | Should -Be 'partial-err'
    }

    It 'enforces the child deadline while the output observer is paused' {
        $pidFile = Join-Path $TestDrive 'paused-observer.pid'
        $fixture = Join-Path $TestDrive 'paused-observer.ps1'
        Set-Content -LiteralPath $fixture -Value 'param($PidFile); [IO.File]::WriteAllText($PidFile, [string]$PID); [Console]::Write("ready"); Start-Sleep 30'
        $observed = [Collections.Generic.List[bool]]::new()
        $handler = {
            param($Text, $Stream)
            $null = $Text
            if ($Stream -ne 'stdout') { return }
            Start-Sleep -Milliseconds 2100
            $nativeID = [int][IO.File]::ReadAllText($pidFile)
            $live = Get-Process -ID $nativeID -ErrorAction SilentlyContinue
            $observed.Add($null -ne $live)
            if ($live) { $live.Dispose() }
        }.GetNewClosure()
        $r = Invoke-BoundedNativeCommand -FilePath $script:Pwsh -TimeoutSeconds 2 `
            -ArgumentList @('-NoProfile', '-File', $fixture, $pidFile) -OutputHandler $handler
        $observed.Count | Should -Be 1
        $observed[0] | Should -BeFalse -Because ($r | ConvertTo-Json -Compress)
        $r.TimedOut | Should -BeTrue
        $r.KillFailed | Should -BeFalse -Because ($r | ConvertTo-Json -Compress)
        Get-Process -ID $r.ProcessID -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }

    It 'calls the idle observer while a running child is silent, and not after it exits' {
        $ticks = [Collections.Generic.List[long]]::new()
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $idle = { $ticks.Add($clock.ElapsedMilliseconds) }.GetNewClosure()
        $r = Invoke-BoundedNativeCommand -FilePath $script:Pwsh -TimeoutSeconds 15 `
            -ArgumentList @('-NoProfile', '-Command', '[Console]::Write("started"); Start-Sleep 2; [Console]::Write("done")') -IdleHandler $idle
        $r.ExitCode | Should -Be 0
        $r.StdOut | Should -Be 'starteddone'
        $ticks.Count | Should -BeGreaterOrEqual 2 -Because 'a two-second silence spans several half-second slices'
        $ticks[-1] | Should -BeLessThan $r.ElapsedMs
        $r.OutputHandlerError | Should -BeNullOrEmpty
    }

    It 'stops a client before the time limit and keeps its output' {
        $state = @{ ready = $false }
        $observe = { param($Text) $state.ready = ($Text -eq 'ready') }.GetNewClosure()
        $stop = { return $state.ready }.GetNewClosure()
        $r = Invoke-BoundedNativeCommand -FilePath $script:Pwsh -TimeoutSeconds 15 `
            -ArgumentList @('-NoProfile', '-Command', '[Console]::Write("ready"); Start-Sleep 30') -OutputHandler $observe -StopWhen $stop
        $r.StoppedEarly | Should -BeTrue
        $r.TimedOut | Should -BeFalse
        $r.KillFailed | Should -BeFalse
        $r.ElapsedMs | Should -BeLessThan 10000
        $r.StdOut | Should -Be 'ready'
        (Test-BoundedNativeResultComplete -Result $r) | Should -BeFalse
        Get-Process -ID $r.ProcessID -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }

    It 'lets the client finish if the stop check gives an error' {
        $r = Invoke-BoundedNativeCommand -FilePath $script:Pwsh -TimeoutSeconds 15 `
            -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep 2; exit 7') -StopWhen { throw 'fixture-error' }
        $r.StoppedEarly | Should -BeFalse
        $r.OutputHandlerError | Should -Be 'fixture-error'
        $r.ExitCode | Should -Be 7
        (Test-BoundedNativeResultComplete -Result $r) | Should -BeTrue
    }

    It 'records a failing idle observer and stops calling it' {
        $seen = @{ Count = 0 }
        $idle = { $seen.Count++; throw 'console unavailable' }.GetNewClosure()
        $r = Invoke-BoundedNativeCommand -FilePath $script:Pwsh -TimeoutSeconds 15 -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep 2') -IdleHandler $idle
        $r.ExitCode | Should -Be 0
        $seen.Count | Should -Be 1
        $r.OutputHandlerError | Should -Be 'console unavailable'
    }

    It 'drains large output on both streams while retaining finite buffers' {
        $writer = '$block = "x" * 8192; for ($i = 0; $i -lt 200; $i++) { [Console]::Write($block); [Console]::Error.Write($block) }; exit 0'
        $r = Invoke-BoundedNativeCommand -FilePath $script:Pwsh -ArgumentList @('-NoProfile', '-Command', $writer) -TimeoutSeconds 15 -MaxCapturedChars 4096
        $r.ExitCode | Should -Be 0
        $r.TimedOut | Should -BeFalse
        $r.DrainTimedOut | Should -BeFalse
        $r.OutputTruncated | Should -BeTrue
        $r.StdOut.Length | Should -Be 4096
        $r.StdErr.Length | Should -Be 4096
    }

    It 'returns partial output when an exited parent leaves inherited pipes open' {
        $launcher = @'
$psi = [Diagnostics.ProcessStartInfo]::new()
$psi.FileName = (Get-Process -ID $PID).Path
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true
foreach ($argument in @('-NoProfile', '-Command', 'Start-Sleep 20')) { [void]$psi.ArgumentList.Add($argument) }
$child = [Diagnostics.Process]::Start($psi)
[Console]::WriteLine($child.Id)
[Console]::Error.Write('partial-inherited')
[Environment]::Exit(0)
'@
        $r = $null
        try {
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-BoundedNativeCommand -FilePath $script:Pwsh -ArgumentList @('-NoProfile', '-Command', $launcher) -TimeoutSeconds 3
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 4
            $r.ExitCode | Should -Be 0
            $r.TimedOut | Should -BeFalse
            $r.DrainTimedOut | Should -BeTrue
            $r.StdErr | Should -Be 'partial-inherited'
        } finally {
            if ($r -and $r.StdOut.Trim() -match '^\d+$') {
                $child = Get-Process -ID ([int]$r.StdOut.Trim()) -ErrorAction SilentlyContinue
                if ($child -and $child.Path -eq $script:Pwsh) { $child.Kill() }
            }
        }
    }

    It 'returns at the deadline when tree cleanup never completes and still stops the direct client' {
        $script:PendingKill = [Threading.Tasks.TaskCompletionSource[bool]]::new()
        Mock Invoke-BoundedNativeTreeKill -ModuleName Yuruna.Common { return ,$script:PendingKill.Task }
        $r = $null
        try {
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-BoundedNativeCommand -FilePath $script:Pwsh -TimeoutSeconds 2 -ArgumentList @('-NoProfile', '-Command', '[Console]::Write("before-kill"); Start-Sleep 30')
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 3
            $r.TimedOut | Should -BeTrue
            $r.KillFailed | Should -BeTrue
            $r.CleanupPending | Should -BeTrue
            $r.StdOut | Should -Be 'before-kill'
            $reap = [Diagnostics.Stopwatch]::StartNew()
            while ((Get-Process -ID $r.ProcessID -ErrorAction SilentlyContinue) -and $reap.Elapsed.TotalSeconds -lt 2) { Start-Sleep -Milliseconds 25 }
            Get-Process -ID $r.ProcessID -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        } finally {
            $script:PendingKill.TrySetResult($true) | Out-Null
            if ($r) {
                $remaining = Get-Process -ID $r.ProcessID -ErrorAction SilentlyContinue
                if ($remaining -and $remaining.Path -eq $script:Pwsh) { $remaining.Kill() }
            }
        }
    }

    It 'kills a native client through <Mode> cleanup when the shared thread pool has no available workers' -TestCases @(
        @{ Mode = 'tree' }, @{ Mode = 'direct' }
    ) {
        param($Mode)
        $probe = @'
param($ModulePath, $Mode)
Import-Module $ModulePath -Force -DisableNameChecking
& (Get-Module Yuruna.Common) { Initialize-BoundedNativeCleanup }
Add-Type -TypeDefinition @"
using System;
using System.Threading;
using System.Threading.Tasks;
public static class OccupiedNativeWorker {
    static readonly ManualResetEventSlim release = new ManualResetEventSlim();
    static readonly ManualResetEventSlim entered = new ManualResetEventSlim();
    static int minWorker, minIo, maxWorker, maxIo;
    public static void Block() {
        ThreadPool.GetMinThreads(out minWorker, out minIo);
        ThreadPool.GetMaxThreads(out maxWorker, out maxIo);
        if (!ThreadPool.SetMinThreads(1, minIo) || !ThreadPool.SetMaxThreads(1, maxIo))
            throw new InvalidOperationException("Cannot constrain the fixture worker pool.");
        Task.Run(() => { entered.Set(); release.Wait(); });
        if (!entered.Wait(5000)) throw new TimeoutException("Fixture worker did not start.");
    }
    public static void Restore() {
        release.Set();
        ThreadPool.SetMaxThreads(maxWorker, maxIo);
        ThreadPool.SetMinThreads(minWorker, minIo);
    }
}
"@
$process = [Diagnostics.Process]::Start((Get-Process -ID $PID).Path, '-NoProfile -Command "Start-Sleep 30"')
$startTicks = $process.StartTime.ToUniversalTime().Ticks
try {
    [OccupiedNativeWorker]::Block()
    $kill = if ($Mode -eq 'tree') { [Yuruna.NativeCleanup]::KillTree($process) }
        else { [Yuruna.NativeCleanup]::KillDirect($process.Id, $startTicks) }
    $completed = $kill.Wait(1000)
    if (-not $completed -or ($Mode -eq 'tree' -and -not $kill.Result) -or -not $process.WaitForExit(500)) { exit 1 }
} finally {
    [OccupiedNativeWorker]::Restore()
    if (-not $process.HasExited) { $process.Kill(); $process.WaitForExit() }
    $process.Dispose()
}
'@
        $path = Join-Path $TestDrive 'occupied-worker.ps1'
        Set-Content -LiteralPath $path -Value $probe
        $r = Invoke-BoundedNativeCommand -FilePath $script:Pwsh -TimeoutSeconds 15 -ArgumentList @(
            '-NoProfile', '-File', $path, (Join-Path $PSScriptRoot '../../automation/Yuruna.Common.psm1'), $Mode)
        $r.ExitCode | Should -Be 0 -Because $r.StdErr
        (Test-BoundedNativeResultComplete -Result $r) | Should -BeTrue
    }

    It 'returns a complete command result even when asynchronous disposal remains pending' {
        $script:PendingDispose = [Threading.Tasks.TaskCompletionSource[bool]]::new()
        Mock Invoke-BoundedNativeCleanup -ModuleName Yuruna.Common {
            param($Process, $Cancellation, $KillTask)
            $null = [Yuruna.NativeCleanup]::DisposeAsync($Process, $Cancellation, $KillTask)
            return ,$script:PendingDispose.Task
        }
        try {
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-BoundedNativeCommand -FilePath $script:Pwsh -TimeoutSeconds 2 -ArgumentList @('-NoProfile', '-Command', '[Console]::Write("finished")')
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 3
            $r.ExitCode | Should -Be 0
            $r.StdOut | Should -Be 'finished'
            $r.CleanupPending | Should -BeTrue
            (Test-BoundedNativeResultComplete -Result $r) | Should -BeTrue
        } finally { $script:PendingDispose.TrySetResult($true) | Out-Null }
    }
}

Describe 'Invoke-GuestSsh bounded result contract' {
    BeforeAll {
        & (Get-Module Test.Ssh) {
            function script:Send-CycleEventSafely { param($EventRecord) $null = $EventRecord }
            function script:Get-GuestLivelockVerdict { param($VMName, $Since) throw "$VMName $Since" }
        }
    }
    BeforeEach {
        $script:SshNativeResult = @{ Started = $true; ExitCode = 0; StdOut = "one`ntwo`n"; StdErr = ''; TimedOut = $false; DrainTimedOut = $false; OutputTruncated = $false; KillFailed = $false }
        Mock Invoke-BoundedNativeCommand -ModuleName Test.Ssh { return $script:SshNativeResult }
        $script:SshArguments = @{ VMName = 'fixture-vm'; GuestKey = 'guest.ubuntu.server.26'; User = 'fixture-user'; ResolvedAddress = '127.0.0.1'; PrivateKeyPath = 'fixture-key'; Command = 'true'; TimeoutSeconds = 5; AddressWaitSeconds = 0 }
    }

    It 'retains ordinary output and exit status, passing UTF-8 and an output cap' {
        $r = Invoke-GuestSsh @script:SshArguments
        $r.success | Should -BeTrue
        $r.output | Should -Be "one`ntwo"
        Should -Invoke Invoke-BoundedNativeCommand -ModuleName Test.Ssh -Times 1 -Exactly -ParameterFilter { $FilePath -eq 'ssh' -and $StreamEncoding.WebName -eq 'utf-8' -and $MaxCapturedChars -eq 67108864 }
    }

    It 'does not claim the command started when the TCP connection timed out' {
        $script:SshNativeResult.ExitCode = 255
        $script:SshNativeResult.StdOut = ''
        $script:SshNativeResult.StdErr = 'ssh: connect to host 127.0.0.1 port 22: Connection timed out'
        $result = Invoke-GuestSsh @script:SshArguments
        $result.success | Should -BeFalse
        $result.exitCode | Should -Be 255
        $result.transportLost | Should -BeTrue
        $result.output | Should -Match 'Connection timed out'
        $result.output | Should -Not -Match 'while the command was running|where the connection broke'
        $result.output | Should -Match 'cannot determine whether the command started or completed'
        Should -Invoke Invoke-BoundedNativeCommand -ModuleName Test.Ssh -Times 1 -Exactly
    }

    It 'rejects an oversized detached command before starting ssh on Windows' -Skip:(-not $IsWindows) {
        $script:SshArguments.Command = 'x' * 20000
        $result = Invoke-GuestSsh @script:SshArguments -DetachToken fixture-token -WarningAction SilentlyContinue
        $result.success | Should -BeFalse
        $result.exitCode | Should -Be 125
        $result.output | Should -BeExactly 'YFE_SSH_COMMAND_TOO_LONG'
        $result.transportLost | Should -BeFalse
        Should -Invoke Invoke-BoundedNativeCommand -ModuleName Test.Ssh -Times 0 -Exactly
    }

    It 'keeps a maximum-size fetch context below the detached Windows command bound' {
        $encoded = [Convert]::ToBase64String([byte[]]::new(4096))
        $command = "printf '%s' '$encoded' | yfe --prepare 0123456789a 4096 $('a' * 64); yfe 0123456789a bash -c true"
        $wrapped = Get-GuestRunWrapperCommand -Token fixture-token -FromLine 0 -BudgetSeconds 3600 -Command $command
        $wrapped.Length | Should -BeLessThan 30000
    }

    It 'retains partial timeout evidence when requested and exposes invariant timeout flags' {
        $script:SshNativeResult.TimedOut = $true
        $script:SshNativeResult.StdErr = 'partial-error'
        $r = Invoke-GuestSsh @script:SshArguments -PreservePartialOutputOnTimeout -WarningAction SilentlyContinue
        $r.success | Should -BeFalse
        $r.timedOut | Should -BeTrue
        $r.exitCode | Should -Be -1
        $r.output | Should -Match 'one\s+two'
        $r.output | Should -Match 'partial-error'
        Should -Invoke Invoke-BoundedNativeCommand -ModuleName Test.Ssh -Times 1 -Exactly -ParameterFilter { $MaxCapturedChars -eq 524288 }
    }

    It 'applies an explicit capture limit over the partial-output default and keeps output longer than that default' {
        $script:SshNativeResult.StdOut = [string]::new([char]120, 600000)
        $r = Invoke-GuestSsh @script:SshArguments -PreservePartialOutputOnTimeout -MaxCapturedChars 16777216
        $r.success | Should -BeTrue
        $r.output.Length | Should -Be 600000
        Should -Invoke Invoke-BoundedNativeCommand -ModuleName Test.Ssh -Times 1 -Exactly -ParameterFilter { $MaxCapturedChars -eq 16777216 }
    }

    It 'rejects a capture limit the bounded runner would refuse before starting ssh' {
        { Invoke-GuestSsh @script:SshArguments -MaxCapturedChars 100 } | Should -Throw
        Should -Invoke Invoke-BoundedNativeCommand -ModuleName Test.Ssh -Times 0 -Exactly
    }

    It 'does not publish partial timeout output unless requested' {
        $script:SshNativeResult.TimedOut = $true
        $r = Invoke-GuestSsh @script:SshArguments -WarningAction SilentlyContinue
        $r.timedOut | Should -BeTrue
        $r.output | Should -Not -Match 'one|two'
    }

    It 'treats an inherited-pipe timeout as incomplete even if the direct client exited successfully' {
        $script:SshNativeResult.DrainTimedOut = $true
        $r = Invoke-GuestSsh @script:SshArguments -PreservePartialOutputOnTimeout -WarningAction SilentlyContinue
        $r.success | Should -BeFalse
        $r.timedOut | Should -BeTrue
        $r.drainTimedOut | Should -BeTrue
        $r.output | Should -Match 'one\s+two'
    }

    It 'does not classify truncated output as complete or replay a detached command' {
        $script:SshNativeResult.OutputTruncated = $true
        $r = Invoke-GuestSsh @script:SshArguments -DetachToken fixture-token -WarningAction SilentlyContinue
        $r.success | Should -BeFalse
        $r.outputTruncated | Should -BeTrue
        Should -Invoke Invoke-BoundedNativeCommand -ModuleName Test.Ssh -Times 1 -Exactly
    }

    It 'preserves a detached payload exit status distinct from the client transport status' {
        $script:SshNativeResult.ExitCode = 255
        $script:SshNativeResult.StdErr = 'YURUNA_RUN_START token=fixture-token; YURUNA_RUN_EXIT rc=7 lines=2'
        $r = Invoke-GuestSsh @script:SshArguments -DetachToken fixture-token
        $r.success | Should -BeFalse
        $r.exitCode | Should -Be 7
        $r.linesConsumed | Should -Be 2
        $r.output | Should -Be "one`ntwo"
        Should -Invoke Invoke-BoundedNativeCommand -ModuleName Test.Ssh -Times 1 -Exactly
    }

    It 'reattaches a detached payload from complete lines without replaying partial output' {
        $script:AttachCalls = 0
        Mock Get-GuestAddress -ModuleName Test.Ssh { return '127.0.0.1' }
        Mock Invoke-BoundedNativeCommand -ModuleName Test.Ssh {
            $script:AttachCalls++
            if ($script:AttachCalls -eq 1) {
                return @{ Started = $true; ExitCode = 255; StdOut = "one`npartial"; StdErr = 'YURUNA_RUN_START token=fixture-token' }
            }
            return @{ Started = $true; ExitCode = 0; StdOut = "two`n"; StdErr = 'YURUNA_RUN_EXIT rc=0 lines=2' }
        }
        $r = Invoke-GuestSsh @script:SshArguments -DetachToken fixture-token -WarningAction SilentlyContinue
        $r.success | Should -BeTrue
        $r.output | Should -Be "one`ntwo"
        $r.linesConsumed | Should -Be 2
        Should -Invoke Invoke-BoundedNativeCommand -ModuleName Test.Ssh -Times 1 -Exactly -ParameterFilter { $ArgumentList[-1] -match '--from-line 1 ' }
    }

    It 'shows the correct number of SSH calls if the session ends after the time limit' {
        $script:SshArguments.TimeoutSeconds = 0
        $script:SshNativeResult.ExitCode = 255
        $script:SshNativeResult.StdErr = 'YURUNA_RUN_START token=fixture-token'
        $r = Invoke-GuestSsh @script:SshArguments -DetachToken fixture-token -WarningAction SilentlyContinue
        $r.output | Should -Not -Match '2147483647'
        $r.output | Should -Match 'SSH attempts = 1\. Reattachments = 0\.'
        $r.attempts | Should -Be 1
        $r.reattachCount | Should -Be 0
        $r.transportLost | Should -BeTrue
        $r.linesConsumed | Should -Be 2
        $r.detachToken | Should -Be 'fixture-token'
        $r.output | Should -Match "one`ntwo"
        Should -Invoke Invoke-BoundedNativeCommand -ModuleName Test.Ssh -Times 1 -Exactly
    }

    It 'counts only SSH calls that start before the time limit' {
        $script:Clock = [datetime]::UtcNow
        $script:Events = [System.Collections.Generic.List[hashtable]]::new()
        Mock Get-Date -ModuleName Test.Ssh { $script:Clock }
        Mock Start-Sleep -ModuleName Test.Ssh { $script:Clock = $script:Clock.AddSeconds(3) }
        Mock Send-CycleEventSafely -ModuleName Test.Ssh { $script:Events.Add($EventRecord) }
        Mock Get-GuestAddress -ModuleName Test.Ssh { '127.0.0.2' }
        $script:SshNativeResult.ExitCode = 255
        $script:SshNativeResult.StdErr = 'ssh: connect to host 127.0.0.2 port 22: Connection timed out'
        $r = Invoke-GuestSsh @script:SshArguments -DetachToken fixture-token -WarningAction SilentlyContinue
        $script:Events.Count | Should -Be 1
        $script:Events[0].event | Should -Be 'guest_run_reattach'
        $script:Events[0].address | Should -Be '127.0.0.2'
        $script:Events[0].attempt | Should -Be 2
        $r.attempts | Should -Be 2
        $r.reattachCount | Should -Be 1
        $r.output | Should -Match 'Connection timed out'
        $r.output | Should -Match 'SSH attempts = 2\. Reattachments = 1\.'
        Should -Invoke Invoke-BoundedNativeCommand -ModuleName Test.Ssh -Times 2 -Exactly
    }

    Context 'Livelock during a detached command' {
        BeforeEach {
            $script:SinceUtc = [datetime]::UtcNow.AddMinutes(-6)
            $script:SshArguments.TimeoutSeconds = 3600
            Mock Get-Date -ModuleName Test.Ssh { $script:SinceUtc }
            Mock Get-GuestLivelockVerdict -ModuleName Test.Ssh {
                [pscustomobject]@{ Verdict = 'livelocked'; VirtualProcessors = 4; Detail = 'fixture-vcpu-300s' }
            }
        }

        It 'stops the client if the host finds a livelock during this wait' {
            Mock Invoke-BoundedNativeCommand -ModuleName Test.Ssh {
                return @{ Started = $true; StoppedEarly = (& $StopWhen); ExitCode = -1; StdOut = "ready`npartial"; StdErr = '' }
            }
            $r = Invoke-GuestSsh @script:SshArguments -DetachToken fixture-token -EndOnGuestLivelock
            $r.success | Should -BeFalse
            $r.failureClass | Should -Be 'guest_kernel_stalled'
            $r.guestLivelock.Detail | Should -Be 'fixture-vcpu-300s'
            $r.transportLost | Should -BeFalse
            $r.timedOut | Should -BeFalse
            $r.output | Should -Match 'fixture-vcpu-300s'
            $r.output | Should -Match 'SSH attempts = 1\. Reattachments = 0\.'
            $r.output | Should -Match 'ready'
            $r.linesConsumed | Should -Be 1
            Should -Invoke Get-GuestLivelockVerdict -ModuleName Test.Ssh -Times 1 -Exactly -ParameterFilter { $VMName -eq 'fixture-vm' -and $Since -eq $script:SinceUtc }
            Should -Invoke Invoke-BoundedNativeCommand -ModuleName Test.Ssh -Times 1 -Exactly
        }

        It 'finds a livelock between short SSH sessions' {
            $script:SshNativeResult.ExitCode = 255
            $script:SshNativeResult.StdErr = 'YURUNA_RUN_START token=fixture-token'
            Mock Start-Sleep -ModuleName Test.Ssh { throw 'fixture-error' }
            $r = Invoke-GuestSsh @script:SshArguments -DetachToken fixture-token -EndOnGuestLivelock
            $r.guestLivelock.Verdict | Should -Be 'livelocked'
            $r.attempts | Should -Be 1
            $r.reattachCount | Should -Be 0
            $r.linesConsumed | Should -Be 2
            Should -Invoke Invoke-BoundedNativeCommand -ModuleName Test.Ssh -Times 1 -Exactly
        }

        It 'keeps the command result if the host does not find a livelock' -TestCases @(
            @{ Verdict = $null }, @{ Verdict = 'not-livelocked' }
        ) {
            param($Verdict)
            $script:Answer = if ($Verdict) { [pscustomobject]@{ Verdict = $Verdict; VirtualProcessors = 4 } }
            Mock Get-GuestLivelockVerdict -ModuleName Test.Ssh { $script:Answer }
            Mock Invoke-BoundedNativeCommand -ModuleName Test.Ssh {
                return @{ Started = $true; StoppedEarly = (& $StopWhen); ExitCode = 0; StdOut = "ok`n"; StdErr = 'YURUNA_RUN_EXIT rc=0 lines=1' }
            }
            $r = Invoke-GuestSsh @script:SshArguments -DetachToken fixture-token -EndOnGuestLivelock
            $r.success | Should -BeTrue
            $r.output | Should -Be 'ok'
            $r.guestLivelock | Should -BeNullOrEmpty
            Should -Invoke Get-GuestLivelockVerdict -ModuleName Test.Ssh -Times 1 -Exactly
        }

        It 'starts a new SSH session if the processor data is not available' -TestCases @(
            @{ ProbeError = $true }, @{ ProbeError = $false }
        ) {
            param($ProbeError)
            $script:ProbeError = $ProbeError
            Mock Get-GuestLivelockVerdict -ModuleName Test.Ssh {
                if ($script:ProbeError) { throw 'fixture-error' }
                [pscustomobject]@{ Verdict = 'livelocked'; VirtualProcessors = 0 }
            }
            Mock Start-Sleep -ModuleName Test.Ssh { }
            Mock Get-GuestAddress -ModuleName Test.Ssh { '127.0.0.1' }
            Mock Invoke-BoundedNativeCommand -ModuleName Test.Ssh {
                if ($ArgumentList[-1] -match '--from-line 0 ') {
                    return @{ Started = $true; ExitCode = 255; StdOut = "one`n"; StdErr = 'YURUNA_RUN_START token=fixture-token' }
                }
                return @{ Started = $true; ExitCode = 0; StdOut = "two`n"; StdErr = 'YURUNA_RUN_EXIT rc=0 lines=2' }
            }
            $r = Invoke-GuestSsh @script:SshArguments -DetachToken fixture-token -EndOnGuestLivelock -WarningAction SilentlyContinue
            $r.success | Should -BeTrue
            $r.output | Should -Be "one`ntwo"
            $r.guestLivelock | Should -BeNullOrEmpty
            Should -Invoke Invoke-BoundedNativeCommand -ModuleName Test.Ssh -Times 2 -Exactly
        }

        It 'does not do a livelock check for other commands' {
            $null = Invoke-GuestSsh @script:SshArguments -EndOnGuestLivelock
            $script:SshNativeResult.StdErr = 'YURUNA_RUN_EXIT rc=0 lines=2'
            $null = Invoke-GuestSsh @script:SshArguments -DetachToken fixture-token
            Should -Invoke Invoke-BoundedNativeCommand -ModuleName Test.Ssh -Times 2 -Exactly -ParameterFilter { -not $StopWhen }
            Should -Invoke Get-GuestLivelockVerdict -ModuleName Test.Ssh -Times 0 -Exactly
        }
    }

    It 'retains banked lines when a later detached attachment times out' -TestCases @(
        @{ Preserve = $false }, @{ Preserve = $true }
    ) {
        param($Preserve)
        $script:AttachCalls = 0
        Mock Get-GuestAddress -ModuleName Test.Ssh { '127.0.0.1' }
        Mock Invoke-BoundedNativeCommand -ModuleName Test.Ssh {
            $script:AttachCalls++
            if ($script:AttachCalls -eq 1) {
                return @{ Started=$true; ExitCode=255; StdOut="banked-one`nbanked-two`nunfinished"; StdErr='YURUNA_RUN_START token=fixture-token' }
            }
            return @{ Started=$true; ExitCode=-1; StdOut='later-partial'; StdErr=''; TimedOut=$true }
        }
        $r = Invoke-GuestSsh @script:SshArguments -DetachToken fixture-token -PreservePartialOutputOnTimeout:$Preserve -WarningAction SilentlyContinue
        $r.success | Should -BeFalse
        $r.timedOut | Should -BeTrue
        $r.detachToken | Should -Be 'fixture-token'
        $r.linesConsumed | Should -Be 2
        $r.output | Should -Match "^banked-one`nbanked-two`n"
        $r.output | Should -Not -Match 'unfinished'
        ($r.output -match 'later-partial') | Should -Be $Preserve
        Should -Invoke Invoke-BoundedNativeCommand -ModuleName Test.Ssh -Times 2 -Exactly
    }

    It 'reports a re-attach its own cap ended before the supervisor answered as a lost transport' {
        $script:AttachCalls = 0
        Mock Get-GuestAddress -ModuleName Test.Ssh { '127.0.0.1' }
        Mock Invoke-BoundedNativeCommand -ModuleName Test.Ssh {
            $script:AttachCalls++
            if ($script:AttachCalls -eq 1) {
                return @{ Started=$true; ExitCode=255; StdOut=''; StdErr='Timeout, server 127.0.0.1 not responding.' }
            }
            return @{ Started=$true; ExitCode=-1; StdOut=''; StdErr=''; TimedOut=$true }
        }
        $r = Invoke-GuestSsh @script:SshArguments -DetachToken fixture-token -WarningAction SilentlyContinue
        $r.success | Should -BeFalse
        $r.timedOut | Should -BeTrue
        $r.transportLost | Should -BeTrue
        $r.attempts | Should -Be 2
        $r.reattachCount | Should -Be 1
        $r.output | Should -Match 'SSH attempts = 2\. Reattachments = 1\.'
        Should -Invoke Invoke-BoundedNativeCommand -ModuleName Test.Ssh -Times 2 -Exactly
    }

    It 'keeps a re-attached run still streaming at its cap as a timeout, not a lost transport' {
        $script:AttachCalls = 0
        Mock Get-GuestAddress -ModuleName Test.Ssh { '127.0.0.1' }
        Mock Invoke-BoundedNativeCommand -ModuleName Test.Ssh {
            $script:AttachCalls++
            if ($script:AttachCalls -eq 1) {
                return @{ Started=$true; ExitCode=255; StdOut=''; StdErr='Timeout, server 127.0.0.1 not responding.' }
            }
            return @{ Started=$true; ExitCode=-1; StdOut=''; StdErr='YURUNA_RUN_ATTACH token=fixture-token boot=fixture-boot from=0'; TimedOut=$true }
        }
        $r = Invoke-GuestSsh @script:SshArguments -DetachToken fixture-token -WarningAction SilentlyContinue
        $r.timedOut | Should -BeTrue
        $r.transportLost | Should -BeFalse
    }

    It 'reports launch failure independently from a timeout and retains the external detail' {
        $script:SshNativeResult.Started = $false
        $script:SshNativeResult.StartError = 'fixture-start-error'
        $r = Invoke-GuestSsh @script:SshArguments -WarningAction SilentlyContinue
        $r.success | Should -BeFalse
        $r.timedOut | Should -BeFalse
        $r.output | Should -Match 'fixture-start-error'
    }
}
