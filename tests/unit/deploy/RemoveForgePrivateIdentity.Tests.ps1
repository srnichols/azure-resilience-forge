#Requires -Version 7.4

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ScriptPath = Join-Path $script:RepoRoot 'deploy' 'Remove-ForgePrivateIdentity.ps1'
}

Describe 'Remove-ForgePrivateIdentity.ps1' {
    It 'requires an exact app ID and Forge ownership marker' {
        $ScriptPath | Should -Exist
        $content = Get-Content -LiteralPath $ScriptPath -Raw

        $content | Should -Match '\[Parameter\(Mandatory\)\][\s\S]*\$ApplicationClientId'
        $content | Should -Match '\[Parameter\(Mandatory\)\][\s\S]*\$OwnershipMarker'
        $content | Should -Match "Invoke-AzJson -Arguments @\('ad', 'app', 'delete'"
        $content | Should -Not -Match 'ad app list --display-name'
    }

    It 'previews deletion and performs no Entra mutation under WhatIf' {
        $global:ForgeIdentityRemovalCalls = [System.Collections.Generic.List[string]]::new()
        $applicationClientId = [guid]::NewGuid().Guid
        $tenantId = [guid]::NewGuid().Guid

        function az {
            $arguments = [string[]]@($args)
            $global:LASTEXITCODE = 0
            $global:ForgeIdentityRemovalCalls.Add($arguments -join ' ')
            if ($arguments[0] -eq 'account' -and $arguments[1] -eq 'show') {
                $tenantId
                return
            }
            if ($arguments[0] -eq 'ad' -and $arguments[1] -eq 'app' -and $arguments[2] -eq 'list') {
                '{"id":"app-object","appId":"' + $applicationClientId + '","displayName":"Forge test","tags":["ForgeControlPlane-test"]}'
                return
            }
            if ($arguments[0] -eq 'ad' -and $arguments[1] -eq 'app' -and $arguments[2] -eq 'federated-credential') {
                '[{"name":"forge-control-plane-managed-identity","issuer":"https://login.microsoftonline.com/' + $tenantId + '/v2.0","subject":"' + $global:ForgeIdentityManagedPrincipalId + '","audiences":["api://AzureADTokenExchange"]}]'
                return
            }
        }

        try {
            $managedIdentityPrincipalId = [guid]::NewGuid().Guid
            $global:ForgeIdentityManagedPrincipalId = $managedIdentityPrincipalId
            $result = & $ScriptPath `
                -TenantId $tenantId `
                -ApplicationClientId $applicationClientId `
                -OwnershipMarker 'ForgeControlPlane-test' `
                -ManagedIdentityPrincipalId $managedIdentityPrincipalId `
                -SkipDirectoryPermissionCleanup `
                -WhatIf `
                -Confirm:$false

            $result.Status | Should -BeExactly 'Preview'
            ($global:ForgeIdentityRemovalCalls -join "`n") | Should -Not -Match 'ad app delete'
        }
        finally {
            Remove-Item -Path Function:az -ErrorAction SilentlyContinue
            Remove-Variable -Name ForgeIdentityRemovalCalls -Scope Global -ErrorAction SilentlyContinue
        }
    }

    It 'returns AlreadyRemoved when the exact app has already been deleted' {
        $global:ForgeIdentityRemovalCalls = [System.Collections.Generic.List[string]]::new()
        $applicationClientId = [guid]::NewGuid().Guid
        $tenantId = [guid]::NewGuid().Guid

        function az {
            $arguments = [string[]]@($args)
            $global:LASTEXITCODE = 0
            $global:ForgeIdentityRemovalCalls.Add($arguments -join ' ')
            if ($arguments[0] -eq 'account' -and $arguments[1] -eq 'show') {
                $tenantId
                return
            }
            if ($arguments[0] -eq 'ad' -and $arguments[1] -eq 'app' -and $arguments[2] -eq 'list') {
                '[]'
                return
            }
        }

        try {
            $result = & $ScriptPath `
                -TenantId $tenantId `
                -ApplicationClientId $applicationClientId `
                -OwnershipMarker 'ForgeControlPlane-test' `
                -ManagedIdentityPrincipalId ([guid]::NewGuid().Guid) `
                -SkipDirectoryPermissionCleanup `
                -Confirm:$false

            $result.Status | Should -BeExactly 'AlreadyRemoved'
            ($global:ForgeIdentityRemovalCalls -join "`n") | Should -Not -Match 'ad app delete|rest --method (DELETE|POST|PATCH)'
        }
        finally {
            Remove-Item -Path Function:az -ErrorAction SilentlyContinue
            Remove-Variable -Name ForgeIdentityRemovalCalls -Scope Global -ErrorAction SilentlyContinue
        }
    }

    It 'returns AlreadyRemoved when the app and managed-identity service principal are both gone' {
        $global:ForgeIdentityRemovalCalls = [System.Collections.Generic.List[string]]::new()
        $applicationClientId = [guid]::NewGuid().Guid
        $tenantId = [guid]::NewGuid().Guid
        $managedIdentityPrincipalId = [guid]::NewGuid().Guid

        function az {
            $arguments = [string[]]@($args)
            $global:LASTEXITCODE = 0
            $global:ForgeIdentityRemovalCalls.Add($arguments -join ' ')
            $command = $arguments -join ' '
            if ($command -match '^account show ') {
                $tenantId
                return
            }
            if ($command -match '^ad app list --filter ') {
                '[]'
                return
            }
            if ($command -match '^ad sp list --filter id eq ') {
                '[]'
                return
            }
        }

        try {
            $result = & $ScriptPath `
                -TenantId $tenantId `
                -ApplicationClientId $applicationClientId `
                -OwnershipMarker 'ForgeControlPlane-test' `
                -ManagedIdentityPrincipalId $managedIdentityPrincipalId `
                -DirectoryReadAssignmentId 'already-removed' `
                -Confirm:$false

            $result.Status | Should -BeExactly 'AlreadyRemoved'
            ($global:ForgeIdentityRemovalCalls -join "`n") | Should -Not -Match 'rest --method'
            ($global:ForgeIdentityRemovalCalls -join "`n") | Should -Not -Match 'ad app delete'
        }
        finally {
            Remove-Item -Path Function:az -ErrorAction SilentlyContinue
            Remove-Variable -Name ForgeIdentityRemovalCalls -Scope Global -ErrorAction SilentlyContinue
        }
    }

    It 'removes only the exact installer-created managed-identity Graph assignment before deleting the app' {
        $global:ForgeIdentityRemovalCalls = [System.Collections.Generic.List[string]]::new()
        $applicationClientId = [guid]::NewGuid().Guid
        $tenantId = [guid]::NewGuid().Guid
        $managedIdentityPrincipalId = [guid]::NewGuid().Guid

        function az {
            $arguments = [string[]]@($args)
            $global:LASTEXITCODE = 0
            $command = $arguments -join ' '
            $global:ForgeIdentityRemovalCalls.Add($command)

            if ($arguments[0] -eq 'account' -and $arguments[1] -eq 'show') {
                $tenantId
                return
            }
            if ($command -match '^ad app list --filter ') {
                '{"id":"app-object","appId":"' + $applicationClientId + '","displayName":"Forge test","tags":["ForgeControlPlane-test","ForgeDirectoryReadAssignment-permission-assignment"]}'
                return
            }
            if ($command -match '^ad app federated-credential list ') {
                '[{"name":"forge-control-plane-managed-identity","issuer":"https://login.microsoftonline.com/' + $tenantId + '/v2.0","subject":"' + $managedIdentityPrincipalId + '","audiences":["api://AzureADTokenExchange"]}]'
                return
            }
            if ($command -match '^ad sp list --filter id eq ') {
                '[{"id":"' + $managedIdentityPrincipalId + '"}]'
                return
            }
            if ($command -match '^ad sp list --filter appId eq ') {
                '[{"id":"graph-service-principal","appRoles":[{"id":"graph-role","value":"User.ReadBasic.All","allowedMemberTypes":["Application"]}]}]'
                return
            }
            if ($command -match 'rest --method GET .*appRoleAssignments') {
                '{"value":[{"id":"permission-assignment","principalId":"' + $managedIdentityPrincipalId + '","resourceId":"graph-service-principal","appRoleId":"graph-role"}]}'
                return
            }
        }

        try {
            $global:ForgeIdentityManagedPrincipalId = $managedIdentityPrincipalId
            $result = & $ScriptPath `
                -TenantId $tenantId `
                -ApplicationClientId $applicationClientId `
                -OwnershipMarker 'ForgeControlPlane-test' `
                -ManagedIdentityPrincipalId $managedIdentityPrincipalId `
                -DirectoryReadAssignmentId 'permission-assignment' `
                -Confirm:$false

            $result.DirectoryPermissionRemoved | Should -BeTrue
            ($global:ForgeIdentityRemovalCalls -join "`n") | Should -Match 'rest --method DELETE .*permission-assignment'
            ($global:ForgeIdentityRemovalCalls -join "`n") | Should -Match 'ad app delete'
        }
        finally {
            Remove-Item -Path Function:az -ErrorAction SilentlyContinue
            Remove-Variable -Name ForgeIdentityRemovalCalls -Scope Global -ErrorAction SilentlyContinue
        }
    }

    It 'completes teardown when the exact directory assignment was removed by an earlier attempt' {
        $global:ForgeIdentityRemovalCalls = [System.Collections.Generic.List[string]]::new()
        $applicationClientId = [guid]::NewGuid().Guid
        $tenantId = [guid]::NewGuid().Guid
        $managedIdentityPrincipalId = [guid]::NewGuid().Guid

        function az {
            $arguments = [string[]]@($args)
            $global:LASTEXITCODE = 0
            $command = $arguments -join ' '
            $global:ForgeIdentityRemovalCalls.Add($command)
            if ($command -match '^account show ') {
                $tenantId
                return
            }
            if ($command -match '^ad app list --filter ') {
                '{"id":"app-object","appId":"' + $applicationClientId + '","displayName":"Forge test","tags":["ForgeControlPlane-test","ForgeDirectoryReadAssignment-already-removed"]}'
                return
            }
            if ($command -match '^ad app federated-credential list ') {
                '[{"name":"forge-control-plane-managed-identity","issuer":"https://login.microsoftonline.com/' + $tenantId + '/v2.0","subject":"' + $managedIdentityPrincipalId + '","audiences":["api://AzureADTokenExchange"]}]'
                return
            }
            if ($command -match '^ad sp list --filter id eq ') {
                '[{"id":"' + $managedIdentityPrincipalId + '"}]'
                return
            }
            if ($command -match '^ad sp list --filter appId eq ') {
                '[{"id":"graph-service-principal","appRoles":[{"id":"graph-role","value":"User.ReadBasic.All","allowedMemberTypes":["Application"]}]}]'
                return
            }
            if ($command -match 'rest --method GET .*appRoleAssignments') {
                '{"value":[]}'
                return
            }
        }

        try {
            $result = & $ScriptPath `
                -TenantId $tenantId `
                -ApplicationClientId $applicationClientId `
                -OwnershipMarker 'ForgeControlPlane-test' `
                -ManagedIdentityPrincipalId $managedIdentityPrincipalId `
                -DirectoryReadAssignmentId 'already-removed' `
                -Confirm:$false

            $result.Status | Should -BeExactly 'Removed'
            $result.DirectoryPermissionRemoved | Should -BeFalse
            ($global:ForgeIdentityRemovalCalls -join "`n") | Should -Not -Match 'rest --method DELETE'
            ($global:ForgeIdentityRemovalCalls -join "`n") | Should -Match 'ad app delete'
        }
        finally {
            Remove-Item -Path Function:az -ErrorAction SilentlyContinue
            Remove-Variable -Name ForgeIdentityRemovalCalls -Scope Global -ErrorAction SilentlyContinue
        }
    }

    It 'refuses cleanup when the Forge trust has an altered issuer or an additional credential' {
        $applicationClientId = [guid]::NewGuid().Guid
        $tenantId = [guid]::NewGuid().Guid
        $managedIdentityPrincipalId = [guid]::NewGuid().Guid

        function az {
            $arguments = [string[]]@($args)
            $global:LASTEXITCODE = 0
            $command = $arguments -join ' '
            if ($command -match '^account show ') {
                $tenantId
                return
            }
            if ($command -match '^ad app list --filter ') {
                '{"id":"app-object","appId":"' + $applicationClientId + '","displayName":"Forge test","tags":["ForgeControlPlane-test"]}'
                return
            }
            if ($command -match '^ad app federated-credential list ') {
                '[{"name":"forge-control-plane-managed-identity","issuer":"https://login.microsoftonline.com/wrong/v2.0","subject":"' + $managedIdentityPrincipalId + '","audiences":["api://AzureADTokenExchange"]},{"name":"other","issuer":"https://issuer.example","subject":"subject","audiences":["api://AzureADTokenExchange"]}]'
                return
            }
        }

        try {
            {
                & $ScriptPath `
                    -TenantId $tenantId `
                    -ApplicationClientId $applicationClientId `
                    -OwnershipMarker 'ForgeControlPlane-test' `
                    -ManagedIdentityPrincipalId $managedIdentityPrincipalId `
                    -SkipDirectoryPermissionCleanup `
                    -Confirm:$false
            } | Should -Throw '*federated credential*'
        }
        finally {
            Remove-Item -Path Function:az -ErrorAction SilentlyContinue
        }
    }

    It 'refuses an Entra object ID in place of the application client ID' {
        $applicationClientId = [guid]::NewGuid().Guid
        $resolvedClientId = [guid]::NewGuid().Guid
        $tenantId = [guid]::NewGuid().Guid

        function az {
            $arguments = [string[]]@($args)
            $global:LASTEXITCODE = 0
            if ($arguments[0] -eq 'account' -and $arguments[1] -eq 'show') {
                $tenantId
                return
            }
            '{"id":"' + $applicationClientId + '","appId":"' + $resolvedClientId + '","displayName":"Unrelated app","tags":["ForgeControlPlane-test"]}'
        }

        try {
            {
                & $ScriptPath `
                    -TenantId $tenantId `
                    -ApplicationClientId $applicationClientId `
                    -OwnershipMarker 'ForgeControlPlane-test' `
                    -ManagedIdentityPrincipalId ([guid]::NewGuid().Guid) `
                    -SkipDirectoryPermissionCleanup `
                    -Confirm:$false
            } | Should -Throw '*application client ID*'
        }
        finally {
            Remove-Item -Path Function:az -ErrorAction SilentlyContinue
        }
    }

    It 'refuses an app that lacks the exact ownership marker' {
        $applicationClientId = [guid]::NewGuid().Guid
        $tenantId = [guid]::NewGuid().Guid

        function az {
            $arguments = [string[]]@($args)
            $global:LASTEXITCODE = 0
            if ($arguments[0] -eq 'account' -and $arguments[1] -eq 'show') {
                $tenantId
                return
            }
            '{"id":"app-object","appId":"' + $applicationClientId + '","displayName":"Unrelated app","tags":[]}'
        }

        try {
            {
                & $ScriptPath `
                    -TenantId $tenantId `
                    -ApplicationClientId $applicationClientId `
                    -OwnershipMarker 'ForgeControlPlane-test' `
                    -ManagedIdentityPrincipalId ([guid]::NewGuid().Guid) `
                    -SkipDirectoryPermissionCleanup `
                    -Confirm:$false
            } | Should -Throw '*ownership marker*'
        }
        finally {
            Remove-Item -Path Function:az -ErrorAction SilentlyContinue
        }
    }
}
