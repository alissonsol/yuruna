<#PSScriptInfo
.VERSION 2026.12.07
.GUID 426b5e54-fbb6-4398-849c-4e49eda31278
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
    config service: serves NAS connection info + credentials over mutual
    TLS to ONLY the VMs running under this host.
.DESCRIPTION
    A small TcpListener + SslStream service (cross-platform: SslStream works
    identically on Windows/Linux/macOS, unlike HttpListener HTTPS which needs
    http.sys and is Windows-only). It presents a server leaf signed by this
    host's Config CA (Test.ConfigServiceCA.psm1) and REQUIRES a client certificate
    that chains to the same CA -- so only a VM this host created (and baked a
    client leaf into) can fetch. Credentials are resolved LIVE per request via
    Get-Password (the vault), so a rotated NAS password reaches a running VM on
    its next poll -- the fix for the bake-once staleness that breaks replication
    when a password changes.

    Routes (mTLS required on all):
      GET /healthz          -> "ok"
      GET /v1/nas/stash     -> ystash-nas connection info + credential (JSON)
      GET /v1/nas/pool      -> ypool-nas connection info + credential (JSON)

    Design: docs/test-config.md. Posture
    (mTLS, TLS, EC P-256) is operator-approved; the NAS password keeps its
    existing vault storage.

    Launcher mode (default) mints the CA + server leaf, opens the host firewall
    (best-effort: Windows Defender Firewall, or ufw on Linux), then re-execs
    this script detached with -Serve and records config-server.pid. -Serve runs
    the blocking listener loop.
.PARAMETER Port
    TCP port to listen on. 0 (default) resolves configService.port from
    the configuration inherited through YURUNA_CONFIG_PATH, or the in-tree
    test.config.yml when unset, falling back to 8443.
.PARAMETER Serve
    Internal: run the blocking listener loop in THIS process (the launcher
    re-execs itself with this switch, detached).
.PARAMETER Restart
    Force a kill + relaunch even when a healthy instance is already serving
    (e.g. after deploying new service code). Without it the launcher is a no-op
    when the service is already up -- so the runner can re-ensure it every cycle
    cheaply, and it self-heals after a host reboot or crash.
#>

param(
    [int]$Port = 0,
    [switch]$Serve,
    [switch]$Restart
)

Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking

$ErrorActionPreference = 'Stop'
# Benign native non-zero exits (chmod on a tmpfs, a firewall-rule probe) must not
# abort under EAP=Stop, which PS 7.4+ does while this preference is $true.
$PSNativeCommandUseErrorActionPreference = $false
# In the detached -Serve process, force PLAIN-TEXT rendering so the redirected
# stderr (config-server.err) is readable text, not ANSI/VT color escapes that make
# the file look "binary" when a startup error is written. $PSStyle is PS 7.2+;
# guard for 7.0/7.1 where it does not exist.
if ($Serve -and (Get-Variable -Name PSStyle -ErrorAction Ignore)) {
    try { $PSStyle.OutputRendering = 'PlainText' } catch { $null = $_ }
}

# Seconds to wait for the detached service to pass the guests' handshake on
# $Port before warning.
$script:ConfigServiceReadyTimeoutSeconds = 30
$script:ConfigServiceDefaultPort         = 8443

Import-Module (Join-Path $PSScriptRoot '../modules/Test.Prelude.psm1') -Global -Force
$paths      = Initialize-YurunaEntryPoint -ScriptRoot $PSScriptRoot -InsideSubfolder
$TestRoot   = $paths.TestRoot
$ModulesDir = $paths.ModulesDir
# Test.YurunaDir owns Initialize-YurunaRuntimeDir (and $env:YURUNA_RUNTIME_DIR).
# The Prelude only returns the path bundle; it does not load this module, so it
# must be imported before the runtime-dir call below resolves.
Import-Module (Join-Path $ModulesDir 'Test.YurunaDir.psm1') -Global -Force
$null = Initialize-YurunaRuntimeDir
$RuntimeDir = $env:YURUNA_RUNTIME_DIR
$PidFile    = Join-Path $RuntimeDir 'config-server.pid'

# Module set: CA + storage-config + vault (authentication extension) + config reader.
Import-Module (Join-Path $ModulesDir 'Test.ConfigServiceCA.psm1') -Global -Force
Import-Module (Join-Path $ModulesDir 'Test.PoolStorage.psm1')  -Global -Force
Import-Module (Join-Path $ModulesDir 'Test.Config.psm1')       -Global -Force
Import-Module (Join-Path $ModulesDir 'Test.Extension.psm1')    -Global -Force
# Load the active authentication extension (exports Get-Password / Get-EffectiveUser
# / Test-VaultEntry). RequireSingle: exactly one authentication implementation.
$null = @(Import-Extension -Area 'authentication' -RequireSingle)

if ($Port -le 0) {
    $Port = $script:ConfigServiceDefaultPort
    $configPath = $paths.ConfigPath
    if (Test-Path -LiteralPath $configPath) {
        try {
            $cfg = Get-Content -Raw -LiteralPath $ConfigPath | ConvertFrom-Yaml -Ordered
            if ($cfg.configService -and $cfg.configService.port) { $Port = [int]$cfg.configService.port }
        } catch { Write-Verbose "configService.port parse failed: $($_.Exception.Message)" }
    }
}

# --- REGION: Shared helpers (used by the -Serve loop)
# See https://yuruna.link/42e220c4-0008
function Resolve-YurunaNasPayload {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][ValidateSet('stash', 'pool')][string]$Name,
        [Parameter(Mandatory)][string]$ConfigPath
    )
    if (-not (Test-Path -LiteralPath $ConfigPath)) { return $null }
    $tc = $null
    try { $tc = Read-TestConfig -Path $ConfigPath } catch { Write-Verbose "Read-TestConfig: $($_.Exception.Message)"; return $null }
    if (-not $tc) { return $null }
    $nasCfg = if ($Name -eq 'stash') {
        Get-YurunaStashStorageConfig -Config $tc
    } else {
        Get-YurunaPoolStorageConfig -Config $tc
    }
    if (-not $nasCfg) { return $null }
    $user = [string]$nasCfg.NetworkUser
    if ([string]::IsNullOrWhiteSpace($user)) { return $null }
    # Gate exactly like New-VM / the host drain: only fetch when a real
    # credential exists (a non-empty vaultKey, or an already-stored entry).
    $hasReal = $false
    try {
        # The authentication extension keeps users.yml for the life of a
        # process, and this one serves for days: a vaultKey mapped after it
        # started, such as a NAS account a lab start just stored, would stay
        # invisible and the share refused until a restart.
        if (Get-Command Reset-UsersConfigCache -ErrorAction SilentlyContinue) { Reset-UsersConfigCache -Confirm:$false }
        $eff = Get-EffectiveUser -LogicalUser $user
        $vaultKey = if ($eff -and $eff.vaultKey) { [string]$eff.vaultKey } else { $user }
        $hasReal = (-not [string]::IsNullOrWhiteSpace($eff.vaultKey)) -or (Test-VaultEntry -VaultKey $vaultKey)
    } catch { Write-Verbose "vault gate: $($_.Exception.Message)" }
    if (-not $hasReal) { return $null }
    $pw = $null
    try { $pw = Get-Password -Username $user } catch { Write-Verbose "Get-Password: $($_.Exception.Message)" }
    if ([string]::IsNullOrEmpty($pw)) { return $null }
    $networkPath = Get-PoolStorageUncPath -Path $nasCfg.NetworkPath -Style unix
    $networkIp = ''
    try {
        # Hosts-file and NetBIOS aliases known to the host may not resolve in
        # a Linux guest. Send the resolved address over the same mTLS channel.
        $server = Get-PoolStorageServerName -NetworkPath $networkPath
        $addresses = @([System.Net.Dns]::GetHostAddresses($server))
        $address = $addresses | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1
        if (-not $address) { $address = $addresses | Select-Object -First 1 }
        if ($address) { $networkIp = $address.ToString() }
    } catch { Write-Verbose "NAS address resolution unavailable for $Name" }
    $verSrc = "$Name|$networkPath|$networkIp|$user|$pw"
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $verBytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($verSrc))
        $version  = (($verBytes | ForEach-Object { $_.ToString('x2') }) -join '')
    } finally { $sha.Dispose() }
    return @{
        name        = $Name
        networkPath = $networkPath
        networkIp   = $networkIp
        username    = $user
        password    = $pw
        localPath   = $nasCfg.LocalPath
        version     = $version
    }
}

# Read an HTTP request line + headers from the TLS stream (we ignore the body --
# all routes are GET). Returns @{ Method; Path } or $null on a malformed/empty
# request. Bounded to MaxHeaderBytes so a client cannot stream forever.
function Read-YurunaHttpRequest {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][System.IO.Stream]$Stream,
        [int]$MaxHeaderBytes = 8192
    )
    $buf  = [System.Text.StringBuilder]::new()
    $one  = [byte[]]::new(1)
    $count = 0
    while ($count -lt $MaxHeaderBytes) {
        $n = $Stream.Read($one, 0, 1)
        if ($n -le 0) { break }
        [void]$buf.Append([char]$one[0])
        $count++
        $s = $buf.ToString()
        if ($s.EndsWith("`r`n`r`n") -or $s.EndsWith("`n`n")) { break }
    }
    $text = $buf.ToString()
    $firstLine = ($text -split "`r?`n", 2)[0]
    if ([string]::IsNullOrWhiteSpace($firstLine)) { return $null }
    $parts = $firstLine.Trim() -split '\s+'
    if ($parts.Count -lt 2) { return $null }
    return @{ Method = $parts[0]; Path = $parts[1] }
}

# Write a minimal HTTP/1.1 response over the TLS stream and flush.
function Write-YurunaHttpResponse {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.IO.Stream]$Stream,
        [Parameter(Mandatory)][int]$StatusCode,
        [Parameter(Mandatory)][string]$StatusText,
        [Parameter()][string]$Body = '',
        [Parameter()][string]$ContentType = 'application/json'
    )
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
    $head = "HTTP/1.1 $StatusCode $StatusText`r`n" +
            "Content-Type: $ContentType`r`n" +
            "Content-Length: $($bodyBytes.Length)`r`n" +
            "Cache-Control: no-store`r`n" +
            "Connection: close`r`n`r`n"
    $headBytes = [System.Text.Encoding]::ASCII.GetBytes($head)
    $Stream.Write($headBytes, 0, $headBytes.Length)
    if ($bodyBytes.Length -gt 0) { $Stream.Write($bodyBytes, 0, $bodyBytes.Length) }
    $Stream.Flush()
}

# The blocking accept loop. One connection at a time (poll volume is tiny: one
# request per VM per hour). Each connection is fully isolated in try/catch +
# socket timeouts so a slow/hostile client cannot wedge the loop.
function Invoke-YurunaConfigServeLoop {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$ListenPort,
        [Parameter(Mandatory)][string]$ConfigPath
    )
    $serverCert = New-YurunaConfigServerCertificate
    $caPublic   = Get-YurunaConfigCaPublicCertificate
    $tls = [System.Security.Authentication.SslProtocols]::Tls12 -bor [System.Security.Authentication.SslProtocols]::Tls13
    # The private host CA is intentionally absent from the OS trust store.
    # Give the handshake its own trust root; a null callback otherwise uses
    # system trust and rejects every legitimate guest before authorization.
    $clientPolicy = [System.Security.Cryptography.X509Certificates.X509ChainPolicy]::new()
    $clientPolicy.TrustMode = [System.Security.Cryptography.X509Certificates.X509ChainTrustMode]::CustomRootTrust
    $clientPolicy.RevocationMode = [System.Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
    [void]$clientPolicy.CustomTrustStore.Add($caPublic)
    [void]$clientPolicy.ApplicationPolicy.Add([System.Security.Cryptography.Oid]::new('1.3.6.1.5.5.7.3.2'))

    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Any, $ListenPort)
    $listener.Start()
    Write-Information "config service listening (mTLS) on 0.0.0.0:$ListenPort" -InformationAction Continue
    try {
        while ($true) {
            $client = $null; $ssl = $null
            try {
                $client = $listener.AcceptTcpClient()
                $client.ReceiveTimeout = 10000
                $client.SendTimeout    = 10000
                $netStream = $client.GetStream()
                $ssl = [System.Net.Security.SslStream]::new($netStream, $false)
                $opts = [System.Net.Security.SslServerAuthenticationOptions]::new()
                $opts.CertificateChainPolicy         = $clientPolicy
                $opts.ServerCertificate              = $serverCert
                $opts.ClientCertificateRequired      = $true
                $opts.EnabledSslProtocols            = $tls
                $opts.CertificateRevocationCheckMode = [System.Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
                $ssl.AuthenticateAsServer($opts)

                $clientOk = Test-YurunaConfigClientCertificate -Certificate $ssl.RemoteCertificate -CaCertificate $caPublic
                if (-not $clientOk) {
                    Write-YurunaHttpResponse -Stream $ssl -StatusCode 403 -StatusText 'Forbidden' -Body '{"ok":false,"error":"client certificate not issued by this host"}'
                    continue
                }

                $req = Read-YurunaHttpRequest -Stream $ssl
                if (-not $req) { continue }
                if ($req.Method -ne 'GET') {
                    Write-YurunaHttpResponse -Stream $ssl -StatusCode 405 -StatusText 'Method Not Allowed' -Body '{"ok":false,"error":"only GET is supported"}'
                    continue
                }
                $path = ($req.Path -split '\?', 2)[0]
                if ($path -eq '/healthz') {
                    Write-YurunaHttpResponse -Stream $ssl -StatusCode 200 -StatusText 'OK' -Body 'ok' -ContentType 'text/plain'
                    continue
                }
                if ($path -match '^/v1/nas/(stash|pool)$') {
                    $name = $Matches[1]
                    $payload = Resolve-YurunaNasPayload -Name $name -ConfigPath $ConfigPath
                    if (-not $payload) {
                        Write-YurunaHttpResponse -Stream $ssl -StatusCode 503 -StatusText 'Service Unavailable' -Body "{`"ok`":false,`"error`":`"$name NAS is not configured or its vault credential is unset`"}"
                        continue
                    }
                    $json = ($payload | ConvertTo-Json -Compress -Depth 4)
                    Write-YurunaHttpResponse -Stream $ssl -StatusCode 200 -StatusText 'OK' -Body $json
                    continue
                }
                Write-YurunaHttpResponse -Stream $ssl -StatusCode 404 -StatusText 'Not Found' -Body '{"ok":false,"error":"unknown route"}'
            } catch {
                Write-Verbose "config-service connection error: $($_.Exception.Message)"
            } finally {
                if ($ssl)    { try { $ssl.Dispose() }    catch { $null = $_ } }
                if ($client) { try { $client.Dispose() } catch { $null = $_ } }
            }
        }
    } finally {
        try { $listener.Stop() } catch { $null = $_ }
    }
}

# --- REGION: -Serve -- run the loop in this (detached) process
if ($Serve) {
    $cfgPath = $paths.ConfigPath
    Invoke-YurunaConfigServeLoop -ListenPort $Port -ConfigPath $cfgPath
    return
}

# --- REGION: Launcher
Import-Module (Join-Path $TestRoot 'modules/Test.VMUtility.psm1') -Global -Force
Import-Module (Join-Path $TestRoot 'modules/Test.PortOwner.psm1') -Global -Force

# Health marker the runner / status service / operator can read to see the service
# is alive (turns "silently down" into a visible state). Best-effort.
function Write-YurunaConfigHealth {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Best-effort liveness breadcrumb; a single small write, no actionable -WhatIf.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][bool]$Up, [Parameter(Mandatory)][int]$HealthPort)
    try {
        $h = [ordered]@{ up = $Up; port = $HealthPort; checkedUtc = ([DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)) }
        [System.IO.File]::WriteAllText((Join-Path $RuntimeDir 'config-server.health'), ($h | ConvertTo-Json -Compress), [System.Text.UTF8Encoding]::new($false))
    } catch { Write-Verbose "config health write: $($_.Exception.Message)" }
}

# Surface the detached serve process's captured stderr/stdout IN PLAIN TEXT in this
# window so a start-up failure is diagnosable without opening config-server.err --
# which can carry ANSI/VT escapes (a "binary"-looking file). Strips escape sequences
# and stray control bytes; prints whatever readable text remains.
function Show-YurunaConfigServerLog {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$RuntimeDir)
    $shownAny = $false
    foreach ($entry in @(@('config-server.err', 'stderr'), @('config-server.out', 'stdout'))) {
        $logFile = Join-Path $RuntimeDir $entry[0]
        if (-not (Test-Path -LiteralPath $logFile)) { continue }
        $raw = ''
        try { $raw = [System.IO.File]::ReadAllText($logFile) } catch { continue }
        if ([string]::IsNullOrWhiteSpace($raw)) { continue }
        $clean = [regex]::Replace($raw, "\x1b\[[0-9;?]*[ -/]*[@-~]", '')          # ANSI CSI (color/cursor)
        $clean = $clean -replace "\x1b", ''                                       # stray ESC introducers
        $clean = [regex]::Replace($clean, "[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]", '')  # control bytes (keep tab/CR/LF)
        $clean = $clean.Trim()
        if ([string]::IsNullOrWhiteSpace($clean)) { continue }
        $shownAny = $true
        Write-Warning "  --- config service $($entry[1]) ($($entry[0])) ---"
        foreach ($line in ($clean -split "`r?`n")) {
            if (-not [string]::IsNullOrWhiteSpace($line)) { Write-Warning "    $($line.TrimEnd())" }
        }
    }
    if (-not $shownAny) {
        Write-Warning "  (no captured output yet -- the process may have died before writing, or the port closed after it started)"
    }
}

# --- REGION: Check for an existing server
# Skip-if-healthy: every service start ensures this, so a no-op while the
# recorded instance serves keeps it cheap and non-disruptive. -Restart forces a
# replace (deploying new service code). A port that merely accepts is not
# enough: an instance left from a removed or replaced runtime tree serves a CA
# no newly seeded guest trusts, so the instance must pass the guests' own
# handshake. A host reboot or crash that leaves no live listener falls through
# to a fresh launch -- self-healing.
$existingPid = $null
if (Test-Path -LiteralPath $PidFile) { try { $existingPid = [int](Get-Content -Raw -LiteralPath $PidFile).Trim() } catch { $existingPid = $null } }
$existingProc = if ($existingPid) { Get-Process -Id $existingPid -ErrorAction SilentlyContinue } else { $null }
$existingRecorded = $existingProc -and (Test-PidFileIdentity -PidFile $PidFile -Process $existingProc)
if (-not $Restart -and $existingRecorded -and (Test-YurunaConfigServiceIdentity -Port $Port)) {
    Write-Verbose "config service already running (pid $existingPid) on :$Port; no action."
    Write-YurunaConfigHealth -Up $true -HealthPort $Port
    return
}
if ($existingRecorded) {
    # Without -Restart, the recorded instance failed the guests' handshake.
    if ($Restart) { Write-Verbose "Replacing config service (pid $existingPid)..." }
    else { Write-Warning "The config service (pid $existingPid) on :$Port does not pass the guests' handshake with this machine's certificate authority; replacing it." }
    Stop-Process -Id $existingPid -Force -ErrorAction SilentlyContinue
    # Its socket closes with it; the port check below must not find it there.
    Wait-Process -Id $existingPid -Timeout 10 -ErrorAction SilentlyContinue
} elseif ($existingProc) {
    # Confirm identity before a force-kill: the OS can recycle config-server.pid
    # onto an unrelated process on a long-uptime host, and killing that would
    # take down whatever now owns the PID. Not ours -> leave it, clear the stale file.
    Write-Warning "PID $existingPid is not the config service (started after the PID file -- recycled onto an unrelated process); leaving it running and clearing the stale PID file."
}
if (Test-Path -LiteralPath $PidFile) { Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue }

# --- REGION: Reclaim the port from an unrecorded config service
# A config service keeps serving after its PID file is gone -- its runtime tree
# removed or replaced while it ran -- and then holds the port with a CA no newly
# seeded guest trusts, so a new listener could not bind. Only such a service of
# this user and this tree is stopped; any other holder is named and nothing is
# launched. A service VM keeps the port it was built with, so the advice is to
# free the port, not to move the service.
$holder = Resolve-YurunaConfigPortHolder -Port $Port -ScriptPath $PSCommandPath -Confirm:$false
if ($holder.Status -eq 'Conflict') {
    Write-Warning "Port $Port is held by another process, so the config service cannot start and service VMs cannot fetch their NAS credential: $($holder.Detail). Stop that process; the config service starts on the next service start."
    Write-YurunaConfigHealth -Up $false -HealthPort $Port
    return
}
if ($holder.Status -eq 'Recovered') {
    Write-Warning "Stopped a config service that no PID file recorded on :$Port ($($holder.Detail)), as one left from a removed runtime tree is: newly seeded guests cannot verify it."
}

# --- REGION: Mint the CA and the server leaf
# Mint (idempotent) the CA + server leaf NOW, in the launcher, so the detached
# serve process only loads them and any minting error surfaces here.
[void](Initialize-YurunaConfigCA -Confirm:$false)
[void](New-YurunaConfigServerCertificate -Confirm:$false)

# --- REGION: Open the host firewall (best-effort)
# Best-effort: open the host firewall for the config port (the raw TcpListener
# needs no urlacl/sslcert, but an inbound filter still applies, and service
# guests fetch their NAS credential here). Windows: a 'Yuruna config service'
# rule for the port, which only an elevated launch can add or change. Linux:
# the shared ufw helper, without a sudo prompt; where that cannot read ufw, the
# rule that holds is the one the elevated host setup adds
# (host/ubuntu.kvm/Enable-TestAutomation.ps1). Idempotent.
if ($IsLinux) {
    Import-Module (Join-Path $PSScriptRoot '../modules/Test.StatusFirewall.psm1') -Force
    $fw = Set-YurunaStatusFirewallRule -Port $Port -NonInteractive
    if ($fw.Ensured) {
        Write-Verbose "config port firewall: $($fw.Message)"
    } else {
        # This launcher is a no-op while the service stays up, so a launch
        # that cannot confirm the port is open is the operator's notice before
        # a service guest's NAS mount fails against it. Every result short of
        # Ensured warns: ufw absent (nftables/iptables are not managed), ufw
        # unreadable without a cached sudo credential, the allow refused, and
        # an error inside the helper. The helper also serves the status port,
        # so the warning names the config service itself and quotes the
        # helper's message, which names the cause and, where ufw is in use,
        # the elevated command that opens the port.
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.config_port_firewall_unconfirmed' -Arguments @{ port = "$Port"; detail = "$($fw.Message)" })
    }
}
if ($IsWindows) {
    # A rule that already admits inbound TCP on the port is kept as it stands:
    # an administrator may have narrowed it to the guests' subnet or to the
    # profiles in use, and rebuilding it would undo that without a word. A
    # disabled one is enabled. When none admits the port, a rule for it is
    # added and no rule of that name is removed: every checkout's launcher
    # uses the name, so one for another port can be how another checkout's
    # config service reaches its own guests. A change this launch cannot make
    # (it needs Administrator) warns, as on Linux: the launch is the
    # operator's notice before a service guest's NAS mount fails against the
    # port.
    $ruleName = 'Yuruna config service'
    try {
        $rules = @(Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)
        $admitting = @($rules | Where-Object {
                $filter = $_ | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue
                # A local port entry admits the port when it is the port, Any, or
                # a range such as 8000-8999 that holds it.
                $portAdmitted = @($filter.LocalPort | Where-Object {
                        "$_" -in @('Any', "$Port") -or ("$_" -match '^(\d+)-(\d+)$' -and [int]$Matches[1] -le $Port -and $Port -le [int]$Matches[2])
                    }).Count -gt 0
                "$($_.Direction)" -eq 'Inbound' -and "$($_.Action)" -eq 'Allow' -and "$($filter.Protocol)" -in @('TCP', 'Any') -and $portAdmitted
            })
        if (@($admitting | Where-Object { "$($_.Enabled)" -eq 'True' }).Count) {
            Write-Verbose "Kept the inbound firewall rule for TCP/$Port ($ruleName)."
        } elseif ($admitting.Count) {
            Enable-NetFirewallRule -Name $admitting[0].Name -ErrorAction Stop
            Write-Verbose "Enabled the inbound firewall rule for TCP/$Port ($ruleName)."
        } else {
            New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Action Allow -Protocol TCP -LocalPort $Port -Profile Any -ErrorAction Stop | Out-Null
            Write-Verbose "Opened inbound firewall for TCP/$Port ($ruleName)."
        }
    } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.config_port_firewall_unconfirmed' -Arguments @{ port = "$Port"; detail = "'$ruleName': $($_.Exception.Message)" })
    }
}

# --- REGION: Launch the server as a detached process
# Detach a serve process that outlives this launcher (mirrors Start-StatusService).
$scriptPath = $PSCommandPath
# Set when the detached child is confirmed dead right after launch, so the
# readiness probe below is skipped rather than burning the full timeout waiting
# for a port a dead process will never open.
$launchFailedEarly = $false
if ($IsWindows) {
    $stdinSink = Join-Path $RuntimeDir 'stdin.empty'
    if (-not (Test-Path -LiteralPath $stdinSink)) { [System.IO.File]::WriteAllBytes($stdinSink, [byte[]]@()) }
    $outFile = Join-Path $RuntimeDir 'config-server.out'
    $errFile = Join-Path $RuntimeDir 'config-server.err'
    $quoted  = '"' + $scriptPath + '"'
    $proc = Start-Process -FilePath 'pwsh' `
        -ArgumentList '-NoProfile', '-WindowStyle', 'Hidden', '-File', $quoted, '-Serve', '-Port', "$Port" `
        -RedirectStandardInput  $stdinSink `
        -RedirectStandardOutput $outFile `
        -RedirectStandardError  $errFile `
        -PassThru
    Set-Content -Path $PidFile -Value $proc.Id
} else {
    $errFile = Join-Path $RuntimeDir 'config-server.err'
    $outFile = Join-Path $RuntimeDir 'config-server.out'
    & bash -c "set -m; nohup pwsh -NoProfile -File '$scriptPath' -Serve -Port $Port </dev/null >'$outFile' 2>'$errFile' & echo `$!" |
        Set-Variable -Name bgPid
    # See https://yuruna.link/42e220c4-0008
    $bgPidInt = 0
    if (-not [int]::TryParse("$bgPid".Trim(), [ref]$bgPidInt) -or
        -not (Get-Process -Id $bgPidInt -ErrorAction SilentlyContinue)) {
        Write-Warning "Detached config service did not survive launch (pid '$bgPid'). Captured output:"
        Show-YurunaConfigServerLog -RuntimeDir $RuntimeDir
        $launchFailedEarly = $true
    } else {
        Set-Content -Path $PidFile -Value $bgPidInt
    }
}

# --- REGION: Verify server started
if ($launchFailedEarly) {
    Write-YurunaConfigHealth -Up $false -HealthPort $Port
    Write-Warning "Full logs: $(Join-Path $RuntimeDir 'config-server.err') (stderr), $(Join-Path $RuntimeDir 'config-server.out') (stdout)."
    return
}
# Ready means the launched process is alive and passes the guests' handshake;
# a listener that is not this child proves nothing about what it serves.
$deadline = [DateTime]::UtcNow.AddSeconds($script:ConfigServiceReadyTimeoutSeconds)
$ready = $false
$childExited = $false
while ([DateTime]::UtcNow -lt $deadline) {
    $childExited = if ($IsWindows) { $proc.HasExited } else { -not (Get-Process -Id $bgPidInt -ErrorAction SilentlyContinue) }
    if ($childExited) { break }
    if (Test-YurunaConfigServiceIdentity -Port $Port) { $ready = $true; break }
    Start-Sleep -Milliseconds 500
}
Write-YurunaConfigHealth -Up $ready -HealthPort $Port
if ($ready) {
    Write-Output "config service up on :$Port (mTLS; serves NAS creds to this host's VMs)."
} elseif ($childExited) {
    Write-Warning "config service process exited before it served on :$Port. Captured output from the detached service (plain text):"
    Show-YurunaConfigServerLog -RuntimeDir $RuntimeDir
    Write-Warning "Full logs: $(Join-Path $RuntimeDir 'config-server.err') (stderr), $(Join-Path $RuntimeDir 'config-server.out') (stdout)."
} else {
    Write-Warning "config service process started but did not pass the guests' mutual-TLS handshake on :$Port within $script:ConfigServiceReadyTimeoutSeconds s."
    Write-Warning "Captured output from the detached service (plain text):"
    Show-YurunaConfigServerLog -RuntimeDir $RuntimeDir
    Write-Warning "Full logs: $(Join-Path $RuntimeDir 'config-server.err') (stderr), $(Join-Path $RuntimeDir 'config-server.out') (stdout)."
}
