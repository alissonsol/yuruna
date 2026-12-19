<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4292f906-bf44-485f-9134-f35f5dced880
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test host automation state capture restore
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
    Capture the host settings Enable-TestAutomation is about to change, so
    Disable-TestAutomation can put them back.
.DESCRIPTION
    Disable cannot guess what a knob was before automation touched it. "Display
    sleep was 10 minutes" and "display sleep was never set" are different
    machines, and restoring a plausible default to the second one is a silent
    change the operator never asked for. So Enable records the prior value of
    every knob it will write, once, before writing anything.

    Three rules shape the file:

      * Written ONCE, never overwritten. A second Enable run would otherwise
        capture the values Enable itself wrote and record them as the
        operator's -- which quietly makes the automation settings permanent.
      * Per-knob, not all-or-nothing. A partially-applied Enable (sudo declined
        halfway, a package missing) still leaves a usable record for the knobs
        it did reach.
      * Absent-before is recorded EXPLICITLY, as $null with Present = $false.
        "Remove what we added" and "restore what was there" are different
        actions, and a missing key cannot distinguish them.

    Reading is deliberately tolerant: every reader is wrapped so a knob this OS
    does not surface records as absent instead of ending the capture. A capture
    that stops halfway is worse than one with holes in it, because Enable
    proceeds either way.
#>

#requires -version 7

Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Configuration.psm1') -DisableNameChecking
Set-StrictMode -Version Latest

# See https://yuruna.link/4213a0b3-0060
$script:HostAutomationStateSchemaVersion = 2

function Get-HostAutomationStateSchemaVersion {
<#
.SYNOPSIS
    The capture-format version this module writes and restores against.
.OUTPUTS
    [int]
#>
    [CmdletBinding()]
    [OutputType([int])]
    param()
    return $script:HostAutomationStateSchemaVersion
}

function Get-HostAutomationStatePath {
<#
.SYNOPSIS
    Path of the pre-automation capture file.
.DESCRIPTION
    Lives in the harness runtime dir (status/runtime/) alongside the other small
    operationally-interesting state -- so it is served at /runtime/ for
    inspection, and a runtime dir override moves it with everything else.
.OUTPUTS
    [string]
#>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if (-not $env:YURUNA_RUNTIME_DIR) {
        if (-not (Get-Command Initialize-YurunaRuntimeDir -ErrorAction SilentlyContinue)) {
            Import-Module (Join-Path $PSScriptRoot 'Test.YurunaDirectory.psm1') -Global -Force -DisableNameChecking -Verbose:$false
        }
        [void](Initialize-YurunaRuntimeDir)
    }
    return (Join-Path $env:YURUNA_RUNTIME_DIR 'host.pre-automation.json')
}

function Get-HostOSVersionStamp {
<#
.SYNOPSIS
    This host's operating-system identity, in the shape the capture records it.
.DESCRIPTION
    Every knob Enable writes is a setting of the operating system or of an app
    that ships alongside it, so a capture only describes the OS it was taken on.
    A major upgrade rebuilds parts of that surface -- app preference domains are
    recreated from defaults, privacy grants are re-asked -- and a host upgraded
    after setup comes back with some of those settings gone while the capture
    still records them as applied. Recording the OS is what lets a later reader
    name that as the cause instead of reporting drifted knobs with no
    explanation for why they drifted together.

    Only the major component is compared downstream. A point release does not
    rebuild an app container, and a check that spoke up on every 27.0 -> 27.1
    would be silenced long before the upgrade it exists to catch.
.OUTPUTS
    [pscustomobject] with Family, Version, Build and Major. Version is '' and
    Major is 0 on a host that does not answer, which readers treat as "cannot
    tell" rather than as a change.
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $family  = 'unknown'
    $version = ''
    $build   = ''

    # os-release quotes values inconsistently across distributions, and a
    # version compared with its quotes still attached never matches the one
    # read back without them.
    $unquote = {
        param([string]$Text)
        $t = "$Text".Trim()
        $t = $t -replace '^"(.*)"$', '$1'
        $t = $t -replace "^'(.*)'$", '$1'
        return $t
    }

    try {
        if ($IsMacOS) {
            $family  = 'macos'
            $version = "$(& sw_vers -productVersion 2>$null)".Trim()
            $build   = "$(& sw_vers -buildVersion   2>$null)".Trim()
        } elseif ($IsWindows) {
            $family  = 'windows'
            $osv     = [Environment]::OSVersion.Version
            $version = "$($osv.Major).$($osv.Minor)"
            $build   = "$($osv.Build)"
        } elseif ($IsLinux) {
            $family = 'linux'
            # The kernel version moves with a routine security update and says
            # nothing about whether the settings surface was rebuilt; the
            # distribution release is the thing that does. /etc/os-release is
            # the one file every distribution agrees on.
            if (Test-Path -LiteralPath '/etc/os-release') {
                foreach ($line in (Get-Content -LiteralPath '/etc/os-release' -ErrorAction Stop)) {
                    if ($line -match '^\s*ID\s*=\s*(.+)$')         { $family  = 'linux/' + (& $unquote $Matches[1]) }
                    if ($line -match '^\s*VERSION_ID\s*=\s*(.+)$') { $version = (& $unquote $Matches[1]) }
                }
            }
        }
    } catch {
        # A host that will not say what it is records as unknown and the drift
        # check stays quiet. Failing the capture over the stamp would trade a
        # configured host for a bookkeeping field.
        Write-Debug "OS version stamp failed: $_"
    }

    $major = 0
    $majorMatch = [regex]::Match($version, '^\s*(\d+)')
    if ($majorMatch.Success) { $major = [int]$majorMatch.Groups[1].Value }

    return [pscustomobject]@{
        Family  = $family
        Version = $version
        Build   = $build
        Major   = $major
    }
}

function Read-HostAutomationState {
<#
.SYNOPSIS
    The captured pre-automation state, or $null when this host has none.
.DESCRIPTION
    $null is the ordinary answer on a host enabled before the capture shipped,
    and Disable treats it as "reverse only what is provably ours" rather than as
    an error. A corrupt file is reported and treated the same way: guessing at
    half-parsed prior state is how a restore does damage.
.OUTPUTS
    [pscustomobject] or $null.
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$Path = '')

    if (-not $Path) { $Path = Get-HostAutomationStatePath }
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ($raw | ConvertFrom-Json -ErrorAction Stop)
    } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_ca27bb897af1e0b4' -Arguments @{ path = "$Path"; message = "$($_.Exception.Message)" })
        return $null
    }
}

function New-HostAutomationSetting {
<#
.SYNOPSIS
    One captured knob: what it was, and whether it existed at all.
.PARAMETER Present
    $false records "there was no value here". Restoring then means REMOVING what
    Enable added, not writing some default back.
#>
    # A pure in-memory constructor: it returns a hashtable and touches nothing
    # on the host, so there is no state for -WhatIf to preview.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Builds and returns a hashtable; changes no system state.')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$Name,
        $Value = $null,
        [bool]$Present = $true,
        [string]$Note = ''
    )
    $knob = @{ name = $Name; present = $Present; value = $Value }
    if ($Note) { $knob['note'] = $Note }
    return $knob
}

function Invoke-CaptureRead {
<#
.SYNOPSIS
    Run one capture reader, turning any failure into an absent knob.
.DESCRIPTION
    The single most important property of the capture is that it does not throw:
    it runs immediately before Enable changes the host, and an exception here
    would abort a setup for the sake of recording it. A reader that fails
    records absent-with-a-note, which Disable reads as "do not touch this".
#>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Reader
    )
    try {
        $value = & $Reader
        if ($null -eq $value -or ($value -is [string] -and [string]::IsNullOrWhiteSpace($value))) {
            return (New-HostAutomationSetting -Name $Name -Present $false)
        }
        return (New-HostAutomationSetting -Name $Name -Value $value)
    } catch {
        Write-Verbose "capture '$Name': $($_.Exception.Message)"
        return (New-HostAutomationSetting -Name $Name -Present $false -Note (Format-YurunaOperatorMessage -Key 'runner.operator_a26e642cab079303' -Arguments @{ message = "$($_.Exception.Message)" }))
    }
}

function Get-LinuxAutomationGsetting {
    <# .SYNOPSIS
        Returns the single capture, apply, and restore table for GNOME settings.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param()
    return @(
        ,@('org.gnome.settings-daemon.plugins.power', 'sleep-inactive-ac-type', 'nothing')
        ,@('org.gnome.settings-daemon.plugins.power', 'sleep-inactive-battery-type', 'nothing')
        ,@('org.gnome.desktop.session', 'idle-delay', 'uint32 0')
        ,@('org.gnome.desktop.screensaver', 'lock-enabled', 'false')
        ,@('org.gnome.settings-daemon.plugins.power', 'idle-dim', 'false')
    )
}

function Get-LinuxPreAutomationState {
<#
.SYNOPSIS
    Capture the ubuntu.kvm knobs Enable-TestAutomation writes.
.DESCRIPTION
    Covers the gsettings idle/lock/dim set, the NTP state, and -- only on the
    standalone Enable path -- the libvirtd/virtlogd enabled-state. Group
    membership (libvirt, kvm, systemd-journal) and the KVM storage ACLs are
    captured before Enable adds them, so Disable can preserve existing grants.
#>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $knobs = @{}
    $haveGsettings = [bool](Get-Command -Name 'gsettings' -ErrorAction SilentlyContinue)
    foreach ($t in (Get-LinuxAutomationGsetting)) {
        $schema = $t[0]; $key = $t[1]
        $knobs["gsettings/$schema/$key"] = Invoke-CaptureRead -Name "gsettings $schema $key" -Reader {
            if (-not $haveGsettings) { return $null }
            # A schema this GNOME build does not ship exits non-zero; that is
            # "absent", not a failure worth a note.
            $v = & gsettings get $schema $key 2>$null
            if ($LASTEXITCODE -ne 0) { return $null }
            return "$v".Trim()
        }.GetNewClosure()
    }

    $knobs['timedatectl/ntp'] = Invoke-CaptureRead -Name 'timedatectl NTP' -Reader {
        if (-not (Get-Command -Name 'timedatectl' -ErrorAction SilentlyContinue)) { return $null }
        $line = & timedatectl show --property=NTP --value 2>$null
        if ($LASTEXITCODE -ne 0) { return $null }
        return "$line".Trim()
    }

    foreach ($unit in @('libvirtd', 'virtlogd')) {
        $knobs["systemd/$unit"] = Invoke-CaptureRead -Name "systemctl is-enabled $unit" -Reader {
            if (-not (Get-Command -Name 'systemctl' -ErrorAction SilentlyContinue)) { return $null }
            # is-enabled exits non-zero for 'disabled' yet still PRINTS it, so
            # the output is the answer and the exit code is not.
            $v = & systemctl is-enabled $unit 2>$null
            if ([string]::IsNullOrWhiteSpace("$v")) { return $null }
            return "$v".Trim()
        }.GetNewClosure()
    }

    foreach ($grp in @('libvirt', 'kvm', 'systemd-journal')) {
        $knobs["group/$grp"] = Invoke-CaptureRead -Name "membership of $grp" -Reader {
            $line = & getent group $grp 2>$null
            if (-not $line) { return 'no-such-group' }
            $members = (("$line" -split ':', 4)[3]) -split ','
            return $(if ($members -contains $env:USER) { 'member' } else { 'not-a-member' })
        }.GetNewClosure()
    }

    $knobs['acl/home'] = Invoke-CaptureRead -Name "libvirt-qemu search ACL on $HOME" -Reader {
        if (-not (Get-Command -Name 'getfacl' -ErrorAction SilentlyContinue)) { return $null }
        $acl = & getfacl -p $HOME 2>$null
        if ($LASTEXITCODE -ne 0) { return $null }
        return $(if ($acl -match '^user:libvirt-qemu:') { 'present' } else { 'absent' })
    }

    $knobs['acl/kvm-storage'] = Invoke-CaptureRead -Name 'libvirt-qemu storage search ACLs' -Reader {
        $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
        Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.Common.psm1') -DisableNameChecking
        Import-Module (Join-Path $repoRoot 'framework/host/ubuntu.kvm/modules/Yuruna.KvmStorage.psm1') -DisableNameChecking
        $storageRoot = Get-YurunaHostDataRoot -RepoRoot $repoRoot
        $directories = @((Join-Path $storageRoot 'image'), (Join-Path $storageRoot 'vms'))
        @(
            foreach ($path in (Get-KvmStorageSearchDirectory -Directory $directories)) {
                $acl = Get-KvmStorageSearchAcl -Directory $path
                if ($acl -and -not $acl.Entry -and $acl.Other -notlike '*x' -and (-not $acl.Mask -or $acl.Mask -like '*x')) { $path }
            }
        )
    }

    return $knobs
}

function Get-MacPreAutomationState {
<#
.SYNOPSIS
    Capture the macos.utm knobs Set-MacHostConditionSet writes.
.DESCRIPTION
    Display sleep is captured for AC and battery SEPARATELY, because pmset
    writes them separately (-c / -b) and a Mac restored to one value on both
    has silently lost its battery policy. The pmset guard list is read from
    Get-MacPmsetGuardList so this capture cannot drift from the set actually
    applied: a guard added there is captured here without an edit.
#>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $knobs = @{}
    if (-not $IsMacOS) { return $knobs }

    # The apply side owns both the guard list and the `defaults` argument order,
    # so this capture reads them from there rather than restating either. A
    # capture that spells a command differently from the write it is recording
    # is a capture of the wrong thing.
    if (-not (Get-Command Get-MacDefaultsCommandArgument -ErrorAction SilentlyContinue)) {
        $macModule = Join-Path $PSScriptRoot 'Test.HostCondition.Mac.psm1'
        if (Test-Path -LiteralPath $macModule) {
            Import-Module $macModule -Global -Force -DisableNameChecking -Verbose:$false
        }
    }

    # `pmset -g custom` prints an AC Power block and a Battery Power block; the
    # same key appears in both with different values, so the block has to be
    # tracked while parsing rather than the first match taken.
    $custom = @(& pmset -g custom 2>$null)
    $section = ''
    $acValues  = @{}
    $batValues = @{}
    foreach ($line in $custom) {
        if ($line -match '^\s*AC Power:')      { $section = 'ac';  continue }
        if ($line -match '^\s*Battery Power:') { $section = 'bat'; continue }
        if ($line -match '^\s*([A-Za-z]+)\s+(\S+)\s*$') {
            $k = $Matches[1]; $v = $Matches[2]
            if ($section -eq 'ac')  { $acValues[$k]  = $v }
            if ($section -eq 'bat') { $batValues[$k] = $v }
        }
    }

    foreach ($key in @('displaysleep', 'sleep', 'disksleep')) {
        foreach ($pair in @(@{ Scope = 'ac'; Table = $acValues }, @{ Scope = 'battery'; Table = $batValues })) {
            $scope = $pair.Scope; $table = $pair.Table
            $knobs["pmset/$scope/$key"] = Invoke-CaptureRead -Name "pmset -$scope $key" -Reader {
                if ($table.ContainsKey($key)) { return "$($table[$key])" }
                return $null
            }.GetNewClosure()
        }
    }

    if (Get-Command Get-MacPmsetGuardList -ErrorAction SilentlyContinue) {
        foreach ($guard in (Get-MacPmsetGuardList)) {
            $key = $guard.Key
            $knobs["pmset/guard/$key"] = Invoke-CaptureRead -Name "pmset $key" -Reader {
                if ($acValues.ContainsKey($key)) { return "$($acValues[$key])" }
                return $null
            }.GetNewClosure()
        }
    }

    # Both domains: the user domain and -currentHost hold independent values,
    # and Set- writes both. Restoring only one leaves the Mac in a state it was
    # never in.
    foreach ($spec in @(
        @{ Key = 'screensaver/user/idleTime'                  ; Args = @('com.apple.screensaver', 'idleTime') }
        @{ Key = 'screensaver/user/askForPassword'            ; Args = @('com.apple.screensaver', 'askForPassword') }
        @{ Key = 'screensaver/user/askForPasswordDelay'       ; Args = @('com.apple.screensaver', 'askForPasswordDelay') }
        @{ Key = 'screensaver/currentHost/idleTime'           ; Args = @('-currentHost', 'com.apple.screensaver', 'idleTime') }
        @{ Key = 'screensaver/currentHost/askForPassword'     ; Args = @('-currentHost', 'com.apple.screensaver', 'askForPassword') }
        @{ Key = 'screensaver/currentHost/askForPasswordDelay'; Args = @('-currentHost', 'com.apple.screensaver', 'askForPasswordDelay') }
        @{ Key = 'dock/wvous-tl-corner'                       ; Args = @('com.apple.dock', 'wvous-tl-corner') }
        @{ Key = 'dock/wvous-tr-corner'                       ; Args = @('com.apple.dock', 'wvous-tr-corner') }
        @{ Key = 'dock/wvous-bl-corner'                       ; Args = @('com.apple.dock', 'wvous-bl-corner') }
        @{ Key = 'dock/wvous-br-corner'                       ; Args = @('com.apple.dock', 'wvous-br-corner') }
        @{ Key = 'dock/wvous-tl-modifier'                     ; Args = @('com.apple.dock', 'wvous-tl-modifier') }
        @{ Key = 'dock/wvous-tr-modifier'                     ; Args = @('com.apple.dock', 'wvous-tr-modifier') }
        @{ Key = 'dock/wvous-bl-modifier'                     ; Args = @('com.apple.dock', 'wvous-bl-modifier') }
        @{ Key = 'dock/wvous-br-modifier'                     ; Args = @('com.apple.dock', 'wvous-br-modifier') }
        @{ Key = 'utm/NSAppSleepDisabled'                     ; Args = @('com.utmapp.UTM', 'NSAppSleepDisabled') }
        @{ Key = 'utm/KeepRunningAfterLastWindowClosed'       ; Args = @('com.utmapp.UTM', 'KeepRunningAfterLastWindowClosed') }
        @{ Key = 'global/AppleSpacesSwitchOnActivation'       ; Args = @('NSGlobalDomain', 'AppleSpacesSwitchOnActivation') }
    )) {
        # See https://yuruna.link/4213a0b3-0061
        $specArgs = @($spec.Args)
        $knobs["defaults/$($spec.Key)"] = Invoke-CaptureRead -Name "defaults: $($specArgs -join ' ')" -Reader {
            $defaultsArgs = @(Get-MacDefaultsCommandArgument -Verb 'read' -DefaultsArgs $specArgs)
            $v = & defaults @defaultsArgs 2>$null
            # Exit code, not emptiness: a key legitimately holding "" is not the
            # same as a key that does not exist, and only the exit code says which.
            if ($LASTEXITCODE -ne 0) { return $null }
            return "$v".Trim()
        }.GetNewClosure()
    }

    $knobs['sysadminctl/screenLock'] = Invoke-CaptureRead -Name 'sysadminctl -screenLock status' -Reader {
        # sysadminctl reports on stderr; 2>&1 or the status is lost.
        $out = & sysadminctl -screenLock status 2>&1
        if ([string]::IsNullOrWhiteSpace("$out")) { return $null }
        return "$out".Trim()
    }

    $knobs['autologout'] = Invoke-CaptureRead -Name 'com.apple.autologout AutoLogOutDelay' -Reader {
        $v = & defaults read /Library/Preferences/.GlobalPreferences com.apple.autologout.AutoLogOutDelay 2>$null
        if ($LASTEXITCODE -ne 0) { return $null }
        return "$v".Trim()
    }

    $knobs['networktime'] = Invoke-CaptureRead -Name 'systemsetup -getusingnetworktime' -Reader {
        $v = & systemsetup -getusingnetworktime 2>$null
        if ([string]::IsNullOrWhiteSpace("$v")) { return $null }
        return "$v".Trim()
    }

    return $knobs
}

function ConvertFrom-YurunaPowerSettingIndex {
<#
.SYNOPSIS
    Read the AC or DC index from a single-setting powercfg query in any locale.
.DESCRIPTION
    The final two hexadecimal fields are the AC and DC values. Labels are
    translated by Windows; numeric field order is fixed. Missing fields remain
    unknown rather than claiming the setting is disabled.
.PARAMETER SettingGuid
    In a multi-setting query, select this setting's block before reading its indexes.
#>
    [CmdletBinding()]
    [OutputType([Nullable[long]])]
    param(
        [AllowEmptyCollection()][string[]]$Output,
        [ValidateSet('AC','DC')][string]$Scheme = 'AC',
        [guid]$SettingGuid = [guid]::Empty
    )
    if ($SettingGuid -ne [guid]::Empty) {
        $found = $false
        $Output = @(foreach ($line in $Output) {
            if ($line -match '^[^:]+:\s*(?<guid>[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})(?:\s|$)') {
                if ($found) { break }
                $found = [guid]$Matches['guid'] -eq $SettingGuid
            } elseif ($found) {
                $line
            }
        })
    }
    $values = @(foreach ($line in $Output) {
        if ($line -match ':\s*0x([0-9a-fA-F]+)\s*$') { [Convert]::ToInt64($Matches[1], 16) }
    })
    if ($values.Count -lt 2) { return $null }
    return $values[$values.Count - $(if ($Scheme -eq 'AC') { 2 } else { 1 })]
}

function Read-WindowsResumeLockSetting {
<#
.SYNOPSIS
    Read the active scheme's resume lock indexes, retrying a temporary power service failure.
.DESCRIPTION
    CONSOLELOCK is hidden. A normal query can omit it even when it is set.
    Use the hidden settings query and match its GUID so indexes from a different
    setting, or a localized label, cannot change the result.
.OUTPUTS
    [pscustomobject] Ac and Dc (nullable indexes), and Detail when either is unknown.
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    if (-not (Get-Command Invoke-BoundedNativeCommand -ErrorAction SilentlyContinue)) {
        Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Common.psm1') -DisableNameChecking
    }
    $result = [pscustomobject]@{ Ac = $null; Dc = $null; Detail = '' }
    # Win32 errors for a temporarily unavailable or busy device or RPC service.
    $transientExitCodes = @(21, 32, 33, 170, 1237, 1460, 1722, 1723, 1726, 1727)
    $attemptLimit = 3
    for ($attempt = 1; $attempt -le $attemptLimit; $attempt++) {
        $query = Invoke-BoundedNativeCommand -FilePath 'powercfg' -ArgumentList '/qh' -TimeoutSeconds 5
        if ((Test-BoundedNativeResultComplete -Result $query) -and $query['ExitCode'] -eq 0) {
            $lines = "$($query['StdOut'])" -split '\r?\n'
            $setting = [guid]'0e796bdb-100d-47d6-a2d5-f7d2daa51f51'
            $result.Ac = ConvertFrom-YurunaPowerSettingIndex -Output $lines -Scheme AC -SettingGuid $setting
            $result.Dc = ConvertFrom-YurunaPowerSettingIndex -Output $lines -Scheme DC -SettingGuid $setting
            if ($null -eq $result.Ac -or $null -eq $result.Dc) { $result.Detail = 'The hidden settings query did not report both AC and DC indexes.' }
            return $result
        }
        $message = if ($query['StdErr']) { [string]$query['StdErr'] } else { [string]$query['StdOut'] }
        $firstLine = ($message.Trim() -split '\r?\n', 2)[0].Trim()
        # The tool can report a bare system error without a specific Win32 code.
        $genericError = $query['ExitCode'] -eq 1 -and (-not $firstLine -or $firstLine -match '^System error\.?$')
        $retryable = $query['Started'] -and -not $query['KillFailed'] -and
            ($query['TimedOut'] -or $query['DrainTimedOut'] -or $query['ExitCode'] -in $transientExitCodes -or $genericError)
        if (-not $retryable -or $attempt -eq $attemptLimit) { break }
        Write-Verbose "Retrying the powercfg resume lock query (attempt $($attempt + 1) of $attemptLimit)."
        Start-Sleep -Milliseconds (250 * $attempt)
    }
    $result.Detail = if (-not $query['Started']) { "Powercfg did not start. $($query['StartError'])".Trim() }
        elseif ($query['TimedOut']) { "Powercfg timed out after $attempt attempt(s)." }
        elseif ($query['DrainTimedOut'] -or $query['OutputTruncated']) { 'Powercfg returned incomplete output.' }
        else { "Powercfg exited $($query['ExitCode']). $firstLine".Trim() }
    return $result
}

function Get-WindowsPreAutomationState {
<#
.SYNOPSIS
    Capture the windows.hyper-v knobs Set-WindowsHostConditionSet writes.
.DESCRIPTION
    Includes the prior Enabled state of each BUILT-IN inbound ICMPv4 rule Enable
    switches on, recorded by rule name. Those rules already existed on the host;
    turning them off wholesale on Disable would break unrelated things, so only
    the ones Enable actually changed can be put back.
#>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $knobs = @{}
    if (-not $IsWindows) { return $knobs }

    foreach ($scheme in @('AC', 'DC')) {
        $knobs["powercfg/monitor-timeout-$scheme"] = Invoke-CaptureRead -Name "powercfg monitor timeout ($scheme)" -Reader {
            $out = & powercfg /query SCHEME_CURRENT SUB_VIDEO VIDEOIDLE 2>$null
            if ($LASTEXITCODE -ne 0) { return $null }
            $value = ConvertFrom-YurunaPowerSettingIndex -Output $out -Scheme $scheme
            if ($null -ne $value) { return [string]$value }
            return $null
        }.GetNewClosure()
    }

    # Capture AC and DC separately so a restore can put back different values.
    $resumeLock = Invoke-CaptureRead -Name 'powercfg CONSOLELOCK' -Reader { Read-WindowsResumeLockSetting }
    $resumeValues = $resumeLock['value']
    $note = if ($resumeValues) { $resumeValues.Detail } else { $resumeLock['note'] }
    foreach ($scheme in @('AC', 'DC')) {
        $value = if ($resumeValues) { $resumeValues.$scheme }
        $knobs["powercfg/CONSOLELOCK-$scheme"] = New-HostAutomationSetting -Name "powercfg CONSOLELOCK ($scheme)" `
            -Present ($null -ne $value) -Value $(if ($null -ne $value) { [string]$value }) -Note $note
    }

    $knobs['policy/InactivityTimeoutSecs'] = Invoke-CaptureRead -Name 'InactivityTimeoutSecs' -Reader {
        $key = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
        if (-not (Test-Path -LiteralPath $key)) { return $null }
        $item = Get-ItemProperty -LiteralPath $key -Name 'InactivityTimeoutSecs' -ErrorAction SilentlyContinue
        if (-not $item) { return $null }
        return [string]$item.InactivityTimeoutSecs
    }

    # Per-monitor scaling: DpiValue is a per-display offset under a key whose
    # name identifies the monitor, so the capture is keyed by that name and a
    # monitor absent at Disable time is reported rather than guessed at.
    $knobs['dpi/perMonitor'] = Invoke-CaptureRead -Name 'per-monitor DpiValue' -Reader {
        $root = 'HKCU:\Control Panel\Desktop\PerMonitorSettings'
        if (-not (Test-Path -LiteralPath $root)) { return $null }
        $map = @{}
        foreach ($sub in (Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            $item = Get-ItemProperty -LiteralPath $sub.PSPath -Name 'DpiValue' -ErrorAction SilentlyContinue
            if ($item) { $map[$sub.PSChildName] = [string]$item.DpiValue }
            else { $map[$sub.PSChildName] = 'absent' }
        }
        if ($map.Count -eq 0) { return $null }
        return $map
    }

    foreach ($name in @('LogPixels', 'Win8DpiScaling')) {
        $knobs["dpi/$name"] = Invoke-CaptureRead -Name "Desktop\\$name" -Reader {
            $item = Get-ItemProperty -LiteralPath 'HKCU:\Control Panel\Desktop' -Name $name -ErrorAction SilentlyContinue
            if (-not $item) { return $null }
            return [string]$item.$name
        }.GetNewClosure()
    }

    $knobs['dpi/TextScaleFactor'] = Invoke-CaptureRead -Name 'TextScaleFactor' -Reader {
        $item = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Accessibility' -Name 'TextScaleFactor' -ErrorAction SilentlyContinue
        if (-not $item) { return $null }
        return [string]$item.TextScaleFactor
    }

    # Selected by PROTOCOL FILTER, deliberately matching Set-WindowsHostConditionSet
    # rule-for-rule. Selecting on DisplayName instead would miss every rule whose
    # name does not spell "ICMPv4" -- Enable would switch those on and Disable
    # would have no record to switch them back, which is the silent half-restore
    # this capture exists to prevent.
    $knobs['firewall/icmpv4BuiltIn'] = Invoke-CaptureRead -Name 'built-in ICMPv4 rule Enabled state' -Reader {
        if (-not (Get-Command Get-NetFirewallRule -ErrorAction SilentlyContinue)) { return $null }

        # See https://yuruna.link/4213a0b3-0062
        $rules = @(Get-NetFirewallRule -PolicyStore ActiveStore -Direction Inbound -Action Allow -ErrorAction SilentlyContinue)
        if ($rules.Count -eq 0) { return $null }

        $echoRuleIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($filter in ($rules | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue)) {
            if ("$($filter.Protocol)" -ne 'ICMPv4') { continue }
            # IcmpType 8 is echo request; it may be listed as '8', '8:*' or among
            # others. 'Any' includes echo request, so it counts too -- the same
            # test Set-WindowsHostConditionSet applies.
            $types = ($filter.IcmpType -join ',')
            if ($types -match '(^|,)8(:|\*|,|$)' -or $types -match '(^|,)Any($|,)') {
                [void]$echoRuleIds.Add([string]$filter.InstanceID)
            }
        }

        $map = @{}
        foreach ($rule in $rules) {
            if (-not $echoRuleIds.Contains([string]$rule.Name)) { continue }
            # Our own rule is removed outright, not restored -- recording its
            # state would invite Disable to "restore" a rule it just deleted.
            if ($rule.DisplayName -like 'Yuruna:*') { continue }
            $map[$rule.Name] = [string]$rule.Enabled
        }
        if ($map.Count -eq 0) { return $null }
        return $map
    }

    # Startup type AND run state, because Sync-WindowsHostClock changes both:
    # W32Time ships trigger-started and stopped on a host that never joins a
    # domain, and restoring only the startup type would leave a service running
    # that was not running before.
    $knobs['service/W32Time'] = Invoke-CaptureRead -Name 'W32Time service state' -Reader {
        $svc = Get-Service -Name 'W32Time' -ErrorAction SilentlyContinue
        if (-not $svc) { return $null }
        return @{ StartType = [string]$svc.StartType; Status = [string]$svc.Status }
    }

    return $knobs
}

function Save-HostAutomationState {
<#
.SYNOPSIS
    Capture this host's pre-automation state, once. Returns the path written, or
    '' when a capture already existed (or -WhatIf suppressed the write).
.DESCRIPTION
    Call this from Enable-TestAutomation BEFORE any setting is changed.

    Refuses to overwrite an existing capture. That refusal is the whole point:
    the second Enable run sees the values the first one wrote, and recording
    those as "the operator's settings" would make the automation permanent while
    looking like it had been captured correctly.
.PARAMETER Platform
    'ubuntu.kvm' | 'macos.utm' | 'windows.hyper-v'. Selects the reader set.
.PARAMETER Force
    Overwrite an existing capture. For re-capturing a host deliberately returned
    to its own settings by hand; not part of any normal flow.
.OUTPUTS
    [string] path written, or ''.
#>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('ubuntu.kvm', 'macos.utm', 'windows.hyper-v')]
        [string]$Platform,
        [switch]$Force
    )

    $path = Get-HostAutomationStatePath
    if ((Test-Path -LiteralPath $path) -and -not $Force) {
        Write-Verbose "Pre-automation state was already captured at $path; leaving it as it is."
        return ''
    }

    $knobs = switch ($Platform) {
        'ubuntu.kvm'      { Get-LinuxPreAutomationState }
        'macos.utm'       { Get-MacPreAutomationState }
        'windows.hyper-v' { Get-WindowsPreAutomationState }
    }

    $doc = [ordered]@{
        schemaVersion = $script:HostAutomationStateSchemaVersion
        platform      = $Platform
        os            = Get-HostOSVersionStamp
        capturedUtc   = [datetime]::UtcNow.ToString('o')
        capturedBy    = $(if ($env:USER) { $env:USER } elseif ($env:USERNAME) { $env:USERNAME } else { 'unknown' })
        knobs         = $knobs
    }

    if (-not $PSCmdlet.ShouldProcess($path, (Format-YurunaOperatorMessage -Key 'runner.operator_a84605d29e1e0867'))) { return '' }
    try {
        $dir = Split-Path -Parent $path
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        # Depth 6: the per-monitor and firewall knobs nest a map inside a knob
        # inside the knob table, and the default depth of 2 would render those
        # as type names instead of values.
        $doc | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $path -Encoding utf8
        Write-Verbose "Captured pre-automation state to $path ($($knobs.Count) knobs)."
        return $path
    } catch {
        # Never fatal: Enable's job is to configure the host, and failing that
        # because the record could not be written would trade a working host for
        # a bookkeeping problem. Disable degrades to "reverse only what is
        # provably ours", which it already handles.
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_7def89dc77aaa4db' -Arguments @{ path = "$path"; message = "$($_.Exception.Message)" })
        return ''
    }
}

function Get-HostAutomationSetting {
<#
.SYNOPSIS
    One knob from a capture: @{ present; value }, or $null when the capture has
    no record of it.
.DESCRIPTION
    $null and "present = $false" are different answers and callers must treat
    them differently. $null means "never captured" -- leave the setting alone.
    present=$false means "captured, and there was nothing there" -- remove what
    Enable added. Collapsing the two turns an unknown into a deletion.
.OUTPUTS
    [pscustomobject] with .present and .value, or $null.
#>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        $State,
        [Parameter(Mandatory)][string]$Name
    )
    if (-not $State) { return $null }
    if (-not $State.PSObject.Properties['knobs']) { return $null }
    $knobs = $State.knobs
    if (-not $knobs) { return $null }
    $prop = $knobs.PSObject.Properties[$Name]
    if (-not $prop) { return $null }
    return $prop.Value
}

function Get-HostAutomationOSDrift {
<#
.SYNOPSIS
    One operator-readable line naming the operating-system change since this
    host was set up, or $null when there is nothing to say.
.DESCRIPTION
    The settings Enable applies survive a reboot but not always a major OS
    upgrade: app preference domains are rebuilt from defaults and privacy
    grants are re-asked, so a host that was configured and then upgraded
    presents as a host that was never configured -- several unrelated-looking
    settings gone at once, each reported on its own, none of them naming the
    event they share. Said once, up front, the whole set reads as one thing
    with one fix.

    Silent unless the MAJOR version moved. A capture taken before the OS was
    recorded, a host that will not say what it is, and a point release all
    answer $null: none of them is evidence of a rebuilt settings surface, and a
    line that appears without evidence is one operators learn to scroll past.
.PARAMETER State
    A capture from Read-HostAutomationState.
.OUTPUTS
    [string] or $null.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param($State)

    if (-not $State) { return $null }
    # A capture written before this field existed holds no opinion about the OS.
    # Treating its silence as a match would be inventing agreement; treating it
    # as a change would warn every host that was set up earlier, once, forever.
    if (-not $State.PSObject.Properties['os']) { return $null }
    $was = $State.os
    if (-not $was -or -not $was.PSObject.Properties['Major']) { return $null }

    $wasMajor = 0
    try { $wasMajor = [int]$was.Major } catch { return $null }
    if ($wasMajor -le 0) { return $null }

    $now = Get-HostOSVersionStamp
    if ($now.Major -le 0)        { return $null }
    if ($now.Major -eq $wasMajor) { return $null }

    $wasText   = if ($was.PSObject.Properties['Version'] -and $was.Version) { "$($was.Version)" } else { "$wasMajor" }
    $nowText   = if ($now.Version) { $now.Version } else { "$($now.Major)" }
    # The captured family names what the settings were applied on; the current
    # one would be right only for as long as the two agree.
    $wasFamily = if ($was.PSObject.Properties['Family'] -and $was.Family) { "$($was.Family)" } else { "$($now.Family)" }

    return ("Host settings were applied on $wasFamily $wasText; this host now runs $nowText. " +
            'A major upgrade rebuilds app preference domains from their defaults and re-asks the privacy grants, ' +
            'so settings this host was configured with can be gone while the capture still records them as applied. ' +
            'Re-apply them with: pwsh operate/lab/Enable-TestAutomation.ps1')
}

function Assert-SafeToDisable {
<#
.SYNOPSIS
    $true when no other test runner owns this runtime dir.
.DESCRIPTION
    Restoring screen lock and display sleep underneath a live cycle would blank
    the display mid-capture and fail the run for reasons nothing in the
    transcript would explain. Uses the same PID+StartTime identity check the
    other entry points use, so a stale pid file does not block a legitimate
    Disable.
.OUTPUTS
    [bool]
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param([string]$RuntimeDir = '')

    if (-not $RuntimeDir) {
        if (-not $env:YURUNA_RUNTIME_DIR) {
            if (-not (Get-Command Initialize-YurunaRuntimeDir -ErrorAction SilentlyContinue)) {
                Import-Module (Join-Path $PSScriptRoot 'Test.YurunaDirectory.psm1') -Global -Force -DisableNameChecking -Verbose:$false
            }
            [void](Initialize-YurunaRuntimeDir)
        }
        $RuntimeDir = $env:YURUNA_RUNTIME_DIR
    }
    foreach ($m in @('Test.SingleInstance.psm1', 'Test.Prelude.psm1')) {
        $path = Join-Path $PSScriptRoot $m
        if (Test-Path -LiteralPath $path) { Import-Module $path -Global -Force -DisableNameChecking -Verbose:$false }
    }
    if (-not (Get-Command Assert-NoOtherRunner -ErrorAction SilentlyContinue)) { return $true }
    return (Assert-NoOtherRunner -RuntimeDir $RuntimeDir -CallerName 'Disable-TestAutomation')
}

function Test-HostRestorePreviewOnly {
<#
.SYNOPSIS
    Whether the operator asked for a preview, read from the CALLER's scope.
.DESCRIPTION
    ShouldProcess can only speak for the cmdlet object it belongs to, and that
    object knows it is previewing only when -WhatIf was BOUND to it. A per-host
    Disable script binds the switch; the local helper it calls one frame down
    does not, so the helper's cmdlet has no bound value and falls back to
    $WhatIfPreference -- resolved, at the moment ShouldProcess is asked, in
    whatever session state is current. Asked from inside this module that is the
    MODULE's copy, which is $false, and every restore then runs for real against
    a host the operator only asked to describe.

    $Cmdlet.GetVariableValue reaches the caller's own scope instead of this
    module's, which is the one place the answer is true regardless of which
    frame supplied the cmdlet.
.OUTPUTS
    [bool]
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)]$Cmdlet)
    try { return [bool]$Cmdlet.GetVariableValue('WhatIfPreference') } catch { return $false }
}

function Restore-HostAutomationSetting {
<#
.SYNOPSIS
    Apply one captured knob, recording the outcome into the caller's restored /
    skipped lists. Shared by all three per-host Disable scripts.
.DESCRIPTION
    Three cases, and keeping them distinct is the whole job:

      * not captured  -> leave alone, and say so. We cannot know what it was, and
                         a plausible default is still a change nobody asked for.
      * captured, absent -> the knob did not exist before automation, so REMOVE
                         what Enable added (-Absent). With no -Absent handler it
                         is left alone and reported, because a setting we cannot
                         prove we created is not ours to delete.
      * captured, present -> write the prior value back.
.PARAMETER Cmdlet
    The caller's $PSCmdlet, so -WhatIf and -Confirm belong to the script the
    operator actually invoked rather than to this module.
#>
    # The ShouldProcess call is deliberately the CALLER's, passed in as -Cmdlet:
    # -WhatIf must belong to the Disable script the operator ran. Declaring
    # SupportsShouldProcess here would add a second, independent gate that the
    # operator's -WhatIf does not reach.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '',
        Justification = 'ShouldProcess is invoked on the caller-supplied $PSCmdlet so -WhatIf belongs to the invoked script.')]
    [CmdletBinding()]
    param(
        $State,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Description,
        [Parameter(Mandatory)][scriptblock]$Apply,
        [scriptblock]$Absent,
        [Parameter(Mandatory)]$Cmdlet,
        # AllowEmptyCollection: both lists are empty on the FIRST call of every
        # run, and Mandatory alone rejects an empty collection -- which would
        # fail each Disable script on its first knob.
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Restored,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Skipped
    )

    $knob = Get-HostAutomationSetting -State $State -Name $Name
    if (-not $knob) { $Skipped.Add("$Description (not captured)"); return }

    # ShouldProcess stays the primary gate -- it is what narrates a preview in
    # the operator's own words. The preview probe is the veto that catches the
    # case ShouldProcess cannot see, and it costs nothing on a real run because
    # it is only consulted after ShouldProcess has already said yes.
    $preview = Test-HostRestorePreviewOnly -Cmdlet $Cmdlet

    if (-not $knob.present) {
        if ($knob.note) { $Skipped.Add("$Description (capture was unreadable; left unchanged: $($knob.note))"); return }
        if (-not $Absent) { $Skipped.Add("$Description (nothing was set before; left as it is)"); return }
        # "Absent" is the same answer a reader gives when it could not read the
        # knob, so it is only safe to act on when the reader that produced it is
        # the one this code ships with. An older capture's absent records are
        # left alone and reported: removing a value the host has held all along
        # is not reversible, and the report gives the operator the one thing
        # that is -- knowing which knob was skipped and why.
        $captureVersion = 0
        if ($State -and $State.PSObject.Properties['schemaVersion']) { $captureVersion = [int]$State.schemaVersion }
        if ($captureVersion -lt $script:HostAutomationStateSchemaVersion) {
            $Skipped.Add("$Description (recorded as absent by an older capture, which cannot tell 'was not set' from 'could not be read'; check and clear it by hand)")
            return
        }
        if ($Cmdlet.ShouldProcess($Description, 'Remove (nothing was set before automation)')) {
            # Reported through the caller's own list rather than an information
            # stream: a preference variable does not follow a call into this
            # module, so a line written here would be discarded and the veto
            # would look like a knob that simply needed nothing.
            if ($preview) { $Skipped.Add("$Description (preview only -- would be removed; nothing was changed)"); return }
            try {
                & $Absent
                $Restored.Add("$Description -> removed (was unset)")
            } catch {
                # One knob failing must not abandon the rest of the restore: a
                # half-restored host with a clear report beats an exception at
                # knob three and no report at all.
                $Skipped.Add("$Description (removal failed: $($_.Exception.Message))")
            }
        }
        return
    }

    if ($Cmdlet.ShouldProcess($Description, "Restore to '$($knob.value)'")) {
        if ($preview) { $Skipped.Add("$Description (preview only -- would be restored to '$($knob.value)'; nothing was changed)"); return }
        try {
            & $Apply $knob.value
            $Restored.Add("$Description -> $($knob.value)")
        } catch {
            $Skipped.Add("$Description (restore failed: $($_.Exception.Message))")
        }
    }
}

function Write-DisableReport {
<#
.SYNOPSIS
    The closing report every Disable script prints: what changed, what did not,
    and why.
.DESCRIPTION
    "Left as it is" is not filler. It is the part an operator needs, because a
    Disable that silently declines to touch something reads as a Disable that
    already handled it.
#>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Platform,
        # Both are legitimately empty on a host that needed no restoring.
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Restored,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Skipped
    )
    Write-Output ''
    Write-Output "=== Disable-TestAutomation ($Platform) ==="
    if ($Restored.Count -gt 0) {
        Write-Output 'Restored:'
        foreach ($r in $Restored) { Write-Output "  - $r" }
    } else {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_98dbeb0d77206daf')
    }
    if ($Skipped.Count -gt 0) {
        Write-Output ''
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_890e86089cc829e8')
        foreach ($s in $Skipped) { Write-Output "  - $s" }
    }
}

function Get-PoolStorageManualTeardown {
<#
.SYNOPSIS
    The exact commands that would tear down networkStorage on this host, with
    the real mount point substituted in.
.DESCRIPTION
    Disable never tears storage down itself -- that is a surprise on a command
    that says "disable settings". But naming the mount point turns a vague
    caveat into something an operator can paste.
.OUTPUTS
    [string[]] commands, empty when no storage is configured.
#>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$RepoRoot)

    $configPath = Get-YurunaConfigPath -ID test-config -RepoRoot $RepoRoot
    if (-not (Test-Path -LiteralPath $configPath)) { return [string[]]@() }
    try {
        if (-not (Get-Command Get-YurunaConfigContent -ErrorAction SilentlyContinue)) {
            Import-Module (Join-Path $PSScriptRoot 'Test.Config.psm1') -Global -Force -DisableNameChecking -Verbose:$false
        }
        $cfg = Get-YurunaConfigContent -ID test-config -Path $configPath
        $localPath = ''
        if ($cfg -and $cfg.networkStorage -is [System.Collections.IDictionary] -and $cfg.networkStorage.Contains('pool')) {
            $pool = $cfg.networkStorage.pool
            if ($pool -is [System.Collections.IDictionary] -and $pool.Contains('localPath')) { $localPath = "$($pool.localPath)".Trim() }
        }
        if (-not $localPath) { return [string[]]@() }
        return [string[]]@(
            "Import-Module $RepoRoot/framework/runner/modules/Test.PoolStorage.psm1",
            "Dismount-PoolStoragePoint -MountPoint '$localPath'",
            "then clear the networkStorage.* keys in config/current/test.config.yml"
        )
    } catch {
        Write-Verbose "Get-PoolStorageManualTeardown: $($_.Exception.Message)"
        return [string[]]@()
    }
}

function Write-DisableManualStep {
<#
.SYNOPSIS
    Report something Disable deliberately did NOT undo, with the exact command
    that would.
.DESCRIPTION
    The value here is precision. "Storage was left configured" sends an operator
    hunting; the Dismount command they can paste does not. Everything Disable
    declines to touch goes through this, so the closing report is complete.
#>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$What,
        [string[]]$Command = @()
    )
    Write-Output "  - $What"
    foreach ($c in $Command) { Write-Output "      $c" }
}

function Stop-YurunaServiceVMSet {
<#
.SYNOPSIS
    Stop the four extension-service VMs, reporting each into the caller's
    restored/skipped lists.
.DESCRIPTION
    Every host's Disable-TestAutomation.ps1 stops the same four service VMs
    the same way, and the roster is the part that drifts: a service added to
    the pool has to be added to three copies of this loop or it silently keeps
    running after a teardown the operator believes finished.

    A missing Stop script is reported as skipped rather than thrown. Teardown
    runs on hosts in unknown states, and a host that never provisioned one of
    these services must still be able to disable the rest.
.PARAMETER Cmdlet
    The CALLING SCRIPT's $PSCmdlet, so -WhatIf previews the stops instead of
    performing them.
.PARAMETER Restored
    List collecting what was stopped, for the closing report.
.PARAMETER Skipped
    List collecting what could not be stopped, for the same report.
#>
    # SupportsShouldProcess here would add a second, independent gate that the
    # operator's -WhatIf does not reach.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '',
        Justification = 'ShouldProcess is invoked on the caller-supplied $PSCmdlet so -WhatIf belongs to the invoked script.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'The stop is gated by the caller-supplied $PSCmdlet; a local ShouldProcess would gate it twice.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)]$Cmdlet,
        # AllowEmptyCollection: both lists are empty on the first call, and a
        # Mandatory collection parameter rejects an empty one -- which would
        # throw partway through a teardown rather than at its start.
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Restored,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Skipped
    )
    foreach ($svc in @('Cache', 'Stash', 'PoolControl', 'DownloadAgent')) {
        $relative = "operate/service/Stop-${svc}VM.ps1"
        $script   = Join-Path $RepoRoot $relative
        if (-not (Test-Path -LiteralPath $script)) { $Skipped.Add("$relative not found"); continue }
        if ($Cmdlet.ShouldProcess("$svc VM", 'Stop')) {
            & pwsh -NoProfile -File $script | Out-Host
            if ($LASTEXITCODE -eq 0) { $Restored.Add("$svc VM stopped") }
            else { $Skipped.Add("$svc VM stop failed (exit $LASTEXITCODE)") }
        }
    }
}

function Write-DisableCommonEpilogue {
<#
.SYNOPSIS
    Close the Disable report with the parts that are the same on every host:
    the vault, the service VMs, and where the capture was left.
.DESCRIPTION
    These trail every platform's own manual-step list, and being identical is
    the point -- an operator who tears down a mixed pool should not have to
    notice that one host mentioned the vault and another did not.

    Nothing here removes the vault, and that is stated plainly rather than
    offered as a switch: a flag that only silenced the line would advertise a
    removal that never happened.
.PARAMETER StateCaptured
    Whether a pre-automation capture was read. The capture note is worth
    printing only when there is one to keep.
.PARAMETER StopServices
    Whether the caller was asked to stop the service VMs. When it was not, the
    VMs are still running and the operator is told how to ask.
#>
    [CmdletBinding()]
    param(
        [bool]$StateCaptured,
        [bool]$StopServices
    )
    Write-DisableManualStep -What (Format-YurunaOperatorMessage -Key 'runner.operator_6517519a4976598d') -Command @(
        (Format-YurunaOperatorMessage -Key 'runner.operator_fc2210541a12444e'),
        (Format-YurunaOperatorMessage -Key 'runner.operator_36713d21e973242b')
    )
    if (-not $StopServices) {
        Write-DisableManualStep -What (Format-YurunaOperatorMessage -Key 'runner.operator_c194a20f14fba4b7')
    }

    $capturePath = Get-HostAutomationStatePath
    if ($StateCaptured -and (Test-Path -LiteralPath $capturePath)) {
        Write-Output ''
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_da263395d86391a6' -Arguments @{ capturePath = "$capturePath" })
    }
}

Export-ModuleMember -Function ConvertFrom-YurunaPowerSettingIndex, Read-WindowsResumeLockSetting, Get-HostAutomationStatePath, Get-HostAutomationStateSchemaVersion,
    Test-HostRestorePreviewOnly, Read-HostAutomationState, Save-HostAutomationState,
    Get-HostOSVersionStamp, Get-HostAutomationOSDrift,
    Get-LinuxPreAutomationState, Get-MacPreAutomationState, Get-WindowsPreAutomationState,
    Get-LinuxAutomationGsetting, Get-HostAutomationSetting, Assert-SafeToDisable, Write-DisableManualStep,
    Restore-HostAutomationSetting, Write-DisableReport, Get-PoolStorageManualTeardown,
    Stop-YurunaServiceVMSet, Write-DisableCommonEpilogue
