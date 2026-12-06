#Requires -Version 7.4
#Requires -Modules Pester

# The coherence of the nine modules of the stage deploy, offline: the nine descriptors agree with each other and with the facts of the group, the stage resolves them to nine
# rows that are all off, every prerequisite id of a descriptor is an id that its entrypoint's -Preflight can return (with a NAMED exemption table for the three modules that have weight 0), and no id is both a prerequisite and a reason. The modules, the entrypoints and the descriptors are read BY PATH. Each rule is a function of CoherenceTestSupport.ps1 that this file also runs on a made-up copy
# that breaks it. The default matrix and the plan snapshot are in Coherence.Data.Tests.ps1 and the chain is in Coherence.Chain.Tests.ps1; the scans and the guard pattern are not in this repository yet. No test here reaches Azure or the network.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot 'CoherenceTestSupport.ps1')
    $script:ModuleCase = foreach ($moduleId in $script:CoherenceModuleId) { @{ Module = $moduleId } }
    $script:ChainCase = foreach ($moduleId in $script:CoherenceChainId) { @{ Module = $moduleId } }
    $script:OffCase = foreach ($moduleId in $script:CoherenceOffId) { @{ Module = $moduleId } }
    $script:CellCase = foreach ($cellType in $script:CoherenceCellType) { @{ Cell = $cellType } }
    $script:DescriptorDefect = @(
        @{ Defect = 'an id that is not the name of the file'; Word = 'id'; Module = 'twin-stack'; Mutate = { param($d) $d.id = 'other-module' } }
        @{ Defect = 'a stage other than deploy'; Word = 'stage'; Module = 'twin-stack'; Mutate = { param($d) $d.stage = 'protect' } }
        @{ Defect = 'a class other than twin-builder'; Word = 'class'; Module = 'drift-engine'; Mutate = { param($d) $d.class = 'posture' } }
        @{ Defect = 'a group other than the twin-fidelity group'; Word = 'group'; Module = 'topology-reader'; Mutate = { param($d) $d.group = 'stage-framework' } }
        @{ Defect = 'a tier other than P2'; Word = 'tier'; Module = 'isolated-reip'; Mutate = { param($d) $d.tier = 'P1' } }
        @{ Defect = 'native false'; Word = 'native'; Module = 'twin-guardrails'; Mutate = { param($d) $d.native = $false } }
        @{ Defect = 'a weight of 2 for a module of weight 1'; Word = 'weight'; Module = 'twin-builder'; Mutate = { param($d) $d.weight = 2 } }
        @{ Defect = 'a weight of 1 for a module of weight 0'; Word = 'weight'; Module = 'avm-blocks'; Mutate = { param($d) $d.weight = 1 } }
        @{ Defect = 'a weight that is a text'; Word = 'weight'; Module = 'twin-stack'; Mutate = { param($d) $d.weight = '1' } }
        @{ Defect = 'a preview module that is ga'; Word = 'maturity'; Module = 'confidential-twin'; Mutate = { param($d) $d.maturity = 'ga' } }
        @{ Defect = 'a ga module that is preview'; Word = 'maturity'; Module = 'twin-stack'; Mutate = { param($d) $d.maturity = 'preview' } }
        @{ Defect = 'a status that is planned'; Word = 'status'; Module = 'twin-stack'; Mutate = { param($d) $d.status = 'planned' } }
        @{ Defect = 'a status that is deprecated'; Word = 'status'; Module = 'template-derive'; Mutate = { param($d) $d.status = 'deprecated' } }
        @{ Defect = 'a script that is not named by the id'; Word = 'script'; Module = 'twin-stack'; Mutate = { param($d) $d.implementation.script = 'other.ps1' } }
        @{ Defect = 'a document that fails the schema (no displayName)'; Word = 'schema'; Module = 'twin-stack'; Mutate = { param($d) $d.PSObject.Properties.Remove('displayName') } }
        @{ Defect = 'a role scope that is not of the stage-descriptor contract'; Word = 'role-scope'; Module = 'twin-stack'; Mutate = { param($d) $d.identityRoles = @([pscustomobject]@{ kind = 'builtin'; name = 'Reader'; scope = 'tenant'; reason = 'x' }) } }
        @{ Defect = 'a built-in role that the list of known roles does not hold'; Word = 'role-unknown-builtin'; Module = 'twin-stack'; Mutate = { param($d) $d.identityRoles = @([pscustomobject]@{ kind = 'builtin'; name = 'Invented Role'; scope = 'subscription'; reason = 'x' }) } }
        @{ Defect = 'the Owner role'; Word = 'role-forbidden'; Module = 'twin-stack'; Mutate = { param($d) $d.identityRoles = @([pscustomobject]@{ kind = 'builtin'; name = 'Owner'; scope = 'subscription'; reason = 'x' }) } }
        @{ Defect = 'Azure Deployment Stack Owner (a role that the list of known roles holds)'; Word = 'role-forbidden'; Module = 'twin-stack'; Mutate = { param($d) $d.identityRoles = @([pscustomobject]@{ kind = 'builtin'; name = 'Azure Deployment Stack Owner'; scope = 'subscription'; reason = 'x' }) } }
        @{ Defect = 'a custom role with no actions'; Word = 'role-custom-actions'; Module = 'twin-builder'; Mutate = { param($d) $d.identityRoles = @([pscustomobject]@{ kind = 'custom'; name = 'Forge Twin Builder'; scope = 'key'; reason = 'x' }) } }
        @{ Defect = 'a role of a kind that is neither builtin nor custom'; Word = 'role-kind'; Module = 'twin-stack'; Mutate = { param($d) $d.identityRoles = @([pscustomobject]@{ kind = 'inline'; name = 'Reader'; scope = 'source'; reason = 'x' }) } }
    )
    $script:StatusAccepted = @(
        @{ Word = 'in-development' }
        @{ Word = 'available' }
    )
    $script:RowDefect = @(
        @{ Defect = 'a missing row'; Word = 'missing:twin-stack';         Mutate = { param($rowList) @($rowList | Where-Object { $_.id -cne 'twin-stack' }) } }
                @{ Defect = 'a duplicated row'; Word = 'duplicate:drift-engine'; Mutate = { param($rowList) @($rowList) + @($rowList | Where-Object { $_.id -ceq 'drift-engine' }) } }
                @{ Defect = 'an enabled row'; Word = 'enabled:topology-reader'; Mutate = { param($rowList) foreach ($r in $rowList) { if ($r.id -ceq 'topology-reader') { $r.enabled = $true } }; $rowList } }
                @{ Defect = 'a required row'; Word = 'required:avm-blocks'; Mutate = { param($rowList) foreach ($r in $rowList) { if ($r.id -ceq 'avm-blocks') { $r.required = $true } }; $rowList } }
                @{ Defect = 'a row in mode gate'; Word = 'mode:twin-builder'; Mutate = { param($rowList) foreach ($r in $rowList) { if ($r.id -ceq 'twin-builder') { $r.mode = 'gate' } }; $rowList } }
                @{ Defect = 'a row that a profile decided'; Word = 'source:isolated-reip'; Mutate = { param($rowList) foreach ($r in $rowList) { if ($r.id -ceq 'isolated-reip') { $r.source = 'profile' } }; $rowList } }
                @{ Defect = 'a row of another class'; Word = 'class:twin-guardrails'; Mutate = { param($rowList) foreach ($r in $rowList) { if ($r.id -ceq 'twin-guardrails') { $r.class = 'posture' } }; $rowList } }
                @{ Defect = 'a row of another weight'; Word = 'weight:confidential-twin'; Mutate = { param($rowList) foreach ($r in $rowList) { if ($r.id -ceq 'confidential-twin') { $r.weight = 1 } }; $rowList } }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'CoherenceTestSupport.ps1')
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $script:CoherenceRoot 'tests' 'twin-fidelity' '_common.ps1')
    Import-Module (Join-Path $script:CoherenceRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'StageProfile.psm1')
    $script:KnownRole = Get-CoherenceKnownRole
    $script:DescriptorText = @{}
    foreach ($moduleId in $script:CoherenceModuleId) { $script:DescriptorText[$moduleId] = Read-CoherenceDescriptorText -Id $moduleId }
    # The problems of a rule as one text, so that a failure shows what was found and a test never pipes an empty list into Should.
    function Join-Problem { param([AllowNull()][AllowEmptyCollection()][object[]]$Problem) (@($Problem) -join ',') }
    function Get-StageRowCopy {
        param([Parameter(Mandatory)][string]$CellType)
        @(Resolve-StageProfile -Manifest ([pscustomobject]@{}) -CellType $CellType -Stage deploy | ForEach-Object { [pscustomobject]@{ id = $_.id; stage = $_.stage; enabled = $_.enabled; mode = $_.mode; required = $_.required; source = $_.source; class = $_.class; weight = $_.weight } })
    }
}

AfterAll {
    Remove-TwinFidelityModuleSince -Before $script:ModulesBefore -RepoRoot $script:CoherenceRoot
}

Describe 'the descriptors of the nine modules' {
    It 'reads the nine descriptors by path, each a JSON object, and the schema of the catalog is there' {
        $script:CoherenceModuleId.Count | Should -Be 9
        Test-Path -LiteralPath (Get-CoherenceSchemaPath) | Should -BeTrue
        foreach ($moduleId in $script:CoherenceModuleId) {
            Test-Path -LiteralPath (Get-CoherenceDescriptorPath -Id $moduleId) | Should -BeTrue -Because $moduleId
            (ConvertFrom-Json -InputObject $script:DescriptorText[$moduleId] -Depth 30) | Should -BeOfType [pscustomobject]
        }
    }
    It 'the descriptor of <Module> lies in stage-modules/deploy, is named by its id and breaks no rule of the table' -ForEach $script:ModuleCase {
        Join-Problem (Get-CoherenceDescriptorProblem -Text $script:DescriptorText[$Module] -Id $Module -KnownRole $script:KnownRole) | Should -BeExactly ''
        (Get-CoherenceDescriptorPath -Id $Module) | Should -Match '[\\/]stage-modules[\\/]deploy[\\/][a-z-]+\.json$'
    }
    It 'the weights are 1 for the six modules of the chain and 0 for confidential-twin, template-derive and avm-blocks, and the two preview modules are confidential-twin and avm-blocks' {
        (Join-Problem $script:CoherenceChainId) | Should -BeExactly 'topology-reader,twin-builder,isolated-reip,twin-stack,twin-guardrails,drift-engine'
        (Join-Problem $script:CoherenceOffId) | Should -BeExactly 'confidential-twin,template-derive,avm-blocks'
        $preview = @($script:CoherenceModuleId | Where-Object { (ConvertFrom-Json -InputObject $script:DescriptorText[$_] -Depth 30).maturity -ceq 'preview' })
        (Join-Problem $preview) | Should -BeExactly 'confidential-twin,avm-blocks'
    }
    It 'refuses a made-up descriptor with <Defect>: the rule names <Word>' -ForEach $script:DescriptorDefect {
        $text = Copy-CoherenceDescriptorText -Id $Module -Mutate $Mutate
        $made = @(Get-CoherenceDescriptorProblem -Text $text -Id $Module -KnownRole $script:KnownRole)
        ($made -ccontains $Word) | Should -BeTrue -Because (Join-Problem $made)
        $real = @(Get-CoherenceDescriptorProblem -Text $script:DescriptorText[$Module] -Id $Module -KnownRole $script:KnownRole)
        ($real -ccontains $Word) | Should -BeFalse
    }
    It 'refuses a document that is not JSON, and a JSON document that is not an object' {
        Join-Problem (Get-CoherenceDescriptorProblem -Text '{ this is not json' -Id 'twin-stack' -KnownRole $script:KnownRole) | Should -BeExactly 'not-json'
        Join-Problem (Get-CoherenceDescriptorProblem -Text '[1, 2]' -Id 'twin-stack' -KnownRole $script:KnownRole) | Should -BeExactly 'not-an-object'
        Join-Problem (Get-CoherenceDescriptorProblem -Text '7' -Id 'twin-stack' -KnownRole $script:KnownRole) | Should -BeExactly 'not-an-object'
        Join-Problem (Get-CoherenceDescriptorProblem -Text '"text"' -Id 'twin-stack' -KnownRole $script:KnownRole) | Should -BeExactly 'not-an-object'
    }
    It 'accepts the status word <Word>, so that a later change of the status of a descriptor needs no change of this rule, and no other word' -ForEach $script:StatusAccepted {
        $text = Copy-CoherenceDescriptorText -Id 'twin-stack' -Mutate { param($d) $d.status = $Word }
        Join-Problem (Get-CoherenceDescriptorProblem -Text $text -Id 'twin-stack' -KnownRole $script:KnownRole) | Should -BeExactly ''
    }
    It 'the schema check can fail: a planted descriptor without an id and with a status of the wrong type is refused by Test-Json itself' {
        $planted = Copy-CoherenceDescriptorText -Id 'twin-stack' -Mutate { param($d) $d.PSObject.Properties.Remove('id'); $d.status = 7 }
        (Test-Json -Json $planted -SchemaFile (Get-CoherenceSchemaPath) -ErrorAction SilentlyContinue) | Should -BeFalse
        (Test-Json -Json $script:DescriptorText['twin-stack'] -SchemaFile (Get-CoherenceSchemaPath) -ErrorAction SilentlyContinue) | Should -BeTrue
    }
    It 'the scope list of the rule is the stage-descriptor contract enum that the schema holds, and the role names are those of the list of known roles' {
        $schema = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-CoherenceSchemaPath))) -Depth 30
        (Join-Problem @($schema.'$defs'.identityRole.properties.scope.enum | Sort-Object -CaseSensitive)) | Should -BeExactly (Join-Problem @($script:CoherenceRoleScope | Sort-Object -CaseSensitive))
        $script:KnownRole.Count | Should -Be 5
        ($script:KnownRole -ccontains 'Reader') | Should -BeTrue
        ($script:KnownRole -ccontains 'Contributor') | Should -BeTrue
        ($script:KnownRole -ccontains 'Resource Policy Contributor') | Should -BeTrue
    }
}

Describe 'the stage deploy resolves the nine modules to nine rows that are all off' {
    It 'lists the nine rows for the CELL type <Cell>, each disabled, advisory, not required, from the default of its descriptor, of class twin-builder and with the weight of its descriptor' -ForEach $script:CellCase {
        $rows = Get-StageRowCopy -CellType $Cell
        Join-Problem (Get-CoherenceStageRowProblem -Row $rows) | Should -BeExactly ''
        @($rows | Where-Object { $script:CoherenceModuleId -ccontains $_.id }).Count | Should -Be 9
    }
    It 'names the problem of a made-up list of rows with <Defect>: <Word>' -ForEach $script:RowDefect {
        $rows = Get-StageRowCopy -CellType 'validation-twin'
        $made = @(Get-CoherenceStageRowProblem -Row (& $Mutate $rows))
        ($made -ccontains $Word) | Should -BeTrue -Because (Join-Problem $made)
    }
    It 'ignores the row of a module that another group adds to the stage: it is not one of the nine' {
        $rows = @(Get-StageRowCopy -CellType 'validation-twin') + @([pscustomobject]@{ id = 'another-groups-module'; stage = 'deploy'; enabled = $true; mode = 'gate'; required = $true; source = 'profile'; class = 'posture'; weight = 5 })
        Join-Problem (Get-CoherenceStageRowProblem -Row $rows) | Should -BeExactly ''
    }
    It 'no preview module is required or enabled in the defaults of any CELL type, and the preview ids are read from the descriptors' {
        $previewSeen = 0
        foreach ($moduleId in $script:CoherenceModuleId) {
            $descriptor = ConvertFrom-Json -InputObject $script:DescriptorText[$moduleId] -Depth 30
            if ($descriptor.maturity -cne 'preview') { continue }
            $previewSeen++
            foreach ($cell in @($descriptor.defaults.byCellType.PSObject.Properties)) {
                $cell.Value.required | Should -BeFalse -Because "$moduleId $($cell.Name)"
                $cell.Value.enabled | Should -BeFalse -Because "$moduleId $($cell.Name)"
            }
        }
        $previewSeen | Should -Be 2
    }
}

Describe 'every prerequisite id is an id that the pre-flight can return' {
    It 'reads the string literals of the -Preflight block and of the functions that it calls, and no other literal of the file' {
        $literal = @(Get-CoherencePreflightLiteral -Text $script:CoherencePlantedEntrypoint)
        ($literal -ccontains 'quota') | Should -BeTrue
        ($literal -ccontains 'twin-group-conflict') | Should -BeTrue
        ($literal -ccontains 'unavailable-') | Should -BeTrue
        ($literal -ccontains 'only-outside-the-block') | Should -BeFalse
        ($literal -ccontains 'only-in-an-uncalled-function') | Should -BeFalse
    }
    It 'a script with no -Preflight block returns no literal at all' {
        @(Get-CoherencePreflightLiteral -Text "param([switch]`$Preflight)`n'quota'`n").Count | Should -Be 0
    }
    It 'every prerequisite id of <Module> is one that its pre-flight can return (the literal rule, no exemption)' -ForEach $script:ChainCase {
        $descriptor = ConvertFrom-Json -InputObject $script:DescriptorText[$Module] -Depth 30
        $literal = Get-CoherencePreflightLiteral -Text ([System.IO.File]::ReadAllText((Get-CoherenceEntrypointPath -Id $Module)))
        $literal.Count | Should -BeGreaterThan 0
        $script:CoherencePrerequisiteExemption.Contains($Module) | Should -BeFalse
        Join-Problem (Get-CoherencePrerequisiteProblem -Id $Module -Prerequisite @($descriptor.prerequisites | ForEach-Object { $_.id }) -Literal $literal -Exemption $script:CoherencePrerequisiteExemption) | Should -BeExactly ''
    }
    It 'every prerequisite id of <Module>, which the plan keeps off, is returned by its pre-flight or named in the exemption table with its reason' -ForEach $script:OffCase {
        $descriptor = ConvertFrom-Json -InputObject $script:DescriptorText[$Module] -Depth 30
        $literal = Get-CoherencePreflightLiteral -Text ([System.IO.File]::ReadAllText((Get-CoherenceEntrypointPath -Id $Module)))
        $prerequisite = @($descriptor.prerequisites | ForEach-Object { $_.id })
        Join-Problem (Get-CoherencePrerequisiteProblem -Id $Module -Prerequisite $prerequisite -Literal $literal -Exemption $script:CoherencePrerequisiteExemption) | Should -BeExactly ''
        $unreturned = @($prerequisite | Where-Object { $literal -cnotcontains $_ })
        (Join-Problem @($script:CoherencePrerequisiteExemption[$Module].Keys | Sort-Object -CaseSensitive)) | Should -BeExactly (Join-Problem @($unreturned | Sort-Object -CaseSensitive))
    }
    It 'the exemption table is the five ids that no entrypoint returns, each with a reason, and names only the modules that are off' {
        (Join-Problem @($script:CoherencePrerequisiteExemption.Keys | Sort-Object -CaseSensitive)) | Should -BeExactly 'avm-blocks,confidential-twin,template-derive'
        $pair = @(foreach ($owner in $script:CoherencePrerequisiteExemption.Keys) { foreach ($prerequisiteId in $script:CoherencePrerequisiteExemption[$owner].Keys) { "${owner}:$prerequisiteId" } })
        (Join-Problem @($pair | Sort-Object -CaseSensitive)) | Should -BeExactly 'avm-blocks:registry-access,confidential-twin:backup-series,confidential-twin:restore-disk-encryption-set,confidential-twin:restore-two-step,template-derive:export-role'
        Join-Problem (Get-CoherenceExemptionTableProblem -Exemption $script:CoherencePrerequisiteExemption -OffId $script:CoherenceOffId) | Should -BeExactly ''
    }
    It 'without the exemption table the three modules fail on exactly the five ids: the table is not vacuous' {
        $count = 0
        foreach ($moduleId in $script:CoherenceOffId) {
            $descriptor = ConvertFrom-Json -InputObject $script:DescriptorText[$moduleId] -Depth 30
            $literal = Get-CoherencePreflightLiteral -Text ([System.IO.File]::ReadAllText((Get-CoherenceEntrypointPath -Id $moduleId)))
            $problem = @(Get-CoherencePrerequisiteProblem -Id $moduleId -Prerequisite @($descriptor.prerequisites | ForEach-Object { $_.id }) -Literal $literal -Exemption ([ordered]@{}))
            $count += $problem.Count
            foreach ($word in $problem) { $word | Should -Match '^not-returned:' }
        }
        $count | Should -Be 5
    }
    It 'a prerequisite that no row of a planted pre-flight returns is named, and one that a row returns is not' {
        $literal = @(Get-CoherencePreflightLiteral -Text $script:CoherencePlantedEntrypoint)
        Join-Problem (Get-CoherencePrerequisiteProblem -Id 'twin-stack' -Prerequisite @('quota', 'target-group') -Literal $literal -Exemption ([ordered]@{})) | Should -BeExactly 'not-returned:target-group'
        Join-Problem (Get-CoherencePrerequisiteProblem -Id 'twin-stack' -Prerequisite @('quota', 'twin-group-conflict') -Literal $literal -Exemption ([ordered]@{})) | Should -BeExactly ''
    }
    It 'a made-up exemption for an id that the descriptor no longer lists is stale, and so is one for an id that the pre-flight now returns' {
        $literal = @(Get-CoherencePreflightLiteral -Text $script:CoherencePlantedEntrypoint)
        $stale = [ordered]@{ 'avm-blocks' = [ordered]@{ 'registry-access' = 'a reason' } }
        Join-Problem (Get-CoherencePrerequisiteProblem -Id 'avm-blocks' -Prerequisite @('quota') -Literal $literal -Exemption $stale) | Should -BeExactly 'stale-exemption:registry-access'
        $needless = [ordered]@{ 'avm-blocks' = [ordered]@{ quota = 'a reason' } }
        Join-Problem (Get-CoherencePrerequisiteProblem -Id 'avm-blocks' -Prerequisite @('quota') -Literal $literal -Exemption $needless) | Should -BeExactly 'exemption-not-needed:quota'
    }
    It 'an exemption table that names a module of the chain, or an entry without a reason, is refused' {
        $chain = [ordered]@{ 'twin-stack' = [ordered]@{ quota = 'a reason' } }
        Join-Problem (Get-CoherenceExemptionTableProblem -Exemption $chain -OffId $script:CoherenceOffId) | Should -BeExactly 'exempt-module-not-off:twin-stack'
        $blank = [ordered]@{ 'avm-blocks' = [ordered]@{ 'registry-access' = '  ' } }
        Join-Problem (Get-CoherenceExemptionTableProblem -Exemption $blank -OffId $script:CoherenceOffId) | Should -BeExactly 'exemption-without-reason:avm-blocks:registry-access'
    }
    It 'twin-stack lists the prerequisites quota and twin-group-conflict, the two ids of its pre-flight, and twin-group-conflict is not among its reasons' {
        $descriptor = ConvertFrom-Json -InputObject $script:DescriptorText['twin-stack'] -Depth 30
        (Join-Problem @($descriptor.prerequisites | ForEach-Object { $_.id })) | Should -BeExactly 'quota,twin-group-conflict'
        (Join-Problem @($descriptor.reasons)) | Should -BeExactly 'deploy-failed,cleanup-failed,review-required,whatif'
    }
}

Describe 'no id is both a prerequisite and a reason' {
    It '<Module> lists no id in both prerequisites[] and reasons[]' -ForEach $script:ModuleCase {
        Join-Problem (Get-CoherenceReasonOverlapProblem -Text $script:DescriptorText[$Module]) | Should -BeExactly ''
    }
    It 'a made-up descriptor whose reasons[] repeats a prerequisite id is refused' {
        $text = Copy-CoherenceDescriptorText -Id 'twin-stack' -Mutate { param($d) $d.reasons = @('quota', 'deploy-failed') }
        Join-Problem (Get-CoherenceReasonOverlapProblem -Text $text) | Should -BeExactly 'prerequisite-also-reason:quota'
    }
    It 'a descriptor with no reasons[] and one with no prerequisites are read without a throw' {
        $text = Copy-CoherenceDescriptorText -Id 'confidential-twin' -Mutate { param($d) $d.prerequisites = @() }
        Join-Problem (Get-CoherenceReasonOverlapProblem -Text $text) | Should -BeExactly ''
        $noReasons = Copy-CoherenceDescriptorText -Id 'twin-stack' -Mutate { param($d) $d.PSObject.Properties.Remove('reasons') }
        Join-Problem (Get-CoherenceReasonOverlapProblem -Text $noReasons) | Should -BeExactly ''
    }
}
