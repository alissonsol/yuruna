<#PSScriptInfo
.VERSION 2026.12.14
.GUID 426320d8-dc62-428b-b9cf-8db7e3184dd2
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test syzygy lab pool discovery
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
.ICONURI
.EXTERNALMODULEDEPENDENCIES Pester
.REQUIREDSCRIPTS
.EXTERNALSCRIPTDEPENDENCIES
.RELEASENOTES
.PRIVATEDATA
#>

#requires -version 7

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'Test.SyzygyDiscovery.psm1') -Force
}

Describe 'Syzygy lab discovery' {
    BeforeEach {
        $script:builderID = '42abc1234567890123456789abcd1234'
        $script:otherID = '42abc1234567890123456789abcd5678'
        $script:status = @{
            pool = 'lab-west'
            hosts = @(
                @{ hostID = $script:otherID; reachable = $true; baseUrl = 'http://192.0.2.20:8080' }
            )
        }
        # The Syzygy is not a pool host: the aggregator reports it apart.
        $script:syzygy = @{ configured = $true; reachable = $true; hostID = $script:builderID; baseUrl = 'http://192.0.2.10:8180' }
        $script:registry = @{
            pool = 'lab-west'
            areas = @{
                'pool-control-service' = @{ target = 'http://192.0.2.92:8085/'; suppressed = $false }
                'download-agent-service' = @{ target = 'http://192.0.2.93'; suppressed = $false }
                'stash-service' = @{ target = 'http://192.0.2.94'; suppressed = $false }
            }
            services = @(@{ area = 'caching-proxy-service'; target = 'http://192.0.2.90:9310'; hostID = $script:builderID; suppressed = $false })
        }
        $script:unavailableManagement = $false
        $script:olderAggregator = $false
        $script:labTokens = @(@{ metric = @{ pool = 'lab-west'; token = 'west42' } })
        Mock -ModuleName Test.SyzygyDiscovery Invoke-RestMethod {
            switch ($Uri.AbsolutePath) {
                '/api/v1/pool-status' {
                    if ($script:olderAggregator -and $Uri.Scheme -eq 'https') { throw 'older HTTP listener' }
                    return $script:status
                }
                '/api/v1/extension-hosts' { return $script:registry }
                '/api/v1/syzygy' { return $script:syzygy }
                '/api/hostinfo' {
                    if ($script:unavailableManagement) { throw 'management port is not forwarded' }
                    return @{ ok = $true; localHostId = $script:builderID }
                }
                '/api/datasources/proxy/uid/yuruna-prometheus/api/v1/query' {
                    return @{ status = 'success'; data = @{ resultType = 'vector'; result = $script:labTokens } }
                }
                default { throw "Unexpected test route $Uri" }
            }
        }
    }

    It 'resolves the builder by host ID and keeps services on their advertised addresses' {
        $lab = Get-YurunaSyzygyLab -Address 'https://cache.example:8443/'
        $lab.ProxyAddress | Should -BeExactly 'cache.example'
        $lab.ProxyBaseUrl | Should -BeExactly 'https://cache.example:8443'
        $lab.AggregatorBaseUrl | Should -BeExactly 'https://cache.example:9400'
        $lab.GrafanaBaseUrl | Should -BeExactly 'http://cache.example:3000'
        $lab.ReferenceHost | Should -BeExactly '192.0.2.10'
        $lab.ReferenceHostId | Should -BeExactly $script:builderID
        $lab.ReferencePort | Should -Be 8180
        $lab.PoolControlBaseUrl | Should -BeExactly 'http://192.0.2.92:8085'
        $lab.DownloadAgentBaseUrl | Should -BeExactly 'http://192.0.2.93'
        $lab.StashBaseUrl | Should -BeExactly 'http://192.0.2.94'
        $lab.PoolConfigurationGitUrl | Should -BeExactly 'https://cache.example:8443/pool-configuration.git'
        Should -Invoke Invoke-RestMethod -ModuleName Test.SyzygyDiscovery -Times 4 -Exactly -ParameterFilter {
            $Method -eq 'Get' -and $NoProxy -and $MaximumRedirection -eq 0 -and $TimeoutSec -eq 5 -and $Uri.Host -eq 'cache.example'
        }
        Should -Invoke Invoke-RestMethod -ModuleName Test.SyzygyDiscovery -Times 1 -Exactly -ParameterFilter {
            $Uri.Port -eq 9310 -and $Uri.AbsolutePath -eq '/api/hostinfo' -and -not $SkipCertificateCheck
        }
    }

    It 'uses the sole advertised cache when the management port is absent on an HTTP lab' {
        $script:unavailableManagement = $true
        $script:olderAggregator = $true
        $lab = Get-YurunaSyzygyLab -Address '192.0.2.90'
        $lab.ProxyBaseUrl | Should -BeExactly 'http://192.0.2.90'
        $lab.AggregatorBaseUrl | Should -BeExactly 'http://192.0.2.90:9400'
        $lab.ReferenceHostId | Should -BeExactly $script:builderID
        Should -Invoke Invoke-RestMethod -ModuleName Test.SyzygyDiscovery -Times 1 -Exactly -ParameterFilter {
            $Uri.Scheme -eq 'http' -and $Uri.AbsolutePath -eq '/api/v1/extension-hosts' -and -not $SkipCertificateCheck
        }
    }

    It 'keeps IPv6 authorities bracketed and returns a bare reference address' {
        $script:syzygy.baseUrl = 'http://[2001:db8::10]:8180'
        $lab = Get-YurunaSyzygyLab -Address '2001:db8::90'
        $lab.ProxyAddress | Should -BeExactly '2001:db8::90'
        $lab.ProxyBaseUrl | Should -BeExactly 'http://[2001:db8::90]'
        $lab.AggregatorBaseUrl | Should -BeExactly 'https://[2001:db8::90]:9400'
        $lab.ReferenceHost | Should -BeExactly '2001:db8::10'
        $lab.ReferenceBaseUrl | Should -BeExactly 'http://[2001:db8::10]:8180'
    }

    It 'extracts the dashboard origin from a copied <Route> line' -ForEach @(
        @{ Route = 'LAN-direct'; Line = 'Lab dashboard (LAN-direct cache VM): http://192.0.2.90/'; Origin = 'http://192.0.2.90' }
        @{ Route = 'forwarded'; Line = '  Lab dashboard (via the host port forwarder): http://cache.example/'; Origin = 'http://cache.example' }
        @{ Route = 'cache-only'; Line = 'Lab dashboard (cache VM address): http://[2001:db8::90]/'; Origin = 'http://[2001:db8::90]' }
        @{ Route = 'Syzygy-prefixed'; Line = 'Syzygy Lab dashboard (LAN-direct cache VM): https://cache.example:8443/'; Origin = 'https://cache.example:8443' }
    ) {
        (Get-YurunaSyzygyLab -Address $Line).ProxyBaseUrl | Should -BeExactly $Origin
    }

    It 'extracts the origin when the dashboard formatter changes its label' {
        Mock -ModuleName Test.SyzygyDiscovery Get-YurunaSyzygyDashboardLabel { 'Lab landing page (direct connection)' }
        $lab = Get-YurunaSyzygyLab -Address 'Lab landing page (direct connection): http://192.0.2.90/'
        $lab.ProxyBaseUrl | Should -BeExactly 'http://192.0.2.90'
    }

    It 'refuses input that is not a remote origin before making any requests' -ForEach @(
        @{ Address = 'http://operator:secret@cache.example' }
        @{ Address = 'http://cache.example/settings' }
        @{ Address = 'http://cache.example?mode=lab' }
        @{ Address = 'ftp://cache.example' }
        @{ Address = '127.0.0.1' }
        @{ Address = 'http://[::ffff:127.0.0.1]' }
        @{ Address = 'Lab dashboard (LAN-direct cache VM): http://cache.example/settings' }
        @{ Address = 'Lab dashboard (via the host port forwarder): http://127.0.0.1/' }
    ) {
        { Get-YurunaSyzygyLab -Address $Address } | Should -Throw
        Should -Invoke Invoke-RestMethod -ModuleName Test.SyzygyDiscovery -Times 0 -Exactly
    }

    It 'refuses to guess which cache builder to use when the registry advertises more than one' {
        $script:unavailableManagement = $true
        $script:registry.services += @{ area = 'caching-proxy-service'; target = 'http://192.0.2.91:9310'; hostID = $script:otherID; suppressed = $false }
        { Get-YurunaSyzygyLab -Address '192.0.2.90' } | Should -Throw '*did not identify the host*'
    }

    It 'refuses a builder Syzygy service address pointing to loopback' {
        $script:syzygy.baseUrl = 'http://127.0.0.1:8081'
        { Get-YurunaSyzygyLab -Address '192.0.2.90' } | Should -Throw '*points to this machine*'
    }

    It 'accepts this machine''s addresses only when the Syzygy reads its own lab' {
        $script:syzygy.baseUrl = 'http://127.0.0.1:8081'
        $script:registry.areas['pool-control-service'].target = 'http://127.0.0.1:8091'
        $lab = Get-YurunaSyzygyLab -Address '127.0.0.1' -AllowThisMachine
        $lab.ReferenceBaseUrl | Should -BeExactly 'http://127.0.0.1:8081'
        $lab.PoolControlBaseUrl | Should -BeExactly 'http://127.0.0.1:8091'
        $lab.ProxyBaseUrl | Should -BeExactly 'http://127.0.0.1'
    }

    It 'refuses a Syzygy entry that is <Case>, and says why' -ForEach @(
        @{ Case = 'not configured'; Field = 'configured'; Value = $false; Reason = '*names no Syzygy service address*' }
        @{ Case = 'unreachable'; Field = 'reachable'; Value = $false; Reason = '*has not read http://192.0.2.10:8180 yet*' }
        @{ Case = 'another machine'; Field = 'hostID'; Value = '42abc1234567890123456789abcd5678'; Reason = '*answers as host 42abc1234567890123456789abcd5678, not host 42abc1234567890123456789abcd1234*' }
        @{ Case = 'without an address'; Field = 'baseUrl'; Value = ''; Reason = '*reports no Syzygy service address*' }
    ) {
        Mock -ModuleName Test.SyzygyDiscovery Start-Sleep {}
        $script:syzygy[$Field] = $Value
        { Get-YurunaSyzygyLab -Address '192.0.2.90' -SyzygyWaitSeconds 0 } | Should -Throw '*does not reach the Syzygy service*'
        { Get-YurunaSyzygyLab -Address '192.0.2.90' -SyzygyWaitSeconds 0 } | Should -Throw $Reason
        Should -Invoke Start-Sleep -ModuleName Test.SyzygyDiscovery -Times 0 -Exactly
    }

    It 'reports the aggregator''s last error on one bounded line' {
        Mock -ModuleName Test.SyzygyDiscovery Start-Sleep {}
        $script:syzygy.reachable = $false
        $script:syzygy.lastError = "Get `"http://192.0.2.10:8180/syzygy.json`": dial tcp 192.0.2.10:8180: connect: connection refused`r`nnext line" + ('x' * 300)
        $failure = { Get-YurunaSyzygyLab -Address '192.0.2.90' -SyzygyWaitSeconds 0 } | Should -Throw -PassThru
        $failure.Exception.Message | Should -BeLike '*its last read of http://192.0.2.10:8180 failed (Get "http://192.0.2.10:8180/syzygy.json": dial tcp*connection refused  next line*...). Run Start-Syzygy.ps1 on that host.'
        $failure.Exception.Message | Should -Not -Match '[\r\n]'
        $failure.Exception.Message | Should -Not -Match 'x{201}'
    }

    It 'waits for the aggregator to confirm a Syzygy service it has not read yet' {
        Mock -ModuleName Test.SyzygyDiscovery Start-Sleep {}
        $script:reads = 0
        Mock -ModuleName Test.SyzygyDiscovery Invoke-RestMethod -ParameterFilter { $Uri.AbsolutePath -eq '/api/v1/syzygy' } {
            $script:reads++
            if ($script:reads -le 2) { return @{ configured = $true; reachable = $false; hostID = ''; baseUrl = 'http://192.0.2.10:8180'; lastError = '' } }
            return $script:syzygy
        }
        $lab = Get-YurunaSyzygyLab -Address '192.0.2.90' -InformationVariable waited
        $lab.ReferenceBaseUrl | Should -BeExactly 'http://192.0.2.10:8180'
        $script:reads | Should -Be 3
        Should -Invoke Start-Sleep -ModuleName Test.SyzygyDiscovery -Times 2 -Exactly
        @($waited).Count | Should -Be 1 -Because 'one line tells the operator why setup pauses'
        "$waited" | Should -BeLike 'Waiting up to 90 s for the Syzygy aggregator to confirm the Syzygy service: it has not read http://192.0.2.10:8180 yet.'
    }

    It 'gives up after the wait with the reason the aggregator still reports' {
        Mock -ModuleName Test.SyzygyDiscovery Start-Sleep {}
        $script:syzygy.reachable = $false
        $script:syzygy.lastError = 'context deadline exceeded'
        { Get-YurunaSyzygyLab -Address '192.0.2.90' -SyzygyWaitSeconds 12 } |
            Should -Throw '*its last read of http://192.0.2.10:8180 failed (context deadline exceeded)*'
        # 12 s at one read every 5 s: the first read and three more.
        Should -Invoke Start-Sleep -ModuleName Test.SyzygyDiscovery -Times 3 -Exactly
        Should -Invoke Invoke-RestMethod -ModuleName Test.SyzygyDiscovery -Times 4 -Exactly -ParameterFilter { $Uri.AbsolutePath -eq '/api/v1/syzygy' }
    }

    It 'never takes the reference host from a pool host row' {
        $script:status.hosts += @{ hostID = $script:builderID; reachable = $true; baseUrl = 'http://192.0.2.11:8080' }
        (Get-YurunaSyzygyLab -Address '192.0.2.90').ReferenceHost | Should -BeExactly '192.0.2.10'
    }

    It 'reports no download-agent address when the service is <State>' -ForEach @(
        @{ State = 'absent' }
        @{ State = 'suppressed' }
    ) {
        if ($State -eq 'absent') { $script:registry.areas.Remove('download-agent-service') }
        else { $script:registry.areas['download-agent-service'].suppressed = $true }
        $lab = Get-YurunaSyzygyLab -Address '192.0.2.90'
        $lab.DownloadAgentBaseUrl | Should -BeExactly ''
        $lab.PoolControlBaseUrl | Should -BeExactly 'http://192.0.2.92:8085'
    }
}

Describe 'Syzygy lab readiness for joining hosts' {
    BeforeEach {
        $script:builderID = '42abc1234567890123456789abcd1234'
        $script:reads = 0
        # The Syzygy reads its own lab: its Syzygy service is this machine.
        $script:syzygy = @{ configured = $true; reachable = $true; hostID = $script:builderID; baseUrl = 'http://127.0.0.1:8081' }
        $script:registry = @{
            pool = 'lab-west'
            areas = @{
                'pool-control-service' = @{ target = 'http://192.0.2.92'; suppressed = $false }
                'download-agent-service' = @{ target = 'http://192.0.2.93'; suppressed = $false }
                'stash-service' = @{ target = 'http://192.0.2.94'; suppressed = $false }
            }
            services = @()
        }
        $script:labTokens = @(@{ metric = @{ pool = 'lab-west'; token = 'west42' } })
        Mock -ModuleName Test.SyzygyDiscovery Start-Sleep {}
        Mock -ModuleName Test.SyzygyDiscovery Invoke-RestMethod {
            switch ($Uri.AbsolutePath) {
                '/api/v1/pool-status' { $script:reads++; return @{ pool = 'lab-west'; hosts = @() } }
                '/api/v1/extension-hosts' { return $script:registry }
                '/api/v1/syzygy' { return $script:syzygy }
                '/api/hostinfo' { return @{ ok = $true; localHostId = $script:builderID } }
                '/api/datasources/proxy/uid/yuruna-prometheus/api/v1/query' {
                    return @{ status = 'success'; data = @{ resultType = 'vector'; result = $script:labTokens } }
                }
                default { throw "Unexpected test route $Uri" }
            }
        }
    }

    It 'returns the lab once a joining host''s discovery and the lab token both succeed' {
        $lab = Wait-YurunaSyzygyLabDiscoverable -Address 'Lab dashboard (LAN-direct cache VM): http://192.0.2.90/' -RequiredService 'stash-service', 'download-agent-service'
        $lab.ReferenceBaseUrl | Should -BeExactly 'http://127.0.0.1:8081'
        $lab.StashBaseUrl | Should -BeExactly 'http://192.0.2.94'
        Should -Invoke Start-Sleep -ModuleName Test.SyzygyDiscovery -Times 0 -Exactly
        Should -Invoke Invoke-RestMethod -ModuleName Test.SyzygyDiscovery -Times 1 -Exactly -ParameterFilter { $Uri.Port -eq 3000 }
    }

    It 'waits for <Case>' -ForEach @(
        @{ Case = 'the aggregator to confirm the Syzygy service'; Arrange = { $script:syzygy.reachable = $false; $script:syzygy.lastError = 'connection refused' } }
        @{ Case = 'a started service to enter the registry'; Arrange = { $script:registry.areas.Remove('stash-service') } }
        @{ Case = 'the pool control service to enter the registry'; Arrange = { $script:registry.areas.Remove('pool-control-service') } }
        @{ Case = 'a fresh lab token on the dashboard'; Arrange = { $script:labTokens = @() } }
    ) {
        $savedSyzygy = $script:syzygy.Clone(); $savedRegistry = $script:registry.areas.Clone(); $savedTokens = $script:labTokens
        . $Arrange
        Mock -ModuleName Test.SyzygyDiscovery Start-Sleep {
            # Ready after the second read.
            $script:syzygy = $savedSyzygy; $script:registry.areas = $savedRegistry; $script:labTokens = $savedTokens
        }
        $lab = Wait-YurunaSyzygyLabDiscoverable -Address '192.0.2.90' -RequiredService 'stash-service' -TimeoutSeconds 60
        $lab.PoolName | Should -BeExactly 'lab-west'
        $script:reads | Should -Be 2
        Should -Invoke Start-Sleep -ModuleName Test.SyzygyDiscovery -Times 1 -Exactly
    }

    It 'fails after the timeout with the last reason: <Case>' -ForEach @(
        @{ Case = 'unconfirmed service'; Arrange = { $script:syzygy.reachable = $false; $script:syzygy.lastError = 'connection refused' }; Reason = '*its last read of http://127.0.0.1:8081 failed (connection refused)*' }
        @{ Case = 'missing services'; Arrange = { $script:registry.areas.Remove('stash-service'); $script:registry.areas.Remove('download-agent-service') }; Reason = '*the service registry does not list stash-service or download-agent-service yet' }
        @{ Case = 'another Syzygy'; Arrange = { $script:syzygy.baseUrl = 'http://192.0.2.10:8081' }; Reason = '*the aggregator names the Syzygy service at http://192.0.2.10:8081, not this machine' }
        @{ Case = 'no lab token'; Arrange = { $script:labTokens = @() }; Reason = '*unique, fresh lab token*' }
    ) {
        . $Arrange
        $failure = { Wait-YurunaSyzygyLabDiscoverable -Address '192.0.2.90' -RequiredService 'stash-service', 'download-agent-service' -TimeoutSeconds 25 } | Should -Throw -PassThru
        $failure.Exception.Message | Should -BeLike 'Joining hosts cannot discover this lab after 25 s: *'
        $failure.Exception.Message | Should -BeLike $Reason
        # 25 s at one read every 10 s: the first read and three more.
        $script:reads | Should -Be 4
        Should -Invoke Start-Sleep -ModuleName Test.SyzygyDiscovery -Times 3 -Exactly
    }

    It 'ignores services that did not start' {
        $script:registry.areas.Remove('stash-service')
        $script:registry.areas.Remove('download-agent-service')
        (Wait-YurunaSyzygyLabDiscoverable -Address '192.0.2.90' -TimeoutSeconds 0).StashBaseUrl | Should -BeExactly ''
    }
}

Describe 'Syzygy lab token discovery' {
    BeforeEach {
        $script:lab = @{ ProxyBaseUrl = 'http://192.0.2.90'; PoolName = 'lab-west' }
        $script:series = @(
            @{ metric = @{ pool = 'lab-east'; token = 'east42' } }
            @{ metric = @{ pool = 'lab-west'; token = 'west42' } }
        )
        Mock -ModuleName Test.SyzygyDiscovery Invoke-RestMethod {
            return @{ status = 'success'; data = @{ resultType = 'vector'; result = $script:series } }
        }
    }

    It 'uses the selected cache dashboard and filters for a fresh sample from the selected lab' {
        Get-YurunaSyzygyLabToken -Lab $script:lab | Should -BeExactly 'west42'
        Should -Invoke Invoke-RestMethod -ModuleName Test.SyzygyDiscovery -Times 1 -Exactly -ParameterFilter {
            $Uri.Host -eq '192.0.2.90' -and $Uri.Port -eq 3000 -and $MaximumRedirection -eq 0 -and $NoProxy -and
            $Uri.AbsolutePath -eq '/api/datasources/proxy/uid/yuruna-prometheus/api/v1/query' -and
            [uri]::UnescapeDataString($Uri.Query) -ceq '?query=timestamp(yuruna_pool_lab_token) > time() - 90'
        }
    }

    It 'rejects an ambiguous current code in the selected lab' {
        $script:series += @{ metric = @{ pool = 'lab-west'; token = 'west43' } }
        { Get-YurunaSyzygyLabToken -Lab $script:lab } | Should -Throw '*unique, fresh lab token*'
    }

    It 'accepts any pool label for a lab named only by its proxy, and still requires one code' {
        $own = @{ ProxyBaseUrl = 'http://192.0.2.90' }
        $script:series = @(@{ metric = @{ pool = 'default'; token = 'own042' } })
        Get-YurunaSyzygyLabToken -Lab $own | Should -BeExactly 'own042'
        $script:series += @{ metric = @{ pool = 'lab-east'; token = 'east42' } }
        { Get-YurunaSyzygyLabToken -Lab $own } | Should -Throw '*unique, fresh lab token*'
    }

    It 'rejects an empty dashboard code result' {
        $script:series = @()
        { Get-YurunaSyzygyLabToken -Lab $script:lab } | Should -Throw '*unique, fresh lab token*'
    }

    It 'keeps any lab token embedded in a failed response out of the error' {
        Mock -ModuleName Test.SyzygyDiscovery Invoke-RestMethod { throw 'dashboard response included west42' }
        { Get-YurunaSyzygyLabToken -Lab $script:lab } | Should -Throw -ExpectedMessage 'Could not read the lab token from the Yuruna hosts dashboard at*'
        try { Get-YurunaSyzygyLabToken -Lab $script:lab } catch { $_.Exception.Message | Should -Not -Match 'west42' }
    }
}
