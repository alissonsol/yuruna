<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42d58adc-cab7-4fe8-b412-b22f9af0785c
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna host consistency pester
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
#>
#requires -version 7

<#
.SYNOPSIS
    Verify matching host contract regions and discoverable function help.
.DESCRIPTION
    Parses every provider and loads isolated function definitions so help can
    be checked without importing a driver or operating a hypervisor.
#>

BeforeAll {
    $script:RepoRoot = Split-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) -Parent
    Import-Module (Join-Path $script:RepoRoot 'framework/host/Yuruna.Host.Contract.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.DriverSource.psm1') -Force -DisableNameChecking
    $script:Contract = (Get-YurunaHostContractCommand) + @('Resolve-HostTag', 'Resolve-CacheHostIP', 'Save-CachedHttpUri')
    $script:ProviderSources = @{}
    foreach ($provider in 'windows.hyper-v', 'macos.utm', 'ubuntu.kvm') {
        # The whole driver, part files included where the root loads them.
        $script:ProviderSources[$provider] = @{ Text = (Get-YurunaDriverText -Driver $provider); Ast = (Get-YurunaDriverAst -Driver $provider) }
    }
}

Describe 'Host contract navigation and help' {
    It 'marks every shared contract function directly on <Provider>' -ForEach @(
        @{ Provider = 'windows.hyper-v' }, @{ Provider = 'macos.utm' }, @{ Provider = 'ubuntu.kvm' }
    ) {
        $source = $script:ProviderSources[$Provider]
        foreach ($name in $script:Contract) {
            $definitions = @($source.Ast.FindAll({ param($node)
                    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
                }, $true))
            $definitions.Count | Should -Be 1 -Because "$Provider exports one implementation of $name"
            $definition = $definitions[0]
            $prefix = $source.Text.Substring(0, $definition.Extent.StartOffset)
            $prefix | Should -Match ('# --- REGION: ' + [regex]::Escape($name) + '\r?\n$')
            $help = $definition.GetHelpContent()
            $help.Synopsis | Should -Not -BeNullOrEmpty -Because "$Provider/$name keeps its existing command help"
            $body = $definition.Body.Extent.Text
            $body | Should -Match '^\{\r?\n[ \t]+<#' -Because 'function help precedes attributes and parameter binding'
        }
    }

    It 'discovers command help for <Name> on <Provider>' -ForEach @(
        @{ Provider = 'windows.hyper-v'; Name = 'New-YurunaVM' },
        @{ Provider = 'windows.hyper-v'; Name = 'Start-YurunaVM' },
        @{ Provider = 'windows.hyper-v'; Name = 'Stop-YurunaVMForce' },
        @{ Provider = 'macos.utm'; Name = 'New-YurunaVM' },
        @{ Provider = 'macos.utm'; Name = 'Start-YurunaVM' },
        @{ Provider = 'macos.utm'; Name = 'Stop-YurunaVMForce' },
        @{ Provider = 'ubuntu.kvm'; Name = 'New-YurunaVM' },
        @{ Provider = 'ubuntu.kvm'; Name = 'Start-YurunaVM' },
        @{ Provider = 'ubuntu.kvm'; Name = 'Stop-YurunaVMForce' }
    ) {
        $definition = $script:ProviderSources[$Provider].Ast.Find({ param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
            }, $true)
        $expected = $definition.GetHelpContent().Synopsis.Trim()
        $actual = & {
            param($DefinitionText, $CommandName)
            . ([scriptblock]::Create($DefinitionText))
            (Get-Help -Name $CommandName -ErrorAction Stop).Synopsis.Trim()
        } $definition.Extent.Text $Name
        $actual | Should -BeExactly $expected
    }
}

Describe 'Shared host setup and helper boundaries' {
    It 'keeps the shared download and provisioning imports in the same marked block' {
        $expected = $null
        foreach ($provider in 'windows.hyper-v', 'macos.utm', 'ubuntu.kvm') {
            $source = $script:ProviderSources[$provider].Text
            $block = [regex]::Match($source, '(?ms)^# --- REGION: Shared host modules\r?\n(?<block>.*?Yuruna\.HostProvision\.psm1[^\r\n]*)')
            $block.Success | Should -BeTrue -Because "$provider keeps the shared host-module dependencies together"
            $normalized = $block.Groups['block'].Value.Replace('\', '/') -replace '\r\n', "`n"
            if ($null -eq $expected) { $expected = $normalized }
            $normalized | Should -BeExactly $expected -Because 'scope, ordering and documentation are shared across providers'
        }
    }

    It 'keeps the restoration shim identical across providers' {
        $expected = $null
        foreach ($provider in 'windows.hyper-v', 'macos.utm', 'ubuntu.kvm') {
            $path = Join-Path $script:RepoRoot "framework/host/$provider/Disable-TestAutomation.ps1"
            $text = [IO.File]::ReadAllText($path)
            $errors = $null
            $ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errors)
            $errors | Should -BeNullOrEmpty
            $definition = $ast.Find({ param($node)
                    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Restore-CapturedSetting'
                }, $true)
            $definition | Should -Not -BeNullOrEmpty
            $text.Substring(0, $definition.Extent.StartOffset) | Should -Match '# --- REGION: Restore-CapturedSetting\r?\n$'
            $body = $definition.Extent.Text -replace '\r\n', "`n"
            if ($null -eq $expected) { $expected = $body }
            $body | Should -BeExactly $expected -Because 'all platforms pass the captured state and script-bound ShouldProcess through the same shim'
        }
    }
}

Describe 'Test VM seed templates' {
    BeforeAll {
        Import-Module (Join-Path $script:RepoRoot 'framework/automation/Yuruna.Globalization.psm1') -DisableNameChecking
    }

    It 'rejects a missing <Guest> seed before replacing a VM on <Provider>' -ForEach @(
        foreach ($provider in 'windows.hyper-v', 'macos.utm', 'ubuntu.kvm') {
            foreach ($guest in 'ubuntu.server', 'amazon.linux.2023', 'windows.11') {
                @{ Provider = $provider; Guest = $guest }
            }
        }
    ) {
        $builder = if ($Guest -eq 'ubuntu.server') { 'modules/New-UbuntuServerVM.ps1' } else { "guest.$Guest/New-GuestVM.ps1" }
        $source = [IO.File]::ReadAllText((Join-Path $script:RepoRoot "framework/host/$Provider/$builder"))
        $phase = [regex]::Match($source, '(?ms)^# --- REGION: Locate (?:cloud-init templates|Windows answer file)\r?\n.*?(?=^# --- REGION: )')
        $phase.Success | Should -BeTrue
        $phase.Index | Should -BeLessThan $source.IndexOf('# --- REGION: Seek the base image') -Because 'a missing seed must leave the existing VM and cached media alone'

        # Execute only the lookup in a disposable guest folder, with the same
        # layout the release wrappers supply to the shared Ubuntu builder.
        $root = Join-Path $TestDrive "$Provider-$Guest"
        $folder = Join-Path $root "framework/host/$Provider/guest.$Guest"
        $null = New-Item -ItemType Directory -Path $folder
        $fixture = Join-Path $folder 'lookup.ps1'
        [IO.File]::WriteAllText($fixture, '$GuestScriptRoot = $PSScriptRoot' + "`n" + $phase.Value + "exit 0`n")
        if ($Guest -eq 'windows.11') {
            $directory = Join-Path $folder 'vmconfig'
            $names = @('autounattend.xml')
        } else {
            $directory = Join-Path $root 'framework/host/vmconfig'
            $overlay = @{ 'windows.hyper-v' = 'hyperv'; 'macos.utm' = 'utm'; 'ubuntu.kvm' = 'kvm' }[$Provider]
            $names = @("$Guest.base.user-data", "$Guest.$overlay.overlay.yml", "$Guest.meta-data")
        }
        $null = New-Item -ItemType Directory -Path $directory
        foreach ($name in $names) {
            $failure = & $fixture 2>&1
            $LASTEXITCODE | Should -Be 1
            "$failure" | Should -Match ([regex]::Escape($name))
            [IO.File]::WriteAllText((Join-Path $directory $name), 'fixture')
        }
        & $fixture
        $LASTEXITCODE | Should -Be 0
    }
}

Describe 'UTM shared service template' {
    It 'keeps all service hardware templates identical with sizing supplied by the builders' {
        $expected = $null
        foreach ($service in 'caching-proxy-service', 'download-agent-service', 'pool-control-service', 'stash-service') {
            $path = Join-Path $script:RepoRoot "framework/host/macos.utm/guest.$service/config.plist.template"
            $text = [IO.File]::ReadAllText($path) -replace '\r\n', "`n"
            [xml]$text | Should -Not -BeNullOrEmpty
            if ($null -eq $expected) { $expected = $text }
            $text | Should -BeExactly $expected -Because 'VM identity, memory, CPU and network values are injected by the common service builder'
        }
    }
}

Describe 'Windows proxy forwarder state' {
    BeforeAll {
        # Exercise the provider on any host with a disposable home and a simulated worker.
        foreach ($name in 'Get-HyperVForwardedPort', 'Get-WindowsForwarderDirectory', 'Get-WindowsForwarderPidPath', 'Get-WindowsForwarderPidPort',
                'Start-WindowsCachingProxyForwarder', 'Stop-WindowsCachingProxyForwarder') {
            $definition = $script:ProviderSources['windows.hyper-v'].Ast.Find({ param($node)
                    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
                }, $true)
            $source = $definition.Extent.Text.Replace('$HOME', '$script:ForwarderHome').Replace('$IsWindows', '$true')
            . ([scriptblock]::Create($source.Replace('Get-Process ', 'Get-FixtureProcess ').Replace('Stop-Process ', 'Stop-ProxyForwarderStub ').Replace('Start-Process ', 'Start-ProxyForwarderStub ')))
        }
        function Get-CachingProxyForwarderScriptPath { Join-Path $script:ForwarderHome 'Start-ProxyForwarderWorker.ps1' }
        function Get-YurunaMappedPortFromFirewall { return ,@(3128, 8080) }
        function Format-YurunaOperatorMessage { 'Forwarder fixture' }
        function Get-FixtureProcess { $script:Worker }
        function Stop-ProxyForwarderStub {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'The fixture uses in-memory substitutes for system operations.')]
            param()
            $script:Stopped = $true }
        function Start-ProxyForwarderStub {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'The fixture uses in-memory substitutes for system operations.')]
            param($ArgumentList, $RedirectStandardInput, $RedirectStandardOutput, $RedirectStandardError)
            $script:Launch = @($ArgumentList) + $RedirectStandardInput + $RedirectStandardOutput + $RedirectStandardError
            throw 'End the fixture before the listener poll.'
        }
    }
    BeforeEach {
        $script:ForwarderHome = Join-Path $TestDrive "test home $(New-Guid)"
        $script:CurrentDirectory = Join-Path $script:ForwarderHome '.yuruna/image/caching-proxy-service'
        $legacy = Join-Path $script:ForwarderHome 'virtual/caching-proxy-service'
        $null = New-Item -ItemType Directory -Path $legacy -Force
        $workerScript = Get-CachingProxyForwarderScriptPath
        $null = New-Item -ItemType File -Path $workerScript
        $legacyPid = Join-Path $legacy 'forwarder.3128.pid'
        $legacyLog = Join-Path $legacy 'forwarder.3128.log'
        $script:Worker = [pscustomobject]@{
            ProcessName = 'pwsh'
            CommandLine = '"C:\Program Files\PowerShell\7\pwsh.exe" -NoProfile -NoLogo -File "{0}" -CacheIP 192.0.2.5 -Port 3128 -VMPort 3128 -PidFile "{1}" -LogFile "{2}" -PrependProxyV1' -f $workerScript, $legacyPid, $legacyLog
        }
        $script:Stopped = $false
        $script:Launch = @()
    }
    It 'writes all new process files under the same Yuruna root as UTM' {
        $null = Start-WindowsCachingProxyForwarder -Port 3128 -CacheIP '192.0.2.5' -WarningAction SilentlyContinue
        foreach ($file in 'forwarder.3128.pid', 'forwarder.3128.log', 'forwarder.3128.stdout.log', 'forwarder.3128.stderr.log', 'stdin.empty') {
            @($script:Launch | ForEach-Object { ([string]$_).Trim('"') }) | Should -Contain (Join-Path $script:CurrentDirectory $file)
        }
        Test-Path (Join-Path $script:CurrentDirectory 'stdin.empty') | Should -BeTrue
        @(Get-ChildItem -LiteralPath $legacy).Count | Should -Be 0
    }
    It 'discovers both directories once per port and prefers the current PID file' {
        $null = New-Item -ItemType Directory -Path $script:CurrentDirectory -Force
        Set-Content -LiteralPath $legacyPid -Value 12345
        Set-Content -LiteralPath (Join-Path $script:CurrentDirectory 'forwarder.3128.pid') -Value 0
        Set-Content -LiteralPath (Join-Path $script:CurrentDirectory 'forwarder.3129.pid') -Value 0
        Set-Content -LiteralPath (Join-Path $legacy 'forwarder.3130.pid') -Value 0
        ((Get-WindowsForwarderPidPort | ForEach-Object { $_ } | Sort-Object) -join ',') | Should -BeExactly '3128,3129,3130'
        $null = Stop-WindowsCachingProxyForwarder -Port 3128 -Quiet
        $script:Stopped | Should -BeFalse
        Test-Path -LiteralPath $legacyPid | Should -BeTrue
    }
    It 'combines firewall and forwarder ports into a flat list for the port map plan' {
        $null = New-Item -ItemType Directory -Path $script:CurrentDirectory -Force
        Set-Content -LiteralPath $legacyPid -Value 12345
        Set-Content -LiteralPath (Join-Path $script:CurrentDirectory 'forwarder.3129.pid') -Value 12346
        ((Get-HyperVForwardedPort) -join ',') | Should -BeExactly '3128,3129,8080'
    }
    It 'can still stop the matching legacy worker' {
        Set-Content -LiteralPath $legacyPid -Value 12345
        $null = Stop-WindowsCachingProxyForwarder -Port 3128 -Quiet
        $script:Stopped | Should -BeTrue
        Test-Path -LiteralPath $legacyPid | Should -BeFalse
    }
    It 'leaves an unrelated pwsh process alone when a PID has been reused' {
        Set-Content -LiteralPath $legacyPid -Value 12345
        $script:Worker.CommandLine = $script:Worker.CommandLine.Replace('-Port 3128', '-Port 3129')
        $null = Stop-WindowsCachingProxyForwarder -Port 3128 -Quiet
        $script:Stopped | Should -BeFalse
    }
    It 'does not launch, stop or write state under WhatIf' {
        Set-Content -LiteralPath $legacyPid -Value 12345
        $null = Start-WindowsCachingProxyForwarder -Port 3128 -CacheIP '192.0.2.5' -WhatIf
        $script:Stopped | Should -BeFalse
        $script:Launch.Count | Should -Be 0
        Test-Path -LiteralPath $legacyPid | Should -BeTrue
        Test-Path -LiteralPath $script:CurrentDirectory | Should -BeFalse
    }
}

BeforeDiscovery {
    Import-Module (Join-Path (Split-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) -Parent) 'framework/host/Yuruna.Host.Contract.psm1') -Force -DisableNameChecking
    # The contract returns its verb list as one array object.
    $verbs = Get-YurunaHostContractCommand
    $script:ContractVerbCase = @($verbs | ForEach-Object { @{ Name = $_ } })
}

Describe 'Host contract signatures agree across providers' {
    BeforeAll {
        # Optional parameters only some providers take, each with why. A
        # shared caller must not pass one unconditionally; a new divergence
        # fails until it is listed here with its reason.
        $script:PlatformParameter = @{
            'Stop-YurunaVMForce|Deadline'                         = 'UTM: a shared deadline across its utmctl stop and poll'
            'Add-PortForwarding|RuntimeDir'                        = 'Hyper-V: the runtime folder its port-map record lives in'
            'Remove-PortForwarding|RuntimeDir'                     = 'Hyper-V: the runtime folder its port-map record lives in'
            'Get-VMIP|AddressEvidence'                       = 'Hyper-V records the results of the KVP and neighbor checks.'
            'Get-GuestReachableHostIP|SettleTimeoutSeconds' = 'Hyper-V: a just-created Hyper-V external switch needs time to take an address'
            'Get-GuestReachableHostIP|NetworkMode'          = 'UTM: shared NAT and bridged guests reach the host at different addresses'
            'Set-HostProxy|NetworkService'                  = 'UTM: macOS proxy settings are per network service'
            'Remove-HostProxy|NetworkService'               = 'UTM: macOS proxy settings are per network service'
            'Invoke-VirtualizationProbe|Corroborate'     = 'UTM: the lifecycle-verb probe the pre-cycle gate asks for'
            'Invoke-VirtualizationProbe|DialogWindowSeconds' = 'UTM: the consent-dialog window of the lifecycle probe'
            'Invoke-VirtualizationProbe|RecordedAutomationSubject' = 'UTM: the Apple Events subject recorded at setup'
            'Invoke-VirtualizationProbe|IncludeInventory' = 'UTM: the VM listing the probe can return'
            'Invoke-VirtualizationProbe|LifecycleProbe'  = 'UTM: the lifecycle-verb probe the pre-cycle gate asks for'
            'Invoke-VirtualizationProbe|LifecycleProbePrefix' = 'UTM: the VM names the lifecycle probe may use'
            'Invoke-VirtualizationProbe|LifecycleRetryWindowSeconds' = 'UTM: the retry window of the lifecycle probe'
        }
        $script:Signature = @{}
        $verbs = Get-YurunaHostContractCommand
        foreach ($provider in $script:ProviderSources.Keys) {
            foreach ($name in $verbs) {
                $definition = $script:ProviderSources[$provider].Ast.Find({ param($node)
                        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true)
                $parameters = @{}
                foreach ($parameter in @($definition.Body.ParamBlock.Parameters | Where-Object { $_ })) {
                    $mandatory = [bool]($parameter.Attributes | Where-Object {
                            $_.TypeName.Name -eq 'Parameter' -and @($_.NamedArguments.ArgumentName) -contains 'Mandatory' })
                    $parameters[$parameter.Name.VariablePath.UserPath] = @{ Mandatory = $mandatory; Type = [string]$parameter.StaticType.FullName }
                }
                $script:Signature["$provider|$name"] = $parameters
            }
        }
    }
    It '<Name> takes the same mandatory parameters, of the same types, on every provider' -ForEach $script:ContractVerbCase {
        $providers = @($script:ProviderSources.Keys | Sort-Object)
        $all = @($providers | ForEach-Object { $script:Signature["$_|$Name"].Keys } | Sort-Object -Unique)
        foreach ($parameter in $all) {
            $rows = @($providers | ForEach-Object { $script:Signature["$_|$Name"][$parameter] })
            $present = @($rows | Where-Object { $_ })
            if ($present.Count -lt $providers.Count) {
                $script:PlatformParameter.ContainsKey("$Name|$parameter") | Should -BeTrue -Because "-$parameter of $Name exists on only some providers and is not a listed platform parameter"
                @($present | Where-Object { $_.Mandatory }).Count | Should -Be 0 -Because "a parameter only some providers take cannot be mandatory ($Name -$parameter)"
                continue
            }
            @($present | ForEach-Object { $_.Mandatory } | Sort-Object -Unique).Count | Should -Be 1 -Because "$Name -$parameter is mandatory on some providers only"
            @($present | ForEach-Object { $_.Type } | Sort-Object -Unique).Count | Should -Be 1 -Because "$Name -$parameter has different types across providers"
        }
    }
    It 'uses an optional table for the Hyper-V address checks' {
        $parameter = $script:Signature['windows.hyper-v|Get-VMIP'].AddressEvidence
        $parameter.Type | Should -Be ([hashtable].FullName)
        $parameter.Mandatory | Should -BeFalse
    }
    It 'lists only platform parameters that still exist' {
        foreach ($key in $script:PlatformParameter.Keys) {
            $name, $parameter = $key -split '\|'
            @($script:ProviderSources.Keys | Where-Object { $script:Signature["$_|$name"].ContainsKey($parameter) }).Count | Should -BeGreaterThan 0 -Because "$key is listed but no provider takes it"
        }
    }
}
