#Requires -Version 7.4
#Requires -Modules Pester

# Forge Connect install and verify tests, part 1: the two schemas and the fixtures that they judge. Both schemas accept the good fixtures and
# reject a plan with a literal secret field; their public ids, the shape of the plan and the verification report are pinned here from the contract
# and data shapes, not from the code. The other parts of this test family are
# ConnectInstall.Plan.Tests.ps1 (the plan, its hash and the approval), ConnectInstall.Steps.Tests.ps1 (the steps), ConnectInstall.Verify.Tests.ps1 (the
# verification), ConnectInstall.Script.Tests.ps1 (the plan-only operator script) and ConnectInstall.Descriptor.Tests.ps1.
# Nothing here reaches Azure and no file is written outside $TestDrive. A secret-shaped sample is built at run time, never written as a literal (the secret scan
# reads every commit).

BeforeDiscovery {
    $fixtureRoot = Join-Path $PSScriptRoot '..' '..' 'hybrid-connect' 'fixtures' 'install'
    $read = { param([string]$Name) [System.IO.File]::ReadAllText((Join-Path $fixtureRoot $Name)) | ConvertFrom-Json -AsHashtable -Depth 20 }
    $script:GoodPlanRow = @((& $read 'plan/good.json').Keys | Sort-Object | ForEach-Object { @{ CaseName = $_ } })
    $script:InvalidPlanRow = @((& $read 'plan/invalid.json').Keys | Sort-Object | ForEach-Object { @{ CaseName = $_ } })
    $script:GoodReportRow = @((& $read 'verification/good.json').Keys | Sort-Object | ForEach-Object { @{ CaseName = $_ } })
    $script:InvalidReportRow = @((& $read 'verification/invalid.json').Keys | Sort-Object | ForEach-Object { @{ CaseName = $_ } })
    $script:OverallRow = @('pass', 'partial', 'incomplete', 'fail' | ForEach-Object { @{ Overall = $_ } })
    $script:StepIdRow = @((& $read 'step-contract.json')['steps'] | ForEach-Object {
            @{
                StepId     = $_['id']
                Kind       = $_['kind']
                RunsOn     = $_['runsOn']
                OtherKind  = $(if ($_['kind'] -ceq 'automated') { 'manual-guided' } else { 'automated' })
                OtherVenue = $(if ($_['runsOn'] -ceq 'host') { 'control' } else { 'host' })
            }
        })
    $script:SecretKindRow = @('jwt', 'sas', 'account-key' | ForEach-Object { @{ Kind = $_ } })
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $PSScriptRoot '..' '..' 'hybrid-connect' '_common.ps1')
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'hybrid-connect' 'fixtures' 'install'
    $script:SchemaDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema'
    $script:PlanSchemaPath = Join-Path $script:SchemaDir 'connect-install-plan.schema.json'
    $script:ReportSchemaPath = Join-Path $script:SchemaDir 'connect-verification-report.schema.json'
    $script:PlanSchema = [System.IO.File]::ReadAllText($script:PlanSchemaPath) | ConvertFrom-Json -AsHashtable -Depth 40
    $script:ReportSchema = [System.IO.File]::ReadAllText($script:ReportSchemaPath) | ConvertFrom-Json -AsHashtable -Depth 40

    function Read-Fixture {
        param([Parameter(Mandatory)][string]$Name)
        [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot $Name)) | ConvertFrom-Json -AsHashtable -Depth 20
    }

    function ConvertTo-Document {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][object]$InputObject)
        ConvertTo-Json -InputObject $InputObject -Depth 20 -Compress
    }

    function Test-PlanDocument { param([Parameter(Mandatory)][string]$Json) Test-Json -Json $Json -SchemaFile $script:PlanSchemaPath -ErrorAction SilentlyContinue }
    function Test-ReportDocument { param([Parameter(Mandatory)][string]$Json) Test-Json -Json $Json -SchemaFile $script:ReportSchemaPath -ErrorAction SilentlyContinue }

    # The public report contract says what overall is; this is that rule, independent of the schema.
    function Get-ExpectedOverall {
        param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Check)
        $state = @($Check | ForEach-Object { $_.state })
        if ($state -ccontains 'fail') { return 'fail' }
        if (@($state | Where-Object { $_ -cne 'not-applicable' }).Count -eq 0) { return 'incomplete' }
        $other = @($Check | Where-Object { $_.state -ceq 'unavailable' -and $_.reason -cne 'manual-steps' })
        if ($other.Count -gt 0) { return 'incomplete' }
        if (@($Check | Where-Object { $_.state -ceq 'unavailable' }).Count -gt 0) { return 'partial' }
        'pass'
    }

    # Every list of up to two checks over five kinds of check, each with an id of its own.
    function Get-CheckKind {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        @(
            @{ Name = 'pass'; State = 'pass'; Reason = '' }
            @{ Name = 'fail'; State = 'fail'; Reason = 'not-connected' }
            @{ Name = 'manual'; State = 'unavailable'; Reason = 'manual-steps' }
            @{ Name = 'other'; State = 'unavailable'; Reason = 'engine-error' }
            @{ Name = 'na'; State = 'not-applicable'; Reason = 'not-in-plan' }
        )
    }
    function Get-CheckCombination {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        $id = @('arc-connected', 'arc-gateway')
        $kind = @(Get-CheckKind)
        $list = [System.Collections.Generic.List[object]]::new()
        $list.Add([object[]]@())
        foreach ($first in $kind) {
            $one = [pscustomobject]@{ id = $id[0]; state = $first.State; reason = $first.Reason }
            $list.Add([object[]]@($one))
            foreach ($second in $kind) {
                $two = [pscustomobject]@{ id = $id[1]; state = $second.State; reason = $second.Reason }
                $list.Add([object[]]@($one, $two))
            }
        }
        , $list.ToArray()
    }
}

Describe 'connect-install-plan.schema.json' {
    It 'declares the public $id from its own repo-relative path' {
        $relative = [System.IO.Path]::GetRelativePath($script:RepoRoot, $script:PlanSchemaPath).Replace('\', '/')
        $relative | Should -BeExactly 'src/scripts/dr-pipeline/schema/connect-install-plan.schema.json'
        $script:PlanSchema['$id'] | Should -BeExactly ('https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/' + $relative)
    }

    It 'is JSON Schema 2020-12 with a closed top level that requires schemaVersion, planId, tier and steps' {
        $script:PlanSchema['$schema'] | Should -BeExactly 'https://json-schema.org/draft/2020-12/schema'
        $script:PlanSchema['type'] | Should -BeExactly 'object'
        $script:PlanSchema['additionalProperties'] | Should -BeFalse
        ($script:PlanSchema['required'] -join ',') | Should -BeExactly 'schemaVersion,planId,tier,steps'
        $script:PlanSchema['properties']['tier']['const'] | Should -BeExactly 'A'
        $script:PlanSchema['properties']['schemaVersion']['const'] | Should -BeExactly '1.0.0'
    }

    It 'closes the step and the options, and names the same eleven step ids in the same order as the Shared Contract' {
        $script:PlanSchema['$defs']['step']['additionalProperties'] | Should -BeFalse
        $script:PlanSchema['$defs']['options']['additionalProperties'] | Should -BeFalse
        (@($script:PlanSchema['$defs']['step']['properties']['id']['enum']) -join ',') | Should -BeExactly 'provider-register,arc-onboard,arc-gateway-create,arc-gateway-attach,connectivity-validate,mars-install,mars-register,mars-encrypt,mars-policy,mabs-protect,defender-review'
        (@($script:PlanSchema['$defs']['step']['properties']['status']['enum']) -join ',') | Should -BeExactly 'planned,skip-satisfied,blocked'
        (@($script:PlanSchema['$defs']['step']['properties']['kind']['enum']) -join ',') | Should -BeExactly 'automated,manual-guided'
        (@($script:PlanSchema['$defs']['step']['properties']['runsOn']['enum']) -join ',') | Should -BeExactly 'control,host'
        (@($script:PlanSchema['$defs']['options']['properties']['authMethod']['enum']) -join ',') | Should -BeExactly 'device-code,azcli'
    }

    It 'has one row of the contract fixture (step-contract.json) for each of its step ids, in the same order, and no other row' {
        $contract = Read-Fixture 'step-contract.json'
        (@($contract['steps'] | ForEach-Object { $_['id'] }) -join ',') | Should -BeExactly (@($script:PlanSchema['$defs']['step']['properties']['id']['enum']) -join ',')
        foreach ($row in @($contract['steps'])) {
            ((@($row.Keys) | Sort-Object) -join ',') | Should -BeExactly 'id,kind,runsOn' -Because "the row of $($row['id'])"
            $row['kind'] | Should -BeIn @($script:PlanSchema['$defs']['step']['properties']['kind']['enum'])
            $row['runsOn'] | Should -BeIn @($script:PlanSchema['$defs']['step']['properties']['runsOn']['enum'])
        }
    }

    It 'has no member that could hold a secret: no option or step member is named like one' {
        $names = @($script:PlanSchema['$defs']['options']['properties'].Keys) + @($script:PlanSchema['$defs']['step']['properties'].Keys) + @($script:PlanSchema['properties'].Keys)
        $names.Count | Should -BeGreaterThan 10
        foreach ($name in $names) { $name | Should -Not -Match '(?i)password|passphrase|secret(?!name)|token|pin$|key$' }
    }

    Context 'the good fixtures (synthetic plans)' {
        It 'accepts the plan <CaseName>' -ForEach $script:GoodPlanRow {
            $plan = (Read-Fixture 'plan/good.json')[$CaseName]
            ($plan -is [System.Collections.IDictionary]) | Should -BeTrue
            Test-PlanDocument -Json (ConvertTo-Document $plan) | Should -BeTrue
        }
    }

    Context 'the invalid fixtures (synthetic plans)' {
        It 'rejects the plan <CaseName>' -ForEach $script:InvalidPlanRow {
            $plan = (Read-Fixture 'plan/invalid.json')[$CaseName]
            ($plan -is [System.Collections.IDictionary]) | Should -BeTrue
            Test-PlanDocument -Json (ConvertTo-Document $plan) | Should -BeFalse
        }
    }

    Context 'rules that need a value built at run time' {
        It 'accepts options that hold GUIDs, which no fixture may hold' {
            $plan = Read-Fixture 'plan/good.json'
            $plan = $plan['full']
            $plan['options']['subscriptionId'] = [guid]::NewGuid().ToString()
            $plan['options']['tenantId'] = [guid]::NewGuid().ToString().ToUpperInvariant()
            Test-PlanDocument -Json (ConvertTo-Document $plan) | Should -BeTrue
        }

        It 'rejects a subscription id that is a GUID followed by a line feed' {
            $plan = (Read-Fixture 'plan/good.json')['full']
            $plan['options']['subscriptionId'] = [guid]::NewGuid().ToString() + "`n"
            Test-PlanDocument -Json (ConvertTo-Document $plan) | Should -BeFalse
        }

        It 'rejects a plan id that ends in a line feed' {
            $plan = (Read-Fixture 'plan/good.json')['minimal']
            $plan['planId'] = "plan-1`n"
            Test-PlanDocument -Json (ConvertTo-Document $plan) | Should -BeFalse
        }

        It 'rejects a <Kind> shaped text in the whatIf of a step (the secret is built at run time)' -ForEach $script:SecretKindRow {
            $plan = (Read-Fixture 'plan/good.json')['minimal']
            $plan['steps'][0]['whatIf'] = New-ConnectCanary -Kind $Kind
            Test-PlanDocument -Json (ConvertTo-Document $plan) | Should -BeFalse
        }

        It 'rejects a text in the precondition that has the shape of a private key block' {
            $plan = (Read-Fixture 'plan/good.json')['minimal']
            $plan['steps'][0]['precondition'] = '-----BEGIN ' + 'PRIVATE ' + 'KEY----- x'
            Test-PlanDocument -Json (ConvertTo-Document $plan) | Should -BeFalse
        }

        It 'rejects an installer path that holds a secret shape' {
            $plan = (Read-Fixture 'plan/good.json')['full']
            $plan['options']['installerPath'] = 'C:\Install\' + (New-ConnectCanary -Kind 'jwt')
            Test-PlanDocument -Json (ConvertTo-Document $plan) | Should -BeFalse
        }

        It 'accepts a text of 300 characters and rejects one of 301' {
            $plan = (Read-Fixture 'plan/good.json')['minimal']
            $plan['steps'][0]['whatIf'] = 'word ' * 60
            Test-PlanDocument -Json (ConvertTo-Document $plan) | Should -BeTrue
            $plan['steps'][0]['whatIf'] = ('word ' * 60) + 'x'
            Test-PlanDocument -Json (ConvertTo-Document $plan) | Should -BeFalse
        }

        It 'rejects a run of 200 letters or digits, which is the shape of a credential blob, and accepts a run of 199' {
            $plan = (Read-Fixture 'plan/good.json')['minimal']
            $plan['steps'][0]['whatIf'] = 'a' * 199
            Test-PlanDocument -Json (ConvertTo-Document $plan) | Should -BeTrue
            $plan['steps'][0]['whatIf'] = 'a' * 200
            Test-PlanDocument -Json (ConvertTo-Document $plan) | Should -BeFalse
        }

        It 'accepts a resource group of 1 to 90 characters that does not end in a period, so that a dot segment never reaches an address' {
            $plan = (Read-Fixture 'plan/good.json')['full']
            foreach ($good in @('a', 'rg-synthetic', 'rg.x', 'rg(1)', ('a' * 90))) {
                $plan['options']['resourceGroup'] = $good
                Test-PlanDocument -Json (ConvertTo-Document $plan) | Should -BeTrue -Because "the group '$good' is valid"
            }
            foreach ($bad in @('', ('a' * 91), '.', '..', 'rg.', 'rg/x', 'rg x', "rg`n", ('rg' + [char]0x00E9))) {
                $plan['options']['resourceGroup'] = $bad
                Test-PlanDocument -Json (ConvertTo-Document $plan) | Should -BeFalse -Because "the group of $($bad.Length) characters is not valid"
            }
        }

        It 'accepts a plan of 11 steps and rejects one of 12' {
            $plan = (Read-Fixture 'plan/good.json')['full']
            @($plan['steps']).Count | Should -Be 11
            Test-PlanDocument -Json (ConvertTo-Document $plan) | Should -BeTrue
            $plan['steps'] = @($plan['steps']) + @($plan['steps'][0])
            Test-PlanDocument -Json (ConvertTo-Document $plan) | Should -BeFalse
        }

        It 'rejects the step <StepId> when its status is the word of an outcome and not a status of the plan' -ForEach $script:StepIdRow {
            $plan = (Read-Fixture 'plan/good.json')['full']
            $step = @($plan['steps'] | Where-Object { $_['id'] -ceq $StepId })[0]
            $step['status'] = 'manual-pending'
            Test-PlanDocument -Json (ConvertTo-Document $plan) | Should -BeFalse
        }

        It 'accepts the step <StepId> as <Kind> on <RunsOn>, the words that the recommendation engine fixes for the id' -ForEach $script:StepIdRow {
            $plan = (Read-Fixture 'plan/good.json')['full']
            $step = @($plan['steps'] | Where-Object { $_['id'] -ceq $StepId })[0]
            $step['kind'] = $Kind
            $step['runsOn'] = $RunsOn
            Test-PlanDocument -Json (ConvertTo-Document $plan) | Should -BeTrue
        }

        It 'rejects the step <StepId> on <OtherVenue>, and as <OtherKind>, which are not the words that the recommendation engine fixes for the id' -ForEach $script:StepIdRow {
            foreach ($member in @(@{ Name = 'runsOn'; Value = $OtherVenue }, @{ Name = 'kind'; Value = $OtherKind })) {
                $plan = (Read-Fixture 'plan/good.json')['full']
                $step = @($plan['steps'] | Where-Object { $_['id'] -ceq $StepId })[0]
                $step[$member.Name] = $member.Value
                Test-PlanDocument -Json (ConvertTo-Document $plan) | Should -BeFalse -Because "$StepId with $($member.Name) $($member.Value)"
            }
        }
    }
}

Describe 'connect-verification-report.schema.json' {
    It 'declares the public $id from its own repo-relative path' {
        $relative = [System.IO.Path]::GetRelativePath($script:RepoRoot, $script:ReportSchemaPath).Replace('\', '/')
        $relative | Should -BeExactly 'src/scripts/dr-pipeline/schema/connect-verification-report.schema.json'
        $script:ReportSchema['$id'] | Should -BeExactly ('https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/' + $relative)
    }

    It 'is JSON Schema 2020-12 with a closed top level that requires planId, checks and overall' {
        $script:ReportSchema['$schema'] | Should -BeExactly 'https://json-schema.org/draft/2020-12/schema'
        $script:ReportSchema['additionalProperties'] | Should -BeFalse
        ($script:ReportSchema['required'] -join ',') | Should -BeExactly 'planId,checks,overall'
        (@($script:ReportSchema['properties']['overall']['enum']) -join ',') | Should -BeExactly 'pass,partial,incomplete,fail'
        $script:ReportSchema['$defs']['check']['additionalProperties'] | Should -BeFalse
        (($script:ReportSchema['$defs']['check']['required']) -join ',') | Should -BeExactly 'id,state,reason'
    }

    It 'names the eight check ids and the four states of the plan, in its order' {
        (@($script:ReportSchema['$defs']['check']['properties']['id']['enum']) -join ',') | Should -BeExactly 'arc-connected,arc-gateway,endpoints,mars-installed,mars-registered,passphrase-secret,mars-policy,defender-state'
        (@($script:ReportSchema['$defs']['check']['properties']['state']['enum']) -join ',') | Should -BeExactly 'pass,fail,unavailable,not-applicable'
    }

    It 'has no member that could hold a secret, and no member that carries the reason of partial next to the checks' {
        @($script:ReportSchema['properties'].Keys | Sort-Object) -join ',' | Should -BeExactly 'checks,overall,planId'
        @($script:ReportSchema['$defs']['check']['properties'].Keys | Sort-Object) -join ',' | Should -BeExactly 'id,reason,state'
    }

    Context 'the good fixtures (synthetic reports)' {
        It 'accepts the report <CaseName>' -ForEach $script:GoodReportRow {
            $report = (Read-Fixture 'verification/good.json')[$CaseName]
            ($report -is [System.Collections.IDictionary]) | Should -BeTrue
            Test-ReportDocument -Json (ConvertTo-Document $report) | Should -BeTrue
        }
    }

    Context 'the invalid fixtures (synthetic reports)' {
        It 'rejects the report <CaseName>' -ForEach $script:InvalidReportRow {
            $report = (Read-Fixture 'verification/invalid.json')[$CaseName]
            ($report -is [System.Collections.IDictionary]) | Should -BeTrue
            Test-ReportDocument -Json (ConvertTo-Document $report) | Should -BeFalse
        }
    }

    Context 'overall follows from the checks, for every list of up to two checks over five kinds of check' {
        It 'accepts overall <Overall> exactly for the lists whose expected overall is that word, and for no other list' -ForEach $script:OverallRow {
            $mismatch = [System.Collections.Generic.List[string]]::new()
            $combination = Get-CheckCombination
            $combination.Count | Should -Be 31
            foreach ($check in $combination) {
                $document = ConvertTo-Document ([ordered]@{ planId = 'plan-1'; checks = @($check); overall = $Overall })
                $accepted = [bool](Test-ReportDocument -Json $document)
                $expected = ((Get-ExpectedOverall -Check @($check)) -ceq $Overall)
                if ($accepted -ne $expected) { $mismatch.Add(('overall {0} for [{1}]: schema {2}, expected {3}' -f $Overall, (@($check | ForEach-Object { "$($_.state):$($_.reason)" }) -join ' '), $accepted, $expected)) }
            }
            $mismatch | Should -BeNullOrEmpty
        }
    }

    Context 'rules that need a value built at run time' {
        It 'rejects a plan id that ends in a line feed' {
            $report = [ordered]@{ planId = "plan-1`n"; checks = @(); overall = 'incomplete' }
            Test-ReportDocument -Json (ConvertTo-Document $report) | Should -BeFalse
        }

        It 'rejects a reason that ends in a line feed, and a reason that is a token with a capital' {
            $check = @{ id = 'arc-connected'; state = 'fail'; reason = "not-connected`n" }
            Test-ReportDocument -Json (ConvertTo-Document ([ordered]@{ planId = 'plan-1'; checks = @($check); overall = 'fail' })) | Should -BeFalse
            $check['reason'] = 'Not-connected'
            Test-ReportDocument -Json (ConvertTo-Document ([ordered]@{ planId = 'plan-1'; checks = @($check); overall = 'fail' })) | Should -BeFalse
            $check['reason'] = 'not-connected'
            Test-ReportDocument -Json (ConvertTo-Document ([ordered]@{ planId = 'plan-1'; checks = @($check); overall = 'fail' })) | Should -BeTrue
        }

        It 'accepts eight checks and rejects nine' {
            $id = @('arc-connected', 'arc-gateway', 'endpoints', 'mars-installed', 'mars-registered', 'passphrase-secret', 'mars-policy', 'defender-state')
            $checks = @($id | ForEach-Object { @{ id = $_; state = 'pass'; reason = '' } })
            Test-ReportDocument -Json (ConvertTo-Document ([ordered]@{ planId = 'plan-1'; checks = $checks; overall = 'pass' })) | Should -BeTrue
            $checks = $checks + @(@{ id = 'arc-connected'; state = 'pass'; reason = '' })
            Test-ReportDocument -Json (ConvertTo-Document ([ordered]@{ planId = 'plan-1'; checks = $checks; overall = 'pass' })) | Should -BeFalse
        }
    }
}

Describe 'the fixtures of the install tools' {
    It 'holds only synthetic data: every file is JSON and none holds a class of value that a committed fixture must not hold' {
        $file = @(Get-ChildItem -LiteralPath $script:FixtureRoot -Recurse -File)
        $file.Count | Should -BeGreaterOrEqual 7
        foreach ($item in $file) {
            $text = [System.IO.File]::ReadAllText($item.FullName)
            (Test-Json -Json $text -ErrorAction SilentlyContinue) | Should -BeTrue -Because "$($item.Name) is JSON"
            @(Get-FixtureLeak -Text $text) | Should -BeNullOrEmpty -Because "$($item.Name) must hold no id, host, address or secret"
        }
    }

    It 'names every fixture that rests on documentation or on a host answer as synthetic, by its folder or its name' {
        $recommendation = @(Get-ChildItem -LiteralPath (Join-Path $script:FixtureRoot 'recommendation') -File)
        $recommendation.Count | Should -BeGreaterOrEqual 2
        foreach ($item in $recommendation) { $item.Name | Should -Match '^synthetic-' }
        @(Get-ChildItem -LiteralPath (Join-Path $script:FixtureRoot 'agent') -File | ForEach-Object { $_.Name }) | Should -Contain 'synthetic-agent.json'
    }
}
