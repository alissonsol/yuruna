<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42d2490f-e2d9-4303-a287-fa13182fb811
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test dashboard host ID guid grafana pester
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
    Guards how the Yuruna hosts dashboard shows a host ID, and that the proxy
    is seeded with the same dashboard the repo holds.
.DESCRIPTION
    Three claims, each one a way the panels can lie or break silently.

    The first is what a cell shows. Every Host ID surface shows the id's first
    8 characters -- enough to tell a dozen near-identical 42-prefixed ids apart
    -- and reveals the full one, GUID-formatted, from the cell's own menu. A
    menu needs two entries to BE a menu: with one link a Grafana table cell
    navigates on click instead of opening anything, and the id would never be
    readable.

    The second is the trap underneath the first. A Grafana data link
    interpolates a field's DISPLAYED value, so a link built from the Host ID
    cell now carries 8 characters -- and /go/host answers "missing host" for
    it. Every link in those panels must therefore read the hidden full-id
    column instead, which is what the aggregator exports hostIdDashed for.
    This is asserted rather than reviewed, because the failure is a link that
    still looks right in the JSON.

    The third is that the proxy serves this file. cloud-init carries an inline
    copy and writes it at build time; a correction that lands in only one of
    the two makes a rebuilt VM disagree with the repo and with every proxy
    Sync-YurunaHostsDashboard has pushed to.

    Throw-based assertions, and no service is started: these are the files the
    VM is built from.
#>

BeforeAll {
$here     = Split-Path -Parent $PSCommandPath
$repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $here))

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

$script:DashboardPath = Join-Path $repoRoot 'framework/runner/extension/pool-aggregator-service/grafana-yuruna-hosts-dashboard.json'
$script:SeedPath      = Join-Path $repoRoot 'framework/host/vmconfig/caching-proxy-service.base.user-data'
$script:DashboardText = [System.IO.File]::ReadAllText($script:DashboardPath).Replace("`r`n", "`n")
$script:Dashboard     = $script:DashboardText | ConvertFrom-Json

# Table and timeline identities share the same display and navigation contract.
$script:PanelPoolHosts      = 6
$script:PanelTimeline       = 7
$script:PanelExtensionHosts = 17
$script:MemoryPanels        = @(23, 24)
$script:HostTables          = @($script:PanelPoolHosts, $script:PanelExtensionHosts) + $script:MemoryPanels

function Get-Panel {
    param([Parameter(Mandatory)][int]$ID)
    $panels = @($script:Dashboard.panels) + @($script:Dashboard.panels | ForEach-Object { $_.panels } | Where-Object { $_ })
    $p = @($panels | Where-Object { $_.id -eq $ID }) | Select-Object -First 1
    if (-not $p) { throw "panel $ID is missing from the dashboard" }
    return $p
}

# The property list a field override carries, by the column it matches.
function Get-Override {
    param([Parameter(Mandatory)]$Panel, [Parameter(Mandatory)][string]$Column)
    $o = @($Panel.fieldConfig.overrides | Where-Object { $_.matcher.id -eq 'byName' -and $_.matcher.options -eq $Column }) | Select-Object -First 1
    if (-not $o) { throw "panel $($Panel.id) has no override for column '$Column'" }
    return $o
}

function Get-OverrideProperty {
    param([Parameter(Mandatory)]$Override, [Parameter(Mandatory)][string]$ID)
    $p = @($Override.properties | Where-Object { $_.id -eq $ID }) | Select-Object -First 1
    if (-not $p) { throw "override for '$($Override.matcher.options)' has no '$ID' property" }
    return $p.value
}

# The inline copy cloud-init writes to /var/lib/grafana/dashboards/pool.json,
# lifted back out of the YAML block scalar it lives in.
function Get-SeededDashboard {
    $lines = [System.IO.File]::ReadAllText($script:SeedPath).Replace("`r`n", "`n") -split "`n"
    $start = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i].Trim() -eq '- path: /var/lib/grafana/dashboards/pool.json') { $start = $i; break }
    }
    if ($start -lt 0) { throw "the seed does not write /var/lib/grafana/dashboards/pool.json" }
    $j = $start
    while ($lines[$j].Trim() -ne 'content: |') { $j++ }
    $j++
    $indent = $lines[$j].Length - $lines[$j].TrimStart().Length
    $body = [System.Collections.Generic.List[string]]::new()
    while ($j -lt $lines.Count) {
        $line = $lines[$j]
        if ($line.Trim() -and (($line.Length - $line.TrimStart().Length) -lt $indent)) { break }
        $body.Add($(if ($line.Trim()) { $line.Substring($indent) } else { '' }))
        $j++
    }
    return (($body -join "`n").TrimEnd("`n") + "`n")
}
}

Describe 'the Host ID a dashboard panel shows' {

    It 'shows the first 8 characters in every host table' {
        foreach ($id in $script:HostTables) {
            $mappings = Get-OverrideProperty -Override (Get-Override -Panel (Get-Panel -ID $id) -Column 'Host ID') -ID 'mappings'
            $regex = @($mappings | Where-Object { $_.type -eq 'regex' }) | Select-Object -First 1
            Assert-True ($null -ne $regex) -Because "panel $id must map the Host ID cell to a short id"
            # Asserted by RUNNING the mapping, not by matching its text: what the
            # cell shows is the only thing an operator can read off the panel.
            $full = '426d17ef0b88426b922180dad1a9e921'
            $shown = [regex]::Replace($full, $regex.options.pattern, ($regex.options.result.text -replace '\$(\d)', '$$$1'))
            Assert-Equal -Expected '426d17ef' -Actual $shown -Because "panel $id must show 8 characters"
        }
    }

    It 'labels each timeline row with the same 8 characters' {
        $t = @((Get-Panel -ID $script:PanelTimeline).transformations | Where-Object { $_.id -eq 'renameByRegex' }) | Select-Object -First 1
        Assert-True ($null -ne $t) -Because 'the timeline renames its series to a readable row label'
        $full = '426d17ef0b88426b922180dad1a9e921'
        $shown = [regex]::Replace($full, $t.options.regex, ($t.options.renamePattern -replace '\$(\d)', '$$$1'))
        Assert-Equal -Expected '426d17ef' -Actual $shown -Because 'a timeline row is labeled with the short id'
    }

    It 'reveals the full GUID-formatted id from the cell menu' {
        # Two entries or it is not a menu: a Grafana table cell with ONE data link
        # navigates on click, and the id would never be shown at all.
        foreach ($id in $script:HostTables) {
            $links = @(Get-OverrideProperty -Override (Get-Override -Panel (Get-Panel -ID $id) -Column 'Host ID') -ID 'links')
            Assert-True ($links.Count -ge 2) -Because "panel $id's Host ID cell must open a menu, not follow one link"
            Assert-Equal -Expected '${__data.fields.hostIdDashed}' -Actual $links[0].title -Because "panel $id must name the full id first"
            Assert-Equal -Expected '#' -Actual $links[0].url -Because "panel $id's id entry is text to copy and must navigate nowhere"
        }
        $tl = @((Get-Panel -ID $script:PanelTimeline).fieldConfig.defaults.links)
        Assert-Equal -Expected '${__field.labels.hostIdDashed}' -Actual $tl[0].title -Because 'the timeline names the full id first'
        Assert-Equal -Expected '#' -Actual $tl[0].url -Because "the timeline's id entry must navigate nowhere"
    }

    It 'never builds a link out of the shortened cell' {
        # The trap: a data link interpolates a field's DISPLAYED value, so
        # ${__data.fields["Host ID"]} now carries 8 characters and /go/host
        # answers "missing host" for it. Links read the hidden full-id column.
        foreach ($id in $script:HostTables) {
            $panel = Get-Panel -ID $id
            foreach ($ov in @($panel.fieldConfig.overrides)) {
                foreach ($prop in @($ov.properties | Where-Object { $_.id -eq 'links' })) {
                    foreach ($link in @($prop.value)) {
                        Assert-True ([string]$link.url -notmatch '__data\.fields\[\s*\\?"Host ID') `
                            -Because "panel ${id}: '$($link.title)' interpolates the shortened Host ID cell"
                    }
                }
            }
        }
    }

    It 'takes the id it links a host by from the label the collector exports' {
        # hostIdDashed is exported per host beside hostID; a panel that hides it
        # must still keep it in the frame, or every link above resolves empty.
        foreach ($id in $script:HostTables) {
            $panel = Get-Panel -ID $id
            $hidden = Get-OverrideProperty -Override (Get-Override -Panel $panel -Column 'hostIdDashed') -ID 'custom.hidden'
            Assert-True ([bool]$hidden) -Because "panel $id must hide the full-id column it links from"
            $organize = @($panel.transformations | Where-Object { $_.id -eq 'organize' }) | Select-Object -First 1
            Assert-True ($null -ne $organize) -Because "panel $id organizes its columns"
            Assert-True (-not $organize.options.excludeByName.hostIdDashed) -Because "panel $id must not drop the column its links read"
        }
    }

    It 'asks for one host_info series per host rather than every live label-set' {
        # host_info's labels carry the cells that change -- status, cycle, commit,
        # version -- so a host mints a new series whenever one of them moves. The
        # replaced series keeps its final sample and stays inside the staleness
        # window this instant query reads, so without a per-host pick the table
        # shows that host twice for about five minutes, the rows differing only in
        # the cells that just changed. topk ranks on the value, which the collector
        # exports as the host's last-seen time, so the newest series is the one that
        # survives; a plain selector has no ranking to apply and would leave both.
        $panel = Get-Panel -ID $script:PanelPoolHosts
        $target = @($panel.targets | Where-Object { $_.expr -and $_.expr -match 'yuruna_pool_host_info' }) |
            Select-Object -First 1
        Assert-True ($null -ne $target) -Because 'the Pool hosts table reads yuruna_pool_host_info'
        Assert-True ($target.expr -match '^\s*topk\(\s*1\s*,') `
            -Because 'the host_info query must take a single series per host'
        Assert-True ($target.expr -match 'by\s*\(\s*hostID\s*\)') `
            -Because 'the single series must be picked per hostID, not pool-wide'
    }
}

Describe 'a continuous timeline across pool membership changes' {
    It 'returns identity labels only so historical pool labels cannot create duplicate rows' {
        $timeline = Get-Panel -ID $script:PanelTimeline
        $query = $timeline.targets[0].expr
        Assert-True ($query -match '^max by \(hostID, hostIdDashed\) \(') 'each output series must have one stable host identity'
        Assert-True ($query -match 'pool=~"\$pool"') 'pool selection still filters the input history'
        Assert-Equal '{{hostID}}' $timeline.targets[0].legendFormat
    }

    It 'selects the newest sample before collapsing state codes' {
        $timeline = Get-Panel -ID $script:PanelTimeline
        $query = $timeline.targets[0].expr
        Assert-True ($query -match ' and topk by \(hostID\) \(1, timestamp\(') 'a stale fail code must not override a newer running code'
        $selectors = @([regex]::Matches($query, 'yuruna_pool_host_status\{[^}]+\}').Value)
        Assert-Equal 2 $selectors.Count
        Assert-Equal $selectors[0] $selectors[1] 'sample ranking and state values must use the same pool and hostname filter'
        Assert-True ($selectors[0] -match 'hostname=""') 'historical hostname-bearing series remain excluded'
    }
}

Describe 'memory readings alongside the complete host inventory' {
    It 'keeps the compact commit-headroom column <Column> in position <Index>' -ForEach @(
        @{ Column = 'Host ID'; Index = 0 },
        @{ Column = 'Type'; Index = 1 },
        @{ Column = 'Minimum'; Index = 2 },
        @{ Column = 'Latest'; Index = 3 },
        @{ Column = 'Exporter'; Index = 4 }
    ) {
        $commit = Get-Panel -ID 24
        $organize = @($commit.transformations | Where-Object { $_.id -eq 'organize' })[0].options
        $source = @($organize.renameByName.PSObject.Properties | Where-Object Value -EQ $Column)[0].Name
        Assert-True (-not [string]::IsNullOrWhiteSpace($source)) "the $Column column must remain visible"
        Assert-Equal $Index $organize.indexByName.$source
    }

    It 'omits the support column without substituting labels for missing or negative byte readings' {
        $available = Get-Panel -ID 23
        $commit = Get-Panel -ID 24
        $fields = @($commit.transformations | Where-Object { $_.id -eq 'filterFieldsByName' })[0].options.include.names
        Assert-True ($fields -notcontains 'headroomSupport') 'missing byte readings already show n/a'
        $organize = @($commit.transformations | Where-Object { $_.id -eq 'organize' })[0]
        Assert-True (-not $organize.options.renameByName.headroomSupport)
        Assert-Equal 0 @($commit.fieldConfig.overrides | Where-Object { $_.matcher.options -eq 'Support' }).Count
        Assert-True ($commit.targets[0].expr -notmatch 'headroomSupport|label_replace') 'inventory rows do not need synthetic support labels'
        Assert-True ($available.targets[0].expr -notmatch 'headroomSupport') 'physical availability has no unsupported-macOS state'
        foreach ($ref in 'B', 'C') {
            $query = @($commit.targets | Where-Object { $_.refId -eq $ref })[0].expr
            Assert-True ($query -notmatch 'headroomSupport|label_replace|\b(?:NaN|Inf)\b') 'byte queries must retain their measurements instead of inventing unsupported values'
        }
        foreach ($column in 'Minimum', 'Latest') {
            $override = Get-Override $commit $column
            Assert-True (@($override.properties | Where-Object { $_.id -in @('mappings', 'noValue') }).Count -eq 0) 'missing byte values remain n/a, including supported hosts without metrics'
        }
    }

    It 'includes native Unix memory readings in the current values and historical minimums' {
        $available = Get-Panel -ID 23
        foreach ($ref in 'B', 'C') {
            $query = @($available.targets | Where-Object { $_.refId -eq $ref })[0].expr
            Assert-True ($query -match 'windows_memory_available_bytes') 'Windows readings remain available'
            Assert-True ($query -match 'yuruna_host_memory_available_bytes') 'Ubuntu and macOS readings must reach the table'
        }
        $commit = Get-Panel -ID 24
        foreach ($ref in 'B', 'C') {
            $query = @($commit.targets | Where-Object { $_.refId -eq $ref })[0].expr
            Assert-True ($query -match 'windows_memory_commit_limit') 'Windows commit readings remain available'
            Assert-True ($query -match 'yuruna_host_memory_commit_limit_bytes') 'Ubuntu commit limit must reach the table'
            Assert-True ($query -match 'yuruna_host_memory_committed_bytes') 'Ubuntu committed memory must be subtracted'
        }
        Assert-True ($available.description -match 'macOS.*estimate') 'macOS availability must be labeled as an estimate'
        Assert-True ($commit.description -match 'overcommit') 'Linux headroom depends on its overcommit policy'
        Assert-True ($commit.description -match 'macOS.*n/a') 'macOS has no equivalent commit reading'
    }

    It 'uses the current Windows commit-limit name with its legacy fallback in query <Ref>' -ForEach @(
        @{ Ref = 'B' }, @{ Ref = 'C' }
    ) {
        $commit = Get-Panel -ID 24
        $query = @($commit.targets | Where-Object { $_.refId -eq $Ref })[0].expr
        $selector = '{job="pool-host",pool=~"$pool"}'
        $current = 'windows_memory_commit_limit_bytes' + $selector
        $legacy = 'windows_memory_commit_limit' + $selector
        $committed = 'windows_memory_committed_bytes' + $selector
        # Select one limit before subtraction, including when both names exist.
        Assert-True ($query.Contains("($current or $legacy) - $committed")) `
            'both exporter versions must produce headroom, preferring the current name without subtracting the charge twice'
        foreach ($metric in @($current, $legacy, $committed)) {
            Assert-Equal 1 ([regex]::Matches($query, [regex]::Escape($metric)).Count) `
                'the exact metric name and pool filters must appear once in each query'
        }
    }

    It 'keeps hosts without exporter samples and does not invent zero memory' {
        foreach ($id in $script:MemoryPanels) {
            $panel = Get-Panel -ID $id
            Assert-Equal 'table' $panel.type
            $inventory = @($panel.targets | Where-Object { $_.refId -eq 'A' })[0]
            Assert-True ($inventory.instant -and $inventory.expr -match 'topk\(1, yuruna_pool_host_info')
            Assert-True ($inventory.expr -match 'unless on\(hostID\) yuruna_pool_host_retired')
            $join = @($panel.transformations | Where-Object { $_.id -eq 'joinByField' })[0]
            Assert-Equal 'outerTabular' $join.options.mode 'missing measurements must not remove inventory rows'
            Assert-Equal 'hostID' $join.options.byField
            Assert-Equal 'n/a' $panel.fieldConfig.defaults.noValue
            foreach ($target in @($panel.targets | Where-Object { $_.refId -ne 'A' })) {
                Assert-True ($target.expr -notmatch 'or\s+vector\(0\)') 'unavailable memory is not zero memory'
            }
        }
    }

    It 'preserves memory history and labels the exporter separately from the readings' {
        foreach ($id in $script:MemoryPanels) {
            $panel = Get-Panel -ID $id
            $history = @($panel.targets | Where-Object { $_.refId -eq 'B' })[0]
            Assert-True ([bool]$history.range) 'the sparkline retains the selected time window'
            $trend = @($panel.transformations | Where-Object { $_.id -eq 'timeSeriesTable' })[0]
            Assert-Equal 'lastNotNull' $trend.options.B.stat
            $organize = @($panel.transformations | Where-Object { $_.id -eq 'organize' })[0]
            Assert-Equal 'Host ID' $organize.options.renameByName.hostID
            Assert-Equal 'Type' $organize.options.renameByName.hostPlatform
            Assert-Equal 'Minimum' $organize.options.renameByName.'Value #C'
            Assert-Equal 'Latest' $organize.options.renameByName.'Trend #B'
            Assert-Equal 'Exporter' $organize.options.renameByName.'Value #D'
            $links = @(Get-OverrideProperty (Get-Override $panel 'Host ID') 'links')
            Assert-Equal '${aggregator}/go/host?host=${__data.fields.hostIdDashed}&pool=${pool}' $links[1].url
        }
    }
}

Describe 'failure class documentation links' {
    It 'links every class to its own documented meaning' {
        $panel = Get-Panel -ID 15
        $links = @(Get-OverrideProperty (Get-Override $panel 'Failure class') 'links')
        Assert-Equal 1 $links.Count
        $url = $links[0].url.Replace('${__value.raw}', 'network_timeout')
        Assert-Equal 'https://yuruna.link/42820e91#failure-class-network_timeout' $url
        Assert-True ([IO.File]::ReadAllText((Join-Path $repoRoot 'docs/failure-schema.md')).Contains('<a id="failure-class-network_timeout"></a>'))
        Assert-True ([bool]$links[0].targetBlank)
    }
}

Describe 'guest failures and image performance on the Yuruna hosts dashboard' {
    It 'shows each guest and diagnostic separately while counting only failed steps' {
        $panel = Get-Panel -ID 10
        $query = $panel.targets[0].expr
        Assert-True ($query.Contains('event="step_failure"') -and $query.Contains('event="failure_diagnostic"'))
        Assert-True ($query.Contains('command!=""') -and $query.Contains('line_format'))
        foreach ($field in 'hostID','guestKey','actionVerb','stepNumber','failureClass','severity','description','command','errorMessage','attempt','maxAttempts') {
            Assert-True ($query.Contains(".$field")) "missing $field"
        }
        Assert-True ($query -notmatch 'hostname|executionTail|reproCommand|__line__')
        Assert-Equal 'none' $panel.options.dedupStrategy
        $histogram = (Get-Panel -ID 15).targets[0].expr
        Assert-True ($histogram.Contains('event="step_failure"') -and -not $histogram.Contains('failure_diagnostic'))
    }

    It 'compares only measured <Rate> values for the last completed operation per host' -ForEach @(
        @{ID=34; Rate='transferBytesPerSecond'}
        @{ID=35; Rate='verifyBytesPerSecond'}
    ) {
        $panel = Get-Panel -ID $ID
        $target = $panel.targets[0]
        Assert-Equal 'Bps' $panel.fieldConfig.defaults.unit
        Assert-Equal 'yuruna-loki' $panel.datasource.uid
        Assert-True ($panel.description.Contains('https://yuruna.link/422226cb'))
        Assert-True ($target.queryType -eq 'instant')
        Assert-True ($target.expr.Contains('last_over_time({pool=~"$pool", src="event"} | json | event="image_progress"'))
        Assert-True ($target.expr.Contains("| $Rate > 0 | unwrap $Rate") -and $target.expr.Contains('| __error__="" [$__range]) by (hostID)'))
        Assert-Equal '{{hostID}}' $target.legendFormat
    }

    It 'keeps individual agent, transfer and verification measurements visible in the same drill-down' {
        $row = Get-Panel -ID 8
        Assert-Equal 3 @($row.panels | Where-Object { $_.id -in 34,35,36 }).Count
        $query = (Get-Panel -ID 36).targets[0].expr
        Assert-True ($query.Contains('event="image_progress"') -and $query.Contains('line_format'))
        foreach ($field in 'hostID','guestKey','imageKey','phase','agentPhase','phaseElapsedMs','bytes','totalBytes','retryCount','remainingSeconds','resumeOffset','queueDurationMs','hashDurationMs','hashBytes') {
            Assert-True ($query.Contains(".$field")) "missing $field"
        }
    }
}

Describe 'host restarts and runner faults on the Yuruna hosts dashboard' {
    It 'lists the restart, fault, lost-runner and silent-host events from the pool event stream, and no other event' {
        $panel = Get-Panel -ID 33
        Assert-Equal 1 @((Get-Panel -ID 8).panels | Where-Object { $_.id -eq 33 }).Count 'the panel belongs to the incidents & cycle events drill-down'
        Assert-Equal 'logs' $panel.type
        Assert-Equal 'yuruna-loki' $panel.datasource.uid
        $targets = @($panel.targets)
        Assert-Equal 1 $targets.Count
        $query = [regex]::Match($targets[0].expr, '^\{pool=~"\$pool", src="event"\} \| json \| event=~"(?<names>[^"]+)"$')
        Assert-True $query.Success "the panel reads the pool event stream by event name: $($targets[0].expr)"
        # Run the selector as Loki does: a regex label filter matches the whole
        # value, case-sensitively.
        $names = [regex]::new('^(?:' + $query.Groups['names'].Value + ')$')
        foreach ($eventName in 'host_restart', 'runner_fault', 'runner_ended_by_signal', 'runner_lost', 'host_unreachable', 'host_dropped') {
            Assert-True $names.IsMatch($eventName) "the panel must show $eventName"
        }
        foreach ($eventName in 'step_failure', 'step_end', 'cycle_start', 'cycle_end', 'boot_recovery_completed', 'runner_state_transition', 'pending_cycle_events_dropped') {
            Assert-True (-not $names.IsMatch($eventName)) "the panel must not show $eventName"
        }
        Assert-True ([string]$panel.description).Contains('https://yuruna.link/422226cb') 'the description links the dashboard guide'
    }
}

Describe 'the dashboard the proxy is seeded with' {

    It 'is byte-identical to the canonical file in the repo' {
        # cloud-init writes the inline copy once, at build time; the repo file is
        # what Sync-YurunaHostsDashboard pushes to a running proxy. A correction
        # in one of the two leaves a rebuilt VM disagreeing with every other.
        Assert-True ([string]::Equals($script:DashboardText, (Get-SeededDashboard), [StringComparison]::Ordinal)) `
            'the seeded dashboard must match the canonical file byte for byte'
    }

    It 'still carries the placeholder cloud-init rewrites into an aggregator URL' {
        Assert-True ($script:DashboardText -match 'AGGREGATOR_BASE_PLACEHOLDER') `
            -Because 'every /go/ link is built from the aggregator variable the guest fills in'
    }
}
