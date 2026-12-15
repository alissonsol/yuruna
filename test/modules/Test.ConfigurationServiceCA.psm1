<#PSScriptInfo
.VERSION 2026.12.14
.GUID 4233151b-e2c8-4ea3-ba1b-6cdcb3e630f4
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna host config ca mtls certificate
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

Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Common.psm1') -DisableNameChecking


# See https://yuruna.link/4213a0b3-0038

$script:ConfigCADirName  = 'host-config-ca'
$script:ConfigServerSan  = 'yuruna-host-config'
$script:ConfigDownloadAgentSan = 'download-agent.config-client.yuruna.invalid'
$script:ConfigCASubject  = 'CN=Yuruna Host Config CA'
$script:ConfigCAYears    = 10
$script:ConfigLeafYears  = 2
# EKU OIDs.
$script:OidServerAuth    = '1.3.6.1.5.5.7.3.1'
$script:OidClientAuth    = '1.3.6.1.5.5.7.3.2'

# See https://yuruna.link/4213a0b3-0039
$script:ConfigCAPfxLoadFlags = if ($IsMacOS) {
    [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::Exportable
} else {
    [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet
}

<#
.SYNOPSIS
    Resolve (and create) the per-host configuration service CA directory under the runtime tree.
.DESCRIPTION
    Prefers $env:YURUNA_RUNTIME_DIR (set by every entry point via
    Initialize-YurunaRuntimeDir), falling back to that function when available so
    a fresh import still resolves. Throws when no runtime directory can be found.
.OUTPUTS
    System.String -- the CA directory path.
#>
function Get-ConfigurationServiceCADirectory {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $runtimeDir = $env:YURUNA_RUNTIME_DIR
    if ([string]::IsNullOrWhiteSpace($runtimeDir) -and (Get-Command Initialize-YurunaRuntimeDir -ErrorAction SilentlyContinue)) {
        $runtimeDir = Initialize-YurunaRuntimeDir
    }
    if ([string]::IsNullOrWhiteSpace($runtimeDir)) {
        throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_1365372513779503' -Arguments @{ setting = 'YURUNA_RUNTIME_DIR' })
    }
    $dir = Join-Path $runtimeDir $script:ConfigCADirName
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    return $dir
}

<#
.SYNOPSIS
    Wrap DER bytes in a PEM block (LF newlines) for curl/OpenSSL on the guest.
.DESCRIPTION
    Hand-rolled rather than [PemEncoding]::Write / ExportCertificatePem so the
    module works on .NET 6 (PowerShell 7.2) as well as newer runtimes.
.OUTPUTS
    System.String -- the PEM-encoded block.
#>
function ConvertTo-YurunaPem {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Pure encoder: bytes in, PEM string out; mutates nothing.')]
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][byte[]]$Bytes
    )
    $b64 = [Convert]::ToBase64String($Bytes)
    $sb  = [System.Text.StringBuilder]::new()
    [void]$sb.Append("-----BEGIN $Label-----`n")
    for ($i = 0; $i -lt $b64.Length; $i += 64) {
        $len = [Math]::Min(64, $b64.Length - $i)
        [void]$sb.Append($b64.Substring($i, $len))
        [void]$sb.Append("`n")
    }
    [void]$sb.Append("-----END $Label-----`n")
    return $sb.ToString()
}

<#
.SYNOPSIS
    Write signing material so it is never readable by another account, then
    move it into place in one rename.
.DESCRIPTION
    The bytes go to a temporary file in the target directory that is created
    owner-only (mode 0600, or a protected ACL naming only the current account on
    Windows) before anything is written, and the rename replaces the target
    whole. Writing the file first and restricting it afterward leaves a window in
    which the key is readable under the umask, and a failure between the two
    steps (or a missing chmod) leaves it readable for good; an interrupted write
    would otherwise leave a truncated PFX the next start cannot load.
#>
function Write-YurunaConfigPrivateFile {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Private helper; its callers own ShouldProcess for the material they mint.')]
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][byte[]]$Bytes
    )
    $full = [System.IO.Path]::GetFullPath($Path)
    $dir = [System.IO.Path]::GetDirectoryName($full)
    $temp = [System.IO.Path]::Combine($dir, '.' + [System.IO.Path]::GetFileName($full) + '.' + [Guid]::NewGuid().ToString('N') + '.tmp')
    $options = [System.IO.FileStreamOptions]::new()
    $options.Mode = [System.IO.FileMode]::CreateNew
    $options.Access = [System.IO.FileAccess]::Write
    $options.Share = [System.IO.FileShare]::None
    if (-not $IsWindows) { $options.UnixCreateMode = [System.IO.UnixFileMode]'UserRead, UserWrite' }
    try {
        $stream = [System.IO.FileStream]::new($temp, $options)
        try {
            if ($IsWindows) {
                $acl = Get-Acl -LiteralPath $temp
                $acl.SetAccessRuleProtection($true, $false)
                foreach ($rule in @($acl.Access)) { [void]$acl.RemoveAccessRule($rule) }
                $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new(
                        [System.Security.Principal.WindowsIdentity]::GetCurrent().User, 'FullControl', 'Allow'))
                Set-Acl -LiteralPath $temp -AclObject $acl -ErrorAction Stop -WhatIf:$false -Confirm:$false
            } elseif (([int][System.IO.File]::GetUnixFileMode($temp) -band 0x3F) -ne 0) {
                # A file system that ignores the requested mode would otherwise
                # receive the key readable by others.
                throw [System.IO.IOException]::new("private file mode was not retained for $full")
            }
            $stream.Write($Bytes, 0, $Bytes.Length)
            $stream.Flush($true)
        } finally { $stream.Dispose() }
        [System.IO.File]::Move($temp, $full, $true)
    } finally {
        if ([System.IO.File]::Exists($temp)) { [System.IO.File]::Delete($temp) }
    }
}

# A 16-byte positive serial (high bit cleared so it is never read as negative).
function New-YurunaConfigSerial {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Pure value constructor (random serial bytes); mutates nothing.')]
    [CmdletBinding()]
    [OutputType([byte[]])]
    param()
    $serial = [Guid]::NewGuid().ToByteArray()
    $serial[0] = $serial[0] -band 0x7F
    return $serial
}

<#
.SYNOPSIS
    Ensure the per-host configuration service CA exists; mint it on first call. Returns the CA
    as an X509Certificate2 WITH its private key (usable to sign leaves).
.DESCRIPTION
    Persists ca.pfx (PKCS#12, the signing material) and ca.crt (PEM, the public
    cert baked into VM trust stores) under the runtime tree. Idempotent: an
    existing CA is loaded and returned untouched unless -Force re-mints it.
    Loaded with $script:ConfigCAPfxLoadFlags (EphemeralKeySet on Windows/Linux so
    per-VM signing leaves no host key-store residue; Exportable on macOS, which
    does not support EphemeralKeySet).
.OUTPUTS
    System.Security.Cryptography.X509Certificates.X509Certificate2
#>
function Initialize-ConfigurationServiceCA {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([System.Security.Cryptography.X509Certificates.X509Certificate2])]
    param([switch]$Force)
    $dir      = Get-ConfigurationServiceCADirectory
    $caPfx    = Join-Path $dir 'ca.pfx'
    $caCrt    = Join-Path $dir 'ca.crt'
    $utf8     = [System.Text.UTF8Encoding]::new($false)
    if (-not $Force -and (Test-Path -LiteralPath $caPfx)) {
        return [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
            [System.IO.File]::ReadAllBytes($caPfx), '', $script:ConfigCAPfxLoadFlags)
    }
    if (-not $PSCmdlet.ShouldProcess($caPfx, (Format-YurunaOperatorMessage -Key 'runner.operator_d6203ffc40b56597'))) {
        # Nothing to return without minting; surface the absence to the caller.
        if (Test-Path -LiteralPath $caPfx) {
            return [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
                [System.IO.File]::ReadAllBytes($caPfx), '', $script:ConfigCAPfxLoadFlags)
        }
        throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_58320111b08e6feb')
    }
    $ec = [System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve]::CreateFromFriendlyName('nistP256'))
    try {
        $req = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
            $script:ConfigCASubject, $ec, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
        $req.CertificateExtensions.Add(
            [System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($true, $true, 0, $true))
        $req.CertificateExtensions.Add(
            [System.Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new(
                [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::KeyCertSign -bor
                [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::CrlSign, $true))
        $req.CertificateExtensions.Add(
            [System.Security.Cryptography.X509Certificates.X509SubjectKeyIdentifierExtension]::new($req.PublicKey, $false))
        $notBefore = [DateTimeOffset]::UtcNow.AddDays(-1)
        $notAfter  = [DateTimeOffset]::UtcNow.AddYears($script:ConfigCAYears)
        $caCert    = $req.CreateSelfSigned($notBefore, $notAfter)
        $pfxBytes  = $caCert.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pkcs12)
        Write-YurunaConfigPrivateFile -Path $caPfx -Bytes $pfxBytes
        [System.IO.File]::WriteAllText($caCrt, (ConvertTo-YurunaPem -Label 'CERTIFICATE' -Bytes $caCert.RawData), $utf8)
        return [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
            $pfxBytes, '', $script:ConfigCAPfxLoadFlags)
    } finally {
        $ec.Dispose()
    }
}

<#
.SYNOPSIS
    Returns the configuration service CA certificate as a PEM string (the value baked into a
    VM's trust store and used by the guest as `curl --cacert`).
#>
function Get-ConfigurationServiceCAPem {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $dir   = Get-ConfigurationServiceCADirectory
    $caCrt = Join-Path $dir 'ca.crt'
    if (Test-Path -LiteralPath $caCrt) {
        return [System.IO.File]::ReadAllText($caCrt)
    }
    $ca = Initialize-ConfigurationServiceCA
    return (ConvertTo-YurunaPem -Label 'CERTIFICATE' -Bytes $ca.RawData)
}

# Build an EC P-256 leaf signed by the configuration service CA. Internal: callers use the
# New-YurunaConfig*Certificate wrappers, which set the right EKU + SAN.
function New-YurunaConfigLeaf {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Constructs an in-memory certificate; persistence and ShouldProcess belong to the caller.')]
    [CmdletBinding()]
    [OutputType([System.Security.Cryptography.X509Certificates.X509Certificate2])]
    param(
        [Parameter(Mandatory)][string]$Subject,
        [Parameter(Mandatory)][string]$EkuOid,
        [Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder]$San,
        [Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2]$CA
    )
    $leafEc = [System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve]::CreateFromFriendlyName('nistP256'))
    $req = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
        $Subject, $leafEc, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    $req.CertificateExtensions.Add(
        [System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($false, $false, 0, $false))
    # EC leaves authenticate via ECDSA signatures (ECDHE_ECDSA); DigitalSignature
    # is the only key usage they need -- KeyEncipherment is RSA-specific.
    $req.CertificateExtensions.Add(
        [System.Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new(
            [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature, $true))
    $oids = [System.Security.Cryptography.OidCollection]::new()
    [void]$oids.Add([System.Security.Cryptography.Oid]::new($EkuOid))
    $req.CertificateExtensions.Add(
        [System.Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($oids, $false))
    $req.CertificateExtensions.Add($San.Build())
    $notBefore = [DateTimeOffset]::UtcNow.AddDays(-1)
    $notAfter  = [DateTimeOffset]::UtcNow.AddYears($script:ConfigLeafYears)
    $serial    = New-YurunaConfigSerial
    $signed    = $req.Create($CA, $notBefore, $notAfter, $serial)
    # Bind the freshly generated private key onto the CA-signed public cert.
    # CopyWithPrivateKey is an EXTENSION method (ECDsaCertificateExtensions), so it
    # must be invoked statically in PowerShell -- $signed.CopyWithPrivateKey(...) is
    # not visible. The returned cert owns the key, so $leafEc is intentionally left
    # for GC rather than disposed (disposing it can invalidate the cert's key).
    return [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::CopyWithPrivateKey($signed, $leafEc)
}

<#
.SYNOPSIS
    Ensure the configuration service server leaf exists; mint it (signed by the
    Configuration service CA) on first call. Returns an X509Certificate2 WITH its private key
    for SslStream.AuthenticateAsServer.
.DESCRIPTION
    SAN = the stable dns name (ConfigServerSan) plus loopback IPs (for local
    readiness probes). Persisted as server.pfx so a service restart reuses it.
    Loaded with Exportable (default key set) -- schannel on Windows wants the
    server key in a real key set, not EphemeralKeySet.
.OUTPUTS
    System.Security.Cryptography.X509Certificates.X509Certificate2
#>
function New-YurunaConfigServerCertificate {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([System.Security.Cryptography.X509Certificates.X509Certificate2])]
    param([switch]$Force)
    $dir       = Get-ConfigurationServiceCADirectory
    $serverPfx = Join-Path $dir 'server.pfx'
    $flags     = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::Exportable
    if (-not $Force -and (Test-Path -LiteralPath $serverPfx)) {
        $existing = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
            [System.IO.File]::ReadAllBytes($serverPfx), '', $flags)
        # Every CA carries the same subject, so only the signature shows which
        # one issued a leaf: a server.pfx that outlived its ca.pfx would be
        # served to guests that trust only the new CA.
        $issuedHere = $false
        if ($existing.NotAfter.ToUniversalTime() -gt [DateTime]::UtcNow.AddDays(30) -and
            $existing.NotBefore.ToUniversalTime() -le [DateTime]::UtcNow) {
            $caPublic = Get-ConfigurationServiceCAPublicCertificate
            try { $issuedHere = Test-YurunaConfigClientCertificate -Certificate $existing -CACertificate $caPublic }
            finally { $caPublic.Dispose() }
        }
        if ($issuedHere) { return $existing }
        $existing.Dispose()
    }
    if (-not $PSCmdlet.ShouldProcess($serverPfx, (Format-YurunaOperatorMessage -Key 'runner.operator_9bdb15f7589987dd'))) {
        if (Test-Path -LiteralPath $serverPfx) {
            return [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
                [System.IO.File]::ReadAllBytes($serverPfx), '', $flags)
        }
        throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_0ace35c12511a385')
    }
    $ca  = Initialize-ConfigurationServiceCA
    $san = [System.Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder]::new()
    $san.AddDnsName($script:ConfigServerSan)
    $san.AddIpAddress([System.Net.IPAddress]::Loopback)
    $san.AddIpAddress([System.Net.IPAddress]::IPv6Loopback)
    $leaf      = New-YurunaConfigLeaf -Subject "CN=$($script:ConfigServerSan)" -EkuOid $script:OidServerAuth -San $san -CA $ca
    $pfxBytes  = $leaf.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pkcs12)
    Write-YurunaConfigPrivateFile -Path $serverPfx -Bytes $pfxBytes
    return [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($pfxBytes, '', $flags)
}

<#
.SYNOPSIS
    Mint a per-VM CLIENT leaf signed by the configuration service CA. Returns a hashtable with
    the PEM cert, PEM key, and the CA PEM -- the three values baked into a VM's
    cloud-init seed so the guest can present a client cert to the configuration
    service (and trust the server).
.DESCRIPTION
    Not persisted on the host (issued per VM, on demand): a rebuilt VM gets a
    fresh client leaf. The subject/SAN carry the VM name (and hostID when given)
    for audit legibility. Only the download agent builder issues a leaf with
    an additional SAN granting access to the images credential.
.OUTPUTS
    [hashtable] @{ CertificatePem; PrivateKeyPem; CaCertificatePem }
#>
function New-YurunaConfigClientCertificate {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Issues an in-memory client leaf and returns its PEM material; persists nothing on the host.')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$SubjectName,
        [Parameter()][string]$HostID = '',
        [switch]$DownloadAgent
    )
    $ca  = Initialize-ConfigurationServiceCA
    $san = [System.Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder]::new()
    $san.AddDnsName($SubjectName)
    if ($DownloadAgent) { $san.AddDnsName($script:ConfigDownloadAgentSan) }
    $cn   = if ($HostID) { "CN=$SubjectName,OU=$HostID" } else { "CN=$SubjectName" }
    $leaf = New-YurunaConfigLeaf -Subject $cn -EkuOid $script:OidClientAuth -San $san -CA $ca
    # GetECDsaPrivateKey is also an extension method -> static invocation.
    $leafKey = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPrivateKey($leaf)
    try {
        $keyDer = $leafKey.ExportPkcs8PrivateKey()
    } finally {
        # The DER bytes are copied out above, so the live ECDsa handle is no longer
        # needed. Disposing it releases the backing CNG/OpenSSL key rather than
        # leaking one handle per issued VM leaf (this is the leaf's own key object,
        # distinct from the cert returned by New-YurunaConfigServerCertificate).
        if ($leafKey) { $leafKey.Dispose() }
    }
    return @{
        CertificatePem   = (ConvertTo-YurunaPem -Label 'CERTIFICATE' -Bytes $leaf.RawData)
        PrivateKeyPem    = (ConvertTo-YurunaPem -Label 'PRIVATE KEY' -Bytes $keyDer)
        CaCertificatePem = (Get-ConfigurationServiceCAPem)
    }
}

# --- REGION: Images credential authorization
function Test-YurunaConfigDownloadAgentCertificate {
    <#
    .SYNOPSIS
        Check the issuer-assigned download agent role on a chain-verified leaf.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate]$Certificate)

    $copy = $null
    try {
        $leaf = $Certificate -as [System.Security.Cryptography.X509Certificates.X509Certificate2]
        if (-not $leaf) {
            $copy = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($Certificate)
            $leaf = $copy
        }
        $extension = $leaf.Extensions['2.5.29.17']
        if (-not $extension) { return $false }
        $san = [System.Security.Cryptography.X509Certificates.X509SubjectAlternativeNameExtension]::new($extension.RawData, $extension.Critical)
        $names = @($san.EnumerateDnsNames())
        # The issuer adds the second SAN through its role flag. A VM name
        # alone contributes only one SAN.
        return $names.Count -eq 2 -and $names[1] -ceq $script:ConfigDownloadAgentSan
    } catch {
        Write-Verbose "Could not read the download agent client role: $($_.Exception.Message)"
        return $false
    } finally {
        if ($copy) { $copy.Dispose() }
    }
}

<#
.SYNOPSIS
    Build an X509Certificate2 for the configuration service CA from its PUBLIC cert only (no
    private key) -- used by the service to validate client certs against a custom
    trust root.
#>
function Get-ConfigurationServiceCAPublicCertificate {
    [CmdletBinding()]
    [OutputType([System.Security.Cryptography.X509Certificates.X509Certificate2])]
    param()
    $dir   = Get-ConfigurationServiceCADirectory
    $caCrt = Join-Path $dir 'ca.crt'
    if (-not (Test-Path -LiteralPath $caCrt)) {
        $ca = Initialize-ConfigurationServiceCA -Confirm:$false
        try { return [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($ca.RawData) }
        finally { $ca.Dispose() }
    }
    # See https://yuruna.link/4213a0b3-003a
    $pem = [System.IO.File]::ReadAllText($caCrt)
    return ConvertFrom-YurunaPemCertificate -Pem $pem
}

<#
.SYNOPSIS
    Validate a presented client certificate: returns $true only when it chains to
    THIS host's configuration service CA (custom-root trust, no revocation). The configuration
    service's TLS client-cert callback delegates here.
#>
function Test-YurunaConfigClientCertificate {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter()][AllowNull()]$Certificate,
        [Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2]$CACertificate
    )
    if ($null -eq $Certificate) { return $false }
    $client = $Certificate -as [System.Security.Cryptography.X509Certificates.X509Certificate2]
    if (-not $client) {
        try { $client = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($Certificate) } catch { return $false }
    }
    $chain = [System.Security.Cryptography.X509Certificates.X509Chain]::new()
    try {
        $chain.ChainPolicy.RevocationMode = [System.Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
        $chain.ChainPolicy.TrustMode      = [System.Security.Cryptography.X509Certificates.X509ChainTrustMode]::CustomRootTrust
        [void]$chain.ChainPolicy.CustomTrustStore.Add($CACertificate)
        $built = [bool]$chain.Build($client)
        if (-not $built) {
            # Build() surfaces WHY it rejected (expired leaf, partial chain, untrusted
            # root) only in ChainStatus; without echoing it a legitimate rejection and a
            # buggy CA look identical in the log. Diagnostics only -- the verdict below is
            # exactly $chain.Build()'s bool; nothing here changes what is accepted.
            $why = ($chain.ChainStatus | ForEach-Object { $_.StatusInformation.Trim() }) -join '; '
            if (-not [string]::IsNullOrWhiteSpace($why)) {
                Write-Verbose "Test-YurunaConfigClientCertificate: client chain rejected -- $why"
            }
        }
        return $built
    } catch {
        Write-Verbose "Test-YurunaConfigClientCertificate: $($_.Exception.Message)"
        return $false
    } finally {
        $chain.Dispose()
    }
}

<#
.SYNOPSIS
    $true when the configuration service on this machine's $Port is one a guest
    seeded now accepts: it serves a leaf issued by this host's current Config
    CA, accepts a client leaf from that CA, and answers GET /healthz.
.DESCRIPTION
    A guest trusts only the CA its seed carries, so a port that accepts a TCP
    connection proves nothing: a configuration service left running from a removed
    or replaced runtime tree keeps the port with a CA no new guest trusts.
    This performs the guest's own handshake with a client leaf that is never
    stored. Without ca.pfx no listener can prove anything, so the answer is
    $false and no CA is minted. Never throws.
#>
function Test-YurunaConfigServiceIdentity {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][ValidateRange(1, 65535)][int]$Port,
        [ValidateRange(100, 60000)][int]$TimeoutMs = 3000
    )
    $ca = $null; $caPublic = $null; $leaf = $null; $probe = $null; $tcp = $null; $ssl = $null
    try {
        if (-not (Test-Path -LiteralPath (Join-Path (Get-ConfigurationServiceCADirectory) 'ca.pfx'))) { return $false }
        $ca = Initialize-ConfigurationServiceCA -Confirm:$false
        $caPublic = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($ca.RawData)
        $san = [System.Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder]::new()
        $san.AddDnsName('yuruna-config-probe')
        $leaf = New-YurunaConfigLeaf -Subject 'CN=yuruna-config-probe' -EkuOid $script:OidClientAuth -San $san -CA $ca
        # Schannel cannot sign the handshake with the key CopyWithPrivateKey
        # binds; a PKCS#12 round trip gives it one on every platform.
        $probe = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
            $leaf.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pkcs12), '',
            [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::Exportable)
        $tcp = [System.Net.Sockets.TcpClient]::new()
        if (-not $tcp.ConnectAsync('127.0.0.1', $Port).Wait($TimeoutMs)) { return $false }
        $tcp.ReceiveTimeout = $TimeoutMs
        $tcp.SendTimeout = $TimeoutMs
        $ssl = [System.Net.Security.SslStream]::new($tcp.GetStream(), $false)
        $policy = [System.Security.Cryptography.X509Certificates.X509ChainPolicy]::new()
        $policy.TrustMode = [System.Security.Cryptography.X509Certificates.X509ChainTrustMode]::CustomRootTrust
        $policy.RevocationMode = [System.Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
        [void]$policy.CustomTrustStore.Add($caPublic)
        $options = [System.Net.Security.SslClientAuthenticationOptions]::new()
        $options.TargetHost = $script:ConfigServerSan
        $options.EnabledSslProtocols = [System.Security.Authentication.SslProtocols]::Tls12 -bor [System.Security.Authentication.SslProtocols]::Tls13
        $options.CertificateChainPolicy = $policy
        $options.CertificateRevocationCheckMode = [System.Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
        $options.ClientCertificates = [System.Security.Cryptography.X509Certificates.X509CertificateCollection]::new()
        [void]$options.ClientCertificates.Add($probe)
        if (-not $ssl.AuthenticateAsClientAsync($options).Wait($TimeoutMs)) { return $false }
        $request = [System.Text.Encoding]::ASCII.GetBytes("GET /healthz HTTP/1.1`r`nHost: $($script:ConfigServerSan)`r`nConnection: close`r`n`r`n")
        $ssl.Write($request, 0, $request.Length)
        $ssl.Flush()
        $reader = [System.IO.StreamReader]::new($ssl, [System.Text.Encoding]::ASCII, $false, 1024, $true)
        try { $status = $reader.ReadLine() } finally { $reader.Dispose() }
        return ([string]$status).StartsWith('HTTP/1.1 200 ', [StringComparison]::Ordinal)
    } catch {
        Write-Verbose "Test-YurunaConfigServiceIdentity(:$Port): $($_.Exception.GetBaseException().Message)"
        return $false
    } finally {
        foreach ($disposable in @($ssl, $tcp, $probe, $leaf, $caPublic, $ca)) {
            if ($disposable) { $disposable.Dispose() }
        }
    }
}

<#
.SYNOPSIS
    The config-service values a service seed carries: the port, and base64 of
    the PEM of this host's configuration service CA certificate and of a client leaf minted
    for the VM.
.DESCRIPTION
    A service guest uses them to fetch its NAS credential over mutual TLS at
    first boot (automation/yuruna-nas-credential.sh), so the seed media never
    holds the NAS password. When the CA cannot issue, the certificate values
    are empty and a warning says why; the guest helper then reports that its
    material is absent, and the share mount fails the way an unconfigured one
    does instead of the build stopping.
.OUTPUTS
    [hashtable] @{ Port; CaCertBase64; ClientCertBase64; ClientKeyBase64 }
#>
function Get-YurunaConfigServiceSeedMaterial {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [AllowEmptyString()][string]$HostID = '',
        [AllowNull()]$Config,
        [switch]$DownloadAgent
    )
    $port = '8443'
    try { if ($Config -and $Config.configurationService -and $Config.configurationService.port) { $port = "$($Config.configurationService.port)" } }
    catch { Write-Verbose "configurationService.port is unreadable: $($_.Exception.Message)" }
    $material = @{ Port = $port; CaCertBase64 = ''; ClientCertBase64 = ''; ClientKeyBase64 = '' }
    try {
        $leafArgs = @{ SubjectName = $VMName }
        if ($HostID) { $leafArgs.HostID = $HostID }
        if ($DownloadAgent) { $leafArgs.DownloadAgent = $true }
        $pem = New-YurunaConfigClientCertificate @leafArgs
        $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
        $material.ClientCertBase64 = [Convert]::ToBase64String($utf8NoBom.GetBytes($pem.CertificatePem))
        $material.ClientKeyBase64  = [Convert]::ToBase64String($utf8NoBom.GetBytes($pem.PrivateKeyPem))
        $material.CaCertBase64     = [Convert]::ToBase64String($utf8NoBom.GetBytes($pem.CaCertificatePem))
    } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'host.operator_d4180c81874e5196' -Arguments @{ message = "$($_.Exception.Message)" })
    }
    return $material
}

Export-ModuleMember -Function `
    Get-YurunaConfigServiceSeedMaterial, `
    Get-ConfigurationServiceCADirectory, `
    Initialize-ConfigurationServiceCA, `
    Get-ConfigurationServiceCAPem, `
    Get-ConfigurationServiceCAPublicCertificate, `
    New-YurunaConfigServerCertificate, `
    New-YurunaConfigClientCertificate, `
    Test-YurunaConfigClientCertificate, `
    Test-YurunaConfigDownloadAgentCertificate, `
    Test-YurunaConfigServiceIdentity, `
    ConvertTo-YurunaPem
