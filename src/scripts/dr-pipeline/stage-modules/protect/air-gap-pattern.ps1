#Requires -Version 7.4

<#
.SYNOPSIS
    Stage module air-gap-pattern: is each backup vault isolated from the workload that it protects, from the Resource Guard that
    guards it and from the twin that drills restore into, and is the evidence of the drills kept in a container that cannot be changed.

.DESCRIPTION
    Follows the stage-module entrypoint (-Context, -Options, -Preflight) and returns one stage-module result of the stage protect. It only reads: Resource
    Graph query POSTs and ARM GETs through Invoke-ScanAzGraph and Invoke-ScanAzRest, nothing else, and it changes nothing.

    The checks, one finding for each check and vault, severities and remediation text from the baseline through New-PostureFinding:
      vault-isolation     medium: a protected item (an Azure VM, Azure Files or workload item of a Recovery Services vault, or an instance of a Backup
                          vault) lies in the subscription of the vault, so one subscription holds the workload and its backups. The items are read by
                          one Resource Graph query for each vault; a vault with no item has nothing to isolate and is not a unit of the scope;
      guard-isolation     medium: the Resource Guard of the vault lies in the subscription of the vault. It reads resourceGuard of Get-VaultFacts,
                          the facts of the vault-resource-guard module, and makes no second read of the proxy (the facts are read once for each
                          RunId). A vault with no guard has no unit (vault-resource-guard reports the missing guard); a guard whose state or
                          isolation the facts do not state is a failed unit, never a pass;
      drill-isolation     low: the twin subscription (Context.Twin.SubscriptionId) is the subscription of the vault, so a drill restores into the
                          subscription that holds the backups. With Options.useTwinContext false the check is not applicable;
      evidence-immutability
                          medium: the evidence storage account of Options.evidenceStorageAccountId has no container with an immutability policy,
                          version-level immutability or a legal hold (the three booleans of the container list: the list holds no policy
                          object). Without the option the check is not applicable. One finding, whose resourceRef is the account.
    A Resource Guard that is inferred to be in another tenant (resourceGuard.isolation different-tenant-inferred: a subscription that the caller cannot
    see) makes the isolation checks of that vault info: its findings of the three isolation checks are reported as info, and guard-isolation reports
    the inference as an info finding. The detail of a finding (the part of the title in brackets) is at most 80 characters, the limit of
    New-PostureFinding, which cuts a longer one in the middle of a word: the counts of the items or of the containers, and none for a check whose title
    says it all.

    Never a pass. A vault whose facts could not be read or whose type is not one of the two documented ones (the type of a Recovery Services vault or of a Backup vault,
    compared ordinally; such a vault is left out of the artifact), a guard whose state or isolation is not one of the documented words (the service words are compared
    ordinally: another letter case, an empty text and a missing member are not those words), an item whose source subscription is not stated, an answer
    that is cut, a container list with a continuation and no protected container on its first page, a container whose protection flags or whose deleted
    flag is not a boolean (it might be deleted): the unit is failed (rbac for a denied read, customer-config for an evidence account that does not exist,
    engine-error for the rest), and the result is unavailable when no unit was inspected and partial otherwise. A Resource Graph answer that is cut, a
    deadline that passes, and a vault whose facts timed out (the read error timeout of Get-VaultFacts; its guard unit is counted as timed out, not as failed)
    are timeout. When a result has several reasons it takes the first of timeout, rbac, engine-error, customer-config and vault-limit; the read
    errors of one vault are ordered the same way, whatever the order of its entries.

    Scope. The unit is checks: each pair of a vault and a check that applies to it, and the evidence check when it is configured; a check that does
    not apply is not a unit and stays out of the denominator. At most Options.maxItems (default 50) protected items are judged in all, in the order of
    the vault ids and then of the item ids; a vault whose items are cut and show no item in its own subscription is skipped (customer-config). A vault
    limit of Get-VaultFacts is partial(vault-limit). A facts coverage that is missing or has a state that is not one of its documented ones (complete, partial, unavailable) is
    unavailable(engine-error) and nothing is read after the facts (the group rule); a coverage reason that is not one of the documented ones of its state (another spelling
    included) is engine-error and keeps the state, so that a coverage that is not complete is never reported as complete. Options.intents is
    accepted for uniformity with restore-readiness and has no effect: no check of
    this module has an intent.

    Not applicable. A manifest whose spec.source.backupProvider (or the deprecated backupPartner, read as partner:<id>) is anything but exactly
    azure-backup gives not-applicable(provider-not-azure-backup) and reads nothing.

    Artifact. <Context.ArtifactsDir>/posture/air-gap-pattern.json {moduleId, checkedAt, vaults[], findings[], overrides[], coverage}: the vaults of the
    scope (id and type: this module owns no vault fact), the findings after the overrides, and the overrides that were applied. A write that fails
    does not stop the module. -Preflight writes nothing.

.PARAMETER Context
    The StageContext. Twin, SubscriptionId, ArtifactsDir, Manifest and DeadlineUtc are read.

.PARAMETER Options
    evidenceStorageAccountId (the ARM id of a storage account), intents (accepted, no effect), maxItems (1 to 500, default 50), useTwinContext
    (boolean, default true) and overrides. A value that is not valid gives unavailable(customer-config) before any read.

.PARAMETER Preflight
    Returns one row, no-vaults-found (kind rbac): it fails only when Get-VaultFacts returns no vault. It never throws, except for a passed deadline,
    which the orchestrator reads as timeout, and writes nothing. For a manifest whose provider is not azure-backup it reads nothing and passes.

.EXAMPLE
    $result = & .\air-gap-pattern.ps1 -Context $context -Options @{ evidenceStorageAccountId = $accountId }
    $result.coverage.state
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:ModuleId = 'air-gap-pattern'
$script:ModuleVersion = '1.0.0'
$script:StorageApiVersion = '2025-01-01'
$script:ArmHost = 'https://management.azure.com'
$script:DefaultMaxItems = 50
$script:MaxItemsLimit = 500
$script:IntentName = @('cross-region', 'cross-subscription', 'zonal')
$script:LibFolder = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', 'lib'))
$script:ReasonOrder = @('timeout', 'rbac', 'engine-error', 'customer-config', 'vault-limit')
# The reasons that Get-VaultFacts writes in the coverage of its answer; a reason in another spelling, and any other word, is engine-error.
$script:FactsPartialReason = @('timeout', 'rbac', 'engine-error', 'vault-limit')
$script:FactsUnavailableReason = @('rbac', 'timeout', 'engine-error', 'no-vaults-found')
$script:AzureItemType = @('AzureIaasVM', 'AzureStorage', 'AzureWorkload', 'AzureSql')
$script:IgnoreCase = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:SubscriptionPattern = [regex]::new('\A/subscriptions/(?<subscription>[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})/', $script:IgnoreCase)
$script:GuidPattern = [regex]::new('\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z', $script:IgnoreCase)
$script:RecoveryServicesVaultIdPattern = [regex]::new('\A/subscriptions/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/resourcegroups/[A-Za-z0-9_().-]{1,90}/providers/microsoft\.recoveryservices/vaults/[A-Za-z0-9-]{2,50}\z', $script:IgnoreCase)
$script:BackupVaultIdPattern = [regex]::new('\A/subscriptions/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/resourcegroups/[A-Za-z0-9_().-]{1,90}/providers/microsoft\.dataprotection/backupvaults/[A-Za-z0-9-]{2,50}\z', $script:IgnoreCase)
$script:StorageAccountIdPattern = [regex]::new('\A/subscriptions/(?<subscription>[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})/resourcegroups/[A-Za-z0-9_.-]{1,90}/providers/microsoft\.storage/storageaccounts/(?<name>[a-z0-9]{3,24})\z', $script:IgnoreCase)

# ---- the skeleton that the two posture modules share (the same block in restore-readiness.ps1 and air-gap-pattern.ps1) ----

function Get-Field {
    # One member of an object or a dictionary, or of the object under it by a path of names. Null when any step is missing. A list comes back whole:
    # assign the call to a variable, never wrap it in @().
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string[]]$Path)

    $current = $InputObject
    foreach ($name in $Path) {
        if ($null -eq $current) { return $null }
        if ($current -is [System.Collections.IDictionary]) {
            if (-not $current.Contains($name)) { return $null }
            $current = $current[$name]
            continue
        }
        if ($current -is [string] -or $current -is [System.ValueType]) { return $null }
        $property = $current.PSObject.Properties[$name]
        if ($null -eq $property) { return $null }
        $current = $property.Value
    }
    if ($current -is [System.Array]) { return , $current }
    $current
}

function Test-TextEqual {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Left, [AllowNull()][object]$Right, [switch]$IgnoreCase)

    if ($Left -isnot [string] -or $Right -isnot [string]) { return $false }
    $comparison = if ($IgnoreCase) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
    [string]::Equals($Left, $Right, $comparison)
}

function Import-PostureDependency {
    # A name that is already defined (a stub, a mock, the real function) is used as it is; the library is imported, plainly, only when it is not.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Library)

    if ($null -ne (Get-Command -Name $Name -CommandType Function, Cmdlet -ErrorAction SilentlyContinue)) { return }
    Import-Module -Name (Join-Path $script:LibFolder $Library) -ErrorAction Stop
}

function Get-BackupProvider {
    # The backup provider of the manifest, as text; $null when the manifest names none. backupPartner alone is read as partner:<id>.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $manifest = Get-Field -InputObject $Context -Path 'Manifest'
    $provider = Get-Field -InputObject $manifest -Path @('spec', 'source', 'backupProvider')
    if ($null -ne $provider) { return [string]$(if ($provider -is [string]) { $provider } else { '?' }) }
    $partner = Get-Field -InputObject $manifest -Path @('spec', 'source', 'backupPartner')
    if ($null -ne $partner) { return ('partner:' + [string]$(if ($partner -is [string]) { $partner } else { '?' })) }
    $null
}

function Test-AzureBackupProvider {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $provider = Get-BackupProvider -Context $Context
    ($null -eq $provider) -or (Test-TextEqual -Left $provider -Right 'azure-backup')
}

function Get-ModuleOption {
    # The options of the module, checked: { Valid, Intent, MaxItems, UseTwin, Override, EvidenceAccount }. An option that is not valid makes the module
    # unavailable(customer-config).
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Option)

    $intent = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $maxItems = $script:DefaultMaxItems
    $useTwin = $true
    $override = @()
    $evidenceAccount = $null
    $valid = $true
    if ($Option.ContainsKey('intents') -and $null -ne $Option['intents']) {
        $value = $Option['intents']
        if ($value -isnot [System.Collections.IList] -or $value -is [string]) { $valid = $false }
        else {
            foreach ($entry in $value) {
                if ($entry -is [string] -and $script:IntentName -ccontains $entry) { [void]$intent.Add($entry) } else { $valid = $false }
            }
        }
    }
    if ($Option.ContainsKey('maxItems') -and $null -ne $Option['maxItems']) {
        $value = $Option['maxItems']
        if (($value -is [int] -or $value -is [long]) -and $value -ge 1 -and $value -le $script:MaxItemsLimit) { $maxItems = [int]$value } else { $valid = $false }
    }
    if ($Option.ContainsKey('useTwinContext') -and $null -ne $Option['useTwinContext']) {
        if ($Option['useTwinContext'] -is [bool]) { $useTwin = [bool]$Option['useTwinContext'] } else { $valid = $false }
    }
    if ($Option.ContainsKey('overrides') -and $null -ne $Option['overrides']) {
        $value = $Option['overrides']
        if ($value -is [System.Collections.IList] -and $value -isnot [string]) { $override = @($value) } else { $valid = $false }
    }
    if ($Option.ContainsKey('evidenceStorageAccountId') -and $null -ne $Option['evidenceStorageAccountId']) {
        $value = $Option['evidenceStorageAccountId']
        if ($value -is [string] -and $script:StorageAccountIdPattern.IsMatch($value)) { $evidenceAccount = $value } else { $valid = $false }
    }
    [pscustomobject]@{ Valid = $valid; Intent = $intent; MaxItems = $maxItems; UseTwin = $useTwin; Override = $override; EvidenceAccount = $evidenceAccount }
}

function ConvertTo-FailureReason {
    # The reason of a failed read: rbac for a denied one (401 and 403), engine-error for every other.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $exception = $ErrorRecord.Exception
    if ($exception -is [ScanAzRestFailed]) {
        $status = $exception.StatusCode
        if ($null -ne $status -and ($status -eq 401 -or $status -eq 403)) { return 'rbac' }
    }
    'engine-error'
}

function Get-VaultKind {
    # The kind of a vault from its type, compared ordinally with the two documented types: RecoveryServices (Microsoft.RecoveryServices/vaults), Backup
    # (Microsoft.DataProtection/backupVaults) or Unknown for any other text (another letter case, an empty text and a type that is missing included).
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Vault)

    $type = Get-Field -InputObject $Vault -Path 'type'
    if (Test-TextEqual -Left $type -Right 'Microsoft.RecoveryServices/vaults') { return 'RecoveryServices' }
    if (Test-TextEqual -Left $type -Right 'Microsoft.DataProtection/backupVaults') { return 'Backup' }
    'Unknown'
}

function Get-ReadErrorReason {
    # The reason that a vault cannot be trusted: the first of timeout, rbac and engine-error that its read errors name, whatever their order (a timeout
    # means that the run did not finish reading, so everything else is uncertain), or engine-error when it has none and its type is not one of the two documented types;
    # $null when the vault can be trusted. The tokens are the words that Get-VaultFacts writes and are compared ordinally: another spelling of them, and any other word,
    # is engine-error.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Vault)

    $errors = Get-Field -InputObject $Vault -Path 'readErrors'
    $list = @($errors | Where-Object { $null -ne $_ })
    if ($list.Count -eq 0) {
        if ((Get-VaultKind -Vault $Vault) -ceq 'Unknown') { return 'engine-error' }
        return $null
    }
    $denied = $false
    foreach ($entry in $list) {
        $text = $entry
        if ($entry -isnot [string]) { $text = Get-Field -InputObject $entry -Path 'reason' }
        if (Test-TextEqual -Left $text -Right 'timeout') { return 'timeout' }
        if (Test-TextEqual -Left $text -Right 'rbac') { $denied = $true }
    }
    if ($denied) { return 'rbac' }
    'engine-error'
}

function Get-OrderedByText {
    # Ordinal, case-insensitive order of objects by a text member (a culture sort would order ids by the language of the machine).
    [CmdletBinding()]
    param([AllowEmptyCollection()][object[]]$Item = @(), [Parameter(Mandatory)][scriptblock]$Key)

    $keyOf = $Key
    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $Item) { $list.Add($entry) }
    $list.Sort([System.Comparison[object]] { param($left, $right) [string]::Compare([string](& $keyOf $left), [string](& $keyOf $right), [System.StringComparison]::OrdinalIgnoreCase) })
    , $list.ToArray()
}

function Get-FactsOutcome {
    # What Get-VaultFacts handed back: the vaults (sorted by id), and the state and reason of its coverage. A coverage that is missing, or whose state is none of the three words that the
    # facts write (complete, partial, unavailable), is unavailable(engine-error) and nothing is read after the facts: the group rule, because the vault list of an answer that
    # nobody understands is not trusted. A reason that is not one of the reasons that the facts write for their state (another spelling included) is engine-error and keeps the state.
    [CmdletBinding()]
    param([AllowNull()][object]$Facts)

    $vaultList = Get-Field -InputObject $Facts -Path 'vaults'
    $vaults = Get-OrderedByText -Item @($vaultList | Where-Object { $null -ne $_ }) -Key { param($vault) Get-Field -InputObject $vault -Path 'id' }
    $coverage = Get-Field -InputObject $Facts -Path 'coverage'
    $state = Get-Field -InputObject $coverage -Path 'state'
    $reason = Get-Field -InputObject $coverage -Path 'reason'
    # The words are compared ordinally: -ceq and -ccontains follow culture rules, under which a zero-width space or a soft hyphen inside a word is ignorable.
    $isWord = { param([object]$Value, [string[]]$Word) foreach ($candidate in $Word) { if (Test-TextEqual -Left $Value -Right $candidate) { return $true } }; $false }
    if (-not (& $isWord $state @('complete', 'partial', 'unavailable'))) { $state = 'unavailable'; $reason = 'engine-error' }
    $knownReason = if ($state -ceq 'unavailable') { $script:FactsUnavailableReason } else { $script:FactsPartialReason }
    if ($state -cne 'complete' -and -not (& $isWord $reason $knownReason)) { $reason = 'engine-error' }
    [pscustomobject]@{ Vault = $vaults; State = $state; Reason = $(if ($state -ceq 'complete') { '' } else { [string]$reason }) }
}

function New-ModuleResult {
    # Builds the stage-module result in memory; nothing is created or changed, so the ShouldProcess rule does not apply.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][datetime]$Started,
        [Parameter(Mandatory)][string]$State,
        [string]$Reason,
        [hashtable]$Scope,
        [AllowEmptyCollection()][object[]]$Finding = @()
    )

    $arguments = @{
        Stage = 'protect'; ModuleId = $script:ModuleId; ModuleVersion = $script:ModuleVersion; ModuleClass = 'protection-posture'; Maturity = 'ga'
        Source = @('storageContainers@' + $script:StorageApiVersion); StartedAt = $Started; CompletedAt = [datetime]::UtcNow; CoverageState = $State; Finding = @($Finding)
    }
    if (-not [string]::IsNullOrEmpty($Reason)) { $arguments['Reason'] = $Reason }
    if ($PSBoundParameters.ContainsKey('Scope') -and $null -ne $Scope) { $arguments['Scope'] = $Scope }
    New-StageModuleResult @arguments
}

function Write-PostureArtifact {
    # posture/<module-id>.json under the artifacts directory of the context. A write that fails never stops the module: the result still goes back.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [AllowEmptyCollection()][object[]]$Vault = @(),
        [AllowEmptyCollection()][object[]]$Finding = @(),
        [AllowEmptyCollection()][object[]]$Applied = @(),
        [Parameter(Mandatory)][pscustomobject]$Result
    )

    $directory = Get-Field -InputObject $Context -Path 'ArtifactsDir'
    if ($directory -isnot [string] -or [string]::IsNullOrWhiteSpace($directory)) { return }
    try {
        $folder = [System.IO.Path]::Combine($directory, 'posture')
        [void][System.IO.Directory]::CreateDirectory($folder)
        $document = [ordered]@{
            moduleId  = $script:ModuleId
            checkedAt = [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
            vaults    = @($Vault)
            findings  = @($Finding)
            overrides = @($Applied)
            coverage  = $Result.coverage
        }
        [System.IO.File]::WriteAllText([System.IO.Path]::Combine($folder, $script:ModuleId + '.json'), (ConvertTo-ScanJson -InputObject $document -Depth 20), [System.Text.UTF8Encoding]::new($false))
    }
    catch { Write-Verbose ('The artifact could not be written: ' + $_.Exception.GetType().Name) }
}

function Complete-Module {
    # Writes the artifact and hands the result back.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Result,
        [AllowEmptyCollection()][object[]]$Vault = @(),
        [AllowEmptyCollection()][object[]]$Applied = @()
    )

    Write-PostureArtifact -Context $Context -Vault $Vault -Finding @($Result.findings) -Applied $Applied -Result $Result
    $Result
}

function Get-ItemSubscription {
    # The subscription of the workload that a protected item protects, or $null when no member names one.
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Row)

    foreach ($path in @(@('properties', 'sourceResourceId'), @('properties', 'virtualMachineId'), @('properties', 'dataSourceInfo', 'resourceID'))) {
        $value = Get-Field -InputObject $Row -Path $path
        if ($value -is [string]) {
            $match = $script:SubscriptionPattern.Match($value)
            if ($match.Success) { return $match.Groups['subscription'].Value }
        }
    }
    $null
}

# ---- what is particular to air-gap-pattern ----

function Read-VaultItem {
    # The protected items of one vault whose workload lies in Azure, by one Resource Graph query in the subscription of the vault: the VM, Azure Files and
    # workload items of a Recovery Services vault (the items of MARS, MABS and DPM have no Azure source), or the backup instances of a Backup vault.
    # Throws when the query fails.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][pscustomobject]$Vault)

    $vaultId = [string](Get-Field -InputObject $Vault -Path 'id')
    $kind = Get-VaultKind -Vault $Vault
    if ($kind -ceq 'Unknown') { throw [System.ArgumentException]::new('The vault type is not the type of a Recovery Services vault or of a Backup vault.', 'Vault') }
    $isBackupVault = $kind -ceq 'Backup'
    $pattern = if ($isBackupVault) { $script:BackupVaultIdPattern } else { $script:RecoveryServicesVaultIdPattern }
    if (-not $pattern.IsMatch($vaultId)) { throw [System.ArgumentException]::new('The vault id is not the id of a vault that holds protected items.', 'Vault') }
    $typeLine = if ($isBackupVault) { "| where type =~ 'microsoft.dataprotection/backupvaults/backupinstances'" }
    else { "| where type =~ 'microsoft.recoveryservices/vaults/backupfabrics/protectioncontainers/protecteditems'" }
    $lines = @('recoveryservicesresources', $typeLine, "| where id startswith '$vaultId/'")
    if (-not $isBackupVault) { $lines += ("| where tostring(properties.backupManagementType) in~ (" + (($script:AzureItemType | ForEach-Object { "'$_'" }) -join ', ') + ')') }
    $lines += '| project id, name, properties'
    $graph = Invoke-ScanAzGraph -Context $Context -Query ($lines -join "`n") -SubscriptionId ([string](Get-Field -InputObject $Vault -Path 'subscriptionId'))
    # The flag is read as a boolean: the wrapper always writes one, and a text or a number is not understood. A list of items that may be cut is not trusted, so the read is
    # a failure (the caller turns a throw into engine-error) and no cast makes the text false a cut answer, or the number 0 or null a whole one.
    $truncated = $graph.Truncated
    if ($truncated -isnot [bool]) { throw [System.InvalidOperationException]::new('The Truncated flag of the Resource Graph answer is not a boolean.') }
    $items = [System.Collections.Generic.List[object]]::new()
    foreach ($row in @($graph.Rows)) {
        $id = Get-Field -InputObject $row -Path 'id'
        if ($id -isnot [string] -or -not $id.StartsWith($vaultId + '/', [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $items.Add([pscustomobject]@{ Id = $id; Subscription = (Get-ItemSubscription -Row $row) })
    }
    [pscustomobject]@{ Item = (Get-OrderedByText -Item $items.ToArray() -Key { param($item) $item.Id }); Truncated = $truncated }
}

function Get-GuardOutcome {
    # What the facts of a vault say of its Resource Guard: Kind None (no guard), Enabled (a guard, with its isolation) or Unknown. A vault that has a read
    # error is Unknown whatever its facts say.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Vault)

    $unknown = [pscustomobject]@{ Kind = 'Unknown'; Isolation = 'unknown' }
    if ($null -ne (Get-ReadErrorReason -Vault $Vault)) { return $unknown }
    $guard = Get-Field -InputObject $Vault -Path @('facts', 'resourceGuard')
    $state = Get-Field -InputObject $guard -Path 'state'
    $isolation = Get-Field -InputObject $guard -Path 'isolation'
    $isolationText = 'unknown'
    foreach ($candidate in @('same-subscription', 'different-subscription', 'different-tenant-inferred')) {
        if (Test-TextEqual -Left $isolation -Right $candidate) { $isolationText = $candidate }
    }
    if (Test-TextEqual -Left $state -Right 'None') { return [pscustomobject]@{ Kind = 'None'; Isolation = $isolationText } }
    if (Test-TextEqual -Left $state -Right 'Enabled') { return [pscustomobject]@{ Kind = 'Enabled'; Isolation = $isolationText } }
    $unknown
}

function ConvertTo-InfoFinding {
    # The same finding with the severity info (a copy: the finding that New-PostureFinding returned is never changed).
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Finding)

    $copy = [ordered]@{}
    if ($Finding -is [System.Collections.IDictionary]) { foreach ($key in $Finding.Keys) { $copy[[string]$key] = $Finding[$key] } }
    else { foreach ($property in $Finding.PSObject.Properties) { $copy[$property.Name] = $property.Value } }
    $copy['severity'] = 'info'
    [pscustomobject]$copy
}

function Read-EvidenceContainer {
    # One GET of the container list of the evidence account. Returns { Protected } (a container with an immutability policy, version-level immutability or
    # a legal hold exists: the three booleans), { Reason } (rbac, customer-config for an account that does not exist, engine-error) or { Deadline }. A deleted
    # container does not count; a container whose deleted flag is not a boolean might be deleted, so it is Unknown and never counts (a failed unit unless another
    # container is protected).
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$AccountId)

    try { $reply = Invoke-ScanAzRest -Context $Context -Uri ($script:ArmHost + $AccountId + '/blobServices/default/containers?api-version=' + $script:StorageApiVersion) }
    catch {
        if ($_.Exception -is [ScanDeadlineExceeded]) { return [pscustomobject]@{ Deadline = $true; Reason = ''; Protected = $false; Count = 0 } }
        $failure = ConvertTo-FailureReason -ErrorRecord $_
        $status = if ($_.Exception -is [ScanAzRestFailed]) { $_.Exception.StatusCode } else { $null }
        if ($failure -ceq 'engine-error' -and $null -ne $status -and $status -eq 404) { $failure = 'customer-config' }
        return [pscustomobject]@{ Deadline = $false; Reason = $failure; Protected = $false; Count = 0 }
    }
    $failed = [pscustomobject]@{ Deadline = $false; Reason = 'engine-error'; Protected = $false; Count = 0 }
    $value = Get-Field -InputObject $reply -Path 'value'
    if ($value -isnot [System.Collections.IList] -or $value -is [string]) { return $failed }
    $protected = $false
    $unknown = $false
    $count = 0
    foreach ($container in $value) {
        $deleted = Get-Field -InputObject $container -Path @('properties', 'deleted')
        if ($deleted -isnot [bool]) { $unknown = $true; continue }
        if ($deleted) { continue }
        $count++
        $policy = Get-Field -InputObject $container -Path @('properties', 'hasImmutabilityPolicy')
        $hold = Get-Field -InputObject $container -Path @('properties', 'hasLegalHold')
        $versioning = Get-Field -InputObject $container -Path @('properties', 'immutableStorageWithVersioning', 'enabled')
        if (($policy -is [bool] -and $policy) -or ($hold -is [bool] -and $hold) -or ($versioning -is [bool] -and $versioning)) { $protected = $true; continue }
        if ($policy -isnot [bool] -or $hold -isnot [bool] -or $versioning -isnot [bool]) { $unknown = $true }
    }
    if ($protected) { return [pscustomobject]@{ Deadline = $false; Reason = ''; Protected = $true; Count = $count } }
    $nextLink = Get-Field -InputObject $reply -Path 'nextLink'
    if ($unknown -or ($nextLink -is [string] -and $nextLink.Length -gt 0)) { return $failed }
    [pscustomobject]@{ Deadline = $false; Reason = ''; Protected = $false; Count = $count }
}

function Invoke-AirGapPattern {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][hashtable]$Option)

    $started = [datetime]::UtcNow
    if (-not (Test-AzureBackupProvider -Context $Context)) {
        return (Complete-Module -Context $Context -Result (New-ModuleResult -Started $started -State 'not-applicable' -Reason 'provider-not-azure-backup'))
    }
    $setting = Get-ModuleOption -Option $Option
    if (-not $setting.Valid) { return (Complete-Module -Context $Context -Result (New-ModuleResult -Started $started -State 'unavailable' -Reason 'customer-config')) }

    $unavailable = {
        param([string]$Reason)
        Complete-Module -Context $Context -Result (New-ModuleResult -Started $started -State 'unavailable' -Reason $Reason)
    }
    try {
        Import-PostureDependency -Name 'New-StageModuleResult' -Library 'StageModule.Common.psm1'
        Import-PostureDependency -Name 'ConvertTo-ScanJson' -Library 'ScanJson.psm1'
        Import-PostureDependency -Name 'Invoke-ScanAzRest' -Library 'ScanEngine.Common.psm1'
        Import-PostureDependency -Name 'Invoke-ScanAzGraph' -Library 'ScanQuery.psm1'
        Import-PostureDependency -Name 'Get-VaultFacts' -Library 'VaultFacts.psm1'
        Import-PostureDependency -Name 'Read-PostureBaseline' -Library 'ProtectionPosture.psm1'
        Import-PostureDependency -Name 'New-PostureFinding' -Library 'ProtectionPosture.psm1'
        Import-PostureDependency -Name 'Resolve-PostureOverride' -Library 'ProtectionPosture.psm1'
    }
    catch { return (& $unavailable 'engine-error') }

    $baseline = $null
    try { $baseline = Read-PostureBaseline -Path ([System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', '..', 'manifests', 'catalog', 'posture-baselines', 'forge-protection-baseline.json'))) }
    catch {
        if ($_.Exception -is [ScanDeadlineExceeded]) { throw }
        $failureReason = if ($_.FullyQualifiedErrorId -ceq 'BaselineInvalid') { 'baseline-invalid' } else { 'engine-error' }
        return (& $unavailable $failureReason)
    }

    $facts = $null
    try { $facts = Get-VaultFacts -Context $Context -Options @{} }
    catch {
        if ($_.Exception -is [ScanDeadlineExceeded]) { throw }
        return (& $unavailable 'engine-error')
    }
    $outcome = Get-FactsOutcome -Facts $facts
    $artifactVault = [System.Collections.Generic.List[object]]::new()
    foreach ($vault in $outcome.Vault) {
        # The artifact is closed and lists the two vault types: a vault of another type cannot be written, and its units are failed in the result.
        if ((Get-VaultKind -Vault $vault) -ceq 'Unknown') { continue }
        $artifactVault.Add([ordered]@{ id = [string](Get-Field -InputObject $vault -Path 'id'); type = [string](Get-Field -InputObject $vault -Path 'type') })
    }
    if ($outcome.State -ceq 'unavailable') { return (Complete-Module -Context $Context -Result (New-ModuleResult -Started $started -State 'unavailable' -Reason $outcome.Reason) -Vault $artifactVault.ToArray()) }
    if (@($outcome.Vault).Count -eq 0) { return (Complete-Module -Context $Context -Result (New-ModuleResult -Started $started -State 'unavailable' -Reason 'no-vaults-found')) }

    # What the context says: the subscription of the twin, unless the options switch the twin off.
    $twinSubscription = $null
    if ($setting.UseTwin) { $twinSubscription = Get-Field -InputObject $Context -Path @('Twin', 'SubscriptionId') }
    $twinKnown = $twinSubscription -is [string] -and $script:GuidPattern.IsMatch($twinSubscription)

    $count = @{ Total = 0; Inspected = 0; Skipped = 0; TimedOut = 0; Failed = 0 }
    $reason = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $finding = [System.Collections.Generic.List[object]]::new()
    $examined = 0
    if ($outcome.State -ceq 'partial') { [void]$reason.Add($outcome.Reason) }

    $newFinding = {
        param([string]$Check, [object]$Subject, [string]$Detail, [bool]$Info)
        $created = New-PostureFinding -Check ('air-gap-pattern.' + $Check) -Vault $Subject -Baseline $baseline -Detail $Detail
        if ($Info) { $created = ConvertTo-InfoFinding -Finding $created }
        $finding.Add($created)
    }

    try {
        foreach ($vault in $outcome.Vault) {
            $vaultSubscription = Get-Field -InputObject $vault -Path 'subscriptionId'
            $readFailure = Get-ReadErrorReason -Vault $vault
            $guard = Get-GuardOutcome -Vault $vault
            $tenantInferred = ($guard.Kind -ceq 'Enabled') -and ($guard.Isolation -ceq 'different-tenant-inferred')
            $vaultIsolationDetail = $null
            $guardIsolationDetail = $null
            $guardIsolationInfo = $false
            $drillIsolationDetail = $null

            # vault-isolation: the protected items that lie in the subscription of the vault.
            $itemRead = $null
            $itemFailure = $null
            try { $itemRead = Read-VaultItem -Context $Context -Vault $vault }
            catch {
                if ($_.Exception -is [ScanDeadlineExceeded]) { throw }
                $itemFailure = ConvertTo-FailureReason -ErrorRecord $_
            }
            if ($null -ne $itemFailure) {
                $count.Total++
                $count.Failed++
                [void]$reason.Add($itemFailure)
            }
            else {
                $item = @($itemRead.Item)
                $truncated = $itemRead.Truncated -is [bool] -and $itemRead.Truncated
                if ($truncated) { [void]$reason.Add('timeout') }
                if ($item.Count -eq 0) {
                    if ($truncated) { $count.Total++; $count.TimedOut++ }
                }
                else {
                    $count.Total++
                    $same = 0
                    $unknownSource = 0
                    $judged = 0
                    $cut = $false
                    foreach ($entry in $item) {
                        if ($examined -ge $setting.MaxItems) { $cut = $true; break }
                        $examined++
                        $judged++
                        if ($null -eq $entry.Subscription) { $unknownSource++ }
                        elseif (Test-TextEqual -Left $entry.Subscription -Right $vaultSubscription -IgnoreCase) { $same++ }
                    }
                    if ($same -gt 0) {
                        $more = if ($cut -or $truncated) { 'at least ' } else { '' }
                        $vaultIsolationDetail = "${more}$same of $judged item(s) examined are in the subscription of the vault"
                        $count.Inspected++
                    }
                    elseif ($unknownSource -gt 0) {
                        $count.Failed++
                        [void]$reason.Add('engine-error')
                        if ($cut) { [void]$reason.Add('customer-config') }
                    }
                    elseif ($cut) { $count.Skipped++; [void]$reason.Add('customer-config') }
                    elseif ($truncated) { $count.TimedOut++ }
                    else { $count.Inspected++ }
                }
            }

            # guard-isolation: the Resource Guard of the vault, from its facts.
            if ($guard.Kind -ceq 'Unknown') {
                $count.Total++
                if ($readFailure -ceq 'timeout') { $count.TimedOut++ } else { $count.Failed++ }
                [void]$reason.Add($(if ($null -ne $readFailure) { $readFailure } else { 'engine-error' }))
            }
            elseif ($guard.Kind -ceq 'Enabled') {
                $count.Total++
                switch -CaseSensitive ($guard.Isolation) {
                    # The title of the check already says that the guard is in the subscription of the vault, so its detail is empty.
                    'same-subscription' { $guardIsolationDetail = ''; $count.Inspected++ }
                    'different-subscription' { $count.Inspected++ }
                    'different-tenant-inferred' {
                        $guardIsolationDetail = 'inferred in another tenant (a subscription that the caller cannot see)'
                        $guardIsolationInfo = $true
                        $count.Inspected++
                    }
                    default { $count.Failed++; [void]$reason.Add('engine-error') }
                }
            }

            # drill-isolation: the twin subscription of the context against the subscription of the vault.
            if ($twinKnown) {
                $count.Total++
                if ($vaultSubscription -isnot [string] -or $vaultSubscription.Length -eq 0) { $count.Failed++; [void]$reason.Add('engine-error') }
                else {
                    $count.Inspected++
                    if (Test-TextEqual -Left $vaultSubscription -Right $twinSubscription -IgnoreCase) { $drillIsolationDetail = '' }
                }
            }

            if ($null -ne $vaultIsolationDetail) { & $newFinding 'vault-isolation' $vault $vaultIsolationDetail $tenantInferred }
            if ($null -ne $guardIsolationDetail) { & $newFinding 'guard-isolation' $vault $guardIsolationDetail $guardIsolationInfo }
            if ($null -ne $drillIsolationDetail) { & $newFinding 'drill-isolation' $vault $drillIsolationDetail $tenantInferred }
        }

        # evidence-immutability: once, for the evidence account of the options.
        if ($null -ne $setting.EvidenceAccount) {
            $count.Total++
            $evidence = Read-EvidenceContainer -Context $Context -AccountId $setting.EvidenceAccount
            if ($evidence.Deadline) { $count.TimedOut++; [void]$reason.Add('timeout') }
            elseif ($evidence.Reason.Length -gt 0) { $count.Failed++; [void]$reason.Add($evidence.Reason) }
            else {
                $count.Inspected++
                if (-not $evidence.Protected) {
                    $match = $script:StorageAccountIdPattern.Match($setting.EvidenceAccount)
                    $account = [pscustomobject]@{
                        id = $setting.EvidenceAccount; name = $match.Groups['name'].Value; type = 'Microsoft.Storage/storageAccounts'; location = ''
                        subscriptionId = $match.Groups['subscription'].Value; facts = [pscustomobject]@{}; readErrors = @()
                    }
                    $detail = if ($evidence.Count -eq 0) { 'the account holds no container' }
                    else { "none of $($evidence.Count) container(s) has a policy, versioning or legal hold" }
                    & $newFinding 'evidence-immutability' $account $detail $false
                }
            }
        }
    }
    catch {
        if ($_.Exception -is [ScanDeadlineExceeded]) { throw }
        return (& $unavailable 'engine-error')
    }

    $applied = @()
    $final = @($finding.ToArray())
    if ($setting.Override.Count -gt 0) {
        try {
            $resolved = Resolve-PostureOverride -Findings $final -Overrides @($setting.Override)
            $resolvedList = Get-Field -InputObject $resolved -Path 'findings'
            $final = @($resolvedList | Where-Object { $null -ne $_ })
            $appliedList = Get-Field -InputObject $resolved -Path 'applied'
            $applied = @($appliedList | Where-Object { $null -ne $_ })
        }
        catch {
            if ($_.Exception -is [ScanDeadlineExceeded]) { throw }
            return (& $unavailable 'engine-error')
        }
    }

    $reasonText = ''
    foreach ($candidate in $script:ReasonOrder) { if ($reason.Contains($candidate)) { $reasonText = $candidate; break } }
    $scope = @{ unit = 'checks'; total = $count.Total; inspected = $count.Inspected; skipped = $count.Skipped; timedOut = $count.TimedOut; failed = $count.Failed }
    try {
        if ($reasonText.Length -eq 0 -and $count.Inspected -eq $count.Total) { $result = New-ModuleResult -Started $started -State 'complete' -Scope $scope -Finding $final }
        elseif ($count.Inspected -eq 0 -and $count.Total -gt 0) { $result = New-ModuleResult -Started $started -State 'unavailable' -Reason $reasonText -Scope $scope -Finding $final }
        else { $result = New-ModuleResult -Started $started -State 'partial' -Reason $reasonText -Scope $scope -Finding $final }
    }
    catch { return (& $unavailable 'engine-error') }
    Complete-Module -Context $Context -Result $result -Vault $artifactVault.ToArray() -Applied $applied
}

function Get-PreflightRow {
    # The one prerequisite: a vault that the caller can read. It fails only when Get-VaultFacts finds no vault; whatever else is wrong, the run reports it
    # with its own result, because the orchestrator keeps nothing but the id of a failing row.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $ok = $true
    if (Test-AzureBackupProvider -Context $Context) {
        try {
            Import-PostureDependency -Name 'Get-VaultFacts' -Library 'VaultFacts.psm1'
            $facts = Get-VaultFacts -Context $Context -Options @{}
            $vaultList = Get-Field -InputObject $facts -Path 'vaults'
            $ok = @($vaultList | Where-Object { $null -ne $_ }).Count -gt 0
        }
        catch {
            if ($_.Exception -is [ScanDeadlineExceeded]) { throw }
            $ok = $true
        }
    }
    [pscustomobject][ordered]@{ id = 'no-vaults-found'; ok = $ok; kind = 'rbac'; message = 'A Recovery Services or Backup vault that the caller can read (Reader on the subscription, Backup Reader on the vault) is in scope.' }
}

if ($Preflight) { Get-PreflightRow -Context $Context }
else { Invoke-AirGapPattern -Context $Context -Option $Options }
