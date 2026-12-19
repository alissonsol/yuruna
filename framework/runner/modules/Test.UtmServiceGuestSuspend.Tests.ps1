<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4219b525-eda6-4092-a1ab-0224926173fe
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test macos utm suspend service vm pester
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
    Coverage for the guards that keep UTM from leaving the service VMs
    suspended: the KeepRunningAfterLastWindowClosed knob, Rename-YurunaVM's
    capture-and-resume around its UTM quit, and the installer's
    quit gate.
.DESCRIPTION
    UTM saves the state of every running VM as it terminates -- a VM that
    was `started` comes back `suspended`, and nothing resumes it. For the
    service VMs (caching proxy, stash, pool control) that is an outage:
    guests take their packages through the proxy, the build uploads to the
    stash, and the pool control service serves the configuration store, so every consumer
    fails for as long as one sits suspended. Two things get UTM quit --
    an operator closing the last window, and the framework doing it on
    purpose to edit UTM's Registry plist -- and each needs its own guard.

    Structural (AST/text) assertions: the code under test drives UTM and
    utmctl, so executing it would need a real app and real VMs. What is
    pinned here is the ordering and the pairing that make the guards work
    -- a capture that happens after the quit reads an empty set, and a
    knob applied without a matching capture entry is never restored.

    Throw-based assertions so the file runs under Pester 5+. No macOS needed: every case reads source text.
    Run: pwsh -NoProfile -File framework/runner/modules/Test.UtmServiceGuestSuspend.Tests.ps1
#>

BeforeAll {
Import-Module (Join-Path $PSScriptRoot 'Test.CatalogSource.psm1') -DisableNameChecking
$here = Split-Path -Parent $PSCommandPath
$SuspendRepoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $here))

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

function Get-FunctionBody {
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$Path, [string]$Name)
    $text = Get-YurunaTestSourceText -Path $Path
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$null)
    $fn = @($ast.FindAll({ param($n)
        $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $n.Name -eq $Name }, $true))
    if ($fn.Count -ne 1) { throw "Expected exactly one definition of '$Name' in $Path, found $($fn.Count)." }
    return $fn[0].Extent.Text
}

$script:SuspendHostModule  = Join-Path $SuspendRepoRoot 'framework/host/macos.utm/modules/Yuruna.Host.psm1'
$script:SuspendMacCondition = Join-Path $SuspendRepoRoot 'framework/runner/modules/Test.HostCondition.Mac.psm1'
$script:SuspendStateModule = Join-Path $SuspendRepoRoot 'framework/runner/modules/Test.HostAutomationState.psm1'
$script:SuspendDisableScript = Join-Path $SuspendRepoRoot 'framework/host/macos.utm/Disable-TestAutomation.ps1'
$script:SuspendInstaller   = Join-Path $SuspendRepoRoot 'install/macos.utm.sh'
$script:SuspendConfigReport = Join-Path $SuspendRepoRoot 'operate/Test-RunnerConfig.ps1'

}

Describe 'Rename-YurunaVM does not leave the service VMs suspended' {

    It 'captures the running service VMs BEFORE it quits UTM' {
        # utmctl can only answer while UTM is up. A capture moved below the
        # quit reads an empty set, the resume loop then has nothing to do,
        # and the services stay suspended. The inventory record distinguishes
        # a failed listing from an empty one before anything is quit.
        $body = Get-FunctionBody -Path $script:SuspendHostModule -Name 'Rename-YurunaVM'
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($body, [ref]$null, [ref]$null)
        $commands = {
            param($name)
            $wanted = $name
            @($ast.FindAll({ param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and
                $node.GetCommandName() -eq $wanted }.GetNewClosure(), $true))
        }
        $capture = @(& $commands 'Get-UtmRunningVMInventory')
        $quit = @(& $commands 'Stop-UtmApplication')
        Assert-True ($capture.Count -eq 1) "the running set is captured once (found $($capture.Count))"
        Assert-True ($quit.Count -eq 1) "UTM is quit once (found $($quit.Count))"
        $captureAt = $capture[0].Extent.StartOffset
        $quitAt = $quit[0].Extent.StartOffset
        Assert-True ($captureAt -lt $quitAt) 'and the capture happens while UTM can still answer'
        $refuseAt = $body.IndexOf('host.rename_vm_inventory_unavailable')
        Assert-True ($refuseAt -gt $captureAt -and $refuseAt -lt $quitAt) 'a listing that could not be read refuses before the quit'
    }

    It 'narrows the capture to the service VMs' {
        # Resuming everything that happened to be running would restart test
        # guests the cycle is in the middle of tearing down.
        $body = Get-FunctionBody -Path $script:SuspendHostModule -Name 'Rename-YurunaVM'
        Assert-True ($body -match 'Get-YurunaServiceVMName') 'the canonical service-VM list is the filter'
        Assert-True ($body -match 'Test-YurunaSyzygyServiceVMName') 'address-named Syzygy service VMs are also resumed'
    }

    It 'resumes on every path that relaunches UTM, exactly once, after a confirmed relaunch' {
        # The early returns are the ones that matter: a rename that fails
        # half way still quit UTM, so bailing out without a resume leaves
        # the host worse off than not having tried. One relaunch and one
        # resume, both in the finally of the one try that begins after the
        # quit, cover every exit after the quit and none before it; the
        # resume sits behind a confirmed relaunch.
        $text = Get-YurunaTestSourceText -Path $script:SuspendHostModule
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$null)
        $fn = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Rename-YurunaVM' }, $true))[0]
        $calls = {
            param($name)
            $wanted = $name
            @($fn.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq $wanted }.GetNewClosure(), $true))
        }
        $stop = @(& $calls 'Stop-UtmApplication')
        $start = @(& $calls 'Start-UtmApplication')
        $resume = @(& $calls 'Resume-YurunaServiceVM')
        Assert-True ($stop.Count -eq 1) 'one quit'
        Assert-True ($start.Count -eq 1) "one relaunch (found $($start.Count))"
        Assert-True ($resume.Count -eq 1) "one resume (found $($resume.Count))"
        $tries = @($fn.FindAll({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] -and $n.Finally }, $true))
        Assert-True ($tries.Count -eq 1) 'one try/finally'
        $finally = $tries[0].Finally
        Assert-True ($tries[0].Extent.StartOffset -gt $stop[0].Extent.EndOffset) 'the try begins after the quit, so pre-quit refusals relaunch nothing'
        foreach ($site in @($start[0], $resume[0])) {
            Assert-True ($site.Extent.StartOffset -ge $finally.Extent.StartOffset -and $site.Extent.EndOffset -le $finally.Extent.EndOffset) "$($site.GetCommandName()) runs in the finally"
        }
        $guard = $resume[0].Parent
        while ($guard -and $guard -isnot [System.Management.Automation.Language.IfStatementAst]) { $guard = $guard.Parent }
        Assert-True ($guard -and $guard.Clauses[0].Item1.Extent.Text -match '\$relaunch\.Started') 'the resume follows only a confirmed relaunch'
        Assert-True (@($finally.FindAll({ param($n) $n -is [System.Management.Automation.Language.ReturnStatementAst] }, $true)).Count -eq 0) 'no return inside the finally'
    }

    It 'quits and relaunches through the UTM primitives' {
        # The quit literal and the launch vector live in one place each, so
        # the rename and the repair restart share one reviewed sequence.
        $stopBody  = Get-FunctionBody -Path $script:SuspendHostModule -Name 'Stop-UtmApplication'
        $startBody = Get-FunctionBody -Path $script:SuspendHostModule -Name 'Start-UtmApplication'
        Assert-True ($stopBody.Contains('''tell application "UTM" to quit''')) 'the stop primitive sends the quit request'
        Assert-True ($startBody.Contains("'-a', 'UTM'")) 'the start primitive launches UTM by name'
        $rename = Get-FunctionBody -Path $script:SuspendHostModule -Name 'Rename-YurunaVM'
        Assert-True ($rename -notmatch 'to quit') 'Rename-YurunaVM carries no quit of its own'
        Assert-True ($rename -notmatch 'open -a UTM') 'nor a launch of its own'
        Assert-True ($rename -notmatch 'pkill') 'nor an unscoped kill'
    }

    It 'resumes even when the rename itself did not surface' {
        # Reporting the rename failure is not worth trading for several
        # suspended services, so the resume cannot sit behind the success
        # return.
        $body = Get-FunctionBody -Path $script:SuspendHostModule -Name 'Rename-YurunaVM'
        $lastResumeAt = $body.LastIndexOf('Resume-YurunaServiceVM')
        $ast = [Management.Automation.Language.Parser]::ParseInput($body, [ref]$null, [ref]$null)
        # Only the warnings built from the long-standing catalog keys are read
        # back as English; the timeout warning is one of them.
        $warnings = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Write-Warning' -and $node.Extent.Text -match "-Key 'host\.operator_" }, $true))
        $warning = @($warnings | Where-Object { ((Get-CatalogSourceMessage -Source $_.Extent.Text) -join "`n") -match 'UTM relaunch did not surface' })
        $warnAt = if ($warning.Count -eq 1) { $warning[0].Extent.StartOffset } else { -1 }
        Assert-True ($lastResumeAt -ge 0 -and $warnAt -ge 0) 'both the resume and the timeout warning exist'
        Assert-True ($lastResumeAt -lt $warnAt) 'the resume runs before the timeout is reported'
    }

    It 'Resume-YurunaServiceVM waits for re-registration before starting' {
        # UTM ingests its library asynchronously after launch. utmctl answers
        # "not found" until that finishes and the start is silently dropped,
        # which reads as a resume that worked. The wait now uses a shared
        # boot-relative deadline (New-YurunaDeadline and
        # Test-YurunaDeadlineExpired) rather than a per-call (Get-Date).AddSeconds wall clock, so
        # the same budget can be threaded into Start-UtmVMWithRetry
        # instead of being spent twice.
        $body = Get-FunctionBody -Path $script:SuspendHostModule -Name 'Resume-YurunaServiceVM'
        $registerAt = $body.IndexOf("Test-YurunaDeadlineExpired")
        $startAt    = $body.IndexOf('Start-UtmVMWithRetry -VMName')
        Assert-True ($registerAt -ge 0 -and $startAt -ge 0) 'both the registration wait and the start exist'
        Assert-True ($registerAt -lt $startAt) 'registration is confirmed before the start'
        Assert-True ($body -match 'New-YurunaDeadline') 'the wait is a shared monotonic deadline, not a wall-clock literal'
        Assert-True ($body -notmatch '\(Get-Date\)\.AddSeconds') 'the obsolete wall-clock literal is actually gone, not just supplemented'
    }

    It 'Resume-YurunaServiceVM gates both watchdog calls on -NoDialogWatchdog' {
        # A caller that must not auto-click dialogs passes the switch; a
        # watchdog started or stopped anyway would break that promise.
        $body = Get-FunctionBody -Path $script:SuspendHostModule -Name 'Resume-YurunaServiceVM'
        Assert-True ($body -match '\[switch\]\$NoDialogWatchdog') 'the switch exists'
        Assert-True ($body -match 'if \(-not \$NoDialogWatchdog\) \{ Start-UtmDialogWatchdog \}') 'the start is gated'
        Assert-True ($body -match 'if \(-not \$NoDialogWatchdog\) \{ Stop-UtmDialogWatchdog \}') 'the stop is gated'
    }

    It 'Resume-YurunaServiceVM reports a service that did not come back' {
        # A silent failure here is the whole outage again, one layer down.
        $body = Get-FunctionBody -Path $script:SuspendHostModule -Name 'Resume-YurunaServiceVM'
        Assert-True ($body -match 'Write-Warning') 'a service that will not resume is surfaced'
        $ast = [Management.Automation.Language.Parser]::ParseInput($body, [ref]$null, [ref]$null)
        $warnings = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Write-Warning' -and $node.Extent.Text -match "-Key 'host\.operator_" }, $true))
        $messages = @($warnings | ForEach-Object { Get-CatalogSourceMessage -Source $_.Extent.Text })
        Assert-True (($messages -join "`n") -match 'utmctl start') 'the warning carries the manual recovery command'
    }
}

Describe 'UTM is configured to outlive its last window' {

    It 'the apply path writes KeepRunningAfterLastWindowClosed' {
        $text = Get-Content -Raw -LiteralPath $script:SuspendMacCondition
        Assert-True ($text -match "KeepRunningAfterLastWindowClosed'\)\s*-WriteType\s*'-bool'\s*-WriteValue\s*'YES'") `
            'Set-MacHostConditionSet turns the knob on'
    }

    It 'the precheck fails a host where it is off' {
        # Without the gate the setting silently drifts back -- a UTM
        # reinstall or a fresh account starts from the default.
        $probe = Get-FunctionBody -Path $script:SuspendMacCondition -Name 'Get-MacUtmLifetimeIssue'
        Assert-True ($probe -match 'KeepRunningAfterLastWindowClosed') 'the probe reads the knob'
        Assert-True ($probe -match 'NSAppSleepDisabled') 'and the App Nap knob beside it'
    }

    It 'tells a container it may not open apart from a knob that is off' {
        # `defaults read` exits non-zero for both, and the two have different
        # fixes: one is a switch to set, the other is a grant to give. Reported
        # as the first, the second sends the operator to re-run a host setup
        # that is refused identically and reports the same two lines again.
        $probe = Get-FunctionBody -Path $script:SuspendMacCondition -Name 'Get-MacUtmLifetimeIssue'
        $accessAt = $probe.IndexOf('Get-MacUtmAppDataGrant')
        $valueAt  = $probe.IndexOf('NSAppSleepDisabled')
        Assert-True ($accessAt -ge 0) 'the probe asks whether it can open the container at all'
        Assert-True ($valueAt -ge 0) 'and it reads the knobs'
        Assert-True ($accessAt -lt $valueAt) 'access is settled before a value is read out of it'
    }

    It 'gates the container grant ahead of the settings it makes readable' {
        # Refusing on the knobs alone names a symptom whose remedy cannot work
        # while the access behind it is missing.
        $gate = Get-FunctionBody -Path $script:SuspendMacCondition -Name 'Assert-MacHostConditionSet'
        $grantAt = $gate.IndexOf('Assert-MacUtmAppData')
        $knobAt   = $gate.IndexOf('Assert-MacUtmLifetime')
        Assert-True ($grantAt -ge 0 -and $knobAt -ge 0) 'both gates are wired in'
        Assert-True ($grantAt -lt $knobAt) 'and the access grant is asserted first'
    }

    It 'says why a refused write was refused' {
        # `defaults` explains a refusal on stderr -- a container it may not
        # touch, a managed domain, a path that does not exist -- and an exit
        # code alone cannot tell those apart. Discarding that sentence leaves a
        # number with nothing to act on.
        $body = Get-FunctionBody -Path $script:SuspendMacCondition -Name 'Confirm-MacDefaultWrite'
        Assert-True ($body -match '\$writeOutput') 'the write stderr is captured'
        Assert-True ($body -match 'defaults said') 'and carried into the warning'
        Assert-True ($body -match 'could not be read') 'a read-back that was refused is not reported as unset'
    }

    It 'the cycle gate refuses on what that probe returns' {
        # A probe nothing consults describes a host without protecting it.
        $gate = Get-FunctionBody -Path $script:SuspendMacCondition -Name 'Assert-MacHostConditionSet'
        Assert-True ($gate -match 'Assert-MacUtmLifetime') 'the per-cycle gate asserts UTM lifetime'
        $assert = Get-FunctionBody -Path $script:SuspendMacCondition -Name 'Assert-MacUtmLifetime'
        Assert-True ($assert -match 'Get-MacUtmLifetimeIssue') 'from the same probe the health report prints'
    }

    It 'the health report files the knobs apart from the screen-lock findings' {
        # A UTM preference reported under a screen-lock heading arrives beside
        # a remedy that announces a password prompt, which sends the operator
        # to a System Settings pane that has no such knob in it. Neither of
        # these two needs sudo.
        $report = Get-Content -Raw -LiteralPath $script:SuspendConfigReport
        Assert-True ($report -match 'Get-MacUtmLifetimeIssue') 'the report reads the UTM-lifetime probe'
        # Bounded at the next region marker, not the next Write-Section: a
        # section's guard clause names its probe BEFORE it writes its heading,
        # so a heading-to-heading span reaches into the section that follows.
        $screenLockSection = [regex]::Match($report, '(?ms)^# --- REGION: Section 5a2: macOS screen lock / display sleep.*?(?=^# --- REGION:)').Value
        Assert-True ($screenLockSection.Length -gt 0) 'the screen-lock section is still there'
        Assert-True ($screenLockSection -notmatch 'UtmLifetime') 'and the UTM knobs are not reported inside it'
    }

    It 'carries the fix inside the failure line, where a refused cycle reprints it' {
        # Write-Summary's end-of-run FAILURES block re-emits the failure message
        # and nothing else; an info line written after it is not recorded at
        # all. That block is the whole of what an operator sees when the gate
        # refuses, so a remedy placed beside the finding instead of inside it
        # reaches only whoever watched the report scroll past.
        $report = Get-Content -Raw -LiteralPath $script:SuspendConfigReport
        $section = [regex]::Match($report, '(?ms)^# --- REGION: Section 5a3: UTM app lifetime.*?(?=^# --- REGION:)').Value
        Assert-True ($section.Length -gt 0) 'the UTM lifetime section is there'
        $ast = [Management.Automation.Language.Parser]::ParseInput($section, [ref]$null, [ref]$null)
        $failure = $ast.Find({ param($node) $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Write-Fail' }, $true)
        Assert-NotNull $failure 'the probe result must reach the failure stream'
        $failMessage = (Get-CatalogSourceMessage -Source $failure.Extent.Text) -join "`n"
        Assert-True ($failMessage.Length -gt 0) 'the section fails on what the probe returned'
        Assert-True ($failMessage -match 'Enable-TestAutomation') 'and the failure itself names the command that fixes it'
    }

    It 'the knob is captured and restored, not just applied' {
        # A knob written by Enable- with no capture entry is a permanent
        # change to the operator's Mac: Disable- has nothing to put back.
        $stateText   = Get-Content -Raw -LiteralPath $script:SuspendStateModule
        $disableText = Get-Content -Raw -LiteralPath $script:SuspendDisableScript
        Assert-True ($stateText -match 'KeepRunningAfterLastWindowClosed') 'the pre-automation value is captured'
        Assert-True ($disableText -match 'KeepRunningAfterLastWindowClosed') 'and restored on the way out'
    }
}

Describe 'The installer will not quit UTM out from under a service VM' {

    It 'checks every service VM, not only the caching proxy' {
        # The proxy was the only one guarded, so a host running just the
        # stash service had UTM quit under it and the stash suspended.
        $text = Get-Content -Raw -LiteralPath $script:SuspendInstaller
        $gate = [regex]::Match($text, '(?ms)^is_service_vm_running\(\).*?\n\}').Value
        Assert-True ($gate.Length -gt 0) 'the gate function exists'
        foreach ($vm in @('yuruna-caching-proxy-service', 'yuruna-stash-service', 'yuruna-pool-control-service', 'yuruna-download-agent-service')) {
            Assert-True ($text -match [regex]::Escape($vm)) "the gate knows about $vm"
        }
        Assert-True ($gate -match 'YURUNA_SERVICE_VM_NAME') 'and iterates the shared name list'
    }

    It 'treats an unreachable utmctl as a reason not to quit' {
        # Apple Events are denied over SSH. Reading that as "nothing is
        # running" is how the quit happens on exactly the unattended hosts
        # that can least afford it.
        $text = Get-Content -Raw -LiteralPath $script:SuspendInstaller
        $gate = [regex]::Match($text, '(?ms)^is_service_vm_running\(\).*?\n\}').Value
        Assert-True ($gate -match 'preserving out of caution') 'an uncertain answer preserves'
    }

    It 'falls back to the bundle''s utmctl, and preserves when neither copy exists' {
        # The PATH link is made later in the installer, so a first run has no
        # utmctl by name even though the bundle carries one; an unread state
        # preserves rather than reading as "nothing runs".
        $text = Get-Content -Raw -LiteralPath $script:SuspendInstaller
        $gate = [regex]::Match($text, '(?ms)^is_service_vm_running\(\).*?\n\}').Value
        Assert-True ($gate -match '-f "\$UTMCTL_BUNDLE" && -x "\$UTMCTL_BUNDLE"') 'the bundle copy is used only when it is an executable file'
        $missing = [regex]::Match($gate, '(?ms)if \[\[ -z "\$utmctl_bin" \]\]; then(.*?)\n\s*fi').Groups[1].Value
        Assert-True ($missing -match 'no utmctl was found' -and $missing -match 'preserving out of caution' -and $missing -match 'return 0') 'no utmctl at all preserves'
    }

    It 'bounds every status call and preserves on a stalled or unlaunchable one' {
        $text = Get-Content -Raw -LiteralPath $script:SuspendInstaller
        $gate = [regex]::Match($text, '(?ms)^is_service_vm_running\(\).*?\n\}').Value
        Assert-True ($gate -match 'yuruna_utmctl_status "\$utmctl_bin" "\$vm"') 'status goes through the bounded helper'
        Assert-False ($gate -match '"\$utmctl_bin" status') 'no bare status call remains in the gate'
        Assert-True ($gate -match 'did not answer within[^\n]*preserving out of caution') 'a call stopped at its cap preserves'
        Assert-True ($gate -match 'could not be started[^\n]*preserving out of caution') 'a call that could not be launched preserves'
    }

    It 'preserves on an empty answer and keeps checking only on stopped or not found' {
        $text = Get-Content -Raw -LiteralPath $script:SuspendInstaller
        $gate = [regex]::Match($text, '(?ms)^is_service_vm_running\(\).*?\n\}').Value
        $empty = [regex]::Match($gate, '(?ms)^\s*""\)(.*?);;').Groups[1].Value
        Assert-True ($empty -match 'returned no output' -and $empty -match 'return 0') 'an empty status names no state, so it preserves'
        $keepChecking = [regex]::Match($gate, '(?ms)^\s*stopped\|\*"not found"\*\)(.*?);;').Groups[1].Value
        Assert-False ($keepChecking -match 'return') 'stopped and not found move on to the next service VM'
    }

    It 'gates both the quit and the cask upgrade on the same flag' {
        # Upgrading the UTM cask requires the app to be down, so the two
        # decisions have to agree or brew kills what the gate protected.
        $text = Get-Content -Raw -LiteralPath $script:SuspendInstaller
        Assert-True ($text -match 'PRESERVE_SERVICE_VM -eq 0[\s\S]{0,80}quit_mac_app "UTM"') 'the quit is gated'
        Assert-True ($text -match 'PRESERVE_SERVICE_VM:-0\} -eq 1') 'and so is the cask upgrade'
    }
}
