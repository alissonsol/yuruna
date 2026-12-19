<#PSScriptInfo
.VERSION 2026.12.18
.GUID 421b14e8-b8b1-46e2-825f-79867b90bd73
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna setup nas prompt pester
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

BeforeAll {
    $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    Import-Module (Join-Path $PSScriptRoot 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.Globalization.psm1') -Function Format-YurunaPasswordPrompt -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot 'Test.HostConfigSync.psm1') -Force -Global -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot 'Test.SyzygyDiscovery.psm1') -Function Get-YurunaSyzygyDashboardLabel, Resolve-YurunaSyzygyDashboardAddress
    $setupPath = Join-Path $repoRoot 'install/Invoke-YurunaSetup.ps1'
    $setupAst = Get-YurunaTestFileAst -Path $setupPath
    $commonAst = Get-YurunaTestFileAst -Path (Join-Path $repoRoot 'framework/automation/Yuruna.Common.psm1')
    foreach ($source in @(
        @{ Ast = $setupAst; Names = @('Read-Text', 'Read-Choice', 'Get-Answer', 'Get-DecisionSource', 'Get-SetupAnswerError') },
        @{ Ast = (Get-YurunaTestFileAst -Path (Join-Path $repoRoot 'framework/runner/modules/Test.LabStorageSetup.psm1'))
            Names = @('Resolve-LabNasStorageTier', 'Initialize-LabNasCredential', 'Save-LabNasCredential', 'Get-LabNasUnresolvedServer', 'Read-LabNasAddress', 'Read-LabNasServerAddress') },
        @{ Ast = $commonAst; Names = @('Assert-YurunaPromptable') }
    )) {
        foreach ($wanted in $source.Names) {
            $name = $wanted
            $definition = $source.Ast.FindAll({ param($n)
                $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name
            }.GetNewClosure(), $true) | Select-Object -First 1
            if (-not $definition) { throw "The production script no longer defines $wanted" }
            . ([scriptblock]::Create($definition.Extent.Text))
        }
    }

    # Execute the shipped questionnaire and validation together. Only external
    # input, config reads and vault writes are replaced: a helper-only test would
    # miss a required question whose actual caller forgot the required flag.
    $start = $setupAst.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -eq '$setupType'
    } | Select-Object -First 1
    $end = $setupAst.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.IfStatementAst] -and $_.Extent.Text.StartsWith('if ($answerProblems.Count')
    } | Select-Object -First 1
    if (-not $start -or -not $end) { throw 'The setup questionnaire or its validation could not be located.' }
    $setupText = [IO.File]::ReadAllText($setupPath)
    $script:Questionnaire = [scriptblock]::Create($setupText.Substring($start.Extent.StartOffset, $end.Extent.EndOffset - $start.Extent.StartOffset))
    $credentialStep = $setupAst.FindAll({ param($n)
        $n -is [Management.Automation.Language.IfStatementAst] -and
        $n.Extent.Text.StartsWith("if (`$storageKind -eq 'nas'") -and $n.Extent.Text.Contains('Initialize-LabNasCredential')
    }, $true) | Select-Object -First 1
    if (-not $credentialStep) { throw 'The setup NAS credential preparation step could not be located.' }
    $script:CredentialStep = [scriptblock]::Create($credentialStep.Extent.Text)
    $addressStep = $setupAst.FindAll({ param($n)
        $n -is [Management.Automation.Language.IfStatementAst] -and
        $n.Extent.Text.StartsWith("if (`$storageKind -eq 'nas'") -and $n.Extent.Text.Contains('Read-LabNasAddress')
    }, $true) | Select-Object -First 1
    if (-not $addressStep) { throw 'The setup NAS address step could not be located.' }
    $script:AddressStep = [scriptblock]::Create($addressStep.Extent.Text)

    function Write-SetupMessage { param([AllowEmptyString()][string]$Message = '') $script:Messages.Add($Message) }
    function Write-SetupLogLine { param([string]$Level, [AllowEmptyString()][string]$Message = '') $script:Messages.Add("${Level}: $Message") }
    function Write-SetupDetail { param([string]$Message) $script:Messages.Add($Message) }
    function Write-SetupWarning { param([string]$Message) $script:Messages.Add($Message) }
    function Write-SetupError { param([string]$Message) $script:Messages.Add($Message) }
    function Format-YurunaOperatorMessage { param([string]$Key, [hashtable]$Arguments) $null = $Arguments; $Key }
    function Add-SetupDecision { param([string]$Name, $Value, [string]$Source) $null = $Name, $Value, $Source }
    function Exit-Setup { param([int]$Code) throw "setup-exit-$Code" }
    function Import-SetupModule { param([string]$Name) $null = $Name }
    function Get-YurunaSyzygyLab {
        param([string]$Address)
        $script:DiscoveredSyzygy = $Address
        [pscustomobject]@{ ProxyBaseUrl = $Address }
    }
    function Get-YurunaSyzygyConversionState {
        param([string]$RepoRoot, [string]$HostPlatform)
        $null = $RepoRoot, $HostPlatform
        $script:WorkerOrder.Add('conversion')
        $script:SyzygyConversionState
    }
    function Initialize-SetupElevation {
        param([string[]]$Reason = @(), [switch]$QuestionsFollow)
        $null = $Reason
        $script:WorkerOrder.Add("elevation QuestionsFollow=$([bool]$QuestionsFollow)")
        $true
    }
    function Start-SudoKeepAlive {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Recording stand-in starts nothing.')]
        param()
        $script:WorkerOrder.Add('keepalive')
    }
    function Import-Extension { param([string]$Area, [switch]$RequireSingle) $null = $Area, $RequireSingle; $script:AuthenticationImports++; 'default' }
    function Get-YurunaConfigContent { param([string]$ID, [string]$Path, [switch]$NoCache) $null = $ID, $Path, $NoCache; $script:Config }
    function Test-YurunaCanPrompt { $script:CanPrompt }
    function Test-PoolStorageHostResolvable { param([string]$ServerName) $script:Resolvable -contains $ServerName }
    function Read-Host {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '', Justification = 'Recording input boundary prevents actual terminal reads and exercises the shipped questionnaire with queued replies.')]
        param([string]$Prompt, [switch]$AsSecureString)
        $script:Reads.Add([pscustomobject]@{ Prompt = $Prompt; Secure = [bool]$AsSecureString })
        if ($script:Replies.Count -eq 0) { return $null }
        $reply = $script:Replies.Dequeue()
        if ($null -eq $reply) { return $null }
        if (-not $AsSecureString) { return [string]$reply }
        $secure = [Security.SecureString]::new()
        foreach ($character in ([string]$reply).ToCharArray()) { $secure.AppendChar($character) }
        return $secure
    }
    function Get-YurunaMachineCredential { param([string]$LogicalUser) [string]$script:Stored[$LogicalUser] }
    function Get-EffectiveUser { param([string]$LogicalUser) $null = $LogicalUser; @{ vaultKey = '' } }
    function Set-UserVaultKey {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '', Justification = 'Fixture accepts production common parameters and writes no external state.')]
        [CmdletBinding(SupportsShouldProcess)]
        param([string]$LogicalUser, [string]$VaultKey)
        $null = $LogicalUser, $VaultKey
    }
    function Set-Password {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingUsernameAndPasswordParams', '', Justification = 'Recording stand-in matches the existing vault API with synthetic fixture values.')]
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', '', Justification = 'Recording stand-in matches the existing vault API with synthetic fixture values.')]
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '', Justification = 'Fixture accepts production common parameters and writes no external state.')]
        [CmdletBinding(SupportsShouldProcess)]
        param([string]$Username, [string]$NewPassword)
        $script:Saved.Add(@{ Username = $Username; Value = $NewPassword })
    }
    function Initialize-PromptFixture {
        $script:Messages = [Collections.Generic.List[string]]::new()
        $script:Reads = [Collections.Generic.List[object]]::new()
        $script:Replies = [Collections.Generic.Queue[object]]::new()
        $script:Saved = [Collections.Generic.List[object]]::new()
        $script:Stored = @{}
        $script:AuthenticationImports = 0
        $script:CanPrompt = $true
        $script:Unattended = $false
        $script:Resolvable = @('ypool-nas', 'ystash-nas')
        $script:Answers = $null
        $script:DiscoveredSyzygy = ''
        $script:WorkerOrder = [Collections.Generic.List[string]]::new()
        $script:SyzygyConversionState = [pscustomobject]@{ RequiresConsent = $false; ServiceVMs = @(); Shares = @() }
        $script:Config = [ordered]@{ networkStorage = [ordered]@{
            poolStorageNetworkPath = '//ypool-nas/work'; poolStorageSmbAccount = 'yuruna-pool'; poolStorageMountPoint = '/custom/pool'
            stashStorageNetworkPath = ''; stashStorageSmbAccount = ''; stashStorageMountPoint = ''
        } }
        $script:FixtureConfigPath = Join-Path $TestDrive 'test.config.yml'
        [IO.File]::WriteAllText($script:FixtureConfigPath, '# Fixture existence; Get-YurunaConfigContent supplies the parsed document.')
    }
    function Invoke-QuestionnaireFixture {
        param([switch]$PrepareCredentials)
        $ConfigPath = $script:FixtureConfigPath
        $TestRoot = Join-Path $TestDrive 'framework/runner'
        $RepoRoot = $TestDrive
        $HostPlatform = 'host.ubuntu.kvm'
        $DefaultProjectUrl = 'https://example.invalid/project'
        $AnswerFile = if ($script:Unattended) { 'fixture-answers.yml' } else { '' }
        $answers = $script:Answers
        $nasCredentialError = ''
        # The extracted production statements consume these through dynamic scope.
        $null = $ConfigPath, $RepoRoot, $TestRoot, $HostPlatform, $DefaultProjectUrl, $AnswerFile, $answers
        . $script:Questionnaire
        if ($PrepareCredentials) { . $script:CredentialStep }
        [pscustomobject]@{ PoolPath = $storageNetworkPath; StashPath = $storageStashNetworkPath
            PoolUser = $storageNetworkUser; StashUser = $storageStashNetworkUser; Tiers = @($nasStorageTiers)
            Problems = @($answerProblems); CredentialError = $nasCredentialError; LabName = $labName
            SetupType = $setupType; SyzygyAddress = $syzygyAddress; RetireLocalServices = $retireLocalServices }
    }
    function Invoke-AddressStepFixture {
        $storageKind = 'nas'
        $nasStorageTiers = @(
            [pscustomobject]@{ Kind = 'pool'; NetworkPath = '//ypool-nas/work/yuruna.pool' },
            [pscustomobject]@{ Kind = 'stash'; NetworkPath = '//ystash-nas/work/yuruna.stash' })
        $nasAddressError = ''
        $nasAddresses = [ordered]@{}
        # The extracted production statement consumes these through dynamic scope.
        $null = $storageKind, $nasStorageTiers
        . $script:AddressStep 3>$null 6>$null
        [pscustomobject]@{ Error = $nasAddressError; Addresses = $nasAddresses }
    }
}

Describe 'setup Syzygy join questionnaire' {
    BeforeEach { Initialize-PromptFixture }
    It 'asks about Syzygy first, takes its address, and omits local service questions for a fresh worker' {
        $script:Replies.Enqueue('1'); $script:Replies.Enqueue('http://192.0.2.42/')
        $result = Invoke-QuestionnaireFixture
        Assert-Equal 'worker' $result.SetupType
        Assert-Equal 'http://192.0.2.42/' $script:DiscoveredSyzygy
        Assert-Equal 2 $script:Reads.Count
        Assert-Equal 'Join an existing Syzygy lab?' ($script:Messages | Where-Object { $_ } | Select-Object -First 1)
        Assert-Equal 'Syzygy Lab dashboard (LAN-direct cache VM)' $script:Reads[1].Prompt
        Assert-Equal 0 $result.Problems.Count
    }
    It 'uses the current label from the dashboard formatter' {
        Mock Get-YurunaSyzygyDashboardLabel { 'Lab landing page (direct connection)' }
        $script:Replies.Enqueue('1'); $script:Replies.Enqueue('http://192.0.2.42/')
        $null = Invoke-QuestionnaireFixture
        Assert-Equal 'Syzygy Lab landing page (direct connection)' $script:Reads[1].Prompt
    }
    It 'keeps the dashboard URL as the answer when the operator pastes the full startup line' {
        $script:Replies.Enqueue('1'); $script:Replies.Enqueue('Lab dashboard (via the host port forwarder): http://192.0.2.42/')
        $result = Invoke-QuestionnaireFixture
        Assert-Equal 'http://192.0.2.42/' $result.SyzygyAddress
        Assert-Equal 'http://192.0.2.42/' $script:DiscoveredSyzygy
    }
    It 'asks separately before retiring existing services and defaults to keeping them' {
        $script:SyzygyConversionState = [pscustomobject]@{ RequiresConsent = $true; ServiceVMs = @('local-cache'); Shares = @('local-pool') }
        foreach ($reply in @('1', 'http://192.0.2.42/', '')) { $script:Replies.Enqueue($reply) }
        Assert-Throw { Invoke-QuestionnaireFixture } 'setup-exit-1'
        Assert-Equal 3 $script:Reads.Count
        Assert-Match 'local-cache' ($script:Messages -join "`n")
        Assert-Match 'local-pool' ($script:Messages -join "`n")
    }
    It 'passes explicit consent to retire local services' {
        $script:SyzygyConversionState.RequiresConsent = $true
        foreach ($reply in @('1', 'http://192.0.2.42/', '1')) { $script:Replies.Enqueue($reply) }
        Assert-True (Invoke-QuestionnaireFixture).RetireLocalServices
    }
    It 'takes the run''s explained sudo ask before the conversion probe, which may need root' {
        foreach ($reply in @('1', 'http://192.0.2.42/')) { $script:Replies.Enqueue($reply) }
        $null = Invoke-QuestionnaireFixture
        Assert-Equal 'elevation QuestionsFollow=True|keepalive|conversion' ($script:WorkerOrder -join '|')
    }
    It 'requires explicit retirement consent in an unattended worker answer file' {
        $script:Unattended = $true; $script:CanPrompt = $false
        $script:SyzygyConversionState.RequiresConsent = $true
        $script:Answers = @{ setup = @{ type = 'worker' }; syzygy = @{ address = 'http://192.0.2.42/' } }
        Assert-Throw { Invoke-QuestionnaireFixture } 'setup-exit-1'
        Assert-Equal 0 $script:Reads.Count
        Assert-Match 'syzygy.retireLocalServices' ($script:Messages -join "`n")
    }
}

Describe 'setup asks for the address of a NAS name this machine does not resolve' {
    BeforeEach { Initialize-PromptFixture }
    It 'asks once per unresolved name, before any step runs, until the answer is an IP address' {
        $script:Resolvable = @('ystash-nas')
        foreach ($reply in @('25', '192.0.2.25')) { $script:Replies.Enqueue($reply) }
        $result = Invoke-AddressStepFixture
        Assert-Equal '' $result.Error
        Assert-Equal 'ypool-nas' (@($result.Addresses.Keys) -join ',')
        Assert-Equal '192.0.2.25' $result.Addresses['ypool-nas']
        Assert-Equal 2 $script:Reads.Count 'a shorthand number is asked again'
        Assert-True (@($script:Reads | Where-Object { $_.Prompt -notlike "*'ypool-nas'*" }).Count -eq 0) 'only the unresolved name is asked about'
    }
    It 'asks nothing when every NAS name resolves' {
        $result = Invoke-AddressStepFixture
        Assert-Equal '' $result.Error
        Assert-Equal 0 $result.Addresses.Count
        Assert-Equal 0 $script:Reads.Count
    }
    It 'records the hosts-file fix for the storage policy, without asking, when the run is unattended' {
        $script:Resolvable = @()
        $script:Unattended = $true
        $result = Invoke-AddressStepFixture
        Assert-Match "'ypool-nas' does not resolve" $result.Error
        Assert-Match "'ystash-nas' does not resolve" $result.Error
        Assert-Match 'Set-HostAlias\.ps1 -Hostname <name> -IPAddress <NAS address>' $result.Error
        Assert-Equal 0 $script:Reads.Count
    }
}

Describe 'setup NAS questionnaire recovery' {
    BeforeEach { Initialize-PromptFixture }
    It 'takes the shown stash share on Enter and reaches secure credential preparation' {
        foreach ($reply in @('', '2', '2', '2', '//ypool-nas/work/yuruna.pool', '', '', '', '', 'fixture-pool-password', 'fixture-stash-password')) {
            $script:Replies.Enqueue($reply)
        }
        $result = Invoke-QuestionnaireFixture -PrepareCredentials
        Assert-Equal '//ypool-nas/work/yuruna.pool' $result.PoolPath
        Assert-Equal '//ystash-nas/work/yuruna.stash' $result.StashPath
        Assert-Equal 'yuruna-stash' $result.StashUser
        Assert-Equal 0 $result.Problems.Count
        Assert-Equal '' $result.CredentialError
        Assert-Equal 1 $script:AuthenticationImports
        Assert-Equal 2 @($script:Reads | Where-Object Secure).Count
        foreach ($read in $script:Reads | Where-Object Secure) {
            Assert-Match '\nPassword\z' $read.Prompt
        }
        Assert-Equal 2 $script:Saved.Count
        Assert-Equal 'NAS share for the stash [//ystash-nas/work/yuruna.stash]' $script:Reads[6].Prompt 'the stash share is shown as the default'
        Assert-Equal 'Stash NAS account [yuruna-stash]' $script:Reads[7].Prompt 'Enter at the stash share moves on to the account'
        Assert-False (($script:Messages -join "`n") -match 'fixture-(pool|stash)-password') 'credentials never enter the questionnaire log'
    }
    It 'takes the shown stash share for a blank answer without changing an existing pool default' {
        foreach ($reply in @('', '2', '', '', '', '', '  ', '', '')) { $script:Replies.Enqueue($reply) }
        $result = Invoke-QuestionnaireFixture
        Assert-Equal '//ypool-nas/work' $result.PoolPath 'Enter keeps an operator-configured pool path'
        Assert-Equal 'NAS share for the pool [//ypool-nas/work]' $script:Reads[4].Prompt 'a configured share is shown instead of the conventional one'
        Assert-Equal '//ystash-nas/work/yuruna.stash' $result.StashPath
        Assert-Equal 0 $result.Problems.Count
        Assert-Equal 9 $script:Reads.Count
    }
    It 'takes the shown pool share on Enter when none is configured' {
        $script:Config.networkStorage.poolStorageNetworkPath = ''
        foreach ($reply in @('', '2', '2', '2', '', '', '', '', '')) { $script:Replies.Enqueue($reply) }
        $result = Invoke-QuestionnaireFixture
        Assert-Equal '//ypool-nas/work/yuruna.pool' $result.PoolPath
        Assert-Equal '//ystash-nas/work/yuruna.stash' $result.StashPath
        Assert-Equal 'NAS share for the pool [//ypool-nas/work/yuruna.pool]' $script:Reads[4].Prompt
        Assert-Equal 'Pool NAS account [yuruna-pool]' $script:Reads[5].Prompt 'Enter at the pool share moves on to the account'
        Assert-Equal 0 $result.Problems.Count
    }
    It 'keeps configured pool and stash coordinates when Enter accepts each nonempty default' {
        $script:Config.networkStorage.stashStorageNetworkPath = '//archive/operator-stash'
        $script:Config.networkStorage.stashStorageSmbAccount = 'operator-stash'
        foreach ($reply in @('', '2', '', '', '', '', '', '', '')) { $script:Replies.Enqueue($reply) }
        $result = Invoke-QuestionnaireFixture
        Assert-Equal '//ypool-nas/work' $result.PoolPath
        Assert-Equal '//archive/operator-stash' $result.StashPath
        Assert-Equal 'operator-stash' $result.StashUser
        Assert-Equal '/custom/pool' $result.Tiers[0].LocalPath
        Assert-Equal 9 $script:Reads.Count
        Assert-Equal 0 $result.Problems.Count
    }
    It 'uses an older answer file with stash coordinates already stored on this machine without prompting' {
        $script:Unattended = $true; $script:CanPrompt = $false
        $script:Config.networkStorage.stashStorageNetworkPath = '//archive/existing-stash'
        $script:Config.networkStorage.stashStorageSmbAccount = 'existing-stash'
        $script:Answers = [ordered]@{ setup = [ordered]@{ type = 'lab'; runTests = $false }; storage = [ordered]@{
            kind = 'nas'; networkPath = '//pool/custom'; networkUser = 'custom-pool'; onFailure = 'stop'
        }; lab = [ordered]@{ name = 'fixture-lab' } }
        $result = Invoke-QuestionnaireFixture
        Assert-Equal '//archive/existing-stash' $result.StashPath
        Assert-Equal 'existing-stash' $result.StashUser
        Assert-Equal 0 $script:Reads.Count
        Assert-Equal 0 $result.Problems.Count
    }
    It 'names a missing unattended stash answer without attempting a terminal read' {
        $script:Unattended = $true; $script:CanPrompt = $false
        $script:Answers = [ordered]@{ setup = [ordered]@{ type = 'lab'; runTests = $false }; storage = [ordered]@{
            kind = 'nas'; networkPath = '//pool/custom'; networkUser = 'custom-pool'; onFailure = 'stop'
        }; lab = [ordered]@{ name = 'fixture-lab' } }
        Assert-Throw { Invoke-QuestionnaireFixture } 'storage.stashStorageNetworkPath'
        Assert-Equal 0 $script:Reads.Count
        Assert-Equal 0 $script:AuthenticationImports
    }
    It 'reads the stash share and account from the answer file without prompting' {
        $script:Unattended = $true; $script:CanPrompt = $false
        $script:Answers = [ordered]@{ setup = [ordered]@{ type = 'lab'; runTests = $false }; storage = [ordered]@{
            kind = 'nas'; networkPath = '//pool/custom'; networkUser = 'custom-pool'
            stashStorageNetworkPath = '//archive/answered-stash'; stashStorageSmbAccount = 'answered-stash'; onFailure = 'stop'
        }; lab = [ordered]@{ name = 'fixture-lab' } }
        $result = Invoke-QuestionnaireFixture
        Assert-Equal '//archive/answered-stash' $result.StashPath
        Assert-Equal 'answered-stash' $result.StashUser
        Assert-Equal 0 $script:Reads.Count
        Assert-Equal 0 $result.Problems.Count
    }
}

Describe 'setup prompt boundaries' {
    BeforeEach { Initialize-PromptFixture }
    It 'retries a required account until it receives a nonblank answer' {
        $script:Replies.Enqueue(''); $script:Replies.Enqueue('  '); $script:Replies.Enqueue('operator-account')
        $result = Read-Text -Question 'NAS account' -Required -ConfigKey 'storage.networkUser'
        Assert-Equal 'operator-account' $result
        Assert-Equal 3 $script:Reads.Count
    }
    It 'allows Enter to retain a nonempty required default' {
        $script:Replies.Enqueue('')
        Assert-Equal '//nas/existing' (Read-Text -Question 'NAS share' -Default '//nas/existing' -Required -ConfigKey 'storage.networkPath')
        Assert-Equal 1 $script:Reads.Count
    }
    It 'continues allowing an empty answer to an optional text question' {
        $script:Replies.Enqueue('')
        Assert-Equal '' (Read-Text -Question 'Optional text')
        Assert-Equal 1 $script:Reads.Count
    }
    It 'does not read text from a captured or noninteractive terminal' {
        $script:CanPrompt = $false
        Assert-Throw { Read-Text -Question 'NAS share' -Required -ConfigKey 'storage.networkPath' } '-AnswerFile.*storage.networkPath'
        Assert-Equal 0 $script:Reads.Count
    }
    It 'does not read a numbered choice from a captured or noninteractive terminal' {
        $script:CanPrompt = $false
        Assert-Throw { Read-Choice -Question 'Setup type' -Default 'lab' -Option @(@{ Label = 'Lab'; Value = 'lab' }) -ConfigKey 'setup.type' } '-AnswerFile.*setup.type'
        Assert-Equal 0 $script:Reads.Count
    }
    It 'retains unattended numbered defaults without asking a noninteractive terminal' {
        $script:Unattended = $true; $script:CanPrompt = $false
        Assert-Equal 'lab' (Read-Choice -Question 'Setup type' -Default 'lab' -Option @(@{ Label = 'Lab'; Value = 'lab' }) -ConfigKey 'setup.type')
        Assert-Equal 0 $script:Reads.Count
    }
    It 'reports closed text input after one read without a retry loop' {
        $script:Replies.Enqueue($null)
        Assert-Throw { Read-Text -Question 'NAS share' -Required -ConfigKey 'storage.networkPath' } 'input.*closed.*storage.networkPath'
        Assert-Equal 1 $script:Reads.Count
    }
    It 'reports closed choice input after one read without a retry loop' {
        $script:Replies.Enqueue($null)
        Assert-Throw { Read-Choice -Question 'Setup type' -Default 'lab' -Option @(@{ Label = 'Lab'; Value = 'lab' }) -ConfigKey 'setup.type' } 'input.*closed.*setup.type'
        Assert-Equal 1 $script:Reads.Count
    }
    It 'keeps numbered choice recovery and Enter defaults' {
        $script:Replies.Enqueue('9'); $script:Replies.Enqueue('')
        Assert-Equal 'lab' (Read-Choice -Question 'Setup type' -Default 'lab' -Option @(@{ Label = 'Lab'; Value = 'lab' }) -ConfigKey 'setup.type')
        Assert-Equal 2 $script:Reads.Count
    }
}
