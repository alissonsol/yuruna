<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4253a1e0-9103-4f16-8461-710adf91da65
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test host-repair rung declaration pester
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
    Test.HostRepair's pure and near-pure surface: the ladder declaration and
    its executor honesty, ceilings, the protocol file, the capability summary,
    the budget, the verdict table and exit codes, wire codes, relaunch and
    worker argument vectors, the command closure and module set, context and
    identity resolution, the non-destructive listener start, and source guards
    over the repair files. No driver is imported; nothing here touches the
    operator's private state.
#>

BeforeAll {
    $here = Split-Path -Parent $PSCommandPath
    $script:RepoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $here))
    Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    # The private state root and the runner gate resolve under $HOME; a scratch
    # home keeps this suite and every process it starts off the operator's own.
    $script:TestHome = Enter-YurunaTestHome
    Get-Module Test.HostRepair, Test.HostOperationJournal, Yuruna.Host, default | Remove-Module -Force -ErrorAction SilentlyContinue
    Import-Module (Join-Path $script:RepoRoot 'framework/automation/Yuruna.Common.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $here 'Test.SingleFlightLock.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $here 'Test.CriticalRecord.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $here 'Test.HostOperationJournal.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $here 'Test.HostRepair.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $here 'Test.HostDetection.psm1') -Global -DisableNameChecking
    $script:ModulePath = Join-Path $here 'Test.HostRepair.psm1'
    $script:IntentPath = Join-Path $here 'Test.HostOperationJournal.psm1'
    $script:EntryPath = Join-Path $script:RepoRoot 'operate/lab/Invoke-HostRepair.ps1'
    $script:Pwsh = (Get-Process -ID $PID).Path
    $script:AllHostPlatforms = @('host.macos.utm', 'host.ubuntu.kvm', 'host.windows.hyper-v')
    $script:ExpectedNames = @('probe', 'reclaim', 'start-if-stopped', 'restart-if-hung', 'restart-broker', 'reapply-settings', 'reinstall', 'reboot')
    $script:Created = [System.Collections.Generic.List[string]]::new()
    # One temp directory per run (TMPDIR decides where), removed in AfterAll.
    $script:ScratchBase = New-YurunaTestTempDir -Prefix 'yuruna-host-repair'
    # macOS exposes its temp directory through /var -> /private/var. The
    # context resolver returns canonical paths, including the fixture root.
    $script:ScratchBase = (Resolve-YurunaCanonicalPath -Path $script:ScratchBase).Path
    $script:Created.Add($script:ScratchBase)

    function New-ScratchDir {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Test fixture: creates a scratch directory under the private test area.')]
        param([string]$Prefix = 'hr')
        $dir = Join-Path $script:ScratchBase ($Prefix + '-' + [Guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $dir -Force
        $script:Created.Add($dir)
        $dir
    }

    function Set-IntentHome {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Test fixture: points the journal module at a scratch home.')]
        param([string]$Path)
        & (Get-Module Test.HostOperationJournal) { param($h) $script:HostOperationHomePath = $h } $Path
    }

    function Get-ExportedFunctionName {
        param([Parameter(Mandatory)][string]$Path)
        $ast = Get-YurunaTestFileAst -Path $Path
        $defined = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
        $exported = @($ast.FindAll({
                    param($n)
                    $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Export-ModuleMember'
                }, $true) | ForEach-Object { $_.Extent.Text })
        $exportText = $exported -join ' '
        @($defined | Where-Object { $exportText -match ('(?<![A-Za-z0-9-])' + [regex]::Escape($_) + '(?![A-Za-z0-9-])') })
    }

    function Get-TestBudget {
        param([long]$Now = 5000000000000)
        $tick = $Now
        New-HostRepairBudget -ClockTicks { $tick }.GetNewClosure()
    }
}

AfterAll {
    foreach ($dir in $script:Created) { Remove-YurunaTestTempDir $dir }
    Exit-YurunaTestHome $script:TestHome
}

BeforeDiscovery {
    Import-Module (Join-Path $PSScriptRoot 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    $script:SymlinkPermitted = $false
    $probeRoot = New-YurunaTestTempDir -Prefix 'yuruna-link-probe'
    try {
        $null = New-Item -ItemType Directory -Path (Join-Path $probeRoot 'target') -Force
        $null = New-Item -ItemType SymbolicLink -Path (Join-Path $probeRoot 'link') -Target (Join-Path $probeRoot 'target') -ErrorAction Stop
        $script:SymlinkPermitted = $true
    } catch {
        $script:SymlinkPermitted = $false
    } finally {
        Remove-YurunaTestTempDir $probeRoot
    }
}

Describe 'Get-VirtualizationRepairRung: shape and completeness' {
    It 'returns all eight rungs, in order, for every supported host platform' {
        foreach ($hostPlatform in $script:AllHostPlatforms) {
            $rungs = @(Get-VirtualizationRepairRung -HostPlatform $hostPlatform)
            Assert-Equal 8 $rungs.Count "$hostPlatform declares every rung, unavailable ones included"
            Assert-Equal ($script:ExpectedNames -join ',') (@($rungs.Name) -join ',')
            Assert-Equal '0,1,2,3,4,5,6,7' (@($rungs.Order) -join ',')
        }
    }

    It 'never unrolls to a scalar for a single-element filter' {
        $probeOnly = @(Get-VirtualizationRepairRung -HostPlatform 'host.macos.utm' | Where-Object { $_.Name -eq 'probe' })
        Assert-Equal 1 $probeOnly.Count
        Assert-Equal 'probe' $probeOnly[0].Name
    }

    It 'refuses an unrecognized host platform rather than silently returning nothing' {
        Assert-Throw { Get-VirtualizationRepairRung -HostPlatform 'host.not-a-real-platform' }
    }

    It 'carries every field with its type, and a code and rendered reason exactly when unavailable' {
        $known = @('runner-restart-unqualified', 'gui-launch-unqualified', 'vmms-start-unqualified', 'utm-restart-unqualified', 'daemon-layout-unqualified',
            'provider-recipe-missing', 'broker-recipe-missing', 'modular-daemon-recipe-missing', 'settings-recipe-unsafe', 'package-recovery-unqualified',
            'unsupported-on-platform', 'no-reboot-supervision', 'not-implemented', 'lock-unqualified')
        foreach ($hostPlatform in $script:AllHostPlatforms) {
            foreach ($rung in @(Get-VirtualizationRepairRung -HostPlatform $hostPlatform)) {
                Assert-True ($rung.Name -is [string] -and $rung.Order -is [int] -and $rung.Destructive -is [bool])
                Assert-True ($rung.RequiresElevation -is [bool] -and $rung.RequiresSession -is [bool] -and $rung.EstimatedSeconds -is [int] -and $rung.Available -is [bool])
                if ($rung.Available) {
                    Assert-Null $rung.UnavailableCode "$hostPlatform/$($rung.Name)"
                    Assert-Null $rung.UnavailableReason "$hostPlatform/$($rung.Name)"
                } else {
                    Assert-True ($rung.UnavailableCode -in $known) "$hostPlatform/$($rung.Name) code $($rung.UnavailableCode)"
                    Assert-True ([bool]$rung.UnavailableReason) "$hostPlatform/$($rung.Name) must say why"
                }
            }
        }
    }

    It 'has a catalog message for every unavailable code and every operator action' {
        $catalog = (Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'framework/localization/catalogs/en-US/runner.json') | ConvertFrom-Json -AsHashtable)['messages']
        $reasonKeys = & (Get-Module Test.HostRepair) { $script:HostRepairRungReasonKey }
        $actionKeys = & (Get-Module Test.HostRepair) { $script:HostRepairActionKey }
        foreach ($key in @($reasonKeys.Values) + @($actionKeys.Values)) { Assert-True $catalog.ContainsKey($key) "missing catalog key $key" }
        Assert-Equal 14 $reasonKeys.Count
        Assert-Equal 7 $actionKeys.Count
    }
}

Describe 'Get-VirtualizationRepairRung: the declaration and its executor honesty' {
    It 'declares the table this release ships, with every qualification granted' {
        Mock -ModuleName Test.HostRepair Get-YurunaSingleFlightLockQualification { [pscustomobject]@{ PlatformQualified = $true } }
        Mock -ModuleName Test.HostRepair Get-YurunaRunnerProtocolCapability { [pscustomobject]@{ Available = $true } }
        $expected = @{
            'host.macos.utm'       = 'available,available,gui-launch-unqualified,utm-restart-unqualified,broker-recipe-missing,settings-recipe-unsafe,package-recovery-unqualified,no-reboot-supervision'
            'host.ubuntu.kvm'      = 'available,available,available,daemon-layout-unqualified,modular-daemon-recipe-missing,settings-recipe-unsafe,unsupported-on-platform,no-reboot-supervision'
            'host.windows.hyper-v' = 'available,available,available,provider-recipe-missing,unsupported-on-platform,settings-recipe-unsafe,unsupported-on-platform,no-reboot-supervision'
        }
        foreach ($hostPlatform in $script:AllHostPlatforms) {
            $codes = @(Get-VirtualizationRepairRung -HostPlatform $hostPlatform | ForEach-Object { if ($_.Available) { 'available' } else { $_.UnavailableCode } })
            Assert-Equal $expected[$hostPlatform] ($codes -join ',') $hostPlatform
        }
        $kvm = @(Get-VirtualizationRepairRung -HostPlatform host.ubuntu.kvm)
        Assert-True $kvm[2].RequiresElevation 'the KVM start rung runs sudo -n'
        Assert-Equal 60 $kvm[2].EstimatedSeconds
        Assert-True (@(Get-VirtualizationRepairRung -HostPlatform host.macos.utm)[1].RequiresSession) 'a restarted macOS runner drives UTM from the desktop session'
    }

    It 'makes every rung above the probe unavailable where the repair lock is unqualified' {
        Mock -ModuleName Test.HostRepair Get-YurunaSingleFlightLockQualification { [pscustomobject]@{ PlatformQualified = $false } }
        Mock -ModuleName Test.HostRepair Get-YurunaRunnerProtocolCapability { [pscustomobject]@{ Available = $true } }
        $kvm = @(Get-VirtualizationRepairRung -HostPlatform host.ubuntu.kvm)
        Assert-True $kvm[0].Available 'the probe mutates nothing'
        Assert-Equal 'lock-unqualified' $kvm[1].UnavailableCode
        Assert-Equal 'lock-unqualified' $kvm[2].UnavailableCode
    }

    It 'makes reclaim unavailable where the runner protocol is unqualified or not loaded' {
        Mock -ModuleName Test.HostRepair Get-YurunaSingleFlightLockQualification { [pscustomobject]@{ PlatformQualified = $true } }
        Mock -ModuleName Test.HostRepair Get-YurunaRunnerProtocolCapability { [pscustomobject]@{ Available = $false } }
        Assert-Equal 'runner-restart-unqualified' (@(Get-VirtualizationRepairRung -HostPlatform host.ubuntu.kvm)[1]).UnavailableCode
        Mock -ModuleName Test.HostRepair Get-HostRepairCommand { $null } -ParameterFilter { $Name -eq 'Get-YurunaRunnerProtocolCapability' }
        Assert-Equal 'runner-restart-unqualified' (@(Get-VirtualizationRepairRung -HostPlatform host.ubuntu.kvm)[1]).UnavailableCode
    }

    It 'gives every available rung an executor defined in the module and every command it needs defined and exported in its source' {
        $moduleFunctions = @((Get-YurunaTestFileAst -Path $script:ModulePath).FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
        $executors = & (Get-Module Test.HostRepair) { $script:HostRepairRungExecutor }
        $findings = [System.Collections.Generic.List[string]]::new()
        foreach ($hostPlatform in $script:AllHostPlatforms) {
            foreach ($rung in @(Get-VirtualizationRepairRung -HostPlatform $hostPlatform | Where-Object { $_.Available })) {
                $executor = $executors[$rung.Name]
                if (-not $executor -or $executor -notin $moduleFunctions) { $findings.Add("$hostPlatform/$($rung.Name): no executor"); continue }
                foreach ($row in @(Get-HostRepairRequiredCommand -HostPlatform $hostPlatform -Rung $rung.Name | Where-Object { $_.Rung -eq $rung.Name })) {
                    $source = Join-Path $script:RepoRoot $row.Source
                    if (-not (Test-Path -LiteralPath $source)) { $findings.Add("$hostPlatform/$($rung.Name): $($row.Source) missing"); continue }
                    if ($row.Name -notin @(Get-ExportedFunctionName -Path $source)) { $findings.Add("$hostPlatform/$($rung.Name): $($row.Name) not exported by $($row.Source)") }
                }
            }
        }
        Assert-NoFinding $findings.ToArray() 'an available rung must be executable'
    }

    It 'builds the macOS restart executor although the rung stays unavailable, so enabling it is a declaration change' {
        $executors = & (Get-Module Test.HostRepair) { $script:HostRepairRungExecutor }
        Assert-Equal 'Restart-UnresponsiveUtm' $executors['restart-if-hung']
        Assert-NotNull (& (Get-Module Test.HostRepair) { Get-Command Restart-UnresponsiveUtm -CommandType Function })
        $row = @(Get-VirtualizationRepairRung -HostPlatform host.macos.utm | Where-Object { $_.Name -eq 'restart-if-hung' })[0]
        Assert-False $row.Available
        Assert-Equal 'utm-restart-unqualified' $row.UnavailableCode
        foreach ($name in @('Restart-UtmApplication', 'Resume-YurunaServiceVM', 'Resolve-UtmctlExecutable')) {
            Assert-True ($name -in @(Get-ExportedFunctionName -Path (Join-Path $script:RepoRoot 'framework/host/macos.utm/modules/Yuruna.Host.psm1'))) "the macOS driver exports $name"
        }
    }
}

Describe 'Get-HostRepairRungCeiling' {
    It 'maps restart to order 4 and full to 6, and MaxRung only lowers it' {
        $restart = Get-HostRepairRungCeiling -HostPlatform host.ubuntu.kvm -Tier restart
        Assert-True $restart.Valid
        Assert-Equal 4 $restart.CeilingOrder
        Assert-Equal 'restart-broker' $restart.CeilingName
        Assert-Equal 6 (Get-HostRepairRungCeiling -HostPlatform host.ubuntu.kvm -Tier full).CeilingOrder
        Assert-Equal 2 (Get-HostRepairRungCeiling -HostPlatform host.ubuntu.kvm -Tier restart -MaxRung start-if-stopped).CeilingOrder
        $reboot = Get-HostRepairRungCeiling -HostPlatform host.ubuntu.kvm -Tier restart -MaxRung reboot
        Assert-Equal 4 $reboot.CeilingOrder 'a ceiling above the tier clamps to the tier'
        Assert-Equal 6 (Get-HostRepairRungCeiling -HostPlatform host.ubuntu.kvm -Tier full -MaxRung reboot).CeilingOrder 'reboot belongs to no tier'
    }

    It 'refuses an unknown rung, tier or host' {
        Assert-Equal 'unknown-rung' (Get-HostRepairRungCeiling -HostPlatform host.ubuntu.kvm -Tier restart -MaxRung everything).Reason
        Assert-Equal 'unknown-tier' (Get-HostRepairRungCeiling -HostPlatform host.ubuntu.kvm -Tier forever).Reason
        Assert-Equal 'unsupported-host' (Get-HostRepairRungCeiling -HostPlatform host.nope -Tier restart).Reason
    }

    It 'matches the entry script: its -MaxRung set is the declared ladder' {
        $param = @((Get-YurunaTestFileAst -Path $script:EntryPath).FindAll({ param($n) $n -is [System.Management.Automation.Language.ParameterAst] -and $n.Name.VariablePath.UserPath -eq 'MaxRung' }, $true))[0]
        $set = @($param.Attributes | Where-Object { $_.TypeName.Name -eq 'ValidateSet' })[0]
        $values = @($set.PositionalArguments | ForEach-Object { $_.Value })
        Assert-Equal ($script:ExpectedNames -join ',') ($values -join ',')
    }
}

Describe 'Get-HostRepairProtocolVersion' {
    It 'reads version 1 from the checkout' {
        $version = Get-HostRepairProtocolVersion -RepoRoot $script:RepoRoot
        Assert-True $version.Valid
        Assert-Equal 1 $version.Version
        Assert-Equal '1' ([IO.File]::ReadAllText((Join-Path $script:RepoRoot 'framework/runner/host-repair.protocol-version')).Trim())
    }

    It 'reports missing, malformed and mismatched declarations' {
        $root = New-ScratchDir -Prefix 'proto'
        $null = New-Item -ItemType Directory -Path (Join-Path $root 'framework/runner')
        Assert-Equal 'missing' (Get-HostRepairProtocolVersion -RepoRoot $root).Reason
        [IO.File]::WriteAllText((Join-Path $root 'framework/runner/host-repair.protocol-version'), 'one')
        Assert-Equal 'malformed' (Get-HostRepairProtocolVersion -RepoRoot $root).Reason
        [IO.File]::WriteAllText((Join-Path $root 'framework/runner/host-repair.protocol-version'), "2`n")
        $mismatch = Get-HostRepairProtocolVersion -RepoRoot $root
        Assert-Equal 'mismatch' $mismatch.Reason
        Assert-Equal 2 $mismatch.Version
    }
}

Describe 'Get-HostRepairCapability' {
    BeforeAll {
        function New-JournalFixture {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test fixture: creates scratch files under the private test area.')]
            param([object[]]$Request = @())
            $dir = New-ScratchDir -Prefix 'cap'
            $path = Join-Path $dir 'host-operation.journal'
            $payload = [ordered]@{ schemaVersion = 2; writtenUtc = ''; owner = $null; requests = [object[]]$Request; reservations = @(); tombstones = @() }
            $null = Write-YurunaCriticalRecord -Path $path -Kind 'host-operation.request-journal' -Payload $payload -ExpectedGeneration 0 -Confirm:$false
            $path
        }
    }

    It 'has exactly the five wire keys and stays small' {
        $summary = Get-HostRepairCapability -HostPlatform host.ubuntu.kvm -RepoRoot $script:RepoRoot -JournalPath (Join-Path (New-ScratchDir -Prefix 'cap') 'absent.journal')
        Assert-Equal 'protocol,availability,ceiling,reason,state' (@($summary.Keys) -join ',')
        Assert-True ((ConvertTo-Json -InputObject $summary -Compress).Length -le 256)
        Assert-Equal 'idle' $summary.state
    }

    It 'advertises only the qualified repair ceiling for each platform' {
        Mock -ModuleName Test.HostRepair Get-YurunaSingleFlightLockQualification { [pscustomobject]@{ PlatformQualified = $true } }
        Mock -ModuleName Test.HostRepair Get-YurunaRunnerProtocolCapability { [pscustomobject]@{ Available = $true } }
        $journal = Join-Path (New-ScratchDir -Prefix 'cap') 'absent.journal'
        foreach ($hostPlatform in @('host.ubuntu.kvm', 'host.windows.hyper-v')) {
            $qualified = Get-HostRepairCapability -HostPlatform $hostPlatform -RepoRoot $script:RepoRoot -JournalPath $journal
            Assert-Equal 'available' $qualified.availability
            Assert-Equal 'start-if-stopped' $qualified.ceiling
            Assert-Equal '' $qualified.reason
        }
        $other = Get-HostRepairCapability -HostPlatform host.macos.utm -RepoRoot $script:RepoRoot -JournalPath $journal
        Assert-Equal 'available' $other.availability
        Assert-Equal '' $other.reason
        Assert-Equal 'reclaim' $other.ceiling
        Assert-Equal 'unsupported_host' (Get-HostRepairCapability -HostPlatform host.other -RepoRoot $script:RepoRoot -JournalPath $journal).reason
    }

    It 'reports an unreadable protocol file and an unreadable journal' {
        $root = New-ScratchDir -Prefix 'cap'
        Assert-Equal 'protocol_unreadable' (Get-HostRepairCapability -HostPlatform host.ubuntu.kvm -RepoRoot $root -JournalPath (Join-Path $root 'j')).reason
        $bad = Join-Path $root 'bad.journal'
        [IO.File]::WriteAllText($bad, 'garbage')
        $summary = Get-HostRepairCapability -HostPlatform host.ubuntu.kvm -RepoRoot $script:RepoRoot -JournalPath $bad
        Assert-Equal 'journal_unreadable' $summary.reason
        Assert-Equal 'unknown' $summary.state
    }

    It 'reports active and recovery-pending state from the journal' {
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        $running = New-JournalFixture -Request @([ordered]@{ requestId = 'a'; state = 'running'; createdUnixMs = $now; obligations = @() })
        Assert-Equal 'active' (Get-HostRepairCapability -HostPlatform host.ubuntu.kvm -RepoRoot $script:RepoRoot -JournalPath $running).state
        $pending = New-JournalFixture -Request @([ordered]@{ requestId = 'b'; state = 'recovery-pending'; createdUnixMs = $now; obligations = @(@{ id = 'runner'; status = 'armed' }) })
        Assert-Equal 'recovery_pending' (Get-HostRepairCapability -HostPlatform host.ubuntu.kvm -RepoRoot $script:RepoRoot -JournalPath $pending).state
        $old = New-JournalFixture -Request @([ordered]@{ requestId = 'c'; state = 'queued'; createdUnixMs = $now - 3600000; obligations = @() })
        Assert-Equal 'idle' (Get-HostRepairCapability -HostPlatform host.ubuntu.kvm -RepoRoot $script:RepoRoot -JournalPath $old).state 'an expired queued request holds nothing'
    }

    It 'imports with the journal module into a plain runspace with no driver and resolves what the listener calls' {
        $script = @"
`$ErrorActionPreference = 'Stop'
Import-Module '$($script:IntentPath)' -DisableNameChecking
Import-Module '$($script:ModulePath)' -DisableNameChecking
foreach (`$name in 'Get-HostRepairCapability','Request-HostRepairAdmission','Publish-HostRepairQueuedState','New-HostRepairWorkerArgumentList','Get-VirtualizationRepairRung') {
    if (-not (Get-Command `$name -ErrorAction SilentlyContinue)) { 'MISSING ' + `$name }
}
if (Get-Module Yuruna.Host) { 'DRIVER LOADED' }
'DONE'
"@
        $output = @(& $script:Pwsh -NoLogo -NoProfile -NonInteractive -Command $script 2>&1 | ForEach-Object { ([string]$_) -replace '\x1b\[[0-9;]*m', '' } |
                Where-Object { $_ -match '^(MISSING|DRIVER|DONE)' })
        Assert-Equal 'DONE' ($output -join '|')
    }
}

Describe 'budget' {
    It 'gives 60/600/240/15 s phases inside a 915 s total, with ticks above the Int32 range' {
        $budget = Get-TestBudget -Now 5000000000000
        Assert-Equal 5000000915000 $budget.TotalExpiryTick
        Assert-Equal 5000000060000 $budget.PreAdmissionExpiryTick
        Assert-Equal 5000000060000 (Get-HostRepairPhaseDeadline -Budget $budget -Phase PreAdmission).ExpiryTick
        $admitted = Set-HostRepairBudgetAdmitted -Budget $budget
        Assert-Equal 5000000000000 $admitted.AdmittedTick
        Assert-Equal 5000000600000 (Get-HostRepairPhaseDeadline -Budget $admitted -Phase Ladder).ExpiryTick
        Assert-Equal 5000000240000 (Get-HostRepairPhaseDeadline -Budget $admitted -Phase Convergence -StartTick 5000000000000).ExpiryTick
        Assert-Equal 5000000015000 (Get-HostRepairPhaseDeadline -Budget $admitted -Phase Reporting -StartTick 5000000000000).ExpiryTick
    }

    It 'keeps a smaller supplied expiry, clamps a larger one, and never lets pre-admission outlive the total' {
        $tick = [long]5000000000000
        $clock = { $tick }.GetNewClosure()
        $smaller = New-HostRepairBudget -ExpiryTick ($tick + 100000) -PreAdmissionExpiryTick ($tick + 200000) -ClockTicks $clock
        Assert-Equal ($tick + 100000) $smaller.TotalExpiryTick
        Assert-Equal ($tick + 60000) $smaller.PreAdmissionExpiryTick
        Assert-True $smaller.Clamped
        $larger = New-HostRepairBudget -ExpiryTick ($tick + 9999999) -ClockTicks $clock
        Assert-Equal ($tick + 915000) $larger.TotalExpiryTick
        Assert-True $larger.Clamped
        $tiny = New-HostRepairBudget -ExpiryTick ($tick + 10000) -ClockTicks $clock
        Assert-Equal ($tick + 10000) $tiny.PreAdmissionExpiryTick
    }

    It 'never lets a slow admission eat the convergence or reporting reserve' {
        $start = [long]5000000000000
        $current = @{ Now = $start }
        $clock = { $current.Now }.GetNewClosure()
        $budget = New-HostRepairBudget -ClockTicks $clock
        $current.Now = $start + 59000
        $admitted = Set-HostRepairBudgetAdmitted -Budget $budget
        $ladder = (Get-HostRepairPhaseDeadline -Budget $admitted -Phase Ladder).ExpiryTick
        Assert-True ($ladder -le $budget.TotalExpiryTick - 255000) 'the ladder never runs into the reserves'
        $convergence = (Get-HostRepairPhaseDeadline -Budget $admitted -Phase Convergence -StartTick ($start + 700000)).ExpiryTick
        Assert-Equal ($budget.TotalExpiryTick - 15000) $convergence
        Assert-Equal $budget.TotalExpiryTick (Get-HostRepairPhaseDeadline -Budget $admitted -Phase Reporting -StartTick ($start + 910000)).ExpiryTick
    }
}

Describe 'verdict and exit adapter' {
    It 'applies the verdict table in order, first match wins' -ForEach @(
        @{ Name = 'preview'; Facts = @{ Preview = $true; Refused = $true }; Want = 'preview'; Exit = 0 }
        @{ Name = 'disposed'; Facts = @{ Disposed = $true; Refused = $true }; Want = 'disposed'; Exit = 0 }
        @{ Name = 'refused'; Facts = @{ Refused = $true; ExecutionError = $true }; Want = 'refused'; Exit = 1 }
        @{ Name = 'abandoned'; Facts = @{ AttemptsExhausted = $true; ExecutionError = $true }; Want = 'abandoned'; Exit = 2 }
        @{ Name = 'failed'; Facts = @{ ExecutionError = $true; FinalProbeState = 'Unresponsive' }; Want = 'failed'; Exit = 1 }
        @{ Name = 'operator-fixable denial'; Facts = @{ FinalProbeState = 'Undetermined'; FinalProbeReason = 'permission-denied' }; Want = 'refused'; Exit = 1 }
        @{ Name = 'operator-fixable session'; Facts = @{ FinalProbeState = 'Undetermined'; FinalProbeReason = 'no-session' }; Want = 'refused'; Exit = 1 }
        @{ Name = 'operator-fixable client'; Facts = @{ FinalProbeState = 'Undetermined'; FinalProbeReason = 'missing-client' }; Want = 'refused'; Exit = 1 }
        @{ Name = 'undetermined after mutation'; Facts = @{ Mutated = $true; FinalProbeState = 'Undetermined'; FinalProbeReason = 'permission-denied' }; Want = 'still-unresponsive'; Exit = 2 }
        @{ Name = 'still-unresponsive'; Facts = @{ FinalProbeState = 'Unresponsive'; FinalProbeReason = 'timeout' }; Want = 'still-unresponsive'; Exit = 2 }
        @{ Name = 'partial armed'; Facts = @{ Mutated = $true; FinalProbeState = 'Responsive'; ArmedOutstanding = 1 }; Want = 'partial'; Exit = 2 }
        @{ Name = 'partial unconverged'; Facts = @{ FinalProbeState = 'Responsive'; UnconvergedExpectation = 1 }; Want = 'partial'; Exit = 2 }
        @{ Name = 'partial deadline'; Facts = @{ FinalProbeState = 'Responsive'; DeadlineExpired = $true }; Want = 'partial'; Exit = 2 }
        @{ Name = 'partial error after mutation'; Facts = @{ Mutated = $true; ExecutionError = $true; FinalProbeState = 'Responsive' }; Want = 'partial'; Exit = 2 }
        @{ Name = 'repaired'; Facts = @{ Mutated = $true; FinalProbeState = 'Responsive' }; Want = 'repaired'; Exit = 0 }
        @{ Name = 'already-healthy'; Facts = @{ FinalProbeState = 'Responsive' }; Want = 'already-healthy'; Exit = 0 }
    ) {
        $verdict = Get-HostRepairVerdict -Facts $Facts
        Assert-Equal $Want $verdict.Verdict $Name
        Assert-Equal $Exit $verdict.ExitCode $Name
    }

    It 'maps every verdict to 0, 1 or 2 and an unknown verdict to 1' {
        foreach ($pair in @(@('repaired', 0), @('already-healthy', 0), @('preview', 0), @('disposed', 0), @('refused', 1), @('failed', 1), @('partial', 2), @('still-unresponsive', 2), @('abandoned', 2), @('mystery', 1), @('', 1))) {
            Assert-Equal $pair[1] (Get-HostRepairExitCode -Verdict $pair[0]) $pair[0]
        }
    }

    It 'never reports already-healthy after a forced mutation, and derives recovery-pending from armed obligations' {
        Assert-Equal 'repaired' (Get-HostRepairVerdict -Facts @{ Mutated = $true; FinalProbeState = 'Responsive' }).Verdict
        Assert-Equal 'recovery-pending' (Get-HostRepairVerdict -Facts @{ Mutated = $true; FinalProbeState = 'Responsive'; ArmedOutstanding = 2 }).State
        Assert-Equal 'refused' (Get-HostRepairVerdict -Facts @{ Refused = $true }).State
    }
}

Describe 'wire codes and the relaunch and worker vectors' {
    It 'converts private tokens to their wire spelling' {
        Assert-Equal 'already_healthy' (ConvertTo-HostRepairWireCode -Value 'already-healthy')
        Assert-Equal 'network_state_unknown' (ConvertTo-HostRepairWireCode -Value 'network-state-unknown')
        Assert-Equal 'helpers_without_app' (ConvertTo-HostRepairWireCode -Value 'helpers-without-app')
        Assert-Equal 'preview' (ConvertTo-HostRepairWireCode -Value 'Preview')
        Assert-Equal '' (ConvertTo-HostRepairWireCode -Value $null)
    }

    It 'forwards scalars, switches, string arrays and ticks above Int32, and refuses objects' {
        $budget = Get-TestBudget -Now 5000000000000
        $copy = New-HostRepairRelaunchParameter -Budget $budget -BoundParameters @{
            Tier = 'restart'; Force = [System.Management.Automation.SwitchParameter]::new($true); RestoreServiceVmName = [string[]]@('a', 'b')
            DeadlineTickMs = [long]1; ErrorAction = [System.Management.Automation.ActionPreference]::Stop
        }
        Assert-Equal 'restart' $copy.Tier
        Assert-True $copy.Force.IsPresent
        Assert-Equal 2 $copy.RestoreServiceVmName.Count
        Assert-Equal ([long]5000000915000) $copy.DeadlineTickMs 'the budget tick replaces a bound one'
        Assert-Equal ([long]5000000060000) $copy.PreAdmissionDeadlineTickMs
        Assert-True ($copy.DeadlineTickMs -is [long])
        $text = @(ConvertTo-LibvirtRelaunchArgument -BoundParameters $copy)
        Assert-True (@($text | Where-Object { $_ -eq "-DeadlineTickMs '5000000915000'" }).Count -eq 1) 'the tick survives the command-text form'
        Assert-Throw { New-HostRepairRelaunchParameter -Budget $budget -BoundParameters @{ Policy = @{ a = 1 } } }
        Assert-Throw { New-HostRepairRelaunchParameter -Budget $budget -BoundParameters @{ Names = @('a', @{ b = 1 }) } }
    }

    It 'builds script arguments only by default, the interpreter prefix on request, and checks every name against the entry script' {
        $budget = Get-TestBudget -Now 5000000000000
        $id = '4242aaaa-0000-4000-8000-000000000001'
        $default = @(New-HostRepairWorkerArgumentList -RepoRoot $script:RepoRoot -RequestID $id -Budget $budget)
        Assert-Equal "-RequestID|$id|-DeadlineTickMs|5000000915000|-PreAdmissionDeadlineTickMs|5000000060000" ($default -join '|')
        $explicit = @(New-HostRepairWorkerArgumentList -RepoRoot $script:RepoRoot -RequestID $id -Budget $budget -ScriptArgumentOnly)
        Assert-Equal ($default -join '|') ($explicit -join '|')
        $full = @(New-HostRepairWorkerArgumentList -RepoRoot $script:RepoRoot -RequestID $id -Budget $budget -IncludeInterpreterArgument)
        Assert-Equal '-NoLogo|-NoProfile|-NonInteractive|-File' (($full | Select-Object -First 4) -join '|')
        Assert-Equal $script:EntryPath $full[4]
        Assert-Throw { New-HostRepairWorkerArgumentList -RepoRoot $script:RepoRoot -RequestID ([Guid]::NewGuid().ToString('N')) -Budget $budget }
        Assert-Throw { New-HostRepairWorkerArgumentList -RepoRoot $script:RepoRoot -RequestID $id -Budget $budget -IncludeInterpreterArgument -ScriptArgumentOnly }
    }

    It 'refuses a vector the entry script would not accept, and keeps an awkward path as one token' {
        $budget = Get-TestBudget
        $id = '4242aaaa-0000-4000-8000-000000000001'
        $old = New-ScratchDir -Prefix 'argv'
        $null = New-Item -ItemType Directory -Path (Join-Path $old 'operate/lab') -Force
        [IO.File]::WriteAllText((Join-Path $old 'operate/lab/Invoke-HostRepair.ps1'), "[CmdletBinding()] param([string]`$RequestID, [long]`$DeadlineTickMs)`n")
        Assert-Throw { New-HostRepairWorkerArgumentList -RepoRoot $old -RequestID $id -Budget $budget }
        $odd = Join-Path (New-ScratchDir -Prefix 'argv') "with space's dir"
        $null = New-Item -ItemType Directory -Path (Join-Path $odd 'operate/lab') -Force
        Copy-Item -LiteralPath $script:EntryPath -Destination (Join-Path $odd 'operate/lab/Invoke-HostRepair.ps1')
        $vector = @(New-HostRepairWorkerArgumentList -RepoRoot $odd -RequestID $id -Budget $budget -IncludeInterpreterArgument)
        Assert-Equal (Join-Path $odd 'operate/lab/Invoke-HostRepair.ps1') $vector[4]
        Assert-Equal 11 $vector.Count
    }
}

Describe 'command closure and the module set' {
    It 'records the set the prelude imports for Repair, dependencies first, and what it leaves out' {
        $set = @(Get-HostRepairModuleSet)
        $excluded = @(Get-HostRepairModuleSet -Excluded)
        Assert-Equal 'Test.HostRepair.psm1' $set[-1]
        Assert-True ([array]::IndexOf($set, 'Test.OuterLog.psm1') -lt [array]::IndexOf($set, 'Test.HostRepair.psm1'))
        Assert-True ([array]::IndexOf($set, 'Test.SingleFlightLock.psm1') -lt [array]::IndexOf($set, 'Test.SingleInstance.psm1'))
        foreach ($name in $set) { Assert-True (Test-Path -LiteralPath (Join-Path $script:RepoRoot "framework/runner/modules/$name")) "$name exists" }
        foreach ($row in $excluded) { Assert-False ($row.Name -in $set) "$($row.Name) is excluded" }
        Assert-True ('Test.OuterRunner.psm1' -in @($excluded.Name)) 'the outer runner brings an unpruned tree kill'
        $prelude = Get-YurunaTestFileAst -Path (Join-Path $script:RepoRoot 'framework/runner/modules/Test.Prelude.psm1')
        $repair = @($prelude.FindAll({ param($n) $n -is [System.Management.Automation.Language.HashtableAst] }, $true) |
                ForEach-Object { $_.KeyValuePairs } | Where-Object { $_.Item1.Extent.Text -eq 'Repair' } | Select-Object -First 1)
        Assert-Equal 1 $repair.Count 'the prelude declares the Repair set'
        $listed = @($repair[0].Item2.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
        Assert-Equal ($set -join ',') ($listed -join ',') 'the prelude and the recorded dependency graph agree'
    }

    It 'reports every missing command and its module, and leaves out executing-only rows in preview' {
        $rows = @(Get-HostRepairRequiredCommand -Stage Startup)
        Assert-True ('Get-YurunaConfigContent' -in @($rows.Name))
        $preview = @(Get-HostRepairRequiredCommand -Stage Startup -Preview)
        Assert-False ('Get-YurunaConfigContent' -in $preview.Name)
        Assert-Equal 'Yuruna.Configuration' (@($preview | Where-Object Name -eq 'Get-YurunaConfigPath'))[0].Module
        Assert-Equal 'powershell-yaml' (@($rows | Where-Object { $_.Name -eq 'ConvertFrom-Yaml' })[0].Module)
        $script = @"
Import-Module '$($script:ModulePath)' -DisableNameChecking
`$r = Assert-HostRepairCommandSet -Stage Startup -Preview
'COMPLETE=' + `$r.Complete
'MISSING=' + ((`$r.Missing | Sort-Object) -join ',')
"@
        $output = @(& $script:Pwsh -NoLogo -NoProfile -NonInteractive -Command $script 2>&1 | ForEach-Object { ([string]$_) -replace '\x1b\[[0-9;]*m', '' })
        Assert-True ($output -contains 'COMPLETE=False')
        $missing = (@($output | Where-Object { $_ -like 'MISSING=*' })[0]) -replace '^MISSING=', ''
        Assert-True ($missing -split ',' -contains 'Get-HostPlatform')
        Assert-True ($missing -split ',' -contains 'Write-OuterLog')
        Assert-False ($missing -split ',' -contains 'Invoke-HostRepairWorker') 'the module itself resolves'
    }

    It 'names the driver source for driver commands and each rung''s commands' {
        $row = @(Get-HostRepairRequiredCommand -HostPlatform host.ubuntu.kvm -Stage Driver | Where-Object { $_.Name -eq 'Invoke-VirtualizationProbe' })[0]
        Assert-Equal 'framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1' $row.Source
        $rung = @(Get-HostRepairRequiredCommand -HostPlatform host.ubuntu.kvm -Rung start-if-stopped | Where-Object { $_.Rung -eq 'start-if-stopped' })
        Assert-True ('Start-VirtualizationServiceIfStopped' -in @($rung.Name))
    }
}

Describe 'Resolve-HostRepairContext' {
    BeforeAll {
        function New-ContextFixture {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test fixture: creates scratch files under the private test area.')]
            param()
            $root = New-ScratchDir -Prefix 'ctx'
            $test = Join-Path $root 'repo/framework/runner'
            $null = New-Item -ItemType Directory -Path (Join-Path $test 'modules') -Force
            $null = New-Item -ItemType Directory -Path (Join-Path $root 'repo/data/runtime') -Force
            $config = Join-Path $root 'repo/config/current/test.config.yml'
            $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $config))
            [IO.File]::WriteAllText($config, "cycle: {}`n")
            $homeDir = Join-Path $root 'home'
            $null = New-Item -ItemType Directory -Path $homeDir
            Set-IntentHome -Path $homeDir
            [pscustomobject]@{
                Root = $root; Home = $homeDir; Config = $config; Runtime = (Join-Path $root 'repo/data/runtime')
                Paths = [ordered]@{ RepoRoot = (Join-Path $root 'repo'); TestRoot = $test; ModulesDir = (Join-Path $test 'modules') }
            }
        }
        function Add-Envelope {
            param([string]$Runtime, [string]$Source, [int]$PublisherPid = 1)
            $name = '.test.config.snapshot.' + [Guid]::NewGuid().ToString('N').Substring(0, 12) + '.json'
            $body = @{ sourcePath = $Source; publisherPid = $PublisherPid; config = @{ cycle = @{}; hostService = @{ enabled = $false } } } | ConvertTo-Json -Depth 5 -Compress
            [IO.File]::WriteAllText((Join-Path $Runtime $name), $body)
        }
        $script:SavedRuntimeDir = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR', 'YURUNA_CONFIG_PATH'
        Remove-Item -LiteralPath Env:YURUNA_RUNTIME_DIR, Env:YURUNA_CONFIG_PATH -ErrorAction SilentlyContinue
        $script:Deadline = New-YurunaDeadline -TotalMs 60000
    }
    AfterAll {
        Restore-YurunaTestEnvironment -Saved $script:SavedRuntimeDir
    }

    It 'falls back to the default runtime and configuration, creating nothing in preview' {
        $fixture = New-ContextFixture
        $context = Resolve-HostRepairContext -Paths $fixture.Paths -HostPlatform host.ubuntu.kvm -Preview -Deadline $script:Deadline
        Assert-True $context.Resolved $context.Reason
        Assert-Equal 'default' $context.RuntimeSource
        Assert-Equal 'default' $context.ConfigSource
        Assert-Equal $fixture.Config $context.ConfigPath
        Assert-False (Test-Path -LiteralPath (Join-Path $fixture.Home '.yuruna')) 'a preview creates no private root'
        Assert-True (@($context.Observation) -contains 'private-root-absent')
    }

    It 'canonicalizes an explicit configuration reached through a link' -Skip:(-not $script:SymlinkPermitted) {
        $fixture = New-ContextFixture
        $alias = Join-Path $fixture.Root 'alias'
        $null = New-Item -ItemType SymbolicLink -Path $alias -Target (Split-Path -Parent $fixture.Config)
        $context = Resolve-HostRepairContext -Paths $fixture.Paths -HostPlatform host.ubuntu.kvm -ConfigPath (Join-Path $alias 'test.config.yml') -Preview -Deadline $script:Deadline
        Assert-Equal 'explicit' $context.ConfigSource
        Assert-Equal $fixture.Config $context.ConfigPath
    }

    It 'ignores leftover snapshot envelopes and keeps the active configuration path' {
        $fixture = New-ContextFixture
        $savedEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR', 'YURUNA_CONFIG_PATH'
        $env:YURUNA_RUNTIME_DIR = $fixture.Runtime
        $env:YURUNA_CONFIG_PATH = $null
        try {
            $other = Join-Path $fixture.Root 'other.yml'
            [IO.File]::WriteAllText($other, "cycle: {}`n")
            Add-Envelope -Runtime $fixture.Runtime -Source $other
            Add-Envelope -Runtime $fixture.Runtime -Source $fixture.Config
            $context = Resolve-HostRepairContext -Paths $fixture.Paths -HostPlatform host.ubuntu.kvm -Preview -Deadline $script:Deadline
            Assert-True $context.Resolved $context.Reason
            Assert-Equal 'default' $context.ConfigSource
            Assert-Equal $fixture.Config $context.ConfigPath
            Assert-Equal 'environment' $context.RuntimeSource

            Remove-Item -LiteralPath $fixture.Config
            $missing = Resolve-HostRepairContext -Paths $fixture.Paths -HostPlatform host.ubuntu.kvm -Preview -Deadline $script:Deadline
            Assert-Equal 'config-missing' $missing.Reason
            Assert-Equal $fixture.Config $missing.ConfigPath
        } finally { Restore-YurunaTestEnvironment -Saved $savedEnvironment }
    }

    It 'admits a missing managed default from <Source> and refuses a missing custom path' -ForEach @(
        @{ Source = 'recovery-record' }, @{ Source = 'launch-record' }
    ) {
        $fixture = New-ContextFixture
        Remove-Item -LiteralPath $fixture.Config
        $script:RecordedFixtureConfig = Join-Path $fixture.Paths.RepoRoot 'operate/test.config.yml'
        $arguments = @{ Paths = $fixture.Paths; HostPlatform = 'host.ubuntu.kvm'; Preview = $true; Deadline = $script:Deadline }
        if ($Source -eq 'launch-record') {
            Mock -ModuleName Test.HostRepair Read-YurunaRunnerLaunchRecord {
                [pscustomobject]@{ Valid = $true; Record = @{ parameters = @{ ConfigPath = $script:RecordedFixtureConfig } } }
            }
        } else { $arguments.RecoveryConfigPath = $script:RecordedFixtureConfig }

        $managed = Resolve-HostRepairContext @arguments
        Assert-True $managed.Resolved $managed.Reason
        Assert-Equal $Source $managed.ConfigSource
        Assert-Equal $fixture.Config $managed.ConfigPath
        Assert-False (Test-Path -LiteralPath $fixture.Config) 'cycle startup owns seeding the managed file'

        $script:RecordedFixtureConfig = Join-Path $fixture.Root 'missing-operator.yml'
        if ($Source -eq 'recovery-record') { $arguments.RecoveryConfigPath = $script:RecordedFixtureConfig }
        $external = Resolve-HostRepairContext @arguments
        Assert-False $external.Resolved
        Assert-Equal 'config-missing' $external.Reason
        Assert-Equal $script:RecordedFixtureConfig $external.ConfigPath
    }

    It 'refuses a missing runtime, a runtime other than the request''s, and one other than the registered owner' {
        $fixture = New-ContextFixture
        $savedEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $env:YURUNA_RUNTIME_DIR = Join-Path $fixture.Root 'nope'
        try {
            Assert-Equal 'runtime-missing' (Resolve-HostRepairContext -Paths $fixture.Paths -HostPlatform host.ubuntu.kvm -Preview -Deadline $script:Deadline).Reason
            $env:YURUNA_RUNTIME_DIR = $fixture.Runtime
            Assert-Equal 'runtime-mismatch' (Resolve-HostRepairContext -Paths $fixture.Paths -HostPlatform host.ubuntu.kvm -RequestRuntimeDir (Join-Path $fixture.Root 'home') -Preview -Deadline $script:Deadline).Reason
        } finally { Restore-YurunaTestEnvironment -Saved $savedEnvironment }
        $journal = Get-YurunaHostRepairRequestPath
        $payload = [ordered]@{ schemaVersion = 2; writtenUtc = ''; owner = @{ runtimeDir = (Join-Path $fixture.Root 'home') }; requests = @(); reservations = @(); tombstones = @() }
        $null = Write-YurunaCriticalRecord -Path $journal -Kind 'host-operation.request-journal' -Payload $payload -ExpectedGeneration 0 -Confirm:$false
        $savedEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $env:YURUNA_RUNTIME_DIR = $fixture.Runtime
        try {
            $mismatch = Resolve-HostRepairContext -Paths $fixture.Paths -HostPlatform host.ubuntu.kvm -Preview -Deadline $script:Deadline
            Assert-Equal 'runtime-owner-mismatch' $mismatch.Reason
            Assert-Equal (Join-Path $fixture.Root 'home') $mismatch.RegisteredRuntimeDir
        } finally { Restore-YurunaTestEnvironment -Saved $savedEnvironment }
        Remove-Item -LiteralPath Env:YURUNA_RUNTIME_DIR -ErrorAction SilentlyContinue
        $registered = Resolve-HostRepairContext -Paths $fixture.Paths -HostPlatform host.ubuntu.kvm -Preview -Deadline $script:Deadline
        Assert-Equal 'owner-registration' $registered.RuntimeSource
    }

    It 'creates the private root when executing, and marks a HOME other than the account''s as unverified' {
        $fixture = New-ContextFixture
        $context = Resolve-HostRepairContext -Paths $fixture.Paths -HostPlatform host.ubuntu.kvm -Deadline $script:Deadline
        Assert-True $context.Resolved $context.Reason
        Assert-True ([IO.Directory]::Exists((Join-Path $fixture.Home '.yuruna/host-repair')))
        Assert-Equal (Join-Path $fixture.Home '.yuruna/host-repair/host-operation.lock') $context.LifetimeLockPath
        Assert-Equal (Join-Path $fixture.Runtime 'host-repair.state.json') $context.PublicStatePath
        Assert-Equal 'mismatch' $context.HomeVerified 'a scratch HOME is not the account home, which disables disruptive rungs'
    }

    It 'creates no private root for root or an identity it cannot name, so the operator''s own runs are never locked out' {
        foreach ($case in @(
                if (-not $IsWindows) {
                    @{ Owner = [pscustomobject]@{ Resolved = $true; OwnerId = '0'; UserName = 'root'; IsRoot = $true; Elevated = $true }; Code = 'root-refused' }
                }
                @{ Owner = [pscustomobject]@{ Resolved = $false }; Code = 'identity-unknown' }
            )) {
            $fixture = New-ContextFixture
            $script:ContextOwner = $case.Owner
            Mock -ModuleName Test.HostRepair Get-YurunaCurrentOwnerID { $script:ContextOwner }
            $context = Resolve-HostRepairContext -Paths $fixture.Paths -HostPlatform host.ubuntu.kvm -Deadline $script:Deadline
            Assert-False $context.Resolved $case.Code
            Assert-Equal 'identity-refused' $context.Reason
            Assert-True (@($context.Observation) -contains "identity-$($case.Code)")
            Assert-False (Test-Path -LiteralPath (Join-Path $fixture.Home '.yuruna')) "$($case.Code): nothing was created under HOME"
            Assert-Equal $case.Code (Get-HostRepairOperatorIdentity -HostPlatform host.ubuntu.kvm -RuntimeDir $fixture.Runtime -Deadline $script:Deadline).Reason
        }
    }

    It 'resolves the runtime and private state without any configuration for a disposition' {
        $fixture = New-ContextFixture
        $savedEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $env:YURUNA_RUNTIME_DIR = $fixture.Runtime
        try {
            Remove-Item -LiteralPath $fixture.Config
            Assert-Equal 'config-missing' (Resolve-HostRepairContext -Paths $fixture.Paths -HostPlatform host.ubuntu.kvm -Deadline $script:Deadline).Reason
            $dispose = Resolve-HostRepairContext -Paths $fixture.Paths -HostPlatform host.ubuntu.kvm -NoConfig -Deadline $script:Deadline
            Assert-True $dispose.Resolved $dispose.Reason
            Assert-Null $dispose.ConfigPath
            Assert-Equal $fixture.Runtime $dispose.RuntimeDir
            Assert-Equal (Join-Path $fixture.Home '.yuruna/host-repair/host-operation.lock') $dispose.LifetimeLockPath
        } finally { Restore-YurunaTestEnvironment -Saved $savedEnvironment }
    }
}

Describe 'Get-HostRepairOperatorIdentity' {
    It 'refuses root, an unknown identity and a runtime owned by another account' {
        $deadline = New-YurunaDeadline -TotalMs 30000
        $runtime = New-ScratchDir -Prefix 'id'
        if (-not $IsWindows) {
            Mock -ModuleName Test.HostRepair Get-YurunaCurrentOwnerID { [pscustomobject]@{ Resolved = $true; OwnerId = '0'; UserName = 'root'; IsRoot = $true; Elevated = $true } }
            Assert-Equal 'root-refused' (Get-HostRepairOperatorIdentity -HostPlatform host.ubuntu.kvm -RuntimeDir $runtime -Deadline $deadline).Reason
        }
        Mock -ModuleName Test.HostRepair Get-YurunaCurrentOwnerID { [pscustomobject]@{ Resolved = $false } }
        Assert-Equal 'identity-unknown' (Get-HostRepairOperatorIdentity -HostPlatform host.ubuntu.kvm -RuntimeDir $runtime -Deadline $deadline).Reason
        Mock -ModuleName Test.HostRepair Get-YurunaCurrentOwnerID { [pscustomobject]@{ Resolved = $true; OwnerId = '1001'; UserName = 'ytest'; IsRoot = $false; Elevated = $false } }
        Mock -ModuleName Test.HostRepair Get-YurunaPathOwnerID { [pscustomobject]@{ Resolved = $true; OwnerId = '2002'; Reason = 'ok' } }
        Assert-Equal 'runtime-owner-mismatch' (Get-HostRepairOperatorIdentity -HostPlatform host.ubuntu.kvm -RuntimeDir $runtime -Deadline $deadline).Reason
        Mock -ModuleName Test.HostRepair Get-YurunaPathOwnerID { [pscustomobject]@{ Resolved = $true; OwnerId = '1001'; Reason = 'ok' } }
        $ok = Get-HostRepairOperatorIdentity -HostPlatform host.ubuntu.kvm -RuntimeDir $runtime -Deadline $deadline
        Assert-True $ok.Allowed
        Assert-False $ok.GuiAllowed
    }

    It 'allows the desktop session on macOS only when it is Aqua' {
        $deadline = New-YurunaDeadline -TotalMs 30000
        $runtime = New-ScratchDir -Prefix 'id'
        Mock -ModuleName Test.HostRepair Get-YurunaCurrentOwnerID { [pscustomobject]@{ Resolved = $true; OwnerId = '501'; UserName = 'u'; IsRoot = $false; Elevated = $false } }
        Mock -ModuleName Test.HostRepair Get-YurunaPathOwnerID { [pscustomobject]@{ Resolved = $true; OwnerId = '501'; Reason = 'ok' } }
        function global:Get-MacSessionKind { param([int]$TimeoutSeconds) $null = $TimeoutSeconds; 'Remote' }
        try {
            $remote = Get-HostRepairOperatorIdentity -HostPlatform host.macos.utm -RuntimeDir $runtime -Deadline $deadline
            Assert-True $remote.Allowed 'a remote shell may still observe'
            Assert-Equal 'Remote' $remote.SessionKind
            Assert-False $remote.GuiAllowed
            Mock -ModuleName Test.HostRepair Get-MacSessionKind { 'Aqua' }
            Assert-True (Get-HostRepairOperatorIdentity -HostPlatform host.macos.utm -RuntimeDir $runtime -Deadline $deadline).GuiAllowed
        } finally { Remove-Item -LiteralPath Function:\Get-MacSessionKind -ErrorAction SilentlyContinue }
    }
}

Describe 'Start-HostOperationHostService' {
    BeforeAll {
        function New-FakeListenerRepo {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test fixture: creates scratch files under the private test area.')]
            param([string]$Body)
            $root = New-ScratchDir -Prefix 'svc'
            $null = New-Item -ItemType Directory -Path (Join-Path $root 'operate/service') -Force
            [IO.File]::WriteAllText((Join-Path $root 'operate/service/Start-HostService.ps1'), $Body)
            $root
        }
    }

    It 'reports disabled for port 0, unavailable without a non-destructive mode, and a deadline with no time left' {
        $deadline = New-YurunaDeadline -TotalMs 60000
        Assert-Equal 'disabled' (Start-HostOperationHostService -RepoRoot $script:RepoRoot -RuntimeDir '/tmp' -Port 0 -ResultPath '/tmp/x' -Deadline $deadline -Confirm:$false).Outcome
        $plain = New-FakeListenerRepo -Body "param([int]`$Port)`n"
        $missing = Start-HostOperationHostService -RepoRoot $plain -RuntimeDir '/tmp' -Port 8080 -ResultPath (Join-Path $plain 'r.json') -Deadline $deadline -Confirm:$false
        Assert-Equal 'unavailable' $missing.Outcome
        Assert-Equal 'non-destructive-mode-missing' $missing.Reason
        $safe = New-FakeListenerRepo -Body "param([switch]`$NonDestructive, [int]`$Port, [string]`$ResultPath, [long]`$DeadlineTickMs)`n"
        $spent = New-YurunaDeadline -TotalMs 0
        Assert-Equal 'deadline-exhausted' (Start-HostOperationHostService -RepoRoot $safe -RuntimeDir '/tmp' -Port 8080 -ResultPath (Join-Path $safe 'r.json') -Deadline $spent -Confirm:$false).Outcome
    }

    It 'runs the non-destructive mode as a bounded child and reads only its result file' {
        $body = @'
param([switch]$NonDestructive, [int]$Port, [string]$ResultPath, [long]$DeadlineTickMs)
'stdout is never parsed: {"outcome":"started"}'
$doc = @{ schemaVersion = 1; outcome = 'existing-ready'; port = $Port; pid = 4242; startTimeUnixMs = 1; sha = 'abc'; shaMatches = $false; reason = $env:YURUNA_RUNTIME_DIR }
[IO.File]::WriteAllText($ResultPath, ($doc | ConvertTo-Json -Compress))
exit 0
'@
        $root = New-FakeListenerRepo -Body $body
        $runtime = New-ScratchDir -Prefix 'svc'
        $result = Start-HostOperationHostService -RepoRoot $root -RuntimeDir $runtime -Port 8123 -ResultPath (Join-Path $root 'result.json') -Deadline (New-YurunaDeadline -TotalMs 60000) -Confirm:$false
        Assert-Equal 'existing-ready' $result.Outcome
        Assert-Equal $runtime $result.Reason 'the child received the owning runtime directory'
        Assert-Equal 4242 $result.Pid
        Assert-False $result.ShaMatches
        $garbage = New-FakeListenerRepo -Body "param([switch]`$NonDestructive, [int]`$Port, [string]`$ResultPath, [long]`$DeadlineTickMs)`n[IO.File]::WriteAllText(`$ResultPath, 'nope')`n"
        $unreadable = Start-HostOperationHostService -RepoRoot $garbage -RuntimeDir $runtime -Port 8123 -ResultPath (Join-Path $garbage 'result.json') -Deadline (New-YurunaDeadline -TotalMs 60000) -Confirm:$false
        Assert-Equal 'unavailable' $unreadable.Outcome
        Assert-Equal 'result-unreadable' $unreadable.Reason
    }

    It 'keeps the repair''s listener vector without ReplaceWedged and appends it only when asked' {
        $root = New-FakeListenerRepo -Body "param([switch]`$NonDestructive, [int]`$Port, [string]`$ResultPath, [long]`$DeadlineTickMs, [switch]`$ReplaceWedged)`n"
        $resultPath = Join-Path $root 'result.json'
        $deadline = New-YurunaDeadline -TotalMs 60000
        $script:ListenerVector = [System.Collections.Generic.List[string]]::new()
        Mock Invoke-BoundedNativeCommand -ModuleName Test.HostRepair {
            $script:ListenerVector.Add((@($PesterBoundParameters['ArgumentList']) -join '|'))
            @{ ExitCode = 0; StdOut = ''; StdErr = ''; Started = $true; TimedOut = $false; DeadlineExhausted = $false }
        }
        $null = Start-HostOperationHostService -RepoRoot $root -RuntimeDir '/tmp' -Port 8123 -ResultPath $resultPath -Deadline $deadline -Confirm:$false
        $null = Start-HostOperationHostService -RepoRoot $root -RuntimeDir '/tmp' -Port 8123 -ResultPath $resultPath -Deadline $deadline -ReplaceWedged -Confirm:$false
        $repair = (@('-NoLogo', '-NoProfile', '-NonInteractive', '-File', (Join-Path $root 'operate/service/Start-HostService.ps1'), '-NonDestructive', '-Port', '8123',
            '-ResultPath', $resultPath, '-DeadlineTickMs', "$([long]$deadline.ExpiryTick)") -join '|')
        Assert-Equal -Expected $repair -Actual $script:ListenerVector[0] 'the repair''s start is the vector it always had'
        Assert-Equal -Expected "$repair|-ReplaceWedged" -Actual $script:ListenerVector[1] 'a host update also replaces a wedged listener'
    }

    It 'never reads an earlier start''s result as this one''s' {
        $silent = New-FakeListenerRepo -Body "param([switch]`$NonDestructive, [int]`$Port, [string]`$ResultPath, [long]`$DeadlineTickMs)`nexit 1`n"
        $resultPath = Join-Path $silent 'result.json'
        $earlier = @{ schemaVersion = 1; outcome = 'existing-ready'; pid = 4242; startTimeUnixMs = 1 } | ConvertTo-Json -Compress
        [IO.File]::WriteAllText($resultPath, $earlier)
        $removed = Start-HostOperationHostService -RepoRoot $silent -RuntimeDir '/tmp' -Port 8123 -ResultPath $resultPath -Deadline (New-YurunaDeadline -TotalMs 60000) -Confirm:$false
        Assert-Equal 'unavailable' $removed.Outcome 'a child that wrote nothing has no outcome of its own'
        Assert-Equal 'result-unreadable' $removed.Reason
    }

    It 'refuses to start while an earlier result cannot be removed' {
        if (-not $IsWindows -and [Environment]::IsPrivilegedProcess) {
            Set-ItResult -Skipped -Because 'root removes a file from a read-only directory, so the fixture cannot keep it'; return
        }
        $marker = Join-Path (New-ScratchDir -Prefix 'svc') 'launched'
        $body = "param([switch]`$NonDestructive, [int]`$Port, [string]`$ResultPath, [long]`$DeadlineTickMs)`n[IO.File]::WriteAllText('$marker', 'ran')`n"
        $root = New-FakeListenerRepo -Body $body
        $resultDir = Join-Path $root 'private'
        $null = New-Item -ItemType Directory -Path $resultDir
        $resultPath = Join-Path $resultDir 'result.json'
        [IO.File]::WriteAllText($resultPath, '{"outcome":"existing-ready"}')
        if ($IsWindows) { (Get-Item -LiteralPath $resultPath).IsReadOnly = $true }
        else { [IO.File]::SetUnixFileMode($resultDir, [IO.UnixFileMode]'UserRead, UserExecute') }
        try {
            $stale = Start-HostOperationHostService -RepoRoot $root -RuntimeDir '/tmp' -Port 8123 -ResultPath $resultPath -Deadline (New-YurunaDeadline -TotalMs 60000) -Confirm:$false
        } finally {
            if ($IsWindows) { (Get-Item -LiteralPath $resultPath).IsReadOnly = $false }
            else { [IO.File]::SetUnixFileMode($resultDir, [IO.UnixFileMode]'UserRead, UserWrite, UserExecute') }
        }
        Assert-Equal 'unavailable' $stale.Outcome
        Assert-Equal 'stale-result' $stale.Reason
        Assert-False (Test-Path -LiteralPath $marker) 'the listener is not started over a result it could be confused with'
    }
}

Describe 'Write-HostRepairLog' {
    It 'writes outer.log when executing, and not for a preview or a console-only line' {
        $runtime = New-ScratchDir -Prefix 'log'
        Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.OuterLog.psm1') -Global -DisableNameChecking
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $env:YURUNA_RUNTIME_DIR = $runtime
        try {
            Write-HostRepairLog -Key 'runner.host_repair_verified_noop' -InformationAction SilentlyContinue
            Write-HostRepairLog -Key 'runner.host_repair_preview_notice' -Preview -InformationAction SilentlyContinue
            Write-HostRepairLog -Key 'runner.host_repair_manual_command' -Arguments @{ command = 'systemctl start x' } -ConsoleOnly -Level Warning -WarningAction SilentlyContinue
            $lines = @(Get-Content -LiteralPath (Join-Path $runtime 'outer.log'))
            Assert-Equal 1 $lines.Count
        } finally {
            Restore-YurunaTestEnvironment -Saved $saved
        }
    }
}

Describe 'Write-HostRepairSummary hung-hypervisor guidance' {
    BeforeEach {
        $script:SummaryKeys = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName Test.HostRepair Write-HostRepairLog { $script:SummaryKeys.Add($Key) }
    }
    # The summary fixture: a terminal still-unresponsive worker result whose
    # hung-repair rungs were all skipped, the shape the ladder leaves when a
    # hung control channel sits outside what this host can repair.
    BeforeAll {
        function New-HungSummaryResult {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test fixture: builds an in-memory worker-result object; no system state.')]
            [CmdletBinding()]
            param([string]$HostPlatform = 'host.windows.hyper-v', [object[]]$Rungs = $null, [string]$ProbeReason = 'timeout', [string]$Verdict = 'still-unresponsive')
            if ($null -eq $Rungs) {
                $Rungs = @(
                    [pscustomobject]@{ order = 0; name = 'probe'; outcome = 'succeeded'; reason = $ProbeReason }
                    [pscustomobject]@{ order = 3; name = 'restart-if-hung'; outcome = 'skipped'; reason = 'outside-ceiling' }
                    [pscustomobject]@{ order = 4; name = 'restart-broker'; outcome = 'skipped'; reason = 'outside-ceiling' }
                    [pscustomobject]@{ order = 7; name = 'reboot'; outcome = 'skipped'; reason = 'outside-ceiling' }
                )
            }
            return [pscustomobject]@{
                hostPlatform = $HostPlatform; plan = $null
                finalProbe = [pscustomobject]@{ state = 'Unresponsive'; reason = $ProbeReason; elapsedMs = 19037 }
                initialProbe = $null; runnerStatus = 'AliveOwned'; context = $null; rungs = $Rungs
                verdict = $Verdict; requestId = 'r1'; attempt = 1; state = 'recovery-pending'
                obligations = @(); operatorAction = 'resume-request'; operatorInstruction = @()
            }
        }
    }
    It 'names the by-hand remedy when still-unresponsive and no hung-repair rung ran' {
        Write-HostRepairSummary -Result (New-HungSummaryResult)
        Assert-True (@($script:SummaryKeys) -contains 'runner.host_repair_hung_hypervisor_manual_hyperv') 'the Hyper-V manual remedy is named'
    }
    It 'names each host platform its own remedy' {
        Write-HostRepairSummary -Result (New-HungSummaryResult -HostPlatform 'host.ubuntu.kvm')
        Assert-True (@($script:SummaryKeys) -contains 'runner.host_repair_hung_hypervisor_manual_kvm') 'the KVM manual remedy is named'
        $script:SummaryKeys.Clear()
        Write-HostRepairSummary -Result (New-HungSummaryResult -HostPlatform 'host.macos.utm')
        Assert-True (@($script:SummaryKeys) -contains 'runner.host_repair_hung_hypervisor_manual_utm') 'the UTM manual remedy is named'
    }
    It 'stays quiet when a hung-repair rung actually ran' {
        $rungs = @(
            [pscustomobject]@{ order = 0; name = 'probe'; outcome = 'succeeded'; reason = 'timeout' }
            [pscustomobject]@{ order = 3; name = 'restart-if-hung'; outcome = 'failed'; reason = 'restart-failed' }
        )
        Write-HostRepairSummary -Result (New-HungSummaryResult -Rungs $rungs)
        Assert-Equal 0 @($script:SummaryKeys | Where-Object { $_ -like 'runner.host_repair_hung_hypervisor_manual_*' }).Count 'a rung that ran owns the story'
    }
    It 'stays quiet for an app-stopped probe and for a verdict that is not still-unresponsive' {
        Write-HostRepairSummary -Result (New-HungSummaryResult -ProbeReason 'app-stopped')
        Write-HostRepairSummary -Result (New-HungSummaryResult -Verdict 'repaired')
        Assert-Equal 0 @($script:SummaryKeys | Where-Object { $_ -like 'runner.host_repair_hung_hypervisor_manual_*' }).Count -Because 'a stopped app and a repaired host need no manual remedy'
    }
}

Describe 'source guards over the repair files' {
    BeforeAll {
        $script:GuardFiles = @(
            (Join-Path $script:RepoRoot 'operate/lab/Invoke-HostRepair.ps1'),
            (Join-Path $script:RepoRoot 'framework/runner/modules/Test.HostRepair.psm1'),
            (Join-Path $script:RepoRoot 'framework/runner/modules/Test.HostOperationJournal.psm1')
        )
    }

    It 'calls none of the forbidden commands' {
        $forbidden = @('Stop-StaleRunner', 'Stop-YurunaProcessTree', 'Stop-ProcessTree', 'Remove-TestVM', 'taskkill', 'Read-Host', 'Confirm-Step',
            'Send-YurunaDegradation', 'Initialize-YurunaRuntimeDir', 'Get-EntryPointExitCode', 'Resolve-PortOrphan', 'Update-RunnerFaultStatus',
            'Start-Process', 'Set-Content', 'Out-File', 'killall', 'pkill', 'kill', 'Stop-Process')
        $findings = foreach ($file in $script:GuardFiles) {
            $ast = Get-YurunaTestFileAst -Path $file
            foreach ($command in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
                $name = $command.GetCommandName()
                if ($name -and $name -in $forbidden) { "$file`:$($command.Extent.StartLineNumber) calls $name" }
                if ($command.InvocationOperator -eq 'Ampersand' -and $command.CommandElements[0] -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                    "$file`:$($command.Extent.StartLineNumber) runs a bare native command"
                }
            }
            foreach ($member in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true)) {
                if ($member.Member.Extent.Text -in @('ShouldContinue', 'Kill')) { "$file`:$($member.Extent.StartLineNumber) calls .$($member.Member.Extent.Text)" }
            }
        }
        Assert-NoFinding @($findings) 'the repair path never prompts, never tree-kills and never runs an unbounded native'
    }

    It 'writes no failure record, no cycle status and cites no process history' {
        $findings = foreach ($file in $script:GuardFiles) {
            $text = [IO.File]::ReadAllText($file)
            if ($text -match 'last_failure') { "$file names last_failure" }
            if ($text -match '(?<![-.\w])status\.json') { "$file names status.json" }
            # Assembled from parts so this guard never carries the phrases it
            # looks for.
            $phrases = @(@('section', '\d'), @('package', '\d'), @('this', 'slice'), @('the', 'plan\b'), @('prior', 'plan'), @('this', 'session'), @('cycle', '0\d'))
            $patterns = @($phrases | ForEach-Object { '(?i)\b' + ($_ -join ' ') }) + @('20' + '26-09')
            foreach ($pattern in $patterns) {
                if ($text -match $pattern) { "$file matches $pattern" }
            }
        }
        Assert-NoFinding @($findings)
    }

    It 'names no scratch area of the session that wrote a file, in the repair files or their suites' {
        $suites = @('Test.HostRepair', 'Test.HostOperationJournal', 'Test.HostRepairWorker', 'Test.HostRepairEntryPoint', 'Test.HostRepairProgress') |
            ForEach-Object { Join-Path $script:RepoRoot "framework/runner/modules/$_.Tests.ps1" }
        # Assembled from parts so this guard never carries the text it looks for.
        $patterns = @(('/tmp/' + 'claude-'), ('scratch' + 'pad'), ('[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}/' + 'scratch'))
        $findings = foreach ($file in @($script:GuardFiles) + @($suites)) {
            $text = [IO.File]::ReadAllText($file)
            foreach ($pattern in $patterns) {
                if ($text -match $pattern) { "$file matches $pattern" }
            }
        }
        Assert-NoFinding @($findings) 'a private per-session path must never ship; tests take their temp directories from New-YurunaTestTempDir'
    }

    It 'documents every parameter and declares an output type on every public function' {
        $findings = foreach ($file in @($script:GuardFiles | Where-Object { $_ -like '*.psm1' })) {
            $ast = Get-YurunaTestFileAst -Path $file
            $exported = @(Get-ExportedFunctionName -Path $file)
            foreach ($function in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
                if ($function.Name -notin $exported) { continue }
                $help = $function.GetHelpContent()
                $documented = if ($help) { @($help.Parameters.Keys | ForEach-Object { $_.ToUpperInvariant() }) } else { @() }
                foreach ($parameter in @($function.Body.ParamBlock.Parameters)) {
                    $name = $parameter.Name.VariablePath.UserPath
                    if ($name.ToUpperInvariant() -notin $documented) { "$($function.Name) has no .PARAMETER $name" }
                }
                if ('OutputType' -notin @($function.Body.ParamBlock.Attributes | ForEach-Object { $_.TypeName.Name })) { "$($function.Name) declares no [OutputType()]" }
            }
        }
        Assert-NoFinding @($findings)
    }

    It 'lets every public journal writer be previewed' {
        $file = Join-Path $script:RepoRoot 'framework/runner/modules/Test.HostOperationJournal.psm1'
        $ast = Get-YurunaTestFileAst -Path $file
        $exported = @(Get-ExportedFunctionName -Path $file)
        $findings = foreach ($function in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
            if ($function.Name -notin $exported -or $function.Name -like 'Get-*') { continue }
            $writes = @($function.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -in @('Invoke-HostOperationJournalTransaction', 'Write-YurunaCriticalRecord') }, $true)).Count -gt 0
            if (-not $writes) { continue }
            $binding = @($function.Body.ParamBlock.Attributes | Where-Object { $_.TypeName.Name -eq 'CmdletBinding' })
            $supports = $binding.Count -gt 0 -and @($binding[0].NamedArguments | Where-Object { $_.ArgumentName -eq 'SupportsShouldProcess' }).Count -gt 0
            if (-not $supports) { "$($function.Name) writes the journal without SupportsShouldProcess" }
        }
        Assert-NoFinding @($findings)
    }
}
