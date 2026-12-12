<#PSScriptInfo
.VERSION 2026.12.11
.GUID 42b86905-6f08-4020-9f8c-68c7b31b76ef
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test extension service manifest marker sdk pester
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
    Pester coverage for the extension-service interface: the area manifests,
    the shared runtime marker, the derived VM roster, and the guard that keeps
    each service's mirrored copy of the Go SDK identical to the canonical one.
.DESCRIPTION
    Four properties carry the whole interface, and each of them is one wrong
    line away from failing silently:

      - the manifest reads WITHOUT a YAML parser, because the roster is imported
        on its own by the reboot sweep and by cleanup paths;
      - a marker advertises its address under both the uniform key and the
        area's own, so a consumer written against either resolves it;
      - the SDK mirrors are byte-identical to test/extension/extension-sdk/,
        or three services quietly drift apart again; and
      - the presence beacon runs at one cadence, declared identically wherever
        it is written down and bounded by the aggregator's health grace.

    Throw-based assertions (no Should), so the file runs standalone.
    Run: pwsh -NoProfile -File test/modules/Test.ExtensionService.Tests.ps1
#>

BeforeAll {
$here     = Split-Path -Parent $PSCommandPath
$TestRoot = Split-Path -Parent $here
$script:RepoRoot = Split-Path -Parent $TestRoot
Import-Module (Join-Path $here 'Test.ExtensionService.psm1') -Force -DisableNameChecking

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

# Go duration literals, limited to the units the extension-config schema's
# beaconInterval pattern admits.
function ConvertFrom-GoDuration {
    param(
        [Parameter(Position = 0)][string]$Duration,
        [Parameter(Position = 1)][string]$Site
    )
    if ($Duration -notmatch '^([0-9]+)(ns|us|ms|s|m|h)$') {
        throw "$Site is not a Go duration literal: '$Duration'"
    }
    $count = [double]$Matches[1]
    $unit  = $Matches[2]
    $scale = @{ ns = 1e-9; us = 1e-6; ms = 1e-3; s = 1; m = 60; h = 3600 }
    $count * $scale[$unit]
}


function ConvertFrom-GoConstDuration {
    param(
        [Parameter(Position = 0)][string]$Text,
        [Parameter(Position = 1)][string]$Pattern,
        [Parameter(Position = 2)][string]$Site
    )
    if ($Text -notmatch $Pattern) { throw "no $Site" }
    $count = [double]$Matches[1]
    $unit  = $Matches[2]
    $scale = @{ Nanosecond = 1e-9; Microsecond = 1e-6; Millisecond = 1e-3; Second = 1; Minute = 60; Hour = 3600 }
    if (-not $scale.ContainsKey($unit)) { throw "$Site names an unknown time unit '$unit'" }
    $count * $scale[$unit]
}

# Every place the three beaconing services write their cadence down. The
# aggregator is absent by design: it is the endpoint beacons are sent TO.
function Get-BeaconCadenceSite {
    param([Parameter(Position = 0)][string]$RepoRoot)

    foreach ($area in @('stash-service', 'pool-control-service', 'download-agent-service')) {
        $seed = [IO.Path]::Combine($RepoRoot, 'guest', 'ubuntu.server.26', "ubuntu.server.26.$area.sh")
        $text = Get-Content -Raw -LiteralPath $seed
        if ($text -notmatch 'PRESENCE_INTERVAL="\$\{[A-Z_]+:-([0-9a-z]+)\}"') {
            throw "no PRESENCE_INTERVAL default in $seed"
        }
        $literal = $Matches[1]
        [pscustomobject]@{
            Site    = "$area bring-up PRESENCE_INTERVAL"
            Literal = $literal
            Seconds = ConvertFrom-GoDuration -Duration $literal -Site "$area bring-up PRESENCE_INTERVAL"
        }

        $configGo = [IO.Path]::Combine($RepoRoot, 'test', 'extension', $area, 'server', 'internal', 'config', 'config.go')
        [pscustomobject]@{
            Site    = "$area DefaultPresenceInterval"
            Literal = 'the daemon constant'
            Seconds = ConvertFrom-GoConstDuration -Text (Get-Content -Raw -LiteralPath $configGo) `
                -Pattern 'DefaultPresenceInterval\s*=\s*([0-9]+)\s*\*\s*time\.([A-Za-z]+)' `
                -Site "DefaultPresenceInterval in $configGo"
        }

        $manifest = [IO.Path]::Combine($RepoRoot, 'config', 'template', "$area.config.yml.template")
        $text = Get-Content -Raw -LiteralPath $manifest
        if ($text -notmatch '(?m)^\s*beaconInterval:\s*([0-9a-z]+)\s*$') {
            throw "no beaconInterval in $manifest"
        }
        $literal = $Matches[1]
        [pscustomobject]@{
            Site    = "$area beaconInterval"
            Literal = $literal
            Seconds = ConvertFrom-GoDuration -Duration $literal -Site "$area beaconInterval"
        }
    }
}

}

Describe 'Get-ExtensionServiceManifest' {
    It 'uses the framework template from the parser-free service reader' {
        $root = Join-Path $TestDrive 'standalone-roster'
        $area = 'fixture-service'
        $ext = Join-Path $root 'test/extension'
        $base = Join-Path $ext $area
        $template = Join-Path $root "config/template/$area.config.yml.template"
        $current = Join-Path $root "config/current/$area.config.yml"
        $null = New-Item -ItemType Directory -Force -Path $base, (Split-Path -Parent $template), (Split-Path -Parent $current)
        [IO.File]::WriteAllText((Join-Path $base "$area.config.yml"), "service:`n  healthPort: 9000")
        [IO.File]::WriteAllText($template, "service:`n  healthPort: 8300")
        [IO.File]::WriteAllText($current, 'active: [operator]')
        InModuleScope Test.ExtensionService -Parameters @{ Checkout = $root; ExtensionRoot = $ext; AreaName = $area; TemplatePath = $template } {
            param($Checkout, $ExtensionRoot, $AreaName, $TemplatePath)
            $oldRoot = $script:RepoRoot
            $oldExt = $script:ExtensionDir
            try {
                $script:RepoRoot = $Checkout
                $script:ExtensionDir = $ExtensionRoot
                function ConvertFrom-Yaml { throw 'The service roster must work without YAML.' }
                (Get-ExtensionServiceManifest -Area $AreaName).HealthPort | Should -Be 8300
                $mtime = [IO.File]::GetLastWriteTimeUtc($TemplatePath)
                [IO.File]::WriteAllText($TemplatePath, "service:`n  healthPort: 8310")
                [IO.File]::SetLastWriteTimeUtc($TemplatePath, $mtime)
                (Get-ExtensionServiceManifest -Area $AreaName).HealthPort | Should -Be 8310
                [IO.File]::Delete($TemplatePath)
                Get-ExtensionServiceManifest -Area $AreaName | Should -BeNullOrEmpty
            } finally {
                $script:RepoRoot = $oldRoot
                $script:ExtensionDir = $oldExt
            }
        }
    }

    It 'reads a service block without a YAML parser' {
        # The reader never calls one: the roster is imported standalone by the
        # reboot sweep, where nothing has loaded a parser, and an empty roster
        # leaves a rebooted host's service VMs off.
        $body = Get-Content -Raw -LiteralPath (Join-Path $here 'Test.ExtensionService.psm1')
        Assert-False ($body -match 'ConvertFrom-Yaml') 'the manifest reader depends on no YAML parser'

        $m = Get-ExtensionServiceManifest -Area 'stash-service'
        Assert-True ($null -ne $m) 'stash-service declares a service manifest'
        Assert-Equal 'yuruna-stash-service' $m.VMName
        Assert-Equal 80 $m.HealthPort
        Assert-Equal 'Start-StashServiceVM.ps1' $m.StartScript
        Assert-Equal 'stashBaseUrl' $m.MarkerBaseUrlKey
        Assert-Equal '/healthz' $m.HealthPath
    }
    It 'returns nothing for an area that is not a service' {
        foreach ($area in @('authentication', 'notification')) {
            Assert-Equal $null (Get-ExtensionServiceManifest -Area $area) -Because "$area is code the cycle loads, not a service"
        }
    }
    It 'returns nothing for an area that does not exist' {
        Assert-Equal $null (Get-ExtensionServiceManifest -Area 'no-such-area')
    }
    It 'declares a write gate for every service with a destructive route' {
        # The rule the interface exists to make checkable: a route that rewrites
        # host or pool configuration, or destroys stored artifacts, takes the
        # lab token.
        $gates = @{}
        foreach ($m in (Get-ExtensionServiceManifestAll)) { $gates[$m.Area] = $m.WriteGate }
        foreach ($area in @('pool-control-service', 'download-agent-service', 'pool-aggregator-service')) {
            Assert-Equal 'lab-token' $gates[$area] -Because "$area changes host or pool configuration"
        }
        Assert-Equal 'lab-token' $gates['stash-service'] -Because 'deleting a stash destroys stored artifacts, pool-wide'
    }
    It 'gives every declared service a display name' {
        foreach ($m in (Get-ExtensionServiceManifestAll)) {
            Assert-True (-not [string]::IsNullOrWhiteSpace($m.DisplayName)) "$($m.Area) declares a displayName"
        }
    }
}

Describe 'Get-ExtensionServiceManifestAll' {
    It 'excludes a service that runs inside another area''s VM' {
        # The pool aggregator has no VM of its own -- it lives in the
        # caching-proxy VM -- so it must not appear in a roster of VMs to start.
        $withVm = @(Get-ExtensionServiceManifestAll -WithVMOnly | ForEach-Object { $_.Area })
        $all    = @(Get-ExtensionServiceManifestAll | ForEach-Object { $_.Area })
        Assert-True ($all -contains 'pool-aggregator-service')
        Assert-False ($withVm -contains 'pool-aggregator-service')
    }
    It 'covers the three service VMs' {
        $areas = @(Get-ExtensionServiceManifestAll -WithVMOnly | ForEach-Object { $_.Area })
        foreach ($area in @('stash-service', 'pool-control-service', 'download-agent-service')) {
            Assert-True ($areas -contains $area) "$area declares a VM"
        }
    }
}

Describe 'Get-ExtensionServiceVmRoster' {
    It 'keys each row by the area slug without its -service suffix' {
        $keys = @(Get-ExtensionServiceVmRoster | ForEach-Object { $_.Key })
        foreach ($key in @('stash', 'pool-control', 'download-agent')) {
            Assert-True ($keys -contains $key) "roster carries '$key'"
        }
    }
    It 'names a start script that exists' {
        # A manifest names the bare file; the service lifecycle scripts all live
        # in test/service/, so supplying the folder is the caller's job -- the
        # same resolution Invoke-PoolWorkerServiceTeardown performs on StopScript.
        $serviceDir = Join-Path $TestRoot 'service'
        foreach ($row in (Get-ExtensionServiceVmRoster)) {
            Assert-True (Test-Path -LiteralPath (Join-Path $serviceDir $row.StartScript)) "$($row.StartScript) exists"
        }
    }
}

Describe 'the runtime marker' {
    BeforeEach { $script:dir = New-YurunaTestTempDir -Prefix 'yuruna-ext' }
    AfterEach { Remove-YurunaTestTempDir $script:dir }

    It 'writes the address under BOTH the uniform key and the area''s own' {
        # A consumer built before the uniform key reads only the per-service one,
        # and a host can run a framework newer than the aggregator it reports to.
        $path = Write-ExtensionServiceMarker -Area 'stash-service' -RuntimeDir $script:dir `
            -Active $true -HostType 'host.windows.hyper-v' -BaseUrl 'http://10.0.0.9'
        Assert-True (Test-Path -LiteralPath $path)
        $m = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json
        Assert-Equal 'http://10.0.0.9' $m.baseUrl
        Assert-Equal 'http://10.0.0.9' $m.stashBaseUrl
        Assert-Equal 'yuruna-stash-service' $m.vmName -Because 'the VM name defaults from the manifest'
        Assert-Equal 'stash-service' $m.area
    }
    It 'is byte-stable across a re-write that changes nothing' {
        $stamp  = '2026-08-03T12:00:00Z'
        $params = @{ Area = 'stash-service'; RuntimeDir = $script:dir; Active = $true; BaseUrl = 'http://10.0.0.9'; StartedAtUtc = $stamp }
        $first  = Get-Content -Raw -LiteralPath (Write-ExtensionServiceMarker @params)
        $second = Get-Content -Raw -LiteralPath (Write-ExtensionServiceMarker @params)
        Assert-Equal $first $second -Because 'a marker rewritten with reshuffled keys reads as a change to everything that diffs it'
    }
    It 'appends service-specific extras in order' {
        $path = Write-ExtensionServiceMarker -Area 'pool-control-service' -RuntimeDir $script:dir `
            -Active $true -Extra ([ordered]@{ pid = 4242; port = 8081 })
        $m = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json
        Assert-Equal 4242 $m.pid
        Assert-Equal 8081 $m.port
    }
    It 'resolves the address from a legacy marker that has only the per-service key' {
        $legacy = [ordered]@{ active = $true; vmName = 'yuruna-stash-service'; stashBaseUrl = 'http://10.0.0.9' }
        [System.IO.File]::WriteAllText((Join-Path $script:dir 'stash-service.json'), ($legacy | ConvertTo-Json), [System.Text.UTF8Encoding]::new($false))
        $m = Read-ExtensionServiceMarker -Area 'stash-service' -RuntimeDir $script:dir
        Assert-Equal 'http://10.0.0.9' (Get-ExtensionServiceMarkerBaseUrl -Marker $m -Area 'stash-service')
    }
    It 'reads nothing from an absent or malformed marker rather than throwing' {
        Assert-Equal $null (Read-ExtensionServiceMarker -Area 'stash-service' -RuntimeDir $script:dir)
        Set-Content -LiteralPath (Join-Path $script:dir 'stash-service.json') -Value '{not json'
        Assert-Equal $null (Read-ExtensionServiceMarker -Area 'stash-service' -RuntimeDir $script:dir)
        Assert-Equal '' (Get-ExtensionServiceMarkerBaseUrl -Marker $null -Area 'stash-service')
    }
    It 'removes a marker and reports whether one was there' {
        [void](Write-ExtensionServiceMarker -Area 'stash-service' -RuntimeDir $script:dir -Active $true)
        Assert-True  (Remove-ExtensionServiceMarker -Area 'stash-service' -RuntimeDir $script:dir -Confirm:$false)
        Assert-False (Remove-ExtensionServiceMarker -Area 'stash-service' -RuntimeDir $script:dir -Confirm:$false)
    }
}

Describe 'the deployment identity a marker records' {
    BeforeEach { $script:dir = New-YurunaTestTempDir -Prefix 'yuruna-ext' }
    AfterEach { Remove-YurunaTestTempDir $script:dir }

    It 'writes hostingMode only when a caller passes it, so existing markers stay byte-identical' {
        $stamp  = '2026-08-03T12:00:00Z'
        $params = @{ Area = 'stash-service'; RuntimeDir = $script:dir; Active = $true; BaseUrl = 'http://10.0.0.9'; StartedAtUtc = $stamp }
        $plain = Get-Content -Raw -LiteralPath (Write-ExtensionServiceMarker @params)
        Assert-False ($plain -match 'hostingMode') 'no key appears for a caller that did not ask for one'
        $withMode = Get-Content -Raw -LiteralPath (Write-ExtensionServiceMarker @params -HostingMode 'vm')
        $m = $withMode | ConvertFrom-Json
        Assert-Equal 'vm' $m.hostingMode
        $names = @($m.PSObject.Properties.Name)
        Assert-Equal ([Array]::IndexOf($names, 'baseUrl') + 1) ([Array]::IndexOf($names, 'hostingMode')) -Because 'hostingMode follows baseUrl, ahead of the per-service key'
        $again = Get-Content -Raw -LiteralPath (Write-ExtensionServiceMarker @params)
        Assert-Equal $plain $again -Because 'dropping the parameter again restores the original bytes'
    }

    It 'reports no deployment when there is no marker' {
        $id = Get-ExtensionServiceDeploymentIdentity -Area 'pool-control-service' -RuntimeDir $script:dir
        Assert-False $id.MarkerPresent
        Assert-Equal 'unknown' $id.HostingMode
        Assert-Equal 'none' $id.HostingModeSource
    }

    It 'reads an explicit host-process marker with its pid, port and start time' {
        [void](Write-ExtensionServiceMarker -Area 'pool-control-service' -RuntimeDir $script:dir -Active $true -BaseUrl 'http://10.0.0.5:8090/' `
                -HostingMode 'host-process' -Extra ([ordered]@{ pid = 4242; port = 8090; processStartUnixMs = 1790000000000 }))
        $id = Get-ExtensionServiceDeploymentIdentity -Area 'pool-control-service' -RuntimeDir $script:dir
        Assert-True $id.MarkerPresent
        Assert-Equal 'host-process' $id.HostingMode
        Assert-Equal 'marker' $id.HostingModeSource
        Assert-Equal 4242 $id.Pid
        Assert-Equal 8090 $id.Port
        Assert-Equal 1790000000000 $id.ProcessStartUnixMs
        Assert-Equal 'yuruna-pool-control-service' $id.VMName -Because 'the marker writer still fills the manifest VM name'
    }

    It 'infers host-process from a legacy marker that only carries a pid' {
        [void](Write-ExtensionServiceMarker -Area 'pool-control-service' -RuntimeDir $script:dir -Active $true -Extra ([ordered]@{ pid = 77; port = 8090 }))
        $id = Get-ExtensionServiceDeploymentIdentity -Area 'pool-control-service' -RuntimeDir $script:dir
        Assert-Equal 'host-process' $id.HostingMode
        Assert-Equal 'inferred-pid' $id.HostingModeSource
        Assert-Null $id.ProcessStartUnixMs
    }

    It 'infers a VM from a marker without a pid, and keeps a custom VM name' {
        [void](Write-ExtensionServiceMarker -Area 'stash-service' -RuntimeDir $script:dir -Active $true -VMName 'custom-stash')
        $id = Get-ExtensionServiceDeploymentIdentity -Area 'stash-service' -RuntimeDir $script:dir
        Assert-Equal 'vm' $id.HostingMode
        Assert-Equal 'inferred-default' $id.HostingModeSource
        Assert-Equal 'custom-stash' $id.VMName
    }

    It 'calls an unrecognized hostingMode unknown, and survives a malformed marker' {
        $odd = [ordered]@{ active = $true; vmName = 'yuruna-stash-service'; hostingMode = 'container'; pid = 'not-a-number' }
        [System.IO.File]::WriteAllText((Join-Path $script:dir 'stash-service.json'), ($odd | ConvertTo-Json), [System.Text.UTF8Encoding]::new($false))
        $id = Get-ExtensionServiceDeploymentIdentity -Area 'stash-service' -RuntimeDir $script:dir
        Assert-Equal 'unknown' $id.HostingMode
        Assert-Null $id.Pid -Because 'a non-numeric pid is not a pid'
        Set-Content -LiteralPath (Join-Path $script:dir 'stash-service.json') -Value '{not json'
        $broken = Get-ExtensionServiceDeploymentIdentity -Area 'stash-service' -RuntimeDir $script:dir
        Assert-False $broken.MarkerPresent
    }
}

Describe 'Get-ExtensionServiceHostProcessState' {
    It 'verifies a live process by name and recorded start time' {
        $lookup = { param($ProcessId) $null = $ProcessId; [pscustomobject]@{ Name = 'pool-control-service'; Path = '/x/pool-control-service'; StartUnixMs = [long]1790000000500 } }
        $state = Get-ExtensionServiceHostProcessState -ProcessId 4242 -ProcessStartUnixMs 1790000000000 -ProcessLookup $lookup
        Assert-True $state.IdentityVerified
        Assert-True $state.StartTimeMatches
        Assert-Equal 'ok' $state.Reason
    }
    It 'refuses a recycled pid whose start time moved' {
        $lookup = { param($ProcessId) $null = $ProcessId; [pscustomobject]@{ Name = 'pool-control-service'; Path = ''; StartUnixMs = [long]1790000090000 } }
        $state = Get-ExtensionServiceHostProcessState -ProcessId 4242 -ProcessStartUnixMs 1790000000000 -ProcessLookup $lookup
        Assert-False $state.IdentityVerified
        Assert-Equal 'start-time-mismatch' $state.Reason
    }
    It 'refuses a process with another name' {
        $lookup = { param($ProcessId) $null = $ProcessId; [pscustomobject]@{ Name = 'bash'; Path = '/usr/bin/bash'; StartUnixMs = [long]1 } }
        $state = Get-ExtensionServiceHostProcessState -ProcessId 4242 -ProcessLookup $lookup
        Assert-True $state.Alive
        Assert-False $state.IdentityVerified
        Assert-Equal 'name-mismatch' $state.Reason
    }
    It 'accepts the kernel''s fifteen-character truncation of the name when no start time was recorded' {
        $lookup = { param($ProcessId) $null = $ProcessId; [pscustomobject]@{ Name = 'pool-control-se'; Path = ''; StartUnixMs = $null } }
        $state = Get-ExtensionServiceHostProcessState -ProcessId 4242 -ProcessLookup $lookup
        Assert-True $state.IdentityVerified
        Assert-Null $state.StartTimeMatches
    }
    It 'reports a dead pid as not-running' {
        $state = Get-ExtensionServiceHostProcessState -ProcessId 4242 -ProcessLookup { param($ProcessId) $null = $ProcessId; $null }
        Assert-False $state.Alive
        Assert-Equal 'not-running' $state.Reason
    }
    It 'checks a real disposable process through the default lookup' {
        $child = Start-Process -FilePath (Get-Command pwsh).Source -ArgumentList @('-NoLogo', '-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 30') -PassThru
        try {
            $start = [DateTimeOffset]::new($child.StartTime).ToUnixTimeMilliseconds()
            $state = Get-ExtensionServiceHostProcessState -ProcessId $child.Id -ProcessStartUnixMs $start -ExpectedName 'pwsh'
            Assert-True $state.IdentityVerified "a live pwsh is verified by name and start time ($($state.Reason))"
            $wrong = Get-ExtensionServiceHostProcessState -ProcessId $child.Id -ExpectedName 'pool-control-service'
            Assert-Equal 'name-mismatch' $wrong.Reason
        } finally {
            Stop-Process -Id $child.Id -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'Get-ActiveExtensionService' {
    BeforeEach { $script:dir = New-YurunaTestTempDir -Prefix 'yuruna-ext' }
    AfterEach { Remove-YurunaTestTempDir $script:dir }

    It 'reports every marked service and its advertised target' {
        [void](Write-ExtensionServiceMarker -Area 'stash-service' -RuntimeDir $script:dir -Active $true -BaseUrl 'http://10.0.0.9')
        [void](Write-ExtensionServiceMarker -Area 'pool-control-service' -RuntimeDir $script:dir -Active $true -BaseUrl 'http://10.0.0.11/')
        $active = Get-ActiveExtensionService -RuntimeDir $script:dir
        Assert-Equal 2 @($active.Areas).Count
        Assert-Equal 'http://10.0.0.9'  $active.Targets['stash-service']
        Assert-Equal 'http://10.0.0.11/' $active.Targets['pool-control-service']
    }
    It 'treats an explicit active:false as not running' {
        [void](Write-ExtensionServiceMarker -Area 'stash-service' -RuntimeDir $script:dir -Active $false -BaseUrl 'http://10.0.0.9')
        Assert-Equal 0 @((Get-ActiveExtensionService -RuntimeDir $script:dir).Areas).Count
    }
    It 'ignores a runtime file that is not an extension marker' {
        # The registration writer's runtime dir holds project.access.json and
        # host-network.json alongside the markers; reading either as a service
        # would advertise an area that does not exist.
        foreach ($name in @('project.access.json', 'host-network.json', 'status.json')) {
            Set-Content -LiteralPath (Join-Path $script:dir $name) -Value '{"active":true}'
        }
        Assert-Equal 0 @((Get-ActiveExtensionService -RuntimeDir $script:dir).Areas).Count
    }
    It 'reports nothing for an absent runtime dir rather than throwing' {
        $active = Get-ActiveExtensionService -RuntimeDir (Join-Path $script:dir 'nope')
        Assert-Equal 0 @($active.Areas).Count
    }
}

Describe 'the Go SDK is shared, not mirrored' {

    It 'leaves no copy of the SDK inside any service module' {
        # Mirroring the SDK into <service>/server/internal/yex would let each
        # daemon build from a copy of server/ alone -- at the price of 4,290
        # duplicated lines whose only guard is a byte-identity check. It stays
        # beside server/ as its own module instead.
        foreach ($goMod in (Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'test/extension') -Directory |
                ForEach-Object { Join-Path $_.FullName 'server/go.mod' } | Where-Object { Test-Path -LiteralPath $_ })) {
            $mirror = Join-Path (Split-Path -Parent $goMod) 'internal/yex'
            Assert-True (-not (Test-Path -LiteralPath $mirror)) "$mirror is a reintroduced SDK mirror; stage the module instead"
        }
    }

    It 'wires every Go service to the SDK module by path, not by copy' {
        # The three pieces that make the shared module resolve. A service with
        # the require but no replace builds only where the module is published;
        # one with neither silently falls back to looking for a directory that
        # is no longer there.
        $sdkPath = 'yuruna.com/test/extension/extension-sdk'
        $wired = 0
        foreach ($goMod in (Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'test/extension') -Directory |
                ForEach-Object { Join-Path $_.FullName 'server/go.mod' } | Where-Object { Test-Path -LiteralPath $_ })) {
            $text = Get-Content -Raw -LiteralPath $goMod
            $dir  = Split-Path -Parent $goMod
            $usesSdk = @(Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.go' -ErrorAction SilentlyContinue |
                    Where-Object { (Get-Content -Raw -LiteralPath $_.FullName) -match [regex]::Escape($sdkPath) })
            if ($usesSdk.Count -eq 0) { continue }
            $wired++
            Assert-Match -Pattern ([regex]::Escape($sdkPath)) -Actual $text -Because "$goMod imports the SDK but does not require it"
            Assert-Match -Pattern 'replace\s+yuruna\.com/test/extension/extension-sdk\s*=>\s*\.\./extension-sdk' -Actual $text `
                -Because "$goMod must resolve the SDK from the sibling the guest stages"
        }
        Assert-True ($wired -ge 3) "expected at least three services wired to the SDK, found $wired"
    }

    It 'installs the binary from the directory it built in' {
        # The bug this caught, in the only place it could be caught: moving the
        # build into $BUILD/server left `install "$BUILD/<name>"` pointing at the
        # old layout. go build succeeded, the binary existed, and the bring-up
        # died one line later with "install: No such file or directory" -- on the
        # guest, minutes into a VM boot. Build dir and install source must agree.
        $guestDir = Join-Path $script:RepoRoot 'guest/ubuntu.server.26'
        foreach ($s in (Get-ChildItem -LiteralPath $guestDir -File -Filter '*-service.sh' -ErrorAction SilentlyContinue)) {
            $text = Get-Content -Raw -LiteralPath $s.FullName
            if ($text -notmatch '\$BUILD/server') { continue }
            foreach ($m in [regex]::Matches($text, 'install[^\n]*?"(\$BUILD[^"]*)"')) {
                Assert-Match -Pattern '^\$BUILD/server/' -Actual $m.Groups[1].Value `
                    -Because "$($s.Name) builds in `$BUILD/server but installs from $($m.Groups[1].Value)"
            }
        }
    }

    It 'stages the SDK beside server in every guest bring-up' {
        # The replace directive points at ../extension-sdk, so the build dir must
        # hold BOTH. A bring-up that copies only server/ would fail to resolve
        # the module -- and would do so on the guest, long after the change.
        # The copy lives once, in the shared bring-up helper, so the helper has
        # to stage both halves and every seed has to build from what it staged.
        $helperPath = Join-Path $script:RepoRoot 'automation/yuruna-service-bringup.sh'
        $helper     = Get-Content -Raw -LiteralPath $helperPath
        $stageFn    = [regex]::Match($helper, '(?ms)^yuruna_service_stage\(\)\s*\{.*?^\}').Value
        $buildFn    = [regex]::Match($helper, '(?ms)^yuruna_service_build\(\)\s*\{.*?^\}').Value
        Assert-True ([bool]$stageFn) 'yuruna-service-bringup.sh must define yuruna_service_stage'
        Assert-True ([bool]$buildFn) 'yuruna-service-bringup.sh must define yuruna_service_build'
        Assert-Match -Pattern '\$server/\.\./\.\.[^\n]*/extension-sdk' -Actual $stageFn -Because 'the helper must locate the SDK beside the service directory'
        Assert-Match -Pattern 'cp -r[^\n]*"\$server"\s+"\$stage/server"' -Actual $stageFn -Because 'the helper must stage server/'
        Assert-Match -Pattern 'cp -r[^\n]*"\$sdk"\s+"\$stage/extension-sdk"' -Actual $stageFn -Because 'the helper must stage the SDK beside server/'
        Assert-Match -Pattern 'cd "\$stage/server"' -Actual $buildFn -Because 'the helper must build from the staged server/'

        $guestDir = Join-Path $script:RepoRoot 'guest/ubuntu.server.26'
        $scripts  = @(Get-ChildItem -LiteralPath $guestDir -File -Filter '*-service.sh' -ErrorAction SilentlyContinue)
        Assert-True ($scripts.Count -ge 3) "expected the service bring-up scripts, found $($scripts.Count)"
        foreach ($s in $scripts) {
            $text = Get-Content -Raw -LiteralPath $s.FullName
            Assert-Match -Pattern 'yuruna-service-bringup\.sh'                   -Actual $text -Because "$($s.Name) must source the shared bring-up helper"
            Assert-Match -Pattern 'BUILD="\$\(yuruna_service_stage "\$SERVER_DIR"' -Actual $text -Because "$($s.Name) must stage server/ and the SDK through the helper"
            Assert-Match -Pattern 'yuruna_service_build "\$BUILD"'               -Actual $text -Because "$($s.Name) must build from what it staged"
        }
    }
}

Describe 'the presence beacon cadence' {
    It 'is one value across bring-up, daemon default and manifest' {
        # Three kinds of file carry it and only two of them are code: the
        # bring-up default is what ships, the daemon constant applies when the
        # flag is absent, and the manifest value is read by nothing at runtime
        # -- so a manifest that drifts stays invisible until someone trusts it.
        $sites = @(Get-BeaconCadenceSite -RepoRoot $script:RepoRoot)
        Assert-Equal 9 $sites.Count 'three beaconing services, three declarations each'
        $spread = @($sites | ForEach-Object { $_.Seconds } | Sort-Object -Unique)
        Assert-Equal 1 $spread.Count ('one cadence expected; found ' +
            (($sites | ForEach-Object { "$($_.Site)=$($_.Seconds)s" }) -join ', '))
    }

    It 'stays under the aggregator extension health grace' {
        # A re-announce is also how a renumbered service reports its new
        # address. Beacon slower than the grace and the pool holds neither the
        # refused old address nor the unannounced new one, for the difference --
        # an area that resolves to nothing while the service is up the whole time.
        $extensionsGo = [IO.Path]::Combine($script:RepoRoot, 'test', 'extension', 'pool-aggregator-service',
            'internal', 'extensions', 'extensions.go')
        $grace = ConvertFrom-GoConstDuration -Text (Get-Content -Raw -LiteralPath $extensionsGo) `
            -Pattern 'HealthGrace\s*=\s*([0-9]+)\s*\*\s*time\.([A-Za-z]+)' `
            -Site "HealthGrace in $extensionsGo"
        Assert-True ($grace -gt 0) 'the aggregator declares a health grace'
        foreach ($site in (Get-BeaconCadenceSite -RepoRoot $script:RepoRoot)) {
            Assert-True ($site.Seconds -lt $grace) `
                "$($site.Site) is $($site.Seconds)s, not under the ${grace}s health grace"
        }
    }

    It 'is not declared by the aggregator, which never beacons' {
        # The aggregator links none of the beacon code, so a cadence in its
        # manifest would describe behavior the service does not have.
        $dir = [IO.Path]::Combine($script:RepoRoot, 'test', 'extension', 'pool-aggregator-service')
        $manifest = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'config/template/pool-aggregator-service.config.yml.template')
        Assert-False ($manifest -match '(?m)^\s*beaconInterval:') 'the aggregator manifest declares no beaconInterval'
        $beaconing = @(Get-ChildItem -LiteralPath $dir -File -Filter '*.go' |
                Where-Object { (Get-Content -Raw -LiteralPath $_.FullName) -match 'extension-sdk/beacon' })
        Assert-Equal 0 $beaconing.Count 'the aggregator imports no beacon package'
    }
}

Describe 'the caching-proxy seed fetches the sources it builds' {
    It 'creates every nested source directory before fetching into it' {
        $seed = Get-Content (Join-Path $script:RepoRoot 'host/vmconfig/caching-proxy-service.base.user-data') -Raw
        $loops = [regex]::Matches($seed,
            'for f in (?<files>[^;]+); do\s+yr_fetch "test/extension/(?<area>[A-Za-z0-9._-]+)/\$f"')
        Assert-True ($loops.Count -ge 2) 'expected the per-service source fetch loops'

        foreach ($loop in $loops) {
            $area = $loop.Groups['area'].Value
            $directories = @([regex]::Matches($seed.Substring(0, $loop.Index),
                    '(?m)^\s*mkdir -p (?<directories>[^\r\n]+)') |
                    ForEach-Object { $_.Groups['directories'].Value -split '\s+' })
            foreach ($name in ($loop.Groups['files'].Value -split '\s+')) {
                $slash = $name.LastIndexOf('/')
                if ($slash -lt 0) { continue }
                $directory = '/opt/' + $area + '/' + $name.Substring(0, $slash)
                Assert-True ($directories -contains $directory) `
                    "$area : the seed fetches '$name' before creating '$directory'"
            }
        }
    }

    It 'keeps the installed source manifest, fetch loop and runtime files identical' {
        $dir = Join-Path $script:RepoRoot 'test/extension/caching-proxy-service'
        $module = Import-Module (Join-Path $dir 'default.psm1') -Force -PassThru -DisableNameChecking
        $manifest = @( & $module { (Get-CachingProxyServiceInfo).SourceFiles } )
        $seed = Get-Content (Join-Path $script:RepoRoot 'host/vmconfig/caching-proxy-service.base.user-data') -Raw
        $loop = [regex]::Match($seed, 'for f in (?<files>[^;]+); do\s+yr_fetch "test/extension/caching-proxy-service/\$f"')
        $loop.Success | Should -BeTrue
        $fetched = @($loop.Groups['files'].Value -split '\s+' | Where-Object { $_ })
        $runtime = @(Get-ChildItem -LiteralPath $dir -File | Where-Object {
            ($_.Extension -in @('.go','.service','.sh') -and $_.Name -notlike '*_test.go') -or $_.Name -eq 'go.mod'
        } | ForEach-Object Name) + @('internal/catalog/registry.go')
        @(Compare-Object ($runtime | Sort-Object) ($fetched | Sort-Object)).Count | Should -Be 0
        @(Compare-Object ($runtime | Sort-Object) ($manifest | Sort-Object)).Count | Should -Be 0
        $manifest.Count | Should -Be (@($manifest | Sort-Object -Unique).Count)
    }

    It 'installs the <Unit> artifact fetched by the seed' -ForEach @(
        @{Unit='caching-proxy-service.service'}, @{Unit='git-mirror-worker.service'}, @{Unit='git-mirror-reader.service'}
    ) {
        $seed = Get-Content (Join-Path $script:RepoRoot 'host/vmconfig/caching-proxy-service.base.user-data') -Raw
        $install = @([regex]::Matches($seed, '(?m)^\s*install\s+[^\n]+') | ForEach-Object Value |
            Where-Object { $_ -match ('\b'+[regex]::Escape($Unit)+'\b') -and $_ -match '/etc/systemd/system/' })
        $install.Count | Should -Be 1
    }

    It 'installs the CGI wrapper with root ownership and executable permissions' {
        $seed = Get-Content (Join-Path $script:RepoRoot 'host/vmconfig/caching-proxy-service.base.user-data') -Raw
        $seed | Should -Match '(?m)^\s*install -o root -g root -m 0755 git-mirror-http-backend\.sh /usr/local/libexec/yuruna/'
    }

    It 'names every Go file on disk, and none that is not' {
        # The seed fetches a NAMED list of files, one yr_fetch each, then runs
        # `go build .` over whatever landed. A source file added to -- or
        # renamed in -- the repo and not added here is simply never fetched:
        # the build fails on a 404-emptied file, the daemon is never installed,
        # and the only symptom is the panel it feeds staying empty on a VM that
        # otherwise came up clean.
        $seed = [IO.Path]::Combine($script:RepoRoot, 'host', 'vmconfig', 'caching-proxy-service.base.user-data')
        $text = Get-Content -Raw -LiteralPath $seed
        $loops = [regex]::Matches($text,
            'for f in (?<files>[^;]+); do\s+yr_fetch "test/extension/(?<area>[A-Za-z0-9._-]+)/\$f"')
        Assert-True ($loops.Count -ge 2) "expected the seed's per-service fetch loops, found $($loops.Count)"

        # What the daemons in this seed actually import from the shared SDK. The
        # SDK holds packages no VM here builds -- webui ships the browser
        # runtime for the three extension service UIs, which are separate VMs --
        # and fetching one of those would add a wget that can fail for a file
        # `go build` never opens.
        $daemonAreas = @($loops | ForEach-Object { $_.Groups['area'].Value } |
                Where-Object { $_ -ne 'extension-sdk' })
        $sdkImportPattern = 'yuruna\.com/test/extension/extension-sdk/(?<pkg>[A-Za-z0-9._-]+)'
        $importedPackages = [Collections.Generic.HashSet[string]]::new()
        foreach ($area in $daemonAreas) {
            $dir = [IO.Path]::Combine($script:RepoRoot, 'test', 'extension', $area)
            if (-not (Test-Path -LiteralPath $dir)) { continue }
            foreach ($file in (Get-ChildItem -LiteralPath $dir -File -Filter '*.go' -Recurse -ErrorAction SilentlyContinue)) {
                foreach ($m in [regex]::Matches((Get-Content -Raw -LiteralPath $file.FullName), $sdkImportPattern)) {
                    [void]$importedPackages.Add($m.Groups['pkg'].Value)
                }
            }
        }
        # The set has to be what `go build` RESOLVES, not what the daemons name.
        # One SDK package importing another is compiled just the same, and a
        # package reached only that way appears in no file this seed fetches --
        # so a direct-imports-only set leaves it unstaged, the guest build fails
        # on a package nothing here mentions, and this gate passes while it does.
        # Walk to a fixed point. Test files are skipped: the guest compiles none
        # of them, so an import that only a test makes is not the seed's to stage.
        $sdkDir = [IO.Path]::Combine($script:RepoRoot, 'test', 'extension', 'extension-sdk')
        $pending = [Collections.Generic.Queue[string]]::new()
        foreach ($pkg in $importedPackages) { $pending.Enqueue($pkg) }
        while ($pending.Count -gt 0) {
            $pkgDir = [IO.Path]::Combine($sdkDir, $pending.Dequeue())
            if (-not (Test-Path -LiteralPath $pkgDir)) { continue }
            foreach ($file in (Get-ChildItem -LiteralPath $pkgDir -File -Filter '*.go' -Recurse -ErrorAction SilentlyContinue |
                        Where-Object { $_.Name -notlike '*_test.go' })) {
                foreach ($m in [regex]::Matches((Get-Content -Raw -LiteralPath $file.FullName), $sdkImportPattern)) {
                    if ($importedPackages.Add($m.Groups['pkg'].Value)) { $pending.Enqueue($m.Groups['pkg'].Value) }
                }
            }
        }

        foreach ($loop in $loops) {
            $area   = $loop.Groups['area'].Value
            $listed = @($loop.Groups['files'].Value -split '\s+' | Where-Object { $_ })
            $dir    = [IO.Path]::Combine($script:RepoRoot, 'test', 'extension', $area)
            Assert-True (Test-Path -LiteralPath $dir) "the seed fetches from test/extension/$area, which exists"

            foreach ($name in $listed) {
                Assert-True (Test-Path -LiteralPath (Join-Path $dir $name)) `
                    "$area : the seed fetches '$name', which is not in the repo"
            }
            # Test files are deliberately absent: `go build` never compiles
            # them, and fetching them would only add wgets that can fail.
            #
            # A loop whose names carry a slash is fetching a package tree -- the
            # shared SDK is fetched that way -- so the on-disk side has to walk
            # the tree too. Checking only the root would pass an SDK loop
            # vacuously, which is the shape of the bug this test exists for.
            $nested  = @($listed | Where-Object { $_ -match '/' }).Count -gt 0
            $params  = @{ LiteralPath = $dir; File = $true; Filter = '*.go'; ErrorAction = 'SilentlyContinue' }
            if ($nested) { $params['Recurse'] = $true }
            $sources = @(Get-ChildItem @params |
                    Where-Object { $_.Name -notlike '*_test.go' } |
                    ForEach-Object { ([IO.Path]::GetRelativePath($dir, $_.FullName)) -replace '\\', '/' })
            foreach ($name in $sources) {
                # An SDK package nothing here imports is not this seed's to
                # fetch. It is still covered: it has to be imported by SOME
                # daemon to exist, and that daemon's own bring-up stages the
                # whole SDK directory.
                if ($area -eq 'extension-sdk' -and $name -match '/') {
                    $pkg = ($name -split '/')[0]
                    if (-not $importedPackages.Contains($pkg)) { continue }
                }
                # Raw services stage one self-contained generated registry. A separate
                # generated Data constant is redundant only when its exact payload is
                # already in that registry and it contains no executable declarations.
                if ($name -match '^internal/catalog/(?!registry\.go$)[^/]+\.go$' -and
                    $listed -contains 'internal/catalog/registry.go') {
                    $catalogText = [IO.File]::ReadAllText((Join-Path $dir $name))
                    $constant = [regex]::Match($catalogText, '(?s)\A// Generated by tools/Invoke-CatalogCompile\.ps1.*?\npackage catalog\s+//[^`]+const Data\w+ = (`.*`)\s*\z')
                    Assert-True $constant.Success "$area : $name is not a standalone generated catalog constant"
                    $registryText = [IO.File]::ReadAllText((Join-Path $dir 'internal/catalog/registry.go'))
                    Assert-True ($registryText.Contains($constant.Groups[1].Value)) "$area : the staged registry does not contain the exact $name payload"
                    continue
                }
                Assert-True ($listed -contains $name) `
                    "$area : $name is part of the daemon but the seed never fetches it"
            }
        }

        # The narrowing above must not be able to swallow the whole check: at
        # least one SDK package has to be reached this way, or a seed that
        # fetched nothing from the SDK would pass in silence.
        Assert-True ($importedPackages.Count -gt 0) 'the daemons in this seed import no SDK package at all'
    }
}

Describe 'the caching-proxy management daemon ships runnable' {
    It 'permits the address family its own hostinfo route needs' {
        # /api/hostinfo enumerates this host's addresses, and Go reads the
        # interface table over a NETLINK socket. A unit that lists only
        # AF_INET/AF_INET6/AF_UNIX makes net.Interfaces() fail with "address
        # family not supported by protocol", and the daemon then reports no
        # addresses at all -- silently, because the enumeration error is folded
        # into an empty result by design. Its two neighbors in that VM never
        # enumerate, which is why they can restrict harder.
        $unit = [IO.Path]::Combine($script:RepoRoot, 'test', 'extension', 'caching-proxy-service', 'caching-proxy-service.service')
        $text = Get-Content -Raw -LiteralPath $unit
        if ($text -match '(?m)^RestrictAddressFamilies=(.*)$') {
            $families = @($Matches[1] -split '\s+' | Where-Object { $_ })
            Assert-True ($families -contains 'AF_NETLINK') `
                "the unit restricts address families to '$($families -join ' ')' but the daemon enumerates interfaces"
        }
    }

    It 'is told an aggregator it can actually announce to' {
        # The caching-proxy VM has NO /etc/yuruna/pool.env -- that file is baked
        # into the service VMs that must be told where the aggregator is, and
        # this VM is where the aggregator runs. Reading it here yielded an empty
        # URL, which disables the beacon, and the area then never appears in the
        # pool at all while every endpoint still answers.
        #
        # Loopback is equally wrong and fails differently: the announce handler
        # derives the advertised URL from the request's source address and
        # refuses a loopback one, so the beacon would be sent and rejected.
        $seed = [IO.Path]::Combine($script:RepoRoot, 'host', 'vmconfig', 'caching-proxy-service.base.user-data')
        $text = Get-Content -Raw -LiteralPath $seed
        Assert-True ($text -match '(?m)^\s*CPS_AGG=.*$') 'the seed sets an aggregator URL for the daemon'
        Assert-False ($text -match 'CPS_AGG=[^\n]*pool\.env') `
            'the caching-proxy VM has no pool.env; deriving the aggregator URL from it yields an empty value and kills the beacon'
        Assert-False ($text -match 'CACHING_PROXY_AGGREGATOR_URL=[^\n]*127\.0\.0\.1') `
            'the announce handler refuses a loopback source address, so a loopback aggregator URL beacons into a rejection'
    }
}

Describe 'the names a service VM answers to' {
    It 'collects the names a service VM answers to besides its own' {
        $config = [ordered]@{
            vmStart      = [ordered]@{ serviceHostNames = @('Stash.Lab', 'cache.lab.', ' '); cachingProxyIp = 'cache.lab' }
            repositories = [ordered]@{ mirror = [ordered]@{ url = 'http://mirror.lab/' } }
            pool         = [ordered]@{ configurationGitUrl = 'http://cache.lab/pool-configuration.git' }
        }
        Assert-Equal 'cache.lab,mirror.lab,stash.lab' (Get-ExtensionServiceHostNameSeed -Config $config)
        # Every address is served without an entry, so an address adds nothing.
        $addresses = [ordered]@{
            vmStart      = [ordered]@{ serviceHostNames = @('192.168.7.42'); cachingProxyIp = '192.168.7.42' }
            repositories = [ordered]@{ mirror = [ordered]@{ url = 'http://[fd00::1]/' } }
            pool         = [ordered]@{ configurationGitUrl = 'http://192.168.7.42/pool-configuration.git' }
        }
        Assert-Equal '' (Get-ExtensionServiceHostNameSeed -Config $addresses)
        Assert-Equal '' (Get-ExtensionServiceHostNameSeed -Config $null)
        Assert-Equal '' (Get-ExtensionServiceHostNameSeed -RepoRoot (Join-Path $TestDrive 'no-config'))
    }

    It 'refuses an entry that is neither a host name nor an address' {
        foreach ($bad in @('bad name', 'a/b', "x'y", '-lead')) {
            $config = [ordered]@{ vmStart = [ordered]@{ serviceHostNames = @('cache.lab', $bad) } }
            Assert-Throw { Get-ExtensionServiceHostNameSeed -Config $config } -Match '^service-host-name-invalid: vmStart\.serviceHostNames$' `
                -Because "'$bad' is no name a request can carry"
        }
    }

    It 'bakes the names into the three service seeds and hands them to each daemon' {
        $readsSeed = 'YURUNA_SERVICE_HOST_NAMES=''\(\.\*\)''.*/etc/yuruna/service-host-names\.env'
        foreach ($area in 'stash-service', 'download-agent-service', 'caching-proxy-service') {
            $seed = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot "host/vmconfig/$area.base.user-data")
            Assert-Match '(?ms)^\s*- path: /etc/yuruna/service-host-names\.env\s*$((?!^\s*- path:).)*?^\s*YURUNA_SERVICE_HOST_NAMES=''YURUNA_SERVICE_HOST_NAMES_PLACEHOLDER''\s*$' $seed `
                "the $area seed writes the names this host configured"
        }
        $stash = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'guest/ubuntu.server.26/ubuntu.server.26.stash-service.sh')
        Assert-Match "(?m)^ALLOWED_HOST_NAMES=.*$readsSeed" $stash 'the stash bring-up reads the seeded names'
        Assert-Match '(?m)^ALLOWED_HOST_NAMES=\$ALLOWED_HOST_NAMES$' $stash 'the stash environment file carries them'
        Assert-Match '(?m)^ExecStart=/usr/local/bin/stash-service .*--allowed-host-names=\\\$\{ALLOWED_HOST_NAMES\}' $stash 'the stash unit passes them'
        $agent = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'guest/ubuntu.server.26/ubuntu.server.26.download-agent-service.sh')
        Assert-Match "(?m)^ALLOWED_HOST_NAMES=.*$readsSeed" $agent 'the download-agent bring-up reads the seeded names'
        Assert-Match '(?m)^DOWNLOAD_AGENT_ALLOWED_HOST_NAMES=\$ALLOWED_HOST_NAMES$' $agent 'the download-agent environment file carries them'
        Assert-Match '(?m)^ExecStart=/usr/local/bin/download-agent-service .*--allowed-host-names=\\\$\{DOWNLOAD_AGENT_ALLOWED_HOST_NAMES\}' $agent 'the download-agent unit passes them'
        $unit = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'test/extension/caching-proxy-service/caching-proxy-service.service')
        Assert-Match '(?m)^\s*--allowed-host-names=\$\{CACHING_PROXY_ALLOWED_HOST_NAMES\}' $unit 'the caching-proxy unit passes them'
        $proxy = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'host/vmconfig/caching-proxy-service.base.user-data')
        Assert-Match "(?m)^\s*CPS_HOST_NAMES=.*$readsSeed" $proxy 'the caching-proxy build reads the seeded names'
        Assert-Match '(?m)^\s*CACHING_PROXY_ALLOWED_HOST_NAMES=\$CPS_HOST_NAMES\s*$' $proxy 'the caching-proxy environment file carries them'
        # The management daemon's build re-checks the SDK files the aggregator
        # block staged; a package left off that list is never checked there.
        $fetch = [regex]::Match($proxy, 'for f in (?<files>[^;]+); do\s+yr_fetch "test/extension/extension-sdk/\$f"')
        $recheck = [regex]::Match($proxy, 'for f in (?<files>[^;]+); do\s+if \[ ! -s "/opt/extension-sdk/\$f" \]')
        Assert-True ($fetch.Success -and $recheck.Success) 'the caching-proxy seed fetches and re-checks the SDK'
        Assert-Equal (@($fetch.Groups['files'].Value -split '\s+' | Where-Object { $_ } | Sort-Object) -join ' ') `
            (@($recheck.Groups['files'].Value -split '\s+' | Where-Object { $_ } | Sort-Object) -join ' ') `
            'the re-check loop names every SDK file the fetch loop stages'
    }

    It 'fills the names from this host''s configuration when a seed asks for them' {
        Import-Module (Join-Path $script:RepoRoot 'automation/Yuruna.CloudInitTemplate.psm1') -Force -DisableNameChecking
        $stash = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'host/vmconfig/stash-service.base.user-data')
        $item = [regex]::Match($stash, '(?ms)^  - path: /etc/yuruna/service-host-names\.env\s*$.*?^      YURUNA_SERVICE_HOST_NAMES=''YURUNA_SERVICE_HOST_NAMES_PLACEHOLDER''[ \t]*$')
        Assert-True $item.Success 'the stash seed carries the names item'
        $base = Join-Path $TestDrive 'stash.base.user-data'
        $overlay = Join-Path $TestDrive 'stash.overlay.yml'
        Set-Content -LiteralPath $base -Value ("#cloud-config`nwrite_files:`n" + $item.Value + "`n") -NoNewline
        Set-Content -LiteralPath $overlay -Value '' -NoNewline
        Mock -ModuleName Yuruna.CloudInitTemplate Get-ExtensionServiceHostNameSeed { 'stash.lab' }
        $rendered = New-CloudInitUserData -BasePath $base -OverlayPath $overlay -RepoRoot $script:RepoRoot -Replacement @{} -Confirm:$false
        Assert-Match '(?m)^\s*YURUNA_SERVICE_HOST_NAMES=''stash\.lab''\s*$' $rendered 'the render fills the names this host configured'
        Should -Invoke -ModuleName Yuruna.CloudInitTemplate Get-ExtensionServiceHostNameSeed -Times 1 -Exactly
        $explicit = New-CloudInitUserData -BasePath $base -OverlayPath $overlay -RepoRoot $script:RepoRoot `
            -Replacement @{ YURUNA_SERVICE_HOST_NAMES_PLACEHOLDER = 'mine.lab' } -Confirm:$false
        Assert-Match '(?m)^\s*YURUNA_SERVICE_HOST_NAMES=''mine\.lab''\s*$' $explicit 'a caller''s own value wins'
        Should -Invoke -ModuleName Yuruna.CloudInitTemplate Get-ExtensionServiceHostNameSeed -Times 1 -Exactly
    }

    It 'the runner template seeds an empty service-name list and reconciliation keeps an operator''s' {
        Import-Module powershell-yaml -ErrorAction Stop
        Import-Module (Join-Path $script:RepoRoot 'test/modules/Test.ConfigSync.psm1') -DisableNameChecking
        $template = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'config/template/test.config.yml.template') | ConvertFrom-Yaml -Ordered
        Assert-True ($template.vmStart.Contains('serviceHostNames')) 'the template carries vmStart.serviceHostNames'
        $seeded = $template.vmStart['serviceHostNames']
        Assert-True ($null -ne $seeded -and $seeded -isnot [string] -and @($seeded).Count -eq 0) 'the template seeds an empty list'
        $added = ConvertTo-MergedHashtable -Template $template -Current ([ordered]@{ vmStart = [ordered]@{ bootDelaySeconds = 30 } })
        Assert-True ($added.vmStart.Contains('serviceHostNames') -and @($added.vmStart['serviceHostNames']).Count -eq 0) 'reconciliation adds the empty list'
        $kept = ConvertTo-MergedHashtable -Template $template -Current ([ordered]@{ vmStart = [ordered]@{ serviceHostNames = @('cache.lab') } })
        Assert-Equal 'cache.lab' (@($kept.vmStart['serviceHostNames']) -join ',') 'reconciliation keeps the operator''s names'
    }
}

Describe 'no built binary is tracked under test/extension' {
    It 'keeps compiled output out of the repository' {
        # The two area-ROOT Go modules build into a tracked directory, so
        # `go build` in the enlistment drops a binary beside the source. Each
        # needs its own .gitignore line; the module under server/ does not,
        # which is why the omission is easy to make and invisible once made --
        # nothing fails, the repository just grows by ten megabytes.
        $tracked = @(git -C $script:RepoRoot ls-files 'test/extension' |
                Where-Object { $_ -and $_ -notmatch '\.(go|mod|sum|yml|yaml|md|psm1|ps1|json|service|html|css|js|txt|template|png|svg|ico)$' })
        $binaries = @($tracked | Where-Object {
                $full = Join-Path $script:RepoRoot $_
                (Test-Path -LiteralPath $full) -and ((Get-Item -LiteralPath $full).Length -gt 1MB)
            })
        Assert-Equal 0 $binaries.Count "these look like build output and are tracked: $($binaries -join ', ')"
    }
}

Describe 'service readiness timeout overrides' {
    It 'shares positive-integer override behavior across the service areas' {
        foreach ($area in 'stash-service', 'pool-control-service', 'download-agent-service') {
            $variable = 'YURUNA_' + $area.ToUpperInvariant().Replace('-', '_') + '_READY_TIMEOUT_SECONDS'
            $previous = Save-YurunaTestEnvironment -Name $variable
            try {
                foreach ($value in @('', ' ', 'invalid', '0', '-1', '2147483648')) {
                    [Environment]::SetEnvironmentVariable($variable, $value)
                    Assert-Equal -Expected 2700 -Actual (Get-ExtensionServiceReadyTimeoutSeconds -Area $area) `
                        -Because "$area must retain its default for '$value'"
                }
                [Environment]::SetEnvironmentVariable($variable, '120')
                Assert-Equal -Expected 120 -Actual (Get-ExtensionServiceReadyTimeoutSeconds -Area $area) `
                    -Because "$area must honor a valid override"
                [Environment]::SetEnvironmentVariable($variable, '')
                Assert-Equal -Expected 90 -Actual (Get-ExtensionServiceReadyTimeoutSeconds -Area $area -DefaultSeconds 90) `
                    -Because "$area must honor the caller's fallback"
            } finally { Restore-YurunaTestEnvironment -Saved $previous }
        }
    }
}
