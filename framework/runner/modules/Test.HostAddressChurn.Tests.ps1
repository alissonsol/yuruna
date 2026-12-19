<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42218fa5-018e-4ea0-a6fe-a80cc7202613
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test network churn beacon pester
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
# Pester supplies Describe/It/Should here. Without it every one of those calls
# raises CommandNotFoundException, the engine keeps going, and the file reaches
# its end and exits 0 -- so a harness that shells this out records a PASS for a
# suite that executed no assertion at all.
if (-not (Get-Command -Name Describe -ErrorAction SilentlyContinue)) {
    Write-Error ("Pester is not available, so this suite cannot run. Install it with " +
                 "'Install-Module Pester -Scope CurrentUser', then re-run with " +
                 "Invoke-Pester -Path '$PSCommandPath'.")
    exit 1
}

<#
.SYNOPSIS
    The record of how often this host changed address, and how many of those
    changes fell inside a given cycle.
.DESCRIPTION
    WHY THIS EXISTS. A cycle that passes on a host whose address keeps moving is
    only evidence that the harness survives IP instability if instability
    actually happened while it ran. Without a count, a pass through three
    address changes and a pass on a quiet network are the same word in the same
    place -- and the second one silently weakens every claim made from the
    first. This is the measurement that keeps the claim falsifiable, so its
    windowing has to be exact at both ends and it must not be the thing that
    breaks a cycle.

    HOW IT IS DRIVEN. Rows are written and read through a temporary directory.
    No beacon, no network, no host -- the functions under test take the runtime
    directory as a parameter precisely so this is possible.
#>

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'Test.Assert.psm1') -Global -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot 'Test.HostAddressBeacon.psm1') -Force -DisableNameChecking

    function Add-ChurnRow {
        param([string]$Dir, [datetime]$AtUtc, [string]$To = '192.168.7.9')
        Write-HostAddressChangeRecord -RuntimeDir $Dir -Previous '192.168.7.1' -Current $To `
            -ChangedAtUtc $AtUtc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    }
}

Describe 'Get-HostAddressChangeCount' {

    It 'reports -1, not zero, when there is no record to read' {
        # "No change happened" and "nothing was ever recorded" are different
        # facts and only one is evidence. Collapsing them is precisely how five
        # consecutive cycles were read as having met no churn when three of them
        # had -- so the unmeasured case must not be able to wear zero's costume.
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            Get-HostAddressChangeCount -RuntimeDir $d -StartUtc ([datetime]::UtcNow.AddHours(-1)) -EndUtc ([datetime]::UtcNow) |
                Should -Be -1
        } finally { Remove-YurunaTestTempDir $d }
    }

    It 'reports -1 when every row is unreadable, which is also not a quiet network' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            Set-Content -Path (Join-Path $d 'hostaddress.changes.ndjson') -Value 'not json at all'
            Get-HostAddressChangeCount -RuntimeDir $d -StartUtc ([datetime]::UtcNow.AddHours(-1)) -EndUtc ([datetime]::UtcNow) |
                Should -Be -1
        } finally { Remove-YurunaTestTempDir $d }
    }

    It 'reports zero when the record exists and the window really was quiet' {
        # The genuine zero, which must survive the change above: a host that
        # recorded changes, none of them inside this cycle.
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            Add-ChurnRow -Dir $d -AtUtc ([datetime]::UtcNow.AddMinutes(-90))
            Get-HostAddressChangeCount -RuntimeDir $d -StartUtc ([datetime]::UtcNow.AddHours(-1)) -EndUtc ([datetime]::UtcNow) |
                Should -Be 0
        } finally { Remove-YurunaTestTempDir $d }
    }

    It 'reports zero for a host that has held one address since the beacon started' {
        # The other half of the -1 rule, and the half that was inverted: the
        # record would otherwise come into existence only once a host MOVED, so a host
        # that has never moved had no file and reported "cannot measure" --
        # meaning the most bounded hosts in the lab were indistinguishable from
        # the ones nothing was watching. The baseline row is what separates
        # them, and it must never itself count as a change.
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            Write-HostAddressBaselineRecord -RuntimeDir $d -Current '192.168.7.115' `
                -ObservedAtUtc ([datetime]::UtcNow.AddMinutes(-10).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)) -Confirm:$false
            Get-HostAddressChangeCount -RuntimeDir $d -StartUtc ([datetime]::UtcNow.AddHours(-1)) -EndUtc ([datetime]::UtcNow) |
                Should -Be 0
        } finally { Remove-YurunaTestTempDir $d }
    }

    It 'counts only the changes that fell inside the cycle window' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            $now = [datetime]::UtcNow
            # One before the cycle started, three inside it.
            foreach ($m in 70, 40, 25, 10) { Add-ChurnRow -Dir $d -AtUtc $now.AddMinutes(-$m) }
            Get-HostAddressChangeCount -RuntimeDir $d -StartUtc $now.AddMinutes(-50) -EndUtc $now |
                Should -Be 3 -Because 'the change 70 minutes ago predates the window'
        } finally { Remove-YurunaTestTempDir $d }
    }

    It 'includes changes exactly on the window boundaries' {
        # A cycle's first and last instants belong to that cycle. Excluding them
        # would under-report precisely the change that landed at a cycle edge,
        # which is where a lease boundary most often falls.
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            # Truncated to the second, which is the precision a recorded row
            # carries. Comparing a second-precision row against a boundary that
            # still has sub-second parts would drop the row at the start edge,
            # for reasons that have nothing to do with the behavior under test.
            $now   = [datetime]::UtcNow
            $end   = $now.AddTicks( - ($now.Ticks % [timespan]::TicksPerSecond))
            $start = $end.AddMinutes(-30)
            Add-ChurnRow -Dir $d -AtUtc $start
            Add-ChurnRow -Dir $d -AtUtc $end
            Get-HostAddressChangeCount -RuntimeDir $d -StartUtc $start -EndUtc $end | Should -Be 2
        } finally { Remove-YurunaTestTempDir $d }
    }

    It 'reads as zero for a window in which nothing happened' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            $now = [datetime]::UtcNow
            Add-ChurnRow -Dir $d -AtUtc $now.AddMinutes(-40)
            Get-HostAddressChangeCount -RuntimeDir $d -StartUtc $now.AddMinutes(-9) -EndUtc $now.AddMinutes(-3) |
                Should -Be 0
        } finally { Remove-YurunaTestTempDir $d }
    }

    It 'skips a malformed row rather than failing the cycle over it' {
        # This feeds a report at cycle end. A truncated final line -- the shape a
        # crash mid-append leaves -- must not become the reason a cycle cannot
        # close.
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            $now = [datetime]::UtcNow
            Add-ChurnRow -Dir $d -AtUtc $now.AddMinutes(-10)
            Add-Content -Path (Join-Path $d 'hostaddress.changes.ndjson') -Value '{"event":"host_address_change","cur'
            Get-HostAddressChangeCount -RuntimeDir $d -StartUtc $now.AddMinutes(-30) -EndUtc $now | Should -Be 1
        } finally { Remove-YurunaTestTempDir $d }
    }
}

Describe 'Get-HostAddressChangeRow' {

    It 'reports no reading, not an empty list, when there is no record or no readable row' {
        # The count's -1 rule, carried by the rows: a failure record that reads
        # these must be able to say "unmeasured" rather than "the host held its
        # address", which is what an empty list means.
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            $null -eq (Get-HostAddressChangeRow -RuntimeDir $d -StartUtc ([datetime]::UtcNow.AddHours(-1)) -EndUtc ([datetime]::UtcNow)) |
                Should -BeTrue -Because 'no record was ever written'
            Set-Content -Path (Join-Path $d 'hostaddress.changes.ndjson') -Value 'not json at all'
            $null -eq (Get-HostAddressChangeRow -RuntimeDir $d -StartUtc ([datetime]::UtcNow.AddHours(-1)) -EndUtc ([datetime]::UtcNow)) |
                Should -BeTrue -Because 'a record no row of which can be read is not a quiet network'
        } finally { Remove-YurunaTestTempDir $d }
    }

    It 'returns the moves inside the window with their instants and addresses, and an empty list for a quiet one' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            $now = [datetime]::UtcNow
            Write-HostAddressBaselineRecord -RuntimeDir $d -Current '192.168.7.1' `
                -ObservedAtUtc ($now.AddMinutes(-90).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)) -Confirm:$false
            Add-ChurnRow -Dir $d -AtUtc $now.AddMinutes(-70) -To '192.168.7.5'
            Add-ChurnRow -Dir $d -AtUtc $now.AddMinutes(-20) -To '192.168.7.9'
            $rows = @(Get-HostAddressChangeRow -RuntimeDir $d -StartUtc $now.AddMinutes(-50) -EndUtc $now)
            $rows.Count | Should -Be 1 -Because 'the baseline is not a move and the move 70 minutes ago predates the window'
            $rows[0].previous | Should -Be '192.168.7.1'
            $rows[0].current | Should -Be '192.168.7.9'
            $rows[0].changedAtUtc | Should -Match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$'
            $quiet = Get-HostAddressChangeRow -RuntimeDir $d -StartUtc $now.AddMinutes(-10) -EndUtc $now
            $null -eq $quiet | Should -BeFalse -Because 'a quiet window on a recorded host is a reading'
            @($quiet).Count | Should -Be 0
            Get-HostAddressChangeCount -RuntimeDir $d -StartUtc $now.AddMinutes(-50) -EndUtc $now |
                Should -Be 1 -Because 'the count is the rows counted'
        } finally { Remove-YurunaTestTempDir $d }
    }
}

Describe 'Write-HostAddressChangeRecord' {

    It 'appends one parseable row per change, keeping what it moved from and to' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            Write-HostAddressChangeRecord -RuntimeDir $d -Previous '192.168.7.133' -Current '192.168.7.53' `
                -ChangedAtUtc '2026-08-12T15:08:55Z'
            $rows = @(Get-Content (Join-Path $d 'hostaddress.changes.ndjson'))
            $rows.Count | Should -Be 1
            $row = $rows[0] | ConvertFrom-Json
            $row.event        | Should -Be 'host_address_change'
            $row.previous     | Should -Be '192.168.7.133'
            $row.current      | Should -Be '192.168.7.53'
            # ConvertFrom-Json hydrates an ISO-8601 field into a DateTime, so
            # the round-trip is asserted as an instant rather than as text.
            ([datetime]$row.changedAtUtc).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture) |
                Should -Be '2026-08-12T15:08:55Z'
        } finally { Remove-YurunaTestTempDir $d }
    }

    It 'appends rather than rewrites, so the runner can read it while the beacon writes' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            foreach ($n in 1..5) {
                Write-HostAddressChangeRecord -RuntimeDir $d -Previous '' -Current "192.168.7.$n" `
                    -ChangedAtUtc ([datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture))
            }
            @(Get-Content (Join-Path $d 'hostaddress.changes.ndjson')).Count | Should -Be 5
        } finally { Remove-YurunaTestTempDir $d }
    }

    It 'records the first observation, where there is no previous address' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            Write-HostAddressChangeRecord -RuntimeDir $d -Previous '' -Current '192.168.7.133' `
                -ChangedAtUtc '2026-08-12T14:49:24Z'
            $row = @(Get-Content (Join-Path $d 'hostaddress.changes.ndjson'))[0] | ConvertFrom-Json
            $row.previous | Should -Be ''
            $row.current  | Should -Be '192.168.7.133'
        } finally { Remove-YurunaTestTempDir $d }
    }
}

Describe 'The counter is reachable from the session that actually records it' {

    # This suite imports the beacon module in its own BeforeAll, which
    # manufactures the exact precondition the runner does NOT have -- and that is
    # why it passed green while Stop-LogFile silently wrote 0 for five
    # consecutive cycles. A test that supplies the dependency under test cannot
    # observe the dependency being missing. So this one asks the question the
    # runner asks: starting from Test.Log alone, can the count be taken?

    It 'resolves from a session that has only imported Test.Log' {
        $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
        $cycle = Join-Path $TestDrive 'isolated-cycle'
        $runtime = Join-Path $TestDrive 'isolated-runtime'
        [void][IO.Directory]::CreateDirectory($cycle)
        [void][IO.Directory]::CreateDirectory($runtime)
        $savedRuntime = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $shell = [PowerShell]::Create()
        try {
            $result = $shell.AddScript({
                param($RepoRoot, $Cycle, $Runtime)
                $env:YURUNA_RUNTIME_DIR = $Runtime
                Import-Module (Join-Path $RepoRoot 'framework/runner/modules/Test.Log.psm1') -DisableNameChecking
                $before = [bool](Get-Command Get-HostAddressChangeCount -ErrorAction SilentlyContinue)
                Set-Variable -Name __YurunaCycleFolder -Scope Global -Value $Cycle
                Set-Variable -Name __YurunaCycleStartTimeUtc -Scope Global -Value ([datetime]::UtcNow.AddMinutes(-5).ToString('o'))
                Set-Variable -Name __YurunaHostId -Scope Global -Value '42cafe0000000000000000000000dead'
                [IO.File]::WriteAllText((Join-Path $Runtime 'hostaddress.changes.ndjson'),
                    (@{ event = 'host_address_change'; changedAtUtc = [datetime]::UtcNow.AddMinutes(-1).ToString('o'); previous = '192.0.2.1'; current = '192.0.2.2' } | ConvertTo-Json -Compress) + "`n")
                Stop-LogFile -Outcome pass -Confirm:$false *> $null
                $events = @(Get-Content -LiteralPath (Join-Path $Cycle 'cycle.events.ndjson') | ConvertFrom-Json)
                $end = $events | Where-Object event -eq 'cycle_end' | Select-Object -Last 1
                [pscustomobject]@{ Before = $before; Count = $end.hostAddressChangesDuringCycle }
            }).AddArgument($repoRoot).AddArgument($cycle).AddArgument($runtime).Invoke()
            Assert-Equal 0 $shell.Streams.Error.Count ($shell.Streams.Error | Out-String)
            Assert-False $result[-1].Before 'the fresh session does not preload the beacon'
            Assert-Equal 1 $result[-1].Count 'Stop-LogFile itself loads and uses the counter'
        } finally {
            $shell.Dispose()
            Restore-YurunaTestEnvironment -Saved $savedRuntime
        }
    }

    It 'still names the on-demand import in Stop-LogFile' {
        # Pins the mechanism rather than the symptom: a future edit that drops
        # the import back to a bare Get-Command probe restores the silent zero,
        # and nothing else in this suite would notice.
        $logModule = Join-Path (Split-Path -Parent $PSScriptRoot) 'modules' -AdditionalChildPath 'Test.Log.psm1'
        if (-not (Test-Path -LiteralPath $logModule)) { $logModule = Join-Path $PSScriptRoot 'Test.Log.psm1' }
        $text = Get-Content -LiteralPath $logModule -Raw
        $text | Should -Match 'Test\.HostAddressBeacon\.psm1' -Because 'the counter has to be imported where it is used, not assumed present'
        $text | Should -Match '\$addressChanges = -1' -Because 'an unmeasured cycle must not be able to report a plausible zero'
    }
}

Describe 'Get-HostAddressChurnVerdict -- periodic, or merely frequent?' {

    It 'calls a quiet host stable, and an absent record unknown' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            (Get-HostAddressChurnVerdict -RuntimeDir $d).verdict | Should -Be 'unknown' `
                -Because 'no record means the question was not asked, not that the answer is good'
            Add-ChurnRow -Dir $d -AtUtc ([datetime]::UtcNow.AddDays(-30))
            (Get-HostAddressChurnVerdict -RuntimeDir $d -LookbackHours 48).verdict | Should -Be 'stable' `
                -Because 'the only change on file is far outside the window'
        } finally { Remove-YurunaTestTempDir $d }
    }

    It 'calls a beacon-started, never-moved host stable rather than unknown' {
        # A restarted beacon writes a fresh baseline. If that were counted, a
        # motionless host whose host service restarted three times would read
        # as 'moved' -- and on a long lease that is the reading that sends an
        # operator hunting for leaked addresses that were never leaked.
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            foreach ($ago in 300, 200, 100) {
                Write-HostAddressBaselineRecord -RuntimeDir $d -Current '192.168.7.115' `
                    -ObservedAtUtc ([datetime]::UtcNow.AddMinutes(-$ago).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)) -Confirm:$false
            }
            $v = Get-HostAddressChurnVerdict -RuntimeDir $d
            $v.verdict | Should -Be 'stable'
            $v.changes | Should -Be 0
        } finally { Remove-YurunaTestTempDir $d }
    }

    It 'reads one address per renewal as renewal-churn, at ANY lease length' {
        # The property that has to hold for a lab on a 20-minute lease and a
        # customer on a week-long one: the verdict is the same, because the
        # signal is the repetition and not the rate. A rate threshold would call
        # the first a fault and the second healthy -- while the second is worse,
        # each abandoned address being parked for a week instead of 20 minutes.
        foreach ($periodMin in 10, 600, 5040) {
            $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
            try {
                $now = [datetime]::UtcNow
                foreach ($i in 1..8) {
                    Add-ChurnRow -Dir $d -AtUtc $now.AddMinutes(-1 * $periodMin * $i) -To "192.168.7.$(10 + $i)"
                }
                $v = Get-HostAddressChurnVerdict -RuntimeDir $d -LookbackHours (($periodMin * 10) / 60 + 1) -NowUtc $now
                $v.verdict | Should -Be 'renewal-churn' -Because "a $periodMin-minute period repeats just as plainly as any other"
                $v.medianIntervalMinutes | Should -Be $periodMin
                $v.distinctAddresses | Should -Be 8 -Because 'every renewal took a fresh address'
            } finally { Remove-YurunaTestTempDir $d }
        }
    }

    It 'does not mistake reboots and link events for a renewal timer' {
        # Same number of changes as the case above, spread at no fixed interval.
        # This is what the discovery path exists to absorb, and telling an
        # operator to re-pin their DHCP identity over it is wrong advice.
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            $now = [datetime]::UtcNow
            foreach ($m in 5, 47, 63, 400, 415, 1200) { Add-ChurnRow -Dir $d -AtUtc $now.AddMinutes(-$m) }
            (Get-HostAddressChurnVerdict -RuntimeDir $d -NowUtc $now).verdict | Should -Be 'moved'
        } finally { Remove-YurunaTestTempDir $d }
    }

    It 'still sees the period when a reboot lands in the middle of it' {
        # The reason regularity is measured against the median and not the mean:
        # one outlying gap must not be able to hide a timer that is otherwise
        # ticking on every renewal.
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            $now = [datetime]::UtcNow
            # Eight 30-minute steps with one 9-hour gap wedged in.
            $offsets = @(30, 60, 90, 120, 660, 690, 720, 750)
            foreach ($m in $offsets) { Add-ChurnRow -Dir $d -AtUtc $now.AddMinutes(-$m) -To "192.168.7.$m" }
            $v = Get-HostAddressChurnVerdict -RuntimeDir $d -NowUtc $now
            $v.verdict | Should -Be 'renewal-churn'
            $v.medianIntervalMinutes | Should -Be 30
        } finally { Remove-YurunaTestTempDir $d }
    }

    It 'will not call two changes a period' {
        # Two points make one interval, which is a duration; a period needs a
        # repetition to be one. Guessing from a single gap is how a host that
        # rebooted twice gets told its DHCP identity is broken.
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            $now = [datetime]::UtcNow
            foreach ($m in 30, 60) { Add-ChurnRow -Dir $d -AtUtc $now.AddMinutes(-$m) }
            (Get-HostAddressChurnVerdict -RuntimeDir $d -NowUtc $now).verdict | Should -Be 'moved'
        } finally { Remove-YurunaTestTempDir $d }
    }
}

Describe 'Get-HostAddressStabilityReport -- pairing what was asked for with what happened' {

    It 'tells "nobody pinned it" apart from "the server ignores the pin"' {
        # The two faults are indistinguishable from either signal alone and have
        # different remedies: one is a setting on this host, the other cannot be
        # fixed on this host at all. Reporting either one for both is how an
        # operator applies a pin, sees no change, and stops trusting the check.
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            $now = [datetime]::UtcNow
            foreach ($i in 1..8) { Add-ChurnRow -Dir $d -AtUtc $now.AddMinutes(-30 * $i) -To "192.168.7.$(10 + $i)" }
            InModuleScope -ModuleName Test.HostAddressBeacon -Parameters @{ Dir = $d; Now = $now } {
                param($Dir, $Now)
                Mock Get-HostBridgeDhcpIdentity { @{ backend = 'networkmanager'; pinned = $false; detail = 'x'; remedy = 'PIN-IT' } }
                $unpinned = Get-HostAddressStabilityReport -RuntimeDir $Dir -NowUtc $Now
                $unpinned.severity | Should -Be 'warning'
                $unpinned.remedy   | Should -Be 'PIN-IT'

                # A pinned NetworkManager bridge has its lease length read, from
                # this stand-in rather than the machine's NetworkManager. A
                # 30-minute period on a 40000 s lease is no lease running out.
                function nmcli { $global:LASTEXITCODE = 0; 'DHCP4.OPTION[2]:dhcp_lease_time = 40000' }
                Mock Get-HostBridgeDhcpIdentity { @{ backend = 'networkmanager'; pinned = $true; detail = 'x'; remedy = 'PIN-IT' } }
                $pinned = Get-HostAddressStabilityReport -RuntimeDir $Dir -NowUtc $Now
                $pinned.severity | Should -Be 'warning'
                $pinned.message  | Should -Match 'not keying leases'
                $pinned.remedy   | Should -Not -Be 'PIN-IT' -Because 'a pin that is already set cannot be the remedy for its own failure'
                $pinned.remedy   | Should -Match 'reserv|static'
            }
        } finally { Remove-YurunaTestTempDir $d }
    }

    It 'flags a host that is stable only by the server''s goodwill' {
        # No churn to see, no pin to hold it. Nothing is wrong yet, which is
        # exactly when saying so is cheap -- the alternative is finding out at
        # the next lease-table eviction.
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            InModuleScope -ModuleName Test.HostAddressBeacon -Parameters @{ Dir = $d } {
                param($Dir)
                Set-Content -Path (Join-Path $Dir 'hostaddress.changes.ndjson') -Value ''
                Mock Get-HostBridgeDhcpIdentity { @{ backend = 'networkmanager'; pinned = $false; detail = 'x'; remedy = 'PIN-IT' } }
                $r = Get-HostAddressStabilityReport -RuntimeDir $Dir
                $r.verdict  | Should -Be 'stable'
                $r.severity | Should -Be 'advisory'
                $r.remedy   | Should -Be 'PIN-IT'

                Mock Get-HostBridgeDhcpIdentity { @{ backend = 'networkd'; pinned = $true; detail = 'pinned'; remedy = '' } }
                (Get-HostAddressStabilityReport -RuntimeDir $Dir).severity | Should -Be 'ok'
            }
        } finally { Remove-YurunaTestTempDir $d }
    }

    It 'never reports a severity a cycle could fail on' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            (Get-HostAddressStabilityReport -RuntimeDir $d).severity |
                Should -BeIn @('ok', 'advisory', 'warning')
        } finally { Remove-YurunaTestTempDir $d }
    }

    # A window whose every change reports the same current address describes a
    # host that lost and reacquired ONE address. No second address was ever
    # observed, so "changed address N times" asserts a renumbering that left no
    # trace anywhere else -- and it buries the signal that is actually present.
    # An operator reading it goes looking for address mobility, finds a host
    # sitting on one address, and concludes the check is noise.
    It 'does not report a renumbering when only one address was ever seen' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            $now = [datetime]::UtcNow
            # Irregular gaps so the verdict is 'moved' rather than periodic, and
            # a single current address throughout.
            foreach ($m in 5, 47, 63, 400, 415, 1200) { Add-ChurnRow -Dir $d -AtUtc $now.AddMinutes(-$m) -To '192.168.7.9' }
            InModuleScope -ModuleName Test.HostAddressBeacon -Parameters @{ Dir = $d; Now = $now } {
                param($Dir, $Now)
                Mock Get-HostBridgeDhcpIdentity { @{ backend = 'networkd'; pinned = $true; detail = 'pinned'; remedy = '' } }
                $r = Get-HostAddressStabilityReport -RuntimeDir $Dir -NowUtc $Now
                $r.churn.distinctAddresses | Should -Be 1
                $r.message | Should -Not -Match 'changed address \d+ time'
                $r.message | Should -Match 'only ever observed on ONE address'
                $r.message | Should -Match 'took no extra lease'
                $r.severity | Should -BeIn @('ok', 'advisory', 'warning')
            }
        } finally { Remove-YurunaTestTempDir $d }
    }

    It 'still reports a real renumbering when more than one address was seen' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            $now = [datetime]::UtcNow
            $i = 0
            foreach ($m in 5, 47, 63, 400, 415, 1200) {
                $i++; Add-ChurnRow -Dir $d -AtUtc $now.AddMinutes(-$m) -To "192.168.7.$(20 + $i)"
            }
            InModuleScope -ModuleName Test.HostAddressBeacon -Parameters @{ Dir = $d; Now = $now } {
                param($Dir, $Now)
                Mock Get-HostBridgeDhcpIdentity { @{ backend = 'networkd'; pinned = $true; detail = 'pinned'; remedy = '' } }
                $r = Get-HostAddressStabilityReport -RuntimeDir $Dir -NowUtc $Now
                $r.churn.distinctAddresses | Should -BeGreaterThan 1
                $r.message | Should -Match 'changed address \d+ time'
                $r.message | Should -Match 'distinct addresses'
            }
        } finally { Remove-YurunaTestTempDir $d }
    }

    # The pool-drain arithmetic in the periodic branch is a quantitative claim
    # ("about N addresses a day out of the LAN pool"). On one address it is
    # false, and a false leak sends an operator to the DHCP server for a fault
    # that is on the wire.
    It 'withdraws the pool-drain claim when the periodic changes are all one address' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            $now = [datetime]::UtcNow
            foreach ($i in 1..8) { Add-ChurnRow -Dir $d -AtUtc $now.AddMinutes(-30 * $i) -To '192.168.7.9' }
            InModuleScope -ModuleName Test.HostAddressBeacon -Parameters @{ Dir = $d; Now = $now } {
                param($Dir, $Now)
                Mock Get-HostBridgeDhcpIdentity { @{ backend = 'networkd'; pinned = $true; detail = 'pinned'; remedy = '' } }
                $r = Get-HostAddressStabilityReport -RuntimeDir $Dir -NowUtc $Now
                $r.verdict  | Should -Be 'renewal-churn' -Because 'the periodicity is real and still worth a warning'
                $r.severity | Should -Be 'warning'
                $r.message  | Should -Not -Match 'takes a NEW address'
                $r.message  | Should -Not -Match 'a day'
                $r.message  | Should -Match 'LOSES AND REACQUIRES'
            }
        } finally { Remove-YurunaTestTempDir $d }
    }

    # The periodic multi-address branch reports a RATE, and a rate is not a
    # drain. Converting one into the other needs the lease period and the scope
    # size, and this beacon is handed neither -- it reads one host's address log
    # and nothing else. The same rate is unremarkable on a short lease and fatal
    # on a long one, so asserting the fatal reading is a guess presented as a
    # measurement, and it sends whoever reads it to a DHCP server that may have
    # most of its pool free.
    It 'reports the churn rate without asserting renewal or exhaustion' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            $now = [datetime]::UtcNow
            $i = 0
            foreach ($k in 1..8) {
                $i++; Add-ChurnRow -Dir $d -AtUtc $now.AddMinutes(-20 * $k) -To "192.168.7.$(20 + $i)"
            }
            InModuleScope -ModuleName Test.HostAddressBeacon -Parameters @{ Dir = $d; Now = $now } {
                param($Dir, $Now)
                Mock Get-HostBridgeDhcpIdentity { @{ backend = 'networkd'; pinned = $true; detail = 'pinned'; remedy = '' } }
                $r = Get-HostAddressStabilityReport -RuntimeDir $Dir -NowUtc $Now
                $r.verdict | Should -Be 'renewal-churn'
                $r.churn.distinctAddresses | Should -BeGreaterThan 1
                # A renewal fires at half the lease. The beacon does not know the
                # lease, so it cannot call an interval a renewal -- on a 12h lease
                # a 20-minute period is emphatically not one.
                $r.message | Should -Not -Match 'on every lease renewal'
                $r.message | Should -Not -Match 'exhaustion within days'
                # What it must do instead: name the two numbers that would settle
                # it, and point at the only place they can be read.
                $r.message | Should -Match 'lease period and the scope size'
                $r.message | Should -Match 'free-lease count'
                # The one claim the address log DOES support stays.
                $r.message | Should -Match 'breaks every guest behind it'
            }
        } finally { Remove-YurunaTestTempDir $d }
    }

    # A client renews at half the lease and rebinds before it ends; a pinned
    # host that still takes a new address one lease length apart is one whose
    # renewals never took effect, so each lease ran out. Telling it that the
    # server ignores the pin sends it after the wrong fault, since a renewal
    # that never happened says nothing about how the server keys leases.
    It 'says a pinned host that moves once per lease is not renewing, not that the server ignores the pin' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            $now = [datetime]::UtcNow
            # 40000 s is 666.7 min: three moves one lease apart, each to a new address.
            foreach ($i in 0..2) { Add-ChurnRow -Dir $d -AtUtc $now.AddMinutes(-10 - 666.7 * $i) -To "192.168.7.$(90 + $i)" }
            InModuleScope -ModuleName Test.HostAddressBeacon -Parameters @{ Dir = $d; Now = $now } {
                param($Dir, $Now)
                $script:NmcliCalls = [System.Collections.Generic.List[string]]::new()
                function nmcli { $script:NmcliCalls.Add($args -join ' '); $global:LASTEXITCODE = 0; 'DHCP4.OPTION[2]:dhcp_lease_time = 40000' }
                Mock Get-HostBridgeDhcpIdentity { @{ backend = 'networkmanager'; pinned = $true; detail = 'x'; remedy = 'PIN-IT' } }
                $r = Get-HostAddressStabilityReport -RuntimeDir $Dir -NowUtc $Now
                $r.verdict  | Should -Be 'renewal-churn'
                $r.severity | Should -Be 'warning'
                $r.message  | Should -Not -Match 'not keying leases'
                $r.message  | Should -Match 'renewals are not taking effect'
                $r.message  | Should -Match '40000 s'
                $r.remedy   | Should -Match 'NetworkManager'
                $r.remedy   | Should -Match 'reserv|static'
                $r.remedy   | Should -Match "tcpdump -ni yuruna-br0 'udp port 67 or udp port 68'"
                $r.remedy   | Should -Match 'whether the request was sent and answered'
                $r.remedy   | Should -Match 'even when the host firewall then drops the reply'
                @($script:NmcliCalls) | Should -Be @('-t -f DHCP4 device show yuruna-br0')
            }
        } finally { Remove-YurunaTestTempDir $d }
    }

    It 'keeps the server-ignores-the-pin reading when a pinned host moves at half the lease' {
        # A move at every renewal is a fresh allocation at each one: the case
        # the pin cannot fix, whatever the lease length is.
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            $now = [datetime]::UtcNow
            foreach ($i in 0..3) { Add-ChurnRow -Dir $d -AtUtc $now.AddMinutes(-10 - 333.3 * $i) -To "192.168.7.$(90 + $i)" }
            InModuleScope -ModuleName Test.HostAddressBeacon -Parameters @{ Dir = $d; Now = $now } {
                param($Dir, $Now)
                function nmcli { $global:LASTEXITCODE = 0; 'DHCP4.OPTION[2]:dhcp_lease_time = 40000' }
                Mock Get-HostBridgeDhcpIdentity { @{ backend = 'networkmanager'; pinned = $true; detail = 'x'; remedy = 'PIN-IT' } }
                $r = Get-HostAddressStabilityReport -RuntimeDir $Dir -NowUtc $Now
                $r.verdict | Should -Be 'renewal-churn'
                $r.message | Should -Match 'not keying leases'
                $r.remedy  | Should -Not -Match 'dhcp4'
            }
        } finally { Remove-YurunaTestTempDir $d }
    }

    It 'keeps the server-ignores-the-pin reading when the lease length cannot be read: <Case>' -TestCases @(
        @{ Case = 'NetworkManager does not know the bridge'; Backend = 'networkmanager'; Exit = 10; Lines = @("Error: Device 'yuruna-br0' not found."); Reads = 1 }
        @{ Case = 'the lease names no length'; Backend = 'networkmanager'; Exit = 0; Lines = @('DHCP4.OPTION[3]:dhcp_server_identifier = 192.168.7.1'); Reads = 1 }
        @{ Case = 'systemd-networkd owns the bridge'; Backend = 'networkd'; Exit = 0; Lines = @('DHCP4.OPTION[2]:dhcp_lease_time = 40000'); Reads = 0 }
    ) {
        param($Case, $Backend, $Exit, $Lines, $Reads)
        $null = $Case
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            $now = [datetime]::UtcNow
            foreach ($i in 0..2) { Add-ChurnRow -Dir $d -AtUtc $now.AddMinutes(-10 - 666.7 * $i) -To "192.168.7.$(90 + $i)" }
            InModuleScope -ModuleName Test.HostAddressBeacon -Parameters @{ Dir = $d; Now = $now; Backend = $Backend; Exit = $Exit; Lines = $Lines; Reads = $Reads } {
                param($Dir, $Now, $Backend, $Exit, $Lines, $Reads)
                $script:NmcliCalls = [System.Collections.Generic.List[string]]::new()
                $script:NmcliAnswer = @{ Exit = $Exit; Lines = $Lines }
                function nmcli { $script:NmcliCalls.Add($args -join ' '); $global:LASTEXITCODE = $script:NmcliAnswer.Exit; $script:NmcliAnswer.Lines }
                $script:IdentityBackend = $Backend
                Mock Get-HostBridgeDhcpIdentity { @{ backend = $script:IdentityBackend; pinned = $true; detail = 'x'; remedy = 'PIN-IT' } }
                $r = Get-HostAddressStabilityReport -RuntimeDir $Dir -NowUtc $Now
                $r.verdict | Should -Be 'renewal-churn'
                $r.message | Should -Match 'not keying leases'
                $r.message | Should -Not -Match 'renewals are not taking effect'
                $script:NmcliCalls.Count | Should -Be $Reads -Because 'only a NetworkManager bridge has its lease read'
            }
        } finally { Remove-YurunaTestTempDir $d }
    }

    It 'does not say a renewal went unhonored when the moves follow no clock' {
        # Moves at no fixed interval are reboots and link events; nothing in
        # them dates a renewal, so the message must not name one.
        $d = New-YurunaTestTempDir -Prefix 'yrn-churn'
        try {
            $now = [datetime]::UtcNow
            $i = 0
            foreach ($m in 5, 47, 63, 400, 415, 1200) {
                $i++; Add-ChurnRow -Dir $d -AtUtc $now.AddMinutes(-$m) -To "192.168.7.$(20 + $i)"
            }
            InModuleScope -ModuleName Test.HostAddressBeacon -Parameters @{ Dir = $d; Now = $now } {
                param($Dir, $Now)
                Mock Get-HostBridgeDhcpIdentity { @{ backend = 'networkd'; pinned = $true; detail = 'pinned'; remedy = '' } }
                $r = Get-HostAddressStabilityReport -RuntimeDir $Dir -NowUtc $Now
                $r.verdict | Should -Be 'moved'
                $r.message | Should -Match 'reboots or link events'
                $r.message | Should -Not -Match 'not being honored'
            }
        } finally { Remove-YurunaTestTempDir $d }
    }
}

Describe 'Get-HostBridgeDhcpLeaseTime -- how long the server lent the address' {

    # NetworkManager answers for the device; the framework bridge's device and
    # connection share the name. Every case stands in for nmcli, so the suite
    # never reads the NetworkManager of the machine running it.

    It 'reads dhcp_lease_time from what NetworkManager holds for the bridge, in <Shape> form' -TestCases @(
        @{ Shape = 'terse'; Line = 'DHCP4.OPTION[2]:dhcp_lease_time = 40000' }
        @{ Shape = 'aligned'; Line = 'DHCP4.OPTION[2]:                        dhcp_lease_time = 40000' }
    ) {
        param($Shape, $Line)
        $null = $Shape
        InModuleScope -ModuleName Test.HostAddressBeacon -Parameters @{ Line = $Line } {
            param($Line)
            $script:NmcliCalls = [System.Collections.Generic.List[string]]::new()
            $script:NmcliLines = @('DHCP4.OPTION[1]:dhcp_client_identifier = 01:38:a7:46:e6:b9:aa', $Line, 'DHCP4.OPTION[3]:dhcp_server_identifier = 192.168.7.1')
            function nmcli { $script:NmcliCalls.Add($args -join ' '); $global:LASTEXITCODE = 0; $script:NmcliLines }
            Get-HostBridgeDhcpLeaseTime | Should -Be 40000
            @($script:NmcliCalls) | Should -Be @('-t -f DHCP4 device show yuruna-br0')
        }
    }

    It 'has no length to give when nmcli fails or holds no lease time' {
        InModuleScope -ModuleName Test.HostAddressBeacon {
            $script:NmcliAnswer = @{ Exit = 10; Lines = @("Error: Device 'yuruna-br0' not found.") }
            function nmcli { $global:LASTEXITCODE = $script:NmcliAnswer.Exit; $script:NmcliAnswer.Lines }
            Get-HostBridgeDhcpLeaseTime | Should -BeNullOrEmpty

            $script:NmcliAnswer = @{ Exit = 0; Lines = @('DHCP4.OPTION[3]:dhcp_server_identifier = 192.168.7.1') }
            Get-HostBridgeDhcpLeaseTime | Should -BeNullOrEmpty
        }
    }

    It 'has no length to give, and runs nothing, where nmcli is not installed' {
        InModuleScope -ModuleName Test.HostAddressBeacon {
            $script:NmcliCalls = [System.Collections.Generic.List[string]]::new()
            function nmcli { $script:NmcliCalls.Add($args -join ' '); $global:LASTEXITCODE = 0; 'DHCP4.OPTION[2]:dhcp_lease_time = 40000' }
            Mock Get-Command { $null } -ParameterFilter { $Name -eq 'nmcli' }
            Get-HostBridgeDhcpLeaseTime | Should -BeNullOrEmpty
            $script:NmcliCalls.Count | Should -Be 0
        }
    }
}

Describe 'Set-HostBridgeDhcpIdentity -- applying the remedy instead of printing it' {

    # The stubs take the parameters the real callees take and USE them, so the
    # assertions below read the arguments the function actually passed rather
    # than trusting that it passed the right ones.

    It 'writes the stored profile and never reactivates it' {
        # The whole basis for doing this unattended. `nmcli connection modify`
        # leaves the live connection alone; an `up` here would re-DHCP the host
        # mid-cycle and could drop the operator's session on a remote machine.
        InModuleScope -ModuleName Test.HostAddressBeacon {
            $script:calls = [System.Collections.Generic.List[string]]::new()
            function Get-HostBridgeDhcpIdentity { param($BridgeName)
                @{ backend = 'networkmanager'; pinned = $false; detail = "unpinned:$BridgeName"; remedy = 'r' } }
            function Invoke-YurunaSudo { param($Argument, [switch]$TolerateBlocked)
                $script:calls.Add(($Argument -join ' ') + " tolerate=$TolerateBlocked")
                @{ ExitCode = 0; Output = @(); Blocked = $false } }
            $null = Set-HostBridgeDhcpIdentity -Confirm:$false
            $script:calls.Count | Should -Be 1
            $script:calls[0] | Should -Match 'nmcli connection modify'
            $script:calls[0] | Should -Match 'ipv4\.dhcp-client-id mac'
            $script:calls[0] | Should -Not -Match 'connection up' -Because 'reactivating is what would make this unsafe to run unattended'
            $script:calls[0] | Should -Match 'tolerate=True' -Because 'a host that cannot elevate must be reported, not throw into the cycle'
        }
    }

    It 'leaves a netplan bridge alone' {
        # Fixing that one means rewriting /etc/netplan and re-plumbing the host's
        # IP stack. A health check must not do that on its way past.
        InModuleScope -ModuleName Test.HostAddressBeacon {
            $script:calls = [System.Collections.Generic.List[string]]::new()
            function Get-HostBridgeDhcpIdentity { param($BridgeName)
                @{ backend = 'networkd'; pinned = $false; detail = "netplan:$BridgeName"; remedy = 'r' } }
            function Invoke-YurunaSudo { param($Argument, [switch]$TolerateBlocked)
                $script:calls.Add(($Argument -join ' ') + " tolerate=$TolerateBlocked")
                @{ ExitCode = 0; Output = @(); Blocked = $false } }
            $r = Set-HostBridgeDhcpIdentity -Confirm:$false
            $r.applied | Should -BeFalse
            $script:calls.Count | Should -Be 0 -Because 'nothing may be run against a backend this does not own'
            $r.reason | Should -Match 'not NetworkManager-managed'
        }
    }

    It 'does nothing to a bridge that is already pinned' {
        InModuleScope -ModuleName Test.HostAddressBeacon {
            $script:calls = [System.Collections.Generic.List[string]]::new()
            function Get-HostBridgeDhcpIdentity { param($BridgeName)
                @{ backend = 'networkmanager'; pinned = $true; detail = "pinned:$BridgeName"; remedy = '' } }
            function Invoke-YurunaSudo { param($Argument, [switch]$TolerateBlocked)
                $script:calls.Add(($Argument -join ' ') + " tolerate=$TolerateBlocked")
                @{ ExitCode = 0; Output = @(); Blocked = $false } }
            $r = Set-HostBridgeDhcpIdentity -Confirm:$false
            $r.applied  | Should -BeFalse
            $r.verified | Should -BeTrue -Because 'already pinned is the desired end state, not a failure'
            $script:calls.Count | Should -Be 0
        }
    }

    It 'believes the profile, not the exit code' {
        # nmcli accepts a property it then stores differently often enough that
        # "returned 0" and "the profile now says mac" are separate claims. Only
        # the second one stops the host renumbering.
        InModuleScope -ModuleName Test.HostAddressBeacon {
            function Get-HostBridgeDhcpIdentity { param($BridgeName)
                @{ backend = 'networkmanager'; pinned = $false; detail = "still unpinned:$BridgeName"; remedy = 'r' } }
            function Invoke-YurunaSudo { param($Argument, [switch]$TolerateBlocked)
                @{ ExitCode = 0; Output = @($Argument.Count, $TolerateBlocked); Blocked = $false } }
            $r = Set-HostBridgeDhcpIdentity -Confirm:$false
            $r.applied  | Should -BeTrue
            $r.verified | Should -BeFalse -Because 'the read-back still says unpinned, so the claim is not earned'
        }
    }

    It 'reports a refused sudo instead of throwing into the cycle' {
        # A sudo refused once is refused all cycle. This is a health check, and
        # a health check that can abort a run is one operators stop running.
        InModuleScope -ModuleName Test.HostAddressBeacon {
            function Get-HostBridgeDhcpIdentity { param($BridgeName)
                @{ backend = 'networkmanager'; pinned = $false; detail = "unpinned:$BridgeName"; remedy = 'r' } }
            function Invoke-YurunaSudo { param($Argument, [switch]$TolerateBlocked)
                @{ ExitCode = 1; Output = @("blocked $($Argument[0]) tolerate=$TolerateBlocked"); Blocked = $true } }
            { Set-HostBridgeDhcpIdentity -Confirm:$false } | Should -Not -Throw
            $r = Set-HostBridgeDhcpIdentity -Confirm:$false
            $r.applied | Should -BeFalse
            $r.reason  | Should -Match 'sudo refused'
        }
    }

    It 'runs nothing under -WhatIf' {
        InModuleScope -ModuleName Test.HostAddressBeacon {
            $script:calls = [System.Collections.Generic.List[string]]::new()
            function Get-HostBridgeDhcpIdentity { param($BridgeName)
                @{ backend = 'networkmanager'; pinned = $false; detail = "unpinned:$BridgeName"; remedy = 'r' } }
            function Invoke-YurunaSudo { param($Argument, [switch]$TolerateBlocked)
                $script:calls.Add(($Argument -join ' ') + " tolerate=$TolerateBlocked")
                @{ ExitCode = 0; Output = @(); Blocked = $false } }
            $null = Set-HostBridgeDhcpIdentity -WhatIf
            $script:calls.Count | Should -Be 0
        }
    }
}

Describe 'the grant that lets the remedy run unattended' {

    BeforeAll {
        # framework/runner/modules/<this file> -> framework/runner/modules -> test -> repo root.
        $script:Root       = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSCommandPath)))
        $script:SudoersRaw = Get-Content -Raw -LiteralPath (Join-Path $script:Root 'framework/host/ubuntu.kvm/yuruna-bridge-pin.sudoers')
        $script:InstallSh  = Get-Content -Raw -LiteralPath (Join-Path $script:Root 'install/ubuntu.kvm.sh')
        $script:BeaconSrc  = Get-Content -Raw -LiteralPath (Join-Path $script:Root 'framework/runner/modules/Test.HostAddressBeacon.psm1')
    }

    It 'grants exactly the command the code runs, argument for argument' {
        # sudo matches the full argument vector. Reorder the properties in the
        # code, or add one, and the rule stops matching -- so the remedy silently
        # goes back to "sudo refused" on every host that had it working. Nothing
        # else in the system would notice; the check would keep reporting the
        # fault it can no longer fix.
        $call = [regex]::Match($script:BeaconSrc,
            "(?s)Invoke-YurunaSudo -Argument @\((.*?)\) -TolerateBlocked").Groups[1].Value
        $call | Should -Not -BeNullOrEmpty -Because 'the elevated call must be findable'
        $fromCode = (@([regex]::Matches($call, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value }) +
                     @('yuruna-br0')) -join ' '
        # $BridgeName is a variable in the source; splice the default in at the
        # position the sudoers rule spells out.
        $fromCode = ((@([regex]::Matches($call, "'([^']+)'|\`$BridgeName") |
            ForEach-Object { if ($_.Groups[1].Success) { $_.Groups[1].Value } else { 'yuruna-br0' } })) -join ' ')

        $ruleLine = @($script:SudoersRaw -split "`n" | Where-Object { $_ -match 'NOPASSWD:' })[0]
        $fromRule = ($ruleLine -replace '^.*NOPASSWD:\s*', '' -replace '^/usr/bin/', '').Trim()

        $fromRule | Should -Be $fromCode -Because 'the granted command line and the executed one are one contract'
    }

    It 'grants no wildcard' {
        # A trailing * on `connection modify yuruna-br0` would permit ipv4.method,
        # ipv4.addresses and connection.autoconnect -- enough to take the host off
        # the network permanently, from a rule installed to keep it on.
        $script:SudoersRaw -split "`n" |
            Where-Object { $_ -match 'NOPASSWD:' } |
            ForEach-Object { $_ | Should -Not -Match '\*' }
    }

    It 'is installed by the host install script, for hosts that do not exist yet' {
        # The grant cannot bootstrap itself: installing it needs the sudo it
        # provides. The elevated install is the one place it can happen without
        # asking the operator for a second privileged act, so a future host that
        # skipped this line would arrive with the same unfixable fault.
        $script:InstallSh | Should -Match 'yuruna-bridge-pin\.sudoers' -Because 'the installer must ship the grant'
        $script:InstallSh | Should -Match '/etc/sudoers\.d/yuruna-bridge-pin'
    }

    It 'validates the rule before installing it' {
        # A malformed drop-in breaks sudo for every command on the host,
        # including the ones needed to remove it. Order is the whole assertion.
        $fn = [regex]::Match($script:InstallSh, '(?s)install_bridge_pin_sudoers\(\) \{.*?\n\}').Value
        $fn | Should -Not -BeNullOrEmpty
        $checkAt   = $fn.IndexOf('visudo -cf')
        $installAt = $fn.IndexOf('install -m 0440')
        $checkAt   | Should -BeGreaterThan -1 -Because 'the generated file must be validated'
        $installAt | Should -BeGreaterThan $checkAt -Because 'validated BEFORE it is put in place, not after'
    }

    It 'substitutes the runner account rather than shipping one' {
        # The file names a reference account. A host whose runner is not that
        # account would install a rule that grants nothing and reads as if it
        # granted everything.
        $fn = [regex]::Match($script:InstallSh, '(?s)install_bridge_pin_sudoers\(\) \{.*?\n\}').Value
        $fn | Should -Match '\$USER' -Because 'the installed rule must name this host''s runner account'
    }
}
