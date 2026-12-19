<#PSScriptInfo
.VERSION 2026.12.18
.GUID 423477ea-a0ec-419b-b7b3-939dd00dc84a
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test extension loader contract pester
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
    Pester coverage for Test.Extension.psm1: extension-area resolution, the
    mtime-keyed config cache, contract-coverage enforcement, the path-based
    (not name-based) module lookup, and the CamelCase -> Verb-Noun method
    resolution used by ${ext:...} sequence expansions.
.DESCRIPTION
    Most tests run against a synthetic extension tree built in a temp directory
    and pointed at by redirecting the module's $script:ExtensionDir, so the
    loader is exercised end to end (including Import-Module -Global) without
    importing the repo's real extensions or writing anything into the repo tree.
    The discovery surface (Get-ExtensionAreaName) is additionally checked
    read-only against the real framework/runner/extension/ tree.

    Covered edges: an area directory that does not exist, a directory with no
    config, an `active:` list that is empty, an active name with no .psm1 on
    disk, -RequireSingle against a multi-extension area, the single-entry
    pipeline unroll that forces callers to write @(Get-ActiveExtensionName ...),
    the "already loaded, do not re-import" guard that stops one area's
    default.psm1 from evicting another's, and a broken area not taking the whole
    Import-ConfiguredExtension bootstrap down with it.

    The loaded-module lookup is also exercised with the module table replaced by
    stand-in rows, for the rules real files cannot stage on every platform: a
    path that differs only by letter case, and a loaded module with no path.

    Throw-based assertions (no Should), so the file runs standalone.
    Run: pwsh -NoProfile -File framework/runner/modules/Test.Extension.Tests.ps1
#>

BeforeAll {
$here = Split-Path -Parent $PSCommandPath
Import-Module powershell-yaml -Force -ErrorAction Stop
Import-Module (Join-Path $here 'Test.Extension.psm1') -Force -DisableNameChecking

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

# Fixtures and helpers at FILE scope, above the first Describe: a Describe body
# runs during discovery and its variables/functions are discarded before any It
# executes. The temp extension tree is a side effect, so it is built in
# BeforeAll -- a file-scope temp dir would be created and deleted during
# discovery, leaving the Its probing a path that no longer exists.

function Initialize-AuthenticationFixtureAutomation {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Prepares production dependencies in a disposable authentication fixture.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Root)
    $repoRoot = Get-YurunaTestRepoRoot -SuiteDirectory $PSScriptRoot
    $source = Join-Path $repoRoot 'framework/automation'
    $target = Join-Path $Root 'framework/automation'
    $null = [IO.Directory]::CreateDirectory($target)
    foreach ($name in @('Yuruna.Common', 'Yuruna.Configuration', 'Yuruna.StateFile')) {
        Copy-Item -LiteralPath (Join-Path $source "$name.psm1") -Destination $target
    }
    $templateDir = Join-Path $Root 'config/template'
    $null = [IO.Directory]::CreateDirectory($templateDir)
    $template = Join-Path $repoRoot 'config/template/users.yml.template'
    Copy-Item -LiteralPath $template -Destination $templateDir
    $null = [IO.Directory]::CreateDirectory((Join-Path $Root 'config/current'))
    $null = [IO.Directory]::CreateDirectory((Join-Path $Root 'vault/current'))
    $null = [IO.Directory]::CreateDirectory((Join-Path $Root 'data/extension/authentication'))
    # Use the live catalog files without copying the entire catalog tree into every fixture.
    $localeModule = (Join-Path $source 'Yuruna.Globalization.psm1').Replace("'", "''")
    [IO.File]::WriteAllText((Join-Path $target 'Yuruna.Globalization.psm1'), @"
Import-Module '$localeModule' -DisableNameChecking
Export-ModuleMember -Function Format-YurunaOperatorMessage
"@)
}

function Clear-AuthenticationFixtureSession {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Unloads only modules loaded from the disposable fixture checkout.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Root)

    $automation = Join-Path $Root 'framework/automation'
    foreach ($name in @('Yuruna.Configuration', 'Yuruna.StateFile')) {
        $path = Join-Path $automation "$name.psm1"
        Get-Module -All $name | Where-Object Path -EQ $path | Remove-Module -Force
    }
}

function Get-AuthenticationFixtureStatePath {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Name)

    $directory = switch -Wildcard ($Name) {
        'users.yml*' { 'config/current' }
        'vault.yml*' { 'vault/current' }
        'events.log' { 'data/extension/authentication' }
        default { throw "Unknown authentication fixture file '$Name'." }
    }
    Join-Path -Path $Root -ChildPath $directory -AdditionalChildPath $Name
}

function Use-ExtensionDir {
    <#
    .SYNOPSIS
        Point the loader at an extension root. The module resolves its root
        from $PSScriptRoot at import, so redirecting the module-scope variable
        is the only way to exercise the loader against a synthetic tree.
    #>
    [CmdletBinding()] [OutputType([void])] param([Parameter(Mandatory)][string]$Path)
    & (Get-Module Test.Extension) {
        param($p)
        $script:ExtensionDir = $p
        $script:RepoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $p))
    } $Path
}

function Get-ExtensionDirInUse {
    <#
    .SYNOPSIS
        Read back the loader's current extension root.
    #>
    [CmdletBinding()] [OutputType([string])] param()
    return (& (Get-Module Test.Extension) { $script:ExtensionDir })
}

function New-ExtensionArea {
    <#
    .SYNOPSIS
        Write a synthetic extension's manifest template and code directory,
        with optional contract and module files.
    .PARAMETER ActiveName
        Names for the config's `active:` list. Pass @() for an empty list.
    .PARAMETER ModuleName
        Module basenames to actually create on disk. Omit one that is in
        ActiveName to model a config that points at a missing .psm1.
    .PARAMETER RequiredFunction
        Contract verbs. Omit entirely to write no contract file at all.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test fixture writing into a temp dir owned by this suite.')]
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Area,
        [AllowEmptyCollection()][string[]]$ActiveName = @(),
        [AllowEmptyCollection()][string[]]$ModuleName = @(),
        [string[]]$RequiredFunction,
        [switch]$NoConfig,
        [switch]$EmptyContract
    )
    $dir = Join-Path $Root $Area
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    if (-not $NoConfig) {
        $lines = if ($ActiveName.Count -eq 0) { @('active: []') } else { @('active:') + ($ActiveName | ForEach-Object { "  - $_" }) }
        $templateDir = Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $Root))) 'config/template'
        $null = [IO.Directory]::CreateDirectory($templateDir)
        Set-Content -LiteralPath (Join-Path $templateDir "$Area.config.yml.template") -Value ($lines -join "`n")
    }
    if ($EmptyContract) {
        Set-Content -LiteralPath (Join-Path $dir "$Area.contract.yml") -Value "area: $Area"
    } elseif ($PSBoundParameters.ContainsKey('RequiredFunction')) {
        $lines = @("area: $Area", 'requiredFunctions:') + ($RequiredFunction | ForEach-Object { "  - $_" })
        Set-Content -LiteralPath (Join-Path $dir "$Area.contract.yml") -Value ($lines -join "`n")
    }
    foreach ($m in $ModuleName) {
        # Each synthetic module exports one Get-<Module>Thing verb so the
        # contract / method-resolution tests have something real to find.
        $body = @(
            "function Get-$($m)Thing { param([string]`$Value) return `"$m`:`$Value`" }"
            "Export-ModuleMember -Function Get-$($m)Thing"
        ) -join "`n"
        Set-Content -LiteralPath (Join-Path $dir "$m.psm1") -Value $body
    }
    return $dir
}

    $realExtensionDir = Get-ExtensionDirInUse
    if (-not $realExtensionDir) {
        throw 'Test.Extension exposes no $script:ExtensionDir to redirect; the loader cannot be pointed at a synthetic tree.'
    }
    $fixtureRoot = New-YurunaTestTempDir -Prefix 'yuruna-ext'
    $extRoot = Join-Path $fixtureRoot 'framework/runner/extension'

    # yzsolo    : healthy single-extension area, contract fully covered.
    # yzpartial : contract declares two verbs, the module exports one -> warns.
    # yznocon   : no contract file at all -> coverage check is a no-op.
    # yzblank   : contract file with no requiredFunctions entries.
    # yzempty   : `active: []`.
    # yzghost   : active name whose .psm1 is not on disk.
    # yzmulti   : two active extensions, both present.
    # yzbare    : a directory with no config at all (half-staged contribution).
    $null = New-ExtensionArea -Root $extRoot -Area 'yzsolo'    -ActiveName @('yzsolo1') -ModuleName @('yzsolo1') -RequiredFunction @('Get-yzsolo1Thing')
    $null = New-ExtensionArea -Root $extRoot -Area 'yzpartial' -ActiveName @('yzpart1') -ModuleName @('yzpart1') -RequiredFunction @('Get-yzpart1Thing', 'Set-yzpart1Thing')
    $null = New-ExtensionArea -Root $extRoot -Area 'yznocon'   -ActiveName @('yznocon1') -ModuleName @('yznocon1')
    $null = New-ExtensionArea -Root $extRoot -Area 'yzblank'   -ActiveName @('yzblank1') -ModuleName @('yzblank1') -EmptyContract
    $null = New-ExtensionArea -Root $extRoot -Area 'yzempty'   -ActiveName @()
    $null = New-ExtensionArea -Root $extRoot -Area 'yzghost'   -ActiveName @('yzghost1')
    $null = New-ExtensionArea -Root $extRoot -Area 'yzmulti'   -ActiveName @('yzmulti1', 'yzmulti2') -ModuleName @('yzmulti1', 'yzmulti2')
    $null = New-ExtensionArea -Root $extRoot -Area 'yzbare'    -NoConfig

    Use-ExtensionDir -Path $extRoot
    $operatorPath = Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))) 'framework/automation/Yuruna.Globalization.psm1'
    $script:FixtureOperatorModule = Import-Module $operatorPath -Global -PassThru -DisableNameChecking
    $script:PreviousOperatorContext = & $script:FixtureOperatorModule { $script:OperatorContext }
    $null = Get-YurunaOperatorLocale
    & $script:FixtureOperatorModule {
        $script:OperatorContext = New-LocaleContext -ConfigLanguage 'en-US' -ProcessCulture 'en-US'
    }
}

AfterAll {
    & $script:FixtureOperatorModule { param($Previous) $script:OperatorContext = $Previous } $script:PreviousOperatorContext
    if ($realExtensionDir) { Use-ExtensionDir -Path $realExtensionDir }
    foreach ($m in @('yzsolo1', 'yzpart1', 'yznocon1', 'yzblank1', 'yzmulti1', 'yzmulti2')) {
        Remove-Module -Name $m -Force -ErrorAction SilentlyContinue
    }
    Remove-YurunaTestTempDir $fixtureRoot
}

Describe 'authentication provider read-only credential plans' {
    BeforeAll {
        $script:AuthSource = Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))) 'framework/runner/extension/authentication/default.psm1'
        function Set-AuthFixtureData {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Writes only disposable authentication fixtures under TestDrive.')]
            [CmdletBinding()]
            param([string]$Users, [string]$Vault)
            if ($PSBoundParameters.ContainsKey('Users')) { [IO.File]::WriteAllText((Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name 'users.yml'), $Users) }
            if ($PSBoundParameters.ContainsKey('Vault')) { [IO.File]::WriteAllText((Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name 'vault.yml'), $Vault) }
        }
        function Get-AuthFixtureSnapshot {
            @(Get-ChildItem -LiteralPath $script:AuthRoot -Recurse -Force | Sort-Object FullName | ForEach-Object {
                # Windows directory enumeration can return metadata cached before fixture writes.
                $_.Refresh()
                [ordered]@{
                    Path = [IO.Path]::GetRelativePath($script:AuthRoot, $_.FullName)
                    Directory = $_.PSIsContainer
                    Hash = if ($_.PSIsContainer) { '' } else { (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash }
                    Modified = $_.LastWriteTimeUtc.Ticks
                    Attributes = [string]$_.Attributes
                    Mode = if ($IsWindows) { '' } else { [string]$_.UnixFileMode }
                }
            }) | ConvertTo-Json -Depth 5 -Compress
        }
        function Invoke-AuthPreview {
            param([string]$Username = 'fixture-user', [string]$ProposedSecret)
            $parameters = @{ Username = $Username; ReadOnly = $true }
            if ($PSBoundParameters.ContainsKey('ProposedSecret')) { $parameters.ProposedSecret = $ProposedSecret }
            & $script:AuthModule { param($Parameters) Get-Password @Parameters } $parameters
        }
        function Set-AuthDeniedFixture {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Writes and redirects only disposable provider state under TestDrive.')]
            [CmdletBinding()]
            [OutputType([hashtable])]
            param([ValidateSet('vault', 'mapping', 'template')][string]$Source)
            Set-AuthFixtureData -Users 'users: {}' -Vault "users:`n  fixture-user:`n    password: fixture-raw-secret`n  operator-slot:`n    password: fixture-mapped-secret`n"
            $directory = Join-Path $script:AuthRoot 'denied'
            $null = [IO.Directory]::CreateDirectory($directory)
            $path = Join-Path $directory "$Source.yml"
            $content = if ($Source -eq 'vault') { "users:`n  fixture-user:`n    password: fixture-stored-secret`n" }
                else { "users:`n  fixture-user:`n    vaultKey: operator-slot`n" }
            [IO.File]::WriteAllText($path, $content)
            & $script:AuthModule {
                param($Source, $Path)
                switch ($Source) {
                    'vault' { $script:VaultPath = $Path }
                    'mapping' { $script:UsersPath = $Path }
                    'template' { $script:UsersPath = Join-Path $script:VaultDir 'missing-users.yml'; $script:UsersTemplate = $Path }
                }
            } $Source $path
            return @{ Directory=$directory; Path=$path }
        }
        function Invoke-AuthDeniedProbe {
            param([string]$Path)
            & $script:AuthModule {
                param($DeniedPath)
                $script:DeniedProbePath = $DeniedPath
                function script:Test-Path {
                    [CmdletBinding()]
                    param([Parameter(Position=0)][string]$Path, [string]$LiteralPath)
                    $target = if ($PSBoundParameters.ContainsKey('LiteralPath')) { $LiteralPath } else { $Path }
                    if ($target -eq $script:DeniedProbePath) {
                        Write-Error -Message 'Fixture authentication path is inaccessible.' -Category PermissionDenied
                        return $false
                    }
                    Microsoft.PowerShell.Management\Test-Path @PSBoundParameters
                }
            } $Path
        }
    }
    BeforeEach {
        $script:AuthRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        Initialize-AuthenticationFixtureAutomation -Root $script:AuthRoot
        $provider = Join-Path $script:AuthRoot 'framework/runner/extension/authentication'
        $null = [IO.Directory]::CreateDirectory($provider)
        $copy = Join-Path $provider 'AuthReadOnlyFixture.psm1'
        Copy-Item -LiteralPath $script:AuthSource -Destination $copy
        $script:AuthModule = Import-Module -Name $copy -Force -PassThru -DisableNameChecking
    }
    AfterEach {
        Remove-Module -ModuleInfo $script:AuthModule -Force
        Clear-AuthenticationFixtureSession -Root $script:AuthRoot
    }

    It 'snapshots current directory metadata instead of stale enumeration values' {
        $directory=Join-Path $script:AuthRoot 'metadata'
        $null=[IO.Directory]::CreateDirectory($directory)
        $script:StaleSnapshotDirectory=Get-Item -LiteralPath $directory
        $null=$script:StaleSnapshotDirectory.LastWriteTimeUtc
        $expected=[datetime]::new(2025,1,2,3,4,5,[DateTimeKind]::Utc)
        [IO.Directory]::SetLastWriteTimeUtc($directory,$expected)
        Mock Get-ChildItem { $script:StaleSnapshotDirectory } -ParameterFilter { $LiteralPath -eq $script:AuthRoot }

        (Get-AuthFixtureSnapshot | ConvertFrom-Json).Modified | Should -Be $expected.Ticks
        $changed=$expected.AddMinutes(1)
        [IO.Directory]::SetLastWriteTimeUtc($directory,$changed)
        (Get-AuthFixtureSnapshot | ConvertFrom-Json).Modified | Should -Be $changed.Ticks
    }

    It 'declares the optional safe read capability on the existing getter' {
        $command = & $script:AuthModule { Get-Command Get-Password }
        $command.Parameters.ContainsKey('ReadOnly') | Should -BeTrue
        $command.Parameters.ContainsKey('ProposedSecret') | Should -BeTrue
    }
    It 'reports the actual vault path and only credential presence for a mapped PAT' {
        Set-AuthFixtureData -Users "users:`n  github-mirror-token:`n    vaultKey: operator-slot`n" `
            -Vault "users:`n  operator-slot:`n    password: fixture-existing-secret`n"
        $before = Get-AuthFixtureSnapshot
        $status = & $script:AuthModule { Get-StoredCredentialStatus -LogicalUser 'github-mirror-token' }
        $status.Configured | Should -BeTrue
        $status.Path | Should -BeExactly (Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name 'vault.yml')
        ($status.Keys | Sort-Object) -join ',' | Should -BeExactly 'Configured,Path'
        ($status | ConvertTo-Json) | Should -Not -Match 'fixture-existing-secret'
        Get-AuthFixtureSnapshot | Should -BeExactly $before
    }
    It 'reports anonymous access for a PAT without a published vault mapping' {
        Set-AuthFixtureData -Users 'users: {}' -Vault "users:`n  github-mirror-token:`n    password: fixture-existing-secret`n"
        $before = Get-AuthFixtureSnapshot
        $status = & $script:AuthModule { Get-StoredCredentialStatus -LogicalUser 'github-mirror-token' }
        $status.Configured | Should -BeFalse
        Get-AuthFixtureSnapshot | Should -BeExactly $before
    }
    It 'reports an absent PAT without bootstrapping or modifying files' {
        $before = Get-AuthFixtureSnapshot
        $status = & $script:AuthModule { Get-StoredCredentialStatus -LogicalUser 'github-mirror-token' }
        $status.Configured | Should -BeFalse
        Get-AuthFixtureSnapshot | Should -BeExactly $before
    }
    It 'plans an absent automatic credential without creating runtime files or caching a mapping' {
        $before = Get-AuthFixtureSnapshot
        Invoke-AuthPreview | Should -BeNullOrEmpty
        Get-AuthFixtureSnapshot | Should -BeExactly $before
        (& $script:AuthModule { $script:UsersConfig }) | Should -BeNullOrEmpty
    }
    It 'uses the template mapping without bootstrapping users.yml' {
        $template = Join-Path $script:AuthRoot 'config/template/users.yml.template'
        [IO.File]::WriteAllText($template, "users:`n  fixture-user:`n    vaultKey: operator-slot`n")
        $before = Get-AuthFixtureSnapshot
        { Invoke-AuthPreview } | Should -Throw '*operator-slot*'
        Get-AuthFixtureSnapshot | Should -BeExactly $before
    }
    It 'does not merge new template users into an existing operator mapping' {
        Set-AuthFixtureData -Users "users:`n  operator-user:`n    vaultKey: operator-slot`n"
        $before = Get-AuthFixtureSnapshot
        Invoke-AuthPreview -Username 'stash-admin' | Should -BeNullOrEmpty
        Get-AuthFixtureSnapshot | Should -BeExactly $before
    }
    It 'returns the existing <Case> secret without touching files or the audit log' -ForEach @(
        @{ Case='logical'; Mapping=''; Key='fixture-user' },
        @{ Case='mapped'; Mapping='operator-slot'; Key='operator-slot' }
    ) {
        Set-AuthFixtureData -Users "users:`n  fixture-user:`n    vaultKey: '$Mapping'`n" `
            -Vault "users:`n  ${Key}:`n    password: fixture-existing-secret`n    previousPassword: fixture-prior-secret`n"
        [IO.File]::WriteAllText((Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name 'events.log'), "fixture audit record`n")
        $before = Get-AuthFixtureSnapshot
        Invoke-AuthPreview | Should -BeExactly 'fixture-existing-secret'
        Get-AuthFixtureSnapshot | Should -BeExactly $before
    }
    It 'refuses a missing explicitly mapped credential without logging or generating' {
        Set-AuthFixtureData -Users "users:`n  fixture-user:`n    vaultKey: operator-slot`n" -Vault 'users: {}'
        $before = Get-AuthFixtureSnapshot
        { Invoke-AuthPreview } | Should -Throw '*operator-slot*'
        Get-AuthFixtureSnapshot | Should -BeExactly $before
    }
    It 'refuses <Case> stored data without replacing or logging it' -ForEach @(
        @{ Case='an empty secret'; Vault="users:`n  fixture-user:`n    password: ''`n" },
        @{ Case='a non-string secret'; Vault="users:`n  fixture-user:`n    password: 12345`n" },
        @{ Case='a scalar credential'; Vault="users:`n  fixture-user: invalid`n" },
        @{ Case='a scalar users map'; Vault='users: invalid' },
        @{ Case='a scalar vault'; Vault='invalid' },
        @{ Case='malformed vault YAML'; Vault='users: [' }
    ) {
        Set-AuthFixtureData -Users 'users: {}' -Vault $Vault
        $before = Get-AuthFixtureSnapshot
        { Invoke-AuthPreview } | Should -Throw
        Get-AuthFixtureSnapshot | Should -BeExactly $before
    }
    It 'refuses <Case> mapping data without bootstrapping or merging it' -ForEach @(
        @{ Case='malformed'; Users='users: [' },
        @{ Case='a scalar users map'; Users='users: invalid' },
        @{ Case='a scalar user'; Users="users:`n  fixture-user: invalid`n" }
    ) {
        Set-AuthFixtureData -Users $Users -Vault 'users: {}'
        $before = Get-AuthFixtureSnapshot
        { Invoke-AuthPreview } | Should -Throw
        Get-AuthFixtureSnapshot | Should -BeExactly $before
    }
    It 'never invokes generation, persistence, locking, template merging or audit functions during a safe read' {
        Set-AuthFixtureData -Users 'users: {}' -Vault "users:`n  fixture-user:`n    password: fixture-existing-secret`n"
        & $script:AuthModule {
            function script:New-RandomPassword { throw 'Preview attempted generation' }
            function script:Write-VaultUnlocked { throw 'Preview attempted persistence' }
            function script:Set-YurunaConfigDocument { throw 'Preview attempted persistence' }
            function script:New-YurunaConfigDocument { throw 'Preview attempted bootstrap' }
            function script:Update-YurunaConfigDocument { throw 'Preview attempted template reconciliation' }
            function script:Use-YurunaConfigLock { throw 'Preview attempted locking' }
            function script:Merge-UsersTemplateEntry { throw 'Preview attempted template merge' }
            function script:Write-VaultEvent { throw 'Preview attempted auditing' }
        }
        Invoke-AuthPreview | Should -BeExactly 'fixture-existing-secret'
    }
    It 'refuses a directory in place of the <Name> file without changing it' -ForEach @(
        @{ Name='users.yml' }, @{ Name='vault.yml' }
    ) {
        Set-AuthFixtureData
        $null = [IO.Directory]::CreateDirectory((Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name $Name))
        $before = Get-AuthFixtureSnapshot
        { Invoke-AuthPreview } | Should -Throw
        Get-AuthFixtureSnapshot | Should -BeExactly $before
    }
    It 'reads existing files whose mode permits no writes without changing their modes' -Skip:$IsWindows {
        Set-AuthFixtureData -Users 'users: {}' -Vault "users:`n  fixture-user:`n    password: fixture-existing-secret`n"
        $targets = @('users.yml', 'vault.yml' | ForEach-Object { Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name $_ })
        $directories = @($targets | Split-Path -Parent)
        $files = @(Get-Item -LiteralPath $targets)
        try {
            foreach ($file in $files) { [IO.File]::SetUnixFileMode($file.FullName, [IO.UnixFileMode]::UserRead) }
            foreach ($directory in $directories) {
                [IO.File]::SetUnixFileMode($directory, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserExecute)
            }
            $before = Get-AuthFixtureSnapshot
            Invoke-AuthPreview | Should -BeExactly 'fixture-existing-secret'
            Get-AuthFixtureSnapshot | Should -BeExactly $before
        } finally {
            foreach ($directory in $directories) {
                [IO.File]::SetUnixFileMode($directory, [IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
            }
            foreach ($file in $files) { [IO.File]::SetUnixFileMode($file.FullName, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite) }
        }
    }
    It 'refuses an inaccessible <Source> path under Continue with <Probe> probes' -ForEach @(
        foreach ($source in 'vault', 'mapping', 'template') {
            @{ Source=$source; Probe='native permission' },
            @{ Source=$source; Probe='modeled permission' }
        }
    ) {
        $fixture = Set-AuthDeniedFixture -Source $Source
        $before = Get-AuthFixtureSnapshot
        $native = -not $IsWindows -and [Environment]::UserName -ne 'root' -and $Probe -eq 'native permission'
        $previousMode = if ($native) { [IO.File]::GetUnixFileMode($fixture.Directory) }
        if (-not $native) { Invoke-AuthDeniedProbe -Path $fixture.Path }
        $refused = $false
        try {
            if ($native) { [IO.File]::SetUnixFileMode($fixture.Directory, [IO.UnixFileMode]::None) }
            try {
                $null = & $script:AuthModule {
                    $ErrorActionPreference = 'Continue'
                    Get-Password -Username 'fixture-user' -ReadOnly -ErrorAction Continue
                } 2>$null
            } catch { $refused = $true }
            if ($native) { [int][IO.File]::GetUnixFileMode($fixture.Directory) | Should -Be 0 }
        } finally {
            if ($native) { [IO.File]::SetUnixFileMode($fixture.Directory, $previousMode) }
        }
        $refused | Should -BeTrue -Because 'an inaccessible existing source cannot become an absent automatic credential'
        Get-AuthFixtureSnapshot | Should -BeExactly $before
    }
    It 'simulates a proposed raw-logical write when <Case>' -ForEach @(
        @{ Case='its automatic entry is missing'; Mapping=''; Vault='users: {}'; Expected='fixture-proposed-secret' },
        @{ Case='its automatic entry exists'; Mapping=''; Vault="users:`n  fixture-user:`n    password: fixture-old-secret`n"; Expected='fixture-proposed-secret' },
        @{ Case='its automatic entry will be replaced'; Mapping=''; Vault="users:`n  fixture-user:`n    password: ''`n"; Expected='fixture-proposed-secret' },
        @{ Case='the getter reads another mapped slot'; Mapping='operator-slot'; Vault="users:`n  operator-slot:`n    password: fixture-mapped-secret`n"; Expected='fixture-mapped-secret' }
    ) {
        Set-AuthFixtureData -Users "users:`n  fixture-user:`n    vaultKey: '$Mapping'`n" -Vault $Vault
        $before = Get-AuthFixtureSnapshot
        Invoke-AuthPreview -ProposedSecret 'fixture-proposed-secret' | Should -BeExactly $Expected
        Get-AuthFixtureSnapshot | Should -BeExactly $before
    }
    It 'does not treat a proposed logical write as supplying a missing explicit mapped slot' {
        Set-AuthFixtureData -Users "users:`n  fixture-user:`n    vaultKey: operator-slot`n" -Vault 'users: {}'
        $before = Get-AuthFixtureSnapshot
        { Invoke-AuthPreview -ProposedSecret 'fixture-proposed-secret' } | Should -Throw '*operator-slot*'
        Get-AuthFixtureSnapshot | Should -BeExactly $before
    }
    It 'refuses <Case> proposed writes without creating files' -ForEach @(
        @{ Case='a non-preview'; ReadOnly=$false; Secret='fixture-proposed-secret' },
        @{ Case='an empty'; ReadOnly=$true; Secret='' }
    ) {
        $before = Get-AuthFixtureSnapshot
        { & $script:AuthModule { param($Preview, $Value) Get-Password -Username 'fixture-user' -ReadOnly:$Preview -ProposedSecret $Value } $ReadOnly $Secret } |
            Should -Throw '*ProposedSecret requires*'
        Get-AuthFixtureSnapshot | Should -BeExactly $before
    }
    It 'does not let preview reads reuse or replace the normal mapping cache' {
        Set-AuthFixtureData -Users 'users: {}' -Vault "users:`n  operator-slot:`n    password: fixture-mapped-secret`n"
        $null = & $script:AuthModule { Read-UsersConfig }
        $cached = & $script:AuthModule { $script:UsersConfig | ConvertTo-Json -Depth 10 -Compress }
        [IO.File]::WriteAllText((Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name 'users.yml'), "users:`n  fixture-user:`n    vaultKey: operator-slot`n")
        $before = Get-AuthFixtureSnapshot
        Invoke-AuthPreview | Should -BeExactly 'fixture-mapped-secret'
        (& $script:AuthModule { $script:UsersConfig | ConvertTo-Json -Depth 10 -Compress }) | Should -BeExactly $cached
        Get-AuthFixtureSnapshot | Should -BeExactly $before
    }
    It 'preserves normal bootstrap, generation, audit and repeated lookup behavior' {
        $first = & $script:AuthModule { Get-Password -Username 'fixture-user' }
        $first | Should -Not -BeNullOrEmpty
        $vault = Get-Content -Raw -LiteralPath (Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name 'vault.yml') | ConvertFrom-Yaml
        $vault.users.'fixture-user'.password | Should -BeExactly $first
        $second = & $script:AuthModule { Get-Password -Username 'fixture-user' }
        $second | Should -BeExactly $first
        Test-Path -LiteralPath (Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name 'users.yml') | Should -BeTrue
        @(Get-Content -LiteralPath (Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name 'events.log')).Count | Should -BeGreaterThan 1
    }
}

Describe 'authentication state files that cannot be read as a mapping' {
    # An interrupted copy can leave zero-byte files under their usual names.
    # A normal writer must leave those bytes in place for repair to retain.
    BeforeAll {
        $script:AuthSource = Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))) 'framework/runner/extension/authentication/default.psm1'
        $script:OperatorUsers = "strict: true`nusers:`n  yuuser24:`n    localOSUser: yuuser24`n    corporate:`n      domain: FIXTURE`n      sam: operator-sam`n      upn: operator@fixture.test`n    vaultKey: operator-slot`n    localOSPasswordRef: ''`n"
        $script:OperatorVault = "users:`n  operator-slot:`n    password: operator-chosen-secret`n"
        function Set-AuthStateFile {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Writes only disposable authentication fixtures under TestDrive.')]
            [CmdletBinding()]
            param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][AllowEmptyString()][string]$Text)
            [IO.File]::WriteAllText((Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name $Name), $Text)
        }
        function Get-AuthStateText([string]$Name) { [IO.File]::ReadAllText((Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name $Name)) }
        function Get-AuthStateBackup([string]$Name) {
            $store = if ($Name -eq 'vault.yml') { 'vault' } else { 'config' }
            $historyPath = Join-Path $script:AuthRoot "$store/previous/$Name"
            if ([IO.Directory]::Exists($historyPath)) {
                Get-ChildItem -LiteralPath $historyPath -File
            }
        }
    }
    BeforeEach {
        $script:AuthRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        Initialize-AuthenticationFixtureAutomation -Root $script:AuthRoot
        $provider = Join-Path $script:AuthRoot 'framework/runner/extension/authentication'
        $null = [IO.Directory]::CreateDirectory($provider)
        $copy = Join-Path $provider 'AuthRepairFixture.psm1'
        Copy-Item -LiteralPath $script:AuthSource -Destination $copy
        $script:TemplatePath = Join-Path $script:AuthRoot 'config/template/users.yml.template'
        $script:AuthModule = Import-Module -Name $copy -Force -PassThru -DisableNameChecking
    }
    AfterEach {
        Remove-Module -ModuleInfo $script:AuthModule -Force
        Clear-AuthenticationFixtureSession -Root $script:AuthRoot
    }

    It 'retains an empty users.yml in history and recreates it from the template' {
        Set-AuthStateFile -Name 'users.yml' -Text ''
        Set-AuthStateFile -Name 'vault.yml' -Text $script:OperatorVault
        { & $script:AuthModule { Set-UserVaultKey -LogicalUser yuuser24 -VaultKey operator-slot -Confirm:$false } } |
            Should -Throw '*config-corrupt*'
        Get-AuthStateText 'users.yml' | Should -BeExactly ''
        $repairs = @(& $script:AuthModule { Repair-AuthenticationStateFile -Confirm:$false })
        $repairs.Count | Should -Be 1
        $repairs[0].Name | Should -BeExactly 'users.yml'
        $repairs[0].Problem | Should -BeExactly 'empty'
        $repairs[0].Recreated | Should -BeTrue
        Get-AuthStateText 'users.yml' | Should -BeExactly ([IO.File]::ReadAllText($script:TemplatePath))
        $backup = Get-AuthStateBackup 'users.yml'
        $backup.Count | Should -Be 1
        $backup[0].FullName | Should -BeExactly $repairs[0].BackupPath
        $backup[0].Length | Should -Be 0
        Get-AuthStateText 'vault.yml' | Should -BeExactly $script:OperatorVault
        (& $script:AuthModule { Read-UsersConfig }).users.Contains('yuuser24') | Should -BeTrue
        (& $script:AuthModule { Set-UserVaultKey -LogicalUser yuuser24 -VaultKey operator-slot -Confirm:$false }) | Should -BeTrue
        (Get-AuthStateText 'users.yml' | ConvertFrom-Yaml).users.yuuser24.vaultKey | Should -BeExactly 'operator-slot'
    }
    It 'retains the exact bytes of an unparseable vault.yml and leaves the vault absent' {
        $broken = "users:`n  operator-slot:`n    password: [unterminated`n"
        Set-AuthStateFile -Name 'vault.yml' -Text $broken
        Set-AuthStateFile -Name 'users.yml' -Text $script:OperatorUsers
        $repairs = @(& $script:AuthModule { Repair-AuthenticationStateFile -Confirm:$false })
        $repairs.Count | Should -Be 1
        $repairs[0].Name | Should -BeExactly 'vault.yml'
        $repairs[0].Problem | Should -BeExactly 'unparseable'
        $repairs[0].Recreated | Should -BeFalse
        Test-Path -LiteralPath (Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name 'vault.yml') | Should -BeFalse
        [IO.File]::ReadAllText($repairs[0].BackupPath) | Should -BeExactly $broken
        Get-AuthStateText 'users.yml' | Should -BeExactly $script:OperatorUsers
        & $script:AuthModule { Test-VaultEntry -VaultKey 'operator-slot' } | Should -BeFalse
    }
    It 'treats a root that is not a mapping as damaged' {
        Set-AuthStateFile -Name 'users.yml' -Text "- yuuser24`n- yuuser26`n"
        Set-AuthStateFile -Name 'vault.yml' -Text 'just a sentence'
        $repairs = @(& $script:AuthModule { Repair-AuthenticationStateFile -Confirm:$false })
        @($repairs | ForEach-Object { "$($_.Name)=$($_.Problem)" }) | Should -Be @('vault.yml=not-a-mapping', 'users.yml=not-a-mapping')
        (Get-AuthStateBackup 'users.yml').Count | Should -Be 1
        (Get-AuthStateBackup 'vault.yml').Count | Should -Be 1
    }
    It 'leaves readable files and every operator value in them untouched' {
        Set-AuthStateFile -Name 'users.yml' -Text $script:OperatorUsers
        Set-AuthStateFile -Name 'vault.yml' -Text $script:OperatorVault
        $targets = @('users.yml', 'vault.yml' | ForEach-Object { Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name $_ })
        $before = @(Get-Item -LiteralPath $targets | ForEach-Object { "$($_.Name):$((Get-FileHash -LiteralPath $_.FullName).Hash):$($_.LastWriteTimeUtc.Ticks)" })
        @(& $script:AuthModule { Repair-AuthenticationStateFile -Confirm:$false }).Count | Should -Be 0
        @(Get-Item -LiteralPath $targets | ForEach-Object { "$($_.Name):$((Get-FileHash -LiteralPath $_.FullName).Hash):$($_.LastWriteTimeUtc.Ticks)" }) | Should -Be $before
        Get-AuthStateText 'users.yml' | Should -BeExactly $script:OperatorUsers
    }
    It 'does not repair a file that a writer completes between the two reads' {
        Set-AuthStateFile -Name 'users.yml' -Text ''
        Set-AuthStateFile -Name 'vault.yml' -Text $script:OperatorVault
        $finished = $script:OperatorUsers
        $usersPath = Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name 'users.yml'
        Mock Start-Sleep -ModuleName AuthRepairFixture { [IO.File]::WriteAllText($usersPath, $finished) }
        @(& $script:AuthModule { Repair-AuthenticationStateFile -Confirm:$false }).Count | Should -Be 0
        Get-AuthStateText 'users.yml' | Should -BeExactly $script:OperatorUsers
        (Get-AuthStateBackup 'users.yml').Count | Should -Be 0
    }
    It 'changes nothing under -WhatIf' {
        Set-AuthStateFile -Name 'users.yml' -Text ''
        @(& $script:AuthModule { Repair-AuthenticationStateFile -WhatIf }).Count | Should -Be 0
        Get-AuthStateText 'users.yml' | Should -BeExactly ''
        (Get-AuthStateBackup 'users.yml').Count | Should -Be 0
    }
}

Describe 'default authentication provider state files that cannot be read or replaced' {
    # The provider's functions see the session's error preference, which is
    # Continue for a script started by path from a PowerShell prompt whatever
    # that script sets for itself. Every case here runs under Continue, where an
    # existing file read as empty, or a write that fails without stopping its
    # caller, lets the next write replace what the file still holds.
    BeforeAll {
        $script:AuthSource = Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))) 'framework/runner/extension/authentication/default.psm1'
        $script:AuthTemplate = Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))) 'config/template/users.yml.template'
        $script:TwoEntries = "users:`n  fixture-a:`n    password: fixture-secret-a`n  fixture-b:`n    password: fixture-secret-b`n"
        $script:OperatorUsers = "strict: true`nusers:`n  yuruna-pool:`n    vaultKey: smb.yuruna-pool`n  internal-auth-key:`n    vaultKey: internal-auth-key`n"
        # One argument set per call, shared by the call made inside this
        # session and the one made from a caller session of its own.
        $script:VaultCallText = @{
            'Test-VaultEntry'            = "Test-VaultEntry -VaultKey 'fixture-a'"
            'Get-Password'               = "Get-Password -Username 'fixture-auto'"
            'Get-LocalOSPassword'        = "Get-LocalOSPassword -Username 'fixture-auto'"
            'Set-Password'               = "Set-Password -Username 'fixture-new' -NewPassword 'fixture-new-secret'"
            'Remove-VaultEntry'          = "Remove-VaultEntry -VaultKey 'fixture-b' -Confirm:`$false"
            'Initialize-VaultConnection' = 'Initialize-VaultConnection'
            'Set-UserVaultKey'           = "Set-UserVaultKey -LogicalUser 'yuruna-stash' -VaultKey 'smb.yuruna-stash' -Confirm:`$false"
            'Remove-UserEntry'           = "Remove-UserEntry -LogicalUser 'yuruna-pool' -Confirm:`$false"
        }
        function Set-VaultStateFile {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Writes only disposable authentication fixtures under a test temp folder.')]
            [CmdletBinding()]
            param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][AllowEmptyString()][string]$Text)
            [IO.File]::WriteAllText((Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name $Name), $Text)
        }
        function Get-VaultStateSnapshot {
            $currentDirectories = $script:VaultFile, $script:UsersFile | Split-Path -Parent
            $auditDirectory = Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name 'events.log' | Split-Path -Parent
            @(Get-ChildItem -LiteralPath ($currentDirectories + $auditDirectory) -Recurse -Force | Sort-Object FullName | ForEach-Object {
                    # Windows directory enumeration can return metadata cached before fixture writes.
                    $_.Refresh()
                    $hash = if ($_.PSIsContainer) { 'directory' } else { (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash }
                    '{0}|{1}|{2}' -f [IO.Path]::GetRelativePath($script:AuthRoot, $_.FullName), $hash, $_.LastWriteTimeUtc.Ticks
                }) -join "`n"
        }
        function Get-StateTemporaryFile {
            $directories = $script:VaultFile, $script:UsersFile | Split-Path -Parent
            @(Get-ChildItem -LiteralPath $directories -Force -Filter '*.tmp' | ForEach-Object Name)
        }
        function Invoke-VaultCall {
            # Runs the call inside the module, under Continue.
            param([Parameter(Mandatory)][string]$Call)
            & $script:AuthModule {
                param($Text)
                $ErrorActionPreference = 'Continue'
                & ([scriptblock]::Create($Text))
            } $script:VaultCallText[$Call] 2>$null 3>$null
        }
        function Invoke-VaultCallAsCaller {
            # Makes the call the way a script started by path from a PowerShell
            # prompt makes it: in a session of its own, under the session's
            # preference (Continue unless one is given), with no try/catch around
            # it and one more statement after it. A try/catch anywhere above a
            # call turns its statement-terminating errors into exceptions, so
            # only a separate session shows whether the caller goes on to its
            # next statement. Returned holds what the call returned to a caller
            # that went on.
            param(
                [Parameter(Mandatory)][string]$Call,
                [ValidateSet('Continue', 'SilentlyContinue', 'Ignore')][string]$Preference = 'Continue',
                [switch]$RefuseTemporaryFile
            )
            $shell = [PowerShell]::Create()
            try {
                [void]$shell.AddScript({
                    param($Path, $RefuseTemporaryFile)
                    Import-Module powershell-yaml -ErrorAction Stop
                    Import-Module $Path -DisableNameChecking -ErrorAction Stop
                    if ($RefuseTemporaryFile) {
                        $root = [IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $Path) '../../../..'))
                        $state = Import-Module (Join-Path $root 'framework/automation/Yuruna.StateFile.psm1') -DisableNameChecking -PassThru
                        & $state {
                            function script:New-YurunaStateFileStream {
                                throw [IO.IOException]::new('Fixture could not create the temporary state file.')
                            }
                        }
                    }
                }.ToString()).AddArgument($script:AuthModule.Path).AddArgument([bool]$RefuseTemporaryFile)
                $null = $shell.Invoke()
                $shell.Commands.Clear()
                [void]$shell.AddScript("`$ErrorActionPreference = '$Preference'`n`$returned = @($($script:VaultCallText[$Call]))`n'caller continued'`n`$returned")
                $output = @()
                $threw = ''
                try { $output = @($shell.Invoke() | ForEach-Object { $_.psobject.BaseObject }) } catch { $threw = $_.Exception.GetBaseException().Message }
                $continued = $output.Count -gt 0 -and "$($output[0])" -ceq 'caller continued'
                [pscustomobject]@{ Continued = $continued; Returned = @($output | Select-Object -Skip 1); Threw = $threw }
            } finally { $shell.Dispose() }
        }
        function Invoke-VaultDeniedProbe {
            # Refuse the probe or the actual provider read everywhere it is used.
            param([Parameter(Mandatory)][ValidateSet('existence', 'content')][string]$Probe, [Parameter(Mandatory)][string]$Path)
            if ($Probe -eq 'existence') {
                & $script:AuthModule {
                    param($DeniedPath)
                    $script:DeniedProbePath = $DeniedPath
                    function script:Test-Path {
                        [CmdletBinding()]
                        [OutputType([bool])]
                        param([Parameter(Position = 0)][string]$Path, [string]$LiteralPath)
                        $target = if ($PSBoundParameters.ContainsKey('LiteralPath')) { $LiteralPath } else { $Path }
                        if ($target -eq $script:DeniedProbePath) {
                            Write-Error -Message 'Fixture state file is inaccessible.' -Category PermissionDenied
                            return $false
                        }
                        Microsoft.PowerShell.Management\Test-Path @PSBoundParameters
                    }
                } $Path
                return
            }
            $configPath = Join-Path $script:AuthRoot 'framework/automation/Yuruna.Configuration.psm1'
            $configModule = Get-Module -All Yuruna.Configuration | Where-Object Path -eq $configPath
            & $configModule {
                param($DeniedPath)
                $provider = $script:YurunaConfigProviders['yaml-file']
                $read = $provider.Read
                $deniedReadPath = $DeniedPath
                $provider.Read = {
                    param($location, $arguments)
                    if ($location.Path -eq $deniedReadPath) { throw 'Fixture state file is unreadable.' }
                    & $read $location $arguments
                }.GetNewClosure()
            } $Path
        }
        function Read-OpenHandle {
            param([Parameter(Mandatory)][IO.FileStream]$Stream)
            $Stream.Position = 0
            $reader = [IO.StreamReader]::new($Stream, [Text.UTF8Encoding]::new($false), $false, 4096, $true)
            try { $reader.ReadToEnd() } finally { $reader.Dispose() }
        }
    }
    BeforeEach {
        $script:AuthRoot = New-YurunaTestTempDir -Prefix 'yuruna-auth-state'
        Initialize-AuthenticationFixtureAutomation -Root $script:AuthRoot
        $provider = Join-Path $script:AuthRoot 'framework/runner/extension/authentication'
        $null = [IO.Directory]::CreateDirectory($provider)
        Copy-Item -LiteralPath $script:AuthSource -Destination (Join-Path $provider 'AuthStateFixture.psm1')
        $script:VaultFile = Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name 'vault.yml'
        $script:UsersFile = Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name 'users.yml'
        $script:AuthModule = Import-Module -Name (Join-Path $provider 'AuthStateFixture.psm1') -Force -PassThru -DisableNameChecking
        & $script:AuthModule {
            Import-Module (Join-Path $script:RepoRoot 'framework/automation/Yuruna.StateFile.psm1') -DisableNameChecking
        }
    }
    AfterEach {
        Remove-Module -ModuleInfo $script:AuthModule -Force
        Clear-AuthenticationFixtureSession -Root $script:AuthRoot
        Remove-YurunaTestTempDir $script:AuthRoot
    }

    It 'reconciles users through the configuration module without replacing operator values or comments' {
        $original = @'
strict: false
users:
  # Keep this operator comment.
  operator:
    localOSUser: operator-account
    vaultKey: operator-slot
'@
        Set-VaultStateFile -Name 'users.yml' -Text $original
        $template = @'
strict: true
users:
  operator:
    localOSUser: template-account
  new-user:
    localOSUser: new-account
  curated-domain:
    corporate: { domain: EXAMPLE }
  curated-key:
    vaultKey: remote-slot
  curated-reference:
    localOSPasswordRef: remote-password
'@
        [IO.File]::WriteAllText((Join-Path $script:AuthRoot 'config/template/users.yml.template'), $template)
        $result = & $script:AuthModule {
            Update-YurunaConfigDocument -ID users -RepoRoot $script:RepoRoot -Writer 'fixture' -Confirm:$false
        }
        $result.Wrote | Should -BeTrue
        $result.Added | Should -BeExactly 'new-user'
        [IO.File]::ReadAllText($script:UsersFile).StartsWith($original, [StringComparison]::Ordinal) | Should -BeTrue
        $result.Content.strict | Should -BeFalse
        $result.Content.users.operator.localOSUser | Should -BeExactly 'operator-account'
        $result.Content.users.operator.vaultKey | Should -BeExactly 'operator-slot'
        $result.Content.users.'new-user'.localOSUser | Should -BeExactly 'new-account'
        @($result.Content.users.Keys | Sort-Object) -join ',' | Should -BeExactly 'new-user,operator'
    }

    Context 'an existing vault.yml that cannot be read is never taken for an empty vault' {
        BeforeEach { Set-VaultStateFile -Name 'users.yml' -Text 'users: {}' }

        It 'refuses <Call> when a directory stands in place of vault.yml, names it, and creates nothing' -ForEach @(
            @{ Call = 'Test-VaultEntry' }, @{ Call = 'Get-Password' }, @{ Call = 'Get-LocalOSPassword' }, @{ Call = 'Set-Password' }, @{ Call = 'Remove-VaultEntry' }
        ) {
            $null = [IO.Directory]::CreateDirectory($script:VaultFile)
            $before = Get-VaultStateSnapshot
            $message = $null
            try { $null = Invoke-VaultCall -Call $Call } catch { $message = $_.Exception.Message }
            $message | Should -Not -BeNullOrEmpty -Because 'an existing vault that cannot be read is not an empty one'
            $message | Should -Match ([regex]::Escape($script:VaultFile))
            Get-VaultStateSnapshot | Should -BeExactly $before
        }
        It 'keeps every stored entry when <Call> is refused the <Probe> of vault.yml' -ForEach @(
            foreach ($probe in 'existence', 'content') {
                foreach ($call in 'Test-VaultEntry', 'Get-Password', 'Get-LocalOSPassword', 'Set-Password', 'Remove-VaultEntry') { @{ Call = $call; Probe = $probe } }
            }
        ) {
            Set-VaultStateFile -Name 'vault.yml' -Text $script:TwoEntries
            Invoke-VaultDeniedProbe -Probe $Probe -Path $script:VaultFile
            $before = Get-VaultStateSnapshot
            $refused = $false
            try { $null = Invoke-VaultCall -Call $Call } catch { $refused = $true }
            $refused | Should -BeTrue
            [IO.File]::ReadAllText($script:VaultFile) | Should -BeExactly $script:TwoEntries
            Get-VaultStateSnapshot | Should -BeExactly $before
        }
        It 'does not start an empty vault over one whose existence probe fails' {
            Set-VaultStateFile -Name 'vault.yml' -Text $script:TwoEntries
            Invoke-VaultDeniedProbe -Probe 'existence' -Path $script:VaultFile
            $refused = $false
            try { Invoke-VaultCall -Call 'Initialize-VaultConnection' } catch { $refused = $true }
            $refused | Should -BeTrue
            [IO.File]::ReadAllText($script:VaultFile) | Should -BeExactly $script:TwoEntries
        }
        It 'names the vault file when vault.yml holds malformed YAML, and leaves it untouched' {
            $broken = "users:`n  fixture-a:`n    password: [unterminated`n"
            Set-VaultStateFile -Name 'vault.yml' -Text $broken
            $message = ''
            try { Invoke-VaultCall -Call 'Set-Password' } catch { $message = $_.Exception.Message }
            $message | Should -Match ([regex]::Escape($script:VaultFile))
            [IO.File]::ReadAllText($script:VaultFile) | Should -BeExactly $broken
        }
        It 'still reads an absent vault as empty and creates it on the first write' {
            Invoke-VaultCall -Call 'Test-VaultEntry' | Should -BeFalse
            $generated = Invoke-VaultCall -Call 'Get-Password'
            $generated | Should -Match '^[A-Za-z0-9].{9}$'
            Invoke-VaultCall -Call 'Set-Password'
            $vault = Get-Content -Raw -LiteralPath $script:VaultFile | ConvertFrom-Yaml
            $vault.users.'fixture-auto'.password | Should -BeExactly $generated
            $vault.users.'fixture-new'.password | Should -BeExactly 'fixture-new-secret'
            Get-StateTemporaryFile | Should -BeNullOrEmpty
        }
        It 'refuses a zero-byte vault until repair retains it in history' {
            Set-VaultStateFile -Name 'vault.yml' -Text ''
            { Invoke-VaultCall -Call 'Test-VaultEntry' } | Should -Throw '*config-corrupt*'
            { Invoke-VaultCall -Call 'Set-Password' } | Should -Throw '*config-corrupt*'
            [IO.File]::ReadAllText($script:VaultFile) | Should -BeExactly ''
            $repair = @(& $script:AuthModule { Repair-AuthenticationStateFile -Confirm:$false })
            $repair.Count | Should -Be 1
            $repair[0].Problem | Should -BeExactly 'empty'
            [IO.File]::ReadAllText($repair[0].BackupPath) | Should -BeExactly ''
            Invoke-VaultCall -Call 'Test-VaultEntry' | Should -BeFalse
            Invoke-VaultCall -Call 'Set-Password'
            (Get-Content -Raw -LiteralPath $script:VaultFile | ConvertFrom-Yaml).users.'fixture-new'.password | Should -BeExactly 'fixture-new-secret'
        }
        It 'reads, keeps and extends a vault whose checkout path holds wildcard characters' {
            $root = Join-Path $script:AuthRoot 'lab[1]'
            Initialize-AuthenticationFixtureAutomation -Root $root
            $provider = Join-Path $root 'framework/runner/extension/authentication'
            $null = [IO.Directory]::CreateDirectory($provider)
            Copy-Item -LiteralPath $script:AuthSource -Destination (Join-Path $provider 'AuthWildcardFixture.psm1')
            $vault = Get-AuthenticationFixtureStatePath -Root $root -Name 'vault.yml'
            [IO.File]::WriteAllText($vault, $script:TwoEntries)
            $module = Import-Module -Name (Join-Path $provider 'AuthWildcardFixture.psm1') -Force -PassThru -DisableNameChecking
            try {
                (& $module { Test-VaultEntry -VaultKey 'fixture-a' }) | Should -BeTrue
                & $module { Initialize-VaultConnection }
                & $module { Set-Password -Username 'fixture-new' -NewPassword 'fixture-new-secret' }
                $after = Get-Content -Raw -LiteralPath $vault | ConvertFrom-Yaml
                @($after.users.Keys | Sort-Object) -join ',' | Should -BeExactly 'fixture-a,fixture-b,fixture-new'
                Test-Path -LiteralPath (Get-AuthenticationFixtureStatePath -Root $root -Name 'events.log') | Should -BeTrue
            } finally {
                Remove-Module -ModuleInfo $module -Force
                Clear-AuthenticationFixtureSession -Root $root
            }
        }
        It 'Initialize-VaultConnection creates an absent vault once and leaves an existing one byte for byte' {
            Invoke-VaultCall -Call 'Initialize-VaultConnection'
            (Get-Content -Raw -LiteralPath $script:VaultFile | ConvertFrom-Yaml).users.Count | Should -Be 0
            Set-VaultStateFile -Name 'vault.yml' -Text $script:TwoEntries
            Invoke-VaultCall -Call 'Initialize-VaultConnection'
            [IO.File]::ReadAllText($script:VaultFile) | Should -BeExactly $script:TwoEntries
            $details = @(Get-Content -LiteralPath (Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name 'events.log') | ConvertFrom-Json | Where-Object event -EQ 'init' | ForEach-Object detail)
            $details | Should -Be @('created', 'reused')
            Get-StateTemporaryFile | Should -BeNullOrEmpty
        }
        It 'Get-StoredCredentialStatus keeps its own refusal for a vault it cannot read, and changes nothing' {
            Set-VaultStateFile -Name 'users.yml' -Text "users:`n  github-mirror-token:`n    vaultKey: operator-slot`n"
            $null = [IO.Directory]::CreateDirectory($script:VaultFile)
            $before = Get-VaultStateSnapshot
            { & $script:AuthModule { Get-StoredCredentialStatus -LogicalUser 'github-mirror-token' } } |
                Should -Throw -ExpectedMessage 'Host vault could not be read as valid YAML.'
            Get-VaultStateSnapshot | Should -BeExactly $before
        }
    }

    Context 'a state file is replaced in one step, or the write throws' {
        It 'Set-Password with a reader holding vault.yml either stores the entry or throws, and leaves no temporary copy' {
            Set-VaultStateFile -Name 'vault.yml' -Text $script:TwoEntries
            Set-VaultStateFile -Name 'users.yml' -Text 'users: {}'
            Mock Start-Sleep -ModuleName Yuruna.StateFile {}
            $reader = [IO.File]::Open($script:VaultFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            $message = $null
            try {
                try { Invoke-VaultCall -Call 'Set-Password' } catch { $message = $_.Exception.Message }
            } finally { $reader.Dispose() }
            $vault = Get-Content -Raw -LiteralPath $script:VaultFile | ConvertFrom-Yaml
            ($vault.users.Contains('fixture-new') -or $null -ne $message) | Should -BeTrue -Because 'a write that did not land must not return as if it had'
            @($vault.users.Keys | Where-Object { $_ -in 'fixture-a', 'fixture-b' }).Count | Should -Be 2
            Get-StateTemporaryFile | Should -BeNullOrEmpty
            if ($null -ne $message) {
                $message | Should -Match ([regex]::Escape($script:VaultFile))
                Should -Invoke Start-Sleep -ModuleName Yuruna.StateFile -Times 19 -Exactly
            }
        }
        It 'Set-Password stores the entry once a reader lets go of vault.yml during the retry' {
            Set-VaultStateFile -Name 'vault.yml' -Text $script:TwoEntries
            Set-VaultStateFile -Name 'users.yml' -Text 'users: {}'
            $reader = [IO.File]::Open($script:VaultFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            Mock Start-Sleep -ModuleName Yuruna.StateFile { $reader.Dispose() }
            try { Invoke-VaultCall -Call 'Set-Password' } finally { $reader.Dispose() }
            $vault = Get-Content -Raw -LiteralPath $script:VaultFile | ConvertFrom-Yaml
            @($vault.users.Keys | Sort-Object) -join ',' | Should -BeExactly 'fixture-a,fixture-b,fixture-new'
            $vault.users.'fixture-new'.password | Should -BeExactly 'fixture-new-secret'
            Get-StateTemporaryFile | Should -BeNullOrEmpty
        }
        It 'refuses a vault write whose temporary copy cannot be created, and records nothing as stored' {
            Set-VaultStateFile -Name 'vault.yml' -Text $script:TwoEntries
            Set-VaultStateFile -Name 'users.yml' -Text 'users: {}'
            Mock New-YurunaStateFileStream -ModuleName Yuruna.StateFile { throw [IO.IOException]::new('fixture could not create temporary file') }
            $refused = $false
            try { Invoke-VaultCall -Call 'Set-Password' } catch { $refused = $true }
            $refused | Should -BeTrue
            [IO.File]::ReadAllText($script:VaultFile) | Should -BeExactly $script:TwoEntries
            $events = Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name 'events.log'
            if (Test-Path -LiteralPath $events) { Get-Content -Raw -LiteralPath $events | Should -Not -Match '"event":"set"' }
        }
        It 'gives up on a vault path it cannot replace after a bounded retry, naming it and leaving no temporary copy' {
            $null = [IO.Directory]::CreateDirectory($script:VaultFile)
            Mock Start-Sleep -ModuleName Yuruna.StateFile {}
            $message = $null
            try {
                & $script:AuthModule {
                    $ErrorActionPreference = 'Continue'
                    Write-VaultUnlocked -Vault ([ordered]@{ users = [ordered]@{ 'fixture-new' = [ordered]@{ password = 'fixture-new-secret' } } })
                } 2>$null
            } catch { $message = $_.Exception.Message }
            $message | Should -Match ([regex]::Escape($script:VaultFile))
            @(Get-ChildItem -LiteralPath $script:VaultFile -Force).Count | Should -Be 0
            Get-StateTemporaryFile | Should -BeNullOrEmpty
        }
        It 'ignores another writer''s temporary file and publishes with a unique name' {
            Set-VaultStateFile -Name 'vault.yml' -Text $script:TwoEntries
            Set-VaultStateFile -Name 'users.yml' -Text 'users: {}'
            Set-VaultStateFile -Name 'vault.yml.111-fixture.tmp' -Text "users:`n  fixture-stale:`n    password: fixture-stale-secret`n"
            Invoke-VaultCall -Call 'Set-Password'
            $vault = Get-Content -Raw -LiteralPath $script:VaultFile | ConvertFrom-Yaml
            @($vault.users.Keys | Sort-Object) -join ',' | Should -BeExactly 'fixture-a,fixture-b,fixture-new'
            @(Get-StateTemporaryFile) -join ',' | Should -BeExactly 'vault.yml.111-fixture.tmp'
            [IO.File]::ReadAllText((Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name 'vault.yml.111-fixture.tmp')) | Should -Match 'fixture-stale-secret'
        }
        It '<Call> leaves a reader that already opened vault.yml with the whole previous vault' -ForEach @(
            @{ Call = 'Set-Password'; Expected = 'fixture-a,fixture-b,fixture-new' }
            @{ Call = 'Get-Password'; Expected = 'fixture-a,fixture-auto,fixture-b' }
            @{ Call = 'Remove-VaultEntry'; Expected = 'fixture-a' }
        ) {
            Set-VaultStateFile -Name 'vault.yml' -Text $script:TwoEntries
            Set-VaultStateFile -Name 'users.yml' -Text 'users: {}'
            $reader = [IO.File]::Open($script:VaultFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
            $script:SeenThroughReader = $null
            Mock Start-Sleep -ModuleName Yuruna.StateFile {
                if ($null -eq $script:SeenThroughReader) { $script:SeenThroughReader = Read-OpenHandle -Stream $reader; $reader.Dispose() }
            }
            try {
                $null = Invoke-VaultCall -Call $Call
                if ($null -eq $script:SeenThroughReader) { $script:SeenThroughReader = Read-OpenHandle -Stream $reader }
            } finally { $reader.Dispose() }
            $script:SeenThroughReader | Should -BeExactly $script:TwoEntries -Because 'a reader holds the previous vault or the new one, never a truncated file'
            $vault = Get-Content -Raw -LiteralPath $script:VaultFile | ConvertFrom-Yaml
            @($vault.users.Keys | Sort-Object) -join ',' | Should -BeExactly $Expected
            Get-StateTemporaryFile | Should -BeNullOrEmpty
        }
        It 'Set-Password keeps vault.yml in place while a scanner holds its new copy for <Access>' -ForEach @(
            @{ Access = 'Read' }, @{ Access = 'Write' }
        ) {
            # An open handle without delete sharing can prevent publication on
            # Windows. On platforms that permit the rename, the write lands.
            Set-VaultStateFile -Name 'vault.yml' -Text $script:TwoEntries
            Set-VaultStateFile -Name 'users.yml' -Text 'users: {}'
            Mock Start-Sleep -ModuleName Yuruna.StateFile {}
            $move = & (Get-Module -All Yuruna.StateFile | Where-Object Path -eq (Join-Path $script:AuthRoot 'framework/automation/Yuruna.StateFile.psm1')) {
                Get-Command Move-YurunaStateFile
            }
            $scannerAccess = [IO.FileAccess]$Access
            Mock Move-YurunaStateFile -ModuleName Yuruna.StateFile {
                $scanner = [IO.File]::Open($Source, [IO.FileMode]::Open, $scannerAccess, [IO.FileShare]::ReadWrite)
                try { & $move -Source $Source -Destination $Destination -Retry:$Retry } finally { $scanner.Dispose() }
            }
            $message = $null
            try { $null = Invoke-VaultCall -Call 'Set-Password' } catch { $message = $_.Exception.Message }
            [IO.File]::Exists($script:VaultFile) | Should -BeTrue -Because 'the previous vault stays until the new one replaces it'
            $vault = Get-Content -Raw -LiteralPath $script:VaultFile | ConvertFrom-Yaml
            @($vault.users.Keys | Where-Object { $_ -in 'fixture-a', 'fixture-b' }).Count | Should -Be 2
            if ($vault.users.Contains('fixture-new')) { $message | Should -BeNullOrEmpty }
            else { $message | Should -Match ([regex]::Escape($script:VaultFile)) -Because 'a write that did not land must not return as if it had' }
        }
        It '<Call> replaces a <File> marked read-only, as a POSIX rename does, and leaves no temporary copy' -ForEach @(
            @{ Call = 'Set-Password'; File = 'vault.yml' }
            @{ Call = 'Set-UserVaultKey'; File = 'users.yml' }
        ) {
            # A restore, or an operator protecting the plaintext, can leave the
            # attribute set; a Windows rename refuses such a target however long
            # it retries.
            Set-VaultStateFile -Name 'vault.yml' -Text $script:TwoEntries
            Set-VaultStateFile -Name 'users.yml' -Text $script:OperatorUsers
            Mock Start-Sleep -ModuleName Yuruna.StateFile {}
            $target = Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name $File
            [IO.File]::SetAttributes($target, [IO.FileAttributes]::ReadOnly)
            $null = Invoke-VaultCall -Call $Call
            if ($Call -eq 'Set-Password') {
                $vault = Get-Content -Raw -LiteralPath $script:VaultFile | ConvertFrom-Yaml
                @($vault.users.Keys | Sort-Object) -join ',' | Should -BeExactly 'fixture-a,fixture-b,fixture-new'
            } else {
                $users = (Get-Content -Raw -LiteralPath $script:UsersFile | ConvertFrom-Yaml).users
                $users.'yuruna-stash'.vaultKey | Should -BeExactly 'smb.yuruna-stash'
                $users.'yuruna-pool'.vaultKey | Should -BeExactly 'smb.yuruna-pool'
            }
            [IO.File]::GetAttributes($target).HasFlag([IO.FileAttributes]::ReadOnly) | Should -BeFalse -Because 'the file that replaces it does not carry the attribute'
            Get-StateTemporaryFile | Should -BeNullOrEmpty
        }
        It '<Call> leaves a reader that already opened users.yml with the whole previous mapping' -ForEach @(
            @{ Call = 'Set-UserVaultKey' }, @{ Call = 'Remove-UserEntry' }
        ) {
            Set-VaultStateFile -Name 'users.yml' -Text $script:OperatorUsers
            $null = & $script:AuthModule { Read-UsersConfig }
            $previous = [IO.File]::ReadAllText($script:UsersFile)
            $reader = [IO.File]::Open($script:UsersFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
            $script:SeenThroughReader = $null
            Mock Start-Sleep -ModuleName Yuruna.StateFile {
                if ($null -eq $script:SeenThroughReader) { $script:SeenThroughReader = Read-OpenHandle -Stream $reader; $reader.Dispose() }
            }
            try {
                $changed = Invoke-VaultCall -Call $Call
                if ($null -eq $script:SeenThroughReader) { $script:SeenThroughReader = Read-OpenHandle -Stream $reader }
            } finally { $reader.Dispose() }
            $changed | Should -BeTrue
            $script:SeenThroughReader | Should -BeExactly $previous -Because 'an in-place rewrite truncates the file a reader already holds'
            $users = (Get-Content -Raw -LiteralPath $script:UsersFile | ConvertFrom-Yaml).users
            $users.'internal-auth-key'.vaultKey | Should -BeExactly 'internal-auth-key'
            if ($Call -eq 'Set-UserVaultKey') {
                $users.'yuruna-stash'.vaultKey | Should -BeExactly 'smb.yuruna-stash'
                $users.'yuruna-pool'.vaultKey | Should -BeExactly 'smb.yuruna-pool'
            } else { $users.Contains('yuruna-pool') | Should -BeFalse }
            Get-StateTemporaryFile | Should -BeNullOrEmpty
        }
        It '<Call> replaces users.yml only while it holds the vault lock' -ForEach @(
            @{ Call = 'Set-UserVaultKey' }, @{ Call = 'Remove-UserEntry' }
        ) {
            # Repair-AuthenticationStateFile holds the same lock while it decides
            # whether users.yml is damaged.
            Set-VaultStateFile -Name 'users.yml' -Text $script:OperatorUsers
            $null = & $script:AuthModule { Read-UsersConfig }
            $previous = [IO.File]::ReadAllText($script:UsersFile)
            $usersFile = $script:UsersFile
            $script:UsersAtLock = [System.Collections.Generic.List[string]]::new()
            Mock Use-YurunaConfigLock -ModuleName AuthStateFixture {
                $script:UsersAtLock.Add([IO.File]::ReadAllText($usersFile))
                & $Action
                $script:UsersAtLock.Add([IO.File]::ReadAllText($usersFile))
            }
            Invoke-VaultCall -Call $Call | Should -BeTrue
            Should -Invoke Use-YurunaConfigLock -ModuleName AuthStateFixture -Times 1 -Exactly
            $script:UsersAtLock[0] | Should -BeExactly $previous -Because 'nothing replaces the mapping before the lock is held'
            $script:UsersAtLock[1] | Should -Not -BeExactly $previous
            $script:UsersAtLock[1] | Should -BeExactly ([IO.File]::ReadAllText($script:UsersFile)) -Because 'the new mapping lands while the lock is held'
        }
        It '<Call> -WhatIf takes no vault lock and changes nothing' -ForEach @(
            @{ Call = 'Set-UserVaultKey' }, @{ Call = 'Remove-UserEntry' }
        ) {
            Set-VaultStateFile -Name 'users.yml' -Text $script:OperatorUsers
            $null = & $script:AuthModule { Read-UsersConfig }
            $before = Get-VaultStateSnapshot
            Mock Use-YurunaConfigLock -ModuleName AuthStateFixture { & $Action }
            $changed = & $script:AuthModule {
                param($Call)
                switch ($Call) {
                    'Set-UserVaultKey' { Set-UserVaultKey -LogicalUser 'yuruna-stash' -VaultKey 'smb.yuruna-stash' -WhatIf }
                    'Remove-UserEntry' { Remove-UserEntry -LogicalUser 'yuruna-pool' -WhatIf }
                }
            } $Call
            $changed | Should -BeFalse
            Should -Invoke Use-YurunaConfigLock -ModuleName AuthStateFixture -Times 0 -Exactly -Because 'a confirmation prompt must never wait while the vault mutex is held'
            Get-VaultStateSnapshot | Should -BeExactly $before
        }
        It 'Set-UserVaultKey refuses a users.yml it cannot read instead of replacing it with one entry' {
            Set-VaultStateFile -Name 'users.yml' -Text $script:OperatorUsers
            Invoke-VaultDeniedProbe -Probe 'content' -Path $script:UsersFile
            $refused = $false
            try { Invoke-VaultCall -Call 'Set-UserVaultKey' } catch { $refused = $true }
            $refused | Should -BeTrue
            [IO.File]::ReadAllText($script:UsersFile) | Should -BeExactly $script:OperatorUsers
        }
        It 'Remove-UserEntry leaves a users.yml it cannot read untouched and reports no change' {
            Set-VaultStateFile -Name 'users.yml' -Text $script:OperatorUsers
            Invoke-VaultDeniedProbe -Probe 'content' -Path $script:UsersFile
            $before = Get-VaultStateSnapshot
            Invoke-VaultCall -Call 'Remove-UserEntry' | Should -BeFalse
            Get-VaultStateSnapshot | Should -BeExactly $before
        }
        It 'Set-UserVaultKey changes only the vaultKey it sets and keeps every other value the operator set' {
            Set-VaultStateFile -Name 'users.yml' -Text ("strict: true`nusers:`n  yuuser24:`n    localOSUser: operator-local`n    corporate:`n" +
                "      domain: FIXTURE`n      sam: operator-sam`n      upn: operator@fixture.test`n    vaultKey: operator-slot`n" +
                "    localOSPasswordRef: operator-ref`n  internal-auth-key:`n    vaultKey: internal-auth-key`n")
            (& $script:AuthModule { Set-UserVaultKey -LogicalUser 'yuuser24' -VaultKey 'operator-slot-2' -Confirm:$false }) | Should -BeTrue
            $after = Get-Content -Raw -LiteralPath $script:UsersFile | ConvertFrom-Yaml
            $after.strict | Should -BeTrue
            $entry = $after.users.yuuser24
            $entry.vaultKey | Should -BeExactly 'operator-slot-2'
            $entry.localOSUser | Should -BeExactly 'operator-local'
            $entry.localOSPasswordRef | Should -BeExactly 'operator-ref'
            "$($entry.corporate.domain)|$($entry.corporate.sam)|$($entry.corporate.upn)" | Should -BeExactly 'FIXTURE|operator-sam|operator@fixture.test'
            $after.users.'internal-auth-key'.vaultKey | Should -BeExactly 'internal-auth-key'
            Get-StateTemporaryFile | Should -BeNullOrEmpty
        }
        It 'Set-UserVaultKey still bootstraps an absent users.yml from the template and leaves no temporary copy' {
            Invoke-VaultCall -Call 'Set-UserVaultKey' | Should -BeTrue
            $users = (Get-Content -Raw -LiteralPath $script:UsersFile | ConvertFrom-Yaml).users
            $users.'yuruna-stash'.vaultKey | Should -BeExactly 'smb.yuruna-stash'
            $users.Contains('internal-auth-key') | Should -BeTrue
            Get-StateTemporaryFile | Should -BeNullOrEmpty
        }
        It 'stores a non-ASCII secret as UTF-8 without a byte order mark and reads it back' {
            Set-VaultStateFile -Name 'users.yml' -Text $script:OperatorUsers
            $secret = 'fixture-s' + [char]0x00E9 + 'nha-' + [char]0x5BC6 + [char]0x7801
            & $script:AuthModule { param($Secret) Set-Password -Username 'fixture-new' -NewPassword $Secret } $secret
            Invoke-VaultCall -Call 'Set-UserVaultKey' | Should -BeTrue
            foreach ($file in $script:VaultFile, $script:UsersFile) {
                [BitConverter]::ToString([IO.File]::ReadAllBytes($file), 0, 3) | Should -Not -Be 'EF-BB-BF' -Because "$([IO.Path]::GetFileName($file)) is written as UTF-8 with no byte order mark"
            }
            [Text.UTF8Encoding]::new($false, $true).GetString([IO.File]::ReadAllBytes($script:VaultFile)).Contains($secret) | Should -BeTrue
            (& $script:AuthModule { Get-Password -Username 'fixture-new' }) | Should -BeExactly $secret
        }
    }

    Context 'a caller session with no try/catch around a refused call' {
        BeforeAll {
            function Set-RefusedCallState {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                    Justification = 'Writes only disposable authentication fixtures under a test temp folder.')]
                [CmdletBinding()]
                param([Parameter(Mandatory)][string]$State)
                switch ($State) {
                    'vault-directory' {
                        Set-VaultStateFile -Name 'users.yml' -Text 'users: {}'
                        $null = [IO.Directory]::CreateDirectory($script:VaultFile)
                    }
                    'vault-malformed' {
                        Set-VaultStateFile -Name 'users.yml' -Text 'users: {}'
                        Set-VaultStateFile -Name 'vault.yml' -Text "users:`n  fixture-a:`n    password: [unterminated`n"
                    }
                    'temporary-directory' {
                        Set-VaultStateFile -Name 'users.yml' -Text 'users: {}'
                        Set-VaultStateFile -Name 'vault.yml' -Text $script:TwoEntries
                    }
                    'users-directory' { $null = [IO.Directory]::CreateDirectory($script:UsersFile) }
                    'users-malformed' { Set-VaultStateFile -Name 'users.yml' -Text "strict: true`nusers:`n  yuruna-pool:`n    vaultKey: [unterminated`n" }
                    'users-temporary-directory' {
                        # Every template entry is already present, so the template
                        # merge that runs before the write leaves the file as it is.
                        Set-VaultStateFile -Name 'users.yml' -Text ([IO.File]::ReadAllText($script:AuthTemplate) + "  yuruna-pool:`n    vaultKey: smb.yuruna-pool`n")
                    }
                }
            }
        }

        It 'stops the caller of <Call> under Continue when <Case>, names the file and changes nothing' -ForEach @(
            @{ Call = 'Test-VaultEntry'; Case = 'a directory stands in place of vault.yml'; State = 'vault-directory'; File = 'vault.yml' }
            @{ Call = 'Get-Password'; Case = 'a directory stands in place of vault.yml'; State = 'vault-directory'; File = 'vault.yml' }
            @{ Call = 'Set-Password'; Case = 'a directory stands in place of vault.yml'; State = 'vault-directory'; File = 'vault.yml' }
            @{ Call = 'Remove-VaultEntry'; Case = 'a directory stands in place of vault.yml'; State = 'vault-directory'; File = 'vault.yml' }
            @{ Call = 'Set-Password'; Case = 'vault.yml holds malformed YAML'; State = 'vault-malformed'; File = 'vault.yml' }
            @{ Call = 'Set-Password'; Case = 'its temporary copy cannot be created'; State = 'temporary-directory'; File = 'vault.yml' }
            @{ Call = 'Set-UserVaultKey'; Case = 'a directory stands in place of users.yml'; State = 'users-directory'; File = 'users.yml' }
            @{ Call = 'Set-UserVaultKey'; Case = 'users.yml holds malformed YAML'; State = 'users-malformed'; File = 'users.yml' }
        ) {
            Set-RefusedCallState -State $State
            $before = Get-VaultStateSnapshot
            $caller = Invoke-VaultCallAsCaller -Call $Call -RefuseTemporaryFile:($State -eq 'temporary-directory')
            $caller.Continued | Should -BeFalse -Because 'a refused call must not let its caller go on as if it had succeeded'
            $caller.Threw | Should -Match ([regex]::Escape((Get-AuthenticationFixtureStatePath -Root $script:AuthRoot -Name $File)))
            Get-VaultStateSnapshot | Should -BeExactly $before
        }
        It 'leaves <File> as it was and reports no change when <Call> cannot <Step> it and the session preference is <Preference>' -ForEach @(
            @{ Call = 'Set-Password'; State = 'vault-malformed'; File = 'vault.yml'; Step = 'read'; Preference = 'SilentlyContinue' }
            @{ Call = 'Set-Password'; State = 'vault-malformed'; File = 'vault.yml'; Step = 'read'; Preference = 'Ignore' }
            @{ Call = 'Set-UserVaultKey'; State = 'users-malformed'; File = 'users.yml'; Step = 'read'; Preference = 'SilentlyContinue' }
            @{ Call = 'Set-UserVaultKey'; State = 'users-malformed'; File = 'users.yml'; Step = 'read'; Preference = 'Ignore' }
            @{ Call = 'Set-UserVaultKey'; State = 'users-temporary-directory'; File = 'users.yml'; Step = 'replace'; Preference = 'SilentlyContinue' }
            @{ Call = 'Set-UserVaultKey'; State = 'users-temporary-directory'; File = 'users.yml'; Step = 'replace'; Preference = 'Ignore' }
            @{ Call = 'Remove-UserEntry'; State = 'users-temporary-directory'; File = 'users.yml'; Step = 'replace'; Preference = 'SilentlyContinue' }
            @{ Call = 'Remove-UserEntry'; State = 'users-temporary-directory'; File = 'users.yml'; Step = 'replace'; Preference = 'Ignore' }
        ) {
            # These preferences discard a throw that no try/catch above it
            # catches, so the caller goes on. A refused read must still not let
            # the write replace the file, so each file read here is one a write
            # could replace; a refused write must not be recorded in events.log
            # or returned as a change.
            Set-RefusedCallState -State $State
            $before = Get-VaultStateSnapshot
            $caller = Invoke-VaultCallAsCaller -Call $Call -Preference $Preference -RefuseTemporaryFile:($State -eq 'users-temporary-directory')
            $caller.Continued | Should -BeTrue -Because 'the preference discards the throw, so the caller goes on'
            Get-VaultStateSnapshot | Should -BeExactly $before -Because "a refused $Step must leave $File and events.log as they were"
            $caller.Returned | Should -Not -Contain $true -Because "a $File that did not change must not be reported as changed"
        }
    }
}


Describe 'Resolve-ExtensionAreaDir' {
    It 'resolves an area to its directory' {
        Assert-Equal -Expected (Join-Path $extRoot 'yzsolo') -Actual (Resolve-ExtensionAreaDir -Area 'yzsolo')
    }
    It 'throws for an area that is not on disk, naming the path it looked at' {
        # No alias map: the area name IS the directory basename, so a typo has
        # to surface here rather than resolve to something else.
        $msg = $null
        try { $null = Resolve-ExtensionAreaDir -Area 'yzsolo-typo' } catch { $msg = $_.Exception.Message }
        Assert-True ($msg -match 'Extension area directory not found') "expected a not-found throw, got [$msg]"
        Assert-True ($msg -match 'yzsolo-typo') 'the message must name the directory it tried'
    }
}

Describe 'Read-ExtensionConfig' {
    It 'reads the active list for an area' {
        $cfg = Read-ExtensionConfig -Area 'yzmulti'
        Assert-Equal -Expected 'yzmulti1,yzmulti2' -Actual (@($cfg.active) -join ',')
    }
    It 'throws when the area directory has no config file' {
        # A half-staged contribution (bare directory) must be a hard error when
        # asked for by name, even though discovery ignores it.
        $msg = $null
        try { $null = Read-ExtensionConfig -Area 'yzbare' } catch { $msg = $_.Exception.Message }
        Assert-True ($msg -match 'yzbare\.config\.yml missing') "expected a missing-config throw, got [$msg]"
    }
    It 'throws when the config declares no active entries' {
        $msg = $null
        try { $null = Read-ExtensionConfig -Area 'yzempty' } catch { $msg = $_.Exception.Message }
        Assert-True ($msg -match "has no 'active' entries") "expected an empty-active throw, got [$msg]"
    }
    It 'serves independent copies from the same cached revision' {
        $a = Read-ExtensionConfig -Area 'yzsolo'
        $a.active = @('changed in memory')
        Mock -ModuleName Yuruna.Configuration ConvertFrom-Yaml { throw 'Cached configuration was parsed again' }
        $b = Read-ExtensionConfig -Area 'yzsolo'
        Assert-Equal -Expected 'yzsolo1' -Actual (@($b.active) -join ',')
        Should -Invoke -ModuleName Yuruna.Configuration ConvertFrom-Yaml -Times 0 -Exactly
    }
    It 'uses active overrides and refreshes framework settings from the template' {
        $area = 'yzcache'
        $null = New-ExtensionArea -Root $extRoot -Area $area -ActiveName @('first') -ModuleName @()
        $template = Join-Path $fixtureRoot "config/template/$area.config.yml.template"
        $file = Join-Path $fixtureRoot "config/current/$area.config.yml"
        [IO.File]::WriteAllText($template, "active: [first]`nservice: {healthPort: 8101}")
        $defaults = Read-ExtensionConfig -Area $area
        @($defaults.active) -join ',' | Should -BeExactly 'first'
        $defaults.service.healthPort | Should -Be 8101
        [IO.File]::Exists($file) | Should -BeFalse

        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $file))
        [IO.File]::WriteAllText($file, 'active: [second, third]')
        $mtime = [IO.File]::GetLastWriteTimeUtc($template)
        [IO.File]::WriteAllText($template, "active: [first]`nservice: {healthPort: 8102}")
        [IO.File]::SetLastWriteTimeUtc($template, $mtime)

        $resolved = Read-ExtensionConfig -Area $area
        @($resolved.active) -join ',' | Should -BeExactly 'second,third'
        $resolved.service.healthPort | Should -Be 8102
        [IO.File]::ReadAllText($file) | Should -BeExactly 'active: [second, third]'
    }
}

Describe 'Get-ActiveExtensionName' {
    It 'returns the names in the order the config lists them' {
        Assert-Equal -Expected 'yzmulti1,yzmulti2' -Actual (@(Get-ActiveExtensionName -Area 'yzmulti') -join ',')
    }
    It 'unrolls a single-entry list to a bare string, which is why callers must wrap in @()' {
        # Documented trap: without the @() wrap, $names[0] on a single-entry
        # config is the first CHARACTER of the name, not the name.
        $raw = Get-ActiveExtensionName -Area 'yzsolo'
        Assert-True ($raw -is [string]) 'the pipeline unrolls the single-element array to a scalar'
        Assert-Equal -Expected 'y' -Actual ([string]$raw[0]) -Because 'indexing the unwrapped scalar yields a character'
        Assert-Equal -Expected 'yzsolo1' -Actual (@($raw)[0]) -Because 'the @() wrap is what makes [0] the name'
    }
}

Describe 'Get-ExtensionAreaName' {
    It 'lists only areas with a matching manifest template, sorted' {
        Set-Content -LiteralPath (Join-Path $extRoot 'yzbare/yzbare.config.yml') -Value 'active: [legacy]'
        $areas = @(Get-ExtensionAreaName)
        foreach ($expected in @('yzblank', 'yzempty', 'yzghost', 'yzmulti', 'yznocon', 'yzpartial', 'yzsolo')) {
            Assert-True ($areas -contains $expected) "discovery missed the '$expected' area"
        }
        Assert-True ($areas -notcontains 'yzbare') 'a legacy manifest does not register an area'
        Assert-Equal -Expected ((@($areas) | Sort-Object) -join ',') -Actual ($areas -join ',') -Because 'areas come back sorted'
    }
    It 'returns an empty list when the extension root does not exist' {
        $saved = Get-ExtensionDirInUse
        try {
            Use-ExtensionDir -Path (Join-Path $extRoot 'no-such-root')
            Assert-Equal -Expected 0 -Actual @(Get-ExtensionAreaName).Count -Because 'a missing root is empty, not an error'
        } finally { Use-ExtensionDir -Path $saved }
    }
    It 'discovers the areas that actually ship in framework/runner/extension/' {
        # Read-only against the real tree: no module is imported.
        $saved = Get-ExtensionDirInUse
        try {
            Use-ExtensionDir -Path $realExtensionDir
            $areas = @(Get-ExtensionAreaName)
            foreach ($shipped in @('authentication', 'notification')) {
                Assert-True ($areas -contains $shipped) "the shipped '$shipped' area must be discoverable"
            }
            Assert-True ($areas.Count -ge 2) 'the real tree must not come back empty'
        } finally { Use-ExtensionDir -Path $saved }
    }
}

Describe 'Assert-ExtensionContractCoverage' {
    It 'passes when the module exports every verb the contract requires' {
        $w = @()
        $ok = Assert-ExtensionContractCoverage -Area 'yzsolo' -ExtensionName 'yzsolo1' `
            -ExportedFunction @('Get-yzsolo1Thing') -WarningVariable w -WarningAction SilentlyContinue
        Assert-Equal -Expected $true -Actual $ok
        Assert-Equal -Expected 0 -Actual @($w).Count -Because 'full coverage is silent'
    }
    It 'matches verb names case-insensitively' {
        $ok = Assert-ExtensionContractCoverage -Area 'yzsolo' -ExtensionName 'yzsolo1' `
            -ExportedFunction @('get-YZSOLO1thing') -WarningAction SilentlyContinue
        Assert-Equal -Expected $true -Actual $ok -Because 'PowerShell command names are case-insensitive'
    }
    It 'warns once, naming every missing verb, and returns false' {
        # Policy is warn-and-continue: a stale extension must surface before the
        # first cycle step references it, without blocking unrelated cycles.
        $w = @()
        $ok = Assert-ExtensionContractCoverage -Area 'yzpartial' -ExtensionName 'yzpart1' `
            -ExportedFunction @('Get-yzpart1Thing') -WarningVariable w -WarningAction SilentlyContinue
        Assert-Equal -Expected $false -Actual $ok
        Assert-Equal -Expected 1 -Actual @($w).Count -Because 'the operator sees the full delta in one line'
        Assert-True (@($w) -match 'Set-yzpart1Thing') 'the warning must name the missing verb'
        Assert-True (@($w) -match 'yzpartial')        'the warning must name the area'
        Assert-True (@($w) -match 'yzpart1')          'the warning must name the extension'
    }
    It 'reports every verb missing when the module exports nothing at all' {
        $w = @()
        $ok = Assert-ExtensionContractCoverage -Area 'yzpartial' -ExtensionName 'yzpart1' `
            -ExportedFunction @() -WarningVariable w -WarningAction SilentlyContinue
        Assert-Equal -Expected $false -Actual $ok
        Assert-True (@($w) -match 'missing 2 contract verb') "expected both verbs reported, got [$($w -join '')]"
    }
    It 'has nothing to enforce when the area declares no contract' {
        $ok = Assert-ExtensionContractCoverage -Area 'yznocon' -ExtensionName 'yznocon1' -ExportedFunction @() -WarningAction SilentlyContinue
        Assert-Equal -Expected $true -Actual $ok -Because 'no contract file means no contract'
    }
    It 'has nothing to enforce when the contract lists no required verbs' {
        $ok = Assert-ExtensionContractCoverage -Area 'yzblank' -ExtensionName 'yzblank1' -ExportedFunction @() -WarningAction SilentlyContinue
        Assert-Equal -Expected $true -Actual $ok
    }
}

Describe 'Import-Extension' {
    It 'imports the active module globally and returns its name' {
        $names = @(Import-Extension -Area 'yzsolo' -RequireSingle -WarningAction SilentlyContinue)
        Assert-Equal -Expected 'yzsolo1' -Actual ($names -join ',')
        $cmd = Get-Command Get-yzsolo1Thing -ErrorAction SilentlyContinue
        Assert-True ($null -ne $cmd) 'the extension is imported -Global, so its verbs are callable by the cycle step'
        Assert-Equal -Expected 'yzsolo1:x' -Actual (Get-yzsolo1Thing -Value 'x')
    }
    It 'imports every active module of a multi-extension area' {
        $names = @(Import-Extension -Area 'yzmulti' -WarningAction SilentlyContinue)
        Assert-Equal -Expected 'yzmulti1,yzmulti2' -Actual ($names -join ',')
        Assert-True ($null -ne (Get-Command Get-yzmulti1Thing -ErrorAction SilentlyContinue)) 'first module loaded'
        Assert-True ($null -ne (Get-Command Get-yzmulti2Thing -ErrorAction SilentlyContinue)) 'second module loaded'
    }
    It 'does not re-import a module already loaded from the same path' {
        # -Force on Import-Module evicts any module sharing the basename, so
        # re-importing one area's default.psm1 would drop another area's exports
        # from the global table. The path-equality guard is what prevents that.
        $null = Import-Extension -Area 'yzsolo' -WarningAction SilentlyContinue
        $mod = Get-Module -Name 'yzsolo1'
        Assert-True ($null -ne $mod) 'precondition: the module is loaded'
        & $mod { $script:ReimportCanary = 'survived' }

        $null = Import-Extension -Area 'yzsolo' -WarningAction SilentlyContinue

        $canary = & (Get-Module -Name 'yzsolo1') { $script:ReimportCanary }
        Assert-Equal -Expected 'survived' -Actual $canary -Because 'a second Import-Extension must not reload the module'
    }
    It 'warns but still loads when the extension misses a contract verb' {
        $w = @()
        $names = @(Import-Extension -Area 'yzpartial' -WarningVariable w -WarningAction SilentlyContinue)
        Assert-Equal -Expected 'yzpart1' -Actual ($names -join ',') -Because 'a partial extension still loads: warn, do not block'
        Assert-True (@($w) -match 'missing 1 contract verb') "expected a coverage warning, got [$($w -join '')]"
        Assert-True ($null -ne (Get-Command Get-yzpart1Thing -ErrorAction SilentlyContinue)) 'the verbs it does export are usable'
    }
    It 'refuses a multi-extension area under -RequireSingle' {
        # authentication is a one-provider area: two active extensions would mean
        # two answers to "what is the password", so this must not be papered over.
        $msg = $null
        try { $null = Import-Extension -Area 'yzmulti' -RequireSingle -WarningAction SilentlyContinue } catch { $msg = $_.Exception.Message }
        Assert-True ($msg -match 'requires exactly one active extension') "expected a RequireSingle throw, got [$msg]"
        Assert-True ($msg -match 'lists 2') 'the message must say how many it found'
    }
    It 'throws when the config names an extension with no module on disk' {
        $msg = $null
        try { $null = Import-Extension -Area 'yzghost' -WarningAction SilentlyContinue } catch { $msg = $_.Exception.Message }
        Assert-True ($msg -match 'Extension module not found') "expected a missing-module throw, got [$msg]"
        Assert-True ($msg -match 'yzghost1\.psm1') 'the message must name the .psm1 it looked for'
    }
}

Describe 'Resolve-ExtensionMethod' {
    BeforeAll { $null = Import-Extension -Area 'yzsolo' -WarningAction SilentlyContinue }

    It 'translates a CamelCase sequence method name to the exported Verb-Noun command' {
        # Sequence YAML writes ${ext:area.GetPassword(...)}; the module exports
        # Get-Password. The hyphen goes between the leading verb and the rest.
        $cmd = Resolve-ExtensionMethod -Area 'yzsolo' -ExtensionName 'yzsolo1' -Method 'GetYzsolo1Thing'
        Assert-Equal -Expected 'Get-yzsolo1Thing' -Actual $cmd.Name
        Assert-Equal -Expected 'yzsolo1:hello' -Actual (& $cmd -Value 'hello') -Because 'the resolved command must be invokable'
    }
    It 'accepts a name that is already in Verb-Noun form' {
        $cmd = Resolve-ExtensionMethod -Area 'yzsolo' -ExtensionName 'yzsolo1' -Method 'Get-yzsolo1Thing'
        Assert-Equal -Expected 'Get-yzsolo1Thing' -Actual $cmd.Name
    }
    It 'throws when neither the literal nor the hyphenated form is exported' {
        $msg = $null
        try { $null = Resolve-ExtensionMethod -Area 'yzsolo' -ExtensionName 'yzsolo1' -Method 'GetNothing' } catch { $msg = $_.Exception.Message }
        Assert-True ($msg -match "does not export 'GetNothing'") "expected an unknown-method throw, got [$msg]"
        Assert-True ($msg -match "also tried 'Get-Nothing'") 'the message must show the hyphenated form it tried'
    }
    It 'throws when the area module has not been imported' {
        $msg = $null
        try { $null = Resolve-ExtensionMethod -Area 'yzmulti' -ExtensionName 'never-loaded' -Method 'GetThing' } catch { $msg = $_.Exception.Message }
        Assert-True ($msg -match 'Extension module not loaded') "expected a not-loaded throw, got [$msg]"
    }
    It 'finds the module by path, so two areas may ship the same module basename' {
        # Both areas' modules would register under the same PowerShell module
        # name; a -Module name filter would hand back the wrong one's exports.
        $shared = 'yzdup'
        $null = New-ExtensionArea -Root $extRoot -Area 'yzdupa' -ActiveName @($shared) -ModuleName @($shared)
        $null = New-ExtensionArea -Root $extRoot -Area 'yzdupb' -ActiveName @($shared) -ModuleName @($shared)
        try {
            $null = Import-Extension -Area 'yzdupa' -WarningAction SilentlyContinue
            $cmd = Resolve-ExtensionMethod -Area 'yzdupa' -ExtensionName $shared -Method 'GetYzdupThing'
            $expectedPath = [System.IO.Path]::GetFullPath((Join-Path (Join-Path $extRoot 'yzdupa') "$shared.psm1"))
            Assert-Equal -Expected $expectedPath -Actual ([System.IO.Path]::GetFullPath($cmd.Module.Path)) `
                -Because 'the command must come from the area that was asked for'

            # The other area ships the same basename but was never imported: the
            # lookup must miss instead of silently answering with area A's module.
            $msg = $null
            try { $null = Resolve-ExtensionMethod -Area 'yzdupb' -ExtensionName $shared -Method 'GetYzdupThing' } catch { $msg = $_.Exception.Message }
            Assert-True ($msg -match 'Extension module not loaded') "a same-named module from another area must not satisfy the lookup: [$msg]"
        } finally {
            Remove-Module -Name $shared -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'Import-ConfiguredExtension' {
    It 'loads every healthy area and reports the broken ones without aborting' {
        # Single-call bootstrap: one broken area must not take the cycle down,
        # and the caller must be able to see which ones failed.
        $rows = @(Import-ConfiguredExtension -WarningAction SilentlyContinue)
        Assert-Equal -Expected @(Get-ExtensionAreaName).Count -Actual $rows.Count -Because 'one row per discovered area'

        $byArea = @{}
        foreach ($r in $rows) { $byArea[$r.Area] = $r }

        Assert-Equal -Expected 'yzsolo1' -Actual (@($byArea['yzsolo'].Loaded) -join ',')
        Assert-Equal -Expected $null     -Actual $byArea['yzsolo'].Error -Because 'a healthy area reports no error'
        Assert-Equal -Expected 'yzmulti1,yzmulti2' -Actual (@($byArea['yzmulti'].Loaded) -join ',')

        Assert-True ($byArea['yzempty'].Error -match "has no 'active' entries") 'the empty-active area is reported, not thrown'
        Assert-Equal -Expected 0 -Actual @($byArea['yzempty'].Loaded).Count
        Assert-True ($byArea['yzghost'].Error -match 'Extension module not found') 'the missing-module area is reported'
        Assert-True ($null -ne (Get-Command Get-yzsolo1Thing -ErrorAction SilentlyContinue)) `
            'the healthy areas still loaded despite the broken ones'
    }
    It 'warns for each area it could not load' {
        $w = @()
        $null = Import-ConfiguredExtension -WarningVariable w -WarningAction SilentlyContinue
        Assert-True (@($w) -match "area 'yzempty' failed to load") 'a failed area is surfaced to the operator'
        Assert-True (@($w) -match "area 'yzghost' failed to load") 'every failed area gets its own warning'
    }
}

Describe 'loaded-module lookup by file path' {
    # Import-Extension and Resolve-ExtensionMethod both ask the module table one
    # question: is the module from THIS file loaded? Where a test below replaces
    # the table with stand-in rows, it is because the rule cannot be staged with
    # real files on every platform: a path that differs only by letter case names
    # a second file on a case-sensitive file system, and no real module loads
    # with an empty path.
    BeforeAll {
        $script:LookupAreaFile = [System.IO.Path]::GetFullPath((Join-Path (Join-Path $extRoot 'yzsolo') 'yzsolo1.psm1'))
    }
    BeforeEach {
        $script:LookupTable  = @()
        $script:LookupImport = [System.Collections.Generic.List[object]]::new()
    }

    It 'answers each area from its own module when two loaded modules share a basename' {
        # Every shipped area names its module default.psm1, so in a real cycle
        # several modules called 'default' are loaded at once.
        $shared = 'yztwin'
        $null = New-ExtensionArea -Root $extRoot -Area 'yztwina' -ActiveName @($shared) -ModuleName @($shared)
        $null = New-ExtensionArea -Root $extRoot -Area 'yztwinb' -ActiveName @($shared) -ModuleName @($shared)
        try {
            $null = Import-Extension -Area 'yztwina' -WarningAction SilentlyContinue
            $null = Import-Extension -Area 'yztwinb' -WarningAction SilentlyContinue
            Assert-Equal -Expected 2 -Actual @(Get-Module -Name $shared).Count -Because 'precondition: both are loaded under one module name'
            foreach ($area in @('yztwina', 'yztwinb')) {
                $expectedPath = [System.IO.Path]::GetFullPath((Join-Path (Join-Path $extRoot $area) "$shared.psm1"))
                $cmd = Resolve-ExtensionMethod -Area $area -ExtensionName $shared -Method 'GetYztwinThing'
                Assert-Equal -Expected $expectedPath -Actual ([System.IO.Path]::GetFullPath($cmd.Module.Path)) `
                    -Because "area '$area' must be answered by the module loaded from its own file"
            }
        } finally {
            Get-Module -Name $shared -All | Remove-Module -Force -ErrorAction SilentlyContinue
        }
    }
    It 'matches a loaded module when the requested path differs only by letter case' {
        # A module keeps the spelling it was imported with -- a lower-case drive
        # letter, a differently cased folder -- so the lookup has to ignore case
        # or it reports a loaded module as missing. The uppercase name is never
        # looked up on disk here, which keeps the test valid on a case-sensitive
        # file system.
        $null = Import-Extension -Area 'yzsolo' -WarningAction SilentlyContinue
        $cmd = Resolve-ExtensionMethod -Area 'yzsolo' -ExtensionName 'YZSOLO1' -Method 'GetYzsolo1Thing'
        Assert-Equal -Expected 'Get-yzsolo1Thing' -Actual $cmd.Name
        Assert-True ($cmd.Module.Path -clike '*yzsolo1.psm1') 'the answer is the module as it was loaded, not a second copy'
    }
    It 'does not import again a module loaded under another letter case of the same path' {
        # A second Import-Module -Force would discard the state the loaded module
        # holds, which is the whole reason the loader looks before it imports.
        # The contract warning proves the second lookup -- the one that feeds the
        # coverage check -- found the same row.
        $partialFile = [System.IO.Path]::GetFullPath((Join-Path (Join-Path $extRoot 'yzpartial') 'yzpart1.psm1'))
        $script:LookupTable = @(
            [pscustomobject]@{ Name = 'yzpart1'; Path = $partialFile.ToUpperInvariant(); ExportedCommands = @{ 'Get-yzpart1Thing' = $true } }
        )
        Mock -CommandName Get-Module -ModuleName Test.Extension -MockWith { $script:LookupTable }
        Mock -CommandName Import-Module -ModuleName Test.Extension -MockWith { $script:LookupImport.Add([string]$Name) }

        $w = @()
        $names = @(Import-Extension -Area 'yzpartial' -WarningVariable w -WarningAction SilentlyContinue)

        Assert-Equal -Expected 'yzpart1' -Actual ($names -join ',')
        Assert-Equal -Expected 0 -Actual $script:LookupImport.Count -Because 'the module is already loaded; only the spelling of its path differs'
        Assert-True (@($w) -match 'missing 1 contract verb') "the coverage check must run against the loaded module: [$($w -join '')]"
    }
    It 'imports once, globally and forced, when no loaded module came from the area file' {
        # Three near misses: no path, a null path, and the right basename loaded
        # from another directory. None of them is the area's module.
        $script:LookupTable = @(
            [pscustomobject]@{ Name = 'yznopath';   Path = '';    ExportedCommands = @{} }
            [pscustomobject]@{ Name = 'yznullpath'; Path = $null; ExportedCommands = @{} }
            [pscustomobject]@{ Name = 'yzsolo1'; Path = [System.IO.Path]::GetFullPath((Join-Path (Join-Path $extRoot 'yzelsewhere') 'yzsolo1.psm1')); ExportedCommands = @{} }
        )
        Mock -CommandName Get-Module -ModuleName Test.Extension -MockWith { $script:LookupTable }
        Mock -CommandName Import-Module -ModuleName Test.Extension -MockWith {
            $script:LookupImport.Add([pscustomobject]@{ Name = [string]$Name; Global = [bool]$Global; Force = [bool]$Force })
        }

        $failure = @()
        $names = @(Import-Extension -Area 'yzsolo' -WarningAction SilentlyContinue -ErrorVariable failure)

        Assert-Equal -Expected 'yzsolo1' -Actual ($names -join ',')
        Assert-Equal -Expected 1 -Actual $script:LookupImport.Count -Because 'a near miss is not the area module, and one import is enough'
        Assert-Equal -Expected (Join-Path (Join-Path $extRoot 'yzsolo') 'yzsolo1.psm1') -Actual $script:LookupImport[0].Name
        Assert-True $script:LookupImport[0].Global 'the extension verbs must be callable by the cycle step'
        Assert-True $script:LookupImport[0].Force  'the import is forced, so the file is loaded fresh'
        Assert-Equal -Expected 0 -Actual @($failure).Count -Because "a module with no file path is skipped, never handed to the path API: $($failure -join ' | ')"
    }
    It 'skips loaded modules that have no file path on the way to the match' {
        $script:LookupTable = @(
            [pscustomobject]@{ Name = 'yznopath';   Path = '';    ExportedCommands = @{ 'Get-YzOrder' = 'no-path' } }
            [pscustomobject]@{ Name = 'yznullpath'; Path = $null; ExportedCommands = @{ 'Get-YzOrder' = 'null-path' } }
            [pscustomobject]@{ Name = 'yzsolo1'; Path = $script:LookupAreaFile; ExportedCommands = @{ 'Get-YzOrder' = 'area' } }
        )
        Mock -CommandName Get-Module -ModuleName Test.Extension -MockWith { $script:LookupTable }

        $failure = @()
        $answer = Resolve-ExtensionMethod -Area 'yzsolo' -ExtensionName 'yzsolo1' -Method 'GetYzOrder' -ErrorVariable failure

        Assert-Equal -Expected 'area' -Actual $answer
        Assert-Equal -Expected 0 -Actual @($failure).Count -Because "a module with no file path is skipped, never handed to the path API: $($failure -join ' | ')"
    }
    It 'answers with the first row when the module table lists the file twice' {
        # The callers read members of ONE module; two rows handed back together
        # would turn every member access into an array.
        $script:LookupTable = @(
            [pscustomobject]@{ Name = 'yzsolo1'; Path = $script:LookupAreaFile; ExportedCommands = @{ 'Get-YzOrder' = 'first' } }
            [pscustomobject]@{ Name = 'yzsolo1'; Path = $script:LookupAreaFile; ExportedCommands = @{ 'Get-YzOrder' = 'second' } }
        )
        Mock -CommandName Get-Module -ModuleName Test.Extension -MockWith { $script:LookupTable }

        $answer = Resolve-ExtensionMethod -Area 'yzsolo' -ExtensionName 'yzsolo1' -Method 'GetYzOrder'

        Assert-Equal -Expected 'first' -Actual $answer
    }
}

Describe 'Find-LoadedExtensionModule' {
    It 'is exported, because the notification dispatcher calls it from another module' {
        $loader = Get-Module -Name 'Test.Extension'
        Assert-True ($loader.ExportedCommands.ContainsKey('Find-LoadedExtensionModule')) `
            'a module-private lookup would leave the dispatcher unable to find a loaded transport'
    }
    It 'returns the module loaded from the file, as one module object' {
        $null = Import-Extension -Area 'yzsolo' -WarningAction SilentlyContinue
        $file = [System.IO.Path]::GetFullPath((Join-Path (Join-Path $extRoot 'yzsolo') 'yzsolo1.psm1'))

        $found = Find-LoadedExtensionModule -Path $file

        Assert-True ($found -is [System.Management.Automation.PSModuleInfo]) 'callers read ExportedCommands from the answer'
        Assert-Equal -Expected 'yzsolo1' -Actual $found.Name
        Assert-True ($found.ExportedCommands.ContainsKey('Get-yzsolo1Thing')) 'the answer is the loaded module, exports included'
    }
    It 'answers with nothing, raises no error and imports nothing for a file no module was loaded from' {
        # A directory with no config is not an area, so nothing else in this
        # suite can have imported the module that sits in it.
        $null = New-ExtensionArea -Root $extRoot -Area 'yzcold' -NoConfig -ModuleName @('yzcold1')
        $onDisk = [System.IO.Path]::GetFullPath((Join-Path (Join-Path $extRoot 'yzcold') 'yzcold1.psm1'))
        $absent = [System.IO.Path]::GetFullPath((Join-Path (Join-Path $extRoot 'yzcold') 'absent.psm1'))

        $failure = @()
        $fromDisk   = @(Find-LoadedExtensionModule -Path $onDisk -ErrorVariable +failure)
        $fromAbsent = @(Find-LoadedExtensionModule -Path $absent -ErrorVariable +failure)

        Assert-Equal -Expected 0 -Actual $fromDisk.Count -Because 'a file that nothing imported is not a loaded module'
        Assert-Equal -Expected 0 -Actual $fromAbsent.Count -Because 'a path with no file behind it is a miss, like any other'
        Assert-Equal -Expected 0 -Actual @($failure).Count -Because "a miss is an empty answer, not an error: $($failure -join ' | ')"
        Assert-True ($null -eq (Get-Module -Name 'yzcold1')) 'looking must not import; what a miss means is the caller decision'
    }
}
