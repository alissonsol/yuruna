<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4258b834-1062-42d9-98d6-f3e2b1ac55f0
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
#>
#requires -Version 7
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'Test.Assert.psm1') -Force -DisableNameChecking
    # The private state root and the runner gate resolve under $HOME; a scratch
    # home keeps this suite and every process it starts off the operator's own.
    $script:TestHome = Enter-YurunaTestHome
    $script:Root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    $script:Driver = Join-Path $script:Root 'framework/tools/Initialize-GitMirrorNativeInstall.ps1'
    $script:Recipes = (Get-Content (Join-Path $script:Root 'framework/runner/fixtures/git-mirror/native-install-recipes.json') -Raw | ConvertFrom-Json -AsHashtable).recipes
    function Invoke-NativeInstallFixture {
        param([string]$Action = 'Prepare', [string]$Mode = 'Main', [switch]$WithoutConsent, [string[]]$ExtraArguments = @())
        $arguments = @('-NoProfile', '-NonInteractive', '-File', $script:CopiedDriver, '-Action', $Action,
            '-Mode', $Mode, '-TargetRoot', $script:Target, '-OldRoot', $script:Old, '-StatePath', $script:State,
            '-RuntimeDir', (Join-Path $script:State runtime), '-ConfigPath', $script:Config,
            '-ConfigSourcePath', $script:ConfigSource)
        if (-not $WithoutConsent) { $arguments += '-DisposableTarget' }
        $arguments += $ExtraArguments
        $output = & (Get-Process -ID $PID).Path @arguments 2>&1 | Out-String
        return @{ ExitCode=$LASTEXITCODE; Output=$output }
    }
    # The driver in its own process, started from a thread job so the caller can
    # act while it runs; the job returns the same shape as Invoke-NativeInstallFixture.
    function Start-NativeInstallFixtureJob {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseUsingScopeModifierInNewRunspaces', '',
            Justification = 'The arguments arrive through -ArgumentList into the job param() block; the analyzer does not follow that path.')]
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Test fixture: starts the disposable driver against TestDrive paths.')]
        param([string[]]$ExtraArguments = @())
        $arguments = @('-NoProfile', '-NonInteractive', '-File', $script:CopiedDriver, '-Mode', 'Main',
            '-TargetRoot', $script:Target, '-OldRoot', $script:Old, '-StatePath', $script:State,
            '-RuntimeDir', (Join-Path $script:State runtime), '-ConfigPath', $script:Config,
            '-ConfigSourcePath', $script:ConfigSource, '-DisposableTarget') + $ExtraArguments
        return Start-ThreadJob -ScriptBlock {
            param([string]$Pwsh, [string[]]$Arguments)
            $output = & $Pwsh @Arguments 2>&1 | Out-String
            @{ ExitCode = $LASTEXITCODE; Output = $output }
        } -ArgumentList (Get-Process -ID $PID).Path, $arguments
    }
    function Initialize-LifecycleModuleFixture {
        $modules = Join-Path $script:Candidate 'framework/runner/modules'
        $null = New-Item -ItemType Directory -Path $modules, (Join-Path $script:Candidate 'framework/automation') -Force
        foreach ($name in @('Test.SingleInstance', 'Test.StateFile', 'Test.SingleFlightLock', 'Test.CriticalRecord',
                'Test.InnerSpawn', 'Test.TemplateReconciliation', 'Test.ConfigNaming', 'Test.Catalog', 'Test.Locale',
                'Test.HostCondition.Mac')) {
            Copy-Item (Join-Path $script:Root "framework/runner/modules/$name.psm1") $modules
        }
        foreach ($name in @('Yuruna.Common', 'Yuruna.Configuration', 'Yuruna.Globalization', 'Yuruna.SingleFlightLock', 'Yuruna.StateFile')) {
            Copy-Item (Join-Path $script:Root "framework/automation/$name.psm1") (Join-Path $script:Candidate 'framework/automation')
        }
        $globalization = Join-Path $script:Candidate 'framework/localization'
        $null = New-Item -ItemType Directory -Path $globalization, (Join-Path $globalization manifests), (Join-Path $globalization generated) -Force
        Copy-Item (Join-Path $script:Root 'framework/localization/locale-manifest.json') $globalization
        Copy-Item (Join-Path $script:Root 'framework/localization/manifests/catalog-set.json') (Join-Path $globalization manifests)
        Copy-Item (Join-Path $script:Root 'framework/localization/generated/powershell') (Join-Path $globalization generated) -Recurse
        $templatePath = Join-Path $script:Target 'config/template/test.config.yml.template'
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $templatePath))
        Copy-Item (Join-Path $script:Root 'config/template/test.config.yml.template') $templatePath
    }
}

AfterAll { Exit-YurunaTestHome $script:TestHome }

Describe 'Native installer fixture preparation' {
    BeforeEach {
        $script:Fixture = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:Candidate = Join-Path $script:Fixture candidate
        $script:Old = Join-Path $script:Fixture old
        $script:Target = Join-Path $script:Fixture target
        $script:State = Join-Path $script:Fixture state
        $script:Config = Join-Path $script:Target 'test/operator.config.yml'
        $script:ConfigSource = Join-Path $script:Fixture operator.yml
        $null = New-Item -ItemType Directory -Path $script:Candidate, $script:Old, $script:Target, $script:State,
            (Join-Path $script:Candidate 'framework/tools'), (Join-Path $script:Candidate 'framework/runner/fixtures/git-mirror') -Force
        $script:CopiedDriver = Join-Path $script:Candidate 'framework/tools/Initialize-GitMirrorNativeInstall.ps1'
        Copy-Item $script:Driver $script:CopiedDriver
        $null = New-YurunaTestGitRepository -Path $script:Old -CommitMessage 'initial'
        if ($LASTEXITCODE) { throw 'Could not create native installer Git fixture.' }
        $script:OldCommit = ([string](& git -C $script:Old rev-parse HEAD)).Trim()
        # The driver is unchanged; a disposable candidate contract binds its
        # disposable old source, avoiding downloads in the ordinary test suite.
        @{ schema='yuruna.git-mirror.public-fixture/v1'; release='fixture'; commit=$script:OldCommit } |
            ConvertTo-Json | Set-Content (Join-Path $script:Candidate 'framework/runner/fixtures/git-mirror/public-2026.10.18.2.json')
        @{ schema='yuruna.git-mirror.disposable-target/v1'; targetRoot=$script:Target } |
            ConvertTo-Json | Set-Content (Join-Path $script:State disposable-target.json)
        [IO.File]::WriteAllText($script:ConfigSource, "repositories:`n  projectUrl: file:///operator/project`nlogLevel: Warning`n")
    }

    It 'prepares exact old main with the non-default selected config and canonical upstream' {
        $result = Invoke-NativeInstallFixture
        $result.ExitCode | Should -Be 0 -Because $result.Output
        ([string](& git -C $script:Target rev-parse HEAD)).Trim() | Should -BeExactly $script:OldCommit
        ([string](& git -C $script:Target branch --show-current)).Trim() | Should -BeExactly main
        ([string](& git -C $script:Target config branch.main.merge)).Trim() | Should -BeExactly refs/heads/main
        ([string](& git -C $script:Target remote get-url origin)).Trim() | Should -BeExactly https://github.com/alissonsol/yuruna.git
        (Get-Content $script:Config -Raw) | Should -BeExactly (Get-Content $script:ConfigSource -Raw)
        ([string](& git -C $script:Old rev-parse HEAD)).Trim() | Should -BeExactly $script:OldCommit
    }
    It 'moves fixture settings before adoption and restores only legacy identity for rollback' {
        $legacyConfig = Join-Path $script:Target 'test/test.config.yml'
        $script:Config = $legacyConfig
        (Invoke-NativeInstallFixture).ExitCode | Should -Be 0
        Initialize-LifecycleModuleFixture
        $authentication = Join-Path $script:Target 'test/status/extension/authentication'
        [void][IO.Directory]::CreateDirectory($authentication)
        $legacyUsers = Join-Path $authentication 'users.yml'
        $legacyVault = Join-Path $authentication 'vault.yml'
        [IO.File]::WriteAllText($legacyUsers, 'users: {}')
        [IO.File]::WriteAllText($legacyVault, 'users: {}')
        $moved = Invoke-NativeInstallFixture -Action MoveConfiguration
        $moved.ExitCode | Should -Be 0 -Because $moved.Output
        [IO.File]::Exists($legacyConfig) | Should -BeFalse
        [IO.File]::Exists($legacyUsers) | Should -BeFalse
        [IO.File]::Exists($legacyVault) | Should -BeFalse
        $managed = Join-Path $script:Target 'config/current/test.config.yml'
        [IO.File]::ReadAllText($managed) | Should -BeExactly ([IO.File]::ReadAllText($script:ConfigSource))
        $managedUsers = Join-Path $script:Target 'config/current/users.yml'
        $managedVault = Join-Path $script:Target 'vault/current/vault.yml'
        [IO.File]::ReadAllText($managedUsers) | Should -BeExactly 'users: {}'
        [IO.File]::ReadAllText($managedVault) | Should -BeExactly 'users: {}'
        foreach ($folder in 'config/current', 'config/previous', 'vault/current', 'vault/previous') {
            $path = Join-Path $script:Target $folder
            [IO.Directory]::Exists($path) | Should -BeTrue
            if (-not $IsWindows) { [int][IO.File]::GetUnixFileMode($path) | Should -Be 448 }
        }
        $script:Config = $managed
        $rollback = Invoke-NativeInstallFixture -Action RestoreLegacyIdentity
        $rollback.ExitCode | Should -Be 0 -Because $rollback.Output
        [IO.File]::ReadAllText($legacyUsers) | Should -BeExactly 'users: {}'
        [IO.File]::ReadAllText($legacyVault) | Should -BeExactly 'users: {}'
        [IO.File]::Exists($legacyConfig) | Should -BeFalse
        [IO.File]::ReadAllText($managed) | Should -BeExactly ([IO.File]::ReadAllText($script:ConfigSource))

        [IO.File]::WriteAllText($legacyUsers, 'users: {fixture: {}}')
        $reupgrade = Invoke-NativeInstallFixture -Action MoveConfiguration
        $reupgrade.ExitCode | Should -Be 0 -Because $reupgrade.Output
        [IO.File]::ReadAllText($managedUsers) | Should -BeExactly 'users: {fixture: {}}'
        [IO.File]::Exists($legacyUsers) | Should -BeFalse
        [IO.File]::ReadAllText($managed) | Should -BeExactly ([IO.File]::ReadAllText($script:ConfigSource))
    }

    It 'prepares a real detached public pin' {
        $result = Invoke-NativeInstallFixture -Mode Pin
        $result.ExitCode | Should -Be 0 -Because $result.Output
        ([string](& git -C $script:Target rev-parse HEAD)).Trim() | Should -BeExactly $script:OldCommit
        & git -C $script:Target symbolic-ref -q HEAD | Out-Null
        $LASTEXITCODE | Should -Not -Be 0
    }
    It 'holds the controlled origin at the old commit until the explicit advance to the frozen candidate' {
        $prepared = Invoke-NativeInstallFixture -ExtraArguments '-AutomaticOrigin'
        $prepared.ExitCode | Should -Be 0 -Because $prepared.Output
        $controlled = Join-Path $script:State adoption-origin.git
        ([string](& git -C $controlled rev-parse HEAD)).Trim() | Should -BeExactly $script:OldCommit
        $upstream = Join-Path $script:Fixture prepared-upstream
        & git clone -q $script:Old $upstream
        Set-YurunaTestGitIdentity -Path $upstream
        & git -C $upstream checkout -q -B main
        [IO.File]::WriteAllText((Join-Path $upstream VERSION), "prepared`n")
        & git -C $upstream add VERSION
        & git -C $upstream commit -qm prepared
        if ($LASTEXITCODE) { throw 'Could not advance the disposable candidate.' }
        $candidate = ([string](& git -C $upstream rev-parse HEAD)).Trim()
        $tree = ([string](& git -C $upstream rev-parse 'HEAD^{tree}')).Trim()
        $previousCount = $env:GIT_CONFIG_COUNT
        $index = if ($previousCount) { [int]$previousCount } else { 0 }
        $keyName = "GIT_CONFIG_KEY_$index"
        $valueName = "GIT_CONFIG_VALUE_$index"
        $saved = Save-YurunaTestEnvironment -Name 'GIT_CONFIG_COUNT', $keyName, $valueName
        try {
            [Environment]::SetEnvironmentVariable($keyName, "url.$([uri]::new($upstream).AbsoluteUri).insteadOf")
            [Environment]::SetEnvironmentVariable($valueName, 'https://github.com/alissonsol/yuruna.git')
            $env:GIT_CONFIG_COUNT = [string]($index + 1)
            $advanced = Invoke-NativeInstallFixture -Action AdvanceOrigin -ExtraArguments @('-CandidateTree', $tree)
            $advanced.ExitCode | Should -Be 0 -Because $advanced.Output
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
        ([string](& git -C $controlled rev-parse refs/heads/main)).Trim() | Should -BeExactly $candidate
        ([string](& git -C $script:Target rev-parse HEAD)).Trim() | Should -BeExactly $script:OldCommit
        ([string](& git -C $script:Old rev-parse HEAD)).Trim() | Should -BeExactly $script:OldCommit
        $record = Get-Content (Join-Path $script:State advance.json) -Raw | ConvertFrom-Json -AsHashtable
        $record.candidateTree | Should -BeExactly $tree
        $record.candidateCommit | Should -BeExactly $candidate
    }
    It 'leaves a fresh target empty for the signed installer' {
        $script:Config = Join-Path $script:Target 'config/current/test.config.yml'
        $result = Invoke-NativeInstallFixture -Mode Fresh
        $result.ExitCode | Should -Be 0 -Because $result.Output
        @(Get-ChildItem $script:Target -Force).Count | Should -Be 0
        Test-Path (Join-Path $script:State runtime) | Should -BeTrue
    }
    It 'forces the actual non-fast-forward path with a target-only local commit' {
        (Invoke-NativeInstallFixture).ExitCode | Should -Be 0
        $result = Invoke-NativeInstallFixture -Action Diverge
        $result.ExitCode | Should -Be 0 -Because $result.Output
        ([string](& git -C $script:Target rev-parse HEAD)).Trim() | Should -Not -BeExactly $script:OldCommit
        ([string](& git -C $script:Target rev-parse HEAD^)).Trim() | Should -BeExactly $script:OldCommit
        ([string](& git -C $script:Old rev-parse HEAD)).Trim() | Should -BeExactly $script:OldCommit
        Test-Path (Join-Path $script:Old qualification-local-change.txt) | Should -BeFalse
    }
    It 'refuses a nonempty target without removing existing work' {
        $sentinel = Join-Path $script:Target operator.txt
        [IO.File]::WriteAllText($sentinel, 'keep')
        $result = Invoke-NativeInstallFixture
        $result.ExitCode | Should -Not -Be 0
        $result.Output | Should -Match 'empty disposable target'
        [IO.File]::ReadAllText($sentinel) | Should -BeExactly keep
    }
    It 'requires the explicit consent switch even with a valid marker' {
        $result = Invoke-NativeInstallFixture -WithoutConsent
        $result.ExitCode | Should -Not -Be 0
        $result.Output | Should -Match 'requires -DisposableTarget'
        @(Get-ChildItem $script:Target -Force).Count | Should -Be 0
    }
    It 'refuses a marker naming another target' {
        @{ schema='yuruna.git-mirror.disposable-target/v1'; targetRoot=$script:Old } |
            ConvertTo-Json | Set-Content (Join-Path $script:State disposable-target.json)
        $result = Invoke-NativeInstallFixture
        $result.ExitCode | Should -Not -Be 0
        $result.Output | Should -Match 'marker does not match'
        @(Get-ChildItem $script:Target -Force).Count | Should -Be 0
    }
    It 'refuses protected source and configuration paths' {
        $script:Config = Join-Path $script:Old test.config.yml
        $result = Invoke-NativeInstallFixture
        $result.ExitCode | Should -Not -Be 0
        $result.Output | Should -Match 'configuration must belong'
        Test-Path $script:Config | Should -BeFalse
    }
    It 'rejects an old checkout that differs from the frozen fixture commit' {
        & git -C $script:Old commit --allow-empty -qm changed
        $result = Invoke-NativeInstallFixture
        $result.ExitCode | Should -Not -Be 0
        $result.Output | Should -Match 'not the frozen public fixture'
        @(Get-ChildItem $script:Target -Force).Count | Should -Be 0
    }
    It 'requires a non-default operator value for the preservation observation' {
        [IO.File]::WriteAllText($script:ConfigSource, "repositories:`n  projectUrl: https://github.com/alissonsol/yuruna-project.git`n")
        $result = Invoke-NativeInstallFixture
        $result.ExitCode | Should -Not -Be 0
        $result.Output | Should -Match 'non-default operator project URL'
        @(Get-ChildItem $script:Target -Force).Count | Should -Be 0
    }
    It 'refuses a configuration observation when only the legacy default still exists' {
        $script:Config = Join-Path $script:Target 'test/test.config.yml'
        (Invoke-NativeInstallFixture).ExitCode | Should -Be 0
        Initialize-LifecycleModuleFixture
        $observed = Invoke-NativeInstallFixture -Action Observe
        $observed.ExitCode | Should -Not -Be 0
        $observed.Output | Should -Match 'The installed configuration is missing'
        Test-Path (Join-Path $script:State observed.json) | Should -BeFalse
    }

    It 'measures the actual repository identity and flags a recovery checkout' {
        (Invoke-NativeInstallFixture).ExitCode | Should -Be 0
        Initialize-LifecycleModuleFixture
        $observed = Invoke-NativeInstallFixture -Action Observe
        $observed.ExitCode | Should -Be 0 -Because $observed.Output
        $first = Get-Content (Join-Path $script:State observed.json) -Raw | ConvertFrom-Json -AsHashtable
        $first.repositoryIdentityPreserved | Should -BeTrue
        $first.noRecoveryCheckout | Should -BeTrue
        $first.runnerAlive | Should -BeFalse
        & git -C $script:Target remote set-url origin file:///changed/operator
        $null = New-Item -ItemType Directory -Path ($script:Target + '.backup.fixture')
        $observed = Invoke-NativeInstallFixture -Action Observe
        $observed.ExitCode | Should -Be 0 -Because $observed.Output
        $second = Get-Content (Join-Path $script:State observed.json) -Raw | ConvertFrom-Json -AsHashtable
        $second.repositoryIdentityPreserved | Should -BeFalse
        $second.noRecoveryCheckout | Should -BeFalse
        $second.recoveryCheckoutCount | Should -Be 1
    }
    It 'detects a changed operator value against a production configuration snapshot' {
        $script:Config = Join-Path $script:Target 'config/current/test.config.yml'
        (Invoke-NativeInstallFixture).ExitCode | Should -Be 0
        Initialize-LifecycleModuleFixture
        Import-Module (Join-Path $script:Root 'framework/runner/modules/Test.SingleInstance.psm1') -DisableNameChecking
        $snapshot = Join-Path $script:State 'capture/state.json'
        $null = Invoke-YurunaInstallerState -Action Capture -RepoRoot $script:Target `
            -RuntimeDir (Join-Path $script:State runtime) -PrivateRoot (Join-Path $script:State private) -SnapshotPath $snapshot
        $first = Invoke-NativeInstallFixture -Action Observe -ExtraArguments @('-SnapshotPath', $snapshot)
        $first.ExitCode | Should -Be 0 -Because $first.Output
        (Get-Content (Join-Path $script:State observed.json) -Raw | ConvertFrom-Json).configurationValuesPreserved | Should -BeTrue
        [IO.File]::WriteAllText($script:Config, ([IO.File]::ReadAllText($script:Config).Replace('logLevel: Warning', 'logLevel: Error')))
        $second = Invoke-NativeInstallFixture -Action Observe -ExtraArguments @('-SnapshotPath', $snapshot)
        $second.ExitCode | Should -Be 0 -Because $second.Output
        (Get-Content (Join-Path $script:State observed.json) -Raw | ConvertFrom-Json).configurationValuesPreserved | Should -BeFalse
    }
    It 'enrolls a validated provisioning export with a prior-value report and preserves operator values' {
        (Invoke-NativeInstallFixture).ExitCode | Should -Be 0
        Initialize-LifecycleModuleFixture
        $rsa = [Security.Cryptography.RSA]::Create(3072)
        try { $public = [Convert]::ToBase64String($rsa.ExportSubjectPublicKeyInfo()) } finally { $rsa.Dispose() }
        Import-Module (Join-Path $script:Root 'framework/runner/modules/Test.TemplateReconciliation.psm1') -DisableNameChecking
        $keyID = Get-ConfigMirrorKeyID -Value $public
        $export = Join-Path $script:State export.json
        @{publicKey=$public; keyId=$keyID} | ConvertTo-Json | Set-Content $export
        $before = Get-Content $script:Config -Raw
        $result = Invoke-NativeInstallFixture -Action Enroll -ExtraArguments @('-MirrorKeyExportPath', $export, '-MirrorUrl', 'http://127.0.0.1:8765', '-MirrorMode', 'fallback')
        $result.ExitCode | Should -Be 0 -Because $result.Output
        $result.Output | Should -Match 'repositories.mirror.verificationPublicKeys:.* -> '
        $current = Get-Content $script:Config -Raw | ConvertFrom-Yaml
        $current.repositories.projectUrl | Should -BeExactly file:///operator/project
        $current.logLevel | Should -BeExactly Warning
        $current.repositories.mirror.mode | Should -BeExactly fallback
        @($current.repositories.mirror.verificationPublicKeys) | Should -Contain $public
        Import-Module (Join-Path $script:Root 'framework/automation/Yuruna.Configuration.psm1') -DisableNameChecking
        $previous = @(Get-YurunaConfigHistory -ID test-config -RepoRoot $script:Target -Path $script:Config)
        $previous | Should -HaveCount 1
        (Get-Content $previous[0].Path -Raw) | Should -BeExactly $before
        $record = Get-Content (Join-Path $script:State enrollment.json) -Raw | ConvertFrom-Json -AsHashtable
        $record.backupSha256 | Should -BeExactly (Get-FileHash -LiteralPath $previous[0].Path).Hash.ToLowerInvariant()
        $record.keyId | Should -BeExactly $keyID
        $record.keyEnrolled | Should -BeTrue
        $record.operatorValuesPreserved | Should -BeTrue
        # Reports expose fingerprints, never the raw key or unrelated config.
        (Get-Content (Join-Path $script:State enrollment.json) -Raw) | Should -Not -Match ([regex]::Escape($public))
    }
    It 'enrolls from the file as another writer left it while the enrollment waited for the config lock' {
        (Invoke-NativeInstallFixture).ExitCode | Should -Be 0
        Initialize-LifecycleModuleFixture
        $rsa = [Security.Cryptography.RSA]::Create(3072)
        try { $public = [Convert]::ToBase64String($rsa.ExportSubjectPublicKeyInfo()) } finally { $rsa.Dispose() }
        Import-Module (Join-Path $script:Root 'framework/runner/modules/Test.TemplateReconciliation.psm1') -DisableNameChecking
        Import-Module (Join-Path $script:Root 'framework/runner/modules/Test.SingleFlightLock.psm1') -DisableNameChecking
        $export = Join-Path $script:State export.json
        @{publicKey=$public; keyId=(Get-ConfigMirrorKeyID -Value $public)} | ConvertTo-Json | Set-Content $export
        # Another writer holds the config's write lock; the enrollment starts and
        # must wait for it before it reads anything it will write back.
        $lock = Enter-YurunaSingleFlightLock -Path ([IO.Path]::GetFullPath($script:Config) + '.lock') -WaitMilliseconds 0
        $lock.Held | Should -BeTrue
        $job = $null
        try {
            $job = Start-NativeInstallFixtureJob -ExtraArguments @('-Action', 'Enroll', '-MirrorKeyExportPath', $export, '-MirrorUrl', 'http://127.0.0.1:8765')
            # Long enough for the driver to start and reach its config work.
            Start-Sleep -Seconds 10
            $edited = (Get-Content $script:Config -Raw) -replace '(?m)^logLevel: Warning$', 'logLevel: Information'
            [IO.File]::WriteAllText($script:Config, $edited)
        } finally {
            Exit-YurunaSingleFlightLock -Lock $lock
        }
        $result = $job | Wait-Job -Timeout 120 | Receive-Job
        $job | Remove-Job -Force -ErrorAction SilentlyContinue
        $result.ExitCode | Should -Be 0 -Because $result.Output
        $current = Get-Content $script:Config -Raw | ConvertFrom-Yaml
        $current.logLevel | Should -BeExactly Information -Because 'the other writer''s change must survive the enrollment'
        $current.repositories.projectUrl | Should -BeExactly file:///operator/project
        @($current.repositories.mirror.verificationPublicKeys) | Should -Contain $public
    }

    It 'rejects a mismatched export without rewriting the selected config' {
        (Invoke-NativeInstallFixture).ExitCode | Should -Be 0
        Initialize-LifecycleModuleFixture
        $rsa = [Security.Cryptography.RSA]::Create(3072)
        try { $public = [Convert]::ToBase64String($rsa.ExportSubjectPublicKeyInfo()) } finally { $rsa.Dispose() }
        $export = Join-Path $script:State export.json
        @{publicKey=$public; keyId=('0' * 64)} | ConvertTo-Json | Set-Content $export
        $before = Get-FileHash $script:Config
        $result = Invoke-NativeInstallFixture -Action Enroll -ExtraArguments @('-MirrorKeyExportPath', $export, '-MirrorUrl', 'http://127.0.0.1:8765')
        $result.ExitCode | Should -Not -Be 0
        $result.Output | Should -Match 'fingerprint is invalid'
        (Get-FileHash $script:Config).Hash | Should -BeExactly $before.Hash
        Test-Path (Join-Path $script:State enrollment.json) | Should -BeFalse
    }
    It 'refuses to manufacture clean-stop evidence when there is no real runner' {
        (Invoke-NativeInstallFixture).ExitCode | Should -Be 0
        Initialize-LifecycleModuleFixture
        $result = Invoke-NativeInstallFixture -Action Drain -ExtraArguments @('-SnapshotPath', (Join-Path $script:State clean-state.json))
        $result.ExitCode | Should -Not -Be 0
        $result.Output | Should -Match 'live production runner'
        Test-Path (Join-Path $script:State clean-stop.json) | Should -BeFalse
        Test-Path (Join-Path $script:State clean-state.json) | Should -BeFalse
    }
}

Describe 'Frozen native install recipes' {
    It 'covers every required installer upgrade, setup, rollback and Aqua platform row exactly once' {
        $contract = Get-Content (Join-Path $script:Root 'framework/runner/fixtures/git-mirror/qualification-contract.json') -Raw | ConvertFrom-Json -AsHashtable
        $required = @($contract.rows | Where-Object { $_.id -match '^GM-UPG-|^GM-FRESH-SETUP-|^GM-ROLLBACK$|^GM-UTM-AQUA$' })
        $script:Recipes.Count | Should -Be $required.Count
        foreach ($row in $required) {
            @($script:Recipes | Where-Object { $_.id -ceq $row.id -and $_.platform -ceq $row.platform }).Count | Should -Be 1
        }
    }
    It 'moves the disposable configuration before the old runner starts on every upgrade row' {
        foreach ($recipe in $script:Recipes | Where-Object { $_.id -notlike 'GM-FRESH-SETUP-*' }) {
            $recipe.commands[0].arguments | Should -Contain 'Prepare'
            $recipe.commands[1].arguments | Should -Contain 'MoveConfiguration'
            $recipe.commands[1].arguments | Should -Contain '${TargetRoot}/test/test.config.yml'
            $recipe.commands[2].path | Should -BeExactly 'test/Start-TestRunner.ps1'
            $recipe.commands[2].arguments | Should -Contain '${TargetRoot}/config/current/test.config.yml'
            $recipe.commands[2].arguments | Should -Contain '-NoHostService'
        }
    }

    It 'uses the resident old runner and real updater before the target refresh on public main' {
        foreach ($recipe in $script:Recipes | Where-Object id -EQ GM-UPG-PUBLIC-MAIN) {
            $resident = @($recipe.commands | Where-Object { $_.ContainsKey('background') -and $_.background })
            $resident.Count | Should -Be 1
            $resident[0].source | Should -Be target
            $resident[0].stage | Should -Be setup
            $resident[0].arguments | Should -Not -Contain '-NoGitPull'
            $resident[0].frameworkOriginPath | Should -Be '${StatePath}/adoption-origin.git'
            $update = @($recipe.commands | Where-Object { $_.arguments -contains 'AdvanceOrigin' })
            $update.Count | Should -Be 1
            $wait = @($recipe.commands | Where-Object { $_.arguments -contains 'WaitAdoption' })
            $wait.Count | Should -Be 1
            [array]::IndexOf($recipe.commands, $update[0]) | Should -BeLessThan ([array]::IndexOf($recipe.commands, $wait[0]))
            @($recipe.commands | Where-Object { $_.source -ceq 'target' -and $_.path -ceq 'operate/lab/Invoke-HostRepair.ps1' -and $_.arguments -contains '-Force' }).Count | Should -Be 1
            @($recipe.observations | Where-Object kind -EQ process-replaced).Count | Should -Be 1
        }
    }
    It 'invokes signed installers and preserves stopped-runner evidence before explicit activation' {
        foreach ($recipe in $script:Recipes | Where-Object id -EQ GM-UPG-STOPPED-RUNNER) {
            @($recipe.commands | Where-Object source -EQ installer).Count | Should -Be 1
            $stopped = @($recipe.commands | Where-Object { $_.arguments -contains '-ExpectStopped' })[0]
            $start = @($recipe.commands | Where-Object path -EQ operate/lab/Start-CapturedRunner.ps1)[0]
            [array]::IndexOf($recipe.commands, $stopped) | Should -BeLessThan ([array]::IndexOf($recipe.commands, $start))
            @($recipe.observations | Where-Object { $_.property -eq 'runnerAlive' -and $_.expected -eq $false }).Count | Should -Be 1
            $drain = @($recipe.commands | Where-Object { $_.arguments -contains 'Drain' })[0]
            $verify = @($recipe.commands | Where-Object { $_.arguments -contains 'VerifyCleanStop' })[0]
            [array]::IndexOf($recipe.commands, $drain) | Should -BeLessThan ([array]::IndexOf($recipe.commands, $verify))
            @($recipe.observations | Where-Object property -EQ cleanExitPreserved).Count | Should -Be 1
        }
    }
    It 'requires real old and new installed gates and explicit re-enrollment for rollback' {
        foreach ($recipe in $script:Recipes | Where-Object id -EQ GM-ROLLBACK) {
            @($recipe.commands | Where-Object source -EQ installer).Count | Should -Be 3
            $rollback = @($recipe.commands | Where-Object { $_.arguments -contains 'OldRollback' })
            $rollback.Count | Should -Be 1
            $rollback[0].arguments | Should -Contain '${TargetRoot}/config/current/test.config.yml'
            $index = [array]::IndexOf($recipe.commands, $rollback[0])
            $recipe.commands[$index - 2].arguments | Should -Contain 'RestoreLegacyIdentity'
            $recipe.commands[$index - 1].source | Should -BeExactly 'installer'
            $recipe.commands[$index + 1].arguments | Should -Contain 'MoveConfiguration'
            @($recipe.commands | Where-Object { $_.arguments -contains 'NewRollback' }).Count | Should -Be 1
            @($recipe.commands | Where-Object { $_.arguments -contains 'Enroll' }).Count | Should -Be 2
            @($recipe.observations | Where-Object { $_.expected -is [string] -and $_.expected -ceq 'mirror-untrusted' }).Count | Should -Be 1
        }
    }
    It 'keeps incomplete native observations ineligible for qualification' {
        foreach ($recipe in $script:Recipes | Where-Object { $_.id -like 'GM-FRESH-SETUP-*' -or $_.id -eq 'GM-UPG-RECLONE-PRESERVE' }) {
            $recipe.coverage | Should -BeExactly diagnostic-only
            $recipe.remaining | Should -Not -BeNullOrEmpty
        }
    }
    It 'contains no bypassed configuration gate or clean-exit manipulation' {
        foreach ($recipe in $script:Recipes) {
            foreach ($command in $recipe.commands) {
                $command.arguments | Should -Not -Contain '-SkipPreCycleConfigCheck'
                $command.arguments | Should -Not -Contain '-SkipPreflight'
                ($command | ConvertTo-Json -Depth 6) | Should -Not -Match 'cleanExit|HandoffToken|SSH_CONNECTION'
            }
        }
    }
    It 'cleans up replacements through the same marked disposable target' {
        foreach ($recipe in $script:Recipes) {
            @($recipe.cleanupCommands).Count | Should -Be 1
            $recipe.cleanupCommands[0].arguments | Should -Contain StopFixture
            $recipe.cleanupCommands[0].arguments | Should -Contain '-DisposableTarget'
            $recipe.cleanupCommands[0].arguments | Should -Contain '${TargetRoot}'
        }
    }
}

Describe 'Qualification drivers rewrite the configuration only under its write lock' {
    It 'keeps every configuration write of <Driver> inside a Use-YurunaConfigLock block' -ForEach @(
        @{ Driver = 'framework/tools/Initialize-GitMirrorNativeInstall.ps1'; ExpectedWrites = 3 }
        @{ Driver = 'framework/tools/Invoke-GitMirrorNativeProvision.ps1'; ExpectedWrites = 3 }
    ) {
        # A read-modify-write whose read happens outside the lock can overwrite a
        # change another writer made in between with values read before it; the
        # documented writer locks only its own write.
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Root $Driver), [ref]$null, [ref]$null)
        $configWrites = @($ast.FindAll({ param($node)
                    $node -is [Management.Automation.Language.CommandAst] -and
                        $node.GetCommandName() -cin @('Set-YurunaConfigDocument', 'Restore-YurunaConfigDocument')
                }, $true))
        $configWrites.Count | Should -Be $ExpectedWrites
        foreach ($write in $configWrites) {
            $locked = $false
            for ($parent = $write.Parent; $parent; $parent = $parent.Parent) {
                if ($parent -is [Management.Automation.Language.CommandAst] -and $parent.GetCommandName() -ceq 'Use-YurunaConfigLock') { $locked = $true; break }
            }
            $locked | Should -BeTrue -Because "line $($write.Extent.StartLineNumber) of $Driver writes the configuration"
        }
    }
}
