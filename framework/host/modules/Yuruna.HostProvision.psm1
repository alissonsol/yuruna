<#PSScriptInfo
.VERSION 2026.12.18
.GUID 429be071-3a67-44e5-91dc-fd9c3fe536b4
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna host provisioning new-vm get-image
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

# Shared per-guest provisioning helpers for the host drivers. Scope split,
# the CommandInfo/scriptblock injection rule, and why this module owns its own
# imports: docs/guest-image-setup.md#per-guest-provisioning-yurunahostprovisionpsm1
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
$script:RepoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
Import-Module (Join-Path $script:RepoRoot 'framework/automation/Yuruna.Common.psm1')       -DisableNameChecking -ErrorAction SilentlyContinue
Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.CachingProxy.psm1') -DisableNameChecking -ErrorAction SilentlyContinue
# Verify the by-name dependencies resolved at LOAD time, so a broken/moved module surfaces here
# instead of on the one caching-proxy-service probe per cycle (where it looks like a cache outage).
foreach ($dep in @('Get-CachingProxyServicePort', 'Test-IPAddress', 'Format-IPUrlHost', 'Read-CachingProxyState')) {
    if (-not (Get-Command -Name $dep -ErrorAction SilentlyContinue)) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_47be3d3b74bd68b2' -Arguments @{ dep = "$dep" })
    }
}

function Invoke-GuestVMBuilder {
    <#
    .SYNOPSIS
        Run a guest's per-host New-GuestVM.ps1 as a child process and map its exit
        code to a { success; errorMessage } result.
    .DESCRIPTION
        Only the host directory changes with the platform. Each New-YurunaVM
        wrapper supplies a fixed -HostSubdir string relative to <RepoRoot>.

        The directories are framework/host/windows.hyper-v,
        framework/host/ubuntu.kvm and framework/host/macos.utm.

        The dispatcher sends -CachingProxyUrl, -Username, -Hostname,
        -MemoryStartupBytes, -Cores, -ExposeVirtualizationExtensions and
        -MacAddressKey to the per-guest script only when two conditions are true.
        The caller set the parameter, and the per-guest script declares it.
        Thus the contract can get new parameters, and guests that do not use
        them continue to operate, for example windows.11,
        caching-proxy-service and macos.26. A bound argument the
        script does not declare is surfaced on the Verbose stream so the operator
        notices a dropped planner cascade.
        A builder that refuses the caching proxy's CA exits with
        Get-YurunaSourceIntegrityExitCode, which is reported with failureClass
        source_integrity rather than as an ordinary provisioning failure. Any
        other failure carries the class and kind the builder recorded through
        Write-YurunaProvisionResult at <log>/provision/<GuestKey>.NewVM.json;
        a builder that recorded nothing leaves failureClass out, and the caller
        keeps its own default.
    .OUTPUTS
        [hashtable] @{ success = [bool]; errorMessage = [string]; failureClass = [string]; kind = [string] }
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$HostSubdir,
        [Parameter(Mandatory)][string]$GuestKey,
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$VMName,
        [string]$CachingProxyUrl,
        [string]$Username,
        [string]$Hostname,
        # Planner-cascaded VM sizing (variables.memoryStartupBytes /
        # variables.cores). Strings here (the cascade is string-valued); the
        # per-guest New-GuestVM.ps1 parses + applies them. Forwarded under the same
        # declare-or-drop rule as -Username/-Hostname.
        [string]$MemoryStartupBytes,
        [string]$Cores,
        # Planner-cascaded nested-virtualization request
        # (variables.exposeVirtualizationExtensions). String-valued like the
        # sizing params; the per-guest New-GuestVM.ps1 parses it as a boolean and
        # only then exposes virtualization extensions to the VM. Forwarded
        # under the same declare-or-drop rule as -Username.
        [string]$ExposeVirtualizationExtensions,
        # The name for the guest MAC address. The runner sets it only when a
        # managed snapshot gets a new name. The dispatcher uses the same
        # declare-or-drop rule as for -Username.
        [string]$MacAddressKey
    )
    if (-not $PSCmdlet.ShouldProcess($VMName, (Format-YurunaOperatorMessage -Key 'host.operator_3b43e71b8125bf95' -Arguments @{ guestKey = "$GuestKey" }))) { return @{ success = $false; errorMessage = 'WhatIf' } }
    $scriptPath = Join-Path $RepoRoot (Join-Path $HostSubdir (Join-Path $GuestKey 'New-GuestVM.ps1'))
    if (-not (Test-Path $scriptPath)) {
        return @{ success = $false; errorMessage = "New-GuestVM.ps1 not found at: $scriptPath" }
    }
    $childArgs = @('-VMName', $VMName)
    # $null when the script has no parameter table to read: the lookup threw,
    # or the script does not parse. It then declares nothing.
    $declared = $null
    try {
        $declared = (Get-Command -Name $scriptPath -ErrorAction Stop).Parameters
    } catch {
        $declared = $null
    }
    # Preserve an explicit empty proxy URL; drop unsupported optional overrides.
    # ReportDrop keeps diagnostics as literal Write-Verbose arguments.
    # See https://yuruna.link/42e220c4-0004
    $passThrough = @(
        @{ Name = 'CachingProxyUrl'; Value = $CachingProxyUrl }
        @{ Name = 'Username'; Value = $Username
            ReportDrop = { Write-Verbose "Cascaded -Username '$Username' NOT forwarded: $scriptPath does not declare a -Username parameter." } }
        @{ Name = 'Hostname'; Value = $Hostname
            ReportDrop = { Write-Verbose "Cascaded -Hostname '$Hostname' NOT forwarded: $scriptPath does not declare a -Hostname parameter." } }
        @{ Name = 'MemoryStartupBytes'; Value = $MemoryStartupBytes
            ReportDrop = { Write-Verbose "Cascaded -MemoryStartupBytes '$MemoryStartupBytes' NOT forwarded: $scriptPath does not declare a -MemoryStartupBytes parameter." } }
        @{ Name = 'Cores'; Value = $Cores
            ReportDrop = { Write-Verbose "Cascaded -Cores '$Cores' NOT forwarded: $scriptPath does not declare a -Cores parameter." } }
        @{ Name = 'ExposeVirtualizationExtensions'; Value = $ExposeVirtualizationExtensions
            ReportDrop = { Write-Verbose "Cascaded -ExposeVirtualizationExtensions '$ExposeVirtualizationExtensions' NOT forwarded: $scriptPath does not declare an -ExposeVirtualizationExtensions parameter." } }
        @{ Name = 'MacAddressKey'; Value = $MacAddressKey
            ReportDrop = { Write-Verbose "Cascaded -MacAddressKey '$MacAddressKey' NOT forwarded: $scriptPath does not declare a -MacAddressKey parameter." } }
    )
    foreach ($row in $passThrough) {
        if (-not $PSBoundParameters.ContainsKey($row.Name)) { continue }
        $reportsDrop = $row.ContainsKey('ReportDrop')
        if ($reportsDrop -and -not $row.Value) { continue }
        if ($null -ne $declared -and $declared.ContainsKey($row.Name)) {
            $childArgs += @("-$($row.Name)", $row.Value)
        } elseif ($reportsDrop) {
            & $row.ReportDrop
        }
    }
    Write-Verbose "Running: $scriptPath $($childArgs -join ' ')"
    $resultPath = Get-YurunaProvisionResultPath -GuestKey $GuestKey -Stage 'NewVM'
    Remove-Item -LiteralPath $resultPath -Force -ErrorAction SilentlyContinue
    $priorResultPath = $env:YURUNA_PROVISION_RESULT
    $env:YURUNA_PROVISION_RESULT = $resultPath
    try {
        $output = & pwsh -NoProfile -File $scriptPath @childArgs 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $env:YURUNA_PROVISION_RESULT = $priorResultPath
    }
    foreach ($line in $output) {
        $text = "$line".TrimEnd()
        if ($text -ne '' -and $text -notmatch '^\s*\d+%\s+complete') {
            Write-Information $text
        }
    }
    if ((Get-Command Get-YurunaSourceIntegrityExitCode -ErrorAction SilentlyContinue) -and $exitCode -eq (Get-YurunaSourceIntegrityExitCode)) {
        $detail = ''
        foreach ($line in $output) {
            if ([string]$line -notmatch '^YURUNA_PROXY_CA_REFUSAL=(.{1,4096})$') { continue }
            try {
                $record = $Matches[1] | ConvertFrom-Json -AsHashtable -ErrorAction Stop
                if ($record.reason -notmatch '^[a-z-]{1,80}$' -or $record.cacheHost -notmatch '^[a-zA-Z0-9.:_-]{1,255}$' -or
                    $record.fetched -notmatch '^(?:[a-f0-9]{64})?$' -or $record.expected -notmatch '^(?:[a-f0-9]{64})?$' -or
                    [string]$record.enrolledKeyCount -notmatch '^\d{1,5}$') { continue }
                $detail = ": $($record.reason); proxy=$($record.cacheHost); expected=$($record.expected); fetched=$($record.fetched); enrolledKeys=$($record.enrolledKeyCount)"
            } catch { continue }
        }
        return @{ success = $false; errorMessage = "New-GuestVM.ps1 refused the caching proxy's CA$detail (exit $exitCode)"; failureClass = 'source_integrity' }
    }
    if ($exitCode -ne 0) {
        $failure = @{ success = $false; errorMessage = "New-GuestVM.ps1 exited with code $exitCode" }
        $hostResult = Read-YurunaProvisionResult -Path $resultPath
        if ($hostResult) {
            $failure.failureClass = [string]$hostResult.failureClass
            $failure.kind = [string]$hostResult.kind
            if ($hostResult.message) { $failure.errorMessage = "$($failure.errorMessage): $($hostResult.message)" }
        }
        return $failure
    }
    return @{ success = $true; errorMessage = $null }
}

function Write-GetImageLine {
    <#
    .SYNOPSIS
        Echo a Save-YurunaVMImage progress line to the console and, when a per-cycle HTML
        log is open, append its HTML-encoded copy to that log.
    .DESCRIPTION
        The console write is unconditional. The HTML-log append happens only
        while global:__YurunaLogFile holds the runner's per-cycle log handle;
        the line is HtmlEncode'd first so guest output containing <, >, or &
        cannot break the surrounding log markup, and the append is best-effort
        (a transient file error does not fail the caller).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
        Justification = 'global:__YurunaLogFile is the per-cycle HTML log handle, set/cleared by the runner; intentionally process-wide.')]
    [CmdletBinding()]
    param([string]$Line)
    Microsoft.PowerShell.Utility\Write-Host $Line
    if ($global:__YurunaLogFile) {
        [System.Net.WebUtility]::HtmlEncode($Line) |
            Microsoft.PowerShell.Utility\Out-File -FilePath $global:__YurunaLogFile -Append -Encoding utf8 -ErrorAction SilentlyContinue
    }
}

function Wait-StableVMIP {
    <#
    .SYNOPSIS
        Poll the driver's IP resolver until an address is discovered or the
        timeout expires.
    .DESCRIPTION
        -ResolveVMIP is the driver's Get-VMIP passed as a CommandInfo (the
        driver runs Get-Command Get-VMIP in ITS scope). The discovery is
        driver-private and unresolvable by name from this module's session
        state, so it must be injected rather than called directly.

        The FIRST address a booting guest is seen at is frequently not the one
        it keeps. A guest's DHCP client identity is derived from its machine-id
        and hostname by default, and cloud-init changes both -- so
        systemd-networkd re-requests under a new identity, the server treats it
        as a different client, and the guest moves to another address, two or
        three times within the first seconds. Returning on the first answer
        therefore hands the caller an address the guest is about to abandon, and
        every artifact built from it (a port-forwarder, a probe target, a
        published URL) is wrong for the rest of the run.

        So a candidate has to hold still before it is returned: once one is
        seen, resolution keeps going for -StableForSeconds, and any change
        restarts that window. The cost is bounded and small next to a guest boot;
        the whole settle stays inside the caller's -TimeoutSeconds budget, and a
        budget too small for it degrades to the old first-answer behavior rather
        than overrunning.
    .PARAMETER StableForSeconds
        How long a candidate must stay unchanged before it is trusted. 0 returns
        the first answer, which is what a caller wants only when it re-resolves
        on its own afterwards.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [int]$TimeoutSeconds = 30,
        [int]$PollSeconds    = 3,
        [int]$StableForSeconds = 8,
        [Parameter(Mandatory)]$ResolveVMIP
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $candidate = & $ResolveVMIP -VMName $VMName
        if ($candidate) {
            $settled = [string]$candidate
            if ($StableForSeconds -le 0) { return $settled }
            $settleUntil = (Get-Date).AddSeconds($StableForSeconds)
            while ((Get-Date) -lt $settleUntil -and (Get-Date) -lt $deadline) {
                Start-Sleep -Seconds ([Math]::Max(1, [Math]::Min($PollSeconds, $StableForSeconds)))
                $again = & $ResolveVMIP -VMName $VMName
                # Only a DIFFERENT address restarts the window. A resolver that
                # momentarily returns nothing is not evidence the guest moved --
                # it is the lease file being rewritten under us -- so an empty
                # answer leaves the current candidate and its window alone.
                if ($again -and [string]$again -ne $settled) {
                    Write-Verbose "Wait-StableVMIP: '$VMName' moved $settled -> $again; restarting the ${StableForSeconds}s settle window."
                    $settled = [string]$again
                    $settleUntil = (Get-Date).AddSeconds($StableForSeconds)
                }
            }
            return $settled
        }
        # The resolver call itself can be slow (a Get-VMIP that waits on KVP/ARP);
        # re-check the deadline before sleeping so we neither nap a full PollSeconds
        # past an already-expired budget nor spin one extra resolver call past it.
        if ((Get-Date) -ge $deadline) { break }
        Start-Sleep -Seconds $PollSeconds
    }
    Write-Verbose "Wait-StableVMIP: no IP for '$VMName' within ${TimeoutSeconds}s (resolver returned no address)."
    return $null
}

function Resolve-VMAddress {
    <#
    .SYNOPSIS
        Run an ordered list of address-discovery rungs and return the first
        answer, narrating every decline.
    .DESCRIPTION
        Each host driver has its own set of places a guest address can come from,
        but the logic AROUND those places is the same everywhere, so it lives
        here once instead of once per driver: try them cheapest-first, take the
        first usable answer, and -- the part that kept getting missed -- say why
        each one declined.

        That narration is the reason this exists. A discovery chain that returns
        $null silently is indistinguishable at the call site from "this guest does
        not exist", and the caller downstream turns that into an ssh target built
        from the VM name, which fails as a name-resolution error naming nothing
        about the real cause. Diagnosing it then means reading the driver to work
        out which rungs could even have answered on this host.

        Rungs are script blocks so a driver keeps only its own probe bodies, and
        so a test can substitute pre-captured output for any of them. Each is
        invoked as `& $probe $VMName $State` and returns an address or nothing. A
        rung that throws is treated as a decline and narrated with its message:
        one broken probe must not take the chain down when a later rung could
        still answer.

        Everything a probe needs arrives in -State; a probe must NOT close over
        its driver's local variables. Two rules collide here. A script block
        invoked with `&` runs in the session state where it was DEFINED, which is
        what lets a driver's probe call that driver's private functions from
        inside this module -- but a driver function's locals are not in that
        session state, so a probe that reads them gets nothing. Binding them with
        GetNewClosure() fixes the variables and breaks the command resolution
        instead, because the closure carries the calling scope rather than the
        module's. Passing state explicitly is the only shape where both work.
    .PARAMETER VMName
        Guest whose address is wanted; passed to every rung.
    .PARAMETER Rung
        Ordered [pscustomobject]/hashtable entries with Name and Probe keys.
        Name appears in the narration; Probe is the script block.
    .PARAMETER State
        Per-lookup values handed to every probe as its second argument -- the
        guest MAC, the host subnet, pre-captured command output in a test.
    .PARAMETER Context
        Free-form label for the summary line, e.g. the host tag. Optional.
    .OUTPUTS
        [string] the first address a rung produced, or $null when all declined.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Rung,
        [hashtable]$State = @{},
        [string]$Context = ''
    )
    # See https://yuruna.link/42e220c4-0004
    if (-not $PSBoundParameters.ContainsKey('Verbose')) {
        $inherited = $PSCmdlet.GetVariableValue('VerbosePreference')
        if ($null -ne $inherited) { $VerbosePreference = $inherited }
    }
    $tried = @()
    foreach ($entry in @($Rung)) {
        $name  = [string]$entry.Name
        $probe = $entry.Probe
        if (-not $probe) {
            Write-Verbose "Resolve-VMAddress: rung '$name' has no probe; skipping."
            continue
        }
        $tried += $name
        $answer = $null
        try {
            $answer = & $probe $VMName $State
        } catch {
            Write-Verbose "Resolve-VMAddress: rung '$name' threw for '$VMName': $($_.Exception.Message)"
            continue
        }
        if ($answer) {
            Write-Verbose "Resolve-VMAddress: rung '$name' answered $answer for '$VMName'."
            return [string]$answer
        }
        Write-Verbose "Resolve-VMAddress: rung '$name' declined for '$VMName'."
    }
    $where = if ($Context) { " on $Context" } else { '' }
    Write-Verbose "Resolve-VMAddress: every rung declined for '$VMName'$where (tried: $($tried -join ', ')); each said why above."
    return $null
}

# --- REGION: Provisioning results
# A stage's own account of why it failed, recorded beside the log so the runner
# files the failure under the class it names instead of reading one into an
# exit code. Kind is closed, and each kind maps to one canonical class.
$script:HostResultKindClass = [ordered]@{
    # A source could not be reached, or served nothing.
    network     = 'network_timeout'
    # What was served failed its checksum or signature: another download of
    # the same bytes fails the same way, so it is not a network fault.
    integrity   = 'source_integrity'
    # The host cannot run this stage at all (platform or architecture).
    unsupported = 'plan_invalid'
    # The guest is supported, but the operator must supply installation media.
    media       = 'image_media_required'
    # A local tool or step failed.
    tool        = 'provisioning_failure'
    # The hypervisor did not answer a lifecycle call within its deadline:
    # repeating the call cannot help until the hypervisor itself recovers.
    unresponsive = 'hypervisor_unresponsive'
}

function New-YurunaHostResult {
    <#
    .SYNOPSIS
        The record of a host stage's failure: its kind and the canonical class
        the kind maps to.
    .OUTPUTS
        [System.Collections.Specialized.OrderedDictionary] kind, failureClass, message.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Pure builder: returns a record; changes no state.')]
    param(
        [Parameter(Mandatory)][ValidateSet('network', 'integrity', 'unsupported', 'media', 'tool', 'unresponsive')][string]$Kind,
        [AllowEmptyString()][string]$Message = ''
    )
    return [ordered]@{ kind = $Kind; failureClass = [string]$script:HostResultKindClass[$Kind]; message = $Message }
}

function Get-YurunaProvisionResultPath {
    <#
    .SYNOPSIS
        Where a host stage of one guest records why it failed:
        <log>/provision/<GuestKey>.<Stage>.json, under the temp folder when no
        cycle log is set.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$GuestKey,
        [Parameter(Mandatory)][ValidateSet('GetImage', 'NewVM')][string]$Stage
    )
    $resultRoot = if ($env:YURUNA_LOG_DIR) { $env:YURUNA_LOG_DIR } else { [IO.Path]::GetTempPath() }
    return (Join-Path (Join-Path $resultRoot 'provision') "$GuestKey.$Stage.json")
}

function Write-YurunaProvisionResult {
    <#
    .SYNOPSIS
        Record why the running host stage failed, at the path the runner named
        for it in $env:YURUNA_PROVISION_RESULT; nothing when it named none.
    .DESCRIPTION
        Called where the failure is known, before the stage throws or exits:
        the exit code that reaches the runner says only that it failed. A write
        that fails is reported Verbose and leaves the runner's default class.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('network', 'integrity', 'unsupported', 'media', 'tool', 'unresponsive')][string]$Kind,
        [AllowEmptyString()][string]$Message = '',
        [ValidateSet('agent','transfer','verify')][string]$ImagePhase
    )
    $path = [string]$env:YURUNA_PROVISION_RESULT
    if ([string]::IsNullOrWhiteSpace($path)) { return }
    try {
        $folder = Split-Path -Parent $path
        if ($folder -and -not (Test-Path -LiteralPath $folder)) { $null = New-Item -ItemType Directory -Path $folder -Force -ErrorAction Stop }
        $record = New-YurunaHostResult -Kind $Kind -Message $Message
        if ($ImagePhase) { $record.imagePhase = $ImagePhase }
        [IO.File]::WriteAllText($path, ($record | ConvertTo-Json -Compress))
    } catch {
        Write-Verbose "Write-YurunaProvisionResult: $path not written ($($_.Exception.Message))."
    }
}

function Read-YurunaProvisionResult {
    <#
    .SYNOPSIS
        The failure record a host stage left at -Path, or $null when there is
        none or it names no known kind.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([AllowEmptyString()][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) { return $null }
    try { $record = Get-Content -Raw -LiteralPath $Path -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop } catch { return $null }
    if ($record -isnot [System.Collections.IDictionary] -or -not $script:HostResultKindClass.Contains([string]$record['kind'])) { return $null }
    $result = New-YurunaHostResult -Kind ([string]$record['kind']) -Message ([string]$record['message'])
    if ([string]$record['imagePhase'] -cin 'agent','transfer','verify') { $result.imagePhase = [string]$record['imagePhase'] }
    return $result
}

function Invoke-GuestImageScript {
    <#
    .SYNOPSIS
        Run a guest's per-host Initialize-GuestImage.ps1 to download or refresh the base
        image, mapping its exit code to a { success; skipped; errorMessage }
        result.
    .DESCRIPTION
        -HostSubdir is the driver's constant host subdirectory under
        <RepoRoot>/. -ResolveImagePath is the driver's Get-YurunaVMImagePath as a
        CommandInfo: the image-path table is platform-specific and lives in the
        driver, so it is injected (a bare name would resolve in this module's
        scope, not the driver's). -WriteLine is an optional log-line writer
        CommandInfo; when omitted the in-module Write-GetImageLine is used
        (win/mac), and the kvm driver passes Write-Information instead.

        A failed run also carries failureClass and kind: the class the stage
        recorded through Write-YurunaProvisionResult at
        <log>/provision/<GuestKey>.GetImage.json, else network_timeout (a
        script with no record says only that it failed), and plan_invalid for
        a guest with no Initialize-GuestImage.ps1 on this host.
    .OUTPUTS
        [hashtable] @{ success = [bool]; skipped = [bool]; errorMessage = [string];
        failureClass = [string]; kind = [string] }
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$HostSubdir,
        [Parameter(Mandatory)][string]$GuestKey,
        [Parameter(Mandatory)][string]$RepoRoot,
        [switch]$Force,
        [Parameter(Mandatory)]$ResolveImagePath,
        $WriteLine
    )
    $writer = if ($WriteLine) { $WriteLine } else { Get-Command Write-GetImageLine }
    if (-not $PSCmdlet.ShouldProcess($GuestKey, (Format-YurunaOperatorMessage -Key 'host.operator_5745d88e0f9ad1e5'))) { return @{ success = $false; skipped = $false; errorMessage = 'WhatIf' } }
    $scriptPath = Join-Path $RepoRoot (Join-Path $HostSubdir (Join-Path $GuestKey 'Initialize-GuestImage.ps1'))
    if (-not (Test-Path $scriptPath)) {
        return @{ success = $false; skipped = $false; errorMessage = "Initialize-GuestImage.ps1 not found at: $scriptPath"; failureClass = 'plan_invalid'; kind = '' }
    }
    if (-not $Force) {
        $imagePath = & $ResolveImagePath -GuestKey $GuestKey
        if ($imagePath -and (Test-Path $imagePath)) {
            & $writer "Image exists, skipping download: $imagePath"
            return @{ success = $true; skipped = $true; errorMessage = $null }
        }
    }
    & $writer "Running: $scriptPath"
    $resultPath = Get-YurunaProvisionResultPath -GuestKey $GuestKey -Stage 'GetImage'
    Remove-Item -LiteralPath $resultPath -Force -ErrorAction SilentlyContinue
    $priorResultPath = $env:YURUNA_PROVISION_RESULT
    $env:YURUNA_PROVISION_RESULT = $resultPath
    $imageProgress = $null
    try {
        if ($env:YURUNA_RUNTIME_DIR) {
            Import-Module (Join-Path $script:RepoRoot 'framework/runner/modules/Test.RunnerHeartbeat.psm1') -DisableNameChecking
            $imageProgress = @{
                Watch = [Diagnostics.Stopwatch]::StartNew(); Streams = @{}
                Path = Join-Path $env:YURUNA_RUNTIME_DIR 'runner.image-progress.json'
                Guest = $GuestKey; Image = $GuestKey
            }
            & $writer (Write-RunnerImageProgress -State $imageProgress -Line 'YURUNA_IMAGE_PROGRESS resolve - 0 0 0')
        }
        & pwsh -NoProfile -File $scriptPath 2>&1 | ForEach-Object {
            $line = [string]$_
            if ($line.StartsWith('YURUNA_IMAGE_PROGRESS ')) {
                if ($imageProgress) {
                    $report = Write-RunnerImageProgress -State $imageProgress -Line $line
                    if ($report) { & $writer $report }
                }
            } else {
                & $writer ($line -replace '(?i)https?://[^\s]*[?@#][^\s]*', '[redacted]')
            }
        }
        $code = $LASTEXITCODE
    } finally {
        $env:YURUNA_PROVISION_RESULT = $priorResultPath
        if ($imageProgress) { Remove-Item -LiteralPath $imageProgress.Path -Force -ErrorAction SilentlyContinue }
    }
    if ($code -ne 0) {
        $hostResult = Read-YurunaProvisionResult -Path $resultPath
        $failureClass = if ($hostResult) { [string]$hostResult.failureClass } else { 'network_timeout' }
        $kind = if ($hostResult) { [string]$hostResult.kind } else { '' }
        # Media messages are written for the operator. Other stages may record
        # raw tool errors with private download URLs in the local sidecar.
        $detail = if ($kind -eq 'media' -and $hostResult.message) { $hostResult.message }
        elseif ($hostResult.imagePhase -and $kind -eq 'integrity') {
            Format-YurunaOperatorMessage -Key 'host.image_integrity' -Arguments @{ phase = $hostResult.imagePhase }
        } elseif ($hostResult.imagePhase -and $kind -eq 'network') {
            Format-YurunaOperatorMessage -Key 'host.image_unavailable' -Arguments @{ phase = $hostResult.imagePhase }
        } else { "Initialize-GuestImage.ps1 exited with code $code" }
        return @{ success = $false; skipped = $false; errorMessage = $detail; failureClass = $failureClass; kind = $kind }
    }
    return @{ success = $true; skipped = $false; errorMessage = $null }
}

# --- REGION: Port-map ownership
# One host-level record (Get-PortMapStatePath) of which owner holds each
# forwarded host port, so an owner's Add-PortForwarding and Remove-PortForwarding act on its
# own forwarders alone: the caching proxy re-asserts its forwarders every
# cycle, and a clear-all there removed the stash, pool control and
# download agent forwarders, which nothing recreated.
$script:PortMapOwnerPattern = '^[a-z][a-z0-9-]{0,62}$'
$script:PortMapLedgerSchema = 'yuruna.portmap/v2'

function Read-YurunaPortMapLedger {
    <#
    .SYNOPSIS
        The owners recorded in the host's port-map file: owner -> @{ vmIp;
        mappings = @(@{ hostPort; vmPort; proxyProtocol }) }.
    .DESCRIPTION
        A missing or unreadable file, or one written before owners were
        recorded, holds no owners: its forwarders are found on the host like
        any other unrecorded one.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$Path)
    $owners = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $owners }
    try {
        $record = Get-Content -Raw -LiteralPath $Path -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    } catch {
        Write-Verbose "Read-YurunaPortMapLedger: $Path not read ($($_.Exception.Message)); no owners recorded."
        return $owners
    }
    if ($record -isnot [System.Collections.IDictionary] -or $record['owners'] -isnot [System.Collections.IDictionary]) { return $owners }
    foreach ($name in @($record['owners'].Keys)) {
        $entry = $record['owners'][$name]
        if ([string]$name -notmatch $script:PortMapOwnerPattern -or $entry -isnot [System.Collections.IDictionary]) { continue }
        $mappings = @(foreach ($m in @($entry['mappings'])) {
                $hostPort = 0; $vmPort = 0
                if ($m -is [System.Collections.IDictionary] -and [int]::TryParse([string]$m['hostPort'], [ref]$hostPort) -and [int]::TryParse([string]$m['vmPort'], [ref]$vmPort)) {
                    [ordered]@{ hostPort = $hostPort; vmPort = $vmPort; proxyProtocol = [bool]$m['proxyProtocol'] }
                }
            })
        $owners[[string]$name] = [ordered]@{ vmIp = [string]$entry['vmIp']; mappings = $mappings }
    }
    return $owners
}

function Get-YurunaPortMapPlan {
    <#
    .SYNOPSIS
        Which forwarders an owner's port-map call may tear down, and which of
        the host ports it asks for another owner holds.
    .DESCRIPTION
        An owner always releases the ports it holds. A forwarder found on the
        host that no owner records was installed before owners were recorded:
        Add-PortForwarding replaces one only on a port it is about to install, and
        Remove-PortForwarding (-Removing) releases them all, as the clear-all it
        replaces did. A port held by another owner is never released, and
        asking for one is a conflict the caller refuses.
    .OUTPUTS
        [hashtable] @{ Release = [int[]]; Conflict = @([pscustomobject]@{ HostPort; Owner }) }
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9-]{0,62}$')][string]$Owner,
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Owners,
        [int[]]$HostPort = @(),
        [int[]]$Discovered = @(),
        [switch]$Removing
    )
    $holder = @{}
    foreach ($name in $Owners.Keys) {
        foreach ($m in @($Owners[$name].mappings)) { $holder[[int]$m.hostPort] = [string]$name }
    }
    $conflict = @(foreach ($p in @($HostPort | Sort-Object -Unique)) {
            if ($holder.ContainsKey([int]$p) -and $holder[[int]$p] -ne $Owner) { [pscustomobject]@{ HostPort = [int]$p; Owner = $holder[[int]$p] } }
        })
    $release = [System.Collections.Generic.SortedSet[int]]::new()
    foreach ($p in $holder.Keys) { if ($holder[$p] -eq $Owner) { [void]$release.Add([int]$p) } }
    foreach ($p in $Discovered) {
        if ($holder.ContainsKey([int]$p)) { continue }
        if ($Removing -or $HostPort -contains [int]$p) { [void]$release.Add([int]$p) }
    }
    return @{ Release = [int[]]@($release); Conflict = $conflict }
}

function Set-YurunaPortMapOwner {
    <#
    .SYNOPSIS
        Record the forwarders an owner now holds, or none, in the host's
        port-map file; other owners' entries are kept as they are.
    .DESCRIPTION
        Read, change and written under a lock beside the file, so two owners
        changing their forwarders at once both keep their entries. The write is
        a temp file renamed into place. $false when the lock or the write
        failed; the forwarders themselves are already in place either way.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9-]{0,62}$')][string]$Owner,
        [string]$VMIP = '',
        [object[]]$Mapping = @()
    )
    if (-not $PSCmdlet.ShouldProcess($Path, "record the port forwarders of $Owner")) { return $false }
    $folder = Split-Path -Parent $Path
    if ($folder -and -not (Test-Path -LiteralPath $folder)) { $null = New-Item -ItemType Directory -Path $folder -Force }
    $lock = "$Path.lock"
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not (Enter-YurunaPidFileLock -Path $lock)) {
        if ($clock.Elapsed.TotalSeconds -ge 15) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'host.portmap_ledger_busy' -Arguments @{ owner = "$Owner"; path = "$Path" })
            return $false
        }
        Start-Sleep -Milliseconds 100
    }
    try {
        $owners = Read-YurunaPortMapLedger -Path $Path
        $rows = @(foreach ($m in @($Mapping)) {
                [ordered]@{ hostPort = [int]$m.HostPort; vmPort = [int]$m.VMPort; proxyProtocol = [bool]$m.ProxyProtocol }
            })
        if ($rows.Count -gt 0) { $owners[$Owner] = [ordered]@{ vmIp = $VMIP; mappings = $rows } } else { $owners.Remove($Owner) }
        $ordered = [ordered]@{}
        foreach ($name in @($owners.Keys | Sort-Object)) { $ordered[$name] = $owners[$name] }
        $body = [ordered]@{
            schema    = $script:PortMapLedgerSchema
            owners    = $ordered
            updatedAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
        } | ConvertTo-Json -Depth 6
        $temp = "$Path.$PID.tmp"
        try {
            [System.IO.File]::WriteAllText($temp, $body)
            [System.IO.File]::Move($temp, $Path, $true)
        } catch {
            Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
            Write-Warning (Format-YurunaOperatorMessage -Key 'host.portmap_ledger_unwritten' -Arguments @{ owner = "$Owner"; path = "$Path"; message = "$($_.Exception.Message)" })
            return $false
        }
        return $true
    } finally {
        $null = Exit-YurunaPidFileLock -Path $lock
    }
}

# --- REGION: Disk snapshot save
function Invoke-YurunaDiskSnapshotSave {
    <#
    .SYNOPSIS
        Save snapshot $ID of $VMName as the persisted VM named $ID, the same way
        on every host. An earlier persisted $ID is replaced only once the new
        snapshot is verified.
    .DESCRIPTION
        Each driver supplies its own hypervisor operations. Resolve interrupted
        saves before modifying a VM, confirm power-off, and take the snapshot
        under its final name. A VM already named $ID is snapshotted in place.
    .PARAMETER Primitive
        Script blocks bound in the driver's own module:
          State         { param($Name) }      -> absent | stopped | running | unknown
          SnapshotState { param($Name, $ID) } -> present | absent | unknown
          Stop          { param($Name) }      -> [bool] stopped and confirmed off
          Rename        { param($Name, $NewName) } -> [bool]
          Remove        { param($Name) }      -> [bool] VM and its storage removed
          Snapshot      { param($Name, $ID) } -> [bool] replaces a same-named snapshot
    .OUTPUTS
        [bool] $true when <Id> holds a verified snapshot.
    .LINK
        https://yuruna.link/42e220c4-0004
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [Parameter(Mandatory)][string]$ID,
        [Parameter(Mandatory)][hashtable]$Primitive
    )
    foreach ($name in 'State', 'SnapshotState', 'Stop', 'Rename', 'Remove', 'Snapshot') {
        if ($Primitive[$name] -isnot [scriptblock]) { throw "Invoke-YurunaDiskSnapshotSave: the driver supplied no '$name' primitive." }
    }
    if (-not $PSCmdlet.ShouldProcess($VMName, (Format-YurunaOperatorMessage -Key 'host.operator_dd94ac62ae57701c' -Arguments @{ id = "$ID" }))) { return $false }
    $aside = "$ID.previous"
    $unsettled = {
        param([string]$Reason)
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.snapshot_leftover_unsettled' -Arguments @{ id = "$ID"; previous = "$aside"; reason = "$Reason" })
        return $false
    }

    # --- REGION: Settle an interrupted save
    $asideState = & $Primitive.State $aside
    if ($asideState -eq 'unknown') { return (& $unsettled "$aside state unknown") }
    if ($asideState -ne 'absent' -and $VMName -ne $ID) {
        $idState = & $Primitive.State $ID
        if ($idState -eq 'unknown') { return (& $unsettled "$ID state unknown") }
        if ($idState -eq 'absent') {
            if (-not (& $Primitive.Rename $aside $ID)) { return (& $unsettled "Rename-YurunaVM $aside $ID") }
        } else {
            switch (& $Primitive.SnapshotState $ID $ID) {
                'present' { if (-not (& $Primitive.Remove $aside)) { return (& $unsettled "Remove-YurunaVM $aside") } }
                'absent' {
                    if (-not (& $Primitive.Remove $ID)) { return (& $unsettled "Remove-YurunaVM $ID") }
                    if (-not (& $Primitive.Rename $aside $ID)) { return (& $unsettled "Rename-YurunaVM $aside $ID") }
                }
                default { return (& $unsettled "snapshot $ID state unknown") }
            }
        }
    }

    # --- REGION: Stop the working VM
    if (-not (& $Primitive.Stop $VMName)) { return $false }

    # --- REGION: Snapshot in place
    if ($VMName -eq $ID) {
        if (-not (& $Primitive.Snapshot $ID $ID) -or (& $Primitive.SnapshotState $ID $ID) -ne 'present') { return $false }
        if ($asideState -ne 'absent' -and -not (& $Primitive.Remove $aside)) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'host.snapshot_previous_not_removed' -Arguments @{ id = "$ID"; previous = "$aside" })
        }
        return $true
    }

    # --- REGION: Move the earlier persisted VM aside
    $idState = & $Primitive.State $ID
    if ($idState -eq 'unknown') { return (& $unsettled "$ID state unknown") }
    $moved = $false
    if ($idState -ne 'absent') {
        if (-not (& $Primitive.Rename $ID $aside)) { return $false }
        $moved = $true
    }
    $rollBack = {
        param([string]$Step, [bool]$WorkingRenamed)
        $restored = $true
        if ($WorkingRenamed) { $restored = [bool](& $Primitive.Rename $ID $VMName) }
        if ($restored -and $moved) { $restored = [bool](& $Primitive.Rename $aside $ID) }
        $key = if ($restored) { 'host.snapshot_save_rolled_back' } else { 'host.snapshot_save_rollback_incomplete' }
        Write-Warning (Format-YurunaOperatorMessage -Key $key -Arguments @{ id = "$ID"; vmName = "$VMName"; step = "$Step" })
        return $false
    }

    # --- REGION: Take the snapshot under its final name
    if (-not (& $Primitive.Rename $VMName $ID)) { return (& $rollBack 'Rename-YurunaVM' $false) }
    if (-not (& $Primitive.Snapshot $ID $ID)) { return (& $rollBack 'Save-VMDiskSnapshot' $true) }
    if ((& $Primitive.SnapshotState $ID $ID) -ne 'present') { return (& $rollBack 'Get-VMDiskSnapshotState' $true) }

    # --- REGION: Remove the earlier persisted VM
    if ($moved -and -not (& $Primitive.Remove $aside)) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.snapshot_previous_not_removed' -Arguments @{ id = "$ID"; previous = "$aside" })
    }
    return $true
}

function Test-TcpConnectWithin {
    <#
    .SYNOPSIS
        True when a TCP connect to $IPAddress:$Port completes within
        $TimeoutMs; $false on timeout, refusal, or any socket error.
    .DESCRIPTION
        BeginConnect starts an async connect and WaitOne bounds it, so a
        black-holed IP times out at $TimeoutMs instead of blocking on the OS
        default connect timeout (~20s+). On a completed connect EndConnect is
        called to finish the async operation cleanly before the socket is torn
        down -- leaving it pending abandons the operation and leaks the handle.
        The TcpClient is disposed in a finally so both the success and timeout
        paths release the socket deterministically.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$IPAddress,
        [Parameter(Mandatory)][int]$Port,
        [Parameter(Mandatory)][int]$TimeoutMs
    )
    # Thin bool wrapper over Get-TcpConnectionOutcome: one socket implementation,
    # so a caller that only needs yes/no cannot drift from one that needs to
    # know refused-versus-timeout.
    $result = Get-TcpConnectionOutcome -IPAddress $IPAddress -Port $Port -TimeoutMs $TimeoutMs
    if (-not $result.Reachable) {
        Write-Verbose (Get-TcpOutcomeExplanation -Outcome $result -Endpoint "${IPAddress}:${Port}")
    }
    return [bool]$result.Reachable
}

function Invoke-CachingProxyServiceAvailableProbe {
    <#
    .SYNOPSIS
        Resolve the steady-state caching-proxy-service URL (YURUNA_CACHING_PROXY_SERVICE_IP
        override, else the recorded local cache IP), or $null when no cache
        answers. Returns the proxy URL string.
    .DESCRIPTION
        -VerifyHint is the platform-specific operator command template embedded
        in the final unreachable-cache warning (Test-NetConnection on Windows,
        nc on macOS/kvm); it is a {0}/{1} format string filled with the cache IP
        and HTTP port.

        -NoBracketHost returns bare-IP proxy URLs (skips the Format-IPUrlHost
        IPv6 bracketing). The kvm driver sets it so returned URLs keep the
        bare-IP shape its guests/consumers parse; win/mac use the default
        bracketed shape. For IPv4 the two are identical (Format-IPUrlHost only
        brackets IPv6), so this only affects a would-be IPv6 cache.

        -ConnectAttempts / -ConnectBackoffMs add a bounded connect retry for a
        cache reached over an extra hop (the kvm host's systemd socket-proxy
        forwarder into libvirt NAT, used when the 'yuruna-external' bridge could
        not be built). Default 1 (single shot) preserves the win/mac probe
        exactly; the kvm driver passes 3. A healthy cache answers on the first
        attempt, so the extra attempts run only on failure.

        -Quiet drops every "no cache" diagnostic below to the verbose stream and
        returns $null exactly as before. It is for callers that merely DECORATE
        with the cache URL when one happens to exist -- the host service's
        dashboard banner, and any bring-up that is itself about to create the
        cache. For them "no cache is recorded yet" is the normal state, and
        warning about it (worse, telling them to set
        YURUNA_CACHING_PROXY_SERVICE_IP) describes a problem they do not have.
        The runner's own per-cycle bootstrap probe deliberately does NOT pass it:
        there, a missing cache silently sends the whole cycle's guests direct to
        the internet, so the warning is the only place that "why" appears.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$VerifyHint,
        [switch]$NoBracketHost,
        [int]$ConnectAttempts = 1,
        [int]$ConnectBackoffMs = 200,
        [switch]$Quiet
    )
    # One spelling of "report that no cache answered", so a -Quiet caller cannot
    # be left a diagnostic that a later edit adds on the loud stream only.
    $noCacheIsNews = -not $Quiet
    $reportNoCache = {
        param([string]$Message)
        if ($noCacheIsNews) { Write-Warning $Message } else { Write-Verbose $Message }
    }
    $httpPort = Get-CachingProxyServicePort -Scheme http
    # External cache override -- $Env:YURUNA_CACHING_PROXY_SERVICE_IP short-circuits
    # local discovery and points at a remote squid. If the remote doesn't
    # answer, return $null (do NOT fall back to local) so misconfiguration
    # surfaces as "no cache" instead of silently flipping target.
    if ($Env:YURUNA_CACHING_PROXY_SERVICE_IP) {
        $externIP = $Env:YURUNA_CACHING_PROXY_SERVICE_IP.Trim()
        if (-not (Test-IPAddress $externIP)) {
            & $reportNoCache "YURUNA_CACHING_PROXY_SERVICE_IP='$externIP' is not a valid IPv4 or IPv6 address -- ignoring."
            return $null
        }
        # See https://yuruna.link/42e220c4-0004
        $lastOutcome = $null
        for ($attempt = 1; $attempt -le $ConnectAttempts; $attempt++) {
            if ($attempt -gt 1) { Start-Sleep -Milliseconds $ConnectBackoffMs }
            $lastOutcome = Get-TcpConnectionOutcome -IPAddress $externIP -Port $httpPort -TimeoutMs 3000
            if ($lastOutcome.Reachable) {
                return "http://$(if ($NoBracketHost) { $externIP } else { Format-IPUrlHost $externIP }):${httpPort}"
            }
        }
        # Say which failure it was. "Did not answer" reads as a network problem
        # and sends the operator to the uplink; a refusal in tens of ms is the
        # cache VM answering that its proxy is not running -- a different search
        # entirely, and the common one right after a cache rebuild.
        & $reportNoCache "YURUNA_CACHING_PROXY_SERVICE_IP=${externIP} set but the cache did not accept: $(Get-TcpOutcomeExplanation -Outcome $lastOutcome -Endpoint "${externIP}:${httpPort}")"
        return $null
    }

    # An empty saved IP means no owned cache; an unreachable saved IP is reported.
    # See https://yuruna.link/42e220c4-0004
    $stateIP = (Read-CachingProxyState).ipAddress
    if (-not $stateIP -or -not (Test-IPAddress $stateIP)) {
        & $reportNoCache "Resolve-CachingProxyUrl: state.ipAddress is empty -- no locally-owned cache. Set `$Env:YURUNA_CACHING_PROXY_SERVICE_IP to point at a remote cache, or run Start-CacheVM.ps1."
        return $null
    }
    # 1500 ms matches operate/Test-CachingProxy.ps1's CLI probe so a
    # cache that answers the standalone smoke test also answers here.
    # Tighter timeouts (~500 ms) leave a window where a momentarily
    # busy squid (cold start, big cidata fetch) misses the runner's
    # single bootstrap probe and silently strands the whole inner cycle.
    for ($attempt = 1; $attempt -le $ConnectAttempts; $attempt++) {
        if ($attempt -gt 1) { Start-Sleep -Milliseconds $ConnectBackoffMs }
        if (Test-TcpConnectWithin -IPAddress $stateIP -Port $httpPort -TimeoutMs 1500) {
            return "http://$(if ($NoBracketHost) { $stateIP } else { Format-IPUrlHost $stateIP }):${httpPort}"
        }
    }
    # Use the VM state to distinguish a stopped cache from a stale address.
    # See https://yuruna.link/42e220c4-0004
    $cause = " If not, re-run Start-CacheVM.ps1 (the VM may have restarted with a new DHCP lease)."
    if (Get-Command Get-VMState -ErrorAction SilentlyContinue) {
        $cacheVMName = 'yuruna-caching-proxy-service'
        if (Get-Command Get-YurunaServiceVMRoster -ErrorAction SilentlyContinue) {
            $entry = @(Get-YurunaServiceVMRoster -Key 'caching-proxy')
            if ($entry.Count -gt 0 -and $entry[0].VMName) { $cacheVMName = [string]$entry[0].VMName }
        }
        if (Get-Command Get-CacheVMName -ErrorAction SilentlyContinue) {
            $cacheVMName = Get-CacheVMName -DefaultName $cacheVMName
        }
        $vmState = ''
        try { $vmState = [string](Get-VMState -VMName $cacheVMName) } catch {
            Write-Verbose "Resolve-CachingProxyUrl: Get-VMState('$cacheVMName'): $($_.Exception.Message)"
        }
        switch ($vmState) {
            'stopped' {
                $cause = " CAUSE: VM '$cacheVMName' is registered but POWERED OFF -- the signature of a host reboot, which leaves every service VM registered and stopped. Start it rather than rebuilding (a rebuild costs ~15 min and discards the warm cache): the next runner cycle starts it automatically, or run 'Start-CacheVM.ps1' now."
            }
            'absent' {
                $cause = " CAUSE: no VM named '$cacheVMName' is registered on this host, so the recorded address belongs to a cache that no longer exists here. Run Start-CacheVM.ps1 to build one, or point at a remote cache with `$Env:YURUNA_CACHING_PROXY_SERVICE_IP."
            }
            'running' {
                $cause = " CAUSE: VM '$cacheVMName' IS running, so this is an address or networking problem rather than a stopped service -- the recorded address is most likely stale (a new DHCP lease). Re-run Start-CacheVM.ps1 to re-record it."
            }
        }
    }
    & $reportNoCache "Resolve-CachingProxyUrl: state.ipAddress=${stateIP} did not answer :${httpPort} within 1500 ms; treating cache as unavailable. Verify with '$($VerifyHint -f $stateIP, $httpPort)'; if it answers, the cache is running and the next runner cycle will pick it up.$cause"
    return $null
}

<#
.SYNOPSIS
    True when the given IP literal is one of THIS host's own addresses
    (loopback, or assigned to any local network interface).
.DESCRIPTION
    Lets the caching-proxy-service port-map dispatchers recognize a
    $Env:YURUNA_CACHING_PROXY_SERVICE_IP that names the local host itself. On the
    NAT-fallback topology the host's own LAN IP fronts the cache VM through
    host-managed forwarders, so treating that IP as an external cache --
    whose handling tears the local port map down as a stale leftover --
    would sever the very path the probe just validated. Read-only: no sudo,
    no platform commands; System.Net.NetworkInformation works on Windows,
    macOS, and Linux alike.
#>
function Test-HostOwnIPAddress {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$IPAddress)
    return ((Get-HostOwnIPVerdict -IPAddress $IPAddress) -eq 'local')
}

<#
.SYNOPSIS
    Tri-state ownership verdict for an IP literal: 'local', 'nonlocal',
    or 'unknown' when NIC enumeration could not give a complete answer.
.DESCRIPTION
    The boolean Test-HostOwnIPAddress collapses "definitely not one of
    this host's addresses" and "could not enumerate every NIC" into the
    same $false -- and on hosts that start/stop guests each cycle,
    interface churn makes transient enumeration failures routine. A
    caller deciding whether to TEAR DOWN this host's own port forwarders
    must not act on that ambiguity: a wrong 'nonlocal' severs the
    guest-facing proxy ports (self-teardown), while a wrong 'local'
    merely re-asserts a port map. 'unknown' lets teardown decisions land
    on the safe side. An unparseable literal is also 'unknown' for the
    same reason.
#>
function Get-HostOwnIPVerdict {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$IPAddress)
    $parsed = $null
    if (-not [System.Net.IPAddress]::TryParse($IPAddress.Trim(), [ref]$parsed)) { return 'unknown' }
    if ([System.Net.IPAddress]::IsLoopback($parsed)) { return 'local' }
    $enumerationIncomplete = $false
    $nics = $null
    try {
        $nics = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()
    } catch {
        Write-Debug "Get-HostOwnIPVerdict: NIC enumeration failed: $($_.Exception.Message)"
        return 'unknown'
    }
    foreach ($nic in $nics) {
        try {
            foreach ($unicast in $nic.GetIPProperties().UnicastAddresses) {
                if ($unicast.Address.Equals($parsed)) { return 'local' }
            }
        } catch {
            # A NIC that cannot report its addresses (driver quirk, hot
            # unplug race) might be the one owning the probed IP, so the
            # negative answer below is no longer trustworthy.
            Write-Debug "Get-HostOwnIPVerdict: $($nic.Name): $($_.Exception.Message)"
            $enumerationIncomplete = $true
        }
    }
    if ($enumerationIncomplete) { return 'unknown' }
    return 'nonlocal'
}

# --- REGION: Exports
Export-ModuleMember -Function Invoke-GuestVMBuilder, Write-GetImageLine, Wait-StableVMIP, Resolve-VMAddress, Invoke-GuestImageScript, Invoke-CachingProxyServiceAvailableProbe, Test-HostOwnIPAddress, Get-HostOwnIPVerdict, `
    New-YurunaHostResult, Get-YurunaProvisionResultPath, Write-YurunaProvisionResult, Read-YurunaProvisionResult, `
    Invoke-YurunaDiskSnapshotSave, Read-YurunaPortMapLedger, Get-YurunaPortMapPlan, Set-YurunaPortMapOwner
