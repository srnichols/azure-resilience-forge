#Requires -Version 7.4

Set-StrictMode -Version Latest

$script:GraphBaseUri = 'https://graph.microsoft.com/v1.0'
$script:GraphApplicationId = '00000003-0000-0000-c000-000000000000'
$script:ManagedIdentityCredentialName = 'forge-control-plane-managed-identity'
$script:TokenExchangeAudience = 'api://AzureADTokenExchange'
$script:DirectoryReadAssignmentTagPrefix = 'ForgeDirectoryReadAssignment-'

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
            $Body | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $bodyFile -Encoding utf8NoBOM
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

function Invoke-GraphJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('GET', 'POST', 'PATCH', 'DELETE')]
        [string]$Method,

        [Parameter(Mandatory)]
        [string]$Uri,

        [object]$Body
    )

    $arguments = @('rest', '--method', $Method, '--url', $Uri, '--headers', 'Content-Type=application/json')
    if ($PSBoundParameters.ContainsKey('Body')) {
        return Invoke-AzJson -Arguments ($arguments + @('--body')) -Body $Body
    }
    return Invoke-AzJson -Arguments $arguments
}

function Get-ForgeOrdinalUniqueStringList {
    [CmdletBinding()]
    param([AllowEmptyCollection()][string[]]$Values = @())

    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $items = [System.Collections.Generic.List[string]]::new()
    foreach ($value in $Values) {
        if ($seen.Add([string]$value)) {
            $items.Add([string]$value)
        }
    }
    return @($items)
}

function Get-ForgeGraphItemList {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Uri)

    $items = [System.Collections.Generic.List[object]]::new()
    $nextUri = $Uri
    while (-not [string]::IsNullOrWhiteSpace($nextUri)) {
        $page = Invoke-GraphJson -Method GET -Uri $nextUri
        foreach ($item in @($page.value)) {
            $items.Add($item)
        }
        $nextLink = $page.PSObject.Properties['@odata.nextLink']
        $nextUri = if ($nextLink) { [string]$nextLink.Value } else { '' }
    }
    return @($items)
}

function Get-ForgePrivateIdentityPlan {
    [CmdletBinding()]
    param()

    [pscustomobject]@{
        AppRoles = @(
            [pscustomobject]@{
                Id = 'c5b4c42c-8c4d-4c6c-84c1-cf3c3c1f6c11'
                Value = 'platform.admin'
                DisplayName = 'Forge Platform Administrator'
                Description = 'Full control of one Forge deployment.'
                AllowedMemberTypes = @('User')
            }
            [pscustomobject]@{
                Id = '9e1a52fb-4b1f-4f5e-a4dd-3c1db2f4a9b5'
                Value = 'operator'
                DisplayName = 'Forge Operator'
                Description = 'Read access to Forge data and operations.'
                AllowedMemberTypes = @('User')
            }
            [pscustomobject]@{
                Id = '2d3a0e4c-6c8b-4a17-b8bd-4a7d0f2e1f23'
                Value = 'Forge.Automation'
                DisplayName = 'Forge Automation'
                Description = 'Read-only access for unattended Forge automation.'
                AllowedMemberTypes = @('Application')
            }
        )
        DelegatedScope = [pscustomobject]@{
            Id = 'f23d8c16-2f3d-4dba-8f0a-9e4a4f5c6d17'
            Value = 'access_as_user'
            Type = 'User'
            DisplayName = 'Access Forge as the signed-in user'
            Description = 'Call Forge APIs using the signed-in user context.'
        }
        FederatedCredential = [pscustomobject]@{
            Name = $script:ManagedIdentityCredentialName
            Audiences = @($script:TokenExchangeAudience)
            CredentialType = 'SignedAssertionFromManagedIdentity'
        }
    }
}

function Assert-PrivateIdentityOption {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Options,
        [Parameter(Mandatory)][string]$Name
    )

    if (-not $Options.ContainsKey($Name) -or [string]::IsNullOrWhiteSpace([string]$Options[$Name])) {
        throw "$Name is required for a private identity bootstrap."
    }
}

function Resolve-ForgeOperatorObjectId {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Options)

    $operatorObjectId = if ($Options.ContainsKey('OperatorObjectId')) { [string]$Options.OperatorObjectId } else { '' }
    if ([string]::IsNullOrWhiteSpace($operatorObjectId)) {
        try {
            $operatorObjectId = [string](Invoke-AzJson -Arguments @('ad', 'signed-in-user', 'show')).id
        }
        catch {
            throw 'Could not resolve the signed-in operator. Pass OperatorObjectId for the Private profile.'
        }
    }
    if ($operatorObjectId -notmatch '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$') {
        throw 'OperatorObjectId must be a GUID.'
    }
    return $operatorObjectId
}

function Assert-ForgeApplicationOperatorOwned {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][psobject]$Application,
        [Parameter(Mandatory)][string]$OperatorObjectId
    )

    $owners = @(Invoke-AzJson -Arguments @('ad', 'app', 'owner', 'list', '--id', [string]$Application.appId))
    if (@($owners.id) -notcontains $OperatorObjectId) {
        throw 'The Forge app must be owned by the operator deploying this Private profile.'
    }
}

function Get-SingleObject {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Objects,

        [Parameter(Mandatory)]
        [string]$Description
    )

    if ($Objects.Count -eq 0) {
        return $null
    }
    if ($Objects.Count -ne 1) {
        throw "More than one $Description matched; supply a unique name or application client ID."
    }
    return $Objects[0]
}

function Assert-ForgeApplicationCredentialFree {
    [CmdletBinding()]
    param([Parameter(Mandatory)][psobject]$Application)

    $passwordCount = if ($Application.PSObject.Properties['passwordCredentials']) {
        @($Application.passwordCredentials).Count
    }
    else {
        0
    }
    $keyCount = if ($Application.PSObject.Properties['keyCredentials']) {
        @($Application.keyCredentials).Count
    }
    else {
        0
    }
    if ($passwordCount -gt 0 -or $keyCount -gt 0) {
        throw 'The selected Forge app still carries a long-lived credential. Remove it or use a dedicated passwordless app registration.'
    }
}

function ConvertTo-ForgeWritableApplicationRole {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Role)

    [ordered]@{
        id = [string]$Role.id
        value = [string]$Role.value
        displayName = [string]$Role.displayName
        description = [string]$Role.description
        allowedMemberTypes = @($Role.allowedMemberTypes)
        isEnabled = [bool]$Role.isEnabled
    }
}

function ConvertTo-ForgeWritableDelegatedScope {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Scope)

    [ordered]@{
        id = [string]$Scope.id
        value = [string]$Scope.value
        type = [string]$Scope.type
        isEnabled = [bool]$Scope.isEnabled
        adminConsentDisplayName = [string]$Scope.adminConsentDisplayName
        adminConsentDescription = [string]$Scope.adminConsentDescription
        userConsentDisplayName = [string]$Scope.userConsentDisplayName
        userConsentDescription = [string]$Scope.userConsentDescription
    }
}

function Resolve-ForgeApplicationRoleSet {
    [CmdletBinding()]
    param([AllowEmptyCollection()][object[]]$Existing = @())

    $required = (Get-ForgePrivateIdentityPlan).AppRoles
    $roles = [System.Collections.Generic.List[object]]::new()
    foreach ($existingRole in $Existing) {
        $roles.Add((ConvertTo-ForgeWritableApplicationRole -Role $existingRole))
    }

    foreach ($definition in $required) {
        $existing = $roles | Where-Object { [string]$_.value -ceq [string]$definition.Value } | Select-Object -First 1
        if ($existing) {
            $allowed = @($existing.allowedMemberTypes) | Sort-Object
            $expected = @($definition.AllowedMemberTypes) | Sort-Object
            if (($allowed -join ',') -ne ($expected -join ',')) {
                throw "Existing app role '$($definition.Value)' has incompatible allowed member types."
            }
            continue
        }

        $roles.Add([ordered]@{
            id = $definition.Id
            value = $definition.Value
            displayName = $definition.DisplayName
            description = $definition.Description
            allowedMemberTypes = @($definition.AllowedMemberTypes)
            isEnabled = $true
        })
    }

    return @($roles)
}

function Resolve-ForgeApplication {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Options)

    $ownershipMarker = [string]$Options.OwnershipMarker
    $owned = @(
        Invoke-AzJson -Arguments @('ad', 'app', 'list', '--all') |
            Where-Object { @($_.tags | Where-Object { [string]::Equals([string]$_, $ownershipMarker, [StringComparison]::Ordinal) }).Count -gt 0 }
    )
    if ($owned.Count -gt 1) {
        throw 'More than one Forge app registration carries the expected ownership marker.'
    }

    if ($Options.ContainsKey('ApplicationClientId') -and
        -not [string]::IsNullOrWhiteSpace([string]$Options.ApplicationClientId)) {
        $requested = Invoke-AzJson -Arguments @('ad', 'app', 'show', '--id', [string]$Options.ApplicationClientId)
        if (-not $requested -or
            -not [string]::Equals([string]$requested.appId, [string]$Options.ApplicationClientId, [StringComparison]::OrdinalIgnoreCase)) {
            throw 'The explicit Entra application value must be the application client ID, not an object ID or display name.'
        }
        if (@($requested.tags | Where-Object { [string]::Equals([string]$_, $ownershipMarker, [StringComparison]::Ordinal) }).Count -eq 0) {
            throw 'The explicit application client ID does not carry the expected Forge ownership marker.'
        }
        if ($owned.Count -eq 1 -and [string]$owned[0].id -ne [string]$requested.id) {
            throw 'The explicit application client ID conflicts with another app carrying the expected ownership marker.'
        }
        return $requested
    }

    if ($owned.Count -eq 1) {
        return $owned[0]
    }

    $sameName = @(Invoke-AzJson -Arguments @('ad', 'app', 'list', '--display-name', [string]$Options.DisplayName))
    if ($sameName.Count -gt 0) {
        throw 'A same-name app exists without the expected ownership marker. Use a different EntraApplicationName.'
    }
    return $null
}

function Build-ForgeApplicationCreateDocument {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$DisplayName,
        [Parameter(Mandatory)][string]$OwnershipMarker
    )

    [ordered]@{
        displayName = $DisplayName
        signInAudience = 'AzureADMyOrg'
        tags = @($OwnershipMarker)
        appRoles = @(Resolve-ForgeApplicationRoleSet)
    }
}

function Build-ForgeApplicationManifest {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Options)

    $application = $Options.Application
    $clientId = $Options.ClientId
    $ownershipMarker = $Options.OwnershipMarker
    $redirectUri = $Options.RedirectUri
    $logoutUri = $Options.LogoutUri
    $plan = Get-ForgePrivateIdentityPlan
    $scopes = @([ordered]@{
            id = $plan.DelegatedScope.Id
            value = $plan.DelegatedScope.Value
            type = $plan.DelegatedScope.Type
            isEnabled = $true
            adminConsentDisplayName = $plan.DelegatedScope.DisplayName
            adminConsentDescription = $plan.DelegatedScope.Description
            userConsentDisplayName = $plan.DelegatedScope.DisplayName
            userConsentDescription = $plan.DelegatedScope.Description
        })

    $existingTags = @()
    if ($application.PSObject.Properties['tags']) {
        $existingTags = @($application.tags)
    }
    $tags = @($existingTags | Where-Object { -not [string]::Equals([string]$_, $ownershipMarker, [StringComparison]::Ordinal) }) + $ownershipMarker

    $manifest = [ordered]@{
        signInAudience = 'AzureADMyOrg'
        tags = @(Get-ForgeOrdinalUniqueStringList -Values $tags)
        appRoles = @(Resolve-ForgeApplicationRoleSet)
        identifierUris = @("api://$clientId")
        api = [ordered]@{
            requestedAccessTokenVersion = 2
            oauth2PermissionScopes = @($scopes)
        }
        spa = [ordered]@{ redirectUris = @() }
        publicClient = [ordered]@{ redirectUris = @() }
        isFallbackPublicClient = $false
    }
    $existingWebProperty = $application.PSObject.Properties['web']
    if (-not [string]::IsNullOrWhiteSpace($redirectUri) -and -not [string]::IsNullOrWhiteSpace($logoutUri)) {
        $manifest.web = [ordered]@{
            redirectUris = @($redirectUri)
            logoutUrl = $logoutUri
            implicitGrantSettings = [ordered]@{
                enableAccessTokenIssuance = $false
                enableIdTokenIssuance = $false
            }
        }
    }
    elseif ($existingWebProperty -and $existingWebProperty.Value) {
        $existingWeb = $existingWebProperty.Value
        $webDocument = [ordered]@{
            redirectUris = @($existingWeb.redirectUris)
            implicitGrantSettings = [ordered]@{
                enableAccessTokenIssuance = $false
                enableIdTokenIssuance = $false
            }
        }
        if ($existingWeb.PSObject.Properties['logoutUrl']) {
            $webDocument.logoutUrl = [string]$existingWeb.logoutUrl
        }
        $manifest.web = $webDocument
    }
    $manifest
}

function Assert-ForgeFederatedCredential {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ClientId,
        [Parameter(Mandatory)][hashtable]$Trust
    )

    $existing = @(Invoke-AzJson -Arguments @('ad', 'app', 'federated-credential', 'list', '--id', $ClientId))
    $foreign = @($existing | Where-Object { [string]$_.name -cne $script:ManagedIdentityCredentialName })
    if ($foreign.Count -gt 0) {
        throw 'The Forge app registration already trusts an unrelated federated subject. Use a dedicated -EntraApplicationName.'
    }

    $named = @($existing | Where-Object { [string]$_.name -ceq $script:ManagedIdentityCredentialName })
    if ($named.Count -eq 0) {
        return $false
    }
    if ($named.Count -ne 1) {
        throw "The Forge app has duplicate '$script:ManagedIdentityCredentialName' federated credentials."
    }

    $current = $named[0]
    $audiences = @($current.audiences) -join ','
    $expectedAudiences = @($Trust.audiences) -join ','
    if ([string]$current.issuer -cne [string]$Trust.issuer -or
        -not [string]::Equals([string]$current.subject, [string]$Trust.subject, [StringComparison]::OrdinalIgnoreCase) -or
        $audiences -cne $expectedAudiences) {
        throw 'The existing Forge managed-identity federation does not match this deployment. Reconcile it deliberately before rerunning.'
    }
    return $true
}

function Set-ForgeAppRoleAssignment {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([Parameter(Mandatory)][hashtable]$Options)

    $collection = if ($Options.PrincipalType -eq 'User') { 'users' } else { 'servicePrincipals' }
    $uri = "$script:GraphBaseUri/$collection/$($Options.PrincipalObjectId)/appRoleAssignments"
    $existing = @(Get-ForgeGraphItemList -Uri $uri)
    $assignment = @($existing | Where-Object {
            $_.resourceId -eq $Options.ResourceServicePrincipalId -and $_.appRoleId -eq $Options.AppRoleId
        })
    if ($assignment.Count -gt 0) {
        return [pscustomobject]@{
            Created = $false
            AssignmentId = [string]$assignment[0].id
            PrincipalObjectId = [string]$Options.PrincipalObjectId
            PrincipalType = [string]$Options.PrincipalType
            ResourceServicePrincipalId = [string]$Options.ResourceServicePrincipalId
            AppRoleId = [string]$Options.AppRoleId
        }
    }

    if ($PSCmdlet.ShouldProcess($Options.Description, "Grant app role $($Options.AppRoleId)")) {
        $body = [ordered]@{
            principalId = $Options.PrincipalObjectId
            resourceId = $Options.ResourceServicePrincipalId
            appRoleId = $Options.AppRoleId
        }
        $postFailure = $null
        try {
            $created = Invoke-GraphJson -Method POST -Uri $uri -Body $body
        }
        catch {
            $postFailure = $_
            $created = $null
        }
        $assignmentCancelled = $postFailure -and
            ($postFailure.Exception -is [System.Management.Automation.PipelineStoppedException] -or
                $postFailure.Exception -is [OperationCanceledException])

        $assignmentId = if ($created -and $created.PSObject.Properties['id']) { [string]$created.id } else { '' }
        $rollbackDescriptor = [pscustomobject]@{
            Created = $true
            AssignmentId = $assignmentId
            PrincipalObjectId = [string]$Options.PrincipalObjectId
            PrincipalType = [string]$Options.PrincipalType
            ResourceServicePrincipalId = [string]$Options.ResourceServicePrincipalId
            AppRoleId = [string]$Options.AppRoleId
        }
        $recoveryFailure = $null
        if ([string]::IsNullOrWhiteSpace($assignmentId)) {
            for ($attempt = 1; $attempt -le 3 -and [string]::IsNullOrWhiteSpace($assignmentId); $attempt++) {
                try {
                    $recovered = @(Get-ForgeGraphItemList -Uri $uri | Where-Object {
                            $_.principalId -eq $Options.PrincipalObjectId -and
                            $_.resourceId -eq $Options.ResourceServicePrincipalId -and
                            $_.appRoleId -eq $Options.AppRoleId
                        })
                    if ($recovered.Count -eq 1) {
                        $assignmentId = [string]$recovered[0].id
                        $rollbackDescriptor.AssignmentId = $assignmentId
                        break
                    }
                }
                catch {
                    $recoveryFailure = $_
                }
                if ($attempt -lt 3) {
                    Start-Sleep -Seconds 1
                }
            }
        }
        if ([string]::IsNullOrWhiteSpace($assignmentId) -or $assignmentCancelled) {
            $sourceFailure = if ($recoveryFailure) { $recoveryFailure } elseif ($postFailure) { $postFailure } else { $null }
            $failureMessage = if ($sourceFailure) { $sourceFailure.Exception.Message } else { 'Microsoft Graph did not return an exact application-role assignment ID.' }
            $innerException = if ($sourceFailure) { $sourceFailure.Exception } else { $null }
            $failureException = [InvalidOperationException]::new($failureMessage, $innerException)
            $failureException.Data['ForgeRollbackAssignment'] = $rollbackDescriptor
            throw $failureException
        }

        return $rollbackDescriptor
    }
    return [pscustomobject]@{
        Created = $false
        AssignmentId = $null
        PrincipalObjectId = [string]$Options.PrincipalObjectId
        PrincipalType = [string]$Options.PrincipalType
        ResourceServicePrincipalId = [string]$Options.ResourceServicePrincipalId
        AppRoleId = [string]$Options.AppRoleId
    }
}

function Remove-ForgePrivateIdentityAssignment {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([Parameter(Mandatory)][psobject]$Assignment)

    foreach ($name in @('PrincipalObjectId', 'PrincipalType', 'ResourceServicePrincipalId', 'AppRoleId')) {
        if ([string]::IsNullOrWhiteSpace([string]$Assignment.$name)) {
            throw "The rollback assignment is missing $name."
        }
    }
    if ($Assignment.PrincipalType -notin @('User', 'ServicePrincipal')) {
        throw 'The rollback assignment has an unsupported principal type.'
    }

    $collection = if ($Assignment.PrincipalType -eq 'User') { 'users' } else { 'servicePrincipals' }
    $collectionUri = "$script:GraphBaseUri/$collection/$($Assignment.PrincipalObjectId)/appRoleAssignments"
    $assignmentId = if ($Assignment.PSObject.Properties['AssignmentId']) { [string]$Assignment.AssignmentId } else { '' }
    if ([string]::IsNullOrWhiteSpace($assignmentId)) {
        for ($attempt = 1; $attempt -le 3 -and [string]::IsNullOrWhiteSpace($assignmentId); $attempt++) {
            $assignmentCandidates = @(Get-ForgeGraphItemList -Uri $collectionUri | Where-Object {
                    [string]$_.principalId -eq [string]$Assignment.PrincipalObjectId -and
                    [string]$_.resourceId -eq [string]$Assignment.ResourceServicePrincipalId -and
                    [string]$_.appRoleId -eq [string]$Assignment.AppRoleId
                })
            if ($assignmentCandidates.Count -eq 1) {
                $assignmentId = [string]$assignmentCandidates[0].id
                break
            }
            if ($attempt -lt 3) {
                Start-Sleep -Seconds 1
            }
        }
        if ([string]::IsNullOrWhiteSpace($assignmentId)) {
            throw 'The installer could not identify one exact Private identity role assignment to roll back.'
        }
    }

    $uri = "$collectionUri/$assignmentId"
    $current = Invoke-GraphJson -Method GET -Uri $uri
    if (-not $current -or
        -not [string]::Equals([string]$current.id, $assignmentId, [StringComparison]::OrdinalIgnoreCase) -or
        -not [string]::Equals([string]$current.principalId, [string]$Assignment.PrincipalObjectId, [StringComparison]::OrdinalIgnoreCase) -or
        -not [string]::Equals([string]$current.resourceId, [string]$Assignment.ResourceServicePrincipalId, [StringComparison]::OrdinalIgnoreCase) -or
        -not [string]::Equals([string]$current.appRoleId, [string]$Assignment.AppRoleId, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The rollback assignment ID does not match the exact grant recorded by the installer.'
    }

    if ($PSCmdlet.ShouldProcess($assignmentId, 'Remove exact Private identity role assignment')) {
        $null = Invoke-GraphJson -Method DELETE -Uri $uri
        return $true
    }
    return $false
}

function Get-ForgeDirectoryAssignmentProvenance {
    [CmdletBinding()]
    param([Parameter(Mandatory)][psobject]$Application)

    $tags = if ($Application.PSObject.Properties['tags']) { @($Application.tags) } else { @() }
    $assignmentTags = @($tags | Where-Object { [string]$_.StartsWith($script:DirectoryReadAssignmentTagPrefix, [StringComparison]::Ordinal) })
    if ($assignmentTags.Count -gt 1) {
        throw 'The Forge app carries more than one directory-assignment provenance tag.'
    }
    if ($assignmentTags.Count -eq 0) {
        return $null
    }
    return [string]$assignmentTags[0].Substring($script:DirectoryReadAssignmentTagPrefix.Length)
}

function Restore-ForgePrivateIdentityAssignment {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([Parameter(Mandatory)][psobject]$Assignment)

    $options = @{
        PrincipalObjectId = [string]$Assignment.PrincipalObjectId
        PrincipalType = [string]$Assignment.PrincipalType
        ResourceServicePrincipalId = [string]$Assignment.ResourceServicePrincipalId
        AppRoleId = [string]$Assignment.AppRoleId
        Description = 'Restore Forge operator role after Private deployment rollback'
    }
    Set-ForgeAppRoleAssignment -Options $options -Confirm:$false | Out-Null
}

function Remove-ForgeAppRoleAssignment {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([Parameter(Mandatory)][hashtable]$Options)

    $collection = if ($Options.PrincipalType -eq 'User') { 'users' } else { 'servicePrincipals' }
    $uri = "$script:GraphBaseUri/$collection/$($Options.PrincipalObjectId)/appRoleAssignments"
    $existing = @(Get-ForgeGraphItemList -Uri $uri)
    $assignments = @($existing | Where-Object {
            $_.resourceId -eq $Options.ResourceServicePrincipalId -and $_.appRoleId -eq $Options.AppRoleId
        })
    if ($assignments.Count -eq 0) {
        return $false
    }

    if ($PSCmdlet.ShouldProcess($Options.Description, "Remove app role $($Options.AppRoleId)")) {
        foreach ($assignment in $assignments) {
            $null = Invoke-GraphJson -Method DELETE -Uri "$uri/$($assignment.id)"
        }
        return $true
    }
    return $false
}

function Initialize-ForgePrivateIdentity {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)]
        [hashtable]$Options
    )

    $application = $null
    $applicationCreated = $false
    $rollbackAssignments = [System.Collections.Generic.List[object]]::new()
    $operatorAdminRestore = $null
    trap {
        $failure = $_
        $uncertainApplicationMarker = if ($failure.Exception.Data -and $failure.Exception.Data.Contains('ForgeApplicationOwnershipMarker')) {
            [string]$failure.Exception.Data['ForgeApplicationOwnershipMarker']
        }
        else {
            ''
        }
        if (-not $application -and -not [string]::IsNullOrWhiteSpace($uncertainApplicationMarker)) {
            for ($attempt = 1; $attempt -le 3 -and -not $application; $attempt++) {
                try {
                    $recoveredApplications = @(Invoke-AzJson -Arguments @('ad', 'app', 'list', '--all') | Where-Object {
                            @($_.tags | Where-Object {
                                    [string]::Equals([string]$_, $uncertainApplicationMarker, [StringComparison]::Ordinal)
                                }).Count -gt 0
                        })
                    if ($recoveredApplications.Count -eq 1) {
                        Assert-ForgeApplicationOperatorOwned -Application $recoveredApplications[0] -OperatorObjectId $operatorObjectId
                        $application = $recoveredApplications[0]
                        $applicationCreated = $true
                    }
                }
                catch {
                    Write-Warning "Could not recover the uncertain Forge app for rollback: $($_.Exception.Message)"
                }
                if (-not $application -and $attempt -lt 3) {
                    Start-Sleep -Seconds 1
                }
            }
        }
        $uncertainAssignment = if ($failure.Exception.Data -and $failure.Exception.Data.Contains('ForgeRollbackAssignment')) {
            $failure.Exception.Data['ForgeRollbackAssignment']
        }
        else {
            $null
        }
        if ($uncertainAssignment) {
            $rollbackAssignments.Add($uncertainAssignment)
        }

        $preserveOperatorAssignment = $false
        if (-not $applicationCreated -and $operatorAdminRestore) {
            try {
                Restore-ForgePrivateIdentityAssignment -Assignment $operatorAdminRestore -Confirm:$false
            }
            catch {
                $preserveOperatorAssignment = $true
                Write-Warning "Could not restore the operator admin role after Private identity rollback; the newly assigned operator role will be preserved. $($_.Exception.Message)"
            }
        }

        $preserveApplication = $false
        foreach ($assignment in $rollbackAssignments) {
            if ($preserveOperatorAssignment -and $assignment.PrincipalType -eq 'User') {
                continue
            }
            try {
                $null = Remove-ForgePrivateIdentityAssignment -Assignment $assignment -Confirm:$false
            }
            catch {
                Write-Warning "Could not remove a Private identity role assignment during rollback: $($_.Exception.Message)"
                if ($assignment.PrincipalType -eq 'ServicePrincipal') {
                    $preserveApplication = $true
                }
            }
        }
        if ($applicationCreated -and $application -and $application.PSObject.Properties['id'] -and -not $preserveApplication) {
            $applicationObjectId = [string]$application.id
            $applicationCreated = $false
            try {
                $null = Invoke-GraphJson -Method DELETE -Uri "$script:GraphBaseUri/applications/$applicationObjectId"
            }
            catch {
                Write-Warning "Could not remove newly created Forge app '$applicationObjectId': $($_.Exception.Message)"
            }
        }
        elseif ($applicationCreated -and $preserveApplication) {
            Write-Warning "Private app '$($application.appId)' is retained as the recovery anchor because its managed-identity Graph permission could not be revoked."
        }
        throw $failure
    }

    foreach ($name in @('TenantId', 'DisplayName', 'OwnershipMarker', 'ManagedIdentityClientId', 'ManagedIdentityPrincipalId')) {
        Assert-PrivateIdentityOption -Options $Options -Name $name
    }
    if ($Options.ContainsKey('ApplicationClientId') -and
        [string]$Options.ApplicationClientId -notmatch '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$') {
        throw 'ApplicationClientId must be a GUID.'
    }

    foreach ($name in @('TenantId', 'ManagedIdentityClientId', 'ManagedIdentityPrincipalId')) {
        if ([string]$Options[$name] -notmatch '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$') {
            throw "$name must be a GUID."
        }
    }

    $redirectText = if ($Options.ContainsKey('RedirectUri')) { [string]$Options.RedirectUri } else { '' }
    $logoutText = if ($Options.ContainsKey('LogoutUri')) { [string]$Options.LogoutUri } else { '' }
    if (($redirectText.Length -eq 0) -ne ($logoutText.Length -eq 0)) {
        throw 'RedirectUri and LogoutUri must be supplied together.'
    }

    $redirectUri = $null
    $logoutUri = $null
    if (-not [string]::IsNullOrWhiteSpace($redirectText)) {
        $redirectUri = [uri]::new($redirectText)
        $logoutUri = [uri]::new($logoutText)
        if (-not $redirectUri.IsAbsoluteUri -or $redirectUri.Scheme -ne 'https' -or
            -not $logoutUri.IsAbsoluteUri -or $logoutUri.Scheme -ne 'https') {
            throw 'RedirectUri and LogoutUri must be absolute HTTPS URLs.'
        }
    }

    $operatorObjectId = Resolve-ForgeOperatorObjectId -Options $Options

    $grantDirectoryRead = -not ($Options.ContainsKey('GrantDirectoryRead') -and -not [bool]$Options.GrantDirectoryRead)
    $graphServicePrincipal = $null
    $graphRole = @()
    if ($grantDirectoryRead) {
        $graphServicePrincipal = Get-SingleObject -Objects @(Invoke-AzJson -Arguments @(
                'ad', 'sp', 'list', '--filter', "appId eq '$script:GraphApplicationId'"
            )) -Description 'Microsoft Graph service principal'
        if (-not $graphServicePrincipal) {
            throw 'The Microsoft Graph service principal is unavailable in this tenant.'
        }
        $graphRole = @($graphServicePrincipal.appRoles | Where-Object {
                [string]$_.value -ceq 'User.ReadBasic.All' -and
                @($_.allowedMemberTypes | Where-Object { [string]$_ -ceq 'Application' }).Count -gt 0
            })
        if ($graphRole.Count -ne 1) {
            throw 'Microsoft Graph does not expose the expected User.ReadBasic.All application role.'
        }
    }

    $application = Resolve-ForgeApplication -Options $Options
    if (-not $application) {
        if (-not $PSCmdlet.ShouldProcess([string]$Options.DisplayName, 'Create Forge app registration')) {
            return [pscustomobject]@{ Status = 'Preview' }
        }
        $createDocument = Build-ForgeApplicationCreateDocument `
            -DisplayName ([string]$Options.DisplayName) `
            -OwnershipMarker ([string]$Options.OwnershipMarker)
        $createFailure = $null
        try {
            $application = Invoke-GraphJson -Method POST -Uri "$script:GraphBaseUri/applications" -Body $createDocument
        }
        catch {
            $createFailure = $_
            $application = $null
        }
        $applicationCreateCancelled = $createFailure -and
            ($createFailure.Exception -is [System.Management.Automation.PipelineStoppedException] -or
                $createFailure.Exception -is [OperationCanceledException])

        $applicationRecoveryFailure = $null
        if (-not $application) {
            for ($attempt = 1; $attempt -le 3 -and -not $application; $attempt++) {
                try {
                    $recoveredApplications = @(Invoke-AzJson -Arguments @('ad', 'app', 'list', '--all') | Where-Object {
                            @($_.tags | Where-Object {
                                    [string]::Equals([string]$_, [string]$Options.OwnershipMarker, [StringComparison]::Ordinal)
                                }).Count -gt 0
                        })
                    if ($recoveredApplications.Count -gt 1) {
                        throw 'More than one Forge app appeared while recovering the application creation response.'
                    }
                    if ($recoveredApplications.Count -eq 1) {
                        $application = $recoveredApplications[0]
                        break
                    }
                }
                catch {
                    $applicationRecoveryFailure = $_
                }
                if ($attempt -lt 3) {
                    Start-Sleep -Seconds 1
                }
            }
        }
        if (-not $application) {
            $sourceFailure = if ($applicationRecoveryFailure) { $applicationRecoveryFailure } elseif ($createFailure) { $createFailure } else { $null }
            $failureMessage = if ($sourceFailure) { $sourceFailure.Exception.Message } else { 'Microsoft Graph did not return or expose the newly created Forge app registration.' }
            $innerException = if ($sourceFailure) { $sourceFailure.Exception } else { $null }
            $failureException = [InvalidOperationException]::new($failureMessage, $innerException)
            $failureException.Data['ForgeApplicationOwnershipMarker'] = [string]$Options.OwnershipMarker
            throw $failureException
        }
        $applicationCreated = $true
        if ($applicationCreateCancelled) {
            throw $createFailure
        }
    }

    $clientId = [string]$application.appId
    if ([string]::IsNullOrWhiteSpace($clientId)) {
        throw 'The Forge app registration did not return an application client ID.'
    }
    $application = Invoke-AzJson -Arguments @('ad', 'app', 'show', '--id', $clientId)
    Assert-ForgeApplicationCredentialFree -Application $application
    Assert-ForgeApplicationOperatorOwned -Application $application -OperatorObjectId $operatorObjectId
    $applicationObjectId = [string]$application.id
    $credential = @{
        name = $script:ManagedIdentityCredentialName
        issuer = "https://login.microsoftonline.com/$($Options.TenantId)/v2.0"
        subject = [string]$Options.ManagedIdentityPrincipalId
        audiences = @($script:TokenExchangeAudience)
        description = 'Forge control plane user-assigned managed identity'
    }
    $needsFederatedCredential = -not (Assert-ForgeFederatedCredential -ClientId $clientId -Trust $credential)
    if (-not $applicationCreated -and $needsFederatedCredential) {
        throw 'A reused Forge app is not already federated to this deployment managed identity and cannot be adopted safely.'
    }
    $manifest = Build-ForgeApplicationManifest -Options @{
        Application = $application
        ClientId = $clientId
        OwnershipMarker = [string]$Options.OwnershipMarker
        RedirectUri = if ($redirectUri) { $redirectUri.AbsoluteUri } else { '' }
        LogoutUri = if ($logoutUri) { $logoutUri.AbsoluteUri } else { '' }
    }

    if ($PSCmdlet.ShouldProcess([string]$Options.DisplayName, 'Configure Forge app roles and OIDC endpoints')) {
        $null = Invoke-GraphJson -Method PATCH -Uri "$script:GraphBaseUri/applications/$applicationObjectId" -Body $manifest
    }

    $servicePrincipal = Get-SingleObject -Objects @(Invoke-AzJson -Arguments @(
            'ad', 'sp', 'list', '--filter', "appId eq '$clientId'"
        )) -Description 'Forge service principal'
    if (-not $servicePrincipal -and $PSCmdlet.ShouldProcess([string]$Options.DisplayName, 'Create Forge service principal')) {
        $servicePrincipal = Invoke-AzJson -Arguments @('ad', 'sp', 'create', '--id', $clientId)
    }
    if (-not $servicePrincipal) {
        return [pscustomobject]@{ Status = 'Preview'; ClientId = $clientId }
    }

    if ($servicePrincipal.appRoleAssignmentRequired -ne $true -and
        $PSCmdlet.ShouldProcess([string]$Options.DisplayName, 'Require an assigned Forge role')) {
        $null = Invoke-GraphJson -Method PATCH -Uri "$script:GraphBaseUri/servicePrincipals/$($servicePrincipal.id)" -Body @{
            appRoleAssignmentRequired = $true
        }
    }

    if ($needsFederatedCredential -and
        $PSCmdlet.ShouldProcess([string]$Options.DisplayName, 'Federate the Forge app with its managed identity')) {
        $null = Invoke-AzJson -Arguments @('ad', 'app', 'federated-credential', 'create', '--id', $clientId, '--parameters') -Body $credential
    }

    $roleMap = @{}
    foreach ($role in $manifest.appRoles) {
        $roleMap[[string]$role.value] = [string]$role.id
    }
    $operatorRole = if ($Options.ContainsKey('OperatorRole')) { [string]$Options.OperatorRole } else { 'platform.admin' }
    if ($operatorRole -notin @('platform.admin', 'operator')) {
        throw "OperatorRole must be 'platform.admin' or 'operator'."
    }
    $operatorAssignment = Set-ForgeAppRoleAssignment -Options @{
        PrincipalObjectId = $operatorObjectId
        PrincipalType = 'User'
        ResourceServicePrincipalId = [string]$servicePrincipal.id
        AppRoleId = $roleMap[$operatorRole]
        Description = "Forge operator $operatorObjectId"
    } -Confirm:$false
    if ($operatorAssignment.Created) {
        $rollbackAssignments.Add($operatorAssignment)
        if ([string]::IsNullOrWhiteSpace([string]$operatorAssignment.AssignmentId)) {
            throw 'Microsoft Graph did not return the operator role assignment ID needed for exact cleanup.'
        }
    }
    $operatorAdminRemoved = $false
    if ($operatorRole -eq 'operator') {
        $adminRoleOptions = @{
            PrincipalObjectId = $operatorObjectId
            PrincipalType = 'User'
            ResourceServicePrincipalId = [string]$servicePrincipal.id
            AppRoleId = $roleMap['platform.admin']
            Description = "Forge operator $operatorObjectId"
        }
        $adminAssignments = @(Get-ForgeGraphItemList -Uri "$script:GraphBaseUri/users/$operatorObjectId/appRoleAssignments" |
                Where-Object {
                    [string]$_.resourceId -eq $adminRoleOptions.ResourceServicePrincipalId -and
                    [string]$_.appRoleId -eq $adminRoleOptions.AppRoleId
                })
        if ($adminAssignments.Count -gt 0) {
            $operatorAdminRestore = [pscustomobject]@{
                PrincipalObjectId = $operatorObjectId
                PrincipalType = 'User'
                ResourceServicePrincipalId = [string]$servicePrincipal.id
                AppRoleId = $roleMap['platform.admin']
            }
        }
        $operatorAdminRemoved = Remove-ForgeAppRoleAssignment -Options $adminRoleOptions -Confirm:$false
    }

    $directoryAssignment = [pscustomobject]@{ Created = $false; AssignmentId = $null }
    $managedDirectoryAssignmentId = $null
    if ($grantDirectoryRead) {
        $directoryAssignment = Set-ForgeAppRoleAssignment -Options @{
            PrincipalObjectId = [string]$Options.ManagedIdentityPrincipalId
            PrincipalType = 'ServicePrincipal'
            ResourceServicePrincipalId = [string]$graphServicePrincipal.id
            AppRoleId = [string]$graphRole[0].id
            Description = 'Forge control-plane managed identity'
        } -Confirm:$false
        if ([string]::IsNullOrWhiteSpace([string]$directoryAssignment.AssignmentId)) {
            throw 'Microsoft Graph did not return the directory role assignment ID needed for exact cleanup.'
        }
        if ($directoryAssignment.Created) {
            $rollbackAssignments.Add($directoryAssignment)
            $managedDirectoryAssignmentId = [string]$directoryAssignment.AssignmentId
            $provenanceTags = @($manifest.tags | Where-Object {
                    -not [string]$_.StartsWith($script:DirectoryReadAssignmentTagPrefix, [StringComparison]::Ordinal)
                }) + "$script:DirectoryReadAssignmentTagPrefix$managedDirectoryAssignmentId"
            $null = Invoke-GraphJson -Method PATCH -Uri "$script:GraphBaseUri/applications/$applicationObjectId" -Body @{
                tags = @(Get-ForgeOrdinalUniqueStringList -Values $provenanceTags)
            }
        }
        else {
            $provenanceId = Get-ForgeDirectoryAssignmentProvenance -Application $application
            if ([string]::IsNullOrWhiteSpace($provenanceId) -or
                -not [string]::Equals($provenanceId, [string]$directoryAssignment.AssignmentId, [StringComparison]::OrdinalIgnoreCase)) {
                throw 'The existing Microsoft Graph directory grant lacks matching Forge ownership provenance; use -SkipDirectoryPermissionGrant or remove it deliberately.'
            }
            $managedDirectoryAssignmentId = [string]$directoryAssignment.AssignmentId
        }
    }
    elseif ($application.PSObject.Properties['tags']) {
        $managedDirectoryAssignmentId = Get-ForgeDirectoryAssignmentProvenance -Application $application
    }

    [pscustomobject]@{
        Status = 'Reconciled'
        TenantId = [string]$Options.TenantId
        ClientId = $clientId
        ApplicationObjectId = $applicationObjectId
        ApplicationCreated = [bool]$applicationCreated
        ServicePrincipalObjectId = [string]$servicePrincipal.id
        RedirectUri = if ($redirectUri) { $redirectUri.AbsoluteUri } else { $null }
        OperatorObjectId = $operatorObjectId
        OperatorRole = $operatorRole
        OperatorAssignmentCreated = [bool]$operatorAssignment.Created
        OperatorAssignment = if ($operatorAssignment.Created) { $operatorAssignment } else { $null }
        OperatorAdminAssignmentRemoved = [bool]$operatorAdminRemoved
        OperatorAdminAssignmentRestore = $operatorAdminRestore
        DirectoryReadAssignmentCreated = [bool]$directoryAssignment.Created
        DirectoryReadAssignmentId = $managedDirectoryAssignmentId
        DirectoryReadAssignment = if ($directoryAssignment.Created) { $directoryAssignment } else { $null }
        CredentialSource = 'SignedAssertionFromManagedIdentity'
    }
}

function Assert-ForgeApplicationManifest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][psobject]$Application,
        [Parameter(Mandatory)][string]$ClientId,
        [string]$ExpectedRedirectUri = '',
        [string]$ExpectedLogoutUri = ''
    )

    $plan = Get-ForgePrivateIdentityPlan
    $signInAudience = if ($Application.PSObject.Properties['signInAudience']) { [string]$Application.signInAudience } else { '' }
    $identifierUris = if ($Application.PSObject.Properties['identifierUris']) { @($Application.identifierUris) } else { @() }
    $appRoles = if ($Application.PSObject.Properties['appRoles']) { @($Application.appRoles) } else { @() }
    if ($signInAudience -cne 'AzureADMyOrg') {
        throw 'The Forge app must be single-tenant.'
    }
    $expectedIdentifierUri = "api://$ClientId"
    if (@($identifierUris).Count -ne 1 -or @($identifierUris)[0] -cne $expectedIdentifierUri) {
        throw "The Forge app must expose only identifier URI '$expectedIdentifierUri'."
    }

    if (@($appRoles).Count -ne @($plan.AppRoles).Count) {
        throw 'The Forge app must contain only the canonical Forge app-role set.'
    }
    foreach ($requiredRole in $plan.AppRoles) {
        $roleCandidates = @($appRoles | Where-Object { [string]$_.value -ceq [string]$requiredRole.Value })
        if ($roleCandidates.Count -ne 1 -or
            -not [string]::Equals([string]$roleCandidates[0].id, [string]$requiredRole.Id, [StringComparison]::OrdinalIgnoreCase) -or
            (@($roleCandidates[0].allowedMemberTypes | Sort-Object) -join ',') -ne (@($requiredRole.AllowedMemberTypes | Sort-Object) -join ',') -or
            -not [bool]$roleCandidates[0].isEnabled) {
            throw "The Forge app is missing the required '$($requiredRole.Value)' app role."
        }
    }

    $apiProperty = $Application.PSObject.Properties['api']
    $requestedAccessTokenVersion = if ($apiProperty -and $apiProperty.Value -and
        $apiProperty.Value.PSObject.Properties['requestedAccessTokenVersion']) {
        [int]$apiProperty.Value.requestedAccessTokenVersion
    }
    else {
        0
    }
    if ($requestedAccessTokenVersion -ne 2) {
        throw 'The Forge API must request access token version 2.'
    }
    $scopes = if ($apiProperty -and $apiProperty.Value) {
        @($apiProperty.Value.oauth2PermissionScopes)
    }
    else {
        @()
    }
    $scope = @($scopes | Where-Object { [string]$_.value -ceq [string]$plan.DelegatedScope.Value })
    if (@($scopes).Count -ne 1 -or $scope.Count -ne 1 -or
        -not [string]::Equals([string]$scope[0].id, [string]$plan.DelegatedScope.Id, [StringComparison]::OrdinalIgnoreCase) -or
        [string]$scope[0].type -cne [string]$plan.DelegatedScope.Type -or
        -not [bool]$scope[0].isEnabled) {
        throw "The Forge app is missing the required '$($plan.DelegatedScope.Value)' delegated scope."
    }

    $spaProperty = $Application.PSObject.Properties['spa']
    $spaRedirectUris = if ($spaProperty -and $spaProperty.Value) { @($spaProperty.Value.redirectUris) } else { @() }
    $publicClientProperty = $Application.PSObject.Properties['publicClient']
    $publicRedirectUris = if ($publicClientProperty -and $publicClientProperty.Value) { @($publicClientProperty.Value.redirectUris) } else { @() }
    $fallbackPublicClient = if ($Application.PSObject.Properties['isFallbackPublicClient']) { [bool]$Application.isFallbackPublicClient } else { $false }
    if (@($spaRedirectUris).Count -ne 0 -or @($publicRedirectUris).Count -ne 0 -or $fallbackPublicClient) {
        throw 'The Forge app must not expose SPA, public-client, or fallback-public-client endpoints.'
    }

    $webProperty = $Application.PSObject.Properties['web']
    $redirectUris = if ($webProperty -and $webProperty.Value) { @($webProperty.Value.redirectUris) } else { @() }
    $logoutUri = if ($webProperty -and $webProperty.Value) { [string]$webProperty.Value.logoutUrl } else { '' }
    $implicitGrantProperty = if ($webProperty -and $webProperty.Value) { $webProperty.Value.PSObject.Properties['implicitGrantSettings'] } else { $null }
    $implicitAccessToken = if ($implicitGrantProperty -and $implicitGrantProperty.Value) { [bool]$implicitGrantProperty.Value.enableAccessTokenIssuance } else { $false }
    $implicitIdToken = if ($implicitGrantProperty -and $implicitGrantProperty.Value) { [bool]$implicitGrantProperty.Value.enableIdTokenIssuance } else { $false }
    if ($implicitAccessToken -or $implicitIdToken) {
        throw 'The Forge web app must not enable implicit token issuance.'
    }
    if ([string]::IsNullOrWhiteSpace($ExpectedRedirectUri) -or [string]::IsNullOrWhiteSpace($ExpectedLogoutUri)) {
        if (@($redirectUris).Count -ne 1 -or [string]::IsNullOrWhiteSpace($logoutUri)) {
            throw 'The Forge app must have one OIDC redirect and one logout endpoint.'
        }
    }
    elseif (@($redirectUris).Count -ne 1 -or @($redirectUris)[0] -cne $ExpectedRedirectUri -or
        -not [string]::Equals($logoutUri, $ExpectedLogoutUri, [StringComparison]::Ordinal)) {
        throw 'The Forge app OIDC endpoints do not exactly match the deployed Container App.'
    }
}

function Assert-ForgePrivateIdentityConfiguration {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Options)

    foreach ($name in @('TenantId', 'OwnershipMarker', 'ApplicationClientId', 'ManagedIdentityPrincipalId')) {
        Assert-PrivateIdentityOption -Options $Options -Name $name
    }

    $application = Resolve-ForgeApplication -Options $Options
    if (-not $application) {
        throw 'The explicit Forge app registration was not found for this deployment.'
    }
    Assert-ForgeApplicationCredentialFree -Application $application
    $operatorObjectId = Resolve-ForgeOperatorObjectId -Options $Options
    Assert-ForgeApplicationOperatorOwned -Application $application -OperatorObjectId $operatorObjectId

    $clientId = [string]$application.appId
    $expectedRedirectUri = if ($Options.ContainsKey('ExpectedRedirectUri')) { [string]$Options.ExpectedRedirectUri } else { '' }
    $expectedLogoutUri = if ($Options.ContainsKey('ExpectedLogoutUri')) { [string]$Options.ExpectedLogoutUri } else { '' }
    Assert-ForgeApplicationManifest `
        -Application $application `
        -ClientId $clientId `
        -ExpectedRedirectUri $expectedRedirectUri `
        -ExpectedLogoutUri $expectedLogoutUri
    $credential = @{
        issuer = "https://login.microsoftonline.com/$($Options.TenantId)/v2.0"
        subject = [string]$Options.ManagedIdentityPrincipalId
        audiences = @($script:TokenExchangeAudience)
    }
    if (-not (Assert-ForgeFederatedCredential -ClientId $clientId -Trust $credential)) {
        throw 'The Forge app is missing its managed-identity federated credential. Run -BootstrapPrivateIdentity or reconcile it deliberately.'
    }

    $servicePrincipal = Get-SingleObject -Objects @(Invoke-AzJson -Arguments @(
            'ad', 'sp', 'list', '--filter', "appId eq '$clientId'"
        )) -Description 'Forge service principal'
    if (-not $servicePrincipal) {
        throw 'The Forge app registration has no service principal in the deployment tenant.'
    }
    if ($servicePrincipal.appRoleAssignmentRequired -ne $true) {
        throw 'The Forge service principal does not require an assigned Forge role.'
    }

    [pscustomobject]@{
        Status = 'Validated'
        TenantId = [string]$Options.TenantId
        ClientId = $clientId
        ApplicationObjectId = [string]$application.id
        ApplicationCreated = $false
        ServicePrincipalObjectId = [string]$servicePrincipal.id
        OperatorRole = $null
        CredentialSource = 'SignedAssertionFromManagedIdentity'
    }
}

Export-ModuleMember -Function Get-ForgePrivateIdentityPlan, Build-ForgeApplicationCreateDocument, Assert-ForgeApplicationCredentialFree, Resolve-ForgeApplication, Initialize-ForgePrivateIdentity, Assert-ForgePrivateIdentityConfiguration, Remove-ForgePrivateIdentityAssignment, Restore-ForgePrivateIdentityAssignment
