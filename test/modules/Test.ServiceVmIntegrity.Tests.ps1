<#PSScriptInfo
.VERSION 2026.12.13
.GUID 4229d039-c021-419e-a736-76c0a2f58264
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test service seed digest archive ca pin pester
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
    Pins that service VMs build and trust only what the building host seeded:
    the framework archive and the proxy's Go sources by SHA-256, and the
    proxy CA by fingerprint.
.DESCRIPTION
    Service VMs used to extract the host's archive and compile the host's
    working tree over plain HTTP without any check, and every guest trusted
    whatever /ca.crt answered at the host address. The digests and the
    fingerprint now travel in the seed, which is the channel the host
    controls. The archive cases use a throwaway repository, the shell cases
    run the seeded shell code with stand-ins for wget and the trust store.
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
    Justification = 'Fixtures set and restore environment variables read by the shell code under test.')]
param()

BeforeAll {
    $here = Split-Path -Parent $PSCommandPath
    Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    # The private state root and the runner gate resolve under $HOME; a scratch
    # home keeps this suite and every process it starts off the operator's own.
    $script:TestHome = Enter-YurunaTestHome
    $script:RepoRoot = Get-YurunaTestRepoRoot -SuiteDirectory $here
    Import-Module (Join-Path $script:RepoRoot 'automation/Yuruna.Globalization.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $here 'Test.HostGit.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $here 'Test.CachingProxyService.psm1') -Force -Global -DisableNameChecking -WarningAction SilentlyContinue
    Import-Module (Join-Path $script:RepoRoot 'automation/Yuruna.CloudInitTemplate.psm1') -Force -Global -DisableNameChecking

    function New-TestCAPem {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Builds an in-memory fixture certificate.')]
        param([string]$Name)
        $rsa = [System.Security.Cryptography.RSA]::Create(2048)
        try {
            $req = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new("CN=$Name", $rsa,
                [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
            $req.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($true, $false, 0, $true))
            $cert = $req.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-1), [DateTimeOffset]::UtcNow.AddDays(30))
            try { return $cert.ExportCertificatePem() + "`n" } finally { $cert.Dispose() }
        } finally { $rsa.Dispose() }
    }
    $script:CAA = New-TestCAPem -Name 'fixture-ca-a'
    $script:CAB = New-TestCAPem -Name 'fixture-ca-b'
    $script:Bash = (Get-Command bash -ErrorAction SilentlyContinue).Source
}

AfterAll { Exit-YurunaTestHome $script:TestHome }

Describe 'the framework archive a service VM extracts is the seeded commit' {
    BeforeAll {
        $script:Repo = Join-Path $TestDrive 'repo'
        $null = New-Item -ItemType Directory -Path (Join-Path $script:Repo 'docs') -Force
        $git = { param([Parameter(ValueFromRemainingArguments)]$GitArgs) & git -C $script:Repo @GitArgs 2>&1 | Out-Null }
        $null = New-YurunaTestGitRepository -Path $script:Repo
        Set-Content -LiteralPath (Join-Path $script:Repo 'VERSION') -Value '1' -NoNewline
        Set-Content -LiteralPath (Join-Path $script:Repo 'docs/private.md') -Value 'not shipped' -NoNewline
        & $git add -A; & $git commit -q -m one
        $script:First = (& git -C $script:Repo rev-parse HEAD).Trim()
        Set-Content -LiteralPath (Join-Path $script:Repo 'VERSION') -Value '2' -NoNewline
        & $git commit -q -am two
        $script:Second = (& git -C $script:Repo rev-parse HEAD).Trim()
    }
    It 'hashes a commit to the same digest every time, and differently from another commit' {
        $a = Get-YurunaGitArchiveDigest -RepoDir $script:Repo -Commit $script:First -ExcludePath @('docs')
        $b = Get-YurunaGitArchiveDigest -RepoDir $script:Repo -Commit $script:First -ExcludePath @('docs')
        $a | Should -Match '^[0-9a-f]{64}$'
        $b | Should -Be $a
        Get-YurunaGitArchiveDigest -RepoDir $script:Repo -Commit $script:Second -ExcludePath @('docs') | Should -Not -Be $a
    }
    It 'writes the requested commit, leaves the excluded paths out and names the revision' {
        $out = Join-Path $TestDrive 'first.tar.gz'
        $made = Export-YurunaGitArchive -RepoDir $script:Repo -Commit $script:First -ExcludePath @('docs') -OutFile $out -Confirm:$false
        $made.Ok | Should -BeTrue
        # GNU tar treats an archive path's drive-letter colon as a remote host.
        Push-Location -LiteralPath (Split-Path -Parent $out)
        try {
            $archive = Split-Path -Leaf $out
            $listing = @(& tar -tzf $archive)
            $listing | Should -Contain 'VERSION'
            $listing | Should -Contain '.yuruna-revision'
            ($listing -match '^docs/') | Should -BeNullOrEmpty
            (& tar -xzOf $archive VERSION) | Should -Be '1'
        } finally { Pop-Location }
    }
    It 'refuses a commit the checkout does not hold' {
        (Export-YurunaGitArchive -RepoDir $script:Repo -Commit ('0' * 40) -OutFile (Join-Path $TestDrive 'none.tar.gz') -Confirm:$false).Ok | Should -BeFalse
        Get-YurunaGitArchiveDigest -RepoDir $script:Repo -Commit ('0' * 40) | Should -Be ''
    }
    It 'is the construction the host service streams, selected by ?commit=' {
        $source = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'test/service/Invoke-HostServiceRuntime.ps1')
        $fn = [regex]::Match($source, '(?ms)^function Send-GitArchive \{.*?^\}').Value
        $fn | Should -Match 'Export-YurunaGitArchive -RepoDir'
        $fn | Should -Match "QueryString\['commit'\]"
        $fn | Should -Not -Match "& git @archiveArgs" -Because 'the route builds no archive of its own'
    }
    It 'is seeded by the renderer for the commit the seed names' {
        $base = Join-Path $TestDrive 'base.user-data'
        $overlay = Join-Path $TestDrive 'overlay.yml'
        Set-Content -LiteralPath $base -Value "#cloud-config`nwrite_files:`n  - path: /x`n    content: |`n      YURUNA_FRAMEWORK_ARCHIVE_SHA256_PLACEHOLDER`n" -NoNewline
        Set-Content -LiteralPath $overlay -Value '' -NoNewline
        $rendered = New-CloudInitUserData -BasePath $base -OverlayPath $overlay -RepoRoot $script:RepoRoot -Replacement @{} -Confirm:$false
        $ref = (& git -C $script:RepoRoot rev-parse HEAD).Trim()
        $rendered | Should -Match (Get-YurunaGitArchiveDigest -RepoDir $script:RepoRoot -Commit $ref -ExcludePath (Get-YurunaFrameworkArchiveExcludePath))
    }
    It 'hashes the paths the framework route leaves out' {
        $source = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'test/service/Invoke-HostServiceRuntime.ps1')
        $route = [regex]::Match($source, "-ErrorLabel 'yuruna-archive' -ExcludePath @\(([^)]*)\)")
        $route.Success | Should -BeTrue
        $served = @([regex]::Matches($route.Groups[1].Value, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value })
        $served | Should -Be @(Get-YurunaFrameworkArchiveExcludePath) -Because 'a digest of other exclusions never matches the served bytes'
    }
    It '<Seed> requests the seeded commit and checks the digest before it extracts' -ForEach @(
        @{ Seed = 'stash-service' }, @{ Seed = 'pool-control-service' }, @{ Seed = 'download-agent-service' }
    ) {
        $text = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot "host/vmconfig/$Seed.base.user-data")
        $text | Should -Match 'YURUNA_FRAMEWORK_ARCHIVE_SHA256_PLACEHOLDER'
        $fetch = $text.IndexOf('yuruna-archive.tar.gz?commit=$YR_ARCHIVE_COMMIT')
        $check = $text.IndexOf('sha256sum -c --strict --status', $fetch)
        $extract = $text.IndexOf('tar -xzf "$FETCH_DIR/archive.tar.gz"', $fetch)
        ($fetch -ge 0 -and $check -gt $fetch -and $extract -gt $check) | Should -BeTrue
        $text | Should -Not -Match 'yuruna-archive\.tar\.gz" &&' -Because 'no unverified fetch of the moving HEAD remains'
    }
}

Describe 'the caching proxy builds only sources that match the seeded manifest' {
    BeforeAll {
        $script:ProxySeed = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'host/vmconfig/caching-proxy-service.base.user-data')
        $m = [regex]::Match($script:ProxySeed, '(?ms)^    yr_fetch\(\) \{.*?^    \}\r?$')
        $script:FetchFunction = ($m.Value -split "`n" | ForEach-Object { $_ -replace '^    ', '' }) -join "`n"
    }
    It 'fetches every repository file through the check' {
        $script:FetchFunction | Should -Not -BeNullOrEmpty
        ([regex]::Matches($script:ProxySeed, 'wget[^\n]*\$\{YR_BASE\}')).Count | Should -Be 1 -Because 'the only fetch of the repository base is the one inside yr_fetch'
        $script:ProxySeed | Should -Match 'YURUNA_SOURCE_MANIFEST_BASE64_PLACEHOLDER'
    }
    It 'keeps a matching file and removes a different one' -Skip:(-not (Get-Command bash -ErrorAction SilentlyContinue)) {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $bin = Join-Path $dir 'bin'
        $null = New-Item -ItemType Directory -Path $bin -Force
        Set-Content -LiteralPath (Join-Path $dir 'served-good') -Value 'package main' -NoNewline
        Set-Content -LiteralPath (Join-Path $dir 'served-bad') -Value 'package evil' -NoNewline
        $goodSha = (Get-FileHash -LiteralPath (Join-Path $dir 'served-good') -Algorithm SHA256).Hash.ToLowerInvariant()
        $manifest = Join-Path $dir 'build-source.sha256'
        Set-Content -LiteralPath $manifest -Value "$goodSha  test/extension/x/good.go`n$goodSha  test/extension/x/bad.go`n" -NoNewline
        # The stand-in wget copies the file named after the last path segment.
        [IO.File]::WriteAllText((Join-Path $bin 'wget'), "#!/bin/sh`nfor a; do out=`"`$prev`"; prev=`"`$a`"; done`nwhile [ `$# -gt 0 ]; do [ `"`$1`" = -O ] && dest=`"`$2`"; url=`"`$1`"; shift; done`ncase `"`$url`" in *good.go) cp '$dir/served-good' `"`$dest`";; *bad.go) cp '$dir/served-bad' `"`$dest`";; esac`n")
        & chmod +x (Join-Path $bin 'wget')
        # Bash normalizes its PATH and fixture directory. Native shell paths
        # also keep sha256sum from escaping Windows backslashes before its hash.
        $script = @'
fixture_dir=$(cd -- "$1" && pwd) || exit 1
export PATH="$fixture_dir/bin:$PATH"
'@ + "`n" + $script:FetchFunction.Replace('/etc/yuruna/build-source.sha256', '"$fixture_dir/build-source.sha256"') + @'

YR_BASE=http://host/yuruna-repo/; YR_FLAGS=; YR_SRC=fixture
yr_fetch test/extension/x/good.go "$fixture_dir/good.go"; echo good=$?
yr_fetch test/extension/x/bad.go "$fixture_dir/bad.go"; echo bad=$?
'@
        $out = (& $script:Bash -c $script 'fixture' $dir 2>&1) -join "`n"
        $out | Should -Match 'good=0'
        $out | Should -Match 'bad=1'
        Test-Path -LiteralPath (Join-Path $dir 'good.go') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $dir 'bad.go') | Should -BeFalse
    }
    It 'manifests the working tree in ordinal order, without tests or testdata' {
        $manifest = Get-YurunaSourceDigestManifest -RepoRoot $script:RepoRoot -Path @('VERSION', 'test/extension/caching-proxy-service')
        $lines = @($manifest.TrimEnd("`n") -split "`n")
        $lines | Should -Contain ('{0}  VERSION' -f (Get-FileHash -LiteralPath (Join-Path $script:RepoRoot 'VERSION') -Algorithm SHA256).Hash.ToLowerInvariant())
        ($lines -match '_test\.go$') | Should -BeNullOrEmpty
        ($lines -match '/testdata/') | Should -BeNullOrEmpty
        $sorted = [string[]]$lines.Clone(); [Array]::Sort($sorted, [StringComparer]::Ordinal)
        $lines | Should -Be $sorted
    }
}

Describe 'the proxy CA is trusted by fingerprint' {
    BeforeEach {
        # These cases are about a host that enrolls no mirror verification key,
        # whatever this machine's own configuration enrolls.
        Mock -ModuleName Test.CachingProxyService Get-YurunaProxyCAVerificationKey { @{} }
    }
    It 'computes the fingerprint guests compute with openssl' -Skip:(-not (Get-Command openssl -ErrorAction SilentlyContinue)) {
        $file = Join-Path $TestDrive 'ca-a.pem'
        Set-Content -LiteralPath $file -Value $script:CAA -NoNewline
        $openssl = ((& openssl x509 -in $file -outform DER | & sha256sum) -split ' ')[0]
        Get-YurunaCertificateSha256 -Pem $script:CAA | Should -Be $openssl
        Get-YurunaCertificateSha256 -Pem 'not a certificate' | Should -Be ''
    }
    It 'keeps one owned CA, with an owner-only key, across reads' {
        $homeDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $homeDir
        Get-YurunaBumpCA -HomePath $homeDir | Should -BeNullOrEmpty
        $created = Get-YurunaBumpCA -Create -HomePath $homeDir -Confirm:$false
        $created.Sha256 | Should -Match '^[0-9a-f]{64}$'
        (Get-YurunaBumpCA -HomePath $homeDir).Sha256 | Should -Be $created.Sha256
        if (-not $IsWindows) {
            $key = Get-ChildItem -LiteralPath $homeDir -Recurse -Filter 'bump-ca.key' -File -Force | Select-Object -First 1
            ($key.UnixFileMode.value__ -band 0x3F) | Should -Be 0
        }
    }
    It 'adopts an existing proxy CA and key instead of rotating the pool root' {
        $old = Get-YurunaBumpCA -Create -HomePath (Join-Path $TestDrive 'old-builder') -Confirm:$false
        $provider = { $old }.GetNewClosure()
        $adopted = Get-YurunaBumpCA -Create -HomePath (Join-Path $TestDrive 'new-builder') -ReadExistingCA $provider -Confirm:$false
        $adopted.Sha256 | Should -BeExactly $old.Sha256
        $adopted.KeyPem | Should -BeExactly $old.KeyPem
        (Get-YurunaBumpCA -HomePath (Join-Path $TestDrive 'new-builder')).Sha256 | Should -BeExactly $old.Sha256
    }
    It 'does not read a guest or replace an already owned identity' {
        $dir = Join-Path $TestDrive 'owned-builder'
        $owned = Get-YurunaBumpCA -Create -HomePath $dir -Confirm:$false
        $read = Get-YurunaBumpCA -Create -HomePath $dir -ReadExistingCA { throw 'must not read guest' } -Confirm:$false
        $read.Sha256 | Should -BeExactly $owned.Sha256
    }
    It 'leaves storage empty when migration yields a mismatched key' {
        $a = Get-YurunaBumpCA -Create -HomePath (Join-Path $TestDrive 'pair-a') -Confirm:$false
        $b = Get-YurunaBumpCA -Create -HomePath (Join-Path $TestDrive 'pair-b') -Confirm:$false
        $provider = { @{CertPem=$a.CertPem;KeyPem=$b.KeyPem} }.GetNewClosure()
        $dir = Join-Path $TestDrive 'bad-pair'
        { Get-YurunaBumpCA -Create -HomePath $dir -ReadExistingCA $provider -Confirm:$false } | Should -Throw
        Get-YurunaBumpCA -HomePath $dir | Should -BeNullOrEmpty
    }
    It 'does not mint a new identity when migration fails' {
        $dir = Join-Path $TestDrive 'failed-read'
        { Get-YurunaBumpCA -Create -HomePath $dir -ReadExistingCA { throw 'guest unavailable' } -Confirm:$false } | Should -Throw
        Get-YurunaBumpCA -HomePath $dir | Should -BeNullOrEmpty
    }
    It 'does not overwrite a partially persisted identity' {
        $dir = Join-Path $TestDrive 'partial-pair'
        $owned = Get-YurunaBumpCA -Create -HomePath $dir -Confirm:$false
        $key = Get-ChildItem $dir -Recurse -Force -Filter bump-ca.key | Select-Object -First 1
        Remove-Item $key.FullName
        { Get-YurunaBumpCA -Create -HomePath $dir -Confirm:$false } | Should -Throw
        (Get-ChildItem $dir -Recurse -Force -Filter bump-ca.pem | Get-Content -Raw) | Should -BeExactly $owned.CertPem
    }
    It '<Platform> prepares the persistent CA before removing the proxy VM' -ForEach @(
        @{Platform='ubuntu.kvm';Remove='Remove-KvmDomainDefinition'}
        @{Platform='macos.utm';Remove='Remove-UtmTestVM'}
        @{Platform='windows.hyper-v';Remove='Remove-HyperVGuestDefinition'}
    ) {
        $source = Get-Content -Raw (Join-Path $script:RepoRoot "host/$Platform/guest.caching-proxy-service/New-VM.ps1")
        $prepare = $source.IndexOf('$bumpCA = Get-YurunaBumpCA -Create')
        $prepare | Should -BeGreaterOrEqual 0
        $source.IndexOf($Remove) | Should -BeGreaterThan $prepare
        $source | Should -Match 'Get-CachingProxyServiceLegacyCA -VMName \$VMName -Address'
    }
    It 'accepts a first use, keeps a pinned CA, and refuses a different one' {
        Mock -ModuleName Test.CachingProxyService Get-YurunaBumpCA { $null }
        Mock -ModuleName Test.CachingProxyService Read-CachingProxyServiceState { @{} }
        (Resolve-YurunaPinnedProxyCA -Pem $script:CAA -CacheHost '192.0.2.42').Reason | Should -Be 'first-use'
        $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script:CAA))
        $savedEnvironment = Save-YurunaTestEnvironment -Name 'PIN_FIXTURE', 'PIN_SHA'
        $env:PIN_FIXTURE = $b64
        $env:PIN_SHA = Get-YurunaCertificateSha256 -Pem $script:CAA
        try {
            Mock -ModuleName Test.CachingProxyService Read-CachingProxyServiceState { @{ caCert = $env:PIN_FIXTURE; caCertSha256 = $env:PIN_SHA; caCertSourceHost = '192.0.2.42' } }
            (Resolve-YurunaPinnedProxyCA -Pem $script:CAA -CacheHost '192.0.2.42').Accepted | Should -BeTrue
            $refused = Resolve-YurunaPinnedProxyCA -Pem $script:CAB -CacheHost '192.0.2.42'
            $refused.Accepted | Should -BeFalse
            $refused.Reason | Should -Be 'pin-mismatch'
            $refused.Pem | Should -Be $script:CAA -Because 'the trusted CA is what callers keep using'
        } finally { Restore-YurunaTestEnvironment -Saved $savedEnvironment }
    }
    It 'treats a cached CA without a fingerprint as a last-good copy, not a pin' {
        # A proxy that generated a new CA on every build left a cached copy that
        # a later rebuild made stale; only a CA recorded with its fingerprint pins.
        $savedEnvironment = Save-YurunaTestEnvironment -Name 'PIN_OLD'
        $env:PIN_OLD = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script:CAB))
        try {
            Mock -ModuleName Test.CachingProxyService Get-YurunaBumpCA { $null }
            Mock -ModuleName Test.CachingProxyService Read-CachingProxyServiceState { @{ ipAddress = '192.0.2.42'; caCert = $env:PIN_OLD; caCertSourceHost = '192.0.2.42' } }
            $current = Resolve-YurunaPinnedProxyCA -Pem $script:CAA -CacheHost '192.0.2.42'
            $current.Accepted | Should -BeTrue
            $current.Reason | Should -Be 'first-use'
        } finally { Restore-YurunaTestEnvironment -Saved $savedEnvironment }
    }
    It 'records the fingerprint with the CA it caches, so the next fetch is pinned' {
        $runtime = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $previous = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $env:YURUNA_RUNTIME_DIR = $runtime
        try {
            $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script:CAA))
            $null = Save-CachingProxyServiceState -CACert $b64 -CACertSourceHost '192.0.2.42' -Confirm:$false
            (Read-CachingProxyServiceState).caCertSha256 | Should -Be (Get-YurunaCertificateSha256 -Pem $script:CAA)
            Mock -ModuleName Test.CachingProxyService Get-YurunaBumpCA { $null }
            (Resolve-YurunaPinnedProxyCA -Pem $script:CAB -CacheHost '192.0.2.42').Reason | Should -Be 'pin-mismatch'
        } finally { Restore-YurunaTestEnvironment -Saved $previous }
    }
    It 'trusts a discovered proxy on first use although this host owns another CA' {
        # The recorded proxy address can be a proxy another host built, found by
        # discovery; owning a CA says nothing about the root that proxy serves.
        $savedEnvironment = Save-YurunaTestEnvironment -Name 'PIN_FIXTURE', 'PIN_SERVED'
        $env:PIN_FIXTURE = $script:CAA
        $env:PIN_SERVED = $script:CAB
        try {
            Mock -ModuleName Test.CachingProxyService Read-CachingProxyServiceState { @{ ipAddress = '192.0.2.42' } }
            Mock -ModuleName Test.CachingProxyService Get-YurunaBumpCA { @{ CertPem = $env:PIN_FIXTURE; KeyPem = 'k'; Sha256 = 'x' } }
            Mock -ModuleName Test.CachingProxyService Get-CachingProxyServiceCAPem { $env:PIN_SERVED }
            Mock -ModuleName Test.CachingProxyService Save-CachingProxyServiceState { 'saved' }
            $r = Get-CachingProxyServiceCACertBase64 -CacheCAUrl 'http://192.0.2.42/yuruna-squid-ca.crt' -CacheHost '192.0.2.42' -MaxAttempts 1
            $r.Source | Should -Be 'live'
            [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($r.CaCertBase64)) | Should -Be $script:CAB
            $served = Resolve-CachingProxyServiceCACertPem -LiveTimeoutSeconds 1
            $served.Source | Should -Be 'live'
            $served.Pem | Should -Be $script:CAB -Because 'guests are served the root the proxy bumps with'
        } finally { Restore-YurunaTestEnvironment -Saved $savedEnvironment }
    }
    It 'accepts the owned CA from its proxy over a root pinned before the rebuild' {
        $savedEnvironment = Save-YurunaTestEnvironment -Name 'PIN_FIXTURE', 'PIN_OLD', 'PIN_SHA'
        $env:PIN_FIXTURE = $script:CAA
        $env:PIN_OLD = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script:CAB))
        $env:PIN_SHA = Get-YurunaCertificateSha256 -Pem $script:CAB
        try {
            Mock -ModuleName Test.CachingProxyService Get-YurunaBumpCA { @{ CertPem = $env:PIN_FIXTURE; KeyPem = 'k'; Sha256 = 'x' } }
            Mock -ModuleName Test.CachingProxyService Read-CachingProxyServiceState { @{ ipAddress = '192.0.2.42'; caCert = $env:PIN_OLD; caCertSha256 = $env:PIN_SHA; caCertSourceHost = '192.0.2.42' } }
            $owned = Resolve-YurunaPinnedProxyCA -Pem $script:CAA -CacheHost '192.0.2.42'
            $owned.Accepted | Should -BeTrue
            $owned.Reason | Should -Be 'owned'
        } finally { Restore-YurunaTestEnvironment -Saved $savedEnvironment }
    }
    It 'refuses a different root from a proxy pinned to the owned CA' {
        $savedEnvironment = Save-YurunaTestEnvironment -Name 'PIN_FIXTURE', 'PIN_OLD', 'PIN_SHA'
        $env:PIN_FIXTURE = $script:CAA
        $env:PIN_OLD = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script:CAA))
        $env:PIN_SHA = Get-YurunaCertificateSha256 -Pem $script:CAA
        try {
            Mock -ModuleName Test.CachingProxyService Get-YurunaBumpCA { @{ CertPem = $env:PIN_FIXTURE; KeyPem = 'k'; Sha256 = 'x' } }
            Mock -ModuleName Test.CachingProxyService Read-CachingProxyServiceState { @{ ipAddress = '192.0.2.42'; caCert = $env:PIN_OLD; caCertSha256 = $env:PIN_SHA; caCertSourceHost = '192.0.2.42' } }
            $refused = Resolve-YurunaPinnedProxyCA -Pem $script:CAB -CacheHost '192.0.2.42'
            $refused.Accepted | Should -BeFalse
            $refused.Reason | Should -Be 'pin-mismatch'
            $refused.Pem | Should -Be $script:CAA
        } finally { Restore-YurunaTestEnvironment -Saved $savedEnvironment }
    }
    It 'installs the seeded CA on the proxy before it would generate one' {
        $seed = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'host/vmconfig/caching-proxy-service.base.user-data')
        $install = $seed.IndexOf('install -m 0600 /etc/yuruna/bump-ca/ca.key "$CA_DIR/ca.key"')
        $generate = $seed.IndexOf('openssl req -new -newkey rsa:2048 -sha256 -days 3650 -nodes -x509')
        ($install -ge 0 -and $generate -gt $install) | Should -BeTrue
        $seed | Should -Match 'rm -f /etc/yuruna/bump-ca/ca.key'
    }
    It 'renders the fingerprint of the CA a seed carries through <Placeholder>' -TestCases @(
        @{ Placeholder = 'YURUNA_BUMP_CA_CERT_BASE64_PLACEHOLDER' }
        @{ Placeholder = 'CA_CERT_BASE64_PLACEHOLDER' }
    ) {
        param($Placeholder)
        $base = Join-Path $TestDrive 'ca-base.user-data'
        $overlay = Join-Path $TestDrive 'ca-overlay.yml'
        Set-Content -LiteralPath $base -Value "#cloud-config`nwrite_files:`n  - path: /etc/yuruna/host.env`n    content: |`n      YURUNA_CA_SHA256=YURUNA_CA_SHA256_PLACEHOLDER`n" -NoNewline
        Set-Content -LiteralPath $overlay -Value '' -NoNewline
        $b64 = [Convert]::ToBase64String([Text.UTF8Encoding]::new($false).GetBytes($script:CAA))
        $rendered = New-CloudInitUserData -BasePath $base -OverlayPath $overlay -RepoRoot $script:RepoRoot `
            -Replacement @{ $Placeholder = $b64 } -Confirm:$false
        $rendered | Should -Match ('YURUNA_CA_SHA256=' + (Get-YurunaCertificateSha256 -Pem $script:CAA))
    }
    It 'pins the CA in host.env on every service guest' -ForEach @(
        @{ Seed = 'stash-service' }, @{ Seed = 'pool-control-service' }, @{ Seed = 'download-agent-service' }, @{ Seed = 'caching-proxy-service' }
    ) {
        Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot "host/vmconfig/$Seed.base.user-data") |
            Should -Match '(?m)^\s+YURUNA_CA_SHA256=YURUNA_CA_SHA256_PLACEHOLDER\r?$'
    }
    It 'gives the download agent its CA in the seed rather than over HTTP' {
        $seed = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'host/vmconfig/download-agent-service.base.user-data')
        $seed | Should -Match 'YURUNA_CACHE_CA_CERT_BASE64_PLACEHOLDER'
        $seed | Should -Not -Match 'wget[^\n]*yuruna-squid-ca\.crt'
    }
}

# A host that did not build the proxy used to trust the first CA it fetched for
# that address over plain HTTP. With the lab's mirror verification key enrolled,
# it trusts only a CA the proxy's builder signed, and follows a signed rotation.
Describe 'a host that did not build the proxy trusts its CA through a signed statement' {
    BeforeAll {
        $rsa = [Security.Cryptography.RSA]::Create(3072)
        try {
            $script:SigningKey = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($rsa.ExportPkcs8PrivateKeyPem()))
            $spki = $rsa.ExportSubjectPublicKeyInfo()
        } finally { $rsa.Dispose() }
        $script:KeyID = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($spki)).ToLowerInvariant()
        $script:Keys = @{ $script:KeyID = $spki }
        $other = [Security.Cryptography.RSA]::Create(3072)
        try { $script:OtherKey = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($other.ExportPkcs8PrivateKeyPem())) } finally { $other.Dispose() }
        $script:StatementA = ConvertTo-YurunaProxyCAStatement -SigningKeyBase64 $script:SigningKey -CAPem $script:CAA
        $script:StatementB = ConvertTo-YurunaProxyCAStatement -SigningKeyBase64 $script:SigningKey -CAPem $script:CAB
        $script:PinA = @{ ipAddress = '192.0.2.42'; caCert = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script:CAA)); caCertSha256 = (Get-YurunaCertificateSha256 -Pem $script:CAA); caCertSourceHost = '192.0.2.42' }
    }
    BeforeEach {
        Mock -ModuleName Test.CachingProxyService Get-YurunaBumpCA { $null }
        Mock -ModuleName Test.CachingProxyService Read-CachingProxyServiceState { @{} }
    }

    It 'signs the CA fingerprint so an enrolled key verifies it' {
        $verdict = Test-YurunaProxyCAStatement -Statement $script:StatementA -VerificationKeys $script:Keys
        $verdict.Valid | Should -BeTrue
        $verdict.CaSha256 | Should -Be (Get-YurunaCertificateSha256 -Pem $script:CAA)
        (ConvertFrom-Json $script:StatementA).keyId | Should -Be $script:KeyID
        ConvertTo-YurunaProxyCAStatement -SigningKeyBase64 '' -CAPem $script:CAA | Should -Be '' -Because 'no signing key means no statement'
    }
    It 'refuses a statement that is tampered with, signed by another key or not about a proxy CA' {
        $envelope = ConvertFrom-Json $script:StatementA -AsHashtable
        $payload = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($envelope.payload)) -replace '"caSha256":"[0-9a-f]+"', ('"caSha256":"' + (Get-YurunaCertificateSha256 -Pem $script:CAB) + '"')
        $envelope.payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($payload))
        (Test-YurunaProxyCAStatement -Statement ($envelope | ConvertTo-Json -Compress) -VerificationKeys $script:Keys).Reason | Should -Be 'statement-invalid'
        $foreign = ConvertTo-YurunaProxyCAStatement -SigningKeyBase64 $script:OtherKey -CAPem $script:CAA
        (Test-YurunaProxyCAStatement -Statement $foreign -VerificationKeys $script:Keys).Reason | Should -Be 'statement-key-not-enrolled'
        (Test-YurunaProxyCAStatement -Statement 'not json' -VerificationKeys $script:Keys).Reason | Should -Be 'statement-invalid'
        $rsa = [Security.Cryptography.RSA]::Create()
        try {
            $rsa.ImportFromPem([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($script:SigningKey)))
            $body = [Text.Encoding]::UTF8.GetBytes(('{"schemaVersion":1,"kind":"mirror-receipt","keyId":"' + $script:KeyID + '","caSha256":"' + (Get-YurunaCertificateSha256 -Pem $script:CAA) + '"}'))
            $sig = $rsa.SignData($body, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        } finally { $rsa.Dispose() }
        $wrongKind = @{ keyId = $script:KeyID; payload = [Convert]::ToBase64String($body); signature = [Convert]::ToBase64String($sig) } | ConvertTo-Json -Compress
        (Test-YurunaProxyCAStatement -Statement $wrongKind -VerificationKeys $script:Keys).Reason | Should -Be 'statement-invalid'
    }
    It 'decides <Case>' -TestCases @(
        @{ Case = 'no first use without a statement once a key is enrolled'; Pinned = $false; Fetched = 'A'; Statement = ''; Keys = $true; Accepted = $false; Reason = 'statement-absent' }
        @{ Case = 'a signed CA on first use'; Pinned = $false; Fetched = 'A'; Statement = 'A'; Keys = $true; Accepted = $true; Reason = 'signed' }
        @{ Case = 'a signed rotation over the pin'; Pinned = $true; Fetched = 'B'; Statement = 'B'; Keys = $true; Accepted = $true; Reason = 'signed' }
        @{ Case = 'a pinned CA whatever its statement says'; Pinned = $true; Fetched = 'A'; Statement = 'foreign'; Keys = $true; Accepted = $true; Reason = 'pinned' }
        @{ Case = 'a statement naming another CA'; Pinned = $false; Fetched = 'B'; Statement = 'A'; Keys = $true; Accepted = $false; Reason = 'statement-ca-mismatch' }
        @{ Case = 'a statement from a key that is not enrolled'; Pinned = $true; Fetched = 'B'; Statement = 'foreign'; Keys = $true; Accepted = $false; Reason = 'statement-key-not-enrolled' }
        @{ Case = 'a changed root without a statement'; Pinned = $true; Fetched = 'B'; Statement = ''; Keys = $true; Accepted = $false; Reason = 'pin-mismatch' }
        @{ Case = 'first use on a host with no key to verify with'; Pinned = $false; Fetched = 'B'; Statement = 'B'; Keys = $false; Accepted = $true; Reason = 'first-use' }
        @{ Case = 'a pool upgrade with an old pin and no enrolled key'; Pinned = $true; Fetched = 'B'; Statement = 'B'; Keys = $false; Accepted = $false; Reason = 'pin-mismatch' }
    ) {
        param($Case, $Pinned, $Fetched, $Statement, $Keys, $Accepted, $Reason)
        $null = $Case
        $savedEnvironment = Save-YurunaTestEnvironment -Name 'PIN_STATE'
        if ($Pinned) {
            $env:PIN_STATE = $script:PinA | ConvertTo-Json -Compress
            Mock -ModuleName Test.CachingProxyService Read-CachingProxyServiceState { $env:PIN_STATE | ConvertFrom-Json -AsHashtable }
        }
        try {
            $pem = if ($Fetched -eq 'A') { $script:CAA } else { $script:CAB }
            $text = switch ($Statement) { 'A' { $script:StatementA } 'B' { $script:StatementB } 'foreign' { ConvertTo-YurunaProxyCAStatement -SigningKeyBase64 $script:OtherKey -CAPem $pem } default { '' } }
            $verdict = Resolve-YurunaPinnedProxyCA -Pem $pem -CacheHost '192.0.2.42' -Statement $text -VerificationKeys $(if ($Keys) { $script:Keys } else { @{} })
            $verdict.Reason | Should -Be $Reason
            $verdict.Accepted | Should -Be $Accepted
            if (-not $Accepted -and $Pinned) { $verdict.Pem | Should -Be $script:CAA -Because 'callers keep the root they trust' }
        } finally { Restore-YurunaTestEnvironment -Saved $savedEnvironment }
    }
    # A host that cached a root before fingerprints were recorded keeps the
    # proxy it already used until that proxy's builder publishes a statement.
    It 'trusts again, without a statement, only the root it cached for that proxy before fingerprints' {
        $legacy = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script:CAA))
        Mock -ModuleName Test.CachingProxyService Read-CachingProxyServiceState { @{ ipAddress = '192.0.2.42'; caCert = $legacy; caCertSourceHost = '192.0.2.42' } }.GetNewClosure()
        $same = Resolve-YurunaPinnedProxyCA -Pem $script:CAA -CacheHost '192.0.2.42' -Statement '' -VerificationKeys $script:Keys
        $same.Accepted | Should -BeTrue
        $same.Reason | Should -Be 'last-good'
        $other = Resolve-YurunaPinnedProxyCA -Pem $script:CAB -CacheHost '192.0.2.42' -Statement '' -VerificationKeys $script:Keys
        $other.Reason | Should -Be 'statement-absent' -Because 'a last-good copy vouches for no other root'
        $other.Pem | Should -BeNullOrEmpty -Because 'a last-good copy is not a pin callers keep serving'
        $signed = Resolve-YurunaPinnedProxyCA -Pem $script:CAB -CacheHost '192.0.2.42' -Statement $script:StatementB -VerificationKeys $script:Keys
        $signed.Reason | Should -Be 'signed'
        (Resolve-YurunaPinnedProxyCA -Pem $script:CAA -CacheHost '192.0.2.43' -Statement '' -VerificationKeys $script:Keys).Reason | Should -Be 'statement-absent' -Because 'a copy cached for another proxy vouches for nothing here'
    }
    It 'reads the enrolled keys from the configuration when the caller passes none' {
        $keys = $script:Keys; Mock -ModuleName Test.CachingProxyService Get-YurunaProxyCAVerificationKey { $keys }.GetNewClosure()
        (Resolve-YurunaPinnedProxyCA -Pem $script:CAA -CacheHost '192.0.2.42').Reason | Should -Be 'statement-absent'
        Should -Invoke -ModuleName Test.CachingProxyService Get-YurunaProxyCAVerificationKey -Times 1 -Exactly
    }
    It 'loads real enrolled keys in a fresh guest-builder process: <Case>' -ForEach @(
        @{ Case = 'signed rotation'; StatementName = 'StatementB'; Accepted = $true; Reason = 'signed' }
        @{ Case = 'foreign signer'; StatementName = 'Foreign'; Accepted = $false; Reason = 'statement-key-not-enrolled' }
        @{ Case = 'missing statement'; StatementName = ''; Accepted = $false; Reason = 'pin-mismatch' }
        @{ Case = 'invalid enrolled key'; StatementName = 'StatementB'; Accepted = $false; Reason = 'pin-mismatch'; InvalidKey = $true }
    ) {
        $fixture = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $fixture
        $configPath = Join-Path $fixture 'test.config.yml'
        $publicKey = [Convert]::ToBase64String([byte[]]$script:Keys[$script:KeyID])
        if ($InvalidKey) { $publicKey = 'invalid-key-fixture-secret' }
        $configText = @{repositories=@{projectUrl='file:///operator/project.git';mirror=@{verificationPublicKeys=@($publicKey)}}} | ConvertTo-Json -Depth 8
        Set-Content -LiteralPath $configPath -Value $configText -NoNewline
        $script:PinA | ConvertTo-Json | Set-Content (Join-Path $fixture 'yuruna-caching-proxy-service.yml')
        Set-Content (Join-Path $fixture 'served.pem') $script:CAB -NoNewline
        $statement = switch ($StatementName) {
            'StatementB' { $script:StatementB }
            'Foreign' { ConvertTo-YurunaProxyCAStatement -SigningKeyBase64 $script:OtherKey -CAPem $script:CAB }
            default { '' }
        }
        Set-Content (Join-Path $fixture 'statement.json') $statement -NoNewline
        $childScript = Join-Path $fixture 'verify.ps1'
        @'
param($RepoRoot)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $RepoRoot 'test/modules/Test.CachingProxyService.psm1') -DisableNameChecking
$pem = Get-Content -Raw (Join-Path $env:YURUNA_RUNTIME_DIR 'served.pem')
$statement = [IO.File]::ReadAllText((Join-Path $env:YURUNA_RUNTIME_DIR 'statement.json'))
$diagnosticPath = Join-Path $env:YURUNA_RUNTIME_DIR 'key-load.log'
$verdict = Resolve-YurunaPinnedProxyCA -Pem $pem -CacheHost '192.0.2.42' -Statement $statement 6> $diagnosticPath
$keys = Get-YurunaProxyCAVerificationKey 6>> $diagnosticPath
@{keyCount=$keys.Count;verdict=$verdict;diagnostic=[IO.File]::ReadAllText($diagnosticPath)} | ConvertTo-Json -Depth 6 -Compress
'@ | Set-Content -LiteralPath $childScript
        $start = [Diagnostics.ProcessStartInfo]::new((Get-Process -ID $PID).Path)
        foreach ($arg in @('-NoProfile', '-File', $childScript, $script:RepoRoot)) { $start.ArgumentList.Add($arg) }
        $start.UseShellExecute = $false
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $start.Environment['YURUNA_CONFIG_PATH'] = $configPath
        $start.Environment['YURUNA_RUNTIME_DIR'] = $fixture
        $child = [Diagnostics.Process]::Start($start)
        try {
            $stdout = $child.StandardOutput.ReadToEndAsync()
            $stderr = $child.StandardError.ReadToEndAsync()
            $child.WaitForExit(120000) | Should -BeTrue
            $child.ExitCode | Should -Be 0 -Because $stderr.GetAwaiter().GetResult()
            $result = $stdout.GetAwaiter().GetResult() | ConvertFrom-Json -AsHashtable
            $result.keyCount | Should -Be $(if ($InvalidKey) { 0 } else { 1 })
            $result.verdict.Accepted | Should -Be $Accepted
            $result.verdict.Reason | Should -Be $Reason
            if (-not $Accepted) { $result.verdict.Pem | Should -Be $script:CAA }
            if ($InvalidKey) {
                $result.diagnostic | Should -Match 'YURUNA_PROXY_CA_KEY_LOAD_ERROR='
                $result.diagnostic | Should -Match '"stage":"key-validation"'
                $result.diagnostic | Should -Not -Match 'invalid-key-fixture-secret'
            } else { $result.diagnostic | Should -BeNullOrEmpty }
            [IO.File]::ReadAllText($configPath) | Should -BeExactly $configText
        } finally {
            if (-not $child.HasExited) { $child.Kill($true) }
            $child.Dispose()
        }
    }
    It 'seeds no CA it refused, persists none, and says why' {
        $savedEnvironment = Save-YurunaTestEnvironment -Name 'PIN_SERVED'
        $env:PIN_SERVED = $script:CAB
        try {
            Mock -ModuleName Test.CachingProxyService Get-CachingProxyServiceCAPem { $env:PIN_SERVED }
            Mock -ModuleName Test.CachingProxyService Get-CachingProxyServiceCAStatement { '' }
            $keys = $script:Keys; Mock -ModuleName Test.CachingProxyService Get-YurunaProxyCAVerificationKey { $keys }.GetNewClosure()
            Mock -ModuleName Test.CachingProxyService Save-CachingProxyServiceState { 'saved' }
            Mock -ModuleName Test.CachingProxyService Write-Warning { }
            $r = Get-CachingProxyServiceCACertBase64 -CacheCAUrl 'http://192.0.2.42/yuruna-squid-ca.crt' -CacheHost '192.0.2.42' -MaxAttempts 1
            $r.Refused | Should -BeTrue
            $r.Reason | Should -Be 'statement-absent'
            $r.CaCertBase64 | Should -Be ''
            $r.Exhausted | Should -BeFalse -Because 'the proxy answered; its CA was refused'
            Should -Invoke -ModuleName Test.CachingProxyService Save-CachingProxyServiceState -Times 0
            Should -Invoke -ModuleName Test.CachingProxyService Write-Warning -ParameterFilter { $Message -match 'yuruna-squid-ca\.sig\.json' }
        } finally { Restore-YurunaTestEnvironment -Saved $savedEnvironment }
    }
    It 'seeds and pins a CA the proxy''s builder signed' {
        $savedEnvironment = Save-YurunaTestEnvironment -Name 'PIN_SERVED', 'PIN_STATEMENT'
        $env:PIN_SERVED = $script:CAB
        $env:PIN_STATEMENT = $script:StatementB
        try {
            Mock -ModuleName Test.CachingProxyService Get-CachingProxyServiceCAPem { $env:PIN_SERVED }
            Mock -ModuleName Test.CachingProxyService Get-CachingProxyServiceCAStatement { $env:PIN_STATEMENT }
            $keys = $script:Keys; Mock -ModuleName Test.CachingProxyService Get-YurunaProxyCAVerificationKey { $keys }.GetNewClosure()
            Mock -ModuleName Test.CachingProxyService Save-CachingProxyServiceState { 'saved' }
            $r = Get-CachingProxyServiceCACertBase64 -CacheCAUrl 'http://192.0.2.42/yuruna-squid-ca.crt' -CacheHost '192.0.2.42' -MaxAttempts 1
            $r.Refused | Should -BeFalse
            $r.Reason | Should -Be 'signed'
            [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($r.CaCertBase64)) | Should -Be $script:CAB
            Should -Invoke -ModuleName Test.CachingProxyService Save-CachingProxyServiceState -Times 1 -Exactly
        } finally { Restore-YurunaTestEnvironment -Saved $savedEnvironment }
    }
    It 'sends a host download direct when the proxy''s CA is not trusted' {
        Import-Module (Join-Path $script:RepoRoot 'host/modules/Yuruna.HostDownload.psm1') -Force -DisableNameChecking
        $savedEnvironment = Save-YurunaTestEnvironment -Name 'PIN_SERVED'
        $env:PIN_SERVED = $script:CAB
        try {
            Mock -ModuleName Yuruna.HostDownload Test-CachingProxyServicePort { $true }
            Mock -ModuleName Yuruna.HostDownload Invoke-WebRequest { Set-Content -LiteralPath $OutFile -Value $env:PIN_SERVED -NoNewline }
            Mock -ModuleName Yuruna.HostDownload Get-CachingProxyServiceCAStatement { '' }
            Mock -ModuleName Yuruna.HostDownload Write-YurunaProxyCARefusal { }
            $keys = $script:Keys; Mock -ModuleName Test.CachingProxyService Get-YurunaProxyCAVerificationKey { $keys }.GetNewClosure()
            $before = @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter 'yuruna-squid-ca-*.pem' -ErrorAction SilentlyContinue).Count
            Get-CacheProxyForHostDownload -Uri 'https://example.invalid/image.iso' -ResolveCacheHostIP { '192.0.2.42' } | Should -BeNullOrEmpty
            Should -Invoke -ModuleName Yuruna.HostDownload Write-YurunaProxyCARefusal -Times 1 -Exactly
            @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter 'yuruna-squid-ca-*.pem' -ErrorAction SilentlyContinue).Count | Should -Be $before -Because 'the refused CA file is removed'
            $signingKey = $script:SigningKey; Mock -ModuleName Yuruna.HostDownload Get-CachingProxyServiceCAStatement { ConvertTo-YurunaProxyCAStatement -SigningKeyBase64 $signingKey -CAPem $env:PIN_SERVED }.GetNewClosure()
            $cfg = Get-CacheProxyForHostDownload -Uri 'https://example.invalid/image.iso' -ResolveCacheHostIP { '192.0.2.42' }
            $cfg.CaPemPath | Should -Not -BeNullOrEmpty -Because 'a signed CA is trusted for the download'
            Remove-Item -LiteralPath $cfg.CaPemPath -Force -ErrorAction SilentlyContinue
        } finally { Restore-YurunaTestEnvironment -Saved $savedEnvironment }
    }
    It '<Builder> stops with the source_integrity exit when it refuses the proxy CA' -ForEach @(
        @{ Builder = 'host/ubuntu.kvm/modules/New-UbuntuServerVM.ps1'; Result = 'ca' }
        @{ Builder = 'host/macos.utm/modules/New-UbuntuServerVM.ps1'; Result = 'ca' }
        @{ Builder = 'host/windows.hyper-v/modules/New-UbuntuServerVM.ps1'; Result = 'ca' }
        @{ Builder = 'host/ubuntu.kvm/guest.download-agent-service/New-VM.ps1'; Result = 'cacheCa' }
        @{ Builder = 'host/macos.utm/guest.download-agent-service/New-VM.ps1'; Result = 'cacheCa' }
        @{ Builder = 'host/windows.hyper-v/guest.download-agent-service/New-VM.ps1'; Result = 'cacheCa' }
    ) {
        $text = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot $Builder)
        $text | Should -Match ('(?s)\$' + $Result + ' = Get-CachingProxyServiceCACertBase64 .*?if \(\$' + $Result + '\.Refused\) \{.*?-ErrorAction Continue\s+exit \(Get-YurunaSourceIntegrityExitCode\)')
    }
    It 'publishes the statement a proxy builder signed, only beside the CA it names' {
        $seed = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'host/vmconfig/caching-proxy-service.base.user-data')
        $seed | Should -Match "path: /etc/yuruna/bump-ca/ca\.sig\.json[^\n]*\n(?:\s+\S[^\n]*\n){3}\s+content: 'YURUNA_PROXY_CA_STATEMENT_BASE64_PLACEHOLDER'"
        $seed | Should -Match ([regex]::Escape('cmp -s /etc/squid/ssl_cert/ca.pem /etc/yuruna/bump-ca/ca.pem; then install -m 0644 /etc/yuruna/bump-ca/ca.sig.json /var/www/html/yuruna-squid-ca.sig.json'))
        foreach ($platform in 'ubuntu.kvm', 'macos.utm', 'windows.hyper-v') {
            $builder = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot "host/$platform/guest.caching-proxy-service/New-VM.ps1")
            $builder | Should -Match 'ConvertTo-YurunaProxyCAStatement -SigningKeyBase64 \(\[string\]\$gitMirrorSeed\.SigningKeyBase64\) -CAPem \$bumpCA\.CertPem'
            $builder | Should -Match 'YURUNA_PROXY_CA_STATEMENT_BASE64_PLACEHOLDER = \$proxyCAStatementB64'
        }
    }
}

Describe 'legacy proxy CA retrieval keeps the VM key private and checks its pin' {
    BeforeAll {
        Import-Module (Join-Path $script:RepoRoot 'test/modules/Test.Ssh.psm1') -Global -DisableNameChecking
        $script:LegacyPair = Get-YurunaBumpCA -Create -HomePath (Join-Path $TestDrive 'legacy-ssh') -Confirm:$false
    }
    BeforeEach {
        $script:SavedLegacyEnvironment = Save-YurunaTestEnvironment -Name 'LEGACY_CA_OUTPUT'
        $env:LEGACY_CA_OUTPUT = $script:LegacyPair.CertPem + $script:LegacyPair.KeyPem
        Mock -ModuleName Test.CachingProxyService Invoke-GuestSsh { @{success=$true;output=$env:LEGACY_CA_OUTPUT} }
        Mock -ModuleName Test.CachingProxyService Read-CachingProxyServiceState { @{} }
    }
    AfterEach { Restore-YurunaTestEnvironment -Saved $script:SavedLegacyEnvironment }
    It 'retrieves the pair through a bounded explicit local-VM address without logging the key' {
        $pair = Get-CachingProxyServiceLegacyCA -VMName owned-proxy -Address '192.0.2.42' -InformationVariable info
        Get-YurunaCertificateSha256 $pair.CertPem | Should -BeExactly $script:LegacyPair.Sha256
        $pair.KeyPem | Should -BeExactly $script:LegacyPair.KeyPem
        ($info -join "`n") | Should -Not -Match 'PRIVATE KEY'
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-GuestSsh -Times 1 -ParameterFilter {
            $ResolvedAddress -eq '192.0.2.42' -and $VMName -eq 'owned-proxy' -and $TimeoutSeconds -eq 20 -and $AddressWaitSeconds -eq 0 -and
            $User -eq 'caching-proxy-service-admin' -and $Command -eq 'sudo -n cat /etc/squid/ssl_cert/ca.pem /etc/squid/ssl_cert/ca.key'
        }
    }
    It 'rejects a pair whose certificate differs from the recorded pin' {
        Mock -ModuleName Test.CachingProxyService Read-CachingProxyServiceState { @{caCertSourceHost='192.0.2.42';caCertSha256=('0'*64)} }
        { Get-CachingProxyServiceLegacyCA -VMName owned-proxy -Address '192.0.2.42' } | Should -Throw '*migration-pin-mismatch*'
    }
    It 'accepts the recorded certificate pin for this VM' {
        $sha = $script:LegacyPair.Sha256
        Mock -ModuleName Test.CachingProxyService Read-CachingProxyServiceState { @{caCertSourceHost='192.0.2.42';caCertSha256=$sha} }.GetNewClosure()
        (Get-CachingProxyServiceLegacyCA -VMName owned-proxy -Address '192.0.2.42').CertPem | Should -BeExactly $script:LegacyPair.CertPem
    }
    It 'does not expose SSH output when retrieval fails' {
        Mock -ModuleName Test.CachingProxyService Invoke-GuestSsh { @{success=$false;output='PRIVATE KEY sentinel'} }
        { Get-CachingProxyServiceLegacyCA -VMName owned-proxy -Address '192.0.2.42' } | Should -Throw '*migration-read-failed*'
    }
    It 'rejects incomplete SSH output: <Missing>' -ForEach @(@{Missing='certificate'},@{Missing='key'}) {
        $env:LEGACY_CA_OUTPUT = if ($Missing -eq 'certificate') { $script:LegacyPair.KeyPem } else { $script:LegacyPair.CertPem }
        { Get-CachingProxyServiceLegacyCA -VMName owned-proxy -Address '192.0.2.42' } | Should -Throw '*migration-pair-missing*'
    }
}

Describe 'rebuild recovery enrolls verified CA signing trust through host control' {
    BeforeAll {
        $script:RepairKeyPath = Join-Path $TestDrive 'public-key.json'
        @{keyId=$script:KeyID;publicKey=[Convert]::ToBase64String($script:Keys[$script:KeyID])} | ConvertTo-Json | Set-Content $script:RepairKeyPath
        $script:RepairHost = @{hostId=('a'*32);baseUrl='http://192.0.2.7:8080'}
        Import-Module (Join-Path $PSScriptRoot 'Test.ConfigServiceSync.psm1') -Global -DisableNameChecking
        $script:BuilderTag = Get-YurunaControlTag -Token 'fixture'
        # Each host's lines are catalog messages; the operator locale is pinned
        # so they read in the en-US text these tests match.
        $script:OperatorModule = Get-Module Yuruna.Globalization
        $script:PreviousOperatorContext = & $script:OperatorModule { $script:OperatorContext }
        $null = Get-YurunaOperatorLocale
        & $script:OperatorModule { $script:OperatorContext = New-LocaleContext -ConfigLanguage 'en-US' -ProcessCulture 'en-US' }
        # The error a host service's control gate answers a write with: an HTTP
        # status and, for a control refusal, the reason in the reply body. The
        # request and reply texts stand for secrets no report may carry.
        function New-ControlRefusal {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Builds an in-memory error record.')]
            param([string]$Reason, [int]$Status = 403)
            $failure = [Exception]::new('fixture-secret-request-header')
            $failure | Add-Member -NotePropertyName Response -NotePropertyValue @{StatusCode=$Status}
            $record = [Management.Automation.ErrorRecord]::new($failure, 'fixture-refused', [Management.Automation.ErrorCategory]::PermissionDenied, $null)
            if ($Reason) { $record.ErrorDetails = [Management.Automation.ErrorDetails]::new((@{reason=$Reason;error='fixture-secret-response'} | ConvertTo-Json -Compress)) }
            return $record
        }
    }
    AfterAll { & $script:OperatorModule { param($Previous) $script:OperatorContext = $Previous } $script:PreviousOperatorContext }
    BeforeEach {
        $script:SavedRepairEnvironment = Save-YurunaTestEnvironment -Name 'CA_REPAIR_DOC'
        $env:CA_REPAIR_DOC = Join-Path $TestDrive 'remote-config.json'
        Mock -ModuleName Test.CachingProxyService Save-CachingProxyServiceState { throw 'pins must not be removed' }
        @{repositories=@{projectUrl='file:///operator/project.git';mirror=@{mode='off';url='http://other-mirror';verificationPublicKeys=@()}};vmStart=@{cachingProxyIPAddress='192.0.2.42'};custom='keep'} | ConvertTo-Json -Depth 12 | Set-Content $env:CA_REPAIR_DOC
        $pem = $script:CAB; Mock -ModuleName Test.CachingProxyService Get-CachingProxyServiceCAPem { $pem }.GetNewClosure()
        $stmt = $script:StatementB; Mock -ModuleName Test.CachingProxyService Get-CachingProxyServiceCAStatement { $stmt }.GetNewClosure()
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod {
            if ($Method -eq 'POST') {
                Copy-Item $env:CA_REPAIR_DOC ($env:CA_REPAIR_DOC+'.backup')
                Set-Content $env:CA_REPAIR_DOC $Body
                return @{ok=$true}
            }
            return (Get-Content -Raw $env:CA_REPAIR_DOC | ConvertFrom-Json -AsHashtable)
        }
    }
    AfterEach { Restore-YurunaTestEnvironment -Saved $script:SavedRepairEnvironment }
    It 'keeps operator settings and existing pins, reports the replacement before writing, and verifies enrollment' {
        $before = Get-Content -Raw $env:CA_REPAIR_DOC
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false -InformationVariable reports
        $result.Success | Should -BeTrue
        $disk = Get-Content -Raw $env:CA_REPAIR_DOC | ConvertFrom-Json -AsHashtable
        $disk.repositories.projectUrl | Should -BeExactly 'file:///operator/project.git'
        $disk.repositories.mirror.mode | Should -BeExactly 'off'
        $disk.repositories.mirror.url | Should -BeExactly 'http://other-mirror'
        $disk.custom | Should -BeExactly 'keep'
        @($disk.repositories.mirror.verificationPublicKeys).Count | Should -Be 1
        Get-Content -Raw ($env:CA_REPAIR_DOC+'.backup') | Should -BeExactly $before
        ($reports -join "`n") | Should -Match 'repositories.mirror.verificationPublicKeys:.*->'
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 1 -ParameterFilter {
            $Method -eq 'POST' -and -not $Headers.ContainsKey('If-Match') -and $Headers['X-Yuruna'] -eq '1' -and $Headers['X-Yuruna-Control'] -match ('\.'+('a'*32)+'\.')
        }
        Should -Invoke -ModuleName Test.CachingProxyService Save-CachingProxyServiceState -Times 0
    }
    It 'rebases enrollment on a freshly read document after a 409' {
        $script:RepairReadCount = 0
        $script:RepairPostHeaders = [Collections.Generic.List[hashtable]]::new()
        $script:RepairConflict = New-ControlRefusal -Reason 'config_revision_conflict' -Status 409
        Mock -ModuleName Test.CachingProxyService Get-CachingProxyEnrollmentConfig {
            $script:RepairReadCount++
            @{ Document = (Get-Content -Raw $env:CA_REPAIR_DOC | ConvertFrom-Json -AsHashtable)
                ETag = '"revision-' + $script:RepairReadCount + '"' }
        }
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod {
            $script:RepairPostHeaders.Add($Headers)
            if ($script:RepairPostHeaders.Count -eq 1) {
                $concurrent = Get-Content -Raw $env:CA_REPAIR_DOC | ConvertFrom-Json -AsHashtable
                $concurrent.custom = 'edited by operator'
                $concurrent | ConvertTo-Json -Depth 12 | Set-Content $env:CA_REPAIR_DOC
                throw $script:RepairConflict
            }
            Set-Content $env:CA_REPAIR_DOC $Body
            @{ ok = $true }
        } -ParameterFilter { $Method -eq 'POST' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false
        $result.Hosts[0].Reason | Should -BeExactly 'enrolled'
        $script:RepairPostHeaders.Count | Should -Be 2
        $script:RepairPostHeaders[0]['If-Match'] | Should -BeExactly '"revision-1"'
        $script:RepairPostHeaders[1]['If-Match'] | Should -BeExactly '"revision-2"'
        $script:RepairPostHeaders[1]['X-Yuruna-Control'] | Should -Not -BeExactly $script:RepairPostHeaders[0]['X-Yuruna-Control']
        $disk = Get-Content -Raw $env:CA_REPAIR_DOC | ConvertFrom-Json -AsHashtable
        $disk.custom | Should -BeExactly 'edited by operator'
        @($disk.repositories.mirror.verificationPublicKeys) | Should -HaveCount 1
    }

    It 'records an exhausted revision conflict without another write' {
        $script:RepairConflict = New-ControlRefusal -Reason 'config_revision_conflict' -Status 409
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { throw $script:RepairConflict } -ParameterFilter { $Method -eq 'POST' }
        $before = Get-Content -Raw $env:CA_REPAIR_DOC
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false
        $result.Success | Should -BeFalse
        $result.Hosts[0].Reason | Should -BeExactly 'config_revision_conflict'
        $result.Hosts[0].HttpStatus | Should -Be 409
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 3 -Exactly -ParameterFilter { $Method -eq 'POST' }
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 3 -Exactly -ParameterFilter { $Method -ne 'POST' }
        Get-Content -Raw $env:CA_REPAIR_DOC | Should -BeExactly $before
    }

    It 'is idempotent after successful recovery' {
        $null = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false
        $before = Get-Content -Raw $env:CA_REPAIR_DOC
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false
        $result.Success | Should -BeTrue
        Get-Content -Raw $env:CA_REPAIR_DOC | Should -BeExactly $before
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 1 -ParameterFilter { $Method -eq 'POST' }
    }
    It 'writes nothing for a statement naming another CA' {
        $stmt = $script:StatementA; Mock -ModuleName Test.CachingProxyService Get-CachingProxyServiceCAStatement { $stmt }.GetNewClosure()
        { Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false } | Should -Throw
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 0
    }
    It 'writes nothing for an invalid public export' {
        $path = Join-Path $TestDrive 'wrong-key.json'
        @{keyId=('0'*64);publicKey=[Convert]::ToBase64String($script:Keys[$script:KeyID])} | ConvertTo-Json | Set-Content $path
        { Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $path -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false } | Should -Throw
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 0
    }
    It 'reports an unreachable host and still repairs another host' {
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { throw 'connection refused' } -ParameterFilter { $Uri -like '*192.0.2.8*' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @(@{hostId=('b'*32);baseUrl='http://192.0.2.8:8080'},$script:RepairHost) -ControlToken fixture -Confirm:$false
        $result.Success | Should -BeFalse
        @($result.Hosts | Where-Object Success).Count | Should -Be 1
        @($result.Hosts | Where-Object { -not $_.Success }).Count | Should -Be 1
    }
    It 'reports safe control-refusal reasons without exposing response or request secrets: <Refusal>' -ForEach @(
        @{Refusal='proof-invalid';Expected='proof-invalid'}
        @{Refusal='fixture-secret-reason';Expected=''}
    ) {
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod {
            $failure = [Exception]::new('fixture-secret-request-header')
            $failure | Add-Member -NotePropertyName Response -NotePropertyValue @{StatusCode=403}
            $record = [Management.Automation.ErrorRecord]::new($failure, 'fixture-forbidden', [Management.Automation.ErrorCategory]::PermissionDenied, $null)
            $record.ErrorDetails = [Management.Automation.ErrorDetails]::new((@{reason=$Refusal;error='fixture-secret-response'} | ConvertTo-Json -Compress))
            throw $record
        } -ParameterFilter { $Method -eq 'POST' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false -WarningVariable warnings
        $result.Success | Should -BeFalse
        $result.Hosts[0].HttpStatus | Should -Be 403
        $result.Hosts[0].ControlReason | Should -BeExactly $Expected
        if ($Expected) { ($warnings -join ' ') | Should -Match $Expected }
        ($warnings -join ' ') | Should -Not -Match 'fixture-secret'
    }

    It 'does not enroll hosts configured to use another proxy' {
        $doc = Get-Content -Raw $env:CA_REPAIR_DOC | ConvertFrom-Json -AsHashtable
        $doc.vmStart.cachingProxyIPAddress = '192.0.2.99'
        $doc | ConvertTo-Json -Depth 12 | Set-Content $env:CA_REPAIR_DOC
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false
        $result.Hosts[0].Reason | Should -BeExactly 'other-proxy'
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 0 -ParameterFilter { $Method -eq 'POST' }
    }
    It 'previews enrollment without writing' {
        $null = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -WhatIf
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 0 -ParameterFilter { $Method -eq 'POST' }
    }
    It 'detects a host that acknowledged a write without persisting enrollment' {
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { @{ok=$true} } -ParameterFilter { $Method -eq 'POST' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false
        $result.Success | Should -BeFalse
        $result.Hosts[0].Reason | Should -BeExactly 'host-config-verification'
    }
    It 'detects a host that refused the configuration update' {
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { @{ok=$false} } -ParameterFilter { $Method -eq 'POST' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false
        $result.Success | Should -BeFalse
        $result.Hosts[0].Reason | Should -BeExactly 'host-config-write'
    }
    It 'does not claim recovery for an empty inventory' {
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @() -ControlToken fixture -Confirm:$false
        $result.Success | Should -BeFalse
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 0
    }
    It 'preserves previously enrolled keys when adding the builder key' {
        $doc = Get-Content -Raw $env:CA_REPAIR_DOC | ConvertFrom-Json -AsHashtable
        $other = [Security.Cryptography.RSA]::Create(3072)
        try { $oldKey = [Convert]::ToBase64String($other.ExportSubjectPublicKeyInfo()) } finally { $other.Dispose() }
        $doc.repositories.mirror.verificationPublicKeys = @($oldKey)
        $doc | ConvertTo-Json -Depth 12 | Set-Content $env:CA_REPAIR_DOC
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false
        $result.Success | Should -BeTrue
        $disk = Get-Content -Raw $env:CA_REPAIR_DOC | ConvertFrom-Json -AsHashtable
        $disk.repositories.mirror.verificationPublicKeys | Should -Contain $oldKey
        @($disk.repositories.mirror.verificationPublicKeys).Count | Should -Be 2
    }

    It 'reports an empty enrolled list as [] and the new list as the builder key alone' {
        $null = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false -InformationVariable reports
        $lines = @($reports | ForEach-Object { "$_" })
        @($lines | Where-Object { $_ -match "^a{32} repositories\.mirror\.verificationPublicKeys: \[\] -> \[$($script:KeyID)\] \(requested at http://192\.0\.2\.7:8080;" }) | Should -HaveCount 1
        ($lines -join "`n") | Should -Not -Match '\[,|,\]|,,'
    }
    It 'lists <Count> enrolled key ids and then the builder key id' -ForEach @(@{ Count = 1 }, @{ Count = 2 }) {
        $doc = Get-Content -Raw $env:CA_REPAIR_DOC | ConvertFrom-Json -AsHashtable
        $enrolled = @(foreach ($n in 1..$Count) { $rsa = [Security.Cryptography.RSA]::Create(3072); try { [Convert]::ToBase64String($rsa.ExportSubjectPublicKeyInfo()) } finally { $rsa.Dispose() } })
        $doc.repositories.mirror.verificationPublicKeys = $enrolled
        $doc | ConvertTo-Json -Depth 12 | Set-Content $env:CA_REPAIR_DOC
        $ids = @($enrolled | ForEach-Object { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Convert]::FromBase64String($_))).ToLowerInvariant() })
        $null = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false -InformationVariable reports
        ($reports -join "`n") | Should -Match ([regex]::Escape("[$($ids -join ',')] -> [$($ids -join ','),$($script:KeyID)] (requested at http://192.0.2.7:8080;"))
        ($reports -join "`n") | Should -Not -Match '\[,|,\]|,,'
    }
    It 'reports the requested change before the write and the retained version after it' {
        $script:RepairOrder = [Collections.Generic.List[string]]::new()
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod {
            if ($Method -eq 'POST') { $script:RepairOrder.Add('write'); Set-Content $env:CA_REPAIR_DOC $Body; return @{ok=$true} }
            return (Get-Content -Raw $env:CA_REPAIR_DOC | ConvertFrom-Json -AsHashtable)
        }
        Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false 6>&1 |
            Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { $script:RepairOrder.Add("$_") }
        $requested = @($script:RepairOrder).IndexOf(@($script:RepairOrder | Where-Object { $_ -match 'verificationPublicKeys: \[\] -> ' })[0])
        $enrolled = @($script:RepairOrder | Where-Object { $_ -match 'enrolled proxy CA trust' })
        $requested | Should -BeLessThan @($script:RepairOrder).IndexOf('write')
        $enrolled | Should -HaveCount 1
        @($script:RepairOrder).IndexOf($enrolled[0]) | Should -BeGreaterThan @($script:RepairOrder).IndexOf('write')
        $enrolled[0] | Should -Match ([regex]::Escape('The host kept the previous version in its configuration history.'))
    }
    It 'states that a host which refused the write kept its file, and leaves the file as it was' {
        $before = Get-Content -Raw $env:CA_REPAIR_DOC
        $refusal = New-ControlRefusal -Reason 'proof-invalid'
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { throw $refusal }.GetNewClosure() -ParameterFilter { $Method -eq 'POST' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false -WarningVariable warnings -InformationVariable reports
        $result.Hosts[0].Cause | Should -BeExactly 'control-refused'
        @($warnings) | Should -HaveCount 1
        "$($warnings[0])" | Should -Match ([regex]::Escape(('a'*32) + ' refused the proxy CA trust change at http://192.0.2.7:8080 (host-config-write; HTTP 403; control=proof-invalid); its test.config.yml is unchanged.'))
        ($reports -join "`n") | Should -Not -Match ([regex]::Escape('The host kept the previous version in its configuration history.'))
        Get-Content -Raw $env:CA_REPAIR_DOC | Should -BeExactly $before
    }
    It 'says no change was requested from a host that did not answer the read' {
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { throw 'connection refused' } -ParameterFilter { $Uri -like '*192.0.2.8*' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @(@{hostId=('b'*32);baseUrl='http://192.0.2.8:8080'}) -ControlToken fixture -Confirm:$false -WarningVariable warnings -InformationVariable reports
        $result.Hosts[0].Cause | Should -BeExactly 'unreachable'
        "$($warnings[0])" | Should -Match ('^b{32}: no proxy CA trust change was requested at http://192\.0\.2\.8:8080 \(host-config-read\); that host''s test\.config\.yml is unchanged\.')
        "$($warnings[0])" | Should -Match ([regex]::Escape('pwsh test/service/Start-HostService.ps1'))
        "$($warnings[0])" | Should -Not -Match 'HTTP 0|control=|\(\)'
        @($reports | Where-Object { "$_" -match '^b{32} repositories' }) | Should -HaveCount 0
    }
    It 'calls the change unconfirmed when <Case>' -ForEach @(
        @{ Case = 'the host acknowledged it without persisting it'; Ok = $true; Stage = 'host-config-verification' }
        @{ Case = 'the host answered the write without ok'; Ok = $false; Stage = 'host-config-write' }
    ) {
        $ok = $Ok
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { @{ok=$ok} }.GetNewClosure() -ParameterFilter { $Method -eq 'POST' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false -WarningVariable warnings
        $result.Hosts[0].Reason | Should -BeExactly $Stage
        $result.Hosts[0].Cause | Should -BeExactly 'unconfirmed'
        "$($warnings[0])" | Should -Match ([regex]::Escape("is unconfirmed ($Stage); that host's test.config.yml may not hold the new key."))
        "$($warnings[0])" | Should -Not -Match 'unchanged'
    }
    It 'reports an HTTP <Status> refusal of the write as unchanged and points at that host''s log' -ForEach @(
        @{ Status = 400 }, @{ Status = 413 }, @{ Status = 500 }, @{ Status = 503 }
    ) {
        $refusal = New-ControlRefusal -Reason '' -Status $Status
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { throw $refusal }.GetNewClosure() -ParameterFilter { $Method -eq 'POST' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false -WarningVariable warnings
        $result.Hosts[0].Cause | Should -BeExactly 'service-error'
        "$($warnings[0])" | Should -Match ([regex]::Escape("(host-config-write; HTTP $Status); its test.config.yml is unchanged."))
        "$($warnings[0])" | Should -Match ([regex]::Escape('test/status/runtime/server.err'))
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 0 -Exactly -ParameterFilter { "$Uri" -like '*/control/control-status' }
    }
    It 'names a key mismatch from the control-status tag and gives the Set-LabToken step on that host' {
        $refusal = New-ControlRefusal -Reason 'proof-invalid'
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { throw $refusal }.GetNewClosure() -ParameterFilter { $Method -eq 'POST' }
        $otherTag = Get-YurunaControlTag -Token 'fixture-other-key'
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { @{ok=$true;hostId=('a'*32);tokenConfigured=$true;tokenTag=$otherTag;utcNow=[datetime]::UtcNow} }.GetNewClosure() -ParameterFilter { "$Uri" -like '*/control/control-status' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false -WarningVariable warnings
        $result.Hosts[0].Cause | Should -BeExactly 'key-mismatch'
        $text = "$($warnings[0])"
        $text | Should -Match ([regex]::Escape('pwsh test/lab/Set-LabToken.ps1 -LabToken <code> -CachingProxyService 192.0.2.42 -BounceHostService'))
        # The retry names each start that rebuilds the proxy and repeats
        # recovery; a setup re-run adopts the healthy proxy instead.
        $text | Should -Match ([regex]::Escape('pwsh test/lab/Start-Syzygy.ps1'))
        $text | Should -Match ([regex]::Escape('pwsh test/service/Start-CachingProxyServiceVM.ps1'))
        ([regex]::Matches($text, 'Set-LabToken\.ps1')).Count | Should -Be 1
        $text | Should -Not -Match ([regex]::Escape($otherTag))
        $text | Should -Not -Match ([regex]::Escape($script:BuilderTag))
        $text | Should -Not -Match 'fixture'
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 1 -Exactly -ParameterFilter {
            "$Uri" -ceq 'http://192.0.2.7:8080/control/control-status' -and $NoProxy -and $MaximumRedirection -eq 0 -and $TimeoutSec -gt 0 -and $TimeoutSec -le 5
        }
    }
    # The proxy build refuses a builder key with whitespace or a quote inside
    # it and bakes none, so that proxy shows no Lab token: the step is on this
    # builder, and no host is sent to fetch a token from it.
    It 'sends the operator to this builder''s vault when its own key holds <Case>' -ForEach @(
        @{ Case = 'quotes, refused as invalid'; Token = "'fixture'"; Secret = 'fixture'; Reason = 'proof-invalid'; Cause = 'key-mismatch' }
        @{ Case = 'a space, refused by a host without a key'; Token = 'fix ture'; Secret = 'fix ture'; Reason = 'host-token-missing'; Cause = 'key-missing' }
    ) {
        $refusal = New-ControlRefusal -Reason $Reason
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { throw $refusal }.GetNewClosure() -ParameterFilter { $Method -eq 'POST' }
        $hostTag = Get-YurunaControlTag -Token 'fixture'
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { @{ok=$true;hostId=('a'*32);tokenConfigured=$true;tokenTag=$hostTag;utcNow=[datetime]::UtcNow} }.GetNewClosure() -ParameterFilter { "$Uri" -like '*/control/control-status' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken $Token -Confirm:$false -WarningVariable warnings
        $result.Hosts[0].Cause | Should -BeExactly $Cause
        @($warnings) | Should -HaveCount 1
        $text = "$($warnings[0])"
        $text | Should -Match ([regex]::Escape("This builder's own internal authentication key was refused because it contains whitespace or a quote character"))
        $text | Should -Match ([regex]::Escape('pwsh test/service/Start-CachingProxyServiceVM.ps1'))
        $text | Should -Not -Match 'Set-LabToken|Lab token on this proxy'
        $text | Should -Not -Match ([regex]::Escape($Secret))
    }
    It 'maps a host without a key to the same Set-LabToken step without reading its control status' {
        $refusal = New-ControlRefusal -Reason 'host-token-missing'
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { throw $refusal }.GetNewClosure() -ParameterFilter { $Method -eq 'POST' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false -WarningVariable warnings
        $result.Hosts[0].Cause | Should -BeExactly 'key-missing'
        "$($warnings[0])" | Should -Match ([regex]::Escape('pwsh test/lab/Set-LabToken.ps1 -LabToken <code> -CachingProxyService 192.0.2.42 -BounceHostService'))
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 0 -Exactly -ParameterFilter { "$Uri" -like '*/control/control-status' }
    }
    It 'names a host whose host service answers with another host id' {
        $refusal = New-ControlRefusal -Reason 'proof-invalid'
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { throw $refusal }.GetNewClosure() -ParameterFilter { $Method -eq 'POST' }
        $tag = $script:BuilderTag
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { @{hostId=('b'*32);tokenConfigured=$true;tokenTag=$tag;utcNow=[datetime]::UtcNow} }.GetNewClosure() -ParameterFilter { "$Uri" -like '*/control/control-status' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false -WarningVariable warnings
        $result.Hosts[0].Cause | Should -BeExactly 'identity-mismatch'
        "$($warnings[0])" | Should -Match ('host id b{32}, not a{32}')
        "$($warnings[0])" | Should -Match ([regex]::Escape('pwsh test/service/Start-HostService.ps1 -Restart'))
    }
    It 'never prints a host id the status reply gives in another shape' {
        $refusal = New-ControlRefusal -Reason 'proof-invalid'
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { throw $refusal }.GetNewClosure() -ParameterFilter { $Method -eq 'POST' }
        $tag = $script:BuilderTag
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { @{hostId="fixture-secret-id$([char]27)[31m";tokenConfigured=$true;tokenTag=$tag;utcNow=[datetime]::UtcNow} }.GetNewClosure() -ParameterFilter { "$Uri" -like '*/control/control-status' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false -WarningVariable warnings
        $result.Hosts[0].Cause | Should -BeExactly 'control-refused'
        ($warnings -join ' ') | Should -Not -Match 'fixture-secret'
        ($warnings -join ' ') | Should -Not -Match ([regex]::Escape([string][char]27))
    }
    It 'names clock skew only past the proof window: <Case>' -ForEach @(
        @{ Case = '30 min behind, refused as invalid'; Reason = 'proof-invalid'; Minutes = -30; AsText = $false; Expected = 'clock-skew' }
        @{ Case = '10 min ahead, refused as expired'; Reason = 'proof-expired'; Minutes = 10; AsText = $false; Expected = 'clock-skew' }
        @{ Case = '10 min ahead as reply text, refused as expired'; Reason = 'proof-expired'; Minutes = 10; AsText = $true; Expected = 'clock-skew' }
        @{ Case = '5 min ahead, refused as invalid'; Reason = 'proof-invalid'; Minutes = 5; AsText = $false; Expected = 'control-refused' }
        @{ Case = '5 min behind, refused as invalid'; Reason = 'proof-invalid'; Minutes = -5; AsText = $false; Expected = 'control-refused' }
    ) {
        $refusal = New-ControlRefusal -Reason $Reason
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { throw $refusal }.GetNewClosure() -ParameterFilter { $Method -eq 'POST' }
        $tag = $script:BuilderTag
        $clock = [datetime]::UtcNow.AddMinutes($Minutes)
        $reported = if ($AsText) { $clock.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture) } else { $clock }
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { @{hostId=('a'*32);tokenConfigured=$true;tokenTag=$tag;utcNow=$reported} }.GetNewClosure() -ParameterFilter { "$Uri" -like '*/control/control-status' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false -WarningVariable warnings
        $result.Hosts[0].Cause | Should -BeExactly $Expected
        if ($Expected -eq 'clock-skew') {
            "$($warnings[0])" | Should -Match ([regex]::Escape("That host's clock reads $($clock.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture))"))
        } else {
            "$($warnings[0])" | Should -Match 'could not tell why'
        }
    }
    It 'falls back to the comparison by hand when the control status <Case>' -ForEach @(
        @{ Case = 'does not answer'; Throws = $true }
        @{ Case = 'answers without those fields'; Throws = $false }
    ) {
        $refusal = New-ControlRefusal -Reason 'proof-invalid'
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { throw $refusal }.GetNewClosure() -ParameterFilter { $Method -eq 'POST' }
        if ($Throws) { Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { throw 'fixture: route not served' } -ParameterFilter { "$Uri" -like '*/control/control-status' } }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false -WarningVariable warnings
        $result.Hosts[0].Cause | Should -BeExactly 'control-refused'
        "$($warnings[0])" | Should -Match ([regex]::Escape('/control/control-status reply shows hostId ' + ('a'*32)))
        "$($warnings[0])" | Should -Not -Match 'fixture: route'
    }
    It 'reads no control status for a host that accepted the write' {
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false
        $result.Success | Should -BeTrue
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 0 -Exactly -ParameterFilter { "$Uri" -like '*/control/control-status' }
    }
    It 'fails a host whose enrolled <Case> at host-config-check, before any write' -ForEach @(
        @{ Case = 'key is shorter than 3072 bits'; Short = $true }
        @{ Case = 'key is not base64'; Short = $false }
    ) {
        $doc = Get-Content -Raw $env:CA_REPAIR_DOC | ConvertFrom-Json -AsHashtable
        $value = 'not*base64'
        if ($Short) { $rsa = [Security.Cryptography.RSA]::Create(2048); try { $value = [Convert]::ToBase64String($rsa.ExportSubjectPublicKeyInfo()) } finally { $rsa.Dispose() } }
        $doc.repositories.mirror.verificationPublicKeys = @($value)
        $doc | ConvertTo-Json -Depth 12 | Set-Content $env:CA_REPAIR_DOC
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false -WarningVariable warnings
        $result.Hosts[0].Reason | Should -BeExactly 'host-config-check'
        $result.Hosts[0].Cause | Should -BeExactly 'config-unreadable'
        "$($warnings[0])" | Should -Match 'no proxy CA trust change was requested at http://192\.0\.2\.7:8080 \(host-config-check\)'
        "$($warnings[0])" | Should -Match 'shorter than 3072 bits'
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 0 -ParameterFilter { $Method -eq 'POST' }
    }
    It 'reports an invalid inventory row with no next step and asks it nothing' {
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @(@{hostId='not-a-host-id';baseUrl='http://192.0.2.9:8080'}) -ControlToken fixture -Confirm:$false -WarningVariable warnings
        $result.Hosts[0].Cause | Should -BeExactly 'record-invalid'
        "$($warnings[0])" | Should -Match 'no proxy CA trust change was requested at http://192\.0\.2\.9:8080 \(host-record\); that host''s test\.config\.yml is unchanged\.$'
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 0
    }
    It 'counts the hosts by outcome in its closing line' {
        $base = @{repositories=@{mirror=@{verificationPublicKeys=@()}};vmStart=@{cachingProxyIPAddress=''}}
        $script:CountDocs = @{
            '192.0.2.11' = ($base | ConvertTo-Json -Depth 8)
            '192.0.2.12' = (@{repositories=@{mirror=@{verificationPublicKeys=@([Convert]::ToBase64String($script:Keys[$script:KeyID]))}}} | ConvertTo-Json -Depth 8)
            '192.0.2.13' = (@{vmStart=@{cachingProxyIPAddress='192.0.2.99'}} | ConvertTo-Json -Depth 8)
            '192.0.2.14' = ($base | ConvertTo-Json -Depth 8)
        }
        $script:CountRefusal = New-ControlRefusal -Reason 'proof-invalid'
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod {
            $address = ([uri]$Uri).Host
            if ("$Uri" -like '*/control/control-status') { throw 'fixture: route not served' }
            if ($Method -eq 'POST') {
                if ($address -eq '192.0.2.14') { throw $script:CountRefusal }
                $script:CountDocs[$address] = $Body
                return @{ok=$true}
            }
            return ($script:CountDocs[$address] | ConvertFrom-Json -AsHashtable)
        }
        $rows = @('11', '12', '13', '14' | ForEach-Object { @{hostId=($_ * 16);baseUrl="http://192.0.2.$($_):8080"} })
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord $rows -ControlToken fixture -Confirm:$false -InformationVariable reports -WarningVariable warnings
        @($result.Hosts.Reason) | Should -Be @('enrolled', 'already-enrolled', 'other-proxy', 'host-config-write')
        "$($reports[-1])" | Should -BeExactly 'proxy CA recovery: 4 checked, 1 enrolled, 1 already enrolled, 1 using another proxy, 0 previewed, 1 failed.'
        @($warnings) | Should -HaveCount 1
    }
    It 'counts a previewed host as previewed' {
        $null = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -WhatIf -InformationVariable reports
        "$($reports[-1])" | Should -BeExactly 'proxy CA recovery: 1 checked, 0 enrolled, 0 already enrolled, 0 using another proxy, 1 previewed, 0 failed.'
    }
    It 'gives each of two refusing hosts one warning with one next step, and counts them once' {
        $base = @{repositories=@{mirror=@{verificationPublicKeys=@()}};vmStart=@{cachingProxyIPAddress=''}}
        $script:CountDocs = @{ '192.0.2.21' = ($base | ConvertTo-Json -Depth 8); '192.0.2.22' = ($base | ConvertTo-Json -Depth 8); '192.0.2.23' = ($base | ConvertTo-Json -Depth 8) }
        $script:CountRefusal = New-ControlRefusal -Reason 'proof-invalid'
        $script:CountOtherTag = Get-YurunaControlTag -Token 'fixture-other-key'
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod {
            $address = ([uri]$Uri).Host
            if ("$Uri" -like '*/control/control-status') { return @{hostId=('2' * 31) + $address.Substring($address.Length - 1);tokenConfigured=$true;tokenTag=$script:CountOtherTag;utcNow=[datetime]::UtcNow} }
            if ($Method -eq 'POST') {
                if ($address -ne '192.0.2.21') { throw $script:CountRefusal }
                $script:CountDocs[$address] = $Body
                return @{ok=$true}
            }
            return ($script:CountDocs[$address] | ConvertFrom-Json -AsHashtable)
        }
        $rows = @('1', '2', '3' | ForEach-Object { @{hostId=('2' * 31) + $_;baseUrl="http://192.0.2.2$($_):8080"} })
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord $rows -ControlToken fixture -Confirm:$false -InformationVariable reports -WarningVariable warnings
        $result.Success | Should -BeFalse
        @($result.Hosts) | Should -HaveCount 3
        @($result.Hosts | Where-Object { $_.Cause -eq 'key-mismatch' }) | Should -HaveCount 2
        @($warnings) | Should -HaveCount 2
        foreach ($warning in $warnings) { ([regex]::Matches("$warning", 'Set-LabToken\.ps1')).Count | Should -Be 1 }
        "$($reports[-1])" | Should -BeExactly 'proxy CA recovery: 3 checked, 1 enrolled, 0 already enrolled, 0 using another proxy, 0 previewed, 2 failed.'
    }
    It 'groups confirmed Syzygy key mismatches without retrying the same key or hiding other failures' {
        $script:Denied = New-ControlRefusal -Reason 'proof-invalid'
        $script:OtherTag = Get-YurunaControlTag -Token 'fixture-other-key'
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod {
            if (([uri]$Uri).Host -eq '192.0.2.21') { throw 'fixture offline' }
            if ("$Uri" -like '*/control/control-status') { return @{tokenTag=$script:OtherTag} }
            if ($Method -eq 'POST') { throw $script:Denied }
            return @{repositories=@{mirror=@{verificationPublicKeys=@()}}}
        }
        $rows = @('1', '2', '3' | ForEach-Object { @{hostId=('2' * 31) + $_;baseUrl="http://192.0.2.2$($_):8080"} })
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord $rows -ControlToken fixture -Syzygy -Confirm:$false -InformationVariable reports -WarningVariable warnings
        $result.Success | Should -BeFalse
        @($result.Hosts | Where-Object { $_.Cause -eq 'key-mismatch' }) | Should -HaveCount 2
        @($warnings) | Should -HaveCount 2
        "$($warnings[0])" | Should -Match '192\.0\.2\.21:8080.*host-config-read'
        $message = "$($warnings[1])"
        $message | Should -Match '192\.0\.2\.22:8080, http://192\.0\.2\.23:8080 \(HTTP 403\)'
        $message | Should -Match 'lab keys differ.*unchanged'
        $message | Should -Match 'Set-LabToken\.ps1 -LabToken <code> -CachingProxyService 192\.0\.2\.42 -BounceHostService'
        $message | Should -Match 'pwsh test/lab/Start-Syzygy\.ps1'
        $message | Should -Not -Match '192\.0\.2\.21|fixture|Start-CachingProxyServiceVM'
        ([regex]::Matches($message, 'Set-LabToken\.ps1')).Count | Should -Be 1
        "$($reports[-1])" | Should -Match '3 checked, .*3 failed'
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 2 -Exactly -ParameterFilter { $Method -eq 'POST' }
    }
    It 'says no change was requested from a host that answered the read with HTTP <Status>, and points at its log' -ForEach @(@{ Status = 404 }, @{ Status = 503 }) {
        $refusal = New-ControlRefusal -Reason '' -Status $Status
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { throw $refusal }.GetNewClosure() -ParameterFilter { "$Uri" -like '*/control/test-config' -and $Method -ne 'POST' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false -WarningVariable warnings -InformationVariable reports
        $result.Hosts[0].Reason | Should -BeExactly 'host-config-read'
        $result.Hosts[0].Cause | Should -BeExactly 'service-error'
        @($warnings) | Should -HaveCount 1
        "$($warnings[0])" | Should -Match ([regex]::Escape(('a'*32) + ": no proxy CA trust change was requested at http://192.0.2.7:8080 (host-config-read; HTTP $Status); that host's test.config.yml is unchanged."))
        "$($warnings[0])" | Should -Match ([regex]::Escape('test/status/runtime/server.err'))
        @($reports | Where-Object { "$_" -match 'verificationPublicKeys' }) | Should -HaveCount 0
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 0 -Exactly -ParameterFilter { $Method -eq 'POST' -or "$Uri" -like '*/control/control-status' }
    }
    It 'calls the change unconfirmed when the write got no answer' {
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { throw 'fixture: the connection was reset' } -ParameterFilter { $Method -eq 'POST' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false -WarningVariable warnings
        $result.Hosts[0].Reason | Should -BeExactly 'host-config-write'
        $result.Hosts[0].HttpStatus | Should -Be 0
        $result.Hosts[0].Cause | Should -BeExactly 'unconfirmed'
        "$($warnings[0])" | Should -Match ([regex]::Escape(('a'*32) + ": the proxy CA trust change requested at http://192.0.2.7:8080 is unconfirmed (host-config-write); that host's test.config.yml may not hold the new key."))
        "$($warnings[0])" | Should -Match ([regex]::Escape('pwsh test/service/Start-HostService.ps1'))
        "$($warnings[0])" | Should -Not -Match 'connection was reset|HTTP 0|control='
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 0 -Exactly -ParameterFilter { "$Uri" -like '*/control/control-status' }
    }
    It 'reads no control status for a <Reason> refusal and asks for the comparison by hand' -ForEach @(@{ Reason = 'proof-missing' }, @{ Reason = 'verifier-unavailable' }) {
        $refusal = New-ControlRefusal -Reason $Reason
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { throw $refusal }.GetNewClosure() -ParameterFilter { $Method -eq 'POST' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false -WarningVariable warnings
        $result.Hosts[0].ControlReason | Should -BeExactly $Reason
        $result.Hosts[0].Cause | Should -BeExactly 'control-refused'
        "$($warnings[0])" | Should -Match ([regex]::Escape("(host-config-write; HTTP 403; control=$Reason); its test.config.yml is unchanged."))
        "$($warnings[0])" | Should -Match 'could not tell why'
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 0 -Exactly -ParameterFilter { "$Uri" -like '*/control/control-status' }
    }
    # The gate compares a proof's audience with its host ID ignoring case, so
    # an id that differs only in case names the same host.
    It 'names no other host for a host id the status reply gives in other letter case' {
        $refusal = New-ControlRefusal -Reason 'proof-invalid'
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { throw $refusal }.GetNewClosure() -ParameterFilter { $Method -eq 'POST' }
        $tag = $script:BuilderTag
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { @{hostId=('A'*32);tokenConfigured=$true;tokenTag=$tag;utcNow=[datetime]::UtcNow} }.GetNewClosure() -ParameterFilter { "$Uri" -like '*/control/control-status' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false -WarningVariable warnings
        $result.Hosts[0].Cause | Should -BeExactly 'control-refused'
        "$($warnings[0])" | Should -Not -Match 'answers with host id'
    }
    It 'names no key mismatch for a host that publishes no tag' {
        $refusal = New-ControlRefusal -Reason 'proof-invalid'
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { throw $refusal }.GetNewClosure() -ParameterFilter { $Method -eq 'POST' }
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { @{hostId=('a'*32);tokenConfigured=$false;tokenTag='';utcNow=[datetime]::UtcNow} } -ParameterFilter { "$Uri" -like '*/control/control-status' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false -WarningVariable warnings
        $result.Hosts[0].Cause | Should -BeExactly 'control-refused'
        "$($warnings[0])" | Should -Not -Match 'Set-LabToken'
    }
    # A proof minted here lives 120 s and the gate accepts an expiry at most
    # 1200 s past its own clock; the diagnosis keeps a 30 s margin inside both.
    It 'names clock skew for a <Reason> refusal from a host <Seconds> s off only past the window: <Expected>' -ForEach @(
        @{ Reason = 'proof-expired'; Seconds = 105; Expected = 'clock-skew' }
        @{ Reason = 'proof-expired'; Seconds = 75; Expected = 'control-refused' }
        @{ Reason = 'proof-invalid'; Seconds = -1065; Expected = 'clock-skew' }
        @{ Reason = 'proof-invalid'; Seconds = -1035; Expected = 'control-refused' }
        @{ Reason = 'proof-expired'; Seconds = -1800; Expected = 'control-refused' }
        @{ Reason = 'proof-invalid'; Seconds = 1800; Expected = 'control-refused' }
    ) {
        $refusal = New-ControlRefusal -Reason $Reason
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { throw $refusal }.GetNewClosure() -ParameterFilter { $Method -eq 'POST' }
        $tag = $script:BuilderTag
        $offset = $Seconds
        # The host's clock is read when it answers, as the route reads its own.
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { @{hostId=('a'*32);tokenConfigured=$true;tokenTag=$tag;utcNow=[datetime]::UtcNow.AddSeconds($offset)} }.GetNewClosure() -ParameterFilter { "$Uri" -like '*/control/control-status' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:RepairKeyPath -HostRecord @($script:RepairHost) -ControlToken fixture -Confirm:$false -WarningVariable warnings
        $result.Hosts[0].Cause | Should -BeExactly $Expected
        if ($Expected -eq 'clock-skew') {
            "$($warnings[0])" | Should -Match "That host's clock reads \d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} UTC while this builder's reads \d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} UTC"
        } else {
            "$($warnings[0])" | Should -Not -Match "That host's clock"
        }
    }
}

Describe 'rebuild recovery on a builder whose proxy build just minted the internal authentication key' {
    BeforeAll {
        $script:MintKeyPath = Join-Path $TestDrive 'mint-public-key.json'
        @{keyId=$script:KeyID;publicKey=[Convert]::ToBase64String($script:Keys[$script:KeyID])} | ConvertTo-Json | Set-Content $script:MintKeyPath
        $script:MintHost = @{hostId=('a'*32);baseUrl='http://192.0.2.7:8080'}
        $script:MintAuthModule = Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'extension', 'authentication', 'default.psm1'
        # Several extension areas ship a module named 'default'; keep only the
        # authentication one loaded so InModuleScope reaches it.
        Get-Module -Name 'default' -All | Remove-Module -Force -ErrorAction SilentlyContinue
        Import-Module $script:MintAuthModule -Global -Force -DisableNameChecking
        Import-Module (Join-Path $PSScriptRoot 'Test.ConfigServiceSync.psm1') -Global -DisableNameChecking
        # The proxy's builder stores the key it mints from a separate process.
        $script:MintChild = Join-Path $TestDrive 'store-internal-auth-key.ps1'
        Set-Content -LiteralPath $script:MintChild -Value @'
param([string]$Module, [string]$Directory, [string]$Token)
$ErrorActionPreference = 'Stop'
Import-Module $Module -Force -DisableNameChecking
& (Get-Module default) {
    param($d)
    $script:VaultDir = $d; $script:VaultPath = Join-Path $d 'vault.yml'; $script:LogPath = Join-Path $d 'events.log'
    $script:UsersPath = Join-Path $d 'users.yml'; $script:UsersConfig = $null
} $Directory
$null = Set-UserVaultKey -LogicalUser 'internal-auth-key' -VaultKey 'internal-auth-key' -Confirm:$false
$null = Set-Password -Username 'internal-auth-key' -NewPassword $Token
'@
    }
    AfterAll {
        # The -Force re-import recomputes the real vault paths for later suites.
        Import-Module $script:MintAuthModule -Global -Force -DisableNameChecking -ErrorAction SilentlyContinue
    }
    BeforeEach {
        $script:MintVaultDir = New-YurunaTestTempDir -Prefix 'yuruna-mint'
        InModuleScope default -Parameters @{ Directory = $script:MintVaultDir } {
            param($Directory)
            $script:VaultDir = $Directory; $script:VaultPath = Join-Path $Directory 'vault.yml'; $script:LogPath = Join-Path $Directory 'events.log'
            $script:UsersPath = Join-Path $Directory 'users.yml'; $script:UsersConfig = $null
        }
        $script:SavedMintEnvironment = Save-YurunaTestEnvironment -Name 'CA_REPAIR_DOC', 'CA_REPAIR_PROOF', 'CA_REPAIR_ORDER'
        $env:CA_REPAIR_DOC = Join-Path $TestDrive 'mint-remote-config.json'
        $env:CA_REPAIR_PROOF = Join-Path $TestDrive 'mint-proof.txt'
        $env:CA_REPAIR_ORDER = Join-Path $TestDrive 'mint-order.txt'
        Remove-Item -LiteralPath $env:CA_REPAIR_PROOF, $env:CA_REPAIR_ORDER -Force -ErrorAction SilentlyContinue
        @{repositories=@{mirror=@{verificationPublicKeys=@()}};vmStart=@{cachingProxyIPAddress='192.0.2.42'}} | ConvertTo-Json -Depth 12 | Set-Content $env:CA_REPAIR_DOC
        $pem = $script:CAB; Mock -ModuleName Test.CachingProxyService Get-CachingProxyServiceCAPem { $pem }.GetNewClosure()
        $stmt = $script:StatementB; Mock -ModuleName Test.CachingProxyService Get-CachingProxyServiceCAStatement { $stmt }.GetNewClosure()
        Mock -ModuleName Test.CachingProxyService Wait-YurunaAggregatorReady { Add-Content -LiteralPath $env:CA_REPAIR_ORDER 'wait'; $true }
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod {
            if ($Uri -like '*:9400/api/v1/pool-status') { Add-Content -LiteralPath $env:CA_REPAIR_ORDER 'inventory'; return @{hosts=@($script:MintHost)} }
            if ($Method -eq 'POST') {
                Set-Content -LiteralPath $env:CA_REPAIR_PROOF -Value $Headers['X-Yuruna-Control'] -NoNewline
                Set-Content $env:CA_REPAIR_DOC $Body
                return @{ok=$true}
            }
            return (Get-Content -Raw $env:CA_REPAIR_DOC | ConvertFrom-Json -AsHashtable)
        }
    }
    AfterEach {
        Restore-YurunaTestEnvironment -Saved $script:SavedMintEnvironment
        Remove-YurunaTestTempDir $script:MintVaultDir
    }

    It 'signs with the key another process stored after this one cached users.yml' {
        (Get-EffectiveUser -LogicalUser 'internal-auth-key').vaultKey | Should -BeNullOrEmpty -Because 'this process read users.yml before the key was stored'
        $token = 'fixture-minted-' + [guid]::NewGuid().ToString('N')
        & ([Environment]::ProcessPath) -NoProfile -NonInteractive -File $script:MintChild -Module $script:MintAuthModule -Directory $script:MintVaultDir -Token $token
        $LASTEXITCODE | Should -Be 0
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:MintKeyPath -HostRecord @($script:MintHost) -Confirm:$false
        $result.Success | Should -BeTrue
        $proof = Get-Content -Raw -LiteralPath $env:CA_REPAIR_PROOF
        Test-YurunaControlProof -Token $token -Wire $proof -Audience ('a'*32) | Should -BeTrue -Because 'the host write is signed with the stored key'
    }
    It 'reads the pool inventory only after the rebuilt aggregator answers' {
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:MintKeyPath -ControlToken fixture -Confirm:$false
        $result.Success | Should -BeTrue
        Get-Content -LiteralPath $env:CA_REPAIR_ORDER | Should -Be @('wait', 'inventory')
        Should -Invoke -ModuleName Test.CachingProxyService Wait-YurunaAggregatorReady -Times 1 -Exactly -ParameterFilter { $ProxyAddress -eq '192.0.2.42' }
    }
    It 'reports zero hosts without a warning when the aggregator returns <Body>' -ForEach @(
        @{ Body = '{"hosts":null}' }
        @{ Body = '{"hosts":[]}' }
    ) {
        $inventory = $Body | ConvertFrom-Json
        Mock -ModuleName Test.CachingProxyService Invoke-RestMethod { $inventory }.GetNewClosure() -ParameterFilter { $Uri -like '*:9400/api/v1/pool-status' }
        $result = Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:MintKeyPath -ControlToken fixture -Syzygy -Confirm:$false -WarningVariable warnings -InformationVariable reports
        $result.Success | Should -BeFalse -Because 'explicit recovery still requires a nonempty inventory'
        $result.Hosts | Should -HaveCount 0
        @($warnings) | Should -HaveCount 0
        "$($reports[-1])" | Should -Match '0 checked, .*0 failed'
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 0 -Exactly -ParameterFilter { $Uri -like '*/control/*' }
    }
    It 'changes no host when the rebuilt aggregator never answers' {
        Mock -ModuleName Test.CachingProxyService Wait-YurunaAggregatorReady { $false }
        { Repair-CachingProxyPoolCATrust -CacheHost '192.0.2.42' -PublicKeyPath $script:MintKeyPath -ControlToken fixture -Confirm:$false } |
            Should -Throw -ExpectedMessage 'proxy-ca-repair-aggregator-unavailable*'
        Should -Invoke -ModuleName Test.CachingProxyService Invoke-RestMethod -Times 0
    }
}

Describe 'the guest CA self-heal installs only the seeded CA' -Tag 'Host:linux,macos' -Skip:($IsWindows -or -not (Get-Command bash -ErrorAction SilentlyContinue) -or -not (Get-Command openssl -ErrorAction SilentlyContinue)) {
    BeforeEach {
        $script:Dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:BinDir = Join-Path $script:Dir 'bin'
        $null = New-Item -ItemType Directory -Path $script:BinDir -Force
        Set-Content -LiteralPath (Join-Path $script:Dir 'served.pem') -Value $script:CAA -NoNewline
        $script:Anchor = Join-Path $script:Dir 'anchors/yuruna-squid-ca.crt'
        # wget: --spider is the bump probe, trusted once the anchor holds CA A when
        # PROBE_AFTER_INSTALL=1; -O <file> <url> is the CA fetch.
        [IO.File]::WriteAllText((Join-Path $script:BinDir 'wget'), @"
#!/bin/sh
case " `$* " in
  *" --spider "*) [ "`${PROBE_AFTER_INSTALL:-0}" = 1 ] && cmp -s '$($script:Dir)/served.pem' '$($script:Anchor)' && exit 0; exit 4 ;;
esac
while [ `$# -gt 0 ]; do [ "`$1" = -qO ] && dest="`$2"; shift; done
cp '$($script:Dir)/served.pem' "`$dest"
"@)
        [IO.File]::WriteAllText((Join-Path $script:BinDir 'sudo'), "#!/bin/sh`nexec `"`$@`"`n")
        [IO.File]::WriteAllText((Join-Path $script:BinDir 'update-ca-certificates'), "#!/bin/sh`necho refreshed >> '$($script:Dir)/refresh.log'`n")
        foreach ($f in 'wget', 'sudo', 'update-ca-certificates') { & chmod +x (Join-Path $script:BinDir $f) }
        $script:Sha = Get-YurunaCertificateSha256 -Pem $script:CAA
    }
    BeforeAll {
        function Invoke-SelfHeal {
            param([string]$Pin, [string]$ProbeAfterInstall = '0')
            $hostEnv = Join-Path $script:Dir 'host.env'
            Set-Content -LiteralPath $hostEnv -Value "YURUNA_HOST_SERVICE_IP=192.0.2.7`nYURUNA_HOST_SERVICE_PORT=8080`nYURUNA_CA_SHA256=$Pin`n" -NoNewline
            $lib = Join-Path $script:RepoRoot 'automation/yuruna-retry.sh'
            $out = & env "PATH=$($script:BinDir):$($env:PATH)" "YURUNA_HOST_ENV_FILE=$hostEnv" "YURUNA_CA_ANCHOR_FILE=$($script:Anchor)" `
                "PROBE_AFTER_INSTALL=$ProbeAfterInstall" "https_proxy=http://192.0.2.42:3129" bash -c ". '$lib'; yuruna_ca_selfheal; echo rc=`$?" 2>&1
            return ($out -join "`n")
        }
    }
    It 'refuses to install anything without a seeded fingerprint' {
        $out = Invoke-SelfHeal -Pin ''
        $out | Should -Match 'rc=2'
        Test-Path -LiteralPath $script:Anchor | Should -BeFalse
    }
    It 'refuses a CA that is not the seeded one' {
        $out = Invoke-SelfHeal -Pin (Get-YurunaCertificateSha256 -Pem $script:CAB)
        $out | Should -Match 'rc=2'
        $out | Should -Match 'not the CA this guest was seeded to trust'
        Test-Path -LiteralPath $script:Anchor | Should -BeFalse
    }
    It 'installs the seeded CA when it makes the bump trusted' {
        $out = Invoke-SelfHeal -Pin $script:Sha -ProbeAfterInstall '1'
        $out | Should -Match 'rc=0'
        Get-Content -Raw -LiteralPath $script:Anchor | Should -Be $script:CAA
    }
    It 'takes the CA out again when it does not help' {
        $out = Invoke-SelfHeal -Pin $script:Sha -ProbeAfterInstall '0'
        $out | Should -Match 'rc=2'
        Test-Path -LiteralPath $script:Anchor | Should -BeFalse -Because 'a root that did not help is not left trusted'
    }
    It 'restores and checks the anchor <Family> guests install into' -TestCases @(
        @{ Family = 'Debian'; Refresh = 'update-ca-certificates'; Anchor = '/usr/local/share/ca-certificates/yuruna-squid-ca.crt' }
        @{ Family = 'RHEL'; Refresh = 'update-ca-trust'; Anchor = '/etc/pki/ca-trust/source/anchors/yuruna-squid-ca.crt' }
    ) {
        param($Refresh, $Anchor)
        # Only the refresh command of one family is on PATH, and sudo records
        # instead of running, so the real trust store is never touched.
        $only = Join-Path $script:Dir 'only'
        $null = New-Item -ItemType Directory -Path $only -Force
        [IO.File]::WriteAllText((Join-Path $only 'sudo'), "#!/bin/sh`necho `"`$*`" >> '$($script:Dir)/sudo.log'`n")
        [IO.File]::WriteAllText((Join-Path $only $Refresh), "#!/bin/sh`n")
        foreach ($f in 'sudo', $Refresh) { & chmod +x (Join-Path $only $f) }
        $lib = Join-Path $script:RepoRoot 'automation/yuruna-retry.sh'
        $bash = (Get-Command bash).Source
        $named = & env "PATH=$only" $bash -c ". '$lib' 2>/dev/null; _yuruna_ca_trust /fixture.pem; _yuruna_ca_anchor_path"
        $named | Select-Object -Last 1 | Should -Be $Anchor
        Get-Content -LiteralPath (Join-Path $script:Dir 'sudo.log') | Should -Contain "install -m 0644 /fixture.pem $Anchor"
    }
    It 'leaves an already trusted seeded CA in place when the bump fails for another reason' {
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $script:Anchor) -Force
        Set-Content -LiteralPath $script:Anchor -Value $script:CAA -NoNewline
        $out = Invoke-SelfHeal -Pin $script:Sha -ProbeAfterInstall '0'
        $out | Should -Match 'already trusted'
        Get-Content -Raw -LiteralPath $script:Anchor | Should -Be $script:CAA
    }
}

Describe 'Syzygy service guest seed hostnames' {
    It 'sets the <Role> guest hostname in both seed documents' -ForEach @(
        @{ Role = 'stash'; Suffix = '7' }
        @{ Role = 'caching-proxy'; Suffix = '42' }
        @{ Role = 'pool-control'; Suffix = '0' }
        @{ Role = 'download-agent'; Suffix = 'f00d' }
    ) {
        $vmName = "yuruna-$Role-$Suffix"
        $configDir = Join-Path $script:RepoRoot 'host/vmconfig'
        $userData = Get-Content -Raw -LiteralPath (Join-Path $configDir "$Role-service.base.user-data")
        $metaData = Get-Content -Raw -LiteralPath (Join-Path $configDir "$Role-service.meta-data")

        ConvertTo-CloudInitServiceSeed -TemplateContent $userData -VMName $vmName |
            Should -BeExactly ($userData.Replace("hostname: yuruna-$Role-service", "hostname: $vmName"))
        ConvertTo-CloudInitServiceSeed -TemplateContent $metaData -VMName $vmName |
            Should -BeExactly ($metaData.Replace("local-hostname: yuruna-$Role-service", "local-hostname: $vmName"))
        $userData | Should -Match "(?m)^hostname: yuruna-$Role-service\r?$"
        $metaData | Should -Match "(?m)^local-hostname: yuruna-$Role-service\r?$"
    }

    It 'writes the hostname to the rendered user-data file' {
        $base = Join-Path $TestDrive 'base.yml'
        $overlay = Join-Path $TestDrive 'overlay.yml'
        $output = Join-Path $TestDrive 'user-data'
        Set-Content -LiteralPath $base -Value '#cloud-config', 'hostname: yuruna-stash-service'
        Set-Content -LiteralPath $overlay -Value '# no host-specific overrides'

        New-CloudInitUserData -BasePath $base -OverlayPath $overlay -RepoRoot $script:RepoRoot `
            -Replacement @{} -ServiceVMName 'yuruna-stash-cafe' -OutputPath $output |
            Should -BeExactly "#cloud-config`nhostname: yuruna-stash-cafe`n"
        Get-Content -Raw -LiteralPath $output |
            Should -BeExactly "#cloud-config`nhostname: yuruna-stash-cafe`n"
    }

    It 'preserves the shipped hostname for a legacy name, a custom name, or another service' {
        $metaData = "instance-id: yuruna-stash-service`nlocal-hostname: yuruna-stash-service`n"
        foreach ($name in 'yuruna-stash-service', 'my-stash_1', 'yuruna-download-agent-42', "yuruna-stash-42`n") {
            ConvertTo-CloudInitServiceSeed -TemplateContent $metaData -VMName $name | Should -BeExactly $metaData
        }
    }

    It 'uses the guest name for both seed documents in every service builder' {
        foreach ($platform in 'macos.utm', 'ubuntu.kvm', 'windows.hyper-v') {
            foreach ($role in 'stash', 'caching-proxy', 'pool-control', 'download-agent') {
                $builder = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot "host/$platform/guest.$role-service/New-VM.ps1")
                ($builder -match 'New-CloudInitUserData `\r?\n(?:[^\r\n]*`\r?\n)*? +\-ServiceVMName \$VMName') |
                    Should -BeTrue -Because "$platform $role user-data must use the service name"
                ($builder -match 'ConvertTo-CloudInitServiceSeed[^\r\n]*-VMName \$VMName') |
                    Should -BeTrue -Because "$platform $role meta-data must use the service name"
            }
        }
    }
}

Describe 'seed values cannot change the syntax around their placeholders' {
    # Substitution is a literal replace into shell, YAML and env-file text, so a
    # value is held to what its surroundings can carry and the render refuses
    # the rest, naming the placeholder and line but never the value.
    BeforeAll {
        $script:CannotPlace = '*seed value for {0} cannot be placed*'
    }

    It 'refuses <Name>' -ForEach @(
        @{ Name = 'a single quote inside single quotes'; Template = "    printf '%s' 'GH_TOKEN_PLACEHOLDER' > f"; Value = "ab'; reboot; '" }
        @{ Name = 'a newline in an inline value'; Template = '  hostname: HOSTNAME_PLACEHOLDER'; Value = "host`nruncmd: [reboot]" }
        @{ Name = 'a command substitution in an unquoted env line'; Template = '      YURUNA_PROJECT_URL=YURUNA_PROJECT_URL_PLACEHOLDER'; Value = 'file:///x$(reboot)' }
        @{ Name = 'a space in an unquoted env line the guest sources'; Template = '      YURUNA_PROJECT_URL=YURUNA_PROJECT_URL_PLACEHOLDER'; Value = 'file:///home/a b/project' }
        @{ Name = 'a dollar sign inside shell double quotes'; Template = '      PROXY_URL="CACHING_PROXY_URL_PLACEHOLDER"'; Value = 'http://$(id)/' }
        @{ Name = 'a double quote inside a YAML double-quoted value'; Template = '    password: "HASH_PLACEHOLDER"'; Value = 'x" ; y' }
        @{ Name = 'a leading YAML indicator in a plain value'; Template = '    plain_text_passwd: PASSWORD_PLACEHOLDER'; Value = '@secret' }
        @{ Name = 'a comment marker in a plain value'; Template = '    plain_text_passwd: PASSWORD_PLACEHOLDER'; Value = 'abc #def' }
    ) {
        $placeholder = ([regex]::Match($Template, '[A-Z][A-Z0-9_]*_PLACEHOLDER')).Value
        $err = { Resolve-CloudInitPlaceholder -TemplateContent $Template -Replacement @{ $placeholder = $Value } } |
            Should -Throw -PassThru -ExpectedMessage ($script:CannotPlace -f $placeholder)
        $err.Exception.Message | Should -Match 'template line 1'
        $err.Exception.Message.Contains($Value) | Should -BeFalse -Because 'a seed value can be a secret'
    }

    It 'accepts <Name>' -ForEach @(
        @{ Name = 'a caller-built block on its own line'; Template = "write_files:`nAPT_PROXY_BLOCK_PLACEHOLDER`nruncmd: []"; Value = "  - path: /etc/apt/x`n    content: |`n      y" }
        @{ Name = 'a password hash in a YAML double-quoted value'; Template = '    password: "HASH_PLACEHOLDER"'; Value = '$6$saltsalt$Hh0/.abcDEF123' }
        @{ Name = 'a UNC path in an env line that is read with sed'; Template = '      YURUNA_POOL_NETWORK_PATH=POOL_NAS_NETWORK_PATH_PLACEHOLDER'; Value = '\\192.168.1.10\share' }
        @{ Name = 'a generated password in a plain YAML value'; Template = '    plain_text_passwd: PASSWORD_PLACEHOLDER'; Value = 'aB3!@#$%^&*()-_=+' }
        @{ Name = 'base64 in a plain YAML value'; Template = '    content: YURUNA_FAE_BASE64_PLACEHOLDER'; Value = '+/AbC9=' }
        @{ Name = 'an empty value'; Template = "      YURUNA_CA_SHA256=YURUNA_CA_SHA256_PLACEHOLDER"; Value = '' }
    ) {
        $placeholder = ([regex]::Match($Template, '[A-Z][A-Z0-9_]*_PLACEHOLDER')).Value
        $out = Resolve-CloudInitPlaceholder -TemplateContent $Template -Replacement @{ $placeholder = $Value }
        $out | Should -BeExactly $Template.Replace($placeholder, $Value)
    }

    It 'reports every refused occurrence in its count' {
        $template = "  hostname: HOSTNAME_PLACEHOLDER`n    printf '%s' 'GH_TOKEN_PLACEHOLDER'"
        { Resolve-CloudInitPlaceholder -TemplateContent $template -Replacement @{ HOSTNAME_PLACEHOLDER = "a`nb"; GH_TOKEN_PLACEHOLDER = "x'y" } } |
            Should -Throw -ExpectedMessage '*2 placeholder occurrence(s)*'
    }

    It 'raises nothing for the shipped templates rendered with representative values' {
        # Values shaped like what the callers pass, including the characters the
        # vault's password alphabet and the operator's NAS paths really contain,
        # so a rule that would refuse a working seed fails here first.
        $sample = @{
            PASSWORD = 'aB3!@#$%^&*()-_=+'; PLAINTEXT_PASSWORD = 'aB3!@#$%^&*()-_=+'; HASH = '$6$saltsalt$Hh0/.abcDEF123'
            USERNAME = 'yuruna'; HOSTNAME = 'yuruna-guest-01'; INSTANCE_ID = 'iid-yuruna-01'; GH_TOKEN = 'ghp_ABCdef0123456789'
            SSH_AUTHORIZED_KEY = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFake+key/abc= yuruna'
            YURUNA_HOST_SERVICE_IP = '192.168.1.20'; YURUNA_HOST_SERVICE_PORT = '8080'; YURUNA_HOST_ID = '42deadbeef0123456789abcdef012345'
            YURUNA_FRAMEWORK_URL = 'https://github.com/alissonsol/yuruna.git'; YURUNA_PROJECT_URL = 'file:///home/yuruna/git/yuruna-project'
            POOL_NAS_NETWORK_PATH = '\\192.168.1.10\share'; YPOOL_NAS_NETWORK_PATH = '//192.168.1.10/share'; YSTASH_NAS_NETWORK_PATH = '//nas/stash'
            CACHING_PROXY_URL = 'http://192.168.1.30:3128'; YURUNA_AGGREGATOR_URL = 'http://192.168.1.30:9400'
            YURUNA_BRAND_NAME = 'Yuruna Lab'; YURUNA_DOCKERHUB_TOKEN = 'dckr_pat_AbC-123_x'; SQUID_CACHE_MEM = '512 MB'
        }
        $files = @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'host/vmconfig') -File |
                Where-Object { $_.Name -match '\.(user-data|meta-data|network-config|yml)$' })
        $files.Count | Should -BeGreaterThan 10
        foreach ($file in $files) {
            $text = [IO.File]::ReadAllText($file.FullName)
            $replacement = @{}
            foreach ($m in [regex]::Matches($text, '\b([A-Z][A-Z0-9_]*)_PLACEHOLDER\b')) {
                $stem = $m.Groups[1].Value
                $replacement[$m.Value] = if ($sample.ContainsKey($stem)) { $sample[$stem] } elseif ($stem -match 'BASE64') { 'QUJD+/9=' } elseif ($stem -match 'SHA256') { 'a' * 64 } else { 'value-1.2_3' }
            }
            $violations = InModuleScope Yuruna.CloudInitTemplate -Parameters @{ Text = $text; Replacement = $replacement } {
                param($Text, $Replacement)
                Get-CloudInitValueContextViolation -TemplateContent $Text -Replacement $Replacement
            }
            ($violations | ForEach-Object { "$($file.Name):$($_.Line) $($_.Placeholder) [$($_.Context)] $($_.Reason)" }) | Should -BeNullOrEmpty
        }
    }
}

# Grafana creates its admin account when it first creates its database, which
# happens on every proxy build, and with no password named that account is
# admin/admin. The seed carries a password each build mints, and the building
# host records it beside the proxy's other secrets.
Describe 'the proxy gives Grafana a new admin password on every build' {
    BeforeAll {
        Import-Module powershell-yaml -Force
        $script:SeedFiles = @((Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'host/vmconfig/caching-proxy-service.base.user-data') |
                ConvertFrom-Yaml).write_files)

        # The argument a command passes for one named parameter, as written.
        function Get-NamedArgument {
            param(
                [Parameter(Mandatory)][Management.Automation.Language.CommandAst]$Command,
                [Parameter(Mandatory)][string]$Name
            )
            $elements = $Command.CommandElements
            for ($i = 1; $i -lt $elements.Count; $i++) {
                if ($elements[$i] -is [Management.Automation.Language.CommandParameterAst] -and $elements[$i].ParameterName -eq $Name) {
                    if ($elements[$i].Argument) { return $elements[$i].Argument }
                    if ($i + 1 -lt $elements.Count) { return $elements[$i + 1] }
                }
            }
            return $null
        }
    }

    It 'passes the password to Grafana from a file only root can read, never from the drop-in' {
        $dropIn = @($script:SeedFiles | Where-Object { $_.path -eq '/etc/systemd/system/grafana-server.service.d/yuruna.conf' })
        $dropIn.Count | Should -Be 1
        $unit = @(([string]$dropIn[0].content) -split "`r?`n")
        $service = [array]::IndexOf($unit, '[Service]')
        $service | Should -BeGreaterOrEqual 0
        # No '-' prefix: a missing file stops Grafana instead of letting it create admin/admin.
        $reads = @(for ($i = 0; $i -lt $unit.Count; $i++) { if ($unit[$i] -cmatch '^EnvironmentFile=/etc/yuruna/grafana-admin\.env$') { $i } })
        $reads.Count | Should -Be 1 -Because 'the unit reads the password from the root-only file'
        $reads[0] | Should -BeGreaterThan $service
        @($unit[($service + 1)..($reads[0])] | Where-Object { $_ -match '^\s*\[' }).Count | Should -Be 0 -Because 'systemd honors EnvironmentFile= only in the [Service] section'
        ([string]$dropIn[0].content).Contains('GF_SECURITY_ADMIN') | Should -BeFalse -Because 'the drop-in is world-readable'

        $envFile = @($script:SeedFiles | Where-Object { $_.path -eq '/etc/yuruna/grafana-admin.env' })
        $envFile.Count | Should -Be 1
        $envFile[0].permissions | Should -BeExactly '0600'
        $envFile[0].owner | Should -BeExactly 'root:root'
        [string]$envFile[0].content | Should -MatchExactly '(?m)^GF_SECURITY_ADMIN_PASSWORD=YURUNA_GRAFANA_ADMIN_PASSWORD_PLACEHOLDER\r?$'
        @($script:SeedFiles | Where-Object { ([string]$_.content).Contains('GF_SECURITY_ADMIN_PASSWORD') }).Count |
            Should -Be 1 -Because 'no other file may hand Grafana a fixed password'
    }

    It '<Platform> seeds a new password and records it with the proxy secrets after the render and before removing the proxy VM' -ForEach @(
        @{ Platform = 'ubuntu.kvm'; Remove = 'Remove-KvmDomainDefinition' }
        @{ Platform = 'macos.utm'; Remove = 'Remove-UtmTestVM' }
        @{ Platform = 'windows.hyper-v'; Remove = 'Remove-HyperVGuestDefinition' }
    ) {
        $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot "host/$Platform/guest.caching-proxy-service/New-VM.ps1"), [ref]$null, [ref]$errors)
        @($errors).Count | Should -Be 0
        $calls = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] }, $true))
        $render = @($calls | Where-Object { $_.GetCommandName() -eq 'New-CloudInitUserData' })
        $render.Count | Should -Be 1
        $teardown = @($calls | Where-Object { $_.GetCommandName() -eq $Remove })
        $teardown.Count | Should -Be 1
        $planExit = @($ast.FindAll({ param($n)
                    $n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '$PlanOnly' -and
                    $null -ne $n.Clauses[0].Item2.Find({ param($child) $child -is [Management.Automation.Language.ExitStatementAst] }, $true) }, $true))
        $planExit.Count | Should -Be 1

        $binding = @((Get-NamedArgument -Command $render[0] -Name 'Replacement').KeyValuePairs |
                Where-Object { $_.Item1.Extent.Text -eq 'YURUNA_GRAFANA_ADMIN_PASSWORD_PLACEHOLDER' })
        $binding.Count | Should -Be 1 -Because 'the render resolves the seed placeholder'
        $bound = $binding[0].Item2.Find({ param($n) $n -is [Management.Automation.Language.VariableExpressionAst] }, $true)
        $bound | Should -Not -BeNullOrEmpty
        $binding[0].Item2.Extent.Text | Should -BeExactly $bound.Extent.Text -Because 'the placeholder takes the minted value as it is'
        $name = $bound.VariablePath.UserPath

        $minted = @($ast.FindAll({ param($n)
                    $n -is [Management.Automation.Language.AssignmentStatementAst] -and
                    $n.Left -is [Management.Automation.Language.VariableExpressionAst] -and $n.Left.VariablePath.UserPath -eq $name }, $true))
        $minted.Count | Should -Be 1 -Because 'the build mints the value once'
        $minted[0].Extent.StartOffset | Should -BeGreaterThan $planExit[0].Extent.EndOffset -Because '-PlanOnly changes nothing'
        $minted[0].Right.Extent.Text | Should -Match 'RandomNumberGenerator'
        $minted[0].Right.Extent.Text | Should -Not -Match 'Get-Password|Read-CachingProxyServiceState' -Because 'a stored value would repeat across builds'

        $recorded = @($calls | Where-Object {
                $user = if ($_.GetCommandName() -eq 'Set-Password') { Get-NamedArgument -Command $_ -Name 'Username' }
                $user -is [Management.Automation.Language.StringConstantExpressionAst] -and $user.Value -eq 'caching-proxy-grafana-admin' })
        $recorded.Count | Should -Be 1 -Because 'the vault keeps the password under its own logical user'
        $value = Get-NamedArgument -Command $recorded[0] -Name 'NewPassword'
        $value -is [Management.Automation.Language.VariableExpressionAst] | Should -BeTrue
        $value.VariablePath.UserPath | Should -Be $name
        $recorded[0].Extent.StartOffset | Should -BeGreaterThan $render[0].Extent.EndOffset -Because 'a refused render leaves the vault as the previous build wrote it'
        $recorded[0].Extent.EndOffset | Should -BeLessThan $teardown[0].Extent.StartOffset -Because 'a failed write stops the build before this builder removes the old VM'
        # A failed write ends the build only when nothing catches it.
        for ($node = $recorded[0].Parent; $node; $node = $node.Parent) {
            $node | Should -Not -BeOfType ([Management.Automation.Language.TryStatementAst]) -Because 'a caught failure would let the build remove the old VM'
        }
        # Set-Password is an authentication-module function, and a module reads
        # the error preference from its own scope and the global one, not from
        # this script's. Run in-process from a prompt, a failed write would not
        # stop the build unless the call asks for Stop itself.
        $stop = Get-NamedArgument -Command $recorded[0] -Name 'ErrorAction'
        ($stop -is [Management.Automation.Language.StringConstantExpressionAst] -and $stop.Value -eq 'Stop') |
            Should -BeTrue -Because 'a failed write must end the build however the builder is launched'
        $preference = @($ast.FindAll({ param($n)
                    $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$ErrorActionPreference' }, $true))
        $preference.Count | Should -Be 1 -Because 'the builder stops at its first error'
        $preference[0].Right.Extent.Text | Should -BeExactly "'Stop'"
        $preference[0].Parent.Parent.Parent | Should -BeNullOrEmpty -Because 'the preference is set for the whole script'
        $preference[0].Extent.EndOffset | Should -BeLessThan $recorded[0].Extent.StartOffset
    }
}
