# Mock cleanup handler of the kind throwing (tests only): the provenance function says the resource is proven and the removal
# throws, with a message that tests use as a sentinel (it must never reach the result of the executor). It proves that one failing handler does not
# stop the others. The file holds only functions.

function Add-ThrowingCleanupSpyRecord {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Text)

    $spy = [System.AppContext]::GetData('ForgeCleanupSpy')
    if ($null -ne $spy) { $null = $spy.Add($Text) }
}

function Test-ThrowingProvenance {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The pinned signature of a handler has Ref and Context.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Add-ThrowingCleanupSpyRecord -Text "Test:$($Ref.resourceId)"
    [pscustomobject]@{ exists = $true; proven = $true; reason = $null }
}

function Remove-ThrowingResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The pinned signature of a handler has no ShouldProcess: the executor decides under -WhatIf and calls this function only for a proven ref.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The pinned signature of a handler has Ref and Context.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Add-ThrowingCleanupSpyRecord -Text "Remove:$($Ref.resourceId)"
    throw [System.InvalidOperationException]::new('handler-throw-sentinel-9f3a')
}
