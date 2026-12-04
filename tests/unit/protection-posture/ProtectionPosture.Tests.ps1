#Requires -Version 7.4
#Requires -Modules Pester

# the five functions of ProtectionPosture.psm1 (PIF-2 to PIF-6) and the one block of constants of the group. What it guards:
#   Read-PostureBaseline reads the committed baseline into { id, version, settings, checks } and throws BaselineInvalid (a typed error that repeats no
#   path and no value) for a file that is missing, is not UTF-8 JSON or breaks posture-baseline.schema.json (every invalid case of the contract fixtures);
#   New-PostureFinding gives the severity, remediation and category of the baseline (the severity of a variant by its detail), caps a preview feature at
#   medium and never changes its input; Resolve-PostureOverride lowers a finding to info only for a valid override and records it, and rejects with the
#   first of the seven tokens of the override rules, at both boundaries, leaving the finding unchanged and adding one medium override-invalid finding;
#   Get-PostureGateDecision follows the case table written once below (the orchestrator's rule for block, the strict reading for pass) and names
#   every reason, code first; Get-ProtectionPosture assembles a posture report that takes each fact from its owning module and the items from the
#   inventory, refuses what the scope contract refuses, and, called on its own, builds a placeholder context, copies vaultIds and removes its folder;
#   the constants block holds the registry of the baseline schema, the reasons that Get-VaultFacts emits and the same Unknown facts and vault id pattern.
# az is never reached: the tests that run the stage mock the functions of the stage in the scope of the module, and every other test reads files only.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot '..' '..' 'protection-posture' 'fixtures' 'reader' 'ReaderTestSupport.ps1')
    $discoveryRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $baselineSchema = Get-Content -LiteralPath (Join-Path $discoveryRoot 'src' 'manifests' 'schema' 'posture-baseline.schema.json') -Raw | ConvertFrom-Json
    $script:CheckRow = @($baselineSchema.properties.checks.required | ForEach-Object { @{ Id = [string]$_ } })

    $script:InvalidBaselineRow = @((Get-Content -LiteralPath (Join-Path $discoveryRoot 'tests' 'protection-posture' 'fixtures' 'reader' 'schema' 'baseline.cases.json') -Raw | ConvertFrom-Json).invalid | ForEach-Object { @{ Name = [string]$_.name } })
    $script:ValidBaselineRow = @((Get-Content -LiteralPath (Join-Path $discoveryRoot 'tests' 'protection-posture' 'fixtures' 'reader' 'schema' 'baseline.cases.json') -Raw | ConvertFrom-Json).valid | ForEach-Object { @{ Name = [string]$_.name } })

    # The detail that a module passes for a variant of a check, and the severity that the baseline gives it.
    $script:VariantRow = @(
        @{ Check = 'vault-immutability.state'; Detail = 'Disabled'; Severity = 'high' }
        @{ Check = 'vault-immutability.state'; Detail = 'Unlocked'; Severity = 'medium' }
        @{ Check = 'vault-immutability.state'; Detail = 'unlocked'; Severity = 'medium' }
        @{ Check = 'vault-immutability.state'; Detail = 'Locked'; Severity = 'high' }
        @{ Check = 'vault-resource-guard.isolation'; Detail = 'same-subscription'; Severity = 'medium' }
        @{ Check = 'vault-resource-guard.isolation'; Detail = 'unknown'; Severity = 'info' }
        @{ Check = 'vault-soft-delete.state'; Detail = 'Off'; Severity = 'high' }
        @{ Check = 'vault-soft-delete.state'; Detail = 'On'; Severity = 'low' }
        @{ Check = 'vault-network.restore-path'; Detail = 'non-vm-item'; Severity = 'high' }
        @{ Check = 'vault-network.restore-path'; Detail = 'vm-items-only'; Severity = 'low' }
        @{ Check = 'vault-network.public-access'; Detail = 'Enabled'; Severity = 'low' }
    )

    # A preview feature never gates: critical and high are capped at medium, every lower severity stays.
    $script:PreviewRow = @(
        @{ Severity = 'critical'; Expected = 'medium' }
        @{ Severity = 'high'; Expected = 'medium' }
        @{ Severity = 'medium'; Expected = 'medium' }
        @{ Severity = 'low'; Expected = 'low' }
        @{ Severity = 'info'; Expected = 'info' }
    )

    $script:ValidTimestampRow = @(
        @{ Case = 'a string of the strict form'; Kind = 'text'; Value = '2026-11-01T08:00:00Z' }
        @{ Case = 'a datetime of kind Utc'; Kind = 'utc'; Value = '2026-11-01T08:00:00Z' }
        @{ Case = 'a datetime of kind Local (what ConvertFrom-Json gives)'; Kind = 'local'; Value = '2026-11-01T08:00:00Z' }
        @{ Case = 'a datetimeoffset'; Kind = 'offset'; Value = '2026-11-01T08:00:00Z' }
    )
    $script:BadTimestampRow = @(
        @{ Case = 'a date with no time'; Kind = 'text'; Value = '2026-11-01' }
        @{ Case = 'an offset of +00:00'; Kind = 'text'; Value = '2026-11-01T08:00:00+00:00' }
        @{ Case = 'a fraction of a second'; Kind = 'text'; Value = '2026-11-01T08:00:00.5Z' }
        @{ Case = 'a lower case z'; Kind = 'text'; Value = '2026-11-01T08:00:00z' }
        @{ Case = 'a lower case t'; Kind = 'text'; Value = '2026-11-01t08:00:00Z' }
        @{ Case = 'a trailing line feed'; Kind = 'text'; Value = "2026-11-01T08:00:00Z`n" }
        @{ Case = 'a leading space'; Kind = 'text'; Value = ' 2026-11-01T08:00:00Z' }
        @{ Case = 'the word yesterday'; Kind = 'text'; Value = 'yesterday' }
        @{ Case = 'a month of 13'; Kind = 'text'; Value = '2026-13-01T08:00:00Z' }
        @{ Case = 'an hour of 24'; Kind = 'text'; Value = '2026-11-01T24:00:00Z' }
        @{ Case = 'a number'; Kind = 'number'; Value = '12345' }
        @{ Case = 'a datetime of kind Unspecified'; Kind = 'unspecified'; Value = '2026-11-01T08:00:00Z' }
        @{ Case = 'a datetime with a fraction'; Kind = 'fraction'; Value = '2026-11-01T08:00:00Z' }
    )
    $script:BadVaultRow = @(
        @{ Case = 'a vault name'; Vault = 'rsv-main' }
        @{ Case = 'a subscription id'; Vault = '/subscriptions/00000000-0000-0000-0000-000000000001' }
        @{ Case = 'a storage account'; Vault = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-a/providers/Microsoft.Storage/storageAccounts/sta' }
        @{ Case = 'two stars'; Vault = '**' }
        @{ Case = 'a star with a space'; Vault = ' * ' }
        @{ Case = 'an id with a trailing line feed'; Vault = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults/rsv-a`n" }
        @{ Case = 'an id with a quote'; Vault = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults/rsv'a" }
    )
    $script:MissingMemberRow = @('checkId', 'vaultId', 'reason', 'approvedBy', 'approvedAtUtc', 'expiresUtc') | ForEach-Object { @{ Member = $_ } }
    $script:BlankValueRow = @(
        @{ Case = 'an empty text'; Blank = '' }
        @{ Case = 'a space'; Blank = ' ' }
        @{ Case = 'a tab and a line feed'; Blank = "`t`n" }
    )
    $script:UnknownCheckRow = @(
        @{ Check = 'vault-immutability.statee' }
        @{ Check = 'VAULT-IMMUTABILITY.STATE' }
        @{ Check = 'vault-immutability' }
        @{ Check = 'override-invalid' }
        @{ Check = 'everything' }
    )
    # What the two limits do on both sides. Now is 2026-11-10T12:00:00Z in every row.
    $script:BoundaryRow = @(
        @{ Case = 'approved exactly now'; Approved = '2026-11-10T12:00:00Z'; Expires = '2026-12-01T00:00:00Z'; Token = '' }
        @{ Case = 'approved one second from now'; Approved = '2026-11-10T12:00:01Z'; Expires = '2026-12-01T00:00:00Z'; Token = 'approved-in-future' }
        @{ Case = 'exactly 90 days'; Approved = '2026-11-01T00:00:00Z'; Expires = '2027-01-30T00:00:00Z'; Token = '' }
        @{ Case = '90 days and one second'; Approved = '2026-11-01T00:00:00Z'; Expires = '2027-01-30T00:00:01Z'; Token = 'over-90-days' }
        @{ Case = 'expiry one second from now'; Approved = '2026-10-20T00:00:00Z'; Expires = '2026-11-10T12:00:01Z'; Token = '' }
        @{ Case = 'expiry exactly now'; Approved = '2026-10-20T00:00:00Z'; Expires = '2026-11-10T12:00:00Z'; Token = 'expired' }
        @{ Case = 'expiry one second ago'; Approved = '2026-10-20T00:00:00Z'; Expires = '2026-11-10T11:59:59Z'; Token = 'expired' }
        @{ Case = 'expiry before approval'; Approved = '2026-11-01T00:00:00Z'; Expires = '2026-10-20T00:00:00Z'; Token = 'expired' }
    )
    # The first token that fires wins, in the order of the override rules.
    $script:OrderRow = @(
        @{ Case = 'a bad timestamp and a bad vault'; Set = @{ approvedAtUtc = 'yesterday'; vaultId = 'rsv-main' }; Token = 'bad-timestamp' }
        @{ Case = 'a missing member and a bad timestamp'; Set = @{ approvedAtUtc = 'yesterday'; reason = '' }; Token = 'missing-member' }
        @{ Case = 'a bad vault and an unknown check'; Set = @{ vaultId = 'rsv-main'; checkId = 'everything' }; Token = 'bad-vault' }
        @{ Case = 'an unknown check and an approval in the future'; Set = @{ checkId = 'everything'; approvedAtUtc = '2026-11-11T00:00:00Z'; expiresUtc = '2026-12-01T00:00:00Z' }; Token = 'unknown-check' }
        @{ Case = 'an approval in the future and an expiry more than 90 days later'; Set = @{ approvedAtUtc = '2026-11-11T00:00:00Z'; expiresUtc = '2027-12-01T00:00:00Z' }; Token = 'approved-in-future' }
        @{ Case = 'more than 90 days and expired'; Set = @{ approvedAtUtc = '2026-01-01T00:00:00Z'; expiresUtc = '2026-06-01T00:00:00Z' }; Token = 'over-90-days' }
    )

    # The gate table, once. Results: Id, Mode, Required, State and the severities of the findings of each module; Profile: the rows of the manifest
    # (when a module has none, its own stamped mode and required count); Applied: the check ids of the applied overrides of the artifacts.
    $m = { param($Id, $Mode, $Required, $State, $Severity) @{ Id = $Id; Mode = $Mode; Required = $Required; State = $State; Severity = $Severity } }
    $script:GateRow = @(
        @{ Case = 'a clean module that is fully covered'; Result = @(& $m 'vault-cmk' 'advisory' $false 'complete' @()); Profile = @(); Applied = @(); Decision = 'pass'; Reason = @() }
        @{ Case = 'findings of severity info alone'; Result = @(& $m 'vault-cmk' 'advisory' $false 'complete' @('info', 'info')); Profile = @(); Applied = @(); Decision = 'pass'; Reason = @() }
        @{ Case = 'an advisory finding of severity low'; Result = @(& $m 'vault-cmk' 'advisory' $false 'complete' @('low')); Profile = @(); Applied = @(); Decision = 'warn'; Reason = @('advisory-finding:vault-cmk') }
        @{ Case = 'an advisory finding of severity medium'; Result = @(& $m 'vault-cmk' 'advisory' $false 'complete' @('medium')); Profile = @(); Applied = @(); Decision = 'warn'; Reason = @('advisory-finding:vault-cmk') }
        @{ Case = 'an advisory finding of severity high never blocks'; Result = @(& $m 'vault-cmk' 'advisory' $false 'complete' @('high')); Profile = @(); Applied = @(); Decision = 'warn'; Reason = @('advisory-finding:vault-cmk') }
        @{ Case = 'an advisory finding of severity critical never blocks'; Result = @(& $m 'vault-cmk' 'advisory' $false 'complete' @('critical')); Profile = @(); Applied = @(); Decision = 'warn'; Reason = @('advisory-finding:vault-cmk') }
        @{ Case = 'a gate module with a high finding'; Result = @(& $m 'vault-immutability' 'gate' $false 'complete' @('high')); Profile = @(); Applied = @(); Decision = 'block'; Reason = @('gate-finding:vault-immutability') }
        @{ Case = 'a gate module with a critical finding'; Result = @(& $m 'vault-immutability' 'gate' $false 'complete' @('critical', 'info')); Profile = @(); Applied = @(); Decision = 'block'; Reason = @('gate-finding:vault-immutability') }
        @{ Case = 'a gate module with only a medium finding'; Result = @(& $m 'vault-immutability' 'gate' $false 'complete' @('medium')); Profile = @(); Applied = @(); Decision = 'warn'; Reason = @('advisory-finding:vault-immutability') }
        @{ Case = 'the same module with a high finding in advisory mode'; Result = @(& $m 'vault-immutability' 'advisory' $false 'complete' @('high')); Profile = @(); Applied = @(); Decision = 'warn'; Reason = @('advisory-finding:vault-immutability') }
        @{ Case = 'a required gate module that is partial'; Result = @(& $m 'vault-network' 'gate' $true 'partial' @()); Profile = @(); Applied = @(); Decision = 'block'; Reason = @('required-incomplete:vault-network') }
        @{ Case = 'a required gate module that is skipped'; Result = @(& $m 'vault-network' 'gate' $true 'skipped' @()); Profile = @(); Applied = @(); Decision = 'block'; Reason = @('required-incomplete:vault-network') }
        @{ Case = 'a required gate module that is unavailable (a denied read)'; Result = @(& $m 'vault-network' 'gate' $true 'unavailable' @()); Profile = @(); Applied = @(); Decision = 'block'; Reason = @('required-incomplete:vault-network') }
        @{ Case = 'a required gate module that is not applicable'; Result = @(& $m 'vault-network' 'gate' $true 'not-applicable' @()); Profile = @(); Applied = @(); Decision = 'pass'; Reason = @() }
        @{ Case = 'a required gate module that is complete'; Result = @(& $m 'vault-network' 'gate' $true 'complete' @()); Profile = @(); Applied = @(); Decision = 'pass'; Reason = @() }
        @{ Case = 'a required advisory module that is partial never blocks (the orchestrator reads mode first)'; Result = @(& $m 'vault-network' 'advisory' $true 'partial' @()); Profile = @(); Applied = @(); Decision = 'warn'; Reason = @('coverage-incomplete:vault-network') }
        @{ Case = 'an advisory module that is partial'; Result = @(& $m 'vault-network' 'advisory' $false 'partial' @()); Profile = @(); Applied = @(); Decision = 'warn'; Reason = @('coverage-incomplete:vault-network') }
        @{ Case = 'an advisory module that is unavailable'; Result = @(& $m 'vault-network' 'advisory' $false 'unavailable' @()); Profile = @(); Applied = @(); Decision = 'warn'; Reason = @('coverage-incomplete:vault-network') }
        @{ Case = 'an advisory module that is skipped'; Result = @(& $m 'vault-network' 'advisory' $false 'skipped' @()); Profile = @(); Applied = @(); Decision = 'warn'; Reason = @('coverage-incomplete:vault-network') }
        @{ Case = 'an advisory module that is not applicable'; Result = @(& $m 'vault-network' 'advisory' $false 'not-applicable' @()); Profile = @(); Applied = @(); Decision = 'pass'; Reason = @() }
        @{ Case = 'a gate module that is not required and partial'; Result = @(& $m 'vault-network' 'gate' $false 'partial' @()); Profile = @(); Applied = @(); Decision = 'warn'; Reason = @('coverage-incomplete:vault-network') }
        @{ Case = 'a valid override on a clean module'; Result = @(& $m 'vault-immutability' 'gate' $false 'complete' @('info')); Profile = @(); Applied = @('vault-immutability.state'); Decision = 'warn'; Reason = @('override:vault-immutability.state') }
        @{ Case = 'two overrides'; Result = @(& $m 'vault-immutability' 'advisory' $false 'complete' @()); Profile = @(); Applied = @('vault-immutability.state', 'vault-immutability.duration'); Decision = 'warn'; Reason = @('override:vault-immutability.state', 'override:vault-immutability.duration') }
        @{ Case = 'an override beside a block'; Result = @(& $m 'vault-immutability' 'gate' $false 'complete' @('high')); Profile = @(); Applied = @('vault-soft-delete.state'); Decision = 'block'; Reason = @('gate-finding:vault-immutability', 'override:vault-soft-delete.state') }
        @{ Case = 'no module ran'; Result = @(); Profile = @(); Applied = @(); Decision = 'warn'; Reason = @('no-module-ran') }
        @{ Case = 'no module ran and an override is listed'; Result = @(); Profile = @(); Applied = @('vault-immutability.state'); Decision = 'warn'; Reason = @('no-module-ran') }
        @{ Case = 'a gate module that fails both ways'; Result = @(& $m 'vault-network' 'gate' $true 'partial' @('high')); Profile = @(); Applied = @(); Decision = 'block'; Reason = @('gate-finding:vault-network', 'required-incomplete:vault-network') }
        @{ Case = 'two modules, in module id order whatever the order given'; Result = @((& $m 'vault-soft-delete' 'gate' $false 'complete' @('high')), (& $m 'vault-immutability' 'gate' $true 'partial' @())); Profile = @(); Applied = @(); Decision = 'block'; Reason = @('required-incomplete:vault-immutability', 'gate-finding:vault-soft-delete') }
        @{ Case = 'the block reasons come before the warnings of other modules'; Result = @((& $m 'air-gap-pattern' 'advisory' $false 'partial' @('low')), (& $m 'vault-immutability' 'gate' $false 'complete' @('critical'))); Profile = @(); Applied = @(); Decision = 'block'; Reason = @('gate-finding:vault-immutability', 'advisory-finding:air-gap-pattern', 'coverage-incomplete:air-gap-pattern') }
        @{ Case = 'a blocked module gives no warning of its own'; Result = @(& $m 'vault-network' 'gate' $false 'complete' @('high', 'low')); Profile = @(); Applied = @(); Decision = 'block'; Reason = @('gate-finding:vault-network') }
        @{ Case = 'a module that has a finding and a gap says both'; Result = @(& $m 'vault-cmk' 'advisory' $false 'partial' @('low')); Profile = @(); Applied = @(); Decision = 'warn'; Reason = @('advisory-finding:vault-cmk', 'coverage-incomplete:vault-cmk') }
        @{ Case = 'the profile row says gate and required where the result says advisory'; Result = @(& $m 'vault-network' 'advisory' $false 'partial' @()); Profile = @(@{ Id = 'vault-network'; Mode = 'gate'; Required = $true }); Applied = @(); Decision = 'block'; Reason = @('required-incomplete:vault-network') }
        @{ Case = 'the profile row says advisory where the result says gate'; Result = @(& $m 'vault-network' 'gate' $true 'partial' @('high')); Profile = @(@{ Id = 'vault-network'; Mode = 'advisory'; Required = $false }); Applied = @(); Decision = 'warn'; Reason = @('advisory-finding:vault-network', 'coverage-incomplete:vault-network') }
        @{ Case = 'a profile that names another module changes nothing'; Result = @(& $m 'vault-network' 'gate' $false 'complete' @('high')); Profile = @(@{ Id = 'vault-cmk'; Mode = 'advisory'; Required = $false }); Applied = @(); Decision = 'block'; Reason = @('gate-finding:vault-network') }
        @{ Case = 'a required gate module with weight 0 that is partial'; Result = @(& $m 'vault-immutability' 'gate' $true 'partial' @()); Profile = @(@{ Id = 'vault-immutability'; Mode = 'gate'; Required = $true; Weight = 0 }); Applied = @(); Decision = 'block'; Reason = @('required-incomplete:vault-immutability') }
        @{ Case = 'a preview-region finding capped at medium in a gate module'; Result = @(& $m 'vault-soft-delete' 'gate' $false 'complete' @('medium')); Profile = @(); Applied = @(); Decision = 'warn'; Reason = @('advisory-finding:vault-soft-delete') }
    )
    $script:MalformedGateRow = @(
        @{ Case = 'a result with no module id'; Result = @([pscustomobject]@{ mode = 'advisory'; required = $false; coverage = [pscustomobject]@{ state = 'complete' }; findings = @() }) }
        @{ Case = 'a coverage state that is not one of the five'; Result = @([pscustomobject]@{ module = [pscustomobject]@{ id = 'vault-cmk' }; mode = 'advisory'; required = $false; coverage = [pscustomobject]@{ state = 'done' }; findings = @() }) }
        @{ Case = 'a finding with a severity that is not one of the five'; Result = @([pscustomobject]@{ module = [pscustomobject]@{ id = 'vault-cmk' }; mode = 'advisory'; required = $false; coverage = [pscustomobject]@{ state = 'complete' }; findings = @([pscustomobject]@{ severity = 'urgent' }) }) }
        @{ Case = 'a finding with no severity'; Result = @([pscustomobject]@{ module = [pscustomobject]@{ id = 'vault-cmk' }; mode = 'advisory'; required = $false; coverage = [pscustomobject]@{ state = 'complete' }; findings = @([pscustomobject]@{ id = 'x' }) }) }
        @{ Case = 'a result with no coverage'; Result = @([pscustomobject]@{ module = [pscustomobject]@{ id = 'vault-cmk' }; mode = 'advisory'; required = $false; findings = @() }) }
        @{ Case = 'a result that is a text'; Result = @('vault-cmk') }
    )

    $script:ScopeProblemRow = @(
        @{ Case = 'no subscription id'; Scope = [pscustomobject]@{ sourceCellRg = 'rg-a' } }
        @{ Case = 'a subscription id that is not a GUID'; Scope = [pscustomobject]@{ subscriptionId = 'not-a-subscription' } }
        @{ Case = 'a subscription id with a trailing line feed'; Scope = [pscustomobject]@{ subscriptionId = "00000000-0000-0000-0000-000000000001`n" } }
        @{ Case = 'an unknown member'; Scope = [pscustomobject]@{ subscriptionId = '00000000-0000-0000-0000-000000000001'; tenantId = 'x' } }
        @{ Case = 'the placeholder twin group as source group'; Scope = [pscustomobject]@{ subscriptionId = '00000000-0000-0000-0000-000000000001'; sourceCellRg = 'posture-no-twin' } }
        @{ Case = 'the placeholder twin group in another case'; Scope = [pscustomobject]@{ subscriptionId = '00000000-0000-0000-0000-000000000001'; sourceCellRg = 'Posture-No-Twin' } }
        @{ Case = 'a source group that is not text'; Scope = [pscustomobject]@{ subscriptionId = '00000000-0000-0000-0000-000000000001'; sourceCellRg = 5 } }
        @{ Case = 'vault ids that are one text'; Scope = [pscustomobject]@{ subscriptionId = '00000000-0000-0000-0000-000000000001'; vaultIds = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults/rsv-a' } }
        @{ Case = 'a vault id that is not an id'; Scope = [pscustomobject]@{ subscriptionId = '00000000-0000-0000-0000-000000000001'; vaultIds = @('rsv-a') } }
        @{ Case = 'a scope that is a hashtable of the wrong member'; Scope = [pscustomobject]@{ SubscriptionID = '00000000-0000-0000-0000-000000000001'; extra = 1 } }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'protection-posture' '_common.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'protection-posture' 'fixtures' 'reader' 'ReaderTestSupport.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'fixtures' 'rbac' 'RbacTestSupport.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:PosturePath = Join-Path $script:LibDir 'ProtectionPosture.psm1'
    $script:BaselinePath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'posture-baselines' 'forge-protection-baseline.json'
    $script:ReportSchemaText = Read-ReaderText -Path (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'protection-posture.schema.json')
    $script:ArtifactSchemaText = Read-ReaderText -Path (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'posture-module-artifact.schema.json')
    $script:BaselineCases = Get-ReaderCaseSet -RepoRoot $script:RepoRoot -CasePath (Join-Path $script:RepoRoot 'tests' 'protection-posture' 'fixtures' 'reader' 'schema' 'baseline.cases.json')

    $script:Sub = '00000000-0000-0000-0000-000000000001'
    $script:VaultA = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults/rsv-a'
    $script:VaultB = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-b/providers/Microsoft.DataProtection/backupVaults/bv-b'
    $script:VaultC = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-c/providers/Microsoft.RecoveryServices/vaults/rsv-c'
    $script:Now = [datetime]::new(2026, 11, 10, 12, 0, 0, [System.DateTimeKind]::Utc)

    $script:ModuleNameBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:ModuleState = Get-PostureModuleState
    # No -Force after a Mock exists: a forced import would discard the mock.
    Import-Module (Join-Path $script:LibDir 'StageModule.Common.psm1')
    Import-Module $script:PosturePath

    function Read-Baseline { Read-PostureBaseline -Path $script:BaselinePath }

    # A module that ProtectionPosture imported is in its own scope, so Get-Module finds it only with -All.
    function Get-LoadedModule { param([string]$Name) @(Get-Module -Name $Name -All)[0] }

    function New-TestVault {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$Id = $script:VaultA)
        [pscustomobject]@{ id = $Id; name = ($Id -replace '^.*/', ''); type = 'Microsoft.RecoveryServices/vaults'; location = 'westus'; subscriptionId = $script:Sub; facts = [pscustomobject]@{}; readErrors = @() }
    }

    function New-TestFinding {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$Id = 'vault-immutability.state', [string]$Severity = 'high', [string]$Resource = $script:VaultA, [string]$Category = 'posture')
        [pscustomobject][ordered]@{ id = $Id; severity = $Severity; category = $Category; title = "title of $Id"; resourceRef = $Resource; remediation = 'See https://learn.microsoft.com/en-us/azure/backup/backup-overview' }
    }

    function New-TestOverride {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([hashtable]$Set = @{}, [string[]]$Remove = @())
        $members = [ordered]@{
            checkId       = 'vault-immutability.state'
            vaultId       = '*'
            reason        = 'The retention is settled in the next change window'
            approvedBy    = 'owner-example'
            approvedAtUtc = '2026-11-01T08:00:00Z'
            expiresUtc    = '2026-11-30T08:00:00Z'
        }
        foreach ($key in $Set.Keys) { $members[$key] = $Set[$key] }
        foreach ($name in $Remove) { $members.Remove($name) }
        [pscustomobject]$members
    }

    function ConvertTo-TimestampValue {
        param([string]$Kind, [string]$Value)
        switch ($Kind) {
            'text' { $Value }
            'number' { [long]$Value }
            'utc' { [datetime]::new(2026, 11, 1, 8, 0, 0, [System.DateTimeKind]::Utc) }
            'local' { [datetime]::new(2026, 11, 1, 8, 0, 0, [System.DateTimeKind]::Utc).ToLocalTime() }
            'offset' { [datetimeoffset]::new(2026, 11, 1, 10, 0, 0, [timespan]::FromHours(2)) }
            'unspecified' { [datetime]::new(2026, 11, 1, 8, 0, 0, [System.DateTimeKind]::Unspecified) }
            'fraction' { [datetime]::new(2026, 11, 1, 8, 0, 0, [System.DateTimeKind]::Utc).AddMilliseconds(500) }
        }
    }

    function New-GateResult {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([hashtable]$Spec)
        [pscustomobject]@{
            module   = [pscustomobject]@{ id = $Spec.Id }
            mode     = $Spec.Mode
            required = [bool]$Spec.Required
            coverage = [pscustomobject]@{ state = $Spec.State }
            findings = @($Spec.Severity | ForEach-Object { [pscustomobject]@{ id = 'x.y'; severity = $_ } })
        }
    }

    function New-GateProfileRow {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([hashtable]$Spec)
        $row = [ordered]@{ id = $Spec.Id; stage = 'protect'; enabled = $true; mode = $Spec.Mode; required = [bool]$Spec.Required }
        if ($Spec.ContainsKey('Weight')) { $row['weight'] = $Spec.Weight }
        [pscustomobject]$row
    }

    function Get-Property { param([object]$Object, [string]$Name) $Object.PSObject.Properties[$Name].Value }
}

AfterAll {
    Remove-ModuleLoadedSince -Before $script:ModuleNameBefore -RepoRoot $script:RepoRoot
    Remove-PostureOwnModule -State $script:ModuleState
}

Describe 'ProtectionPosture: what the module exports and holds' {
    It 'exports PIF-2 to PIF-6 and nothing else' {
        $module = Get-Module -Name ProtectionPosture
        (@($module.ExportedFunctions.Keys | Sort-Object) -join ',') | Should -BeExactly 'Get-PostureGateDecision,Get-ProtectionPosture,New-PostureFinding,Read-PostureBaseline,Resolve-PostureOverride'
        @($module.ExportedVariables.Keys) | Should -BeNullOrEmpty
        @($module.ExportedAliases.Keys) | Should -BeNullOrEmpty
    }

    It 'holds the check registry of the baseline schema, once, in the order of the registry' {
        $schema = Read-ReaderText -Path (Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'posture-baseline.schema.json') | ConvertFrom-Json
        $constants = & (Get-Module -Name ProtectionPosture) { , @($script:CheckId) }
        ($constants -join '|') | Should -BeExactly (@($schema.properties.checks.required) -join '|')
        @($constants).Count | Should -Be 23
        $constants | Should -Not -Contain 'override-invalid'
    }

    It 'holds every reason that Get-VaultFacts emits, and the states, severities, decisions and tokens of the contract' {
        $reason = & (Get-Module -Name ProtectionPosture) { , @($script:CoverageReason) }
        foreach ($emitted in 'rbac', 'timeout', 'engine-error', 'no-vaults-found', 'vault-limit') { $reason | Should -Contain $emitted }
        foreach ($listed in 'no-vaults-found', 'provider-not-azure-backup', 'vault-limit', 'drill-history-unattributed', 'baseline-invalid', 'rbac', 'customer-config', 'timeout', 'engine-error', 'region') { $reason | Should -Contain $listed }
        $facts = Get-LoadedModule -Name VaultFacts
        $facts | Should -Not -BeNullOrEmpty -Because 'ProtectionPosture imports the reader of the vault facts'
        $vaultReason = & $facts { , @($script:ReasonRbac, $script:ReasonTimeout, $script:ReasonEngineError, $script:ReasonNoVaults, $script:ReasonVaultLimit) }
        foreach ($emitted in $vaultReason) { $reason | Should -Contain $emitted }
        (& (Get-Module -Name ProtectionPosture) { $script:Severity -join '|' }) | Should -BeExactly 'critical|high|medium|low|info'
        (& (Get-Module -Name ProtectionPosture) { $script:GateDecision -join '|' }) | Should -BeExactly 'pass|warn|block'
        (& (Get-Module -Name ProtectionPosture) { $script:CoverageState -join '|' }) | Should -BeExactly 'complete|partial|skipped|unavailable|not-applicable'
        (& (Get-Module -Name ProtectionPosture) { $script:OverrideReason -join '|' }) | Should -BeExactly 'missing-member|bad-timestamp|bad-vault|unknown-check|approved-in-future|over-90-days|expired'
        (& (Get-Module -Name ProtectionPosture) { $script:OverrideInvalidId }) | Should -BeExactly 'override-invalid'
    }

    It 'changes case only with the invariant culture: no ToLower or ToUpper, which follow the culture of the process' {
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:PosturePath, [ref]$tokens, [ref]$parseErrors)
        @($parseErrors) | Should -BeNullOrEmpty
        $found = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Member.Value -cin @('ToLower', 'ToUpper') }, $true))
        $found.Count | Should -Be 0 -Because 'a Turkish capital I would not become an i'
    }

    It 'the Unknown facts of the two modules are the same text' {
        $mine = & (Get-Module -Name ProtectionPosture) { Get-UnknownFactSet }
        $theirs = & (Get-LoadedModule -Name VaultFacts) { New-UnknownFactSet }
        Get-ReaderCanonicalJson -Value ([pscustomobject]$mine) | Should -BeExactly (Get-ReaderCanonicalJson -Value ([pscustomobject]$theirs))
    }

    It 'the vault id pattern of the two modules accepts and refuses the same ids' -ForEach @(
        @{ Id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults/rsv-a' }
        @{ Id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourcegroups/rg-a/providers/microsoft.dataprotection/backupvaults/bv-b' }
        @{ Id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults/r' }
        @{ Id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults/rsv-a/backupPolicies/p' }
        @{ Id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-a/providers/Microsoft.Storage/storageAccounts/sta' }
        @{ Id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg a/providers/Microsoft.RecoveryServices/vaults/rsv-a' }
        @{ Id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults/rsv-a`n" }
        @{ Id = '/subscriptions/not-a-guid/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults/rsv-a' }
        @{ Id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults/rsv_a' }
        @{ Id = '*' }
    ) {
        $mine = & (Get-Module -Name ProtectionPosture) { param($Id) Test-PostureVaultId -Id $Id } $Id
        $theirs = & (Get-LoadedModule -Name VaultFacts) { param($Id) $null -ne (ConvertTo-VaultIdPart -Id $Id) } $Id
        $mine | Should -Be $theirs
    }
}

Describe 'Read-PostureBaseline (PIF-2)' {
    It 'reads the committed baseline into id, version, settings and the 23 checks' {
        $baseline = Read-Baseline
        $baseline | Should -BeOfType [pscustomobject]
        @($baseline.PSObject.Properties.Name) | Should -Be @('id', 'version', 'settings', 'checks')
        $baseline.id | Should -BeExactly 'forge-protection-baseline'
        $baseline.version | Should -BeExactly '1.0.0'
        $baseline.settings.minimumSoftDeleteRetentionDays | Should -Be 14
        $baseline.settings.requireCustomerManagedKey | Should -BeFalse
        @($baseline.checks.Keys).Count | Should -Be 23
        $baseline.checks['vault-immutability.state'].severity | Should -BeExactly 'high'
        $baseline.checks['vault-immutability.state'].severityByDetail['Unlocked'] | Should -BeExactly 'medium'
        $baseline.checks['vault-immutability.state'].severityByDetail['unlocked'] | Should -BeExactly 'medium'
        $baseline.checks['vault-immutability.duration'].severityByDetail.Count | Should -Be 1 -Because 'the one variant of the duration check is the not-evaluated note'
        $baseline.checks['vault-immutability.duration'].severityByDetail['not-evaluated'] | Should -BeExactly 'info'
        $baseline.checks['vault-immutability.duration'].severityByDetail['NOT-EVALUATED'] | Should -BeExactly 'info'
    }

    It 'gives each check its severity, title and remediation, and nothing else that a caller could take for a rule' {
        $baseline = Read-Baseline
        foreach ($id in $baseline.checks.Keys) {
            $entry = $baseline.checks[$id]
            $entry.severity | Should -BeIn @('critical', 'high', 'medium', 'low', 'info')
            $entry.title | Should -Not -BeNullOrEmpty
            $entry.remediation | Should -Match 'https://learn\.microsoft\.com/'
        }
    }

    It 'reads the valid case <Name> of the contract fixtures' -ForEach $script:ValidBaselineRow {
        $case = @($script:BaselineCases.Valid | Where-Object { $_.Name -ceq $Name })[0]
        $path = Join-Path $TestDrive 'valid-baseline.json'
        [System.IO.File]::WriteAllText($path, $case.Json, [System.Text.UTF8Encoding]::new($false))
        $baseline = Read-PostureBaseline -Path $path
        @($baseline.checks.Keys).Count | Should -Be 23
    }

    It 'throws BaselineInvalid for the invalid case <Name> of the contract fixtures' -ForEach $script:InvalidBaselineRow {
        $case = @($script:BaselineCases.Invalid | Where-Object { $_.Name -ceq $Name })[0]
        $path = Join-Path $TestDrive 'invalid-baseline.json'
        [System.IO.File]::WriteAllText($path, $case.Json, [System.Text.UTF8Encoding]::new($false))
        { Read-PostureBaseline -Path $path } | Should -Throw -ErrorId 'BaselineInvalid'
    }

    It 'throws BaselineInvalid for <Case>, with a message that repeats no path and no value' -ForEach @(
        @{ Case = 'a file that is not there'; Kind = 'missing' }
        @{ Case = 'a folder'; Kind = 'folder' }
        @{ Case = 'an empty file'; Kind = 'empty' }
        @{ Case = 'text that is not JSON'; Kind = 'text' }
        @{ Case = 'bytes that are not UTF-8'; Kind = 'bytes' }
        @{ Case = 'an empty object'; Kind = 'object' }
        @{ Case = 'a list'; Kind = 'list' }
    ) {
        $path = Join-Path $TestDrive ('secret-folder-' + $Kind + '.json')
        switch ($Kind) {
            'folder' { $null = New-Item -ItemType Directory -Path $path }
            'empty' { [System.IO.File]::WriteAllBytes($path, [byte[]]@()) }
            'text' { [System.IO.File]::WriteAllText($path, 'this is not json') }
            'bytes' { [System.IO.File]::WriteAllBytes($path, [byte[]]@(0x7B, 0xFF, 0xFE, 0x7D)) }
            'object' { [System.IO.File]::WriteAllText($path, '{}') }
            'list' { [System.IO.File]::WriteAllText($path, '[]') }
        }
        $thrown = $null
        try { $null = Read-PostureBaseline -Path $path } catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'BaselineInvalid'
        $thrown.Exception.Message | Should -Not -Match 'secret-folder'
        $thrown.Exception.Message | Should -Not -Match 'this is not json'
    }

    It 'a baseline with a check outside the constants block is refused even if a schema would let it through' {
        $text = Read-ReaderText -Path $script:BaselinePath
        $changed = $text.Replace('"vault-immutability.duration"', '"vault-immutability.durationx"')
        $path = Join-Path $TestDrive 'renamed-baseline.json'
        [System.IO.File]::WriteAllText($path, $changed, [System.Text.UTF8Encoding]::new($false))
        { Read-PostureBaseline -Path $path } | Should -Throw -ErrorId 'BaselineInvalid'
    }

    It 'refuses to judge by a schema that is missing, is not a schema or accepts an empty object: PostureSchemaInvalid, never a pass' -ForEach @(
        @{ Case = 'a schema that is missing'; Text = '' }
        @{ Case = 'a text that is not a schema'; Text = 'this is not json' }
        @{ Case = 'a schema that accepts an empty object'; Text = '{ "$schema": "https://json-schema.org/draft/2020-12/schema", "type": "object" }' }
    ) {
        $path = Join-Path $TestDrive ('lenient-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.schema.json')
        if ($Text.Length -gt 0) { [System.IO.File]::WriteAllText($path, $Text, [System.Text.UTF8Encoding]::new($false)) }
        $module = Get-Module -Name ProtectionPosture
        $saved = & $module { $script:BaselineSchemaPath }
        try {
            & $module { param($Path) $script:BaselineSchemaPath = $Path } $path
            { Read-PostureBaseline -Path $script:BaselinePath } | Should -Throw -ErrorId 'PostureSchemaInvalid'
        }
        finally { & $module { param($Path) $script:BaselineSchemaPath = $Path } $saved }
        { Read-PostureBaseline -Path $script:BaselinePath } | Should -Not -Throw -Because 'the real schema is back'
    }

    It 'answers the PIF-2 contract of Test-PostureInterface for the real function' {
        $row = @(Get-PostureInterface | Where-Object { $_.Id -ceq 'PIF-2' })
        $verdict = Test-PostureInterface -Interface $row -Sample @{ 'PIF-2' = @{ Argument = @{ Path = $script:BaselinePath } } }
        $verdict.Problem | Should -BeNullOrEmpty
        $verdict.Passed | Should -BeTrue
    }
}

Describe 'New-PostureFinding (PIF-3)' {
    BeforeAll { $script:Baseline = Read-Baseline }

    It 'gives the severity, title and remediation of the baseline for <Id>, the category of its module and a reference to the vault' -ForEach $script:CheckRow {
        $finding = New-PostureFinding -Check $Id -Vault (New-TestVault) -Baseline $script:Baseline
        $entry = $script:Baseline.checks[$Id]
        $finding.id | Should -BeExactly $Id
        $finding.severity | Should -BeExactly $entry.severity
        $finding.title | Should -BeExactly $entry.title
        $finding.remediation | Should -BeExactly $entry.remediation
        $finding.resourceRef | Should -BeExactly $script:VaultA
        $expectedCategory = if ($Id -cmatch '^(restore-readiness|recoverability-inventory)\.') { 'recovery' } else { 'posture' }
        $finding.category | Should -BeExactly $expectedCategory
    }

    It 'returns only the members of a stage-result finding' {
        $finding = New-PostureFinding -Check 'vault-cmk.key-choice' -Vault (New-TestVault) -Baseline $script:Baseline
        $allowed = @((Read-ReaderText -Path (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'stage-module-result.schema.json') | ConvertFrom-Json).'$defs'.finding.properties.PSObject.Properties.Name)
        foreach ($name in $finding.PSObject.Properties.Name) { $allowed | Should -Contain $name }
        foreach ($required in 'id', 'severity', 'category', 'title', 'remediation') { $finding.PSObject.Properties.Name | Should -Contain $required }
    }

    It 'the finding of <Check> with the detail <Detail> has the severity <Severity>' -ForEach $script:VariantRow {
        $finding = New-PostureFinding -Check $Check -Vault (New-TestVault) -Baseline $script:Baseline -Detail $Detail
        $finding.severity | Should -BeExactly $Severity
        $finding.title | Should -BeExactly ($script:Baseline.checks[$Check].title + ' (' + $Detail + ')')
    }

    It 'a detail that the baseline does not list keeps the default severity and says the detail in the title' {
        $finding = New-PostureFinding -Check 'vault-immutability.state' -Vault (New-TestVault) -Baseline $script:Baseline -Detail 'Sealed'
        $finding.severity | Should -BeExactly 'high'
        $finding.title | Should -Match '\(Sealed\)$'
    }

    It 'a blank detail is no detail, a detail is cleaned of control characters and cut at 80 characters' {
        $default = (New-PostureFinding -Check 'vault-immutability.state' -Vault (New-TestVault) -Baseline $script:Baseline).title
        (New-PostureFinding -Check 'vault-immutability.state' -Vault (New-TestVault) -Baseline $script:Baseline -Detail '   ').title | Should -BeExactly $default
        $dirty = (New-PostureFinding -Check 'vault-immutability.state' -Vault (New-TestVault) -Baseline $script:Baseline -Detail "  a`tb`nc  ").title
        $dirty | Should -BeExactly ($default + ' (a b c)')
        $long = (New-PostureFinding -Check 'vault-immutability.state' -Vault (New-TestVault) -Baseline $script:Baseline -Detail ('x' * 200)).title
        $long | Should -BeExactly ($default + ' (' + ('x' * 80) + ')')
    }

    It 'the preview switch caps a baseline severity of <Severity> at <Expected>' -ForEach $script:PreviewRow {
        $baseline = [pscustomobject]@{ id = 'x'; version = '1.0.0'; settings = [pscustomobject]@{}; checks = [ordered]@{ 'vault-soft-delete.state' = [pscustomobject]@{ severity = $Severity; title = 'A title'; remediation = 'See https://learn.microsoft.com/en-us/azure/backup/backup-overview' } } }
        (New-PostureFinding -Check 'vault-soft-delete.state' -Vault (New-TestVault) -Baseline $baseline -Preview).severity | Should -BeExactly $Expected
        (New-PostureFinding -Check 'vault-soft-delete.state' -Vault (New-TestVault) -Baseline $baseline).severity | Should -BeExactly $Severity
    }

    It 'the preview switch caps the severity of a variant too' {
        (New-PostureFinding -Check 'vault-soft-delete.state' -Vault (New-TestVault) -Baseline $script:Baseline -Detail 'Off' -Preview).severity | Should -BeExactly 'medium'
        (New-PostureFinding -Check 'vault-soft-delete.state' -Vault (New-TestVault) -Baseline $script:Baseline -Detail 'On' -Preview).severity | Should -BeExactly 'low'
    }

    It 'reads a baseline that was built by hand with a plain hashtable of variants' {
        $baseline = [pscustomobject]@{ id = 'x'; version = '1.0.0'; settings = [pscustomobject]@{}; checks = @{ 'vault-soft-delete.state' = [pscustomobject]@{ severity = 'high'; title = 'T'; remediation = 'See https://learn.microsoft.com/x'; severityByDetail = [pscustomobject]@{ Off = 'critical' } } } }
        (New-PostureFinding -Check 'vault-soft-delete.state' -Vault (New-TestVault) -Baseline $baseline -Detail 'off').severity | Should -BeExactly 'critical'
    }

    It 'refuses a check that is not in the baseline, with the typed error PostureArgumentInvalid that repeats no value' -ForEach @(
        @{ Check = 'vault-cmk.sentinel-value' }
        @{ Check = 'VAULT-CMK.KEY-CHOICE' }
        @{ Check = 'override-invalid' }
        @{ Check = '' }
    ) {
        $thrown = $null
        try { $null = New-PostureFinding -Check $Check -Vault (New-TestVault) -Baseline $script:Baseline } catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        if ($Check.Length -gt 0) { $thrown.FullyQualifiedErrorId | Should -BeExactly 'PostureArgumentInvalid' }
        $thrown.Exception.Message | Should -Not -Match 'sentinel-value'
    }

    It 'leaves out the reference of a vault that has no id, and never changes the baseline or the vault' {
        $vault = [pscustomobject]@{ name = 'no-id' }
        $before = $script:Baseline | ConvertTo-Json -Depth 10 -Compress
        $finding = New-PostureFinding -Check 'vault-cmk.key-choice' -Vault $vault -Baseline $script:Baseline
        $finding.PSObject.Properties['resourceRef'] | Should -BeNullOrEmpty
        ($script:Baseline | ConvertTo-Json -Depth 10 -Compress) | Should -BeExactly $before
        @($vault.PSObject.Properties.Name) | Should -Be @('name')
    }

    It 'returns a new object each time' {
        $one = New-PostureFinding -Check 'vault-cmk.key-choice' -Vault (New-TestVault) -Baseline $script:Baseline
        $two = New-PostureFinding -Check 'vault-cmk.key-choice' -Vault (New-TestVault) -Baseline $script:Baseline
        [object]::ReferenceEquals($one, $two) | Should -BeFalse
        $one.severity = 'info'
        $two.severity | Should -BeExactly 'medium'
    }

    It 'answers the PIF-3 contract of Test-PostureInterface for the real function' {
        $row = @(Get-PostureInterface | Where-Object { $_.Id -ceq 'PIF-3' })
        $verdict = Test-PostureInterface -Interface $row -Sample @{ 'PIF-3' = @{ Argument = @{ Check = 'vault-immutability.state'; Vault = (New-TestVault); Baseline = $script:Baseline } } }
        $verdict.Problem | Should -BeNullOrEmpty
        $verdict.Passed | Should -BeTrue
    }
}

Describe 'Resolve-PostureOverride (PIF-4)' {
    BeforeAll {
        function Get-ResolvedBy {
            param([object[]]$Finding, [object[]]$Override)
            Resolve-PostureOverride -Findings $Finding -Overrides $Override -NowUtc $script:Now
        }
    }

    It 'lowers the matching finding of every vault to info for an override of every vault, and records it' {
        $findings = @((New-TestFinding -Resource $script:VaultA), (New-TestFinding -Resource $script:VaultB -Severity 'medium'), (New-TestFinding -Id 'vault-soft-delete.state' -Resource $script:VaultA))
        $result = Get-ResolvedBy -Finding $findings -Override @(New-TestOverride)
        @($result.findings).Count | Should -Be 3
        @($result.findings | ForEach-Object { $_.severity }) | Should -Be @('info', 'info', 'high')
        @($result.applied).Count | Should -Be 1
        $result.applied[0].checkId | Should -BeExactly 'vault-immutability.state'
        $result.applied[0].vaultId | Should -BeExactly '*'
        $result.applied[0].reason | Should -BeExactly 'The retention is settled in the next change window'
        $result.applied[0].approvedBy | Should -BeExactly 'owner-example'
        $result.applied[0].approvedAtUtc | Should -BeExactly '2026-11-01T08:00:00Z'
        $result.applied[0].expiresUtc | Should -BeExactly '2026-11-30T08:00:00Z'
        $result.applied[0].lowered | Should -Be 2
        @($result.rejected).Count | Should -Be 0
    }

    It 'an override of one vault lowers the finding of that vault only, compared without regard to case' {
        $findings = @((New-TestFinding -Resource $script:VaultA), (New-TestFinding -Resource $script:VaultB))
        $result = Get-ResolvedBy -Finding $findings -Override @(New-TestOverride -Set @{ vaultId = $script:VaultA.ToUpperInvariant().Replace('/SUBSCRIPTIONS/', '/subscriptions/').Replace('RESOURCEGROUPS', 'resourceGroups').Replace('PROVIDERS', 'providers') })
        @($result.findings | ForEach-Object { $_.severity }) | Should -Be @('info', 'high')
        $result.applied[0].lowered | Should -Be 1
    }

    It 'an override that matches no finding is in neither list' -ForEach @(
        @{ Case = 'another check'; Set = @{ checkId = 'vault-soft-delete.state' } }
        @{ Case = 'another vault'; Set = @{ vaultId = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-z/providers/Microsoft.RecoveryServices/vaults/rsv-z' } }
    ) {
        $result = Get-ResolvedBy -Finding @(New-TestFinding) -Override @(New-TestOverride -Set $Set)
        @($result.findings | ForEach-Object { $_.severity }) | Should -Be @('high')
        @($result.applied).Count | Should -Be 0
        @($result.rejected).Count | Should -Be 0
    }

    It 'a finding that is already info is not lowered and the override is not applied' {
        $result = Get-ResolvedBy -Finding @(New-TestFinding -Severity 'info') -Override @(New-TestOverride)
        @($result.applied).Count | Should -Be 0
        @($result.findings).Count | Should -Be 1
    }

    It 'never changes what it was given' {
        $findings = @((New-TestFinding), (New-TestFinding -Resource $script:VaultB))
        $overrides = @((New-TestOverride), (New-TestOverride -Set @{ expiresUtc = '2026-11-01T00:00:00Z' }))
        $beforeFindings = $findings | ConvertTo-Json -Depth 8 -Compress
        $beforeOverrides = $overrides | ConvertTo-Json -Depth 8 -Compress
        $null = Get-ResolvedBy -Finding $findings -Override $overrides
        ($findings | ConvertTo-Json -Depth 8 -Compress) | Should -BeExactly $beforeFindings
        ($overrides | ConvertTo-Json -Depth 8 -Compress) | Should -BeExactly $beforeOverrides
    }

    It 'returns finding objects of its own, and keeps every member of a finding that it lowers' {
        $original = New-TestFinding
        $result = Get-ResolvedBy -Finding @($original) -Override @(New-TestOverride)
        [object]::ReferenceEquals($result.findings[0], $original) | Should -BeFalse
        $result.findings[0].id | Should -BeExactly $original.id
        $result.findings[0].title | Should -BeExactly $original.title
        $result.findings[0].resourceRef | Should -BeExactly $original.resourceRef
        $result.findings[0].remediation | Should -BeExactly $original.remediation
        $result.findings[0].category | Should -BeExactly 'posture'
    }

    It 'reads findings and overrides that are hashtables' {
        $finding = @{ id = 'vault-immutability.state'; severity = 'high'; category = 'posture'; title = 'T'; resourceRef = $script:VaultA }
        $override = @{ checkId = 'vault-immutability.state'; vaultId = '*'; reason = 'r'; approvedBy = 'b'; approvedAtUtc = '2026-11-01T08:00:00Z'; expiresUtc = '2026-11-30T08:00:00Z' }
        $result = Get-ResolvedBy -Finding @($finding) -Override @($override)
        @($result.findings | ForEach-Object { $_.severity }) | Should -Be @('info')
        @($result.applied).Count | Should -Be 1
    }

    It 'accepts <Case> as a timestamp' -ForEach $script:ValidTimestampRow {
        $value = ConvertTo-TimestampValue -Kind $Kind -Value $Value
        $override = New-TestOverride -Set @{ approvedAtUtc = $value }
        $result = Get-ResolvedBy -Finding @(New-TestFinding) -Override @($override)
        @($result.rejected).Count | Should -Be 0
        @($result.applied).Count | Should -Be 1
        $result.applied[0].approvedAtUtc | Should -BeExactly '2026-11-01T08:00:00Z'
    }

    It 'rejects <Case> as bad-timestamp, for the approval and for the expiry' -ForEach $script:BadTimestampRow {
        $value = ConvertTo-TimestampValue -Kind $Kind -Value $Value
        foreach ($member in 'approvedAtUtc', 'expiresUtc') {
            $result = Get-ResolvedBy -Finding @(New-TestFinding) -Override @(New-TestOverride -Set @{ $member = $value })
            @($result.rejected).Count | Should -Be 1
            $result.rejected[0].reason | Should -BeExactly 'bad-timestamp'
            @($result.applied).Count | Should -Be 0
        }
    }

    It 'rejects a missing <Member> as missing-member, and a null in its place, and never copies the approver' -ForEach $script:MissingMemberRow {
        foreach ($variant in 'absent', 'null') {
            $override = if ($variant -ceq 'absent') { New-TestOverride -Remove @($Member) } else { New-TestOverride -Set @{ $Member = $null } }
            $result = Get-ResolvedBy -Finding @(New-TestFinding) -Override @($override)
            @($result.rejected).Count | Should -Be 1
            $result.rejected[0].reason | Should -BeExactly 'missing-member'
            @($result.rejected[0].PSObject.Properties.Name) | Should -Be @('checkId', 'vaultId', 'reason')
            if ($Member -ceq 'checkId' -or $Member -ceq 'vaultId') { $result.rejected[0].$Member | Should -BeNullOrEmpty }
            ($result.rejected | ConvertTo-Json -Depth 5 -Compress) | Should -Not -Match 'owner-example'
        }
    }

    It 'rejects <Case> in the reason and in the approver as missing-member' -ForEach $script:BlankValueRow {
        foreach ($member in 'reason', 'approvedBy', 'checkId', 'vaultId') {
            $result = Get-ResolvedBy -Finding @(New-TestFinding) -Override @(New-TestOverride -Set @{ $member = $Blank })
            $result.rejected[0].reason | Should -BeExactly 'missing-member'
        }
    }

    It 'rejects a member that is not text as missing-member' {
        $result = Get-ResolvedBy -Finding @(New-TestFinding) -Override @(New-TestOverride -Set @{ reason = 12; approvedBy = $true })
        $result.rejected[0].reason | Should -BeExactly 'missing-member'
    }

    It 'rejects a null override as missing-member' {
        $result = Resolve-PostureOverride -Findings @(New-TestFinding) -Overrides @($null) -NowUtc $script:Now
        @($result.rejected).Count | Should -Be 1
        $result.rejected[0].reason | Should -BeExactly 'missing-member'
        $result.rejected[0].checkId | Should -BeNullOrEmpty
    }

    It 'rejects <Case> as the vault of an override as bad-vault' -ForEach $script:BadVaultRow {
        $result = Get-ResolvedBy -Finding @(New-TestFinding) -Override @(New-TestOverride -Set @{ vaultId = $Vault })
        $result.rejected[0].reason | Should -BeExactly 'bad-vault'
        @($result.applied).Count | Should -Be 0
    }

    It 'accepts the id of a Recovery Services vault and of a Backup vault as the vault of an override' -ForEach @(
        @{ Vault = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults/rsv-a' }
        @{ Vault = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-b/providers/Microsoft.DataProtection/backupVaults/bv-b' }
    ) {
        $result = Get-ResolvedBy -Finding @(New-TestFinding -Resource $Vault) -Override @(New-TestOverride -Set @{ vaultId = $Vault })
        @($result.rejected).Count | Should -Be 0
        @($result.applied).Count | Should -Be 1
    }

    It 'rejects the check <Check> as unknown-check, compared with the case of the registry' -ForEach $script:UnknownCheckRow {
        $result = Get-ResolvedBy -Finding @(New-TestFinding) -Override @(New-TestOverride -Set @{ checkId = $Check })
        $result.rejected[0].reason | Should -BeExactly 'unknown-check'
    }

    It 'meets <Case> with <Token>' -ForEach $script:BoundaryRow {
        $override = New-TestOverride -Set @{ approvedAtUtc = $Approved; expiresUtc = $Expires }
        $result = Get-ResolvedBy -Finding @(New-TestFinding) -Override @($override)
        if ($Token.Length -eq 0) {
            @($result.rejected).Count | Should -Be 0
            @($result.applied).Count | Should -Be 1
        }
        else {
            @($result.rejected).Count | Should -Be 1
            $result.rejected[0].reason | Should -BeExactly $Token
            @($result.applied).Count | Should -Be 0
        }
    }

    It 'reports the first token that fires for <Case>' -ForEach $script:OrderRow {
        $result = Get-ResolvedBy -Finding @(New-TestFinding) -Override @(New-TestOverride -Set $Set)
        $result.rejected[0].reason | Should -BeExactly $Token
    }

    It 'a rejected override leaves the finding unchanged and adds one medium override-invalid finding with the token in the title' {
        $finding = New-TestFinding
        $result = Get-ResolvedBy -Finding @($finding) -Override @(New-TestOverride -Set @{ expiresUtc = '2026-11-10T12:00:00Z'; vaultId = $script:VaultA })
        @($result.findings).Count | Should -Be 2
        $result.findings[0].severity | Should -BeExactly 'high'
        $added = $result.findings[1]
        $added.id | Should -BeExactly 'override-invalid'
        $added.severity | Should -BeExactly 'medium'
        $added.category | Should -BeExactly 'posture'
        $added.title | Should -Match 'expired'
        $added.resourceRef | Should -BeExactly $script:VaultA
        $added.remediation | Should -Not -BeNullOrEmpty
        @($result.rejected).Count | Should -Be 1
        $result.rejected[0].checkId | Should -BeExactly 'vault-immutability.state'
        $result.rejected[0].vaultId | Should -BeExactly $script:VaultA
    }

    It 'the override-invalid finding of an override for every vault, or for a vault that is not an id, has no resource reference' {
        $result = Get-ResolvedBy -Finding @() -Override @((New-TestOverride -Set @{ expiresUtc = '2026-11-01T00:00:00Z' }), (New-TestOverride -Set @{ vaultId = 'rsv-main' }))
        @($result.findings).Count | Should -Be 2
        foreach ($finding in $result.findings) { $finding.PSObject.Properties['resourceRef'] | Should -BeNullOrEmpty }
        @($result.rejected | ForEach-Object { $_.reason }) | Should -Be @('expired', 'bad-vault')
    }

    It 'one finding for each rejected override, after the original findings, in the order of the overrides' {
        $overrides = @((New-TestOverride -Set @{ checkId = 'everything' }), (New-TestOverride), (New-TestOverride -Remove @('reason')))
        $result = Get-ResolvedBy -Finding @((New-TestFinding), (New-TestFinding -Id 'vault-cmk.key-choice' -Severity 'medium')) -Override $overrides
        @($result.findings | ForEach-Object { $_.id }) | Should -Be @('vault-immutability.state', 'vault-cmk.key-choice', 'override-invalid', 'override-invalid')
        @($result.rejected | ForEach-Object { $_.reason }) | Should -Be @('unknown-check', 'missing-member')
        @($result.applied).Count | Should -Be 1
    }

    It 'the rejected record and the finding hold a cleaned, cut copy of what a caller wrote' {
        $result = Get-ResolvedBy -Finding @() -Override @(New-TestOverride -Set @{ checkId = ("bad`ncheck" + ('x' * 400)) })
        $result.rejected[0].checkId | Should -Not -Match '[\x00-\x1F]'
        $result.rejected[0].checkId.Length | Should -BeLessOrEqual 200
    }

    It 'uses the clock of the module when no time is given' {
        Mock Get-PostureNow -ModuleName ProtectionPosture -MockWith { [datetime]::new(2026, 11, 10, 12, 0, 0, [System.DateTimeKind]::Utc) }
        $result = Resolve-PostureOverride -Findings @(New-TestFinding) -Overrides @((New-TestOverride -Set @{ expiresUtc = '2026-11-10T12:00:00Z' }))
        $result.rejected[0].reason | Should -BeExactly 'expired'
        Should -Invoke Get-PostureNow -ModuleName ProtectionPosture -Times 1 -Exactly
    }

    It 'an empty list of findings and of overrides gives three empty lists' {
        $result = Resolve-PostureOverride -Findings @() -Overrides @()
        @($result.PSObject.Properties.Name) | Should -Be @('findings', 'applied', 'rejected')
        foreach ($name in 'findings', 'applied', 'rejected') { ($result.$name -is [System.Array]) | Should -BeTrue; @($result.$name).Count | Should -Be 0 }
    }

    It 'answers the PIF-4 contract of Test-PostureInterface for the real function' {
        $row = @(Get-PostureInterface | Where-Object { $_.Id -ceq 'PIF-4' })
        $verdict = Test-PostureInterface -Interface $row
        $verdict.Problem | Should -BeNullOrEmpty
        $verdict.Passed | Should -BeTrue
    }
}

Describe 'Get-PostureGateDecision (PIF-6)' {
    It 'decides <Case>: <Decision>' -ForEach $script:GateRow {
        $results = @($Result | ForEach-Object { New-GateResult -Spec $_ })
        $profileRows = @($Profile | ForEach-Object { New-GateProfileRow -Spec $_ })
        $applied = @($Applied | ForEach-Object { [pscustomobject]@{ checkId = $_ } })
        $verdict = Get-PostureGateDecision -Results $results -Profile $profileRows -Applied $applied
        $verdict.decision | Should -BeExactly $Decision
        ($verdict.reasons -join ' | ') | Should -BeExactly ($Reason -join ' | ')
        ($verdict.reasons -is [System.Array]) | Should -BeTrue
    }

    It 'returns decision and reasons, and nothing else' {
        $decision = Get-PostureGateDecision -Results @() -Profile @()
        @($decision.PSObject.Properties.Name) | Should -Be @('decision', 'reasons')
    }

    It 'refuses <Case> with PostureArgumentInvalid, because nothing is passed by default' -ForEach $script:MalformedGateRow {
        { Get-PostureGateDecision -Results $Result -Profile @() } | Should -Throw -ErrorId 'PostureArgumentInvalid'
    }

    It 'refuses an applied override with no check id' {
        $result = New-GateResult -Spec @{ Id = 'vault-cmk'; Mode = 'advisory'; Required = $false; State = 'complete'; Severity = @() }
        { Get-PostureGateDecision -Results @($result) -Profile @() -Applied @([pscustomobject]@{ vaultId = '*' }) } | Should -Throw -ErrorId 'PostureArgumentInvalid'
        { Get-PostureGateDecision -Results @($result) -Profile @() -Applied @($null) } | Should -Throw -ErrorId 'PostureArgumentInvalid'
    }

    It 'accepts the time that PIF-6 lists and reads no clock: the answer does not change' {
        $result = New-GateResult -Spec @{ Id = 'vault-cmk'; Mode = 'gate'; Required = $false; State = 'complete'; Severity = @('high') }
        $plain = Get-PostureGateDecision -Results @($result) -Profile @()
        $timed = Get-PostureGateDecision -Results @($result) -Profile @() -NowUtc ([datetime]::UtcNow.AddYears(5))
        ($timed | ConvertTo-Json -Compress) | Should -BeExactly ($plain | ConvertTo-Json -Compress)
    }

    It 'never changes what it was given, and gives the same answer for the same input' {
        $results = @((New-GateResult -Spec @{ Id = 'vault-b'; Mode = 'gate'; Required = $true; State = 'partial'; Severity = @('high') }), (New-GateResult -Spec @{ Id = 'vault-a'; Mode = 'advisory'; Required = $false; State = 'complete'; Severity = @('low') }))
        $before = $results | ConvertTo-Json -Depth 8 -Compress
        $first = Get-PostureGateDecision -Results $results -Profile @()
        $second = Get-PostureGateDecision -Results $results -Profile @()
        ($results | ConvertTo-Json -Depth 8 -Compress) | Should -BeExactly $before
        ($second | ConvertTo-Json -Compress) | Should -BeExactly ($first | ConvertTo-Json -Compress)
    }

    It 'reads the id of a legacy scan result from its engine member' {
        $legacy = [pscustomobject]@{ engine = [pscustomobject]@{ id = 'defender-posture' }; mode = 'gate'; required = $false; coverage = [pscustomobject]@{ state = 'complete' }; findings = @([pscustomobject]@{ severity = 'high' }) }
        (Get-PostureGateDecision -Results @($legacy) -Profile @()).reasons | Should -Be @('gate-finding:defender-posture')
    }

    It 'agrees with the gate of the orchestrator on block and pass for every row of the table' {
        $orchestrator = Get-LoadedModule -Name StageOrchestrator
        $orchestrator | Should -Not -BeNullOrEmpty -Because 'ProtectionPosture imports the orchestrator'
        $agree = 0
        foreach ($spec in @(
                @{ Spec = @(@{ Id = 'vault-immutability'; Mode = 'gate'; Required = $false; State = 'complete'; Severity = @('high') }); Decision = 'block' }
                @{ Spec = @(@{ Id = 'vault-immutability'; Mode = 'advisory'; Required = $false; State = 'complete'; Severity = @('high') }); Decision = 'warn' }
                @{ Spec = @(@{ Id = 'vault-network'; Mode = 'gate'; Required = $true; State = 'partial'; Severity = @() }); Decision = 'block' }
                @{ Spec = @(@{ Id = 'vault-network'; Mode = 'gate'; Required = $true; State = 'not-applicable'; Severity = @() }); Decision = 'pass' }
                @{ Spec = @(@{ Id = 'vault-network'; Mode = 'advisory'; Required = $true; State = 'unavailable'; Severity = @() }); Decision = 'warn' }
                @{ Spec = @(@{ Id = 'vault-cmk'; Mode = 'gate'; Required = $false; State = 'complete'; Severity = @('medium') }); Decision = 'warn' }
                @{ Spec = @(@{ Id = 'vault-cmk'; Mode = 'gate'; Required = $true; State = 'complete'; Severity = @('info') }); Decision = 'pass' }
            )) {
            $results = @($spec.Spec | ForEach-Object { New-GateResult -Spec $_ })
            $outcome = & $orchestrator { param($Result) Get-StageGateOutcome -Result $Result } $results
            $mine = Get-PostureGateDecision -Results $results -Profile @()
            $mine.decision | Should -BeExactly $spec.Decision
            ($outcome.outcome -ceq 'failed') | Should -Be ($mine.decision -ceq 'block')
            if ($outcome.outcome -ceq 'failed') { @($mine.reasons | Select-Object -First @($outcome.reasons).Count) | Should -Be @($outcome.reasons) -Because 'the reasons of the orchestrator come first, in its order' }
            $agree++
        }
        $agree | Should -Be 7
    }

    It 'answers the PIF-6 contract of Test-PostureInterface for the real function' {
        $row = @(Get-PostureInterface | Where-Object { $_.Id -ceq 'PIF-6' })
        $verdict = Test-PostureInterface -Interface $row
        $verdict.Problem | Should -BeNullOrEmpty
        $verdict.Passed | Should -BeTrue
    }
}

Describe 'Get-ProtectionPosture (PIF-5): the report from module results and artifacts' {
    BeforeAll {
        $script:Baseline = Read-Baseline
        $script:Scope = [pscustomobject]@{ subscriptionId = '00000000-0000-0000-0000-000000000001'; sourceCellRg = 'rg-source' }
        $script:ModuleOwner = [ordered]@{
            'air-gap-pattern'          = 'conflicts'
            'recoverability-inventory' = 'items'
            'restore-readiness'        = 'restore'
            'vault-cmk'                = 'cmk'
            'vault-immutability'       = 'immutability'
            'vault-network'            = 'network'
            'vault-resource-guard'     = 'guard'
            'vault-soft-delete'        = 'softdelete'
        }

        function New-ModuleResult {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][string]$Id, [string]$State = 'complete', [string]$Reason = '', [object[]]$Finding = @(), [string]$Mode = 'advisory', [bool]$Required = $false, [string]$Completed = '2026-11-10T11:00:00Z')
            $end = [datetime]::Parse($Completed, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal)
            $arguments = @{ Stage = 'protect'; ModuleId = $Id; Mode = $Mode; Required = $Required; StartedAt = $end.AddSeconds(-5); CompletedAt = $end; CoverageState = $State; Finding = $Finding }
            if ($State -ceq 'complete' -or $State -ceq 'partial') { $arguments['Scope'] = @{ unit = 'vaults'; total = 2; inspected = $(if ($State -ceq 'complete') { 2 } else { 1 }); skipped = 0; timedOut = 0; failed = $(if ($State -ceq 'complete') { 0 } else { 1 }) } }
            if ($State -cne 'complete') { $arguments['Reason'] = $(if ($Reason.Length -gt 0) { $Reason } else { 'rbac' }) }
            New-StageModuleResult @arguments
        }

        function New-Coverage {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param()
            @{ state = 'complete'; scope = @{ unit = 'vaults'; total = 2; inspected = 2; skipped = 0; timedOut = 0; failed = 0 }; fraction = 1 }
        }

        function Get-ArtifactVault {
            param([string]$Id, [string]$Type, [string]$Which)
            $facts = @{
                immutability = @{ immutability = @{ state = 'Unlocked'; configuration = $null; durationInDays = $null; longestPolicyRetentionDays = 35 } }
                guard        = @{ resourceGuard = @{ state = 'Enabled'; isolation = 'different-subscription' } }
                softdelete   = @{ softDelete = @{ state = 'AlwaysOn'; retentionDays = 14; previewRegion = $false } }
                cmk          = @{ cmk = @{ keySource = 'CustomerManaged'; infrastructureEncryption = $true } }
                network      = @{ publicAccess = 'Disabled'; privateEndpoint = @{ supported = $true; approvedCount = 1 } }
                restore      = @{ redundancy = 'GeoRedundant'; crossRegionRestore = 'Enabled'; crossSubscriptionRestore = 'Disabled' }
                conflicts    = @{ immutability = @{ state = 'Locked'; configuration = $null; durationInDays = $null; longestPolicyRetentionDays = 1 }; publicAccess = 'Enabled'; redundancy = 'LocallyRedundant'; softDelete = @{ state = 'Off'; retentionDays = 0; previewRegion = $true } }
            }[$Which]
            $vault = [ordered]@{ id = $Id; type = $Type }
            if ($null -ne $facts) { foreach ($key in $facts.Keys) { $vault[$key] = $facts[$key] } }
            $vault
        }

        function Write-Artifact {
            param([Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][string]$Id, [string]$Which = '', [object[]]$Finding = @(), [object[]]$Applied = @(), [object]$Items = $null, [object]$Coverage = $null, [string]$Raw = '', [switch]$Reverse)
            $folder = Join-Path $Dir 'posture'
            $null = New-Item -ItemType Directory -Path $folder -Force
            $path = Join-Path $folder ($Id + '.json')
            if ($Raw.Length -gt 0) { [System.IO.File]::WriteAllText($path, $Raw, [System.Text.UTF8Encoding]::new($false)); return }
            $vaults = @()
            if ($Which.Length -gt 0 -and $Which -cne 'items') { $vaults = @((Get-ArtifactVault -Id $script:VaultA -Type 'Microsoft.RecoveryServices/vaults' -Which $Which), (Get-ArtifactVault -Id $script:VaultB -Type 'Microsoft.DataProtection/backupVaults' -Which $Which)) }
            if ($Reverse) { [array]::Reverse($vaults) }
            $document = [ordered]@{ moduleId = $Id; checkedAt = '2026-11-10T11:00:00Z'; vaults = $vaults; findings = @($Finding); overrides = @($Applied); coverage = $(if ($null -ne $Coverage) { $Coverage } else { New-Coverage }) }
            if ($null -ne $Items) { $document['items'] = $Items }
            [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $document -Depth 20), [System.Text.UTF8Encoding]::new($false))
        }

        function New-Run {
            # A directory with the eight artifacts and the eight results; a parameter changes one module.
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([hashtable]$Result = @{}, [hashtable]$Artifact = @{}, [string[]]$Skip = @())
            $dir = Join-Path $TestDrive ('run-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
            $null = New-Item -ItemType Directory -Path $dir
            $results = [System.Collections.Generic.List[object]]::new()
            foreach ($id in $script:ModuleOwner.Keys) {
                if ($Skip -contains $id) { continue }
                $arguments = @{ Id = $id }
                if ($Result.ContainsKey($id)) { foreach ($key in $Result[$id].Keys) { $arguments[$key] = $Result[$id][$key] } }
                $results.Add((New-ModuleResult @arguments))
                $write = @{ Dir = $dir; Id = $id; Which = $script:ModuleOwner[$id] }
                if ($Artifact.ContainsKey($id)) { foreach ($key in $Artifact[$id].Keys) { $write[$key] = $Artifact[$id][$key] } }
                Write-Artifact @write
            }
            $context = [pscustomobject]@{ RunId = 'run-1'; SubscriptionId = $script:Sub; Region = 'westus'; SourceCellRg = 'rg-source'; TwinRg = 'rg-twin'; CellType = 'validation-twin'; ArtifactsDir = $dir; Manifest = [pscustomobject]@{}; DeadlineUtc = $null }
            [pscustomobject]@{ Dir = $dir; Result = $results.ToArray(); Context = $context }
        }

        function Get-Report {
            param([object]$Run, [object[]]$ProfileRow = @(), [pscustomobject]$Scope = $script:Scope)
            Get-ProtectionPosture -Scope $Scope -Baseline $script:BaselinePath -Context $Run.Context -ModuleResults $Run.Result -Profile $ProfileRow
        }
    }

    It 'assembles a report that is valid for the report schema' {
        $run = New-Run
        $report = Get-Report -Run $run
        $json = ConvertTo-Json -InputObject $report -Depth 20
        Test-ReaderSchema -Json $json -SchemaText $script:ReportSchemaText | Should -BeTrue
        @($report.PSObject.Properties.Name) | Should -Be @('scope', 'checkedAt', 'baseline', 'vaults', 'items', 'findings', 'gate', 'modulesCounted')
    }

    It 'names the modules that it counted in modulesCounted: each once, in ordinal order, as the last member, a text array' {
        $report = Get-Report -Run (New-Run)
        $report.PSObject.Properties.Name[-1] | Should -BeExactly 'modulesCounted'
        , $report.modulesCounted | Should -BeOfType ([string[]])
        $report.modulesCounted | Should -BeExactly @('air-gap-pattern', 'recoverability-inventory', 'restore-readiness', 'vault-cmk', 'vault-immutability', 'vault-network', 'vault-resource-guard', 'vault-soft-delete')
        $json = ConvertTo-Json -InputObject $report -Depth 20
        (ConvertFrom-Json -InputObject $json -NoEnumerate).modulesCounted.Count | Should -Be 8
    }

    It 'sorts modulesCounted by the module id whichever order the results arrive in, and compares ids ordinally (a hyphen sorts before a letter)' {
        $run = New-Run
        $arrived = @(@($run.Result)[7..0]) + @(New-ModuleResult -Id 'vault-ab') + @(New-ModuleResult -Id 'vault-a-b')
        $report = Get-ProtectionPosture -Scope $script:Scope -Baseline $script:BaselinePath -Context $run.Context -ModuleResults $arrived
        $report.modulesCounted | Should -BeExactly @('air-gap-pattern', 'recoverability-inventory', 'restore-readiness', 'vault-a-b', 'vault-ab', 'vault-cmk', 'vault-immutability', 'vault-network', 'vault-resource-guard', 'vault-soft-delete')
    }

    It 'lists a module once in modulesCounted when two results come from it' {
        $run = New-Run
        $twice = @($run.Result) + @($run.Result[3]) + @($run.Result[3])
        $report = Get-ProtectionPosture -Scope $script:Scope -Baseline $script:BaselinePath -Context $run.Context -ModuleResults $twice
        @($report.modulesCounted).Count | Should -Be 8
        @($report.modulesCounted | Where-Object { $_ -ceq 'vault-cmk' }).Count | Should -Be 1
        $report.modulesCounted | Should -BeExactly @('air-gap-pattern', 'recoverability-inventory', 'restore-readiness', 'vault-cmk', 'vault-immutability', 'vault-network', 'vault-resource-guard', 'vault-soft-delete')
    }

    It 'lists a module in modulesCounted whatever the coverage of its result: skipped(disabled) and unavailable results are counted, and each is named' {
        $run = New-Run -Result @{ 'vault-cmk' = @{ State = 'skipped'; Reason = 'disabled' }; 'vault-network' = @{ State = 'unavailable'; Reason = 'rbac' } }
        $report = Get-Report -Run $run
        $report.modulesCounted | Should -Contain 'vault-cmk'
        $report.modulesCounted | Should -Contain 'vault-network'
        @($report.modulesCounted).Count | Should -Be 8
    }

    It 'lists only the modules of the results that it was given in modulesCounted, not the modules of the profile' {
        $run = New-Run -Skip @('air-gap-pattern', 'recoverability-inventory', 'restore-readiness', 'vault-cmk', 'vault-immutability', 'vault-network', 'vault-resource-guard')
        $profileRow = @($script:ModuleOwner.Keys | ForEach-Object { [pscustomobject]@{ id = $_; mode = 'advisory'; required = $false } })
        $report = Get-Report -Run $run -ProfileRow $profileRow
        $report.modulesCounted | Should -BeExactly @('vault-soft-delete')
    }

    It 'keeps modulesCounted a list when one module is counted, in the report and in its JSON text' {
        $run = New-Run -Skip @('air-gap-pattern', 'recoverability-inventory', 'restore-readiness', 'vault-cmk', 'vault-immutability', 'vault-network', 'vault-resource-guard')
        $report = Get-Report -Run $run
        , $report.modulesCounted | Should -BeOfType ([string[]])
        @($report.modulesCounted).Count | Should -Be 1
        $json = ConvertTo-Json -InputObject $report -Depth 20
        $json | Should -Match '"modulesCounted": \[\s+"vault-soft-delete"\s+\]'
        Test-ReaderSchema -Json $json -SchemaText $script:ReportSchemaText | Should -BeTrue
    }

    It 'writes an empty modulesCounted when no module ran, and the report is still valid' {
        $report = Get-Report -Run (New-Run -Skip @($script:ModuleOwner.Keys))
        $report.PSObject.Properties.Name | Should -Contain 'modulesCounted'
        @($report.modulesCounted).Count | Should -Be 0
        $json = ConvertTo-Json -InputObject $report -Depth 20
        $json | Should -Match '"modulesCounted": \[\s*\]'
        Test-ReaderSchema -Json $json -SchemaText $script:ReportSchemaText | Should -BeTrue
    }

    It 'takes each fact from the module that owns it, whatever another module wrote' {
        $report = Get-Report -Run (New-Run)
        @($report.vaults).Count | Should -Be 2
        $a = @($report.vaults | Where-Object { $_.id -ceq $script:VaultA })[0]
        $a.type | Should -BeExactly 'Microsoft.RecoveryServices/vaults'
        $a.immutability.state | Should -BeExactly 'Unlocked' -Because 'vault-immutability owns it; air-gap-pattern wrote Locked'
        $a.immutability.longestPolicyRetentionDays | Should -Be 35
        $a.resourceGuard.state | Should -BeExactly 'Enabled'
        $a.resourceGuard.isolation | Should -BeExactly 'different-subscription'
        $a.softDelete.state | Should -BeExactly 'AlwaysOn' -Because 'vault-soft-delete owns it; air-gap-pattern wrote Off'
        $a.cmk.keySource | Should -BeExactly 'CustomerManaged'
        $a.publicAccess | Should -BeExactly 'Disabled' -Because 'vault-network owns it; air-gap-pattern wrote Enabled'
        $a.privateEndpoint.approvedCount | Should -Be 1
        $a.redundancy | Should -BeExactly 'GeoRedundant' -Because 'restore-readiness owns it; air-gap-pattern wrote LocallyRedundant'
        $a.crossRegionRestore | Should -BeExactly 'Enabled'
        $a.crossSubscriptionRestore | Should -BeExactly 'Disabled'
        $b = @($report.vaults | Where-Object { $_.id -ceq $script:VaultB })[0]
        $b.type | Should -BeExactly 'Microsoft.DataProtection/backupVaults'
    }

    It 'lists the vaults in id order, once, whichever module names them first' {
        $run = New-Run -Artifact @{ 'air-gap-pattern' = @{ Reverse = $true } }
        $first = Get-Content -LiteralPath (Join-Path $run.Dir 'posture' 'air-gap-pattern.json') -Raw | ConvertFrom-Json
        $first.vaults[0].id | Should -BeExactly $script:VaultB -Because 'the artifact of the first module names the second vault first'
        $report = Get-Report -Run $run
        @($report.vaults | ForEach-Object { $_.id }) | Should -Be @($script:VaultA, $script:VaultB) -Because 'the group rg-a sorts before rg-b whichever artifact comes first'
    }

    It 'reads a fact as Unknown when its module wrote no artifact, and the vault stays in the report' {
        $report = Get-Report -Run (New-Run -Skip @('vault-immutability', 'vault-cmk'))
        $a = @($report.vaults | Where-Object { $_.id -ceq $script:VaultA })[0]
        $a.immutability.state | Should -BeExactly 'Unknown'
        $a.cmk.keySource | Should -BeExactly 'Unknown'
        $a.softDelete.state | Should -BeExactly 'AlwaysOn'
        Test-ReaderSchema -Json (ConvertTo-Json -InputObject $report -Depth 20) -SchemaText $script:ReportSchemaText | Should -BeTrue
    }

    It 'reads a fact as Unknown when the artifact of its module does not name the vault' {
        $run = New-Run -Artifact @{ 'vault-network' = @{ Which = '' } }
        $report = Get-Report -Run $run
        $a = @($report.vaults | Where-Object { $_.id -ceq $script:VaultA })[0]
        $a.publicAccess | Should -BeExactly 'Unknown'
        $a.privateEndpoint.approvedCount | Should -BeNullOrEmpty
    }

    It 'leaves an artifact of a module that has no result unread: a stale file is not evidence' {
        $run = New-Run -Skip @('vault-cmk')
        Write-Artifact -Dir $run.Dir -Id 'vault-cmk' -Which 'cmk'
        $report = Get-Report -Run $run
        (@($report.vaults | Where-Object { $_.id -ceq $script:VaultA })[0]).cmk.keySource | Should -BeExactly 'Unknown'
    }

    It 'takes the findings of every module, in module id order and then in the order of the module' {
        $high = @{ id = 'vault-immutability.state'; severity = 'high'; category = 'posture'; title = 'T1'; resourceRef = $script:VaultA }
        $low = @{ id = 'vault-cmk.key-choice'; severity = 'low'; category = 'posture'; title = 'T2'; resourceRef = $script:VaultB }
        $info = @{ id = 'recoverability-inventory.overdue'; severity = 'info'; category = 'recovery'; title = 'T3' }
        $run = New-Run -Result @{ 'vault-immutability' = @{ Finding = @($high) }; 'vault-cmk' = @{ Finding = @($low, $info) } }
        $report = Get-Report -Run $run
        @($report.findings | ForEach-Object { $_.title }) | Should -Be @('T2', 'T3', 'T1')
        $report.findings[0].category | Should -BeExactly 'posture'
        $report.findings[1].category | Should -BeExactly 'recovery'
    }

    It 'fills items from the inventory when it is complete, and the counts are integers' {
        $items = @{ total = 17; protected = 14; neverDrilled = 3; lastDrillAt = '2026-10-12T04:30:00Z' }
        $report = Get-Report -Run (New-Run -Artifact @{ 'recoverability-inventory' = @{ Items = $items } })
        $report.items.total | Should -Be 17
        $report.items.protected | Should -Be 14
        $report.items.neverDrilled | Should -Be 3
        $report.items.lastDrillAt | Should -BeExactly '2026-10-12T04:30:00Z'
    }

    It 'leaves protected and neverDrilled at null unless the inventory is complete, and keeps total and lastDrillAt' -ForEach @(
        @{ State = 'partial'; Reason = 'drill-history-unattributed' }
        @{ State = 'unavailable'; Reason = 'rbac' }
        @{ State = 'skipped'; Reason = 'disabled' }
        @{ State = 'not-applicable'; Reason = 'provider-not-azure-backup' }
    ) {
        $items = @{ total = 17; protected = 14; neverDrilled = 3; lastDrillAt = '2026-10-12T04:30:00Z' }
        $coverage = @{ state = $State; reason = $Reason; fraction = 0 }
        if ($State -ceq 'partial') { $coverage['scope'] = @{ unit = 'vaults'; total = 2; inspected = 1; skipped = 0; timedOut = 0; failed = 1 }; $coverage['fraction'] = 0.5 }
        $run = New-Run -Result @{ 'recoverability-inventory' = @{ State = $State; Reason = $Reason } } -Artifact @{ 'recoverability-inventory' = @{ Items = $items; Coverage = $coverage } }
        $report = Get-Report -Run $run
        $report.items.total | Should -Be 17
        $report.items.protected | Should -BeNullOrEmpty
        $report.items.neverDrilled | Should -BeNullOrEmpty
        $report.items.lastDrillAt | Should -BeExactly '2026-10-12T04:30:00Z'
    }

    It 'leaves the counts at null when there is no inventory artifact, or no inventory result' {
        $noArtifact = Get-Report -Run (New-Run -Artifact @{ 'recoverability-inventory' = @{ Items = $null } })
        foreach ($name in 'total', 'protected', 'neverDrilled', 'lastDrillAt') { $noArtifact.items.$name | Should -BeNullOrEmpty }
        $noResult = Get-Report -Run (New-Run -Skip @('recoverability-inventory'))
        foreach ($name in 'total', 'protected', 'neverDrilled', 'lastDrillAt') { $noResult.items.$name | Should -BeNullOrEmpty }
        Test-ReaderSchema -Json (ConvertTo-Json -InputObject $noResult -Depth 20) -SchemaText $script:ReportSchemaText | Should -BeTrue
    }

    It 'leaves both counts at null when neverDrilled is more than protected, never a guess' {
        $items = @{ total = 17; protected = 3; neverDrilled = 14; lastDrillAt = $null }
        $report = Get-Report -Run (New-Run -Artifact @{ 'recoverability-inventory' = @{ Items = $items } })
        $report.items.protected | Should -BeNullOrEmpty
        $report.items.neverDrilled | Should -BeNullOrEmpty
        $report.items.total | Should -Be 17
    }

    It 'keeps both counts when neverDrilled is exactly protected: every protected item was never drilled' {
        $items = @{ total = 17; protected = 14; neverDrilled = 14; lastDrillAt = $null }
        $report = Get-Report -Run (New-Run -Artifact @{ 'recoverability-inventory' = @{ Items = $items } })
        $report.items.protected | Should -Be 14
        $report.items.neverDrilled | Should -Be 14
        $report.items.total | Should -Be 17
    }

    It 'writes the scope as the scope contract says: the subscription in lower case, the group, the vault ids' {
        $scope = [pscustomobject]@{ subscriptionId = '00000000-0000-0000-0000-00000000000B'.ToUpperInvariant(); sourceCellRg = 'rg-source'; vaultIds = @($script:VaultA) }
        $run = New-Run
        $run.Context.SubscriptionId = '00000000-0000-0000-0000-00000000000b'
        $report = Get-Report -Run $run -Scope $scope
        $report.scope.subscriptionId | Should -BeExactly '00000000-0000-0000-0000-00000000000b'
        $report.scope.sourceCellRg | Should -BeExactly 'rg-source'
        @($report.scope.vaultIds) | Should -Be @($script:VaultA)
        $report.baseline.id | Should -BeExactly 'forge-protection-baseline'
        $report.baseline.version | Should -BeExactly '1.0.0'
    }

    It 'leaves the optional members of the scope out when they are not given' {
        $report = Get-Report -Run (New-Run) -Scope ([pscustomobject]@{ subscriptionId = $script:Sub })
        @($report.scope.PSObject.Properties.Name) | Should -Be @('subscriptionId')
    }

    It 'keeps an empty vaultIds list in the scope as an empty list, and reads a list of one vault as a list' {
        $empty = Get-Report -Run (New-Run) -Scope ([pscustomobject]@{ subscriptionId = $script:Sub; vaultIds = @() })
        @($empty.scope.PSObject.Properties.Name) | Should -Be @('subscriptionId', 'vaultIds')
        @($empty.scope.vaultIds).Count | Should -Be 0
        (ConvertTo-Json -InputObject $empty.scope -Compress) | Should -BeExactly ('{"subscriptionId":"' + $script:Sub + '","vaultIds":[]}')
        $one = Get-Report -Run (New-Run) -Scope ([pscustomobject]@{ subscriptionId = $script:Sub; vaultIds = @($script:VaultA) })
        (ConvertTo-Json -InputObject $one.scope -Compress) | Should -BeExactly ('{"subscriptionId":"' + $script:Sub + '","vaultIds":["' + $script:VaultA + '"]}')
    }

    It 'dates the report with the latest completion time of the module results, in UTC to the second' {
        $run = New-Run -Result @{ 'vault-cmk' = @{ Completed = '2026-11-10T11:30:45Z' }; 'vault-network' = @{ Completed = '2026-11-10T10:00:00Z' } }
        (Get-Report -Run $run).checkedAt | Should -BeExactly '2026-11-10T11:30:45Z'
    }

    It 'dates a report that has no module result with the clock of the module' {
        Mock Get-PostureNow -ModuleName ProtectionPosture -MockWith { [datetime]::new(2026, 11, 10, 12, 0, 0, [System.DateTimeKind]::Utc) }
        $run = New-Run -Skip @($script:ModuleOwner.Keys)
        (Get-Report -Run $run).checkedAt | Should -BeExactly '2026-11-10T12:00:00Z'
    }

    It 'decides the gate from the results, the profile and the overrides that the artifacts applied' {
        $high = @{ id = 'vault-immutability.state'; severity = 'high'; category = 'posture'; title = 'T1'; resourceRef = $script:VaultA }
        $applied = @(@{ checkId = 'vault-soft-delete.state'; vaultId = '*'; reason = 'r'; approvedBy = 'b'; approvedAtUtc = '2026-11-01T08:00:00Z'; expiresUtc = '2026-11-30T08:00:00Z'; lowered = 1 })
        $run = New-Run -Result @{ 'vault-immutability' = @{ Finding = @($high) } } -Artifact @{ 'vault-soft-delete' = @{ Applied = $applied } }
        $profileRows = @([pscustomobject]@{ id = 'vault-immutability'; stage = 'protect'; enabled = $true; mode = 'gate'; required = $false })
        $report = Get-Report -Run $run -ProfileRow $profileRows
        $report.gate.decision | Should -BeExactly 'block'
        @($report.gate.reasons) | Should -Be @('gate-finding:vault-immutability', 'override:vault-soft-delete.state')
        $advisory = Get-Report -Run $run
        $advisory.gate.decision | Should -BeExactly 'warn'
        @($advisory.gate.reasons) | Should -Be @('advisory-finding:vault-immutability', 'override:vault-soft-delete.state')
    }

    It 'a report with no module result is warn with no-module-ran, and still a valid report' {
        $report = Get-Report -Run (New-Run -Skip @($script:ModuleOwner.Keys))
        $report.gate.decision | Should -BeExactly 'warn'
        @($report.gate.reasons) | Should -Be @('no-module-ran')
        @($report.vaults).Count | Should -Be 0
        Test-ReaderSchema -Json (ConvertTo-Json -InputObject $report -Depth 20) -SchemaText $script:ReportSchemaText | Should -BeTrue
    }

    It 'throws PostureArtifactInvalid for an artifact that is not valid, naming the module and nothing of the file' -ForEach @(
        @{ Case = 'text that is not JSON'; Raw = 'this is not json' }
        @{ Case = 'an empty object'; Raw = '{}' }
        @{ Case = 'another module id'; Raw = '{"moduleId":"vault-network","checkedAt":"2026-11-10T11:00:00Z","vaults":[],"findings":[],"overrides":[],"coverage":{"state":"unavailable","reason":"rbac","fraction":0}}' }
    ) {
        $run = New-Run -Artifact @{ 'vault-cmk' = @{ Raw = $Raw } }
        $thrown = $null
        try { $null = Get-Report -Run $run } catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'PostureArtifactInvalid'
        $thrown.Exception.Message | Should -Match 'vault-cmk'
        $thrown.Exception.Message | Should -Not -Match 'this is not json'
    }

    It 'throws PostureArgumentInvalid for a module result that is not a stage-module result' {
        $run = New-Run
        $bad = @($run.Result) + @([pscustomobject]@{ stage = 'protect' })
        { Get-ProtectionPosture -Scope $script:Scope -Baseline $script:BaselinePath -Context $run.Context -ModuleResults $bad } | Should -Throw -ErrorId 'PostureArgumentInvalid'
    }

    It 'throws BaselineInvalid for a baseline that is not valid, before it reads anything else' {
        $path = Join-Path $TestDrive 'broken-baseline.json'
        [System.IO.File]::WriteAllText($path, '{}')
        $run = New-Run
        { Get-ProtectionPosture -Scope $script:Scope -Baseline $path -Context $run.Context -ModuleResults $run.Result } | Should -Throw -ErrorId 'BaselineInvalid'
    }

    It 'refuses the module results without a context' {
        $run = New-Run
        { Get-ProtectionPosture -Scope $script:Scope -Baseline $script:BaselinePath -ModuleResults $run.Result } | Should -Throw -ErrorId 'PostureArgumentInvalid'
    }

    It 'refuses a scope with <Case>' -ForEach $script:ScopeProblemRow {
        $run = New-Run
        $thrown = $null
        try { $null = Get-ProtectionPosture -Scope $Scope -Baseline $script:BaselinePath -Context $run.Context -ModuleResults $run.Result } catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'PostureArgumentInvalid'
        $thrown.Exception.Message | Should -Not -Match 'not-a-subscription'
    }

    It 'answers the PIF-5 contract of Test-PostureInterface for the real function' {
        $report = Get-Report -Run (New-Run)
        $row = @(Get-PostureInterface | Where-Object { $_.Id -ceq 'PIF-5' })
        $verdict = Test-PostureInterface -Interface $row -Sample @{ 'PIF-5' = @{ Result = $report } }
        $verdict.Problem | Should -BeNullOrEmpty
        $verdict.Passed | Should -BeTrue
    }

    It 'has the documented parameters, with the type of -Scope and the default baseline' {
        $command = Get-Command -Name Get-ProtectionPosture -Module ProtectionPosture
        $command.Parameters['Scope'].ParameterType.FullName | Should -BeExactly 'System.Management.Automation.PSObject'
        $command.Parameters['Baseline'].ParameterType.FullName | Should -BeExactly 'System.String'
        $command.Parameters['ModuleResults'].ParameterType.FullName | Should -BeExactly 'System.Management.Automation.PSObject[]'
        $default = & (Get-Module -Name ProtectionPosture) { Get-DefaultBaselinePath }
        [System.IO.Path]::GetFullPath($default) | Should -BeExactly ([System.IO.Path]::GetFullPath($script:BaselinePath))
    }

    Context 'called on its own and running the stage' {
    BeforeAll {
        $script:Seen = @{ Context = @(); Profile = @(); Run = @(); Facts = @(); Catalog = @() }
        $script:StageRow = @()
        $script:StageDescriptor = @()
        $script:StageResult = @()
        $script:OnRun = $null
        $script:StageFolder = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect'

        # The functions of the stage are mocked in the scope of the module, once for the Context; the state of a test is set by Initialize-StageMocks.
        Mock New-StageContext -ModuleName ProtectionPosture -MockWith {
            $script:Seen.Context += , @{ Stage = $Stage; RunId = $RunId; SubscriptionId = $SubscriptionId; Region = $Region; SourceCellRg = $SourceCellRg; TwinRg = $TwinRg; CellType = $CellType; ArtifactsDir = $ArtifactsDir; Bound = @($PSBoundParameters.Keys) }
            [pscustomobject]@{ RunId = $RunId; SubscriptionId = $SubscriptionId; Region = $Region; SourceCellRg = $SourceCellRg; TwinRg = $TwinRg; CellType = $CellType; ArtifactsDir = $ArtifactsDir; Manifest = [pscustomobject]@{}; DeadlineUtc = $null }
        }
        Mock Resolve-StageProfile -ModuleName ProtectionPosture -MockWith {
            $script:Seen.Profile += , @{ Manifest = $Manifest; CellType = $CellType; Stage = $Stage }
            $script:StageRow
        }
        Mock Get-StageModuleCatalog -ModuleName ProtectionPosture -MockWith {
            $script:Seen.Catalog += , @{ Stage = $Stage; Root = $CatalogRoot }
            $script:StageDescriptor
        }
        Mock Get-VaultFacts -ModuleName ProtectionPosture -MockWith {
            $script:Seen.Facts += , @{ RunId = $Context.RunId; Options = $Options }
            [pscustomobject]@{ vaults = @(); coverage = [pscustomobject]@{ state = 'unavailable'; reason = 'no-vaults-found' } }
        }
        Mock Invoke-StageModules -ModuleName ProtectionPosture -MockWith {
            $script:Seen.Run += , @{ Stage = $Stage; ModuleRoot = $ModuleRoot; Profile = @($Profile); Context = $Context; FolderExistedAtRun = (Test-Path -LiteralPath $Context.ArtifactsDir) }
            if ($null -ne $script:OnRun) { & $script:OnRun $Context }
            [pscustomobject]@{ results = @($script:StageResult); coverage = [pscustomobject]@{}; gate = [pscustomobject]@{ outcome = 'passed'; reasons = @() }; diagnostics = @() }
        }

        function Initialize-StageMocks {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
            param([object[]]$Row = @(), [object[]]$Descriptor = @(), [object[]]$Result = @(), [scriptblock]$OnRun = $null)
            $script:Seen = @{ Context = @(); Profile = @(); Run = @(); Facts = @(); Catalog = @() }
            $script:StageRow = $Row
            # A test that gives no descriptor gets one of group protection-posture for each of its rows: its rows are the rows of the group that the selection of a standalone call keeps.
            $script:StageDescriptor = if ($PSBoundParameters.ContainsKey('Descriptor')) { $Descriptor } else { @($Row | ForEach-Object { New-GroupDescriptor -Id $_.id }) }
            $script:StageResult = $Result
            $script:OnRun = $OnRun
        }

        function New-StageRow {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([string]$Id, [string]$Source = 'default', [hashtable]$Option = @{})
            [pscustomobject]@{ id = $Id; stage = 'protect'; enabled = $true; mode = 'advisory'; required = $false; options = $Option; source = $Source; reason = ''; class = 'protection-posture'; recommended = $true; weight = 0 }
        }

        function New-OptionDescriptor {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([string]$Id, [string[]]$Declares = @(), [string]$Group = 'protection-posture')
            $properties = [ordered]@{ maxFindings = [pscustomobject]@{ type = 'integer' } }
            foreach ($name in $Declares) { $properties[$name] = [pscustomobject]@{ type = 'array' } }
            [pscustomobject]@{ id = $Id; stage = 'protect'; group = $Group; options = [pscustomobject]@{ defaults = [pscustomobject]@{}; schema = [pscustomobject]@{ type = 'object'; properties = [pscustomobject]$properties } } }
        }

        function New-GroupDescriptor {
            # A descriptor that holds what the selection of a standalone call reads: the id, the stage and the group (any value: a test plants a group that is not a text).
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([string]$Id, [object]$Group = 'protection-posture')
            [pscustomobject]@{ id = $Id; stage = 'protect'; group = $Group }
        }
    }

    It 'builds its context with the placeholder values when it is given neither a context nor results' {
        Initialize-StageMocks
        $scope = [pscustomobject]@{ subscriptionId = '00000000-0000-0000-0000-00000000000B'; sourceCellRg = 'rg-source' }
        $report = Get-ProtectionPosture -Scope $scope -Baseline $script:BaselinePath
        $seen = $script:Seen
        $seen.Context.Count | Should -Be 1
        $call = $seen.Context[0]
        $call.Stage | Should -BeExactly 'protect'
        $call.RunId | Should -Match '^posture-[0-9]{14}$'
        $call.SubscriptionId | Should -BeExactly '00000000-0000-0000-0000-00000000000b'
        $call.Region | Should -BeExactly 'global'
        $call.SourceCellRg | Should -BeExactly 'rg-source'
        $call.TwinRg | Should -BeExactly 'posture-no-twin'
        $call.CellType | Should -BeExactly 'validation-twin'
        $call.ArtifactsDir | Should -Not -BeNullOrEmpty
        [System.IO.Path]::GetFullPath($call.ArtifactsDir).StartsWith([System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath()), [System.StringComparison]::OrdinalIgnoreCase) | Should -BeTrue
        $call.Bound | Should -Not -Contain 'Stage1Result'
        $call.Bound | Should -Not -Contain 'Manifest'
        $report.gate.decision | Should -BeExactly 'warn'
        @($report.gate.reasons) | Should -Be @('no-module-ran')
    }

    It 'uses the placeholder source group when the scope has none' {
        Initialize-StageMocks
        $null = Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub }) -Baseline $script:BaselinePath
        $script:Seen.Context[0].SourceCellRg | Should -BeExactly 'posture-scope'
    }

    It 'resolves the profile of the protect stage for the validation twin from the manifest of the context, and runs the stage over the protect folder' {
        Initialize-StageMocks -Row @(New-StageRow -Id 'vault-network')
        $null = Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub }) -Baseline $script:BaselinePath
        $seen = $script:Seen
        $seen.Profile.Count | Should -Be 1
        $seen.Profile[0].CellType | Should -BeExactly 'validation-twin'
        $seen.Profile[0].Stage | Should -BeExactly 'protect'
        $seen.Run.Count | Should -Be 1
        $seen.Run[0].Stage | Should -BeExactly 'protect'
        [System.IO.Path]::GetFullPath($seen.Run[0].ModuleRoot) | Should -BeExactly ([System.IO.Path]::GetFullPath($script:StageFolder))
        @($seen.Run[0].Profile | ForEach-Object { $_.id }) | Should -Be @('vault-network')
    }

    It 'removes the folder that it made after a run, when the assembly fails and when the stage throws' {
        Initialize-StageMocks
        $null = Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub }) -Baseline $script:BaselinePath
        $script:Seen.Run[0].FolderExistedAtRun | Should -BeTrue
        Test-Path -LiteralPath $script:Seen.Context[0].ArtifactsDir | Should -BeFalse

        Initialize-StageMocks -Result @(New-ModuleResult -Id 'vault-cmk') -OnRun { param($Context) Write-Artifact -Dir $Context.ArtifactsDir -Id 'vault-cmk' -Raw 'not json' }
        { Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub }) -Baseline $script:BaselinePath } | Should -Throw -ErrorId 'PostureArtifactInvalid'
        $script:Seen.Context.Count | Should -Be 1
        Test-Path -LiteralPath $script:Seen.Context[0].ArtifactsDir | Should -BeFalse

        Initialize-StageMocks
        Mock Invoke-StageModules -ModuleName ProtectionPosture -MockWith { throw 'the stage failed' }
        { Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub }) -Baseline $script:BaselinePath } | Should -Throw
        Test-Path -LiteralPath $script:Seen.Context[0].ArtifactsDir | Should -BeFalse
    }

    It 'sets useTwinContext to false on the rows of restore-readiness and air-gap-pattern that come from the descriptor default, and leaves the others alone' {
        $rows = @(
            (New-StageRow -Id 'air-gap-pattern' -Option @{ useTwinContext = $true })
            (New-StageRow -Id 'restore-readiness' -Option @{ maxItems = 50 })
            (New-StageRow -Id 'vault-network' -Option @{ maxVaults = 25 })
        )
        Initialize-StageMocks -Row $rows
        $null = Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub }) -Baseline $script:BaselinePath
        $run = $script:Seen.Run[0].Profile
        $air = @($run | Where-Object { $_.id -ceq 'air-gap-pattern' })[0]
        $restore = @($run | Where-Object { $_.id -ceq 'restore-readiness' })[0]
        $network = @($run | Where-Object { $_.id -ceq 'vault-network' })[0]
        $air.options['useTwinContext'] | Should -BeFalse
        $restore.options['useTwinContext'] | Should -BeFalse
        $restore.options['maxItems'] | Should -Be 50
        @($network.options.Keys) | Should -Not -Contain 'useTwinContext'
    }

    It 'keeps useTwinContext of a row that a manifest or a profile file set' {
        $rows = @((New-StageRow -Id 'air-gap-pattern' -Source 'manifest' -Option @{ useTwinContext = $true }), (New-StageRow -Id 'restore-readiness' -Source 'profile' -Option @{ useTwinContext = $true }), (New-StageRow -Id 'vault-cmk' -Source 'manifest'))
        Initialize-StageMocks -Row $rows
        $null = Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub }) -Baseline $script:BaselinePath
        $run = $script:Seen.Run[0].Profile
        (@($run | Where-Object { $_.id -ceq 'air-gap-pattern' })[0]).options['useTwinContext'] | Should -BeTrue
        (@($run | Where-Object { $_.id -ceq 'restore-readiness' })[0]).options['useTwinContext'] | Should -BeTrue
        @((@($run | Where-Object { $_.id -ceq 'vault-cmk' })[0]).options.Keys) | Should -Not -Contain 'useTwinContext'
    }

    It 'sets useTwinContext to false on a manifest row that does not set it' {
        Initialize-StageMocks -Row @(New-StageRow -Id 'air-gap-pattern' -Source 'manifest' -Option @{ maxVaults = 5 })
        $null = Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub }) -Baseline $script:BaselinePath
        (@($script:Seen.Run[0].Profile)[0]).options['useTwinContext'] | Should -BeFalse
    }

    It 'copies vaultIds to the rows whose descriptor declares it, and reads the vault facts once first with them' {
        $rows = @((New-StageRow -Id 'recoverability-inventory'), (New-StageRow -Id 'vault-network'), (New-StageRow -Id 'vault-cmk'), (New-StageRow -Id 'air-gap-pattern'))
        $descriptors = @((New-OptionDescriptor -Id 'recoverability-inventory'), (New-OptionDescriptor -Id 'vault-network' -Declares 'vaultIds'), (New-OptionDescriptor -Id 'vault-cmk' -Declares 'vaultIds'), (New-OptionDescriptor -Id 'air-gap-pattern'))
        Initialize-StageMocks -Row $rows -Descriptor $descriptors
        $scope = [pscustomobject]@{ subscriptionId = $script:Sub; vaultIds = @($script:VaultA, $script:VaultB) }
        $null = Get-ProtectionPosture -Scope $scope -Baseline $script:BaselinePath
        $seen = $script:Seen
        $seen.Facts.Count | Should -Be 1
        $seen.Facts[0].RunId | Should -Match '^posture-'
        @($seen.Facts[0].Options['vaultIds']) | Should -Be @($script:VaultA, $script:VaultB)
        $run = $script:Seen.Run[0].Profile
        @((@($run | Where-Object { $_.id -ceq 'vault-network' })[0]).options['vaultIds']) | Should -Be @($script:VaultA, $script:VaultB)
        @((@($run | Where-Object { $_.id -ceq 'vault-cmk' })[0]).options['vaultIds']) | Should -Be @($script:VaultA, $script:VaultB)
        @((@($run | Where-Object { $_.id -ceq 'recoverability-inventory' })[0]).options.Keys) | Should -Not -Contain 'vaultIds'
        @((@($run | Where-Object { $_.id -ceq 'air-gap-pattern' })[0]).options.Keys) | Should -Not -Contain 'vaultIds'
        $seen.Catalog.Count | Should -BeGreaterThan 0
        $seen.Catalog[0].Stage | Should -BeExactly 'protect'
    }

    It 'reads no vault facts of its own when the scope names no vault' {
        Initialize-StageMocks -Row @(New-StageRow -Id 'vault-network')
        $null = Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub }) -Baseline $script:BaselinePath
        $script:Seen.Facts.Count | Should -Be 0
    }

    It 'with a context and no results, runs the stage with that context and makes none of its own' {
        Initialize-StageMocks -Row @(New-StageRow -Id 'vault-network')
        $context = [pscustomobject]@{ RunId = 'run-77'; SubscriptionId = $script:Sub; Region = 'westus'; SourceCellRg = 'rg-source'; TwinRg = 'rg-twin'; CellType = 'forensic'; ArtifactsDir = (Join-Path $TestDrive 'given'); Manifest = [pscustomobject]@{}; DeadlineUtc = $null }
        $null = New-Item -ItemType Directory -Path $context.ArtifactsDir
        $null = Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub }) -Baseline $script:BaselinePath -Context $context
        $script:Seen.Context.Count | Should -Be 0
        $script:Seen.Run.Count | Should -Be 1
        $script:Seen.Run[0].Context.RunId | Should -BeExactly 'run-77'
        $script:Seen.Profile[0].CellType | Should -BeExactly 'forensic'
        Test-Path -LiteralPath $context.ArtifactsDir | Should -BeTrue -Because 'a folder of the caller is never removed'
    }

    It 'runs nothing when the profile is given and the results are given: it only assembles' {
        Initialize-StageMocks
        $run = New-Run -Skip @($script:ModuleOwner.Keys)
        $profileRows = @(New-StageRow -Id 'vault-network')
        $null = Get-ProtectionPosture -Scope $script:Scope -Baseline $script:BaselinePath -Context $run.Context -ModuleResults @() -Profile $profileRows
        $script:Seen.Run.Count | Should -Be 0
        $script:Seen.Profile.Count | Should -Be 0
        $script:Seen.Context.Count | Should -Be 0
    }

    # a standalone call selects the rows of the modules whose descriptor says group protection-posture, the eight of this reader, from the catalog that it reads; a call with a context
    # counts every enabled row. The descriptors are doubles: the group of a double is what the row of a module is judged by.
    It 'keeps only the rows of the modules whose descriptor says group protection-posture, in the order of the profile, and drops a row of another group and a row that has no descriptor' {
        $rows = @((New-StageRow -Id 'vault-network'), (New-StageRow -Id 'asr-replication-health'), (New-StageRow -Id 'orphan-module'), (New-StageRow -Id 'air-gap-pattern'))
        $descriptors = @((New-GroupDescriptor -Id 'vault-network'), (New-GroupDescriptor -Id 'asr-replication-health' -Group 'replication-restore'), (New-GroupDescriptor -Id 'air-gap-pattern'))
        Initialize-StageMocks -Row $rows -Descriptor $descriptors
        $null = Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub }) -Baseline $script:BaselinePath
        (@($script:Seen.Run[0].Profile | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'vault-network,air-gap-pattern'
        $script:Seen.Catalog.Count | Should -Be 1 -Because 'the descriptors are read once, for the selection'
        $script:Seen.Catalog[0].Stage | Should -BeExactly 'protect'
        [System.IO.Path]::GetFullPath($script:Seen.Catalog[0].Root) | Should -BeExactly ([System.IO.Path]::GetFullPath((Join-Path $script:RepoRoot 'src' 'manifests' 'catalog')))
    }

    It 'drops the row of a descriptor whose group is not exactly protection-posture (compared ordinally): <Case>' -ForEach @(
        @{ Case = 'the group of the replication modules'; Group = 'replication-restore' }
        @{ Case = 'another letter case'; Group = 'Protection-Posture' }
        @{ Case = 'a space at the end'; Group = 'protection-posture ' }
        @{ Case = 'a zero-width space inside'; Group = ('protection' + [string][char]0x200B + '-posture') }
        @{ Case = 'a soft hyphen inside'; Group = ('protection' + [string][char]0x00AD + '-posture') }
        @{ Case = 'a list that holds the group'; Group = @('protection-posture') }
        @{ Case = 'a number'; Group = 13 }
    ) {
        Initialize-StageMocks -Row @(New-StageRow -Id 'vault-network') -Descriptor @(New-GroupDescriptor -Id 'vault-network' -Group $Group)
        $report = Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub }) -Baseline $script:BaselinePath
        $script:Seen.Run.Count | Should -Be 1
        @($script:Seen.Run[0].Profile).Count | Should -Be 0
        @($report.gate.reasons) | Should -Be @('no-module-ran')
    }

    It 'drops the row of a descriptor that has no group member' {
        $descriptor = [pscustomobject]@{ id = 'vault-network'; stage = 'protect' }
        Initialize-StageMocks -Row @(New-StageRow -Id 'vault-network') -Descriptor @($descriptor)
        $null = Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub }) -Baseline $script:BaselinePath
        @($script:Seen.Run[0].Profile).Count | Should -Be 0
    }

    It 'drops the row of a descriptor whose id is a list that holds the id of the row' {
        $descriptor = [pscustomobject]@{ id = @('vault-network'); stage = 'protect'; group = 'protection-posture' }
        Initialize-StageMocks -Row @(New-StageRow -Id 'vault-network') -Descriptor @($descriptor)
        $null = Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub }) -Baseline $script:BaselinePath
        @($script:Seen.Run[0].Profile).Count | Should -Be 0
    }

    It 'compares the id of a row with the id of a descriptor ordinally: a row whose id differs by a letter case is no row of the group' {
        Initialize-StageMocks -Row @(New-StageRow -Id 'Vault-Network') -Descriptor @(New-GroupDescriptor -Id 'vault-network')
        $null = Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub }) -Baseline $script:BaselinePath
        @($script:Seen.Run[0].Profile).Count | Should -Be 0
    }

    It 'applies the same selection to the rows of a profile that it is given, and resolves no profile of its own' {
        $rows = @((New-StageRow -Id 'vault-cmk'), (New-StageRow -Id 'asr-hybrid-prereqs'))
        Initialize-StageMocks -Descriptor @((New-GroupDescriptor -Id 'vault-cmk'), (New-GroupDescriptor -Id 'asr-hybrid-prereqs' -Group 'replication-restore'))
        $null = Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub }) -Baseline $script:BaselinePath -Profile $rows
        $script:Seen.Profile.Count | Should -Be 0
        (@($script:Seen.Run[0].Profile | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'vault-cmk'
    }

    It 'selects before it copies the vault ids: a row of another group that declares vaultIds is not run and gets none' {
        $rows = @((New-StageRow -Id 'vault-network'), (New-StageRow -Id 'asr-replication-health'))
        $descriptors = @((New-OptionDescriptor -Id 'vault-network' -Declares 'vaultIds'), (New-OptionDescriptor -Id 'asr-replication-health' -Declares 'vaultIds' -Group 'replication-restore'))
        Initialize-StageMocks -Row $rows -Descriptor $descriptors
        $null = Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub; vaultIds = @($script:VaultA) }) -Baseline $script:BaselinePath
        $run = @($script:Seen.Run[0].Profile)
        ($run | ForEach-Object { $_.id }) -join ',' | Should -BeExactly 'vault-network'
        @($run[0].options['vaultIds']) | Should -Be @($script:VaultA)
    }

    It 'with a context and no results, runs every row of the profile whatever the group of its module, and reads no catalog for a selection' {
        $rows = @((New-StageRow -Id 'vault-network'), (New-StageRow -Id 'asr-replication-health'), (New-StageRow -Id 'orphan-module'))
        Initialize-StageMocks -Row $rows -Descriptor @((New-GroupDescriptor -Id 'vault-network'), (New-GroupDescriptor -Id 'asr-replication-health' -Group 'replication-restore'))
        $context = [pscustomobject]@{ RunId = 'run-78'; SubscriptionId = $script:Sub; Region = 'westus'; SourceCellRg = 'rg-source'; TwinRg = 'rg-twin'; CellType = 'forensic'; ArtifactsDir = (Join-Path $TestDrive 'given-rows'); Manifest = [pscustomobject]@{}; DeadlineUtc = $null }
        $null = New-Item -ItemType Directory -Path $context.ArtifactsDir
        $null = Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub }) -Baseline $script:BaselinePath -Context $context
        (@($script:Seen.Run[0].Profile | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'vault-network,asr-replication-health,orphan-module'
        $script:Seen.Catalog.Count | Should -Be 0
    }

    It 'with a context and a profile and no results, runs every row of that profile whatever the group of its module' {
        $rows = @((New-StageRow -Id 'asr-replication-health'), (New-StageRow -Id 'vault-cmk'))
        Initialize-StageMocks -Descriptor @((New-GroupDescriptor -Id 'asr-replication-health' -Group 'replication-restore'), (New-GroupDescriptor -Id 'vault-cmk'))
        $context = [pscustomobject]@{ RunId = 'run-79'; SubscriptionId = $script:Sub; Region = 'westus'; SourceCellRg = 'rg-source'; TwinRg = 'rg-twin'; CellType = 'forensic'; ArtifactsDir = (Join-Path $TestDrive 'given-profile'); Manifest = [pscustomobject]@{}; DeadlineUtc = $null }
        $null = New-Item -ItemType Directory -Path $context.ArtifactsDir
        $null = Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub }) -Baseline $script:BaselinePath -Context $context -Profile $rows
        (@($script:Seen.Run[0].Profile | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'asr-replication-health,vault-cmk'
        $script:Seen.Profile.Count | Should -Be 0
    }

    It 'reads no catalog when it only assembles the results of a run: only a standalone call selects rows' {
        Initialize-StageMocks -Descriptor @((New-GroupDescriptor -Id 'vault-network'))
        $run = New-Run -Skip @($script:ModuleOwner.Keys)
        $null = Get-ProtectionPosture -Scope $script:Scope -Baseline $script:BaselinePath -Context $run.Context -ModuleResults @() -Profile @(New-StageRow -Id 'vault-network')
        $script:Seen.Catalog.Count | Should -Be 0
        $script:Seen.Run.Count | Should -Be 0
    }
    }
}

Describe 'Get-ProtectionPosture (PIF-5): the real functions of the stage' {
    BeforeAll {
        # The one read that the real New-StageContext makes (the virtual networks of the placeholder twin group) goes through the seam Get-TwinVnetList:
        # a unit test never reaches Azure, so the seam fails, and New-StageContext, which never throws, leaves the network empty.
        Mock Get-TwinVnetList -ModuleName StageOrchestrator -MockWith { throw 'A unit test reaches no Azure.' }
    }

    It 'runs the whole standalone path with the real New-StageContext, Resolve-StageProfile and Invoke-StageModules over an empty stage folder, and leaves nothing behind' {
        $module = Get-Module -Name ProtectionPosture
        $empty = Join-Path $TestDrive 'empty-stage'
        $null = New-Item -ItemType Directory -Path $empty
        $saved = & $module { $script:StageFolder }
        $tempFolder = [System.IO.Path]::GetTempPath()
        $before = @(Get-ChildItem -LiteralPath $tempFolder -Filter 'forge-posture-*' -Directory -ErrorAction SilentlyContinue).Count
        try {
            & $module { param($Path) $script:StageFolder = $Path } $empty
            $report = Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub; sourceCellRg = 'rg-source' }) -Baseline $script:BaselinePath
        }
        finally { & $module { param($Path) $script:StageFolder = $Path } $saved }
        $report.scope.subscriptionId | Should -BeExactly $script:Sub
        $report.scope.sourceCellRg | Should -BeExactly 'rg-source'
        $report.gate.decision | Should -BeIn @('pass', 'warn', 'block')
        Test-ReaderSchema -Json (ConvertTo-Json -InputObject $report -Depth 20) -SchemaText $script:ReportSchemaText | Should -BeTrue
        @(Get-ChildItem -LiteralPath $tempFolder -Filter 'forge-posture-*' -Directory -ErrorAction SilentlyContinue).Count | Should -Be $before -Because 'the folder of the run is removed'
        Should -Invoke Get-TwinVnetList -ModuleName StageOrchestrator -Times 1 -Exactly
    }

    It 'with no profile rows given, the real orchestrator runs nothing and the gate says no-module-ran' {
        $report = Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $script:Sub }) -Baseline $script:BaselinePath -Profile @()
        $report.gate.decision | Should -BeExactly 'warn'
        @($report.gate.reasons) | Should -Be @('no-module-ran')
        @($report.vaults).Count | Should -Be 0
    }
}
