<#PSScriptInfo
.VERSION 2026.12.13
.GUID 4295c2e6-31ed-4bb7-902e-162727b73349
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test pool notifier pester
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
    Pester coverage for the pure + file system parts of Test.PoolNotifier.psm1: the
    Prometheus gauge parser and its data source read (with the request mocked), the
    spool message builder, the rising-edge detector + cooldown, and the
    transport-readiness gate. The live Send-Notification delivery is
    integration-verified separately.
#>

BeforeAll {
$here = Split-Path -Parent $PSCommandPath
Import-Module (Join-Path $here 'Test.PoolNotifier.psm1') -Force -DisableNameChecking -ErrorAction SilentlyContinue
try { Import-Module powershell-yaml -Force -ErrorAction Stop } catch { Write-Warning 'powershell-yaml unavailable.' }

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

function New-TempDir {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test fixture: creates a throwaway temp directory, removed in finally; not user-facing state.')]
    [CmdletBinding()]
    param()
    return New-YurunaTestTempDir -Prefix 'pn'
}

# Pure value fixtures belong at file scope, above the first Describe: a Describe body is
# evaluated during the discovery pass and everything it declares is torn down before the
# first It runs, so a gauge parsed inside one reaches the assertion as $null. Fixtures
# that touch the file system instead go in BeforeAll/AfterAll (see below) -- those run in
# the run phase, so their setup is still standing when the It executes.
$GaugeText = @'
# HELP yuruna_pool_alert_active ...
# TYPE yuruna_pool_alert_active gauge
yuruna_pool_alert_active{pool="lab"} 1
yuruna_pool_degraded{pool="lab"} 1
yuruna_pool_healthy_fraction{pool="lab"} 0.25
yuruna_pool_healthy_threshold{pool="lab"} 0.5
yuruna_pool_members_healthy{pool="lab"} 1
yuruna_pool_members_total{pool="lab"} 4
yuruna_pool_degraded{pool="wild"} 1
yuruna_pool_healthy_fraction{pool="wild"} 0
yuruna_pool_host_status{pool="lab",hostId="42aa"} 3
'@
$script:GaugePools = ConvertFrom-PrometheusPoolGauge -MetricsText $GaugeText

$SpoolGauge = @{ pool = 'lab'; alertActive = $true; healthyFraction = 0.25; healthyThreshold = 0.5; membersHealthy = 1; membersTotal = 4 }
$script:SpoolMessage = New-PoolAlertSpoolMessage -Pool 'lab' -GaugePool $SpoolGauge -UnixSeconds 1700000000 -NowUtc '2026-01-01T00:00:00Z'

}

Describe 'ConvertFrom-PrometheusPoolGauge (parse the gating gauges)' {
    It 'parses an authored, firing pool' {
        Assert-True  $script:GaugePools['lab'].alertActive 'lab alertActive'
        Assert-True  $script:GaugePools['lab'].degraded 'lab degraded'
        Assert-Equal -Expected 0.25 -Actual $script:GaugePools['lab'].healthyFraction -Because 'lab fraction'
        Assert-Equal -Expected 0.5  -Actual $script:GaugePools['lab'].healthyThreshold -Because 'lab threshold'
        Assert-Equal -Expected 1 -Actual $script:GaugePools['lab'].membersHealthy -Because 'lab healthy'
        Assert-Equal -Expected 4 -Actual $script:GaugePools['lab'].membersTotal -Because 'lab total'
    }
    It 'treats a pool with no alert_active series as not alerting (un-authored)' {
        Assert-True  $script:GaugePools['wild'].degraded 'wild degraded gauge present'
        Assert-False $script:GaugePools['wild'].alertActive 'wild never alerts (no alert_active line)'
    }
    It 'ignores unrelated/labeled series and an empty body' {
        Assert-True (-not $script:GaugePools.ContainsKey('')) 'no empty pool key from host_status'
        Assert-Equal -Expected 0 -Actual (ConvertFrom-PrometheusPoolGauge -MetricsText '').Count -Because 'empty -> no pools'
    }
}

Describe 'New-PoolAlertSpoolMessage (message shape)' {
    It 'builds a stable id + the pool.alert event code + structured fields' {
        Assert-Equal -Expected 'pool-lab-1700000000' -Actual $script:SpoolMessage['id'] -Because 'id'
        Assert-Equal -Expected 'pool.alert' -Actual $script:SpoolMessage['eventCode'] -Because 'eventCode'
        Assert-Equal -Expected 'pool_alert_fired' -Actual $script:SpoolMessage['event'] -Because 'event'
        Assert-Equal -Expected 1 -Actual $script:SpoolMessage['membersHealthy'] -Because 'membersHealthy'
        Assert-Equal -Expected 4 -Actual $script:SpoolMessage['membersTotal'] -Because 'membersTotal'
        Assert-Equal -Expected 0 -Actual $script:SpoolMessage['attempts'] -Because 'attempts starts at 0'
        Assert-True ($script:SpoolMessage['subject'] -like "*DEGRADED*1/4*") 'subject carries the fraction'
    }
}

Describe 'Add-PoolAlertSpoolEntry (rising-edge detection + cooldown)' {
    It 'enqueues on a 0->1 edge, not while it stays 1, and clears on 1->0' {
        $root = New-TempDir
        try {
            $state = @{ pools = @{} }
            $gaugeOn  = @{ lab = @{ pool = 'lab'; alertActive = $true;  healthyFraction = 0.2; healthyThreshold = 0.5; membersHealthy = 1; membersTotal = 5 } }
            $gaugeOff = @{ lab = @{ pool = 'lab'; alertActive = $false; healthyFraction = 0.9; healthyThreshold = 0.5; membersHealthy = 5; membersTotal = 5 } }

            $n1 = Add-PoolAlertSpoolEntry -GaugeState $gaugeOn -State $state -SpoolRoot $root
            Assert-Equal -Expected 1 -Actual $n1 -Because 'rising edge enqueues one'
            Assert-True $state['pools']['lab']['lastActive'] 'lastActive latched true'
            Assert-Equal -Expected 1 -Actual (@(Get-ChildItem -LiteralPath (Join-Path $root 'outgoing') -Filter '*.json' -File).Count) -Because 'one outgoing file'

            $n2 = Add-PoolAlertSpoolEntry -GaugeState $gaugeOn -State $state -SpoolRoot $root
            Assert-Equal -Expected 0 -Actual $n2 -Because 'still-active does not re-enqueue'

            $n3 = Add-PoolAlertSpoolEntry -GaugeState $gaugeOff -State $state -SpoolRoot $root
            Assert-Equal -Expected 0 -Actual $n3 -Because 'falling edge does not enqueue'
            Assert-False $state['pools']['lab']['lastActive'] 'lastActive cleared'
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'suppresses a re-fire within the cooldown but allows it once the cooldown elapses' {
        $root = New-TempDir
        try {
            $state = @{ pools = @{} }
            $on  = @{ lab = @{ pool = 'lab'; alertActive = $true;  healthyFraction = 0.2; healthyThreshold = 0.5; membersHealthy = 1; membersTotal = 5 } }
            $off = @{ lab = @{ pool = 'lab'; alertActive = $false; healthyFraction = 0.9; healthyThreshold = 0.5; membersHealthy = 5; membersTotal = 5 } }

            Assert-Equal -Expected 1 -Actual (Add-PoolAlertSpoolEntry -GaugeState $on -State $state -SpoolRoot $root) -Because 'first fire'
            $null = Add-PoolAlertSpoolEntry -GaugeState $off -State $state -SpoolRoot $root  # clear
            # Re-rise immediately: default 900s cooldown suppresses it (absorbs aggregator restart flap).
            Assert-Equal -Expected 0 -Actual (Add-PoolAlertSpoolEntry -GaugeState $on -State $state -SpoolRoot $root) -Because 're-fire suppressed by cooldown'

            # With cooldown 0 the re-rise fires (proves it is the cooldown, not the edge logic).
            $null = Add-PoolAlertSpoolEntry -GaugeState $off -State $state -SpoolRoot $root  # clear again
            Assert-Equal -Expected 1 -Actual (Add-PoolAlertSpoolEntry -GaugeState $on -State $state -SpoolRoot $root -RearmCooldownSeconds 0) -Because 're-fire allowed when cooldown elapsed'
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Test-PoolNotifierReady (self-election gate)' {
    # Setup/teardown must straddle the run phase, not the discovery pass. Written as a
    # try/finally around the It blocks, the transports files would be created AND deleted
    # while the Describe body was still being discovered, so every It would then probe a
    # path that no longer exists and the gate would report not-ready for the wrong reason.
    BeforeAll {
        $script:ReadyDir = New-TempDir
        $script:ReadyConfigured = Join-Path $script:ReadyDir 'configured.yml'
        $script:ReadyEmpty      = Join-Path $script:ReadyDir 'empty.yml'
        Set-Content -LiteralPath $script:ReadyConfigured -Value "subscribers:`n  pool.alert:`n    - transport: email`n      address: ops@example.com`n" -Encoding utf8
        Set-Content -LiteralPath $script:ReadyEmpty      -Value "subscribers:`n  pool.alert: []`n  cycle.failure:`n    - transport: email`n      address: ops@example.com`n" -Encoding utf8
    }
    AfterAll { Remove-Item -LiteralPath $script:ReadyDir -Recurse -Force -ErrorAction SilentlyContinue }

    It 'is true when a pool.alert subscriber has a non-empty address' {
        Assert-True (Test-PoolNotifierReady -TransportsPath $script:ReadyConfigured) 'configured -> ready'
    }
    It 'is false when pool.alert is empty (even if other events are configured)' {
        Assert-False (Test-PoolNotifierReady -TransportsPath $script:ReadyEmpty) 'no pool.alert subscriber -> not ready'
    }
    It 'is false for a non-email transport (extension cannot deliver -> would false-ok)' {
        $webhook = Join-Path $script:ReadyDir 'webhook.yml'
        Set-Content -LiteralPath $webhook -Value "subscribers:`n  pool.alert:`n    - transport: webhook`n      address: https://hooks.example.com/x`n" -Encoding utf8
        Assert-False (Test-PoolNotifierReady -TransportsPath $webhook) 'unsupported transport -> not ready'
    }
    It 'is false when the transports file is absent' {
        Assert-False (Test-PoolNotifierReady -TransportsPath (Join-Path $script:ReadyDir 'nope.yml')) 'missing -> not ready'
    }
}

Describe 'Get-PoolAlertGaugeState (the dashboard data source read)' {
    BeforeEach {
        $script:Reply = @{ status = 'success'; data = @{ resultType = 'vector'; result = @(
            @{ metric = @{ __name__ = 'yuruna_pool_alert_active'; pool = 'lab'; instance = 'localhost:9400' }; value = @(1700000000.0, '1') }
            @{ metric = @{ __name__ = 'yuruna_pool_healthy_fraction'; pool = 'lab'; instance = 'localhost:9400' }; value = @(1700000000.0, '0.25') }
            @{ metric = @{ __name__ = 'yuruna_pool_members_total'; pool = 'lab'; instance = 'localhost:9400' }; value = @(1700000000.0, '4') }
        ) } }
        Mock -ModuleName Test.PoolNotifier Invoke-RestMethod { $script:Reply }
    }
    It 'queries the Prometheus data source on the Grafana port, not the aggregator' {
        $pools = Get-PoolAlertGaugeState -DashboardBaseUrl 'http://10.0.0.5:3000'
        Assert-True $pools['lab'].alertActive 'the latched alert is read'
        Assert-Equal -Expected 0.25 -Actual $pools['lab'].healthyFraction -Because 'the value string is parsed'
        Assert-Equal -Expected 4 -Actual $pools['lab'].membersTotal -Because 'counts are integers'
        Should -Invoke Invoke-RestMethod -ModuleName Test.PoolNotifier -Times 1 -Exactly -ParameterFilter {
            ([uri]$Uri).Port -eq 3000 -and ([uri]$Uri).AbsolutePath -eq '/api/datasources/proxy/uid/yuruna-prometheus/api/v1/query' -and
            [uri]::UnescapeDataString(([uri]$Uri).Query) -like '*yuruna_pool_(alert_active|*pool!=""}' -and $NoProxy -and $MaximumRedirection -eq 0
        }
    }
    It 'reads a decimal point as a decimal point under a comma-decimal culture' {
        $saved = [Globalization.CultureInfo]::CurrentCulture
        try {
            [Globalization.CultureInfo]::CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('pt-BR')
            $pools = Get-PoolAlertGaugeState -DashboardBaseUrl 'http://10.0.0.5:3000'
        } finally { [Globalization.CultureInfo]::CurrentCulture = $saved }
        Assert-Equal -Expected 0.25 -Actual $pools['lab'].healthyFraction -Because '0.25 is not 25'
    }
    It 'is null, so the last state is kept, when <Case>' -ForEach @(
        @{ Case = 'the data source answers with no series'; Reply = @{ status = 'success'; data = @{ resultType = 'vector'; result = @() } } }
        @{ Case = 'the data source reports an error'; Reply = @{ status = 'error'; error = 'bad_data' } }
        @{ Case = 'the answer is not an instant vector'; Reply = @{ status = 'success'; data = @{ resultType = 'matrix'; result = @() } } }
    ) {
        $script:Reply = $Reply
        Assert-True ($null -eq (Get-PoolAlertGaugeState -DashboardBaseUrl 'http://10.0.0.5:3000')) $Case
    }
    It 'is null when the dashboard cannot be reached' {
        Mock -ModuleName Test.PoolNotifier Invoke-RestMethod { throw 'connection refused' }
        Assert-True ($null -eq (Get-PoolAlertGaugeState -DashboardBaseUrl 'http://10.0.0.5:3000')) 'unreachable is not a clear'
    }
}

Describe 'Get-PoolNotifierSpoolRoot' {
    It 'is null without a pool storage config and joins notifications onto LocalPath otherwise' {
        Assert-Null (Get-PoolNotifierSpoolRoot -Config $null) 'null config -> null'
        $root = Get-PoolNotifierSpoolRoot -Config ([pscustomobject]@{ LocalPath = '/mnt/ypool-nas' })
        Assert-Equal -Expected (Join-Path '/mnt/ypool-nas' 'notifications') -Actual $root -Because 'LocalPath/notifications'
    }
}

Describe 'Invoke-PoolNotifierDelivery: claim stamps claimedUtc and reclaim measures grace from it' {
    It 'stamps claimedUtc into a claimed message before delivery' {
        $root = New-TempDir
        try {
            $out = Join-Path $root 'outgoing'; New-Item -ItemType Directory -Force -Path $out | Out-Null
            $msgPath = Join-Path $out 'pool-lab-1.json'
            Set-Content -LiteralPath $msgPath -Value '{"id":"pool-lab-1","eventCode":"pool.alert"}' -Encoding utf8
            Mock -ModuleName Test.PoolNotifier Send-PoolAlertViaExtension { $false }
            $null = Invoke-PoolNotifierDelivery -SpoolRoot $root -WorkDir (Join-Path $root 'work')
            # Delivery failed (mock) so the message retried back to outgoing/ -- read it and
            # confirm the claim loop stamped claimedUtc en route.
            $retried = Get-Content -Raw -LiteralPath $msgPath | ConvertFrom-Json -AsHashtable
            Assert-True ($retried.ContainsKey('claimedUtc')) 'claim stamps claimedUtc'
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'does NOT reclaim a freshly-claimed message even when its file mtime is old' {
        $root = New-TempDir
        try {
            $null = Join-Path $root 'outgoing' | ForEach-Object { New-Item -ItemType Directory -Force -Path $_ }
            $send = Join-Path $root 'sending'; New-Item -ItemType Directory -Force -Path $send | Out-Null
            $claim = Join-Path $send 'pool-lab-2.json'
            $nowUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
            Set-Content -LiteralPath $claim -Value ('{"id":"pool-lab-2","claimedUtc":"' + $nowUtc + '"}') -Encoding utf8
            (Get-Item -LiteralPath $claim).LastWriteTimeUtc = (Get-Date).ToUniversalTime().AddHours(-1)  # old mtime
            Mock -ModuleName Test.PoolNotifier Send-PoolAlertViaExtension { $false }
            $r = Invoke-PoolNotifierDelivery -SpoolRoot $root -WorkDir (Join-Path $root 'work')
            # Fresh claimedUtc within the 600s grace -> not reclaimed; outgoing/ stays empty so
            # nothing drains. (mtime-based reclaim WOULD have reclaimed + retried it.)
            Assert-Equal -Expected 0 -Actual $r.retried -Because 'fresh claim not reclaimed'
            Assert-True (Test-Path -LiteralPath $claim) 'message stays in sending/'
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'reclaims an orphaned claim by an old claimedUtc even when its file mtime is fresh' {
        $root = New-TempDir
        try {
            $null = Join-Path $root 'outgoing' | ForEach-Object { New-Item -ItemType Directory -Force -Path $_ }
            $send = Join-Path $root 'sending'; New-Item -ItemType Directory -Force -Path $send | Out-Null
            $claim = Join-Path $send 'pool-lab-3.json'
            $oldUtc = (Get-Date).ToUniversalTime().AddHours(-1).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
            Set-Content -LiteralPath $claim -Value ('{"id":"pool-lab-3","claimedUtc":"' + $oldUtc + '"}') -Encoding utf8
            (Get-Item -LiteralPath $claim).LastWriteTimeUtc = (Get-Date).ToUniversalTime()  # fresh mtime
            Mock -ModuleName Test.PoolNotifier Send-PoolAlertViaExtension { $false }
            $r = Invoke-PoolNotifierDelivery -SpoolRoot $root -WorkDir (Join-Path $root 'work')
            # Old claimedUtc past the grace -> reclaimed to outgoing/, then drained (delivery
            # mocked false) -> retried. (mtime-based reclaim would have SKIPPED it -> retried 0.)
            Assert-Equal -Expected 1 -Actual $r.retried -Because 'old claim reclaimed then drained'
            Assert-False (Test-Path -LiteralPath $claim) 'reclaimed out of sending/ (directly observable)'
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'falls back to the file mtime when a claim carries no claimedUtc stamp' {
        $root = New-TempDir
        try {
            $null = Join-Path $root 'outgoing' | ForEach-Object { New-Item -ItemType Directory -Force -Path $_ }
            $send = Join-Path $root 'sending'; New-Item -ItemType Directory -Force -Path $send | Out-Null
            $claim = Join-Path $send 'pool-lab-4.json'
            Set-Content -LiteralPath $claim -Value '{"id":"pool-lab-4"}' -Encoding utf8   # no claimedUtc
            (Get-Item -LiteralPath $claim).LastWriteTimeUtc = (Get-Date).ToUniversalTime().AddHours(-1)  # old mtime
            Mock -ModuleName Test.PoolNotifier Send-PoolAlertViaExtension { $false }
            $r = Invoke-PoolNotifierDelivery -SpoolRoot $root -WorkDir (Join-Path $root 'work')
            Assert-Equal -Expected 1 -Actual $r.retried -Because 'unstamped + old mtime -> reclaimed via mtime fallback'
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It 'names a spool move it could not make, since the message left behind is sent again' -Skip:$IsWindows {
        $root = New-TempDir
        $done = Join-Path $root 'delivered'
        try {
            $out = Join-Path $root 'outgoing'; New-Item -ItemType Directory -Force -Path $out | Out-Null
            New-Item -ItemType Directory -Force -Path $done | Out-Null
            [System.IO.File]::SetUnixFileMode($done, [System.IO.UnixFileMode]'UserRead, UserExecute')
            Set-Content -LiteralPath (Join-Path $out 'pool-lab-5.json') -Value '{"id":"pool-lab-5","eventCode":"pool.alert"}' -Encoding utf8
            Mock -ModuleName Test.PoolNotifier Send-PoolAlertViaExtension { $true }
            $r = Invoke-PoolNotifierDelivery -SpoolRoot $root -WorkDir (Join-Path $root 'work')
            Assert-Equal -Expected 1 -Actual $r.delivered -Because 'the send itself was confirmed'
            Assert-Equal -Expected 1 -Actual $r.spoolErrors.Count
            Assert-True ($r.spoolErrors[0] -like 'move to delivered pool-lab-5.json:*') "error: $($r.spoolErrors[0])"
            Assert-True (Test-Path -LiteralPath (Join-Path $root 'sending/pool-lab-5.json')) 'the message the move left behind is where the next reclaim finds it'
        } finally {
            if (Test-Path -LiteralPath $done) { [System.IO.File]::SetUnixFileMode($done, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute') }
            Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'Get-PoolNotifierReadiness distinguishes ready / unconfigured / unreadable' {
    BeforeAll {
        $script:ReadinessDir = New-TempDir
        $script:ReadinessConfigured = Join-Path $script:ReadinessDir 'configured.yml'
        Set-Content -LiteralPath $script:ReadinessConfigured -Value "subscribers:`n  pool.alert:`n    - transport: email`n      address: ops@example.com`n" -Encoding utf8
    }
    AfterAll { Remove-Item -LiteralPath $script:ReadinessDir -Recurse -Force -ErrorAction SilentlyContinue }

    It 'reports ready for a configured pool.alert email subscriber' {
        $r = Get-PoolNotifierReadiness -TransportsPath $script:ReadinessConfigured
        Assert-Equal -Expected 'ready' -Actual $r.State -Because 'configured -> ready'
        Assert-True $r.Ready 'Ready flag true'
    }
    It 'reports unconfigured for an absent transports file' {
        $r = Get-PoolNotifierReadiness -TransportsPath (Join-Path $script:ReadinessDir 'nope.yml')
        Assert-Equal -Expected 'unconfigured' -Actual $r.State -Because 'absent -> unconfigured'
        Assert-False $r.Ready 'not ready'
    }
    It 'reports unconfigured for a present file with no pool.alert subscriber' {
        $empty = Join-Path $script:ReadinessDir 'empty.yml'
        Set-Content -LiteralPath $empty -Value "subscribers:`n  pool.alert: []`n" -Encoding utf8
        $r = Get-PoolNotifierReadiness -TransportsPath $empty
        Assert-Equal -Expected 'unconfigured' -Actual $r.State -Because 'no subscriber -> unconfigured'
    }
    It 'reports unreadable (distinct from unconfigured) for a present file whose parse throws' {
        $bad = Join-Path $script:ReadinessDir 'bad.yml'
        Set-Content -LiteralPath $bad -Value 'subscribers: {oops' -Encoding utf8
        Mock -ModuleName Test.PoolNotifier Get-YurunaConfigContent { throw 'parse boom' }
        $r = Get-PoolNotifierReadiness -TransportsPath $bad
        Assert-Equal -Expected 'unreadable' -Actual $r.State -Because 'present but parse-throws -> unreadable'
        Assert-False $r.Ready 'unreadable is not ready'
    }
}

Describe 'Invoke-PoolNotifierCycle keeps draining on an unreadable transport but no-ops when unconfigured' {
    BeforeAll {
        # Shim the poolStorage cmdlets the cycle self-guards on when that module is not loaded
        # (the isolated Invoke-Pester case), so the Mocks below have a target. The Mocks then
        # force the values regardless of whether the real module leaked into the session.
        if (-not (Get-Command Get-YurunaPoolStorageConfig -ErrorAction SilentlyContinue)) {
            function global:Get-YurunaPoolStorageConfig { param($Config) $null = $Config }
            $script:pnStorageShim = $true
        }
        if (-not (Get-Command Test-YurunaPoolStorageMounted -ErrorAction SilentlyContinue)) {
            function global:Test-YurunaPoolStorageMounted { param($Config) $null = $Config; $true }
            $script:pnMountShim = $true
        }
    }
    AfterAll {
        if ($script:pnStorageShim) { Remove-Item Function:\Get-YurunaPoolStorageConfig -Force -ErrorAction SilentlyContinue }
        if ($script:pnMountShim)   { Remove-Item Function:\Test-YurunaPoolStorageMounted -Force -ErrorAction SilentlyContinue }
    }
    It 'warns + drains already-queued messages when readiness is unreadable' {
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        try {
            $env:YURUNA_RUNTIME_DIR = 'pn-rt'
            Mock -ModuleName Test.PoolNotifier Get-YurunaPoolStorageConfig { @{ LocalPath = 'x' } }
            Mock -ModuleName Test.PoolNotifier Test-YurunaPoolStorageMounted { $true }
            Mock -ModuleName Test.PoolNotifier Get-PoolNotifierSpoolRoot { 'pn-spool' }
            Mock -ModuleName Test.PoolNotifier Get-PoolNotifierReadiness { @{ Ready = $false; State = 'unreadable'; Reason = 'transports.yml unreadable this cycle: boom' } }
            Mock -ModuleName Test.PoolNotifier Initialize-PoolNotifierSpool { }
            Mock -ModuleName Test.PoolNotifier Invoke-PoolNotifierDelivery { @{ delivered = 2; failed = 0; retried = 0 } }
            $s = Invoke-PoolNotifierCycle -WarningAction SilentlyContinue
            Assert-True  $s.ran 'ran despite the unreadable transport'
            Assert-False $s.ready 'not elected-ready on unreadable'
            Assert-Equal -Expected 'transports.yml unreadable this cycle' -Actual $s.reason -Because 'distinct reason'
            Assert-Equal -Expected 2 -Actual $s.delivered -Because 'already-queued messages drained'
            Should -Invoke -ModuleName Test.PoolNotifier Invoke-PoolNotifierDelivery -Times 1 -Exactly -Scope It
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
    }
    It 'drains queued messages when a ready transport has no readable aggregator gauge' -ForEach @(
        @{ Address = ''; GaugeAvailable = $false }
        @{ Address = '192.0.2.9'; GaugeAvailable = $false }
    ) {
        $savedRuntime = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $savedIP = Save-YurunaTestEnvironment -Name 'YURUNA_CACHING_PROXY_SERVICE_IP'
        try {
            $env:YURUNA_RUNTIME_DIR = $TestDrive
            $env:YURUNA_CACHING_PROXY_SERVICE_IP = $Address
            Mock -ModuleName Test.PoolNotifier Get-YurunaPoolStorageConfig { @{ LocalPath = 'x' } }
            Mock -ModuleName Test.PoolNotifier Test-YurunaPoolStorageMounted { $true }
            Mock -ModuleName Test.PoolNotifier Get-PoolNotifierSpoolRoot { 'pn-spool' }
            Mock -ModuleName Test.PoolNotifier Get-PoolNotifierReadiness { @{ Ready = $true; State = 'ready' } }
            Mock -ModuleName Test.PoolNotifier Initialize-PoolNotifierSpool { }
            Mock -ModuleName Test.PoolNotifier Get-PoolAlertGaugeState { $null }
            Mock -ModuleName Test.PoolNotifier Invoke-PoolNotifierDelivery { @{ delivered = 2; failed = 0; retried = 0 } }
            $summary = Invoke-PoolNotifierCycle
            $summary.ran | Should -BeTrue
            $summary.delivered | Should -Be 2
            Should -Invoke -ModuleName Test.PoolNotifier Invoke-PoolNotifierDelivery -Times 1 -Exactly
        } finally {
            Restore-YurunaTestEnvironment -Saved $savedRuntime
            Restore-YurunaTestEnvironment -Saved $savedIP
        }
    }

    It 'does NOT drain when readiness is unconfigured (clean no-op)' {
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        try {
            $env:YURUNA_RUNTIME_DIR = 'pn-rt'
            Mock -ModuleName Test.PoolNotifier Get-YurunaPoolStorageConfig { @{ LocalPath = 'x' } }
            Mock -ModuleName Test.PoolNotifier Test-YurunaPoolStorageMounted { $true }
            Mock -ModuleName Test.PoolNotifier Get-PoolNotifierSpoolRoot { 'pn-spool' }
            Mock -ModuleName Test.PoolNotifier Get-PoolNotifierReadiness { @{ Ready = $false; State = 'unconfigured'; Reason = 'pool.alert transport not configured on this host' } }
            Mock -ModuleName Test.PoolNotifier Initialize-PoolNotifierSpool { }
            Mock -ModuleName Test.PoolNotifier Invoke-PoolNotifierDelivery { @{ delivered = 9; failed = 0; retried = 0 } }
            $s = Invoke-PoolNotifierCycle
            Assert-False $s.ran 'unconfigured -> clean no-op, did not run'
            Assert-Equal -Expected 'pool.alert transport not configured on this host' -Actual $s.reason -Because 'unconfigured reason'
            Should -Invoke -ModuleName Test.PoolNotifier Invoke-PoolNotifierDelivery -Times 0 -Exactly -Scope It
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
    }
}

Describe 'Invoke-PoolNotifierCycle runs once at a time on a host' {
    BeforeAll {
        Import-Module (Join-Path $here '../../automation/Yuruna.Common.psm1') -DisableNameChecking
        if (-not (Get-Command Get-YurunaPoolStorageConfig -ErrorAction SilentlyContinue)) {
            function global:Get-YurunaPoolStorageConfig { param($Config) $null = $Config }
            $script:pnLockStorageShim = $true
        }
        if (-not (Get-Command Test-YurunaPoolStorageMounted -ErrorAction SilentlyContinue)) {
            function global:Test-YurunaPoolStorageMounted { param($Config) $null = $Config; $true }
            $script:pnLockMountShim = $true
        }
    }
    AfterAll {
        if ($script:pnLockStorageShim) { Remove-Item Function:\Get-YurunaPoolStorageConfig -Force -ErrorAction SilentlyContinue }
        if ($script:pnLockMountShim)   { Remove-Item Function:\Test-YurunaPoolStorageMounted -Force -ErrorAction SilentlyContinue }
    }
    BeforeEach {
        Mock -ModuleName Test.PoolNotifier Get-YurunaPoolStorageConfig { @{ LocalPath = 'x' } }
        Mock -ModuleName Test.PoolNotifier Test-YurunaPoolStorageMounted { $true }
        Mock -ModuleName Test.PoolNotifier Get-PoolNotifierSpoolRoot { 'pn-spool' }
        Mock -ModuleName Test.PoolNotifier Get-PoolNotifierReadiness { @{ Ready = $true; State = 'ready' } }
        Mock -ModuleName Test.PoolNotifier Initialize-PoolNotifierSpool { }
        Mock -ModuleName Test.PoolNotifier Get-PoolAlertGaugeState { $null }
        Mock -ModuleName Test.PoolNotifier Invoke-PoolNotifierDelivery { @{ delivered = 1; failed = 0; retried = 0 } }
    }
    It 'stays out while another live run holds the lock, and releases its own' {
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        try {
            $env:YURUNA_RUNTIME_DIR = $TestDrive
            $lock = Join-Path $TestDrive 'pool.notifier.lock'
            $start = Get-YurunaProcessStartUtc -ProcessID $PID
            [IO.File]::WriteAllText($lock, (ConvertTo-Json -Compress -InputObject ([ordered]@{ pid = $PID; startTicks = $start.Ticks })))
            $held = Invoke-PoolNotifierCycle
            $held.ran | Should -BeFalse
            Should -Invoke -ModuleName Test.PoolNotifier Invoke-PoolNotifierDelivery -Times 0 -Exactly -Scope It
            Remove-Item -LiteralPath $lock
            $free = Invoke-PoolNotifierCycle
            $free.ran | Should -BeTrue
            Test-Path -LiteralPath $lock | Should -BeFalse -Because 'the run releases the lock it took'
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
    }
}

Describe 'Disabled automatic recovery reaches the pool spool' {
    BeforeAll {
        if (-not (Get-Command Get-YurunaPoolStorageConfig -ErrorAction SilentlyContinue)) {
            function global:Get-YurunaPoolStorageConfig { param($Config) $null = $Config }
            $script:pnRecoveryStorageShim = $true
        }
        if (-not (Get-Command Test-YurunaPoolStorageMounted -ErrorAction SilentlyContinue)) {
            function global:Test-YurunaPoolStorageMounted { param($Config) $null = $Config; $true }
            $script:pnRecoveryMountShim = $true
        }
        function Set-RecoveryHealthMarker {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test fixture: writes the marker into the case''s scratch runtime directory.')]
            param([string]$RuntimeDir, [string]$State, [string]$SinceUtc)
            $doc = [ordered]@{ schemaVersion = 1; state = $State; ledgerPath = (Join-Path $RuntimeDir 'recovery.ledger.jsonl'); sinceUtc = $SinceUtc }
            [IO.File]::WriteAllText((Join-Path $RuntimeDir 'recovery.health.json'), ($doc | ConvertTo-Json -Compress))
        }
    }
    AfterAll {
        if ($script:pnRecoveryStorageShim) { Remove-Item Function:\Get-YurunaPoolStorageConfig -Force -ErrorAction SilentlyContinue }
        if ($script:pnRecoveryMountShim) { Remove-Item Function:\Test-YurunaPoolStorageMounted -Force -ErrorAction SilentlyContinue }
    }

    It 'queues one notice per episode, forgets it when the marker goes, and queues the next one' {
        $runtime = Join-Path $TestDrive 'rt-episode'
        $spool = Join-Path $TestDrive 'spool-episode'
        $null = New-Item -ItemType Directory -Force -Path $runtime
        [IO.File]::WriteAllText((Join-Path $runtime 'host.uuid'), "42abc`n")
        Assert-Equal 0 (Add-RecoveryDisabledSpoolEntry -RuntimeDir $runtime -SpoolRoot $spool) 'no marker, nothing queued'
        Set-RecoveryHealthMarker -RuntimeDir $runtime -State 'ledger-unwritable' -SinceUtc '2026-10-26T01:00:00.0000000Z'
        Assert-Equal 1 (Add-RecoveryDisabledSpoolEntry -RuntimeDir $runtime -SpoolRoot $spool)
        Assert-Equal 0 (Add-RecoveryDisabledSpoolEntry -RuntimeDir $runtime -SpoolRoot $spool) 'the same episode is queued once'
        $queued = @(Get-ChildItem -LiteralPath (Join-Path $spool 'outgoing') -Filter '*.json')
        Assert-Equal 1 $queued.Count
        $message = Get-Content -Raw -LiteralPath $queued[0].FullName | ConvertFrom-Json -AsHashtable
        Assert-Equal 'pool.alert' $message['eventCode']
        Assert-Equal 'recovery_disabled' $message['event']
        Assert-Equal 'ledger-unwritable' $message['state']
        Assert-Equal '42abc' $message['hostId']
        Assert-True ([string]$message['id']).StartsWith('recovery-42abc-') 'the id names the host'
        Assert-True ([string]$message['subject']).Contains('ledger-unwritable') 'the subject names the state'
        Remove-Item -LiteralPath (Join-Path $runtime 'recovery.health.json')
        Assert-Equal 0 (Add-RecoveryDisabledSpoolEntry -RuntimeDir $runtime -SpoolRoot $spool)
        $state = Get-Content -Raw -LiteralPath (Join-Path $runtime 'pool.notifier.state.json') | ConvertFrom-Json -AsHashtable
        Assert-False ($state.ContainsKey('recovery')) 'a cleared marker forgets the episode'
        Set-RecoveryHealthMarker -RuntimeDir $runtime -State 'ledger-unwritable' -SinceUtc '2026-10-26T03:00:00.0000000Z'
        Start-Sleep -Milliseconds 1100
        Assert-Equal 1 (Add-RecoveryDisabledSpoolEntry -RuntimeDir $runtime -SpoolRoot $spool) 'a later episode is queued again'
        Assert-Equal 2 @(Get-ChildItem -LiteralPath (Join-Path $spool 'outgoing') -Filter '*.json').Count
    }

    It 'leaves the episode pending when the spool cannot be written' {
        $runtime = Join-Path $TestDrive 'rt-pending'
        $null = New-Item -ItemType Directory -Force -Path $runtime
        Set-RecoveryHealthMarker -RuntimeDir $runtime -State 'ledger-unreadable' -SinceUtc '2026-10-26T02:00:00.0000000Z'
        Mock -ModuleName Test.PoolNotifier Write-PoolSpoolMessage { $false }
        Assert-Equal 0 (Add-RecoveryDisabledSpoolEntry -RuntimeDir $runtime -SpoolRoot (Join-Path $TestDrive 'spool-pending'))
        Assert-False (Test-Path -LiteralPath (Join-Path $runtime 'pool.notifier.state.json')) 'nothing records an episode that was not queued'
    }

    It 'queues the notice from a host that is not elected to deliver, without draining' {
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        try {
            $env:YURUNA_RUNTIME_DIR = Join-Path $TestDrive 'rt-unelected'
            $spool = Join-Path $TestDrive 'spool-unelected'
            $null = New-Item -ItemType Directory -Force -Path $env:YURUNA_RUNTIME_DIR
            Set-RecoveryHealthMarker -RuntimeDir $env:YURUNA_RUNTIME_DIR -State 'ledger-unreadable' -SinceUtc '2026-10-26T04:00:00.0000000Z'
            Mock -ModuleName Test.PoolNotifier Get-YurunaPoolStorageConfig { @{ LocalPath = 'x' } }
            Mock -ModuleName Test.PoolNotifier Test-YurunaPoolStorageMounted { $true }
            Mock -ModuleName Test.PoolNotifier Get-PoolNotifierSpoolRoot { $spool }
            Mock -ModuleName Test.PoolNotifier Get-PoolNotifierReadiness { @{ Ready = $false; State = 'unconfigured'; Reason = 'pool.alert transport not configured on this host' } }
            Mock -ModuleName Test.PoolNotifier Invoke-PoolNotifierDelivery { @{ delivered = 9; failed = 0; retried = 0 } }
            $summary = Invoke-PoolNotifierCycle
            Assert-False $summary.ran 'an unelected host still delivers nothing'
            Assert-Equal 1 $summary.enqueued
            Assert-Equal 1 @(Get-ChildItem -LiteralPath (Join-Path $spool 'outgoing') -Filter '*.json').Count
            Should -Invoke -ModuleName Test.PoolNotifier Invoke-PoolNotifierDelivery -Times 0 -Exactly -Scope It
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
    }
}
