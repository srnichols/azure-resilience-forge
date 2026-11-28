#Requires -Version 7.4

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulePath = Join-Path $script:RepoRoot 'deploy' 'ForgePrivateIdentity.psm1'
}

Describe 'ForgePrivateIdentity.psm1' {
    It 'defines a passwordless Private-profile bootstrap boundary' {
        $ModulePath | Should -Exist
        $content = Get-Content -LiteralPath $ModulePath -Raw

        $content | Should -Match 'SignedAssertionFromManagedIdentity'
        $content | Should -Match 'platform\.admin'
        $content | Should -Match 'Forge\.Automation'
        $content | Should -Match 'api://AzureADTokenExchange'
        $content | Should -Not -Match 'ClientSecret'
        $content | Should -Not -Match 'credential reset'
        $content | Should -Not -Match '/subscriptions/[0-9a-f]{8}-'
        $content | Should -Match 'Invoke-GraphJson -Method DELETE'
        $content | Should -Match 'ApplicationCreated'
    }

    It 'ships a Forge app-role and managed-identity federation plan without secrets' {
        $module = Import-Module $ModulePath -Force -PassThru
        $definitions = & $module { Get-ForgePrivateIdentityPlan }

        @($definitions.AppRoles).Count | Should -Be 3
        @($definitions.AppRoles | Where-Object Value -EQ 'platform.admin').AllowedMemberTypes | Should -Contain 'User'
        @($definitions.AppRoles | Where-Object Value -EQ 'operator').AllowedMemberTypes | Should -Contain 'User'
        @($definitions.AppRoles | Where-Object Value -EQ 'Forge.Automation').AllowedMemberTypes | Should -Contain 'Application'
        $definitions.DelegatedScope.Value | Should -BeExactly 'access_as_user'
        $definitions.FederatedCredential.Audiences | Should -BeExactly @('api://AzureADTokenExchange')
        $definitions | Should -Not -Match 'secret'

        $createDocument = Build-ForgeApplicationCreateDocument -DisplayName 'Forge test' -OwnershipMarker 'ForgeControlPlane-test'
        $createDocument.tags | Should -Contain 'ForgeControlPlane-test'
        $createDocument.signInAudience | Should -BeExactly 'AzureADMyOrg'
        @($createDocument.appRoles).Count | Should -Be 3
    }

    It 'refuses to adopt an unmarked same-name app without an explicit client ID' {
        $module = Import-Module $ModulePath -Force -PassThru

        & $module {
            Mock Invoke-AzJson {
                param($Arguments, $Body)
                if (($Arguments -join ' ') -match '^ad app list ') {
                    return @([pscustomobject]@{
                            id = 'unmarked-app-object'
                            appId = '44444444-4444-4444-4444-444444444444'
                            displayName = 'Forge private pilot'
                            tags = @()
                        })
                }
                throw "Unexpected az command: $($Arguments -join ' ')"
            }

            {
                Initialize-ForgePrivateIdentity -Options @{
                    TenantId = [guid]::NewGuid().Guid
                    DisplayName = 'Forge private pilot'
                    OwnershipMarker = 'forge-control-plane:subscription:resource-group'
                    ManagedIdentityClientId = [guid]::NewGuid().Guid
                    ManagedIdentityPrincipalId = [guid]::NewGuid().Guid
                    OperatorObjectId = [guid]::NewGuid().Guid
                    GrantDirectoryRead = $false
                } -Confirm:$false
            } | Should -Throw '*ownership marker*'
        }
    }

    It 'allows identity bootstrap before the Container App has a redirect URI' {
        $module = Import-Module $ModulePath -Force -PassThru

        & $module {
            $manifest = Build-ForgeApplicationManifest -Options @{
                Application = [pscustomobject]@{
                    appRoles = @()
                    api = [pscustomobject]@{ oauth2PermissionScopes = @() }
                }
                ClientId = '44444444-4444-4444-4444-444444444444'
                OwnershipMarker = 'ForgeControlPlane-test'
                RedirectUri = ''
                LogoutUri = ''
            }

            $manifest.Contains('web') | Should -BeFalse
            @($manifest.spa.redirectUris).Count | Should -Be 0
            @($manifest.publicClient.redirectUris).Count | Should -Be 0
            $manifest.isFallbackPublicClient | Should -BeFalse
            $manifest.signInAudience | Should -BeExactly 'AzureADMyOrg'
        }
    }

    It 'emits the canonical Forge roles and scopes without replaying Graph read metadata' {
        $module = Import-Module $ModulePath -Force -PassThru

        & $module {
            $manifest = Build-ForgeApplicationManifest -Options @{
                Application = [pscustomobject]@{
                    appRoles = @([pscustomobject]@{
                            id = [guid]::NewGuid().Guid
                            value = 'custom-role'
                            displayName = 'Custom role'
                            description = 'Customer role'
                            allowedMemberTypes = @('User')
                            isEnabled = $true
                            origin = 'Application'
                        })
                    api = [pscustomobject]@{ oauth2PermissionScopes = @([pscustomobject]@{
                                id = [guid]::NewGuid().Guid
                                value = 'custom.scope'
                                type = 'User'
                                isEnabled = $true
                                adminConsentDisplayName = 'Custom scope'
                                adminConsentDescription = 'Custom scope'
                                userConsentDisplayName = 'Custom scope'
                                userConsentDescription = 'Custom scope'
                                origin = 'Application'
                            }) }
                }
                ClientId = '44444444-4444-4444-4444-444444444444'
                OwnershipMarker = 'ForgeControlPlane-test'
                RedirectUri = ''
                LogoutUri = ''
            }

            ($manifest | ConvertTo-Json -Depth 20) | Should -Not -Match '"origin"'
            @($manifest.appRoles).Count | Should -Be 3
            @($manifest.appRoles | Where-Object value -EQ 'custom-role').Count | Should -Be 0
            @($manifest.api.oauth2PermissionScopes).Count | Should -Be 1
            @($manifest.api.oauth2PermissionScopes | Where-Object value -EQ 'custom.scope').Count | Should -Be 0
        }
    }

    It 'refuses an explicit client ID that lacks the deployment ownership marker' {
        $module = Import-Module $ModulePath -Force -PassThru

        & $module {
            Mock Invoke-AzJson {
                param($Arguments, $Body)
                if (($Arguments -join ' ') -match '^ad app list --all') {
                    return @()
                }
                if (($Arguments -join ' ') -match '^ad app show ') {
                    return [pscustomobject]@{
                        id = 'unmarked-object'
                        appId = '44444444-4444-4444-4444-444444444444'
                        tags = @()
                    }
                }
                throw "Unexpected az command: $($Arguments -join ' ')"
            }

            { Resolve-ForgeApplication -Options @{
                    DisplayName = 'Forge private pilot'
                    OwnershipMarker = 'ForgeControlPlane-test'
                    ApplicationClientId = '44444444-4444-4444-4444-444444444444'
                } } | Should -Throw '*ownership marker*'
        }
    }

    It 'refuses an object ID in place of the explicit application client ID' {
        $module = Import-Module $ModulePath -Force -PassThru

        & $module {
            Mock Invoke-AzJson {
                param($Arguments, $Body)
                if (($Arguments -join ' ') -match '^ad app list --all') {
                    return @()
                }
                if (($Arguments -join ' ') -match '^ad app show ') {
                    return [pscustomobject]@{
                        id = 'object-id-shape'
                        appId = [guid]::NewGuid().Guid
                        tags = @('ForgeControlPlane-test')
                    }
                }
                throw "Unexpected az command: $($Arguments -join ' ')"
            }

            {
                Resolve-ForgeApplication -Options @{
                    DisplayName = 'Forge private pilot'
                    OwnershipMarker = 'ForgeControlPlane-test'
                    ApplicationClientId = [guid]::NewGuid().Guid
                }
            } | Should -Throw '*application client ID*'
        }
    }

    It 'refuses a reused marked app that is not already federated to this managed identity' {
        $module = Import-Module $ModulePath -Force -PassThru

        & $module {
            $operatorObjectId = [guid]::NewGuid().Guid
            $clientId = [guid]::NewGuid().Guid
            Mock Invoke-AzJson {
                param($Arguments, $Body)
                $command = $Arguments -join ' '
                if ($command -match '^ad app list --all') {
                    return @([pscustomobject]@{
                            id = 'owned-object'
                            appId = $clientId
                            tags = @('ForgeControlPlane-test')
                        })
                }
                if ($command -match '^ad app show ') {
                    return [pscustomobject]@{
                        id = 'owned-object'
                        appId = $clientId
                        tags = @('ForgeControlPlane-test')
                        passwordCredentials = @()
                        keyCredentials = @()
                        appRoles = @()
                        api = [pscustomobject]@{ oauth2PermissionScopes = @() }
                    }
                }
                if ($command -match '^ad app owner list ') {
                    return @([pscustomobject]@{ id = $operatorObjectId })
                }
                if ($command -match '^ad app federated-credential list ') {
                    return @()
                }
                throw "Unexpected az command: $command"
            }

            {
                Initialize-ForgePrivateIdentity -Options @{
                    TenantId = [guid]::NewGuid().Guid
                    DisplayName = 'Forge private pilot'
                    OwnershipMarker = 'ForgeControlPlane-test'
                    ApplicationClientId = $clientId
                    ManagedIdentityClientId = [guid]::NewGuid().Guid
                    ManagedIdentityPrincipalId = [guid]::NewGuid().Guid
                    OperatorObjectId = $operatorObjectId
                    GrantDirectoryRead = $false
                } -Confirm:$false
            } | Should -Throw '*cannot be adopted safely*'
        }
    }

    It 'finds a renamed app by its exact ownership marker without adopting a same-name app' {
        $module = Import-Module $ModulePath -Force -PassThru

        & $module {
            Mock Invoke-AzJson {
                param($Arguments, $Body)
                if (($Arguments -join ' ') -match '^ad app list --all') {
                    return @([pscustomobject]@{
                            id = 'owned-object'
                            appId = '44444444-4444-4444-4444-444444444444'
                            displayName = 'Renamed Forge deployment'
                            tags = @('ForgeControlPlane-test')
                        })
                }
                throw "Unexpected az command: $($Arguments -join ' ')"
            }

            $application = Resolve-ForgeApplication -Options @{
                DisplayName = 'Original Forge deployment'
                OwnershipMarker = 'ForgeControlPlane-test'
            }

            $application.id | Should -BeExactly 'owned-object'
        }
    }

    It 'refuses a reused app that still carries a long-lived client credential' {
        $module = Import-Module $ModulePath -Force -PassThru

        & $module {
            $application = [pscustomobject]@{
                passwordCredentials = @([pscustomobject]@{ keyId = 'credential' })
                keyCredentials = @()
            }
            { Assert-ForgeApplicationCredentialFree -Application $application } | Should -Throw '*long-lived credential*'
        }
    }

    It 'refuses a non-HTTPS redirect or missing managed identity IDs before calling Azure' {
        $module = Import-Module $ModulePath -Force -PassThru

        & $module {
            $base = @{
                TenantId = [guid]::NewGuid().Guid
                DisplayName = 'Forge private pilot'
                OwnershipMarker = 'ForgeControlPlane-test'
                RedirectUri = 'http://contoso.example/signin-oidc'
                LogoutUri = 'http://contoso.example/'
                ManagedIdentityClientId = [guid]::NewGuid().Guid
                ManagedIdentityPrincipalId = [guid]::NewGuid().Guid
            }
            { Initialize-ForgePrivateIdentity -Options $base -Confirm:$false } | Should -Throw '*HTTPS*'

            $base.RedirectUri = 'https://contoso.example/signin-oidc'
            $base.LogoutUri = 'https://contoso.example/'
            $base.ManagedIdentityPrincipalId = ''
            { Initialize-ForgePrivateIdentity -Options $base -Confirm:$false } | Should -Throw '*ManagedIdentityPrincipalId*'
        }
    }

    It 'recovers an exact role assignment when Graph commits POST without returning an ID' {
        $module = Import-Module $ModulePath -Force -PassThru

        & $module {
            $script:AssignmentListReads = 0
            Mock Get-ForgeGraphItemList {
                $script:AssignmentListReads++
                if ($script:AssignmentListReads -eq 1) {
                    return @()
                }
                return @([pscustomobject]@{
                        id = 'recovered-assignment'
                        principalId = 'principal-id'
                        resourceId = 'resource-id'
                        appRoleId = 'role-id'
                    })
            }
            Mock Invoke-GraphJson { return $null }

            $assignment = Set-ForgeAppRoleAssignment -Options @{
                PrincipalObjectId = 'principal-id'
                PrincipalType = 'ServicePrincipal'
                ResourceServicePrincipalId = 'resource-id'
                AppRoleId = 'role-id'
                Description = 'Recovery proof'
            } -Confirm:$false

            $assignment.Created | Should -BeTrue
            $assignment.AssignmentId | Should -BeExactly 'recovered-assignment'
            $script:AssignmentListReads | Should -Be 2
        }
    }

    It 'removes only the exact newly created role assignment during reused-app rollback' {
        $module = Import-Module $ModulePath -Force -PassThru

        & $module {
            $script:AssignmentRemovalCalls = [System.Collections.Generic.List[string]]::new()
            $assignment = [pscustomobject]@{
                AssignmentId = 'assignment-id'
                PrincipalObjectId = 'principal-id'
                PrincipalType = 'ServicePrincipal'
                ResourceServicePrincipalId = 'resource-id'
                AppRoleId = 'role-id'
            }
            Mock Invoke-GraphJson {
                param($Method, $Uri, $Body)
                $script:AssignmentRemovalCalls.Add("$Method $Uri")
                if ($Method -eq 'GET') {
                    return [pscustomobject]@{
                        id = 'assignment-id'
                        principalId = 'principal-id'
                        resourceId = 'resource-id'
                        appRoleId = 'role-id'
                    }
                }
                return $null
            }

            Remove-ForgePrivateIdentityAssignment -Assignment $assignment -Confirm:$false | Should -BeTrue
            $script:AssignmentRemovalCalls | Should -Contain 'DELETE https://graph.microsoft.com/v1.0/servicePrincipals/principal-id/appRoleAssignments/assignment-id'
        }
    }

    It 'validates a pre-existing Private app and its managed-identity federation without writing' {
        $module = Import-Module $ModulePath -Force -PassThru

        & $module {
            $tenantId = [guid]::NewGuid().Guid
            $clientId = [guid]::NewGuid().Guid
            $managedIdentityPrincipalId = [guid]::NewGuid().Guid
            $operatorObjectId = [guid]::NewGuid().Guid
            $script:ValidationCalls = [System.Collections.Generic.List[string]]::new()
            Mock Invoke-AzJson {
                param($Arguments, $Body)
                $command = $Arguments -join ' '
                $script:ValidationCalls.Add($command)
                if ($command -match '^ad app list --all') {
                    return @([pscustomobject]@{
                            id = 'owned-object'
                            appId = $clientId
                            tags = @('ForgeControlPlane-test')
                        })
                }
                if ($command -match '^ad app show ') {
                    $plan = Get-ForgePrivateIdentityPlan
                    return [pscustomobject]@{
                        id = 'owned-object'
                        appId = $clientId
                        tags = @('ForgeControlPlane-test')
                        passwordCredentials = @()
                        keyCredentials = @()
                        signInAudience = 'AzureADMyOrg'
                        identifierUris = @("api://$clientId")
                        appRoles = @($plan.AppRoles | ForEach-Object {
                                [pscustomobject]@{
                                    id = $_.Id
                                    value = $_.Value
                                    allowedMemberTypes = @($_.AllowedMemberTypes)
                                    isEnabled = $true
                                }
                            })
                        api = [pscustomobject]@{
                            requestedAccessTokenVersion = 2
                            oauth2PermissionScopes = @([pscustomobject]@{
                                id = $plan.DelegatedScope.Id
                                value = $plan.DelegatedScope.Value
                                type = $plan.DelegatedScope.Type
                                isEnabled = $true
                            })
                        }
                        web = [pscustomobject]@{
                            redirectUris = @('https://forge.contoso.example/signin-oidc')
                            logoutUrl = 'https://forge.contoso.example/'
                        }
                    }
                }
                if ($command -match '^ad app owner list ') {
                    return @([pscustomobject]@{ id = $operatorObjectId })
                }
                if ($command -match '^ad app federated-credential list ') {
                    return @([pscustomobject]@{
                            name = 'forge-control-plane-managed-identity'
                            issuer = "https://login.microsoftonline.com/$tenantId/v2.0"
                            subject = $managedIdentityPrincipalId
                            audiences = @('api://AzureADTokenExchange')
                        })
                }
                if ($command -match '^ad sp list ') {
                    return @([pscustomobject]@{
                            id = 'forge-service-principal'
                            appRoleAssignmentRequired = $true
                        })
                }
                throw "Unexpected az command: $command"
            }

            $result = Assert-ForgePrivateIdentityConfiguration -Options @{
                TenantId = $tenantId
                OwnershipMarker = 'ForgeControlPlane-test'
                ApplicationClientId = $clientId
                ManagedIdentityPrincipalId = $managedIdentityPrincipalId
                OperatorObjectId = $operatorObjectId
            }

            $result.Status | Should -BeExactly 'Validated'
            ($script:ValidationCalls -join "`n") | Should -Not -Match 'rest --method (POST|PATCH|DELETE)'
        }
    }

    It 'removes a newly created app when reconciliation fails before returning' {
        $module = Import-Module $ModulePath -Force -PassThru

        & $module {
            $operatorObjectId = [guid]::NewGuid().Guid
            $script:RollbackCalls = [System.Collections.Generic.List[string]]::new()
            Mock Invoke-AzJson {
                param($Arguments, $Body)
                $command = $Arguments -join ' '
                $script:RollbackCalls.Add($command)
                if ($command -match '^ad app list --all') {
                    return @()
                }
                if ($command -match '^ad app list --display-name') {
                    return @()
                }
                if ($command -match '^rest --method POST .*applications .*--body$') {
                    return [pscustomobject]@{
                        id = 'created-object'
                        appId = [guid]::NewGuid().Guid
                        displayName = 'Forge private pilot'
                        tags = @('ForgeControlPlane-test')
                    }
                }
                if ($command -match '^ad app show ') {
                    return [pscustomobject]@{
                        id = 'created-object'
                        appId = $Arguments[-1]
                        displayName = 'Forge private pilot'
                        tags = @('ForgeControlPlane-test')
                        passwordCredentials = @()
                        keyCredentials = @()
                        appRoles = @()
                        api = [pscustomobject]@{ oauth2PermissionScopes = @() }
                    }
                }
                if ($command -match '^ad app owner list ') {
                    return @([pscustomobject]@{ id = $operatorObjectId })
                }
                if ($command -match '^ad app federated-credential list ') {
                    return @()
                }
                if ($command -match '^rest --method PATCH .*applications/created-object') {
                    throw 'manifest patch failed'
                }
                if ($command -match '^rest --method DELETE .*applications/created-object') {
                    return $null
                }
                throw "Unexpected az command: $command"
            }

            {
                Initialize-ForgePrivateIdentity -Options @{
                    TenantId = [guid]::NewGuid().Guid
                    DisplayName = 'Forge private pilot'
                    OwnershipMarker = 'ForgeControlPlane-test'
                    ManagedIdentityClientId = [guid]::NewGuid().Guid
                    ManagedIdentityPrincipalId = [guid]::NewGuid().Guid
                    OperatorObjectId = $operatorObjectId
                    GrantDirectoryRead = $false
                } -Confirm:$false
            } | Should -Throw '*manifest patch failed*'

            ($script:RollbackCalls -join "`n") | Should -Match 'rest --method DELETE .*applications/created-object'
        }
    }

    It 'reconciles the app, federated trust, operator role, and managed-identity directory read' {
        $module = Import-Module $ModulePath -Force -PassThru

        & $module {
            $script:PrivateIdentityCalls = [System.Collections.Generic.List[string]]::new()
            Mock Invoke-AzJson {
                param($Arguments, $Body)
                $command = $Arguments -join ' '
                $script:PrivateIdentityCalls.Add($command)

                if ($command -match '^ad app list --all') {
                    return @()
                }
                if ($command -match '^ad app list --display-name') {
                    return @()
                }
                if ($command -match '^ad app show ') {
                    return [pscustomobject]@{
                        id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
                        appId = '44444444-4444-4444-4444-444444444444'
                        displayName = 'Forge private pilot'
                        tags = @('ForgeControlPlane-test')
                        appRoles = @()
                        api = [pscustomobject]@{ oauth2PermissionScopes = @() }
                    }
                }
                if ($command -match '^ad app owner list ') {
                    return @([pscustomobject]@{ id = '55555555-5555-5555-5555-555555555555' })
                }
                if ($command -match '^rest --method POST --url https://graph.microsoft.com/v1.0/applications ') {
                    return [pscustomobject]@{
                        id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
                        appId = '44444444-4444-4444-4444-444444444444'
                        appRoles = @()
                        api = [pscustomobject]@{ oauth2PermissionScopes = @() }
                    }
                }
                if ($command -match '^ad sp list .*appId eq .ForgeClient') {
                    return @()
                }
                if ($command -match '^ad sp list .*00000003-0000-0000-c000-000000000000') {
                    return @([pscustomobject]@{
                            id = 'graph-service-principal'
                            appId = '00000003-0000-0000-c000-000000000000'
                            appRoles = @([pscustomobject]@{
                                id = '99999999-9999-9999-9999-999999999999'
                                value = 'User.ReadBasic.All'
                                allowedMemberTypes = @('Application')
                            })
                        })
                }
                if ($command -match '^ad sp list ') {
                    return @()
                }
                if ($command -match '^ad sp create ') {
                    return [pscustomobject]@{
                        id = 'forge-service-principal'
                        appId = '44444444-4444-4444-4444-444444444444'
                        appRoleAssignmentRequired = $false
                    }
                }
                if ($command -match '^ad app federated-credential list ') {
                    return @()
                }
                if ($command -match 'appRoleAssignments\?page=2') {
                    return [pscustomobject]@{ value = @([pscustomobject]@{
                        id = 'admin-assignment'
                        resourceId = 'forge-service-principal'
                        appRoleId = 'c5b4c42c-8c4d-4c6c-84c1-cf3c3c1f6c11'
                    }) }
                }
                if ($command -match '^rest --method GET .*?/users/.*/appRoleAssignments') {
                    return [pscustomobject]@{
                        value = @()
                        '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/users/55555555-5555-5555-5555-555555555555/appRoleAssignments?page=2'
                    }
                }
                if ($command -match '^rest --method GET .*?/appRoleAssignments') {
                    return [pscustomobject]@{ value = @() }
                }
                if ($command -match '^rest --method POST .*servicePrincipals/.*/appRoleAssignments') {
                    return [pscustomobject]@{ id = 'directory-assignment' }
                }
                if ($command -match '^rest --method (PATCH|POST|DELETE) ') {
                    return [pscustomobject]@{ id = 'operator-assignment' }
                }
                if ($command -match '^ad app federated-credential create ') {
                    return [pscustomobject]@{ id = 'federated-credential' }
                }
                throw "Unexpected az command: $command"
            }

            $operatorObjectId = '55555555-5555-5555-5555-555555555555'
            $managedIdentityPrincipalId = [guid]::NewGuid().Guid
            $result = Initialize-ForgePrivateIdentity -Options @{
                TenantId = [guid]::NewGuid().Guid
                DisplayName = 'Forge private pilot'
                OwnershipMarker = 'ForgeControlPlane-test'
                RedirectUri = 'https://forge.contoso.example/signin-oidc'
                LogoutUri = 'https://forge.contoso.example/'
                ManagedIdentityClientId = [guid]::NewGuid().Guid
                ManagedIdentityPrincipalId = $managedIdentityPrincipalId
                OperatorObjectId = $operatorObjectId
                OperatorRole = 'operator'
            } -Confirm:$false

            $result.Status | Should -BeExactly 'Reconciled'
            $result.ClientId | Should -BeExactly '44444444-4444-4444-4444-444444444444'
            $result.CredentialSource | Should -BeExactly 'SignedAssertionFromManagedIdentity'
            $result.OperatorRole | Should -BeExactly 'operator'
            $result.ApplicationCreated | Should -BeTrue
            $result.DirectoryReadAssignmentCreated | Should -BeTrue
            $result.DirectoryReadAssignmentId | Should -BeExactly 'directory-assignment'
            ($script:PrivateIdentityCalls -join "`n") | Should -Match 'ad app federated-credential create'
            ($script:PrivateIdentityCalls -join "`n") | Should -Match ([regex]::Escape("/users/$operatorObjectId/appRoleAssignments"))
            ($script:PrivateIdentityCalls -join "`n") | Should -Match 'rest --method POST --url .*/users/.*/appRoleAssignments'
            ($script:PrivateIdentityCalls -join "`n") | Should -Match 'rest --method DELETE --url .*/users/.*/appRoleAssignments/admin-assignment'
            ($script:PrivateIdentityCalls -join "`n") | Should -Match ([regex]::Escape("/servicePrincipals/$managedIdentityPrincipalId/appRoleAssignments"))
            ($script:PrivateIdentityCalls -join "`n") | Should -Not -Match 'credential reset'
        }
    }
}
