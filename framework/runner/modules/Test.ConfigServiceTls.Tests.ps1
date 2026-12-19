<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42b2a26c-2f83-45a5-9ea1-2968fe3e40d9
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test config mtls security pester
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
    Exercise the configuration service's actual TLS accept loop with disposable host
    CAs and guest certificates on an ephemeral loopback port.
#>

BeforeAll {
    $here = Split-Path -Parent $PSCommandPath
    Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    $script:Work = New-YurunaTestTempDir -Prefix 'yrn-config-tls'
    $script:SavedRuntime = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
    $script:CAModule = Join-Path $here 'Test.ConfigurationServiceCA.psm1'
    Import-Module $script:CAModule -Force -DisableNameChecking
    $env:YURUNA_RUNTIME_DIR = Join-Path $script:Work 'trusted'
    $null = [IO.Directory]::CreateDirectory($env:YURUNA_RUNTIME_DIR)
    $null = Initialize-ConfigurationServiceCA -Confirm:$false
    $null = New-YurunaConfigServerCertificate -Confirm:$false
    $script:CAPath = Join-Path $env:YURUNA_RUNTIME_DIR 'host-config-ca/ca.crt'
    $script:TrustedRuntime = $env:YURUNA_RUNTIME_DIR
    $trusted = New-YurunaConfigClientCertificate -SubjectName 'fixture-client' -HostID '42deadbeefdeadbeefdeadbeefdead01'
    [IO.File]::WriteAllText((Join-Path $script:Work 'client.crt'), $trusted.CertificatePem)
    [IO.File]::WriteAllText((Join-Path $script:Work 'client.key'), $trusted.PrivateKeyPem)
    $agentSeed = Get-YurunaConfigServiceSeedMaterial -VMName 'fixture-agent' -DownloadAgent
    [IO.File]::WriteAllBytes((Join-Path $script:Work 'agent.crt'), [Convert]::FromBase64String($agentSeed.ClientCertBase64))
    [IO.File]::WriteAllBytes((Join-Path $script:Work 'agent.key'), [Convert]::FromBase64String($agentSeed.ClientKeyBase64))
    $namedLikeRole = New-YurunaConfigClientCertificate -SubjectName 'download-agent.config-client.yuruna.invalid'
    [IO.File]::WriteAllText((Join-Path $script:Work 'role-name.crt'), $namedLikeRole.CertificatePem)
    [IO.File]::WriteAllText((Join-Path $script:Work 'role-name.key'), $namedLikeRole.PrivateKeyPem)
    $env:YURUNA_RUNTIME_DIR = Join-Path $script:Work 'foreign'
    $null = [IO.Directory]::CreateDirectory($env:YURUNA_RUNTIME_DIR)
    $foreign = New-YurunaConfigClientCertificate -SubjectName 'foreign-client' -HostID '42deadbeefdeadbeefdeadbeefdead02'
    [IO.File]::WriteAllText((Join-Path $script:Work 'foreign.crt'), $foreign.CertificatePem)
    [IO.File]::WriteAllText((Join-Path $script:Work 'foreign.key'), $foreign.PrivateKeyPem)
    $env:YURUNA_RUNTIME_DIR = $script:TrustedRuntime

    # The native TLS callback and transport run without a PowerShell delegate,
    # matching the service's handshake thread behavior on every platform.
    if (-not ('Yuruna.Test.ConfigTlsProbe' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography.X509Certificates;
using System.Text;
namespace Yuruna.Test {
    public static class ConfigTlsProbe {
        public static string Exchange(int port, string caPath, string certPath, string keyPath) {
            return Exchange(port, caPath, certPath, keyPath, "/healthz");
        }
        public static string Exchange(int port, string caPath, string certPath, string keyPath, string path) {
            using var tcp = new TcpClient();
            if (!tcp.ConnectAsync("127.0.0.1", port).Wait(5000)) throw new TimeoutException("connect");
            tcp.ReceiveTimeout = 5000;
            tcp.SendTimeout = 5000;
            using var tls = new SslStream(tcp.GetStream(), false);
            tls.ReadTimeout = 5000;
            tls.WriteTimeout = 5000;
            using var ca = X509Certificate2.CreateFromPem(File.ReadAllText(caPath));
            var chain = new X509ChainPolicy { TrustMode = X509ChainTrustMode.CustomRootTrust,
                RevocationMode = X509RevocationMode.NoCheck };
            chain.CustomTrustStore.Add(ca);
            var options = new SslClientAuthenticationOptions { TargetHost = "yuruna-host-config",
                EnabledSslProtocols = SslProtocols.Tls12, CertificateChainPolicy = chain };
            using var pem = String.IsNullOrEmpty(certPath) ? null : X509Certificate2.CreateFromPemFile(certPath, keyPath);
            // Schannel cannot authenticate with the ephemeral key a PEM load yields; a PKCS#12 round trip persists it.
#pragma warning disable SYSLIB0057
            using var client = pem == null ? null : new X509Certificate2(pem.Export(X509ContentType.Pfx));
#pragma warning restore SYSLIB0057
            if (client != null) options.ClientCertificates = new X509CertificateCollection { client };
            if (!tls.AuthenticateAsClientAsync(options).Wait(5000)) throw new TimeoutException("TLS handshake");
            var request = Encoding.ASCII.GetBytes("GET " + path + " HTTP/1.1\r\nHost: yuruna-host-config\r\nConnection: close\r\n\r\n");
            tls.Write(request, 0, request.Length);
            tls.Flush();
            using var reader = new StreamReader(tls, Encoding.UTF8);
            return reader.ReadToEnd();
        }
    }
}
'@
    }
    if (-not ('Yuruna.Test.ServeChild' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
namespace Yuruna.Test {
    // A serve loop child whose output is read as it arrives, so its own
    // "listening" line marks it ready and its exit code and output explain a
    // child that never got there.
    public sealed class ServeChild {
        static readonly Regex Listening = new Regex(@"configuration service listening \(mTLS\) on \S+:(\d+)");
        readonly object gate = new object();
        readonly StringBuilder output = new StringBuilder();
        readonly StringBuilder errors = new StringBuilder();
        int port = -1;
        public Process Process { get; }
        public ServeChild(ProcessStartInfo startInfo) {
            startInfo.UseShellExecute = false;
            startInfo.RedirectStandardOutput = true;
            startInfo.RedirectStandardError = true;
            Process = new Process { StartInfo = startInfo };
            Process.OutputDataReceived += (sender, e) => {
                if (e.Data == null) return;
                lock (gate) {
                    output.AppendLine(e.Data);
                    var match = Listening.Match(e.Data);
                    if (match.Success && port < 0) port = int.Parse(match.Groups[1].Value);
                    Monitor.PulseAll(gate);
                }
            };
            Process.ErrorDataReceived += (sender, e) => {
                if (e.Data == null) return;
                lock (gate) { errors.AppendLine(e.Data); }
            };
            Process.Start();
            Process.BeginOutputReadLine();
            Process.BeginErrorReadLine();
        }
        // The port the child says it listens on, or -1 when it exited or the
        // timeout passed first.
        public int WaitForListening(int timeoutMilliseconds) {
            var clock = Stopwatch.StartNew();
            lock (gate) {
                while (port < 0 && !Process.HasExited && clock.ElapsedMilliseconds < timeoutMilliseconds) {
                    Monitor.Wait(gate, 100);
                }
                return port;
            }
        }
        public string Describe() {
            // Only the parameterless wait drains the asynchronous readers, so
            // the last lines of an exited child are in the report.
            if (Process.HasExited) Process.WaitForExit();
            var state = Process.HasExited ? "exited " + Process.ExitCode : "still running";
            lock (gate) { return state + "; stdout: " + output.ToString().Trim() + "; stderr: " + errors.ToString().Trim(); }
        }
    }
}
'@
    }

    # A port from Get-YurunaTestFreePort is free only when it is read: a serve
    # loop child binds it seconds later, and in a parallel run another process
    # can take it first. A connect would then reach that process, so the child
    # counts as ready only once it reports its own listener, and a child that
    # exits before listening is started again on a fresh port. NewStartInfo
    # returns @{ StartInfo = <ProcessStartInfo> } and anything else its caller
    # needs back, as Start.
    function Start-ServeChild {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Test fixture: starts a disposable serve loop on a free loopback port, stopped by the suite.')]
        param([Parameter(Mandatory)][scriptblock]$NewStartInfo, [int]$Attempts = 3)
        $failures = [Collections.Generic.List[string]]::new()
        for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
            $start = & $NewStartInfo
            $child = [Yuruna.Test.ServeChild]::new($start.StartInfo)
            $port = $child.WaitForListening(20000)
            if ($port -gt 0) { return [pscustomobject]@{ Process = $child.Process; Port = $port; Start = $start } }
            $exited = $child.Process.HasExited
            $failures.Add("attempt ${attempt}: $($child.Describe())")
            if (-not $exited) { $child.Process.Kill(); $null = $child.Process.WaitForExit(10000) }
            $child.Process.Dispose()
            # Only a child that ended before listening can have lost its port.
            if (-not $exited) { break }
        }
        throw "the serve loop never reported its listener: $($failures -join ' | ')"
    }

    $repo = Get-YurunaTestRepoRoot -SuiteDirectory $here
    $ast = Get-YurunaTestFileAst -Path (Join-Path $repo 'operate/service/Start-ConfigurationService.ps1')
    $definitions = foreach ($name in @('Read-YurunaHttpRequest', 'Write-YurunaHttpResponse', 'Invoke-YurunaConfigServeLoop')) {
        $definition = $ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
        }, $true) | Select-Object -First 1
        Assert-NotNull $definition "$name must exist"
        $definition.Extent.Text
    }
    # Restrict only the fixture's bind address; the entire authentication and
    # HTTP request path remain the service function's own code.
    $functions = ($definitions -join "`n") -replace '\[System.Net.IPAddress\]::Any', '[System.Net.IPAddress]::Loopback'
    $script:ServeFunctions = $functions
    $childPath = Join-Path $script:Work 'server.ps1'
    $childText = @'
param([string]$ModulePath, [int]$ListenPort, [string]$FixtureRoot)
$ErrorActionPreference = 'Stop'
Import-Module $ModulePath -Force -DisableNameChecking
'@ + "`n" + $functions + "`nInvoke-YurunaConfigServeLoop -ListenPort `$ListenPort -ConfigPath (Join-Path `$FixtureRoot 'unused.yml')`n"
    [IO.File]::WriteAllText($childPath, $childText)
    $started = Start-ServeChild -NewStartInfo {
        $psi = [Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
        foreach ($arg in @('-NoProfile', '-NonInteractive', '-File', $childPath, '-ModulePath', $script:CAModule,
                '-ListenPort', [string](Get-YurunaTestFreePort), '-FixtureRoot', $script:Work)) { $psi.ArgumentList.Add($arg) }
        $psi.Environment['YURUNA_RUNTIME_DIR'] = $script:TrustedRuntime
        @{ StartInfo = $psi }
    }
    $script:Server = $started.Process
    $script:Port = $started.Port
}

AfterAll {
    if ($script:Server) {
        try {
            if (-not $script:Server.HasExited) { $script:Server.Kill(); $null = $script:Server.WaitForExit(10000) }
        } finally { $script:Server.Dispose() }
    }
    Restore-YurunaTestEnvironment -Saved $script:SavedRuntime
    Remove-YurunaTestTempDir $script:Work
}

Describe 'configuration service validates its private host CA during the TLS handshake' {
    It 'serves a guest certificate signed by this host without system trust installation' {
        $response = [Yuruna.Test.ConfigTlsProbe]::Exchange($script:Port, $script:CAPath,
            (Join-Path $script:Work 'client.crt'), (Join-Path $script:Work 'client.key'))
        Assert-Match '^HTTP/1.1 200 OK' $response
        Assert-Match '\r\n\r\nok$' $response
    }

    It 'refuses certificates from a foreign host CA' {
        $response = ''
        try {
            $response = [Yuruna.Test.ConfigTlsProbe]::Exchange($script:Port, $script:CAPath,
                (Join-Path $script:Work 'foreign.crt'), (Join-Path $script:Work 'foreign.key'))
        } catch { $response = '' }
        Assert-False ($response -match '200 OK') 'an unrelated CA cannot authorize a guest'
    }

    It 'refuses clients that present no certificate' {
        $response = ''
        try { $response = [Yuruna.Test.ConfigTlsProbe]::Exchange($script:Port, $script:CAPath, '', '') }
        catch { $response = '' }
        Assert-False ($response -match '200 OK') 'the TLS route requires an authenticated guest'
    }

    It 'continues serving legitimate guests after rejected handshakes' {
        Assert-False $script:Server.HasExited
        $response = [Yuruna.Test.ConfigTlsProbe]::Exchange($script:Port, $script:CAPath,
            (Join-Path $script:Work 'client.crt'), (Join-Path $script:Work 'client.key'))
        Assert-Match '^HTTP/1.1 200 OK' $response
    }
}

Describe 'the configuration service launcher recognizes only a service a newly seeded guest accepts' {
    # A service left running from a removed runtime tree keeps the port with
    # that tree's CA; the launcher must not take it for the service it starts.
    BeforeEach { $script:SavedEachRuntime = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR' }
    AfterEach { Restore-YurunaTestEnvironment -Saved $script:SavedEachRuntime }

    It 'recognizes the service that serves a leaf from the current CA' {
        Assert-True (Test-YurunaConfigServiceIdentity -Port $script:Port) 'the running service was minted from this runtime tree'
    }

    It 'does not recognize a service whose CA a guest seeded now would not trust' {
        # The foreign tree has a CA of its own, as a replaced runtime tree does.
        $env:YURUNA_RUNTIME_DIR = Join-Path $script:Work 'foreign'
        Assert-False (Test-YurunaConfigServiceIdentity -Port $script:Port) 'a listener of another CA must not count as up'
        Assert-False $script:Server.HasExited 'the probe must not disturb the service it checks'
    }

    It 'answers false for a closed port and for a runtime tree that has no CA, minting none' {
        Assert-False (Test-YurunaConfigServiceIdentity -Port (Get-YurunaTestFreePort) -TimeoutMs 1000) 'nothing listens there'
        $env:YURUNA_RUNTIME_DIR = Join-Path $script:Work 'no-ca'
        $null = [IO.Directory]::CreateDirectory($env:YURUNA_RUNTIME_DIR)
        Assert-False (Test-YurunaConfigServiceIdentity -Port $script:Port) 'no CA, no proof'
        Assert-False (Test-Path -LiteralPath (Join-Path $env:YURUNA_RUNTIME_DIR 'host-config-ca/ca.pfx')) 'a probe must not mint a CA'
    }
}

Describe 'the configuration service launcher takes over from a service left by a removed runtime tree' {
    # The launcher's own regions run here against real serve loops: the one the
    # suite started (minted from the trusted tree) and an earlier service of the
    # same tree that no PID file records. The launcher's current tree is the
    # foreign one, as after the runtime tree was removed and minted again. The
    # firewall and launch regions are not run, so no host rule is touched.
    BeforeAll {
        Import-Module (Join-Path $here 'Test.PortOwner.psm1') -Force -DisableNameChecking
        Import-Module (Join-Path $here 'Test.YurunaDirectory.psm1') -Force -DisableNameChecking
        $launcherText = Get-Content -Raw -LiteralPath (Join-Path (Get-YurunaTestRepoRoot -SuiteDirectory $here) 'operate/service/Start-ConfigurationService.ps1')
        $script:LauncherRegion = {
            param([string]$From, [string]$To)
            $start = $launcherText.IndexOf($From, [StringComparison]::Ordinal)
            $end = if ($To) { $launcherText.IndexOf($To, $start, [StringComparison]::Ordinal) } else { $launcherText.Length }
            if ($start -lt 0 -or $end -le $start) { throw "the launcher no longer has the region '$From'" }
            $launcherText.Substring($start, $end - $start)
        }.GetNewClosure()
        $script:OrphanPath = Join-Path $script:Work 'old-tree/operate/service/Start-ConfigurationService.ps1'
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $script:OrphanPath))
        [IO.File]::WriteAllText($script:OrphanPath, @'
param([switch]$Serve, [string]$ModulePath, [int]$ListenPort, [string]$FixtureRoot)
$null = $Serve
$ErrorActionPreference = 'Stop'
Import-Module $ModulePath -Force -DisableNameChecking
'@ + "`n" + $script:ServeFunctions + "`nInvoke-YurunaConfigServeLoop -ListenPort `$ListenPort -ConfigPath (Join-Path `$FixtureRoot 'unused.yml')`n")
        # A serve loop of the old tree, with the trusted tree's CA, as a real
        # launch starts it.
        function Start-FixtureService {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test fixture: starts a disposable serve loop on a free loopback port, stopped by the suite.')]
            param()
            $started = Start-ServeChild -NewStartInfo {
                $psi = [Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
                foreach ($arg in @('-NoProfile', '-NonInteractive', '-File', $script:OrphanPath, '-Serve', '-ModulePath', $script:CAModule,
                        '-ListenPort', [string](Get-YurunaTestFreePort), '-FixtureRoot', $script:Work)) { $psi.ArgumentList.Add($arg) }
                $psi.Environment['YURUNA_RUNTIME_DIR'] = $script:TrustedRuntime
                @{ StartInfo = $psi }
            }
            $script:FixtureServices.Add($started.Process)
            return $started
        }
        $script:FixtureServices = [Collections.Generic.List[Diagnostics.Process]]::new()
        $orphan = Start-FixtureService
        $script:Orphan = $orphan.Process
        $script:OrphanPort = $orphan.Port
        $script:CurrentRuntime = Join-Path $script:Work 'foreign'
    }
    AfterAll {
        foreach ($service in $script:FixtureServices) {
            try { if (-not $service.HasExited) { $service.Kill(); $null = $service.WaitForExit(10000) } }
            finally { $service.Dispose() }
        }
    }
    BeforeEach { $script:SavedEachRuntime = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR' }
    AfterEach { Restore-YurunaTestEnvironment -Saved $script:SavedEachRuntime }

    It 'leaves the configuration service of another checkout running, and names it' -Skip:(-not $IsWindows -and -not (Get-Command lsof -ErrorAction SilentlyContinue)) {
        # Each tree has its own CA, and its service serves its own guests.
        $env:YURUNA_RUNTIME_DIR = $script:CurrentRuntime
        $RuntimeDir = $script:CurrentRuntime
        $PidFile = Join-Path $RuntimeDir 'config-server.pid'
        $Port = $script:OrphanPort
        $Restart = $false
        $script:Health = $null
        function Write-YurunaConfigHealth { param([bool]$Up, [int]$HealthPort) $script:Health = $Up; $null = $HealthPort }
        $null = $RuntimeDir, $PidFile, $Port, $Restart # Read by the launcher region.
        $other = Join-Path $script:Work 'other-tree/operate/service/Start-ConfigurationService.ps1'
        $region = (& $script:LauncherRegion '# --- REGION: Check for an existing server' '# --- REGION: Mint the CA and the server leaf').Replace('$PSCommandPath', "'$other'")
        $output = @(& ([scriptblock]::Create($region)) 3>&1 | ForEach-Object { "$_" })
        Start-Sleep -Milliseconds 500
        $script:Orphan.HasExited | Should -BeFalse -Because 'a service of another tree is not this tree''s orphan'
        $output -join "`n" | Should -Match "PID $($script:Orphan.Id), Start-ConfigurationService\.ps1 -Serve from another checkout or worktree: .*old-tree"
        $script:Health | Should -BeFalse
    }

    It 'stops the earlier service that holds the port, so the new one can bind it' -Skip:(-not $IsWindows -and -not (Get-Command lsof -ErrorAction SilentlyContinue)) {
        $env:YURUNA_RUNTIME_DIR = $script:CurrentRuntime
        $RuntimeDir = $script:CurrentRuntime
        $PidFile = Join-Path $RuntimeDir 'config-server.pid'
        $Port = $script:OrphanPort
        $Restart = $false
        $script:Health = $null
        function Write-YurunaConfigHealth { param([bool]$Up, [int]$HealthPort) $script:Health = $Up; $null = $HealthPort }
        $null = $RuntimeDir, $PidFile, $Port, $Restart # Read by the launcher region.
        # The launcher's own path is the one the earlier service runs from.
        $region = (& $script:LauncherRegion '# --- REGION: Check for an existing server' '# --- REGION: Mint the CA and the server leaf').Replace('$PSCommandPath', "'$($script:OrphanPath)'")
        $output = @(& ([scriptblock]::Create($region)) 3>&1 | ForEach-Object { "$_" })
        $script:Orphan.WaitForExit(10000) | Should -BeTrue -Because "the earlier service holds the port with a CA no new guest trusts: $output"
        (Resolve-YurunaConfigPortHolder -Port $script:OrphanPort -ScriptPath $script:OrphanPath -Confirm:$false).Status | Should -Be 'Free'
        $script:Health | Should -BeNullOrEmpty -Because 'the launch continues instead of reporting the service down'
        $output -join "`n" | Should -Match "Stopped a configuration service that no PID file recorded on :$($script:OrphanPort) \(PID $($script:Orphan.Id)\)" -Because 'a stale service of this tree is the fault behind a guest without its share'
    }

    It 'keeps the recorded service while it passes the guests'' handshake' {
        $env:YURUNA_RUNTIME_DIR = $script:TrustedRuntime
        $RuntimeDir = Join-Path $script:Work 'recorded-keep'
        $null = [IO.Directory]::CreateDirectory($RuntimeDir)
        $PidFile = Join-Path $RuntimeDir 'config-server.pid'
        [IO.File]::WriteAllText($PidFile, [string]$script:Server.Id)
        $Port = $script:Port
        $Restart = $false
        $script:Health = $null
        function Write-YurunaConfigHealth { param([bool]$Up, [int]$HealthPort) $script:Health = $Up; $null = $HealthPort }
        $null = $RuntimeDir, $PidFile, $Port, $Restart # Read by the launcher region.
        $region = (& $script:LauncherRegion '# --- REGION: Check for an existing server' '# --- REGION: Mint the CA and the server leaf').Replace('$PSCommandPath', "'$($script:OrphanPath)'")
        $output = @(& ([scriptblock]::Create($region)) 3>&1 | ForEach-Object { "$_" })
        $script:Health | Should -BeTrue
        @($output) | Should -HaveCount 0 -Because "a healthy service is left alone, quietly: $output"
        $script:Server.HasExited | Should -BeFalse
    }

    It 'replaces the recorded service, with a warning, when it fails the guests'' handshake' -Skip:(-not $IsWindows -and -not (Get-Command lsof -ErrorAction SilentlyContinue)) {
        # Its CA is the trusted tree's, and the launcher's tree is now the foreign one.
        $staleService = Start-FixtureService
        $stale = $staleService.Process
        $Port = $staleService.Port
        $env:YURUNA_RUNTIME_DIR = $script:CurrentRuntime
        $RuntimeDir = Join-Path $script:Work 'recorded-replace'
        $null = [IO.Directory]::CreateDirectory($RuntimeDir)
        $PidFile = Join-Path $RuntimeDir 'config-server.pid'
        [IO.File]::WriteAllText($PidFile, [string]$stale.Id)
        $Restart = $false
        $script:Health = $null
        function Write-YurunaConfigHealth { param([bool]$Up, [int]$HealthPort) $script:Health = $Up; $null = $HealthPort }
        $null = $RuntimeDir, $PidFile, $Port, $Restart # Read by the launcher region.
        $region = (& $script:LauncherRegion '# --- REGION: Check for an existing server' '# --- REGION: Mint the CA and the server leaf').Replace('$PSCommandPath', "'$($script:OrphanPath)'")
        $output = @(& ([scriptblock]::Create($region)) 3>&1 | ForEach-Object { "$_" })
        $stale.WaitForExit(10000) | Should -BeTrue -Because "a recorded service no new guest can verify is replaced: $output"
        $output -join "`n" | Should -Match "The configuration service \(pid $($stale.Id)\) on :$Port does not pass the guests' handshake"
        Test-Path -LiteralPath $PidFile | Should -BeFalse
        $script:Health | Should -BeNullOrEmpty -Because 'the launch continues'
    }

    It 'stops waiting, and says so, when the launched service exits before it serves' {
        $env:YURUNA_RUNTIME_DIR = $script:CurrentRuntime
        $RuntimeDir = $script:CurrentRuntime
        $Port = Get-YurunaTestFreePort
        $launchFailedEarly = $false
        $proc = [Diagnostics.Process]::Start([Environment]::ProcessPath, '-NoProfile -NonInteractive -Command exit 3')
        $null = $proc.WaitForExit(30000)
        $bgPidInt = $proc.Id
        $script:Health = $null
        function Write-YurunaConfigHealth { param([bool]$Up, [int]$HealthPort) $script:Health = $Up; $null = $HealthPort }
        function Show-YurunaConfigServerLog { param([string]$RuntimeDir) $null = $RuntimeDir }
        $null = $RuntimeDir, $Port, $launchFailedEarly, $bgPidInt # Read by the launcher region.
        $region = (& $script:LauncherRegion '# --- REGION: Verify server started' '').Replace('$script:ConfigServiceReadyTimeoutSeconds', '20')
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $output = @(& ([scriptblock]::Create($region)) 3>&1 | ForEach-Object { "$_" })
        $clock.Elapsed.TotalSeconds | Should -BeLessThan 10 -Because 'a dead child is not waited for to the 30 s deadline'
        $output -join "`n" | Should -Match "configuration service process exited before it served on :$Port"
        $script:Health | Should -BeFalse
        $proc.Dispose()
    }


    It 'does not report the service up while the port answers with another CA' {
        $env:YURUNA_RUNTIME_DIR = $script:CurrentRuntime
        $RuntimeDir = $script:CurrentRuntime
        $Port = $script:Port
        $launchFailedEarly = $false
        # The suite's serve loop stands in for the launched child: it is alive,
        # and it answers on the port with the trusted tree's CA.
        $bgPidInt = $script:Server.Id
        $proc = $script:Server
        $script:Health = $null
        function Write-YurunaConfigHealth { param([bool]$Up, [int]$HealthPort) $script:Health = $Up; $null = $HealthPort }
        function Show-YurunaConfigServerLog { param([string]$RuntimeDir) $null = $RuntimeDir }
        $null = $RuntimeDir, $Port, $launchFailedEarly, $bgPidInt, $proc # Read by the launcher region.
        $region = (& $script:LauncherRegion '# --- REGION: Verify server started' '').Replace('$script:ConfigServiceReadyTimeoutSeconds', '2')
        $output = @(& ([scriptblock]::Create($region)) 3>&1 | ForEach-Object { "$_" })
        $output -join "`n" | Should -Not -Match 'configuration service up' -Because 'a guest seeded from the current CA could not fetch from it'
        $script:Health | Should -BeFalse
        Assert-False $script:Server.HasExited 'the readiness check must not disturb the listener it probes'
    }
}


Describe 'configuration service entry point uses the inherited configuration' {
    BeforeAll {
        $script:EntryRoot = Join-Path $script:Work 'entrypoint'
        $repo = Get-YurunaTestRepoRoot -SuiteDirectory $PSScriptRoot
        Import-Module (Join-Path $repo 'framework/automation/Yuruna.Configuration.psm1') -DisableNameChecking
        foreach ($relative in @('framework/automation', 'framework/runner/modules', 'operate/service', 'framework/runner/extension/authentication',
                'data/extension/authentication', 'config/template', 'config/current', 'vault/current',
                'framework/localization/generated/powershell', 'framework/localization/manifests')) {
            $null = [IO.Directory]::CreateDirectory((Join-Path $script:EntryRoot $relative))
        }
        foreach ($module in @('Test.Prelude', 'Test.YurunaDirectory', 'Test.ConfigurationServiceCA', 'Test.PoolStorage',
                'Test.Config', 'Test.Extension', 'Test.Hash', 'Test.HostIdentitySeed', 'Test.Catalog', 'Test.Locale')) {
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot "$module.psm1") -Destination (Join-Path $script:EntryRoot 'framework/runner/modules')
        }
        Get-ChildItem -LiteralPath (Join-Path $repo 'framework/automation') -Filter '*.psm1' |
            Copy-Item -Destination (Join-Path $script:EntryRoot 'framework/automation')
        Get-ChildItem -LiteralPath (Join-Path $repo 'framework/localization/generated/powershell') -Filter 'en-US.*.psd1' |
            Copy-Item -Destination (Join-Path $script:EntryRoot 'framework/localization/generated/powershell')
        Copy-Item -LiteralPath (Join-Path $repo 'framework/localization/locale-manifest.json') -Destination (Join-Path $script:EntryRoot 'framework/localization')
        Copy-Item -LiteralPath (Join-Path $repo 'framework/localization/manifests/catalog-set.json') -Destination (Join-Path $script:EntryRoot 'framework/localization/manifests')
        Copy-Item -LiteralPath (Join-Path $repo 'operate/service/Start-ConfigurationService.ps1') -Destination (Join-Path $script:EntryRoot 'operate/service')
        Copy-Item -LiteralPath (Join-Path $repo 'framework/runner/extension/authentication/default.psm1') -Destination (Join-Path $script:EntryRoot 'framework/runner/extension/authentication')
        Copy-Item -LiteralPath (Get-YurunaConfigPath -ID 'extension:authentication' -Template -RepoRoot $repo) -Destination (Join-Path $script:EntryRoot 'config/template')
        [IO.File]::WriteAllText((Get-YurunaConfigPath -ID users -Template -RepoRoot $script:EntryRoot), "users: {}
")
        [IO.File]::WriteAllText((Get-YurunaConfigPath -ID users -RepoRoot $script:EntryRoot), "users: {}
")
        $imagesIdentity = [Text.Encoding]::UTF8.GetBytes("127.0.0.1`nfixture-default")
        $imagesKey = 'smb.images.' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($imagesIdentity)).ToLowerInvariant()
        [IO.File]::WriteAllText((Get-YurunaConfigPath -ID vault -RepoRoot $script:EntryRoot), @"
users:
  fixture-default:
    password: fixture-value
  fixture-selected:
    password: fixture-value
  ${imagesKey}:
    password: scoped-fixture-value
"@)
    }

    It 'serves <ExpectedUser> and scopes the images credential when <Case>' -ForEach @(
        @{ Case='the inherited file selects the port'; Inherit=$true; ExplicitPort=$false; ExpectedUser='fixture-selected' },
        @{ Case='an explicit port accompanies the inherited file'; Inherit=$true; ExplicitPort=$true; ExpectedUser='fixture-selected' },
        @{ Case='no inherited configuration is set'; Inherit=$false; ExplicitPort=$false; ExpectedUser='fixture-default' }
    ) {
        $defaultPath = Get-YurunaConfigPath -ID test-config -Default -RepoRoot $script:EntryRoot
        $selectedPath = Join-Path $script:Work 'selected.config.yml'
        $started = Start-ServeChild -NewStartInfo {
            $defaultPort = Get-YurunaTestFreePort
            $selectedPort = Get-YurunaTestFreePort
            while ($selectedPort -eq $defaultPort) { $selectedPort = Get-YurunaTestFreePort }
            foreach ($setting in @(
                    @{ Path=$defaultPath; User='fixture-default'; Port=$defaultPort },
                    @{ Path=$selectedPath; User='fixture-selected'; Port=$selectedPort })) {
                [IO.File]::WriteAllText($setting.Path, ("language: en-US
networkStorage:
" +
                    "  poolStorageNetworkPath: //127.0.0.1/fixture
  poolStorageSmbAccount: $($setting.User)
" +
                    "  poolStorageMountPoint: /tmp/fixture-pool
  imageStorageNetworkPath: //127.0.0.1/images-fixture/yuruna.images
  imageStorageSmbAccount: fixture-default
  imageStorageMountPoint: /tmp/fixture-images
configurationService:
  port: $($setting.Port)
"))
            }
            $expectedPort = if ($Inherit) { $selectedPort } else { $defaultPort }
            $psi = [Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
            foreach ($arg in @('-NoProfile', '-NonInteractive', '-File',
                    (Join-Path $script:EntryRoot 'operate/service/Start-ConfigurationService.ps1'), '-Serve')) { $psi.ArgumentList.Add($arg) }
            if ($ExplicitPort) { $psi.ArgumentList.Add('-Port'); $psi.ArgumentList.Add([string]$expectedPort) }
            $psi.Environment['YURUNA_RUNTIME_DIR'] = $script:TrustedRuntime
            $psi.Environment['YURUNA_ROOT'] = $script:EntryRoot
            if ($Inherit) { $psi.Environment['YURUNA_CONFIG_PATH'] = $selectedPath }
            else { [void]$psi.Environment.Remove('YURUNA_CONFIG_PATH') }
            @{ StartInfo = $psi; ExpectedPort = $expectedPort }
        }
        $server = $started.Process
        try {
            # The service names the port it bound, so a listener on the other
            # configured port cannot pass for it.
            $started.Port | Should -Be $started.Start.ExpectedPort
            $response = [Yuruna.Test.ConfigTlsProbe]::Exchange($started.Port, $script:CAPath,
                (Join-Path $script:Work 'client.crt'), (Join-Path $script:Work 'client.key'), '/v1/nas/pool')
            $response | Should -Match '^HTTP/1.1 200 OK'
            $payload = ($response -split "`r`n`r`n", 2)[1] | ConvertFrom-Json
            $payload.username | Should -BeExactly $ExpectedUser
            foreach ($unscoped in 'client', 'role-name') {
                $refused = [Yuruna.Test.ConfigTlsProbe]::Exchange($started.Port, $script:CAPath,
                    (Join-Path $script:Work "$unscoped.crt"), (Join-Path $script:Work "$unscoped.key"), '/v1/nas/images')
                $refused | Should -Match '^HTTP/1.1 403 Forbidden'
                $refused | Should -Not -Match 'fixture-value'
            }
            $imagesResponse = [Yuruna.Test.ConfigTlsProbe]::Exchange($started.Port, $script:CAPath,
                (Join-Path $script:Work 'agent.crt'), (Join-Path $script:Work 'agent.key'), '/v1/nas/images')
            $imagesResponse | Should -Match '^HTTP/1.1 200 OK'
            $imagesPayload = ($imagesResponse -split "`r`n`r`n", 2)[1] | ConvertFrom-Json
            $imagesPayload.networkPath | Should -BeExactly '//127.0.0.1/images-fixture/yuruna.images'
            $imagesPayload.username | Should -BeExactly 'fixture-default'
            $imagesPayload.password | Should -BeExactly 'scoped-fixture-value'
        } finally {
            if (-not $server.HasExited) { $server.Kill(); $null = $server.WaitForExit(10000) }
            $server.Dispose()
        }
    }
}
