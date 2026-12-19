<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42154628-5182-4e24-a0c2-c2fc54dcc1d2
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna configuration revision provider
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

Import-Module (Join-Path $PSScriptRoot 'Yuruna.Common.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Yuruna.Globalization.psm1') -DisableNameChecking

$script:YurunaConfigRoot = $null
$script:YurunaConfigCache = [System.Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)

$script:YurunaConfigRegistry = [ordered]@{
    'test-config' = @{
        Store = 'config'; FileName = 'test.config.yml'; Current = 'config/current/test.config.yml'
        Template = 'config/template/test.config.yml.template'; Seed = 'copy'; Merge = 'allow-list'
        Renderer = 'documented'; Policy = 'framework/runner/modules/Test.TemplateReconciliation.psm1'; Lock = 'document'
        SecretPaths = @(
            @{ Segments = @('repositories', 'gitHubToken'); Shareable = $true; VaultKey = 'github-token' }
            @{ Segments = @('secrets'); Shareable = $false }
        )
    }
    users = @{
        Store = 'config'; FileName = 'users.yml'; Current = 'config/current/users.yml'
        Template = 'config/template/users.yml.template'; Seed = 'copy'
        Merge = 'append-template-entries'; Policy = 'framework/runner/extension/authentication/default.psm1'; Lock = 'vault'
        Schema = 'users.schema.yml'
        HostOnlyPaths = @(
            @{ Segments = @('users', '*', 'vaultKey') }
            @{ Segments = @('users', '*', 'localOSPasswordRef') }
        )
    }
    transports = @{
        Store = 'config'; FileName = 'transports.yml'; Current = 'config/current/transports.yml'
        Template = 'config/template/transports.yml.template'; Seed = 'never'
        Schema = 'notification.transports.schema.yml'
        SecretPaths = @(
            @{ Segments = @('transports', 'resend', 'apiKey'); Shareable = $false; VaultKey = 'resend-api-key' }
        )
    }
    extension = @{
        Store = 'config'; FileName = '{0}.config.yml'; Current = 'config/current/{0}.config.yml'
        Template = 'config/template/{0}.config.yml.template'; Seed = 'never'; Merge = 'operator-keys'
        Schema = 'extension-config.schema.yml'
    }
    lab = @{
        Store = 'config'; FileName = 'lab.{0}.yml'; Current = 'config/current/lab.{0}.yml'
        Seed = 'writer'; Schema = 'lab.schema.yml'; Directory = 'config/current'; FilePattern = '^lab\.(?<member>.+)\.yml$'
    }
    'setup-answers' = @{
        Store = 'config'; FileName = 'setup.answers.{0}.yml'; Current = 'config/current/setup.answers.{0}.yml'
        Seed = 'writer'; Directory = 'config/current'; FilePattern = '^setup\.answers\.(?<member>.+)\.yml$'
    }
    vault = @{
        Store = 'vault'; FileName = 'vault.yml'; Current = 'vault/current/vault.yml'
        Seed = 'writer'; Lock = 'vault'; Schema = 'vault.schema.yml'
    }
    'lab-vault' = @{
        Store = 'vault'; FileName = 'lab.{0}.vault.yml'; Current = 'vault/current/lab.{0}.vault.yml'
        Seed = 'writer'; Lock = 'vault'; Schema = 'lab.vault.schema.yml'
        Directory = 'vault/current'; FilePattern = '^lab\.(?<member>.+)\.vault\.yml$'
    }
    'gcp-access-key' = @{
        Store = 'vault'; FileName = 'gcp-access-key.json'; Current = 'vault/current/gcp-access-key.json'
        Template = 'vault/template/gcp-access-key.json.template'; Provider = 'json-file'; Seed = 'never'
    }
}

$script:YurunaConfigIDPattern = '^(test-config|users|transports|vault|gcp-access-key|(extension|lab|lab-vault|setup-answers):[A-Za-z0-9][A-Za-z0-9._-]{0,63})\z'

function Resolve-YurunaConfigFilePath {
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)

    return [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path))
}

function Get-YurunaConfigRoot {
    [OutputType([string])]
    param([string]$RepoRoot)

    if ($RepoRoot) { return Resolve-YurunaConfigFilePath -Path $RepoRoot }
    if ($script:YurunaConfigRoot) { return $script:YurunaConfigRoot }

    $moduleRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    if (Test-Path -LiteralPath (Join-Path $moduleRoot 'operate/Start-TestRunner.ps1') -PathType Leaf) {
        return (Resolve-YurunaConfigFilePath -Path $moduleRoot)
    }
    if ($env:YURUNA_ROOT) { return Resolve-YurunaConfigFilePath -Path $env:YURUNA_ROOT }
    throw 'config-root-unavailable: supply the Yuruna checkout with -RepoRoot or YURUNA_ROOT.'
}

function Set-YurunaConfigRoot {
    <# .SYNOPSIS
        Set or clear the checkout root for the current PowerShell session.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Position = 0)][AllowNull()][string]$RepoRoot)

    if ($PSCmdlet.ShouldProcess('Yuruna configuration session', 'Set checkout root')) {
        $script:YurunaConfigRoot = if ($RepoRoot) { Resolve-YurunaConfigFilePath -Path $RepoRoot }
    }
}

function Resolve-YurunaConfigLocation {
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$ID,
        [string]$Path,
        [string]$RepoRoot,
        [switch]$IgnoreOverride
    )

    if ($ID -cnotmatch $script:YurunaConfigIDPattern) {
        throw 'config-id-invalid: expected a registered configuration document id.'
    }
    $RepoRoot = Get-YurunaConfigRoot -RepoRoot $RepoRoot
    $family, $member = $ID.Split(':', 2)
    $definition = $script:YurunaConfigRegistry[$family]
    $defaultPath = Join-Path $RepoRoot ($definition.Current -f $member)
    $templatePath = if ($definition.Template) { Join-Path $RepoRoot ($definition.Template -f $member) }
    if ($family -eq 'extension' -and
        (-not [IO.Directory]::Exists((Join-Path $RepoRoot "framework/runner/extension/$member")) -or -not [IO.File]::Exists($templatePath))) {
        throw 'config-id-invalid: the extension area does not have a manifest template.'
    }
    if (-not $Path) {
        $Path = if ($ID -eq 'test-config' -and -not $IgnoreOverride -and $env:YURUNA_CONFIG_PATH) { $env:YURUNA_CONFIG_PATH } else { $defaultPath }
    }
    $Path = Resolve-YurunaConfigFilePath -Path $Path
    $comparison = if ([OperatingSystem]::IsLinux()) { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
    if ($ID -eq 'test-config' -and -not [string]::Equals($Path, $defaultPath, $comparison)) {
        $legacy = Resolve-YurunaCanonicalPath -Path (Join-Path $RepoRoot 'operate/test.config.yml')
        $selected = Resolve-YurunaCanonicalPath -Path $Path
        if ($legacy.Resolved -and $selected.Resolved -and [string]::Equals($legacy.Path, $selected.Path, $comparison)) {
            $Path = $defaultPath
        }
    }
    $fileName = $definition.FileName -f $member
    $managed = [string]::Equals($Path, $defaultPath, $comparison)
    $previousRoot = if ($managed) { Join-Path $RepoRoot "$($definition.Store)/previous" }
    return @{
        Id = $ID
        KeepHistory = $true
        Family = $family
        Store = $definition.Store
        FileName = $fileName
        Template = $definition.Template
        TemplatePath = $templatePath
        Provider = if ($definition.Provider) { $definition.Provider } else { 'yaml-file' }
        Seed = $definition.Seed
        Merge = if ($definition.Merge) { $definition.Merge } else { 'none' }
        Renderer = if ($definition.Renderer) { $definition.Renderer } else { 'plain' }
        Policy = $definition.Policy
        SecretPaths = @($definition.SecretPaths | Where-Object { $null -ne $_ })
        HostOnlyPaths = @($definition.HostOnlyPaths | Where-Object { $null -ne $_ })
        Lock = if ($definition.Lock) { $definition.Lock } else { 'document' }
        Schema = $definition.Schema
        RepoRoot = $RepoRoot
        Path = $Path
        DefaultPath = $defaultPath
        Managed = $managed
        LockPath = "$Path.lock"
        VaultPath = Join-Path $RepoRoot $script:YurunaConfigRegistry.vault.Current
        PreviousRoot = $previousRoot
        PreviousPath = if ($managed) { Join-Path $previousRoot $fileName } else { "$Path.previous" }
        HistoryExtension = [IO.Path]::GetExtension($fileName)
    }
}

function Get-YurunaConfigPath {
    <# .SYNOPSIS
        Locate a configuration document, its template, or its previous versions.
    .PARAMETER OverrideOnly
        Return only a selected path that identifies a different file from the
        checkout default. Return an explicit $null for the default to remove
        the environment variable when a caller assigns the result.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$ID,
        [switch]$Template,
        [switch]$Previous,
        [switch]$Default,
        [switch]$OverrideOnly,
        [string]$RepoRoot,
        [string]$Path
    )

    $location = Resolve-YurunaConfigLocation -ID $ID -RepoRoot $RepoRoot -Path $Path -IgnoreOverride:$Default
    if ($Default) { return $location.DefaultPath }
    if ($Template) { return $location.TemplatePath }
    if ($Previous) { return $location.PreviousPath }
    if ($OverrideOnly) {
        if ($location.Managed) { return $null }
        $selected = Resolve-YurunaCanonicalPath -Path $location.Path
        $defaultPath = Resolve-YurunaCanonicalPath -Path $location.DefaultPath
        $comparison = if ([OperatingSystem]::IsLinux()) { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
        if ($selected.Resolved -and $defaultPath.Resolved -and [string]::Equals($selected.Path, $defaultPath.Path, $comparison)) {
            return $null
        }
    }
    return $location.Path
}

function Test-YurunaConfigParser {
    [OutputType([bool])]
    param([hashtable]$Location)

    return $Location.Provider -eq 'json-file' -or $null -ne (Get-Command ConvertFrom-Yaml -ErrorAction SilentlyContinue)
}

function ConvertFrom-YurunaConfigText {
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)][hashtable]$Location,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text
    )

    if (-not (Test-YurunaConfigParser -Location $Location)) {
        throw 'config-parser-unavailable: powershell-yaml is required to read YAML configuration.'
    }
    $Text = $Text.TrimStart([char]0xFEFF)
    try {
        $content = if ($Location.Provider -eq 'json-file') {
            ConvertFrom-Json -InputObject $Text -AsHashtable -Depth 100 -NoEnumerate -ErrorAction Stop
        } else {
            ConvertFrom-Yaml -Yaml $Text -Ordered -ErrorAction Stop
        }
    } catch {
        # Parser messages can quote the input, including cleartext credentials.
        throw "config-corrupt: '$($Location.Path)' could not be parsed."
    }
    if ($content -isnot [System.Collections.IDictionary]) {
        $failure = [IO.InvalidDataException]::new("config-corrupt: '$($Location.Path)' does not contain a mapping.")
        if ($null -ne $content) { $failure.Data['YurunaConfigIssue'] = 'not-mapping' }
        throw $failure
    }
    return $content
}

function ConvertTo-YurunaConfigText {
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][hashtable]$Location,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Content
    )

    if ($Location.Provider -eq 'json-file') {
        return (ConvertTo-Json -InputObject $Content -Depth 100 -ErrorAction Stop)
    }
    if (-not (Get-Command ConvertTo-Yaml -ErrorAction SilentlyContinue)) {
        throw 'config-parser-unavailable: powershell-yaml is required to render YAML configuration.'
    }
    return (ConvertTo-Yaml -Data $Content -ErrorAction Stop)
}

function Copy-YurunaConfigContent {
    param([AllowNull()]$Content)

    if ($Content -is [System.Collections.IDictionary]) {
        $comparer = if ($Content -is [System.Management.Automation.OrderedHashtable]) {
            [StringComparer]::Ordinal
        } else {
            [StringComparer]::OrdinalIgnoreCase
        }
        $copy = [System.Collections.Specialized.OrderedDictionary]::new($comparer)
        foreach ($key in $Content.Keys) { $copy.Add($key, (Copy-YurunaConfigContent -Content $Content[$key])) }
        return ,$copy
    }
    if ($Content -is [System.Collections.IList]) {
        $copy = [object[]]::new($Content.Count)
        for ($i = 0; $i -lt $Content.Count; $i++) { $copy[$i] = Copy-YurunaConfigContent -Content $Content[$i] }
        return ,$copy
    }
    return $Content
}

function Clear-YurunaConfigCache {
    <# .SYNOPSIS
        Drop cached configuration parses and their last good results.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param()

    if ($PSCmdlet.ShouldProcess('Yuruna configuration session', 'Clear parse cache')) {
        $script:YurunaConfigCache.Clear()
    }
}

function Get-YurunaConfigRevision {
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)

    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
}

function Read-YurunaConfigFile {
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][hashtable]$Location,
        [string]$FilePath = $Location.Path,
        [switch]$NoCache,
        [switch]$SkipParse,
        [switch]$LastGoodOnError
    )

    # An absent current copy is normal. Test-Path with Stop also distinguishes
    # a missing path from an access error raised by the file system provider.
    if (-not (Test-Path -LiteralPath $FilePath -ErrorAction Stop)) {
        return @{ Exists = $false; Content = $null; Text = $null; Revision = 'absent'; Bytes = $null }
    }
    try {
        # Keep readers compatible with an atomic replacement on Windows.
        $stream = [IO.File]::Open($FilePath, 'Open', 'Read', 'ReadWrite, Delete')
    } catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] {
        return @{ Exists = $false; Content = $null; Text = $null; Revision = 'absent'; Bytes = $null }
    }
    try {
        $buffer = [IO.MemoryStream]::new()
        try {
            $stream.CopyTo($buffer)
            $bytes = $buffer.ToArray()
        } finally { $buffer.Dispose() }
    } finally { $stream.Dispose() }

    $revision = Get-YurunaConfigRevision -Bytes $bytes
    $text = [Text.Encoding]::UTF8.GetString($bytes)
    $snapshot = @{ Exists = $true; Content = $null; Text = $text; Revision = $revision; Bytes = $bytes }
    if ($SkipParse) { return $snapshot }

    $cacheKey = "$($Location.Provider)|$FilePath"
    $cached = $script:YurunaConfigCache[$cacheKey]
    if (-not $NoCache -and $cached -and $cached.Revision -eq $revision) {
        $snapshot.Content = Copy-YurunaConfigContent -Content $cached.Content
        return $snapshot
    }
    try {
        $snapshot.Content = ConvertFrom-YurunaConfigText -Location $Location -Text $text
    } catch {
        $problem = $_.Exception.Message
        $hasRecoveryHint = $Location.Id -eq 'test-config' -and $FilePath -ceq $Location.Path -and
            $FilePath -cne $Location.TemplatePath -and $problem -like 'config-corrupt:*'
        if ($hasRecoveryHint) {
            $hint = Format-YurunaOperatorMessage -Key 'runner.config_corrupt_restore' -Arguments @{
                path = $FilePath; previousPath = $Location.PreviousPath
            }
            $problem = "$problem $hint"
        }
        if (-not $LastGoodOnError -or -not $cached) {
            if ($hasRecoveryHint) {
                $failure = [IO.InvalidDataException]::new($problem, $_.Exception)
                if ($_.Exception.Data.Contains('YurunaConfigIssue')) {
                    $failure.Data['YurunaConfigIssue'] = $_.Exception.Data['YurunaConfigIssue']
                }
                throw $failure
            }
            throw
        }
        if ($cached.Warned.Add($revision)) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.config_last_good_used' -Arguments @{
                path = $FilePath
                problem = $problem
            })
        }
        # The fallback describes an earlier version. It must not be reused as
        # the input to a write against the broken file's revision.
        $snapshot.Content = Copy-YurunaConfigContent -Content $cached.Content
        $snapshot.Revision = $null
        return $snapshot
    }
    $script:YurunaConfigCache[$cacheKey] = @{
        Revision = $revision
        Content = Copy-YurunaConfigContent -Content $snapshot.Content
        Warned = if ($cached) { ,$cached.Warned } else { ,([System.Collections.Generic.HashSet[string]]::new()) }
    }
    if ($script:YurunaConfigCache.Count -gt 64) { $script:YurunaConfigCache.RemoveAt(0) }
    return $snapshot
}

function Assert-YurunaConfigFileRevision {
    param([hashtable]$Location, [AllowNull()][string]$ExpectedRevision)

    if ($ExpectedRevision) {
        $current = Read-YurunaConfigFile -Location $Location -SkipParse
        if ($current.Revision -cne $ExpectedRevision) {
            throw "config-revision-conflict: '$($Location.Path)' changed since it was read."
        }
    }
}

function Write-YurunaConfigProviderFile {
    [OutputType([string])]
    param([hashtable]$Location, [hashtable]$Arguments)

    Assert-YurunaConfigFileRevision -Location $Location -ExpectedRevision $Arguments.ExpectedRevision
    Import-Module (Join-Path $PSScriptRoot 'Yuruna.StateFile.psm1') -DisableNameChecking -ErrorAction Stop
    try {
        $written = Write-YurunaStateFile -Path $Location.Path -Content $Arguments.Text -ClearReadOnly -RetryRename -Private -ThrowOnFailure -Confirm:$false
    } catch {
        throw "config-write-failed: $($Location.Path) could not be replaced."
    }
    if (-not $written) { throw "config-write-failed: $($Location.Path) could not be replaced." }
    return (Get-YurunaConfigRevision -Bytes ([Text.Encoding]::UTF8.GetBytes($Arguments.Text)))
}

function Get-YurunaConfigPreviousFilePath {
    [OutputType([string])]
    param([hashtable]$Location, [string]$Version)

    if ($Version -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$' -or -not $Version.EndsWith($Location.HistoryExtension, [StringComparison]::Ordinal)) {
        throw 'config-version-invalid: expected a configuration history filename.'
    }
    return (Join-Path $Location.PreviousPath $Version)
}

function Get-YurunaConfigProviderHistory {
    param([hashtable]$Location)

    if (-not [IO.Directory]::Exists($Location.PreviousPath)) { return }
    foreach ($entry in (Get-ChildItem -LiteralPath $Location.PreviousPath -Filter "*$($Location.HistoryExtension)" -File | Sort-Object Name -Descending)) {
        [pscustomobject]@{ Name = $entry.Name; Path = $entry.FullName; LastWriteTimeUtc = $entry.LastWriteTimeUtc }
    }
}

function Save-YurunaConfigProviderPrevious {
    [OutputType([string])]
    param([hashtable]$Location, [hashtable]$Arguments)

    $path = Get-YurunaConfigPreviousFilePath -Location $Location -Version $Arguments.Version
    Import-Module (Join-Path $PSScriptRoot 'Yuruna.StateFile.psm1') -DisableNameChecking -ErrorAction Stop
    if ($Location.PreviousRoot) { Set-DirectoryPrivate -Path $Location.PreviousRoot -Confirm:$false }
    Set-DirectoryPrivate -Path $Location.PreviousPath -Confirm:$false
    $stream = [IO.File]::Open($path, 'CreateNew', 'Write', 'None')
    try {
        if (-not [OperatingSystem]::IsWindows()) { [IO.File]::SetUnixFileMode($path, [IO.UnixFileMode]'UserRead, UserWrite') }
        $bytes = $Arguments.Snapshot.Bytes
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
    } catch {
        $stream.Dispose()
        [IO.File]::Delete($path)
        throw
    } finally { $stream.Dispose() }
    foreach ($old in (Get-YurunaConfigProviderHistory -Location $Location | Select-Object -Skip 20)) {
        Remove-Item -LiteralPath $old.Path -Force -ErrorAction SilentlyContinue -Confirm:$false
    }
    return $path
}

function Get-YurunaConfigFamilyMember {
    [OutputType([string])]
    param([string]$RepoRoot, [string]$Family)

    $definition = $script:YurunaConfigRegistry[$Family]
    if ($Family -eq 'extension') {
        $dir = Join-Path $RepoRoot 'framework/runner/extension'
        if ([IO.Directory]::Exists($dir)) {
            foreach ($area in (Get-ChildItem -LiteralPath $dir -Directory)) {
                $id = "extension:$($area.Name)"
                $manifest = Join-Path $RepoRoot ($definition.Template -f $area.Name)
                if ($id -cmatch $script:YurunaConfigIDPattern -and [IO.File]::Exists($manifest)) { $id }
            }
        }
    } elseif ($definition.Directory) {
        $dir = Join-Path $RepoRoot $definition.Directory
        if ([IO.Directory]::Exists($dir)) {
            foreach ($file in (Get-ChildItem -LiteralPath $dir -File)) {
                if ($file.Name -cmatch $definition.FilePattern) {
                    $id = "${Family}:$($Matches.member)"
                    if ($id -cmatch $script:YurunaConfigIDPattern) { $id }
                }
            }
        }
    } elseif ($Family -ne 'lab') {
        $Family
    }
}

function Get-YurunaConfigProviderFileList {
    [OutputType([string])]
    param([hashtable]$Location, [hashtable]$Arguments)

    foreach ($id in (Get-YurunaConfigFamilyMember -RepoRoot $Location.RepoRoot -Family $Arguments.Family)) {
        $candidate = Resolve-YurunaConfigLocation -ID $id -RepoRoot $Location.RepoRoot
        if ([IO.File]::Exists($candidate.Path)) { $id }
    }
}

$script:YurunaConfigFileProvider = @{
    Read = {
        param($location, $arguments)
        Read-YurunaConfigFile -Location $location -NoCache:([bool]$arguments.NoCache) `
            -SkipParse:([bool]$arguments.SkipParse) -LastGoodOnError:([bool]$arguments.LastGoodOnError)
    }
    Write = {
        param($location, $arguments)
        Write-YurunaConfigProviderFile -Location $location -Arguments $arguments
    }
    Remove = {
        param($location, $arguments)
        Assert-YurunaConfigFileRevision -Location $location -ExpectedRevision $arguments.ExpectedRevision
        [IO.File]::Delete($location.Path)
    }
    Exists = {
        param($location)
        [IO.File]::Exists($location.Path)
    }
    List = {
        param($location, $arguments)
        Get-YurunaConfigProviderFileList -Location $location -Arguments $arguments
    }
    SavePrevious = {
        param($location, $arguments)
        Save-YurunaConfigProviderPrevious -Location $location -Arguments $arguments
    }
    ListPrevious = {
        param($location)
        Get-YurunaConfigProviderHistory -Location $location
    }
    ReadPrevious = {
        param($location, $arguments)
        $path = Get-YurunaConfigPreviousFilePath -Location $location -Version $arguments.Version
        Read-YurunaConfigFile -Location $location -FilePath $path -NoCache -SkipParse:([bool]$arguments.SkipParse)
    }
}

$script:YurunaConfigProviders = @{
    'yaml-file' = $script:YurunaConfigFileProvider
    'json-file' = $script:YurunaConfigFileProvider
}

function Invoke-YurunaConfigProvider {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Location,
        [Parameter(Mandatory)]
        [ValidateSet('Read', 'Write', 'Remove', 'Exists', 'List', 'SavePrevious', 'ListPrevious', 'ReadPrevious')]
        [string]$Operation,
        [hashtable]$Arguments = @{}
    )

    $provider = $script:YurunaConfigProviders[$Location.Provider]
    if (-not $provider -or -not $provider[$Operation]) {
        throw "config-provider-unavailable: '$($Location.Provider)' cannot perform '$Operation'."
    }
    return (& $provider[$Operation] $Location $Arguments)
}

function Get-YurunaConfigDocumentInfo {
    <# .SYNOPSIS
        Return the descriptor fields required by the configuration API without reading a current copy.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$ID, [string]$RepoRoot)
    $location = Resolve-YurunaConfigLocation -ID $ID -RepoRoot $RepoRoot
    $hostOnlyPaths = @(foreach ($row in $location.HostOnlyPaths) { ,([string[]]$row.Segments.Clone()) })
    return [pscustomobject]@{
        Id = $location.Id
        Store = $location.Store
        Seed = $location.Seed
        Merge = $location.Merge
        Schema = $location.Schema
        HostOnlyPaths = $hostOnlyPaths
    }
}

function Get-YurunaConfigDocumentList {
    <# .SYNOPSIS
        List registered configuration documents and their availability.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('config', 'vault')][string]$Store,
        [ValidateSet('test-config', 'users', 'transports', 'extension', 'lab', 'setup-answers', 'vault', 'lab-vault', 'gcp-access-key')]
        [string]$Family,
        [string]$RepoRoot,
        [string]$TestConfigPath
    )

    $RepoRoot = Get-YurunaConfigRoot -RepoRoot $RepoRoot
    foreach ($name in $script:YurunaConfigRegistry.Keys) {
        if ($Family -and $Family -ne $name) { continue }
        if ($Store -and $Store -ne $script:YurunaConfigRegistry[$name].Store) { continue }
        $ids = switch ($name) {
            'extension' { Get-YurunaConfigFamilyMember -RepoRoot $RepoRoot -Family $name }
            { $_ -in 'lab', 'lab-vault', 'setup-answers' } {
                $familyLocation = Resolve-YurunaConfigLocation -ID "${name}:listing" -RepoRoot $RepoRoot
                Invoke-YurunaConfigProvider -Location $familyLocation -Operation List -Arguments @{ Family = $name }
            }
            default { $name }
        }
        foreach ($id in ($ids | Sort-Object)) {
            $path = if ($id -eq 'test-config') { $TestConfigPath }
            $location = Resolve-YurunaConfigLocation -ID $id -RepoRoot $RepoRoot -Path $path
            [pscustomobject]@{
                Id = $id
                FileName = [IO.Path]::GetFileName($location.Path)
                Store = $location.Store
                Exists = Invoke-YurunaConfigProvider -Location $location -Operation Exists
                TemplateExists = [IO.File]::Exists($location.TemplatePath)
            }
        }
    }
}

$script:ConfigLockDepth = [Collections.Generic.Dictionary[string, int]]::new(
    $(if ([OperatingSystem]::IsLinux()) { [StringComparer]::Ordinal } else { [StringComparer]::OrdinalIgnoreCase })
)
$script:ConfigPolicies = @{}

function Register-YurunaConfigPolicy {
    <# .SYNOPSIS
        Register a template reconciliation policy and its optional renderer.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Registers in-process policy definitions without changing documents.')]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Merge,
        [scriptblock]$Renderer,
        [scriptblock]$SecretResolver
    )
    $script:ConfigPolicies[$Name] = @{ Merge = $Merge; Renderer = $Renderer; SecretResolver = $SecretResolver }
}

function Get-YurunaConfigPolicy {
    param($Location, [string]$Operation)
    if (-not $script:ConfigPolicies.ContainsKey($Location.Merge) -and $Location.Policy) {
        $policyPath = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) $Location.Policy
        try {
            Import-Module $policyPath -DisableNameChecking -ErrorAction Stop
        } catch {
            Write-Verbose "Configuration policy import failed for $($Location.Id) at $policyPath."
        }
    }
    $registered = $script:ConfigPolicies[$Location.Merge]
    $implementation = if ($registered) { $registered[$Operation] }
    if (-not $implementation) {
        if ($Operation -eq 'SecretResolver') {
            throw 'config-secret-resolver-unavailable: no file-backed authentication resolver is registered.'
        }
        throw "config-policy-unavailable: $($Location.Id) requires $($Location.Merge) for $Operation."
    }
    return $implementation
}

function Use-YurunaConfigLock {
    <# .SYNOPSIS
        Run an operation while holding the configured lock for a document.
    #>
    param(
        [string]$ID = 'test-config',
        [string]$Path,
        [string]$RepoRoot,
        [scriptblock]$Action,
        [int]$WaitMilliseconds = 30000,
        [switch]$RequireLock
    )
    if (-not $Action) { throw 'Use-YurunaConfigLock requires an action.' }
    $lockLocation = Resolve-YurunaConfigLocation -ID $ID -Path $Path -RepoRoot $RepoRoot
    # Non-file providers serialize writes through their revision contract.
    if ($lockLocation.Provider -notin 'yaml-file', 'json-file') { return (& $Action) }
    switch ($lockLocation.Lock) {
        'vault' {
            Import-Module (Join-Path $PSScriptRoot 'Yuruna.StateFile.psm1') -DisableNameChecking
            return (Use-YurunaVaultLock -VaultPath $lockLocation.VaultPath -CanonicalPath -Action $Action)
        }
        'document' {
            # Reentry shares the initial lock and its outcome. A revisioned write
            # must not inherit an unserialized legacy operation.
            $lockPath = $lockLocation.LockPath
            if ($script:ConfigLockDepth.ContainsKey($lockPath)) {
                if ($RequireLock -and $script:ConfigLockDepth[$lockPath] -eq 0) {
                    throw "config-lock-busy: could not lock $lockPath."
                }
                return (& $Action)
            }

            Import-Module (Join-Path $PSScriptRoot 'Yuruna.SingleFlightLock.psm1') -DisableNameChecking
            $configLock = Enter-YurunaSingleFlightLock -Path $lockPath -WaitMilliseconds $WaitMilliseconds -Metadata @{ purpose = 'test-config-write' }
            if (-not $configLock.Held) {
                if ($configLock.Reason -eq 'held-elsewhere' -or $RequireLock) {
                    throw "config-lock-busy: could not lock $lockPath ($($configLock.Reason))."
                }
                Write-Verbose "Configuration lock $lockPath was unavailable ($($configLock.Reason))."
            }
            $script:ConfigLockDepth[$lockPath] = [int]$configLock.Held
            try {
                if ($configLock.Held -and $lockLocation.Managed -and -not [OperatingSystem]::IsWindows()) {
                    [IO.File]::SetUnixFileMode($configLock.Handle.SafeFileHandle, [IO.UnixFileMode]'UserRead, UserWrite')
                }
                return (& $Action)
            } finally {
                [void]$script:ConfigLockDepth.Remove($lockPath)
                if ($configLock.Held) { Exit-YurunaSingleFlightLock -Lock $configLock }
            }
        }
        default { throw "config-lock-unavailable: $($lockLocation.Id) requires $($lockLocation.Lock)." }
    }
}

function Get-YurunaConfigDocument {
    <# .SYNOPSIS
        Read a document and its revision without creating a current copy.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ID,
        [string]$Path,
        [string]$RepoRoot,
        [switch]$NoCache,
        [switch]$SkipParse
    )
    $location = Resolve-YurunaConfigLocation -ID $ID -Path $Path -RepoRoot $RepoRoot
    $document = Invoke-YurunaConfigProvider -Location $location -Operation Read -Arguments @{ NoCache = $NoCache; SkipParse = $SkipParse }
    $content = $document.Content
    $text = $document.Text
    $operatorContent = $null
    if ($location.Merge -eq 'operator-keys' -and -not $SkipParse) {
        $operatorContent = if ($document.Exists) { $document.Content } else { [ordered]@{} }
        $template = Read-YurunaConfigFile -Location $location -FilePath $location.TemplatePath -NoCache:$NoCache
        $text = if ($document.Exists) { $document.Text } else { $template.Text }
        $content = $template.Content
        if ($operatorContent.Contains('active') -and -not [string]::IsNullOrWhiteSpace([string]$operatorContent['active'])) {
            $content['active'] = $operatorContent['active']
        }
    } elseif (-not $document.Exists -and $location.TemplatePath -and [IO.File]::Exists($location.TemplatePath)) {
        $text = [IO.File]::ReadAllText($location.TemplatePath)
        if (-not $SkipParse) { $content = ConvertFrom-YurunaConfigText -Location $location -Text $text }
    }
    return [pscustomobject]@{
        Exists = $document.Exists
        Content = $content
        OperatorContent = $operatorContent
        Text = $text
        Revision = $document.Revision
        Path = $location.Path
        Store = $location.Store
    }
}

function Get-YurunaConfigContent {
    <# .SYNOPSIS
        Read a current configuration mapping with the runner's error handling.
    #>
    [CmdletBinding()]
    [OutputType([Collections.IDictionary])]
    param(
        [string]$ID = 'test-config',
        [string]$Path,
        [string]$RepoRoot,
        [switch]$NoCache,
        [switch]$ThrowOnError,
        [switch]$LastGoodOnError
    )
    $location = Resolve-YurunaConfigLocation -ID $ID -Path $Path -RepoRoot $RepoRoot
    try {
        if ($location.Merge -eq 'operator-keys') {
            return (Get-YurunaConfigDocument -ID $ID -Path $Path -RepoRoot $RepoRoot -NoCache:$NoCache).Content
        }
        $document = Invoke-YurunaConfigProvider -Location $location -Operation Read -Arguments @{
            NoCache = $NoCache
            LastGoodOnError = $LastGoodOnError -and -not $ThrowOnError
        }
        if (-not $document.Exists -and $ThrowOnError) {
            throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_28b94cd32cbaf4b1' -Arguments @{ path = $location.Path })
        }
        return $document.Content
    } catch {
        if ($ThrowOnError) { throw }
        Write-Verbose "Could not read the configuration mapping at $($location.Path)."
        return $null
    }
}

function Get-YurunaConfigKeySegment {
    param([object]$Key)
    if ($Key -is [string]) { return ($Key -split '\.') }
    return [string[]]$Key
}

function Find-YurunaConfigLeaf {
    param($Mapping, [string[]]$Segments)
    foreach ($segment in $Segments) {
        if ($Mapping -isnot [Collections.IDictionary] -or -not $Mapping.Contains($segment)) {
            return @{ Exists = $false; Value = $null }
        }
        $Mapping = $Mapping[$segment]
    }
    return @{ Exists = $true; Value = $Mapping }
}

function Get-YurunaConfigSecretDescriptor {
    <# .SYNOPSIS
        List registered secret paths, optionally restricted to shareable leaves.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ID,
        [object]$Key,
        [string]$RepoRoot,
        [switch]$Shareable
    )
    $location = Resolve-YurunaConfigLocation -ID $ID -RepoRoot $RepoRoot
    $segments = @(if ($PSBoundParameters.ContainsKey('Key')) { Get-YurunaConfigKeySegment $Key })
    foreach ($descriptor in $location.SecretPaths) {
        if ($Shareable -and -not $descriptor.Shareable) { continue }
        if ($segments.Count -gt 0 -and
            -not (Test-YurunaConfigPathPattern -Segments $segments -Pattern $descriptor.Segments)) { continue }
        [pscustomobject]@{
            Id = $location.Id
            Key = $descriptor.Segments -join '.'
            Segments = [string[]]$descriptor.Segments.Clone()
            Shareable = [bool]$descriptor.Shareable
            VaultKey = [string]$descriptor.VaultKey
        }
    }
}

function Resolve-YurunaConfigSecretValue {
    param([hashtable]$Location, $Descriptor, [AllowNull()]$StoredValue)
    $result = [pscustomobject]@{ Value = $null; State = 'unset'; Entry = $null }
    if ($null -eq $StoredValue) { return $result }
    if ($StoredValue -isnot [string]) {
        $result.State = 'invalid'
        return $result
    }
    if ($StoredValue.Length -eq 0) { return $result }
    if ($StoredValue -cnotmatch '^vault:') {
        $result.State = 'literal'
        $result.Value = $StoredValue
        return $result
    }
    if ($StoredValue -cnotmatch '^vault:([A-Za-z0-9._-]+)\z') {
        $result.State = 'invalid'
        return $result
    }
    $entry = $Matches[1]
    $result.Entry = $entry

    $authentication = Get-YurunaConfigContent -ID 'extension:authentication' -RepoRoot $Location.RepoRoot -ThrowOnError
    if ($authentication.active -ne 'default') {
        throw "config-secret-resolver-unavailable: $($Descriptor.Id) requires the file-backed authentication provider."
    }
    $owner = Resolve-YurunaConfigLocation -ID users -RepoRoot $Location.RepoRoot
    $resolve = Get-YurunaConfigPolicy -Location $owner -Operation SecretResolver
    $result.Value = & $resolve $entry $Location.RepoRoot
    $result.State = if ([string]::IsNullOrEmpty([string]$result.Value)) { 'dangling' } else { 'set' }
    return $result
}

function Get-YurunaConfigSecretState {
    <# .SYNOPSIS
        Describe a registered secret without returning its stored or resolved value.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ID,
        [Parameter(Mandatory)][object]$Key,
        [string]$Path,
        [string]$RepoRoot,
        [AllowNull()]$StoredValue
    )
    if ($PSBoundParameters.ContainsKey('StoredValue')) {
        $location = Resolve-YurunaConfigLocation -ID $ID -Path $Path -RepoRoot $RepoRoot
        $descriptor = Get-YurunaConfigSecretDescriptor -ID $ID -Key $Key -RepoRoot $location.RepoRoot
        if (-not $descriptor -or -not $descriptor.VaultKey) { return [pscustomobject]@{ State = $null; Entry = $null } }
        $result = Resolve-YurunaConfigSecretValue -Location $location -Descriptor $descriptor -StoredValue $StoredValue
    } else {
        $result = Get-YurunaConfigValue -ID $ID -Key $Key -Path $Path -RepoRoot $RepoRoot -ResolveSecret
    }
    return [pscustomobject]@{ State = $result.State; Entry = $result.Entry }
}

function Get-YurunaConfigValue {
    <# .SYNOPSIS
        Read a key and identify whether it came from the current copy or template.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ID,
        [Parameter(Mandatory)][object]$Key,
        [string]$Path,
        [string]$RepoRoot,
        [switch]$ResolveSecret
    )
    $location = Resolve-YurunaConfigLocation -ID $ID -Path $Path -RepoRoot $RepoRoot
    $snapshot = Invoke-YurunaConfigProvider -Location $location -Operation Read
    $segments = @(Get-YurunaConfigKeySegment $Key)
    $leaf = if ($location.Merge -eq 'operator-keys' -and $segments[0] -ne 'active') {
        @{ Exists = $false; Value = $null }
    } else {
        Find-YurunaConfigLeaf -Mapping $snapshot.Content -Segments $segments
    }
    $source = 'current'
    if (-not $leaf.Exists -and $location.TemplatePath -and [IO.File]::Exists($location.TemplatePath)) {
        $template = ConvertFrom-YurunaConfigText -Location $location -Text ([IO.File]::ReadAllText($location.TemplatePath))
        $leaf = Find-YurunaConfigLeaf -Mapping $template -Segments $segments
        $source = 'template'
    }
    if (-not $leaf.Exists) { $source = 'absent' }
    $result = [pscustomobject]@{ Exists = $leaf.Exists; Value = $leaf.Value; Source = $source; State = $null; Entry = $null }
    if ($ResolveSecret) {
        $descriptor = Get-YurunaConfigSecretDescriptor -ID $ID -Key $segments -RepoRoot $location.RepoRoot
        if ($descriptor -and $descriptor.VaultKey) {
            $secret = Resolve-YurunaConfigSecretValue -Location $location -Descriptor $descriptor -StoredValue $leaf.Value
            $result.Value = $secret.Value
            $result.State = $secret.State
            $result.Entry = $secret.Entry
        }
    }
    return $result
}

function Test-YurunaConfigPathPattern {
    param([string[]]$Segments, [string[]]$Pattern, [switch]$Prefix)
    if ($Pattern.Count -gt $Segments.Count -or (-not $Prefix -and $Pattern.Count -ne $Segments.Count)) {
        return $false
    }
    for ($index = 0; $index -lt $Pattern.Count; $index++) {
        if ($Pattern[$index] -ne '*' -and $Pattern[$index] -ne $Segments[$index]) { return $false }
    }
    return $true
}

function Test-YurunaConfigPrivateLeaf {
    param($Location, [string[]]$Segments)
    if ($Location.Store -eq 'vault') {
        return $true
    }
    foreach ($pathSpec in $Location.SecretPaths) {
        if (Test-YurunaConfigPathPattern -Segments $Segments -Pattern $pathSpec.Segments -Prefix) { return $true }
    }
    foreach ($pathSpec in $Location.HostOnlyPaths) {
        if (Test-YurunaConfigPathPattern -Segments $Segments -Pattern $pathSpec.Segments) { return $false }
    }
    return $Segments[-1] -match 'token|password|secret|credential|apikey'
}

function Format-YurunaConfigReportValue {
    param($Value, [bool]$Masked)
    if ($null -eq $Value -or ($Value -is [string] -and $Value.Length -eq 0)) { return '<unset>' }
    if ($Masked) { return '<set>' }
    if ($Value -is [Collections.IEnumerable] -and $Value -isnot [string]) {
        # A sequence can contain nested mappings with credential fields.
        return (ConvertTo-Json -InputObject $Value -Depth 90 -Compress)
    }
    return [string]$Value
}

function Format-YurunaConfigMirrorFingerprint {
    param($Value)
    if ($null -eq $Value) { return '<unset>' }

    $fingerprints = @(foreach ($key in $Value) {
        try {
            $bytes = [Convert]::FromBase64String([string]$key)
            [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
        } catch { '<invalid>' }
    })
    return '[' + (($fingerprints | Sort-Object) -join ',') + ']'
}

function Get-YurunaConfigChange {
    param($Location, $Current, $Proposed, [string[]]$Parent = @())
    foreach ($key in $Current.Keys) {
        $segments = @($Parent) + [string]$key
        $before = $Current[$key]
        $after = if ($Proposed -is [Collections.IDictionary] -and $Proposed.Contains($key)) {
            ,$Proposed[$key]
        }
        if ($before -is [Collections.IDictionary]) {
            Get-YurunaConfigChange -Location $Location -Current $before -Proposed $after -Parent $segments
            continue
        }
        $oldJson = ConvertTo-Json -InputObject $before -Depth 100 -Compress
        $newJson = ConvertTo-Json -InputObject $after -Depth 100 -Compress
        if ($oldJson -ceq $newJson -or $null -eq $before -or ($before -is [string] -and $before.Length -eq 0)) { continue }
        # Apply the same masking to descendants of sequence items before the
        # containing setting is formatted. A secret must never reach a stream.
        $masked = Test-YurunaConfigPrivateLeaf -Location $Location -Segments $segments
        if (-not $masked -and ($oldJson -match '"[^"]*(token|password|secret|credential|apikey)[^"]*"\s*:' -or
            $newJson -match '"[^"]*(token|password|secret|credential|apikey)[^"]*"\s*:')) { $masked = $true }
        $label = @($segments | ForEach-Object {
            if ($_.Contains('.')) { "'" + $_.Replace("'", "''") + "'" } else { $_ }
        }) -join '.'
        $publicKeys = $Location.Id -eq 'test-config' -and $label -ieq 'repositories.mirror.verificationPublicKeys'
        [pscustomobject]@{
            Path = $label
            Key = $segments -join '.'
            Previous = if ($publicKeys -and -not $masked) { Format-YurunaConfigMirrorFingerprint -Value $before }
                else { Format-YurunaConfigReportValue -Value $before -Masked $masked }
            Current = if ($publicKeys -and -not $masked) { Format-YurunaConfigMirrorFingerprint -Value $after }
                else { Format-YurunaConfigReportValue -Value $after -Masked $masked }
        }
    }
}

function Test-YurunaConfigRevision {
    param($Location, $Snapshot, [AllowNull()][string]$ExpectedRevision)
    if ($ExpectedRevision -and $Snapshot.Revision -cne $ExpectedRevision) {
        throw "config-revision-conflict: $($Location.Id) changed since it was read."
    }
}

function Get-YurunaConfigVersionName {
    param($Location, [string]$Writer)
    $label = $Writer -replace '[^A-Za-z0-9_.-]', '-'
    $stamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ', [Globalization.CultureInfo]::InvariantCulture)
    $extension = $Location.HistoryExtension
    $versions = @(Invoke-YurunaConfigProvider -Location $Location -Operation ListPrevious)
    $name = "$stamp-$label$extension"
    for ($index = 2; $name -in $versions.Name; $index++) { $name = "$stamp-$label-$index$extension" }
    return $name
}

function Invoke-YurunaConfigChange {
    param(
        $Location,
        $Snapshot,
        [AllowNull()][string]$Text,
        $Content,
        [string]$Writer,
        [switch]$Remove,
        [switch]$Unparsed,
        [switch]$SuppressReport,
        [string[]]$ReportRemoved,
        [object[]]$ReportMigration
    )
    $result = [pscustomobject]@{
        Wrote = $false; Revision = $Snapshot.Revision; Content = $Content
        PreviousPath = $null; Replaced = @()
    }
    if ($Remove -and -not $Snapshot.Exists) { return $result }
    if (-not $Remove -and $Snapshot.Exists -and $Text -ceq $Snapshot.Text) { return $result }

    if ($Snapshot.Exists) {
        if ($Location.KeepHistory) {
            $version = Get-YurunaConfigVersionName -Location $Location -Writer $Writer
            $result.PreviousPath = if ($Location.PreviousPath) { Join-Path $Location.PreviousPath $version } else { $version }
        }
        $result.Replaced = @(Get-YurunaConfigChange -Location $Location -Current $Snapshot.Content -Proposed $Content)
        if (-not $SuppressReport -or $ReportRemoved) {
            $report = if ($SuppressReport) {
                $result.Replaced | Where-Object { $_.Key -cin $ReportRemoved -and $_.Current -eq '<unset>' }
            } else { $result.Replaced }
            if ($Unparsed) {
                $next = if ($Remove) { '<unset>' } else { '<set>' }
                $report = @([pscustomobject]@{ Path = $Location.Id; Previous = '<set>'; Current = $next })
            }
            foreach ($change in $report) {
                # Proxy enrollment already reports the old and new fingerprints
                # and the history directory before it submits the document.
                if ($Writer -ceq 'proxy-enrollment' -and $Location.Id -eq 'test-config' -and
                    $change.Path -ceq 'repositories.mirror.verificationPublicKeys') { continue }
                $messageKey = 'runner.config_document_value_replaced_no_history'
                $parameters = @{
                    document = $Location.FileName; path = $change.Path; previous = $change.Previous; current = $change.Current
                    writer = $Writer
                }
                if ($result.PreviousPath) {
                    $messageKey = 'runner.config_document_value_replaced'
                    $parameters.previousPath = $result.PreviousPath
                }
                Write-Warning (Format-YurunaOperatorMessage -Key $messageKey -Arguments $parameters)
            }
        }
        foreach ($migration in $ReportMigration) {
            $oldPath = [string]$migration.Old
            $newPath = [string]$migration.New
            # The two names can identify the same secret even when only one
            # matches the descriptor. Apply the stronger policy to both values.
            $masked = (Test-YurunaConfigPrivateLeaf -Location $Location -Segments ($oldPath -split '\.')) -or
                (Test-YurunaConfigPrivateLeaf -Location $Location -Segments ($newPath -split '\.'))
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.config_naming_change' -Arguments @{
                configPath = $Location.Path
                old = $oldPath; new = $newPath
                previous = Format-YurunaConfigReportValue -Value $migration.Previous -Masked $masked
                current = Format-YurunaConfigReportValue -Value $migration.Value -Masked $masked
                backupPath = $result.PreviousPath
            })
        }
        if ($Location.KeepHistory) {
            $null = Invoke-YurunaConfigProvider -Location $Location -Operation SavePrevious -Arguments @{
                Version = $version; Snapshot = $Snapshot
            }
        }
    }
    if ($Remove) {
        $null = Invoke-YurunaConfigProvider -Location $Location -Operation Remove -Arguments @{
            ExpectedRevision = $Snapshot.Revision; Writer = $Writer
        }
        $result.Revision = 'absent'
    } else {
        $result.Revision = Invoke-YurunaConfigProvider -Location $Location -Operation Write -Arguments @{
            Text = $Text; ExpectedRevision = $Snapshot.Revision; Writer = $Writer
        }
    }
    $result.Wrote = $true
    return $result
}

function Write-YurunaConfigReconciliationReport {
    <# .SYNOPSIS
        Report changed values in a reconciliation with credential values masked.
    #>
    [CmdletBinding()]
    param([string]$ID = 'test-config', [object[]]$Change)
    $document = if ($ID -eq 'test-config') { 'test.config.yml' } else { $ID }
    foreach ($item in $Change) {
        $previous = $item.Previous
        $current = $item.Current
        if ($item.Path -match '^(?i:secrets)(\.|$)|(?i:token|password|secret|credential|apikey)') {
            $previous = Format-YurunaConfigReportValue -Value $previous -Masked $true
            $current = Format-YurunaConfigReportValue -Value $current -Masked $true
        }
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.config_value_replaced' -Arguments @{
            document = $document; path = $item.Path; previous = $previous; current = $current
        })
    }
}

function ConvertTo-YurunaConfigDocumentText {
    param($Location, $Current, $Content)
    if ($Location.Renderer -eq 'documented') {
        $renderer = Get-YurunaConfigPolicy -Location $Location -Operation Renderer
        return (& $renderer $Location $Current $Content)
    }
    if ($Location.Renderer -ne 'plain') {
        throw "config-renderer-unavailable: $($Location.Id) requires $($Location.Renderer)."
    }
    return (ConvertTo-YurunaConfigText -Location $Location -Content $Content)
}

function Initialize-YurunaConfigWriteDirectory {
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Document writers approve the write before securing its directory.')]
    param([hashtable]$Location)
    if ($Location.Managed -and $Location.Provider -in 'yaml-file', 'json-file') {
        Import-Module (Join-Path $PSScriptRoot 'Yuruna.StateFile.psm1') -DisableNameChecking -ErrorAction Stop
        Set-DirectoryPrivate -Path ([IO.Path]::GetDirectoryName($Location.Path)) -Confirm:$false
    }
}

function Set-YurunaConfigDocument {
    <# .SYNOPSIS
        Replace a document under its write lock, optionally using a revision.
    #>
    [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Content')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ID,
        [string]$Path,
        [string]$RepoRoot,
        [Parameter(Mandatory, ParameterSetName = 'Content')][Collections.IDictionary]$Content,
        [Parameter(Mandatory, ParameterSetName = 'Text')][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][string]$Writer,
        [ValidateNotNullOrEmpty()][string]$ExpectedRevision,
        [Parameter(ParameterSetName = 'Content')][scriptblock]$Merge,
        [Parameter(DontShow)][object[]]$ReportMigration
    )
    $location = Resolve-YurunaConfigLocation -ID $ID -Path $Path -RepoRoot $RepoRoot
    if (-not $PSCmdlet.ShouldProcess($location.Path, 'Write configuration')) { return }
    Initialize-YurunaConfigWriteDirectory -Location $location
    $textInput = $PSCmdlet.ParameterSetName -eq 'Text'
    $requireLock = $PSBoundParameters.ContainsKey('ExpectedRevision')
    return Use-YurunaConfigLock -ID $ID -Path $Path -RepoRoot $RepoRoot -RequireLock:$requireLock -Action {
        $skipParse = $textInput -and -not (Test-YurunaConfigParser -Location $location)
        $snapshot = Invoke-YurunaConfigProvider -Location $location -Operation Read -Arguments @{ SkipParse = $true }
        Test-YurunaConfigRevision -Location $location -Snapshot $snapshot -ExpectedRevision $ExpectedRevision
        if ($snapshot.Exists -and -not $skipParse) {
            $snapshot.Content = ConvertFrom-YurunaConfigText -Location $location -Text $snapshot.Text
        }
        if ($textInput) {
            $proposed = if (-not $skipParse) { ConvertFrom-YurunaConfigText -Location $location -Text $Text }
            $rendered = $Text
        } else {
            $proposed = if ($Merge) { & $Merge (Copy-YurunaConfigContent -Content $snapshot.Content) $Content } else { $Content }
            if ($proposed -isnot [Collections.IDictionary]) { throw "config-corrupt: $ID requires a configuration mapping." }
            $rendered = ConvertTo-YurunaConfigDocumentText -Location $location -Current $snapshot -Content $proposed
        }
        if ($location.Merge -eq 'operator-keys') {
            if ($skipParse) { throw "config-parser-unavailable: $ID requires parsed operator keys." }
            foreach ($key in $proposed.Keys) {
                if ($key -cne 'active') { throw "config-key-readonly: $ID cannot write $key." }
            }
            if (-not $snapshot.Exists -and -not $proposed.Contains('active')) {
                return [pscustomobject]@{ Wrote = $false; Revision = 'absent'; Content = $proposed; PreviousPath = $null; Replaced = @() }
            }
        }
        Invoke-YurunaConfigChange -Location $location -Snapshot $snapshot -Text $rendered -Content $proposed -Writer $Writer `
            -Unparsed:$skipParse -SuppressReport:($ReportMigration.Count -gt 0) -ReportMigration $ReportMigration
    }
}

function New-YurunaConfigDocument {
    <# .SYNOPSIS
        Create a current copy only when its revision is still absent.
    #>
    [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Template')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ID,
        [string]$Path,
        [string]$RepoRoot,
        [Parameter(Mandatory, ParameterSetName = 'Content')][Collections.IDictionary]$Content,
        [Parameter(Mandatory, ParameterSetName = 'Text')][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][string]$Writer
    )
    $location = Resolve-YurunaConfigLocation -ID $ID -Path $Path -RepoRoot $RepoRoot
    if (-not $PSCmdlet.ShouldProcess($location.Path, 'Create configuration')) { return }
    $arguments = @{ Id = $ID; Path = $Path; RepoRoot = $RepoRoot; Writer = $Writer; ExpectedRevision = 'absent'; Confirm = $false }
    switch ($PSCmdlet.ParameterSetName) {
        'Content' { $arguments.Content = $Content }
        'Text' { $arguments.Text = $Text }
        'Template' {
            if ($location.Seed -ne 'copy' -or -not $location.TemplatePath -or -not [IO.File]::Exists($location.TemplatePath)) {
                throw "config-template-unavailable: $ID cannot be seeded."
            }
            $arguments.Text = [IO.File]::ReadAllText($location.TemplatePath)
        }
    }
    return (Set-YurunaConfigDocument @arguments)
}

function Remove-YurunaConfigDocument {
    <# .SYNOPSIS
        Save the bytes of a current copy before removing it.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ID,
        [string]$Path,
        [string]$RepoRoot,
        [Parameter(Mandatory)][string]$Writer,
        [ValidateNotNullOrEmpty()][string]$ExpectedRevision
    )
    $location = Resolve-YurunaConfigLocation -ID $ID -Path $Path -RepoRoot $RepoRoot
    if (-not $PSCmdlet.ShouldProcess($location.Path, 'Remove configuration')) { return }
    $requireLock = $PSBoundParameters.ContainsKey('ExpectedRevision')
    return Use-YurunaConfigLock -ID $ID -Path $Path -RepoRoot $RepoRoot -RequireLock:$requireLock -Action {
        # A repair must be able to recover a document that cannot parse.
        $snapshot = Invoke-YurunaConfigProvider -Location $location -Operation Read -Arguments @{ SkipParse = $true }
        Test-YurunaConfigRevision -Location $location -Snapshot $snapshot -ExpectedRevision $ExpectedRevision
        Invoke-YurunaConfigChange -Location $location -Snapshot $snapshot -Writer $Writer -Remove -Unparsed
    }
}

function Set-YurunaConfigValue {
    <# .SYNOPSIS
        Update one value against the document read under its lock.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ID,
        [string]$Path,
        [string]$RepoRoot,
        [Parameter(Mandatory)][object]$Key,
        [Parameter(Mandatory)][AllowNull()]$Value,
        [Parameter(Mandatory)][string]$Writer,
        [ValidateNotNullOrEmpty()][string]$ExpectedRevision
    )
    $location = Resolve-YurunaConfigLocation -ID $ID -Path $Path -RepoRoot $RepoRoot
    if (-not $PSCmdlet.ShouldProcess($location.Path, 'Set configuration value')) { return }
    $segments = @(Get-YurunaConfigKeySegment $Key)
    if ($segments.Count -eq 0 -or '' -in $segments) { throw 'config-key-invalid: expected a nonempty key path.' }
    $leafValue = $Value
    $mergeValue = {
        param($existing, $unused)
        $null = $unused
        if ($null -eq $existing) { $existing = [ordered]@{} }
        $parent = $existing
        for ($depth = 0; $depth -lt $segments.Count - 1; $depth++) {
            $segment = $segments[$depth]
            if (-not $parent.Contains($segment)) { $parent[$segment] = [ordered]@{} }
            if ($parent[$segment] -isnot [Collections.IDictionary]) {
                throw 'config-key-invalid: a key path passes through a scalar value.'
            }
            $parent = $parent[$segment]
        }
        $parent[$segments[-1]] = $leafValue
        return $existing
    }.GetNewClosure()
    $arguments = @{ Id = $ID; Path = $Path; RepoRoot = $RepoRoot; Writer = $Writer; Confirm = $false }
    if ($PSBoundParameters.ContainsKey('ExpectedRevision')) { $arguments.ExpectedRevision = $ExpectedRevision }
    return (Set-YurunaConfigDocument @arguments -Content ([ordered]@{}) -Merge $mergeValue)
}

function Save-YurunaConfigVersion {
    <# .SYNOPSIS
        Retain the raw current copy for a writer that manages its own replacement.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$ID,
        [string]$Path,
        [string]$RepoRoot,
        [Parameter(Mandatory)][string]$Writer,
        [AllowNull()][AllowEmptyString()][string]$NewText
    )
    $location = Resolve-YurunaConfigLocation -ID $ID -Path $Path -RepoRoot $RepoRoot
    if (-not $PSCmdlet.ShouldProcess($location.Path, 'Retain configuration version')) { return }
    $versionWriter = $Writer
    $compareText = $PSBoundParameters.ContainsKey('NewText') -and $null -ne $NewText
    return Use-YurunaConfigLock -ID $ID -Path $Path -RepoRoot $RepoRoot -Action {
        $snapshot = Invoke-YurunaConfigProvider -Location $location -Operation Read -Arguments @{ SkipParse = $true }
        if (-not $snapshot.Exists -or ($compareText -and $snapshot.Text -ceq $NewText)) { return }
        $version = Get-YurunaConfigVersionName -Location $location -Writer $versionWriter
        Invoke-YurunaConfigProvider -Location $location -Operation SavePrevious -Arguments @{ Version = $version; Snapshot = $snapshot }
    }
}

function Get-YurunaConfigHistory {
    <# .SYNOPSIS
        List recoverable versions from newest to oldest.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ID,
        [string]$Path,
        [string]$RepoRoot
    )
    $location = Resolve-YurunaConfigLocation -ID $ID -Path $Path -RepoRoot $RepoRoot
    foreach ($entry in @(Invoke-YurunaConfigProvider -Location $location -Operation ListPrevious)) {
        $parses = $false
        try {
            $previous = Invoke-YurunaConfigProvider -Location $location -Operation ReadPrevious -Arguments @{ Version = $entry.Name }
            $parses = $previous.Content -is [Collections.IDictionary]
        } catch {
            Write-Verbose "Configuration history entry $($entry.Name) does not hold a mapping."
        }
        $writer = ''
        $time = $entry.LastWriteTimeUtc
        if ([IO.Path]::GetFileNameWithoutExtension($entry.Name) -match '^(\d{8}T\d{9}Z)-(.+)$') {
            $stamp = [datetime]::MinValue
            if ([DateTime]::TryParseExact($Matches[1], 'yyyyMMddTHHmmssfffZ', [Globalization.CultureInfo]::InvariantCulture,
                    [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$stamp)) {
                $time = $stamp
                $writer = $Matches[2]
            }
        }
        [pscustomobject]@{ Name = $entry.Name; Path = $entry.Path; TimeUtc = $time; Writer = $writer; Parses = $parses }
    }
}

function Restore-YurunaConfigDocument {
    <# .SYNOPSIS
        Restore a previous version and retain the bytes it replaces.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ID,
        [string]$Path,
        [string]$RepoRoot,
        [Parameter(Mandatory, ParameterSetName = 'Version')][string]$Version,
        [Parameter(Mandatory, ParameterSetName = 'LegacyPath')][string]$LegacyEntryPath,
        [Parameter(Mandatory)][string]$Writer
    )
    $location = Resolve-YurunaConfigLocation -ID $ID -Path $Path -RepoRoot $RepoRoot
    $source = if ($LegacyEntryPath) { $LegacyEntryPath } else { $Version }
    $restoreWriter = $Writer
    if (-not $PSCmdlet.ShouldProcess($location.Path, "Restore configuration version $source")) { return }
    return Use-YurunaConfigLock -ID $ID -Path $Path -RepoRoot $RepoRoot -Action {
        $previous = if ($LegacyEntryPath) {
            Read-YurunaConfigFile -Location $location -FilePath $LegacyEntryPath -NoCache
        } else {
            Invoke-YurunaConfigProvider -Location $location -Operation ReadPrevious -Arguments @{ Version = $Version }
        }
        if ($previous.Content -isnot [Collections.IDictionary]) { throw "config-corrupt: $ID version does not contain a mapping." }
        $snapshot = Invoke-YurunaConfigProvider -Location $location -Operation Read -Arguments @{ SkipParse = $true }
        if ($snapshot.Exists) {
            try {
                $snapshot.Content = ConvertFrom-YurunaConfigText -Location $location -Text $snapshot.Text
            } catch {
                Write-Verbose "Recovering $ID from a previous version."
            }
        }
        Invoke-YurunaConfigChange -Location $location -Snapshot $snapshot -Text $previous.Text -Content $previous.Content `
            -Writer $restoreWriter -Unparsed:($snapshot.Exists -and $null -eq $snapshot.Content)
    }
}

function Update-YurunaConfigDocument {
    <# .SYNOPSIS
        Reconcile the current copy against its template and report schema drift.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ID,
        [string]$Path,
        [string]$RepoRoot,
        [Parameter(Mandatory)][string]$Writer
    )
    $location = Resolve-YurunaConfigLocation -ID $ID -Path $Path -RepoRoot $RepoRoot
    $cmdlet = $PSCmdlet
    $reconcileWriter = $Writer
    if (-not $WhatIfPreference -and $location.Seed -eq 'copy' -and [IO.File]::Exists($location.TemplatePath) -and
        -not [IO.Directory]::Exists([IO.Path]::GetDirectoryName($location.Path))) {
        Initialize-YurunaConfigWriteDirectory -Location $location
    }
    return Use-YurunaConfigLock -ID $ID -Path $Path -RepoRoot $RepoRoot -Action {
        $snapshot = Invoke-YurunaConfigProvider -Location $location -Operation Read -Arguments @{ NoCache = $true }
        $result = [pscustomobject]@{
            Content = $snapshot.Content; Revision = $snapshot.Revision; Wrote = $false; Seeded = $false
            Added = @(); Removed = @(); Migrated = @(); Obsolete = @(); Replaced = @(); PreviousPath = $null
        }
        if ($location.Merge -eq 'operator-keys' -or ($snapshot.Exists -and $location.Merge -eq 'none') -or (-not $snapshot.Exists -and $location.Seed -ne 'copy')) {
            return $result
        }
        if (-not $location.TemplatePath -or -not [IO.File]::Exists($location.TemplatePath)) {
            throw "config-template-unavailable: $ID requires a template."
        }
        $templateText = [IO.File]::ReadAllText($location.TemplatePath)
        $template = [pscustomobject]@{
            Content = ConvertFrom-YurunaConfigText -Location $location -Text $templateText
            Text = $templateText
        }
        if ($snapshot.Exists) {
            $policy = Get-YurunaConfigPolicy -Location $location -Operation Merge
            $reconciled = & $policy $location $snapshot $template
            foreach ($property in @('Content', 'Added', 'Removed', 'Migrated', 'Obsolete', 'Replaced')) {
                $result.$property = $reconciled.$property
            }
            $rendered = $reconciled.Text
        } else {
            $result.Content = $template.Content
            $rendered = $template.Text
        }
        if ($rendered -cne $snapshot.Text -and $cmdlet.ShouldProcess($location.Path, 'Reconcile configuration')) {
            Initialize-YurunaConfigWriteDirectory -Location $location
            Write-YurunaConfigReconciliationReport -ID $ID -Change $result.Replaced
            $write = Invoke-YurunaConfigChange -Location $location -Snapshot $snapshot -Text $rendered -Content $result.Content -Writer $reconcileWriter `
                -SuppressReport -ReportRemoved $result.Removed -ReportMigration $result.Migrated
            $result.Wrote = $write.Wrote
            $result.Seeded = $write.Wrote -and -not $snapshot.Exists
            $result.Revision = $write.Revision
            $result.PreviousPath = $write.PreviousPath
        }
        return $result
    }
}

function Get-YurunaConfigPermissionIssue {
    <# .SYNOPSIS
        List managed configuration paths whose permissions need operator attention.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$RepoRoot)

    $RepoRoot = Get-YurunaConfigRoot -RepoRoot $RepoRoot
    $windows = [OperatingSystem]::IsWindows()
    $sid = if ($windows) { [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }
    foreach ($folder in 'config/current', 'config/previous', 'vault/current', 'vault/previous') {
        $root = Join-Path $RepoRoot $folder
        if (-not (Test-Path -LiteralPath $root)) { continue }
        $entries = @(Get-Item -LiteralPath $root -Force -ErrorAction SilentlyContinue)
        $entries += @(Get-ChildItem -LiteralPath $root -Force -Recurse -ErrorAction SilentlyContinue)
        foreach ($item in $entries) {
            $candidate = $item.FullName
            $directory = $item.PSIsContainer
            if ($windows) {
                $inherit = if ($directory) { '(OI)(CI)' } else { '' }
                $quoted = "'" + $candidate.Replace("'", "''") + "'"
                $command = "icacls $quoted /inheritance:r /grant:r '*${sid}:${inherit}F'"
                try {
                    $acl = Get-Acl -LiteralPath $candidate -ErrorAction Stop
                    $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
                    $private = ($candidate -cne $root -or $acl.AreAccessRulesProtected) -and
                        $rules.Count -gt 0 -and -not ($rules | Where-Object {
                            $_.IdentityReference.Value -ne $sid -or $_.AccessControlType -ne 'Allow' -or
                            ($_.FileSystemRights -band [Security.AccessControl.FileSystemRights]::FullControl) -ne
                                [Security.AccessControl.FileSystemRights]::FullControl
                        })
                } catch {
                    Write-Verbose "Could not read access rules for $candidate."
                    $private = $false
                }
            } else {
                $permissions = if ($directory) { '700' } else { '600' }
                $mode = if ($directory) { [IO.UnixFileMode]'UserRead, UserWrite, UserExecute' } else { [IO.UnixFileMode]'UserRead, UserWrite' }
                $quoted = "'" + $candidate.Replace("'", "'\''") + "'"
                $command = "chmod $permissions -- $quoted"
                try {
                    $private = [IO.File]::GetUnixFileMode($candidate) -eq $mode
                } catch {
                    Write-Verbose "Could not read the file mode for $candidate."
                    $private = $false
                }
            }
            if (-not $private) { [pscustomobject]@{ Path = $candidate; Command = $command } }
        }
    }
}

function Get-YurunaConfigOverride {
    <#
    .SYNOPSIS
        Report settings overridden by the recorded runner options or pool repository assignment.
    .PARAMETER RuntimeDir
        The owning runtime directory. Defaults to YURUNA_RUNTIME_DIR or the checkout's runtime directory.
    .PARAMETER PrivateRoot
        The optional private state root containing the launch record.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [string]$ID = 'test-config',
        [string]$Path,
        [string]$RepoRoot,
        [string]$RuntimeDir = $env:YURUNA_RUNTIME_DIR,
        [string]$PrivateRoot
    )

    $location = Resolve-YurunaConfigLocation -ID $ID -Path $Path -RepoRoot $RepoRoot
    $overrides = [ordered]@{}
    if ($location.Id -ne 'test-config') { return $overrides }
    if (-not $RuntimeDir) { $RuntimeDir = Join-Path $location.RepoRoot 'data/runtime' }
    $modulesDir = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'framework/runner/modules'

    try {
        if (-not (Get-Command Read-YurunaRunnerLaunchRecord -ErrorAction Ignore)) {
            Import-Module (Join-Path $modulesDir 'Test.SingleInstance.psm1') -DisableNameChecking -ErrorAction Stop
        }
        $launch = Read-YurunaRunnerLaunchRecord -RuntimeDir $RuntimeDir -PrivateRoot $PrivateRoot -ErrorAction Stop
        if ($launch.Valid -and -not $launch.Record.endedUtc -and $launch.Record.parameters.LogLevel -and $launch.Record.parameters.ConfigPath) {
            $recordedPath = [string]$launch.Record.parameters.ConfigPath
            $workingDirectory = [string]$launch.Record.workingDirectory
            if (-not [IO.Path]::IsPathRooted($recordedPath) -and [IO.Path]::IsPathFullyQualified($workingDirectory)) {
                $recordedPath = [IO.Path]::GetFullPath($recordedPath, $workingDirectory)
            }
            $recordedPath = Get-YurunaConfigPath -ID $ID -Path $recordedPath -RepoRoot $location.RepoRoot
            $recordedConfig = Resolve-YurunaCanonicalPath -Path $recordedPath
            $currentConfig = Resolve-YurunaCanonicalPath -Path $location.Path
            $comparison = if ([OperatingSystem]::IsLinux()) { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
            if ($recordedConfig.Resolved -and $currentConfig.Resolved -and [string]::Equals($recordedConfig.Path, $currentConfig.Path, $comparison)) {
                $overrides['logLevel'] = @{ source = 'launch-record'; value = [string]$launch.Record.parameters.LogLevel }
            }
        }
    } catch {
        Write-Verbose 'The runner launch record could not be read for configuration overrides.'
    }

    $manifest = $null
    try {
        if (-not (Get-Command Read-YurunaPoolManifest -ErrorAction Ignore)) {
            Import-Module (Join-Path $modulesDir 'Test.PoolPlanner.psm1') -DisableNameChecking -ErrorAction Stop
        }
        $manifest = Read-YurunaPoolManifest -RuntimeDir $RuntimeDir -Verbose:$false -ErrorAction Stop
    } catch {
        Write-Verbose 'The pool manifest could not be read for configuration overrides.'
    }
    $repositories = if ($manifest -is [System.Collections.IDictionary]) { $manifest['repositories'] }
    # The cycle applies the pool's repository assignment only as a pair.
    if ($repositories -is [System.Collections.IDictionary] -and $repositories['frameworkUrl'] -and $repositories['projectUrl']) {
        foreach ($key in @('frameworkUrl', 'projectUrl')) {
            $value = [string]$repositories[$key]
            $uri = $null
            if ([uri]::TryCreate($value, [UriKind]::Absolute, [ref]$uri) -and ($uri.UserInfo -or $uri.Query -or $uri.Fragment)) {
                # These parts can carry credentials and are not needed to identify the repository.
                $value = $uri.GetComponents(([UriComponents]::SchemeAndServer -bor [UriComponents]::Path), [UriFormat]::UriEscaped)
            }
            $overrides["repositories.$key"] = @{ source = 'pool-manifest'; value = $value }
        }
    }
    return $overrides
}

Export-ModuleMember -Function Get-YurunaConfigPath, Set-YurunaConfigRoot, Get-YurunaConfigDocumentList, `
    Get-YurunaConfigDocument, Get-YurunaConfigContent, New-YurunaConfigDocument, Set-YurunaConfigDocument, `
    Remove-YurunaConfigDocument, Update-YurunaConfigDocument, Get-YurunaConfigValue, Set-YurunaConfigValue, `
    Get-YurunaConfigHistory, Restore-YurunaConfigDocument, Use-YurunaConfigLock, Register-YurunaConfigPolicy, Clear-YurunaConfigCache, `
    Save-YurunaConfigVersion, Write-YurunaConfigReconciliationReport, Get-YurunaConfigOverride, Get-YurunaConfigPermissionIssue, `
    Get-YurunaConfigSecretDescriptor, Get-YurunaConfigSecretState, Get-YurunaConfigDocumentInfo
