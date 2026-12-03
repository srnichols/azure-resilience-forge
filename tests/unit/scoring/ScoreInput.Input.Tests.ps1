#Requires -Version 7.4
#Requires -Modules Pester

<#
.SYNOPSIS
    Get-ScoreV2Input: what it refuses, that it is pure and that it never changes its input.

.DESCRIPTION
    InvalidScoreInput is a terminating ErrorRecord whose FullyQualifiedErrorId is the name and that has no target object. Its message names the parameter and the 1-based index of the item
    and never a value or an id (a canary in every refused input). The builder reads no file, calls no Azure, reads no clock, calls no random number and writes nothing; its source says so
    in a syntax tree check with a planted-file control, and a run changes nothing in what it was given.
#>

BeforeDiscovery {
    $script:Canary = 'CANARYWORD'
    $script:ListName = @('Records', 'Profile', 'Catalog')
    $script:NotListCase = @(
        @{ Case = 'a text'; Value = 'CANARYWORD' }
        @{ Case = 'a number'; Value = 5 }
        @{ Case = 'one dictionary'; Value = @{ id = 'CANARYWORD' } }
        @{ Case = 'one object'; Value = [pscustomobject]@{ id = 'CANARYWORD' } }
        @{ Case = 'null'; Value = $null }
    )
    $script:CellTypeCase = @(
        @{ Case = 'a word that is none of the five'; Value = 'CANARYWORD' }
        @{ Case = 'the right word in capitals'; Value = 'Validation-Twin' }
        @{ Case = 'the right word with a zero-width space'; Value = ('validation-twin' + [char]0x200B) }
        @{ Case = 'the right word with a trailing space'; Value = 'validation-twin ' }
        @{ Case = 'an empty text'; Value = '' }
        @{ Case = 'null'; Value = $null }
        @{ Case = 'a number'; Value = 3 }
        @{ Case = 'a list that holds a good word'; Value = @('forensic') }
    )
    $script:StageCase = @(
        @{ Case = 'a stage in capitals'; Stage = 'Restore' }
        @{ Case = 'the stage score'; Stage = 'score' }
        @{ Case = 'the stage respond'; Stage = 'respond' }
        @{ Case = 'a stage that is none of the eight'; Stage = 'CANARYWORD' }
        @{ Case = 'an empty stage'; Stage = '' }
        @{ Case = 'a stage that is a number'; Stage = 2 }
        @{ Case = 'a stage that is null'; Stage = $null }
        @{ Case = 'a stage with a trailing space'; Stage = 'restore ' }
        @{ Case = 'a stage with a zero-width space'; Stage = ('restore' + [char]0x200B) }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ScoreInputTestSupport.ps1')
    $script:Import = Import-ScoreInputModule
    $script:ModuleText = [System.IO.File]::ReadAllText((Get-ScoreInputModulePath))

    function Get-Failure {
        # The ErrorRecord of the builder for the arguments that the test names (the rest empty). The parameter Profile is the name of the parameter of the builder, and the script block reads all five.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidAssignmentToAutomaticVariable', '', Justification = 'The parameter name Profile is the name of the parameter of the builder that it hands the value to')]
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The five parameters are read inside the script block of the call')]
        param(
            [object]$Records = @(),
            [object]$Pool = $null,
            [object]$Profile = @(),
            [object]$Catalog = @(),
            [object]$CellType = 'validation-twin'
        )
        Get-ScoreInputThrown -Call { Get-ScoreV2Input -Records $Records -PoolResult $Pool -Profile $Profile -Catalog $Catalog -CellType $CellType }
    }
    function Assert-InvalidScoreInput {
        param([object]$Failure, [string]$Match = '')
        $Failure | Should -Not -BeNullOrEmpty
        $Failure | Should -BeOfType ([System.Management.Automation.ErrorRecord])
        $Failure.FullyQualifiedErrorId | Should -BeExactly 'InvalidScoreInput'
        $Failure.CategoryInfo.Category | Should -Be 'InvalidData'
        $Failure.TargetObject | Should -BeNullOrEmpty
        $Failure.Exception.Message | Should -Not -Match 'CANARYWORD'
        if ($Match) { $Failure.Exception.Message | Should -Match $Match }
    }
}

AfterAll {
    Remove-ScoreInputModule -State $script:Import
}

Describe 'InvalidScoreInput: what the builder refuses' {
    It 'refuses a <Name> that is <Case>' -ForEach @(
        foreach ($name in $script:ListName) { foreach ($case in $script:NotListCase) { @{ Name = $name; Case = $case.Case; Value = $case.Value } } }
    ) {
        $arguments = @{ $Name = $Value }
        $failure = Get-Failure @arguments
        Assert-InvalidScoreInput -Failure $failure -Match "^$Name is not a list"
    }

    It 'refuses a pool result that is <Case>' -ForEach @(
        @{ Case = 'a text'; Pool = 'CANARYWORD'; Match = 'PoolResult is not an object' }
        @{ Case = 'a number'; Pool = 5; Match = 'PoolResult is not an object' }
        @{ Case = 'a list'; Pool = @(, @(1)); Match = 'PoolResult is not an object' }
        @{ Case = 'an object with no results'; Pool = @{ gate = @{ outcome = 'passed' } }; Match = "no member 'results'" }
        @{ Case = 'an object whose results are a text'; Pool = @{ results = 'CANARYWORD' }; Match = "'results' is not a list" }
        @{ Case = 'an object whose results are one dictionary'; Pool = @{ results = @{ stage = 'score' } }; Match = "'results' is not a list" }
        @{ Case = 'an object with a result that is a text'; Pool = @{ results = @('CANARYWORD') }; Match = 'results item 1 is not an object' }
        @{ Case = 'an object with a result that is null'; Pool = @{ results = @($null) }; Match = 'results item 1 is not an object' }
    ) {
        Assert-InvalidScoreInput -Failure (Get-Failure -Pool $Pool) -Match $Match
    }

    It 'refuses a CELL type that is <Case>' -ForEach $script:CellTypeCase {
        $failure = Get-Failure -CellType $Value
        Assert-InvalidScoreInput -Failure $failure -Match '^CellType is not one of the five'
    }

    It 'accepts each of the five CELL types' -ForEach @(
        @{ Value = 'validation-twin' }, @{ Value = 'recovery-twin-ephemeral' }, @{ Value = 'recovery-twin-persistent' }, @{ Value = 'forensic' }, @{ Value = 'analytics' }
    ) {
        $result = Get-ScoreV2Input -Records @() -PoolResult $null -Profile @() -Catalog @() -CellType $Value
        $result.StageResults.Count | Should -Be 0
    }

    It 'refuses a record entry that is <Case>' -ForEach @(
        @{ Case = 'a text'; Entry = 'CANARYWORD'; Match = 'Records item 1 is not an object' }
        @{ Case = 'null'; Entry = $null; Match = 'Records item 1 is not an object' }
        @{ Case = 'a list'; Entry = @(, @(1)); Match = 'Records item 1 is not an object' }
        @{ Case = 'an entry with no Stage'; Entry = @{ Record = @{ status = 'success' } }; Match = "Records item 1 : the member 'Stage'" }
        @{ Case = 'an entry with no Record'; Entry = @{ Stage = 'restore' }; Match = "Records item 1 : the member 'Record' is not an object" }
        @{ Case = 'an entry whose Record is a text'; Entry = @{ Stage = 'restore'; Record = 'CANARYWORD' }; Match = "the member 'Record' is not an object" }
        @{ Case = 'an entry whose Record is a list'; Entry = @{ Stage = 'restore'; Record = @(1, 2) }; Match = "the member 'Record' is not an object" }
        @{ Case = 'an entry whose Record is null'; Entry = @{ Stage = 'restore'; Record = $null }; Match = "the member 'Record' is not an object" }
        @{ Case = 'an entry with a member in another letter case'; Entry = @{ stage = 'restore'; record = @{ status = 'success' } }; Match = "the member 'Stage'" }
    ) {
        Assert-InvalidScoreInput -Failure (Get-Failure -Records @($Entry)) -Match $Match
    }

    It 'refuses a record whose stage is <Case>, and names the item' -ForEach $script:StageCase {
        $failure = Get-Failure -Records @(@{ Stage = 'protect'; Record = @{} }, @{ Stage = $Stage; Record = @{ status = 'success' } })
        Assert-InvalidScoreInput -Failure $failure -Match "^Records item 2 : the member 'Stage' is not one of the stages protect, deploy, restore, integrity, scan and functional"
    }

    It 'refuses a stage that appears twice, and names the second item' {
        $failure = Get-Failure -Records @(@{ Stage = 'restore'; Record = @{} }, @{ Stage = 'scan'; Record = @{} }, @{ Stage = 'restore'; Record = @{} })
        Assert-InvalidScoreInput -Failure $failure -Match '^Records item 3 : repeats the stage'
    }

    It 'refuses a moduleResults or engines member that is not a list or holds an item that is no object: <Case>' -ForEach @(
        @{ Case = 'moduleResults as a text'; Record = @{ moduleResults = 'CANARYWORD' }; Match = "'moduleResults' of the record is not a list" }
        @{ Case = 'moduleResults as one dictionary'; Record = @{ moduleResults = @{ stage = 'restore' } }; Match = "'moduleResults' of the record is not a list" }
        @{ Case = 'engines as a number'; Record = @{ engines = 5 }; Match = "'engines' of the record is not a list" }
        @{ Case = 'a module result that is a text'; Record = @{ moduleResults = @('CANARYWORD') }; Match = 'moduleResults item 1 is not an object' }
        @{ Case = 'a module result that is null'; Record = @{ moduleResults = @($null) }; Match = 'moduleResults item 1 is not an object' }
        @{ Case = 'an engine that is a number'; Record = @{ engines = @(7) }; Match = 'engines item 1 is not an object' }
    ) {
        Assert-InvalidScoreInput -Failure (Get-Failure -Records @(@{ Stage = 'restore'; Record = $Record })) -Match $Match
    }

    It 'refuses a module id that two records give, and names the two records and not the id' {
        $one = Get-ScoreInputRecordEntry -Stage 'restore' -ModuleResult @((Get-ScoreInputResult -Stage 'restore' -Id 'canaryword-module'))
        $two = Get-ScoreInputRecordEntry -Stage 'scan' -Engine @((Get-ScoreInputResult -Id 'canaryword-module' -Engine))
        $failure = Get-Failure -Records @($one, $two)
        Assert-InvalidScoreInput -Failure $failure -Match '^Records item 2 : engines item 1 gives the module id of Records item 1'
        $failure.Exception.Message | Should -Not -Match 'canaryword'
    }

    It 'refuses a module id that is repeated inside one record' {
        $record = Get-ScoreInputRecordEntry -Stage 'restore' -ModuleResult @((Get-ScoreInputResult -Stage 'restore' -Id 'twice'), (Get-ScoreInputResult -Stage 'restore' -Id 'twice'))
        Assert-InvalidScoreInput -Failure (Get-Failure -Records @($record)) -Match 'moduleResults item 2 gives the module id of Records item 1'
    }

    It 'refuses a descriptor that is <Case>, and names the item' -ForEach @(
        @{ Case = 'a text'; Catalog = @('CANARYWORD'); Match = 'Catalog item 1 is not an object' }
        @{ Case = 'null'; Catalog = @($null); Match = 'Catalog item 1 is not an object' }
        @{ Case = 'a descriptor with no id'; Catalog = @(@{ stage = 'scan' }); Match = "Catalog item 1 : the member 'id'" }
        @{ Case = 'a descriptor whose id is a number'; Catalog = @(@{ id = 5; stage = 'scan' }); Match = "Catalog item 1 : the member 'id'" }
        @{ Case = 'a descriptor whose id is empty'; Catalog = @(@{ id = ''; stage = 'scan' }); Match = "Catalog item 1 : the member 'id'" }
        @{ Case = 'a descriptor whose weight is below 0'; Catalog = @(@{ id = 'x-mod'; stage = 'scan'; weight = -1 }); Match = "Catalog item 1 : the member 'weight' is below 0" }
        @{ Case = 'a descriptor whose weight is a tiny negative number'; Catalog = @(@{ id = 'x-mod'; stage = 'scan'; weight = -0.0001 }); Match = "the member 'weight' is below 0" }
    ) {
        Assert-InvalidScoreInput -Failure (Get-Failure -Catalog $Catalog) -Match $Match
    }

    It 'refuses a descriptor id that two descriptors share' {
        $catalog = @((Get-ScoreInputDescriptor -Id 'twice' -Stage 'scan'), (Get-ScoreInputDescriptor -Id 'once' -Stage 'scan'), (Get-ScoreInputDescriptor -Id 'twice' -Stage 'restore'))
        Assert-InvalidScoreInput -Failure (Get-Failure -Catalog $catalog) -Match '^Catalog item 3 : repeats the id of an earlier descriptor'
    }

    It 'refuses a profile row that is <Case>, and names the item' -ForEach @(
        @{ Case = 'a text'; Profile = @('CANARYWORD'); Match = 'Profile item 1 is not an object' }
        @{ Case = 'null'; Profile = @($null); Match = 'Profile item 1 is not an object' }
        @{ Case = 'a row with no id'; Profile = @(@{ stage = 'scan'; enabled = $true }); Match = "Profile item 1 : the member 'id'" }
        @{ Case = 'a row whose id is a number'; Profile = @(@{ id = 7; stage = 'scan' }); Match = "Profile item 1 : the member 'id'" }
        @{ Case = 'a row with no stage'; Profile = @(@{ id = 'x-mod'; enabled = $true }); Match = "Profile item 1 : the member 'stage' is not a text" }
        @{ Case = 'a row whose stage is a number'; Profile = @(@{ id = 'x-mod'; stage = 4 }); Match = "Profile item 1 : the member 'stage' is not a text" }
    ) {
        Assert-InvalidScoreInput -Failure (Get-Failure -Profile $Profile) -Match $Match
    }

    It 'refuses the first fault that it meets, in the order records, pool, profile, catalog: the CELL type before everything' {
        $failure = Get-Failure -Records 'CANARYWORD' -Pool 'CANARYWORD' -Profile 'CANARYWORD' -Catalog 'CANARYWORD' -CellType 'nope'
        Assert-InvalidScoreInput -Failure $failure -Match '^CellType is not'
        $failure = Get-Failure -Records 'CANARYWORD' -Pool 'CANARYWORD' -Profile 'CANARYWORD' -Catalog 'CANARYWORD'
        Assert-InvalidScoreInput -Failure $failure -Match '^Records is not a list'
        $failure = Get-Failure -Pool 'CANARYWORD' -Profile 'CANARYWORD' -Catalog 'CANARYWORD'
        Assert-InvalidScoreInput -Failure $failure -Match '^PoolResult is not an object'
        $failure = Get-Failure -Profile 'CANARYWORD' -Catalog 'CANARYWORD'
        Assert-InvalidScoreInput -Failure $failure -Match '^Profile is not a list'
        $failure = Get-Failure -Catalog 'CANARYWORD'
        Assert-InvalidScoreInput -Failure $failure -Match '^Catalog is not a list'
    }

    It 'accepts every shape of record that ConvertFrom-Json, a hashtable, an ordered dictionary and a typed dictionary give' {
        $result = Get-ScoreInputResult -Stage 'restore' -Id 'restore-x'
        $asJson = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject @{ Stage = 'restore'; Record = @{ moduleResults = @($result); data = @{ gate = @{ outcome = 'failed' } } } } -Depth 12)
        $typed = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
        $typed['Stage'] = 'restore'
        $typed['Record'] = [ordered]@{ moduleResults = [System.Collections.Generic.List[object]]@($result); data = [ordered]@{ gate = [ordered]@{ outcome = 'failed' } } }
        foreach ($entry in @($asJson, $typed, [ordered]@{ Stage = 'restore'; Record = [ordered]@{ moduleResults = @($result); data = @{ gate = @{ outcome = 'failed' } } } })) {
            $built = Get-ScoreV2Input -Records @($entry) -PoolResult $null -Profile @() -Catalog @() -CellType 'validation-twin'
            $built.StageResults.Count | Should -Be 1
            @($built.Gates) | Should -Be @('restore')
        }
    }

    It 'accepts a list that is a generic list or an ArrayList for each of the lists' {
        $records = [System.Collections.Generic.List[object]]::new()
        $records.Add((Get-ScoreInputRecordEntry -Stage 'restore' -ModuleResult @((Get-ScoreInputResult -Stage 'restore' -Id 'restore-x'))))
        $rows = [System.Collections.ArrayList]::new()
        [void]$rows.Add((Get-ScoreInputRow -Id 'x-mod' -Stage 'scan'))
        $catalog = [System.Collections.Generic.List[object]]::new()
        $catalog.Add((Get-ScoreInputDescriptor -Id 'x-mod' -Stage 'scan'))
        $built = Get-ScoreV2Input -Records $records -PoolResult $null -Profile $rows -Catalog $catalog -CellType 'validation-twin'
        $built.StageResults.Count | Should -Be 1
        $built.Weights.Count | Should -Be 1
        $built.Recommended.Count | Should -Be 1
    }
}

Describe 'Get-ScoreV2Input: it is pure' {
    It 'changes nothing in what it was given' {
        $records = @(
            (Get-ScoreInputRecordEntry -Stage 'protect' -ModuleResult @((Get-ScoreInputResult -Stage 'protect' -Id 'p-check')) -GateOutcome 'failed')
            (Get-ScoreInputRecordEntry -Stage 'integrity' -Scores @{ dataHealth = 0.8 })
            (Get-ScoreInputRecordEntry -Stage 'scan' -Engine @((Get-ScoreInputResult -Id 'b-engine' -Engine), (Get-ScoreInputResult -Id 'a-engine' -Engine)))
        )
        $pool = Get-ScoreInputPool -Result @((Get-ScoreInputResult -Stage 'score' -Id 'rto-collector')) -GateOutcome 'failed'
        $rows = @((Get-ScoreInputRow -Id 'x-mod' -Stage 'scan'), (Get-ScoreInputRow -Id 'y-mod' -Stage 'functional' -Weight 2))
        $catalog = @((Get-ScoreInputDescriptor -Id 'x-mod' -Stage 'scan' -RecommendedFor @('validation-twin')), (Get-ScoreInputDescriptor -Id 'a-mod' -Stage 'deploy' -Weight 0))
        $before = ConvertTo-ScoreInputText -Value @($records, $pool, $rows, $catalog)

        [void](Get-ScoreV2Input -Records $records -PoolResult $pool -Profile $rows -Catalog $catalog -CellType 'validation-twin')

        ConvertTo-ScoreInputText -Value @($records, $pool, $rows, $catalog) | Should -BeExactly $before
    }

    It 'gives the same output twice and writes nothing but the object: no host, information, verbose, warning or error output' {
        $records = @((Get-ScoreInputRecordEntry -Stage 'restore' -ModuleResult @((Get-ScoreInputResult -Stage 'restore' -Id 'restore-x'))))
        $everything = @(Get-ScoreV2Input -Records $records -PoolResult $null -Profile @() -Catalog @() -CellType 'forensic' -Verbose 4>&1 5>&1 6>&1 3>&1 2>&1)
        $everything.Count | Should -Be 1
        $first = ConvertTo-ScoreInputText -Value $everything[0]
        $second = ConvertTo-ScoreInputText -Value (Get-ScoreV2Input -Records $records -PoolResult $null -Profile @() -Catalog @() -CellType 'forensic')
        $second | Should -BeExactly $first
    }

    It 'reads no file, no network, no process, no clock and no random number: no such command in its syntax tree' {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($script:ModuleText, [ref]$null, [ref]$null)
        $names = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ })
        $forbidden = @(
            'az', 'Invoke-ScanAzRest', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Start-Process', 'Write-Host', 'Get-Date', 'Get-Random', 'Start-Sleep', 'Get-Content', 'Set-Content', 'Add-Content', 'Out-File',
            'Test-Path', 'Get-ChildItem', 'New-Item', 'Remove-Item', 'Copy-Item', 'Move-Item', 'Import-Module', 'Invoke-Expression', 'Import-Csv', 'Import-Clixml', 'ConvertFrom-Json', 'Measure-Object', 'Sort-Object'
        )
        foreach ($name in $forbidden) {
            @($names | Where-Object { [string]::Equals($_, $name, [System.StringComparison]::OrdinalIgnoreCase) }).Count | Should -Be 0 -Because "no call to $name"
        }
        $script:ModuleText | Should -Not -Match '\[(System\.)?(DateTime|DateTimeOffset)\]::(UtcNow|Now|Today)'
        $script:ModuleText | Should -Not -Match '\[(System\.)?(Random|Guid|Environment|Console|IO\.File)\]'
        $script:ModuleText | Should -Not -Match '\$env:'
    }

    It 'finds a forbidden command in a planted copy of the module (a positive control for the scan above)' {
        $planted = $script:ModuleText + "`nfunction Get-Planted { Get-Date; Get-Content 'x' }`n"
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($planted, [ref]$null, [ref]$null)
        $names = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ })
        $names | Should -Contain 'Get-Date'
        $names | Should -Contain 'Get-Content'
    }

    It 'sets strict mode, gives every function CmdletBinding, has no empty catch and no Write-Host, and is ASCII' {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($script:ModuleText, [ref]$null, [ref]$null)
        $script:ModuleText | Should -Match 'Set-StrictMode -Version Latest'
        $script:ModuleText | Should -Match '#Requires -Version 7.4'
        $functions = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
        $functions.Count | Should -BeGreaterThan 10
        foreach ($function in $functions) {
            $attributes = @($function.Body.ParamBlock.Attributes | ForEach-Object { $_.TypeName.Name })
            $attributes | Should -Contain 'CmdletBinding' -Because "$($function.Name) has CmdletBinding"
        }
        @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CatchClauseAst] -and $node.Body.Statements.Count -eq 0 }, $true)).Count | Should -Be 0
        @([System.Text.Encoding]::UTF8.GetBytes($script:ModuleText) | Where-Object { $_ -gt 127 }).Count | Should -Be 0
    }
}
