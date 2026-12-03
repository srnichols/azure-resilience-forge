#Requires -Version 7.4

# The interface of ScoreSignals.psm1: exactly three exported functions of the shape of an entrypoint; GET only through the one door (the source of the module read as a
# syntax tree, with planted defects that the check has to refuse, and the calls that a run records); and a check of every output of every module on every fixture: valid under the stage-result contract, advisory, never required,
# no score, no evidence, no measurement, nothing above medium, and no name, id, GUID, host or URL of any answer or file in any of them (a pattern scan with planted-name canaries).

BeforeDiscovery {
    $script:Scenario = @(
        @{ Name = 'advisor-pages'; Module = 'advisor-signal' }
        @{ Name = 'advisor-edge'; Module = 'advisor-signal' }
        @{ Name = 'advisor-empty'; Module = 'advisor-signal' }
        @{ Name = 'advisor-no-value'; Module = 'advisor-signal' }
        @{ Name = 'advisor-role'; Module = 'advisor-signal' }
        @{ Name = 'advisor-500'; Module = 'advisor-signal' }
        @{ Name = 'advisor-deadline-first'; Module = 'advisor-signal' }
        @{ Name = 'advisor-deadline-later'; Module = 'advisor-signal' }
        @{ Name = 'advisor-bad-link'; Module = 'advisor-signal' }
        @{ Name = 'score-list'; Module = 'secure-score-signal' }
        @{ Name = 'score-contradicts'; Module = 'secure-score-signal' }
        @{ Name = 'score-no-ascscore'; Module = 'secure-score-signal' }
        @{ Name = 'score-max-zero'; Module = 'secure-score-signal' }
        @{ Name = 'score-role'; Module = 'secure-score-signal' }
        @{ Name = 'score-plain'; Module = 'secure-score-signal' }
        @{ Name = 'wara-valid'; Module = 'wara-benchmark' }
        @{ Name = 'wara-all-not-assessed'; Module = 'wara-benchmark' }
        @{ Name = 'wara-unknown-status'; Module = 'wara-benchmark' }
        @{ Name = 'wara-wrong-schema'; Module = 'wara-benchmark' }
        @{ Name = 'wara-empty-items'; Module = 'wara-benchmark' }
        @{ Name = 'wara-no-path'; Module = 'wara-benchmark' }
        @{ Name = 'wara-network-path'; Module = 'wara-benchmark' }
    )
    $script:WaraScenario = @($script:Scenario | Where-Object { $_.Module -ceq 'wara-benchmark' })
    $script:Export = @(
        @{ Name = 'Invoke-WaraBenchmark' }
        @{ Name = 'Invoke-AdvisorSignal' }
        @{ Name = 'Invoke-SecureScoreSignal' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ScoreSignalsTestSupport.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'core-security' '_common.ps1')
    $script:Import = Import-SignalModule -Orchestrator
    $script:ModulePath = Get-SignalLibPath -Name 'ScoreSignals'
    $script:AdvisorRoute = '/providers/Microsoft\.Advisor/recommendations$'
    $script:ScoreRoute = '/providers/Microsoft\.Security/secureScores$'
    $script:BadLink = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/suppressions?api-version=2025-01-01&$skiptoken=p2'

    function Get-SignalGetOnlyProblem {
        # What is wrong with a source text that has to be GET only through the one door: a string constant that is a verb or a member of a call that is not a GET (Method, Body, Headers, Resource, POST, PUT, PATCH,
        # DELETE), a parameter of that kind on any command, a command or a type that reaches the network another way, and a call of Invoke-ScanAzRest that is not made of Context, Uri and UriParameter only (as
        # parameters or as a splat of a variable whose hash table, at its assignment and by index, holds no other key). One line for each problem and never a value of the text.
        [CmdletBinding()]
        [OutputType([string[]])]
        param([Parameter(Mandatory)][string]$Text)

        $found = [System.Collections.Generic.List[string]]::new()
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$errors)
        if (@($errors).Count -gt 0) { $found.Add('the text does not parse') }
        $word = @('method', 'body', 'headers', 'resource', 'post', 'put', 'patch', 'delete')
        foreach ($node in $tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true)) {
            if ($word -contains $node.Value.ToLowerInvariant()) { $found.Add('a string constant that is a verb or a member of a call that is not a GET') }
        }
        foreach ($node in $tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandParameterAst] }, $true)) {
            if ($word -contains $node.ParameterName.ToLowerInvariant()) { $found.Add("the parameter -$($node.ParameterName)") }
        }
        $other = @('az', 'invoke-restmethod', 'invoke-webrequest', 'irm', 'iwr', 'curl', 'wget', 'start-process', 'invoke-expression', 'iex', 'new-object')
        foreach ($node in $tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
            $name = $node.GetCommandName()
            if ($null -ne $name -and $other -contains $name.ToLowerInvariant()) { $found.Add("the command $name") }
        }
        foreach ($node in $tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.TypeExpressionAst] -or $n -is [System.Management.Automation.Language.TypeConstraintAst] }, $true)) {
            if ($node.TypeName.FullName -match '^(System\.)?Net\.') { $found.Add('a type of System.Net') }
        }
        $allowed = @('context', 'uri', 'uriparameter')
        foreach ($call in $tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Invoke-ScanAzRest' }, $true)) {
            # The splat is judged in the function that holds the call: another function may name a variable the same.
            $scope = $call.Parent
            while ($null -ne $scope -and $scope -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $scope = $scope.Parent }
            if ($null -eq $scope) { $scope = $tree }
            foreach ($element in @($call.CommandElements | Select-Object -Skip 1)) {
                if ($element -is [System.Management.Automation.Language.CommandParameterAst]) {
                    if ($allowed -notcontains $element.ParameterName.ToLowerInvariant()) { $found.Add("a call with the parameter -$($element.ParameterName)") }
                }
                elseif ($element -is [System.Management.Automation.Language.VariableExpressionAst] -and $element.Splatted) {
                    $variable = $element.VariablePath.UserPath
                    foreach ($assignment in $scope.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true)) {
                        $left = $assignment.Left
                        if ($left -is [System.Management.Automation.Language.VariableExpressionAst] -and $left.VariablePath.UserPath -ceq $variable) {
                            foreach ($table in $assignment.Right.FindAll({ param($n) $n -is [System.Management.Automation.Language.HashtableAst] }, $true)) {
                                foreach ($pair in $table.KeyValuePairs) { if ($allowed -notcontains ([string]$pair.Item1.Extent.Text).Trim("'`"").ToLowerInvariant()) { $found.Add('a splat that holds another key') } }
                            }
                        }
                        elseif ($left -is [System.Management.Automation.Language.IndexExpressionAst] -and $left.Target -is [System.Management.Automation.Language.VariableExpressionAst] -and $left.Target.VariablePath.UserPath -ceq $variable) {
                            if ($left.Index -isnot [System.Management.Automation.Language.StringConstantExpressionAst] -or $allowed -notcontains $left.Index.Value.ToLowerInvariant()) { $found.Add('a splat that is given another key') }
                        }
                    }
                }
            }
        }
        $found.ToArray()
    }

    function Get-SignalResultProblem {
        # What is wrong with the result of a module under the rules of a corroboration signal, one line for each problem and never a value: valid under the stage-result contract, the stage score and the id of the module, advisory and
        # never required, no scores, evidence or cost member, no measurement, findings of the members and the categories that the module writes, a severity of medium, low or info and an id of the kind that the module writes.
        [CmdletBinding()]
        [OutputType([string[]])]
        param([Parameter(Mandatory)][pscustomobject]$Result, [Parameter(Mandatory)][string]$ModuleId)

        $found = [System.Collections.Generic.List[string]]::new()
        if (-not (Test-StageModuleResult -Result $Result).Valid) { $found.Add('the result is not valid under the stage-result contract') }
        if ($Result.stage -cne 'score') { $found.Add('the stage is not score') }
        if ($Result.module.id -cne $ModuleId) { $found.Add('the module id is not the one that ran') }
        if ($Result.mode -cne 'advisory') { $found.Add('the mode is not advisory') }
        if ($Result.required -ne $false -or $Result.required -isnot [bool]) { $found.Add('required is not false') }
        foreach ($name in 'scores', 'evidence', 'cost') { if (@($Result.PSObject.Properties.Name) -ccontains $name) { $found.Add("the result has a member $name") } }
        if (@($Result.measurements).Count -ne 0) { $found.Add('the result has a measurement') }
        $member = @('id', 'severity', 'category', 'title', 'remediation')
        foreach ($finding in @($Result.findings)) {
            foreach ($name in $finding.PSObject.Properties.Name) { if ($member -cnotcontains $name) { $found.Add("a finding has the member $name") } }
            if (@('medium', 'low', 'info') -cnotcontains $finding.severity) { $found.Add('a finding has a severity above medium') }
            if (@('availability', 'compliance', 'configuration') -cnotcontains $finding.category) { $found.Add('a finding has a category that the modules do not write') }
            if ($finding.id -cnotmatch '\A(advisor-[0-9]+|wara-[0-9]+|secure-score|(advisor|secure-score)-signal-role-missing)\z') { $found.Add('a finding has an id of another kind') }
        }
        $found.ToArray()
    }

    function Add-SignalScenarioRoute {
        # The routes of one scenario, with the canary names in the answers and the files.
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][hashtable]$Fake, [Parameter(Mandatory)][hashtable]$NameMap)

        switch -CaseSensitive ($Name) {
            'advisor-pages' {
                Add-SignalRoute -Fake $Fake -Path $script:AdvisorRoute -Parameter @{ '$filter' = 'HighAvailability' } -Json (Get-SignalFixtureText -Name 'advisor-page1.json' -NameMap $NameMap)
                Add-SignalRoute -Fake $Fake -Path $script:AdvisorRoute -Parameter @{ '$skiptoken' = '^res-90$' } -Json (Get-SignalFixtureText -Name 'advisor-page2.json' -NameMap $NameMap)
            }
            'advisor-edge' { Add-SignalRoute -Fake $Fake -Path $script:AdvisorRoute -Json (Get-SignalFixtureText -Name 'advisor-edge-items.json' -NameMap $NameMap) }
            'advisor-empty' { Add-SignalRoute -Fake $Fake -Path $script:AdvisorRoute -Json (Get-SignalFixtureText -Name 'advisor-empty.json' -NameMap $NameMap) }
            'advisor-no-value' { Add-SignalRoute -Fake $Fake -Path $script:AdvisorRoute -Json (Get-SignalFixtureText -Name 'advisor-no-value.json' -NameMap $NameMap) }
            'advisor-role' { Add-SignalRoute -Fake $Fake -Path $script:AdvisorRoute -Status 403 -Code 'AuthorizationFailed' }
            'advisor-500' { Add-SignalRoute -Fake $Fake -Path $script:AdvisorRoute -Status 500 }
            'advisor-deadline-first' { Add-SignalRoute -Fake $Fake -Path $script:AdvisorRoute -Deadline }
            'advisor-deadline-later' {
                Add-SignalRoute -Fake $Fake -Path $script:AdvisorRoute -Times 1 -Json (Get-SignalFixtureText -Name 'advisor-page1.json' -NameMap $NameMap)
                Add-SignalRoute -Fake $Fake -Path $script:AdvisorRoute -Deadline
            }
            'advisor-bad-link' {
                $page = ConvertFrom-SignalJsonText -Text (Get-SignalFixtureText -Name 'advisor-page1.json' -NameMap $NameMap)
                $page['nextLink'] = $script:BadLink
                Add-SignalRoute -Fake $Fake -Path $script:AdvisorRoute -Json (ConvertTo-SignalJson -InputObject $page)
            }
            'score-list' { Add-SignalRoute -Fake $Fake -Path $script:ScoreRoute -Json (Get-SignalFixtureText -Name 'securescore-list.json' -NameMap $NameMap) }
            'score-contradicts' { Add-SignalRoute -Fake $Fake -Path $script:ScoreRoute -Json (Get-SignalFixtureText -Name 'securescore-percentage-contradicts.json' -NameMap $NameMap) }
            'score-no-ascscore' { Add-SignalRoute -Fake $Fake -Path $script:ScoreRoute -Json (Get-SignalFixtureText -Name 'securescore-no-ascscore.json' -NameMap $NameMap) }
            'score-max-zero' { Add-SignalRoute -Fake $Fake -Path $script:ScoreRoute -Json (Get-SignalFixtureText -Name 'securescore-max-zero.json' -NameMap $NameMap) }
            'score-role' { Add-SignalRoute -Fake $Fake -Path $script:ScoreRoute -Status 403 -Code 'AuthorizationFailed' }
            'score-plain' { Add-SignalRoute -Fake $Fake -Path $script:ScoreRoute -Plain }
        }
    }

    function Invoke-SignalScenario {
        # The result of one scenario: the module that it names, run over a fake (and over a file of the folder for the benchmark module), with the context that New-StageContext builds.
        [CmdletBinding()]
        [OutputType([pscustomobject])]
        param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][hashtable]$Fake, [Parameter(Mandatory)][string]$Folder, [hashtable]$NameMap = @{})

        $context = New-SignalContext -ArtifactsDir (Join-Path $Folder 'artifacts')
        Add-SignalScenarioRoute -Name $Name -Fake $Fake -NameMap $NameMap
        switch -CaseSensitive -Wildcard ($Name) {
            'advisor-*' { return (Invoke-AdvisorSignal -Context $context -Options @{}) }
            'score-*' { return (Invoke-SecureScoreSignal -Context $context -Options @{}) }
            'wara-no-path' { return (Invoke-WaraBenchmark -Context $context -Options @{}) }
            'wara-network-path' { return (Invoke-WaraBenchmark -Context $context -Options @{ resultPath = '\\server\share\benchmark.json' }) }
            'wara-*' {
                $file = New-SignalBenchmarkFile -Folder $Folder -Fixture ($Name + '.json') -NameMap $NameMap
                return (Invoke-WaraBenchmark -Context $context -Options @{ resultPath = $file })
            }
        }
        throw "no scenario named $Name"
    }

    function Get-SignalResultLeakText {
        # The JSON of a result without its list of sources, which names the API that was reached (Microsoft.Advisor@2025-01-01), which reads as an email address to the leak check and is no value of an answer.
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][pscustomobject]$Result)

        $tree = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Result -Depth 12)
        $tree.module.sources = @()
        ConvertTo-Json -InputObject $tree -Depth 12
    }
}

AfterAll {
    Remove-SignalModule -State $script:Import
}

Describe 'the interface of ScoreSignals.psm1: exactly three functions, with the shape of an entrypoint' {

    It 'exports exactly Invoke-WaraBenchmark, Invoke-AdvisorSignal and Invoke-SecureScoreSignal, and nothing else' {
        $module = Get-Module -Name 'ScoreSignals'
        @($module.ExportedFunctions.Keys | Sort-Object) | Should -Be @('Invoke-AdvisorSignal', 'Invoke-SecureScoreSignal', 'Invoke-WaraBenchmark')
        @($module.ExportedCmdlets.Keys) | Should -HaveCount 0
        @($module.ExportedAliases.Keys) | Should -HaveCount 0
        @($module.ExportedVariables.Keys) | Should -HaveCount 0
    }

    It '<Name> has -Context (mandatory, a custom object), -Options (a hash table, optional) and -Preflight (a switch), and no other parameter of its own' -ForEach $script:Export {
        $command = Get-Command -Name $Name -Module 'ScoreSignals'
        $common = @([System.Management.Automation.PSCmdlet]::CommonParameters) + @([System.Management.Automation.PSCmdlet]::OptionalCommonParameters)
        $own = @($command.Parameters.Keys | Where-Object { $_ -cnotin $common })
        ($own | Sort-Object) | Should -Be @('Context', 'Options', 'Preflight')
        $command.Parameters['Context'].ParameterType | Should -Be ([System.Management.Automation.PSObject])
        $command.Parameters['Options'].ParameterType | Should -Be ([hashtable])
        $command.Parameters['Preflight'].ParameterType | Should -Be ([System.Management.Automation.SwitchParameter])
        $mandatory = @($command.Parameters.Keys | Where-Object { $_ -cnotin $common -and @($command.Parameters[$_].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count -gt 0 })
        $mandatory | Should -Be @('Context')
        $command.CmdletBinding | Should -BeTrue
    }

    It '<Name> has a help that says what it reads, never writes and does with -WhatIf and -Preflight' -ForEach $script:Export {
        $help = Get-Help -Name $Name -Full
        $help.Synopsis | Should -Not -BeNullOrEmpty
        $text = (($help.description | ForEach-Object { $_.Text }) -join ' ') -replace '\s+', ' '
        $text | Should -BeLike '*-WhatIf is not looked at*'
        $text | Should -BeLike '*-Preflight returns the one prerequisite row*'
        foreach ($parameter in 'Context', 'Options', 'Preflight') {
            (($help.parameters.parameter | Where-Object { $_.name -ceq $parameter }).description | ForEach-Object { $_.Text }) -join ' ' | Should -Not -BeNullOrEmpty -Because "the parameter $parameter has help"
        }
    }
}

Describe 'GET only through the one door: the source of the module read as a syntax tree' {

    It 'has one call of Invoke-ScanAzRest, made of Context, Uri and UriParameter only, and no verb, member of a call, command or type that reaches the network another way' {
        $text = [System.IO.File]::ReadAllText($script:ModulePath)
        @(Get-SignalGetOnlyProblem -Text $text) | Should -HaveCount 0
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$null)
        $calls = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Invoke-ScanAzRest' }, $true))
        $calls | Should -HaveCount 1
    }

    It 'refuses the planted source <Defect>, so that the check can fail' -ForEach @(
        @{ Defect = 'a call with -Method'; Source = 'Invoke-ScanAzRest -Context $c -Uri $u -Method POST' }
        @{ Defect = 'a call with -Body'; Source = 'Invoke-ScanAzRest -Context $c -Uri $u -Body $b' }
        @{ Defect = 'a call with -Headers'; Source = 'Invoke-ScanAzRest -Context $c -Uri $u -Headers $h' }
        @{ Defect = 'a call with -Resource'; Source = 'Invoke-ScanAzRest -Context $c -Uri $u -Resource $r' }
        @{ Defect = 'a call with a parameter that is none of the three'; Source = 'Invoke-ScanAzRest -Context $c -Uri $u -Other 1' }
        @{ Defect = 'a splat with the key Method'; Source = '$a = @{ Context = $c; Uri = $u; Method = "GET" }; Invoke-ScanAzRest @a' }
        @{ Defect = 'a splat with another key given by index'; Source = '$a = @{ Context = $c; Uri = $u }; $a["Body"] = 1; Invoke-ScanAzRest @a' }
        @{ Defect = 'a splat with a key that is another word'; Source = '$a = @{ Context = $c; Uri = $u; Extra = 1 }; Invoke-ScanAzRest @a' }
        @{ Defect = 'the string POST'; Source = '$verb = "post"' }
        @{ Defect = 'a call of az'; Source = 'az rest --method get --url $u' }
        @{ Defect = 'a call of Invoke-RestMethod'; Source = 'Invoke-RestMethod -Uri $u' }
        @{ Defect = 'a web client'; Source = '$w = [System.Net.WebClient]::new()' }
    ) {
        @(Get-SignalGetOnlyProblem -Text $Source).Count | Should -BeGreaterThan 0
    }

    It 'accepts the planted source <Case>, so that the check does not refuse everything' -ForEach @(
        @{ Case = 'a call with the three parameters'; Source = 'Invoke-ScanAzRest -Context $c -Uri $u -UriParameter $p' }
        @{ Case = 'a splat of the three keys, one of them by index'; Source = '$a = @{ Context = $c; Uri = $u }; $a["UriParameter"] = $p; Invoke-ScanAzRest @a' }
        @{ Case = 'no call'; Source = '$x = 1' }
    ) {
        @(Get-SignalGetOnlyProblem -Text $Source) | Should -HaveCount 0
    }
}

Describe 'every output of every module on every fixture' {

    BeforeEach {
        $script:Fake = New-SignalFake
        $script:Folder = Join-Path $TestDrive ('scenario-' + [guid]::NewGuid().ToString('N'))
        [void][System.IO.Directory]::CreateDirectory($script:Folder)
        Mock Invoke-ScanAzRest -ModuleName ScoreSignals -MockWith { Set-StrictMode -Off; Invoke-SignalFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-SignalNow -ModuleName ScoreSignals -MockWith { [datetimeoffset]::new(2026, 11, 12, 6, 0, 0, [timespan]::Zero) }
    }

    It 'gives for the scenario <Name> one result of <Module> that breaks no rule of a corroboration signal' -ForEach $script:Scenario {
        $result = Invoke-SignalScenario -Name $Name -Fake $script:Fake -Folder $script:Folder
        @(Get-SignalResultProblem -Result $result -ModuleId $Module) | Should -HaveCount 0
    }

    It 'can fail: the check of the result refuses a result that is <Defect>' -ForEach @(
        @{ Defect = 'in gate mode'; Edit = { param($r) $r.mode = 'gate' } }
        @{ Defect = 'required'; Edit = { param($r) $r.required = $true; $r.mode = 'gate' } }
        @{ Defect = 'given a scores member'; Edit = { param($r) $r | Add-Member -NotePropertyName scores -NotePropertyValue ([pscustomobject]@{}) } }
        @{ Defect = 'given a finding of the severity high'; Edit = { param($r) $r.findings = @([pscustomobject]@{ id = 'advisor-1'; severity = 'high'; category = 'availability'; title = 'x' }) } }
        @{ Defect = 'given a finding with a resource reference'; Edit = { param($r) $r.findings = @([pscustomobject]@{ id = 'advisor-1'; severity = 'low'; category = 'availability'; title = 'x'; resourceRef = '/a/b' }) } }
        @{ Defect = 'given a finding with an id of another kind'; Edit = { param($r) $r.findings = @([pscustomobject]@{ id = 'finding-1'; severity = 'low'; category = 'availability'; title = 'x' }) } }
        @{ Defect = 'given a finding of the category advisory'; Edit = { param($r) $r.findings = @([pscustomobject]@{ id = 'advisor-1'; severity = 'info'; category = 'advisory'; title = 'x' }) } }
        @{ Defect = 'the result of another module'; Edit = { param($r) $r.module.id = 'rto-collector' } }
    ) {
        $result = Invoke-SignalScenario -Name 'advisor-pages' -Fake $script:Fake -Folder $script:Folder
        $copy = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $result -Depth 12)
        & $Edit $copy
        @(Get-SignalResultProblem -Result $copy -ModuleId 'advisor-signal').Count | Should -BeGreaterThan 0
    }

    It 'makes no call that is not a GET with the keys Context, Uri and UriParameter, in the scenario <Name>' -ForEach $script:Scenario {
        $null = Invoke-SignalScenario -Name $Name -Fake $script:Fake -Folder $script:Folder
        foreach ($call in $script:Fake.Calls) {
            $call.Method | Should -BeNullOrEmpty
            ($call.Bound | Where-Object { $_ -cnotin @('Context', 'Uri', 'UriParameter') }) | Should -BeNullOrEmpty
            $call.Uri | Should -Match '\A/subscriptions/[0-9a-f-]{36}/providers/Microsoft\.(Advisor|Security)/(recommendations|secureScores)\?api-version=20[0-9]{2}-[0-9]{2}-[0-9]{2}\z'
        }
    }

    It 'makes no call at all for the benchmark module in the scenario <Name>, writes no file, and leaves the file that it read as it was' -ForEach $script:WaraScenario {
        $null = Invoke-SignalScenario -Name $Name -Fake $script:Fake -Folder $script:Folder
        $script:Fake.Calls | Should -HaveCount 0
        Test-Path -LiteralPath (Join-Path $script:Folder 'artifacts') | Should -BeFalse
        $file = @(Get-ChildItem -LiteralPath $script:Folder -Recurse -Force -File)
        $file.Count | Should -BeLessOrEqual 1
        if ($file.Count -eq 1) { [System.IO.File]::ReadAllText($file[0].FullName) | Should -BeExactly (Get-SignalFixtureText -Name ($Name + '.json')) }
    }

    It 'finds a planted name, a GUID, a host and a URL in a text, so that the pattern scan below can fail' {
        $names = @{}
        foreach ($number in 3, 31, 32, 33, 34, 35, 37) { $names[$number] = Get-SignalCanaryName -Prefix ('n' + $number) }
        $known = @($names.Values)
        (Get-SignalFixtureText -Name 'advisor-page1.json' -NameMap $names) | Should -Match ([regex]::Escape($names[31]))
        (Get-SignalFixtureText -Name 'advisor-edge-items.json' -NameMap $names) | Should -Match ([regex]::Escape($names[37]))
        @(Get-SignalFixtureLeakClass -Text ('a result that names ' + $names[31]) -KnownName $known) | Should -Contain 'known name'
        @(Get-SignalFixtureLeakClass -Text 'a result with 00000000-0000-0000-0000-000000000006 in it' -KnownName $known) | Should -Contain 'GUID'
        @(Get-SignalFixtureLeakClass -Text 'a result with https://example.org/x in it' -KnownName $known).Count | Should -BeGreaterThan 0
    }

    It 'holds no name, id, GUID, host or URL of the answer or the file in the output of the scenario <Name>: a pattern scan with planted names' -ForEach $script:Scenario {
        $names = @{}
        foreach ($number in 3, 31, 32, 33, 34, 35, 37) { $names[$number] = Get-SignalCanaryName -Prefix ('n' + $number) }
        $known = @($names.Values)
        $result = Invoke-SignalScenario -Name $Name -Fake $script:Fake -Folder $script:Folder -NameMap $names
        $json = Get-SignalResultLeakText -Result $result
        foreach ($canary in $known) { $json | Should -Not -Match ([regex]::Escape($canary)) }
        @(Get-SignalFixtureLeakClass -Text $json -KnownName $known) | Should -HaveCount 0
        $json | Should -Not -Match 'arm\.example\.invalid|/subscriptions/|resourceGroups|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
    }

    It 'holds no id and no source of a benchmark file in any output, although the fixture names them' {
        $file = New-SignalBenchmarkFile -Folder $script:Folder
        $text = [System.IO.File]::ReadAllText($file)
        $id = [regex]::Match($text, '"id":\s*"(?<id>[^"]+)"').Groups['id'].Value
        $id.Length | Should -BeGreaterThan 20
        $context = New-SignalContext -ArtifactsDir (Join-Path $script:Folder 'artifacts')
        $result = Invoke-WaraBenchmark -Context $context -Options @{ resultPath = $file }
        (ConvertTo-Json -InputObject $result -Depth 12) | Should -Not -Match ([regex]::Escape($id))
        (ConvertTo-Json -InputObject $result -Depth 12) | Should -Not -Match 'customer export'
    }
}
