#Requires -Version 7.4
#Requires -Modules Pester

<#
.SYNOPSIS
    The entrypoint and the descriptor of the module score-trend.

.DESCRIPTION
    The entrypoint: the surface that the orchestrator and the stage-module framework kit read (-Context, -Options, -Preflight), the rule for -WhatIf (SupportsShouldProcess, the one suppression of defender-ti.ps1, no
    ShouldProcess call, the words in the help), the one plain import, the commands that the script may call, and a run in a clean process. The descriptor: the schema of the stage-descriptor contract with controls that the check can fail,
    what the descriptor contract fixes member by member, the five CELL types (off, advisory, never required), the one role at the scope of the workspace, the one reason that the registry does not list, the options (their
    defaults and ranges agree with the module that reads them), how the catalog reader sees the file and which stage, id, class, maturity and group it holds. The behaviour of the module is in ScoreTrend.Module.Tests.ps1 and ScoreTrend.Result.Tests.ps1.
#>

BeforeDiscovery {
    $script:CellTypeName = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
    $script:CellCase = foreach ($type in $script:CellTypeName) { @{ CellType = $type } }
    $script:Defect = @(
        @{ Defect = 'a class that the schema does not list'; Find = '"class": "metrics-collector"'; Replace = '"class": "nonsense"' }
        @{ Defect = 'a CELL default that is required and advisory'; Find = '"required": false'; Replace = '"required": true' }
        @{ Defect = 'a member that the schema does not define'; Find = '"retires": []'; Replace = '"retires": [], "extra": 1' }
        @{ Defect = 'a group that is not two digits and a letter'; Find = '"group": "recovery-score"'; Replace = '"group": "14"' }
        @{ Defect = 'an option schema that is not of the type object'; Find = '"type": "object"'; Replace = '"type": "array"' }
        @{ Defect = 'no weight'; Find = '"weight": 0,'; Replace = '' }
        @{ Defect = 'a tier that the schema does not list'; Find = '"tier": "P3"'; Replace = '"tier": "P9"' }
        @{ Defect = 'a role scope that the schema does not list'; Find = '"scope": "workspace"'; Replace = '"scope": "nonsense"' }
        @{ Defect = 'a custom role with no actions'; Find = '"kind": "builtin"'; Replace = '"kind": "custom"' }
        @{ Defect = 'a billing model that the schema does not list'; Find = '"model": "none"'; Replace = '"model": "nonsense"' }
        @{ Defect = 'a documentation id of the wrong shape'; Find = '"S05"'; Replace = '"X5"' }
    )
    $script:OptionLimit = @(
        @{ Name = 'lookbackDays'; Low = 1; High = 365; Whole = $true }
        @{ Name = 'window'; Low = 2; High = 100; Whole = $true }
        @{ Name = 'minDrills'; Low = 2; High = 100; Whole = $true }
        @{ Name = 'tolerancePercent'; Low = 0; High = 100; Whole = $false }
        @{ Name = 'timeoutMinutes'; Low = 1; High = 240; Whole = $true }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'TelemetryTrendTestSupport.ps1')
    $script:CellTypeName = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
    $script:Import = Import-TelemetryTrendModule -Orchestrator
    $script:SourceRoot = $script:Import.Root
    $script:ScriptPath = Join-Path $script:SourceRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score' 'score-trend.ps1'
    $script:DescriptorPath = Join-Path $script:SourceRoot 'src' 'manifests' 'catalog' 'stage-modules' 'score' 'score-trend.json'
    $script:CatalogRoot = Join-Path $script:SourceRoot 'src' 'manifests' 'catalog'
    $script:SchemaText = [System.IO.File]::ReadAllText((Join-Path $script:SourceRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'))
    $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
    $script:Descriptor = ConvertFrom-Json -InputObject $script:DescriptorText -Depth 30
    $script:Tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ScriptPath, [ref]$null, [ref]$null)

}

AfterAll {
    Remove-TelemetryTrendModule -State $script:Import
}

Describe 'the entrypoint of score-trend: the surface that the orchestrator and the stage-module framework kit read' {

    It 'has -Context (mandatory, a custom object), -Options (a hash table, optional) and -Preflight (a switch), and no other parameter of its own' {
        $command = Get-Command -Name $script:ScriptPath -ErrorAction Stop
        $common = @([System.Management.Automation.PSCmdlet]::CommonParameters) + @([System.Management.Automation.PSCmdlet]::OptionalCommonParameters)
        $own = @($command.Parameters.Keys | Where-Object { $_ -cnotin $common })
        ($own | Sort-Object) | Should -Be @('Context', 'Options', 'Preflight')
        $command.Parameters['Context'].ParameterType | Should -Be ([System.Management.Automation.PSObject])
        $command.Parameters['Options'].ParameterType | Should -Be ([hashtable])
        $command.Parameters['Preflight'].ParameterType | Should -Be ([System.Management.Automation.SwitchParameter])
        $mandatory = @($command.Parameters.Keys | Where-Object { $_ -cnotin $common -and @($command.Parameters[$_].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count -gt 0 })
        $mandatory | Should -Be @('Context')
    }

    It 'declares SupportsShouldProcess, carries the one PSShouldProcess suppression of defender-ti.ps1 and makes no ShouldProcess call' {
        $attribute = @($script:Tree.ParamBlock.Attributes)
        $binding = @($attribute | Where-Object { $_.TypeName.Name -ceq 'CmdletBinding' })
        $binding | Should -HaveCount 1
        @($binding[0].NamedArguments | Where-Object { $_.ArgumentName -ceq 'SupportsShouldProcess' }) | Should -HaveCount 1
        $suppress = @($attribute | Where-Object { $_.TypeName.Name -ceq 'Diagnostics.CodeAnalysis.SuppressMessageAttribute' })
        $suppress | Should -HaveCount 1
        $suppress[0].PositionalArguments[0].Value | Should -BeExactly 'PSShouldProcess'
        @($attribute) | Should -HaveCount 2
        $call = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member.Extent.Text -match '^Should(Process|Continue)$' }, $true))
        $call | Should -HaveCount 0
        $variable = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -cmatch '^(WhatIf|Confirm)(Preference)?$' }, $true))
        $variable | Should -HaveCount 0 -Because 'the script does not look at -WhatIf or -Confirm'
    }

    It 'says in its help that -WhatIf is not looked at and that it makes no ShouldProcess call, and names itself in the synopsis' {
        $help = $script:Tree.GetHelpContent()
        $description = ($help.Description -replace '\s+', ' ')
        $description | Should -BeLikeExactly '*-WhatIf*the common parameter is accepted and this script does not look at it*'
        $description | Should -BeLikeExactly '*makes no ShouldProcess call*'
        $help.Synopsis | Should -BeLikeExactly '*score-trend*'
        @($help.Parameters.Keys | Sort-Object) | Should -Be @('CONTEXT', 'OPTIONS', 'PREFLIGHT')
    }

    It 'sets strict mode and stops on error, imports exactly the library ScoreTrend.psm1 from the library folder next to its own, and never forces a reload' {
        $text = $script:Tree.Extent.Text
        $text | Should -Match 'Set-StrictMode -Version Latest'
        $text | Should -Match "\`$ErrorActionPreference = 'Stop'"
        $import = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Import-Module' }, $true))
        $import | Should -HaveCount 1
        @($import[0].CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] }) | Should -HaveCount 0 -Because 'a plain import keeps the mock of a test and the module that the orchestrator holds'
        $import[0].Extent.Text | Should -Match "'ScoreTrend\.psm1'"
        $text | Should -Match "'lib'"
    }

    It 'calls only these commands, so nothing of Azure, of the network and of a file: Import-Module, Invoke-ScoreTrend, Join-Path, Set-StrictMode, Split-Path' {
        $own = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
        $own | Should -HaveCount 0
        $called = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Sort-Object -Unique)
        $called | Should -Be @('Import-Module', 'Invoke-ScoreTrend', 'Join-Path', 'Set-StrictMode', 'Split-Path')
        $type = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.TypeExpressionAst] }, $true) | ForEach-Object { $_.TypeName.FullName } | Where-Object { $_ -cmatch '^System\.(Net|IO|Diagnostics|Reflection|Management\.Automation\.Runspaces)' })
        $type | Should -HaveCount 0
    }

    It 'keeps the script and the descriptor to ASCII text and writes nothing to the host (the analyzer rule of the source files)' {
        foreach ($file in @($script:ScriptPath, $script:DescriptorPath)) {
            $above = 0
            foreach ($byte in [System.IO.File]::ReadAllBytes($file)) { if ($byte -gt 127) { $above++ } }
            $above | Should -Be 0 -Because $file
        }
        [System.IO.File]::ReadAllText($script:ScriptPath) | Should -Not -Match 'Write-Host'
    }

    It 'answers -Preflight with one row, runs on its own in a clean process, and accepts -WhatIf without looking at it' {
        $path = $script:ScriptPath.Replace("'", "''")
        $command = "`$context = [pscustomobject]@{ WorkspaceResourceId = ''; DeadlineUtc = `$null }; `$row = @(& '$path' -Context `$context -Options @{} -Preflight); `$result = @(& '$path' -Context `$context -Options @{}); `$under = @(& '$path' -Context `$context -Options @{} -WhatIf); 'rows=' + `$row.Count; 'ok=' + `$row[0].ok; 'results=' + `$result.Count; 'state=' + `$result[0].coverage.state; 'reason=' + `$result[0].coverage.reason; 'module=' + `$result[0].module.id; 'whatif=' + `$under.Count + '/' + `$under[0].coverage.reason"
        $output = @(& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -Command $command)
        $LASTEXITCODE | Should -Be 0
        $output | Should -Contain 'rows=1'
        $output | Should -Contain 'ok=False'
        $output | Should -Contain 'results=1'
        $output | Should -Contain 'state=unavailable'
        $output | Should -Contain 'reason=customer-config'
        $output | Should -Contain 'module=score-trend'
        $output | Should -Contain 'whatif=1/customer-config'
    }
}

Describe 'the descriptor of score-trend: the schema of the stage-descriptor contract' {

    It 'validates against stage-module-descriptor.schema.json with Test-Json' {
        $problem = @()
        $valid = Test-Json -Json $script:DescriptorText -Schema $script:SchemaText -ErrorAction SilentlyContinue -ErrorVariable problem
        $valid | Should -BeTrue -Because (@($problem | ForEach-Object { $_.Exception.Message }) -join '; ')
    }

    It 'refuses an empty object, so that the schema check is not one that answers true for every input' {
        Test-Json -Json '{}' -Schema $script:SchemaText -ErrorAction SilentlyContinue | Should -BeFalse
    }

    It 'refuses a copy of the descriptor that has <Defect>, so that the schema check can fail' -ForEach $script:Defect {
        $script:DescriptorText.Contains($Find) | Should -BeTrue -Because 'the text to replace must be there, or the defect is not planted'
        Test-Json -Json $script:DescriptorText.Replace($Find, $Replace) -Schema $script:SchemaText -ErrorAction SilentlyContinue | Should -BeFalse
    }

    It 'sits in the folder of its stage under its own name, and its script is a file of the module folder' {
        (Split-Path -Leaf (Split-Path -Parent $script:DescriptorPath)) | Should -BeExactly 'score'
        (Split-Path -Leaf $script:DescriptorPath) | Should -BeExactly 'score-trend.json'
        $script:Descriptor.id | Should -BeExactly 'score-trend'
        $script:Descriptor.stage | Should -BeExactly 'score'
        $script:Descriptor.implementation.script | Should -BeExactly 'score-trend.ps1'
        Test-Path -LiteralPath (Join-Path $script:SourceRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score' $script:Descriptor.implementation.script) -PathType Leaf | Should -BeTrue
    }
}

Describe 'the descriptor of score-trend: what the descriptor contract fixes' {

    It 'carries the members that the descriptor contract fixes' {
        $descriptor = $script:Descriptor
        $descriptor.tier | Should -BeExactly 'P3'
        $descriptor.group | Should -BeExactly 'recovery-score'
        $descriptor.status | Should -BeExactly 'in-development'
        $descriptor.stage | Should -BeExactly 'score'
        $descriptor.class | Should -BeExactly 'metrics-collector'
        $descriptor.maturity | Should -BeExactly 'ga'
        $descriptor.native | Should -BeTrue
        @($descriptor.appliesTo) | Should -Be @('environment')
        $descriptor.verdictSource | Should -BeExactly 'cloud-side'
        $descriptor.weight | Should -Be 0
        $descriptor.billing.model | Should -BeExactly 'none'
        $descriptor.billing.unit | Should -BeExactly 'none'
        @($descriptor.egress) | Should -HaveCount 0
        (@($descriptor.docs) -join ',') | Should -BeExactly 'S05,S10'
        @($descriptor.retires) | Should -HaveCount 0
    }

    It 'has the five CELL types, and in <CellType> it is off, advisory and never required' -ForEach $script:CellCase {
        $byCellType = $script:Descriptor.defaults.byCellType
        (@($byCellType.PSObject.Properties.Name) | Sort-Object) | Should -Be ($script:CellTypeName | Sort-Object)
        $cell = $byCellType.$CellType
        $cell.enabled | Should -BeOfType [bool]
        $cell.enabled | Should -BeFalse
        $cell.mode | Should -BeExactly 'advisory'
        $cell.required | Should -BeOfType [bool]
        $cell.required | Should -BeFalse
    }

    It 'has one role: the built-in Log Analytics Reader at the scope of the workspace, with a reason, in the shape of defender-ti.json' {
        $role = @($script:Descriptor.identityRoles)
        $role | Should -HaveCount 1
        $role[0].kind | Should -BeExactly 'builtin'
        $role[0].name | Should -BeExactly 'Log Analytics Reader'
        $role[0].scope | Should -BeExactly 'workspace'
        $role[0].reason | Should -Not -BeNullOrEmpty
        $role[0].PSObject.Properties.Name | Should -Not -Contain 'actions'
        $engine = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:CatalogRoot 'scan-engines' 'defender-ti.json'))) -Depth 30
        $same = @($engine.identityRoles | Where-Object { $_.name -ceq 'Log Analytics Reader' })
        $same | Should -HaveCount 1
        ($role[0].PSObject.Properties.Name -join ',') | Should -BeExactly ($same[0].PSObject.Properties.Name -join ',')
        $role[0].scope | Should -BeExactly $same[0].scope
    }

    It 'has one prerequisite, customer-config, that names the options, the workspace and the CELL' {
        $prerequisite = @($script:Descriptor.prerequisites)
        $prerequisite | Should -HaveCount 1
        $prerequisite[0].id | Should -BeExactly 'customer-config'
        $prerequisite[0].kind | Should -BeExactly 'customer-config'
        $prerequisite[0].description | Should -BeLike '*WorkspaceResourceId*'
        $prerequisite[0].description | Should -BeLike '*CellId*'
        $prerequisite[0].description | Should -BeLike '*unavailable(input-format)*'
    }

    It 'lists as its reasons exactly input-format, which the registry of canonical reasons does not list, and the reasons that the module gives besides it are canonical' {
        @($script:Descriptor.reasons) | Should -Be @('input-format')
        $registry = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:CatalogRoot 'stage-modules' 'canonical-registry.json'))) -Depth 20
        (@($registry.unavailableReasons) -ccontains 'input-format') | Should -BeFalse
        foreach ($word in @('customer-config', 'timeout', 'role', 'engine-error')) { (@($registry.unavailableReasons) -ccontains $word) | Should -BeTrue -Because "$word is canonical and needs no listing" }
    }

    It 'agrees with the result of its module on the stage, the class, the maturity and the id' {
        $folder = Join-Path $TestDrive ('agree-' + [guid]::NewGuid().ToString('N'))
        $context = New-TelemetryTrendContext -ArtifactsDir $folder -Workspace ''
        $result = Invoke-ScoreTrend -Context $context -Options @{}
        $result.module.id | Should -BeExactly $script:Descriptor.id
        $result.stage | Should -BeExactly $script:Descriptor.stage
        $result.module.class | Should -BeExactly $script:Descriptor.class
        $result.module.maturity | Should -BeExactly $script:Descriptor.maturity
    }
}

Describe 'the descriptor of score-trend: the options agree with the module that reads them' {

    It 'gives defaults that the module accepts and that are the defaults of the module' {
        $defaults = @{}
        foreach ($property in $script:Descriptor.options.defaults.PSObject.Properties) { $defaults[$property.Name] = $property.Value }
        InModuleScope -ModuleName ScoreTrend -Parameters @{ Defaults = $defaults } -ScriptBlock {
            $parsed = Get-TrendOption -Option $Defaults
            $parsed.Problem | Should -BeNullOrEmpty
            $parsed.LookbackDays | Should -Be 90
            $parsed.Window | Should -Be 10
            $parsed.MinDrills | Should -Be 3
            $parsed.TolerancePercent | Should -Be 10
            $Defaults.Keys.Count | Should -Be 5
        }
        ((@($defaults.Keys) | Sort-Object) -join ',') | Should -BeExactly 'lookbackDays,minDrills,timeoutMinutes,tolerancePercent,window'
    }

    It 'has a closed schema whose properties are the five options of the module and nothing else' {
        $schema = $script:Descriptor.options.schema
        $schema.type | Should -BeExactly 'object'
        $schema.additionalProperties | Should -BeOfType [bool]
        $schema.additionalProperties | Should -BeFalse
        $names = ((@($schema.properties.PSObject.Properties.Name) | Sort-Object) -join ',')
        $names | Should -BeExactly 'lookbackDays,minDrills,timeoutMinutes,tolerancePercent,window'
        InModuleScope -ModuleName ScoreTrend -Parameters @{ Expected = $names } -ScriptBlock {
            ((@($script:RunOptionName) | Sort-Object) -join ',') | Should -BeExactly $Expected
        }
        $schemaText = ConvertTo-Json -InputObject $schema -Depth 20 -Compress
        Test-Json -Json '{}' -Schema $schemaText -ErrorAction SilentlyContinue | Should -BeTrue
        Test-Json -Json '{"anything":1}' -Schema $schemaText -ErrorAction SilentlyContinue | Should -BeFalse
    }

    It 'gives <Name> the range <Low> to <High> in the schema and in the module: the ends are accepted and the next values are refused by both' -ForEach $script:OptionLimit {
        $schemaText = ConvertTo-Json -InputObject $script:Descriptor.options.schema -Depth 20 -Compress
        $probe = @(
            @{ Value = $Low; Accepted = $true }
            @{ Value = $High; Accepted = $true }
            @{ Value = ($Low - 1); Accepted = $false }
            @{ Value = ($High + 1); Accepted = $false }
        )
        foreach ($entry in $probe) {
            $text = '{"' + $Name + '":' + $entry.Value.ToString([System.Globalization.CultureInfo]::InvariantCulture) + '}'
            $fits = Test-Json -Json $text -Schema $schemaText -ErrorAction SilentlyContinue
            $fits | Should -Be $entry.Accepted -Because "the schema for $text"
            $option = @{ $Name = $entry.Value }
            if ($Name -ceq 'minDrills') { $option['window'] = 100 }
            if ($Name -ceq 'window') { $option['minDrills'] = 2 }
            $usable = InModuleScope -ModuleName ScoreTrend -Parameters @{ Option = $option } -ScriptBlock { $null -eq (Get-TrendOption -Option $Option).Problem }
            $usable | Should -Be $entry.Accepted -Because "the module for $text"
        }
    }

    It 'agrees on the type: a text is refused by both, and a fraction only for the options that are whole numbers' -ForEach $script:OptionLimit {
        $schemaText = ConvertTo-Json -InputObject $script:Descriptor.options.schema -Depth 20 -Compress
        Test-Json -Json ('{"' + $Name + '":"5"}') -Schema $schemaText -ErrorAction SilentlyContinue | Should -BeFalse
        $fraction = $Low + 0.5
        $text = '{"' + $Name + '":' + $fraction.ToString([System.Globalization.CultureInfo]::InvariantCulture) + '}'
        (Test-Json -Json $text -Schema $schemaText -ErrorAction SilentlyContinue) | Should -Be (-not $Whole)
        $usable = InModuleScope -ModuleName ScoreTrend -Parameters @{ Name = $Name; Value = $fraction } -ScriptBlock { $null -eq (Get-TrendOption -Option @{ $Name = $Value }).Problem }
        $usable | Should -Be (-not $Whole)
    }

    It 'leaves the rule that minDrills is not above window to the module: the schema, which has no cross-member rule, accepts what the module refuses' {
        $schemaText = ConvertTo-Json -InputObject $script:Descriptor.options.schema -Depth 20 -Compress
        Test-Json -Json '{"window":4,"minDrills":5}' -Schema $schemaText -ErrorAction SilentlyContinue | Should -BeTrue
        $problem = InModuleScope -ModuleName ScoreTrend -ScriptBlock { (Get-TrendOption -Option @{ window = 4; minDrills = 5 }).Problem }
        $problem | Should -BeExactly 'minDrills'
    }
}

Describe 'the descriptor of score-trend: the catalog reader' {

    It 'is read by Get-StageModuleCatalog from the real catalog in ordinal order, with every member as the file holds it' {
        $found = @(Get-StageModuleCatalog -CatalogRoot $script:CatalogRoot -Stage score)
        $id = @($found | ForEach-Object { $_.id })
        $id | Should -Contain 'score-trend'
        $sorted = [string[]]@($id)
        [array]::Sort($sorted, [System.StringComparer]::Ordinal)
        $id | Should -Be $sorted
        $descriptor = @($found | Where-Object { $_.id -ceq 'score-trend' })[0]
        ($descriptor.PSObject.Properties.Name -join '|') | Should -BeExactly ($script:Descriptor.PSObject.Properties.Name -join '|')
    }

    It 'holds its stage, id, class, maturity and group, and is in the catalog once' {
        (@($script:Descriptor.stage, $script:Descriptor.id, $script:Descriptor.class, $script:Descriptor.maturity, $script:Descriptor.group) -join '|') | Should -BeExactly 'score|score-trend|metrics-collector|ga|recovery-score'
        @(Get-ChildItem -LiteralPath (Join-Path $script:CatalogRoot 'stage-modules') -Recurse -Filter 'score-trend.json' -File) | Should -HaveCount 1
    }

    It 'is not enabled by default in the profile of any CELL type: Resolve-StageProfile gives the row off, advisory and not required' -ForEach $script:CellCase {
        $manifest = [pscustomobject]@{}
        $row = @(Resolve-StageProfile -Manifest $manifest -CellType $CellType -Stage score -CatalogRoot $script:CatalogRoot | Where-Object { $_.id -ceq 'score-trend' })
        $row | Should -HaveCount 1
        $row[0].enabled | Should -BeFalse
        $row[0].mode | Should -BeExactly 'advisory'
        $row[0].required | Should -BeFalse
    }
}
