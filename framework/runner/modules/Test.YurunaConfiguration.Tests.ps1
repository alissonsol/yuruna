<#PSScriptInfo
.VERSION 2026.12.18
.GUID 424af90f-0493-4e12-badc-35ef158c7076
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test configuration provider revision history pester
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
.ICONURI
.EXTERNALMODULEDEPENDENCIES powershell-yaml Pester
.REQUIREDSCRIPTS
.EXTERNALSCRIPTDEPENDENCIES
.RELEASENOTES
.PRIVATEDATA
#>

#requires -version 7

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'Test.Assert.psm1') -DisableNameChecking -ErrorAction Stop
    Import-Module powershell-yaml -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Configuration.psm1') -DisableNameChecking -ErrorAction Stop
    $script:SavedConfigPath = Save-YurunaTestEnvironment -Name 'YURUNA_CONFIG_PATH'
    [Environment]::SetEnvironmentVariable('YURUNA_CONFIG_PATH', $null, 'Process')
}

AfterAll {
    Restore-YurunaTestEnvironment -Saved $script:SavedConfigPath
}

Describe 'Configuration provider contract for <ProviderName>' -ForEach @(
    @{ ProviderName = 'yaml-file'; DocumentId = 'setup-answers:provider-sample'; Family = 'setup-answers' }
    @{ ProviderName = 'json-file'; DocumentId = 'gcp-access-key'; Family = 'gcp-access-key' }
    @{ ProviderName = 'memory'; DocumentId = 'setup-answers:provider-sample'; Family = 'setup-answers' }
) {
    It 'preserves text and versions and rejects stale writes and removals' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $root
        Set-YurunaConfigRoot $root
        InModuleScope Yuruna.Configuration -Parameters @{
            FixtureRoot = $root; ProviderName = $ProviderName; DocumentId = $DocumentID; Family = $Family
        } {
            param($FixtureRoot, $ProviderName, $DocumentID, $Family)
            $location = Resolve-YurunaConfigLocation -ID $DocumentID -RepoRoot $FixtureRoot
            if ($ProviderName -eq 'memory') {
                $script:FixtureProviderDocuments = @{}
                $script:FixtureProviderHistory = @{}
                $script:YurunaConfigProviders['memory'] = @{
                    Read = {
                        param($location, $arguments)
                        if (-not $script:FixtureProviderDocuments.ContainsKey($location.Id)) {
                            return [pscustomobject]@{ Exists = $false; Content = $null; Text = $null; Revision = 'absent' }
                        }
                        $stored = $script:FixtureProviderDocuments[$location.Id]
                        $content = if (-not $arguments.SkipParse) {
                            ConvertFrom-Yaml -Yaml $stored.Text -Ordered -ErrorAction Stop
                        }
                        return [pscustomobject]@{
                            Exists = $true; Content = $content; Text = $stored.Text; Revision = $stored.Revision; Bytes = $stored.Bytes
                        }
                    }
                    Write = {
                        param($location, $arguments)
                        $previous = $script:FixtureProviderDocuments[$location.Id]
                        $revision = if ($null -eq $previous) { 'absent' } else { $previous.Revision }
                        if ($revision -cne $arguments.ExpectedRevision) { throw 'config-revision-conflict: current document changed' }
                        $nextRevision = [guid]::NewGuid().ToString('N')
                        $script:FixtureProviderDocuments[$location.Id] = [pscustomobject]@{
                            Text = $arguments.Text
                            Revision = $nextRevision
                            Bytes = [Text.Encoding]::UTF8.GetBytes($arguments.Text)
                        }
                        return $nextRevision
                    }
                    Remove = {
                        param($location, $arguments)
                        if ($script:FixtureProviderDocuments[$location.Id].Revision -cne $arguments.ExpectedRevision) {
                            throw 'config-revision-conflict: current document changed'
                        }
                        $script:FixtureProviderDocuments.Remove($location.Id)
                    }
                    Exists = {
                        param($location)
                        return $script:FixtureProviderDocuments.ContainsKey($location.Id)
                    }
                    List = {
                        param($location, $arguments)
                        $family = if ($arguments.Family) { $arguments.Family } else { $location.Family }
                        return $script:FixtureProviderDocuments.Keys | Where-Object { $_ -like "${family}:*" }
                    }
                    SavePrevious = {
                        param($location, $arguments)
                        if (-not $script:FixtureProviderHistory.ContainsKey($location.Id)) {
                            $script:FixtureProviderHistory[$location.Id] = @{}
                        }
                        $script:FixtureProviderHistory[$location.Id][$arguments.Version] = $arguments.Snapshot
                        return $arguments.Version
                    }
                    ListPrevious = {
                        param($location)
                        foreach ($name in $script:FixtureProviderHistory[$location.Id].Keys) {
                            [pscustomobject]@{ Name = $name; Path = $name; LastWriteTimeUtc = [datetime]::UtcNow }
                        }
                    }
                    ReadPrevious = {
                        param($location, $arguments)
                        return $script:FixtureProviderHistory[$location.Id][$arguments.Version]
                    }
                }
                $location.Provider = 'memory'
            }
            try {
                $location.Provider | Should -BeExactly $ProviderName
                if ($ProviderName -eq 'json-file') {
                    $text = "{`r`n  `"projectUrl`": `"file:///operator/project`"`r`n}`r`n"
                } else {
                    $text = "projectUrl: file:///operator/project`r`n# Obsolete keys`r`n# retiredKey: kept in comment`r`n"
                }
                $next = $text.Replace('file:///operator/project', 'file:///operator/replacement')
                $version = "20000101T000000000Z-contract$($location.HistoryExtension)"

                $absent = Invoke-YurunaConfigProvider -Location $location -Operation Read
                $absent.Exists | Should -BeFalse
                $absent.Revision | Should -BeExactly 'absent'
                (Invoke-YurunaConfigProvider -Location $location -Operation Exists) | Should -BeFalse
                @(Invoke-YurunaConfigProvider -Location $location -Operation List -Arguments @{ Family = $Family }).Count | Should -Be 0

                if ($ProviderName -ne 'memory') {
                    $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $location.Path))
                }
                $revision = Invoke-YurunaConfigProvider -Location $location -Operation Write -Arguments @{
                    Text = $text; ExpectedRevision = 'absent'; Writer = 'contract'
                }
                $revision | Should -Not -BeNullOrEmpty
                $record = Invoke-YurunaConfigProvider -Location $location -Operation Read
                $record.Exists | Should -BeTrue
                $record.Text | Should -BeExactly $text
                $record.Content.projectUrl | Should -BeExactly 'file:///operator/project'
                $record.Revision | Should -BeExactly $revision
                (Invoke-YurunaConfigProvider -Location $location -Operation Exists) | Should -BeTrue
                @(Invoke-YurunaConfigProvider -Location $location -Operation List -Arguments @{ Family = $Family }) |
                    Should -Contain $DocumentID

                {
                    Invoke-YurunaConfigProvider -Location $location -Operation Write -Arguments @{
                        Text = $next; ExpectedRevision = 'absent'; Writer = 'stale'
                    }
                } | Should -Throw 'config-revision-conflict:*'
                (Invoke-YurunaConfigProvider -Location $location -Operation Read).Text | Should -BeExactly $text

                $null = Invoke-YurunaConfigProvider -Location $location -Operation SavePrevious -Arguments @{
                    Snapshot = $record; Version = $version
                }
                $nextRevision = Invoke-YurunaConfigProvider -Location $location -Operation Write -Arguments @{
                    Text = $next; ExpectedRevision = $revision; Writer = 'contract'
                }
                $nextRevision | Should -Not -BeExactly $revision
                (Invoke-YurunaConfigProvider -Location $location -Operation Read).Text | Should -BeExactly $next
                $history = @(Invoke-YurunaConfigProvider -Location $location -Operation ListPrevious)
                $history.Count | Should -Be 1
                $history[0].Name | Should -BeExactly $version
                $saved = Invoke-YurunaConfigProvider -Location $location -Operation ReadPrevious -Arguments @{ Version = $version }
                $saved.Text | Should -BeExactly $text
                $saved.Content.projectUrl | Should -BeExactly 'file:///operator/project'

                {
                    Invoke-YurunaConfigProvider -Location $location -Operation Remove -Arguments @{
                        ExpectedRevision = $revision; Writer = 'stale'
                    }
                } | Should -Throw 'config-revision-conflict:*'
                (Invoke-YurunaConfigProvider -Location $location -Operation Read).Text | Should -BeExactly $next
                $null = Invoke-YurunaConfigProvider -Location $location -Operation Remove -Arguments @{
                    ExpectedRevision = $nextRevision; Writer = 'contract'
                }
                (Invoke-YurunaConfigProvider -Location $location -Operation Exists) | Should -BeFalse
                @(Invoke-YurunaConfigProvider -Location $location -Operation List -Arguments @{ Family = $Family }).Count | Should -Be 0
                (Invoke-YurunaConfigProvider -Location $location -Operation ReadPrevious -Arguments @{ Version = $version }).Text |
                    Should -BeExactly $text

                if ($ProviderName -eq 'memory') {
                    $descriptor = $script:YurunaConfigRegistry['setup-answers']
                    $previousProvider = $descriptor.Provider
                    $descriptor.Provider = 'memory'
                    try {
                        $null = New-YurunaConfigDocument -ID $DocumentID -RepoRoot $FixtureRoot -Writer 'public-create' -Text $text -Confirm:$false
                        $public = Get-YurunaConfigDocument -ID $DocumentID -RepoRoot $FixtureRoot
                        $public.Text | Should -BeExactly $text
                        $null = Set-YurunaConfigDocument -ID $DocumentID -RepoRoot $FixtureRoot -Writer 'public-update' -Text $next -ExpectedRevision $public.Revision -Confirm:$false
                        (Get-YurunaConfigDocument -ID $DocumentID -RepoRoot $FixtureRoot).Text | Should -BeExactly $next
                        [IO.File]::Exists($location.Path) | Should -BeFalse
                    } finally {
                        if ($previousProvider) { $descriptor.Provider = $previousProvider } else { $descriptor.Remove('Provider') }
                    }
                }
            } finally {
                if ($ProviderName -eq 'memory') {
                    $script:YurunaConfigProviders.Remove('memory')
                    $script:FixtureProviderDocuments = $null
                    $script:FixtureProviderHistory = $null
                }
            }
        }
    }
}

Describe 'Configuration documents at an isolated checkout root' {
    BeforeEach {
        $script:FixtureRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:FixtureRoot
        Set-YurunaConfigRoot $script:FixtureRoot
        $script:CurrentPath = Get-YurunaConfigPath -ID 'test-config'
        $script:TemplatePath = Get-YurunaConfigPath -ID 'test-config' -Template
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $script:TemplatePath))
        $script:TemplateText = "repositories:`n  projectUrl: file:///template/project`n"
        $script:OperatorText = $script:TemplateText.Replace('file:///template/project', 'file:///operator/project')
        [IO.File]::WriteAllText($script:TemplatePath, $script:TemplateText)
    }

    It 'reads a missing copy without creating it and seeds exclusively' {
        $document = Get-YurunaConfigDocument -ID 'test-config'
        $document.Path | Should -BeExactly $script:CurrentPath
        $document.Exists | Should -BeFalse
        $document.Revision | Should -BeExactly 'absent'
        $document.Content.repositories.projectUrl | Should -BeExactly 'file:///template/project'
        Get-YurunaConfigContent -ID 'test-config' | Should -BeNullOrEmpty
        [IO.File]::Exists($script:CurrentPath) | Should -BeFalse
        [IO.File]::Exists("$script:CurrentPath.lock") | Should -BeFalse

        $null = New-YurunaConfigDocument -ID 'test-config' -Writer 'fixture' -Text $script:OperatorText -Confirm:$false
        { New-YurunaConfigDocument -ID 'test-config' -Writer 'seed' -Confirm:$false } | Should -Throw
        [IO.File]::ReadAllText($script:CurrentPath) | Should -BeExactly $script:OperatorText
        @(Get-YurunaConfigHistory -ID 'test-config').Count | Should -Be 0
    }

    It 'reconciles defaults while preserving operator values and returning dropped keys' {
        $template = "# Operator configuration`n" + $script:TemplateText + "mode: review`n"
        [IO.File]::WriteAllText($script:TemplatePath, $template)
        $seed = Update-YurunaConfigDocument -ID 'test-config' -Writer 'seed' -Confirm:$false
        $seed.Seeded | Should -BeTrue
        [IO.File]::ReadAllText($script:CurrentPath) | Should -BeExactly $template

        $previous = $script:OperatorText + "retiredKnob: operator-value`n"
        [IO.File]::WriteAllText($script:CurrentPath, $previous)
        $preview = Update-YurunaConfigDocument -ID 'test-config' -Writer 'preview' -WhatIf
        $preview.Wrote | Should -BeFalse
        [IO.File]::ReadAllText($script:CurrentPath) | Should -BeExactly $previous
        @(Get-YurunaConfigHistory -ID 'test-config').Count | Should -Be 0

        $updated = Update-YurunaConfigDocument -ID 'test-config' -Writer 'reconcile' -Confirm:$false
        $updated.Wrote | Should -BeTrue
        $updated.Removed | Should -Contain 'retiredKnob'
        $updated.Added | Should -Contain 'mode'
        $after = Get-YurunaConfigDocument -ID 'test-config'
        $after.Content.repositories.projectUrl | Should -BeExactly 'file:///operator/project'
        $after.Content.mode | Should -BeExactly 'review'
        $after.Content.Contains('retiredKnob') | Should -BeFalse
        $after.Text | Should -Match '# Operator configuration'
        $after.Text | Should -Match '#.*retiredKnob.*operator-value'
        [IO.File]::ReadAllText($updated.PreviousPath) | Should -BeExactly $previous
    }

    It 'returns isolated cached content and hashes a change beyond the first 64 KB' {
        $padding = '# ' + ('x' * 66000) + "`n"
        $before = $padding + $script:OperatorText
        $after = $before.Replace('file:///operator/project', 'file:///operator/changed')
        $null = New-YurunaConfigDocument -ID 'test-config' -Writer 'fixture' -Text $before -Confirm:$false
        $first = Get-YurunaConfigDocument -ID 'test-config'
        $first.Content.repositories.projectUrl = 'file:///memory-only/project'
        (Get-YurunaConfigContent -ID 'test-config').repositories.projectUrl | Should -BeExactly 'file:///operator/project'
        $stamp = [IO.File]::GetLastWriteTimeUtc($script:CurrentPath)
        [IO.File]::WriteAllText($script:CurrentPath, $after)
        [IO.File]::SetLastWriteTimeUtc($script:CurrentPath, $stamp)

        $second = Get-YurunaConfigDocument -ID 'test-config'
        $second.Revision | Should -Not -BeExactly $first.Revision
        $second.Revision | Should -BeExactly (Get-FileHash -LiteralPath $script:CurrentPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $second.Content.repositories.projectUrl | Should -BeExactly 'file:///operator/changed'
        {
            Set-YurunaConfigDocument -ID 'test-config' -Writer 'stale' -Text $before -ExpectedRevision $first.Revision -Confirm:$false
        } | Should -Throw 'config-revision-conflict:*'
        [IO.File]::ReadAllText($script:CurrentPath) | Should -BeExactly $after
        @(Get-YurunaConfigHistory -ID 'test-config').Count | Should -Be 0
    }

    It 'keeps nothing for a no-op and saves the previous copy when restoring' {
        $null = New-YurunaConfigDocument -ID 'test-config' -Writer 'fixture' -Text $script:OperatorText -Confirm:$false
        $revision = (Get-YurunaConfigDocument -ID 'test-config').Revision
        $noop = Set-YurunaConfigDocument -ID 'test-config' -Writer 'noop' -Text $script:OperatorText -ExpectedRevision $revision -Confirm:$false
        $noop.Wrote | Should -BeFalse
        $noop.Revision | Should -BeExactly $revision
        @(Get-YurunaConfigHistory -ID 'test-config').Count | Should -Be 0

        if (-not [OperatingSystem]::IsWindows()) {
            $currentDirectory = Split-Path -Parent $script:CurrentPath
            [IO.File]::SetUnixFileMode($currentDirectory, [IO.UnixFileMode]'UserRead, UserWrite, UserExecute, GroupRead, GroupExecute, OtherRead, OtherExecute')
            [IO.File]::SetUnixFileMode($script:CurrentPath, [IO.UnixFileMode]'UserRead, UserWrite, GroupRead, OtherRead')
            $permissionIssues = @(Get-YurunaConfigPermissionIssue -RepoRoot $script:FixtureRoot)
            $permissionIssues.Path | Should -Contain $currentDirectory
            $permissionIssues.Path | Should -Contain $script:CurrentPath
        }
        $null = Set-YurunaConfigDocument -ID 'test-config' -Writer 'replace' -Text $script:TemplateText -ExpectedRevision $revision -Confirm:$false
        $history = @(Get-YurunaConfigHistory -ID 'test-config')
        $history.Count | Should -Be 1
        $history[0].Name | Should -Match '-replace\.yml$'
        [IO.Path]::GetDirectoryName($history[0].Path) | Should -BeExactly (Join-Path $script:FixtureRoot 'config/previous/test.config.yml')
        [IO.File]::ReadAllText($history[0].Path) | Should -BeExactly $script:OperatorText
        @(Get-YurunaConfigPermissionIssue -RepoRoot $script:FixtureRoot).Count | Should -Be 0

        $null = Restore-YurunaConfigDocument -ID 'test-config' -Version $history[0].Name -Writer 'restore' -Confirm:$false
        [IO.File]::ReadAllText($script:CurrentPath) | Should -BeExactly $script:OperatorText
        $restoredHistory = @(Get-YurunaConfigHistory -ID 'test-config')
        $restoredHistory.Count | Should -Be 2
        $saved = $restoredHistory | Where-Object Writer -eq 'restore'
        [IO.File]::ReadAllText($saved.Path) | Should -BeExactly $script:TemplateText
    }

    It 'reports replacements before changing the file and masks a removed token' {
        $previous = $script:OperatorText + "  gitHubToken: fixture-only-token-value`n"
        $null = New-YurunaConfigDocument -ID 'test-config' -Writer 'fixture' -Text $previous -Confirm:$false
        $script:ObservedReports = [Collections.Generic.List[object]]::new()
        Mock -ModuleName Yuruna.Configuration Write-Warning {
            $script:ObservedReports.Add([pscustomobject]@{
                Message = [string]$Message
                OnDisk = [IO.File]::ReadAllText($script:CurrentPath)
            })
        }

        $write = Set-YurunaConfigDocument -ID 'test-config' -Writer 'replace' -Text $script:TemplateText -Confirm:$false
        $script:ObservedReports.Count | Should -Be 2
        foreach ($report in $script:ObservedReports) {
            $report.OnDisk | Should -BeExactly $previous
            $report.Message | Should -Match ([regex]::Escape($write.PreviousPath))
            $report.Message | Should -Not -Match 'fixture-only-token-value'
        }
        ($script:ObservedReports.Message -join "`n") | Should -Match 'repositories\.projectUrl: file:///operator/project -> file:///template/project'
        ($script:ObservedReports.Message -join "`n") | Should -Match 'repositories\.gitHubToken: <set> -> <unset>'
        [IO.File]::ReadAllText($write.PreviousPath) | Should -BeExactly $previous
        [IO.File]::ReadAllText($script:CurrentPath) | Should -BeExactly $script:TemplateText
    }

    It 'reads template defaults and updates a single dotted key when given path segments' {
        $default = Get-YurunaConfigValue -ID 'test-config' -Key 'repositories.projectUrl'
        $default.Source | Should -BeExactly 'template'
        $default.Value | Should -BeExactly 'file:///template/project'
        $users = "users:`n  operator.example:`n    localOSUser: previous-user`n  other:`n    localOSUser: preserved-user`n"
        $null = New-YurunaConfigDocument -ID 'users' -Text $users -Writer 'fixture' -Confirm:$false
        $key = @('users', 'operator.example', 'localOSUser')
        $null = Set-YurunaConfigValue -ID 'users' -Key $key -Value 'changed-user' -Writer 'change-key' -Confirm:$false

        $current = Get-YurunaConfigValue -ID 'users' -Key $key
        $current.Source | Should -BeExactly 'current'
        $current.Value | Should -BeExactly 'changed-user'
        (Get-YurunaConfigValue -ID 'users' -Key 'users.other.localOSUser').Value | Should -BeExactly 'preserved-user'
    }

    It 'reports the launch-record log level and a complete pool repository assignment' {
        Import-Module (Join-Path $PSScriptRoot 'Test.SingleInstance.psm1') -DisableNameChecking -ErrorAction Stop
        $null = New-YurunaConfigDocument -ID 'test-config' -Writer 'fixture' -Text $script:OperatorText -Confirm:$false
        $runtime = Join-Path $script:FixtureRoot 'runtime'
        $private = Join-Path $script:FixtureRoot 'private'
        $null = [IO.Directory]::CreateDirectory($runtime)
        $null = [IO.Directory]::CreateDirectory($private)
        $launchArguments = @{
            ScriptPath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../../operate/Start-TestRunner.ps1'))
            BoundParameters = @{ LogLevel = 'Debug' }
            ResolvedConfigPath = [IO.Path]::GetRelativePath($script:FixtureRoot, $script:CurrentPath)
            RuntimeDir = $runtime
            RepoRoot = $script:FixtureRoot
            WorkingDirectory = $script:FixtureRoot
            ForwardEnvironment = @{}
            AllowedEnvironmentName = @()
            PrivateRoot = $private
        }
        (Write-YurunaRunnerLaunchRecord @launchArguments -Confirm:$false).Written | Should -BeTrue
        $poolPath = Join-Path $runtime 'pool.manifest.json'
        [IO.File]::WriteAllText($poolPath, @'
{
  "repositories": {
    "frameworkUrl": "https://fixture:fixture-only-value@example.org/framework.git?token=fixture-only-value",
    "projectUrl": "file:///pool/project"
  },
  "config": { "cycle": { "cycleDelaySeconds": 321 } }
}
'@)

        $overrides = Get-YurunaConfigOverride -ID 'test-config' -RuntimeDir $runtime -PrivateRoot $private
        $overrides.Count | Should -Be 3
        ($overrides.Keys -ccontains 'logLevel') | Should -BeTrue
        $overrides.logLevel.source | Should -BeExactly 'launch-record'
        $overrides.logLevel.value | Should -BeExactly 'Debug'
        $overrides['repositories.frameworkUrl'].value | Should -BeExactly 'https://example.org/framework.git'
        $overrides['repositories.projectUrl'].source | Should -BeExactly 'pool-manifest'
        $overrides['repositories.projectUrl'].value | Should -BeExactly 'file:///pool/project'
        $overrides.Contains('cycle.cycleDelaySeconds') | Should -BeFalse

        [IO.File]::WriteAllText($poolPath, '{"repositories":{"frameworkUrl":"file:///pool/framework"}}')
        (Get-YurunaConfigOverride -ID 'test-config' -RuntimeDir $runtime -PrivateRoot $private).Count | Should -Be 1
    }

    It 'will not write with a revision when a lock file cannot be opened' {
        $null = New-YurunaConfigDocument -ID 'test-config' -Writer 'fixture' -Text $script:OperatorText -Confirm:$false
        $revision = (Get-YurunaConfigDocument -ID 'test-config').Revision
        $lockPath = "$script:CurrentPath.lock"
        if ([IO.File]::Exists($lockPath)) { [IO.File]::Delete($lockPath) }
        $null = [IO.Directory]::CreateDirectory($lockPath)

        {
            Set-YurunaConfigDocument -ID 'test-config' -Writer 'revision-required' -Text $script:TemplateText -ExpectedRevision $revision -Confirm:$false
        } | Should -Throw 'config-lock-busy:*'
        [IO.File]::ReadAllText($script:CurrentPath) | Should -BeExactly $script:OperatorText
        @(Get-YurunaConfigHistory -ID 'test-config').Count | Should -Be 0
    }

    It 'preserves the unreadable bytes when removing a corrupt copy' {
        $null = New-YurunaConfigDocument -ID 'test-config' -Writer 'fixture' -Text $script:OperatorText -Confirm:$false
        (Get-YurunaConfigContent -ID 'test-config').repositories.projectUrl | Should -BeExactly 'file:///operator/project'
        $bad = "repositories: [`n"
        [IO.File]::WriteAllText($script:CurrentPath, $bad)
        (Get-YurunaConfigContent -ID 'test-config' -LastGoodOnError -WarningAction SilentlyContinue).repositories.projectUrl |
            Should -BeExactly 'file:///operator/project'
        {
            Set-YurunaConfigDocument -ID 'test-config' -Writer 'would-overwrite' -Text $script:TemplateText -Confirm:$false
        } | Should -Throw 'config-corrupt:*'
        [IO.File]::ReadAllText($script:CurrentPath) | Should -BeExactly $bad

        $null = Remove-YurunaConfigDocument -ID 'test-config' -Writer 'repair' -Confirm:$false
        [IO.File]::Exists($script:CurrentPath) | Should -BeFalse
        $history = @(Get-YurunaConfigHistory -ID 'test-config')
        $history.Count | Should -Be 1
        [IO.File]::ReadAllText($history[0].Path) | Should -BeExactly $bad
    }

    It 'refuses a traversal id and keeps history separate for alternate files' {
        { Get-YurunaConfigPath -ID 'lab:../escape' } | Should -Throw
        $other = Join-Path $script:FixtureRoot 'alternate.yml'
        $null = New-YurunaConfigDocument -ID 'test-config' -Path $other -Writer 'fixture' -Text $script:OperatorText -Confirm:$false
        $null = Set-YurunaConfigDocument -ID 'test-config' -Path $other -Writer 'alternate' -Text $script:TemplateText -Confirm:$false
        $otherHistory = @(Get-YurunaConfigHistory -ID 'test-config' -Path $other)
        $otherHistory.Count | Should -Be 1
        [IO.Path]::GetDirectoryName($otherHistory[0].Path) | Should -BeExactly "$other.previous"
        [IO.File]::ReadAllText($otherHistory[0].Path) | Should -BeExactly $script:OperatorText
        @(Get-YurunaConfigHistory -ID 'test-config').Count | Should -Be 0
        [IO.File]::Exists($script:CurrentPath) | Should -BeFalse
    }
}
