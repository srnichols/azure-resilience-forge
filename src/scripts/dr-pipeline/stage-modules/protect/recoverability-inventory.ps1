#Requires -Version 7.4

<#
.SYNOPSIS
    The stage module recoverability-inventory: which protected items exist, and when each of them was last restored in a drill.

.DESCRIPTION
    Reads only. The protected items and the failed backup jobs of the last 14 days come from one Azure Resource Graph query over
    recoveryservicesresources (Recovery Services protected items and Backup vault instances, in the vaults that Get-VaultFacts puts in scope).
    The drill history comes from the file Options.drillHistoryPath or, when there is none, from BCDRValidationResult_CL in the workspace of the
    context. The join, the counts and the findings are RecoverabilityInventory.psm1; this script is the stage-module entrypoint around it.

    The result is one native stage-module result: stage protect, class protection-posture, finding category recovery. The scope unit is protected-item.
    The coverage is
        complete        every item was read and every history record is attributable; the result then carries the two canonical measurements
                        posture.items.protected and posture.items.neverdrilled (unit count, counts only, never estimated)
        partial         the history cannot be attributed (drill-history-unattributed), cannot be read (rbac, timeout, customer-config), the read
                        stopped at a limit (vault-limit, timeout), the vault scope was partial (the reason of Get-VaultFacts) or a word of the
                        service was not understood (engine-error); no measurement and no never-drilled finding
        unavailable     the baseline is invalid (baseline-invalid), no vault was found (no-vaults-found), the vault scope was not read or not
                        understood, or the read of the items was denied or failed (rbac, customer-config, timeout, engine-error)
        not-applicable  the manifest names a backup provider other than Azure Backup (provider-not-azure-backup)
    Per item the findings are unprotected, backup-failing, never-drilled, overdue and last-drill-failed. A finding carries the id of the item as
    its resource reference and never a name; its id, severity, title and remediation are the baseline's (PIF-3). A history error that is none of
    rbac, timeout, customer-config or a missing table is not caught: the orchestrator records it as unavailable(engine-error).

    The words of the service: a word that is not one of its documented spellings is Unknown, never healthy. The coverage
    of Get-VaultFacts has the state complete, partial or unavailable and, for the last two, a reason that the facts write (partial: timeout, rbac,
    engine-error, vault-limit; unavailable: rbac, timeout, engine-error, no-vaults-found); any other state is unavailable(engine-error), and any
    other reason, in any letter case, is engine-error. A job row that the query selected in another letter case (failed, backup) is a word that is
    not understood: engine-error. allowNameMatch is read as a boolean. When a result has several reasons it takes the first of timeout, rbac,
    engine-error, customer-config and vault-limit. The type of a vault is not read: the facts give vault ids only.

    When Context.ArtifactsDir is set the script writes <ArtifactsDir>/posture/recoverability-inventory.json (the findings, the applied overrides,
    the coverage and the items counts) and nothing else; -Preflight and -WhatIf write nothing, and -Preflight makes no call to Azure.
    Every call is a GET or a query POST through Invoke-ScanAzRest. The four posture functions (Get-VaultFacts, Read-PostureBaseline,
    New-PostureFinding, Resolve-PostureOverride) are resolved by name, and the real libraries are imported only when a name is not defined.

.PARAMETER Context
    The ScanContext. SubscriptionId is needed for the Resource Graph read; WorkspaceResourceId only for the workspace history; ArtifactsDir only
    for the artifact; DeadlineUtc is honoured by the wrappers; Manifest.spec.source.backupProvider (or the deprecated backupPartner, read as
    partner:<id>; anything but exactly azure-backup is another provider) and Manifest.spec.validation.schedule are read.

.PARAMETER Options
    drillHistoryPath, maxDrillAgeDays (1 to 3650, default 92; the manifest schedule wins), allowNameMatch (a boolean, default false: a value that
    is not a boolean is read as false), maxFindings (1 to 1000, default 50) and overrides (at most 50, applied through Resolve-PostureOverride).
    Anything that cannot be read falls back to the default.

.PARAMETER Preflight
    Returns the row { id, ok, kind, message, remediation? } of the one prerequisite, baseline-invalid: the shipped baseline is read and valid.
    It has no side effect and never throws.

.EXAMPLE
    & .\recoverability-inventory.ps1 -Context $context -Options @{ drillHistoryPath = 'C:\drills\history.json' }
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$lib = Join-Path $PSScriptRoot '..' '..' 'lib'
Import-Module (Join-Path $lib 'ScanEngine.Common.psm1')
Import-Module (Join-Path $lib 'ScanQuery.psm1')
Import-Module (Join-Path $lib 'StageModule.Common.psm1')
Import-Module (Join-Path $lib 'RecoverabilityInventory.psm1')

# A name that is already defined (a stub, a test double, the real function) is used as it is; the real libraries are the fallback.
$script:PostureError = $null
$postureName = @('Get-VaultFacts', 'Read-PostureBaseline', 'New-PostureFinding', 'Resolve-PostureOverride')
try {
    if (@($postureName | Where-Object { $null -eq (Get-Command -Name $_ -CommandType Function -ErrorAction SilentlyContinue) }).Count -gt 0) {
        Import-Module (Join-Path $lib 'VaultFacts.psm1')
        Import-Module (Join-Path $lib 'ProtectionPosture.psm1')
    }
}
catch { $script:PostureError = $_ }

$script:ModuleId = 'recoverability-inventory'
$script:ModuleVersion = '1.0.0'
$script:ModuleClass = 'protection-posture'
$script:ScopeUnit = 'protected-item'
$script:CheckPrefix = 'recoverability-inventory.'
$script:HistoryTable = 'BCDRValidationResult_CL'
$script:HistoryQuery = 'BCDRValidationResult_CL | project TimeGenerated, ValidationId, CellId, OverallResult, ValidationSchedule | order by TimeGenerated desc | take 1000'
$script:HistoryTimespan = 'P365D'
$script:ItemQuery = "recoveryservicesresources | where type =~ 'microsoft.recoveryservices/vaults/backupfabrics/protectioncontainers/protecteditems' or type =~ 'microsoft.dataprotection/backupvaults/backupinstances' or (type =~ 'microsoft.recoveryservices/vaults/backupjobs' and tostring(properties.operation) =~ 'Backup' and tostring(properties.status) =~ 'Failed') | project id, name, type, location, properties | order by id asc"
$script:BaselinePath = Join-Path $PSScriptRoot '..' '..' '..' '..' 'manifests' 'catalog' 'posture-baselines' 'forge-protection-baseline.json'
$script:DefaultMaxFindings = 50
$script:AzureBackupProvider = 'azure-backup'
$script:MeasurementProtected = 'posture.items.protected'
$script:MeasurementNeverDrilled = 'posture.items.neverdrilled'
# The words that Get-VaultFacts writes in the coverage of its answer (VaultFacts.psm1). Any other state is unavailable(engine-error), and any other reason, another letter case included, is engine-error.
$script:FactsState = @('complete', 'partial', 'unavailable')
$script:FactsPartialReason = @('timeout', 'rbac', 'engine-error', 'vault-limit')
$script:FactsUnavailableReason = @('rbac', 'timeout', 'engine-error', 'no-vaults-found')

function Get-ContextMember {
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    # Nothing is emitted for a member that is absent (not a null), so that @(Get-ContextMember ...) is an empty list and not a list of one null.
    if ($null -eq $InputObject) { return }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return }
    $property.Value
}

function Get-ContextText {
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    $value = Get-ContextMember -InputObject $InputObject -Name $Name
    if ($value -is [string] -and -not [string]::IsNullOrWhiteSpace($value)) { return $value }
}

function Get-BackupProvider {
    # spec.source.backupProvider, else partner:<backupPartner> (the deprecated member; the vault security modules and restore-readiness read it so), else nothing: the manifest names no
    # provider. A text that is empty names none; anything but exactly azure-backup is another provider.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Context)

    $source = Get-ContextMember -InputObject (Get-ContextMember -InputObject (Get-ContextMember -InputObject $Context -Name 'Manifest') -Name 'spec') -Name 'source'
    $provider = Get-ContextMember -InputObject $source -Name 'backupProvider'
    if ($provider -is [string] -and $provider.Length -gt 0) { return $provider }
    $partner = Get-ContextMember -InputObject $source -Name 'backupPartner'
    if ($partner -is [string] -and $partner.Length -gt 0) { return ('partner:' + $partner) }
}

function Test-TextEqual {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Left, [AllowNull()][object]$Right, [switch]$IgnoreCase)

    if ($Left -isnot [string] -or $Right -isnot [string]) { return $false }
    $comparison = if ($IgnoreCase) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
    [string]::Equals($Left, $Right, $comparison)
}

function Get-FactsOutcome {
    # The state and the reason of the coverage of Get-VaultFacts as this module reads them. A state that is not complete, partial or unavailable is unavailable(engine-error): the vault scope was
    # not understood, so nothing was read. A reason that Get-VaultFacts does not write for its state, another letter case and a missing reason included, is engine-error.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Facts)

    $coverage = Get-ContextMember -InputObject $Facts -Name 'coverage'
    $state = Get-ContextMember -InputObject $coverage -Name 'state'
    $reason = Get-ContextMember -InputObject $coverage -Name 'reason'
    # The words are compared ordinally, as restore-readiness and air-gap-pattern do: -ceq and -ccontains follow culture rules, under which a zero-width space or a soft hyphen inside a word is
    # ignorable and the word is read as the documented one.
    $isWord = { param([object]$Value, [string[]]$Word) foreach ($candidate in $Word) { if (Test-TextEqual -Left $Value -Right $candidate) { return $true } }; $false }
    if (-not (& $isWord $state $script:FactsState)) { return [pscustomobject]@{ State = 'unavailable'; Reason = 'engine-error' } }
    if (Test-TextEqual -Left $state -Right 'complete') { return [pscustomobject]@{ State = 'complete'; Reason = '' } }
    $known = if (Test-TextEqual -Left $state -Right 'unavailable') { $script:FactsUnavailableReason } else { $script:FactsPartialReason }
    [pscustomobject]@{ State = $state; Reason = $(if (& $isWord $reason $known) { $reason } else { 'engine-error' }) }
}

function Get-InventoryResult {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][datetime]$StartedAt,
        [Parameter(Mandatory)][string]$State,
        [string]$Reason,
        [object]$Scope,
        [object[]]$Finding = @(),
        [object[]]$Measurement = @(),
        [string]$ArtifactPath,
        [string[]]$Source = @()
    )

    $arguments = @{
        Stage         = 'protect'
        ModuleId      = $script:ModuleId
        ModuleVersion = $script:ModuleVersion
        ModuleClass   = $script:ModuleClass
        Maturity      = 'ga'
        Source        = $Source
        StartedAt     = $StartedAt
        CompletedAt   = [datetime]::UtcNow
        CoverageState = $State
        Finding       = $Finding
        Measurement   = $Measurement
    }
    if (-not [string]::IsNullOrEmpty($Reason)) { $arguments['Reason'] = $Reason }
    if ($null -ne $Scope) { $arguments['Scope'] = $Scope }
    if (-not [string]::IsNullOrEmpty($ArtifactPath)) { $arguments['ArtifactPath'] = $ArtifactPath }
    New-StageModuleResult @arguments
}

# How a failed read ends: timeout (the deadline), table-missing (the history table), rbac (HTTP 401 or 403), customer-config (a wrong argument)
# or engine-error (anything else).
function Get-ReadFailure {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $exception = $ErrorRecord.Exception
    if ($exception -is [ScanDeadlineExceeded]) { return 'timeout' }
    if ([string]::Equals($ErrorRecord.FullyQualifiedErrorId, 'TableNotFound', [System.StringComparison]::Ordinal)) { return 'table-missing' }
    if ($exception -is [ScanAzRestFailed]) {
        $code = $exception.StatusCode
        if ($code -is [int] -and ($code -eq 401 -or $code -eq 403)) { return 'rbac' }
        return 'engine-error'
    }
    if ($exception -is [System.ArgumentException]) { return 'customer-config' }
    'engine-error'
}

function Test-DeadlinePassed {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $deadline = Get-ContextMember -InputObject $Context -Name 'DeadlineUtc'
    ($deadline -is [datetime]) -and ([datetime]::UtcNow -ge $deadline.ToUniversalTime())
}

function Get-ItemFinding {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Issue,
        [Parameter(Mandatory)][object]$Baseline
    )

    # The builder is given a stand-in for a vault whose id is the item id and which carries no name: the finding is named after the item by its
    # resource id only. The id, the severity and the remediation are the builder's; the category and the reference are set here, and the title is read from the baseline itself (PIF-3: the title
    # of a check is the baseline's), so that nothing that a builder returns can put a name into it. No detail is given to the builder: the real one cuts a detail at 80 characters.
    $checkId = $script:CheckPrefix + $Issue.kind
    $subscription = ''
    $found = [regex]::Match($Issue.itemId, '\A/subscriptions/([0-9A-Fa-f-]{36})/')
    if ($found.Success) { $subscription = $found.Groups[1].Value }
    $standIn = [pscustomobject]@{ id = $Issue.itemId; name = 'protected-item'; type = 'Microsoft.RecoveryServices/vaults/backupFabrics/protectionContainers/protectedItems'; location = ''; subscriptionId = $subscription; facts = [pscustomobject]@{}; readErrors = @() }
    $built = New-PostureFinding -Check $checkId -Vault $standIn -Baseline $Baseline
    $title = Get-ContextText -InputObject (Get-ContextMember -InputObject (Get-ContextMember -InputObject $Baseline -Name 'checks') -Name $checkId) -Name 'title'
    if ($null -eq $title) { throw [System.InvalidOperationException]::new('The baseline has no title for the check of the finding.') }
    $finding = [ordered]@{
        id          = [string](Get-ContextMember -InputObject $built -Name 'id')
        severity    = [string](Get-ContextMember -InputObject $built -Name 'severity')
        category    = 'recovery'
        title       = $title
        resourceRef = $Issue.itemId
    }
    $remediation = Get-ContextText -InputObject $built -Name 'remediation'
    if ($null -ne $remediation) { $finding['remediation'] = $remediation }
    [pscustomobject]$finding
}

function Write-InventoryArtifact {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$ArtifactsDir,
        [Parameter(Mandatory)][object]$Content
    )

    $folder = Join-Path $ArtifactsDir 'posture'
    $path = Join-Path $folder 'recoverability-inventory.json'
    if (-not $PSCmdlet.ShouldProcess($path, 'Write the posture artifact of the module')) { return '' }
    $null = [System.IO.Directory]::CreateDirectory($folder)
    [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $Content -Depth 8), [System.Text.UTF8Encoding]::new($false))
    $path
}

$started = [datetime]::UtcNow

if ($Preflight) {
    $baselineProblem = $true
    try {
        if ($null -eq $script:PostureError) {
            $null = Read-PostureBaseline -Path $script:BaselinePath
            $baselineProblem = $false
        }
    }
    catch { $baselineProblem = $true }
    $row = [ordered]@{ id = 'baseline-invalid'; ok = (-not $baselineProblem); kind = 'customer-config'; message = $(if ($baselineProblem) { 'The shipped protection baseline could not be read or is not valid.' } else { 'The shipped protection baseline is read and valid.' }) }
    if ($baselineProblem) { $row['remediation'] = 'Restore src/manifests/catalog/posture-baselines/forge-protection-baseline.json from the repository.' }
    return @([pscustomobject]$row)
}

# 1. The provider: another backup provider than Azure Backup has no item in this inventory.
$provider = Get-BackupProvider -Context $Context
if ($null -ne $provider -and -not [string]::Equals($provider, $script:AzureBackupProvider, [System.StringComparison]::Ordinal)) {
    return Get-InventoryResult -StartedAt $started -State 'not-applicable' -Reason 'provider-not-azure-backup'
}

# 2. The baseline: local, and the same file that the preflight reads.
if ($null -ne $script:PostureError) { return Get-InventoryResult -StartedAt $started -State 'unavailable' -Reason 'engine-error' }
$baseline = $null
try { $baseline = Read-PostureBaseline -Path $script:BaselinePath }
catch { return Get-InventoryResult -StartedAt $started -State 'unavailable' -Reason 'baseline-invalid' }
$source = @('{0}@{1}' -f (Get-ContextText -InputObject $baseline -Name 'id'), (Get-ContextText -InputObject $baseline -Name 'version'))

# 3. The vaults in scope and the items in them (one Resource Graph read). A failure ends the run as unavailable.
$items = [System.Collections.Generic.List[object]]::new()
$failing = [string[]]@()
$itemReadReason = ''
try {
    $facts = Get-VaultFacts -Context $Context -Options @{}
    $outcome = Get-FactsOutcome -Facts $facts
    if ($outcome.State -ceq 'unavailable') { return Get-InventoryResult -StartedAt $started -State 'unavailable' -Reason $outcome.Reason -Source $source }
    $vaultId = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($vault in @(Get-ContextMember -InputObject $facts -Name 'vaults')) {
        $id = Get-ContextText -InputObject $vault -Name 'id'
        if ($null -ne $id) { [void]$vaultId.Add($id) }
    }
    if ($vaultId.Count -eq 0) { return Get-InventoryResult -StartedAt $started -State 'unavailable' -Reason 'no-vaults-found' -Source $source }
    # Each source of doubt gives a reason (the vault scope gives none when it is complete); the result takes the first of the order of the group.
    $itemReason = [System.Collections.Generic.List[string]]::new()
    $itemReason.Add($outcome.Reason)

    $answer = Invoke-ScanAzGraph -Context $Context -Query $script:ItemQuery
    if ($answer.Truncated) { $itemReason.Add($(if (Test-DeadlinePassed -Context $Context) { 'timeout' } else { 'vault-limit' })) }
    foreach ($row in $answer.Rows) {
        $item = ConvertTo-InventoryItem -Row $row
        if ($null -ne $item -and $null -ne $item.vaultId -and $vaultId.Contains($item.vaultId)) { $items.Add($item) }
    }
    $failing = Get-FailingBackupItem -Item $items.ToArray() -Job @($answer.Rows)
    if ((Measure-UnknownBackupJob -Job @($answer.Rows)) -gt 0) { $itemReason.Add('engine-error') }
    $itemReadReason = [string](Get-FirstInventoryReason -Reason $itemReason.ToArray())
}
catch {
    $failure = Get-ReadFailure -ErrorRecord $_
    $reason = if ($failure -ceq 'table-missing') { 'engine-error' } else { $failure }
    return Get-InventoryResult -StartedAt $started -State 'unavailable' -Reason $reason -Source $source
}

# 4. The drill history. A denied read, a deadline, a wrong configuration and a missing table make the inventory partial; any other error is
# not caught here.
$history = [System.Collections.Generic.List[object]]::new()
$historyState = 'read'
$historyReason = ''
$unreadable = 0
$historyPath = Get-ContextText -InputObject $Options -Name 'drillHistoryPath'
$workspace = Get-ContextText -InputObject $Context -Name 'WorkspaceResourceId'
if ($null -ne $historyPath) {
    $read = Read-DrillHistoryFile -Path $historyPath
    if ($null -ne $read.error) { $historyState = 'unreadable'; $historyReason = 'customer-config' }
    else { foreach ($record in $read.records) { $history.Add($record) } }
}
elseif ($null -ne $workspace) {
    try {
        $answer = Invoke-ScanLogQuery -Context $Context -Query $script:HistoryQuery -Timespan $script:HistoryTimespan -TableName $script:HistoryTable
        if ($answer.Partial) { throw [System.InvalidOperationException]::new('The workspace answered the drill-history query only in part.') }
        foreach ($row in $answer.Rows) {
            $record = ConvertTo-DrillHistoryRecord -Row $row
            if ($null -ne $record) { $history.Add($record) } else { $unreadable++ }
        }
    }
    catch {
        $failure = Get-ReadFailure -ErrorRecord $_
        if ($failure -ceq 'timeout' -or $failure -ceq 'rbac' -or $failure -ceq 'customer-config') { $historyState = 'unreadable'; $historyReason = $failure }
        elseif ($failure -ceq 'table-missing') { $historyState = 'unreadable'; $historyReason = 'customer-config' }
        else { throw }
    }
}
else { $historyState = 'unreadable'; $historyReason = 'customer-config' }

# 5. The inventory, its findings and the result.
$schedule = Get-ContextText -InputObject (Get-ContextMember -InputObject (Get-ContextMember -InputObject (Get-ContextMember -InputObject $Context -Name 'Manifest') -Name 'spec') -Name 'validation') -Name 'schedule'
# A flag is read as a boolean: a text or a number is no flag, and the name match is the option that must be asked for, so it stays off.
$nameMatch = Get-ContextMember -InputObject $Options -Name 'allowNameMatch'
$setting = @{
    nowUtc         = [datetime]::UtcNow
    intervalDays   = Get-InventoryInterval -Schedule ([string]$schedule) -MaxDrillAgeDays (Get-ContextMember -InputObject $Options -Name 'maxDrillAgeDays')
    allowNameMatch = ($nameMatch -is [bool]) -and $nameMatch
    historyState   = $historyState
    historyReason  = $historyReason
    unreadable     = $unreadable
    itemReadReason = $itemReadReason
    failingItemId  = $failing
}
$inventory = Get-RecoverabilityInventory -Item $items.ToArray() -History $history.ToArray() -Setting $setting

$finding = [System.Collections.Generic.List[object]]::new()
foreach ($issue in $inventory.issues) { $finding.Add((Get-ItemFinding -Issue $issue -Baseline $baseline)) }
$findings = $finding.ToArray()
$applied = @()
$overrides = @(Get-ContextMember -InputObject $Options -Name 'overrides')
if ($overrides.Count -gt 0) {
    $resolved = Resolve-PostureOverride -Findings $findings -Overrides $overrides -NowUtc $setting.nowUtc
    $findings = @(Get-ContextMember -InputObject $resolved -Name 'findings')
    $applied = @(Get-ContextMember -InputObject $resolved -Name 'applied')
}
$maxFindings = $script:DefaultMaxFindings
$configured = Get-ContextMember -InputObject $Options -Name 'maxFindings'
if (($configured -is [int] -or $configured -is [long]) -and $configured -ge 1 -and $configured -le 1000) { $maxFindings = [int]$configured }
$limited = Limit-InventoryFinding -Finding $findings -Maximum $maxFindings

$measurement = @()
if ($inventory.coverage.state -ceq 'complete') {
    $observedAt = [datetimeoffset]$setting.nowUtc
    $measurement = @(
        New-StageMeasurement -Name $script:MeasurementProtected -Value $inventory.items.protected -Unit 'count' -Source 'platform' -ObservedAt $observedAt
        New-StageMeasurement -Name $script:MeasurementNeverDrilled -Value $inventory.items.neverDrilled -Unit 'count' -Source 'platform' -ObservedAt $observedAt
    )
}
$resultArgument = @{
    StartedAt   = $started
    State       = $inventory.coverage.state
    Reason      = [string]$inventory.coverage.reason
    Scope       = @{ unit = $script:ScopeUnit; total = $inventory.items.total; inspected = $inventory.items.total; skipped = $limited.overflow; timedOut = 0; failed = 0 }
    Finding     = $limited.kept
    Measurement = $measurement
    Source      = $source
}
$result = Get-InventoryResult @resultArgument

$artifactsDir = Get-ContextText -InputObject $Context -Name 'ArtifactsDir'
if ($null -ne $artifactsDir) {
    $content = [ordered]@{
        moduleId  = $script:ModuleId
        checkedAt = $setting.nowUtc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
        vaults    = @()
        findings  = $limited.kept
        overrides = $applied
        coverage  = $result.coverage
        items     = [ordered]@{ total = $inventory.items.total; protected = $inventory.items.protected; neverDrilled = $inventory.items.neverDrilled; lastDrillAt = $inventory.items.lastDrillAt }
    }
    $written = Write-InventoryArtifact -ArtifactsDir $artifactsDir -Content $content
    if ($written.Length -gt 0) { $result = Get-InventoryResult @resultArgument -ArtifactPath $written }
}
$result
