<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42078042-0ea1-4de8-bb69-d88309b26736
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test pool aggregator extension stash discovery pester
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
    Guard: a host finds the pool's services by asking the pool, and never turns
    a pool that cannot answer into an error.
.DESCRIPTION
    A host that needs the stash service usually does not run it: the service
    lives on another host, often another subnet, at an address DHCP may change.
    The pool already collects that address -- every extension service announces
    itself to the aggregator, which is what fills the dashboard's Extension
    hosts panel -- so the host reads it back, and knowing the caching-proxy-service
    address is enough to locate everything else. The alternative, a hard-coded
    literal, is correct only until the service moves, and then a cycle spends
    its whole timeout budget on a machine that no longer exists.

    The lookup is behavioral here, against a local listener speaking the
    aggregator's answers: what matters is that each failure shape -- no pool, an
    area nobody serves, a collector too old to know the route, a dead socket --
    collapses to '' (or an empty list) rather than throwing into a cycle. The
    resolver wiring is checked at source level.
    Run: Invoke-Pester -Path framework/runner/modules/Test.PoolExtensionLookup.Tests.ps1
#>

BeforeAll {
$here          = Split-Path -Parent $PSCommandPath
$testRoot      = Split-Path -Parent $here
$aggregatorPsm = Join-Path $testRoot 'extension' -AdditionalChildPath 'pool-aggregator-service', 'default.psm1'
$script:stashPsm      = Join-Path $testRoot 'extension' -AdditionalChildPath 'stash-service', 'default.psm1'

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

Import-Module $aggregatorPsm -Force -Global -DisableNameChecking
# The framework-level client entry point. Imported with the aggregator's reader
# already in scope, which is also how a cycle has it -- so the lookup uses that
# reader instead of re-importing the area through the YAML config.
Import-Module (Join-Path $here 'Test.Extension.psm1') -Force -Global -DisableNameChecking

function Get-FunctionAst {
    param([string]$Path, [string]$Name)
    return Get-YurunaTestFunctionAst -Path $Path -FunctionName $Name
}

# One loopback responder answering a single request with this status and a
# JSON body, the shape of the aggregator's extension-host route.
function Start-PoolResponder {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test fixture: starts a loopback responder each case stops itself.')]
    param([int]$StatusCode, [string]$Body)
    return Start-YurunaTestHttpResponder -Reply (New-YurunaTestHttpReply -StatusCode $StatusCode -Body $Body -ContentType 'application/json')
}

}

Describe 'pool-extension-lookup' {
    It 'bypasses ambient proxies when asking the LAN aggregator' {
        Mock Invoke-WebRequest -ModuleName default {
            return [pscustomobject]@{ StatusCode = 200; Content = '{"host":"192.168.7.227"}' }
        }
        Assert-Equal '192.168.7.227' (Get-PoolExtensionHostFrom -BaseUrl 'https://192.168.7.42:9400' -Area 'stash-service')
        Should -Invoke Invoke-WebRequest -ModuleName default -Times 1 -Exactly -ParameterFilter { $NoProxy }
    }


    It 'returns the address the pool reports for an area' {
        $bound = Start-PoolResponder -StatusCode 200 `
            -Body '{"area":"stash-service","host":"192.168.7.227","target":"http://192.168.7.227","source":"announce"}'
        try {
            $resolved = Get-PoolExtensionHostFrom -BaseUrl $bound.BaseUrl -Area 'stash-service' -TimeoutSeconds 5
            # The bare host, not the URL: callers compose an http probe, an scp
            # target, a guest env value.
            Assert-True ($resolved -eq '192.168.7.227') "expected 192.168.7.227, got '$resolved'"
        } finally { $null = Stop-YurunaTestHttpResponder $bound }
    }

    It 'returns nothing when the pool serves no host for the area' {
        $bound = Start-PoolResponder -StatusCode 404 -Body 'no live host for that extension area'
        try {
            $resolved = Get-PoolExtensionHostFrom -BaseUrl $bound.BaseUrl -Area 'stash-service' -TimeoutSeconds 5
            Assert-True ($resolved -eq '') "expected '' for a 404, got '$resolved'"
        } finally { $null = Stop-YurunaTestHttpResponder $bound }
    }

    It 'returns nothing against a collector too old to know the route' {
        # An aggregator built before this endpoint answers the Go mux's own 404.
        # Same practical outcome as "no live host" -- the caller falls back --
        # so it must not surface as an error either.
        $bound = Start-PoolResponder -StatusCode 404 -Body '404 page not found'
        try {
            $resolved = Get-PoolExtensionHostFrom -BaseUrl $bound.BaseUrl -Area 'stash-service' -TimeoutSeconds 5
            Assert-True ($resolved -eq '') "expected '' from an old collector, got '$resolved'"
        } finally { $null = Stop-YurunaTestHttpResponder $bound }
    }

    It 'returns nothing, without throwing, when the aggregator is not there' {
        # The pool host is down / unreachable: a port nothing is listening on.
        $dead  = "http://127.0.0.1:$(Get-YurunaTestFreePort)"
        $resolved = Get-PoolExtensionHostFrom -BaseUrl $dead -Area 'stash-service' -TimeoutSeconds 3
        Assert-True ($resolved -eq '') "expected '' from a dead aggregator, got '$resolved'"
    }

    It 'treats an answer with no address as no answer' {
        $bound = Start-PoolResponder -StatusCode 200 -Body '{"area":"stash-service","host":""}'
        try {
            $resolved = Get-PoolExtensionHostFrom -BaseUrl $bound.BaseUrl -Area 'stash-service' -TimeoutSeconds 5
            Assert-True ($resolved -eq '') "expected '' for an empty host field, got '$resolved'"
        } finally { $null = Stop-YurunaTestHttpResponder $bound }
    }

    It 'asks for the area it was given' {
        # The route itself is NOT a literal here: it comes from the manifest's
        # Endpoints map, which the daemon's own route constants are pinned
        # against. A second literal in this function would be one that kept
        # answering the old path after the map was corrected. So what is pinned
        # here is the query -- that the area is asked for, and escaped -- while
        # the path is pinned cross-language in Test.ExtensionArea.Tests.ps1.
        $fn = Get-FunctionAst -Path $aggregatorPsm -Name 'Get-PoolExtensionHostFrom'
        Assert-True ($fn.Extent.Text -match 'Endpoints\.ExtensionHosts') 'must take the route from the manifest, not a second literal'
        Assert-False ($fn.Extent.Text -match '/api/v1/') 'must not restate the route path'
        Assert-True ($fn.Extent.Text -match '\?area=') 'must query the aggregator by area'
        Assert-True ($fn.Extent.Text -match 'EscapeDataString') 'must escape the area into the query string'
    }
}

Describe 'extension-host address list' {

    It 'prefers the active Syzygy guest locally and preserves an explicit VM name' {
        Mock Get-PoolExtensionHost -ModuleName Test.Extension { '' }
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR', 'YURUNA_EXTENSION_HOST_STASH_SERVICE'
        function global:Get-VMIP {
            param([string]$VMName)
            if ($VMName -eq 'yuruna-stash-42') { return '192.0.2.42' }
            if ($VMName -eq 'operator-stash') { return '192.0.2.77' }
            return '192.0.2.100'
        }
        try {
            $env:YURUNA_RUNTIME_DIR = $TestDrive
            $env:YURUNA_EXTENSION_HOST_STASH_SERVICE = ''
            Set-Content -LiteralPath (Join-Path $TestDrive 'stash-service.json') -Value '{"active":true,"vmName":"yuruna-stash-42"}'
            @(Get-ExtensionHostAddress -ExtensionArea 'stash-service') | Should -Be @('192.0.2.42')
            @(Get-ExtensionHostAddress -ExtensionArea 'stash-service' -VMName 'operator-stash') | Should -Be @('192.0.2.77')
            @(Get-ExtensionHostAddress -ExtensionArea 'stash-service' -VMName '') | Should -HaveCount 0
        } finally {
            Remove-Item -LiteralPath Function:\Get-VMIP
            Restore-YurunaTestEnvironment -Saved $saved
        }
    }

    It 'does not attach a previous area response to a caught pool lookup exception' {
        Mock Invoke-WebRequest -ModuleName default {
            return [pscustomobject]@{ StatusCode = 404; Content = 'no download-agent host' }
        }
        $null = Get-PoolExtensionHostFrom -BaseUrl 'http://pool.example' -Area 'download-agent-service'
        (Get-PoolExtensionHostLastOutcome).Uri | Should -Match 'download-agent-service'
        Mock Get-PoolExtensionHost -ModuleName Test.Extension { throw 'pool URL resolution failed' }
        $addresses = @(Get-ExtensionHostAddress -ExtensionArea 'stash-service' -VMName '' -AggregatorBaseUrl 'http://pool.example')
        $addresses.Count | Should -Be 0
        $outcome = Get-ExtensionHostLastOutcome
        $outcome.Area | Should -Be 'stash-service'
        $outcome.Outcome | Should -Be 'lookup-error'
        $outcome.Detail | Should -Be 'pool URL resolution failed'
        $outcome.Uri | Should -BeNullOrEmpty
    }


    It 'answers with a list, so the caller can pick' {
        $bound = Start-PoolResponder -StatusCode 200 `
            -Body '{"area":"stash-service","host":"192.168.7.227","target":"http://192.168.7.227","source":"announce"}'
        try {
            # -VMName '': no host driver is loaded here, and pinning it off keeps
            # the test about the list rather than about Get-VMIP's absence.
            $addresses = @(Get-ExtensionHostAddress -ExtensionArea 'stash-service' -VMName '' `
                -AggregatorBaseUrl $bound.BaseUrl -TimeoutSeconds 5)
            Assert-True ($addresses.Count -eq 1) "expected one address, got $($addresses.Count)"
            Assert-True ($addresses[0] -eq '192.168.7.227') "expected 192.168.7.227, got '$($addresses[0])'"
        } finally { $null = Stop-YurunaTestHttpResponder $bound }
    }

    It 'answers with an empty list, not $null, when nothing knows the area' {
        # An empty list is the whole point of the contract: the caller counts it
        # and moves on to its own last resort. A $null here would make .Count
        # throw under Set-StrictMode in exactly the client scripts that call this.
        $dead  = "http://127.0.0.1:$(Get-YurunaTestFreePort)"
        $addresses = @(Get-ExtensionHostAddress -ExtensionArea 'stash-service' -VMName '' `
            -AggregatorBaseUrl $dead -TimeoutSeconds 3)
        Assert-True ($null -ne $addresses) 'the lookup must never answer $null'
        Assert-True ($addresses.Count -eq 0) "expected an empty list, got $($addresses.Count) entry/entries"
    }

    It 'puts an operator pin ahead of what it discovers' {
        $bound = Start-PoolResponder -StatusCode 200 `
            -Body '{"area":"stash-service","host":"192.168.7.227","source":"announce"}'
        $pin = Save-YurunaTestEnvironment -Name 'YURUNA_EXTENSION_HOST_STASH_SERVICE'
        $env:YURUNA_EXTENSION_HOST_STASH_SERVICE = '192.168.7.138'
        try {
            $addresses = @(Get-ExtensionHostAddress -ExtensionArea 'stash-service' -VMName '' `
                -AggregatorBaseUrl $bound.BaseUrl -TimeoutSeconds 5)
            Assert-True ($addresses.Count -eq 2) "expected pin + pool, got $($addresses -join ', ')"
            Assert-True ($addresses[0] -eq '192.168.7.138') "the pin must come first, got '$($addresses[0])'"
            Assert-True ($addresses[1] -eq '192.168.7.227') "the pool's answer must follow, got '$($addresses[1])'"
        } finally {
            Restore-YurunaTestEnvironment -Saved $pin
            $null = Stop-YurunaTestHttpResponder $bound
        }
    }

    It 'lists one address once, however many sources report it' {
        $bound = Start-PoolResponder -StatusCode 200 `
            -Body '{"area":"stash-service","host":"192.168.7.227","source":"announce"}'
        $pin = Save-YurunaTestEnvironment -Name 'YURUNA_EXTENSION_HOST_STASH_SERVICE'
        $env:YURUNA_EXTENSION_HOST_STASH_SERVICE = '192.168.7.227'
        try {
            $addresses = @(Get-ExtensionHostAddress -ExtensionArea 'stash-service' -VMName '' `
                -AggregatorBaseUrl $bound.BaseUrl -TimeoutSeconds 5)
            # A caller probes every entry it is given; a duplicate spends the
            # probe budget twice on one service.
            Assert-True ($addresses.Count -eq 1) "expected the duplicate collapsed, got $($addresses -join ', ')"
        } finally {
            Restore-YurunaTestEnvironment -Saved $pin
            $null = Stop-YurunaTestHttpResponder $bound
        }
    }

    It 'drops an address that cannot be composed into a URL or an scp target' {
        $pin = Save-YurunaTestEnvironment -Name 'YURUNA_EXTENSION_HOST_STASH_SERVICE'
        $env:YURUNA_EXTENSION_HOST_STASH_SERVICE = "192.168.7.138' rm -rf /"
        try {
            $addresses = @(Get-ExtensionHostAddress -ExtensionArea 'stash-service' -VMName '' `
                -AggregatorBaseUrl 'http://127.0.0.1:1' -TimeoutSeconds 2)
            Assert-True ($addresses.Count -eq 0) "expected the quoted value dropped, got $($addresses -join ', ')"
        } finally { Restore-YurunaTestEnvironment -Saved $pin }
    }
}

Describe 'pool-extension-lookup wiring' {

    It 'resolves the stash through the pool when the nearer sources are empty' {
        $fn = Get-FunctionAst -Path $script:stashPsm -Name 'Resolve-StashServiceAddress'
        Assert-True ($null -ne $fn) 'the stash resolver must exist'
        $calls = @($fn.FindAll({
            param($n)
            $n -is [System.Management.Automation.Language.CommandAst] -and
            $n.GetCommandName() -eq 'Get-DiscoveredStashServiceHost'
        }, $true))
        Assert-True ($calls.Count -ge 1) 'the resolver must consult the discovered addresses'

        # Order matters: a stash-service VM on THIS host, and the address this cycle
        # already proved answers /healthz, are both nearer than the pool's view.
        $vmIP = @($fn.FindAll({
            param($n)
            $n -is [System.Management.Automation.Language.CommandAst] -and
            $n.GetCommandName() -eq 'Get-VMIP'
        }, $true))
        $published = @($fn.FindAll({
            param($n)
            $n -is [System.Management.Automation.Language.CommandAst] -and
            $n.GetCommandName() -eq 'Get-PublishedStashServiceHost'
        }, $true))
        Assert-True ($vmIP.Count -ge 1 -and $published.Count -ge 1) 'the two nearer sources must remain'
        Assert-True ($calls[0].Extent.StartLineNumber -gt $published[0].Extent.StartLineNumber) `
            'the discovery lookup must come after the published address, not replace it'
    }

    It 're-probes the published address instead of trusting it for the whole cycle' {
        # The preflight proves the address once; a cycle then runs for tens of
        # minutes. On a lab whose service addresses come from DHCP the stash can
        # renumber inside that window, and a published address returned unprobed
        # sends a guest at an address nothing is listening on -- tens of minutes
        # into a chain, with the pool already holding the current one.
        $fn = Get-FunctionAst -Path $script:stashPsm -Name 'Resolve-StashServiceAddress'
        Assert-True ($null -ne $fn) 'the stash resolver must exist'
        $commands = @($fn.FindAll({
            param($n) $n -is [System.Management.Automation.Language.CommandAst]
        }, $true))
        $published = @($commands | Where-Object { $_.GetCommandName() -eq 'Get-PublishedStashServiceHost' })
        $probe     = @($commands | Where-Object { $_.GetCommandName() -eq 'Test-StashServiceHost' })
        $discover  = @($commands | Where-Object { $_.GetCommandName() -eq 'Get-DiscoveredStashServiceHost' })
        $republish = @($commands | Where-Object { $_.GetCommandName() -eq 'Publish-StashServiceHost' })

        Assert-True ($published.Count -ge 1) 'the resolver must still read the published address'
        Assert-True ($probe.Count -ge 1) 'the published address must be probed before it is handed out'
        Assert-True ($discover.Count -ge 1) 'the resolver must still consult the pool'
        Assert-True ($probe[0].Extent.StartLineNumber -gt $published[0].Extent.StartLineNumber) `
            'the probe must run on the address that was read back, so it must follow the read'
        Assert-True ($discover[0].Extent.StartLineNumber -gt $probe[0].Extent.StartLineNumber) `
            'a published address that no longer answers must fall through to the pool'
        # Republishing keeps the rest of the cycle on the address that answered:
        # without it every later expansion re-probes the same dead address and
        # re-runs the same discovery.
        Assert-True ($republish.Count -ge 1) 'the resolver must republish the address it fell through to'
        Assert-True ($republish[0].Extent.StartLineNumber -gt $discover[0].Extent.StartLineNumber) `
            'the republish must record the discovered address, not the rejected one'
    }

    It 'never lets a missing pool reach the caller as an error' {
        $fn = Get-FunctionAst -Path $script:stashPsm -Name 'Get-DiscoveredStashServiceHost'
        Assert-True ($null -ne $fn) 'the wrapper must exist'
        $throws = @($fn.FindAll({
            param($n) $n -is [System.Management.Automation.Language.ThrowStatementAst]
        }, $true))
        Assert-True ($throws.Count -eq 0) 'a pool that cannot answer is not an error'
        Assert-True ($fn.Extent.Text -match 'catch') 'the lookup must be wrapped against a throwing dependency'
        # The stash resolver asked the host contract already; asking again from
        # inside the framework lookup would probe an absent VM a second time.
        Assert-True ($fn.Extent.Text -match "-VMName ''") 'the wrapper must switch off the local VM source'
    }

    It 'resolves the stash by discovery and carries no hard-coded stash address' {
        # Every consumer that needs the stash, the preflight checks included,
        # goes through Resolve-StashServiceAddress. A resolver holding an address literal is
        # correct only until the stash moves, and then fails every pass on a
        # lab whose stash has simply moved.
        $fn = Get-FunctionAst -Path $script:stashPsm -Name 'Resolve-StashServiceAddress'
        Assert-True ($null -ne $fn) 'the stash resolver must exist'
        $calls = @($fn.FindAll({
            param($n)
            $n -is [System.Management.Automation.Language.CommandAst] -and
            $n.GetCommandName() -eq 'Get-DiscoveredStashServiceHost'
        }, $true))
        Assert-True ($calls.Count -ge 1) 'the resolver must consult the discovered address'
        $literals = [regex]::Matches((Get-Content -Raw $script:stashPsm), '\b\d{1,3}(\.\d{1,3}){3}\b')
        Assert-True ($literals.Count -eq 0) "no hard-coded IPv4 stash address may remain (found: $(($literals | ForEach-Object { $_.Value }) -join ', '))"
    }
    It 'can address the aggregator on a host that only configured a proxy IP' {
        # A host that USES a caching proxy it did not provision has no proxy
        # state file and only carries the env var mid-cycle; without the config
        # key it could never find the aggregator -- and those are exactly the
        # hosts whose services live elsewhere.
        $fn = Get-FunctionAst -Path (Join-Path $here 'Test.CachingProxy.psm1') -Name 'Get-PoolAggregatorSeedUrl'
        Assert-True ($null -ne $fn) 'the aggregator URL resolver must exist'
        Assert-True ($fn.Extent.Text -match 'YURUNA_CACHING_PROXY_SERVICE_IP') 'must still honor the env override'
        Assert-True ($fn.Extent.Text -match 'cachingProxyIPAddress')          'must fall back to the persistent config key'
    }
}
