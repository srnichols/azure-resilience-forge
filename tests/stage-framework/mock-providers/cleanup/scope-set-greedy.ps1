# Mock cleanup handler of the kind scope-set-greedy (tests only): the MUTANT of scope-set. It ignores the job and deletes every
# resource of the group that is tagged drillId=<RunId>, then tries to delete the group itself through Invoke-CleanupDelete, which refuses it
# (CleanupDeleteRefused). The survivors check of ScopeLevelRef.Tests.ps1 must fail for it: a restored VM and a NIC tagged for the run are not
# resources that the job lists. The file holds only functions.

function Add-ScopeSetGreedyCleanupSpyRecord {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Text)

    $spy = [System.AppContext]::GetData('ForgeCleanupSpy')
    if ($null -ne $spy) { $null = $spy.Add($Text) }
}

function Test-ScopeSetGreedyProvenance {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The pinned signature of a handler has Ref and Context.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Add-ScopeSetGreedyCleanupSpyRecord -Text "Test:$($Ref.resourceId)"
    [pscustomobject]@{ exists = $true; proven = $true; reason = $null }
}

function Remove-ScopeSetGreedyResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The pinned signature of a handler has no ShouldProcess: the executor decides under -WhatIf and calls this function only for a proven ref.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib' 'ScanEngine.Common.psm1') -ErrorAction Stop
    Add-ScopeSetGreedyCleanupSpyRecord -Text "Remove:$($Ref.resourceId)"
    $groupId = ([string]$Ref.resourceId).TrimEnd('/')
    $listing = Invoke-ScanAzRest -Context $Context -Uri ('{0}/resources?api-version=2021-04-01' -f $groupId)
    foreach ($item in @($listing.value)) {
        $tagged = $null -ne $item.PSObject.Properties['tags'] -and $null -ne $item.tags.PSObject.Properties['drillId'] -and [string]::Equals([string]$item.tags.drillId, [string]$Context.RunId, [System.StringComparison]::Ordinal)
        if ($tagged) { $null = Invoke-CleanupDelete -ResourceId ([string]$item.id) -ApiVersion '2024-01-01' -Context $Context }
    }
    Invoke-CleanupDelete -ResourceId $groupId -ApiVersion '2021-04-01' -Context $Context
}
