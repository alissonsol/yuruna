<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42d688a7-5a4c-4a38-bf7b-1bde823ce93b
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna setup storage credentials nas pester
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

BeforeAll {
    $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    Import-Module (Join-Path $PSScriptRoot 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot 'Test.HostConfigSync.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.Configuration.psm1') -Global -DisableNameChecking
    Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.Common.psm1') -Global -DisableNameChecking
    Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.Globalization.psm1') -Global -DisableNameChecking
    Import-Module powershell-yaml -ErrorAction Stop
    $setupAst = Get-YurunaTestFileAst -Path (Join-Path $repoRoot 'install/Invoke-YurunaSetup.ps1')
    $folderStep = $setupAst.Find({ param($node)
        $node -is [Management.Automation.Language.CommandAst] -and
        $node.GetCommandName() -eq 'Invoke-SetupStep' -and $node.Extent.Text.Contains('Create the image, VM, log and runtime folders')
    }, $true)
    $script:SetupFolderAction = ($folderStep.CommandElements | Where-Object { $_ -is [Management.Automation.Language.ScriptBlockExpressionAst] }).ScriptBlock.GetScriptBlock()
    # The NAS functions Invoke-YurunaSetup.ps1 calls live in Test.LabStorageSetup, which a lab
    # start shares; they are defined here, beside the stand-ins below, rather than
    # imported, so the stand-ins answer their calls.
    $storageAst = Get-YurunaTestFileAst -Path (Join-Path $repoRoot 'framework/runner/modules/Test.LabStorageSetup.psm1')
    foreach ($source in @(
        @{ Ast = $storageAst; Names = @('Resolve-LabNasStorageTier', 'Set-LabNasStorageConfig', 'Initialize-LabNasCredential', 'Save-LabNasCredential', 'Invoke-LabNasStorage', 'Set-LabNasHostAlias') },
        @{ Ast = $setupAst; Names = @('Initialize-SetupElevation', 'Initialize-SetupElevationOnce', 'Write-SetupSudoNotice') })) {
        foreach ($wanted in $source.Names) {
            $name = $wanted
            $definition = $source.Ast.FindAll({ param($n)
                $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name
            }.GetNewClosure(), $true) | Select-Object -First 1
            if (-not $definition) { throw "the production source does not define $wanted" }
            . ([scriptblock]::Create($definition.Extent.Text))
        }
    }

    # Only the setup functions are real here. OS mounts, sudo, vault writes, and
    # terminal input are recording stand-ins, so the suite cannot change a host.
    function Write-SetupMessage {
        param([AllowEmptyString()][string]$Message = '')
        $script:Messages.Add($Message)
        if ($script:ReportConfigPath -and (Test-Path -LiteralPath $script:ReportConfigPath)) {
            $script:ContentsAtReport.Add([IO.File]::ReadAllText($script:ReportConfigPath))
        }
    }
    function Write-SetupDetail { param([string]$Message) $script:Messages.Add($Message) }
    function Write-SetupWarning { param([string]$Message) $script:Messages.Add($Message) }
    function Write-SetupLogLine { param([string]$Level, [string]$Message) if ($Level -eq 'INFO') { $script:Messages.Add("NOTICE $Message") } }
    function Get-YurunaSudoPrompt { param([string]$Reason) "PROMPT($Reason)" }
    function Write-SetupVerbose { param([string]$Message) $script:Messages.Add($Message) }
    function Format-YurunaOperatorMessage { param([string]$Key, [hashtable]$Arguments) $null = $Arguments; $Key }
    function Import-SetupModule { param([string]$Name) $null = $Name }
    function Get-YurunaMachineCredential { param([string]$LogicalUser) [string]$script:Stored[$LogicalUser] }
    function Get-EffectiveUser { param([string]$LogicalUser) @{ vaultKey = [string]$script:Mapped[$LogicalUser] } }
    function Set-UserVaultKey {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '', Justification = 'Recording stand-in accepts production common parameters but changes no external state.')]
        [CmdletBinding(SupportsShouldProcess)]
        param([string]$LogicalUser, [string]$VaultKey)
        $script:Mapped[$LogicalUser] = $VaultKey
    }
    function Set-Password {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '', Justification = 'Recording stand-in accepts production common parameters but changes no external state.')]
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingUsernameAndPasswordParams', '', Justification = 'Recording stand-in must match the vault API; values are synthetic test fixtures.')]
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', '', Justification = 'Recording stand-in must match the vault API; values are synthetic test fixtures.')]
        [CmdletBinding(SupportsShouldProcess)]
        param([string]$Username, [string]$NewPassword)
        $script:Saved.Add(@{ User = $Username; Value = $NewPassword })
    }
    function Read-Host {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '', Justification = 'Recording stand-in prevents real terminal input and verifies every password prompt is secure.')]
        param([string]$Prompt, [switch]$AsSecureString)
        $script:Prompts.Add(@{ Prompt = $Prompt; Secure = [bool]$AsSecureString })
        if (-not $AsSecureString) { throw 'SMB credentials must use a secure prompt' }
        if ($script:Replies.Count -eq 0) { throw 'Unexpected credential prompt' }
        $secure = [Security.SecureString]::new()
        foreach ($character in $script:Replies.Dequeue().ToCharArray()) { $secure.AppendChar($character) }
        return $secure
    }
    function Test-YurunaCanPrompt { $script:CanPrompt }
    function sudo { $script:SudoCalls.Add(($args -join ' ')); $global:LASTEXITCODE = $script:SudoExitCode }
    function Set-PoolStorageSudoers {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '', Justification = 'Recording stand-in accepts production common parameters but changes no external state.')]
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Recording stand-in must match the sudoers installer API.')]
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Tier', Justification = 'Recording stand-in accepts the tiers the production installer is given.')]
        [CmdletBinding(SupportsShouldProcess)]
        param([switch]$NonInteractive, [object[]]$Tier)
        $script:SudoersCalls.Add([bool]$NonInteractive)
        $script:SudoersResult
    }
    function Connect-YurunaPoolStorage {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '', Justification = 'Recording stand-in accepts production common parameters but changes no external state.')]
        [CmdletBinding(SupportsShouldProcess)]
        param($Config)
        $script:MountCalls.Add($Config)
        return $Config.NetworkUser -ne $script:FailUser
    }
    function Get-PoolStorageLastMountError { 'mount error(13): Permission denied' }
    function Set-YurunaHostAlias {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '', Justification = 'Recording stand-in accepts production common parameters but changes no external state.')]
        [CmdletBinding(SupportsShouldProcess)]
        [OutputType([int])]
        param([string]$RepoRoot, [string[]]$Name, [string]$IPAddress)
        $script:AliasCalls.Add([pscustomobject]@{ RepoRoot = $RepoRoot; Name = ($Name -join ','); IPAddress = $IPAddress; MountsBefore = $script:MountCalls.Count })
        return 1
    }
    function Initialize-StorageFixture {
        $script:Messages = [Collections.Generic.List[string]]::new()
        $script:ContentsAtReport = [Collections.Generic.List[string]]::new()
        $script:ReportConfigPath = ''
        $script:Stored = @{}
        $script:Mapped = @{}
        $script:Saved = [Collections.Generic.List[object]]::new()
        $script:Prompts = [Collections.Generic.List[object]]::new()
        $script:AliasCalls = [Collections.Generic.List[object]]::new()
        $script:Replies = [Collections.Generic.Queue[string]]::new()
        $script:CanPrompt = $true
        $script:Unattended = $false
        $script:SudoExitCode = 1
        $script:SudoCalls = [Collections.Generic.List[string]]::new()
        $script:SetupElevationResult = $null
        $script:SetupElevationAsked = $false
        $script:SudoersCalls = [Collections.Generic.List[bool]]::new()
        $script:SudoersResult = @{ Action = 'installed'; Message = 'fixture installed' }
        $script:MountCalls = [Collections.Generic.List[object]]::new()
        $script:FailUser = ''
        $script:Tier = @(
            [pscustomobject]@{ Kind = 'pool'; ConfigPrefix = 'poolStorage'; NetworkPath = '//nas-pool/work/pool'; NetworkUser = 'pool-user'; LocalPath = '/custom/pool' },
            [pscustomobject]@{ Kind = 'stash'; ConfigPrefix = 'stashStorage'; NetworkPath = '//nas-stash/work/stash'; NetworkUser = 'stash-user'; LocalPath = '/custom/stash' }
        )
        $script:Config = [ordered]@{ networkStorage = [ordered]@{
            poolStorageNetworkPath = '//nas-pool/work/pool'; poolStorageSmbAccount = 'pool-user'; poolStorageMountPoint = '/custom/pool'
            stashStorageNetworkPath = '//nas-stash/work/stash'; stashStorageSmbAccount = 'stash-user'; stashStorageMountPoint = '/custom/stash'
            moveLogsToPoolStorage = $false
        }; repositories = @{ projectUrl = 'file:///operator/project' } }
    }
    # Another process holds the config's write lock, keeps the bytes it read,
    # and writes them back with one edit before releasing. A writer that does
    # not wait for the lock loses its own change to that write.
    $script:LockModule = Join-Path $PSScriptRoot 'Test.SingleFlightLock.psm1'
    function Start-ConfigLockHolderJob {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseUsingScopeModifierInNewRunspaces', '',
            Justification = 'The arguments arrive through -ArgumentList into the job param() block; the analyzer does not follow that path.')]
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Test fixture: starts a disposable lock holder against a TestDrive path.')]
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

Describe 'Setup host runtime folders' {
    It 'creates only the framework directories used by <HostPlatform>' -ForEach @(
        @{ HostPlatform = 'host.ubuntu.kvm'; Expected = @('checkout/data/image', 'checkout/data/vms') }
        @{ HostPlatform = 'host.macos.utm'; Expected = @('home/.yuruna/image', 'home/.yuruna/guest.nosync') }
        @{ HostPlatform = 'host.windows.hyper-v'; Expected = @() }
    ) {
        $fixture = Join-Path $TestDrive $HostPlatform
        $RepoRoot = Join-Path $fixture 'checkout'
        $fixtureHome = Join-Path $fixture 'home'
        $originalHome = $HOME
        $savedEnvironment = Save-YurunaTestEnvironment -Name @('HOME', 'USERPROFILE')
        try {
            Set-Variable -Name HOME -Value $fixtureHome -Scope Local -Force
            $env:HOME = $fixtureHome
            $env:USERPROFILE = $fixtureHome
            & $script:SetupFolderAction
        } finally {
            Set-Variable -Name HOME -Value $originalHome -Scope Local -Force
            Restore-YurunaTestEnvironment -Saved $savedEnvironment
        }
        Test-Path -LiteralPath (Join-Path $RepoRoot 'data/log') -PathType Container | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $RepoRoot 'data/runtime') -PathType Container | Should -BeTrue
        foreach ($relative in $Expected) { Test-Path -LiteralPath (Join-Path $fixture $relative) -PathType Container | Should -BeTrue }
        Test-Path -LiteralPath (Join-Path $fixtureHome 'yuruna') | Should -BeFalse
        if ($HostPlatform -eq 'host.windows.hyper-v') { Test-Path -LiteralPath (Join-Path $fixtureHome '.yuruna') | Should -BeFalse }
    }
}

Describe 'NAS storage coordinates' {
    BeforeEach { Initialize-StorageFixture }
    It 'keeps existing pool and stash coordinates when no replacement was supplied' {
        $tier = @(Resolve-LabNasStorageTier -Config $script:Config -HostPlatform 'host.ubuntu.kvm')
        foreach ($i in 0..1) {
            Assert-Equal $script:Tier[$i].NetworkPath $tier[$i].NetworkPath
            Assert-Equal $script:Tier[$i].NetworkUser $tier[$i].NetworkUser
            Assert-Equal $script:Tier[$i].LocalPath $tier[$i].LocalPath
        }
    }
    It 'applies selected replacements while preserving custom local mount points' {
        $tier = @(Resolve-LabNasStorageTier -Config $script:Config -HostPlatform 'host.ubuntu.kvm' `
            -NetworkPath '//replacement/pool' -NetworkUser 'replacement-pool' `
            -StashNetworkPath '//replacement/stash' -StashNetworkUser 'replacement-stash')
        Assert-Equal '//replacement/pool' $tier[0].NetworkPath
        Assert-Equal 'replacement-pool' $tier[0].NetworkUser
        Assert-Equal '//replacement/stash' $tier[1].NetworkPath
        Assert-Equal 'replacement-stash' $tier[1].NetworkUser
        Assert-Equal '/custom/pool' $tier[0].LocalPath
        Assert-Equal '/custom/stash' $tier[1].LocalPath
        Assert-Equal 'file:///operator/project' $script:Config.repositories.projectUrl
    }
    It 'fills blank mount points using the host platform conventions' {
        $script:Config.networkStorage.poolStorageMountPoint = ''
        $script:Config.networkStorage.stashStorageMountPoint = ''
        foreach ($platform in @('host.ubuntu.kvm', 'host.macos.utm', 'host.windows.hyper-v')) {
            $tier = @(Resolve-LabNasStorageTier -Config $script:Config -HostPlatform $platform)
            Assert-Equal (Get-ConfigSyncLocalPathDefault -HostPlatform $platform -Tier pool -ServerName nas-pool) $tier[0].LocalPath
            Assert-Equal (Get-ConfigSyncLocalPathDefault -HostPlatform $platform -Tier stash -ServerName nas-stash) $tier[1].LocalPath
        }
    }
    It 'gives two shares on the same NAS distinct conventional mount points' {
        $script:Config.networkStorage.poolStorageNetworkPath = '//nas/pool'
        $script:Config.networkStorage.stashStorageNetworkPath = '//nas/stash'
        $script:Config.networkStorage.poolStorageMountPoint = ''
        $script:Config.networkStorage.stashStorageMountPoint = ''
        $tier = @(Resolve-LabNasStorageTier -Config $script:Config -HostPlatform 'host.ubuntu.kvm')
        Assert-Equal '/mnt/ypool-nas' $tier[0].LocalPath
        Assert-Equal '/mnt/ystash-nas' $tier[1].LocalPath
    }
    It 'keeps a configured mount point while moving only a colliding default' {
        $script:Config.networkStorage.poolStorageNetworkPath = '//nas/pool'
        $script:Config.networkStorage.stashStorageNetworkPath = '//nas/stash'
        $script:Config.networkStorage.poolStorageMountPoint = '/mnt/nas'
        $script:Config.networkStorage.stashStorageMountPoint = ''
        $tier = @(Resolve-LabNasStorageTier -Config $script:Config -HostPlatform 'host.ubuntu.kvm')
        Assert-Equal '/mnt/nas' $tier[0].LocalPath
        Assert-Equal '/mnt/ystash-nas' $tier[1].LocalPath
    }
    It 'refuses configured mount collisions without replacing either operator value' {
        $script:Config.networkStorage.stashStorageMountPoint = '/custom/pool'
        Assert-Throw { Resolve-LabNasStorageTier -Config $script:Config -HostPlatform 'host.ubuntu.kvm' } 'poolStorageMountPoint.*stashStorageMountPoint'
        Assert-Equal '/custom/pool' $script:Config.networkStorage.stashStorageMountPoint
    }
    It 'preserves operator values on disk when applying the resolved existing settings' {
        $path = Join-Path $TestDrive 'preserve.yml'
        $original = ConvertTo-Yaml $script:Config
        [IO.File]::WriteAllText($path, $original)
        $tier = @(Resolve-LabNasStorageTier -Config $script:Config -HostPlatform 'host.ubuntu.kvm')
        $null = Set-LabNasStorageConfig -ConfigPath $path -RepoRoot $TestDrive -Tier $tier -Report ${function:Write-SetupMessage}
        Assert-Equal $original ([IO.File]::ReadAllText($path))
        Assert-False (Test-Path -LiteralPath "$path.previous") 'no previous version or rewrite for an unchanged file'
    }
    It 'reports replacements before writing and preserves comments and unrelated configuration' {
        $path = Join-Path $TestDrive 'replace.yml'
        $original = "# Operator configuration`n" + (ConvertTo-Yaml $script:Config)
        [IO.File]::WriteAllText($path, $original)
        $script:ReportConfigPath = $path
        $tier = @(Resolve-LabNasStorageTier -Config $script:Config -HostPlatform 'host.ubuntu.kvm' -NetworkPath '//new/pool' -StashNetworkPath '//new/stash')
        $null = Set-LabNasStorageConfig -ConfigPath $path -RepoRoot $TestDrive -Tier $tier -Report ${function:Write-SetupMessage}
        $actual = [IO.File]::ReadAllText($path)
        $doc = ConvertFrom-Yaml $actual
        Assert-Equal '//new/pool' $doc.networkStorage.poolStorageNetworkPath
        Assert-Equal '//new/stash' $doc.networkStorage.stashStorageNetworkPath
        Assert-Equal 'file:///operator/project' $doc.repositories.projectUrl
        Assert-False $doc.networkStorage.moveLogsToPoolStorage 'the storage repair does not change the archival mode'
        Assert-True ($actual.StartsWith('# Operator configuration')) 'operator comments survive'
        Assert-True (($script:Messages -join "`n") -like '*poolStorageNetworkPath: //nas-pool/work/pool -> //new/pool*')
        Assert-True (($script:Messages -join "`n") -like '*stashStorageNetworkPath: //nas-stash/work/stash -> //new/stash*')
        Assert-True ($script:ContentsAtReport.Count -ge 2) 'both replacements are reported before writing'
        foreach ($seen in $script:ContentsAtReport) { Assert-Equal $original $seen 'the report precedes the disk change' }
        $versions = @(Get-ChildItem -LiteralPath "$path.previous" -Filter '*-setup-storage.yml' -File)
        Assert-Equal 1 $versions.Count
        Assert-Equal $original ([IO.File]::ReadAllText($versions[0].FullName))
        Assert-False (Test-Path -LiteralPath "$path.setup-storage.backup")
    }
    It 'reports a value it replaces and keeps the blanks it fills off the console, when the caller names no reporter' {
        $path = Join-Path $TestDrive 'lab-fill.yml'
        foreach ($key in 'poolStorageNetworkPath', 'poolStorageSmbAccount', 'poolStorageMountPoint') { $script:Config.networkStorage[$key] = '' }
        $script:Config.networkStorage.stashStorageNetworkPath = '//old/stash'
        [IO.File]::WriteAllText($path, (ConvertTo-Yaml $script:Config))
        $record = @(Set-LabNasStorageConfig -ConfigPath $path -RepoRoot $TestDrive -Tier $script:Tier -Confirm:$false -Verbose 4>&1 6>&1)
        $shown = @($record | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData })
        $detail = @($record | Where-Object { $_ -is [Management.Automation.VerboseRecord] } | ForEach-Object Message | Where-Object { $_ -like 'networkStorage.*' })
        Assert-StringEqual -Expected "networkStorage.stashStorageNetworkPath: //old/stash -> //nas-stash/work/stash|Previous storage configuration is recoverable in $path.previous" -Actual ($shown -join '|')
        Assert-StringEqual -Expected 'networkStorage.poolStorageNetworkPath: (blank) -> //nas-pool/work/pool|networkStorage.poolStorageSmbAccount: (blank) -> pool-user|networkStorage.poolStorageMountPoint: (blank) -> /custom/pool' -Actual ($detail -join '|')
        Assert-Equal '//nas-pool/work/pool' (ConvertFrom-Yaml ([IO.File]::ReadAllText($path))).networkStorage.poolStorageNetworkPath
    }
    It 'shows nothing for a configuration it only fills, when the caller names no reporter' {
        $path = Join-Path $TestDrive 'lab-new.yml'
        [IO.File]::WriteAllText($path, "repositories:`n  projectUrl: file:///operator/project`n")
        $record = @(Set-LabNasStorageConfig -ConfigPath $path -RepoRoot $TestDrive -Tier $script:Tier -Confirm:$false 6>&1)
        Assert-Equal 0 @($record | Where-Object { $_ -is [Management.Automation.InformationRecord] }).Count
        Assert-Equal '//nas-stash/work/stash' (ConvertFrom-Yaml ([IO.File]::ReadAllText($path))).networkStorage.stashStorageNetworkPath
    }
    It 'reports every value it fills or replaces, and the backup, to a caller that names only -Report' {
        $path = Join-Path $TestDrive 'setup-fill.yml'
        $script:Config.networkStorage.poolStorageNetworkPath = ''
        $script:Config.networkStorage.stashStorageNetworkPath = '//old/stash'
        [IO.File]::WriteAllText($path, (ConvertTo-Yaml $script:Config))
        $null = Set-LabNasStorageConfig -ConfigPath $path -RepoRoot $TestDrive -Tier $script:Tier -Report ${function:Write-SetupMessage} -Confirm:$false
        Assert-StringEqual -Expected "networkStorage.poolStorageNetworkPath: (blank) -> //nas-pool/work/pool|networkStorage.stashStorageNetworkPath: //old/stash -> //nas-stash/work/stash|Previous storage configuration is recoverable in $path.previous" -Actual ($script:Messages -join '|')
    }
    It 'does not write or create backups in a preview' {
        $path = Join-Path $TestDrive 'preview.yml'
        $original = ConvertTo-Yaml $script:Config
        [IO.File]::WriteAllText($path, $original)
        $script:Tier[0].NetworkPath = '//new/pool'
        $null = Set-LabNasStorageConfig -ConfigPath $path -RepoRoot $TestDrive -Tier $script:Tier -Report ${function:Write-SetupMessage} -WhatIf
        Assert-Equal $original ([IO.File]::ReadAllText($path))
        Assert-False (Test-Path -LiteralPath "$path.previous")
    }
    It 'applies the coordinates to the file as another process left it while waiting for the config lock, and journals what it replaces' {
        $path = Join-Path $TestDrive 'locked.yml'
        [IO.File]::WriteAllText($path, (ConvertTo-Yaml $script:Config))
        $ready = Join-Path $TestDrive 'locked.ready'
        $job = Start-ConfigLockHolderJob -ConfigPath $path -ReadyPath $ready -Find 'file:///operator/project' -Replace 'file:///operator/edited' -HoldSeconds 4
        try {
            Wait-ConfigLockHolderReady -Job $job -ReadyPath $ready
            $tier = @(Resolve-LabNasStorageTier -Config $script:Config -HostPlatform 'host.ubuntu.kvm' -NetworkPath '//new/pool')
            $watch = [Diagnostics.Stopwatch]::StartNew()
            $null = Set-LabNasStorageConfig -ConfigPath $path -RepoRoot $TestDrive -Tier $tier -Report ${function:Write-SetupMessage}
            $watch.Stop()
            $edited = [string]($job | Wait-Job -Timeout 60 | Receive-Job)
        } finally { $job | Remove-Job -Force -ErrorAction SilentlyContinue }
        Assert-True ($watch.Elapsed.TotalSeconds -ge 3) "the writer waited for the lock holder (took $($watch.Elapsed.TotalSeconds) s)"
        $doc = ConvertFrom-Yaml ([IO.File]::ReadAllText($path))
        Assert-Equal '//new/pool' $doc.networkStorage.poolStorageNetworkPath 'this writer''s change landed'
        Assert-Equal 'file:///operator/edited' $doc.repositories.projectUrl 'the other process''s edit survives'
        $entries = @(Get-ChildItem -LiteralPath "$path.previous" -Filter '*-setup-storage.yml' -File -ErrorAction SilentlyContinue)
        Assert-Equal 1 $entries.Count 'one previous version under the writer''s name'
        Assert-Equal $edited ([IO.File]::ReadAllText($entries[0].FullName)) 'the entry holds the bytes read after the holder released the lock'
    }
}

Describe 'NAS credentials before unattended work' {
    BeforeEach { Initialize-StorageFixture }
    It 'securely requests and stores the two distinct account passwords under their mapped keys' {
        $script:Mapped = @{ 'pool-user' = 'corporate.pool'; 'stash-user' = 'smb.stash-user' }
        $script:Replies.Enqueue('fixture-pool-password')
        $script:Replies.Enqueue('fixture-stash-password')
        Initialize-LabNasCredential -Tier $script:Tier -Report ${function:Write-SetupMessage} -Detail ${function:Write-SetupDetail} -Unattended $false
        Assert-Equal 2 $script:Prompts.Count
        Assert-True (@($script:Prompts | Where-Object { -not $_.Secure }).Count -eq 0)
        Assert-Equal 'corporate.pool' $script:Saved[0].User
        Assert-Equal 'smb.stash-user' $script:Saved[1].User
        Assert-Equal 'fixture-pool-password' $script:Saved[0].Value
        Assert-Equal 'fixture-stash-password' $script:Saved[1].Value
        Assert-False (($script:Messages -join "`n") -match 'fixture-(pool|stash)-password') 'passwords never reach reports'
    }
    It 'accepts Enter to keep existing credentials without rewriting the vault' {
        $script:Stored = @{ 'pool-user' = 'fixture-old-pool'; 'stash-user' = 'fixture-old-stash' }
        $script:Replies.Enqueue(''); $script:Replies.Enqueue('')
        Initialize-LabNasCredential -Tier $script:Tier -Report ${function:Write-SetupMessage} -Detail ${function:Write-SetupDetail} -Unattended $false
        Assert-Equal 2 $script:Prompts.Count
        Assert-Equal 0 $script:Saved.Count
    }
    It 'allows an operator to replace a stale stored password without changing its direct key' {
        $script:Stored = @{ 'pool-user' = 'fixture-old-pool'; 'stash-user' = 'fixture-old-stash' }
        $script:Replies.Enqueue('fixture-new-pool'); $script:Replies.Enqueue('')
        Initialize-LabNasCredential -Tier $script:Tier -Report ${function:Write-SetupMessage} -Detail ${function:Write-SetupDetail} -Unattended $false
        Assert-Equal 1 $script:Saved.Count
        Assert-Equal 'pool-user' $script:Saved[0].User
        Assert-Equal 'fixture-new-pool' $script:Saved[0].Value
    }
    It 'requests a shared account only once' {
        $script:Tier[1].NetworkUser = 'pool-user'
        $script:Replies.Enqueue('fixture-shared-password')
        Initialize-LabNasCredential -Tier $script:Tier -Report ${function:Write-SetupMessage} -Detail ${function:Write-SetupDetail} -Unattended $false
        Assert-Equal 1 $script:Prompts.Count
        Assert-Equal 1 $script:Saved.Count
    }
    It 'uses stored credentials unattended without prompts or vault writes' {
        $script:Stored = @{ 'pool-user' = 'fixture-old-pool'; 'stash-user' = 'fixture-old-stash' }
        $script:CanPrompt = $false
        Initialize-LabNasCredential -Tier $script:Tier -Report ${function:Write-SetupMessage} -Detail ${function:Write-SetupDetail} -Unattended $true
        Assert-Equal 0 $script:Prompts.Count
        Assert-Equal 0 $script:Saved.Count
    }
    It 'refuses a missing unattended credential without generating or storing a random password' {
        $script:CanPrompt = $false
        Assert-Throw { Initialize-LabNasCredential -Tier $script:Tier -Report ${function:Write-SetupMessage} -Detail ${function:Write-SetupDetail} -Unattended $true } 'pool-user'
        Assert-Equal 0 $script:Prompts.Count
        Assert-Equal 0 $script:Saved.Count
    }
    It 'does not prompt in a captured run without an answer file' {
        $script:CanPrompt = $false
        Assert-Throw { Initialize-LabNasCredential -Tier $script:Tier -Report ${function:Write-SetupMessage} -Detail ${function:Write-SetupDetail} -Unattended $false } 'pool-user'
        Assert-Equal 0 $script:Prompts.Count
    }
    It 'reports a password it replaces and keeps one stored where none was off the console, when the caller names no reporter' {
        $script:Stored = @{ 'stash-user' = 'fixture-old-stash' }
        $secure = { param([string]$Text) $value = [Security.SecureString]::new(); foreach ($character in $Text.ToCharArray()) { $value.AppendChar($character) }; $value }
        $record = @(
            Save-LabNasCredential -User 'pool-user' -Password (& $secure 'fixture-new-pool') -Confirm:$false -Verbose 4>&1 6>&1
            Save-LabNasCredential -User 'stash-user' -Password (& $secure 'fixture-new-stash') -Confirm:$false -Verbose 4>&1 6>&1
        )
        $shown = @($record | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData })
        $detail = @($record | Where-Object { $_ -is [Management.Automation.VerboseRecord] } | ForEach-Object Message | Where-Object { $_ -like 'NAS credential*' })
        Assert-StringEqual -Expected "NAS credential 'pool-user': (no stored credential) -> (operator-supplied credential); the vault retains the previous password." -Actual ($detail -join '|')
        Assert-StringEqual -Expected ("NAS credential for 'pool-user' stored in the host vault.|" +
            "NAS credential 'stash-user': (stored credential) -> (operator-supplied credential); the vault retains the previous password.|" +
            "NAS credential for 'stash-user' stored in the host vault.") -Actual ($shown -join '|')
        Assert-Equal 2 $script:Saved.Count
        Assert-False ((($shown + $detail) -join "`n") -match 'fixture-new') 'passwords never reach reports'
    }
    It 'does not prompt or write credentials in a preview' {
        Initialize-LabNasCredential -Tier $script:Tier -Report ${function:Write-SetupMessage} -Detail ${function:Write-SetupDetail} -WhatIf
        Assert-Equal 0 $script:Prompts.Count
        Assert-Equal 0 $script:Saved.Count
    }
}

Describe 'both NAS mounts and their failures' {
    BeforeEach { Initialize-StorageFixture }
    It 'mounts the resolved pool and stash shares' {
        Invoke-LabNasStorage -Tier $script:Tier -Detail ${function:Write-SetupDetail}
        Assert-Equal 2 $script:MountCalls.Count
        Assert-Equal '//nas-pool/work/pool' $script:MountCalls[0].NetworkPath
        Assert-Equal '//nas-stash/work/stash' $script:MountCalls[1].NetworkPath
    }
    It 'reports the stash path and actual mount error when the second tier fails' {
        $script:FailUser = 'stash-user'
        Assert-Throw { Invoke-LabNasStorage -Tier $script:Tier -Detail ${function:Write-SetupDetail} } 'stash.*//nas-stash/work/stash.*Permission denied'
        Assert-Equal 2 $script:MountCalls.Count
    }
    It 'stops before mounting when Linux cannot install its noninteractive sudoers rule' -Skip:(-not $IsLinux) {
        $script:SudoersResult = @{ Action = 'skipped'; Message = 'sudo is not authorized; run sudo -v' }
        Assert-Throw { Invoke-LabNasStorage -Tier $script:Tier -Detail ${function:Write-SetupDetail} } 'sudo is not authorized'
        Assert-Equal 0 $script:MountCalls.Count
    }
    It 'applies selected answers on disk and maps an unresolved NAS name before the actual NAS step mounts both shares' {
        $ConfigPath = Join-Path $TestDrive 'wired.yml'
        [IO.File]::WriteAllText($ConfigPath, (ConvertTo-Yaml $script:Config))
        $TestRoot = Join-Path $TestDrive 'framework/runner'
        $RepoRoot = Join-Path $TestDrive 'repo'
        $storageKind = 'nas'; $projectUrl = ''; $nasCredentialError = ''; $nasAddressError = ''
        $nasAddresses = [ordered]@{ selected = '192.0.2.25' }
        $nasStorageTiers = @(Resolve-LabNasStorageTier -Config $script:Config -HostPlatform 'host.ubuntu.kvm' `
            -NetworkPath '//selected/pool' -StashNetworkPath '//selected/stash')
        # The extracted production actions consume these through dynamic scope.
        $null = $TestRoot, $RepoRoot, $storageKind, $projectUrl, $nasCredentialError, $nasAddressError, $nasAddresses, $nasStorageTiers
        foreach ($namePart in @('Create or refresh test.config.yml', 'Mount the NAS share')) {
            $part = $namePart
            $call = $setupAst.FindAll({ param($n)
                $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-SetupStep' -and
                $n.Extent.Text.Contains($part)
            }.GetNewClosure(), $true) | Select-Object -First 1
            if ($namePart.StartsWith('Create')) {
                $guard = $call.CommandElements | Where-Object { $_ -is [Management.Automation.Language.ScriptBlockExpressionAst] } | Select-Object -First 1
                Assert-False (& ([scriptblock]::Create($guard.ScriptBlock.Extent.Text.TrimStart('{').TrimEnd('}')))) 'NAS repairs are not skipped when the project URL is unchanged'
            }
            $action = $call.CommandElements | Where-Object { $_ -is [Management.Automation.Language.ScriptBlockExpressionAst] } | Select-Object -Last 1
            & ([scriptblock]::Create($action.ScriptBlock.Extent.Text.TrimStart('{').TrimEnd('}')))
        }
        $disk = ConvertFrom-Yaml ([IO.File]::ReadAllText($ConfigPath))
        Assert-Equal '//selected/pool' $disk.networkStorage.poolStorageNetworkPath
        Assert-Equal '//selected/stash' $disk.networkStorage.stashStorageNetworkPath
        Assert-Equal 2 $script:MountCalls.Count
        Assert-Equal $disk.networkStorage.poolStorageNetworkPath $script:MountCalls[0].NetworkPath
        Assert-Equal $disk.networkStorage.stashStorageNetworkPath $script:MountCalls[1].NetworkPath
        Assert-Equal 1 $script:AliasCalls.Count
        Assert-Equal 'selected' $script:AliasCalls[0].Name
        Assert-Equal '192.0.2.25' $script:AliasCalls[0].IPAddress
        Assert-Equal $RepoRoot $script:AliasCalls[0].RepoRoot
        Assert-Equal 0 $script:AliasCalls[0].MountsBefore 'the alias is written before either share is mounted'
        Assert-True ($script:Messages -contains 'hosts file selected: (does not resolve) -> 192.0.2.25') 'the entry is reported as previous -> new'
    }
    It 'reports an unresolved NAS name the run could not ask about instead of mounting' {
        $TestRoot = Join-Path $TestDrive 'framework/runner'
        $nasCredentialError = ''; $nasAddressError = "the pool share server 'selected' does not resolve on this machine"
        $nasAddresses = [ordered]@{}
        $nasStorageTiers = @(Resolve-LabNasStorageTier -Config $script:Config -HostPlatform 'host.ubuntu.kvm' -NetworkPath '//selected/pool')
        $null = $TestRoot, $nasCredentialError, $nasAddressError, $nasAddresses, $nasStorageTiers
        $call = $setupAst.FindAll({ param($n)
            $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-SetupStep' -and $n.Extent.Text.Contains('Mount the NAS share')
        }, $true) | Select-Object -First 1
        $action = $call.CommandElements | Where-Object { $_ -is [Management.Automation.Language.ScriptBlockExpressionAst] } | Select-Object -Last 1
        Assert-Throw { & ([scriptblock]::Create($action.ScriptBlock.Extent.Text.TrimStart('{').TrimEnd('}'))) } "'selected' does not resolve"
        Assert-Equal 0 $script:MountCalls.Count
        Assert-Equal 0 $script:AliasCalls.Count
    }
}

Describe 'setup sudo authorization' {
    BeforeEach { Initialize-StorageFixture }
    It 'does not request a native password when the terminal cannot prompt' -Skip:$IsWindows {
        $script:CanPrompt = $false
        $null = Initialize-SetupElevation
        Assert-Equal 1 $script:SudoCalls.Count
        Assert-Equal '-n -v' $script:SudoCalls[0]
    }
    It 'requests sudo directly once when an interactive authorization is needed' -Skip:$IsWindows {
        $null = Initialize-SetupElevation
        Assert-Equal 2 $script:SudoCalls.Count
        Assert-Equal '-n -v' $script:SudoCalls[0]
        Assert-Equal '-p PROMPT(make the setup changes shown above) -v' $script:SudoCalls[1]
    }
    It 'announces the ask in the notice color with every reason, before sudo prompts' -Skip:$IsWindows {
        $screen = @(Initialize-SetupElevation -Reason @('first reason', 'second reason') 6>&1)
        $text = ($screen | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { $_.MessageData.Message }) -join "`n"
        Assert-True ($text -match '(?s)This script needs sudo for:.*\* first reason.*\* second reason.*You will be prompted') $text
        Assert-True ($text.Contains('sudo will show the password prompt. The terminal does not show your password.')) $text
        $notice = @($script:Messages | Where-Object { $_ -like 'NOTICE *' })
        Assert-True ($notice -contains 'NOTICE   * first reason') ($script:Messages -join ' | ')
        Assert-True ($notice -contains 'NOTICE   * second reason') ($script:Messages -join ' | ')
        Assert-True ($notice -contains 'NOTICE automation.operator_6300fb1f8affd460') 'with no questions left, the notice says so'
    }
    It 'asks once per run and says nothing about the terminal being authorized after its own ask' -Skip:$IsWindows {
        $script:SudoExitCode = 0
        Assert-True (Initialize-SetupElevation -Reason @('early') -QuestionsFollow)
        $script:Messages.Clear()
        Assert-True (Initialize-SetupElevation -Reason @('late'))
        Assert-Equal 1 $script:SudoCalls.Count 'the second call reuses the first answer'
        Assert-Equal 0 @($script:Messages | Where-Object { $_ -match 'already authorized' }).Count ($script:Messages -join ' | ')
    }
    It 'keeps the questions-done line until the questions are done' -Skip:$IsWindows {
        $script:SudoCalls.Clear()
        function sudo { $script:SudoCalls.Add(($args -join ' ')); $global:LASTEXITCODE = if ($script:SudoCalls.Count -eq 1) { 1 } else { 0 } }
        Assert-True (Initialize-SetupElevation -Reason @('early') -QuestionsFollow)
        Assert-Equal 0 @($script:Messages | Where-Object { $_ -match '6300fb1f8affd460' }).Count 'questions still follow the early ask'
        $script:Messages.Clear()
        Assert-True (Initialize-SetupElevation -Reason @('late'))
        Assert-Equal 2 $script:SudoCalls.Count 'one probe and one prompt in the whole run'
        Assert-Equal 1 @($script:Messages | Where-Object { $_ -match '6300fb1f8affd460' }).Count ($script:Messages -join ' | ')
    }
    It 'reuses an already authorized terminal without another password prompt' -Skip:$IsWindows {
        $script:SudoExitCode = 0
        Assert-True (Initialize-SetupElevation)
        Assert-Equal 1 $script:SudoCalls.Count
    }
}
