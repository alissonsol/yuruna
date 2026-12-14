<#PSScriptInfo
.VERSION 2026.12.13
.GUID 4244dbae-a452-49ac-b6cb-0ab2d797bde7
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test service vm reboot pester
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
    Pester coverage for Test.ServiceVm.psm1: the roster, the port probe, and the
    restore sweep's behavior with and without a per-host VM contract loaded.
.DESCRIPTION
    The restore sweep's start path needs a real hypervisor, so what is asserted
    here is everything around it that a wrong answer would break silently: that
    the roster agrees with the Start-*ServiceVM.ps1 scripts it names, that a
    missing host driver degrades to a REPORTED no-op rather than an exception or
    a false clean bill, and that an absent VM is never treated as a failure --
    a standalone host legitimately runs no stash service.
#>

BeforeAll {
$here = Split-Path -Parent $PSCommandPath
$script:TestRoot = Split-Path -Parent $here
# The no-host-driver cases below assert what a caller sees when the driver
# failed to load, so "no driver resident" is a precondition this file has to
# establish rather than inherit. The suite shares one runspace and a host
# driver stays loaded once any file imports one, which would otherwise let the
# sweep find a contract and answer something other than no-host-driver.
Get-Module -Name 'Yuruna.Host' -All | Remove-Module -Force -ErrorAction SilentlyContinue
# A roster row names its start script, not a path to it: the service lifecycle
# scripts all live in test/service/, so the folder is the consumer's to supply
# (Invoke-PoolWorkerServiceTeardown composes the matching stop path the same
# way). Resolving it here keeps that convention asserted rather than assumed.
$script:ServiceDir = Join-Path $script:TestRoot 'service'
Import-Module (Join-Path $here 'Test.ServiceVm.psm1') -Force -DisableNameChecking

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking
Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.ServiceStartSource.psm1') -Force -DisableNameChecking

# A launcher's text, and for one that forwards to the shared extension-service
# start, what that start runs for its service as well: the launcher alone
# prints nothing the operator reads.
function Get-LauncherText {
    param([string]$Path)
    $text = Get-Content -Raw -LiteralPath $Path
    if ($text -match "'Start-ExtensionService\.ps1'") { $text += "`n" + (Get-YurunaServiceStartText -Path $Path) }
    $text
}

}

Describe 'Get-YurunaServiceVMRoster' {
    It 'lists the four service VMs' {
        $r = @(Get-YurunaServiceVMRoster)
        Assert-Equal 4 $r.Count
        foreach ($key in @('caching-proxy', 'stash', 'pool-control', 'download-agent')) {
            Assert-Equal 1 @($r | Where-Object { $_.Key -eq $key }).Count -Because "roster carries '$key'"
        }
    }
    It 'names a start script that exists for every entry' {
        # The roster is only useful if its StartScript is the real escalation
        # path; a typo here would surface as advice pointing at nothing.
        foreach ($svc in @(Get-YurunaServiceVMRoster)) {
            Assert-True (Test-Path -LiteralPath (Join-Path $script:ServiceDir $svc.StartScript)) "$($svc.StartScript) exists"
        }
    }
    It 'agrees with each start script''s own default VM name' {
        # The roster took over from three independent parameter defaults. If they
        # ever drift, the sweep starts a VM nobody else is looking for -- so the
        # agreement is asserted rather than assumed.
        foreach ($svc in @(Get-YurunaServiceVMRoster)) {
            $body = Get-Content -Raw -LiteralPath (Join-Path $script:ServiceDir $svc.StartScript)
            Assert-True ($body -match [regex]::Escape($svc.VMName)) "$($svc.StartScript) references '$($svc.VMName)'"
        }
    }
    It 'carries the port a CONSUMER connects to' {
        $byKey = @{}
        foreach ($svc in @(Get-YurunaServiceVMRoster)) { $byKey[$svc.Key] = $svc }
        Assert-Equal 3128 $byKey['caching-proxy'].HealthPort -Because 'squid, the port guests proxy through'
        Assert-Equal 80   $byKey['stash'].HealthPort         -Because '/healthz, the stash pre-flight gate'
        Assert-Equal 80   $byKey['pool-control'].HealthPort  -Because 'the pool-control UI/API'
        Assert-Equal 80   $byKey['download-agent'].HealthPort -Because '/healthz, the download-agent pre-flight gate'
    }
    It 'filters by key and tolerates an unknown one' {
        Assert-Equal 1 @(Get-YurunaServiceVMRoster -Key 'stash').Count
        Assert-Equal 2 @(Get-YurunaServiceVMRoster -Key @('stash', 'caching-proxy')).Count
        Assert-Equal 0 @(Get-YurunaServiceVMRoster -Key 'no-such-service').Count
        Assert-Equal 4 @(Get-YurunaServiceVMRoster -Key @()).Count -Because 'an empty filter means everything'
    }
}

Describe 'Test-YurunaServiceVMPort' {
    It 'is false for a blank address rather than throwing' {
        foreach ($bad in @('', '   ', $null)) { Assert-False (Test-YurunaServiceVMPort -Address $bad -Port 3128) }
    }
    It 'is false for a port nothing listens on, within the cap' {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $r = Test-YurunaServiceVMPort -Address '127.0.0.1' -Port 59996 -TimeoutMs 1000
        $sw.Stop()
        Assert-False $r 'closed port is not healthy'
        Assert-True ($sw.Elapsed.TotalSeconds -lt 10) "bounded ($([int]$sw.Elapsed.TotalSeconds)s)"
    }
    It 'is true for a port that IS listening' {
        # A real listener, so the success path is exercised rather than assumed
        # from the failure path.
        $listener = New-YurunaTestTcpListener
        try {
            $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
            Assert-True (Test-YurunaServiceVMPort -Address '127.0.0.1' -Port $port) 'live listener answers'
        } finally { $listener.Stop() }
    }
    It 'is false for an unroutable address rather than hanging' {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $r = Test-YurunaServiceVMPort -Address '192.0.2.1' -Port 3128 -TimeoutMs 800   # TEST-NET-1, RFC 5737
        $sw.Stop()
        Assert-False $r
        Assert-True ($sw.Elapsed.TotalSeconds -lt 10) "the cap held ($([int]$sw.Elapsed.TotalSeconds)s)"
    }
}

Describe 'Restore-YurunaServiceVM' {
    It 'reports a no-op when the per-host VM contract is not loaded' {
        # This suite runs without Initialize-YurunaHost, which is exactly the
        # state a caller hits when the driver failed to load. The sweep must SAY
        # it could not look -- reporting an empty result would read as "all
        # services healthy" on a host where nothing was checked at all.
        $r = @(Restore-YurunaServiceVM -Confirm:$false)
        Assert-Equal 4 $r.Count -Because 'one record per service even when nothing can be checked'
        foreach ($x in $r) {
            Assert-Equal 'no-host-driver' $x.Outcome
            Assert-False $x.Healthy 'unknown is never reported as healthy'
            Assert-True ([bool]$x.Message) 'carries a reason'
        }
    }
    It 'honors the key filter' {
        $r = @(Restore-YurunaServiceVM -Key 'stash' -Confirm:$false)
        Assert-Equal 1 $r.Count
        Assert-Equal 'stash' $r[0].Key
    }
    It 'says the state was never probed, and leaves the service unresolved, when there is no driver' {
        # The automatic repair trigger reads ProbeReason: a sweep that could
        # not look must neither count as fault evidence nor reset it.
        foreach ($x in @(Restore-YurunaServiceVM -Confirm:$false)) {
            Assert-Equal 'not-probed' $x.ProbeReason
            Assert-Equal 'state-unresolved' $x.Obligation
        }
    }
    It 'never throws, whatever the host looks like' {
        # The sweep runs at every cycle start; an exception here would take down
        # a cycle over a diagnostic.
        $threw = $false
        try { $null = @(Restore-YurunaServiceVM -Confirm:$false) } catch { $threw = $true }
        Assert-False $threw 'the sweep is best-effort by contract'
    }
}

Describe 'Write-YurunaServiceVMRestoreReport' {
    It 'is silent for services that were already running or absent' {
        # Silence on the healthy path is the point: this prints every cycle, and
        # a line per service would bury the cycle where something was restarted.
        $quiet = @(
            [pscustomobject]@{ Key='stash'; VMName='v'; DisplayName='stash service'; StateBefore='running'; Outcome='running'; Healthy=$true; Message='already running' }
            [pscustomobject]@{ Key='pool-control'; VMName='v2'; DisplayName='pool-control service'; StateBefore='absent'; Outcome='absent'; Healthy=$false; Message='not built on this host' }
        )
        $out = Write-YurunaServiceVMRestoreReport -Result $quiet -InformationAction Continue 3>&1 6>&1
        Assert-Equal 0 @($out).Count -Because 'nothing worth an operator''s attention'
    }
    It 'announces a service it actually recovered' {
        $started = @([pscustomobject]@{ Key='caching-proxy'; VMName='v'; DisplayName='caching-proxy service'; StateBefore='stopped'; Outcome='started'; Healthy=$true; Message='started; :3128 answering at 192.168.64.11' })
        $out = Write-YurunaServiceVMRestoreReport -Result $started -InformationAction Continue 6>&1
        Assert-True (@($out).Count -ge 1) 'a recovery is reported'
        Assert-True ("$out" -match 'recovered') 'says it recovered'
    }
    It 'warns about a service that would not start, and names its rebuild script' {
        $failed = @([pscustomobject]@{ Key='stash'; VMName='yuruna-stash-service'; DisplayName='stash service'; StateBefore='stopped'; Outcome='start-failed'; Healthy=$false; Message='boom' })
        $out = Write-YurunaServiceVMRestoreReport -Result $failed 3>&1
        Assert-True (@($out).Count -ge 1) 'a failure is reported'
        Assert-True ("$out" -match 'Start-StashServiceVM\.ps1') 'points at the escalation'
    }
    It 'tolerates an empty or null result set' {
        Assert-Equal 0 @(Write-YurunaServiceVMRestoreReport -Result @() 3>&1 6>&1).Count
        Assert-Equal 0 @(Write-YurunaServiceVMRestoreReport -Result $null 3>&1 6>&1).Count
    }
    It 'warns about a service whose state could not be confirmed, naming the probe reason' {
        # The reason is what tells a wedged hypervisor (timeout) from a denied
        # one (permission-denied); a warning without it sends the operator to
        # the wrong fix.
        Mock -ModuleName Test.ServiceVm Format-YurunaOperatorMessage { "$Key|$($Arguments['vmName'])|$($Arguments['reason'])" }
        $unknown = @([pscustomobject]@{ Key='stash'; VMName='yuruna-stash-service'; DisplayName='Stash service'; StateBefore='unknown'; Outcome='state-unknown'; Healthy=$false; Message='m'; ProbeReason='timeout' })
        $out = @(Write-YurunaServiceVMRestoreReport -Result $unknown 3>&1)
        Assert-Equal 1 $out.Count -Because 'one warning per unconfirmed service'
        Assert-Equal 'runner.service_restore_state_unknown|yuruna-stash-service|timeout' "$($out[0])"
    }
    It 'warns about a service whose operation lock could not be taken at all' {
        # Not another operation that will finish: the sweep fails the same way
        # every cycle until someone fixes the lock file or its directory.
        Mock -ModuleName Test.ServiceVm Format-YurunaOperatorMessage { "$Key|$(if ($Arguments) { $Arguments['vmName'] })|$(if ($Arguments) { $Arguments['message'] })" }
        $row = @([pscustomobject]@{ Key='stash'; VMName='yuruna-stash-service'; DisplayName='Stash service'; StateBefore='stopped'; Outcome='lock-unavailable'; Healthy=$false; Message='m'; ProbeReason='responsive' })
        $out = @(Write-YurunaServiceVMRestoreReport -Result $row 3>&1)
        Assert-Equal 1 $out.Count -Because 'one warning per service the sweep could not start'
        Assert-Equal 'runner.service_restore_lock_unavailable_report|yuruna-stash-service|m' "$($out[0])"
    }
    It 'stays silent at the default level for outcomes that need no operator action' {
        foreach ($outcome in @('intended-stopped', 'not-a-guest', 'operation-busy', 'operation-unowned', 'deadline-exhausted', 'stopped')) {
            $row = @([pscustomobject]@{ Key='stash'; VMName='v'; DisplayName='Stash service'; StateBefore='stopped'; Outcome=$outcome; Healthy=$false; Message='m'; ProbeReason='responsive' })
            Assert-Equal 0 @(Write-YurunaServiceVMRestoreReport -Result $row 3>&1 6>&1).Count -Because "'$outcome' is reported on the verbose stream only"
        }
    }
}

Describe 'the service-VM launchers are quiet by default' {

    It 'keeps default-level output to outcomes, not narration' {
        # An operator running one of these with no flags wants to know what is
        # being brought up, whether it worked, and where it landed. Everything
        # else -- image provenance, login hints, wait-budget explanations, the
        # watch-progress commands -- is diagnostic and belongs behind -Verbose.
        # These scripts had 60-178 default-level writes each; a genuine failure
        # scrolled past unread among them.
        $here     = Split-Path -Parent $PSCommandPath
        $repoRoot = Get-YurunaTestRepoRoot -SuiteDirectory $here
        $svcDir   = Join-Path $repoRoot 'test/service'
        $loud = [Collections.Generic.List[string]]::new()
        foreach ($s in (Get-ChildItem -LiteralPath $svcDir -File -Filter 'Start-*ServiceVM.ps1')) {
            $n = @([regex]::Matches((Get-LauncherText -Path $s.FullName),
                    '(?m)^\s*Write-(Output|Information)\b')).Count
            if ($n -gt 30) { $loud.Add("$($s.Name): $n default-level writes") }
        }
        Assert-NoFinding -Findings $loud -Because 'move narration to Write-Verbose; keep outcomes at the default level'
    }

    It 'still announces success and the address it landed on' {
        # The opposite failure, and the one a demotion sweep causes: a launcher
        # so quiet that a successful run prints nothing an operator can act on.
        $here     = Split-Path -Parent $PSCommandPath
        $repoRoot = Get-YurunaTestRepoRoot -SuiteDirectory $here
        $svcDir   = Join-Path $repoRoot 'test/service'
        foreach ($s in (Get-ChildItem -LiteralPath $svcDir -File -Filter 'Start-*ServiceVM.ps1')) {
            $text = Get-LauncherText -Path $s.FullName
            $outcome = [regex]::Matches($text, '(?m)^\s*Write-(Output|Information)[^\n]*(complete|READY|ADOPTED|is serving)')
            Assert-True ($outcome.Count -gt 0) "$($s.Name) reports no success outcome at the default level"
        }
    }

    It 'keeps the whole elevation refusal at the default level' {
        # A refusal is a failure, so its explanation stays loud. A sweep that
        # demotes only the bullet lines leaves "needs an elevated session to:"
        # followed by nothing.
        $here     = Split-Path -Parent $PSCommandPath
        $repoRoot = Get-YurunaTestRepoRoot -SuiteDirectory $here
        $svcDir   = Join-Path $repoRoot 'test/service'
        $quiet = [Collections.Generic.List[string]]::new()
        foreach ($s in (Get-ChildItem -LiteralPath $svcDir -File -Filter 'Start-*ServiceVM.ps1')) {
            $refusal = [regex]::Match((Get-LauncherText -Path $s.FullName),
                '(?ms)^[ \t]*# --- REGION: Elevation check\r?$.*?^[ \t]*exit\b')
            Assert-True $refusal.Success "$($s.Name) has no elevation refusal ending in exit"
            if ($refusal.Value -match '(?m)^\s*Write-Verbose\b') { $quiet.Add($s.Name) }
        }
        Assert-NoFinding -Findings $quiet -Because 'the elevation refusal explains itself without -Verbose'
    }
}
