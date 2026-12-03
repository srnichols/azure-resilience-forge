#Requires -Version 7.4
#Requires -Modules Pester

<#
.SYNOPSIS
    Get-ScoreV2Input: the shapes of its four results.

.DESCRIPTION
    The builder turns the records of a run, the pool result, the resolved profile and the descriptors into StageResults, Recommended, Weights and Gates. This file holds the surface, the
    shape of the result, StageResults (what each record gives, the legacy item, the order), Weights, Recommended (the set R of the descriptors and the set E of the profile, minus what ran,
    the providers and the weight 0) and Gates (only the exact word passed passes). The refusals and the purity are in ScoreInput.Input.Tests.ps1, the properties in
    ScoreInput.Properties.Tests.ps1 and the proof that the output feeds Get-ScoreV2 in ScoreInput.Interface.Tests.ps1.
#>

BeforeDiscovery {
    $script:CellTypeCase = @(
        @{ CellType = 'validation-twin' }
        @{ CellType = 'recovery-twin-ephemeral' }
        @{ CellType = 'recovery-twin-persistent' }
        @{ CellType = 'forensic' }
        @{ CellType = 'analytics' }
    )
    $script:NotPassedCase = @(
        @{ Case = 'the word failed'; Outcome = 'failed' }
        @{ Case = 'the word passed in capitals'; Outcome = 'PASSED' }
        @{ Case = 'the word Passed'; Outcome = 'Passed' }
        @{ Case = 'the word passed with a space after it'; Outcome = 'passed ' }
        @{ Case = 'the word pass'; Outcome = 'pass' }
        @{ Case = 'an empty text'; Outcome = '' }
        @{ Case = 'null'; Outcome = $null }
        @{ Case = 'the number 0'; Outcome = 0 }
        @{ Case = 'the Boolean true'; Outcome = $true }
        @{ Case = 'the word passed followed by a zero-width space'; Outcome = ("passed" + [char]0x200B) }
        @{ Case = 'the word passed with a capital last letter'; Outcome = 'passeD' }
        @{ Case = 'a list that holds passed'; Outcome = @('passed') }
    )
    $script:StageResultsOrderCase = @(
        @{ Case = 'the order of the stages, whatever the order of the records'; Stages = @('functional', 'scan', 'integrity', 'restore', 'deploy', 'protect') }
        @{ Case = 'the order of the records the other way round'; Stages = @('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional') }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ScoreInputTestSupport.ps1')
    $script:Import = Import-ScoreInputModule

    function Get-InputOf {
        # The result of the builder for the arguments that the test names (the rest empty), with the CELL type validation-twin unless it is given.
        param(
            [object[]]$Record = @(),
            [AllowNull()][object]$Pool = $null,
            [object[]]$Row = @(),
            [object[]]$Descriptor = @(),
            [string]$CellType = 'validation-twin'
        )
        Get-ScoreV2Input -Records $Record -PoolResult $Pool -Profile $Row -Catalog $Descriptor -CellType $CellType
    }
    function Get-StageResultKey {
        # "stage/id" of each item of a list of results, the stage as the engine reads it (an engine item is scan; a legacy item has no id).
        param([Parameter(Mandatory)][object[]]$Item)
        foreach ($entry in $Item) {
            $id = ''
            $stage = ''
            if ($entry -is [System.Collections.IDictionary]) {
                if ($entry.Contains('module')) { $id = $entry['module']['id'] }
                if ($entry.Contains('engine')) { $id = $entry['engine']['id'] }
                $stage = if ($entry.Contains('stage')) { $entry['stage'] } else { 'scan' }
            }
            else {
                $stage = [string]$entry.stage
            }
            '{0}/{1}' -f $stage, $id
        }
    }
    function Get-RecommendedKey {
        param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Item)
        @($Item | ForEach-Object { '{0}/{1}' -f $_.stage, $_.module })
    }
}

AfterAll {
    Remove-ScoreInputModule -State $script:Import
}

Describe 'Get-ScoreV2Input: the surface' {
    It 'is exported alone by ScoreInput, with the five parameters and CmdletBinding' {
        $module = Get-Module -Name 'ScoreInput'
        (@($module.ExportedCommands.Keys | Sort-Object) -join ',') | Should -BeExactly 'Get-ScoreV2Input'
        @($module.ExportedVariables.Keys).Count | Should -Be 0
        @($module.ExportedAliases.Keys).Count | Should -Be 0
        $command = Get-Command -Name 'Get-ScoreV2Input' -Module 'ScoreInput'
        $common = [System.Management.Automation.Cmdlet]::CommonParameters + [System.Management.Automation.Cmdlet]::OptionalCommonParameters
        @($command.Parameters.Keys | Where-Object { $_ -cnotin $common }) | Should -Be @('Records', 'PoolResult', 'Profile', 'Catalog', 'CellType')
        $command.CmdletBinding | Should -BeTrue
        foreach ($name in 'Records', 'PoolResult', 'Profile', 'Catalog', 'CellType') {
            @($command.Parameters[$name].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] })[0].Mandatory | Should -BeTrue -Because "the parameter $name is mandatory"
        }
    }

    It 'returns the four members in the order StageResults, Recommended, Weights, Gates, with their types, for an empty run' {
        $result = Get-InputOf

        @($result.PSObject.Properties.Name) | Should -Be @('StageResults', 'Recommended', 'Weights', 'Gates')
        ($result.StageResults -is [object[]]) | Should -BeTrue
        $result.StageResults.Count | Should -Be 0
        ($result.Recommended -is [object[]]) | Should -BeTrue
        $result.Recommended.Count | Should -Be 0
        ($result.Weights -is [System.Collections.Specialized.OrderedDictionary]) | Should -BeTrue
        $result.Weights.Count | Should -Be 0
        ($result.Gates -is [string[]]) | Should -BeTrue
        $result.Gates.Count | Should -Be 0
    }
}

Describe 'Get-ScoreV2Input: StageResults' {
    It 'takes the module results of every record, the protect record included, the engines of a the scan specification result and the results of the pool' {
        $protect = Get-ScoreInputResult -Stage 'protect' -Id 'protect-check'
        $restore = Get-ScoreInputResult -Stage 'restore' -Id 'restore-x'
        $engineA = Get-ScoreInputResult -Id 'a-engine' -Engine
        $engineB = Get-ScoreInputResult -Id 'b-engine' -Engine
        $poolItem = Get-ScoreInputResult -Stage 'score' -Id 'rto-collector'

        $result = Get-InputOf -Pool (Get-ScoreInputPool -Result @($poolItem)) -Record @(
            (Get-ScoreInputRecordEntry -Stage 'protect' -ModuleResult @($protect))
            (Get-ScoreInputRecordEntry -Stage 'restore' -ModuleResult @($restore))
            (Get-ScoreInputRecordEntry -Stage 'scan' -Engine @($engineB, $engineA) -Scores @{ securityHealth = 0.9 })
        )

        $result.StageResults.Count | Should -Be 5
        @(Get-StageResultKey -Item $result.StageResults) | Should -Be @('protect/protect-check', 'restore/restore-x', 'scan/a-engine', 'scan/b-engine', 'score/rto-collector')
        [object]::ReferenceEquals($result.StageResults[0], $protect) | Should -BeTrue
        [object]::ReferenceEquals($result.StageResults[2], $engineA) | Should -BeTrue
        [object]::ReferenceEquals($result.StageResults[4], $poolItem) | Should -BeTrue
    }

    It 'does not turn the top-level scores of a record that has module results or engines into an item' {
        $result = Get-InputOf -Record @(
            (Get-ScoreInputRecordEntry -Stage 'restore' -ModuleResult @((Get-ScoreInputResult -Stage 'restore' -Id 'restore-x')) -Scores @{ dataHealth = 0.9 })
            (Get-ScoreInputRecordEntry -Stage 'scan' -Engine @((Get-ScoreInputResult -Id 'a-engine' -Engine)) -Scores @{ securityHealth = 0.9 })
        )
        $result.StageResults.Count | Should -Be 2
        @(Get-StageResultKey -Item $result.StageResults) | Should -Be @('restore/restore-x', 'scan/a-engine')
    }

    It 'turns a record that has only a scores object into one legacy item {stage, scores} with the stage of the record' {
        $scores = [pscustomobject]@{ dataHealth = 0.9; infraHealth = 0.8; recoveryHealth = 0.7; securityHealth = 0.6 }

        $result = Get-InputOf -Record @((Get-ScoreInputRecordEntry -Stage 'integrity' -Scores $scores))

        $result.StageResults.Count | Should -Be 1
        $item = $result.StageResults[0]
        @($item.PSObject.Properties.Name) | Should -Be @('stage', 'scores')
        $item.stage | Should -BeExactly 'integrity'
        [object]::ReferenceEquals($item.scores, $scores) | Should -BeTrue
    }

    It 'gives no item for a record that has an empty module list and a scores object, one that has a null scores object, and one that has nothing' {
        $result = Get-InputOf -Record @(
            (Get-ScoreInputRecordEntry -Stage 'restore' -ModuleResult @() -Scores @{ dataHealth = 0.9 })
            (Get-ScoreInputRecordEntry -Stage 'integrity' -Scores $null)
            (Get-ScoreInputRecordEntry -Stage 'functional')
            (Get-ScoreInputRecordEntry -Stage 'scan' -Engine @())
        )
        $result.StageResults.Count | Should -Be 0
    }

    It 'sorts by the stage order of the score definition: <Case>' -ForEach $script:StageResultsOrderCase {
        $record = foreach ($stage in $Stages) { Get-ScoreInputRecordEntry -Stage $stage -ModuleResult @((Get-ScoreInputResult -Stage $stage -Id "mod-$stage")) }
        $result = Get-InputOf -Record @($record) -Pool (Get-ScoreInputPool -Result @((Get-ScoreInputResult -Stage 'score' -Id 'rto-collector')))
        @(Get-StageResultKey -Item $result.StageResults) | Should -Be @('protect/mod-protect', 'deploy/mod-deploy', 'restore/mod-restore', 'integrity/mod-integrity', 'scan/mod-scan', 'functional/mod-functional', 'score/rto-collector')
    }

    It 'sorts the modules of a stage by module id in the ordinal order, so a capital letter comes first' {
        $ids = @('b-mod', 'a-mod', 'B-mod', 'a-mod-2', 'a-mod-10', 'a-mod-1')
        $result = Get-InputOf -Record @((Get-ScoreInputRecordEntry -Stage 'functional' -ModuleResult @($ids | ForEach-Object { Get-ScoreInputResult -Stage 'functional' -Id $_ })))
        @(Get-StageResultKey -Item $result.StageResults) | Should -Be @('functional/B-mod', 'functional/a-mod', 'functional/a-mod-1', 'functional/a-mod-10', 'functional/a-mod-2', 'functional/b-mod')
    }

    It 'sorts an engine result as stage scan wherever its record is, and a result by the stage it names' {
        $result = Get-InputOf -Record @(
            (Get-ScoreInputRecordEntry -Stage 'functional' -ModuleResult @((Get-ScoreInputResult -Stage 'functional' -Id 'f-mod'), (Get-ScoreInputResult -Id 'e-engine' -Engine)))
            (Get-ScoreInputRecordEntry -Stage 'protect' -ModuleResult @((Get-ScoreInputResult -Stage 'deploy' -Id 'p-mod')))
        )
        @(Get-StageResultKey -Item $result.StageResults) | Should -Be @('deploy/p-mod', 'scan/e-engine', 'functional/f-mod')
    }

    It 'keeps a list of one result as a list of one' {
        $result = Get-InputOf -Record @((Get-ScoreInputRecordEntry -Stage 'restore' -ModuleResult @((Get-ScoreInputResult -Stage 'restore' -Id 'only-one'))))
        ($result.StageResults -is [object[]]) | Should -BeTrue
        $result.StageResults.Count | Should -Be 1
    }

    It 'adds the legacy item of a scores-only record next to the module results of the other records' {
        $result = Get-InputOf -Record @(
            (Get-ScoreInputRecordEntry -Stage 'integrity' -Scores @{ dataHealth = 0.8 })
            (Get-ScoreInputRecordEntry -Stage 'restore' -ModuleResult @((Get-ScoreInputResult -Stage 'restore' -Id 'restore-x')))
        )
        @(Get-StageResultKey -Item $result.StageResults) | Should -Be @('restore/restore-x', 'integrity/')
    }
}

Describe 'Get-ScoreV2Input: Weights' {
    It 'holds every descriptor of the catalog, sorted by id in the ordinal order, as a double' {
        $catalog = @(
            (Get-ScoreInputDescriptor -Id 'posture-scan' -Stage 'scan' -Weight 2)
            (Get-ScoreInputDescriptor -Id 'malware-scan' -Stage 'scan' -Weight 3)
            (Get-ScoreInputDescriptor -Id 'rto-collector' -Stage 'score' -Weight 0)
            (Get-ScoreInputDescriptor -Id 'twin-builder' -Stage 'deploy' -Weight 1)
            (Get-ScoreInputDescriptor -Id 'Odd-Id' -Stage 'functional' -Weight 0.5)
        )

        $weights = (Get-InputOf -Descriptor $catalog).Weights

        @($weights.Keys) | Should -Be @('Odd-Id', 'malware-scan', 'posture-scan', 'rto-collector', 'twin-builder')
        $weights['malware-scan'] | Should -Be 3
        $weights['posture-scan'] | Should -Be 2
        $weights['rto-collector'] | Should -Be 0
        $weights['twin-builder'] | Should -Be 1
        $weights['Odd-Id'] | Should -Be 0.5
        foreach ($key in $weights.Keys) { $weights[$key] | Should -BeOfType ([double]) }
    }

    It 'gives the weight 1 to a descriptor with no weight and to one whose weight is not a finite number, and keeps 0 as 0: <Case>' -ForEach @(
        @{ Case = 'no weight member'; NoWeight = $true; Weight = $null; Expected = 1.0 }
        @{ Case = 'a null weight'; NoWeight = $false; Weight = $null; Expected = 1.0 }
        @{ Case = 'a weight that is text'; NoWeight = $false; Weight = '3'; Expected = 1.0 }
        @{ Case = 'a weight that is a Boolean'; NoWeight = $false; Weight = $true; Expected = 1.0 }
        @{ Case = 'a weight that is NaN'; NoWeight = $false; Weight = [double]::NaN; Expected = 1.0 }
        @{ Case = 'a weight that is infinite'; NoWeight = $false; Weight = [double]::PositiveInfinity; Expected = 1.0 }
        @{ Case = 'a weight of 0 as an integer'; NoWeight = $false; Weight = 0; Expected = 0.0 }
        @{ Case = 'a weight of 0 as a double'; NoWeight = $false; Weight = 0.0; Expected = 0.0 }
        @{ Case = 'a weight of 0 as a decimal'; NoWeight = $false; Weight = [decimal]0; Expected = 0.0 }
        @{ Case = 'a weight that is a long'; NoWeight = $false; Weight = [long]4; Expected = 4.0 }
        @{ Case = 'a weight that is a single'; NoWeight = $false; Weight = [single]2.5; Expected = 2.5 }
    ) {
        $descriptor = if ($NoWeight) { Get-ScoreInputDescriptor -Id 'x-mod' -Stage 'scan' -NoWeight } else { Get-ScoreInputDescriptor -Id 'x-mod' -Stage 'scan' -Weight $Weight }
        $weights = (Get-InputOf -Descriptor @($descriptor)).Weights
        $weights.Count | Should -Be 1
        $weights['x-mod'] | Should -BeOfType ([double])
        $weights['x-mod'] | Should -Be $Expected
    }

    It 'reads a descriptor that is a custom object, as ConvertFrom-Json makes it' {
        $json = ConvertTo-Json -InputObject (Get-ScoreInputDescriptor -Id 'json-mod' -Stage 'scan' -Weight 3 -RecommendedFor @('validation-twin')) -Depth 8
        $descriptor = ConvertFrom-Json -InputObject $json
        $result = Get-InputOf -Descriptor @($descriptor)
        $result.Weights['json-mod'] | Should -Be 3
        @(Get-RecommendedKey -Item $result.Recommended) | Should -Be @('scan/json-mod')
    }
}

Describe 'Get-ScoreV2Input: Recommended' {
    BeforeAll {
        $script:Catalog = @(
            (Get-ScoreInputDescriptor -Id 'malware-scan' -Stage 'scan' -Class 'malware' -Weight 3 -RecommendedFor @('validation-twin', 'forensic'))
            (Get-ScoreInputDescriptor -Id 'posture-scan' -Stage 'scan' -Class 'posture' -Weight 2 -RecommendedFor @('validation-twin'))
            (Get-ScoreInputDescriptor -Id 'optional-scan' -Stage 'scan' -Class 'classification' -Weight 1)
            (Get-ScoreInputDescriptor -Id 'zero-scan' -Stage 'scan' -Class 'ai-triage' -Weight 0 -RecommendedFor @('validation-twin'))
            (Get-ScoreInputDescriptor -Id 'vm-provider' -Stage 'restore' -Class 'restore-provider' -Weight 1 -RecommendedFor @('validation-twin'))
            (Get-ScoreInputDescriptor -Id 'restore-cleanup' -Stage 'restore' -Class 'restore-cleanup' -Weight 1 -RecommendedFor @('validation-twin'))
            (Get-ScoreInputDescriptor -Id 'twin-builder' -Stage 'deploy' -Class 'twin-builder' -Weight 1 -RecommendedFor @('validation-twin'))
            (Get-ScoreInputDescriptor -Id 'rto-collector' -Stage 'score' -Class 'metrics-collector' -Weight 0 -RecommendedFor @('validation-twin'))
            (Get-ScoreInputDescriptor -Id 'respond-hook' -Stage 'respond' -Class 'responder' -Weight 1 -RecommendedFor @('validation-twin'))
        )
    }

    It 'lists the modules that the descriptors recommend for the CELL type and that have no result, with the weight of the descriptor, sorted' {
        $result = Get-InputOf -Descriptor $script:Catalog

        @(Get-RecommendedKey -Item $result.Recommended) | Should -Be @('deploy/twin-builder', 'restore/restore-cleanup', 'scan/malware-scan', 'scan/posture-scan')
        $result.Recommended[2].weight | Should -Be 3
        $result.Recommended[3].weight | Should -Be 2
        ($result.Recommended -is [object[]]) | Should -BeTrue
        @($result.Recommended[0].PSObject.Properties.Name) | Should -Be @('stage', 'module', 'weight')
        $result.Recommended[0].weight | Should -BeOfType ([double])
    }

    It 'is decided by the CELL type: <CellType>' -ForEach $script:CellTypeCase {
        $expected = switch ($CellType) {
            'validation-twin' { @('deploy/twin-builder', 'restore/restore-cleanup', 'scan/malware-scan', 'scan/posture-scan') }
            'forensic' { @('scan/malware-scan') }
            default { @() }
        }
        @(Get-RecommendedKey -Item (Get-InputOf -Descriptor $script:Catalog -CellType $CellType).Recommended) | Should -Be @($expected)
    }

    It 'lists a module that the profile enables although the descriptors do not recommend it, with the weight of the descriptor' {
        $result = Get-InputOf -Descriptor $script:Catalog -Row @((Get-ScoreInputRow -Id 'optional-scan' -Stage 'scan' -Enabled $true))
        @(Get-RecommendedKey -Item $result.Recommended) | Should -Contain 'scan/optional-scan'
        @($result.Recommended | Where-Object { $_.module -ceq 'optional-scan' })[0].weight | Should -Be 1
    }

    It 'lists a module that the profile switches off and the descriptors recommend, so that switching a module off never raises the score' {
        $result = Get-InputOf -Descriptor $script:Catalog -Row @((Get-ScoreInputRow -Id 'posture-scan' -Stage 'scan' -Enabled $false -Recommended $true))
        @(Get-RecommendedKey -Item $result.Recommended) | Should -Contain 'scan/posture-scan'
        $without = Get-InputOf -Descriptor $script:Catalog
        @(Get-RecommendedKey -Item $result.Recommended) | Should -Be @(Get-RecommendedKey -Item $without.Recommended)
    }

    It 'lists a module that the descriptors recommend whatever its row says, even a row that is neither enabled nor flagged recommended, because the set of the descriptors does not come from the rows' {
        $without = Get-InputOf -Descriptor $script:Catalog
        $result = Get-InputOf -Descriptor $script:Catalog -Row @((Get-ScoreInputRow -Id 'posture-scan' -Stage 'scan' -Enabled $false -Recommended $false))
        @(Get-RecommendedKey -Item $result.Recommended) | Should -Contain 'scan/posture-scan'
        @(Get-RecommendedKey -Item $result.Recommended) | Should -Be @(Get-RecommendedKey -Item $without.Recommended)
    }

    It 'never lists a module that ran, whatever state its result is in: <State>' -ForEach @(
        @{ State = 'complete' }, @{ State = 'partial' }, @{ State = 'skipped' }, @{ State = 'unavailable' }, @{ State = 'not-applicable' }
    ) {
        $ran = Get-ScoreInputResult -Stage 'scan' -Id 'malware-scan' -State $State
        $result = Get-InputOf -Descriptor $script:Catalog -Record @((Get-ScoreInputRecordEntry -Stage 'scan' -ModuleResult @($ran)))
        @(Get-RecommendedKey -Item $result.Recommended) | Should -Not -Contain 'scan/malware-scan'
        @(Get-RecommendedKey -Item $result.Recommended) | Should -Contain 'scan/posture-scan'
    }

    It 'never lists a module that has the result of an engine (a the scan specification result) or a result in another record than its stage' {
        $result = Get-InputOf -Descriptor $script:Catalog -Record @(
            (Get-ScoreInputRecordEntry -Stage 'scan' -Engine @((Get-ScoreInputResult -Id 'malware-scan' -Engine)))
            (Get-ScoreInputRecordEntry -Stage 'functional' -ModuleResult @((Get-ScoreInputResult -Stage 'deploy' -Id 'twin-builder')))
        )
        @(Get-RecommendedKey -Item $result.Recommended) | Should -Be @('restore/restore-cleanup', 'scan/posture-scan')
    }

    It 'never lists a module of the class restore-provider, even when the profile enables it and the descriptors recommend it' {
        $result = Get-InputOf -Descriptor $script:Catalog -Row @((Get-ScoreInputRow -Id 'vm-provider' -Stage 'restore' -Enabled $true -Recommended $true -Class 'restore-provider'))
        @(Get-RecommendedKey -Item $result.Recommended) | Should -Not -Contain 'restore/vm-provider'
    }

    It 'never lists a module of weight 0, a module of the stages score and respond, or a row of a stage that is none of the eight' {
        $result = Get-InputOf -Descriptor $script:Catalog -Row @(
            (Get-ScoreInputRow -Id 'zero-scan' -Stage 'scan' -Enabled $true)
            (Get-ScoreInputRow -Id 'rto-collector' -Stage 'score' -Enabled $true)
            (Get-ScoreInputRow -Id 'respond-hook' -Stage 'respond' -Enabled $true)
            (Get-ScoreInputRow -Id 'odd-mod' -Stage 'unknown-stage' -Enabled $true)
            (Get-ScoreInputRow -Id 'row-zero' -Stage 'functional' -Enabled $true -Weight 0)
        )
        $keys = @(Get-RecommendedKey -Item $result.Recommended)
        foreach ($notListed in 'scan/zero-scan', 'score/rto-collector', 'respond/respond-hook', 'unknown-stage/odd-mod', 'functional/row-zero') { $keys | Should -Not -Contain $notListed }
    }

    It 'lists a module that only the profile knows, with the weight of its row and the weight 1 when the row has none' {
        $result = Get-InputOf -Row @(
            (Get-ScoreInputRow -Id 'row-weight' -Stage 'functional' -Enabled $true -Weight 4)
            (Get-ScoreInputRow -Id 'row-plain' -Stage 'functional' -Enabled $true)
            (Get-ScoreInputRow -Id 'row-flag' -Stage 'integrity' -Enabled $false -Recommended $true -Weight 0.5)
            (Get-ScoreInputRow -Id 'row-off' -Stage 'integrity' -Enabled $false)
            (Get-ScoreInputRow -Id 'row-negative' -Stage 'integrity' -Enabled $true -Weight ([int]-2))
        )
        @(Get-RecommendedKey -Item $result.Recommended) | Should -Be @('integrity/row-flag', 'functional/row-plain', 'functional/row-weight')
        $result.Recommended[0].weight | Should -Be 0.5
        $result.Recommended[1].weight | Should -Be 1
        $result.Recommended[2].weight | Should -Be 4
    }

    It 'counts only the Boolean true of enabled, of recommended and of the default of the descriptor' {
        $catalog = @(
            (Get-ScoreInputDescriptor -Id 'text-default' -Stage 'scan' -Weight 1)
            (Get-ScoreInputDescriptor -Id 'good-default' -Stage 'scan' -Weight 1 -RecommendedFor @('validation-twin'))
        )
        $catalog[0]['defaults']['byCellType']['validation-twin']['enabled'] = 'true'
        $result = Get-InputOf -Descriptor $catalog -Row @(
            (Get-ScoreInputRow -Id 'enabled-text' -Stage 'functional' -Enabled 'true')
            (Get-ScoreInputRow -Id 'enabled-one' -Stage 'functional' -Enabled 1)
            (Get-ScoreInputRow -Id 'recommended-text' -Stage 'functional' -Enabled $false -Recommended 'true')
            (Get-ScoreInputRow -Id 'enabled-true' -Stage 'functional' -Enabled $true)
        )
        @(Get-RecommendedKey -Item $result.Recommended) | Should -Be @('scan/good-default', 'functional/enabled-true')
    }

    It 'reads a descriptor with no defaults, with defaults that are no object and with no entry for the CELL type as one that recommends nothing' {
        $catalog = @(
            @{ id = 'no-defaults'; stage = 'scan'; weight = 1 }
            @{ id = 'odd-defaults'; stage = 'scan'; weight = 1; defaults = 'x' }
            @{ id = 'no-type'; stage = 'scan'; weight = 1; defaults = @{ byCellType = @{ forensic = @{ enabled = $true } } } }
            @{ id = 'no-enabled'; stage = 'scan'; weight = 1; defaults = @{ byCellType = @{ 'validation-twin' = @{ mode = 'gate' } } } }
        )
        (Get-InputOf -Descriptor $catalog).Recommended.Count | Should -Be 0
    }

    It 'sorts by the stage order of the score definition and then by module id in the ordinal order' {
        $catalog = @(
            (Get-ScoreInputDescriptor -Id 'z-last' -Stage 'functional' -RecommendedFor @('validation-twin'))
            (Get-ScoreInputDescriptor -Id 'b-scan' -Stage 'scan' -RecommendedFor @('validation-twin'))
            (Get-ScoreInputDescriptor -Id 'B-scan' -Stage 'scan' -RecommendedFor @('validation-twin'))
            (Get-ScoreInputDescriptor -Id 'a-integrity' -Stage 'integrity' -RecommendedFor @('validation-twin'))
            (Get-ScoreInputDescriptor -Id 'p-protect' -Stage 'protect' -RecommendedFor @('validation-twin'))
            (Get-ScoreInputDescriptor -Id 'r-restore' -Stage 'restore' -RecommendedFor @('validation-twin'))
            (Get-ScoreInputDescriptor -Id 'd-deploy' -Stage 'deploy' -RecommendedFor @('validation-twin'))
        )
        @(Get-RecommendedKey -Item (Get-InputOf -Descriptor $catalog).Recommended) | Should -Be @('protect/p-protect', 'deploy/d-deploy', 'restore/r-restore', 'integrity/a-integrity', 'scan/B-scan', 'scan/b-scan', 'functional/z-last')
    }

    It 'lists a module once when the descriptor and the profile both name it' {
        $result = Get-InputOf -Descriptor $script:Catalog -Row @((Get-ScoreInputRow -Id 'malware-scan' -Stage 'scan' -Enabled $true -Recommended $true -Weight 9))
        @($result.Recommended | Where-Object { $_.module -ceq 'malware-scan' }).Count | Should -Be 1
        @($result.Recommended | Where-Object { $_.module -ceq 'malware-scan' })[0].weight | Should -Be 3
    }
}

Describe 'Get-ScoreV2Input: Gates' {
    It 'lists the stage of a record whose data.gate.outcome is failed, and no stage whose gate passed or has no outcome' {
        $result = Get-InputOf -Record @(
            (Get-ScoreInputRecordEntry -Stage 'protect' -ModuleResult @() -GateOutcome 'failed')
            (Get-ScoreInputRecordEntry -Stage 'restore' -ModuleResult @() -GateOutcome 'passed')
            (Get-ScoreInputRecordEntry -Stage 'integrity' -ModuleResult @())
            (Get-ScoreInputRecordEntry -Stage 'scan' -ModuleResult @() -Data @{ gate = @{ reasons = @() } })
            (Get-ScoreInputRecordEntry -Stage 'functional' -ModuleResult @() -Data @{ other = 1 })
        )
        @($result.Gates) | Should -Be @('protect')
        ($result.Gates -is [string[]]) | Should -BeTrue
    }

    It 'counts every outcome that is not exactly the word passed as a failed gate: <Case>' -ForEach $script:NotPassedCase {
        $result = Get-InputOf -Record @((Get-ScoreInputRecordEntry -Stage 'deploy' -ModuleResult @() -GateOutcome $Outcome))
        @($result.Gates) | Should -Be @('deploy')
    }

    It 'counts a gate that is no object as a gate that did not pass, and ignores a data member that is no object' {
        $result = Get-InputOf -Record @(
            (Get-ScoreInputRecordEntry -Stage 'protect' -ModuleResult @() -Data @{ gate = 'passed' })
            (Get-ScoreInputRecordEntry -Stage 'deploy' -ModuleResult @() -Data @{ gate = @('passed') })
            (Get-ScoreInputRecordEntry -Stage 'restore' -ModuleResult @() -Data 'not-an-object')
            (Get-ScoreInputRecordEntry -Stage 'integrity' -ModuleResult @() -Data $null)
        )
        @($result.Gates) | Should -Be @('deploy', 'protect')
    }

    It 'lists the stage score when the gate of the pool call is not passed, and nothing for a pool without a gate or no pool' {
        @((Get-InputOf -Pool (Get-ScoreInputPool -GateOutcome 'failed')).Gates) | Should -Be @('score')
        @((Get-InputOf -Pool (Get-ScoreInputPool -GateOutcome 'passed')).Gates) | Should -BeNullOrEmpty
        @((Get-InputOf -Pool (Get-ScoreInputPool)).Gates) | Should -BeNullOrEmpty
        @((Get-InputOf -Pool $null).Gates) | Should -BeNullOrEmpty
        @((Get-InputOf -Pool (Get-ScoreInputPool -GateOutcome 'FAILED')).Gates) | Should -Be @('score')
        @((Get-InputOf -Pool (Get-ScoreInputPool -GateOutcome $null)).Gates) | Should -Be @('score')
    }

    It 'sorts the stages in the ordinal order and lists each once' {
        $result = Get-InputOf -Pool (Get-ScoreInputPool -GateOutcome 'failed') -Record @(
            (Get-ScoreInputRecordEntry -Stage 'scan' -ModuleResult @() -GateOutcome 'failed')
            (Get-ScoreInputRecordEntry -Stage 'protect' -ModuleResult @() -GateOutcome 'failed')
            (Get-ScoreInputRecordEntry -Stage 'functional' -ModuleResult @() -GateOutcome 'failed')
        )
        @($result.Gates) | Should -Be @('functional', 'protect', 'scan', 'score')
    }

    It 'reads the gate of a record that gave no result at all' {
        $result = Get-InputOf -Record @((Get-ScoreInputRecordEntry -Stage 'protect' -GateOutcome 'failed'))
        @($result.Gates) | Should -Be @('protect')
        $result.StageResults.Count | Should -Be 0
    }
}
