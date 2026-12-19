<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42119fc0-fb66-4f97-be1e-9ecb9b66d1f5
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna pssa-settings
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
.ICONURI
.EXTERNALMODULEDEPENDENCIES
.REQUIREDSCRIPTS
.EXTERNALSCRIPTDEPENDENCIES
.RELEASENOTES
.PRIVATEDATA
#>

@{
    # See https://yuruna.link/42e220c4-000a
    # Report every severity and keep PowerShell source ASCII without a BOM.
    # Naming a custom rule drops the default rules unless IncludeDefaultRules
    # stays set. The analyzer uses the current directory to resolve
    # CustomRulePath. Run the analyzer from the repository root. The file
    # framework/tools/Analyzer.SilentCatch.psm1 describes the rule.

    IncludeDefaultRules = $true
    CustomRulePath = @('framework/tools/Analyzer.SilentCatch.psm1')

    Rules = @{
        PSUseBOMForUnicodeEncodedFile = @{ Enable = $true }
    }
}
