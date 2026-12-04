# Mock cleanup handler of the kind operator-owned (tests only): an item that only an operator can remove. Its provenance function
# says operatorManaged, and its removal would delete through the real Invoke-CleanupDelete, so an executor that ignores operatorManaged shows a
# DELETE at the ARM boundary. The file holds only functions.

function Add-OperatorOwnedCleanupSpyRecord {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Text)

    $spy = [System.AppContext]::GetData('ForgeCleanupSpy')
    if ($null -ne $spy) { $null = $spy.Add($Text) }
}

function Test-OperatorOwnedProvenance {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The pinned signature of a handler has Ref and Context.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Add-OperatorOwnedCleanupSpyRecord -Text "Test:$($Ref.resourceId)"
    [pscustomobject]@{ exists = $true; proven = $false; operatorManaged = $true; reason = 'operator-managed' }
}

function Remove-OperatorOwnedResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The pinned signature of a handler has no ShouldProcess: the executor decides under -WhatIf and calls this function only for a proven ref.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Add-OperatorOwnedCleanupSpyRecord -Text "Remove:$($Ref.resourceId)"
    Invoke-CleanupDelete -ResourceId $Ref.resourceId -ApiVersion '2024-01-01' -Context $Context
}
