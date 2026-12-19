<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42273fc7-eee1-4ff4-9191-32ad482e41dd
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna pool storage smb nas replication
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

# yuruna pool storage (ypool-nas). See ../../../docs/pool-storage.md#the-model
# and ../../../docs/pool-storage.md#move-mode-the-share-holds-the-only-copy
# for the best-effort design and the move-mode commit order. -- Test.PoolStorage.psm1

# Wall-clock caps (seconds) for the network-touching operations. These are
# BACKSTOPS for a wedged/unreachable NAS, not normal-path budgets: a healthy LAN
# mount + copy finish in well under a second. Copy gets the largest cap because a
# legitimately large (but progressing) cycle folder must not be killed mid-flight;
# rsync additionally carries its own --timeout for precise I/O-stall detection.
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Configuration.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Common.psm1') -Global -DisableNameChecking
$script:PoolStorageMountTimeoutSeconds     = 90
$script:PoolStorageCopyTimeoutSeconds      = 600
$script:PoolStorageSmbCmdletTimeoutSeconds = 60

# The usability probe's own cap, deliberately much shorter than the SMB-cmdlet
# one. The probe exists to catch a mount that no longer answers, and the whole
# point of a wedged mount is that I/O against it never returns -- so the cap IS
# the answer in the common failure, and it is paid on every mount check. 15s is
# long enough that an ordinarily slow NAS is not called dead and short enough
# that a wedged one does not stall a cycle.
$script:PoolStorageProbeTimeoutSeconds = 15

# See https://yuruna.link/4213a0b3-00c1
$script:PoolStorageReserveBytes            = 2GB
$script:PoolStorageCopyHeadroom            = 1.10
$script:PoolStorageProjectionSample        = 5
$script:PoolStorageProjectionFloorBytes    = 1GB

# The bound on waiting for the detached push forwarder to finish reading the
# cycle folder before move mode deletes it (Get-OuterPoolStoragePushWaitSeconds reads
# it). The move phase itself has no overall deadline; each copy is bounded by
# PoolStorageCopyTimeoutSeconds above.
$script:PoolStoragePushDrainWaitSeconds    = 120

# Verbatim reason the last Connect-YurunaPoolStorage attempt failed, so the
# write-path preflight can report WHAT went wrong instead of enumerating every
# cause a mount can have. Written only by Connect; '' means "no failure recorded".
$script:PoolStorageLastMountError = ''

# See https://yuruna.link/4213a0b3-00c2
function Invoke-PoolStorageProcessResult {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter()][string[]]$ArgumentList = @(),
        [Parameter()][int]$TimeoutSeconds = 60
    )
    $result = Invoke-BoundedNativeCommand -FilePath $FilePath -ArgumentList $ArgumentList -TimeoutSeconds $TimeoutSeconds -Environment @{ LC_ALL = 'C' } -MaxCapturedChars 262144
    if ($result.Started -and -not (Test-BoundedNativeResultComplete -Result $result)) { $result.ExitCode = 124 }
    return $result
}

# Exit-code-only wrapper for the call sites that only branch on success/failure.
function Invoke-PoolStorageProcess {
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter()][string[]]$ArgumentList = @(),
        [Parameter()][int]$TimeoutSeconds = 60
    )
    return [int](Invoke-PoolStorageProcessResult -FilePath $FilePath -ArgumentList $ArgumentList -TimeoutSeconds $TimeoutSeconds).ExitCode
}

<#
.SYNOPSIS
Condenses a child's stderr into one appendable clause for an exception message.
.DESCRIPTION
Collapses the multi-line mount/mount.cifs output onto a single line and caps the
length so a pathological child cannot flood the operator's console. Returns ''
for empty stderr, so callers can append it unconditionally.
.PARAMETER StdErr
Raw stderr text from the child; empty and $null are both accepted.
.OUTPUTS
[string] ": <detail>" ready to append, or '' when there was nothing to report.
#>
function Get-PoolStorageProcessErrorDetail {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter()][AllowEmptyString()][AllowNull()][string]$StdErr)
    $t = "$StdErr".Trim()
    if ([string]::IsNullOrWhiteSpace($t)) { return '' }
    $one = (($t -split '\r?\n' | Where-Object { $_.Trim() }) -join '; ').Trim()
    # mount_smbfs echoes back the WHOLE //user:password@server/share URL it was
    # handed, so its diagnostics carry the live SMB password -- and these lines
    # are surfaced to the console, into setup transcripts, and into logs
    # operators paste when asking for help. Redact the credential field before
    # anything can see it; the user and the share stay visible because they are
    # what makes the message diagnosable. The password never appears in the URL
    # unencoded, so this also catches the percent-encoded form.
    $one = [System.Text.RegularExpressions.Regex]::Replace($one, '(//[^/:@\s]+):[^@\s]*@', '$1:***@')
    if ($one.Length -gt 400) { $one = $one.Substring(0, 400) + '...' }
    return ": $one"
}

<#
.SYNOPSIS
True when a `sudo -n` child's stderr is sudo REFUSING to run without a password, rather than the command itself failing. Pure (classifies text).
.DESCRIPTION
sudo exits 1 for "I will not run this unprompted" and mount.cifs exits 1 for its own failures, so only the text separates them -- and getting it wrong sends the operator to fix the credential when the mount never reached the NAS.

The wording depends on WHICH sudo is installed, and both spellings must be recognized on every host because the same script runs on all of them:
  * sudo (C)    "sudo: a password is required", "a terminal is required",
                "no tty present", "may not run"
  * sudo-rs     "sudo: interactive authentication is required"
Ubuntu ships sudo-rs as the default sudo from 25.10 on, so a matcher that knows only the C wording silently stops recognizing refusals as those hosts upgrade -- it never fails loudly, it just starts blaming something else.
.PARAMETER StdErr
Raw stderr from the sudo child; empty and $null are both accepted.
.OUTPUTS
[bool] $true when sudo refused the command.
#>
function Test-PoolStorageSudoRefusal {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter()][AllowEmptyString()][AllowNull()][string]$StdErr)
    if ([string]::IsNullOrWhiteSpace($StdErr)) { return $false }
    return [bool]("$StdErr" -match '(?i)(a password is required|a terminal is required|no tty present|interactive authentication is required|may not run|is not in the sudoers file|not allowed to execute|no askpass)')
}

<#
.SYNOPSIS
The verbatim reason the last Connect-YurunaPoolStorage attempt failed, or '' when the last attempt succeeded (or none has run in this session).
.DESCRIPTION
Connect returns a bare bool because every cycle-path caller only branches on it. That leaves the one line that says WHY on the console as a warning, where a caller composing its own message cannot reach it -- so the caller states a cause instead of reporting one, and a mount that failed on passwordless sudo gets reported as a stale NAS password. This accessor is how a caller reports the actual reason.
#>
function Get-PoolStorageLastMountError {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    return "$script:PoolStorageLastMountError".Trim()
}

<#
.SYNOPSIS
True when this Linux host can mount an SMB share at all -- i.e. the mount.cifs helper from cifs-utils is installed. Returns $true on non-Linux (macOS mount_smbfs and the Windows SMB redirector are built in).
.DESCRIPTION
`mount -t cifs` is not self-contained: mount(8) execs the external /sbin/mount.cifs helper, which ships in cifs-utils and is NOT pulled in by libvirt/qemu. Without it the mount fails with "unknown file system type 'cifs'" and exit 32 -- the SAME exit code an ordinary permission or credential failure produces, so the numeric code alone cannot tell the two apart and the operator gets sent to fix passwordless sudo that was never the problem. Probing for the helper separates "this host is missing a package" from "this mount was rejected" before the mount is attempted.

The helper lives in /sbin (a directory not on an unprivileged PATH on many distros), so the conventional locations are stat'd directly rather than trusting a PATH lookup alone.
#>
function Test-PoolStorageCifsHelper {
    [CmdletBinding()]
    [OutputType([bool])]
    param()
    if (-not $IsLinux) { return $true }
    foreach ($p in @('/sbin/mount.cifs', '/usr/sbin/mount.cifs', '/bin/mount.cifs', '/usr/bin/mount.cifs')) {
        if (Test-Path -LiteralPath $p) { return $true }
    }
    return [bool](Get-Command -CommandType Application -Name 'mount.cifs' -ErrorAction SilentlyContinue)
}

# See https://yuruna.link/4213a0b3-00c3
function Invoke-PoolStorageBoundedScript {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][scriptblock]$ScriptBlock,
        [Parameter()][object[]]$ArgumentList = @(),
        [Parameter()][int]$TimeoutSeconds = 60
    )
    if (-not (Get-Command Start-ThreadJob -ErrorAction SilentlyContinue)) {
        try { return @{ TimedOut = $false; Result = (& $ScriptBlock @ArgumentList); Error = $null } }
        catch { return @{ TimedOut = $false; Result = $null; Error = $_.Exception.Message } }
    }
    Get-Job -Name YurunaPoolStorageBounded -ErrorAction SilentlyContinue |
        Where-Object State -In @('Completed', 'Failed', 'Stopped') | Remove-Job -ErrorAction SilentlyContinue
    $job = Start-ThreadJob -Name YurunaPoolStorageBounded -ScriptBlock $ScriptBlock -ArgumentList $ArgumentList
    if (-not (Wait-Job -Job $job -Timeout $TimeoutSeconds)) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_6887723b4475d137' -Arguments @{ timeoutSeconds = "${TimeoutSeconds}" })
        # A thread blocked in a file system call cannot stop synchronously.
        # Request cancellation and let a later invocation reap it after it exits.
        try { $null = $job.StopJobAsync() } catch { $null = $_ }
        return @{ TimedOut = $true; Result = $null; Error = "timeout ${TimeoutSeconds}s" }
    }
    $err = $null
    $res = $null
    try { $res = Receive-Job -Job $job -ErrorAction Stop } catch { $err = $_.Exception.Message }
    try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch { $null = $_ }
    return @{ TimedOut = $false; Result = $res; Error = $err }
}

<#
.SYNOPSIS
Canonicalizes a share path to its bare 'server/share[/sub]' form: collapse every run of / or \ to one /, strip leading slashes, then optionally strip a leading 'user@' and/or a trailing slash. The single definition of 'the same share', so every mount/identity check derives from one place. Pure.
#>
function Get-PoolStorageBareShare {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter()][AllowNull()][string]$Path,
        [switch]$WithoutUser,
        [switch]$TrimTrailing
    )
    $bare = ($Path -replace '[\\/]+', '/') -replace '^/+', ''
    if ($WithoutUser) { $bare = $bare -replace '^[^/@]*@', '' }
    if ($TrimTrailing) { $bare = $bare.TrimEnd('/') }
    return $bare
}

<#
.SYNOPSIS
Normalizes a share path to one platform's UNC form, accepting either '\\srv\share' or '//srv/share' on input. Pure + testable.
#>
function Get-PoolStorageUncPath {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateSet('windows', 'unix')][string]$Style
    )
    $bare = Get-PoolStorageBareShare -Path $Path   # 'srv/share[/sub]'
    if ($Style -eq 'windows') { return '\\' + ($bare -replace '/', '\') }
    return '//' + $bare
}

<#
.SYNOPSIS
Canonicalizes a mount point for comparison: drops a macOS '/private' prefix and any trailing slash, so the path a caller asked for and the path `mount` reports back compare equal. Pure + testable.
.DESCRIPTION
On macOS /var, /tmp and /etc are symlinks into /private, and the kernel reports
mounts through the resolved path: ask for a mount at /var/root/Shares/ypool-nas
and `mount` answers '/private/var/root/Shares/ypool-nas'. A plain string compare
then reads "not mounted" for a share that IS mounted, and the remount attempt
fails with mount_smbfs's misleading "File exists" -- which the caller reports as
a credential failure, sending the operator to reset a password that was correct.
Only the three documented /private roots are folded, so a genuine directory
literally named /private/... elsewhere is left alone.
#>
function Get-PoolStorageComparableMountPoint {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter()][AllowNull()][AllowEmptyString()][string]$Path)
    $p = "$Path".Trim()
    if ([string]::IsNullOrEmpty($p)) { return '' }
    if ($p -match '^/private/(var|tmp|etc)(/|$)') { $p = $p.Substring('/private'.Length) }
    if ($p.Length -gt 1) { $p = $p.TrimEnd('/') }
    return $p
}

<#
.SYNOPSIS
Return $true when exactly one mount row occupies the normalized point and its remote matches the configured share. Multiple rows can hide the approved share behind a different file system, regardless of their order in the mount table.
#>
function Test-PoolStorageMountMatch {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter()][AllowNull()][string[]]$MountLines,
        [Parameter(Mandatory)][string]$LocalPath,
        [Parameter(Mandatory)][string]$NetworkPath
    )
    if (-not $MountLines) { return $false }
    $wantShare = Get-PoolStorageBareShare -Path $NetworkPath -TrimTrailing   # 'server/share'
    $wantPoint = Get-PoolStorageComparableMountPoint -Path $LocalPath
    $mountAtPoint = $null
    foreach ($line in $MountLines) {
        # Parse each line with the one general mount-line parser so a format quirk
        # fixed there cannot silently diverge from the live-mount detection here.
        $parsed = ConvertFrom-PoolStorageMountLine -MountLine ([string]$line)
        if (-not $parsed) { continue }
        if ((Get-PoolStorageComparableMountPoint -Path $parsed.MountPoint) -ne $wantPoint) { continue }
        if ($mountAtPoint) { return $false }
        $mountAtPoint = $parsed
    }
    return ($null -ne $mountAtPoint -and $mountAtPoint.RemoteBare -ieq $wantShare)
}

<#
.SYNOPSIS
Parses ONE `mount` output line (or a synthesized "<remote> on <point>" line for Windows mappings) into its remote + mount-point + host/share-sub parts, with the remote normalized to a bare 'server/share' (scheme, leading slashes, optional 'user@', trailing slash all stripped); returns $null for a line that isn't a recognizable mount. Pure. The shared parser Test-PoolStorageMountMatch uses to detect a live mount.
#>
function ConvertFrom-PoolStorageMountLine {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter()][AllowNull()][string]$MountLine)
    if ([string]::IsNullOrWhiteSpace($MountLine)) { return $null }
    $s = [string]$MountLine
    $sep = $s.IndexOf(' on ')
    if ($sep -lt 0) { return $null }
    $remote = $s.Substring(0, $sep)
    $tail   = $s.Substring($sep + 4)
    $tIdx = $tail.IndexOf(' type ')                 # Linux: "/mnt/x type cifs (...)"
    if ($tIdx -ge 0) {
        $point = $tail.Substring(0, $tIdx)
    } else {
        $pIdx = $tail.LastIndexOf(' (')             # macOS: "/Users/x (smbfs, ...)"
        $point = if ($pIdx -ge 0) { $tail.Substring(0, $pIdx) } else { $tail }
    }
    $remoteBare = Get-PoolStorageBareShare -Path $remote -WithoutUser -TrimTrailing
    $slash = $remoteBare.IndexOf('/')
    if ($slash -lt 0) { $srvHost = $remoteBare; $shareSub = '' }
    else { $srvHost = $remoteBare.Substring(0, $slash); $shareSub = $remoteBare.Substring($slash + 1) }
    return @{
        Remote     = $remote.Trim()
        RemoteBare = $remoteBare
        MountPoint = $point.Trim()
        HostName   = $srvHost
        ShareSub   = $shareSub
    }
}

<#
.SYNOPSIS
Every live mount that belongs to one storage tier: the one standing on LocalPath, and any other mount held against the SAME SERVER NAME. Each carries a Reason -- 'current' (our share, at our point), 'mount-point' (something else standing where we mount), 'server-session' (a mount elsewhere that pins the server's session). Pure + testable.
.DESCRIPTION
One enumerator behind two questions that must never disagree. A mount asks which
of these have to GO first (everything but 'current'). A takeover asks which
mounts the tier is CURRENTLY carried by, and there 'current' is the whole point:
our share, at our mount point, answered by a server that is not this machine is
exactly what a repointed host alias leaves behind, and leaving it out of the list
is what makes such a machine read as "nothing to do".

The server-name half is the one that is not obvious. An SMB client keeps ONE session per server name and reuses it for every later mount of that name -- so once a name has been dialed, the hosts file no longer decides where it goes. Repoint 'ypool-nas' from a NAS to this machine while a share from the old NAS is still mounted under that name, and the new mount is served by the OLD session: it looks for our share on the NAS, does not find it, and mount_smbfs reports "No such file or directory". Every visible detail -- alias, share path, account, mount point -- is correct while that happens, which is why the message is so hard to read backwards.

The mount-point half is ordinary: whatever is standing there has to go, whether or not it is ours, because the share path a mount point carried before is not the one being asked for now.
#>
function Find-PoolStorageTierMount {
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter()][AllowNull()][string[]]$MountLines,
        [Parameter(Mandatory)][string]$LocalPath,
        [Parameter(Mandatory)][string]$NetworkPath
    )
    $out = [System.Collections.Generic.List[pscustomobject]]::new()
    if (-not $MountLines) { return $out.ToArray() }
    $wantHost = Get-PoolStorageServerName -NetworkPath $NetworkPath
    $wantBare = Get-PoolStorageBareShare -Path $NetworkPath -TrimTrailing
    $wantPoint = Get-PoolStorageComparableMountPoint -Path $LocalPath
    foreach ($line in $MountLines) {
        $parsed = ConvertFrom-PoolStorageMountLine -MountLine ([string]$line)
        if (-not $parsed) { continue }
        $reason = ''
        if ((Get-PoolStorageComparableMountPoint -Path $parsed.MountPoint) -eq $wantPoint) {
            $reason = if ($parsed.RemoteBare -ieq $wantBare) { 'current' } else { 'mount-point' }
        } elseif ($wantHost -and $parsed.HostName -and ($parsed.HostName -ieq $wantHost)) {
            $reason = 'server-session'
        }
        if (-not $reason) { continue }
        $out.Add([pscustomobject]@{
            MountPoint = $parsed.MountPoint
            Remote     = $parsed.Remote
            HostName   = $parsed.HostName
            ShareSub   = $parsed.ShareSub
            Reason     = $reason
        })
    }
    return $out.ToArray()
}

<#
.SYNOPSIS
Returns the mounts that must be torn down before OUR share can be mounted where we want it: the tier's mounts (Find-PoolStorageTierMount) minus the one that is already exactly what we want. Pure + testable.
.DESCRIPTION
'current' is our share, already at our point, and it is dropped here so a
converged re-run does not churn a healthy mount.
#>
function Find-PoolStorageSupersededMount {
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter()][AllowNull()][string[]]$MountLines,
        [Parameter(Mandatory)][string]$LocalPath,
        [Parameter(Mandatory)][string]$NetworkPath
    )
    return @(Find-PoolStorageTierMount -MountLines $MountLines -LocalPath $LocalPath -NetworkPath $NetworkPath |
        Where-Object { $_.Reason -ne 'current' })
}

<#
.SYNOPSIS
The live mount table as text lines, in the "<remote> on <point>" shape ConvertFrom-PoolStorageMountLine parses. Empty when it cannot be read. Best-effort; never throws.
.DESCRIPTION
One listing for every mount enumerator here, so a platform quirk fixed in one
of them cannot go on being wrong in the others. Windows has no `mount`, so the
SMB mappings are rendered into the same shape and bounded -- the redirector has
no timeout of its own and can stall for tens of seconds against an unreachable
server.
#>
function Get-PoolStorageMountLine {
    [CmdletBinding()]
    [OutputType([string[]])]
    param()
    try {
        if ($IsWindows) {
            $r = Invoke-PoolStorageBoundedScript -TimeoutSeconds $script:PoolStorageSmbCmdletTimeoutSeconds -ScriptBlock {
                Get-SmbMapping -ErrorAction SilentlyContinue | ForEach-Object { "$($_.RemotePath) on $($_.LocalPath)" }
            }
            if ($r.TimedOut -or -not $r.Result) { return [string[]]@() }
            return [string[]]@($r.Result | ForEach-Object { [string]$_ })
        }
        # Resolve the native binary explicitly -- a bare `mount` is a PowerShell
        # alias for New-PSDrive. Listing kernel mounts is local + instant even
        # when a cifs mount is wedged, so it needs no wall-clock cap.
        $mountExe = (Get-Command -CommandType Application -Name 'mount' -ErrorAction SilentlyContinue | Select-Object -First 1).Source
        if (-not $mountExe) { return [string[]]@() }
        return [string[]]@(& $mountExe 2>$null | ForEach-Object { [string]$_ })
    } catch {
        Write-Verbose "Get-PoolStorageMountLine: $($_.Exception.Message)"
        return [string[]]@()
    }
}

<#
.SYNOPSIS
OS-aware wrapper over Find-PoolStorageTierMount: every live mount this tier is carried by, including the one that is already correct. Best-effort; never throws.
#>
function Get-PoolStorageTierMount {
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][pscustomobject]$Config)
    return (Find-PoolStorageTierMount -MountLines (Get-PoolStorageMountLine) -LocalPath $Config.LocalPath -NetworkPath $Config.NetworkPath)
}

<#
.SYNOPSIS
OS-aware wrapper over Find-PoolStorageSupersededMount: lists the live mounts and returns the ones that must be cleared before Config's share can be mounted. Best-effort; never throws.
#>
function Get-PoolStorageSupersededMount {
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][pscustomobject]$Config)
    return (Find-PoolStorageSupersededMount -MountLines (Get-PoolStorageMountLine) -LocalPath $Config.LocalPath -NetworkPath $Config.NetworkPath)
}

<#
.SYNOPSIS
Returns the mounts that would BLOCK a fresh mount of OUR share -- the same server-relative 'share/sub' path mounted at a DIFFERENT point than LocalPath -- anchored on the host-relative 'share/sub' (tolerating a different or dead host alias) because macOS mount_smbfs refuses a second mount of a share it already holds with a misleading "File exists"; each result carries HostMatches so the caller can tell our exact host from a look-alike. Pure + testable.
#>
function Find-PoolStorageConflictingMount {
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter()][AllowNull()][string[]]$MountLines,
        [Parameter(Mandatory)][string]$LocalPath,
        [Parameter(Mandatory)][string]$NetworkPath
    )
    # Every call site wraps the return in @(); emit a plain array (no unary-comma
    # wrapper) so an EMPTY result stays count 0 under @() instead of unrolling to a
    # single empty-array element.
    $out = [System.Collections.Generic.List[pscustomobject]]::new()
    if (-not $MountLines) { return $out.ToArray() }
    $wantBare = Get-PoolStorageBareShare -Path $NetworkPath -TrimTrailing
    $slash = $wantBare.IndexOf('/')
    if ($slash -lt 0) { return $out.ToArray() }    # no share component -> nothing to anchor on
    $wantHost     = $wantBare.Substring(0, $slash)
    $wantShareSub = $wantBare.Substring($slash + 1)
    if ([string]::IsNullOrWhiteSpace($wantShareSub)) { return $out.ToArray() }
    $wantPoint = Get-PoolStorageComparableMountPoint -Path $LocalPath
    foreach ($line in $MountLines) {
        $p = ConvertFrom-PoolStorageMountLine -MountLine $line
        if (-not $p) { continue }
        if ([string]::IsNullOrWhiteSpace($p.ShareSub)) { continue }
        if ($p.ShareSub -ine $wantShareSub) { continue }
        # Our own point, not a blocker (compared through the /private fold, or a
        # macOS mount of OUR path would look like someone else's).
        if ((Get-PoolStorageComparableMountPoint -Path $p.MountPoint) -eq $wantPoint) { continue }
        $out.Add([pscustomobject]@{
            Remote      = $p.Remote
            MountPoint  = $p.MountPoint
            HostMatches = ($p.HostName -ieq $wantHost)
        })
    }
    return $out.ToArray()
}

<#
.SYNOPSIS
OS-aware wrapper over Find-PoolStorageConflictingMount that lists the live mounts (mount(8) on macOS/Linux; Get-SmbMapping rendered as "<remote> on <local>" on Windows, bounded since the redirector can stall) and returns the conflicting set. Best-effort; never throws.
#>
function Get-PoolStorageConflictingMount {
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][pscustomobject]$Config)
    return (Find-PoolStorageConflictingMount -MountLines (Get-PoolStorageMountLine) -LocalPath $Config.LocalPath -NetworkPath $Config.NetworkPath)
}

function Disconnect-PoolStorageWindowsDrive {
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][ValidatePattern('^[A-Za-z]:[\\/]?$')][string]$MountPoint)

    $drive = $MountPoint.Substring(0, 2)
    $r = Invoke-PoolStorageBoundedScript -TimeoutSeconds $script:PoolStorageSmbCmdletTimeoutSeconds -ArgumentList @($drive) -ScriptBlock {
        param($drive)
        if (-not ('Yuruna.PoolStorageNetworkDrive' -as [type])) {
            Add-Type -ErrorAction Stop -TypeDefinition @'
using System.Runtime.InteropServices;

namespace Yuruna
{
    public static class PoolStorageNetworkDrive
    {
        [DllImport("mpr.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        public static extern uint WNetCancelConnection2W(string drive, uint flags, [MarshalAs(UnmanagedType.Bool)] bool force);
    }
}
'@
        }
        # CONNECT_UPDATE_PROFILE also removes a disconnected mapping that the
        # live SMB mapping list can miss. Keep open files protected.
        [Yuruna.PoolStorageNetworkDrive]::WNetCancelConnection2W($drive, 1, $false)
    }
    # The exception types let a caller tell a stalled client and open files
    # from other failures without reading the text.
    if ($r.TimedOut) { throw [TimeoutException]::new("Could not release network drive '$drive'. $($r.Error)") }
    if ($r.Error) { throw "Could not release network drive '$drive'. $($r.Error)" }
    # ERROR_NOT_CONNECTED means the drive is already clear.
    if ($r.Result -notin 0, 2250) {
        $detail = [ComponentModel.Win32Exception]::new([int]$r.Result)
        throw [ComponentModel.Win32Exception]::new([int]$r.Result, "Could not release network drive '$drive' (Windows error $($r.Result)). $($detail.Message)")
    }
}

<#
.SYNOPSIS
Unmounts one mount point. Windows clears the drive's remembered connection, macOS uses a forced unmount, and Linux uses sudo -n umount. Bounded + best-effort; returns $true on success.
#>
function Dismount-PoolStoragePoint {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$MountPoint)
    try {
        if ($IsWindows) {
            Disconnect-PoolStorageWindowsDrive -MountPoint $MountPoint
            return $true
        } elseif ($IsMacOS) {
            $rc = Invoke-PoolStorageProcess -FilePath 'diskutil' -ArgumentList @('unmount', 'force', $MountPoint) -TimeoutSeconds $script:PoolStorageMountTimeoutSeconds
            if ($rc -ne 0) { $rc = Invoke-PoolStorageProcess -FilePath 'umount' -ArgumentList @('-f', $MountPoint) -TimeoutSeconds $script:PoolStorageMountTimeoutSeconds }
            return ($rc -eq 0)
        } else {
            $rc = Invoke-PoolStorageProcess -FilePath 'sudo' -ArgumentList @('-n', 'umount', $MountPoint) -TimeoutSeconds $script:PoolStorageMountTimeoutSeconds
            if ($rc -ne 0) { $rc = Invoke-PoolStorageProcess -FilePath 'umount' -ArgumentList @($MountPoint) -TimeoutSeconds $script:PoolStorageMountTimeoutSeconds }
            return ($rc -eq 0)
        }
    } catch {
        Write-Verbose "Dismount-PoolStoragePoint($MountPoint): $($_.Exception.Message)"
        return $false
    }
}

<#
.SYNOPSIS
Finds any mount of OUR share at a point OTHER than LocalPath and unmounts it after operator confirmation, clearing the macOS "File exists" block on the cycle's own mount; interactive by design (the headless cycle gate only HINTS at conflicts, the operator runs this by hand), honors -WhatIf, prompts per mount unless -Force, and returns a summary object. Best-effort: a failed unmount logs + continues.
#>
function Clear-PoolStorageConflictingMount {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Config,
        [switch]$Force
    )
    $found = @(Get-PoolStorageConflictingMount -Config $Config)
    $result = [pscustomobject]@{ Found = $found.Count; Unmounted = 0; Failed = 0; Skipped = 0; Details = @() }
    if ($found.Count -eq 0) {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_49efe278f73e6e94' -Arguments @{ networkPath = "$($Config.NetworkPath)" }) -InformationAction Continue
        return $result
    }
    foreach ($c in $found) {
        $target = "$($c.MountPoint) [$($c.Remote)]"
        if (-not $PSCmdlet.ShouldProcess($target, (Format-YurunaOperatorMessage -Key 'runner.operator_4502c8b8b75d19d8'))) { $result.Skipped++; continue }
        if (-not $Force) {
            $hostNote = if ($c.HostMatches) { 'our host' } else { 'a DIFFERENT or stale host alias' }
            $q = "$(Format-YurunaOperatorMessage -Key 'runner.operator_6f46fd6a0c39a170'): it holds the same share '$($Config.NetworkPath)' via $hostNote and blocks the cycle mount with macOS 'File exists'. Unmount '$($c.MountPoint)' ($($c.Remote))?"
            Assert-YurunaPromptable -Question $q -ParameterName '-Force'
            if (-not (Read-YurunaYesNo -Question $q)) { $result.Skipped++; continue }
        }
        $ok = Dismount-PoolStoragePoint -MountPoint $c.MountPoint
        if ($ok) {
            $result.Unmounted++
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_3c7f29534e587d02' -Arguments @{ mountPoint = "$($c.MountPoint)" }) -InformationAction Continue
        } else {
            $result.Failed++
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_a2482f6efb9708a7' -Arguments @{ mountPoint = "$($c.MountPoint)"; remote = "$($c.Remote)" })
        }
        $result.Details += [pscustomobject]@{ MountPoint = $c.MountPoint; Remote = $c.Remote; Unmounted = $ok }
    }
    return $result
}

# --- REGION: Who is actually serving a mount
# The name a share was mounted under cannot answer that question. A host alias is
# whatever the last person to configure this machine made it, and an established
# SMB session does NOT re-resolve its server name -- so 'ypool-nas' can point at
# loopback in the hosts file while the socket underneath a mount made hours
# earlier is still talking to a NAS across the room. Every check below therefore
# reads the SESSION or the OS's own tables, never the name.

# An address literal, strict enough that the ordinary decorations around one in
# tabular output -- a bare port number, a link speed like '1.0 Gb' -- cannot be
# mistaken for an address. [IPAddress]::TryParse accepts '445' (as 0.0.1.189),
# so a pattern has to gate it rather than the other way round.
$script:PoolStorageAddressPattern = '(?:\d{1,3}(?:\.\d{1,3}){3}|(?:[0-9A-Fa-f]{0,4}:){2,}[0-9A-Fa-f]{0,4}(?:%[0-9A-Za-z._-]+)?)'

<#
.SYNOPSIS
Normalizes one address token to its canonical form, or '' when the token is not an address at all: strips surrounding brackets and any '%zone' suffix, then validates. Pure.
#>
function Get-PoolStorageNormalAddress {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter()][AllowNull()][AllowEmptyString()][string]$Address)
    $a = "$Address".Trim().Trim('[', ']')
    if ([string]::IsNullOrWhiteSpace($a)) { return '' }
    $pct = $a.IndexOf('%')
    if ($pct -ge 0) { $a = $a.Substring(0, $pct) }
    if ($a -notmatch ('^' + $script:PoolStorageAddressPattern + '$')) { return '' }
    $parsed = [System.Net.IPAddress]::Any
    if (-not [System.Net.IPAddress]::TryParse($a, [ref]$parsed)) { return '' }
    return $parsed.ToString()
}

<#
.SYNOPSIS
Every address this machine currently answers on, loopback included. Empty when the interfaces cannot be enumerated. Best-effort; never throws.
#>
function Get-PoolStorageHostAddress {
    [CmdletBinding()]
    [OutputType([string[]])]
    param()
    $out = [System.Collections.Generic.List[string]]::new()
    # Loopback first and unconditionally: local lab storage is published there,
    # and an interface enumeration that fails must not turn the machine's own
    # shares into someone else's.
    foreach ($fixed in @('127.0.0.1', '::1')) { $out.Add($fixed) }
    try {
        foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($nic.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) { continue }
            foreach ($unicast in $nic.GetIPProperties().UnicastAddresses) {
                $a = Get-PoolStorageNormalAddress -Address ([string]$unicast.Address)
                if ($a -and -not $out.Contains($a)) { $out.Add($a) }
            }
        }
    } catch {
        Write-Verbose "Get-PoolStorageHostAddress: $($_.Exception.Message)"
    }
    return $out.ToArray()
}

<#
.SYNOPSIS
True when an address belongs to THIS machine -- loopback, or one of its own interface addresses. Pure when -LocalAddress is supplied; otherwise it enumerates this host.
.DESCRIPTION
Loopback is recognized outright rather than looked up, because local lab storage
is published on it by design and a machine with no usable interface list still
knows that much about itself.
#>
function Test-PoolStorageAddressIsLocal {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter()][AllowNull()][AllowEmptyString()][string]$Address,
        [Parameter()][AllowNull()][string[]]$LocalAddress
    )
    $a = Get-PoolStorageNormalAddress -Address $Address
    if (-not $a) { return $false }
    $parsed = [System.Net.IPAddress]::Any
    if ([System.Net.IPAddress]::TryParse($a, [ref]$parsed) -and [System.Net.IPAddress]::IsLoopback($parsed)) { return $true }
    $list = if ($LocalAddress -and @($LocalAddress).Count -gt 0) { @($LocalAddress) } else { @(Get-PoolStorageHostAddress) }
    foreach ($candidate in $list) {
        if ((Get-PoolStorageNormalAddress -Address $candidate) -ieq $a) { return $true }
    }
    return $false
}

<#
.SYNOPSIS
The server address in `smbutil multichannel -x` output -- the connection table macOS prints for the session behind one mount point. '' when the text carries none. Pure.
.DESCRIPTION
Each row ends with the connection's server ip, port and link speed, so the
RIGHTMOST address on a row is the server's; the columns before it identify
interfaces and can carry addresses of this machine, which is precisely the value
that must not be read as the peer.
#>
function Get-PoolStorageMultichannelPeer {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter()][AllowNull()][string[]]$Line)
    foreach ($raw in @($Line)) {
        $text = "$raw"
        if ([string]::IsNullOrWhiteSpace($text)) { continue }
        # The header names the column; matching it would return the word, not an
        # address, and it is the one row guaranteed to be present.
        if ($text -match '(?i)server\s+ip') { continue }
        $matched = [regex]::Matches($text, $script:PoolStorageAddressPattern)
        if ($matched.Count -eq 0) { continue }
        $addr = Get-PoolStorageNormalAddress -Address $matched[$matched.Count - 1].Value
        if ($addr) { return $addr }
    }
    return ''
}

<#
.SYNOPSIS
The distinct peer addresses of this machine's ESTABLISHED SMB sessions, read from socket-table output (`netstat -an` or `ss -tan`, either platform's spelling). Pure.
.DESCRIPTION
Both tools print the local endpoint before the foreign one, and both spell an
endpoint as address plus port -- separated by ':' on Linux and Windows and by '.'
on macOS. The SECOND endpoint on a row is therefore the peer, and requiring ITS
port to be the SMB one is what keeps a machine that also SERVES SMB from
reporting its own listening address as a peer: on the server side of a session
the SMB port is the local endpoint and the foreign one is ephemeral.
#>
function Get-PoolStorageEstablishedPeer {
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter()][AllowNull()][string[]]$Line,
        [Parameter()][int[]]$Port = @(445, 139)
    )
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($raw in @($Line)) {
        $text = "$raw"
        if ($text -notmatch '(?i)\bESTAB(LISHED)?\b') { continue }
        $endpoints = @()
        foreach ($token in ($text -split '\s+')) {
            if ($token -notmatch '^(?<addr>.+)[.:](?<port>\d{1,5})$') { continue }
            $addr = Get-PoolStorageNormalAddress -Address $Matches['addr']
            if (-not $addr) { continue }
            $endpoints += ,@($addr, [int]$Matches['port'])
        }
        if ($endpoints.Count -lt 2) { continue }
        $peer = $endpoints[1]
        if ($Port -notcontains $peer[1]) { continue }
        if (-not $out.Contains($peer[0])) { $out.Add($peer[0]) }
    }
    return $out.ToArray()
}

<#
.SYNOPSIS
The address the kernel recorded for a cifs mount, read from /proc/mounts lines. '' when the mount point is not there or carries no addr= option. Pure.
.DESCRIPTION
Linux records `addr=<ip>` in a cifs mount's options at mount time: the address
the mount actually dialed, not the name it was asked for. That is the one field
on a Linux host that cannot have been repointed since.
#>
function Get-PoolStorageCifsPeer {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter()][AllowNull()][string[]]$Line,
        [Parameter(Mandatory)][string]$MountPoint
    )
    $wantPoint = Get-PoolStorageComparableMountPoint -Path $MountPoint
    foreach ($raw in @($Line)) {
        $fields = @("$raw" -split '\s+' | Where-Object { $_ })
        if ($fields.Count -lt 4) { continue }
        if ((Get-PoolStorageComparableMountPoint -Path $fields[1]) -ne $wantPoint) { continue }
        if ($fields[3] -notmatch '(?:^|,)addr=(?<addr>[^,\s]+)') { continue }
        $addr = Get-PoolStorageNormalAddress -Address $Matches['addr']
        if ($addr) { return $addr }
    }
    return ''
}

<#
.SYNOPSIS
The host's TCP socket table as text lines, in whichever tool this platform has. Empty when none of them answer. Best-effort; never throws.
#>
function Get-PoolStorageSocketLine {
    [CmdletBinding()]
    [OutputType([string[]])]
    param()
    # ss first on Linux: net-tools (netstat) is not installed by default on
    # current Ubuntu, while iproute2 (ss) always is.
    $attempts = if ($IsLinux) {
        @(@{ File = 'ss'; Args = @('-tan') }, @{ File = 'netstat'; Args = @('-an') })
    } elseif ($IsWindows) {
        @(@{ File = 'netstat'; Args = @('-an') })
    } else {
        @(@{ File = 'netstat'; Args = @('-an', '-p', 'tcp') })
    }
    foreach ($attempt in $attempts) {
        try {
            $r = Invoke-PoolStorageProcessResult -FilePath $attempt.File -ArgumentList $attempt.Args -TimeoutSeconds $script:PoolStorageProbeTimeoutSeconds
            if ($r.ExitCode -ne 0) { continue }
            $lines = [string[]]@("$($r.StdOut)" -split '\r?\n')
            if ($lines.Count -gt 0) { return $lines }
        } catch {
            Write-Verbose "Get-PoolStorageSocketLine($($attempt.File)): $($_.Exception.Message)"
        }
    }
    return [string[]]@()
}

<#
.SYNOPSIS
The address of the machine actually serving a mount point, read from the live session rather than from the name the mount was made under. @{ Address; Evidence }, with Address '' when this platform could not be made to say.
.DESCRIPTION
Every platform records the peer somewhere:

  macOS   `smbutil multichannel -x` prints the server ip of each connection
          behind a mount point.
  Linux   the kernel keeps addr=<ip> in the cifs mount options.
  Windows Get-SmbMultichannelConnection carries the server address per session.

The shared last resort is the socket table: an established connection to the SMB
port IS an SMB session, and when this machine holds exactly ONE of them there is
nothing else a mount could be riding on. Two or more and it is not attributable
to a particular mount, which is reported as "could not establish" rather than
guessed -- an answer given confidently from evidence that could not actually see
the thing being asked about is the failure this whole path exists to prevent.

Evidence is returned with the address because a caller acting on this is about
to move where a lab's data lives, and "the session is to 192.168.7.25" is what
makes that reviewable; a bare verdict is not.
#>
function Resolve-PoolStorageMountPeer {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$MountPoint,
        [Parameter()][AllowEmptyString()][string]$ServerName = ''
    )
    try {
        if ($IsMacOS) {
            $r = Invoke-PoolStorageProcessResult -FilePath 'smbutil' -ArgumentList @('multichannel', '-m', $MountPoint, '-x') `
                -TimeoutSeconds $script:PoolStorageProbeTimeoutSeconds
            # stdout only: the table is what carries an address, and a failure
            # message scanned for one is how a diagnostic becomes a peer.
            $addr = Get-PoolStorageMultichannelPeer -Line @("$($r.StdOut)" -split '\r?\n')
            if ($addr) { return @{ Address = $addr; Evidence = "the SMB session behind $MountPoint runs to $addr (smbutil multichannel)" } }
        } elseif ($IsLinux) {
            $procMounts = @()
            try { $procMounts = @(Get-Content -LiteralPath '/proc/mounts' -ErrorAction Stop) } catch { Write-Verbose "Resolve-PoolStorageMountPeer: /proc/mounts unreadable ($($_.Exception.Message))." }
            $addr = Get-PoolStorageCifsPeer -Line $procMounts -MountPoint $MountPoint
            if ($addr) { return @{ Address = $addr; Evidence = "the kernel recorded addr=$addr for the cifs mount at $MountPoint" } }
        } elseif ($IsWindows) {
            $r = Invoke-PoolStorageBoundedScript -TimeoutSeconds $script:PoolStorageSmbCmdletTimeoutSeconds -ArgumentList @($ServerName) -ScriptBlock {
                param($srv)
                if (-not $srv) { return @() }
                $found = @()
                # ServerIpAddress is the per-session peer. ServerAddress is only on
                # some builds of the connection object, so it is read defensively
                # and contributes nothing when absent.
                $found += @(Get-SmbMultichannelConnection -ServerName $srv -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.ServerIpAddress })
                $found += @(Get-SmbConnection -ServerName $srv -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.ServerAddress })
                return @($found | Where-Object { $_ })
            }
            if (-not $r.TimedOut) {
                foreach ($candidate in @($r.Result)) {
                    $addr = Get-PoolStorageNormalAddress -Address ([string]$candidate)
                    if ($addr) { return @{ Address = $addr; Evidence = "the SMB client reports the session to '$ServerName' at $addr" } }
                }
            }
        }
        $peers = @(Get-PoolStorageEstablishedPeer -Line (Get-PoolStorageSocketLine))
        if ($peers.Count -eq 1) {
            return @{ Address = $peers[0]; Evidence = "the only established SMB session on this machine runs to $($peers[0])" }
        }
        if ($peers.Count -gt 1) {
            return @{ Address = ''; Evidence = "this machine holds $($peers.Count) SMB sessions ($($peers -join ', ')) and none of them could be tied to $MountPoint" }
        }
        return @{ Address = ''; Evidence = "no SMB session behind $MountPoint could be read on this platform" }
    } catch {
        Write-Verbose "Resolve-PoolStorageMountPeer($MountPoint): $($_.Exception.Message)"
        return @{ Address = ''; Evidence = "the server behind $MountPoint could not be read: $($_.Exception.Message)" }
    }
}

<#
.SYNOPSIS
Who serves a mount -- 'local', 'remote' or 'unknown' -- from the session peer and, when that could not be read, from whether this machine publishes the share at all. Pure: every fact is a parameter. @{ Verdict; Reason }.
.DESCRIPTION
The session peer settles it whenever it can be read. When it cannot, one other
fact is still worth something: a machine that publishes no such share cannot be
the machine answering for it, so "the share table has never heard of it" is
enough to conclude the server is elsewhere. The converse is not: a machine that
DOES publish the share may still be mounting somebody else's copy of it, and
that case is returned as 'unknown' so the caller reports what it could not
establish instead of acting on a guess.
#>
function Get-PoolStorageMountOwnership {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter()][AllowNull()][AllowEmptyString()][string]$PeerAddress = '',
        [Parameter()][AllowNull()][string[]]$LocalAddress,
        [Parameter()][ValidateSet('yes', 'no', 'unknown')][string]$HostServesShare = 'unknown'
    )
    $peer = Get-PoolStorageNormalAddress -Address $PeerAddress
    if ($peer) {
        if (Test-PoolStorageAddressIsLocal -Address $peer -LocalAddress $LocalAddress) {
            return @{ Verdict = 'local'; Reason = (Format-YurunaOperatorMessage -Key 'runner.operator_5d98850170297a5b' -Arguments @{ peer = "$peer" }) }
        }
        return @{ Verdict = 'remote'; Reason = (Format-YurunaOperatorMessage -Key 'runner.operator_f2dd7af3e997dd23' -Arguments @{ peer = "$peer" }) }
    }
    if ($HostServesShare -eq 'no') {
        return @{ Verdict = 'remote'
                  Reason  = (Format-YurunaOperatorMessage -Key 'runner.operator_799930e49caa5a4d') }
    }
    if ($HostServesShare -eq 'yes') {
        return @{ Verdict = 'unknown'
                  Reason  = (Format-YurunaOperatorMessage -Key 'runner.operator_9cf9980c90ae1681') }
    }
    return @{ Verdict = 'unknown'; Reason = (Format-YurunaOperatorMessage -Key 'runner.operator_0d598771558dab19') }
}

<#
.SYNOPSIS
Unmounts one share WITHOUT forcing, reporting separately when the mount was busy. @{ Ok; Busy; Detail }. Never throws.
.DESCRIPTION
Deliberately not Dismount-PoolStoragePoint. That one forces (diskutil unmount
force, umount -f), which is right where it is used: the server behind the mount
is already gone, the entry is only in the way, and there is nothing left to lose.
Here the server is alive and holding the operator's data, and forcing discards
whatever writes are still in flight to it -- so a busy mount is reported by name,
with nothing thrown away to make a step succeed.

On Windows the drive is released as 'net use <drive> /delete' releases it:
without force, so Windows refuses while a file is open through that drive,
and with the drive's remembered mapping, which would otherwise return at the
next logon. The SMB client's open count is no substitute. It is kept per
server and share, not per drive, so it also counts files open through
another drive mapped to the same share, such as the share root Remove-Syzygy
maps on a spare drive to check the LabFolder, and it would refuse a drive
that nothing holds.

Nothing on the server is touched either way. Unmounting ends this machine's use
of a share; the share and everything in it stay exactly as they are.
#>
function Dismount-PoolStorageShare {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$MountPoint)
    try {
        if ($IsWindows) {
            try {
                Disconnect-PoolStorageWindowsDrive -MountPoint $MountPoint
                return @{ Ok = $true; Busy = $false; Detail = '' }
            } catch {
                if ($_.Exception -is [TimeoutException]) { return @{ Ok = $false; Busy = $false; Detail = (Format-YurunaOperatorMessage -Key 'runner.operator_66aa988d9b33c94c') } }
                # ERROR_OPEN_FILES and ERROR_DEVICE_IN_USE: something on this
                # machine still uses the drive.
                $code = if ($_.Exception -is [ComponentModel.Win32Exception]) { $_.Exception.NativeErrorCode } else { 0 }
                return @{ Ok = $false; Busy = ($code -in 2401, 2404); Detail = "$($_.Exception.Message)" }
            }
        }
        # macOS answers a busy SMB mount through diskutil with a clearer message
        # than umount's, and umount is the spelling that works when diskutil does
        # not consider the path a volume. Neither is given a force flag.
        $attempts = if ($IsMacOS) {
            @(@{ File = 'diskutil'; Args = @('unmount', $MountPoint) }, @{ File = 'umount'; Args = @($MountPoint) })
        } else {
            # -n so a cold sudo timestamp fails in the same millisecond instead of
            # parking on a password prompt no captured child can answer.
            @(@{ File = 'sudo'; Args = @('-n', 'umount', $MountPoint) }, @{ File = 'umount'; Args = @($MountPoint) })
        }
        # Every attempt's text is kept, not just the last one's: only one of the
        # two spellings names the reason ("Resource busy" comes from umount,
        # diskutil answers with a dissenter), and classifying on the survivor
        # alone turns a busy mount into an unexplained failure.
        $said = [System.Collections.Generic.List[string]]::new()
        foreach ($attempt in $attempts) {
            $r = Invoke-PoolStorageProcessResult -FilePath $attempt.File -ArgumentList $attempt.Args -TimeoutSeconds $script:PoolStorageMountTimeoutSeconds
            if ($r.ExitCode -eq 0) { return @{ Ok = $true; Busy = $false; Detail = '' } }
            $text = (Get-PoolStorageProcessErrorDetail -StdErr "$($r.StdOut)`n$($r.StdErr)").TrimStart(':', ' ')
            if ($text) { $said.Add("$($attempt.File): $text") }
            # A busy privileged mount cannot be released by retrying without privilege.
            if ($IsLinux -and $attempt.File -eq 'sudo' -and $text -match '(?i)\b(busy|in use)\b') { break }
        }
        $detail = ($said -join ' | ')
        return @{ Ok = $false; Busy = [bool]($detail -match '(?i)\b(busy|in use)\b'); Detail = $detail }
    } catch {
        return @{ Ok = $false; Busy = $false; Detail = "$($_.Exception.Message)" }
    }
}

# See https://yuruna.link/4213a0b3-00c4
function Resolve-YurunaConfigDoc {
    [CmdletBinding()]
    [OutputType([object])]
    param([Parameter(Mandatory)][string]$CallerName)
    $cfgPath = Get-YurunaConfigPath -ID test-config
    if (-not [string]::IsNullOrWhiteSpace($cfgPath) -and (Test-Path -LiteralPath $cfgPath) -and
        (Get-Command Get-YurunaConfigContent -ErrorAction SilentlyContinue)) {
        try { return (Get-YurunaConfigContent -ID test-config -Path $cfgPath) } catch { Write-Verbose "Configuration read failed: $($_.Exception.Message)" }
        return $null
    }
    Write-Verbose "${CallerName}: no -Config and no readable configuration; feature off."
    return $null
}

# Tolerant boolean coercion for config-sourced values. A raw [bool] cast is wrong
# here: [bool]'false' is $true in PowerShell, so a YAML value quoted by an operator
# ('false') would read as ON -- and moveLogsToPoolStorage gates the deletion of the
# only local copy of a cycle's results. Test-RunnerConfig.ps1 carries its own copy of this
# logic (ConvertTo-YurunaBool); the two are duplicated deliberately rather than
# introducing a cross-module dependency for a single key.
function ConvertTo-PoolStorageBool {
    <#
    .SYNOPSIS
    Coerces a config-sourced value to [bool], accepting the YAML string forms an
    operator may write ('true'/'yes'/'on'/'1' and their negatives). Pure.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter()][AllowNull()]$Value)
    if ($null -eq $Value) { return $false }
    if ($Value -is [bool]) { return $Value }
    $s = "$Value".Trim()
    if ([string]::IsNullOrWhiteSpace($s)) { return $false }
    return ($s -in @('true', 'yes', 'on', '1'))
}

<#
.SYNOPSIS
Returns a normalized pool configuration, or $null if networkPath, networkUser,
  or localPath is empty. MoveLogs carries networkStorage.moveLogsToPoolStorage.
  Accepts a parsed mapping or reads the current test-config document.
.DESCRIPTION
The three populated paths ARE the opt-in to archiving: a host that names a share, an
account and a mount point has asked for its cycles to reach that share. MoveLogs then
selects the archiving MODE -- copy and keep the local folder (false) or copy, verify
and delete it (true) -- never whether archiving happens at all. The pool-mounting
service seeds have always resolved storage this way (paths, not a flag), so this is
the rule the whole product now shares.
#>
function Get-YurunaPoolStorageConfig {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter()][AllowNull()]$Config
    )
    if (-not $Config) {
        $Config = Resolve-YurunaConfigDoc -CallerName 'Get-YurunaPoolStorageConfig'
        if (-not $Config) { return $null }
    }
    if (-not ($Config -is [System.Collections.IDictionary]) -or -not $Config.Contains('networkStorage')) { return $null }
    $ps = $Config['networkStorage']
    if (-not ($ps -is [System.Collections.IDictionary])) { return $null }
    $networkPath = [string]$ps['poolStorageNetworkPath']
    $networkUser = [string]$ps['poolStorageSmbAccount']
    $localPath   = [string]$ps['poolStorageMountPoint']
    $moveLogs    = ConvertTo-PoolStorageBool -Value $ps['moveLogsToPoolStorage']
    if ([string]::IsNullOrWhiteSpace($networkPath) -or
        [string]::IsNullOrWhiteSpace($networkUser) -or
        [string]::IsNullOrWhiteSpace($localPath)) {
        if ($moveLogs) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_2c4a16c1859a7c76')
        }
        return $null
    }
    $localPath = Expand-YurunaLocalPath -Path $localPath
    return [pscustomobject]@{
        MoveLogs    = $moveLogs
        NetworkPath = $networkPath.Trim()
        NetworkUser = $networkUser.Trim()
        LocalPath   = $localPath
    }
}

# Normalize a networkStorage localPath config value: trim it, then expand a leading
# '~' once, here, so EVERY downstream use (mount target, mount idempotency check, copy
# destination) sees a real path. '~' is a shell expansion; passed straight to
# mount_smbfs / mount it would create a literal '~' directory and the mount check would
# never match. One helper so the pool and stash tiers cannot drift on the '~' rule.
function Expand-YurunaLocalPath {
    param([string]$Path)
    $p = $Path.Trim()
    if ($p -match '^~(?=[\\/]|$)') {
        $p = Join-Path $HOME ($p.Substring(1).TrimStart('/', '\'))
    }
    return $p
}

<#
.SYNOPSIS
Returns the normalized STASH storage record from networkStorage.{stashStorageNetworkPath,stashStorageSmbAccount,stashStorageMountPoint}, or $null when any is unset; the stash storage is ISOLATED from the pool (its own share + account) and has no replicate flag (the stash service writes files directly). Returns the SAME shape as Get-YurunaPoolStorageConfig so the generic mount / credential helpers work unchanged.
#>
function Get-YurunaStashStorageConfig {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter()][AllowNull()]$Config)
    if (-not $Config) {
        $Config = Resolve-YurunaConfigDoc -CallerName 'Get-YurunaStashStorageConfig'
        if (-not $Config) { return $null }
    }
    if (-not ($Config -is [System.Collections.IDictionary]) -or -not $Config.Contains('networkStorage')) { return $null }
    $ns = $Config['networkStorage']
    if (-not ($ns -is [System.Collections.IDictionary])) { return $null }
    $networkPath = [string]$ns['stashStorageNetworkPath']
    $networkUser = [string]$ns['stashStorageSmbAccount']
    $localPath   = [string]$ns['stashStorageMountPoint']
    if ([string]::IsNullOrWhiteSpace($networkPath) -or
        [string]::IsNullOrWhiteSpace($networkUser) -or
        [string]::IsNullOrWhiteSpace($localPath)) {
        return $null
    }
    $localPath = Expand-YurunaLocalPath -Path $localPath
    return [pscustomobject]@{
        # Shape parity with the pool record so the generic mount/credential helpers
        # take either tier unchanged. The stash service writes files directly, so it
        # has no archiving mode of its own.
        MoveLogs    = $false
        NetworkPath = $networkPath.Trim()
        NetworkUser = $networkUser.Trim()
        LocalPath   = $localPath
    }
}

# --- REGION: Get-ImageStorageMode
function Get-ImageStorageMode {
    <# .SYNOPSIS
    Return the advertised storage mode for a Syzygy with configured images.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()]$Config)
    $storage = if ($Config -is [Collections.IDictionary]) { $Config['networkStorage'] }
    if ($storage -isnot [Collections.IDictionary] -or
        [string]::IsNullOrWhiteSpace([string]$storage['imageStorageNetworkPath'])) { return '' }
    if ([string]::IsNullOrWhiteSpace([string]$storage['labStorageRoot'])) { return 'nas' }
    return 'local'
}

# --- REGION: Get-ImageDownloadHeadStartSeconds
function Get-ImageDownloadHeadStartSeconds {
    <# .SYNOPSIS
    Return the configured whole number of seconds for the primary NAS attempt.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'Seconds specifies the unit of one duration.')]
    [CmdletBinding()]
    [OutputType([int])]
    param([AllowNull()][Collections.IDictionary]$Storage)
    if (-not $Storage -or -not $Storage.Contains('downloadHeadStartSeconds')) { return 10800 }
    $value = $Storage['downloadHeadStartSeconds']
    $seconds = 0
    if ($value -isnot [int] -and $value -isnot [long] -or
        ([string]$value -notmatch '\A[1-9][0-9]*\z') -or -not [int]::TryParse([string]$value, [ref]$seconds)) {
        throw 'networkStorage.downloadHeadStartSeconds must be a positive integer number of seconds.'
    }
    return $seconds
}

# --- REGION: Assert-YurunaImagesNasPath
function Assert-YurunaImagesNasPath {
    <# .SYNOPSIS
    Validate the shared NAS directory against the selected lab storage namespace.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$NetworkPath,
        [Parameter(Mandatory)][Collections.IDictionary]$Storage,
        [switch]$ResolveAlias
    )
    $path = (Get-PoolStorageUncPath -Path $NetworkPath -Style unix).TrimEnd('/')
    if ($path -inotmatch '\A//[^/@\s]+/[^/]+/yuruna\.images\z' -or $path -match '(?:^|/)\.{1,2}(?:/|$)') {
        throw 'networkStorage.imageStorageNetworkPath must be yuruna.images directly under the NAS share root.'
    }
    $parts = $path.TrimStart('/').Split('/', 2)
    foreach ($key in 'poolStorageNetworkPath', 'stashStorageNetworkPath') {
        if (-not $Storage[$key]) { continue }
        $other = (Get-PoolStorageUncPath -Path ([string]$Storage[$key]) -Style unix).TrimEnd('/')
        $otherParts = $other.TrimStart('/').Split('/', 2)
        if ($otherParts.Count -ne 2) { continue }
        $otherTree = $otherParts[1] -ireplace '/yuruna\.(pool|stash)$', ''
        if ($parts[1] -ine $otherTree -and
            -not $parts[1].StartsWith("$otherTree/", [StringComparison]::OrdinalIgnoreCase) -and
            -not $otherTree.StartsWith("$($parts[1])/", [StringComparison]::OrdinalIgnoreCase)) { continue }
        $overlap = $parts[0].TrimEnd('.') -ieq $otherParts[0].TrimEnd('.')
        if (-not $overlap -and $ResolveAlias) {
            try {
                $aliasAddresses = @([Net.Dns]::GetHostAddresses($otherParts[0]))
                $overlap = [bool]@([Net.Dns]::GetHostAddresses($parts[0]) | Where-Object { $_ -in $aliasAddresses }).Count
            } catch { Write-Verbose "Could not compare storage server aliases: $($_.Exception.Message)" }
        }
        if ($overlap) { throw "The NAS images directory '$path' would overlap the lab storage at '$other'." }
    }
}

# --- REGION: Get-ImageStorageConfig
function Get-ImageStorageConfig {
    <# .SYNOPSIS
    Resolve the image share and derive its credential key without reading any password.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter()][AllowNull()]$Config)
    if (-not $Config) { $Config = Resolve-YurunaConfigDoc -CallerName 'Get-ImageStorageConfig' }
    $storage = if ($Config -is [Collections.IDictionary]) { $Config['networkStorage'] }
    if ($storage -isnot [Collections.IDictionary]) { return $null }
    $seconds = Get-ImageDownloadHeadStartSeconds -Storage $storage
    $path = ([string]$storage['imageStorageNetworkPath']).Trim()
    $user = ([string]$storage['imageStorageSmbAccount']).Trim()
    $local = ([string]$storage['imageStorageMountPoint']).Trim()
    if (-not $path -or -not $user -or -not $local) { return $null }
    $local = Expand-YurunaLocalPath -Path $local
    $imagePoint = (Get-PoolStorageComparableMountPoint -Path $local).TrimEnd('/', '\')
    foreach ($key in 'poolStorageMountPoint', 'stashStorageMountPoint') {
        if (-not $storage[$key]) { continue }
        $otherPoint = (Get-PoolStorageComparableMountPoint -Path (Expand-YurunaLocalPath -Path $storage[$key])).TrimEnd('/', '\')
        if ($imagePoint -ieq $otherPoint) {
            throw "networkStorage.imageStorageMountPoint and networkStorage.$key must name distinct mount points."
        }
    }
    $shared = (Get-ImageStorageMode -Config $Config) -eq 'nas'
    $key = $user
    if ($shared) {
        Assert-YurunaImagesNasPath -NetworkPath $path -Storage $storage
        $authority = (Get-PoolStorageServerName -NetworkPath $path).TrimEnd('.').ToLowerInvariant()
        $identity = [Text.Encoding]::UTF8.GetBytes("$authority`n$($user.ToLowerInvariant())")
        $key = 'smb.images.' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($identity)).ToLowerInvariant()
    }
    return [pscustomobject]@{
        MoveLogs = $false
        NetworkPath = $path
        NetworkUser = $user
        LocalPath = $local
        CredentialKey = $key
        SharedNas = $shared
        SingleDownloadLimit = $seconds
    }
}

<#
.SYNOPSIS
Returns $true when a pool configuration repository location resolves inside this lab's LabFolder storage: the caching proxy's read-only pool-configuration route; a UNC path or file URL under the LabFolder on the NAS or under the pool or stash share; a local path under the pool or stash mount point or under the LabFolder's local backing directory; or a path under the service guests' pool mount. Pure: it never reads test.config.yml itself.
.DESCRIPTION
The lab token and host configuration sync write the proxy route into
pool.configurationRepositoryUrl, and the caching proxy serves the LabFolder store
there, so the route is accepted under any host. Get-PoolConfigurationSeedUrl
in Test.CachingProxy.psm1 recognizes the same route; the pattern is
repeated here so this module stays free of that dependency.
Drive-letter and UNC paths compare without case, as Windows and SMB do. Host
POSIX paths compare by case on Linux and without case on Windows and macOS,
whose default volume formats ignore case. The guest mount is a Linux path and
always compares by case. A '..' segment is never inside, because this check
cannot prove where it resolves. file URLs are parsed here rather than through
System.Uri.LocalPath, so every host reads them the same way.
#>
function Test-PoolStorageLabFolderLocation {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter()][AllowNull()][AllowEmptyString()][string]$Location,
        [Parameter()][AllowNull()]$Config,
        [string]$GuestPoolMount = '/mnt/yuruna-pool',
        [StringComparison]$PosixComparison = $(if ($IsWindows -or $IsMacOS) { 'OrdinalIgnoreCase' } else { 'Ordinal' })
    )
    $value = "$Location".Trim()
    if ($value -match '^https?://[^/]+/pool-(configuration|intent)\.git$') { return $true }
    if ($value -match '^file://(?<rest>.*)$') {
        $rest = [uri]::UnescapeDataString($Matches.rest)
        if ($rest -match '^localhost(?=/)') { $rest = $rest.Substring('localhost'.Length) }
        $value = if ($rest -match '^/[A-Za-z]:([\\/]|$)') { $rest.Substring(1) } elseif ($rest.StartsWith('/')) { $rest } else { "//$rest" }
    }
    $value = Expand-YurunaLocalPath -Path $value
    if ($value -match '(^|[\\/])\.\.([\\/]|$)' -or $Config -isnot [Collections.IDictionary]) { return $false }
    $kind = if ($value -match '^(\\\\|//)') { 'unc' } elseif ($value -match '^[A-Za-z]:([\\/]|$)') { 'drive' } elseif ($value.StartsWith('/')) { 'posix' } else { return $false }
    $pool = Get-YurunaPoolStorageConfig -Config $Config -WarningAction SilentlyContinue
    $roots = [Collections.Generic.List[object]]::new()
    foreach ($tier in @($pool, (Get-YurunaStashStorageConfig -Config $Config)) | Where-Object { $_ }) {
        $roots.Add(@{ Kind = 'unc'; Path = $tier.NetworkPath })
        $roots.Add(@{ Kind = $(if ($tier.LocalPath -match '^[A-Za-z]:([\\/]|$)') { 'drive' } else { 'posix' }); Path = $tier.LocalPath })
    }
    if ($pool) {
        $roots.Add(@{ Kind = 'posix'; Path = $GuestPoolMount; Comparison = [StringComparison]::Ordinal })
        $labFolder = Get-PoolStorageBareShare -Path ([string]$Config['networkStorage']['labFolder']).Trim() -TrimTrailing
        $share = Get-PoolStorageBareShare -Path $pool.NetworkPath -WithoutUser -TrimTrailing
        if ($labFolder -and $share.EndsWith("/$labFolder/yuruna.pool", [StringComparison]::OrdinalIgnoreCase)) {
            $roots.Add(@{ Kind = 'unc'; Path = $share.Substring(0, $share.Length - '/yuruna.pool'.Length) })
        }
        # Local lab storage keeps the LabFolder at <labStorageRoot>/<labFolder> on this host.
        $labStorageRoot = ([string]$Config['networkStorage']['labStorageRoot']).Trim()
        if ($labFolder -and $labStorageRoot) {
            $localLabFolder = Expand-YurunaLocalPath -Path "$($labStorageRoot.TrimEnd('\', '/'))/$labFolder"
            $roots.Add(@{ Kind = $(if ($localLabFolder -match '^[A-Za-z]:([\\/]|$)') { 'drive' } else { 'posix' }); Path = $localLabFolder })
        }
    }
    foreach ($root in $roots) {
        if ($root.Kind -ne $kind) { continue }
        $comparison = if ($root.Comparison) { $root.Comparison } elseif ($kind -eq 'posix') { $PosixComparison } else { [StringComparison]::OrdinalIgnoreCase }
        $path = $value
        $rootPath = $root.Path
        if ($kind -eq 'posix') {
            $path = Get-PoolStorageComparableMountPoint -Path $path
            $rootPath = Get-PoolStorageComparableMountPoint -Path $rootPath
        }
        $path = Get-PoolStorageBareShare -Path $path -WithoutUser:($kind -eq 'unc') -TrimTrailing
        $rootPath = Get-PoolStorageBareShare -Path $rootPath -WithoutUser:($kind -eq 'unc') -TrimTrailing
        if ($rootPath -and ($path.Equals($rootPath, $comparison) -or $path.StartsWith("$rootPath/", $comparison))) { return $true }
    }
    return $false
}

<#
.SYNOPSIS
Returns $true when the MOUNT TABLE shows OUR share at OUR mount point, anchoring the match on the exact mount point AND verifying the remote carries our share so a different share at the same point or a path-prefix collision is never mistaken for a live mount. Per-OS; best-effort; bounded on Windows. Says nothing about whether the mount still WORKS -- Test-YurunaPoolStorageMounted adds that.
.DESCRIPTION
Split out from Test-YurunaPoolStorageMounted so Connect-YurunaPoolStorage can
tell its two failure shapes apart. "No entry at all" needs a plain mount;
"an entry that no longer answers" needs the dead mount torn down FIRST, because
mount_smbfs refuses to mount over an occupied point with "File exists" -- which
the caller then reports as a credential failure, sending the operator to reset a
password that was never wrong.
#>
function Test-PoolStorageMountEntry {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][pscustomobject]$Config)
    try {
        if ($IsWindows) {
            $want = Get-PoolStorageUncPath -Path $Config.NetworkPath -Style windows
            $drive = $Config.LocalPath.TrimEnd([char[]]'\/')
            $r = Invoke-PoolStorageBoundedScript -TimeoutSeconds $script:PoolStorageSmbCmdletTimeoutSeconds -ArgumentList @($drive) -ScriptBlock {
                param($local) Get-SmbMapping -LocalPath $local -ErrorAction SilentlyContinue
            }
            if ($r.TimedOut) { return $false }
            $m = $r.Result
            return ($m -and ($m.RemotePath -replace '\\$', '') -ieq ($want -replace '\\$', ''))
        }
        # macOS + Linux: resolve the native binary explicitly -- a bare `mount` is
        # a PowerShell alias for New-PSDrive. Listing kernel mounts is local +
        # instant even when a cifs mount is wedged, so it needs no wall-clock cap.
        # The anchored match lives in Test-PoolStorageMountMatch (pure + tested).
        $mountExe = (Get-Command -CommandType Application -Name 'mount' -ErrorAction SilentlyContinue | Select-Object -First 1).Source
        if (-not $mountExe) { return $false }
        $mountOut = @(& $mountExe 2>$null | ForEach-Object { [string]$_ })
        return (Test-PoolStorageMountMatch -MountLines $mountOut -LocalPath $Config.LocalPath -NetworkPath $Config.NetworkPath)
    } catch {
        Write-Verbose "Test-PoolStorageMountEntry: $($_.Exception.Message)"
        return $false
    }
}

<#
.SYNOPSIS
Proves a mount point is actually USABLE by writing a uniquely-named probe file into it and deleting it again, bounded by a short wall-clock cap. Returns @{ Ok; Error } and never throws.
.DESCRIPTION
WRITES, despite the Test- verb, and that is the point. Every consumer of pool
and stash storage writes: the pool configuration repository is pushed to, cycle output is
replicated, the stash service uploads. A read-only check would pass on a share
mounted read-only or one whose account lost write permission -- the two cases
that then fail much later at `git push`, with an error naming git rather than
the share.

An SMB/CIFS mount does not disappear when its server does: the entry stays in
the mount table indefinitely while every I/O against it returns a stale-handle
error or, worse, hangs. That is why nothing here trusts the table alone, and why
the cap is short -- for a wedged mount, the timeout IS the result.

The probe file is created directly under the mount point (a subdirectory could
be absent for reasons that say nothing about the mount), named per-process and
per-call so two runs can never collide, and removed in a finally so a failure
mid-probe cannot leave litter on a share that later gets replicated.
#>
function Test-PoolStorageWriteProbe {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        # AllowNull/AllowEmptyString so a malformed config reaches the guard below
        # instead of a parameter-binding exception: this function's contract is
        # "never throws", and a caller handed an empty localPath needs the reason
        # back as a result, not as a terminating error from the binder.
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Path,
        [Parameter()][int]$TimeoutSeconds = $script:PoolStorageProbeTimeoutSeconds
    )
    if ([string]::IsNullOrWhiteSpace($Path)) { return @{ Ok = $false; Error = 'no local path is configured, so there is nothing to probe' } }
    # Self-contained: this body runs in a thread job and closes over nothing from
    # the module scope.
    $probeBody = {
        param($dir)
        $file = Join-Path $dir ('.yuruna-write-probe.' + $PID + '.' + [guid]::NewGuid().ToString('N'))
        try {
            [System.IO.File]::WriteAllText($file, 'yuruna')
            if ([System.IO.File]::ReadAllText($file) -cne 'yuruna') { return 'the probe file was accepted but its contents did not read back' }
            [System.IO.File]::Delete($file)
            return ''
        } catch {
            return $_.Exception.Message
        } finally {
            try { [System.IO.File]::Delete($file) } catch { $null = $_ }
        }
    }
    $r = Invoke-PoolStorageBoundedScript -TimeoutSeconds $TimeoutSeconds -ArgumentList @($Path) -ScriptBlock $probeBody
    if ($r.TimedOut) {
        return @{ Ok = $false; Error = "the share did not answer a write within ${TimeoutSeconds}s (the mount is wedged: its entry is still in the mount table but the server behind it is not answering)" }
    }
    if ($r.Error) { return @{ Ok = $false; Error = [string]$r.Error } }
    $reason = "$($r.Result)"
    if ($reason) { return @{ Ok = $false; Error = $reason } }
    return @{ Ok = $true; Error = '' }
}

<#
.SYNOPSIS
Returns $true only when LocalPath is connected to OUR share AND that mount still answers a write, so Connect can be a no-op. Best-effort; never throws; bounded.
.DESCRIPTION
Two questions, both of which have to be yes: the mount table shows our share at
our point (Test-PoolStorageMountEntry), and the mount is usable
(Test-PoolStorageWriteProbe). The second is what a table-only check cannot
answer -- a dead SMB mount reads as healthy forever -- and answering it wrong is
expensive in exactly the place it is asked: Invoke-YurunaSetup.ps1's storage gate skips
standing up storage on a $true, so a dead mount makes the run skip the one step
that would have fixed it and fail in every later step that touches the share.

Because the probe WRITES (see Test-PoolStorageWriteProbe), calling this is not
free and not side-effect-free. That is deliberate: every caller is deciding
whether real work against the share can proceed, and a cheaper answer to a
different question is what the split above exists to make available.
#>
function Test-YurunaPoolStorageMounted {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][pscustomobject]$Config)
    if (-not (Test-PoolStorageMountEntry -Config $Config)) { return $false }
    $probe = Test-PoolStorageWriteProbe -Path $Config.LocalPath
    if (-not $probe.Ok) {
        # Verbose, not a warning: on the healthy path this runs every cycle, and
        # the callers that ACT on the answer (Connect below, the setup gate)
        # report it where the operator can do something about it.
        Write-Verbose "Test-YurunaPoolStorageMounted: $($Config.LocalPath) is in the mount table but is not usable: $($probe.Error)"
        return $false
    }
    return $true
}

<#
.SYNOPSIS
Mounts the share at LocalPath if not already mounted correctly -- idempotent + best-effort (returns $true/$false, never throws, never blocks: every network-touching call is wall-clock bounded). The password is fetched in-process via Get-Password and never lands in `ps` on Windows (New-SmbMapping) or Linux (a 0600 credentials file); on macOS mount_smbfs has no credentials-file option, so the URL-encoded password is on the argv for the mount's lifetime -- a documented, accepted exposure.
.PARAMETER SecurePassword
A password to mount with instead of the stored one, so a password the operator just typed is proven against the NAS before anything stores it. Not named Password: PowerShell names are case-insensitive, so that parameter would be the plain-text $password the body assigns.
.PARAMETER SkipWriteProbe
Mount without writing the probe file. For a share mounted only to create a folder below it or to read from it, such as the NAS root above a target folder or a previous share: the probe would put a file outside the target folder.
.PARAMETER Temporary
Mount for this session only, to check a login or prepare a folder: no remembered Windows drive mapping, and no check for an existing mount first. The caller releases the mount before it returns, so its success is reported on the verbose stream rather than as the share's mount.
#>
function Connect-YurunaPoolStorage {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param([Parameter(Mandatory)][pscustomobject]$Config, [securestring]$SecurePassword, [switch]$Temporary, [switch]$SkipWriteProbe)
    # Reset up front so a caller reading the reason after a LATER call can never
    # be handed the previous attempt's message.
    $script:PoolStorageLastMountError = ''
    if (-not $Temporary -and (Test-YurunaPoolStorageMounted -Config $Config)) {
        Write-Verbose "poolStorage already mounted at $($Config.LocalPath)"
        return $true
    }
    if (-not $PSCmdlet.ShouldProcess($Config.LocalPath, (Format-YurunaOperatorMessage -Key 'runner.operator_704a925b206154f7' -Arguments @{ networkPath = "$($Config.NetworkPath)" }))) { return $false }

    # See https://yuruna.link/4213a0b3-00c5
    if (-not $Temporary -and -not $IsWindows -and (Test-PoolStorageMountEntry -Config $Config)) {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_933b194d28de8e2c' -Arguments @{ localPath = "$($Config.LocalPath)" }) -InformationAction Continue
        if (-not (Dismount-PoolStoragePoint -MountPoint $Config.LocalPath)) {
            # Not fatal on its own: the mount attempt below still runs and its own
            # error is more specific than anything that could be said here.
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_9b1a2ac24fe5a57d' -Arguments @{ localPath = "$($Config.LocalPath)" })
        }
    }

    $password = $null
    if ($SecurePassword) {
        $password = [Net.NetworkCredential]::new('', $SecurePassword).Password
    } elseif (Get-Command Get-Password -ErrorAction SilentlyContinue) {
        $credentialUser = if ($Config.CredentialKey) { $Config.CredentialKey } else { $Config.NetworkUser }
        if (-not $Config.SharedNas -or (Test-PoolStorageStoredCredential -Config $Config)) {
            $lookup = if ($Config.SharedNas) { @{ ReadOnly = $true } } else { @{} }
            try { $password = Get-Password -Username $credentialUser @lookup } catch { Write-Verbose "Get-Password failed: $($_.Exception.Message)" }
        }
    }
    if ([string]::IsNullOrEmpty($password)) {
        $script:PoolStorageLastMountError = "no password is stored in the vault for '$($Config.NetworkUser)'"
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_26dda5a61641423a' -Arguments @{ networkUser = "$($Config.NetworkUser)" })
        return $false
    }

    try {
        if ($IsWindows) {
            # A share path typed into test.config.yml can end in a separator.
            # The drive is mapped to the path without it, the form the mount
            # check compares against.
            $remote = (Get-PoolStorageUncPath -Path $Config.NetworkPath -Style windows).TrimEnd('\')
            if (-not $Temporary) { Disconnect-PoolStorageWindowsDrive -MountPoint $Config.LocalPath }
            $drive = $Config.LocalPath.TrimEnd([char[]]'\/')
            $r = Invoke-PoolStorageBoundedScript -TimeoutSeconds $script:PoolStorageMountTimeoutSeconds -ArgumentList @($drive, $remote, $Config.NetworkUser, $password, (-not $Temporary)) -ScriptBlock {
                param($local, $rem, $user, $pass, $persistent)
                New-SmbMapping -LocalPath $local -RemotePath $rem -UserName $user -Password $pass -Persistent $persistent -ErrorAction Stop | Out-Null
            }
            if ($r.TimedOut) { throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_9d8762f2b5ff27c7' -Arguments @{ poolStorageMountTimeoutSeconds = "${script:PoolStorageMountTimeoutSeconds}" }) }
            if ($r.Error) { throw $r.Error }
        } elseif ($IsMacOS) {
            $bare = Get-PoolStorageBareShare -Path $Config.NetworkPath
            if (-not (Test-Path -LiteralPath $Config.LocalPath)) { New-Item -ItemType Directory -Force -Path $Config.LocalPath | Out-Null }
            # mount_smbfs takes the credentials only inside a URL. URL-encode both
            # fields: the vault alphabet legitimately includes @ # % & + =, any of
            # which would otherwise corrupt the //user:pass@host parse and silently
            # auth with the wrong password.
            $encUser = [uri]::EscapeDataString($Config.NetworkUser)
            $encPass = [uri]::EscapeDataString($password)
            $url = "//$($encUser):$($encPass)@$bare"
            # Each temporary mount must authenticate separately. macOS can
            # return EEXIST when another alias already has the share mounted.
            $mountOptions = @('-N')
            if ($Temporary) { $mountOptions += '-s' }
            # mount_smbfs can include the credential-bearing URL in its error.
            # Redact it before reporting the native diagnostic.
            $sm = Invoke-PoolStorageProcessResult -FilePath 'mount_smbfs' -ArgumentList ($mountOptions + @($url, $Config.LocalPath)) -TimeoutSeconds $script:PoolStorageMountTimeoutSeconds
            if ($sm.ExitCode -ne 0) { throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_86e81d4c81406275' -Arguments @{ exitCode = "$($sm.ExitCode)"; stdErr = "$(Get-PoolStorageProcessErrorDetail -StdErr $sm.StdErr)" }) }
        } else {
            $remote = Get-PoolStorageUncPath -Path $Config.NetworkPath -Style unix
            # Establish WHICH precondition is missing before spending a mount
            # attempt: a host without cifs-utils and a host without passwordless
            # sudo both fail the mount with exit 32, and the two need different
            # fixes. Checked first so the operator is never sent to edit sudoers
            # for a missing package.
            if (-not (Test-PoolStorageCifsHelper)) {
                throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_3f7ce7bf346e3755' -Arguments @{ command = 'sudo apt-get install -y cifs-utils' })
            }
            if (-not (Test-Path -LiteralPath $Config.LocalPath)) {
                # See https://yuruna.link/4213a0b3-00c6
                New-Item -ItemType Directory -Force -Path $Config.LocalPath -ErrorAction SilentlyContinue | Out-Null
                if (-not (Test-Path -LiteralPath $Config.LocalPath)) {
                    $mk = Invoke-PoolStorageProcessResult -FilePath 'sudo' -ArgumentList @('-n', 'mkdir', '-p', $Config.LocalPath) -TimeoutSeconds $script:PoolStorageMountTimeoutSeconds
                    if ($mk.ExitCode -ne 0) { throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_ea88e75707522b67' -Arguments @{ localPath = "$($Config.LocalPath)"; exitCode = "$($mk.ExitCode)"; stdErr = "$(Get-PoolStorageProcessErrorDetail -StdErr $mk.StdErr)" }) }
                }
            }
            # The command line is the one the sudoers drop-in names word for word
            # (Get-PoolStorageSudoSpec), so its credentials file has a fixed path
            # per mount point. The file exists only for the mount() syscall and is
            # deleted in the finally below.
            $mountCommand = Get-PoolStorageMountCommand -Config $Config
            $credFile = $mountCommand.CredentialFile
            try {
                # Owner-only from creation: a plaintext SMB password must never sit
                # in a world-readable file, not even momentarily.
                $options = [System.IO.FileStreamOptions]::new()
                $options.Mode = [System.IO.FileMode]::Create
                $options.Access = [System.IO.FileAccess]::Write
                $options.Share = [System.IO.FileShare]::None
                $options.UnixCreateMode = [System.IO.UnixFileMode]'UserRead, UserWrite'
                [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($credFile))
                $stream = [System.IO.FileStream]::new($credFile, $options)
                try {
                    if (([int][System.IO.File]::GetUnixFileMode($credFile) -band 0x3F) -ne 0) {
                        throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_7387b2930b7001c9' -Arguments @{ lastExitCode = 'mode' })
                    }
                    $credBytes = [System.Text.UTF8Encoding]::new($false).GetBytes("username=$($Config.NetworkUser)`npassword=$password`n")
                    $stream.Write($credBytes, 0, $credBytes.Length)
                } finally { $stream.Dispose() }
                # sudo -n: never prompt. Without passwordless sudo for this mount it
                # fails fast instead of blocking the loop on a hidden password prompt.
                $mnt = Invoke-PoolStorageProcessResult -FilePath 'sudo' -ArgumentList (@('-n', 'mount') + $mountCommand.Argument) -TimeoutSeconds $script:PoolStorageMountTimeoutSeconds
                if ($mnt.ExitCode -ne 0) {
                    # The credentials went in via a 0600 file, so neither the account
                    # nor the password can appear in what mount prints back -- the
                    # verbatim stderr is safe to show and is the only thing that
                    # distinguishes the several failures sharing exit 32.
                    $detail = Get-PoolStorageProcessErrorDetail -StdErr $mnt.StdErr
                    # See https://yuruna.link/4213a0b3-00c7
                    $hint = if (Test-PoolStorageSudoRefusal -StdErr $mnt.StdErr) {
                        $currentSpec = $null
                        try { $currentSpec = Get-PoolStorageSudoSpec -User ((& id -un 2>$null | Out-String).Trim()) } catch { Write-Verbose "sudoers spec: $($_.Exception.Message)" }
                        if ($currentSpec -and $currentSpec.Marker -and -not (Test-PoolStorageSudoReady -Probe @(, $currentSpec.Marker))) {
                            (Format-YurunaOperatorMessage -Key 'runner.pool_storage_sudo_rule_stale')
                        } elseif (Test-PoolStorageSudoReady -Commands @((Get-PoolStorageSudoCommandPath).Mount)) {
                            (Format-YurunaOperatorMessage -Key 'runner.operator_2e2613f652d7e9ff')
                        } else {
                            (Format-YurunaOperatorMessage -Key 'runner.operator_a985eecf3e05691f')
                        }
                    } else { '' }
                    throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_88fa927a70dd9984' -Arguments @{ exitCode = "$($mnt.ExitCode)"; hint = "$hint"; detail = "$detail" })
                }
            } finally {
                if ($credFile -and (Test-Path -LiteralPath $credFile)) {
                    Remove-Item -LiteralPath $credFile -Force -ErrorAction SilentlyContinue
                }
            }
        }
    } catch {
        # Stash the verbatim reason for the preflight caller. Connect returns a
        # bare bool (every cycle-path caller only branches on it), so without this
        # the one line that says WHY exists only as a warning on the console while
        # the gate's [FAIL] falls back to listing every possible cause.
        $script:PoolStorageLastMountError = "$($_.Exception.Message)"
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_e72d4f99a676e7f8' -Arguments @{ networkPath = "$($Config.NetworkPath)"; localPath = "$($Config.LocalPath)"; message = "$($_.Exception.Message)" })
        return $false
    }
    # A mount that succeeded is not yet a mount that can be used. A share mounted
    # read-only, or one whose account authenticated but carries no write
    # permission at the share root, mounts cleanly and then fails the first real
    # write -- at `git push` into the configuration store, or mid-replication, with an
    # error naming git or the copy rather than the share. Paying one probe here
    # moves that discovery to the mount, where the reason is still legible.
    $probe = if ($SkipWriteProbe) { @{ Ok = $true } } else { Test-PoolStorageWriteProbe -Path $Config.LocalPath }
    if (-not $probe.Ok) {
        $script:PoolStorageLastMountError = "mounted, but the share is not writable by '$($Config.NetworkUser)': $($probe.Error)"
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_9b9e7a8e3088e064' -Arguments @{ networkPath = "$($Config.NetworkPath)"; localPath = "$($Config.LocalPath)"; networkUser = "$($Config.NetworkUser)"; error = "$($probe.Error)" })
        return $false
    }
    $script:PoolStorageLastMountError = ''
    $mounted = Format-YurunaOperatorMessage -Key 'runner.operator_db4097cfaa3c91f0' -Arguments @{ networkPath = "$($Config.NetworkPath)"; localPath = "$($Config.LocalPath)" }
    # A temporary mount is released before its caller returns. Announced like
    # a configured mount, it reads as if the share had moved to another drive.
    if ($Temporary) { Write-Verbose $mounted } else { Write-Information $mounted -InformationAction Continue }
    return $true
}

# --- REGION: Mount leases
# Each user of a share records a lease, a PID-file lock named for the mount
# point and the user. The share is released only when no live lease remains.
# See https://yuruna.link/428405a0-0015
#
# The mount lock serializes every mount and release made through a lease, so a
# release never takes a share away from a user that has just started using it.

# How long a lease user waits for another user's mount or release. A mount and
# an unmount are each bounded by PoolStorageMountTimeoutSeconds.
$script:PoolStorageMountLockWaitSeconds = 200

<#
.SYNOPSIS
The runtime folder that holds the mount leases and the Linux credentials file: $env:YURUNA_RUNTIME_DIR when set, else data/runtime, the default Initialize-YurunaRuntimeDir uses.
#>
function Get-PoolStorageRuntimeDirectory {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    if ($env:YURUNA_RUNTIME_DIR) { return $env:YURUNA_RUNTIME_DIR }
    return (Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))) 'data/runtime')
}

# The file names of one mount point's leases and lock, keyed like the
# credentials file so every process on the host names the same files.
function Get-PoolStorageLeaseKey {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)]$Config)
    $sha = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes([string]$Config.LocalPath))
    return [Convert]::ToHexString($sha, 0, 8).ToLowerInvariant()
}

<#
.SYNOPSIS
The users whose leases on this mount point are live, by holder name. Leases whose process has ended are deleted.
#>
function Get-PoolStorageLiveLease {
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$RuntimeDir
    )
    $key = Get-PoolStorageLeaseKey -Config $Config
    $live = [System.Collections.Generic.List[string]]::new()
    $prefix = "poolstorage.lease.$key."
    foreach ($file in @(Get-ChildItem -LiteralPath $RuntimeDir -File -Filter "$prefix*.lock" -ErrorAction SilentlyContinue)) {
        $holder = $file.Name.Substring($prefix.Length, $file.Name.Length - $prefix.Length - '.lock'.Length)
        if (Test-YurunaPidFileLockLive -Path $file.FullName) { $live.Add($holder); continue }
        Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
    }
    return [string[]]@($live)
}

# Takes the mount lock, waiting while another lease user mounts or releases.
function Enter-PoolStorageMountLock {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][int]$WaitSeconds
    )
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        if (Enter-YurunaPidFileLock -Path $Path) { return $true }
        if ($clock.Elapsed.TotalSeconds -ge $WaitSeconds) { return $false }
        Start-Sleep -Milliseconds 250
    }
}

<#
.SYNOPSIS
Records a lease for Holder on the share's mount point and mounts the share unless it is already mounted. $true when the share is mounted for the caller; on $false no lease is kept.
.PARAMETER Holder
The user of the share, such as runner or host-service: a word of letters, digits and hyphens. A process holds at most one lease per holder name.
.PARAMETER NoMount
Record the lease without mounting, for a caller that mounts through checks of its own, such as Initialize-PoolStorageHostFolder, so their diagnostics stay theirs.
.PARAMETER SkipWriteProbe
Passed to Connect-YurunaPoolStorage, for a caller that only reads the share.
#>
function Enter-PoolStorageMount {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Config,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9-]+$')][string]$Holder,
        [string]$RuntimeDir = '',
        [switch]$NoMount,
        [switch]$SkipWriteProbe
    )
    if (-not $RuntimeDir) { $RuntimeDir = Get-PoolStorageRuntimeDirectory }
    if (-not $PSCmdlet.ShouldProcess($Config.LocalPath, (Format-YurunaOperatorMessage -Key 'runner.operator_704a925b206154f7' -Arguments @{ networkPath = "$($Config.NetworkPath)" }))) { return $false }
    if (-not (Test-Path -LiteralPath $RuntimeDir)) { New-Item -ItemType Directory -Force -Path $RuntimeDir | Out-Null }
    $key = Get-PoolStorageLeaseKey -Config $Config
    $lockPath = Join-Path $RuntimeDir "poolstorage.mount.$key.lock"
    $leasePath = Join-Path $RuntimeDir "poolstorage.lease.$key.$Holder.lock"
    if (-not (Enter-PoolStorageMountLock -Path $lockPath -WaitSeconds $script:PoolStorageMountLockWaitSeconds)) {
        $script:PoolStorageLastMountError = "another process held the mount lock $lockPath for $($script:PoolStorageMountLockWaitSeconds) seconds"
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.pool_storage_mount_lock_busy' -Arguments @{ localPath = "$($Config.LocalPath)"; seconds = "$($script:PoolStorageMountLockWaitSeconds)" })
        return $false
    }
    try {
        # A lease this process already holds stays as it is; one a live process
        # of the same holder name holds keeps the share mounted for that process.
        $null = Enter-YurunaPidFileLock -Path $leasePath
        if ($NoMount) { return $true }
        if (Connect-YurunaPoolStorage -Config $Config -SkipWriteProbe:$SkipWriteProbe -Confirm:$false) { return $true }
        $null = Exit-YurunaPidFileLock -Path $leasePath
        return $false
    } finally {
        $null = Exit-YurunaPidFileLock -Path $lockPath
    }
}

<#
.SYNOPSIS
Ends Holder's lease on the share's mount point and unmounts the share, without forcing, when no other live lease remains. @{ Released; Kept; Busy; Holders; Detail }. Never throws.
.DESCRIPTION
Works the same when the caller holds no lease, which is how a mount nothing
holds, left by a process that died or by a step that mounts once, is released.
Released is $true only when this call unmounted the share. Kept names the case
where another live lease still uses it, and Holders lists those users. A busy
mount stays mounted and is reported, because forcing it would discard writes
still in flight to the server.
#>
function Exit-PoolStorageMount {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Config,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9-]+$')][string]$Holder,
        [string]$RuntimeDir = ''
    )
    $result = @{ Released = $false; Kept = $false; Busy = $false; Holders = @(); Detail = '' }
    try {
        if (-not $RuntimeDir) { $RuntimeDir = Get-PoolStorageRuntimeDirectory }
        if (-not $PSCmdlet.ShouldProcess($Config.LocalPath, (Format-YurunaOperatorMessage -Key 'runner.pool_storage_release_action' -Arguments @{ networkPath = "$($Config.NetworkPath)" }))) { return $result }
        if (-not (Test-Path -LiteralPath $RuntimeDir)) { New-Item -ItemType Directory -Force -Path $RuntimeDir | Out-Null }
        $key = Get-PoolStorageLeaseKey -Config $Config
        $lockPath = Join-Path $RuntimeDir "poolstorage.mount.$key.lock"
        $leasePath = Join-Path $RuntimeDir "poolstorage.lease.$key.$Holder.lock"
        if (-not (Enter-PoolStorageMountLock -Path $lockPath -WaitSeconds $script:PoolStorageMountLockWaitSeconds)) {
            # The lease ends either way, so a later release can unmount the share.
            $null = Exit-YurunaPidFileLock -Path $leasePath
            $result.Kept = $true
            $result.Detail = "another process held the mount lock $lockPath for $($script:PoolStorageMountLockWaitSeconds) seconds"
            return $result
        }
        try {
            $null = Exit-YurunaPidFileLock -Path $leasePath
            $holders = @(Get-PoolStorageLiveLease -Config $Config -RuntimeDir $RuntimeDir)
            if ($holders.Count -gt 0) {
                $result.Kept = $true
                $result.Holders = $holders
                return $result
            }
            if (-not (Test-PoolStorageMountEntry -Config $Config)) { return $result }
            $unmount = Dismount-PoolStorageShare -MountPoint $Config.LocalPath
            $result.Released = [bool]$unmount.Ok
            $result.Busy = [bool]$unmount.Busy
            $result.Detail = [string]$unmount.Detail
            return $result
        } finally {
            $null = Exit-YurunaPidFileLock -Path $lockPath
        }
    } catch {
        $result.Detail = "$($_.Exception.Message)"
        return $result
    }
}

function Repair-YurunaPoolStorageMount {
    <#
    .SYNOPSIS
    Reconnect the exact configured Linux pool share when no live lease is using it.
    .DESCRIPTION
    A share can still accept a root write probe while a cached directory handle
    under it is stale. Hold the same lock as lease users across the non-forced
    release and reconnect. Return @{ Ok; Detail } for the recovery caller.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][pscustomobject]$Config)

    if (-not $IsLinux) { return @{ Ok = $false; Detail = 'This pool share recovery is only available on Linux.' } }
    $mountPoint = $Config.LocalPath
    if (-not $PSCmdlet.ShouldProcess($mountPoint, 'Reconnect the configured pool share')) {
        return @{ Ok = $false; Detail = 'Reconnecting the pool share was declined.' }
    }

    try {
        $runtimeDir = Get-PoolStorageRuntimeDirectory
        if (-not (Test-Path -LiteralPath $runtimeDir)) {
            New-Item -ItemType Directory -Force -Path $runtimeDir -ErrorAction Stop | Out-Null
        }
        $key = Get-PoolStorageLeaseKey -Config $Config
        $lockPath = Join-Path $runtimeDir "poolstorage.mount.$key.lock"
        if (-not (Enter-PoolStorageMountLock -Path $lockPath -WaitSeconds $script:PoolStorageMountLockWaitSeconds)) {
            return @{ Ok = $false; Detail = "Another process holds the mount lock for '$mountPoint'. Retry when its mount operation finishes." }
        }
        try {
            if (-not (Test-PoolStorageMountEntry -Config $Config)) {
                return @{ Ok = $false; Detail = "'$mountPoint' does not hold the configured pool share. Check the mount before retrying." }
            }
            $holders = @(Get-PoolStorageLiveLease -Config $Config -RuntimeDir $runtimeDir)
            if ($holders.Count -gt 0) {
                return @{ Ok = $false; Detail = "The pool share at '$mountPoint' is in use by $($holders -join ', '). Retry when those leases are released." }
            }
            $released = Dismount-PoolStorageShare -MountPoint $mountPoint
            if (-not $released.Ok) {
                $detail = (Get-PoolStorageProcessErrorDetail -StdErr $released.Detail).TrimEnd('.')
                return @{ Ok = $false; Detail = "Could not release the pool share at '$mountPoint'$detail. Check for open files or an unmount error before retrying." }
            }
            $remaining = @(Get-PoolStorageTierMount -Config $Config | Where-Object Reason -ne 'server-session')
            if ($remaining.Count -gt 0) {
                return @{ Ok = $false; Detail = "A mount still occupies '$mountPoint'. Check the mount before retrying." }
            }
            if (-not (Connect-YurunaPoolStorage -Config $Config -WarningAction SilentlyContinue -Confirm:$false)) {
                $detail = Get-PoolStorageProcessErrorDetail -StdErr (Get-PoolStorageLastMountError)
                return @{ Ok = $false; Detail = "Could not reconnect the pool share at '$mountPoint'$detail" }
            }
            if (-not (Test-PoolStorageMountEntry -Config $Config)) {
                return @{ Ok = $false; Detail = "The reconnect finished, but '$mountPoint' does not hold the configured pool share. Check the mount before retrying." }
            }
            return @{ Ok = $true; Detail = '' }
        } finally {
            $null = Exit-YurunaPidFileLock -Path $lockPath
        }
    } catch {
        $detail = Get-PoolStorageProcessErrorDetail -StdErr $_.Exception.Message
        return @{ Ok = $false; Detail = "Could not refresh the pool share at '$mountPoint'$detail" }
    }
}

<#
.SYNOPSIS
The exact mount command line for one storage tier on Linux: the arguments after `mount`, and the per-mount-point credentials file they name.
.DESCRIPTION
The sudoers drop-in grants this command line word for word, so every part of it is a function of the configuration: the share, the mount point, the account's uid/gid, and a credentials file whose path depends only on the mount point. $env:YURUNA_RUNTIME_DIR holds the file when set, else data/runtime (the default Initialize-YurunaRuntimeDir uses), so the installer and the runner name the same path.
#>
function Get-PoolStorageMountCommand {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]$Config,
        [string]$Uid = '',
        [string]$Gid = '',
        [string]$RuntimeDirectory = ''
    )
    if (-not $Uid) { $Uid = (& id -u | Out-String).Trim() }
    if (-not $Gid) {
        # The sudoers rule names the account's primary group. A shell entered
        # through sg or newgrp, such as the libvirt relaunch, has another
        # effective group, which would no longer match the rule word for word.
        $Gid = (& id -g ((& id -un 2>$null | Out-String).Trim()) 2>$null | Out-String).Trim()
        if (-not $Gid) { $Gid = (& id -g | Out-String).Trim() }
    }
    if (-not $RuntimeDirectory) { $RuntimeDirectory = Get-PoolStorageRuntimeDirectory }
    $remote = Get-PoolStorageUncPath -Path $Config.NetworkPath -Style unix
    $sha = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes([string]$Config.LocalPath))
    $credFile = Join-Path $RuntimeDirectory ('poolstorage.' + [Convert]::ToHexString($sha, 0, 8).ToLowerInvariant() + '.cifs.cred')
    $opts = "credentials=$credFile,vers=3.0,uid=$Uid,gid=$Gid,iocharset=utf8,nofail"
    return @{
        Remote         = $remote
        LocalPath      = [string]$Config.LocalPath
        CredentialFile = $credFile
        Argument       = @('-t', 'cifs', $remote, [string]$Config.LocalPath, '-o', $opts)
    }
}

# A word of a sudoers command line: the separators sudoers reserves are escaped,
# and a word sudoers cannot express exactly (whitespace, wildcards) is refused,
# because a rule that matched more than the one command would grant it.
function ConvertTo-PoolStorageSudoersWord {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Word)
    if ($Word -match '[\s*?\[\]''"]' -or $Word.Length -eq 0) {
        throw (Format-YurunaOperatorMessage -Key 'runner.pool_storage_sudoers_word_unsupported' -Arguments @{ word = "$Word" })
    }
    return ($Word -replace '([\\,:=])', '\$1')
}

<#
.SYNOPSIS
Returns the /etc/sudoers.d drop-in specification (file path, the NOPASSWD rule line, and the probes that prove it) for the Linux passwordless-sudo precondition the storage mounts need. Pure apart from resolving uid/gid; a blank user yields an empty Rule/Probe.
.DESCRIPTION
The rule names the exact commands the mount path runs for each configured tier -- `mkdir -p <mount point>`, the full `mount -t cifs ...` line and `umount <mount point>` -- rather than the mkdir/mount/umount binaries, which as bare grants let the account mount any file system anywhere and so act as root. It also grants each binary's `--version` (the harmless probe Test-PoolStorageSudoReady runs) and a marker, `true yuruna-poolstorage-<hash of the rule>`: the marker answers only while the installed drop-in is the rule for the current configuration, so a changed share or mount point shows as a rule to reinstall instead of a mount refused for no visible reason. Single source of truth for the operator hint and the installer.
.PARAMETER Tier
Storage tier records (NetworkPath, LocalPath), as Get-YurunaPoolStorageConfig and Get-YurunaStashStorageConfig return them. Omitted, the configured tiers are read.
#>
function Get-PoolStorageSudoSpec {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$User,
        [Parameter()][string]$MkdirPath  = '/usr/bin/mkdir',
        [Parameter()][string]$MountPath  = '/usr/bin/mount',
        [Parameter()][string]$UmountPath = '/usr/bin/umount',
        [Parameter()][string]$TruePath   = '/usr/bin/true',
        [Parameter()][string]$DropInName = 'yuruna-poolstorage',
        [Parameter()][AllowNull()][object[]]$Tier,
        [Parameter()][string]$Uid = '',
        [Parameter()][string]$Gid = '',
        [Parameter()][string]$RuntimeDirectory = ''
    )
    $file = "/etc/sudoers.d/$DropInName"
    if ([string]::IsNullOrWhiteSpace($User)) {
        return @{ User = ''; Commands = @(); Probe = @(); Marker = $null; File = $file; Rule = ''; DropInName = $DropInName }
    }
    # Get-PoolStorageMountTier returns its list as one object; @() would nest it.
    if (-not $PSBoundParameters.ContainsKey('Tier')) { $Tier = Get-PoolStorageMountTier }
    if (-not $Uid) { $Uid = (& id -u $User 2>$null | Out-String).Trim() }
    if (-not $Gid) { $Gid = (& id -g $User 2>$null | Out-String).Trim() }
    $grants = [System.Collections.Generic.List[string]]::new()
    foreach ($t in @($Tier | Where-Object { $_ })) {
        $mountCommand = Get-PoolStorageMountCommand -Config $t -Uid $Uid -Gid $Gid -RuntimeDirectory $RuntimeDirectory
        $local = ConvertTo-PoolStorageSudoersWord -Word $mountCommand.LocalPath
        $grants.Add("$MkdirPath -p $local")
        $grants.Add("$MountPath " + (($mountCommand.Argument | ForEach-Object { ConvertTo-PoolStorageSudoersWord -Word $_ }) -join ' '))
        $grants.Add("$UmountPath $local")
    }
    $commands = @(@($MkdirPath, $MountPath, $UmountPath) | Where-Object { $_ })
    foreach ($c in $commands) { $grants.Add("$c --version") }
    $hash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData(
            [System.Text.Encoding]::UTF8.GetBytes("$User`n" + ($grants -join "`n"))), 0, 8).ToLowerInvariant()
    $marker = @($TruePath, "yuruna-poolstorage-$hash")
    $grants.Add("$TruePath yuruna-poolstorage-$hash")
    $rule = "$User ALL=(root) NOPASSWD: $($grants -join ', ')"
    $probe = @(@($commands | ForEach-Object { , @($_, '--version') }) + @(, $marker))
    return @{ User = $User; Commands = $commands; Probe = $probe; Marker = $marker; File = $file; Rule = $rule; DropInName = $DropInName }
}

<#
.SYNOPSIS
The storage tiers the Linux mount path will mount: pool and stash, each only when configured. Read from test.config.yml; an unreadable configuration yields none.
#>
function Get-PoolStorageMountTier {
    [CmdletBinding()]
    [OutputType([object[]])]
    param()
    $tiers = @()
    try { $pool = Get-YurunaPoolStorageConfig -WarningAction SilentlyContinue; if ($pool) { $tiers += $pool } } catch { Write-Verbose "pool tier: $($_.Exception.Message)" }
    try { $stash = Get-YurunaStashStorageConfig; if ($stash) { $tiers += $stash } } catch { Write-Verbose "stash tier: $($_.Exception.Message)" }
    try {
        $images = Get-ImageStorageConfig
        if ($images -and -not $images.SharedNas) { $tiers += $images }
    } catch { Write-Verbose "images tier: $($_.Exception.Message)" }
    return , $tiers
}

<#
.SYNOPSIS
Returns the operator-facing lines for the one-time Linux passwordless-sudo precondition: an /etc/sudoers.d drop-in granting the test account NOPASSWD mkdir/mount/umount (mkdir is needed when localPath sits under a root-owned parent like /mnt). The unattended RUNNER cannot self-install it (its mount path runs `sudo -n`, which never prompts, and /etc/sudoers.d needs root); an interactive operator can, via Set-PoolStorageSudoers. Pure (caller passes the account + binary paths); returns an empty array for a blank user.
#>
function Get-PoolStorageLinuxSudoHint {
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$User,
        [Parameter()][string]$MkdirPath  = '/usr/bin/mkdir',
        [Parameter()][string]$MountPath  = '/usr/bin/mount',
        [Parameter()][string]$UmountPath = '/usr/bin/umount',
        [Parameter()][string]$TruePath   = '/usr/bin/true',
        [Parameter()][string]$DropInName = 'yuruna-poolstorage',
        [Parameter()][AllowNull()][object[]]$Tier
    )
    if ([string]::IsNullOrWhiteSpace($User)) { return @() }
    $specArguments = @{ User = $User; MkdirPath = $MkdirPath; MountPath = $MountPath; UmountPath = $UmountPath; TruePath = $TruePath; DropInName = $DropInName }
    if ($PSBoundParameters.ContainsKey('Tier')) { $specArguments['Tier'] = $Tier }
    $spec = Get-PoolStorageSudoSpec @specArguments
    # printf, not echo: the rule escapes sudoers separators with backslashes,
    # which some shells' echo would interpret.
    return @(
        "Fix (one-time, run as a sudoer -- the unattended runner cannot self-install this: 'sudo -n' never prompts and /etc/sudoers.d needs root; from an interactive session Sync-HostConfiguration installs it for you):",
        "  printf '%s\n' '$($spec.Rule)' | sudo tee $($spec.File) >/dev/null",
        "  sudo chmod 0440 $($spec.File) && sudo visudo -cf $($spec.File)",
        "Then re-run Test-RunnerConfig. (Adjust the binary paths if your distro differs.)"
    )
}

<#
.SYNOPSIS
Resolves the mkdir/mount/umount binary paths the poolStorage mount actually invokes, falling back to the conventional /usr/bin/* when a lookup comes up empty. Shared by the drop-in installer, the operator hint, and the readiness probe so all three name the very same commands.
#>
function Get-PoolStorageSudoCommandPath {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    $resolve = {
        param($name, $fallback)
        # sudoers matches the FULLY-QUALIFIED command sudo resolves via
        # secure_path, so a rule written against the wrong path silently never
        # matches and the mount keeps failing as if no rule existed.
        $src = (Get-Command -CommandType Application -Name $name -ErrorAction SilentlyContinue | Select-Object -First 1).Source
        if ([string]::IsNullOrWhiteSpace($src)) { $fallback } else { $src }
    }
    return @{
        Mkdir  = (& $resolve 'mkdir'  '/usr/bin/mkdir')
        Mount  = (& $resolve 'mount'  '/usr/bin/mount')
        Umount = (& $resolve 'umount' '/usr/bin/umount')
        True   = (& $resolve 'true'   '/usr/bin/true')
    }
}

<#
.SYNOPSIS
True when passwordless sudo is ALREADY in effect for every command the poolStorage mount runs. Non-Linux returns $true (those mounts need no sudo).
.DESCRIPTION
Each command's harmless `--version` is executed through `sudo -n -k`: -n
forbids a password prompt, while -k WITH a command ignores the timestamp for
that invocation without clearing the operator's shared authorization. A list
query (`sudo -n -l`) proves permission, not NOPASSWD, and succeeds for ordinary
password-protected sudo while setup keeps its credential cache warm.

Biased toward $false: any check that is not a clean 0 reports "not configured". For the installer a redundant re-install merely re-prompts once, whereas a false "already configured" would leave the mount broken exactly as before. Callers use it in the other direction too -- to STOP printing the "install this drop-in" instructions at an operator who already has it installed, which otherwise reads as the install having silently failed.
#>
function Test-PoolStorageSudoReady {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter()][string[]]$Commands = @(),
        # Whole command lines (each an argument array) to run instead of
        # "<command> --version"; the drop-in's marker is one of them.
        [Parameter()][object[]]$Probe = @()
    )
    if (-not $IsLinux) { return $true }
    $lines = @($Probe | Where-Object { $_ })
    if ($lines.Count -eq 0) {
        if (-not $Commands -or $Commands.Count -eq 0) {
            $p = Get-PoolStorageSudoCommandPath
            $Commands = @($p.Mkdir, $p.Mount, $p.Umount)
        }
        $lines = @($Commands | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { , @($_, '--version') })
    }
    foreach ($line in $lines) {
        $rc = Invoke-PoolStorageProcess -FilePath 'sudo' -ArgumentList (@('-n', '-k') + @($line)) -TimeoutSeconds 15
        if ($rc -ne 0) { return $false }
    }
    return $true
}

<#
.SYNOPSIS
Idempotently installs the Linux passwordless-sudo drop-in the poolStorage mount needs, prompting an interactive operator ONCE when authorization is needed. A noninteractive caller may use existing sudo authorization but never prompts.
.DESCRIPTION
The mount path runs `sudo -n mount/mkdir/umount` (never prompts), so without an /etc/sudoers.d drop-in granting those NOPASSWD it fails and the runner buffers locally. An operator running Sync-HostConfiguration IS at a terminal and can supply the password once. This:

  1. Is Linux-only (macOS mounts via `mount_smbfs -N` with no sudo; Windows uses SMB mappings) -- returns Action='unsupported' elsewhere.
  2. Resolves the account (current user) and the REAL mkdir/mount/umount paths (sudo matches the fully-qualified command), so the rule matches how the mount actually invokes them.
  3. Proves passwordless sudo for those commands is ALREADY in effect with uncached version probes; if so it is a no-op (Action='present').
  4. Otherwise writes the drop-in and validates it with `visudo -cf` (removing it again if validation fails). Interactive sudo inherits the terminal so its one password prompt reaches the operator. A noninteractive caller uses bounded `sudo -n` calls and an already-authorized cache.
  5. Repeats the uncached command probes before reporting success, so a later overriding sudoers rule cannot masquerade as a working installation.

Returns @{ Action = unsupported|present|installed|failed|skipped|whatif; DropInPath; Rule; Message }. Honors -WhatIf (Action='whatif', writes nothing) and -NonInteractive (no password prompts; Action='skipped' with the hint when sudo is not already authorized).
.PARAMETER Tier
The storage tiers the rule grants, as Get-PoolStorageSudoSpec takes them. A caller that mounts tiers it has already resolved passes them, because the configured tiers are read only from YURUNA_CONFIG_PATH.
#>
function Set-PoolStorageSudoers {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = '"sudoers" is the singular domain term for the sudo policy system (/etc/sudoers, /etc/sudoers.d); it is not a plural of "sudoer".')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '',
        Justification = 'Interactive operator flow: the sudo password prompt and progress must reach the console the operator is watching, not an information stream a caller might capture.')]
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param(
        [Parameter()][AllowEmptyString()][string]$User = '',
        [switch]$NonInteractive,
        [Parameter()][AllowNull()][object[]]$Tier
    )
    if (-not $IsLinux) {
        return @{ Action = 'unsupported'; DropInPath = ''; Rule = ''; Message = (Format-YurunaOperatorMessage -Key 'runner.operator_f5182563134ccc5d') }
    }
    if ([string]::IsNullOrWhiteSpace($User)) {
        try { $User = (& id -un 2>$null | Out-String).Trim() } catch { $User = '' }
        if ([string]::IsNullOrWhiteSpace($User)) { $User = "$($env:USER)".Trim() }
    }
    if ([string]::IsNullOrWhiteSpace($User)) {
        return @{ Action = 'failed'; DropInPath = ''; Rule = ''; Message = (Format-YurunaOperatorMessage -Key 'runner.operator_86312bcc38bf3748') }
    }

    $paths  = Get-PoolStorageSudoCommandPath
    $mkdir  = $paths.Mkdir
    $mount  = $paths.Mount
    $umount = $paths.Umount
    $tierArgument = @{}
    if ($PSBoundParameters.ContainsKey('Tier')) { $tierArgument['Tier'] = $Tier }
    try {
        $spec = Get-PoolStorageSudoSpec -User $User -MkdirPath $mkdir -MountPath $mount -UmountPath $umount -TruePath $paths.True @tierArgument
    } catch {
        return @{ Action = 'failed'; DropInPath = '/etc/sudoers.d/yuruna-poolstorage'; Rule = ''; Message = "$($_.Exception.Message)" }
    }

    # Idempotency: is the rule for the current storage configuration already in
    # effect? The marker probe fails for a drop-in written for other mount
    # points, or for the bare-binary grant older releases wrote, which the
    # narrow rule replaces.
    if (Test-PoolStorageSudoReady -Probe $spec.Probe) {
        return @{ Action = 'present'; DropInPath = $spec.File; Rule = $spec.Rule; Message = (Format-YurunaOperatorMessage -Key 'runner.operator_7a2644594a03553e' -Arguments @{ user = "$User" }) }
    }

    if ($NonInteractive -and (Invoke-PoolStorageProcess -FilePath 'sudo' -ArgumentList @('-n', '-v') -TimeoutSeconds 15) -ne 0) {
        return @{ Action = 'skipped'; DropInPath = $spec.File; Rule = $spec.Rule; Message = (Format-YurunaOperatorMessage -Key 'runner.operator_3f1222f3734c430b' -Arguments @{ join = "$((Get-PoolStorageLinuxSudoHint -User $User -MkdirPath $mkdir -MountPath $mount -UmountPath $umount -TruePath $paths.True @tierArgument) -join ' ')" }) }
    }
    if (-not $PSCmdlet.ShouldProcess($spec.File, (Format-YurunaOperatorMessage -Key 'runner.operator_5276d666b1441ef9' -Arguments @{ user = "$User" }))) {
        return @{ Action = 'whatif'; DropInPath = $spec.File; Rule = $spec.Rule; Message = (Format-YurunaOperatorMessage -Key 'runner.operator_8fe9554f294d1183' -Arguments @{ rule = "$($spec.Rule)" }) }
    }

    # Install interactively. sudo is run so its ONE password prompt reaches the
    # operator's terminal (NOT via Invoke-PoolStorageProcess, which closes stdin
    # and redirects the streams away from the tty); the cached credential covers
    # the chmod/visudo that follow. Piping the rule to `sudo tee` is the same
    # idiom the operator hint documents; PowerShell appends the trailing newline a
    # sudoers file wants.
    $announce = Format-YurunaOperatorMessage -Key 'runner.operator_db6414f7fa84b289' -Arguments @{ file = "$($spec.File)" }
    if ($NonInteractive) { Write-Host $announce } else { Write-YurunaSudoNotice -Reasons @($announce) }
    $temporary = ''
    try {
        if ($NonInteractive) {
            # The rule contains no secret. A file lets the bounded native helper
            # keep stdin closed while install publishes the final 0440 mode in
            # one command; no captured child can ask for another password.
            $temporary = [IO.Path]::GetTempFileName()
            [IO.File]::WriteAllText($temporary, "$($spec.Rule)`n", [Text.UTF8Encoding]::new($false))
            $installArgs = @('-n', 'install', '-m', '0440', $temporary, $spec.File)
            $install = Invoke-PoolStorageProcessResult -FilePath 'sudo' -ArgumentList $installArgs -TimeoutSeconds 15
            if ($install.ExitCode -ne 0) {
                throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_e5734bccf5e0076c' -Arguments @{ join = "$($installArgs -join ' ')"; exitCode = "$($install.ExitCode)"; output = "$(Get-PoolStorageProcessErrorDetail -StdErr $install.StdErr)" })
            }
            $chmodRc = 0
            $validation = Invoke-PoolStorageProcessResult -FilePath 'sudo' -ArgumentList @('-n', 'visudo', '-cf', $spec.File) -TimeoutSeconds 15
            $visudoRc = $validation.ExitCode
            $visudoOut = "$($validation.StdOut)`n$($validation.StdErr)".Trim()
        } else {
            $spec.Rule | & sudo -p (Get-YurunaSudoPrompt -Reason "install $($spec.File) so the pool share mounts run without a password") tee $spec.File | Out-Null
            $teeRc = $LASTEXITCODE
            if ($teeRc -ne 0) {
                return @{ Action = 'failed'; DropInPath = $spec.File; Rule = $spec.Rule; Message = (Format-YurunaOperatorMessage -Key 'runner.operator_cf16b3b8b709addd' -Arguments @{ file = "$($spec.File)"; teeRc = "$teeRc"; join = "$((Get-PoolStorageLinuxSudoHint -User $User -MkdirPath $mkdir -MountPath $mount -UmountPath $umount -TruePath $paths.True @tierArgument) -join ' ')" }) }
            }
            & sudo chmod 0440 $spec.File | Out-Null
            $chmodRc = $LASTEXITCODE
            $visudoOut = (& sudo visudo -cf $spec.File 2>&1 | Out-String).Trim()
            $visudoRc = $LASTEXITCODE
        }
        if ($chmodRc -ne 0 -or $visudoRc -ne 0) {
            # A syntactically invalid drop-in can break sudo for EVERY command, so
            # remove it rather than leave it in place.
            if ($NonInteractive) {
                $null = Invoke-PoolStorageProcess -FilePath 'sudo' -ArgumentList @('-n', 'rm', '-f', $spec.File) -TimeoutSeconds 15
            } else {
                & sudo rm -f $spec.File | Out-Null
            }
            return @{ Action = 'failed'; DropInPath = $spec.File; Rule = $spec.Rule; Message = (Format-YurunaOperatorMessage -Key 'runner.operator_19bf4f38e92c1bb1' -Arguments @{ chmodRc = "$chmodRc"; visudoRc = "${visudoRc}"; visudoOut = "$visudoOut"; join = "$((Get-PoolStorageLinuxSudoHint -User $User -MkdirPath $mkdir -MountPath $mount -UmountPath $umount -TruePath $paths.True @tierArgument) -join ' ')" }) }
        }
        if (-not (Test-PoolStorageSudoReady -Probe $spec.Probe)) {
            # Keep a valid rule for inspection: another matching rule may be
            # overriding it, and deleting this one cannot repair that policy.
            throw [UnauthorizedAccessException]::new("sudo -n -k <probe> != 0; NOPASSWD: $(($spec.Probe | ForEach-Object { $_ -join ' ' }) -join ', ')")
        }
        return @{ Action = 'installed'; DropInPath = $spec.File; Rule = $spec.Rule; Message = (Format-YurunaOperatorMessage -Key 'runner.operator_59aa4c1b646b2e46' -Arguments @{ file = "$($spec.File)"; user = "$User" }) }
    } catch {
        return @{ Action = 'failed'; DropInPath = $spec.File; Rule = $spec.Rule; Message = (Format-YurunaOperatorMessage -Key 'runner.operator_6227c4e7e4952085' -Arguments @{ file = "$($spec.File)"; message = "$($_.Exception.Message)"; join = "$((Get-PoolStorageLinuxSudoHint -User $User -MkdirPath $mkdir -MountPath $mount -UmountPath $umount -TruePath $paths.True @tierArgument) -join ' ')" }) }
    } finally {
        if ($temporary) { Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue }
    }
}

# See https://yuruna.link/4213a0b3-00c8
function Join-PoolStoragePath {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$LocalPath,
        [Parameter(Mandatory)][string]$SubPath
    )
    if ($LocalPath -notmatch '^[A-Za-z]:') {
        return (Join-Path $LocalPath $SubPath)
    }
    $base = if ($LocalPath -match '^[A-Za-z]:$') { "${LocalPath}\" } else { $LocalPath }
    return [System.IO.Path]::Combine($base, $SubPath)
}

function Confirm-YurunaLabStorageCopy {
    <# .SYNOPSIS
    Offer to copy a previous lab folder only when it can be found.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$PreviousPath,
        [Parameter(Mandatory)][string]$Destination
    )

    if (-not (Test-YurunaCanPrompt)) { return $false }
    if ($Source -match '^[A-Za-z]:$') { $Source += '\' }
    $probe = Invoke-PoolStorageBoundedScript -TimeoutSeconds $script:PoolStorageProbeTimeoutSeconds -ArgumentList @($Source) -ScriptBlock {
        param($path)
        try { return [bool]([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::Directory) }
        catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return $false }
    }
    if ($probe.TimedOut -or $probe.Error) {
        Write-Warning "Could not check previous lab storage at '$PreviousPath'. Setup will continue without copying it. $($probe.Error)"
        return $false
    }
    if (-not $probe.Result) { return $false }

    return (Read-YurunaYesNo -Question "Copy previous lab data from '$PreviousPath' to '$Destination'?")
}

# --- REGION: Get-YurunaSyzygyStorageRootType
function Get-YurunaSyzygyStorageRootType {
    <# .SYNOPSIS
    Return the directory creation and tagging primitives for Syzygy storage.
    #>
    [CmdletBinding()]
    [OutputType([type])]
    param()

    if ('Yuruna.SyzygyStorageRoot' -as [type]) { return ('Yuruna.SyzygyStorageRoot' -as [type]) }
    # Directory.CreateDirectory succeeds even when another caller made the
    # directory. Only the caller whose exclusive mkdir won may write the tag.
    return (Add-Type -PassThru -TypeDefinition @'
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

namespace Yuruna {
    public static class SyzygyStorageRoot {
        private const int UnixAlreadyExists = 17;
        private const int WindowsAlreadyExists = 183;

        [DllImport("libc", EntryPoint = "mkdir", SetLastError = true)]
        private static extern int UnixMkdir([MarshalAs(UnmanagedType.LPUTF8Str)] string path, uint mode);

        [DllImport("kernel32.dll", EntryPoint = "CreateDirectoryW", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool WindowsMkdir(string path, IntPtr attributes);

        public static bool TryCreate(string path) {
            bool windows = RuntimeInformation.IsOSPlatform(OSPlatform.Windows);
            bool created = windows ? WindowsMkdir(path, IntPtr.Zero) : UnixMkdir(path, 511) == 0; // 0777 before umask
            int error = Marshal.GetLastPInvokeError();
            if (created) return true;
            if (error == (windows ? WindowsAlreadyExists : UnixAlreadyExists) && Directory.Exists(path)) return false;
            throw new IOException($"Could not create '{path}': {new Win32Exception(error).Message}");
        }

        public static void WriteTag(string path, string hostTag) {
            string marker = Path.Combine(path, "syzygy.tag");
            string pending = Path.Combine(path, ".syzygy-tag-" + Guid.NewGuid().ToString("N"));
            bool ownsPending = false;
            try {
                byte[] text = Encoding.UTF8.GetBytes(hostTag);
                using (var file = new FileStream(pending, FileMode.CreateNew, FileAccess.Write, FileShare.None)) {
                    ownsPending = true;
                    file.Write(text, 0, text.Length);
                }
                File.Move(pending, marker, false);
            } catch (Exception failure) {
                // The caller won mkdir. Undo an empty failed creation so a
                // retry can create and tag it. Preserve any directory data.
                try {
                    if (ownsPending) File.Delete(pending);
                    Directory.Delete(path, false);
                }
                catch (Exception cleanup) {
                    throw new IOException($"{failure.Message} Could not remove empty directory '{path}': {cleanup.Message}", failure);
                }
                throw;
            }
        }
    }
}
'@)
}

function Copy-YurunaLabStorageDirectory {
    <#
    .SYNOPSIS
    Copy lab storage into its selected directory while retaining the source.
    .DESCRIPTION
    A destination file that already matches may be from an interrupted copy.
    Reuse it, and refuse a file with different contents. A new file is copied
    beside its destination and published without replacement so another lab's
    concurrent write cannot be lost. Do not traverse file system links into
    data outside the selected trees.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Destination, [switch]$ExcludePoolImages)

    $sourcePath = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($Source))
    $targetPath = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($Destination))
    $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    if ([string]::Equals($sourcePath, $targetPath, $comparison)) { return }
    $separator = [IO.Path]::DirectorySeparatorChar
    if ($targetPath.StartsWith($sourcePath.TrimEnd($separator) + $separator, [StringComparison]::OrdinalIgnoreCase) -or
        $sourcePath.StartsWith($targetPath.TrimEnd($separator) + $separator, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The previous and selected lab storage directories must not contain each other.'
    }
    if (-not $PSCmdlet.ShouldProcess($targetPath, "Copy lab storage from '$sourcePath'")) { return }

    $pending = [Collections.Generic.Queue[object]]::new()
    $pending.Enqueue(@{ Source = [IO.DirectoryInfo]::new($sourcePath); Target = $targetPath })
    while ($pending.Count -gt 0) {
        $directory = $pending.Dequeue()
        if (-not $directory.Source.Exists) { throw "The previous lab storage directory '$($directory.Source.FullName)' could not be read." }
        $targetDirectory = [IO.DirectoryInfo]::new($directory.Target)
        if (($directory.Source.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $targetDirectory.LinkTarget) {
            throw "Lab storage copy cannot traverse a link at '$($directory.Source.FullName)' or '$($directory.Target)'."
        }
        [void][IO.Directory]::CreateDirectory($directory.Target)
        foreach ($item in $directory.Source.EnumerateFileSystemInfos()) {
            # Ownership belongs to the directory, not to the copied data.
            if ([string]::Equals($directory.Target, $targetPath, $comparison) -and
                ($item.Name -ieq 'syzygy.tag' -or ($ExcludePoolImages -and $item.Name -ieq 'images'))) { continue }
            $destinationPath = Join-Path $directory.Target $item.Name
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Lab storage copy cannot traverse the link '$($item.FullName)'."
            }
            if ($item -is [IO.DirectoryInfo]) {
                $pending.Enqueue(@{ Source = $item; Target = $destinationPath })
                continue
            }
            $destinationFile = [IO.FileInfo]::new($destinationPath)
            if ($destinationFile.LinkTarget) { throw "Lab storage copy cannot traverse the link '$destinationPath'." }
            $sourceLength = $item.Length
            $sourceTime = $item.LastWriteTimeUtc
            $temporaryPath = ''
            try {
                if ($destinationFile.Exists) {
                    if ($sourceLength -ne $destinationFile.Length -or
                        (Get-FileHash -LiteralPath $item.FullName -ErrorAction Stop).Hash -cne
                        (Get-FileHash -LiteralPath $destinationPath -ErrorAction Stop).Hash) {
                        throw "A different file already exists at '$destinationPath'. Choose a different LabFolder or reconcile the files before retrying."
                    }
                } else {
                    $temporaryPath = Join-Path $directory.Target ('.yuruna-lab-copy-' + [Guid]::NewGuid().ToString('N'))
                    [IO.File]::Copy($item.FullName, $temporaryPath, $false)
                }
                $item.Refresh()
                if (-not $item.Exists -or $item.Length -ne $sourceLength -or $item.LastWriteTimeUtc -ne $sourceTime) {
                    throw "The previous lab file '$($item.FullName)' changed during the copy. Close writers to this file and retry."
                }
                if ($temporaryPath) { [IO.File]::Move($temporaryPath, $destinationPath, $false) }
            } finally {
                if ($temporaryPath -and [IO.File]::Exists($temporaryPath)) {
                    Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction Stop
                }
            }
        }
    }
}

<#
.SYNOPSIS
Copies a source directory to <LocalPath>/<DestSubPath>/ on the share, cross-platform (robocopy / rsync / cp) with every copy run through a wall-clock-bounded subprocess so a NAS stalling mid-copy cannot freeze the loop. Best-effort: a failure logs + returns $false, never throws. Cycle folders are immutable, so this copies (does not mirror-delete).
#>
function Sync-YurunaPoolStorageFolder {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Config,
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$DestSubPath
    )
    if (-not (Test-Path -LiteralPath $Source)) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_501c6379ea2aace7' -Arguments @{ source = "$Source" })
        return $false
    }
    if (-not (Connect-YurunaPoolStorage -Config $Config)) { return $false }
    $dest = Join-PoolStoragePath -LocalPath $Config.LocalPath -SubPath $DestSubPath
    if (-not $PSCmdlet.ShouldProcess($dest, "Replicate $Source")) { return $false }
    try {
        if (-not (Test-Path -LiteralPath $dest)) { New-Item -ItemType Directory -Force -Path $dest | Out-Null }
        if ($IsWindows) {
            # robocopy exit codes 0-7 are success (>=8 = failure); 124 = our
            # timeout; <0 = failed to start. Only 0-7 is success.
            $rc = Invoke-PoolStorageProcess -FilePath 'robocopy' -ArgumentList @($Source, $dest, '/E', '/R:1', '/W:1', '/NFL', '/NDL', '/NJH', '/NJS') -TimeoutSeconds $script:PoolStorageCopyTimeoutSeconds
            if ($rc -lt 0 -or $rc -ge 8) { throw "robocopy rc=$rc" }
        } elseif (Get-Command rsync -ErrorAction SilentlyContinue) {
            # --timeout aborts on an I/O stall (a wedged-but-not-errored mount)
            # precisely, without killing a legitimately slow-but-progressing copy;
            # the process cap is the outer backstop.
            $rc = Invoke-PoolStorageProcess -FilePath 'rsync' -ArgumentList @('-a', '--timeout=120', "$Source/", "$dest/") -TimeoutSeconds $script:PoolStorageCopyTimeoutSeconds
            if ($rc -ne 0) { throw "rsync rc=$rc" }
        } elseif (Get-Command cp -ErrorAction SilentlyContinue) {
            $rc = Invoke-PoolStorageProcess -FilePath 'cp' -ArgumentList @('-a', "$Source/.", $dest) -TimeoutSeconds $script:PoolStorageCopyTimeoutSeconds
            if ($rc -ne 0) { throw "cp rc=$rc" }
        } else {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_8b070056a493049b' -Arguments @{ source = "$Source" })
            return $false
        }
    } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_5bf03f38be9705a8' -Arguments @{ source = "$Source"; dest = "$dest"; message = "$($_.Exception.Message)" })
        return $false
    }
    Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_7a351e8e05ccfcd0' -Arguments @{ source = "$Source"; dest = "$dest" }) -InformationAction Continue
    return $true
}

# --- REGION: Replicator: fail-fast, atomic, backlog-draining
# The host->pool copy is driven by Invoke-PoolStorageReplication (run at cycle end by
# the outer runner, single-instance via a lock file). It copies EVERY
# not-yet-replicated cycle (oldest first), each atomically (a cycle is committed
# only after its copy AND a .yuruna-complete sentinel succeed, then recorded in a
# LOCAL ledger that is the source of truth). The pool share has no live reader, so
# correctness rests on the local ledger, not on share-side atomicity.

function Get-PoolStorageServerName {
    <#
    .SYNOPSIS
    Extracts the bare server host from a share path: '\\srv\share' / '//user@srv/share/sub' -> 'srv'. Pure + testable.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$NetworkPath)
    $bare = Get-PoolStorageBareShare -Path $NetworkPath -WithoutUser
    return (($bare -split '/', 2)[0]).Trim()
}

<#
.SYNOPSIS
Returns $true when the server in a share path resolves to loopback ONLY -- the share is served by THIS machine. A name that resolves to nothing, to a routable address, or to a mix is not local. Best-effort: any resolver error => $false.
.DESCRIPTION
A lab whose storage lives on this machine and a lab backed by a NAS carry IDENTICAL networkStorage values: same share path, same account, same mount point. The host alias is the ONLY difference between them, so "is this storage local?" cannot be answered from test.config.yml -- it is a resolver question, and this is where it is asked. Callers that must not mistake a NAS-backed machine for a self-hosting one (a storage step deciding whether its work is already done) gate on this rather than on the config or on a live mount, either of which looks the same both ways.
#>
function Test-PoolStorageServerIsLocal {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter()][AllowEmptyString()][string]$NetworkPath)
    if ([string]::IsNullOrWhiteSpace($NetworkPath)) { return $false }
    $server = Get-PoolStorageServerName -NetworkPath $NetworkPath
    if ([string]::IsNullOrWhiteSpace($server)) { return $false }
    try {
        $addresses = @([System.Net.Dns]::GetHostAddresses($server))
        if ($addresses.Count -eq 0) { return $false }
        foreach ($address in $addresses) {
            if (-not [System.Net.IPAddress]::IsLoopback($address)) { return $false }
        }
        return $true
    } catch {
        Write-Verbose "Test-PoolStorageServerIsLocal($server): $($_.Exception.Message)"
        return $false
    }
}

<#
.SYNOPSIS
Returns $true when poolStorage may proceed to mount, $false when mounting would force Get-Password to AUTO-GENERATE a junk SMB password (empty vaultKey AND no existing vault entry); a nonempty vaultKey or an already-stored entry proceeds. Pure: takes the resolved booleans, no I/O.
#>
function Test-PoolStorageVaultDecision {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter()][AllowNull()][string]$VaultKey,
        [Parameter(Mandatory)][bool]$EntryExists
    )
    if (-not [string]::IsNullOrWhiteSpace($VaultKey)) { return $true }
    return $EntryExists
}

<#
.SYNOPSIS
Returns the cycle names present locally but not yet in the ledger's replicated set, OLDEST FIRST (lexical order == cycle order via the zero-padded 6-digit prefix). Pure: names + ledger in, names out.
#>
function Get-PoolStoragePendingSet {
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
    param(
        [Parameter()][AllowNull()][string[]]$LocalNames,
        [Parameter()][AllowNull()]$Ledger
    )
    if (-not $LocalNames) { return @() }
    $replicated = @{}
    if ($Ledger -is [System.Collections.IDictionary] -and $Ledger.Contains('replicated') -and
        $Ledger['replicated'] -is [System.Collections.IDictionary]) {
        foreach ($k in $Ledger['replicated'].Keys) { $replicated[[string]$k] = $true }
    }
    $seen = @{}
    $pending = [System.Collections.Generic.List[string]]::new()
    foreach ($n in $LocalNames) {
        $name = [string]$n
        if ($name -notmatch '^\d{6}\..+\..+\..+') { continue }
        if ($replicated.ContainsKey($name) -or $seen.ContainsKey($name)) { continue }
        $seen[$name] = $true
        $pending.Add($name)
    }
    return @($pending | Sort-Object)
}

<#
.SYNOPSIS
Produces a new ledger object = old replicated set + newly committed cycles (name -> NowUtc) + updated scalar status fields, pruning any replicated entry whose cycle no longer exists locally (rotation deletes local folders; the share copy is then the durable one). Pure: no Get-Date, no I/O.
#>
function Merge-PoolStorageLedger {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary], [System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter()][AllowNull()]$Ledger,
        [Parameter()][AllowNull()][string[]]$Committed,
        [Parameter()][AllowNull()][hashtable]$Status,
        [Parameter()][AllowNull()][string[]]$LocalNames,
        [Parameter()][string]$NowUtc = ''
    )
    $replicated = [ordered]@{}
    if ($Ledger -is [System.Collections.IDictionary] -and $Ledger.Contains('replicated') -and
        $Ledger['replicated'] -is [System.Collections.IDictionary]) {
        foreach ($k in $Ledger['replicated'].Keys) { $replicated[[string]$k] = [string]$Ledger['replicated'][$k] }
    }
    if ($Committed) { foreach ($c in $Committed) { $replicated[[string]$c] = $NowUtc } }
    if ($null -ne $LocalNames) {
        $localSet = @{}
        foreach ($n in $LocalNames) { $localSet[[string]$n] = $true }
        $kept = [ordered]@{}
        foreach ($k in $replicated.Keys) { if ($localSet.ContainsKey([string]$k)) { $kept[[string]$k] = $replicated[$k] } }
        $replicated = $kept
    }
    $out = [ordered]@{ replicated = $replicated }
    # See https://yuruna.link/4213a0b3-00c9
    if ($Ledger -is [System.Collections.IDictionary]) {
        foreach ($lk in $Ledger.Keys) {
            if ([string]$lk -eq 'replicated') { continue }
            $out[[string]$lk] = $Ledger[$lk]
        }
    }
    if ($Status) { foreach ($sk in $Status.Keys) { $out[[string]$sk] = $Status[$sk] } }
    return $out
}

<#
.SYNOPSIS
Loads runtime/poolstorage.state.json, degrading to an empty ledger shape on absence/corruption (never throws).
#>
function Read-PoolStorageLedger {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary], [System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][string]$RuntimeDir)
    $empty = [ordered]@{ replicated = [ordered]@{} }
    $path = Join-Path $RuntimeDir 'poolstorage.state.json'
    if (-not (Test-Path -LiteralPath $path)) { return $empty }
    try {
        $raw = Get-Content -Raw -LiteralPath $path -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) { return $empty }
        $obj = $raw | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if (-not ($obj -is [System.Collections.IDictionary])) { return $empty }
        if (-not $obj.Contains('replicated') -or -not ($obj['replicated'] -is [System.Collections.IDictionary])) {
            $obj['replicated'] = [ordered]@{}
        }
        return $obj
    } catch {
        Write-Verbose "Read-PoolStorageLedger: $($_.Exception.Message)"
        return $empty
    }
}

<#
.SYNOPSIS
Persists the ledger atomically (temp + rename) via the shared state-file primitive, with a direct fallback if it is not loaded.
#>
function Write-PoolStorageLedger {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$RuntimeDir,
        [Parameter(Mandatory)]$Ledger
    )
    if (-not (Test-Path -LiteralPath $RuntimeDir)) { New-Item -ItemType Directory -Force -Path $RuntimeDir | Out-Null }
    $path = Join-Path $RuntimeDir 'poolstorage.state.json'
    if (-not $PSCmdlet.ShouldProcess($path, (Format-YurunaOperatorMessage -Key 'runner.operator_923da7b559ecd48e'))) { return $false }
    if (Get-Command Write-YurunaStateFileJson -ErrorAction SilentlyContinue) {
        return (Write-YurunaStateFileJson -Path $path -InputObject $Ledger -Depth 6 -Confirm:$false)
    }
    try {
        $json = $Ledger | ConvertTo-Json -Depth 6 -Compress
        [System.IO.File]::WriteAllText($path, $json, [System.Text.UTF8Encoding]::new($false))
        return $true
    } catch {
        Write-Verbose "Write-PoolStorageLedger fallback failed: $($_.Exception.Message)"
        return $false
    }
}

<#
.SYNOPSIS
Collapses a cycle folder's transient on-disk leaf ('<base>.incomplete' / '<base>' / '<base>.aborted.<UTC>') to its STABLE identity '<base>'; keying the map/dest/ledger on this -- not the raw leaf -- stops a SIGKILLed cycle from being replicated twice (once as .incomplete, again as .aborted.<UTC> after boot-recovery renames it). Prefers the canonical Get-CycleFolderIdentity when loaded; the inline fallback mirrors it so the module stays self-contained + unit-testable.
#>
function Get-PoolStorageCycleIdentity {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name)
    if (Get-Command Get-CycleFolderIdentity -ErrorAction SilentlyContinue) {
        return (Get-CycleFolderIdentity -Path $Name)
    }
    $leaf = Split-Path -Leaf $Name
    return ($leaf -replace '\.incomplete$', '' -replace '\.aborted\.[^/\\]+$', '')
}

# Get-PoolStorageLocalCycleMap returns identity -> full path for every cycle folder
# under LogDir, scanning the top level AND each history.YYYY-MM-DD/ bucket (a long
# NAS outage can let uncopied cycles rotate into history). The key is the stable
# cycle identity (suffixes stripped), so the three lifecycle leaf forms of one
# cycle collapse to a single entry. First-seen wins. Private I/O helper.
function Get-PoolStorageLocalCycleMap {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$LogDir)
    $map = @{}
    if (-not (Test-Path -LiteralPath $LogDir)) { return $map }
    try {
        Get-ChildItem -LiteralPath $LogDir -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^\d{6}\..+\..+\..+' } |
            ForEach-Object { $id = Get-PoolStorageCycleIdentity -Name $_.Name; if (-not $map.ContainsKey($id)) { $map[$id] = $_.FullName } }
        Get-ChildItem -LiteralPath $LogDir -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like 'history.*' } |
            ForEach-Object {
                Get-ChildItem -LiteralPath $_.FullName -Directory -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -match '^\d{6}\..+\..+\..+' } |
                    ForEach-Object { $id = Get-PoolStorageCycleIdentity -Name $_.Name; if (-not $map.ContainsKey($id)) { $map[$id] = $_.FullName } }
            }
    } catch { Write-Verbose "Get-PoolStorageLocalCycleMap: $($_.Exception.Message)" }
    return $map
}

<#
.SYNOPSIS
FAST-FAIL gate: a bounded TCP probe to <server>:445 so a dead NAS is detected in seconds instead of paying the full mount timeout; the faulted task (refused connect) is observed and the client is always disposed.
#>
function Test-PoolStorageServerReachable {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Config,
        [Parameter()][int]$TimeoutSeconds = 5
    )
    $server = Get-PoolStorageServerName -NetworkPath $Config.NetworkPath
    if ([string]::IsNullOrWhiteSpace($server)) { return $false }
    $client = $null
    try {
        $client = [System.Net.Sockets.TcpClient]::new()
        $task = $client.ConnectAsync($server, 445)
        if (-not $task.Wait([TimeSpan]::FromSeconds($TimeoutSeconds))) { return $false }
        return [bool]$client.Connected
    } catch {
        Write-Verbose "Test-PoolStorageServerReachable: $($_.Exception.Message)"
        return $false
    } finally {
        if ($client) { try { $client.Close(); $client.Dispose() } catch { $null = $_ } }
    }
}

<#
.SYNOPSIS
LOUD-FAIL pre-check: resolves a user's vault key (read-only) and refuses to mount when a mount would auto-generate a junk SMB password (empty vaultKey AND no stored entry); all read-only -- never triggers auto-generation, never writes the vault. networkUser is the single account used for every NAS connection (host-side drain AND the guest caching-proxy-service mount).
#>
function Test-PoolStorageVaultReady {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][pscustomobject]$Config)
    if ($Config.SharedNas) { return Test-PoolStorageStoredCredential -Config $Config }
    $who = $Config.NetworkUser
    if (-not (Get-Command Get-EffectiveUser -ErrorAction SilentlyContinue)) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_c280cbcfb737891c' -Arguments @{ who = "$who" })
        return $false
    }
    $vaultKey = ''
    try { $vaultKey = [string](Get-EffectiveUser -LogicalUser $who).vaultKey } catch { Write-Verbose "Get-EffectiveUser failed: $($_.Exception.Message)" }
    $resolvedKey = if ([string]::IsNullOrWhiteSpace($vaultKey)) { $who } else { $vaultKey }
    $entryExists = $false
    if (Get-Command Test-VaultEntry -ErrorAction SilentlyContinue) {
        try { $entryExists = [bool](Test-VaultEntry -VaultKey $resolvedKey) } catch { Write-Verbose "Test-VaultEntry failed: $($_.Exception.Message)" }
    }
    $ready = Test-PoolStorageVaultDecision -VaultKey $vaultKey -EntryExists $entryExists
    if (-not $ready) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_a971ee42ed80146a' -Arguments @{ who = "$who" })
    }
    return $ready
}

<#
.SYNOPSIS
STRICT pre-check: requires a REAL password to already be stored in the vault for the networkUser, returning $false when there is none. Unlike Test-PoolStorageVaultReady (which also accepts a mere nonempty vaultKey mapping and lets Get-Password AUTO-GENERATE), this never permits auto-generation: an SMB networkUser must authenticate to a PRE-EXISTING NAS account, so an auto-generated password is always junk the NAS rejects (cifs mount error(13)). Read-only. Use it before baking the credential into a VM seed so a missing credential fails fast instead of producing a VM that can never mount.
#>
function Test-PoolStorageStoredCredential {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][pscustomobject]$Config)
    $who = $Config.NetworkUser
    if ([string]::IsNullOrWhiteSpace($who)) { return $false }
    if (-not (Get-Command Test-VaultEntry -ErrorAction SilentlyContinue)) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_33ed3e2cc8c24f86' -Arguments @{ who = "$who" })
        return $false
    }
    if ($Config.SharedNas) {
        try { return [bool](Test-VaultEntry -VaultKey $Config.CredentialKey) }
        catch { Write-Verbose "Test-VaultEntry failed: $($_.Exception.Message)"; return $false }
    }
    $vaultKey = ''
    if (Get-Command Get-EffectiveUser -ErrorAction SilentlyContinue) {
        try { $vaultKey = [string](Get-EffectiveUser -LogicalUser $who).vaultKey } catch { Write-Verbose "Get-EffectiveUser failed: $($_.Exception.Message)" }
    }
    $resolvedKey = if ([string]::IsNullOrWhiteSpace($vaultKey)) { $who } else { $vaultKey }
    try { return [bool](Test-VaultEntry -VaultKey $resolvedKey) } catch { Write-Verbose "Test-VaultEntry failed: $($_.Exception.Message)"; return $false }
}

# See https://yuruna.link/4213a0b3-00ca
function Copy-PoolStorageCycle {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Config,
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$HostID,
        [Parameter(Mandatory)][string]$CycleName,
        [switch]$Verify
    )
    if (-not $PSCmdlet.ShouldProcess("$HostID/$CycleName", (Format-YurunaOperatorMessage -Key 'runner.operator_52e14c6e6ec6fecf'))) { return $false }
    $cycleRoot = Get-PoolStorageCycleRootPath -Config $Config -HostID $HostID
    $destFull  = Join-PoolStoragePath -LocalPath $cycleRoot -SubPath $CycleName
    $destSub   = "hosts/$HostID/cycles/$CycleName"
    $sentinel  = Join-PoolStoragePath -LocalPath $destFull -SubPath '.yuruna-complete'
    if ((Test-Path -LiteralPath $destFull) -and -not (Test-Path -LiteralPath $sentinel)) {
        Remove-Item -LiteralPath $destFull -Recurse -Force -ErrorAction SilentlyContinue
    }
    if (-not (Sync-YurunaPoolStorageFolder -Config $Config -Source $Source -DestSubPath $destSub -Confirm:$false)) { return $false }
    if ($Verify) {
        $check = Test-PoolStorageCycleCopy -Source $Source -Destination $destFull
        if (-not $check.ok) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_35e07aca9edeee21' -Arguments @{ cycleName = "$CycleName"; reason = "$($check.reason)" })
            $null = Remove-PoolStorageTree -Path $destFull -Confirm:$false
            return $false
        }
    }
    try {
        $stamp = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture) + "`n"
        [System.IO.File]::WriteAllText($sentinel, $stamp, [System.Text.UTF8Encoding]::new($false))
    } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_b65c4a9681a7307e' -Arguments @{ cycleName = "$CycleName"; message = "$($_.Exception.Message)" })
        return $false
    }
    return $true
}

<#
.SYNOPSIS
Compares an archived cycle folder against its local source by recursive FILE COUNT and TOTAL BYTES, returning @{ ok; reason; sourceFiles; destFiles; sourceBytes; destBytes }. Bounded; never throws.
.DESCRIPTION
Shape, not content: hashing a multi-gigabyte folder across SMB every cycle costs far more than it buys, and robocopy/rsync/cp already verify each file's own transfer. What this catches is the failure that actually happens -- a truncated or partially-copied tree from a connection that dropped mid-copy -- which a per-file transfer check cannot see because the missing files were never attempted.

Call this BEFORE the .yuruna-complete sentinel is written: the sentinel lives inside the destination, so counting after it exists always reports one extra file.
#>
function Test-PoolStorageCycleCopy {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination
    )
    $result = @{ ok = $false; reason = ''; sourceFiles = -1; destFiles = -1; sourceBytes = -1L; destBytes = -1L }
    $r = Invoke-PoolStorageBoundedScript -TimeoutSeconds $script:PoolStorageSmbCmdletTimeoutSeconds -ArgumentList @($Source, $Destination) -ScriptBlock {
        param($src, $dst)
        $tally = {
            param($root)
            $files = @(Get-ChildItem -LiteralPath $root -Recurse -File -Force -ErrorAction Stop)
            $sum = 0L
            foreach ($f in $files) { $sum += [long]$f.Length }
            return [pscustomobject]@{ Count = $files.Count; Bytes = $sum }
        }
        return [pscustomobject]@{ Src = (& $tally $src); Dst = (& $tally $dst) }
    }
    if ($r.TimedOut) {
        $result.reason = (Format-YurunaOperatorMessage -Key 'runner.operator_f850f79a304a72d3' -Arguments @{ poolStorageSmbCmdletTimeoutSeconds = "${script:PoolStorageSmbCmdletTimeoutSeconds}" })
        return $result
    }
    if ($r.Error -or -not $r.Result) {
        $result.reason = if ($r.Error) { (Format-YurunaOperatorMessage -Key 'runner.operator_25cd6465751d78a5' -Arguments @{ error = "$($r.Error)" }) } else { (Format-YurunaOperatorMessage -Key 'runner.operator_94158729db31acff') }
        return $result
    }
    $result.sourceFiles = [int]$r.Result.Src.Count
    $result.destFiles   = [int]$r.Result.Dst.Count
    $result.sourceBytes = [long]$r.Result.Src.Bytes
    $result.destBytes   = [long]$r.Result.Dst.Bytes
    if ($result.sourceFiles -ne $result.destFiles) {
        $result.reason = (Format-YurunaOperatorMessage -Key 'runner.operator_ef4dd40477e237ea' -Arguments @{ sourceFiles = "$($result.sourceFiles)"; destFiles = "$($result.destFiles)" })
        return $result
    }
    if ($result.sourceBytes -ne $result.destBytes) {
        $result.reason = (Format-YurunaOperatorMessage -Key 'runner.operator_b94dffb89e2f2cdb' -Arguments @{ sourceBytes = "$($result.sourceBytes)"; destBytes = "$($result.destBytes)" })
        return $result
    }
    $result.ok = $true
    return $result
}

<#
.SYNOPSIS
Returns the total bytes of a folder tree (recursive sum of file lengths), or -1 when it cannot be measured. Bounded; never throws. Used to size a cycle before archiving it and to record what an archived cycle cost.
#>
function Get-PoolStorageFolderSize {
    [CmdletBinding()]
    [OutputType([long])]
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return -1L }
    $r = Invoke-PoolStorageBoundedScript -TimeoutSeconds $script:PoolStorageSmbCmdletTimeoutSeconds -ArgumentList @($Path) -ScriptBlock {
        param($p)
        $sum = 0L
        foreach ($f in @(Get-ChildItem -LiteralPath $p -Recurse -File -Force -ErrorAction Stop)) { $sum += [long]$f.Length }
        return $sum
    }
    if ($r.TimedOut -or $r.Error -or ($null -eq $r.Result)) {
        Write-Verbose "Get-PoolStorageFolderSize($Path): unmeasurable"
        return -1L
    }
    return [long]$r.Result
}

<#
.SYNOPSIS
Returns the bytes still free on the mounted share, or -1 when it cannot be told. Bounded; never throws.
.DESCRIPTION
CALLERS MUST HAVE ESTABLISHED THE MOUNT FIRST. On Linux/macOS `df` against an
existing-but-unmounted localPath succeeds and reports the PARENT file system -- a
confidently wrong number rather than a refusal -- so a caller that skips the mount
check gets the local disk's free space and judges the share by it. Windows fails the
other way (a disconnected mapping throws, giving -1), which is why the precondition
has to be the caller's and cannot be inferred here.

Field extraction on the `df -Pk` record counts from the RIGHT: the device column can
contain spaces (`//server/my share`), so the Available column is the 4th-from-last
field, never the 4th-from-left. -P is what guarantees one record per file system on
both Linux and macOS.
#>
function Get-PoolStorageFreeSpace {
    [CmdletBinding()]
    [OutputType([long])]
    param([Parameter(Mandatory)][pscustomobject]$Config)
    $localPath = [string]$Config.LocalPath
    if ([string]::IsNullOrWhiteSpace($localPath)) { return -1L }
    if ($IsWindows) {
        $r = Invoke-PoolStorageBoundedScript -TimeoutSeconds $script:PoolStorageSmbCmdletTimeoutSeconds -ArgumentList @($localPath) -ScriptBlock {
            param($p)
            $root = [System.IO.Path]::GetPathRoot($p)
            if ([string]::IsNullOrWhiteSpace($root)) { $root = $p }
            return [long]([System.IO.DriveInfo]::new($root).AvailableFreeSpace)
        }
        if ($r.TimedOut -or $r.Error -or ($null -eq $r.Result)) {
            # A UNC localPath has no DriveInfo; fall back to the PowerShell drive
            # table, which does answer for a PSDrive-backed share.
            $alt = Invoke-PoolStorageBoundedScript -TimeoutSeconds $script:PoolStorageSmbCmdletTimeoutSeconds -ArgumentList @($localPath) -ScriptBlock {
                param($p)
                $d = Get-PSDrive -PSProvider FileSystem -ErrorAction Stop |
                    Where-Object { $p -like ($_.Root.TrimEnd('\', '/') + '*') } |
                    Sort-Object { $_.Root.Length } -Descending |
                    Select-Object -First 1
                if ($d -and $null -ne $d.Free) { return [long]$d.Free }
                return $null
            }
            if ($alt.TimedOut -or $alt.Error -or ($null -eq $alt.Result)) {
                Write-Verbose "Get-PoolStorageFreeSpace: could not measure '$localPath' on Windows"
                return -1L
            }
            return [long]$alt.Result
        }
        return [long]$r.Result
    }
    $proc = Invoke-PoolStorageProcessResult -FilePath 'df' -ArgumentList @('-Pk', $localPath) -TimeoutSeconds $script:PoolStorageSmbCmdletTimeoutSeconds
    if ($proc.ExitCode -ne 0) {
        Write-Verbose "Get-PoolStorageFreeSpace: df -Pk '$localPath' exited $($proc.ExitCode)"
        return -1L
    }
    $lines = @("$($proc.StdOut)" -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($lines.Count -lt 2) { return -1L }
    $fields = @($lines[-1] -split '\s+' | Where-Object { $_ -ne '' })
    if ($fields.Count -lt 4) { return -1L }
    $availableKib = $fields[$fields.Count - 3]
    $parsed = 0L
    if (-not [long]::TryParse($availableKib, [ref]$parsed)) {
        Write-Verbose "Get-PoolStorageFreeSpace: unparseable df Available field '$availableKib'"
        return -1L
    }
    return ($parsed * 1024L)
}

<#
.SYNOPSIS
Decides whether a copy of NeedBytes fits: free >= ceil(NeedBytes * headroom) + reserve. Returns @{ ok; required; free; shortfall; reserve }. Pure -- no I/O -- so the pre-spawn projection check and the per-cycle check cannot drift apart.
.DESCRIPTION
FreeBytes -1 means "could not measure", and that is deliberately ok = $true: the
copy then proceeds and fails loudly on its own if the share really is full. Failing
a cycle on a measurement that was never taken would turn an unreadable `df` into an
hourly outage.
#>
function Test-PoolStorageSpaceSufficient {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][long]$FreeBytes,
        [Parameter(Mandatory)][long]$NeedBytes
    )
    $need = if ($NeedBytes -lt 0) { 0L } else { $NeedBytes }
    $required = [long][math]::Ceiling($need * $script:PoolStorageCopyHeadroom) + $script:PoolStorageReserveBytes
    $reserve = [long]$script:PoolStorageReserveBytes
    if ($FreeBytes -lt 0) {
        return @{ ok = $true; required = $required; free = $FreeBytes; shortfall = 0L; reserve = $reserve }
    }
    $shortfall = $required - $FreeBytes
    if ($shortfall -le 0) {
        return @{ ok = $true; required = $required; free = $FreeBytes; shortfall = 0L; reserve = $reserve }
    }
    return @{ ok = $false; required = $required; free = $FreeBytes; shortfall = $shortfall; reserve = $reserve }
}

<#
.SYNOPSIS
Projects the byte cost of the NEXT cycle from the ledger's recentArchivedBytes sample: the MAX of the sample, or PoolStorageProjectionFloorBytes when the sample is empty. Pure.
#>
function Get-PoolStorageProjectedSize {
    [CmdletBinding()]
    [OutputType([long])]
    param([Parameter()][AllowNull()]$Ledger)
    $sample = @()
    if (($Ledger -is [System.Collections.IDictionary]) -and $Ledger.Contains('recentArchivedBytes')) {
        $sample = @($Ledger['recentArchivedBytes'] | Where-Object { $null -ne $_ } | ForEach-Object { [long]$_ } | Where-Object { $_ -gt 0 })
    }
    if ($sample.Count -eq 0) { return [long]$script:PoolStorageProjectionFloorBytes }
    return [long](($sample | Measure-Object -Maximum).Maximum)
}

<#
.SYNOPSIS
Renders a byte count as a human-readable GiB string for the operator-facing space messages.
#>
function Format-PoolStorageSize {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][long]$Bytes)
    if ($Bytes -lt 0) { return 'unknown' }
    return ('{0:N1} GiB' -f ($Bytes / 1GB))
}

# --- REGION: Single-instance lock
# See https://yuruna.link/42d38664-001e
# The lock lives HERE, in the orchestrator, rather than in the wrapper script:
# the runner calls the function directly and in-process, so a lock held only by
# the script would leave a move at cycle end free to race a drain run by hand
# through the script -- one deleting local folders the other is mid-copy from. The lock file itself is Yuruna.Common's
# PID-file lock, which the push forwarder takes too.

function Enter-PoolStorageReplicationLock {
    <#
    .SYNOPSIS
    Acquires runtime/poolstorage.drain.lock, reclaiming it once when stale. Returns $true when the caller owns the lock and must release it.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$RuntimeDir)
    if (-not (Test-Path -LiteralPath $RuntimeDir)) { New-Item -ItemType Directory -Force -Path $RuntimeDir | Out-Null }
    return (Enter-YurunaPidFileLock -Path (Join-Path $RuntimeDir 'poolstorage.drain.lock'))
}

function Exit-PoolStorageReplicationLock {
    <#
    .SYNOPSIS
    Releases the drain lock, but only when this process still owns it -- so a stale-lock reclaim by another drain cannot have us delete its newer lock.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$RuntimeDir)
    $lockPath = Join-Path $RuntimeDir 'poolstorage.drain.lock'
    if (-not (Test-Path -LiteralPath $lockPath)) { return $true }
    if (-not $PSCmdlet.ShouldProcess($lockPath, (Format-YurunaOperatorMessage -Key 'runner.operator_b44432b7c8a18687'))) { return $false }
    return (Exit-YurunaPidFileLock -Path $lockPath)
}

<#
.SYNOPSIS
Appends a measured cycle size to the ledger's rolling recentArchivedBytes sample, newest last, capped at PoolStorageProjectionSample entries. Pure: takes and returns the array.
.DESCRIPTION
Recorded in BOTH modes. Copy mode has no use for it itself, but a host flipped from
copy to move would otherwise start with an empty sample and project the floor -- badly
under-projecting a host whose cycles run tens of gigabytes, which admits a cycle that
then cannot be archived.
#>
function Add-PoolStorageArchivedSize {
    [CmdletBinding()]
    [OutputType([long[]], [object[]])]
    param(
        [Parameter()][AllowNull()]$Existing,
        [Parameter(Mandatory)][long]$Bytes
    )
    $list = [System.Collections.Generic.List[long]]::new()
    foreach ($v in @($Existing)) {
        if ($null -eq $v) { continue }
        try { $n = [long]$v } catch { continue }
        if ($n -gt 0) { $list.Add($n) }
    }
    if ($Bytes -gt 0) { $list.Add($Bytes) }
    $keep = [math]::Max(1, $script:PoolStorageProjectionSample)
    while ($list.Count -gt $keep) { $list.RemoveAt(0) }
    return @($list)
}

<#
.SYNOPSIS
Orchestrator: single-instance lock -> loud-fail vault pre-check -> TCP fast-fail gate -> mount -> (move mode) recover interrupted deletes -> compute the backlog -> copy up to MaxPerRun cycles, each committed atomically -> persist the ledger. Best-effort: returns a summary hashtable and never throws.
.DESCRIPTION
COPY MODE (-MoveLogs absent) copies, writes the sentinel and the ledger, and keeps the
local folder. The runner runs it at cycle end, while the cycle still holds the share
mounted, under a time budget (-DeadlineSeconds); cycles it did not reach are copied by
the next run.

MOVE MODE (-MoveLogs) additionally verifies each copy and then DELETES the local
folder, so it runs synchronously in the cycle worker and its verdict can fail the
cycle. Its commit order is verify -> sentinel -> ledger -> delete, and every
interruption window in that sequence is recovered:

  killed before the sentinel  -> destination is sentinel-less; the next run deletes
                                 and recopies it (Copy-PoolStorageCycle).
  killed after the sentinel,
  before the ledger           -> the cycle is still pending, and the committed
                                 short-circuit below adopts the finished archive
                                 instead of re-copying a source that may itself be
                                 half-deleted (re-verifying THAT would fail and
                                 delete a perfectly good archive).
  killed after the ledger,
  before/inside the delete    -> the cycle is no longer pending, so only the
                                 delete-sweep below can finish it; without the sweep
                                 the local folder would survive until rotation.

.PARAMETER MoveLogs
Verify each copy and delete the local folder once the archive is committed.
.PARAMETER SpaceCheck
Refuse to copy a cycle that does not fit (measured size + headroom + reserve), and
report it via the summary's spaceShort field. Move mode only -- in copy mode the local
folder survives regardless, so a failed copy is merely retried.
.PARAMETER DeadlineSeconds
Start no further cycle copy once this many seconds have passed, and report that in the
summary's deadlineReached field; 0 means no budget. A copy already started finishes
under its own cap, so a run can end that much later than the budget.
#>
function Invoke-PoolStorageReplication {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$HostID,
        [Parameter(Mandatory)][string]$LogDir,
        [Parameter(Mandatory)][string]$RuntimeDir,
        [Parameter()][AllowNull()]$Config,
        [Parameter()][int]$MaxPerRun = 100,
        [switch]$MoveLogs,
        [switch]$SpaceCheck,
        [Parameter()][int]$DeadlineSeconds = 0,
        # Skip the single-instance lock. For unit tests and for a caller that has
        # already taken it; never for a real drain.
        [switch]$NoLock
    )
    $summary = @{
        connectOk = $false; copied = 0; pending = 0; error = ''
        moved = 0; deleted = 0; spaceShort = $false
        freeBytes = -1L; requiredBytes = 0L; lockBusy = $false; deadlineReached = $false
    }
    $budgetClock = [System.Diagnostics.Stopwatch]::StartNew()
    $cfg = Get-YurunaPoolStorageConfig -Config $Config
    if (-not $cfg) { return $summary }   # feature off -> no-op

    $haveLock = $false
    if (-not $NoLock) {
        $haveLock = Enter-PoolStorageReplicationLock -RuntimeDir $RuntimeDir
        if (-not $haveLock) {
            $summary.lockBusy = $true
            $summary.error = 'another drain holds the lock'
            return $summary
        }
    }
    try {
        $nowUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
        $ledger = Read-PoolStorageLedger -RuntimeDir $RuntimeDir
        $cycleMap = Get-PoolStorageLocalCycleMap -LogDir $LogDir
        # Move mode never touches a folder whose on-disk leaf is still .incomplete:
        # that is the live cycle (or one boot-recovery has not renamed yet), and the
        # pending set would otherwise include it -- the map matches .incomplete leaves
        # and strips the suffix into the key, which is deliberate for copy mode.
        if ($MoveLogs) {
            $filtered = @{}
            foreach ($k in $cycleMap.Keys) {
                $leaf = Split-Path -Leaf ([string]$cycleMap[$k])
                if ($leaf -match '\.incomplete$') { continue }
                $filtered[$k] = $cycleMap[$k]
            }
            $cycleMap = $filtered
        }
        $localNames = @($cycleMap.Keys)

        $recordAndReturn = {
            param($errMsg, $connectOk)
            $pendingNow = @(Get-PoolStoragePendingSet -LocalNames $localNames -Ledger $ledger)
            $summary.pending = $pendingNow.Count
            $summary.error = $errMsg
            $status = @{ lastAttemptUtc = $nowUtc; lastConnectOk = [bool]$connectOk; lastError = [string]$errMsg; pendingCount = $pendingNow.Count }
            $merged = Merge-PoolStorageLedger -Ledger $ledger -Status $status -LocalNames $localNames -NowUtc $nowUtc
            $null = Write-PoolStorageLedger -RuntimeDir $RuntimeDir -Ledger $merged -Confirm:$false
            return $summary
        }

        if (-not (Test-PoolStorageVaultReady -Config $cfg)) { return (& $recordAndReturn 'vault credential not configured' $false) }
        if (-not (Test-PoolStorageServerReachable -Config $cfg)) {
            return (& $recordAndReturn "server unreachable: $(Get-PoolStorageServerName -NetworkPath $cfg.NetworkPath):445" $false)
        }
        if (-not (Connect-YurunaPoolStorage -Config $cfg -Confirm:$false)) { return (& $recordAndReturn 'mount failed' $false) }
        $summary.connectOk = $true

        $cycleRoot = Get-PoolStorageCycleRootPath -Config $cfg -HostID $HostID
        $isCommitted = {
            param($cycleName)
            $dest = Join-PoolStoragePath -LocalPath $cycleRoot -SubPath $cycleName
            return [bool](Test-Path -LiteralPath (Join-PoolStoragePath -LocalPath $dest -SubPath '.yuruna-complete'))
        }

        # Delete-sweep: a cycle already recorded in the ledger whose archive is
        # committed but whose local folder is still here was interrupted between the
        # ledger write and the delete. It is not pending (the ledger has it), so
        # nothing else would ever finish it.
        if ($MoveLogs) {
            $replicatedSet = @{}
            if (($ledger -is [System.Collections.IDictionary]) -and ($ledger['replicated'] -is [System.Collections.IDictionary])) {
                foreach ($k in $ledger['replicated'].Keys) { $replicatedSet[[string]$k] = $true }
            }
            foreach ($name in @($localNames)) {
                if (-not $replicatedSet.ContainsKey([string]$name)) { continue }
                $src = [string]$cycleMap[$name]
                if (-not $src -or -not (Test-Path -LiteralPath $src)) { continue }
                if (-not (& $isCommitted $name)) { continue }
                if (Remove-PoolStorageTree -Path $src -Confirm:$false) {
                    $summary.deleted++
                    Write-Verbose "poolStorage: swept the local remainder of already-archived cycle $name"
                }
            }
            if ($summary.deleted -gt 0) {
                $cycleMap = Get-PoolStorageLocalCycleMap -LogDir $LogDir
                $filtered = @{}
                foreach ($k in $cycleMap.Keys) {
                    $leaf = Split-Path -Leaf ([string]$cycleMap[$k])
                    if ($leaf -match '\.incomplete$') { continue }
                    $filtered[$k] = $cycleMap[$k]
                }
                $cycleMap = $filtered
                $localNames = @($cycleMap.Keys)
            }
        }

        $pending = @(Get-PoolStoragePendingSet -LocalNames $localNames -Ledger $ledger)
        $summary.pending = $pending.Count
        $committed = [System.Collections.Generic.List[string]]::new()
        $archivedBytes = if (($ledger -is [System.Collections.IDictionary]) -and $ledger.Contains('recentArchivedBytes')) { @($ledger['recentArchivedBytes']) } else { @() }
        $movedRecent = [System.Collections.Generic.List[object]]::new()
        if (($ledger -is [System.Collections.IDictionary]) -and $ledger.Contains('movedRecent')) {
            foreach ($m in @($ledger['movedRecent'])) { if ($null -ne $m) { $movedRecent.Add($m) } }
        }
        $freeBytes = if ($SpaceCheck) { Get-PoolStorageFreeSpace -Config $cfg } else { -1L }
        $summary.freeBytes = $freeBytes

        # Hybrid order: copy the newest few + the oldest remainder each run, so a fresh
        # cycle reaches the share within one drain even behind a deep backlog (the
        # remainder still backfills oldest-first). Equivalent to oldest-first when the
        # whole backlog fits in one run.
        foreach ($name in @(Get-PoolStorageReplicationOrder -PendingOldestFirst $pending -Max $MaxPerRun)) {
            $src = [string]$cycleMap[$name]
            if (-not $src -or -not (Test-Path -LiteralPath $src)) { continue }
            if ($DeadlineSeconds -gt 0 -and $budgetClock.Elapsed.TotalSeconds -ge $DeadlineSeconds) {
                $summary.deadlineReached = $true
                break   # the cycles left stay pending for the next run
            }

            # Committed short-circuit: the archive is already finished (a previous run
            # was killed after the sentinel, before the ledger). Adopt it. Re-copying
            # would be waste, and re-VERIFYING would compare a possibly half-deleted
            # local source against a complete archive, fail, and delete the archive.
            if ($MoveLogs -and (& $isCommitted $name)) {
                $committed.Add($name)
                $summary.moved++
                if (Remove-PoolStorageTree -Path $src -Confirm:$false) { $summary.deleted++ }
                continue
            }

            $cycleBytes = -1L
            if ($MoveLogs -or $SpaceCheck) { $cycleBytes = Get-PoolStorageFolderSize -Path $src }
            if ($SpaceCheck) {
                $verdict = Test-PoolStorageSpaceSufficient -FreeBytes $freeBytes -NeedBytes $cycleBytes
                $summary.requiredBytes = [long]$verdict.required
                if (-not $verdict.ok) {
                    $summary.spaceShort = $true
                    $summary.error = "pool storage is full: archiving '$name' needs $(Format-PoolStorageSize -Bytes ([long]$verdict.required)) free but the share has $(Format-PoolStorageSize -Bytes $freeBytes)"
                    break   # copy nothing, delete nothing
                }
            }

            if (Copy-PoolStorageCycle -Config $cfg -Source $src -HostID $HostID -CycleName $name -Verify:$MoveLogs) {
                $committed.Add($name)
                if ($cycleBytes -gt 0) {
                    $archivedBytes = Add-PoolStorageArchivedSize -Existing $archivedBytes -Bytes $cycleBytes
                }
                if ($MoveLogs) {
                    $summary.moved++
                    $movedRecent.Add([ordered]@{ cycle = [string]$name; utc = $nowUtc; bytes = [long]$cycleBytes })
                    # Ledger BEFORE delete: a kill in the delete leaves a folder the
                    # sweep can finish, whereas a kill between delete and ledger would
                    # leave a cycle that is neither pending nor swept.
                    $interim = Merge-PoolStorageLedger -Ledger $ledger -Committed @($committed) `
                        -Status @{ lastAttemptUtc = $nowUtc; lastConnectOk = $true } -LocalNames $localNames -NowUtc $nowUtc
                    $null = Write-PoolStorageLedger -RuntimeDir $RuntimeDir -Ledger $interim -Confirm:$false
                    if (Remove-PoolStorageTree -Path $src -Confirm:$false) { $summary.deleted++ }
                    else { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_46b5c72353483bc6' -Arguments @{ name = "$name"; src = "$src" }) }
                }
                # 0L, not 0: a bare 0 binds [math]::Max's Int32 overload and every real
                # free-space figure overflows it.
                if ($freeBytes -ge 0 -and $cycleBytes -gt 0) { $freeBytes = [long][math]::Max([long]0, [long]$freeBytes - [long]$cycleBytes) }
            } else {
                break   # likely lost connection or a failed verification; resume next run
            }
        }
        $summary.copied = $committed.Count
        $remaining = $pending.Count - $committed.Count
        $status = @{
            lastAttemptUtc = $nowUtc; lastConnectOk = $true; lastError = [string]$summary.error
            pendingCount = $remaining; lastCopied = $committed.Count
            recentArchivedBytes = @($archivedBytes)
        }
        if ($MoveLogs -or $summary.spaceShort) {
            while ($movedRecent.Count -gt 50) { $movedRecent.RemoveAt(0) }
            $status['movedRecent'] = @($movedRecent)
            $status['lastMove'] = [ordered]@{
                utc = $nowUtc; moved = [int]$summary.moved; deleted = [int]$summary.deleted
                spaceShort = [bool]$summary.spaceShort
                freeBytes = [long]$summary.freeBytes; requiredBytes = [long]$summary.requiredBytes
            }
        }
        # LocalNames is recomputed here: move mode has just deleted folders, and the
        # prune keeps only entries whose folder still exists locally. That is safe --
        # the pending set is "local minus ledger", so a folder that is gone locally can
        # never re-enter it, and the share's own sentinel is the durable record of what
        # was archived.
        $localNamesAfter = @((Get-PoolStorageLocalCycleMap -LogDir $LogDir).Keys)
        $merged = Merge-PoolStorageLedger -Ledger $ledger -Committed @($committed) -Status $status -LocalNames $localNamesAfter -NowUtc $nowUtc
        $null = Write-PoolStorageLedger -RuntimeDir $RuntimeDir -Ledger $merged -Confirm:$false

        # Rewrite this host's NAS identity record (hosts/info.<HostID>.yml) once per
        # successful drain, so a reimaged host can later recognize + reclaim its uuid.
        # Best-effort + optional: gated on Test.HostIdentity being loaded (the drain
        # script imports it) so Test.PoolStorage carries no hard dependency, and never
        # allowed to break the drain.
        if ((Get-Command Write-HostInfoRecord -ErrorAction SilentlyContinue) -and (Get-Command Get-CachedHostHardwareFingerprint -ErrorAction SilentlyContinue)) {
            try {
                $fp = Get-CachedHostHardwareFingerprint
                if ($fp) { $null = Write-HostInfoRecord -MountRoot $cfg.LocalPath -HostID $HostID -Fingerprint $fp -Confirm:$false }
            } catch { Write-Verbose "poolStorage drain: host-identity record write failed (nonfatal): $($_.Exception.Message)" }
        }
        return $summary
    } finally {
        if ($haveLock) { $null = Exit-PoolStorageReplicationLock -RuntimeDir $RuntimeDir -Confirm:$false }
    }
}

<#
.SYNOPSIS
Returns this host's ROOT on the share -- '<localPath>/hosts/<HostID>' -- the parent of the per-host archive subtrees (cycles/ written here, services/ written by the caching proxy guest). Pure + testable.
.DESCRIPTION
'hosts/' already carries the info.<hostID>.yml registry records; per-host DIRECTORIES sit beside those files without collision (the reclaim scanner enumerates with -Filter 'info.*.yml' -File, so a directory is invisible to it). Shares written before this layout keep a bare '<localPath>/<hostID>/' root: those are frozen -- never read, never migrated -- and Remove-PoolHost is their only sanctioned deleter.
#>
function Get-PoolStorageHostFolderPath {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Config,
        [Parameter(Mandatory)][string]$HostID
    )
    # Composed one segment at a time through Join-PoolStoragePath: pre-joining the
    # relative part with Join-Path would bake THIS platform's separator into a path
    # meant for the localPath's platform, and the bare Windows drive-letter form
    # ('y:') has to keep composing by string rather than through the PSDrive table.
    $hostsRoot = Join-PoolStoragePath -LocalPath $Config.LocalPath -SubPath 'hosts'
    return (Join-PoolStoragePath -LocalPath $hostsRoot -SubPath $HostID)
}

<#
.SYNOPSIS
Returns the per-host CYCLE ARCHIVE root -- '<localPath>/hosts/<HostID>/cycles' -- the parent of every archived cycle folder. Pure + testable; the gate's preflight target, the copy destination, the host's serving fallback and the aggregator's archive root all derive from this one helper so they cannot drift apart.
.DESCRIPTION
Leaf names under this root are ALWAYS the stable stripped cycle identity ('NNNNNN.date.time.hostID'): the drain keys its map, destination and ledger on Get-PoolStorageCycleIdentity, so no '.incomplete'/'.aborted.<UTC>' suffix and no 'history.YYYY-MM-DD/' bucket ever appears here -- rotated cycles flatten in. Every reader depends on that, and on the reverse mapping when translating a local log/ URL back to a share path.
#>
function Get-PoolStorageCycleRootPath {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Config,
        [Parameter(Mandatory)][string]$HostID
    )
    $hostRoot = Get-PoolStorageHostFolderPath -Config $Config -HostID $HostID
    return (Join-PoolStoragePath -LocalPath $hostRoot -SubPath 'cycles')
}

<#
.SYNOPSIS
ACTIVE write-path preflight: mounts the share at localPath and ensures the per-host folder '<localPath>/<HostID>' exists (creating it if missing), exercising every precondition a cycle's replication actually needs -- a working mount (networkUser credential, share name, and on Linux passwordless sudo all good) AND a WRITABLE share -- to catch the "reachable NAS but replication silently never happens" class a passive :445 probe cannot see. Best-effort + bounded (mount wall-clock-capped, folder create/verify under a bounded thread job); returns @{ ok; stage; folder; error }. Assumes the caller already found the server reachable. Never throws.
#>
function Initialize-PoolStorageHostFolder {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Config,
        [Parameter(Mandatory)][string]$HostID
    )
    $folder = Get-PoolStorageHostFolderPath -Config $Config -HostID $HostID
    $result = @{ ok = $false; stage = 'mount'; folder = $folder; error = '' }
    if (-not $PSCmdlet.ShouldProcess($folder, (Format-YurunaOperatorMessage -Key 'runner.operator_980f3d19c6e2b589'))) {
        $result.error = 'skipped (WhatIf)'
        return $result
    }
    if (-not (Connect-YurunaPoolStorage -Config $Config -Confirm:$false)) {
        # Prefer the verbatim reason the mount reported. Only when none was
        # recorded does the message fall back to listing the candidate causes --
        # that list is a last resort, not the default, because it reads as an
        # instruction to fix all of them.
        $why = "$script:PoolStorageLastMountError".Trim()
        $result.error = if ($why) {
            "could not mount the SMB share '$($Config.NetworkPath)' at localPath '$($Config.LocalPath)': $why"
        } else {
            "could not mount the SMB share '$($Config.NetworkPath)' at localPath '$($Config.LocalPath)' (check the networkUser password in the vault, the share name, and -- on Linux -- passwordless sudo for mount)"
        }
        # A stale mount of the SAME share at a DIFFERENT point (e.g. left under a
        # retired host alias) makes macOS reject the new mount with "File exists".
        # This is macOS-only: Linux and Windows both allow the same share at a
        # second mount point, so the hint is a red herring there -- it would point
        # the operator at an unmount that fixes nothing. Surface it (a headless
        # HINT, not a prompt) only on macOS, where it is the actual one-command fix.
        if ($IsMacOS) {
            $conflicts = @(Get-PoolStorageConflictingMount -Config $Config)
            if ($conflicts.Count -gt 0) {
                $pts = ($conflicts | ForEach-Object { "'$($_.MountPoint)' [$($_.Remote)]" }) -join ', '
                $result.error += ". NOTE: the same share is already mounted elsewhere ($pts) -- on macOS this blocks the new mount with 'File exists'. Run Clear-PoolStorageConflictingMount -Config (Get-YurunaPoolStorageConfig) to unmount it after confirmation"
            }
        }
        return $result
    }
    if (-not (Test-Path -LiteralPath $Config.LocalPath)) {
        $result.error = "the SMB share reported mounted but localPath '$($Config.LocalPath)' is not accessible"
        return $result
    }
    # Create + verify the per-host folder under a wall-clock cap so a share that
    # wedges AFTER mounting (a NAS can stall mid-write) can't hang the caller.
    $r = Invoke-PoolStorageBoundedScript -TimeoutSeconds $script:PoolStorageSmbCmdletTimeoutSeconds -ArgumentList @($folder) -ScriptBlock {
        param($f)
        if (-not (Test-Path -LiteralPath $f)) { New-Item -ItemType Directory -Force -Path $f -ErrorAction Stop | Out-Null }
        return [bool](Test-Path -LiteralPath $f)
    }
    if ($r.TimedOut) {
        $result.stage = 'folder'
        $result.error = "creating the per-host folder '$folder' on the share timed out after ${script:PoolStorageSmbCmdletTimeoutSeconds}s (the share may be wedged)"
        return $result
    }
    if ($r.Error -or -not $r.Result) {
        $result.stage = 'folder'
        $detail = if ($r.Error) { ": $($r.Error)" } else { '' }
        $result.error = "could not create the per-host folder '$folder' on the share$detail (the mount may be read-only, or the account may lack write permission under '$($Config.LocalPath)')"
        return $result
    }
    $result.ok = $true
    $result.stage = 'ok'
    return $result
}

<#
.SYNOPSIS
Returns $true when an SMB server NAME still resolves to at least one IP, $false when it resolves to nothing (a retired hosts-file alias leaves a persistent SMB mapping pointing at a name that no longer exists). [System.Net.Dns]::GetHostAddresses walks the full Windows resolver order (hosts file, DNS, then NetBIOS/LLMNR), so a LAN-only NetBIOS name still resolves and only a genuinely dead name throws; two aliases for ONE NAS resolving to the SAME IP is intentional and never flagged. Best-effort: any resolver error => $false.
#>
function Test-PoolStorageHostResolvable {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter()][AllowEmptyString()][string]$ServerName)
    if ([string]::IsNullOrWhiteSpace($ServerName)) { return $false }
    try {
        $addrs = [System.Net.Dns]::GetHostAddresses($ServerName)
        return ($null -ne $addrs -and @($addrs).Count -gt 0)
    } catch {
        Write-Verbose "Test-PoolStorageHostResolvable($ServerName): $($_.Exception.Message)"
        return $false
    }
}

<#
.SYNOPSIS
Lists the Windows SMB mappings whose server name no longer resolves to any IP -- a persistent drive left pointing at a retired host alias. Such a mapping keeps Status OK from its cached connection yet BLOCKS a fresh mount of the same physical NAS under a current alias, because the redirector still holds the dead-name session and refuses a second credentialed session to a server it is already (stale-) connected to. Returns objects { LocalPath; RemotePath; ServerName }. Windows-only; empty array elsewhere or on any error. Bounded so a wedged redirector cannot hang the caller.
#>
function Get-PoolStorageStaleAliasMount {
    [CmdletBinding()]
    [OutputType([pscustomobject[]], [object[]])]
    param()
    if (-not $IsWindows) { return @() }
    $r = Invoke-PoolStorageBoundedScript -TimeoutSeconds $script:PoolStorageSmbCmdletTimeoutSeconds -ScriptBlock {
        Get-SmbMapping -ErrorAction SilentlyContinue | Select-Object LocalPath, RemotePath
    }
    if ($r.TimedOut -or $r.Error) { return @() }
    $out = [System.Collections.Generic.List[pscustomobject]]::new()
    foreach ($m in @($r.Result)) {
        if (-not $m -or [string]::IsNullOrWhiteSpace([string]$m.RemotePath)) { continue }
        $server = Get-PoolStorageServerName -NetworkPath ([string]$m.RemotePath)
        if (-not (Test-PoolStorageHostResolvable -ServerName $server)) {
            $out.Add([pscustomobject]@{
                LocalPath  = [string]$m.LocalPath
                RemotePath = [string]$m.RemotePath
                ServerName = $server
            })
        }
    }
    return @($out)
}

<#
.SYNOPSIS
Tears down ONE mapping by LocalPath when it has a drive letter, else by RemotePath (a device-less connection). Bounded + best-effort; returns $true on success. Windows-only.
#>
function Remove-PoolStorageStaleAliasMount {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter()][AllowEmptyString()][string]$LocalPath,
        [Parameter(Mandatory)][string]$RemotePath
    )
    if (-not $IsWindows) { return $false }
    $target = if (-not [string]::IsNullOrWhiteSpace($LocalPath)) { $LocalPath } else { $RemotePath }
    if (-not $PSCmdlet.ShouldProcess($target, (Format-YurunaOperatorMessage -Key 'runner.operator_b8044f428430e5d8'))) { return $false }
    $r = Invoke-PoolStorageBoundedScript -TimeoutSeconds $script:PoolStorageSmbCmdletTimeoutSeconds -ArgumentList @($LocalPath, $RemotePath) -ScriptBlock {
        param($local, $remote)
        if (-not [string]::IsNullOrWhiteSpace($local)) {
            Remove-SmbMapping -LocalPath $local -Force -ErrorAction Stop
        } else {
            Remove-SmbMapping -RemotePath $remote -Force -ErrorAction Stop
        }
    }
    return (-not $r.TimedOut -and -not $r.Error)
}

function Get-PoolStorageLabMountPoint {
    <# .SYNOPSIS
    Pick a temporary mount point without reusing a configured drive or folder.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string[]]$Exclude)

    if (-not $IsWindows) {
        return Join-Path ([IO.Path]::GetTempPath()) ('yuruna-lab-storage-' + [Guid]::NewGuid().ToString('N'))
    }
    $occupied = @([Environment]::GetLogicalDrives()) + @($Exclude)
    $occupied += @(Get-PoolStorageMountLine | ForEach-Object { if ($_ -match ' on ([A-Z]:)$') { $Matches[1] } })
    # Windows reserves disconnected drives from the user profile even when
    # the live mount table cannot see them.
    $occupied += @(Get-ChildItem -LiteralPath 'Registry::HKEY_CURRENT_USER\Network' -ErrorAction SilentlyContinue |
        ForEach-Object { if ($_.PSChildName -match '^[A-Z]$') { "$($_.PSChildName):" } })
    $occupied = @($occupied | Where-Object { $_ } | ForEach-Object { $_.TrimEnd([char[]]'\/') })
    foreach ($number in 90..68) {
        $drive = "$([char]$number):"
        if ($drive -notin $occupied) { return $drive }
    }
    throw 'No spare drive letter is available to verify the selected lab storage.'
}

function Initialize-PoolStorageLabMountAuthorization {
    <# .SYNOPSIS
    Authorize the operator's temporary Linux setup commands using their sudo session.
    #>
    [CmdletBinding()]
    param()

    if ($IsLinux) {
        $authorization = Invoke-YurunaSudo -Argument @('-v') -TolerateBlocked -Reason 'set up and release temporary lab mounts'
        if ($authorization.ExitCode -ne 0) {
            throw 'Linux sudo authorization is required to mount the lab storage temporarily.'
        }
    }
}

function Dismount-PoolStorageLabMount {
    <# .SYNOPSIS
    Release a setup-owned mapping without forcing any open data handles closed.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Config)

    if (-not $Config.Mounted -and -not (Test-PoolStorageMountEntry -Config $Config)) { return }
    if ($IsWindows) {
        Disconnect-PoolStorageWindowsDrive -MountPoint $Config.LocalPath
    } else {
        Initialize-PoolStorageLabMountAuthorization
        $released = Dismount-PoolStorageShare -MountPoint $Config.LocalPath
        if (-not $released.Ok) { throw "Could not release the temporary lab mount at '$($Config.LocalPath)'. $($released.Detail)" }
    }
    $Config.Mounted = $false
}

function Initialize-PoolStorageLabTargetFolder {
    <# .SYNOPSIS
    Prepare the selected lab folder and verify its final SMB path before cutover.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Initialize-PoolStorageTargetFolder owns confirmation and calls this routine only after ShouldProcess approves setup.')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][pscustomobject]$Config, [Parameter(Mandatory)][string]$ParentBare,
        [Parameter(Mandatory)][string]$RelativePath, [securestring]$SecurePassword, [pscustomobject]$PreviousConfig,
        [string[]]$ReservedLocalPath)

    # unreleased carries every temporary mount this routine could not release,
    # so the caller can release it once nothing on this machine holds it.
    $result = @{ ok = $false; created = $false; copied = $false; folder = $Config.NetworkPath; error = ''; stage = ''
        unreleased = [Collections.Generic.List[object]]::new() }
    $temporaryMounts = [Collections.Generic.List[object]]::new()
    $temporaryPoints = [Collections.Generic.List[string]]::new()
    $restorePrevious = $false
    $previousBare = if ($PreviousConfig) { Get-PoolStorageBareShare -Path $PreviousConfig.NetworkPath -TrimTrailing }
    $selectedBare = "$ParentBare/$RelativePath"
    $sameTarget = $previousBare -ieq $selectedBare
    # The directory creation or the copy can leave a handle open on the share
    # for a moment after it ends, and a release refuses while one is open
    # rather than forcing it closed. A second attempt a second later lets it go.
    $release = {
        param($mount)
        try { Dismount-PoolStorageLabMount -Config $mount }
        catch {
            Start-Sleep -Seconds 1
            Dismount-PoolStorageLabMount -Config $mount
        }
    }
    try {
        Initialize-PoolStorageLabMountAuthorization
        $excluded = @(@($Config.LocalPath, $PreviousConfig.LocalPath) + @($ReservedLocalPath) | Where-Object { $_ })
        $point = Get-PoolStorageLabMountPoint -Exclude $excluded
        $temporaryPoints.Add($point)
        $parent = [pscustomobject]@{ NetworkPath = "//$ParentBare"; NetworkUser = $Config.NetworkUser; LocalPath = $point; Mounted = $false }
        # macOS can reject duplicate live mounts of the parent or final path.
        # Release a duplicate to validate the selected login, then restore it.
        if ($IsMacOS -and $PreviousConfig -and ($sameTarget -or $previousBare -ieq $ParentBare) -and
            (Test-PoolStorageMountEntry -Config $PreviousConfig)) {
            $released = Dismount-PoolStorageShare -MountPoint $PreviousConfig.LocalPath
            if (-not $released.Ok) { throw "Could not release the previous lab mount at '$($PreviousConfig.LocalPath)'. $($released.Detail)" }
            $restorePrevious = $true
        }
        $temporaryMounts.Add($parent)
        # Setup reports each failed check with the selected share and account.
        # Keep the mount error in that message without warning about the temporary point too.
        if (-not (Connect-YurunaPoolStorage -Config $parent -SecurePassword $SecurePassword -Temporary -SkipWriteProbe -Confirm:$false -WarningAction SilentlyContinue)) {
            throw "Could not mount the parent share '$($parent.NetworkPath)' to prepare '$RelativePath'. $(Get-PoolStorageLastMountError)"
        }
        $parent.Mounted = $true
        $leaf = Join-PoolStoragePath -LocalPath $point -SubPath ($RelativePath -replace '/', [IO.Path]::DirectorySeparatorChar)

        # Find the old path before creating directories. Creating a descendant
        # could otherwise make a missing old directory appear available to copy.
        $source = $null
        if ($previousBare -and -not $sameTarget) {
            if ($previousBare -ieq $ParentBare) {
                $source = $point
            } elseif ($previousBare.StartsWith($ParentBare + '/', [StringComparison]::OrdinalIgnoreCase)) {
                $oldRelativePath = $previousBare.Substring($ParentBare.Length + 1)
                $source = Join-PoolStoragePath -LocalPath $point -SubPath ($oldRelativePath -replace '/', [IO.Path]::DirectorySeparatorChar)
            } elseif (Test-PoolStorageMountEntry -Config $PreviousConfig) {
                $source = $PreviousConfig.LocalPath
            } else {
                try {
                    $oldPoint = Get-PoolStorageLabMountPoint -Exclude @($excluded + $point)
                    $temporaryPoints.Add($oldPoint)
                    $old = [pscustomobject]@{ NetworkPath = $PreviousConfig.NetworkPath; NetworkUser = $PreviousConfig.NetworkUser; LocalPath = $oldPoint; Mounted = $false }
                    $temporaryMounts.Add($old)
                    # The previous share is only read from, so it gets no probe file.
                    if (-not (Connect-YurunaPoolStorage -Config $old -Temporary -SkipWriteProbe -Confirm:$false -WarningAction SilentlyContinue) -and
                        -not (Test-PoolStorageMountEntry -Config $old)) {
                        throw "Could not mount the share. $(Get-PoolStorageLastMountError)"
                    }
                    $old.Mounted = $true
                    $source = $oldPoint
                } catch {
                    Write-Warning "Could not check previous lab storage at '$($PreviousConfig.NetworkPath)'. Setup will continue without copying it. $($_.Exception.Message)"
                }
            }
        }
        if ($source -match '^[A-Za-z]:$') { $source += '\' }
        $copy = $source -and (Confirm-YurunaLabStorageCopy -Source $source -PreviousPath $PreviousConfig.NetworkPath -Destination $Config.NetworkPath)
        if ($copy -and ($selectedBare.StartsWith($previousBare + '/', [StringComparison]::OrdinalIgnoreCase) -or
            $previousBare.StartsWith($selectedBare + '/', [StringComparison]::OrdinalIgnoreCase))) {
            $result.stage = 'copy'
            throw "The previous share '$($PreviousConfig.NetworkPath)' and selected lab folder '$($Config.NetworkPath)' must not contain each other. Choose a different NAS parent or LabFolder to copy the files safely."
        }

        $storageRootType = if ($RelativePath -match '/yuruna\.(pool|stash)$') { Get-YurunaSyzygyStorageRootType }
        $labModule = Join-Path $PSScriptRoot 'Test.Lab.psm1'
        $made = Invoke-PoolStorageBoundedScript -TimeoutSeconds $script:PoolStorageSmbCmdletTimeoutSeconds `
            -ArgumentList @($point, $RelativePath, $storageRootType, $labModule) -ScriptBlock {
            param($mountPoint, $relativePath, $storageRootType, $labModule)
            $directory = $mountPoint.TrimEnd([char[]]'\/') + [IO.Path]::DirectorySeparatorChar
            $parts = $relativePath -split '/'
            $created = $false
            for ($index = 0; $index -lt $parts.Count; $index++) {
                $directory = [IO.Path]::Combine($directory, $parts[$index])
                $entry = [IO.DirectoryInfo]::new($directory)
                if ($entry.LinkTarget -or ($entry.Exists -and ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
                    throw "The lab storage directory '$directory' is a file system link."
                }
                $created = -not $entry.Exists
                if (-not $created) { continue }
                if (-not $storageRootType -or $index -lt $parts.Count - 1) {
                    [void][IO.Directory]::CreateDirectory($directory)
                    continue
                }

                Import-Module $labModule -DisableNameChecking -ErrorAction Stop
                $hostTag = Get-YurunaSyzygyHostTag
                $created = $storageRootType::TryCreate($directory)
                if ($created) {
                    try { $storageRootType::WriteTag($directory, $hostTag) }
                    catch { return @{ Created = $true; TagError = $_.Exception.Message } }
                }
            }
            return @{ Created = $created; TagError = '' }
        }
        if ($made.TimedOut -or $made.Error -or $null -eq $made.Result) {
            throw "Could not create '$RelativePath' on '$($parent.NetworkPath)'. $($made.Error)"
        }
        $result.created = $made.Result.Created
        if ($made.Result.TagError) {
            $result.stage = 'tag'
            throw "Could not tag the new lab storage directory '$($Config.NetworkPath)': $($made.Result.TagError)"
        }

        if ($copy) {
            $result.stage = 'copy'
            Copy-YurunaLabStorageDirectory -Source $source -Destination $leaf -ExcludePoolImages:($RelativePath -match '/yuruna\.pool$') -Confirm:$false
            $result.copied = $true
            $result.stage = ''
        }
        # A mount that stays after both attempts is reported once, by the catch
        # below, as a release failure rather than as a share that did not mount.
        while ($temporaryMounts.Count -gt 0) {
            $mount = $temporaryMounts[0]
            $temporaryMounts.RemoveAt(0)
            try { & $release $mount }
            catch {
                $result.stage = 'unmount'
                $result.unreleased.Add($mount)
                throw
            }
        }
        $final = [pscustomobject]@{ NetworkPath = $Config.NetworkPath; NetworkUser = $Config.NetworkUser; LocalPath = $point; Mounted = $false }
        $temporaryMounts.Add($final)
        if (-not (Connect-YurunaPoolStorage -Config $final -SecurePassword $SecurePassword -Temporary -Confirm:$false -WarningAction SilentlyContinue)) {
            throw "Could not verify the selected share '$($Config.NetworkPath)'. $(Get-PoolStorageLastMountError)"
        }
        $final.Mounted = $true
        $result.ok = $true
    } catch {
        $result.error = $_.Exception.Message
    } finally {
        foreach ($mount in $temporaryMounts) {
            try { & $release $mount }
            catch {
                # After every other step succeeded, the release is the only
                # failure; after an earlier failure it is reported beside it.
                if ($result.ok) { $result.stage = 'unmount' }
                $result.ok = $false
                $result.error = "$($result.error) $($_.Exception.Message)".Trim()
                $result.unreleased.Add($mount)
            }
        }
        if (-not $IsWindows) {
            # A folder that still holds a mount cannot be removed. The caller
            # that releases the mount later removes its folder with it.
            $held = @($result.unreleased | ForEach-Object { $_.LocalPath })
            foreach ($point in $temporaryPoints) {
                if ($point -in $held) { continue }
                try { if ([IO.Directory]::Exists($point)) { [IO.Directory]::Delete($point) } }
                catch { $result.ok = $false; $result.error = "$($result.error) $($_.Exception.Message)".Trim() }
            }
        }
        if ($restorePrevious -and -not (Connect-YurunaPoolStorage -Config $PreviousConfig -Confirm:$false)) {
            $result.ok = $false
            $result.error = "$($result.error) Could not reconnect the previous lab share '$($PreviousConfig.NetworkPath)'. $(Get-PoolStorageLastMountError)".Trim()
        }
    }
    return $result
}

<#
.SYNOPSIS
Create the configured target subfolder on its SMB share.
.DESCRIPTION
Mount the share root, create the target directories, and release the mount.
A bare share already exists at the NAS. LabFolder setup also copies previous
data when requested and verifies the final mount before configuration changes.
Its result's stage names failures the caller reports differently: 'tag' when
marking a new tier failed, 'copy' when copying previous data failed, and
'unmount' when a temporary mount could not be released and nothing else failed. In LabFolder setup, its
unreleased list holds every temporary mount that could not be released,
whatever else failed, so the caller can release it once nothing holds it.
.PARAMETER SecurePassword
Test the supplied credential before it is stored in the vault.
.PARAMETER PreviousConfig
Previous storage to offer to copy when LabFolder setup selects a new path.
.PARAMETER ProvisionLabFolder
Use temporary mounts and verify that the selected target can be used.
.PARAMETER ReservedLocalPath
Mount points a temporary mount must leave free, such as the drive letter the
other storage tier mounts at.
#>
function Initialize-PoolStorageTargetFolder {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][pscustomobject]$Config, [securestring]$SecurePassword,
        [pscustomobject]$PreviousConfig, [switch]$ProvisionLabFolder, [string[]]$ReservedLocalPath)
    $result = @{ ok = $false; created = $false; folder = $Config.NetworkPath; error = '' }
    $bare  = Get-PoolStorageBareShare -Path $Config.NetworkPath -TrimTrailing
    $parts = @($bare -split '/')
    if ($parts.Count -lt 3) {
        # server-only or a bare share root -- there is no subfolder to create, and a
        # share itself is provisioned on the NAS, not over SMB.
        $result.ok = $true
        return $result
    }
    $parentBare = ($parts[0..1] -join '/')                       # server/share
    $subRel     = ($parts[2..($parts.Count - 1)] -join '/')      # sub[/deeper]
    if (-not $PSCmdlet.ShouldProcess("$($Config.LocalPath) -> $subRel", (Format-YurunaOperatorMessage -Key 'runner.operator_cc627733833e62e3'))) {
        $result.error = 'skipped (WhatIf)'
        return $result
    }
    if ($ProvisionLabFolder) {
        return Initialize-PoolStorageLabTargetFolder -Config $Config -ParentBare $parentBare -RelativePath $subRel `
            -SecurePassword $SecurePassword -PreviousConfig $PreviousConfig -ReservedLocalPath $ReservedLocalPath
    }
    # On Windows the share root goes on a spare drive for this session only.
    # The configured drive is where every later write lands, so a root mapping
    # left there by a failed release, or remembered into the next logon, would
    # put files outside the target folder. Linux and macOS keep the configured
    # point: the passwordless mount rule names that exact path.
    $parentPoint = $Config.LocalPath
    if ($IsWindows) {
        try { $parentPoint = Get-PoolStorageLabMountPoint -Exclude @(@($Config.LocalPath) + @($ReservedLocalPath) | Where-Object { $_ }) }
        catch {
            $result.error = "could not mount the parent share '//$parentBare' to create '$subRel'. $($_.Exception.Message)"
            return $result
        }
    }
    $parentCfg = [pscustomobject]@{
        MoveLogs    = $false
        NetworkPath = '//' + $parentBare
        NetworkUser = $Config.NetworkUser
        LocalPath   = $parentPoint
    }
    if (-not (Connect-YurunaPoolStorage -Config $parentCfg -SecurePassword $SecurePassword -Temporary:$IsWindows -SkipWriteProbe -Confirm:$false)) {
        $detail = Get-PoolStorageLastMountError
        $result.error = "could not mount the parent share '//$parentBare' at '$parentPoint' to create '$subRel'. $detail".TrimEnd()
        return $result
    }
    try {
        $leaf = Join-PoolStoragePath -LocalPath $parentPoint -SubPath ($subRel -replace '/', [System.IO.Path]::DirectorySeparatorChar)
        $r = Invoke-PoolStorageBoundedScript -TimeoutSeconds $script:PoolStorageSmbCmdletTimeoutSeconds -ArgumentList @($leaf) -ScriptBlock {
            param($f)
            $existed = [bool](Test-Path -LiteralPath $f)
            if (-not $existed) { New-Item -ItemType Directory -Force -Path $f -ErrorAction Stop | Out-Null }
            return [pscustomobject]@{ Existed = $existed; Present = [bool](Test-Path -LiteralPath $f) }
        }
        if ($r.TimedOut) {
            $result.error = "creating '$subRel' on the share timed out after ${script:PoolStorageSmbCmdletTimeoutSeconds}s (the share may be wedged)"
        } elseif ($r.Error -or ($null -eq $r.Result) -or -not $r.Result.Present) {
            $detail = if ($r.Error) { ": $($r.Error)" } else { '' }
            $result.error = "could not create '$subRel' on the share$detail (the account may lack write permission at the share root)"
        } else {
            $result.ok = $true
            $result.created = (-not $r.Result.Existed)
        }
    } finally {
        # Always release the temporary parent mount: the configured LocalPath is
        # meant to map the SUBFOLDER, not the share root.
        if ($IsWindows) {
            try { Disconnect-PoolStorageWindowsDrive -MountPoint $parentPoint }
            catch {
                if ($result.ok) { $result.ok = $false; $result.error = $_.Exception.Message }
            }
        } else {
            $null = Dismount-PoolStoragePoint -MountPoint $Config.LocalPath
        }
    }
    return $result
}

<#
.SYNOPSIS
Picks the cycle names to copy THIS run from the oldest-first pending list, as a hybrid of the NEWEST $NewestShare and the OLDEST remainder (at most $Max total). Copying some newest each run makes TODAY's cycle output appear on the share within ONE drain instead of lagging the whole backlog (pure oldest-first leaves the share weeks behind on a deep backlog, so an operator looking for recent cycles sees only old ones and concludes replication is dead); the oldest remainder still backfills before local rotation can prune it, so nothing is starved. Pure: names in, names out. When the backlog fits in one run ($Max), ordering is irrelevant and the list is returned as-is.
#>
function Get-PoolStorageReplicationOrder {
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
    param(
        [Parameter()][AllowNull()][string[]]$PendingOldestFirst,
        [Parameter()][int]$Max = 100,
        [Parameter()][int]$NewestShare = 20
    )
    $p = @($PendingOldestFirst | Where-Object { $null -ne $_ })
    if ($Max -le 0) { return @() }
    if ($p.Count -le $Max) { return $p }
    # Disjoint head/tail windows: newestCount + oldestCount = Max <= Count, so the
    # oldest-head and newest-tail slices never overlap (no de-dup needed).
    $newestCount = [Math]::Max(0, [Math]::Min($NewestShare, $Max))
    $oldestCount = $Max - $newestCount
    # See https://yuruna.link/4213a0b3-00cb
    $out = [System.Collections.Generic.List[string]]::new()
    if ($newestCount -gt 0) { foreach ($n in @($p | Select-Object -Last  $newestCount)) { $out.Add([string]$n) } }
    if ($oldestCount -gt 0) { foreach ($o in @($p | Select-Object -First $oldestCount)) { $out.Add([string]$o) } }
    return @($out)
}

<#
.SYNOPSIS
Returns a human-readable warning string when the PRIOR drain's ledger indicates archiving is failing/stalled, else $null. Archiving is best-effort, so a host that has STOPPED archiving (bad credential, read-only share, a Windows drive-letter/credential collision) otherwise records the failure ONLY in the ledger, where no operator looks; the outer runner calls this each cycle so the failure surfaces loudly (console + outer.log). Pure: ledger hashtable in, message out. Distinguishes a genuine stall from healthy states: caught-up (pending 0) and mid-backlog (copied > 0) both return $null.
.DESCRIPTION
The caller decides WHETHER to ask -- it holds the config and knows whether the three
paths are populated. There is no flag parameter here: a ledger with no recorded
attempt returns $null on its own, which is what a host that has never archived has.
#>
function Get-PoolStorageHealthWarning {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter()][AllowNull()]$Ledger
    )
    if (-not ($Ledger -is [System.Collections.IDictionary])) { return $null }
    # A ledger with no recorded attempt yet (first run, or feature just enabled)
    # carries none of these scalars -- nothing to warn about.
    if (-not $Ledger.Contains('lastConnectOk') -and -not $Ledger.Contains('lastError')) { return $null }
    $connectOk = [bool]$Ledger['lastConnectOk']
    $pending   = if ($Ledger.Contains('pendingCount')) { [int]$Ledger['pendingCount'] } else { 0 }
    $copied    = if ($Ledger.Contains('lastCopied'))   { [int]$Ledger['lastCopied'] }   else { 0 }
    $lastErr   = [string]$Ledger['lastError']
    if (-not $connectOk) {
        $tail = if ($lastErr) { " ($lastErr)" } else { '' }
        return "poolStorage archiving is FAILING: the last run could not connect to the share$tail. $pending cycle(s) unarchived. See docs/pool-storage.md (Operating & troubleshooting)."
    }
    if ($copied -le 0 -and $pending -gt 0) {
        $tail = if ($lastErr) { " Last error: $lastErr." } else { '' }
        return "poolStorage connected but archived 0 of $pending pending cycle(s) last run -- likely a read-only share or the pool account lacking write permission.$tail See docs/pool-storage.md."
    }
    if ($lastErr) {
        return "poolStorage last run reported an error: $lastErr ($pending cycle(s) pending)."
    }
    return $null
}

<#
.SYNOPSIS
True when an address is one a GUEST could dial. Rejects empty, unparseable, loopback, and IPv4 link-local (169.254/16). Pure.
#>
function Test-PoolStorageRoutableAddress {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter()][AllowNull()][AllowEmptyString()][string]$Address)
    if ([string]::IsNullOrWhiteSpace($Address)) { return $false }
    $parsed = [System.Net.IPAddress]::Any
    if (-not [System.Net.IPAddress]::TryParse($Address.Trim(), [ref]$parsed)) { return $false }
    if ([System.Net.IPAddress]::IsLoopback($parsed)) { return $false }
    return ($Address.Trim() -notmatch '^169\.254\.')
}

<#
.SYNOPSIS
Picks the NAS address to bake into a guest seed: the host-resolved one when a guest could dial it, else the guest-reachable host address, else '' (the guest falls back to name resolution). Pure: takes both addresses, returns one.
.DESCRIPTION
The storage server name is resolved on the HOST, where it may be an alias New-LocalLabStorage pointed at the loopback address -- correct for the host's own mount, meaningless inside a VM, where it dials the guest's own loopback and the cifs mount fails with -111. The host that is serving the share IS the storage server in that configuration, so the address the guest already uses to reach this host is the right substitute; it is the same topology-aware value (bridged -> host LAN IP, shared NAT -> the hypervisor gateway) the caller baked as the host-service address, so the seed cannot disagree with the network the guest was built for.
#>
function Select-PoolStorageSeedAddress {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter()][AllowNull()][AllowEmptyString()][string]$ResolvedAddress,
        [Parameter()][AllowNull()][AllowEmptyString()][string]$GuestReachableAddress
    )
    if (Test-PoolStorageRoutableAddress -Address $ResolvedAddress) { return $ResolvedAddress.Trim() }
    if (Test-PoolStorageRoutableAddress -Address $GuestReachableAddress) { return $GuestReachableAddress.Trim() }
    return ''
}

<#
.SYNOPSIS
Resolves the STASH storage coordinates the stash-service VM's cloud-init seed needs -- the share UNC (unix form), the stashStorageSmbAccount, its vault password, and this host's id -- read from the ISOLATED networkStorage stash* keys (Get-YurunaStashStorageConfig), not the pool keys. Returns empty strings when unavailable so a caller bakes blanks (the guest then uses local fallback); the fail-fast gate lives in Start-StashVM, not here. Get-YurunaHostID and Get-Password must be loaded in the caller's session.
.PARAMETER GuestReachableAddress
The address this host is reachable at FROM the guest being built. Substituted when the share's server name resolves to an address no guest could dial (loopback / link-local), which is what a local-lab hosts-file alias resolves to.
#>
function Get-YurunaStashSeedValue {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter()][AllowNull()]$Config,
        [Parameter()][AllowNull()][AllowEmptyString()][string]$GuestReachableAddress
    )
    return Get-PoolStorageSeedValueCore -Tier stash -Config $Config -GuestReachableAddress $GuestReachableAddress
}

function Get-PoolStorageSeedValueCore {
    <# .SYNOPSIS
        Resolves the selected storage tier into seed values.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][ValidateSet('pool', 'stash', 'images')][string]$Tier,
        [Parameter()][AllowNull()]$Config,
        [Parameter()][AllowNull()][AllowEmptyString()][string]$GuestReachableAddress
    )
    $reader = switch ($Tier) {
        'stash' { 'Get-YurunaStashStorageConfig' }
        'images' { 'Get-ImageStorageConfig' }
        default { 'Get-YurunaPoolStorageConfig' }
    }
    $messageKey0 = if ($Tier -eq 'stash') { 'runner.operator_a598b092ac269721' } else { 'runner.operator_93b53fc9b0a7e742' }
    $messageKey1 = if ($Tier -eq 'stash') { 'runner.operator_a858d26a381eba4d' } else { 'runner.operator_5be04f6e27fb57bc' }
    $messageKey2 = if ($Tier -eq 'stash') { 'runner.operator_51c78706304ea43f' } else { 'runner.operator_775ac9694d358236' }
    $out = @{ NetworkPath = ''; NetworkIP = ''; NetworkUser = ''; Password = ''; HostID = '' }
    if ($Tier -eq 'images') {
        $out.SharedNas = $false
        $out.SingleDownloadLimit = 10800
    }
    try { $out.HostID = [string](Get-YurunaHostID) } catch { Write-Verbose "pool seed hostID: $($_.Exception.Message)" }
    if (-not $out.HostID) { $out.HostID = 'unknown-host' }
    $cfg = $null
    if ($Config) {
        try { $cfg = & $reader -Config $Config } catch { Write-Verbose "pool seed config: $($_.Exception.Message)" }
    }
    if (-not $cfg) { return $out }
    if ($Tier -eq 'images') {
        $out.SharedNas = $cfg.SharedNas
        $out.SingleDownloadLimit = $cfg.SingleDownloadLimit
    }
    $user    = [string]$cfg.NetworkUser
    $netPath = Get-PoolStorageUncPath -Path $cfg.NetworkPath -Style unix
    # Refuse a value with a single quote: it would unbalance the guest's env
    # entries and the pool-nas.cifs.cred file.
    if (($netPath -match "'") -or ($user -match "'")) {
        if ($Tier -eq 'images') { Write-Warning 'The images NAS share and account cannot contain a single quote.' }
        else { Write-Warning (Format-YurunaOperatorMessage -Key $messageKey0) }
        return $out
    }
    $netPwd = ''
    if ($user -and (Test-PoolStorageVaultReady -Config $cfg -WarningAction SilentlyContinue)) {
        $credentialUser = if ($cfg.CredentialKey) { $cfg.CredentialKey } else { $user }
        $lookup = if ($cfg.SharedNas) { @{ ReadOnly = $true } } else { @{} }
        try { $netPwd = [string](Get-Password -Username $credentialUser @lookup) } catch { Write-Verbose "$Tier seed password: $($_.Exception.Message)" }
    }
    $out.NetworkPath = $netPath
    $out.NetworkUser = $user
    $out.Password    = $netPwd
    # Resolve the NAS hostname to an IPv4 on the HOST (where NetBIOS/DNS
    # works). A Linux guest often cannot resolve a bare NetBIOS name like
    # 'wserver', so the guest's cifs mount can use ip=<this> and skip name
    # resolution. Empty when unresolvable -> guest falls back to name resolution.
    $resolved = ''
    try {
        $server = Get-PoolStorageServerName -NetworkPath $cfg.NetworkPath
        if ($server) {
            $ip = [System.Net.Dns]::GetHostAddresses($server) |
                Where-Object { $_.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1
            if ($ip) { $resolved = $ip.IPAddressToString }
        }
    } catch { Write-Verbose "pool seed ip resolve: $($_.Exception.Message)" }
    $out.NetworkIP = Select-PoolStorageSeedAddress -ResolvedAddress $resolved -GuestReachableAddress $GuestReachableAddress
    if ($Tier -eq 'images') { return $out }
    if ($resolved -and $out.NetworkIP -eq $resolved) { return $out }
    if ($resolved -and $out.NetworkIP) {
        Write-Information (Format-YurunaOperatorMessage -Key $messageKey1 -Arguments @{ server = "$server"; resolved = "$resolved"; networkIp = "$($out.NetworkIP)" }) -InformationAction Continue
    } elseif ($resolved) {
        Write-Warning (Format-YurunaOperatorMessage -Key $messageKey2 -Arguments @{ server = "$server"; resolved = "$resolved" })
    }
    return $out
}

function Get-YurunaPoolSeedValue {
    <#
    .SYNOPSIS
        Resolves the pool storage seed configuration and guest-reachable address.
    .DESCRIPTION
        Pool control and download agent VMs need the pool NAS share,
        network user, vault password and host ID in cloud-init. The pool
        networkStorage keys supply those values. Unavailable values stay blank;
        each service's Start script owns the fail-fast gate. Get-YurunaHostID
        and Get-Password must be loaded in the caller's session.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter()][AllowNull()]$Config,
        [Parameter()][AllowNull()][AllowEmptyString()][string]$GuestReachableAddress
    )
    return Get-PoolStorageSeedValueCore -Tier pool -Config $Config -GuestReachableAddress $GuestReachableAddress
}

# --- REGION: Get-YurunaImagesSeedValue
function Get-YurunaImagesSeedValue {
    <#
    .SYNOPSIS
        Resolve image storage coordinates and the configured download limit for the guest.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter()][AllowNull()]$Config,
        [Parameter()][AllowNull()][AllowEmptyString()][string]$GuestReachableAddress
    )
    return Get-PoolStorageSeedValueCore -Tier images -Config $Config -GuestReachableAddress $GuestReachableAddress
}

function Remove-PoolStorageTreeFast {
    <# .SYNOPSIS
    Delete a directory tree with .NET's recursive delete, several subtrees at a time. Never throws.
    .DESCRIPTION
    SMB has no recursive delete, so the client still sends a request for every
    file, and on a NAS the round-trip latency bounds the deletion rather than the
    bandwidth. Deleting up to ThrottleLimit subtrees at once overlaps those
    requests. A linked directory is never split or followed: the recursive delete
    removes the link itself and leaves its target alone. A path that is itself a
    link, or a file, is left to the caller's Remove-Item.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Remove-PoolStorageTree owns confirmation and calls this routine only after ShouldProcess approves the delete.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [ValidateRange(1, 64)][int]$ThrottleLimit = 8)

    $root = [IO.DirectoryInfo]::new($Path)
    if (-not $root.Exists -or $root.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) { return }
    $frontier = @($root)
    try {
        for ($depth = 0; $depth -lt 3 -and $frontier.Count -lt $ThrottleLimit * 2; $depth++) {
            $children = @(foreach ($directory in $frontier) {
                    $directory.EnumerateDirectories() | Where-Object { -not $_.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint) }
                })
            if ($children.Count -eq 0) { break }
            $frontier = $children
        }
    } catch {
        Write-Verbose "poolStorage: deleting '$Path' as one tree: $($_.Exception.Message)"
        $frontier = @($root)
    }
    if ($frontier.Count -gt 1) {
        $frontier.FullName | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
            $subtree = $_
            try { [IO.Directory]::Delete($subtree, $true) } catch { Write-Verbose "poolStorage: '$subtree' is left for the retry: $($_.Exception.Message)" }
        }
    }
    try { [IO.Directory]::Delete($Path, $true) }
    catch {
        Write-Verbose "poolStorage: '$Path' is left for the retry: $($_.Exception.Message)"
        if (-not $IsWindows) { return }
        # .NET 10's recursive delete unmounts a junction with DeleteVolumeMountPoint,
        # which current Windows refuses without elevation, so the whole tree fails on
        # its first junction. RemoveDirectory removes the junction itself; unlink
        # every link first, never descending into one, then delete the tree again.
        try {
            $pending = [Collections.Generic.Stack[IO.DirectoryInfo]]::new()
            $pending.Push($root)
            while ($pending.Count -gt 0) {
                foreach ($child in $pending.Pop().EnumerateDirectories()) {
                    if ($child.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) { $child.Delete() } else { $pending.Push($child) }
                }
            }
            [IO.Directory]::Delete($Path, $true)
        } catch { Write-Verbose "poolStorage: '$Path' is left for the retry: $($_.Exception.Message)" }
    }
}

<#
.SYNOPSIS
Recursively deletes a path on the pool share, retrying within a wall-clock budget.
Returns $true when the path is gone, $false when the budget ran out (the last error
is written as a warning).
.DESCRIPTION
A plain Remove-Item -Recurse -Force is not reliable against an SMB-backed share: the
server acknowledges the child deletes before it has fully released the directory
entries, so the RemoveDirectory that follows fails with "The directory is not empty"
against a directory that enumeration already reports as empty. Retrying the SAME
call succeeds once the server settles.

The first pass is Remove-PoolStorageTreeFast. Remove-Item spends several provider
calls on every file, which over SMB is several network round trips per file and
turns a large lab tree into hours of deletion. Whatever the fast pass leaves, such as
a read-only file on Windows, goes to Remove-Item, which clears the attribute.

Each attempt deletes what it can, so progress is monotonic across retries and a deep
tree converges even if several levels race. The budget is a deadline rather than an
attempt count, so one slow attempt shrinks the remaining retries instead of extending
the total. It starts after the fast pass, whose length depends on the size of the
tree rather than on the server settling. A path that has already vanished is success,
which keeps callers idempotent.
.OUTPUTS
System.Boolean -- $true when the path no longer exists.
#>
function Remove-PoolStorageTree {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [int]$BudgetSeconds = 60,
        [int]$DelayMs = 250
    )
    if (-not (Test-Path -LiteralPath $Path)) { return $true }
    if (-not $PSCmdlet.ShouldProcess($Path, (Format-YurunaOperatorMessage -Key 'runner.operator_5fe7035d37195fae'))) { return $false }
    Remove-PoolStorageTreeFast -Path $Path
    if (-not (Test-Path -LiteralPath $Path)) { return $true }
    $deadlineUtc = [DateTime]::UtcNow.AddSeconds([Math]::Max(1, $BudgetSeconds))
    $lastError   = ''
    while ($true) {
        try {
            Remove-Item -LiteralPath $Path -Recurse -Force -Confirm:$false -ErrorAction Stop
            return $true
        } catch {
            $lastError = $_.Exception.Message
            if (-not (Test-Path -LiteralPath $Path)) { return $true }
        }
        if ([DateTime]::UtcNow.AddMilliseconds($DelayMs) -ge $deadlineUtc) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_bcd16e2884ef961a' -Arguments @{ path = "$Path"; budgetSeconds = "${BudgetSeconds}"; lastError = "$lastError" })
            return $false
        }
        Write-Verbose "poolStorage: retrying delete of '$Path' ($lastError)"
        Start-Sleep -Milliseconds $DelayMs
    }
}

Export-ModuleMember -Function `
    Get-PoolStorageUncPath, Test-PoolStorageMountMatch, Get-PoolStorageServerName, `
    Get-PoolStorageComparableMountPoint, Get-PoolStorageProcessErrorDetail, `
    Test-PoolStorageSudoRefusal, Get-PoolStorageLastMountError, `
    Test-PoolStorageServerIsLocal, `
    ConvertFrom-PoolStorageMountLine, Find-PoolStorageConflictingMount, `
    Get-PoolStorageConflictingMount, Clear-PoolStorageConflictingMount, Dismount-PoolStoragePoint, `
    Find-PoolStorageSupersededMount, Get-PoolStorageSupersededMount, `
    Find-PoolStorageTierMount, Get-PoolStorageTierMount, Get-PoolStorageMountLine, `
    Get-PoolStorageNormalAddress, Get-PoolStorageHostAddress, Test-PoolStorageAddressIsLocal, `
    Get-PoolStorageMultichannelPeer, Get-PoolStorageEstablishedPeer, Get-PoolStorageCifsPeer, `
    Get-PoolStorageSocketLine, Resolve-PoolStorageMountPeer, Get-PoolStorageMountOwnership, `
    Dismount-PoolStorageShare, Dismount-PoolStorageLabMount, `
    Get-YurunaPoolStorageConfig, Get-YurunaStashStorageConfig, Get-ImageStorageConfig, Get-ImageStorageMode, `
    Get-ImageDownloadHeadStartSeconds, Assert-YurunaImagesNasPath, Test-PoolStorageLabFolderLocation, Test-YurunaPoolStorageMounted, `
    Test-PoolStorageMountEntry, Test-PoolStorageWriteProbe, Connect-YurunaPoolStorage, `
    Get-PoolStorageRuntimeDirectory, Get-PoolStorageLiveLease, Enter-PoolStorageMount, Exit-PoolStorageMount, Repair-YurunaPoolStorageMount, `
    Get-PoolStorageLinuxSudoHint, Get-PoolStorageSudoSpec, Get-PoolStorageMountCommand, Get-PoolStorageMountTier, Set-PoolStorageSudoers, `
    Get-PoolStorageSudoCommandPath, Test-PoolStorageSudoReady, Test-PoolStorageCifsHelper, `
    Sync-YurunaPoolStorageFolder, Test-PoolStorageVaultDecision, Get-PoolStorageCycleIdentity, `
    Get-PoolStoragePendingSet, Merge-PoolStorageLedger, Read-PoolStorageLedger, `
    Write-PoolStorageLedger, Test-PoolStorageServerReachable, Test-PoolStorageVaultReady, `
    Test-PoolStorageStoredCredential, `
    Test-PoolStorageHostResolvable, Get-PoolStorageStaleAliasMount, `
    Remove-PoolStorageStaleAliasMount, Initialize-PoolStorageTargetFolder, Get-PoolStorageLabMountPoint, Confirm-YurunaLabStorageCopy, Copy-YurunaLabStorageDirectory, `
    Get-YurunaSyzygyStorageRootType, `
    Get-PoolStorageHostFolderPath, Get-PoolStorageCycleRootPath, Initialize-PoolStorageHostFolder, `
    Get-PoolStorageReplicationOrder, Get-PoolStorageHealthWarning, `
    Invoke-PoolStorageReplication, Get-YurunaStashSeedValue, Get-YurunaPoolSeedValue, Get-YurunaImagesSeedValue, `
    Test-PoolStorageRoutableAddress, Select-PoolStorageSeedAddress, `
    Remove-PoolStorageTree, ConvertTo-PoolStorageBool, `
    Test-PoolStorageCycleCopy, Get-PoolStorageFolderSize, Get-PoolStorageFreeSpace, `
    Test-PoolStorageSpaceSufficient, Get-PoolStorageProjectedSize, Format-PoolStorageSize, `
    Add-PoolStorageArchivedSize, Enter-PoolStorageReplicationLock, Exit-PoolStorageReplicationLock
