<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42b7c9e1-5a4d-4f83-9c26-7d1e08a35b44
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test macos utm utmctl path pester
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
    Pester coverage for the one thing that makes `utmctl` reachable by name on a
    macOS UTM host, and for the three places that tell an operator how to repair
    it when it is not.
.DESCRIPTION
    UTM keeps its command line inside the app bundle. Nothing about installing
    UTM correctly puts that directory on PATH, and every VM operation in the
    harness shells out to `utmctl` -- so a Mac can finish an install clean, pass
    "UTM.app installed", and still have its very first cycle refused by the
    pre-cycle configuration check.

    The failure that costs the operator the most is not the missing link, it is
    being told to run a repair that does not repair anything. These cases pin:

      * the repair command exists in ONE place (Get-MacUtmctlRemediation) and
        every consumer prints that one, including Test-RunnerConfig's fallback copy
        for a run where the module could not be loaded;
      * Set-MacHostConditionSet actually establishes the link, so
        "rerun Enable-TestAutomation.ps1" -- what both the quick check and
        Test-RunnerConfig advise -- is true rather than a dead pointer;
      * the bootstrap installer links the SAME path from the SAME bundle
        location, and refuses to report success when it cannot;
      * the installer never routes a brew result through `| grep ... || true`,
        the shape that reported a failed cask install as a successful one.

    Throw-based assertions (no Should), so the file runs standalone. Everything
    here is a decision about text or about the shape of a script, which is why
    it runs off a Mac.
    Run: pwsh -NoProfile -File framework/runner/modules/Test.MacUtmctlLink.Tests.ps1
#>

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'Test.CatalogSource.psm1') -DisableNameChecking
    $here     = Split-Path -Parent $PSCommandPath
    $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $here))

    Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $here 'Test.HostCondition.Mac.psm1') -Force -DisableNameChecking

    $script:MacModulePath    = Join-Path $here 'Test.HostCondition.Mac.psm1'
    $script:TestConfigSource = Get-Content -LiteralPath (Join-Path $repoRoot 'operate/Test-RunnerConfig.ps1') -Raw
    $script:InstallerSource  = Get-Content -LiteralPath (Join-Path $repoRoot 'install/macos.utm.sh') -Raw

    # One function's text, so a case can assert what that function does without
    # depending on the rest of a 2000-line module.
    function Get-MacFunctionText {
        param([string]$Name)
        $fn = Get-YurunaTestFunctionAst -Path $script:MacModulePath -FunctionName $Name
        if (-not $fn) { return '' }
        return $fn.Extent.Text
    }
}

Describe 'the utmctl repair command' {
    It 'names the in-bundle binary and the /usr/local/bin link' {
        $fix = Get-MacUtmctlRemediation
        Assert-Match ([regex]::Escape('/Applications/UTM.app/Contents/MacOS/utmctl')) $fix `
            'the operator has to be told where UTM hides the binary; a bare "symlink it" is not actionable'
        Assert-Match ([regex]::Escape('/usr/local/bin/utmctl')) $fix `
            '/usr/local/bin is the only bin directory the stock /etc/paths guarantees, so the command has to name it'
        Assert-Match 'ln -sfn' $fix `
            '-n matters: without it, a target that is already a symlink to a directory gets the new link created INSIDE it'
    }

    It 'is the string Test-RunnerConfig falls back to when the module is unavailable' {
        # Test-RunnerConfig carries a literal copy for the run in which the host
        # module did not load. A copy that drifts is worse than no copy: the
        # operator pastes it, the gate still fails, and the next thing they
        # stop trusting is the gate.
        Assert-Match "sudo mkdir -p" $script:TestConfigSource 'Test-RunnerConfig lost its fallback repair command'
        $literal = ([regex]::Match($script:TestConfigSource, "'(sudo mkdir -p [^']+)'")).Groups[1].Value
        Assert-StringEqual (Get-MacUtmctlRemediation) $literal `
            'Test-RunnerConfig''s fallback copy of the repair command drifted from Get-MacUtmctlRemediation'
    }
}

Describe 'the in-bundle utmctl path' {
    It 'is one path for the getter, the repair command, the driver resolver and the installer' {
        # The driver falls back to this copy when no link is on PATH, the
        # repair links to it, and the installer links it on a fresh Mac; a
        # second spelling anywhere would have them disagree about which
        # binary "utmctl" is.
        $bundle = Get-MacUtmctlBundlePath
        Assert-StringEqual '/Applications/UTM.app/Contents/MacOS/utmctl' $bundle
        Assert-True ((Get-MacUtmctlRemediation).Contains($bundle)) 'the repair command links that path'
        $app = ([regex]::Match($script:InstallerSource, '(?m)^\s*UTM_APP="([^"]+)"')).Groups[1].Value
        $installerBundle = ([regex]::Match($script:InstallerSource, '(?m)^\s*UTMCTL_BUNDLE="([^"]+)"')).Groups[1].Value.Replace('$UTM_APP', $app)
        Assert-StringEqual $bundle $installerBundle 'the installer links the same binary'
        Get-Module -Name 'Yuruna.Host', 'default' -All | Remove-Module -Force -ErrorAction SilentlyContinue
        Import-Module (Join-Path $repoRoot 'framework/host/macos.utm/modules/Yuruna.Host.psm1') -Force -DisableNameChecking -Global -WarningAction SilentlyContinue
        try {
            Assert-StringEqual $bundle (Resolve-UtmctlExecutable).BundlePath 'the driver resolves the same copy'
        } finally {
            Get-Module -Name 'Yuruna.Host' -All | Remove-Module -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'Set-MacUtmctlLink' {
    It 'is a no-op that reports success when the host is not macOS' -Tag 'Host:linux,windows' {
        if ($IsMacOS) { Set-ItResult -Skipped -Because 'the non-macOS early return cannot be observed on a Mac'; return }
        # Not merely "does not throw": the host-settings sweep counts a $false
        # as an unmet condition, and a Windows or Linux run reporting an unmet
        # macOS condition would fail Enable-TestAutomation on every non-Mac.
        Assert-True (Set-MacUtmctlLink) 'the non-macOS path must report success, not an unmet condition'
    }

    It 'writes through sudo rather than assuming the caller is root' {
        $body = Get-MacFunctionText -Name 'Set-MacUtmctlLink'
        Assert-Match 'Invoke-MacPrivilegedSetting' $body `
            'the link needs root; going through the shared helper is what keeps it a warn-with-the-command instead of a password prompt nobody can answer'
        Assert-Match 'Request-MacSudo' $body `
            'a host that cannot elevate has to be told the command, not left waiting on a prompt'
    }

    It 'bounds every privileged call by the caller''s deadline' {
        # A repair run inside a bounded operation must not outlive it: each
        # call gets at most what the deadline has left, and a deadline with
        # under a second left ends the repair with the manual command.
        $fn = Get-YurunaTestFunctionAst -Path $script:MacModulePath -FunctionName 'Set-MacUtmctlLink'
        Assert-True ($fn.Body.ParamBlock.Parameters.Name.VariablePath.UserPath -contains 'Deadline') 'the repair takes a deadline'
        Assert-Match 'Get-YurunaDeadlineBoundedSeconds' $fn.Extent.Text 'and derives each cap from it'
        $calls = @($fn.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -in @('Request-MacSudo', 'Invoke-MacPrivilegedSetting') }, $true))
        Assert-True ($calls.Count -ge 3) 'the probe and both writes are found'
        foreach ($call in $calls) { Assert-Match '-TimeoutSeconds\s+\$\w+' $call.Extent.Text "capped: $($call.Extent.Text)" }
        Assert-Match 'runner\.mac_utmctl_link_deadline' $fn.Extent.Text 'an exhausted deadline names the manual command'
    }

    It 'ends a repair its deadline cannot fit, and bounds one that hangs (<Case>)' -Tag 'Host:linux,macos' -TestCases @(
        @{ Case = 'no time left'; Sudo = 'ok';   Milliseconds = 300;  SudoCalls = 0 }
        @{ Case = 'sudo hangs';   Sudo = 'hang'; Milliseconds = 2500; SudoCalls = 1 }
    ) {
        param($Case, $Sudo, $Milliseconds, $SudoCalls)
        if ($IsWindows) { Set-ItResult -Skipped -Because 'the stand-in tools are POSIX shell scripts'; return }
        # The macOS path runs against stand-in tools: only the platform gate
        # and the bundle location are replaced, in the module's own scope.
        Import-Module (Join-Path $PSScriptRoot 'Test.MacUtmFakeHost.psm1') -Force -Global -DisableNameChecking
        $fake = New-MacUtmFakeHost -Root (New-YurunaTestTempDir -Prefix 'yrn-maclink')
        $condition = (Get-Command -Name 'Set-MacUtmctlLink').Module
        $saved = & $condition { @{ Gate = ${function:Test-MacHostPlatform}; Bundle = $script:MacUtmctlBundlePath } }
        Enter-MacUtmFakeHost -FakeHost $fake -Utmctl 'bundle'
        try {
            & $condition { param($Bundle) Set-Item -Path 'function:script:Test-MacHostPlatform' -Value { $true }; $script:MacUtmctlBundlePath = $Bundle } (Join-Path $fake.UtmBin 'utmctl')
            Set-MacUtmFakeState -FakeHost $fake -Key 'sudo.mode' -Value $Sudo
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $linked = Set-MacUtmctlLink -Deadline (New-YurunaDeadline -TotalMs $Milliseconds) -Confirm:$false -WarningVariable seen -WarningAction SilentlyContinue
            Assert-True ($sw.Elapsed.TotalSeconds -lt 5) "bounded ($($sw.Elapsed.TotalSeconds) s)"
            Assert-False $linked $Case
            Assert-Equal 1 @($seen).Count -Because "$Case ends with one warning naming the manual command"
            $sudo = @(Get-MacUtmFakeCall -FakeHost $fake -Tool 'sudo')
            Assert-Equal $SudoCalls $sudo.Count -Because $Case
            foreach ($call in $sudo) { Assert-StringEqual 'sudo -n true' $call 'only the non-interactive probe ran; nothing was written' }
        } finally {
            & $condition { param($Prior) Set-Item -Path 'function:script:Test-MacHostPlatform' -Value $Prior.Gate; $script:MacUtmctlBundlePath = $Prior.Bundle } $saved
            Exit-MacUtmFakeHost -FakeHost $fake
            Remove-MacUtmFakeHost -FakeHost $fake
        }
    }

    It 'bounds its sudo probe and its privileged writes, always with -n' {
        foreach ($name in 'Test-MacSudoAvailable', 'Invoke-MacPrivilegedSetting') {
            $fn = Get-YurunaTestFunctionAst -Path $script:MacModulePath -FunctionName $name
            Assert-True ($fn.Body.ParamBlock.Parameters.Name.VariablePath.UserPath -contains 'TimeoutSeconds') "$name takes a cap"
            $bare = @($fn.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'sudo' }, $true))
            Assert-Equal 0 $bare.Count "$name runs no bare sudo"
            $bounded = @($fn.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-BoundedNativeCommand' }, $true))
            Assert-True ($bounded.Count -eq 1 -and $bounded[0].Extent.Text -match "'-n'") "$name runs sudo -n through the bounded runner"
        }
    }
}

Describe 'the host-settings sweep' {
    It 'establishes the utmctl link, so "rerun Enable-TestAutomation" is a real repair' {
        # Both Test-MacHostMinimum and Test-RunnerConfig send the operator here. A
        # sweep that configures sleep, lock and TCC but never touches utmctl
        # makes that advice a dead pointer: the operator runs it, nothing about
        # the failure changes, and the next thing they stop trusting is the
        # gate that keeps telling them to run it.
        $body = Get-MacFunctionText -Name 'Set-MacHostConditionSet'
        $ast = [Management.Automation.Language.Parser]::ParseInput($body, [ref]$null, [ref]$null)
        $failureBranches = @($ast.FindAll({ param($node)
                    $node -is [Management.Automation.Language.IfStatementAst] -and
                    $node.Clauses[0].Item1.Extent.Text -match '^\s*-not\s*\(Set-MacUtmctlLink\)\s*$'
                }, $true))
        Assert-True ($failureBranches.Count -eq 1) 'the sweep must inspect the failure of exactly one utmctl link repair'
        $unmetAdds = @($failureBranches[0].Clauses[0].Item2.FindAll({ param($node)
                    $node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and
                    $node.Expression.Extent.Text -ceq '$unmet' -and $node.Member.Value -ceq 'Add'
                }, $true))
        Assert-True ($unmetAdds.Count -eq 1) `
            'a failed link repair must add exactly one unmet condition, or Enable-TestAutomation can report the wrong result'
        $messages = @(Get-CatalogSourceMessage -Source $unmetAdds[0].Extent.Text)
        Assert-True ($messages.Count -eq 1) 'the unmet condition must name the failed repair through its real catalog call'
        Assert-StringEqual 'utmctl on PATH' $messages[0] 'the failed repair must report the missing utmctl PATH condition'
    }

    It 'declares the link write among the reasons it asks for sudo' {
        Assert-Match 'utmctl' ((& (Get-Module Test.HostCondition.Mac) { Get-MacHostSettingSudoReason }) -join "`n") `
            'the operator consents to a sudo prompt on the strength of the listed reasons; a write not listed there is one they did not agree to'
    }
}

Describe 'the quick host check' {
    It 'prints the repair command rather than describing it' {
        $body = Get-MacFunctionText -Name 'Test-MacHostMinimum'
        Assert-Match 'Get-MacUtmctlRemediation' $body `
            'the warning has to carry the runnable command; this is the line an operator sees first and most often'
        Assert-Match 'Enable-TestAutomation' ((Get-CatalogSourceMessage -Source $body) -join "`n") `
            'the other repair -- the one that also applies the rest of the host settings -- belongs in the same warning'
    }
}

Describe 'the macOS bootstrap installer' {
    It 'links the same path from the same bundle location as the host module' {
        Assert-Match ([regex]::Escape('UTMCTL_BUNDLE="$UTM_APP/Contents/MacOS/utmctl"')) $script:InstallerSource `
            'the installer and the host module must agree on where UTM keeps its CLI'
        # One directory, named once: every tool the installer has to make
        # reachable by name across the whole machine is linked from it, and a
        # second link location would leave two half-configured hosts to tell apart.
        Assert-Match ([regex]::Escape('PATH_LINK_DIR="/usr/local/bin"')) $script:InstallerSource `
            'the link directory has to stay the one the host module also writes to'
        Assert-Match ([regex]::Escape('UTMCTL_LINK="$PATH_LINK_DIR/utmctl"')) $script:InstallerSource `
            'utmctl has to be linked from that same directory, not from a path of its own'
        Assert-Match 'ln -sfn "\$UTMCTL_BUNDLE" "\$UTMCTL_LINK"' $script:InstallerSource `
            'the installer is the one place that can make a fresh Mac work without operator action'
    }

    It 'refuses to finish when UTM is unusable, instead of warning past it' {
        # A warn here and a "Yuruna is ready." twenty lines later is the shape
        # to keep out: an install that cannot start a VM is not ready, and the
        # operator finds out one entry point later, from a gate that blames the
        # harness for what the install left undone.
        Assert-Match '\[\[ -d "\$UTM_APP" \]\] \|\| die' $script:InstallerSource `
            'a missing UTM has to stop the installer'
        Assert-Match '\[\[ -x "\$UTMCTL_BUNDLE" \]\] \|\| die' $script:InstallerSource `
            'an app bundle with no utmctl in it is an incomplete install, not a warning'
        Assert-Match 'command -v utmctl >/dev/null 2>&1 \|\| die' $script:InstallerSource `
            'the installer has to verify the END STATE it claims -- utmctl resolving by name -- not just that it ran ln'
    }

    It 'settles the service-VM question without Apple Events when UTM is not running' {
        # Linking utmctl arms a probe that was unreachable before it: utmctl
        # answers over Apple Events, and a Mac that has not granted Automation
        # to the terminal returns -1743, which the probe's caution arm reads as
        # "a service VM might be running" -- permanently skipping the UTM
        # upgrade on a host with no service VM at all.
        Assert-Match 'pgrep -x UTM' $script:InstallerSource `
            'no VM executes without the UTM process, so its absence has to answer before utmctl is asked'
        $guard = ([regex]::Match($script:InstallerSource, '(?m)^\s*if command -v pgrep .*$')).Value
        Assert-Match 'command -v pgrep' $guard `
            'a host with no pgrep must fall through to the utmctl probe rather than be declared VM-free'
    }

    It 'never reads a brew result through a grep filter' {
        # `brew ... | grep -v <noise> || true` reports GREP's status, so brew's
        # exit code and brew's error text are both discarded and a failed cask
        # installation logs exactly like a successful one.
        $offending = @($script:InstallerSource -split "`n" |
            Where-Object { $_ -match '^\s*brew\s+(install|upgrade|reinstall)\b' -and $_ -match '\|\s*grep' })
        Assert-Equal 0 $offending.Count `
            "brew's exit status is being read through a grep filter: $($offending -join ' / ')"
    }
}

Describe 'the settings pass asks for sudo only when a setting needs it' {
    BeforeAll {
        $fn = Get-YurunaTestFunctionAst -Path $script:MacModulePath -FunctionName 'Request-MacSudo'
        if (-not $fn) { throw 'Test.HostCondition.Mac.psm1 no longer defines Request-MacSudo.' }
        $script:RequestText = $fn.Extent.Text

        # Runs Request-MacSudo twice against a probe that answers from a list,
        # and returns each answer, how many times it asked and how many times
        # it showed its reasons without asking.
        function Invoke-Request {
            param([bool[]]$Probe, [string[]]$Reason, [bool]$Asked = $false, [switch]$NoAsk)
            $script:ProbeAnswers = [System.Collections.Generic.Queue[bool]]::new([bool[]]$Probe)
            $script:AskCount = 0
            $script:NoticeCount = 0
            $script:MacSudoAskReason = $Reason
            $script:MacSudoAsked = $Asked
            $noAskText = if ($NoAsk) { ' -NoAsk' } else { '' }
            $fixture = @(
                'function Test-MacSudoAvailable { param($TimeoutSeconds) if ($script:ProbeAnswers.Count) { $script:ProbeAnswers.Dequeue() } else { $false } }'
                'function Initialize-SudoCache { param([string[]]$Reasons) $script:AskCount++; $script:AskedWith = $Reasons.Count; $true }'
                'function Write-YurunaSudoNotice { param([string[]]$Reasons, [switch]$Prompting) $script:NoticeCount++ }'
                $script:RequestText
                "[pscustomobject]@{ First = (Request-MacSudo$noAskText); Second = (Request-MacSudo$noAskText); Asks = `$script:AskCount; Notices = `$script:NoticeCount }"
            ) -join "`n"
            return & ([scriptblock]::Create($fixture))
        }
    }

    It 'asks nothing when the credential is already there, and names its writes once' {
        $r = Invoke-Request -Probe @($true, $true) -Reason @('pmset')
        Assert-True $r.First
        Assert-Equal 0 $r.Asks
        Assert-Equal 1 $r.Notices 'a held credential is announced once, before the first write'
    }

    It 'does not announce again what this process already asked for' {
        $r = Invoke-Request -Probe @($true, $true) -Reason @('pmset') -Asked $true
        Assert-Equal 0 $r.Notices
    }

    It 'uses only a held credential for an advisory write' {
        $r = Invoke-Request -Probe @($false, $false) -Reason @('pmset') -NoAsk
        Assert-False $r.First
        Assert-Equal 0 $r.Asks 'the clock sync never asks'
    }

    It 'asks once, with the pass''s reasons, when the first setting needs root' {
        $r = Invoke-Request -Probe @($false, $true, $true) -Reason @('pmset', 'defaults')
        Assert-True $r.First 'the credential obtained answers the block that asked'
        Assert-True $r.Second
        Assert-Equal 1 $r.Asks
        Assert-Equal 2 $script:AskedWith
        Assert-Equal 0 $r.Notices 'the prompt already showed the reasons'
    }

    It 'does not ask again after a refused prompt' {
        $r = Invoke-Request -Probe @($false, $false, $false) -Reason @('pmset')
        Assert-False $r.First
        Assert-False $r.Second
        Assert-Equal 1 $r.Asks 'the operator is asked once per pass'
    }

    It 'never asks when the pass set no reasons' {
        $r = Invoke-Request -Probe @($false, $false) -Reason $null
        Assert-False $r.First
        Assert-Equal 0 $r.Asks 'a -NoGuiDisruption pass, or a caller outside the pass, reports instead'
    }

    It 'sets the reasons only outside -NoGuiDisruption, and clears them after the last block that may ask' {
        $fn = Get-YurunaTestFunctionAst -Path $script:MacModulePath -FunctionName 'Set-MacHostConditionSet'
        $sets = @($fn.FindAll({ param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$script:MacSudoAskReason' -and $n.Right.Extent.Text -ne '$null' }, $true))
        Assert-Equal 1 $sets.Count 'the pass sets its reasons in one place'
        $gate = $sets[0].Parent
        while ($gate -and $gate -isnot [Management.Automation.Language.IfStatementAst]) { $gate = $gate.Parent }
        Assert-True ($null -ne $gate -and $gate.Clauses.Count -eq 1 -and $gate.Clauses[0].Item1.Extent.Text -eq '-not $NoGuiDisruption') 'the reasons are set only without -NoGuiDisruption'
        Assert-Match 'Get-MacHostSettingSudoReason' $sets[0].Extent.Text 'from the one list the sudoers entry prompt shows too'
        $body = Get-MacFunctionText -Name 'Set-MacHostConditionSet'
        $reset = $body.IndexOf('$script:MacSudoAskReason = $null', [StringComparison]::Ordinal)
        $set = $body.IndexOf('$script:MacSudoAskReason = Get-MacHostSettingSudoReason', [StringComparison]::Ordinal)
        $clock = $body.IndexOf('$clock = Sync-MacHostClock', [StringComparison]::Ordinal)
        Assert-Match '(?s)if \(Request-MacSudo -NoAsk\) \{\s*\$clock = Sync-MacHostClock' $body 'the clock sync runs only on a held credential'
        $reasons = @(& (Get-Module Test.HostCondition.Mac) { Get-MacHostSettingSudoReason })
        Assert-True (@($reasons | Where-Object { $_ -match 'systemsetup' }).Count -eq 1) 'the clock sync is named among the reasons, since it runs on the credential the pass holds'
        $cleared = $body.LastIndexOf('$script:MacSudoAskReason = $null', [StringComparison]::Ordinal)
        Assert-True ($reset -ge 0 -and $reset -lt $set) 'each pass starts with no reasons'
        Assert-True ($cleared -gt $clock) 'the reasons are cleared once the clock has synced'
        Assert-True ($body.LastIndexOf('Request-MacSudo', [StringComparison]::Ordinal) -lt $cleared) 'every Request-MacSudo in the pass comes before the reasons are cleared'
    }
}
