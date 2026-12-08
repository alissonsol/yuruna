<#PSScriptInfo
.VERSION 2026.12.07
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
        $script:builderId = '42abc1234567890123456789abcd1234'
        $script:otherId = '42abc1234567890123456789abcd5678'
        $script:status = @{
            pool = 'lab-west'
            hosts = @(
                @{ hostId = $script:otherId; reachable = $true; baseUrl = 'http://192.0.2.20:8080' }
                @{ hostId = $script:builderId; reachable = $true; baseUrl = 'http://192.0.2.10:8180' }
            )
        }
        $script:registry = @{
            pool = 'lab-west'
            areas = @{
                'pool-control-service' = @{ target = 'http://192.0.2.92:8085/'; suppressed = $false }
                'download-agent-service' = @{ target = 'http://192.0.2.93'; suppressed = $false }
                'stash-service' = @{ target = 'http://192.0.2.94'; suppressed = $false }
            }
            services = @(@{ area = 'caching-proxy-service'; target = 'http://192.0.2.90:9310'; hostId = $script:builderId; suppressed = $false })
        }
        $script:unavailableManagement = $false
        $script:olderAggregator = $false
        Mock -ModuleName Test.SyzygyDiscovery Invoke-RestMethod {
            switch ($Uri.AbsolutePath) {
                '/api/v1/pool-status' {
                    if ($script:olderAggregator -and $Uri.Scheme -eq 'https') { throw 'older HTTP listener' }
                    return $script:status
                }
                '/api/v1/extension-hosts' { return $script:registry }
                '/api/hostinfo' {
                    if ($script:unavailableManagement) { throw 'management port is not forwarded' }
                    return @{ ok = $true; localHostId = $script:builderId }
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
        $lab.ReferenceHostId | Should -BeExactly $script:builderId
        $lab.StatusPort | Should -Be 8180
        $lab.PoolControlBaseUrl | Should -BeExactly 'http://192.0.2.92:8085'
        $lab.DownloadAgentBaseUrl | Should -BeExactly 'http://192.0.2.93'
        $lab.StashBaseUrl | Should -BeExactly 'http://192.0.2.94'
        $lab.PoolConfigurationGitUrl | Should -BeExactly 'https://cache.example:8443/pool-configuration.git'
        Should -Invoke Invoke-RestMethod -ModuleName Test.SyzygyDiscovery -Times 3 -Exactly -ParameterFilter {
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
        $lab.ReferenceHostId | Should -BeExactly $script:builderId
        Should -Invoke Invoke-RestMethod -ModuleName Test.SyzygyDiscovery -Times 1 -Exactly -ParameterFilter {
            $Uri.Scheme -eq 'http' -and $Uri.AbsolutePath -eq '/api/v1/extension-hosts' -and -not $SkipCertificateCheck
        }
    }

    It 'keeps IPv6 authorities bracketed and returns a bare reference address' {
        $script:status.hosts[1].baseUrl = 'http://[2001:db8::10]:8180'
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
        $script:registry.services += @{ area = 'caching-proxy-service'; target = 'http://192.0.2.91:9310'; hostId = $script:otherId; suppressed = $false }
        { Get-YurunaSyzygyLab -Address '192.0.2.90' } | Should -Throw '*did not identify the host*'
    }

    It 'refuses a builder status address pointing to loopback' {
        $script:status.hosts[1].baseUrl = 'http://127.0.0.1:8080'
        { Get-YurunaSyzygyLab -Address '192.0.2.90' } | Should -Throw '*points to this machine*'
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

Describe 'Syzygy lab code discovery' {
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
        { Get-YurunaSyzygyLabToken -Lab $script:lab } | Should -Throw '*unique, fresh lab code*'
    }

    It 'accepts any pool label for a lab named only by its proxy, and still requires one code' {
        $own = @{ ProxyBaseUrl = 'http://192.0.2.90' }
        $script:series = @(@{ metric = @{ pool = 'default'; token = 'own042' } })
        Get-YurunaSyzygyLabToken -Lab $own | Should -BeExactly 'own042'
        $script:series += @{ metric = @{ pool = 'lab-east'; token = 'east42' } }
        { Get-YurunaSyzygyLabToken -Lab $own } | Should -Throw '*unique, fresh lab code*'
    }

    It 'rejects an empty dashboard code result' {
        $script:series = @()
        { Get-YurunaSyzygyLabToken -Lab $script:lab } | Should -Throw '*unique, fresh lab code*'
    }

    It 'keeps any lab code embedded in a failed response out of the error' {
        Mock -ModuleName Test.SyzygyDiscovery Invoke-RestMethod { throw 'dashboard response included west42' }
        { Get-YurunaSyzygyLabToken -Lab $script:lab } | Should -Throw -ExpectedMessage 'Could not read the Syzygy dashboard lab code at*'
        try { Get-YurunaSyzygyLabToken -Lab $script:lab } catch { $_.Exception.Message | Should -Not -Match 'west42' }
    }
}
