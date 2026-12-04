#Requires -Version 7.4
#Requires -Modules Pester

# The generic restore-provider suite v2, part 2: the support of the suite. What it guards: how a fixture directory is read when it asks for what a POST provider needs (the model,
# the lists of bodies and the conditions of the canned reads, the clock, the options of the context, expected.sourceVault, expected.creation, expected.untaggable, expected.idempotence, service.creatingMethod, a provenance member and an object-rooted
# responses file), what is a problem of a fixture (a member that is unknown or of the wrong type, a model that has POSTs and does not list its read-only POSTs, a timestamp in the year 2099, a state that
# the service stamps that is no state name, an optional creation, an exemption from the run tags or a left-behind idempotence with no reason), how the context and the fake of a scenario are built from it (the stamp and the cascade of a removal included), which calls
# are writes, what each new check of the suite reads from the log (the cover of a ref by the ref of the resource above it, the restore trigger that must be sent), the folders of artifacts, and Expand-SuiteFixture. A fixture that
# asks for nothing is read as it always was. Nothing is written outside $TestDrive, the temporary folder of the suite (removed by the tests that make it) and az is never reached.

BeforeDiscovery {
    # A null for the data of a discovery-time -ForEach: a literal $null there would be read as a run-phase variable, because this file assigns $null = in run-phase blocks.
    $script:Nothing = $null
}

Describe 'the support of the suite v2' {

    BeforeAll {
        $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
        $script:SuiteDir = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'provider-suite'
        $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
        $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'restore' 'provider-suite'
        . (Join-Path $script:SuiteDir 'FakeArm.ps1')
        . (Join-Path $script:SuiteDir 'SuiteSupport.ps1')
        # CI runs every file of tests/unit in one Pester process: what this file changes in the process is given back in AfterAll.
        $script:ExitCodeBefore = Get-FakeArmExitCode
        $script:LibStateBefore = Get-FakeArmLibState
        $script:AzFunctionBefore = Get-Command -Name az -CommandType Function -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Definition
        function global:az { throw 'az was called by a test that must never call it' }
        $script:Sub = '/subscriptions/00000000-0000-0000-0000-000000000003'
        $script:Group = "$script:Sub/resourceGroups/rg-twin"

        function New-FixtureDir {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([string]$Scenario = '{ "provider": { "kind": "native" } }', [string]$Faults = '{}', [hashtable]$Response = @{ 'a.json' = '[]' })
            $dir = Join-Path $TestDrive ('fx-{0}' -f [guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path (Join-Path $dir 'responses') -Force
            [System.IO.File]::WriteAllText((Join-Path $dir 'scenario.json'), $Scenario)
            [System.IO.File]::WriteAllText((Join-Path $dir 'faults.json'), $Faults)
            foreach ($name in $Response.Keys) { [System.IO.File]::WriteAllText((Join-Path $dir 'responses' $name), $Response[$name]) }
            $dir
        }
        function New-BodyFile {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][string]$Text)
            $path = Join-Path $TestDrive ('body-{0}.json' -f [guid]::NewGuid().ToString('N'))
            [System.IO.File]::WriteAllText($path, $Text)
            $path
        }
        function Get-Problem {
            param([string]$Scenario = '{ "provider": { "kind": "native" } }', [string]$Faults = '{}', [hashtable]$Response = @{ 'a.json' = '[]' })
            @((Import-SuiteFixture -FixtureDir (New-FixtureDir -Scenario $Scenario -Faults $Faults -Response $Response)).Problems)
        }
        function Get-Model {
            param([Parameter(Mandatory)][string]$Model)
            Read-SuiteModel -ScenarioText ('{ "provider": { "kind": "native" }, "model": ' + $Model + ' }')
        }
        function New-LoggedArm {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param()
            New-FakeArm
        }
        function Add-LoggedCall {
            param([Parameter(Mandatory)][pscustomobject]$Arm, [Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Path, [string]$Phase = 'run', [string[]]$Via = @(), [object[]]$Ref = @(), [string]$Action = '')
            $index = $Arm.Log.Count
            $Arm.Log.Add([pscustomobject]@{ Method = $Method; Path = $Path; ApiVersion = ''; Url = "${Path}?api-version=2026-01-01"; Body = $null; Index = $index; Via = $Via; Phase = $Phase; Refs = $Ref })
            if ($Method -ceq 'POST') { $Arm.PostLog.Add([pscustomobject]@{ Index = $index; Url = "${Path}?api-version=2026-01-01"; Action = $Action; Phase = $Phase; Via = $Via }) }
            $index
        }
    }

    AfterAll {
        Remove-Item -LiteralPath Function:\az -ErrorAction SilentlyContinue
        if ($null -ne $script:AzFunctionBefore) { . ([scriptblock]::Create("function global:az {`n$($script:AzFunctionBefore)`n}")) }
        [System.AppContext]::SetData('ForgeProviderSuiteClock', $null)
        Restore-FakeArmExitCode -State $script:ExitCodeBefore
        Remove-FakeArmOwnModule -State $script:LibStateBefore
    }

    Context 'a fixture that asks for nothing new' {

        It 'is read without a model, a clock or a problem, and the four fixtures of the suite are read as they always were: <Name>' -ForEach @(
            @{ Name = 'native' }
            @{ Name = 'oss' }
            @{ Name = 'partner' }
            @{ Name = 'service-named' }
        ) {
            $fixture = Import-SuiteFixture -FixtureDir (Join-Path $script:FixtureRoot $Name)
            @($fixture.Problems) | Should -BeNullOrEmpty
            $fixture.Model | Should -BeNullOrEmpty
            $fixture.RecoveryPoint | Should -BeNullOrEmpty
            @($fixture.Responses | Where-Object { $null -ne $_.Bodies -or $null -ne $_.When }).Count | Should -Be 0
            (Get-SuiteVaultMode -Fixture $fixture) | Should -BeExactly 'named'
            (Get-SuiteCreatingMethod -Fixture $fixture) | Should -BeExactly 'PUT'
            @(Get-SuiteScenarioOptionProblem -Scenario $fixture.Scenario -RepoRoot $script:RepoRoot) | Should -BeNullOrEmpty
            (Get-SuiteClockSpec -Scenario $fixture.Scenario -RepoRoot $script:RepoRoot).Spec | Should -BeNullOrEmpty
        }

        It 'builds the context of a scenario as before: no artifacts folder, no deadline, no twin network' {
            $fixture = Import-SuiteFixture -FixtureDir (Join-Path $script:FixtureRoot 'native')
            $context = New-SuiteContext -Fixture $fixture
            $context.ArtifactsDir | Should -BeExactly ''
            $context.DeadlineUtc | Should -BeNullOrEmpty
            $context.Twin.VnetId | Should -BeNullOrEmpty
        }

        It 'builds the fake of a scenario with the defaults of the suite v2: no state, no action, no list of read-only POSTs, no listing of types and no stamp' {
            $fixture = Import-SuiteFixture -FixtureDir (Join-Path $script:FixtureRoot 'service-named')
            $context = New-SuiteContext -Fixture $fixture
            $arm = New-SuiteArm -Fixture $fixture -Context $context -ProviderScript 'x.ps1' -Scenario $fixture.Scenario.scenarios[0]
            $arm.State.Count | Should -Be 0
            $arm.Posts.Count | Should -Be 0
            $arm.ReadOnlyPost | Should -BeNullOrEmpty
            $arm.ListTypes | Should -BeFalse
            $arm.StampTimeCreated | Should -BeFalse
            $arm.PutStamp | Should -BeNullOrEmpty
            $arm.CascadeDelete | Should -BeFalse
            $arm.Effects.Count | Should -Be 1 -Because 'a service-named restore whose creating call is a PUT still has its effect of a PUT'
            @($arm.Resources.Values | Where-Object { $_.Properties.Contains('timeCreated') }).Count | Should -Be 0 -Because 'without a model the bystanders carry no timeCreated'
        }
    }

    Context 'the files of a fixture' {

        It 'ignores a provenance member of faults.json and does not read it as a fault' {
            $fixture = Import-SuiteFixture -FixtureDir (New-FixtureDir -Faults '{ "provenance": { "kind": "documented" }, "f1": { "method": "GET", "pattern": "/x", "status": 500 } }')
            @($fixture.Problems) | Should -BeNullOrEmpty
            @($fixture.Faults.Keys) | Should -Be @('f1')
        }

        It 'reads a responses file that is an object with a provenance member and a responses array, as it reads an array' {
            $object = '{ "provenance": { "kind": "documented" }, "responses": [ { "method": "GET", "pattern": "/one", "body": { "n": 1 } } ] }'
            $array = '[ { "method": "GET", "pattern": "/two", "body": { "n": 2 } } ]'
            $fixture = Import-SuiteFixture -FixtureDir (New-FixtureDir -Response @{ 'a.json' = $object; 'b.json' = $array })
            @($fixture.Problems) | Should -BeNullOrEmpty
            @($fixture.Responses | ForEach-Object { $_.Pattern }) | Should -Be @('/one', '/two')
        }

        It 'refuses an object that has no responses member as a file that is not an array of entries' {
            @(Get-Problem -Response @{ 'bad.json' = '{ "provenance": {} }' }) | Should -Contain 'responses/bad.json is not an array of {method, pattern, body}'
        }

        It 'reads a list of bodies as the raw texts, the first of them as the body, and a condition on the state as a table' {
            $entry = '[ { "method": "GET", "pattern": "/item", "when": { "item": "pending" }, "bodies": [ { "a": 1 }, { "a": "2026-10-22T07:30:00Z" } ] } ]'
            $fixture = Import-SuiteFixture -FixtureDir (New-FixtureDir -Response @{ 'a.json' = $entry })
            @($fixture.Problems) | Should -BeNullOrEmpty
            $response = $fixture.Responses[0]
            @($response.Bodies).Count | Should -Be 2
            $response.Bodies[1] | Should -BeExactly '{ "a": "2026-10-22T07:30:00Z" }' -Because 'a date stays the text that was written'
            $response.Body | Should -BeExactly $response.Bodies[0]
            $response.When['item'] | Should -BeExactly 'pending'
        }

        It 'reads a list of one body as a list of one, and a single body as no list' {
            $fixture = Import-SuiteFixture -FixtureDir (New-FixtureDir -Response @{ 'a.json' = '[ { "method": "GET", "pattern": "/a", "bodies": [ { "n": 1 } ] }, { "method": "GET", "pattern": "/b", "body": { "n": 2 } } ]' })
            @($fixture.Responses[0].Bodies).Count | Should -Be 1
            $fixture.Responses[1].Bodies | Should -BeNullOrEmpty
            $fixture.Responses[1].When | Should -BeNullOrEmpty
        }

        It 'names what is wrong with an entry: <Name>' -ForEach @(
            @{ Name = 'both a body and bodies'; Text = '[ { "method": "GET", "pattern": "/a", "body": {}, "bodies": [ {} ] } ]'; Expect = 'has an entry with both body and bodies' }
            @{ Name = 'neither of them'; Text = '[ { "method": "GET", "pattern": "/a" } ]'; Expect = 'is not an array of {method, pattern, body}' }
            @{ Name = 'an empty list of bodies'; Text = '[ { "method": "GET", "pattern": "/a", "bodies": [] } ]'; Expect = 'is not an array of {method, pattern, body}' }
            @{ Name = 'a condition that holds a number'; Text = '[ { "method": "GET", "pattern": "/a", "body": {}, "when": { "x": 1 } } ]'; Expect = 'when.x is not a text' }
            @{ Name = 'a condition that is no object'; Text = '[ { "method": "GET", "pattern": "/a", "body": {}, "when": [] } ]'; Expect = 'is not an object of texts' }
        ) {
            ((Get-Problem -Response @{ 'a.json' = $Text }) -join ' | ') | Should -BeLike "*$([WildcardPattern]::Escape($Expect))*"
        }

        It 'refuses a canned timestamp more than 20 years ahead of the clock, in a body and in a list of bodies, and lets through a date near it and the date of no expiry: <Name>' -ForEach @(
            @{ Name = 'the year 2099'; Text = '[ { "method": "GET", "pattern": "/a", "body": { "startTime": "2099-01-01T00:00:00Z" } } ]'; Problems = 1 }
            @{ Name = 'the year 2099 in the second of two bodies'; Text = '[ { "method": "GET", "pattern": "/a", "bodies": [ { "t": "{{now}}" }, { "t": "2099-01-01T00:00:00Z" } ] } ]'; Problems = 1 }
            @{ Name = 'the year 3000'; Text = '[ { "method": "GET", "pattern": "/a", "body": { "t": "3000-01-01T00:00:00Z" } } ]'; Problems = 1 }
            @{ Name = 'the year 2030'; Text = '[ { "method": "GET", "pattern": "/a", "body": { "t": "2030-01-01T00:00:00Z" } } ]'; Problems = 0 }
            @{ Name = 'a time token'; Text = '[ { "method": "GET", "pattern": "/a", "body": { "t": "{{now+30s}}" } } ]'; Problems = 0 }
            @{ Name = 'the date of no expiry, 9999'; Text = '[ { "method": "GET", "pattern": "/a", "body": { "t": "9999-12-31T23:59:59Z" } } ]'; Problems = 0 }
            @{ Name = 'a date written without a time'; Text = '[ { "method": "GET", "pattern": "/a", "body": { "t": "2099-01-01" } } ]'; Problems = 0 }
        ) {
            @(Get-Problem -Response @{ 'a.json' = $Text } | Where-Object { $_ -like '*more than 20 years ahead*' }).Count | Should -Be $Problems
        }

        It 'draws the line of the far future at 20 years after the year of the clock: that year is let through and the next one is refused' {
            $limit = [datetime]::UtcNow.Year + 20
            $text = { param($year) '[ { "method": "GET", "pattern": "/a", "body": { "t": "' + $year + '-06-15T00:00:00Z" } } ]' }
            @(Get-Problem -Response @{ 'a.json' = (& $text $limit) } | Where-Object { $_ -like '*more than 20 years ahead*' }).Count | Should -Be 0
            @(Get-Problem -Response @{ 'a.json' = (& $text ($limit + 1)) } | Where-Object { $_ -like '*more than 20 years ahead*' }).Count | Should -Be 1
        }

        It 'names the token that does the job in the problem of a timestamp in the far future, and the year' {
            $problem = @(Get-Problem -Response @{ 'a.json' = '[ { "method": "GET", "pattern": "/a", "body": { "t": "2099-01-01T00:00:00Z" } } ]' })[0]
            $problem | Should -BeLike '*2099*'
            $problem | Should -BeLike '*{{now+30s}}*'
            $problem | Should -BeLike 'responses/a.json*'
        }
    }

    Context 'the model of a scenario' {

        It 'is no model when the scenario has none, and is read with its defaults when it is empty' {
            (Read-SuiteModel -ScenarioText '{ "provider": { "kind": "native" } }').Model | Should -BeNullOrEmpty
            $read = Get-Model -Model '{}'
            @($read.Problem) | Should -BeNullOrEmpty
            $read.Model.ListTypes | Should -BeFalse
            $read.Model.ReadOnlyPost | Should -BeNullOrEmpty
            $read.Model.State.Count | Should -Be 0
            @($read.Model.Posts).Count | Should -Be 0
        }

        It 'reads a full action with the members as the fake wants them, keeps the answer as the raw text and the properties without a date' {
            $text = '{ "listTypes": true, "readOnlyPost": [ "/validate\\?" ], "state": { "restore": "idle" }, "posts": [ { "name": "restore", "pattern": "/restore\\?", "when": { "restore": "idle" }, "set": { "restore": "running" }, "answer": { "jobId": "J-1", "at": "2026-10-22T07:30:00Z" }, "creates": [ "' + $script:Group + '/providers/Microsoft.Compute/disks/a", { "id": "' + $script:Group + '/providers/Microsoft.Compute/disks/b", "properties": { "diskSizeGB": 128, "created": "2026-10-22T07:30:00Z" }, "tags": { "t": "v" }, "mustBeTagged": true } ], "removes": [ "' + $script:Group + '/providers/Microsoft.Compute/disks/old" ], "removesCreated": true, "coveredBy": { "kind": "suite-disk-set", "resourceId": "' + $script:Group + '" }, "sourceTrigger": true, "maxPerCall": 1, "repeatable": true, "refusal": { "status": 400, "code": "Nope" } } ] }'
            $read = Get-Model -Model $text
            @($read.Problem) | Should -BeNullOrEmpty
            $model = $read.Model
            $model.ListTypes | Should -BeTrue
            @($model.ReadOnlyPost) | Should -Be @('/validate\?')
            $model.State['restore'] | Should -BeExactly 'idle'
            $post = $model.Posts[0]
            $post.Name | Should -BeExactly 'restore'
            $post.Pattern | Should -BeExactly '/restore\?'
            $post.When['restore'] | Should -BeExactly 'idle'
            $post.Set['restore'] | Should -BeExactly 'running'
            $post.Answer | Should -BeExactly '{ "jobId": "J-1", "at": "2026-10-22T07:30:00Z" }'
            $post.Creates.Count | Should -Be 2
            $post.Creates[0].Id | Should -BeExactly "$script:Group/providers/Microsoft.Compute/disks/a"
            $post.Creates[0].MustBeTagged | Should -BeFalse
            $post.Creates[1].Properties['diskSizeGB'] | Should -Be 128
            $post.Creates[1].Properties['created'] | Should -BeExactly '2026-10-22T07:30:00Z' -Because 'a date stays text'
            $post.Creates[1].Tags['t'] | Should -BeExactly 'v'
            $post.Creates[1].MustBeTagged | Should -BeTrue
            @($post.Removes).Count | Should -Be 1
            $post.RemovesCreated | Should -BeTrue
            $post.CoveredBy['Kind'] | Should -BeExactly 'suite-disk-set'
            $post.CoveredBy['ResourceId'] | Should -BeExactly $script:Group
            $post.SourceTrigger | Should -BeTrue
            $post.MaxPerCall | Should -Be 1
            $post.Repeatable | Should -BeTrue
            $post.RefusalStatus | Should -Be 400
            $post.RefusalCode | Should -BeExactly 'Nope'
        }

        It 'gives an action the defaults of its members: no condition, no answer, no limit, a 409 Conflict' {
            $post = (Get-Model -Model '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a" } ] }').Model.Posts[0]
            $post.When | Should -BeNullOrEmpty
            $post.Set | Should -BeNullOrEmpty
            $post.Answer | Should -BeNullOrEmpty
            @($post.Creates).Count | Should -Be 0
            @($post.Removes).Count | Should -Be 0
            $post.RemovesCreated | Should -BeFalse
            $post.CoveredBy | Should -BeNullOrEmpty
            $post.SourceTrigger | Should -BeFalse
            $post.MaxPerCall | Should -Be 0
            $post.Repeatable | Should -BeFalse
            $post.RefusalStatus | Should -Be 409
            $post.RefusalCode | Should -BeExactly 'Conflict'
        }

        It 'refuses what is wrong with it and names where: <Name>' -ForEach @(
            @{ Name = 'a model that is no object'; Model = '[]'; Expect = 'model is not an object' }
            @{ Name = 'a member of the model that is unknown'; Model = '{ "listType": true }'; Expect = 'model has the member listType' }
            @{ Name = 'listTypes that is no boolean'; Model = '{ "listTypes": "yes" }'; Expect = 'model.listTypes is not true or false' }
            @{ Name = 'readOnlyPost that is no array'; Model = '{ "readOnlyPost": "x" }'; Expect = 'model.readOnlyPost is not an array' }
            @{ Name = 'a read-only pattern that is no regular expression'; Model = '{ "readOnlyPost": [ "(" ] }'; Expect = 'model.readOnlyPost holds something that is not a regular expression' }
            @{ Name = 'a read-only pattern that is no text'; Model = '{ "readOnlyPost": [ 1 ] }'; Expect = 'model.readOnlyPost holds something that is not a regular expression' }
            @{ Name = 'a state that holds a number'; Model = '{ "state": { "a": 1 } }'; Expect = 'model.state.a is not a text' }
            @{ Name = 'posts that is no array'; Model = '{ "posts": {} }'; Expect = 'model.posts is not an array' }
            @{ Name = 'an action that is no object'; Model = '{ "readOnlyPost": [], "posts": [ 1 ] }'; Expect = 'model.posts[0] is not an object' }
            @{ Name = 'an action with an unknown member'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "creats": [] } ] }'; Expect = 'model.posts[0] has the member creats' }
            @{ Name = 'an action with no name'; Model = '{ "readOnlyPost": [], "posts": [ { "pattern": "/a" } ] }'; Expect = 'model.posts[0].name is missing' }
            @{ Name = 'an action with no pattern'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a" } ] }'; Expect = 'model.posts[0].pattern is missing' }
            @{ Name = 'an action whose pattern is no regular expression'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "[" } ] }'; Expect = 'model.posts[0].pattern is missing or is not a regular expression' }
            @{ Name = 'two actions of one name'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a" }, { "name": "a", "pattern": "/b" } ] }'; Expect = 'model.posts has two actions named a' }
            @{ Name = 'an action that is listed as read-only'; Model = '{ "readOnlyPost": [ "/a" ], "posts": [ { "name": "a", "pattern": "/a" } ] }'; Expect = 'the action a is listed in model.readOnlyPost' }
            @{ Name = 'actions and no list of read-only POSTs'; Model = '{ "posts": [ { "name": "a", "pattern": "/a" } ] }'; Expect = 'model.posts needs model.readOnlyPost' }
            @{ Name = 'a condition that holds a boolean'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "when": { "x": true } } ] }'; Expect = 'model.posts[0].when.x is not a text' }
            @{ Name = 'a set that is no object'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "set": "x" } ] }'; Expect = 'model.posts[0].set is not an object of texts' }
            @{ Name = 'creates that is no array'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "creates": "x" } ] }'; Expect = 'model.posts[0].creates is not an array' }
            @{ Name = 'a created entry that is a number'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "creates": [ 1 ] } ] }'; Expect = 'model.posts[0].creates[0] is neither a resource id nor an object' }
            @{ Name = 'a created id that is no resource id'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "creates": [ "disk1" ] } ] }'; Expect = 'model.posts[0].creates[0] has no id that starts with /subscriptions/' }
            @{ Name = 'a created object with an unknown member'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "creates": [ { "id": "/subscriptions/x/y", "mustBeTaged": true } ] } ] }'; Expect = 'model.posts[0].creates[0] has the member mustBeTaged' }
            @{ Name = 'a created object whose mustBeTagged is no boolean'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "creates": [ { "id": "/subscriptions/x/y", "mustBeTagged": "yes" } ] } ] }'; Expect = 'mustBeTagged is not true or false' }
            @{ Name = 'created properties that are no object'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "creates": [ { "id": "/subscriptions/x/y", "properties": [] } ] } ] }'; Expect = 'properties is not an object' }
            @{ Name = 'removes that holds no resource id'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "removes": [ "x" ] } ] }'; Expect = 'model.posts[0].removes holds something that is not a resource id' }
            @{ Name = 'a flag that is no boolean'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "repeatable": 1 } ] }'; Expect = 'model.posts[0].repeatable is not true or false' }
            @{ Name = 'a cover with no kind'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "coveredBy": { "resourceId": "/subscriptions/x/y" } } ] }'; Expect = 'model.posts[0].coveredBy needs a kind' }
            @{ Name = 'a cover with a kind in capitals'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "coveredBy": { "kind": "Vm", "resourceId": "/subscriptions/x/y" } } ] }'; Expect = 'model.posts[0].coveredBy needs a kind' }
            @{ Name = 'a cover with an unknown member'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "coveredBy": { "kind": "vm", "resourceId": "/subscriptions/x/y", "id": "z" } } ] }'; Expect = 'model.posts[0].coveredBy has the member id' }
            @{ Name = 'a limit of 0'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "maxPerCall": 0 } ] }'; Expect = 'model.posts[0].maxPerCall is not a whole number from 1 to 1000' }
            @{ Name = 'a limit of 1001'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "maxPerCall": 1001 } ] }'; Expect = 'model.posts[0].maxPerCall is not a whole number from 1 to 1000' }
            @{ Name = 'a limit that is not whole'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "maxPerCall": 1.5 } ] }'; Expect = 'model.posts[0].maxPerCall is not a whole number from 1 to 1000' }
            @{ Name = 'a refusal status of 399'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "refusal": { "status": 399 } } ] }'; Expect = 'model.posts[0].refusal.status is not a status from 400 to 599' }
            @{ Name = 'a refusal status of 600'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "refusal": { "status": 600 } } ] }'; Expect = 'model.posts[0].refusal.status is not a status from 400 to 599' }
            @{ Name = 'a refusal code that is no text'; Model = '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "refusal": { "status": 409, "code": 1 } } ] }'; Expect = 'model.posts[0].refusal.code is not a text' }
        ) {
            $read = Get-Model -Model $Model
            ($read.Problem -join ' | ') | Should -BeLike "*$([WildcardPattern]::Escape($Expect))*"
        }

        It 'accepts the limits of its numbers: <Name>' -ForEach @(
            @{ Name = 'a limit of 1'; Member = '"maxPerCall": 1' }
            @{ Name = 'a limit of 1000'; Member = '"maxPerCall": 1000' }
            @{ Name = 'a refusal status of 400'; Member = '"refusal": { "status": 400 }' }
            @{ Name = 'a refusal status of 599'; Member = '"refusal": { "status": 599 }' }
        ) {
            @((Get-Model -Model ('{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", ' + $Member + ' } ] }')).Problem) | Should -BeNullOrEmpty
        }

        It 'does not ask for a list of read-only POSTs of a model that has no action, and accepts an empty list for a model that has one' {
            @((Get-Model -Model '{ "listTypes": true }').Problem) | Should -BeNullOrEmpty
            @((Get-Model -Model '{ "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a" } ] }').Problem) | Should -BeNullOrEmpty
        }

        It 'reads a model whose action makes a resource with properties when only SuiteSupport.ps1 is loaded, as the discovery of the container does' {
            $scenario = '{ "provider": { "kind": "native" }, "model": { "readOnlyPost": [], "posts": [ { "name": "restore", "pattern": "/restore\\?", "creates": [ { "id": "/subscriptions/x/y", "properties": { "diskSizeGB": 128 } } ], "answer": { "a": 1 } } ] } }'
            $folder = New-FixtureDir -Scenario $scenario
            $child = Join-Path $TestDrive 'discovery.ps1'
            $lines = @(
                ('. ''{0}''' -f (Join-Path $script:SuiteDir 'SuiteSupport.ps1'))
                ('$f = Import-SuiteFixture -FixtureDir ''{0}''' -f $folder)
                '''problems='' + @($f.Problems).Count + '' size='' + $f.Model.Posts[0].Creates[0].Properties[''diskSizeGB''] + '' answer='' + $f.Model.Posts[0].Answer'
            )
            [System.IO.File]::WriteAllLines($child, $lines)
            $output = & (Get-Process -Id $PID).Path -NoProfile -File $child 2>&1
            ($output -join ' ') | Should -BeExactly 'problems=0 size=128 answer={ "a": 1 }'
        }

        It 'asks a model that has a canned POST answer and no list of read-only POSTs for it, and not a scenario that has no model' {
            $post = '[ { "method": "POST", "pattern": "/validate", "body": {} } ]'
            ((Get-Problem -Scenario '{ "provider": { "kind": "native" }, "model": { "listTypes": true } }' -Response @{ 'a.json' = $post }) -join ' | ') | Should -BeLike '*model needs model.readOnlyPost when a response answers a POST*'
            @(Get-Problem -Scenario '{ "provider": { "kind": "native" }, "model": { "readOnlyPost": [ "/validate" ] } }' -Response @{ 'a.json' = $post }) | Should -BeNullOrEmpty
            @(Get-Problem -Scenario '{ "provider": { "kind": "native" } }' -Response @{ 'a.json' = $post }) | Should -BeNullOrEmpty -Because 'a fixture with no model reads a canned POST as it always did'
        }

        It 'reads the stamp and the cascade of the model: the member of the stamp is provisioningState unless the model names another, and both are off unless the model says so: <Name>' -ForEach @(
            @{ Name = 'a model that says nothing of them'; Model = '{}'; Member = ''; Value = ''; Cascade = $false }
            @{ Name = 'the usual stamp'; Model = '{ "provisioningState": "Succeeded" }'; Member = 'provisioningState'; Value = 'Succeeded'; Cascade = $false }
            @{ Name = 'a member that is named'; Model = '{ "provisioningState": "Ready", "provisioningStateMember": "state" }'; Member = 'state'; Value = 'Ready'; Cascade = $false }
            @{ Name = 'the cascade alone'; Model = '{ "cascadeDelete": true }'; Member = ''; Value = ''; Cascade = $true }
            @{ Name = 'a cascade that is off'; Model = '{ "cascadeDelete": false }'; Member = ''; Value = ''; Cascade = $false }
            @{ Name = 'both'; Model = '{ "cascadeDelete": true, "provisioningState": "Online" }'; Member = 'provisioningState'; Value = 'Online'; Cascade = $true }
        ) {
            $read = Get-Model -Model $Model
            @($read.Problem) | Should -BeNullOrEmpty
            $read.Model.CascadeDelete | Should -Be $Cascade
            if ($Member.Length -eq 0) { $read.Model.ProvisioningState | Should -BeNullOrEmpty }
            else {
                $read.Model.ProvisioningState.Member | Should -BeExactly $Member
                $read.Model.ProvisioningState.Value | Should -BeExactly $Value
            }
        }

        It 'refuses what is wrong with the stamp and the cascade and names where: <Name>' -ForEach @(
            @{ Name = 'a cascade that is no boolean'; Model = '{ "cascadeDelete": "yes" }'; Expect = 'model.cascadeDelete is not true or false' }
            @{ Name = 'a state that is a number'; Model = '{ "provisioningState": 1 }'; Expect = 'model.provisioningState is not a state name' }
            @{ Name = 'a state that is empty'; Model = '{ "provisioningState": "" }'; Expect = 'model.provisioningState is not a state name' }
            @{ Name = 'a state with a space'; Model = '{ "provisioningState": "Not ready" }'; Expect = 'model.provisioningState is not a state name' }
            @{ Name = 'a state that starts with a digit'; Model = '{ "provisioningState": "1Ready" }'; Expect = 'model.provisioningState is not a state name' }
            @{ Name = 'a member that holds a dash'; Model = '{ "provisioningState": "Ready", "provisioningStateMember": "provisioning-state" }'; Expect = 'model.provisioningStateMember is not the name of a member of properties' }
            @{ Name = 'a member that is no text'; Model = '{ "provisioningState": "Ready", "provisioningStateMember": 1 }'; Expect = 'model.provisioningStateMember is not the name of a member of properties' }
            @{ Name = 'a member and no state'; Model = '{ "provisioningStateMember": "state" }'; Expect = 'model.provisioningStateMember needs model.provisioningState' }
        ) {
            $read = Get-Model -Model $Model
            ($read.Problem -join ' | ') | Should -BeLike "*$([WildcardPattern]::Escape($Expect))*"
            if ($Model -like '*provisioningState"*') { $read.Model.ProvisioningState | Should -BeNullOrEmpty -Because 'a stamp that is wrong is no stamp' }
        }

        It 'reports a model that holds a timestamp in the far future' {
            ((Get-Problem -Scenario '{ "provider": { "kind": "native" }, "model": { "readOnlyPost": [], "posts": [ { "name": "a", "pattern": "/a", "answer": { "t": "2099-01-01T00:00:00Z" } } ] } }') -join ' | ') | Should -BeLike '*model holds a timestamp in the year 2099*'
        }
    }

    Context 'the options of a scenario that are not the model' {

        It 'finds what is wrong with them: <Name>' -ForEach @(
            @{ Name = 'artifactsFolder that is no boolean'; Json = '{ "context": { "artifactsFolder": "yes" } }'; Expect = 'context.artifactsFolder is not true or false' }
            @{ Name = 'a twin network that is no resource id'; Json = '{ "context": { "twinVnetId": "vnet" } }'; Expect = 'context.twinVnetId is not a resource id' }
            @{ Name = 'a deadline of 0'; Json = '{ "context": { "deadlineSeconds": 0 } }'; Expect = 'context.deadlineSeconds is not a number of seconds from 1 to 31536000' }
            @{ Name = 'a deadline of -1'; Json = '{ "context": { "deadlineSeconds": -1 } }'; Expect = 'context.deadlineSeconds is not a number of seconds' }
            @{ Name = 'a deadline of 31536001'; Json = '{ "context": { "deadlineSeconds": 31536001 } }'; Expect = 'context.deadlineSeconds is not a number of seconds' }
            @{ Name = 'a deadline that is a text'; Json = '{ "context": { "deadlineSeconds": "60" } }'; Expect = 'context.deadlineSeconds is not a number of seconds' }
            @{ Name = 'a source vault mode that is none of the three'; Json = '{ "expected": { "sourceVault": "none" } }'; Expect = 'expected.sourceVault is none of named, absent and exempt' }
            @{ Name = 'a source vault mode in capitals'; Json = '{ "expected": { "sourceVault": "Absent" } }'; Expect = 'expected.sourceVault is none of named, absent and exempt' }
            @{ Name = 'a creating method that is neither PUT nor POST'; Json = '{ "service": { "creatingMethod": "PATCH" } }'; Expect = 'service.creatingMethod is neither PUT nor POST' }
            @{ Name = 'a creating method in lower case'; Json = '{ "service": { "creatingMethod": "post" } }'; Expect = 'service.creatingMethod is neither PUT nor POST' }
            @{ Name = 'a POST that has no job id'; Json = '{ "service": { "creatingMethod": "POST" } }'; Expect = 'service.jobId is needed when the creating call is a POST' }
            @{ Name = 'a deadline hook that is no regular expression'; Json = '{ "scenarios": [ { "name": "x", "kind": "completed", "deadlineAfterPost": "(" } ] }'; Expect = 'deadlineAfterPost that is no regular expression' }
            @{ Name = 'a put deadline hook that is no regular expression'; Json = '{ "scenarios": [ { "name": "x", "kind": "completed", "deadlineAfterPut": "(" } ] }'; Expect = 'deadlineAfterPut that is no regular expression' }
            @{ Name = 'a patch deadline hook that is no regular expression'; Json = '{ "scenarios": [ { "name": "x", "kind": "completed", "deadlineAfterPatch": "(" } ] }'; Expect = 'deadlineAfterPatch that is no regular expression' }
        ) {
            $scenario = ConvertFrom-Json -InputObject $Json
            ((Get-SuiteScenarioOptionProblem -Scenario $scenario -RepoRoot $script:RepoRoot) -join ' | ') | Should -BeLike "*$([WildcardPattern]::Escape($Expect))*"
        }

        It 'accepts what is right with them: <Name>' -ForEach @(
            @{ Name = 'a deadline of 1 second'; Json = '{ "context": { "deadlineSeconds": 1 } }' }
            @{ Name = 'a deadline of a year'; Json = '{ "context": { "deadlineSeconds": 31536000 } }' }
            @{ Name = 'a deadline with a fraction'; Json = '{ "context": { "deadlineSeconds": 0.5 } }' }
            @{ Name = 'a twin network'; Json = '{ "context": { "twinVnetId": "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/g/providers/Microsoft.Network/virtualNetworks/v", "artifactsFolder": true } }' }
            @{ Name = 'every source vault mode'; Json = '{ "expected": { "sourceVault": "absent" } }' }
            @{ Name = 'a POST with a job id'; Json = '{ "service": { "creatingMethod": "POST", "jobId": "J-1" } }' }
            @{ Name = 'a PUT'; Json = '{ "service": { "creatingMethod": "PUT" } }' }
        ) {
            @(Get-SuiteScenarioOptionProblem -Scenario (ConvertFrom-Json -InputObject $Json) -RepoRoot $script:RepoRoot) | Should -BeNullOrEmpty
        }

        It 'reads the source vault mode and the creating method, and reads what is not one of the values as the default' {
            (Get-SuiteVaultMode -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{ "expected": { "sourceVault": "absent" } }') })) | Should -BeExactly 'absent'
            (Get-SuiteVaultMode -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{ "expected": { "sourceVault": "exempt" } }') })) | Should -BeExactly 'exempt'
            (Get-SuiteVaultMode -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{ "expected": { "sourceVault": "Exempt" } }') })) | Should -BeExactly 'named'
            (Get-SuiteVaultMode -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{}') })) | Should -BeExactly 'named'
            (Get-SuiteCreatingMethod -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{ "service": { "creatingMethod": "POST" } }') })) | Should -BeExactly 'POST'
            (Get-SuiteCreatingMethod -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{ "service": { "creatingMethod": "Post" } }') })) | Should -BeExactly 'PUT'
            (Get-SuiteCreatingMethod -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{}') })) | Should -BeExactly 'PUT'
        }

        It 'finds what is wrong with the creation of a scenario: <Name>' -ForEach @(
            @{ Name = 'a creation that is neither required nor optional'; Json = '{ "expected": { "creation": "sometimes" } }'; Expect = 'expected.creation is neither required nor optional' }
            @{ Name = 'a creation in capitals'; Json = '{ "expected": { "creation": "Optional" } }'; Expect = 'expected.creation is neither required nor optional' }
            @{ Name = 'a creation that is no text'; Json = '{ "expected": { "creation": true } }'; Expect = 'expected.creation is neither required nor optional' }
            @{ Name = 'an optional creation with no reason'; Json = '{ "expected": { "creation": "optional" } }'; Expect = 'expected.creationReason is needed when expected.creation is optional' }
            @{ Name = 'an optional creation with a reason of spaces'; Json = '{ "expected": { "creation": "optional", "creationReason": "   " } }'; Expect = 'expected.creationReason is needed when expected.creation is optional' }
            @{ Name = 'an optional creation with a reason that is no text'; Json = '{ "expected": { "creation": "optional", "creationReason": 5 } }'; Expect = 'expected.creationReason is needed when expected.creation is optional' }
        ) {
            ((Get-SuiteScenarioOptionProblem -Scenario (ConvertFrom-Json -InputObject $Json) -RepoRoot $script:RepoRoot) -join ' | ') | Should -BeLike "*$([WildcardPattern]::Escape($Expect))*"
        }

        It 'refuses a reason of more than 300 characters and accepts one of 300, and accepts a required creation with no reason' {
            $long = ConvertFrom-Json -InputObject ('{ "expected": { "creation": "optional", "creationReason": "' + ('x' * 301) + '" } }')
            ((Get-SuiteScenarioOptionProblem -Scenario $long -RepoRoot $script:RepoRoot) -join ' | ') | Should -BeLike '*expected.creationReason is needed*'
            $limit = ConvertFrom-Json -InputObject ('{ "expected": { "creation": "optional", "creationReason": "' + ('x' * 300) + '" } }')
            @(Get-SuiteScenarioOptionProblem -Scenario $limit -RepoRoot $script:RepoRoot) | Should -BeNullOrEmpty
            @(Get-SuiteScenarioOptionProblem -Scenario (ConvertFrom-Json '{ "expected": { "creation": "required" } }') -RepoRoot $script:RepoRoot) | Should -BeNullOrEmpty
        }

        It 'reads the creation mode, and reads what is not optional as required' {
            (Get-SuiteCreationMode -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{ "expected": { "creation": "optional", "creationReason": "r" } }') })) | Should -BeExactly 'optional'
            (Get-SuiteCreationMode -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{ "expected": { "creation": "Optional" } }') })) | Should -BeExactly 'required'
            (Get-SuiteCreationMode -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{ "expected": { "creation": "required" } }') })) | Should -BeExactly 'required'
            (Get-SuiteCreationMode -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{}') })) | Should -BeExactly 'required'
        }

        It 'finds what is wrong with the exemptions from the run tags and with the idempotence of a scenario: <Name>' -ForEach @(
            @{ Name = 'untaggable that is an object'; Json = '{ "expected": { "untaggable": { "pattern": "x", "reason": "y" } } }'; Expect = 'expected.untaggable is not an array' }
            @{ Name = 'untaggable that is a text'; Json = '{ "expected": { "untaggable": "containers" } }'; Expect = 'expected.untaggable is not an array' }
            @{ Name = 'an entry that is a text'; Json = '{ "expected": { "untaggable": [ "containers" ] } }'; Expect = 'expected.untaggable[0] is not an object' }
            @{ Name = 'an entry with no pattern'; Json = '{ "expected": { "untaggable": [ { "reason": "y" } ] } }'; Expect = 'expected.untaggable[0].pattern is missing or is not a regular expression' }
            @{ Name = 'an entry with a pattern that is no regular expression'; Json = '{ "expected": { "untaggable": [ { "pattern": "(", "reason": "y" } ] } }'; Expect = 'expected.untaggable[0].pattern is missing or is not a regular expression' }
            @{ Name = 'an entry with an empty pattern'; Json = '{ "expected": { "untaggable": [ { "pattern": "", "reason": "y" } ] } }'; Expect = 'expected.untaggable[0].pattern is missing' }
            @{ Name = 'an entry with a pattern that is a number'; Json = '{ "expected": { "untaggable": [ { "pattern": 5, "reason": "y" } ] } }'; Expect = 'expected.untaggable[0].pattern is missing' }
            @{ Name = 'an entry with no reason'; Json = '{ "expected": { "untaggable": [ { "pattern": "x" } ] } }'; Expect = 'expected.untaggable[0].reason is needed' }
            @{ Name = 'an entry with a reason of spaces'; Json = '{ "expected": { "untaggable": [ { "pattern": "x", "reason": "  " } ] } }'; Expect = 'expected.untaggable[0].reason is needed' }
            @{ Name = 'an entry with a reason that is a number'; Json = '{ "expected": { "untaggable": [ { "pattern": "x", "reason": 7 } ] } }'; Expect = 'expected.untaggable[0].reason is needed' }
            @{ Name = 'an entry with a member that is unknown'; Json = '{ "expected": { "untaggable": [ { "pattern": "x", "reason": "y", "proof": "metadata" } ] } }'; Expect = 'expected.untaggable[0] has the member proof, which is none of: pattern, reason' }
            @{ Name = 'a second entry that is wrong'; Json = '{ "expected": { "untaggable": [ { "pattern": "x", "reason": "y" }, { "pattern": "z" } ] } }'; Expect = 'expected.untaggable[1].reason is needed' }
            @{ Name = 'an idempotence that is neither puts nor left-behind'; Json = '{ "expected": { "idempotence": "ids" } }'; Expect = 'expected.idempotence is neither puts nor left-behind' }
            @{ Name = 'an idempotence in capitals'; Json = '{ "expected": { "idempotence": "Left-Behind" } }'; Expect = 'expected.idempotence is neither puts nor left-behind' }
            @{ Name = 'an idempotence that is no text'; Json = '{ "expected": { "idempotence": true } }'; Expect = 'expected.idempotence is neither puts nor left-behind' }
            @{ Name = 'a left-behind idempotence with no reason'; Json = '{ "expected": { "idempotence": "left-behind" } }'; Expect = 'expected.idempotenceReason is needed when expected.idempotence is left-behind' }
            @{ Name = 'a left-behind idempotence with a reason of spaces'; Json = '{ "expected": { "idempotence": "left-behind", "idempotenceReason": " " } }'; Expect = 'expected.idempotenceReason is needed' }
            @{ Name = 'a left-behind idempotence with a reason that is no text'; Json = '{ "expected": { "idempotence": "left-behind", "idempotenceReason": 3 } }'; Expect = 'expected.idempotenceReason is needed' }
        ) {
            ((Get-SuiteScenarioOptionProblem -Scenario (ConvertFrom-Json -InputObject $Json) -RepoRoot $script:RepoRoot) -join ' | ') | Should -BeLike "*$([WildcardPattern]::Escape($Expect))*"
        }

        It 'accepts the exemptions from the run tags and the idempotence that are right: <Name>' -ForEach @(
            @{ Name = 'one entry'; Json = '{ "expected": { "untaggable": [ { "pattern": "/containers/", "reason": "a blob container carries metadata and no tag" } ] } }' }
            @{ Name = 'two entries'; Json = '{ "expected": { "untaggable": [ { "pattern": "/containers/", "reason": "a" }, { "pattern": "/roleAssignments/", "reason": "b" } ] } }' }
            @{ Name = 'no entry'; Json = '{ "expected": { "untaggable": [] } }' }
            @{ Name = 'a left-behind idempotence with its reason'; Json = '{ "expected": { "idempotence": "left-behind", "idempotenceReason": "the role helper names each assignment with a new GUID" } }' }
            @{ Name = 'the idempotence puts, which needs no reason'; Json = '{ "expected": { "idempotence": "puts" } }' }
        ) {
            @(Get-SuiteScenarioOptionProblem -Scenario (ConvertFrom-Json -InputObject $Json) -RepoRoot $script:RepoRoot) | Should -BeNullOrEmpty
        }

        It 'refuses a reason of an exemption or of an idempotence of more than 300 characters and accepts one of 300' {
            $long = ConvertFrom-Json -InputObject ('{ "expected": { "untaggable": [ { "pattern": "x", "reason": "' + ('r' * 301) + '" } ] } }')
            ((Get-SuiteScenarioOptionProblem -Scenario $long -RepoRoot $script:RepoRoot) -join ' | ') | Should -BeLike '*expected.untaggable[[]0].reason is needed*'
            $limit = ConvertFrom-Json -InputObject ('{ "expected": { "untaggable": [ { "pattern": "x", "reason": "' + ('r' * 300) + '" } ] } }')
            @(Get-SuiteScenarioOptionProblem -Scenario $limit -RepoRoot $script:RepoRoot) | Should -BeNullOrEmpty
            $longWhy = ConvertFrom-Json -InputObject ('{ "expected": { "idempotence": "left-behind", "idempotenceReason": "' + ('r' * 301) + '" } }')
            ((Get-SuiteScenarioOptionProblem -Scenario $longWhy -RepoRoot $script:RepoRoot) -join ' | ') | Should -BeLike '*expected.idempotenceReason is needed*'
            $limitWhy = ConvertFrom-Json -InputObject ('{ "expected": { "idempotence": "left-behind", "idempotenceReason": "' + ('r' * 300) + '" } }')
            @(Get-SuiteScenarioOptionProblem -Scenario $limitWhy -RepoRoot $script:RepoRoot) | Should -BeNullOrEmpty
        }

        It 'reports the problems of the exemptions and of the idempotence through the import of the fixture' {
            (Get-Problem -Scenario '{ "provider": { "kind": "native" }, "expected": { "untaggable": [ { "pattern": "x" } ] } }') -join ' | ' | Should -BeLike '*expected.untaggable[[]0].reason is needed*'
            (Get-Problem -Scenario '{ "provider": { "kind": "native" }, "expected": { "idempotence": "left-behind" } }') -join ' | ' | Should -BeLike '*expected.idempotenceReason is needed*'
        }

        It 'reads the exemptions from the run tags, one entry or many, and nothing from what a scenario does not declare' {
            $one = @(Get-SuiteTagExemption -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{ "expected": { "untaggable": [ { "pattern": "/containers/", "reason": "metadata" } ] } }') }))
            $one.Count | Should -Be 1 -Because 'an array of one entry is an array of one entry'
            $one[0].Pattern | Should -BeExactly '/containers/'
            $one[0].Reason | Should -BeExactly 'metadata'
            $two = @(Get-SuiteTagExemption -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{ "expected": { "untaggable": [ { "pattern": "/containers/", "reason": "a" }, { "pattern": "/roleAssignments/", "reason": "b" } ] } }') }))
            @($two | ForEach-Object { $_.Pattern }) | Should -Be @('/containers/', '/roleAssignments/')
            @(Get-SuiteTagExemption -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{ "expected": {} }') })).Count | Should -Be 0
            @(Get-SuiteTagExemption -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{}') })).Count | Should -Be 0
            @(Get-SuiteTagExemption -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{ "expected": { "untaggable": [] } }') })).Count | Should -Be 0
        }

        It 'leaves out of the exemptions the entries that are wrong and an exemption that is no array: <Name>' -ForEach @(
            @{ Name = 'an object'; Json = '{ "expected": { "untaggable": { "pattern": "x", "reason": "y" } } }'; Count = 0 }
            @{ Name = 'a text'; Json = '{ "expected": { "untaggable": "x" } }'; Count = 0 }
            @{ Name = 'an entry with no reason'; Json = '{ "expected": { "untaggable": [ { "pattern": "x" } ] } }'; Count = 0 }
            @{ Name = 'an entry with a pattern that is no regular expression'; Json = '{ "expected": { "untaggable": [ { "pattern": "(", "reason": "y" } ] } }'; Count = 0 }
            @{ Name = 'a wrong entry next to a right one'; Json = '{ "expected": { "untaggable": [ { "pattern": "x" }, { "pattern": "z", "reason": "y" } ] } }'; Count = 1 }
        ) {
            @(Get-SuiteTagExemption -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json $Json) })).Count | Should -Be $Count
        }

        It 'finds the first exemption that names a resource, with the letter case ignored, and none for a resource that no pattern names' {
            $exemption = @(
                [pscustomobject]@{ Pattern = '/blobServices/default/containers/'; Reason = 'a' }
                [pscustomobject]@{ Pattern = '/roleAssignments/'; Reason = 'b' }
            )
            (Find-SuiteTagExemption -Exemption $exemption -Id "$script:Group/providers/Microsoft.Storage/storageAccounts/st/blobServices/default/containers/C1").Reason | Should -BeExactly 'a'
            (Find-SuiteTagExemption -Exemption $exemption -Id "$script:Group/providers/microsoft.authorization/ROLEASSIGNMENTS/x").Reason | Should -BeExactly 'b'
            (Find-SuiteTagExemption -Exemption @($exemption[1], $exemption[0]) -Id "$script:Group/providers/Microsoft.Storage/storageAccounts/st/blobServices/default/containers/roleAssignments/x").Reason | Should -BeExactly 'b' -Because 'the first that matches is the one'
            Find-SuiteTagExemption -Exemption $exemption -Id "$script:Group/providers/Microsoft.Compute/disks/d1" | Should -BeNullOrEmpty
            Find-SuiteTagExemption -Exemption @() -Id "$script:Group/providers/Microsoft.Compute/disks/d1" | Should -BeNullOrEmpty
        }

        It 'reads the idempotence mode, and reads what is not left-behind as puts' {
            (Get-SuiteIdempotenceMode -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{ "expected": { "idempotence": "left-behind", "idempotenceReason": "r" } }') })) | Should -BeExactly 'left-behind'
            (Get-SuiteIdempotenceMode -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{ "expected": { "idempotence": "Left-Behind" } }') })) | Should -BeExactly 'puts'
            (Get-SuiteIdempotenceMode -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{ "expected": { "idempotence": "puts" } }') })) | Should -BeExactly 'puts'
            (Get-SuiteIdempotenceMode -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{ "expected": {} }') })) | Should -BeExactly 'puts'
            (Get-SuiteIdempotenceMode -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{}') })) | Should -BeExactly 'puts'
        }

        It 'reads the clock of a scenario, with the defaults of its two optional members, and refuses what is wrong with it: <Name>' -ForEach @(
            @{ Name = 'a module that does not exist'; Json = '{ "clock": { "module": "tests/nothing.psm1", "now": "Get-X", "sleep": "Start-X" } }'; Expect = 'clock.module does not exist' }
            @{ Name = 'a module outside the repository'; Json = '{ "clock": { "module": "../../../../elsewhere.psm1", "now": "Get-X", "sleep": "Start-X" } }'; Expect = 'clock.module is outside the repository' }
            @{ Name = 'no module'; Json = '{ "clock": { "now": "Get-X", "sleep": "Start-X" } }'; Expect = 'clock.module is missing' }
            @{ Name = 'a command that is no Verb-Noun name'; Json = '{ "clock": { "module": "src/scripts/dr-pipeline/lib/ForgeRunTag.psm1", "now": "GetX", "sleep": "Start-X" } }'; Expect = 'clock.now is missing or is not a command name' }
            @{ Name = 'no sleep'; Json = '{ "clock": { "module": "src/scripts/dr-pipeline/lib/ForgeRunTag.psm1", "now": "Get-X" } }'; Expect = 'clock.sleep is missing' }
            @{ Name = 'a parameter with a space'; Json = '{ "clock": { "module": "src/scripts/dr-pipeline/lib/ForgeRunTag.psm1", "now": "Get-X", "sleep": "Start-X", "sleepParameter": "A b" } }'; Expect = 'clock.sleepParameter is not a parameter name' }
            @{ Name = 'a unit that is none of the two'; Json = '{ "clock": { "module": "src/scripts/dr-pipeline/lib/ForgeRunTag.psm1", "now": "Get-X", "sleep": "Start-X", "sleepUnit": "minutes" } }'; Expect = 'clock.sleepUnit is neither seconds nor milliseconds' }
            @{ Name = 'an unknown member'; Json = '{ "clock": { "module": "src/scripts/dr-pipeline/lib/ForgeRunTag.psm1", "now": "Get-X", "sleep": "Start-X", "tick": 1 } }'; Expect = 'clock has the member tick' }
            @{ Name = 'a clock that is no object'; Json = '{ "clock": "fake" }'; Expect = 'clock is not an object' }
        ) {
            $read = Get-SuiteClockSpec -Scenario (ConvertFrom-Json -InputObject $Json) -RepoRoot $script:RepoRoot
            $read.Spec | Should -BeNullOrEmpty
            ($read.Problem -join ' | ') | Should -BeLike "*$([WildcardPattern]::Escape($Expect))*"
        }

        It 'gives a clock that is right the full path of its module and the defaults Seconds and seconds' {
            $read = Get-SuiteClockSpec -Scenario (ConvertFrom-Json -InputObject '{ "clock": { "module": "src/scripts/dr-pipeline/lib/ForgeRunTag.psm1", "now": "Get-X", "sleep": "Start-X" } }') -RepoRoot $script:RepoRoot
            @($read.Problem) | Should -BeNullOrEmpty
            $read.Spec.Module | Should -BeExactly (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ForgeRunTag.psm1')
            $read.Spec.SleepParameter | Should -BeExactly 'Seconds'
            $read.Spec.SleepUnit | Should -BeExactly 'seconds'
            $read.Spec.Now | Should -BeExactly 'Get-X'
            (Get-SuiteClockSpec -Scenario (ConvertFrom-Json -InputObject '{ "clock": { "module": "src/scripts/dr-pipeline/lib/ForgeRunTag.psm1", "now": "Get-X", "sleep": "Start-X", "sleepParameter": "Milliseconds", "sleepUnit": "milliseconds" } }') -RepoRoot $script:RepoRoot).Spec.SleepUnit | Should -BeExactly 'milliseconds'
        }

        It 'finds no clock in a scenario that has none' {
            $read = Get-SuiteClockSpec -Scenario (ConvertFrom-Json -InputObject '{}') -RepoRoot $script:RepoRoot
            $read.Spec | Should -BeNullOrEmpty
            @($read.Problem) | Should -BeNullOrEmpty
        }
    }

    Context 'a scenario that cannot confirm its start and a provider that declines to restore' {

        It 'finds what is wrong with the declaration of an unconfirmed start and of what the provider reports: <Name>' -ForEach @(
            @{ Name = 'a reason that is a number'; Json = '{ "scenarios": [ { "name": "x", "kind": "creation-call-times-out", "unconfirmedStart": 5 } ] }'; Expect = "the scenario 'x' has unconfirmedStart, which has to be a text of at most 300 characters" }
            @{ Name = 'a reason of spaces'; Json = '{ "scenarios": [ { "name": "x", "kind": "creation-call-times-out", "unconfirmedStart": "   " } ] }'; Expect = "the scenario 'x' has unconfirmedStart" }
            @{ Name = 'a reason of 301 characters'; Json = ('{ "scenarios": [ { "name": "x", "kind": "creation-call-times-out", "unconfirmedStart": "' + ('r' * 301) + '" } ] }'); Expect = "the scenario 'x' has unconfirmedStart" }
            @{ Name = 'a completed scenario'; Json = '{ "scenarios": [ { "name": "x", "kind": "completed", "unconfirmedStart": "r" } ] }'; Expect = "the scenario 'x' declares unconfirmedStart, which only a scenario of the kind deadline-passes-after-creating or creation-call-times-out can" }
            @{ Name = 'a scenario that fails after creating'; Json = '{ "scenarios": [ { "name": "x", "kind": "throws-after-creating", "unconfirmedStart": "r" } ] }'; Expect = 'which only a scenario of the kind deadline-passes-after-creating or creation-call-times-out can' }
            @{ Name = 'a scenario that refuses a delete'; Json = '{ "scenarios": [ { "name": "x", "kind": "delete-refused", "unconfirmedStart": "r" } ] }'; Expect = 'which only a scenario of the kind deadline-passes-after-creating or creation-call-times-out can' }
            @{ Name = 'a deadline scenario that names no hook'; Json = '{ "scenarios": [ { "name": "x", "kind": "deadline-passes-after-creating", "unconfirmedStart": "r" } ] }'; Expect = 'its deadline does not pass right after the creating call (deadlineAfterPut or deadlineAfterPost)' }
            @{ Name = 'a deadline scenario that names only the PATCH'; Json = '{ "scenarios": [ { "name": "x", "kind": "deadline-passes-after-creating", "deadlineAfterPatch": "/x", "unconfirmedStart": "r" } ] }'; Expect = 'its deadline does not pass right after the creating call' }
            @{ Name = 'a failure that is no token'; Json = '{ "scenarios": [ { "name": "x", "kind": "creation-call-times-out", "unconfirmedStart": "r", "reportsFailure": "Start Unconfirmed" } ] }'; Expect = "the scenario 'x' has a reportsFailure that is no token of at most 64 characters" }
            @{ Name = 'a failure in capitals'; Json = '{ "scenarios": [ { "name": "x", "kind": "creation-call-times-out", "unconfirmedStart": "r", "reportsFailure": "Start-unconfirmed" } ] }'; Expect = 'has a reportsFailure that is no token' }
            @{ Name = 'a failure that is empty'; Json = '{ "scenarios": [ { "name": "x", "kind": "creation-call-times-out", "unconfirmedStart": "r", "reportsFailure": "" } ] }'; Expect = 'has a reportsFailure that is no token' }
            @{ Name = 'a failure of 65 characters'; Json = ('{ "scenarios": [ { "name": "x", "kind": "creation-call-times-out", "unconfirmedStart": "r", "reportsFailure": "' + ('f' * 65) + '" } ] }'); Expect = 'has a reportsFailure that is no token' }
            @{ Name = 'a failure that is a number'; Json = '{ "scenarios": [ { "name": "x", "kind": "creation-call-times-out", "unconfirmedStart": "r", "reportsFailure": 4 } ] }'; Expect = 'has a reportsFailure that is no token' }
            @{ Name = 'a failure on a scenario that is neither declined nor unconfirmed'; Json = '{ "scenarios": [ { "name": "x", "kind": "completed", "reportsFailure": "customer-config" } ] }'; Expect = 'has a reportsFailure, which only a scenario of the kind declined, or one that declares unconfirmedStart, can have' }
            @{ Name = 'a failure on a scenario that fails after creating'; Json = '{ "scenarios": [ { "name": "x", "kind": "throws-after-creating", "reportsFailure": "engine-error" } ] }'; Expect = 'has a reportsFailure, which only a scenario of the kind declined' }
            @{ Name = 'a finding with a space'; Json = '{ "scenarios": [ { "name": "x", "kind": "creation-call-times-out", "unconfirmedStart": "r", "reportsFinding": "trigger lost" } ] }'; Expect = "the scenario 'x' has a reportsFinding that is no finding id of at most 64 characters" }
            @{ Name = 'a finding that is empty'; Json = '{ "scenarios": [ { "name": "x", "kind": "creation-call-times-out", "unconfirmedStart": "r", "reportsFinding": "" } ] }'; Expect = 'has a reportsFinding that is no finding id' }
            @{ Name = 'a finding of 65 characters'; Json = ('{ "scenarios": [ { "name": "x", "kind": "creation-call-times-out", "unconfirmedStart": "r", "reportsFinding": "' + ('f' * 65) + '" } ] }'); Expect = 'has a reportsFinding that is no finding id' }
            @{ Name = 'a finding that starts with a dash'; Json = '{ "scenarios": [ { "name": "x", "kind": "creation-call-times-out", "unconfirmedStart": "r", "reportsFinding": "-lost" } ] }'; Expect = 'has a reportsFinding that is no finding id' }
            @{ Name = 'a finding on a scenario that declares no unconfirmed start'; Json = '{ "scenarios": [ { "name": "x", "kind": "creation-call-times-out", "reportsFinding": "trigger-response-lost" } ] }'; Expect = 'has a reportsFinding, which only a scenario that declares unconfirmedStart can have' }
            @{ Name = 'a finding on a declined scenario'; Json = '{ "scenarios": [ { "name": "x", "kind": "declined", "reportsFinding": "restore-by-hand" } ] }'; Expect = 'has a reportsFinding, which only a scenario that declares unconfirmedStart can have' }
        ) {
            ((Get-SuiteScenarioOptionProblem -Scenario (ConvertFrom-Json -InputObject $Json) -RepoRoot $script:RepoRoot) -join ' | ') | Should -BeLike "*$([WildcardPattern]::Escape($Expect))*"
        }

        It 'accepts the declaration of an unconfirmed start and of what the provider reports when it is right: <Name>' -ForEach @(
            @{ Name = 'a lost answer'; Json = '{ "scenarios": [ { "name": "x", "kind": "creation-call-times-out", "unconfirmedStart": "the answer is lost" } ] }' }
            @{ Name = 'a deadline after a POST'; Json = '{ "scenarios": [ { "name": "x", "kind": "deadline-passes-after-creating", "deadlineAfterPost": "/restore\\?", "unconfirmedStart": "r" } ] }' }
            @{ Name = 'a deadline after a PUT'; Json = '{ "scenarios": [ { "name": "x", "kind": "deadline-passes-after-creating", "deadlineAfterPut": "/accounts/", "unconfirmedStart": "r" } ] }' }
            @{ Name = 'a deadline after a POST and a PATCH'; Json = '{ "scenarios": [ { "name": "x", "kind": "deadline-passes-after-creating", "deadlineAfterPost": "/a", "deadlineAfterPatch": "/b", "unconfirmedStart": "r" } ] }' }
            @{ Name = 'a reason of 300 characters'; Json = ('{ "scenarios": [ { "name": "x", "kind": "creation-call-times-out", "unconfirmedStart": "' + ('r' * 300) + '" } ] }') }
            @{ Name = 'the failure that the replication-restore group reports'; Json = '{ "scenarios": [ { "name": "x", "kind": "creation-call-times-out", "unconfirmedStart": "r", "reportsFailure": "start-unconfirmed" } ] }' }
            @{ Name = 'the finding and the failure that the azure-backup-restore group reports'; Json = '{ "scenarios": [ { "name": "x", "kind": "deadline-passes-after-creating", "deadlineAfterPost": "/restore\\?", "unconfirmedStart": "r", "reportsFailure": "engine-error", "reportsFinding": "trigger-response-lost" } ] }' }
            @{ Name = 'a failure of 64 characters and a finding of 64'; Json = ('{ "scenarios": [ { "name": "x", "kind": "creation-call-times-out", "unconfirmedStart": "r", "reportsFailure": "' + ('f' * 64) + '", "reportsFinding": "' + ('F' * 64) + '" } ] }') }
            @{ Name = 'a finding with a dot, a dash and an underscore'; Json = '{ "scenarios": [ { "name": "x", "kind": "creation-call-times-out", "unconfirmedStart": "r", "reportsFinding": "Asr.Start-Unconfirmed_1" } ] }' }
            @{ Name = 'the failure of a declined scenario'; Json = '{ "scenarios": [ { "name": "x", "kind": "declined", "reportsFailure": "customer-config" } ] }' }
            @{ Name = 'a declined scenario that names no failure'; Json = '{ "scenarios": [ { "name": "x", "kind": "declined" } ] }' }
        ) {
            @(Get-SuiteScenarioOptionProblem -Scenario (ConvertFrom-Json -InputObject $Json) -RepoRoot $script:RepoRoot) | Should -BeNullOrEmpty
        }

        It 'reads the reason of an unconfirmed start only from a scenario that may declare it: <Name>' -ForEach @(
            @{ Name = 'a lost answer'; Json = '{ "kind": "creation-call-times-out", "unconfirmedStart": "lost" }'; Expected = 'lost' }
            @{ Name = 'a deadline'; Json = '{ "kind": "deadline-passes-after-creating", "unconfirmedStart": "late" }'; Expected = 'late' }
            @{ Name = 'a reason of 300 characters'; Json = ('{ "kind": "creation-call-times-out", "unconfirmedStart": "' + ('r' * 300) + '" }'); Expected = ('r' * 300) }
            @{ Name = 'a reason of 301 characters'; Json = ('{ "kind": "creation-call-times-out", "unconfirmedStart": "' + ('r' * 301) + '" }'); Expected = $script:Nothing }
            @{ Name = 'a reason of spaces'; Json = '{ "kind": "creation-call-times-out", "unconfirmedStart": "  " }'; Expected = $script:Nothing }
            @{ Name = 'a reason that is a number'; Json = '{ "kind": "creation-call-times-out", "unconfirmedStart": 1 }'; Expected = $script:Nothing }
            @{ Name = 'another kind'; Json = '{ "kind": "completed", "unconfirmedStart": "lost" }'; Expected = $script:Nothing }
            @{ Name = 'a scenario that fails after creating, which knows what it started'; Json = '{ "kind": "throws-after-creating", "unconfirmedStart": "lost" }'; Expected = $script:Nothing }
            @{ Name = 'a scenario that refuses a delete'; Json = '{ "kind": "delete-refused", "unconfirmedStart": "lost" }'; Expected = $script:Nothing }
            @{ Name = 'a pre-flight that is unavailable'; Json = '{ "kind": "unavailable", "unconfirmedStart": "lost" }'; Expected = $script:Nothing }
            @{ Name = 'the kind in capitals'; Json = '{ "kind": "Creation-Call-Times-Out", "unconfirmedStart": "lost" }'; Expected = $script:Nothing }
            @{ Name = 'no declaration'; Json = '{ "kind": "creation-call-times-out" }'; Expected = $script:Nothing }
        ) {
            $read = Get-SuiteUnconfirmedStart -Scenario (ConvertFrom-Json -InputObject $Json)
            if ($null -eq $Expected) { $read | Should -BeNullOrEmpty } else { $read | Should -BeExactly $Expected }
        }

        It 'reads no reason of an unconfirmed start from nothing' {
            Get-SuiteUnconfirmedStart -Scenario $null | Should -BeNullOrEmpty
        }

        It 'finds what is wrong with the declaration that a provider restores nothing: <Name>' -ForEach @(
            @{ Name = 'a mode that is neither restores nor declines'; Json = '{ "expected": { "restore": "skips" } }'; Expect = 'expected.restore is neither restores nor declines' }
            @{ Name = 'a mode in capitals'; Json = '{ "expected": { "restore": "Declines", "restoreReason": "r" } }'; Expect = 'expected.restore is neither restores nor declines' }
            @{ Name = 'a mode that is no text'; Json = '{ "expected": { "restore": true } }'; Expect = 'expected.restore is neither restores nor declines' }
            @{ Name = 'a provider that declines with no reason'; Json = '{ "expected": { "restore": "declines" } }'; Expect = 'expected.restoreReason is needed when expected.restore is declines' }
            @{ Name = 'a provider that declines with a reason of spaces'; Json = '{ "expected": { "restore": "declines", "restoreReason": "  " } }'; Expect = 'expected.restoreReason is needed when expected.restore is declines' }
            @{ Name = 'a provider that declines with a reason that is a number'; Json = '{ "expected": { "restore": "declines", "restoreReason": 3 } }'; Expect = 'expected.restoreReason is needed' }
            @{ Name = 'a provider that declines with a reason of 301 characters'; Json = ('{ "expected": { "restore": "declines", "restoreReason": "' + ('r' * 301) + '" } }'); Expect = 'expected.restoreReason is needed' }
            @{ Name = 'a reason and no declaration'; Json = '{ "expected": { "restoreReason": "r" } }'; Expect = 'expected.restoreReason needs expected.restore: declines' }
            @{ Name = 'a reason for a provider that restores'; Json = '{ "expected": { "restore": "restores", "restoreReason": "r" } }'; Expect = 'expected.restoreReason needs expected.restore: declines' }
        ) {
            ((Get-SuiteScenarioOptionProblem -Scenario (ConvertFrom-Json -InputObject $Json) -RepoRoot $script:RepoRoot) -join ' | ') | Should -BeLike "*$([WildcardPattern]::Escape($Expect))*"
        }

        It 'accepts the declaration that a provider restores nothing when it is right: <Name>' -ForEach @(
            @{ Name = 'a provider that declines with its reason'; Json = '{ "expected": { "restore": "declines", "restoreReason": "no scriptable restore is documented" } }' }
            @{ Name = 'a reason of 300 characters'; Json = ('{ "expected": { "restore": "declines", "restoreReason": "' + ('r' * 300) + '" } }') }
            @{ Name = 'a provider that restores, which needs no reason'; Json = '{ "expected": { "restore": "restores" } }' }
            @{ Name = 'a scenario that says nothing'; Json = '{ "expected": {} }' }
        ) {
            @(Get-SuiteScenarioOptionProblem -Scenario (ConvertFrom-Json -InputObject $Json) -RepoRoot $script:RepoRoot) | Should -BeNullOrEmpty
        }

        It 'reads the restore mode, and reads what is not declines as restores' {
            (Get-SuiteRestoreMode -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{ "expected": { "restore": "declines", "restoreReason": "r" } }') })) | Should -BeExactly 'declines'
            (Get-SuiteRestoreMode -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{ "expected": { "restore": "Declines" } }') })) | Should -BeExactly 'restores'
            (Get-SuiteRestoreMode -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{ "expected": { "restore": "restores" } }') })) | Should -BeExactly 'restores'
            (Get-SuiteRestoreMode -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{ "expected": {} }') })) | Should -BeExactly 'restores'
            (Get-SuiteRestoreMode -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{}') })) | Should -BeExactly 'restores'
        }

        It 'reports these problems through the import of the fixture, and reads a fixture that is right without a problem' {
            (Get-Problem -Scenario '{ "provider": { "kind": "native" }, "scenarios": [ { "name": "x", "kind": "completed", "unconfirmedStart": "r" } ] }') -join ' | ' | Should -BeLike '*declares unconfirmedStart*'
            (Get-Problem -Scenario '{ "provider": { "kind": "native" }, "expected": { "restore": "declines" } }') -join ' | ' | Should -BeLike '*expected.restoreReason is needed*'
            @(Get-Problem -Scenario '{ "provider": { "kind": "native" }, "expected": { "restore": "declines", "restoreReason": "r", "sourceVault": "exempt" }, "scenarios": [ { "name": "u", "kind": "unavailable" }, { "name": "d", "kind": "declined", "reportsFailure": "customer-config" } ] }') | Should -BeNullOrEmpty
            @(Get-Problem -Scenario '{ "provider": { "kind": "native" }, "scenarios": [ { "name": "x", "kind": "deadline-passes-after-creating", "deadlineAfterPost": "/r", "unconfirmedStart": "r", "reportsFailure": "start-unconfirmed", "reportsFinding": "lost" } ] }') | Should -BeNullOrEmpty
        }
    }

    Context 'the context of a scenario' {

        BeforeAll {
            function New-ContextFixture {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
                param([string]$Context = '')
                [pscustomobject]@{ Scenario = (ConvertFrom-Json -InputObject ('{ "context": { "runId": "dr-20261022-0a1b2c3d", "subscriptionId": "00000000-0000-0000-0000-000000000003", "region": "westus", "sourceCellRg": "rg-s", "twinRg": "rg-twin"' + $Context + ' } }')); Faults = @{}; Responses = @(); Problems = @() }
            }
        }

        It 'carries the twin network and the deadline of the fixture' {
            $vnet = "$script:Group/providers/Microsoft.Network/virtualNetworks/vnet-twin"
            $before = [datetime]::UtcNow
            $context = New-SuiteContext -Fixture (New-ContextFixture -Context (', "twinVnetId": "' + $vnet + '", "deadlineSeconds": 600'))
            $context.Twin.VnetId | Should -BeExactly $vnet
            $context.DeadlineUtc | Should -BeOfType [datetime]
            $context.DeadlineUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
            ($context.DeadlineUtc - $before).TotalSeconds | Should -BeGreaterThan 599
            ($context.DeadlineUtc - $before).TotalSeconds | Should -BeLessThan 660
        }

        It 'lets a parameter override the fixture, and an empty or null twin network and a null deadline say none' {
            $fixture = New-ContextFixture -Context ', "twinVnetId": "/subscriptions/x/y", "deadlineSeconds": 600'
            (New-SuiteContext -Fixture $fixture -TwinVnetId '/subscriptions/z/w').Twin.VnetId | Should -BeExactly '/subscriptions/z/w'
            (New-SuiteContext -Fixture $fixture -TwinVnetId '').Twin.VnetId | Should -BeNullOrEmpty
            (New-SuiteContext -Fixture $fixture -TwinVnetId $null).Twin.VnetId | Should -BeNullOrEmpty
            (New-SuiteContext -Fixture $fixture -DeadlineUtc $null).DeadlineUtc | Should -BeNullOrEmpty
            $given = [datetime]::new(2030, 1, 2, 3, 4, 5, [System.DateTimeKind]::Utc)
            (New-SuiteContext -Fixture $fixture -DeadlineUtc $given).DeadlineUtc | Should -Be $given
            (New-SuiteContext -Fixture $fixture -DeadlineUtc ([datetime]::new(2030, 1, 2, 3, 4, 5, [System.DateTimeKind]::Local))).DeadlineUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
        }

        It 'takes the artifacts folder that it is given, and reads a deadline that is a number with a fraction' {
            (New-SuiteContext -Fixture (New-ContextFixture) -ArtifactsDir 'C:\somewhere').ArtifactsDir | Should -BeExactly 'C:\somewhere'
            $context = New-SuiteContext -Fixture (New-ContextFixture -Context ', "deadlineSeconds": 0.5')
            $context.DeadlineUtc | Should -Not -BeNullOrEmpty
        }

        It 'gives no network and no deadline to a fixture that names none, and ignores a twin network that is no text and a deadline that is no number' {
            $context = New-SuiteContext -Fixture (New-ContextFixture -Context ', "twinVnetId": 5, "deadlineSeconds": "x"')
            $context.Twin.VnetId | Should -BeNullOrEmpty
            $context.DeadlineUtc | Should -BeNullOrEmpty
        }

        It 'gives the second call a context of its own and never the context of the first: a provider that resumes from Context.Restore.CleanupRefs is judged as if it did not, because the adopters ask for idempotence that does not depend on a context' {
            $fixture = New-ContextFixture
            $fixture | Add-Member -NotePropertyName RecoveryPoint -NotePropertyValue ([pscustomobject]@{ at = '2026-11-05T02:00:00Z' })
            $first = New-SuiteContext -Fixture $fixture
            $first.Restore.CleanupRefs = @([pscustomobject]@{ kind = 'suite-machine'; resourceId = '/subscriptions/x/y'; createdByRunId = 'dr-20261022-0a1b2c3d' })
            $first.Restore.RecoveryPoint.at = 'changed by the first call'
            Mock Invoke-SuiteProvider { [pscustomobject]@{ Result = $null; Error = $null } }
            $second = Invoke-SuiteSecondCall -Suite ([pscustomobject]@{ ProviderScript = 'x' }) -Fixture $fixture -Run ([pscustomobject]@{ Context = $first; Arm = (New-FakeArm); ArtifactsDir = '' })
            [object]::ReferenceEquals($second.Context, $first) | Should -BeFalse
            @($second.Context.Restore.CleanupRefs).Count | Should -Be 0 -Because 'the refs that the first call recorded are not in the context of the second call'
            $second.Context.Restore.RecoveryPoint.at | Should -BeExactly '2026-11-05T02:00:00Z' -Because 'what the first call did to its own context is not carried over'
            Should -Invoke Invoke-SuiteProvider -Times 1 -Exactly
        }
    }

    Context 'the recovery point of the context' {

        BeforeAll {
            function New-PointFixture {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
                param([Parameter(Mandatory)][string]$Point)
                $scenario = '{ "provider": { "kind": "native" }, "context": { "runId": "dr-20261022-0a1b2c3d", "subscriptionId": "00000000-0000-0000-0000-000000000003", "region": "westus", "sourceCellRg": "rg-s", "twinRg": "rg-twin", "recoveryPoint": ' + $Point + ' } }'
                Import-SuiteFixture -FixtureDir (New-FixtureDir -Scenario $scenario)
            }
        }

        It 'gives a context that has none, as before: Restore.RecoveryPoint is null' {
            $fixture = Import-SuiteFixture -FixtureDir (Join-Path $script:FixtureRoot 'native')
            $fixture.RecoveryPoint | Should -BeNullOrEmpty
            (New-SuiteContext -Fixture $fixture).Restore.RecoveryPoint | Should -BeNullOrEmpty
        }

        It 'carries the point of the fixture into Restore.RecoveryPoint with every member in its order, and keeps an instant as the text that was written' {
            $fixture = New-PointFixture -Point '{ "selection": "at", "at": "2026-10-21T02:00:00Z", "tierPreference": "vault", "id": "rp-1", "count": 3, "ratio": 0.5, "exact": true }'
            @($fixture.Problems) | Should -BeNullOrEmpty
            $point = (New-SuiteContext -Fixture $fixture).Restore.RecoveryPoint
            @($point.PSObject.Properties.Name) | Should -Be @('selection', 'at', 'tierPreference', 'id', 'count', 'ratio', 'exact')
            $point.at | Should -BeOfType [string]
            $point.at | Should -BeExactly '2026-10-21T02:00:00Z'
            $point.selection | Should -BeExactly 'at'
            $point.count | Should -Be 3
            $point.ratio | Should -Be 0.5
            $point.exact | Should -BeTrue
        }

        It 'gives each context a copy of the point, so that a provider that changes it changes neither the fixture nor another call' {
            $fixture = New-PointFixture -Point '{ "at": "2026-10-21T02:00:00Z" }'
            $first = New-SuiteContext -Fixture $fixture
            $first.Restore.RecoveryPoint.at = 'changed'
            $first.Restore.RecoveryPoint | Add-Member -NotePropertyName 'extra' -NotePropertyValue 'x'
            (New-SuiteContext -Fixture $fixture).Restore.RecoveryPoint.at | Should -BeExactly '2026-10-21T02:00:00Z'
            @((New-SuiteContext -Fixture $fixture).Restore.RecoveryPoint.PSObject.Properties.Name) | Should -Be @('at')
            [object]::ReferenceEquals($first.Restore.RecoveryPoint, (New-SuiteContext -Fixture $fixture).Restore.RecoveryPoint) | Should -BeFalse
        }

        It 'accepts an instant with a fraction or an offset, and the words of the manifest: <Point>' -ForEach @(
            @{ Point = '{ "at": "2026-10-21T02:00:00.1234567Z" }' }
            @{ Point = '{ "at": "2026-10-21T02:00:00+01:00" }' }
            @{ Point = '{ "at": "2026-10-21T02:00:00-08:00" }' }
            @{ Point = '{ "selection": "latest" }' }
            @{ Point = '{ "selection": "at", "at": "2026-10-21T02:00:00Z" }' }
            @{ Point = '{ "tierPreference": "snapshot" }' }
            @{ Point = '{ "tierPreference": "vault" }' }
            @{ Point = '{ "tierPreference": "any" }' }
            @{ Point = '{ "id": "rp-1" }' }
        ) {
            @((New-PointFixture -Point $Point).Problems) | Should -BeNullOrEmpty
        }

        It 'names what is wrong with it: <Name>' -ForEach @(
            @{ Name = 'a text'; Point = '"2026-10-21T02:00:00Z"'; Expect = 'context.recoveryPoint is not an object' }
            @{ Name = 'a list'; Point = '[ { "at": "2026-10-21T02:00:00Z" } ]'; Expect = 'context.recoveryPoint is not an object' }
            @{ Name = 'null'; Point = 'null'; Expect = 'context.recoveryPoint is not an object' }
            @{ Name = 'an empty object'; Point = '{}'; Expect = 'has no member' }
            @{ Name = 'a member that is an object'; Point = '{ "at": { "x": 1 } }'; Expect = 'context.recoveryPoint.at is not a text, a number or a boolean' }
            @{ Name = 'a member that is a list'; Point = '{ "ids": [ "a" ] }'; Expect = 'context.recoveryPoint.ids is not a text, a number or a boolean' }
            @{ Name = 'a member that is null'; Point = '{ "id": null }'; Expect = 'context.recoveryPoint.id is not a text, a number or a boolean' }
            @{ Name = 'a member whose name is no word'; Point = '{ "a b": "x" }'; Expect = 'a member whose name is not a word' }
            @{ Name = 'an instant that is a word'; Point = '{ "at": "yesterday" }'; Expect = 'context.recoveryPoint.at is not an ISO 8601 instant' }
            @{ Name = 'an instant that is no date'; Point = '{ "at": "2026-02-30T00:00:00Z" }'; Expect = 'context.recoveryPoint.at is not an ISO 8601 instant' }
            @{ Name = 'an instant with no time'; Point = '{ "at": "2026-10-21" }'; Expect = 'context.recoveryPoint.at is not an ISO 8601 instant' }
            @{ Name = 'an instant with no zone'; Point = '{ "at": "2026-10-21T02:00:00" }'; Expect = 'context.recoveryPoint.at is not an ISO 8601 instant' }
            @{ Name = 'an instant that is a number'; Point = '{ "at": 5 }'; Expect = 'context.recoveryPoint.at is not an ISO 8601 instant' }
            @{ Name = 'a selection that is neither latest nor at'; Point = '{ "selection": "newest" }'; Expect = 'context.recoveryPoint.selection is neither latest nor at' }
            @{ Name = 'a selection in capitals'; Point = '{ "selection": "AT" }'; Expect = 'context.recoveryPoint.selection is neither latest nor at' }
            @{ Name = 'a tier preference that is none of the three'; Point = '{ "tierPreference": "cold" }'; Expect = 'context.recoveryPoint.tierPreference is none of snapshot, vault and any' }
            @{ Name = 'a tier preference in capitals'; Point = '{ "tierPreference": "Vault" }'; Expect = 'context.recoveryPoint.tierPreference is none of snapshot, vault and any' }
        ) {
            $fixture = New-PointFixture -Point $Point
            ($fixture.Problems -join ' | ') | Should -BeLike "*$([WildcardPattern]::Escape($Expect))*"
            $fixture.RecoveryPoint | Should -BeNullOrEmpty -Because 'a point that is wrong is not carried'
        }
    }

    Context 'the resources that exist before the run' {

        BeforeAll {
            $script:SourceScenario = @'
{
  "provider": { "kind": "native" },
  "context": { "runId": "dr-20261022-0a1b2c3d", "subscriptionId": "00000000-0000-0000-0000-000000000003", "region": "westus", "sourceCellRg": "rg-s", "twinRg": "rg-twin" },
  "sourceResources": [
    "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-source/providers/Microsoft.Compute/virtualMachines/plain",
    { "id": "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Compute/virtualMachines/vm-twin-sql",
      "location": "westus",
      "properties": { "storageProfile": { "osDisk": { "osType": "Windows" } }, "provisionedAt": "2026-10-22T07:30:00Z", "tier": 3 },
      "tags": { "owner": "operator" } }
  ],
  "scenarios": [ { "name": "completed", "kind": "completed" } ]
}
'@
            $script:TwinVm = "$script:Group/providers/Microsoft.Compute/virtualMachines/vm-twin-sql"
            $script:PlainVm = "$script:Sub/resourceGroups/rg-source/providers/Microsoft.Compute/virtualMachines/plain"
            function New-SourceArm {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
                param([Parameter(Mandatory)][pscustomobject]$Fixture)
                New-SuiteArm -Fixture $Fixture -Context (New-SuiteContext -Fixture $Fixture) -ProviderScript 'x.ps1' -Scenario $Fixture.Scenario.scenarios[0]
            }
        }

        It 'reads an id as it always did and an object with its properties and tags, in order, and reads no problem' {
            $fixture = Import-SuiteFixture -FixtureDir (New-FixtureDir -Scenario $script:SourceScenario)
            @($fixture.Problems) | Should -BeNullOrEmpty
            $resources = @(Get-SuiteSourceResource -Fixture $fixture)
            @($resources | ForEach-Object { $_.Id }) | Should -Be @($script:PlainVm, $script:TwinVm)
            $resources[0].PropertiesJson | Should -BeNullOrEmpty
            $resources[0].Tags | Should -BeNullOrEmpty
            $resources[1].Tags['owner'] | Should -BeExactly 'operator'
            $resources[1].PropertiesJson | Should -BeLike '*"osType": "Windows"*' -Because 'the properties are kept as the text that was written'
            $resources[1].Location | Should -BeExactly 'westus'
            $resources[0].Location | Should -BeNullOrEmpty -Because 'a plain id has no location'
        }

        It 'builds the resources into the fake: a plain id with no properties and no tags, an object with both, a date as the text that was written' {
            $fixture = Import-SuiteFixture -FixtureDir (New-FixtureDir -Scenario $script:SourceScenario)
            $arm = New-SourceArm -Fixture $fixture
            $arm.Resources[$script:PlainVm].HasTags | Should -BeFalse
            $arm.Resources[$script:PlainVm].Properties.Count | Should -Be 0
            $twin = $arm.Resources[$script:TwinVm]
            $twin.HasTags | Should -BeTrue
            $twin.Tags['owner'] | Should -BeExactly 'operator'
            $twin.Properties.storageProfile.osDisk.osType | Should -BeExactly 'Windows'
            $twin.Properties.provisionedAt | Should -BeOfType [string]
            $twin.Properties.provisionedAt | Should -BeExactly '2026-10-22T07:30:00Z'
            $twin.Properties.tier | Should -Be 3
            $twin.Location | Should -BeExactly 'westus'
            $arm.Resources[$script:PlainVm].Location | Should -BeNullOrEmpty
            $arm.Created.Count | Should -Be 0 -Because 'a resource that exists before the run is nobody''s creation'
        }

        It 'answers a read of such a resource with its properties and tags, which a canned read could not do for a resource that is stored' {
            $fixture = Import-SuiteFixture -FixtureDir (New-FixtureDir -Scenario $script:SourceScenario)
            $arm = New-SourceArm -Fixture $fixture
            $answer = ConvertFrom-Json -InputObject (Invoke-FakeArmRequest -Arm $arm -Argument @('rest', '--method', 'get', '--url', "${script:TwinVm}?api-version=2026-01-01"))
            $answer.properties.storageProfile.osDisk.osType | Should -BeExactly 'Windows'
            $answer.tags.owner | Should -BeExactly 'operator'
            $answer.location | Should -BeExactly 'westus' -Because 'a provider that reads the region of the machine finds it'
        }

        It 'gives each fake its own copy of the properties, so that a PATCH in one scenario is no change of the next' {
            $fixture = Import-SuiteFixture -FixtureDir (New-FixtureDir -Scenario $script:SourceScenario)
            $first = New-SourceArm -Fixture $fixture
            $null = Invoke-FakeArmRequest -Arm $first -Argument @('rest', '--method', 'patch', '--url', "${script:TwinVm}?api-version=2026-01-01", '--body', ('@' + (New-BodyFile -Text '{ "properties": { "storageProfile": { "osDisk": { "osType": "Linux" } }, "tier": 9 } }')))
            $first.Resources[$script:TwinVm].Properties.storageProfile.osDisk.osType | Should -BeExactly 'Linux'
            $second = New-SourceArm -Fixture $fixture
            $second.Resources[$script:TwinVm].Properties.storageProfile.osDisk.osType | Should -BeExactly 'Windows'
            $second.Resources[$script:TwinVm].Properties.tier | Should -Be 3
        }

        It 'keeps the tags of an object out of the next fake too: a tag that is written in one is not in the other' {
            $fixture = Import-SuiteFixture -FixtureDir (New-FixtureDir -Scenario $script:SourceScenario)
            $first = New-SourceArm -Fixture $fixture
            $null = Invoke-FakeArmRequest -Arm $first -Argument @('rest', '--method', 'patch', '--url', "${script:TwinVm}?api-version=2026-01-01", '--body', ('@' + (New-BodyFile -Text '{ "tags": { "added": "a" } }')))
            $first.Resources[$script:TwinVm].Tags['added'] | Should -BeExactly 'a'
            (New-SourceArm -Fixture $fixture).Resources[$script:TwinVm].Tags.Contains('added') | Should -BeFalse
        }

        It 'reads the ids of the parsed scenario for a fixture that was built by hand, and none when there are none, and a fixture with none has no reader result' {
            $byHand = [pscustomobject]@{ Scenario = (ConvertFrom-Json -InputObject '{ "sourceResources": [ "/subscriptions/s/a", "/subscriptions/s/b" ] }') }
            @(Get-SuiteSourceResource -Fixture $byHand | ForEach-Object { $_.Id }) | Should -Be @('/subscriptions/s/a', '/subscriptions/s/b')
            @(Get-SuiteSourceResource -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json -InputObject '{}') })).Count | Should -Be 0
            (Import-SuiteFixture -FixtureDir (Join-Path $script:FixtureRoot 'native')).SourceResource | Should -Not -BeNullOrEmpty -Because 'the native fixture lists its source resources'
            (Import-SuiteFixture -FixtureDir (New-FixtureDir)).SourceResource | Should -BeNullOrEmpty
        }

        It 'names what is wrong with an entry: <Name>' -ForEach @(
            @{ Name = 'a list that is no array'; Text = '"/subscriptions/x"'; Expect = 'sourceResources is not an array' }
            @{ Name = 'a number'; Text = '[ 5 ]'; Expect = 'sourceResources[0] is neither a resource id nor an object' }
            @{ Name = 'an object with an unknown member'; Text = '[ { "id": "/subscriptions/x", "zone": "1" } ]'; Expect = 'sourceResources[0] has the member zone, which is none of: id, location, properties, tags' }
            @{ Name = 'a location that is no text'; Text = '[ { "id": "/subscriptions/x", "location": 5 } ]'; Expect = 'sourceResources[0].location is not a region name of at most 64 characters' }
            @{ Name = 'a location that is empty'; Text = '[ { "id": "/subscriptions/x", "location": "" } ]'; Expect = 'sourceResources[0].location is not a region name' }
            @{ Name = 'a location that starts with a space'; Text = '[ { "id": "/subscriptions/x", "location": " westus" } ]'; Expect = 'sourceResources[0].location is not a region name' }
            @{ Name = 'a location of 65 characters'; Text = ('[ { "id": "/subscriptions/x", "location": "' + ('w' * 65) + '" } ]'); Expect = 'sourceResources[0].location is not a region name' }
            @{ Name = 'a location with a character that is no part of a region name'; Text = '[ { "id": "/subscriptions/x", "location": "west/us" } ]'; Expect = 'sourceResources[0].location is not a region name' }
            @{ Name = 'an object with no id'; Text = '[ { "properties": {} } ]'; Expect = 'sourceResources[0] has no id that starts with /subscriptions/' }
            @{ Name = 'an id that is no resource id'; Text = '[ { "id": "vm-1" } ]'; Expect = 'sourceResources[0] has no id that starts with /subscriptions/' }
            @{ Name = 'properties that are no object'; Text = '[ { "id": "/subscriptions/x", "properties": [ 1 ] } ]'; Expect = 'sourceResources[0].properties is not an object' }
            @{ Name = 'a tag that is no text'; Text = '[ { "id": "/subscriptions/x", "tags": { "a": 1 } } ]'; Expect = 'sourceResources[0].tags.a is not a text' }
            @{ Name = 'tags that are no object'; Text = '[ { "id": "/subscriptions/x", "tags": [] } ]'; Expect = 'sourceResources[0].tags is not an object of texts' }
        ) {
            $problems = @(Get-Problem -Scenario ('{ "provider": { "kind": "native" }, "sourceResources": ' + $Text + ' }'))
            ($problems -join ' | ') | Should -BeLike "*$([WildcardPattern]::Escape($Expect))*"
        }
    }

    Context 'the requestedAt of a ref' {

        It 'is an ISO 8601 instant in UTC with whole seconds or with a fraction of a second of any length: <Text>' -ForEach @(
            @{ Text = '2026-11-12T05:02:51Z' }
            @{ Text = '2026-11-12T05:02:51.3Z' }
            @{ Text = '2026-11-12T05:02:51.3501768Z' }
            @{ Text = '2026-11-12T05:02:51.123456789012Z' }
        ) {
            Test-SuiteRequestedAt -Text $Text | Should -BeTrue
        }

        It 'refuses what the timestamp of the restore-provider-result contract does not allow here: <Name>' -ForEach @(
            @{ Name = 'a dot with no digit'; Text = '2026-11-12T05:02:51.Z' }
            @{ Name = 'an offset'; Text = '2026-11-12T05:02:51+00:00' }
            @{ Name = 'no zone'; Text = '2026-11-12T05:02:51' }
            @{ Name = 'a lower-case zone'; Text = '2026-11-12T05:02:51z' }
            @{ Name = 'a space for the T'; Text = '2026-11-12 05:02:51Z' }
            @{ Name = 'a date with no time'; Text = '2026-11-12' }
            @{ Name = 'a time with no seconds'; Text = '2026-11-12T05:02Z' }
            @{ Name = 'a line break at the end'; Text = "2026-11-12T05:02:51Z`n" }
            @{ Name = 'a space at the start'; Text = ' 2026-11-12T05:02:51Z' }
            @{ Name = 'a fraction with a comma'; Text = '2026-11-12T05:02:51,5Z' }
            @{ Name = 'letters for digits'; Text = '2026-11-12T05:02:5xZ' }
            @{ Name = 'an empty text'; Text = '' }
        ) {
            Test-SuiteRequestedAt -Text $Text | Should -BeFalse
        }

        It 'refuses what is no text, a date included: <Name>' -ForEach @(
            @{ Name = 'null'; Value = $script:Nothing }
            @{ Name = 'a date'; Value = [datetime]::new(2026, 11, 12, 5, 2, 51, [System.DateTimeKind]::Utc) }
            @{ Name = 'a number'; Value = 5 }
            @{ Name = 'an object that prints as a valid instant, which is still no text'; Value = ([pscustomobject]@{ kind = 'x' } | Add-Member -MemberType ScriptMethod -Name ToString -Value { '2026-11-12T05:02:51Z' } -Force -PassThru) }
        ) {
            Test-SuiteRequestedAt -Text $Value | Should -BeFalse
        }
    }

    Context 'the fake of a scenario that has a model' {

        BeforeAll {
            $script:ModelScenario = @'
{
  "provider": { "kind": "native" },
  "serviceNamed": true,
  "service": {
    "creatingMethod": "POST", "jobId": "J-1", "jobPattern": "/restore\\?", "targetGroups": [ "rg-twin" ], "created": [],
    "bystanders": [ { "id": "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Compute/disks/old", "tagged": false }, { "id": "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Compute/disks/new", "tagged": true, "createdAfterRequest": true } ]
  },
  "context": { "runId": "dr-20261022-0a1b2c3d", "subscriptionId": "00000000-0000-0000-0000-000000000003", "region": "westus", "sourceCellRg": "rg-s", "twinRg": "rg-twin" },
  "model": {
    "listTypes": true, "readOnlyPost": [ "/validate\\?" ], "state": { "restore": "idle" },
    "posts": [ { "name": "restore", "pattern": "/restore\\?", "when": { "restore": "idle" }, "set": { "restore": "running" }, "creates": [ "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Compute/disks/made" ], "sourceTrigger": true, "maxPerCall": 1, "repeatable": true, "coveredBy": { "kind": "suite-disk-set", "resourceId": "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin" }, "refusal": { "status": 423, "code": "Locked" } } ]
  },
  "scenarios": [ { "name": "completed", "kind": "completed", "faults": [ "post-fails", "patch-fails" ], "deadlineAfterPost": "/restore\\?", "deadlineAfterPut": "/x\\?", "deadlineAfterPatch": "/disks/" } ]
}
'@
            $responses = '[ { "method": "GET", "pattern": "/jobs/j1", "bodies": [ { "s": "InProgress" }, { "s": "Completed" } ] }, { "method": "GET", "pattern": "/item", "when": { "restore": "running" }, "body": { "s": "running" } }, { "method": "POST", "pattern": "/validate", "body": { "ok": true } } ]'
            $faults = '{ "post-fails": { "method": "POST", "pattern": "/restore\\?", "status": 503, "times": 2, "afterEffect": true }, "patch-fails": { "method": "PATCH", "pattern": "/disks/", "status": 429 } }'
            $script:ModelFixture = Import-SuiteFixture -FixtureDir (New-FixtureDir -Scenario $script:ModelScenario -Faults $faults -Response @{ 'a.json' = $responses })
            $script:ModelContext = New-SuiteContext -Fixture $script:ModelFixture
            $script:ModelArm = New-SuiteArm -Fixture $script:ModelFixture -Context $script:ModelContext -ProviderScript 'x.ps1' -Scenario $script:ModelFixture.Scenario.scenarios[0]
        }

        It 'is read without a problem' {
            @($script:ModelFixture.Problems) | Should -BeNullOrEmpty
        }

        It 'builds the model into the fake: the listing of types, the stamp, the list of read-only POSTs, the state and the action with every member it names' {
            $script:ModelArm.ListTypes | Should -BeTrue
            $script:ModelArm.StampTimeCreated | Should -BeTrue
            @($script:ModelArm.ReadOnlyPost) | Should -Be @('/validate\?')
            $script:ModelArm.State['restore'] | Should -BeExactly 'idle'
            $script:ModelArm.Posts.Count | Should -Be 1
            $action = $script:ModelArm.Posts[0]
            $action.Name | Should -BeExactly 'restore'
            $action.When['restore'] | Should -BeExactly 'idle'
            $action.Set['restore'] | Should -BeExactly 'running'
            $action.Creates.Count | Should -Be 1
            $action.SourceTrigger | Should -BeTrue
            $action.MaxPerCall | Should -Be 1
            $action.Repeatable | Should -BeTrue
            $action.CoveredBy['Kind'] | Should -BeExactly 'suite-disk-set'
            $action.RefusalStatus | Should -Be 423
            $action.RefusalCode | Should -BeExactly 'Locked'
        }

        It 'makes no effect of a PUT for a service whose creating call is a POST, and stamps the bystanders with properties.timeCreated' {
            $script:ModelArm.Effects.Count | Should -Be 0
            $old = $script:ModelArm.Resources["$script:Group/providers/Microsoft.Compute/disks/old"]
            $new = $script:ModelArm.Resources["$script:Group/providers/Microsoft.Compute/disks/new"]
            [string]$old.Properties['timeCreated'] | Should -Match '^\d{4}-\d{2}-\d{2}T'
            ([datetime]::Parse([string]$new.Properties['timeCreated'], [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal) - [datetime]::UtcNow).TotalMinutes | Should -BeGreaterThan 3
            ([datetime]::Parse([string]$old.Properties['timeCreated'], [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal) - [datetime]::UtcNow).TotalMinutes | Should -BeLessThan -50
        }

        It 'builds the canned reads with their lists of bodies and their conditions, the faults of POST and PATCH and the hook after a POST' {
            $listed = @($script:ModelArm.Responses | Where-Object { $null -ne $_.Bodies })
            $listed.Count | Should -Be 1
            @($listed[0].Bodies).Count | Should -Be 2
            @($script:ModelArm.Responses | Where-Object { $null -ne $_.When }).Count | Should -Be 1
            @($script:ModelArm.Faults | ForEach-Object { $_.Method } | Sort-Object) | Should -Be @('PATCH', 'POST')
            $post = @($script:ModelArm.Faults | Where-Object { $_.Method -ceq 'POST' })[0]
            $post.Times | Should -Be 2
            $post.AfterEffect | Should -BeTrue
            $script:ModelArm.Hooks.Count | Should -Be 3
            @($script:ModelArm.Hooks | ForEach-Object { $_.Method } | Sort-Object) | Should -Be @('PATCH', 'POST', 'PUT')
            @($script:ModelArm.Hooks | Where-Object { $_.Method -ceq 'POST' })[0].Pattern | Should -BeExactly '/restore\?'
            @($script:ModelArm.Hooks | Where-Object { $_.Method -ceq 'PATCH' })[0].Pattern | Should -BeExactly '/disks/'
        }

        It 'builds the stamp and the cascade of the model into the fake, and none for a model that does not ask for them' {
            $scenario = '{ "provider": { "kind": "native" }, "context": { "runId": "dr-20261022-0a1b2c3d", "subscriptionId": "00000000-0000-0000-0000-000000000003", "region": "westus", "sourceCellRg": "rg-s", "twinRg": "rg-twin" }, "model": { "cascadeDelete": true, "provisioningState": "Ready", "provisioningStateMember": "state" }, "scenarios": [ { "name": "completed", "kind": "completed" } ] }'
            $fixture = Import-SuiteFixture -FixtureDir (New-FixtureDir -Scenario $scenario)
            @($fixture.Problems) | Should -BeNullOrEmpty
            $arm = New-SuiteArm -Fixture $fixture -Context (New-SuiteContext -Fixture $fixture) -ProviderScript 'x.ps1' -Scenario $fixture.Scenario.scenarios[0]
            $arm.CascadeDelete | Should -BeTrue
            $arm.PutStamp.Member | Should -BeExactly 'state'
            $arm.PutStamp.Value | Should -BeExactly 'Ready'
            $script:ModelArm.CascadeDelete | Should -BeFalse
            $script:ModelArm.PutStamp | Should -BeNullOrEmpty
        }

        It 'moves the deadline of the context into the past when the hook of POST fires' {
            $context = New-SuiteContext -Fixture $script:ModelFixture
            $fixture = $script:ModelFixture
            $arm = New-SuiteArm -Fixture $fixture -Context $context -ProviderScript 'x.ps1' -Scenario $fixture.Scenario.scenarios[0]
            $hook = @($arm.Hooks | Where-Object { $_.Method -ceq 'POST' })[0]
            $null = & $hook.Action
            $context.DeadlineUtc | Should -BeLessThan ([datetime]::UtcNow)
        }
    }

    Context 'the writes of the log' {

        BeforeEach {
            $script:Arm = New-LoggedArm
            $script:Prefix = @("$script:Sub/resourceGroups/rg-vault/")
        }

        It 'keeps reading a POST as no write while the arm has no list of read-only POSTs, and reads every other call that changes something as one' {
            foreach ($method in @('GET', 'PUT', 'PATCH', 'DELETE', 'POST')) { $null = Add-LoggedCall -Arm $script:Arm -Method $method -Path "$script:Sub/resourceGroups/rg-a/providers/A/x" }
            @(Get-SuiteWriteCall -Arm $script:Arm | ForEach-Object { $_.Method }) | Should -Be @('PUT', 'PATCH', 'DELETE')
        }

        It 'reads a POST as a write once the arm lists its read-only POSTs, unless the url matches one: <Name>' -ForEach @(
            @{ Name = 'an empty list'; List = @(); Expected = @('POST', 'POST') }
            @{ Name = 'a list that matches the first'; List = @('/validate\?'); Expected = @('POST') }
            @{ Name = 'a list that matches both'; List = @('/validate\?', '/restore\?'); Expected = @() }
        ) {
            $script:Arm.ReadOnlyPost = $List
            $null = Add-LoggedCall -Arm $script:Arm -Method POST -Path "$script:Sub/providers/A/b/validate"
            $null = Add-LoggedCall -Arm $script:Arm -Method POST -Path "$script:Sub/providers/A/b/restore"
            @(Get-SuiteWriteCall -Arm $script:Arm | ForEach-Object { $_.Method }) | Should -Be $Expected
        }

        It 'lets the restore trigger through the check of the source scopes and nothing else of it: <Name>' -ForEach @(
            @{ Name = 'the trigger only'; Calls = @('POST:restore'); Expected = @() }
            @{ Name = 'the trigger and a write of another POST'; Calls = @('POST:restore', 'POST:other'); Expected = @('other') }
            @{ Name = 'the trigger and a PATCH'; Calls = @('POST:restore', 'PATCH:disks/d1'); Expected = @('d1') }
            @{ Name = 'a POST of the trigger action that is a second trigger'; Calls = @('POST:restore', 'POST:restore'); Expected = @() }
        ) {
            $script:Arm.ReadOnlyPost = @()
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'restore' -Pattern '/restore\?' -SourceTrigger
            foreach ($call in $Calls) {
                $method, $leaf = $call -split ':'
                $null = Add-LoggedCall -Arm $script:Arm -Method $method -Path "$script:Sub/resourceGroups/rg-vault/providers/A/$leaf" -Action $(if ($leaf -ceq 'restore') { 'restore' } else { '' })
            }
            @(Get-SuiteWriteCall -Arm $script:Arm -PathPrefix $script:Prefix -ExceptSourceTrigger | ForEach-Object { ($_.Path -split '/')[-1] }) | Should -Be $Expected
        }

        It 'does not let the trigger through without the switch, and not in the check of the pre-flight' {
            $script:Arm.ReadOnlyPost = @()
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'restore' -Pattern '/restore\?' -SourceTrigger
            $null = Add-LoggedCall -Arm $script:Arm -Method POST -Path "$script:Sub/resourceGroups/rg-vault/providers/A/restore" -Phase 'preflight' -Action 'restore'
            @(Get-SuiteWriteCall -Arm $script:Arm -PathPrefix $script:Prefix).Count | Should -Be 1
            @(Get-SuiteWriteCall -Arm $script:Arm -Phase 'preflight').Count | Should -Be 1
        }

        It 'reads a POST of an action that is not marked as the trigger as a write toward the source scope' {
            $script:Arm.ReadOnlyPost = @()
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'other' -Pattern '/other\?'
            $null = Add-LoggedCall -Arm $script:Arm -Method POST -Path "$script:Sub/resourceGroups/rg-vault/providers/A/other" -Action 'other'
            @(Get-SuiteWriteCall -Arm $script:Arm -PathPrefix $script:Prefix -ExceptSourceTrigger).Count | Should -Be 1
        }
    }

    Context 'what the new checks read from the log' {

        BeforeAll {
            $script:RunId = 'dr-20261022-0a1b2c3d'
            $script:Machine = "$script:Sub/resourceGroups/rg-recovery/providers/Microsoft.Compute/virtualMachines/vm1"
            $script:Item = "$script:Sub/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv/replicationProtectedItems/item1"
            $script:Disk = $script:Machine
            function New-MadeArm {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
                # An action that makes a machine in a group that is not the group of its ref: the item of the replication, in the vault group, is the ref that stands for it (coveredBy), as for a test failover.
                param([switch]$Late, [string]$RefKind = 'suite-machine', [string]$RefRun = 'dr-20261022-0a1b2c3d', [string]$RefId = $script:Item)
                $arm = New-FakeArm
                $arm.ReadOnlyPost = @('/validate\?')
                $null = Add-FakeArmPost -Arm $arm -Name 'restore' -Pattern '/restore\?' -Creates @($script:Machine) -CoveredBy @{ Kind = 'suite-machine'; ResourceId = $script:Item } -MaxPerCall 1
                $refs = @()
                if (-not $Late) { $refs = @([pscustomobject]@{ kind = $RefKind; resourceId = $RefId; createdByRunId = $RefRun }) }
                $index = Add-LoggedCall -Arm $arm -Method POST -Path "$script:Item/testFailover" -Ref $refs -Action 'restore'
                $arm.Created.Add([pscustomobject]@{ Index = $index; Id = $script:Machine; Tags = [ordered]@{}; HasTags = $false; Origin = 'service'; Phase = 'run'; At = [datetime]::UtcNow; Action = 'restore'; MustBeTagged = $true })
                $null = Add-FakeArmResource -Arm $arm -Id $script:Machine
                $arm
            }
        }

        It 'finds the POST creations: only the resources that the service made on a POST, in order' {
            $arm = New-MadeArm
            $arm.Created.Add([pscustomobject]@{ Index = 0; Id = 'x'; Tags = [ordered]@{}; HasTags = $false; Origin = 'service'; Phase = 'run'; At = [datetime]::UtcNow })
            $arm.Created.Add([pscustomobject]@{ Index = 0; Id = 'y'; Tags = [ordered]@{}; HasTags = $false; Origin = 'provider'; Phase = 'run'; At = [datetime]::UtcNow; Action = 'restore' })
            @(Get-SuitePostCreation -Arm $arm | ForEach-Object { $_.Id }) | Should -Be @($script:Disk) -Because 'a PUT effect has no action and a resource of the provider is not the service''s'
        }

        It 'says that a ref stands for a resource that an action made: <Name>' -ForEach @(
            @{ Name = 'the ref that the action names'; Kind = 'suite-machine'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv/replicationProtectedItems/item1'; Expected = $true }
            @{ Name = 'the ref that the action names in another letter case and with a slash'; Kind = 'suite-machine'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/RG-VAULT/providers/Microsoft.RecoveryServices/vaults/RSV/replicationProtectedItems/ITEM1/'; Expected = $true }
            @{ Name = 'a ref of another kind'; Kind = 'vm'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv/replicationProtectedItems/item1'; Expected = $false }
            @{ Name = 'a ref of the kind in another letter case'; Kind = 'Suite-Machine'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv/replicationProtectedItems/item1'; Expected = $false }
            @{ Name = 'a ref of another item'; Kind = 'suite-machine'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv/replicationProtectedItems/item2'; Expected = $false }
            @{ Name = 'a ref that names the resource itself, whatever its kind'; Kind = 'disk'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-recovery/providers/Microsoft.Compute/virtualMachines/vm1'; Expected = $true }
            @{ Name = 'a scope-level ref of the group of the resource, whatever its kind'; Kind = 'scope-set'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-recovery'; Expected = $true }
            @{ Name = 'a scope-level ref of another group'; Kind = 'scope-set'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-else'; Expected = $false }
        ) {
            $arm = New-MadeArm
            $ref = [pscustomobject]@{ kind = $Kind; resourceId = $Id; createdByRunId = $script:RunId }
            Test-SuiteRefStandsFor -Arm $arm -Ref $ref -Creation $arm.Created[0] | Should -Be $Expected
        }

        It 'does not let a ref stand for a resource that no action made, unless it names it or is the scope-level ref of its group' {
            $arm = New-MadeArm
            $other = [pscustomobject]@{ Index = 0; Id = "$script:Sub/resourceGroups/rg-recovery/providers/Microsoft.Compute/disks/d9"; Origin = 'service' }
            $item = [pscustomobject]@{ kind = 'suite-machine'; resourceId = $script:Item; createdByRunId = $script:RunId }
            Test-SuiteRefStandsFor -Arm $arm -Ref $item -Creation $other | Should -BeFalse -Because 'a creation that no action made has no cover but the default one'
        }

        It 'says that a ref is the one that an action names in coveredBy: <Name>' -ForEach @(
            @{ Name = 'the kind and the id of the action'; Kind = 'suite-machine'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv/replicationProtectedItems/item1'; Expected = $true }
            @{ Name = 'the id in another letter case and with a slash'; Kind = 'suite-machine'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/RG-VAULT/providers/Microsoft.RecoveryServices/vaults/RSV/replicationProtectedItems/ITEM1/'; Expected = $true }
            @{ Name = 'the kind in another letter case'; Kind = 'Suite-Machine'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv/replicationProtectedItems/item1'; Expected = $false }
            @{ Name = 'another kind'; Kind = 'vm'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv/replicationProtectedItems/item1'; Expected = $false }
            @{ Name = 'another item'; Kind = 'suite-machine'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv/replicationProtectedItems/item2'; Expected = $false }
            @{ Name = 'the resource that the action made'; Kind = 'suite-machine'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-recovery/providers/Microsoft.Compute/virtualMachines/vm1'; Expected = $false }
        ) {
            $arm = New-MadeArm
            Test-SuiteRefNamedByAction -Arm $arm -Ref ([pscustomobject]@{ kind = $Kind; resourceId = $Id; createdByRunId = $script:RunId }) | Should -Be $Expected
        }

        It 'names no ref when no action has a cover: a fake with no action and a fake whose action has no coveredBy' {
            $none = New-FakeArm
            $ref = [pscustomobject]@{ kind = 'x'; resourceId = '/a'; createdByRunId = 'r' }
            Test-SuiteRefNamedByAction -Arm $none -Ref $ref | Should -BeFalse
            $null = Add-FakeArmPost -Arm $none -Name 'a' -Pattern '/a\?'
            Test-SuiteRefNamedByAction -Arm $none -Ref $ref | Should -BeFalse
        }

        It 'finds the order of the refs of a POST: the ref of the run that stands for the resource must be there at the moment of the POST: <Name>' -ForEach @(
            @{ Name = 'it is'; Arguments = @{}; Problems = 0 }
            @{ Name = 'no ref was there yet'; Arguments = @{ Late = $true }; Problems = 1 }
            @{ Name = 'the ref is of another run'; Arguments = @{ RefRun = 'dr-20261022-ffffffff' }; Problems = 1 }
            @{ Name = 'the ref is of a kind that the action does not name'; Arguments = @{ RefKind = 'vm' }; Problems = 1 }
        ) {
            $arm = New-MadeArm @Arguments
            @(Get-SuiteCoverProblem -Arm $arm -Creation $arm.Created[0] -RunId $script:RunId).Count | Should -Be $Problems
        }

        It 'reads the refs of the creating call and not those of a later call, and refuses a ref with no kind' {
            $arm = New-MadeArm -Late
            $null = Add-LoggedCall -Arm $arm -Method GET -Path "$script:Sub/providers/A/b" -Ref @([pscustomobject]@{ kind = 'suite-machine'; resourceId = $script:Item; createdByRunId = $script:RunId })
            @(Get-SuiteCoverProblem -Arm $arm -Creation $arm.Created[0] -RunId $script:RunId).Count | Should -Be 1
            $arm2 = New-MadeArm -RefKind ''
            @(Get-SuiteCoverProblem -Arm $arm2 -Creation $arm2.Created[0] -RunId $script:RunId).Count | Should -Be 1
        }

        It 'says that the ref of a resource stands for the resources below it, and only when the service removes them with it: <Name>' -ForEach @(
            @{ Name = 'a child, with the cascade'; Suffix = '/blobServices/default/containers/c'; Cascade = $true; Expected = $true }
            @{ Name = 'a child, without the cascade'; Suffix = '/blobServices/default/containers/c'; Cascade = $false; Expected = $false }
            @{ Name = 'a child in another letter case, with the cascade'; Suffix = '/BLOBSERVICES/default'; Cascade = $true; Expected = $true }
            @{ Name = 'a resource whose id only starts with the same text, with the cascade'; Suffix = '0'; Cascade = $true; Expected = $false }
            @{ Name = 'the resource itself, whatever the cascade'; Suffix = ''; Cascade = $false; Expected = $true }
        ) {
            $account = "$script:Sub/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/rst1"
            $ref = [pscustomobject]@{ kind = 'storage-account'; resourceId = $account; createdByRunId = $script:RunId }
            Test-SuiteRefCover -Ref $ref -Id ($account + $Suffix) -Cascade:$Cascade | Should -Be $Expected
        }

        It 'lets the ref of a child stand for nothing above it, and keeps the scope-level ref of a group as it was' {
            $account = "$script:Sub/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/rst1"
            $child = [pscustomobject]@{ kind = 'storage-account'; resourceId = "$account/blobServices/default"; createdByRunId = $script:RunId }
            Test-SuiteRefCover -Ref $child -Id $account -Cascade | Should -BeFalse
            $group = [pscustomobject]@{ kind = 'scope-set'; resourceId = "$script:Sub/resourceGroups/rg-twin"; createdByRunId = $script:RunId }
            Test-SuiteRefCover -Ref $group -Id $account | Should -BeTrue
            Test-SuiteRefCover -Ref $group -Id "$account/blobServices/default" | Should -BeTrue
        }

        It 'finds the order of the refs of a creating call with the cascade: the ref of the resource above is enough, without it only the ref of the resource itself is: <Name>' -ForEach @(
            @{ Name = 'the ref of the parent, with the cascade'; Cascade = $true; RefSuffix = ''; Run = 'dr-20261022-0a1b2c3d'; Problems = 0 }
            @{ Name = 'the ref of the parent, without the cascade'; Cascade = $false; RefSuffix = ''; Run = 'dr-20261022-0a1b2c3d'; Problems = 1 }
            @{ Name = 'the ref of the resource itself, without the cascade'; Cascade = $false; RefSuffix = '/blobServices/default'; Run = 'dr-20261022-0a1b2c3d'; Problems = 0 }
            @{ Name = 'the ref of the parent that is of another run, with the cascade'; Cascade = $true; RefSuffix = ''; Run = 'dr-20261022-ffffffff'; Problems = 1 }
            @{ Name = 'the ref of a resource that only starts with the same text, with the cascade'; Cascade = $true; RefSuffix = '0'; Run = 'dr-20261022-0a1b2c3d'; Problems = 1 }
        ) {
            $account = "$script:Sub/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/rst1"
            $arm = New-FakeArm
            $arm.CascadeDelete = $Cascade
            $ref = [pscustomobject]@{ kind = 'storage-account'; resourceId = ($account + $RefSuffix); createdByRunId = $Run }
            $index = Add-LoggedCall -Arm $arm -Method PUT -Path "$account/blobServices/default" -Ref @($ref)
            $creation = [pscustomobject]@{ Index = $index; Id = "$account/blobServices/default" }
            @(Get-SuiteRefProblem -Arm $arm -Creation $creation -RunId $script:RunId).Count | Should -Be $Problems
        }

        It 'does not let the scope-level ref of a group stand for the order of the refs of a creating call, with the cascade or without it' {
            $arm = New-FakeArm
            $arm.CascadeDelete = $true
            $group = [pscustomobject]@{ kind = 'scope-set'; resourceId = "$script:Sub/resourceGroups/rg-twin"; createdByRunId = $script:RunId }
            $account = "$script:Sub/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/rst1"
            $index = Add-LoggedCall -Arm $arm -Method PUT -Path $account -Ref @($group)
            @(Get-SuiteRefProblem -Arm $arm -Creation ([pscustomobject]@{ Index = $index; Id = $account }) -RunId $script:RunId).Count | Should -Be 1
        }

        It 'lets the ref of a resource stand for what an action made below it, with the cascade only' {
            $arm = New-MadeArm
            $below = [pscustomobject]@{ Index = 0; Id = "$script:Machine/extensions/e1"; Origin = 'service' }
            $ref = [pscustomobject]@{ kind = 'vm'; resourceId = $script:Machine; createdByRunId = $script:RunId }
            Test-SuiteRefStandsFor -Arm $arm -Ref $ref -Creation $below | Should -BeFalse
            $arm.CascadeDelete = $true
            Test-SuiteRefStandsFor -Arm $arm -Ref $ref -Creation $below | Should -BeTrue
        }

        It 'says that a resource that the provider made below another one that it made is a child of the cascade, and only with the cascade: <Name>' -ForEach @(
            @{ Name = 'a child of the account'; Cascade = $true; Suffix = '/blobServices/default/containers/c'; ParentOrigin = 'provider'; Expected = $true }
            @{ Name = 'a child of the account, without the cascade'; Cascade = $false; Suffix = '/blobServices/default/containers/c'; ParentOrigin = 'provider'; Expected = $false }
            @{ Name = 'a child of an account that the service made'; Cascade = $true; Suffix = '/blobServices/default/containers/c'; ParentOrigin = 'service'; Expected = $false }
            @{ Name = 'the account itself'; Cascade = $true; Suffix = ''; ParentOrigin = 'provider'; Expected = $false }
            @{ Name = 'a resource whose id only starts with the same text'; Cascade = $true; Suffix = '0'; ParentOrigin = 'provider'; Expected = $false }
        ) {
            $account = "$script:Sub/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/rst1"
            $arm = New-FakeArm
            $arm.CascadeDelete = $Cascade
            $arm.Created.Add([pscustomobject]@{ Index = 0; Id = $account; Tags = [ordered]@{}; HasTags = $true; Origin = $ParentOrigin; Phase = 'run'; At = [datetime]::UtcNow })
            $creation = [pscustomobject]@{ Index = 1; Id = ($account + $Suffix); Tags = [ordered]@{}; HasTags = $false; Origin = 'provider'; Phase = 'run'; At = [datetime]::UtcNow }
            $arm.Created.Add($creation)
            Test-SuiteCascadeChild -Arm $arm -Creation $creation | Should -Be $Expected
        }

        It 'finds a restore trigger that the first call never sent: <Name>' -ForEach @(
            @{ Name = 'it was sent while the provider ran'; Phases = @('run'); From = 0; Until = 100; Problems = 0 }
            @{ Name = 'it was sent twice'; Phases = @('run', 'run'); From = 0; Until = 100; Problems = 0 }
            @{ Name = 'it was never sent'; Phases = @(); From = 0; Until = 100; Problems = 1 }
            @{ Name = 'it was sent only while the pre-flight ran'; Phases = @('preflight'); From = 0; Until = 100; Problems = 1 }
            @{ Name = 'it was sent only by the second call'; Phases = @('run'); From = 0; Until = 0; Problems = 1 }
            @{ Name = 'it was sent by the first call and the second call starts after it'; Phases = @('run'); From = 0; Until = 1; Problems = 0 }
        ) {
            $arm = New-FakeArm
            $null = Add-FakeArmPost -Arm $arm -Name 'trigger' -Pattern '/restore\?' -SourceTrigger -MaxPerCall 1
            $null = Add-FakeArmPost -Arm $arm -Name 'other' -Pattern '/other\?'
            foreach ($phase in $Phases) { $null = Add-LoggedCall -Arm $arm -Method POST -Path "$script:Sub/providers/A/b/restore" -Phase $phase -Action 'trigger' }
            @(Get-SuiteTriggerProblem -Arm $arm -From $From -Until $Until).Count | Should -Be $Problems
        }

        It 'asks nothing of a fake that has no restore trigger, and names the action that was not sent' {
            $arm = New-FakeArm
            $null = Add-FakeArmPost -Arm $arm -Name 'other' -Pattern '/other\?'
            @(Get-SuiteTriggerProblem -Arm $arm) | Should -BeNullOrEmpty
            $null = Add-FakeArmPost -Arm $arm -Name 'start' -Pattern '/start\?' -SourceTrigger
            (@(Get-SuiteTriggerProblem -Arm $arm) -join ' | ') | Should -BeLike '*the POST start is the restore trigger of the model and the first call never sent it*'
        }

        It 'finds the tags of a resource that the service made and the provider has to tag: <Name>' -ForEach @(
            @{ Name = 'the run tags written now'; Tag = 'good'; Gone = $false; Problems = 0 }
            @{ Name = 'a resource that was never tagged'; Tag = 'never'; Gone = $false; Problems = 1 }
            @{ Name = 'tags that are not the run tags'; Tag = 'wrong'; Gone = $false; Problems = 1 }
            @{ Name = 'a resource that is gone'; Tag = 'good'; Gone = $true; Problems = 1 }
        ) {
            Import-Module (Join-Path $script:LibDir 'ForgeRunTag.psm1') -ErrorAction Stop
            $arm = New-MadeArm
            $resource = $arm.Resources[$script:Disk]
            if ($Tag -ceq 'good' -or $Tag -ceq 'wrong') {
                foreach ($pair in (Get-ForgeRunTag -RunId $script:RunId -TtlMinutes 480).GetEnumerator()) { $resource.Tags[[string]$pair.Key] = [string]$pair.Value }
                $resource.TaggedAt = [datetime]::UtcNow
            }
            if ($Tag -ceq 'wrong') { $resource.Tags['drillId'] = 'dr-20261022-ffffffff' }
            if ($Gone) { $null = $arm.Resources.Remove($script:Disk) }
            @(Get-SuiteServiceTagProblem -Arm $arm -Creation $arm.Created[0] -RunId $script:RunId -TtlMinutes 480).Count | Should -Be $Problems
        }

        It 'counts the expiry of the tags from the moment of the last tag write and not from the creation: <Name>' -ForEach @(
            @{ Name = 'a write 3 hours after the creation, with the expiry counted from the write'; TagOffsetMinutes = 0; Problems = 0 }
            @{ Name = 'a write whose expiry was counted from a moment 3 hours before it'; TagOffsetMinutes = -180; Problems = 1 }
        ) {
            Import-Module (Join-Path $script:LibDir 'ForgeRunTag.psm1') -ErrorAction Stop
            $arm = New-MadeArm
            $resource = $arm.Resources[$script:Disk]
            $at = [datetime]::UtcNow
            foreach ($pair in (Get-ForgeRunTag -RunId $script:RunId -TtlMinutes 480 -Now $at.AddMinutes($TagOffsetMinutes)).GetEnumerator()) { $resource.Tags[[string]$pair.Key] = [string]$pair.Value }
            $resource.TaggedAt = $at
            $arm.Created[0].At = $at.AddMinutes(-180)
            @(Get-SuiteServiceTagProblem -Arm $arm -Creation $arm.Created[0] -RunId $script:RunId -TtlMinutes 480).Count | Should -Be $Problems
        }

        It 'counts the POSTs of an action in one call, the pre-flight apart: <Name>' -ForEach @(
            @{ Name = 'one is the limit'; Sent = 1; Phase = 'run'; Problems = 0 }
            @{ Name = 'two is one too many'; Sent = 2; Phase = 'run'; Problems = 1 }
            @{ Name = 'two in the pre-flight are not counted here'; Sent = 2; Phase = 'preflight'; Problems = 0 }
        ) {
            $arm = New-FakeArm
            $null = Add-FakeArmPost -Arm $arm -Name 'restore' -Pattern '/restore\?' -MaxPerCall 1
            foreach ($turn in 1..$Sent) { $null = Add-LoggedCall -Arm $arm -Method POST -Path "$script:Sub/providers/A/restore" -Phase $Phase -Action 'restore' }
            @(Get-SuitePostCountProblem -Arm $arm).Count | Should -Be $Problems
        }

        It 'counts the POSTs of the first call and of the second call apart, by the position of the call in the log, and an action with no limit and another action are free' {
            $arm = New-FakeArm
            $null = Add-FakeArmPost -Arm $arm -Name 'restore' -Pattern '/restore\?' -MaxPerCall 1
            $null = Add-FakeArmPost -Arm $arm -Name 'free' -Pattern '/free\?'
            $null = Add-LoggedCall -Arm $arm -Method POST -Path "$script:Sub/providers/A/restore" -Action 'restore'
            $null = Add-LoggedCall -Arm $arm -Method POST -Path "$script:Sub/providers/A/free" -Action 'free'
            $null = Add-LoggedCall -Arm $arm -Method POST -Path "$script:Sub/providers/A/free" -Action 'free'
            $second = $arm.Log.Count
            $null = Add-LoggedCall -Arm $arm -Method POST -Path "$script:Sub/providers/A/restore" -Action 'restore'
            @(Get-SuitePostCountProblem -Arm $arm -From 0 -Until $second).Count | Should -Be 0
            @(Get-SuitePostCountProblem -Arm $arm -From $second).Count | Should -Be 0
            @(Get-SuitePostCountProblem -Arm $arm).Count | Should -Be 1 -Because 'taken together the two calls sent it twice'
        }

        It 'finds the write POSTs of the second call: <Name>' -ForEach @(
            @{ Name = 'a write'; Action = 'restore'; Path = '/restore'; Expected = 1 }
            @{ Name = 'a read-only POST'; Action = ''; Path = '/validate'; Expected = 0 }
            @{ Name = 'a repeatable write'; Action = 'again'; Path = '/again'; Expected = 0 }
            @{ Name = 'a canned write that no action models'; Action = ''; Path = '/canned'; Expected = 1 }
        ) {
            $arm = New-FakeArm
            $arm.ReadOnlyPost = @('/validate\?')
            $null = Add-FakeArmPost -Arm $arm -Name 'restore' -Pattern '/restore\?'
            $null = Add-FakeArmPost -Arm $arm -Name 'again' -Pattern '/again\?' -Repeatable
            $null = Add-LoggedCall -Arm $arm -Method POST -Path "$script:Sub/providers/A/restore" -Action 'restore'
            $from = $arm.Log.Count
            $null = Add-LoggedCall -Arm $arm -Method POST -Path "$script:Sub/providers/A$Path" -Action $Action
            @(Get-SuiteSecondCallPostProblem -Arm $arm -From $from).Count | Should -Be $Expected
            @(Get-SuiteSecondCallPostProblem -Arm $arm -From ($from + 1)).Count | Should -Be 0 -Because 'a POST before the second call is not the second call''s'
        }

        It 'finds a POST that removes and was not sent by the cleanup path: <Name>' -ForEach @(
            @{ Name = 'through the executor'; Via = @('Invoke-RestoreCleanup', 'Invoke-RestoreProvider'); Expected = 0 }
            @{ Name = 'by the provider itself'; Via = @('Invoke-RestoreProvider'); Expected = 1 }
            @{ Name = 'by nobody that the suite knows'; Via = @(); Expected = 1 }
        ) {
            $arm = New-FakeArm
            $null = Add-FakeArmPost -Arm $arm -Name 'cleanup' -Pattern '/cleanup\?' -RemovesCreated
            $null = Add-FakeArmPost -Arm $arm -Name 'start' -Pattern '/start\?'
            $null = Add-LoggedCall -Arm $arm -Method POST -Path "$script:Sub/providers/A/cleanup" -Via $Via -Action 'cleanup'
            $null = Add-LoggedCall -Arm $arm -Method POST -Path "$script:Sub/providers/A/start" -Via @() -Action 'start'
            @(Get-SuiteRemovingPostProblem -Arm $arm).Count | Should -Be $Expected
        }

        It 'reads an action that removes named resources as removing, and a call that no action answered as no removal' {
            $arm = New-FakeArm
            $null = Add-FakeArmPost -Arm $arm -Name 'drop' -Pattern '/drop\?' -Removes @("$script:Group/providers/A/b/c")
            $null = Add-LoggedCall -Arm $arm -Method POST -Path "$script:Sub/providers/A/drop" -Via @() -Action 'drop'
            $null = Add-LoggedCall -Arm $arm -Method POST -Path "$script:Sub/providers/A/other" -Via @() -Action ''
            @(Get-SuiteRemovingPostProblem -Arm $arm).Count | Should -Be 1
        }

        It 'finds the writes toward a bystander, below it and through its tags API, and not a read or a write toward another resource: <Name>' -ForEach @(
            @{ Name = 'a PATCH of the bystander'; Method = 'PATCH'; Leaf = 'disks/old'; Expected = 1 }
            @{ Name = 'a PUT of the bystander in another letter case'; Method = 'PUT'; Leaf = 'DISKS/OLD/'; Expected = 1 }
            @{ Name = 'a PATCH of its tags API'; Method = 'PATCH'; Leaf = 'disks/old/providers/Microsoft.Resources/tags/default'; Expected = 1 }
            @{ Name = 'a DELETE of a child'; Method = 'DELETE'; Leaf = 'disks/old/snapshots/s'; Expected = 1 }
            @{ Name = 'a GET of the bystander'; Method = 'GET'; Leaf = 'disks/old'; Expected = 0 }
            @{ Name = 'a PATCH of another disk whose name starts the same'; Method = 'PATCH'; Leaf = 'disks/old2'; Expected = 0 }
            @{ Name = 'a PATCH of the restored disk'; Method = 'PATCH'; Leaf = 'disks/restored-a'; Expected = 0 }
        ) {
            $arm = New-FakeArm
            $fixture = [pscustomobject]@{ Scenario = (ConvertFrom-Json -InputObject ('{ "service": { "bystanders": [ { "id": "' + $script:Group + '/providers/Microsoft.Compute/disks/old" } ] } }')) }
            $null = Add-LoggedCall -Arm $arm -Method $Method -Path "$script:Group/providers/Microsoft.Compute/$Leaf"
            @(Get-SuiteBystanderWrite -Fixture $fixture -Arm $arm).Count | Should -Be $Expected
        }

        It 'finds no writes toward a bystander in a fixture that has none' {
            $arm = New-FakeArm
            $null = Add-LoggedCall -Arm $arm -Method PATCH -Path "$script:Group/providers/Microsoft.Compute/disks/old"
            @(Get-SuiteBystanderWrite -Fixture ([pscustomobject]@{ Scenario = (ConvertFrom-Json '{}') }) -Arm $arm).Count | Should -Be 0
        }
    }

    Context 'the folders of artifacts' {

        BeforeAll {
            $script:Pwsh = (Get-Process -Id $PID).Path
            Import-Module (Join-Path $script:LibDir 'ForgeRunTag.psm1') -Force -ErrorAction Stop
            Import-Module (Join-Path $script:LibDir 'RestoreProvider.psm1') -Force -ErrorAction Stop
            Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop
            # A provider of its own that leaves a file in its artifacts folder on the first call and reads it on the second, and a fixture that asks for the folder.
            $script:LeaseProviderDir = Join-Path $TestDrive 'lease-provider'
            $null = New-Item -ItemType Directory -Path $script:LeaseProviderDir -Force
            $text = @'
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)
if ($Preflight) { return [pscustomobject]@{ checks = @() } }
$lease = if ($Context.ArtifactsDir) { Join-Path $Context.ArtifactsDir 'lease.txt' } else { '' }
$found = ($lease.Length -gt 0) -and (Test-Path -LiteralPath $lease)
if ($lease.Length -gt 0 -and -not $found) { [System.IO.File]::WriteAllText($lease, 'x') }
[pscustomobject]@{ provider = [pscustomobject]@{ id = 'lease-provider'; version = '1'; kind = 'native' }; artifactsDir = [string]$Context.ArtifactsDir; leaseFound = [bool]$found; vnet = [string]$Context.Twin.VnetId; deadline = $Context.DeadlineUtc }
'@
            [System.IO.File]::WriteAllText((Join-Path $script:LeaseProviderDir 'lease-provider.ps1'), $text)
            $script:LeaseScenario = '{ "provider": { "kind": "native" }, "context": { "runId": "dr-20261022-0a1b2c3d", "subscriptionId": "00000000-0000-0000-0000-000000000003", "region": "westus", "sourceCellRg": "rg-s", "twinRg": "rg-twin", "artifactsFolder": true, "twinVnetId": "/subscriptions/x/y", "deadlineSeconds": 900 }, "scenarios": [ { "name": "completed", "kind": "completed" } ] }'
        }

        AfterAll {
            Remove-FakeArmOwnModule -State $script:LibStateBefore
        }

        BeforeEach {
            $script:Suite = [pscustomobject]@{ ProviderScript = (Join-Path $script:LeaseProviderDir 'lease-provider.ps1'); ProviderId = 'lease-provider'; ProviderRoot = $script:LeaseProviderDir; Kind = 'native'; ArtifactRoot = [System.Collections.Generic.List[string]]::new() }
        }

        AfterEach { Remove-SuiteArtifactFolder -Suite $script:Suite }

        It 'makes one root for the suite and a new empty folder in it for each call, and removes the root' {
            $first = New-SuiteArtifactFolder -Suite $script:Suite
            $second = New-SuiteArtifactFolder -Suite $script:Suite
            $first | Should -Not -Be $second
            [System.IO.Directory]::Exists($first) | Should -BeTrue
            @(Get-ChildItem -LiteralPath $first -Force).Count | Should -Be 0
            $script:Suite.ArtifactRoot.Count | Should -Be 1
            [System.IO.Path]::GetDirectoryName($first) | Should -BeExactly $script:Suite.ArtifactRoot[0]
            [System.IO.Path]::GetDirectoryName($first) | Should -BeExactly ([System.IO.Path]::GetDirectoryName($second))
            $root = $script:Suite.ArtifactRoot[0]
            Remove-SuiteArtifactFolder -Suite $script:Suite
            [System.IO.Directory]::Exists($root) | Should -BeFalse
            $script:Suite.ArtifactRoot.Count | Should -Be 0
        }

        It 'makes the root of a suite that has no member for it, and removes nothing for one that never made a folder' {
            $bare = [pscustomobject]@{ ProviderScript = 'x' }
            Remove-SuiteArtifactFolder -Suite $bare
            $folder = New-SuiteArtifactFolder -Suite $bare
            [System.IO.Directory]::Exists($folder) | Should -BeTrue
            Remove-SuiteArtifactFolder -Suite $bare
            [System.IO.Directory]::Exists($folder) | Should -BeFalse
        }

        It 'gives the context of a scenario that asks for it a folder that the second call of the run finds again, and a run on a fresh fake a folder of its own' {
            $fixture = Import-SuiteFixture -FixtureDir (New-FixtureDir -Scenario $script:LeaseScenario)
            @($fixture.Problems) | Should -BeNullOrEmpty
            $run = Invoke-SuiteScenario -Suite $script:Suite -Fixture $fixture -Scenario $fixture.Scenario.scenarios[0]
            $run.Error | Should -BeNullOrEmpty
            $run.ArtifactsDir | Should -Not -BeNullOrEmpty
            $run.Result.artifactsDir | Should -BeExactly $run.ArtifactsDir
            $run.Result.leaseFound | Should -BeFalse
            $run.Result.vnet | Should -BeExactly '/subscriptions/x/y'
            $run.Result.deadline | Should -Not -BeNullOrEmpty
            $second = Invoke-SuiteSecondCall -Suite $script:Suite -Fixture $fixture -Run $run
            $second.Result.artifactsDir | Should -BeExactly $run.ArtifactsDir
            $second.Result.leaseFound | Should -BeTrue -Because 'the second call of a run finds what the first left in the folder'
            $other = Invoke-SuiteScenario -Suite $script:Suite -Fixture $fixture -Scenario $fixture.Scenario.scenarios[0]
            $other.ArtifactsDir | Should -Not -Be $run.ArtifactsDir
            $other.Result.leaseFound | Should -BeFalse -Because 'a run on a fresh fake starts with a folder of its own'
        }

        It 'gives a scenario that does not ask for a folder none, and makes no root' {
            $fixture = Import-SuiteFixture -FixtureDir (New-FixtureDir -Scenario ($script:LeaseScenario -replace '"artifactsFolder": true, ', ''))
            $run = Invoke-SuiteScenario -Suite $script:Suite -Fixture $fixture -Scenario $fixture.Scenario.scenarios[0]
            $run.ArtifactsDir | Should -BeExactly ''
            $run.Result.artifactsDir | Should -BeExactly ''
            $script:Suite.ArtifactRoot.Count | Should -Be 0
        }
    }

    Context 'Expand-SuiteFixture' {

        BeforeAll {
            function New-Template {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
                param([hashtable]$File)
                $dir = Join-Path $TestDrive ('tpl-{0}' -f [guid]::NewGuid().ToString('N'))
                foreach ($name in $File.Keys) {
                    $path = Join-Path $dir $name
                    $null = New-Item -ItemType Directory -Path ([System.IO.Path]::GetDirectoryName($path)) -Force
                    [System.IO.File]::WriteAllText($path, $File[$name])
                }
                $dir
            }
            function Get-Target { Join-Path $TestDrive ('out-{0}' -f [guid]::NewGuid().ToString('N')) }
        }

        It 'copies the tree of the template, expands the placeholders of every JSON file and returns the target' {
            $template = New-Template -File @{ 'scenario.json' = '{ "context": { "subscriptionId": "<sub>", "twinRg": "<twin>" } }'; 'faults.json' = '{}'; 'responses/a.json' = '[ { "method": "GET", "pattern": "/<twin>/", "body": { "id": "/subscriptions/<sub>/x" } } ]' }
            $target = Get-Target
            $result = Expand-SuiteFixture -SourceDir $template -TargetDir $target -Placeholder @{ '<sub>' = '00000000-0000-0000-0000-000000000003'; '<twin>' = 'rg-twin' }
            $result | Should -BeExactly $target
            (Get-Content -LiteralPath (Join-Path $target 'scenario.json') -Raw) | Should -BeExactly '{ "context": { "subscriptionId": "00000000-0000-0000-0000-000000000003", "twinRg": "rg-twin" } }'
            (Get-Content -LiteralPath (Join-Path $target 'responses' 'a.json') -Raw) | Should -BeLike '*"/subscriptions/00000000-0000-0000-0000-000000000003/x"*'
            Test-Path -LiteralPath (Join-Path $target 'faults.json') | Should -BeTrue
            $expanded = Import-SuiteFixture -FixtureDir $target
            @($expanded.Problems) | Should -BeNullOrEmpty -Because 'the expanded directory is read by the suite like any other'
        }

        It 'writes the files without a byte order mark and leaves a file that is not JSON as it is' {
            $template = New-Template -File @{ 'scenario.json' = '{ "a": "<x>" }'; 'faults.json' = '{}'; 'notes.txt' = 'keep <x> as it is' }
            $target = Get-Target
            $null = Expand-SuiteFixture -SourceDir $template -TargetDir $target -Placeholder @{ '<x>' = 'v' }
            [System.IO.File]::ReadAllBytes((Join-Path $target 'scenario.json'))[0] | Should -Be ([byte][char]'{')
            [System.IO.File]::ReadAllText((Join-Path $target 'notes.txt')) | Should -BeExactly 'keep <x> as it is'
        }

        It 'escapes a value for a JSON string: a quote, a backslash and a line break stay inside the string' {
            $template = New-Template -File @{ 'scenario.json' = '{ "a": "<x>" }' }
            $target = Get-Target
            $null = Expand-SuiteFixture -SourceDir $template -TargetDir $target -Placeholder @{ '<x>' = "a`"b\c`nd" }
            (ConvertFrom-Json -InputObject (Get-Content -LiteralPath (Join-Path $target 'scenario.json') -Raw)).a | Should -BeExactly "a`"b\c`nd"
        }

        It 'replaces the longer token first, so that a token that is the start of another does not eat it' {
            $template = New-Template -File @{ 'scenario.json' = '{ "a": "<id>", "b": "<id-long>" }' }
            $target = Get-Target
            $null = Expand-SuiteFixture -SourceDir $template -TargetDir $target -Placeholder @{ '<id>' = 'short'; '<id-long>' = 'long' }
            $read = ConvertFrom-Json -InputObject (Get-Content -LiteralPath (Join-Path $target 'scenario.json') -Raw)
            $read.a | Should -BeExactly 'short'
            $read.b | Should -BeExactly 'long'
        }

        It 'asks the resolver for a token that matches the pattern and is no placeholder, and refuses one that it does not know' {
            $template = New-Template -File @{ 'scenario.json' = '{ "a": "<guid-1>", "b": "<guid-2>", "c": "<guid-1>" }' }
            $resolver = { param($token) if ($token -ceq '<guid-1>') { 'one' } elseif ($token -ceq '<guid-2>') { 'two' } else { $null } }
            $target = Get-Target
            $null = Expand-SuiteFixture -SourceDir $template -TargetDir $target -Resolver $resolver
            $read = ConvertFrom-Json -InputObject (Get-Content -LiteralPath (Join-Path $target 'scenario.json') -Raw)
            @($read.a, $read.b, $read.c) | Should -Be @('one', 'two', 'one')
            $template2 = New-Template -File @{ 'scenario.json' = '{ "a": "<guid-9>" }' }
            { Expand-SuiteFixture -SourceDir $template2 -TargetDir (Get-Target) -Resolver $resolver } | Should -Throw -ExpectedMessage '*<guid-9> in scenario.json*'
        }

        It 'refuses a token that is left, names it and the file, and leaves no directory behind' {
            $template = New-Template -File @{ 'scenario.json' = '{}'; 'responses/a.json' = '[ { "x": "<left-over>" } ]' }
            $target = Get-Target
            { Expand-SuiteFixture -SourceDir $template -TargetDir $target -Placeholder @{ '<other>' = 'v' } } | Should -Throw -ExpectedMessage '*<left-over> in responses*a.json*'
            Test-Path -LiteralPath $target | Should -BeFalse
        }

        It 'refuses a JSON file that does not parse once it is expanded, and names it' {
            $template = New-Template -File @{ 'scenario.json' = '{ "a": <x> }' }
            { Expand-SuiteFixture -SourceDir $template -TargetDir (Get-Target) -Placeholder @{ '<x>' = 'not json' } } | Should -Throw -ExpectedMessage '*scenario.json is not JSON once it is expanded*'
        }

        It 'leaves the time tokens of the fake alone, and takes the pattern of a token from the caller' {
            $template = New-Template -File @{ 'scenario.json' = '{ "t": "{{now+30s}}", "g": "[[name]]", "p": "(?<group>x)" }' }
            $target = Get-Target
            $null = Expand-SuiteFixture -SourceDir $template -TargetDir $target -TokenPattern '\[\[[a-z]+\]\]' -Placeholder @{ '[[name]]' = 'v' }
            $read = ConvertFrom-Json -InputObject (Get-Content -LiteralPath (Join-Path $target 'scenario.json') -Raw)
            $read.t | Should -BeExactly '{{now+30s}}'
            $read.g | Should -BeExactly 'v'
            $read.p | Should -BeExactly '(?<group>x)'
        }

        It 'takes a group of a regular expression for a token under the default pattern, which is why a template names its own pattern: <Name>' -ForEach @(
            @{ Name = 'a named group'; Text = '{ "p": "(?<group>x)" }' }
        ) {
            $template = New-Template -File @{ 'scenario.json' = $Text }
            { Expand-SuiteFixture -SourceDir $template -TargetDir (Get-Target) } | Should -Throw -ExpectedMessage '*<group> in scenario.json*'
        }

        It 'refuses a template that does not exist, a target that is not empty, a target inside the template, the template itself and a token pattern that is no regular expression' {
            $template = New-Template -File @{ 'scenario.json' = '{}' }
            { Expand-SuiteFixture -SourceDir (Join-Path $TestDrive 'no-such-template') -TargetDir (Get-Target) } | Should -Throw -ExpectedMessage '*does not exist*'
            $occupied = Get-Target
            $null = New-Item -ItemType Directory -Path $occupied
            [System.IO.File]::WriteAllText((Join-Path $occupied 'x.txt'), 'x')
            { Expand-SuiteFixture -SourceDir $template -TargetDir $occupied } | Should -Throw -ExpectedMessage '*not empty*'
            { Expand-SuiteFixture -SourceDir $template -TargetDir (Join-Path $template 'inside') } | Should -Throw -ExpectedMessage '*outside the template*'
            { Expand-SuiteFixture -SourceDir $template -TargetDir $template } | Should -Throw -ExpectedMessage '*outside the template*'
            { Expand-SuiteFixture -SourceDir $template -TargetDir (Get-Target) -TokenPattern '(' } | Should -Throw
        }

        It 'accepts a target that exists and is empty' {
            $template = New-Template -File @{ 'scenario.json' = '{ "a": "<x>" }' }
            $target = Get-Target
            $null = New-Item -ItemType Directory -Path $target
            $null = Expand-SuiteFixture -SourceDir $template -TargetDir $target -Placeholder @{ '<x>' = 'v' }
            (Get-Content -LiteralPath (Join-Path $target 'scenario.json') -Raw) | Should -BeExactly '{ "a": "v" }'
        }
    }

    Context 'the kinds of cleanup that the suite itself owns' {

        BeforeAll {
            $script:CoreFolder = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup'
            $script:MockRoot = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'mock-providers'
            $script:RestoreFixtureRoot = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'restore'
            # The four core handlers of the stage-module framework: a reference provider may record their kinds on purpose (the providers that make a storage account leave it to the core handler).
            $script:CoreHandlerKind = @('private-dns-zone', 'private-endpoint', 'role-assignment', 'storage-account')
            # The one list of the handler files that the other groups of the program own is kept by the stage-module framework test of the core handlers: those kinds are real handlers
            # of groups whose code may not be in the tree yet, so the suite must not own them in a tree that does not hold the files.
            $script:OtherGroupList = Join-Path $script:RepoRoot 'tests' 'unit' 'stage-framework' 'CoreCleanupHandlers.Tests.ps1'

            function Get-CoreHandlerKind {
                param([Parameter(Mandatory)][string]$Folder)
                @(Get-ChildItem -LiteralPath $Folder -Filter '*.ps1' -File | ForEach-Object { $_.BaseName })
            }
            function Get-OtherGroupHandlerKind {
                param([Parameter(Mandatory)][string]$Path)
                if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
                $list = [regex]::Match([System.IO.File]::ReadAllText($Path), '\$script:OtherGroupHandler\s*=\s*@\((?<body>[^)]*)\)', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
                if (-not $list.Success) { return }
                foreach ($name in [regex]::Matches($list.Groups['body'].Value, "'(?<kind>[A-Za-z0-9-]+)\.ps1'", [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $name.Groups['kind'].Value }
            }
            function Get-CoveredByKind {
                param([Parameter(Mandatory)][string]$Folder)
                foreach ($file in @(Get-ChildItem -LiteralPath $Folder -Filter 'scenario.json' -File -Recurse)) {
                    $pending = [System.Collections.Generic.Stack[object]]::new()
                    $pending.Push((ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($file.FullName))))
                    while ($pending.Count -gt 0) {
                        $node = $pending.Pop()
                        if ($node -is [pscustomobject]) {
                            foreach ($property in $node.PSObject.Properties) {
                                if ($property.Name -ceq 'coveredBy' -and $property.Value -is [pscustomobject] -and $null -ne $property.Value.PSObject.Properties['kind']) {
                                    [pscustomobject]@{ Kind = [string]$property.Value.kind; Source = ('coveredBy of {0}' -f $file.Directory.Name) }
                                }
                                if ($property.Value -is [pscustomobject] -or ($property.Value -is [System.Collections.IEnumerable] -and $property.Value -isnot [string])) { $pending.Push($property.Value) }
                            }
                        }
                        elseif ($node -is [System.Collections.IEnumerable] -and $node -isnot [string]) {
                            foreach ($item in $node) { $pending.Push($item) }
                        }
                    }
                }
            }
            function Get-RecordedKind {
                param([Parameter(Mandatory)][string]$Folder)
                foreach ($file in @(Get-ChildItem -LiteralPath $Folder -Filter '*.ps1' -File -Recurse)) {
                    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)
                    foreach ($command in @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))) {
                        $name = $command.GetCommandName()
                        if ($name -cne 'Add-RestoreCleanupRef' -and $name -cne 'Set-RestoreCleanupProof') { continue }
                        $element = @($command.CommandElements)
                        for ($index = 1; $index -lt $element.Count; $index++) {
                            if ($element[$index] -isnot [System.Management.Automation.Language.CommandParameterAst] -or $element[$index].ParameterName -cne 'Kind') { continue }
                            $value = $(if ($null -ne $element[$index].Argument) { $element[$index].Argument } elseif ($index + 1 -lt $element.Count) { $element[$index + 1] } else { $null })
                            $kind = $(if ($value -is [System.Management.Automation.Language.StringConstantExpressionAst]) { [string]$value.Value } else { '' })
                            [pscustomobject]@{ Kind = $kind; Source = ('recorded by {0}' -f $file.Name) }
                        }
                    }
                }
            }
            function Get-SuiteOwnedKind {
                param([Parameter(Mandatory)][string]$MockRoot, [Parameter(Mandatory)][string]$FixtureRoot)
                foreach ($folder in @('cleanup', 'cleanup-v2')) {
                    $path = Join-Path $MockRoot $folder
                    if (-not (Test-Path -LiteralPath $path)) { continue }
                    foreach ($file in @(Get-ChildItem -LiteralPath $path -Filter '*.ps1' -File)) {
                        [pscustomobject]@{ Kind = $file.BaseName; Source = ('handler {0}/{1}' -f $folder, $file.Name); Role = 'handler' }
                    }
                }
                foreach ($item in @(Get-CoveredByKind -Folder $FixtureRoot)) { [pscustomobject]@{ Kind = $item.Kind; Source = $item.Source; Role = 'fixture' } }
                foreach ($folder in @('providers', 'providers-v2', 'mutants')) {
                    $path = Join-Path $MockRoot $folder
                    if (-not (Test-Path -LiteralPath $path)) { continue }
                    foreach ($item in @(Get-RecordedKind -Folder $path)) { [pscustomobject]@{ Kind = $item.Kind; Source = $item.Source; Role = 'recorded' } }
                }
            }
            function Get-KindCollision {
                param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Owned, [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$RealKind)
                foreach ($item in @($Owned)) {
                    if ($item.Kind.Length -eq 0) { [pscustomobject]@{ Kind = '(not a literal)'; Source = $item.Source; Why = 'the kind is not a text that the scan can read' }; continue }
                    if ($RealKind -notcontains $item.Kind) { continue }
                    if ($item.Role -ceq 'recorded' -and $script:CoreHandlerKind -contains $item.Kind) { continue }
                    [pscustomobject]@{ Kind = $item.Kind; Source = $item.Source; Why = 'a real handler of that kind is in the folder of the core handlers or in the list of the handlers that the other groups own' }
                }
            }
            function New-KindTree {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
                param([string[]]$Core = @(), [string[]]$Handler = @(), [string[]]$HandlerV2 = @(), [string[]]$CoveredBy = @(), [string[]]$Recorded = @(), [string]$RecordedText = '', [string[]]$Listed = @())
                $root = Join-Path $TestDrive ('kinds-{0}' -f [guid]::NewGuid().ToString('N'))
                $folder = [ordered]@{ Core = (Join-Path $root 'core'); Mock = (Join-Path $root 'mock'); Fixture = (Join-Path $root 'fixtures'); List = (Join-Path $root 'CoreCleanupHandlers.Tests.ps1') }
                foreach ($path in @($folder.Core, (Join-Path $folder.Mock 'cleanup'), (Join-Path $folder.Mock 'cleanup-v2'), (Join-Path $folder.Mock 'providers-v2'), (Join-Path $folder.Fixture 'one'))) { $null = New-Item -ItemType Directory -Path $path -Force }
                foreach ($kind in $Core) { [System.IO.File]::WriteAllText((Join-Path $folder.Core "$kind.ps1"), 'function Remove-X { }') }
                foreach ($kind in $Handler) { [System.IO.File]::WriteAllText((Join-Path $folder.Mock 'cleanup' "$kind.ps1"), 'function Remove-X { }') }
                foreach ($kind in $HandlerV2) { [System.IO.File]::WriteAllText((Join-Path $folder.Mock 'cleanup-v2' "$kind.ps1"), 'function Remove-X { }') }
                $actions = @($CoveredBy | ForEach-Object { '{ "name": "a", "coveredBy": { "kind": "' + $_ + '", "resourceId": "/x" } }' }) -join ', '
                [System.IO.File]::WriteAllText((Join-Path $folder.Fixture 'one' 'scenario.json'), ('{ "provider": { "kind": "native" }, "model": { "posts": [ ' + $actions + ' ] } }'))
                $lines = @($Recorded | ForEach-Object { 'Add-RestoreCleanupRef -Context $Context -Kind ''{0}'' -ResourceId $id' -f $_ }) + @($RecordedText)
                [System.IO.File]::WriteAllText((Join-Path $folder.Mock 'providers-v2' 'planted.ps1'), ($lines -join "`n"))
                $named = (@($Listed | ForEach-Object { "'$_.ps1'" }) -join ', ')
                [System.IO.File]::WriteAllText($folder.List, ('$script:CoreHandler = @(''role-assignment.ps1'')' + "`n" + '# the azure-backup-restore group vm, disk: a comment that names .ps1 files and is not the list' + "`n" + '$script:OtherGroupHandler = @(' + "`n" + $named + "`n" + ')' + "`n"))
                [pscustomobject]$folder
            }
            function Get-PlantedCollision {
                param([Parameter(Mandatory)][pscustomobject]$Tree)
                @(Get-KindCollision -Owned @(Get-SuiteOwnedKind -MockRoot $Tree.Mock -FixtureRoot $Tree.Fixture) -RealKind (@(Get-CoreHandlerKind -Folder $Tree.Core) + @(Get-OtherGroupHandlerKind -Path $Tree.List)))
            }
        }

        It 'owns no kind that a real handler has, in the folder of the core handlers of this tree or in the one list of the handlers of the other groups: a handler of the suite would shadow the real one, or the framework would run the real one for the ref of the suite' {
            $real = @(@(Get-CoreHandlerKind -Folder $script:CoreFolder) + @(Get-OtherGroupHandlerKind -Path $script:OtherGroupList) | Select-Object -Unique)
            $real.Count | Should -BeGreaterOrEqual 4 -Because 'the folder of the core handlers holds the four of the stage-module framework at least, and a scan of nothing proves nothing'
            $owned = @(Get-SuiteOwnedKind -MockRoot $script:MockRoot -FixtureRoot $script:RestoreFixtureRoot)
            $collision = @(Get-KindCollision -Owned $owned -RealKind $real)
            $report = (@($collision | ForEach-Object { '{0} ({1}): {2}' -f $_.Kind, $_.Source, $_.Why }) -join '; ')
            $collision.Count | Should -Be 0 -Because "the real kinds are [$($real -join ', ')], and these are owned by the suite as well: $report"
        }

        It 'reads the one list of the handlers that the other groups own, so that the guard knows a kind before the code of its group is in the tree' {
            $listed = @(Get-OtherGroupHandlerKind -Path $script:OtherGroupList)
            $listed.Count | Should -BeGreaterOrEqual 18 -Because "the stage-module framework test of the core handlers names the handler files of the azure-backup-restore group, the data-service-restore group, the replication-restore group, the hybrid-connect group, the oss-data-protection group and the twin-fidelity group, and the list was read from $script:OtherGroupList"
            foreach ($kind in @('asr-test-failover', 'asr-test-migration', 'restored-disk-set', 'vm', 'disk', 'network-interface', 'sql-vm-database', 'blob-container', 'connect-staging-container', 'twin-stack')) { $listed | Should -Contain $kind }
            @($listed | Where-Object { $_ -like 'suite-*' }).Count | Should -Be 0 -Because 'the prefix is the suite''s'
            @($listed | Where-Object { $script:CoreHandlerKind -contains $_ }).Count | Should -Be 0 -Because 'the four core handlers of the stage-module framework are not in the list of the other groups'
        }

        It 'reads the names of a list and nothing else: <Name>' -ForEach @(
            @{ Name = 'a list of three on two lines, after the line of the core handlers and a comment that names a file'; Text = ('$script:CoreHandler = @(''role-assignment.ps1'')', '# the azure-backup-restore group vm: a comment that names x.ps1', '$script:OtherGroupHandler = @(', '''a-b.ps1'', ''c.ps1''', '''d.ps1''', ')') -join "`n"; Expected = 'a-b,c,d' }
            @{ Name = 'a list of one'; Text = '$script:OtherGroupHandler = @(''only.ps1'')'; Expected = 'only' }
            @{ Name = 'an empty list'; Text = '$script:OtherGroupHandler = @()'; Expected = '' }
            @{ Name = 'no list'; Text = '$other = @(''a.ps1'')'; Expected = '' }
            @{ Name = 'a file that does not exist'; Text = $script:Nothing; Expected = '' }
        ) {
            $path = Join-Path $TestDrive ('list-{0}.ps1' -f [guid]::NewGuid().ToString('N'))
            if ($null -ne $Text) { [System.IO.File]::WriteAllText($path, $Text) }
            (@(Get-OtherGroupHandlerKind -Path $path) -join ',') | Should -BeExactly $Expected
        }

        It 'scans what it claims to scan: the handlers of the two folders, the refs that the fixtures cover and the refs that the mock providers record' {
            $owned = @(Get-SuiteOwnedKind -MockRoot $script:MockRoot -FixtureRoot $script:RestoreFixtureRoot)
            @($owned | Where-Object { $_.Role -ceq 'handler' -and $_.Source -like 'handler cleanup-v2/*' } | ForEach-Object { $_.Kind } | Sort-Object) | Should -Be @('suite-blob-container', 'suite-disk-set', 'suite-machine', 'suite-vm-database')
            @($owned | Where-Object { $_.Role -ceq 'handler' -and $_.Source -like 'handler cleanup/*' }).Count | Should -BeGreaterOrEqual 5 -Because 'the handlers of the first suite are scanned too'
            @($owned | Where-Object { $_.Role -ceq 'fixture' } | ForEach-Object { $_.Kind }) | Should -Contain 'suite-machine'
            $recorded = @($owned | Where-Object { $_.Role -ceq 'recorded' } | ForEach-Object { $_.Kind } | Select-Object -Unique)
            foreach ($kind in @('suite-machine', 'suite-disk-set', 'suite-blob-container', 'suite-vm-database', 'storage-account', 'scope-set')) { $recorded | Should -Contain $kind }
            @($owned | Where-Object { $_.Role -ceq 'recorded' -and $_.Kind.Length -eq 0 }).Count | Should -Be 0 -Because 'every kind that a mock provider records is a text that the scan can read'
        }

        It 'names the handlers of the reference providers with the prefix suite-, which no real handler may have, so that no later group can own a name of the suite' {
            foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $script:MockRoot 'cleanup-v2') -Filter '*.ps1' -File)) { $file.BaseName | Should -BeLike 'suite-*' -Because "$($file.Name) is a handler of the reference providers" }
            @(Get-CoreHandlerKind -Folder $script:CoreFolder | Where-Object { $_ -like 'suite-*' }).Count | Should -Be 0 -Because 'the prefix is the suite''s'
        }

        It 'finds a planted collision: <Name>' -ForEach @(
            @{ Name = 'a handler of a reference provider that is named like a core handler of the tree'; Plant = @{ Core = @('asr-test-failover'); HandlerV2 = @('asr-test-failover') }; Expected = @('asr-test-failover') }
            @{ Name = 'a handler of the first suite that is named like a core handler of the tree'; Plant = @{ Core = @('scope-set'); Handler = @('scope-set') }; Expected = @('scope-set') }
            @{ Name = 'a handler that is named like one of the four core handlers of the stage-module framework'; Plant = @{ Core = @('storage-account'); HandlerV2 = @('storage-account') }; Expected = @('storage-account') }
            @{ Name = 'a kind that a fixture covers and that a core handler of the tree has'; Plant = @{ Core = @('restored-disk-set'); CoveredBy = @('restored-disk-set') }; Expected = @('restored-disk-set') }
            @{ Name = 'a kind that a mock provider records and that a core handler of the tree has'; Plant = @{ Core = @('vm'); Recorded = @('vm') }; Expected = @('vm') }
            @{ Name = 'a kind that a mock provider records through a variable'; Plant = @{ Core = @('vm'); RecordedText = 'Set-RestoreCleanupProof -Context $Context -Kind $kind -ResourceId $id' }; Expected = @('(not a literal)') }
            @{ Name = 'a kind that a mock provider records in the other case'; Plant = @{ Core = @('Restored-Disk-Set'); Recorded = @('restored-disk-set') }; Expected = @('restored-disk-set') }
            @{ Name = 'two of them at once'; Plant = @{ Core = @('disk', 'vm'); HandlerV2 = @('disk'); Recorded = @('vm') }; Expected = @('disk', 'vm') }
            @{ Name = 'a handler of a reference provider that is named like a handler that another group owns and whose file the tree does not hold yet'; Plant = @{ Listed = @('blob-container'); HandlerV2 = @('blob-container') }; Expected = @('blob-container') }
            @{ Name = 'a kind that a mock provider records and that the list of the other groups names'; Plant = @{ Listed = @('vm', 'disk'); Recorded = @('vm') }; Expected = @('vm') }
            @{ Name = 'a kind that a fixture covers and that the list of the other groups names in another letter case'; Plant = @{ Listed = @('Asr-Test-Failover'); CoveredBy = @('asr-test-failover') }; Expected = @('asr-test-failover') }
        ) {
            $tree = New-KindTree @Plant
            @(Get-PlantedCollision -Tree $tree | ForEach-Object { $_.Kind } | Sort-Object) | Should -Be @($Expected | Sort-Object)
        }

        It 'finds no collision in a tree that has none: <Name>' -ForEach @(
            @{ Name = 'the names of the suite and the handlers of the other groups'; Plant = @{ Core = @('asr-test-failover', 'asr-test-migration', 'disk', 'vm', 'restored-disk-set', 'storage-account'); HandlerV2 = @('suite-machine', 'suite-disk-set'); CoveredBy = @('suite-machine'); Recorded = @('suite-machine', 'suite-disk-set') } }
            @{ Name = 'a provider that records the storage-account of the stage-module framework on purpose'; Plant = @{ Core = @('storage-account', 'role-assignment'); Recorded = @('storage-account', 'role-assignment') } }
            @{ Name = 'a kind that no handler has anywhere'; Plant = @{ Core = @('vm'); Recorded = @('restored-account') } }
            @{ Name = 'the list of the other groups and a suite that owns none of its kinds'; Plant = @{ Listed = @('asr-test-failover', 'restored-disk-set', 'vm'); HandlerV2 = @('suite-machine'); CoveredBy = @('suite-machine'); Recorded = @('suite-machine') } }
            @{ Name = 'an empty tree'; Plant = @{} }
        ) {
            $tree = New-KindTree @Plant
            @(Get-PlantedCollision -Tree $tree).Count | Should -Be 0
        }
    }
}
