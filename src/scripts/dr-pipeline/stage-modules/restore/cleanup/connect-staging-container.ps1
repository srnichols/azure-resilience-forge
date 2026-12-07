# Cleanup handler of the kind connect-staging-container: the blob container that mars-restore and mabs-restore create in the twin's
# storage account. The file holds only functions, because the executor refuses any other top-level statement, and it keeps no provider state, because the
# executor loads it long after the provider returned.
#
# A container carries metadata and no tag, so it is proven this run's by two metadata entries: the run id and the expiry. This file spells neither name. A
# private function asks the one mapping of the run tags (ConvertTo-ContainerMetadata of ForgeRunTag) which key each of the two tags becomes, one
# tag per call, and when the mapping cannot be resolved the handler refuses before any call (fail closed). A key that is spelled like the tag is no proof.
#
# Nothing is removed that is not proven this run's, and the only removal goes through Invoke-CleanupDelete of RestoreProvider.

function Get-ConnectStagingContainerApiVersion {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    '2026-04-01'
}

function New-ConnectStagingContainerRefusal {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param([Parameter(Mandatory)][string]$Message)

    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), 'ConnectStagingContainer.Refused', [System.Management.Automation.ErrorCategory]::InvalidArgument, $null)
}

function Get-ConnectStagingMember {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    # A member comes back as it is stored: the pipeline would turn a list of one item into the item, and a list that holds the run id is no proof.
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return , $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function Get-ConnectStagingText {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($Value -is [string] -and $Value.Length -gt 0) { return $Value }
    $null
}

function Assert-ConnectStagingContainerTarget {
    <#
    .SYNOPSIS
        The container id of a ref, or ConnectStagingContainer.Refused before any call: only the id of a blob container in the twin group of the context
        passes, for the run of the context. A storage account, a blob, a resource group, an id with no /providers/ segment, the source CELL group and
        any other group are refused. The message names no id.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    $id = Get-ConnectStagingText -Value (Get-ConnectStagingMember -InputObject $Ref -Name 'resourceId')
    $runId = Get-ConnectStagingText -Value (Get-ConnectStagingMember -InputObject $Ref -Name 'createdByRunId')
    $contextRun = Get-ConnectStagingText -Value (Get-ConnectStagingMember -InputObject $Context -Name 'RunId')
    $twin = Get-ConnectStagingMember -InputObject $Context -Name 'Twin'
    $twinGroup = Get-ConnectStagingText -Value (Get-ConnectStagingMember -InputObject $twin -Name 'ResourceGroup')
    if ($null -eq $twinGroup) { $twinGroup = Get-ConnectStagingText -Value (Get-ConnectStagingMember -InputObject $Context -Name 'TwinRg') }
    $twinSubscription = Get-ConnectStagingText -Value (Get-ConnectStagingMember -InputObject $twin -Name 'SubscriptionId')
    if ($null -eq $twinSubscription) { $twinSubscription = Get-ConnectStagingText -Value (Get-ConnectStagingMember -InputObject $Context -Name 'SubscriptionId') }
    $sourceGroup = Get-ConnectStagingText -Value (Get-ConnectStagingMember -InputObject $Context -Name 'SourceCellRg')

    $pattern = '^/subscriptions/(?<subscription>[0-9A-Za-z-]+)/(?i:resourceGroups)/(?<group>[0-9A-Za-z.-]{1,90})/(?i:providers/Microsoft\.Storage/storageAccounts)/[a-z0-9]{3,24}/(?i:blobServices/default/containers)/[a-z0-9][a-z0-9-]{1,61}[a-z0-9]\z'
    $match = $(if ($null -eq $id) { $null } else { [regex]::Match($id, $pattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant) })
    $refuse = { param([string]$Why) throw (New-ConnectStagingContainerRefusal -Message "The ref is not a staging container of this run in the twin group: $Why.") }
    if ($null -eq $match -or -not $match.Success) { & $refuse 'it is not a container id' }
    if ($null -eq $runId -or $null -eq $contextRun -or -not [string]::Equals($runId, $contextRun, [System.StringComparison]::Ordinal)) { & $refuse 'the ref is of another run' }
    if ($null -eq $twinGroup -or $null -eq $twinSubscription) { & $refuse 'the context names no twin group' }
    if (-not [string]::Equals($match.Groups['subscription'].Value, $twinSubscription, [System.StringComparison]::OrdinalIgnoreCase)) { & $refuse 'it is outside the twin subscription' }
    if (-not [string]::Equals($match.Groups['group'].Value, $twinGroup, [System.StringComparison]::OrdinalIgnoreCase)) { & $refuse 'it is outside the twin group' }
    if ($null -ne $sourceGroup -and [string]::Equals($match.Groups['group'].Value, $sourceGroup, [System.StringComparison]::OrdinalIgnoreCase)) { & $refuse 'it is in the source group' }
    $id
}

function Get-ConnectStagingContainerKeys {
    <#
    .SYNOPSIS
        The two metadata keys that prove a container: the one that the mapping of the run tags gives the tag drillId and the one it gives the tag
        forge-expires-utc, asked with one tag per call. The tag names are the mapping's input; the keys it returns are never typed here.

    .DESCRIPTION
        The module that holds the mapping is imported inside this function, by a path built from the folder of this file, because the executor dot-sources
        the handler and imports no lib module for it (no -Force, so a module that is already loaded keeps its mocks, and no -Global). When the module,
        the mapping or its answer cannot be had, the handler refuses with ConnectStagingContainer.Refused before it sends any call.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'This private helper returns the two keys of one container.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $runIdKey = $null
    $expiryKey = $null
    try {
        Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'ForgeRunTag.psm1') -ErrorAction Stop
        $runIdKeys = @((ConvertTo-ContainerMetadata -RunTag @{ drillId = 'probe' }).Keys)
        $expiryKeys = @((ConvertTo-ContainerMetadata -RunTag @{ 'forge-expires-utc' = '2026-01-01T00:00:00Z' }).Keys)
        if ($runIdKeys.Count -eq 1) { $runIdKey = Get-ConnectStagingText -Value $runIdKeys[0] }
        if ($expiryKeys.Count -eq 1) { $expiryKey = Get-ConnectStagingText -Value $expiryKeys[0] }
    }
    catch { $runIdKey = $null }
    if ($null -eq $runIdKey -or $null -eq $expiryKey -or [string]::Equals($runIdKey, $expiryKey, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw (New-ConnectStagingContainerRefusal -Message 'The mapping of the run tags to container metadata names could not be resolved.')
    }
    [pscustomobject]@{ RunId = $runIdKey; Expiry = $expiryKey }
}

function Test-ConnectStagingContainerAbsent {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    if (-not [string]::Equals($ErrorRecord.FullyQualifiedErrorId, 'ScanAzRestFailed', [System.StringComparison]::Ordinal)) { return $false }
    $code = Get-ConnectStagingMember -InputObject $ErrorRecord.Exception -Name 'ServiceErrorCode'
    if ($code -isnot [string]) { return $false }
    foreach ($absent in @('ContainerNotFound', 'StorageAccountNotFound', 'ResourceGroupNotFound', 'ResourceNotFound')) {
        if ([string]::Equals($code, $absent, [System.StringComparison]::Ordinal)) { return $true }
    }
    $false
}

function Read-ConnectStagingContainer {
    <#
    .SYNOPSIS
        One GET of the container. The absent state comes only from a ScanAzRestFailed whose service code is one of the four not-found codes, never from
        the status alone (the wrapper returns the body only); any other failure of the read is thrown as it is, with its fixed message.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ContainerId,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'ScanEngine.Common.psm1') -ErrorAction Stop
    $uri = '{0}?api-version={1}' -f $ContainerId, (Get-ConnectStagingContainerApiVersion)
    try { $answer = Invoke-ScanAzRest -Context $Context -Uri $uri -Method 'GET' }
    catch {
        if (Test-ConnectStagingContainerAbsent -ErrorRecord $_) { return [pscustomobject]@{ Exists = $false; Answer = $null } }
        throw
    }
    [pscustomobject]@{ Exists = $true; Answer = $answer }
}

function Get-ConnectStagingEntry {
    <#
    .SYNOPSIS
        The entry of one metadata key: Found is true only when exactly one key of the metadata equals the name without regard to letter case (the
        service treats the names so) and false for none or for two, so an ambiguous answer proves nothing.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][object]$Metadata,
        [Parameter(Mandatory)][string]$Name
    )

    $names = @()
    if ($Metadata -is [System.Collections.IDictionary]) { $names = @($Metadata.Keys | ForEach-Object { [string]$_ }) }
    elseif ($Metadata -is [pscustomobject]) { $names = @($Metadata.PSObject.Properties | ForEach-Object { $_.Name }) }
    $found = @($names | Where-Object { [string]::Equals($_, $Name, [System.StringComparison]::OrdinalIgnoreCase) })
    if ($found.Count -ne 1) { return [pscustomobject]@{ Found = $false; Value = $null } }
    [pscustomobject]@{ Found = $true; Value = (Get-ConnectStagingMember -InputObject $Metadata -Name $found[0]) }
}

function Test-ConnectStagingInstant {
    <#
    .SYNOPSIS
        Whether a metadata value is an ISO 8601 UTC instant: the text yyyy-MM-ddTHH:mm:ssZ, or a date of the kind Utc, which is what ConvertFrom-Json
        makes of that text. A date of another kind carries no zone and proves nothing.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) { return $Value.Kind -eq [System.DateTimeKind]::Utc }
    if ($Value -isnot [string]) { return $false }
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    $parsed = [datetime]::MinValue
    [datetime]::TryParseExact($Value, 'yyyy-MM-dd\THH:mm:ss\Z', [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)
}

function Test-ConnectStagingContainerProvenance {
    <#
    .SYNOPSIS
        { exists, proven, reason? } for a staging container: absent, unproven (no-run-tag, run-id-mismatch or no-expiry-tag) or proven.

    .DESCRIPTION
        Proven needs the run-id entry, equal to the createdByRunId of the ref, and an expiry entry that is a UTC instant, under the two keys that the
        mapping of the run tags names. A container that has no metadata member has no proof. The result never carries operatorManaged and is never a
        Boolean. A ref that is not a container of the twin group is refused with ConnectStagingContainer.Refused before any call.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    $id = Assert-ConnectStagingContainerTarget -Ref $Ref -Context $Context
    $key = Get-ConnectStagingContainerKeys
    $container = Read-ConnectStagingContainer -ContainerId $id -Context $Context
    if (-not $container.Exists) { return [pscustomobject]@{ exists = $false; proven = $false; reason = 'not-found' } }

    $properties = Get-ConnectStagingMember -InputObject $container.Answer -Name 'properties'
    $metadata = Get-ConnectStagingMember -InputObject $properties -Name 'metadata'
    $runEntry = Get-ConnectStagingEntry -Metadata $metadata -Name $key.RunId
    if (-not $runEntry.Found) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'no-run-tag' } }
    if ($runEntry.Value -isnot [string] -or -not [string]::Equals($runEntry.Value, [string]$Ref.createdByRunId, [System.StringComparison]::Ordinal)) {
        return [pscustomobject]@{ exists = $true; proven = $false; reason = 'run-id-mismatch' }
    }
    $expiryEntry = Get-ConnectStagingEntry -Metadata $metadata -Name $key.Expiry
    if (-not $expiryEntry.Found -or -not (Test-ConnectStagingInstant -Value $expiryEntry.Value)) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'no-expiry-tag' } }
    [pscustomobject]@{ exists = $true; proven = $true }
}

function Remove-ConnectStagingContainerResource {
    <#
    .SYNOPSIS
        Removes a staging container that it proves this run's, with one delete of exactly its id through Invoke-CleanupDelete: { state, reason }.

    .DESCRIPTION
        It re-reads and re-proves first. A container that is gone is skipped (not-found); one that is not proven is skipped with the reason of the proof
        and nothing is sent. A refusal by the service is the typed CleanupDeleteFailed of Invoke-CleanupDelete, which propagates; so does any other
        failure of a call, and a call that fails is never reported as removed.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'None')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    $id = Assert-ConnectStagingContainerTarget -Ref $Ref -Context $Context
    $proof = Test-ConnectStagingContainerProvenance -Ref $Ref -Context $Context
    if (-not $proof.exists) { return [pscustomobject]@{ state = 'skipped'; reason = 'not-found' } }
    if (-not $proof.proven) { return [pscustomobject]@{ state = 'skipped'; reason = [string]$proof.reason } }
    if (-not $PSCmdlet.ShouldProcess($id, 'Remove the staging container')) { return [pscustomobject]@{ state = 'skipped'; reason = 'what-if' } }
    $answer = Invoke-CleanupDelete -ResourceId $id -ApiVersion (Get-ConnectStagingContainerApiVersion) -Context $Context
    if ([string]::Equals([string](Get-ConnectStagingMember -InputObject $answer -Name 'state'), 'removed', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ state = 'removed'; reason = 'deleted' } }
    [pscustomobject]@{ state = 'skipped'; reason = 'not-found' }
}
