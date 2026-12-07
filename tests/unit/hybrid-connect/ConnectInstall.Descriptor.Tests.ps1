#Requires -Version 7.4
#Requires -Modules Pester

# Forge Connect install and verify tests, part 8: the descriptor connect-install.json. It is an operator tool: class
# operator-tool in stage protect, disabled in every CELL type, never required, with no module entry point (a mutating tool is never a drill module), and it names the operator
# script as its implementation. Its prerequisites are the five unavailable reasons and its reasons list holds every other token that the module can return.
# Nothing here reaches Azure.

BeforeDiscovery {
    $script:CellType = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics') | ForEach-Object { @{ CellType = $_ } }
    $script:PrerequisiteRow = @(
        @{ Id = 'customer-config'; Kind = 'customer-config' }
        @{ Id = 'role'; Kind = 'rbac' }
        @{ Id = 'key-access'; Kind = 'rbac' }
        @{ Id = 'manual-steps'; Kind = 'customer-config' }
        @{ Id = 'engine-error'; Kind = 'tool' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    # What the file loads is put back in AfterAll: CI runs every file of tests/unit in one Pester process.
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $PSScriptRoot '..' '..' 'hybrid-connect' '_common.ps1')
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ConnectCommon.psm1') -ErrorAction Stop
    $script:Catalog = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules'
    $script:DescriptorPath = Join-Path $script:Catalog 'protect' 'connect-install.json'
    $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ConnectInstall.psm1'
    $script:EngineRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules'
    $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
    $script:Descriptor = $script:DescriptorText | ConvertFrom-Json -AsHashtable -Depth 20
    $script:ModuleAst = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$null, [ref]$null)

    # Every token that the module can give as a reason: the constants under the -Reason of a row or a check and under the -NotFound of the vault reason.
    function Get-ModuleReason {
        $found = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $command = $script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)
        foreach ($entry in $command) {
            $element = @($entry.CommandElements)
            for ($index = 0; $index -lt $element.Count - 1; $index++) {
                $item = $element[$index]
                if ($item -isnot [System.Management.Automation.Language.CommandParameterAst] -or $item.ParameterName -cnotin @('Reason', 'NotFound')) { continue }
                $constant = $element[$index + 1].FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true)
                foreach ($value in @($element[$index + 1]) + @($constant)) {
                    if ($value -isnot [System.Management.Automation.Language.StringConstantExpressionAst] -or $value.Value.Length -eq 0) { continue }
                    # a bare word that is the name of a command (the reason that a function gives) is not a reason, and neither is the operand of a comparison
                    if ($value.Parent -is [System.Management.Automation.Language.CommandAst] -and [object]::ReferenceEquals($value.Parent.CommandElements[0], $value)) { continue }
                    if ($value.Parent -is [System.Management.Automation.Language.BinaryExpressionAst]) { continue }
                    [void]$found.Add($value.Value)
                }
            }
        }
        # the words that the vault reason, the failure reason and the failed rows of the steps give by their own return
        foreach ($word in @('key-access', 'customer-config', 'role', 'engine-error')) { [void]$found.Add($word) }
        @($found | Sort-Object)
    }
}

AfterAll { Remove-ModuleLoadedSince -Before $script:ModulesBefore -Root $script:RepoRoot }

Describe 'connect-install.json' {
    It 'validates against the descriptor schema' {
        (Test-Json -Json $script:DescriptorText -SchemaFile $script:SchemaPath -ErrorAction SilentlyContinue) | Should -BeTrue
    }

    It 'sits in the folder of its stage and carries its id as its file name, and its stage, class and group are the ones of the plan' {
        $script:Descriptor['id'] | Should -BeExactly 'connect-install'
        (Split-Path -Leaf $script:DescriptorPath) | Should -BeExactly 'connect-install.json'
        (Split-Path -Leaf (Split-Path -Parent $script:DescriptorPath)) | Should -BeExactly 'protect'
        $script:Descriptor['stage'] | Should -BeExactly 'protect'
        $script:Descriptor['class'] | Should -BeExactly 'operator-tool'
        $script:Descriptor['group'] | Should -BeExactly 'hybrid-connect'
    }

    It 'is generally available, native, in development, tier P2, weight 0, judged at the source and applies to the environment' {
        $script:Descriptor['maturity'] | Should -BeExactly 'ga'
        $script:Descriptor['native'] | Should -BeTrue
        $script:Descriptor['status'] | Should -BeExactly 'in-development'
        $script:Descriptor['tier'] | Should -BeExactly 'P2'
        $script:Descriptor['weight'] | Should -Be 0
        $script:Descriptor['verdictSource'] | Should -BeExactly 'source-side'
        ($script:Descriptor['appliesTo'] -join ',') | Should -BeExactly 'environment'
    }

    It 'is disabled in the CELL type <CellType>, advisory and never required' -ForEach $script:CellType {
        $row = $script:Descriptor['defaults']['byCellType'][$CellType]
        $row['enabled'] | Should -BeFalse
        $row['required'] | Should -BeFalse
        $row['mode'] | Should -BeExactly 'advisory'
    }

    It 'lists exactly the five CELL types in its defaults' {
        (@($script:Descriptor['defaults']['byCellType'].Keys | Sort-Object) -join ',') | Should -BeExactly 'analytics,forensic,recovery-twin-ephemeral,recovery-twin-persistent,validation-twin'
    }

    It 'has no module entry point: no stage module script of that id exists in any stage, and it names the operator script as its implementation' {
        @(Get-ChildItem -LiteralPath $script:EngineRoot -Recurse -File -Filter 'connect-install*' -ErrorAction SilentlyContinue).Count | Should -Be 0
        @($script:Descriptor['implementation'].Keys) -join ',' | Should -BeExactly 'script'
        $script:Descriptor['implementation']['script'] | Should -BeExactly 'Install-ForgeConnect.ps1'
        Test-Path -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'Install-ForgeConnect.ps1') -PathType Leaf | Should -BeTrue
    }

    It 'has the prerequisite <Id> of the kind <Kind>' -ForEach $script:PrerequisiteRow {
        $row = @($script:Descriptor['prerequisites'] | Where-Object { $_['id'] -ceq $Id })
        $row.Count | Should -Be 1
        $row[0]['kind'] | Should -BeExactly $Kind
        $row[0]['description'].Length | Should -BeGreaterThan 20
    }

    It 'has no prerequisite besides those five' {
        (@($script:Descriptor['prerequisites'] | ForEach-Object { $_['id'] }) -join ',') | Should -BeExactly 'customer-config,role,key-access,manual-steps,engine-error'
    }

    It 'lists every reason that the module can give, either as a prerequisite or in reasons, and no reason that the module never gives' {
        $prerequisite = @($script:Descriptor['prerequisites'] | ForEach-Object { $_['id'] })
        $reason = @($script:Descriptor['reasons'])
        @($reason | Where-Object { $_ -cin $prerequisite }).Count | Should -Be 0 -Because 'a reason beyond the prerequisite ids is not one of them'
        $reason.Count | Should -Be @($reason | Select-Object -Unique).Count
        foreach ($token in $reason) { $token | Should -MatchExactly '^[a-z0-9][a-z0-9-]{0,63}$' }
        $given = Get-ModuleReason
        $given.Count | Should -BeGreaterThan 8
        $listed = $prerequisite + $reason + @('not-in-plan')
        foreach ($token in $given) { $token | Should -BeIn $listed -Because "the module gives the reason $token" }
        foreach ($token in $reason) { $token | Should -BeIn $given -Because "the module gives the reason $token" }
    }

    It 'asks for roles with the scopes subscription and key only, and gives the actions of a custom role and no action to a built-in one' {
        $scope = @($script:Descriptor['identityRoles'] | ForEach-Object { $_['scope'] } | Sort-Object -Unique)
        ($scope -join ',') | Should -BeExactly 'key,subscription'
        foreach ($role in $script:Descriptor['identityRoles']) {
            if ($role['kind'] -ceq 'custom') { @($role['actions']).Count | Should -BeGreaterThan 0 }
            else { $role.ContainsKey('actions') | Should -BeFalse }
            $role['reason'].Length | Should -BeGreaterThan 20
        }
        @($script:Descriptor['identityRoles'] | Where-Object { $_['name'] -ceq 'Key Vault Secrets Officer' -and $_['scope'] -ceq 'key' }).Count | Should -Be 1
        @($script:Descriptor['identityRoles'] | Where-Object { $_['name'] -ceq 'Reader' -and $_['scope'] -ceq 'subscription' }).Count | Should -Be 1
    }

    It 'marks the custom role as unverified, because its action names follow the namespace of the provider and are settled by the live run' {
        $custom = @($script:Descriptor['identityRoles'] | Where-Object { $_['kind'] -ceq 'custom' })
        $custom.Count | Should -Be 1
        $custom[0]['reason'] | Should -Match '^unverified:'
    }

    It 'affects the documentation surfaces S01, S04 and S05 and retires no term, contacts no host and bills nothing itself' {
        ($script:Descriptor['docs'] -join ',') | Should -BeExactly 'S01,S04,S05'
        @($script:Descriptor['retires']).Count | Should -Be 0
        @($script:Descriptor['egress']).Count | Should -Be 0
        $script:Descriptor['billing']['model'] | Should -BeExactly 'none'
        $script:Descriptor['billing']['unit'] | Should -BeExactly 'none'
    }

    It 'holds no secret, no URL and no measurement name, and takes no option' {
        (Test-ConnectSecretFree -InputObject $script:Descriptor).clean | Should -BeTrue
        $script:DescriptorText | Should -Not -Match 'https?://'
        $script:DescriptorText | Should -Not -Match ('Canonical measurement ' + 'names|canonical-registry\.json')
        @($script:Descriptor['options']['defaults'].Keys).Count | Should -Be 0
        @($script:Descriptor['options']['schema']['properties'].Keys).Count | Should -Be 0
        $script:Descriptor['options']['schema']['additionalProperties'] | Should -BeFalse
    }

}
