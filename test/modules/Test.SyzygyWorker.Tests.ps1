<#PSScriptInfo
.VERSION 2026.12.13
.GUID 423fa2cf-8cb7-4089-aefb-b4a549083ecb
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna syzygy worker setup pester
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
    Import-Module powershell-yaml -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot 'Test.SyzygyWorker.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot 'Test.ConfigServiceSync.psm1') -DisableNameChecking
}

Describe 'Syzygy worker enrollment and conversion consent' {
    BeforeEach {
        $script:lab = @{
            ProxyBaseUrl = 'http://192.0.2.42'; AggregatorBaseUrl = 'https://192.0.2.42:9400'
            ReferenceHost = '192.0.2.41'; ReferencePort = 8080; PoolControlBaseUrl = 'http://192.0.2.43'
        }
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $testRoot = Join-Path $root 'test'
        $convert = Join-Path $testRoot 'pool/Convert-ToPoolWorker.ps1'
        [void](New-Item -Path (Split-Path $convert) -ItemType Directory -Force)
        $config = Get-YurunaConfigPath -ID test-config -Default -RepoRoot $root
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $config))
        Set-Content -LiteralPath $config -Value 'hostService: {enabled: false}'
        Set-Content -LiteralPath $convert -Value @'
[CmdletBinding(SupportsShouldProcess)]
param($ReferenceHost, $ReferencePort, $SyzygyProxyBaseUrl, [switch]$RetireLocalServices, [switch]$NonInteractive, [switch]$SkipValidation)
$PSBoundParameters | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $PSScriptRoot 'converted.json')
exit 0
'@
        Mock -ModuleName Test.SyzygyWorker Get-HostType { 'host.ubuntu.kvm' }
        Mock -ModuleName Test.SyzygyWorker Get-YurunaSyzygyConversionState { @{ RequiresConsent = $false } }
        Mock -ModuleName Test.SyzygyWorker Import-Module {} -ParameterFilter { $Name -like '*/extension/authentication/default.psm1' -or $Name -like '*\extension\authentication\default.psm1' }
        Mock -ModuleName Test.SyzygyWorker Get-YurunaSyzygyLabToken { 'ab12cd' }
        Mock -ModuleName Test.SyzygyWorker Request-LabTokenExchange { @{ Ok = $true; Token = 'fixture-key' } }
        Mock -ModuleName Test.SyzygyWorker Set-InternalAuthKey { @{ ok = $true } }
        Mock -ModuleName Test.SyzygyWorker Get-YurunaHostID { '42000000000000000000000000000001' }
        Mock -ModuleName Test.SyzygyWorker Invoke-HostServiceBounce { throw 'A disabled status listener must stay disabled.' }
        Mock -ModuleName Test.SyzygyWorker Add-YurunaSyzygyDefaultMembership { [pscustomobject]@{ PoolId = 'default'; Added = $true } }
    }

    It 'enrolls, configures and assigns a fresh worker without giving the converter a secret' {
        $result = Join-YurunaSyzygy -RepoRoot $root -Lab $lab -Confirm:$false
        $result.PoolId | Should -Be 'default'
        $bound = Get-Content -LiteralPath (Join-Path $testRoot 'pool/converted.json') -Raw | ConvertFrom-Json -AsHashtable
        $bound.ReferenceHost | Should -Be $lab.ReferenceHost
        $bound.SyzygyProxyBaseUrl | Should -Be $lab.ProxyBaseUrl
        $bound.RetireLocalServices.IsPresent | Should -BeFalse
        ($bound | ConvertTo-Json) | Should -Not -Match 'fixture-key|ab12cd'
        Should -Invoke -ModuleName Test.SyzygyWorker Set-InternalAuthKey -Exactly -Times 1 -ParameterFilter { $Token -eq 'fixture-key' }
        Should -Invoke -ModuleName Test.SyzygyWorker Get-YurunaSyzygyLabToken -Exactly -Times 2
        Should -Invoke -ModuleName Test.SyzygyWorker Add-YurunaSyzygyDefaultMembership -Exactly -Times 1 -ParameterFilter {
            $LabToken -eq 'ab12cd' -and $PoolControlBaseUrl -eq 'http://192.0.2.43' -and $HostID -eq '42000000000000000000000000000001'
        }
    }

    It 'does not enroll or retire a host that now needs consent' {
        Mock -ModuleName Test.SyzygyWorker Get-YurunaSyzygyConversionState { @{ RequiresConsent = $true } }
        { Join-YurunaSyzygy -RepoRoot $root -Lab $lab -Confirm:$false } | Should -Throw '*require confirmation*'
        Should -Invoke -ModuleName Test.SyzygyWorker Request-LabTokenExchange -Exactly -Times 0
        Test-Path -LiteralPath (Join-Path $testRoot 'pool/converted.json') | Should -BeFalse
    }

    It 'forwards confirmed retirement to the existing converter' {
        Mock -ModuleName Test.SyzygyWorker Get-YurunaSyzygyConversionState { @{ RequiresConsent = $true } }
        $null = Join-YurunaSyzygy -RepoRoot $root -Lab $lab -RetireLocalServices -Confirm:$false
        $bound = Get-Content -LiteralPath (Join-Path $testRoot 'pool/converted.json') -Raw | ConvertFrom-Json -AsHashtable
        $bound.RetireLocalServices.IsPresent | Should -BeTrue
    }

    It 'does not display the exchange failure body or write the vault on a rejected token' {
        Mock -ModuleName Test.SyzygyWorker Request-LabTokenExchange { @{ Ok = $false; Status = 403; Error = 'ab12cd' } }
        { Join-YurunaSyzygy -RepoRoot $root -Lab $lab -Confirm:$false } | Should -Throw '*status 403*'
        Should -Invoke -ModuleName Test.SyzygyWorker Set-InternalAuthKey -Exactly -Times 0
        Should -Invoke -ModuleName Test.SyzygyWorker Add-YurunaSyzygyDefaultMembership -Exactly -Times 0
        Test-Path -LiteralPath (Join-Path $testRoot 'pool/converted.json') | Should -BeFalse
    }

    It 'does not probe or enroll during a preview' {
        Join-YurunaSyzygy -RepoRoot $root -Lab $lab -WhatIf
        Should -Invoke -ModuleName Test.SyzygyWorker Get-YurunaSyzygyConversionState -Exactly -Times 0
        Should -Invoke -ModuleName Test.SyzygyWorker Request-LabTokenExchange -Exactly -Times 0
    }
}

Describe 'Syzygy host configuration' {
    BeforeAll {
        $rsa = [Security.Cryptography.RSA]::Create(3072)
        try { $script:mirrorKey = [Convert]::ToBase64String($rsa.ExportSubjectPublicKeyInfo()) }
        finally { $rsa.Dispose() }
    }

    It 'preserves unrelated operator settings on disk and reports each replaced binding with its backup' {
        $configPath = Get-YurunaConfigPath -ID test-config -Default -RepoRoot $TestDrive
        [void](New-Item -ItemType Directory -Path (Split-Path $configPath) -Force)
        @'
repositories:
  projectUrl: 'file:///operator/custom-project'
  mirror:
    mode: 'fallback'
    url: 'http://old-mirror'
networkStorage:
  poolStorageMountPoint: '/srv/operator-pool'
  poolStorageNetworkPath: '//old/pool'
  moveLogsToPoolStorage: true
pool:
  configurationRepositoryUrl: 'file:///old-pool-config'
guestSequence:
  - guest.ubuntu.server.26
  - guest.windows.11
'@ | Set-Content -LiteralPath $configPath
        Mock -ModuleName Test.ConfigServiceSync Get-HostType { 'host.ubuntu.kvm' }
        Mock -ModuleName Test.ConfigServiceSync Get-ConfigSyncReferenceConfig {
            @{
                repositories = @{ projectUrl = 'https://example.test/project'; mirror = @{ verificationPublicKeys = @($mirrorKey) } }
                downloadAgentService = @{ imageStorageMode = 'nas' }
                networkStorage = @{
                    poolStorageNetworkPath = '//lab/pool'; poolStorageSmbAccount = 'lab-pool'
                    stashStorageNetworkPath = '//lab/stash'; stashStorageSmbAccount = 'lab-stash'
                    imagesStorageNetworkPath = '//lab/media/yuruna.images'; imagesStorageNetworkUser = 'private-images'
                }
            }
        }
        Mock -ModuleName Test.ConfigServiceSync Sync-ConfigSyncHostAlias {}
        Mock -ModuleName Test.ConfigServiceSync Sync-ConfigSyncVaultCredential {
            foreach ($user in 'lab-pool', 'lab-stash') { [pscustomobject]@{ User = $user; Converged = $true } }
        }
        Mock -ModuleName Test.ConfigServiceSync Set-PoolStorageSudoers { @{ Action = 'present'; Message = 'fixture' } }
        $arguments = @{
            RepoRoot = $TestDrive; ReferenceHost = 'reference'; SyzygyProxyBaseUrl = 'http://192.0.2.42'
            NonInteractive = $true; AcceptMirrorKey = $true; RequireReferenceCredential = $true; SkipValidation = $true; Confirm = $false
        }
        $result = @(Sync-HostConfiguration @arguments 6>&1 3>&1)
        ($result | Out-String) | Should -Match 'pool.configurationRepositoryUrl: file:///old-pool-config -> http://192.0.2.42/pool-configuration.git .*config-sync\.yml'
        ($result | Out-String) | Should -Match 'networkStorage.poolStorageNetworkPath: //old/pool -> //lab/pool .*config-sync\.yml'
        ($result | Out-String) | Should -Match 'repositories.mirror.url: http://old-mirror -> http://192.0.2.42 .*config-sync\.yml'
        $history = @(Get-YurunaConfigHistory -ID test-config -Path $configPath -RepoRoot $TestDrive)
        $history.Count | Should -Be 1
        $backup = Get-Content -LiteralPath $history[0].Path -Raw | ConvertFrom-Yaml -Ordered
        $backup.pool.configurationRepositoryUrl | Should -Be 'file:///old-pool-config'
        $null = Sync-HostConfiguration @arguments
        $config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Yaml -Ordered
        $config.repositories.projectUrl | Should -Be 'file:///operator/custom-project'
        $config.repositories.mirror.mode | Should -Be 'fallback'
        $config.repositories.mirror.verificationPublicKeys | Should -Be @($mirrorKey)
        $config.networkStorage.poolStorageMountPoint | Should -Be '/srv/operator-pool'
        $config.networkStorage.moveLogsToPoolStorage | Should -BeTrue
        $config.guestSequence | Should -Be @('guest.ubuntu.server.26', 'guest.windows.11')
        $config.vmStart.cachingProxyIPAddress | Should -Be '192.0.2.42'
        $config.pool.enabled | Should -BeTrue
        $config.downloadAgentService.imageStorageMode | Should -BeExactly 'nas'
        $config.networkStorage.Contains('imagesStorageNetworkPath') | Should -BeFalse
        $config.networkStorage.Contains('imagesStorageNetworkUser') | Should -BeFalse
        Should -Invoke -ModuleName Test.ConfigServiceSync Get-ConfigSyncReferenceConfig -Exactly -Times 2 -ParameterFilter { $Direct }
        Should -Invoke -ModuleName Test.ConfigServiceSync Sync-ConfigSyncHostAlias -Exactly -Times 2 -ParameterFilter { $Direct }
        Should -Invoke -ModuleName Test.ConfigServiceSync Sync-ConfigSyncVaultCredential -Exactly -Times 2 -ParameterFilter { $Direct }
    }

    It 'joins with a warning, copying no key, when the Syzygy offers no valid mirror key' {
        foreach ($offered in @(@(), @('not-a-key'))) {
            $root = Join-Path $TestDrive ([guid]::NewGuid().ToString())
            $configPath = Get-YurunaConfigPath -ID test-config -Default -RepoRoot $root
            [void](New-Item -ItemType Directory -Path (Split-Path $configPath) -Force)
            Set-Content -LiteralPath $configPath -Value 'repositories: {projectUrl: "file:///operator/custom-project"}'
            $script:offeredKeys = $offered
            Mock -ModuleName Test.ConfigServiceSync Get-HostType { 'host.ubuntu.kvm' }
            Mock -ModuleName Test.ConfigServiceSync Get-ConfigSyncReferenceConfig {
                @{
                    repositories = @{ mirror = @{ verificationPublicKeys = @($script:offeredKeys) } }
                    networkStorage = @{
                        poolStorageNetworkPath = '//lab/pool'; poolStorageSmbAccount = 'lab-pool'
                        stashStorageNetworkPath = '//lab/stash'; stashStorageSmbAccount = 'lab-stash'
                    }
                }
            }
            Mock -ModuleName Test.ConfigServiceSync Sync-ConfigSyncHostAlias {}
            Mock -ModuleName Test.ConfigServiceSync Sync-ConfigSyncVaultCredential {
                foreach ($user in 'lab-pool', 'lab-stash') { [pscustomobject]@{ User = $user; Converged = $true } }
            }
            Mock -ModuleName Test.ConfigServiceSync Set-PoolStorageSudoers { @{ Action = 'present'; Message = 'fixture' } }
            $warnings = $null
            $null = Sync-HostConfiguration -RepoRoot $root -ReferenceHost reference -SyzygyProxyBaseUrl 'http://192.0.2.42' `
                -NonInteractive -AcceptMirrorKey -RequireReferenceCredential -SkipValidation -Confirm:$false `
                -WarningVariable warnings -WarningAction SilentlyContinue 6>$null
            $config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Yaml -Ordered
            $config.pool.configurationRepositoryUrl | Should -Be 'http://192.0.2.42/pool-configuration.git' -Because 'the join completed'
            @($config.repositories.mirror.verificationPublicKeys | Where-Object { $_ }).Count | Should -Be 0 -Because 'an invalid key is never copied'
            ($warnings -join "`n") | Should -BeLike '*no enrolled Git mirror signing key*'
            if ($offered.Count) { ($warnings -join "`n") | Should -BeLike '*not valid; they were not copied*' }
        }
    }

    It 'keeps the current config and pins if a lab credential is unavailable' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $configPath = Get-YurunaConfigPath -ID test-config -Default -RepoRoot $root
        [void](New-Item -ItemType Directory -Path (Split-Path $configPath) -Force)
        Set-Content -LiteralPath $configPath -Value 'repositories: {projectUrl: "file:///operator/custom-project"}'
        $before = Get-Content -LiteralPath $configPath -Raw
        Mock -ModuleName Test.ConfigServiceSync Get-HostType { 'host.ubuntu.kvm' }
        Mock -ModuleName Test.ConfigServiceSync Get-ConfigSyncReferenceConfig {
            @{
                repositories = @{ mirror = @{ verificationPublicKeys = @($mirrorKey) } }
                networkStorage = @{
                    poolStorageNetworkPath = '//lab/pool'; poolStorageSmbAccount = 'lab-pool'
                    stashStorageNetworkPath = '//lab/stash'; stashStorageSmbAccount = 'lab-stash'
                }
            }
        }
        Mock -ModuleName Test.ConfigServiceSync Sync-ConfigSyncVaultCredential {
            [pscustomobject]@{ User = 'lab-pool'; Converged = $true }
        }
        {
            Sync-HostConfiguration -RepoRoot $root -ReferenceHost reference -SyzygyProxyBaseUrl 'http://192.0.2.42' `
                -NonInteractive -AcceptMirrorKey -RequireReferenceCredential -SkipValidation -Confirm:$false
        } | Should -Throw '*verified NAS credentials for lab-stash*'
        Get-Content -LiteralPath $configPath -Raw | Should -BeExactly $before
        @(Get-YurunaConfigHistory -ID test-config -Path $configPath -RepoRoot $root).Count | Should -Be 0
        Test-Path -LiteralPath "$configPath.backup" | Should -BeFalse
    }
}

Describe 'Syzygy reference transport' {
    It 'bypasses proxies and redirects for reference aliases and NAS credential reads' {
        Mock -ModuleName Test.ConfigServiceSync Invoke-WebRequest {
            [pscustomobject]@{ StatusCode = 404; Content = '{"ok":false,"error":"fixture-secret"}' }
        }
        $aliases = @(Get-ConfigSyncReferenceAliasMap -ReferenceHost reference -Direct 3>&1)
        $probe = Test-ConfigSyncCredentialEndpoint -ReferenceHost reference -User 'lab-pool' -Direct
        $credential = Request-ConfigSyncVaultCredential -ReferenceHost reference -User 'lab-pool' -Token 'fixture-key' -Direct
        $probe.Ready | Should -BeFalse
        $credential.Ok | Should -BeFalse
        "$aliases $($probe.Error) $($credential.Error)" | Should -Not -Match 'fixture-secret|fixture-key'
        Should -Invoke -ModuleName Test.ConfigServiceSync Invoke-WebRequest -Exactly -Times 3 -ParameterFilter {
            $NoProxy -and $MaximumRedirection -eq 0 -and ([uri]$Uri).Host -eq 'reference'
        }

        $legacy = Request-ConfigSyncVaultCredential -ReferenceHost reference -User 'lab-pool' -Token 'fixture-key'
        $legacy.Error | Should -Match 'fixture-secret'
        Should -Invoke -ModuleName Test.ConfigServiceSync Invoke-WebRequest -Exactly -Times 1 -ParameterFilter { -not $NoProxy }
    }
}
