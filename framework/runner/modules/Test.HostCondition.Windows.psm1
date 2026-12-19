<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42475b3f-e79e-40ac-8114-ff6104d9b316
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test host windows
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

# See https://yuruna.link/4213a0b3-0074

Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Configuration.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Test.HostAutomationState.psm1') -Global -DisableNameChecking
# Invoke-BoundedNativeCommand bounds the powercfg reads below. Imported -Global
# and without -Force so an already-loaded copy, whose commands other modules
# hold, is reused instead of being evicted into this module's private scope.
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Common.psm1') -Global -DisableNameChecking

# The condition the last Assert-WindowsHostConditionSet refused on; see
# Get-WindowsHostConditionFailure.
$script:HostConditionFailure = $null

function Read-WindowsPowerSetting {
    <#
    .SYNOPSIS
    The AC and DC index of one setting of the current power scheme, read
    through a bounded powercfg call, or $null when it could not be read.
    .DESCRIPTION
    powercfg asks the power service, and a power service that stops answering
    held an unbounded call -- and with it the host-condition gate -- until the
    preamble watchdog ended the cycle. Bounded, a read that times out, cannot
    start or exits non-zero is "could not be read", which both callers already
    treat as a reason to refuse rather than as a safe value.
    .OUTPUTS
    [pscustomobject] Ac and Dc ([Nullable[long]] each), or $null.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Subgroup,
        [Parameter(Mandatory)][string]$Setting,
        [ValidateRange(1, 300)][int]$TimeoutSeconds = 15
    )
    $read = Invoke-BoundedNativeCommand -FilePath 'powercfg' -ArgumentList @('/query', 'SCHEME_CURRENT', $Subgroup, $Setting) -TimeoutSeconds $TimeoutSeconds
    if ($read.TimedOut -or -not $read.Started -or $read.ExitCode -ne 0) { return $null }
    $output = @("$($read.StdOut)" -split '\r?\n')
    return [pscustomobject]@{
        Ac = ConvertFrom-YurunaPowerSettingIndex -Output $output -Scheme AC
        Dc = ConvertFrom-YurunaPowerSettingIndex -Output $output -Scheme DC
    }
}

function Write-WindowsPowerSetting {
    <#
    .SYNOPSIS
    Apply one powercfg change through a bounded call; $true when powercfg
    answered and accepted it.
    .DESCRIPTION
    The power service that answers Read-WindowsPowerSetting takes the writes
    too, and one that stops answering would hold the setup run on an unbounded
    call, as it would the gate. A write that times out, cannot start or
    exits non-zero is "not written", which the caller counts as a condition
    the run could not put in place rather than as a change made.
    .PARAMETER ArgumentList
    The powercfg arguments, e.g. @('/change', 'monitor-timeout-ac', '0').
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string[]]$ArgumentList,
        [ValidateRange(1, 300)][int]$TimeoutSeconds = 15
    )
    $write = Invoke-BoundedNativeCommand -FilePath 'powercfg' -ArgumentList $ArgumentList -TimeoutSeconds $TimeoutSeconds
    return (-not $write.TimedOut -and [bool]$write.Started -and $write.ExitCode -eq 0)
}

function Read-WindowsHyperVFeatureState {
    <#
    .SYNOPSIS
    The State DISM reports for Microsoft-Hyper-V-All, read through a bounded
    call, or 'Unknown' when it could not be read.
    .DESCRIPTION
    dism asks the servicing stack, which can stay busy far longer than a setup
    run should wait, and an unbounded call would hold the run with it. A read
    that times out, cannot start or exits non-zero is 'Unknown', which the
    caller reports with the advice it gives for any state other than Enabled.
    The cap matches the driver's own feature-state read (Get-HyperVFeatureState).
    The whole value after 'State :' is kept, as that read does, so a feature
    waiting on a reboot reads 'Enable Pending', not 'Enable'.
    .PARAMETER DismPath
    Full path of dism.exe.
    .OUTPUTS
    [string] DISM's whole State value, or 'Unknown'.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$DismPath,
        [ValidateRange(1, 600)][int]$TimeoutSeconds = 120
    )
    $read = Invoke-BoundedNativeCommand -FilePath $DismPath -ArgumentList @('/English', '/Online', '/Get-FeatureInfo', '/FeatureName:Microsoft-Hyper-V-All') -TimeoutSeconds $TimeoutSeconds
    if ($read.TimedOut -or -not $read.Started -or $read.ExitCode -ne 0) { return 'Unknown' }
    foreach ($line in @("$($read.StdOut)" -split '\r?\n')) {
        if ($line -match '^\s*State\s*:\s*(?<value>.+?)\s*$') { return $Matches['value'] }
    }
    return 'Unknown'
}

function Test-YurunaUsbmmiddDevice {
    <#
    .SYNOPSIS
    True when a Get-PnpDevice object is an Amyuni usbmmidd virtual monitor.
    .DESCRIPTION
    The single source of truth for recognizing the usbmmidd indirect-display
    device across the install/converge and teardown census paths. The device
    surfaces under two independent identifiers depending on whether the adapter
    node or the child monitor node is being enumerated -- a FriendlyName of
    'USB Mobile Monitor ...' and an InstanceId containing 'USBMMIDD' -- so the
    canonical predicate matches either. Keeping every census site on this one
    function stops the two forms from drifting apart: if a caller checked only
    one identifier, a present-but-unhealthy monitor could go unrecognized and
    the convergence loop would stack a duplicate every cycle. Operates on the
    Get-PnpDevice shape (FriendlyName / InstanceId); the display-clone path
    keys off the DISPLAY_DEVICE DeviceString instead and is intentionally
    separate.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] $Device)

    return ("$($Device.FriendlyName)" -like '*USB Mobile Monitor*') -or
           ("$($Device.InstanceId)"  -like '*USBMMIDD*')
}

function Test-YurunaVirtualDisplayEnabled {
    <#
    .SYNOPSIS
    True when the opt-in virtual display is requested via YURUNA_VIRTUAL_DISPLAY
    (truthy = true/1/yes/on, case-insensitive); $false otherwise.
    .DESCRIPTION
    Resolves the flag with the precedence the OS itself uses when it builds a
    process environment block: the live process variable wins, and only when it
    is unset/empty do we consult the persisted User then Machine registry
    scopes. The registry fallback exists because
    [Environment]::SetEnvironmentVariable with a User/Machine target writes the
    registry and broadcasts WM_SETTINGCHANGE but does NOT update the current
    process -- nor any child it spawns, since children inherit the parent's
    block. Without the fallback a runner launched from the same shell that just
    persisted the Machine var would never see it (and 'dir env:' would not show
    it either), so the virtual display would silently stay detached. An explicit
    process-level value still wins (truthy OR falsey), so a one-off
    $env:YURUNA_VIRTUAL_DISPLAY = 'false' overrides a persisted opt-in for that
    shell. Only the process variable is consulted off Windows -- the User and
    Machine targets are Windows registry scopes. See docs/host-hyperv.md.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    $truthy = @('true', '1', 'yes', 'on')

    $value = "$($env:YURUNA_VIRTUAL_DISPLAY)".Trim()
    if (-not $value -and $IsWindows) {
        foreach ($scope in @('User', 'Machine')) {
            $persisted = "$([Environment]::GetEnvironmentVariable('YURUNA_VIRTUAL_DISPLAY', $scope))".Trim()
            if ($persisted) { $value = $persisted; break }
        }
    }

    return $value.ToLowerInvariant() -in $truthy
}

function Get-YurunaVirtualDisplayToolkitLayout {
    <#
    .SYNOPSIS
        Resolve the shared virtual display toolkit and optional log paths.
    .DESCRIPTION
        usbmmidd has 32-bit and 64-bit installers. ARM64 Windows runs the x64
        one under emulation, so only true x86 uses the 32-bit installer.
        ProgramData holds this host-level driver across users and repo clones.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([switch]$LogFiles)
    $name = if ($env:PROCESSOR_ARCHITECTURE -eq 'x86') { 'deviceinstaller.exe' } else { 'deviceinstaller64.exe' }
    $cache = Join-Path $env:ProgramData 'Yuruna'
    $tool = Join-Path $cache 'usbmmidd_v2'
    $layout = @{ InstallerExe = $name; CacheRoot = $cache; ZipPath = (Join-Path $cache 'usbmmidd_v2.zip'); ToolDir = $tool; Installer = (Join-Path $tool $name) }
    if ($LogFiles) {
        if (-not (Get-Command Initialize-YurunaLogDir -ErrorAction SilentlyContinue)) {
            Import-Module (Join-Path $PSScriptRoot 'Test.YurunaDirectory.psm1') -ErrorAction Stop -Verbose:$false
        }
        $debug = Join-Path (Initialize-YurunaLogDir) 'VirtualDisplay'
        New-Item -ItemType Directory -Force -Path $debug | Out-Null
        $layout.LogPath = Join-Path $debug 'usbmmidd.log'
    }
    return $layout
}

function Get-YurunaUsbmmiddMonitorCount {
    <#
    .SYNOPSIS
        Count present vendor monitors, optionally requiring healthy status.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([switch]$Healthy)
    return @(Get-PnpDevice -PresentOnly -Class Monitor -ErrorAction SilentlyContinue |
        Where-Object { (Test-YurunaUsbmmiddDevice $_) -and (-not $Healthy -or $_.Status -eq 'OK') }).Count
}

function Install-YurunaVirtualDisplay {
    <#
    .SYNOPSIS
    Ensure a virtual display is attached to this Hyper-V host so DWM keeps
    painting the synthetic GPU regardless of whether a physical monitor is
    connected (otherwise Get-HyperVScreenshot returns all-black images and OCR
    silently times out). Opt-in: gated on YURUNA_VIRTUAL_DISPLAY (see below).
    .DESCRIPTION
    Downloads the Amyuni usbmmidd_v2 indirect-display driver to a pinned,
    checksum-verified, machine-wide cache under ProgramData, stages the
    signed driver when its devnode is absent, and converges on exactly ONE
    virtual display (resetting via enableidd 0 then 1 whenever the count or
    health is not already exactly-one-healthy, so stale/duplicate monitors
    left by a mid-cycle KVM switch can't accumulate). It then mirrors that
    display onto the physical monitor (clone topology, not extend), makes the
    VIRTUAL display the primary so the captured surface survives the physical
    monitor being removed (the clone keeps the operator's physical monitor
    showing the same image while attached), and forces the clone source to
    >=1920x1080 so screen-capture/OCR keeps working when the physical monitor
    leaves -- see Set-YurunaDisplayCloneAndResolution.
    Opt-in via the YURUNA_VIRTUAL_DISPLAY environment variable: this entire
    routine is a no-op unless that variable is set to a truthy value
    (true/1/yes/on, case-insensitive). When it is unset/false NO virtual
    display is attached and the host's monitor topology, resolution, and
    scaling are left completely untouched. When enabled it is otherwise
    unconditional -- the virtual display is the stable surface the VMs render
    through and stays attached whether or not a physical monitor comes and
    goes (a KVM switch flipping inputs mid-cycle, an unplugged monitor, a
    closed lid), so it runs even when a real monitor is currently present.
    Idempotent: when exactly one healthy virtual display is already attached
    it is left in place (clone/resolution are re-asserted but the display
    itself does not flicker).
    Returns a status string: 'AlreadyActive', 'Activated', 'Failed',
    'Disabled' (YURUNA_VIRTUAL_DISPLAY not set), 'Skipped' (ShouldProcess
    declined / -WhatIf), or 'Unsupported' (non-Windows).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param()

    if (-not $IsWindows) { return 'Unsupported' }

    # See https://yuruna.link/4213a0b3-0075
    if (-not (Test-YurunaVirtualDisplayEnabled)) {
        return 'Disabled'
    }

    $layout = Get-YurunaVirtualDisplayToolkitLayout -LogFiles
    $installerExe = $layout.InstallerExe

    # Pinned source + SHA-256. The checksum gate fails closed: a mismatch
    # (vendor re-rolled the zip, truncated download, MITM) refuses to install
    # rather than running an unverified binary.
    $url            = 'https://www.amyuni.com/downloads/usbmmidd_v2.zip'
    $expectedSha256 = '629B51E9944762BAE73948171C65D09A79595CF4C771A82EBC003FBBA5B24F51'

    $cacheRoot = $layout.CacheRoot
    $zipPath = $layout.ZipPath
    $toolDir = $layout.ToolDir
    $installer = $layout.Installer

    $logPath = $layout.LogPath

    # --- REGION: Cache + verify the toolkit (download only when missing)
    if (-not (Test-Path -LiteralPath $installer)) {
        if (-not $PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_915047f1e0b07833'), 'Download + verify')) {
            return 'Skipped'
        }
        if (-not (Test-Path -LiteralPath $cacheRoot)) { New-Item -ItemType Directory -Force -Path $cacheRoot | Out-Null }

        # Shared transient-fetch retry policy (squid 502/503, TLS blips). No
        # -Force on the import: that would evict an already-global copy and
        # break Module\Foo qualified calls elsewhere.
        $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
        if (-not (Get-Command Invoke-WithYurunaRetry -ErrorAction SilentlyContinue)) {
            Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.Retry.psm1') -ErrorAction SilentlyContinue -Verbose:$false
        }

        $downloaded = $false
        if (Get-Command Invoke-WithYurunaRetry -ErrorAction SilentlyContinue) {
            # GetNewClosure so $url/$zipPath survive when the retry helper
            # invokes the script block inside its own module scope -- a bare
            # script block would resolve them to $null there.
            $fetch = { Invoke-WebRequest -Uri $url -OutFile $zipPath -UseBasicParsing -TimeoutSec 120 }.GetNewClosure()
            $downloaded = (Invoke-WithYurunaRetry -Label (Format-YurunaOperatorMessage -Key 'runner.operator_b2a8299782dbc6dc') -LogPath $logPath -ScriptBlock $fetch).Success
        } else {
            try { Invoke-WebRequest -Uri $url -OutFile $zipPath -UseBasicParsing -TimeoutSec 120; $downloaded = $true }
            catch { Add-Content -LiteralPath $logPath -Value "download failed: $($_.Exception.Message)" }
        }
        if (-not $downloaded -or -not (Test-Path -LiteralPath $zipPath)) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_cf060e49de0efc39' -Arguments @{ logPath = "$logPath" })
            return 'Failed'
        }

        $actual = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash
        if ($actual -ne $expectedSha256) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_64b97c6a547f8524' -Arguments @{ expectedSha256 = "$expectedSha256"; actual = "$actual" })
            Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
            return 'Failed'
        }

        if (Test-Path -LiteralPath $toolDir) { Remove-Item -LiteralPath $toolDir -Recurse -Force -ErrorAction SilentlyContinue }
        Expand-Archive -LiteralPath $zipPath -DestinationPath $cacheRoot -Force
    }
    if (-not (Test-Path -LiteralPath $installer)) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_6748461c0d115c17' -Arguments @{ installer = "$installer" })
        return 'Failed'
    }
    $infName = (Get-ChildItem -LiteralPath $toolDir -Filter '*.inf' -ErrorAction SilentlyContinue | Select-Object -First 1).Name
    if (-not $infName) { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_608d47bb8a05be12' -Arguments @{ toolDir = "$toolDir" }); return 'Failed' }

    # --- REGION: usbmmidd monitor census
    # The vendor's enableidd is additive (up to 4 monitors), so a COUNT is the
    # source of truth, not a boolean "is one active?". A mid-cycle KVM switch
    # can leave a usbmmidd monitor PRESENT but not 'OK'; an "is one OK?" gate
    # then misfires and enableidd 1 stacks another monitor every cycle.
    # Converging on the count (the "Converge to exactly ONE healthy virtual display" region) collapses any leftover / duplicate /
    # unhealthy state back to exactly one.
    $healthyCount = { Get-YurunaUsbmmiddMonitorCount -Healthy }
    $presentCount = { Get-YurunaUsbmmiddMonitorCount }

    # --- REGION: Stage the signed driver only when its devnode is absent
    # `install` creates a fresh root devnode on every call; gating on devnode
    # presence keeps re-runs (e.g. after a reboot dropped only the active
    # monitor) from piling up duplicate adapters.
    $devPresent = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue |
        Where-Object { Test-YurunaUsbmmiddDevice $_ }).Count -gt 0
    if (-not $devPresent) {
        if ($PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_4d22e058a1a4a01c'), (Format-YurunaOperatorMessage -Key 'runner.operator_e368b715ba81e0c6'))) {
            Push-Location -LiteralPath $toolDir
            try {
                $out = & ".\$installerExe" install $infName usbmmidd 2>&1
                Add-Content -LiteralPath $logPath -Value "== install ==`n$($out | Out-String)"
            } finally { Pop-Location }
        } else { return 'Skipped' }
    }

    # --- REGION: Converge to exactly ONE healthy virtual display
    # Leave a lone healthy monitor in place (no per-cycle flicker). For any
    # other state -- zero, several stacked, or one present-but-unhealthy --
    # reset deterministically: enableidd 0 disables ALL usbmmidd monitors,
    # then enableidd 1 brings up a single fresh one. The reset is independent
    # of the health detection, so it cannot keep stacking the way a boolean
    # "is one OK?" gate would when a monitor is present but not 'OK'.
    $alreadyOne = (((& $healthyCount) -eq 1) -and ((& $presentCount) -eq 1))
    if ($alreadyOne) {
        $status = 'AlreadyActive'
    } else {
        if ($PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_cf99c5c769abe3b5'), (Format-YurunaOperatorMessage -Key 'runner.operator_d6b22af149a28e6c'))) {
            Push-Location -LiteralPath $toolDir
            try {
                $out = & ".\$installerExe" enableidd 0 2>&1
                Add-Content -LiteralPath $logPath -Value "== enableidd 0 (reset) ==`n$($out | Out-String)"
                Start-Sleep -Milliseconds 750
                $out = & ".\$installerExe" enableidd 1 2>&1
                Add-Content -LiteralPath $logPath -Value "== enableidd 1 ==`n$($out | Out-String)"
            } finally { Pop-Location }
        } else { return 'Skipped' }
        $status = 'Activated'
    }

    # --- REGION: Confirm the VIRTUAL display specifically is live
    # Confirm via the usbmmidd-specific signal only -- never a generic "any
    # monitor" count. With a physical monitor still attached, a generic count
    # would report success even if the virtual display never activated --
    # defeating the point, since capture must keep working once the physical
    # monitor leaves. The PnP devnode can lag the enableidd return, so poll on
    # a wall-clock deadline (not an iteration counter) before giving up.
    $deadlineUtc = [DateTime]::UtcNow.AddSeconds(20)
    $live = $false
    do {
        if ((& $healthyCount) -ge 1) { $live = $true; break }
        Start-Sleep -Milliseconds 1000
    } while ([DateTime]::UtcNow -lt $deadlineUtc)
    if (-not $live) { return 'Failed' }

    # --- REGION: Mirror the main monitor, pin the virtual as primary, enforce
    # See https://yuruna.link/4213a0b3-0076
    try { $null = Set-YurunaDisplayCloneAndResolution -LogPath $logPath }
    catch { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_c9ff158c02757ab8' -Arguments @{ message = "$($_.Exception.Message)" }) }

    return $status
}

function Set-YurunaDisplayCloneAndResolution {
    <#
    .SYNOPSIS
    Put the physical and virtual displays into clone (duplicate) topology,
    make the VIRTUAL display the primary so the OCR capture surface survives the
    physical monitor being removed, and hold both at 1920x1080 so the duplicate
    keeps the operator's physical monitor mirroring that same OCR-sized image
    instead of a blank or extended desktop.
    .DESCRIPTION
    The runner reads the guest console off the host's primary display surface.
    When the PHYSICAL monitor is the primary and its cable is unplugged (a real
    display hot-removal, unlike a KVM switch that keeps the port's hot-plug line
    alive), the desktop loses its primary surface and the guest-console capture
    freezes -- the symptom is an OCR step that times out on a stale frame while
    the guest itself ran fine. Making the always-present usbmmidd virtual display
    the primary means removing the physical monitor only drops a secondary
    display, so the surface the runner captures never disappears; because the two
    are cloned, the operator still sees everything on the physical monitor while
    it is attached.

    A clone binds only when every display shares one identical mode; usbmmidd's
    native mode is 1920x1080, so the virtual display is held at 1920x1080 and set
    as the primary at desktop origin (0,0), and the physical monitor is normalized
    to that same 1920x1080 mode -- batched with CDS_NORESET and committed in one
    ChangeDisplaySettingsEx apply -- which is what lets the clone bind instead of
    silently falling back to an extended desktop (the symptom: host windows like
    Display Settings strand on a separate desktop region). Clone topology is then
    applied with SetDisplayConfig(SDC_APPLY|SDC_TOPOLOGY_CLONE); when the persisted
    topology database has no clone entry that call returns non-zero, so it falls
    back to DisplaySwitch.exe /clone (which rebuilds the entry and needs the
    interactive desktop session the runner already owns). The result is verified
    by re-reading every active display's position: any display still off (0,0)
    means Windows kept the desktop extended, which is surfaced as a warning.
    When the host has a single display (headless virtual-only, or physical-only)
    there is nothing to clone, so only the OCR resolution floor is held. The
    virtual display itself is pinned to 1920x1080 first (it powers up at a low
    1024x768 default that is too small for OCR and that the clone path would not
    otherwise resize while extended), so the capture surface is always at the
    floor whether or not a physical monitor is attached. The duplicate is
    enforced UNCONDITIONALLY when both a physical and a virtual display are
    present: a physical monitor running above 1920x1080 is downscaled to
    1920x1080 so the clone can bind (the cost of an always-duplicated surface),
    not left extended. The only fallback to extend is an exotic physical panel
    that advertises no 1920x1080 mode at all; the virtual display stays primary
    even then so the capture surface is still independent of the physical.
    Already-converged state (duplicated at 1920x1080, virtual primary) is detected
    and left untouched, so it does not flicker per cycle. Display SCALING on the
    primary is forced to 100% live via the CCD per-monitor DPI device-info call
    (the only way to apply it without a sign-out; the registry knobs in
    Set-WindowsHostConditionSet are the persisted backstop). Finally, every
    top-level app window whose center sits off the primary monitor is pulled back
    onto it, so windows can't strand on an extended (invisible) desktop region.
    Idempotent; safe to call every cycle.
    Returns $true when topology, primary, resolution, or scale changed.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param([string]$LogPath)

    if (-not $IsWindows) { return $false }

    # Add-Type once per session (guarded). C# interop mirrors the PrintWindow
    # helper in framework/host/windows.hyper-v/modules/Yuruna.Host.psm1 -- the repo idiom
    # for Win32 calls PowerShell has no cmdlet for.
    if (-not ([System.Management.Automation.PSTypeName]'Yuruna.DisplayConfig').Type) {
        try {
            Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace Yuruna {
  public static class DisplayConfig {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DEVMODE {
      [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
      public ushort dmSpecVersion;
      public ushort dmDriverVersion;
      public ushort dmSize;
      public ushort dmDriverExtra;
      public uint   dmFields;
      public int    dmPositionX;
      public int    dmPositionY;
      public uint   dmDisplayOrientation;
      public uint   dmDisplayFixedOutput;
      public short  dmColor;
      public short  dmDuplex;
      public short  dmYResolution;
      public short  dmTTOption;
      public short  dmCollate;
      [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
      public ushort dmLogPixels;
      public uint   dmBitsPerPel;
      public uint   dmPelsWidth;
      public uint   dmPelsHeight;
      public uint   dmDisplayFlags;
      public uint   dmDisplayFrequency;
      public uint   dmICMMethod;
      public uint   dmICMIntent;
      public uint   dmMediaType;
      public uint   dmDitherType;
      public uint   dmReserved1;
      public uint   dmReserved2;
      public uint   dmPanningWidth;
      public uint   dmPanningHeight;
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DISPLAY_DEVICE {
      public int cb;
      [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]  public string DeviceName;
      [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceString;
      public uint StateFlags;
      [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceID;
      [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceKey;
    }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern bool EnumDisplayDevices(string lpDevice, uint iDevNum, ref DISPLAY_DEVICE lpDisplayDevice, uint dwFlags);
    [DllImport("user32.dll")]
    public static extern int SetDisplayConfig(uint numPathArrayElements, IntPtr pathArray, uint numModeInfoArrayElements, IntPtr modeInfoArray, uint flags);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern bool EnumDisplaySettings(string deviceName, int modeNum, ref DEVMODE devMode);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int ChangeDisplaySettingsEx(string deviceName, ref DEVMODE devMode, IntPtr hwnd, uint flags, IntPtr lParam);
    // Null-DEVMODE overload: commits a batch of per-device changes staged
    // with CDS_NORESET. Same native export, distinct managed signature so
    // the layout (primary + positions) applies atomically in one shot.
    [DllImport("user32.dll", EntryPoint = "ChangeDisplaySettingsExW", CharSet = CharSet.Unicode)]
    public static extern int ChangeDisplaySettingsExApply(string deviceName, IntPtr devMode, IntPtr hwnd, uint flags, IntPtr lParam);
    [DllImport("user32.dll")]
    public static extern uint GetDpiForSystem();

    // --- REGION: Window-repositioning sweep
    // Moves any top-level app window whose center sits off the PRIMARY
    // monitor's work area back inside it, so windows can't strand on an
    // extended (invisible) virtual display. Center-based so a window that is
    // merely hanging slightly off-edge is left alone; only windows that
    // genuinely live on the other monitor are pulled in.
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsZoomed(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr hWnd, uint uCmd);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongW")] public static extern int GetWindowLong(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll")] public static extern int GetWindowTextLength(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr hWnd, System.Text.StringBuilder lpClassName, int nMaxCount);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
    [DllImport("user32.dll", SetLastError = true)] public static extern bool SystemParametersInfo(uint uiAction, uint uiParam, out RECT pvParam, uint fWinIni);

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int left; public int top; public int right; public int bottom; }

    public static int ConstrainWindowsToPrimary() {
      const uint SPI_GETWORKAREA = 0x0030;
      const int  GWL_EXSTYLE     = -20;
      const int  GW_OWNER        = 4;
      const int  WS_EX_TOOLWINDOW = 0x00000080;
      const int  WS_EX_APPWINDOW  = 0x00040000;
      const uint SWP_NOSIZE = 0x0001, SWP_NOZORDER = 0x0004, SWP_NOACTIVATE = 0x0010;
      RECT wa;
      if (!SystemParametersInfo(SPI_GETWORKAREA, 0, out wa, 0)) return -1;
      int waw = wa.right - wa.left, wah = wa.bottom - wa.top;
      if (waw <= 0 || wah <= 0) return -1;
      int moved = 0;
      EnumWindows((hWnd, lp) => {
        if (!IsWindowVisible(hWnd) || IsIconic(hWnd) || IsZoomed(hWnd)) return true;
        int ex = GetWindowLong(hWnd, GWL_EXSTYLE);
        if ((ex & WS_EX_TOOLWINDOW) != 0) return true;
        IntPtr owner = GetWindow(hWnd, GW_OWNER);
        if (owner != IntPtr.Zero && (ex & WS_EX_APPWINDOW) == 0) return true;
        if (GetWindowTextLength(hWnd) == 0) return true;
        // Skip the shell surfaces (desktop, taskbar) -- never reposition those.
        var cls = new System.Text.StringBuilder(64);
        GetClassName(hWnd, cls, cls.Capacity);
        string c = cls.ToString();
        if (c == "Progman" || c == "WorkerW" || c == "Shell_TrayWnd" || c == "Shell_SecondaryTrayWnd") return true;
        RECT r;
        if (!GetWindowRect(hWnd, out r)) return true;
        int w = r.right - r.left, h = r.bottom - r.top;
        if (w <= 0 || h <= 0) return true;
        int cx = r.left + w / 2, cy = r.top + h / 2;
        bool centerInside = (cx >= wa.left && cx < wa.right && cy >= wa.top && cy < wa.bottom);
        if (centerInside) return true;
        int newX = (w > waw) ? wa.left : Math.Max(wa.left, Math.Min(r.left, wa.right - w));
        int newY = (h > wah) ? wa.top  : Math.Max(wa.top,  Math.Min(r.top,  wa.bottom - h));
        if (newX != r.left || newY != r.top) {
          if (SetWindowPos(hWnd, IntPtr.Zero, newX, newY, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE)) moved++;
        }
        return true;
      }, IntPtr.Zero);
      return moved;
    }

    // --- REGION: Live per-monitor DPI scale
    // Undocumented CCD device-info, stable since Windows 10 1607; the only way
    // to set 100% without sign-out. The minimum scale Windows offers is always
    // 100%, so setting the relative scale to its minimum is exactly 100% -- no
    // DPI table needed.
    [StructLayout(LayoutKind.Sequential)]
    public struct LUID { public uint LowPart; public int HighPart; }
    [StructLayout(LayoutKind.Sequential)]
    public struct DISPLAYCONFIG_RATIONAL { public uint Numerator; public uint Denominator; }
    [StructLayout(LayoutKind.Sequential)]
    public struct DISPLAYCONFIG_PATH_SOURCE_INFO { public LUID adapterId; public uint id; public uint modeInfoIdx; public uint statusFlags; }
    [StructLayout(LayoutKind.Sequential)]
    public struct DISPLAYCONFIG_PATH_TARGET_INFO {
      public LUID adapterId; public uint id; public uint modeInfoIdx;
      public uint outputTechnology; public uint rotation; public uint scaling;
      public DISPLAYCONFIG_RATIONAL refreshRate; public uint scanLineOrdering;
      public int targetAvailable; public uint statusFlags;
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct DISPLAYCONFIG_PATH_INFO { public DISPLAYCONFIG_PATH_SOURCE_INFO sourceInfo; public DISPLAYCONFIG_PATH_TARGET_INFO targetInfo; public uint flags; }
    [StructLayout(LayoutKind.Sequential)]
    public struct DISPLAYCONFIG_MODE_INFO_BLOB { [MarshalAs(UnmanagedType.ByValArray, SizeConst = 64)] public byte[] data; }
    [StructLayout(LayoutKind.Sequential)]
    public struct DISPLAYCONFIG_DEVICE_INFO_HEADER { public int type; public uint size; public LUID adapterId; public uint id; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DISPLAYCONFIG_SOURCE_DEVICE_NAME { public DISPLAYCONFIG_DEVICE_INFO_HEADER header; [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string viewGdiDeviceName; }
    [StructLayout(LayoutKind.Sequential)]
    public struct DISPLAYCONFIG_SOURCE_DPI_SCALE_GET { public DISPLAYCONFIG_DEVICE_INFO_HEADER header; public int minScaleRel; public int curScaleRel; public int maxScaleRel; }
    [StructLayout(LayoutKind.Sequential)]
    public struct DISPLAYCONFIG_SOURCE_DPI_SCALE_SET { public DISPLAYCONFIG_DEVICE_INFO_HEADER header; public int scaleRel; }

    [DllImport("user32.dll")] public static extern int GetDisplayConfigBufferSizes(uint flags, out uint numPathArrayElements, out uint numModeInfoArrayElements);
    [DllImport("user32.dll")] public static extern int QueryDisplayConfig(uint flags, ref uint numPathArrayElements, [Out] DISPLAYCONFIG_PATH_INFO[] pathInfoArray, ref uint numModeInfoArrayElements, [Out] DISPLAYCONFIG_MODE_INFO_BLOB[] modeInfoArray, IntPtr currentTopologyId);
    [DllImport("user32.dll")] public static extern int DisplayConfigGetDeviceInfo(ref DISPLAYCONFIG_SOURCE_DEVICE_NAME requestPacket);
    [DllImport("user32.dll")] public static extern int DisplayConfigGetDeviceInfo(ref DISPLAYCONFIG_SOURCE_DPI_SCALE_GET requestPacket);
    [DllImport("user32.dll")] public static extern int DisplayConfigSetDeviceInfo(ref DISPLAYCONFIG_SOURCE_DPI_SCALE_SET setPacket);

    // Returns: 1 set to 100%, 0 already 100%, -1 device not in active paths,
    // -2 a CCD call failed.
    public static int SetSourceDpiTo100(string gdiDeviceName) {
      const uint QDC_ONLY_ACTIVE_PATHS = 0x00000002;
      const int  GET_SOURCE_NAME = 1, GET_DPI_SCALE = -3, SET_DPI_SCALE = -4;
      uint numPath, numMode;
      if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, out numPath, out numMode) != 0) return -2;
      var paths = new DISPLAYCONFIG_PATH_INFO[numPath];
      var modes = new DISPLAYCONFIG_MODE_INFO_BLOB[numMode];
      if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, ref numPath, paths, ref numMode, modes, IntPtr.Zero) != 0) return -2;
      for (uint i = 0; i < numPath; i++) {
        var src = paths[i].sourceInfo;
        var sn = new DISPLAYCONFIG_SOURCE_DEVICE_NAME();
        sn.header.type = GET_SOURCE_NAME;
        sn.header.size = (uint)Marshal.SizeOf(typeof(DISPLAYCONFIG_SOURCE_DEVICE_NAME));
        sn.header.adapterId = src.adapterId; sn.header.id = src.id;
        if (DisplayConfigGetDeviceInfo(ref sn) != 0) continue;
        if (!string.Equals(sn.viewGdiDeviceName, gdiDeviceName, StringComparison.OrdinalIgnoreCase)) continue;
        var g = new DISPLAYCONFIG_SOURCE_DPI_SCALE_GET();
        g.header.type = GET_DPI_SCALE;
        g.header.size = (uint)Marshal.SizeOf(typeof(DISPLAYCONFIG_SOURCE_DPI_SCALE_GET));
        g.header.adapterId = src.adapterId; g.header.id = src.id;
        if (DisplayConfigGetDeviceInfo(ref g) != 0) return -2;
        if (g.curScaleRel == g.minScaleRel) return 0; // already 100%
        var s = new DISPLAYCONFIG_SOURCE_DPI_SCALE_SET();
        s.header.type = SET_DPI_SCALE;
        s.header.size = (uint)Marshal.SizeOf(typeof(DISPLAYCONFIG_SOURCE_DPI_SCALE_SET));
        s.header.adapterId = src.adapterId; s.header.id = src.id;
        s.scaleRel = g.minScaleRel; // minimum relative == 100%
        if (DisplayConfigSetDeviceInfo(ref s) != 0) return -2;
        return 1;
      }
      return -1;
    }
  }
}
'@
        } catch {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_a06ef8a5a1d5ed3c' -Arguments @{ message = "$($_.Exception.Message)" })
            return $false
        }
    }

    $changed = $false

    # --- REGION: Win32 display flags (PowerShell-side constants)
    $ENUM_CURRENT_SETTINGS              = -1
    $DM_POSITION                        = 0x00000020
    $DM_PELSWIDTH                       = 0x00080000
    $DM_PELSHEIGHT                      = 0x00100000
    $CDS_UPDATEREGISTRY                 = 0x00000001
    $CDS_SET_PRIMARY                    = 0x00000010
    $CDS_NORESET                        = 0x10000000
    $DISPLAY_DEVICE_ATTACHED_TO_DESKTOP = 0x00000001
    $DISPLAY_DEVICE_PRIMARY             = 0x00000004
    $SDC_APPLY                          = 0x00000080
    $SDC_TOPOLOGY_CLONE                 = 0x00000002

    # Enumerate every display ATTACHED_TO_DESKTOP, tagging the usbmmidd virtual
    # monitor (by adapter OR child-monitor DeviceString) and reading its current
    # mode and desktop position. Position is the clone/extend tell: in clone
    # topology every active display shares one source at (0,0); a non-(0,0)
    # position means Windows kept the desktop extended.
    $enumActive = {
        $d = New-Object 'Yuruna.DisplayConfig+DISPLAY_DEVICE'
        $d.cb = [int][System.Runtime.InteropServices.Marshal]::SizeOf($d)
        $idx = 0
        while ([Yuruna.DisplayConfig]::EnumDisplayDevices($null, $idx, [ref]$d, 0)) {
            if (($d.StateFlags -band $DISPLAY_DEVICE_ATTACHED_TO_DESKTOP) -ne 0) {
                $nm         = $d.DeviceName
                $adapterStr = $d.DeviceString
                $mon = New-Object 'Yuruna.DisplayConfig+DISPLAY_DEVICE'
                $mon.cb = [int][System.Runtime.InteropServices.Marshal]::SizeOf($mon)
                $monStr = ''
                if ([Yuruna.DisplayConfig]::EnumDisplayDevices($nm, 0, [ref]$mon, 0)) { $monStr = $mon.DeviceString }
                $md = New-Object 'Yuruna.DisplayConfig+DEVMODE'
                $md.dmSize = [uint16][System.Runtime.InteropServices.Marshal]::SizeOf($md)
                $hasMode = [bool][Yuruna.DisplayConfig]::EnumDisplaySettings($nm, $ENUM_CURRENT_SETTINGS, [ref]$md)
                [pscustomobject]@{
                    Name      = $nm
                    IsPrimary = (($d.StateFlags -band $DISPLAY_DEVICE_PRIMARY) -ne 0)
                    IsVirtual = (($adapterStr -like '*USB Mobile Monitor*') -or ($monStr -like '*USB Mobile Monitor*'))
                    HasMode   = $hasMode
                    Width     = [int]$md.dmPelsWidth
                    Height    = [int]$md.dmPelsHeight
                    PosX      = [int]$md.dmPositionX
                    PosY      = [int]$md.dmPositionY
                }
            }
            $idx++
            $d = New-Object 'Yuruna.DisplayConfig+DISPLAY_DEVICE'
            $d.cb = [int][System.Runtime.InteropServices.Marshal]::SizeOf($d)
        }
    }

    # Pick a 1920x1080-preferring mode the device supports: exact 1920x1080 when
    # available (usbmmidd's native mode and the OCR floor), else the smallest
    # mode that still clears the floor. $null when the panel cannot reach
    # 1920x1080 (e.g. a 1366x768 laptop) -- then no common clone mode exists
    # with the 1920x1080 virtual display. Returns @{ W; H } or $null.
    $pickFloorMode = {
        param($deviceName)
        $cands = [System.Collections.Generic.List[object]]::new()
        $j = 0
        while ($true) {
            $pm = New-Object 'Yuruna.DisplayConfig+DEVMODE'
            $pm.dmSize = [uint16][System.Runtime.InteropServices.Marshal]::SizeOf($pm)
            if (-not [Yuruna.DisplayConfig]::EnumDisplaySettings($deviceName, $j, [ref]$pm)) { break }
            if ($pm.dmPelsWidth -ge 1920 -and $pm.dmPelsHeight -ge 1080) {
                $cands.Add([pscustomobject]@{ W = [int]$pm.dmPelsWidth; H = [int]$pm.dmPelsHeight })
            }
            $j++
        }
        if ($cands.Count -eq 0) { return $null }
        $exact = @($cands | Where-Object { $_.W -eq 1920 -and $_.H -eq 1080 })
        if ($exact.Count -gt 0) { return $exact[0] }
        return ($cands | Sort-Object { $_.W * $_.H } | Select-Object -First 1)
    }

    # Stage a per-device width/height/position/primary change with CDS_NORESET
    # so a batch of displays is laid out coherently before one apply. Only
    # W/H/position are touched (refresh + color depth left to Windows to keep
    # the mode valid). Returns the ChangeDisplaySettingsEx rc, or $null when the
    # device's current mode could not be read.
    $stageDeviceMode = {
        param($deviceName, $w, $h, $x, $y, $makePrimary)
        $dm = New-Object 'Yuruna.DisplayConfig+DEVMODE'
        $dm.dmSize = [uint16][System.Runtime.InteropServices.Marshal]::SizeOf($dm)
        if (-not [Yuruna.DisplayConfig]::EnumDisplaySettings($deviceName, $ENUM_CURRENT_SETTINGS, [ref]$dm)) { return $null }
        $dm.dmPelsWidth  = [uint32]$w
        $dm.dmPelsHeight = [uint32]$h
        $dm.dmPositionX  = [int]$x
        $dm.dmPositionY  = [int]$y
        $dm.dmFields     = $DM_PELSWIDTH -bor $DM_PELSHEIGHT -bor $DM_POSITION
        $flags = $CDS_UPDATEREGISTRY -bor $CDS_NORESET
        if ($makePrimary) { $flags = $flags -bor $CDS_SET_PRIMARY }
        return [Yuruna.DisplayConfig]::ChangeDisplaySettingsEx($deviceName, [ref]$dm, [IntPtr]::Zero, $flags, [IntPtr]::Zero)
    }

    # True when the device advertises an exact WxH mode. Used to decide whether
    # the physical monitor can share the virtual display's fixed 1920x1080 clone
    # mode, and whether the virtual display itself can reach the OCR floor.
    $supportsMode = {
        param($deviceName, $w, $h)
        $j = 0
        while ($true) {
            $pm = New-Object 'Yuruna.DisplayConfig+DEVMODE'
            $pm.dmSize = [uint16][System.Runtime.InteropServices.Marshal]::SizeOf($pm)
            if (-not [Yuruna.DisplayConfig]::EnumDisplaySettings($deviceName, $j, [ref]$pm)) { break }
            if ($pm.dmPelsWidth -eq $w -and $pm.dmPelsHeight -eq $h) { return $true }
            $j++
        }
        return $false
    }

    # The OCR capture surface and the clone's common mode are both pinned to
    # 1920x1080: it is the virtual display's native (and only universally
    # shared) mode, and it clears the resolution OCR needs to read a guest
    # console reliably.
    $cloneW = 1920
    $cloneH = 1080

    # --- REGION: Force every VIRTUAL display to the 1920x1080 floor
    # The usbmmidd monitor powers up at a low default mode (1024x768) that is too
    # small for reliable OCR, and when a physical monitor is attached and
    # extended the clone path below never resizes the virtual one. Pin it here
    # unconditionally so the capture surface is always >= 1920x1080 whether the
    # host is headless or has a physical monitor -- this is the surface the guest
    # VMs render through once a KVM switch removes the physical display.
    $active = @(& $enumActive)
    foreach ($v in @($active | Where-Object { $_.IsVirtual -and $_.HasMode })) {
        if ($v.Width -ge $cloneW -and $v.Height -ge $cloneH) { continue }
        if (-not (& $supportsMode $v.Name $cloneW $cloneH)) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_72e4140bd951a43f' -Arguments @{ name = "$($v.Name)"; cloneW = "${cloneW}"; cloneH = "${cloneH}" })
            continue
        }
        if ($PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_d45436b6c49fe8e7' -Arguments @{ name = "$($v.Name)"; width = "$($v.Width)"; height = "$($v.Height)" }), (Format-YurunaOperatorMessage -Key 'runner.operator_813ca315e92dc542' -Arguments @{ cloneW = "${cloneW}"; cloneH = "${cloneH}" }))) {
            $null    = & $stageDeviceMode $v.Name $cloneW $cloneH $v.PosX $v.PosY $false
            $applyRc = [Yuruna.DisplayConfig]::ChangeDisplaySettingsExApply($null, [IntPtr]::Zero, [IntPtr]::Zero, 0, [IntPtr]::Zero)
            if ($LogPath) { Add-Content -LiteralPath $LogPath -Value "== virtual '$($v.Name)' -> ${cloneW}x${cloneH} (OCR floor) apply rc=$applyRc ==" }
            if ($applyRc -eq 0) { $changed = $true }
        }
    }

    # Re-read after the virtual resize so the topology decision sees current modes.
    $active   = @(& $enumActive)
    $physical = @($active | Where-Object { -not $_.IsVirtual -and $_.HasMode })
    $virtuals = @($active | Where-Object {       $_.IsVirtual -and $_.HasMode })
    $extended = (@($active | Where-Object { $_.PosX -ne 0 -or $_.PosY -ne 0 }).Count -gt 0)

    if ($physical.Count -ge 1 -and $virtuals.Count -ge 1) {
        # --- REGION: Physical + virtual attached -> DUPLICATE (clone), always
        # See https://yuruna.link/4213a0b3-0077
        $virtTarget = ($virtuals | Where-Object { $_.IsPrimary } | Select-Object -First 1)
        if (-not $virtTarget) { $virtTarget = $virtuals[0] }
        $physTarget = ($physical | Where-Object { $_.IsPrimary } | Select-Object -First 1)
        if (-not $physTarget) { $physTarget = $physical[0] }

        # A clone needs the physical monitor to share the virtual display's fixed
        # 1920x1080 mode. Virtually every monitor advertises it; an exotic panel
        # that does not cannot share a mode with the 1920x1080 virtual display, so
        # the desktop stays extended -- but the virtual display is still made
        # primary so the capture surface stays independent of the physical (the
        # window sweep below keeps the extended desktop usable).
        $canClone = (& $supportsMode $physTarget.Name $cloneW $cloneH)
        if (-not $canClone) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_6180197a529e3b76' -Arguments @{ name = "$($physTarget.Name)"; cloneW = "${cloneW}"; cloneH = "${cloneH}" })
        }

        # Skip the re-apply when already converged (duplicated at 1920x1080 with
        # the virtual display primary) so the steady state does not flicker every
        # cycle. In clone topology every active display reports position (0,0); a
        # non-(0,0) position is the extended tell.
        $converged = $canClone -and (-not $extended) -and $virtTarget.IsPrimary -and
                     ($virtTarget.Width -eq $cloneW) -and ($virtTarget.Height -eq $cloneH)

        if ($converged) {
            if ($LogPath) { Add-Content -LiteralPath $LogPath -Value "== already duplicated at ${cloneW}x${cloneH}, virtual '$($virtTarget.Name)' primary; no change ==" }
        } else {
            if ($PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_5e254220c82bfee1' -Arguments @{ name = "$($virtTarget.Name)" }), (Format-YurunaOperatorMessage -Key 'runner.operator_5a2ea87a76336133' -Arguments @{ cloneW = "${cloneW}"; cloneH = "${cloneH}" }))) {
                $null  = & $stageDeviceMode $virtTarget.Name $cloneW $cloneH 0 0 $true
                $nextX = $cloneW
                foreach ($other in @($active | Where-Object { $_.Name -ne $virtTarget.Name -and $_.HasMode })) {
                    # Stage the other display(s) at the SAME mode so the clone has
                    # an identical mode to bind to. Position is irrelevant once the
                    # clone binds, but lay them out to the right so the desktop is
                    # still usable if the clone cannot bind. A physical monitor that
                    # cannot reach 1920x1080 keeps its own mode (extended).
                    $ow = if ($canClone) { $cloneW } else { $other.Width }
                    $oh = if ($canClone) { $cloneH } else { $other.Height }
                    $null   = & $stageDeviceMode $other.Name $ow $oh $nextX 0 $false
                    $nextX += $ow
                }
                $applyRc = [Yuruna.DisplayConfig]::ChangeDisplaySettingsExApply($null, [IntPtr]::Zero, [IntPtr]::Zero, 0, [IntPtr]::Zero)
                if ($LogPath) { Add-Content -LiteralPath $LogPath -Value "== virtual '$($virtTarget.Name)' -> primary ${cloneW}x${cloneH} at (0,0); apply rc=$applyRc ==" }
                $changed = $true
            }

            if ($canClone) {
                # --- REGION: Clone (duplicate) topology across all active displays
                if ($PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_eb34c66699c670e5'), (Format-YurunaOperatorMessage -Key 'runner.operator_00041714738b26ad'))) {
                    $rc = [Yuruna.DisplayConfig]::SetDisplayConfig(0, [IntPtr]::Zero, 0, [IntPtr]::Zero, ($SDC_APPLY -bor $SDC_TOPOLOGY_CLONE))
                    if ($LogPath) { Add-Content -LiteralPath $LogPath -Value "== SetDisplayConfig(clone) rc=$rc ==" }
                    if ($rc -ne 0) {
                        # Persisted topology DB had no clone entry; DisplaySwitch rebuilds it.
                        $displaySwitch = Join-Path $env:WINDIR 'System32\DisplaySwitch.exe'
                        if (Test-Path -LiteralPath $displaySwitch) {
                            try {
                                Start-Process -FilePath $displaySwitch -ArgumentList '/clone' -Wait -WindowStyle Hidden -ErrorAction Stop
                                if ($LogPath) { Add-Content -LiteralPath $LogPath -Value "== DisplaySwitch.exe /clone (fallback) ==" }
                            } catch {
                                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_b32c4084b2f291c5' -Arguments @{ rc = "$rc"; message = "$($_.Exception.Message)" })
                            }
                        } else {
                            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_58be7b0a6cb2501a' -Arguments @{ rc = "$rc" })
                        }
                    }
                    $changed = $true
                }

                # --- REGION: Verify the clone actually bound
                $postActive = @(& $enumActive)
                $stillExtended = (@($postActive | Where-Object { $_.PosX -ne 0 -or $_.PosY -ne 0 }).Count -gt 0)
                if ($stillExtended) {
                    $layout = ($postActive | ForEach-Object {
                            "$($_.Name)$(if ($_.IsVirtual) { ' (virtual)' })@$($_.PosX),$($_.PosY) $($_.Width)x$($_.Height)$(if ($_.IsPrimary) { ' [primary]' })"
                        }) -join '; '
                    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_2c61a83be908ec75' -Arguments @{ layout = "$layout" })
                    if ($LogPath) { Add-Content -LiteralPath $LogPath -Value "== clone NOT bound; still extended: $layout ==" }
                } elseif ($LogPath) {
                    Add-Content -LiteralPath $LogPath -Value "== clone verified: all active displays at (0,0) =="
                }
            }
        }
    } else {
        # --- REGION: Single display (headless virtual-only, or physical-only)
        # Nothing to clone. A headless host's lone virtual display was already
        # pinned to >= 1920x1080 by the "Force every VIRTUAL display to the 1920x1080 floor" region; this also holds the floor on a
        # physical-only host that has no virtual display yet. Target the primary
        # by name -- EnumDisplaySettings against $null reads the calling thread's
        # window and returns nothing from a windowless runner step. No topology
        # change, so the converged state does not flicker per cycle.
        $primaryActive = ($active | Where-Object { $_.IsPrimary -and $_.HasMode } | Select-Object -First 1)
        if (-not $primaryActive) { $primaryActive = ($active | Where-Object { $_.HasMode } | Select-Object -First 1) }
        if ($primaryActive -and ($primaryActive.Width -lt $cloneW -or $primaryActive.Height -lt $cloneH)) {
            $mode = & $pickFloorMode $primaryActive.Name
            if ($mode) {
                if ($PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_5d6ff36a2e05eb76' -Arguments @{ width = "$($primaryActive.Width)"; height = "$($primaryActive.Height)" }), (Format-YurunaOperatorMessage -Key 'runner.operator_94d129d1a1cada05' -Arguments @{ w = "$($mode.W)"; h = "$($mode.H)" }))) {
                    $rc      = & $stageDeviceMode $primaryActive.Name $mode.W $mode.H $primaryActive.PosX $primaryActive.PosY $false
                    $applyRc = [Yuruna.DisplayConfig]::ChangeDisplaySettingsExApply($null, [IntPtr]::Zero, [IntPtr]::Zero, 0, [IntPtr]::Zero)
                    if ($LogPath) { Add-Content -LiteralPath $LogPath -Value "== floor primary '$($primaryActive.Name)' -> $($mode.W)x$($mode.H) (stage rc=$rc apply rc=$applyRc) ==" }
                    if ($applyRc -ne 0) { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_264ba07042cdb395' -Arguments @{ applyRc = "$applyRc" }) } else { $changed = $true }
                }
            } else {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_b0a52e9a95b6e986')
            }
        }
    }

    # --- REGION: Scaling: force the PRIMARY to 100% live
    # OCR needs 100%. The registry knobs in Set-WindowsHostConditionSet only
    # apply on next sign-in; the CCD per-monitor DPI device-info call applies
    # immediately (best-effort -- never fails the cycle). Re-read the primary's
    # GDI name after the layout changes above so the right source is targeted.
    $primaryName = ((@(& $enumActive) | Where-Object { $_.IsPrimary -and $_.HasMode } | Select-Object -First 1)).Name
    if ($primaryName) {
        if ($PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_821a0a226063ed25' -Arguments @{ primaryName = "$primaryName" }), (Format-YurunaOperatorMessage -Key 'runner.operator_ccd260442c911f6b'))) {
            try {
                $scaleRc = [Yuruna.DisplayConfig]::SetSourceDpiTo100($primaryName)
                if ($LogPath) { Add-Content -LiteralPath $LogPath -Value "== SetSourceDpiTo100('$primaryName') rc=$scaleRc (1=set 0=already100 -1=notfound -2=error) ==" }
                if ($scaleRc -eq 1) { $changed = $true }
                elseif ($scaleRc -lt 0) {
                    # Fall back to surfacing the system DPI so the operator still
                    # gets a signal even when the live set could not be applied.
                    $dpi = 96
                    try { $dpi = [int][Yuruna.DisplayConfig]::GetDpiForSystem() } catch { $dpi = 96 }
                    if ($dpi -gt 96) {
                        $pct = [int][math]::Round(($dpi / 96.0) * 100)
                        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_f373c113a5566e4e' -Arguments @{ scaleRc = "$scaleRc"; pct = "${pct}" })
                    }
                }
            } catch {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_b669f9fbb9413001' -Arguments @{ message = "$($_.Exception.Message)" })
            }
        }
    }

    # --- REGION: Pull any window stranded off the primary back onto it
    # New windows open on the primary, but apps that remember a position (or a
    # window dragged onto the extended virtual display) can land off-screen.
    # Best-effort; never fails the cycle.
    if ($PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_6bddfaac24f64c25'), (Format-YurunaOperatorMessage -Key 'runner.operator_0f4f78b6a3104b8e'))) {
        try {
            $movedCount = [Yuruna.DisplayConfig]::ConstrainWindowsToPrimary()
            if ($LogPath) { Add-Content -LiteralPath $LogPath -Value "== ConstrainWindowsToPrimary moved=$movedCount ==" }
            if ($movedCount -gt 0) {
                Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_1dafa4accdcc7f53' -Arguments @{ movedCount = "$movedCount" })
                $changed = $true
            }
        } catch {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_558d2963492788bb' -Arguments @{ message = "$($_.Exception.Message)" })
        }
    }

    return $changed
}

function Remove-YurunaVirtualDisplay {
    <#
    .SYNOPSIS
    Tear down every usbmmidd virtual display on this Hyper-V host so a machine
    that has stopped running tests does not keep a synthetic display attached,
    and any duplicate/stale monitor left by a mid-cycle KVM switch is cleaned up.
    .DESCRIPTION
    Inverse of Install-YurunaVirtualDisplay: runs the vendor's
    `deviceinstaller64 enableidd 0`, which disables ALL usbmmidd virtual
    monitors in one shot (matching how the install path converges on the count,
    not a single monitor), and VERIFIES the monitor census actually dropped to
    zero. `enableidd 0` is a soft teardown of the display SURFACE that keeps the
    signed driver staged in the ProgramData cache for a fast `enableidd 1` next
    cycle; when a monitor stubbornly lingers (a wedged devnode, or a mid-cycle
    KVM switch that left one present-but-unhealthy), it escalates to
    `stop usbmmidd`, which detaches the device node entirely. Either way the
    driver INF stays cached, so the next run re-attaches without a re-download.
    No-op when the cached installer is absent (driver never staged) or no
    usbmmidd monitor is present. Returns a status string: 'Removed',
    'AlreadyAbsent', 'Failed', 'Skipped' (ShouldProcess declined / -WhatIf), or
    'Unsupported' (non-Windows).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param()

    if (-not $IsWindows) { return 'Unsupported' }

    # The install and repair paths use the same toolkit layout helper.
    $layout = Get-YurunaVirtualDisplayToolkitLayout
    $installerExe = $layout.InstallerExe
    $toolDir = $layout.ToolDir
    $installer = $layout.Installer

    # usbmmidd present-monitor census -- the same usbmmidd-specific signal the
    # install path converges on (never a generic "any monitor" count, which a
    # physical display would satisfy). Nothing present -> nothing to tear down.
    $presentCount = { Get-YurunaUsbmmiddMonitorCount }

    if (-not (Test-Path -LiteralPath $installer)) {
        # Driver never staged on this host. If a usbmmidd monitor is somehow
        # present we cannot drive enableidd without the tool -- surface it;
        # otherwise there is genuinely nothing to clean up.
        if ((& $presentCount) -gt 0) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_5201505becf65702' -Arguments @{ installer = "$installer" })
            return 'Failed'
        }
        return 'AlreadyAbsent'
    }
    if ((& $presentCount) -eq 0) { return 'AlreadyAbsent' }

    if (-not $PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_cf99c5c769abe3b5'), (Format-YurunaOperatorMessage -Key 'runner.operator_1b08502e12a6b3b1'))) {
        return 'Skipped'
    }

    $logPath = (Get-YurunaVirtualDisplayToolkitLayout -LogFiles).LogPath

    # Run a deviceinstaller verb, then poll the usbmmidd monitor census on a
    # wall-clock deadline (the PnP devnode can lag the command's return) and
    # report whether the monitor(s) went away. Returns $true once none remain.
    $runVerb = {
        param([string[]]$verbArgs, [string]$label)
        Push-Location -LiteralPath $toolDir
        try {
            $out = & ".\$installerExe" @verbArgs 2>&1
            Add-Content -LiteralPath $logPath -Value "== $label ==`n$($out | Out-String)"
        } finally { Pop-Location }
        $deadlineUtc = [DateTime]::UtcNow.AddSeconds(20)
        do {
            if ((& $presentCount) -eq 0) { return $true }
            Start-Sleep -Milliseconds 1000
        } while ([DateTime]::UtcNow -lt $deadlineUtc)
        return $false
    }

    # See https://yuruna.link/4213a0b3-0078
    if (& $runVerb @('enableidd', '0') 'enableidd 0 (teardown)') { return 'Removed' }

    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_5f003c7db354854a')
    if (& $runVerb @('stop', 'usbmmidd') 'stop usbmmidd (escalated teardown)') { return 'Removed' }

    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_11c69dead4a48de8' -Arguments @{ logPath = "$logPath" })
    return 'Failed'
}

function Set-YurunaDisplayScale100 {
    <#
    .SYNOPSIS
    Persist the host's display/text scale at 100% across three independent
    HKCU knobs (per-monitor DPI, system DPI fallback, Win11 TextScaleFactor)
    so HiDPI up-scaling doesn't defeat OCR on VM screenshots.
    .DESCRIPTION
    The registry backstop for the live CCD scale enforcement in
    Set-YurunaDisplayCloneAndResolution: these knobs apply on next sign-in, so
    they hold the scale at 100% across reboots once set. Part of the opt-in
    virtual-display feature -- callers gate it on YURUNA_VIRTUAL_DISPLAY.
    Returns $true when any knob changed (the caller surfaces the
    sign-in-required notice), $false when everything was already 100%.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param()

    # Display text scale -> 100% on three independent HKCU knobs
    # (per-monitor DPI, system DPI fallback, Win11 TextScaleFactor).
    # Rationale and registry keys: https://yuruna.link/42dc5bb9
    $scaleChanged = $false

    # REG_DWORD can arrive signed (-2) or unsigned (4294967294). Widen
    # first so neither form overflows before reinterpreting the high bit.
    $asSignedDword = {
        param($raw)
        if ($null -eq $raw) { return 0 }
        $n = [int64]$raw
        if ($n -gt [int32]::MaxValue) { return [int32]($n - 0x100000000) } else { return [int32]$n }
    }

    # --- REGION: Per-monitor DPI
    # foreach statement (not ForEach-Object) so $scaleChanged writes
    # reach function scope -- ForEach-Object's script block runs in a
    # child scope where the assignment would be silently local.
    $perMonPath = 'HKCU:\Control Panel\Desktop\PerMonitorSettings'
    if (Test-Path -LiteralPath $perMonPath) {
        $monKeys = Get-ChildItem -LiteralPath $perMonPath -Recurse -ErrorAction SilentlyContinue |
                   Where-Object { $_.PSIsContainer }
        foreach ($mon in $monKeys) {
            $props = Get-ItemProperty -LiteralPath $mon.PSPath -ErrorAction SilentlyContinue
            if ($null -eq $props) { continue }
            if (-not ($props.PSObject.Properties.Name -contains 'DpiValue')) { continue }
            $current     = & $asSignedDword $props.DpiValue
            $recommended = if ($props.PSObject.Properties.Name -contains 'RecommendedDpiValue') {
                               & $asSignedDword $props.RecommendedDpiValue
                           } else { 0 }
            # DpiValue is offset from recommended; target 100% = -recommended.
            $target = -$recommended
            if ($current -ne $target) {
                $label = $mon.PSChildName
                if ($PSCmdlet.ShouldProcess("Monitor $label", (Format-YurunaOperatorMessage -Key 'runner.operator_21f42dcf20935063' -Arguments @{ current = "$current"; target = "$target" }))) {
                    Set-ItemProperty -LiteralPath $mon.PSPath -Name 'DpiValue' -Value $target -Type DWord
                    Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_b432098ae43b78c8' -Arguments @{ label = "$label"; current = "$current"; target = "$target" })
                    $scaleChanged = $true
                }
            }
        }
    } else {
        Write-Verbose "HKCU:\Control Panel\Desktop\PerMonitorSettings absent; skipping per-monitor DPI override."
    }

    # --- REGION: System-wide DPI (LogPixels fallback)
    # For non-per-monitor-aware
    # apps. Touch only when LogPixels overrides the default (96).
    # Win8DpiScaling=1 is meaningful only alongside a non-96 LogPixels
    # -- tells Windows to honor it. Default state (LogPixels=96,
    # Win8DpiScaling=0) is 100%; skip the write to avoid churning
    # the registry on a pristine system.
    $desktopPath = 'HKCU:\Control Panel\Desktop'
    $dp = Get-ItemProperty -LiteralPath $desktopPath -ErrorAction SilentlyContinue
    $currentLogPixels = if ($dp -and ($dp.PSObject.Properties.Name -contains 'LogPixels'))      { & $asSignedDword $dp.LogPixels }      else { 96 }
    $currentWin8      = if ($dp -and ($dp.PSObject.Properties.Name -contains 'Win8DpiScaling')) { & $asSignedDword $dp.Win8DpiScaling } else { 0 }
    if ($currentLogPixels -ne 96) {
        if ($PSCmdlet.ShouldProcess($desktopPath, (Format-YurunaOperatorMessage -Key 'runner.operator_116ec74ac5b0a7f3'))) {
            Set-ItemProperty -LiteralPath $desktopPath -Name 'LogPixels'      -Value 96 -Type DWord
            Set-ItemProperty -LiteralPath $desktopPath -Name 'Win8DpiScaling' -Value 1  -Type DWord
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_d454ac849fb047c8' -Arguments @{ currentLogPixels = "$currentLogPixels"; currentWin8 = "$currentWin8" })
            $scaleChanged = $true
        }
    } else {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_2198291864b673e1')
    }

    # --- REGION: Windows 11 Accessibility "Text size"
    $accPath = 'HKCU:\Software\Microsoft\Accessibility'
    if (-not (Test-Path -LiteralPath $accPath)) {
        if ($PSCmdlet.ShouldProcess($accPath, (Format-YurunaOperatorMessage -Key 'runner.operator_557ad99d1ffd4409'))) {
            $null = New-Item -Path $accPath -Force
        }
    }
    $ap = Get-ItemProperty -LiteralPath $accPath -ErrorAction SilentlyContinue
    $currentTsf = if ($ap -and ($ap.PSObject.Properties.Name -contains 'TextScaleFactor')) { [int]$ap.TextScaleFactor } else { 100 }
    if ($currentTsf -ne 100) {
        if ($PSCmdlet.ShouldProcess($accPath, (Format-YurunaOperatorMessage -Key 'runner.operator_b020e81fe95e0bbd' -Arguments @{ currentTsf = "$currentTsf" }))) {
            Set-ItemProperty -LiteralPath $accPath -Name 'TextScaleFactor' -Value 100 -Type DWord
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_36099e5fc006e763' -Arguments @{ currentTsf = "$currentTsf" })
            $scaleChanged = $true
        }
    } else {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_301546e08663bcbb')
    }

    if ($scaleChanged) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_61e6dacabba69f87')
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_183c242969f55f65')
    }
    return $scaleChanged
}

function Get-WindowsDisplayScaleSetting {
    <#
    .SYNOPSIS
    The three HKCU display and text scaling knobs on this host, as the raw
    numbers the registry holds.
    .DESCRIPTION
    The reading half of Get-WindowsDisplayScaleIssue, split out so the rule
    that turns these numbers into findings can be exercised on a host that
    has no registry at all.

    Reads exactly the keys Set-YurunaDisplayScale100 writes. A reader that
    consulted a different source could call a host clean that the applier
    would still change, and the operator would have no way to tell which of
    the two was describing their machine.

    Values come back exactly as the registry surfaces them, REG_DWORD's
    unsigned form included, because reinterpreting them is part of the rule
    rather than part of the reading.
    .OUTPUTS
    [hashtable] with PerMonitor, LogPixels, Win8DpiScaling and
    TextScaleFactor; each key is $null when its source could not be read.
    $null when the host is not Windows.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    if (-not $IsWindows) { return $null }

    $setting = @{
        PerMonitor      = $null
        LogPixels       = $null
        Win8DpiScaling  = $null
        TextScaleFactor = $null
    }

    # One try per source: a key this process cannot read must not truncate
    # the ones the operator can still act on.
    try {
        $perMonPath = 'HKCU:\Control Panel\Desktop\PerMonitorSettings'
        if (Test-Path -LiteralPath $perMonPath) {
            $monitors = New-Object System.Collections.Generic.List[hashtable]
            $monKeys  = Get-ChildItem -LiteralPath $perMonPath -Recurse -ErrorAction SilentlyContinue |
                        Where-Object { $_.PSIsContainer }
            foreach ($mon in $monKeys) {
                $props = Get-ItemProperty -LiteralPath $mon.PSPath -ErrorAction SilentlyContinue
                if ($null -eq $props) { continue }
                if (-not ($props.PSObject.Properties.Name -contains 'DpiValue')) { continue }
                $recommended = $null
                if ($props.PSObject.Properties.Name -contains 'RecommendedDpiValue') {
                    $recommended = $props.RecommendedDpiValue
                }
                $monitors.Add(@{
                    Name                = $mon.PSChildName
                    DpiValue            = $props.DpiValue
                    RecommendedDpiValue = $recommended
                })
            }
            $setting.PerMonitor = @($monitors)
        }
    } catch {
        Write-Debug "Per-monitor DPI read failed: $_"
    }

    try {
        $dp = Get-ItemProperty -LiteralPath 'HKCU:\Control Panel\Desktop' -ErrorAction SilentlyContinue
        if ($dp) {
            if ($dp.PSObject.Properties.Name -contains 'LogPixels')      { $setting.LogPixels      = $dp.LogPixels }
            if ($dp.PSObject.Properties.Name -contains 'Win8DpiScaling') { $setting.Win8DpiScaling = $dp.Win8DpiScaling }
        }
    } catch {
        Write-Debug "System DPI read failed: $_"
    }

    try {
        $ap = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Accessibility' -ErrorAction SilentlyContinue
        if ($ap -and ($ap.PSObject.Properties.Name -contains 'TextScaleFactor')) {
            $setting.TextScaleFactor = $ap.TextScaleFactor
        }
    } catch {
        Write-Debug "Accessibility text scale read failed: $_"
    }

    return $setting
}

function Get-WindowsDisplayScaleIssue {
    <#
    .SYNOPSIS
    Whether this host's display and text scaling would hand resampled glyphs
    to OCR, decided from the raw registry values.
    .DESCRIPTION
    A pure function of those values, so the rule can be exercised without
    Windows. The alternative is a rule that only ever runs on the one host
    it is meant to protect.

    Reports three outcomes rather than two. An empty finding list can mean
    the host is at 100% or that nothing about its scaling could be measured,
    and a report that renders those the same way tells an operator a HiDPI
    laptop is ready when it is not. A monitor with no DpiValue is the case
    that forces the distinction: it is not a monitor at 100%, it is one left
    at whatever Windows recommends for that panel, which is 125% or 150% on
    a HiDPI display.

    The three knobs, their signed-offset arithmetic and the percentage
    formula match install/Install-YurunaHyperVHost.ps1's preflight and
    Set-YurunaDisplayScale100. That installer runs before the repo exists
    and so cannot import this module; keeping the arithmetic identical is
    what stops the two from describing one host differently.
    .PARAMETER Setting
    The values from Get-WindowsDisplayScaleSetting; read from this host when
    the parameter is not supplied. Passing $null explicitly still selects the
    unreadable-host answer, which is how a test reaches that branch.
    .OUTPUTS
    [pscustomobject] with Status ('Clean', 'Issue' or 'Unknown'), Issue
    ([string[]], one line per finding) and Detail (one sentence).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([hashtable]$Setting)

    if (-not $PSBoundParameters.ContainsKey('Setting')) { $Setting = Get-WindowsDisplayScaleSetting }

    if ($null -eq $Setting) {
        return [pscustomobject]@{
            Status = 'Unknown'
            Issue  = @()
            Detail = (Format-YurunaOperatorMessage -Key 'runner.operator_280d9eca5cd4b998')
        }
    }

    # REG_DWORD arrives as UInt32, so a stored -2 surfaces as 4294967294 and
    # a bare [int] cast throws OverflowException. Reinterpret the bits.
    # Widening to Int64 first accepts both that unsigned form and an already
    # signed one, because a [uint32] cast throws on a negative input and the
    # throw would not surface as an error here -- it would leave the value
    # unset and report the monitor as scaled when it is at 100%.
    $asSignedDword = {
        param($raw)
        if ($null -eq $raw) { return 0 }
        $n = [int64]$raw
        if ($n -gt [int32]::MaxValue) { return [int32]($n - 0x100000000) } else { return [int32]$n }
    }

    $issue      = New-Object System.Collections.Generic.List[string]
    $determined = $false

    # Per-monitor scale decides what a window capture hands OCR. DpiValue
    # counts scaling steps from the scale Windows recommends for that panel,
    # so 100% is -RecommendedDpiValue and not zero.
    foreach ($mon in @($Setting.PerMonitor)) {
        if ($null -eq $mon -or $null -eq $mon.DpiValue) { continue }
        $current     = & $asSignedDword $mon.DpiValue
        $recommended = & $asSignedDword $mon.RecommendedDpiValue
        $target      = -$recommended
        $determined  = $true
        if ($current -ne $target) {
            $percent = 100 + (($current - $target) * 25)
            $issue.Add((Format-YurunaOperatorMessage -Key 'runner.operator_ff46ac2e57716259' -Arguments @{ name = "$($mon.Name)"; percent = "$percent"; current = "$current"; recommended = "$recommended" }))
        }
    }

    # LogPixels governs only while Win8DpiScaling is 1, the one-scale-for-
    # all-displays mode. In the per-monitor mode a leftover non-96 value
    # changes nothing on screen, and naming it would send an operator to a
    # setting that is not affecting anything.
    $logPixels = if ($null -ne $Setting.LogPixels)      { & $asSignedDword $Setting.LogPixels }      else { 96 }
    $win8      = if ($null -ne $Setting.Win8DpiScaling) { & $asSignedDword $Setting.Win8DpiScaling } else { 0 }
    if ($win8 -eq 1) {
        $determined = $true
        if ($logPixels -ne 96) {
            $percent = [math]::Round(($logPixels / 96.0) * 100)
            $issue.Add((Format-YurunaOperatorMessage -Key 'runner.operator_8551169e2b329b92' -Arguments @{ logPixels = "$logPixels"; percent = "$percent" }))
        }
    }

    # Accessibility text size enlarges text without changing the display
    # scale, and no DPI value includes it. It can produce a finding but
    # never settles whether the display scale is known, so it does not mark
    # the reading determined.
    if ($null -ne $Setting.TextScaleFactor) {
        $tsf = & $asSignedDword $Setting.TextScaleFactor
        if ($tsf -ne 100) {
            $issue.Add((Format-YurunaOperatorMessage -Key 'runner.operator_b44c6ce01b643245' -Arguments @{ tsf = "$tsf" }))
        }
    }

    if ($issue.Count -gt 0) {
        return [pscustomobject]@{
            Status = 'Issue'
            Issue  = @($issue)
            Detail = (Format-YurunaOperatorMessage -Key 'runner.operator_bb588d717338d3d3')
        }
    }
    if ($determined) {
        return [pscustomobject]@{
            Status = 'Clean'
            Issue  = @()
            Detail = (Format-YurunaOperatorMessage -Key 'runner.operator_3d0c518b6c9335de')
        }
    }
    return [pscustomobject]@{
        Status = 'Unknown'
        Issue  = @()
        Detail = (Format-YurunaOperatorMessage -Key 'runner.operator_64ba07eb293bfdb0')
    }
}

function Set-WindowsHostConditionSet {
    <#
    .SYNOPSIS
    Configures Windows for unattended VM testing: starts Hyper-V service,
    disables display timeout, disables inactivity lock, opens ICMPv4 +
    the host-service TCP port, and -- only when YURUNA_VIRTUAL_DISPLAY is
    set -- resets display/text scale to 100% (so HiDPI up-scaling doesn't
    defeat OCR on VM screenshots). Requires Admin. Idempotent. Scale changes
    take effect on next sign-in.
    .PARAMETER UnmetConditions
    An optional caller-owned list that receives the names of the unmet conditions.
    .EXAMPLE
    Set-WindowsHostConditionSet          # apply all settings
    Set-WindowsHostConditionSet -WhatIf  # show what would change without applying
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([int])]
    param([AllowEmptyCollection()][System.Collections.Generic.List[string]]$UnmetConditions)

    if (-not $IsWindows) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_550946089ec508da')
        return 0
    }

    # --- REGION: Elevation check
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]"Administrator")
    if (-not $isAdmin) {
        Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_9065276ad8ccddb6')
        return 1
    }

    $changed = $false

    # Conditions this run wanted and could not establish. The count is the
    # return value, so a host that came out degraded is a distinguishable
    # outcome for the caller rather than a warning in a captured log nothing
    # reads. Only knobs that need an operator -- a reboot, a feature install, a
    # policy this process cannot overrule -- go in here; anything this function
    # can fix by itself is fixed, not counted.
    $unmet = $UnmetConditions
    if ($null -eq $unmet) { $unmet = [System.Collections.Generic.List[string]]::new() }

    # --- REGION: Hyper-V service
    $svc = Get-Service -Name vmms -ErrorAction SilentlyContinue
    if (-not $svc) {
        # vmms missing has two cases with different fixes:
        #   a) Hyper-V feature never enabled  -> enable, reboot.
        #   b) Hyper-V enabled via DISM but reboot pending (DISM reports
        #      State=Enabled after /Enable-Feature /NoRestart even though
        #      components don't deploy until reboot) -> just reboot; don't
        #      re-run Enable-WindowsOptionalFeature.
        # Distinguish by asking DISM directly instead of guessing.
        $dismExe = Join-Path $env:WINDIR 'System32\dism.exe'
        $featureState = if (Test-Path -LiteralPath $dismExe) { Read-WindowsHyperVFeatureState -DismPath $dismExe } else { 'Unknown' }
        if ($featureState -eq 'Enabled') {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_ddcd511702c4cced')
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_48da20f024cc7b4d')
            $unmet.Add((Format-YurunaOperatorMessage -Key 'runner.operator_2dbc212b874aa5e4'))
        } else {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_6f814160b35e11f5' -Arguments @{ featureState = "$featureState" })
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_2284614ab700c9b7')
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_919d3eac253c2d7b')
            $unmet.Add((Format-YurunaOperatorMessage -Key 'runner.operator_42b767e5d0a1d476'))
        }
    } elseif ($svc.Status -ne 'Running') {
        if ($PSCmdlet.ShouldProcess("Hyper-V service (vmms)", "Start")) {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_8de6eade88c97d85')
            Start-Service vmms
            $changed = $true
        }
    } else {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_c8aeb93b7e2037f2')
    }

    # --- REGION: Display timeout -> Never
    $displayIdle = Read-WindowsPowerSetting -Subgroup 'SUB_VIDEO' -Setting 'VIDEOIDLE'
    $currentAc = if ($displayIdle) { $displayIdle.Ac } else { $null }
    $currentDc = if ($displayIdle) { $displayIdle.Dc } else { $null }

    if ($null -eq $currentAc -or $null -eq $currentDc) {
        $unmet.Add('Display timeout could not be read from powercfg.')
    } elseif ($currentAc -ne 0 -or $currentDc -ne 0) {
        $minutes = [math]::Round($currentAc / 60)
        if ($PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_e7d251348e22eeb5' -Arguments @{ minutes = "$minutes" }), (Format-YurunaOperatorMessage -Key 'runner.operator_af80cb8b9805df26'))) {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_d7ba04fc3114a17e')
            $written = Write-WindowsPowerSetting -ArgumentList @('/change', 'monitor-timeout-ac', '0')
            $written = (Write-WindowsPowerSetting -ArgumentList @('/change', 'monitor-timeout-dc', '0')) -and $written
            if ($written) { $changed = $true } else { $unmet.Add('Display timeout could not be written through powercfg.') }
        }
    } else {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_f4faadbd7e5c2c6a')
    }

    # --- REGION: Machine inactivity lock -> disabled
    $regPath = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
    $lockTimeoutSeconds = $null
    $regProps = Get-ItemProperty -Path $regPath -ErrorAction SilentlyContinue
    if ($regProps -and $regProps.PSObject.Properties.Name -contains 'InactivityTimeoutSecs') {
        $lockTimeoutSeconds = $regProps.InactivityTimeoutSecs
    }

    if ($lockTimeoutSeconds -and $lockTimeoutSeconds -gt 0) {
        if ($PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_c2837fa426ae1306' -Arguments @{ lockTimeoutSeconds = "${lockTimeoutSeconds}" }), (Format-YurunaOperatorMessage -Key 'runner.operator_b59a0fa6f31574c0'))) {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_f65d44a26e9ca81d')
            Set-ItemProperty -Path $regPath -Name 'InactivityTimeoutSecs' -Value 0
            $changed = $true
        }
    } else {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_25aea44ba0131a2a')
    }

    # --- REGION: Lock screen on resume -> disabled
    $consoleLock = Read-WindowsResumeLockSetting
    $consoleLockVal = if ($consoleLock) { $consoleLock.Ac } else { $null }
    $consoleLockDc = if ($consoleLock) { $consoleLock.Dc } else { $null }

    if ($null -eq $consoleLockVal -or $null -eq $consoleLockDc) {
        $unmet.Add('Resume lock setting could not be read from powercfg.')
        if ($consoleLock.Detail) { Write-Warning "Resume lock query: $($consoleLock.Detail)" }
    } elseif ($consoleLockVal -ne 0 -or $consoleLockDc -ne 0) {
        if ($PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_9ac9c7e924316ac3'), "Disable")) {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_e23879fc293cffdb')
            $written = Write-WindowsPowerSetting -ArgumentList @('/SETACVALUEINDEX', 'SCHEME_CURRENT', 'SUB_NONE', 'CONSOLELOCK', '0')
            $written = (Write-WindowsPowerSetting -ArgumentList @('/SETDCVALUEINDEX', 'SCHEME_CURRENT', 'SUB_NONE', 'CONSOLELOCK', '0')) -and $written
            $written = (Write-WindowsPowerSetting -ArgumentList @('/SETACTIVE', 'SCHEME_CURRENT')) -and $written
            if ($written) { $changed = $true } else { $unmet.Add('Resume lock setting could not be written through powercfg.') }
        }
    } else {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_74d629322c4c0da8')
    }

    # --- REGION: Allow ICMPv4 echo (ping) from VM guests and the LAN
    # Enable the built-in echo-request Allow rules across all profiles
    # (a scoped custom rule alone doesn't work), plus a scoped rule as
    # belt-and-suspenders for missing built-ins. See docs/host-hyperv.md
    # (ICMP echo (ping) and the host firewall).

    # 5a. Enable built-in Allow + Inbound + ICMPv4 Echo Request rules.
    $inboundRules = @(Get-NetFirewallRule -PolicyStore ActiveStore -Direction Inbound -ErrorAction SilentlyContinue)
    $echoIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $icmpIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($filter in ($inboundRules | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue)) {
        if ("$($filter.Protocol)" -ne 'ICMPv4') { continue }
        [void]$icmpIds.Add([string]$filter.InstanceID)
        $types = $filter.IcmpType -join ','
        # Port filters render echo request as 8 or 8:<code>; Any also
        # includes echo. Delimiters prevent a type such as 18 matching 8.
        if ($types -match '(^|,)8(:|\*|,|$)' -or $types -match '(^|,)Any($|,)') { [void]$echoIds.Add([string]$filter.InstanceID) }
    }
    $icmpAllowRules = @($inboundRules | Where-Object { "$($_.Action)" -eq 'Allow' -and $echoIds.Contains([string]$_.Name) })
    $enabledAny = $false
    foreach ($rule in $icmpAllowRules) {
        if ($rule.Enabled -ne 'True') {
            if ($PSCmdlet.ShouldProcess("$($rule.DisplayName) [$($rule.Profile)]", (Format-YurunaOperatorMessage -Key 'runner.operator_10b5fa431a00abe6'))) {
                Enable-NetFirewallRule -Name $rule.Name -ErrorAction SilentlyContinue
                Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_bf49e3b21a93364e' -Arguments @{ displayName = "$($rule.DisplayName)"; profile = "$($rule.Profile)" })
                $enabledAny = $true
                $changed = $true
            }
        }
    }
    if (-not $enabledAny) {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_508eff5a6eb8b2b1' -Arguments @{ count = "$($icmpAllowRules.Count)" })
    }

    # 5b. Belt-and-suspenders: our own always-on rule, profile Any.
    $icmpRuleName = 'Yuruna: Allow ICMPv4 Echo Request'
    $existingRule = Get-NetFirewallRule -DisplayName $icmpRuleName -ErrorAction SilentlyContinue
    if ($existingRule) {
        if ($existingRule.Enabled -ne 'True') {
            if ($PSCmdlet.ShouldProcess($icmpRuleName, (Format-YurunaOperatorMessage -Key 'runner.operator_900c7dfb1e5d32e3'))) {
                Enable-NetFirewallRule -DisplayName $icmpRuleName
                Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_349ba5da238ab77b' -Arguments @{ icmpRuleName = "$icmpRuleName" })
                $changed = $true
            }
        } else {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_928a02fd91c5d181' -Arguments @{ icmpRuleName = "$icmpRuleName" })
        }
    } else {
        if ($PSCmdlet.ShouldProcess($icmpRuleName, (Format-YurunaOperatorMessage -Key 'runner.operator_4d55461626461cca'))) {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_c36d98127664db55' -Arguments @{ icmpRuleName = "$icmpRuleName" })
            $null = New-NetFirewallRule `
                -DisplayName $icmpRuleName `
                -Description 'Allow inbound ICMPv4 Echo Request on all profiles so guests and LAN peers can ping the host. Created by Yuruna Enable-TestAutomation (framework\host\windows.hyper-v).' `
                -Direction Inbound `
                -Action Allow `
                -Protocol ICMPv4 `
                -IcmpType 8 `
                -Profile Any
            $changed = $true
        }
    }

    # 5c. Diagnostic: surface any enabled *Block* rule on ICMPv4 Echo that
    # would veto our allow, so the user sees the blocker instead of
    # wondering why ping still fails.
    $icmpBlockRules = @($inboundRules | Where-Object { "$($_.Action)" -eq 'Block' -and "$($_.Enabled)" -eq 'True' -and $icmpIds.Contains([string]$_.Name) })
    if ($icmpBlockRules) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_dee3df1a3e35bd23')
        foreach ($r in $icmpBlockRules) {
            Write-Warning "  $($r.DisplayName) [profile: $($r.Profile)]"
        }
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_728ccee85989e53f')
    }

    # --- REGION: Allow inbound TCP on the host-service port
    # Start-HostService.ps1 binds HttpListener to http://*:$Port/ which
    # covers every interface at the socket level -- but Windows Firewall
    # drops inbound TCP on non-loopback interfaces without an Allow
    # rule. On a fresh install localhost works (loopback is never
    # filtered) while a LAN browser on http://<host-ip>:8080/ hangs.
    # Port is read from test.config.yml (same source as Start-HostService),
    # default 8080 when missing/unset.
    $hostServicePort = 8080
    $configPath = Get-YurunaConfigPath -ID test-config
    if (Test-Path -LiteralPath $configPath) {
        try {
            $cfg = Get-YurunaConfigContent -ID test-config -Path $configPath -ThrowOnError
            if ($cfg.hostService -and $cfg.hostService.port) { $hostServicePort = [int]$cfg.hostService.port }
        } catch {
            Write-Verbose "test.config.yml parse failed: $($_.Exception.Message)"
        }
    }

    # Ensure the inbound-allow rule through the shared cross-platform helper --
    # the SAME code the host service self-heals with at start, so host setup
    # and the service address one rule with one shape (create / enable / rebuild
    # on a stale port or profile). The Windows branch needs admin, already gated
    # at the top of this function; -WhatIf flows in through $WhatIfPreference.
    # $changed folds in whatever it applied.
    Import-Module (Join-Path $PSScriptRoot 'Test.HostServiceFirewall.psm1') -Force
    if ((Set-YurunaStatusFirewallRule -Port $hostServicePort).Changed) { $changed = $true }

    # 6b. Diagnostic: any enabled TCP Block rule covering this port
    # vetoes the Allow above -- surface it instead of leaving the user
    # wondering why LAN clients can't connect.
    $tcpBlockRules = Get-NetFirewallRule -Direction Inbound -Action Block -ErrorAction SilentlyContinue |
        Where-Object { $_.Enabled -eq 'True' } |
        Where-Object {
            $f = $_ | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue
            $null -ne $f -and $f.Protocol -eq 'TCP' -and (
                $f.LocalPort -eq "$hostServicePort" -or $f.LocalPort -eq 'Any'
            )
        }
    if ($tcpBlockRules) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_8c80c4ba4e9cd7af')
        foreach ($r in $tcpBlockRules) {
            Write-Warning "  $($r.DisplayName) [profile: $($r.Profile)]"
        }
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_bdf3488a7845a3ea' -Arguments @{ hostServicePort = "$hostServicePort" })
        # A Block rule wins over the Allow rule just ensured, and removing one
        # pushed by policy is not this process's call, so the status port stays
        # closed to the LAN until an operator or their admin acts.
        $unmet.Add((Format-YurunaOperatorMessage -Key 'runner.operator_025b1d211de4d9b7' -Arguments @{ hostServicePort = "$hostServicePort" }))
    }

    # --- REGION: Host metrics exporter
    # See https://yuruna.link/4213a0b3-0079
    if (-not (Get-Command Set-YurunaHostMetricsExporter -ErrorAction SilentlyContinue)) {
        Import-Module (Join-Path $PSScriptRoot 'Test.HostMetricsExporter.psm1') -DisableNameChecking
    }
    $metricsScrapeIP = ''
    if (Test-Path -LiteralPath $configPath) {
        try {
            $metricsConfig = Get-YurunaConfigContent -ID test-config -Path $configPath -ThrowOnError
            if ($metricsConfig.vmStart -and $metricsConfig.vmStart.cachingProxyIPAddress) {
                $metricsScrapeIP = "$($metricsConfig.vmStart.cachingProxyIPAddress)".Trim()
            }
        } catch {
            Write-Verbose "test.config.yml parse failed: $($_.Exception.Message)"
        }
    }
    if ((Set-YurunaHostMetricsExporter -ConfigIP $metricsScrapeIP -EnvIP $env:YURUNA_CACHING_PROXY_SERVICE_IP).Changed) { $changed = $true }

    # --- REGION: Host clock
    # Guests inherit this clock from their virtual RTC at power-on; see
    # Sync-WindowsHostClock for what a drifting one does to them.
    $clock = Sync-WindowsHostClock
    if ($clock.Succeeded) {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_bde543092a1bb8a4' -Arguments @{ message = "$($clock.Message)" })
        $changed = $true
    } else {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_51cb27fe73da4e73' -Arguments @{ message = "$($clock.Message)" })
        $unmet.Add((Format-YurunaOperatorMessage -Key 'runner.operator_c95d4cb31f7e15f2'))
    }

    # Display/text scale = 100% (HKCU per-monitor DPI, system DPI, Win11
    # TextScaleFactor) is the persisted backstop for the opt-in virtual
    # display's live CCD scale enforcement (Set-YurunaDisplayCloneAndResolution).
    # Apply it only when YURUNA_VIRTUAL_DISPLAY is truthy, so with the feature
    # off the host's scaling is left untouched -- matching the same gate in
    # Install-YurunaVirtualDisplay. See docs/host-hyperv.md.
    if (Test-YurunaVirtualDisplayEnabled) {
        if (Set-YurunaDisplayScale100) { $changed = $true }
    } else {
        Write-Verbose "Display/text scale enforcement skipped (YURUNA_VIRTUAL_DISPLAY not set to true)."
    }

    # The opt-in virtual display is NOT attached here. When set,
    # YURUNA_VIRTUAL_DISPLAY makes it a per-cycle surface (a KVM switch can
    # drop the physical monitor mid-run, so the monitor census must be
    # re-evaluated every cycle, not once at enable time): Initialize-HostDisplay
    # invokes Install-YurunaVirtualDisplay at the start of each cycle, and
    # Remove-HostDisplay tears it down during Remove-TestVM. See
    # docs/host-hyperv.md.

    if ($changed) {
        Write-Information ""
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_d20e469ddee7bf32')
        Write-Information "  Assert-HostConditionSet -HostPlatform 'host.windows.hyper-v'"
    }

    # A preview changed nothing, so it has nothing to report as unmet: the
    # ShouldProcess-gated blocks above never ran and the probe-only branches
    # describe a host this run did not attempt to fix.
    if ($WhatIfPreference) { return 0 }

    if ($unmet.Count -gt 0) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_e02f5f51fe94b8cb' -Arguments @{ count = "$($unmet.Count)"; join = "$($unmet -join ', ')" })
    }
    return $unmet.Count
}

function Sync-WindowsHostClock {
    <#
    .SYNOPSIS
    Put the host clock back under NTP discipline: W32Time to Automatic,
    started, and resynchronized. Returns @{ Succeeded; Message }.

    .DESCRIPTION
    Hyper-V seeds every guest's virtual RTC from this clock at power-on.
    W32Time ships trigger-started: on a lab host that never joins a domain
    it can sit stopped for weeks, long enough to drift by hours. What a
    drifted clock then does to a guest:
    https://yuruna.link/42d38664-001a

    Reports rather than throws. Every step here needs Administrator, and
    a caller has to be free to carry on with a warning when it does not
    have it -- there is no way to acquire it in-process.

    .OUTPUTS
    [hashtable] Succeeded (bool), Message (string).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param()

    if (-not $IsWindows) {
        return @{ Succeeded = $false; Message = (Format-YurunaOperatorMessage -Key 'runner.operator_35d5afdbb117286d') }
    }
    $manual = (Format-YurunaOperatorMessage -Key 'runner.operator_4a166764452f6255')
    $timeSvc = Get-Service -Name W32Time -ErrorAction SilentlyContinue
    if (-not $timeSvc) {
        return @{ Succeeded = $false; Message = (Format-YurunaOperatorMessage -Key 'runner.operator_fae243e03122adf1') }
    }

    $steps = @()
    try {
        if ($timeSvc.StartType -ne 'Automatic') {
            if ($PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_e49ec440a1a060bf' -Arguments @{ startType = "$($timeSvc.StartType)" }), (Format-YurunaOperatorMessage -Key 'runner.operator_e3274d8030cf75c8'))) {
                Set-Service -Name W32Time -StartupType Automatic -ErrorAction Stop
                $steps += 'startup type -> Automatic'
            }
        }
        if ($timeSvc.Status -ne 'Running') {
            if ($PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_3e4bce529537a12a'), 'Start')) {
                Start-Service -Name W32Time -ErrorAction Stop
                $steps += 'service started'
            }
        }
    } catch {
        return @{ Succeeded = $false; Message = (Format-YurunaOperatorMessage -Key 'runner.operator_d9a2d2bf22d15adf' -Arguments @{ message = "$($_.Exception.Message)"; manual = "$manual" }) }
    }

    if (-not $PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_ab78290b0162b326'), (Format-YurunaOperatorMessage -Key 'runner.operator_5a198f884eed15db'))) {
        return @{ Succeeded = $false; Message = 'Skipped (WhatIf).' }
    }
    $resyncOut = & w32tm /resync /force 2>&1
    if ($LASTEXITCODE -ne 0) {
        return @{ Succeeded = $false; Message = (Format-YurunaOperatorMessage -Key 'runner.operator_5ee21a55ab02bc48' -Arguments @{ trim = "$(($resyncOut | Out-String).Trim())"; manual = "$manual" }) }
    }
    $steps += 'resynchronized'
    return @{ Succeeded = $true; Message = "W32Time: $($steps -join ', ')." }
}

function Assert-WindowsHostConditionSet {
    <#
    .SYNOPSIS
    Single gate for Windows prerequisites: Administrator elevation,
    Hyper-V service, screen/lock timeouts. Returns $true on non-Windows
    or when all pass; $false with diagnostics on failure. Also reports
    the host clock -- warn-only, never a reason to refuse.
    #>
    param([string]$HostPlatform)
    $script:HostConditionFailure = $null
    if ($HostPlatform -ne "host.windows.hyper-v") { return $true }

    # --- REGION: Elevation check
    if (-not (Assert-Elevation -HostPlatform $HostPlatform)) {
        $script:HostConditionFailure = [pscustomobject]@{ Condition = 'elevation'; Detail = '' }
        return $false
    }

    # --- REGION: Hyper-V management service must be running
    $svc = Get-Service -Name vmms -ErrorAction SilentlyContinue
    if (-not $svc -or $svc.Status -ne 'Running') {
        $script:HostConditionFailure = [pscustomobject]@{ Condition = 'hypervisor-service'; Detail = "vmms=$(if ($svc) { $svc.Status } else { 'absent' })" }
        Write-Warning "========"
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_f5be34e2fa47f964')
        Write-Warning ""
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_21bf544607a3ab53')
        Write-Warning "   pwsh .\framework\host\windows.hyper-v\Enable-TestAutomation.ps1"
        Write-Warning ""
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_66fd4994ecae1b26')
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_7dc2dfdbe7267514')
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_f65262da9eead076')
        Write-Warning "========"
        return $false
    }

    # --- REGION: Screen lock / display timeout -- warn if display will turn off
    try {
        $displayIdle = Read-WindowsPowerSetting -Subgroup 'SUB_VIDEO' -Setting 'VIDEOIDLE'
        $seconds = if ($displayIdle) { $displayIdle.Ac } else { $null }
        if ($null -eq $seconds) {
            Write-Warning 'Display timeout could not be read from powercfg.'
            $script:HostConditionFailure = [pscustomobject]@{ Condition = 'display-timeout'; Detail = 'VIDEOIDLE unreadable' }
            return $false
        }
        if ($null -ne $seconds) {
            if ($seconds -ne 0) {
                $script:HostConditionFailure = [pscustomobject]@{ Condition = 'display-timeout'; Detail = "VIDEOIDLE=$seconds" }
                $minutes = [math]::Round($seconds / 60)
                Write-Warning "========"
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_a19fdf9bda60abcf' -Arguments @{ minutes = "$minutes" })
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_f44f9e8f23d222ee')
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_6463c7679f7ee09e')
                Write-Warning ""
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_21bf544607a3ab53')
                Write-Warning "   pwsh .\framework\host\windows.hyper-v\Enable-TestAutomation.ps1"
                Write-Warning "========"
                return $false
            }
        }
    } catch {
        # A read that threw is as undetermined as one that returned nothing.
        Write-Warning "Display timeout could not be read from powercfg: $($_.Exception.Message)"
        $script:HostConditionFailure = [pscustomobject]@{ Condition = 'display-timeout'; Detail = 'VIDEOIDLE unreadable' }
        return $false
    }

    # --- REGION: Lock screen timeout -- warn if machine will lock
    try {
        $lockTimeoutSeconds = $null
        $regProps = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -ErrorAction SilentlyContinue
        if ($regProps -and $regProps.PSObject.Properties.Name -contains 'InactivityTimeoutSecs') {
            $lockTimeoutSeconds = $regProps.InactivityTimeoutSecs
        }
        if ($lockTimeoutSeconds -and $lockTimeoutSeconds -gt 0) {
            $script:HostConditionFailure = [pscustomobject]@{ Condition = 'lock-timeout'; Detail = "InactivityTimeoutSecs=$lockTimeoutSeconds" }
            Write-Warning "========"
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_09bf54ad310b792e' -Arguments @{ lockTimeoutSeconds = "$lockTimeoutSeconds" })
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_dbbaafd4998deae3')
            Write-Warning ""
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_21bf544607a3ab53')
            Write-Warning "   pwsh .\framework\host\windows.hyper-v\Enable-TestAutomation.ps1"
            Write-Warning "========"
            return $false
        }
    } catch {
        Write-Debug "Lock screen timeout check failed: $_"
    }

    # --- REGION: Host clock drift warning
    # See https://yuruna.link/42d38664-001a
    # Warn-only and once per cycle: the repair needs a privilege this process
    # cannot ask for, so a drifted host runs and says so rather than refusing
    # every cycle until an operator notices.
    Write-HostClockDriftWarning -HostPlatform $HostPlatform

    return $true
}

function Get-WindowsHostConditionFailure {
    <#
    .SYNOPSIS
    The condition the last Assert-WindowsHostConditionSet refused on, or $null
    after a pass; the host-condition provider's Failure reader.
    .OUTPUTS
    [pscustomobject] Condition, Detail.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()
    return $script:HostConditionFailure
}

function Get-WindowsUplinkVerdictRemedy {
    <#
    .SYNOPSIS
    One sentence of operator remedy for an External-vSwitch uplink verdict.
    .DESCRIPTION
    Each verdict names a different physical or configuration fault, and the
    action that clears one does nothing for the others -- so the report carries
    the matching remedy rather than a single generic "check the network". Kept
    beside the probe so a new verdict cannot ship without its remedy.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Verdict,
        [Parameter(Mandatory)][string]$SwitchName
    )
    switch ($Verdict) {
        'not-external' {
            return "Remedy: '$SwitchName' is an Internal/Private switch, which has no path to the LAN. Recreate it as External against a wired NIC, or point the guests at a switch that is."
        }
        'uplink-missing' {
            return "Remedy: '$SwitchName' carries no adapter binding. From a console, bind it to a wired NIC: Set-VMSwitch -Name '$SwitchName' -NetAdapterName <adapter>."
        }
        'uplink-down' {
            return "Remedy: the NIC behind '$SwitchName' is not Up. Check the cable, the switch port, and Get-NetAdapter for a disabled or renegotiating adapter."
        }
        'management-os-detached' {
            return "Remedy: the host has no 'vEthernet ($SwitchName)' adapter, so it is not on its own bridge. From a console: Set-VMSwitch -Name '$SwitchName' -AllowManagementOS `$true (this briefly re-plumbs the NIC, so run it where you can reach the machine physically)."
        }
        'management-os-unaddressed' {
            return "Remedy: 'vEthernet ($SwitchName)' holds no usable IPv4. Check DHCP on that segment and whether the port is authenticated (802.1X leaves the link Up while forwarding nothing)."
        }
        default {
            return "Remedy: inspect '$SwitchName' with Get-VMSwitch and Get-NetAdapter from an elevated console."
        }
    }
}

function Test-WindowsGuestNetworkHealth {
    <#
    .SYNOPSIS
    Report which network path this Hyper-V host can still give a guest.
    Returns a record; Healthy is $false ONLY when there is no path at all.

    .DESCRIPTION
    A Hyper-V vSwitch object outlives its uplink binding across a host
    reboot, so the object's survival is not evidence that the bridge
    still carries traffic. Guests attach to it, come up with no carrier,
    and fail one after another while the host itself is online and every
    other host condition passes -- a fault whose only symptom is a fleet
    of identical guest failures a quarter of an hour later. This asks the
    question no other host check asks (can a guest created right now
    reach anything) once, at cycle start.

    Reports; it does not refuse. A host with a usable Hyper-V external switch OR
    a Default Switch address has a working topology -- the Default Switch
    is NAT + DHCP, the permanent steady state of every Wi-Fi host here --
    so the cycle runs on whichever it has and says which one it got.
    Healthy is $false only for the single state in which every guest is
    guaranteed to fail identically: no viable External path AND no
    Default Switch address.

    Fail-open at every step. A host where the probes cannot run -- not
    Windows, no Hyper-V/Net* cmdlets, no uplink classifier loaded, a
    throw -- reports healthy with path 'unknown'. An unevaluable host is
    not a broken one, and darkening an unattended machine needs proof.

    .PARAMETER HostPlatform
    Host identifier supplied by the registry dispatch. Anything other
    than host.windows.hyper-v returns the unevaluated healthy record.

    .OUTPUTS
    [hashtable] Healthy (bool), Degraded (bool), Path ('external' |
    'default-switch' | 'none' | 'unknown'), Verdicts (array of
    @{ Switch; Verdict }), Reason (string).
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([string]$HostPlatform = 'host.windows.hyper-v')

    $record = @{
        Healthy  = $true
        Degraded = $false
        Path     = 'unknown'
        Verdicts = @()
        Reason   = ''
    }

    if ($HostPlatform -and $HostPlatform -ne 'host.windows.hyper-v') {
        $record.Reason = (Format-YurunaOperatorMessage -Key 'runner.operator_fec95ecce649b320' -Arguments @{ hostPlatform = "$HostPlatform" })
        return $record
    }
    if (-not $IsWindows) {
        $record.Reason = (Format-YurunaOperatorMessage -Key 'runner.operator_b50547961ef89534')
        return $record
    }
    if (-not (Get-Command Get-VMSwitch -ErrorAction SilentlyContinue) -or
        -not (Get-Command Get-NetIPAddress -ErrorAction SilentlyContinue)) {
        $record.Reason = (Format-YurunaOperatorMessage -Key 'runner.operator_5b4220329251da21')
        return $record
    }

    try {
        # A Wi-Fi (802.11) or USB uplink cannot carry a bridged guest MAC, so
        # those hosts run every cycle on the Default Switch by design. Their
        # External switches are not the path the guests take, so classifying
        # them would only report on a topology nobody is using.
        $notBridgeable = $false
        if (Get-Command Test-WindowsUplinkNotBridgeable -ErrorAction SilentlyContinue) {
            $notBridgeable = [bool](Test-WindowsUplinkNotBridgeable)
        }

        $externalViable  = $false
        $externalPending = $false
        $verdicts        = @()
        if (-not $notBridgeable) {
            $externalSwitch = @(Get-VMSwitch -ErrorAction SilentlyContinue |
                Where-Object { $_.SwitchType -eq 'External' })
            if ($externalSwitch.Count -eq 0) {
                # No External switch yet is not a fault: the driver creates one
                # on demand the first time a guest asks for a bridged path.
                $externalViable  = $true
                $externalPending = $true
            }
            # See https://yuruna.link/4213a0b3-007a
            $classifier = Get-Command Test-YurunaExternalSwitchUplink -ErrorAction SilentlyContinue
            foreach ($sw in $externalSwitch) {
                $verdict = 'unknown'
                if ($classifier) {
                    $verdict = "$(& $classifier -SwitchName $sw.Name)"
                    if (-not $verdict) { $verdict = 'unknown' }
                }
                $verdicts += @{ Switch = [string]$sw.Name; Verdict = $verdict }
                if ($verdict -in @('healthy', 'unknown')) {
                    $externalViable = $true
                } else {
                    $record.Degraded = $true
                    Write-Information ((Format-YurunaOperatorMessage -Key 'runner.operator_25c718fca36ba33c' -Arguments @{ name = "$($sw.Name)"; verdict = "$verdict"; name2 = [string]((Get-WindowsUplinkVerdictRemedy -Verdict $verdict -SwitchName $sw.Name)) }))
                }
            }
        }
        $record.Verdicts = $verdicts

        $defaultSwitchIP = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.InterfaceAlias -like '*Default Switch*' } |
            Select-Object -First 1

        if ($externalViable) {
            $record.Path = 'external'
            $record.Reason = if ($externalPending) {
                (Format-YurunaOperatorMessage -Key 'runner.operator_ee55e336902ccaa1')
            } else {
                (Format-YurunaOperatorMessage -Key 'runner.operator_8df0c05badd86279')
            }
        } elseif ($defaultSwitchIP) {
            $record.Path = 'default-switch'
            $record.Reason = if ($notBridgeable) {
                (Format-YurunaOperatorMessage -Key 'runner.operator_3ab94b401b1ddd7f' -Arguments @{ ipAddress = "$($defaultSwitchIP.IPAddress)" })
            } else {
                (Format-YurunaOperatorMessage -Key 'runner.operator_12b817c88dcdf727' -Arguments @{ ipAddress = "$($defaultSwitchIP.IPAddress)" })
            }
        } else {
            $record.Path     = 'none'
            $record.Healthy  = $false
            $record.Degraded = $true
            $record.Reason   = (Format-YurunaOperatorMessage -Key 'runner.operator_a85f2b132cd2973e')
        }
    } catch {
        $record.Healthy  = $true
        $record.Degraded = $false
        $record.Path     = 'unknown'
        $record.Verdicts = @()
        $record.Reason   = (Format-YurunaOperatorMessage -Key 'runner.operator_b545ce6374221d59' -Arguments @{ message = "$($_.Exception.Message)" })
    }
    return $record
}

function Test-WindowsHostMinimum {
    <#
    .SYNOPSIS
        Hyper-V quick-check for [Test-HostRequirement] (Administrator
        elevation + vmms service). Emits actionable warnings on failure
        and returns $false; emits nothing and returns $true when both
        conditions are met.
    .DESCRIPTION
        Lighter than Assert-WindowsHostConditionSet (which also gates
        on display timeout / lock screen) -- this exists for one-off
        operator helpers (Remove-TestVM.ps1 etc.) where the
        screen-lock check would be a false positive during interactive
        maintenance.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()
    $ok = $true
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]'Administrator')
    if (-not $isAdmin) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_574da1edda3ad2a0')
        $ok = $false
    }
    $svc = Get-Service -Name vmms -ErrorAction SilentlyContinue
    if (-not $svc) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_0f5a121afdec7904')
        $ok = $false
    } elseif ($svc.Status -ne 'Running') {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_54a435c1056986c3')
        $ok = $false
    }
    return $ok
}

# Anti-virus minifilters are allocated altitudes 320000-329998 by Microsoft, so
# a filter's altitude identifies it as a scanner without naming a vendor. Any
# product that registers correctly lands here; one that does not is not
# something this report can discover anyway.
$script:AntiVirusAltitudeMin = 320000
$script:AntiVirusAltitudeMax = 329998

function Get-WindowsVhdxFilterProfile {
    <#
    .SYNOPSIS
    Raw reading of what sits between a guest's VHDX writes and the disk:
    file system filters on the volume, the registered anti-virus products, and
    the shadow-copy area competing for the same writes.
    .DESCRIPTION
    Reads only; every decision is left to Get-WindowsVhdxFilterIssue so the
    rule can be exercised on a machine that has none of this.

    Each probe is independently guarded. A host where fltmc is unavailable
    still reports its anti-virus products, and one where WMI refuses the
    Security Center namespace still reports its filters -- a single missing
    reading must not collapse the whole section to "unknown".
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $prof = @{
        VhdxPath        = $null
        VhdxVolume      = $null
        Filters         = @()
        AntiVirus       = @()
        DefenderPassive = $null
        Exclusions      = @()
        ExclusionExtensions = @()
        ExclusionProcesses = @()
        ShadowUsedBytes = $null
        ShadowMaxBytes  = $null
        ShadowCount     = $null
        Errors          = @()
    }

    try {
        $prof.VhdxPath = (Hyper-V\Get-VMHost -ErrorAction Stop).VirtualHardDiskPath
        if ($prof.VhdxPath) {
            $qualifier = Split-Path -Qualifier $prof.VhdxPath -ErrorAction SilentlyContinue
            if ($qualifier) { $prof.VhdxVolume = $qualifier }
        }
    } catch { $prof.Errors += "VHDX path: $($_.Exception.Message)" }

    # fltmc prints a fixed-width table; the altitude is the second column and
    # is the only field this rule needs, so parse defensively rather than
    # depending on the whole row shape.
    if ($prof.VhdxVolume) {
        try {
            $raw = & fltmc.exe instances -v $prof.VhdxVolume 2>&1
            if ($LASTEXITCODE -eq 0) {
                foreach ($line in @($raw)) {
                    if ($line -match '^\s*(\S+)\s+([0-9]+(?:\.[0-9]+)?)\s') {
                        $prof.Filters += @{ Name = $Matches[1]; Altitude = [double]$Matches[2] }
                    }
                }
            } else {
                $prof.Errors += "fltmc returned $LASTEXITCODE (elevation is required to list instances)"
            }
        } catch { $prof.Errors += "fltmc: $($_.Exception.Message)" }
    }

    try {
        foreach ($av in @(Get-CimInstance -Namespace root/SecurityCenter2 -ClassName AntiVirusProduct -ErrorAction Stop)) {
            $prof.AntiVirus += $av.displayName
        }
    } catch { $prof.Errors += "Security Center: $($_.Exception.Message)" }

    # Defender in passive mode still has a filter attached but is not the
    # scanner, so its exclusion list says nothing about what is actually
    # inspecting the VHDX. The two readings only mean something together.
    try {
        $mp = Get-MpComputerStatus -ErrorAction Stop
        $prof.DefenderPassive = ($mp.AMRunningMode -ne 'Normal') -or (-not $mp.RealTimeProtectionEnabled)
    } catch { $prof.Errors += "Defender status: $($_.Exception.Message)" }

    # An unreadable exclusion list is not an error worth reporting: where a
    # third-party product owns real-time scanning, Defender's list says
    # nothing about coverage either way, so the rule already treats an empty
    # one as "not excluded" rather than as a failure.
    try {
        $preferences = Get-MpPreference -ErrorAction Stop
        $prof.Exclusions = @($preferences.ExclusionPath)
        $prof.ExclusionExtensions = @($preferences.ExclusionExtension)
        $prof.ExclusionProcesses = @($preferences.ExclusionProcess)
    } catch { Write-Debug "Defender exclusion list read failed: $_" }

    try {
        $volume = Get-CimInstance Win32_Volume -Filter "DriveLetter='$($prof.VhdxVolume)'" -ErrorAction Stop
        if ($volume -and $volume.DeviceID) {
            $volumeID = [string]$volume.DeviceID
            $prof.ShadowCount = @(Get-CimInstance Win32_ShadowCopy -ErrorAction Stop |
                Where-Object { $_.VolumeName -eq $volumeID }).Count
            $prof.ShadowUsedBytes = [int64]0
            $prof.ShadowMaxBytes = [int64]0
            foreach ($storage in @(Get-CimInstance Win32_ShadowStorage -ErrorAction Stop)) {
                $storageVolume = if ($storage.Volume -is [string]) { [string]$storage.Volume } else { [string]$storage.Volume.DeviceID }
                if ($storageVolume -eq $volumeID -or $storageVolume.Replace('\\', '\').Contains($volumeID)) {
                    $prof.ShadowUsedBytes += [int64]$storage.UsedSpace
                    $prof.ShadowMaxBytes += [int64]$storage.MaxSpace
                }
            }
        }
    } catch { $prof.Errors += "Shadow copies: $($_.Exception.Message)" }

    return $prof
}

function Get-WindowsVhdxFilterIssue {
    <#
    .SYNOPSIS
    Whether anything between a guest's VHDX and the disk is likely to be
    charging the guest's install phase, decided from a profile hashtable.
    .DESCRIPTION
    A pure function of the profile, so the rule is testable without Hyper-V,
    without an anti-virus product, and without elevation.

    Three outcomes, not two. "No filters found" is Unknown rather than Clean:
    listing instances needs elevation, and an unelevated report that said
    "clean" would be asserting the opposite of what it measured.

    WARN-shaped by construction. A scanner on the VHDX volume is a legitimate
    configuration on a machine that is also somebody's laptop, and the harness
    has no business refusing to run over it -- but it is invisible from inside
    the guest, where the cost lands as a slow install and an expired step
    budget that names the guest instead.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][hashtable]$FilterProfile)

    $issues = @()

    if (-not $FilterProfile.VhdxPath) {
        return @{ Status = 'Unknown'; Issue = @(); Detail = (Format-YurunaOperatorMessage -Key 'runner.operator_5a576784a1b51113') }
    }
    # Drop empty entries before counting. @($null) has one element, so a
    # profile whose filter reading came back null would otherwise count as
    # "one filter, none of them scanners" and report the volume clean --
    # the exact false all-clear the Unknown state exists to prevent.
    $filters = @($FilterProfile.Filters | Where-Object { $_ -and $null -ne $_.Altitude })
    if ($filters.Count -eq 0) {
        return @{ Status = 'Unknown'; Issue = @(); Detail = (Format-YurunaOperatorMessage -Key 'runner.operator_256dd2d9eb1d3160' -Arguments @{ vhdxVolume = "$($FilterProfile.VhdxVolume)" }) }
    }

    $scanners = @($filters | Where-Object {
        $_.Altitude -ge $script:AntiVirusAltitudeMin -and $_.Altitude -le $script:AntiVirusAltitudeMax
    })

    if ($scanners.Count -gt 0) {
        $names = ($scanners | ForEach-Object { "$($_.Name) (altitude $($_.Altitude))" }) -join ', '
        $issues += (Format-YurunaOperatorMessage -Key 'runner.operator_3eb81d6ae5a943dd' -Arguments @{ vhdxVolume = "$($FilterProfile.VhdxVolume)"; vhdxPath = "$($FilterProfile.VhdxPath)"; names = "$names" })

        # Check Defender path, extension and process exclusions. Third-party
        # scanner exclusions are not readable here, so their coverage remains
        # unknown rather than assumed either way.
        $vhdxPath = ([string]$FilterProfile.VhdxPath).TrimEnd('\', '/')
        $covered = @($FilterProfile.Exclusions | Where-Object {
            if (-not $_) { return $false }
            $exclusion = ([string]$_).TrimEnd('\', '/')
            $vhdxPath.Equals($exclusion, [StringComparison]::OrdinalIgnoreCase) -or
                $vhdxPath.StartsWith($exclusion + '\', [StringComparison]::OrdinalIgnoreCase) -or
                $vhdxPath.StartsWith($exclusion + '/', [StringComparison]::OrdinalIgnoreCase)
        })
        $covered += @($FilterProfile.ExclusionExtensions | Where-Object { ([string]$_).TrimStart('.') -in @('vhdx', 'avhdx') })
        $covered += @($FilterProfile.ExclusionProcesses | Where-Object { ([string]$_ -split '[\\/]')[-1] -in @('vmwp.exe', 'vmms.exe') })
        if ($covered.Count -eq 0) {
            $issues += (Format-YurunaOperatorMessage -Key 'runner.operator_f5a443dafafef278')
        }
    }

    if ($FilterProfile.ShadowUsedBytes -and $FilterProfile.ShadowUsedBytes -gt 0) {
        $usedGb = [math]::Round($FilterProfile.ShadowUsedBytes / 1GB, 1)
        $maxGb  = if ($FilterProfile.ShadowMaxBytes) { [math]::Round($FilterProfile.ShadowMaxBytes / 1GB, 1) } else { $null }
        $span   = if ($maxGb) { "$usedGb GB of a $maxGb GB area" } else { "$usedGb GB" }
        $issues += (Format-YurunaOperatorMessage -Key 'runner.operator_eb14a9e26aa5a3cf' -Arguments @{ span = "$span"; shadowCount = "$($FilterProfile.ShadowCount)" })
    }

    if ($issues.Count -eq 0) {
        return @{ Status = 'Clean'; Issue = @(); Detail = (Format-YurunaOperatorMessage -Key 'runner.operator_b48d71da6d030cfe' -Arguments @{ vhdxPath = "$($FilterProfile.VhdxPath)" }) }
    }
    return @{ Status = 'Issue'; Issue = $issues; Detail = '' }
}

function Initialize-WindowsHostMetricsExporter {
    <#
    .SYNOPSIS
        Bring this host's metrics exporter into existence on the unattended
        cycle path: install it when it is missing, then set the collectors,
        port and firewall rule the host publishes. Returns a status record and
        never throws.
    .DESCRIPTION
        This is privileged repair on an unattended loop, which the harness
        otherwise refuses to do -- and the reason it refuses is worth being
        precise about, because it does not apply here. The objection is to a
        repair that has to ASK for its privilege: a loop that stops on a
        credential prompt nobody is present to answer is a hang, and that is
        the shape of every host-clock fix (a sudo password on two of the three
        host platforms). This repair never asks. On host.windows.hyper-v the
        condition gate's first act is Assert-Elevation and it refuses the cycle
        outright when that fails, so anything reached after the gate already
        holds Administrator; the install is driven with interactivity disabled
        and its agreements pre-accepted; and it runs under a timeout, so even a
        package manager that ignored all of that could not hold the cycle. No
        provider is registered for macOS or Linux, where the same work would
        have to ask.

        Registration alone does not prove readiness. Existing services also
        converge their collectors, listener and scrape-scoped firewall rule;
        package upgrades and firewall changes can otherwise strand telemetry
        permanently. Convergence runs under a separate process bound, and a
        healthy service is never rewritten or restarted.

        The bound on one attempt and the spacing between attempts both belong to
        Install-YurunaHostMetricsExporter and are not restated here. A bound
        that two functions each believe they own is a bound neither enforces.

        Never a failure, in any outcome. An endpoint whose whole purpose is to
        explain why a host refused a guest must not become a new reason for one
        to be refused, and a host reported degraded over missing telemetry --
        on a machine provisioning its guests perfectly -- is what teaches an
        operator to stop reading the degraded state that matters.
    .PARAMETER ConfigPath
        test.config.yml, read only for the scrape source that scopes the
        firewall rule.
    .OUTPUTS
        [pscustomobject] Status, Reason. Status is one of Present, Installed,
        Throttled, Unavailable, Failed, Skipped.
    .EXAMPLE
        Initialize-WindowsHostMetricsExporter
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string]$ConfigPath = (Get-YurunaConfigPath -ID test-config)
    )
    if (-not $IsWindows) {
        return [pscustomobject]@{ Status = 'Skipped'; Reason = (Format-YurunaOperatorMessage -Key 'runner.operator_7da85baa92a16593') }
    }
    try {
        if (-not (Get-Command Install-YurunaHostMetricsExporter -ErrorAction SilentlyContinue)) {
            Import-Module (Join-Path -Path $PSScriptRoot -ChildPath 'Test.HostMetricsExporter.psm1') -DisableNameChecking
        }
        $install = Install-YurunaHostMetricsExporter -Confirm:$false
        $reason = "$($install.Reason)"
        switch ("$($install.Outcome)") {
            'already-present'   { }
            'skipped-throttled' { return [pscustomobject]@{ Status = 'Throttled'; Reason = $reason } }
            'skipped-whatif'    { return [pscustomobject]@{ Status = 'Skipped'; Reason = $reason } }
            'not-applicable'    { return [pscustomobject]@{ Status = 'Skipped'; Reason = $reason } }
            'unavailable'       { return [pscustomobject]@{ Status = 'Unavailable'; Reason = $reason } }
            'installed'         { }
            default             { return [pscustomobject]@{ Status = 'Failed'; Reason = $reason } }
        }

        # Acquisition is decided above. Drift repair must also reach existing
        # services without starting another install or blocking the runner.
        $scrapeIP = ''
        if ($ConfigPath -and (Test-Path -LiteralPath $ConfigPath)) {
            try {
                $metricsConfig = Get-YurunaConfigContent -ID test-config -Path $ConfigPath -ThrowOnError
                if ($metricsConfig.vmStart -and $metricsConfig.vmStart.cachingProxyIPAddress) {
                    $scrapeIP = "$($metricsConfig.vmStart.cachingProxyIPAddress)".Trim()
                }
            } catch {
                Write-Verbose "test.config.yml parse failed: $($_.Exception.Message)"
            }
        }
        $converged = Set-YurunaHostMetricsExporter -ConfigIP $scrapeIP -EnvIP $env:YURUNA_CACHING_PROXY_SERVICE_IP -SkipInstall -TimeoutSeconds 60 -Confirm:$false
        if (-not $converged.Ensured) { return [pscustomobject]@{ Status = 'Failed'; Reason = [string]$converged.Message } }
        $status = if ($install.Outcome -eq 'already-present') { 'Present' } else { 'Installed' }
        return [pscustomobject]@{ Status = $status; Reason = $reason }
    } catch {
        return [pscustomobject]@{ Status = 'Failed'; Reason = (Format-YurunaOperatorMessage -Key 'runner.operator_255019e79dd813a4' -Arguments @{ message = "$($_.Exception.Message)" }) }
    }
}

Export-ModuleMember -Function Initialize-WindowsHostMetricsExporter
Export-ModuleMember -Function Set-WindowsHostConditionSet, Assert-WindowsHostConditionSet, Get-WindowsHostConditionFailure, Test-WindowsHostMinimum, Test-WindowsGuestNetworkHealth, Sync-WindowsHostClock, Install-YurunaVirtualDisplay, Remove-YurunaVirtualDisplay, Set-YurunaDisplayCloneAndResolution, Set-YurunaDisplayScale100, Test-YurunaVirtualDisplayEnabled, Get-WindowsDisplayScaleSetting, Get-WindowsDisplayScaleIssue, Get-WindowsVhdxFilterProfile, Get-WindowsVhdxFilterIssue
