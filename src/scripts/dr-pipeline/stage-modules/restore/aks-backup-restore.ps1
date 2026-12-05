#Requires -Version 7.4

# Restore provider aks-backup-restore: Azure Backup for AKS into a NEW private cluster of the twin, never into the source cluster.
# Documentation only: no cluster and no Backup vault was available to read, so nothing here is validated against Azure. Every REST member that no file of
# the repository shows is marked unverified below.
#
# The call: the pre-flight (reads only) judges the source, the recovery point, the region, the twin group and network, the nodes, the vault network, the Azure
# Files rule and the roles. The run then creates, each ref recorded BEFORE the call that creates its resource, the vault-tier staging account (a temporary), the
# cluster, the account of the Backup Extension, the extension and the Trusted Access binding (children of the cluster: no ref), gives the allowed roles through
# Invoke-WithRestoreRole (nested, one scope per call, never to the caller, never Contributor), and triggers the restore, the one write that leaves the twin.
# Its finally block passes the executor the refs that it created, or only the temporary one when the restore completed. This file sends no DELETE of its own.
#
# The script reads $Context and $Options from its parameters and, in its functions, from the script scope.
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight,
    [ValidateSet('residue', 'none')][string]$StagingResidueOverride
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$libDir = Join-Path $PSScriptRoot '..' '..' 'lib'
foreach ($moduleName in 'ScanEngine.Common', 'ForgeRunTag', 'RestoreProvider', 'RestorePreflight', 'RestoreRole', 'DrPipeline.Common', 'DataServiceRestore.Common', 'AzureBackupRest') {
    Import-Module -Name (Join-Path $libDir "$moduleName.psm1") -ErrorAction Stop
}

# ---- constants: one block each ----

$ProviderId = 'aks-backup-restore'
$ProviderVersion = '1.0.0'
$ProviderKind = 'native'

# The Azure Files rule: the pre-flight reason, the finding of the result and the csr-constraint description of the descriptor read this one sentence.
$AzureFilesSentence = 'Azure Files volumes restore only within the same subscription and region'
$AzureFilesVolumeType = 'AzureFileShareSMB'

# stagingResidue of the recorded manifest of the live reads (providers.aks-backup-restore.stagingResidue): a test pins this value to it where the manifest exists. The test-only parameter StagingResidueOverride
# takes the other branch; no option and no read of the manifest at run time.
$StagingResidue = 'residue'
$stagingResidueInEffect = $StagingResidue
if ($PSBoundParameters.ContainsKey('StagingResidueOverride')) { $stagingResidueInEffect = $StagingResidueOverride }

$DefaultPollSeconds = 30
$DefaultTimeoutMinutes = 360
$MaxPollSeconds = 3600
$MaxTimeoutMinutes = 1440
$MaxPages = 20
$MaxItems = 1000
$ArmHost = 'management.azure.com'
$NodeCount = 1
$MinNodeCores = 2
$MinNodeMemoryMb = 4096
$PrivateEndpointSubnetSuffix = '-pe'

$VaultType = 'Microsoft.DataProtection/backupVaults'
$InstanceType = 'Microsoft.DataProtection/backupVaults/backupInstances'
$ClusterType = 'Microsoft.ContainerService/managedClusters'
$IdentityType = 'Microsoft.ManagedIdentity/userAssignedIdentities'

# What the run creates, besides the names that New-DataRestoreName gives (unverified: the REST members of the cluster, the extension and the binding are in no file
# of the repository beyond the synthetic fixture bodies; the configuration settings of the extension are from the az k8s-extension reference).
$ExtensionName = 'azure-aks-backup'
$ExtensionType = 'microsoft.dataprotection.kubernetes'
$ExtensionReleaseNamespace = 'dataprotection-microsoft'
$BindingName = 'forge-backup-vault'
$BindingRole = 'Microsoft.DataProtection/backupVaults/backup-operator'
$ContainerName = 'aks-backup'
$NodePoolName = 'system'
$StorageKind = 'StorageV2'
$StorageSku = 'Standard_LRS'
# The network access of each account, one named constant each. Disabled is the secure default; with it a restore into a private cluster cannot complete
# until the operator changes a constant to Enabled or the shared module gains a storage private endpoint (the documentation of the service is not clear on how a restore reaches the account).
$StagingPublicNetworkAccess = 'Disabled'
$ExtensionAccountPublicNetworkAccess = 'Disabled'
$StagingRole = 'restore-staging'
$RolePropagationBudgetSeconds = 900
$RolePollSeconds = 15
$FinalJobStatus = @('Completed', 'CompletedWithWarnings', 'Failed', 'Cancelled')
$JobListAttempts = 10
$DetailLimit = 480

# The findings of this provider: one table, a closed restore-provider-result finding each; the planned calls of -WhatIf are findings
# aks-backup-restore-plan-<n> that Get-AksPlanFinding builds.
$FindingTable = @(
    [pscustomobject]@{ Id = 'aks-azure-files-excluded'; Severity = 'medium'; Category = 'recovery' }
    [pscustomobject]@{ Id = 'aks-cleanup-failed'; Severity = 'high'; Category = 'recovery' }
    [pscustomobject]@{ Id = 'aks-job-completed-with-warnings'; Severity = 'medium'; Category = 'recovery' }
)

# {call, Azure action, scope kind}: the role pre-flight verifies what the operator holds at the scope of each row (vault = the Backup vault, twin = the twin group). The first
# six rows are the rbacActions of the recorded manifest of the live reads; the others are what this provider also sends.
$CallTable = @(
    [pscustomobject]@{ Call = 'restore-trigger'; Action = 'Microsoft.DataProtection/backupVaults/backupInstances/restore/action'; Scope = 'vault' }
    [pscustomobject]@{ Call = 'recovery-points-read'; Action = 'Microsoft.DataProtection/backupVaults/backupInstances/recoveryPoints/read'; Scope = 'vault' }
    [pscustomobject]@{ Call = 'cluster-write'; Action = 'Microsoft.ContainerService/managedClusters/write'; Scope = 'twin' }
    [pscustomobject]@{ Call = 'cluster-delete'; Action = 'Microsoft.ContainerService/managedClusters/delete'; Scope = 'twin' }
    [pscustomobject]@{ Call = 'extension-write'; Action = 'Microsoft.KubernetesConfiguration/extensions/write'; Scope = 'twin' }
    [pscustomobject]@{ Call = 'binding-write'; Action = 'Microsoft.ContainerService/managedClusters/trustedAccessRoleBindings/write'; Scope = 'twin' }
    [pscustomobject]@{ Call = 'jobs-read'; Action = 'Microsoft.DataProtection/backupVaults/backupJobs/read'; Scope = 'vault' }
    [pscustomobject]@{ Call = 'storage-account-write'; Action = 'Microsoft.Storage/storageAccounts/write'; Scope = 'twin' }
    [pscustomobject]@{ Call = 'container-write'; Action = 'Microsoft.Storage/storageAccounts/blobServices/containers/write'; Scope = 'twin' }
)

# {role name, principal source, scope, tier}: the roles that the helper may give (a role is read by name at run time; the principal is never the caller).
$RoleTable = @(
    [pscustomobject]@{ Role = 'Reader'; Principal = 'vault'; Scope = 'target-cluster'; Tier = 'operational' }
    [pscustomobject]@{ Role = 'Reader'; Principal = 'vault'; Scope = 'snapshot-group'; Tier = 'operational' }
    [pscustomobject]@{ Role = 'Storage Account Contributor'; Principal = 'vault'; Scope = 'staging-account'; Tier = 'vault' }
    [pscustomobject]@{ Role = 'Storage Blob Data Owner'; Principal = 'vault'; Scope = 'staging-account'; Tier = 'vault' }
    [pscustomobject]@{ Role = 'Storage Blob Data Contributor'; Principal = 'extension'; Scope = 'staging-account'; Tier = 'vault' }
    [pscustomobject]@{ Role = 'Storage Blob Data Contributor'; Principal = 'extension'; Scope = 'extension-account'; Tier = 'both' }
)

# The roles that the helper refuses (Contributor): the operator grants them, the run verifies them, Forge never requests them.
$VerifiedRoleTable = @(
    [pscustomobject]@{ Role = 'Contributor'; Principal = 'cluster'; Scope = 'snapshot-group'; Tier = 'both' }
    [pscustomobject]@{ Role = 'Contributor'; Principal = 'vault'; Scope = 'staging-group'; Tier = 'vault' }
)

# ---- members, ids, times ----

function Get-AksMember {
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    $property.Value
}

function Get-AksPath {
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string[]]$Path)

    $current = $InputObject
    foreach ($name in $Path) {
        if ($null -eq $current) { return $null }
        $current = Get-AksMember -InputObject $current -Name $name
    }
    $current
}

# The items of a member that holds a list, as an array (an empty one for a missing member). Read the result by plain assignment.
function Get-AksList {
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return , [object[]]@() }
    if ($Value -is [string] -or $Value -is [System.Collections.IDictionary]) { return , [object[]]@($Value) }
    if ($Value -is [System.Collections.IEnumerable]) { return , [object[]]@($Value) }
    , [object[]]@($Value)
}

function Test-AksSameText {
    param([AllowNull()][object]$Left, [AllowNull()][object]$Right)

    $Left -is [string] -and $Right -is [string] -and [string]::Equals($Left, $Right, [System.StringComparison]::OrdinalIgnoreCase)
}

# A region as the service writes it (lower case, no spaces), or $null when the text cannot be one: the same rule as ConvertTo-PreflightRegion of the stage-module framework.
function ConvertTo-AksRegion {
    param([AllowNull()][object]$Value)

    if ($Value -isnot [string] -or [string]::IsNullOrWhiteSpace($Value) -or -not [regex]::IsMatch($Value, '\A[\x20-\x7E]+\z')) { return $null }
    $region = $Value.ToLowerInvariant().Replace(' ', '')
    if ([regex]::IsMatch($region, '\A[a-z0-9]{2,40}\z')) { return $region }
    $null
}

# A time that a service answers, as UTC: a date of any kind, an offset date, or text. A zone-less text is read as UTC (the rule of the azure-backup-restore providers). $null when it is none of them.
function ConvertTo-AksInstant {
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return [datetime]::SpecifyKind($Value, [System.DateTimeKind]::Utc) }
        return $Value.ToUniversalTime()
    }
    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime }
    if ($Value -is [string]) {
        $parsed = [datetimeoffset]::MinValue
        if ([datetimeoffset]::TryParse($Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)) { return $parsed.UtcDateTime }
    }
    $null
}

# Context.Restore.RecoveryPoint.at: ISO 8601 text with Z or an offset, read with RoundtripKind in the invariant culture, or a date of kind Utc or Local.
function ConvertTo-AksRequestedInstant {
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return $null }
        return $Value.ToUniversalTime()
    }
    if ($Value -is [string] -and [regex]::IsMatch($Value, '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,7})?(Z|[+-][0-9]{2}:[0-9]{2})\z')) {
        $parsed = [datetime]::MinValue
        if ([datetime]::TryParse($Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) { return $parsed.ToUniversalTime() }
    }
    $null
}

function Format-AksInstant {
    param([Parameter(Mandatory)][datetime]$Value)

    $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

# An Azure resource id with a /providers/ segment as its parts, or $null: every segment is ASCII (letters, digits, dot, underscore, parentheses, dash).
function ConvertFrom-AksResourceId {
    param([AllowNull()][object]$ResourceId)

    if ($ResourceId -isnot [string] -or $ResourceId.Length -lt 16 -or $ResourceId.Length -gt 2048) { return $null }
    $parts = $ResourceId.Split('/')
    if ($parts.Count -lt 9 -or ($parts.Count - 7) % 2 -ne 0 -or $parts[0].Length -ne 0) { return $null }
    for ($index = 1; $index -lt $parts.Count; $index++) {
        if (-not [regex]::IsMatch($parts[$index], '\A[A-Za-z0-9._()-]{1,253}\z') -or $parts[$index].Trim('.').Length -eq 0) { return $null }
    }
    if (-not (Test-AksSameText -Left $parts[1] -Right 'subscriptions') -or -not [regex]::IsMatch($parts[2], '\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z')) { return $null }
    if (-not (Test-AksSameText -Left $parts[3] -Right 'resourceGroups') -or -not (Test-AksSameText -Left $parts[5] -Right 'providers')) { return $null }
    $names = [System.Collections.Generic.List[string]]::new()
    for ($index = 7; $index -lt $parts.Count; $index += 2) { $names.Add($parts[$index]) }
    [pscustomobject]@{ Subscription = $parts[2]; Group = $parts[4]; Type = ('{0}/{1}' -f $parts[6], ($names -join '/')); Name = $parts[$parts.Count - 1] }
}

function Test-AksResourceType {
    param([AllowNull()][object]$ResourceId, [Parameter(Mandatory)][string]$Type)

    $parts = ConvertFrom-AksResourceId -ResourceId $ResourceId
    $null -ne $parts -and (Test-AksSameText -Left $parts.Type -Right $Type)
}

# ---- reads ----

function Test-AksNotFound {
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $ErrorRecord.FullyQualifiedErrorId -ceq 'ScanAzRestFailed' -and $ErrorRecord.Exception.StatusCode -eq 404
}

# What a failed read says, never the message or the body of the answer: 'timeout', or the status and the service code. $null when the error is not a failed read.
function Get-AksReadFailureText {
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    if ($ErrorRecord.FullyQualifiedErrorId -ceq 'ScanDeadlineExceeded') { return 'timeout' }
    if ($ErrorRecord.FullyQualifiedErrorId -ceq 'ScanAzRestFailed') {
        $status = $ErrorRecord.Exception.StatusCode
        $code = [string]$ErrorRecord.Exception.ServiceErrorCode
        $statusText = $(if ($null -ne $status) { [string]$status } else { 'unknown' })
        $codeText = $(if ([regex]::IsMatch($code, '\A[A-Za-z0-9_.-]{1,64}\z')) { $code } else { 'none' })
        return ('status {0}, service code {1}' -f $statusText, $codeText)
    }
    $null
}

# One GET: { Exists, Body, Failure }. A 404 is Exists false; any other failed read is Exists false with the text of the failure; another error is thrown.
function Read-AksResource {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Service, [hashtable]$UriParameter)

    $uri = '{0}?api-version={1}' -f $Path, (Get-DataRestoreApiVersion -Service $Service)
    try {
        if ($null -ne $UriParameter -and $UriParameter.Count -gt 0) { $body = Invoke-ScanAzRest -Context $Context -Uri $uri -Method GET -UriParameter $UriParameter }
        else { $body = Invoke-ScanAzRest -Context $Context -Uri $uri -Method GET }
    }
    catch {
        if (Test-AksNotFound -ErrorRecord $_) { return [pscustomobject]@{ Exists = $false; Body = $null; Failure = $null } }
        $text = Get-AksReadFailureText -ErrorRecord $_
        if ($null -eq $text) { throw }
        return [pscustomobject]@{ Exists = $false; Body = $null; Failure = $text }
    }
    [pscustomobject]@{ Exists = $true; Body = $body; Failure = $null }
}

# A next link, followed only on the ARM host, over https, under the path of the first request and with the api-version of the first request. Invoke-ScanAzRest refuses an
# ampersand and a percent sign in a url, so the path and the api-version stay in the url and every other query parameter goes in -UriParameter. $null when it is refused.
function ConvertFrom-AksNextLink {
    param([Parameter(Mandatory)][string]$NextLink, [Parameter(Mandatory)][string]$FirstPath, [Parameter(Mandatory)][string]$ApiVersion)

    $parsed = $null
    if (-not [System.Uri]::TryCreate($NextLink, [System.UriKind]::Absolute, [ref]$parsed)) { return $null }
    if ($parsed.Scheme -cne 'https' -or -not [string]::Equals($parsed.Host, $ArmHost, [System.StringComparison]::OrdinalIgnoreCase) -or $parsed.UserInfo.Length -gt 0 -or -not $parsed.IsDefaultPort) { return $null }
    $path = [System.Uri]::UnescapeDataString($parsed.AbsolutePath)
    if (-not $path.StartsWith($FirstPath, [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    $parameter = @{}
    $version = $null
    foreach ($pair in $parsed.Query.TrimStart('?').Split('&', [System.StringSplitOptions]::RemoveEmptyEntries)) {
        $at = $pair.IndexOf('=', [System.StringComparison]::Ordinal)
        if ($at -lt 1) { return $null }
        $name = [System.Uri]::UnescapeDataString($pair.Substring(0, $at))
        $value = [System.Uri]::UnescapeDataString($pair.Substring($at + 1))
        if ($name -ceq 'api-version') { $version = $value } else { $parameter[$name] = $value }
    }
    if ($version -cne $ApiVersion) { return $null }
    [pscustomobject]@{ Path = $path; UriParameter = $parameter }
}

# One bounded loop for every list that can page: { Items, Failure }. A page cap and an item cap, both named constants.
function Get-AksPagedList {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Service, [hashtable]$UriParameter)

    $version = Get-DataRestoreApiVersion -Service $Service
    $items = [System.Collections.Generic.List[object]]::new()
    $currentPath = $Path
    $currentParameter = $UriParameter
    for ($page = 1; $page -le $MaxPages; $page++) {
        $read = Read-AksResource -Path $currentPath -Service $Service -UriParameter $currentParameter
        if (-not $read.Exists) { return [pscustomobject]@{ Items = @(); Failure = $(if ($null -ne $read.Failure) { $read.Failure } else { 'status 404' }) } }
        foreach ($item in (Get-AksList -Value (Get-AksMember -InputObject $read.Body -Name 'value'))) {
            if ($items.Count -ge $MaxItems) { return [pscustomobject]@{ Items = @(); Failure = ('more than {0} items' -f $MaxItems) } }
            $items.Add($item)
        }
        $next = Get-AksMember -InputObject $read.Body -Name 'nextLink'
        if ($null -eq $next -or ([string]$next).Length -eq 0) { return [pscustomobject]@{ Items = $items.ToArray(); Failure = $null } }
        $follow = ConvertFrom-AksNextLink -NextLink ([string]$next) -FirstPath $Path -ApiVersion $version
        if ($null -eq $follow) { return [pscustomobject]@{ Items = @(); Failure = 'a next link that is not under the path of the first request on the ARM host' } }
        $currentPath = $follow.Path
        $currentParameter = $follow.UriParameter
    }
    [pscustomobject]@{ Items = @(); Failure = ('more than {0} pages' -f $MaxPages) }
}

# ---- checks ----

function ConvertTo-AksCheck {
    param([Parameter(Mandatory)][string]$Id, [AllowNull()][object]$Reason = $null)

    $pass = $null -eq $Reason -or ($Reason -is [string] -and $Reason.Length -eq 0)
    [pscustomobject]@{ id = $Id; state = $(if ($pass) { 'pass' } else { 'unavailable' }); reason = $(if ($pass) { $null } else { [string]$Reason }) }
}

function Get-AksPlanFailure {
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Reason)

    [pscustomobject]@{ Failure = (ConvertTo-AksCheck -Id $Id -Reason $Reason) }
}

# The reason of a check that needed a read that failed.
function Get-AksReadReason {
    param([Parameter(Mandatory)][string]$What, [Parameter(Mandatory)][AllowNull()][string]$Failure)

    if ($Failure -ceq 'timeout') { return 'timeout' }
    'The {0} could not be read ({1}).' -f $What, $Failure
}

# ---- the options ----

# The options of spec.restore, each read with a literal key. A problem names the option; the first one wins.
function Get-AksOptionSet {
    $set = [ordered]@{ Problem = $null; SourceId = $null; VaultId = $null; BackupVaultId = $null; NodeVmSize = $null; ClusterIdentityId = $null; IncludeAzureFiles = $true; PollSeconds = [double]$DefaultPollSeconds; TimeoutMinutes = [int]$DefaultTimeoutMinutes }
    $twinGroup = [string](Get-AksPath -InputObject $Context -Path @('Twin', 'ResourceGroup'))
    $source = $Options['sourceResourceId']
    $vaultId = $Options['backupVaultId']
    $size = $Options['nodeVmSize']
    $identity = $Options['clusterIdentityId']
    $files = $Options['includeAzureFiles']
    $poll = $Options['pollSeconds']
    $timeout = $Options['timeoutMinutes']

    if ($source -isnot [string] -or [string]::IsNullOrWhiteSpace($source)) {
        $set.Problem = 'options.sourceResourceId is required: name the Azure Backup instance (Microsoft.DataProtection/backupVaults/backupInstances) of the source cluster; this provider makes no discovery.'
        return [pscustomobject]$set
    }
    $parts = ConvertFrom-AksResourceId -ResourceId $source
    if ($null -eq $parts -or -not (Test-AksSameText -Left $parts.Type -Right $InstanceType) -or (Test-AksSameText -Left $parts.Group -Right $twinGroup)) {
        $set.Problem = 'options.sourceResourceId is not the id of an Azure Backup instance (Microsoft.DataProtection/backupVaults/backupInstances) outside the twin group.'
        return [pscustomobject]$set
    }
    $set.SourceId = $source
    $set.VaultId = $source.Substring(0, $source.LastIndexOf('/backupInstances/', [System.StringComparison]::OrdinalIgnoreCase))
    if ($null -ne $vaultId) {
        if (-not (Test-AksResourceType -ResourceId $vaultId -Type $VaultType)) {
            $set.Problem = 'options.backupVaultId is not the id of a Backup vault (Microsoft.DataProtection/backupVaults).'
            return [pscustomobject]$set
        }
        if (-not (Test-AksSameText -Left $vaultId -Right $set.VaultId)) {
            $set.Problem = 'options.backupVaultId is not the vault of the Azure Backup instance that options.sourceResourceId names.'
            return [pscustomobject]$set
        }
        $set.BackupVaultId = $vaultId
    }
    if ($null -ne $size) {
        if ($size -isnot [string] -or [string]::IsNullOrWhiteSpace($size)) {
            $set.Problem = 'options.nodeVmSize is not a text: name a virtual machine size of the region.'
            return [pscustomobject]$set
        }
        $set.NodeVmSize = $size
    }
    if ($null -ne $identity) {
        if (-not (Test-AksResourceType -ResourceId $identity -Type $IdentityType)) {
            $set.Problem = 'options.clusterIdentityId is not the id of a user-assigned managed identity (Microsoft.ManagedIdentity/userAssignedIdentities).'
            return [pscustomobject]$set
        }
        $set.ClusterIdentityId = $identity
    }
    if ($null -ne $files) {
        if ($files -isnot [bool]) {
            $set.Problem = 'options.includeAzureFiles is not a boolean.'
            return [pscustomobject]$set
        }
        $set.IncludeAzureFiles = $files
    }
    if ($null -ne $poll) {
        $isNumber = $poll -is [int] -or $poll -is [long] -or $poll -is [double] -or $poll -is [decimal]
        if (-not $isNumber -or [double]::IsNaN([double]$poll) -or [double]$poll -lt 0 -or [double]$poll -gt $MaxPollSeconds) {
            $set.Problem = ('options.pollSeconds is not a number from 0 to {0}.' -f $MaxPollSeconds)
            return [pscustomobject]$set
        }
        $set.PollSeconds = [double]$poll
    }
    if ($null -ne $timeout) {
        $isWhole = $timeout -is [int] -or $timeout -is [long] -or (($timeout -is [double] -or $timeout -is [decimal]) -and [double]$timeout -eq [math]::Floor([double]$timeout))
        if (-not $isWhole -or [double]$timeout -lt 1 -or [double]$timeout -gt $MaxTimeoutMinutes) {
            $set.Problem = ('options.timeoutMinutes is not a whole number of minutes from 1 to {0}.' -f $MaxTimeoutMinutes)
            return [pscustomobject]$set
        }
        $set.TimeoutMinutes = [int]$timeout
    }
    [pscustomobject]$set
}

# ---- the recovery points ----

# The points of the list that this provider can restore: a point carries its time (properties.recoveryPointTime: documented) and the stores that hold it
# (properties.recoveryPointDataStoresDetails[].type OperationalStore or VaultStore: unverified, the REST names are in no file). Operational is preferred.
function ConvertTo-AksRecoveryPoint {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Entries)

    $points = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $Entries) {
        $id = Get-AksMember -InputObject $entry -Name 'id'
        $time = ConvertTo-AksInstant -Value (Get-AksPath -InputObject $entry -Path @('properties', 'recoveryPointTime'))
        if ($id -isnot [string] -or $id.Length -eq 0 -or $null -eq $time) { continue }
        $stores = [System.Collections.Generic.List[string]]::new()
        foreach ($detail in (Get-AksList -Value (Get-AksPath -InputObject $entry -Path @('properties', 'recoveryPointDataStoresDetails')))) {
            $type = Get-AksMember -InputObject $detail -Name 'type'
            if ($type -is [string]) { $stores.Add($type) }
        }
        $operational = $stores.Contains('OperationalStore')
        if (-not $operational -and -not $stores.Contains('VaultStore')) { continue }
        $name = Get-AksMember -InputObject $entry -Name 'name'
        $points.Add([pscustomobject]@{
                Id          = $id
                Name        = $(if ($name -is [string]) { $name } else { $id.Substring($id.LastIndexOf('/') + 1) })
                Time        = $time
                Operational = $operational
                Tier        = $(if ($operational) { 'snapshot' } else { 'vault' })
                TierNative  = $(if ($operational) { 'OperationalStore' } else { 'VaultStore' })
            })
    }
    , $points.ToArray()
}

# The newest point, or, for a time, the nearest at or before it. A point in both stores is an operational one; two points of one time: the operational one, then the name.
function Select-AksRecoveryPoint {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Point, [AllowNull()][object]$At)

    $candidates = @($Point | Where-Object { $null -eq $At -or $_.Time -le $At })
    if ($candidates.Count -eq 0) { return $null }
    @($candidates | Sort-Object -Property @{ Expression = { $_.Time }; Descending = $true }, @{ Expression = { if ($_.Operational) { 0 } else { 1 } } }, @{ Expression = { $_.Name } })[0]
}

# ---- the plan: the source, the vault, the recovery point ----

# Reads the instance, its vault and its recovery points and chooses the point. Returns { Failure } (a customer-config check) when the call cannot go on, else the plan.
function Get-AksPlan {
    $option = Get-AksOptionSet
    if ($null -ne $option.Problem) { return (Get-AksPlanFailure -Id 'customer-config' -Reason $option.Problem) }
    $atRaw = Get-AksPath -InputObject $Context -Path @('Restore', 'RecoveryPoint', 'at')
    $at = $null
    if ($null -ne $atRaw) {
        $at = ConvertTo-AksRequestedInstant -Value $atRaw
        if ($null -eq $at) { return (Get-AksPlanFailure -Id 'customer-config' -Reason 'Context.Restore.RecoveryPoint.at is not an ISO 8601 time with Z or an offset (nor a date of kind Utc or Local).') }
    }

    $instance = Read-AksResource -Path $option.SourceId -Service 'aks-backup-restore'
    if ($null -ne $instance.Failure) { return (Get-AksPlanFailure -Id 'customer-config' -Reason (Get-AksReadReason -What 'Azure Backup instance that options.sourceResourceId names' -Failure $instance.Failure)) }
    if (-not $instance.Exists -or $null -eq $instance.Body) { return (Get-AksPlanFailure -Id 'customer-config' -Reason 'The Azure Backup instance that options.sourceResourceId names does not exist.') }
    $datasource = Get-AksPath -InputObject $instance.Body -Path @('properties', 'dataSourceInfo')
    $sourceClusterId = Get-AksMember -InputObject $datasource -Name 'resourceID'
    if (-not (Test-AksSameText -Left (Get-AksMember -InputObject $datasource -Name 'datasourceType') -Right $ClusterType) -or -not (Test-AksResourceType -ResourceId $sourceClusterId -Type $ClusterType)) {
        return (Get-AksPlanFailure -Id 'customer-config' -Reason 'The Azure Backup instance protects no Azure Kubernetes Service cluster: its data source is not a Microsoft.ContainerService/managedClusters resource.')
    }
    $sourceParts = ConvertFrom-AksResourceId -ResourceId $sourceClusterId

    $vaultId = $option.VaultId
    $vault = Read-AksResource -Path $vaultId -Service 'aks-backup-restore'
    if ($null -ne $vault.Failure) { return (Get-AksPlanFailure -Id 'customer-config' -Reason (Get-AksReadReason -What 'Backup vault of the instance' -Failure $vault.Failure)) }
    if (-not $vault.Exists -or $null -eq $vault.Body) { return (Get-AksPlanFailure -Id 'customer-config' -Reason 'The Backup vault of the instance does not exist.') }

    $volumeTypes = [System.Collections.Generic.List[object]]::new()
    foreach ($parameters in (Get-AksList -Value (Get-AksPath -InputObject $instance.Body -Path @('properties', 'policyInfo', 'policyParameters', 'backupDatasourceParametersList')))) {
        foreach ($volumeType in (Get-AksList -Value (Get-AksMember -InputObject $parameters -Name 'includedVolumeTypes'))) { $volumeTypes.Add($volumeType) }
    }
    $now = [datetime]::UtcNow
    $retention = $null
    $selected = $null
    $list = Get-AksPagedList -Path ('{0}/recoveryPoints' -f $option.SourceId) -Service 'aks-backup-restore'
    if ($null -ne $list.Failure) { $retention = ConvertTo-AksCheck -Id 'retention' -Reason (Get-AksReadReason -What 'recovery points of the instance (a complete list is needed)' -Failure $list.Failure) }
    else {
        $points = ConvertTo-AksRecoveryPoint -Entries $list.Items
        $oldest = $null
        if ($points.Count -gt 0) { $oldest = ($points | Sort-Object -Property { $_.Time })[0].Time }
        $window = $(if ($null -ne $oldest -and $now -gt $oldest) { $now - $oldest } else { [timespan]::FromDays(1) })
        $requested = $(if ($null -ne $at) { $at } else { $now })
        $answer = Test-DataRestoreWindow -RequestedAt $requested -EarliestAt $oldest -LatestAt $now -Window $window
        $retention = ConvertTo-AksCheck -Id 'retention' -Reason $(if ($answer.state -ceq 'pass') { $null } else { [string]$answer.reason })
        if ($retention.state -ceq 'pass') { $selected = Select-AksRecoveryPoint -Point $points -At $at }
        if ($retention.state -ceq 'pass' -and $null -eq $selected) { $retention = ConvertTo-AksCheck -Id 'retention' -Reason 'No recovery point lies at or before the requested time.' }
    }
    if ($null -ne $selected -and $selected.Tier -ceq 'vault' -and $stagingResidueInEffect -ceq 'residue') {
        return (Get-AksPlanFailure -Id 'customer-config' -Reason 'The recovery point is in the vault tier, and the staging residue of Azure Backup for AKS is unresolved (stagingResidue: residue): the staging resource group and account keep resources that no page says the service removes, so a vault-tier restore is not started; name a time that has an operational-tier point.')
    }

    [pscustomobject]@{
        Failure       = $null
        Option        = $option
        VaultId       = $vaultId
        Vault         = $vault.Body
        VaultLocation = Get-AksMember -InputObject $vault.Body -Name 'location'
        SourceCluster = [pscustomobject]@{ Id = $sourceClusterId; Subscription = $sourceParts.Subscription; Location = Get-AksMember -InputObject $datasource -Name 'resourceLocation' }
        HasAzureFiles = @($volumeTypes | Where-Object { Test-AksSameText -Left $_ -Right $AzureFilesVolumeType }).Count -gt 0
        Retention     = $retention
        Selected      = $selected
        At            = $at
        Now           = $now
    }
}

# ---- the nodes, the vault network, the Azure Files rule ----

# The size and the cores of the nodes from one read of the region's sizes (the name and numberOfCores: documented, unverified that the answer carries numberOfCores). The
# default is the smallest size with at least MinNodeCores cores and MinNodeMemoryMb of memory (sorted by cores, memory, name). { Size, Cores, Problem }.
function Get-AksVmSize {
    param([Parameter(Mandatory)][pscustomobject]$Plan)

    $region = ConvertTo-AksRegion -Value (Get-AksPath -InputObject $Context -Path @('Twin', 'Region'))
    $path = '/subscriptions/{0}/providers/Microsoft.Compute/locations/{1}/vmSizes' -f (Get-AksPath -InputObject $Context -Path @('Twin', 'SubscriptionId')), $region
    $read = Read-AksResource -Path $path -Service 'compute'
    if (-not $read.Exists -or $null -eq $read.Body) {
        $why = $(if ($null -ne $read.Failure) { $read.Failure } else { 'status 404' })
        return [pscustomobject]@{ Size = $null; Cores = 0; Problem = $(if ($why -ceq 'timeout') { 'timeout' } else { 'The virtual machine sizes of the region could not be read ({0}), so the cores of the nodes are unknown.' -f $why }) }
    }
    $sizes = [System.Collections.Generic.List[object]]::new()
    foreach ($item in (Get-AksList -Value (Get-AksMember -InputObject $read.Body -Name 'value'))) {
        $name = Get-AksMember -InputObject $item -Name 'name'
        $cores = Get-AksMember -InputObject $item -Name 'numberOfCores'
        $memory = Get-AksMember -InputObject $item -Name 'memoryInMB'
        if ($name -is [string] -and ($cores -is [int] -or $cores -is [long]) -and $cores -ge 1) { $sizes.Add([pscustomobject]@{ Name = $name; Cores = [int]$cores; Memory = $(if ($memory -is [int] -or $memory -is [long]) { [long]$memory } else { 0L }) }) }
    }
    $wanted = $Plan.Option.NodeVmSize
    if ($null -ne $wanted) {
        $found = @($sizes | Where-Object { Test-AksSameText -Left $_.Name -Right $wanted })
        if ($found.Count -eq 0) { return [pscustomobject]@{ Size = $null; Cores = 0; Problem = 'options.nodeVmSize is not a virtual machine size that the region lists, so its cores are unknown.' } }
        return [pscustomobject]@{ Size = $found[0].Name; Cores = $found[0].Cores; Problem = $null }
    }
    $fit = @($sizes | Where-Object { $_.Cores -ge $MinNodeCores -and $_.Memory -ge $MinNodeMemoryMb } | Sort-Object -Property @{ Expression = { $_.Cores } }, @{ Expression = { $_.Memory } }, @{ Expression = { $_.Name } })
    if ($fit.Count -eq 0) { return [pscustomobject]@{ Size = $null; Cores = 0; Problem = 'The region lists no virtual machine size with enough cores and memory for a node; name one in options.nodeVmSize.' } }
    [pscustomobject]@{ Size = $fit[0].Name; Cores = $fit[0].Cores; Problem = $null }
}

# The node subnet: the exact id of a subnet of Context.Twin.VnetId, in a network of the region of the twin, and not the private-endpoint subnet. The
# delegation is not tested. Returns $null for a subnet that qualifies, else the reason. With no option there is no discovery.
function Test-AksNodeSubnet {
    $subnet = $Options['nodeSubnetId']
    if ($null -eq $subnet) { return 'The twin has no compute subnet: name one in options.nodeSubnetId (the exact id of a subnet of the twin network that can hold the nodes).' }
    if ($subnet -isnot [string]) { return 'options.nodeSubnetId is not a text.' }
    $vnetId = [string](Get-AksPath -InputObject $Context -Path @('Twin', 'VnetId'))
    $prefix = '{0}/subnets/' -f $vnetId
    if (-not $subnet.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { return 'options.nodeSubnetId is not a subnet of the twin network (Context.Twin.VnetId).' }
    $name = $subnet.Substring($prefix.Length)
    if (-not [regex]::IsMatch($name, '\A[A-Za-z0-9._()-]{1,80}\z')) { return 'options.nodeSubnetId is not the exact id of a subnet of the twin network.' }
    if ($name.EndsWith($PrivateEndpointSubnetSuffix, [System.StringComparison]::OrdinalIgnoreCase)) { return 'options.nodeSubnetId is the private-endpoint subnet of the twin network, which does not hold nodes.' }
    $vnet = Read-AksResource -Path $vnetId -Service 'private-access'
    if ($null -ne $vnet.Failure) { return (Get-AksReadReason -What 'virtual network of the twin' -Failure $vnet.Failure) }
    if (-not $vnet.Exists -or $null -eq $vnet.Body) { return 'The virtual network of the twin does not exist.' }
    $twinRegion = ConvertTo-AksRegion -Value (Get-AksPath -InputObject $Context -Path @('Twin', 'Region'))
    $vnetRegion = ConvertTo-AksRegion -Value (Get-AksMember -InputObject $vnet.Body -Name 'location')
    if ($null -eq $twinRegion -or $twinRegion -cne $vnetRegion) { return 'The virtual network of the twin does not lie in the region of the twin, and the cluster is created in that region.' }
    $listed = $false
    foreach ($item in (Get-AksList -Value (Get-AksPath -InputObject $vnet.Body -Path @('properties', 'subnets')))) {
        if (Test-AksSameText -Left (Get-AksMember -InputObject $item -Name 'name') -Right $name) { $listed = $true }
    }
    if (-not $listed) { return 'options.nodeSubnetId is not a subnet of the twin network: the network does not list it.' }
    $null
}

# A vault that denies public access needs an approved private endpoint (the rule of the azure-backup-restore providers, with its words). The member publicNetworkAccess and the connection list
# are unverified for a Backup vault: a vault that does not say, or says Enabled, passes; Disabled needs an approved private endpoint (no-private-endpoint, private-endpoint-not-approved);
# any other word, or a value that is not a text, is vault-network-unreadable on both checks. The stage-module framework pre-flight reads Recovery Services vaults only, so the zone of a Backup vault is
# not resolved here: a vault that denies public access behind an approved endpoint is unavailable(private-dns) with the reason private-dns-not-evaluated. Returns both checks.
function Get-AksVaultNetworkCheck {
    param([Parameter(Mandatory)][pscustomobject]$Plan)

    $properties = Get-AksMember -InputObject $Plan.Vault -Name 'properties'
    $public = Get-AksMember -InputObject $properties -Name 'publicNetworkAccess'
    if ($null -eq $public) { return @((ConvertTo-AksCheck -Id 'private-endpoint'), (ConvertTo-AksCheck -Id 'private-dns')) }
    if ($public -isnot [string] -or ($public -cne 'Enabled' -and $public -cne 'Disabled')) {
        return @((ConvertTo-AksCheck -Id 'private-endpoint' -Reason 'vault-network-unreadable'), (ConvertTo-AksCheck -Id 'private-dns' -Reason 'vault-network-unreadable'))
    }
    if ($public -ceq 'Enabled') { return @((ConvertTo-AksCheck -Id 'private-endpoint'), (ConvertTo-AksCheck -Id 'private-dns')) }
    $connections = Get-AksList -Value (Get-AksMember -InputObject $properties -Name 'privateEndpointConnections')
    $approved = 0
    foreach ($connection in $connections) {
        if ((Get-AksPath -InputObject $connection -Path @('properties', 'privateLinkServiceConnectionState', 'status')) -ceq 'Approved') { $approved++ }
    }
    if ($approved -eq 0) {
        $reason = $(if ($connections.Count -gt 0) { 'private-endpoint-not-approved' } else { 'no-private-endpoint' })
        return @((ConvertTo-AksCheck -Id 'private-endpoint' -Reason $reason), (ConvertTo-AksCheck -Id 'private-dns'))
    }
    @((ConvertTo-AksCheck -Id 'private-endpoint'), (ConvertTo-AksCheck -Id 'private-dns' -Reason 'private-dns-not-evaluated'))
}

# Azure Files volumes restore only within the same subscription and region. The rule applies when the twin lies in another subscription or region than
# the source cluster; a region that cannot be read counts as another one.
function Test-AksAzureFileRuleApplicable {
    param([Parameter(Mandatory)][pscustomobject]$Plan)

    $sameSubscription = Test-AksSameText -Left $Plan.SourceCluster.Subscription -Right (Get-AksPath -InputObject $Context -Path @('Twin', 'SubscriptionId'))
    $twinRegion = ConvertTo-AksRegion -Value (Get-AksPath -InputObject $Context -Path @('Twin', 'Region'))
    $sourceRegion = ConvertTo-AksRegion -Value $Plan.SourceCluster.Location
    -not ($sameSubscription -and $null -ne $twinRegion -and $twinRegion -ceq $sourceRegion)
}

function Get-AksCsrCheck {
    param([Parameter(Mandatory)][pscustomobject]$Plan)

    if (-not $Plan.HasAzureFiles -or -not $Plan.Option.IncludeAzureFiles) { return (ConvertTo-AksCheck -Id 'csr-constraint') }
    if (-not (Test-AksAzureFileRuleApplicable -Plan $Plan)) { return (ConvertTo-AksCheck -Id 'csr-constraint') }
    ConvertTo-AksCheck -Id 'csr-constraint' -Reason $AzureFilesSentence
}

# ---- roles read, not given ----

# The id of a built-in role, read by name at run time (the authorization version): no role id is a literal. $null when the role is not listed.
function Get-AksRoleDefinitionId {
    param([Parameter(Mandatory)][string]$RoleName)

    $path = '/subscriptions/{0}/providers/Microsoft.Authorization/roleDefinitions' -f (Get-AksPath -InputObject $Context -Path @('Twin', 'SubscriptionId'))
    $read = Read-AksResource -Path $path -Service 'authorization' -UriParameter @{ '$filter' = ("roleName eq '{0}'" -f $RoleName) }
    if (-not $read.Exists) { return $null }
    foreach ($definition in (Get-AksList -Value (Get-AksMember -InputObject $read.Body -Name 'value'))) {
        if ((Get-AksPath -InputObject $definition -Path @('properties', 'roleName')) -ceq $RoleName) { return [string](Get-AksMember -InputObject $definition -Name 'id') }
    }
    $null
}

# Whether a principal holds a role at a scope or above it (a read of its role assignments, never a grant). $null when the assignments cannot be read.
function Test-AksRoleAssigned {
    param([Parameter(Mandatory)][string]$PrincipalId, [Parameter(Mandatory)][string]$Scope, [Parameter(Mandatory)][string]$RoleDefinitionId)

    $list = Get-AksPagedList -Path ('{0}/providers/Microsoft.Authorization/roleAssignments' -f $Scope) -Service 'authorization' -UriParameter @{ '$filter' = ("principalId eq '{0}'" -f $PrincipalId) }
    if ($null -ne $list.Failure) { return $null }
    $wanted = $RoleDefinitionId.Substring($RoleDefinitionId.LastIndexOf('/') + 1)
    foreach ($assignment in $list.Items) {
        $properties = Get-AksMember -InputObject $assignment -Name 'properties'
        $definition = [string](Get-AksMember -InputObject $properties -Name 'roleDefinitionId')
        $assignedScope = [string](Get-AksMember -InputObject $properties -Name 'scope')
        $ancestor = $assignedScope.Length -gt 0 -and ($Scope.Equals($assignedScope, [System.StringComparison]::OrdinalIgnoreCase) -or $Scope.StartsWith($assignedScope + '/', [System.StringComparison]::OrdinalIgnoreCase))
        if ((Test-AksSameText -Left (Get-AksMember -InputObject $properties -Name 'principalId') -Right $PrincipalId) -and $ancestor -and $definition.EndsWith('/' + $wanted, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    $false
}

# ---- the pre-flight ----

function Get-AksPrincipalId {
    param([AllowNull()][object]$Value)

    if ($Value -is [string] -and [regex]::IsMatch($Value, '\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z')) { return $Value }
    $null
}

# The role requirements of the operator for the core role check, from the call table: one requirement for each scope kind.
function Get-AksRoleRequirement {
    param([Parameter(Mandatory)][pscustomobject]$Plan)

    $twinGroupId = '/subscriptions/{0}/resourceGroups/{1}' -f (Get-AksPath -InputObject $Context -Path @('Twin', 'SubscriptionId')), (Get-AksPath -InputObject $Context -Path @('Twin', 'ResourceGroup'))
    @(
        @{ Scope = $Plan.VaultId; Action = [string[]]@($CallTable | Where-Object { $_.Scope -ceq 'vault' } | ForEach-Object { $_.Action }) }
        @{ Scope = $twinGroupId; Action = [string[]]@($CallTable | Where-Object { $_.Scope -ceq 'twin' } | ForEach-Object { $_.Action }) }
    )
}

# The checks of the call, in the order of the descriptor's prerequisites, and the plan. A call that cannot go on (the source, the options, the stagingResidue)
# answers its one customer-config check: nothing else can be judged without them.
function Get-AksPreflightState {
    $plan = Get-AksPlan
    if ($null -ne $plan.Failure) { return [pscustomobject]@{ Checks = @($plan.Failure); Plan = $null; VmSize = $null } }
    $twinGroup = [string](Get-AksPath -InputObject $Context -Path @('Twin', 'ResourceGroup'))
    $twinRegion = [string](Get-AksPath -InputObject $Context -Path @('Twin', 'Region'))
    $vmSize = Get-AksVmSize -Plan $plan

    $entries = @(
        $(if ($null -ne $plan.VaultLocation) { @{ Id = 'region'; SourceRegion = [string]$plan.VaultLocation } } else { @{ Id = 'region' } })
        @{ Id = 'target-group'; VaultId = $plan.VaultId; ResourceGroup = $twinGroup }
        @{ Id = 'target-vnet' }
        @{ Id = 'role'; Requirement = @(Get-AksRoleRequirement -Plan $plan) }
    )
    if ($null -eq $vmSize.Problem) { $entries += @{ Id = 'quota'; Vcpu = ($NodeCount * $vmSize.Cores); Region = $twinRegion } }
    $core = @{}
    foreach ($check in @((Test-RestorePreflight -Context $Context -Checks $entries).checks)) { $core[[string]$check.id] = $check }

    $region = $core['region']
    if ($region.state -ceq 'pass' -and -not [string]::IsNullOrEmpty([string]$plan.SourceCluster.Location) -and (ConvertTo-AksRegion -Value $plan.SourceCluster.Location) -cne (ConvertTo-AksRegion -Value $plan.VaultLocation)) {
        $region = ConvertTo-AksCheck -Id 'region' -Reason 'region-mismatch'
    }
    $vnet = $core['target-vnet']
    if ($vnet.state -ceq 'pass') { $vnet = ConvertTo-AksCheck -Id 'target-vnet' -Reason (Test-AksNodeSubnet) }
    $quota = $(if ($null -eq $vmSize.Problem) { $core['quota'] } else { ConvertTo-AksCheck -Id 'quota' -Reason $vmSize.Problem })
    $network = @(Get-AksVaultNetworkCheck -Plan $plan)
    $role = Get-AksRoleCheck -Plan $plan -Core $core['role']

    [pscustomobject]@{
        Checks = @(
            (ConvertTo-AksCheck -Id 'customer-config')
            $plan.Retention
            $region
            $core['target-group']
            $vnet
            $quota
            $network[0]
            $network[1]
            (Get-AksCsrCheck -Plan $plan)
            $role
        )
        Plan   = $plan
        VmSize = $vmSize
    }
}

# The operator's own rights (the core check) and what the roles of the restore need from the vault: its system-assigned identity and, for a vault-tier point, the
# Contributor role of that identity on the staging group, which is verified and never requested.
function Get-AksRoleCheck {
    param([Parameter(Mandatory)][pscustomobject]$Plan, [Parameter(Mandatory)][pscustomobject]$Core)

    if ($Core.state -cne 'pass') { return $Core }
    $principal = Get-AksPrincipalId -Value (Get-AksPath -InputObject $Plan.Vault -Path @('identity', 'principalId'))
    if ($null -eq $principal) { return (ConvertTo-AksCheck -Id 'role' -Reason 'The Backup vault has no system-assigned identity (identity.principalId), so the roles of the restore cannot be given to it.') }
    if ($null -ne $Plan.Selected -and $Plan.Selected.Tier -ceq 'vault') {
        $held = Test-AksVerifiedRole -Row (@($VerifiedRoleTable | Where-Object { $_.Principal -ceq 'vault' })[0]) -PrincipalId $principal -Scope (Get-AksTwinGroupId)
        if ($held -ne $true) { return (ConvertTo-AksCheck -Id 'role' -Reason 'The identity of the Backup vault does not hold Contributor on the staging resource group (the twin group): granted by the operator and verified; Forge never grants it.') }
    }
    $Core
}

# A role that the helper refuses (a row of the verified table): one read of the role by name and one read of the assignments of the principal. $true, $false, or $null when
# it cannot be read. Nothing is assigned.
function Test-AksVerifiedRole {
    param([Parameter(Mandatory)][pscustomobject]$Row, [Parameter(Mandatory)][string]$PrincipalId, [Parameter(Mandatory)][string]$Scope)

    $roleId = Get-AksRoleDefinitionId -RoleName $Row.Role
    if ($null -eq $roleId) { return $null }
    Test-AksRoleAssigned -PrincipalId $PrincipalId -Scope $Scope -RoleDefinitionId $roleId
}

# ---- names, tags and bodies ----

function Get-AksTwinGroupId {
    '/subscriptions/{0}/resourceGroups/{1}' -f (Get-AksPath -InputObject $Context -Path @('Twin', 'SubscriptionId')), (Get-AksPath -InputObject $Context -Path @('Twin', 'ResourceGroup'))
}

# The id of what the run creates in the twin group. The name comes from New-DataRestoreName, so the id is known before the create call and its ref can be recorded first.
function Get-AksResourceId {
    param([Parameter(Mandatory)][ValidateSet('aks-cluster', 'aks-staging-storage', 'aks-extension-storage')][string]$Kind)

    $name = New-DataRestoreName -Kind $Kind -RunId ([string]$Context.RunId)
    $type = $(if ($Kind -ceq 'aks-cluster') { 'Microsoft.ContainerService/managedClusters' } else { 'Microsoft.Storage/storageAccounts' })
    '{0}/providers/{1}/{2}' -f (Get-AksTwinGroupId), $type, $name
}

function Get-AksTag {
    param([string]$Role)

    $ttl = [int](Get-AksPath -InputObject $Context -Path @('Extension', 'TtlMinutes'))
    if ($PSBoundParameters.ContainsKey('Role')) { return (Get-ForgeRunTag -RunId ([string]$Context.RunId) -TtlMinutes $ttl -Role $Role) }
    Get-ForgeRunTag -RunId ([string]$Context.RunId) -TtlMinutes $ttl
}

function Get-AksStorageBody {
    param([Parameter(Mandatory)][string]$Region, [Parameter(Mandatory)][System.Collections.IDictionary]$Tag, [Parameter(Mandatory)][string]$PublicNetworkAccess)

    [ordered]@{
        location   = $Region
        tags       = $Tag
        sku        = [ordered]@{ name = $StorageSku }
        kind       = $StorageKind
        properties = [ordered]@{
            allowBlobPublicAccess        = $false
            allowSharedKeyAccess         = $false
            minimumTlsVersion            = 'TLS1_2'
            supportsHttpsTrafficOnly     = $true
            defaultToOAuthAuthentication = $true
            publicNetworkAccess          = $PublicNetworkAccess
        }
    }
}

# The new cluster: private, local accounts off, Microsoft Entra with Azure RBAC, one node pool of NodeCount nodes in the node subnet, the identity of options.clusterIdentityId
# (user-assigned) or a system-assigned one. Every member is unverified: no cluster body is in the repository.
function Get-AksClusterBody {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Region,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Tag,
        [Parameter(Mandatory)][string]$VmSize,
        [Parameter(Mandatory)][string]$SubnetId,
        [Parameter(Mandatory)][string]$KubernetesVersion,
        [AllowNull()][string]$IdentityId
    )

    $identity = [ordered]@{ type = 'SystemAssigned' }
    if (-not [string]::IsNullOrEmpty($IdentityId)) {
        $assigned = [ordered]@{}
        $assigned[$IdentityId] = [ordered]@{}
        $identity = [ordered]@{ type = 'UserAssigned'; userAssignedIdentities = $assigned }
    }
    [ordered]@{
        location   = $Region
        tags       = $Tag
        identity   = $identity
        properties = [ordered]@{
            kubernetesVersion      = $KubernetesVersion
            dnsPrefix              = $Name
            disableLocalAccounts   = $true
            aadProfile             = [ordered]@{ managed = $true; enableAzureRBAC = $true }
            apiServerAccessProfile = [ordered]@{ enablePrivateCluster = $true }
            networkProfile         = [ordered]@{ networkPlugin = 'azure' }
            agentPoolProfiles      = @([ordered]@{ name = $NodePoolName; mode = 'System'; count = $NodeCount; vmSize = $VmSize; osType = 'Linux'; type = 'VirtualMachineScaleSets'; vnetSubnetID = $SubnetId })
        }
    }
}

# The Backup Extension (the synthetic fixture body plus the settings that name its storage account: unverified, from the az k8s-extension reference).
function Get-AksExtensionBody {
    param([Parameter(Mandatory)][string]$AccountName)

    [ordered]@{
        properties = [ordered]@{
            extensionType           = $ExtensionType
            autoUpgradeMinorVersion = $true
            releaseTrain            = 'stable'
            scope                   = [ordered]@{ cluster = [ordered]@{ releaseNamespace = $ExtensionReleaseNamespace } }
            configurationSettings   = [ordered]@{
                blobContainer                = $ContainerName
                storageAccount               = $AccountName
                storageAccountResourceGroup  = [string](Get-AksPath -InputObject $Context -Path @('Twin', 'ResourceGroup'))
                storageAccountSubscriptionId = [string](Get-AksPath -InputObject $Context -Path @('Twin', 'SubscriptionId'))
            }
        }
    }
}

function Get-AksBindingBody {
    param([Parameter(Mandatory)][string]$VaultId)

    [ordered]@{ properties = [ordered]@{ sourceResourceId = $VaultId; roles = @($BindingRole) } }
}

# The restore request, from both sources: the thin body of the synthetic fixture (the request type, the point, the store) and what Microsoft Learn lists for the operation (the item-level
# target with the Kubernetes criteria; the vault tier adds the staging group and account). The target is the NEW cluster. No member names a network. The member that
# excludes the Azure Files volumes is unverified: no page or file names one.
function Get-AksRestoreBody {
    param([Parameter(Mandatory)][pscustomobject]$Plan, [Parameter(Mandatory)][string]$ClusterId, [AllowNull()][string]$StagingId)

    $region = [string](Get-AksPath -InputObject $Context -Path @('Twin', 'Region'))
    $vaultTier = $Plan.Selected.Tier -ceq 'vault'
    $criteria = [ordered]@{
        objectType                   = $(if ($vaultTier) { 'KubernetesClusterVaultTierRestoreCriteria' } else { 'KubernetesClusterRestoreCriteria' })
        includeClusterScopeResources = $true
        persistentVolumeRestoreMode  = 'RestoreWithVolumeData'
        conflictPolicy               = 'Skip'
    }
    if ($vaultTier) {
        $criteria['stagingResourceGroupId'] = Get-AksTwinGroupId
        $criteria['stagingStorageAccountId'] = $StagingId
    }
    if ($Plan.HasAzureFiles -and -not $Plan.Option.IncludeAzureFiles) { $criteria['excludedVolumeTypes'] = @($AzureFilesVolumeType) }
    [ordered]@{
        objectType          = 'AzureBackupRecoveryPointBasedRestoreRequest'
        recoveryPointId     = $Plan.Selected.Name
        sourceDataStoreType = $Plan.Selected.TierNative
        restoreTargetInfo   = [ordered]@{
            objectType      = 'ItemLevelRestoreTargetInfo'
            recoveryOption  = 'FailIfExists'
            restoreLocation = $region
            datasourceInfo  = [ordered]@{
                objectType       = 'Datasource'
                resourceID       = $ClusterId
                resourceLocation = $region
                resourceName     = $ClusterId.Substring($ClusterId.LastIndexOf('/') + 1)
                resourceType     = $ClusterType
                datasourceType   = $ClusterType
            }
            restoreCriteria = @($criteria)
        }
    }
}

# The version of the cluster: the highest patch of the minor version that the region flags as the default (one read of the region's versions at the cluster version).
function Get-AksKubernetesVersion {
    $region = ConvertTo-AksRegion -Value (Get-AksPath -InputObject $Context -Path @('Twin', 'Region'))
    $path = '/subscriptions/{0}/providers/Microsoft.ContainerService/locations/{1}/kubernetesVersions' -f (Get-AksPath -InputObject $Context -Path @('Twin', 'SubscriptionId')), $region
    $read = Read-AksResource -Path $path -Service 'aks-cluster'
    if (-not $read.Exists -or $null -eq $read.Body) { return [pscustomobject]@{ Version = $null; Problem = 'The Kubernetes versions of the region could not be read, so the cluster has no version to start with.' } }
    foreach ($entry in (Get-AksList -Value (Get-AksMember -InputObject $read.Body -Name 'values'))) {
        if ((Get-AksMember -InputObject $entry -Name 'isDefault') -ne $true) { continue }
        $best = $null
        $patches = Get-AksMember -InputObject $entry -Name 'patchVersions'
        if ($null -ne $patches) {
            foreach ($property in $patches.PSObject.Properties) {
                $parsed = $null
                if ([version]::TryParse($property.Name, [ref]$parsed) -and ($null -eq $best -or $parsed -gt $best)) { $best = $parsed }
            }
        }
        if ($null -ne $best) { return [pscustomobject]@{ Version = $best.ToString(); Problem = $null } }
    }
    [pscustomobject]@{ Version = $null; Problem = 'The region flags no default Kubernetes version with a patch version.' }
}

# ---- failures, the deadline, refs ----

function Get-AksFailure {
    param([Parameter(Mandatory)][string]$Reason, [Parameter(Mandatory)][string]$Detail)

    $text = $Detail
    if ($text.Length -gt $DetailLimit) { $text = $text.Substring(0, $DetailLimit) }
    [pscustomobject]@{ reason = $Reason; detail = $text }
}

# The failure that an error of a call means (nothing is thrown): a deadline is unavailable(timeout), a refused call of the service is unavailable(engine-error) with
# its status and service code, and any other error is unavailable(engine-error) with the type of the exception and never its message. Nothing here reads the message or the body
# of an answer.
function ConvertTo-AksFailure {
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $errorId = $ErrorRecord.FullyQualifiedErrorId
    if ($errorId -ceq 'ScanDeadlineExceeded') { return (Get-AksFailure -Reason 'timeout' -Detail 'The deadline passed before the call completed.') }
    if ($errorId -ceq 'ScanAzRestFailed') { return (Get-AksFailure -Reason 'engine-error' -Detail ('A call of the service failed: {0}.' -f (Get-AksReadFailureText -ErrorRecord $ErrorRecord))) }
    if ($errorId -ceq 'RestoreRoleRevokeError') { return (Get-AksFailure -Reason 'engine-error' -Detail 'A role assignment of the run could not be revoked; its ref stays in the cleanup refs.') }
    $type = [string]$ErrorRecord.Exception.GetType().Name
    $shownType = $(if ([regex]::IsMatch($type, '\A[A-Za-z0-9_]{1,64}\z')) { $type } else { 'unknown' })
    $idText = ([string]$errorId -split ',')[0]
    $shownId = $(if ([regex]::IsMatch($idText, '\A[A-Za-z0-9_.-]{1,64}\z')) { $idText } else { 'none' })
    Get-AksFailure -Reason 'engine-error' -Detail ('The provider stopped on an unexpected error (id {0}, type {1}); its message is not copied.' -f $shownId, $shownType)
}

# The earlier of Context.DeadlineUtc (read each time: a step can move it) and the start of the call plus options.timeoutMinutes. It bounds the waits of this provider.
function Get-AksDeadline {
    $contextDeadline = ConvertTo-AksInstant -Value (Get-AksMember -InputObject $Context -Name 'DeadlineUtc')
    if ($null -ne $contextDeadline -and $contextDeadline -lt $script:OwnDeadline) { return $contextDeadline }
    $script:OwnDeadline
}

# Records the ref of a resource that the run is about to create, unless it is already recorded (a resumed call reads the refs first).
function Add-AksRef {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It records a ref in the context and changes nothing in Azure.')]
    param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$ResourceId, [switch]$Adopted)

    $recorded = $null
    foreach ($existing in @($Context.Restore.CleanupRefs)) {
        if ((Get-AksMember -InputObject $existing -Name 'kind') -ceq $Kind -and (Test-AksSameText -Left (Get-AksMember -InputObject $existing -Name 'resourceId') -Right $ResourceId)) { $recorded = $existing; break }
    }
    if ($null -eq $recorded) {
        $null = Add-RestoreCleanupRef -Context $Context -Kind $Kind -ResourceId $ResourceId
        $recorded = @($Context.Restore.CleanupRefs | Where-Object { (Get-AksMember -InputObject $_ -Name 'kind') -ceq $Kind -and (Test-AksSameText -Left (Get-AksMember -InputObject $_ -Name 'resourceId') -Right $ResourceId) })[0]
    }
    $hasAdopted = $null -ne (Get-AksMember -InputObject $recorded -Name 'adopted')
    if ($Adopted -or $hasAdopted) { [void](Set-RestoreCleanupProof -Context $Context -Kind $Kind -ResourceId $ResourceId -Proof @{ adopted = [bool]$Adopted }) }
    $recorded
}

# ---- the writes ----

# One PUT, always after Assert-DataRestoreWriteTarget: the twin group, and nothing else.
function Invoke-AksPut {
    param([Parameter(Mandatory)][string]$ResourceId, [Parameter(Mandatory)][string]$Service, [Parameter(Mandatory)][object]$Body)

    Assert-DataRestoreWriteTarget -Context $Context -ResourceId $ResourceId
    [void](Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $ResourceId, (Get-DataRestoreApiVersion -Service $Service)) -Method PUT -Body $Body)
}

# Waits until a resource that was written is Succeeded: { Failure, Resource }. A provisioning state of Failed or Canceled, a failed read and a deadline are failures.
function Wait-AksResource {
    param([Parameter(Mandatory)][string]$ResourceId, [Parameter(Mandatory)][string]$Service)

    $answer = Wait-DataRestoreResource -ResourceId $ResourceId -ApiVersion (Get-DataRestoreApiVersion -Service $Service) -ReadyWhen { param($Read) (Get-AksPath -InputObject $Read -Path @('properties', 'provisioningState')) -ceq 'Succeeded' } -DeadlineUtc (Get-AksDeadline) -PollSeconds $script:PollSeconds
    if ($answer.state -ceq 'ready') { return [pscustomobject]@{ Failure = $null; Resource = $answer.resource } }
    if ($answer.state -ceq 'timeout') { return [pscustomobject]@{ Failure = (Get-AksFailure -Reason 'timeout' -Detail 'The deadline passed before the resource was ready.'); Resource = $null } }
    [pscustomobject]@{ Failure = (Get-AksFailure -Reason 'engine-error' -Detail ([string]$answer.error)); Resource = $null }
}

# A resource of the run that a ref names (an account or the cluster): the resource that this run made is adopted; one that is not proven this run's is never touched; one that
# does not exist has its ref recorded BEFORE its create call. { Failure, Resource, Adopted }: Adopted is true when the resource was there before this call.
function Invoke-AksEnsure {
    param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$ResourceId, [Parameter(Mandatory)][string]$Service, [Parameter(Mandatory)][object]$Body)

    $existing = Read-AksResource -Path $ResourceId -Service $Service
    if ($null -ne $existing.Failure) { return [pscustomobject]@{ Failure = (Get-AksFailure -Reason $(if ($existing.Failure -ceq 'timeout') { 'timeout' } else { 'engine-error' }) -Detail ('A resource of this run could not be read ({0}).' -f $existing.Failure)); Resource = $null } }
    if ($existing.Exists) {
        $proof = Test-DataRestoreRunProvenance -Ref ([pscustomobject]@{ kind = $Kind; resourceId = $ResourceId; createdByRunId = [string]$Context.RunId }) -Context $Context
        if (-not $proof.exists -or -not $proof.proven) { return [pscustomobject]@{ Failure = (Get-AksFailure -Reason 'engine-error' -Detail 'A resource of the name of this run exists and is not proven to have been created by this run, so it is not adopted and not removed.'); Resource = $null } }
        [void]$script:AksAdoptedResourceId.Add($ResourceId)
        [void](Add-AksRef -Kind $Kind -ResourceId $ResourceId -Adopted)
    }
    else {
        [void](Add-AksRef -Kind $Kind -ResourceId $ResourceId)
        [void]$script:AksAdoptedResourceId.Remove($ResourceId)
        Invoke-AksPut -ResourceId $ResourceId -Service $Service -Body $Body
    }
    $waited = Wait-AksResource -ResourceId $ResourceId -Service $Service
    [pscustomobject]@{ Failure = $waited.Failure; Resource = $waited.Resource; Adopted = [bool]$existing.Exists }
}

# ---- identities and roles ----

# The principal of the new cluster: identity.principalId of a system-assigned identity, or the principalId that the cluster reports for the user-assigned identity of
# options.clusterIdentityId (unverified: both members).
function Get-AksClusterPrincipal {
    param([AllowNull()][object]$Cluster, [AllowNull()][string]$IdentityId)

    if ([string]::IsNullOrEmpty($IdentityId)) { return (Get-AksPrincipalId -Value (Get-AksPath -InputObject $Cluster -Path @('identity', 'principalId'))) }
    $assigned = Get-AksPath -InputObject $Cluster -Path @('identity', 'userAssignedIdentities')
    if ($null -eq $assigned) { return $null }
    foreach ($property in $assigned.PSObject.Properties) {
        if (Test-AksSameText -Left $property.Name -Right $IdentityId) { return (Get-AksPrincipalId -Value (Get-AksMember -InputObject $property.Value -Name 'principalId')) }
    }
    $null
}

# The identity of the Backup Extension: properties.aksAssignedIdentity.principalId, else identity.principalId (unverified: which member the service answers with).
function Get-AksExtensionPrincipal {
    param([AllowNull()][object]$Extension)

    $principal = Get-AksPrincipalId -Value (Get-AksPath -InputObject $Extension -Path @('properties', 'aksAssignedIdentity', 'principalId'))
    if ($null -ne $principal) { return $principal }
    Get-AksPrincipalId -Value (Get-AksPath -InputObject $Extension -Path @('identity', 'principalId'))
}

# The roles that the helper gives for this tier, each with its principal, its scope and its role id (read by name). A role or a principal that cannot be had is a failure.
function Get-AksGrantList {
    param([Parameter(Mandatory)][pscustomobject]$Plan, [Parameter(Mandatory)][hashtable]$Principal, [Parameter(Mandatory)][hashtable]$Scope)

    $tier = $(if ($Plan.Selected.Tier -ceq 'vault') { 'vault' } else { 'operational' })
    $roleIds = @{}
    $grants = [System.Collections.Generic.List[object]]::new()
    foreach ($row in $RoleTable) {
        if ($row.Tier -cne 'both' -and $row.Tier -cne $tier) { continue }
        if (-not $roleIds.ContainsKey($row.Role)) { $roleIds[$row.Role] = Get-AksRoleDefinitionId -RoleName $row.Role }
        if ($null -eq $roleIds[$row.Role]) { return [pscustomobject]@{ Failure = (Get-AksFailure -Reason 'role' -Detail ('The role {0} is not listed by name, so it cannot be given.' -f $row.Role)); Grants = @() } }
        if ($null -eq $Principal[$row.Principal]) { return [pscustomobject]@{ Failure = (Get-AksFailure -Reason 'role' -Detail ('The identity of the {0} could not be read, so the role {1} cannot be given to it.' -f $row.Principal, $row.Role)); Grants = @() } }
        $grants.Add([pscustomobject]@{ Role = $row.Role; RoleId = $roleIds[$row.Role]; PrincipalId = $Principal[$row.Principal]; Scope = $Scope[$row.Scope] })
    }
    [pscustomobject]@{ Failure = $null; Grants = $grants.ToArray() }
}

# The grants, nested: one helper call and one scope for each, the innermost script block runs the restore, and each assignment is revoked by the helper itself in its finally.
# The helper is only reached from here, and the caller has asked ShouldProcess before. The probe lists the assignments of the principal: the assignment has to be visible.
function Invoke-AksGrantChain {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$GrantList, [Parameter(Mandatory)][int]$Index, [Parameter(Mandatory)][scriptblock]$Inner)

    if ($Index -ge $GrantList.Count) { return (& $Inner) }
    $step = $GrantList[$Index]
    $answer = Invoke-WithRestoreRole -PrincipalId $step.PrincipalId -Scope $step.Scope -RoleDefinition @{ Id = $step.RoleId } -Probe { Test-AksRoleAssigned -PrincipalId $step.PrincipalId -Scope $step.Scope -RoleDefinitionId $step.RoleId } -PropagationBudgetSeconds $RolePropagationBudgetSeconds -PollIntervalSeconds $RolePollSeconds -DeadlineUtc (Get-AksDeadline) -Context $Context -ScriptBlock { Invoke-AksGrantChain -GrantList $GrantList -Index ($Index + 1) -Inner $Inner }
    if ($answer.State -cne 'completed') {
        $reason = $(if ([string]$answer.Reason -ceq 'timeout') { 'timeout' } else { 'role' })
        return [pscustomobject]@{ Failure = (Get-AksFailure -Reason $reason -Detail ('The role {0} did not become usable for its identity ({1}).' -f $step.Role, [string]$answer.Detail)) }
    }
    $answer.Value
}

# ---- the restore lease: one record of the restore request, so that a second call for one run does not send it again ----

# Writes the lease of this restore through the module of the azure-backup-restore providers: the state, the instant of the request, the vault and, when it is known, the NAME of the job (a job id that
# is a path is not a job name, and the module refuses it). The lease is a file of the artifacts folder of the run; a context that has none writes nothing, and the call runs as it did before.
function Save-AksLease {
    param([Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)][string]$VaultId, [Parameter(Mandatory)][string]$State, [Parameter(Mandatory)][datetime]$RequestedAt, [string]$JobName)

    $argument = @{ Context = $Context; Provider = $ProviderId; Key = $Key; State = $State; RequestedAt = $RequestedAt; VaultId = $VaultId }
    if (-not [string]::IsNullOrEmpty($JobName)) { $argument['JobId'] = $JobName }
    [void](Set-RestoreLease @argument)
}

# What the lease says that a call does: first (no lease, an abandoned one, one of another vault, or a completed one whose cluster this call did not find: the request is sent), unknown (requested,
# or a lease that names no job: a request of this run was sent and its job is not known, so the job is looked for and none is sent) or resume (accepted, or completed with the cluster of the run
# still there: the job is known, and the call goes on from it with no request and no role). Returns {Mode, Lease}.
function Get-AksLeaseDecision {
    param([Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)][string]$VaultId, [Parameter(Mandatory)][bool]$ClusterAdopted)

    $first = [pscustomobject]@{ Mode = 'first'; Lease = $null }
    $lease = Get-RestoreLease -Context $Context -Provider $ProviderId -Key $Key
    if ($null -eq $lease -or $lease.State -ceq 'abandoned') { return $first }
    if ($null -ne $lease.VaultId -and -not (Test-AksSameText -Left $lease.VaultId -Right $VaultId)) { return $first }
    if ($lease.State -ceq 'requested' -or $null -eq $lease.JobId) { return [pscustomobject]@{ Mode = 'unknown'; Lease = $lease } }
    if ($lease.State -ceq 'completed' -and -not $ClusterAdopted) { return $first }
    [pscustomobject]@{ Mode = 'resume'; Lease = $lease }
}

# Whether the cleanup of a call left nothing that the call recorded: no removal failed, and every ref that was skipped was not there.
function Test-AksNothingLeft {
    param([AllowNull()][object]$Cleanup)

    if ($null -eq $Cleanup) { return $true }
    if (@((Get-AksMember -InputObject $Cleanup -Name 'failed') | Where-Object { $null -ne $_ }).Count -gt 0) { return $false }
    foreach ($entry in @((Get-AksMember -InputObject $Cleanup -Name 'skipped') | Where-Object { $null -ne $_ })) {
        if ([string](Get-AksMember -InputObject $entry -Name 'reason') -cnotmatch '\Anot.found\z') { return $false }
    }
    $true
}

# ---- the restore and its job ----

# The one write that leaves the twin: the trigger goes to <the instance of options.sourceResourceId>/restore and to nothing else (Assert-DataRestoreWriteTarget refuses the group
# of the vault by design, so this check stands in for it).
function Assert-AksRestoreTarget {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][pscustomobject]$Plan)

    $expected = '{0}/restore' -f $Plan.Option.SourceId
    if (-not (Test-AksSameText -Left $Path -Right $expected) -or -not (Test-AksResourceType -ResourceId $Plan.Option.SourceId -Type $InstanceType)) {
        throw [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('The restore trigger is not addressed to the restore of the instance that options.sourceResourceId names.'), 'AksRestoreTargetRefused', [System.Management.Automation.ErrorCategory]::InvalidArgument, $null)
    }
}

# The job of this restore: the restore jobs of the vault that started at or after the request. Exactly one is the job (the trigger answer carries no id that this wrapper
# can read). The list is read again a bounded number of times, because a job can appear after the answer.
function Find-AksRestoreJob {
    param([Parameter(Mandatory)][pscustomobject]$Plan, [Parameter(Mandatory)][datetime]$RequestedAt)

    for ($attempt = 1; $attempt -le $JobListAttempts; $attempt++) {
        $list = Get-AksPagedList -Path ('{0}/backupJobs' -f $Plan.VaultId) -Service 'aks-backup-restore'
        if ($null -ne $list.Failure) { return [pscustomobject]@{ JobId = $null; Failure = (Get-AksFailure -Reason $(if ($list.Failure -ceq 'timeout') { 'timeout' } else { 'engine-error' }) -Detail ('The backup jobs of the vault could not be read completely ({0}).' -f $list.Failure)) } }
        $candidates = [System.Collections.Generic.List[object]]::new()
        foreach ($job in $list.Items) {
            $start = ConvertTo-AksInstant -Value (Get-AksPath -InputObject $job -Path @('properties', 'startTime'))
            if ((Get-AksPath -InputObject $job -Path @('properties', 'operationCategory')) -ceq 'Restore' -and $null -ne $start -and $start -ge $RequestedAt) { $candidates.Add($job) }
        }
        if ($candidates.Count -gt 1) { return [pscustomobject]@{ JobId = $null; Failure = (Get-AksFailure -Reason 'engine-error' -Detail 'More than one restore job of the vault started after the request, so the job of this restore is not known.') } }
        if ($candidates.Count -eq 1) {
            $id = Get-AksMember -InputObject $candidates[0] -Name 'id'
            if ($id -is [string] -and $id.StartsWith(($Plan.VaultId + '/backupJobs/'), [System.StringComparison]::OrdinalIgnoreCase)) { return [pscustomobject]@{ JobId = $id; Failure = $null } }
            return [pscustomobject]@{ JobId = $null; Failure = (Get-AksFailure -Reason 'engine-error' -Detail 'The restore job that was found is not a job of the vault.') }
        }
        if ($attempt -lt $JobListAttempts) { Start-Sleep -Milliseconds ([int]($script:PollSeconds * 1000)) }
    }
    [pscustomobject]@{ JobId = $null; Failure = (Get-AksFailure -Reason 'engine-error' -Detail 'No restore job of the vault started after the request.') }
}

# The trigger, then the job to its end: { Failure, RequestedAt, JobStartedAt, JobCompletedAt, Warnings, LeaseOwned, JobOver }. requestedAt is one reading of the UTC clock immediately before the POST, or
# the instant that the lease holds when an earlier call of this run sent the request. The decision of the lease says what the call does: first sends the request (the lease is requested just
# before it), unknown looks for the job of the request that an earlier call sent, and resume goes on from the job that the lease names; the last two send nothing.
function Invoke-AksRestoreAndWait {
    param([Parameter(Mandatory)][pscustomobject]$Plan, [Parameter(Mandatory)][string]$ClusterId, [AllowNull()][string]$StagingId, [Parameter(Mandatory)][pscustomobject]$Decision)

    $path = '{0}/restore' -f $Plan.Option.SourceId
    Assert-AksRestoreTarget -Path $path -Plan $Plan
    $outcome = [ordered]@{ Failure = $null; RequestedAt = $null; JobStartedAt = $null; JobCompletedAt = $null; Warnings = $false; LeaseOwned = $false; JobOver = $false; LeaseFailure = $null }
    if ($Decision.Mode -ceq 'first') {
        $body = Get-AksRestoreBody -Plan $Plan -ClusterId $ClusterId -StagingId $StagingId
        $outcome.RequestedAt = [datetime]::UtcNow
        # The lease is written just before the request, so that a call that is repeated for this run finds it; a lease that cannot be written stops the call here, with nothing sent. A refusal that proves
        # the service did not take the request frees the lease for a new one; any other failure leaves it requested, and the next call looks for the job.
        Save-AksLease -Key $ClusterId -VaultId $Plan.VaultId -State 'requested' -RequestedAt $outcome.RequestedAt
        $outcome.LeaseOwned = $true
        try { [void](Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $path, (Get-DataRestoreApiVersion -Service 'aks-backup-restore')) -Method POST -Body $body) }
        catch {
            $refusal = $_
            if (Test-RestoreRequestRefused -ErrorRecord $refusal) {
                $outcome.LeaseOwned = $false
                try { Save-AksLease -Key $ClusterId -VaultId $Plan.VaultId -State 'abandoned' -RequestedAt $outcome.RequestedAt }
                catch { $outcome.LeaseFailure = $_.Exception.GetType().Name }
            }
            throw $refusal
        }
    }
    else { $outcome.RequestedAt = $Decision.Lease.RequestedAt }
    $jobId = $null
    if ($Decision.Mode -ceq 'resume') { $jobId = '{0}/backupJobs/{1}' -f $Plan.VaultId, $Decision.Lease.JobId }
    else {
        $found = Find-AksRestoreJob -Plan $Plan -RequestedAt $outcome.RequestedAt
        if ($null -ne $found.Failure) {
            $outcome.Failure = $found.Failure
            return [pscustomobject]$outcome
        }
        $jobId = $found.JobId
        try { Save-AksLease -Key $ClusterId -VaultId $Plan.VaultId -State 'accepted' -RequestedAt $outcome.RequestedAt -JobName $jobId.Substring($jobId.LastIndexOf('/') + 1) }
        catch { $outcome.LeaseFailure = $_.Exception.GetType().Name }
    }
    $wait = Wait-DataRestoreResource -ResourceId $jobId -ApiVersion (Get-DataRestoreApiVersion -Service 'aks-backup-restore') -ReadyWhen { param($Read) $FinalJobStatus -ccontains (Get-AksPath -InputObject $Read -Path @('properties', 'status')) } -DeadlineUtc (Get-AksDeadline) -PollSeconds $script:PollSeconds
    if ($wait.state -ceq 'timeout') { $outcome.Failure = Get-AksFailure -Reason 'timeout' -Detail 'The deadline passed before the restore job ended; the job is not cancelled.' }
    elseif ($wait.state -cne 'ready') { $outcome.Failure = Get-AksFailure -Reason 'engine-error' -Detail ([string]$wait.error) }
    else {
        $status = [string](Get-AksPath -InputObject $wait.resource -Path @('properties', 'status'))
        $outcome.JobStartedAt = ConvertTo-AksInstant -Value (Get-AksPath -InputObject $wait.resource -Path @('properties', 'startTime'))
        $outcome.JobCompletedAt = ConvertTo-AksInstant -Value (Get-AksPath -InputObject $wait.resource -Path @('properties', 'endTime'))
        $outcome.Warnings = $status -ceq 'CompletedWithWarnings'
        $outcome.JobOver = $true
        if ($status -cne 'Completed' -and $status -cne 'CompletedWithWarnings') {
            $shown = $(if ([regex]::IsMatch($status, '\A[A-Za-z]{1,40}\z')) { $status } else { 'unknown' })
            $outcome.Failure = Get-AksFailure -Reason 'engine-error' -Detail ('The restore job ended with the status {0}.' -f $shown)
        }
        else {
            try { Save-AksLease -Key $ClusterId -VaultId $Plan.VaultId -State 'completed' -RequestedAt $outcome.RequestedAt -JobName $jobId.Substring($jobId.LastIndexOf('/') + 1) }
            catch { $outcome.LeaseFailure = $_.Exception.GetType().Name }
        }
    }
    [pscustomobject]$outcome
}

# ---- the call ----

# Reads the cluster again and judges its privacy by the rule of its kind (a public API server is never accepted). A failure when it is not private.
function Test-AksClusterPrivate {
    param([Parameter(Mandatory)][string]$ClusterId)

    $read = Read-AksResource -Path $ClusterId -Service 'aks-cluster'
    if ($null -ne $read.Failure) { return [pscustomobject]@{ Failure = (Get-AksFailure -Reason $(if ($read.Failure -ceq 'timeout') { 'timeout' } else { 'engine-error' }) -Detail ('The cluster could not be read to check its privacy ({0}).' -f $read.Failure)); Cluster = $null } }
    if (-not $read.Exists) { return [pscustomobject]@{ Failure = (Get-AksFailure -Reason 'engine-error' -Detail 'The cluster does not exist when its privacy is checked.'); Cluster = $null } }
    $verdict = Test-RestoredResourcePrivate -Resource $read.Body -Kind 'aks-cluster' -Context $Context
    if (-not $verdict.private) { return [pscustomobject]@{ Failure = (Get-AksFailure -Reason 'private-endpoint' -Detail ('The cluster is not private ({0}), so the restore is not accepted.' -f $verdict.reason)); Cluster = $read.Body } }
    [pscustomobject]@{ Failure = $null; Cluster = $read.Body }
}

# The creations, the verification of the Contributor roles, the roles, the restore and the privacy check, in the order of the plan. Returns $null when the restore completed,
# else the failure; the timings are filled in as they become known. An error of a call is thrown to the caller, which maps it.
function Invoke-AksCreateAndRestore {
    param([Parameter(Mandatory)][pscustomobject]$State, [Parameter(Mandatory)][hashtable]$Timing)

    $plan = $State.Plan
    $option = $plan.Option
    $region = [string](Get-AksPath -InputObject $Context -Path @('Twin', 'Region'))
    $vaultTier = $plan.Selected.Tier -ceq 'vault'
    $version = Get-AksKubernetesVersion
    if ($null -ne $version.Problem) { return (Get-AksFailure -Reason 'engine-error' -Detail $version.Problem) }
    $clusterId = Get-AksResourceId -Kind 'aks-cluster'
    $accountId = Get-AksResourceId -Kind 'aks-extension-storage'
    $accountName = $accountId.Substring($accountId.LastIndexOf('/') + 1)
    $stagingId = $null

    if ($vaultTier) {
        $stagingId = Get-AksResourceId -Kind 'aks-staging-storage'
        $staging = Invoke-AksEnsure -Kind 'storage-account' -ResourceId $stagingId -Service 'storage' -Body (Get-AksStorageBody -Region $region -Tag (Get-AksTag -Role $StagingRole) -PublicNetworkAccess $StagingPublicNetworkAccess)
        if ($null -ne $staging.Failure) { return $staging.Failure }
    }
    $clusterBody = Get-AksClusterBody -Name $clusterId.Substring($clusterId.LastIndexOf('/') + 1) -Region $region -Tag (Get-AksTag) -VmSize $State.VmSize.Size -SubnetId ([string]$Options['nodeSubnetId']) -KubernetesVersion $version.Version -IdentityId $option.ClusterIdentityId
    $cluster = Invoke-AksEnsure -Kind 'aks-cluster' -ResourceId $clusterId -Service 'aks-cluster' -Body $clusterBody
    if ($null -ne $cluster.Failure) { return $cluster.Failure }
    $private = Test-AksClusterPrivate -ClusterId $clusterId
    if ($null -ne $private.Failure) { return $private.Failure }

    # A role of the helper's refusal list is verified, never requested: the identity of the new cluster must hold Contributor on the snapshot group (the twin group).
    $clusterPrincipal = Get-AksClusterPrincipal -Cluster $private.Cluster -IdentityId $option.ClusterIdentityId
    $held = $null
    if ($null -ne $clusterPrincipal) { $held = Test-AksVerifiedRole -Row (@($VerifiedRoleTable | Where-Object { $_.Principal -ceq 'cluster' })[0]) -PrincipalId $clusterPrincipal -Scope (Get-AksTwinGroupId) }
    if ($held -ne $true) { return (Get-AksFailure -Reason 'role' -Detail 'The identity of the new cluster does not hold Contributor on the snapshot resource group (the twin group): granted by the operator and verified; Forge never grants it (a system-assigned identity is created by this run, so it can hold nothing yet: give options.clusterIdentityId).') }

    $account = Invoke-AksEnsure -Kind 'storage-account' -ResourceId $accountId -Service 'storage' -Body (Get-AksStorageBody -Region $region -Tag (Get-AksTag) -PublicNetworkAccess $ExtensionAccountPublicNetworkAccess)
    if ($null -ne $account.Failure) { return $account.Failure }
    Invoke-AksPut -ResourceId ('{0}/blobServices/default/containers/{1}' -f $accountId, $ContainerName) -Service 'storage' -Body ([ordered]@{ properties = [ordered]@{} })
    Invoke-AksPut -ResourceId ('{0}/providers/Microsoft.KubernetesConfiguration/extensions/{1}' -f $clusterId, $ExtensionName) -Service 'aks-extension' -Body (Get-AksExtensionBody -AccountName $accountName)
    $extension = Wait-AksResource -ResourceId ('{0}/providers/Microsoft.KubernetesConfiguration/extensions/{1}' -f $clusterId, $ExtensionName) -Service 'aks-extension'
    if ($null -ne $extension.Failure) { return $extension.Failure }
    Invoke-AksPut -ResourceId ('{0}/trustedAccessRoleBindings/{1}' -f $clusterId, $BindingName) -Service 'aks-cluster' -Body (Get-AksBindingBody -VaultId $plan.VaultId)
    $binding = Wait-AksResource -ResourceId ('{0}/trustedAccessRoleBindings/{1}' -f $clusterId, $BindingName) -Service 'aks-cluster'
    if ($null -ne $binding.Failure) { return $binding.Failure }

    # The lease decides before the roles: a call that goes on from a request that an earlier call sent gives no role and sends nothing (no role is given for a request that is not sent).
    $leaseDecision = Get-AksLeaseDecision -Key $clusterId -VaultId $plan.VaultId -ClusterAdopted $cluster.Adopted
    $grantList = @()
    if ($leaseDecision.Mode -ceq 'first') {
        $principals = @{ vault = (Get-AksPrincipalId -Value (Get-AksPath -InputObject $plan.Vault -Path @('identity', 'principalId'))); extension = (Get-AksExtensionPrincipal -Extension $extension.Resource) }
        $scopes = @{ 'target-cluster' = $clusterId; 'snapshot-group' = (Get-AksTwinGroupId); 'extension-account' = $accountId; 'staging-account' = $stagingId }
        $grants = Get-AksGrantList -Plan $plan -Principal $principals -Scope $scopes
        if ($null -ne $grants.Failure) { return $grants.Failure }
        $grantList = @($grants.Grants)
    }

    $inner = { Invoke-AksRestoreAndWait -Plan $plan -ClusterId $clusterId -StagingId $stagingId -Decision $leaseDecision }
    $chain = Invoke-AksGrantChain -GrantList $grantList -Index 0 -Inner $inner
    if ($null -ne $chain.PSObject.Properties['RequestedAt']) {
        $Timing.RequestedAt = $chain.RequestedAt
        $Timing.JobStartedAt = $chain.JobStartedAt
        $Timing.JobCompletedAt = $chain.JobCompletedAt
        $Timing.Warnings = $chain.Warnings
        $Timing.LeaseOwned = $chain.LeaseOwned
        $Timing.JobOver = $chain.JobOver
    }
    if ($null -ne $chain.Failure) { return $chain.Failure }

    $after = Test-AksClusterPrivate -ClusterId $clusterId
    if ($null -ne $after.Failure) { return $after.Failure }
    $Timing.DataReadyAt = [datetime]::UtcNow
    $null
}

# ---- the result ----

function Get-AksFinding {
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Title, [string]$ResourceRef)

    $row = @($FindingTable | Where-Object { $_.Id -ceq $Id })[0]
    $finding = [ordered]@{ id = $Id; severity = $row.Severity; category = $row.Category; title = $Title }
    if ($PSBoundParameters.ContainsKey('ResourceRef')) { $finding['resourceRef'] = $ResourceRef }
    [pscustomobject]$finding
}

function Get-AksResult {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Check,
        [AllowNull()][pscustomobject]$Plan,
        [AllowNull()][pscustomobject]$Failure,
        [Parameter(Mandatory)][hashtable]$Timing,
        [Parameter(Mandatory)][bool]$Completed,
        [AllowEmptyCollection()][object[]]$Finding = @()
    )

    $at = { param($Value) if ($null -eq $Value) { $null } else { Format-AksInstant -Value $Value } }
    $point = $null
    if ($null -ne $Plan -and $null -ne $Plan.Selected) {
        $point = [pscustomobject][ordered]@{ id = $Plan.Selected.Id; createdAt = (Format-AksInstant -Value $Plan.Selected.Time); tier = $Plan.Selected.Tier; tierNative = $Plan.Selected.TierNative; consistency = 'unknown'; source = 'azure-backup' }
    }
    $restored = @()
    $cleanupRefs = @($Context.Restore.CleanupRefs)
    [array]::Reverse($cleanupRefs)
    if ($Completed) {
        $clusterId = Get-AksResourceId -Kind 'aks-cluster'
        $restored = @([pscustomobject][ordered]@{ kind = 'aks-cluster'; shape = 'container'; resourceId = $clusterId; restorePointId = $Plan.Selected.Id; sourceVaultId = $Plan.VaultId })
    }
    $result = [ordered]@{
        provider       = [pscustomobject][ordered]@{ id = $ProviderId; version = $ProviderVersion; kind = $ProviderKind }
        recoveryPoint  = $point
        requestedAt    = (& $at $Timing.RequestedAt)
        jobStartedAt   = (& $at $Timing.JobStartedAt)
        jobCompletedAt = (& $at $Timing.JobCompletedAt)
        dataReadyAt    = (& $at $Timing.DataReadyAt)
        restoredRefs   = $restored
        cleanupRefs    = $cleanupRefs
    }
    if ($null -ne $Failure) { $result['failure'] = $Failure }
    $result['findings'] = @($Finding)
    $result['preflight'] = [pscustomobject]@{ checks = @($Check) }
    $result['cost'] = [pscustomobject]@{}
    [pscustomobject]$result
}

# The call did not start: the pre-flight judged something unavailable. No recovery point and no timing (the restore-provider-result rule), no ref, and the first check is the failure.
function Get-AksNotStartedResult {
    param([Parameter(Mandatory)][pscustomobject]$State, [Parameter(Mandatory)][pscustomobject]$Check)

    $failure = Get-AksFailure -Reason $Check.id -Detail ([string]$Check.reason)
    $empty = @{ RequestedAt = $null; JobStartedAt = $null; JobCompletedAt = $null; DataReadyAt = $null }
    $result = Get-AksResult -Check $State.Checks -Plan $null -Failure $failure -Timing $empty -Completed $false
    $result.cleanupRefs = @()
    $result
}

# The planned calls of a -WhatIf run, one sentence each: the staging account of a vault-tier point first, then the cluster, the account of the Backup Extension, the
# extension and the binding, the roles, the restore and the privacy check.
function Get-AksPlannedCall {
    param([Parameter(Mandatory)][pscustomobject]$State)

    $call = [System.Collections.Generic.List[string]]::new()
    if ($State.Plan.Selected.Tier -ceq 'vault') { $call.Add('What if: create a staging storage account in the twin group (it is removed when the restore completes).') }
    $call.Add('What if: create a private cluster in the twin group, with local accounts off and Microsoft Entra with Azure RBAC.')
    $call.Add('What if: create the storage account and the container of the Backup Extension in the twin group.')
    $call.Add('What if: install the Backup Extension and the Trusted Access binding on the new cluster.')
    $call.Add('What if: give the roles of the restore through the role helper, each at one scope, and revoke them when the restore ends.')
    $call.Add(('What if: trigger the restore of the recovery point {0} into the new cluster and wait for its job.' -f $State.Plan.Selected.Name))
    $call.Add('What if: read the new cluster again and accept the restore only if it is private.')
    $call.ToArray()
}

# One planned call as the finding aks-backup-restore-plan-<n>, n from 1: severity info, category advisory, the sentence in the title.
function Get-AksPlanFinding {
    param([Parameter(Mandatory)][int]$Number, [Parameter(Mandatory)][string]$Title)

    [pscustomobject][ordered]@{ id = ('{0}-plan-{1}' -f $ProviderId, $Number); severity = 'info'; category = 'advisory'; title = $Title }
}

# -WhatIf: the planned calls, as advisory findings, and nothing written.
function Get-AksWhatIfResult {
    param([Parameter(Mandatory)][pscustomobject]$State)

    $finding = [System.Collections.Generic.List[object]]::new()
    $number = 0
    foreach ($sentence in (Get-AksPlannedCall -State $State)) {
        $number++
        $finding.Add((Get-AksPlanFinding -Number $number -Title $sentence))
    }
    $empty = @{ RequestedAt = $null; JobStartedAt = $null; JobCompletedAt = $null; DataReadyAt = $null }
    Get-AksResult -Check $State.Checks -Plan $State.Plan -Failure $null -Timing $empty -Completed $false -Finding $finding.ToArray()
}

# The refs that the finally passes the executor: the temporaries only after a completed restore (the staging account of a vault-tier restore), every ref created by this
# call in reverse creation order otherwise. A resource adopted during this call is handed over, not removed with the residue of an incomplete call.
function Get-AksRemovalList {
    param([Parameter(Mandatory)][bool]$Completed, [AllowNull()][string]$StagingId)

    $refs = @($Context.Restore.CleanupRefs)
    if ($Completed) { return @($refs | Where-Object { -not [string]::IsNullOrEmpty($StagingId) -and (Get-AksMember -InputObject $_ -Name 'kind') -ceq 'storage-account' -and (Test-AksSameText -Left (Get-AksMember -InputObject $_ -Name 'resourceId') -Right $StagingId) }) }
    $refs = @($refs | Where-Object { -not [bool](Get-AksMember -InputObject $_ -Name 'adopted') -and -not $script:AksAdoptedResourceId.Contains([string](Get-AksMember -InputObject $_ -Name 'resourceId')) })
    [array]::Reverse($refs)
    $refs
}

function Invoke-AksRun {
    param([Parameter(Mandatory)][pscustomobject]$State)

    $plan = $State.Plan
    $script:OwnDeadline = [datetime]::UtcNow.AddMinutes($plan.Option.TimeoutMinutes)
    $script:PollSeconds = $plan.Option.PollSeconds
    $script:AksAdoptedResourceId = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in @($Context.Restore.CleanupRefs)) {
        if ($null -eq $entry) { continue }
        Add-Member -InputObject $entry -NotePropertyName 'adopted' -NotePropertyValue $true -Force
        [void]$script:AksAdoptedResourceId.Add([string](Get-AksMember -InputObject $entry -Name 'resourceId'))
    }
    $timing = @{ RequestedAt = $null; JobStartedAt = $null; JobCompletedAt = $null; DataReadyAt = $null; Warnings = $false; LeaseOwned = $false; JobOver = $false; LeaseFailure = $null }
    $failure = $null
    $completed = $false
    $cleanup = $null
    $stagingId = $(if ($plan.Selected.Tier -ceq 'vault') { Get-AksResourceId -Kind 'aks-staging-storage' } else { $null })
    try {
        $failure = Invoke-AksCreateAndRestore -State $State -Timing $timing
        $completed = $null -eq $failure
    }
    catch { $failure = ConvertTo-AksFailure -ErrorRecord $_ }
    finally {
        $remove = @(Get-AksRemovalList -Completed $completed -StagingId $stagingId)
        if ($remove.Count -gt 0) {
            # An executor that throws leaves its refs in Context.Restore.CleanupRefs, which the result lists, and never ends the call with an exception: every ref is then reported, with the word cleanup-error.
            try { $cleanup = Invoke-RestoreCleanup -CleanupRefs $remove -Context $Context -Confirm:$false }
            catch { $cleanup = [pscustomobject]@{ failed = @($remove | ForEach-Object { [pscustomobject]@{ kind = [string](Get-AksMember -InputObject $_ -Name 'kind'); resourceId = [string](Get-AksMember -InputObject $_ -Name 'resourceId'); reason = 'cleanup-error' } }) } }
        }
    }

    # The lease of a call that sent the request and did not complete: when its job is over and the cleanup left nothing, nothing of the request is left and a retry may send it again. A job that is still
    # running, one that was never named and a cleanup that left something keep the lease, so that the next call goes on from the job and never sends the request twice.
    if (-not $completed -and $timing.LeaseOwned -and $timing.JobOver -and (Test-AksNothingLeft -Cleanup $cleanup)) {
        try { Save-AksLease -Key (Get-AksResourceId -Kind 'aks-cluster') -VaultId $plan.VaultId -State 'abandoned' -RequestedAt $timing.RequestedAt }
        catch { $timing.LeaseFailure = $_.Exception.GetType().Name }
    }

    $findings = [System.Collections.Generic.List[object]]::new()
    if ($completed -and $plan.HasAzureFiles -and -not $plan.Option.IncludeAzureFiles) {
        $prefix = $(if (Test-AksAzureFileRuleApplicable -Plan $plan) { '{0}: ' -f $AzureFilesSentence } else { '' })
        $findings.Add((Get-AksFinding -Id 'aks-azure-files-excluded' -Title ('{0}the Azure Files volumes of the backup were not restored (options.includeAzureFiles is false).' -f $prefix)))
    }
    if ($completed -and $timing.Warnings) { $findings.Add((Get-AksFinding -Id 'aks-job-completed-with-warnings' -Title 'The restore job ended with the status CompletedWithWarnings.')) }
    if ($null -ne $cleanup) {
        foreach ($entry in @($cleanup.failed)) {
            $findings.Add((Get-AksFinding -Id 'aks-cleanup-failed' -Title ('A resource of this run that was to be removed ({0}) was not removed: {1}.' -f [string]$entry.kind, [string]$entry.reason) -ResourceRef ([string]$entry.resourceId)))
        }
    }
    Get-AksResult -Check $State.Checks -Plan $plan -Failure $failure -Timing $timing -Completed $completed -Finding $findings.ToArray()
}

if ($Preflight) { return [pscustomobject]@{ checks = @((Get-AksPreflightState).Checks) } }

Assert-NotSourceCellRg -TwinRg ([string]$Context.Twin.ResourceGroup) -SourceCellRg ([string]$Context.SourceCellRg)
$state = Get-AksPreflightState
$unavailable = @($state.Checks | Where-Object { $_.state -cne 'pass' })
if ($unavailable.Count -gt 0) { return (Get-AksNotStartedResult -State $state -Check $unavailable[0]) }
if (-not $PSCmdlet.ShouldProcess((Get-AksTwinGroupId), 'create a private cluster of the twin and restore the Azure Backup instance into it')) { return (Get-AksWhatIfResult -State $state) }
Invoke-AksRun -State $state
