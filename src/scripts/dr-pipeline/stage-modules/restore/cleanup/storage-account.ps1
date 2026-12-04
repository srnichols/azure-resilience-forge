# Cleanup handler of the kind storage-account (shared by the groups that create storage accounts). The file holds only
# functions. A storage account is proven by the run-id tag through Test-RunTagProvenance of RestoreProvider and removed only through
# Invoke-CleanupDelete of RestoreProvider.

function Get-StorageAccountApiVersion {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    '2026-09-01'
}

function Test-StorageAccountResourceId {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$ResourceId)

    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    [regex]::IsMatch([string]$ResourceId, '/providers/Microsoft\.Storage/storageAccounts/[^/]+\z', $options)
}

function Test-StorageAccountProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    if (-not (Test-StorageAccountResourceId -ResourceId ([string]$Ref.resourceId))) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'wrong-type' } }
    Test-RunTagProvenance -Ref $Ref -Context $Context
}

function Remove-StorageAccountResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The pinned signature of a handler has no ShouldProcess: the executor decides under -WhatIf and calls this function only for a proven ref.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Invoke-CleanupDelete -ResourceId ([string]$Ref.resourceId) -ApiVersion (Get-StorageAccountApiVersion) -Context $Context
}
