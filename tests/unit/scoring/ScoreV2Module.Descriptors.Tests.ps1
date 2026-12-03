#Requires -Version 7.4
#Requires -Modules Pester

<#
.SYNOPSIS
    The two score engines target-comparison and score-v2: their entrypoints, their descriptors and the stage, id, class, maturity and group that each descriptor holds.

.DESCRIPTION
    The entrypoints: the surface that the orchestrator and the stage-module framework kit read (-Context, -Options, -Preflight), the rule for -WhatIf (SupportsShouldProcess, the one suppression of
    defender-ti.ps1, no ShouldProcess call, the words in the help), the plain imports, the commands that each script may call (nothing of Azure and nothing of the network) and, for score-v2,
    that the file is written in one function only. The descriptors: the schema of the stage-descriptor contract with controls that the check can fail, what the descriptor contract fixes member by member, the five CELL types (only
    required false and, for score-v2, enabled false are pinned: the rest of the defaults can change), how the catalog reader sees the two files, which stage, id, class, maturity and group each holds, and that input-format, which
    the registry does not list, gives exactly one registry warning. The behaviour of the modules is in TargetComparison.Module.Tests.ps1, ScoreV2Module.Tests.ps1 and
    ScoreV2Module.Errors.Tests.ps1.
#>

BeforeDiscovery {
    $script:Case = @(
        @{ Id = 'target-comparison'; Library = @('StageModule.Common.psm1'); Command = @('Import-Module', 'Join-Path', 'New-StageModuleResult', 'Set-StrictMode', 'Split-Path') }
        @{ Id = 'score-v2'; Library = @('StageModule.Common.psm1', 'ScoreV2.psm1'); Command = @('ConvertTo-Json', 'Get-ScoreV2', 'Import-Module', 'Join-Path', 'New-StageModuleResult', 'Set-StrictMode', 'Split-Path', 'Test-Json') }
    )
    $script:CellTypeName = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
    $script:CellCase = foreach ($id in @('target-comparison', 'score-v2')) { foreach ($type in $script:CellTypeName) { @{ Id = $id; CellType = $type } } }
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'Stage6ScoreV2TestSupport.ps1')
    $script:Import = Import-Stage6ModuleLibrary
    $script:RepoRoot = Get-Stage6RepoRoot
    $script:CatalogRoot = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog'
    $script:SchemaText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'))
    $script:CellTypeName = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')

    function Get-ScoreDescriptorText {
        param([Parameter(Mandatory)][string]$Id)

        [System.IO.File]::ReadAllText((Get-Stage6ModuleDescriptorPath -Id $Id))
    }
    function Read-ScoreDescriptor {
        param([Parameter(Mandatory)][string]$Id)

        ConvertFrom-Json -InputObject (Get-ScoreDescriptorText -Id $Id) -Depth 30
    }
    function Get-ScoreRegistry {
        ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:CatalogRoot 'stage-modules' 'canonical-registry.json'))) -Depth 20
    }
}

AfterAll {
    Remove-Stage6ModuleLibrary -State $script:Import
}

Describe 'the entrypoints of the two score engines: the surface that the orchestrator and the stage-module framework kit read' {

    It '<Id> has -Context (mandatory, a custom object), -Options (a hash table, optional) and -Preflight (a switch), and no other parameter of its own' -ForEach $script:Case {
        $command = Get-Command -Name (Get-Stage6ModuleScriptPath -Id $Id) -ErrorAction Stop
        $common = @([System.Management.Automation.PSCmdlet]::CommonParameters) + @([System.Management.Automation.PSCmdlet]::OptionalCommonParameters)
        $own = @($command.Parameters.Keys | Where-Object { $_ -cnotin $common })
        ($own | Sort-Object) | Should -Be @('Context', 'Options', 'Preflight')
        $command.Parameters['Context'].ParameterType | Should -Be ([System.Management.Automation.PSObject])
        $command.Parameters['Options'].ParameterType | Should -Be ([hashtable])
        $command.Parameters['Preflight'].ParameterType | Should -Be ([System.Management.Automation.SwitchParameter])
        $mandatory = @($command.Parameters.Keys | Where-Object { $_ -cnotin $common -and @($command.Parameters[$_].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count -gt 0 })
        $mandatory | Should -Be @('Context')
    }

    It '<Id> declares SupportsShouldProcess, carries the one PSShouldProcess suppression of defender-ti.ps1 and makes no ShouldProcess call' -ForEach $script:Case {
        $tree = Get-Stage6ModuleTree -Id $Id
        $attribute = @($tree.ParamBlock.Attributes)
        $binding = @($attribute | Where-Object { $_.TypeName.Name -ceq 'CmdletBinding' })
        $binding | Should -HaveCount 1
        @($binding[0].NamedArguments | Where-Object { $_.ArgumentName -ceq 'SupportsShouldProcess' }) | Should -HaveCount 1
        $suppress = @($attribute | Where-Object { $_.TypeName.Name -ceq 'Diagnostics.CodeAnalysis.SuppressMessageAttribute' })
        $suppress | Should -HaveCount 1
        $suppress[0].PositionalArguments[0].Value | Should -BeExactly 'PSShouldProcess'
        @($attribute) | Should -HaveCount 2
        $call = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member.Extent.Text -match '^Should(Process|Continue)$' }, $true))
        $call | Should -HaveCount 0
        $variable = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -cmatch '^(WhatIf|Confirm)(Preference)?$' }, $true))
        $variable | Should -HaveCount 0 -Because 'the script does not look at -WhatIf or -Confirm'
    }

    It '<Id> says in its help that -WhatIf is not looked at and that it makes no ShouldProcess call, and names itself in the synopsis' -ForEach $script:Case {
        $help = (Get-Stage6ModuleTree -Id $Id).GetHelpContent()
        $description = ($help.Description -replace '\s+', ' ')
        $description | Should -BeLikeExactly '*-WhatIf*the common parameter is accepted and this script does not look at it*'
        $description | Should -BeLikeExactly '*makes no ShouldProcess call*'
        $help.Synopsis | Should -BeLikeExactly "*$Id*"
        @($help.Parameters.Keys | Sort-Object) | Should -Be @('CONTEXT', 'OPTIONS', 'PREFLIGHT')
    }

    It '<Id> sets strict mode and stops on error, imports exactly its libraries from the library folder next to its own and never forces a reload' -ForEach $script:Case {
        $tree = Get-Stage6ModuleTree -Id $Id
        $text = $tree.Extent.Text
        $text | Should -Match 'Set-StrictMode -Version Latest'
        $text | Should -Match "\`$ErrorActionPreference = 'Stop'"
        $import = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Import-Module' }, $true))
        $import | Should -HaveCount $Library.Count
        foreach ($call in $import) {
            @($call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] }) | Should -HaveCount 0 -Because 'a plain import keeps the mock of a test and the module that the orchestrator holds'
        }
        $named = @($import | ForEach-Object { ($_.CommandElements[1].Extent.Text -replace '.*\x27(.+\.psm1)\x27.*', '$1') })
        ($named | Sort-Object) | Should -Be ($Library | Sort-Object)
    }

    It '<Id> calls only the commands of its own functions and these: <Command>, so nothing of Azure and nothing of the network' -ForEach $script:Case {
        $tree = Get-Stage6ModuleTree -Id $Id
        $own = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
        $called = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ -cnotin $own } | Sort-Object -Unique)
        $called | Should -Be ($Command | Sort-Object)
        $type = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.TypeExpressionAst] }, $true) | ForEach-Object { $_.TypeName.FullName } | Where-Object { $_ -cmatch '^System\.(Net|Diagnostics|Reflection|Management\.Automation\.Runspaces)' })
        $type | Should -HaveCount 0
    }

    It 'target-comparison touches no file at all: its script names no System.IO type' {
        $type = @((Get-Stage6ModuleTree -Id 'target-comparison').FindAll({ param($node) $node -is [System.Management.Automation.Language.TypeExpressionAst] }, $true) | ForEach-Object { $_.TypeName.FullName } | Where-Object { $_ -like 'System.IO*' })
        $type | Should -HaveCount 0
    }

    It 'score-v2 changes the disk in one function only (Write-ScoreModuleFile), and only through File.WriteAllText, File.Move and File.Delete of its own temporary file' {
        $tree = Get-Stage6ModuleTree -Id 'score-v2'
        $change = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Expression.Extent.Text -like '`[System.IO.*' -and $node.Member.Extent.Text -cnotin @('Exists', 'ReadAllText', 'Combine', 'GetDirectoryName', 'GetFullPath', 'IsPathFullyQualified', 'TrimEndingDirectorySeparator') }, $true))
        @($change | ForEach-Object { $_.Expression.Extent.Text + '::' + $_.Member.Extent.Text } | Sort-Object) | Should -Be @('[System.IO.File]::Delete', '[System.IO.File]::Move', '[System.IO.File]::WriteAllText')
        foreach ($node in $change) {
            $parent = $node.Parent
            while ($null -ne $parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $parent = $parent.Parent }
            $parent | Should -Not -BeNullOrEmpty
            $parent.Name | Should -BeExactly 'Write-ScoreModuleFile'
        }
    }

    It 'keeps both scripts and both descriptors to ASCII text and writes nothing to the host (the analyzer rule of the source files)' -ForEach $script:Case {
        foreach ($file in @((Get-Stage6ModuleScriptPath -Id $Id), (Get-Stage6ModuleDescriptorPath -Id $Id))) {
            $above = 0
            foreach ($byte in [System.IO.File]::ReadAllBytes($file)) { if ($byte -gt 127) { $above++ } }
            $above | Should -Be 0 -Because $file
        }
        [System.IO.File]::ReadAllText((Get-Stage6ModuleScriptPath -Id $Id)) | Should -Not -Match 'Write-Host'
    }

    It '<Id> answers -Preflight with nothing and loads its libraries by itself in a clean process' -ForEach $script:Case {
        $path = (Get-Stage6ModuleScriptPath -Id $Id).Replace("'", "''")
        $folder = Join-Path $TestDrive ('clean-' + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $folder -Force)
        $folderText = $folder.Replace("'", "''")
        $extension = "[pscustomobject]@{ StageResults = @(); Measured = [pscustomobject]@{ comparison = @() }; Targets = @(); Recommended = @(); Weights = @{}; Gates = @() }"
        $command = "`$context = [pscustomobject]@{ Extension = $extension; ArtifactsDir = '$folderText' }; `$none = @(& '$path' -Context `$context -Options @{} -Preflight); `$result = @(& '$path' -Context `$context -Options @{}); 'preflight=' + `$none.Count; 'results=' + `$result.Count; 'state=' + `$result[0].coverage.state; 'module=' + `$result[0].module.id"
        $output = @(& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -Command $command)
        $LASTEXITCODE | Should -Be 0
        $output | Should -Contain 'preflight=0'
        $output | Should -Contain 'results=1'
        $output | Should -Contain 'state=complete'
        $output | Should -Contain "module=$Id"
    }
}

Describe 'the descriptors of the two score engines: the schema of the stage-descriptor contract' {

    It '<Id> validates against stage-module-descriptor.schema.json with Test-Json' -ForEach $script:Case {
        $problem = @()
        $valid = Test-Json -Json (Get-ScoreDescriptorText -Id $Id) -Schema $script:SchemaText -ErrorAction SilentlyContinue -ErrorVariable problem
        $valid | Should -BeTrue -Because (@($problem | ForEach-Object { $_.Exception.Message }) -join '; ')
    }

    It 'refuses an empty object, so that the schema check is not one that answers true for every input' {
        Test-Json -Json '{}' -Schema $script:SchemaText -ErrorAction SilentlyContinue | Should -BeFalse
    }

    It 'refuses a copy of a descriptor that has <Defect>, so that the schema check can fail' -ForEach @(
        @{ Defect = 'a class that the schema does not list'; Find = '"class": "score-engine"'; Replace = '"class": "nonsense"' }
        @{ Defect = 'a CELL default that is required and advisory'; Find = '"required": false'; Replace = '"required": true' }
        @{ Defect = 'a member that the schema does not define'; Find = '"retires": []'; Replace = '"retires": [], "extra": 1' }
        @{ Defect = 'a group that is not two digits and a letter'; Find = '"group": "recovery-score"'; Replace = '"group": "14"' }
        @{ Defect = 'an option schema that is not of the type object'; Find = '"type": "object"'; Replace = '"type": "array"' }
        @{ Defect = 'no weight'; Find = '"weight": 0,'; Replace = '' }
    ) {
        foreach ($id in @('target-comparison', 'score-v2')) {
            $text = Get-ScoreDescriptorText -Id $id
            $text.Contains($Find) | Should -BeTrue -Because 'the text to replace must be there, or the defect is not planted'
            Test-Json -Json $text.Replace($Find, $Replace) -Schema $script:SchemaText -ErrorAction SilentlyContinue | Should -BeFalse -Because $id
        }
    }

    It '<Id> sits in the folder of its stage under its own name, and its script is a file of the module folder' -ForEach $script:Case {
        $path = Get-Stage6ModuleDescriptorPath -Id $Id
        (Split-Path -Leaf (Split-Path -Parent $path)) | Should -BeExactly 'score'
        $descriptor = Read-ScoreDescriptor -Id $Id
        $descriptor.id | Should -BeExactly $Id
        $descriptor.stage | Should -BeExactly 'score'
        $descriptor.implementation.script | Should -BeExactly "$Id.ps1"
        Test-Path -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score' $descriptor.implementation.script) -PathType Leaf | Should -BeTrue
    }
}

Describe 'the descriptors of the two score engines: what the descriptor contract fixes' {

    It '<Id> carries the members that the descriptor contract fixes' -ForEach $script:Case {
        $descriptor = Read-ScoreDescriptor -Id $Id
        $descriptor.tier | Should -BeExactly 'P1'
        $descriptor.group | Should -BeExactly 'recovery-score'
        $descriptor.status | Should -BeExactly 'in-development'
        $descriptor.stage | Should -BeExactly 'score'
        $descriptor.class | Should -BeExactly 'score-engine'
        $descriptor.maturity | Should -BeExactly 'ga'
        $descriptor.native | Should -BeTrue
        @($descriptor.appliesTo) | Should -Be @('environment')
        $descriptor.verdictSource | Should -BeExactly 'cloud-side'
        $descriptor.weight | Should -Be 0
        @($descriptor.prerequisites) | Should -HaveCount 0
        $descriptor.billing.model | Should -BeExactly 'none'
        @($descriptor.egress) | Should -HaveCount 0
        @($descriptor.identityRoles) | Should -HaveCount 0
        @($descriptor.docs) | Should -Be @('S05')
        @($descriptor.retires) | Should -HaveCount 0
    }

    It '<Id> has the five CELL types, and in <CellType> it is not required' -ForEach $script:CellCase {
        $byCellType = (Read-ScoreDescriptor -Id $Id).defaults.byCellType
        (@($byCellType.PSObject.Properties.Name) | Sort-Object) | Should -Be ($script:CellTypeName | Sort-Object)
        $value = $byCellType.$CellType.required
        $value | Should -BeOfType [bool]
        $value | Should -BeFalse
    }

    It 'score-v2 is off in <CellType>: ScoreV2 is opt-in, and a profile or an operator switches it on (enabled and mode of the rest are not pinned)' -ForEach @(
        @{ CellType = 'validation-twin' }
        @{ CellType = 'recovery-twin-ephemeral' }
        @{ CellType = 'recovery-twin-persistent' }
        @{ CellType = 'forensic' }
        @{ CellType = 'analytics' }
    ) {
        $value = (Read-ScoreDescriptor -Id 'score-v2').defaults.byCellType.$CellType.enabled
        $value | Should -BeOfType [bool]
        $value | Should -BeFalse
    }

    It '<Id> has no option: empty defaults and a closed option schema with no property, which refuses any option and accepts none' -ForEach $script:Case {
        $options = (Read-ScoreDescriptor -Id $Id).options
        @($options.defaults.PSObject.Properties) | Should -HaveCount 0
        $options.schema.type | Should -BeExactly 'object'
        $options.schema.additionalProperties | Should -BeOfType [bool]
        $options.schema.additionalProperties | Should -BeFalse
        @($options.schema.properties.PSObject.Properties) | Should -HaveCount 0
        $schemaText = ConvertTo-Json -InputObject $options.schema -Depth 20 -Compress
        Test-Json -Json '{}' -Schema $schemaText -ErrorAction SilentlyContinue | Should -BeTrue
        Test-Json -Json '{"anything":1}' -Schema $schemaText -ErrorAction SilentlyContinue | Should -BeFalse
    }

    It '<Id> lists as its reasons exactly input-format, which the registry of canonical reasons does not list' -ForEach $script:Case {
        @((Read-ScoreDescriptor -Id $Id).reasons) | Should -Be @('input-format')
        $registry = Get-ScoreRegistry
        (@($registry.unavailableReasons) -ccontains 'input-format') | Should -BeFalse
        foreach ($word in @('customer-config', 'engine-error')) { (@($registry.unavailableReasons) -ccontains $word) | Should -BeTrue -Because "$word is canonical and needs no listing" }
    }

    It '<Id> agrees with the result of its module on the stage, the class and the maturity' -ForEach $script:Case {
        $descriptor = Read-ScoreDescriptor -Id $Id
        $folder = Join-Path $TestDrive ('agree-' + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $folder -Force)
        $context = New-Stage6ModuleContext -Extension (Get-Stage6ModuleExtension) -ArtifactsDir $folder
        $result = @(Invoke-Stage6Module -Id $Id -Context $context)[0]
        $result.module.id | Should -BeExactly $descriptor.id
        $result.stage | Should -BeExactly $descriptor.stage
        $result.module.class | Should -BeExactly $descriptor.class
        $result.module.maturity | Should -BeExactly $descriptor.maturity
    }
}

Describe 'the descriptors of the two score engines: the catalog reader and the registry' {

    It 'are read by Get-StageModuleCatalog from the real catalog in ordinal order, with every member as the file holds it' {
        $found = @(Get-StageModuleCatalog -CatalogRoot $script:CatalogRoot -Stage score)
        $id = @($found | ForEach-Object { $_.id })
        $id | Should -Contain 'target-comparison'
        $id | Should -Contain 'score-v2'
        [array]::IndexOf($id, 'score-v2') | Should -BeLessThan ([array]::IndexOf($id, 'target-comparison'))
        $sorted = [string[]]@($id)
        [array]::Sort($sorted, [System.StringComparer]::Ordinal)
        $id | Should -Be $sorted
        foreach ($name in @('target-comparison', 'score-v2')) {
            $descriptor = @($found | Where-Object { $_.id -ceq $name })[0]
            ($descriptor.PSObject.Properties.Name -join '|') | Should -BeExactly ((Read-ScoreDescriptor -Id $name).PSObject.Properties.Name -join '|')
        }
    }

    It 'hold, target-comparison first, their stage, id, class, maturity and group, and each id is in the catalog once' {
        $row = [System.Collections.Generic.List[string]]::new()
        foreach ($name in @('target-comparison', 'score-v2')) {
            $descriptor = Read-ScoreDescriptor -Id $name
            $row.Add((@($descriptor.stage, $descriptor.id, $descriptor.class, $descriptor.maturity, $descriptor.group) -join '|'))
            @(Get-ChildItem -LiteralPath (Join-Path $script:CatalogRoot 'stage-modules') -Recurse -Filter "$name.json" -File) | Should -HaveCount 1
        }
        $row[0] | Should -BeExactly 'score|target-comparison|score-engine|ga|recovery-score'
        $row[1] | Should -BeExactly 'score|score-v2|score-engine|ga|recovery-score'
    }

    It 'give exactly one registry warning for unavailable(input-format), which the registry does not list, and none for the canonical reasons they also give' -ForEach $script:Case {
        $folder = Join-Path $TestDrive ('warn-' + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $folder -Force)
        $bad = New-Stage6ModuleContext -Extension (Get-Stage6ModuleExtension -Override @{ Measured = 'nothing'; StageResults = $null }) -ArtifactsDir $folder
        $refused = @(Invoke-Stage6Module -Id $Id -Context $bad)[0]
        $refused.coverage.reason | Should -BeExactly 'input-format'
        $check = Test-StageModuleResult -Result $refused
        $check.Valid | Should -BeTrue
        @($check.Warnings) | Should -HaveCount 1
        $check.Warnings[0] | Should -BeExactly "coverage/reason: the unavailable reason 'input-format' is not in the canonical registry"
        $unusable = @(Invoke-Stage6Module -Id $Id -Context (New-Stage6ModuleContext -Extension (Get-Stage6ModuleExtension) -ArtifactsDir $folder) -Option @{ x = 1 })[0]
        $unusable.coverage.reason | Should -BeExactly 'customer-config'
        @((Test-StageModuleResult -Result $unusable).Warnings) | Should -HaveCount 0
    }
}
