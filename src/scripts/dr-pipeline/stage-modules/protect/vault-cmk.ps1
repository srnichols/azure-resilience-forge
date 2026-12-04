#Requires -Version 7.4

<#
.SYNOPSIS
    The vault-cmk module (the stage-result contract and the posture report, with the checks of the check registry): grades the encryption key of every Recovery Services and Backup vault in
    scope against the protection baseline, and the protection of the key vault that holds a customer-managed key. It reads and never changes a setting: it does not change
    the key of a vault and does not change a key vault.

.DESCRIPTION
    Follows the stage-module entrypoint: -Context (the stage context that New-StageContext builds), -Options (the options of the descriptor) and -Preflight.
    A normal run returns one native stage-module result (stage protect, class protection-posture, category posture) and writes posture/vault-cmk.json under
    Context.ArtifactsDir (moduleId, checkedAt, vaults[], findings[], overrides[], coverage). It writes nothing else, prints nothing and returns nothing but the
    result. -WhatIf withholds the artifact and nothing else, because every call is a read.

    What it reports, for each vault of Get-VaultFacts (the vault facts library, read once for each run of a drill):
        vault-cmk.key-choice            A vault that uses a platform-managed key (keySource PlatformManaged) where the baseline requires a customer key: the baseline
                                        requires it when settings.requireCustomerManagedKey is true (false in the shipped baseline, so that it asks for nothing), and
                                        a baseline that does not list the check does not ask either (medium in the shipped baseline).
        vault-cmk.key-vault-protection  A vault that uses a customer-managed key (keySource CustomerManaged) whose key vault does not have both soft delete and purge
                                        protection turned on (high in the shipped baseline). A flag that the key vault does not report is not on.
    A check that the baseline does not list is not evaluated and reads nothing. A key source that is none of the two words is never a pass: the vault is counted in
    scope.failed.

    The reads beyond the facts, only for a customer-managed key whose protection check the baseline lists: GET <vault id>?api-version=2026-07-01 for the address of the key
    (properties.encryption.keyVaultProperties.keyUri of a Recovery Services vault, properties.encryptionSettings.keyVaultProperties.keyUri of a Backup vault), whose host
    names the key vault; then one Resource Graph query scoped to the subscription of the vault that returns the two flags of the key vault of that name
    (properties.enableSoftDelete and properties.enablePurgeProtection) and nothing else. The name of the key vault is checked against the strict form of a key vault
    name before it is put into the query text, and neither the address nor the name reaches a finding or the artifact. A key vault that Resource Graph does not return (the
    caller cannot read it, or it lies in another subscription) makes the check unavailable(rbac): the vault is counted in scope.failed with no key-vault-protection
    finding. A key in a managed HSM, an address that is not a key vault address, a failed read, the deadline and an answer that is not one row of two flags, or whose Truncated
    flag is not a boolean (a flag that is true gives timeout), also leave the
    vault in scope.failed (rbac, timeout, engine-error): a denied read is never a pass.

    Never better than what was read. The coverage unit is vaults. complete: every vault in scope was read and evaluated. partial: a vault that carries a read error
    or a value that no rule knows (scope.failed, reason rbac for a denied read, timeout, engine-error for any other), more vaults than Options.maxVaults or more findings
    than Options.maxFindings (reason vault-limit). unavailable: no vault was found (no-vaults-found), the options cannot be used (customer-config), the baseline cannot be
    read (baseline-invalid) or the facts could not be read at all (rbac, timeout, engine-error). not-applicable(provider-not-azure-backup): the manifest names a
    backup provider other than azure-backup, before any read. A denied read is never a pass. A vault whose type is neither Microsoft.RecoveryServices/vaults nor
    Microsoft.DataProtection/backupVaults (compared ordinally: another letter case, an empty text and a missing type included) is a failed unit that no finding is made from and
    that the artifact leaves out; a coverage reason of the facts that is not one of the words that Get-VaultFacts writes for its state is engine-error; and the reason of the result is
    the first of timeout, rbac, engine-error and vault-limit that a vault or the facts library holds. The artifact is closed (posture-module-artifact.schema.json): each member of a fact that
    the module owns is written as one of its documented values, as it was read, or as its documented unknown (the word Unknown, a null, or false for previewRegion), and a value that is not documented
    (another letter case, a text that is no word, a fraction or a negative number where a whole number of days is) fails the vault with engine-error, an evidence word that is not read or absent
    included (it is left out of the artifact), so that no run is complete with an artifact that the report would refuse.

    Overrides. When Options.overrides holds at least one override, Resolve-PostureOverride (PIF-4) judges them against the findings; the applied ones are written to
    the artifact, and a rejected one leaves its finding unchanged and adds the finding override-invalid that the function returns.

    -Preflight returns one row and has no side effect: the prerequisite is a vault that the caller can read (kind rbac); with none found the module is
    unavailable(no-vaults-found). It makes the one read that the prerequisite needs, which is the read of Get-VaultFacts that the run then reuses.

    The block between the two skeleton markers is the same text in the five vault security modules (vault-immutability, vault-resource-guard, vault-soft-delete,
    vault-network and vault-cmk), and the block between the two read markers is the same text in the three that read beyond the facts (vault-resource-guard,
    vault-network and vault-cmk); a test (VaultImmutability.Tests.ps1) compares the copies. The group has no shared helper file for scripts.

.PARAMETER Context
    The stage context. SubscriptionId, DeadlineUtc, ArtifactsDir, Stage and Manifest (spec.source.backupProvider) are read; nothing is changed.

.PARAMETER Options
    vaultIds (the vault resource ids to check, at most 100), maxVaults (1 to 100, default 25), maxFindings (1 to 1000, default 50) and overrides (at most 50).

.PARAMETER Preflight
    Returns the prerequisite row (id, ok, kind, message, remediation when not met) and does nothing else.

.EXAMPLE
    & ./vault-cmk.ps1 -Context $context -Options @{ maxVaults = 10 }
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '')]
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ==== what this module decides (begin) ====
$script:ModuleId = 'vault-cmk'
$script:KeyChoiceCheck = 'vault-cmk.key-choice'
$script:KeyVaultCheck = 'vault-cmk.key-vault-protection'
# The members of the fact that the closed artifact schema lists, each with its documented values and its documented unknown (the unknown fact of the reader, ProtectionPosture.psm1): the artifact
# holds these and no other (the report refuses an artifact with a member that it does not know), and each is written as one of its documented values, as it was read, or as its unknown.
$script:FactMember = @(
    @{ Name = 'keySource'; Kind = 'word'; Word = @('PlatformManaged', 'CustomerManaged', 'Unknown'); Unknown = 'Unknown' }
    @{ Name = 'infrastructureEncryption'; Kind = 'flag'; Unknown = $null; NullIsUnknown = $true }
    @{ Name = 'evidence'; Kind = 'word'; Word = @('read', 'absent'); Optional = $true }
)
# The address of a key in a key vault: https://<name>.vault.<suffix>/keys/<key>[/<version>]. The address of a key in a managed HSM (host managedhsm.<suffix>) does not
# match, so such a vault is left in scope.failed: this module reads key vaults only.
$script:KeyUriPattern = '(?i)\Ahttps://([a-z0-9][a-z0-9-]{1,22}[a-z0-9])\.vault\.(azure\.net|usgovcloudapi\.net|azure\.cn)/keys/[a-z0-9-]{1,127}(/[0-9a-f]{32})?/?\z'

# The matrix of the check registry for the key source: Choice says that the key-choice check applies (a platform-managed key); KeyVault says that the protection of
# the key vault is judged (a customer-managed key).
$script:KeySourceRule = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
$script:KeySourceRule['PlatformManaged'] = [pscustomobject]@{ Choice = $true; KeyVault = $false }
$script:KeySourceRule['CustomerManaged'] = [pscustomobject]@{ Choice = $false; KeyVault = $true }

function Get-KeyVaultName {
    # The name of the key vault that holds the key of a vault, from the address of the key in the GET of the vault: Ok, then Name; or Failure.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Vault, [Parameter(Mandatory)][pscustomobject]$Scan)

    $vaultId = (Get-PostureMember -InputObject $Vault -Name 'id').Value
    if (-not (Test-PostureVaultId -Value $vaultId)) { return [pscustomobject]@{ Ok = $false; Name = ''; Failure = 'engine-error' } }
    $context = $Scan
    $read = Invoke-PostureRead -Read { Get-PostureVaultDocument -Scan $context -VaultId $vaultId }
    if (-not $read.Ok) { return [pscustomobject]@{ Ok = $false; Name = ''; Failure = $read.Failure } }

    $isBackupVault = (Get-PostureVaultKind -Vault $Vault) -ceq 'Backup'
    $node = (Get-PostureMember -InputObject $read.Value -Name 'properties').Value
    foreach ($name in $(if ($isBackupVault) { 'encryptionSettings' } else { 'encryption' }), 'keyVaultProperties') { $node = (Get-PostureMember -InputObject $node -Name $name).Value }
    $keyUri = (Get-PostureMember -InputObject $node -Name 'keyUri').Value
    if ($keyUri -isnot [string]) { return [pscustomobject]@{ Ok = $false; Name = ''; Failure = 'engine-error' } }
    $match = [regex]::Match($keyUri, $script:KeyUriPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    if (-not $match.Success) { return [pscustomobject]@{ Ok = $false; Name = ''; Failure = 'engine-error' } }
    [pscustomobject]@{ Ok = $true; Name = $match.Groups[1].Value.ToLowerInvariant(); Failure = $null }
}

function Get-KeyVaultProtection {
    # The two flags of the key vault that holds the key of a vault: Ok, then SoftDelete and PurgeProtection (each $true, $false, or $null when the key vault does not
    # report it); or Failure, the kind of the read that did not answer (rbac when Resource Graph does not return the key vault).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Vault, [Parameter(Mandatory)][pscustomobject]$Scan)

    $keyVault = Get-KeyVaultName -Vault $Vault -Scan $Scan
    if (-not $keyVault.Ok) { return [pscustomobject]@{ Ok = $false; SoftDelete = $null; PurgeProtection = $null; Failure = $keyVault.Failure } }
    $vaultId = (Get-PostureMember -InputObject $Vault -Name 'id').Value
    $context = $Scan
    $subscription = Get-PostureVaultSubscription -VaultId $vaultId
    $query = "resources | where type =~ 'microsoft.keyvault/vaults' | where name =~ '$($keyVault.Name)' | project enableSoftDelete = properties.enableSoftDelete, enablePurgeProtection = properties.enablePurgeProtection | take 1"
    $read = Invoke-PostureRead -Read { Invoke-ScanAzGraph -Context $context -Query $query -SubscriptionId $subscription }
    if (-not $read.Ok) { return [pscustomobject]@{ Ok = $false; SoftDelete = $null; PurgeProtection = $null; Failure = $read.Failure } }
    $truncated = (Get-PostureMember -InputObject $read.Value -Name 'Truncated').Value
    if ($truncated -isnot [bool]) { return [pscustomobject]@{ Ok = $false; SoftDelete = $null; PurgeProtection = $null; Failure = 'engine-error' } }
    if ($truncated) { return [pscustomobject]@{ Ok = $false; SoftDelete = $null; PurgeProtection = $null; Failure = 'timeout' } }
    $rows = ConvertTo-PostureList -Value (Get-PostureMember -InputObject $read.Value -Name 'Rows').Value
    if ($null -eq $rows -or $rows.Count -gt 1) { return [pscustomobject]@{ Ok = $false; SoftDelete = $null; PurgeProtection = $null; Failure = 'engine-error' } }
    # Resource Graph returns only what the caller may read: no row is a key vault that the caller cannot see, which is a read that was denied.
    if ($rows.Count -eq 0) { return [pscustomobject]@{ Ok = $false; SoftDelete = $null; PurgeProtection = $null; Failure = 'rbac' } }
    $softDelete = (Get-PostureMember -InputObject $rows[0] -Name 'enableSoftDelete').Value
    $purgeProtection = (Get-PostureMember -InputObject $rows[0] -Name 'enablePurgeProtection').Value
    foreach ($flag in $softDelete, $purgeProtection) {
        if ($null -ne $flag -and $flag -isnot [bool]) { return [pscustomobject]@{ Ok = $false; SoftDelete = $null; PurgeProtection = $null; Failure = 'engine-error' } }
    }
    [pscustomobject]@{ Ok = $true; SoftDelete = $softDelete; PurgeProtection = $purgeProtection; Failure = $null }
}

function Test-CustomerKeyRequired {
    # Whether the baseline asks for a customer-managed key: settings.requireCustomerManagedKey is the boolean true. A baseline without the setting, or with another value, does
    # not ask for one (the shipped baseline says false).
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][pscustomobject]$Baseline)

    $settings = (Get-PostureMember -InputObject $Baseline -Name 'settings').Value
    $required = (Get-PostureMember -InputObject $settings -Name 'requireCustomerManagedKey').Value
    $required -is [bool] -and $required
}

function Get-VaultEvaluation {
    # One vault: the findings of this module, the kind of the failure that stops it from being fully read (or $null), and the facts that it owns.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Vault,
        [Parameter(Mandatory)][pscustomobject]$Baseline,
        [Parameter(Mandatory)][pscustomobject]$Scan
    )

    $findings = [System.Collections.Generic.List[object]]::new()
    $failure = Get-PostureReadErrorKind -Vault $Vault
    $fact = Get-PostureFact -Vault $Vault -Name 'cmk'
    $keySource = (Get-PostureMember -InputObject $fact -Name 'keySource').Value

    $rule = Find-PostureRule -Rule $script:KeySourceRule -Value $keySource
    if ($null -eq $rule) { $failure = Merge-PostureFailure -Current $failure -Candidate 'engine-error' }
    else {
        if ($rule.Choice -and (Test-PostureCheck -Baseline $Baseline -Check $script:KeyChoiceCheck) -and (Test-CustomerKeyRequired -Baseline $Baseline)) {
            $findings.Add((Get-PostureModuleFinding -Check $script:KeyChoiceCheck -Vault $Vault -Baseline $Baseline -Detail (Get-PostureDetail -Fact $fact -Text "key source $keySource")))
        }
        if ($rule.KeyVault -and (Test-PostureCheck -Baseline $Baseline -Check $script:KeyVaultCheck)) {
            $protection = Get-KeyVaultProtection -Vault $Vault -Scan $Scan
            if (-not $protection.Ok) { $failure = Merge-PostureFailure -Current $failure -Candidate $protection.Failure }
            elseif (-not ([object]::Equals($protection.SoftDelete, $true) -and [object]::Equals($protection.PurgeProtection, $true))) {
                $word = { param($Flag) if ([object]::Equals($Flag, $true)) { 'on' } elseif ([object]::Equals($Flag, $false)) { 'off' } else { 'not reported' } }
                $detail = 'key vault: soft delete {0}, purge protection {1}' -f (& $word $protection.SoftDelete), (& $word $protection.PurgeProtection)
                $findings.Add((Get-PostureModuleFinding -Check $script:KeyVaultCheck -Vault $Vault -Baseline $Baseline -Detail $detail))
            }
        }
    }

    $written = ConvertTo-PostureArtifactFact -Fact $fact -Member $script:FactMember
    if ($written.Replaced) { $failure = Merge-PostureFailure -Current $failure -Candidate 'engine-error' }

    [pscustomobject]@{ Finding = $findings.ToArray(); Failure = $failure; Fact = [ordered]@{ cmk = $written.Fact } }
}
# ==== what this module decides (end) ====

# ==== reads that look beyond the facts (begin): the same text in the three scripts that make one ====
$script:ArmApiVersion = '2026-07-01'
$script:VaultIdPattern = '(?i)\A/subscriptions/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/resourceGroups/[a-z0-9._-]{1,90}/providers/Microsoft\.(RecoveryServices/vaults|DataProtection/backupVaults)/[a-z0-9-]{2,50}\z'

function Test-PostureVaultId {
    # Whether a value is the resource id of a Recovery Services or Backup vault, in the strict form that the reads of this module build a request from (no
    # character that az rest refuses or that a query would have to escape).
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [string] -and [regex]::IsMatch($Value, $script:VaultIdPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
}

function Get-PostureVaultSubscription {
    # The subscription id of a vault id that Test-PostureVaultId accepted.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$VaultId)

    $VaultId.Split('/')[2]
}

function Invoke-PostureRead {
    # One read, turned into { Ok, Value, Failure }: a read that fails is a kind (rbac, timeout or engine-error), never an exception, so that the module can go on with
    # the other checks of the vault.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][scriptblock]$Read)

    try { [pscustomobject]@{ Ok = $true; Value = (& $Read); Failure = $null } }
    catch { [pscustomobject]@{ Ok = $false; Value = $null; Failure = (Get-PostureFailureKind -ErrorRecord $_) } }
}

function Get-PostureVaultDocument {
    # The vault itself: GET <vault id>?api-version=..., the one ARM read that these modules make beyond the facts.
    [CmdletBinding()]
    [OutputType([object])]
    param([Parameter(Mandatory)][pscustomobject]$Scan, [Parameter(Mandatory)][string]$VaultId)

    Invoke-ScanAzRest -Context $Scan -Uri ($VaultId + '?api-version=' + $script:ArmApiVersion)
}
# ==== reads that look beyond the facts (end) ====

# ==== skeleton of the vault security modules (begin): the same text in the five scripts ====
# Plain imports without a forced reload: a test that mocks a command of a library keeps its mock.
$libDir = Join-Path $PSScriptRoot '..' '..' 'lib'
Import-Module (Join-Path $libDir 'ScanJson.psm1')
Import-Module (Join-Path $libDir 'ScanEngine.Common.psm1')
Import-Module (Join-Path $libDir 'ScanQuery.psm1')
Import-Module (Join-Path $libDir 'StageModule.Common.psm1')
# The four functions of the posture libraries are resolved by name, and the real libraries are imported only when a name is not defined: a caller that
# defined them (a test, the posture stubs) keeps them.
$sharedFunction = @('Get-VaultFacts', 'Read-PostureBaseline', 'New-PostureFinding', 'Resolve-PostureOverride')
if (@($sharedFunction | Where-Object { $null -eq (Get-Command -Name $_ -CommandType Function -ErrorAction SilentlyContinue) }).Count -gt 0) {
    Import-Module (Join-Path $libDir 'VaultFacts.psm1')
    Import-Module (Join-Path $libDir 'ProtectionPosture.psm1')
}

$script:ModuleVersion = '1.0.0'
$script:AzureBackupProvider = 'azure-backup'
$script:BaselinePath = Join-Path $PSScriptRoot '..' '..' '..' '..' 'manifests' 'catalog' 'posture-baselines' 'forge-protection-baseline.json'
$script:MaxVaultIds = 100
$script:MaxOverrides = 50
$script:CountOption = @(
    @{ Name = 'maxVaults'; Default = 25; Minimum = 1; Maximum = 100 }
    @{ Name = 'maxFindings'; Default = 50; Minimum = 1; Maximum = 1000 }
)
# Why a vault, or the whole run, is not fully covered, most important first: a timeout means that the run did not finish reading, so every other reading is
# uncertain and the operator must see it first (the order of the facts library, of restore-readiness and of the inventory).
$script:FailureOrder = @('timeout', 'rbac', 'engine-error')
# The reasons that Get-VaultFacts writes in the coverage of its answer, for a partial one and for an unavailable one: a reason that is none of them for the state, in another
# spelling or as any other word, is engine-error and is never passed on.
$script:FactsPartialReason = @('timeout', 'rbac', 'engine-error', 'vault-limit')
$script:FactsUnavailableReason = @('rbac', 'timeout', 'engine-error', 'no-vaults-found')
# The two vault types that the facts library writes and that the closed artifact schema lists: a vault of any other type is Unknown.
$script:RecoveryServicesVaultType = 'Microsoft.RecoveryServices/vaults'
$script:BackupVaultType = 'Microsoft.DataProtection/backupVaults'
# The characters of a detail that the title of a finding keeps: New-PostureFinding cuts a longer one in the middle of a word.
$script:DetailLimit = 80
# The order of severities, for lowering a finding to the cap of a softer value. The vocabulary itself is the baseline's (ProtectionPosture.psm1).
$script:SeverityRank = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
foreach ($pair in @(@('info', 0), @('low', 1), @('medium', 2), @('high', 3), @('critical', 4))) { $script:SeverityRank[[string]$pair[0]] = [int]$pair[1] }

function Get-PostureMember {
    # One member of a dictionary or of an object, by its exact name, as { Found, Value }: a list stays a list, and a member that holds $null is found.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -ne $InputObject) {
        if ($InputObject -is [System.Collections.IDictionary]) {
            foreach ($key in $InputObject.Keys) {
                if ([string]::Equals([string]$key, $Name, [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Found = $true; Value = $InputObject[$key] } }
            }
        }
        elseif ($InputObject -isnot [string] -and $InputObject -isnot [System.ValueType]) {
            foreach ($property in $InputObject.PSObject.Properties) {
                if ([string]::Equals($property.Name, $Name, [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Found = $true; Value = $property.Value } }
            }
        }
    }
    [pscustomobject]@{ Found = $false; Value = $null }
}

function Set-PostureMember {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][object]$InputObject, [Parameter(Mandatory)][string]$Name, [AllowNull()][object]$Value)

    if ($InputObject -is [System.Collections.IDictionary]) { $InputObject[$Name] = $Value; return }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -ne $property) { $property.Value = $Value }
    else { Add-Member -InputObject $InputObject -NotePropertyName $Name -NotePropertyValue $Value }
}

function ConvertTo-PostureList {
    # The items of a list, or $null for a value that is not a list (a string, a dictionary, a number, $null).
    [CmdletBinding()]
    [OutputType([object[]])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value -or $Value -is [string] -or $Value -is [System.Collections.IDictionary] -or $Value -isnot [System.Collections.IEnumerable]) { return $null }
    , [object[]]@($Value)
}

function Test-PostureCheck {
    # Whether the baseline lists the check: a check that it does not list is not evaluated.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][pscustomobject]$Baseline, [Parameter(Mandatory)][string]$Check)

    $checks = (Get-PostureMember -InputObject $Baseline -Name 'checks').Value
    (Get-PostureMember -InputObject $checks -Name $Check).Found
}

function Get-PostureOption {
    # The options of the descriptor, checked: Problem names the first option that cannot be used (the module is then unavailable(customer-config)).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Option)

    $problem = $null
    $count = @{}
    foreach ($rule in $script:CountOption) {
        $count[$rule.Name] = $rule.Default
        if (-not $Option.ContainsKey($rule.Name)) { continue }
        $number = ConvertTo-ScanDouble -Value $Option[$rule.Name]
        if ($null -eq $number -or $number -lt $rule.Minimum -or $number -gt $rule.Maximum -or $number -ne [System.Math]::Floor($number)) {
            if ($null -eq $problem) { $problem = $rule.Name }
        }
        else { $count[$rule.Name] = [int]$number }
    }

    [string[]]$vaultId = @()
    if ($Option.ContainsKey('vaultIds')) {
        $items = ConvertTo-PostureList -Value $Option['vaultIds']
        if ($null -eq $items -or $items.Count -gt $script:MaxVaultIds -or @($items | Where-Object { $_ -isnot [string] -or [string]::IsNullOrWhiteSpace($_) }).Count -gt 0) {
            if ($null -eq $problem) { $problem = 'vaultIds' }
        }
        else { $vaultId = [string[]]$items }
    }

    [object[]]$override = @()
    if ($Option.ContainsKey('overrides') -and $null -ne $Option['overrides']) {
        $items = ConvertTo-PostureList -Value $Option['overrides']
        if ($null -eq $items -or $items.Count -gt $script:MaxOverrides -or @($items | Where-Object { $null -eq $_ -or $_ -is [string] -or $_ -is [System.ValueType] -or $_ -is [System.Collections.IList] }).Count -gt 0) {
            if ($null -eq $problem) { $problem = 'overrides' }
        }
        else { $override = [object[]]$items }
    }

    [pscustomobject]@{ Problem = $problem; MaxVaults = [int]$count['maxVaults']; MaxFindings = [int]$count['maxFindings']; VaultId = $vaultId; Override = $override }
}

function Get-PostureFactOption {
    # The options that Get-VaultFacts takes: the vault limit and, when the caller named vaults, their ids.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][pscustomobject]$Setting)

    $factOption = @{ maxVaults = $Setting.MaxVaults }
    if ($Setting.VaultId.Count -gt 0) { $factOption['vaultIds'] = $Setting.VaultId }
    $factOption
}

function Get-PostureProvider {
    # The backup provider that the manifest names: spec.source.backupProvider, else partner:<backupPartner> (the deprecated member), else $null.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Scan)

    $node = $Scan
    foreach ($name in 'Manifest', 'spec', 'source') {
        $member = Get-PostureMember -InputObject $node -Name $name
        if (-not $member.Found) { return $null }
        $node = $member.Value
    }
    $provider = Get-PostureMember -InputObject $node -Name 'backupProvider'
    if ($provider.Found -and $provider.Value -is [string] -and $provider.Value.Length -gt 0) { return $provider.Value }
    $partner = Get-PostureMember -InputObject $node -Name 'backupPartner'
    if ($partner.Found -and $partner.Value -is [string] -and $partner.Value.Length -gt 0) { return ('partner:' + $partner.Value) }
    $null
}

function Get-PostureStage {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Scan)

    $stage = (Get-PostureMember -InputObject $Scan -Name 'Stage').Value
    if ($stage -is [string] -and $stage.Length -gt 0) { return $stage }
    'protect'
}

function Get-PostureFailureKind {
    # What a failed read means for coverage: timeout (the deadline), rbac (HTTP 401 or 403) or engine-error (anything else).
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $exception = $ErrorRecord.Exception
    if ($exception -is [ScanDeadlineExceeded]) { return 'timeout' }
    if ($exception -is [ScanAzRestFailed] -and $exception.StatusCode -is [int] -and ($exception.StatusCode -eq 401 -or $exception.StatusCode -eq 403)) { return 'rbac' }
    'engine-error'
}

function Get-PostureReadErrorKind {
    # The failure kind of the read errors that a vault carries ($null when it carries none). An entry is a text or an object with a reason, code or kind.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Vault)

    $entries = Get-PostureMember -InputObject $Vault -Name 'readErrors'
    if (-not $entries.Found -or $null -eq $entries.Value) { return $null }
    $kinds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($entry in @($entries.Value)) {
        $text = $entry
        if ($entry -isnot [string]) {
            $text = $null
            foreach ($name in 'reason', 'code', 'kind') {
                $member = Get-PostureMember -InputObject $entry -Name $name
                if ($member.Found -and $member.Value -is [string]) { $text = $member.Value; break }
            }
        }
        $kind = 'engine-error'
        if ($text -is [string] -and [string]::Equals($text, 'rbac', [System.StringComparison]::Ordinal)) { $kind = 'rbac' }
        elseif ($text -is [string] -and [string]::Equals($text, 'timeout', [System.StringComparison]::Ordinal)) { $kind = 'timeout' }
        $null = $kinds.Add($kind)
    }
    foreach ($kind in $script:FailureOrder) { if ($kinds.Contains($kind)) { return $kind } }
    $null
}

function Get-PostureDetail {
    # The detail of a finding: the text, and the evidence marker of the fact (an optional string member) when the facts library sets one and the whole detail still fits in the
    # characters that the title keeps (New-PostureFinding cuts a longer detail in the middle of a word).
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Fact, [Parameter(Mandatory)][string]$Text)

    $evidence = Get-PostureMember -InputObject $Fact -Name 'evidence'
    if ($evidence.Found -and $evidence.Value -is [string] -and $evidence.Value.Length -gt 0) {
        $marked = '{0}; evidence {1}' -f $Text, $evidence.Value
        if ($marked.Length -le $script:DetailLimit) { return $marked }
    }
    $Text
}

function Get-PostureSeverity {
    # The severity of a finding: the one of the baseline, lowered to the cap of a softer value and never raised by it.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Severity, [AllowEmptyString()][string]$Cap = '')

    if ($Cap.Length -eq 0 -or -not $script:SeverityRank.ContainsKey($Severity) -or -not $script:SeverityRank.ContainsKey($Cap)) { return $Severity }
    if ($script:SeverityRank[$Cap] -lt $script:SeverityRank[$Severity]) { return $Cap }
    $Severity
}

function Merge-PostureFailure {
    # The more important of two failure kinds (timeout, then rbac, then engine-error); $null or an empty text means none.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Current, [AllowNull()][AllowEmptyString()][string]$Candidate)

    if ([string]::IsNullOrEmpty($Candidate)) { return $Current }
    if ([string]::IsNullOrEmpty($Current)) { return $Candidate }
    if ([array]::IndexOf($script:FailureOrder, $Candidate) -lt [array]::IndexOf($script:FailureOrder, $Current)) { return $Candidate }
    $Current
}

function Find-PostureRule {
    # The rule of a value in a table that is keyed by exact (ordinal) words, or $null: a value that is not a text, or a word that no rule names, has none.
    [CmdletBinding()]
    [OutputType([object])]
    param([Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, object]]$Rule, [AllowNull()][object]$Value)

    $found = $null
    if ($Value -is [string] -and $Rule.TryGetValue($Value, [ref]$found)) { return $found }
    $null
}

function Get-PostureFact {
    # The fact of a vault by name (facts.<name>), or $null when the vault carries none.
    [CmdletBinding()]
    [OutputType([object])]
    param([AllowNull()][object]$Vault, [Parameter(Mandatory)][string]$Name)

    (Get-PostureMember -InputObject (Get-PostureMember -InputObject $Vault -Name 'facts').Value -Name $Name).Value
}

function Get-PostureVaultKind {
    # The kind of a vault from its type, compared ordinally with the two documented types: RecoveryServices (Microsoft.RecoveryServices/vaults), Backup (Microsoft.DataProtection/backupVaults)
    # or Unknown for any other text (another letter case, an empty text, a number and a type that is missing included).
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Vault)

    $type = (Get-PostureMember -InputObject $Vault -Name 'type').Value
    if ($type -is [string] -and [string]::Equals($type, $script:RecoveryServicesVaultType, [System.StringComparison]::Ordinal)) { return 'RecoveryServices' }
    if ($type -is [string] -and [string]::Equals($type, $script:BackupVaultType, [System.StringComparison]::Ordinal)) { return 'Backup' }
    'Unknown'
}

function ConvertTo-PostureArtifactValue {
    # One member of a fact as the closed artifact schema holds it. The descriptor says what the schema lists: Kind word (Word: the documented words, compared ordinally), count (a whole number of
    # at least 0 that a long holds, written as a long) or flag (a boolean); Unknown, what is written for a value that is not documented (the word Unknown, a null, or false); NullIsUnknown, a member that
    # is null or missing is that unknown and no complaint (without it a missing member is not documented either); Optional, the member is left out when it is null, missing or not documented.
    # Replaced says that a value was not documented, so the vault is a failed unit: the artifact never holds a word as it came.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][hashtable]$Descriptor)

    $written = [pscustomobject]@{ Value = $null; Omit = $false; Replaced = $false }
    if ($null -eq $Value) {
        if ($Descriptor.ContainsKey('NullIsUnknown')) { $written.Value = $Descriptor['Unknown'] }
        elseif ($Descriptor.ContainsKey('Optional')) { $written.Omit = $true }
        else { $written.Value = $Descriptor['Unknown']; $written.Replaced = $true }
        return $written
    }
    $documented = $false
    switch -CaseSensitive ($Descriptor['Kind']) {
        'word' {
            $documented = $Value -is [string] -and [array]::IndexOf($Descriptor['Word'], $Value) -ge 0
            if ($documented) { $written.Value = $Value }
        }
        'count' {
            $number = ConvertTo-ScanDouble -Value $Value
            $documented = $null -ne $number -and $number -ge 0 -and $number -lt 9223372036854775808.0 -and $number -eq [System.Math]::Floor($number)
            if ($documented) { $written.Value = [long]$number }
        }
        'flag' {
            $documented = $Value -is [bool]
            if ($documented) { $written.Value = $Value }
        }
    }
    if (-not $documented) {
        $written.Replaced = $true
        if ($Descriptor.ContainsKey('Optional')) { $written.Omit = $true } else { $written.Value = $Descriptor['Unknown'] }
    }
    $written
}

function ConvertTo-PostureArtifactFact {
    # A fact of one vault as the closed artifact schema holds it: the members of -Member in their order, each one of its documented values or its documented unknown (ConvertTo-PostureArtifactValue),
    # and no member that no schema lists (the report would refuse the whole artifact for one that the facts library may add later). Replaced says that a member was not documented, so the vault is a
    # failed unit. A fact that is missing is left out with no complaint (the reader takes it as the unknown fact, and the rule of the module fails the vault for what it needs); a fact that is no object
    # (a text, a number, a boolean) is left out and is not documented.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Fact, [Parameter(Mandatory)][hashtable[]]$Member)

    if ($null -eq $Fact) { return [pscustomobject]@{ Fact = $null; Replaced = $false } }
    if ($Fact -is [string] -or $Fact -is [System.ValueType]) { return [pscustomobject]@{ Fact = $null; Replaced = $true } }
    $written = [ordered]@{}
    $replaced = $false
    foreach ($descriptor in $Member) {
        $converted = ConvertTo-PostureArtifactValue -Value (Get-PostureMember -InputObject $Fact -Name ([string]$descriptor['Name'])).Value -Descriptor $descriptor
        if ($converted.Replaced) { $replaced = $true }
        if (-not $converted.Omit) { $written[[string]$descriptor['Name']] = $converted.Value }
    }
    [pscustomobject]@{ Fact = $written; Replaced = $replaced }
}

function Get-PostureModuleFinding {
    # One finding from New-PostureFinding (PIF-3): the library takes the severity of the variant that -Detail names (or of the check) from the baseline and caps it at medium for
    # -Preview, so the cap of a preview region has one owner. The module only lowers the severity to -Cap, the cap that the registry gives the value, and never raises it. A
    # finding that carries no resource reference gets the id of the vault, which is what an override matches on.
    [CmdletBinding()]
    [OutputType([object])]
    param(
        [Parameter(Mandatory)][string]$Check,
        [Parameter(Mandatory)][pscustomobject]$Vault,
        [Parameter(Mandatory)][pscustomobject]$Baseline,
        [AllowEmptyString()][string]$Cap = '',
        [switch]$Preview,
        [AllowEmptyString()][string]$Detail = ''
    )

    $arguments = @{ Check = $Check; Vault = $Vault; Baseline = $Baseline }
    if ($Preview) { $arguments['Preview'] = $true }
    if ($Detail.Length -gt 0) { $arguments['Detail'] = $Detail }
    $finding = New-PostureFinding @arguments
    if ($null -eq $finding -or $finding -is [System.Array] -or $finding -is [string] -or $finding -is [System.ValueType]) {
        throw [System.InvalidOperationException]::new('New-PostureFinding did not return one finding object.')
    }
    $severity = (Get-PostureMember -InputObject $finding -Name 'severity').Value
    if ($severity -isnot [string]) { throw [System.InvalidOperationException]::new('New-PostureFinding returned a finding with no severity.') }
    Set-PostureMember -InputObject $finding -Name 'severity' -Value (Get-PostureSeverity -Severity $severity -Cap $Cap)
    if (-not (Get-PostureMember -InputObject $finding -Name 'resourceRef').Found) {
        $vaultId = (Get-PostureMember -InputObject $Vault -Name 'id').Value
        if ($vaultId -is [string] -and $vaultId.Length -gt 0) { Set-PostureMember -InputObject $finding -Name 'resourceRef' -Value $vaultId }
    }
    $finding
}

function Get-PostureModuleResult {
    # The native stage-module result (valid by construction); the mode and the required flag are the orchestrator's to stamp.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][datetime]$StartedAt,
        [Parameter(Mandatory)][string]$Stage,
        [Parameter(Mandatory)][string]$State,
        [AllowEmptyString()][string]$Reason = '',
        [AllowNull()][object]$Scope = $null,
        [AllowNull()][AllowEmptyCollection()][object[]]$Finding = @(),
        [AllowEmptyString()][string]$ArtifactPath = '',
        [AllowEmptyCollection()][string[]]$Source = @()
    )

    $completedAt = [datetime]::UtcNow
    if ($completedAt -lt $StartedAt) { $completedAt = $StartedAt }
    $parameters = @{
        Stage = $Stage; ModuleId = $script:ModuleId; ModuleVersion = $script:ModuleVersion; ModuleClass = 'protection-posture'; Maturity = 'ga'
        Source = [string[]]@($Source); StartedAt = $StartedAt; CompletedAt = $completedAt; CoverageState = $State
    }
    if ($Reason.Length -gt 0) { $parameters['Reason'] = $Reason }
    if ($null -ne $Scope) { $parameters['Scope'] = $Scope }
    if (@($Finding).Count -gt 0) { $parameters['Finding'] = @($Finding) }
    if ($ArtifactPath.Length -gt 0) { $parameters['ArtifactPath'] = $ArtifactPath }
    New-StageModuleResult @parameters
}

function Write-PostureArtifact {
    # posture/<module-id>.json under Context.ArtifactsDir: the only file that a module writes. It returns the relative path, or an empty text when nothing
    # was written (no folder, -WhatIf, or a folder that cannot be written, which is a warning and never an error of the run).
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Scan, [Parameter(Mandatory)][System.Collections.IDictionary]$Document)

    $folder = (Get-PostureMember -InputObject $Scan -Name 'ArtifactsDir').Value
    if ($folder -isnot [string] -or $folder.Length -eq 0) { return '' }
    $relative = 'posture/{0}.json' -f $script:ModuleId
    if (-not $PSCmdlet.ShouldProcess($relative, 'Write the posture artifact')) { return '' }
    try {
        $directory = [System.IO.Path]::Combine($folder, 'posture')
        $null = [System.IO.Directory]::CreateDirectory($directory)
        [System.IO.File]::WriteAllText([System.IO.Path]::Combine($directory, ($script:ModuleId + '.json')), (ConvertTo-ScanJson -InputObject $Document -Depth 20), [System.Text.UTF8Encoding]::new($false))
    }
    catch {
        Write-Warning ('The posture artifact of {0} was not written ({1}).' -f $script:ModuleId, $_.Exception.GetType().Name)
        return ''
    }
    $relative
}

function Get-SortedPostureFinding {
    # The findings in the order of the report: severity (critical first, info last), then the check id, then the vault id (resourceRef), compared ordinally, then the position in which the findings came,
    # so that the cut of Options.maxFindings drops the least severe first and two runs over the same facts cut alike. A severity that is none of the five cannot be here: New-PostureFinding
    # refuses it before a finding reaches the cut.
    [CmdletBinding()]
    [OutputType([object[]])]
    param([AllowNull()][AllowEmptyCollection()][object[]]$Finding)

    $entries = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($Finding)) {
        $reference = (Get-PostureMember -InputObject $item -Name 'resourceRef').Value
        $entries.Add([pscustomobject]@{
                Item      = $item
                Rank      = $script:SeverityRank[[string](Get-PostureMember -InputObject $item -Name 'severity').Value]
                Id        = [string](Get-PostureMember -InputObject $item -Name 'id').Value
                Reference = $(if ($reference -is [string]) { $reference } else { '' })
                Position  = $entries.Count
            })
    }
    $entries.Sort([System.Comparison[object]] {
            param($left, $right)
            $order = $right.Rank.CompareTo($left.Rank)
            if ($order -eq 0) { $order = [string]::CompareOrdinal($left.Id, $right.Id) }
            if ($order -eq 0) { $order = [string]::CompareOrdinal($left.Reference, $right.Reference) }
            if ($order -eq 0) { $order = $left.Position.CompareTo($right.Position) }
            $order
        })
    , [object[]]@($entries | ForEach-Object { $_.Item })
}

function Complete-PostureRun {
    # Builds the result, writes the artifact (which holds the coverage of the result) and returns the result with the pointer to the artifact.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Scan,
        [Parameter(Mandatory)][datetime]$StartedAt,
        [Parameter(Mandatory)][string]$State,
        [AllowEmptyString()][string]$Reason = '',
        [AllowNull()][object]$Scope = $null,
        [AllowEmptyCollection()][object[]]$Finding = @(),
        [AllowEmptyCollection()][object[]]$AllFinding = @(),
        [AllowEmptyCollection()][object[]]$Entry = @(),
        [AllowEmptyCollection()][object[]]$Applied = @(),
        [AllowEmptyCollection()][string[]]$Source = @()
    )

    $built = @{ StartedAt = $StartedAt; Stage = (Get-PostureStage -Scan $Scan); State = $State; Reason = $Reason; Scope = $Scope; Finding = $Finding; Source = $Source }
    $result = Get-PostureModuleResult @built
    $document = [ordered]@{
        moduleId  = $script:ModuleId
        checkedAt = $result.completedAt
        vaults    = $Entry
        findings  = $AllFinding
        overrides = $Applied
        coverage  = $result.coverage
    }
    $path = Write-PostureArtifact -Scan $Scan -Document $document
    if ($path.Length -eq 0) { return $result }
    $built['ArtifactPath'] = $path
    Get-PostureModuleResult @built
}

function Get-PosturePreflight {
    # The one prerequisite row: a vault that the caller can read. Nothing is read for a manifest that names another backup provider, or for options that
    # cannot be used. The read of the prerequisite is the one that Get-VaultFacts memoizes for the run.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Scan,
        [Parameter(Mandatory)][pscustomobject]$Setting,
        [Parameter(Mandatory)][bool]$Applies
    )

    if (-not $Applies) {
        return [pscustomobject]@{ id = 'no-vaults-found'; ok = $true; kind = 'rbac'; message = 'The manifest names another backup provider: nothing is read, and the module reports not-applicable.' }
    }
    if ($null -ne $Setting.Problem) {
        return [pscustomobject]@{
            id          = 'customer-config'
            ok          = $false
            kind        = 'customer-config'
            message     = "The option $($Setting.Problem) cannot be used."
            remediation = 'Correct the options of the module in the profile; the descriptor of the module names the range of each option.'
        }
    }
    $found = $false
    try {
        $facts = Get-VaultFacts -Context $Scan -Options (Get-PostureFactOption -Setting $Setting)
        $found = @((Get-PostureMember -InputObject $facts -Name 'vaults').Value | Where-Object { $null -ne $_ }).Count -gt 0
    }
    catch {
        if ($_.Exception -is [ScanDeadlineExceeded]) { throw }
        $found = $false
    }
    if ($found) {
        return [pscustomobject]@{ id = 'no-vaults-found'; ok = $true; kind = 'rbac'; message = 'A Recovery Services or Backup vault in scope can be read.' }
    }
    [pscustomobject]@{
        id          = 'no-vaults-found'
        ok          = $false
        kind        = 'rbac'
        message     = 'No Recovery Services or Backup vault that the caller can read was found in scope.'
        remediation = 'Grant Reader on the subscription and Backup Reader on the vault to the identity of the drill, or name the vaults in the options.'
    }
}

function Invoke-PostureModule {
    # The run: the options and the provider, the baseline, the facts, the vaults one after the other, the overrides, the coverage and the result.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Scan,
        [Parameter(Mandatory)][hashtable]$Option,
        [Parameter(Mandatory)][bool]$PreflightOnly
    )

    $startedAt = [datetime]::UtcNow
    $setting = Get-PostureOption -Option $Option
    $provider = Get-PostureProvider -Scan $Scan
    $applies = $null -eq $provider -or [string]::Equals($provider, $script:AzureBackupProvider, [System.StringComparison]::Ordinal)
    if ($PreflightOnly) { return (Get-PosturePreflight -Scan $Scan -Setting $setting -Applies $applies) }

    $common = @{ Scan = $Scan; StartedAt = $startedAt }
    if (-not $applies) { return (Complete-PostureRun @common -State 'not-applicable' -Reason 'provider-not-azure-backup') }
    if ($null -ne $setting.Problem) { return (Complete-PostureRun @common -State 'unavailable' -Reason 'customer-config') }

    try { $baseline = Read-PostureBaseline -Path $script:BaselinePath }
    catch { return (Complete-PostureRun @common -State 'unavailable' -Reason 'baseline-invalid') }
    try { $facts = Get-VaultFacts -Context $Scan -Options (Get-PostureFactOption -Setting $setting) }
    catch { return (Complete-PostureRun @common -State 'unavailable' -Reason (Get-PostureFailureKind -ErrorRecord $_)) }

    $factsCoverage = (Get-PostureMember -InputObject $facts -Name 'coverage').Value
    $factsState = (Get-PostureMember -InputObject $factsCoverage -Name 'state').Value
    $factsReason = (Get-PostureMember -InputObject $factsCoverage -Name 'reason').Value
    $isFactsState = { param([string]$Word) $factsState -is [string] -and [string]::Equals($factsState, $Word, [System.StringComparison]::Ordinal) }
    $knownReason = if (& $isFactsState 'unavailable') { $script:FactsUnavailableReason } else { $script:FactsPartialReason }
    if ($factsReason -isnot [string] -or [array]::IndexOf($knownReason, $factsReason) -lt 0) { $factsReason = 'engine-error' }
    if (-not ((& $isFactsState 'complete') -or (& $isFactsState 'partial'))) {
        return (Complete-PostureRun @common -State 'unavailable' -Reason $(if (& $isFactsState 'unavailable') { $factsReason } else { 'engine-error' }))
    }
    $vaults = @((Get-PostureMember -InputObject $facts -Name 'vaults').Value | Where-Object { $null -ne $_ })
    if ($vaults.Count -eq 0) { return (Complete-PostureRun @common -State 'unavailable' -Reason 'no-vaults-found') }
    $factsSkipped = ConvertTo-ScanDouble -Value (Get-PostureMember -InputObject (Get-PostureMember -InputObject $factsCoverage -Name 'scope').Value -Name 'skipped').Value

    $findings = [System.Collections.Generic.List[object]]::new()
    $entries = [System.Collections.Generic.List[object]]::new()
    $failure = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $inspected = 0
    $failed = 0
    $timedOut = 0
    $skipped = if ($null -ne $factsSkipped -and $factsSkipped -ge 0 -and $factsSkipped -eq [System.Math]::Floor($factsSkipped) -and $factsSkipped -le [int]::MaxValue) { [int]$factsSkipped } else { 0 }
    $expired = $false
    for ($index = 0; $index -lt $vaults.Count; $index++) {
        if ($index -ge $setting.MaxVaults) { $skipped++; continue }
        if ($expired) { $timedOut++; continue }
        $vault = $vaults[$index]
        $known = (Get-PostureVaultKind -Vault $vault) -cne 'Unknown'
        if ($known) {
            try { $evaluation = Get-VaultEvaluation -Vault $vault -Baseline $baseline -Scan $Scan }
            catch { $evaluation = [pscustomobject]@{ Finding = @(); Failure = (Get-PostureFailureKind -ErrorRecord $_); Fact = [ordered]@{} } }
        }
        else {
            # A vault of a type that is none of the two documented ones is a failed unit that no finding is made from, and the artifact, which lists the two types and is closed, leaves it out.
            $evaluation = [pscustomobject]@{ Finding = @(); Failure = (Merge-PostureFailure -Current (Get-PostureReadErrorKind -Vault $vault) -Candidate 'engine-error'); Fact = [ordered]@{} }
        }
        foreach ($finding in @($evaluation.Finding)) { if ($null -ne $finding) { $findings.Add($finding) } }
        if ($known) {
            $entry = [ordered]@{ id = (Get-PostureMember -InputObject $vault -Name 'id').Value; type = (Get-PostureMember -InputObject $vault -Name 'type').Value }
            foreach ($name in $evaluation.Fact.Keys) { if ($null -ne $evaluation.Fact[$name]) { $entry[$name] = $evaluation.Fact[$name] } }
            $entries.Add($entry)
        }
        if ($null -eq $evaluation.Failure) { $inspected++; continue }
        $null = $failure.Add([string]$evaluation.Failure)
        if ([string]::Equals([string]$evaluation.Failure, 'timeout', [System.StringComparison]::Ordinal)) { $timedOut++; $expired = $true }
        else { $failed++ }
    }

    $applied = @()
    $final = $findings.ToArray()
    if ($setting.Override.Count -gt 0) {
        try {
            $resolved = Resolve-PostureOverride -Findings $final -Overrides $setting.Override
            $judged = Get-PostureMember -InputObject $resolved -Name 'findings'
            if ($judged.Found -and $null -ne $judged.Value) { $final = @(@($judged.Value) | Where-Object { $null -ne $_ }) }
            $applied = @(@((Get-PostureMember -InputObject $resolved -Name 'applied').Value) | Where-Object { $null -ne $_ })
        }
        catch { $null = $failure.Add((Get-PostureFailureKind -ErrorRecord $_)) }
    }
    $final = Get-SortedPostureFinding -Finding $final
    $reported = @($final | Select-Object -First $setting.MaxFindings)
    $capped = $final.Count -gt $reported.Count

    # The reason of the result is the first of timeout, rbac, engine-error and vault-limit that a vault or the facts library holds.
    if (& $isFactsState 'partial') { $null = $failure.Add($factsReason) }
    $reason = ''
    foreach ($kind in @($script:FailureOrder) + 'vault-limit') { if ($failure.Contains($kind)) { $reason = $kind; break } }
    if ($reason.Length -eq 0 -and ($skipped -gt 0 -or $capped)) { $reason = 'vault-limit' }
    $scope = @{ unit = 'vaults'; total = ($inspected + $failed + $timedOut + $skipped); inspected = $inspected; skipped = $skipped; timedOut = $timedOut; failed = $failed }
    $baselineId = (Get-PostureMember -InputObject $baseline -Name 'id').Value
    $baselineVersion = (Get-PostureMember -InputObject $baseline -Name 'version').Value
    [string[]]$source = if ($baselineId -is [string] -and $baselineVersion -is [string]) { @('baseline {0} {1}' -f $baselineId, $baselineVersion) } else { @() }
    Complete-PostureRun @common -State $(if ($reason.Length -eq 0) { 'complete' } else { 'partial' }) -Reason $reason -Scope $scope -Finding $reported -AllFinding $final -Entry $entries.ToArray() -Applied $applied -Source $source
}

Invoke-PostureModule -Scan $Context -Option $Options -PreflightOnly $Preflight.IsPresent
# ==== skeleton of the vault security modules (end) ====
