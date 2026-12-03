#Requires -Version 7.4
#Requires -Modules Pester

# The pinned surface of StageModule.Common.psm1 and StageProfile.psm1.
# tests/stage-framework/fixtures/surface/stage-surface.json was written before the code and says what the two modules export and how five functions are
# declared. This file compares it with the real modules and proves that the comparison can fail: every kind of edit to the declaration of a pinned
# function (an extra, a missing, a renamed, a reordered, a retyped parameter, a flipped mandatory flag, a changed default, a ValidateSet, a
# ValidatePattern, an Allow attribute, a CmdletBinding option) and every edit to an export list (one added, one removed, one renamed) must be refused.
# The mutants are built in memory from the text of the real function and defined under another name; nothing is written to the repository.
# The fixture also pins StageOrchestrator.psm1: its four functions (exports, signatures and the mutants of both), the extension keys against the
# behaviour of New-StageContext and the key table of the module, and the vocabularies of the fixture against what the orchestrator does.

BeforeDiscovery {
    $script:PinnedFunction = @(
        'Get-CanonicalMeasurementName', 'Get-StageModuleCatalog', 'Resolve-StageProfile', 'ConvertTo-StageManifest', 'Test-StageProfile'
        'Resolve-TwinContext', 'New-StageContext', 'Invoke-StageModules', 'Get-StageGateOutcome'
    )
    $script:ParameterCount = @{
        'Get-CanonicalMeasurementName' = 1; 'Get-StageModuleCatalog' = 2; 'Resolve-StageProfile' = 5; 'ConvertTo-StageManifest' = 2; 'Test-StageProfile' = 2
        'Resolve-TwinContext' = 4; 'New-StageContext' = 16; 'Invoke-StageModules' = 4; 'Get-StageGateOutcome' = 1
    }
    $script:MutantCase = foreach ($functionName in $script:PinnedFunction) {
        foreach ($kind in @('extra', 'missing', 'renamed', 'reordered', 'retyped', 'mandatory', 'default', 'validateSet', 'validatePattern', 'allow', 'binding')) {
            if ($kind -ceq 'reordered' -and $script:ParameterCount[$functionName] -lt 2) { continue }
            @{ FunctionName = $functionName; Kind = $kind }
        }
    }
    $script:ModuleCase = @(
        @{ ModuleFile = 'StageModule.Common.psm1'; ModuleName = 'StageModule.Common' }
        @{ ModuleFile = 'StageProfile.psm1'; ModuleName = 'StageProfile' }
        @{ ModuleFile = 'StageOrchestrator.psm1'; ModuleName = 'StageOrchestrator' }
    )
    # What an edit of the key list of the fixture may change. Behaviour: New-StageContext must refuse the edited rows. The key table of the module must refuse all of
    # them; the pattern of the address prefixes is a fact of the table only (a sample cannot tell two patterns apart).
    $script:ExtensionMutant = @(
        @{ Stage = 'protect'; Name = 'TtlMinutes'; Kind = 'default'; Behaviour = $true }
        @{ Stage = 'protect'; Name = 'TtlMinutes'; Kind = 'min'; Behaviour = $true }
        @{ Stage = 'protect'; Name = 'TtlMinutes'; Kind = 'max'; Behaviour = $true }
        @{ Stage = 'restore'; Name = 'OssSubstrate'; Kind = 'default'; Behaviour = $true }
        @{ Stage = 'restore'; Name = 'OssSubstrate'; Kind = 'values'; Behaviour = $true }
        @{ Stage = 'restore'; Name = 'OssFixtureDir'; Kind = 'maxLength'; Behaviour = $true }
        @{ Stage = 'restore'; Name = 'OssTestRepositoryGroup'; Kind = 'maxLength'; Behaviour = $true }
        @{ Stage = 'restore'; Name = 'OssFixtureDir'; Kind = 'drop'; Behaviour = $true }
        @{ Stage = 'restore'; Name = 'OssFixtureDir'; Kind = 'reorder'; Behaviour = $true }
        @{ Stage = 'restore'; Name = 'OssFixtureDir'; Kind = 'rename'; Behaviour = $true }
        @{ Stage = 'restore'; Name = 'OssFixtureDir'; Kind = 'stage'; Behaviour = $true }
        @{ Stage = 'functional'; Name = 'AddressPrefixes'; Kind = 'maxItems'; Behaviour = $true }
        @{ Stage = 'functional'; Name = 'AddressPrefixes'; Kind = 'itemPattern'; Behaviour = $false }
        @{ Stage = 'score'; Name = 'Targets'; Kind = 'default'; Behaviour = $true }
        @{ Stage = 'score'; Name = 'Weights'; Kind = 'stage'; Behaviour = $true }
    )

    # What an edit of the vocabularies of the fixture may change: the orchestrator must refuse each of them (Observed).
    $script:VocabularyMutant = @(
        @{ Kind = 'context-drop'; Observed = $true }
        @{ Kind = 'context-swap'; Observed = $true }
        @{ Kind = 'context-add'; Observed = $true }
        @{ Kind = 'drill-window-drop'; Observed = $true }
        @{ Kind = 'twin-drop'; Observed = $true }
        @{ Kind = 'restore-add'; Observed = $true }
        @{ Kind = 'absent-present'; Observed = $true }
        @{ Kind = 'cleanup-add'; Observed = $true }
        @{ Kind = 'result-drop-diagnostics'; Observed = $true }
        @{ Kind = 'result-add'; Observed = $true }
        @{ Kind = 'coverage-swap'; Observed = $true }
        @{ Kind = 'gate-add'; Observed = $true }
        @{ Kind = 'outcome-add'; Observed = $true }
        @{ Kind = 'codes-drop'; Observed = $true }
        @{ Kind = 'codes-add'; Observed = $true }
        @{ Kind = 'class-change'; Observed = $true }
        @{ Kind = 'timeout-default'; Observed = $true }
        @{ Kind = 'timeout-min'; Observed = $true }
        @{ Kind = 'timeout-max'; Observed = $true }
        @{ Kind = 'reason-add'; Observed = $true }
        @{ Kind = 'reason-unregistered'; Observed = $true }
        @{ Kind = 'skipped-add'; Observed = $true }
        @{ Kind = 'folder-change'; Observed = $true }
        @{ Kind = 'errors-add'; Observed = $true }
    )

    # What an edit of profileRow.members of the fixture must make the comparison with Resolve-StageProfile refuse: a member dropped, one swapped, one renamed, one added.
    # The kinds are read by Edit-Vocabulary.
    $script:ProfileRowFixtureMutant = @('drop-last', 'drop-recommended', 'swap-last-two', 'swap-first-two', 'rename-weight', 'rename-id', 'add') | ForEach-Object { @{ Kind = $_ } }
}

BeforeAll {
    # Recorded before the first import: AfterAll removes the repository modules that this file added and no module that was loaded before it.
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:MockRoot = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'mock-modules'
    $script:RegistryPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json'
    $script:ArtifactsRoot = Join-Path $TestDrive 'surface-artifacts'
    $script:Fixture = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'surface' 'stage-surface.json')) | ConvertFrom-Json -Depth 20
    . (Join-Path $script:RepoRoot 'tests' 'stage-framework' '_common.ps1')

    function Get-FunctionDefinition {
        # The syntax tree of one function of a module file, read from the text of the file.
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][string]$Name)
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
        $found = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $Name }, $true))
        if ($found.Count -ne 1) { throw "The function '$Name' is not defined exactly once." }
        $found[0]
    }

    function Edit-Text {
        # Replaces the characters [Start, End) of the text (absolute offsets of the file) with -With; edits are applied from the end of the text.
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][object[]]$Edit)
        foreach ($item in @($Edit | Sort-Object -Property Start -Descending)) { $Text = $Text.Substring(0, $item.Start) + $item.With + $Text.Substring($item.End) }
        $Text
    }

    function New-MutantText {
        # The text of the function with one edit of its declaration, under the name Mutant-Surface.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][string]$FileText, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Kind)
        $function = Get-FunctionDefinition -Text $FileText -Name $Name
        $parameters = @($function.Body.ParamBlock.Parameters)
        $first = $parameters[0]
        $edits = [System.Collections.Generic.List[object]]::new()
        switch ($Kind) {
            'extra' { $edits.Add(@{ Start = $parameters[-1].Extent.EndOffset; End = $parameters[-1].Extent.EndOffset; With = ', [string]$ExtraMutant' }) }
            'missing' {
                $from = if ($parameters.Count -eq 1) { $first.Extent.StartOffset } else { $parameters[-2].Extent.EndOffset }
                $edits.Add(@{ Start = $from; End = $parameters[-1].Extent.EndOffset; With = '' })
            }
            'renamed' { $edits.Add(@{ Start = $first.Name.Extent.StartOffset; End = $first.Name.Extent.EndOffset; With = $first.Name.Extent.Text + 'Mutant' }) }
            'reordered' {
                $edits.Add(@{ Start = $parameters[0].Extent.StartOffset; End = $parameters[0].Extent.EndOffset; With = $parameters[1].Extent.Text })
                $edits.Add(@{ Start = $parameters[1].Extent.StartOffset; End = $parameters[1].Extent.EndOffset; With = $parameters[0].Extent.Text })
            }
            'retyped' {
                $type = @($first.Attributes | Where-Object { $_ -is [System.Management.Automation.Language.TypeConstraintAst] })[0]
                $with = if ($type.TypeName.Name -ceq 'int') { '[object]' } else { '[int]' }
                $edits.Add(@{ Start = $type.Extent.StartOffset; End = $type.Extent.EndOffset; With = $with })
            }
            'mandatory' {
                $parameterAttribute = @($first.Attributes | Where-Object { $_ -is [System.Management.Automation.Language.AttributeAst] -and $_.TypeName.Name -ceq 'Parameter' })
                $attribute = if ($parameterAttribute.Count -gt 0) { $parameterAttribute[0] } else { $null }
                if ($null -ne $attribute -and @($attribute.NamedArguments | Where-Object { $_.ArgumentName -ceq 'Mandatory' }).Count -gt 0) {
                    $edits.Add(@{ Start = $attribute.Extent.StartOffset; End = $attribute.Extent.EndOffset; With = '[Parameter()]' })
                }
                else { $edits.Add(@{ Start = $first.Extent.StartOffset; End = $first.Extent.StartOffset; With = '[Parameter(Mandatory)]' }) }
            }
            'default' {
                if ($null -ne $first.DefaultValue) { $edits.Add(@{ Start = $first.DefaultValue.Extent.StartOffset; End = $first.DefaultValue.Extent.EndOffset; With = "'mutant'" }) }
                else { $edits.Add(@{ Start = $first.Extent.EndOffset; End = $first.Extent.EndOffset; With = " = 'mutant'" }) }
            }
            'validateSet' { $edits.Add(@{ Start = $first.Extent.StartOffset; End = $first.Extent.StartOffset; With = "[ValidateSet('mutant-a', 'mutant-b')]" }) }
            'validatePattern' { $edits.Add(@{ Start = $first.Extent.StartOffset; End = $first.Extent.StartOffset; With = '[ValidatePattern(''^x$'')]' }) }
            'allow' {
                # An Allow attribute that the parameter does not have yet, so that the edit changes what it accepts.
                $present = @($first.Attributes | Where-Object { $_ -is [System.Management.Automation.Language.AttributeAst] } | ForEach-Object { $_.TypeName.Name })
                $added = if ('AllowNull' -cnotin $present) { '[AllowNull()]' } else { '[AllowEmptyString()]' }
                $edits.Add(@{ Start = $first.Extent.StartOffset; End = $first.Extent.StartOffset; With = $added })
            }
            'binding' {
                # A function that already says PositionalBinding = $false is edited back to the default; any other gets the option.
                $binding = @($function.Body.ParamBlock.Attributes | Where-Object { $_.TypeName.Name -ceq 'CmdletBinding' })[0]
                $with = if ($binding.Extent.Text -match 'PositionalBinding\s*=\s*\$false') { '[CmdletBinding()]' } else { '[CmdletBinding(PositionalBinding = $false)]' }
                $edits.Add(@{ Start = $binding.Extent.StartOffset; End = $binding.Extent.EndOffset; With = $with })
            }
        }
        $edits.Add(@{ Start = $function.Extent.StartOffset; End = $function.Extent.StartOffset + 'function '.Length + $Name.Length; With = 'function Mutant-Surface' })
        $edited = Edit-Text -Text $FileText -Edit $edits.ToArray()
        # Only the function itself is wanted: parse the edited file and take the text of the mutant.
        $mutant = Get-FunctionDefinition -Text $edited -Name 'Mutant-Surface'
        $mutant.Extent.Text
    }

    function Get-ExportNameFromText {
        # The names that the Export-ModuleMember -Function statement of a module file lists.
        [CmdletBinding()]
        [OutputType([string[]])]
        param([Parameter(Mandatory)][string]$Text)
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
        $command = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Export-ModuleMember' }, $true))
        if ($command.Count -ne 1) { throw 'The module has no single Export-ModuleMember statement.' }
        $elements = @($command[0].CommandElements)
        $index = 0
        while ($index -lt $elements.Count -and -not ($elements[$index] -is [System.Management.Automation.Language.CommandParameterAst] -and $elements[$index].ParameterName -ceq 'Function')) { $index++ }
        $names = [System.Collections.Generic.List[string]]::new()
        $list = $elements[$index + 1]
        $items = if ($list -is [System.Management.Automation.Language.ArrayLiteralAst]) { @($list.Elements) } else { @($list) }
        foreach ($item in $items) { $names.Add([string]$item.Value) }
        [string[]]$names.ToArray()
    }

    function Assert-ExportMatch {
        # Fails, with one line for each difference, when two export lists are not the same set (ordinal).
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Module, [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Actual, [Parameter(Mandatory)][string[]]$Expected)
        $extra = @($Actual | Where-Object { $_ -cnotin $Expected })
        $missing = @($Expected | Where-Object { $_ -cnotin $Actual })
        if ($extra.Count -gt 0 -or $missing.Count -gt 0) {
            throw "The exports of '$Module' are not the pinned ones: extra [$($extra -join ', ')], missing [$($missing -join ', ')]."
        }
    }

    function Get-SurfaceContextArgument {
        # The arguments of a valid New-StageContext call that reads nothing from Azure: the network id of Stage 1 lies in the twin group.
        [CmdletBinding()]
        [OutputType([hashtable])]
        param([Parameter(Mandatory)][string]$Stage)
        $subscription = '00000000-0000-0000-0000-000000000000'
        @{
            Stage          = $Stage
            RunId          = 'surface-001'
            SubscriptionId = $subscription
            Region         = 'westus3'
            SourceCellRg   = 'rg-source'
            TwinRg         = 'rg-twin'
            CellType       = 'validation-twin'
            ArtifactsDir   = $script:ArtifactsRoot
            Stage1Result   = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = "/subscriptions/$subscription/resourceGroups/rg-twin/providers/Microsoft.Network/virtualNetworks/vnet-surface" } } }
        }
    }

    function Test-ExtensionValueEqual {
        # Whether a value that the context holds is the value of the fixture, by the type of the key.
        [CmdletBinding()]
        [OutputType([bool])]
        param([AllowNull()][object]$Actual, [AllowNull()][object]$Expected, [Parameter(Mandatory)][string]$Type)
        switch ($Type) {
            'int' { return ($Actual -is [int] -and $Actual -eq [int]$Expected) }
            'string' { return ($Actual -is [string] -and [string]::Equals($Actual, [string]$Expected, [System.StringComparison]::Ordinal)) }
            'string[]' { return ($Actual -is [array] -and @($Actual).Count -eq @($Expected).Count -and (@($Actual) -join '|') -ceq (@($Expected) -join '|')) }
            default { return ((ConvertTo-Json -InputObject $Actual -Depth 5 -Compress) -ceq (ConvertTo-Json -InputObject $Expected -Depth 5 -Compress)) }
        }
    }

    function Get-ExtensionCase {
        # The values that a key of the fixture has to accept and the ones it has to refuse: each end of its range, one past each end, the wrong type.
        [CmdletBinding()]
        [OutputType([hashtable[]])]
        param([Parameter(Mandatory)][object]$Row)
        $range = $Row.range
        $cases = [System.Collections.Generic.List[hashtable]]::new()
        switch ([string]$Row.type) {
            'int' {
                $cases.Add(@{ Value = [int]$range.min; Valid = $true; Label = 'the minimum' })
                $cases.Add(@{ Value = [int]$range.max; Valid = $true; Label = 'the maximum' })
                $cases.Add(@{ Value = ([int]$range.min - 1); Valid = $false; Label = 'the value below the minimum' })
                $cases.Add(@{ Value = ([int]$range.max + 1); Valid = $false; Label = 'the value above the maximum' })
                $cases.Add(@{ Value = [string]$range.min; Valid = $false; Label = 'the minimum as text' })
            }
            'string' {
                if ($null -ne $range.PSObject.Properties['values']) {
                    foreach ($value in @($range.values)) { $cases.Add(@{ Value = [string]$value; Valid = $true; Label = "the value '$value'" }) }
                    $cases.Add(@{ Value = ([string]@($range.values)[0]).ToUpperInvariant(); Valid = $false; Label = 'a listed value in capitals' })
                    $cases.Add(@{ Value = 'not-a-listed-value'; Valid = $false; Label = 'a value that is not listed' })
                }
                else {
                    $cases.Add(@{ Value = ('a' * [int]$range.maxLength); Valid = $true; Label = 'the longest text' })
                    $cases.Add(@{ Value = ('a' * ([int]$range.maxLength + 1)); Valid = $false; Label = 'a text one character too long' })
                    $cases.Add(@{ Value = 5; Valid = $false; Label = 'a number' })
                }
            }
            'string[]' {
                $cases.Add(@{ Value = [string[]]@(1..[int]$range.maxItems | ForEach-Object { "10.0.$_.0/24" }); Valid = $true; Label = 'the most items' })
                $cases.Add(@{ Value = [string[]]@(1..([int]$range.maxItems + 1) | ForEach-Object { "10.0.$_.0/24" }); Valid = $false; Label = 'one item too many' })
                $cases.Add(@{ Value = [string[]]@('not-a-prefix'); Valid = $false; Label = 'an item that is no address prefix' })
                $cases.Add(@{ Value = 'x'; Valid = $false; Label = 'a text and no list' })
            }
            default {
                foreach ($value in @(5, 'text', @{ a = 1 }, $null)) { $cases.Add(@{ Value = $value; Valid = $true; Label = 'any value' }) }
            }
        }
        $cases.ToArray()
    }

    function Get-ExtensionRefusalProblem {
        # Calls New-StageContext with one Extension and says what is wrong with the refusal, or nothing when it is the right one: StageContextInvalid
        # on the parameter Extension, with a message that names the key and the stage and nothing was built.
        [CmdletBinding()]
        [OutputType([string])]
        param(
            [Parameter(Mandatory)][string]$Stage,
            [Parameter(Mandatory)][hashtable]$Extension,
            [Parameter(Mandatory)][string]$Key,
            [Parameter(Mandatory)][string]$Label
        )
        $arguments = Get-SurfaceContextArgument -Stage $Stage
        try { $null = New-StageContext @arguments -Extension $Extension }
        catch {
            $record = $_
            $prefix = "stage ${Stage} ${Key}: ${Label}"
            if ($record.FullyQualifiedErrorId -cne 'StageContextInvalid') { return "$prefix was refused with '$($record.FullyQualifiedErrorId)' and not StageContextInvalid" }
            if ($record.Exception -isnot [System.ArgumentException] -or $record.Exception.ParamName -cne 'Extension') { return "$prefix was refused on another parameter than Extension" }
            if (-not $record.Exception.Message.Contains("'$Key'")) { return "$prefix was refused with a message that does not name the key" }
            if (-not $record.Exception.Message.Contains("stage $Stage")) { return "$prefix was refused with a message that does not name the stage" }
            return $null
        }
        "stage ${Stage} ${Key}: ${Label} was accepted"
    }

    function Get-ExtensionBehaviourProblem {
        # What differs between the rows of the key list of the fixture and New-StageContext: the members of the Extension of each stage in list order
        # with their defaults, what each key accepts and refuses, and that a key which the stage does not list (an unknown one, one in another case,
        # one of another stage) is refused naming the key and the stage. -AllStages also asks for a row of every stage.
        [CmdletBinding()]
        [OutputType([string[]])]
        param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row, [switch]$AllStages)
        $problems = [System.Collections.Generic.List[string]]::new()
        $stages = @($Row | ForEach-Object { [string]$_.stage } | Select-Object -Unique)
        if ($AllStages) {
            foreach ($stage in @($script:Fixture.vocabularies.stages)) { if ($stage -cnotin $stages) { $problems.Add("the fixture lists no key for the stage $stage") } }
        }
        foreach ($stage in $stages) {
            $mine = @($Row | Where-Object { [string]$_.stage -ceq $stage })
            $arguments = Get-SurfaceContextArgument -Stage $stage
            $context = $null
            try { $context = New-StageContext @arguments }
            catch { $problems.Add("stage ${stage}: New-StageContext refuses a context with no Extension: $($_.Exception.Message)"); continue }
            $members = @($context.Extension.PSObject.Properties.Name)
            $listed = @($mine | ForEach-Object { [string]$_.name })
            if (($members -join '|') -cne ($listed -join '|')) { $problems.Add("stage ${stage}: the Extension has the members [$($members -join ', ')] and the fixture lists [$($listed -join ', ')]") }
            foreach ($entry in $mine) {
                $name = [string]$entry.name
                $property = $context.Extension.PSObject.Properties[$name]
                if ($null -ne $property -and -not (Test-ExtensionValueEqual -Actual $property.Value -Expected $entry.default -Type ([string]$entry.type))) { $problems.Add("stage ${stage} ${name}: the default is not the one of the fixture") }
                foreach ($case in @(Get-ExtensionCase -Row $entry)) {
                    if ($case.Valid) {
                        try {
                            $built = New-StageContext @arguments -Extension @{ $name = $case.Value }
                            if (-not (Test-ExtensionValueEqual -Actual $built.Extension.PSObject.Properties[$name].Value -Expected $case.Value -Type ([string]$entry.type))) { $problems.Add("stage ${stage} ${name}: $($case.Label) is not stored as it was given") }
                        }
                        catch { $problems.Add("stage ${stage} ${name}: $($case.Label) was refused: $($_.Exception.Message)") }
                    }
                    else {
                        $refusal = Get-ExtensionRefusalProblem -Stage $stage -Extension @{ $name = $case.Value } -Key $name -Label $case.Label
                        if ($refusal) { $problems.Add($refusal) }
                    }
                }
            }
            foreach ($other in @($Row | Where-Object { [string]$_.stage -cne $stage -and [string]$_.name -cnotin $listed })) {
                $value = @(Get-ExtensionCase -Row $other | Where-Object { $_.Valid })[0].Value
                $refusal = Get-ExtensionRefusalProblem -Stage $stage -Extension @{ ([string]$other.name) = $value } -Key ([string]$other.name) -Label "a key of the stage $($other.stage)"
                if ($refusal) { $problems.Add($refusal) }
            }
            foreach ($unknown in @('Bogus', 'ttlminutes')) {
                $refusal = Get-ExtensionRefusalProblem -Stage $stage -Extension @{ $unknown = 1 } -Key $unknown -Label 'a key that no stage lists'
                if ($refusal) { $problems.Add($refusal) }
            }
        }
        [string[]]$problems.ToArray()
    }

    function Get-ExtensionTableProblem {
        # What differs, field by field, between the rows of the key list of the fixture and the private table of the module that New-StageContext
        # reads (pinned in stage-surface.json): the names of each stage in list order, the type, the bounds, the values, the pattern of the
        # address prefixes (which no sample of values can tell apart from a near one) and the default.
        [CmdletBinding()]
        [OutputType([string[]])]
        param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row)
        $problems = [System.Collections.Generic.List[string]]::new()
        $module = Get-Module -Name 'StageOrchestrator'
        $base = @(& $module { $script:ExtensionBase })
        $byStage = & $module { $script:ExtensionByStage }
        foreach ($stage in @($Row | ForEach-Object { [string]$_.stage } | Select-Object -Unique)) {
            $mine = @($Row | Where-Object { [string]$_.stage -ceq $stage })
            $table = @($base) + @($(if ($byStage.ContainsKey($stage)) { $byStage[$stage] }))
            $names = @($table | ForEach-Object { [string]$_.Name })
            $listed = @($mine | ForEach-Object { [string]$_.name })
            if (($names -join '|') -cne ($listed -join '|')) { $problems.Add("stage ${stage}: the table has [$($names -join ', ')] and the fixture lists [$($listed -join ', ')]"); continue }
            for ($index = 0; $index -lt $table.Count; $index++) {
                $entry = $table[$index]
                $fixtureRow = $mine[$index]
                $label = "stage ${stage} $($entry.Name)"
                if ([string]$entry.Type -cne [string]$fixtureRow.type) { $problems.Add("${label}: the table has the type $($entry.Type) and the fixture $($fixtureRow.type)"); continue }
                $range = $fixtureRow.range
                switch ([string]$entry.Type) {
                    'int' {
                        if ([int]$entry.Min -ne [int]$range.min -or [int]$entry.Max -ne [int]$range.max) { $problems.Add("${label}: the table has $($entry.Min) to $($entry.Max) and the fixture $($range.min) to $($range.max)") }
                        if ([int]$entry.Default -ne [int]$fixtureRow.default) { $problems.Add("${label}: the table has the default $($entry.Default) and the fixture $($fixtureRow.default)") }
                    }
                    'string' {
                        if ($null -ne $range.PSObject.Properties['values']) {
                            if ((@($entry.Values) -join '|') -cne (@($range.values) -join '|')) { $problems.Add("${label}: the table has the values [$(@($entry.Values) -join ', ')] and the fixture [$(@($range.values) -join ', ')]") }
                        }
                        elseif ([int]$entry.MaxLength -ne [int]$range.maxLength) { $problems.Add("${label}: the table has at most $($entry.MaxLength) characters and the fixture $($range.maxLength)") }
                        if ([string]$entry.Default -cne [string]$fixtureRow.default) { $problems.Add("${label}: the table has the default '$($entry.Default)' and the fixture '$($fixtureRow.default)'") }
                    }
                    'string[]' {
                        if ([int]$entry.MaxItems -ne [int]$range.maxItems) { $problems.Add("${label}: the table has at most $($entry.MaxItems) items and the fixture $($range.maxItems)") }
                        if ([string]$entry.ItemPattern -cne [string]$range.itemPattern) { $problems.Add("${label}: the table has the item pattern '$($entry.ItemPattern)' and the fixture '$($range.itemPattern)'") }
                    }
                    default {
                        if ($null -ne $entry.Default -or $null -ne $fixtureRow.default) { $problems.Add("${label}: a key of any value has the default `$null in the table and the fixture") }
                    }
                }
            }
        }
        [string[]]$problems.ToArray()
    }

    function Edit-ExtensionRow {
        # A copy of the rows of the key list with one edit: default, min, max, values (one more), maxLength (one more), maxItems (one fewer),
        # itemPattern, drop (the row is gone), rename, stage (the row moves to another stage) or reorder (the row and the next one of its stage swap).
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        [OutputType([object[]])]
        param(
            [Parameter(Mandatory)][object[]]$Row,
            [Parameter(Mandatory)][string]$Stage,
            [Parameter(Mandatory)][string]$Name,
            [Parameter(Mandatory)][string]$Kind
        )
        $rows = @(ConvertTo-Json -InputObject @($Row) -Depth 10 | ConvertFrom-Json -Depth 10)
        $target = @($rows | Where-Object { [string]$_.stage -ceq $Stage -and [string]$_.name -ceq $Name })[0]
        switch ($Kind) {
            'default' {
                $target.default = switch ([string]$target.type) {
                    'int' { [int]$target.default + 1 }
                    'string' { if ([string]$target.default -ceq 'aks') { 'fixture' } else { 'changed' } }
                    default { 'changed' }
                }
            }
            'min' { $target.range.min = [int]$target.range.min + 1 }
            'max' { $target.range.max = [int]$target.range.max - 1 }
            'values' { $target.range.values = @($target.range.values) + 'extra' }
            'maxLength' { $target.range.maxLength = [int]$target.range.maxLength + 1 }
            'maxItems' { $target.range.maxItems = [int]$target.range.maxItems - 1 }
            'itemPattern' { $target.range.itemPattern = ([string]$target.range.itemPattern).Replace('{2,45}', '{2,46}') }
            'drop' { $rows = @($rows | Where-Object { -not ([string]$_.stage -ceq $Stage -and [string]$_.name -ceq $Name) }) }
            'rename' { $target.name = [string]$target.name + 'X' }
            'stage' { $target.stage = if ($Stage -ceq 'functional') { 'protect' } else { 'functional' } }
            'reorder' {
                $index = [array]::IndexOf($rows, $target)
                $swap = $rows[$index + 1]
                $rows[$index] = $swap
                $rows[$index + 1] = $target
            }
        }
        , $rows
    }

    function Compare-VocabularyList {
        # One line when two lists differ, in order or, with -AsSet, as sets (ordinal, no repeats); nothing when they are the same.
        [CmdletBinding()]
        [OutputType([string])]
        param(
            [Parameter(Mandatory)][string]$Label,
            [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Expected,
            [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Actual,
            [switch]$AsSet
        )
        $left = @($Expected | ForEach-Object { [string]$_ })
        $right = @($Actual | ForEach-Object { [string]$_ })
        if ($AsSet) {
            $left = @($left | Sort-Object -Unique -CaseSensitive)
            $right = @($right | Sort-Object -Unique -CaseSensitive)
        }
        if (($left -join '|') -cne ($right -join '|')) { "${Label}: the fixture has [$($left -join ', ')] and the other side [$($right -join ', ')]" }
    }

    function Get-VocabularyProblem {
        # What differs between the vocabularies of the fixture and what the orchestrator did (the Observed record that the Describe builds from
        # real calls), and the reasons that the orchestrator assigns against the canonical registry.
        [CmdletBinding()]
        [OutputType([string[]])]
        param([Parameter(Mandatory)][object]$Vocabulary, [Parameter(Mandatory)][object]$Observed)
        $context = $Vocabulary.stageContext
        $run = $Vocabulary.stageModulesRun
        $present = @($context.absentMembers | Where-Object { $_ -cin @($Observed.ContextMembers) })
        $unregistered = @($run.unavailableReasonsAssigned | Where-Object { $_ -cnotin @($Observed.RegistryReasons) })
        $lines = @(
            Compare-VocabularyList -Label 'stageContext.members' -Expected @($context.members) -Actual @($Observed.ContextMembers)
            Compare-VocabularyList -Label 'stageContext.drillWindowMembers' -Expected @($context.drillWindowMembers) -Actual @($Observed.DrillWindowMembers)
            Compare-VocabularyList -Label 'stageContext.twinMembers' -Expected @($context.twinMembers) -Actual @($Observed.TwinMembers)
            Compare-VocabularyList -Label 'stageContext.twinMembers (the answer of Resolve-TwinContext)' -Expected @($context.twinMembers) -Actual @($Observed.ResolveTwinMembers)
            Compare-VocabularyList -Label 'stageContext.restoreMembers' -Expected @($context.restoreMembers) -Actual @($Observed.RestoreMembers)
            Compare-VocabularyList -Label 'stageContext.cleanupRefRequiredMembers' -Expected @($context.cleanupRefRequiredMembers) -Actual @($Observed.CleanupRefRequired) -AsSet
            $(if ($present.Count -gt 0) { "stageContext.absentMembers: the context has [$($present -join ', ')]" })
            Compare-VocabularyList -Label 'stageModulesRun.resultMembers' -Expected @($run.resultMembers) -Actual @($Observed.ResultMembers)
            Compare-VocabularyList -Label 'stageModulesRun.coverageMembers' -Expected @($run.coverageMembers) -Actual @($Observed.CoverageMembers)
            Compare-VocabularyList -Label 'stageModulesRun.gateMembers' -Expected @($run.gateMembers) -Actual @($Observed.GateMembers)
            Compare-VocabularyList -Label 'stageModulesRun.gateOutcomes' -Expected @($run.gateOutcomes) -Actual @($Observed.GateOutcomes) -AsSet
            Compare-VocabularyList -Label 'stageModulesRun.gateReasonCodes' -Expected @($run.gateReasonCodes) -Actual @($Observed.GateReasonCodes) -AsSet
            $(if ([string]$run.lastClass -cne [string]$Observed.LastClass) { "stageModulesRun.lastClass: the fixture has '$($run.lastClass)' and the module that ran last has the class '$($Observed.LastClass)'" })
            $(if ([int]$run.defaultTimeoutMinutes -ne [int]$Observed.DefaultMinutes) { "stageModulesRun.defaultTimeoutMinutes: the fixture has $($run.defaultTimeoutMinutes) and a module got $($Observed.DefaultMinutes)" })
            Compare-VocabularyList -Label 'stageModulesRun.timeoutMinutesRange (min, max)' -Expected @($run.timeoutMinutesRange.min, $run.timeoutMinutesRange.max) -Actual @($Observed.HonouredMinutes)
            Compare-VocabularyList -Label 'stageModulesRun.unavailableReasonsAssigned' -Expected @($run.unavailableReasonsAssigned) -Actual @($Observed.UnavailableReasons) -AsSet
            Compare-VocabularyList -Label 'stageModulesRun.skippedReasonsAssigned' -Expected @($run.skippedReasonsAssigned) -Actual @($Observed.SkippedReasons) -AsSet
            $(if ($unregistered.Count -gt 0) { "stageModulesRun.unavailableReasonsAssigned: [$($unregistered -join ', ')] are not in canonical-registry.json" })
            $(if ([string]$run.artifactFolder -cne [string]$Observed.ArtifactFolder) { "stageModulesRun.artifactFolder: the fixture has '$($run.artifactFolder)' and the orchestrator wrote under '$($Observed.ArtifactFolder)'" })
            Compare-VocabularyList -Label 'orchestratorErrors' -Expected @($Vocabulary.orchestratorErrors) -Actual @($Observed.ErrorIds) -AsSet
        )
        [string[]]@($lines | Where-Object { $_ })
    }

    function Get-ProfileRowObservedProblem {
        # One line for each row, in each set of rows that Resolve-StageProfile returned, that does not hold exactly the members of profileRow.members of the
        # fixture in that order; a set with no row is a problem too, because a comparison of nothing proves nothing.
        [CmdletBinding()]
        [OutputType([string[]])]
        param([Parameter(Mandatory)][object]$Vocabulary, [Parameter(Mandatory)][System.Collections.IDictionary]$RowSet)
        $lines = [System.Collections.Generic.List[string]]::new()
        foreach ($setName in $RowSet.Keys) {
            $rows = @($RowSet[$setName])
            if ($rows.Count -eq 0) { $lines.Add("${setName}: Resolve-StageProfile returned no row"); continue }
            foreach ($item in $rows) {
                $line = Compare-VocabularyList -Label "profileRow.members ($setName, row $($item.id))" -Expected @($Vocabulary.profileRow.members) -Actual @($item.PSObject.Properties.Name)
                if ($line) { $lines.Add($line) }
            }
        }
        [string[]]$lines.ToArray()
    }

    function Edit-Vocabulary {
        # A copy of the vocabularies of the fixture with one edit, for the mutants of the two comparisons.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        [OutputType([pscustomobject])]
        param([Parameter(Mandatory)][object]$Vocabulary, [Parameter(Mandatory)][string]$Kind)
        $copy = ConvertTo-Json -InputObject $Vocabulary -Depth 12 | ConvertFrom-Json -Depth 12
        $context = $copy.stageContext
        $run = $copy.stageModulesRun
        switch ($Kind) {
            'context-drop' { $context.members = @($context.members | Select-Object -SkipLast 1) }
            'context-swap' { $context.members = @($context.members[1], $context.members[0]) + @($context.members | Select-Object -Skip 2) }
            'context-add' { $context.members = @($context.members) + 'Bogus' }
            'drill-window-drop' { $context.drillWindowMembers = @($context.drillWindowMembers | Select-Object -SkipLast 1) }
            'twin-drop' { $context.twinMembers = @($context.twinMembers | Where-Object { $_ -cne 'VnetId' }) }
            'restore-add' { $context.restoreMembers = @($context.restoreMembers) + 'Extra' }
            'absent-empty' { $context.absentMembers = @() }
            'absent-present' { $context.absentMembers = @($context.absentMembers) + 'RunId' }
            'cleanup-add' { $context.cleanupRefRequiredMembers = @($context.cleanupRefRequiredMembers) + 'proof' }
            'result-drop-diagnostics' { $run.resultMembers = @($run.resultMembers | Where-Object { $_ -cne 'diagnostics' }) }
            'result-add' { $run.resultMembers = @($run.resultMembers) + 'extra' }
            'coverage-swap' { $run.coverageMembers = @($run.coverageMembers[1], $run.coverageMembers[0], $run.coverageMembers[2]) }
            'gate-add' { $run.gateMembers = @($run.gateMembers) + 'extra' }
            'outcome-add' { $run.gateOutcomes = @($run.gateOutcomes) + 'blocked' }
            'codes-drop' { $run.gateReasonCodes = @($run.gateReasonCodes | Select-Object -SkipLast 1) }
            'codes-add' { $run.gateReasonCodes = @($run.gateReasonCodes) + 'gate-found' }
            'class-change' { $run.lastClass = 'classification' }
            'timeout-default' { $run.defaultTimeoutMinutes = 16 }
            'timeout-min' { $run.timeoutMinutesRange.min = 2 }
            'timeout-max' { $run.timeoutMinutesRange.max = 1441 }
            'reason-add' { $run.unavailableReasonsAssigned = @($run.unavailableReasonsAssigned) + 'region' }
            'reason-unregistered' { $run.unavailableReasonsAssigned = @('timeout', 'engine-error', 'not-in-the-registry') }
            'skipped-add' { $run.skippedReasonsAssigned = @($run.skippedReasonsAssigned) + 'switched-off' }
            'folder-change' { $run.artifactFolder = 'other' }
            'errors-add' { $copy.orchestratorErrors = @($copy.orchestratorErrors) + 'StageOther' }
            'entrypoint-flip' { $copy.moduleEntrypoint.parameters[0].mandatory = $false }
            'preflight-member' { $copy.preflightRow.optionalMembers = @('remediation', 'extra') }
            'row-drop-last' { $copy.profileRow.members = @($copy.profileRow.members | Select-Object -SkipLast 1) }
            'row-drop-recommended' { $copy.profileRow.members = @($copy.profileRow.members | Where-Object { $_ -cne 'recommended' }) }
            'row-swap-last-two' {
                $names = @($copy.profileRow.members)
                $copy.profileRow.members = @($names | Select-Object -SkipLast 2) + @($names[-1], $names[-2])
            }
            'row-swap-first-two' {
                $names = @($copy.profileRow.members)
                $copy.profileRow.members = @($names[1], $names[0]) + @($names | Select-Object -Skip 2)
            }
            'row-rename-weight' { $copy.profileRow.members = @($copy.profileRow.members | ForEach-Object { if ($_ -ceq 'weight') { 'weights' } else { $_ } }) }
            'row-rename-id' { $copy.profileRow.members = @($copy.profileRow.members | ForEach-Object { if ($_ -ceq 'id') { 'identifier' } else { $_ } }) }
            'row-add' { $copy.profileRow.members = @($copy.profileRow.members) + 'extra' }
        }
        $copy
    }

    Import-Module (Join-Path $script:LibRoot 'ScanJson.psm1')
    Import-Module (Join-Path $script:LibRoot 'ScanEngine.Common.psm1')
    Import-Module (Join-Path $script:LibRoot 'ScanProfile.psm1')
    Import-Module (Join-Path $script:LibRoot 'StageModule.Common.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibRoot 'StageProfile.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibRoot 'StageOrchestrator.psm1') -ErrorAction Stop
}

AfterAll {
    Remove-Item -Path 'Function:\Mutant-Surface' -ErrorAction SilentlyContinue
    # A shared library that another file loaded stays, with the instance that its dependents hold: the one-process run of tests/unit must see the module table as it was.
    # Removes only the repository modules that this file loaded. A module that an earlier file loaded stays, read-only while the others go: Remove-Module also removes the modules that the removed one imported unless they are in the top-level table.
    $loadedModules = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($script:RepoRoot, [System.StringComparison]::OrdinalIgnoreCase) })
    $addedNames = @($loadedModules | Where-Object { $_.Name -notin $script:ModulesBefore } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $shielded = @($loadedModules | Where-Object { $_.Name -in $script:ModulesBefore -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })
    foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly }
    try { if ($addedNames.Count -gt 0) { Remove-Module -Name $addedNames -ErrorAction SilentlyContinue } }
    finally { foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadWrite } }
}

Describe 'the exports of the two libraries are the pinned ones' {
    It 'lists exactly the pinned exports of <ModuleName>, and so does the module that is loaded' -ForEach $script:ModuleCase {
        $expected = [string[]]@($script:Fixture.exports.$ModuleFile)
        $expected.Count | Should -BeGreaterThan 3
        $text = [System.IO.File]::ReadAllText((Join-Path $script:LibRoot $ModuleFile))
        { Assert-ExportMatch -Module $ModuleFile -Actual (Get-ExportNameFromText -Text $text) -Expected $expected } | Should -Not -Throw
        { Assert-ExportMatch -Module $ModuleName -Actual ([string[]]@((Get-Module $ModuleName).ExportedFunctions.Keys)) -Expected $expected } | Should -Not -Throw
        (Get-ExportNameFromText -Text $text | Sort-Object -CaseSensitive) | Should -Be (@((Get-Module $ModuleName).ExportedFunctions.Keys) | Sort-Object -CaseSensitive)
    }

    It 'refuses a copy of <ModuleName> with an export added, one removed and one renamed' -ForEach $script:ModuleCase {
        $expected = [string[]]@($script:Fixture.exports.$ModuleFile)
        $text = [System.IO.File]::ReadAllText((Join-Path $script:LibRoot $ModuleFile))
        $statement = [regex]::Match($text, '(?m)^Export-ModuleMember -Function [^\r\n]+').Value
        $statement | Should -Not -BeNullOrEmpty
        $last = $expected[-1]
        $first = $expected[0]
        $variant = @(
            $statement + ', Get-MutantExtra'
            $statement.Replace(", $last", '')
            $statement.Replace($first, $first + 'X')
        )
        foreach ($edited in $variant) {
            $edited | Should -Not -BeExactly $statement
            $mutant = $text.Replace($statement, $edited)
            { Assert-ExportMatch -Module $ModuleFile -Actual (Get-ExportNameFromText -Text $mutant) -Expected $expected } | Should -Throw -ExpectedMessage '*are not the pinned ones*'
        }
    }

    It 'finds no function of the pinned fixture that a module does not export' {
        $names = @($script:Fixture.functions.PSObject.Properties | ForEach-Object { $_.Name })
        $names.Count | Should -BeGreaterThan 3
        foreach ($name in $names) {
            $module = $script:Fixture.functions.$name.module
            $exports = [string[]]@($script:Fixture.exports.$module)
            $name | Should -BeIn $exports
        }
    }
}

Describe 'the signatures of the pinned functions' {
    It 'declares <FunctionName> as the fixture pins it' -ForEach @($script:PinnedFunction | ForEach-Object { @{ FunctionName = $_ } }) {
        { Assert-ExportedSurface -Name $FunctionName -Expected $script:Fixture.functions.$FunctionName } | Should -Not -Throw
    }

    It 'refuses a <Kind> edit of the declaration of <FunctionName>' -ForEach $script:MutantCase {
        $moduleFile = $script:Fixture.functions.$FunctionName.module
        $fileText = [System.IO.File]::ReadAllText((Join-Path $script:LibRoot $moduleFile))
        $mutantText = New-MutantText -FileText $fileText -Name $FunctionName -Kind $Kind
        $parseErrors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseInput($mutantText, [ref]$null, [ref]$parseErrors)
        @($parseErrors) | Should -HaveCount 0 -Because 'the mutant must be a function that parses'
        $mutantText | Should -Not -BeExactly (Get-FunctionDefinition -Text $fileText -Name $FunctionName).Extent.Text.Replace("function $FunctionName", 'function Mutant-Surface')
        . ([scriptblock]::Create($mutantText))
        try {
            { Assert-ExportedSurface -Name 'Mutant-Surface' -Expected $script:Fixture.functions.$FunctionName } | Should -Throw -ExpectedMessage '*is not the expected one*'
        }
        finally { Remove-Item -Path 'Function:\Mutant-Surface' -ErrorAction SilentlyContinue }
    }

    It 'accepts the unedited text of <FunctionName> defined under another name (the control of the mutants)' -ForEach @($script:PinnedFunction | ForEach-Object { @{ FunctionName = $_ } }) {
        $moduleFile = $script:Fixture.functions.$FunctionName.module
        $fileText = [System.IO.File]::ReadAllText((Join-Path $script:LibRoot $moduleFile))
        $function = Get-FunctionDefinition -Text $fileText -Name $FunctionName
        . ([scriptblock]::Create($function.Extent.Text.Replace("function $FunctionName", 'function Mutant-Surface')))
        try { { Assert-ExportedSurface -Name 'Mutant-Surface' -Expected $script:Fixture.functions.$FunctionName } | Should -Not -Throw }
        finally { Remove-Item -Path 'Function:\Mutant-Surface' -ErrorAction SilentlyContinue }
    }
}

Describe 'the extension keys of the fixture are what New-StageContext and the key table of the module say' {
    BeforeAll {
        $script:KeyRow = @($script:Fixture.extensionKeys)
    }

    It 'lists a key for every stage, TtlMinutes first, and the restore keys in order' {
        foreach ($stage in @($script:Fixture.vocabularies.stages)) {
            $mine = @($script:KeyRow | Where-Object { $_.stage -ceq $stage })
            $mine | Should -Not -HaveCount 0 -Because "the stage $stage has a TtlMinutes key"
            $mine[0].name | Should -BeExactly 'TtlMinutes'
        }
        (@($script:KeyRow | Where-Object { $_.stage -ceq 'restore' } | ForEach-Object { $_.name }) -join ',') | Should -BeExactly 'TtlMinutes,OssSubstrate,OssFixtureDir,OssTestRepositoryGroup'
        (@($script:KeyRow | Where-Object { $_.stage -ceq 'score' } | ForEach-Object { $_.name }) -join ',') | Should -BeExactly 'TtlMinutes,StageResults,Recommended,Weights,Gates,Measured,Targets'
        (@($script:KeyRow | Where-Object { $_.stage -ceq 'functional' } | ForEach-Object { $_.name }) -join ',') | Should -BeExactly 'TtlMinutes,AddressPrefixes'
    }

    It 'is what New-StageContext does: members in list order, defaults, what each key accepts and refuses, and every other key refused naming the key and the stage' {
        @(Get-ExtensionBehaviourProblem -Row $script:KeyRow -AllStages) | Should -HaveCount 0
    }

    It 'is the private key table of StageOrchestrator.psm1, field by field' {
        @(Get-ExtensionTableProblem -Row $script:KeyRow) | Should -HaveCount 0
    }

    It 'refuses a <Kind> edit of <Name> of the stage <Stage> when it compares the fixture with the private key table' -ForEach $script:ExtensionMutant {
        $edited = Edit-ExtensionRow -Row $script:KeyRow -Stage $Stage -Name $Name -Kind $Kind
        @(Get-ExtensionTableProblem -Row $edited) | Should -Not -HaveCount 0
    }

    It 'refuses a <Kind> edit of <Name> of the stage <Stage> when it compares the fixture with New-StageContext' -ForEach @($script:ExtensionMutant | Where-Object { $_.Behaviour }) {
        $edited = Edit-ExtensionRow -Row $script:KeyRow -Stage $Stage -Name $Name -Kind $Kind
        $affected = if ($Kind -ceq 'stage') { @($Stage, $(if ($Stage -ceq 'functional') { 'protect' } else { 'functional' })) } else { @($Stage) }
        $subset = @($edited | Where-Object { [string]$_.stage -cin $affected })
        @(Get-ExtensionBehaviourProblem -Row $subset) | Should -Not -HaveCount 0
    }

    It 'finds a refusal of the wrong kind: another error id, a message without the key, and a key that is accepted' {
        Get-ExtensionRefusalProblem -Stage 'protect' -Extension @{ TtlMinutes = 29 } -Key 'TtlMinutes' -Label 'a value below the minimum' | Should -BeNullOrEmpty
        Get-ExtensionRefusalProblem -Stage 'protect' -Extension @{ TtlMinutes = 480 } -Key 'TtlMinutes' -Label 'a valid value' | Should -Match 'was accepted'
        Get-ExtensionRefusalProblem -Stage 'protect' -Extension @{ TtlMinutes = 29 } -Key 'OtherKey' -Label 'a value below the minimum' | Should -Match 'does not name the key'
        Get-ExtensionRefusalProblem -Stage 'bogus' -Extension @{ TtlMinutes = 29 } -Key 'TtlMinutes' -Label 'a stage that does not exist' | Should -Match 'not StageContextInvalid'
    }
}

Describe 'the vocabularies of the fixture are what the orchestrator does' {

    BeforeAll {
        $script:SurfaceWork = Join-Path $TestDrive 'vocabulary'
        $null = New-Item -ItemType Directory -Path $script:SurfaceWork -Force
        $script:ProbeLog = Join-Path $script:SurfaceWork 'probe.log'

        function New-SurfaceRow {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param(
                [Parameter(Mandatory)][string]$Id,
                [bool]$Enabled = $true,
                [string]$Mode = 'advisory',
                [bool]$Required = $false,
                [string]$Class = '',
                [string]$Source = 'default',
                [object]$Options = $null,
                [bool]$Recommended = $true
            )
            $table = if ($null -ne $Options) { $Options } else { [ordered]@{} }
            [pscustomobject][ordered]@{ id = $Id; stage = 'protect'; enabled = $Enabled; mode = $Mode; required = $Required; options = $table; source = $Source; reason = $null; class = $Class; recommended = $Recommended; weight = 1.0 }
        }

        function New-SurfaceContext {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][datetime]$Deadline)
            $arguments = Get-SurfaceContextArgument -Stage 'protect'
            $arguments['ArtifactsDir'] = Join-Path $script:SurfaceWork $Name
            $arguments['DeadlineUtc'] = $Deadline
            New-StageContext @arguments
        }

        function Get-ErrorId {
            param([Parameter(Mandatory)][scriptblock]$Action)
            try { & $Action; '' } catch { $_.FullyQualifiedErrorId }
        }

        function Read-ProbeLog {
            # The modules that ran, in order, and the minutes that each one had until its deadline when it started: one line "id|minutes" each.
            [CmdletBinding()]
            param()
            if (-not (Test-Path -LiteralPath $script:ProbeLog)) { return }
            [System.IO.File]::ReadAllLines($script:ProbeLog) | ForEach-Object {
                $parts = $_.Split('|')
                [pscustomobject]@{ Id = $parts[0]; Minutes = [double]::Parse($parts[1], [System.Globalization.CultureInfo]::InvariantCulture) }
            }
        }

        # A module of the test that records when it ran and how long its deadline is.
        $probeRoot = Join-Path $script:SurfaceWork 'probe'
        $null = New-Item -ItemType Directory -Path $probeRoot -Force
        $probeText = @"
[CmdletBinding()]
param([Parameter(Mandatory)][pscustomobject]`$Context, [hashtable]`$Options = @{}, [switch]`$Preflight)
if (`$Preflight) { return @() }
Import-Module '$((Join-Path $script:LibRoot 'StageModule.Common.psm1'))'
`$id = [System.IO.Path]::GetFileNameWithoutExtension(`$PSCommandPath)
`$minutes = (`$Context.DeadlineUtc - [datetime]::UtcNow).TotalMinutes
Add-Content -LiteralPath '$($script:ProbeLog)' -Value ([string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0}|{1}', `$id, `$minutes))
New-StageModuleResult -Stage `$Context.Stage -ModuleId `$id -CoverageState complete -Scope @{ unit = 'restored-ref'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }
"@
        foreach ($id in @('a-triage', 'b-plain', 'c-plain')) { [System.IO.File]::WriteAllText((Join-Path $probeRoot "$id.ps1"), $probeText, [System.Text.UTF8Encoding]::new($false)) }

        # The run order and the default deadline.
        $far = [datetime]::UtcNow.AddDays(3)
        $rowsOne = @((New-SurfaceRow -Id 'a-triage' -Class 'ai-triage'), (New-SurfaceRow -Id 'b-plain'), (New-SurfaceRow -Id 'c-plain'))
        $null = Invoke-StageModules -Stage protect -ModuleRoot $probeRoot -Profile $rowsOne -Context (New-SurfaceContext -Name 'probe-one' -Deadline $far)
        $logOne = @(Read-ProbeLog)
        $order = @($logOne | ForEach-Object { $_.Id })
        $defaultMinutes = [int][System.Math]::Round(@($logOne | Where-Object { $_.Id -ceq 'b-plain' })[0].Minutes)
        # Options.timeoutMinutes at each end of the range.
        $min = [int]$script:Fixture.vocabularies.stageModulesRun.timeoutMinutesRange.min
        $max = [int]$script:Fixture.vocabularies.stageModulesRun.timeoutMinutesRange.max
        Remove-Item -LiteralPath $script:ProbeLog -Force
        $rowsTwo = @((New-SurfaceRow -Id 'b-plain' -Options ([ordered]@{ timeoutMinutes = $min })), (New-SurfaceRow -Id 'c-plain' -Options ([ordered]@{ timeoutMinutes = $max })))
        $null = Invoke-StageModules -Stage protect -ModuleRoot $probeRoot -Profile $rowsTwo -Context (New-SurfaceContext -Name 'probe-two' -Deadline $far)
        $logTwo = @(Read-ProbeLog)
        $honoured = @($logTwo | ForEach-Object { [int][System.Math]::Round($_.Minutes) })

        # One run over the mock modules: a gate module that finds, a required gate module that is unavailable, a plain one, an ai-triage one.
        $rowsA = @(
            (New-SurfaceRow -Id 'mock-complete')
            (New-SurfaceRow -Id 'mock-high-finding' -Mode 'gate')
            (New-SurfaceRow -Id 'mock-unavailable' -Mode 'gate' -Required $true)
            (New-SurfaceRow -Id 'mock-partial' -Class 'ai-triage')
        )
        $script:ArtifactsA = Join-Path $script:SurfaceWork 'run-a'
        $script:RunA = Invoke-StageModules -Stage protect -ModuleRoot $script:MockRoot -Profile $rowsA -Context (New-SurfaceContext -Name 'run-a' -Deadline ([datetime]::UtcNow.AddMinutes(5)))
        $script:RunPassed = Invoke-StageModules -Stage protect -ModuleRoot $script:MockRoot -Profile @((New-SurfaceRow -Id 'mock-complete')) -Context (New-SurfaceContext -Name 'run-passed' -Deadline ([datetime]::UtcNow.AddMinutes(5)))

        # One run over the fault scenarios: a module that throws, one with no script and one switched off by a manifest; and one that outlives its deadline.
        $rowsC = @(
            (New-SurfaceRow -Id 'mock-throws')
            (New-SurfaceRow -Id 'no-script-yet')
            (New-SurfaceRow -Id 'switched-off' -Enabled $false -Recommended $true -Source 'manifest')
        )
        $faultRoot = Join-Path $script:MockRoot 'faults'
        $runC = Invoke-StageModules -Stage protect -ModuleRoot $faultRoot -Profile $rowsC -Context (New-SurfaceContext -Name 'run-faults' -Deadline ([datetime]::UtcNow.AddMinutes(5)))
        $runD = Invoke-StageModules -Stage protect -ModuleRoot $faultRoot -Profile @((New-SurfaceRow -Id 'mock-slow')) -Context (New-SurfaceContext -Name 'run-slow' -Deadline ([datetime]::UtcNow.AddSeconds(2)))

        # A context with everything in it, and the refusals of the three typed errors.
        $arguments = Get-SurfaceContextArgument -Stage 'protect'
        $subscription = $arguments.SubscriptionId
        $base = "/subscriptions/$subscription/resourceGroups/rg-twin/providers"
        $cleanup = [ordered]@{ kind = 'vm'; resourceId = "$base/Microsoft.Compute/virtualMachines/vm1"; createdByRunId = 'surface-001' }
        $restore = [pscustomobject]@{ Provider = 'surface'; RestoredRefs = @(); CleanupRefs = @([pscustomobject]$cleanup) }
        $start = [datetime]::UtcNow.AddHours(-1)
        $script:FullContext = New-StageContext @arguments -Restore $restore -DrillStartUtc $start -DrillEndUtc ($start.AddMinutes(30)) -DeadlineUtc ([datetime]::UtcNow.AddMinutes(5))
        $resolved = Resolve-TwinContext -SubscriptionId $arguments.SubscriptionId -ResourceGroup $arguments.TwinRg -Region $arguments.Region -Stage1Result $arguments.Stage1Result
        $required = foreach ($member in $cleanup.Keys) {
            $without = [ordered]@{}
            foreach ($key in $cleanup.Keys) { if ($key -cne $member) { $without[$key] = $cleanup[$key] } }
            $broken = [pscustomobject]@{ Provider = 'surface'; RestoredRefs = @(); CleanupRefs = @([pscustomobject]$without) }
            if ((Get-ErrorId -Action { $null = New-StageContext @arguments -Restore $broken }) -ceq 'StageContextInvalid') { $member }
        }
        $badSubscription = $arguments.Clone()
        $badSubscription['SubscriptionId'] = 'not-a-guid'
        $errorIds = @(
            (Get-ErrorId -Action { $null = New-StageContext @badSubscription })
            (Get-ErrorId -Action { $null = Invoke-StageModules -Stage protect -ModuleRoot ' ' -Profile @() -Context $script:FullContext })
            (Get-ErrorId -Action { $null = Get-StageGateOutcome -Result @('not a result') })
        )

        $artifactRoot = Join-Path $script:SurfaceWork 'run-a'
        $files = @(Get-ChildItem -LiteralPath $artifactRoot -Recurse -File | ForEach-Object { $_.FullName.Substring($artifactRoot.Length).TrimStart('\', '/') -replace '\\', '/' })
        $registry = [System.IO.File]::ReadAllText($script:RegistryPath) | ConvertFrom-Json -Depth 10
        $resultsC = @($runC.results) + @($runD.results)
        $script:Observed = [pscustomobject]@{
            ContextMembers      = @($script:FullContext.PSObject.Properties.Name)
            DrillWindowMembers  = @($script:FullContext.DrillWindow.PSObject.Properties.Name)
            TwinMembers         = @($script:FullContext.Twin.PSObject.Properties.Name)
            ResolveTwinMembers  = @($resolved.PSObject.Properties.Name)
            RestoreMembers      = @($script:FullContext.Restore.PSObject.Properties.Name)
            CleanupRefRequired  = @($required)
            ResultMembers       = @($script:RunA.PSObject.Properties.Name)
            CoverageMembers     = @($script:RunA.coverage.PSObject.Properties.Name)
            GateMembers         = @($script:RunA.gate.PSObject.Properties.Name)
            GateOutcomes        = @($script:RunA.gate.outcome, $script:RunPassed.gate.outcome | Select-Object -Unique)
            GateReasonCodes     = @($script:RunA.gate.reasons | ForEach-Object { ([string]$_ -split ':')[0] } | Select-Object -Unique)
            LastClass           = @($rowsOne | Where-Object { $_.id -ceq $order[-1] })[0].class
            DefaultMinutes      = $defaultMinutes
            HonouredMinutes     = $honoured
            UnavailableReasons  = @($resultsC | Where-Object { $_.coverage.state -ceq 'unavailable' } | ForEach-Object { [string]$_.coverage.reason } | Select-Object -Unique)
            SkippedReasons      = @($resultsC | Where-Object { $_.coverage.state -ceq 'skipped' } | ForEach-Object { [string]$_.coverage.reason } | Select-Object -Unique)
            ArtifactFolder      = ($files[0] -split '/')[0]
            ArtifactFiles       = @($files)
            ErrorIds            = @($errorIds | Where-Object { $_ })
            RegistryReasons     = @($registry.unavailableReasons)
        }
    }

    It 'observes a run: the probe modules ran, the ai-triage one last' {
        $script:Observed.LastClass | Should -BeExactly 'ai-triage'
        $script:Observed.DefaultMinutes | Should -Be 15
        $script:Observed.HonouredMinutes | Should -Be @(1, 1440)
        $script:Observed.UnavailableReasons | Should -Not -HaveCount 0
        $script:Observed.SkippedReasons | Should -Not -HaveCount 0
        $script:Observed.ErrorIds | Should -HaveCount 3
        $script:Observed.ArtifactFiles | Should -Contain 'stage-modules/protect/mock-complete.json'
    }

    It 'is what the orchestrator does: the context, the run result, the gate, the reasons, the artifact folder and the typed errors' {
        @(Get-VocabularyProblem -Vocabulary $script:Fixture.vocabularies -Observed $script:Observed) | Should -HaveCount 0
    }

    It 'refuses a <Kind> edit of the vocabularies when it compares them with the orchestrator' -ForEach @($script:VocabularyMutant | Where-Object { $_.Observed }) {
        $edited = Edit-Vocabulary -Vocabulary $script:Fixture.vocabularies -Kind $Kind
        @(Get-VocabularyProblem -Vocabulary $edited -Observed $script:Observed) | Should -Not -HaveCount 0
    }

}

Describe 'the profile row of the fixture is what Resolve-StageProfile returns, for the stage scan and for a stage of stage-modules/' {

    BeforeAll {
        $emptyManifest = [pscustomobject]@{}
        # The scan stage is read from the catalog of the repository, a stage of stage-modules/ from the mock catalog (the stage protect), and a profile file
        # that switches a scan module off gives rows of the source profile: every kind of row is compared, not one.
        $profileFile = Join-Path $TestDrive 'profile-row-scan.json'
        [System.IO.File]::WriteAllText($profileFile, '{"defender-ti":{"enabled":false}}', [System.Text.UTF8Encoding]::new($false))
        $script:RowSet = [ordered]@{
            'the stage scan'                       = @(Resolve-StageProfile -Manifest $emptyManifest -CellType validation-twin -Stage scan)
            'the stage scan with a profile file'   = @(Resolve-StageProfile -Manifest $emptyManifest -CellType forensic -Stage scan -ProfilePath $profileFile)
            'the stage protect of the mock catalog' = @(Resolve-StageProfile -Manifest $emptyManifest -CellType validation-twin -Stage protect -CatalogRoot (Join-Path $script:MockRoot 'catalog'))
        }
    }

    It 'compares rows of every kind: each set has rows, and the rows of the scan stage and of a stage of stage-modules/ are told apart by their stage' {
        foreach ($setName in $script:RowSet.Keys) { @($script:RowSet[$setName]).Count | Should -BeGreaterThan 0 -Because $setName }
        @($script:RowSet['the stage scan'] | ForEach-Object { $_.stage } | Select-Object -Unique) | Should -Be @('scan')
        @($script:RowSet['the stage protect of the mock catalog'] | ForEach-Object { $_.stage } | Select-Object -Unique) | Should -Be @('protect')
        @($script:RowSet['the stage scan with a profile file'] | ForEach-Object { $_.source } | Select-Object -Unique) | Should -Contain 'profile'
    }

    It 'gives every row exactly the members of profileRow.members, in order' {
        @(Get-ProfileRowObservedProblem -Vocabulary $script:Fixture.vocabularies -RowSet $script:RowSet) | Should -HaveCount 0
    }

    It 'refuses a <Kind> edit of profileRow.members' -ForEach $script:ProfileRowFixtureMutant {
        $edited = Edit-Vocabulary -Vocabulary $script:Fixture.vocabularies -Kind "row-$Kind"
        @(Get-ProfileRowObservedProblem -Vocabulary $edited -RowSet $script:RowSet) | Should -Not -HaveCount 0
    }

    It 'refuses a set of rows that is empty' {
        @(Get-ProfileRowObservedProblem -Vocabulary $script:Fixture.vocabularies -RowSet ([ordered]@{ 'nothing' = @() })) | Should -HaveCount 1
    }
}
