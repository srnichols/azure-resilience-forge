#Requires -Version 7.4

<#
.SYNOPSIS
    Stage module restore-readiness: can the protected Azure VM items of a vault be restored across regions, across subscriptions
    and across zones, and does each of them have the vault-tier recovery point that those restores need.

.DESCRIPTION
    Follows the stage-module entrypoint (-Context, -Options, -Preflight) and returns one stage-module result of the stage protect. It only reads: Resource
    Graph query POSTs and ARM GETs through Invoke-ScanAzGraph and Invoke-ScanAzRest, nothing else, and it changes nothing in a vault.

    Intents. A check is evaluated only when an intent exists; the intent comes from the StageContext or from Options.intents and never from a guess.
      cross-region        the twin Region differs from the location of the vault (a region is compared without case, spaces, hyphens and underscores),
                          or Options.intents names it;
      cross-subscription  the twin subscription (Context.Twin.SubscriptionId) differs from the subscription of the VM that a protected item protects,
                          or Options.intents names it (then the target is any other subscription: not the one of the VM and not the one of the vault);
      zonal               only when Options.intents names it.
    With Options.useTwinContext false (the default is true) nothing is taken from Context.Twin. A vault or an item that has no
    applicable intent is not a unit of the scope: its checks are not-applicable and out of the denominator. The module never reads a vault that no
    intent concerns, except through Get-VaultFacts, whose facts it always reports in its artifact.

    The checks, over the facts of Get-VaultFacts (redundancy, crossRegionRestore, crossSubscriptionRestore) and the recovery points of each item:
      cross-region        passes with Cross Region Restore Enabled on a GeoRedundant vault; Disabled, or a vault that is not geo-redundant, is the finding;
      cross-subscription  two of the three exclusions that Learn names are read from the newest recovery point of an item and are the finding: an ADE-encrypted VM
                          (isSourceVMEncrypted true) and a VM on unmanaged disks (isManagedVirtualMachine false; unverified: that false is what the service writes for a
                          legacy point of such a VM comes from the field name and from Learn, and no such point has been read). A point that does not state
                          isManagedVirtualMachine, or states it as anything but a boolean, says nothing, because the member may be absent on some point types: it is neither a
                          finding nor a failed unit. The third exclusion is a VM with CMK-encrypted disks: CMK-encrypted disks cannot be seen in a recovery point (unverified: no member
                          of the points that were read names a customer key), so this check cannot clear such a VM, and neither can the zonal check; both stay advisory (weight 0).
                          Snapshot-tier points only (InstantRP, no vault tier) restore only in the subscription of the VM, so they fail every other
                          one; vault-tier points restore in the subscription of the VM or of the vault, and in any other one only when
                          crossSubscriptionRestore is Enabled (Disabled and PermanentlyDisabled, which is irreversible, are the finding);
      zonal               passes for a ZoneRedundant vault or Cross Region Restore Enabled; snapshot-tier points and an ADE-encrypted VM (isSourceVMEncrypted true) do not restore
                          to another zone, and a vault that is neither zone redundant nor enabled for Cross Region Restore is the finding;
      vault-tier          with any intent, an item with no recovery point that has a Valid HardenedRP or ArchivedRP tier is the finding.
    The severity, the title and the remediation text of each check come from the baseline through New-PostureFinding. One finding for each check and vault. The
    detail (the part of the title in brackets) is at most 80 characters, the limit of New-PostureFinding, which cuts a longer one in the middle of a word: the
    states that were read and the counts of the items ("2 of 5"), the most important first; a part that does not fit is left out whole and counted ("+1 more"). It
    holds no name, id or key of an item; resourceRef is the vault id, so that an override can name a vault.
    Items. Only Azure VM items of Recovery Services vaults (backupManagementType AzureIaasVM, read by one Resource Graph query for each vault) are
    examined: the rules above are the Learn rules of VM restores. A Backup vault is judged by its vault facts alone.

    Never a pass. An intent with no readable vault is not a pass: a vault with a read error or a type that is not one of the two documented ones (the type of a Recovery
    Services vault or of a Backup vault, compared ordinally; such a vault is left out of the artifact), a fact that is Unknown or that is not written in one of its
    documented spellings (the service words are compared case-sensitively: another letter case, an empty text or a missing fact is Unknown, never ready and
    never a finding), an item whose source or recovery
    points cannot be read, a list with a continuation and no vault-tier point on its first page, a tier or an encryption flag that the answer does not
    state (isManagedVirtualMachine is the one flag that is read the other way: see cross-subscription above), all make that unit failed (rbac for a denied read,
    engine-error for the rest); the result is unavailable when no unit was inspected and
    partial otherwise. A Resource Graph answer that is cut, a deadline that passes, and a vault whose facts timed out (the read error timeout of
    Get-VaultFacts; its units are counted as timed out, not as failed) are timeout. When a result has several reasons it takes the first of timeout, rbac,
    engine-error, customer-config and vault-limit; the read errors of one vault are ordered the same way, whatever the order of its entries.

    Scope. The unit is items: the protected VM items that have an intent, and a vault that has an intent and holds none counts as one unit itself.
    At most Options.maxItems (default 50) recovery point lists are read in all, in the order of the vault ids and then of the item ids; the excess
    items are counted in coverage.scope.skipped and make the result partial(customer-config). A vault limit of Get-VaultFacts is partial(vault-limit). A facts
    coverage that is missing or has a state that is not one of its documented ones (complete, partial, unavailable) is unavailable(engine-error) and nothing is read
    after the facts (the group rule); a coverage reason that is not one of the documented ones of its state (another spelling included) is engine-error and
    keeps the state, so that a coverage that is not complete is never reported as complete.

    Not applicable. A manifest whose spec.source.backupProvider (or the deprecated backupPartner, read as partner:<id>) is anything but exactly
    azure-backup gives not-applicable(provider-not-azure-backup) and reads nothing.

    Artifact. <Context.ArtifactsDir>/posture/restore-readiness.json {moduleId, checkedAt, vaults[], findings[], overrides[], coverage}: every vault of
    the scope with the three facts that this module owns, the findings after the overrides, and the overrides that were applied. The artifact is closed
    (posture-module-artifact.schema.json): each fact is written as one of its documented words, and any other word (another letter case, a text that is
    no word, an empty text, a missing fact) as Unknown, as are the facts of a vault that has a read error. A write that fails does not stop the module.
    -Preflight writes nothing.

.PARAMETER Context
    The StageContext. Twin, SubscriptionId, ArtifactsDir, Manifest and DeadlineUtc are read.

.PARAMETER Options
    intents (cross-region, cross-subscription, zonal), maxItems (1 to 500, default 50), useTwinContext (boolean, default true) and overrides.
    A value that is not valid gives unavailable(customer-config) before any read.

.PARAMETER Preflight
    Returns one row, no-vaults-found (kind rbac): it fails only when Get-VaultFacts returns no vault. It never throws, except for a passed deadline,
    which the orchestrator reads as timeout, and writes nothing. For a manifest whose provider is not azure-backup it reads nothing and passes.

.EXAMPLE
    $result = & .\restore-readiness.ps1 -Context $context -Options @{ intents = @('zonal') }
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

$script:ModuleId = 'restore-readiness'
$script:ModuleVersion = '1.0.0'
$script:RecoveryPointApiVersion = '2026-10-01'
$script:ArmHost = 'https://management.azure.com'
$script:DefaultMaxItems = 50
$script:MaxItemsLimit = 500
$script:IntentName = @('cross-region', 'cross-subscription', 'zonal')
$script:LibFolder = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', 'lib'))
$script:ReasonOrder = @('timeout', 'rbac', 'engine-error', 'customer-config', 'vault-limit')
# The reasons that Get-VaultFacts writes in the coverage of its answer; a reason in another spelling, and any other word, is engine-error.
$script:FactsPartialReason = @('timeout', 'rbac', 'engine-error', 'vault-limit')
$script:FactsUnavailableReason = @('rbac', 'timeout', 'engine-error', 'no-vaults-found')
$script:SubscriptionPattern = [regex]::new('\A/subscriptions/(?<subscription>[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})/', ([System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant))
$script:VaultIdPattern = [regex]::new('\A/subscriptions/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/resourcegroups/[A-Za-z0-9_().-]{1,90}/providers/microsoft\.recoveryservices/vaults/[A-Za-z0-9-]{2,50}\z', ([System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant))
$script:InstantPattern = [regex]::new('\A\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2}(\.\d{1,7})?)?(Z|[+-]\d{2}:\d{2})\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)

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
    # The options of the module, checked: { Valid, Intent, MaxItems, UseTwin, Override }. An option that is not valid makes the module unavailable(customer-config).
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Option)

    $intent = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $maxItems = $script:DefaultMaxItems
    $useTwin = $true
    $override = @()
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
    [pscustomobject]@{ Valid = $valid; Intent = $intent; MaxItems = $maxItems; UseTwin = $useTwin; Override = $override }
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

function Get-FactText {
    # One vault fact as text: 'Unknown' when it is missing or is not text.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Vault, [Parameter(Mandatory)][string]$Name)

    $value = Get-Field -InputObject $Vault -Path @('facts', $Name)
    if ($value -is [string] -and $value.Length -gt 0) { return $value }
    'Unknown'
}

function Get-DocumentedWord {
    # One vault fact as one of its documented words (ordinal compare), else Unknown: another letter case, a text that is no word, an empty text and a fact that is missing are
    # Unknown. The artifact is closed (its schema lists the words of each fact), so it never holds a word as it came.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Vault, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string[]]$Word)

    $text = Get-FactText -Vault $Vault -Name $Name
    foreach ($candidate in $Word) { if ($text -ceq $candidate) { return $candidate } }
    'Unknown'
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

function ConvertTo-InstantUtc {
    # An instant, or $null when the value does not name one: a text with no zone is ambiguous and is not read as UTC.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return $null }
        return $Value.ToUniversalTime()
    }
    if ($Value -is [string] -and $script:InstantPattern.IsMatch($Value)) {
        $parsed = [datetime]::MinValue
        if ([datetime]::TryParse($Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$parsed)) { return $parsed }
    }
    $null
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
        Source = @('recoveryPoints@' + $script:RecoveryPointApiVersion); StartedAt = $Started; CompletedAt = [datetime]::UtcNow; CoverageState = $State; Finding = @($Finding)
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

# ---- what is particular to restore-readiness ----

function ConvertTo-RegionKey {
    # A region as one comparable word: lower case, with no space, hyphen or underscore (West US and westus are one region).
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($Value -isnot [string]) { return '' }
    [regex]::Replace($Value, '[\s_-]', '').ToLowerInvariant()
}

function Get-ItemSubscription {
    # The subscription of the VM that a protected item protects, or $null when no member names one.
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

function Read-VaultItem {
    # The protected Azure VM items of one Recovery Services vault, by one Resource Graph query in the subscription of the vault. Throws when the query fails.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][pscustomobject]$Vault)

    $vaultId = [string](Get-Field -InputObject $Vault -Path 'id')
    if (-not $script:VaultIdPattern.IsMatch($vaultId)) { throw [System.ArgumentException]::new('The vault id is not the id of a Recovery Services vault.', 'Vault') }
    $query = @(
        'recoveryservicesresources'
        "| where type =~ 'microsoft.recoveryservices/vaults/backupfabrics/protectioncontainers/protecteditems'"
        "| where id startswith '$vaultId/'"
        "| where tostring(properties.backupManagementType) =~ 'AzureIaasVM'"
        '| project id, name, properties'
    ) -join "`n"
    $graph = Invoke-ScanAzGraph -Context $Context -Query $query -SubscriptionId ([string](Get-Field -InputObject $Vault -Path 'subscriptionId'))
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

function Get-RecoveryPointFact {
    # The tier, the encryption and the disk kind of the recovery points of one item, from the answer of the list: { Tier: Vault, Snapshot, None or Unknown; Encrypted: True,
    # False, Unknown or NotApplicable; Managed: True, False, Unknown or NotApplicable }. The tier words are the ones of the stage-module framework: a Valid HardenedRP or ArchivedRP entry is the vault
    # tier, a Valid InstantRP entry is the snapshot tier, and the order of the entries is never read. The encryption and the disk kind are the flags of the newest point.
    # Encrypted is isSourceVMEncrypted (the ADE flag; no member of a point names a CMK-encrypted disk, so CMK cannot be seen) and an unreadable one fails the unit. Managed is read the
    # other way: a point that does not state isManagedVirtualMachine, or states it as anything but a boolean, is Unknown and says nothing, because the member may be absent on some
    # point types. unverified: that false means a point of a VM on unmanaged disks (the legacy points that Learn excludes from Cross Subscription Restore) comes from the name of
    # the member and from Learn; the list that was read once holds true only, and nothing offline can prove what the service writes for such a VM.
    [CmdletBinding()]
    param([AllowNull()][object]$Reply)

    $unknown = [pscustomobject]@{ Tier = 'Unknown'; Encrypted = 'Unknown'; Managed = 'Unknown' }
    if ($null -eq $Reply -or $Reply -is [string] -or $Reply -is [System.ValueType]) { return $unknown }
    $value = Get-Field -InputObject $Reply -Path 'value'
    if ($value -isnot [System.Collections.IList] -or $value -is [string]) { return $unknown }
    $continued = $false
    $nextLink = Get-Field -InputObject $Reply -Path 'nextLink'
    if ($nextLink -is [string] -and $nextLink.Length -gt 0) { $continued = $true }
    $hasVault = $false
    $hasSnapshot = $false
    $newest = $null
    $newestTime = $null
    foreach ($point in $value) {
        $details = Get-Field -InputObject $point -Path @('properties', 'recoveryPointTierDetails')
        if ($details -is [System.Collections.IList] -and $details -isnot [string]) {
            foreach ($detail in $details) {
                if (-not (Test-TextEqual -Left (Get-Field -InputObject $detail -Path 'status') -Right 'Valid')) { continue }
                $type = Get-Field -InputObject $detail -Path 'type'
                if ((Test-TextEqual -Left $type -Right 'HardenedRP') -or (Test-TextEqual -Left $type -Right 'ArchivedRP')) { $hasVault = $true }
                elseif (Test-TextEqual -Left $type -Right 'InstantRP') { $hasSnapshot = $true }
            }
        }
        $time = ConvertTo-InstantUtc -Value (Get-Field -InputObject $point -Path @('properties', 'recoveryPointTime'))
        if ($null -eq $newest -or ($null -ne $time -and ($null -eq $newestTime -or $time -gt $newestTime))) { $newest = $point; $newestTime = $time }
    }
    $tier = 'Unknown'
    if ($hasVault) { $tier = 'Vault' }
    elseif ($continued) { $tier = 'Unknown' }
    elseif ($value.Count -eq 0) { $tier = 'None' }
    elseif ($hasSnapshot) { $tier = 'Snapshot' }
    $encrypted = 'NotApplicable'
    $managed = 'NotApplicable'
    if ($value.Count -gt 0) {
        $flag = Get-Field -InputObject $newest -Path @('properties', 'isSourceVMEncrypted')
        $encrypted = if ($flag -is [bool]) { $flag.ToString() } else { 'Unknown' }
        $managedFlag = Get-Field -InputObject $newest -Path @('properties', 'isManagedVirtualMachine')
        $managed = if ($managedFlag -is [bool]) { $managedFlag.ToString() } else { 'Unknown' }
    }
    [pscustomobject]@{ Tier = $tier; Encrypted = $encrypted; Managed = $managed }
}

function Read-ItemRecoveryPoint {
    # One GET of the recovery point list of an item. Returns { Fact } or { Reason } (rbac, engine-error); a passed deadline is { Deadline }.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$ItemId)

    try { $reply = Invoke-ScanAzRest -Context $Context -Uri ($script:ArmHost + $ItemId + '/recoveryPoints?api-version=' + $script:RecoveryPointApiVersion) }
    catch {
        if ($_.Exception -is [ScanDeadlineExceeded]) { return [pscustomobject]@{ Deadline = $true; Reason = ''; Fact = $null } }
        return [pscustomobject]@{ Deadline = $false; Reason = (ConvertTo-FailureReason -ErrorRecord $_); Fact = $null }
    }
    $fact = Get-RecoveryPointFact -Reply $reply
    if ($fact.Tier -ceq 'Unknown') { return [pscustomobject]@{ Deadline = $false; Reason = 'engine-error'; Fact = $null } }
    [pscustomobject]@{ Deadline = $false; Reason = ''; Fact = $fact }
}

function Join-DetailPart {
    # The parts of one finding detail, the most important first, joined with '; '. New-PostureFinding cuts a detail that is longer than its limit (80 characters) in the
    # middle of a word, so the parts that do not fit are left out whole and counted ('+2 more').
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string[]]$Part, [int]$Limit = 80)

    for ($keep = $Part.Count; $keep -ge 1; $keep--) {
        $text = $Part[0..($keep - 1)] -join '; '
        if ($keep -lt $Part.Count) { $text += '; +' + ($Part.Count - $keep) + ' more' }
        if ($text.Length -le $Limit) { return $text }
    }
    $Part[0]
}

function Get-ZonalVaultDetail {
    # The facts that make the vault part of the zonal check fail, as a part of the detail of its finding.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Vault)

    $redundancy = Get-FactText -Vault $Vault -Name 'redundancy'
    $restore = Get-FactText -Vault $Vault -Name 'crossRegionRestore'
    "$redundancy, Cross Region Restore $restore"
}

function Get-CrossRegionOutcome {
    # Pass, Fail or Unknown for the cross-region check of one vault, with the detail of the finding (at most 80 characters: the states that were read, then the two regions).
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Vault, [AllowNull()][string]$TwinRegion)

    $restore = Get-FactText -Vault $Vault -Name 'crossRegionRestore'
    $redundancy = Get-FactText -Vault $Vault -Name 'redundancy'
    $location = [string](Get-Field -InputObject $Vault -Path 'location')
    $part = [System.Collections.Generic.List[string]]::new()
    $part.Add("Cross Region Restore $restore, $redundancy")
    if ($location.Length -gt 0) { $part.Add($(if ([string]::IsNullOrEmpty($TwinRegion)) { "vault in $location" } else { "$location to $TwinRegion" })) }
    $detail = Join-DetailPart -Part $part.ToArray()
    if ($restore -ceq 'Disabled') { return [pscustomobject]@{ Result = 'Fail'; Detail = $detail } }
    if ($restore -ceq 'Enabled' -and $redundancy -ceq 'GeoRedundant') { return [pscustomobject]@{ Result = 'Pass'; Detail = '' } }
    if ($restore -ceq 'Enabled' -and ($redundancy -ceq 'LocallyRedundant' -or $redundancy -ceq 'ZoneRedundant')) { return [pscustomobject]@{ Result = 'Fail'; Detail = $detail } }
    [pscustomobject]@{ Result = 'Unknown'; Detail = '' }
}

function Get-ZonalVaultOutcome {
    # Pass, Fail or Unknown for the vault part of the zonal check: a ZoneRedundant vault, or Cross Region Restore Enabled, is ready.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Vault)

    $restore = Get-FactText -Vault $Vault -Name 'crossRegionRestore'
    $redundancy = Get-FactText -Vault $Vault -Name 'redundancy'
    if ($redundancy -ceq 'ZoneRedundant' -or $restore -ceq 'Enabled') { return 'Pass' }
    if (($redundancy -ceq 'GeoRedundant' -or $redundancy -ceq 'LocallyRedundant') -and $restore -ceq 'Disabled') { return 'Fail' }
    'Unknown'
}

function Get-CrossSubscriptionState {
    # The Cross Subscription Restore state of a vault, read once, as exactly one of the words of the fact: Enabled, Disabled, PermanentlyDisabled or Unknown. The compare is
    # ordinal: a text that is not one of the three documented spellings (another letter case included), an empty text and a state that is missing are Unknown, and Unknown is a
    # failed unit wherever the state is needed: it is never ready and never a finding.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Vault)

    $text = Get-FactText -Vault $Vault -Name 'crossSubscriptionRestore'
    if ($text -ceq 'Enabled') { return 'Enabled' }
    if ($text -ceq 'Disabled') { return 'Disabled' }
    if ($text -ceq 'PermanentlyDisabled') { return 'PermanentlyDisabled' }
    'Unknown'
}

function Invoke-RestoreReadiness {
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
        $unreadable = $null -ne (Get-ReadErrorReason -Vault $vault)
        $artifactVault.Add([ordered]@{
                id                       = [string](Get-Field -InputObject $vault -Path 'id')
                type                     = [string](Get-Field -InputObject $vault -Path 'type')
                redundancy               = $(if ($unreadable) { 'Unknown' } else { Get-DocumentedWord -Vault $vault -Name 'redundancy' -Word @('GeoRedundant', 'LocallyRedundant', 'ZoneRedundant') })
                crossRegionRestore       = $(if ($unreadable) { 'Unknown' } else { Get-DocumentedWord -Vault $vault -Name 'crossRegionRestore' -Word @('Enabled', 'Disabled') })
                crossSubscriptionRestore = $(if ($unreadable) { 'Unknown' } else { Get-CrossSubscriptionState -Vault $vault })
            })
    }
    if ($outcome.State -ceq 'unavailable') { return (Complete-Module -Context $Context -Result (New-ModuleResult -Started $started -State 'unavailable' -Reason $outcome.Reason) -Vault $artifactVault.ToArray()) }
    if (@($outcome.Vault).Count -eq 0) { return (Complete-Module -Context $Context -Result (New-ModuleResult -Started $started -State 'unavailable' -Reason 'no-vaults-found')) }

    # What the context says: the region and the subscription of the twin, unless the options switch the twin off.
    $twinRegion = $null
    $twinSubscription = $null
    if ($setting.UseTwin) {
        $twinRegion = Get-Field -InputObject $Context -Path @('Twin', 'Region')
        $twinSubscription = Get-Field -InputObject $Context -Path @('Twin', 'SubscriptionId')
    }
    $twinRegionKey = ConvertTo-RegionKey -Value $twinRegion
    $optionRegion = $setting.Intent.Contains('cross-region')
    $optionZonal = $setting.Intent.Contains('zonal')
    $optionSubscription = $setting.Intent.Contains('cross-subscription')

    $count = @{ Total = 0; Inspected = 0; Skipped = 0; TimedOut = 0; Failed = 0 }
    $reason = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $finding = [System.Collections.Generic.List[object]]::new()
    $examined = 0
    $deadlinePassed = $false
    $vaultLimit = $outcome.State -ceq 'partial'
    if ($vaultLimit) { [void]$reason.Add($outcome.Reason) }

    $newFinding = {
        param([string]$Check, [pscustomobject]$Vault, [string]$Detail)
        $finding.Add((New-PostureFinding -Check ('restore-readiness.' + $Check) -Vault $Vault -Baseline $baseline -Detail $Detail))
    }

    try {
        foreach ($vault in $outcome.Vault) {
            $isRecoveryServices = (Get-VaultKind -Vault $vault) -ceq 'RecoveryServices'
            $location = [string](Get-Field -InputObject $vault -Path 'location')
            $vaultRegionKey = ConvertTo-RegionKey -Value $location
            $regionDiffers = $twinRegionKey.Length -gt 0 -and $vaultRegionKey.Length -gt 0 -and -not [string]::Equals($twinRegionKey, $vaultRegionKey, [System.StringComparison]::Ordinal)
            $regionIntent = $optionRegion -or $regionDiffers
            $vaultIntent = $regionIntent -or $optionZonal -or $optionSubscription
            $mayHaveIntent = $setting.UseTwin -or $setting.Intent.Count -gt 0
            if (-not $mayHaveIntent) { continue }

            # The items of the vault: they tell which subscription intents exist and carry the recovery points that the item checks read.
            $item = @()
            $itemsKnown = $true
            if ($isRecoveryServices) {
                try {
                    $itemRead = Read-VaultItem -Context $Context -Vault $vault
                    $item = @($itemRead.Item)
                    if ($itemRead.Truncated -is [bool] -and $itemRead.Truncated) {
                        [void]$reason.Add('timeout')
                        if ($item.Count -eq 0) { $itemsKnown = $false; $count.Total++; $count.TimedOut++ }
                    }
                }
                catch {
                    if ($_.Exception -is [ScanDeadlineExceeded]) { throw }
                    $itemsKnown = $false
                    $failure = ConvertTo-FailureReason -ErrorRecord $_
                    [void]$reason.Add($failure)
                    $count.Total++
                    $count.Failed++
                }
            }

            $readFailure = Get-ReadErrorReason -Vault $vault
            $crossRegion = $null
            if ($regionIntent) { $crossRegion = Get-CrossRegionOutcome -Vault $vault -TwinRegion $(if ($regionDiffers) { [string]$twinRegion } else { '' }) }
            $zonalVault = if ($optionZonal) { Get-ZonalVaultOutcome -Vault $vault } else { $null }
            $subscriptionState = Get-CrossSubscriptionState -Vault $vault

            # The units of the vault: its items that have an intent, or the vault itself when it has an intent and holds no item.
            $unit = [System.Collections.Generic.List[object]]::new()
            foreach ($entry in $item) {
                $itemSubscriptionIntent = $optionSubscription
                $unknownIntent = $false
                if ($setting.UseTwin -and $twinSubscription -is [string] -and $twinSubscription.Length -gt 0) {
                    if ($null -eq $entry.Subscription) { $unknownIntent = $true }
                    elseif (-not [string]::Equals($entry.Subscription, $twinSubscription, [System.StringComparison]::OrdinalIgnoreCase)) { $itemSubscriptionIntent = $true }
                }
                if ($unknownIntent -or $itemSubscriptionIntent -or $vaultIntent) {
                    $unit.Add([pscustomobject]@{ Id = $entry.Id; Subscription = $entry.Subscription; SubscriptionIntent = $itemSubscriptionIntent; UnknownIntent = $unknownIntent })
                }
            }
            $vaultUnit = ($itemsKnown -and $item.Count -eq 0 -and $vaultIntent)
            $unitCount = $unit.Count + $(if ($vaultUnit) { 1 } else { 0 })
            if ($unitCount -eq 0 -and -not $regionIntent) { continue }

            # A vault that cannot be read, or whose facts that an intent needs are Unknown, fails all its units: nothing is judged and nothing passes.
            $vaultFailure = $readFailure
            if ($null -eq $vaultFailure) {
                $unknownFact = ($null -ne $crossRegion -and $crossRegion.Result -ceq 'Unknown') -or ($null -ne $zonalVault -and $zonalVault -ceq 'Unknown')
                if ($unknownFact) { $vaultFailure = 'engine-error' }
            }
            if ($null -ne $crossRegion -and $crossRegion.Result -ceq 'Fail' -and $null -eq $readFailure) { & $newFinding 'cross-region' $vault $crossRegion.Detail }
            if ($null -ne $vaultFailure) {
                $count.Total += $unitCount
                # A vault whose facts timed out leaves its units timed out; every other failure leaves them failed.
                if ($vaultFailure -ceq 'timeout') { $count.TimedOut += $unitCount } else { $count.Failed += $unitCount }
                [void]$reason.Add($vaultFailure)
                continue
            }

            $count.Total += $unitCount
            if ($vaultUnit) {
                if ($optionZonal -and $zonalVault -ceq 'Fail') { & $newFinding 'zonal' $vault (Get-ZonalVaultDetail -Vault $vault) }
                if ($optionSubscription) {
                    # Only Enabled is ready; Disabled and PermanentlyDisabled are the finding; every other value (Unknown is all that the reader gives besides them) is a failed unit.
                    switch -CaseSensitive ($subscriptionState) {
                        'Enabled' { $count.Inspected++ }
                        'Disabled' { & $newFinding 'cross-subscription' $vault 'Disabled'; $count.Inspected++ }
                        'PermanentlyDisabled' { & $newFinding 'cross-subscription' $vault 'permanently disabled (irreversible)'; $count.Inspected++ }
                        default { $count.Failed++; [void]$reason.Add('engine-error') }
                    }
                }
                else { $count.Inspected++ }
                continue
            }

            # The recovery points of each item with an intent, up to the cap of Options.maxItems.
            $recoveryRead = [System.Collections.Generic.List[object]]::new()
            foreach ($entry in $unit) {
                if ($entry.UnknownIntent) { $count.Failed++; [void]$reason.Add('engine-error'); continue }
                if ($deadlinePassed) { $count.TimedOut++; [void]$reason.Add('timeout'); continue }
                if ($examined -ge $setting.MaxItems) { $count.Skipped++; [void]$reason.Add('customer-config'); continue }
                $examined++
                $points = Read-ItemRecoveryPoint -Context $Context -ItemId $entry.Id
                if ($points.Deadline) { $deadlinePassed = $true; $count.TimedOut++; [void]$reason.Add('timeout'); continue }
                if ($points.Reason.Length -gt 0) { $count.Failed++; [void]$reason.Add($points.Reason); continue }
                $recoveryRead.Add([pscustomobject]@{ Entry = $entry; Fact = $points.Fact })
            }

            $withoutVaultTier = 0
            $snapshotOnly = 0
            $encryptedCross = 0
            $unmanagedCross = 0
            $needsProperty = 0
            $zonalSnapshot = 0
            $zonalEncrypted = 0
            $subscriptionItems = 0
            $readable = 0
            foreach ($result in $recoveryRead) {
                $entry = $result.Entry
                $fact = $result.Fact
                $encryptionMatters = ($entry.SubscriptionIntent -or $optionZonal) -and $fact.Tier -cne 'None'
                if ($encryptionMatters -and $fact.Encrypted -ceq 'Unknown') { $count.Failed++; [void]$reason.Add('engine-error'); continue }
                # An item that Learn excludes (an ADE-encrypted VM, a point of a VM on unmanaged disks) is a finding whatever the setting of Cross Subscription Restore is: enabling the
                # setting cannot help it, so the setting is not read for it and the item does not count as one that needs it.
                $excluded = ($fact.Encrypted -ceq 'True') -or ($fact.Managed -ceq 'False')
                $targetIsVault = $false
                if ($entry.SubscriptionIntent -and $fact.Tier -ceq 'Vault' -and -not $excluded) {
                    $target = if ($setting.UseTwin -and $twinSubscription -is [string] -and $twinSubscription.Length -gt 0 -and -not [string]::Equals($entry.Subscription, $twinSubscription, [System.StringComparison]::OrdinalIgnoreCase)) { $twinSubscription } else { $null }
                    $vaultSubscription = [string](Get-Field -InputObject $vault -Path 'subscriptionId')
                    $targetIsVault = ($null -ne $target) -and [string]::Equals($target, $vaultSubscription, [System.StringComparison]::OrdinalIgnoreCase)
                    if (-not $targetIsVault -and $subscriptionState -ceq 'Unknown') { $count.Failed++; [void]$reason.Add('engine-error'); continue }
                }
                $readable++
                if ($fact.Tier -cne 'Vault') { $withoutVaultTier++ }
                if ($entry.SubscriptionIntent) {
                    $subscriptionItems++
                    if ($fact.Tier -ceq 'Snapshot') { $snapshotOnly++ }
                    if ($fact.Encrypted -ceq 'True') { $encryptedCross++ }
                    if ($fact.Managed -ceq 'False') { $unmanagedCross++ }
                    if ($fact.Tier -ceq 'Vault' -and -not $excluded -and -not $targetIsVault) { $needsProperty++ }
                }
                if ($optionZonal) {
                    if ($fact.Tier -ceq 'Snapshot') { $zonalSnapshot++ }
                    if ($fact.Encrypted -ceq 'True') { $zonalEncrypted++ }
                }
            }
            $count.Inspected += $readable

            if ($subscriptionItems -gt 0) {
                $detailPart = [System.Collections.Generic.List[string]]::new()
                if ($needsProperty -gt 0 -and $subscriptionState -ceq 'PermanentlyDisabled') { $detailPart.Add("permanently disabled (irreversible); $needsProperty of $readable need it") }
                elseif ($needsProperty -gt 0 -and $subscriptionState -ceq 'Disabled') { $detailPart.Add("Disabled; $needsProperty of $readable need it") }
                if ($snapshotOnly -gt 0) { $detailPart.Add("$snapshotOnly of $readable snapshot-only") }
                if ($encryptedCross -gt 0) { $detailPart.Add("$encryptedCross of $readable encrypted (ADE)") }
                if ($unmanagedCross -gt 0) { $detailPart.Add("$unmanagedCross of $readable on unmanaged disks") }
                if ($detailPart.Count -gt 0) { & $newFinding 'cross-subscription' $vault (Join-DetailPart -Part $detailPart.ToArray()) }
            }
            if ($optionZonal) {
                $detailPart = [System.Collections.Generic.List[string]]::new()
                if ($zonalVault -ceq 'Fail') { $detailPart.Add((Get-ZonalVaultDetail -Vault $vault)) }
                if ($zonalSnapshot -gt 0) { $detailPart.Add("$zonalSnapshot of $readable snapshot-only") }
                if ($zonalEncrypted -gt 0) { $detailPart.Add("$zonalEncrypted of $readable encrypted") }
                if ($detailPart.Count -gt 0) { & $newFinding 'zonal' $vault (Join-DetailPart -Part $detailPart.ToArray()) }
            }
            if ($withoutVaultTier -gt 0) { & $newFinding 'vault-tier' $vault "$withoutVaultTier of $readable item(s) have no vault-tier recovery point" }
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
    $scope = @{ unit = 'items'; total = $count.Total; inspected = $count.Inspected; skipped = $count.Skipped; timedOut = $count.TimedOut; failed = $count.Failed }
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
else { Invoke-RestoreReadiness -Context $Context -Option $Options }
