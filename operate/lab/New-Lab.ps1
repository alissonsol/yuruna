<#PSScriptInfo
.VERSION 2026.12.18
.GUID 425d0d82-ebe2-4d28-90df-3b22ff1c2915
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna lab pool stash vault intent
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
    Create a lab: its storage folders, its credential vault, and its pool-configuration
    repository.

.DESCRIPTION
    See https://yuruna.link/42010605-0073.
.PARAMETER Name
    Lab name. Same charset as a pool ID, so the two cannot disagree.
.PARAMETER Root
    Folder the lab's storage is created under. Optional when another lab on this
    machine already recorded one, which is then reused.
.PARAMETER User
    Credential names to place in the lab vault. Defaults to the two NAS accounts
    every lab needs. A name this machine already has a credential for is reused;
    the rest are generated.
.PARAMETER PasswordLength
    Generated password length. Ignored for a reused credential.
.PARAMETER CopyPoolFrom
    Copy data from this pool directory before initializing the destination store.
.PARAMETER CopyStashFrom
    Copy data from this stash directory before using the destination.
.PARAMETER SyzygyStorage
    Add image storage, and tag directories created for a Syzygy LabFolder.
.PARAMETER Force
    Overwrite the settings and vault for this lab. Existing machine credentials
    are still reused.

.EXAMPLE
    pwsh operate/lab/New-Lab.ps1 -Name lab-a -Root D:\work
.EXAMPLE
    pwsh operate/lab/New-Lab.ps1 -Name lab-b
    # A second lab on a machine that already serves its storage: the root, the
    # folders, and both share credentials come from what is already here.
.EXAMPLE
    pwsh operate/lab/New-Lab.ps1 -Name lab-a -Root /srv -User yuruna-pool,yuruna-stash,internal-auth-key
#>

param(
    [Parameter(Mandatory, Position = 0)]
    [ValidatePattern('^[a-z0-9][a-z0-9-]{0,62}$')]
    [string]$Name,

    [Parameter(Position = 1)]
    [string]$Root,

    [string[]]$User = @('yuruna-pool', 'yuruna-stash'),

    [ValidateRange(8, 128)]
    [int]$PasswordLength = 20,

    [switch]$Force,
    [string]$CopyPoolFrom,
    [string]$CopyStashFrom,
    [switch]$SyzygyStorage
)

Import-Module (Join-Path $PSScriptRoot '../../framework/automation/Yuruna.Globalization.psm1') -DisableNameChecking
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot '../../framework/runner/modules/Test.Prelude.psm1') -Global -Force
$paths = Initialize-YurunaEntryPoint -ScriptRoot $PSScriptRoot -InsideSubfolder
Import-Module (Join-Path $paths.RepoRoot 'framework/automation/Yuruna.Common.psm1') -DisableNameChecking
Import-Module (Join-Path $paths.ModulesDir 'Test.PoolAdmin.psm1') -Global -Force
Import-Module (Join-Path $paths.RepoRoot 'framework/automation/Yuruna.StateFile.psm1') -Global -DisableNameChecking
Import-Module (Join-Path $paths.ModulesDir 'Test.Lab.psm1') -Global -Force

# New-RandomPassword lives in the authentication extension; its leading-character
# guard is the reason to reuse it rather than roll a generator here. A password
# starting with a YAML indicator forces the serializer to quote the scalar, and the
# cloud-init seed substitutes the value UNQUOTED, which mangles the guest's
# chpasswd and can abort the cloud-config stage so the VM never gets an IP.
$authExtension = Join-Path $paths.RepoRoot 'framework/runner/extension/authentication/default.psm1'
if (-not (Test-Path -LiteralPath $authExtension)) {
    throw "Authentication extension not found at $authExtension."
}
Import-Module $authExtension -Global -Force -DisableNameChecking

# --- REGION: Storage root
$labID = "lab:$Name"
$labVaultID = "lab-vault:$Name"
$labSettings = Get-YurunaConfigPath -ID $labID -RepoRoot $paths.RepoRoot
$labVault = Get-YurunaConfigPath -ID $labVaultID -RepoRoot $paths.RepoRoot

$rootReused = $false
if ([string]::IsNullOrWhiteSpace($Root)) {
    $Root = Get-YurunaLabStorageRoot -RepoRoot $paths.RepoRoot
    if ([string]::IsNullOrWhiteSpace($Root)) {
        throw "No storage root was given and none could be read from a lab already on this machine. Pass -Root <folder>, or run operate/lab/New-LocalLabStorage.ps1 first if this machine serves its own storage."
    }
    $rootReused = $true
}

Write-Output ""
Write-Output "========"
Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_76f86f396906afe9' -Arguments @{ name = "$Name" })
Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_ec6f1fb93e933915' -Arguments @{ root = "$Root"; machine = "$(if ($rootReused) { ' (from a lab already on this machine)' })" })
Write-Output "========"

# --- REGION: Test-DirectoryWritable
function Test-DirectoryWritable {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Path)
    $probe = Join-Path $Path ".yuruna-write-probe-$PID"
    try {
        $null = New-Item -ItemType File -Path $probe -Force -ErrorAction Stop -WhatIf:$false
        return $true
    } catch {
        return $false
    } finally {
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue -WhatIf:$false
    }
}

# --- REGION: New-DirectoryWithSudoFallback
function New-DirectoryWithSudoFallback {
    # Also reclaims a directory a previous elevated run left root-owned: every
    # step after this (git init, the vault write) runs unprivileged and needs
    # to write under $Path, so an existing-but-foreign-owned directory is the
    # same problem as a missing one.
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Path, [type]$ExclusiveCreator)
    if ((Test-Path -LiteralPath $Path) -and (Test-DirectoryWritable -Path $Path)) { return $false }
    if (-not $PSCmdlet.ShouldProcess($Path, (Format-YurunaOperatorMessage -Key 'runner.operator_468e93d8ebdb6930'))) { return $false }
    if (-not (Test-Path -LiteralPath $Path)) {
        try {
            if ($ExclusiveCreator) { return $ExclusiveCreator::TryCreate($Path) }
            $null = New-Item -ItemType Directory -Path $Path -Force -ErrorAction Stop -WhatIf:$false
            return $true
        } catch {
            Write-Verbose "New-Item denied for '$Path' ($($_.Exception.Message)); falling back to sudo."
        }
    }
    if (-not ($IsLinux -and (Get-Command sudo -ErrorAction SilentlyContinue))) {
        throw "'$Path' is not writable by the current user and there is no sudo fallback on this platform. Fix ownership by hand and re-run."
    }
    $owner = if ($env:USER) { $env:USER } else { (& id -un) }
    $prompt = Get-YurunaSudoPrompt -Reason "make the lab storage directory '$Path' writable by $owner" -IncludeNotice
    if ($ExclusiveCreator) {
        & sudo -p $prompt mkdir -- $Path 2>&1 | Out-Null
        $created = $LASTEXITCODE -eq 0
        if (-not $created -and -not (Test-Path -LiteralPath $Path -PathType Container)) { throw "sudo mkdir '$Path' failed (exit $LASTEXITCODE)." }
    } else {
        $created = -not (Test-Path -LiteralPath $Path)
        & sudo -p $prompt mkdir -p $Path 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "sudo mkdir -p '$Path' failed (exit $LASTEXITCODE)." }
    }
    & sudo -p $prompt chown $owner $Path 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "sudo chown $owner '$Path' failed (exit $LASTEXITCODE)." }
    return $created
}

# --- REGION: Storage folders
$poolPath  = Join-Path $Root 'yuruna.pool'
$stashPath = Join-Path $Root 'yuruna.stash'
$imagesPath = if ($SyzygyStorage -or $User -contains 'yuruna-images') { Join-Path $Root 'yuruna.images' }
if ($imagesPath) {
    $entry = [IO.DirectoryInfo]::new($imagesPath)
    if ($entry.LinkTarget -or ($entry.Exists -and ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
        throw "The local images directory '$imagesPath' must not be a file system link."
    }
}
if ($SyzygyStorage -or $CopyPoolFrom -or $CopyStashFrom) {
    Import-Module (Join-Path $paths.ModulesDir 'Test.PoolStorage.psm1') -DisableNameChecking
}
$creator = if ($SyzygyStorage) { Get-YurunaSyzygyStorageRootType }
$hostTag = $null
foreach ($p in @($Root, $poolPath, $stashPath, $imagesPath) | Where-Object { $_ }) {
    $tierCreator = if ($p -cne $Root) { $creator }
    if ($tierCreator -and -not $hostTag -and -not (Test-Path -LiteralPath $p)) { $hostTag = Get-YurunaSyzygyHostTag }
    $created = New-DirectoryWithSudoFallback -Path $p -ExclusiveCreator $tierCreator
    if ($tierCreator -and $created) {
        if (-not $hostTag) { $hostTag = Get-YurunaSyzygyHostTag }
        $tierCreator::WriteTag($p, $hostTag)
    }
    Write-Output "[1/3] $(if ($created) { 'created' } else { 'confirmed' }) $p"
}
if ($CopyPoolFrom -or $CopyStashFrom) {
    if ($CopyPoolFrom) { Copy-YurunaLabStorageDirectory -Source $CopyPoolFrom -Destination $poolPath -ExcludePoolImages -Confirm:$false }
    if ($CopyStashFrom) { Copy-YurunaLabStorageDirectory -Source $CopyStashFrom -Destination $stashPath -Confirm:$false }
}

# --- REGION: Pool configuration repository
# See https://yuruna.link/42010605-0072
$configurationPath = Join-Path $poolPath 'pool-configuration.git'
# Adopt a store created under the older lab-name-derived name rather than
# leaving its seeded history orphaned beside a fresh empty repo.
foreach ($legacyName in @('pool-intent.git', "$Name.intent.git")) {
    $legacyIntentPath = Join-Path $poolPath $legacyName
    if ((Test-Path -LiteralPath $legacyIntentPath) -and -not (Test-Path -LiteralPath $configurationPath)) {
        Move-Item -LiteralPath $legacyIntentPath -Destination $configurationPath
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_4154b8f8b4c44fe5' -Arguments @{ legacyIntentPath = "$legacyIntentPath"; configurationPath = "$configurationPath" })
    }
}
$store = New-YurunaPoolConfigurationStore -Path $configurationPath -Confirm:$false
if ($store.Created) {
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_8fcfdcefeec6d978' -Arguments @{ configurationPath = "$configurationPath" })
} else {
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_a57aeed80b0cf28a' -Arguments @{ configurationPath = "$configurationPath"; reason = "$($store.Reason)" })
}

# --- REGION: Lab vault
# Publish the settings last so discovery only sees a lab once its vault exists.
# A retry can finish an earlier setup while preserving the vault it wrote.
Set-DirectoryPrivate -Path (Split-Path -Parent $labSettings) -Confirm:$false
$credentialNames = if ($SyzygyStorage -and $User -notcontains 'yuruna-images') { @($User) + 'yuruna-images' } else { @($User) }
$generatedPasswordLength = $PasswordLength
$overwriteLab = $Force.IsPresent
$reused = [System.Collections.Generic.List[string]]::new()
Use-YurunaConfigLock -ID $labID -RepoRoot $paths.RepoRoot -RequireLock -Action {
    $existing = Get-YurunaConfigDocument -ID $labID -RepoRoot $paths.RepoRoot -SkipParse
    $existingVault = Get-YurunaConfigDocument -ID $labVaultID -RepoRoot $paths.RepoRoot -SkipParse
    if ($existing.Exists -and -not $overwriteLab -and (-not $imagesPath -or $existingVault.Exists)) {
        if ($imagesPath) {
            $null = Set-YurunaConfigDocument -ID $labVaultID -RepoRoot $paths.RepoRoot -Writer 'new-lab-images' -Confirm:$false `
                -Content @{} -ExpectedRevision $existingVault.Revision -Merge {
                param($doc, $unused)
                $null = $unused
                if ($doc['users'] -isnot [Collections.IDictionary]) { throw 'The existing lab vault has no account mapping.' }
                if (-not $doc['users']['yuruna-images']) {
                    $password = Get-YurunaMachineCredential -LogicalUser 'yuruna-images'
                    if (-not $password) { $password = New-RandomPassword -Length $generatedPasswordLength }
                    $doc['users']['yuruna-images'] = [ordered]@{
                        password = $password
                        previousPassword = ''
                        updatedUtc = [DateTime]::UtcNow.ToString('o')
                    }
                }
                return $doc
            }
        }
        Write-Output "[3/3] lab settings already exist at $labSettings (use -Force to regenerate)"
        return
    }

    $nowUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    $identity = @(
        'schemaVersion: 3'
        'lab:'
        "  name: $(ConvertTo-Json -InputObject $Name -Compress)"
    )
    $settingsLines = $identity + @(
        "  createdUtc: '$nowUtc'"
        "  poolPath: $(ConvertTo-Json -InputObject $poolPath -Compress)"
        "  stashPath: $(ConvertTo-Json -InputObject $stashPath -Compress)"
        "  configurationGitPath: $(ConvertTo-Json -InputObject $configurationPath -Compress)"
    )
    $write = @{ RepoRoot = $paths.RepoRoot; Writer = 'new-lab'; Confirm = $false }
    if ($overwriteLab -or -not $existingVault.Exists) {
        $secretLines = [System.Collections.Generic.List[string]]::new()
        $secretLines.AddRange([string[]]$identity)
        $secretLines.Add('users:')
        foreach ($u in $credentialNames) {
            if ($u -notmatch '^[A-Za-z0-9._-]+$') {
                throw "Credential name '$u' is not usable as a vault key (allowed: letters, digits, dot, underscore, hyphen)."
            }
            $pw = Get-YurunaMachineCredential -LogicalUser $u
            if ($pw) {
                $reused.Add($u)
            } else {
                $pw = New-RandomPassword -Length $generatedPasswordLength
            }
            $secretLines.Add("  ${u}:")
            # JSON string quoting is valid YAML and preserves reused credentials.
            $secretLines.Add("    password: $(ConvertTo-Json -InputObject $pw -Compress)")
            $secretLines.Add("    previousPassword: ''")
            $secretLines.Add("    updatedUtc: '$nowUtc'")
        }
        $null = Set-YurunaConfigDocument @write -ID $labVaultID -Text (($secretLines -join "`n") + "`n") `
            -ExpectedRevision $existingVault.Revision
        $generatedCount = $credentialNames.Count - $reused.Count
        $detail = if ($reused.Count -gt 0) {
            "$generatedCount generated, $($reused.Count) reused from this machine ($($reused -join ', '))"
        } else {
            "$($credentialNames.Count) credential(s)"
        }
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_b4b4c986060e9c0d' -Arguments @{ labVault = "$labVault"; detail = "$detail" })
    } else {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_3ef003e468ca0535' -Arguments @{ labVault = "$labVault" })
    }
    if (-not $existing.Exists -or $overwriteLab) {
        $null = Set-YurunaConfigDocument @write -ID $labID -Text (($settingsLines -join "`n") + "`n") `
            -ExpectedRevision $existing.Revision
    }
}

# --- REGION: Summary
Write-Output ""
Write-Output "Lab '$Name' ready."
Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_4ccbfa081fc1ccc8' -Arguments @{ poolPath = "$poolPath" })
Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_be3425294035d6f8' -Arguments @{ stashPath = "$stashPath" })
Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_8b14250671a04bd9' -Arguments @{ configurationPath = "$configurationPath" })
Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_671e06827d6b0716' -Arguments @{ labVault = "$labVault" })
Write-Output ""
Write-Output "Next:"
# A reused root or a reused credential both mean this machine already carries
# storage for another lab -- its folders are already shared and its accounts
# already exist, so repeating the "share these folders" step would send the
# operator to redo work that is done (and, on a share already in use, to
# second-guess a working configuration).
$storageAlreadyHere = $rootReused -or ($reused -and $reused.Count -gt 0)
if ($storageAlreadyHere) {
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_e3487a152e2f3308')
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_2a442af02dcd51fd')
} else {
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_eb02e6d6c1eff301' -Arguments @{ poolPath = "$poolPath"; stashPath = "$stashPath" })
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_e8a392f69b5b09a9')
}
Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_103bc82ee070925d')
Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_3f91d27857293eb6')
Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_ae9fe58ef5b4ba36')
exit 0
