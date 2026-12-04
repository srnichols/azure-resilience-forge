# Cleanup handler of the kind vm (only azure-backup-vm emits it). The file holds only functions. A virtual machine is proven by the
# run-id tag through Test-RunTagProvenance of RestoreProvider and removed only through Invoke-CleanupDelete of RestoreProvider. The api-version comes
# from Get-AzureBackupApiVersion of AzureBackupRest, which the function that needs it imports in its own body: the executor
# runs a handler long after the provider script ended and never imports a lib for it.

function Get-VmCleanupApiVersion {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'AzureBackupRest.psm1') -ErrorAction Stop
    Get-AzureBackupApiVersion -Family 'Compute'
}

function Test-VmResourceId {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$ResourceId)

    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    [regex]::IsMatch([string]$ResourceId, '/providers/Microsoft\.Compute/virtualMachines/[^/]+\z', $options)
}

function Test-VmProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    if (-not (Test-VmResourceId -ResourceId ([string]$Ref.resourceId))) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'wrong-type' } }
    Test-RunTagProvenance -Ref $Ref -Context $Context
}

function Remove-VmResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The pinned signature of a handler has no ShouldProcess: the executor decides under -WhatIf and calls this function only for a proven ref.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Invoke-CleanupDelete -ResourceId ([string]$Ref.resourceId) -ApiVersion (Get-VmCleanupApiVersion) -Context $Context
}
