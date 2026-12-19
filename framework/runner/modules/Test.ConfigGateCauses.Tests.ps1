<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42e62d38-20d8-4171-9157-427b737d6f11
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test configuration network causes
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

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    # The private state root and the runner gate resolve under $HOME; a scratch
    # home keeps this suite and every process it starts off the operator's own.
    $script:TestHome = Enter-YurunaTestHome
    $script:CauseRepoRoot = Get-YurunaTestRepoRoot -SuiteDirectory $PSScriptRoot
    Import-Module (Join-Path $PSScriptRoot 'Test.GitOutageFixture.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'Test.OuterRunner.psm1') -DisableNameChecking
    Import-Module powershell-yaml -DisableNameChecking
    $script:CauseRoot = Join-Path $TestDrive 'validator-checkout'
    $null = New-Item -ItemType Directory -Force $script:CauseRoot
    # Run the complete validator in a disposable checkout. Its config and
    # extension-state writers must never touch the developer's runtime.
    $files = & git -C $script:CauseRepoRoot ls-files --cached --others --exclude-standard -- framework/automation framework/localization framework/deployment framework/host/modules framework/runner/modules framework/runner/extension framework/runner/schemas operate/Test-RunnerConfig.ps1 operate/Start-TestRunner.ps1 config/template
    if ($LASTEXITCODE -ne 0) { throw 'Cannot enumerate validator fixture sources.' }
    foreach ($relative in $files) {
        # A tracked file deleted in the working tree is still listed until the
        # deletion is staged; the checkout as it stands does not have it.
        if (-not [IO.File]::Exists((Join-Path $script:CauseRepoRoot $relative))) { continue }
        $destination = Join-Path $script:CauseRoot $relative
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $destination))
        [IO.File]::Copy((Join-Path $script:CauseRepoRoot $relative), $destination, $true)
    }
    function Invoke-CauseGate {
        param([string]$ProjectUrl)
        $configPath = Join-Path $script:CauseRoot 'config/current/test.config.yml'
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $configPath))
        $template = [IO.File]::ReadAllText((Join-Path $script:CauseRoot 'config/template/test.config.yml.template'))
        $config = ConvertFrom-Yaml -Yaml $template -Ordered
        $config.language = 'en-US'
        $config.repositories.projectUrl = $ProjectUrl
        $config.pool.enabled = $false
        [IO.File]::WriteAllText($configPath, (ConvertTo-Yaml $config))
        $sidecar = Join-Path $script:CauseRoot "failure-sidecar-$([guid]::NewGuid()).json"
        $previous = Save-YurunaTestEnvironment -Name 'YURUNA_FAILURE_SIDECAR'
        try {
            $env:YURUNA_FAILURE_SIDECAR = $sidecar
            $output = & ([Environment]::ProcessPath) -NoProfile -NonInteractive -File (Join-Path $script:CauseRoot 'operate/Test-RunnerConfig.ps1') -ConfigPath $configPath -SkipSend 2>&1
            $exitCode = $LASTEXITCODE
        } finally { Restore-YurunaTestEnvironment -Saved $previous }
        if (-not (Test-Path -LiteralPath $sidecar)) { throw ("Gate wrote no sidecar (exit {0}): {1}" -f $exitCode, ($output -join "`n")) }
        return @{
            Record = Get-Content -LiteralPath $sidecar -Raw | ConvertFrom-Json -AsHashtable
            Output = $output -join "`n"
        }
    }
}

AfterAll { Exit-YurunaTestHome $script:TestHome }

Describe 'Real configuration gate causes under a controlled outage' {
    It 'waits for complete request headers before sending its authentication challenge' {
        $fixture = New-GitOutageFixture -Mode Unauthorized
        $client = [Net.Sockets.TcpClient]::new()
        try {
            $client.Connect('127.0.0.1', ([uri]$fixture.GitEndpoint).Port)
            $stream = $client.GetStream()
            $buffer = [byte[]]::new(8192)
            $pending = $stream.ReadAsync($buffer, 0, $buffer.Length)
            $head = [Text.Encoding]::ASCII.GetBytes("GET /fixture/denied.git/info/refs HTTP/1.1`r`nHost: localhost`r`n")
            $stream.Write($head, 0, $head.Length)
            $deadline = [DateTime]::UtcNow.AddSeconds(2)
            while ($fixture.Clients.Count -eq 0 -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 10 }
            $fixture.Clients.Count | Should -Be 1
            $pending.Wait(200) | Should -BeFalse -Because 'an authentication response must not close a connection with unread request headers'
            $end = [Text.Encoding]::ASCII.GetBytes("`r`n")
            $stream.Write($end, 0, $end.Length)
            $pending.Wait(2000) | Should -BeTrue
            $received = $pending.GetAwaiter().GetResult()
            $response = [Text.Encoding]::ASCII.GetString($buffer, 0, $received)
            $deadline = [DateTime]::UtcNow.AddSeconds(2)
            while (-not $response.Contains("`r`n`r`n") -and $received -lt $buffer.Length) {
                $remaining = [int]($deadline - [DateTime]::UtcNow).TotalMilliseconds
                $remaining | Should -BeGreaterThan 0
                $stream.ReadTimeout = $remaining
                $count = $stream.Read($buffer, $received, $buffer.Length - $received)
                $count | Should -BeGreaterThan 0
                $received += $count
                $response = [Text.Encoding]::ASCII.GetString($buffer, 0, $received)
            }
            $response | Should -BeExactly "HTTP/1.1 401 Unauthorized`r`nWWW-Authenticate: Basic realm=`"fixture`"`r`nContent-Length: 0`r`nConnection: close`r`n`r`n"
        } finally { $client.Dispose(); Remove-GitOutageFixture -Fixture $fixture }
    }

    It 'records project transport and direct TCP failures as transient with independent endpoints' {
        $fixture = New-GitOutageFixture
        try {
            $record = (Invoke-CauseGate -ProjectUrl 'https://github.com/fixture/project.git').Record
            $project = @($record.failures | Where-Object { $_.cause -eq 'git-transport-failed' })
            $tcp = @($record.failures | Where-Object { $_.cause -eq 'github-tcp-failed' })
            $project.Count | Should -Be 1 -Because ($record | ConvertTo-Json -Depth 20 -Compress)
            $tcp.Count | Should -Be 1 -Because ($record | ConvertTo-Json -Depth 20 -Compress)
            $project[0].class | Should -Be 'network_timeout'
            $tcp[0].class | Should -Be 'network_timeout'
            $record.diagnostics.githubConnectivity.hostName | Should -Be '127.0.0.1'
            $record.diagnostics.githubConnectivity.port | Should -Be ([uri]$fixture.ProbeEndpoint).Port
            $record.diagnostics.githubConnectivity.endpointOverride | Should -BeTrue
            $record.diagnostics.githubConnectivity.attempts[0].outcome | Should -Be 'refused'
            Test-RunnerConfigGateNetworkOnly -Gate @{ failures = @($project[0], $tcp[0]) } | Should -BeTrue
        } finally { Remove-GitOutageFixture -Fixture $fixture }
    }

    It 'keeps authentication denial out of the network-only class' {
        $fixture = New-GitOutageFixture -Mode Unauthorized
        try {
            $record = (Invoke-CauseGate -ProjectUrl 'https://github.com/fixture/denied.git').Record
            $denied = @($record.failures | Where-Object { $_.cause -eq 'git-access-denied' })
            $denied.Count | Should -Be 1 -Because ($record | ConvertTo-Json -Depth 20 -Compress)
            $denied[0].class | Should -Be 'project_access_denied'
            Test-RunnerConfigGateNetworkOnly -Gate @{ failures = $denied } | Should -BeFalse
        } finally { Remove-GitOutageFixture -Fixture $fixture }
    }

    It 'keeps missing local project configuration out of the network-only class' {
        $fixture = New-GitOutageFixture -Mode Reset
        try {
            $record = (Invoke-CauseGate -ProjectUrl (Join-Path $TestDrive 'missing-project')).Record
            $invalid = @($record.failures | Where-Object { $_.cause -eq 'project-config-invalid' })
            $invalid.Count | Should -Be 1
            $invalid[0].class | Should -Be 'bootstrap_sync'
            Test-RunnerConfigGateNetworkOnly -Gate @{ failures = $invalid } | Should -BeFalse
        } finally { Remove-GitOutageFixture -Fixture $fixture }
    }

    It 'appends Git overrides and restores every process environment value on disposal' {
        $names = @('GIT_CONFIG_COUNT', 'GIT_CONFIG_KEY_0', 'GIT_CONFIG_VALUE_0', 'GIT_CONFIG_KEY_1', 'GIT_CONFIG_VALUE_1', 'YURUNA_GITHUB_PROBE_ENDPOINT')
        $saved = Save-YurunaTestEnvironment -Name $names
        try {
            $env:GIT_CONFIG_COUNT = '1'
            $env:GIT_CONFIG_KEY_0 = 'core.abbrev'
            $env:GIT_CONFIG_VALUE_0 = '12'
            $env:GIT_CONFIG_KEY_1 = 'previous-unused-key'
            $env:GIT_CONFIG_VALUE_1 = 'previous-unused-value'
            $env:YURUNA_GITHUB_PROBE_ENDPOINT = 'http://127.0.0.1:1234'
            $fixture = New-GitOutageFixture -Mode Reset
            try {
                $env:GIT_CONFIG_COUNT | Should -Be '4'
                (& git config core.abbrev) | Should -Be '12'
                $env:GIT_CONFIG_KEY_1 | Should -Be "url.$($fixture.GitEndpoint).insteadOf"
            } finally { Remove-GitOutageFixture -Fixture $fixture }
            $env:GIT_CONFIG_COUNT | Should -Be '1'
            $env:GIT_CONFIG_KEY_1 | Should -Be 'previous-unused-key'
            $env:GIT_CONFIG_VALUE_1 | Should -Be 'previous-unused-value'
            $env:YURUNA_GITHUB_PROBE_ENDPOINT | Should -Be 'http://127.0.0.1:1234'
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
    }

    It 'redirects the inner diagnostic through the same independent TCP endpoint' {
        Import-Module (Join-Path $PSScriptRoot 'Test.InnerRunner.psm1') -DisableNameChecking
        $fixture = New-GitOutageFixture -Mode Reset
        try {
            $result = & (Get-Module Test.InnerRunner) { Get-GitHubConnectivityDiagnostic }
            $result.DnsResolved | Should -BeTrue
            $result.TcpConnected | Should -BeFalse
            $result.HostName | Should -Be '127.0.0.1'
            $result.Port | Should -Be ([uri]$fixture.ProbeEndpoint).Port
            $result.EndpointOverride | Should -BeTrue
        } finally { Remove-GitOutageFixture -Fixture $fixture }
    }
}

Describe 'Real configuration gate with optional extension overrides' {
    It 'accepts absent extension overrides when the checkout has the shipped templates' {
        $fixture = New-GitOutageFixture -Mode Reset
        try {
            $record = (Invoke-CauseGate -ProjectUrl (Join-Path $TestDrive 'missing-project')).Record
            $record.failures.cause | Should -Contain 'project-config-invalid' -Because 'the validator ran and recorded an independent failure'
            $extensionFailures = @($record.failures | Where-Object { $_.fullPath -like '*.config.yml' -and $_.fullPath -notlike '*test.config.yml' })
            $extensionFailures.fullPath | Should -BeNullOrEmpty
        } finally { Remove-GitOutageFixture -Fixture $fixture }
    }

    It 'rejects malformed current service configs and displays the notification warning once' {
        $fixture = New-GitOutageFixture -Mode Reset
        $current = Join-Path $script:CauseRoot 'config/current'
        $null = [IO.Directory]::CreateDirectory($current)
        $paths = @('download-agent-service.config.yml', 'stash-service.config.yml') | ForEach-Object { Join-Path $current $_ }
        try {
            foreach ($path in $paths) { Set-Content -LiteralPath $path -Value 'active: [' }
            $result = Invoke-CauseGate -ProjectUrl (Join-Path $TestDrive 'missing-project')
            foreach ($path in $paths) {
                @($result.Record.failures | Where-Object { $_.fullPath -eq $path }).Count | Should -Be 1
            }
            [regex]::Matches($result.Output, 'this host sends NO notifications').Count | Should -Be 1
            @($result.Record.warnings | Where-Object { $_ -match 'this host sends NO notifications' }).Count | Should -Be 1
            @($result.Record.failures.warnings | Where-Object { $_ -match 'this host sends NO notifications' }).Count | Should -Be 0
        } finally {
            Remove-Item -LiteralPath $paths -Force -ErrorAction SilentlyContinue
            Remove-GitOutageFixture -Fixture $fixture
        }
    }
}
