<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42acc4f5-2748-4b33-95f6-25b431645860
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test config naming migration pester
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
    Retired-key detection and the test.config.yml conversion it drives.
.DESCRIPTION
    Test-RunnerConfig.ps1 and framework/tools/Convert-RunnerConfig.ps1 use the
    same table in Test.ConfigNaming. If the table is incomplete, the converter can
    omit a necessary change. It can also supply a name that the validator rejects.

    The cases that matter are the ones a naive implementation gets wrong:

      * A leaf name alone is ambiguous. `enabled` lives under pool, guestQuarantine,
        warmResume, perfLog, hostService and configurationService; detection has to match
        the whole dotted path or `pool.enabled` reads as `statusService.isEnabled`.
      * `cachingProxyIP` is a prefix of `cachingProxyIPAddress`. The YAML
        parser returns case-INSENSITIVE dictionaries, so detection has to be
        case-sensitive and text-based to see the difference at all.
      * A unit change is not a rename: minutes and hours have to be multiplied, and
        the result has to stay an integer (a float serializes as "2700.0" and reads
        back as a different YAML type).
      * Running the converter twice must not double-convert, and a file carrying BOTH
        forms of a key must stop rather than guess which value the operator meant.

    The throw-based Assert-* helpers live in the file's BeforeAll, which is the
    scope Pester 5 shares with the It blocks; defining them at script scope
    instead makes every It fail on a missing command rather than on an
    assertion.
#>

BeforeAll {
$here       = Split-Path -Parent $PSCommandPath
$repoRoot   = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $here))
$modulePath = Join-Path $here 'Test.ConfigNaming.psm1'
$script:MigrateTool = Join-Path $repoRoot 'framework/tools/Convert-RunnerConfig.ps1'

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

Import-Module $modulePath -Force -DisableNameChecking -ErrorAction SilentlyContinue
Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.Configuration.psm1') -DisableNameChecking

# A config in the retired form, with the sibling `enabled` keys that make
# leaf-only detection wrong and the acronym key that makes a case-insensitive
# lookup wrong.
$script:OldConfig = @'
configurationService:
  isEnabled: true
  port: 8443
networkStorage:
  poolLocalPath: /mnt/ypool-nas
  poolNetworkPath: //ypool-nas/work/yuruna.pool
  poolNetworkUser: yuruna-pool
pool:
  enabled: false
  networkReplicate: true
repositories:
  frameworkUrl: https://example/framework
  GH_TOKEN: "tok"
statusService:
  isEnabled: true
  port: 8080
cycle:
  autoRemediationEnabled: true
  autoRemediationMaxAttemptsPerCycle: 4
  guestQuarantine:
    enabled: true
  shouldStopOnFailure: false
  stepTimeoutMinutes: 45
vmCommunication:
  characterDelayMs: 20
vmImage:
  refreshHours: 168
vmStart:
  cachingProxyIP: 192.168.7.42
'@

# Run the tool the way an operator does -- a child pwsh -File -- so the test sees
# the real exit code. Dot-invoking it in-process would surface its Write-Error as a
# thrown exception instead ($ErrorActionPreference is Stop inside the tool).
function Invoke-MigrateTool {
    param([string]$ConfigPath)
    $pwshExe = (Get-Process -ID $PID).Path
    if (-not $pwshExe) { $pwshExe = 'pwsh' }
    $out = & $pwshExe -NoProfile -File $script:MigrateTool -ConfigPath $ConfigPath 2>&1
    return @{ ExitCode = $LASTEXITCODE; Output = ($out -join "`n") }
}

function New-TempConfig {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test fixture: writes a throwaway temp config file, removed in AfterAll/finally; not user-facing state.')]
    [CmdletBinding()]
    param([string]$Content)
    $p = Join-Path $script:NamingRoot ("config-" + [guid]::NewGuid().ToString('N') + ".yml")
    Set-Content -LiteralPath $p -Value $Content -Encoding utf8NoBOM
    return $p
}

$script:NamingRoot = New-YurunaTestTempDir -Prefix 'yrn-naming'

# Another process holds the config's write lock, keeps the bytes it read, and
# writes them back with one edit before releasing. A writer that does not wait
# for the lock loses its own change to that write.
$script:LockModule = Join-Path $here 'Test.SingleFlightLock.psm1'
function Start-ConfigLockHolderJob {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseUsingScopeModifierInNewRunspaces', '',
        Justification = 'The arguments arrive through -ArgumentList into the job param() block; the analyzer does not follow that path.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test fixture: starts a disposable lock holder against a throwaway temp config.')]
    param([string]$ConfigPath, [string]$ReadyPath, [string]$Find, [string]$Replace, [int]$HoldSeconds)
    return Start-Job -ScriptBlock {
        param([string]$LockModule, [string]$ConfigPath, [string]$ReadyPath, [string]$Find, [string]$Replace, [int]$HoldSeconds)
        Import-Module $LockModule -DisableNameChecking
        $lock = Enter-YurunaSingleFlightLock -Path ([IO.Path]::GetFullPath($ConfigPath) + '.lock') -WaitMilliseconds 0
        if (-not $lock.Held) { return "lock not held: $($lock.Reason)" }
        try {
            $edited = [IO.File]::ReadAllText($ConfigPath).Replace($Find, $Replace)
            [IO.File]::WriteAllText($ReadyPath, 'held')
            Start-Sleep -Seconds $HoldSeconds
            [IO.File]::WriteAllText($ConfigPath, $edited)
            return $edited
        } finally { Exit-YurunaSingleFlightLock -Lock $lock }
    } -ArgumentList $script:LockModule, $ConfigPath, $ReadyPath, $Find, $Replace, $HoldSeconds
}
function Wait-ConfigLockHolderReady {
    param($Job, [string]$ReadyPath)
    $deadline = [DateTime]::UtcNow.AddSeconds(60)
    while (-not (Test-Path -LiteralPath $ReadyPath)) {
        if ($Job.State -notin @('NotStarted', 'Running')) { throw "the lock holder ended before taking the lock: $(($Job | Receive-Job) -join "`n")" }
        if ([DateTime]::UtcNow -gt $deadline) { throw 'the lock holder did not take the lock within 60 s' }
        Start-Sleep -Milliseconds 100
    }
}
}

AfterAll { Remove-YurunaTestTempDir $script:NamingRoot }

Describe 'Test-RetiredConfigKeyLine (whole-path, case-sensitive)' {
    It 'matches a retired key at its own path' {
        Assert-True (Test-RetiredConfigKeyLine -Text $script:OldConfig -DottedPath 'statusService.isEnabled') 'nested retired key'
        Assert-True (Test-RetiredConfigKeyLine -Text $script:OldConfig -DottedPath 'cycle.stepTimeoutMinutes') 'duration key'
    }
    It 'does not confuse a same-named leaf under a different parent' {
        # pool.enabled and guestQuarantine.enabled are current keys and must not
        # read as statusService.enabled / configurationService.enabled.
        Assert-True  (Test-RetiredConfigKeyLine -Text $script:OldConfig -DottedPath 'pool.enabled') 'pool.enabled really is there'
        Assert-False (Test-RetiredConfigKeyLine -Text $script:OldConfig -DottedPath 'statusService.enabled') 'the new form is NOT present'
        Assert-False (Test-RetiredConfigKeyLine -Text $script:OldConfig -DottedPath 'configurationService.enabled') 'the new form is NOT present'
    }
    It 'matches the entire key with exact casing' {
        Assert-False (Test-RetiredConfigKeyLine -Text $script:OldConfig -DottedPath 'vmStart.cachingProxyIp') 'different case'
        Assert-False (Test-RetiredConfigKeyLine -Text "vmStart:`n  cachingProxyIPAddress: 192.0.2.1" -DottedPath 'vmStart.cachingProxyIP') 'prefix of current key'
        Assert-True  (Test-RetiredConfigKeyLine -Text $script:OldConfig -DottedPath 'vmStart.cachingProxyIP') 'retired casing found'
        Assert-False (Test-RetiredConfigKeyLine -Text $script:OldConfig -DottedPath 'vmStart.cachingProxyIPAddress') 'current casing absent'
    }
    It 'returns false for an empty document' {
        Assert-False (Test-RetiredConfigKeyLine -Text '' -DottedPath 'cycle.stepTimeoutMinutes') 'empty text'
    }
}

Describe 'Get-RetiredConfigKeyPresent' {
    It 'reports every retired key with its replacement and conversion factor' {
        $found = @(Get-RetiredConfigKeyPresent -Text $script:OldConfig)
        Assert-Equal -Expected 14 -Actual $found.Count -Because 'every retired key in the fixture'
        $step = $found | Where-Object { $_.Old -eq 'cycle.stepTimeoutMinutes' }
        Assert-Equal -Expected 'cycle.stepTimeoutSeconds' -Actual $step.New -Because 'replacement named'
        Assert-Equal -Expected 60 -Actual $step.Factor -Because 'minutes -> seconds'
        $nested = $found | Where-Object { $_.Old -eq 'cycle.autoRemediationEnabled' }
        Assert-Equal -Expected 'cycle.automaticRepair.enabled' -Actual $nested.New -Because 'flat key moves into the block'
    }
    It 'reports nothing for a config already in the current form' {
        $current = "hostService:`n  enabled: true`ncycle:`n  stepTimeoutSeconds: 2700`n"
        Assert-Equal -Expected 0 -Actual (@(Get-RetiredConfigKeyPresent -Text $current)).Count -Because 'nothing retired'
    }
}

Describe 'Convert-RunnerConfig.ps1 (converts, then no-ops)' {
    BeforeAll {
        $script:Cfg = New-TempConfig $script:OldConfig
        $script:Run1 = Invoke-MigrateTool -ConfigPath $script:Cfg
        $script:Exit1 = $script:Run1.ExitCode
        $script:Doc  = Get-Content -Raw -LiteralPath $script:Cfg
    }
    AfterAll {
        Remove-Item -LiteralPath $script:Cfg, "$($script:Cfg).previous" -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'exits clean and leaves no retired key behind' {
        Assert-Equal -Expected 0 -Actual $script:Exit1 -Because 'conversion succeeded'
        Assert-Equal -Expected 0 -Actual (@(Get-RetiredConfigKeyPresent -Text $script:Doc)).Count -Because 'all keys converted'
    }
    It 'converts the values whose unit changed, as integers' {
        Assert-True ($script:Doc -match '(?m)^\s+stepTimeoutSeconds:\s*2700\s*$') "45 minutes -> 2700 seconds; got: $script:Doc"
        Assert-True ($script:Doc -match '(?m)^\s+refreshIntervalSeconds:\s*604800\s*$')   '168 hours -> 604800 seconds'
    }
    It 'moves the flat automatic repair keys into the nested block' {
        Assert-True (Test-RetiredConfigKeyLine -Text $script:Doc -DottedPath 'cycle.automaticRepair.enabled') 'nested enabled'
        Assert-True (Test-RetiredConfigKeyLine -Text $script:Doc -DottedPath 'cycle.automaticRepair.repairAttemptLimit') 'nested cap'
        Assert-True ($script:Doc -match '(?m)^\s+repairAttemptLimit:\s*4\s*$') 'operator value carried'
    }
    It 'keeps operator values, including the secret' {
        Assert-True ($script:Doc -match '(?m)^\s+gitHubToken:\s*"?tok"?\s*$') 'token carried under the new key'
        Assert-True ($script:Doc -match '(?m)^\s+cachingProxyIPAddress:\s*192\.168\.7\.42\s*$') 'acronym-cased key carries the address'
    }
    It 'keeps the previous copy in shared history without creating a legacy sibling' {
        $history = @(Get-YurunaConfigHistory -ID test-config -Path $script:Cfg)
        $history.Count | Should -Be 1
        $history[0].Writer | Should -BeExactly 'config-naming'
        Test-Path -LiteralPath "$($script:Cfg).pre-renaming" | Should -BeFalse
        Test-Path -LiteralPath "$($script:Cfg).backup" | Should -BeFalse
    }
    It 'is a no-op on the second run' {
        $before = Get-Content -Raw -LiteralPath $script:Cfg
        $again = Invoke-MigrateTool -ConfigPath $script:Cfg
        Assert-Equal -Expected 0 -Actual $again.ExitCode -Because 'already-converted is success, not failure'
        Assert-Equal -Expected $before -Actual (Get-Content -Raw -LiteralPath $script:Cfg) -Because 'file untouched'
    }
}

Describe 'Convert-RunnerConfig.ps1 (refuses to guess)' {
    It 'renames the pool URL key without rewriting an operator supplied URL' {
        $cfg = New-TempConfig "pool:`n  intentGitUrl: https://example.invalid/custom/pool-intent.git`n"
        try {
            (Invoke-MigrateTool -ConfigPath $cfg).ExitCode | Should -Be 0
            $doc = Get-Content -Raw -LiteralPath $cfg | ConvertFrom-Yaml
            $doc.pool.configurationRepositoryUrl | Should -Be 'https://example.invalid/custom/pool-intent.git'
            $doc.pool.ContainsKey('intentGitUrl') | Should -BeFalse
        } finally {
            Remove-Item -LiteralPath $cfg, "$cfg.previous" -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'stops when a key is present in BOTH the retired and the current form' {
        $both = "statusService:`n  isEnabled: true`n  enabled: false`n"
        $cfg  = New-TempConfig $both
        try {
            # Compare against what landed on disk, not the here-string: Set-Content
            # appends its own line terminator.
            $onDisk = Get-Content -Raw -LiteralPath $cfg
            $run = Invoke-MigrateTool -ConfigPath $cfg
            Assert-Equal -Expected 1 -Actual $run.ExitCode -Because 'ambiguous input is an operator decision'
            Assert-Equal -Expected $onDisk -Actual (Get-Content -Raw -LiteralPath $cfg) -Because 'nothing rewritten'
            Assert-Equal -Expected 0 -Actual (@(Get-YurunaConfigHistory -ID test-config -Path $cfg).Count) -Because 'no backup taken when nothing was written'
        } finally {
            # The backup too: a regression that does write one fails the assert
            # above, and must not then leave it behind.
            Remove-Item -LiteralPath $cfg, "$cfg.previous" -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'Convert-RunnerConfig.ps1 (under the config lock)' {
    It 'converts the file as another process left it while waiting for the config lock, and journals what it replaces' {
        $cfg = New-TempConfig $script:OldConfig
        $ready = Join-Path $script:NamingRoot ('holder-' + [guid]::NewGuid().ToString('N') + '.ready')
        $job = Start-ConfigLockHolderJob -ConfigPath $cfg -ReadyPath $ready -Find 'networkReplicate: true' -Replace 'networkReplicate: false' -HoldSeconds 4
        try {
            Wait-ConfigLockHolderReady -Job $job -ReadyPath $ready
            $run = Invoke-MigrateTool -ConfigPath $cfg
            $edited = [string]($job | Wait-Job -Timeout 60 | Receive-Job)
            Assert-Equal -Expected 0 -Actual $run.ExitCode -Because $run.Output
            $doc = Get-Content -Raw -LiteralPath $cfg
            Assert-Equal -Expected 0 -Actual (@(Get-RetiredConfigKeyPresent -Text $doc)).Count -Because 'the conversion landed after the other writer, not under it'
            Assert-True ($doc -match '(?m)^\s+networkReplicate:\s*false\s*$') 'the other process''s edit survives the conversion'
            $entries = @(Get-ChildItem -LiteralPath "$cfg.previous" -Filter '*-config-naming.yml' -File -ErrorAction SilentlyContinue)
            Assert-Equal -Expected 1 -Actual $entries.Count -Because 'one previous version under the tool''s writer name'
            Assert-Equal -Expected $edited -Actual ([IO.File]::ReadAllText($entries[0].FullName)) -Because 'the entry holds the bytes read after the holder released the lock'
        } finally {
            $job | Remove-Job -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $cfg, "$cfg.previous", $ready -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'strict local key migration preparation' {
    BeforeAll { Import-Module powershell-yaml -ErrorAction Stop }

    It 'restores a blank canonical value and leaves the original config untouched' {
        $inputConfig = [ordered]@{ pool = [ordered]@{ intentGitUrl = 'https://example.invalid/Original.git'; configurationRepositoryUrl = ' ' } }
        $result = ConvertTo-ConfigNamingMigration -Config $inputConfig
        $result.Config.pool.configurationRepositoryUrl | Should -BeExactly 'https://example.invalid/Original.git'
        $result.Config.pool.Contains('intentGitUrl') | Should -BeFalse
        $inputConfig.pool.configurationRepositoryUrl | Should -BeExactly ' '
        $inputConfig.pool.intentGitUrl | Should -BeExactly 'https://example.invalid/Original.git'
    }

    It 'accepts duplicate values after unit conversion and converts a parked duration once' {
        $config = [ordered]@{ cycle = [ordered]@{ stepTimeoutMinutes = 45; stepTimeoutSeconds = 2700 } }
        $first = ConvertTo-ConfigNamingMigration -Config $config -ObsoleteEntry ([ordered]@{ 'vmImage.refreshHours' = '1.5' })
        $first.Config.cycle.stepTimeoutSeconds | Should -Be 2700
        $first.Config.vmImage.refreshIntervalSeconds | Should -Be 5400
        $first.Config.cycle.Contains('stepTimeoutMinutes') | Should -BeFalse
        $first.Obsolete.Count | Should -Be 0
        (ConvertTo-ConfigNamingMigration -Config $first.Config -ObsoleteEntry $first.Obsolete).Changes.Count | Should -Be 0
    }

    It 'preserves false and zero as meaningful canonical values rather than empty defaults' {
        $boolean = [ordered]@{ statusService = [ordered]@{ isEnabled = $true; enabled = $false } }
        { ConvertTo-ConfigNamingMigration -Config $boolean } | Should -Throw '*conflict*'
        $duration = [ordered]@{ cycle = [ordered]@{ stepTimeoutMinutes = 45; stepTimeoutSeconds = 0 } }
        { ConvertTo-ConfigNamingMigration -Config $duration } | Should -Throw '*conflict*'
        $boolean.statusService.enabled | Should -BeFalse
        $duration.cycle.stepTimeoutSeconds | Should -Be 0
    }

    It 'preserves a meaningful canonical value when the retired copy is empty' {
        $config = [ordered]@{ pool = [ordered]@{ intentGitUrl = ''; configurationRepositoryUrl = 'https://example.invalid/current.git' } }
        (ConvertTo-ConfigNamingMigration -Config $config).Config.pool.configurationRepositoryUrl | Should -Be 'https://example.invalid/current.git'
    }

    It 'migrates exact acronym casing without disturbing a current key on a repeated pass' {
        $config = [ordered]@{ vmStart = [ordered]@{ cachingProxyIP = '192.0.2.42' } }
        $first = ConvertTo-ConfigNamingMigration -Config $config
        @($first.Config.vmStart.Keys)[0] | Should -BeExactly 'cachingProxyIPAddress'
        $first.Config.vmStart.cachingProxyIPAddress | Should -Be '192.0.2.42'
        (ConvertTo-ConfigNamingMigration -Config $first.Config).Changes.Count | Should -Be 0
    }

    It 'rejects a blocked destination without partially migrating the caller config' {
        $config = [ordered]@{
            pool = [ordered]@{ intentGitUrl = 'https://example.invalid/keep.git' }
            cycle = [ordered]@{ autoRemediationEnabled = $true; automaticRepair = 'invalid scalar' }
        }
        { ConvertTo-ConfigNamingMigration -Config $config } | Should -Throw '*scalar blocks*'
        $config.pool.intentGitUrl | Should -Be 'https://example.invalid/keep.git'
        $config.pool.Contains('configurationRepositoryUrl') | Should -BeFalse
        $config.cycle.autoRemediationEnabled | Should -BeTrue
    }

    It 'rejects an invalid duration without silently moving it into seconds' {
        $config = [ordered]@{ cycle = [ordered]@{ stepTimeoutMinutes = 'not a number' } }
        { ConvertTo-ConfigNamingMigration -Config $config } | Should -Throw '*numeric duration*'
        $config.cycle.stepTimeoutMinutes | Should -Be 'not a number'
    }

    It 'rejects a parked YAML collection rather than treating it as a scalar URL' {
        $parked = [ordered]@{ 'pool.intentGitUrl' = '[one, two]' }
        { ConvertTo-ConfigNamingMigration -Config ([ordered]@{}) -ObsoleteEntry $parked } | Should -Throw '*valid YAML scalar*'
        $parked.Contains('pool.intentGitUrl') | Should -BeTrue
    }
}

Describe 'naming tool recovery of an already reconciled configuration' {
    It 'recovers parked registered values, preserves unrelated evidence, and then no-ops' {
        $cfg = New-TempConfig "pool:`n  enabled: true`n  configurationRepositoryUrl: ''`n# --- Obsolete keys ---`n#   pool.intentGitUrl: https://Example.invalid/Custom/pool-intent.git`n#   unregistered.savedPath: /mnt/keep-me`n"
        try {
            $inputText = [IO.File]::ReadAllText($cfg)
            (Invoke-MigrateTool -ConfigPath $cfg).ExitCode | Should -Be 0
            $firstText = [IO.File]::ReadAllText($cfg)
            $doc = ConvertFrom-Yaml -Yaml $firstText -Ordered
            $doc.pool.enabled | Should -BeTrue
            $doc.pool.configurationRepositoryUrl | Should -BeExactly 'https://Example.invalid/Custom/pool-intent.git'
            $firstText | Should -Match '#   unregistered.savedPath: /mnt/keep-me'
            $firstText | Should -Not -Match '#   pool.intentGitUrl:'
            $history = @(Get-YurunaConfigHistory -ID test-config -Path $cfg)
            $history.Count | Should -Be 1
            [IO.File]::ReadAllText($history[0].Path) | Should -BeExactly $inputText
            (Invoke-MigrateTool -ConfigPath $cfg).ExitCode | Should -Be 0
            [IO.File]::ReadAllText($cfg) | Should -BeExactly $firstText
        } finally { Remove-Item -LiteralPath $cfg, "$cfg.previous" -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'leaves conflicting parked values untouched with no migration backup' {
        $cfg = New-TempConfig "pool:`n  configurationRepositoryUrl: https://example.invalid/current.git`n# --- Obsolete keys ---`n#   pool.intentGitUrl: https://example.invalid/other.git`n"
        try {
            $inputText = [IO.File]::ReadAllText($cfg)
            (Invoke-MigrateTool -ConfigPath $cfg).ExitCode | Should -Be 1
            [IO.File]::ReadAllText($cfg) | Should -BeExactly $inputText
            @(Get-YurunaConfigHistory -ID test-config -Path $cfg).Count | Should -Be 0
        } finally { Remove-Item -LiteralPath $cfg, "$cfg.previous" -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'naming tool preservation of YAML scalar content' {
    It 'preserves multiline credentials while renaming and retaining parked evidence' {
        $cfg = New-TempConfig "repositories:`n  GH_TOKEN: |`n    line-one`n    line-two`n# --- Obsolete keys ---`n#   unregistered.keep: evidence`n"
        try {
            $before = Get-Content -Raw $cfg | ConvertFrom-Yaml -Ordered
            (Invoke-MigrateTool -ConfigPath $cfg).ExitCode | Should -Be 0
            $after = Get-Content -Raw $cfg | ConvertFrom-Yaml -Ordered
            $after.repositories.gitHubToken | Should -BeExactly $before.repositories.GH_TOKEN
            [IO.File]::ReadAllText($cfg) | Should -Match '#   unregistered.keep: evidence'
        } finally { Remove-Item -LiteralPath $cfg, "$cfg.previous" -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'cycle.autoRefreshAfterStalls -> cycle.automaticHostRepairStallThreshold keeps the operator value' {
    # The operator-configuration rule: every writer of test.config.yml keeps a
    # value the operator set, reports the rename as previous -> new before the
    # write, and names where the previous file is kept. The seeded value 3 is
    # not the template default (0), so a writer that drops the retired key and
    # fills the default fails here.
    BeforeAll {
        Import-Module powershell-yaml -ErrorAction Stop
        Import-Module (Join-Path $here 'Test.TemplateReconciliation.psm1') -DisableNameChecking
        $script:KnobTemplate = Get-YurunaConfigPath -ID test-config -RepoRoot $repoRoot -Template
        $templateText = [IO.File]::ReadAllText($script:KnobTemplate)
        if ($templateText -notmatch '(?m)^  automaticHostRepairStallThreshold: 0\s*$') { throw 'The template no longer carries cycle.automaticHostRepairStallThreshold with its default 0.' }
        $script:KnobSeed = $templateText -replace '(?m)^  automaticHostRepairStallThreshold: 0(\s*)$', '  autoRefreshAfterStalls: 3$1'
        $script:KnobReport = 'cycle.autoRefreshAfterStalls: 3 -> cycle.automaticHostRepairStallThreshold: 3'
        function Confirm-KnobMigrated {
            param([string]$ConfigPath)
            $text = [IO.File]::ReadAllText($ConfigPath)
            $doc = ConvertFrom-Yaml -Yaml $text -Ordered
            $doc.cycle.automaticHostRepairStallThreshold | Should -Be 3 -Because 'the operator value survives on disk under the new key'
            Test-RetiredConfigKeyLine -Text $text -DottedPath 'cycle.autoRefreshAfterStalls' | Should -BeFalse
        }
    }

    It 'is a registered retired key' {
        $found = @(Get-RetiredConfigKeyPresent -Text $script:KnobSeed)
        $found.Count | Should -Be 1
        $found[0].New | Should -Be 'cycle.automaticHostRepairStallThreshold'
        $found[0].Factor | Should -Be 1
    }

    It 'retains the previous version and reports a renamed knob before writing it for <Writer>' -ForEach @(
        @{ Writer = 'template-overlay' }, @{ Writer = 'validator' }
    ) {
        $fixtureRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $template = Get-YurunaConfigPath -ID test-config -RepoRoot $fixtureRoot -Template
        $cfg = Get-YurunaConfigPath -ID test-config -RepoRoot $fixtureRoot
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $template))
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $cfg))
        [IO.File]::Copy($script:KnobTemplate, $template)
        [IO.File]::WriteAllText($cfg, $script:KnobSeed)
        $script:KnobSeen = [System.Collections.Generic.List[object]]::new()
        $script:KnobPath = $cfg
        Mock -ModuleName Yuruna.Configuration Write-Warning {
            $script:KnobSeen.Add([pscustomobject]@{ Message = [string]$Message; OnDisk = [IO.File]::ReadAllText($script:KnobPath) })
        }

        $result = Update-YurunaConfigDocument -ID test-config -RepoRoot $fixtureRoot -Writer $Writer -Confirm:$false
        $result.Wrote | Should -BeTrue
        [IO.File]::ReadAllText($result.PreviousPath) | Should -BeExactly $script:KnobSeed
        Confirm-KnobMigrated -ConfigPath $cfg
        $report = @($script:KnobSeen | Where-Object { $_.Message.Contains($script:KnobReport) })
        $report.Count | Should -Be 1 -Because "the rename is reported as previous -> new; saw: $(@($script:KnobSeen.Message) -join ' | ')"
        $report[0].OnDisk | Should -BeExactly $script:KnobSeed -Because 'the report comes before the file changes'
        $report[0].Message | Should -Match ([regex]::Escape($result.PreviousPath)) -Because 'the report identifies the previous version'
    }

    It 'survives framework/tools/Convert-RunnerConfig.ps1, which reports the rename and the backup' {
        $cfg = New-TempConfig ''
        [IO.File]::WriteAllText($cfg, $script:KnobSeed)
        try {
            $run = Invoke-MigrateTool -ConfigPath $cfg
            $run.ExitCode | Should -Be 0 -Because $run.Output
            $doc = ConvertFrom-Yaml -Yaml ([IO.File]::ReadAllText($cfg)) -Ordered
            $doc.cycle.automaticHostRepairStallThreshold | Should -Be 3
            $history = @(Get-YurunaConfigHistory -ID test-config -Path $cfg)
            $history.Count | Should -Be 1
            [IO.File]::ReadAllText($history[0].Path) | Should -BeExactly $script:KnobSeed
            $run.Output | Should -Match ([regex]::Escape($script:KnobReport))
            $run.Output | Should -Match ([regex]::Escape($history[0].Path))
        } finally {
            Remove-Item -LiteralPath $cfg, "$cfg.previous" -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'validator reconciliation before retired-key validation' {
    BeforeAll {
        Import-Module (Join-Path $here 'Test.TemplateReconciliation.psm1') -DisableNameChecking
        $script:ValidatorNamingRoot = New-YurunaTestTempDir -Prefix 'yrn-validator-naming'
        $script:ValidatorNamingHarness = Join-Path $script:ValidatorNamingRoot 'gate-sections.ps1'
        $script:ValidatorNamingModules = $here
        $realTemplate = Get-YurunaConfigPath -ID test-config -RepoRoot $repoRoot -Template
        $script:ValidatorNamingTemplate = Get-YurunaConfigPath -ID test-config -RepoRoot $script:ValidatorNamingRoot -Template
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $script:ValidatorNamingTemplate))
        [IO.File]::Copy($realTemplate, $script:ValidatorNamingTemplate)
        $production = [IO.File]::ReadAllText((Join-Path $repoRoot 'operate/Test-RunnerConfig.ps1'))
        $start = $production.IndexOf('# --- REGION: Section 2a:')
        $end = $production.IndexOf('# --- REGION: Section 3:')
        if ($start -lt 0 -or $end -le $start) { throw 'Validator configuration section boundaries are missing.' }
        $ast = [Management.Automation.Language.Parser]::ParseInput($production, [ref]$null, [ref]$null)
        $secretCheck = (Get-YurunaTestFunctionAst -Ast $ast -FunctionName 'Get-ConfigSecretForValidation').Extent.Text
        $header = @'
param([string]$ConfigPath, [string]$RepoRoot, [string]$TemplatePath, [string]$ReportPath, [string]$ModulesDir)
$ErrorActionPreference = 'Stop'
$script:ModulesDir = $ModulesDir
Import-Module powershell-yaml -DisableNameChecking
Import-Module (Join-Path $ModulesDir '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $ModulesDir '../../automation/Yuruna.Configuration.psm1') -DisableNameChecking
Import-Module (Join-Path $ModulesDir 'Test.Output.psm1') -Global -DisableNameChecking
Import-Module (Join-Path $ModulesDir 'Test.Config.psm1') -Global -DisableNameChecking
Initialize-OutputState
$Config = Get-YurunaConfigContent -ID test-config -Path $ConfigPath -RepoRoot $RepoRoot -ThrowOnError
$ApplyConfigMigration = $false
$OnConfigSchemaDrift = 'Fail'
'@
        $footer = @'
$state = Get-OutputState
$report = @{
    failCount = $state.FailCount; failures = $state.Failures
    configuredUrl = $Config.pool.configurationRepositoryUrl
    previousPath = $res.PreviousPath
}
[IO.File]::WriteAllText($ReportPath, ($report | ConvertTo-Json -Depth 10))
if ($state.FailCount -gt 0) { exit 1 }
exit 0
'@
        # Exercise the production blocks in their actual order in a fresh child;
        # host provisioning and network validation are outside these boundaries.
        $sections = $production.Substring($start, $end - $start)
        [IO.File]::WriteAllText($script:ValidatorNamingHarness, (@($header, $secretCheck, $sections, $footer) -join "`n"))
        function Invoke-ValidatorNamingGate {
            param([string]$ConfigPath)
            $reportPath = "$ConfigPath.gate-report.json"
            $output = & ([Environment]::ProcessPath) -NoProfile -File $script:ValidatorNamingHarness `
                -ConfigPath $ConfigPath -RepoRoot $script:ValidatorNamingRoot -TemplatePath $script:ValidatorNamingTemplate `
                -ReportPath $reportPath -ModulesDir $script:ValidatorNamingModules 2>&1
            $exitCode = $LASTEXITCODE
            $report = if (Test-Path -LiteralPath $reportPath) { Get-Content -Raw $reportPath | ConvertFrom-Json -AsHashtable } else { $null }
            return @{ ExitCode = $exitCode; Output = ($output -join "`n"); Report = $report }
        }
    }
    AfterAll { Remove-YurunaTestTempDir $script:ValidatorNamingRoot }

    It 'accepts an active retired pool URL on the first gate after successful migration' {
        $cfg = Join-Path $script:ValidatorNamingRoot 'active-old.yml'
        $templateText = [IO.File]::ReadAllText($script:ValidatorNamingTemplate)
        $oldText = $templateText -creplace 'configurationRepositoryUrl:', 'intentGitUrl:'
        $previous = ConvertFrom-Yaml -Yaml $oldText -Ordered
        $previous.pool.enabled = $true
        $previous.pool.intentGitUrl = 'https://Example.invalid/Operator/pool-intent.git'
        $inputText = ConvertTo-DocumentedConfigYaml -TemplateText $oldText -Config $previous
        [IO.File]::WriteAllText($cfg, $inputText)

        $first = Invoke-ValidatorNamingGate -ConfigPath $cfg
        $first.ExitCode | Should -Be 0 -Because $first.Output
        $first.Report.failCount | Should -Be 0
        $first.Report.configuredUrl | Should -BeExactly 'https://Example.invalid/Operator/pool-intent.git'
        [IO.File]::ReadAllText($first.Report.previousPath) | Should -BeExactly $inputText
        $landed = [IO.File]::ReadAllText($cfg)
        (Invoke-ValidatorNamingGate -ConfigPath $cfg).ExitCode | Should -Be 0
        [IO.File]::ReadAllText($cfg) | Should -BeExactly $landed
    }

    It 'accepts a repaired parked pool URL on the first gate' {
        $cfg = Join-Path $script:ValidatorNamingRoot 'parked-old.yml'
        $templateText = [IO.File]::ReadAllText($script:ValidatorNamingTemplate)
        $current = ConvertFrom-Yaml -Yaml $templateText -Ordered
        $current.pool.enabled = $true
        $current.pool.configurationRepositoryUrl = ''
        $inputText = ConvertTo-DocumentedConfigYaml -TemplateText $templateText -Config $current `
            -ObsoleteEntry ([ordered]@{ 'pool.intentGitUrl' = 'https://Example.invalid/Original/pool-intent.git' })
        [IO.File]::WriteAllText($cfg, $inputText)
        $first = Invoke-ValidatorNamingGate -ConfigPath $cfg
        $first.ExitCode | Should -Be 0 -Because $first.Output
        $first.Report.failCount | Should -Be 0
        $first.Report.configuredUrl | Should -BeExactly 'https://Example.invalid/Original/pool-intent.git'
        [IO.File]::ReadAllText($first.Report.previousPath) | Should -BeExactly $inputText
    }

    It 'fails conflicting active values without changing the file or creating a backup' {
        $cfg = Join-Path $script:ValidatorNamingRoot 'conflicting.yml'
        $templateText = [IO.File]::ReadAllText($script:ValidatorNamingTemplate)
        $current = ConvertFrom-Yaml -Yaml $templateText -Ordered
        $current.pool.enabled = $true
        $current.pool.configurationRepositoryUrl = 'https://example.invalid/current.git'
        $inputText = ConvertTo-DocumentedConfigYaml -TemplateText $templateText -Config $current
        $inputText = $inputText -creplace '(?m)^(  configurationRepositoryUrl:.*)$', "`$1`n  intentGitUrl: https://example.invalid/conflicting.git"
        [IO.File]::WriteAllText($cfg, $inputText)
        $result = Invoke-ValidatorNamingGate -ConfigPath $cfg
        $result.ExitCode | Should -Be 1 -Because $result.Output
        $result.Report.failCount | Should -BeGreaterThan 0
        ($result.Report.failures.Message -join ' ') | Should -Match 'conflict'
        [IO.File]::ReadAllText($cfg) | Should -BeExactly $inputText
        Test-Path "$cfg.previous" | Should -BeFalse
    }
}
