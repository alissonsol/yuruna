<#PSScriptInfo
.VERSION 2026.12.18
.GUID 427642c0-6914-46fa-a327-c4a7e4ddc547
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test status security pester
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
    Exercise the host service runtime's file authorization and configuration
    redaction against disposable files, without starting a host service.
#>

BeforeAll {
    $here = Split-Path -Parent $PSCommandPath
    Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $here 'Test.Config.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $here 'Test.TemplateReconciliation.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $here 'Test.HostConfigSync.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $here '../../automation/Yuruna.Configuration.psm1') -DisableNameChecking
    $repo = Get-YurunaTestRepoRoot -SuiteDirectory $here
    $script:ServerText = [IO.File]::ReadAllText((Join-Path $repo 'operate/service/Start-HostServiceListener.ps1'))
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($script:ServerText, [ref]$null, [ref]$parseErrors)
    Assert-Equal 0 @($parseErrors).Count 'the server runtime must parse'
    $shapeAssignment = $ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$secretNameShapes'
    }, $true) | Select-Object -First 1
    Assert-NotNull $shapeAssignment 'the shared secret-name rules must exist'
    $script:ShapeText = $shapeAssignment.Extent.Text
    $script:Work = New-YurunaTestTempDir -Prefix 'yrn-status-security'
    $script:Roots = @{
        Repo = (Join-Path $script:Work 'repo')
        Status = (Join-Path $script:Work 'repo/framework/runner/status')
        Runtime = (Join-Path $script:Work 'repo/data/runtime')
        Log = (Join-Path $script:Work 'logs')
    }
    foreach ($dir in $script:Roots.Values) { $null = [IO.Directory]::CreateDirectory($dir) }
    $script:SavedRuntime = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
    $env:YURUNA_RUNTIME_DIR = $script:Roots.Runtime
    $script:PrivateConfigFiles = @('operate/test.config.yml.pre-renaming', 'config/current/test.config.yml.lock',
        'config/current/users.yml.tmp', 'config/previous/users.yml/fixture.yml',
        'vault/current/lab.fixture.vault.yml', 'vault/previous/vault.yml/fixture.yml', 'vault/template/gcp-access-key.json.template')
    foreach ($relative in ($script:PrivateConfigFiles + @('operate/test.config.yml', '.git/config', 'data/ssh/yuruna_ed25519',
            'data/runtime/host-config-ca/ca.pfx', 'data/runtime/host-config-ca/server.pfx',
            'data/runtime/client.p12', 'data/runtime/poolstorage.42.fixture.cifs.cred',
            'data/runtime/status.json', 'data/runtime/host-repair.state.json', 'README.md',
            'data/runtime/host-update.state.json', 'data/runtime/host-controller.state.json',
            # Private-key file names that sit where no directory rule looks: a
            # project's hand-off directory, a key beside an unrelated tree, the
            # OpenSSH default names at depth, and the runtime mount.
            'data/handoff/amisad-demo-key', 'data/ssh/foo_ed25519',
            'framework/runner/status/x/y/id_rsa', 'framework/runner/status/x/y/id_ecdsa', 'data/runtime/deploy_key',
            'data/runtime/operator.ppk',
            # The public halves and ordinary hand-off files, which the status root
            # does not serve either; guests read the hand-off from the log root.
            'data/handoff/amisad-demo-key.pub', 'data/ssh/yuruna_ed25519.pub',
            'data/handoff/edge.ip.txt',
            # Runtime files no page or pool service reads, under names no deny
            # pattern ever matched, beside the records that are served.
            'data/runtime/yuruna-caching-proxy.yml', 'data/runtime/yuruna-caching-proxy.yml.backup',
            'data/runtime/yuruna-caching-proxy-service.yml', 'data/runtime/caching-proxy.txt',
            'data/runtime/.caching-proxy-service.env.json', 'data/runtime/host.uuid',
            'data/runtime/outer.log', 'data/runtime/.host-service.ps1',
            'data/runtime/runner-attempts/index.json', 'data/runtime/runner-attempts/0a1b2c/runner-fault.json',
            'data/runtime/runner-attempts/0a1b2c/transcript.log', 'data/runtime/current-action.json',
            'framework/runner/status/index.html', 'data/log/cycle-copy.txt', 'data/perf/row.jsonl'))) {
        $file = Join-Path $script:Roots.Repo $relative
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $file))
        [IO.File]::WriteAllText($file, 'synthetic-fixture')
    }
    [IO.File]::WriteAllText((Join-Path $script:Roots.Log 'cycle.txt'), 'synthetic-log')
    $null = [IO.Directory]::CreateDirectory((Join-Path $script:Roots.Log 'handoff'))
    [IO.File]::WriteAllText((Join-Path $script:Roots.Log 'handoff/edge.ip.txt'), '192.0.2.15')
    [IO.File]::WriteAllText((Join-Path $script:Roots.Log 'handoff/amisad-demo-key'), 'synthetic-fixture')

    $start = $script:ServerText.IndexOf('            # Dispatch file serving by URL prefix', [StringComparison]::Ordinal)
    $end = $script:ServerText.IndexOf('                $origLocal = $req.Url.LocalPath', $start, [StringComparison]::Ordinal)
    Assert-True ($start -ge 0 -and $end -gt $start) 'the file authorization block must exist'
    $dispatch = $script:ServerText.Substring($start, $end - $start) + "`n}`n"
    $messageWriter = (Get-YurunaTestFunctionAst -Ast $ast -FunctionName 'Send-StatusMessage').Extent.Text
    $messageWriter += "`n" + ((@('Get-ServedSourceSet', 'Test-ServedSourceFile') | ForEach-Object { (Get-YurunaTestFunctionAst -Ast $ast -FunctionName $_).Extent.Text }) -join "`n")
    $artifactAssignment = $ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$servedArtifacts'
    }, $true) | Select-Object -First 1
    Assert-NotNull $artifactAssignment 'the published artifacts must exist'
    $messageWriter += "`n" + $artifactAssignment.Extent.Text
    $script:FileHarness = [scriptblock]::Create(@'
param([hashtable]$Roots, [string]$RequestPath, [string]$Method = 'GET')
$repoRoot = $Roots.Repo; $statusDir = $Roots.Status; $runtimeDir = $Roots.Runtime; $logDir = $Roots.Log
$res = [pscustomobject]@{ StatusCode = 200; ContentLength64 = 0; OutputStream = [IO.MemoryStream]::new() }
$req = [pscustomobject]@{ HttpMethod = $Method; Url = [pscustomobject]@{ LocalPath = $RequestPath } }
function Get-StatusMessageBytes { return [Text.Encoding]::UTF8.GetBytes('denied') }
function Resolve-ArchivedLogPath { return $null }
$allowed = $false
'@ + "`n" + $messageWriter + "`n" + $script:ShapeText + "`nforeach (`$one in 0) {`n" + @'
$path = [Uri]::UnescapeDataString($RequestPath).TrimStart('/') -replace '^status[/\\]', ''
'@ + "`n" + $dispatch + @'
$allowed = $true
}
$res.OutputStream.Dispose()
[pscustomobject]@{ Allowed = $allowed; Status = $res.StatusCode; File = $file; Length = $res.ContentLength64; BodyLength = $res.OutputStream.ToArray().Length }
'@)

    $configRouteStart = $script:ServerText.IndexOf('# --- REGION: /control/test-config:', [StringComparison]::Ordinal)
    $getStart = $script:ServerText.IndexOf('$snapshot = Get-YurunaConfigDocument -ID test-config -RepoRoot $repoRoot -Path $testConfigFile', $configRouteStart, [StringComparison]::Ordinal)
    $getEnd = $script:ServerText.IndexOf('$bytes = [System.Text.Encoding]::UTF8.GetBytes($json)', $getStart, [StringComparison]::Ordinal)
    Assert-True ($getStart -ge 0 -and $getEnd -gt $getStart) 'the config GET redaction must exist'
    $script:ReadView = [scriptblock]::Create('param([string]$testConfigFile); $repoRoot = Split-Path -Parent $testConfigFile; $res = @{ Headers = @{} }' + "`n" +
        $script:ServerText.Substring($getStart, $getEnd - $getStart) + "`nreturn @{ Body = `$json; ETag = `$res.Headers.ETag }")
    $merge = (Get-YurunaTestFunctionAst -Ast $ast -FunctionName 'Merge-StatusConfigDocument').Extent.Text
    $script:MergeView = [scriptblock]::Create(@'
param([string]$testConfigFile, [System.Collections.IDictionary]$parsedDoc)
$repoRoot = Split-Path -Parent $testConfigFile
$current = Get-YurunaConfigContent -ID test-config -RepoRoot $repoRoot -Path $testConfigFile -NoCache -ThrowOnError
'@ + "`n" + $merge + "`nMerge-StatusConfigDocument -Current `$current -Proposed `$parsedDoc")
    $writer = (@('Write-StatusConfigDocument', 'Get-StatusConfigProxyAddressError', 'Invoke-TestConfigWrite') | ForEach-Object {
        (Get-YurunaTestFunctionAst -Ast $ast -FunctionName $_).Extent.Text
    }) -join "`n"
    $script:WriteView = [scriptblock]::Create(@'
param([string]$testConfigFile, [System.Collections.IDictionary]$parsedDoc, [string]$IfMatch)
$repoRoot = Split-Path -Parent $testConfigFile
$reports = [Collections.Generic.List[object]]::new()
function Write-ServerErr {
    param([string]$Message)
    $reports.Add(@{text=$Message;disk=[IO.File]::ReadAllText($testConfigFile)})
}
function Send-JsonError {
    param($Response, $StatusCode, $Request, $Key, $Arguments)
    $Response.StatusCode = $StatusCode
}
function ConvertTo-JsonEscapedString { param($Value) return [string]$Value }
'@ + "`n" + $merge + "`n" + $writer + "`n" + @'
$res = [pscustomobject]@{StatusCode=200; ContentLength64=0; OutputStream=[IO.MemoryStream]::new()}
$req = [pscustomobject]@{ContentEncoding=[Text.Encoding]::UTF8;Headers=@{'If-Match'=$IfMatch}}
$body = [Text.Encoding]::UTF8.GetBytes(($parsedDoc | ConvertTo-Json -Depth 15))
Invoke-TestConfigWrite -RequestContext ([pscustomobject]@{Request=$req;Response=$res}) -BodyBytes $body
return [pscustomobject]@{Status=$res.StatusCode;Reports=$reports.ToArray()}
'@)
    $credentialStart = $script:ServerText.IndexOf("if (`$path -eq 'control/vault-credential') {", [StringComparison]::Ordinal)
    $credentialEnd = $script:ServerText.IndexOf('# --- REGION: Control endpoints', $credentialStart, [StringComparison]::Ordinal)
    Assert-True ($credentialStart -ge 0 -and $credentialEnd -gt $credentialStart) 'the vault credential route must exist'
    $script:CredentialRoute = [scriptblock]::Create(@'
param([hashtable]$Query, [string]$Key, [string]$State, [string]$Value)
$repoRoot = $script:Work
$testConfigFile = Join-Path $repoRoot 'test.config.yml'
$reads = [Collections.Generic.List[string]]::new()
$req = [pscustomobject]@{ QueryString = $Query; HttpMethod = 'GET'; Headers = @{} }
$res = [pscustomobject]@{ StatusCode = 200; ContentLength64 = 0; ContentType = ''; OutputStream = [IO.MemoryStream]::new(); Headers = @{} }
function Import-RouteModule { $true }
function Import-Extension {}
function Resolve-PageLocale { @{ Tag = 'en-US' } }
function Set-ResponseLocaleHeaders {}
function Format-CatalogMessage { param($Key, $Locale, $Arguments) $null = $Locale, $Arguments; [string]$Key }
function Get-InternalAuthenticationKey { $reads.Add('key'); $Key }
function Get-YurunaConfigValue { $reads.Add('secret'); @{ State = $State; Value = $Value; Source = 'current' } }
function Write-ServerErr {}
$path = 'control/vault-credential'
foreach ($once in 1) {
'@ + "`n" + $script:ServerText.Substring($credentialStart, $credentialEnd - $credentialStart) + "`n" + @'
}
$body = [Text.Encoding]::UTF8.GetString($res.OutputStream.ToArray())
@{ Status = $res.StatusCode; Read = $reads.ToArray(); Body = $body }
'@)
    $rsa = [Security.Cryptography.RSA]::Create(3072)
    try { $script:MirrorKey = [Convert]::ToBase64String($rsa.ExportSubjectPublicKeyInfo()) }
    finally { $rsa.Dispose() }
}

AfterAll {
    Restore-YurunaTestEnvironment -Saved $script:SavedRuntime
    Remove-YurunaTestTempDir $script:Work
}

Describe 'status file authorization uses the resolved path' {
    It 'keeps error headers on HEAD without writing response bytes' {
        $get = & $script:FileHarness $script:Roots '/runtime/client.p12' 'GET'
        $head = & $script:FileHarness $script:Roots '/runtime/client.p12' 'HEAD'
        $get.Status | Should -Be 403
        $get.BodyLength | Should -Be 6
        $head.Status | Should -Be $get.Status
        $head.Length | Should -Be $get.Length
        $head.BodyLength | Should -Be 0
    }

    It 'denies secret aliases before their bytes can be read' -TestCases @(
        @{ Path = '/yuruna-repo/operate/test.config.yml' }
        @{ Path = '/yuruna-repo/operate//test.config.yml' }
        @{ Path = '/yuruna-repo//operate/test.config.yml' }
        @{ Path = '/yuruna-repo/%2F.git/config' }
        @{ Path = '/yuruna-repo//.git/config' }
        @{ Path = '/status//ssh/yuruna_ed25519' }
        @{ Path = '/yuruna-repo/data//ssh/yuruna_ed25519' }
        @{ Path = '/runtime/host-config-ca/ca.pfx' }
        @{ Path = '/runtime//host-config-ca/server.pfx' }
        @{ Path = '/runtime/client.p12' }
        @{ Path = '/runtime/poolstorage.42.fixture.cifs.cred' }
        @{ Path = '/status/runtime/host-config-ca/ca.pfx' }
        @{ Path = '/yuruna-repo/data/runtime/poolstorage.42.fixture.cifs.cred' }
        @{ Path = '/yuruna-repo/../outside.txt' }
        # The NTFS named-stream spelling of a refused file reads the file's own
        # bytes through a name no pattern matches.
        @{ Path = '/yuruna-repo/operate/test.config.yml::$DATA' }
        @{ Path = '/runtime/host-config-ca/ca.pfx::$DATA' }
        @{ Path = '/handoff/amisad-demo-key::$DATA' }
        @{ Path = '/yuruna-repo/data/handoff/amisad-demo-key:stream' }
    ) {
        param($Path)
        $result = & $script:FileHarness $script:Roots $Path
        Assert-Equal 403 $result.Status $Path
        Assert-False $result.Allowed $Path
    }

    It 'keeps the private stores and legacy settings out of Git' {
        $repo = Get-YurunaTestRepoRoot -SuiteDirectory $PSScriptRoot
        foreach ($relative in @('config/current/test.config.yml', 'config/previous/test.config.yml/fixture.yml',
                'vault/current/vault.yml', 'vault/previous/vault.yml/fixture.yml', 'operate/test.config.yml',
                'install/setup.answers.lab.yml')) {
            git -C $repo check-ignore --no-index --quiet -- $relative
            $LASTEXITCODE | Should -Be 0 -Because $relative
        }
    }

    It 'denies all private configuration files when Git is unavailable to the checkout' {
        foreach ($relative in $script:PrivateConfigFiles) {
            $served = & $script:FileHarness $script:Roots "/yuruna-repo/$relative"
            $served.Status | Should -Be 403 -Because $relative
            $served.Allowed | Should -BeFalse -Because $relative
        }
    }

    It 'denies private configuration files even if Git lists them as tracked' {
        $tracked = Join-Path $TestDrive 'tracked-config'
        $null = [IO.Directory]::CreateDirectory($tracked)
        git -C $tracked init --quiet
        $LASTEXITCODE | Should -Be 0
        foreach ($relative in $script:PrivateConfigFiles) {
            $file = Join-Path $tracked $relative
            $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $file))
            [IO.File]::WriteAllText($file, 'synthetic-fixture')
        }
        git -C $tracked add --force -- @script:PrivateConfigFiles
        $LASTEXITCODE | Should -Be 0
        $roots = $script:Roots.Clone()
        $roots.Repo = $tracked
        foreach ($relative in $script:PrivateConfigFiles) {
            $served = & $script:FileHarness $roots "/yuruna-repo/$relative"
            $served.Status | Should -Be 403 -Because $relative
            $served.Allowed | Should -BeFalse -Because $relative
        }
    }

    # A private key is refused by the shape of its NAME, wherever it sits. A rule
    # keyed on one directory protects only the files its author remembered, and
    # a project that parks a key in a directory of its own (a hand-off folder a
    # guest downloads from) is outside every such rule. The file below exists on
    # disk in each case, so a pass means the listener refused bytes it had.
    It 'denies a private key by its name in <Path>' -TestCases @(
        @{ Path = '/handoff/amisad-demo-key' }
        @{ Path = '/handoff//amisad-demo-key' }
        @{ Path = '/status/handoff/amisad-demo-key' }
        @{ Path = '/log/handoff/amisad-demo-key' }
        @{ Path = '/yuruna-repo/data/handoff/amisad-demo-key' }
        @{ Path = '/ssh/foo_ed25519' }
        @{ Path = '/x/y/id_rsa' }
        @{ Path = '/x/y/id_ecdsa' }
        @{ Path = '/yuruna-repo/framework/runner/status/x/y/id_rsa' }
        @{ Path = '/runtime/deploy_key' }
        @{ Path = '/runtime/operator.ppk' }
    ) {
        param($Path)
        $result = & $script:FileHarness $script:Roots $Path
        Assert-Equal 403 $result.Status $Path
        Assert-False $result.Allowed $Path
    }

    It 'serves public progress and repository files' -TestCases @(
        @{ Path = '/runtime/status.json' }
        @{ Path = '/runtime//host-repair.state.json' }
        @{ Path = '/runtime/host-update.state.json' }
        @{ Path = '/runtime/host-controller.state.json' }
        @{ Path = '/yuruna-repo/README.md' }
        @{ Path = '/log/cycle.txt' }
        # The hand-off files the lab reads back.
        @{ Path = '/log/handoff/edge.ip.txt' }
    ) {
        param($Path)
        $result = & $script:FileHarness $script:Roots $Path
        Assert-Equal 200 $result.Status $Path
        Assert-True $result.Allowed $Path
        Assert-True (Test-Path -LiteralPath $result.File -PathType Leaf) $Path
    }

    # The status root keeps keys, hand-off files and extension state in folders
    # beside its pages. Those used to be served unless a name rule caught them,
    # and a hand-off folder there once held a private key; nothing reads them
    # over HTTP, so none of them is served, public halves included.
    It 'serves no folder of the status root but the performance rows and captures: <Path>' -TestCases @(
        @{ Path = '/handoff/edge.ip.txt' }
        @{ Path = '/handoff/amisad-demo-key.pub' }
        @{ Path = '/ssh/yuruna_ed25519.pub' }
        @{ Path = '/status/ssh/yuruna_ed25519.pub' }
        @{ Path = '/ssh/' }
        @{ Path = '/handoff/' }
        @{ Path = '/./' }
    ) {
        param($Path)
        $result = & $script:FileHarness $script:Roots $Path
        Assert-Equal 403 $result.Status $Path
        Assert-False $result.Allowed $Path
    }

    It 'serves from the runtime directory only the records pages and pool services read: <Path>' -TestCases @(
        @{ Path = '/runtime/current-action.json' }
        @{ Path = '/runtime/runner-attempts/index.json' }
        @{ Path = '/runtime/runner-attempts/0a1b2c/runner-fault.json' }
    ) {
        param($Path)
        $result = & $script:FileHarness $script:Roots $Path
        Assert-Equal 200 $result.Status $Path
        Assert-True $result.Allowed $Path
    }

    # The legacy proxy credential file was served for months because the deny
    # list named only the file's newer name. Every spelling below exists on disk.
    It 'refuses a runtime file that is not on the allow-list, by any route: <Path>' -TestCases @(
        @{ Path = '/runtime/yuruna-caching-proxy.yml' }
        @{ Path = '/runtime/yuruna-caching-proxy.yml.backup' }
        @{ Path = '/runtime/yuruna-caching-proxy-service.yml' }
        @{ Path = '/runtime/caching-proxy.txt' }
        @{ Path = '/runtime/.caching-proxy-service.env.json' }
        @{ Path = '/runtime/host.uuid' }
        @{ Path = '/runtime/outer.log' }
        @{ Path = '/runtime/.host-service.ps1' }
        @{ Path = '/runtime/runner-attempts/0a1b2c/transcript.log' }
        @{ Path = '//runtime/yuruna-caching-proxy.yml' }
        @{ Path = '/status/runtime/yuruna-caching-proxy.yml' }
        @{ Path = '/status//runtime/yuruna-caching-proxy.yml' }
        @{ Path = '/yuruna-repo/data/runtime/yuruna-caching-proxy.yml' }
        @{ Path = '/yuruna-repo/data/runtime/status.json' }
    ) {
        param($Path)
        $result = & $script:FileHarness $script:Roots $Path
        Assert-Equal 403 $result.Status $Path
        Assert-False $result.Allowed $Path
    }

    It 'serves committed status pages through the repository mount but never harness state: <Path>' -TestCases @(
        @{ Path = '/yuruna-repo/framework/runner/status/index.html'; Status = 200 }
        @{ Path = '/yuruna-repo/data/log/cycle-copy.txt'; Status = 403 }
        @{ Path = '/yuruna-repo/data/perf/row.jsonl'; Status = 403 }
    ) {
        param($Path, $Status)
        $result = & $script:FileHarness $script:Roots $Path
        Assert-Equal $Status $result.Status $Path
    }

    It 'does not enumerate runtime secrets through either runtime mount' -TestCases @(
        @{ Path = '/runtime/' }
        @{ Path = '/status/runtime/' }
        @{ Path = '/runtime/host-config-ca/' }
    ) {
        param($Path)
        $result = & $script:FileHarness $script:Roots $Path
        Assert-Equal 403 $result.Status $Path
        Assert-False $result.Allowed $Path
    }

    It 'shares private key and credential exclusions with the archive packer' {
        $shapes = & ([scriptblock]::Create($script:ShapeText + "`nreturn ,`$secretNameShapes"))
        foreach ($name in @('ca.pfx', 'server.p12', 'poolstorage.42.fixture.cifs.cred',
                'amisad-demo-key', 'deploy_key', 'id_rsa', 'id_ed25519', 'id_ecdsa', 'id_dsa', 'operator.ppk')) {
            $matched = @($shapes | Where-Object { $name -like $_ })
            Assert-True ($matched.Count -gt 0) "$name must be excluded from archives too"
        }
    }

    It 'leaves the public halves of keys out of the name shapes' {
        # The shapes are shared with the archive packer and the repository mount,
        # so a shape that also caught a public key or an address file would
        # silently drop it from a cycle archive and refuse it to every guest.
        $shapes = & ([scriptblock]::Create($script:ShapeText + "`nreturn ,`$secretNameShapes"))
        foreach ($name in @('amisad-demo-key.pub', 'yuruna_ed25519.pub', 'id_rsa.pub', 'edge.ip.txt',
                'handoff', 'ca.crt', 'yuruna-release-signing.pub.pem', 'ubuntu-image-signing-keys.asc')) {
            $matched = @($shapes | Where-Object { $name -like $_ })
            Assert-Equal 0 $matched.Count "$name must not match a secret name shape ($($matched -join ', '))"
        }
    }
}

# A denylist of names fails open for every file added under a name it did not
# foresee. The repository mount now serves what git tracks or would track, so
# an ignored file is refused whatever it is called.
Describe 'the repository mount serves source files only' -Skip:(-not (Get-Command git -ErrorAction SilentlyContinue)) {
    BeforeAll {
        $script:GitRoots = @{
            Repo = (Join-Path $script:Work 'gitrepo')
            Status = (Join-Path $script:Work 'gitrepo/framework/runner/status')
            Runtime = (Join-Path $script:Work 'gitrepo/data/runtime')
            Log = (Join-Path $script:Work 'gitlogs')
        }
        foreach ($dir in $script:GitRoots.Values) { $null = [IO.Directory]::CreateDirectory($dir) }
        $repo = $script:GitRoots.Repo
        function Write-Fixture { param([string]$Root, [string]$Relative) $file = Join-Path $Root $Relative; $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $file)); [IO.File]::WriteAllText($file, 'synthetic-fixture') }
        [IO.File]::WriteAllText((Join-Path $repo '.gitignore'), "operate/test.config.yml`n/data/`nprivate/`n*.secret`nproject-poc.tar.gz`n")
        foreach ($relative in @('README.md', 'framework/automation/fetch-and-execute.sh', 'framework/runner/status/index.html', 'framework/runner/status/yuruna.common.js',
                'notes/new-script.sh', 'private/notes.txt', 'creds.secret', 'project-poc.tar.gz', 'operate/test.config.yml',
                'data/perf/row.jsonl', 'data/captures/shot.png', 'data/ssh/yuruna_ed25519.pub',
                'data/handoff/edge.ip.txt', 'data/extension/authentication/users.yml', 'data/runtime/status.json',
                'data/work/project.previous/poc/db/schema.sql', 'data/work/project.incoming/poc/db/schema.sql',
                'data/vms/guest/seed.iso', 'data/lab-storage/yuruna.pool/archive.zip')) {
            Write-Fixture -Root $repo -Relative $relative
        }
        $null = & git -C $repo init -q 2>&1
        $null = & git -C $repo add README.md framework/automation framework/runner/status/index.html framework/runner/status/yuruna.common.js .gitignore 2>&1
        $null = & git -C $repo add -f data 2>&1
        Assert-Equal 0 $LASTEXITCODE 'seed the protected directory in the Git source list'
        $project = Join-Path $repo 'data/work/project'
        foreach ($relative in @('poc/db/schema.sql', '.cache/token')) { Write-Fixture -Root $project -Relative $relative }
        [IO.File]::WriteAllText((Join-Path $project '.gitignore'), ".cache/`n")
        $null = & git -C $project init -q 2>&1
        $null = & git -C $project add poc .gitignore 2>&1
    }

    It 'serves <Path> with <Status>' -TestCases @(
        @{ Path = '/yuruna-repo/README.md'; Status = 200 }
        @{ Path = '/yuruna-repo/framework/automation/fetch-and-execute.sh'; Status = 200 }
        @{ Path = '/yuruna-repo/notes/new-script.sh'; Status = 200 }
        @{ Path = '/yuruna-repo/private/notes.txt'; Status = 403 }
        @{ Path = '/yuruna-repo/creds.secret'; Status = 403 }
        @{ Path = '/yuruna-repo/operate/test.config.yml'; Status = 403 }
        @{ Path = '/yuruna-repo/project-poc.tar.gz'; Status = 200 }
        @{ Path = '/yuruna-repo/data/work/project/poc/db/schema.sql'; Status = 200 }
        @{ Path = '/yuruna-repo/data/work/project/.cache/token'; Status = 403 }
        @{ Path = '/yuruna-repo/framework/runner/status/index.html'; Status = 200 }
        @{ Path = '/yuruna-repo/data/perf/row.jsonl'; Status = 403 }
        @{ Path = '/yuruna-repo/data/'; Status = 403 }
        @{ Path = '/yuruna-repo/data/work/project.previous/poc/db/schema.sql'; Status = 403 }
        @{ Path = '/yuruna-repo/data/work/project.incoming/poc/db/schema.sql'; Status = 403 }
        @{ Path = '/yuruna-repo/data/ssh/yuruna_ed25519.pub'; Status = 403 }
        @{ Path = '/yuruna-repo/data/vms/guest/seed.iso'; Status = 403 }
        @{ Path = '/yuruna-repo/data/lab-storage/yuruna.pool/archive.zip'; Status = 403 }
        @{ Path = '/index.html'; Status = 200 }
        @{ Path = '/status/yuruna.common.js'; Status = 200 }
        @{ Path = '/perf/row.jsonl'; Status = 200 }
        @{ Path = '/captures/shot.png'; Status = 200 }
        @{ Path = '/ssh/yuruna_ed25519.pub'; Status = 403 }
        @{ Path = '/handoff/edge.ip.txt'; Status = 403 }
        @{ Path = '/extension/authentication/users.yml'; Status = 403 }
        @{ Path = '/extension/'; Status = 403 }
        @{ Path = '/runtime/status.json'; Status = 200 }
    ) {
        param($Path, $Status)
        $result = & $script:FileHarness $script:GitRoots $Path
        Assert-Equal $Status $result.Status $Path
    }
    It 'refuses a link from <Mount> to a directory outside the lab' -TestCases @(
        @{ Mount = 'work'; Request = '/yuruna-repo/data/work/project/source.txt' }
        @{ Mount = 'perf'; Request = '/perf/project/source.txt' }
        @{ Mount = 'captures'; Request = '/captures/project/source.txt' }
    ) {
        param($Mount, $Request)
        $repo = Join-Path $TestDrive $Mount
        $outside = Join-Path $TestDrive "$Mount-outside"
        $null = [IO.Directory]::CreateDirectory((Join-Path $repo 'data'))
        Write-Fixture -Root $outside -Relative 'project/source.txt'
        $null = & git -C (Join-Path $outside 'project') init -q
        $LASTEXITCODE | Should -Be 0
        $type = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
        $null = New-Item -ItemType $type -Path (Join-Path $repo "data/$Mount") -Target $outside
        $roots = $script:GitRoots.Clone()
        $roots.Repo = $repo
        $result = & $script:FileHarness $roots $Request
        $result.Status | Should -Be 403
        $result.Allowed | Should -BeFalse
    }
    It 'uses the data directory for performance records and screen captures' {
        foreach ($relative in 'perf/row.jsonl', 'captures/shot.png') {
            $result = & $script:FileHarness $script:GitRoots "/status/$relative"
            $result.File | Should -Be (Join-Path $script:GitRoots.Repo "data/$relative")
            $result.Allowed | Should -BeTrue
        }
    }
    It 'serves a source file created after the listing was read, without a restart' {
        $before = & $script:FileHarness $script:GitRoots '/yuruna-repo/framework/automation/later.sh'
        Assert-Equal 403 $before.Status 'a file git does not list yet is not served'
        [IO.File]::WriteAllText((Join-Path $script:GitRoots.Repo 'framework/automation/later.sh'), 'synthetic-fixture')
        Start-Sleep -Milliseconds 2200
        $after = & $script:FileHarness $script:GitRoots '/yuruna-repo/framework/automation/later.sh'
        Assert-Equal 200 $after.Status 'the listing is read again on a miss'
    }
}

Describe 'control routes accept the scope that covers them' {
    # A pause-scoped proof is what the pool-wide pause and continue carries; it
    # must open the four pause and resume routes and none of the others.
    BeforeAll {
        Import-Module (Join-Path $here 'Test.HostControlRoute.psm1') -Force -DisableNameChecking
    }
    It 'gives <Route> the scopes <Expected>' -TestCases @(
        @{ Route = 'control/step-pause'; Expected = 'pause' }
        @{ Route = 'control/step-resume'; Expected = 'pause' }
        @{ Route = 'control/cycle-pause'; Expected = 'pause' }
        @{ Route = 'control/cycle-resume'; Expected = 'pause' }
        @{ Route = 'control/start-cycle'; Expected = '' }
        @{ Route = 'control/test-config'; Expected = '' }
        @{ Route = 'control/host-repair'; Expected = '' }
        @{ Route = 'control/break-continue'; Expected = '' }
        @{ Route = 'control/lab-hold-release'; Expected = '' }
        @{ Route = 'control/host-diagnostic'; Expected = '' }
        @{ Route = 'control/host-update'; Expected = '' }
    ) {
        param($Route, $Expected)
        ((Get-StatusControlRouteGuard -Path $Route -Method 'POST').ProofScope -join ',') | Should -BeExactly $Expected
    }
    It 'hands the route''s scopes to the verifier' {
        $script:ServerText | Should -Match ([regex]::Escape('$ctlScope = $routeGuard.ProofScope'))
        $script:ServerText | Should -Match ([regex]::Escape('Test-YurunaControlProof -Token $ctlToken -Wire $ctlWire -Audience (Get-ArchiveHostID) -AllowedScope $ctlScope'))
    }
}

# The published tag and every proof minter read the key trimmed, so the gate
# reads it the same way: a stored copy with surrounding whitespace names the
# pool's key on /control/control-status and must accept that key's proofs.
Describe 'the control gate verifies a proof with the key value its tag is made from' {
    BeforeAll {
        Import-Module (Join-Path $here 'Test.HostConfigSync.psm1') -Force -DisableNameChecking
        $start = $script:ServerText.IndexOf('# --- REGION: Control request authorization', [StringComparison]::Ordinal)
        $end = $script:ServerText.IndexOf('# --- REGION: /control/test-config', $start, [StringComparison]::Ordinal)
        Assert-True ($start -ge 0 -and $end -gt $start) 'the control gate must exist'
        $script:ControlGate = [scriptblock]::Create(@'
param([AllowEmptyString()][string]$StoredKey, [string]$Wire, [string]$ListenerHostID, [string]$RemoteAddress = '192.0.2.10', [switch]$NoKey)
$refusals = [System.Collections.Generic.List[string]]::new()
function Import-Extension { param([string]$Area, [switch]$RequireSingle) $null = $Area, $RequireSingle }
function Get-StatusControlRouteGuard { param($Path, $Method) $null = $Path, $Method; [pscustomobject]@{ RequiresHeader = $true; ProofScope = @() } }
function Get-EffectiveUser { param([string]$LogicalUser) if (-not $NoKey -and $LogicalUser -eq 'internal-auth-key') { @{ vaultKey = 'internal-auth-key' } } }
function Test-VaultEntry { param([string]$VaultKey) $null = $VaultKey; $true }
function Get-Password { param([string]$Username) $null = $Username; $StoredKey }
function Get-ArchiveHostID { $ListenerHostID }
function Send-JsonError { param($Response, [int]$StatusCode, [string]$Json, $Request, [string]$Key, [hashtable]$Arguments, [string]$Reason) $null = $Response, $Json, $Request, $Key, $Arguments; $refusals.Add("$StatusCode|$Reason") }
$headers = [System.Net.WebHeaderCollection]::new()
$headers['X-Yuruna'] = '1'
if ($Wire) { $headers['X-Yuruna-Control'] = $Wire }
$req = [pscustomobject]@{ HttpMethod = 'POST'; Headers = $headers; RemoteEndPoint = [System.Net.IPEndPoint]::new([System.Net.IPAddress]::Parse($RemoteAddress), 50000) }
$res = [pscustomobject]@{ ContentType = ''; Headers = [System.Net.WebHeaderCollection]::new(); StatusCode = 200 }
$path = 'control/test-config'
$passed = $false
foreach ($one in 0) {
'@ + "`n" + $script:ServerText.Substring($start, $end - $start) + "`n" + @'
$passed = $true
}
[pscustomobject]@{ Passed = $passed; Refusal = ($refusals -join ',') }
'@)
        $script:GateHost = 'a' * 32
    }
    It 'accepts a proof from the key when the vault holds it with <Case>' -ForEach @(
        @{ Case = 'a trailing newline'; Stored = "fixture-key`n" }
        @{ Case = 'a trailing space'; Stored = 'fixture-key ' }
        @{ Case = 'a leading tab and a trailing CRLF'; Stored = "`tfixture-key`r`n" }
        @{ Case = 'nothing around it'; Stored = 'fixture-key' }
    ) {
        $wire = Get-YurunaControlProof -Token 'fixture-key' -Audience $script:GateHost -ExpiryUnixSeconds ([DateTimeOffset]::UtcNow.AddSeconds(120).ToUnixTimeSeconds())
        (Get-YurunaControlTag -Token $Stored.Trim()) | Should -BeExactly (Get-YurunaControlTag -Token 'fixture-key') -Because 'the tag the listener publishes names the same key'
        $gate = & $script:ControlGate -StoredKey $Stored -Wire $wire -ListenerHostId $script:GateHost
        $gate.Refusal | Should -BeNullOrEmpty
        $gate.Passed | Should -BeTrue
    }
    It 'refuses <Case> with <Expected>' -ForEach @(
        @{ Case = 'a proof from another key'; Mint = 'other-key'; Audience = ('a' * 32); Offset = 120; Stored = "fixture-key`n"; NoKey = $false; Expected = '403|proof-invalid' }
        @{ Case = 'a proof for another host'; Mint = 'fixture-key'; Audience = ('b' * 32); Offset = 120; Stored = "fixture-key`n"; NoKey = $false; Expected = '403|proof-invalid' }
        @{ Case = 'a proof that expired'; Mint = 'fixture-key'; Audience = ('a' * 32); Offset = -60; Stored = "fixture-key`n"; NoKey = $false; Expected = '403|proof-expired' }
        @{ Case = 'a proof that expires too late'; Mint = 'fixture-key'; Audience = ('a' * 32); Offset = 1300; Stored = 'fixture-key'; NoKey = $false; Expected = '403|proof-invalid' }
        @{ Case = 'a key that is only whitespace'; Mint = 'fixture-key'; Audience = ('a' * 32); Offset = 120; Stored = " `n"; NoKey = $false; Expected = '403|host-token-missing' }
        @{ Case = 'no stored key'; Mint = 'fixture-key'; Audience = ('a' * 32); Offset = 120; Stored = ''; NoKey = $true; Expected = '403|host-token-missing' }
    ) {
        $wire = Get-YurunaControlProof -Token $Mint -Audience $Audience -ExpiryUnixSeconds ([DateTimeOffset]::UtcNow.AddSeconds($Offset).ToUnixTimeSeconds())
        $gate = & $script:ControlGate -StoredKey $Stored -Wire $wire -ListenerHostId $script:GateHost -NoKey:$NoKey
        $gate.Passed | Should -BeFalse
        $gate.Refusal | Should -BeExactly $Expected
    }
    It 'refuses a remote request that carries no proof' {
        $gate = & $script:ControlGate -StoredKey "fixture-key`n" -Wire '' -ListenerHostId $script:GateHost
        $gate.Refusal | Should -BeExactly '403|proof-missing'
    }
    It 'lets a loopback caller through without a proof' {
        $gate = & $script:ControlGate -StoredKey 'fixture-key' -Wire '' -ListenerHostId $script:GateHost -RemoteAddress '127.0.0.1'
        $gate.Passed | Should -BeTrue
    }
}

# A proxy builder that enrolls the pool keeps only the HTTP status of a refused
# configuration write, so the reason a host refused it is on that host's log.
Describe 'the configuration writer logs why it refused the proxy address' {
    BeforeAll {
        $ast = [Management.Automation.Language.Parser]::ParseInput($script:ServerText, [ref]$null, [ref]$null)
        $ipHelper = (Get-YurunaTestFunctionAst -Ast $ast -FunctionName 'Get-StatusConfigProxyAddressError').Extent.Text
        $start = $script:ServerText.IndexOf("`n    `$cacheIPErr = Get-StatusConfigProxyAddressError", [StringComparison]::Ordinal) + 1
        $end = $script:ServerText.IndexOf("`n    try {`n        Write-StatusConfigDocument", $start, [StringComparison]::Ordinal) + 1
        Assert-True ($start -gt 0 -and $end -gt $start) 'the proxy address check must exist'
        $script:ProxyAddressCheck = [scriptblock]::Create(@'
param([System.Collections.IDictionary]$parsedDoc, [bool]$ValidAddress, [int]$ProxyPort)
$logged = [Collections.Generic.List[string]]::new()
$res = [pscustomobject]@{ StatusCode = 200 }
function Test-IPAddress { param([string]$Address) $null = $Address; $ValidAddress }
function Get-CachingProxyServicePort { param([string]$Scheme) $null = $Scheme; $ProxyPort }
function Write-ServerErr { param([string]$Message) $logged.Add($Message) }
function Send-JsonError { param($Response, [int]$StatusCode, [string]$Json) $null = $Json; $Response.StatusCode = $StatusCode }
function ConvertTo-JsonEscapedString { param($Value) [string]$Value }
'@ + "`n" + $ipHelper + "`nfunction Invoke-ProxyAddressCheck {`n" + $script:ServerText.Substring($start, $end - $start) + "`n" + @'
    'checked'
}
$outcome = Invoke-ProxyAddressCheck
[pscustomobject]@{ Status = $res.StatusCode; Logged = $logged.ToArray(); Continued = ($outcome -eq 'checked') }
'@)
    }
    It 'logs and refuses an address that is not an IP address' {
        $check = & $script:ProxyAddressCheck -parsedDoc @{ vmStart = @{ cachingProxyIPAddress = 'not-an-ip' } } -ValidAddress $false -ProxyPort 3128
        $check.Status | Should -Be 400
        $check.Continued | Should -BeFalse
        $check.Logged | Should -Contain "test-config write refused: vmStart.cachingProxyIPAddress='not-an-ip' is not a valid IPv4 or IPv6 address"
    }
    It 'logs and refuses an address that does not answer on the proxy port' {
        $port = Get-YurunaTestFreePort
        $check = & $script:ProxyAddressCheck -parsedDoc @{ vmStart = @{ cachingProxyIPAddress = '127.0.0.1' } } -ValidAddress $true -ProxyPort $port
        $check.Status | Should -Be 400
        $check.Continued | Should -BeFalse
        @($check.Logged | Where-Object { $_ -ceq "test-config write refused: vmStart.cachingProxyIPAddress='127.0.0.1' is not reachable on TCP :$port" }) | Should -HaveCount 1
    }
    It 'logs nothing and goes on for <Case>' -ForEach @(
        @{ Case = 'an empty proxy address'; Doc = @{ vmStart = @{ cachingProxyIPAddress = '' } } }
        @{ Case = 'a document without vmStart'; Doc = @{ custom = 'keep' } }
    ) {
        $check = & $script:ProxyAddressCheck -parsedDoc $Doc -ValidAddress $true -ProxyPort 3128
        $check.Status | Should -Be 200
        $check.Continued | Should -BeTrue
        $check.Logged | Should -HaveCount 0
    }
}

# A proxy builder that enrolls the pool keeps only the HTTP status of a read or
# save its host refused, and its warning sends the operator to that host's
# server.err for the reason. The route, the save and the body reader run here
# as the listener has them, with its own log writer and a scratch log.
Describe 'the configuration route logs each refusal it answers' {
    BeforeAll {
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($script:ServerText, [ref]$null, [ref]$null)
        $listenerCode = (@('Write-ServerErr', 'ConvertTo-JsonEscapedString', 'Get-StatusMessageBytes', 'Send-JsonError', 'Send-JsonReply',
                'Merge-StatusConfigDocument', 'Write-StatusConfigDocument', 'Get-StatusConfigProxyAddressError', 'Invoke-TestConfigWrite', 'Step-PendingRequestBody') | ForEach-Object { (Get-YurunaTestFunctionAst -Ast $ast -FunctionName $_).Extent.Text }) -join "`n"
        $start = $script:ServerText.IndexOf('# --- REGION: /control/test-config: read/write', [StringComparison]::Ordinal)
        $end = $script:ServerText.IndexOf('# --- REGION: /control/runtime-env', $start, [StringComparison]::Ordinal)
        Assert-True ($start -ge 0 -and $end -gt $start) 'the configuration route must exist'
        # The stand-ins read Fixture* names: a stand-in resolves a name through
        # its caller's scope first, where the listener's own variables answer.
        $script:ConfigRoute = [scriptblock]::Create(@'
param([string]$FixtureDirectory, [string]$FixtureMethod, [long]$FixtureLength = -1, [byte[]]$FixtureBody, [string]$FixtureBodyStatus)
$repoRoot = $FixtureDirectory
$serverLogFile = Join-Path $FixtureDirectory 'server.err'
$testConfigFile = Get-YurunaConfigPath -ID test-config -Default -RepoRoot $FixtureDirectory
function Resolve-PageLocale { param($AcceptLanguage) $null = $AcceptLanguage; [pscustomobject]@{ Tag = 'en-US' } }
function Set-ResponseLocaleHeaders { param($Response, $Locale) $null = $Response, $Locale }
function Format-CatalogMessage { param($Key, $Arguments, $Locale) $null = $Arguments, $Locale; [string]$Key }
function Get-TestConfigChannelProof { param($Document, $Nonce) $null = $Document, $Nonce }
function Add-PendingRequestBody { param($RequestContext, $Completion) $null = $RequestContext, $Completion }
function Update-StatusBoundedBodyRead { param($BodyRead) $null = $BodyRead; $FixtureBodyStatus }
function Close-StatusBoundedBodyRead { param($BodyRead) $null = $BodyRead }
'@ + "`n" + $listenerCode + "`n" + @'
$req = [pscustomobject]@{ HttpMethod = $FixtureMethod; Headers = [System.Net.WebHeaderCollection]::new()
    QueryString = [System.Collections.Specialized.NameValueCollection]::new(); ContentLength64 = $FixtureLength; ContentEncoding = [Text.Encoding]::UTF8 }
$res = [pscustomobject]@{ StatusCode = 200; ContentType = ''; ContentLength64 = 0; KeepAlive = $true
    Headers = [System.Net.WebHeaderCollection]::new(); OutputStream = [IO.MemoryStream]::new() }
$ctx = [pscustomobject]@{ Request = $req; Response = $res }
if ($FixtureBodyStatus) {
    $pendingBodies = [Collections.Generic.List[object]]::new()
    $pendingBodies.Add([pscustomobject]@{ Bytes = $FixtureBody; Tag = [pscustomobject]@{ RequestContext = $ctx
            Completion = [pscustomobject]@{ Kind = 'test-config'; MaximumBytes = 1MB; SizeMessage = 'status.api_payload_too_large_1_mb_350b49df'; Anonymous = $true } } })
    Step-PendingRequestBody
} elseif ($null -ne $FixtureBody) {
    Invoke-TestConfigWrite -RequestContext $ctx -BodyBytes $FixtureBody
} else {
    $path = 'control/test-config'
    foreach ($one in 0) {
'@ + "`n" + $script:ServerText.Substring($start, $end - $start) + "`n" + @'
    }
}
[pscustomobject]@{ Status = $res.StatusCode; Logged = @(if (Test-Path -LiteralPath $serverLogFile) { [IO.File]::ReadAllLines($serverLogFile) }) }
'@)
        function New-RouteFixture {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test fixture: makes a folder under TestDrive.')]
            param([string]$Config)
            $directory = Join-Path $TestDrive ('route-' + [guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $directory -Force
            if ($Config) {
                $file = Get-YurunaConfigPath -ID test-config -Default -RepoRoot $directory
                $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $file))
                [IO.File]::WriteAllText($file, $Config)
            }
            return $directory
        }
    }
    It 'logs <Case> once and answers <Status>' -ForEach @(
        @{ Case = 'a read on a host without test.config.yml'; Config = ''; Method = 'GET'; Length = -1; Body = $null; BodyStatus = ''; Status = 404
            Line = 'test-config read refused: .*test\.config\.yml does not exist$' }
        @{ Case = 'a read of a test.config.yml that does not parse'; Config = "repositories:`n  projectUrl: [unclosed`nvmStart: {"; Method = 'GET'; Length = -1; Body = $null; BodyStatus = ''; Status = 500
            Line = 'test-config read failed: \S' }
        @{ Case = 'a save that declares more than 1 MB'; Config = ''; Method = 'POST'; Length = (1MB + 1); Body = $null; BodyStatus = ''; Status = 413
            Line = 'test-config write refused: a body of 1048577 bytes exceeds 1 MB$' }
        @{ Case = 'a save whose body is not JSON'; Config = ''; Method = 'POST'; Length = -1; Body = '{not json'; BodyStatus = ''; Status = 400
            Line = 'test-config write refused: the body is not JSON: \S' }
        @{ Case = 'a save whose body grew past 1 MB'; Config = ''; Method = 'POST'; Length = -1; Body = $null; BodyStatus = 'too_large'; Status = 413
            Line = 'test-config write refused: the body exceeds 1048576 bytes$' }
        @{ Case = 'a save whose body did not arrive in time'; Config = ''; Method = 'POST'; Length = -1; Body = $null; BodyStatus = 'timeout'; Status = 408
            Line = 'test-config write refused: the body did not arrive in time$' }
        @{ Case = 'a save whose body could not be read'; Config = ''; Method = 'POST'; Length = -1; Body = $null; BodyStatus = 'error'; Status = 400
            Line = 'test-config write refused: the body could not be read$' }
    ) {
        $directory = New-RouteFixture -Config $Config
        $bytes = if ($null -ne $Body) { [Text.Encoding]::UTF8.GetBytes($Body) } else { $null }
        $outcome = & $script:ConfigRoute -FixtureDirectory $directory -FixtureMethod $Method -FixtureLength $Length -FixtureBody $bytes -FixtureBodyStatus $BodyStatus
        $outcome.Status | Should -Be $Status
        $outcome.Logged | Should -HaveCount 1
        $outcome.Logged[0] | Should -Match ('^\[[^\]]+\] ' + $Line)
    }
    It 'logs nothing for a read it answers' {
        $directory = New-RouteFixture -Config "setting: kept`n"
        $outcome = & $script:ConfigRoute -FixtureDirectory $directory -FixtureMethod 'GET'
        $outcome.Status | Should -Be 200
        $outcome.Logged | Should -HaveCount 0
    }
}

Describe 'the control route guard table' {
    # One table states each route's guard; the listener reads it for the
    # header check, the control proof and the preflight answer.
    BeforeAll {
        Import-Module (Join-Path $here 'Test.HostControlRoute.psm1') -Force -DisableNameChecking
    }
    It 'guards <Route> on every method' -TestCases @(
        @{ Route = 'control/start-cycle' }, @{ Route = 'control/break-continue' }, @{ Route = 'control/test-caching-proxy-service' }
        @{ Route = 'control/host-diagnostic' }, @{ Route = 'control/step-pause' }, @{ Route = 'control/step-resume' }
        @{ Route = 'control/cycle-pause' }, @{ Route = 'control/cycle-resume' }, @{ Route = 'control/lab-hold-release' }
        @{ Route = 'control/host-repair' }, @{ Route = 'control/host-update' }
    ) {
        param($Route)
        foreach ($method in @('GET', 'HEAD', 'POST', 'PUT', 'DELETE')) {
            (Get-StatusControlRouteGuard -Path $Route -Method $method).RequiresHeader | Should -BeTrue -Because "$method $Route changes state"
        }
    }
    It 'guards <Route> on its write methods only' -TestCases @(@{ Route = 'control/test-config' }, @{ Route = 'control/perf-aggregates' }) {
        param($Route)
        (Get-StatusControlRouteGuard -Path $Route -Method 'POST').RequiresHeader | Should -BeTrue
        (Get-StatusControlRouteGuard -Path $Route -Method 'PUT').RequiresHeader | Should -BeTrue
        (Get-StatusControlRouteGuard -Path $Route -Method 'GET').RequiresHeader | Should -BeFalse -Because 'the read path stays open'
        (Get-StatusControlRouteGuard -Path $Route -Method 'HEAD').RequiresHeader | Should -BeFalse
    }
    It 'leaves the read route <Route> open' -TestCases @(
        @{ Route = 'control/runner-status' }, @{ Route = 'control/control-status' }, @{ Route = 'control/host-facts' }
        @{ Route = 'control/runtime-env' }, @{ Route = 'index.html' }, @{ Route = '' }
    ) {
        param($Route)
        Get-StatusControlRouteGuard -Path $Route -Method 'POST' | Should -BeNullOrEmpty
    }
    It 'is the only guard list the listener reads, and the listener cannot start without it' {
        $script:ServerText | Should -Match ([regex]::Escape('$routeGuard = Get-StatusControlRouteGuard -Path $path -Method $req.HttpMethod'))
        $script:ServerText | Should -Match "Test\.HostControlRoute\.psm1'\) -Force -DisableNameChecking -Verbose:\`$false -ErrorAction Stop"
        $script:ServerText | Should -Not -Match "'control/start-cycle','control/break-continue'" -Because 'a second hand-kept list would drift from the table'
    }
}

# The page shows a stalled cycle and disabled recovery from this route alone, so
# what it reports is checked against the files it reads.
Describe 'runner status reports what the runtime files say' {
    BeforeAll {
        $start = $script:ServerText.IndexOf("if (`$path -eq 'control/runner-status') {", [StringComparison]::Ordinal)
        $end = $script:ServerText.IndexOf('# --- REGION: /control/control-status', $start, [StringComparison]::Ordinal)
        Assert-True ($start -ge 0 -and $end -gt $start) 'the runner-status route must exist'
        $script:RunnerStatus = [scriptblock]::Create(@'
param([string]$runtimeDir)
$serverConfigPath = 'unused'
function Test-RunnerAlive { [pscustomobject]@{ Running = $true; RunnerPid = 4242 } }
function Test-YurunaCyclePauseReached { param($RuntimeDir) Test-Path -LiteralPath (Join-Path $RuntimeDir 'proof') }
function Get-YurunaConfigContent { $null }
function Get-TestConfigValue { $null }
function Write-ServerErr { param($Message) $null = $Message }
$res = [pscustomobject]@{ ContentType = ''; Headers = [System.Collections.Generic.Dictionary[string, string]]::new(); ContentLength64 = 0; OutputStream = [IO.MemoryStream]::new() }
$path = 'control/runner-status'
foreach ($one in 0) {
'@ + "`n" + $script:ServerText.Substring($start, $end - $start) + "`n" + @'
}
[Text.Encoding]::UTF8.GetString($res.OutputStream.ToArray()) | ConvertFrom-Json
'@)
    }
    It 'names a recovery ledger that cannot be used, and nothing when it can' {
        $runtime = Join-Path $script:Work ('runner-status-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $runtime -Force
        (& $script:RunnerStatus $runtime).recoveryDisabled | Should -Be ''
        Set-Content -LiteralPath (Join-Path $runtime 'recovery.health.json') -Value '{"schemaVersion":1,"state":"ledger-unwritable"}'
        (& $script:RunnerStatus $runtime).recoveryDisabled | Should -Be 'ledger-unwritable'
    }
    It 'reports a cycle pause only when the runner gives the pause signal' {
        $runtime = Join-Path $script:Work ('runner-status-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $runtime -Force
        Set-Content -LiteralPath (Join-Path $runtime 'control.cycle-pause') -Value 'request'
        (& $script:RunnerStatus $runtime).cyclePauseReached | Should -BeFalse
        Set-Content -LiteralPath (Join-Path $runtime 'proof') -Value 'confirmed'
        (& $script:RunnerStatus $runtime).cyclePauseReached | Should -BeTrue
    }
    It 'ages the step heartbeat in UTC' {
        $runtime = Join-Path $script:Work ('runner-status-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $runtime -Force
        $heartbeat = Join-Path $runtime 'runner.stepHeartbeat'
        Set-Content -LiteralPath $heartbeat -Value 'step'
        (Get-Item -LiteralPath $heartbeat).LastWriteTimeUtc = [datetime]::UtcNow.AddSeconds(-100)
        $age = (& $script:RunnerStatus $runtime).stepHeartbeatAgeSeconds
        $age | Should -BeGreaterOrEqual 99
        $age | Should -BeLessOrEqual 105
    }
}

# A runner that is gone is reported with what its session and exit records say,
# and only when those records belong to the runner runner.pid names.
Describe 'runner status says why a runner is gone' {
    BeforeAll {
        Import-Module (Join-Path $here 'Test.SingleInstance.psm1') -Force -Global -DisableNameChecking
        $start = $script:ServerText.IndexOf("if (`$path -eq 'control/runner-status') {", [StringComparison]::Ordinal)
        $end = $script:ServerText.IndexOf('# --- REGION: /control/control-status', $start, [StringComparison]::Ordinal)
        $script:GoneStatus = [scriptblock]::Create(@'
param([string]$runtimeDir, [bool]$alive)
$serverConfigPath = 'unused'
$script:RunnerExitBootUtc = [datetime]::new(2026, 11, 7, 6, 0, 0, [DateTimeKind]::Utc)
function Test-RunnerAlive { [pscustomobject]@{ Running = $alive; RunnerPid = 4242 } }
function Get-YurunaConfigContent { $null }
function Get-TestConfigValue { $null }
function Write-ServerErr { param($Message) $null = $Message }
$res = [pscustomobject]@{ ContentType = ''; Headers = [System.Collections.Generic.Dictionary[string, string]]::new(); ContentLength64 = 0; OutputStream = [IO.MemoryStream]::new() }
$path = 'control/runner-status'
foreach ($one in 0) {
'@ + "`n" + $script:ServerText.Substring($start, $end - $start) + "`n" + @'
}
[Text.Encoding]::UTF8.GetString($res.OutputStream.ToArray()) | ConvertFrom-Json
'@)
        function Set-RunnerRecord {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test fixture: writes into a throwaway runtime directory.')]
            param([string]$Runtime, [int]$SessionPid)
            [IO.File]::WriteAllText((Join-Path $Runtime 'runner.session.json'), (@{ schemaVersion = 1; pid = $SessionPid
                startedUtc = '2026-11-07T08:00:00.0000000Z'; recordedUtc = '2026-11-07T08:00:01.0000000Z'
                hostBootUtc = '2026-11-07T06:00:00.0000000Z'; sshSession = $true; terminalProgram = $null; multiplexer = $null
                parents = @('zsh[100]', 'sshd[90]') } | ConvertTo-Json -Compress))
            [IO.File]::WriteAllText((Join-Path $Runtime 'runner.exit.json'), "{`"signal`":`"SIGHUP`",`"atUtc`":`"2026-11-07T15:35:02.0000000Z`",`"pid`":$SessionPid}")
        }
    }
    It 'names the signal, the session and the boot of a runner that is gone' {
        $runtime = Join-Path $script:Work ('runner-gone-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $runtime -Force
        Set-RunnerRecord -Runtime $runtime -SessionPid 4242
        $lastExit = (& $script:GoneStatus $runtime $false).lastExit
        $lastExit.signal | Should -Be 'SIGHUP'
        ([datetime]$lastExit.signalAtUtc).ToUniversalTime() | Should -Be ([datetime]::new(2026, 11, 7, 15, 35, 2, [DateTimeKind]::Utc))
        $lastExit.sshSession | Should -BeTrue
        @($lastExit.parents) | Should -Be @('zsh[100]', 'sshd[90]')
        $lastExit.hostRestarted | Should -BeFalse
    }
    It 'reports nothing while the runner runs, or for records of another runner' {
        $runtime = Join-Path $script:Work ('runner-gone-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $runtime -Force
        Set-RunnerRecord -Runtime $runtime -SessionPid 4242
        (& $script:GoneStatus $runtime $true).lastExit | Should -BeNullOrEmpty
        Set-RunnerRecord -Runtime $runtime -SessionPid 1717
        (& $script:GoneStatus $runtime $false).lastExit | Should -BeNullOrEmpty
    }
}

# The pool's Hosts page shows each runner's commit and start time from this
# route, read from the report the runner writes into status.json as it starts.
Describe 'host facts carry the runner''s own report' {
    It 'reports the runner''s commit and start time in host facts' {
        $start = $script:ServerText.IndexOf("if (`$path -eq 'control/host-facts')", [StringComparison]::Ordinal)
        $end = $script:ServerText.IndexOf('# --- REGION: /control/perf-aggregates', $start, [StringComparison]::Ordinal)
        ($start -ge 0 -and $end -gt $start) | Should -BeTrue -Because 'the host-facts route must exist'
        $route = $script:ServerText.Substring($start, $end - $start)
        $readStart = $route.IndexOf('$hfRunner = $null', [StringComparison]::Ordinal)
        $readEnd = $route.IndexOf('$payload = @{', [StringComparison]::Ordinal)
        ($readStart -ge 0 -and $readEnd -gt $readStart) | Should -BeTrue -Because 'the route reads the runner''s report before it builds its answer'
        $read = [scriptblock]::Create("param([string]`$statusJsonFile)`n" + $route.Substring($readStart, $readEnd - $readStart) + "`nreturn `$hfRunner")
        Import-Module (Join-Path $PSScriptRoot 'Test.Status.psm1') -Force -Global -DisableNameChecking
        $statusFile = Join-Path $script:Work ('host-facts-status-' + [guid]::NewGuid().ToString('N') + '.json')
        [IO.File]::WriteAllText($statusFile, '{"overallStatus":"pass","runnerResident":{"commitSha":"' + ('a' * 40) + '","startedAtUtc":"2026-10-25T03:13:08.1234567Z"}}')
        $runner = & $read $statusFile
        $runner.commitSha | Should -BeExactly ('a' * 40)
        $runner.startedAtUtc | Should -BeExactly '2026-10-25T03:13:08.1234567Z'
        (& $read (Join-Path $script:Work 'absent-status.json')) | Should -BeNullOrEmpty -Because 'a host with no status document reports no runner'
        $route | Should -Match 'runnerCommitSha\s*=\s*if \(\$hfRunner\) \{ \[string\]\$hfRunner\.commitSha \} else \{ '''' \}'
        $route | Should -Match 'runnerStartedAtUtc\s*=\s*if \(\$hfRunner\) \{ \[string\]\$hfRunner\.startedAtUtc \} else \{ '''' \}'
    }
}

# The runner obeys the flag files, not this reply, so an ok for a flag that was
# never written is an operator watching a pause or a release that never happens.
Describe 'pause, resume and lab-hold release answer what the flag file holds' {
    BeforeAll {
        function Get-RouteHarness {
            param([string]$StartMarker, [string]$EndMarker, [string]$Parameters)
            $start = $script:ServerText.IndexOf($StartMarker, [StringComparison]::Ordinal)
            $end = $script:ServerText.IndexOf($EndMarker, $start, [StringComparison]::Ordinal)
            Assert-True ($start -ge 0 -and $end -gt $start) "the route at '$StartMarker' must exist"
            return [scriptblock]::Create("param($Parameters)`n" + @'
$script:Refused = $null
function Write-ServerErr { param($Message) $null = $Message }
function Send-JsonError { param($Response, [int]$StatusCode, $Request, [string]$Key, [hashtable]$Arguments) $null = $Response, $Request, $Arguments; $script:Refused = [pscustomobject]@{ Status = $StatusCode; Key = $Key } }
$req = [pscustomobject]@{ HttpMethod = 'POST' }
$res = [pscustomobject]@{ ContentType = ''; Headers = [System.Collections.Generic.Dictionary[string, string]]::new(); ContentLength64 = 0; OutputStream = [IO.MemoryStream]::new() }
foreach ($one in 0) {
'@ + "`n" + $script:ServerText.Substring($start, $end - $start) + "`n" + @'
}
if ($script:Refused) { return $script:Refused }
[Text.Encoding]::UTF8.GetString($res.OutputStream.ToArray()) | ConvertFrom-Json
'@)
        }
        $script:PauseRoute = Get-RouteHarness -StartMarker "if (`$path -eq 'control/step-pause' -or" -EndMarker '# --- REGION: /control/lab-hold-release' `
            -Parameters '[string]$path, [string]$stepPauseFile, [string]$cyclePauseFile, [string]$statusJsonFile'
        $script:ReleaseRoute = Get-RouteHarness -StartMarker "if (`$path -eq 'control/lab-hold-release') {" -EndMarker '# --- REGION: /control/break-continue' `
            -Parameters '[string]$path, [string]$labHoldFile, [string]$labHoldReleaseFile'
    }
    It 'answers ok and leaves the flag for a pause it wrote' {
        $dir = Join-Path $script:Work ('pause-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $dir -Force
        $flag = Join-Path $dir 'control.step-pause'
        $reply = & $script:PauseRoute 'control/step-pause' $flag (Join-Path $dir 'control.cycle-pause') (Join-Path $dir 'status.json')
        $reply.ok | Should -BeTrue
        $reply.stepPaused | Should -BeTrue
        Test-Path -LiteralPath $flag | Should -BeTrue
    }
    It 'refuses a pause whose flag cannot be written' {
        $dir = Join-Path $script:Work ('pause-' + [guid]::NewGuid().ToString('N'))
        $reply = & $script:PauseRoute 'control/cycle-pause' (Join-Path $dir 'control.step-pause') (Join-Path $dir 'missing/control.cycle-pause') (Join-Path $dir 'status.json')
        $reply.Status | Should -Be 500
        $reply.Key | Should -BeExactly 'status.api_write_failed_detail_c07681e1'
    }
    It 'refuses a resume whose flag cannot be removed' {
        $dir = Join-Path $script:Work ('pause-' + [guid]::NewGuid().ToString('N'))
        $flag = Join-Path $dir 'control.step-pause'
        $null = New-Item -ItemType Directory -Path $flag -Force
        Set-Content -LiteralPath (Join-Path $flag 'child') -Value 'x'
        $reply = & $script:PauseRoute 'control/step-resume' $flag (Join-Path $dir 'control.cycle-pause') (Join-Path $dir 'status.json')
        $reply.Status | Should -Be 500
    }
    It 'refuses a lab-hold release whose flag cannot be written' {
        $dir = Join-Path $script:Work ('hold-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $dir -Force
        $hold = Join-Path $dir 'control.lab-hold'
        Set-Content -LiteralPath $hold -Value 'held'
        $reply = & $script:ReleaseRoute 'control/lab-hold-release' $hold (Join-Path $dir 'missing/control.lab-hold-release')
        $reply.Status | Should -Be 500
        $written = & $script:ReleaseRoute 'control/lab-hold-release' $hold (Join-Path $dir 'control.lab-hold-release')
        $written.labHoldRelease | Should -BeTrue
    }
}

Describe 'shareable configuration credential dispatch' {
    It 'checks registry metadata, key, and proof before resolving a stored value' {
        $query = @{ secret = 'transports:transports.resend.apiKey'; nonce = 'fixture-nonce'; proof = 'wrong' }
        $reply = & $script:CredentialRoute $query '' unset ''
        $reply.Status | Should -Be 404
        $reply.Read | Should -HaveCount 0
        $query.secret = 'test-config:repositories.missing'
        $unknown = & $script:CredentialRoute $query '' unset ''
        $unknown.Status | Should -Be 404
        $unknown.Read | Should -HaveCount 0
        $query.secret = 'test-config:repositories.gitHubToken'
        $reply = & $script:CredentialRoute $query '' unset ''
        $reply.Status | Should -Be 503
        $reply.Read | Should -HaveCount 1
        $reply.Read[0] | Should -BeExactly 'key'
        $reply = & $script:CredentialRoute $query 'fixture-auth-key' unset ''
        $reply.Status | Should -Be 403
        $reply.Read | Should -HaveCount 1
        $query.proof = Get-ConfigSyncProof -Token 'fixture-auth-key' -User $query.secret -Nonce $query.nonce
        $reply = & $script:CredentialRoute $query 'fixture-auth-key' unset ''
        $reply.Status | Should -Be 404
        $reply.Read | Should -HaveCount 2
        $reply.Read[1] | Should -BeExactly 'secret'
    }

    It 'seals a <State> value under the selected leaf identity' -ForEach @(
        @{ State = 'literal' }
        @{ State = 'set' }
    ) {
        $nonce = [Convert]::ToBase64String([byte[]](1..16))
        $query = @{ secret = 'test-config:repositories.gitHubToken'; nonce = $nonce }
        $query.proof = Get-ConfigSyncProof -Token 'fixture-auth-key' -User $query.secret -Nonce $nonce
        $reply = & $script:CredentialRoute $query 'fixture-auth-key' $State 'sensitive-fixture'
        $reply.Status | Should -Be 200
        $reply.Body | Should -Not -Match 'sensitive-fixture'
        $envelope = $reply.Body | ConvertFrom-Json
        Unprotect-ConfigSyncCredential -Token 'fixture-auth-key' -User $query.secret -ClientNonce $nonce -Envelope $envelope |
            Should -BeExactly 'sensitive-fixture'
        { Unprotect-ConfigSyncCredential -Token 'fixture-auth-key' -User 'another-identity' -ClientNonce $nonce -Envelope $envelope } |
            Should -Throw
    }
}

Describe 'the configuration document API' {
    BeforeAll {
        $ast = [Management.Automation.Language.Parser]::ParseInput($script:ServerText, [ref]$null, [ref]$null)
        $functionText = (@(
                'Find-StatusConfigLeaf', 'Get-StatusConfigView', 'Test-StatusConfigUserEdit',
                'Merge-StatusConfigDocument', 'Merge-StatusConfigPost', 'Get-StatusConfigProxyAddressError',
                'Invoke-StatusConfigPost', 'Invoke-StatusConfigRoute'
            ) | ForEach-Object { (Get-YurunaTestFunctionAst -Ast $ast -FunctionName $_).Extent.Text }) -join "`n"
        Import-Module (Join-Path $PSScriptRoot 'Test.PoolAdmin.psm1') -DisableNameChecking
        $script:DocumentRoute = [scriptblock]::Create(@'
param([string]$Root, [string]$Route, [string]$Method, [hashtable]$Headers = @{}, $Posted, [string]$SelectedPath)
$repoRoot = $Root
$testConfigFile = Get-YurunaConfigPath -ID test-config -Path $SelectedPath -RepoRoot $Root
$req = [pscustomobject]@{ HttpMethod = $Method; ContentLength64 = -1; ContentEncoding = [Text.Encoding]::UTF8; Headers = $Headers }
$res = [pscustomobject]@{ StatusCode = 200; ContentType = ''; Headers = [Net.WebHeaderCollection]::new(); Code = ''; Reason = ''; Json = '' }
function Send-JsonError {
    param($Response, $Request, $StatusCode, $Key, $Arguments, $Reason, $Json)
    $null = $Request, $Arguments
    $Response.StatusCode = $StatusCode
    $Response.Code = $Key
    $Response.Reason = $Reason
    $Response.Json = $Json
}
function Add-PendingRequestBody {
    param($RequestContext, $Completion)
    $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Posted -Depth 100))
    Invoke-StatusConfigPost -RequestContext $RequestContext -Completion $Completion -BodyBytes $bytes
}
function Import-RouteModule { [bool](Get-Command Test-YurunaPoolDocValid -ErrorAction SilentlyContinue) }
function Write-ServerErr {}
'@ + "`n" + $functionText + "`n" + @'
Invoke-StatusConfigRoute -RequestContext ([pscustomobject]@{ Request = $req; Response = $res }) -RoutePath $Route
$res
'@)
        function New-StatusConfigFixture {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'This prepares only a disposable test case directory.')]
            param([string]$ID, [string]$Yaml)
            $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            [void][IO.Directory]::CreateDirectory($root)
            if ($ID) {
                $path = Get-YurunaConfigPath -ID $ID -Default -RepoRoot $root
                [void][IO.Directory]::CreateDirectory((Split-Path -Parent $path))
                [IO.File]::WriteAllText($path, $Yaml)
            }
            return $root
        }
    }

    It 'lists only config document metadata and refuses vault and missing member ids' {
        $root = New-StatusConfigFixture -ID test-config -Yaml 'setting: fixture'
        $result = & $script:DocumentRoute $root 'control/config' 'GET'
        $result.StatusCode | Should -Be 200
        $rows = @($result.Json | ConvertFrom-Json -AsHashtable)
        $rows.id | Should -Contain 'test-config'
        $rows.id | Should -Not -Contain 'vault'
        $testRow = $rows | Where-Object id -EQ 'test-config'
        $testRow.Keys | Should -HaveCount 3
        $testRow.exists | Should -BeTrue
        (& $script:DocumentRoute $root 'control/config/vault' 'GET').StatusCode | Should -Be 404
        (& $script:DocumentRoute $root 'control/config/setup-answers:missing' 'GET').StatusCode | Should -Be 404
    }

    It 'lists the explicitly selected runner configuration when its default is absent' {
        $root = New-StatusConfigFixture
        $selected = Join-Path $root 'custom-runner.yml'
        [IO.File]::WriteAllText($selected, 'setting: selected')
        $result = & $script:DocumentRoute $root 'control/config' 'GET' -SelectedPath $selected
        $row = $result.Json | ConvertFrom-Json -AsHashtable | Where-Object id -EQ 'test-config'
        $row.exists | Should -BeTrue
        $row.fileName | Should -BeExactly 'custom-runner.yml'
    }

    It 'masks secrets, requires revisions, and keeps the posted marker out of storage' {
        $root = New-StatusConfigFixture -ID test-config -Yaml @'
guestSequence: [z-fixture, a-fixture]
repositories:
  gitHubToken: local-fixture-secret
  projectUrl: file:///operator/custom
  customOptions:
    custom.path: [z-first, a-second]
'@
        $templatePath = Get-YurunaConfigPath -ID test-config -Template -RepoRoot $root
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $templatePath))
        [IO.File]::WriteAllText($templatePath, @"
# Configuration editor fixture
setting: default
guestSequence: []
repositories:
  gitHubToken: ''
  projectUrl: ''

# Other template settings
lastSetting: default
"@)
        $read = & $script:DocumentRoute $root 'control/config/test-config' 'GET'
        $read.StatusCode | Should -Be 200
        $read.Json | Should -Not -Match 'local-fixture-secret'
        $view = $read.Json | ConvertFrom-Json -AsHashtable
        $view.document.repositories.gitHubToken.secret | Should -BeExactly 'set'
        $view.readOnly.secrets['repositories.gitHubToken'].literal | Should -BeTrue
        $tag = $read.Headers['ETag']
        $tag | Should -BeExactly ('"' + $view.revision + '"')
        $view.document.setting = 'edited'
        $view.document.readOnly = @{ accidental = 'view metadata' }
        $result = & $script:DocumentRoute $root 'control/config/test-config' 'POST' @{} $view.document
        $result.StatusCode | Should -Be 428
        $result.Reason | Should -BeExactly 'config_revision_required'
        $result = & $script:DocumentRoute $root 'control/config/test-config' 'POST' @{ 'If-Match' = $tag } $view.document
        $result.StatusCode | Should -Be 200
        $result.Headers['ETag'] | Should -Not -BeExactly $tag
        $result = & $script:DocumentRoute $root 'control/config/test-config' 'POST' @{ 'If-Match' = $tag } $view.document
        $result.StatusCode | Should -Be 409
        $result.Reason | Should -BeExactly 'config_revision_conflict'
        $saved = Get-YurunaConfigContent -ID test-config -RepoRoot $root -NoCache
        $saved.repositories.gitHubToken | Should -BeExactly 'local-fixture-secret'
        $saved.repositories.projectUrl | Should -BeExactly 'file:///operator/custom'
        ($saved.repositories.customOptions.'custom.path' -join ',') | Should -BeExactly 'z-first,a-second'
        ($saved.guestSequence -join ',') | Should -BeExactly 'z-fixture,a-fixture'
        $saved.Contains('readOnly') | Should -BeFalse
        $saved.setting | Should -BeExactly 'edited'
        $saved.lastSetting | Should -BeExactly 'default'
        $path = Get-YurunaConfigPath -ID test-config -Default -RepoRoot $root
        [IO.File]::ReadAllText($path) | Should -Match '(?m)^# Configuration editor fixture'
    }

    It 'masks the retired secret and preserves it through a documented save' {
        $stored = [guid]::NewGuid().ToString('N')
        $root = New-StatusConfigFixture -ID test-config -Yaml "repositories:`n  gitHubToken: ''`n  GH_TOKEN: $stored`n"
        $template = Get-YurunaConfigPath -ID test-config -Template -RepoRoot $root
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $template))
        [IO.File]::WriteAllText($template, "# Configuration editor fixture`nsetting: default`nrepositories:`n  gitHubToken: ''`n")

        $read = & $script:DocumentRoute $root 'control/config/test-config' 'GET'
        $read.StatusCode | Should -Be 200
        ($read.Json.Contains($stored)) | Should -BeFalse
        $view = $read.Json | ConvertFrom-Json -AsHashtable
        $view.document.repositories.Contains('GH_TOKEN') | Should -BeFalse
        $view.document.repositories.gitHubToken.secret | Should -BeExactly 'set'
        $hint = $view.readOnly.secrets['repositories.gitHubToken']
        $hint.literal | Should -BeTrue
        $hint.canSetReference | Should -BeFalse

        $view.document.setting = 'updated'
        $write = & $script:DocumentRoute $root 'control/config/test-config' 'POST' @{ 'If-Match' = $read.Headers['ETag'] } $view.document
        $write.StatusCode | Should -Be 200
        $saved = Get-YurunaConfigDocument -ID test-config -RepoRoot $root -NoCache
        ($saved.Content.repositories.gitHubToken -ceq $stored) | Should -BeTrue
        $saved.Content.repositories.Contains('GH_TOKEN') | Should -BeFalse
        $saved.Content.setting | Should -BeExactly 'updated'
        $saved.Text | Should -Match '(?m)^# Configuration editor fixture'
    }

    It 'creates transports with If-None-Match and preserves the empty leaf schema' {
        $root = New-StatusConfigFixture
        $initial = & $script:DocumentRoute $root 'control/config/transports' 'GET'
        $initial.StatusCode | Should -Be 200
        $initial.Headers['ETag'] | Should -BeNullOrEmpty
        ($initial.Json | ConvertFrom-Json).revision | Should -BeExactly 'absent'
        $body = @{ transports = @{ resend = @{ apiKey = @{ secret = 'unset' }; fromEmail = 'fixture@example.test' } }; subscribers = @{} }
        $result = & $script:DocumentRoute $root 'control/config/transports' 'POST' @{ 'If-None-Match' = '*' } $body
        $result.StatusCode | Should -Be 200
        (& $script:DocumentRoute $root 'control/config/transports' 'POST' @{ 'If-None-Match' = '*' } $body).StatusCode | Should -Be 409
        $saved = Get-YurunaConfigContent -ID transports -RepoRoot $root
        $saved.transports.resend.apiKey | Should -BeExactly ''
        $saved.transports.resend.fromEmail | Should -BeExactly 'fixture@example.test'
    }

    It 'previews extension framework settings and refuses to write them' {
        $root = New-StatusConfigFixture
        [void][IO.Directory]::CreateDirectory((Join-Path $root 'framework/runner/extension/notification'))
        $template = Join-Path $root 'config/template/notification.config.yml.template'
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $template))
        [IO.File]::WriteAllText($template, "active: [default]`nservice:`n  displayName: Fixture Service`n")
        $read = & $script:DocumentRoute $root 'control/config/extension:notification' 'GET'
        $read.StatusCode | Should -Be 200
        $view = $read.Json | ConvertFrom-Json -AsHashtable
        $view.revision | Should -BeExactly 'absent'
        $view.document.Keys | Should -HaveCount 1
        $view.readOnly.framework.service.displayName | Should -BeExactly 'Fixture Service'
        $body = @{ active = @('default'); service = @{ displayName = 'Replacement' } }
        $result = & $script:DocumentRoute $root 'control/config/extension:notification' 'POST' @{ 'If-None-Match' = '*' } $body
        $result.StatusCode | Should -Be 400
        $result.Reason | Should -BeExactly 'config_leaf_readonly'
        $body.Remove('service')
        $result = & $script:DocumentRoute $root 'control/config/extension:notification' 'POST' @{ 'If-None-Match' = '*' } $body
        $result.StatusCode | Should -Be 200
        $record = Get-YurunaConfigDocument -ID 'extension:notification' -RepoRoot $root
        $record.OperatorContent.Keys | Should -HaveCount 1
        $record.Content.service.displayName | Should -BeExactly 'Fixture Service'
    }

    It 'checks the lab schema while allowing schema-valid identity fields to change' {
        $root = New-StatusConfigFixture -ID 'lab:fixture' -Yaml "schemaVersion: 3`nlab:`n  name: fixture`n  createdUtc: '2025-01-01T00:00:00Z'`n"
        $read = & $script:DocumentRoute $root 'control/config/lab:fixture' 'GET'
        $read.StatusCode | Should -Be 200
        $view = $read.Json | ConvertFrom-Json -AsHashtable
        $match = @{ 'If-Match' = $read.Headers['ETag'] }
        $view.document.schemaVersion = 2
        (& $script:DocumentRoute $root 'control/config/lab:fixture' 'POST' $match $view.document).StatusCode | Should -Be 400
        $view.document.schemaVersion = 3
        $view.document.lab.name = 'renamed-fixture'
        (& $script:DocumentRoute $root 'control/config/lab:fixture' 'POST' $match $view.document).StatusCode | Should -Be 200
        (Get-YurunaConfigContent -ID 'lab:fixture' -RepoRoot $root).lab.name | Should -BeExactly 'renamed-fixture'
    }

    It 'keeps an existing user and its host-owned vault keys' {
        $root = New-StatusConfigFixture -ID users -Yaml "users:`n  fixture:`n    vaultKey: local-fixture"
        $read = & $script:DocumentRoute $root 'control/config/users' 'GET'
        $view = $read.Json | ConvertFrom-Json -AsHashtable
        $match = @{ 'If-Match' = $read.Headers['ETag'] }
        $view.readOnly.hostOnlyPaths | Should -HaveCount 2
        $body = @{ users = @{} }
        $result = & $script:DocumentRoute $root 'control/config/users' 'POST' $match $body
        $result.StatusCode | Should -Be 400
        $result.Reason | Should -BeExactly 'config_leaf_readonly'
        $body.users.fixture = @{ localOSUser = 'fixture-user'; vaultKey = 'wrong-entry' }
        (& $script:DocumentRoute $root 'control/config/users' 'POST' $match $body).StatusCode | Should -Be 400
        $body.users.fixture.vaultKey = 'local-fixture'
        (& $script:DocumentRoute $root 'control/config/users' 'POST' $match $body).StatusCode | Should -Be 200
        $saved = Get-YurunaConfigContent -ID users -RepoRoot $root
        $saved.users.fixture.vaultKey | Should -BeExactly 'local-fixture'
        $saved.users.fixture.localOSUser | Should -BeExactly 'fixture-user'
    }
}

Describe 'Syzygy dashboard NAS settings' {
    BeforeAll {
        $route = $ast.Find({ param($node)
            $node -is [Management.Automation.Language.IfStatementAst] -and
                $node.Clauses[0].Item1.Extent.Text -eq "`$syzygyPath -eq 'syzygy.json'"
        }, $true)
        $summary = Get-YurunaTestFunctionAst -Ast $ast -FunctionName 'Get-SyzygyNasSummary'
        $script:SyzygyIdentity = [scriptblock]::Create(@'
param($testConfigFile)
$repoRoot = Split-Path -Parent $testConfigFile
$serverHostPlatform = 'host.ubuntu.kvm'
$syzygyServiceName = 'yuruna-syzygy-service'
$syzygyPath = 'syzygy.json'
function Get-ArchiveHostID { '42aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' }
$req = @{ HttpMethod = 'GET' }
$res = @{ Headers = @{}; OutputStream = [IO.MemoryStream]::new() }
'@ + "`n" + $summary.Extent.Text + "`nforeach (`$one in 0) {`n" + $route.Extent.Text + "`n}`n" + @'
[Text.Encoding]::UTF8.GetString($res.OutputStream.ToArray()) | ConvertFrom-Json -AsHashtable
'@)
        Set-Content -LiteralPath (Join-Path $TestDrive 'VERSION') -Value 'fixture'
    }

    It 'reports only the six saved NAS answers, including nested parents and the shared images root' {
        $config = Join-Path $TestDrive 'saved.yml'
        $saved = @'
networkStorage:
  labFolder: labs/green
  poolStorageNetworkPath: '\\pool-nas\work\team space\labs\green\yuruna.pool'
  poolStorageSmbAccount: 'LAB\custom-pool'
  poolStorageMountPoint: '/mnt/private'
  stashStorageNetworkPath: '//stash-nas/work/labs/green/yuruna.stash/'
  stashStorageSmbAccount: 'custom-stash'
  imageStorageNetworkPath: '//images-nas/media/yuruna.images'
  imageStorageSmbAccount: 'custom-images'
  imageStorageMountPoint: '/mnt/private-images'
  imagesStoragePassword: 'private-password'
repositories:
  gitHubToken: 'vault:private-token'
'@
        [IO.File]::WriteAllText($config, $saved)
        foreach ($read in 1..2) {
            $identity = & $script:SyzygyIdentity $config
            $identity.imageStorageMode | Should -BeExactly 'nas'
            $identity.nas.Count | Should -Be 6
            $identity.nas.poolParentDirectory | Should -BeExactly '//pool-nas/work/team space'
            $identity.nas.poolAccount | Should -BeExactly 'LAB\custom-pool'
            $identity.nas.stashParentDirectory | Should -BeExactly '//stash-nas/work'
            $identity.nas.stashAccount | Should -BeExactly 'custom-stash'
            $identity.nas.imagesParentDirectory | Should -BeExactly '//images-nas/media'
            $identity.nas.imagesAccount | Should -BeExactly 'custom-images'
            ($identity | ConvertTo-Json) | Should -Not -Match 'private|vault:|labs/green'
        }
        [IO.File]::ReadAllText($config) | Should -BeExactly $saved
    }

    It 'omits a <Case> tier without removing the valid NAS settings' -ForEach @(
        @{ Case = 'credential-bearing UNC'; Path = '//login:password@nas/share/lab/yuruna.pool'; Account = 'user' }
        @{ Case = 'local path'; Path = '/mnt/share/lab/yuruna.pool'; Account = 'user' }
        @{ Case = 'different LabFolder'; Path = '//nas/share/other/yuruna.pool'; Account = 'user' }
        @{ Case = 'traversal'; Path = '//nas/share/../lab/yuruna.pool'; Account = 'user' }
        @{ Case = 'vault reference'; Path = '//nas/share/lab/yuruna.pool'; Account = 'vault:private' }
        @{ Case = 'missing account'; Path = '//nas/share/lab/yuruna.pool'; Account = '' }
    ) {
        $config = Join-Path $TestDrive 'incomplete.yml'
        $storage = @{
            labFolder = 'lab'; poolStorageNetworkPath = $Path; poolStorageSmbAccount = $Account
            stashStorageNetworkPath = '//nas/work/lab/yuruna.stash'; stashStorageSmbAccount = 'stash-user'
            imageStorageNetworkPath = '//nas/media/lab/yuruna.images'; imageStorageSmbAccount = 'invalid-images'
        }
        [IO.File]::WriteAllText($config, (@{ networkStorage = $storage } | ConvertTo-Yaml))
        $identity = & $script:SyzygyIdentity $config
        $identity.nas.Count | Should -Be 2
        $identity.nas.stashParentDirectory | Should -BeExactly '//nas/work'
        $identity.nas.stashAccount | Should -BeExactly 'stash-user'
    }

    It 'keeps local SMB paths and accounts out of the NAS summary' {
        $config = Join-Path $TestDrive 'local.yml'
        $storage = @{
            labFolder = 'lab'; labStorageRoot = '/home/private/.yuruna'
            poolStorageNetworkPath = '//host/yuruna.pool'; poolStorageSmbAccount = 'private-pool'
            imageStorageNetworkPath = '//host/yuruna.images'; imageStorageSmbAccount = 'private-images'
        }
        [IO.File]::WriteAllText($config, (@{ networkStorage = $storage } | ConvertTo-Yaml))
        $identity = & $script:SyzygyIdentity $config
        $identity.imageStorageMode | Should -BeExactly 'local'
        $identity.Contains('nas') | Should -BeFalse
        ($identity | ConvertTo-Json) | Should -Not -Match 'private'
    }
}

Describe 'configuration redaction preserves the cached and on-disk secrets' {
    It 'advertises the image mode and keeps the Syzygy images binding out of the worker view' {
        $config = Join-Path $script:Work 'images-roundtrip.yml'
        @'
networkStorage:
  imageStorageNetworkPath: '//nas/media/yuruna.images'
  imageStorageSmbAccount: 'private-images'
  imageStorageMountPoint: '/mnt/private-images'
  downloadHeadStartSeconds: 2400
setting: before
'@ | Set-Content -LiteralPath $config
        $reply = & $script:ReadView $config
        $view = $reply.Body | ConvertFrom-Json -AsHashtable
        $view.downloadAgentService.imageStorageMode | Should -BeExactly 'nas'
        $view.networkStorage.Count | Should -Be 0
        $view.setting = 'edited'
        $merged = & $script:MergeView $config $view
        [IO.File]::WriteAllText($config, ($merged | ConvertTo-Yaml))
        $saved = Read-TestConfig -Path $config -NoCache -ThrowOnError
        $saved.setting | Should -BeExactly 'edited'
        $saved.networkStorage.imageStorageNetworkPath | Should -BeExactly '//nas/media/yuruna.images'
        $saved.networkStorage.imageStorageSmbAccount | Should -BeExactly 'private-images'
        $saved.networkStorage.imageStorageMountPoint | Should -BeExactly '/mnt/private-images'
        $saved.networkStorage['downloadHeadStartSeconds'] | Should -Be 2400
    }

    It 'redacts the <Kind> in the response and preserves it on a UI save' -ForEach @(
        @{ Kind = 'literal'; Stored = 'fixture-github-literal' }
        @{ Kind = 'reference'; Stored = 'vault:fixture-github' }
    ) {
        $config = Join-Path $script:Work "roundtrip-$Kind.yml"
        [IO.File]::WriteAllText($config, "repositories:`n  gitHubToken: $Stored`nsetting: before`nsecrets:`n  token: fixture-token`n  nested:`n    password: fixture-password`n")
        $cached = Read-TestConfig -Path $config -ThrowOnError
        foreach ($iteration in 1..2) {
            $reply = & $script:ReadView $config
            $view = $reply.Body | ConvertFrom-Json -AsHashtable
            $view.repositories.Contains('gitHubToken') | Should -BeFalse
            $snapshot = Get-YurunaConfigDocument -ID test-config -RepoRoot $script:Work -Path $config
            $reply.ETag | Should -BeExactly ('"' + $snapshot.Revision + '"')
            Assert-Equal 0 $view.secrets.Count 'the response never contains secrets'
            Assert-StringEqual 'fixture-token' $cached.secrets.token 'the shared cache stays intact'
            Assert-StringEqual 'fixture-password' $cached.secrets.nested.password
        }
        $view.setting = 'edited'
        $merged = & $script:MergeView $config $view
        [IO.File]::WriteAllText($config, ($merged | ConvertTo-Yaml))
        $saved = Read-TestConfig -Path $config -NoCache -ThrowOnError
        Assert-StringEqual 'edited' $saved.setting
        Assert-StringEqual $Stored $saved.repositories.gitHubToken
        Assert-StringEqual 'fixture-token' $saved.secrets.token
        Assert-StringEqual 'fixture-password' $saved.secrets.nested.password
    }

    It 'redacts a retired secret key and keeps the operator value on an alias save' {
        $config = Join-Path $script:Work 'retired-secret.yml'
        $stored = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($config, "repositories:`n  GH_TOKEN: $stored`nsetting: before`n")
        $reply = & $script:ReadView $config
        $view = $reply.Body | ConvertFrom-Json -AsHashtable
        $view.repositories.Contains('GH_TOKEN') | Should -BeFalse
        $view.repositories.gitHubToken = 'vault:other-entry'
        (& $script:WriteView $config $view).Status | Should -Be 400
        $view.repositories.Remove('gitHubToken') | Out-Null
        $view.repositories.GH_TOKEN = 'posted-retired-value'
        $refusal = & $script:WriteView $config $view
        $refusal.Status | Should -Be 400
        ($refusal.Reports[0].text -match 'posted-retired-value') | Should -BeFalse
        $view.repositories.Remove('GH_TOKEN') | Out-Null
        $view.setting = 'updated'
        (& $script:WriteView $config $view $reply.ETag).Status | Should -Be 200

        $saved = Get-YurunaConfigContent -ID test-config -RepoRoot $script:Work -Path $config -NoCache
        ($saved.repositories.gitHubToken -ceq $stored) | Should -BeTrue
        $saved.repositories.Contains('GH_TOKEN') | Should -BeFalse
        $saved.setting | Should -BeExactly 'updated'
    }

    It 'accepts a new reference only when empty and refuses a stale alias write' {
        $config = Join-Path $script:Work 'protected-write.yml'
        [IO.File]::WriteAllText($config, "repositories:`n  projectUrl: file:///operator/original`n")
        $reply = & $script:ReadView $config
        $posted = $reply.Body | ConvertFrom-Json -AsHashtable
        $posted.repositories['gitHubToken'] = 'vault:bad entry'
        (& $script:WriteView $config $posted).Status | Should -Be 400
        $posted.repositories['gitHubToken'] = 'vault:fixture-github'
        (& $script:WriteView $config $posted $reply.ETag).Status | Should -Be 200
        $posted.repositories['gitHubToken'] = 'literal-refused'
        $refusal = & $script:WriteView $config $posted
        $refusal.Status | Should -Be 400
        $refusal.Reports[0].text | Should -Not -Match 'literal-refused'
        $posted.repositories['gitHubToken'] = @{ secret = 'set' }
        $posted.repositories.projectUrl = 'file:///operator/updated'
        (& $script:WriteView $config $posted $reply.ETag).Status | Should -Be 409
        (& $script:WriteView $config $posted).Status | Should -Be 200
        $saved = Get-YurunaConfigContent -ID test-config -RepoRoot $script:Work -Path $config -NoCache
        $saved.repositories.gitHubToken | Should -BeExactly 'vault:fixture-github'
        $saved.repositories.projectUrl | Should -BeExactly 'file:///operator/updated'
    }

    It 're-reads authoritative disk secrets even if another cached reader altered its object' {
        $config = Join-Path $script:Work 'cache.yml'
        [IO.File]::WriteAllText($config, "secrets:`n  token: disk-token`n")
        $cached = Read-TestConfig -Path $config -ThrowOnError
        $cached.secrets.Clear()
        $merged = & $script:MergeView $config ([ordered]@{ secrets = [ordered]@{} })
        Assert-StringEqual 'disk-token' $merged.secrets.token
    }
}

Describe 'control configuration writer preserves and validates mirror enrollment' {
    BeforeEach {
        $script:MirrorConfig = Join-Path $script:Work ('mirror-' + [guid]::NewGuid().ToString('N') + '.yml')
        $script:MirrorDoc = @{repositories=@{projectUrl='file:///operator/project.git';mirror=@{mode='prefer';url='http://192.0.2.8';verificationPublicKeys=@($script:MirrorKey)}};secrets=@{token='fixture-token'}}
        $script:MirrorDoc | ConvertTo-Yaml | Set-Content $script:MirrorConfig
    }

    It 'keeps omitted trust from an older editor and preserves custom repositories on disk' {
        $posted = @{repositories=@{projectUrl='file:///operator/project.git'};secrets=@{}}
        $result = & $script:WriteView $script:MirrorConfig $posted
        $result.Status | Should -Be 200
        $disk = Read-TestConfig -Path $script:MirrorConfig -NoCache -ThrowOnError
        @($disk.repositories.mirror.verificationPublicKeys) | Should -BeExactly @($script:MirrorKey)
        $disk.repositories.mirror.url | Should -BeExactly 'http://192.0.2.8'
        $disk.repositories.projectUrl | Should -BeExactly 'file:///operator/project.git'
        $disk.secrets.token | Should -BeExactly 'fixture-token'
    }

    It 'backs up and reports previous and new policy before replacing the file' {
        $before = [IO.File]::ReadAllText($script:MirrorConfig)
        $script:MirrorDoc.repositories.mirror.mode = 'off'
        $result = & $script:WriteView $script:MirrorConfig $script:MirrorDoc
        $result.Status | Should -Be 200
        $history = @(Get-YurunaConfigHistory -ID test-config -Path $script:MirrorConfig -RepoRoot $script:Work)
        $history.Count | Should -Be 1
        [IO.File]::ReadAllText($history[0].Path) | Should -BeExactly $before
        [IO.File]::Exists("$script:MirrorConfig.backup") | Should -BeFalse
        $report = @($result.Reports | Where-Object text -Like '*repositories.mirror.mode:*')
        $report.Count | Should -Be 1
        $report[0].text | Should -Match 'prefer -> off'
        $report[0].disk | Should -BeExactly $before
        (Read-TestConfig -Path $script:MirrorConfig -NoCache -ThrowOnError).repositories.mirror.mode | Should -BeExactly 'off'
    }

    It 'keeps the version a UI save replaces as a config journal entry' {
        $config = Join-Path $script:Work ('journal-' + [guid]::NewGuid().ToString('N') + '.yml')
        $script:MirrorDoc | ConvertTo-Yaml | Set-Content $config
        $before = [IO.File]::ReadAllText($config)
        $posted = @{repositories=@{projectUrl='file:///operator/project.git'};secrets=@{};setting='edited'}
        $result = & $script:WriteView $config $posted
        $result.Status | Should -Be 200
        $entries = @(Get-YurunaConfigHistory -ID test-config -Path $config -RepoRoot $script:Work)
        $entries.Count | Should -Be 1
        [IO.File]::ReadAllText($entries[0].Path) | Should -BeExactly $before
    }

    It 'leaves the file unchanged when a posted key is malformed' {
        $before = [IO.File]::ReadAllBytes($script:MirrorConfig)
        $script:MirrorDoc.repositories.mirror.verificationPublicKeys = @('invalid-key')
        $result = & $script:WriteView $script:MirrorConfig $script:MirrorDoc
        $result.Status | Should -Be 500
        [IO.File]::ReadAllBytes($script:MirrorConfig) | Should -BeExactly $before
        @($result.Reports | Where-Object text -Like '*mirror-key-invalid*').Count | Should -Be 1
    }
}

Describe 'the control identity cache follows configuration revisions' {
    It 'observes changed vault bytes even when length and modification time stay the same' {
        $repoRoot = Join-Path $TestDrive 'control-revision'
        $vault = Get-YurunaConfigPath -ID vault -RepoRoot $repoRoot
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $vault))
        [IO.File]::WriteAllText($vault, "users:`n  fixture:`n    password: first`n")
        $stamp = [IO.File]::GetLastWriteTimeUtc($vault)
        $ast = [Management.Automation.Language.Parser]::ParseInput($script:ServerText, [ref]$null, [ref]$null)
        . ([scriptblock]::Create((Get-YurunaTestFunctionAst -Ast $ast -FunctionName 'Get-ControlIdentityCached').Extent.Text))
        function Get-EffectiveUser { return $null }
        function Import-RouteModule { return $true }
        function Get-YurunaControlTag { param($Token) return "tag-$Token" }
        function Get-InternalAuthenticationKey {
            return (Get-YurunaConfigContent -ID vault -RepoRoot $repoRoot).users.fixture.password
        }
        try {
            (Get-ControlIdentityCached).Tag | Should -BeExactly 'tag-first'
            [IO.File]::WriteAllText($vault, "users:`n  fixture:`n    password: other`n")
            [IO.File]::SetLastWriteTimeUtc($vault, $stamp)
            (Get-ControlIdentityCached).Tag | Should -BeExactly 'tag-other'
        } finally {
            Remove-Variable -Name ControlIdentityCache -Scope Script -ErrorAction SilentlyContinue
        }
    }
}

Describe 'the configuration editor saves under the config write lock' {
    It 'holds the lock for the whole save and releases it afterwards' {
        Import-Module (Join-Path $PSScriptRoot 'Test.SingleFlightLock.psm1') -DisableNameChecking
        $ast = [Management.Automation.Language.Parser]::ParseInput($script:ServerText, [ref]$null, [ref]$null)
        $locked = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Write-StatusConfigDocument' }, $true)
        $locked | Should -Not -BeNullOrEmpty
        $repoRoot = Join-Path $script:Work ('lock-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $repoRoot 'framework/runner')
        $testConfigFile = Join-Path $repoRoot 'operator-selected.config.yml'
        $config = $testConfigFile
        $script:LockSeenBySave = $null
        function Merge-StatusConfigDocument {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The stand-in probes the lock before returning the posted document.')]
            param($Current, $Proposed)
            $probe = Enter-YurunaSingleFlightLock -Path "$config.lock" -WaitMilliseconds 0
            $script:LockSeenBySave = $probe.Reason
            if ($probe.Held) { Exit-YurunaSingleFlightLock -Lock $probe }
            return $Proposed
        }
        . ([scriptblock]::Create($locked.Extent.Text))
        Write-StatusConfigDocument -Document ([ordered]@{ setting = 'saved' })
        $script:LockSeenBySave | Should -Be 'held-by-this-process'
        $after = Enter-YurunaSingleFlightLock -Path "$config.lock" -WaitMilliseconds 0
        try { $after.Held | Should -BeTrue } finally { if ($after.Held) { Exit-YurunaSingleFlightLock -Lock $after } }
    }
}

Describe 'anonymous request bodies never hold the listener' {
    It 'reads <Route> through the pending reads, bounded in size and time' -TestCases @(
        @{ Route = 'control/test-config'; Kind = 'test-config' }
        @{ Route = 'control/perf-checkpoints'; Kind = 'perf-checkpoints' }
    ) {
        param($Route, $Kind)
        $start = $script:ServerText.IndexOf("if (`$path -eq '$Route') {", [StringComparison]::Ordinal)
        $start | Should -BeGreaterThan 0
        $end = $script:ServerText.IndexOf('# --- REGION: ', $start, [StringComparison]::Ordinal)
        $block = $script:ServerText.Substring($start, $end - $start)
        $block | Should -Not -Match 'InputStream' -Because 'a body read on the listener thread waits as long as the client takes'
        $block | Should -Match ("Add-PendingRequestBody -RequestContext \`$ctx -Completion \(\[pscustomobject\]@\{\s+Kind = '" + $Kind + "'[^}]*Anonymous = \`$true")
        $script:ServerText | Should -Match ("'" + $Kind + "'\s+\{ Invoke-")
    }
    It 'keeps two of the four body slots for callers that are not anonymous' {
        $ast = [Management.Automation.Language.Parser]::ParseInput($script:ServerText, [ref]$null, [ref]$null)
        $add = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Add-PendingRequestBody' }, $true)
        $add | Should -Not -BeNullOrEmpty
        $probe = [scriptblock]::Create(@'
param($AddSource)
$replies = [Collections.Generic.List[int]]::new()
function Send-JsonReply { param($Response, $Request, $StatusCode, [switch]$Close, $RetryAfter, $Body, $MessageKey) $null = $Response, $Request, $Close, $RetryAfter, $Body, $MessageKey; $replies.Add([int]$StatusCode) }
function Import-RouteModule { param($ModuleRelativePath, $RequiredCommand) $null = $ModuleRelativePath, $RequiredCommand; $true }
function New-StatusBoundedBodyRead { param($Stream, $MaxBytes, $TimeoutMs, $Tag) $null = $Stream, $MaxBytes, $TimeoutMs; [pscustomobject]@{ Tag = $Tag } }
function Step-PendingRequestBody { }
. ([scriptblock]::Create($AddSource))
$anonymous = [pscustomobject]@{ Kind = 'perf-checkpoints'; MaximumBytes = 256KB; SizeMessage = 'm'; Anonymous = $true }
$pendingBodies = [Collections.Generic.List[object]]::new()
$context = [pscustomobject]@{ Request = [pscustomobject]@{ InputStream = $null }; Response = $null }
Add-PendingRequestBody -RequestContext $context -Completion $anonymous
Add-PendingRequestBody -RequestContext $context -Completion $anonymous
Add-PendingRequestBody -RequestContext $context -Completion $anonymous
$afterAnonymous = $pendingBodies.Count
Add-PendingRequestBody -RequestContext $context -Loopback $true
[pscustomobject]@{ AfterAnonymous = $afterAnonymous; Total = $pendingBodies.Count; Refused = @($replies) }
'@)
        $result = & $probe $add.Extent.Text
        $result.AfterAnonymous | Should -Be 2 -Because 'a third anonymous body waits for a slot'
        @($result.Refused) | Should -Be @(503)
        $result.Total | Should -Be 3 -Because 'a repair is still read beside them'
    }
}

Describe 'page code is revalidated, not downloaded on every view' {
    BeforeAll {
        $ast = [Management.Automation.Language.Parser]::ParseInput($script:ServerText, [ref]$null, [ref]$null)
        $helpers = (@('Get-RepresentationETag', 'Test-RepresentationETagMatch') | ForEach-Object {
            $name = $_
            $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true).Extent.Text
        }) -join "`n"
        $open = "} elseif (`$ext -in '.css','.js') {"
        $start = $script:ServerText.IndexOf($open, [StringComparison]::Ordinal)
        $end = $script:ServerText.IndexOf("} elseif (`$ext -in '.json'", $start, [StringComparison]::Ordinal)
        Assert-True ($start -ge 0 -and $end -gt $start) 'the page-code branch must exist'
        $branch = $script:ServerText.Substring($start + $open.Length, $end - $start - $open.Length)
        $script:ServePageCode = [scriptblock]::Create("param(`$file, `$req, `$res)`n" + $helpers + "`n`$assetBytes = `$null`nforeach (`$once in 1) {`n" + $branch + "`n}`nreturn ,`$assetBytes")
        function Get-AssetResponse {
            $headers = [System.Net.WebHeaderCollection]::new()
            return [pscustomobject]@{ StatusCode = 200; Headers = $headers; OutputStream = [IO.MemoryStream]::new() }
        }
    }
    It 'sends a first load with a strong validator, answers an unchanged copy with 304, and a changed one in full' {
        $file = Join-Path $TestDrive 'yuruna.common.css'
        [IO.File]::WriteAllText($file, 'body { color: red; }')
        $first = Get-AssetResponse
        $served = & $script:ServePageCode $file ([pscustomobject]@{ Headers = @{} }) $first
        $first.Headers['Cache-Control'] | Should -Be 'no-cache'
        $etag = $first.Headers['ETag']
        $etag | Should -Match '^"[0-9a-f]{64}"$'
        $first.StatusCode | Should -Be 200
        [Text.Encoding]::UTF8.GetString($served) | Should -Be 'body { color: red; }' -Because 'the response carries the bytes the validator names'
        $again = Get-AssetResponse
        $null = & $script:ServePageCode $file ([pscustomobject]@{ Headers = @{ 'If-None-Match' = $etag } }) $again
        $again.StatusCode | Should -Be 304
        [IO.File]::WriteAllText($file, 'body { color: blue; }')
        $changed = Get-AssetResponse
        $null = & $script:ServePageCode $file ([pscustomobject]@{ Headers = @{ 'If-None-Match' = $etag } }) $changed
        $changed.StatusCode | Should -Be 200
        $changed.Headers['ETag'] | Should -Not -Be $etag
    }
    It 'keeps runtime data out of any cache' {
        $script:ServerText | Should -Match "\} elseif \(\`$ext -in '\.json','\.txt','\.sh','\.ps1','\.psm1','\.yml','\.yaml','\.md'\) \{\s+\`$res\.Headers\.Add\('Cache-Control', 'no-store, no-cache, must-revalidate'\)"
    }
}
