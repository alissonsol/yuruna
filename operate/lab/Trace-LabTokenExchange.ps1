<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42b17423-c407-4384-96bd-8aa338c885ba
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna lab token diagnostic aggregator envelope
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
    Show, step by step, where a Lab token exchange stops.
.DESCRIPTION
    See https://yuruna.link/42010605-0071.
.PARAMETER LabToken
    The lab token from the Yuruna hosts dashboard's Lab token tile.
.PARAMETER CachingProxyAddress
    Address of the caching proxy whose dashboard showed the code. When
    omitted, the same resolution Register-LabHost uses is applied.
.PARAMETER TimeoutSeconds
    Per-request deadline for the exchange.
.EXAMPLE
    pwsh operate/lab/Trace-LabTokenExchange.ps1 k3v9qa

    Resolves the aggregator this host names and reports every step.
.EXAMPLE
    pwsh operate/lab/Trace-LabTokenExchange.ps1 k3v9qa -CachingProxyAddress 192.168.7.42

    Names the proxy explicitly, which is what to do when two labs are in reach
    and the question is which one the code belongs to.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)][string]$LabToken,
    [Parameter()][string]$CachingProxyAddress,
    [Parameter()][int]$TimeoutSeconds = 15
)

Import-Module (Join-Path $PSScriptRoot '../../framework/automation/Yuruna.Globalization.psm1') -DisableNameChecking
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'

# These four are pinned to the Go side
# (pool-aggregator-service/internal/routes/labtoken.go, LabEnvelopeLabel and
# LabEnvelopeIters). They are restated here rather than imported so this script
# keeps reporting when the module that owns them is the thing that is wrong.
$EnvelopeLabel      = 'yuruna-lab-token|v1'
$EnvelopeIterations = 600000
$KeyBytes           = 32
$TagBytes           = 16

# --- REGION: Write-Step
function Write-Step {
    <#
    .SYNOPSIS
        One aligned diagnostic line.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][string]$Label, [Parameter()][AllowEmptyString()][string]$Value = '')
    Write-Information ("{0,-12}: {1}" -f $Label, $Value) -InformationAction Continue
}

# --- REGION: Validate the arguments
$code = $LabToken.Trim().ToLowerInvariant()
if ($code -notmatch '^[a-z0-9]{6}$') {
    Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_cfb961598a0d955c' -Arguments @{ labToken = "$LabToken" })
    exit 1
}

# --- REGION: What is asking
# The client is the half that varies. A lab runs one aggregator and many hosts,
# so "which runtime opened it" is the first thing worth knowing when one host
# succeeds and another does not.
Write-Step 'PowerShell' "$($PSVersionTable.PSVersion) on $([System.Runtime.InteropServices.RuntimeInformation]::OSDescription.Trim())"
Write-Step 'AesGcm' "IsSupported=$([System.Security.Cryptography.AesGcm]::IsSupported)"

# --- REGION: Resolve the aggregator base URL
$base = ''
if (-not [string]::IsNullOrWhiteSpace($CachingProxyAddress)) {
    $address = $CachingProxyAddress.Trim()
    $urlHost = if ($address.Contains(':') -and -not $address.StartsWith('[')) { "[$address]" } else { $address }
    $base = "https://${urlHost}:9400"
    Write-Step 'aggregator' "$base (from -CachingProxyAddress)"
} else {
    Import-Module (Join-Path $PSScriptRoot '../../framework/runner/modules/Test.CachingProxy.psm1') -Global -Force -DisableNameChecking
    $base = Get-PoolAggregatorSeedUrl -MaxWaitSeconds 30
    if (-not $base) {
        Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_d451371262f4e3e2')
        exit 1
    }
    Write-Step 'aggregator' "$base (resolved from this host's configuration)"
}
$url = "$($base.TrimEnd('/'))/api/v1/lab-token"

# --- REGION: The exchange
# -NoProxy deliberately: routing the request for the proxy's own aggregator
# through that proxy is how a lab ends up debugging squid instead of the token.
$body = @{ labToken = $code } | ConvertTo-Json -Compress
try {
    $resp = Invoke-WebRequest -Uri $url -Method Post -Body $body -ContentType 'application/json' `
        -TimeoutSec $TimeoutSeconds -SkipCertificateCheck -SkipHttpErrorCheck -MaximumRedirection 0 -NoProxy
} catch {
    Write-Step 'HTTP' "no answer -- $($_.Exception.Message)"
    Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_6cc6790657c7d400') -InformationAction Continue
    exit 1
}
$status = [int]$resp.StatusCode
Write-Step 'HTTP' $status
Write-Step 'raw body' "$($resp.Content)"

if ($status -ne 200) {
    # 403 is the honest "wrong or expired code" the top-level message describes;
    # everything else names itself in the body.
    Write-Information '' -InformationAction Continue
    switch ($status) {
        403 { Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_928f54451845a095') -InformationAction Continue }
        429 { Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_c99eebdec002d085') -InformationAction Continue }
        503 { Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_b8f7937cfa63542e') -InformationAction Continue }
        default { Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_ceb9c8d34ff7be5a' -Arguments @{ status = "$status" }) -InformationAction Continue }
    }
    exit 1
}

# --- REGION: How this runtime parsed the envelope
$doc = $null
try {
    $doc = $resp.Content | ConvertFrom-Json -AsHashtable
} catch {
    Write-Step 'parsed as' "FAILED -- $($_.Exception.Message)"
    exit 1
}
Write-Step 'parsed as' $doc.GetType().FullName
Write-Step 'keys' (($doc.Keys | Sort-Object) -join ', ')

# The four fields the unseal needs. A missing one is why
# Unprotect-LabTokenEnvelope can return '' without ever attempting a decrypt --
# the silent path behind the "did not unseal" message.
$missing = @()
foreach ($field in @('salt', 'nonce', 'ciphertext', 'tag')) {
    $value = $doc[$field]
    if (-not $value) { $missing += $field }
    Write-Step "  $field" ("present={0} len={1}" -f [bool]$value, $(if ($value) { "$value".Length } else { 0 }))
}
if ($missing.Count) {
    Write-Information '' -InformationAction Continue
    Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_4372d93586546ebc' -Arguments @{ join = "$($missing -join ', ')" }) -InformationAction Continue
    exit 1
}

# --- REGION: The decrypt, with the exception surfaced
try {
    $salt   = [Convert]::FromBase64String([string]$doc['salt'])
    $nonce  = [Convert]::FromBase64String([string]$doc['nonce'])
    $cipher = [Convert]::FromBase64String([string]$doc['ciphertext'])
    $tag    = [Convert]::FromBase64String([string]$doc['tag'])
} catch {
    Write-Step 'base64' "FAILED -- $($_.Exception.Message)"
    exit 1
}
Write-Step 'byte lens' ("salt={0} nonce={1} ciphertext={2} tag={3}" -f $salt.Length, $nonce.Length, $cipher.Length, $tag.Length)

try {
    $kdf = [System.Security.Cryptography.Rfc2898DeriveBytes]::new(
        $code, $salt, $EnvelopeIterations, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    try { $key = $kdf.GetBytes($KeyBytes) } finally { $kdf.Dispose() }

    # The same two-constructor shim the module uses: the (key, tagSize) form is
    # the current one, and an older runtime has only the single-argument form.
    $aes = try { [System.Security.Cryptography.AesGcm]::new($key, $TagBytes) }
           catch [System.Management.Automation.MethodException] { [System.Security.Cryptography.AesGcm]::new($key) }
    $plain = [byte[]]::new($cipher.Length)
    try {
        $aes.Decrypt($nonce, $cipher, $tag, $plain, [System.Text.Encoding]::UTF8.GetBytes($EnvelopeLabel))
    } finally { $aes.Dispose(); [Array]::Clear($key, 0, $key.Length) }
    $length = $plain.Length
    [Array]::Clear($plain, 0, $plain.Length)
    Write-Step 'UNSEAL' "OK -- recovered $length bytes"
    Write-Information '' -InformationAction Continue
    Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_76a64f58ea384d2f') -InformationAction Continue
} catch {
    # The one line the operator never sees otherwise: the module swallows this
    # into a Write-Verbose and returns ''.
    Write-Step 'UNSEAL' "FAILED -- $($_.Exception.GetType().FullName): $($_.Exception.Message)"
    Write-Information '' -InformationAction Continue
    Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_767a42e435b5f2c7' -Arguments @{ envelopeIterations = "$EnvelopeIterations"; envelopeLabel = "$EnvelopeLabel" }) -InformationAction Continue
    exit 1
}
