#Requires -Version 7.4
#Requires -Modules Pester

# What the chain of the stage deploy shares across the nine modules. The real drift engine must read the plan that the real twin builder writes (the reader of the
# plan is the one place where the two meet), every committed plan that a reader is tested with must be valid under the schema that the plan has (twin-plan.schema.json), and the stage chain names all nine modules.
# What the nine entrypoints return through Invoke-StageModules, the real engine against an identical twin and the dry run of the teardown script are pinned by the tests of the modules and by
# TwinStackTeardown.Tests.ps1: this file repeats none of them.
#
# History: the builder writes its lists under the member network (network.vnets, network.securityGroups,
# network.routeTables, network.privateDnsZones), which is where the schema of the plan requires them, and Read-DriftPlan, which Invoke-DriftEngine calls on that very file, looked for the same four lists at the TOP level,
# where the schema forbids them, so it refused every plan that the builder writes with DriftPlanInvalid and a real chain could only get unavailable(plan-invalid) from the engine. Each side had been tested against
# fixtures that the other side never saw: the engine against a hand-made plan that was not valid under the schema, the builder against its own plans. The reader now reads the four lists from network and only there, and
# the rules below test the reader against every committed plan and every committed plan against the SCHEMA. No test here reaches Azure or the network.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot 'CoherenceTestSupport.ps1')
    $script:ModuleCase = foreach ($moduleId in $script:CoherenceModuleId) { @{ Module = $moduleId } }
    $script:ListCase = foreach ($list in @('vnets', 'securityGroups', 'routeTables', 'privateDnsZones')) { @{ List = $list } }
    $script:NetworkShapeCase = @(
        @{ Shape = 'a list'; Json = '[]' }
        @{ Shape = 'a text'; Json = '"network"' }
        @{ Shape = 'a number'; Json = '5' }
        @{ Shape = 'null'; Json = 'null' }
    )
    $fixtures = Join-Path $script:CoherenceRoot 'tests' 'twin-fidelity' 'fixtures'
    # Every plan that a reader of the plan is tested with: the plans of the twin builder (the observed twin is a document of what a twin looks like, not a plan) and the plan that the engine was built and tested against.
    $planFile = @(Get-ChildItem -LiteralPath (Join-Path $fixtures 'plan') -Recurse -File -Filter '*.json' | Where-Object { $_.Directory.Name -cne 'observed' } | Sort-Object -Property FullName) + @(Get-Item -LiteralPath (Join-Path $fixtures 'drift' 'plan' 'twin-builder.plan.json'))
    $script:PlanCase = foreach ($file in $planFile) { @{ Name = $file.FullName.Substring($script:CoherenceRoot.Length + 1).Replace('\', '/'); Path = $file.FullName; Negative = ($file.Directory.Name -ceq 'invalid') } }
    $script:ValidPlanCase = @($script:PlanCase | Where-Object { -not $_.Negative })
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'CoherenceTestSupport.ps1')
    . (Join-Path $PSScriptRoot 'CoherenceTreeSupport.ps1')
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $script:CoherenceRoot 'tests' 'twin-fidelity' '_common.ps1')
    Import-Module (Join-Path $script:CoherenceRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'DriftEngine.psm1')
    # The problems of a rule as one text, so that a failure shows what was found and a test never pipes an empty list into Should.
    function Join-Problem { param([AllowNull()][AllowEmptyCollection()][object[]]$Problem) (@($Problem) -join ',') }
    $script:PlanSchemaPath = Get-CoherencePath -Part @('src', 'scripts', 'dr-pipeline', 'schema', 'twin-plan.schema.json')
    $script:BuilderPlanPath = Join-Path $script:CoherenceRoot 'tests' 'twin-fidelity' 'fixtures' 'plan' 'linux-only.json'
    $script:EnginePlanPath = Join-Path $script:CoherenceRoot 'tests' 'twin-fidelity' 'fixtures' 'drift' 'plan' 'twin-builder.plan.json'
    $script:StageText = [System.IO.File]::ReadAllText((Get-CoherencePath -Part @('src', 'scripts', 'dr-pipeline', 'lib', 'TwinStage.psm1')))
    # What a plan reader answers for a file: the closed id of its error, or read.
    function Get-DriftPlanOutcome {
        param([Parameter(Mandatory)][string]$Path)
        try { $null = Read-DriftPlan -Path $Path; 'read' } catch { [string]$_.FullyQualifiedErrorId }
    }
    function Get-PlanDocument {
        param([Parameter(Mandatory)][string]$Path)
        ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($Path)) -Depth 30
    }
    # One change to the text of a plan, made on its JSON tree so that no date or number is converted on the way: -Remove takes the member at the path out, -Json sets it to that JSON text.
    function Edit-PlanText {
        param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][string[]]$Path, [string]$Json, [switch]$Remove)
        $root = [System.Text.Json.Nodes.JsonNode]::Parse($Text)
        $parent = $root.AsObject()
        for ($index = 0; $index -lt $Path.Count - 1; $index++) { $parent = $parent[$Path[$index]].AsObject() }
        $last = $Path[$Path.Count - 1]
        if ($Remove) { $null = $parent.Remove($last) }
        else { $parent[$last] = [System.Text.Json.Nodes.JsonNode]::Parse($Json) }
        $root.ToJsonString()
    }
    # The same plan with its four lists moved from the member network to the top level, which is where the reader looked for them before: no network member is left.
    function Get-TopLevelPlanText {
        param([Parameter(Mandatory)][string]$Path)
        $root = [System.Text.Json.Nodes.JsonNode]::Parse([System.IO.File]::ReadAllText($Path))
        $network = $root.AsObject()['network'].AsObject()
        foreach ($list in @('vnets', 'securityGroups', 'routeTables', 'privateDnsZones')) {
            $node = $network[$list]
            $null = $network.Remove($list)
            $root.AsObject()[$list] = $node
        }
        $null = $root.AsObject().Remove('network')
        $root.ToJsonString()
    }
    # Whether a text satisfies twin-plan.schema.json. Test-Json has a five second regular-expression limit and answers false for a process that is starved, so a false is asked again (the way TwinBuilder.psm1 asks).
    function Test-PlanSchema {
        param([Parameter(Mandatory)][string]$Text)
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try { $valid = Test-Json -Json $Text -SchemaFile $script:PlanSchemaPath -ErrorAction SilentlyContinue }
            catch [System.Management.Automation.RuntimeException] { $valid = $false }
            if ($valid -eq $true) { return $true }
        }
        $false
    }
    # The ids that the stage module holds as string literals, read from its syntax tree (case sensitive, so that the name of a command is not an id).
    function Get-ChainLiteral {
        param([Parameter(Mandatory)][string]$Text)
        $tree = ConvertTo-CoherenceTree -Text $Text
        [string[]]@(Find-CoherenceString -Tree $tree -Pattern '(?-i)\A[a-z]+(-[a-z]+)+\z' | ForEach-Object { $_.Text } | Select-Object -Unique)
    }
}

AfterAll {
    Remove-TwinFidelityModuleSince -Before $script:ModulesBefore -RepoRoot $script:CoherenceRoot
}

Describe 'the real drift engine and the plan that the real twin builder writes' -ForEach @(@{ AllPlan = $script:PlanCase }) {
    It 'the committed plans that a reader is tested with are 17 or more files: the plans of the twin builder, five of them invalid by design, and the plan of the engine' {
        $AllPlan.Count | Should -BeGreaterOrEqual 17
        @($AllPlan | Where-Object { $_.Negative }).Count | Should -BeGreaterOrEqual 5
        @($AllPlan | Where-Object { $_.Name -ceq 'tests/twin-fidelity/fixtures/drift/plan/twin-builder.plan.json' }).Count | Should -Be 1
    }
    It 'Read-DriftPlan reads <Name>, and the engine waits for exactly what the plan builds' -ForEach $script:PlanCase {
        Get-DriftPlanOutcome -Path $Path | Should -BeExactly 'read'
        $plan = Read-DriftPlan -Path $Path
        $document = Get-PlanDocument -Path $Path
        $plan.GroupName | Should -BeExactly $document.group.name
        $type = [ordered]@{ vnets = 'microsoft.network/virtualnetworks'; securityGroups = 'microsoft.network/networksecuritygroups'; routeTables = 'microsoft.network/routetables'; privateDnsZones = 'microsoft.network/privatednszones' }
        $built = 0
        foreach ($list in $type.Keys) {
            $names = @($document.network.$list | ForEach-Object { $_.name })
            $built += $names.Count
            Join-Problem @($plan.ExpectedName | Where-Object { $_.Type -ceq $type[$list] } | ForEach-Object { $_.Name }) | Should -BeExactly ($names -join ',') -Because $list
        }
        $added = @($document.added | Where-Object { @('identity', 'virtualMachine', 'networkInterface', 'disk') -ccontains $_.kind }).Count
        @($plan.ExpectedName).Count | Should -Be ($built + $added)
    }
    It 'refuses <Name> when its four lists stand only at the top level and it has no network member: DriftPlanInvalid' -ForEach $script:PlanCase {
        $flat = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.json')
        [System.IO.File]::WriteAllText($flat, (Get-TopLevelPlanText -Path $Path))
        Get-DriftPlanOutcome -Path $flat | Should -BeExactly 'DriftPlanInvalid'
    }
    It 'reads the list <List> from the member network and from nothing else: the same list at the top level is ignored' -ForEach $script:ListCase {
        $text = [System.IO.File]::ReadAllText($script:BuilderPlanPath)
        $text = Edit-PlanText -Text $text -Path @($List) -Json '[{"name":"top-level-item"}]'
        $path = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.json')
        [System.IO.File]::WriteAllText($path, $text)
        Get-DriftPlanOutcome -Path $path | Should -BeExactly 'read'
        @((Read-DriftPlan -Path $path).ExpectedName | Where-Object { $_.Name -ceq 'top-level-item' }).Count | Should -Be 0
        @((Read-DriftPlan -Path $script:BuilderPlanPath).ExpectedName).Count | Should -Be @((Read-DriftPlan -Path $path).ExpectedName).Count
    }
    It 'refuses a plan whose network member holds no <List>: DriftPlanInvalid' -ForEach $script:ListCase {
        $text = Edit-PlanText -Text ([System.IO.File]::ReadAllText($script:BuilderPlanPath)) -Path @('network', $List) -Remove
        $path = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.json')
        [System.IO.File]::WriteAllText($path, $text)
        Get-DriftPlanOutcome -Path $path | Should -BeExactly 'DriftPlanInvalid'
    }
    It 'refuses a plan whose network member is <Shape>: DriftPlanInvalid, and the message names the member' -ForEach $script:NetworkShapeCase {
        $text = Edit-PlanText -Text ([System.IO.File]::ReadAllText($script:BuilderPlanPath)) -Path @('network') -Json $Json
        $path = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.json')
        [System.IO.File]::WriteAllText($path, $text)
        Get-DriftPlanOutcome -Path $path | Should -BeExactly 'DriftPlanInvalid'
        $failure = try { $null = Read-DriftPlan -Path $path; $null } catch { $_ }
        $failure.Exception.Message | Should -Match 'member network'
    }
    It 'names the member that is missing, network, and holds no value of the plan in its message' {
        $path = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.json')
        [System.IO.File]::WriteAllText($path, (Edit-PlanText -Text ([System.IO.File]::ReadAllText($script:BuilderPlanPath)) -Path @('network') -Remove))
        $failure = try { $null = Read-DriftPlan -Path $path; $null } catch { $_ }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'DriftPlanInvalid'
        $failure.Exception.Message | Should -Match 'member network'
        $failure.Exception.Message | Should -Not -Match ([regex]::Escape((Get-PlanDocument -Path $script:BuilderPlanPath).group.name))
    }
    It 'refuses a plan that is not there, a text that is not JSON and a plan without a group, each with its own error' {
        $missing = Join-Path $TestDrive 'absent.json'
        Get-DriftPlanOutcome -Path $missing | Should -BeExactly 'DriftPlanMissing'
        $notJson = Join-Path $TestDrive 'not-json.json'
        [System.IO.File]::WriteAllText($notJson, '{ this is not json')
        Get-DriftPlanOutcome -Path $notJson | Should -BeExactly 'DriftPlanInvalid'
        $noGroup = Join-Path $TestDrive 'no-group.json'
        [System.IO.File]::WriteAllText($noGroup, (Edit-PlanText -Text ([System.IO.File]::ReadAllText($script:BuilderPlanPath)) -Path @('group') -Remove))
        Get-DriftPlanOutcome -Path $noGroup | Should -BeExactly 'DriftPlanInvalid'
    }
}

Describe 'every committed plan that a reader is tested with is valid under the schema of the plan (a reader and a writer are tested against the schema, never against each other''s fixtures)' {
    It '<Name> is valid under twin-plan.schema.json' -ForEach $script:ValidPlanCase {
        Test-PlanSchema -Text ([System.IO.File]::ReadAllText($Path)) | Should -BeTrue
    }
    It 'finds a plan invalid when its four lists stand at the top level, the shape that the reader used to expect' {
        Test-PlanSchema -Text ([System.IO.File]::ReadAllText($script:BuilderPlanPath)) | Should -BeTrue
        Test-PlanSchema -Text (Get-TopLevelPlanText -Path $script:BuilderPlanPath) | Should -BeFalse
    }
    It 'finds a plan invalid when it has a member that the schema does not have, and when it lacks a member that the schema requires' {
        Test-PlanSchema -Text (Edit-PlanText -Text ([System.IO.File]::ReadAllText($script:BuilderPlanPath)) -Path @('summary') -Json '"a sentence"') | Should -BeFalse
        Test-PlanSchema -Text (Edit-PlanText -Text ([System.IO.File]::ReadAllText($script:BuilderPlanPath)) -Path @('identity') -Remove) | Should -BeFalse
    }
}

Describe 'the chain names all nine modules' {
    It 'TwinStage.psm1 holds the id of <Module> as a string literal, so that no descriptor of the group is a module that the stage never runs' -ForEach $script:ModuleCase {
        (@(Get-ChainLiteral -Text $script:StageText) -ccontains $Module) | Should -BeTrue
    }
    It 'finds the ids of a planted stage text, and none of the words of its comments or the name of a command' {
        $found = @(Get-ChainLiteral -Text "# twin-stack in a comment`nfunction F { Invoke-TwinStageLink -Run `$r -Id 'drift-engine'; 'plain'; `"twin-builder`" }")
        Join-Problem $found | Should -BeExactly 'drift-engine,twin-builder'
    }
}
