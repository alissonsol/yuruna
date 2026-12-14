<#PSScriptInfo
.VERSION 2026.12.13
.GUID 42a69299-ddc0-4dba-a6ac-a1103140522a
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna host macos utm caching proxy forwarder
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
    Cross-platform userspace TCP forwarder for the caching-proxy-service VM.

.DESCRIPTION
    The UTM and Hyper-V host drivers run one detached worker per port.
    UTM exposes the shared-NAT VM to remote hosts. Guests on the same
    macOS 26 shared bridge can reach the cache directly. On Windows,
    PROXY protocol lets Squid identify clients across the NAT hop.

.PARAMETER CacheIP
    IP address of the upstream VM.

.PARAMETER Port
    Host listen port. Defaults to YURUNA_CACHING_PROXY_SERVICE_HTTP_PORT
    when set, otherwise 3128.

.PARAMETER VMPort
    Upstream port. Defaults to the host listen port.

.PARAMETER PrependProxyV1
    Send the client address in a PROXY v1 TCP4 or TCP6 header before
    forwarding data. Other address families use PROXY UNKNOWN. Enable
    only for an upstream listener configured to accept PROXY protocol.

.PARAMETER BindAddress
    Interface to bind on. Default "0.0.0.0" (all interfaces) picks up
    the VZ bridge IP (192.168.64.1) without enumerating interfaces.

.PARAMETER PidFile
    Optional path to write this process's PID for the stopper to read.

.PARAMETER LogFile
    Optional path to append per-connection log lines (accepted/
    forwarded/closed). Stdout is still written either way.

.EXAMPLE
    pwsh Start-CachingProxyServiceForwarder.ps1 -CacheIP 192.168.64.3

.EXAMPLE
    # SSH on a non-standard host port:
    pwsh Start-CachingProxyServiceForwarder.ps1 -CacheIP 192.168.64.3 -Port 8022 -VMPort 22

.EXAMPLE
    # How Start-CachingProxyServiceVM.ps1 launches it (detached):
    Start-Process pwsh -ArgumentList @(
        '-NoProfile','-File', $forwarderScript,
        '-CacheIP', '192.168.64.3', '-Port', 3128,
        '-PidFile', "$HOME/.yuruna/image/caching-proxy-service/forwarder.3128.pid",
        '-LogFile', "$HOME/.yuruna/image/caching-proxy-service/forwarder.3128.log"
    )

.LINK
    https://yuruna.link/42f6b05f-002d
.LINK
    https://yuruna.link/42f6b05f-002e
#>

param(
    # The detached process resolves the port before importing host helpers.
    [Parameter(Mandatory)][string]$CacheIP,
    [int]$Port = $(if ($env:YURUNA_CACHING_PROXY_SERVICE_HTTP_PORT -as [int]) { [int]$env:YURUNA_CACHING_PROXY_SERVICE_HTTP_PORT } else { 3128 }),
    [int]$VMPort = 0,
    [switch]$PrependProxyV1,
    [string]$BindAddress = "0.0.0.0",
    [string]$PidFile,
    [string]$LogFile
)

# --- REGION: Configuration
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
if ($VMPort -eq 0) { $VMPort = $Port }

$ErrorActionPreference = "Stop"

$script:ForwarderLogFile = $LogFile

# --- REGION: Write-ForwarderLog
function Write-ForwarderLog {
    <#
    .SYNOPSIS
        Write a timestamped line to stdout and, when available, the log file.
    #>
    param([string]$Message)
    $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Message
    Write-Output $line
    if ($script:ForwarderLogFile) {
        try { Add-Content -LiteralPath $script:ForwarderLogFile -Value $line } catch {
            # Best-effort: stdout already got the line; a disk-full or
            # permission blip must NOT take down the forwarder.
            $null = $_
        }
    }
}

# --- REGION: Start the listener
if ($PidFile) {
    try { $PID | Out-File -FilePath $PidFile -Encoding ascii -Force } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_57638d83b230f03e' -Arguments @{ pidFile = "$PidFile"; message = "$($_.Exception.Message)" })
    }
}

$bindIP = [System.Net.IPAddress]::Parse($BindAddress)
$listener = [System.Net.Sockets.TcpListener]::new($bindIP, $Port)
try {
    $listener.Start()
} catch {
    Write-ForwarderLog "FATAL: could not bind ${BindAddress}:${Port} -- $($_.Exception.Message)"
    exit 1
}
Write-ForwarderLog "listening on ${BindAddress}:${Port} -> ${CacheIP}:${VMPort} (pid $PID)"

# --- REGION: Forward connections
# A bounded runspace pool avoids starting a new process for every connection.
$pool = [RunspaceFactory]::CreateRunspacePool(1, 64)
$pool.Open()

$workerScript = {
    param($client, $targetHost, $targetPort, $sendProxyV1)
    $upstream = $null
    try {
        $upstream = [System.Net.Sockets.TcpClient]::new()
        $upstream.Connect($targetHost, $targetPort)
        $cs = $client.GetStream()
        $us = $upstream.GetStream()
        # The PROXY header must precede any TLS handshake or HTTP request.
        if ($sendProxyV1) {
            try {
                $remote = $client.Client.RemoteEndPoint
                $local  = $client.Client.LocalEndPoint
                $fam = $remote.AddressFamily
                $hdr = if ($fam -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
                    "PROXY TCP4 $($remote.Address) $($local.Address) $($remote.Port) $($local.Port)`r`n"
                } elseif ($fam -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) {
                    "PROXY TCP6 $($remote.Address) $($local.Address) $($remote.Port) $($local.Port)`r`n"
                } else {
                    "PROXY UNKNOWN`r`n"
                }
                $bytes = [System.Text.Encoding]::ASCII.GetBytes($hdr)
                $us.Write($bytes, 0, $bytes.Length)
                $us.Flush()
            } catch {
                # If the header write fails the upstream is unusable --
                # let the catch below tear the pair down.
                throw
            }
        }
        # WaitAny returns when either side of the bidirectional copy
        # finishes (EOF/reset/timeout); tear the pair down.
        $t1 = $cs.CopyToAsync($us)
        $t2 = $us.CopyToAsync($cs)
        [System.Threading.Tasks.Task]::WaitAny(@($t1, $t2)) | Out-Null
    } catch {
        # Connection errors are routine (e.g. upstream reset on long
        # CONNECT tunnels). Swallow; the listener keeps running.
        $null = $_
    } finally {
        if ($client)   { try { $client.Close()   } catch { $null = $_ } }
        if ($upstream) { try { $upstream.Close() } catch { $null = $_ } }
    }
}

try {
    while ($true) {
        $client = $listener.AcceptTcpClient()
        $ps = [PowerShell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddScript($workerScript).
                AddArgument($client).
                AddArgument($CacheIP).
                AddArgument($VMPort).
                AddArgument($PrependProxyV1.IsPresent)
        [void]$ps.BeginInvoke()
    }
} finally {
    # Shutdown-path cleanup: best-effort. Errors here are irrelevant --
    # the process is exiting and the OS reclaims sockets/fds.
    try { $listener.Stop() } catch { $null = $_ }
    try { $pool.Close(); $pool.Dispose() } catch { $null = $_ }
    if ($PidFile -and (Test-Path -LiteralPath $PidFile)) {
        try { Remove-Item -LiteralPath $PidFile -Force } catch { $null = $_ }
    }
    Write-ForwarderLog "shutting down"
}
