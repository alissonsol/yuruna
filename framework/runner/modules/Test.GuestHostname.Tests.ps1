<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42904e1e-c247-4036-a38b-fb377e975d26
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test guest hostname cloud-init credential contract pester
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
    Structural Pester guards on guest hostname propagation and first-login
    credential persistence.
.DESCRIPTION
    Checks hostname forwarding and fallback, Windows computer names, and
    password persistence after a verified login. Exercises the dispatcher
    against a temporary script without operating a hypervisor.
    See https://yuruna.link/428e4df6-0006 and https://yuruna.link/42e220c4-0007
#>

BeforeAll {
$here     = Split-Path -Parent $PSCommandPath
$repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $here))

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking
Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.SequenceResolve.psm1') -Force -Global -DisableNameChecking
Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.OcrMatch.psm1') -Force -Global -DisableNameChecking

function Get-SequenceStepRecord {
    param($Steps, [int]$Depth = 0, [int]$TopIndex = -1)
    $items = @($Steps)
    for ($i = 0; $i -lt $items.Count; $i++) {
        $step = $items[$i]
        if ($step -isnot [System.Collections.IDictionary]) { continue }
        $rootIndex = if ($Depth -eq 0) { $i } else { $TopIndex }
        [pscustomobject]@{ Step = $step; Depth = $Depth; TopIndex = $rootIndex }
        if ($step.Contains('steps')) {
            Get-SequenceStepRecord -Steps ($step['steps']) -Depth ($Depth + 1) -TopIndex $rootIndex
        }
    }
}

# Guest scripts in scope: those that actually template a hostname. The Its that
# iterate them are fed by the file-scope case list below; this run-phase copy
# exists only so the fixture-sanity It can assert the glob still matches.
$script:guestScript = @(
    Get-ChildItem -Path (Join-Path $repoRoot 'framework/host') -Include 'New-GuestVM.ps1', 'New-UbuntuServerVM.ps1' -Recurse -File |
        Where-Object { (Get-Content -Raw -LiteralPath $_.FullName) -match 'HOSTNAME_PLACEHOLDER' }
)

# Source text the It bodies assert against. $script: keeps it reachable from the
# It scopes, which run after this block has returned.
$script:engineSrc    = Get-Content -Raw -LiteralPath (Join-Path $repoRoot 'framework/runner/modules/Test.SequenceEngine.psm1')

Import-Module (Join-Path $repoRoot 'framework/host/modules/Yuruna.HostProvision.psm1') -Force -DisableNameChecking

# One run of the real dispatcher against a throwaway guest script that declares
# -VMName plus $Declare, echoes each of those as "<Name>=<value>", and then
# echoes whatever it was handed without declaring. Returns the child's lines,
# the dispatcher's Verbose lines and its result. The script only echoes, so no
# hypervisor is involved.
function Invoke-DispatcherFixture {
    param([string[]]$Declare = @(), [hashtable]$Bind = @{})
    $root = New-YurunaTestTempDir -Prefix 'yuruna-guest-hostname'
    try {
        $guestDir = Join-Path $root (Join-Path 'fixture.host' 'guest.fixture')
        $null = New-Item -ItemType Directory -Path $guestDir -Force
        $declared = @('[string]$VMName') + @($Declare | ForEach-Object { "[string]`$$_ = ''" })
        $lines = @("param($($declared -join ', '))") +
            @($Declare | ForEach-Object { "Write-Output ""$_=`$$_""" }) +
            @('Write-Output "undeclared=$($args -join '' '')"')
        Set-Content -LiteralPath (Join-Path $guestDir 'New-GuestVM.ps1') -Value $lines
        $relayed = $null
        $emitted = @(Invoke-GuestVMBuilder -HostSubdir 'fixture.host' -GuestKey 'guest.fixture' -RepoRoot $root -VMName 'vm-fixture' @Bind `
                -Confirm:$false -Verbose -InformationVariable relayed 4>&1)
        return @{
            Result  = @($emitted | Where-Object { $_ -is [hashtable] })[0]
            Verbose = @($emitted | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] } | ForEach-Object { $_.Message })
            Child   = @($relayed | ForEach-Object { [string]$_.MessageData })
        }
    } finally { Remove-YurunaTestTempDir $root }
}

}

# Case lists for the Describes below. Pester enumerates a Describe -- and with it
# every -TestCases expression -- during discovery, which happens before any
# BeforeAll body runs, so these resolve their own repo root here at file scope. A
# list built inside BeforeAll is still $null at enumeration time, and the Describe
# consuming it then emits no tests at all and passes while asserting nothing.
$discoveryRepoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSCommandPath)))

$guestCase = @(
    Get-ChildItem -Path (Join-Path $discoveryRepoRoot 'framework/host') -Include 'New-GuestVM.ps1', 'New-UbuntuServerVM.ps1' -Recurse -File |
        Where-Object { (Get-Content -Raw -LiteralPath $_.FullName) -match 'HOSTNAME_PLACEHOLDER' } |
        ForEach-Object { @{ name = (Split-Path -Leaf $_.Directory.FullName); path = $_.FullName } }
)

# Per-release wrappers that hand their parameters to the host's shared Ubuntu builder. The hostname
# logic lives in the shared builder cases above; a wrapper must still declare and forward the parameter.
$wrapperCase = @(
    Get-ChildItem -Path (Join-Path $discoveryRepoRoot 'framework/host') -Filter 'New-GuestVM.ps1' -Recurse -File |
        Where-Object { (Get-Content -Raw -LiteralPath $_.FullName) -match 'New-UbuntuServerVM\.ps1' } |
        ForEach-Object { @{ name = ((Split-Path -Leaf (Split-Path -Parent (Split-Path -Parent $_.FullName))) + '/' + (Split-Path -Leaf $_.Directory.FullName)); path = $_.FullName } }
)

# Meta-data templates that carry a hostname placeholder.
$metaCase = @(
    Get-ChildItem -Path (Join-Path $discoveryRepoRoot 'framework/host/vmconfig') -Filter '*.meta-data' -File |
        Where-Object { (Get-Content -Raw -LiteralPath $_.FullName) -match 'HOSTNAME_PLACEHOLDER' } |
        ForEach-Object { @{ name = $_.Name; path = $_.FullName } }
)

# Every sequence the framework ships. Project sequences live in a separate
# repo that need not be cloned here, so they are scanned only when present.
$seqFile = @(
    Get-ChildItem -Path (Join-Path $discoveryRepoRoot 'framework/runner/sequences') -Filter '*.yml' -Recurse -File
    # The workspace examples keep console and SSH sequences side by side.
    $projectRoot = Join-Path (Split-Path -Parent $discoveryRepoRoot) 'yuruna-project'
    if (Test-Path -LiteralPath (Join-Path $projectRoot '.git')) {
        $paths = @(& git -C $projectRoot ls-files --cached --others --exclude-standard -- '*.yml' '*.yaml')
        if ($LASTEXITCODE -ne 0) { throw "Could not inventory project sequences in $projectRoot." }
        foreach ($relative in $paths | Sort-Object -Unique) {
            if ($relative -notmatch '(^|/)test/' -or
                $relative -match '(^|/)(?:\.test-results|bin|obj|node_modules|vendor|runtime)(/|$)') { continue }
            $path = Join-Path $projectRoot $relative
            if ((Test-Path -LiteralPath $path -PathType Leaf) -and
                (Get-Content -LiteralPath $path -Raw) -match '(?m)^(?:sequenceGuid|sequenceRevision|guestPrerequisites|component|workload):') {
                Get-Item -LiteralPath $path
            }
        }
    }
    # Keep the separate gui/ssh layout of older runtime projects in scope.
    $projDir = Join-Path $discoveryRepoRoot 'data/work/project'
    if (Test-Path -LiteralPath $projDir) {
        Get-ChildItem -Path $projDir -Filter '*.yml' -Recurse -File |
            Where-Object { $_.FullName -match '[\\/]test[\\/](gui|ssh)[\\/]' }
    }
)
$seqCase = @($seqFile | ForEach-Object { @{ name = $_.Name; path = $_.FullName } })

# Discover rotation independently of SetPassword. If a commit is accidentally
# removed from one file, that file must stay in the test instead of selecting
# itself out of the guard.
$passwordSequenceCase = @(
    'start.guest.amazon.linux.2023.yml'
    'start.guest.ubuntu.server.24.yml'
    'start.guest.ubuntu.server.24.macos.utm.yml'
    'start.guest.ubuntu.server.26.yml'
    'start.guest.ubuntu.server.26.macos.utm.yml'
) | ForEach-Object {
    @{ name = $_; path = Join-Path $discoveryRepoRoot "framework/runner/sequences/$_" }
}
# The SSH start sequences rotate the expired password inside sshWaitReady and
# prove the rotated login with an sshExec, so the console cases below (a typed
# shell token, OCR prompts) do not describe them; their own case does.
$sshPasswordSequenceCase = @(
    'start.guest.ubuntu.server.24.ssh.yml'
    'start.guest.ubuntu.server.24.ssh.macos.utm.yml'
    'start.guest.ubuntu.server.26.ssh.yml'
    'start.guest.ubuntu.server.26.ssh.macos.utm.yml'
) | ForEach-Object {
    @{ name = $_; path = Join-Path $discoveryRepoRoot "framework/runner/sequences/$_" }
}
$expectedPasswordSequencePath = @($passwordSequenceCase.path | ForEach-Object { [IO.Path]::GetFullPath($_) } | Sort-Object)
$allFrameworkSequenceFile = @(Get-ChildItem -Path (Join-Path $discoveryRepoRoot 'framework/runner/sequences') -Filter '*.yml' -File)

# A glob that stops matching would silently retire its whole Describe, so an
# empty list fails the file outright instead of going quiet.
if ($guestCase.Count -lt 3) { throw "Expected several hostname-templating New-GuestVM.ps1 scripts under $(Join-Path $discoveryRepoRoot 'framework/host'), found $($guestCase.Count). The discovery glob is pointed at the wrong folder." }
if ($metaCase.Count  -lt 1) { throw "Expected at least one *.meta-data template with HOSTNAME_PLACEHOLDER under $(Join-Path $discoveryRepoRoot 'framework/host/vmconfig'), found none." }
if ($seqCase.Count   -lt 1) { throw "Expected at least one sequence .yml under $(Join-Path $discoveryRepoRoot 'framework/runner/sequences'), found none." }
if ($wrapperCase.Count -lt 1) { throw "Expected at least one per-release New-GuestVM.ps1 wrapper of New-UbuntuServerVM.ps1 under $(Join-Path $discoveryRepoRoot 'framework/host'), found none." }

Describe 'guest-hostname -- variables.hostname reaches cloud-init local-hostname' {
    It 'finds the templating guest scripts at all (fixture sanity)' {
        Assert-True ($guestScript.Count -ge 3) "expected several hostname-templating guest scripts, found $($guestScript.Count)"
    }

    It 'declares -Hostname so the dispatcher forwards it: <name>' -TestCases $guestCase {
        param($name, $path)
        $src = Get-Content -Raw -LiteralPath $path
        Assert-True ($src -match '(?m)^\s*\[string\]\$Hostname\s*=\s*''''') `
            "$name templates a hostname but has no [string]`$Hostname = '' parameter; Invoke-GuestVMBuilder would drop the cascade to Verbose"
    }

    It 'a wrapper declares -Hostname so the dispatcher forwards it: <name>' -TestCases $wrapperCase {
        param($name, $path)
        $src = Get-Content -Raw -LiteralPath $path
        Assert-True ($src -match '(?m)^\s*\[string\]\$Hostname\s*=\s*''''') `
            "$name has no [string]`$Hostname = '' parameter; Invoke-GuestVMBuilder would drop the cascade to Verbose"
    }

    It 'a wrapper hands every bound parameter to the shared builder: <name>' -TestCases $wrapperCase {
        param($name, $path)
        $src = Get-Content -Raw -LiteralPath $path
        Assert-True ($src -match [regex]::Escape('$arguments = @{} + $PSBoundParameters')) "$name must copy its bound parameters, including Hostname"
        Assert-True ($src -match '@arguments') "$name must splat them into the shared builder"
    }

    It 'falls back to the VM name when -Hostname is empty: <name>' -TestCases $guestCase {
        param($name, $path)
        $src = Get-Content -Raw -LiteralPath $path
        Assert-True ($src -match [regex]::Escape('$GuestHostname = if ($Hostname) { $Hostname } else { $VMName }')) `
            "$name must keep the VM-name default so callers that pin nothing are unaffected"
    }

    It 'feeds HOSTNAME_PLACEHOLDER from the resolved value, not the VM name: <name>' -TestCases $guestCase {
        param($name, $path)
        $src = Get-Content -Raw -LiteralPath $path
        $fromVMName = [regex]::Matches($src, 'HOSTNAME_PLACEHOLDER''?\s*(?:,|=)\s*\$VMName')
        Assert-True ($fromVMName.Count -eq 0) `
            "$name still substitutes HOSTNAME_PLACEHOLDER from `$VMName, so a pinned hostname is ignored"
        Assert-True ($src -match 'HOSTNAME_PLACEHOLDER''?\s*(?:,|=)\s*\$GuestHostname') `
            "$name must substitute HOSTNAME_PLACEHOLDER from `$GuestHostname"
    }
}

Describe 'guest-hostname -- instance identity stays pinned to the VM name' {
    # cloud-init re-runs per-instance modules when instance-id changes, and two
    # VMs may legitimately share a pinned hostname. Keying instance-id off the
    # hostname would collide them.
    It 'templates instance-id separately from local-hostname: <name>' -TestCases $metaCase {
        param($name, $path)
        $src = Get-Content -Raw -LiteralPath $path
        Assert-True ($src -match '(?m)^instance-id:\s*INSTANCE_ID_PLACEHOLDER\s*$') `
            "$name must key instance-id off INSTANCE_ID_PLACEHOLDER, not the hostname"
        Assert-True ($src -match '(?m)^local-hostname:\s*HOSTNAME_PLACEHOLDER\s*$') `
            "$name must still template local-hostname"
    }
}

Describe 'guest-hostname -- the dispatcher forwards under the declare-or-drop rule' {
    It 'introspects the target script for a -Hostname parameter' {
        # A guest script that does not declare -Hostname must not be handed it,
        # and the drop has to be named on Verbose: it is the only trace of a
        # guest that came up under the wrong name.
        $run = Invoke-DispatcherFixture -Bind @{ Hostname = 'node-a' }
        Assert-True $run.Result.success "a guest script that does not declare -Hostname must still run: $($run.Result.errorMessage)"
        Assert-True ($run.Child -ccontains 'undeclared=') `
            "Invoke-GuestVMBuilder must probe for -Hostname before forwarding; the guest script was handed: $($run.Child -join ' | ')"
        Assert-True (@($run.Verbose | Where-Object { $_ -cmatch "^Cascaded -Hostname 'node-a' NOT forwarded: .* does not declare a -Hostname parameter\.$" }).Count -eq 1) `
            'a dropped -Hostname must be reported on the Verbose stream'
    }
    It 'appends -Hostname to the child argument list' {
        $run = Invoke-DispatcherFixture -Declare @('Hostname') -Bind @{ Hostname = 'node-a' }
        Assert-True $run.Result.success "the guest script that declares -Hostname must run: $($run.Result.errorMessage)"
        Assert-True ($run.Child -ccontains 'Hostname=node-a') `
            "a probed-and-present -Hostname must actually reach the child script; it reported: $($run.Child -join ' | ')"
    }
}

Describe 'guest-hostname -- ${hostname} resolves in every sequence, pinned or not' {
    # A sequence matching the shell prompt has to name the guest the way the
    # guest names itself. ${vmName} stops being that the moment anything in the
    # chain pins a hostname -- and the sequence that breaks is often NOT the one
    # that pinned it, but a prereq further down the chain that never mentions
    # hostname at all. Seeding ${hostname} as a built-in that falls back to the
    # VM name is what makes the prompt match correct in both cases.
    It 'seeds ${hostname} as a built-in defaulting to the VM name' {
        Assert-True ($script:engineSrc -match [regex]::Escape('"hostname" = $VMName')) `
            'Invoke-Sequence must seed a ${hostname} built-in, or an unpinned sequence matching on ${hostname} sees an unresolved literal'
    }

    It 'never matches the shell prompt on the VM name: <name>' -TestCases $seqCase {
        param($name, $path)
        $src = Get-Content -Raw -LiteralPath $path
        Assert-True ($src -notmatch [regex]::Escape('${username}@${vmName}')) `
            "$name matches the prompt on the VM name; a pinned hostname in ANY sequence of its chain makes that assertion time out"
    }
}

Describe 'agetty nudge ordering -- the redraw precedes the wait it unblocks' {

    # See https://yuruna.link/42e220c4-0014
    It 'puts the redraw keypress before the login wait in <name>' -TestCases $seqCase {
        param($name, $path)
        $src = Get-Content -Raw -LiteralPath $path
        # Only sequences that carry BOTH a redraw nudge and a login wait are in
        # scope; the rest have nothing to order.
        $nudge = [regex]::Match($src, '(?m)^\s*-\s*action:\s*pressKey\s*$.*?redraw a fresh login', 'Singleline')
        $wait  = [regex]::Match($src, '(?m)^\s*-\s*action:\s*(?:waitForText|waitForTextWithNudge)\s*$\r?\n\s*pattern:\s*"[^"]*login:"')
        if (-not ($nudge.Success -and $wait.Success)) { return }
        Assert-True ($nudge.Index -lt $wait.Index) `
            ("$name waits for 'login:' before nudging agetty; a prompt already scrolled away can never appear, " +
             'and a retry restarts at the wait so the nudge below it is unreachable')
    }
}

Describe 'agetty periodic redraw -- Ubuntu cold installs keep one wait deadline' {
    It 'nudges inside the bounded login wait in <name>' -TestCases @(
        @{ name = 'Ubuntu Server 24'; path = Join-Path $discoveryRepoRoot 'framework/runner/sequences/start.guest.ubuntu.server.24.yml'; budgetSeconds = 1800 }
        @{ name = 'Ubuntu Server 26'; path = Join-Path $discoveryRepoRoot 'framework/runner/sequences/start.guest.ubuntu.server.26.yml'; budgetSeconds = 2400 }
    ) {
        param($name, $path, $budgetSeconds)
        $src = Get-Content -Raw -LiteralPath $path
        $wait = [regex]::Match($src, '(?ms)^\s*-\s*action:\s*waitForTextWithNudge\s*\r?\n(?<body>.*?^\s*description:\s*"OCR:\s*\$\{hostLabel\}\s+login:"\s*$)')
        Assert-True $wait.Success "$name must use the bounded periodic-nudge login wait"
        $body = $wait.Groups['body'].Value
        Assert-True ($body -match "(?m)^\s*timeoutSeconds:\s*$budgetSeconds\s*`$") "$name must preserve its per-attempt install budget of ${budgetSeconds}s"
        Assert-True ($body -match '(?m)^\s*nudgeKey:\s*Enter\s*$') "$name must redraw agetty with Enter"
        Assert-True ($body -match '(?m)^\s*nudgeIntervalSeconds:\s*60\s*$') "$name must recover a hidden prompt within about one minute"
        Assert-True ($body -match '(?m)^\s*freshMatch:\s*true\s*$') "$name must not match stale installer-console residue"
        Assert-True ($body -match '(?m)^\s*noSegmentMatch:\s*true\s*$') "$name must reject account names and login.defs scattered through installer output"
        foreach ($failurePattern in 'install_fail.crash', 'Press enter to start a shell', 'An error occurred') {
            Assert-True ($body -match [regex]::Escape($failurePattern)) "$name must retain installer fast-fail pattern '$failurePattern'"
        }

        $sequence = Read-SequenceFile -Path $path -NoCache
        $topSteps = @($sequence['steps'])
        $retry = @($topSteps | Where-Object { $_['action'] -eq 'retry' -and $_['restartVMBeforeRetry'] -eq 'coldPowerCycle' }) | Select-Object -First 1
        Assert-True ($null -ne $retry) "$name must retain the bounded pre-login retry"
        Assert-Equal -Expected 'coldPowerCycle' -Actual ([string]$retry['restartVMBeforeRetry']) `
            -Because "$name must opt into bounded recovery on every supported host"
        $restartStep = @($retry['stepsAfterVMRestart'])[0]
        Assert-True ([bool]$restartStep['noSegmentMatch']) "$name must use bounded matching for the restarted login check too"
        Assert-Equal -Expected 'waitForAndEnter' -Actual ([string]$restartStep['action']) `
            -Because "$name must re-answer the live ISO after a cold restart"
        Assert-True (@($restartStep['pattern']) -contains 'Continue with autoinstall?') `
            "$name must recognize the restarted live installer"
        Assert-True (@($restartStep['pattern']) -contains '${hostLabel} login:') `
            "$name must also recognize an already-installed guest"
        foreach ($laterState in '${hostLabel} login:', 'subiquity/Install/install/configure_apt', 'subiquity/Install/install/curtin_install') {
            Assert-True (@($restartStep['skipInputPattern']) -contains $laterState) `
                "$name must never type the autoinstall answer at $laterState"
        }
        # Subiquity prints these before it asks. A confirmation wait that stops
        # on one leaves the prompt unanswered while the login wait times out.
        $preConfirmation = @(
            'start: subiquity/Install/install'
            'start: subiquity/Mirror/cmd-apt-config: curtin command apt-config'
        )
        $nestedSteps = @($topSteps | ForEach-Object { @($_['steps']) + @($_['stepsAfterVMRestart']) })
        $confirmSteps = @(@($topSteps) + $nestedSteps | Where-Object {
            $_ -and $_['action'] -eq 'waitForAndEnter' -and @($_['pattern']) -contains 'Continue with autoinstall?'
        })
        Assert-True ($confirmSteps.Count -ge 2) "$name must answer the autoinstall prompt initially and after a cold restart"
        foreach ($confirmStep in $confirmSteps) {
            foreach ($laterState in @($confirmStep['pattern']) + @($confirmStep['skipInputPattern']) | Where-Object { $_ -ne 'Continue with autoinstall?' }) {
                foreach ($line in $preConfirmation) {
                    Assert-False (Test-OcrMatch -Text $line -Pattern $laterState -NoSegmentMatch) `
                        "$name must not treat '$line' as past the prompt via '$laterState'"
                }
            }
        }
        $retryActions = @($retry['steps'] | ForEach-Object { [string]$_['action'] })
        Assert-Equal -Expected 'pressKey,waitForSeconds,waitForTextWithNudge,passwdPrompt,passwdPrompt,passwdPrompt,passwdPrompt,passwdPrompt' -Actual ($retryActions -join ',') `
            -Because "$name may recover only the bounded first-login flow, ending at the confirming password entry"
        Assert-Equal -Expected '${hostLabel} login:|Password:|Current password|urrent password:|New password|Retype new password|etype new password:' `
            -Actual (@($retry['steps'] | Where-Object { $_['action'] -eq 'passwdPrompt' } | ForEach-Object { @($_.pattern) -join '|' }) -join '|') `
            -Because "$name must replay from login and never include work after the password may have committed"
    }
}

Describe 'credential rotation -- persist only after a confirmed shell login' {
    BeforeAll {
        # The file-scope lists above exist for -TestCases, which is read during
        # discovery. This block reads them from inside an It instead, and a
        # discovery-time variable is not in scope there -- it arrives as $null,
        # which makes the guard enumerate nothing and pass while checking no
        # file at all. Re-derive at run time so what is asserted is the tree.
        $sequenceRoot = Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSCommandPath)))) 'framework/runner/sequences'
        $script:runtimeSequenceFile = @(Get-ChildItem -Path $sequenceRoot -Filter '*.yml' -File)
        $script:runtimeExpectedPasswordPath = @(
            'start.guest.amazon.linux.2023.yml'
            'start.guest.ubuntu.server.24.yml'
            'start.guest.ubuntu.server.24.macos.utm.yml'
            'start.guest.ubuntu.server.26.yml'
            'start.guest.ubuntu.server.26.macos.utm.yml'
            'start.guest.ubuntu.server.24.ssh.yml'
            'start.guest.ubuntu.server.24.ssh.macos.utm.yml'
            'start.guest.ubuntu.server.26.ssh.yml'
            'start.guest.ubuntu.server.26.ssh.macos.utm.yml'
        ) | ForEach-Object { [IO.Path]::GetFullPath((Join-Path $sequenceRoot $_)) } | Sort-Object

        if ($script:runtimeSequenceFile.Count -lt 3) {
            throw "Expected the start sequences under $sequenceRoot, found $($script:runtimeSequenceFile.Count)."
        }
    }

    It 'confines SetPassword to the password-rotating start sequences' {
        $allFrameworkSequenceFile = $script:runtimeSequenceFile
        $expectedPasswordSequencePath = $script:runtimeExpectedPasswordPath
        $inlineWrites = @($allFrameworkSequenceFile | Where-Object {
                (Get-Content -Raw -LiteralPath $_.FullName) -match '\$\{ext:authentication\.SetPassword\('
            })
        Assert-Equal -Expected 0 -Actual $inlineWrites.Count `
            -Because 'an inline extension expression would persist a password without the post-login write guard'

        $actual = @(foreach ($file in $allFrameworkSequenceFile) {
                $sequence = Read-SequenceFile -Path $file.FullName -NoCache
                $records = if ($sequence -is [System.Collections.IDictionary] -and $sequence.Contains('steps')) {
                    @(Get-SequenceStepRecord -Steps ($sequence['steps']))
                } else { @() }
                if ($records | Where-Object {
                        $_.Step['action'] -eq 'callExtension' -and $_.Step['method'] -eq 'authentication.SetPassword'
                    }) {
                    [IO.Path]::GetFullPath($file.FullName)
                }
            })
        $actual = @($actual | Sort-Object)
        Assert-Equal -Expected ($expectedPasswordSequencePath -join "`n") -Actual ($actual -join "`n") `
            -Because 'adding or removing a password commit requires an explicit review of its post-login confirmation'
    }

    It 'commits the rotated password only after an SSH login proved it in <name>' -TestCases $sshPasswordSequenceCase {
        param($name, $path)
        $sequence = Read-SequenceFile -Path $path -NoCache
        $records = @(Get-SequenceStepRecord -Steps @($sequence['steps']))
        $indexOf = { param($predicate) for ($i = 0; $i -lt $records.Count; $i++) { if (& $predicate $records[$i].Step) { return $i } }; return -1 }

        $commits = @($records | Where-Object {
                $_.Step['action'] -eq 'callExtension' -and $_.Step['method'] -eq 'authentication.SetPassword'
            })
        Assert-Equal -Expected 1 -Actual $commits.Count -Because "$name commits the password once"
        Assert-StringEqual -Expected '${newPassword}' -Actual ([string]$commits[0].Step['args']['NewPassword'])

        $rotate = & $indexOf { param($s) $s['action'] -eq 'sshWaitReady' -and $s['currentPassword'] -eq '${currentPassword}' -and $s['newPassword'] -eq '${newPassword}' }
        $proof = & $indexOf { param($s) $s['action'] -eq 'sshExec' }
        $commit = & $indexOf { param($s) $s['action'] -eq 'callExtension' -and $s['method'] -eq 'authentication.SetPassword' }
        Assert-True ($rotate -ge 0) "$name rotates the expired password in sshWaitReady"
        Assert-True ($proof -gt $rotate) "$name proves the rotated login with an sshExec after the rotation"
        Assert-True ($commit -gt $proof) "$name commits the password only after that login"
    }

    It 'puts the sole SetPassword call after the computed shell token in <name>' -TestCases $passwordSequenceCase {
        param($name, $path)
        $sequence = Read-SequenceFile -Path $path -NoCache
        $steps = @($sequence['steps'])
        $records = @(Get-SequenceStepRecord -Steps $steps)

        $commits = @($records | Where-Object {
                $_.Step['action'] -eq 'callExtension' -and $_.Step['method'] -eq 'authentication.SetPassword'
            })
        $tokenInputs = @($records | Where-Object {
                $_.Depth -eq 0 -and $_.Step['action'] -eq 'typeTextAndPressEnter' -and
                $_.Step['text'] -eq ' echo yuruna_$(seq -s '''' 1 9)_ok'
            })
        $tokenWaits = @($records | Where-Object {
                $_.Depth -eq 0 -and $_.Step['action'] -eq 'waitForTextWithNudge' -and
                $_.Step['pattern'] -eq 'yuruna_123456789_ok' -and [bool]$_.Step['freshMatch']
            })
        $loginRetries = @($records | Where-Object {
                $_.Depth -eq 0 -and $_.Step['action'] -eq 'retry' -and
                @($_.Step['stepsAfterVMRestart'] | Where-Object {
                        $_ -is [System.Collections.IDictionary] -and $_['action'] -eq 'waitForAndEnter'
                    }).Count -eq 1 -and
                @($_.Step['steps'] | Where-Object { $_['action'] -eq 'waitForTextWithNudge' }).Count -eq 1
            })
        $postProvisionRetries = @($records | Where-Object {
                $_.Depth -eq 0 -and $_.Step['action'] -eq 'retry' -and
                $_.Step['description'] -like 'Wait for post-provision login prompt*'
            })
        $rotationRetries = @($records | Where-Object {
                $_.Depth -eq 0 -and $_.Step['action'] -eq 'retry' -and
                @($_.Step['steps'] | Where-Object { $_['action'] -eq 'passwdPrompt' -and $_['text'] -eq '${newPassword}' }).Count -ge 2
            })
        $loginPasswordPrompts = @($records | Where-Object {
                $_.Step['action'] -eq 'passwdPrompt' -and $_.Step['pattern'] -eq 'Password:'
            })
        $passwordPrompts = @($records | Where-Object { $_.Step['action'] -eq 'passwdPrompt' })
        $newPasswordPrompts = @($passwordPrompts | Where-Object { $_.Step['text'] -eq '${newPassword}' })

        Assert-Equal -Expected 1 -Actual $commits.Count -Because "$name must have exactly one password commit"
        Assert-Equal -Expected 0 -Actual $commits[0].Depth -Because "$name must not commit from inside the retry block"
        if ($name -like '*ubuntu*') {
            Assert-Equal -Expected 1 -Actual $loginRetries.Count -Because "$name must retain exactly one pre-login installer retry"
            Assert-Equal -Expected 1 -Actual $postProvisionRetries.Count `
                -Because "$name must recover a post-provision ARM64 Hyper-V boot livelock"
            Assert-Equal -Expected 1 -Actual $rotationRetries.Count `
                -Because "$name must recover an untyped display stall through the bounded first-login retry"
            Assert-Equal -Expected 5 -Actual @($passwordPrompts | Where-Object { $_.Depth -eq 1 -and $_.TopIndex -eq $loginRetries[0].TopIndex }).Count `
                -Because "$name must replay the complete uncommitted prompt flow from login"
            Assert-Equal -Expected 2 -Actual $newPasswordPrompts.Count -Because "$name must retain its new/retype-password rotation"
            $rotation = $rotationRetries[0].Step
            Assert-Equal -Expected 'coldPowerCycle' -Actual ([string]$rotation.restartVMBeforeRetry) `
                -Because "$name must use the evidence-first recovery that refuses an input-phase failure"
            Assert-Equal -Expected 3 -Actual ([int]$rotation.maxAttempts) -Because "$name must keep first-login recovery bounded"
            Assert-Equal -Expected 'pressKey,waitForSeconds,waitForTextWithNudge,passwdPrompt,passwdPrompt,passwdPrompt,passwdPrompt,passwdPrompt' `
                -Actual (@($rotation.steps | ForEach-Object { $_.action }) -join ',') `
                -Because "$name must end the restartable block at the confirming entry, before any post-commit work"
            Assert-Equal -Expected 'Retype new password|etype new password:' -Actual (@($rotation.steps[-1].pattern) -join '|') `
                -Because "$name must never replay a later step after PAM may have committed the new password"
            Assert-True ($loginRetries[0].TopIndex -lt $tokenInputs[0].TopIndex) "$name must observe the shell token outside credential recovery"
            Assert-True ($commits[0].TopIndex -lt $postProvisionRetries[0].TopIndex) `
                "$name must not make the post-provision VM restartable before password success is committed"

            $postRetry = $postProvisionRetries[0].Step
            Assert-Equal -Expected 3 -Actual ([int]$postRetry['maxAttempts']) `
                -Because "$name must bound post-provision startup recovery"
            Assert-Equal -Expected 'coldPowerCycle' -Actual ([string]$postRetry['restartVMBeforeRetry']) `
                -Because "$name must recover post-provision startup on every supported host"
            Assert-Equal -Expected 'waitForSeconds' -Actual (@($postRetry['stepsAfterVMRestart'] | ForEach-Object { [string]$_['action'] }) -join ',') `
                -Because "$name must only settle the console after a post-provision cold restart"
            Assert-Equal -Expected 'waitForTextWithNudge' -Actual (@($postRetry['steps'] | ForEach-Object { [string]$_['action'] }) -join ',') `
                -Because "$name must retry only the installed login wait, never provisioning or credentials"
        } else {
            Assert-Equal -Expected 0 -Actual $rotationRetries.Count `
                -Because "$name must never replay password mutation after PAM accepts it"
            Assert-Equal -Expected 0 -Actual @($passwordPrompts | Where-Object { $_.Depth -ne 0 }).Count `
                -Because "$name must keep every password mutation outside retry"
            Assert-Equal -Expected 2 -Actual $newPasswordPrompts.Count -Because "$name must retain its new/retype-password rotation"
            Assert-True ($newPasswordPrompts[-1].TopIndex -lt $tokenInputs[0].TopIndex) `
                "$name computes the token before password rotation finishes"
        }
        Assert-Equal -Expected 1 -Actual $tokenInputs.Count -Because "$name must ask a live shell to compute the confirmation token"
        Assert-Equal -Expected 1 -Actual $tokenWaits.Count -Because "$name must freshly observe the computed confirmation token"
        Assert-True ($tokenInputs[0].TopIndex -lt $tokenWaits[0].TopIndex) "$name waits for the token before asking the shell to produce it"
        Assert-True ($tokenWaits[0].TopIndex -lt $commits[0].TopIndex) "$name persists the new password before login success is confirmed"
        Assert-True (@($loginPasswordPrompts | Where-Object { $_.Step['text'] -ne '${currentPassword}' }).Count -eq 0) `
            "$name must not try both old and new passwords at the login prompt"
    }

    It 'fails promptly when rotation is rejected in <name>' -TestCases $passwordSequenceCase {
        param($name, $path)
        $sequence = Read-SequenceFile -Path $path -NoCache
        $records = @(Get-SequenceStepRecord -Steps $sequence['steps'])
        $loginWait = @($records | Where-Object {
                $_.Step['action'] -in @('waitForText', 'waitForTextWithNudge') -and
                $_.Step['pattern'] -like '*login:'
            }) | Select-Object -First 1
        $tokenWait = @($records | Where-Object {
                $_.Step['action'] -eq 'waitForTextWithNudge' -and $_.Step['pattern'] -eq 'yuruna_123456789_ok'
            }) | Select-Object -First 1
        Assert-True ($null -ne $loginWait -and $null -ne $tokenWait) "$name needs login and shell-confirmation waits"
        foreach ($failure in 'passwords do not match', 'Authentication token manipulation error') {
            Assert-True (@($loginWait.Step['failurePatterns']) -contains $failure) "$name must recognize rejected rotation on a retry"
            Assert-True (@($tokenWait.Step['failurePatterns']) -contains $failure) "$name must recognize rejected rotation before persisting the password"
        }
        Assert-True (@($tokenWait.Step['failurePatterns']) -contains 'BAD PASSWORD: The password fails the dictionary check') `
            "$name must retain the specific dictionary rejection"
        foreach ($wait in $loginWait, $tokenWait) {
            Assert-True (@($wait.Step['failurePatterns']) -notcontains 'BAD PASSWORD') "$name must not match unrelated OCR fragments"
            Assert-True (@($wait.Step['failurePatterns']) -notcontains 'Login incorrect') "$name must allow recovery from a failed login attempt"
        }
    }

    It 'bounds the initial password wait before retrying login in <name>' -TestCases $passwordSequenceCase {
        param($name, $path)
        $sequence = Read-SequenceFile -Path $path -NoCache
        $prompts = @(Get-SequenceStepRecord -Steps $sequence['steps'] | Where-Object {
                $_.Step['action'] -eq 'passwdPrompt' -and $_.Step['pattern'] -eq 'Password:'
            })
        Assert-Equal -Expected 1 -Actual $prompts.Count -Because "$name needs one initial password prompt"
        $prompt = $prompts[0].Step
        Assert-Equal -Expected 30 -Actual $prompt['timeoutSeconds'] -Because "$name should retry a lost username promptly"
        Assert-True ([bool]$prompt['sinceStepStart']) "$name must not reuse a prior password prompt"
        foreach ($failure in 'BdsDxe:', 'GNU GRUB') {
            Assert-True (@($prompt['failurePatterns']) -contains $failure) "$name must stop typing credentials at a rebooting guest"
        }
    }
}

Describe 'console workload login confirmation' {
    It 'requires a computed shell token before installing on every Linux guest' {
        foreach ($guest in 'amazon.linux.2023', 'ubuntu.server.24', 'ubuntu.server.26') {
            $path = Join-Path $repoRoot "framework/runner/sequences/workload.guest.$guest.yml"
            $sequence = Read-SequenceFile -Path $path -NoCache
            $records = @(Get-SequenceStepRecord -Steps $sequence['steps'])
            $inputs = @($records | Where-Object {
                    $_.Step['action'] -eq 'typeTextAndPressEnter' -and
                    $_.Step['text'] -eq ' echo yuruna_$(seq -s '''' 1 9)_ok'
                })
            $waits = @($records | Where-Object {
                    $_.Step['action'] -eq 'waitForTextWithNudge' -and $_.Step['pattern'] -eq 'yuruna_123456789_ok' -and
                    [bool]$_.Step['freshMatch']
                })
            Assert-Equal -Expected 1 -Actual $inputs.Count -Because "$guest must ask a shell to compute the token"
            Assert-Equal -Expected 1 -Actual $waits.Count -Because "$guest must observe the token"
            Assert-True ($inputs[0].TopIndex -lt $waits[0].TopIndex) "$guest must compute before matching"
        }
    }

    It 'bounds harmless shell-probe nudges before password persistence or workload execution' {
        foreach ($kind in 'start', 'workload') {
            foreach ($guest in 'amazon.linux.2023', 'ubuntu.server.24', 'ubuntu.server.26') {
                $sequence = Read-SequenceFile -Path (Join-Path $repoRoot "framework/runner/sequences/$kind.guest.$guest.yml") -NoCache
                $probes = @(Get-SequenceStepRecord -Steps $sequence['steps'] | Where-Object {
                    $_.Step['pattern'] -eq 'yuruna_123456789_ok'
                })
                $probes | Should -HaveCount 1
                $probe = $probes[0].Step
                $probe['action'] | Should -Be 'waitForTextWithNudge'
                $probe['nudgeKey'] | Should -Be 'Enter'
                $probe['nudgeIntervalSeconds'] | Should -Be 15
                $probe['timeoutSeconds'] | Should -Be 90
                $probe['freshMatch'] | Should -BeTrue
            }
        }
    }

    It 'does not put the Amazon install success token in the command echo' {
        $path = Join-Path $repoRoot 'framework/runner/sequences/workload.guest.amazon.linux.2023.yml'
        $sequence = Read-SequenceFile -Path $path -NoCache
        $records = @(Get-SequenceStepRecord -Steps $sequence['steps'])
        $install = @($records | Where-Object {
                $_.Step['action'] -eq 'typeTextAndPressEnter' -and $_.Step['text'] -like '*groupinstall*'
            }) | Select-Object -First 1
        Assert-True ($null -ne $install) 'the Desktop install command must exist'
        Assert-True ($install.Step['text'] -notlike '*DESKTOP_INSTALL_DONE*') 'typing the command cannot prove it succeeded'
        Assert-True ($install.Step['text'] -like '*&& echo*') 'only successful installation may emit its confirmation'
    }
}

Describe 'Windows answer-file computer names' {
    BeforeAll {
        Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.GuestSeed.psm1') -Force -DisableNameChecking
    }

    It 'renders <Name> as <Expected> on <Platform>' -ForEach @(
        foreach ($platform in @('ubuntu.kvm', 'macos.utm', 'windows.hyper-v')) {
            foreach ($case in @(
                @{ Name = 'guest-01'; Expected = 'guest-01' },
                @{ Name = 'ABCDEFGHIJKLMNO'; Expected = 'ABCDEFGHIJKLMNO' },
                @{ Name = 'test-guest.windows.11-01'; Expected = '*' },
                @{ Name = 'guest.example'; Expected = '*' },
                @{ Name = '123456'; Expected = '*' },
                @{ Name = 'guest one'; Expected = '*' },
                @{ Name = ("`u{6e2c}`u{8a66}" * 3); Expected = '*' }
            )) { @{ Platform = $platform; Name = $case.Name; Expected = $case.Expected } }
        }
    ) {
        $source = Join-Path $repoRoot "framework/host/$Platform/guest.windows.11/New-GuestVM.ps1"
        $ast = [Management.Automation.Language.Parser]::ParseFile($source, [ref]$null, [ref]$null)
        $assignment = $ast.Find({
            param($node)
            $node -is [Management.Automation.Language.AssignmentStatementAst] -and
                $node.Right.Extent.Text.Contains('COMPUTERNAME_PLACEHOLDER')
        }, $true)
        $assignment | Should -Not -BeNullOrEmpty
        $template = Join-Path (Split-Path -Parent $source) 'vmconfig/autounattend.xml'
        $bootstrap = @{ EncodedCommand = 'fixture-bootstrap' }
        $variables = @{ VMName = $Name; autoTemplate = $template; AnswerFileTemplate = $template
            guestBootstrap = $bootstrap; answerArch = 'amd64' }
        foreach ($variable in $variables.GetEnumerator()) { Set-Variable -Name $variable.Key -Value $variable.Value }
        $rendered = [xml](& ([scriptblock]::Create($assignment.Right.Extent.Text)))
        $computerNames = @($rendered.SelectNodes('//*[local-name()="ComputerName"]'))
        $computerNames.Count | Should -Be 1
        $computerNames[0].InnerText | Should -BeExactly $Expected
    }
}
