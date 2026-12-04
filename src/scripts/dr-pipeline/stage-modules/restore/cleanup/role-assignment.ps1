# Cleanup handler of the kind role-assignment (shared by the groups that create role assignments). The file holds only
# functions. An assignment carries no tag, so it is proven by its description alone, which Get-RoleAssignmentDescription builds as exactly
# drillId=<RunId>: the one place that text is made. The role helper writes it and revokes through this handler, and the sweeper
# rediscovers a leftover assignment by listing the ones with that description. The delete goes only through Invoke-CleanupDelete of RestoreProvider.

function Get-RoleAssignmentApiVersion {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    '2022-04-01'
}

function Get-RoleAssignmentDescription {
    <#
    .SYNOPSIS
        The description that marks a role assignment as created by a run: drillId= followed by the run id, nothing else.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][ValidatePattern('^[a-z0-9][a-z0-9-]{0,39}\z', Options = 'None')][string]$RunId)

    "drillId=$RunId"
}

function Test-RoleAssignmentResourceId {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$ResourceId)

    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    [regex]::IsMatch([string]$ResourceId, '/providers/Microsoft\.Authorization/roleAssignments/[^/]+\z', $options)
}

function Test-RoleAssignmentProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'ScanEngine.Common.psm1') -ErrorAction Stop
    $resourceId = [string]$Ref.resourceId
    if (-not (Test-RoleAssignmentResourceId -ResourceId $resourceId)) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'wrong-type' } }
    try { $assignment = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $resourceId, (Get-RoleAssignmentApiVersion)) }
    catch {
        if ($_.FullyQualifiedErrorId -ceq 'ScanAzRestFailed' -and $_.Exception.StatusCode -eq 404) { return [pscustomobject]@{ exists = $false; proven = $false; reason = 'not-found' } }
        throw
    }
    # The description is read where it is stored and not through a function: a value that comes back from a function loses an empty list and
    # unrolls a list of one item, and then a list that holds the right description would prove the assignment.
    $description = $null
    $propertiesMember = $(if ($null -ne $assignment) { $assignment.PSObject.Properties['properties'] } else { $null })
    if ($null -ne $propertiesMember -and $null -ne $propertiesMember.Value) {
        $descriptionMember = $propertiesMember.Value.PSObject.Properties['description']
        if ($null -ne $descriptionMember) { $description = $descriptionMember.Value }
    }
    $expected = Get-RoleAssignmentDescription -RunId ([string]$Context.RunId)
    if ($description -is [string] -and [string]::Equals($description, $expected, [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ exists = $true; proven = $true; reason = $null } }
    $reason = if ($description -is [string] -and $description.Length -gt 0) { 'description-mismatch' } else { 'not-described' }
    [pscustomobject]@{ exists = $true; proven = $false; reason = $reason }
}

function Remove-RoleAssignmentResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The pinned signature of a handler has no ShouldProcess: the executor decides under -WhatIf and calls this function only for a proven ref.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Invoke-CleanupDelete -ResourceId ([string]$Ref.resourceId) -ApiVersion (Get-RoleAssignmentApiVersion) -Context $Context
}
