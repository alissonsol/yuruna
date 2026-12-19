<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42008bcd-66da-4584-84a4-c4454a7f8958
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS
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
    Stop the cache VM and remove its private disk or bundle.
.DESCRIPTION
    Clears the persisted address and releases only this service's port forwards.
    Keeps the saved password and the shared base image for the next start.
    See https://yuruna.link/42e220c4-0008.
.PARAMETER VMName
    Name of the cache VM. Default: yuruna-caching-proxy-service.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Position = 0)]
    [string]$VMName = "yuruna-caching-proxy-service"
)

# --- REGION: Confirm the service operation
# See https://yuruna.link/42e220c4-0008
if (-not $PSCmdlet.ShouldProcess($VMName, 'Stop and remove the service VM and withdraw its advertisement')) { return }

$global:InformationPreference = "Continue"
$global:ProgressPreference    = "SilentlyContinue"

# --- REGION: Initialize service runtime
# See https://yuruna.link/42fffc2c-000b
# See https://yuruna.link/42162449-0004
# After the preference assignments above on purpose: an explicit level is the
# operator's choice and replaces this script's own default.
Import-Module (Join-Path $PSScriptRoot '../../framework/runner/modules/Test.LogLevel.psm1') -Global -Force -DisableNameChecking
Use-LogLevelFromEnv

# Every refusal below writes its Write-Error with -ErrorAction Continue before
# it exits: under a caller's ErrorActionPreference Stop a bare Write-Error
# would end this script before the exit that reports the code.
# Start-Syzygy's retire step runs this stop that way and reads the refusal
# from the exit code and $?.
if ($VMName -notmatch '^[a-zA-Z0-9._-]+$') {
    Write-Error "Invalid VMName '$VMName'. Only alphanumeric, dot, hyphen, and underscore are allowed." -ErrorAction Continue
    exit 1
}

# --- REGION: Initialize host access
# Canonical path bundle + CachingProxyService module kind (Test.VMUtility,
# Test.CachingProxy, Test.HostContract -- the union every caching-proxy-service
# entry-point script needs).
Import-Module (Join-Path $PSScriptRoot '../../framework/runner/modules/Test.Prelude.psm1') -Global -Force
$paths      = Initialize-YurunaEntryPoint -ScriptRoot $PSScriptRoot -InsideSubfolder
$ModulesDir = $paths.ModulesDir
Initialize-YurunaEntryPointModuleSet -For CachingProxyService -ModulesDir $ModulesDir

# Auto-relaunch under sg libvirt on host.ubuntu.kvm when this shell's
# group set is stale -- Stop-CacheVM on Linux calls virsh destroy /
# undefine on the cache VM. No-op elsewhere.
Invoke-LibvirtGroupReExecIfNeeded -HostPlatform (Get-HostPlatform) -ScriptPath $PSCommandPath -BoundParameters $PSBoundParameters

# --- REGION: Record the stop intent
# See https://yuruna.link/42e220c4-0008
Import-Module (Join-Path $PSScriptRoot '../../framework/automation/Yuruna.Globalization.psm1') -Global -DisableNameChecking
Import-Module (Join-Path $ModulesDir 'Test.ServiceCensus.psm1') -Global -Force -DisableNameChecking
$serviceOp = Enter-YurunaServiceOperation -Key 'caching-proxy' -VMName $VMName -Operation Stop -Script 'Stop-CacheVM.ps1' -Confirm:$false
if (-not $serviceOp.Proceed) {
    Write-Error $serviceOp.Message -ErrorAction Continue
    exit 1
}
# Every exit below runs the finally at the end of this file, which records the
# result and releases the operation lock even inside a long-lived shell.
$serviceOpResult = 'failed'
$serviceOpFinalState = 'unknown'
try {

# --- REGION: Preflight
# See https://yuruna.link/42e220c4-0008
Write-Output ""
Write-Output "== Step 0: plan -- tear down caching proxy '$VMName' =="
Write-Output "  1. clear any abandoned caching-proxy-service bring-up lock"
Write-Output "  2. wipe machine-wide host proxy config"
Write-Output "  3. remove any host-side port forwarders"
Write-Output "  4. destroy + undefine the cache VM (if registered)"
Write-Output "  5. delete the per-VM disk directory (base image is kept)"

# --- REGION: Prime sudo
$stopProxyReason = if ($IsMacOS) {
    "clear the macOS system HTTP/HTTPS proxy (networksetup)"
} else {
    "wipe machine-wide host proxy config (/etc/environment, apt)"
}
[void](Initialize-SudoCache -Reasons @($stopProxyReason))
Write-Output "  Proceeding unattended (no further prompts)."

# --- REGION: Clear an abandoned caching proxy bring-up lock
# See https://yuruna.link/42e5cdfd-004a
$cpLockRuntimeDir = if ($env:YURUNA_RUNTIME_DIR) { $env:YURUNA_RUNTIME_DIR } else { Join-Path $PSScriptRoot '../../data/runtime' }
if (Get-Command Clear-CachingProxyLock -ErrorAction SilentlyContinue) {
    $cpLockClear = Clear-CachingProxyLock -RuntimeDir $cpLockRuntimeDir
    switch ($cpLockClear.Reason) {
        'no-lock' {
            Write-Output "  No caching-proxy-service bring-up lock to clear."
        }
        'live-foreign' {
            Write-Warning "  A caching-proxy-service bring-up is LIVE in PID $($cpLockClear.HolderPid) -- leaving its lock in place (this teardown is racing that rebuild). Stop that process first if it is not wanted."
        }
        default {
            Write-Output "  Cleared a leftover caching-proxy-service bring-up lock ($($cpLockClear.Reason); recorded PID $($cpLockClear.HolderPid))."
        }
    }
}

# --- REGION: Clear the host proxy
# See https://yuruna.link/42e5cdfd-004b
try {
    Import-Module (Join-Path $PSScriptRoot '../../framework/runner/modules/Test.HostContract.psm1') -Force
    [void](Initialize-YurunaHost -RepoRoot (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))
    [void](Remove-HostProxy -Confirm:$false)
} catch {
    # Transient networksetup error or registry permission glitch:
    # surface as a warning so the user can clean up manually, but
    # don't block the VM teardown from finishing.
    Write-Warning "Remove-HostProxy failed: $($_.Exception.Message). VM teardown will continue."
}

# --- REGION: Clear the cached service address
# Preserve the persistent password while withdrawing the VM's address.
# See https://yuruna.link/42e220c4-0008
Import-Module (Join-Path $PSScriptRoot '../../framework/runner/modules/Test.CachingProxy.psm1') -Global -Force -Verbose:$false
[void](Save-CachingProxyState -IPAddress '' -Confirm:$false)

# --- REGION: Release the host port forwards
# See https://yuruna.link/42e220c4-0008
if ($IsMacOS) {
    $imageHost = 'macos.utm'
    $platform = 'macOS/UTM'
    $registration = 'UTM'
} elseif ($IsWindows) {
    $imageHost = 'windows.hyper-v'
    $platform = 'Windows/Hyper-V'
    $registration = 'Hyper-V'
} elseif ($IsLinux) {
    $imageHost = 'ubuntu.kvm'
    $platform = 'Linux/KVM/libvirt'
    $registration = 'libvirt'
} else {
    Write-Error "Unsupported host. Stop-CacheVM.ps1 runs on macOS (UTM), Windows (Hyper-V), or Linux (KVM/libvirt)." -ErrorAction Continue
    exit 1
}
Write-Output ""
Write-Output "== Stop + delete '$VMName' ($platform) =="

$RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
Import-Module (Join-Path $RepoRoot 'framework/runner/modules/Test.HostContract.psm1') -Force
[void](Initialize-YurunaHost -RepoRoot $RepoRoot)
if ($IsMacOS) {
    $stateDir = Join-Path $HOME ".yuruna/image/caching-proxy-service"
    $hasRootForwarder = $false
    $meIsRoot = $false
    try { $meIsRoot = ((& '/usr/bin/id' -u) -eq '0') } catch { Write-Verbose "id -u check failed, assuming non-root: $_" }
    if (-not $meIsRoot -and (Test-Path $stateDir)) {
        foreach ($pf in (Get-ChildItem -LiteralPath $stateDir -Filter 'forwarder.*.pid' -File -ErrorAction SilentlyContinue)) {
            $fp = (Get-Content $pf.FullName -Raw).Trim()
            if ($fp -as [int]) {
                $owner = ([string](& '/bin/ps' -p $fp -o 'user=' 2>$null)).Trim()
                if ($owner -eq 'root') { $hasRootForwarder = $true; break }
            }
        }
    }
    if ($hasRootForwarder) {
        # A bare `sudo -v` takes the password from /dev/tty, which a closed stdin
        # and -NonInteractive both leave untouched -- so under a captured child it
        # parks the run on a prompt whose text went to a log nobody is watching.
        # Probing instead turns a cold timestamp into an answer the operator can
        # act on, at the cost of leaving one forwarder for them to stop by hand.
        if ($env:YURUNA_NONINTERACTIVE -eq '1') {
            & sudo -n -v 2>$null
            if ($LASTEXITCODE -ne 0) {
                Write-Warning ("  Root-owned legacy forwarder detected and this run is noninteractive, so it cannot be stopped: " +
                               "sudo has no live authorization. Run 'sudo -v' and re-run, or stop it by hand. Continuing without it.")
            }
        } else {
            Import-Module (Join-Path $PSScriptRoot '../../framework/automation/Yuruna.Common.psm1') -Global -DisableNameChecking
            $notice = @('  Root-owned legacy forwarder detected -- stopping it needs sudo (you may be prompted for your password)...')
            if (-not (Request-YurunaSudoAuthorization -Reason 'stop the root-owned legacy port 80 forwarder' -Notice $notice)) {
                Write-Warning "  sudo -v failed -- legacy port 80 forwarder may not be stopped cleanly."
            }
        }
    }
    Write-Output "  Tearing down any legacy host-side forwarders..."
}
[void](Remove-PortForwarding -Owner 'caching-proxy-service' -Confirm:$false)

# --- REGION: Stop the VM
# UTM and KVM stop a registered VM inside Remove-YurunaVM.
$state = Get-VMState -VMName $VMName
if ($state -eq 'absent') {
    Write-Output "  No VM registered with $registration."
} elseif ($IsWindows) {
    Write-Output "  VM found (state: $state) -- stopping and removing..."
    [void](Stop-YurunaVM -VMName $VMName -Force -Confirm:$false)
} elseif ($IsMacOS) {
    Write-Output "  VM registered with UTM -- stopping and deleting..."
} else {
    Write-Output "  VM registered with libvirt -- destroying and undefining..."
}

# --- REGION: Remove the VM and its files
# See https://yuruna.link/42e220c4-0008
# Hyper-V also checks for a safe leftover disk directory after unregistration.
if ($IsWindows -or $state -ne 'absent') {
    [void](Remove-YurunaVM -VMName $VMName -Confirm:$false)
}

# --- REGION: Report the base image
# All extension services on this host reuse the same image.
Import-Module (Join-Path $RepoRoot 'framework/host/modules/Yuruna.Image.psm1') -Force
Write-Output ""
Write-Output "Base image kept at: $((Get-UbuntuExtensionImageInfo -HostPlatform $imageHost).BaseImageFile)"
Write-Output "  (delete manually if you want the next Start-CacheVM.ps1"
Write-Output "   to re-download a fresh cloud image)."

# --- REGION: Verify the final VM state
# Confirmed only by a final reading of absent: a removal that left the VM
# registered is a failed stop, and the stop request still stands.
$serviceOpFinalState = 'unknown'
try { $serviceOpFinalState = [string](Get-VMState -VMName $VMName) } catch { Write-Verbose "final state of '$VMName': $($_.Exception.Message)" }
Write-Output ""
if ($serviceOpFinalState -eq 'absent') {
    $serviceOpResult = 'confirmed'
    Write-Output "Done."
    # Explicit, not a fall-through: the teardown branches call native commands
    # (sudo -n -v, id, ps) that legitimately exit non-zero on a healthy run, and
    # without this the script would report the last one's code as its own.
    exit 0
}
Write-Warning (Format-YurunaOperatorMessage -Key 'runner.service_stop_final_state_unexpected' -Arguments @{
        vmName = $VMName; finalState = $serviceOpFinalState })
exit 1
} finally {
    [void](Exit-YurunaServiceOperation -Context $serviceOp -Result $serviceOpResult -FinalState $serviceOpFinalState -Confirm:$false)
}
