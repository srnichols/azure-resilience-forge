#Requires -Version 7.4

# The three descriptors of the optional corroboration signals: src/manifests/catalog/stage-modules/score/wara-benchmark.json, advisor-signal.json and secure-score-signal.json. What
# the descriptor contract fixes member by member, what the descriptor schema of the stage-descriptor contract accepts (with controls that the check can fail), what the module reads from the same options, roles and reasons (the ranges,
# the role name, the words), that the three ids are the ones that definition.json lists as corroboration, how the catalog reader sees the three files, which stage, id, class, maturity and group each holds, and that the three reasons which the
# registry does not list behave as the stage-result contract says. Enabled is pinned false and required false in the five CELL types: a signal is opt-in and never a gate.

BeforeDiscovery {
    $script:Case = @(
        @{ Id = 'wara-benchmark'; Name = 'Invoke-WaraBenchmark'; Azure = $false; VerdictSource = 'control-plane'; Reason = @('input-format', 'not-assessed'); Property = @('resultPath', 'timeoutMinutes') }
        @{ Id = 'advisor-signal'; Name = 'Invoke-AdvisorSignal'; Azure = $true; VerdictSource = 'cloud-side'; Reason = @('input-format', 'item-limit'); Property = @('timeoutMinutes') }
        @{ Id = 'secure-score-signal'; Name = 'Invoke-SecureScoreSignal'; Azure = $true; VerdictSource = 'cloud-side'; Reason = @('input-format', 'item-limit'); Property = @('timeoutMinutes') }
    )
    $script:AzureCase = @($script:Case | Where-Object { $_.Azure })
    # Each option value is judged twice, by the schema of the descriptor (which the profile applies before a run) and by the module (which reads the same option with literal keys).
    $edge = @(
        @{ Option = 'timeoutMinutes'; Shown = '1'; Value = 1; Valid = $true }
        @{ Option = 'timeoutMinutes'; Shown = '240'; Value = 240; Valid = $true }
        @{ Option = 'timeoutMinutes'; Shown = '0'; Value = 0; Valid = $false }
        @{ Option = 'timeoutMinutes'; Shown = '241'; Value = 241; Valid = $false }
        @{ Option = 'timeoutMinutes'; Shown = '15.5'; Value = 15.5; Valid = $false }
        @{ Option = 'timeoutMinutes'; Shown = 'the text 15'; Value = '15'; Valid = $false }
        @{ Option = 'timeoutMinutes'; Shown = 'true'; Value = $true; Valid = $false }
        @{ Option = 'other'; Shown = '1, an option that the descriptor does not have'; Value = 1; Valid = $false }
        @{ Option = 'resultPath'; Shown = 'a path, an option that only the benchmark module has'; Value = 'benchmark.json'; Valid = $null }
    )
    $script:EdgeCase = @(foreach ($case in $script:Case) {
            foreach ($row in $edge) {
                $valid = $row.Valid
                if ($null -eq $valid) { $valid = -not $case.Azure }
                @{ Id = $case.Id; Name = $case.Name; Option = $row.Option; Shown = $row.Shown; Value = $row.Value; Valid = $valid }
            }
        })
    $script:PathCase = @(
        @{ Shown = '512 characters'; Value = ('a' * 512); Valid = $true }
        @{ Shown = '513 characters'; Value = ('a' * 513); Valid = $false }
        @{ Shown = 'a number'; Value = 5; Valid = $false }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ScoreSignalsTestSupport.ps1')
    $script:Import = Import-SignalModule -Orchestrator
    $script:RepoRoot = Get-SignalRepoRoot
    $script:CatalogRoot = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog'
    $script:SchemaText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'))
    $script:CellTypeName = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
    $script:SignalModule = Get-Module -Name 'ScoreSignals'
    $script:Registry = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:CatalogRoot 'stage-modules' 'canonical-registry.json'))) -Depth 20

    function Get-SignalDescriptorPath {
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][string]$Id)

        Join-Path $script:CatalogRoot 'stage-modules' 'score' "$Id.json"
    }

    function Get-SignalDescriptorText {
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][string]$Id)

        [System.IO.File]::ReadAllText((Get-SignalDescriptorPath -Id $Id))
    }

    function Read-SignalDescriptor {
        [CmdletBinding()]
        [OutputType([pscustomobject])]
        param([Parameter(Mandatory)][string]$Id)

        ConvertFrom-Json -InputObject (Get-SignalDescriptorText -Id $Id) -Depth 30
    }
}

AfterAll {
    Remove-SignalModule -State $script:Import
}

Describe 'the descriptors of the optional signals: the schema of the stage-descriptor contract' {

    It '<Id> validates against stage-module-descriptor.schema.json with Test-Json' -ForEach $script:Case {
        $problem = @()
        $valid = Test-Json -Json (Get-SignalDescriptorText -Id $Id) -Schema $script:SchemaText -ErrorAction SilentlyContinue -ErrorVariable problem
        $valid | Should -BeTrue -Because (@($problem | ForEach-Object { $_.Exception.Message }) -join '; ')
    }

    It 'refuses an empty object, so that the schema check is not one that answers true for every input' {
        Test-Json -Json '{}' -Schema $script:SchemaText -ErrorAction SilentlyContinue | Should -BeFalse
    }

    It 'refuses a copy of the Advisor descriptor that has <Defect>, so that the schema check can fail' -ForEach @(
        @{ Defect = 'a class that the schema does not list'; Find = '"class": "metrics-collector"'; Replace = '"class": "nonsense"' }
        @{ Defect = 'a role scope that the schema does not list'; Find = '"scope": "subscription"'; Replace = '"scope": "nowhere"' }
        @{ Defect = 'a CELL default that is required and advisory'; Find = '"required": false'; Replace = '"required": true' }
        @{ Defect = 'a member that the schema does not define'; Find = '"retires": []'; Replace = '"retires": [], "extra": 1' }
        @{ Defect = 'a group that is not two digits and a letter'; Find = '"group": "recovery-score"'; Replace = '"group": "14"' }
        @{ Defect = 'an option schema that is not of the type object'; Find = '"type": "object"'; Replace = '"type": "array"' }
        @{ Defect = 'a tier that the schema does not list'; Find = '"tier": "P3"'; Replace = '"tier": "P9"' }
        @{ Defect = 'a verdict source that the schema does not list'; Find = '"verdictSource": "cloud-side"'; Replace = '"verdictSource": "somewhere"' }
    ) {
        $text = Get-SignalDescriptorText -Id 'advisor-signal'
        $text.Contains($Find) | Should -BeTrue -Because 'the text to replace must be there, or the defect is not planted'
        Test-Json -Json $text.Replace($Find, $Replace) -Schema $script:SchemaText -ErrorAction SilentlyContinue | Should -BeFalse
    }

    It '<Id> sits in the folder of its stage under its own name, and its script is a file of the module folder' -ForEach $script:Case {
        $path = Get-SignalDescriptorPath -Id $Id
        (Split-Path -Leaf (Split-Path -Parent $path)) | Should -BeExactly 'score'
        $descriptor = Read-SignalDescriptor -Id $Id
        $descriptor.id | Should -BeExactly $Id
        $descriptor.stage | Should -BeExactly 'score'
        $descriptor.implementation.script | Should -BeExactly "$Id.ps1"
        Test-Path -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score' $descriptor.implementation.script) -PathType Leaf | Should -BeTrue
    }

    It 'keeps the three ids equal to corroborationModules of definition.json, which ScoreV2 reads to name a result as corroboration' {
        $definition = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'tests' 'scoring' 'fixtures' 'score' 'definition.json'))) -Depth 20
        $ids = @(@('wara-benchmark', 'advisor-signal', 'secure-score-signal') | Sort-Object)
        @($definition.corroborationModules | Sort-Object) | Should -Be $ids
        foreach ($id in $ids) { (Read-SignalDescriptor -Id $id).id | Should -BeExactly $id }
    }
}

Describe 'the descriptors of the optional signals: what the descriptor contract fixes' {

    It '<Id> carries the members that the descriptor contract fixes' -ForEach $script:Case {
        $descriptor = Read-SignalDescriptor -Id $Id
        $descriptor.tier | Should -BeExactly 'P3'
        $descriptor.group | Should -BeExactly 'recovery-score'
        $descriptor.status | Should -BeExactly 'in-development'
        $descriptor.stage | Should -BeExactly 'score'
        $descriptor.class | Should -BeExactly 'metrics-collector'
        $descriptor.maturity | Should -BeExactly 'ga'
        $descriptor.native | Should -BeTrue
        @($descriptor.appliesTo) | Should -Be @('environment')
        $descriptor.verdictSource | Should -BeExactly $VerdictSource
        $descriptor.weight | Should -Be 0
        @($descriptor.prerequisites) | Should -HaveCount 1
        $descriptor.prerequisites[0].id | Should -BeExactly 'customer-config'
        $descriptor.prerequisites[0].kind | Should -BeExactly 'customer-config'
        $descriptor.billing.model | Should -BeExactly 'none'
        @($descriptor.egress) | Should -HaveCount 0
        @($descriptor.docs) | Should -Be @('S05')
        @($descriptor.retires) | Should -HaveCount 0
    }

    It '<Id> is off by default, advisory and never required in each of the five CELL types' -ForEach $script:Case {
        $byCellType = (Read-SignalDescriptor -Id $Id).defaults.byCellType
        (@($byCellType.PSObject.Properties.Name) | Sort-Object) | Should -Be ($script:CellTypeName | Sort-Object)
        foreach ($cellType in $script:CellTypeName) {
            $byCellType.$cellType.enabled | Should -BeOfType [bool] -Because $cellType
            $byCellType.$cellType.enabled | Should -BeFalse -Because $cellType
            $byCellType.$cellType.required | Should -BeOfType [bool] -Because $cellType
            $byCellType.$cellType.required | Should -BeFalse -Because $cellType
            $byCellType.$cellType.mode | Should -BeExactly 'advisory' -Because $cellType
        }
    }

    It '<Id> has the option default 15 and a closed option schema with its options and their ranges' -ForEach $script:Case {
        $options = (Read-SignalDescriptor -Id $Id).options
        (@($options.defaults.PSObject.Properties.Name) | Sort-Object) | Should -Be @('timeoutMinutes')
        $options.defaults.timeoutMinutes | Should -Be 15
        $options.schema.type | Should -BeExactly 'object'
        $options.schema.additionalProperties | Should -BeOfType [bool]
        $options.schema.additionalProperties | Should -BeFalse
        (@($options.schema.properties.PSObject.Properties.Name) | Sort-Object) | Should -Be ($Property | Sort-Object)
        $options.schema.properties.timeoutMinutes.type | Should -BeExactly 'integer'
        $options.schema.properties.timeoutMinutes.minimum | Should -Be 1
        $options.schema.properties.timeoutMinutes.maximum | Should -Be 240
        @($options.schema.PSObject.Properties.Name) | Should -Not -Contain 'required' -Because 'a path that the schema required would fail the defaults of a module that is off'
    }

    It 'gives wara-benchmark the option resultPath as a text of at most 512 characters and no default' {
        $options = (Read-SignalDescriptor -Id 'wara-benchmark').options
        $options.schema.properties.resultPath.type | Should -BeExactly 'string'
        $options.schema.properties.resultPath.maxLength | Should -Be 512
        @($options.defaults.PSObject.Properties.Name) | Should -Not -Contain 'resultPath'
    }

    It '<Id> asks for the built-in Reader role at the scope of the subscription, which is not verified until the first enabled run, and says so' -ForEach $script:AzureCase {
        $role = @((Read-SignalDescriptor -Id $Id).identityRoles)
        $role | Should -HaveCount 1
        $role[0].kind | Should -BeExactly 'builtin'
        $role[0].name | Should -BeExactly 'Reader'
        $role[0].scope | Should -BeExactly 'subscription'
        @($role[0].PSObject.Properties.Name) | Should -Not -Contain 'actions'
        $role[0].reason | Should -BeLikeExactly '*GET only*'
        $role[0].reason | Should -BeLikeExactly '*not verified until the first enabled run*'
    }

    It 'asks for no role at all for wara-benchmark, which reads a file and calls no API' {
        @((Read-SignalDescriptor -Id 'wara-benchmark').identityRoles) | Should -HaveCount 0
    }

    It '<Id> lists as its reasons exactly the ones that the descriptor names, and no canonical reason' -ForEach $script:Case {
        $listed = @((Read-SignalDescriptor -Id $Id).reasons)
        ($listed | Sort-Object) | Should -Be ($Reason | Sort-Object)
        foreach ($word in $listed) { (@($script:Registry.unavailableReasons) -ccontains $word) | Should -BeFalse -Because "$word is added by this group and not canonical" }
    }

    It 'lists item-limit for the two Azure modules only and not-assessed for the benchmark module only' {
        @((Read-SignalDescriptor -Id 'wara-benchmark').reasons) | Should -Not -Contain 'item-limit'
        @((Read-SignalDescriptor -Id 'advisor-signal').reasons) | Should -Not -Contain 'not-assessed'
        @((Read-SignalDescriptor -Id 'secure-score-signal').reasons) | Should -Not -Contain 'not-assessed'
    }
}

Describe 'the descriptors of the optional signals: what the module reads from the same words' {

    It '<Id> and the module agree on the stage, the class, the maturity, the option range and default, the path bound and the role name' -ForEach $script:Case {
        $descriptor = Read-SignalDescriptor -Id $Id
        $constant = & $script:SignalModule {
            [pscustomobject]@{
                Stage        = $script:ResultStage
                Class        = $script:ResultClass
                Maturity     = $script:ResultMaturity
                Default      = $script:DefaultTimeoutMinutes
                TimeoutRange = @($script:TimeoutMinutesRange)
                PathLength   = $script:MaxResultPathLength
                RoleName     = $script:RoleName
                RoleScope    = $script:RoleScopeWord
                Ids          = @($script:WaraModuleId, $script:AdvisorModuleId, $script:SecureScoreModuleId)
            }
        }
        $constant.Stage | Should -BeExactly $descriptor.stage
        $constant.Class | Should -BeExactly $descriptor.class
        $constant.Maturity | Should -BeExactly $descriptor.maturity
        $constant.Default | Should -Be $descriptor.options.defaults.timeoutMinutes
        $constant.TimeoutRange | Should -Be @($descriptor.options.schema.properties.timeoutMinutes.minimum, $descriptor.options.schema.properties.timeoutMinutes.maximum)
        $constant.Ids | Should -Contain $Id
        if ($Azure) {
            $constant.RoleName | Should -BeExactly $descriptor.identityRoles[0].name
            $constant.RoleScope | Should -BeExactly $descriptor.identityRoles[0].scope
        }
        else { $constant.PathLength | Should -Be $descriptor.options.schema.properties.resultPath.maxLength }
    }

    It '<Id> lists every reason that its module can give: it adds it, the registry lists it, or it is the id of its prerequisite' -ForEach $script:Case {
        $descriptor = Read-SignalDescriptor -Id $Id
        $given = & $script:SignalModule {
            param($Azure)
            $all = @($script:ReasonCustomerConfig, $script:ReasonEngineError, $script:ReasonInputFormat)
            if ($Azure) { $all += @($script:ReasonRole, $script:ReasonTimeout, $script:ReasonItemLimit) }
            else { $all += @($script:ReasonNotAssessed) }
            $all
        } $Azure
        $given.Count | Should -BeGreaterThan 3
        foreach ($word in $given) {
            $known = (@($descriptor.reasons) -ccontains $word) -or (@($script:Registry.unavailableReasons) -ccontains $word) -or (@($descriptor.prerequisites | ForEach-Object { $_.id }) -ccontains $word)
            $known | Should -BeTrue -Because "the reason $word is one that $Id gives"
        }
    }

    It '<Name> judges <Option> = <Shown> as the option schema of <Id> does' -ForEach $script:EdgeCase {
        $descriptor = Read-SignalDescriptor -Id $Id
        $schemaText = ConvertTo-Json -InputObject $descriptor.options.schema -Depth 20 -Compress
        $optionText = ConvertTo-Json -InputObject ([ordered]@{ $Option = $Value }) -Compress
        $bySchema = Test-Json -Json $optionText -Schema $schemaText -ErrorAction SilentlyContinue
        $context = [pscustomobject]@{}
        $options = @{ $Option = $Value }
        if ($Id -ceq 'wara-benchmark' -and $Option -cne 'resultPath') { $options['resultPath'] = 'benchmark.json' }
        $row = & $Name -Context $context -Options $options -Preflight
        $bySchema | Should -Be $Valid -Because 'the schema'
        $row.ok | Should -Be $Valid -Because 'the module'
    }

    It 'judges the length of resultPath, <Shown>, as the option schema of the benchmark module does' -ForEach $script:PathCase {
        $descriptor = Read-SignalDescriptor -Id 'wara-benchmark'
        $schemaText = ConvertTo-Json -InputObject $descriptor.options.schema -Depth 20 -Compress
        $bySchema = Test-Json -Json (ConvertTo-Json -InputObject ([ordered]@{ resultPath = $Value }) -Compress) -Schema $schemaText -ErrorAction SilentlyContinue
        $row = Invoke-WaraBenchmark -Context ([pscustomobject]@{}) -Options @{ resultPath = $Value } -Preflight
        $bySchema | Should -Be $Valid -Because 'the schema'
        $row.ok | Should -Be $Valid -Because 'the module'
    }

    It 'lets the schema accept a benchmark module with no path, as the profile validates the defaults of a module that is off, and lets the module say customer-config' {
        $descriptor = Read-SignalDescriptor -Id 'wara-benchmark'
        $schemaText = ConvertTo-Json -InputObject $descriptor.options.schema -Depth 20 -Compress
        Test-Json -Json (ConvertTo-Json -InputObject $descriptor.options.defaults -Compress) -Schema $schemaText -ErrorAction SilentlyContinue | Should -BeTrue
        $row = Invoke-WaraBenchmark -Context ([pscustomobject]@{}) -Options @{} -Preflight
        $row.ok | Should -BeFalse
        $row.kind | Should -BeExactly 'customer-config'
    }
}

Describe 'the descriptors of the optional signals: the catalog reader' {

    It 'are read by Get-StageModuleCatalog from the real catalog in ordinal order, with every member as the file holds it' {
        $found = @(Get-StageModuleCatalog -CatalogRoot $script:CatalogRoot -Stage score)
        $id = @($found | ForEach-Object { $_.id })
        foreach ($name in 'advisor-signal', 'secure-score-signal', 'wara-benchmark') { $id | Should -Contain $name }
        [array]::IndexOf($id, 'advisor-signal') | Should -BeLessThan ([array]::IndexOf($id, 'secure-score-signal'))
        [array]::IndexOf($id, 'secure-score-signal') | Should -BeLessThan ([array]::IndexOf($id, 'wara-benchmark'))
        foreach ($name in @('advisor-signal', 'secure-score-signal', 'wara-benchmark')) {
            $descriptor = @($found | Where-Object { $_.id -ceq $name })[0]
            ($descriptor.PSObject.Properties.Name -join '|') | Should -BeExactly ((Read-SignalDescriptor -Id $name).PSObject.Properties.Name -join '|')
        }
    }

    It '<Id> holds its stage, id, class, maturity and group, and is in the catalog once' -ForEach $script:Case {
        $descriptor = Read-SignalDescriptor -Id $Id
        (@($descriptor.stage, $descriptor.id, $descriptor.class, $descriptor.maturity, $descriptor.group) -join '|') | Should -BeExactly "score|$Id|metrics-collector|ga|recovery-score"
        @(Get-ChildItem -LiteralPath (Join-Path $script:CatalogRoot 'stage-modules') -Recurse -Filter "$Id.json" -File) | Should -HaveCount 1
    }

}

Describe 'the reasons that the descriptors add, against the registry of canonical reasons' {

    BeforeAll {
        function Get-SignalResultForReason {
            [CmdletBinding()]
            [OutputType([pscustomobject])]
            param([Parameter(Mandatory)][string]$State, [Parameter(Mandatory)][string]$Reason)

            $argument = @{ Stage = 'score'; ModuleId = 'advisor-signal'; CoverageState = $State; Reason = $Reason }
            if ($State -ceq 'partial') { $argument['Scope'] = @{ unit = 'recommendation'; total = 2; inspected = 1; skipped = 1; timedOut = 0; failed = 0 } }
            New-StageModuleResult @argument
        }
    }

    It 'finds none of input-format, item-limit and not-assessed in the registry, so that the descriptors have to list them' {
        foreach ($word in 'input-format', 'item-limit', 'not-assessed') { (@($script:Registry.unavailableReasons) -ccontains $word) | Should -BeFalse -Because $word }
        foreach ($word in 'customer-config', 'role', 'timeout', 'engine-error') { (@($script:Registry.unavailableReasons) -ccontains $word) | Should -BeTrue -Because $word }
    }

    It 'gives exactly one registry warning for the reason <Reason> of an unavailable result, and none for a canonical one' -ForEach @(
        @{ Reason = 'input-format'; Warnings = 1 }
        @{ Reason = 'customer-config'; Warnings = 0 }
        @{ Reason = 'role'; Warnings = 0 }
        @{ Reason = 'timeout'; Warnings = 0 }
        @{ Reason = 'engine-error'; Warnings = 0 }
    ) {
        $check = Test-StageModuleResult -Result (Get-SignalResultForReason -State 'unavailable' -Reason $Reason)
        $check.Valid | Should -BeTrue
        @($check.Warnings) | Should -HaveCount $Warnings
    }

    It 'gives no registry warning for the reason <Reason> of a partial result, which is not an unavailable reason' -ForEach @(
        @{ Reason = 'item-limit' }
        @{ Reason = 'input-format' }
        @{ Reason = 'not-assessed' }
        @{ Reason = 'timeout' }
    ) {
        $check = Test-StageModuleResult -Result (Get-SignalResultForReason -State 'partial' -Reason $Reason)
        $check.Valid | Should -BeTrue
        @($check.Warnings) | Should -HaveCount 0
    }
}

Describe 'the files of the optional signals are ASCII text (the analyzer rule of the source files)' {

    It 'keeps the module, the three scripts and the three descriptors to ASCII text' {
        $path = @((Get-SignalLibPath -Name 'ScoreSignals'))
        foreach ($id in 'wara-benchmark', 'advisor-signal', 'secure-score-signal') {
            $path += Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score' "$id.ps1"
            $path += Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'score' "$id.json"
        }
        $path | Should -HaveCount 7
        foreach ($file in $path) {
            $above = 0
            foreach ($byte in [System.IO.File]::ReadAllBytes($file)) { if ($byte -gt 127) { $above++ } }
            $above | Should -Be 0 -Because $file
        }
    }
}
