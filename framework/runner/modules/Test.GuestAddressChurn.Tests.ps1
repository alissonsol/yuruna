<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42089573-8998-4e24-a068-6a573905dd7d
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test dhcp address churn readiness pester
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
    Pester coverage for the two guards against a guest whose address moves while
    it boots: the settle window in Wait-StableVMIP, and the re-resolving
    readiness wait in Wait-YurunaServiceVMEndpoint.
.DESCRIPTION
    A guest's DHCP client identity is derived from its machine-id by default, and
    cloud-init changes that mid-boot -- so the guest re-requests, the server sees
    a new client, and it lands on a different address two or three times in the
    first seconds. Both helpers exist to keep a host-side decision from being
    frozen against an address the guest abandoned; these tests drive that churn
    through the helpers' injected resolve/probe/ask hooks, so no VM, no DHCP
    server and no network are needed.

    Everything shared lives in BeforeAll, never at file scope: under Pester 5+ an
    It block cannot see file-scope functions or variables, so a fixture declared
    out there is missing at run time rather than merely stale.
    Run: Invoke-Pester -Path framework/runner/modules/Test.GuestAddressChurn.Tests.ps1
#>

BeforeAll {
    $repo = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSCommandPath)))
    Import-Module (Join-Path $repo 'framework/host/modules/Yuruna.HostProvision.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $repo 'framework/runner/modules/Test.VMUtility.psm1') -Force -DisableNameChecking

    Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

    # A resolver that hands back a scripted sequence, one answer per call, then
    # repeats the last one forever. That is the shape of the real fault: several
    # addresses in quick succession, then stability.
    function Get-SequenceResolver {
        param([string[]]$Answer)
        $state = [pscustomobject]@{ Index = 0; Calls = 0; Answers = $Answer }
        $sb = {
            $state.Calls++
            $i = [Math]::Min($state.Index, $state.Answers.Count - 1)
            $state.Index++
            return $state.Answers[$i]
        }.GetNewClosure()
        return [pscustomobject]@{ Script = $sb; State = $state }
    }
}

Describe 'Wait-StableVMIP settle window' {

    It 'returns the address the guest SETTLED on, not the first one it was seen at' {
        # .13 -> .14 -> .15 is the observed churn: two re-requests under changed
        # client identities before the guest keeps an address.
        $r = Get-SequenceResolver -Answer @('192.168.64.13', '192.168.64.14', '192.168.64.15')
        $got = Wait-StableVMIP -VMName 'guest' -TimeoutSeconds 30 -PollSeconds 1 -StableForSeconds 3 -ResolveVMIP $r.Script
        Assert-StringEqual -Expected '192.168.64.15' -Actual $got -Because 'the first answer is the one the guest abandons; the settle window exists to outlast that.'
    }

    It 'returns promptly when the address never moves' {
        $r = Get-SequenceResolver -Answer @('10.0.0.5')
        $start = Get-Date
        $got = Wait-StableVMIP -VMName 'guest' -TimeoutSeconds 30 -PollSeconds 1 -StableForSeconds 2 -ResolveVMIP $r.Script
        $elapsed = ((Get-Date) - $start).TotalSeconds
        Assert-StringEqual -Expected '10.0.0.5' -Actual $got
        Assert-True ($elapsed -lt 10) 'a stable address must cost one settle window, not the whole timeout.'
    }

    It 'keeps the current candidate when a poll momentarily returns nothing' {
        # The lease file being rewritten under the reader is not evidence the
        # guest moved; an empty answer must not restart the window or, worse,
        # replace a good address with nothing.
        $r = Get-SequenceResolver -Answer @('10.0.0.5', '', '', '10.0.0.5')
        $got = Wait-StableVMIP -VMName 'guest' -TimeoutSeconds 30 -PollSeconds 1 -StableForSeconds 3 -ResolveVMIP $r.Script
        Assert-StringEqual -Expected '10.0.0.5' -Actual $got
    }

    It 'honors StableForSeconds 0 as the first-answer behavior' {
        $r = Get-SequenceResolver -Answer @('10.0.0.5', '10.0.0.9')
        $got = Wait-StableVMIP -VMName 'guest' -TimeoutSeconds 30 -PollSeconds 1 -StableForSeconds 0 -ResolveVMIP $r.Script
        Assert-StringEqual -Expected '10.0.0.5' -Actual $got -Because 'a caller that re-resolves on its own must be able to waive the wait.'
        Assert-StringEqual -Expected 1 -Actual $r.State.Calls -Because 'waiving the window must not cost extra resolver calls.'
    }

    It 'still returns nothing when no address ever appears' {
        $r = Get-SequenceResolver -Answer @('')
        $got = Wait-StableVMIP -VMName 'guest' -TimeoutSeconds 3 -PollSeconds 1 -ResolveVMIP $r.Script
        Assert-True ([string]::IsNullOrEmpty([string]$got)) 'no address is still no address.'
    }
}

Describe 'Wait progress line' {

    It 'rewrites one line in place rather than scrolling, on a terminal' {
        $out = [System.IO.StringWriter]::new()
        $saved = [Console]::Out
        try {
            [Console]::SetOut($out)
            Write-YurunaWaitProgress -Message '00m03s / 45m  building' -Mode inplace
            Write-YurunaWaitProgress -Message '00m06s / 45m  building' -Mode inplace
            Write-YurunaWaitProgress -Message '00m09s / 45m  building' -Mode inplace
            Close-YurunaWaitProgress
        } finally { [Console]::SetOut($saved) }
        $text = $out.ToString()
        Assert-True ($text -notmatch "`n") 'an in-place line must never emit a newline -- that is what makes it scroll.'
        Assert-True ([regex]::Matches($text, "`r").Count -ge 3) 'every frame rewinds to column zero.'
        Assert-True ($text -match '00m09s') 'the latest frame must be present.'
        Assert-True ($text.EndsWith("`r")) 'the erase must leave the cursor at column zero so the caller''s verdict starts on a clean row.'
    }

    It 'pads a shorter frame so no tail of the previous one survives' {
        $out = [System.IO.StringWriter]::new()
        $saved = [Console]::Out
        try {
            [Console]::SetOut($out)
            Write-YurunaWaitProgress -Message 'a very long build step indeed' -Mode inplace
            Write-YurunaWaitProgress -Message 'short' -Mode inplace
        } finally { [Console]::SetOut($saved); Close-YurunaWaitProgress }
        $frames = $out.ToString() -split "`r" | Where-Object { $_ }
        Assert-True ($frames[-1].Length -ge $frames[0].Length) 'the shorter frame must be padded to at least the previous width.'
        Assert-True ($frames[-1] -notmatch 'indeed') 'no remnant of the longer frame may remain.'
    }

    It 'keeps every frame inside the window, so a long step cannot wrap and leave rows behind' {
        Mock -ModuleName Test.VMUtility Get-YurunaWaitProgressWidth { 24 }
        $out = [System.IO.StringWriter]::new()
        $saved = [Console]::Out
        try {
            [Console]::SetOut($out)
            Write-YurunaWaitProgress -Message ('x' * 60) -Mode inplace
            Write-YurunaWaitProgress -Message 'short' -Mode inplace
            Close-YurunaWaitProgress
        } finally { [Console]::SetOut($saved) }
        $writes = @($out.ToString() -split "`r" | Where-Object { $_ })
        Assert-StringEqual -Expected '23,23,10' -Actual (($writes | ForEach-Object Length) -join ',') -Because 'the last column stays free, and the erase covers the frame it replaces'
        Assert-True ($writes[0] -match 'x{19}$') "the long frame is cut, not dropped: $($writes[0])"
    }

    It 'counts a wide character as two columns and draws a control character as a space' {
        Mock -ModuleName Test.VMUtility Get-YurunaWaitProgressWidth { 24 }
        $out = [System.IO.StringWriter]::new()
        $saved = [Console]::Out
        try {
            [Console]::SetOut($out)
            Write-YurunaWaitProgress -Message ([string]([char]0x4ED8) * 30) -Mode inplace
            Write-YurunaWaitProgress -Message "a`tb" -Mode inplace
            Close-YurunaWaitProgress
        } finally { [Console]::SetOut($saved) }
        $writes = @($out.ToString() -split "`r" | Where-Object { $_ })
        # Nine wide characters fill 18 of the 19 columns after the spinner; a
        # tenth would pass the last free column.
        Assert-True ($writes[0] -cmatch "^  [-\\|/] $([char]0x4ED8){9}$") 'the frame is cut at a column, not at a character count'
        Assert-True ($writes[1] -cmatch '^  [-\\|/] a b +$') 'a tab would move the cursor past the erase'
        Assert-Equal -Expected 22 -Actual $writes[1].Length -Because 'the shorter frame is padded to the 22 columns of the wide one, not to its 13 characters'
    }

    It 'falls back to whole lines when output is redirected, throttled to avoid flooding a log' {
        # The installer drains a child's stdout into a file. Carriage returns
        # there produce one unreadable mega-line, and an unthrottled line per
        # poll produces hundreds of identical entries.
        $emitted = [System.Collections.Generic.List[string]]::new()
        $saved = $InformationPreference
        try {
            $InformationPreference = 'Continue'
            Write-YurunaWaitProgress -Message 'same text' -Mode lines -RedirectedEverySeconds 300 6>&1 |
                ForEach-Object { $emitted.Add("$_") }
            Write-YurunaWaitProgress -Message 'same text' -Mode lines -RedirectedEverySeconds 300 6>&1 |
                ForEach-Object { $emitted.Add("$_") }
            Write-YurunaWaitProgress -Message 'changed text' -Mode lines -RedirectedEverySeconds 300 6>&1 |
                ForEach-Object { $emitted.Add("$_") }
        } finally { $InformationPreference = $saved }
        Assert-StringEqual -Expected 2 -Actual $emitted.Count -Because 'the repeat is suppressed; only a CHANGE earns a new line.'
        Assert-True ($emitted[0] -match 'same text')
        Assert-True ($emitted[1] -match 'changed text')
    }

    It 'reports in-place as unsupported when the caller is marked non-interactive' {
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_NONINTERACTIVE'
        try {
            $env:YURUNA_NONINTERACTIVE = '1'
            Assert-True (-not (Test-YurunaProgressLineSupported)) 'an installer collecting our output must get lines, not carriage returns.'
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
    }
}

Describe 'Wait-YurunaServiceVMEndpoint follows a moving guest' {

    It 'probes the CURRENT address on every poll, not the one it started with' {
        # The whole failure in one case: the caller hands over the address the
        # guest already left, the guest answers somewhere else, and the wait has
        # to find it rather than time out against the dead one.
        $probed = [System.Collections.Generic.List[string]]::new()
        $moved  = [System.Collections.Generic.List[string]]::new()
        $result = Wait-YurunaServiceVMEndpoint -VMName 'guest' -Port 80 -TimeoutSeconds 20 `
            -Address '192.168.64.13' -PollSeconds 1 `
            -ResolveAddress { '192.168.64.15' } `
            -TestPortOpen { param($a) $probed.Add($a); $a -eq '192.168.64.15' } `
            -OnAddressChanged { param($a) $moved.Add($a) }

        Assert-True $result.Ready 'the daemon answers at the address the guest moved to.'
        Assert-StringEqual -Expected '192.168.64.15' -Actual $result.Address
        Assert-StringEqual -Expected 1 -Actual $result.AddressChanges
        Assert-True (-not $probed.Contains('192.168.64.13')) 'the stale address must never be probed once a newer one resolves.'
        Assert-StringEqual -Expected '192.168.64.15' -Actual ($moved -join ',') -Because 'the caller must be told, so it can re-point a forwarder still dialing the old address.'
    }

    It 'reports Unreachable (not merely not-ready) when the daemon is up but the host cannot reach it' {
        # The service IS running; only this host's path to it is broken. The
        # caller turns that into a degraded success, so a bring-up is not failed
        # over a local networking gap the daemon is not responsible for.
        $result = Wait-YurunaServiceVMEndpoint -VMName 'guest' -Port 80 -TimeoutSeconds 20 `
            -Address '10.0.0.5' -GuestKey 'guest.x' -User 'x-admin' `
            -InGuestCheckAfterSeconds 0 -PollSeconds 1 `
            -ResolveAddress { '10.0.0.5' } `
            -TestPortOpen { $false } `
            -InvokeInGuest { @{ success = $true; exitCode = 0; output = 'YURUNA_LISTENING' } }

        Assert-True (-not $result.Ready) 'the host could not open the socket, so Ready stays false.'
        Assert-True $result.Unreachable 'the guest confirmed the daemon is bound.'
        Assert-True $result.ListeningInGuest
    }

    It 'keeps waiting while the daemon is still building in-guest' {
        $result = Wait-YurunaServiceVMEndpoint -VMName 'guest' -Port 80 -TimeoutSeconds 5 `
            -Address '10.0.0.5' -GuestKey 'guest.x' -User 'x-admin' `
            -InGuestCheckAfterSeconds 0 -PollSeconds 1 `
            -ResolveAddress { '10.0.0.5' } `
            -TestPortOpen { $false } `
            -InvokeInGuest { @{ success = $true; exitCode = 0; output = 'YURUNA_NOT_LISTENING' } }

        Assert-True (-not $result.Ready)
        Assert-True (-not $result.Unreachable) 'a daemon that has not bound yet is NOT an unreachable-address fault -- calling it one ends the wait that was about to succeed.'
    }

    It 'adopts the address SSH reached rather than calling the guest unreachable' {
        # The exact misdiagnosis this function replaces: the port probe is stuck
        # on a stale address while SSH is talking to the guest at its real one.
        # That is a stale probe target, not a broken path, and the fix is to
        # follow SSH -- not to declare the bring-up failed.
        $probed = [System.Collections.Generic.List[string]]::new()
        $result = Wait-YurunaServiceVMEndpoint -VMName 'guest' -Port 80 -TimeoutSeconds 20 `
            -Address '192.168.64.13' -GuestKey 'guest.x' -User 'x-admin' `
            -InGuestCheckAfterSeconds 0 -PollSeconds 1 `
            -ResolveAddress { if ($probed.Count -ge 1) { '192.168.64.15' } else { '192.168.64.13' } } `
            -TestPortOpen { param($a) $probed.Add($a); $a -eq '192.168.64.15' } `
            -InvokeInGuest { @{ success = $true; exitCode = 0; output = 'YURUNA_LISTENING' } }

        Assert-True $result.Ready 'following SSH to the live address is what makes the probe succeed.'
        Assert-True (-not $result.Unreachable) 'a stale probe target must never be reported as an unreachable service.'
        Assert-StringEqual -Expected '192.168.64.15' -Actual $result.Address
    }

    It 'extends the budget while cloud-init reports the guest is still building' {
        # The observed failure: a 15-minute budget against a ~30-minute first
        # build. The guest was progressing the whole time and said so; the wait
        # has to believe it rather than a constant chosen on another host.
        $result = Wait-YurunaServiceVMEndpoint -VMName 'guest' -Port 80 -TimeoutSeconds 4 `
            -MaxTimeoutSeconds 12 -Address '10.0.0.5' -GuestKey 'guest.x' -User 'x-admin' `
            -InGuestCheckAfterSeconds 0 -InGuestCheckEverySeconds 1 -PollSeconds 1 `
            -ResolveAddress { '10.0.0.5' } `
            -TestPortOpen { $false } `
            -InvokeInGuest { @{ success = $true; exitCode = 0; output = "YURUNA_NOT_LISTENING`nYURUNA_CLOUDINIT=running`nYURUNA_PROGRESS=Setting up golang-1.26-go" } }

        Assert-True ($result.ExtendedSeconds -gt 0) 'a guest that says it is still working must buy more time.'
        Assert-True ($result.WaitedSeconds -gt 4) 'the wait must actually outlast the original budget.'
        Assert-True ($result.WaitedSeconds -le 20) 'and must still stop at the cap rather than running forever.'
        Assert-True $result.StillBuilding 'hitting the cap while building is its own verdict, not a failure.'
        Assert-StringEqual -Expected 'running' -Actual $result.CloudInitStatus
        Assert-StringEqual -Expected 'Setting up golang-1.26-go' -Actual $result.LastProgress -Because 'the last build step is what makes a long wait legible.'
    }

    It 'does NOT extend once cloud-init is done -- a missing daemon is then a real failure' {
        $result = Wait-YurunaServiceVMEndpoint -VMName 'guest' -Port 80 -TimeoutSeconds 4 `
            -MaxTimeoutSeconds 60 -Address '10.0.0.5' -GuestKey 'guest.x' -User 'x-admin' `
            -InGuestCheckAfterSeconds 0 -InGuestCheckEverySeconds 1 -PollSeconds 1 `
            -ResolveAddress { '10.0.0.5' } `
            -TestPortOpen { $false } `
            -InvokeInGuest { @{ success = $true; exitCode = 0; output = "YURUNA_NOT_LISTENING`nYURUNA_CLOUDINIT=done`nYURUNA_PROGRESS=Cloud-init finished" } }

        Assert-StringEqual -Expected 0 -Actual $result.ExtendedSeconds -Because 'the build is over; waiting longer cannot help and would only hide the fault.'
        Assert-True (-not $result.StillBuilding)
        Assert-True ($result.WaitedSeconds -le 10) 'it must stop at the original budget.'
    }

    It 'routes guest address changes and build steps for <Case>' -ForEach @(
        @{ Case = 'in-place progress'; Mode = 'inplace'; Trace = $false; Printed = $false }
        @{ Case = 'explicit progress lines'; Mode = 'lines'; Trace = $false; Printed = $true }
        @{ Case = 'normal redirected output'; Mode = 'auto'; Trace = $false; Printed = $false }
        @{ Case = 'verbose redirected output'; Mode = 'auto'; Trace = $true; Printed = $false }
    ) {
        Mock -ModuleName Test.VMUtility Test-YurunaProgressLineSupported { $false }
        $out = [System.IO.StringWriter]::new()
        $saved = [Console]::Out
        try {
            [Console]::SetOut($out)
            $record = @(Wait-YurunaServiceVMEndpoint -VMName 'guest' -Port 80 -TimeoutSeconds 2 `
                -Address '10.0.0.4' -GuestKey 'guest.x' -User 'x-admin' -ProgressLabel 'starting guest' -ProgressMode $Mode -Verbose:$Trace `
                -InGuestCheckAfterSeconds 0 -InGuestCheckEverySeconds 1 -PollSeconds 1 `
                -ResolveAddress { '10.0.0.5' } `
                -TestPortOpen { $false } `
                -InvokeInGuest { @{ success = $true; exitCode = 0; output = "YURUNA_NOT_LISTENING`nYURUNA_CLOUDINIT=done`nYURUNA_PROGRESS=Setting up golang-1.26-go" } } 4>&1 6>&1)
        } finally { Close-YurunaWaitProgress; [Console]::SetOut($saved) }
        $result = $record | Where-Object { $_ -isnot [Management.Automation.InformationRecord] } | Select-Object -Last 1
        $shown = @($record | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData })
        $verbose = @($record | Where-Object { $_ -is [Management.Automation.VerboseRecord] } | ForEach-Object { $_.Message })
        Assert-StringEqual -Expected 'Setting up golang-1.26-go' -Actual $result.LastProgress
        Assert-Equal -Expected $Printed -Actual ($shown -contains '  [guest] cloud-init: done -- Setting up golang-1.26-go')
        Assert-Equal -Expected $Printed -Actual ([bool]($shown -match "^  'guest' moved from 10\.0\.0\.4 to 10\.0\.0\.5 "))
        Assert-Equal -Expected $Printed -Actual ([bool]($shown -match 'starting guest'))
        Assert-Equal -Expected $Trace -Actual ([bool]($verbose -match '\[guest\] cloud-init: done -- Setting up golang-1.26-go'))
        Assert-Equal -Expected $Trace -Actual ([bool]($verbose -match 'starting guest'))
    }

    It 'retires the live line before an address callback and before a verbose note writes a line of its own' {
        $script:Sequence = [Collections.Generic.List[string]]::new()
        $script:Resolves = 0
        Mock -ModuleName Test.VMUtility Write-YurunaWaitProgress { $script:Sequence.Add('frame') }
        Mock -ModuleName Test.VMUtility Close-YurunaWaitProgress { $script:Sequence.Add('close') }
        $null = Wait-YurunaServiceVMEndpoint -VMName 'guest' -Port 80 -TimeoutSeconds 3 -MaxTimeoutSeconds 6 `
            -Address '10.0.0.4' -GuestKey 'guest.x' -User 'x-admin' -ProgressLabel 'starting guest' -ProgressMode inplace `
            -InGuestCheckAfterSeconds 0 -InGuestCheckEverySeconds 1 -PollSeconds 1 -Verbose `
            -ResolveAddress { $script:Resolves++; if ($script:Resolves -lt 3) { '10.0.0.4' } else { '10.0.0.5' } } `
            -TestPortOpen { $false } -OnAddressChanged { $script:Sequence.Add('callback') } `
            -InvokeInGuest { @{ success = $true; exitCode = 0; output = "YURUNA_NOT_LISTENING`nYURUNA_CLOUDINIT=running`nYURUNA_PROGRESS=same step" } } 4>&1 |
            ForEach-Object { if ($_ -is [Management.Automation.VerboseRecord] -and $_.Message -match 'extended to') { $script:Sequence.Add('extended') } }
        $sequence = $script:Sequence -join ','
        Assert-True ($sequence -match 'callback') "the address moved: $sequence"
        Assert-True ($sequence -match 'extended') "cloud-init was still running: $sequence"
        foreach ($writer in 'callback', 'extended') {
            Assert-True ($sequence -notmatch "frame,$writer") "a $writer must not land on the open line: $sequence"
        }
    }

    It 'never dials the VM name that address resolution falls back to' {
        # Get-GuestAddress returns the VM NAME when it can discover no address --
        # documented and useful for ssh, useless as a probe target.
        $probed = [System.Collections.Generic.List[string]]::new()
        $result = Wait-YurunaServiceVMEndpoint -VMName 'yuruna-stash-service' -Port 80 `
            -TimeoutSeconds 4 -Address '' -PollSeconds 1 `
            -ResolveAddress { param($n) $n } `
            -TestPortOpen { param($a) $probed.Add($a); $false }

        Assert-True (-not $probed.Contains('yuruna-stash-service')) 'the name fallback must be discarded, not dialed.'
        Assert-True (-not $result.Ready)
    }
}
