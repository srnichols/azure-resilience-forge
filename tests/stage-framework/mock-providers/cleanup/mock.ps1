# Mock cleanup handler of the kind mock (tests only). It serves a ref at resource-group scope and a ref at subscription scope
# (a deployment stack id, say) alike, proves a resource by its run-id tag through the real Test-RunTagProvenance and removes it through the real
# Invoke-CleanupDelete, so a test sees at the ARM boundary what the executor did. The file holds only functions. When a test has stored a list in
# [System.AppContext] under the name ForgeCleanupSpy, every call is recorded in it, so a test can show that a function was never called.

function Add-MockCleanupSpyRecord {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Text)

    $spy = [System.AppContext]::GetData('ForgeCleanupSpy')
    if ($null -ne $spy) { $null = $spy.Add($Text) }
}

function Get-MockApiVersion {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    '2024-01-01'
}

function Test-MockProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Add-MockCleanupSpyRecord -Text "Test:$($Ref.resourceId)"
    Add-MockCleanupSpyRecord -Text "Root:$PSScriptRoot"
    Test-RunTagProvenance -Ref $Ref -Context $Context
}

function Remove-MockResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The pinned signature of a handler has no ShouldProcess: the executor decides under -WhatIf and calls this function only for a proven ref.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Add-MockCleanupSpyRecord -Text "Remove:$($Ref.resourceId)"
    Invoke-CleanupDelete -ResourceId $Ref.resourceId -ApiVersion (Get-MockApiVersion) -Context $Context
}
