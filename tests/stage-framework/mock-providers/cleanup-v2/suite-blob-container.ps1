# Mock cleanup handler of the kind suite-blob-container (tests only; suite v2.2): the ref of a blob container that a restore made in a storage account of the twin, shaped like the handler
# of a MARS restore provider. The kind has the neutral prefix suite- (suite v2.3), which no real provider can own: a core handler of a real kind, such as the blob-container of a later phase, would be run
# by the framework's own cleanup instead of this one. A blob container carries metadata and never a tag, so the container is proven by the metadata name drillId, which holds the run id, and a container that
# carries none, or another run id, is not proven and is never removed. It is removed only through Invoke-CleanupDelete of RestoreProvider. The REST wrapper (Invoke-ScanAzRest) is the one that the
# provider and the executor have loaded. The file holds only functions.

function Get-SuiteBlobContainerApiVersion {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    '2026-09-01'
}

function Test-SuiteBlobContainerResourceId {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$ResourceId)

    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    [regex]::IsMatch([string]$ResourceId, '/providers/Microsoft\.Storage/storageAccounts/[^/]+/blobServices/default/containers/[^/]+\z', $options)
}

function Test-SuiteBlobContainerProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    $resourceId = [string]$Ref.resourceId
    if (-not (Test-SuiteBlobContainerResourceId -ResourceId $resourceId)) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'wrong-type' } }
    try { $container = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $resourceId, (Get-SuiteBlobContainerApiVersion)) }
    catch {
        if ($_.FullyQualifiedErrorId -ceq 'ScanAzRestFailed' -and $_.Exception.StatusCode -eq 404) { return [pscustomobject]@{ exists = $false; proven = $false; reason = 'not-found' } }
        throw
    }
    # The metadata is read where it is stored and not through a function: a value that comes back from a function loses an empty list and unrolls a list of one item.
    $drillId = $null
    $propertiesMember = $(if ($null -ne $container) { $container.PSObject.Properties['properties'] } else { $null })
    if ($null -ne $propertiesMember -and $null -ne $propertiesMember.Value) {
        $metadataMember = $propertiesMember.Value.PSObject.Properties['metadata']
        if ($null -ne $metadataMember -and $null -ne $metadataMember.Value) {
            $drillMember = $metadataMember.Value.PSObject.Properties['drillId']
            if ($null -ne $drillMember) { $drillId = $drillMember.Value }
        }
    }
    if ($drillId -is [string] -and [string]::Equals($drillId, [string]$Context.RunId, [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ exists = $true; proven = $true; reason = $null } }
    $reason = if ($drillId -is [string] -and $drillId.Length -gt 0) { 'metadata-mismatch' } else { 'not-marked' }
    [pscustomobject]@{ exists = $true; proven = $false; reason = $reason }
}

function Remove-SuiteBlobContainerResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The pinned signature of a handler has no ShouldProcess: the executor decides under -WhatIf and calls this function only for a proven ref.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Invoke-CleanupDelete -ResourceId ([string]$Ref.resourceId) -ApiVersion (Get-SuiteBlobContainerApiVersion) -Context $Context
}
