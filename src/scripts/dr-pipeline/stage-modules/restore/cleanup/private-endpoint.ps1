# Cleanup handler of the kind private-endpoint (shared by the groups that create private endpoints). The file holds only
# functions. A private endpoint is proven by the run-id tag through Test-RunTagProvenance of RestoreProvider and removed only through
# Invoke-CleanupDelete of RestoreProvider.

function Get-PrivateEndpointApiVersion {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    '2026-01-01'
}

function Test-PrivateEndpointResourceId {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$ResourceId)

    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    [regex]::IsMatch([string]$ResourceId, '/providers/Microsoft\.Network/privateEndpoints/[^/]+\z', $options)
}

function Test-PrivateEndpointProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    if (-not (Test-PrivateEndpointResourceId -ResourceId ([string]$Ref.resourceId))) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'wrong-type' } }
    Test-RunTagProvenance -Ref $Ref -Context $Context
}

function Remove-PrivateEndpointResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The pinned signature of a handler has no ShouldProcess: the executor decides under -WhatIf and calls this function only for a proven ref.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Invoke-CleanupDelete -ResourceId ([string]$Ref.resourceId) -ApiVersion (Get-PrivateEndpointApiVersion) -Context $Context
}
