<#PSScriptInfo
.VERSION 2026.12.18
.GUID 425d1ef1-c9ad-47cc-8b78-45a0c1156135
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test runner preamble watchdog bounded pester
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
    Guards the recovery path for a cycle that is killed before it runs: bounded
    native calls, and the accounting the outer runner does on behalf of an inner
    that never got to close its own books.
.DESCRIPTION
    A host whose system services stop answering wedges the cycle preamble, and
    the step watchdog ends it with a kill rather than an exit. Three
    behaviors have to hold for that to be survivable and visible:

    Bounded calls. Invoke-BoundedNativeCommand returns instead of waiting, kills
    the tree it started, reports a timeout as exit 124 with TimedOut set, and
    separates "could not be launched" from "ran and said nothing" -- the
    distinction every grant probe maps onto 'unknown' rather than 'denied'.

    Accounting. A killed inner leaves runner.gating.json frozen, so the outer
    advances the crash and failure counters itself -- and must NOT when the
    inner did save, or one failed cycle counts twice and the alert fires at half
    the configured threshold.

    Visibility. status.json keeps describing the last cycle that finished, so a
    faulted runner leaves a green host on the fleet view until the runner state
    is stamped into it; and a stall that repeats in the same phase widens the
    failure pause, because nothing the runner can do from inside its own process
    tree will clear a service wedged outside it.
#>

BeforeAll {
    $here     = Split-Path -Parent $PSCommandPath
    $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $here))
    Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.Common.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $here 'Test.StateFile.psm1')               -Force -DisableNameChecking
    Import-Module (Join-Path $here 'Test.OuterRunner.psm1')         -Force -DisableNameChecking

    $script:Pwsh = (Get-Process -ID $PID).Path
    if (-not $script:Pwsh) { $script:Pwsh = 'pwsh' }
}

Describe 'Invoke-BoundedNativeCommand' {
    It 'captures output and the exit code of a command that completes' {
        $r = Invoke-BoundedNativeCommand -FilePath $script:Pwsh `
            -ArgumentList @('-NoProfile', '-Command', 'Write-Output one; Write-Output two; exit 3') -TimeoutSeconds 60
        $r.Started  | Should -Be $true
        $r.TimedOut | Should -Be $false
        $r.ExitCode | Should -Be 3
        @(Get-BoundedNativeOutputLine -Result $r) | Should -Be @('one', 'two')
    }

    It 'stops a command that outlives its cap and reports 124' {
        $r = Invoke-BoundedNativeCommand -FilePath $script:Pwsh `
            -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Seconds 120') -TimeoutSeconds 2
        $r.TimedOut | Should -Be $true
        $r.ExitCode | Should -Be 124
    }

    It 'reports a command it could not launch as not started, never as a timeout' {
        $r = Invoke-BoundedNativeCommand -FilePath 'yuruna-no-such-tool-xyz' -TimeoutSeconds 5
        $r.Started  | Should -Be $false
        $r.TimedOut | Should -Be $false
        $r.ExitCode | Should -Be -1
    }

    It 'keeps the code of a launch the system refused' {
        # A file that is there but cannot be run: the launch itself throws.
        $notRunnable = Join-Path $TestDrive 'not-a-program.txt'
        [IO.File]::WriteAllText($notRunnable, 'plain text')
        $r = Invoke-BoundedNativeCommand -FilePath $notRunnable -TimeoutSeconds 5
        $r.Started | Should -Be $false
        $r.StartWin32Error | Should -BeOfType [int]
        $r.StartWin32Error | Should -Not -Be 0 -Because 'a caller classifies a refused launch by its system error code'
        $r.StartError | Should -Not -BeNullOrEmpty
    }

    It 'yields no lines for a timed-out or unlaunched command' {
        # An empty string presented as one line would let a caller's first-element
        # read succeed on a command that answered nothing at all.
        $timedOut = @{ Started = $true; TimedOut = $true; StdOut = 'partial'; StdErr = '' }
        @(Get-BoundedNativeOutputLine -Result $timedOut).Count | Should -Be 0
        $missing  = @{ Started = $false; TimedOut = $false; StdOut = ''; StdErr = '' }
        @(Get-BoundedNativeOutputLine -Result $missing).Count  | Should -Be 0
    }

    It 'keeps interior blank lines and drops only the trailing one' {
        $r = @{ Started = $true; TimedOut = $false; StdOut = "a`n`nb`n"; StdErr = '' }
        @(Get-BoundedNativeOutputLine -Result $r) | Should -Be @('a', '', 'b')
    }

    It 'does not block past its own cap when the immediate child exits but a descendant keeps both pipes open' {
        # A descendant that inherits the pipes outlives its parent: the child
        # exits at once, but stdout/stderr stay open for the descendant's whole
        # lifetime. Reading an unfinished read task's result would block for
        # that lifetime; the call must instead end at its cap and say the
        # drain was cut short.
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $r  = Invoke-BoundedNativeCommand -FilePath 'bash' -ArgumentList @('-c', 'sleep 6 & exit 0') -TimeoutSeconds 1
        $sw.Stop()
        $sw.ElapsedMilliseconds | Should -BeLessThan 1750 -Because 'the call must return close to its own cap, never anywhere near the descendant''s 6-second lifetime'
        $r.TimedOut       | Should -Be $false -Because 'the process this call launched (bash) really did exit inside the cap'
        $r.ExitCode       | Should -Be 0
        $r.DrainTimedOut  | Should -Be $true -Because 'stdout/stderr had not reached EOF when the call returned -- the descendant is still holding them'
        (Test-BoundedNativeResultComplete -Result $r) | Should -Be $false
    }

    It 'reports a capture whose stream read faulted as incomplete, never as end of file' {
        # A decoder that refuses the child's bytes faults the read task. That
        # stream is not polled again, so whatever the child wrote past the
        # fault is unknown, and the result must say so rather than present
        # the bytes it did keep as a complete answer.
        $writer = '$o = [Console]::OpenStandardOutput(); $o.Write([byte[]](0x61, 0xff, 0xfe, 0x62), 0, 4); $o.Flush()'
        $r = Invoke-BoundedNativeCommand -FilePath $script:Pwsh -ArgumentList @('-NoProfile', '-Command', $writer) `
            -TimeoutSeconds 60 -StreamEncoding ([Text.UTF8Encoding]::new($false, $true))
        $r.Started       | Should -Be $true
        $r.TimedOut      | Should -Be $false
        $r.ExitCode      | Should -Be 0
        $r.DrainTimedOut | Should -Be $true -Because 'the stdout read faulted before end of file, so the capture is not a complete answer'
        (Test-BoundedNativeResultComplete -Result $r) | Should -Be $false
    }

    It 'kills the tree and reports 124 for a child that fills both pipes and never exits' {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $r  = Invoke-BoundedNativeCommand -FilePath 'bash' `
            -ArgumentList @('-c', 'while true; do echo -n "out"; echo -n "err" 1>&2; done') -TimeoutSeconds 2
        $sw.Stop()
        $r.TimedOut | Should -Be $true
        $r.ExitCode | Should -Be 124
        $r.KillFailed | Should -Be $false
        $sw.ElapsedMilliseconds | Should -BeLessThan 2750 -Because 'the kill and the last drain happen inside the cap, not after it'
    }

    It 'confirms the kill of a child that outlived even a one-second cap' {
        # Kill($true) walks the whole process table to find descendants. A
        # cleanup reserve shorter than that walk reports a child it did kill
        # as a failed kill and returns after the cap.
        $r = Invoke-BoundedNativeCommand -FilePath 'sleep' -ArgumentList @('60') -TimeoutSeconds 1
        $r.TimedOut   | Should -Be $true
        $r.ExitCode   | Should -Be 124
        $r.KillFailed | Should -Be $false -Because 'the child was killed and seen to exit inside the cleanup reserve'
        $r.ElapsedMs  | Should -BeLessThan 1500
    }

    It 'ends by its cap when a descendant escaped the tree kill and still holds both pipes' {
        $dir = New-YurunaTestTempDir -Prefix 'yuruna-bounded'
        $pidFile = Join-Path $dir 'escaped.pid'
        try {
            # The subshell backgrounds sleep and exits, so sleep is re-parented
            # and no longer a descendant the kill can enumerate.
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $r  = Invoke-BoundedNativeCommand -FilePath 'bash' `
                -ArgumentList @('-c', "( sleep 30 & echo `$! > '$pidFile' ); sleep 60") -TimeoutSeconds 2
            $sw.Stop()
            $r.TimedOut      | Should -Be $true
            $r.ExitCode      | Should -Be 124
            $r.DrainTimedOut | Should -Be $true
            $r.KillFailed    | Should -Be $false -Because 'the direct child was killed and seen to exit; only the escaped descendant survives'
            $sw.ElapsedMilliseconds | Should -BeLessThan 2750
        } finally {
            if (Test-Path -LiteralPath $pidFile) {
                $escapedPid = [int]((Get-Content -LiteralPath $pidFile -Raw).Trim())
                $escaped = Get-Process -ID $escapedPid -ErrorAction SilentlyContinue
                if ($escaped -and $escaped.ProcessName -eq 'sleep') { $escaped.Kill() }
            }
            Remove-YurunaTestTempDir $dir
        }
    }

    It 'reports KillFailed and still returns by the cap when the kill itself fails' {
        Mock -ModuleName Yuruna.Common Invoke-BoundedNativeTreeKill { throw 'simulated kill failure' }
        $r = $null
        try {
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $r  = Invoke-BoundedNativeCommand -FilePath 'sleep' -ArgumentList @('60') -TimeoutSeconds 2
            $sw.Stop()
            $r.KillFailed | Should -Be $true
            $r.TimedOut   | Should -Be $true
            $r.ExitCode   | Should -Be 124
            $sw.ElapsedMilliseconds | Should -BeLessThan 2750
            Should -Invoke -ModuleName Yuruna.Common Invoke-BoundedNativeTreeKill -Times 1 -Exactly
        } finally {
            if ($r -and $r.ProcessID -gt 0) {
                $survivor = Get-Process -ID $r.ProcessID -ErrorAction SilentlyContinue
                if ($survivor -and $survivor.ProcessName -eq 'sleep') { $survivor.Kill() }
            }
        }
    }

    It 'kills every generation of a tree and leaves a process outside it running' {
        $dir = New-YurunaTestTempDir -Prefix 'yuruna-bounded'
        $root = $null
        $bystander = $null
        $ids = @()
        try {
            # Each generation records its own process id and starts the next
            # as its child; the last one only waits.
            $script = Join-Path $dir 'generation.ps1'
            Set-Content -LiteralPath $script -Encoding ascii -Value @'
param([int]$Generation, [string]$Directory)
Set-Content -LiteralPath (Join-Path $Directory "generation$Generation.pid") -Value $PID
if ($Generation -gt 1) { & (Get-Process -ID $PID).Path -NoProfile -File $PSCommandPath -Generation ($Generation - 1) -Directory $Directory }
else { Start-Sleep -Seconds 600 }
'@
            $bystander = [Diagnostics.Process]::Start('sleep', '600')
            $start = [Diagnostics.ProcessStartInfo]::new($script:Pwsh)
            foreach ($argument in @('-NoProfile', '-File', $script, '-Generation', '3', '-Directory', $dir)) { $start.ArgumentList.Add($argument) }
            $start.UseShellExecute = $false
            $root = [Diagnostics.Process]::Start($start)
            $files = @(1..3 | ForEach-Object { Join-Path $dir "generation$_.pid" })
            $deadline = [DateTime]::UtcNow.AddSeconds(180)
            while ([DateTime]::UtcNow -lt $deadline -and @($files | Where-Object { (Test-Path -LiteralPath $_) -and (Get-Item -LiteralPath $_).Length -gt 0 }).Count -lt 3) {
                Start-Sleep -Milliseconds 100
            }
            $ids = @($files | ForEach-Object { [int]((Get-Content -LiteralPath $_ -Raw).Trim()) })
            $ids[2] | Should -Be $root.Id -Because 'the third generation is the process this case started'

            $kill = & (Get-Module Yuruna.Common) { param($Process) Initialize-BoundedNativeCleanup; Invoke-BoundedNativeTreeKill -Process $Process } $root
            $kill.Wait(120000) | Should -Be $true
            $kill.Result       | Should -Be $true
            $root.WaitForExit(120000) | Should -Be $true
            $deadline = [DateTime]::UtcNow.AddSeconds(120)
            $alive = $ids
            while ($alive.Count -gt 0 -and [DateTime]::UtcNow -lt $deadline) {
                Start-Sleep -Milliseconds 100
                $alive = @($ids | Where-Object { $_ -ne $root.Id -and (Get-Process -ID $_ -ErrorAction SilentlyContinue) })
            }
            $alive.Count | Should -Be 0 -Because 'the kill reaches the children of the child, not only the process it was handed'
            $bystander.HasExited | Should -Be $false -Because 'a process outside the tree is never signaled'
        } finally {
            foreach ($id in $ids) {
                $left = Get-Process -ID $id -ErrorAction SilentlyContinue
                if ($left -and $left.ProcessName -match '^pwsh') { try { $left.Kill() } catch { $null = $_ } }
            }
            foreach ($process in @($root, $bystander)) {
                if ($process) {
                    try { if (-not $process.HasExited) { $process.Kill() } } catch { $null = $_ }
                    $process.Dispose()
                }
            }
            Remove-YurunaTestTempDir $dir
        }
    }

    It 'refuses a tree that holds the process asking for the kill' {
        $dir = New-YurunaTestTempDir -Prefix 'yuruna-bounded'
        try {
            # The outer shell starts an inner one, and the inner one asks for
            # the tree of its own parent. A kill that went ahead would stop
            # both, so neither could report anything.
            $script = Join-Path $dir 'ancestor.ps1'
            Set-Content -LiteralPath $script -Encoding ascii -Value @'
param([string]$Module, [int]$Generation)
if ($Generation -gt 0) {
    & (Get-Process -ID $PID).Path -NoProfile -File $PSCommandPath -Module $Module -Generation 0
    exit $LASTEXITCODE
}
Import-Module $Module -DisableNameChecking
$parent = (Get-Process -ID $PID).Parent
$kill = & (Get-Module Yuruna.Common) { param($Process) Initialize-BoundedNativeCleanup; Invoke-BoundedNativeTreeKill -Process $Process } $parent
if (-not $kill.Wait(60000)) { exit 3 }
[Console]::Out.WriteLine("killed=$($kill.Result) parentExited=$($parent.HasExited)")
exit 0
'@
            $module = Join-Path $repoRoot 'framework/automation/Yuruna.Common.psm1'
            $r = Invoke-BoundedNativeCommand -FilePath $script:Pwsh `
                -ArgumentList @('-NoProfile', '-File', $script, '-Module', $module, '-Generation', '1') -TimeoutSeconds 180
            $r.TimedOut | Should -Be $false -Because 'both shells must still be running to print the answer and exit'
            $r.ExitCode | Should -Be 0
            $r.StdOut   | Should -Match 'killed=False parentExited=False'
        } finally { Remove-YurunaTestTempDir $dir }
    }

    It 'finds a tree on Linux without reading the threads of every process' -Tag 'Host:linux' {
        if (-not $IsLinux) {
            Set-ItResult -Skipped -Because 'only the Linux kill finds the tree from one stat file per process'
            return
        }
        # /proc/self/io counts the read calls this process has issued. A walk
        # that reads one stat file per process stays near one call per
        # process for a childless tree. Process.Kill($true) reads the stat
        # and status file of every process and the stat file of each of its
        # threads, twice, which is more than ten calls per process and grows
        # with the host's thread count.
        $readCall = {
            $line = [IO.File]::ReadAllLines('/proc/self/io') | Where-Object { $_.StartsWith('syscr:') }
            [long]($line -replace '^syscr:\s*', '')
        }
        & (Get-Module Yuruna.Common) { Initialize-BoundedNativeCleanup }
        $child = [Diagnostics.Process]::Start('sleep', '600')
        try {
            $processes = @([IO.Directory]::GetDirectories('/proc') | Where-Object { [IO.Path]::GetFileName($_) -match '^[0-9]+$' }).Count
            $before = & $readCall
            $kill = & (Get-Module Yuruna.Common) { param($Process) Invoke-BoundedNativeTreeKill -Process $Process } $child
            $kill.Wait(120000) | Should -Be $true
            $spent = (& $readCall) - $before
            $kill.Result | Should -Be $true
            $child.WaitForExit(120000) | Should -Be $true
            $spent | Should -BeLessThan (3 * $processes) -Because "the walk reads one file for each of the $processes processes, not one for each thread"
        } finally {
            try { if (-not $child.HasExited) { $child.Kill() } } catch { $null = $_ }
            $child.Dispose()
        }
    }

    It 'launches nothing and reports DeadlineExhausted, not a timeout, when the deadline has under a second left' {
        $dir = New-YurunaTestTempDir -Prefix 'yuruna-bounded'
        try {
            $marker = Join-Path $dir 'ran.marker'
            $tick  = [ref]1000L
            $clock = { $tick.Value }.GetNewClosure()
            $deadline = New-YurunaDeadline -TotalMs 500 -ClockTicks $clock
            $r = Invoke-BoundedNativeCommand -FilePath 'bash' -ArgumentList @('-c', "touch '$marker'") -TimeoutSeconds 30 -Deadline $deadline
            $r.DeadlineExhausted | Should -Be $true
            $r.Started           | Should -Be $false
            $r.TimedOut          | Should -Be $false -Because 'a call that was never issued must not read as a tool that failed to answer'
            $r.ExitCode          | Should -Be -1
            $r.ProcessID         | Should -Be 0
            [IO.File]::Exists($marker) | Should -Be $false
        } finally { Remove-YurunaTestTempDir $dir }
    }

    It 'caps the call at the deadline''s remaining time when that is shorter than TimeoutSeconds' {
        $deadline = New-YurunaDeadline -TotalMs 2000
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $r  = Invoke-BoundedNativeCommand -FilePath 'sleep' -ArgumentList @('30') -TimeoutSeconds 60 -Deadline $deadline
        $sw.Stop()
        $r.TimedOut          | Should -Be $true
        $r.DeadlineExhausted | Should -Be $false
        $sw.ElapsedMilliseconds | Should -BeLessThan 2750
    }

    It 'drains both pipes past the capture cap concurrently without blocking the writer' {
        $writer = '(head -c 200000 /dev/zero | tr "\0" x) & (head -c 200000 /dev/zero | tr "\0" y 1>&2) & wait'
        $r = Invoke-BoundedNativeCommand -FilePath 'bash' -ArgumentList @('-c', $writer) -TimeoutSeconds 20 -MaxCapturedChars 4096
        $r.TimedOut        | Should -Be $false
        $r.ExitCode        | Should -Be 0
        $r.OutputTruncated | Should -Be $true
        $r.StdOut.Length   | Should -Be 4096
        $r.StdErr.Length   | Should -Be 4096
        (Test-BoundedNativeResultComplete -Result $r) | Should -Be $false -Because 'truncated output is not a complete answer'
    }

    It 'reports the direct child''s process id' {
        # The shell's own pid on Windows would be an MSYS pid, not the Windows pid the runner reports.
        $r = if ($IsWindows) {
            Invoke-BoundedNativeCommand -FilePath (Get-Process -ID $PID).Path -ArgumentList @('-NoProfile', '-Command', '$PID') -TimeoutSeconds 30
        } else {
            Invoke-BoundedNativeCommand -FilePath 'bash' -ArgumentList @('-c', 'echo $$') -TimeoutSeconds 10
        }
        $r.ProcessID | Should -BeGreaterThan 0
        [int]($r.StdOut.Trim()) | Should -Be $r.ProcessID
        (Test-BoundedNativeResultComplete -Result $r) | Should -Be $true
    }

    It 'classifies a result as complete only when it started and no incompleteness flag is set' {
        $complete = @{ Started = $true; TimedOut = $false; DrainTimedOut = $false; OutputTruncated = $false; KillFailed = $false; DeadlineExhausted = $false }
        (Test-BoundedNativeResultComplete -Result $complete) | Should -Be $true
        foreach ($flag in @('TimedOut', 'DrainTimedOut', 'OutputTruncated', 'KillFailed', 'DeadlineExhausted')) {
            $incomplete = $complete.Clone()
            $incomplete[$flag] = $true
            (Test-BoundedNativeResultComplete -Result $incomplete) | Should -Be $false -Because "$flag set means the answer may be partial"
        }
        (Test-BoundedNativeResultComplete -Result @{ Started = $false }) | Should -Be $false
        (Test-BoundedNativeResultComplete -Result @{ Started = $true }) | Should -Be $true -Because 'an absent key counts as false, so an older result shape still classifies'
        (Test-BoundedNativeResultComplete -Result $null) | Should -Be $false
    }

    It 'caps captured output per stream and keeps draining past the cap instead of blocking the writer' {
        $r = Invoke-BoundedNativeCommand -FilePath 'bash' `
            -ArgumentList @('-c', 'for i in $(seq 1 200000); do printf x; done; echo done') `
            -TimeoutSeconds 10 -MaxCapturedChars 4096
        $r.TimedOut         | Should -Be $false -Because 'the writer must never block on a full pipe once this call stops keeping the extra bytes'
        $r.ExitCode         | Should -Be 0
        $r.OutputTruncated  | Should -Be $true
        $r.StdOut.Length    | Should -Be 4096
    }

    It 'leaves KillFailed false on every path that never needs to kill anything' {
        $completed = Invoke-BoundedNativeCommand -FilePath 'bash' -ArgumentList @('-c', 'exit 0') -TimeoutSeconds 60
        $completed.KillFailed | Should -Be $false
        $missing = Invoke-BoundedNativeCommand -FilePath 'yuruna-no-such-tool-xyz' -TimeoutSeconds 5
        $missing.KillFailed | Should -Be $false
    }
}

Describe 'Get-RunnerStalledPreamblePhase' {
    It 'names the phase when runner.phase survived the inner' {
        $dir = New-YurunaTestTempDir -Prefix 'yuruna-stall'
        try {
            Set-Content -LiteralPath (Join-Path $dir 'runner.phase') -Value "config-gate`n" -NoNewline
            Get-RunnerStalledPreamblePhase -RuntimeDir $dir | Should -Be 'config-gate'
        } finally { Remove-YurunaTestTempDir $dir }
    }

    It 'reports no stall when the inner cleared the phase' {
        $dir = New-YurunaTestTempDir -Prefix 'yuruna-stall'
        try {
            Get-RunnerStalledPreamblePhase -RuntimeDir $dir | Should -Be ''
        } finally { Remove-YurunaTestTempDir $dir }
    }
}

Describe 'Update-RunnerCrashGating' {
    It 'advances the counters when the inner was killed before saving them' {
        $dir = New-YurunaTestTempDir -Prefix 'yuruna-stall'
        try {
            $gatingFile = Join-Path $dir 'runner.gating.json'
            # The shape a healthy run leaves behind, saved before this cycle began.
            Set-Content -LiteralPath $gatingFile -Value (@{
                    consecutiveFailures  = 0
                    consecutiveSuccesses = 90
                    consecutiveCrashes   = 0
                    alertArmed           = $true
                    savedAt              = '2020-01-01T00:00:00Z'
                } | ConvertTo-Json)

            $result = Update-RunnerCrashGating -RuntimeDir $dir -SpawnedAtUtc ([DateTime]::UtcNow.AddMinutes(-5)) `
                -Config $null -Cycle 42 -ExitCode 137 -StalledPhase 'config-gate' -StallStreak 2 -Confirm:$false

            $result.Updated             | Should -Be $true
            $result.ConsecutiveCrashes  | Should -Be 1
            $result.ConsecutiveFailures | Should -Be 1

            $saved = Get-Content -Raw -LiteralPath $gatingFile | ConvertFrom-Json
            $saved.consecutiveCrashes   | Should -Be 1
            $saved.consecutiveFailures  | Should -Be 1
            # A streak of successes cannot survive a cycle that never ran.
            $saved.consecutiveSuccesses | Should -Be 0
        } finally { Remove-YurunaTestTempDir $dir }
    }

    It 'leaves the counters alone when the inner saved them during this cycle' {
        $dir = New-YurunaTestTempDir -Prefix 'yuruna-stall'
        try {
            $gatingFile = Join-Path $dir 'runner.gating.json'
            $spawnedAt  = [DateTime]::UtcNow.AddMinutes(-5)
            Set-Content -LiteralPath $gatingFile -Value (@{
                    consecutiveFailures  = 4
                    consecutiveSuccesses = 0
                    consecutiveCrashes   = 0
                    alertArmed           = $true
                    savedAt              = [DateTime]::UtcNow.AddMinutes(-1).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
                } | ConvertTo-Json)

            $result = Update-RunnerCrashGating -RuntimeDir $dir -SpawnedAtUtc $spawnedAt `
                -Config $null -Cycle 42 -ExitCode 1 -Confirm:$false

            $result.Updated | Should -Be $false
            # Counting the same failed cycle twice would reach failuresBeforeAlert
            # in half the failures the operator asked for.
            $saved = Get-Content -Raw -LiteralPath $gatingFile | ConvertFrom-Json
            $saved.consecutiveFailures | Should -Be 4
        } finally { Remove-YurunaTestTempDir $dir }
    }

    It 'starts the counters from zero when no gating file exists at all' {
        $dir = New-YurunaTestTempDir -Prefix 'yuruna-stall'
        try {
            $result = Update-RunnerCrashGating -RuntimeDir $dir -SpawnedAtUtc ([DateTime]::UtcNow.AddMinutes(-5)) `
                -Config $null -Cycle 1 -ExitCode 137 -Confirm:$false
            $result.ConsecutiveCrashes | Should -Be 1
            (Test-Path -LiteralPath (Join-Path $dir 'runner.gating.json')) | Should -Be $true
        } finally { Remove-YurunaTestTempDir $dir }
    }
}

Describe 'Update-RunnerFaultStatus' {
    It 'reports a runner fault separately from the last completed cycle' {
        $dir = New-YurunaTestTempDir -Prefix 'yuruna-stall'
        try {
            $statusFile = Join-Path $dir 'status.json'
            Set-Content -LiteralPath $statusFile -Value (@{
                    schemaVersion = 1
                    overallStatus = 'pass'
                    cycle         = 1886
                    guests        = @()
                } | ConvertTo-Json)

            Update-RunnerFaultStatus -RuntimeDir $dir -RunnerState 'paused' `
                -Reason 'failure-pause begin (inner exited 137)' -StalledPhase 'config-gate' -Confirm:$false |
                Should -Be $true

            $doc = Get-Content -Raw -LiteralPath $statusFile | ConvertFrom-Json
            $doc.runnerState        | Should -Be 'paused'
            $doc.runnerStalledPhase | Should -Be 'config-gate'
            $doc.overallStatus      | Should -Be 'pass'
            $doc.runnerFault.failureClass | Should -Be 'preamble_stall'
            # The completed cycle keeps its own verdict and provenance.
            $doc.cycle              | Should -Be 1886
        } finally { Remove-YurunaTestTempDir $dir }
    }

    It 'publishes existing host identity when a fault precedes the first cycle' -TestCases @(
        @{ BootstrapTemplate = $false }
        @{ BootstrapTemplate = $true }
    ) {
        param($BootstrapTemplate)
        $dir = New-YurunaTestTempDir -Prefix 'yuruna-stall'
        try {
            $hostID = '42' + ('c' * 30)
            Set-Content -LiteralPath (Join-Path $dir 'host.uuid') -Value $hostID
            $statusPath = Join-Path $dir 'status.json'
            if ($BootstrapTemplate) {
                Copy-Item -LiteralPath (Join-Path $repoRoot 'framework/runner/status/status.json.template') -Destination $statusPath
            }
            $null = Update-RunnerFaultStatus -RuntimeDir $dir -RunnerState 'fault' -FailureClass 'config_gate_failed' -Confirm:$false
            $doc = Get-Content -Raw -LiteralPath $statusPath | ConvertFrom-Json -AsHashtable
            $doc.hostID | Should -Be $hostID
            $doc.runnerFault.failureClass | Should -Be 'config_gate_failed'
            $doc['cycleStartTimeUtc'] | Should -BeNullOrEmpty
            $doc['startedAt'] | Should -BeNullOrEmpty
            @($doc.gitCommits).Count | Should -Be 0
            @($doc.history).Count | Should -Be 0
            (Get-Content -Raw -LiteralPath (Join-Path $dir 'host.uuid')).Trim() | Should -Be $hostID
        } finally { Remove-YurunaTestTempDir $dir }
    }

    It 'leaves the verdict alone for a state that still produces one' {
        $dir = New-YurunaTestTempDir -Prefix 'yuruna-stall'
        try {
            $statusFile = Join-Path $dir 'status.json'
            Set-Content -LiteralPath $statusFile -Value (@{ schemaVersion = 1; overallStatus = 'pass' } | ConvertTo-Json)
            $null = Update-RunnerFaultStatus -RuntimeDir $dir -RunnerState 'cycle-start' -Confirm:$false
            $doc = Get-Content -Raw -LiteralPath $statusFile | ConvertFrom-Json
            $doc.overallStatus | Should -Be 'pass'
            $doc.runnerState   | Should -Be 'cycle-start'
        } finally { Remove-YurunaTestTempDir $dir }
    }

    It 'publishes a fault even before the first cycle creates a status document' {
        $dir = New-YurunaTestTempDir -Prefix 'yuruna-stall'
        try {
            Update-RunnerFaultStatus -RuntimeDir $dir -RunnerState 'fault' -FailureClass 'config_gate_failed' -Confirm:$false | Should -Be $true
            $doc = Get-Content -Raw -LiteralPath (Join-Path $dir 'status.json') | ConvertFrom-Json -AsHashtable
            $doc.runnerFault.failureClass | Should -Be 'config_gate_failed'
            $doc.overallStatus | Should -Be 'unknown'
            $doc.Contains('cycle') | Should -BeFalse
            $doc.Contains('hostID') | Should -BeFalse
            @($doc.history).Count | Should -Be 0
        } finally { Remove-YurunaTestTempDir $dir }
    }
}

Describe 'Get-RunnerPreambleStallStreak' {
    It 'does not count an explicit configuration refusal as a preamble stall' {
        $dir = New-YurunaTestTempDir -Prefix 'yuruna-stall'
        try {
            $gate = @{
                attemptGeneration = 'typed-gate:1'; passed = $false
                startedAtUtc = [datetime]::UtcNow.ToString('o')
                structuredResult = @{ failures = @(@{ class = 'network_timeout'; cause = 'git-transport-failed' }) }
            }
            [IO.File]::WriteAllText((Join-Path $dir 'runner.configGate.json'), ($gate | ConvertTo-Json -Depth 8))
            $fault = Get-RunnerAttemptFault -RuntimeDir $dir -AttemptGeneration 'typed-gate:1' -ExitCode 78
            $fault.FailureClass | Should -Be 'config_gate_failed'
            $fault.IsCrash | Should -BeFalse
            $fault.StalledPhase | Should -BeNullOrEmpty
            (Get-RunnerPreambleStallStreak -RuntimeDir $dir -StalledPhase $fault.StalledPhase -Confirm:$false).Streak | Should -Be 0
        } finally { Remove-YurunaTestTempDir $dir }
    }

    It 'counts repeats in the same phase and widens the pause once they escalate' {
        $dir = New-YurunaTestTempDir -Prefix 'yuruna-stall'
        try {
            $first  = Get-RunnerPreambleStallStreak -RuntimeDir $dir -StalledPhase 'config-gate' -Confirm:$false
            $first.Streak     | Should -Be 1
            $first.Multiplier | Should -Be 1

            $second = Get-RunnerPreambleStallStreak -RuntimeDir $dir -StalledPhase 'config-gate' -Confirm:$false
            $second.Streak     | Should -Be 2
            $second.Multiplier | Should -Be 1

            # Three in a row is no longer a passing condition: the same service is
            # wedged every time, and the retry cadence is the only thing the runner
            # can change about that.
            $third = Get-RunnerPreambleStallStreak -RuntimeDir $dir -StalledPhase 'config-gate' -Confirm:$false
            $third.Streak     | Should -Be 3
            $third.Multiplier | Should -BeGreaterThan 1
        } finally { Remove-YurunaTestTempDir $dir }
    }

    It 'restarts the streak when the stall moves to a different phase' {
        $dir = New-YurunaTestTempDir -Prefix 'yuruna-stall'
        try {
            $null = Get-RunnerPreambleStallStreak -RuntimeDir $dir -StalledPhase 'host-detect' -Confirm:$false
            $null = Get-RunnerPreambleStallStreak -RuntimeDir $dir -StalledPhase 'host-detect' -Confirm:$false
            $moved = Get-RunnerPreambleStallStreak -RuntimeDir $dir -StalledPhase 'config-gate' -Confirm:$false
            $moved.Streak | Should -Be 1
        } finally { Remove-YurunaTestTempDir $dir }
    }

    It 'clears the streak when a failure is not a preamble stall' {
        $dir = New-YurunaTestTempDir -Prefix 'yuruna-stall'
        try {
            $null = Get-RunnerPreambleStallStreak -RuntimeDir $dir -StalledPhase 'config-gate' -Confirm:$false
            $cleared = Get-RunnerPreambleStallStreak -RuntimeDir $dir -StalledPhase '' -Confirm:$false
            $cleared.Streak     | Should -Be 0
            $cleared.Multiplier | Should -Be 1
            # A later stall must not inherit a widened pause from an unrelated failure.
            $again = Get-RunnerPreambleStallStreak -RuntimeDir $dir -StalledPhase 'config-gate' -Confirm:$false
            $again.Streak | Should -Be 1
        } finally { Remove-YurunaTestTempDir $dir }
    }
}

Describe 'crash gating timestamp interpretation' {
    It 'accounts only for saves before spawn across cultures and local time zones' {
        $dir = New-YurunaTestTempDir -Prefix 'yuruna-stall'
        $beforeCulture = [Threading.Thread]::CurrentThread.CurrentCulture
        $savedTimezone = Save-YurunaTestEnvironment -Name 'TZ'
        try {
            foreach ($zone in @('Pacific/Honolulu', 'Europe/Berlin')) {
                $env:TZ = $zone
                [TimeZoneInfo]::ClearCachedData()
                foreach ($culture in @('en-US', 'pt-BR')) {
                    [Threading.Thread]::CurrentThread.CurrentCulture = [cultureinfo]::GetCultureInfo($culture)
                    foreach ($minutes in @(-55, 30)) {
                        $spawn = [datetime]::UtcNow.AddHours(-1)
                        [IO.File]::WriteAllText((Join-Path $dir 'runner.gating.json'), (@{ savedAt = $spawn.AddMinutes($minutes).ToString('o'); alertArmed = $false; consecutiveFailures = 0; consecutiveCrashes = 0 } | ConvertTo-Json))
                        $result = Update-RunnerCrashGating -RuntimeDir $dir -SpawnedAtUtc $spawn -Config $null -ExitCode 137 -Confirm:$false
                        $result.Updated | Should -Be ($minutes -lt 0)
                    }
                }
            }
        } finally {
            [Threading.Thread]::CurrentThread.CurrentCulture = $beforeCulture
            Restore-YurunaTestEnvironment -Saved $savedTimezone
            [TimeZoneInfo]::ClearCachedData()
            Remove-YurunaTestTempDir $dir
        }
    }
}
