# Cleanup handler of the kind network-interface (only azure-backup-vm emits it). The file holds only functions. A network interface is
# proven by the run-id tag through Test-RunTagProvenance of RestoreProvider and removed only through Invoke-CleanupDelete of RestoreProvider. The
# api-version comes from Get-AzureBackupApiVersion of AzureBackupRest, which the function that needs it imports in its own body.

function Get-NetworkInterfaceCleanupApiVersion {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'AzureBackupRest.psm1') -ErrorAction Stop
    Get-AzureBackupApiVersion -Family 'Network'
}

function Test-NetworkInterfaceResourceId {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$ResourceId)

    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    [regex]::IsMatch([string]$ResourceId, '/providers/Microsoft\.Network/networkInterfaces/[^/]+\z', $options)
}

function Test-NetworkInterfaceProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    if (-not (Test-NetworkInterfaceResourceId -ResourceId ([string]$Ref.resourceId))) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'wrong-type' } }
    Test-RunTagProvenance -Ref $Ref -Context $Context
}

function Remove-NetworkInterfaceResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The pinned signature of a handler has no ShouldProcess: the executor decides under -WhatIf and calls this function only for a proven ref.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Invoke-CleanupDelete -ResourceId ([string]$Ref.resourceId) -ApiVersion (Get-NetworkInterfaceCleanupApiVersion) -Context $Context
}
