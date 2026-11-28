#Requires -Version 7.4

<#
.SYNOPSIS
Removes the Entra application used by one Forge Private deployment.

.DESCRIPTION
Deletion is explicitly gated by an application client ID and the exact ownership marker
written by Deploy-ControlPlane.ps1. The command refuses same-name or unmarked applications.
When the exact installer-created directory assignment ID is supplied, it removes only that
Microsoft Graph User.ReadBasic.All application-role assignment before deleting the app.

.PARAMETER TenantId
Directory that must match the active Azure CLI tenant.

.PARAMETER ApplicationClientId
Exact Forge application client ID to remove.

.PARAMETER OwnershipMarker
Exact marker reported by Deploy-ControlPlane.ps1 for the deployment.

.PARAMETER ManagedIdentityPrincipalId
Principal ID that must match the app's Forge managed-identity federated credential.

.PARAMETER DirectoryReadAssignmentId
Exact User.ReadBasic.All application-role assignment ID returned by the installer.

.PARAMETER SkipDirectoryPermissionCleanup
Explicitly confirms the deployment has no installer-managed directory grant to remove.
One of this switch or DirectoryReadAssignmentId is required.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$')]
    [string]$TenantId,

    [Parameter(Mandatory)]
    [ValidatePattern('^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$')]
    [string]$ApplicationClientId,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$OwnershipMarker,

    [Parameter(Mandatory)]
    [ValidatePattern('^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$')]
    [string]$ManagedIdentityPrincipalId,

    [string]$DirectoryReadAssignmentId = '',

    [switch]$SkipDirectoryPermissionCleanup
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$directoryReadAssignmentTagPrefix = 'ForgeDirectoryReadAssignment-'

$hasDirectoryAssignmentId = -not [string]::IsNullOrWhiteSpace($DirectoryReadAssignmentId)
if ($hasDirectoryAssignmentId -and $SkipDirectoryPermissionCleanup) {
    throw 'Specify either DirectoryReadAssignmentId or SkipDirectoryPermissionCleanup, not both.'
}
if (-not $hasDirectoryAssignmentId -and -not $SkipDirectoryPermissionCleanup) {
    throw 'DirectoryReadAssignmentId is required unless SkipDirectoryPermissionCleanup explicitly confirms there was no installer-managed grant.'
}

function Invoke-AzJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$Arguments,

        [object]$Body
    )

    $bodyFile = $null
    try {
        if ($PSBoundParameters.ContainsKey('Body')) {
            $bodyFile = New-TemporaryFile
            $Body | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $bodyFile -Encoding utf8NoBOM
            $Arguments += "@$bodyFile"
        }
        $output = & az @Arguments --only-show-errors -o json
        if ($LASTEXITCODE -ne 0) {
            throw "az $($Arguments[0..1] -join ' ') failed (exit $LASTEXITCODE)"
        }
        if ($output) {
            return ($output | Out-String | ConvertFrom-Json)
        }
    }
    finally {
        if ($bodyFile) {
            Remove-Item -LiteralPath $bodyFile -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-ForgeGraphItemList {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Uri)

    $items = [System.Collections.Generic.List[object]]::new()
    $nextUri = $Uri
    while (-not [string]::IsNullOrWhiteSpace($nextUri)) {
        $page = Invoke-AzJson -Arguments @('rest', '--method', 'GET', '--url', $nextUri, '--headers', 'Content-Type=application/json')
        foreach ($item in @($page.value)) {
            $items.Add($item)
        }
        $nextLink = $page.PSObject.Properties['@odata.nextLink']
        $nextUri = if ($nextLink) { [string]$nextLink.Value } else { '' }
    }
    return @($items)
}

if (-not (Get-Command -Name az -ErrorAction SilentlyContinue)) {
    throw 'Required command az is not available on PATH.'
}

$activeTenant = [string](& az account show --query tenantId --output tsv --only-show-errors)
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($activeTenant)) {
    throw 'Could not resolve the active Azure CLI tenant.'
}
$activeTenant = $activeTenant.Trim()
if (-not [string]::Equals($activeTenant, $TenantId, [StringComparison]::OrdinalIgnoreCase)) {
    throw "TenantId must match the active Azure CLI tenant '$activeTenant'."
}

$applications = @(Invoke-AzJson -Arguments @('ad', 'app', 'list', '--filter', "appId eq '$ApplicationClientId'"))
if ($applications.Count -gt 1) {
    throw 'More than one Entra application matched the exact application client ID.'
}
$application = if ($applications.Count -eq 1) { $applications[0] } else { $null }
if ($application) {
    if (-not [string]::Equals([string]$application.appId, $ApplicationClientId, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'ApplicationClientId must resolve to the exact Entra application client ID, not an object ID or display name.'
    }
    if (@($application.tags | Where-Object { [string]::Equals([string]$_, $OwnershipMarker, [StringComparison]::Ordinal) }).Count -eq 0) {
        throw 'The selected app registration does not carry the exact Forge ownership marker.'
    }
    $passwordCount = if ($application.PSObject.Properties['passwordCredentials']) { @($application.passwordCredentials).Count } else { 0 }
    $keyCount = if ($application.PSObject.Properties['keyCredentials']) { @($application.keyCredentials).Count } else { 0 }
    if ($passwordCount -gt 0 -or $keyCount -gt 0) {
        throw 'The selected Forge app carries a long-lived credential and will not be deleted by this cleanup command.'
    }
    $federatedCredentials = @(Invoke-AzJson -Arguments @('ad', 'app', 'federated-credential', 'list', '--id', $ApplicationClientId))
    $expectedIssuer = "https://login.microsoftonline.com/$TenantId/v2.0"
    $expectedAudience = 'api://AzureADTokenExchange'
    if ($federatedCredentials.Count -ne 1) {
        throw 'The Forge app must have exactly one managed-identity federated credential before cleanup.'
    }
    $forgeCredential = $federatedCredentials[0]
    if ([string]$forgeCredential.name -cne 'forge-control-plane-managed-identity' -or
        -not [string]::Equals([string]$forgeCredential.issuer, $expectedIssuer, [StringComparison]::Ordinal) -or
        -not [string]::Equals([string]$forgeCredential.subject, $ManagedIdentityPrincipalId, [StringComparison]::OrdinalIgnoreCase) -or
        (@($forgeCredential.audiences).Count -ne 1) -or
        -not [string]::Equals([string]@($forgeCredential.audiences)[0], $expectedAudience, [StringComparison]::Ordinal)) {
        throw 'The managed-identity federated credential on the selected app does not match this Forge deployment.'
    }
}

$summary = [pscustomobject]@{
    Status = if ($application) { 'Preview' } else { 'AlreadyRemoved' }
    TenantId = $TenantId
    ApplicationClientId = $ApplicationClientId
    ApplicationObjectId = if ($application) { [string]$application.id } else { $null }
    DisplayName = if ($application) { [string]$application.displayName } else { $null }
    OwnershipMarker = $OwnershipMarker
    DirectoryPermissionRemoved = $false
}

if ($WhatIfPreference) {
    return $summary
}

$cleanupTarget = if ($application) { "$($application.displayName) ($ApplicationClientId)" } else { $ApplicationClientId }
if (-not $PSCmdlet.ShouldProcess($cleanupTarget, 'Complete Forge Private identity teardown')) {
    return $summary
}

if (-not [string]::IsNullOrWhiteSpace($DirectoryReadAssignmentId)) {
    if ($application) {
        $provenanceTag = "$directoryReadAssignmentTagPrefix$DirectoryReadAssignmentId"
        if (@($application.tags | Where-Object { [string]::Equals([string]$_, $provenanceTag, [StringComparison]::Ordinal) }).Count -ne 1) {
            throw 'The Forge app does not carry exact ownership provenance for the requested directory assignment.'
        }
    }

    $managedIdentityServicePrincipal = @(Invoke-AzJson -Arguments @(
            'ad', 'sp', 'list', '--filter', "id eq '$ManagedIdentityPrincipalId'"
        ))
    if ($managedIdentityServicePrincipal.Count -gt 1) {
        throw 'More than one service principal matched the managed-identity principal ID.'
    }
    if ($managedIdentityServicePrincipal.Count -eq 1 -and
        -not [string]::Equals([string]$managedIdentityServicePrincipal[0].id, $ManagedIdentityPrincipalId, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The managed-identity service principal did not match the exact principal ID.'
    }
    $managedIdentityServicePrincipalPresent = $managedIdentityServicePrincipal.Count -eq 1
    if ($managedIdentityServicePrincipalPresent) {
        $graphServicePrincipal = @(Invoke-AzJson -Arguments @(
                'ad', 'sp', 'list', '--filter', "appId eq '00000003-0000-0000-c000-000000000000'"
            ))
    if ($graphServicePrincipal.Count -ne 1) {
        throw 'Could not resolve the Microsoft Graph service principal in the active tenant.'
    }
    $graphRole = @($graphServicePrincipal[0].appRoles | Where-Object {
            [string]$_.value -ceq 'User.ReadBasic.All' -and
            @($_.allowedMemberTypes | Where-Object { [string]$_ -ceq 'Application' }).Count -gt 0
        })
    if ($graphRole.Count -ne 1) {
        throw 'Could not resolve the Microsoft Graph User.ReadBasic.All application role.'
    }

    $assignmentCollectionUri = "https://graph.microsoft.com/v1.0/servicePrincipals/$ManagedIdentityPrincipalId/appRoleAssignments"
    $matchingAssignments = @()
    for ($attempt = 1; $attempt -le 3 -and $matchingAssignments.Count -eq 0; $attempt++) {
        $matchingAssignments = @(Get-ForgeGraphItemList -Uri $assignmentCollectionUri | Where-Object {
                [string]::Equals([string]$_.principalId, $ManagedIdentityPrincipalId, [StringComparison]::OrdinalIgnoreCase) -and
                [string]::Equals([string]$_.resourceId, [string]$graphServicePrincipal[0].id, [StringComparison]::OrdinalIgnoreCase) -and
                [string]::Equals([string]$_.appRoleId, [string]$graphRole[0].id, [StringComparison]::OrdinalIgnoreCase)
            })
        if ($matchingAssignments.Count -eq 0 -and $attempt -lt 3) {
            Start-Sleep -Seconds 1
        }
    }
    if ($matchingAssignments.Count -gt 1) {
        throw 'More than one Microsoft Graph User.ReadBasic.All assignment matches the Forge managed identity.'
    }
    if ($matchingAssignments.Count -eq 1) {
        $assignment = $matchingAssignments[0]
        if (-not [string]::Equals([string]$assignment.id, $DirectoryReadAssignmentId, [StringComparison]::OrdinalIgnoreCase)) {
            throw 'The directory assignment ID does not identify the installer-created Forge User.ReadBasic.All grant.'
        }
        $assignmentUri = "$assignmentCollectionUri/$DirectoryReadAssignmentId"
        $null = Invoke-AzJson -Arguments @('rest', '--method', 'DELETE', '--url', $assignmentUri, '--headers', 'Content-Type=application/json')
        $summary.DirectoryPermissionRemoved = $true
    }
    }
}

if ($application) {
    $null = Invoke-AzJson -Arguments @('ad', 'app', 'delete', '--id', $ApplicationClientId)
    $summary.Status = 'Removed'
}
else {
    $summary.Status = 'AlreadyRemoved'
}
$summary
