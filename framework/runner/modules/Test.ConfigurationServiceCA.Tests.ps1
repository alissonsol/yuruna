<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42845e56-1775-4a56-8dcc-254ef57bcd50
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test host config ca mtls pester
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
    Pester coverage for Test.ConfigurationServiceCA.psm1: the per-host configuration service CA mints a
    CA + server leaf + per-VM client leaf, and validates a client cert only when
    it chains to this host's CA.
.DESCRIPTION
    Throw-based assertions so the file runs under Pester 5+. Uses an isolated $env:YURUNA_RUNTIME_DIR so the test mints into a
    throwaway directory. Run: Invoke-Pester -Path framework/runner/modules/Test.ConfigurationServiceCA.Tests.ps1
#>

BeforeAll {
Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking
$here = Split-Path -Parent $PSCommandPath

# --- REGION: https://yuruna.link/42d38664-000a
# The runtime dir is named from $PID and held in an UNQUALIFIED file-scope
# variable. Both are load-bearing -- see the doc before changing either.
$CATestRuntime = Join-Path ([System.IO.Path]::GetTempPath()) "yrn-configca-$PID"
$script:PreviousRuntimeDir = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
$env:YURUNA_RUNTIME_DIR = $CATestRuntime
Remove-Item -LiteralPath $CATestRuntime -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $CATestRuntime | Out-Null
Import-Module (Join-Path $here 'Test.ConfigurationServiceCA.psm1') -Force -DisableNameChecking


}

Describe 'Test.ConfigurationServiceCA' {
    # Cleanup belongs in AfterAll, not at the end of the file: file-level code runs
    # during discovery, BEFORE any It, so a trailing Remove-Item would delete the
    # directory the tests are about to mint into rather than clean up after them.
    # The path is re-read from the process-global env var (which the file body
    # pointed at the throwaway dir) because a run-phase block cannot rely on seeing
    # the file's own variables; the name check keeps this off a real runtime dir.
    AfterAll {
        $dir = $env:YURUNA_RUNTIME_DIR
        Restore-YurunaTestEnvironment -Saved $script:PreviousRuntimeDir
        if ($dir -and (Split-Path -Leaf $dir) -like 'yrn-configca-*') {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'recovers a public certificate from the existing CA when the PEM file is missing' {
        $ca = Initialize-ConfigurationServiceCA -Confirm:$false
        $public = $null
        $pemPath = Join-Path (Get-ConfigurationServiceCADirectory) 'ca.crt'
        $savedPem = [IO.File]::ReadAllBytes($pemPath)
        try {
            Remove-Item -LiteralPath $pemPath -Force
            $public = Get-ConfigurationServiceCAPublicCertificate
            $public.Thumbprint | Should -Be $ca.Thumbprint
            $public.HasPrivateKey | Should -BeFalse
        } finally {
            [IO.File]::WriteAllBytes($pemPath, $savedPem)
            if ($public) { $public.Dispose() }
            $ca.Dispose()
        }
    }

    It 'mints a CA with a private key and the CA basic constraint, and persists it idempotently' {
        $ca = Initialize-ConfigurationServiceCA -Confirm:$false
        Assert-True ($ca.HasPrivateKey) 'CA must carry its signing key'
        $bc = $ca.Extensions | Where-Object { $_ -is [System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension] } | Select-Object -First 1
        Assert-True ($bc -and $bc.CertificateAuthority) 'CA must assert the certificate-authority basic constraint'
        Assert-True (Test-Path -LiteralPath (Join-Path $CATestRuntime 'host-config-ca/ca.pfx')) 'ca.pfx persisted'
        Assert-True (Test-Path -LiteralPath (Join-Path $CATestRuntime 'host-config-ca/ca.crt')) 'ca.crt persisted'
        $ca2 = Initialize-ConfigurationServiceCA -Confirm:$false
        Assert-True ($ca2.Thumbprint -eq $ca.Thumbprint) 'second call returns the same persisted CA (idempotent)'
    }

    It 'mints a server leaf with a private key, serverAuth EKU, and the stable SAN' {
        $srv = New-YurunaConfigServerCertificate -Confirm:$false
        Assert-True ($srv.HasPrivateKey) 'server leaf must carry its key for SslStream'
        $eku = $srv.Extensions | Where-Object { $_ -is [System.Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension] } | Select-Object -First 1
        $hasServerAuth = @($eku.EnhancedKeyUsages.Value) -contains '1.3.6.1.5.5.7.3.1'
        Assert-True $hasServerAuth 'server leaf must declare serverAuth EKU'

        # Read the SAN extension itself rather than X509Certificate2.DnsNameList.
        # DnsNameList returns an EMPTY collection on .NET 10 even for a correctly
        # formed SAN (reproducible with a plain SubjectAlternativeNameBuilder cert
        # carrying a single AddDnsName), so an assertion built on it can never pass
        # on the runtime pwsh 7.6 ships. The extension is the authoritative source
        # and is what a TLS peer actually reads.
        $sanRaw = $srv.Extensions | Where-Object { $_.Oid.Value -eq '2.5.29.17' } | Select-Object -First 1
        Assert-True ($null -ne $sanRaw) 'server leaf must carry a SAN extension'
        $sanExt = [System.Security.Cryptography.X509Certificates.X509SubjectAlternativeNameExtension]::new($sanRaw.RawData, $sanRaw.Critical)
        Assert-True (@($sanExt.EnumerateDnsNames()) -contains 'yuruna-host-config') 'server leaf SAN must carry the stable hostname'
    }

    It 'mints a new server leaf when the CA it was issued by was replaced' {
        $before = New-YurunaConfigServerCertificate -Confirm:$false
        $dir = Get-ConfigurationServiceCADirectory
        # Every CA carries the same subject, so a leaf of the old one would
        # still look current by its dates and names alone.
        foreach ($name in @('ca.pfx', 'ca.crt')) { Remove-Item -LiteralPath (Join-Path $dir $name) -Force }
        $ca = Initialize-ConfigurationServiceCA -Confirm:$false
        $after = New-YurunaConfigServerCertificate -Confirm:$false
        $caPublic = Get-ConfigurationServiceCAPublicCertificate
        $again = New-YurunaConfigServerCertificate -Confirm:$false
        try {
            $after.Thumbprint | Should -Not -Be $before.Thumbprint
            Test-YurunaConfigClientCertificate -Certificate $after -CACertificate $caPublic | Should -BeTrue -Because 'a guest seeded now trusts only the current CA'
            $again.Thumbprint | Should -Be $after.Thumbprint -Because 'a leaf of the current CA is reused'
        } finally {
            foreach ($cert in @($before, $after, $again, $ca, $caPublic)) { $cert.Dispose() }
        }
    }

    It 'issues a per-VM client leaf that validates as chaining to this host CA' {
        $client = New-YurunaConfigClientCertificate -SubjectName 'yuruna-caching-proxy-service' -HostID '42deadbeefdeadbeefdeadbeefdead01'
        Assert-True ($client.CertificatePem -match 'BEGIN CERTIFICATE') 'client cert PEM emitted'
        Assert-True ($client.PrivateKeyPem -match 'BEGIN PRIVATE KEY') 'client key PEM emitted'
        Assert-True ($client.CaCertificatePem -match 'BEGIN CERTIFICATE') 'CA PEM bundled for the guest trust store'
        $caPublic   = Get-ConfigurationServiceCAPublicCertificate
        # PowerShell can't bind a [string] to CreateFromPem's ReadOnlySpan<char>
        # overload, so reconstruct the cert from its DER bytes.
        $b64 = (($client.CertificatePem -split "`n") | Where-Object { $_ -and ($_ -notmatch 'CERTIFICATE') }) -join ''
        $clientCert = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new([Convert]::FromBase64String($b64))
        Assert-True (Test-YurunaConfigClientCertificate -Certificate $clientCert -CACertificate $caPublic) 'a client leaf signed by this CA must validate'
    }

    It 'creates the CA and server PFX owner-only from the start, with no chmod and no temporary file left' -Skip:$IsWindows {
        # A no-op chmod stands in for a host where the after-the-fact chmod is
        # missing or fails: the key must still never be readable by others.
        Mock chmod { } -ModuleName Test.ConfigurationServiceCA
        # Fresh files: an overwrite keeps the mode an earlier case left behind.
        foreach ($name in @('ca.pfx', 'server.pfx')) { Remove-Item -LiteralPath (Join-Path (Get-ConfigurationServiceCADirectory) $name) -Force -ErrorAction SilentlyContinue }
        $ca = Initialize-ConfigurationServiceCA -Force -Confirm:$false
        $srv = New-YurunaConfigServerCertificate -Force -Confirm:$false
        try {
            $dir = Get-ConfigurationServiceCADirectory
            foreach ($name in @('ca.pfx', 'server.pfx')) {
                $mode = [int][System.IO.File]::GetUnixFileMode((Join-Path $dir $name))
                ($mode -band 0x3F) | Should -Be 0 -Because "$name must carry no group or other permission bits"
            }
            @(Get-ChildItem -LiteralPath $dir -Force -Filter '*.tmp') | Should -HaveCount 0
            $ca.HasPrivateKey | Should -BeTrue
            $srv.HasPrivateKey | Should -BeTrue
        } finally {
            $ca.Dispose(); $srv.Dispose()
        }
    }

    It 'rejects a foreign (self-signed) certificate' {
        $caPublic = Get-ConfigurationServiceCAPublicCertificate
        $ec = [System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve]::CreateFromFriendlyName('nistP256'))
        try {
            $req = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=impostor', $ec, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
            $foreign = $req.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-1), [DateTimeOffset]::UtcNow.AddDays(1))
        } finally { $ec.Dispose() }
        Assert-True (-not (Test-YurunaConfigClientCertificate -Certificate $foreign -CACertificate $caPublic)) 'a cert not chaining to this host CA must be rejected'
        Assert-True (-not (Test-YurunaConfigClientCertificate -Certificate $null -CACertificate $caPublic)) 'a null cert (no client cert presented) must be rejected'
    }
}
